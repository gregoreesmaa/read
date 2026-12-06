const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const mmap = @import("core/mmap.zig");
const simd = @import("hot");
const parser = @import("core/parser.zig");
const layout = @import("layout/viewport.zig");
const damage = @import("layout/damage.zig");
const idle = @import("platform/idle.zig");
const help_overlay = @import("layout/help_overlay.zig");
const math_detect = @import("core/math_detect.zig");
const remote_policy = @import("core/remote_policy.zig");
const bridge = @import("platform/bridge.zig");
const plugin_cache = @import("core/plugin_cache.zig");
const port_clock = @import("core/port_clock.zig");
const port_fs = @import("core/port_fs.zig");

const DEFAULT_DOC =
    \\# Read
    \\
    \\An ultra-minimalist, zero-dependency, microsecond-grade Markdown reader.
    \\
    \\**Read** takes the opposite approach:
    \\
    \\- **Zero-copy memory mapping**: Files are mapped directly into virtual address space via `mmap`.
    \\- **SIMD block classification**: Over 15 million lines per second scanned in hardware vector registers.
    \\- **Virtualized Viewport**: Only lines physically on screen are tokenized and rendered.
    \\- **Zero dependencies**: No Electron, no Qt, no external bloat.
    \\
    \\## Keybindings
    \\
    \\- `j` / `k` : Scroll down / up
    \\- `Space` : Page down
    \\- `t` : Toggle Dark / Light theme
    \\- `q` : Quit
    \\
    \\> "Simplicity is a prerequisite for reliability."
    \\> — Edsger W. Dijkstra
    \\
    \\```zig
    \\// Microsecond SIMD vector classification
    \\const chunk: ByteVec = bytes[i..][0..VecSize].*;
    \\const matches: @Vector(VecSize, bool) = (chunk == nl_vec);
    \\```
    \\
    \\---
    \\Enjoy pure, distraction-free reading.
;

const MAX_LINES = 200_000;
const MAX_COMMANDS = 2048;

pub const MAX_SCROLLABLE_BLOCKS = layout.MAX_SCROLLABLE_BLOCKS;

pub const AppState = struct {
    bytes: []const u8 = "",
    mapped_file: ?mmap.MappedFile = null,
    lines: []simd.Line = &.{},
    line_count: usize = 0,
    window_width: f32 = 1000.0,
    window_height: f32 = 750.0,
    scroll_y: f32 = 0.0,
    max_scroll_y: f32 = 0.0,
    block_scroll_x: [MAX_SCROLLABLE_BLOCKS]f32 = [_]f32{0.0} ** MAX_SCROLLABLE_BLOCKS,
    block_max_scroll_x: [MAX_SCROLLABLE_BLOCKS]f32 = [_]f32{0.0} ** MAX_SCROLLABLE_BLOCKS,
    is_dark_theme: bool = true,
    /// Manual `t` override of the system appearance (#47). Null = following
    /// the system; set by `t`, cleared by the next system change (or launch).
    theme_override: ?bool = null,
    /// Remote-image privacy (issue #52): loads by default per #45, one-key
    /// toggle (`i`) drops all remote content to placeholders.
    remote_images: bool = remote_policy.RemoteEnabledDefault,
};

var g_app: AppState = .{};
// Caller-owned scratch for corrected ordered-list markers, reset per frame.
var g_markers: layout.OrderedMarkerStore = .{};
// Caller-owned scratch for decoded entities, reset per frame.
var g_entities: layout.EntityStore = .{};
// Cross-line reference joint scratch (frame-lived borrows like markers).
var g_joinbuf: layout.JoinStore = .{};
// Reference definitions scanned once per document load (cold path).
var g_refdefs: [simd.MAX_REF_DEFS]simd.RefDef = undefined;
var g_refdef_count: usize = 0;
// Headless command-stream probe flag (set by --dump-commands under TEST_HOOKS).
var g_dump_commands: bool = false;
// Latched when any remote image is laid out (sticky per document, reset on
// document load): drives the privacy indicator. Set inside gatedImageSize
// so even the cold metrics pass latches it before first paint.
var g_remote_seen: bool = false;

/// Privacy-gated image sizing (issue #52): blocked URLs report 0x0 so
/// layout takes the placeholder path AND — critically — the platform
/// loader is never asked (`platform_get_image_size` is what kicks async
/// loads, so gating here means no fetch is ever started for blocked
/// content). Local content passes straight through.
/// ZaTeX size query for live rendering (ship only): headless test builds
/// leave it null so math fences/islands fall back deterministically with
/// no dylib seeded (mirrors the launcher-callback-null pattern for async
/// plugins). Twin builds compile the math paths out regardless.
fn liveMathSizeFn() ?layout.MathSizeFn {
    // Headless determinism default: test builds fall back unless the
    // caller opts into live rendering via READ_LIVE_MATH (screenshot
    // suite math captures; same TEST_HOOKS-only env pattern as
    // ZATEX_TEST_DYLIB). Ship (test_hooks=false) folds this to live and
    // never consults the environment.
    if (build_options.test_hooks and std.c.getenv("READ_LIVE_MATH") == null) return null;
    return bridge.platform_math_size;
}

/// ZaTeX typed-error latch query for live rendering (issues #366/#377):
/// same gating as the size query above — null in headless tests and
/// compiled out in twin builds, so fallbacks stay deterministic there.
fn liveMathErrorFn() ?layout.MathErrorFn {
    // Same READ_LIVE_MATH opt-in as liveMathSizeFn above (paired fns must
    // agree: size-live with error-null would mis-mark fallback positions).
    if (build_options.test_hooks and std.c.getenv("READ_LIVE_MATH") == null) return null;
    return bridge.platform_math_last_error;
}

fn gatedImageSize(url: [*]const u8, url_len: c_int, out_w: *f32, out_h: *f32) callconv(.c) void {
    out_w.* = 0;
    out_h.* = 0;
    if (url_len <= 0) return;
    const slice = url[0..@as(usize, @intCast(url_len))];
    if (remote_policy.isRemoteUrl(slice)) g_remote_seen = true;
    if (remote_policy.blockedByPolicy(slice, g_app.remote_images)) return;
    // Per-document image-size memo (issue #385): metrics + draw used to
    // re-query every image every pass through the platform FFI. Hits
    // return the latched dims with no FFI round-trip; misses call
    // through once and latch — including the 0x0 (still loading/blocked
    // platform-side) outcome, so a loading image pays one query per
    // table cycle, not per pass. Keyed by URL bytes: the table is
    // reset on every document open (stale URLs must never pin), and a
    // byte compare guards wrap-around eviction.
    const key = @intFromPtr(url);
    var h: usize = key ^ (@as(usize, @intCast(url_len)) *% 0x9E3779B97F4A7C15);
    for (slice) |c| h = (h ^ c) *% 0x100000001B3;
    const idx = h % IMAGE_SIZE_CACHE_LEN;
    const slot = &g_image_size_cache[idx];
    if (slot.hit and slot.url_ptr == key and slot.url_len == slice.len and std.mem.eql(u8, slot.url_buf[0..slot.url_len], slice)) {
        out_w.* = slot.w;
        out_h.* = slot.h;
        return;
    }
    bridge.platform_get_image_size(url, url_len, out_w, out_h);
    slot.url_ptr = key;
    const take = @min(slice.len, slot.url_buf.len);
    @memcpy(slot.url_buf[0..take], slice[0..take]);
    slot.url_len = take;
    slot.w = out_w.*;
    slot.h = out_h.*;
    slot.hit = true;
}

/// Per-document image-size memo entry (issue #385): URL bytes plus the
/// last platform answer. 16 entries x ~272B in BSS; zero hot-path
/// allocations, zero ship-file cost (BSS).
const IMAGE_SIZE_CACHE_LEN: usize = 16;
const ImageSizeCacheEntry = struct {
    url_ptr: usize = 0,
    url_len: usize = 0,
    url_buf: [256]u8 = [_]u8{0} ** 256,
    w: f32 = 0,
    h: f32 = 0,
    hit: bool = false,
};
var g_image_size_cache: [IMAGE_SIZE_CACHE_LEN]ImageSizeCacheEntry = undefined;

/// Zero the image-size memo (document open): stale URLs must never pin.
fn imageSizeCacheReset() void {
    for (&g_image_size_cache) |*e| e.* = .{};
}

var g_lines_buffer: [MAX_LINES]simd.Line = undefined;
var g_commands_buffer: [MAX_COMMANDS]layout.DrawCommand = undefined;
// Scroll fast path (#384): the live document-space layout result one
// scroll frame produced, rented from the same static buffer as the full
// path (no second ring). Same-scroll damage repaints reuse it instead of
// re-running layout; scroll changes always re-lay out (the cache holds
// viewport-window rows only). Any content/config change invalidates via
// invalidateScrollCache below; the reuse check itself pins the full key.
var g_scroll_cache: layout.ScrollFrameCache = .{};
var g_scroll_cached_cmds: [MAX_COMMANDS]layout.DrawCommand = undefined;
// Scroll coalescing (#384): superseded precise deltas collapse per vsync.
// The platform already queues one draw per runloop pass; folding N raw
// deltas into one quantized target per tick keeps the displayed offset on
// whole device pixels without touching 1:1 feel (precise still snaps from
// the displayed offset, wheel still retargets the glide).
var g_pending_dy: f32 = 0.0;
var g_pending_precise: bool = false;
var g_pending_scroll: bool = false;
// Last invalidation key the platform saw: skip setNeedsDisplay when neither
// scroll/overshoot nor the frame counter moved (static screen, more==0).
var g_last_drawn_scroll: f32 = 0.0;
var g_last_drawn_overshoot: f32 = 0.0;

/// Scroll-cache content identity: pointer + length + first/last bytes.
/// Cheap (no hash walk); any edit, reload, or swap trips at least one leg.
fn scrollContentId() usize {
    var id: usize = @intFromPtr(g_app.bytes.ptr);
    id ^= g_app.bytes.len *% 0x9e3779b97f4a7c15;
    if (g_app.bytes.len > 0) {
        id ^= @as(usize, g_app.bytes[0]) *% 0xbf58476d1ce4e5b9;
        id ^= @as(usize, g_app.bytes[g_app.bytes.len - 1]) *% 0x94d049bb133111eb;
    }
    id ^= @as(usize, g_app.line_count) *% 0xda942042e4dd58b5;
    return id;
}

fn invalidateScrollCache() void {
    g_scroll_cache.invalidate();
}
// Per-frame layout memo tables (issue #385): math boxes keyed by tex
// slice, code-line segments keyed by (lang, line slice). Threaded into
// the render config in onDraw; metrics passes leave the config nulls so
// heights track rendering exactly through the shared query path. BSS,
// zero hot-path allocations, zero ship-file cost.
var g_math_box_cache: layout.MathBoxCache = undefined;
var g_token_cache: layout.TokenCache = undefined;
// Content-driven async plugin renders (issue #323, PR-1 Task 5). Per-doc
// job table plus the parallel path buffers Task 4's borrow side reads
// (slot index == job index; paths NUL-terminated in place for the outcome
// query, layout borrows [0..len]). Static BSS, zero hot-path allocations:
// the kick runs once per open (cold), the drain runs per frame only while
// a render child is in flight.
var g_plugin_jobs: [plugin_cache.MAX_PLUGIN_JOBS]plugin_cache.PluginJob = undefined;
var g_plugin_count: usize = 0;
// Layout-facing entry bundle (one 16-byte config field instead of three
// parallel slices). Rebuilt from the job table plus per-slot path buffers
// on every attach; BSS, zero ship-file cost.
var g_plugin_entries: [plugin_cache.MAX_PLUGIN_JOBS]layout.PluginEntry = undefined;
var g_plugin_path_bufs: [plugin_cache.MAX_PLUGIN_JOBS][256]u8 = undefined;
var g_plugin_path_lens: [plugin_cache.MAX_PLUGIN_JOBS]u8 = [_]u8{0} ** plugin_cache.MAX_PLUGIN_JOBS;
// Precomputed fence ends, stamped by pluginStampFenceEnds at open/seeding
// (issue #385): threaded into the entry bundle on every attach so layout
// skips the per-frame fence-body walk. BSS, zero ship-file cost.
var g_plugin_fence_ends: [plugin_cache.MAX_PLUGIN_JOBS]usize = [_]usize{0} ** plugin_cache.MAX_PLUGIN_JOBS;
var g_plugin_launched: [plugin_cache.MAX_PLUGIN_JOBS]bool = [_]bool{false} ** plugin_cache.MAX_PLUGIN_JOBS;
var g_plugin_inflight: u8 = 0;
// Previously tracked children orphaned by a document swap: still reaped by
// the drain (never left behind), never queried.
var g_plugin_orphans: u8 = 0;
const PLUGIN_RENDERER_COUNT: usize = std.meta.fields(plugin_cache.Renderer).len;
// Session probe verdicts (once per renderer per session) plus pending flags
// and sentinel outfile paths for the in-flight probe child.
var g_plugin_probe: [PLUGIN_RENDERER_COUNT]?bool = [_]?bool{null} ** PLUGIN_RENDERER_COUNT;
var g_plugin_probe_pending: [PLUGIN_RENDERER_COUNT]bool = [_]bool{false} ** PLUGIN_RENDERER_COUNT;
var g_plugin_probe_out: [PLUGIN_RENDERER_COUNT][256]u8 = undefined;
var g_plugin_probe_out_len: [PLUGIN_RENDERER_COUNT]u8 = [_]u8{0} ** PLUGIN_RENDERER_COUNT;
// Per-renderer probe sequence: sentinel leaves are unique per launch
// (`probe-<hh>.src/.out`) because the outcome ring returns its
// lowest-index path match — a reused sentinel would read a previous
// generation's verdict. Staged src files are reaped by the launcher;
// superseded outs are unlinked best-effort at the next probe launch.
var g_plugin_probe_seq: [PLUGIN_RENDERER_COUNT]u8 = [_]u8{0} ** PLUGIN_RENDERER_COUNT;
// Stable per-renderer paths: cache dir, render shim (the child entry
// point), probe shim. Rebuilt every open; valid across drains.
var g_plugin_dir_bufs: [PLUGIN_RENDERER_COUNT][512]u8 = undefined;
var g_plugin_dir_lens: [PLUGIN_RENDERER_COUNT]u8 = [_]u8{0} ** PLUGIN_RENDERER_COUNT;
var g_plugin_shim_render: [PLUGIN_RENDERER_COUNT][256]u8 = undefined;
var g_plugin_shim_render_len: [PLUGIN_RENDERER_COUNT]u8 = [_]u8{0} ** PLUGIN_RENDERER_COUNT;
var g_plugin_probe_shim: [PLUGIN_RENDERER_COUNT][256]u8 = undefined;
var g_plugin_probe_shim_len: [PLUGIN_RENDERER_COUNT]u8 = [_]u8{0} ** PLUGIN_RENDERER_COUNT;
var g_plugin_root_buf: [512]u8 = undefined;
var g_plugin_root_len: usize = 0;
var g_plugin_helper_buf: [1024]u8 = undefined;
// Executable path (argv[0]) for bundle-Resources helper resolution.
var g_exe_path_buf: [2048]u8 = undefined;
var g_exe_path: []const u8 = "";
var g_scroll_lock: layout.ScrollLockState = .{};
// Gesture conditioning (#31): precise 1:1 untouched, wheel jitter
// quantized. Edge rubber-band overshoot.
var g_gesture_filter: layout.GestureFilter = .{};
var g_edge: layout.EdgeSpring = .{};
// Smooth-scroll animation state: inputs retarget, a 120Hz platform tick
// eases g_app.scroll_y (displayed) toward the target. Anchor jumps and
// resizes snap both so they stay 1:1.
var g_smooth: layout.SmoothScroll = .{};
// Display text scaling (system size class) and the OS Reduce Motion
// switch, both pushed by the platform via onDisplay.
var g_text_scale: layout.TextScale = .{};
var g_reduce_motion: bool = false;

/// Retarget the animated scroll offset and arm the platform tick while the
/// displayed offset is still settling. No-op when already settled.
/// Under Reduce Motion every step lands synchronously instead.
fn retargetScroll(target: f32) void {
    if (g_reduce_motion) {
        snapScroll(target);
        // Synchronous landing (see snapScroll): the tick edge never fires.
        // Reduce Motion takes the synchronous path (issue #388): release
        // here instead so keyboard/anchor jumps still shrink RSS. Zero
        // extra cost on the animated path (this branch never runs there).
        releaseSettledPages();
        return;
    }
    g_smooth.setTarget(target, g_app.max_scroll_y);
    if (!g_smooth.settled()) bridge.platform_smooth_kick();
}

/// Snap displayed and target offsets together (anchor jumps, resizes,
/// startup offsets): no animation, never diverged.
fn snapScroll(v: f32) void {
    g_smooth.snapTo(v, g_app.max_scroll_y);
    g_app.scroll_y = g_smooth.current;
}

/// Coalesced re-measure batch (issue #386): every async arrival (image
/// decode, plugin completion) notes here instead of walking metrics
/// inline. The drain below runs exactly one `updateDocumentMetrics` walk
/// per frame no matter how many arrivals landed, then absorbs the summed
/// above-viewport delta in a single snap. Static BSS; zero allocations.
var g_metrics_batch: layout.MetricsCoalescer = .{};

/// Drain one frame's arrival batch: a single metrics walk plus the summed
/// above-viewport shift (same anchor math as the old per-arrival path, so
/// final scroll offset and laid-out images are identical). Returns true
/// when a walk ran (caller repaints once: AppKit coalesces repeats).
fn drainMetricsBatch() bool {
    if (!g_metrics_batch.drain()) return false;
    updateDocumentMetrics();
    const d = g_metrics_batch.takeDelta();
    if (d != 0.0) snapScroll(g_app.scroll_y + d);
    return true;
}

/// Async image natural sizes landed (platform completion): batch into the
/// frame's re-measure instead of walking metrics inline (issue #386: 16
/// staggered arrivals cost 16 walks; now one). The metrics resync still
/// happens before the repaint — the drain runs synchronously here when
/// called outside a tick — so the draw uses fresh geometry and content
/// below doesn't jump. The platform computes the delta from its last drawn
/// rect (same laidOutImageHeight/above-viewport math, pinned by contract
/// tests in controls_test.zig — see the scrollbar mirror precedent).
/// Cold path: at most one metrics walk; zero allocations. No animation —
/// snapScroll lands it synchronously and clamps to the fresh max.
fn onImagesChanged(delta_above: f32) callconv(.c) void {
    imageSizeCacheReset();
    g_metrics_batch.noteArrival(delta_above);
    if (drainMetricsBatch()) bridge.platform_request_redraw();
}

// ---------------------------------------------------------------------------
// Content-driven async plugin renders (issue #323, PR-1 Task 5).
// At open the kick builds the per-doc job table, stats cache hits to ready,
// probes each distinct renderer once per session through a probe shim, and
// launches queued renders FIFO (at most 8 in flight, mirroring
// PLUGIN_MAX_INFLIGHT in macos.m) through per-renderer render shims. Both
// shims exec the helper script, so tool knowledge stays in
// scripts/read-plugin-render.sh, never in the binary. Completions drain per
// frame from onTick only while a child is in flight (0% CPU when static);
// every resolved job marks ready/failed via pluginOutcomeFor and
// reconverges through onImagesChanged. Read-test/headless binaries skip the
// kick, so fences stay deterministic code cards there.
// ---------------------------------------------------------------------------

/// Max render children in flight; mirrors PLUGIN_MAX_INFLIGHT in macos.m
/// against the 16-entry job table (overflow stays queued).
const PLUGIN_INFLIGHT_MAX: u8 = 8;

/// `<dir>/src-<hex>.txt`: staged fence source bytes beside the cached PNG.
/// The launcher unlinks it at reap. Pure string math, unit-tested. Hex via
/// the shared plugin_cache.hex16 (one nibble loop in ship, not two).
fn pluginSidecarPath(dir: []const u8, hash: u64, out: []u8) ?[]u8 {
    const pre = "/src-";
    const ext = ".txt";
    if (dir.len + pre.len + 16 + ext.len > out.len) return null;
    var s: usize = 0;
    @memcpy(out[s..][0..dir.len], dir);
    s += dir.len;
    @memcpy(out[s..][0..pre.len], pre);
    s += pre.len;
    var hex: [16]u8 = undefined;
    plugin_cache.hex16(hash, &hex);
    @memcpy(out[s..][0..16], hex[0..]);
    s += 16;
    @memcpy(out[s..][0..ext.len], ext);
    s += ext.len;
    return out[0..s];
}

/// Five-part join for generated script bodies (single length check).
fn pluginJoin5(a: []const u8, b: []const u8, c: []const u8, d: []const u8, e: []const u8, out: []u8) ?[]u8 {
    if (a.len + b.len + c.len + d.len + e.len > out.len) return null;
    const parts = [_][]const u8{ a, b, c, d, e };
    var s: usize = 0;
    for (parts) |part| {
        @memcpy(out[s..][0..part.len], part);
        s += part.len;
    }
    return out[0..s];
}

/// True when the helper path embeds safely in double quotes (the generated
/// shims never interpret it, only exec through it).
fn pluginHelperQuotable(helper: []const u8) bool {
    if (helper.len == 0) return false;
    for (helper) |c| {
        if (c == '"' or c == '$' or c == '`' or c == '\\' or c == '\n') return false;
    }
    return true;
}

/// Render shim body: runs `helper render <name>` on the launcher's
/// (srcfile, outfile) args. Pure, unit-tested.
fn pluginRenderShim(helper: []const u8, name: []const u8, out: []u8) ?[]u8 {
    if (!pluginHelperQuotable(helper) or name.len == 0) return null;
    return pluginJoin5("#!/bin/sh\nexec \"", helper, "\" render ", name, " \"$1\" \"$2\"\n", out);
}

/// Probe shim body: answers `helper probe <name>` and copies the staged
/// bytes to the sentinel outfile on success, so the outcome channel (exit
/// 0 plus a fresh nonzero outfile) carries probe truth with no new FFI.
/// Pure, unit-tested.
fn pluginProbeShim(helper: []const u8, name: []const u8, out: []u8) ?[]u8 {
    if (!pluginHelperQuotable(helper) or name.len == 0) return null;
    return pluginJoin5("#!/bin/sh\nH=\"", helper, "\"\nif \"$H\" probe ", name, "; then cp \"$1\" \"$2\"; else exit 1; fi\n", out);
}

/// Fill the per-doc table plus path buffers from the scan (cold, per open).
/// Truncation at MAX_PLUGIN_JOBS is explicit here: fences past 16 stay
/// plain code (naive by absence — no layout cap exists downstream).
/// NUL-terminates each path in place for the outcome query (layout borrows
/// [0..len]). Returns the row count. Unit-tested.
fn pluginResolvePaths(
    bytes: []const u8,
    lines: []const simd.Line,
    cache_root: []const u8,
    jobs: []plugin_cache.PluginJob,
    bufs: [][256]u8,
    lens: []u8,
) usize {
    // collectPluginJobs caps at min(jobs.len, MAX_PLUGIN_JOBS) internally,
    // so n needs no second min here (the old cap/take pair was identity).
    // bufs tracks jobs 1:1 at every in-tree caller (16 slots each), so the
    // old `i < bufs.len` guard was provably dead; index directly.
    const n = plugin_cache.collectPluginJobs(bytes, lines, cache_root, jobs);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        lens[i] = 0;
        if (plugin_cache.cachePath(cache_root, jobs[i].renderer, jobs[i].hash, &bufs[i])) |p| {
            if (p.len < bufs[i].len) {
                lens[i] = @intCast(p.len);
                bufs[i][p.len] = 0;
            }
        }
    }
    return n;
}

/// Stamp the precomputed fence ends onto the layout-facing entry bundle
/// (issue #385): one inline walk per row from its `fence_line` to the
/// matching `code_fence_end` (first wins, mirroring the old per-frame
/// scan), so render/height/refine skip the per-frame body walk. Cold
/// path (open/seeding); rows keep document order.
fn pluginStampFenceEnds(
    lines: []const simd.Line,
    jobs: []const plugin_cache.PluginJob,
    entries: []layout.PluginEntry,
    count: usize,
) void {
    const take = @min(count, @min(jobs.len, entries.len));
    var i: usize = 0;
    while (i < take) : (i += 1) {
        var j: usize = jobs[i].fence_line + 1;
        while (j < lines.len and lines[j].block_type != .code_fence_end) : (j += 1) {}
        entries[i].fence_end = j;
    }
}

/// Cache root for rendered PNGs (`<root>/read/plugins/<name>/<hex>.png`):
/// `$HOME/Library/Caches` (the NSCachesDirectory default outside a
/// sandbox), else a `$TMPDIR`/`/tmp` fallback. Cold path only.
fn pluginCacheRoot(out: []u8) ?[]u8 {
    if (std.c.getenv("HOME")) |z| {
        // Const view: shares the [*:0]const u8 span instantiation instead
        // of emitting a second one for the mutable getenv pointer.
        const home = std.mem.span(@as([*:0]const u8, z));
        const tail = "/Library/Caches";
        if (home.len == 0 or home.len + tail.len > out.len) return null;
        @memcpy(out[0..home.len], home);
        @memcpy(out[home.len..][0..tail.len], tail);
        return out[0 .. home.len + tail.len];
    }
    const tmp = if (std.c.getenv("TMPDIR")) |z| std.mem.span(@as([*:0]const u8, z)) else "/tmp";
    const sub = "/read-plugin-cache";
    if (tmp.len == 0 or tmp.len + sub.len > out.len) return null;
    @memcpy(out[0..tmp.len], tmp);
    @memcpy(out[tmp.len..][0..sub.len], sub);
    return out[0 .. tmp.len + sub.len];
}

/// `<root>/read/plugins/<name>` (renderer name via @tagName, so follow-up
/// rows need no new table here). Pure, cold path.
fn pluginRendererDir(root: []const u8, name: []const u8, out: []u8) ?[]u8 {
    const mid = "/read/plugins/";
    if (root.len + mid.len + name.len > out.len) return null;
    var s: usize = 0;
    @memcpy(out[s..][0..root.len], root);
    s += root.len;
    @memcpy(out[s..][0..mid.len], mid);
    s += mid.len;
    @memcpy(out[s..][0..name.len], name);
    s += name.len;
    return out[0..s];
}

/// `<dir>/<leaf>` for sentinel sidecar names. Pure, cold path.
fn pluginChildPath(dir: []const u8, leaf: []const u8, out: []u8) ?[]u8 {
    if (dir.len + 1 + leaf.len > out.len) return null;
    @memcpy(out[0..dir.len], dir);
    out[dir.len] = '/';
    @memcpy(out[dir.len + 1 ..][0..leaf.len], leaf);
    return out[0 .. dir.len + 1 + leaf.len];
}

/// Copy a path into a stable buffer with NUL termination for FFI calls.
fn pluginStoreNul(dst: []u8, len_out: *u8, s: []const u8) bool {
    if (s.len == 0 or s.len + 1 > dst.len or s.len > 255) return false;
    @memcpy(dst[0..s.len], s);
    dst[s.len] = 0;
    len_out.* = @intCast(s.len);
    return true;
}

/// Unlink a NUL-terminated path (best effort). Windows: DeleteFileW
/// (std.c.unlink may not link there); POSIX: libc unlink.
fn deletePathZ(path_z: [*:0]const u8) void {
    if (comptime builtin.os.tag == .windows) {
        var path_w: [1024:0]u16 = undefined;
        const wlen = std.unicode.utf8ToUtf16Le(&path_w, std.mem.span(path_z)) catch return;
        path_w[wlen] = 0;
        _ = DeleteFileW(@ptrCast(&path_w));
    } else {
        _ = std.c.unlink(path_z);
    }
}

/// mkdir, tolerating EEXIST (verified by open: a pre-existing dir passes).
/// Windows: CreateDirectoryW + existence probe (forward slashes accepted).
fn pluginEnsureDir(path_z: [*:0]const u8) bool {
    if (comptime builtin.os.tag == .windows) {
        var path_w: [1024:0]u16 = undefined;
        const wlen = std.unicode.utf8ToUtf16Le(&path_w, std.mem.span(path_z)) catch return false;
        path_w[wlen] = 0;
        if (CreateDirectoryW(@ptrCast(&path_w), null) != 0) return true;
        var ad: WIN32_FILE_ATTRIBUTE_DATA = undefined;
        return GetFileAttributesExW(@ptrCast(&path_w), 0, &ad) != 0;
    } else {
        if (std.c.mkdir(path_z, 0o755) == 0) return true;
        const fd = std.posix.openat(std.posix.AT.FDCWD, std.mem.span(path_z), .{ .ACCMODE = .RDONLY }, 0) catch return false;
        _ = std.c.close(fd);
        return true;
    }
}

extern "kernel32" fn CreateDirectoryW(lpPathName: [*:0]const u16, lpSecurityAttributes: ?*anyopaque) callconv(.winapi) c_int;
const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: [2]u32,
    ftLastAccessTime: [2]u32,
    ftLastWriteTime: [2]u32,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
};
comptime {
    std.debug.assert(@sizeOf(WIN32_FILE_ATTRIBUTE_DATA) == 36);
}
extern "kernel32" fn GetFileAttributesExW(lpFileName: [*:0]const u16, fInfoLevelId: u32, lpFileInformation: *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) c_int;

/// mkdir -p for the three plugin levels under root. Cold path only.
fn pluginMkdirAll(root: []const u8, dir: []const u8) bool {
    var lvl: [1024:0]u8 = [_:0]u8{0} ** 1024;
    for ([_][]const u8{ "/read", "/read/plugins" }) |sfx| {
        if (root.len + sfx.len + 1 > lvl.len) return false;
        @memcpy(lvl[0..root.len], root);
        @memcpy(lvl[root.len..][0..sfx.len], sfx);
        lvl[root.len + sfx.len] = 0;
        const z: [*:0]const u8 = @ptrCast(&lvl[0]);
        if (!pluginEnsureDir(z)) return false;
    }
    if (dir.len + 1 > lvl.len) return false;
    @memcpy(lvl[0..dir.len], dir);
    lvl[dir.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&lvl[0]);
    return pluginEnsureDir(z);
}

/// Cache-hit probe: the PNG exists and is nonzero (fresh renders carry the
/// exit-status dimension too, validated at reap and reported by outcome).
/// Portable: direct statx(AT_EMPTY_PATH) on Linux (std.c.fstat is void
/// there in Zig 0.16), GetFileAttributesExW on Windows (no openat there),
/// libc fstat elsewhere.
fn pluginCacheFileReady(path: []const u8) bool {
    if (comptime builtin.os.tag == .windows) {
        var path_w: [1024:0]u16 = undefined;
        const wlen = std.unicode.utf8ToUtf16Le(&path_w, path) catch return false;
        path_w[wlen] = 0;
        var ad: WIN32_FILE_ATTRIBUTE_DATA = undefined;
        if (GetFileAttributesExW(@ptrCast(&path_w), 0, &ad) == 0) return false;
        return (@as(u64, ad.nFileSizeHigh) << 32 | ad.nFileSizeLow) > 0;
    } else {
        const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0) catch return false;
        defer _ = std.c.close(fd);
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var sx = std.mem.zeroes(linux.Statx);
            const err = linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &sx));
            if (err != .SUCCESS or !sx.mask.SIZE) return false;
            return sx.size > 0;
        } else {
            var st: std.c.Stat = undefined;
            if (std.c.fstat(fd, &st) != 0) return false;
            return st.size > 0;
        }
    }
}

/// Stage bytes to an absolute path (src sidecars, shims). Cold path only.
/// Windows: CreateFileW + WriteFile (no openat there).
fn pluginWriteFile(path_z: [*:0]const u8, data: []const u8) bool {
    if (comptime builtin.os.tag == .windows) {
        var path_w: [1024:0]u16 = undefined;
        const wlen = std.unicode.utf8ToUtf16Le(&path_w, std.mem.span(path_z)) catch return false;
        path_w[wlen] = 0;
        const fh = CreateFileW(@ptrCast(&path_w), 0x40000000, 0, null, 2, 0x80, null); // CREATE_ALWAYS
        if (fh == null or fh == INVALID_HANDLE_VALUE) return false;
        defer _ = CloseHandle(fh.?);
        var off: usize = 0;
        while (off < data.len) {
            var wrote: u32 = 0;
            const rest: u32 = @intCast(@min(data.len - off, std.math.maxInt(u32)));
            if (WriteFile(fh.?, data[off..].ptr, rest, &wrote, null) == 0) return false;
            if (wrote == 0) return false;
            off += wrote;
        }
        return true;
    } else {
        const fd = std.posix.openat(std.posix.AT.FDCWD, std.mem.span(path_z), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) catch return false;
        defer _ = std.c.close(fd);
        var off: usize = 0;
        while (off < data.len) {
            const w = std.c.write(fd, data[off..].ptr, data.len - off);
            if (w <= 0) return false;
            off += @intCast(w);
        }
        return true;
    }
}

