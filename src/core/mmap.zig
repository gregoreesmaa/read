const std = @import("std");
const builtin = @import("builtin");
const port_fs = @import("port_fs.zig");

/// Zero-copy memory mapped file handle with zero wrapper overhead
pub const MappedFile = struct {
    bytes: []const u8,
    fd: if (builtin.os.tag == .windows) std.os.windows.HANDLE else std.posix.fd_t,
    is_virtual_alloc: if (builtin.os.tag == .windows) bool else void = if (builtin.os.tag == .windows) false else {},

    pub fn open(path: []const u8) !MappedFile {
        if (builtin.os.tag == .windows) {
            // Convert to UTF-16 on Windows
            var path_w: [std.fs.max_path_bytes:0]u16 = undefined;
            const len = try std.unicode.utf8ToUtf16Le(&path_w, path);
            path_w[len] = 0;

            const h_file = kernel32.CreateFileW(
                @ptrCast(&path_w),
                GENERIC_READ,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                null,
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL,
                null,
            );
            if (h_file == INVALID_HANDLE_VALUE) return error.FileNotFound;
            errdefer _ = kernel32.CloseHandle(h_file);

            var size_hi: u32 = 0;
            const size_lo = kernel32.GetFileSize(h_file, &size_hi);
            if (size_lo == 0xFFFFFFFF and kernel32.GetLastError() != 0) return error.StatFailed;
            const size: u64 = (@as(u64, size_hi) << 32) | size_lo;
            if (size == 0) {
                _ = kernel32.CloseHandle(h_file);
                return MappedFile{
                    .bytes = &[_]u8{},
                    .fd = INVALID_HANDLE_VALUE,
                    .is_virtual_alloc = false,
                };
            }

            // On Windows, holding a CreateFileMappingW/MapViewOfFile section
            // prevents other processes from truncating or overwriting the file
            // even with FILE_SHARE_WRITE | FILE_SHARE_DELETE. For files up to
            // 32 MiB, read into a VirtualAlloc buffer and close the handle
            // immediately so editors can freely save/rename for live reload.
            if (size <= windows_copy_threshold) {
                const size_usize: usize = @intCast(size);
                const ptr = kernel32.VirtualAlloc(
                    null,
                    size_usize,
                    MEM_COMMIT | MEM_RESERVE,
                    PAGE_READWRITE,
                ) orelse return error.MappingFailed;
                errdefer _ = kernel32.VirtualFree(ptr, 0, MEM_RELEASE);

                const buf: [*]u8 = @ptrCast(ptr);
                var total_read: usize = 0;
                while (total_read < size_usize) {
                    const remaining = size_usize - total_read;
                    const chunk: u32 = @intCast(@min(remaining, std.math.maxInt(u32)));
                    var bytes_read: u32 = 0;
                    if (kernel32.ReadFile(h_file, buf + total_read, chunk, &bytes_read, null) == 0) {
                        return error.ReadFailed;
                    }
                    if (bytes_read == 0) break;
                    total_read += bytes_read;
                }
                _ = kernel32.CloseHandle(h_file);
                if (total_read == 0) {
                    _ = kernel32.VirtualFree(ptr, 0, MEM_RELEASE);
                    return MappedFile{
                        .bytes = &[_]u8{},
                        .fd = INVALID_HANDLE_VALUE,
                        .is_virtual_alloc = false,
                    };
                }
                return MappedFile{
                    .bytes = buf[0..total_read],
                    .fd = INVALID_HANDLE_VALUE,
                    .is_virtual_alloc = true,
                };
            }

            const h_map = kernel32.CreateFileMappingW(
                h_file,
                null,
                PAGE_READONLY,
                0,
                0,
                null,
            );
            if (h_map == null) return error.MappingFailed;
            defer _ = kernel32.CloseHandle(h_map.?);

            const ptr = kernel32.MapViewOfFile(
                h_map.?,
                FILE_MAP_READ,
                0,
                0,
                @intCast(size),
            );
            if (ptr == null) return error.MappingFailed;

            return MappedFile{
                .bytes = @as([*]const u8, @ptrCast(ptr.?))[0..@intCast(size)],
                .fd = h_file,
                .is_virtual_alloc = false,
            };
        } else {
            // Direct POSIX syscalls
            const fd = try std.posix.openat(
                std.posix.AT.FDCWD,
                path,
                .{ .ACCMODE = .RDONLY },
                0,
            );
            errdefer _ = std.c.close(fd);

            // File size without a trailing dependency on libc::fstat, which
            // Zig 0.16 leaves void on Linux. The Linux arm uses the same
            // statx(AT_EMPTY_PATH) query as std.Io.Threaded.fileLength.
            const size: usize = if (builtin.os.tag == .linux) blk: {
                const linux = std.os.linux;
                var sx = std.mem.zeroes(linux.Statx);
                const err = linux.errno(linux.statx(
                    fd,
                    "",
                    linux.AT.EMPTY_PATH,
                    .{ .SIZE = true },
                    &sx,
                ));
                if (err != .SUCCESS or !sx.mask.SIZE) return error.StatFailed;
                break :blk @intCast(sx.size);
            } else blk: {
                var stat: std.c.Stat = undefined;
                if (std.c.fstat(fd, &stat) != 0) return error.StatFailed;
                break :blk @intCast(stat.size);
            };

            if (size == 0) {
                return MappedFile{
                    .bytes = &[_]u8{},
                    .fd = fd,
                };
            }

            const ptr = try std.posix.mmap(
                null,
                size,
                .{ .READ = true },
                // PRIVATE: a read-only view never writes back, and private
                // pages the scan faults are reclaimable without swap pressure.
                // Correctness is unchanged: the mapping is never written.
                .{ .TYPE = .PRIVATE },
                fd,
                0,
            );

            return MappedFile{
                .bytes = ptr,
                .fd = fd,
            };
        }
    }

    /// Cold-start prefetch (issue #11): the open → scan → metrics →
    /// first-frame path walks the mapping front to back exactly once, with no
    /// `read()`/copy anywhere. `MADV_SEQUENTIAL` on the whole mapping tells
    /// the pager to readahead aggressively and reclaim behind the scan;
    /// `MADV_WILLNEED` on the leading window faults the first pages in up
    /// front so the scan never stalls on a cold fault. The WILLNEED window is
    /// capped so a giant file never pages itself fully resident: RSS grows
    /// only with touched pages. Best-effort (failures silently ignored),
    /// zero heap allocations, called once per open — never on the
    /// scroll/layout hot path.
    pub fn adviseSequential(self: *const MappedFile) void {
        adviseSequentialRange(self.bytes);
    }

    /// Volatile release: drop clean pages outside the resident window.
    /// Best-effort MADV_DONTNEED hint; the mapping stays open and zero-copy,
    /// faulted pages are re-read from the file on next access. Zero heap
    /// allocations. Never call on the open/layout hot path; invoke only when
    /// the Goldilocks window moves (e.g. after a scroll settles).
    pub fn releaseOutside(self: *const MappedFile, keep_start: usize, keep_end: usize) void {
        releaseOutsideWindow(self.bytes, keep_start, keep_end);
    }

    pub fn close(self: *MappedFile) void {
        if (self.bytes.len > 0) {
            if (builtin.os.tag == .windows) {
                if (self.is_virtual_alloc) {
                    _ = kernel32.VirtualFree(@constCast(self.bytes.ptr), 0, MEM_RELEASE);
                } else {
                    _ = kernel32.UnmapViewOfFile(self.bytes.ptr);
                }
            } else {
                std.posix.munmap(@alignCast(self.bytes));
            }
        }
        if (builtin.os.tag == .windows) {
            if (self.fd != INVALID_HANDLE_VALUE) {
                _ = kernel32.CloseHandle(self.fd);
            }
        } else {
            _ = std.c.close(self.fd);
        }
        self.* = undefined;
    }
};

