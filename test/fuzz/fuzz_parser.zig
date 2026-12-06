// Parser + line-scanner crash harness (issue #34).
//
// Built via `zig build fuzz` (see build.zig): a separate binary sharing
// only the platform-independent `read` core module with the ship binary,
// never installed by default, never shipped. Exercises simd.scanLines
// over the whole input, simd.scanRefDefs, plugin_cache collection/hashing,
// per-line parser.parseInlinesStream, parser.parseInlinesWithDefs (which
// drives math_detect island scanning), parser.decodeEntityAfterAmp, and a
// bounded layout.layoutViewport pass (which drives display math_detect,
// tables, lists, and code blocks) with fixed-size buffers. Fixed buffers
// mean a hostile input can truncate output but never OOM; every loop in
// the core advances an index, so completion here proves no crash/hang/OOM.
//
// Usage: zig build fuzz -Doptimize=ReleaseFast && ./zig-out/bin/fuzz-parser <file>
// Exit: 0 ok (prints one summary line), 1 usage, 2 unreadable, 3 over cap.
const std = @import("std");
const builtin = @import("builtin");
const read = @import("read");
const simd = read.simd;
const parser = read.parser;
const mmap = read.mmap;
const plugin_cache = read.plugin_cache;
const layout = read.layout;

const MAX_BYTES: usize = 16 << 20;
const MAX_LINES: usize = 220_000;
const TOKENS_PER_LINE: usize = 256;
const SPANS_PER_LINE: usize = 128;
const MAX_ENTITY_PROBES_PER_LINE: usize = 64;

const win_clock = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) std.os.windows.BOOL;
} else struct {};