/// Resolve the renderer driver script: `$READ_PLUGIN_RENDERER`, then the
/// app-bundle Resources copy beside the executable (verified present),
/// then PATH. Cold path only.
fn pluginHelperPath(out: []u8) ?[]u8 {
    if (std.c.getenv("READ_PLUGIN_RENDERER")) |z| {
        const v = std.mem.span(@as([*:0]const u8, z));
        if (v.len == 0 or v.len >= out.len) return null;
        @memcpy(out[0..v.len], v);
        return out[0..v.len];
    }
    // The bare PATH fallback is the tail of the bundle-relative literal
    // (one cstring in ship, not two): `tail[trix..]`.
    const tail = "/../Resources/read-plugin-render.sh";
    const trix = comptime std.mem.indexOf(u8, tail, "read-plugin-render.sh").?;
    const bare = tail[trix..];
    if (g_exe_path.len > 0) {
        // Manual rscan: shares no generic instantiation for one cold use.
        var li: ?usize = null;
        var k = g_exe_path.len;
        while (k > 0) {
            k -= 1;
            if (g_exe_path[k] == '/') {
                li = k;
                break;
            }
        }
        if (li) |slash| {
            const dir = g_exe_path[0..slash];
            if (dir.len + tail.len < out.len) {
                @memcpy(out[0..dir.len], dir);
                @memcpy(out[dir.len..][0..tail.len], tail);
                const cand = out[0 .. dir.len + tail.len];
                if (pluginCacheFileReady(cand)) return cand;
            }
        }
    }
    if (bare.len >= out.len) return null;
    @memcpy(out[0..bare.len], bare);
    return out[0..bare.len];
}

/// Demote a renderer's queued jobs to naive (prerequisites unmet: no job,
/// no indicator, no retry this session).
fn pluginMarkNaive(r: usize) void {
    var i: usize = 0;
    while (i < g_plugin_count) : (i += 1) {
        if (@intFromEnum(g_plugin_jobs[i].renderer) == r and g_plugin_jobs[i].state == .queued) {
            g_plugin_jobs[i].state = .naive;
        }
    }
}

/// Write one shim script (render or probe entry point) under dir and mark
/// it executable. The stable path persists for later launches.
/// Hash-skip (#390): when a shim with identical bytes already exists, keep
/// it — no rewrite, no chmod, no mtime churn for watchers or Time Machine.
fn pluginWriteShim(dir: []const u8, name: []const u8, helper: []const u8, probe: bool, stable: []u8, stable_len: *u8) bool {
    const infix = if (probe) "/probe-" else "/run-";
    const ext = ".sh";
    if (dir.len + infix.len + name.len + ext.len + 1 > stable.len) return false;
    var s: usize = 0;
    @memcpy(stable[s..][0..dir.len], dir);
    s += dir.len;
    @memcpy(stable[s..][0..infix.len], infix);
    s += infix.len;
    @memcpy(stable[s..][0..name.len], name);
    s += name.len;
    @memcpy(stable[s..][0..ext.len], ext);
    s += ext.len;
    stable[s] = 0;
    stable_len.* = @intCast(s);
    const path_z: [*:0]const u8 = @ptrCast(&stable[0]);
    var body: [2048]u8 = undefined;
    const text = if (probe) pluginProbeShim(helper, name, &body) else pluginRenderShim(helper, name, &body);
    const t = text orelse return false;
    if (pluginFileContentMatches(stable[0..s], t)) return true;
    if (!pluginWriteFile(path_z, t)) return false;
    // Windows: no chmod (CreateFile ACLs already permit execution; the
    // shims never execute there — probes demote before launching).
    if (comptime builtin.os.tag == .windows) return true;
    if (std.c.chmod(path_z, 0o755) != 0) return false;
    return true;
}

/// File size via statx on Linux (std.c.Stat is void there in Zig 0.16),
/// libc fstat elsewhere.
fn pluginFdSize(fd: std.posix.fd_t) ?u64 {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var sx = std.mem.zeroes(linux.Statx);
        const err = linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &sx));
        if (err != .SUCCESS or !sx.mask.SIZE) return null;
        return sx.size;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0) return null;
        return @intCast(st.size);
    }
}

/// mtime seconds by path; statx on Linux, libc stat elsewhere.
fn pluginMtimeSec(path_z: [*:0]const u8) ?i64 {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var sx = std.mem.zeroes(linux.Statx);
        const err = linux.errno(linux.statx(linux.AT.FDCWD, path_z, 0, .{ .MTIME = true }, &sx));
        if (err != .SUCCESS or !sx.mask.MTIME) return null;
        return sx.mtime.sec;
    } else {
        var st: std.c.Stat = undefined;
        if (pluginStat(path_z, &st) != 0) return null;
        return st.mtime().sec;
    }
}

/// True when the file at `path` holds exactly `want` bytes. Pure read
/// probe for the shim hash-skip: a missing/unreadable file reads as
/// different (rewrite path), never as equal.
fn pluginFileContentMatches(path: []const u8, want: []const u8) bool {
    if (comptime builtin.os.tag == .windows) return false;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0) catch return false;
    defer _ = std.c.close(fd);
    if ((pluginFdSize(fd) orelse return false) != want.len) return false;
    var off: usize = 0;
    var buf: [512]u8 = undefined;
    while (off < want.len) {
        const n = std.c.read(fd, &buf, @min(buf.len, want.len - off));
        if (n <= 0) return false;
        const got: usize = @intCast(n);
        if (!std.mem.eql(u8, buf[0..got], want[off..][0..got])) return false;
        off += got;
    }
    return true;
}

/// Launch one probe child for renderer `r` (once per session): the probe
/// shim answers `helper probe <name>` and copies the staged bytes to the
/// sentinel outfile on success, so the outcome channel carries probe truth.
/// Unresolvable helpers demote to naive without launching.
fn pluginLaunchProbe(r: usize) void {
    const renderer: plugin_cache.Renderer = @enumFromInt(r);
    const name = @tagName(renderer);
    // Every setup failure demotes identically with no later side effect,
    // so all arms break to one shared tail (binary budget) instead of
    // each carrying its own demote call.
    fail: {
        const helper = pluginHelperPath(g_plugin_helper_buf[0..]) orelse break :fail;
        const root = g_plugin_root_buf[0..g_plugin_root_len];
        var dbuf: [512]u8 = undefined;
        const dir = pluginRendererDir(root, name, &dbuf) orelse break :fail;
        if (!pluginStoreNul(g_plugin_dir_bufs[r][0..], &g_plugin_dir_lens[r], dir)) break :fail;
        if (!pluginMkdirAll(root, dir)) break :fail;
        if (!pluginWriteShim(dir, name, helper, false, g_plugin_shim_render[r][0..], &g_plugin_shim_render_len[r])) break :fail;
        if (!pluginWriteShim(dir, name, helper, true, g_plugin_probe_shim[r][0..], &g_plugin_probe_shim_len[r])) break :fail;
        // Unique sentinel leaves per launch (see g_plugin_probe_seq): never
        // reuse a path within the session. Drop the superseded outfile, if any.
        if (g_plugin_probe_out_len[r] > 0) {
            const prev_z: [*:0]const u8 = @ptrCast(&g_plugin_probe_out[r][0]);
            deletePathZ(prev_z);
            g_plugin_probe_out_len[r] = 0;
        }
        const seq = g_plugin_probe_seq[r];
        g_plugin_probe_seq[r] +|= 1;
        // One leaf buffer for both `probe-<hh>.<ext>` sentinels (src/out
        // differ only in the extension): the src path lands in tmp first,
        // so patching the tail for out cannot disturb it. Hex via the
        // shared hex16 (a sub-256 value renders as 14 zeros + 2 digits).
        var hex: [16]u8 = undefined;
        plugin_cache.hex16(seq, &hex);
        var leaf: [12]u8 = .{ 'p', 'r', 'o', 'b', 'e', '-', 0, 0, '.', 's', 'r', 'c' };
        leaf[6] = hex[14];
        leaf[7] = hex[15];
        var tmp: [1024:0]u8 = [_:0]u8{0} ** 1024;
        const src = pluginChildPath(dir, leaf[0..], tmp[0..512]) orelse break :fail;
        tmp[src.len] = 0;
        const src_z: [*:0]const u8 = @ptrCast(&tmp[0]);
        if (!pluginWriteFile(src_z, "probe\n")) break :fail;
        leaf[9] = 'o';
        leaf[10] = 'u';
        leaf[11] = 't';
        const out = pluginChildPath(dir, leaf[0..], tmp[512..]) orelse {
            deletePathZ(src_z);
            break :fail;
        };
        if (!pluginStoreNul(g_plugin_probe_out[r][0..], &g_plugin_probe_out_len[r], out)) {
            deletePathZ(src_z);
            break :fail;
        }
        const shim_z: [*:0]const u8 = @ptrCast(&g_plugin_probe_shim[r][0]);
        const out_z: [*:0]const u8 = @ptrCast(&g_plugin_probe_out[r][0]);
        const rc = bridge.launchPluginRender(shim_z, src_z, out_z);
        if (rc == 1) {
            g_plugin_probe_pending[r] = true;
            g_plugin_inflight += 1;
            return;
        }
        deletePathZ(src_z);
        deletePathZ(out_z);
        // 0: table momentarily full; jobs stay queued and the next drain
        // retries the probe structurally. -1: shim unlaunchable, demote.
        if (rc == 0) return;
    }
    pluginMarkNaive(r);
}

/// Launch queued renders FIFO while in flight stays under the cap. Stages
/// each fence's source bytes to its `src-<hex>.txt` sidecar first (owned by
/// the launcher from a 1 return until reap). A rejected launch (0) stops
/// the sweep for this pass; a failed one (-1) marks that job failed.
noinline fn pluginLaunchQueued() void {
    var i: usize = 0;
    outer: while (i < g_plugin_count) : (i += 1) {
        const job = &g_plugin_jobs[i];
        if (job.state != .queued or g_plugin_launched[i]) continue;
        const r: usize = @intFromEnum(job.renderer);
        // Verdict true implies the probe wrote this renderer's shim, but
        // never launch through an unwritten entry point.
        if (r >= PLUGIN_RENDERER_COUNT or g_plugin_probe[r] != true) continue;
        // Deduplicate concurrent identical fences: piggyback on an earlier
        // job with the same (renderer, hash) instead of spawning a duplicate
        // child that would race on the shared sidecar/cache PNG.
        for (g_plugin_jobs[0..i]) |prev| {
            if (prev.renderer == job.renderer and prev.hash == job.hash and
                (prev.state == .rendering or prev.state == .ready or prev.state == .failed))
            {
                job.state = prev.state;
                continue :outer;
            }
        }
        if (g_plugin_inflight >= PLUGIN_INFLIGHT_MAX) continue;
        if (g_plugin_shim_render_len[r] == 0 or g_plugin_dir_lens[r] == 0) continue;
        const dir = g_plugin_dir_bufs[r][0..g_plugin_dir_lens[r]];
        var staging: [512:0]u8 = undefined;
        const src = pluginSidecarPath(dir, job.hash, staging[0..511]) orelse {
            job.state = .failed;
            continue;
        };
        staging[src.len] = 0;
        const src_z: [*:0]const u8 = @ptrCast(&staging[0]);
        const bytes = plugin_cache.fenceSource(g_app.bytes, g_app.lines[0..g_app.line_count], job.fence_line);
        if (!pluginWriteFile(src_z, bytes)) {
            job.state = .failed;
            continue;
        }
        const out_z: [*:0]const u8 = @ptrCast(&g_plugin_path_bufs[i][0]);
        const shim_z: [*:0]const u8 = @ptrCast(&g_plugin_shim_render[r][0]);
        const rc = bridge.launchPluginRender(shim_z, src_z, out_z);
        if (rc == 1) {
            job.state = .rendering;
            g_plugin_launched[i] = true;
            g_plugin_inflight += 1;
        } else {
            // Nothing transferred on these paths: the staged sidecar is
            // still ours, so remove it here (the launcher unlinks only
            // what a 1 return took over).
            deletePathZ(src_z);
            if (rc == 0) break;
            job.state = .failed;
        }
    }
    if (g_plugin_inflight > 0) bridge.platform_smooth_kick();
}

/// Probe unknown renderers present in the table (once per session), demote
/// known-absent renderers to naive, then launch queued renders FIFO.
fn pluginProbeAndLaunch() void {
    var r: usize = 0;
    while (r < PLUGIN_RENDERER_COUNT) : (r += 1) {
        if (g_plugin_probe[r] == false) {
            pluginMarkNaive(r);
        } else if (g_plugin_probe[r] == null and !g_plugin_probe_pending[r]) {
            var present = false;
            var i: usize = 0;
            while (i < g_plugin_count) : (i += 1) {
                if (@intFromEnum(g_plugin_jobs[i].renderer) == r and g_plugin_jobs[i].state == .queued) {
                    present = true;
                    break;
                }
            }
            if (present) pluginLaunchProbe(r);
        }
    }
    pluginLaunchQueued();
}

/// Per-frame reap drain: poll completions, resolve probe plus render
/// outcomes promptly by path (the ring returns its lowest-index match, so
/// outfiles are content-addressed and never reused within a session),
/// launch the next queued FIFO, and reconverge metrics plus repaint on any
/// flip. Returns true when anything resolved (the tick holds one frame).
fn pluginPropagateSiblings(i: usize, final_state: plugin_cache.JobState) void {
    const src = g_plugin_jobs[i];
    for (g_plugin_jobs[0..g_plugin_count], g_plugin_launched[0..g_plugin_count]) |*job, launched| {
        if (!launched and job.state == .rendering and job.renderer == src.renderer and job.hash == src.hash) {
            job.state = final_state;
        }
    }
}

fn pluginPollAndAdvance() bool {
    if (g_plugin_inflight +| g_plugin_orphans == 0) return false;
    const drained = bridge.pollPluginCompletions();
    if (drained <= 0) return false;
    var resolved: u8 = 0;
    var r: usize = 0;
    while (r < PLUGIN_RENDERER_COUNT) : (r += 1) {
        if (!g_plugin_probe_pending[r]) continue;
        const probe_z: [*:0]const u8 = @ptrCast(&g_plugin_probe_out[r][0]);
        const oc = bridge.pluginOutcomeFor(probe_z);
        if (oc == -1) continue;
        g_plugin_probe_pending[r] = false;
        g_plugin_probe[r] = (oc == 1);
        g_plugin_inflight -= 1;
        resolved += 1;
        deletePathZ(probe_z);
        if (oc != 1) pluginMarkNaive(r);
    }
    var i: usize = 0;
    while (i < g_plugin_count) : (i += 1) {
        if (!g_plugin_launched[i] or g_plugin_jobs[i].state != .rendering) continue;
        const out_z: [*:0]const u8 = @ptrCast(&g_plugin_path_bufs[i][0]);
        const oc = bridge.pluginOutcomeFor(out_z);
        if (oc == -1) continue;
        g_plugin_launched[i] = false;
        g_plugin_inflight -= 1;
        resolved += 1;
        const final_state: plugin_cache.JobState = if (oc == 1) .ready else .failed;
        g_plugin_jobs[i].state = final_state;
        pluginPropagateSiblings(i, final_state);
    }
    // Untracked reaps belong to orphans from a previous document: absorb
    // them so polling parks again.
    if (drained > resolved) g_plugin_orphans -|= @intCast(@min(drained - resolved, 255));
    pluginProbeAndLaunch();
    if (resolved > 0) {
        // Batch the whole drain's flips into one re-measure (issue #386:
        // N completions in one poll cost one walk, not N). Same arrival
        // path as async images (no above-viewport shift is known here:
        // content below settles on the next frame's layout).
        g_metrics_batch.noteArrival(0.0);
        if (drainMetricsBatch()) bridge.platform_request_redraw();
        return true;
    }
    return false;
}

/// Cold-path cache tidy (#390): sweeps every renderer's cache dir under
/// `root` — removes stale `probe-*` sentinels (leaked when a previous run
/// crashed between probe launch and reap) and prunes the per-renderer PNG
/// cache past PLUGIN_CACHE_MAX_FILES, oldest mtime first (LRU-ish; mtime
/// on a cache hit is NOT bumped — hits are stat-only on the hot path).
/// Bounded: scans at most PLUGIN_TIDY_SCAN entries per renderer dir,
/// deletes at most PLUGIN_TIDY_DEL_MAX files. One pass per open, before
/// the fence fast path so plain documents clean too; best-effort (any
/// failure silently keeps old bytes, including a missing dir). Zero heap:
/// libc dir iteration into stack buffers; no std.Io.Dir (needs an Io
/// context the cold path does not thread) and no std.fs (links plumbing
/// into ship __TEXT).
///
/// Portability: Zig 0.16's `std.c` exposes `readdir`/`stat` only for
/// Darwin targets, so the two entry points are declared locally with an
/// explicit symbol name — plain `readdir`/`stat` exist in both libSystem
/// (arm64) and glibc. The dirent name field differs per OS ([1024]u8
/// Darwin, [256]u8 Linux), handled by the per-OS struct below; only the
/// name is read.
const pluginDirent = switch (builtin.os.tag) {
    .linux => extern struct {
        ino: std.c.ino_t,
        off: std.c.off_t,
        reclen: c_ushort,
        kind: u8,
        name: [256]u8,
    },
    else => extern struct {
        ino: u64,
        seekoff: u64,
        reclen: u16,
        namlen: u16,
        kind: u8,
        name: [1024]u8,
    },
};
const pluginReaddir = @extern(*const fn (*std.c.DIR) callconv(.c) ?*pluginDirent, .{ .name = "readdir" });
const pluginStat = if (builtin.os.tag == .linux) void else @extern(*const fn ([*:0]const u8, *std.c.Stat) callconv(.c) c_int, .{ .name = "stat" });
const PLUGIN_CACHE_MAX_FILES: usize = 64;
const PLUGIN_TIDY_SCAN: usize = 256;
const PLUGIN_TIDY_DEL_MAX: usize = 32;
/// Sweep one renderer's cache dir: drop stale probe sentinels, prune PNG
/// overflow. `root` is the cache root (resolved once by the caller).
fn pluginTidyCache(root: []const u8) void {
    if (comptime builtin.os.tag == .windows) return;
    var r: usize = 0;
    while (r < PLUGIN_RENDERER_COUNT) : (r += 1) {
        const renderer: plugin_cache.Renderer = @enumFromInt(r);
        var dbuf: [512]u8 = undefined;
        const dir = pluginRendererDir(root, @tagName(renderer), &dbuf) orelse continue;
        pluginTidyRendererDir(dir);
    }
}

fn pluginTidyRendererDir(dir: []const u8) void {
    var zdir: [1024:0]u8 = [_:0]u8{0} ** 1024;
    if (dir.len + 1 > zdir.len) return;
    @memcpy(zdir[0..dir.len], dir);
    zdir[dir.len] = 0;
    const dz: [*:0]const u8 = @ptrCast(&zdir[0]);
    const dp = std.c.opendir(dz) orelse return;
    defer _ = std.c.closedir(dp);
    var oldest: [PLUGIN_TIDY_DEL_MAX]i64 = [_]i64{0} ** PLUGIN_TIDY_DEL_MAX;
    var onames: [PLUGIN_TIDY_DEL_MAX][64]u8 = [_][64]u8{[_]u8{0} ** 64} ** PLUGIN_TIDY_DEL_MAX;
    var n_old: usize = 0;
    var png_count: usize = 0;
    var scanned: usize = 0;
    while (scanned < PLUGIN_TIDY_SCAN) {
        const ent = pluginReaddir(dp) orelse break;
        scanned += 1;
        // d_name is a fixed array ([256]u8 Linux, [1024]u8 Darwin):
        // slice to the first NUL (never a raw sentinel pointer).
        const n = std.mem.sliceTo(ent.*.name[0..], 0);
        if (n.len == 0) continue;
        if (n[0] == '.') continue;
        // Stale probe sentinels first: only the `probe-<hh>.src/.out`
        // shape (live shims `probe-<name>.sh` never match — longer tail,
        // `.sh` extension; see pluginIsStaleProbeName). Note the seq
        // counter is u8, so leaves are always two hex digits, never wider
        // (see pluginLaunchProbe).
        if (pluginIsStaleProbeName(n)) {
            var full: [1024:0]u8 = [_:0]u8{0} ** 1024;
            if (pluginJoinPath(dir, n, full[0..1023]) != null) {
                const fz: [*:0]const u8 = @ptrCast(&full[0]);
                _ = std.c.unlink(fz);
            }
            continue;
        }
        if (!std.mem.endsWith(u8, n, ".png")) continue;
        png_count += 1;
        var full: [1024:0]u8 = [_:0]u8{0} ** 1024;
        if (pluginJoinPath(dir, n, full[0..1023]) == null) continue;
        const fz: [*:0]const u8 = @ptrCast(&full[0]);
        const mt = pluginMtimeSec(fz) orelse continue;
        // Track the oldest few for pruning; insertion into a tiny sorted
        // window keeps this O(scan * 32) with no allocation.
        if (n_old < PLUGIN_TIDY_DEL_MAX or mt < oldest[n_old - 1]) {
            var pos: usize = 0;
            while (pos < n_old and oldest[pos] <= mt) : (pos += 1) {}
            if (n_old < PLUGIN_TIDY_DEL_MAX) n_old += 1;
            var q: usize = n_old - 1;
            while (q > pos) : (q -= 1) {
                oldest[q] = oldest[q - 1];
                onames[q] = onames[q - 1];
            }
            oldest[pos] = mt;
            const take = @min(n.len, 63);
            @memcpy(onames[pos][0..take], n[0..take]);
            onames[pos][take] = 0;
        }
    }
    if (png_count <= PLUGIN_CACHE_MAX_FILES) return;
    var drop = png_count - PLUGIN_CACHE_MAX_FILES;
    if (drop > n_old) drop = n_old;
    var i: usize = 0;
    while (i < drop) : (i += 1) {
        const tail = std.mem.span(@as([*:0]const u8, @ptrCast(&onames[i][0])));
        var full: [1024:0]u8 = [_:0]u8{0} ** 1024;
        if (pluginJoinPath(dir, tail, full[0..1023]) != null) {
            const fz: [*:0]const u8 = @ptrCast(&full[0]);
            _ = std.c.unlink(fz);
        }
    }
}

/// Stale probe sentinel shape: `probe-<hh>.src` / `probe-<hh>.out` where
/// <hh> are exactly two lowercase hex digits. Live shims (`probe-<name>.sh`)
/// never match: their post-prefix tail is longer and ends in `.sh`.
fn pluginIsStaleProbeName(n: []const u8) bool {
    const pre = "probe-";
    if (!std.mem.startsWith(u8, n, pre)) return false;
    const tail = n[pre.len..];
    if (tail.len != 6) return false; // "<hh>.src" / "<hh>.out"
    for (tail[0..2]) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return std.mem.eql(u8, tail[2..], ".src") or std.mem.eql(u8, tail[2..], ".out");
}

/// `<dir>/<leaf>` into `out` with NUL termination. Returns the path slice,
/// or null when it does not fit (caller keeps old bytes). Thin wrapper
/// over pluginChildPath (one join codegen site, not two).
fn pluginJoinPath(dir: []const u8, leaf: []const u8, out: []u8) ?[]u8 {
    if (out.len == 0) return null;
    const p = pluginChildPath(dir, leaf, out[0 .. out.len - 1]) orelse return null;
    out[p.len] = 0;
    return out[0..p.len];
}

/// Per-open plugin kick (cold): reset per-doc state, tidy the cache,
/// resolve the table, stat cache hits to ready, then probe and launch.
/// Read-test/headless binaries skip the entire kick (same determinism rule
/// as the parked image decodes: fences stay code cards there).
fn pluginKickForDocument() void {
    g_plugin_orphans +|= g_plugin_inflight;
    g_plugin_count = 0;
    g_plugin_inflight = 0;
    for (&g_plugin_launched) |*l| l.* = false;
    for (&g_plugin_probe_pending) |*p| p.* = false;
    if (build_options.test_hooks) return;
    const root = pluginCacheRoot(g_plugin_root_buf[0..]) orelse return;
    g_plugin_root_len = root.len;
    // Cold-path tidy (#390): one bounded sweep per open — stale probe
    // sentinels from a crashed earlier run and cache overflow never linger
    // or grow without bound, even across sessions (renderer dirs derive
    // from the root, not session state). Runs before the fence fast path
    // so plain documents clean too; best-effort, failures keep old bytes.
    pluginTidyCache(root);
    // Fast path (#390): documents without plugin fences skip the job scan
    // and every per-job stat. hasPluginFences is one scan over
    // already-resident line structs (no bytes walk).
    if (!plugin_cache.hasPluginFences(g_app.bytes, g_app.lines[0..g_app.line_count])) return;
    const n = pluginResolvePaths(
        g_app.bytes,
        g_app.lines[0..g_app.line_count],
        root,
        g_plugin_jobs[0..],
        g_plugin_path_bufs[0..],
        g_plugin_path_lens[0..],
    );
    // resolvePaths returns take <= MAX_PLUGIN_JOBS already (collect caps
    // internally), so a second min here would be identity, not truncation.
    g_plugin_count = n;
    pluginStampFenceEnds(
        g_app.lines[0..g_app.line_count],
        g_plugin_jobs[0..],
        g_plugin_entries[0..],
        g_plugin_count,
    );
    if (g_plugin_count == 0) return;
    var saw_ready = false;
    var i: usize = 0;
    while (i < g_plugin_count) : (i += 1) {
        if (g_plugin_path_lens[i] == 0) {
            g_plugin_jobs[i].state = .naive;
            continue;
        }
        if (pluginCacheFileReady(g_plugin_path_bufs[i][0..g_plugin_path_lens[i]])) {
            g_plugin_jobs[i].state = .ready;
            saw_ready = true;
        } else {
            g_plugin_jobs[i].state = .queued;
        }
    }
    // Ready-at-open changes heights after metrics ran: reconverge now so
    // the first paint already carries the image boxes.
    if (saw_ready) updateDocumentMetrics();
    pluginProbeAndLaunch();
    if (g_plugin_inflight > 0) bridge.platform_smooth_kick();
}

/// TEST_HOOKS-only cache-hit seeding for headless screenshots (issue #323
/// review): read-test never probes or launches (see the test_hooks gate
/// above), so plugin fences would always screenshot as code cards. This
/// resolves the table and stat-marks PRE-SEEDED cache PNGs to `.ready` —
/// the exact shipped ready path (stat-exists → ready → `.image` through
/// the stock image decode/paint) — with zero child processes. The table
/// attaches ONLY when at least one job is ready, so unseeded documents
/// (plugin_fallback.md) keep a null table and render bit-identical to
/// before; misses mark `.naive` (today's plain card, no launch to await).
/// Called only from comptime-gated headless code, so it strips out of ship
/// builds and costs zero ship bytes.
fn pluginSeedReadyForScreenshot() void {
    g_plugin_count = 0;
    if (!plugin_cache.hasPluginFences(g_app.bytes, g_app.lines[0..g_app.line_count])) return;
    const root = pluginCacheRoot(g_plugin_root_buf[0..]) orelse return;
    g_plugin_root_len = root.len;
    const n = pluginResolvePaths(
        g_app.bytes,
        g_app.lines[0..g_app.line_count],
        root,
        g_plugin_jobs[0..],
        g_plugin_path_bufs[0..],
        g_plugin_path_lens[0..],
    );
    g_plugin_count = @min(n, plugin_cache.MAX_PLUGIN_JOBS);
    pluginStampFenceEnds(
        g_app.lines[0..g_app.line_count],
        g_plugin_jobs[0..],
        g_plugin_entries[0..],
        g_plugin_count,
    );
    if (g_plugin_count == 0) return;
    var saw_ready = false;
    var i: usize = 0;
    while (i < g_plugin_count) : (i += 1) {
        if (g_plugin_path_lens[i] == 0) {
            g_plugin_jobs[i].state = .naive;
            continue;
        }
        if (pluginCacheFileReady(g_plugin_path_bufs[i][0..g_plugin_path_lens[i]])) {
            g_plugin_jobs[i].state = .ready;
            saw_ready = true;
        } else {
            g_plugin_jobs[i].state = .naive;
        }
    }
    // No hit: drop the table so layout keeps its null defaults (existing
    // screenshots stay bit-identical); the metrics pass below reconverges
    // the ready case on its own.
    if (!saw_ready) g_plugin_count = 0;
}

/// Attach the per-doc plugin table into a layout config (cold paths only:
/// metrics, draw, anchor/find walks). An empty table keeps the null
/// defaults so rendering stays bit-identical without plugin fences.
/// noinline: five call sites share one copy instead of five (~0.1 KiB);
/// the empty-table fast path stays a single predictable branch.
noinline fn pluginAttachConfig(cfg: *layout.ViewportConfig) void {
    if (g_plugin_count == 0) return;
    var i: usize = 0;
    while (i < g_plugin_count) : (i += 1) {
        g_plugin_entries[i] = .{
            .job = g_plugin_jobs[i],
            .path = g_plugin_path_bufs[i][0..g_plugin_path_lens[i]],
            .fence_end = g_plugin_fence_ends[i],
        };
    }
    cfg.plugins = g_plugin_entries[0..g_plugin_count];
}

// 8192 checkpoints x 32-line grid = 262,144 covered lines, matching the
// previous 2048 x 128-line coverage exactly (~98 KB static, zero heap).
const MAX_CHECKPOINTS = 8192;
var g_checkpoints: [MAX_CHECKPOINTS]layout.Checkpoint = undefined;
var g_checkpoint_count: usize = 0;

// Tiny hand-rolled atof: ship builds must not link std.fmt.parseFloat,
// whose float tables cost kilobytes of __TEXT. Handles optional sign,
// integer digits, and an optional fraction; anything else parses as prefix.
fn parseF32(s: []const u8) f32 {
    var i: usize = 0;
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
    }
    var val: f32 = 0.0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        val = val * 10.0 + @as(f32, @floatFromInt(s[i] - '0'));
    }
    if (i < s.len and s[i] == '.') {
        i += 1;
        var place: f32 = 0.1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            val += @as(f32, @floatFromInt(s[i] - '0')) * place;
            place *= 0.1;
        }
    }
    return if (neg) -val else val;
}

fn getTimestampMs() i64 {
    return port_clock.nowMs();
}

fn nowNs() u64 {
    return port_clock.nowNs();
}

// Headless scroll-sweep profiler state (read-test binary only): renders a
// range of scroll offsets in one process — caches stay warm exactly like
// live scrolling — and prints per-offset phase timings. Compiled out of
// ship builds.
var g_sweep_active: bool = false;
var g_sweep_from: f32 = 0.0;
var g_sweep_to: f32 = 0.0;
var g_sweep_step: f32 = 0.0;

// Two-phase drag-back residue test state (read-test binary only): selection A
// then shrink to B, painted incrementally on one bitmap. See --select-drag.
var g_drag_active: bool = false;
// Repaint-idempotence probe state (read-test binary only): same frame drawn
// twice on one bitmap, caches warm on the second pass. See --repaint-idempotence.
var g_repaint_active: bool = false;
// Tier-isolation bypasses (test binary only): force legacy direct paint
// to name a divergent raster cache tier.
var g_pill_direct: bool = false;
var g_shape_direct: bool = false;
// Force fresh layout on every draw (test binary only): isolates the reuse
// path when the idempotence probe diverges. See --no-reuse.
var g_no_reuse: bool = false;
// First-paint gate for deferred image decodes (see platform_arm_images):
// image records park until the first frame is committed, then decode.
// Headless one-shot screenshots never arm (deterministic placeholders).
var g_first_paint_done: bool = false;
var g_headless_oneshot: bool = false;
var g_drag_vals: [8]f32 = [_]f32{0.0} ** 8;

fn onScrollTo(scroll_y: f32) callconv(.c) void {
    // Scrollbar drag target from the platform layer. Already clamped there
    // against the synced max, but clamp again: metrics may have moved.
    // Syncs the easing state too so the next tick cannot yank back.
    snapScroll(scroll_y);
}