/// kernel32 file-mapping surface (Zig 0.16 std.os.windows no longer ships
/// the thin OpenFile/CreateFileMapping wrappers, so the Windows branch
/// declares exactly the five functions it needs; POSIX keeps its syscalls).
const kernel32 = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: u32,
        dwShareMode: u32,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: u32,
        dwFlagsAndAttributes: u32,
        hTemplateFile: ?std.os.windows.HANDLE,
    ) callconv(.winapi) std.os.windows.HANDLE;
    pub extern "kernel32" fn GetFileSize(hFile: std.os.windows.HANDLE, lpFileSizeHigh: ?*u32) callconv(.winapi) u32;
    pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    pub extern "kernel32" fn CreateFileMappingW(
        hFile: std.os.windows.HANDLE,
        lpFileMappingAttributes: ?*anyopaque,
        flProtect: u32,
        dwMaximumSizeHigh: u32,
        dwMaximumSizeLow: u32,
        lpName: ?[*:0]const u16,
    ) callconv(.winapi) ?std.os.windows.HANDLE;
    pub extern "kernel32" fn MapViewOfFile(
        hFileMappingObject: std.os.windows.HANDLE,
        dwDesiredAccess: u32,
        dwFileOffsetHigh: u32,
        dwFileOffsetLow: u32,
        dwNumberOfBytesToMap: usize,
    ) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn UnmapViewOfFile(lpBaseAddress: *const anyopaque) callconv(.winapi) c_int;
    pub extern "kernel32" fn CloseHandle(hObject: std.os.windows.HANDLE) callconv(.winapi) c_int;
    pub extern "kernel32" fn ReadFile(
        hFile: std.os.windows.HANDLE,
        lpBuffer: [*]u8,
        nNumberOfBytesToRead: u32,
        lpNumberOfBytesRead: ?*u32,
        lpOverlapped: ?*anyopaque,
    ) callconv(.winapi) c_int;
    pub extern "kernel32" fn VirtualAlloc(
        lpAddress: ?*anyopaque,
        dwSize: usize,
        flAllocationType: u32,
        flProtect: u32,
    ) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn VirtualFree(
        lpAddress: *anyopaque,
        dwSize: usize,
        dwFreeType: u32,
    ) callconv(.winapi) c_int;
} else struct {};