fn nowNs() u64 {
    if (builtin.os.tag == .windows) {
        var count: i64 = 0;
        var freq: i64 = 1;
        _ = win_clock.QueryPerformanceCounter(&count);
        _ = win_clock.QueryPerformanceFrequency(&freq);
        if (freq <= 0 or count <= 0) return 0;
        return @intCast(@divTrunc(@as(u128, @intCast(count)) * 1_000_000_000, @as(u128, @intCast(freq))));
    } else {
        var ts: std.posix.timespec = undefined;
        _ = std.posix.system.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args_it = try std.process.Args.Iterator.initAllocator(init.args, std.heap.page_allocator);
    defer args_it.deinit();
    _ = args_it.next(); // skip exe name
    const path = args_it.next() orelse {
        std.debug.print("usage: fuzz-parser <file>\n", .{});
        std.process.exit(1);
    };

    // The reader's own zero-copy open: this also fuzzes the mmap cold path.
    var mf = mmap.MappedFile.open(path) catch {
        std.debug.print("unreadable: {s}\n", .{path});
        std.process.exit(2);
    };
    defer mf.close();
    const bytes = mf.bytes;
    if (bytes.len > MAX_BYTES) {
        std.debug.print("skip: {s} is {d} bytes (cap {d})\n", .{ path, bytes.len, MAX_BYTES });
        std.process.exit(3);
    }

    var lines_buf: [MAX_LINES]simd.Line = undefined;
    var fence = simd.FenceState{};

    const t0 = nowNs();
    const n_lines = simd.scanLines(bytes, &lines_buf, &fence);
    const t1 = nowNs();

    // Reference definitions over the (possibly truncated) line index.
    var refdefs: [simd.MAX_REF_DEFS]simd.RefDef = undefined;
    const n_refs = simd.scanRefDefs(bytes, lines_buf[0..n_lines], &refdefs);

    var checksum: u64 = 0;

    // Plugin fence detection, job collection, source slicing, and cache path formatting.
    const has_plugins = plugin_cache.hasPluginFences(bytes, lines_buf[0..n_lines]);
    checksum +%= @intFromBool(has_plugins);
    var jobs_buf: [plugin_cache.MAX_PLUGIN_JOBS]plugin_cache.PluginJob = undefined;
    const n_jobs = plugin_cache.collectPluginJobs(bytes, lines_buf[0..n_lines], "/tmp", &jobs_buf);
    for (jobs_buf[0..n_jobs]) |job| {
        checksum +%= job.hash ^ @as(u64, job.fence_line);
        const src = plugin_cache.fenceSource(bytes, lines_buf[0..n_lines], job.fence_line);
        checksum +%= src.len;
        var path_buf: [256]u8 = undefined;
        if (plugin_cache.cachePath("/tmp", job.renderer, job.hash, &path_buf)) |p| {
            checksum +%= p.len;
        }
    }

    // Inline stream + production inline span + entity decoding over every
    // indexed line with bounded buffers; slices are folded into a checksum
    // so the optimizer cannot delete the work.
    var tokens_buf: [TOKENS_PER_LINE]parser.Token = undefined;
    var spans_buf: [SPANS_PER_LINE]parser.InlineSpan = undefined;
    var total_tokens: usize = 0;
    var total_spans: usize = 0;
    for (lines_buf[0..n_lines]) |ln| {
        const base: usize = ln.offset;
        const end: usize = @min(base + @as(usize, ln.len), bytes.len);
        const line_slice = bytes[base..end];

        const n = parser.parseInlinesStream(ln.offset, line_slice, &tokens_buf);
        total_tokens += n;
        for (tokens_buf[0..n]) |tok| {
            checksum +%= @as(u64, @intCast(@intFromEnum(tok.kind)));
            checksum +%= @as(u64, tok.start) *% 31 +% tok.len;
            const slice = parser.tokenSlice(bytes, tok);
            checksum +%= slice.len;
        }

        // Production inline parser (also exercises math_detect.collectIslands
        // and rangeInSpan on lines containing `$`).
        const ns = parser.parseInlinesWithDefs(line_slice, &spans_buf, refdefs[0..n_refs]);
        total_spans += ns;
        for (spans_buf[0..ns]) |sp| {
            checksum +%= sp.text.len *% 17 +% @as(u64, @intFromBool(sp.style.math));
            if (sp.link_target) |lt| checksum +%= lt.len;
        }

        // HTML entity decoder over '&' candidates (bounded per line so
        // pathological '&'-only lines stay O(1)).
        var pos: usize = 0;
        var probes: usize = 0;
        while (probes < MAX_ENTITY_PROBES_PER_LINE) : (probes += 1) {
            const amp = std.mem.indexOfScalarPos(u8, line_slice, pos, '&') orelse break;
            const rest_end = @min(line_slice.len, amp + 1 + 40);
            var dec_buf: [8]u8 = undefined;
            const dec_len = parser.decodeEntityAfterAmp(line_slice[amp + 1 .. rest_end], &dec_buf);
            checksum +%= dec_len;
            checksum +%= parser.entityLengthAt(line_slice[0..rest_end], amp);
            pos = amp + 1;
        }
    }

    // Bounded viewport layout pass (exercises math_detect display blocks,
    // fence math tokens, tables, lists, code blocks, and cross-line joins).
    var entities = layout.EntityStore{};
    var join_buf: [layout.JOIN_BUF_LEN]u8 = undefined;
    var cmds_buf: [256]layout.DrawCommand = undefined;
    const n_cmds = layout.layoutViewport(bytes, lines_buf[0..n_lines], .{
        .window_width = 1000.0,
        .window_height = 800.0,
        .scroll_y = 0.0,
        .ref_defs = refdefs[0..n_refs],
        .entities = &entities,
        .join_buf = &join_buf,
    }, &cmds_buf);
    for (cmds_buf[0..n_cmds]) |cmd| {
        checksum +%= @as(u64, @intFromEnum(cmd.kind)) +% cmd.text.len;
    }

    const t2 = nowNs();

    const scan_us = (t1 - t0) / 1000;
    const total_us = (t2 - t0) / 1000;
    std.debug.print("ok: {s} bytes={d} lines={d} refs={d} tokens={d} spans={d} jobs={d} cmds={d} sum={x} scan_us={d} total_us={d}\n", .{
        path, bytes.len, n_lines, n_refs, total_tokens, total_spans, n_jobs, n_cmds, checksum, scan_us, total_us,
    });
}