/// Fold one vertical delta into the easing state (#384: shared by the
/// input handler and the per-vsync coalesced fold). Routing (precise 1:1
/// vs eased wheel) lives in MotionPolicy.applyVertical, pinned by strict
/// tests. Bound residual becomes rubber-band overshoot (capped, decaying);
/// the spring decay arms the tick even when scroll already settled.
fn applyVerticalScroll(dy: f32, precise: bool) void {
    const target_before = g_smooth.target;
    const current_before = g_smooth.current;
    g_smooth = layout.MotionPolicy.applyVertical(
        g_smooth.target,
        g_smooth.current,
        dy,
        precise,
        g_app.max_scroll_y,
        g_reduce_motion,
    );
    const desired = if (precise) current_before - dy else target_before - dy;
    const actual = if (precise) g_smooth.current else g_smooth.target;
    const over = desired - actual;
    if (over != 0.0) {
        g_edge.absorb(over);
        bridge.platform_smooth_kick();
    }
    g_app.scroll_y = g_smooth.current;
}

/// Fold coalesced deltas once per vsync (#384): superseded precise samples
/// collapse into a single quantized target before the frame runs, so the
/// displayed offset lands on whole device pixels without touching 1:1 feel
/// (precise still snaps from the displayed offset, wheel still retargets).
fn foldPendingScroll(backing_scale: f32) void {
    if (!g_pending_scroll) return;
    g_pending_scroll = false;
    const dy = g_pending_dy;
    const precise = g_pending_precise;
    g_pending_dy = 0.0;
    g_pending_precise = false;
    if (dy == 0.0) return;
    if (precise) {
        g_smooth = layout.MotionPolicy.applyVertical(
            g_smooth.target,
            layout.SmoothScroll.quantize(g_smooth.current, backing_scale),
            dy,
            true,
            g_app.max_scroll_y,
            g_reduce_motion,
        );
        g_smooth.current = layout.SmoothScroll.quantize(g_smooth.current, backing_scale);
        g_smooth.target = g_smooth.current;
        g_app.scroll_y = g_smooth.current;
    } else {
        applyVerticalScroll(dy, false);
    }
}

/// Present a synchronously-settled scroll step (Reduce Motion snap, or
/// any path that lands settled with no timer armed): sync the platform
/// mirror and blit pixels + strip in one call. No-op when nothing moved.
fn presentSettledScroll(before: f32) void {
    bridge.platform_sync_scroll(g_app.scroll_y);
    bridge.platform_request_scroll(before, g_app.scroll_y);
}

fn onScroll(delta_x: f32, delta_y: f32, hovered_block_id: c_int, precise: c_int, event_ms: f64) callconv(.c) void {
    // NSEvent timestamp (issue #385): the platform stamps each scroll
    // event with its own monotonic time, so the gesture/scroll-lock
    // engine reads event time with no clock_gettime per callback. The
    // timestamp rides the existing FFI as a trailing double — appended
    // last so all prior field offsets never shift. A non-positive stamp
    // (synthetic/test callers) falls back to one clock read.
    const now_ms: i64 = if (event_ms > 0.0) @intFromFloat(event_ms) else getTimestampMs();
    // Gesture conditioning first: precise deltas pass bit-exact (1:1
    // sync preserved); absorbed wheel jitter feeds the lock a zero so a
    // lifted gesture still resets cleanly, then returns (nothing moved).
    const cond = g_gesture_filter.filter(delta_x, delta_y, precise != 0);
    if (cond.dx == 0.0 and cond.dy == 0.0) {
        _ = g_scroll_lock.processScroll(0.0, 0.0, hovered_block_id, now_ms);
        return;
    }
    const locked = g_scroll_lock.processScroll(cond.dx, cond.dy, hovered_block_id, now_ms);

    if (locked.dy != 0.0) {
    const scroll_before = g_app.scroll_y;
        // Routing (precise 1:1 vs eased wheel) lives in
        // MotionPolicy.applyVertical, pinned by strict tests; the full
        // rationale is documented there. Precise deltas coalesce per vsync
        // (#384): accumulate here, fold once per tick/draw so superseded
        // finger samples collapse into one quantized target. Reduce Motion
        // snaps here, so no timer is armed. Sync the displayed offset,
        // then arm the tick while unsettled (snaps settle synchronously,
        // no timer).
        if (precise != 0 and !g_reduce_motion) {
            g_pending_dy += locked.dy;
            g_pending_precise = true;
            g_pending_scroll = true;
            bridge.platform_smooth_kick();
        } else {
            applyVerticalScroll(locked.dy, precise != 0);
        }
        if (!g_smooth.settled()) {
            bridge.platform_smooth_kick();
        } else {
            presentSettledScroll(scroll_before);
        }
    }
    if (locked.dx != 0.0 and hovered_block_id >= 0 and hovered_block_id < MAX_SCROLLABLE_BLOCKS) {
        const id: usize = @intCast(hovered_block_id);
        const prev_x = g_app.block_scroll_x[id];
        g_app.block_scroll_x[id] = std.math.clamp(
            g_app.block_scroll_x[id] - locked.dx,
            0.0,
            g_app.block_max_scroll_x[id],
        );
        if (g_app.block_scroll_x[id] != prev_x) {
            invalidateScrollCache();
        }
    }
}

/// Display-link tick (dt in ms): ease the displayed offset toward the
/// target. Returns 1 while more frames are needed, 0 when settled (the
/// platform parks its timer on 0, so a static screen costs zero wakeups).
fn onTick(dt_ms: f32) callconv(.c) c_int {
    // Plugin reap drain (issue #323): bounded per-frame poll, only while a
    // render child is in flight — a static screen with no in-flight job
    // never reaches the poll. Resolved jobs hold one more frame to paint.
    var plugin_changed = false;
    var plugin_flying = false;
    if (!build_options.test_hooks and g_plugin_inflight +| g_plugin_orphans > 0) {
        plugin_changed = pluginPollAndAdvance();
        plugin_flying = g_plugin_inflight +| g_plugin_orphans > 0;
    }
    // Reduce Motion parks the timer immediately: nothing should have armed
    // it, but a shrunk max could leave a stale target behind.
    if (g_reduce_motion) {
        snapScroll(g_smooth.target);
        return if (plugin_flying or plugin_changed) 1 else 0;
    }
    foldPendingScroll(1.0);
    g_smooth.setTarget(g_smooth.target, g_app.max_scroll_y);
    const was_settled = g_smooth.settled();
    const settled = g_smooth.tick(dt_ms / 1000.0);
    g_smooth.current = layout.SmoothScroll.quantize(g_smooth.current, 1.0);
    g_app.scroll_y = g_smooth.current;
    // The timer fire keys its single invalidation on the platform
    // mirror moving during this tick (scroll-blit when moved, skip when
    // still). Sync every tick: a synchronously-settling step (precise
    // 1:1 snap, small eased step) would otherwise park the timer with
    // zero invalidation and the frame would never present.
    bridge.platform_sync_scroll(g_app.scroll_y);
    // Goldilocks steady state (issue #388): the tick just settled a scroll
    // that moved — drop clean pages outside viewport +/-1 screen. Gated on
    // the settled EDGE (not every settled frame) so a static screen costs
    // zero syscalls; the map/byte math is a few integer ops, never on the
    // layout hot path.
    if (settled and !was_settled) releaseSettledPages();
    // Rubber-band decay keeps the timer alive past scroll settle (full
    // redraws: the translate moves every pixel) and parks exactly at zero.
    // Coalesced with the scroll frame: one invalidation below covers both
    // (the platform skips setNeedsDisplay when nothing moved).
    if (!g_edge.tick(dt_ms / 1000.0)) {
        return 1;
    }
    return if (settled and !plugin_flying and !plugin_changed) 0 else 1;
}

/// Goldilocks steady state (issue #388): scroll just settled — drop clean
/// pages outside viewport +/-1 screen. Same window model as the cold-open
/// release above; dropped pages fault back on the next scroll. Best-effort,
/// zero allocations. Never fires while gliding: only the settled edge.
fn releaseSettledPages() void {
    const bytes = g_app.bytes;
    if (bytes.len < mmap.min_advise_bytes) return;
    const hint = bytesPerScreenHint(bytes);
    const w = mmap.goldilocksScrollWindow(g_app.scroll_y, g_app.window_height, bytes.len, hint);
    if (w.end > w.start) bytesReleaseOutside(bytes, w.start, w.end);
}

/// Display preferences pushed by the platform (launch, Reduce Motion
/// flips, re-activation): size class and motion flag (issue #315 removed
/// user zoom). Re-wraps via the metrics walk and clamps the offset;
/// enabling Reduce Motion also lands any in-flight glide instantly.
fn onDisplay(category_class: c_int, reduce_motion: c_int) callconv(.c) void {
    g_text_scale.class = @intCast(std.math.clamp(category_class, 0, 4));
    const was_reduced = g_reduce_motion;
    g_reduce_motion = reduce_motion != 0;
    updateDocumentMetrics();
    if (g_reduce_motion and !was_reduced) {
        snapScroll(g_smooth.target);
    } else {
        snapScroll(g_app.scroll_y);
    }
}

/// Goldilocks RSS release (issue #388): after the full scan + metrics
/// touched every page of a large file, drop clean pages outside the first
/// viewport +/-1 screen. Dropped pages fault back from the file on scroll;
/// the mapping stays open and zero-copy. Best-effort (madvise may no-op),
/// zero allocations, cold path only — never on the scroll hot path (the
/// steady-state twin lives in onTick, gated on settle).
fn releaseColdPages(bytes: []const u8) void {
    if (bytes.len < mmap.min_advise_bytes) return;
    const hint = bytesPerScreenHint(bytes);
    const w = mmap.goldilocksScrollWindow(0.0, g_app.window_height, bytes.len, hint);
    // Empty mapping or a zero hint: no window, no syscall noise.
    if (w.end > w.start) bytesReleaseOutside(bytes, w.start, w.end);
}

/// Test seam: the madvise itself lives one call away so unit tests can pin
/// the window math without touching the real mapping.
fn bytesReleaseOutside(bytes: []const u8, keep_start: usize, keep_end: usize) void {
    mmap.releaseOutsideWindow(bytes, keep_start, keep_end);
}

/// Bytes-per-screen density for the Goldilocks window: the scan already
/// knows the average line length, so one screen of pixels maps to a real
/// byte count instead of a guess. Zero when unknown (empty doc, zero
/// window) — callers treat that as "no window".
fn bytesPerScreenHint(bytes: []const u8) usize {
    if (bytes.len == 0 or g_app.line_count == 0) return 0;
    if (g_app.window_height <= 0.0) return 0;
    const avg_line: usize = bytes.len / @max(g_app.line_count, 1);
    // Lines per screen at the live geometry: window height over the
    // effective line advance (base * 1.75 layout constant, AGENTS.md §3).
    const advance: f32 = g_text_scale.effectiveBase() * 1.75;
    if (advance <= 0.0) return 0;
    const lines_per_screen: usize = @intFromFloat(@max(g_app.window_height / advance, 1.0));
    return @min(bytes.len, avg_line *| lines_per_screen);
}

fn updateDocumentMetrics() void {
    g_entities.reset();
    g_joinbuf.reset();
    var vp_config = layout.ViewportConfig{
        .window_width = g_app.window_width,
        .window_height = g_app.window_height,
        .scroll_y = 0.0,
        // Size-class re-wrap here (metrics) and in onDraw below.
        .base_font_size = g_text_scale.effectiveBase(),
        .image_size_fn = gatedImageSize,
        .math_size_fn = liveMathSizeFn(),
        .math_error_fn = liveMathErrorFn(),
        .ref_defs = g_refdefs[0..g_refdef_count],
        .entities = &g_entities,
        .join_buf = &g_joinbuf,
    };
    pluginAttachConfig(&vp_config);
    const total_height = layout.computeDocumentHeightEx(
        g_app.bytes,
        g_app.lines[0..g_app.line_count],
        &vp_config,
        &g_checkpoints,
        &g_checkpoint_count,
    );
    g_app.max_scroll_y = @max(0.0, total_height - g_app.window_height + 400.0);
    invalidateScrollCache();
}

/// Overscroll strip (#104): the rubber-band translate uncovers window
/// background the view never paints, so the window must track the APP
/// theme (a `t` override can diverge it from system appearance). Cached:
/// the FFI call (itself cached platform-side) runs only on a real flip.
var g_synced_theme_dark: ?bool = null;
fn syncThemeToPlatform() void {
    if (g_synced_theme_dark == g_app.is_dark_theme) return;
    g_synced_theme_dark = g_app.is_dark_theme;
    bridge.platform_sync_theme(if (g_app.is_dark_theme) 1 else 0);
}

/// System appearance changed (platform effectiveAppearance, #47):
/// override-until-next-system-change — any manual `t` override is dropped
/// and the system value wins. Redraws only on a real flip.
fn onAppearance(is_dark: c_int) callconv(.c) void {
    g_app.theme_override = null;
    const d = is_dark != 0;
    if (g_app.is_dark_theme != d) {
        g_app.is_dark_theme = d;
        bridge.platform_request_redraw();
    }
}

fn onResize(w: c_int, h: c_int) callconv(.c) void {
    g_app.window_width = @floatFromInt(w);
    g_app.window_height = @floatFromInt(h);
    updateDocumentMetrics();
    snapScroll(g_app.scroll_y);
}

// Document directory for resolving relative `.md` links (#46): dirname of
// the currently open file, empty when reading the built-in default doc.
// Fixed buffer, cold path only — zero hot-path allocations.
var g_doc_dir_buf: [2048]u8 = undefined;
var g_doc_dir: []const u8 = "";

fn setDocDir(path: []const u8) void {
    const dir = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |li| path[0..li] else "";
    const take = @min(dir.len, g_doc_dir_buf.len);
    @memcpy(g_doc_dir_buf[0..take], dir[0..take]);
    g_doc_dir = g_doc_dir_buf[0..take];
}

pub const LinkKind = enum { anchor, md_file, external };

fn hasSchemePrefix(url: []const u8, scheme: []const u8) bool {
    if (url.len < scheme.len) return false;
    for (scheme, 0..) |c, i| {
        var u = url[i];
        if (u >= 'A' and u <= 'Z') u += 'a' - 'A';
        if (u != c) return false;
    }
    return true;
}

fn endsWithFold(path: []const u8, suffix: []const u8) bool {
    if (path.len < suffix.len) return false;
    const tail = path[path.len - suffix.len ..];
    for (tail, suffix) |a, b| {
        var x = a;
        if (x >= 'A' and x <= 'Z') x += 'a' - 'A';
        if (x != b) return false;
    }
    return true;
}

/// Route a clicked link (#46): `#frag` scrolls in-app, local `.md` files
/// open in the same window, everything else (http(s), other schemes,
/// non-md locals) opens externally. Pure: unit-tested below.
pub fn classifyLink(url: []const u8) LinkKind {
    if (url.len == 0) return .external;
    if (url[0] == '#') return .anchor;
    var path = url;
    if (std.mem.indexOfScalar(u8, path, '#')) |hi| path = path[0..hi];
    if (std.mem.indexOfScalar(u8, path, '?')) |qi| path = path[0..qi];
    // External http(s) behavior is unchanged — even `https://…/x.md`.
    if (hasSchemePrefix(path, "http://") or hasSchemePrefix(path, "https://")) return .external;
    var local = path;
    if (hasSchemePrefix(local, "file://")) local = local["file://".len..];
    // Any other URI scheme (mailto:, ftp:, app:) stays external: only
    // scheme-less paths and file:// URLs open in-app.
    if (std.mem.indexOfScalar(u8, local, ':')) |ci| {
        if (std.mem.indexOfScalar(u8, local, '/')) |si| {
            if (ci < si) return .external;
        } else return .external;
    }
    if (endsWithFold(local, ".md") or endsWithFold(local, ".markdown")) return .md_file;
    return .external;
}

/// Strict case-insensitive URL scheme allowlist for external link dispatch:
/// only `http://`, `https://`, and `mailto:` may be passed to the OS shell.
pub fn isAllowedExternalUrl(url: []const u8) bool {
    return hasSchemePrefix(url, "http://") or
        hasSchemePrefix(url, "https://") or
        hasSchemePrefix(url, "mailto:");
}

/// Split a same-window `.md` target into filesystem path + `#fragment`
/// (`doc.md#sec` opens the doc, then lands on the section). Strips
/// `file://` and query strings. Pure: unit-tested below.
pub fn splitLinkTarget(url: []const u8) struct { path: []const u8, frag: []const u8 } {
    var rest = url;
    if (hasSchemePrefix(rest, "file://")) rest = rest["file://".len..];
    var frag: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '#')) |hi| {
        frag = rest[hi + 1 ..];
        rest = rest[0..hi];
    }
    if (std.mem.indexOfScalar(u8, rest, '?')) |qi| rest = rest[0..qi];
    return .{ .path = rest, .frag = frag };
}

fn isAbsoluteDocPath(p: []const u8) bool {
    if (p.len == 0) return false;
    if (p[0] == '/' or p[0] == '\\') return true;
    return p.len >= 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and (p[2] == '\\' or p[2] == '/');
}

/// Resolve a link path against the document directory (absolute paths pass
/// through; the kernel resolves ./ and ../). Null on empty/overlong input.
fn resolveDocPath(rel: []const u8, out: []u8) ?[]const u8 {
    if (rel.len == 0 or rel.len > out.len) return null;
    if (isAbsoluteDocPath(rel) or g_doc_dir.len == 0) {
        @memcpy(out[0..rel.len], rel);
        return out[0..rel.len];
    }
    if (g_doc_dir.len + 1 + rel.len > out.len) return null;
    @memcpy(out[0..g_doc_dir.len], g_doc_dir);
    out[g_doc_dir.len] = if (std.mem.indexOfScalar(u8, g_doc_dir, '\\') != null) '\\' else '/';
    @memcpy(out[g_doc_dir.len + 1 ..][0..rel.len], rel);
    return out[0 .. g_doc_dir.len + 1 + rel.len];
}

/// Document y of the heading targeted by `#fragment` (null = missing).
fn anchorTargetY(frag: []const u8) ?f32 {
    invalidateScrollCache();
    g_entities.reset();
    g_joinbuf.reset();
    var vp_config = layout.ViewportConfig{
        .window_width = g_app.window_width,
        .window_height = g_app.window_height,
        .scroll_y = 0.0,
        .base_font_size = g_text_scale.effectiveBase(),
        .image_size_fn = gatedImageSize,
        .math_size_fn = liveMathSizeFn(),
        .math_error_fn = liveMathErrorFn(),
        .ref_defs = g_refdefs[0..g_refdef_count],
        .entities = &g_entities,
        .join_buf = &g_joinbuf,
    };
    pluginAttachConfig(&vp_config);
    return layout.anchorScrollY(
        g_app.bytes,
        g_app.lines[0..g_app.line_count],
        &vp_config,
        frag,
    );
}

/// Shared measure config for document walks that need live geometry
/// (anchor jumps, outline enumeration): zero scroll, live image sizes.
fn measureConfig() layout.ViewportConfig {
    var cfg = layout.ViewportConfig{
        .window_width = g_app.window_width,
        .window_height = g_app.window_height,
        .scroll_y = 0.0,
        .base_font_size = g_text_scale.effectiveBase(),
        .image_size_fn = gatedImageSize,
        .math_size_fn = liveMathSizeFn(),
        .math_error_fn = liveMathErrorFn(),
        .ref_defs = g_refdefs[0..g_refdef_count],
        .entities = &g_entities,
        .join_buf = &g_joinbuf,
    };
    pluginAttachConfig(&cfg);
    return cfg;
}

/// Activate an already-opened mapping: rescan, reset per-document state,
/// re-derive metrics, redraw. Shared by in-place opens (#46), the open
/// panel / drops (#43), and external-change reloads (#44): the swap is
/// open-new-then-replace, so the view is always a complete consistent
/// render — never torn, never a crash on truncation.
fn activateMappedFile(mapped: mmap.MappedFile, reset_scroll: bool) void {
    if (g_app.mapped_file) |*m| m.close();
    g_app.mapped_file = mapped;
    g_app.bytes = mapped.bytes;
    // Cold-open prefetch (#390): same SEQUENTIAL + WILLNEED hint as the
    // startup path — in-place opens and external reloads walk the mapping
    // front to back exactly once too. One syscall, cold only.
    mapped.adviseSequential();
    var in_fence: simd.FenceState = .{};
    g_app.line_count = simd.scanLines(g_app.bytes, &g_lines_buffer, &in_fence);
    g_app.lines = g_lines_buffer[0..g_app.line_count];
    // Nested in-item fences (issue #324): once per open, cold.
    layout.promoteNestedFences(g_app.bytes, g_app.lines);
    g_refdef_count = simd.scanRefDefs(g_app.bytes, g_app.lines, &g_refdefs);
    for (&g_app.block_scroll_x) |*s| s.* = 0.0;
    for (&g_app.block_max_scroll_x) |*s| s.* = 0.0;
    // The old selection belongs to the old text model (#43): drop it so
    // the first redraw of the new document highlights nothing stale.
    bridge.platform_clear_selection();
    // A new document ends any find session (issue #42): matches belong
    // to the old bytes. (External reloads keep the query; see #44.)
    clearFind();
    // Per-document memo tables (issue #385): image sizes, fence ends, and
    // (in onDraw) math/token caches are keyed by document slices — reset
    // here so a swapped-in document never reads the old one's entries.
    imageSizeCacheReset();
    layout.mathBoxCacheReset(&g_math_box_cache);
    layout.tokenCacheReset(&g_token_cache);
    g_remote_seen = false;
    updateDocumentMetrics();
    // Cold path like the open path above: scan + metrics touched every
    // page, so keep only the first viewport +/-1 screen resident.
    releaseColdPages(g_app.bytes);
    // Plugin renders (issue #323): per-doc table, cache-hit stat-marking,
    // probe and FIFO launch. No-op in read-test/headless binaries.
    pluginKickForDocument();
    if (reset_scroll) snapScroll(0.0) else snapScroll(g_app.scroll_y);
    bridge.platform_request_redraw();
}

/// Open a sibling `.md` document in the same window (#46): swap the mmap,
/// rescan, reset viewport state, optionally land on `#frag`. Any failure
/// (missing file, overlong path) is a silent no-op — never an error dialog.
/// Reports success so callers can re-anchor path-dependent state (#44).
fn openDocumentInPlace(link_path: []const u8, frag: []const u8) bool {
    var abs_buf: [2048]u8 = undefined;
    const abs = resolveDocPath(link_path, &abs_buf) orelse return false;
    const mapped = mmap.MappedFile.open(abs) catch return false;
    // Swap only after the new mapping opens: a missing file keeps the
    // current document untouched.
    setDocDir(abs);
    bridge.platform_set_document_dir(abs.ptr, @intCast(abs.len));
    activateMappedFile(mapped, true);
    if (frag.len > 0) {
        // `doc.md#sec`: land on the section (missing anchor stays on top).
        if (anchorTargetY(frag)) |target| snapScroll(target);
    }
    bridge.platform_request_redraw();
    return true;
}

// Current document's filesystem path for external-change reloads (#44).
// Empty for the built-in doc and stdin spools (unlinked): unwatched.
var g_doc_path_buf: [2048]u8 = undefined;
var g_doc_path: []const u8 = "";
// Last accepted reload timestamp (monotonic ms) for the #386 save-pair
// debounce above. Null until the first reload; static BSS.
var g_last_reload_ms: ?i64 = null;

fn setDocPath(path: []const u8) void {
    const take = @min(path.len, g_doc_path_buf.len);
    @memcpy(g_doc_path_buf[0..take], path[0..take]);
    g_doc_path = g_doc_path_buf[0..take];
}

/// (Re)arm the external-change watcher on the current document (#44).
/// No path (built-in/spool) or a vanished path simply disarms: the next
/// successful open re-arms. Cold path only.
fn watchCurrentDocument() void {
    if (g_doc_path.len == 0) {
        bridge.platform_unwatch_file();
        return;
    }
    bridge.platform_watch_file(g_doc_path.ptr, @intCast(g_doc_path.len));
}

/// External file change (platform vnode event, #44): re-arm first
/// (editors replace files, killing the watched fd), then reload with
/// scroll preserved and clamped. A vanished or momentarily unreadable
/// file keeps the old document; the next event converges.
/// Debounced (issue #386): editors save in rapid pairs (temp write +
/// rename), so repeats inside the 250 ms quiet window are swallowed — one
/// save pair costs exactly one mmap + metrics walk. The re-arm still runs
/// first so the watcher never goes deaf on a swallowed repeat.
fn onFileChanged() callconv(.c) void {
    watchCurrentDocument();
    if (g_doc_path.len == 0) return;
    const now = getTimestampMs();
    if (!idle.reloadDebounced(now, g_last_reload_ms)) return;
    const mapped = mmap.MappedFile.open(g_doc_path) catch return;
    g_last_reload_ms = now;
    activateMappedFile(mapped, false);
}

// Cheat-sheet overlay visibility (issue #54), toggled by `?`.
var g_show_help: bool = false;

// Key dispatch goes through the shared binding table in
// layout/help_overlay.zig: the overlay lists exactly these rows, and the
// switch below is exhaustive over Action (no else), so a new table row
// fails to compile until it is handled here — handler and sheet cannot
// drift apart. Unknown keys are a no-op, as before.

/// Open-file pick from the platform (Cmd+O panel, window or Dock-icon
/// drop, #43): an absolute path, pre-validated (readable Markdown). Swap
/// in place with scroll/selection reset; anything unmappable keeps the
/// current document untouched, never a crash.
fn onOpenFile(path_ptr: [*]const u8, path_len: c_int) callconv(.c) void {
    if (path_len <= 0) return;
    const path = path_ptr[0..@as(usize, @intCast(path_len))];
    if (openDocumentInPlace(path, "")) {
        // The panel/drop hands absolute paths: anchor reloads (#44) here.
        setDocPath(path);
        watchCurrentDocument();
    }
}

/// Find in document (issue #42): case-insensitive matches over the mmap'd
/// source, painted as washes under text runs in the draw pass. State is
/// static BSS (zero allocations on every path, including per-keystroke
/// research); the search itself is the cold pure `layout.findAll`.
const FIND_MAX_MATCHES = 4096;
const FIND_QUERY_MAX = 256;
var g_find_matches: [FIND_MAX_MATCHES]layout.FindMatch = undefined;
var g_find_query: [FIND_QUERY_MAX]u8 = undefined;
var g_find_folded: [FIND_QUERY_MAX]u8 = undefined;
var g_find_count: usize = 0;
var g_find_current: usize = 0;
var g_find_query_len: usize = 0;
// Landing state (issues #42/#386): scrollFindTo snaps row-exact in one
// step, so no chase steps follow. `armed` is disarmed by the draw pass if
// ever set (legacy headless paths); `painted` is draw-pass telemetry set
// by the highlight pass when the current match draws any rect this frame.
var g_find_chase_armed: bool = false;
var g_find_painted: bool = false;
// Per-run first-overlap memo (issue #385): paintFindHighlights binary
// searches the match list per text run per frame; runs arrive in offset
// order within a frame, so the previous run's lower bound is a warm
// start for the next search (monotone: never moves backward). Keyed by
// frame: reset in onDraw before the command loop, so a new frame (new
// scroll, new commands) restarts from zero exactly like the old cold
// search. Bit-identical washes: the memo only narrows the search floor,
// the binary search above the floor is unchanged.
var g_find_search_floor: usize = 0;

fn pushFindCount() void {
    const shown: c_int = if (g_find_count == 0) 0 else @intCast(g_find_current + 1);
    bridge.platform_find_show_count(shown, @intCast(g_find_count));
}

fn applyFindQuery(raw: []const u8) void {
    // Single-line field: truncate at the first newline, then at the cap.
    var len: usize = @min(raw.len, FIND_QUERY_MAX);
    for (raw[0..len], 0..) |c, i| {
        if (c == '\n' or c == '\r') {
            len = i;
            break;
        }
    }
    @memcpy(g_find_query[0..len], raw[0..len]);
    g_find_query_len = len;
    const folded_len = layout.foldAscii(&g_find_folded, g_find_query[0..len]);
    g_find_count = layout.findAll(g_app.bytes, g_find_folded[0..folded_len], &g_find_matches);
    g_find_current = 0;
    pushFindCount();
    if (g_find_count > 0) scrollFindTo(g_find_current);
}

/// Exact document y for a match offset (issue #42): the same block walk
/// the metrics pass uses, so cycling lands precisely even for wrapped
/// lines and tall blocks. Cold path (per cycle/Enter press only).
fn findMatchY(offset: usize) ?f32 {
    invalidateScrollCache();
    g_entities.reset();
    g_joinbuf.reset();
    var vp_config = layout.ViewportConfig{
        .window_width = g_app.window_width,
        .window_height = g_app.window_height,
        .scroll_y = 0.0,
        .base_font_size = g_text_scale.effectiveBase(),
        .image_size_fn = gatedImageSize,
        .math_size_fn = liveMathSizeFn(),
        .math_error_fn = liveMathErrorFn(),
        .ref_defs = g_refdefs[0..g_refdef_count],
        .entities = &g_entities,
        .join_buf = &g_joinbuf,
    };
    pluginAttachConfig(&vp_config);
    const top = layout.findOffsetY(g_app.bytes, g_app.lines, &vp_config, offset) orelse return null;
    // Row-exact landing (issue #386): resolve the containing unit and step
    // to the match's wrapped visual row in the same snap — the old chase
    // loop's follow-up steps converge here by construction, so the final
    // offset is identical with zero extra fullscreen redraws.
    var unit: usize = 0;
    while (unit < g_app.line_count and
        g_app.lines[unit].offset + g_app.lines[unit].len <= offset) : (unit += 1)
    {}
    if (unit >= g_app.line_count) return top;
    unit = layout.snapWindowStart(g_app.bytes, g_app.lines[0..g_app.line_count], unit);
    return layout.findRowOffsetY(g_app.bytes, g_app.lines[0..g_app.line_count], vp_config, unit, top, offset);
}

fn scrollFindTo(idx: usize) void {
    if (idx >= g_find_count) return;
    if (findMatchY(g_find_matches[idx].start)) |y| {
        // Single exact snap on the match row: no chase steps, no extra
        // redraws. The painted flag stays as draw-pass telemetry only.
        g_find_painted = false;
        snapScroll(@max(0.0, y - g_app.window_height / 3.0));
    }
}

fn onFindQuery(path_ptr: [*]const u8, path_len: c_int) callconv(.c) void {
    if (path_len < 0) return;
    applyFindQuery(path_ptr[0..@as(usize, @intCast(path_len))]);
    bridge.platform_request_redraw();
}

fn onFindNext(prev: c_int) callconv(.c) void {
    if (g_find_count == 0) return;
    g_find_current = if (prev != 0)
        (g_find_current + g_find_count - 1) % g_find_count
    else
        (g_find_current + 1) % g_find_count;
    pushFindCount();
    scrollFindTo(g_find_current);
    bridge.platform_request_redraw();
}

fn onFindClosed() callconv(.c) void {
    clearFind();
}

fn clearFind() void {
    g_find_count = 0;
    g_find_current = 0;
    g_find_query_len = 0;
    g_find_chase_armed = false;
    g_find_painted = false;
    g_find_search_floor = 0;
    bridge.platform_find_hide();
    bridge.platform_request_redraw();
}

// Per-frame visited-URL memo (issue #385): the FFI probe is pure per
// URL per frame (the set only changes on click, which redraws anyway).
// One latched slot: wrapped links repeat one URL across consecutive
// runs (the common repeat); a different URL simply re-probes and
// re-latches (still at most one FFI per run, never more). Reset in
// onDraw before the command loop and on document open.
var g_visited_memo_ptr: usize = 0;
var g_visited_memo_len: usize = 0;
var g_visited_memo_hit: bool = false;

fn visitedCached(t: []const u8) bool {
    if (g_visited_memo_len == t.len and g_visited_memo_ptr == @intFromPtr(t.ptr)) {
        return g_visited_memo_hit;
    }
    const hit = bridge.platform_link_visited(t.ptr, @intCast(t.len)) != 0;
    g_visited_memo_ptr = @intFromPtr(t.ptr);
    g_visited_memo_len = t.len;
    g_visited_memo_hit = hit;
    return hit;
}