const INVALID_HANDLE_VALUE: std.os.windows.HANDLE = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
const GENERIC_READ: u32 = 0x80000000;
const FILE_SHARE_READ: u32 = 0x00000001;
const FILE_SHARE_WRITE: u32 = 0x00000002;
const FILE_SHARE_DELETE: u32 = 0x00000004;
const OPEN_EXISTING: u32 = 3;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x00000080;
const PAGE_READONLY: u32 = 0x02;
const PAGE_READWRITE: u32 = 0x04;
const FILE_MAP_READ: u32 = 0x0004;
const MEM_COMMIT: u32 = 0x00001000;
const MEM_RESERVE: u32 = 0x00002000;
const MEM_RELEASE: u32 = 0x00008000;
const windows_copy_threshold: u64 = 32 * 1024 * 1024;

/// Goldilocks window: keep the viewport plus exactly one screen-height above
/// and below resident; pages far outside get MADV_DONTNEED (see ideas.txt:3).
pub const goldilocks_screens_above: usize = 1;
pub const goldilocks_screens_below: usize = 1;

/// Files smaller than this never trigger madvise; the hint costs more than
/// it saves and risks EINVAL noise on tiny mappings.
pub const min_advise_bytes: usize = 64 * 1024;

/// Leading window for the WILLNEED half of cold-start prefetch: the first
/// viewport + scan head start resident immediately, while the SEQUENTIAL
/// hint streams the rest. Capped so opening a huge file never faults it
/// fully resident up front.
pub const willneed_window_bytes: usize = 256 * 1024;

/// Pure arithmetic: WILLNEED length for a mapping of `total_len` bytes.
/// Zero for empty mappings (madvise on a zero-length range is EINVAL
/// noise); otherwise the leading window capped at the mapping size.
pub fn willneedLen(total_len: usize) usize {
    if (total_len == 0) return 0;
    return @min(total_len, willneed_window_bytes);
}

/// Advise a mapped byte range for a single front-to-back cold pass.
/// Ranges are page-aligned inward (sub-page slivers are already resident —
/// a single fault at most — so there is nothing to prefetch there).
/// Best-effort: failures silently ignored; empty ranges and Windows return
/// without a syscall. Zero allocations.
pub fn adviseSequentialRange(bytes: []const u8) void {
    if (bytes.len == 0) return;
    if (builtin.os.tag == .windows) return;
    const page = runtimePageSize();
    const base = @intFromPtr(bytes.ptr);
    const aligned_start = std.mem.alignForward(usize, base, page);
    const aligned_end = std.mem.alignBackward(usize, base + bytes.len, page);
    if (aligned_start >= aligned_end) return;
    const ptr: [*]u8 = @ptrFromInt(aligned_start);
    _ = std.c.madvise(
        @ptrCast(@alignCast(ptr)),
        aligned_end - aligned_start,
        std.c.MADV.SEQUENTIAL,
    );
    const want_end = @min(base + willneedLen(bytes.len), aligned_end);
    if (want_end > aligned_start) {
        _ = std.c.madvise(
            @ptrCast(@alignCast(ptr)),
            want_end - aligned_start,
            std.c.MADV.WILLNEED,
        );
    }
}

/// Keep window shared by both Goldilocks helpers: byte range kept resident.
pub const GoldilocksWindow = struct { start: usize, end: usize };

/// Pure arithmetic: expand a visible byte range by one screen of bytes in
/// each direction, clamped to [0, total_len). No syscalls, no allocations.
pub fn goldilocksWindow(
    visible_start: usize,
    visible_end: usize,
    total_len: usize,
    window_hint_bytes: usize,
) GoldilocksWindow {
    const above = window_hint_bytes * goldilocks_screens_above;
    const below = window_hint_bytes * goldilocks_screens_below;
    return .{
        .start = if (visible_start > above) visible_start - above else 0,
        .end = @min(visible_end +| below, total_len),
    };
}

fn runtimePageSize() usize {
    if (builtin.os.tag == .windows) return 4096;
    const sc = std.c.sysconf(@intFromEnum(std.c._SC.PAGESIZE));
    if (sc > 0) return @intCast(sc);
    return std.heap.page_size_min;
}

fn dontNeedRange(addr: usize, len: usize) void {
    if (len == 0) return;
    if (builtin.os.tag == .windows) return;
    const ptr: [*]u8 = @ptrFromInt(addr);
    const aligned: [*]align(std.heap.page_size_min) u8 = @alignCast(ptr);
    _ = std.c.madvise(
        @ptrCast(aligned),
        len,
        std.c.MADV.DONTNEED,
    );
}

/// Pure arithmetic: map a scroll offset to the Goldilocks keep window.
/// Viewport +/-1 screen of bytes, conservation-padded at the file edges:
/// when the above/below margin is clipped by a file edge, the cut pages
/// are donated to the opposite side so the kept window stays a full
/// visible + 2 screens whenever the file is big enough (the top-of-doc
/// case keeps [0, vis+2scr) instead of shrinking to [0, vis+1scr)).
/// Zero for empty mappings or a zero hint. Pure (no syscalls): onTick
/// calls it, then the single releaseOutsideWindow below drops pages
/// outside the window. Zero allocations.
pub fn goldilocksScrollWindow(
    scroll_y: f32,
    window_height: f32,
    total_len: usize,
    window_hint_bytes: usize,
) GoldilocksWindow {
    if (total_len == 0 or window_hint_bytes == 0) return .{ .start = 0, .end = 0 };
    // Same byte-density model as the viewport estimator: one screen of
    // pixels shows roughly `window_hint_bytes` of source (the open-path
    // caller passes bytes-per-screen measured from the real scan, so the
    // window tracks the actual document, not a guess).
    const px_per_byte: f32 = @as(f32, @floatFromInt(window_hint_bytes)) / @max(window_height, 1.0);
    const vis_start: usize = @min(total_len, @as(usize, @intFromFloat(@max(scroll_y, 0.0) * px_per_byte)));
    const vis_end: usize = @min(total_len, @as(usize, @intFromFloat(@max(scroll_y + window_height, 0.0) * px_per_byte)));
    const w = goldilocksWindow(vis_start, vis_end, total_len, window_hint_bytes);
    // Edge conservation: clipped pages move to the free side (|-| keeps
    // this branchless; the @min on end re-clamps the donated tail).
    const cut_above = (window_hint_bytes * goldilocks_screens_above) -| (vis_start - w.start);
    const cut_below = (window_hint_bytes * goldilocks_screens_below) -| (w.end - vis_end);
    return .{
        .start = w.start -| cut_below,
        .end = @min(total_len, w.end +| cut_above),
    };
}