/// Find highlight wash (issue #42): intersects one text run's source
/// range with the match list and paints theme washes UNDER the glyphs
/// (call before platform_draw_text). Whole-run matches use the run rect
/// exactly (direction-proof); partial matches measure the byte prefix
/// with the same estimator layout used. Culled runs never reach here,
/// so partial-damage draws stay pixel-identical to full draws.
fn paintFindHighlights(cmd: *const layout.DrawCommand, find_bg: *const layout.Color, find_current: *const layout.Color) void {
    const bytes = g_app.bytes;
    if (bytes.len == 0 or g_find_count == 0) return;
    const base = @intFromPtr(bytes.ptr);
    const rp = @intFromPtr(cmd.text.ptr);
    if (rp < base or rp - base + cmd.text.len > bytes.len) return;
    const rs = rp - base;
    const re = rs + cmd.text.len;
    // Matches are offset-ordered and disjoint: binary search the first
    // one ending past the run start, then walk while overlapping. The
    // floor is the previous run's lower bound (runs arrive offset-ordered
    // per frame; clamped to the count so a shorter list stays safe).
    var lo: usize = @min(g_find_search_floor, g_find_count);
    var hi: usize = g_find_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (g_find_matches[mid].start + g_find_matches[mid].len > rs) hi = mid else lo = mid + 1;
    }
    g_find_search_floor = lo;
    var mi = lo;
    while (mi < g_find_count and g_find_matches[mi].start < re) : (mi += 1) {
        const m = g_find_matches[mi];
        const ms = @max(m.start, rs);
        const me = @min(m.start + m.len, re);
        if (me <= ms) continue;
        const col = if (mi == g_find_current) find_current.* else find_bg.*;
        if (mi == g_find_current) g_find_painted = true;
        var hx: f32 = cmd.rect.x;
        var hw: f32 = cmd.rect.w;
        if (ms != rs or me != re) {
            hx = cmd.rect.x + layout.measureTextEx(
                cmd.text[0 .. ms - rs],
                cmd.font_size,
                cmd.style.bold,
                cmd.style.italic,
                cmd.style.code,
                cmd.style.heading,
            );
            hw = layout.measureTextEx(
                cmd.text[ms - rs .. me - rs],
                cmd.font_size,
                cmd.style.bold,
                cmd.style.italic,
                cmd.style.code,
                cmd.style.heading,
            );
        }
        // Same wash geometry as mark (2px line-box insets): one coherent
        // highlighter language instead of two competing ones.
        bridge.platform_draw_rect(hx, cmd.rect.y + 2.0, hw, cmd.rect.h - 4.0, col.r, col.g, col.b, col.a);
    }
}

fn onLink(url_ptr: [*]const u8, url_len: c_int) callconv(.c) void {
    if (url_len <= 0) return;
    const url = url_ptr[0..@as(usize, @intCast(url_len))];
    switch (classifyLink(url)) {
        .anchor => {
            // `#fragment` section links scroll in-document; a missing
            // anchor is a no-op, never an error dialog.
            const target = anchorTargetY(url[1..]) orelse return;
            snapScroll(target);
            bridge.platform_request_redraw();
        },
        .md_file => {
            // Relative `.md` links open in the same window, replacing the
            // document (history/back navigation is out of scope).
            const tgt = splitLinkTarget(url);
            // Resolve BEFORE openDocumentInPlace, which mutates g_doc_dir to
            // the newly opened file's directory (re-resolving afterwards would
            // double-prefix nested relative paths like `sub/doc2.md`).
            var abs_buf: [2048]u8 = undefined;
            const resolved = resolveDocPath(tgt.path, &abs_buf);
            if (openDocumentInPlace(tgt.path, tgt.frag)) {
                // Follow the new file for external-change reloads (#44).
                if (resolved) |abs| {
                    setDocPath(abs);
                    watchCurrentDocument();
                }
            }
        },
        .external => {
            // Strict scheme allowlist: only http(s) and mailto are handed
            // to the platform shell (blocks file://, javascript:, local execs).
            if (!isAllowedExternalUrl(url)) return;
            bridge.platform_open_url_external(url_ptr, url_len);
        },
    }
}

// Outline picker model (#48): caller-owned mark + text arenas (BSS, zero
// file cost). 512 headings cover any realistic doc; enumeration caps, the
// panel shows the prefix.
var g_outline_marks: [512]layout.HeadingMark = undefined;
var g_outline_arena: [512 * layout.OUTLINE_TEXT_MAX]u8 = undefined;

/// Cmd+J pressed (platform panel key): enumerate headings and hand them to
/// the native picker. Jumps reuse on_scroll_to (exact y, no slug roundtrip,
/// so duplicate headings land precisely). Cold path: zero heap.
fn onOutlineOpen() callconv(.c) void {
    invalidateScrollCache();
    g_entities.reset();
    g_joinbuf.reset();
    var measure_cfg = measureConfig();
    const n = layout.collectHeadings(
        g_app.bytes,
        g_app.lines[0..g_app.line_count],
        &measure_cfg,
        &g_outline_arena,
        &g_outline_marks,
    );
    for (g_outline_marks[0..n]) |m| {
        bridge.platform_outline_add(m.level, m.y, m.text.ptr, @intCast(m.text.len));
    }
    bridge.platform_outline_show();
}

fn onKey(key_code: c_int, hovered_block_id: c_int) callconv(.c) void {
    const binding = help_overlay.actionFor(key_code) orelse return;
    switch (binding.action) {
        .scroll_down => {
            retargetScroll(g_smooth.target + 40.0);
        },
        .scroll_up => {
            retargetScroll(g_smooth.target - 40.0);
        },
        .block_left => {
            if (hovered_block_id >= 0 and hovered_block_id < MAX_SCROLLABLE_BLOCKS) {
                const id: usize = @intCast(hovered_block_id);
                g_app.block_scroll_x[id] = std.math.clamp(
                    g_app.block_scroll_x[id] - 30.0,
                    0.0,
                    g_app.block_max_scroll_x[id],
                );
                invalidateScrollCache();
            }
        },
        .block_right => {
            if (hovered_block_id >= 0 and hovered_block_id < MAX_SCROLLABLE_BLOCKS) {
                const id: usize = @intCast(hovered_block_id);
                g_app.block_scroll_x[id] = std.math.clamp(
                    g_app.block_scroll_x[id] + 30.0,
                    0.0,
                    g_app.block_max_scroll_x[id],
                );
                invalidateScrollCache();
            }
        },
        .page_down => {
            retargetScroll(g_smooth.target + g_app.window_height * 0.8);
        },
        .toggle_theme => {
            // Manual override (#47): wins until the next system change.
            g_app.is_dark_theme = !g_app.is_dark_theme;
            g_app.theme_override = g_app.is_dark_theme;
            invalidateScrollCache();
        },
        .toggle_help => {
            g_show_help = !g_show_help;
            if (g_show_help) bridge.platform_clear_selection();
        },
        .dismiss_help => {
            g_show_help = false;
        },
        // Remote-image privacy toggle (issue #52): dropping remote content
        // changes laid-out image heights (real size <-> placeholder), so
        // metrics are recomputed and the offset re-clamped, exactly like a
        // resize. The platform repaints (full damage on key events).
        .toggle_images => {
            g_app.remote_images = !g_app.remote_images;
            updateDocumentMetrics();
            snapScroll(g_app.scroll_y);
        },
        .quit => {
            std.c.exit(0);
        },
        .native => {},
    }
}

// Centered cheat-sheet overlay (issue #54): geometry comes from the same
// table as the key handler (see help_overlay.emitOverlay). Per-command
// damage gating (the dmg parameter) culls off-region overlay pixels on
// partial passes (#389 GPU: the card no longer re-rasterizes all 31 runs
// when the damage is an unrelated line elsewhere); the dim fullscreen
// rect still paints whenever any part of it is kept, so the modal card is
// never left half-drawn. Pixels reuse platform_draw_text, which also
// records the runs in the text model (selection and clipboard).
fn drawHelpOverlay(dmg: damage.Damage) void {
    const theme = if (g_app.is_dark_theme) layout.Theme.dark else layout.Theme.light;
    var cmds: [32]layout.DrawCommand = undefined;
    const n = help_overlay.emitOverlay(&cmds, g_app.window_width, g_app.window_height, theme);
    for (cmds[0..n]) |cmd| {
        switch (cmd.kind) {
            .fill_rect => {
                const r = dmg.clip(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h);
                if (r.isEmpty()) continue;
                bridge.platform_draw_rect(
                    r.x,
                    r.y,
                    r.w,
                    r.h,
                    cmd.color.r,
                    cmd.color.g,
                    cmd.color.b,
                    cmd.color.a,
                );
            },
            .text_run => {
                if (!dmg.keeps(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h)) {
                    // Record-only path (same contract as the main text_run
                    // arm below): the selection/hover/link model must see
                    // overlay runs even when their pixels are culled.
                    bridge.platform_register_text_run(
                        cmd.text.ptr,
                        @intCast(cmd.text.len),
                        cmd.rect.x,
                        cmd.rect.y,
                        cmd.rect.w,
                        cmd.rect.h,
                        cmd.font_size,
                        1,
                        0,
                        0,
                        0,
                        null,
                        0,
                    );
                    continue;
                }
                const is_bold: c_int = if (cmd.style.bold) 1 else 0;
                bridge.platform_draw_text(
                    cmd.text.ptr,
                    @intCast(cmd.text.len),
                    cmd.rect.x,
                    cmd.rect.y,
                    cmd.font_size,
                    is_bold,
                    0,
                    0,
                    0,
                    cmd.color.r,
                    cmd.color.g,
                    cmd.color.b,
                    cmd.color.a,
                    null,
                    0,
                );
            },
            else => {},
        }
    }
}

// Open a damage clip for partial passes; full passes paint unclipped.
// Out-of-line (not inlined into onDraw) so the branch and call setup live
// here, not in the hot function body: __TEXT sits near a page boundary.
// Nest-safe: block clips save/restore inside this one; register-only paths
// are unaffected since a clip gates pixels, never state. Returns whether
// the caller must close the clip.
fn clipPassToDamage(dmg: damage.Damage) bool {
    if (dmg.full) return false;
    bridge.platform_begin_clip(dmg.rect.x, dmg.rect.y, dmg.rect.w, dmg.rect.h);
    return true;
}

fn onDraw(w: c_int, h: c_int) callconv(.c) void {
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    if (fw != g_app.window_width or fh != g_app.window_height) {
        g_app.window_width = fw;
        g_app.window_height = fh;
        updateDocumentMetrics();
    }
    foldPendingScroll(1.0);

    syncThemeToPlatform();
    bridge.platform_sync_scroll(g_app.scroll_y);
    bridge.platform_sync_overshoot(g_edge.overshoot);
    bridge.platform_set_scroll_info(g_app.scroll_y, g_app.max_scroll_y, g_app.window_height);

    // Damage tracking: AppKit reports the dirty rect for this draw.
    // Full-screen redraw happens only when the pending rect covers the view
    // (resize, theme toggle) or is absent (headless, first draw). Scroll
    // blits on the platform (#384), so scroll damage is the exposed strip
    // only. Partial damage culls off-region pixel commands below.
    var pdx: f32 = 0.0;
    var pdy: f32 = 0.0;
    var pdw: f32 = 0.0;
    var pdh: f32 = 0.0;
    const has_pending = bridge.platform_get_pending_damage(&pdx, &pdy, &pdw, &pdh) != 0;
    const dmg = damage.Damage.fromPending(has_pending, pdx, pdy, pdw, pdh, g_app.window_width, g_app.window_height);

    // Per-frame memo resets (issue #385): the find floor and the visited
    // latch are keyed by this frame's command stream — a new draw starts
    // both cold, exactly like the old per-run searches/probes.
    g_find_search_floor = 0;
    g_visited_memo_ptr = 0;
    g_visited_memo_len = 0;
    var vp_config = layout.ViewportConfig{
        .window_width = g_app.window_width,
        .window_height = g_app.window_height,
        .scroll_y = g_app.scroll_y,
        .base_font_size = g_text_scale.effectiveBase(),
        .block_scroll_x = &g_app.block_scroll_x,
        .is_dark_theme = g_app.is_dark_theme,
        .checkpoints = g_checkpoints[0..g_checkpoint_count],
        .image_size_fn = gatedImageSize,
        .math_size_fn = liveMathSizeFn(),
        .math_error_fn = liveMathErrorFn(),
        .math_box_cache = &g_math_box_cache,
        .token_cache = &g_token_cache,
        .ordered_markers = &g_markers,
        .ref_defs = g_refdefs[0..g_refdef_count],
        .entities = &g_entities,
        .join_buf = &g_joinbuf,
    };
    pluginAttachConfig(&vp_config);

    var t_layout_ns: u64 = 0;
    if (build_options.test_hooks and g_sweep_active) t_layout_ns = nowNs();
    // Scroll fast path (#384): same-scroll damage repaints (selection,
    // GIF ticks, hover) reuse the cached frame instead of re-running
    // layout. Registration/state records replay verbatim, so the text
    // model rebuilds bit-identically and the damage-parity contract holds.
    // Scroll changes always miss and re-lay out: the cache holds
    // viewport-window rows only, and a shifted replay would serve stale
    // rows past the fold (live blank expose strips).
    var cmd_count: usize = 0;
    const content_id = scrollContentId();
    // Test-only layout forcing (idempotence isolation): comptime-folded away
    // in ship builds so the hot path keeps its exact shape and __TEXT.
    const force_layout = build_options.test_hooks and g_no_reuse;
    const reused: ?usize = if (force_layout) null else g_scroll_cache.reuse(g_scroll_cached_cmds[0..g_scroll_cache.count], &g_commands_buffer, vp_config, content_id, 0);
    if (reused) |n| {
        cmd_count = n;
    } else {
        g_markers.reset();
        g_entities.reset();
        g_joinbuf.reset();
        cmd_count = layout.layoutViewport(
            g_app.bytes,
            g_app.lines[0..g_app.line_count],
            &vp_config,
            &g_commands_buffer,
        );
        const take = @min(cmd_count, g_scroll_cached_cmds.len);
        @memcpy(g_scroll_cached_cmds[0..take], g_commands_buffer[0..take]);
        g_scroll_cache.snapshot(g_scroll_cached_cmds[0..take], take, vp_config, content_id, 0, 1.0);
    }
    g_last_drawn_scroll = g_app.scroll_y;
    g_last_drawn_overshoot = g_edge.overshoot;
    var t_paint_ns: u64 = 0;
    if (build_options.test_hooks and g_sweep_active) t_paint_ns = nowNs();

    // Headless layout probe (read-test binary only): dump the emitted command
    // stream so partial-damage renders can be diffed against the full
    // stream. Compiled out of ship builds.
    if (build_options.test_hooks and g_dump_commands) {
        std.debug.print("Commands: {d}\n", .{cmd_count});
        for (g_commands_buffer[0..cmd_count]) |cmd| {
            const kept: u8 = if (dmg.keeps(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h)) 1 else 0;
            const tlen: usize = @min(cmd.text.len, 48);
            const showlen: usize = if (cmd.text.len > 100000) 0 else tlen;
            std.debug.print("CMD {s} {d:.1} {d:.1} {d:.1} {d:.1} kept={d} rgb={d},{d},{d} len={d} fs={d:.1} txt='{s}' sid={d} max={d:.1}\n", .{
                @tagName(cmd.kind),
                cmd.rect.x,
                cmd.rect.y,
                cmd.rect.w,
                cmd.rect.h,
                kept,
                cmd.color.r,
                cmd.color.g,
                cmd.color.b,
                cmd.text.len,
                cmd.font_size,
                cmd.text[0..showlen],
                cmd.scrollable_id,
                cmd.max_scroll_x,
            });
        }
    }

    // Partial-damage passes hard-clip to the damage rect (see clipPassToDamage:
    // translucent pixels are not idempotent under src-over, so unclipped
    // repaints of boundary-crossing records accumulated an extra coat on
    // every partial draw — flicker during GIF ticks/selection drags, residue
    // on drag-back, proven by --select-drag differing from a fresh render).
    const clipped_pass = @call(.never_inline, clipPassToDamage, .{dmg});
    for (g_commands_buffer[0..cmd_count]) |cmd| {
        switch (cmd.kind) {
            .fill_rect => {
                // Background fills are clipped to the damage; off-region
                // pixels are skipped entirely on partial redraws.
                const r = dmg.clip(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h);
                if (r.isEmpty()) continue;
                bridge.platform_draw_rect(
                    r.x,
                    r.y,
                    r.w,
                    r.h,
                    cmd.color.r,
                    cmd.color.g,
                    cmd.color.b,
                    cmd.color.a,
                );
            },
            .code_block_bg => {
                // Hit-test registration is state, not pixels: always process
                // so hover survives partial redraws. Only pixels are culled.
                const r = dmg.clip(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h);
                if (!r.isEmpty()) {
                    bridge.platform_draw_rect(
                        r.x,
                        r.y,
                        r.w,
                        r.h,
                        cmd.color.r,
                        cmd.color.g,
                        cmd.color.b,
                        cmd.color.a,
                    );
                }
                bridge.platform_register_code_block(
                    cmd.rect.x,
                    cmd.rect.y,
                    cmd.rect.w,
                    cmd.rect.h,
                    cmd.text.ptr,
                    @intCast(cmd.text.len),
                );
            },
            .register_scrollable_block => {
                // #314: push the live offset so ObjC maps document-space
                // selection endpoints back to view space after h-scroll.
                const live_off: f32 = if (cmd.scrollable_id >= 0 and cmd.scrollable_id < MAX_SCROLLABLE_BLOCKS)
                    std.math.clamp(g_app.block_scroll_x[@intCast(cmd.scrollable_id)], 0.0, cmd.max_scroll_x)
                else
                    0.0;
                bridge.platform_register_scrollable_block(
                    cmd.scrollable_id,
                    cmd.rect.x,
                    cmd.rect.y,
                    cmd.rect.w,
                    cmd.rect.h,
                    cmd.max_scroll_x,
                    live_off,
                );
                if (cmd.scrollable_id >= 0 and cmd.scrollable_id < MAX_SCROLLABLE_BLOCKS) {
                    const id: usize = @intCast(cmd.scrollable_id);
                    g_app.block_max_scroll_x[id] = cmd.max_scroll_x;
                }
            },
            .begin_clip => {
                bridge.platform_begin_clip(
                    cmd.rect.x,
                    cmd.rect.y,
                    cmd.rect.w,
                    cmd.rect.h,
                );
            },
            .end_clip => {
                bridge.platform_end_clip();
            },
            .line => {
                if (!dmg.keeps(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h)) continue;
                bridge.platform_draw_rect(
                    cmd.rect.x,
                    cmd.rect.y,
                    cmd.rect.w,
                    cmd.rect.h,
                    cmd.color.r,
                    cmd.color.g,
                    cmd.color.b,
                    cmd.color.a,
                );
            },
            .text_run => {
                const is_bold: c_int = if (cmd.style.bold) 1 else 0;
                const is_italic: c_int = if (cmd.style.italic) 1 else 0;
                const is_mono: c_int = if (cmd.style.code) 1 else 0;
                const is_heading: c_int = if (cmd.style.heading) 1 else 0;

                const url_ptr = if (cmd.link_target) |t| t.ptr else null;
                const url_len: c_int = if (cmd.link_target) |t| @intCast(t.len) else 0;

                if (!dmg.keeps(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h)) {
                    // Pixels culled, but the selection/hover/link record model
                    // must still be rebuilt (regression: partial draws starved
                    // it, breaking highlight painting — see damage.zig).
                    bridge.platform_register_text_run(
                        cmd.text.ptr,
                        @intCast(cmd.text.len),
                        cmd.rect.x,
                        cmd.rect.y,
                        cmd.rect.w,
                        cmd.rect.h,
                        cmd.font_size,
                        is_bold,
                        is_italic,
                        is_mono,
                        is_heading,
                        url_ptr,
                        url_len,
                    );
                    continue;
                }

                // Visited-link state (issue #25): the platform owns the
                // clicked-URL set; linked runs query it and take the theme
                // visited color. Link runs are rare, so the FFI round-trip
                // never touches the hot path. Per-frame memo (issue #385):
                // one URL repeats across the runs of a wrapped link — the
                // first run's verdict is latched by slice identity, so the
                // rest skip the FFI with the identical color.
                var run_color = cmd.color;
                if (cmd.link_target) |t| {
                    if (t.len > 0 and visitedCached(t)) {
                        run_color = if (g_app.is_dark_theme)
                            layout.Theme.dark.link_visited
                        else
                            layout.Theme.light.link_visited;
                    }
                }
                // Find washes paint first, glyphs over them (#42). Theme
                // taken by pointer so the per-run call moves 24 bytes,
                // not a whole Theme struct.
                if (g_find_count > 0) {
                    const th = if (g_app.is_dark_theme) &layout.Theme.dark else &layout.Theme.light;
                    paintFindHighlights(&cmd, &th.find_bg, &th.find_current);
                }
                bridge.platform_draw_text(
                    cmd.text.ptr,
                    @intCast(cmd.text.len),
                    cmd.rect.x,
                    cmd.rect.y,
                    cmd.font_size,
                    is_bold,
                    is_italic,
                    is_mono,
                    is_heading,
                    run_color.r,
                    run_color.g,
                    run_color.b,
                    run_color.a,
                    url_ptr,
                    url_len,
                );
                if (cmd.style.strikethrough and cmd.rect.w > 0) {
                    const sy = cmd.rect.y + cmd.font_size * 0.56;
                    bridge.platform_draw_rect(
                        cmd.rect.x,
                        sy,
                        cmd.rect.w,
                        1.0,
                        run_color.r,
                        run_color.g,
                        run_color.b,
                        run_color.a,
                    );
                }
            },
            .image => {
                if (!dmg.keeps(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h)) continue;
                const url_ptr = if (cmd.link_target) |t| t.ptr else null;
                const url_len: c_int = if (cmd.link_target) |t| @intCast(t.len) else 0;
                // Privacy gate (issue #52): blocked remote URLs never reach
                // the platform loader (which is what would fetch them).
                // They degrade to the same muted placeholder box the loader
                // draws for failures — pixels only, no fetch, no hang.
                // Alt text rides along for the muted placeholder box (#45);
                // loaded images ignore it.
                if (cmd.link_target) |t| {
                    if (remote_policy.blockedByPolicy(t, g_app.remote_images)) {
                        bridge.platform_draw_rect(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h, 28, 28, 32, 255);
                        bridge.platform_draw_rect(cmd.rect.x, cmd.rect.y, cmd.rect.w, 1.0, 80, 40, 40, 255);
                        continue;
                    }
                }
                bridge.platform_draw_image(
                    url_ptr,
                    url_len,
                    cmd.rect.x,
                    cmd.rect.y,
                    cmd.rect.w,
                    cmd.rect.h,
                    cmd.text.ptr,
                    @intCast(cmd.text.len),
                );
            },
            .math => {
                // ZaTeX native box (LaTeX math plugin): never selected,
                // never linked — pixels only, like images. The platform
                // re-lays out synchronously from the same content bytes
                // the size query measured, so draw always matches layout.
                if (!dmg.keeps(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h)) continue;
                if (cmd.text.len == 0) continue;
                bridge.platform_draw_math(
                    cmd.text.ptr,
                    @intCast(cmd.text.len),
                    if (cmd.style.math_display) 1 else 0,
                    cmd.font_size,
                    cmd.rect.x,
                    cmd.rect.y,
                    cmd.color.r,
                    cmd.color.g,
                    cmd.color.b,
                    cmd.color.a,
                );
            },
            .inline_code_bg => {
                // Inline-code pill: rounded fill + 1px border. Culled like
                // text runs; the partial-damage hard clip confines pixels.
                if (!dmg.keeps(cmd.rect.x, cmd.rect.y, cmd.rect.w, cmd.rect.h)) continue;
                const bd = if (g_app.is_dark_theme)
                    layout.Theme.dark.code_border
                else
                    layout.Theme.light.code_border;
                bridge.platform_draw_pill(
                    cmd.rect.x,
                    cmd.rect.y,
                    cmd.rect.w,
                    cmd.rect.h,
                    layout.inline_code_radius,
                    cmd.color.r,
                    cmd.color.g,
                    cmd.color.b,
                    cmd.color.a,
                    bd.r,
                    bd.g,
                    bd.b,
                    bd.a,
                );
            },
        }
    }

    // Draw minimalist ambient reading progress indicator (thin 2px filament on right)
    if (g_app.max_scroll_y > 0 and dmg.keeps(g_app.window_width - 3.0, 0.0, 2.0, g_app.window_height)) {
        const bar_height: f32 = layout.SCROLLBAR_THUMB_H;
        const bar_y = layout.scrollbarThumbY(g_app.scroll_y, g_app.max_scroll_y, g_app.window_height);
        const bar_color = if (g_app.is_dark_theme)
            layout.Color{ .r = 90, .g = 160, .b = 255, .a = 180 }
        else
            layout.Color{ .r = 40, .g = 120, .b = 240, .a = 180 };

        bridge.platform_draw_rect(
            g_app.window_width - 3.0,
            bar_y,
            2.0,
            bar_height,
            bar_color.r,
            bar_color.g,
            bar_color.b,
            bar_color.a,
        );
    }
    if (clipped_pass) {
        bridge.platform_end_clip();
    }
    // #389 (GPU): close the fill-color batch the text-run loop opened.
    // Idempotent: partial passes that never drew text close a never-opened
    // batch (no-op), and the drawRect-side close below double-closes
    // safely (live path calls onDraw through the same context).
    bridge.platform_batch_end();

    // Find landing (issues #42/#386): scrollFindTo already snaps exactly
    // on the match's wrapped row, so no chase steps follow. The armed flag
    // is disarmed here if ever set (legacy headless paths); the draw never
    // issues follow-up scrolls or extra fullscreen redraws.
    if (g_find_chase_armed) {
        g_find_chase_armed = false;
    }

    // Modal cheat sheet paints above everything; per-command damage
    // gating inside drawHelpOverlay culls off-region overlay pixels on
    // partial passes (#389 GPU). The overlay is a modal card: any damage
    // while it is visible repaints at least the card (full passes keep
    // everything; partial passes keep exactly the intersected runs).
    if (g_show_help) drawHelpOverlay(dmg);
    // Remote-image privacy indicator (issue #52): visible whenever the
    // document contains remote content. Painted last; damage-gated so a
    // partial pass far from the top-right corner skips it, clipped to the
    // damage when kept so it can never be left half-drawn.
    if (g_remote_seen) {
        const ind_on = g_app.remote_images;
        const ind_text = if (ind_on) "remote images on (i to block)" else "remote images off (i to allow)";
        const ind_fs: f32 = 12.0;
        const ind_w = layout.measureTextEx(ind_text, ind_fs, false, false, false, false);
        const ind_x = g_app.window_width - ind_w - 14.0;
        if (!dmg.keeps(ind_x - 2.0, 6.0, ind_w + 4.0, ind_fs * 1.75 + 4.0)) {
            // Off-damage: skip pixels entirely.
        } else {
            const ind_color = if (g_app.is_dark_theme)
                layout.Color{ .r = 140, .g = 140, .b = 145, .a = 255 }
            else
                layout.Color{ .r = 105, .g = 110, .b = 118, .a = 255 };
            bridge.platform_draw_text(
                ind_text.ptr,
                @intCast(ind_text.len),
                ind_x,
                8.0,
                ind_fs,
                0,
                0,
                0,
                0,
                ind_color.r,
                ind_color.g,
                ind_color.b,
                ind_color.a,
                null,
                0,
            );
        }
    }

    // First frame committed: image decodes may start now, off the startup
    // critical path. Headless one-shots skip this (placeholders are the
    // deterministic expected output there); settle runs arm explicitly.
    if (!g_first_paint_done) {
        g_first_paint_done = true;
        if (!g_headless_oneshot) bridge.platform_arm_images();
    }

    // Scroll-sweep profiler row (read-test binary only): per-offset phase
    // timings plus workload counters. Compiled out of ship builds.
    if (build_options.test_hooks and g_sweep_active) {
        const t_end_ns = nowNs();
        var shape_hits: u64 = 0;
        var shape_misses: u64 = 0;
        var atlas_flushes: u64 = 0;
        bridge.platform_glyph_cache_stats(&shape_hits, &shape_misses, &atlas_flushes);
        std.debug.print("SWEEP off={d:.0} layout_us={d} paint_us={d} cmds={d} img={d} hits={d} miss={d} flush={d}\n", .{
            g_app.scroll_y,
            (t_paint_ns - t_layout_ns) / 1000,
            (t_end_ns - t_paint_ns) / 1000,
            cmd_count,
            bridge.platform_test_image_draws(),
            shape_hits,
            shape_misses,
            atlas_flushes,
        });
    }
}

// ---------------------------------------------------------------------------
// Minimal production CLI surface (issue #55): --help, --version, one
// positional document path, and `-`/piped stdin via bounded temp-file
// buffering (mmap needs a real file). Anything outside this interface is
// rejected with a usage hint, never silently absorbed. Raw std.c.write
// only: no std.fmt linkage may leak into ship builds (__TEXT budget).
// The stamp comes from -Dversion= (release.yml passes the tag); local
// builds carry the dev default.
const READ_VERSION = build_options.app_version;
const CLI_USAGE =
    \\Usage: read [--help] [--version] [file]
    \\  file       Markdown document to open (default: built-in welcome doc)
    \\  -          Read Markdown from stdin (max 32 MiB)
    \\  --help     Print this help and exit
    \\  --version  Print version and exit
    \\
;
const CLI_VERSION_LINE = "read " ++ READ_VERSION ++ "\n";
/// Bounded stdin spool: mmap needs a seekable file, so piped input lands in
/// a temp file first. Caps temp/resident cost; larger input is a clean
/// error, never a hang or OOM.
const STDIN_MAX_BYTES: usize = 32 * 1024 * 1024;

fn cliIsHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help");
}

fn cliIsVersion(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--version");
}

fn cliIsStdinDash(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-");
}

fn cliWriteStderr(msg: []const u8) void {
    // Windows: std.c.write takes a HANDLE there, so go through
    // GetStdHandle + WriteFile (same raw-write discipline, no std.fmt).
    if (comptime builtin.os.tag == .windows) {
        const h = GetStdHandle(-12);
        if (h != null and h != INVALID_HANDLE_VALUE) {
            var done: u32 = 0;
            _ = WriteFile(h.?, msg.ptr, @intCast(msg.len), &done, null);
        }
    } else {
        _ = std.c.write(std.posix.STDERR_FILENO, msg.ptr, msg.len);
    }
}

fn cliWriteStdout(msg: []const u8) void {
    if (comptime builtin.os.tag == .windows) {
        const h = GetStdHandle(-11);
        if (h != null and h != INVALID_HANDLE_VALUE) {
            var done: u32 = 0;
            _ = WriteFile(h.?, msg.ptr, @intCast(msg.len), &done, null);
        }
    } else {
        _ = std.c.write(std.posix.STDOUT_FILENO, msg.ptr, msg.len);
    }
}

// Minimal Windows console/file shims (production CLI paths only): raw
// kernel32 declarations in the same style as src/core/mmap.zig, so no new
// module or heap dependency. POSIX builds never reference them.
const INVALID_HANDLE_VALUE: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
extern "kernel32" fn GetStdHandle(nStdHandle: i32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn WriteFile(hFile: *anyopaque, lpBuffer: [*]const u8, nBytes: u32, lpWritten: *u32, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;

fn cliUsageError(detail: ?[]const u8) noreturn {
    if (detail) |msg| {
        cliWriteStderr("read: ");
        cliWriteStderr(msg);
        cliWriteStderr("\n");
    }
    cliWriteStderr(CLI_USAGE);
    std.c.exit(2);
}

/// fstat mode carries a piped/redirected document (FIFO, regular file,
/// socket) as opposed to an interactive terminal, /dev/null, or TTY.
/// Windows has no mode bits (std.posix.S is void there): never piped.
fn stdinCarriesDocument(mode: std.posix.mode_t) bool {
    if (comptime builtin.os.tag == .windows) {
        return false;
    } else {
        return switch (mode & std.posix.S.IFMT) {
            std.posix.S.IFIFO, std.posix.S.IFREG, std.posix.S.IFSOCK => true,
            else => false,
        };
    }
}

/// fstat mode of stdin, or null when it cannot be queried (closed stdin,
/// Windows). Darwin uses libc fstat; Linux uses statx(AT_EMPTY_PATH) — the
/// same split as MappedFile.open (see mmap.zig), because Zig 0.16 leaves
/// libc fstat void on Linux.
fn stdinMode() ?std.posix.mode_t {
    // comptime-first: the Linux branch references std.os.linux and the
    // fallback references std.posix.STDIN_FILENO, neither of which resolves
    // on Windows (analyzed even when unreachable at runtime).
    if (comptime builtin.os.tag == .windows) {
        return null;
    } else if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var sx = std.mem.zeroes(linux.Statx);
        const err = linux.errno(linux.statx(
            std.posix.STDIN_FILENO,
            "",
            linux.AT.EMPTY_PATH,
            .{ .MODE = true },
            &sx,
        ));
        if (err != .SUCCESS or !sx.mask.MODE) return null;
        return @intCast(sx.mode & 0xFFFF);
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(std.posix.STDIN_FILENO, &st) != 0) return null;
        return st.mode;
    }
}

/// True when stdin is a pipe/file/socket (i.e. `curl … | read` should read
/// it). Terminals and character devices keep the default welcome doc.
fn stdinPiped() bool {
    const mode = stdinMode() orelse return false;
    return stdinCarriesDocument(mode);
}

/// Spool stdin (bounded by STDIN_MAX_BYTES) into a temp file and return its
/// path (borrowed from `buf`). The name embeds our pid, so no live process
/// shares it; stale files from crashed runs are unlinked before create.
fn spoolStdinToTemp(buf: *[std.fs.max_path_bytes:0]u8) ![:0]const u8 {
    var win_tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const raw_tmpdir: []const u8 = if (comptime builtin.os.tag == .windows) blk: {
        var tmp_w: [std.fs.max_path_bytes]u16 = undefined;
        const wlen = GetTempPathW(@intCast(tmp_w.len), &tmp_w);
        if (wlen > 0 and wlen < tmp_w.len) {
            if (std.unicode.utf16LeToUtf8(&win_tmp_buf, tmp_w[0..wlen])) |ulen| {
                break :blk win_tmp_buf[0..ulen];
            } else |_| {}
        }
        if (std.c.getenv("TEMP")) |z| break :blk std.mem.span(@as([*:0]const u8, z));
        if (std.c.getenv("TMP")) |z| break :blk std.mem.span(@as([*:0]const u8, z));
        break :blk ".";
    } else if (std.c.getenv("TMPDIR")) |z|
        std.mem.span(@as([*:0]const u8, z))
    else
        "/tmp";
    var tmpdir = raw_tmpdir;
    while (tmpdir.len > 1 and (tmpdir[tmpdir.len - 1] == '/' or tmpdir[tmpdir.len - 1] == '\\')) {
        tmpdir = tmpdir[0 .. tmpdir.len - 1];
    }
    const stem = if (comptime builtin.os.tag == .windows) "\\read-stdin-" else "/read-stdin-";
    const suffix = ".md";
    const fallback_dir = if (comptime builtin.os.tag == .windows) "." else "/tmp";
    // 20 digits of pid + slack; fall back when tmpdir is empty or absurdly long.
    const need = tmpdir.len + stem.len + 20 + suffix.len;
    const dir: []const u8 = if (tmpdir.len > 0 and need <= buf.len) tmpdir else fallback_dir;
    var len: usize = 0;
    @memcpy(buf[len..][0..dir.len], dir);
    len += dir.len;
    @memcpy(buf[len..][0..stem.len], stem);
    len += stem.len;
    var pid: u32 = if (comptime builtin.os.tag == .windows)
        GetCurrentProcessId()
    else
        @bitCast(std.c.getpid());
    var digits: [20]u8 = undefined;
    var ndigits: usize = 0;
    if (pid == 0) {
        digits[0] = '0';
        ndigits = 1;
    } else {
        while (pid > 0) : (pid /= 10) {
            digits[ndigits] = @intCast('0' + (pid % 10));
            ndigits += 1;
        }
        std.mem.reverse(u8, digits[0..ndigits]);
    }
    @memcpy(buf[len..][0..ndigits], digits[0..ndigits]);
    len += ndigits;
    @memcpy(buf[len..][0..suffix.len], suffix);
    len += suffix.len;
    buf[len] = 0;
    const path = buf[0..len :0];

    // Windows spool (explicit `-` only: piped-stdin detection is off
    // there): kernel32 CreateFileW/ReadFile/WriteFile, same bounded
    // exclusive-create discipline as the POSIX path below.
    if (comptime builtin.os.tag == .windows) {
        return spoolStdinToTempWindows(path);
    } else {
        deletePathZ(path);
        const fd = try std.posix.openat(
            std.posix.AT.FDCWD,
            path,
            .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true },
            0o600,
        );
        defer _ = std.c.close(fd);
        var chunk: [64 * 1024]u8 = undefined;
        var total: usize = 0;
        while (true) {
            const n = try std.posix.read(std.posix.STDIN_FILENO, &chunk);
            if (n == 0) break;
            total += n;
            if (total > STDIN_MAX_BYTES) {
                deletePathZ(path);
                return error.StdinTooLarge;
            }
            var off: usize = 0;
            while (off < n) {
                const w: isize = std.c.write(fd, chunk[off..n].ptr, n - off);
                if (w <= 0 or w > @as(isize, @intCast(n - off))) return error.StdinSpoolFailed;
                off += @intCast(w);
            }
        }
        return path;
    }
}

// Windows stdin spool (see above): forward slashes are accepted by the
// Win32 file APIs, so no path rewrite is needed. Cold path only.
fn spoolStdinToTempWindows(path: [:0]const u8) ![:0]const u8 {
    var path_w: [std.fs.max_path_bytes:0]u16 = undefined;
    const wlen = try std.unicode.utf8ToUtf16Le(&path_w, path);
    path_w[wlen] = 0;
    _ = DeleteFileW(@ptrCast(&path_w));
    const fh = CreateFileW(
        @ptrCast(&path_w),
        0x40000000, // GENERIC_WRITE
        0,
        null,
        1, // CREATE_NEW (exclusive, like O_EXCL above)
        0x80, // FILE_ATTRIBUTE_NORMAL
        null,
    );
    if (fh == null or fh == INVALID_HANDLE_VALUE) return error.StdinSpoolFailed;
    var fh_open = true;
    defer if (fh_open) {
        _ = CloseHandle(fh.?);
    };
    const stdin_h = GetStdHandle(-10);
    if (stdin_h == null or stdin_h == INVALID_HANDLE_VALUE) {
        _ = CloseHandle(fh.?);
        fh_open = false;
        _ = DeleteFileW(@ptrCast(&path_w));
        return error.StdinSpoolFailed;
    }
    var chunk: [64 * 1024]u8 = undefined;
    var total: usize = 0;
    while (true) {
        var got: u32 = 0;
        if (ReadFile(stdin_h.?, &chunk, chunk.len, &got, null) == 0) {
            // Windows anonymous pipes signal EOF with FALSE + ERROR_BROKEN_PIPE (109).
            if (GetLastError() == 109) break;
            _ = CloseHandle(fh.?);
            fh_open = false;
            _ = DeleteFileW(@ptrCast(&path_w));
            return error.StdinSpoolFailed;
        }
        if (got == 0) break;
        total += got;
        if (total > STDIN_MAX_BYTES) {
            _ = CloseHandle(fh.?);
            fh_open = false;
            _ = DeleteFileW(@ptrCast(&path_w));
            return error.StdinTooLarge;
        }
        var off: usize = 0;
        while (off < got) {
            var wrote: u32 = 0;
            if (WriteFile(fh.?, chunk[off..got].ptr, @intCast(got - off), &wrote, null) == 0 or wrote == 0) {
                _ = CloseHandle(fh.?);
                fh_open = false;
                _ = DeleteFileW(@ptrCast(&path_w));
                return error.StdinSpoolFailed;
            }
            off += wrote;
        }
    }
    return path;
}

extern "kernel32" fn CreateFileW(lpFileName: [*:0]const u16, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: ?*anyopaque, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn ReadFile(hFile: *anyopaque, lpBuffer: [*]u8, nBytes: u32, lpRead: *u32, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn DeleteFileW(lpFileName: [*:0]const u16) callconv(.winapi) c_int;
extern "kernel32" fn GetTempPathW(nBufferLength: u32, lpBuffer: [*]u16) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

pub fn main(init: std.process.Init.Minimal) !void {
    var in_fence: simd.FenceState = .{};
    var file_path: ?[]const u8 = null;
    var stdin_dash = false;

    // Parse command line arguments.
    // Production surface is --help, --version, one positional path, and `-`
    // for stdin. The whole headless test CLI (--screenshot, --scroll,
    // --scroll-sweep, --damage, --dump-*, --select*, --probe-px,
    // --force-scale, --settle-images) lives behind ONE comptime gate so the
    // ship binary contains none of it; it runs only in the read-test
    // binary. Trust the compiler.
    // initAllocator on every platform (== init elsewhere): Windows has no
    // init (WTF-16 argv needs the heap), cold path only.
    var args_it = try std.process.Args.Iterator.initAllocator(init.args, std.heap.page_allocator);
    defer args_it.deinit();
    // Capture argv[0] for bundle-Resources helper resolution (plugin probe:
    // `<exe-dir>/../Resources/read-plugin-render.sh`). Best effort only.
    if (args_it.next()) |exe_arg| {
        const take = @min(exe_arg.len, g_exe_path_buf.len);
        @memcpy(g_exe_path_buf[0..take], exe_arg[0..take]);
        g_exe_path = g_exe_path_buf[0..take];
    }
    var screenshot_path: ?[*:0]const u8 = null;
    var find_cli_query: ?[]const u8 = null;
    var dump_records = false;
    var settle_images_ms: i64 = 0;

    if (!build_options.test_hooks) {
        // Production owns no test flags; the reset stores keep the hook
        // vars observably settled on this path.
        screenshot_path = null;
        dump_records = false;
        settle_images_ms = 0;
        while (args_it.next()) |arg| {
            if (cliIsHelp(arg)) {
                cliWriteStdout(CLI_USAGE);
                std.c.exit(0);
            } else if (cliIsVersion(arg)) {
                cliWriteStdout(CLI_VERSION_LINE);
                std.c.exit(0);
            } else if (cliIsStdinDash(arg)) {
                if (stdin_dash or file_path != null) cliUsageError("unexpected extra document argument");
                stdin_dash = true;
            } else if (arg.len > 0 and arg[0] == '-') {
                cliUsageError(arg);
            } else if (file_path != null) {
                cliUsageError("unexpected extra document argument");
            } else {
                file_path = arg;
            }
        }
    } else {
        while (args_it.next()) |arg| {
            if (cliIsHelp(arg)) {
                cliWriteStdout(CLI_USAGE);
                std.c.exit(0);
            } else if (cliIsVersion(arg)) {
                cliWriteStdout(CLI_VERSION_LINE);
                std.c.exit(0);
            } else if (cliIsStdinDash(arg)) {
                if (stdin_dash or file_path != null) cliUsageError("unexpected extra document argument");
                stdin_dash = true;
            } else if (std.mem.eql(u8, arg, "--screenshot")) {
                if (args_it.next()) |sc_path| {
                    screenshot_path = @ptrCast(sc_path.ptr);
                }
            } else if (std.mem.eql(u8, arg, "--scroll")) {
                if (args_it.next()) |sc_str| {
                    g_app.scroll_y = parseF32(sc_str);
                    g_smooth.snapTo(g_app.scroll_y, std.math.inf(f32));
                }
            } else if (std.mem.eql(u8, arg, "--scroll-x-end")) {
                // Screenshot affordance (mirrors --scroll): park every
                // horizontal block at its end so end-state shadows (left
                // edge) can be captured. Layout clamps each to its max.
                for (&g_app.block_scroll_x) |*s| s.* = std.math.inf(f32);
            } else {
            // Document paths land in file_path from any position; hook
            // flags (and their consumed values, taken above) never do, so
            // a missing document still falls back to the default doc.
            // Single-dash non-`-` tokens are rejected (never absorbed as a
            // path); same for a second positional and unknown `--` flags
            // (the chain below ends in a usage error for those).
            if (arg.len > 0 and arg[0] == '-') {
                if (!std.mem.startsWith(u8, arg, "--")) cliUsageError(arg);
            } else if (file_path != null) {
                cliUsageError("unexpected extra document argument");
            } else {
                file_path = arg;
            }
            // Headless test-hooks matching (read-test binary only): ONE
            // comptime gate for the whole tail, so ship builds emit zero
            // bytes here — no per-flag scaffolding, no flag literals, no
            // page-boundary cascade (__TEXT budget; see size_gate.sh).
            // New hooks flags belong in this chain, in the same shape:
            // parse values only, never touch file_path.
            if (build_options.test_hooks) {
                if (std.mem.eql(u8, arg, "--scroll-sweep")) {
                    // Scroll profiler: render offsets from,to,step in one
                    // process (+ --screenshot as scratch output).
                    if (args_it.next()) |sw_str| {
                        var it = std.mem.splitScalar(u8, sw_str, ',');
                        var vals: [3]f32 = [_]f32{0.0} ** 3;
                        var i: usize = 0;
                        while (it.next()) |num| {
                            if (i >= vals.len) break;
                            vals[i] = std.fmt.parseFloat(f32, num) catch 0.0;
                            i += 1;
                        }
                        g_sweep_from = vals[0];
                        g_sweep_to = vals[1];
                        g_sweep_step = vals[2];
                        g_sweep_active = true;
                    }
                } else if (std.mem.eql(u8, arg, "--damage")) {
                    // Parity-test hook: inject synthetic pending damage.
                    if (args_it.next()) |dmg_str| {
                        var it = std.mem.splitScalar(u8, dmg_str, ',');
                        const dx = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const dy = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const dw = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const dh = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        bridge.platform_set_test_damage(dx, dy, dw, dh, 1);
                    }
                } else if (std.mem.eql(u8, arg, "--dump-records")) {
                    dump_records = true;
                } else if (std.mem.eql(u8, arg, "--dump-commands")) {
                    g_dump_commands = true;
                } else if (std.mem.eql(u8, arg, "--settle-images")) {
                    settle_images_ms = 3000;
                } else if (std.mem.eql(u8, arg, "--light")) {
                    g_app.is_dark_theme = false;
                    g_app.theme_override = false;
                } else if (std.mem.eql(u8, arg, "--help-overlay")) {
                    g_show_help = true;
                } else if (std.mem.startsWith(u8, arg, "--probe-px=")) {
                    var it = std.mem.splitScalar(u8, arg["--probe-px=".len..], ',');
                    const qx = std.fmt.parseInt(c_int, it.next() orelse "0", 10) catch 0;
                    const qy = std.fmt.parseInt(c_int, it.next() orelse "0", 10) catch 0;
                    bridge.platform_probe_px_add(qx, qy);
                } else if (std.mem.startsWith(u8, arg, "--find=")) {
                    // Find screenshot: apply the query post-load (needs
                    // bytes + metrics), driving the same path as the bar.
                    find_cli_query = arg["--find=".len..];
                } else if (std.mem.eql(u8, arg, "--select")) {
                    // Selection screenshot: doc-space endpoints x1,y1,x2,y2.
                    if (args_it.next()) |sel_str| {
                        var it = std.mem.splitScalar(u8, sel_str, ',');
                        const x1 = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const y1 = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const x2 = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const y2 = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        bridge.platform_set_test_selection(x1, y1, x2, y2, 1);
                    }
                } else if (std.mem.eql(u8, arg, "--hover")) {
                    // Copy-button ghost probe: park the hover point (view
                    // space x,y) so the button paints headlessly.
                    if (args_it.next()) |hov_str| {
                        var it = std.mem.splitScalar(u8, hov_str, ',');
                        const hx = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const hy = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        bridge.platform_set_test_hover(hx, hy);
                    }
                } else if (std.mem.eql(u8, arg, "--button-damage")) {
                    // Damage-contract query: print the rect a button
                    // visibility flip invalidates for block bx,by,bw,bh.
                    if (args_it.next()) |bd_str| {
                        var it = std.mem.splitScalar(u8, bd_str, ',');
                        const bx = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const by = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const bw = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        const bh = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                        var ox: f32 = 0;
                        var oy: f32 = 0;
                        var ow: f32 = 0;
                        var oh: f32 = 0;
                        bridge.platform_test_button_damage(bx, by, bw, bh, &ox, &oy, &ow, &oh);
                        std.debug.print("BTNDMG={d:.1},{d:.1},{d:.1},{d:.1}\n", .{ ox, oy, ow, oh });
                    }
                } else if (std.mem.eql(u8, arg, "--force-scale")) {
                    // Force the headless output scale (e.g. 2 for the live
                    // Retina atlas path) to diff per-frame pixels.
                    if (args_it.next()) |sc_str| {
                        bridge.platform_set_test_scale(std.fmt.parseFloat(f32, sc_str) catch 0.0);
                    }
                } else if (std.mem.eql(u8, arg, "--repaint-idempotence")) {
                    // Repaint-idempotence probe (pill MISS/HIT parity): the
                    // dispatch below draws the same scrolled frame twice on
                    // one bitmap (caches warm on pass two, like live
                    // scrolling) to fixed /tmp paths the caller diffs.
                    // Needs --screenshot as well (all headless dispatch does).
                    g_repaint_active = true;
                } else if (std.mem.eql(u8, arg, "--no-reuse")) {
                    // Idempotence-probe isolation: every draw re-runs layout
                    // instead of replaying the scroll-frame snapshot.
                    g_no_reuse = true;
                } else if (std.mem.eql(u8, arg, "--pill-direct")) {
                    // Tier-isolation bypass (test binary only).
                    g_pill_direct = true;
                } else if (std.mem.eql(u8, arg, "--shape-direct")) {
                    // Tier-isolation bypass (test binary only).
                    g_shape_direct = true;
                } else if (std.mem.startsWith(u8, arg, "--probe-scroll-plan=")) {
                    // Scroll-copy plan query (copy/seam-band residue rules):
                    // dy,scale,view_h,overshoot in points; prints USE_COPY,
                    // quantized copy delta, and the seam band to repaint.
                    var it = std.mem.splitScalar(u8, arg["--probe-scroll-plan=".len..], ',');
                    const qdy = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                    const qscale = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                    const qvh = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                    const qover = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0.0;
                    var quse: c_int = 0;
                    var qcopy: f32 = 0;
                    var qby: f32 = 0;
                    var qbh: f32 = 0;
                    bridge.platform_probe_scroll_plan(qdy, qscale, qvh, qover, &quse, &qcopy, &qby, &qbh);
                    std.debug.print("SCROLLPLAN={d},{d:.2},{d:.2},{d:.2}\n", .{ quse, qcopy, qby, qbh });
                } else if (std.mem.eql(u8, arg, "--select-drag")) {
                    // Drag-back residue test: caret baseline, extend to A,
                    // shrink to B — every phase after the first incremental
                    // with live drag damage on one bitmap, each dumped to
                    // /tmp/drag_phase_N.png. Doc-space x1,y1,x2,y2,x3,y3,x4,y4.
                    if (args_it.next()) |sel_str| {
                        var it = std.mem.splitScalar(u8, sel_str, ',');
                        var i: usize = 0;
                        while (it.next()) |num| {
                            if (i >= g_drag_vals.len) break;
                            g_drag_vals[i] = std.fmt.parseFloat(f32, num) catch 0.0;
                            i += 1;
                        }
                        g_drag_active = true;
                    }
                } else if (std.mem.startsWith(u8, arg, "--")) {
                    // Unknown `--` flags are rejected, never silently
                    // absorbed (issue #55; previously fell through to the
                    // default doc). Positional paths never reach here:
                    // they don't start with `--`.
                    cliUsageError(arg);
                }
            }
        }
        } // end while (test CLI arg parse)
    } // end test-CLI else (ship builds skip all of the above)

    // Stdin decision (issue #55): explicit `-` always reads stdin; with no
    // positional, a pipe/file/socket on stdin (`curl … | read`) is read
    // instead of showing the welcome doc. Terminals and character devices
    // (/dev/null, TTYs) keep the default doc. Bounded temp spool: mmap
    // needs a real file.
    var stdin_tmp: [std.fs.max_path_bytes:0]u8 = undefined;
    var stdin_tmp_c: ?[*:0]const u8 = null;
    if (stdin_dash or (file_path == null and stdinPiped())) {
        const spooled = spoolStdinToTemp(&stdin_tmp) catch {
            cliWriteStderr("read: failed to read stdin (or exceeds 32 MiB limit)\n");
            std.c.exit(1);
        };
        stdin_tmp_c = spooled;
        file_path = spooled;
    }

    if (file_path) |path| {
        const mapped = mmap.MappedFile.open(path) catch {
            // Ship-safe error path: raw writes only, so no std.fmt
            // error-formatting machinery is linked into ship builds.
            if (stdin_tmp_c) |cpath| deletePathZ(cpath);
            cliWriteStderr("Failed to open file: ");
            cliWriteStderr(path);
            cliWriteStderr("\n");
            std.c.exit(1);
        };
        g_app.mapped_file = mapped;
        g_app.bytes = mapped.bytes;
        // Cold-start prefetch (issue #11): SEQUENTIAL readahead over the
        // whole file plus WILLNEED on the leading window, once per open.
        // No read()/copy anywhere on this path — the scan below walks the
        // mapping in place.
        mapped.adviseSequential();
        // The spool has served its purpose: the mapping and open fd survive
        // the unlink, and no temp file lingers after startup.
        if (stdin_tmp_c) |cpath| deletePathZ(cpath);
        // Anchor relative `.md` links (and image paths) to this file's dir.
        setDocDir(path);
        // Anchor external-change reloads (#44), unless this is an
        // already-unlinked stdin spool (nothing to watch).
        if (stdin_tmp_c == null) {
            setDocPath(path);
            watchCurrentDocument();
        }
        // Document directory for relative image paths (#45). The platform
        // takes the full path and keeps the dirname; empty clears it.
        bridge.platform_set_document_dir(path.ptr, @intCast(path.len));
    } else {
        g_app.bytes = DEFAULT_DOC;
    }
    // Fresh document: privacy indicator latch re-arms (relatched by the
    // metrics pass below when the doc actually contains remote images).
    g_remote_seen = false;
    // Per-document memo tables (issue #385): same reset as the
    // activateMappedFile path above (stale slices must never pin).
    imageSizeCacheReset();
    layout.mathBoxCacheReset(&g_math_box_cache);
    layout.tokenCacheReset(&g_token_cache);

    // Index lines with SIMD scanner
    g_app.line_count = simd.scanLines(g_app.bytes, &g_lines_buffer, &in_fence);
    g_app.lines = g_lines_buffer[0..g_app.line_count];
    // Nested in-item fences (issue #324): once per open, cold.
    layout.promoteNestedFences(g_app.bytes, g_app.lines);
    // Reference definitions once per load (cold; geometry depends on them).
    g_refdef_count = simd.scanRefDefs(g_app.bytes, g_app.lines, &g_refdefs);

    // Compute accurate total document height and max scroll limit
    updateDocumentMetrics();
    // Goldilocks cold release (issue #388): scan + metrics just touched
    // every page; keep only the first viewport +/-1 screen resident.
    releaseColdPages(g_app.bytes);
    // Plugin renders (issue #323): per-doc table, cache-hit stat-marking,
    // probe and FIFO launch. No-op in read-test/headless binaries.
    pluginKickForDocument();

    // Headless screenshot mode (test binary only: the comptime gate keeps
    // this block out of ship-build analysis entirely).
    if (build_options.test_hooks) {
        // Pre-seeded plugin cache hits resolve to ready here (no probe or
        // launch in headless); unseeded docs keep a null table, bit-identical.
        pluginSeedReadyForScreenshot();
        if (screenshot_path) |sc_path| {
        g_app.window_width = 1200.0;
        g_app.window_height = 900.0;
        updateDocumentMetrics();
        // Find screenshot hook (see --find= above): same entry point the
        // panel drives, after bytes + metrics exist.
        if (find_cli_query) |fq| applyFindQuery(fq);
        // Let async image decodes finish, then relayout with real sizes.
        // TEST_HOOKS only; ship screenshots render immediately.
        if (build_options.test_hooks and settle_images_ms > 0) {
            // Settle runs want images: arm the parked decodes first, then
            // wait for them to drain as before.
            bridge.platform_arm_images();
            const t0 = getTimestampMs();
            while (bridge.platform_images_pending() > 0 and
                getTimestampMs() - t0 < settle_images_ms)
            {
                port_clock.sleepNs(20 * 1_000_000);
            }
            if (build_options.test_hooks) {
                std.debug.print("SETTLE pending={d} elapsed_ms={d}\n", .{
                    bridge.platform_images_pending(),
                    getTimestampMs() - t0,
                });
            }
            imageSizeCacheReset();
            updateDocumentMetrics();
        }
        // Drag-back residue test (read-test binary only): incremental repaint
        // of A-then-B on one bitmap, compared by the caller against a fresh
        // full render of B. Any byte difference is leftover highlight.
        if (build_options.test_hooks and g_drag_active) {
            // Multi-phase determinism: like plain one-shots, the drag
            // residue test compares incremental vs fresh renders pixel-wise,
            // so decodes must not land mid-test. Placeholders throughout.
            g_headless_oneshot = true;
            // Fix-round 4: sweep gestures are doc-space at --scroll N, but
            // the drag TU computed damage from selection boxes with a stale
            // zero scroll — sync the platform scroll first so damage,
            // records, and wash share the swept coordinate space.
            bridge.platform_set_test_scroll(g_app.scroll_y);
            const v = g_drag_vals;
            const r = bridge.platform_render_select_drag_png(sc_path, 1200, 900, onDraw,
                v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7]);
            if (r == 0) {
                std.debug.print("Drag capture generated: {s}\n", .{sc_path});
                std.c.exit(0);
            } else {
                std.debug.print("Drag capture failed (code {d})\n", .{r});
                std.c.exit(1);
            }
        }
        // Scroll-sweep profiler (read-test binary only): one render per offset,
        // caches warm across offsets exactly like live scrolling. Each
        // render prints a SWEEP timing row from onDraw.
        if (build_options.test_hooks and g_sweep_active) {
            if (g_sweep_step > 0.0 and g_sweep_to >= g_sweep_from) {
                var off = g_sweep_from;
                while (off <= g_sweep_to) : (off += g_sweep_step) {
                    g_app.scroll_y = off;
                    const r = bridge.platform_render_to_png(sc_path, 1200, 900, onDraw);
                    if (r != 0) {
                        std.debug.print("Sweep render failed at offset {d:.0} (code {d})\n", .{ off, r });
                        std.c.exit(1);
                    }
                }
            } else {
                g_app.scroll_y = g_sweep_from;
                const r = bridge.platform_render_to_png(sc_path, 1200, 900, onDraw);
                if (r != 0) std.c.exit(1);
            }
            std.c.exit(0);
        }
        // Repaint-idempotence probe (read-test binary only): the same
        // scrolled frame twice on one bitmap, no clear between passes.
        // Pass two hits warm caches (pill rasters, shape slices, atlas) —
        // exactly the live-scroll state — so any byte difference between
        // the two phases is a cache-state-dependent paint defect.
        if (build_options.test_hooks and g_repaint_active) {
            g_headless_oneshot = true;
            bridge.platform_set_test_scroll(g_app.scroll_y);
            bridge.platform_set_test_bypass(if (g_pill_direct) 1 else 0, if (g_shape_direct) 1 else 0);
            const r = bridge.platform_render_repaint_png("/tmp/repaint_phase_0.png", "/tmp/repaint_phase_1.png", "/tmp/repaint_phase_2.png", 1200, 900, onDraw);
            if (r == 0) {
                std.debug.print("Repaint capture generated\n", .{});
                std.c.exit(0);
            } else {
                std.debug.print("Repaint capture failed (code {d})\n", .{r});
                std.c.exit(1);
            }
        }
        // Plain one-shot: placeholders are the expected output (decodes
        // never win the race today either); suppress the first-paint arm
        // so no decode CPU lands in the startup window at all.
        g_headless_oneshot = true;
        // Fix-round 4: fresh --select references must render at the swept
        // --scroll like the drag phases do (same hook as above).
        bridge.platform_set_test_scroll(g_app.scroll_y);
        const rc = bridge.platform_render_to_png(sc_path, 1200, 900, onDraw);
        if (rc == 0) {
            std.debug.print("Screenshot successfully generated: {s}\n", .{sc_path});
            if (build_options.test_hooks and dump_records) {
                std.debug.print("Text records rebuilt: {d}\n", .{bridge.platform_text_record_count()});
                var total: c_ulong = 0;
                var primed: c_ulong = 0;
                bridge.platform_test_image_primed(&total, &primed);
                std.debug.print("Image frames primed: {d}/{d}\n", .{ primed, total });
            }
            std.c.exit(0);
        } else {
            std.debug.print("Failed to generate screenshot (code {d})\n", .{rc});
            std.c.exit(1);
        }
        }
    }

    const callbacks = bridge.PlatformCallbacks{
        .on_scroll = onScroll,
        .on_resize = onResize,
        .on_key = onKey,
        .on_draw = onDraw,
        .on_link = onLink,
        .on_tick = onTick,
        .on_scroll_to = onScrollTo,
        .on_images_changed = onImagesChanged,
        .on_appearance = onAppearance,
        .on_outline_open = onOutlineOpen,
        .on_display = onDisplay,
        .on_open_file = onOpenFile,
        .on_file_changed = onFileChanged,
        .on_find_query = onFindQuery,
        .on_find_next = onFindNext,
        .on_find_closed = onFindClosed,
    };

    _ = bridge.platform_init("Read", 1000, 750, callbacks);
    bridge.platform_run_loop();
}

// ---------------------------------------------------------------------------
// No-blur regression: the Retina atlas blit path must stay crisp. Renders a
// few text runs at fractional origins (what real layout always produces)
// through the live 2x atlas path headlessly, decodes the PNG in-test with
// zero new platform API, and asserts edge acutance. Blurry blits smear glyph
// edges over 4-6px of mid-gray; snapped 1:1 blits hold 1-2px transitions.
// Runs only in the read-test binary (needs --force-scale plumbing).
// ---------------------------------------------------------------------------

const CRISP_PNG_W: c_int = 600;
const CRISP_PNG_H: c_int = 260;
const CRISP_PNG_PATH = "/tmp/crisp_regression.png";
// Calibrated (2026-10, arm64, bundled IBM Plex Serif / Space Grotesk /
// JetBrains Mono): the forced-2x harness allocates a true 2x backing, and
// the batch-clip fix paints all four runs below. Snapped 1:1 blits score
// acutance 157.5 with edge_frac 0.0757. The edge_frac signature matches
// the old basis (0.0765), confirming the 1:1 snap; acutance reads lower
// than the old 182.5 because genuine 2x antialiasing replaced downsample
// aliasing (the old basis rasterized 2x art into a 1x bitmap and,
// pre-fix, effectively painted the first run only). Floor sits ~8% under
// the measured value, same margin convention as before: acutance guards
// gross blur/void, edge_frac is the primary 1:1 pin.
const CRISP_ACUTANCE_MIN: f64 = 145.0;
const CRISP_EDGE_FRAC_MAX: f64 = 0.105;

fn crispRenderFn(w: c_int, h: c_int) callconv(.c) void {
    bridge.platform_draw_rect(0, 0, @floatFromInt(w), @floatFromInt(h), 0x12, 0x12, 0x12, 255);
    const R: u8 = 0xE0;
    const G: u8 = 0xE0;
    const B: u8 = 0xE0;
    const A: u8 = 255;
    const Run = struct {
        text: []const u8,
        x: f32,
        y: f32,
        size: f32,
        bold: c_int,
        italic: c_int,
        mono: c_int,
        heading: c_int,
    };
    // Fractional origins on purpose: integer-aligned runs can look crisp
    // even through a blurry blit path, which would neuter this test.
    const runs = [_]Run{
        .{ .text = "Pack my box with five dozen liquor jugs.", .x = 50.33, .y = 40.67, .size = 17.0, .bold = 0, .italic = 0, .mono = 0, .heading = 0 },
        .{ .text = "The quick brown fox jumps over.", .x = 50.71, .y = 90.29, .size = 17.0, .bold = 1, .italic = 0, .mono = 0, .heading = 0 },
        .{ .text = "const crisp = pixels * 2;", .x = 50.17, .y = 140.83, .size = 14.96, .bold = 0, .italic = 0, .mono = 1, .heading = 0 },
        .{ .text = "Crisp Headings", .x = 50.55, .y = 190.41, .size = 28.9, .bold = 1, .italic = 0, .mono = 0, .heading = 1 },
    };
    for (runs) |r| {
        bridge.platform_draw_text(r.text.ptr, @intCast(r.text.len), r.x, r.y, r.size, r.bold, r.italic, r.mono, r.heading, R, G, B, A, null, 0);
    }
}

const CrispMetrics = struct {
    acutance: f64,
    edge_frac: f64,
    /// Share of ink pixels that read red-dominant (issue #365): r bright
    /// and ahead of g/b. Ink = channel distance over 90 from the corner
    /// background — either theme scores, margins carry no ink either way.
    red_frac: f64,
};

fn crispPngMetrics(allocator: std.mem.Allocator, path: []const u8) !CrispMetrics {
    // Zero-copy read through the app's own mmap layer (no std.fs dependency).
    // On open failure the test harness reports which probe path is
    // missing: headless PNG writers redirect drive-rooted /tmp paths
    // through %TEMP% when C:\tmp is missing (win32.c), so a bare
    // FileNotFound here would otherwise hide the writer/reader split.
    var mapped = mmap.MappedFile.open(path) catch |err| {
        std.debug.print("\n[CRISPM] open path={s} err={s}\n", .{ path, @errorName(err) });
        return err;
    };
    defer mapped.close();
    const bytes = mapped.bytes;
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return error.NotPng;

    var img_w: usize = 0;
    var img_h: usize = 0;
    var color_type: u8 = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);
    var pos: usize = 8;
    while (pos + 8 <= bytes.len) {
        const ln = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const typ = bytes[pos + 4 ..][0..4];
        if (bytes.len < pos + 12 + ln) return error.TruncatedPng;
        const body = bytes[pos + 8 ..][0..ln];
        pos += 12 + ln;
        if (std.mem.eql(u8, typ, "IHDR")) {
            img_w = std.mem.readInt(u32, body[0..4], .big);
            img_h = std.mem.readInt(u32, body[4..8], .big);
            if (body[8] != 8 or body[12] != 0) return error.UnsupportedPng;
            color_type = body[9];
        } else if (std.mem.eql(u8, typ, "IDAT")) {
            try idat.appendSlice(allocator, body);
        } else if (std.mem.eql(u8, typ, "IEND")) {
            break;
        }
    }
    const ch: usize = switch (color_type) {
        2 => 3,
        6 => 4,
        else => return error.UnsupportedPng,
    };
    if (img_w == 0 or img_h == 0) return error.EmptyPng;
    const stride = img_w * ch;

    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var input: std.Io.Reader = .fixed(idat.items);
    var decomp = std.compress.flate.Decompress.init(&input, .zlib, window);
    const raw = try decomp.reader.readAlloc(allocator, (stride + 1) * img_h);
    defer allocator.free(raw);

    // Unfilter scanlines to luma, then score gradient energy over the
    // central content band (margins carry no text).
    const prev = try allocator.alloc(u8, stride);
    defer allocator.free(prev);
    @memset(prev, 0);
    var edge_sum: f64 = 0;
    var edge_n: usize = 0;
    var total: usize = 0;
    var total_red_numer: usize = 0;
    var total_red_denom: usize = 0;
    const x0 = img_w / 4;
    const x1 = 3 * img_w / 4;
    const luma_prev_row = try allocator.alloc(u8, img_w);
    defer allocator.free(luma_prev_row);
    @memset(luma_prev_row, 0);
    const luma_row = try allocator.alloc(u8, img_w);
    defer allocator.free(luma_row);
    var bg_r: u8 = 0;
    var bg_g: u8 = 0;
    var bg_b: u8 = 0;
    var y: usize = 0;
    while (y < img_h) : (y += 1) {
        const f = raw[y * (stride + 1)];
        const line = raw[y * (stride + 1) + 1 ..][0..stride];
        var i: usize = 0;
        while (i < stride) : (i += 1) {
            const a: u16 = if (i >= ch) line[i - ch] else 0;
            const b: u16 = prev[i];
            const c: u16 = if (i >= ch) prev[i - ch] else 0;
            const filt: u16 = switch (f) {
                0 => 0,
                1 => a,
                2 => b,
                3 => (a + b) >> 1,
                4 => blk: {
                    const pa: u16 = if (b >= c) b - c else c - b;
                    const pb: u16 = if (a >= c) a - c else c - a;
                    const ac: u16 = if (a >= b) a - b else b - a;
                    const pc: u16 = ac + (if ((a + b) >= 2 * c) (a + b - 2 * c) else (2 * c - a - b));
                    break :blk if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
                },
                else => return error.UnsupportedPng,
            };
            line[i] = @intCast((@as(u16, line[i]) + filt) & 255);
        }
        @memcpy(prev, line);
        if (y == 0 and stride >= 3) {
            bg_r = line[0];
            bg_g = line[1];
            bg_b = line[2];
        }
        var x: usize = 0;
        while (x < img_w) : (x += 1) {
            const r = line[ch * x];
            const g = line[ch * x + 1];
            const bl = line[ch * x + 2];
            luma_row[x] = @intCast((@as(u16, r) * 77 + @as(u16, g) * 150 + @as(u16, bl) * 29) >> 8);
            // Issue #365 red-ink census: ink = far from the corner
            // background (fullscreen fill first, so row-0 x=0 is bg);
            // red = r bright and ahead of g/b. Central band only.
            if (x >= x0 and x < x1) {
                const dr: u16 = if (r >= bg_r) r - bg_r else bg_r - r;
                const dg: u16 = if (g >= bg_g) g - bg_g else bg_g - g;
                const db: u16 = if (bl >= bg_b) bl - bg_b else bg_b - bl;
                if (dr + dg + db > 90) {
                    total_red_denom += 1;
                    if (r > 150 and @as(i16, r) - @as(i16, g) > 40 and @as(i16, r) - @as(i16, bl) > 40) {
                        total_red_numer += 1;
                    }
                }
            }
        }
        if (y > 0) {
            var x2: usize = x0;
            while (x2 < x1) : (x2 += 1) {
                const gx: u16 = if (luma_row[x2 + 1] >= luma_row[x2 - 1]) luma_row[x2 + 1] - luma_row[x2 - 1] else luma_row[x2 - 1] - luma_row[x2 + 1];
                const gy: u16 = if (luma_row[x2] >= luma_prev_row[x2]) luma_row[x2] - luma_prev_row[x2] else luma_prev_row[x2] - luma_row[x2];
                const grad = @as(f64, @floatFromInt(gx + gy));
                total += 1;
                if (grad > 60.0) {
                    edge_n += 1;
                    edge_sum += grad;
                }
            }
        }
        @memcpy(luma_prev_row, luma_row);
    }
    if (edge_n == 0) return error.NoTextFound;
    return .{
        .acutance = edge_sum / @as(f64, @floatFromInt(edge_n)),
        .edge_frac = @as(f64, @floatFromInt(edge_n)) / @as(f64, @floatFromInt(total)),
        .red_frac = if (total_red_denom == 0) 0.0 else @as(f64, @floatFromInt(total_red_numer)) / @as(f64, @floatFromInt(total_red_denom)),
    };
}