test "mmap: scroll window keeps viewport +/-1 screen of bytes" {
    // Empty/zero-hint: no window, no syscall noise.
    try std.testing.expectEqual(@as(usize, 0), goldilocksScrollWindow(0.0, 900.0, 0, 65536).start);
    try std.testing.expectEqual(@as(usize, 0), goldilocksScrollWindow(0.0, 900.0, 0, 65536).end);
    try std.testing.expectEqual(@as(usize, 0), goldilocksScrollWindow(0.0, 900.0, 1 << 20, 0).start);
    try std.testing.expectEqual(@as(usize, 0), goldilocksScrollWindow(0.0, 900.0, 1 << 20, 0).end);
    // Top of a 1 MiB doc, 64 KiB/screen: visible [0,64K), keep +/-1 screen.
    const top = goldilocksScrollWindow(0.0, 900.0, 1 << 20, 65536);
    try std.testing.expectEqual(@as(usize, 0), top.start);
    try std.testing.expectEqual(@as(usize, 3 * 65536), top.end);
    // Mid-doc: one screen each way around the visible range.
    const mid = goldilocksScrollWindow(900.0, 900.0, 1 << 20, 65536);
    try std.testing.expectEqual(@as(usize, 0), mid.start);
    try std.testing.expectEqual(@as(usize, 3 * 65536), mid.end);
    // End clamps: never past total_len.
    const end = goldilocksScrollWindow(1e9, 900.0, 1 << 20, 65536);
    try std.testing.expectEqual(@as(usize, 1 << 20), end.end);
    try std.testing.expect(end.start < end.end);
}

test "mmap: goldilocksWindow clamps without underflow when total_len < window_hint_bytes" {
    // Small file smaller than one screen hint: previously underflowed `total_len - below`.
    const small = goldilocksWindow(0, 50, 100, 65536);
    try std.testing.expectEqual(@as(usize, 0), small.start);
    try std.testing.expectEqual(@as(usize, 100), small.end);
    const tiny = goldilocksWindow(0, 0, 0, 65536);
    try std.testing.expectEqual(@as(usize, 0), tiny.start);
    try std.testing.expectEqual(@as(usize, 0), tiny.end);
    // Saturating add never overflows when visible_end is near maxInt(usize).
    const sat = goldilocksWindow(0, std.math.maxInt(usize) - 10, 500, 65536);
    try std.testing.expectEqual(@as(usize, 0), sat.start);
    try std.testing.expectEqual(@as(usize, 500), sat.end);
}

test "mmap: willneed window is capped, zero for empty" {
    try std.testing.expectEqual(@as(usize, 0), willneedLen(0));
    try std.testing.expectEqual(@as(usize, 1), willneedLen(1));
    try std.testing.expectEqual(@as(usize, 4096), willneedLen(4096));
    try std.testing.expectEqual(willneed_window_bytes, willneedLen(willneed_window_bytes));
    try std.testing.expectEqual(willneed_window_bytes, willneedLen(willneed_window_bytes + 1));
    try std.testing.expectEqual(willneed_window_bytes, willneedLen(1 << 40));
}

test "mmap: scroll window never exceeds total, mid-doc math" {
    // Mid-doc on a big file: exactly [vis-1scr, vis+2scr).
    const w = goldilocksScrollWindow(10.0 * 900.0, 900.0, 50 << 20, 65536);
    try std.testing.expectEqual(@as(usize, 9 * 65536), w.start);
    try std.testing.expectEqual(@as(usize, 12 * 65536), w.end);
    // Window always stays inside the mapping.
    try std.testing.expect(w.start <= w.end);
    try std.testing.expect(w.end <= 50 << 20);
}

test "mmap: cold-start advise leaves bytes intact, safe on empty" {
    // Empty range: must return without a syscall (zero-length madvise is
    // EINVAL noise), never crash.
    adviseSequentialRange(&[_]u8{});
    var empty_file = MappedFile{ .bytes = &[_]u8{}, .fd = undefined };
    empty_file.adviseSequential();

    // Real mapping: hints must not alter a single byte; the scan path reads
    // the same zero-copy bytes before and after.
    const path = "mmap_advise_test.md";
    const content = "# Cold Start\nscan me twice\n";
    var fio = port_fs.TestIo.init();
    defer fio.deinit();
    const fio_io = fio.io();
    const fio_cwd = std.Io.Dir.cwd();
    try port_fs.writeFile(fio_io, fio_cwd, path, content);
    defer port_fs.deleteFile(fio_io, fio_cwd, path);

    var mapped = try MappedFile.open(path);
    defer mapped.close();
    mapped.adviseSequential();
    try std.testing.expectEqualStrings(content, mapped.bytes);

    // Large mapping (past the WILLNEED cap): exercises the real page-aligned
    // syscall path; content must still be bit-identical afterwards.
    const big_path = "mmap_advise_big_test.md";
    {
        var big_f = try fio_cwd.createFile(fio_io, big_path, .{});
        var written_inner: usize = 0;
        while (written_inner < willneed_window_bytes + 64 * 1024) {
            try big_f.writeStreamingAll(fio_io, content);
            written_inner += content.len;
        }
        big_f.close(fio_io);
    }
    defer port_fs.deleteFile(fio_io, fio_cwd, big_path);

    var big = try MappedFile.open(big_path);
    defer big.close();
    try std.testing.expect(big.bytes.len > willneed_window_bytes);
    big.adviseSequential();
    try std.testing.expect(std.mem.startsWith(u8, big.bytes, content));
    try std.testing.expect(std.mem.endsWith(u8, big.bytes, content));
}