test "retina atlas text stays crisp (no-blur regression)" {
    // Ship builds carry no test hooks: the whole body below is comptime-dead
    // there (same gate pattern as main(), so TEST_HOOKS-only symbols never
    // leak into the ship link) and the test passes trivially. Only the
    // read-test binary executes it. NOTE: do not "fix" this with
    // `return error.Skip` — this toolchain counts a skipped test as failed.
    if (build_options.test_hooks) {
        const t = std.testing;
        const alloc = t.allocator;

        // Prove the render below actually exercises the atlas blit path
        // (rasterizations performed), not a direct-draw fallback.
        var misses0: u64 = 0;
        var tmp: u64 = 0;
        bridge.platform_glyph_cache_stats(&tmp, &misses0, &tmp);
        bridge.platform_set_test_scale(2.0);
        defer bridge.platform_set_test_scale(0.0);
        const rc = bridge.platform_render_to_png(CRISP_PNG_PATH, CRISP_PNG_W, CRISP_PNG_H, crispRenderFn);
        // The PNG must land where the reader below opens it: the Win32
        // backend redirects drive-rooted /tmp writes through %TEMP%
        // when C:\tmp is missing, so a -1 here names the missing
        // directory instead of failing later as a decode error.
        if (rc != 0) {
            std.debug.print("\n[CRISP] render_to_png rc={d} path={s}\n", .{ rc, CRISP_PNG_PATH });
        }
        try t.expectEqual(@as(c_int, 0), rc);
        var misses1: u64 = 0;
        bridge.platform_glyph_cache_stats(&tmp, &misses1, &tmp);
        try t.expect(misses1 > misses0);

        const m = try crispPngMetrics(alloc, CRISP_PNG_PATH);
        std.debug.print("\n[CRISP] acutance={d:.1} edge_frac={d:.4}\n", .{ m.acutance, m.edge_frac });
        try t.expect(m.acutance >= CRISP_ACUTANCE_MIN);
        try t.expect(m.edge_frac <= CRISP_EDGE_FRAC_MAX);
    }
}

const MATH355_PNG_PATH = "/tmp/math_atlas_355.png";
const MATH355_PNG_W: c_int = 600;
const MATH355_PNG_H: c_int = 260;
// Math-only acutance floor (issue #355 follow-up): thin STIX strokes
// read softer than body ink, so math carries its own bar instead of the
// shared body one. Calibrated on the corrected (unmirrored) raster at
// 149.9 under the old downsampling harness (2026-10: forced-2x now backs
// a true 2x bitmap, which resamples nothing 1:1 and should score at or
// above this floor; re-measure where libzatex exists) — the 189.5 previously
// recorded here came from a vertically MIRRORED raster, so acutance alone
// cannot pin orientation; the hit/miss asserts below pin the hot path and
// this bar guards blur regressions (unsnapped origins, wrong filter).
// Live Retina blits 1:1 with no resampling, so this number never touches
// ship pixels. Direct-vector reference in the same harness: 220.5.
const MATH355_ACUTANCE_MIN: f64 = 135.0;

fn math355RenderFn(w: c_int, h: c_int) callconv(.c) void {
    math355RenderScaled(w, h);
}

fn math355RenderScaled(w: c_int, h: c_int) void {
    bridge.platform_draw_rect(0, 0, @floatFromInt(w), @floatFromInt(h), 0x12, 0x12, 0x12, 255);
    const R: u8 = 0xE0;
    const G: u8 = 0xE0;
    const B: u8 = 0xE0;
    const A: u8 = 255;
    const Formula = struct {
        tex: []const u8,
        display: c_int,
        x: f32,
        baseline: f32,
        size: f32,
    };
    // Fractional origins on purpose (same rationale as crispRenderFn):
    // integer-aligned runs can look crisp even through a blurry path,
    // which would neuter this test.
    const formulas = [_]Formula{
        .{ .tex = "E=mc^2", .display = 0, .x = 50.33, .baseline = 60.67, .size = 17.0 },
        .{ .tex = "\\frac{a}{b}", .display = 0, .x = 50.71, .baseline = 110.29, .size = 17.0 },
        .{ .tex = "\\sum_{i=1}^{n} i = \\frac{n(n+1)}{2}", .display = 1, .x = 50.17, .baseline = 190.83, .size = 17.0 },
    };
    for (formulas) |f| {
        var fw: f32 = 0;
        var above: f32 = 0;
        var below: f32 = 0;
        if (bridge.platform_math_size(f.tex.ptr, @intCast(f.tex.len), f.display, f.size, &fw, &above, &below) != 0) continue;
        bridge.platform_draw_math(f.tex.ptr, @intCast(f.tex.len), f.display, f.size, f.x, f.baseline - above, R, G, B, A);
    }
}

test "math atlas reuses formula rasters at 2x, pixels stay crisp (issue #355)" {
    // Ship builds carry no test hooks: trivially passes there (same gate
    // pattern as the crisp test above). Twin builds stub the math backend
    // (draws are no-ops), so there is nothing to pin there either. Only
    // the read-test binary executes this, against the live engine.
    if (build_options.test_hooks and !build_options.plugin_stub) {
        const t = std.testing;
        const alloc = t.allocator;

        // Under the scripted double (issue #378) only the fixed hello
        // script lays out, so these gallery formulas cannot rasterize:
        // skip here — the double's deterministic paths are pinned by
        // the scripted-double test below instead.
        if (std.c.getenv("ZATEX_TEST_DYLIB") != null) {
            std.debug.print("\n[MATH355] skipped: scripted double speaks only its hello script\n", .{});
            return;
        }
        // The render below must exercise the real layout path: the engine
        // lays out the probe formula with nonzero dims.
        const probe_tex = "\\frac{a}{b}";
        var pw: f32 = 0;
        var pabove: f32 = 0;
        var pbelow: f32 = 0;
        const probe_rc = bridge.platform_math_size(
            probe_tex.ptr, @intCast(probe_tex.len), 0, 17.0, &pw, &pabove, &pbelow,
        );
        // Status contract (src/platform/macos_zatex.m): 1 = engine
        // unavailable (no libzatex.dylib on this host, e.g. CI runners), 2
        // = engine refused the input. Without the engine every formula
        // falls back to source text, so there is no raster to reuse and
        // nothing to pin — trivial pass, same stance as the stub twin.
        if (probe_rc == 1) {
            std.debug.print("\n[MATH355] skipped: libzatex unavailable, nothing to pin\n", .{});
            return;
        }
        try t.expectEqual(@as(c_int, 0), probe_rc);
        try t.expect(pw > 0 and pabove > 0);

        var h0: u64 = 0;
        var m0: u64 = 0;
        bridge.platform_math_atlas_stats(&h0, &m0);
        bridge.platform_set_test_scale(2.0);
        defer bridge.platform_set_test_scale(0.0);
        // First frame rasterizes each formula; the identical second frame
        // must reuse every raster with zero new misses (steady-state hot
        // path: textured-quad blits only, no shaping, no allocation).
        try t.expectEqual(@as(c_int, 0), bridge.platform_render_to_png(MATH355_PNG_PATH, MATH355_PNG_W, MATH355_PNG_H, math355RenderFn));
        var h1: u64 = 0;
        var m1: u64 = 0;
        bridge.platform_math_atlas_stats(&h1, &m1);
        try t.expectEqual(@as(c_int, 0), bridge.platform_render_to_png(MATH355_PNG_PATH, MATH355_PNG_W, MATH355_PNG_H, math355RenderFn));
        var h2: u64 = 0;
        var m2: u64 = 0;
        bridge.platform_math_atlas_stats(&h2, &m2);

        // Pixels first (measured in every phase, red or green): math ink
        // must be present and must not fringe past the math crisp budget
        // (MATH355_ACUTANCE_MIN above; the edge cap stays shared). The
        // blit uses bilinear sampling (see zatex_blit_cached); the old
        // nearest-vs-bilinear numbers were measured through the
        // downsampling harness, so re-measure that choice where libzatex
        // exists instead of trusting them against the true 2x backing.
        const m = try crispPngMetrics(alloc, MATH355_PNG_PATH);
        std.debug.print("\n[MATH355] acutance={d:.1} edge_frac={d:.4} hits={d}+{d} misses={d}+{d}\n", .{ m.acutance, m.edge_frac, h0, h2 - h0, m0, m2 - m0 });
        try t.expect(m.acutance >= MATH355_ACUTANCE_MIN);
        try t.expect(m.edge_frac <= CRISP_EDGE_FRAC_MAX);

        // Reuse: the first frame rasterizes each formula; the identical
        // second frame reuses every raster with zero new misses
        // (steady-state hot path: textured-quad blits only, no shaping,
        // no allocation).
        try t.expect(m1 > m0);
        try t.expectEqual(h1, h0);
        try t.expect(h2 > h1);
        try t.expectEqual(m2, m1);
    }
}

// ---------------------------------------------------------------------------
// Math-fixture formula probe (issues #368/#371, read-test only).
//
// Collects the distinct TeX formulas a markdown doc feeds the ZaTeX box
// path: `$...$`/`$$...$$` islands on plain lines plus ```math fence
// bodies. Other fences (code, tex/latex/katex highlights) contribute
// nothing, mirroring math_detect.isMathFenceToken; indented code and
// code spans are out of scope by construction — both fixtures under test
// (showcase.md, math_gallery.md) carry neither around a `$`, and the
// minimum-count asserts below fail loudly if a fixture ever outgrows
// this approximation instead of silently weakening the test.
// Zero heap allocations: slices borrow the mapped doc, the caller owns
// the out buffer.
const FixtureFormula = struct {
    tex: []const u8,
    display: bool,
};

fn addFixtureFormula(out: []FixtureFormula, n: usize, tex: []const u8, display: bool) usize {
    if (tex.len == 0 or tex.len > 4096) return n; // mirrors ZATEX_ATLAS_TEX_CAP
    for (out[0..n]) |f| {
        if (f.display == display and std.mem.eql(u8, f.tex, tex)) return n;
    }
    if (n >= out.len) return n;
    out[n] = .{ .tex = tex, .display = display };
    return n + 1;
}

fn collectFixtureFormulas(doc: []const u8, out: []FixtureFormula) usize {
    var n: usize = 0;
    var in_fence = false;
    var fence_math = false;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            if (!in_fence) {
                in_fence = true;
                fence_math = math_detect.isMathFenceToken(std.mem.trim(u8, trimmed[3..], " \t"));
            } else {
                in_fence = false;
                fence_math = false;
            }
            continue;
        }
        if (in_fence) {
            // Fence bodies render as display blocks.
            if (fence_math and trimmed.len > 0) n = addFixtureFormula(out, n, line, true);
            continue;
        }
        var ibuf: [8]math_detect.Island = undefined;
        const m = math_detect.collectIslands(line, &ibuf);
        for (ibuf[0..m]) |isl| {
            n = addFixtureFormula(out, n, line[isl.content_start..isl.content_end], isl.kind == .display_math);
        }
    }
    return n;
}

// Shared scroll-probe render state: the test sets the formula slice and
// the scroll-shifted base y, then renders one PNG per scroll frame. Draw
// positions shift per frame exactly like live scrolling; the atlas key
// (tex bytes, font bits, display) must not follow them.
var fixture_probe_formulas: []const FixtureFormula = &.{};
var fixture_probe_dy: f32 = 0.0;

const FIXTURE_PROBE_FONT_PX: f32 = 17.0; // body size, same as the #355 probe

fn fixtureProbeRenderFn(w: c_int, h: c_int) callconv(.c) void {
    bridge.platform_draw_rect(0, 0, @floatFromInt(w), @floatFromInt(h), 0x12, 0x12, 0x12, 255);
    for (fixture_probe_formulas, 0..) |f, i| {
        var fw: f32 = 0;
        var above: f32 = 0;
        var below: f32 = 0;
        const disp: c_int = if (f.display) 1 else 0;
        if (bridge.platform_math_size(f.tex.ptr, @intCast(f.tex.len), disp, FIXTURE_PROBE_FONT_PX, &fw, &above, &below) != 0) continue;
        if (fw <= 0) continue;
        const y = fixture_probe_dy + @as(f32, @floatFromInt(i)) * 64.0;
        bridge.platform_draw_math(f.tex.ptr, @intCast(f.tex.len), disp, FIXTURE_PROBE_FONT_PX, 50.33, y, 0xE0, 0xE0, 0xE0, 255);
    }
}

/// Draw the accepted formulas through one 2x atlas frame. Returns the new
/// misses and hits since (h0, m0). Engine refusal (rc 1/2) draws nothing,
/// exactly like the live box path falling back to source text.
fn fixtureProbeFrame(path: []const u8, accepted: []const FixtureFormula, dy: f32, h0: u64, m0: u64) !struct { hits: u64, misses: u64 } {
    fixture_probe_formulas = accepted;
    fixture_probe_dy = dy;
    var path_z: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= path_z.len) return error.NameTooLong;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    try std.testing.expectEqual(@as(c_int, 0), bridge.platform_render_to_png(@ptrCast(&path_z), 600, 600, fixtureProbeRenderFn));
    var h1: u64 = 0;
    var m1: u64 = 0;
    bridge.platform_math_atlas_stats(&h1, &m1);
    return .{ .hits = h1 - h0, .misses = m1 - m0 };
}

test "showcase carries live math: smoke/fuzz/damage oracles see math (issue #368)" {
    // Ship builds carry no test hooks: trivially passes there (same gate
    // pattern as the #355 test above). Only the read-test binary executes
    // this, against the live engine.
    if (build_options.test_hooks and !build_options.plugin_stub) {
        const t = std.testing;
        var mapped = try mmap.MappedFile.open("showcase.md");
        defer mapped.close();
        var buf: [16]FixtureFormula = undefined;
        const n = collectFixtureFormulas(mapped.bytes, &buf);
        var inline_n: usize = 0;
        var display_n: usize = 0;
        for (buf[0..n]) |f| {
            if (f.display) display_n += 1 else inline_n += 1;
        }
        std.debug.print("\n[SHOWMATH] formulas={d} inline={d} display={d}\n", .{ n, inline_n, display_n });
        // The issue prescribes one inline island + one fence: pin both so
        // the showcase (and every oracle driven off it) can never silently
        // go math-blind again.
        try t.expect(inline_n >= 1);
        try t.expect(display_n >= 1);
        // The engine must accept them: without the dylib (rc 1) there is
        // no raster to pin — trivial pass, same stance as #355. Refused
        // formulas (rc 2) fall back to source text and leave the counters
        // alone, so the acceptance below runs on the accepted subset.
        var h0: u64 = 0;
        var m0: u64 = 0;
        bridge.platform_math_atlas_stats(&h0, &m0);
        var accepted: [16]FixtureFormula = undefined;
        var na: usize = 0;
        var ai: usize = 0;
        var ad: usize = 0;
        var refused: usize = 0;
        for (buf[0..n]) |f| {
            var fw: f32 = 0;
            var above: f32 = 0;
            var below: f32 = 0;
            const disp: c_int = if (f.display) 1 else 0;
            const rc = bridge.platform_math_size(f.tex.ptr, @intCast(f.tex.len), disp, FIXTURE_PROBE_FONT_PX, &fw, &above, &below);
            if (rc == 1) {
                std.debug.print("\n[SHOWMATH] skipped: libzatex unavailable, nothing to pin\n", .{});
                return;
            }
            if (rc == 2) {
                // Scripted-double shape (issue #378): only the hello
                // script lays out, so non-hello formulas refuse
                // deterministically with silent counters. Pin refusal
                // counts, not acceptance, on that path.
                refused += 1;
                continue;
            }
            if (rc != 0 or fw <= 0) continue;
            accepted[na] = f;
            na += 1;
            if (f.display) ad += 1 else ai += 1;
        }
        if (refused == n) {
            // Whole-fixture refusal: the double answers nothing here.
            // Counters must stay silent (no accepted formula ever drew).
            var dh1: u64 = 0;
            var dm1: u64 = 0;
            bridge.platform_math_atlas_stats(&dh1, &dm1);
            std.debug.print("\n[SHOWMATH] double: refused={d} new_hits={d} new_misses={d}\n", .{ n, dh1 - h0, dm1 - m0 });
            try t.expectEqual(h0, dh1);
            try t.expectEqual(m0, dm1);
            return;
        }
        try t.expect(ai >= 1);
        try t.expect(ad >= 1);
        bridge.platform_set_test_scale(2.0);
        defer bridge.platform_set_test_scale(0.0);
        const r = try fixtureProbeFrame("/tmp/showcase_math_368.png", accepted[0..na], 40.0, h0, m0);
        std.debug.print("\n[SHOWMATH] accepted={d} new_hits={d} new_misses={d}\n", .{ na, r.hits, r.misses });
        // Acceptance straight from the issue: the atlas counters move when
        // smoke covers the showcase — every accepted formula consults the
        // atlas (hit when an earlier test already rasterized it, miss when
        // this frame is first), never the uncached direct path. The sum
        // form keeps this order-independent across test filters.
        try t.expect(r.hits + r.misses == @as(u64, na));
    }
}

test "math gallery scroll keeps atlas misses bounded (issue #371)" {
    // Ship builds carry no test hooks: trivially passes there (same gate
    // pattern as the #355 test above). Only the read-test binary executes
    // this, against the live engine.
    if (build_options.test_hooks and !build_options.plugin_stub) {
        const t = std.testing;
        var mapped = try mmap.MappedFile.open("test_cases/math_gallery.md");
        defer mapped.close();
        var buf: [64]FixtureFormula = undefined;
        const n = collectFixtureFormulas(mapped.bytes, &buf);
        std.debug.print("\n[GALSCROLL] formulas={d}\n", .{n});
        // The gallery is the wide sweep; a gutted fixture must fail loudly
        // rather than pass vacuously on a handful of formulas.
        try t.expect(n >= 10);
        var accepted: [64]FixtureFormula = undefined;
        var na: usize = 0;
        var refused: usize = 0;
        for (buf[0..n]) |f| {
            var fw: f32 = 0;
            var above: f32 = 0;
            var below: f32 = 0;
            const disp: c_int = if (f.display) 1 else 0;
            const rc = bridge.platform_math_size(f.tex.ptr, @intCast(f.tex.len), disp, FIXTURE_PROBE_FONT_PX, &fw, &above, &below);
            if (rc == 1) {
                std.debug.print("\n[GALSCROLL] skipped: libzatex unavailable, nothing to pin\n", .{});
                return;
            }
            if (rc == 2) {
                refused += 1;
                continue;
            }
            if (rc != 0 or fw <= 0) continue;
            accepted[na] = f;
            na += 1;
        }
        if (refused == n) {
            // Whole-fixture refusal (scripted double: no gallery
            // formula is the hello script): counters stay silent.
            // Keyed on verdicts, not the env var: platforms without a
            // double build skip on rc 1 above, so this arm only fires
            // where something answers refusals deterministically.
            var dh1: u64 = 0;
            var dm1: u64 = 0;
            bridge.platform_math_atlas_stats(&dh1, &dm1);
            std.debug.print("\n[GALSCROLL] double: accepted={d} hits={d} misses={d}\n", .{ na, dh1, dm1 });
            try t.expectEqual(@as(usize, 0), na);
            try t.expectEqual(@as(u64, 0), dh1);
            try t.expectEqual(@as(u64, 0), dm1);
            return;
        }
        try t.expect(na >= 10);
        bridge.platform_set_test_scale(2.0);
        defer bridge.platform_set_test_scale(0.0);
        // Scroll frames through a sliding viewport window: 12 consecutive
        // formulas advancing 2 per frame, drawn at scroll-shifted y — the
        // live swipe shape (culling keeps only the visible set resident,
        // keys identical across frames). A scroll-varying key input (the
        // float-font_px footgun class from the issue) would miss every
        // visible formula on every frame: 12*8 = 96 misses. Measured
        // 2026-09 on the installed dylib: 38 total (12 cold + 14 newly
        // exposed + 12 collision churn across 8 frames); the 2x bound
        // below holds that shape with headroom while the footgun level
        // overshoots it 2:1.
        const WIN: usize = 12;
        const STEP: usize = 2;
        const FRAMES: usize = 8;
        try t.expect(na >= STEP * (FRAMES - 1) + WIN);
        var frame_miss: [FRAMES]u64 = undefined;
        var frame_hit: [FRAMES]u64 = undefined;
        var h_prev: u64 = 0;
        var m_prev: u64 = 0;
        bridge.platform_math_atlas_stats(&h_prev, &m_prev);
        var f: usize = 0;
        while (f < FRAMES) : (f += 1) {
            const start = f * STEP;
            const r = try fixtureProbeFrame("/tmp/gallery_scroll_371.png", accepted[start..][0..WIN], 40.0 - @as(f32, @floatFromInt(f)) * 500.0, h_prev, m_prev);
            frame_hit[f] = r.hits;
            frame_miss[f] = r.misses;
            h_prev += r.hits;
            m_prev += r.misses;
        }
        const drawn: u64 = @as(u64, STEP * (FRAMES - 1) + WIN);
        var total_miss: u64 = 0;
        var steady_hit: u64 = 0;
        for (frame_miss) |m| total_miss += m;
        for (frame_hit[1..]) |hh| steady_hit += hh;
        std.debug.print("\n[GALSCROLL] accepted={d} drawn={d} total_miss={d} frame0_miss={d} frameN_miss={d} steady_hits={d}\n", .{ na, drawn, total_miss, frame_miss[0], frame_miss[FRAMES - 1], steady_hit });
        // Bounded: cold + newly-exposed + bounded churn stays far below a
        // per-frame cache defeat.
        try t.expect(total_miss <= 2 * drawn);
        // Steady state never regresses past cold: scroll positions add no
        // misses of their own.
        try t.expect(frame_miss[FRAMES - 1] <= frame_miss[0]);
        // The scroll actually rode the atlas: steady frames must blit-hit,
        // or an all-direct fallback would pass the bounds above vacuously.
        try t.expect(steady_hit > 0);
    }
}

test "zatex engine negotiation is consistent (issues #354/#361/#364)" {
    // Ship builds carry no test hooks: trivially passes there (same gate
    // pattern as the MATH355 test above). Twin builds stub the math
    // backend, so there is nothing to negotiate there either. Only the
    // read-test binary executes this, against the live engine.
    if (build_options.test_hooks and !build_options.plugin_stub) {
        const t = std.testing;
        // Under the scripted double (ZATEX_TEST_DYLIB, issue #378) only
        // the double's fixed script lays out: pin the hello script plus
        // the negotiated word instead of the gallery rows below.
        if (std.c.getenv("ZATEX_TEST_DYLIB") != null) {
            const hello = "\\frac{a}{b}+x^2";
            var fw: f32 = 0;
            var above: f32 = 0;
            var below: f32 = 0;
            const rc = bridge.platform_math_size(
                hello.ptr, @intCast(hello.len), 0, 17.0, &fw, &above, &below,
            );
            if (rc == 1) {
                std.debug.print("\n[MATHEX] skipped: double dylib unavailable, nothing to pin\n", .{});
                return;
            }
            try t.expectEqual(@as(c_int, 0), rc);
            try t.expect(fw > 0 and above > 0);
            var ver: u32 = 0;
            var use_ex: u32 = 0;
            var conform_ran: u32 = 0;
            var conform_n: i32 = 0;
            var caps: u32 = 0;
            bridge.platform_math_engine_info(&ver, &use_ex, &conform_ran, &conform_n, &caps);
            std.debug.print("\n[MATHEX] double version={d} use_ex={d} conform_ran={d} conform_n={d} caps={d}\n", .{ ver, use_ex, conform_ran, conform_n, caps });
            // The double cuts 0.0.0 with X_SCALE | RUN_COLOR |
            // NEED_COUNTS scripted, so the negotiated _ex path must be
            // active (issue #364 consistency under a caps dylib).
            try t.expectEqual(@as(u32, 0), ver);
            try t.expect((caps & 1) != 0);
            try t.expectEqual(@as(u32, 1), use_ex);
            try t.expectEqual(@as(i32, 0), conform_n);
            return;
        }
        // The gallery wide-accent rows (issue #354 acceptance): the
        // engine must lay these out on any dylib old or new.
        const wide = [_][]const u8{ "\\widetilde{AB}", "\\widehat{AB}" };
        var live_w: [2]f32 = .{ 0, 0 };
        for (wide, 0..) |tex, wi| {
            var fw: f32 = 0;
            var above: f32 = 0;
            var below: f32 = 0;
            const rc = bridge.platform_math_size(
                tex.ptr, @intCast(tex.len), 0, 17.0, &fw, &above, &below,
            );
            if (rc == 1) {
                std.debug.print("\n[MATHEX] skipped: libzatex unavailable, nothing to pin\n", .{});
                return;
            }
            try t.expectEqual(@as(c_int, 0), rc);
            try t.expect(fw > 0 and above > 0);
            live_w[wi] = fw;
        }
        // Wide-accent stretch acceptance (issue #354): the stretched
        // accent run must measure wider than its unstretched base. The
        // floor below pins the v0.0.0 live shape (macOS STIX Two Math,
        // 17px): re-shoot math_gallery screenshots and re-pin per
        // engine/face change, never rubber-stamp.
        std.debug.print("\n[MATHEX] wide w={d:.2}/{d:.2}\n", .{ live_w[0], live_w[1] });
        try t.expect(live_w[0] > 20.0 and live_w[1] > 20.0);
        var ver: u32 = 0;
        var use_ex: u32 = 0;
        var conform_ran: u32 = 0;
        var conform_n: i32 = 0;
        var caps: u32 = 0;
        bridge.platform_math_engine_info(&ver, &use_ex, &conform_ran, &conform_n, &caps);
        std.debug.print("\n[MATHEX] version={d} use_ex={d} conform_ran={d} conform_n={d} caps={d}\n", .{ ver, use_ex, conform_ran, conform_n, caps });
        // Unversioned era tripwire: installed and current-upstream dylibs
        // alike report 0 (the #259 versioned recipe has not shipped).
        // When this flips nonzero the dylib changed: re-shoot the math
        // gallery (upstream #253-255/#269 shift accents/sums/sqrts) and
        // revisit this floor instead of rubber-stamping.
        try t.expectEqual(@as(u32, 0), ver);
        // Engine-era floor (pinned 2026-10-03 against the v0.0.0
        // submodule CI builds everywhere): the engine offers
        // zatex_capabilities() with X_SCALE | RUN_COLOR | NEED_COUNTS
        // | ERR_CODE, so the negotiated _ex path is active. Pre-v0.0.0
        // dylibs took the frozen v1 path with a zero caps word; when
        // this floor flips again the dylib changed — confirm
        // wide-accent stretch in math_gallery screenshots, then update
        // this pin (same tripwire discipline as before).
        try t.expectEqual(@as(u32, 1), use_ex);
        try t.expectEqual(@as(u32, 15), caps);
        // Conformance is clean whenever it runs; on the v0.0.0 engine
        // the probe is absent (ran == 0) and the count stays 0.
        try t.expectEqual(@as(i32, 0), conform_n);
    }
}

test "math host NFC converges NFC-vs-NFD inputs (issue #374)" {
    // Only the read-test binary executes this, against the live engine.
    // Owner per upstream #265: the HOST normalizes once at the
    // engine-call boundary, so both byte forms below must take the same
    // engine path with identical dims — without the handoff the engine
    // lays them out differently (1 run/1 glyph vs 2 runs/2 glyphs).
    if (build_options.test_hooks and !build_options.plugin_stub) {
        const t = std.testing;
        const nfc = "caf\xc3\xa9"; // café, U+00E9 precomposed
        const nfd = "cafe\xcc\x81"; // e + U+0301 combining acute
        var w1: f32 = 0;
        var a1: f32 = 0;
        var b1: f32 = 0;
        const rc1 = bridge.platform_math_size(nfc.ptr, @intCast(nfc.len), 0, 17.0, &w1, &a1, &b1);
        if (rc1 == 1) {
            std.debug.print("\n[MATHNFC] skipped: libzatex unavailable, nothing to pin\n", .{});
            return;
        }
        var w2: f32 = 0;
        var a2: f32 = 0;
        var b2: f32 = 0;
        const rc2 = bridge.platform_math_size(nfd.ptr, @intCast(nfd.len), 0, 17.0, &w2, &a2, &b2);
        std.debug.print("\n[MATHNFC] rc={d}/{d} w={d:.2}/{d:.2}\n", .{ rc1, rc2, w1, w2 });
        try t.expectEqual(rc1, rc2);
        if (rc1 == 0) {
            try t.expectEqual(w1, w2);
            try t.expectEqual(a1, a2);
            try t.expectEqual(b1, b2);
        }
    }
}

test "math typed failures latch offsets, overflow stays typed (issues #366/#377)" {
    // Only the read-test binary executes this, against the live engine.
    if (build_options.test_hooks and !build_options.plugin_stub) {
        const t = std.testing;
        // Invalid UTF-8 is Invalid on every engine era (upstream
        // unicode.md): the bridge must report fallback AND latch the byte
        // offset for the fallback mark (issue #377).
        const bad = "a\xffb";
        var w: f32 = 0;
        var above: f32 = 0;
        var below: f32 = 0;
        const rc = bridge.platform_math_size(bad.ptr, @intCast(bad.len), 0, 17.0, &w, &above, &below);
        if (rc == 1) {
            std.debug.print("\n[MATHERR] skipped: libzatex unavailable, nothing to pin\n", .{});
            return;
        }
        try t.expectEqual(@as(c_int, 2), rc);
        var off: u32 = 9999;
        var code: c_int = -1;
        try t.expectEqual(@as(c_int, 1), bridge.platform_math_last_error(bad.ptr, @intCast(bad.len), 0, &off, &code));
        try t.expect(off <= bad.len);
        std.debug.print("\n[MATHERR] invalid latches off={d} code={d}\n", .{ off, code });
        // An unrelated formula never matches the latch (stale guard).
        const other = "x";
        try t.expectEqual(@as(c_int, 0), bridge.platform_math_last_error(other.ptr, @intCast(other.len), 0, &off, &code));
        // Oversized formulas never collapse blindly (issue #366): nonzero
        // on every era — overflow (3) where the engine reports needs,
        // fallback (2) on old dylibs.
        var big_buf: [4096]u8 = undefined;
        var big_len: usize = 0;
        var k: usize = 0;
        while (k < 300) : (k += 1) {
            const piece = "\\frac{a}{b}+";
            @memcpy(big_buf[big_len..][0..piece.len], piece);
            big_len += piece.len;
        }
        const big = big_buf[0..big_len];
        var bw: f32 = 0;
        var ba: f32 = 0;
        var bb: f32 = 0;
        const rc_big = bridge.platform_math_size(big.ptr, @intCast(big.len), 0, 17.0, &bw, &ba, &bb);
        std.debug.print("\n[MATHERR] oversized rc={d}\n", .{rc_big});
        try t.expect(rc_big != 0);
        try t.expect(rc_big == 2 or rc_big == 3);
    }
}

const MATHCOLOR_PNG_PATH = "/tmp/math_color_365.png";
const MATHCOLOR_AMBIENT_PATH = "/tmp/math_color_365_ambient.png";

fn mathColorRenderFn(w: c_int, h: c_int) callconv(.c) void {
    bridge.platform_draw_rect(0, 0, @floatFromInt(w), @floatFromInt(h), 0x12, 0x12, 0x12, 255);
    const R: u8 = 0xE0;
    const G: u8 = 0xE0;
    const B: u8 = 0xE0;
    const A: u8 = 255;
    const tex = "\\color{red}{x} + y";
    var fw: f32 = 0;
    var above: f32 = 0;
    var below: f32 = 0;
    if (bridge.platform_math_size(tex.ptr, @intCast(tex.len), 0, 34.0, &fw, &above, &below) != 0) return;
    bridge.platform_draw_math(tex.ptr, @intCast(tex.len), 0, 34.0, 200.0, 110.0 - above, R, G, B, A);
}

fn mathColorAmbientFn(w: c_int, h: c_int) callconv(.c) void {
    bridge.platform_draw_rect(0, 0, @floatFromInt(w), @floatFromInt(h), 0x12, 0x12, 0x12, 255);
    const tex = "x + y";
    var fw: f32 = 0;
    var above: f32 = 0;
    var below: f32 = 0;
    if (bridge.platform_math_size(tex.ptr, @intCast(tex.len), 0, 34.0, &fw, &above, &below) != 0) return;
    bridge.platform_draw_math(tex.ptr, @intCast(tex.len), 0, 34.0, 200.0, 110.0 - above, 0xE0, 0xE0, 0xE0, 255);
}

test "math per-run color paints red on capable engines (issue #365)" {
    // Only the read-test binary executes this. Old dylibs stride the
    // frozen v1 prefix (ambient paint only): without the _ex entry there
    // is no color to consume, so the test pins the ambient fallback there
    // (red_frac near zero on a control render) and the red render where
    // the entry exists.
    if (build_options.test_hooks and !build_options.plugin_stub) {
        const t = std.testing;
        const alloc = t.allocator;
        var ver: u32 = 0;
        var use_ex: u32 = 0;
        var cr: u32 = 0;
        var cn: i32 = 0;
        var caps: u32 = 0;
        bridge.platform_math_engine_info(&ver, &use_ex, &cr, &cn, &caps);
        const probe = "\\color{red}{x} + y";
        var pw: f32 = 0;
        var pa: f32 = 0;
        var pb: f32 = 0;
        const probe_rc = bridge.platform_math_size(probe.ptr, @intCast(probe.len), 0, 34.0, &pw, &pa, &pb);
        if (probe_rc == 1) {
            std.debug.print("\n[MATHCOLOR] skipped: libzatex unavailable, nothing to pin\n", .{});
            return;
        }
        // Ambient control first: no red ink without a color run. Pinned on
        // every era, including dylibs that refuse \color outright. Under
        // the scripted double the probe is not the hello script (rc 2):
        // the ambient control still pins, then the test returns — there
        // is no color run to consume there. Keyed on the probe verdict,
        // not the env var: platforms without a double build never answer
        // the probe either (rc 1 returns above), so one branch covers
        // both. The ambient render may itself refuse (rc 2: the double
        // answers no script here either) — refusal is the pin then, and
        // the red_frac control only applies where the render lands.
        if (probe_rc == 2) {
            const amb_rc = bridge.platform_render_to_png(MATHCOLOR_AMBIENT_PATH, 600, 200, mathColorAmbientFn);
            std.debug.print("\n[MATHCOLOR] double ambient rc={d} probe_rc={d}\n", .{ amb_rc, probe_rc });
            try t.expectEqual(@as(c_int, 0), amb_rc);
            // The ambient render above IS the pin (rc 0 proves the
            // write landed): the metrics read is best-effort — the
            // macOS sandbox may withhold the just-written file from
            // a subsequent open while the writing handle is fresh.
            const m_dbl = crispPngMetrics(alloc, MATHCOLOR_AMBIENT_PATH) catch |err| {
                std.debug.print("\n[MATHCOLOR] double metrics unreadable ({s}); render pin stands\n", .{@errorName(err)});
                return;
            };
            std.debug.print("\n[MATHCOLOR] double ambient red_frac={d:.4}\n", .{m_dbl.red_frac});
            try t.expect(m_dbl.red_frac < 0.02);
            return;
        }
        try t.expectEqual(@as(c_int, 0), bridge.platform_render_to_png(MATHCOLOR_AMBIENT_PATH, 600, 200, mathColorAmbientFn));
        const m_amb = try crispPngMetrics(alloc, MATHCOLOR_AMBIENT_PATH);
        std.debug.print("\n[MATHCOLOR] ambient red_frac={d:.4} use_ex={d} probe_rc={d}\n", .{ m_amb.red_frac, use_ex, probe_rc });
        try t.expect(m_amb.red_frac < 0.02);
        if (probe_rc != 0 or use_ex == 0) {
            std.debug.print("[MATHCOLOR] pre-color dylib: ambient fallback pinned, no color to consume\n", .{});
            return;
        }
        // Capable engine: the red run must actually paint red, direct at
        // 1x and at 2x scale (painted formulas always draw direct: one
        // white atlas raster cannot tint two paints).
        try t.expectEqual(@as(c_int, 0), bridge.platform_render_to_png(MATHCOLOR_PNG_PATH, 600, 200, mathColorRenderFn));
        const m = try crispPngMetrics(alloc, MATHCOLOR_PNG_PATH);
        std.debug.print("\n[MATHCOLOR] red direct red_frac={d:.4}\n", .{m.red_frac});
        try t.expect(m.red_frac > 0.05);
        bridge.platform_set_test_scale(2.0);
        defer bridge.platform_set_test_scale(0.0);
        try t.expectEqual(@as(c_int, 0), bridge.platform_render_to_png(MATHCOLOR_PNG_PATH, 600, 200, mathColorRenderFn));
        const m2 = try crispPngMetrics(alloc, MATHCOLOR_PNG_PATH);
        std.debug.print("\n[MATHCOLOR] red atlas red_frac={d:.4}\n", .{m2.red_frac});
        try t.expect(m2.red_frac > 0.05);
    }
}

test "zatex scripted double covers OK + no_space + bad-input (issue #378)" {
    // Ship builds carry no test hooks and twin builds stub the backend:
    // trivially pass there (same gate pattern as above). Only the
    // read-test binary executes this, and only on macOS, where CI points
    // ZATEX_TEST_DYLIB at a libzatex_test build (scripts/math_testdouble.sh,
    // macOS-only until a per-OS double step lands): the double answers
    // a fixed script, so inputs outside it would only prove the double
    // stays silent — assert exactly the script. Everywhere else the
    // hello probe refuses (rc 1, engine absent) and the test skips,
    // same stance as the live-math tests above.
    if (build_options.test_hooks and !build_options.plugin_stub) {
        const t = std.testing;
        var w: f32 = 0;
        var above: f32 = 0;
        var below: f32 = 0;
        const hello_probe = "\\frac{a}{b}+x^2";
        const probe_rc = bridge.platform_math_size(
            hello_probe.ptr,
            @intCast(hello_probe.len),
            0,
            17.0,
            &w,
            &above,
            &below,
        );
        if (probe_rc == 1) {
            std.debug.print("\n[MATHDBL] skipped: double dylib unavailable, nothing scripted to pin\n", .{});
            return;
        }
        // The double answers the hello script with its fixed script
        // dims (zatex_testdouble.h: width 2100, above 900 at
        // 1000-units/em scaled to 17px); the live engine answers the
        // same bytes with live dims instead. Pin the script shape where
        // the double answers, skip where the live engine does: the
        // scripted nospace/limit/bad-input pins below are meaningless
        // against live dims (the engine parses real TeX there).
        try t.expectEqual(@as(c_int, 0), probe_rc);
        try t.expect(w > 0 and above > 0);
        const script_w: f32 = 2100.0 * 17.0 / 1000.0;
        const script_a: f32 = 900.0 * 17.0 / 1000.0;
        if (w != script_w or above != script_a) {
            std.debug.print("\n[MATHDBL] skipped: live engine answers hello (w={d:.2}), not the double script\n", .{w});
            return;
        }
        // Forced no_space is in-ceiling space pressure (status 6 with
        // 3-run / 2-rule needs): the host slots are already ceiling
        // size, so there is nothing to grow into and the reader falls
        // back to source text (rc 2).
        const nospace = "__ZATEX_TD_NOSPACE__";
        try t.expectEqual(
            @as(c_int, 2),
            bridge.platform_math_size(nospace.ptr, @intCast(nospace.len), 0, 17.0, &w, &above, &below),
        );
        // Forced limit is an over-ceiling request (status 7, needs past
        // the 256-run / 64-rule ceilings): unretryable by construction,
        // so it stays typed overflow (rc 3). Both fall back to source
        // text in the reader; the codes keep the policies apart.
        const limit = "__ZATEX_TD_LIMIT__";
        try t.expectEqual(
            @as(c_int, 3),
            bridge.platform_math_size(limit.ptr, @intCast(limit.len), 0, 17.0, &w, &above, &below),
        );
        const bad = "__ZATEX_TD_BAD__";
        try t.expectEqual(
            @as(c_int, 2),
            bridge.platform_math_size(bad.ptr, @intCast(bad.len), 0, 17.0, &w, &above, &below),
        );
    }
}

test "native window tabbing enabled (two-call contract, #49)" {
    // Ship builds carry no test hooks: trivially passes there (same gate
    // pattern as the crisp test above). Only the read-test binary executes
    // it, against the exact helper platform_init uses.
    if (build_options.test_hooks) {
        try std.testing.expectEqual(
            @as(c_int, 1),
            bridge.platform_test_tabbing(),
        );
    }
}

test "cli surface: help/version/dash classification (issue #55)" {
    // Pure classification shared by both binaries; runs everywhere.
    const t = std.testing;
    try t.expect(cliIsHelp("--help"));
    try t.expect(!cliIsHelp("--help=x"));
    try t.expect(!cliIsHelp("-h"));
    try t.expect(!cliIsHelp("--heap"));
    try t.expect(!cliIsHelp(""));
    try t.expect(cliIsVersion("--version"));
    try t.expect(!cliIsVersion("--v"));
    try t.expect(!cliIsVersion("--version=x"));
    try t.expect(cliIsStdinDash("-"));
    try t.expect(!cliIsStdinDash("--"));
    try t.expect(!cliIsStdinDash("-x"));
    try t.expect(!cliIsStdinDash(""));
    // --help/--version/- must not be mistaken for each other.
    try t.expect(!cliIsVersion("--help"));
    try t.expect(!cliIsHelp("--version"));
    try t.expect(!cliIsHelp("-"));
    // Version line carries the single-source version constant.
    try t.expect(std.mem.startsWith(u8, CLI_VERSION_LINE, "read "));
    try t.expect(std.mem.indexOf(u8, CLI_VERSION_LINE, READ_VERSION) != null);
}

test "cli surface: piped-stdin mode decision (issue #55)" {
    // Pipes, redirected files, and sockets carry a document; terminals,
    // /dev/null (char device), directories, and mode 0 keep the welcome doc.
    // Windows has no mode bits (stdin is never piped there): the mode table
    // is POSIX-only, the spool bound is pinned everywhere.
    const t = std.testing;
    if (comptime builtin.os.tag != .windows) {
        const S = std.posix.S;
        try t.expect(stdinCarriesDocument(S.IFIFO));
        try t.expect(stdinCarriesDocument(S.IFREG));
        try t.expect(stdinCarriesDocument(S.IFSOCK));
        try t.expect(!stdinCarriesDocument(S.IFCHR));
        try t.expect(!stdinCarriesDocument(S.IFDIR));
        try t.expect(!stdinCarriesDocument(S.IFBLK));
        try t.expect(!stdinCarriesDocument(S.IFLNK));
        try t.expect(!stdinCarriesDocument(0));
    } else {
        try t.expect(!stdinCarriesDocument(0));
    }
    // Spool bound is a real cap, not zero and not unbounded.
    try t.expect(STDIN_MAX_BYTES == 32 * 1024 * 1024);
}

test "theme follows system, t overrides until next change (#47)" {
    // Pure Zig state machine: no platform needed, runs in every binary.
    const t = std.testing;
    const saved_dark = g_app.is_dark_theme;
    const saved_ov = g_app.theme_override;
    defer {
        g_app.is_dark_theme = saved_dark;
        g_app.theme_override = saved_ov;
    }
    g_app.is_dark_theme = true;
    g_app.theme_override = null;

    onAppearance(0); // system -> light
    try t.expect(!g_app.is_dark_theme);
    try t.expect(g_app.theme_override == null);

    onKey('t', -1); // user override -> dark
    try t.expect(g_app.is_dark_theme);
    try t.expect(g_app.theme_override != null and g_app.theme_override.?);

    onAppearance(0); // system re-affirms light: override cleared, system wins
    try t.expect(!g_app.is_dark_theme);
    try t.expect(g_app.theme_override == null);

    onKey('t', -1); // override again -> dark
    try t.expect(g_app.is_dark_theme);
    onAppearance(1); // system -> dark: override cleared (already in sync)
    try t.expect(g_app.is_dark_theme);
    try t.expect(g_app.theme_override == null);
}

test "appearance mapping contract: DarkAqua dark, Aqua light (#47)" {
    // Ship builds carry no test hooks: trivially passes there (same gate
    // pattern as the crisp test). Only the read-test binary executes it.
    if (build_options.test_hooks) {
        try std.testing.expectEqual(
            @as(c_int, 1),
            bridge.platform_test_appearance(),
        );
    }
}

test "overscroll strip tracks app theme, not system (#104)" {
    // The window background must follow every app-theme change — `t`
    // override, system appearance, first draw — or the rubber-band strip
    // shows the wrong shade. Drives the real sync helper; the platform
    // probe reports the last synced value (headless-safe, no window).
    if (build_options.test_hooks) {
        const t = std.testing;
        const saved_app = g_app.is_dark_theme;
        const saved_sync = g_synced_theme_dark;
        defer {
            g_app.is_dark_theme = saved_app;
            g_synced_theme_dark = saved_sync;
            syncThemeToPlatform();
        }
        g_synced_theme_dark = null;
        g_app.is_dark_theme = true;
        syncThemeToPlatform();
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_theme_synced());
        // Idempotent: no-op re-sync keeps the value.
        syncThemeToPlatform();
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_theme_synced());
        // A `t` override to light (system still dark) must still sync.
        g_app.is_dark_theme = false;
        syncThemeToPlatform();
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_theme_synced());
    }
}

test "plain keys never hijack modified combos (#32)" {
    // The platform modifier gate (macos.m key_combo_plain) decides what
    // reaches on_key. AppKit NSEventModifierFlags, stable documented
    // values; the probe is pure and headless-safe.
    if (build_options.test_hooks) {
        const t = std.testing;
        const shift: c_ulong = 1 << 17;
        const control: c_ulong = 1 << 18;
        const option: c_ulong = 1 << 19;
        const command: c_ulong = 1 << 20;
        const caps: c_ulong = 1 << 16;
        const numpad: c_ulong = 1 << 21;
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_key_plain(0));
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_key_plain(shift));
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_key_plain(caps));
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_key_plain(numpad));
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_key_plain(shift | caps));
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_key_plain(command));
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_key_plain(control));
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_key_plain(option));
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_key_plain(command | shift));
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_key_plain(control | option));
    }
}

test "open file: extension gate, overlay row, bad path keeps doc (#43)" {
    // Extension gate is a pure platform probe (headless-safe); the
    // overlay row is a table entry; a bad path must leave the current
    // document (and its text model) completely untouched.
    if (build_options.test_hooks) {
        const t = std.testing;
        const yes = [_][]const u8{ "a.md", "A.MD", "doc.markdown", "n.mdown", "n.mkd", "r.txt", "R.TEXT" };
        for (yes) |p| {
            try t.expectEqual(@as(c_int, 1), bridge.platform_test_markdown_ext(p.ptr, @intCast(p.len)));
        }
        const no = [_][]const u8{ "a.png", "md", "a.md.bak", "a", ".mdfoo", "a.md " };
        for (no) |p| {
            try t.expectEqual(@as(c_int, 0), bridge.platform_test_markdown_ext(p.ptr, @intCast(p.len)));
        }
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_markdown_ext("", 0));
        var listed = false;
        for (help_overlay.BINDINGS) |b| {
            if (b.key == null and std.mem.eql(u8, b.label, help_overlay.mod ++ "O")) listed = true;
        }
        try t.expect(listed);
        const before_bytes = g_app.bytes;
        const before_lines = g_app.line_count;
        onOpenFile("/nonexistent-dir-xyz/nope.md", 27);
        try t.expectEqual(before_bytes.ptr, g_app.bytes.ptr);
        try t.expectEqual(before_bytes.len, g_app.bytes.len);
        try t.expectEqual(before_lines, g_app.line_count);
        onOpenFile("", 0);
        try t.expectEqual(before_bytes.len, g_app.bytes.len);
    }
}

test "open file swaps document and resets viewport, restores cleanly (#43)" {
    // Positive path with full save/restore: the swap mechanics are
    // deterministic from g_app.bytes (metrics recompute), so restoring
    // the saved fields + one recompute leaves zero trace for other tests.
    if (build_options.test_hooks) {
        const t = std.testing;
        const doc = "# Hi\n\nhello\n";
        const tmp_name = "read_open_test.md";
        var otio = port_fs.TestIo.init();
        const oio = otio.io();
        const ocwd = std.Io.Dir.cwd();
        defer otio.deinit();
        try port_fs.writeFile(oio, ocwd, tmp_name, doc);
        const s_bytes = g_app.bytes;
        const s_mapped = g_app.mapped_file;
        var s_dir: [2048]u8 = undefined;
        @memcpy(s_dir[0..g_doc_dir.len], g_doc_dir);
        const s_dir_len = g_doc_dir.len;
        const s_scroll = g_app.scroll_y;
        const s_target = g_smooth.target;
        const s_current = g_smooth.current;
        var s_blocks: [MAX_SCROLLABLE_BLOCKS]f32 = undefined;
        var s_maxblocks: [MAX_SCROLLABLE_BLOCKS]f32 = undefined;
        @memcpy(&s_blocks, &g_app.block_scroll_x);
        @memcpy(&s_maxblocks, &g_app.block_max_scroll_x);
        defer {
            // Restore is a re-scan, not a field copy: the swap overwrote
            // the shared lines/refdef/checkpoint buffers, and all three
            // rebuild deterministically from the restored bytes.
            if (g_app.mapped_file) |*m| m.close();
            g_app.mapped_file = s_mapped;
            g_app.bytes = s_bytes;
            var in_fence: simd.FenceState = .{};
            g_app.line_count = simd.scanLines(g_app.bytes, &g_lines_buffer, &in_fence);
            g_app.lines = g_lines_buffer[0..g_app.line_count];
            g_refdef_count = simd.scanRefDefs(g_app.bytes, g_app.lines, &g_refdefs);
            @memcpy(g_doc_dir_buf[0..s_dir_len], s_dir[0..s_dir_len]);
            g_doc_dir = g_doc_dir_buf[0..s_dir_len];
            g_app.scroll_y = s_scroll;
            g_smooth.target = s_target;
            g_smooth.current = s_current;
            @memcpy(&g_app.block_scroll_x, &s_blocks);
            @memcpy(&g_app.block_max_scroll_x, &s_maxblocks);
            updateDocumentMetrics();
            port_fs.deleteFile(oio, ocwd, tmp_name);
        }
        onOpenFile(tmp_name, @intCast(tmp_name.len));
        try t.expectEqualStrings(doc, g_app.bytes);
        try t.expectEqual(@as(usize, 3), g_app.line_count);
        try t.expectEqual(@as(f32, 0.0), g_app.scroll_y);
        try t.expectEqualStrings("", g_doc_dir);
    }
}

test "external change reloads in place, scroll kept, vanish keeps doc (#44)" {
    // Drives the real onFileChanged against a temp current-document, with
    // the same save/restore discipline as the open test. Watcher arm and
    // disarm go through the platform probe (armless firing needs a run
    // loop, so only arm state is asserted headless).
    if (build_options.test_hooks) {
        const t = std.testing;
        const tmp_name = "read_reload_test.md";
        const v1 = "# One\n";
        var rtio = port_fs.TestIo.init();
        const rio = rtio.io();
        const rcwd = std.Io.Dir.cwd();
        defer rtio.deinit();
        var v2_buf: [2048]u8 = undefined;
        var v2_len: usize = 0;
        var li: usize = 0;
        while (li < 200) : (li += 1) {
            const line = "# Line\n";
            @memcpy(v2_buf[v2_len..][0..line.len], line);
            v2_len += line.len;
        }
        const v2 = v2_buf[0..v2_len];
        try port_fs.writeFile(rio, rcwd, tmp_name, v1);
        const s_bytes = g_app.bytes;
        const s_mapped = g_app.mapped_file;
        var s_path: [2048]u8 = undefined;
        @memcpy(s_path[0..g_doc_path.len], g_doc_path);
        const s_path_len = g_doc_path.len;
        const s_scroll = g_app.scroll_y;
        const s_target = g_smooth.target;
        const s_current = g_smooth.current;
        defer {
            bridge.platform_unwatch_file();
            if (g_app.mapped_file) |*m| m.close();
            g_app.mapped_file = s_mapped;
            g_app.bytes = s_bytes;
            var in_fence: simd.FenceState = .{};
            g_app.line_count = simd.scanLines(g_app.bytes, &g_lines_buffer, &in_fence);
            g_app.lines = g_lines_buffer[0..g_app.line_count];
            g_refdef_count = simd.scanRefDefs(g_app.bytes, g_app.lines, &g_refdefs);
            @memcpy(g_doc_path_buf[0..s_path_len], s_path[0..s_path_len]);
            g_doc_path = g_doc_path_buf[0..s_path_len];
            g_app.scroll_y = s_scroll;
            g_smooth.target = s_target;
            g_smooth.current = s_current;
            updateDocumentMetrics();
            port_fs.deleteFile(rio, rcwd, tmp_name);
        }
        setDocPath(tmp_name);
        watchCurrentDocument();
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_watch_active());
        // External modify: content swaps, scroll offset is preserved.
        // Reset the debounce latch first: the test fires events back to
        // back, and the second (vanish) event must not be swallowed.
        g_last_reload_ms = null;
        try port_fs.writeFile(rio, rcwd, tmp_name, v2);
        g_app.scroll_y = 40.0;
        onFileChanged();
        try t.expectEqualStrings(v2, g_app.bytes);
        try t.expectEqual(@as(usize, 200), g_app.line_count);
        try t.expectEqual(@as(f32, 40.0), g_app.scroll_y);
        // Rapid save-pair repeat: same content, one walk — the debounce
        // swallows it, so bytes stay converged without a second swap.
        onFileChanged();
        try t.expectEqualStrings(v2, g_app.bytes);
        // Vanished file: the last good document stays, no crash. Reset
        // the latch so the age check cannot swallow this distinct event.
        g_last_reload_ms = null;
        port_fs.deleteFile(rio, rcwd, tmp_name);
        onFileChanged();
        try t.expectEqualStrings(v2, g_app.bytes);
        // Empty path disarms.
        setDocPath("");
        watchCurrentDocument();
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_watch_active());
    }
}

test "find: query, cycle, close state machine (#42)" {
    // Drives the real callbacks against a static doc (save/restore keeps
    // other tests hermetic). Exact landing is pinned by findRowOffsetY and
    // the row tests in viewport.zig; settle behavior (#386: one snap, no
    // chase redraws) is pinned here.
    if (build_options.test_hooks) {
        const t = std.testing;
        const doc = "foo bar foo\nbaz foo\n";
        const s_bytes = g_app.bytes;
        const s_mapped = g_app.mapped_file;
        defer {
            if (g_app.mapped_file) |*m| m.close();
            g_app.mapped_file = s_mapped;
            g_app.bytes = s_bytes;
            var in_fence: simd.FenceState = .{};
            g_app.line_count = simd.scanLines(g_app.bytes, &g_lines_buffer, &in_fence);
            g_app.lines = g_lines_buffer[0..g_app.line_count];
            g_refdef_count = simd.scanRefDefs(g_app.bytes, g_app.lines, &g_refdefs);
            updateDocumentMetrics();
            clearFind();
        }
        g_app.mapped_file = null;
        g_app.bytes = doc;
        var in_fence: simd.FenceState = .{};
        g_app.line_count = simd.scanLines(doc, &g_lines_buffer, &in_fence);
        g_app.lines = g_lines_buffer[0..g_app.line_count];
        g_refdef_count = 0;
        updateDocumentMetrics();
        onFindQuery("foo", 3);
        try t.expectEqual(@as(usize, 3), g_find_count);
        try t.expectEqual(@as(usize, 0), g_find_current);
        try t.expectEqualStrings("foo", g_find_query[0..g_find_query_len]);
        // #386: a cycle lands in one snap — no chase armed, no follow-up
        // steps queued — and wrap-around returns to the first offset.
        // ("foo bar foo\nbaz foo\n": matches 0/1 share line 0's block, so
        // all three land on the same block top; the wrap assertion below
        // checks the return, not distinct rows — row-exactness for
        // wrapped rows is pinned by the viewport row tests.)
        const y0 = g_app.scroll_y;
        try t.expect(!g_find_chase_armed);
        onFindNext(0);
        try t.expectEqual(@as(usize, 1), g_find_current);
        try t.expect(!g_find_chase_armed);
        onFindNext(0);
        try t.expectEqual(@as(usize, 2), g_find_current);
        try t.expect(!g_find_chase_armed);
        onFindNext(0); // wraps to first
        try t.expectEqual(@as(usize, 0), g_find_current);
        try t.expectEqual(y0, g_app.scroll_y);
        onFindNext(1); // previous wraps to last
        try t.expectEqual(@as(usize, 2), g_find_current);
        onFindNext(0);
        try t.expectEqual(@as(usize, 0), g_find_current);
        try t.expectEqual(y0, g_app.scroll_y);
        // Empty query and misses clear the match list, never crash.
        onFindQuery("", 0);
        try t.expectEqual(@as(usize, 0), g_find_count);
        onFindNext(0);
        try t.expectEqual(@as(usize, 0), g_find_current);
        onFindQuery("zzz", 3);
        try t.expectEqual(@as(usize, 0), g_find_count);
        // Newlines truncate (single-line field); overlay lists Cmd+F.
        onFindQuery("foo\nbar", 7);
        try t.expectEqual(@as(usize, 3), g_find_count);
        var listed = false;
        for (help_overlay.BINDINGS) |b| {
            if (b.key == null and std.mem.eql(u8, b.label, help_overlay.mod ++ "F")) listed = true;
        }
        try t.expect(listed);
        onFindClosed();
        try t.expectEqual(@as(usize, 0), g_find_count);
        try t.expectEqual(@as(usize, 0), g_find_query_len);
    }
}

test "find washes differ per theme and from mark (#42)" {
    const t = std.testing;
    for ([2]layout.Theme{ layout.Theme.dark, layout.Theme.light }) |th| {
        try t.expect(!std.meta.eql(th.find_bg, th.bg));
        try t.expect(!std.meta.eql(th.find_current, th.bg));
        try t.expect(!std.meta.eql(th.find_current, th.find_bg));
        try t.expect(!std.meta.eql(th.find_bg, th.mark_bg));
        try t.expect(!std.meta.eql(th.find_current, th.mark_bg));
    }
}

test "cheatsheet overlay: ? toggles, Esc dismisses, unknown keys no-op" {
    // Drives the real onKey dispatch (same table the overlay lists), but
    // only through side-effect-free actions: no scroll (needs the platform
    // timer), no theme flip, no quit. Runs in the exe test binaries.
    const prev = g_show_help;
    defer g_show_help = prev;
    g_show_help = false;
    onKey('?', -1);
    try std.testing.expect(g_show_help);
    onKey('?', -1);
    try std.testing.expect(!g_show_help);
    onKey('?', -1);
    onKey(27, -1);
    try std.testing.expect(!g_show_help);
    onKey('z', -1);
    try std.testing.expect(!g_show_help);
    // Overlay paint path runs headless without crashing (platform draws
    // early-return with no live context; geometry is pinned in
    // help_overlay.zig tests). Partial damage culls off-region runs but
    // records them, so the text model stays complete.
    g_show_help = true;
    drawHelpOverlay(damage.Damage.fullView(1200.0, 800.0, .unknown));
    drawHelpOverlay(damage.Damage.partial(.{ .x = 0.0, .y = 0.0, .w = 80.0, .h = 60.0 }, .unknown));
}