test "mmap: startup path advises sequential (issue #11 wiring audit)" {
    // The cold-open gate depends on main.zig calling adviseSequential right
    // after MappedFile.open on the startup path — pin the wiring, not just
    // the helper. Same audit convention as idle.zig's run-loop test.
    var main_src = try MappedFile.open("src/main.zig");
    defer main_src.close();
    try std.testing.expect(std.mem.indexOf(u8, main_src.bytes, "adviseSequential") != null);
}

test "mmap: release wiring keeps viewport resident (issue #388 audit)" {
    // The Goldilocks gate depends on main.zig releasing pages outside the
    // keep window after scan/metrics (cold open) and on scroll settle
    // (steady state) — pin the wiring, not just the helpers.
    var main_src = try MappedFile.open("src/main.zig");
    defer main_src.close();
    try std.testing.expect(std.mem.indexOf(u8, main_src.bytes, "releaseOutsideWindow") != null);
    try std.testing.expect(std.mem.indexOf(u8, main_src.bytes, "goldilocksScrollWindow") != null);
}

test "mmap: open file can be overwritten and truncated while mapped" {
    const path = "mmap_live_reload_test.md";
    const initial = "# Initial\nhello world\n";
    const updated = "# Updated\nshort\n";
    var fio = port_fs.TestIo.init();
    defer fio.deinit();
    const fio_io = fio.io();
    const fio_cwd = std.Io.Dir.cwd();
    try port_fs.writeFile(fio_io, fio_cwd, path, initial);
    defer port_fs.deleteFile(fio_io, fio_cwd, path);

    var mapped = try MappedFile.open(path);
    defer mapped.close();
    try std.testing.expectEqualStrings(initial, mapped.bytes);

    // Overwrite & truncate while `mapped` is still open (live-reload contract).
    try port_fs.writeFile(fio_io, fio_cwd, path, updated);

    var reopened = try MappedFile.open(path);
    defer reopened.close();
    try std.testing.expectEqualStrings(updated, reopened.bytes);
}

/// Release pages of `bytes` outside [keep_start, keep_end).
/// Ranges are page-aligned outward (keep window never shrinks); unaligned
/// slivers are kept resident. Best-effort: failures are silently ignored
/// since dropped pages fault back from the file. Zero allocations.
/// Platform note: on Linux this actively discards clean pages; on Darwin the
/// hint succeeds but clean file-backed pages are already implicitly
/// reclaimable, so mincore residency only drops under memory pressure.
/// Either way the mapping stays correct and zero-copy.
pub fn releaseOutsideWindow(bytes: []const u8, keep_start: usize, keep_end: usize) void {
    if (bytes.len < min_advise_bytes) return;
    if (builtin.os.tag == .windows) return;

    const ks = @min(keep_start, bytes.len);
    const ke = @min(@max(keep_end, ks), bytes.len);
    const base = @intFromPtr(bytes.ptr);
    const page = runtimePageSize();

    // Head: [0, alignDown(keep_start)) -- whole pages strictly before the window.
    const head_end = std.mem.alignBackward(usize, base + ks, page);
    if (head_end > base) {
        dontNeedRange(base, head_end - base);
    }

    // Tail: [alignUp(keep_end), len) -- whole pages strictly after the window.
    const tail_start = std.mem.alignForward(usize, base + ke, page);
    const end = base + bytes.len;
    if (tail_start < end) {
        dontNeedRange(tail_start, end - tail_start);
    }
}