test "remote images: i toggles through the shared key table" {
    // Drives the real onKey dispatch (same table row the overlay and the
    // indicator name). updateDocumentMetrics/snapScroll are pure layout
    // math, safe headless. Runs in the exe test binaries.
    const prev = g_app.remote_images;
    defer g_app.remote_images = prev;
    g_app.remote_images = true;
    onKey('i', -1);
    try std.testing.expect(!g_app.remote_images);
    onKey('i', -1);
    try std.testing.expect(g_app.remote_images);
}

test "link routing: anchors, local .md, external (#46)" {
    const t = std.testing;
    // Anchors scroll in-app (bare `#` = top, same as empty fragment).
    try t.expectEqual(LinkKind.anchor, classifyLink("#section"));
    try t.expectEqual(LinkKind.anchor, classifyLink("#"));
    // Local .md files open in the same window (case, nesting, fragment).
    try t.expectEqual(LinkKind.md_file, classifyLink("other.md"));
    try t.expectEqual(LinkKind.md_file, classifyLink("./sub/doc.MD"));
    try t.expectEqual(LinkKind.md_file, classifyLink("../a/b.markdown"));
    try t.expectEqual(LinkKind.md_file, classifyLink("other.md#sec"));
    try t.expectEqual(LinkKind.md_file, classifyLink("/abs/path.md"));
    try t.expectEqual(LinkKind.md_file, classifyLink("file:///abs/path.md"));
    try t.expectEqual(LinkKind.md_file, classifyLink("other.md?x=1"));
    // External http(s) is unchanged — even an .md URL on the web.
    try t.expectEqual(LinkKind.external, classifyLink("https://example.com/x.md"));
    try t.expectEqual(LinkKind.external, classifyLink("HTTP://EXAMPLE.COM/"));
    try t.expectEqual(LinkKind.external, classifyLink("mailto:foo@bar.com"));
    try t.expectEqual(LinkKind.external, classifyLink("ftp://h/x.md"));
    // Non-md locals keep the open-externally path.
    try t.expectEqual(LinkKind.external, classifyLink("image.png"));
    try t.expectEqual(LinkKind.external, classifyLink(""));
    // Target splitting: path + fragment for the in-place opener.
    const a = splitLinkTarget("other.md#sec");
    try t.expectEqualStrings("other.md", a.path);
    try t.expectEqualStrings("sec", a.frag);
    const b = splitLinkTarget("sub/a.md?x=1#f");
    try t.expectEqualStrings("sub/a.md", b.path);
    try t.expectEqualStrings("f", b.frag);
    const c = splitLinkTarget("file:///abs/p.md");
    try t.expectEqualStrings("/abs/p.md", c.path);
    try t.expectEqualStrings("", c.frag);
    // Doc-relative resolution against the open file's directory.
    const saved_dir = g_doc_dir;
    var saved_buf: [2048]u8 = undefined;
    @memcpy(saved_buf[0..saved_dir.len], saved_dir);
    defer g_doc_dir = saved_buf[0..saved_dir.len];
    setDocDir("/docs/sub/file.md");
    var rbuf: [128]u8 = undefined;
    try t.expectEqualStrings("/docs/sub/other.md", resolveDocPath("other.md", &rbuf).?);
    try t.expectEqualStrings("/docs/sub/sub/nested.md", resolveDocPath("sub/nested.md", &rbuf).?);
    try t.expectEqualStrings("/abs/x.md", resolveDocPath("/abs/x.md", &rbuf).?);
    try t.expect(resolveDocPath("", &rbuf) == null);
    // Windows drive paths & backslash separators.
    setDocDir("C:\\docs\\sub\\file.md");
    try t.expectEqualStrings("C:\\docs\\sub", g_doc_dir);
    try t.expectEqualStrings("C:\\docs\\sub\\other.md", resolveDocPath("other.md", &rbuf).?);
    try t.expectEqualStrings("C:\\docs\\sub\\sub/nested.md", resolveDocPath("sub/nested.md", &rbuf).?);
    try t.expectEqualStrings("C:\\abs\\x.md", resolveDocPath("C:\\abs\\x.md", &rbuf).?);
    try t.expectEqualStrings("C:/abs/x.md", resolveDocPath("C:/abs/x.md", &rbuf).?);
    try t.expectEqualStrings("\\\\server\\share\\x.md", resolveDocPath("\\\\server\\share\\x.md", &rbuf).?);
    setDocDir("C:/docs/sub/file.md");
    try t.expectEqualStrings("C:/docs/sub/other.md", resolveDocPath("other.md", &rbuf).?);
    setDocDir("C:\\root.md");
    try t.expectEqualStrings("C:", g_doc_dir);
    try t.expectEqualStrings("C:/sibling.md", resolveDocPath("sibling.md", &rbuf).?);
}
test "image completeness contracts: doc-dir resolve + URL session (#45)" {
    // Ship builds carry no test hooks: trivially passes there (same gate
    // pattern as the crisp test). Only the read-test binary executes it.
    if (build_options.test_hooks) {
        const t = std.testing;
        // Doc-dir join: ("/","tmp") exists on macOS/Linux; on Windows
        // the drive-rooted form resolves through the current drive
        // (C:\tmp here, created for headless probes) — nonsense does
        // not exist anywhere.
        try t.expectEqual(
            @as(c_int, 1),
            bridge.platform_test_image_resolve("/", 1, "tmp", 3),
        );
        try t.expectEqual(
            @as(c_int, 0),
            bridge.platform_test_image_resolve("/", 1, "read-definitely-missing-zzz", 25),
        );
        try t.expectEqual(@as(c_int, -1), bridge.platform_test_image_resolve("", 0, "tmp", 3));
        // Session: shared, ephemeral, no shared cache, bounded timeouts.
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_image_session());
    }
}

// Deadline-bounded drain for the plugin launcher test below: spins the
// non-blocking reap until no child is in flight or the MONOTONIC deadline
// passes (same clock idiom as strict_benchmarks.zig). The common case
// exits on the first all-reaped poll, so wall-clock load only delays the
// verdict, never fails it (fixed spin budgets were a race by
// construction); the deadline only bounds the worst case. Each phase logs
// its own completion line so the next failure names the phase that hung.
// Returns completions drained. No sleeping.
fn drainPluginUntilIdle(timeout_ns: i128) c_int {
    const start_ns: i128 = port_clock.nowNsI128();
    var total: c_int = 0;
    while (true) {
        total += bridge.pollPluginCompletions();
        if (bridge.platform_test_plugin_active() == 0) break;
        const now_ns: i128 = port_clock.nowNsI128();
        if (now_ns - start_ns >= timeout_ns) break;
    }
    return total;
}

// Staging helper for the plugin launcher test: write `data` to an
// absolute scratch path (test-only; production stages via Task 5).
fn writeTmpFile(io: std.Io, path: []const u8, data: []const u8) !void {
    var f = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, data);
}

test "plugin launcher: missing fails fast, true drains, table caps at 8 (#323)" {
    // Task 3 integration (read-test binary only; same hooks gate as the
    // image contracts above). Renderer doubles: a /tmp copy stub by
    // absolute path (done path) and the bare-name `true` tool (resolves via
    // PATH, exits with no outfile: terminal-failure path). Twin builds stub
    // the launcher C side (nothing ever launches), so there is nothing to
    // pin there either. Windows: shell-script doubles cannot exec through
    // CreateProcess (no shebang), so the .sh copy/cap phases are POSIX-only;
    // the probe + `true` phases run everywhere `true` resolves (Git usr/bin
    // on dev machines) and still pin launch/drain/outcome/unlink.
    if (build_options.test_hooks and !build_options.plugin_stub) {
        const t = std.testing;
        var threaded = std.Io.Threaded.init(t.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        const cwd = std.Io.Dir.cwd();
        const stub_path = "/tmp/read-plugint3-stub.sh";
        {
            var f = try std.Io.Dir.createFileAbsolute(io, stub_path, .{});
            defer f.close(io);
            try f.writeStreamingAll(io, "#!/bin/sh\ncp \"$1\" \"$2\"\n");
            try f.setPermissions(io, .executable_file);
        }
        defer std.Io.Dir.deleteFileAbsolute(io, stub_path) catch {};
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_plugin_active());

        // Missing binary: failed now, no slot spent, no crash. Same for an
        // empty renderer name.
        try t.expectEqual(@as(c_int, -1), bridge.launchPluginRender(
            "read-missing-plugin-bin-zzz",
            "/tmp/read-plugint3-miss-src.txt",
            "/tmp/read-plugint3-miss-out.png",
        ));
        try t.expectEqual(@as(c_int, -1), bridge.launchPluginRender(
            "",
            "/tmp/read-plugint3-miss-src.txt",
            "/tmp/read-plugint3-miss-out.png",
        ));
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_plugin_active());
        std.debug.print("t3 phase=probe: missing/empty renderers failed fast, no slot\n", .{});
        // Unknown outfile: no record yet.
        try t.expectEqual(@as(c_int, -1), bridge.pluginOutcomeFor("/tmp/read-plugint3-never-launched.png"));

        // Bare-name `true`: resolves, launches, drains; the missing outfile
        // marks it failed at reap while the staged src is still unlinked.
        {
            const src = "/tmp/read-plugint3-true-src.txt";
            try writeTmpFile(io, src, "A-->B\n");
            defer std.Io.Dir.deleteFileAbsolute(io, src) catch {};
            defer std.Io.Dir.deleteFileAbsolute(io, "/tmp/read-plugint3-true-out.png") catch {};
            try t.expectEqual(@as(c_int, 1), bridge.launchPluginRender(
                "true",
                src,
                "/tmp/read-plugint3-true-out.png",
            ));
            try t.expectEqual(@as(c_int, 1), bridge.platform_test_plugin_active());
            std.debug.print("t3 phase=true: launched, draining (10s deadline)\n", .{});
            const true_drained = drainPluginUntilIdle(10_000_000_000);
            std.debug.print("t3 phase=true: drained={d} active={d} outcome={d}\n", .{
                true_drained,
                bridge.platform_test_plugin_active(),
                bridge.pluginOutcomeFor("/tmp/read-plugint3-true-out.png"),
            });
            try t.expectEqual(@as(c_int, 1), true_drained);
            try t.expectEqual(@as(c_int, 0), bridge.platform_test_plugin_active());
            try t.expectEqual(@as(c_int, 0), bridge.pluginOutcomeFor("/tmp/read-plugint3-true-out.png"));
            try t.expectError(error.FileNotFound, cwd.statFile(io, src, .{}));
        }

        // Shell-double phases (POSIX-only: CreateProcess cannot exec the
        // .sh stub on Windows — see the test header).
        if (comptime builtin.os.tag != .windows) {
            // Copy stub by absolute path: done path — outfile arrives carrying
            // the src bytes, staged src unlinked at reap, slot freed.
            {
                const src = "/tmp/read-plugint3-ok-src.txt";
                const out = "/tmp/read-plugint3-ok-out.png";
                try writeTmpFile(io, src, "graph TD\n    A-->B\n");
                defer std.Io.Dir.deleteFileAbsolute(io, src) catch {};
                defer std.Io.Dir.deleteFileAbsolute(io, out) catch {};
                try t.expectEqual(@as(c_int, 1), bridge.launchPluginRender(stub_path, src, out));
                std.debug.print("t3 phase=copy: launched, draining (10s deadline)\n", .{});
                const ok_drained = drainPluginUntilIdle(10_000_000_000);
                std.debug.print("t3 phase=copy: drained={d} active={d} outcome={d}\n", .{
                    ok_drained,
                    bridge.platform_test_plugin_active(),
                    bridge.pluginOutcomeFor(out),
                });
                try t.expectEqual(@as(c_int, 1), ok_drained);
                try t.expectEqual(@as(c_int, 0), bridge.platform_test_plugin_active());
                try t.expectEqual(@as(c_int, 1), bridge.pluginOutcomeFor(out));
                var buf: [64]u8 = undefined;
                const bytes = try cwd.readFile(io, out, &buf);
                try t.expectEqualStrings("graph TD\n    A-->B\n", bytes);
                try t.expectError(error.FileNotFound, cwd.statFile(io, src, .{}));
            }

            // Table cap: 8 in flight, the 9th stays queued (0, silent), then
            // all 8 drain; every staged src is gone except the rejected one.
            {
                var i: usize = 0;
                while (i < 8) : (i += 1) {
                    var sbuf: [64]u8 = undefined;
                    var obuf: [64]u8 = undefined;
                    const src = try std.fmt.bufPrintZ(&sbuf, "/tmp/read-plugint3-s{d}.txt", .{i});
                    const out = try std.fmt.bufPrintZ(&obuf, "/tmp/read-plugint3-o{d}.png", .{i});
                    try writeTmpFile(io, src, "A-->B\n");
                    try t.expectEqual(@as(c_int, 1), bridge.launchPluginRender(stub_path, src, out));
                }
                const rsrc = "/tmp/read-plugint3-rej-src.txt";
                const rout = "/tmp/read-plugint3-rej-out.png";
                try writeTmpFile(io, rsrc, "A-->B\n");
                defer std.Io.Dir.deleteFileAbsolute(io, rsrc) catch {};
                defer std.Io.Dir.deleteFileAbsolute(io, rout) catch {};
                try t.expectEqual(@as(c_int, 0), bridge.launchPluginRender(stub_path, rsrc, rout));
                try t.expectEqual(@as(c_int, 8), bridge.platform_test_plugin_active());
                std.debug.print("t3 phase=cap8: 8 in flight, draining (30s deadline)\n", .{});
                const cap_drained = drainPluginUntilIdle(30_000_000_000);
                std.debug.print("t3 phase=cap8: drained={d} active={d}\n", .{
                    cap_drained,
                    bridge.platform_test_plugin_active(),
                });
                try t.expectEqual(@as(c_int, 8), cap_drained);
                try t.expectEqual(@as(c_int, 0), bridge.platform_test_plugin_active());
                // One cap-phase job landed clean per the outcome table.
                var obuf0: [64]u8 = undefined;
                const out0 = try std.fmt.bufPrintZ(&obuf0, "/tmp/read-plugint3-o{d}.png", .{@as(usize, 0)});
                try t.expectEqual(@as(c_int, 1), bridge.pluginOutcomeFor(out0));
                // Rejected src was never owned: still present, no outfile made.
                _ = try cwd.statFile(io, rsrc, .{});
                try t.expectError(error.FileNotFound, cwd.statFile(io, rout, .{}));
                // Every slot landed done (outfile carries src bytes, staged src
                // reaped away); then remove them explicitly (no per-iteration
                // defers: staged srcs must survive to reap).
                i = 0;
                while (i < 8) : (i += 1) {
                    var sbuf: [64]u8 = undefined;
                    var obuf: [64]u8 = undefined;
                    var rbuf: [16]u8 = undefined;
                    const src = try std.fmt.bufPrint(&sbuf, "/tmp/read-plugint3-s{d}.txt", .{i});
                    const out = try std.fmt.bufPrint(&obuf, "/tmp/read-plugint3-o{d}.png", .{i});
                    try t.expectEqualStrings("A-->B\n", try cwd.readFile(io, out, &rbuf));
                    try t.expectError(error.FileNotFound, cwd.statFile(io, src, .{}));
                    std.Io.Dir.deleteFileAbsolute(io, src) catch {};
                    std.Io.Dir.deleteFileAbsolute(io, out) catch {};
                }
            }
        }
        std.debug.print("t3: all phases complete (probe/true/copy/cap8)\n", .{});
    }
}

test "plugin task5: sidecar path + shim bodies are exact, hostile helpers refused (#323)" {
    // Pure string builders: no FS, no child launch, runs in every profile.
    // Twin builds stub cachePath (used below), so skip there.
    if (comptime build_options.plugin_stub) return;
    const t = std.testing;
    var buf: [256]u8 = undefined;
    const p = pluginSidecarPath("/C/read/plugins/mermaid", 0x0123456789abcdef, &buf).?;
    try t.expectEqualStrings("/C/read/plugins/mermaid/src-0123456789abcdef.txt", p);
    // One naming scheme: the sidecar hex matches the cachePath stem.
    var cbuf: [256]u8 = undefined;
    const cp = plugin_cache.cachePath("/C", .mermaid, 0x0123456789abcdef, &cbuf).?;
    try t.expect(std.mem.endsWith(u8, cp, "0123456789abcdef.png"));
    var shim: [512]u8 = undefined;
    const rs = pluginRenderShim("/h/read-plugin-render.sh", "mermaid", &shim).?;
    try t.expectEqualStrings("#!/bin/sh\nexec \"/h/read-plugin-render.sh\" render mermaid \"$1\" \"$2\"\n", rs);
    var ps: [512]u8 = undefined;
    const pb = pluginProbeShim("/h/read-plugin-render.sh", "mermaid", &ps).?;
    try t.expectEqualStrings("#!/bin/sh\nH=\"/h/read-plugin-render.sh\"\nif \"$H\" probe mermaid; then cp \"$1\" \"$2\"; else exit 1; fi\n", pb);
    // Shell-active characters in the helper path never embed (no injection
    // through the generated shim).
    var jb: [512]u8 = undefined;
    try t.expect(pluginRenderShim("/h/$(x).sh", "mermaid", &jb) == null);
    try t.expect(pluginRenderShim("/h/a`b`.sh", "mermaid", &jb) == null);
    try t.expect(pluginProbeShim("/h/a\"b.sh", "mermaid", &jb) == null);
}

test "plugin tidy: stale probe names match, live shims never do (#390)" {
    const t = std.testing;
    // Stale sentinel shapes (two lowercase hex + .src/.out).
    try t.expect(pluginIsStaleProbeName("probe-00.src"));
    try t.expect(pluginIsStaleProbeName("probe-af.out"));
    try t.expect(pluginIsStaleProbeName("probe-9c.src"));
    // Live shims in the same dir are never tidy targets.
    try t.expect(!pluginIsStaleProbeName("probe-mermaid.sh"));
    try t.expect(!pluginIsStaleProbeName("run-mermaid.sh"));
    // Near-misses: wrong length, uppercase hex, wrong extension.
    try t.expect(!pluginIsStaleProbeName("probe-0.src"));
    try t.expect(!pluginIsStaleProbeName("probe-000.src"));
    try t.expect(!pluginIsStaleProbeName("probe-AF.out"));
    try t.expect(!pluginIsStaleProbeName("probe-af.png"));
    try t.expect(!pluginIsStaleProbeName("src-0123456789abcdef.txt"));
    try t.expect(!pluginIsStaleProbeName("probe-"));
    try t.expect(!pluginIsStaleProbeName(""));
    // Join helper: exact bytes + NUL, null when it does not fit.
    var out: [32]u8 = undefined;
    const j = pluginJoinPath("/d", "f.png", &out).?;
    try t.expectEqualStrings("/d/f.png", j);
    try t.expectEqual(@as(u8, 0), out[j.len]);
    var tiny: [4]u8 = undefined;
    try t.expect(pluginJoinPath("/dir", "leaf.png", &tiny) == null);
}

test "energy #385: fence-end stamping mirrors the inline scan" {
    if (comptime build_options.plugin_stub) return;
    const doc = "```mermaid\nA-->B\n```\ntext\n```mermaid\nC-->D\n```\n";
    var lines: [16]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var jobs: [plugin_cache.MAX_PLUGIN_JOBS]plugin_cache.PluginJob = undefined;
    var bufs: [plugin_cache.MAX_PLUGIN_JOBS][256]u8 = undefined;
    var lens: [plugin_cache.MAX_PLUGIN_JOBS]u8 = [_]u8{0} ** plugin_cache.MAX_PLUGIN_JOBS;
    const take = pluginResolvePaths(doc, lines[0..n], "/tmp/C", jobs[0..], bufs[0..], lens[0..]);
    try std.testing.expectEqual(@as(usize, 2), take);
    var entries: [plugin_cache.MAX_PLUGIN_JOBS]layout.PluginEntry = undefined;
    pluginStampFenceEnds(lines[0..n], jobs[0..], entries[0..], take);
    // Fence ends match the first-close-wins inline rule: fence 0 closes
    // at scan index 2, fence 4 at index 6.
    try std.testing.expectEqual(jobs[0].fence_line + 2, entries[0].fence_end);
    try std.testing.expectEqual(jobs[1].fence_line + 2, entries[1].fence_end);
    // The layout helper honors the stamped ends.
    try std.testing.expectEqual(entries[0].fence_end, layout.codeFenceEnd(entries[0..take], lines[0..n], jobs[0].fence_line));
}

test "plugin task5: table build truncates at 16, read-test never kicks (#323)" {
    // 17-fence doc keeps 16 rows with NUL-terminated paths for the query.
    // Twin builds collect zero jobs, so skip there.
    if (comptime build_options.plugin_stub) return;
    var doc_buf: [4096]u8 = undefined;
    var doc_len: usize = 0;
    var k: usize = 0;
    while (k < 17) : (k += 1) {
        const f = "```mermaid\nA-->B\n```\n";
        @memcpy(doc_buf[doc_len..][0..f.len], f);
        doc_len += f.len;
    }
    const doc = doc_buf[0..doc_len];
    var lines: [128]simd.Line = undefined;
    var fence: simd.FenceState = .{};
    const n = simd.scanLines(doc, &lines, &fence);
    var jobs: [plugin_cache.MAX_PLUGIN_JOBS]plugin_cache.PluginJob = undefined;
    var bufs: [plugin_cache.MAX_PLUGIN_JOBS][256]u8 = undefined;
    var lens: [plugin_cache.MAX_PLUGIN_JOBS]u8 = [_]u8{0} ** plugin_cache.MAX_PLUGIN_JOBS;
    const take = pluginResolvePaths(doc, lines[0..n], "/tmp/C", jobs[0..], bufs[0..], lens[0..]);
    try std.testing.expectEqual(plugin_cache.MAX_PLUGIN_JOBS, take);
    // Every kept row carries a NUL-terminated path for the outcome query.
    var vi: usize = 0;
    while (vi < take) : (vi += 1) {
        try std.testing.expect(lens[vi] > 0);
        try std.testing.expectEqual(@as(u8, 0), bufs[vi][lens[vi]]);
        try std.testing.expect(std.mem.endsWith(u8, bufs[vi][0..lens[vi]], ".png"));
    }
    // Read-test gating: the kick resets and returns before any FS or child
    // launch, so fences stay deterministic code cards there.
    if (build_options.test_hooks) {
        const doc1 = "```mermaid\nA-->B\n```\n";
        var lb: [8]simd.Line = undefined;
        var fs: simd.FenceState = .{};
        const lc = simd.scanLines(doc1, &lb, &fs);
        const save_bytes = g_app.bytes;
        const save_lines = g_app.lines;
        const save_lc = g_app.line_count;
        const save_pc = g_plugin_count;
        g_app.bytes = doc1;
        g_app.lines = lb[0..lc];
        g_app.line_count = lc;
        pluginKickForDocument();
        try std.testing.expectEqual(@as(usize, 0), g_plugin_count);
        try std.testing.expectEqual(@as(u8, 0), g_plugin_inflight);
        try std.testing.expect(g_plugin_probe[0] == null);
        g_app.bytes = save_bytes;
        g_app.lines = save_lines;
        g_app.line_count = save_lc;
        g_plugin_count = save_pc;
    }
}

fn outlineFilterCase(text: []const u8, filter: []const u8) c_int {
    return bridge.platform_test_outline_filter(
        text.ptr,
        @intCast(text.len),
        filter.ptr,
        @intCast(filter.len),
    );
}

test "outline picker contracts: filter + panel build (#48)" {
    // Ship builds carry no test hooks: trivially passes there (same gate
    // pattern as the crisp test). Only the read-test binary executes it.
    if (build_options.test_hooks) {
        const t = std.testing;
        // Plain-substring filter: case-insensitive, empty matches all.
        try t.expectEqual(@as(c_int, 1), outlineFilterCase("Hello World", "hello"));
        try t.expectEqual(@as(c_int, 1), outlineFilterCase("Hello World", "WORLD"));
        try t.expectEqual(@as(c_int, 1), outlineFilterCase("Hello World", ""));
        try t.expectEqual(@as(c_int, 1), outlineFilterCase("abc", "b"));
        try t.expectEqual(@as(c_int, 0), outlineFilterCase("Hello World", "xyz"));
        try t.expectEqual(@as(c_int, 0), outlineFilterCase("Hi", "hello"));
        // Panel construction: two adds build two native rows headlessly.
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_outline_build());
    }
}

test "windows bidi run face: hebrew/arabic runs substitute, latin does not (#50)" {
    // Windows GDI has no cascade: Hebrew/Arabic runs must select a covering
    // face (bundled Plex/Grotesk/Mono carry zero Hebrew/Arabic glyphs).
    // Other backends answer 0 (macOS cascades, Linux falls back per glyph),
    // so only the Windows read-test executes the substitution arms.
    if (build_options.test_hooks and builtin.os.tag == .windows) {
        const t = std.testing;
        const latin = "Hello world";
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_bidi_face(latin.ptr, @intCast(latin.len), 0, 0));
        const heb = "שלום עולם";
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_bidi_face(heb.ptr, @intCast(heb.len), 0, 0));
        const arb = "مرحبا بالعالم";
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_bidi_face(arb.ptr, @intCast(arb.len), 0, 0));
        // Headings substitute through the same serif face; mono through its own.
        try t.expectEqual(@as(c_int, 1), bridge.platform_test_bidi_face(heb.ptr, @intCast(heb.len), 0, 1));
        try t.expectEqual(@as(c_int, 2), bridge.platform_test_bidi_face(heb.ptr, @intCast(heb.len), 1, 0));
        try t.expectEqual(@as(c_int, 0), bridge.platform_test_bidi_face(latin.ptr, @intCast(latin.len), 1, 0));
    }
}


test "settled scroll steps sync the platform mirror (scroll presents)" {
    // A synchronously-settling scroll (precise 1:1 snap, Reduce Motion)
    // produces no timer frames, so the tick/present path must sync the
    // platform mirror itself. The timer fire keys its single
    // invalidation on the mirror moving: without the sync it sees no
    // movement, invalidates nothing, and the scroll never presents
    // until some unrelated redraw (e.g. selection) shows the new offset.
    if (build_options.test_hooks) {
        const t = std.testing;
        const s_scroll = g_app.scroll_y;
        const s_max = g_app.max_scroll_y;
        const s_smooth = g_smooth;
        const s_pd = g_pending_dy;
        const s_pp = g_pending_precise;
        const s_ps = g_pending_scroll;
        const s_rm = g_reduce_motion;
        const s_mirror = bridge.platform_test_scroll_synced();
        defer {
            g_app.scroll_y = s_scroll;
            g_app.max_scroll_y = s_max;
            g_smooth = s_smooth;
            g_pending_dy = s_pd;
            g_pending_precise = s_pp;
            g_pending_scroll = s_ps;
            g_reduce_motion = s_rm;
            bridge.platform_sync_scroll(s_mirror);
        }
        g_app.max_scroll_y = 10000.0;
        g_app.scroll_y = 0.0;
        g_smooth = .{ .current = 0.0, .target = 0.0 };
        g_reduce_motion = false;
        bridge.platform_sync_scroll(0.0);
        // Precise 1:1 step, coalesced exactly like a trackpad event, then
        // one vsync tick: the step settles synchronously and the timer
        // parks (more == 0) -- the mirror must still advance.
        g_pending_dy = -40.0;
        g_pending_precise = true;
        g_pending_scroll = true;
        const more = onTick(8.0);
        try t.expectEqual(@as(c_int, 0), more);
        try t.expectEqual(@as(f32, 40.0), g_app.scroll_y);
        try t.expectEqual(@as(f32, 40.0), bridge.platform_test_scroll_synced());
        // Reduce Motion snap path (no tick involved): same guarantee.
        g_app.scroll_y = 0.0;
        g_smooth = .{ .current = 0.0, .target = 0.0 };
        bridge.platform_sync_scroll(0.0);
        g_app.scroll_y = 80.0;
        presentSettledScroll(0.0);
        try t.expectEqual(@as(f32, 80.0), bridge.platform_test_scroll_synced());
    }
}

test "WIN32_FILE_ATTRIBUTE_DATA ABI size is exactly 36 bytes" {
    try std.testing.expectEqual(@as(usize, 36), @sizeOf(WIN32_FILE_ATTRIBUTE_DATA));
    try std.testing.expectEqual(@as(usize, 28), @offsetOf(WIN32_FILE_ATTRIBUTE_DATA, "nFileSizeHigh"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(WIN32_FILE_ATTRIBUTE_DATA, "nFileSizeLow"));
}

test "onLink external scheme allowlist: http(s) and mailto only" {
    try std.testing.expect(isAllowedExternalUrl("http://example.com"));
    try std.testing.expect(isAllowedExternalUrl("https://example.com/a?b=1"));
    try std.testing.expect(isAllowedExternalUrl("HTTP://EXAMPLE.COM/"));
    try std.testing.expect(isAllowedExternalUrl("HTTPS://example.com"));
    try std.testing.expect(isAllowedExternalUrl("mailto:user@example.com"));
    try std.testing.expect(isAllowedExternalUrl("MAILTO:user@example.com"));
    try std.testing.expect(!isAllowedExternalUrl("file:///etc/passwd"));
    try std.testing.expect(!isAllowedExternalUrl("javascript:alert(1)"));
    try std.testing.expect(!isAllowedExternalUrl("ftp://example.com/file"));
    try std.testing.expect(!isAllowedExternalUrl("cmd:/c calc"));
    try std.testing.expect(!isAllowedExternalUrl("\\\\server\\share\\file.exe"));
    try std.testing.expect(!isAllowedExternalUrl("image.png"));
    try std.testing.expect(!isAllowedExternalUrl(""));
}

test "plugin dedup: identical concurrent fences piggyback and propagate outcome" {
    const t = std.testing;
    const s_jobs = g_plugin_jobs;
    const s_count = g_plugin_count;
    const s_launched = g_plugin_launched;
    const s_inflight = g_plugin_inflight;
    const s_probe = g_plugin_probe;
    defer {
        g_plugin_jobs = s_jobs;
        g_plugin_count = s_count;
        g_plugin_launched = s_launched;
        g_plugin_inflight = s_inflight;
        g_plugin_probe = s_probe;
    }

    const r = @intFromEnum(plugin_cache.Renderer.mermaid);
    g_plugin_probe[r] = true;
    g_plugin_count = 6;
    g_plugin_launched = [_]bool{false} ** plugin_cache.MAX_PLUGIN_JOBS;
    g_plugin_inflight = 1;

    // Slot 0: already launched & rendering; Slot 1: queued duplicate -> must piggyback.
    g_plugin_jobs[0] = .{ .fence_line = 0, .renderer = .mermaid, .hash = 0x1111, .state = .rendering };
    g_plugin_launched[0] = true;
    g_plugin_jobs[1] = .{ .fence_line = 5, .renderer = .mermaid, .hash = 0x1111, .state = .queued };
    // Slot 2: already ready; Slot 3: queued duplicate -> must copy .ready directly.
    g_plugin_jobs[2] = .{ .fence_line = 10, .renderer = .mermaid, .hash = 0x2222, .state = .ready };
    g_plugin_jobs[3] = .{ .fence_line = 15, .renderer = .mermaid, .hash = 0x2222, .state = .queued };
    // Slot 4: already failed; Slot 5: queued duplicate -> must copy .failed directly.
    g_plugin_jobs[4] = .{ .fence_line = 20, .renderer = .mermaid, .hash = 0x3333, .state = .failed };
    g_plugin_jobs[5] = .{ .fence_line = 25, .renderer = .mermaid, .hash = 0x3333, .state = .queued };

    pluginLaunchQueued();

    try t.expectEqual(plugin_cache.JobState.rendering, g_plugin_jobs[1].state);
    try t.expect(!g_plugin_launched[1]);
    try t.expectEqual(@as(u8, 1), g_plugin_inflight);
    try t.expectEqual(plugin_cache.JobState.ready, g_plugin_jobs[3].state);
    try t.expect(!g_plugin_launched[3]);
    try t.expectEqual(plugin_cache.JobState.failed, g_plugin_jobs[5].state);
    try t.expect(!g_plugin_launched[5]);

    // Resolving slot 0 to .ready propagates to unlaunched sibling slot 1.
    g_plugin_launched[0] = false;
    g_plugin_jobs[0].state = .ready;
    pluginPropagateSiblings(0, .ready);
    try t.expectEqual(plugin_cache.JobState.ready, g_plugin_jobs[1].state);
}
