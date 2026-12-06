#import <Cocoa/Cocoa.h>
#import <CoreText/CoreText.h>
// Carbon edge (#390): IsSecureEventInputEnabled arrives via dlopen, never a
// link edge — see secure_input_active() below. build.zig links no Carbon.
#import <dispatch/dispatch.h> // vnode watcher (libSystem, no new framework)
#include <fcntl.h> // O_EVTONLY for the watcher (libSystem)
#include <spawn.h> // posix_spawnp: no NSTask/threads/timers (audit-safe)
#include <sys/wait.h> // waitpid/WNOHANG/WIFEXITED for the reap drain
#include <sys/stat.h> // outfile validation (exists + nonzero + mtime)
#include <time.h> // start stamp for the mtime check
#include <unistd.h> // access/unlink
#include <dlfcn.h> // dlopen/dlsym for the Carbon-free secure-input gate
#include <crt_externs.h> // _NSGetEnviron: children inherit our environment
#include "platform.h"

static PlatformCallbacks g_callbacks = {0};
static NSWindow* g_window = nil;
static NSView*   g_main_view = nil;   // set in platform_init for async image → setNeedsDisplay
static CGContextRef g_current_cg_context = NULL;
static float g_scroll_y = 0.0f;
// Rubber-band overshoot (#31): visual translate, positive = content down.
static float g_overshoot = 0.0f;
static NSPoint g_mouse_pos = {-9999.0f, -9999.0f};

// Ambient scrollbar drag model (mirrors scrollbarThumbY/scrollbarScrollFromY
// in src/layout/viewport.zig: same 40px thumb, same travel mapping).
// The visual stays a 2px filament; the grab strip is 12px wide.
#define SCROLLBAR_THUMB_H 40.0f
#define SCROLLBAR_HIT_W 12.0f
static float g_max_scroll_y = 0.0f;
static float g_view_h = 0.0f;
static BOOL g_scrollbar_dragging = NO;
static float g_scrollbar_grab_delta = 0.0f;

// Forward declarations: used by ReadView mouse methods above their definitions.
static float scrollbar_thumb_y(void);
static BOOL scrollbar_hit(NSPoint view_pt, float view_w);
static void scrollbar_drag_to(float y);
static void mark_link_visited(const char* url);
// Uncached font resolver (issue #388): defined below get_font_for_style;
// declared here so the font cache's miss path sees a static prototype.
static NSFont* font_resolve_uncached(float font_size, int is_bold, int is_italic, int is_mono, int is_heading);

// Idle policy (mirrors src/platform/idle.zig): mouse motion alone never
// redraws. Only a hover-state transition re-arms a draw. The last hover
// state is cached here so mouseMoved can compare instead of redrawing.
static BOOL g_last_link_hover = NO;
static BOOL g_last_code_btn_hover = NO;
// Last installed cursor shape (#389 GPU): cursor setters are skipped unless
// the shape actually flips, so steady-hover motion does zero cursor work.
static NSCursor* g_last_cursor = nil;
// Invalidate the view-space boxes of every text record whose URL hashes to
// old_hash or new_hash (one side is zero when the pointer entered/left all
// links). Called on a link-highlight flip so the redraw is record-precise
// instead of full-view. Forward-declared: text records live below.
static void hover_invalidate_link_runs(uint64_t old_hash, uint64_t new_hash);
// Monotonic draw pass counter. GIF records stamp it when actually painted;
// a frame tick whose stamp is stale means the image left the viewport, so
// the animation chain parks instead of waking the loop.
static unsigned long g_draw_seq = 0;
#ifdef READ_ANIMATED_GIF
static BOOL gif_window_visible(void); // defined with the image cache below
#endif
static void apply_native_tabbing(NSWindow* w); // defined at end-of-file
static int appearance_is_dark(NSAppearance* a); // defined at end-of-file
static void apply_window_appearance(BOOL dark); // defined at end-of-file
static int g_synced_theme_dark; // tentative: real init (-1) at end-of-file
// Continuous link underline (#101): state lives with the underline code
// below; tentative definitions here merge with the real ones (same
// pattern as the outline picker decls above). Hover identity is the
// FNV-1a URL hash (zero = none): one word, no buffers, same no-false-hit
// rationale as the visited-link ring below.
static uint64_t g_hover_link_hash;
typedef struct {
    uint64_t hash;
    float y;
    float x_end;
    float font_size;
    BOOL hovered;
    BOOL valid;
} LinkUlState;
static LinkUlState g_last_ul;
static uint64_t link_url_hash(const char* url, int url_len);
static inline BOOL link_run_hovered(float x, float y, float w, float h);
static float link_underline_track(const char* url, int url_len, float x, float y, float w, float font_size, BOOL hovered);
static BOOL read_url_is_markdown(NSURL* u); // defined at end-of-file (#43)
static void read_open_file_url(NSURL* u); // defined at end-of-file (#43)
static NSURL* read_drop_url(id sender); // defined at end-of-file (#43)
static int image_url_is_remote(NSString* s); // defined at end-of-file
static NSURLSession* image_session(void); // defined at end-of-file
static int image_path_exists_joined(const char* dir, NSString* rel); // ditto
// Heading outline picker (#48): C core at end-of-file. Trivial wrappers
// are inlined into the delegate methods below (a call costs more than the
// body here); tentative definitions merge with the real ones at EOF.
static int g_outline_row_count;
static NSSearchField* g_outline_search;
static NSTableView* g_outline_table;
// Find bar (#42): panel core lives at end-of-file (SIZE NOTE); tentative
// definitions merge with the real ones.
static NSPanel* g_find_panel;
static NSTextField* g_find_field;
static NSTextField* g_find_label;
static BOOL g_find_had_query;
static void read_find_show(void);
static void read_find_close(void);
static NSString* outline_display_string(NSInteger row);
static int outline_rebuild(NSString* filter);
static void outline_jump(void);

typedef struct {
    float x;
    float doc_y; // Document Y (y + g_scroll_y)
    float w;
    float h;
    float font_size;
    int is_bold;
    int is_italic;
    int is_mono;
    int is_heading;
    char text[512];
    int len;
    char link_url[256];
    int link_url_len; // cached byte length (issue #385: hash without strlen)
    int line_index;
} QuadTextRecord;

#define MAX_QUAD_RECORDS 2048 // #387 safe subset: 2048 records x ~812 B
// ~= 1.7 MB (was 16384 x ~812 B ~= 13.3 MB); MAX_COMMANDS in main.zig is
// 2048 and realistic runs/frame are dozens. Viewport draws are bounded by
// commands, so selection/hover records saturate long before this cap.
static QuadTextRecord g_text_records[MAX_QUAD_RECORDS];
static int g_text_record_count = 0;

#define MAX_CODE_BLOCKS 64
typedef struct {
    float x, y, w, h;
    // Borrowed source slice (issue #388): the mmap/doc bytes are stable for
    // the document's lifetime, so the Copy button reads ptr[0..len] with no
    // 8 KiB copy per block per frame. Cleared with the per-frame record
    // reset; readers must use it within the frame (same rule as QuadText).
    const char* text;
    int len;
} CodeBlockRecord;

static CodeBlockRecord g_code_blocks[MAX_CODE_BLOCKS];
static int g_code_block_count = 0;
static int g_copied_block_idx = -1;
static double g_copied_timestamp = 0;

typedef struct {
    int id;
    float x, y, w, h;
    float max_scroll_x;
    // #314: live per-frame offset, pushed by Zig on every draw.
    float scroll_x;
} ScrollableBlockRecord;

#define MAX_SCROLLABLE_BLOCKS 128
static ScrollableBlockRecord g_scrollable_blocks[MAX_SCROLLABLE_BLOCKS];
static int g_scrollable_block_count = 0;

// Invalidate the view-space boxes of every text record whose URL hashes to
// old_hash or new_hash (#389 GPU: record-precise link-hover damage instead
// of a full redraw). Records are defined below; the body lives with them.
static void hover_invalidate_link_runs(uint64_t old_hash, uint64_t new_hash);

static BOOL g_has_selection = NO;
static int g_selection_mode = 0; // 0 = none, 1 = range, 2 = word, 3 = line, 4 = all
static NSPoint g_select_start = {0, 0}; // Stored in document coordinates
static NSPoint g_select_end = {0, 0};   // Stored in document coordinates
static NSPoint g_select_anchor = {0, 0}; // Fixed end for word/line drag extension
// #314: y was always true document space, but x was view-x-at-capture while
// records rebuild in view-x-now, so h-scrolling a code/table block left the
// highlight (and copy) behind. Endpoints are now true document x (view +
// owning block's offset at capture); readers map back to view space with
// the owning block's LIVE offset, resolved per read from the document
// point, so no capture-time block state can go stale across frames.
static BOOL g_select_all = NO;

// #314: scrollable block whose container frame holds a VIEW point, or -1
// (same convention as the wheel-hover lookup: the draw space is viewport-
// relative; records add g_scroll_y to reach document y). Container frames
// never scroll horizontally, so the raw view point is exact.
static int scroll_block_at_point(float x, float y) {
    for (int i = 0; i < g_scrollable_block_count; i++) {
        ScrollableBlockRecord* b = &g_scrollable_blocks[i];
        if (x >= b->x && x <= b->x + b->w && y >= b->y && y <= b->y + b->h) return b->id;
    }
    return -1;
}

// #314: scrollable block owning a DOCUMENT point, or -1. The container's
// document frame is its view frame shifted by (+live offset, +g_scroll_y);
// the lookup band covers every legal offset (0..max), and the y band
// (blocks are stacked, y-unambiguous) is the primary key. Reads resolve
// the owner live, so a scrolled-then-vertically-culled block simply
// reports unknown.
static int scroll_block_at_doc(float doc_x, float doc_y) {
    for (int i = 0; i < g_scrollable_block_count; i++) {
        ScrollableBlockRecord* b = &g_scrollable_blocks[i];
        float top = b->y + g_scroll_y;
        if (doc_y < top || doc_y > top + b->h) continue;
        if (doc_x >= b->x - 1.0f && doc_x <= b->x + b->w + 2.0f * b->max_scroll_x + 1.0f) return b->id;
    }
    return -1;
}

// #314: live horizontal offset for a block id. *known distinguishes a
// registered-at-zero block from an unregistered (vertically culled) one:
// unknown blocks must not silently shift coordinates.
static float scroll_block_offset(int id, BOOL* known) {
    if (id >= 0) {
        for (int i = 0; i < g_scrollable_block_count; i++) {
            if (g_scrollable_blocks[i].id == id) {
                if (known) *known = YES;
                return g_scrollable_blocks[i].scroll_x;
            }
        }
    }
    if (known) *known = (id < 0) ? YES : NO;
    return 0.0f;
}

// #314: view-space x for a document-space selection endpoint. Unknown
// owners (culled blocks, body text) map to offset 0, which is exact in
// both cases: body text never shifts, and a culled block's rows have no
// records, so paint/copy loops over the endpoint's rows are no-ops. Only
// damage needs the known flag (a wrong box under-invalidates -> residue).
static float scroll_doc_to_view(float doc_x, float doc_y, BOOL* known) {
    return doc_x - scroll_block_offset(scroll_block_at_doc(doc_x, doc_y), known);
}

// ---------------------------------------------------------------------------
// Damage tracking (dirty rectangles): submit only the changed region to the
// OS compositor. Full-screen redraw happens only when every pixel may have
// changed (resize, scroll, theme toggle).
// ---------------------------------------------------------------------------
static NSRect g_pending_dirty = {{0, 0}, {0, 0}};
static BOOL g_pending_dirty_valid = NO;
static int g_hovered_code_btn = -1;

static NSView* damage_target_view(void) {
    if (g_main_view) return g_main_view;
    if (g_window) return [g_window contentView];
    return nil;
}

static void invalidate_rect(NSRect r) {
    if (NSIsEmptyRect(r)) return;
    NSView* v = damage_target_view();
    if (v) [v setNeedsDisplayInRect:r];
}

static NSRect union_rect(NSRect a, NSRect b) {
    if (NSIsEmptyRect(a)) return b;
    if (NSIsEmptyRect(b)) return a;
    return NSUnionRect(a, b);
}

#ifdef TEST_HOOKS
// Live flicker/damage instrumentation. Enabled by the presence of the file
// /tmp/read-draw-on (a file flag, so it survives `open` launches where
// environment variables do not propagate). Appends one k=v line per draw
// and per draw-scheduling event to /tmp/read-draw.log, fflush'd per line.
// `touch /tmp/read-draw-on`, scroll, `rm` it to stop. Ship builds compile
// every DBGLOG below to an empty statement: zero bytes, zero cost.
#include <time.h>
static FILE* dbg_log_file(void) {
    static FILE* f = NULL;
    static int checked = 0;
    if (!checked) {
        checked = 1;
        if ([[NSFileManager defaultManager] fileExistsAtPath:@"/tmp/read-draw-on"])
            f = fopen("/tmp/read-draw.log", "a");
    }
    return f;
}
static uint64_t dbg_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
// Wall-clock ms since first call: lets offline analysis separate draw cost
// (DRAW us=) from queueing stalls (gaps between consecutive t=). A blackout
// with healthy us= values shows up as a t= gap, not a slow draw.
static unsigned long long dbg_t_ms(void) {
    static uint64_t t0 = 0;
    uint64_t now = dbg_now_ns();
    if (!t0) t0 = now;
    return (unsigned long long)((now - t0) / 1000000ull);
}
static const char* dbg_base(const char* url) {
    if (!url) return "-";
    const char* s = strrchr(url, '/');
    return s ? s + 1 : url;
}
#define DBGLOG(fmt, ...) do { FILE* _f = dbg_log_file(); if (_f) { fprintf(_f, fmt "\n", ##__VA_ARGS__); fflush(_f); } } while (0)
static unsigned long g_test_image_draws; // defined with the test hooks below
#else
#define DBGLOG(fmt, ...) do {} while (0)
#endif

// Current selection bounds in VIEW coordinates, expanded by pad.
// This is the exact damage box for cursor/selection changes.
static NSRect selection_bounds_expanded(float pad) {
    if (g_select_all) {
        NSView* v = damage_target_view();
        if (!v) return NSZeroRect;
        return NSInsetRect([v bounds], -pad, -pad);
    }
    if (!g_has_selection) return NSZeroRect;
    // #314: endpoints are document x; damage is view space. An endpoint
    // whose block is vertically culled (unregistered) falls back to a
    // full-width box: safe over-invalidation, never residue.
    BOOL k1 = NO, k2 = NO;
    float s1v = scroll_doc_to_view(g_select_start.x, g_select_start.y, &k1);
    float s2v = scroll_doc_to_view(g_select_end.x, g_select_end.y, &k2);
    float x1, x2;
    if (!k1 || !k2) { x1 = -1e4f; x2 = 1e4f; } else { x1 = fminf(s1v, s2v); x2 = fmaxf(s1v, s2v); }
    float y1 = fminf(g_select_start.y, g_select_end.y) - g_scroll_y;
    float y2 = fmaxf(g_select_start.y, g_select_end.y) - g_scroll_y;
    // Vertical pad covers a full max-height record (46px, measured) past an
    // endpoint inside the highlight's +-4px line-inclusion band.
    float ypad = pad + 32.0f;
    // Integral pixels: a fractional clip edge repaints glyph AA pixels at
    // partial coverage over identical pixels (src-over is not idempotent),
    // leaving 1px seams (2026-09 drag shimmer). Round out once here so every
    // consumer (invalidate, Zig cull, headless parity) agrees.
    if ((x2 - x1) > 2.0f || (y2 - y1) > 2.0f) {
        // Any extended selection paints intermediate rows edge-to-edge, far
        // outside the endpoint x-range (a y-span test cannot tell same-line
        // from adjacent-line drags). Only a collapsed caret keeps a tight
        // box. Regression (2026-09): stale highlight fringe / residue.
        NSView* v = damage_target_view();
        float vw = v ? (float)[v bounds].size.width : 1200.0f;
        float qx = floorf(-pad), qy = floorf(y1 - ypad);
        return NSMakeRect(qx, qy, ceilf(vw + pad) - qx, ceilf(y2 + ypad) - qy);
    }
    float tx = x1 - pad, ty = y1 - ypad;
    float qx = floorf(tx), qy = floorf(ty);
    return NSMakeRect(qx, qy, ceilf(x2 + pad) - qx, ceilf(y2 + ypad) - qy);
}

static NSRect copy_button_rect_for_block(CodeBlockRecord* b) {
    return NSMakeRect(b->x + b->w - 64.0f - 8.0f, b->y + 8.0f, 64.0f, 24.0f);
}

// Damage rect for the hover button. The 1px stroke is centered on the
// pill edge, so 0.5px of ink plus antialiasing fall OUTSIDE the button
// rect; invalidating the exact rect leaves a 1px ghost outline when the
// button disappears (and drops the fringe when it appears). 2px covers
// every fractional alignment at 1x and 2x. Hit-testing keeps the exact
// rect above.
static NSRect copy_button_damage_rect(CodeBlockRecord* b) {
    return NSInsetRect(copy_button_rect_for_block(b), -2.0f, -2.0f);
}

// Record-precise link-hover damage (#389 GPU): the underline/highlight
// flip repaints only the runs of the old + new hovered URLs (view-space
// boxes from the live text records), never the full view. A zero hash
// matches nothing (no URL hashes to zero in practice — same rationale as
// the visited-link ring). Boxes are padded 2px to cover the underline
// rule + antialiasing fringe.
static void hover_invalidate_link_runs(uint64_t old_hash, uint64_t new_hash) {
    if (old_hash == 0 && new_hash == 0) return;
    BOOL any = NO;
    for (int i = 0; i < g_text_record_count; i++) {
        QuadTextRecord* rec = &g_text_records[i];
        if (rec->link_url[0] == '\0') continue;
        uint64_t h = link_url_hash(rec->link_url, (int)strlen(rec->link_url));
        if (h != old_hash && h != new_hash) continue;
        float view_y = rec->doc_y - g_scroll_y;
        invalidate_rect(NSMakeRect(rec->x - 2.0f, view_y - 2.0f, rec->w + 4.0f, rec->h + 4.0f));
        any = YES;
    }
    // Defensive: a hovered URL with no live records (vertically culled
    // mid-frame) still needs its old pixels cleared — one full redraw.
    if (!any) {
        NSView* v = damage_target_view();
        if (v) [v setNeedsDisplay:YES];
    }
}

static void paint_copy_button(CGContextRef ctx);

// Font-name diet (#391 __TEXT): helpers defined at end-of-file per the SIZE
// NOTE; forward declarations so font_resolve_uncached (declared near the
// top, defined below get_font_for_style) can call them.
static NSFont* diet_body_font(float size, int is_bold, int is_italic);
static NSFont* diet_heading_font(float size, int is_bold);
static NSFont* diet_mono_font(float size, int unused);
// RTL/BiDi slot-fit helpers (defined at end-of-file per SIZE NOTE).
static int run_has_rtl(const char* text, int len);
static float rtl_fit_scale(const char* text, int len, float raw_w, float font_size,
                           int is_bold, int is_italic, int is_mono, int is_heading);

static void register_app_fonts(void) {
    static BOOL registered = NO;
    if (registered) return;
    registered = YES;

    // Fast path (2026-09: parsing the 5 bundled TTFs costs ~20 ms on the
    // first-paint critical path): if the families already resolve — user
    // installed fonts, managed lab image — skip file registration entirely.
    // One sentinel probe per process; a miss falls through to the file
    // loop below exactly as before.
    if ([NSFont fontWithName:@"IBMPlexSerif-Regular" size:12.0]) return;

    // Launch economy (#390): the loop below stats + parses file URLs. The
    // bundle carries them under Contents/Resources/Fonts (see
    // scripts/make_app_bundle.sh), so resolve bundle-relative FIRST and
    // register only paths that exist — one lookup, no source-relative
    // misses. A bare `read` binary beside the source tree keeps the old
    // source-relative names as fallback (dev). The bundle never ships the
    // top-level assets/ tree, so ship pays zero failed stats here.
    NSBundle* bundle = [NSBundle mainBundle];
    NSURL* fontsDir = bundle ? [bundle URLForResource:@"Fonts" withExtension:nil] : nil;
    NSArray* names = @[
        @"IBMPlexSerif-Regular.ttf",
        @"IBMPlexSerif-Bold.ttf",
        @"IBMPlexSerif-Italic.ttf",
        @"SpaceGrotesk.ttf",
        @"JetBrainsMono.ttf",
    ];

    for (NSString* name in names) {
        if (fontsDir) {
            NSURL* url = [fontsDir URLByAppendingPathComponent:name];
            if (url && [[NSFileManager defaultManager] fileExistsAtPath:[url path]]) {
                CFErrorRef err = NULL;
                CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
                continue;
            }
        }
        // Dev fallback: source-relative (never present in the bundle).
        NSString* relPath = [@"assets/fonts/" stringByAppendingString:name];
        NSURL* url = [NSURL fileURLWithPath:relPath];
        if ([[NSFileManager defaultManager] fileExistsAtPath:[url path]]) {
            CFErrorRef err = NULL;
            CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
        }
    }
}

static NSFont* get_font_for_style(float font_size, int is_bold, int is_italic, int is_mono, int is_heading) {
    // Resolved-font cache (issue #388): NSFont lookups allocate + hit the
    // font registry per shape miss; ~8 live (family x size) entries cover
    // the steady state, keyed by style bits + quantized size. Direct-mapped
    // (collision = evict); ARC retains the NSFont* on insert, releases the
    // evicted entry. Zero per-hit allocation.
    register_app_fonts();
    #define FONT_CACHE_CAP 8
    typedef struct { uint32_t key; float size; NSFont* font; uint8_t occupied; } FontEntry;
    static FontEntry s_font_cache[FONT_CACHE_CAP]; // BSS: no binary cost
    uint32_t fstyle = ((uint32_t)(is_bold ? 1 : 0)) | ((uint32_t)(is_italic ? 2 : 0)) |
                      ((uint32_t)(is_mono ? 4 : 0)) | ((uint32_t)(is_heading ? 8 : 0));
    // Quantize to 0.25pt: body/heading/code sizes are exact multiples, and
    // sub-quarter sizes never occur (effectiveBase steps are integral).
    uint32_t qsize = (uint32_t)(font_size * 4.0f + 0.5f);
    uint32_t fkey = (fstyle << 20) ^ (qsize & 0xFFFFF);
    FontEntry* fe = &s_font_cache[fkey % FONT_CACHE_CAP];
    if (fe->occupied && fe->key == fkey && fe->size == font_size && fe->font) return fe->font;
    NSFont* resolved = font_resolve_uncached(font_size, is_bold, is_italic, is_mono, is_heading);
    if (resolved) {
        if (fe->occupied && fe->font) CFRelease((__bridge CFTypeRef)fe->font);
        fe->key = fkey;
        fe->size = font_size;
        fe->font = resolved;
    }
    return resolved;
}

// Uncached resolver: the registry walk above, one call per font-cache miss.
static NSFont* font_resolve_uncached(float font_size, int is_bold, int is_italic, int is_mono, int is_heading) {
    // Diet (issue #391 __TEXT): PostScript-name literals are the long
    // pole (~15 sites: "IBMPlexSerif-BoldItalic" etc. plus the Georgia
    // rung). The bundled faces' FAMILY names ("IBM Plex Serif",
    // "Space Grotesk", "JetBrains Mono") are short prefixes of those
    // literals, and NSFontManager:fontWithFamily:traits:weight:size:
    // resolves the style from traits — so one family literal covers all
    // four body styles, one the headings, one the mono face. Lookup
    // order and fallbacks are unchanged: bundled PostScript name first
    // (exact face, byte-identical pixels), then the family+traits
    // resolution, then the legacy system fallbacks. The three helpers
    // live at end-of-file per the SIZE NOTE (see prime_frame_decode).
    if (is_mono) {
        NSFont* f = [NSFont fontWithName:@"JetBrainsMono-Regular" size:font_size];
        if (!f) f = diet_mono_font(font_size, 0);
        if (!f) f = [NSFont fontWithName:@"Menlo" size:font_size];
        if (!f) f = [NSFont userFixedPitchFontOfSize:font_size];
        return f;
    }
    if (is_heading) {
        NSFont* f = nil;
        if (is_bold) {
            f = [NSFont fontWithName:@"SpaceGrotesk-Light_Bold" size:font_size];
            if (!f) f = [NSFont fontWithName:@"SpaceGrotesk-Bold" size:font_size];
        }
        if (!f) f = diet_heading_font(font_size, is_bold);
        if (!f) f = [NSFont boldSystemFontOfSize:font_size];
        return f;
    }
    // Body text: IBM Plex Serif
    NSFont* f = nil;
    if (is_bold && is_italic) {
        f = [NSFont fontWithName:@"IBMPlexSerif-BoldItalic" size:font_size];
        if (!f) {
            // Synthesize bold-italic by shearing IBMPlexSerif-Bold so advance
            // widths match SERIF_FONT_BOLD_WIDTHS exactly (no word-space collapse).
            NSFont* bold = [NSFont fontWithName:@"IBMPlexSerif-Bold" size:font_size];
            if (bold) {
                CGAffineTransform oblique = CGAffineTransformMake(1.0f, 0.0f, 0.21f, 1.0f, 0.0f, 0.0f);
                CTFontRef ct = CTFontCreateCopyWithAttributes((__bridge CTFontRef)bold, (CGFloat)font_size, &oblique, NULL);
                if (ct) f = (__bridge_transfer NSFont*)ct;
            }
        }
    } else if (is_bold) {
        f = [NSFont fontWithName:@"IBMPlexSerif-Bold" size:font_size];
    } else if (is_italic) {
        f = [NSFont fontWithName:@"IBMPlexSerif-Italic" size:font_size];
    } else {
        f = [NSFont fontWithName:@"IBMPlexSerif-Regular" size:font_size];
    }
    if (!f) f = diet_body_font(font_size, is_bold, is_italic);
    if (!f) {
        f = is_bold ? [NSFont boldSystemFontOfSize:font_size] : [NSFont systemFontOfSize:font_size];
    }
    return f;
}

// ---------------------------------------------------------------------------
// Shaping economy: word-level shaped-run cache + packed atlas.
//
// Contract (mirrored by src/platform/glyph_cache.zig, which pins it in
// cross-platform tests): runs are keyed by (FNV-1a of text bytes + style),
// held in a direct-mapped table (collision = evict), and rasterized ONCE
// into a single packed atlas (shelf packing, 2x supersampled coverage
// mask). Per-frame rendering is textured quads only — ClipToMask + FillRect
// from the atlas, composited by the GPU — with no CTLineCreate, no
// NSAttributedString, and no per-pixel CPU work on the steady path.
// Steady-state hot path performs zero allocations: table + atlas live in
// static storage / one malloc-at-startup pixel buffer.
// ---------------------------------------------------------------------------

// 4096 direct-mapped slots (BSS: no binary cost). 1024 collided constantly
// once ~500 runs were resident, evicting shaped lines mid-scroll and forcing
// re-shape + re-raster churn on every frame (2026-09 scroll-storm hunt).
#define SHAPE_CACHE_CAP 4096
// 4096px = 16 MiB coverage cache, lazy-allocated on the first text draw
// (#387: no image-only or empty doc pays the 16 MiB RSS). A 2048px atlas
// thrashed on ordinary files at 2x (flush + full re-raster storm every ~60
// scroll frames, 2026-09 blackout hunt); the live working set fits
// comfortably here. KEEP 4096: a resize needs macOS verification first.
#define ATLAS_PX 4096
#define RASTER_SCALE 2

typedef struct {
    uint64_t key;      // FNV-1a(text bytes, style, font size bits)
    int len;           // byte length (exact-match guard)
    char head[8];      // first bytes (cheap collision guard)
    CTLineRef line;    // retained shaped run, NULL when empty
    CGImageRef slice;  // retained no-copy view into g_atlas_img, made once
    float w, h;        // shaped advance incl. trailing space
    float ascent, descent;
    float scale_x;     // <= 1.0 horizontal fit for overflowing RTL runs
    short ax, ay, aw, ah; // atlas UV rect in device px (aw==0 => not rasterized)
    uint8_t occupied;
} ShapedEntry;

static ShapedEntry g_shape_cache[SHAPE_CACHE_CAP]; // BSS: no binary cost
static unsigned char* g_atlas_px = NULL;  // one 16 MiB buffer, lazy on first text draw (#387)
static CGContextRef g_atlas_ctx = NULL;
// Single persistent atlas image: provider-backed LIVE view of g_atlas_px,
// created once — never copied, never rebuilt (verified live via probe:
// mutations of the pixel buffer are visible through the same image object).
static CGImageRef g_atlas_img = NULL;
static int g_atlas_x = 0, g_atlas_y = 0, g_atlas_shelf_h = 0;
// Destination backing scale for the current draw (2 on Retina, 1 headless or
// 1x displays). The atlas is rasterized at 2x, so slice blits are only
// pixel-exact when the destination scale matches; on 1x the cached CTLine
// draws directly (shaping still cached — the dominant win is kept).
// Regression (2026-09): unconditional blits downscaled 2x art into 1x
// destinations, softening edges vs the previous direct renderer.
static float g_output_scale = 2.0f;
static uint64_t g_shape_hits = 0, g_shape_misses = 0, g_atlas_flushes = 0;

static uint64_t shape_key(const char* text, int len, float font_size,
                          int is_bold, int is_italic, int is_mono, int is_heading) {
    uint64_t h = 0xcbf29ce484222325ULL;
    for (int i = 0; i < len; i++) {
        h ^= (unsigned char)text[i];
        h *= 0x100000001b3ULL;
    }
    uint32_t style = ((uint32_t)(is_bold ? 1 : 0))
                   | ((uint32_t)(is_italic ? 2 : 0))
                   | ((uint32_t)(is_mono ? 4 : 0))
                   | ((uint32_t)(is_heading ? 8 : 0));
    uint32_t fbits = 0;
    memcpy(&fbits, &font_size, 4);
    uint64_t tail = ((uint64_t)style << 32) | fbits;
    for (int i = 0; i < 8; i++) {
        h ^= (unsigned char)(tail >> (i * 8));
        h *= 0x100000001b3ULL;
    }
    return h;
}

// Shelf-pack `pw x ph` device px into the atlas. Returns 1 on success.
static int atlas_alloc(int pw, int ph, short* out_x, short* out_y) {
    if (pw <= 0 || ph <= 0 || pw > ATLAS_PX || ph > ATLAS_PX) return 0;
    if (g_atlas_x + pw > ATLAS_PX) {
        g_atlas_y += g_atlas_shelf_h;
        g_atlas_x = 0;
        g_atlas_shelf_h = 0;
    }
    if (g_atlas_y + ph > ATLAS_PX) return 0;
    *out_x = (short)g_atlas_x;
    *out_y = (short)g_atlas_y;
    g_atlas_x += pw;
    if (ph > g_atlas_shelf_h) g_atlas_shelf_h = ph;
    return 1;
}

// Drop a cached entry's raster state (used on eviction and image rebuild).
static void shape_drop_raster(ShapedEntry* e) {
    if (e->slice) {
        CGImageRelease(e->slice);
        e->slice = NULL;
    }
    e->aw = 0;
    e->ah = 0;
}

// Math formula slices (issue #355) view the same atlas pixels, so the
// flush drops them too — defined in macos_zatex.m (or its stub twin),
// forward declared here to keep the hook at the flush site.
void zatex_drop_math_rasters(void);
// Generational flush: wipe pixels, reset cursor, keep shaped lines cached
// (they re-rasterize lazily via the aw==0 sentinel).
static void atlas_flush(void) {
    if (g_atlas_px) memset(g_atlas_px, 0, (size_t)ATLAS_PX * ATLAS_PX);
    g_atlas_x = g_atlas_y = g_atlas_shelf_h = 0;
    for (int i = 0; i < SHAPE_CACHE_CAP; i++) shape_drop_raster(&g_shape_cache[i]);
    zatex_drop_math_rasters();
    g_atlas_flushes++;
#ifdef TEST_HOOKS
    DBGLOG("EV atlas_flush t=%llu n=%llu", dbg_t_ms(), (unsigned long long)g_atlas_flushes);
#endif
}

static void atlas_ensure(void) {
    if (g_atlas_ctx) return;
    g_atlas_px = (unsigned char*)calloc((size_t)ATLAS_PX * ATLAS_PX, 1);
    if (!g_atlas_px) return;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
    g_atlas_ctx = CGBitmapContextCreate(g_atlas_px, ATLAS_PX, ATLAS_PX, 8,
                                        ATLAS_PX, cs,
                                        (CGBitmapInfo)kCGImageAlphaNone);
    // Crisp masks: the coverage edges baked here are the sharpest the blit
    // path can ever show, so rasterize with full hinted smoothing on.
    // (Probed explicit subpixel-positioning flags here: byte-identical
    // output, they are already the default. Keep this minimal.)
    CGContextSetShouldAntialias(g_atlas_ctx, true);
    CGContextSetShouldSmoothFonts(g_atlas_ctx, true);
    CGContextSetAllowsFontSmoothing(g_atlas_ctx, true);
    // Y-down so drawing uses the same orientation as the flipped view.
    CGContextTranslateCTM(g_atlas_ctx, 0, ATLAS_PX);
    CGContextScaleCTM(g_atlas_ctx, 1.0f, -1.0f);
    // Persistent live image over the same pixels: zero copies, ever.
    CGDataProviderRef prov = CGDataProviderCreateWithData(
        NULL, g_atlas_px, (size_t)ATLAS_PX * ATLAS_PX, NULL);
    if (prov) {
        g_atlas_img = CGImageCreate(ATLAS_PX, ATLAS_PX, 8, 8, ATLAS_PX, cs,
                                    (CGBitmapInfo)kCGImageAlphaNone, prov, NULL, false,
                                    kCGRenderingIntentDefault);
        CGDataProviderRelease(prov);
    }
    CGColorSpaceRelease(cs);
}

static void shape_rasterize_entry(ShapedEntry* e, NSFont* nsFont, NSString* str, float kern_pts);

// One shared attributed-line constructor for the three CTLine creation sites
// (shape miss, atlas rasterize, legacy draw): a single noinline copy keeps
// __TEXT small, and every line shares identical attribute construction.
// Standard ligatures are always on; `kern_pts` tightens display headings
// (issue #21: Space Grotesk at showcase sizes needs -0.015em tracking to
// kill the double-gap look — must match heading_tracking_em in viewport.zig).
static __attribute__((noinline)) CTLineRef ctline_with_font(NSString* str, NSFont* nsFont, CGColorRef fg, float kern_pts) {
    if (!str || !nsFont) return NULL;
    NSMutableDictionary* attrs = fg ? [@{
        (id)kCTFontAttributeName: nsFont,
        (id)kCTForegroundColorAttributeName: (__bridge id)fg,
    } mutableCopy] : [@{
        (id)kCTFontAttributeName: nsFont,
    } mutableCopy];
    attrs[(id)kCTLigatureAttributeName] = @1;
    if (kern_pts != 0.0f) attrs[(id)kCTKernAttributeName] = @(kern_pts);
    NSAttributedString* as = [[NSAttributedString alloc] initWithString:str attributes:attrs];
    if (!as) return NULL;
    return CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
}

// Heading tracking in points for a run at font_size. Zero for body text.
static inline float heading_kern_pts(float font_size, int is_heading) {
    return is_heading ? -0.015f * font_size : 0.0f;
}

// Chunked entry for long runs (issue #388): shapes the head piece (which
// carries the cached CTLine + metrics) then a chain of cached 448 B tail
// pieces linked through slice/aw (repurposed: slice==NULL + aw>0 marks a
// chunk link, never rasterized). Sizing sums advances; drawing walks the
// chain. Bounded: 8 links cover ~4 KiB; longer runs take the legacy path.
#define SHAPE_CHUNK_LEN 448
#define SHAPE_CHUNK_LINKS 8
typedef struct ShapeChunk { ShapedEntry* pieces[SHAPE_CHUNK_LINKS + 1]; int n; } ShapeChunk;

// Forward: the single-piece shaper below.
static ShapedEntry* shape_run_piece(const char* text, int len, float font_size,
                              int is_bold, int is_italic, int is_mono, int is_heading,
                              int rasterize);

// Chunk a long run into cacheable pieces; fills c, returns head or NULL.
// Every piece shapes through the normal cache (hits stay hits), so a long
// line costs one NSString per NEW piece and zero per frame thereafter.
static ShapedEntry* shape_run_chunked(const char* text, int len, float font_size,
                              int is_bold, int is_italic, int is_mono, int is_heading,
                              int rasterize) {
    static ShapeChunk s_chunk; // main thread only, like all shaping state
    ShapedEntry* head = shape_run_piece(text, SHAPE_CHUNK_LEN, font_size,
                                        is_bold, is_italic, is_mono, is_heading, rasterize);
    if (!head || !head->line) return NULL;
    s_chunk.pieces[0] = head;
    s_chunk.n = 1;
    int off = SHAPE_CHUNK_LEN;
    while (off < len && s_chunk.n <= SHAPE_CHUNK_LINKS) {
        int take = len - off > SHAPE_CHUNK_LEN ? SHAPE_CHUNK_LEN : len - off;
        ShapedEntry* p = shape_run_piece(text + off, take, font_size,
                                         is_bold, is_italic, is_mono, is_heading, rasterize);
        if (!p || !p->line) return NULL;
        s_chunk.pieces[s_chunk.n++] = p;
        off += take;
    }
    if (off < len) return NULL; // past the link budget: caller goes legacy
    // Sum advances into the head (draw walks s_chunk, sizing reads head).
    float w = 0, h = 0, asc = 0, desc = 0;
    for (int k = 0; k < s_chunk.n; k++) {
        w += s_chunk.pieces[k]->w;
        if (s_chunk.pieces[k]->h > h) h = s_chunk.pieces[k]->h;
        if (s_chunk.pieces[k]->ascent > asc) asc = s_chunk.pieces[k]->ascent;
        if (s_chunk.pieces[k]->descent > desc) desc = s_chunk.pieces[k]->descent;
    }
    head->w = w;
    head->h = h;
    head->ascent = asc;
    head->descent = desc;
    return head;
}

// Shape (or hit) one cacheable piece. Single-piece body shared by short
// runs (direct) and long runs (via the chunker above, one call per piece).
static ShapedEntry* shape_run_piece(const char* text, int len, float font_size,
                              int is_bold, int is_italic, int is_mono, int is_heading,
                              int rasterize) {
    uint64_t key = shape_key(text, len, font_size, is_bold, is_italic, is_mono, is_heading);
    ShapedEntry* e = &g_shape_cache[key % SHAPE_CACHE_CAP];
    if (e->occupied && e->key == key && e->len == len &&
        memcmp(e->head, text, len < 8 ? len : 8) == 0) {
        g_shape_hits++;
        if (rasterize && e->aw == 0 && e->line) {
            // Shaped earlier by the measure path; rasterize lazily now.
            NSString* rstr = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
            if (rstr) {
                NSFont* rfont = get_font_for_style(font_size, is_bold, is_italic, is_mono, is_heading);
                float rkern = run_has_rtl(text, len) ? 0.0f : heading_kern_pts(font_size, is_heading);
                shape_rasterize_entry(e, rfont, rstr, rkern);
            }
        }
        return e;
    }
    g_shape_misses++;

    NSString* str = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
    if (!str) return NULL;
    NSFont* nsFont = get_font_for_style(font_size, is_bold, is_italic, is_mono, is_heading);
    int is_rtl = run_has_rtl(text, len);
    float kern = is_rtl ? 0.0f : heading_kern_pts(font_size, is_heading);
    CTLineRef line = ctline_with_font(str, nsFont, NULL, kern);
    if (!line) return NULL;

    CGFloat ascent, descent, leading;
    double mw = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    double trailing = CTLineGetTrailingWhitespaceWidth(line);
    float raw_w = (float)(mw + trailing);
    float sx = is_rtl ? rtl_fit_scale(text, len, raw_w, font_size, is_bold, is_italic, is_mono, is_heading) : 1.0f;

    if (e->occupied) {
        if (e->line) CFRelease(e->line);
        shape_drop_raster(e);
    }
    e->key = key;
    e->len = len;
    memcpy(e->head, text, len < 8 ? len : 8);
    e->line = line; // retained by Create; cache owns it now
    e->w = raw_w * sx;
    e->h = (float)(ascent + descent);
    e->ascent = (float)ascent;
    e->descent = (float)descent;
    e->scale_x = sx;
    e->aw = 0;
    e->ah = 0;
    e->occupied = 1;

    if (rasterize) shape_rasterize_entry(e, nsFont, str, kern);
    return e;
}

// Shape (or hit) a run. Short runs shape one piece directly; long runs
// (>= 511 B) fan out through the chunker above so every byte stays cached
// instead of re-shaping every frame. NULL only for empty input or an
// over-budget long run (caller draws those via the legacy path).
static ShapedEntry* shape_run(const char* text, int len, float font_size,
                              int is_bold, int is_italic, int is_mono, int is_heading,
                              int rasterize) {
    if (!text || len <= 0) return NULL;
    if (len >= 511) return shape_run_chunked(text, len, font_size, is_bold, is_italic, is_mono, is_heading, rasterize);
    return shape_run_piece(text, len, font_size, is_bold, is_italic, is_mono, is_heading, rasterize);
}

// Rasterize an already-shaped entry into the atlas (idempotent).
static void shape_rasterize_entry(ShapedEntry* e, NSFont* nsFont, NSString* str, float kern_pts) {
    if (!e || !e->line || e->aw != 0) return;
    atlas_ensure();
    if (!g_atlas_ctx) return;

    int pw = (int)ceil(e->w * RASTER_SCALE);
    int ph = (int)ceil(e->h * RASTER_SCALE);
    if (pw <= 0 || ph <= 0) return;
    // Gutter the shelf cell by 1px per side: glyph ink can overhang its
    // typographic cell by a device pixel (zero-slack cells from integer
    // widths, italic/swash overhang, rounding), and an unguttered rasterize
    // stomps the neighboring live slice — a warm-cache-only divergence
    // (cold blits pre-spill, warm blits post-spill). Overhang now lands in
    // dead gutter space no slice ever maps; integer padding keeps the
    // baseline snap phase bit-identical, so masks are unchanged except for
    // the eliminated spill.
    short ax = 0, ay = 0;
    {
        short bx = 0, by = 0;
        if (!atlas_alloc(pw + 2, ph + 2, &bx, &by)) {
            atlas_flush();
            if (!atlas_alloc(pw + 2, ph + 2, &bx, &by)) return; // larger than atlas: caller draws direct
        }
        ax = bx + 1; ay = by + 1;
    }

    // White coverage mask, 2x supersampled for Retina-crisp blits.
    CTLineRef wline = ctline_with_font(str, nsFont, [NSColor whiteColor].CGColor, kern_pts);
    if (!wline) return;

    // NOTE: stored vertically mirrored: the per-frame ClipToMask blit in the
    // flipped view context maps image rows bottom-up, so a mirrored mask
    // blits upright (verified visually via /tmp/shape_probe renders).
    // Crisp masks: the baseline lands on an integer device row. A fractional
    // ascent leaves every coverage edge straddling two device rows, and that
    // softness is baked into the mask on every blit thereafter.
    float sx = (e->scale_x > 0.0f && e->scale_x < 1.0f) ? e->scale_x : 1.0f;
    CGContextSaveGState(g_atlas_ctx);
    CGContextTranslateCTM(g_atlas_ctx, ax, roundf(ay + (float)ph - e->ascent * RASTER_SCALE));
    CGContextScaleCTM(g_atlas_ctx, (float)RASTER_SCALE * sx, (float)RASTER_SCALE);
    CGContextSetTextPosition(g_atlas_ctx, 0, 0);
    CTLineDraw(wline, g_atlas_ctx);
    CGContextRestoreGState(g_atlas_ctx);
    CFRelease(wline);

    e->ax = ax;
    e->ay = ay;
    e->aw = (short)pw;
    e->ah = (short)ph;
    // Slice once: the atlas image is a live view, so it already sees the
    // pixels just drawn — no refresh, no copy, no per-frame allocation.
    if (g_atlas_img) {
        CGRect src = CGRectMake(ax, ay, pw, ph);
        e->slice = CGImageCreateWithImageInRect(g_atlas_img, src);
    }
}

// Read-only probe for selection/measure fast paths (no insert, no raster).
static CTLineRef shape_cached_line(const char* text, int len, float font_size,
                                   int is_bold, int is_italic, int is_mono, int is_heading) {
    if (!text || len <= 0 || len >= 511) return NULL;
    uint64_t key = shape_key(text, len, font_size, is_bold, is_italic, is_mono, is_heading);
    ShapedEntry* e = &g_shape_cache[key % SHAPE_CACHE_CAP];
    if (e->occupied && e->key == key && e->len == len &&
        memcmp(e->head, text, len < 8 ? len : 8) == 0 && e->line) {
        g_shape_hits++;
        return e->line;
    }
    return NULL;
}

#ifdef TEST_HOOKS
// Scroll-sweep profiler counters: read-test only.
void platform_glyph_cache_stats(uint64_t* hits, uint64_t* misses, uint64_t* flushes) {
    if (hits) *hits = g_shape_hits;
    if (misses) *misses = g_shape_misses;
    if (flushes) *flushes = g_atlas_flushes;
}
#endif

static int get_char_index_at_x(QuadTextRecord* rec, float x_offset) {
    if (x_offset <= 0) return 0;
    if (x_offset >= rec->w) return rec->len;

    // Shaping-economy fast path: hit-test on the cached run, no new CTLine.
    CTLineRef cached = shape_cached_line(rec->text, rec->len, rec->font_size,
                                         rec->is_bold, rec->is_italic, rec->is_mono, rec->is_heading);
    if (cached) {
        CFIndex idx = CTLineGetStringIndexForPosition(cached, CGPointMake(x_offset, 0));
        // Past the trailing edge (rec->w includes trailing space the CTLine
        // does not shape): CoreText returns kCFNotFound, which must clamp to
        // the END of the string, not the start — otherwise the last record
        // of a selection paints empty and leaves a word-shaped hole.
        if (idx == kCFNotFound) idx = rec->len;
        if (idx < 0) idx = 0;
        if (idx > rec->len) idx = rec->len;
        return (int)idx;
    }

    NSString* str = [[NSString alloc] initWithBytesNoCopy:(void*)rec->text length:rec->len encoding:NSUTF8StringEncoding freeWhenDone:NO];
    if (!str) return (int)roundf((x_offset / rec->w) * rec->len);

    NSFont* nsFont = get_font_for_style(rec->font_size, rec->is_bold, rec->is_italic, rec->is_mono, rec->is_heading);
    NSDictionary* attrs = @{(id)kCTFontAttributeName: nsFont};
    NSAttributedString* as = [[NSAttributedString alloc] initWithString:str attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if (!line) return (int)roundf((x_offset / rec->w) * rec->len);

    CFIndex idx = CTLineGetStringIndexForPosition(line, CGPointMake(x_offset, 0));
    CFRelease(line);
    if (idx == kCFNotFound) idx = rec->len;
    if (idx < 0) idx = 0;
    if (idx > rec->len) idx = rec->len;
    return (int)idx;
}

static float get_x_for_char_index(QuadTextRecord* rec, int char_idx) {
    if (char_idx <= 0) return 0.0f;
    if (char_idx >= rec->len) return rec->w;

    // Shaping-economy fast path: measure the prefix on the cached run.
    CTLineRef cached = shape_cached_line(rec->text, rec->len, rec->font_size,
                                         rec->is_bold, rec->is_italic, rec->is_mono, rec->is_heading);
    if (cached) {
        CGFloat off = CTLineGetOffsetForStringIndex(cached, char_idx, NULL);
        return (float)off;
    }

    NSString* str = [[NSString alloc] initWithBytesNoCopy:(void*)rec->text length:char_idx encoding:NSUTF8StringEncoding freeWhenDone:NO];
    if (!str) return (float)char_idx / rec->len * rec->w;

    NSFont* nsFont = get_font_for_style(rec->font_size, rec->is_bold, rec->is_italic, rec->is_mono, rec->is_heading);
    NSDictionary* attrs = @{(id)kCTFontAttributeName: nsFont};
    NSAttributedString* as = [[NSAttributedString alloc] initWithString:str attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if (!line) return (float)char_idx / rec->len * rec->w;

    CGFloat a, d, l;
    double w = CTLineGetTypographicBounds(line, &a, &d, &l);
    double tr = CTLineGetTrailingWhitespaceWidth(line);
    CFRelease(line);
    return (float)(w + tr);
}

// VoiceOver support (#29) was removed to hold the 200 KiB ship budget:
// the AXTextArea element, value/selection notifications, and heading
// children are gone (the custom view is no longer an accessibility
// element). Native selection + clipboard are unaffected.
// Unicode word selection (mirrors isWordByte/wordStart/wordEnd in
// src/tests/controls_test.zig — keep the classification in sync).
// ASCII letters/digits plus `_` and `'`; every non-ASCII byte is a word
// byte so UTF-8 sequences are never split. Zero allocations.
static BOOL word_char_byte(unsigned char c) {
    if (c >= 0x80) return YES;
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '_' || c == '\'';
}
static int word_start_in_bytes(const char* text, int len, int idx) {
    if (idx < 0) idx = 0;
    if (idx > len) idx = len;
    while (idx > 0 && word_char_byte((unsigned char)text[idx - 1])) idx--;
    return idx;
}
static int word_end_in_bytes(const char* text, int len, int idx) {
    if (idx < 0) idx = 0;
    if (idx > len) idx = len;
    while (idx < len && word_char_byte((unsigned char)text[idx])) idx++;
    return idx;
}
// CoreText string indices count UTF-16 units while records store UTF-8
// bytes: map between the two by walking the sequence headers. BMP
// characters cost 1 unit, astral (4-byte) sequences cost 2.
static int utf16_to_utf8(const char* text, int len, int u16idx) {
    int b = 0, u = 0;
    while (b < len && u < u16idx) {
        unsigned char c = (unsigned char)text[b];
        int seqlen = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
        b += seqlen;
        u += (seqlen == 4) ? 2 : 1;
    }
    return b > len ? len : b;
}
static int utf8_to_utf16(const char* text, int bidx) {
    int b = 0, u = 0;
    while (b < bidx && text[b] != '\0') {
        unsigned char c = (unsigned char)text[b];
        int seqlen = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
        b += seqlen;
        u += (seqlen == 4) ? 2 : 1;
    }
    return u;
}
// Display preferences (#30): system size class plus the OS Reduce Motion
// switch (issue #315 removed user zoom: no persisted percent, no steps).
// ---------------------------------------------------------------------------
static int g_last_pushed_class = -1;
static int g_last_pushed_rm = -1;

static int display_size_class(void) {
    float sys = (float)[NSFont systemFontSize]; // 13.0 at default
    float ratio = sys > 0.0f ? sys / 13.0f : 1.0f;
    // Mirrors TextScale.classForRatio thresholds in viewport.zig.
    if (ratio < 0.925f) return 0;
    if (ratio < 1.075f) return 1;
    if (ratio < 1.225f) return 2;
    if (ratio < 1.40f) return 3;
    return 4;
}

static int display_reduce_motion(void) {
    return [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion] ? 1 : 0;
}

// Push the pair to Zig; skip redundant pushes (no metrics walk) unless
// forced. The Zig onDisplay re-wraps and clamps; full repaint follows.
static void display_push(int force) {
    if (!g_callbacks.on_display) return;
    int cls = display_size_class();
    int rm = display_reduce_motion();
    if (!force && cls == g_last_pushed_class && rm == g_last_pushed_rm) return;
    g_last_pushed_class = cls;
    g_last_pushed_rm = rm;
    g_callbacks.on_display(cls, rm);
}

@interface ReadView : NSView
- (void)copySelectionToClipboard;
- (void)selectAllDocument;
- (void)openClickedLink:(id)sender;
- (void)copyClickedLink:(id)sender;
- (void)lookUpSelection:(id)sender;
- (void)searchSelectionWithGoogle:(id)sender;
@end

@implementation ReadView

- (BOOL)isFlipped {
    return YES;
}

// #389 (GPU): opaque compositing. The view paints a full opaque theme bg
// every pass, so report opaque and let the compositor skip the
// translucency blend + backing-store composite for the whole window.
- (BOOL)isOpaque {
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    NSTrackingArea* area = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                       options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
                                                         owner:self
                                                      userInfo:nil];
    [self addTrackingArea:area];
}

// Coalesce contiguous same-line selection rects into a single integer-quantized
// band per row before alpha-blending, eliminating double-blended vertical seams
// at inter-word boundaries while keeping clipped vs unclipped parity exact.
typedef struct {
    int active;
    float doc_y;
    float x0, y0, x1, y1;
    int has_prev_row;
    float prev_doc_y;
    float prev_y1;
} SelBandState;

static void sel_band_flush(CGContextRef ctx, SelBandState* s) {
    if (!s->active) return;
    float qx0 = floorf(s->x0);
    float qx1 = ceilf(s->x1);
    float qy0 = floorf(s->y0);
    float qy1 = ceilf(s->y1);
    if (s->has_prev_row && s->doc_y > s->prev_doc_y && qy0 <= s->prev_y1 + 8.0f) {
        qy0 = s->prev_y1;
    }
    if (qy1 > qy0 && qx1 > qx0) {
        CGContextFillRect(ctx, CGRectMake(qx0, qy0, qx1 - qx0, qy1 - qy0));
        s->has_prev_row = 1;
        s->prev_doc_y = s->doc_y;
        s->prev_y1 = qy1;
    }
    s->active = 0;
}

static void sel_band_add(CGContextRef ctx, SelBandState* s, float doc_y, float x0, float y0, float x1, float y1) {
    if (x1 <= x0 || y1 <= y0) return;
    if (s->active && fabsf(doc_y - s->doc_y) < 6.0f) {
        if (x0 < s->x0) s->x0 = x0;
        if (x1 > s->x1) s->x1 = x1;
        if (y0 < s->y0) s->y0 = y0;
        if (y1 > s->y1) s->y1 = y1;
        return;
    }
    sel_band_flush(ctx, s);
    s->active = 1;
    s->doc_y = doc_y;
    s->x0 = x0; s->y0 = y0; s->x1 = x1; s->y1 = y1;
}

// Flowing per-line selection highlight over the rebuilt text records.
// Shared by live drawRect and headless screenshots so --select captures
// exercise the real painter (regression: highlight used to render as a
// bare start-end rectangle when records went stale).
static __attribute__((noinline)) void paint_selection_highlight(CGContextRef ctx) {
// Draw flowing standard text selection highlight
if ((g_has_selection || g_select_all) && g_text_record_count > 0) {
    CGContextSetRGBFillColor(ctx, 0.22f, 0.58f, 0.98f, 0.32f);
    SelBandState band = {0};

    if (g_select_all) {
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            float view_y = rec->doc_y - g_scroll_y;
            sel_band_add(ctx, &band, rec->doc_y, rec->x, view_y, rec->x + rec->w, view_y + rec->h);
        }
    } else {
        NSPoint pt1 = g_select_start;
        NSPoint pt2 = g_select_end;
        BOOL is_downward = (pt1.y < pt2.y || (pt1.y == pt2.y && pt1.x <= pt2.x));
        NSPoint top_pt = is_downward ? pt1 : pt2;
        NSPoint bot_pt = is_downward ? pt2 : pt1;

        float min_y = top_pt.y;
        float max_y = bot_pt.y;

        // #314: endpoints are document x but records store translated
        // (view-now) x: map each endpoint through its owning block's LIVE
        // offset, resolved from the document point itself.
        float top_vx = scroll_doc_to_view(top_pt.x, top_pt.y, NULL);
        float bot_vx = scroll_doc_to_view(bot_pt.x, bot_pt.y, NULL);

        // Snap endpoints that land in an inter-line gap to the nearest
        // record edge — but ONLY within the same 4px slop the band check
        // below tolerates. The record mirror is virtualized (visible rows
        // only), so an unbounded snap teleports off-viewport endpoints to
        // whatever edge is visible, collapsing big scrolled selections into
        // slivers (2026-09: scroll un-painted correct lines and painted
        // stray slivers). Beyond 4px the raw value stands and the strict
        // edge-skip below resolves it (middle lines still span correctly).
        {
            BOOL min_in = NO, max_in = NO;
            float min_edge = min_y, max_edge = max_y;
            float min_d = 1e30f, max_d = 1e30f;
            for (int s = 0; s < g_text_record_count; s++) {
                QuadTextRecord* sr = &g_text_records[s];
                float st = sr->doc_y, sb = sr->doc_y + sr->h;
                if (min_y >= st && min_y <= sb) min_in = YES;
                else {
                    float d = fminf(fabsf(min_y - st), fabsf(min_y - sb));
                    if (d < min_d) { min_d = d; min_edge = (fabsf(min_y - st) < fabsf(min_y - sb)) ? st : sb; }
                }
                if (max_y >= st && max_y <= sb) max_in = YES;
                else {
                    float d = fminf(fabsf(max_y - st), fabsf(max_y - sb));
                    if (d < max_d) { max_d = d; max_edge = (fabsf(max_y - st) < fabsf(max_y - sb)) ? st : sb; }
                }
                if (min_in && max_in) break;
            }
            if (!min_in && min_d <= 4.0f) min_y = min_edge;
            if (!max_in && max_d <= 4.0f) max_y = max_edge;
        }

        // Endpoint rows at row granularity: runs on one visual row share
        // first/last status by doc_y, not by per-record band. Mixed-height
        // runs (serif text 22.10px vs mono code span 22.44px) otherwise
        // orphan the shorter run when the snapped endpoint sits in the
        // taller run's overhang, punching a glyph-shaped hole (2026-09:
        // words around inline `>` went dark on endpoint rows).
        float min_row_y = 0.0f, max_row_y = 0.0f;
        BOOL min_row_found = NO, max_row_found = NO;
        for (int s = 0; s < g_text_record_count; s++) {
            QuadTextRecord* sr = &g_text_records[s];
            if (!min_row_found && min_y >= sr->doc_y && min_y <= sr->doc_y + sr->h) {
                min_row_y = sr->doc_y; min_row_found = YES;
            }
            if (!max_row_found && max_y >= sr->doc_y && max_y <= sr->doc_y + sr->h) {
                max_row_y = sr->doc_y; max_row_found = YES;
            }
            if (min_row_found && max_row_found) break;
        }

        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            float r_top = rec->doc_y;
            float r_bot = rec->doc_y + rec->h;
            float view_y = rec->doc_y - g_scroll_y;

            if (r_bot < min_y - 4.0f || r_top > max_y + 4.0f) {
#ifdef TEST_HOOKS
                if (g_text_record_count < 400)
                    DBGLOG("EV hlskip band q=%d y=%.1f h=%.1f min=%.1f max=%.1f txt=%.12s", q, rec->doc_y, rec->h, min_y, max_y, rec->text);
#endif
                continue;
            }
            // No per-record damage cull here: the wash rect is the
            // char-range sub-rect [x1,x2], not the record box. A record
            // outside the damage can still own fringe pixels inside it
            // (2026-10 gestures 5/12/13: extend-phase fringe differs when
            // the endpoint lands mid-run — the fringe rect intersects the
            // damage while the record box does not). The damage clip
            // (CGContextClipToRect / platform_begin_clip) already confines
            // pixels on partial passes; the gate at the drawRect call site
            // (sel_box vs damage) keeps the wholesale skip. Same rule as
            // the copy path below (selected_text_string culls nothing).

            // Strict edge resolution: an endpoint in the +-4px inclusion
            // slop but strictly outside the record band belongs to the gap,
            // not the line. Falling through to the middle branch here paints
            // the whole record for collapsed/micro selections whose tiny
            // damage then never clears it (residue + holes). Skip instead;
            // genuine middle lines (selection strictly spanning the band)
            // still take the full branch below. Members of an endpoint row
            // (row lookup above) are exempt: the endpoint is inside their
            // row even when outside their own shorter band.
            //
            // Row identity is half-height overlap, not doc_y equality: the
            // #316 baseline sink offsets code runs 0.102em below their
            // row's doc_y (1.7px at body size, more in headings), so a
            // 1px epsilon orphaned them into the paint-everything middle
            // branch — selecting anything on the row washed the whole
            // pill. Same-line-box runs always agree within half a line
            // height; stacked rows differ by a full line height or more.
            BOOL in_min_row = min_row_found && fabsf(rec->doc_y - min_row_y) < rec->h * 0.5f;
            BOOL in_max_row = max_row_found && fabsf(rec->doc_y - max_row_y) < rec->h * 0.5f;
            if (!in_min_row && !in_max_row && (min_y > r_bot || max_y < r_top)) {
#ifdef TEST_HOOKS
                if (g_text_record_count < 400)
                    DBGLOG("EV hlskip edge q=%d y=%.1f h=%.1f min=%.1f max=%.1f txt=%.12s", q, rec->doc_y, rec->h, min_y, max_y, rec->text);
#endif
                continue;
            }

            int c_start = 0;
            int c_end = rec->len;

            BOOL is_first_line = in_min_row;
            BOOL is_last_line = in_max_row;

            // X span covered by the selection on this record's row. The
            // inter-word gap below paints exactly where this span covers
            // it, whether or not either adjacent run paints: an endpoint
            // landing in a run's first pixels maps to an empty char range
            // (CoreText leading-edge bias), and culled runs `continue`
            // before painting. The old consecutive-painted bridge left the
            // covered gap dark (2026-09: holes around 1-char code spans).
            float span_lo, span_hi;
            if (is_first_line && is_last_line) {
                span_lo = fminf(top_vx, bot_vx);
                span_hi = fmaxf(top_vx, bot_vx);
            } else if (is_first_line) {
                span_lo = top_vx; span_hi = 1e30f;
            } else if (is_last_line) {
                span_lo = -1e30f; span_hi = bot_vx;
            } else {
                span_lo = -1e30f; span_hi = 1e30f;
            }
            if (q > 0) {
                QuadTextRecord* prev = &g_text_records[q - 1];
                if (fabsf(prev->doc_y - rec->doc_y) < 6.0f) {
                    float glo = fmaxf(prev->x + prev->w, span_lo);
                    float ghi = fminf(rec->x, span_hi);
                    if (ghi > glo) {
                        sel_band_add(ctx, &band, rec->doc_y, glo, view_y, ghi, view_y + rec->h);
                    }
                }
            }

            if (is_first_line && is_last_line) {
                float left_x = fminf(top_vx, bot_vx);
                float right_x = fmaxf(top_vx, bot_vx);
                if (rec->x + rec->w < left_x || rec->x > right_x) {
#ifdef TEST_HOOKS
                    if (g_text_record_count < 400)
                        DBGLOG("EV hlskip xrow q=%d x=%.1f w=%.1f l=%.1f r=%.1f txt=%.12s", q, rec->x, rec->w, left_x, right_x, rec->text);
#endif
                    continue;
                }
                c_start = get_char_index_at_x(rec, left_x - rec->x);
                c_end = get_char_index_at_x(rec, right_x - rec->x);
            } else if (is_first_line) {
                float start_x = top_vx;
                if (rec->x + rec->w < start_x) {
#ifdef TEST_HOOKS
                    if (g_text_record_count < 400)
                        DBGLOG("EV hlskip xfirst q=%d x=%.1f w=%.1f s=%.1f txt=%.12s", q, rec->x, rec->w, start_x, rec->text);
#endif
                    continue;
                }
                c_start = get_char_index_at_x(rec, start_x - rec->x);
                c_end = rec->len;
            } else if (is_last_line) {
                float end_x = bot_vx;
                if (rec->x > end_x) {
#ifdef TEST_HOOKS
                    if (g_text_record_count < 400)
                        DBGLOG("EV hlskip xlast q=%d x=%.1f w=%.1f e=%.1f txt=%.12s", q, rec->x, rec->w, end_x, rec->text);
#endif
                    continue;
                }
                c_start = 0;
                c_end = get_char_index_at_x(rec, end_x - rec->x);
            } else {
                c_start = 0;
                c_end = rec->len;
            }

            if (c_end <= c_start) {
#ifdef TEST_HOOKS
                if (g_text_record_count < 400)
                    DBGLOG("EV hlskip empty q=%d cs=%d ce=%d len=%d x=%.2f w=%.2f miny=%.2f maxy=%.2f sx=%.2f sy=%.2f ex=%.2f ey=%.2f txt=%.12s", q, c_start, c_end, rec->len, rec->x, rec->w, min_y, max_y, top_pt.x, top_pt.y, bot_pt.x, bot_pt.y, rec->text);
#endif
            }
            if (c_end > c_start) {
                float x1 = rec->x + get_x_for_char_index(rec, c_start);
                float x2 = rec->x + get_x_for_char_index(rec, c_end);
#ifdef TEST_HOOKS
                if (g_text_record_count < 400)
                    DBGLOG("EV hlpaint q=%d cs=%d ce=%d x=%.2f w=%.2f x1=%.2f x2=%.2f vy=%.2f h=%.2f txt=%.12s", q, c_start, c_end, rec->x, rec->w, x1, x2, view_y, rec->h, rec->text);
#endif
                if (x2 > x1) sel_band_add(ctx, &band, rec->doc_y, x1, view_y, x2, view_y + rec->h);
            }
        }
    }
    sel_band_flush(ctx, &band);
}
}

- (void)drawRect:(NSRect)dirtyRect {
    // Record the compositor's dirty rect so the Zig draw callback can cull
    // off-region commands. Never ignored: partial damage skips pixels.
    g_pending_dirty = dirtyRect;
    g_pending_dirty_valid = YES;
    CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
    if (!ctx) return;
    // Crisp text: never let a default or inherited graphics state leave the
    // window rendering glyphs without hinted smoothing.
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetShouldSmoothFonts(ctx, true);
    CGContextSetAllowsFontSmoothing(ctx, true);
    // Rubber-band overshoot (#31): translate the whole frame by the live
    // spring value. Transient (decays in ~200ms, full redraws while
    // active); hit-testing uses the unshifted offset, off by at most
    // 48px mid-gesture. The uncovered strip shows the window background.
    if (g_overshoot != 0.0f) CGContextTranslateCTM(ctx, 0.0, g_overshoot);
    g_draw_seq++;
#ifdef TEST_HOOKS
    uint64_t draw_t0 = dbg_now_ns();
    uint64_t shape_hits0 = g_shape_hits, shape_miss0 = g_shape_misses;
    unsigned long flush0 = (unsigned long)g_atlas_flushes;
#endif

    g_text_record_count = 0;
    g_code_block_count = 0;
    g_scrollable_block_count = 0;
    g_last_ul.valid = NO; // link-underline continuation is per-frame (#101)
    g_current_cg_context = ctx;
    NSScreen* draw_screen = [self.window screen];
    g_output_scale = draw_screen ? (float)[draw_screen backingScaleFactor] : 1.0f;
    if (g_output_scale < 1.0f) g_output_scale = 1.0f;

    if (g_callbacks.on_draw) {
        g_callbacks.on_draw((int)self.bounds.size.width, (int)self.bounds.size.height);
    }

    // #389 (GPU): wash-before-glyph + damage-gated selection wash. The
    // wash paints once per pass from the live records the Zig pass just
    // rebuilt (the record model only exists post-pass, so same-pass
    // wash-before-glyph would need stale geometry — rejected: it leaves
    // drag-fringe residue). The GPU win is gating: when the selection box
    // misses the damage rect entirely, this pass paints no wash pixels at
    // all (before: every pass re-blended the full selection wash even when
    // the damage was an unrelated GIF tick on another line).
    {
        NSRect sel_box = selection_bounds_expanded(0.0f);
        BOOL sel_visible = (g_has_selection || g_select_all) && g_text_record_count > 0 &&
            !NSIsEmptyRect(sel_box) &&
            (!g_pending_dirty_valid || NSIntersectsRect(sel_box, g_pending_dirty));
        if (sel_visible) paint_selection_highlight(ctx);
    }
#ifdef TEST_HOOKS
    DBGLOG("DRAW seq=%lu t=%llu dirty=%.0f,%.0f,%.0fx%.0f scroll=%.1f scale=%.1f us=%llu txt=%d code=%d sblk=%d imgdraw=%lu dhit=+%llu dmiss=+%llu dflush=+%lu sel=%d,%d,%.0f,%.0f,%.0f,%.0f",
        g_draw_seq, dbg_t_ms(), dirtyRect.origin.x, dirtyRect.origin.y, dirtyRect.size.width, dirtyRect.size.height,
        g_scroll_y, g_output_scale, (unsigned long long)(dbg_now_ns() - draw_t0),
        g_text_record_count, g_code_block_count, g_scrollable_block_count, g_test_image_draws,
        (unsigned long long)(g_shape_hits - shape_hits0), (unsigned long long)(g_shape_misses - shape_miss0),
        (unsigned long)g_atlas_flushes - flush0,
        g_has_selection ? 1 : 0, g_selection_mode,
        g_select_start.x, g_select_start.y, g_select_end.x, g_select_end.y);
#endif

    paint_copy_button(ctx);

    // #389 (GPU): close any fill-color batch the text-run loop left open
    // (platform_batch_end is idempotent; the legacy fallbacks inside the
    // run loop already closed it mid-pass when they ran).
    platform_batch_end();

    g_current_cg_context = NULL;
    g_pending_dirty_valid = NO;
}

// Visible-on-hover Copy Button for Code Blocks. Shared by live draws and
// the headless screenshot engine so --hover screenshots exercise the same
// paint (and the damage-rect contract the test pins actually covers it).
// #389 (GPU): dirty-rect cull before any paint work — buttons whose padded
// damage rect misses the compositor's dirty rect contribute no pixels this
// pass (before: every pass re-ran the NSBezierPath + NSString paint for
// every visible button).
static void paint_copy_button(CGContextRef ctx) {
    (void)ctx;
    double now = [NSDate timeIntervalSinceReferenceDate];
    for (int b_idx = 0; b_idx < g_code_block_count; b_idx++) {
        CodeBlockRecord* b = &g_code_blocks[b_idx];
        BOOL is_hovered = (g_mouse_pos.x >= b->x && g_mouse_pos.x <= b->x + b->w &&
                           g_mouse_pos.y >= b->y && g_mouse_pos.y <= b->y + b->h);

        BOOL is_copied = (g_copied_block_idx == b_idx && (now - g_copied_timestamp < 1.5));

        if (!(is_hovered || is_copied)) continue;
        // Cull before the NSBezierPath/NSString work below.
        if (g_pending_dirty_valid) {
            NSRect btn_dmg = copy_button_damage_rect(b);
            CGRect br = CGRectMake(btn_dmg.origin.x, btn_dmg.origin.y,
                                   btn_dmg.size.width, btn_dmg.size.height);
            CGRect dr = CGRectMake(g_pending_dirty.origin.x, g_pending_dirty.origin.y,
                                   g_pending_dirty.size.width, g_pending_dirty.size.height);
            if (!CGRectIntersectsRect(br, dr)) continue;
        }
        {
            float btn_w = 64.0f;
            float btn_h = 24.0f;
            float btn_x = b->x + b->w - btn_w - 8.0f;
            float btn_y = b->y + 8.0f;

            // Background pill
            NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(btn_x, btn_y, btn_w, btn_h) xRadius:5.0 yRadius:5.0];
            [[NSColor colorWithCalibratedRed:0.20 green:0.22 blue:0.26 alpha:0.95] setFill];
            [path fill];
            [[NSColor colorWithCalibratedRed:0.35 green:0.38 blue:0.45 alpha:0.8] setStroke];
            [path setLineWidth:1.0];
            [path stroke];

            // Text
            NSString* label = is_copied ? @"Copied!" : @"Copy";
            NSColor* textColor = is_copied ? [NSColor colorWithCalibratedRed:0.3 green:0.85 blue:0.4 alpha:1.0] :
                                              [NSColor colorWithCalibratedRed:0.85 green:0.88 blue:0.92 alpha:1.0];
            int li = is_copied ? 1 : 0;
            NSFont* label_font = nil;
            NSSize textSize;
            if (g_copy_label_measured) {
                textSize = g_copy_label_size[li];
            } else {
                label_font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
                NSDictionary* mattrs = @{
                    NSFontAttributeName: label_font,
                };
                g_copy_label_size[0] = [@"Copy" sizeWithAttributes:mattrs];
                g_copy_label_size[1] = [@"Copied!" sizeWithAttributes:mattrs];
                g_copy_label_measured = YES;
                textSize = g_copy_label_size[li];
            }
            NSDictionary* attrs = label_font ? @{
                NSFontAttributeName: label_font,
                NSForegroundColorAttributeName: textColor,
            } : @{
                NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium],
                NSForegroundColorAttributeName: textColor,
            };
            float text_x = btn_x + (btn_w - textSize.width) * 0.5f;
            float text_y = btn_y + (btn_h - textSize.height) * 0.5f;
            [label drawAtPoint:NSMakePoint(text_x, text_y) withAttributes:attrs];
        }
    }
}

// Copy-button label metrics (#389 GPU): the per-frame systemFontOfSize: +
// sizeWithAttributes: pair above is the last per-frame AppKit lookup on the
// button path. The label font is constant (11pt medium) and the strings are
// constant ("Copy"/"Copied!"), so cache the two measured sizes once (BSS:
// NSSize is 16 bytes). The paint above keeps drawAtPoint: for pixel
// identity and only skips the redundant lookup + measure on hits.
static NSSize g_copy_label_size[2]; // [0] Copy, [1] Copied!
static BOOL g_copy_label_measured = NO;

- (void)mouseMoved:(NSEvent *)event {
    g_mouse_pos = [self convertPoint:[event locationInWindow] fromView:nil];

    // Single-pass hover scan (issue #385): one walk finds both the link
    // hover (hash + cursor) and the code-button hover (button rect),
    // instead of one pass per concern. URL lengths ride along in the
    // text record (link_url_len) so the hash never re-scans for '\0'.
    BOOL over_link = NO;
    uint64_t hover_hash = 0;
    int new_hover_btn = -1;
    for (int i = 0; i < g_text_record_count; i++) {
        QuadTextRecord* rec = &g_text_records[i];
        float view_y = rec->doc_y - g_scroll_y;
        if (g_mouse_pos.x >= rec->x && g_mouse_pos.x <= rec->x + rec->w &&
            g_mouse_pos.y >= view_y && g_mouse_pos.y <= view_y + rec->h) {
            if (rec->link_url_len > 0) {
                over_link = YES;
                // Unified link hover (#101): the whole URL highlights, not
                // just the word under the cursor.
                hover_hash = link_url_hash(rec->link_url, rec->link_url_len);
            }
            break;
        }
    }
    g_hover_link_hash = hover_hash;

    BOOL over_code_btn = NO;
    for (int b_idx = 0; b_idx < g_code_block_count; b_idx++) {
        CodeBlockRecord* b = &g_code_blocks[b_idx];
        float btn_w = 64.0f;
        float btn_h = 24.0f;
        float btn_x = b->x + b->w - btn_w - 8.0f;
        float btn_y = b->y + 8.0f;
        if (g_mouse_pos.x >= btn_x && g_mouse_pos.x <= btn_x + btn_w &&
            g_mouse_pos.y >= btn_y && g_mouse_pos.y <= btn_y + btn_h) {
            over_code_btn = YES;
        }
        // The copy-button visibility scan below walks the same blocks for
        // the container hit: fold it in here so one block pass serves both
        // (identical outcome: first container hit wins either way; the
        // button hit never breaks the container scan, mirroring the old
        // two loops where the second always ran to its own break).
        if (new_hover_btn < 0 &&
            g_mouse_pos.x >= b->x && g_mouse_pos.x <= b->x + b->w &&
            g_mouse_pos.y >= b->y && g_mouse_pos.y <= b->y + b->h) {
            new_hover_btn = b_idx;
        }
        if (over_code_btn && new_hover_btn >= 0) break;
    }

    // Damage: cursor changes need no repaint. Only the hover Copy button
    // changing visibility dirties pixels: invalidate old + new button rects.
    // (new_hover_btn was resolved in the single block pass above.)
    // Idle-gated link highlight (mirrors idle.zig shouldRedrawOnHover): pure
    // mouse motion never redraws. A link-highlight flip re-arms one
    // record-precise redraw: invalidate the old + new link run boxes
    // (resolved here from the live text records) instead of the full view.
    static uint64_t prev_hover_hash = 0;
    uint64_t old_hash = prev_hover_hash;
    BOOL link_flip = g_text_record_count > 0 &&
        (over_link != g_last_link_hover ||
          (over_link && hover_hash != prev_hover_hash));
    if (link_flip) {
        g_last_link_hover = over_link;
        prev_hover_hash = hover_hash;
#ifdef TEST_HOOKS
        DBGLOG("EV hover_flip link=%d", over_link ? 1 : 0);
#endif
        hover_invalidate_link_runs(old_hash, prev_hover_hash);
    }
    // Cursor changes need no repaint: only set when the pointer shape
    // actually flipped (the setters are no-ops otherwise, but skip the
    // call entirely so Instruments shows zero cursor work on steady hover).
    NSCursor* want_cursor;
    if (scrollbar_hit(g_mouse_pos, self.bounds.size.width) || g_scrollbar_dragging) {
        want_cursor = [NSCursor arrowCursor];
    } else if (over_link || over_code_btn) {
        want_cursor = [NSCursor pointingHandCursor];
    } else {
        want_cursor = [NSCursor IBeamCursor];
    }
    if (want_cursor != g_last_cursor) {
        g_last_cursor = want_cursor;
        [want_cursor set];
    }
    g_last_code_btn_hover = over_code_btn;
    if (new_hover_btn != g_hovered_code_btn) {
        if (g_hovered_code_btn >= 0 && g_hovered_code_btn < g_code_block_count) {
            invalidate_rect(copy_button_damage_rect(&g_code_blocks[g_hovered_code_btn]));
        }
        if (new_hover_btn >= 0) {
            invalidate_rect(copy_button_damage_rect(&g_code_blocks[new_hover_btn]));
        }
        g_hovered_code_btn = new_hover_btn;
    }
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    g_mouse_pos = NSMakePoint(-9999.0f, -9999.0f);
    // Clear button hover with its padded damage rect; link hover via one gated redraw.
    if (g_hovered_code_btn >= 0 && g_hovered_code_btn < g_code_block_count) {
        invalidate_rect(copy_button_damage_rect(&g_code_blocks[g_hovered_code_btn]));
        g_hovered_code_btn = -1;
    }
    if (g_last_link_hover || g_last_code_btn_hover) {
        g_last_link_hover = NO;
        g_last_code_btn_hover = NO;
        g_hover_link_hash = 0;
        [[NSCursor IBeamCursor] set];
#ifdef TEST_HOOKS
        DBGLOG("EV mouseexit_full");
#endif
        [self setNeedsDisplay:YES];
    }
}
- (void)mouseDown:(NSEvent *)event {
    NSPoint view_pt = [self convertPoint:[event locationInWindow] fromView:nil];

    // Scrollbar drag starts here: the right-edge strip belongs to the
    // ambient scrollbar, never to text selection or Copy buttons.
    if (!g_scrollbar_dragging && scrollbar_hit(view_pt, self.bounds.size.width)) {
        float thumb = scrollbar_thumb_y();
        if (view_pt.y >= thumb && view_pt.y <= thumb + SCROLLBAR_THUMB_H) {
            g_scrollbar_grab_delta = view_pt.y - thumb;
        } else {
            g_scrollbar_grab_delta = SCROLLBAR_THUMB_H * 0.5f;
        }
        g_scrollbar_dragging = YES;
        scrollbar_drag_to(view_pt.y);
        [self setNeedsDisplay:YES];
        return;
    }

    // Check if clicked Copy button on a code block
    for (int b_idx = 0; b_idx < g_code_block_count; b_idx++) {
        CodeBlockRecord* b = &g_code_blocks[b_idx];
        NSRect btn = copy_button_rect_for_block(b);
        if (view_pt.x >= btn.origin.x && view_pt.x <= btn.origin.x + btn.size.width &&
            view_pt.y >= btn.origin.y && view_pt.y <= btn.origin.y + btn.size.height) {
            NSPasteboard* pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            NSString* s = [[NSString alloc] initWithBytes:b->text length:b->len encoding:NSUTF8StringEncoding];
            if (s) [pb setString:s forType:NSPasteboardTypeString];
            g_copied_block_idx = b_idx;
            g_copied_timestamp = [NSDate timeIntervalSinceReferenceDate];
            // Damage: only the button label flips to "Copied!".
            invalidate_rect(copy_button_damage_rect(b));
            return;
        }
    }

    // Damage: capture pre-click selection bounds; the redraw covers
    // old bounds + new caret/word/line box only.
    NSRect old_sel = selection_bounds_expanded(24.0f);

    g_select_all = NO;
    g_has_selection = YES;
    // #314: hit-testing runs in view space (records store translated x);
    // stored endpoints are document x (view + owning block's offset).
    float down_doc_y = view_pt.y + g_scroll_y;
    float click_off = scroll_block_offset(scroll_block_at_point(view_pt.x, view_pt.y), NULL);
    g_select_start = NSMakePoint(view_pt.x + click_off, down_doc_y);
    g_select_end = g_select_start;
    g_select_anchor = g_select_start;

    // Double click: word selection (Unicode word under the cursor, not the
    // whole run; whitespace/punctuation clicks keep the run snap).
    if ([event clickCount] == 2) {
        g_selection_mode = 2;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            if (view_pt.x >= rec->x && view_pt.x <= rec->x + rec->w &&
                g_select_start.y >= rec->doc_y && g_select_start.y <= rec->doc_y + rec->h)
            {
                float mid_y = rec->doc_y + rec->h * 0.5f;
                int u16 = get_char_index_at_x(rec, view_pt.x - rec->x);
                int b = utf16_to_utf8(rec->text, rec->len, u16);
                int ws = word_start_in_bytes(rec->text, rec->len, b);
                int we = word_end_in_bytes(rec->text, rec->len, b);
                // #314: snapped points are view-space; store document x.
                // The owner resolves at the snapped view point itself.
                float svx0, svx1;
                if (we > ws) {
                    svx0 = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, ws));
                    svx1 = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, we));
                } else {
                    svx0 = rec->x;
                    svx1 = rec->x + rec->w;
                }
                float snap_off = scroll_block_offset(scroll_block_at_point(svx0, view_pt.y), NULL);
                g_select_start = NSMakePoint(svx0 + snap_off, mid_y);
                g_select_end = NSMakePoint(svx1 + snap_off, mid_y);
                g_select_anchor = g_select_start;
                break;
            }
        }
    }
    // Triple click: line selection
    else if ([event clickCount] >= 3) {
        g_selection_mode = 3;
        float click_doc_y = g_select_start.y;
        float line_min_x = 9999.0f;
        float line_max_x = -9999.0f;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            if (fabs(rec->doc_y + rec->h * 0.5f - click_doc_y) < 16.0f) {
                line_min_x = fminf(line_min_x, rec->x);
                line_max_x = fmaxf(line_max_x, rec->x + rec->w);
            }
        }
        if (line_max_x > line_min_x) {
            // #314: band edges are view-space; store document x, each end
            // through the block under its own view point.
            float lo_off = scroll_block_offset(scroll_block_at_point(line_min_x, view_pt.y), NULL);
            float hi_off = scroll_block_offset(scroll_block_at_point(line_max_x, view_pt.y), NULL);
            g_select_start = NSMakePoint(line_min_x + lo_off, click_doc_y);
            g_select_end = NSMakePoint(line_max_x + hi_off, click_doc_y);
        }
    } else {
        g_selection_mode = 1;
    }

    // Damage: old selection bounds + new caret/word/line box only.
    invalidate_rect(union_rect(old_sel, selection_bounds_expanded(24.0f)));
#ifdef TEST_HOOKS
    DBGLOG("EV mousedown clicks=%d mode=%d pt=%.0f,%.0f", (int)[event clickCount], g_selection_mode,
        g_select_start.x, g_select_start.y);
#endif
}

- (void)mouseDragged:(NSEvent *)event {
    if (g_scrollbar_dragging) {
        NSPoint view_pt = [self convertPoint:[event locationInWindow] fromView:nil];
        scrollbar_drag_to(view_pt.y);
        // Damage: the scroll offset changed, so every pixel may have moved.
        [self setNeedsDisplay:YES];
        return;
    }
    NSPoint drag_view_pt = [self convertPoint:[event locationInWindow] fromView:nil];
    NSPoint drag_doc = NSMakePoint(drag_view_pt.x, drag_view_pt.y + g_scroll_y);
    // #314: the drag point is view space; the anchor is document x.
    float drag_doc_x = drag_view_pt.x + scroll_block_offset(
        scroll_block_at_point(drag_view_pt.x, drag_view_pt.y), NULL);
    if (g_selection_mode == 2) {
        // Word-wise extension: the anchor never moves; the free end snaps
        // to the word boundary under the cursor (word start when dragging
        // back past the anchor, word end when dragging on).
        NSRect old_sel = selection_bounds_expanded(24.0f);
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            if (drag_doc.x >= rec->x && drag_doc.x <= rec->x + rec->w &&
                drag_doc.y >= rec->doc_y && drag_doc.y <= rec->doc_y + rec->h)
            {
                float mid_y = rec->doc_y + rec->h * 0.5f;
                int u16 = get_char_index_at_x(rec, drag_doc.x - rec->x);
                int b = utf16_to_utf8(rec->text, rec->len, u16);
                if (drag_doc_x < g_select_anchor.x) {
                    int ws = word_start_in_bytes(rec->text, rec->len, b);
                    float svx = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, ws));
                    g_select_end = NSMakePoint(svx + scroll_block_offset(scroll_block_at_point(svx, drag_view_pt.y), NULL), mid_y);
                } else {
                    int ws = word_start_in_bytes(rec->text, rec->len, b);
                    int we = word_end_in_bytes(rec->text, rec->len, b);
                    if (we > ws) {
                        float svx = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, we));
                        g_select_end = NSMakePoint(svx + scroll_block_offset(scroll_block_at_point(svx, drag_view_pt.y), NULL), mid_y);
                    }
                }
                break;
            }
        }
        invalidate_rect(union_rect(old_sel, selection_bounds_expanded(24.0f)));
#ifdef TEST_HOOKS
        DBGLOG("EV mousedrag mode=2 word end=%.0f,%.0f", g_select_end.x, g_select_end.y);
#endif
        return;
    }
    if (g_selection_mode == 3) {
        // Line-wise extension: the free end snaps to the row band under the
        // cursor; dragging above the anchor re-seats the start.
        NSRect old_sel = selection_bounds_expanded(24.0f);
        float band_min = 9999.0f, band_max = -9999.0f;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            if (fabsf(rec->doc_y + rec->h * 0.5f - drag_doc.y) < 16.0f) {
                band_min = fminf(band_min, rec->x);
                band_max = fmaxf(band_max, rec->x + rec->w);
            }
        }
        if (band_max > band_min) {
            // #314: band edges are view-space; store document x, each end
            // through the block under its own view point.
            if (drag_doc.y < g_select_anchor.y) {
                float lo_off = scroll_block_offset(scroll_block_at_point(band_min, drag_view_pt.y), NULL);
                g_select_start = NSMakePoint(band_min + lo_off, drag_doc.y);
            } else {
                float hi_off = scroll_block_offset(scroll_block_at_point(band_max, drag_view_pt.y), NULL);
                g_select_end = NSMakePoint(band_max + hi_off, drag_doc.y);
            }
        }
        invalidate_rect(union_rect(old_sel, selection_bounds_expanded(24.0f)));
#ifdef TEST_HOOKS
        DBGLOG("EV mousedrag mode=3 line end=%.0f,%.0f", g_select_end.x, g_select_end.y);
#endif
        return;
    }
    if (g_selection_mode <= 1) {
        // Damage: the selection spans start->end across full line widths, not
        // just the cursor path, so invalidate old + new full bounds.
        // Regression: a cursor strip left newly selected lines stale.
        // Contract pinned by dragSelectionDamage tests in damage.zig.
        NSRect old_sel = selection_bounds_expanded(24.0f);
        NSPoint view_pt = [self convertPoint:[event locationInWindow] fromView:nil];
#ifdef TEST_HOOKS
        NSPoint prev_end = g_select_end;
#endif
        // #314: store document x (view + owning block's offset).
        float drag_end_doc_y = view_pt.y + g_scroll_y;
        float drag_end_off = scroll_block_offset(scroll_block_at_point(view_pt.x, view_pt.y), NULL);
        g_select_end = NSMakePoint(view_pt.x + drag_end_off, drag_end_doc_y);
        invalidate_rect(union_rect(old_sel, selection_bounds_expanded(24.0f)));
#ifdef TEST_HOOKS
        DBGLOG("EV mousedrag mode=%d end=%.0f,%.0f->%.0f,%.0f dmg=%.0f,%.0f,%.0fx%.0f",
            g_selection_mode, prev_end.x, prev_end.y, g_select_end.x, g_select_end.y,
            union_rect(old_sel, selection_bounds_expanded(24.0f)).origin.x,
            union_rect(old_sel, selection_bounds_expanded(24.0f)).origin.y,
            union_rect(old_sel, selection_bounds_expanded(24.0f)).size.width,
            union_rect(old_sel, selection_bounds_expanded(24.0f)).size.height);
#endif
    }
#ifdef TEST_HOOKS
    else {
        DBGLOG("EV mousedrag mode=%d ignored (select-all lock)", g_selection_mode);
    }
#endif
}

- (void)mouseUp:(NSEvent *)event {
    if (g_scrollbar_dragging) {
        // Scrollbar release changes no selection; the drag frames already
        // repainted. Never fall through to selection handling.
        g_scrollbar_dragging = NO;
        return;
    }
    if (g_selection_mode >= 2) {
        // Prohibit mouseUp from moving g_select_end on double or triple click.
        // Damage: selection did not change, so no repaint is needed.
#ifdef TEST_HOOKS
        DBGLOG("EV mouseup mode=%d action=locked", g_selection_mode);
#endif
        return;
    }

    // Damage: capture pre-release bounds; invalidate old + final only.
    NSRect old_sel = selection_bounds_expanded(24.0f);

    NSPoint view_pt = [self convertPoint:[event locationInWindow] fromView:nil];
    // #314: release point is view space; the stored end is document x.
    // Link hit-testing below keeps the raw view point (records are view).
    float up_doc_y = view_pt.y + g_scroll_y;
    float up_off = scroll_block_offset(scroll_block_at_point(view_pt.x, view_pt.y), NULL);
    NSPoint end_doc = NSMakePoint(view_pt.x + up_off, up_doc_y);

    // If simple click without drag:
    if (fabs(end_doc.y - g_select_start.y) < 4.0f && fabs(end_doc.x - g_select_start.x) < 4.0f) {
        if ([event clickCount] < 2) {
            g_has_selection = NO;
            g_selection_mode = 0;

            // Check if link was clicked
            for (int i = 0; i < g_text_record_count; i++) {
                QuadTextRecord* rec = &g_text_records[i];
                if (rec->link_url[0] != '\0' &&
                    view_pt.x >= rec->x && view_pt.x <= rec->x + rec->w &&
                    end_doc.y >= rec->doc_y && end_doc.y <= rec->doc_y + rec->h) {
                    // In-app navigation (#46): section links always route to
                    // Zig, as does every other non-http(s) link, so relative
                    // `.md` files open in the same window (Zig bounces
                    // genuine externals back via platform_open_url_external).
                    // http(s) keeps the direct NSWorkspace path, unchanged.
                    NSString* urlStr = [NSString stringWithUTF8String:rec->link_url];
                    NSString* lower = [urlStr lowercaseString];
                    BOOL isHttp = [lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"];
                    if (!isHttp && g_callbacks.on_link) {
                        g_callbacks.on_link(rec->link_url, (int)strlen(rec->link_url));
                    } else {
                        NSURL* url = [NSURL URLWithString:urlStr];
                        if (url) {
                            [[NSWorkspace sharedWorkspace] openURL:url];
                        }
                    }
                    mark_link_visited(rec->link_url);
                    break;
                }
            }
            // Damage: cleared selection repaints its old bounds only.
            invalidate_rect(old_sel);
#ifdef TEST_HOOKS
            DBGLOG("EV mouseup mode=%d action=clear", g_selection_mode);
#endif
            return;
        }
    } else {
        g_select_end = end_doc;
    }

    invalidate_rect(union_rect(old_sel, selection_bounds_expanded(24.0f)));
#ifdef TEST_HOOKS
    DBGLOG("EV mouseup mode=%d action=extend end=%.0f,%.0f", g_selection_mode,
        g_select_end.x, g_select_end.y);
#endif
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Context Menu"];
    NSPoint view_pt = [self convertPoint:[event locationInWindow] fromView:nil];
    NSPoint doc_pt = NSMakePoint(view_pt.x, view_pt.y + g_scroll_y);

    char link_url[256] = {0};
    for (int i = 0; i < g_text_record_count; i++) {
        QuadTextRecord* rec = &g_text_records[i];
        if (rec->link_url[0] != '\0' &&
            doc_pt.x >= rec->x && doc_pt.x <= rec->x + rec->w &&
            doc_pt.y >= rec->doc_y && doc_pt.y <= rec->doc_y + rec->h) {
            strncpy(link_url, rec->link_url, 255);
            break;
        }
    }

    if (link_url[0] != '\0') {
        NSMenuItem *openLink = [[NSMenuItem alloc] initWithTitle:@"Open Link in Browser" action:@selector(openClickedLink:) keyEquivalent:@""];
        openLink.representedObject = [NSString stringWithUTF8String:link_url];
        [menu addItem:openLink];

        NSMenuItem *copyLink = [[NSMenuItem alloc] initWithTitle:@"Copy Link Address" action:@selector(copyClickedLink:) keyEquivalent:@""];
        copyLink.representedObject = [NSString stringWithUTF8String:link_url];
        [menu addItem:copyLink];
        [menu addItem:[NSMenuItem separatorItem]];
    }

    NSMenuItem *copyItem = [[NSMenuItem alloc] initWithTitle:@"Copy" action:@selector(copySelectionToClipboard) keyEquivalent:@"c"];
    if ((!g_has_selection && !g_select_all) || secure_input_active()) {
        [copyItem setEnabled:NO];
    }
    [menu addItem:copyItem];

    NSMenuItem *selectAllItem = [[NSMenuItem alloc] initWithTitle:@"Select All" action:@selector(selectAllDocument) keyEquivalent:@"a"];
    [menu addItem:selectAllItem];

    // Look Up / Search need a selection and refuse under Secure Input,
    // same as Copy (see validateMenuItem: for the main-menu path).
    if ((g_has_selection || g_select_all) && !secure_input_active()) {
        [menu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *lookUp = [[NSMenuItem alloc] initWithTitle:@"Look Up" action:@selector(lookUpSelection:) keyEquivalent:@""];
        [menu addItem:lookUp];
        NSMenuItem *search = [[NSMenuItem alloc] initWithTitle:@"Search with Google" action:@selector(searchSelectionWithGoogle:) keyEquivalent:@""];
        [menu addItem:search];
    }

    return menu;
}

- (void)openClickedLink:(NSMenuItem *)sender {
    NSString* urlStr = sender.representedObject;
    if (urlStr) {
        NSURL* url = [NSURL URLWithString:urlStr];
        if (url) [[NSWorkspace sharedWorkspace] openURL:url];
        mark_link_visited([urlStr UTF8String]);
    }
}

- (void)copyClickedLink:(NSMenuItem *)sender {
    NSString* urlStr = sender.representedObject;
    if (urlStr) {
        NSPasteboard* pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:urlStr forType:NSPasteboardTypeString];
    }
}

- (void)copy:(id)sender {
    (void)sender;
    [self copySelectionToClipboard];
}

- (void)selectAll:(id)sender {
    (void)sender;
    [self selectAllDocument];
}

// Dictionary lookup for the current selection via the system
// Dictionary.app URL scheme; no-ops without a selection.
- (void)lookUpSelection:(id)sender {
    (void)sender;
    NSString* s = [selected_text_string() stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s length] == 0) return;
    NSString* q = [s stringByAddingPercentEncodingWithAllowedCharacters:
        [NSCharacterSet URLQueryAllowedCharacterSet]];
    if (!q) return;
    NSURL* url = [NSURL URLWithString:[@"dict://" stringByAppendingString:q]];
    if (url) [[NSWorkspace sharedWorkspace] openURL:url];
}

// Web search for the current selection; no-ops without a selection.
- (void)searchSelectionWithGoogle:(id)sender {
    (void)sender;
    NSString* s = [selected_text_string() stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s length] == 0) return;
    NSString* q = [s stringByAddingPercentEncodingWithAllowedCharacters:
        [NSCharacterSet URLQueryAllowedCharacterSet]];
    if (!q) return;
    NSURL* url = [NSURL URLWithString:
        [@"https://www.google.com/search?q=" stringByAppendingString:q]];
    if (url) [[NSWorkspace sharedWorkspace] openURL:url];
}

// Responder-chain validation (mirrors EditPolicy in
// src/tests/controls_test.zig — keep the truth table in sync):
// Copy/Look Up/Search need a selection and refuse while Secure Input is
// active (password fields elsewhere); Select All is always available.
static BOOL edit_action_available(SEL action, BOOL has_selection, BOOL secure_input) {
    if (action == @selector(selectAll:) || action == @selector(selectAllDocument)) return YES;
    if (action == @selector(copy:) || action == @selector(copySelectionToClipboard) ||
        action == @selector(lookUpSelection:) || action == @selector(searchSelectionWithGoogle:)) {
        return has_selection && !secure_input;
    }
    return YES;
}

// Secure-input gate, Carbon-free (#390): IsSecureEventInputEnabled arrives
// via dlopen of /System/Library/Frameworks/Carbon.framework — no link edge
// (see build.zig), loaded once and cached. A missing framework or symbol
// reads as inactive (fail-open: Copy is validation UX, never a secret).
static BOOL secure_input_active(void); // defined at end-of-file

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    return edit_action_available([item action], g_has_selection || g_select_all,
                                 secure_input_active() ? YES : NO);
}

// Services: vend the selection as plain text; read-only, so no
// readSelectionFromPasteboard. Returning nil without a selection keeps
// the Services menu honest.
- (id)validRequestorForSendType:(NSString *)sendType returnType:(NSString *)returnType {
    (void)returnType;
    if ([sendType isEqualToString:NSStringPboardType] && (g_has_selection || g_select_all)) {
        return self;
    }
    return nil;
}

- (BOOL)writeSelectionToPasteboard:(NSPasteboard *)pboard types:(NSArray *)types {
    if (![types containsObject:NSStringPboardType]) return NO;
    NSString* s = selected_text_string();
    if ([s length] == 0) return NO;
    [pboard clearContents];
    return [pboard setString:s forType:NSStringPboardType];
}

- (void)selectAllDocument {
    g_select_all = YES;
    g_has_selection = YES;
    g_selection_mode = 4;
#ifdef TEST_HOOKS
    DBGLOG("EV selectall_full");
#endif
    [self setNeedsDisplay:YES];
}

// Open-file entry points (issue #43): Cmd+O panel, window drag-and-drop,
// Dock-icon drop. Implementations funnel through the C core at
// end-of-file (SIZE NOTE: mid-file bytes cascade ~3x via page-boundary
// shifts; only these thin methods live here).
- (void)openDocument:(id)sender {
    (void)sender;
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    [panel setAllowedFileTypes:@[@"md", @"markdown", @"mdown", @"mkd", @"txt", @"text"]];
    if ([panel runModal] == NSModalResponseOK) {
        read_open_file_url([[panel URLs] firstObject]);
    }
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSURL* u = read_drop_url(sender);
    return (u && read_url_is_markdown(u)) ? NSDragOperationCopy : NSDragOperationNone;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    read_open_file_url(read_drop_url(sender));
    return YES;
}

// Find in document (issue #42): Cmd+F arrives via the Edit menu through
// the responder chain (always enabled, like Select All). The panel core
// lives at end-of-file; this stays a thin entry point per the SIZE NOTE.
- (void)find:(id)sender {
    (void)sender;
    read_find_show();
}

// Shared selection text for Copy, Look Up, Search, and Services: the
// exact string the clipboard path writes. Empty when there is no
// selection. Zero heap beyond the returned string.
static NSString* selected_text_string(void) {
    NSMutableString* result = [NSMutableString string];

    if (g_select_all) {
        float last_doc_y = -9999.0f;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            NSString* s = [[NSString alloc] initWithBytes:rec->text length:rec->len encoding:NSUTF8StringEncoding];
            if (s) {
                if (last_doc_y > -9000.0f && fabs(rec->doc_y - last_doc_y) > 10.0f) {
                    if (fabs(rec->doc_y - last_doc_y) > 35.0f) {
                        [result appendString:@"\n\n"];
                    } else {
                        [result appendString:@"\n"];
                    }
                } else if (last_doc_y > -9000.0f) {
                    [result appendString:@" "];
                }
                [result appendString:s];
                last_doc_y = rec->doc_y;
            }
        }
    } else if (g_has_selection) {
        NSPoint pt1 = g_select_start;
        NSPoint pt2 = g_select_end;
        BOOL is_downward = (pt1.y < pt2.y || (pt1.y == pt2.y && pt1.x <= pt2.x));
        NSPoint top_pt = is_downward ? pt1 : pt2;
        NSPoint bot_pt = is_downward ? pt2 : pt1;

        float min_y = top_pt.y;
        float max_y = bot_pt.y;

        // #314: same document-to-view mapping as the highlight painter:
        // copy must read the characters under the painted wash.
        float top_vx = scroll_doc_to_view(top_pt.x, top_pt.y, NULL);
        float bot_vx = scroll_doc_to_view(bot_pt.x, bot_pt.y, NULL);

        float last_doc_y = -9999.0f;

        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            float r_top = rec->doc_y;
            float r_bot = rec->doc_y + rec->h;

            if (r_bot < min_y - 4.0f || r_top > max_y + 4.0f) continue;

            int c_start = 0;
            int c_end = rec->len;

            BOOL is_first_line = (min_y >= r_top && min_y <= r_bot);
            BOOL is_last_line = (max_y >= r_top && max_y <= r_bot);

            if (is_first_line && is_last_line) {
                float left_x = fminf(top_vx, bot_vx);
                float right_x = fmaxf(top_vx, bot_vx);
                if (rec->x + rec->w < left_x || rec->x > right_x) continue;
                c_start = get_char_index_at_x(rec, left_x - rec->x);
                c_end = get_char_index_at_x(rec, right_x - rec->x);
            } else if (is_first_line) {
                float start_x = top_vx;
                if (rec->x + rec->w < start_x) continue;
                c_start = get_char_index_at_x(rec, start_x - rec->x);
                c_end = rec->len;
            } else if (is_last_line) {
                float end_x = bot_vx;
                if (rec->x > end_x) continue;
                c_start = 0;
                c_end = get_char_index_at_x(rec, end_x - rec->x);
            } else {
                c_start = 0;
                c_end = rec->len;
            }

            if (c_end > c_start && c_start >= 0 && c_end <= rec->len) {
                NSString* s = [[NSString alloc] initWithBytes:&rec->text[c_start] length:(c_end - c_start) encoding:NSUTF8StringEncoding];
                if (s) {
                    if (last_doc_y > -9000.0f && fabs(rec->doc_y - last_doc_y) > 10.0f) {
                        if (fabs(rec->doc_y - last_doc_y) > 35.0f) {
                            [result appendString:@"\n\n"];
                        } else {
                            [result appendString:@"\n"];
                        }
                    } else if (last_doc_y > -9000.0f) {
                        [result appendString:@" "];
                    }
                    [result appendString:s];
                    last_doc_y = rec->doc_y;
                }
            }
        }
    }

    return result;
}

- (void)copySelectionToClipboard {
    NSString* s = selected_text_string();
    if ([s length] > 0) {
        NSPasteboard* pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:s forType:NSPasteboardTypeString];
    }
}

- (void)scrollWheel:(NSEvent *)event {
    if (g_callbacks.on_scroll) {
        // Both the finger phase and the kinetic momentum phase are honored
        // (mirrors idle.zig isGestureEnd). Momentum delivers its own event
        // stream, so redraws stay armed exactly while it is live and the
        // loop returns to idle the instant either phase ends.
        NSEventPhase phase = [event phase];
        NSEventPhase momentum = [event momentumPhase];
        if (phase == NSEventPhaseEnded || phase == NSEventPhaseCancelled ||
            momentum == NSEventPhaseEnded || momentum == NSEventPhaseCancelled) {
            g_callbacks.on_scroll(0.0f, 0.0f, -1, 1, [event timestamp] * 1000.0);
            // Damage: scroll-lock reset changes no pixels, so no repaint.
#ifdef TEST_HOOKS
            DBGLOG("EV scroll_end");
#endif
            return;
        }

        CGFloat dx = [event scrollingDeltaX];
        CGFloat dy = [event scrollingDeltaY];
        if (![event hasPreciseScrollingDeltas]) {
            dx *= 20.0;
            dy *= 20.0;
        }
        NSPoint win_pt = [event locationInWindow];
        NSPoint view_pt = [self convertPoint:win_pt fromView:nil];
        int hovered_block_id = -1;
        for (int i = 0; i < g_scrollable_block_count; i++) {
            ScrollableBlockRecord* b = &g_scrollable_blocks[i];
            if (view_pt.x >= b->x && view_pt.x <= b->x + b->w &&
                view_pt.y >= b->y && view_pt.y <= b->y + b->h) {
                hovered_block_id = b->id;
                break;
            }
        }
        g_callbacks.on_scroll((float)dx, (float)dy, hovered_block_id, (int)[event hasPreciseScrollingDeltas], [event timestamp] * 1000.0);
#ifdef TEST_HOOKS
        DBGLOG("EV scroll t=%llu dx=%.1f dy=%.1f hover=%d phase=%lu mom=%lu", dbg_t_ms(), dx, dy, hovered_block_id,
            (unsigned long)phase, (unsigned long)momentum);
#endif
    }
    // No direct invalidation here (#384): the Zig fold arms the 120Hz tick
    // and its fire is the single invalidation point (scroll-blit + exposed
    // strip, overshoot coalesced). Direct input redraws would double every
    // frame the timer already covers.
}

// Issue #315 removed zoom: pinch and double-tap smart magnify are gone.
// The view deliberately implements no magnify handlers, so the events
// fall through to the system default (nothing) instead of scaling text.

// Plain-letter bindings (#32) must never hijack modified combos: only
// bare keys reach on_key (Shift allowed: '?' needs it on US layouts;
// CapsLock/NumericPad are lock states, not combos, and pass through).
static inline BOOL key_combo_plain(NSUInteger flags) {
    NSUInteger f = flags & ~(NSEventModifierFlagCapsLock | NSEventModifierFlagNumericPad);
    return f == 0 || f == NSEventModifierFlagShift;
}

#ifdef TEST_HOOKS
// Modifier-gate contract probe (#32): 1 when this flag set reaches
// plain-letter bindings. Headless-safe: pure function, no AppKit state.
int platform_test_key_plain(unsigned long flags) {
    return key_combo_plain((NSUInteger)flags) ? 1 : 0;
}
#endif

- (void)keyDown:(NSEvent *)event {
    NSUInteger flags = [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;
    NSString* chars = [event charactersIgnoringModifiers];

    if (flags == NSEventModifierFlagCommand) {
        if ([chars isEqualToString:@"j"]) {
            // Heading outline picker (#48): native filterable panel.
            if (g_callbacks.on_outline_open) g_callbacks.on_outline_open();
            return;
        }
        if ([chars isEqualToString:@"c"]) {
            [self copySelectionToClipboard];
            return;
        }
        if ([chars isEqualToString:@"a"]) {
            [self selectAllDocument];
            return;
        }
        // Issue #315 removed zoom: Cmd+Plus/Minus/0 fall through to the
        // routing below like any other unbound Cmd combo (dropped).
    }

    // Modified combos never reach plain bindings (#32): Cmd combos returned
    // above; Ctrl/Alt/Cmd+Shift fall through to here and must be dropped.
    if ([chars length] > 0 && key_combo_plain(flags)) {
        unichar c = [chars characterAtIndex:0];
        // '?' arrives as '/' once Shift is ignored (US layout: Shift+/).
        // The cheat-sheet binding is '?', so restore it from the
        // modifier-aware characters. Layouts whose '?' needs no Shift are
        // unaffected (c is already '?', or never '/'-with-'?').
        if (c == '/') {
            NSString* withMod = [event characters];
            if ([withMod length] > 0 && [withMod characterAtIndex:0] == '?') c = '?';
        }
        int hovered_block_id = -1;
        for (int i = 0; i < g_scrollable_block_count; i++) {
            ScrollableBlockRecord* b = &g_scrollable_blocks[i];
            if (g_mouse_pos.x >= b->x && g_mouse_pos.x <= b->x + b->w &&
                g_mouse_pos.y >= b->y && g_mouse_pos.y <= b->y + b->h) {
                hovered_block_id = b->id;
                break;
            }
        }
        if (g_callbacks.on_key) {
            g_callbacks.on_key((int)c, hovered_block_id);
        }
#ifdef TEST_HOOKS
        DBGLOG("EV key c=%c scroll=%.0f", (char)c, g_scroll_y);
#endif
        // Damage: h/l nudge one hovered block -> its exact box only.
        // j/k/Space scroll and t theme-toggle repaint every pixel -> full.
        if ((c == 'h' || c == 'l') && hovered_block_id >= 0) {
            for (int i = 0; i < g_scrollable_block_count; i++) {
                ScrollableBlockRecord* b = &g_scrollable_blocks[i];
                if (b->id == hovered_block_id) {
                    invalidate_rect(NSInsetRect(NSMakeRect(b->x, b->y, b->w, b->h), -2.0f, -2.0f));
                    break;
                }
            }
        } else if (c == 'h' || c == 'l') {
            // No hovered block: scroll offsets unchanged, no repaint.
        } else {
            [self setNeedsDisplay:YES];
        }
    }
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    if (g_callbacks.on_resize) {
        g_callbacks.on_resize((int)newSize.width, (int)newSize.height);
    }
#ifdef TEST_HOOKS
    DBGLOG("EV resize_full %.0fx%.0f", newSize.width, newSize.height);
#endif
    [self setNeedsDisplay:YES];
}

// System appearance tracking (#47): fires live on every effectiveAppearance
// change (System Settings switch, auto sunset, per-app override). Window
// chrome updates synchronously here so there is no flash of the wrong theme;
// content follows via on_appearance (Zig clears any `t` override).
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    BOOL dark = appearance_is_dark(self.effectiveAppearance);
    // Window chrome follows the system, but the background belongs to the
    // app theme (#104): only paint it here before any Zig sync happened
    // (first launch); afterwards on_appearance -> onDraw re-syncs the
    // winning theme, so a `t` override is never flashed over.
    if (g_synced_theme_dark < 0) apply_window_appearance(dark);
    if (g_callbacks.on_appearance) g_callbacks.on_appearance(dark ? 1 : 0);
}

@end

// SIZE NOTE: no formal <NSApplicationDelegate>/<NSWindowDelegate> adoption.
// AppKit delivers delegate callbacks via respondsToSelector:, so the formal
// conformance only cost ~3.7 KB of protocol metadata. Behaviorally identical;
// zero new compiler warnings (verified).
@interface ReadAppDelegate : NSObject
// Heading outline picker (#48) handlers. Informal declarations only, like
// the window/app callbacks below — no protocol adoption per the SIZE NOTE.
- (NSInteger)numberOfRowsInTableView:(NSTableView*)tv;
- (id)tableView:(NSTableView*)tv objectValueForTableColumn:(NSTableColumn*)col row:(NSInteger)row;
- (void)controlTextDidChange:(NSNotification*)note;
- (BOOL)control:(NSControl*)control textView:(NSTextView*)tv doCommandBySelector:(SEL)cmd;
- (void)outlineJump:(id)sender;
@end

@implementation ReadAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [NSApp activateIgnoringOtherApps:YES];
#ifdef TEST_HOOKS
    // Instrumented-build tag: bump on every hooks rebuild so log forensics
    // can prove which binary wrote which launch. Keep in sync manually.
    DBGLOG("EV build tag=B6-row-span-gap");
#endif
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

// Dock-icon drop (issue #43): same validation funnel as window drops
// (informal delegate method, no protocol adoption per the SIZE NOTE).
- (BOOL)application:(NSApplication *)app openFile:(NSString *)filename {
    (void)app;
    if (!filename) return NO;
    read_open_file_url([NSURL fileURLWithPath:filename]);
    return YES;
}

// Heading outline picker (#48): table + search drive. Thin wrappers over
// the C implementation at end-of-file — logic lives there so the ObjC
// method/metadata footprint stays at these five.
- (NSInteger)numberOfRowsInTableView:(NSTableView*)tv {
    (void)tv;
    return g_outline_row_count;
}

- (id)tableView:(NSTableView*)tv objectValueForTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    (void)tv; (void)col;
    return outline_display_string(row);
}

- (void)controlTextDidChange:(NSNotification*)note {
    // Find field (issue #42): live search on every keystroke. The outline
    // search keeps its old path below.
    if ([note object] == g_find_field) {
        g_find_had_query = YES;
        NSString* q = [g_find_field stringValue];
        const char* p = [q UTF8String];
        if (g_callbacks.on_find_query) g_callbacks.on_find_query(p ? p : "", p ? (int)strlen(p) : 0);
        return;
    }
    outline_rebuild([g_outline_search stringValue]);
}

- (BOOL)control:(NSControl*)control textView:(NSTextView*)tv doCommandBySelector:(SEL)cmd {
    (void)tv;
    // Find field (issue #42): Enter/Shift+Enter cycle, Esc closes and
    // returns focus to the reading view.
    if (control == g_find_field) {
        if (cmd == @selector(insertNewline:)) {
            NSEvent* ev = [NSApp currentEvent];
            BOOL prev = ev && (([ev modifierFlags] & NSEventModifierFlagShift) != 0);
            if (g_callbacks.on_find_next) g_callbacks.on_find_next(prev ? 1 : 0);
            return YES;
        }
        if (cmd == @selector(cancelOperation:)) { read_find_close(); return YES; }
        return NO;
    }
    // Enter jumps; arrows are intentionally unhandled here — Tab reaches
    // the native list (full keyboard flow: type, Tab, arrows, Enter).
    if (control != g_outline_search) return NO;
    if (cmd == @selector(insertNewline:)) { outline_jump(); return YES; }
    return NO;
}

// Find panel close button (issue #42): hide, never destroy (informal
// delegate method, no protocol adoption per the SIZE NOTE). The main
// window keeps default behavior via the sender check.
- (BOOL)windowShouldClose:(id)sender {
    if (sender == g_find_panel) { read_find_close(); return NO; }
    return YES;
}

- (void)outlineJump:(id)sender {
    (void)sender;
    outline_jump();
}

// Display prefs (#30): Reduce Motion flips and re-activation re-read the
// OS state; display_push skips the Zig round-trip when nothing changed.
- (void)displayPrefsChanged:(NSNotification *)notification {
    (void)notification;
    display_push(0);
}

// Visibility changes are OS events, not wakeups: a single redraw on restore
// lets platform_draw_image re-arm any parked animation chain. While hidden,
// parked chains schedule nothing, so idle stays at zero wakeups.
- (void)windowDidDeminiaturize:(NSNotification *)notification {
    (void)notification;
#ifdef TEST_HOOKS
    DBGLOG("EV deminiaturize_full");
#endif
    [g_main_view setNeedsDisplay:YES];
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
    (void)notification;
#ifdef READ_ANIMATED_GIF
#ifdef TEST_HOOKS
    if (gif_window_visible()) DBGLOG("EV occlusion_full");
#endif
    if (gif_window_visible()) [g_main_view setNeedsDisplay:YES];
#else
    // Static-image ship build: no animation chains to re-arm, but a
    // visibility restore still gets one redraw via the same occlusion test
    // the animated driver used (AppKit may not redisplay on its own).
    BOOL vis = g_window && ![g_window isMiniaturized] && [g_window isVisible] &&
        (([g_window occlusionState] & NSWindowOcclusionStateVisible) != 0);
    if (vis) [g_main_view setNeedsDisplay:YES];
#endif
}

@end

int platform_init(const char* title, int width, int height, PlatformCallbacks callbacks) {
    g_callbacks = callbacks;

    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

    static ReadAppDelegate* delegate = nil;
    delegate = [[ReadAppDelegate alloc] init];
    [NSApp setDelegate:delegate];

    NSRect frame = NSMakeRect(0, 0, width, height);
    NSUInteger styleMask = NSWindowStyleMaskTitled |
                           NSWindowStyleMaskClosable |
                           NSWindowStyleMaskMiniaturizable |
                           NSWindowStyleMaskResizable |
                           NSWindowStyleMaskFullSizeContentView;

    g_window = [[NSWindow alloc] initWithContentRect:frame
                                           styleMask:styleMask
                                             backing:NSBackingStoreBuffered
                                               defer:NO];

    [g_window setTitle:[NSString stringWithUTF8String:title]];
    [g_window setTitlebarAppearsTransparent:YES];
    [g_window setTitleVisibility:NSWindowTitleHidden];
    // Native tabbing (#49): group multi-document windows into the system
    // tab bar. Two calls, no custom chrome; a single document shows no tab
    // bar (macOS default). See apply_native_tabbing at end-of-file.
    apply_native_tabbing(g_window);
    // Initial theme follows the system (#47): syncs window chrome now and
    // the Zig content theme via on_appearance below, so launch never flashes
    // the wrong palette. Same AGENTS.md palettes, just selected by the OS
    // (apply_window_appearance owns the background now, dark included).
    apply_window_appearance(appearance_is_dark(g_window.effectiveAppearance));
    if (callbacks.on_appearance)
        callbacks.on_appearance(appearance_is_dark(g_window.effectiveAppearance) ? 1 : 0);
    [g_window center];

    ReadView* view = [[ReadView alloc] initWithFrame:frame];
    g_main_view = view;  // for async image load → setNeedsDisplay callbacks
    // #389 (GPU): opaque compositing. The view is opaque (isOpaque YES)
    // and paints one full theme bg per pass, so the window is opaque too:
    // no layer-backed translucency, no whole-window composite.
    [g_window setOpaque:YES];
    [view setWantsLayer:NO];
    [g_window setContentView:view];
    // Window drag-and-drop target (issue #43): file URLs only.
    [view registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    [g_window setDelegate:delegate];

    // Main menu: App + Edit (+ Services) so Cmd+C/A route through the
    // responder chain with validateMenuItem: instead of relying only on
    // the view's keyDown fallback. Standard action names (copy:,
    // selectAll:) keep Services and key equivalents working.
    NSMenu* mainMenu = [[NSMenu alloc] initWithTitle:@"MainMenu"];
    NSMenuItem* appItem = [[NSMenuItem alloc] initWithTitle:@"Read" action:nil keyEquivalent:@""];
    NSMenu* appMenu = [[NSMenu alloc] initWithTitle:@"Read"];
    [appMenu addItemWithTitle:@"Quit Read" action:@selector(terminate:) keyEquivalent:@"q"];
    [appItem setSubmenu:appMenu];
    [mainMenu addItem:appItem];
    // File menu (issue #43): Open… carries Cmd+O through the responder
    // chain to the view's openDocument: (always enabled, like Select All).
    NSMenuItem* fileItem = [[NSMenuItem alloc] initWithTitle:@"File" action:nil keyEquivalent:@""];
    NSMenu* fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
    [fileMenu addItemWithTitle:@"Open…" action:@selector(openDocument:) keyEquivalent:@"o"];
    [fileItem setSubmenu:fileMenu];
    [mainMenu addItem:fileItem];
    NSMenuItem* editItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:nil keyEquivalent:@""];
    NSMenu* editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editMenu addItemWithTitle:@"Find..." action:@selector(find:) keyEquivalent:@"f"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Look Up" action:@selector(lookUpSelection:) keyEquivalent:@""];
    [editMenu addItemWithTitle:@"Search with Google" action:@selector(searchSelectionWithGoogle:) keyEquivalent:@""];
    [editMenu addItem:[NSMenuItem separatorItem]];
    NSMenu* servicesMenu = [[NSMenu alloc] initWithTitle:@"Services"];
    [NSApp setServicesMenu:servicesMenu];
    NSMenuItem* servicesItem = [[NSMenuItem alloc] initWithTitle:@"Services" action:nil keyEquivalent:@""];
    [servicesItem setSubmenu:servicesMenu];
    [editMenu addItem:servicesItem];
    [editItem setSubmenu:editMenu];
    [mainMenu addItem:editItem];
    [NSApp setMainMenu:mainMenu];
    [NSApp setServicesProvider:view];

    [g_window makeKeyAndOrderFront:nil];
    [g_window makeFirstResponder:view];

    // Display prefs (#30): push the initial pair (the size class may
    // already differ from default), and observe Reduce Motion flips +
    // re-activation (system size changes land live). A stale ReadZoomPercent
    // default from older builds is never read (issue #315).
    display_push(1);
    [[NSWorkspace sharedWorkspace].notificationCenter addObserver:delegate
                                                         selector:@selector(displayPrefsChanged:)
                                                             name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
                                                           object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:delegate
                                             selector:@selector(displayPrefsChanged:)
                                                 name:NSApplicationDidBecomeActiveNotification
                                               object:nil];

    return 0;
}

void platform_run_loop(void) {
    // Strictly OS blocking events: [NSApp run] parks the thread in the
    // kernel event wait until input, window, or scheduled-callback events
    // arrive. No spin, no polling loop, and no persistent frame clock exists
    // in this codebase, so a static screen costs zero wakeups (0% CPU).
    [NSApp run];
}

void platform_request_redraw(void) {
    if (g_window && [g_window contentView]) {
        [[g_window contentView] setNeedsDisplay:YES];
    }
}

// Damage tracking: submit an exact bounding box to the OS compositor
// instead of a full-screen redraw (cursor blink, keystroke line, GIF tick).
void platform_request_redraw_rect(float x, float y, float w, float h) {
    invalidate_rect(NSMakeRect(x, y, w, h));
}

// Scroll-blit path (#384): pure vertical scrolls copy the overlapping
// pixels instead of repainting them. scrollRect:by: shifts the backing
// store by the view-space delta (flipped view: scrolling down moves pixels
// up) and invalidates only the exposed strip; AppKit then asks for just
// that strip, which the Zig side paints from the y-shifted layout cache.
// A delta covering the view shares no pixels: fall back to full. Coalesced
// with the tick: the timer fire below is the single invalidation point for
// scroll + overshoot, so no frame pays two setNeedsDisplay calls.
// Pure plan for a scroll copy (no AppKit): unit-probed from the test
// binary (see --probe-scroll-plan) so CI pins the residue rules below
// without a window.
typedef struct { int use_copy; float copy_dy; float band_y; float band_h; } ScrollCopyPlan;
static ScrollCopyPlan scroll_copy_plan(float dy, float scale, float view_h, float overshoot) {
    ScrollCopyPlan p = { 0, 0.0f, 0.0f, 0.0f };
    if (dy == 0.0f || scale <= 0.0f) return p; // full: nothing moved / unknown grid
    if (overshoot != 0.0f) return p; // full: rubber-band translate shifts the whole scene
    if (!(view_h > 0.0f) || fabsf(dy) >= view_h) return p; // full: no shared pixels
    // Device-quantized copy: a fractional scrollRect shift resamples the
    // whole backing store, and the next frame copies the resampled pixels
    // again — drift that reads as residue. Copy by whole device pixels; the
    // seam sliver (at most half a device px between the quantized copy and
    // the exact-offset strip paint) is covered by the band below.
    float qdy = roundf(dy * scale) / scale;
    if (!(qdy > 0.0f || qdy < 0.0f)) return p; // full: a sub-device-pixel nudge (or non-finite input) repaints cheaply and exactly
    p.use_copy = 1;
    p.copy_dy = qdy;
    // Seam band: 2pt on the copy/strip boundary (the copy's far side is
    // exact — only the boundary disagrees with fresh paint). Flipped view
    // coords (origin top-left): scrolling down exposes the bottom strip,
    // so the seam sits atop it; scrolling up mirrors.
    float seam_h = 2.0f;
    if (qdy > 0.0f) p.band_y = view_h - fabsf(qdy) - seam_h;
    else p.band_y = fabsf(qdy);
    if (p.band_y < 0.0f) p.band_y = 0.0f;
    p.band_h = seam_h;
    return p;
}
void platform_request_scroll(float old_scroll_y, float new_scroll_y) {
    NSView* v = damage_target_view();
    if (!v) return;
    float dy = new_scroll_y - old_scroll_y; // scroll coords: down positive
    float h = (float)v.bounds.size.height;
    float w = (float)v.bounds.size.width;
    if (dy == 0.0f) return; // settled present: nothing moved, no invalidation
    ScrollCopyPlan plan = scroll_copy_plan(dy, g_output_scale, h, g_overshoot);
    if (!plan.use_copy || w <= 0.0f) {
        [v setNeedsDisplay:YES];
        return;
    }
    // scrollRect is in view coords (flipped here: origin top-left). Pixels
    // move opposite the scroll: content scrolled down by dy shows rows from
    // dy pixels above, so the copy shifts by -dy.
    [v scrollRect:v.bounds by:NSMakeSize(0.0f, -plan.copy_dy)];
    // scrollRect invalidates the exposed strip itself; the seam band above
    // repaints the boundary the quantized copy and the exact-offset layout
    // paint from opposite sides of, so a fringe can neither survive this
    // frame nor propagate into the next copy.
    if (plan.band_h > 0.0f) invalidate_rect(NSMakeRect(0.0f, plan.band_y, w, plan.band_h));
}

// ---------------------------------------------------------------------------
// Scroll smoothing driver: a 120Hz runloop timer (CoreFoundation only — no
// new framework) that eases the displayed offset toward the Zig-side
// target. The timer exists only while unsettled: platform_smooth_kick
// creates it, and each fire parks it when on_tick reports settled, so a
// static screen keeps zero wakeups (0% CPU), same as before.
// ---------------------------------------------------------------------------
static CFRunLoopTimerRef g_smooth_timer = NULL;
static CFAbsoluteTime g_smooth_last = 0;
// Last scroll/overshoot the compositor actually consumed. The fire below is
// the single invalidation point per frame (#384): overshoot-only decay and
// scroll steps coalesce into one setNeedsDisplay, and a parked-timer frame
// whose offsets never moved invalidates nothing at all.
static float g_drawn_scroll_y = 0.0f;
static float g_drawn_overshoot = 0.0f;

static void smooth_timer_fire(CFRunLoopTimerRef timer, void* info) {
    (void)timer; (void)info;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double dt_ms = (now - g_smooth_last) * 1000.0;
    g_smooth_last = now;
    if (dt_ms < 0.0) dt_ms = 0.0;
    if (dt_ms > 50.0) dt_ms = 50.0; // clamped: menu-drag stalls must not teleport
    float scroll_before = g_scroll_y;
    int more = 0;
    if (g_callbacks.on_tick) more = g_callbacks.on_tick((float)dt_ms);
    if (!more && g_smooth_timer) {
        CFRunLoopTimerInvalidate(g_smooth_timer);
        CFRelease(g_smooth_timer);
        g_smooth_timer = NULL;
    }
    // Single invalidation (#384): the blit covers a moved scroll (pixels
    // shifted + exposed strip invalidated); overshoot decay joins the same
    // frame instead of paying a second setNeedsDisplay. Skip entirely when
    // more==0 and neither offset moved since the last consumed frame.
    if (g_scroll_y != scroll_before) {
        platform_request_scroll(scroll_before, g_scroll_y);
    } else if (g_overshoot != g_drawn_overshoot || g_scroll_y != g_drawn_scroll_y) {
        NSView* v = damage_target_view();
        if (v) [v setNeedsDisplay:YES];
    } else if (more) {
        NSView* v = damage_target_view();
        if (v) [v setNeedsDisplay:YES];
    }
    g_drawn_scroll_y = g_scroll_y;
    g_drawn_overshoot = g_overshoot;
}

void platform_smooth_kick(void) {
    if (g_smooth_timer || !g_callbacks.on_tick) return; // already easing
    g_smooth_last = CFAbsoluteTimeGetCurrent();
    CFRunLoopTimerContext ctx = {0, NULL, NULL, NULL, NULL};
    g_smooth_timer = CFRunLoopTimerCreate(NULL, g_smooth_last + 1.0 / 120.0, 1.0 / 120.0,
                                          0, 0, smooth_timer_fire, &ctx);
    if (g_smooth_timer)
        CFRunLoopAddTimer(CFRunLoopGetMain(), g_smooth_timer, kCFRunLoopCommonModes);
}

#ifdef TEST_HOOKS
// Headless test hooks (damage/selection parity tests): inject a synthetic
// pending-damage rect and read back the rebuilt text-record count.
static BOOL g_test_damage_valid = NO;
static NSRect g_test_damage; // zero-initialized == NSZeroRect
void platform_set_test_damage(float x, float y, float w, float h, int valid) {
    g_test_damage = NSMakeRect(x, y, w, h);
    g_test_damage_valid = valid ? YES : NO;
}
int platform_text_record_count(void) { return g_text_record_count; }
// Image draws this pass, for the scroll-sweep profiler. Shape hits/misses
// and atlas flushes come from platform_glyph_cache_stats.
static unsigned long g_test_image_draws = 0;
unsigned long platform_test_image_draws(void) { return g_test_image_draws; }
// Forced output scale for headless renders (0 = auto 1x). Lets hooks route
// platform_draw_text through the live Retina atlas path (shape + rasterize
// + coverage-mask blits) so per-frame pixel behavior can be diffed.
static float g_test_scale = 0.0f;
void platform_set_test_scale(float s) { g_test_scale = s; }
// Headless scroll for --scroll in the drag/fresh harnesses (fix-round 4):
// onDraw syncs g_scroll_y from g_app.scroll_y, but the drag harness sets
// each phase's damage from selection boxes computed BEFORE render_fn runs
// — with a stale zero scroll those boxes (doc_y - 0) miss the damage
// union, and fresh --select renders at scroll 0 while sweep gestures are
// doc-space at --scroll N. Syncing here puts damage, records, and wash in
// the swept coordinate space on every phase. Live path unaffected (the
// hook only runs headless; drawRect syncs from the real scroller).
void platform_set_test_scroll(float scroll_y) {
    g_scroll_y = scroll_y;
    g_hover_link_hash = 0;
}
float platform_test_scroll_synced(void) { return g_scroll_y; }
void platform_set_test_selection(float x1, float y1, float x2, float y2, int enable) {
    // Doc-space endpoints (issue #55 pin: --select takes document coords);
    // #314 readers resolve the owning block live per read, so the hook
    // stores raw coordinates with nothing to go stale.
    g_select_start = NSMakePoint(x1, y1);
    g_select_end = NSMakePoint(x2, y2);
    g_select_anchor = g_select_start;
    g_has_selection = enable ? YES : NO;
    g_selection_mode = enable ? 1 : 0;
    g_select_all = NO;
}

// Copy-button ghost probe: park the hover point headlessly so the button
// paints in screenshots (mouseMoved never fires headless).
void platform_set_test_hover(float x, float y) {
    g_mouse_pos = NSMakePoint(x, y);
}

// Damage-contract query: the rect a visibility flip would invalidate for
// a block frame (bx,by,bw,bh). Stateless (no registered blocks needed),
// so headless probes can assert it pre-render; stdout carries it out.
void platform_test_button_damage(float bx, float by, float bw, float bh,
                                 float* ox, float* oy, float* ow, float* oh) {
    CodeBlockRecord tmp;
    tmp.x = bx; tmp.y = by; tmp.w = bw; tmp.h = bh;
    tmp.text = ""; tmp.len = 0;
    NSRect d = copy_button_damage_rect(&tmp);
    if (ox) *ox = d.origin.x;
    if (oy) *oy = d.origin.y;
    if (ow) *ow = d.size.width;
    if (oh) *oh = d.size.height;
}
#endif

// Returns the dirty rect AppKit reported for the in-progress draw, for
// compositor culling in the Zig draw callback. 0 = no pending damage.
int platform_get_pending_damage(float* x, float* y, float* w, float* h) {
#ifdef TEST_HOOKS
    if (g_test_damage_valid) {
        if (x) *x = g_test_damage.origin.x;
        if (y) *y = g_test_damage.origin.y;
        if (w) *w = g_test_damage.size.width;
        if (h) *h = g_test_damage.size.height;
        return 1;
    }
#endif
    if (!g_pending_dirty_valid) return 0;
    if (x) *x = g_pending_dirty.origin.x;
    if (y) *y = g_pending_dirty.origin.y;
    if (w) *w = g_pending_dirty.size.width;
    if (h) *h = g_pending_dirty.size.height;
    return 1;
}

void platform_sync_overshoot(float overshoot) {
    g_overshoot = overshoot;
    // No invalidation here: the 120Hz tick fire is the single invalidation
    // point (#384) and coalesces overshoot decay with the scroll frame.
}

void platform_sync_scroll(float scroll_y) {
    // A scroll without mouse motion leaves the hover URL stale (#101):
    // drop it; the draw-time box check re-highlights correctly this same
    // frame and mouseMoved re-establishes URL hover on the next move.
    if (scroll_y != g_scroll_y) g_hover_link_hash = 0;
    g_scroll_y = scroll_y;
    g_drawn_scroll_y = scroll_y;
}

void platform_set_scroll_info(float scroll_y, float max_scroll_y, float view_h) {
    g_scroll_y = scroll_y;
    g_max_scroll_y = max_scroll_y;
    g_view_h = view_h;
}

// Thumb top for the current scroll offset; 0 when nothing scrolls.
static float scrollbar_thumb_y(void) {
    if (g_max_scroll_y <= 0.0f) return 0.0f;
    float p = g_scroll_y / g_max_scroll_y;
    if (p < 0.0f) p = 0.0f;
    if (p > 1.0f) p = 1.0f;
    return p * (g_view_h - SCROLLBAR_THUMB_H);
}

static BOOL scrollbar_hit(NSPoint view_pt, float view_w) {
    return g_max_scroll_y > 0.0f && view_pt.x >= view_w - SCROLLBAR_HIT_W;
}

// Map a drag pointer at view height y to an absolute scroll target and
// hand it to Zig (which clamps and owns scroll_y). Track clicks center
// the thumb on the cursor; thumb grabs keep the grab offset (no jump).
static void scrollbar_drag_to(float y) {
    float travel = g_view_h - SCROLLBAR_THUMB_H;
    if (travel <= 0.0f || !g_callbacks.on_scroll_to) return;
    float p = (y - g_scrollbar_grab_delta) / travel;
    if (p < 0.0f) p = 0.0f;
    if (p > 1.0f) p = 1.0f;
    g_callbacks.on_scroll_to(p * g_max_scroll_y);
}

void platform_draw_rect(float x, float y, float w, float h, unsigned char r, unsigned char g, unsigned char b, unsigned char a) {
    if (!g_current_cg_context) return;
    CGContextRef ctx = g_current_cg_context;

    // Contained: fills run mid-frame between text runs, and the #389 batch
    // primes one fill color per group — an uncontained set here recolors
    // every later same-group run until the next group change (e.g. code
    // text after its background). Pixels are identical; only the state
    // leak is removed.
    CGContextSaveGState(ctx);
    CGContextSetRGBFillColor(ctx, r / 255.0f, g / 255.0f, b / 255.0f, a / 255.0f);
    CGContextFillRect(ctx, CGRectMake(x, y, w, h));
    CGContextRestoreGState(ctx);
}

void platform_register_code_block(float x, float y, float w, float h, const char* code_text, int code_len) {
    if (g_code_block_count >= MAX_CODE_BLOCKS) return;
    CodeBlockRecord* b = &g_code_blocks[g_code_block_count++];
    b->x = x;
    b->y = y;
    b->w = w;
    b->h = h;
    // Borrow, never copy (issue #388): caller bytes (DrawCommand.text over
    // the mmap/doc) outlive the frame's records, which reset every draw.
    b->text = (code_text && code_len > 0) ? code_text : "";
    b->len = (code_text && code_len > 0) ? code_len : 0;
}

void platform_register_scrollable_block(int block_id, float x, float y, float w, float h, float max_scroll_x, float scroll_x) {
    if (g_scrollable_block_count >= MAX_SCROLLABLE_BLOCKS) return;
    g_scrollable_blocks[g_scrollable_block_count++] = (ScrollableBlockRecord){
        .id = block_id,
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .max_scroll_x = max_scroll_x,
        .scroll_x = scroll_x,
    };
}

void platform_begin_clip(float x, float y, float w, float h) {
    if (!g_current_cg_context) return;
    CGContextSaveGState(g_current_cg_context);
    CGContextClipToRect(g_current_cg_context, CGRectMake(x, y, w, h));
}

void platform_end_clip(void) {
    if (!g_current_cg_context) return;
    CGContextRestoreGState(g_current_cg_context);
}

// Record quad for mouse text selection & copying (anchored to document Y).
// noinline: called from 4 sites (register/draw/legacy); one shared copy keeps
// __TEXT off the next page boundary (binary budget < 200 KiB).
static __attribute__((noinline)) void record_text_quad(const char* text, int len, float x, float y, float w, float h,
                             float font_size, int is_bold, int is_italic, int is_mono, int is_heading,
                             const char* link_url, int link_url_len) {
    if (g_text_record_count >= MAX_QUAD_RECORDS) return;
    QuadTextRecord* rec = &g_text_records[g_text_record_count++];
    rec->x = x;
    rec->doc_y = y + g_scroll_y;
    rec->w = w;
    rec->h = h;
    rec->font_size = font_size;
    rec->is_bold = is_bold;
    rec->is_italic = is_italic;
    rec->is_mono = is_mono;
    rec->is_heading = is_heading;
    int copy_len = len < 511 ? len : 511;
    memcpy(rec->text, text, copy_len);
    rec->text[copy_len] = '\0';
    rec->len = copy_len;

    int copy_url = (link_url && link_url_len > 0) ? (link_url_len < 255 ? link_url_len : 255) : 0;
    if (copy_url > 0) {
        memcpy(rec->link_url, link_url, copy_url);
        rec->link_url[copy_url] = '\0';
    } else {
        rec->link_url[0] = '\0';
    }
    rec->link_url_len = copy_url;
}

// Record-only registration for culled text runs: the selection/hover/link
// model (g_text_records) must be rebuilt on EVERY draw, including partial
// damage draws that skip pixels. Uses the same shaping cache as the draw
// path (measure-only, no rasterize) so records match drawn runs exactly.
// Regression guard: src/layout/damage.zig documents the invariant.
void platform_register_text_run(const char* text, int len, float x, float y, float w, float h, float font_size, int is_bold, int is_italic, int is_mono, int is_heading, const char* link_url, int link_url_len) {
    if (!text || len <= 0) return;
    // Measure-only: a miss shapes exactly once (cached thereafter), so the
    // recorded width matches the draw path's shaped width in all cases.
    ShapedEntry* e = shape_run(text, len, font_size, is_bold, is_italic, is_mono, is_heading, 0);
    float rec_w = w, rec_h = h;
    if (e && e->line) {
        rec_w = e->w;
        rec_h = e->h;
    }
    record_text_quad(text, len, x, y, rec_w, rec_h, font_size,
                     is_bold, is_italic, is_mono, is_heading, link_url, link_url_len);
    // Culled link runs draw no pixels but must advance the underline
    // continuation (#101) with the same shaped width, so a partial-damage
    // draw bridges its visible words exactly like a full draw.
    if (link_url && link_url_len > 0) {
        link_underline_track(link_url, link_url_len, x, y, rec_w, font_size,
                             link_run_hovered(x, y, rec_w, rec_h));
    } else {
        g_last_ul.valid = NO;
    }
}

// Visited-link memory (issue #25): FNV-1a hashes of opened URLs in a small
// BSS ring (no allocation, no ordering). A collision only mis-tints a link;
// slots start zeroed and no non-empty URL hashes to zero in practice.
#define VISITED_LINK_CAP 64
static uint64_t g_visited_links[VISITED_LINK_CAP];
static int g_visited_next = 0;

static uint64_t link_url_hash(const char* url, int url_len) {
    uint64_t h = 0xcbf29ce484222325ULL;
    for (int i = 0; i < url_len; i++) {
        h ^= (unsigned char)url[i];
        h *= 0x100000001b3ULL;
    }
    return h;
}

static void mark_link_visited(const char* url) {
    if (!url || !url[0]) return;
    g_visited_links[g_visited_next] = link_url_hash(url, (int)strlen(url));
    g_visited_next = (g_visited_next + 1) % VISITED_LINK_CAP;
}

int platform_link_visited(const char* url, int url_len) {
    if (!url || url_len <= 0) return 0;
    uint64_t h = link_url_hash(url, url_len);
    for (int i = 0; i < VISITED_LINK_CAP; i++) {
        if (g_visited_links[i] == h) return 1;
    }
    return 0;
}

// Link hover at draw time (issue #25): the same box the mouseMoved record
// scan uses, evaluated on view coords (draw-time x/y are already view
// coords: record_text_quad re-anchors doc_y = y + g_scroll_y).
static inline BOOL link_run_hovered(float x, float y, float w, float h) {
    if (w <= 0.0f || h <= 0.0f) return NO;
    return g_mouse_pos.x >= x && g_mouse_pos.x <= x + w &&
           g_mouse_pos.y >= y && g_mouse_pos.y <= y + h;
}

// Continuous link underline (issue #101): words of one link arrive as
// separate runs, which used to underline per-word with a gap over every
// space. Consecutive runs of the same URL on the same baseline extend one
// shared rule across the gap; hovering any word highlights the whole link
// (g_hover_link_url, set by mouseMoved) at a uniform thickness.
// Continuation test shared by the draw and register paths: returns the
// previous rule's right edge when the gap [prev_end, x) belongs to the
// same rule, else -1. Unifies hover first (any word hovered => whole URL
// hovered, read back from g_last_ul.hovered by the draw path), then
// advances the continuation state, so culled (register-only) runs keep
// partial-damage draws bridged identically.
static float link_underline_track(const char* url, int url_len, float x, float y, float w, float font_size, BOOL hovered) {
    uint64_t h = (url && url_len > 0) ? link_url_hash(url, url_len) : 0;
    hovered = hovered || (h != 0 && h == g_hover_link_hash);
    float gap_from = -1.0f;
    if (h != 0 && g_last_ul.valid && h == g_last_ul.hash &&
        g_last_ul.font_size == font_size && fabsf(y - g_last_ul.y) < 0.5f &&
        x >= g_last_ul.x_end && x - g_last_ul.x_end < font_size * 1.0f) {
        gap_from = g_last_ul.x_end;
        hovered = hovered || g_last_ul.hovered;
    }
    g_last_ul.hash = h;
    g_last_ul.y = y;
    g_last_ul.x_end = x + w;
    g_last_ul.font_size = font_size;
    g_last_ul.hovered = hovered;
    g_last_ul.valid = (h != 0);
    return gap_from;
}

// Link underline (issue #25): a rule just below the baseline in the run's
// own color (visited substitution is already applied by the caller), 2px
// while hovered. Font-size-relative geometry matches on 1x, 2x, and
// headless captures without extra CoreText queries.
static void draw_link_underline(CGContextRef ctx, float x, float y, float w, float font_size, BOOL hovered, const char* url, int url_len) {
    if (w <= 0.0f || font_size <= 0.0f) return;
    float gap_from = link_underline_track(url, url_len, x, y, w, font_size, hovered);
    hovered = g_last_ul.hovered; // unified hover: whole link, one thickness
    float uy = y + font_size * 0.85f + fmaxf(1.5f, font_size * 0.10f);
    float th = hovered ? 2.0f : 1.0f;
    if (gap_from >= 0.0f && gap_from < x)
        CGContextFillRect(ctx, CGRectMake(gap_from, uy, x - gap_from, th));
    CGContextFillRect(ctx, CGRectMake(x, uy, w, th));
}

// Legacy direct text draw with a fresh explicit-color line (pixel-identical
// to the pre-atlas renderer). Records the run only when do_record is set, so
// callers that already recorded with shaped dims never double-record.
static __attribute__((noinline)) void draw_text_legacy(CGContextRef ctx, const char* text, int len, float x, float y, float font_size, int is_bold, int is_italic, int is_mono, int is_heading, unsigned char r, unsigned char g, unsigned char b, unsigned char a, int do_record, const char* link_url, int link_url_len) {
    NSString* str = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
    if (!str) return;
    NSFont* nsFont = get_font_for_style(font_size, is_bold, is_italic, is_mono, is_heading);
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGFloat components[4] = { r / 255.0f, g / 255.0f, b / 255.0f, a / 255.0f };
    CGColorRef fontColor = CGColorCreate(colorSpace, components);
    int is_rtl = run_has_rtl(text, len);
    float kern = is_rtl ? 0.0f : heading_kern_pts(font_size, is_heading);
    CTLineRef ctLine = ctline_with_font(str, nsFont, fontColor, kern);
    float sx = 1.0f;
    float ul_w = -1.0f;
    float ul_h = 0.0f;
    if (ctLine && (do_record || is_rtl)) {
        // Uncacheable run: measure for the record. The shaped call site
        // already recorded exact dims, so it passes do_record=0 and skips
        // these two CoreText queries on every 1x frame (RTL runs still
        // measure once to fit overflowing glyphs inside the layout slot).
        CGFloat ascent, descent, leading;
        double measuredWidth = CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading);
        double trailing = CTLineGetTrailingWhitespaceWidth(ctLine);
        float raw_w = (float)(measuredWidth + trailing);
        if (is_rtl) {
            sx = rtl_fit_scale(text, len, raw_w, font_size, is_bold, is_italic, is_mono, is_heading);
        }
        if (do_record) {
            ul_w = raw_w * sx;
            ul_h = (float)(ascent + descent);
            record_text_quad(text, len, x, y, ul_w, ul_h,
                             font_size, is_bold, is_italic, is_mono, is_heading, link_url, link_url_len);
        }
    }
    if (ctLine) {
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, x, y + font_size * 0.85f);
        CGContextScaleCTM(ctx, sx, -1.0f);
        CGContextSetTextPosition(ctx, 0, 0);
        CTLineDraw(ctLine, ctx);
        CGContextRestoreGState(ctx);
        // Uncacheable link runs underline here (the shaped path's caller
        // draws its own from cache dims, so do_record=0 stays quiet).
        if (ul_w >= 0.0f && link_url && link_url_len > 0) {
            CGContextSetRGBFillColor(ctx, r / 255.0f, g / 255.0f, b / 255.0f, a / 255.0f);
            draw_link_underline(ctx, x, y, ul_w, font_size, link_run_hovered(x, y, ul_w, ul_h), link_url, link_url_len);
        }
        CFRelease(ctLine);
    }
    CGColorRelease(fontColor);
    CGColorSpaceRelease(colorSpace);
}

// 1x tinted white-mask path (#389 GPU): the atlas holds white coverage
// masks, which tint to ANY run color via ClipToMask + FillRect — the same
// GPU-textured path the 2x blit always used (the dim-glyph incident that
// banned fill-color CTLines never applied to masks: the color enters via
// FillRect, not via the line's own attributes). Blits only when the dest
// scale matches the 2x raster: on 1x a downsampled blit under a damage
// clip resamples differently than the same blit unclipped (CoreGraphics
// rounds masked blits under a clip up to 1 LSB differently), so
// incremental drag repaints never matched fresh renders pixel-exactly
// (2026-10 drag-back residue across every gesture, extend phase included).
// 1x falls back to the legacy direct draw below (pixel-identical to the
// pre-atlas renderer). Under the caller's primed fill color (no state sets
// — the whole group composites as one GPU batch). Falls back to 0 when
// there is no raster.
static inline int blit_tinted_mask_batched(CGContextRef ctx, ShapedEntry* e,
        float x, float y, float font_size) {
    if (!e || e->aw == 0 || !e->slice) return 0;
    if (g_output_scale < 1.5f) return 0; // 1x: legacy direct (clip-parity)
    float dest_x = roundf(x * g_output_scale) / g_output_scale;
    float dest_y = roundf((y + font_size * 0.85f - e->ascent) * g_output_scale) / g_output_scale;
    CGRect dest = CGRectMake(dest_x, dest_y,
        (float)e->aw / (float)RASTER_SCALE, (float)e->ah / (float)RASTER_SCALE);
    // ClipToMask INTERSECTS the current clip: without this save/restore the
    // first run's mask would narrow the shared batch clip to its own rect
    // and every later same-group run would paint into the (usually empty)
    // intersection — Retina frames showed only the first run per color
    // group, and fills after text vanished the same way (2026-10). The
    // hoisted fill color + interpolation survive the restore (set above the
    // save), so the group's state churn stays hoisted; only the clip is
    // per-run. Bare save/restore sets no state, so the GPU batch is kept.
    CGContextSaveGState(ctx);
    CGContextClipToMask(ctx, dest, e->slice);
    CGContextFillRect(ctx, dest);
    CGContextRestoreGState(ctx);
    return 1;
}

// Diagnostic bypasses (idempotence tier isolation; REMOVED before merge):
// force the legacy direct paint paths at any scale to name a divergent
// raster cache tier. BSS globals (zero file bytes); the setter is
// TEST_HOOKS-gated. Ship reads fold to the constant shape (always 0).
static int g_pill_direct = 0;
static int g_shape_direct = 0;
#ifdef TEST_HOOKS
void platform_set_test_bypass(int pill_direct, int shape_direct) {
    g_pill_direct = pill_direct;
    g_shape_direct = shape_direct;
}
#endif

// Group id for the per-frame fill-color batcher below: runs sharing one
// group paint under a single hoisted SetFillColor (no state churn between
// runs), which is what lets the GPU batch the textured quads. Opaque text
// (a==255) collapses to RGB-only identity; translucent runs keep their
// alpha in the key.
static inline uint32_t run_color_group(unsigned char r, unsigned char g, unsigned char b, unsigned char a) {
    if (a == 255) return ((uint32_t)r << 16) | ((uint32_t)g << 8) | b;
    return 0xFF000000u | ((uint32_t)(r ^ g ^ b ^ a) << 16) | ((uint32_t)a << 8) | 0x01u;
}

// Batched text-run draw (#389 GPU): consecutive same-color runs share one
// primed fill color + interpolation (hoisted here — the per-run
// SetFillColor churn the issue calls out is gone); a group change
// re-primes once. Each run still saves/restores around its own ClipToMask
// (see blit_tinted_mask_batched): the save sets no state, so the GPU batch
// is kept, while the clip never leaks across runs. Link underlines ride
// the primed color (they use the run's own color), so they set no state
// either. Behavior-neutral: priming sets the same values the unbatched
// blit set, and the group closes (Restore) at pass end via
// platform_batch_end.
static int g_batch_open = 0;
static uint32_t g_batch_group = 0xFFFFFFFFu;

void platform_batch_end(void) {
    if (!g_batch_open) return;
    g_batch_open = 0;
    g_batch_group = 0xFFFFFFFFu;
    if (!g_current_cg_context) return;
    CGContextRestoreGState(g_current_cg_context);
}

// Pixels-only shaped-run draw under the current batch group. Records
// nothing (the caller records exactly once before calling); returns 1 on
// the textured-quad path, 0 when the caller must draw direct (legacy).
static int draw_run_batched(CGContextRef ctx, ShapedEntry* e,
        float x, float y, float font_size,
        unsigned char r, unsigned char g, unsigned char b, unsigned char a) {
    uint32_t grp = run_color_group(r, g, b, a);
    if (!g_batch_open || grp != g_batch_group) {
        if (g_batch_open) CGContextRestoreGState(ctx);
        CGContextSaveGState(ctx);
        CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
        CGContextSetRGBFillColor(ctx, r / 255.0f, g / 255.0f, b / 255.0f, a / 255.0f);
        g_batch_open = 1;
        g_batch_group = grp;
    }
    return blit_tinted_mask_batched(ctx, e, x, y, font_size);
}

void platform_draw_text(const char* text, int len, float x, float y, float font_size, int is_bold, int is_italic, int is_mono, int is_heading, unsigned char r, unsigned char g, unsigned char b, unsigned char a, const char* link_url, int link_url_len) {
    if (!g_current_cg_context || len <= 0 || !text) return;
    CGContextRef ctx = g_current_cg_context;
#ifdef TEST_HOOKS
    // Diagnostic run tracer (test binary only, env-gated): FNV over the blitted
    // mask texels + blit geometry per run per pass, to name a warm-cache
    // paint divergence. Active only with READ_TRACE_RUNS=1 in the env.
    static int trace_runs = -1;
    if (trace_runs < 0) trace_runs = getenv("READ_TRACE_RUNS") ? 1 : 0;
#define TRACE_RUN(e_, via_) do { \
    if (trace_runs && (e_)) { \
        unsigned long long _h = 1469598103934665603ull; \
        if ((e_)->slice && g_atlas_px) { \
            for (int _yy = 0; _yy < (e_)->ah; _yy++) \
                for (int _xx = 0; _xx < (e_)->aw; _xx++) { \
                    _h ^= g_atlas_px[((e_)->ay + _yy) * ATLAS_PX + ((e_)->ax + _xx)]; \
                    _h *= 1099511628211ull; \
                } \
        } \
        char _tb[13]; int _tn = len < 12 ? len : 12; \
        memcpy(_tb, text, _tn); _tb[_tn] = '\0'; \
        float _dx = roundf(x * g_output_scale) / g_output_scale; \
        float _dy = roundf((y + font_size * 0.85f - (e_)->ascent) * g_output_scale) / g_output_scale; \
        fprintf(stderr, "TRACERUN txt=%s via=%s aw=%d ah=%d asc=%.3f dx=%.2f dy=%.2f maskfnv=%llx slice=%p\n", \
            _tb, via_, (e_)->aw, (e_)->ah, (double)(e_)->ascent, (double)_dx, (double)_dy, _h, (void*)(e_)->slice); \
    } \
} while (0)
#else
#define TRACE_RUN(e_, via_) do {} while (0)
#endif
    // A non-link run breaks link-underline continuation (#101): without
    // this a link resuming after an intervening word would bridge over it.
    if (!link_url || link_url_len <= 0) g_last_ul.valid = NO;

    // Shaping economy: shape on every scale; rasterize only where the
    // blit is pixel-exact (2x dest). On 1x the tinted-mask blit is
    // gated off (clip-parity, see blit_tinted_mask_batched), so pass 0
    // and skip the atlas churn the pre-#389 renderer avoided.
    ShapedEntry* e = shape_run(text, len, font_size, is_bold, is_italic, is_mono, is_heading,
                               (g_output_scale > 1.5f) ? 1 : 0);
    if (e && e->line) {
        // Record EXACTLY ONCE per call with shaped dims; every branch below
        // is pixels-only (regression: an earlier fall-through recorded twice).
        record_text_quad(text, len, x, y, e->w, e->h, font_size,
                         is_bold, is_italic, is_mono, is_heading, link_url, link_url_len);
        // Per-frame render is ONE retained slice blit: no shaping, no copy,
        // no allocation, no CPU compositing. On 2x dests the white-mask
        // raster tints to any run color via FillRect (textured quads);
        // on 1x the blit above declines (clip-parity) and the run falls
        // through to the legacy direct draw below (pixel-identical to
        // the pre-atlas renderer) instead of re-shaping per frame.
        // Batched: consecutive same-color runs share one primed fill color
        // (no per-run SaveGState/SetFillColor/Restore — the state churn the
        // issue calls out). Link underlines ride the primed color.
        // g_shape_direct is the tier-isolation bypass (test binary only).
        if (!g_shape_direct && draw_run_batched(ctx, e, x, y, font_size, r, g, b, a)) {
            // Shaped link runs underline here (issue #25); the uncacheable
            // path below is covered inside draw_text_legacy instead.
            if (link_url && link_url_len > 0) {
                draw_link_underline(ctx, x, y, e->w, font_size, link_run_hovered(x, y, e->w, e->h), link_url, link_url_len);
            }
            TRACE_RUN(e, "blit");
            return; // textured quad done: no shaping, no CPU compositing
        }
        // 1x destination (or missing slice): legacy pixels, no re-record.
        // NOTE: drawing the cached font-only line via the context fill color
        // was measured rendering every glyph dim (0 bright pixels over a full
        // document vs ~27k on the explicit-color path), so that shortcut
        // stays removed until the cause is understood. The shaping cache
        // still serves measure/hit-test paths with zero re-shape cost.
        // (2026-10: the 1x tinted-mask blit lived here briefly and was
        // reverted — downsampled blits under a damage clip never matched
        // fresh renders pixel-exactly. See blit_tinted_mask_batched.)
        platform_batch_end();
        draw_text_legacy(ctx, text, len, x, y, font_size, is_bold, is_italic, is_mono, is_heading,
                         r, g, b, a, 0, link_url, link_url_len);
        if (link_url && link_url_len > 0) {
            CGContextSetRGBFillColor(ctx, r / 255.0f, g / 255.0f, b / 255.0f, a / 255.0f);
            draw_link_underline(ctx, x, y, e->w, font_size, link_run_hovered(x, y, e->w, e->h), link_url, link_url_len);
        }
        TRACE_RUN(e, "legacy");
        return;
    }

    // Uncacheable run (>510 bytes): legacy pixels + record.
    platform_batch_end();
    draw_text_legacy(ctx, text, len, x, y, font_size, is_bold, is_italic, is_mono, is_heading,
                     r, g, b, a, 1, link_url, link_url_len);
}

// ---------------------------------------------------------------------------
// Image Cache: async load (+ animated GIF frame cycling under
// READ_ANIMATED_GIF; ship builds decode frame 0 as a still)
// ---------------------------------------------------------------------------

typedef struct {
    char     url[512];
    // Retained source for on-demand frame faults (#390: frames past 0
    // decode at display time, not at load). NULL for vector rasters and
    // single-frame stills; released when the record is freed.
    CGImageSourceRef src;
    // Resolved load path (file URL string or remote URL, NUL-terminated):
    // stored at record creation so arrivals and re-kicks never re-resolve
    // (#390: one resolve per record lifetime, not per draw/size/arm call)
    // and size queries hit without any NSString alloc (#387).
    char     resolved[1024];
    // Decoded frames (NULL entry = not yet displayed; count 0 = failed)
    CGImageRef* frames;         // malloc'd array of CGImageRef
    double*     frame_delays;   // malloc'd array of per-frame delay in seconds
    int         frame_count;
    int         primed_frames;  // frames force-decoded off-main at load
    int         cur_frame;      // current display frame index
    float       natural_w;      // logical pixel size at 72 dpi
    float       natural_h;
    BOOL        loading;        // async load in flight
    BOOL        failed;
    BOOL        kick_pending;   // resolved but decode not yet dispatched (pre-first-paint)
    BOOL        parked;         // animation chain parked: no timer scheduled
    unsigned long last_draw_seq; // g_draw_seq of the pass that last painted this image
    unsigned long last_use_seq;  // LRU clock: bumped on every cache hit (#387)
    // Last drawn rect in DOCUMENT coordinates for exact GIF-tick damage.
    float       last_doc_x;
    float       last_doc_y;
    float       last_w;
    float       last_h;
    BOOL        has_rect;
    BOOL        occupied;        // slot live (#387: fixed ring, reuse on evict)
} CachedImageRecord;

// #387 safe subset: cap live images at 12 (was 64 unbounded, never freed).
// Decode behavior unchanged (GIF frames still decode as before — decode-on-
// demand belongs to #390's lane). Eviction releases retained frames and
// reuses the slot; doc-switch drains the whole cache. MRU order is an LRU
// clock over last_use_seq (g_image_use_seq), so no list pointers.
#define MAX_IMAGE_CACHE 12
static CachedImageRecord g_image_cache[MAX_IMAGE_CACHE];
static unsigned long g_image_use_seq = 0;

// Release a record's retained decodes + heap arrays (idempotent). Called on
// eviction and doc-switch; the slot itself is static storage. Also releases
// the retained on-demand source (#390 union: load retains per record, so
// eviction/clear must release or every GIF leaks one source).
static void image_free_record(CachedImageRecord* rec) {
    if (!rec) return;
    if (rec->src) {
        CFRelease(rec->src);
        rec->src = NULL;
    }
    if (rec->frames) {
        for (int i = 0; i < rec->frame_count; i++)
            if (rec->frames[i]) CGImageRelease(rec->frames[i]);
        free(rec->frames);
        rec->frames = NULL;
    }
    if (rec->frame_delays) {
        free(rec->frame_delays);
        rec->frame_delays = NULL;
    }
    rec->frame_count = 0;
    rec->primed_frames = 0;
    rec->cur_frame = 0;
    rec->loading = NO;
    rec->failed = NO;
    rec->kick_pending = NO;
    rec->parked = YES;
    rec->has_rect = NO;
    rec->url[0] = '\0';
    rec->resolved[0] = '\0';
    rec->occupied = NO;
}

// Drop every live image (doc-switch): bounded RSS across documents, no
// cross-doc stale hits. In-flight arrivals land after the clear and find
// occupied == NO, so they drop their pixels with no repaint.
static void image_cache_clear(void) {
    for (int i = 0; i < MAX_IMAGE_CACHE; i++)
        if (g_image_cache[i].occupied) image_free_record(&g_image_cache[i]);
}

// Forward declarations (animated path only; static ship builds decode frame 0
// and never schedule — see -Danimated-gif in build.zig to opt back in).
#ifdef READ_ANIMATED_GIF
static void gif_schedule_next_frame(CachedImageRecord* rec);
static BOOL gif_window_visible(void);
#endif
// Forward: on-demand frame fault lives with the loader at EOF; the GIF
// advance tick below faults frames before invalidating, so it needs the
// declaration before first use (fixes implicit-decl + static-follows-
// non-static errors in animated builds).
static void decode_frame_on_demand(CachedImageRecord* rec, int idx);

#ifdef READ_ANIMATED_GIF
// The window is a valid animation sink only while it is actually on screen.
// Hidden, miniaturized, or fully occluded windows never advance or schedule:
// the chain parks and consumes zero wakeups until the next genuine draw.
static BOOL gif_window_visible(void) {
    if (!g_window) return NO;
    if ([g_window isMiniaturized]) return NO;
    if (![g_window isVisible]) return NO;
    if (([g_window occlusionState] & NSWindowOcclusionStateVisible) == 0) return NO;
    return YES;
}

// GIF animation timer callback. There is deliberately no persistent frame
// clock (no display link, no repeating timer): each tick re-arms at most one
// successor, and only while the image is visibly animating (mirrors
// idle.zig GifGate.shouldAdvance). The instant the window hides or the image
// scrolls out of the painted viewport, the chain parks: no timer remains
// scheduled and the run loop sleeps. platform_draw_image re-arms it on the
// next event-driven draw.
// GIF animation timer callback: damage is the frame's exact bounding box.
static void gif_advance_frame(CachedImageRecord* rec) {
    if (!rec || !rec->occupied || rec->frame_count <= 1) return;
    if (!gif_window_visible() || rec->last_draw_seq != g_draw_seq) {
        rec->parked = YES;
#ifdef TEST_HOOKS
        DBGLOG("EV gif_park url=%s reason=%s", dbg_base(rec->url),
            !gif_window_visible() ? "hidden" : "stale-seq");
#endif
        return;
    }
    rec->cur_frame = (rec->cur_frame + 1) % rec->frame_count;
#ifdef TEST_HOOKS
    DBGLOG("EV gif_adv url=%s frame=%d/%d rect=%.0f,%.0f,%.0fx%.0f", dbg_base(rec->url),
        rec->cur_frame, rec->frame_count, rec->last_doc_x, rec->last_doc_y - g_scroll_y,
        rec->last_w, rec->last_h);
#endif
    // On-demand fault (#390): the newly current frame (plus its successor)
    // may never have decoded — fault it before invalidating.
    decode_frame_on_demand(rec, rec->cur_frame);
    if (rec->has_rect) {
        // Document -> view coordinates at current scroll offset.
        invalidate_rect(NSMakeRect(
            rec->last_doc_x,
            rec->last_doc_y - g_scroll_y,
            rec->last_w,
            rec->last_h));
    } else if (g_main_view) {
        [g_main_view setNeedsDisplay:YES];
    }
    gif_schedule_next_frame(rec);
}

static void gif_schedule_next_frame(CachedImageRecord* rec) {
    if (!rec || !rec->occupied || rec->frame_count <= 1) return;
    if (!gif_window_visible()) {
        rec->parked = YES;
        return;
    }
    rec->parked = NO;
    double delay = rec->frame_delays[rec->cur_frame];
    if (delay < 0.02) delay = 0.1; // clamp degenerate GIFs
#ifdef TEST_HOOKS
    DBGLOG("EV gif_sched url=%s delay=%.3f frame=%d", dbg_base(rec->url), delay, rec->cur_frame);
#endif
    // One-shot wakeup on the main run-loop only; never a repeating driver.
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
        dispatch_get_main_queue(),
        ^{ gif_advance_frame(rec); }
    );
}
#endif // READ_ANIMATED_GIF

// Document directory for relative image paths (#45), set once per document
// via platform_set_document_dir (absolute, or empty = unset). Cold path only.
static char g_doc_dir[1024] = {0};

// Resolve relative path to absolute (#45: the raw path first for
// absolute/CWD hits (back-compat), then the document directory set by
// platform_set_document_dir, then CWD join).
// Remote URLs pass through untouched (fetched via NSURLSession, never
// resolved as files).
// Stat order (#390): the common hits return before any miss path stats —
// a missing file costs at most one existence probe per directory level.
static NSString* resolve_image_path(NSString* pathStr) {
    if (image_url_is_remote(pathStr)) return pathStr;
    NSFileManager* fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:pathStr]) return pathStr;
    // Document-relative names are the common case for real documents: try
    // the doc-dir join FIRST so a hit pays exactly one stat total.
    if (g_doc_dir[0] != '\0') {
        NSString* docDir = [[NSString alloc] initWithUTF8String:g_doc_dir];
        NSString* full = [docDir stringByAppendingPathComponent:pathStr];
        if ([fm fileExistsAtPath:full]) return full;
        // A doc-relative miss is authoritative for plain filenames (no
        // slash): CWD cannot hold a different intended file, so fail here
        // instead of paying a third stat that only finds stale CWD shadows.
        if ([pathStr rangeOfString:@"/"].location == NSNotFound) return nil;
    }
    NSString* cwd = [fm currentDirectoryPath];
    NSString* full = [cwd stringByAppendingPathComponent:pathStr];
    if ([fm fileExistsAtPath:full]) return full;
    return nil;
}

// Forward: vector fallback defined alongside load_image_sync below.
static void rasterize_vector_into_record(NSString* resolvedPath, CachedImageRecord* rec);

// Forward: decode primer lives at end-of-file (see note there) so its
// __text bytes don't shift the hot mid-file layout.
static int prime_frame_decode(CGImageRef img);
// (decode_frame_on_demand is forward-declared once above, before first use
// in the GIF tick.)

// Decode frames from a CGImageSource into the cache record, on demand
// (#390): frame 0 decodes now (natural size + first paint); remaining
// frames decode lazily at display time via decode_frame_on_demand below.
// Previously every frame decoded + primed up front, so a 44-frame GIF paid
// 44 decodes + 44 primes at load; now load pays 1 + 1. Frame properties
// (delays) still parse for every frame — cheap metadata, no pixel decode.
// (Eviction/LRU ring + bounded 12-slot cache per #387 — untouched.)
static void load_image_source_into_record(CGImageSourceRef src, CachedImageRecord* rec) {
    size_t count = CGImageSourceGetCount(src);
    if (count == 0) { rec->failed = YES; return; }

    // Get natural pixel size from first frame
    CGImageRef first = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    if (!first) { rec->failed = YES; return; }
    rec->natural_w = (float)CGImageGetWidth(first);
    rec->natural_h = (float)CGImageGetHeight(first);

#ifdef READ_ANIMATED_GIF
    rec->frames       = (CGImageRef*)malloc(sizeof(CGImageRef) * count);
    rec->frame_delays = (double*)malloc(sizeof(double) * count);
    if (!rec->frames || !rec->frame_delays) {
        free(rec->frames); free(rec->frame_delays);
        rec->frames = NULL; rec->frame_delays = NULL;
        CGImageRelease(first); rec->failed = YES; return;
    }
    rec->frame_count  = (int)count;
    rec->primed_frames = 0;
    rec->frames[0]    = first; // already retained by Create
    rec->primed_frames += prime_frame_decode(first);
    // Frames past 0 stay NULL until displayed (decode_frame_on_demand).
    // Keep the source alive for on-demand decodes; NULL when the record
    // dies or the source cannot be retained (then later frames fail to
    // the still frame 0, exactly the old static behavior).
    for (size_t i = 1; i < count; i++) rec->frames[i] = NULL;
    rec->src = (CGImageSourceRef)CFRetain(src);

    // Extract per-frame delays (GIF {GIFDelayTime} property)
    for (size_t i = 0; i < count; i++) {
        double delay = 0.1;
        NSDictionary* props = (__bridge_transfer NSDictionary*)
            CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
        NSDictionary* gifProps = props[(id)kCGImagePropertyGIFDictionary];
        if (gifProps) {
            NSNumber* d = gifProps[(id)kCGImagePropertyGIFUnclampedDelayTime];
            if (!d || [d doubleValue] <= 0)
                d = gifProps[(id)kCGImagePropertyGIFDelayTime];
            if (d) delay = [d doubleValue];
        }
        rec->frame_delays[i] = delay;
    }
#else
    // Static ship build: first frame only. Animated GIFs render as stills:
    // no extra frame decodes, no per-frame delay property parsing.
    rec->frames = (CGImageRef*)malloc(sizeof(CGImageRef));
    rec->frame_delays = NULL;
    if (!rec->frames) { CGImageRelease(first); rec->failed = YES; return; }
    rec->frame_count = 1;
    rec->primed_frames = 0;
    rec->frames[0] = first; // already retained by Create
    rec->primed_frames += prime_frame_decode(first);
#endif
}

// Display-time frame fault (#390): decode frame `idx` on first display,
// plus prefetch idx+1 (the next tick's frame) so animation never decodes
// on the paint path twice in a row. Retained CGImageSource decodes are
// thread-confined here to the main thread (all callers are main-thread
// draws/ticks). Idempotent: decoded frames return immediately.
static void decode_frame_on_demand(CachedImageRecord* rec, int idx) {
#ifdef READ_ANIMATED_GIF
    if (!rec || !rec->src) return;
    if (idx < 0 || idx >= rec->frame_count) return;
    for (int k = idx; k <= idx + 1 && k < rec->frame_count; k++) {
        if (rec->frames[k]) continue;
        CGImageRef img = CGImageSourceCreateImageAtIndex(rec->src, (size_t)k, NULL);
        if (!img) continue;
        rec->frames[k] = img; // already retained by Create
        rec->primed_frames += prime_frame_decode(img);
    }
#else
    (void)rec; (void)idx;
#endif
}

// Synchronously populate a cache slot from a local file path. Remote URLs
// never reach here: kick_image_load routes them to the async URL session,
// so no synchronous network fetch exists anywhere on any path (#45).
static void load_image_sync(CachedImageRecord* rec, NSString* pathStr) {
    // Vector-first (#390): SVG/PDF hit the AppKit rasterizer without paying
    // for a doomed ImageIO source creation + frame-0 probe first. The
    // extension check is advisory only — rasterize_vector_into_record still
    // fails closed to a placeholder for mislabeled files.
    NSString* ext = [[pathStr pathExtension] lowercaseString];
    if ([ext isEqualToString:@"svg"] || [ext isEqualToString:@"pdf"]) {
        rasterize_vector_into_record(pathStr, rec);
        if (rec->frame_count == 0) rec->failed = YES;
        rec->loading = NO;
        return;
    }
    CGImageSourceRef src = nil;
    NSURL* fu = [NSURL fileURLWithPath:pathStr];
    if (fu) src = CGImageSourceCreateWithURL((__bridge CFURLRef)fu, NULL);

    if (src) {
        load_image_source_into_record(src, rec);
        CFRelease(src);
    }
    // Vector fallback (SVG/PDF): ImageIO cannot rasterize these
    // (CreateImageAtIndex returns NULL), but AppKit can. Rasterize once at
    // 2x (capped) and cache a single still frame; draw, sizing, and
    // single-frame stillness work unchanged.
    if (rec->frame_count == 0) {
        // The ImageIO attempt above marks failed=YES when it yields zero
        // frames (always, for SVG/PDF). The vector fallback below is
        // decisive: clear the stale flag so a successful rasterize sticks.
        rec->failed = NO;
        rasterize_vector_into_record(pathStr, rec);
        if (rec->frame_count == 0) rec->failed = YES;
    }
    rec->loading = NO;
}

// Rasterize a vector image (SVG/PDF) via AppKit into a single cached frame.
// Natural size stays in points (layout fits it like any raster); the cached
// frame is 2x for Retina-crisp downscale draws.
static void rasterize_vector_into_record(NSString* resolvedPath, CachedImageRecord* rec) {
    NSImage* ni = [[NSImage alloc] initWithContentsOfFile:resolvedPath];
    if (!ni || ![ni isValid]) return;
    NSSize pts = [ni size];
    if (pts.width < 1 || pts.height < 1) return;
    // Clamp giant vectors (points), then rasterize at 2x.
    const CGFloat kMaxDimPts = 1024.0;
    CGFloat s = 1.0;
    if (pts.width > kMaxDimPts || pts.height > kMaxDimPts)
        s = kMaxDimPts / (pts.width > pts.height ? pts.width : pts.height);
    NSSize rs = NSMakeSize(round(pts.width * s * 2.0), round(pts.height * s * 2.0));
    if (rs.width < 1 || rs.height < 1) return;
    NSRect proposed = NSMakeRect(0, 0, rs.width, rs.height);
    CGImageRef cg = [ni CGImageForProposedRect:&proposed context:nil hints:nil];
    if (!cg || CGImageGetWidth(cg) < 1 || CGImageGetHeight(cg) < 1) return;
    rec->frames = malloc(sizeof(CGImageRef));
    rec->frame_delays = malloc(sizeof(double));
    if (!rec->frames || !rec->frame_delays) {
        free(rec->frames); free(rec->frame_delays);
        rec->frames = NULL; rec->frame_delays = NULL;
        return;
    }
    rec->frames[0] = CGImageRetain(cg);
    rec->frame_delays[0] = 0.0;
    rec->frame_count = 1;
    // CGImageForProposedRect rasterizes eagerly: pixels are already warm.
    rec->primed_frames = 1;
    rec->cur_frame = 0;
    rec->natural_w = (float)pts.width;
    rec->natural_h = (float)pts.height;
}

// Startup economy: image decodes are dispatched only once g_images_armed
// is set (after first paint, or explicitly for headless settle runs).
// Before that, records resolve synchronously — fast-fail pixels are
// identical — but park with kick_pending instead of spawning 9 contending
// GCD decodes into the first-frame window (profiled 2026-09: +40 ms real,
// +100 ms user on showcase.md). Call only from the main thread.
static BOOL g_images_armed = NO;

static void kick_image_load(CachedImageRecord* rec, NSString* resolved);
static NSString* image_path_for_record(CachedImageRecord* rec, const char* url, int url_len);

void platform_arm_images(void) {
    if (g_images_armed) return;
    g_images_armed = YES;
    for (int i = 0; i < MAX_IMAGE_CACHE; i++) {
        CachedImageRecord* rec = &g_image_cache[i];
        if (!rec->occupied) continue;
        if (!rec->kick_pending || rec->failed) continue;
        rec->kick_pending = NO;
        // The resolved path was stored at record creation: validate the
        // cache hit directly (#387 zero-ObjC fast path: stat the cached
        // path; remote URLs skip the stat). Only a stale local miss pays
        // a single re-resolve from the URL bytes (#390 one-resolve rule:
        // re-kicks never re-resolve while the cached path is live).
        NSString* resolved = nil;
        if (rec->resolved[0] != '\0') {
            resolved = [[NSString alloc] initWithUTF8String:rec->resolved];
            if (resolved &&
                ![resolved hasPrefix:@"http://"] && ![resolved hasPrefix:@"https://"] &&
                ![[NSFileManager defaultManager] fileExistsAtPath:resolved]) {
                resolved = nil;
            }
        }
        if (!resolved) {
            NSString* pathStr = [[NSString alloc] initWithBytes:rec->url
                                                         length:strlen(rec->url)
                                                       encoding:NSUTF8StringEncoding];
            if (pathStr) resolved = image_path_for_record(rec, rec->url, (int)strlen(rec->url));
        }
        if (!resolved) { rec->failed = YES; rec->loading = NO; continue; }
        kick_image_load(rec, resolved);
    }
}

// Shared main-thread arrival for local (GCD) and remote (URL session)
// decodes, success or failure: metrics resync + repaint. See the notes
// that used to live inline in kick_image_load below.
static void image_load_completed(CachedImageRecord* rec) {
    // Stale arrival: the record was evicted or the doc switched while the
    // decode was in flight. Pixels belong to nobody — drop them, no repaint.
    // The pending flag still clears so settle-waits drain (failed=YES keeps
    // the slot reusable; the frames array stays empty so nothing leaks).
    if (!rec || !rec->occupied) {
        if (rec) { rec->loading = NO; rec->failed = YES; }
        return;
    }
    // Sizes just went live: recompute metrics and anchor scroll
    // BEFORE the repaint below, so the draw uses fresh geometry
    // and content below doesn't jump. Failures keep the fallback
    // box (no geometry change), so only successes notify, with the
    // above-viewport height delta: laid-out new height (same
    // aspect-fit math as laidOutImageHeight in viewport.zig,
    // pinned by contract tests) minus the last drawn height, when
    // the drawn box sits fully above the viewport top — else 0.
    // last_h advances to the new height so a repeat arrival for
    // the same image reports zero instead of shifting twice (the
    // next genuine draw re-stamps the rect anyway).
    float delta_above = 0.0f;
    if (!rec->failed && rec->frame_count > 0 && rec->has_rect) {
        __unsafe_unretained NSView* av = damage_target_view();
        float vw = av ? (float)[av bounds].size.width : 0.0f;
        float cw = vw > 600.0f ? 600.0f : fmaxf(vw - 64.0f, 100.0f);
        float new_h = (rec->natural_w > 0.0f && rec->natural_h > 0.0f)
            ? rec->natural_h * (fminf(rec->natural_w, cw) / rec->natural_w)
            : 240.0f;
        if (rec->last_doc_y + rec->last_h <= g_scroll_y) {
            delta_above = new_h - rec->last_h;
        }
        rec->last_h = new_h;
    }
    if (g_callbacks.on_images_changed) {
        g_callbacks.on_images_changed(delta_above);
    }
    // Rect-scoped arrival (#390): the record's last drawn rect bounds the
    // repaint. Off-viewport arrivals (never drawn, or scrolled away) skip
    // the invalidate entirely — the next genuine draw paints them — while
    // on-screen arrivals repaint exactly their box instead of the window.
    if (rec->has_rect) {
        NSView* iv = damage_target_view();
        float vh = iv ? (float)[iv bounds].size.height : 0.0f;
        float vy = rec->last_doc_y - g_scroll_y;
        // View-space rect vs the visible band: overlap test with the drawn
        // size (last_h already advanced above; last_w is current).
        if (vy + rec->last_h >= 0.0f && vy <= vh) {
            invalidate_rect(NSMakeRect(rec->last_doc_x, vy, rec->last_w, rec->last_h));
        }
    } else {
        [g_main_view setNeedsDisplay:YES];
    }
#ifdef TEST_HOOKS
    DBGLOG("EV img_done url=%s frames=%d failed=%d primed=%d %.0fx%.0f", dbg_base(rec->url),
        rec->frame_count, rec->failed ? 1 : 0, rec->primed_frames,
        rec->natural_w, rec->natural_h);
#endif
#ifdef READ_ANIMATED_GIF
    // Kick off GIF animation if multi-frame
    if (!rec->failed && rec->frame_count > 1) {
        gif_schedule_next_frame(rec);
    }
#endif
}

static void kick_image_load(CachedImageRecord* rec, NSString* resolved) {
    // Remote images (#45): async system URL session — never blocks first
    // paint, scroll, or layout. The completion decodes off-main and lands
    // through the same image_load_completed arrival as local files, so a
    // broken/blocked load degrades to the identical muted placeholder.
    // Caps (#390, mirror of remote_policy.zig): MAX_IMAGE_BYTES via the
    // delegate's didReceiveResponse cancel + byte counter, 8 s timeouts,
    // max 3 redirects — enforced in image_session/delegate below.
    if (image_url_is_remote(resolved)) {
        NSURL* u = [NSURL URLWithString:resolved];
        if (!u) { rec->failed = YES; rec->loading = NO; image_load_completed(rec); return; }
        [[image_session() dataTaskWithURL:u completionHandler:^(NSData* data, NSURLResponse* resp, NSError* err) {
            (void)resp;
            if (data && !err) {
                CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
                if (src) {
                    load_image_source_into_record(src, rec);
                    CFRelease(src);
                }
            }
            // No vector fallback for remote bytes (AppKit needs a file for
            // SVG/PDF): undecodable remotes fail into the placeholder.
            if (rec->frame_count == 0) rec->failed = YES;
            rec->loading = NO;
            dispatch_async(dispatch_get_main_queue(), ^{
                image_load_completed(rec);
            });
        }] resume];
        return;
    }
    // Capture for block. The copy pins the path across eviction/doc-switch;
    // arrivals that find occupied == NO drop their pixels (no stale
    // write-back — see image_load_completed).
    NSString* resolvedCopy = [resolved copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        load_image_sync(rec, resolvedCopy);
        dispatch_async(dispatch_get_main_queue(), ^{
            image_load_completed(rec);
        });
    });
}

// C-string key compare (no NSString on the lookup path, #387): exact
// byte match including the NUL terminator (prefix URLs never collide).
static CachedImageRecord* image_cache_lookup(const char* url, int url_len) {
    if (!url || url_len <= 0 || url_len >= 512) return NULL;
    for (int i = 0; i < MAX_IMAGE_CACHE; i++) {
        CachedImageRecord* rec = &g_image_cache[i];
        if (!rec->occupied) continue;
        if (memcmp(rec->url, url, url_len) == 0 && rec->url[url_len] == '\0') {
            rec->last_use_seq = ++g_image_use_seq;
            return rec;
        }
    }
    return NULL;
}

// Slow path: build the lookup NSString exactly once per MISS (hits never
// reach here). Caches the resolved path bytes in the record so size queries
// reuse them with zero ObjC traffic.
static NSString* image_path_for_record(CachedImageRecord* rec, const char* url, int url_len) {
    NSString* pathStr = [[NSString alloc] initWithBytes:url length:url_len
                                               encoding:NSUTF8StringEncoding];
    if (!pathStr) return nil;
    NSString* resolved = resolve_image_path(pathStr);
    if (resolved && resolved != pathStr &&
        ![resolved hasPrefix:@"http://"] && ![resolved hasPrefix:@"https://"]) {
        const char* rp = [resolved UTF8String];
        if (rp) {
            size_t n = strlen(rp);
            if (n < sizeof(rec->resolved)) memcpy(rec->resolved, rp, n + 1);
            else rec->resolved[0] = '\0';
        }
    }
    return resolved;
}

// Returns existing or allocates a record; dispatches the async decode only
// when armed (see above) — otherwise parks it for platform_arm_images.
// Full cache evicts the least-recently-used finished record (loading ones
// are pinned: evicting mid-decode would orphan the async arrival).
// Decode economy per #390: frame 0 decodes at load, the rest fault in at
// display via decode_frame_on_demand (see load_image_source_into_record).
static CachedImageRecord* get_or_load_image_record(const char* url, int url_len) {
    CachedImageRecord* hit = image_cache_lookup(url, url_len);
    if (hit) return hit;
    if (!url || url_len <= 0 || url_len >= 512) return NULL;

    // Allocate slot: free slot first, else LRU finished record. When every
    // record is mid-decode (startup storm), refuse — the caller draws the
    // placeholder and retries on the next frame.
    CachedImageRecord* rec = NULL;
    for (int i = 0; i < MAX_IMAGE_CACHE; i++) {
        if (!g_image_cache[i].occupied) { rec = &g_image_cache[i]; break; }
    }
    if (!rec) {
        unsigned long oldest = (unsigned long)-1;
        for (int i = 0; i < MAX_IMAGE_CACHE; i++) {
            CachedImageRecord* c = &g_image_cache[i];
            if (c->loading || c->kick_pending) continue;
            if (c->last_use_seq < oldest) { oldest = c->last_use_seq; rec = c; }
        }
        if (!rec) return NULL;
        image_free_record(rec);
    }
    memset(rec, 0, sizeof(*rec));
    memcpy(rec->url, url, url_len);
    rec->url[url_len] = '\0';
    rec->loading = YES;
    rec->occupied = YES;
    rec->parked = YES;
    rec->last_use_seq = ++g_image_use_seq;

    // Slow-path resolve exactly once per MISS (#387); caches the bytes so
    // size queries and arm re-kicks never re-stat (#390 one-resolve rule).
    NSString* resolved = image_path_for_record(rec, url, url_len);
    if (!resolved) { rec->failed = YES; rec->loading = NO; return rec; }
    // One resolve per record lifetime (#390): arrivals and arm re-kicks
    // reuse this; later draws/sizes never re-stat. Local paths were cached
    // inside image_path_for_record; remote URLs pass through untouched, so
    // stash them here too (arm re-kicks need rec->resolved non-empty).
    if (rec->resolved[0] == '\0') {
        const char* ru = [resolved UTF8String];
        if (ru) {
            size_t rn = strlen(ru);
            if (rn >= sizeof(rec->resolved)) rn = sizeof(rec->resolved) - 1;
            memcpy(rec->resolved, ru, rn);
            rec->resolved[rn] = '\0';
        }
    }

    if (!g_images_armed) {
        rec->kick_pending = YES;
        return rec;
    }
    kick_image_load(rec, resolved);

    return rec;
}

// Query natural pixel dimensions of an image (returns 0,0 if not yet loaded)
void platform_get_image_size(const char* url, int url_len, float* out_w, float* out_h) {
    *out_w = 0; *out_h = 0;
    CachedImageRecord* rec = get_or_load_image_record(url, url_len);
    if (!rec || rec->loading || rec->failed) return;
    *out_w = rec->natural_w;
    *out_h = rec->natural_h;
}

#ifdef TEST_HOOKS
static int g_probe_count = 0;
static int g_probe_xy[16] = {0};
void platform_probe_px_add(int x, int y) {
    if (g_probe_count < 8) {
        g_probe_xy[2 * g_probe_count] = x;
        g_probe_xy[2 * g_probe_count + 1] = y;
        g_probe_count++;
    }
}
#endif

#ifdef TEST_HOOKS
// Total frames vs force-decoded frames across the image cache, for the
// decode-priming regression test: every loaded frame must be primed.
// NOTE (#390): with on-demand frame faults, "total" counts only decoded
// frames (frame 0 + faulted), not the full GIF frame count — an undisplayed
// frame is undecoded by design, not a priming miss. scroll_profile.sh
// asserts primed == total after a settle, which still holds.
void platform_test_image_primed(unsigned long* total_frames, unsigned long* primed_frames) {
    unsigned long t = 0, p = 0;
    // Ring walk (#387 12-slot fixed ring): occupied + failed guards first,
    // then count only DECODED frames — with on-demand faults an undisplayed
    // frame is undecoded by design, not a priming miss (#390).
    for (int i = 0; i < MAX_IMAGE_CACHE; i++) {
        if (!g_image_cache[i].occupied || g_image_cache[i].failed) continue;
        for (int f = 0; f < g_image_cache[i].frame_count; f++) {
            if (!g_image_cache[i].frames || !g_image_cache[i].frames[f]) continue;
            t += 1;
        }
        p += (unsigned long)g_image_cache[i].primed_frames;
    }
    if (total_frames) *total_frames = t;
    if (primed_frames) *primed_frames = p;
}
#endif

#ifdef TEST_HOOKS
// Number of image records still decoding (for headless settle waits).
int platform_images_pending(void) {
    int n = 0;
    for (int i = 0; i < MAX_IMAGE_CACHE; i++)
        if (g_image_cache[i].occupied && g_image_cache[i].loading) n++;
    return n;
}
#endif

static void draw_placeholder_alt(CGContextRef ctx, const char* alt, int alt_len,
    float x, float y, float w, float h); // defined at end-of-file

void platform_draw_image(const char* url, int url_len, float x, float y, float w, float h,
        const char* alt, int alt_len) {
    if (!g_current_cg_context || w <= 0 || h <= 0) return;
    CGContextRef ctx = g_current_cg_context;
#ifdef TEST_HOOKS
    g_test_image_draws++;
#endif

    CachedImageRecord* rec = get_or_load_image_record(url, url_len);
#ifdef TEST_HOOKS
    DBGLOG("EV img_draw url=%s frame=%d/%d loading=%d failed=%d rect=%.0f,%.0f,%.0fx%.0f",
        rec ? dbg_base(rec->url) : "-",
        rec ? rec->cur_frame : -1, rec ? rec->frame_count : -1,
        rec ? (rec->loading ? 1 : 0) : -1, rec ? (rec->failed ? 1 : 0) : -1,
        x, y, w, h);
#endif

    // Record the frame rect in document coordinates so GIF ticks can
    // invalidate exactly this box (scroll-compensated at tick time).
    // Stamp this pass: proves the image is inside the painted viewport, and
    // re-arms a parked animation chain from this genuine event-driven draw.
    // get_or_load_image_record above already marked the record MRU for the
    // LRU clock; a NULL return (all 12 slots mid-decode) draws placeholder.
    if (rec) {
        rec->last_doc_x = x;
        rec->last_doc_y = y + g_scroll_y;
        rec->last_w = w;
        rec->last_h = h;
        rec->has_rect = YES;
    }

    // Still loading — muted placeholder box with alt text (#45).
    if (!rec || rec->loading) {
        CGContextSaveGState(ctx);
        CGContextSetRGBFillColor(ctx, 28.0f/255, 28.0f/255, 32.0f/255, 0.5f);
        CGContextFillRect(ctx, CGRectMake(x, y, w, h));
        CGContextSetRGBStrokeColor(ctx, 60.0f/255, 60.0f/255, 70.0f/255, 0.6f);
        CGContextStrokeRect(ctx, CGRectMake(x, y, w, h));
        CGContextRestoreGState(ctx);
        draw_placeholder_alt(ctx, alt, alt_len, x, y, w, h);
        return;
    }
    // Broken/offline/undecodable: the same box (solid, red-tinged border)
    // with alt text — never a hole, never a hang (#45).
    if (rec->failed || rec->frame_count == 0) {
        CGContextSaveGState(ctx);
        CGContextSetRGBFillColor(ctx, 28.0f/255, 28.0f/255, 32.0f/255, 1.0f);
        CGContextFillRect(ctx, CGRectMake(x, y, w, h));
        CGContextSetRGBStrokeColor(ctx, 80.0f/255, 40.0f/255, 40.0f/255, 1.0f);
        CGContextStrokeRect(ctx, CGRectMake(x, y, w, h));
        CGContextRestoreGState(ctx);
        draw_placeholder_alt(ctx, alt, alt_len, x, y, w, h);
        return;
    }

    // The layout engine passes exactly the right draw_w / draw_h (natural size capped
    // to content width with proper aspect ratio), so we just draw at (x,y,w,h).
    // Stamp this pass: proves the image is inside the painted viewport, and
    // re-arms a parked animation chain from this genuine event-driven draw.
    // Eviction is synchronous within this function (get_or_load_image_record
    // above), so rec stays pinned through the blit below.
    rec->last_draw_seq = g_draw_seq;
#ifdef READ_ANIMATED_GIF
    if (rec->parked && rec->frame_count > 1) {
        gif_schedule_next_frame(rec);
    }
#endif
    // On-demand fault (#390): first display of a multi-frame GIF decodes
    // the displayed frame (+1 prefetch) here — never at load.
    decode_frame_on_demand(rec, rec->cur_frame);
    CGImageRef frame = rec->frames ? rec->frames[rec->cur_frame] : NULL;
    if (!frame) return;

    CGContextSaveGState(ctx);
    // Flip Y for CG coordinate system
    CGContextTranslateCTM(ctx, x, y + h);
    CGContextScaleCTM(ctx, 1.0f, -1.0f);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), frame);
    CGContextRestoreGState(ctx);
}

// Headless screenshot engine: renders directly to a PNG image file
// Prime one frame's pixel decode off the main thread. ImageIO defers full
// decompression until first draw, which hitched scrolling 3-11ms per newly
// visible image on showcase.md (profiled via --scroll-sweep). Drawing once
// into a transient bitmap forces the complete decode now, on the background
// load queue, so scroll-time draws find warm pixels. (A 1x1 probe is not
// enough: ImageIO may satisfy tiny draws from an embedded thumbnail without
// decoding the full image.) Pure CoreGraphics: safe off the main thread.
// Returns 1 when the frame decoded.
//
// Inline-code pill (issue #23): rounded-rect fill + 1px border. Pure
// CoreGraphics (no NSBezierPath) so headless bitmap captures take the
// identical path as windows. Same coordinate convention as
// platform_draw_rect; the caller's damage clip confines pixels.
// #389 (GPU): the pill cache (prerendered rounded-rect rasters keyed by
// geometry+colors) lives at end-of-file per the SIZE NOTE (see
// prime_frame_decode below) — mid-file bytes cascade ~3x via
// page-boundary shifts, and the cache body is the largest new code on this
// path. Only the thin dispatch stays here.
static void pill_draw_cached_or_direct(float x, float y, float w, float h, float radius,
                        unsigned char fr, unsigned char fg, unsigned char fb, unsigned char fa,
                        unsigned char br, unsigned char bg, unsigned char bb, unsigned char ba);
void platform_draw_pill(float x, float y, float w, float h, float radius,
                        unsigned char fr, unsigned char fg, unsigned char fb, unsigned char fa,
                        unsigned char br, unsigned char bg, unsigned char bb, unsigned char ba) {
    pill_draw_cached_or_direct(x, y, w, h, radius, fr, fg, fb, fa, br, bg, bb, ba);
}
// function here shifts every function after it (branch ranges, literal pools
// and alignment NOPs cascade ~3x the function's own bytes). At EOF nothing
// follows it, so its bytes cost only themselves. Keep it tiny; check
// scripts/size_gate.sh after touching it.
static int prime_frame_decode(CGImageRef img) {
    if (!img) return 0;
    // Fixed small probe context: big enough that ImageIO fully decodes
    // instead of thumbnailing, tiny enough to stay cheap for 44-frame GIFs.
    // Degenerate images fail the context creation below and count unprimed.
    CGContextRef c = CGBitmapContextCreate(NULL, 512, 512, 8, 0,
        CGImageGetColorSpace(img),
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!c) return 0;
    CGContextDrawImage(c, CGRectMake(0, 0, 512, 512), img);
    CGContextRelease(c);
    return 1;
}

#ifdef TEST_HOOKS
// Headless screenshot engine: read-test only, never ships.
int platform_render_to_png(const char* output_path, int width, int height, void (*render_fn)(int width, int height)) {
    if (!output_path || width <= 0 || height <= 0 || !render_fn) return -1;

    // Backing store matches the destination scale (2026-10): a forced 2x
    // used to rasterize 2x atlas art into a 1x bitmap, downsampling every
    // blit, so the harness proved nothing about live Retina pixels. Now
    // the bitmap is width*scale device px with a matching CTM scale —
    // exactly a live Retina backing — and the blit's 1:1 snap is exercised
    // for real. Default (scale 1) bitmaps are byte-identical to before.
    float backing = 1.0f;
#ifdef TEST_HOOKS
    if (g_test_scale > 0.0f) backing = g_test_scale;
#endif
    int pixel_w = (int)(width * backing);
    int pixel_h = (int)(height * backing);
    if (pixel_w <= 0 || pixel_h <= 0) return -2;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        NULL,
        (size_t)pixel_w,
        (size_t)pixel_h,
        8,
        (size_t)pixel_w * 4,
        colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(colorSpace);

    if (!ctx) return -2;

    // Flip context coordinate space to match flipped view
    CGContextTranslateCTM(ctx, 0, pixel_h);
    CGContextScaleCTM(ctx, backing, -backing);

    g_text_record_count = 0;
    g_code_block_count = 0;
    g_scrollable_block_count = 0;
    g_last_ul.valid = NO; // link-underline continuation is per-render (#101)
    g_current_cg_context = ctx;
#ifdef TEST_HOOKS
    g_test_image_draws = 0;
#endif
    // Headless render has no AppKit dirty rect: full redraw.
    g_pending_dirty_valid = NO;
    // Destination scale for this render (1x default). A forced scale takes
    // the live Retina atlas path on a matching backing store (sized above).
    g_output_scale = backing;

    render_fn(width, height);

    // #389 (GPU): close the fill-color batch the text-run loop opened
    // (idempotent; mirrors the drawRect-side close).
    platform_batch_end();

    // Headless selection captures paint the same highlight as live draws.
    if (g_has_selection || g_select_all) paint_selection_highlight(ctx);
    // Same for the hover copy button (--hover): headless screenshots
    // exercise the live paint, fringe stroke included. NSBezierPath and
    // NSString draw into the AppKit context stack (nil headlessly), not
    // g_current_cg_context, so push a flipped wrapper for the call.
    NSGraphicsContext* btn_gc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:YES];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:btn_gc];
    paint_copy_button(ctx);
    [NSGraphicsContext restoreGraphicsState];

#ifdef TEST_HOOKS
    // Headless pixel probe: print bitmap values at requested image coords
    // (top-down) so scripts can assert content without external tools.
    // Reads AFTER the highlight pass so probes observe selected pixels.
    if (g_probe_count > 0) {
        unsigned char* bytes = CGBitmapContextGetData(ctx);
        size_t bpr = CGBitmapContextGetBytesPerRow(ctx);
        for (int i = 0; i < g_probe_count; i++) {
            int qx = g_probe_xy[2 * i], qy = g_probe_xy[2 * i + 1];
            if (qx < 0 || qy < 0 || qx >= width || qy >= height || !bytes) {
                fprintf(stderr, "PROBE %d,%d=OOB\n", qx, qy);
                continue;
            }
            // Bitmap memory is top-down here: the flipped CTM maps
            // y-down view coords back onto memory row == y. (The old
            // height-1-qy mapping read mirrored rows; the PNG was always
            // correct — verified visually against probe ground truth.)
            // Probe coords stay in view points: scale to backing device px
            // (no-op at 1x) so probes agree with the PNG at any scale.
            size_t brow = (size_t)(qy * backing);
            size_t o = brow * bpr + (size_t)(qx * backing) * 4;
            fprintf(stderr, "PROBE %d,%d=%d,%d,%d,%d\n", qx, qy,
                    bytes[o], bytes[o + 1], bytes[o + 2], bytes[o + 3]);
        }
    }
#endif

    g_current_cg_context = NULL;

    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);

    if (!image) return -3;

    NSBitmapImageRep* rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
    CGImageRelease(image);

    NSData* pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (!pngData) return -4;

    NSString* pathStr = [NSString stringWithUTF8String:output_path];
    BOOL success = [pngData writeToFile:pathStr atomically:YES];

    return success ? 0 : -5;
}
#endif // platform_render_to_png

#ifdef TEST_HOOKS
// Two-phase incremental repaint simulation for the drag-back residue test.
// Phase 1 paints selection A full (the frame before the drag step).
// Phase 2 paints selection B with the pending-damage rect forced to the
// exact union mouseDragged would invalidate, over the SAME bitmap without
// clearing — AppKit backing-store semantics. The Zig culling path and the
// highlight painter then behave exactly like a live incremental redraw, so
// any byte difference vs a fresh full render of B is genuine residue.
// Headless contexts are 1x: this covers damage/culling/highlight logic, not
// the Retina atlas-blit path (stateless by construction: coverage mask plus
// per-frame fill color, nothing highlight-baked is cached).
// The PNG tail below duplicates render_to_png on purpose: sharing it would
// re-cut ship __TEXT, which sits 12 bytes under a 16 KiB page boundary.
static int headless_dump_png(CGContextRef ctx, const char* output_path) {
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    if (!image) return -3;
    NSBitmapImageRep* rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
    CGImageRelease(image);
    NSData* pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (!pngData) return -4;
    NSString* pathStr = [NSString stringWithUTF8String:output_path];
    BOOL success = [pngData writeToFile:pathStr atomically:YES];
    return success ? 0 : -5;
}

int platform_render_select_drag_png(const char* output_path, int width, int height,
    void (*render_fn)(int width, int height),
    float ax1, float ay1, float ax2, float ay2,
    float bx1, float by1, float bx2, float by2)
{
    if (!output_path || width <= 0 || height <= 0 || !render_fn) return -1;

    // Backing store matches the destination scale (2026-10): same truthful
    // Retina backing as render_to_png, so --force-scale 2 drag phases
    // exercise the live 1:1 blit under damage clips. Default bitmaps are
    // byte-identical to before.
    float backing = 1.0f;
#ifdef TEST_HOOKS
    if (g_test_scale > 0.0f) backing = g_test_scale;
#endif
    int pixel_w = (int)(width * backing);
    int pixel_h = (int)(height * backing);
    if (pixel_w <= 0 || pixel_h <= 0) return -2;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        NULL,
        (size_t)pixel_w,
        (size_t)pixel_h,
        8,
        (size_t)pixel_w * 4,
        colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(colorSpace);

    if (!ctx) return -2;

    // Flip context coordinate space to match flipped view
    CGContextTranslateCTM(ctx, 0, pixel_h);
    CGContextScaleCTM(ctx, backing, -backing);
    // Headless bitmap contexts are 1x by default: cached lines draw directly.
    g_output_scale = backing;

    g_has_selection = YES;
    g_select_all = NO;
    g_selection_mode = 1;
    g_current_cg_context = ctx;

    // Phase 0: caret baseline at A-start, FULL (the settled frame before the
    // drag begins). No highlight: collapsed selection paints nothing.
    g_select_start = NSMakePoint(ax1, ay1);
    g_select_end = NSMakePoint(ax1, ay1);
    g_draw_seq++;
    g_text_record_count = 0;
    g_code_block_count = 0;
    g_scrollable_block_count = 0;
    g_pending_dirty_valid = NO;
    render_fn(width, height);
    platform_batch_end();
    paint_selection_highlight(ctx);
    NSRect box_prev = selection_bounds_expanded(24.0f);
    int rc = headless_dump_png(ctx, "/tmp/drag_phase_0.png");
    if (rc != 0) { CGContextRelease(ctx); return rc; }

    // Phase 1: extend to A, incremental with exactly the damage a live
    // mouseDragged frame would invalidate (union of previous and new box).
    // AppKit pre-clips every drawRect to its dirty rect, so the highlight
    // is clipped to the damage here too: fringe highlight outside the box
    // never paints, exactly like live (2026-09 flicker: unclipped headless
    // highlight hid missing-fringe frames).
    g_select_start = NSMakePoint(ax1, ay1);
    g_select_end = NSMakePoint(ax2, ay2);
    NSRect box_a = selection_bounds_expanded(24.0f);
    g_draw_seq++;
    g_text_record_count = 0;
    g_code_block_count = 0;
    g_scrollable_block_count = 0;
    g_pending_dirty = union_rect(box_prev, box_a);
    g_pending_dirty_valid = YES;
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(g_pending_dirty.origin.x, g_pending_dirty.origin.y,
        g_pending_dirty.size.width, g_pending_dirty.size.height));
    render_fn(width, height);
    platform_batch_end();
    paint_selection_highlight(ctx);
    CGContextRestoreGState(ctx);
    rc = headless_dump_png(ctx, "/tmp/drag_phase_1.png");
    if (rc != 0) { CGContextRelease(ctx); return rc; }

    // Phase 2: shrink to B (the drag-back), incremental the same way.
    // A B of all zeros means release-to-clear (mouseUp within 4px of the
    // anchor): selection off, damage is the old box only — exactly the
    // mouseUp-clear path, the gesture end this test exists for.
    int clearing = (bx1 == 0.0f && by1 == 0.0f && bx2 == 0.0f && by2 == 0.0f);
    NSRect box_b = box_a;
    if (!clearing) {
        g_select_start = NSMakePoint(bx1, by1);
        g_select_end = NSMakePoint(bx2, by2);
        box_b = selection_bounds_expanded(24.0f);
    } else {
        g_has_selection = NO;
    }
    g_draw_seq++;
    g_text_record_count = 0;
    g_code_block_count = 0;
    g_scrollable_block_count = 0;
    g_pending_dirty = clearing ? box_a : union_rect(box_a, box_b);
    g_pending_dirty_valid = YES;
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(g_pending_dirty.origin.x, g_pending_dirty.origin.y,
        g_pending_dirty.size.width, g_pending_dirty.size.height));
    render_fn(width, height);
    platform_batch_end();
    paint_selection_highlight(ctx);
    CGContextRestoreGState(ctx);
    rc = headless_dump_png(ctx, "/tmp/drag_phase_2.png");
    if (rc != 0) { CGContextRelease(ctx); return rc; }

    g_current_cg_context = NULL;
    g_pending_dirty_valid = NO;

    CGContextRelease(ctx);
    // Final accumulation already dumped as phase 2; copy it to the output
    // (re-encoding from a released context is impossible, so dump first).
    if (strcmp(output_path, "/tmp/drag_phase_2.png") == 0) return 0;
    NSFileManager* fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:[NSString stringWithUTF8String:output_path] error:NULL];
    BOOL success = [fm copyItemAtPath:@"/tmp/drag_phase_2.png"
                               toPath:[NSString stringWithUTF8String:output_path]
                                error:NULL];

    return success ? 0 : -5;
}

// Repaint-idempotence probe (pill-cache MISS/HIT parity): render the same
// frame twice onto one bitmap without clearing — caches stay warm across
// the two passes exactly like live scrolling — and dump both phases. Any
// byte difference is a cache-state-dependent paint defect (a miss painting
// differently from a hit); identical bytes prove MISS≡HIT. Full damage
// both phases: this isolates cache-state paint, not damage culling (the
// strip-parity script covers that axis separately). Test binary only.
int platform_render_repaint_png(const char* out_a, const char* out_b, const char* out_c, int width, int height,
    void (*render_fn)(int width, int height))
{
    if (!out_a || !out_b || !out_c || width <= 0 || height <= 0 || !render_fn) return -1;

    float backing = 1.0f;
#ifdef TEST_HOOKS
    if (g_test_scale > 0.0f) backing = g_test_scale;
#endif
    int pixel_w = (int)(width * backing);
    int pixel_h = (int)(height * backing);
    if (pixel_w <= 0 || pixel_h <= 0) return -2;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        NULL,
        (size_t)pixel_w,
        (size_t)pixel_h,
        8,
        (size_t)pixel_w * 4,
        colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(colorSpace);

    if (!ctx) return -2;

    // Flip context coordinate space to match flipped view
    CGContextTranslateCTM(ctx, 0, pixel_h);
    CGContextScaleCTM(ctx, backing, -backing);
    g_output_scale = backing;
    g_current_cg_context = ctx;

    // Three passes: P0 cold, P1/P2 warm. P0!=P1==P2 isolates warm-cache
    // state; P0!=P1!=P2 isolates per-pass accumulation (mutating caches).
    const char* outs[3] = { out_a, out_b, out_c };
    for (int phase = 0; phase < 3; phase++) {
        g_draw_seq++;
        g_text_record_count = 0;
        g_code_block_count = 0;
        g_scrollable_block_count = 0;
        g_last_ul.valid = NO; // link-underline continuation is per-render (#101)
        // Headless repaint has no AppKit dirty rect: full redraw, both phases.
        g_pending_dirty_valid = NO;
        render_fn(width, height);
        platform_batch_end();
        // Warm-cache accounting per phase: hits/misses/flushes pin down
        // which cache tier diverged when the phase PNGs differ.
        fprintf(stderr, "REPAINT phase=%d shape_hits=%llu shape_misses=%llu atlas_flushes=%llu\n",
            phase, (unsigned long long)g_shape_hits,
            (unsigned long long)g_shape_misses,
            (unsigned long long)g_atlas_flushes);
        // Headless selection captures paint the same highlight as live draws.
        if (g_has_selection || g_select_all) paint_selection_highlight(ctx);
        int rc = headless_dump_png(ctx, outs[phase]);
        if (rc != 0) { g_current_cg_context = NULL; CGContextRelease(ctx); return rc; }
    }

    g_current_cg_context = NULL;
    g_pending_dirty_valid = NO;

    CGContextRelease(ctx);
    return 0;
}

// Scroll-copy plan probe: report the copy/seam-band decision for the given
// (dy, scale, view height, overshoot) so CI pins the residue rules headlessly.
void platform_probe_scroll_plan(float dy, float scale, float view_h, float overshoot,
    int* use_copy, float* copy_dy, float* band_y, float* band_h) {
    ScrollCopyPlan p = scroll_copy_plan(dy, scale, view_h, overshoot);
    if (use_copy) *use_copy = p.use_copy;
    if (copy_dy) *copy_dy = p.copy_dy;
    if (band_y) *band_y = p.band_y;
    if (band_h) *band_h = p.band_h;
}
#endif

// Native window tabbing (#49): two AppKit calls, no custom chrome. Kept at
// end-of-file per the SIZE NOTE (mid-file bytes shift hot layout and cost
// ~3x via page-boundary cascade; see prime_frame_decode above).
static void apply_native_tabbing(NSWindow* w) {
    if (!w) return;
    w.tabbingMode = NSWindowTabbingModePreferred;
    [NSWindow setAllowsAutomaticWindowTabbing:YES];
}

#ifdef TEST_HOOKS
// Contract probe: configures a scratch window through the exact helper
// platform_init uses and reports whether the preference stuck. Headless-safe
// (the window is never shown); restores the class default it overwrote.
int platform_test_tabbing(void) {
    [NSApplication sharedApplication];
    BOOL prev = [NSWindow allowsAutomaticWindowTabbing];
    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    if (!w) { [NSWindow setAllowsAutomaticWindowTabbing:prev]; return 0; }
    apply_native_tabbing(w);
    int ok = ([w tabbingMode] == NSWindowTabbingModePreferred &&
        [NSWindow allowsAutomaticWindowTabbing]) ? 1 : 0;
    [w close];
    [NSWindow setAllowsAutomaticWindowTabbing:prev];
    return ok;
}
#endif

// System appearance (#47): mapping + window chrome, kept at end-of-file per
// the SIZE NOTE (see prime_frame_decode above).
static int appearance_is_dark(NSAppearance* a) {
    if (!a) return 1; // fail dark: preserves the historical default theme
    NSString* best = [a bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    return [best isEqualToString:NSAppearanceNameDarkAqua] ? 1 : 0;
}

// Overscroll strip (#104): the rubber-band translate leaves a strip the
// view never paints, so the window background shows through. It must track
// the APP theme — a `t` override can diverge it from system appearance —
// and use DeviceRGB so the numbers match the CG content fills exactly
// (calibrated-vs-device was a visible shade off in dark mode).
static int g_synced_theme_dark = -1;

static void apply_window_appearance(BOOL dark) {
    if (!g_window) return;
    // AGENTS.md palettes verbatim: dark #121212, light #FAFAFA.
    if (dark) {
        [g_window setBackgroundColor:[NSColor colorWithDeviceRed:18.0f/255.0f
            green:18.0f/255.0f blue:18.0f/255.0f alpha:1.0]];
    } else {
        [g_window setBackgroundColor:[NSColor colorWithDeviceRed:250.0f/255.0f
            green:250.0f/255.0f blue:250.0f/255.0f alpha:1.0]];
    }
}

// App-theme sync (#104): Zig calls this whenever the app theme changes
// (toggle, system appearance, first draw). Cached: repaints only on flip.
void platform_sync_theme(int dark) {
    int d = dark ? 1 : 0;
    if (d == g_synced_theme_dark) return;
    g_synced_theme_dark = d;
    apply_window_appearance(d);
}

#ifdef TEST_HOOKS
// Theme-sync contract probe (#104): headless-safe, no window needed.
// Returns the last synced theme: 1 dark, 0 light, -1 never synced.
int platform_test_theme_synced(void) {
    return g_synced_theme_dark;
}
#endif

#ifdef TEST_HOOKS
// Mapping contract probe: DarkAqua must read dark, Aqua must read light.
// Pure AppKit objects, no window server needed — deterministic headless.
int platform_test_appearance(void) {
    NSAppearance* dark = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    NSAppearance* aqua = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    if (!dark || !aqua) return -1;
    return (appearance_is_dark(dark) == 1 && appearance_is_dark(aqua) == 0) ? 1 : 0;
}
#endif

// External link opener (#46): the Zig router bounces non-# non-.md links
// back here so http(s), other schemes, and non-md locals keep their exact
// historical NSWorkspace path. Ship code (called from onLink), at EOF per
// the SIZE NOTE (see prime_frame_decode above).
void platform_open_url_external(const char* url, int url_len) {
    if (!url || url_len <= 0) return;
    NSString* urlStr = [[NSString alloc] initWithBytes:url
        length:(NSUInteger)url_len encoding:NSUTF8StringEncoding];
    if (!urlStr) return;
    NSURL* nsurl = [NSURL URLWithString:urlStr];
    if (nsurl) [[NSWorkspace sharedWorkspace] openURL:nsurl];
}
// Image completeness (#45): helpers kept at end-of-file per the SIZE NOTE
// (see prime_frame_decode above).
static int image_url_is_remote(NSString* s) {
    return ([s hasPrefix:@"http://"] || [s hasPrefix:@"https://"]) ? 1 : 0;
}

// Shared remote-fetch session: ephemeral (no disk persistence), NO shared
// URLCache (the 12-slot image cache above is the bound — an unbounded
// NSURLCache would violate it), bounded timeouts so blocked hosts fail
// into the placeholder instead of dangling. Timeouts mirror the Zig
// transport contract (remote_policy.zig FETCH_TIMEOUT_MS = 8 s); MAX_REDIRECTS
// (3) and MAX_IMAGE_BYTES (8 MiB) are enforced by the delegate below.
#define READ_REMOTE_MAX_BYTES (8 * 1024 * 1024)
#define READ_REMOTE_MAX_REDIRECTS 3
// Fetch delegate (#390): enforces what dataTaskWithURL:completionHandler:
// cannot — (1) cancel over-budget bodies in didReceiveResponse via
// expectedContentLength, (2) accumulate a byte counter in didReceiveData
// and cancel past MAX_IMAGE_BYTES (unbounded NSData otherwise), (3) cap
// redirects at 3. Completion blocks still receive (nil-data, cancelled)
// for over-budget loads and fail into the placeholder.
@interface ImageFetchDelegate : NSObject <NSURLSessionDataDelegate>
@end
// Per-task counters without NSDictionary (no heap churn per byte batch):
// tasks are few (bounded by the 64-slot image cache), so a small static
// ring suffices. Past 16 CONCURRENT fetches two live tasks may share a
// slot: byte counts merge and the sharers may cancel early — fail-safe
// (a placeholder, never an unbounded buffer). Stale slots age out on reuse.
#define FETCH_TRACK_MAX 16
static NSURLSessionTask* fetch_task[FETCH_TRACK_MAX] = { nil };
static long long fetch_bytes[FETCH_TRACK_MAX] = { 0 };
static int fetch_redirects[FETCH_TRACK_MAX] = { 0 };
static int fetch_track_pos = 0;
static int fetch_track_slot(NSURLSessionTask* task) {
    for (int i = 0; i < FETCH_TRACK_MAX; i++)
        if (fetch_task[i] == task) return i;
    int slot = fetch_track_pos;
    fetch_track_pos = (fetch_track_pos + 1) % FETCH_TRACK_MAX;
    fetch_task[slot] = task;
    fetch_bytes[slot] = 0;
    fetch_redirects[slot] = 0;
    return slot;
}
static void fetch_track_drop(NSURLSessionTask* task) {
    for (int i = 0; i < FETCH_TRACK_MAX; i++)
        if (fetch_task[i] == task) { fetch_task[i] = nil; fetch_bytes[i] = 0; fetch_redirects[i] = 0; }
}
static NSURLSession* image_session(void) {
    static NSURLSession* s = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration* cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.URLCache = nil;
        // No credential/cookie persistence: each fetch is standalone.
        cfg.URLCredentialStorage = nil;
        cfg.HTTPCookieStorage = nil;
        cfg.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
        cfg.timeoutIntervalForRequest = 8.0;
        cfg.timeoutIntervalForResource = 8.0;
        ImageFetchDelegate* delegate = [[ImageFetchDelegate alloc] init];
        // Delegate queue semantics: NSOperationQueue is Foundation (no new
        // framework); a serial max-1 queue bounds delegate work.
        NSOperationQueue* q = [[NSOperationQueue alloc] init];
        [q setMaxConcurrentOperationCount:1];
        s = [NSURLSession sessionWithConfiguration:cfg delegate:delegate delegateQueue:q];
    });
    return s;
}
@implementation ImageFetchDelegate
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
        didReceiveResponse:(NSURLResponse *)response
        completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    long long expected = [response expectedContentLength];
    if (expected > READ_REMOTE_MAX_BYTES) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
        didReceiveData:(NSData *)data {
    (void)session;
    int slot = fetch_track_slot(task);
    fetch_bytes[slot] += (long long)[data length];
    if (fetch_bytes[slot] > READ_REMOTE_MAX_BYTES) [task cancel];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
        willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
        completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session; (void)response;
    int slot = fetch_track_slot(task);
    if (fetch_redirects[slot] >= READ_REMOTE_MAX_REDIRECTS) {
        completionHandler(nil);
        return;
    }
    fetch_redirects[slot]++;
    completionHandler(request);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
        didCompleteWithError:(NSError *)error {
    (void)session; (void)error;
    fetch_track_drop(task);
}
@end

// Document directory for relative image paths: dirname of the open file,
// stored verbatim (the process never chdirs, so relative stays valid).
// Empty/absent path clears it (built-in default doc).
void platform_set_document_dir(const char* path, int path_len) {
    // New document: drain image decodes so RSS stays bounded across docs
    // and no stale cross-doc hit can serve (#387). Cheap (<=12 slots).
    image_cache_clear();
    g_doc_dir[0] = '\0';
    if (!path || path_len <= 0) return;
    int end = path_len;
    while (end > 0 && path[end - 1] != '/') end--;
    if (end > 0) end--; // drop the '/'
    if (end <= 0) return; // bare filename: CWD resolution already covers it
    if (end > (int)sizeof(g_doc_dir) - 1) end = (int)sizeof(g_doc_dir) - 1;
    memcpy(g_doc_dir, path, end);
    g_doc_dir[end] = '\0';
}

// Join helper shared by resolve_image_path and the contract probe below.
static int image_path_exists_joined(const char* dir, NSString* rel) {
    if (!dir || !dir[0] || !rel) return 0;
    NSString* docDir = [[NSString alloc] initWithUTF8String:dir];
    if (!docDir) return 0;
    NSString* full = [docDir stringByAppendingPathComponent:rel];
    return [[NSFileManager defaultManager] fileExistsAtPath:full] ? 1 : 0;
}

// Muted alt text inside loading/failed placeholder boxes. Truncates at a
// UTF-8 boundary to fit ~7px/char at 12px; drawn UNRECORDED — the box
// interior has no layout text_run counterpart (only the caption below is a
// run), so recording it would ghost the selection/hit-test record model
// that damage-parity tests pin via platform_text_record_count. Skipped for
// tiny boxes and empty alt (decorative images stay a plain box).
static void draw_placeholder_alt(CGContextRef ctx, const char* alt, int alt_len,
        float x, float y, float w, float h) {
    if (!alt || alt_len <= 0 || w < 60.0f || h < 26.0f) return;
    int cap = (int)((w - 16.0f) / 7.0f);
    if (cap > 96) cap = 96;
    if (cap <= 0) return;
    int n = alt_len < cap ? alt_len : cap;
    while (n > 0 && ((unsigned char)alt[n] & 0xC0) == 0x80) n--;
    if (n <= 0) return;
    draw_text_legacy(ctx, alt, n, x + 8.0f, y + h * 0.5f - 7.0f, 12.0f,
        0, 0, 0, 0, 140, 140, 145, 255, 0, NULL, 0);
}

#ifdef TEST_HOOKS
// Doc-dir resolution contract: existence through the exact join
// resolve_image_path uses. Deterministic on any macOS: ("/","tmp") exists,
// a nonsense name does not. -1 = bad input (never 1/0 confusion).
int platform_test_image_resolve(const char* dir, int dirlen, const char* rel, int rellen) {
    if (!dir || dirlen <= 0 || !rel || rellen <= 0) return -1;
    char d[1024];
    char r[1024];
    if (dirlen >= (int)sizeof(d) || rellen >= (int)sizeof(r)) return -1;
    memcpy(d, dir, dirlen); d[dirlen] = '\0';
    memcpy(r, rel, rellen); r[rellen] = '\0';
    NSString* relStr = [[NSString alloc] initWithUTF8String:r];
    if (!relStr) return -1;
    return image_path_exists_joined(d, relStr);
}

// URL session contract: session exists, no shared cache, bounded timeouts.
// Bounds mirror remote_policy.zig (FETCH_TIMEOUT_MS = 8 s): request and
// resource timeouts are exactly 8 s, so a policy change here must update
// the Zig contract pin too.
int platform_test_image_session(void) {
    NSURLSession* s = image_session();
    if (!s) return 0;
    NSURLSessionConfiguration* c = s.configuration;
    if (!c) return 0;
    if (c.URLCache != nil) return 0;
    if (c.URLCredentialStorage != nil) return 0;
    if (c.HTTPCookieAcceptPolicy == NSHTTPCookieAcceptPolicyAlways) return 0;
    if (c.timeoutIntervalForRequest != 8.0) return 0;
    if (c.timeoutIntervalForResource != 8.0) return 0;
    if (s.delegate == nil) return 0;
    return 1;
}
#endif
// Secure-input gate, Carbon-free (#390): IsSecureEventInputEnabled arrives
// via dlopen of /System/Library/Frameworks/Carbon.framework — no link edge
// (see build.zig), loaded once and cached. A missing framework or symbol
// reads as inactive (fail-open: Copy is validation UX, never a secret).
// End-of-file per the SIZE NOTE (see prime_frame_decode above): mid-file
// bytes here would cascade ~3x via page-boundary shifts.
// dlfcn is libSystem (no new framework); the Carbon path is a literal.
static BOOL secure_input_active(void) {
    typedef Boolean (*SecureInputFn)(void);
    static int tried = 0;
    static SecureInputFn fn = NULL;
    if (!tried) {
        tried = 1;
        void* h = dlopen("/System/Library/Frameworks/Carbon.framework/Carbon", RTLD_LAZY | RTLD_LOCAL);
        if (h) {
            fn = (SecureInputFn)dlsym(h, "IsSecureEventInputEnabled");
            // Keep the handle open for the process lifetime (no dlclose):
            // the cached pointer must stay valid, and Carbon is a system
            // framework — no unload cost worth a use-after-close risk.
        }
    }
    return (fn && fn()) ? YES : NO;
}

// Heading outline picker (#48): native NSPanel + NSSearchField + NSTableView
// with zero custom drawing. Standard controls carry free AppKit-provided
// roles (AXWindow/AXSearchField/AXTable/AXRow) and follow the
// system appearance, so the picker works in both content themes. Jumps reuse
// on_scroll_to with exact document y: duplicate headings land precisely with
// no slug roundtrip. Logic lives in C functions (no per-method ObjC metadata
// bloat — see the size-gate postmortem); only the five AppKit-mandated
// delegate/action methods sit on ReadAppDelegate, plus a one-method panel
// subclass so Esc dismisses. Kept at end-of-file per the SIZE NOTE.
#define OUTLINE_MAX 512
typedef struct { int level; float y; char text[160]; } OutlineItem;
static OutlineItem g_outline_items[OUTLINE_MAX];
static int g_outline_count = 0;
// Filtered view: indices into g_outline_items (no per-show allocations).
static int g_outline_rows[OUTLINE_MAX];
static int g_outline_row_count = 0;
static NSPanel* g_outline_panel = nil;
static NSSearchField* g_outline_search = nil;
static NSTableView* g_outline_table = nil;
static id g_outline_delegate = nil; // ReadAppDelegate instance (id: no protocol adoption, per SIZE NOTE)

void platform_outline_add(int level, float y, const char* text, int text_len) {
    // Both callers send valid levels (Zig clamps 1-6, probe sends 1/3);
    // empties are skipped (nothing to display or filter).
    if (g_outline_count >= OUTLINE_MAX || !text || text_len <= 0) return;
    OutlineItem* it = &g_outline_items[g_outline_count++];
    it->level = level;
    it->y = y;
    int n = text_len < 159 ? text_len : 159;
    memcpy(it->text, text, n);
    it->text[n] = '\0';
}

// Plain-substring filter (case-insensitive): empty matches everything.
// Text is never null (add skips empties, probe NUL-fills).
static int outline_filter_matches(const char* text, NSString* filter) {
    if (!filter || [filter length] == 0) return 1;
    NSString* s = [[NSString alloc] initWithUTF8String:text];
    if (!s) return 0;
    return [s rangeOfString:filter options:NSCaseInsensitiveSearch].location != NSNotFound ? 1 : 0;
}

static NSString* outline_display_string(NSInteger row) {
    // AppKit only queries 0..count-1 after reloadData.
    OutlineItem* it = &g_outline_items[g_outline_rows[row]];
    // Nesting as a spaces prefix (level-1 * 2); %*s keeps it one call.
    return [NSString stringWithFormat:@"%*s%s", (it->level - 1) * 2, "", it->text];
}

static void outline_jump(void) {
    // Only reachable from panel controls; reloadData always clears stale
    // selections, so row is -1 (empty list, return) or valid.
    NSInteger row = [g_outline_table selectedRow];
    if (row < 0) {
        if (g_outline_row_count == 0) return;
        row = 0;
    }
    float y = g_outline_items[g_outline_rows[row]].y;
    [g_outline_panel close];
    if (g_callbacks.on_scroll_to) g_callbacks.on_scroll_to(y);
}

@interface OutlinePanel : NSPanel @end
@implementation OutlinePanel
- (void)cancelOperation:(id)sender { (void)sender; [self close]; } // Esc dismisses
@end

static void outline_ensure_built(void) {
    if (g_outline_panel) return;
    if (!g_outline_delegate) g_outline_delegate = [[ReadAppDelegate alloc] init];
    NSRect frame = NSMakeRect(0, 0, 440, 380);
    g_outline_panel = [[OutlinePanel alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskUtilityWindow
        backing:NSBackingStoreBuffered defer:NO];
    [g_outline_panel setTitle:@"Headings"];
    [g_outline_panel center];
    NSView* content = [g_outline_panel contentView];

    g_outline_search = [[NSSearchField alloc] initWithFrame:NSMakeRect(12, 380 - 36, 440 - 24, 24)];
    [g_outline_search setPlaceholderString:@"Filter headings"];
    // No target/action: Enter arrives via insertNewline:, so the clear (x)
    // button never misfires a jump.
    [g_outline_search setDelegate:g_outline_delegate];
    [content addSubview:g_outline_search];

    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 12, 440 - 24, 380 - 56)];
    [scroll setHasVerticalScroller:YES];
    [scroll setBorderType:NSBezelBorder];
    g_outline_table = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 440 - 24, 380 - 56)];
    NSTableColumn* col = [[NSTableColumn alloc] initWithIdentifier:@"heading"];
    [g_outline_table addTableColumn:col];
    [g_outline_table setHeaderView:nil];
    // Data source only (no delegate methods exist); mouse users click a
    // row then Enter (hidden default button below) — double-click is not
    // in the acceptance criteria and costs sends + metadata.
    [g_outline_table setDataSource:g_outline_delegate];
    [scroll setDocumentView:g_outline_table];
    [content addSubview:scroll];

    // Hidden default button so Enter jumps even with the list focused.
    NSButton* enter = [[NSButton alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    [enter setKeyEquivalent:@"\r"];
    [enter setTarget:g_outline_delegate];
    [enter setAction:@selector(outlineJump:)];
    [enter setTransparent:YES];
    [enter setAccessibilityElement:NO];
    [content addSubview:enter];
}

static int outline_rebuild(NSString* filter) {
    outline_ensure_built();
    g_outline_row_count = 0;
    // g_outline_count never exceeds OUTLINE_MAX (add caps it), so rows fits.
    for (int i = 0; i < g_outline_count; i++) {
        if (!outline_filter_matches(g_outline_items[i].text, filter)) continue;
        g_outline_rows[g_outline_row_count++] = i;
    }
    [g_outline_table reloadData];
    // No auto-select: Enter with no selection jumps to the first row
    // (see outline_jump), so typing + Enter never needs the list focused.
    return g_outline_row_count;
}

void platform_outline_show(void) {
    outline_ensure_built();
    [g_outline_search setStringValue:@""];
    outline_rebuild(@"");
    [g_outline_panel makeKeyAndOrderFront:nil];
    [g_outline_panel makeFirstResponder:g_outline_search];
    g_outline_count = 0; // accumulation consumed; the next open re-adds
}

#ifdef TEST_HOOKS
// Filter contract: case-insensitive plain substring, empty matches all.
// Length-delimited (never trusts NUL); -1 = bad input.
int platform_test_outline_filter(const char* text, int text_len, const char* filter, int filter_len) {
    if (!text || text_len < 0 || !filter || filter_len < 0) return -1;
    char fb[256];
    if (filter_len >= (int)sizeof(fb)) return -1;
    memcpy(fb, filter, filter_len); fb[filter_len] = '\0';
    NSString* f = [[NSString alloc] initWithUTF8String:fb];
    if (!f) return -1;
    char tb[1024];
    int tn = text_len < (int)sizeof(tb) - 1 ? text_len : (int)sizeof(tb) - 1;
    memcpy(tb, text, tn); tb[tn] = '\0';
    return outline_filter_matches(tb, f);
}

// Panel-build contract: two adds + headless content build yields two rows
// (construction only — never ordered front, so headless-safe).
int platform_test_outline_build(void) {
    outline_ensure_built();
    g_outline_count = 0;
    platform_outline_add(1, 50.0f, "Alpha", 5);
    platform_outline_add(3, 300.0f, "Beta", 4);
    int rows = outline_rebuild(@"");
    g_outline_count = 0;
    return rows == 2 ? 1 : 0;
}
// RTL run-face probe (issue #50 follow-up): CoreText cascades, so
// Hebrew/Arabic runs never need substitution — always 0. Headless-safe.
int platform_test_bidi_face(const char* text, int text_len, int is_mono, int is_heading) {
    (void)text; (void)text_len; (void)is_mono; (void)is_heading;
    return 0;
}
#endif

// Open files (issue #43): Cmd+O panel, window drag-and-drop, Dock-icon
// drop. All three entry points (thin methods, mid-file) funnel through
// read_open_file_url: validated picks go to Zig (which swaps the mmap
// and resets scroll/selection); anything else gets a native alert,
// never silent absorption. Kept at end-of-file per the SIZE NOTE
// (mid-file bytes shift hot layout and cost ~3x via page-boundary
// cascade; see prime_frame_decode above).
static BOOL read_url_is_markdown(NSURL* u) {
    NSString* e = [[u pathExtension] lowercaseString];
    return [e isEqualToString:@"md"] || [e isEqualToString:@"markdown"] ||
           [e isEqualToString:@"mdown"] || [e isEqualToString:@"mkd"] ||
           [e isEqualToString:@"txt"] || [e isEqualToString:@"text"];
}

static void read_reject_url(NSURL* u, NSString* reason) {
    NSString* name = [u lastPathComponent];
    if (!name) name = @"that file";
    NSAlert* a = [[NSAlert alloc] init];
    [a setMessageText:@"Could not open the file"];
    [a setInformativeText:[NSString stringWithFormat:@"“%@” %@", name, reason]];
    [a addButtonWithTitle:@"OK"];
    [a setAlertStyle:NSAlertStyleWarning];
    [a runModal];
}

static void read_open_file_url(NSURL* u) {
    // Extension gate only: directories/unreadables that slip past fail
    // the Zig mmap swap silently (document kept, no crash); anything
    // else here is exactly what the alert is for.
    if (!u || !g_callbacks.on_open_file) return;
    if (!read_url_is_markdown(u)) {
        read_reject_url(u, @"isn't a Markdown or text file.");
        return;
    }
    const char* p = [[u path] fileSystemRepresentation];
    if (p) g_callbacks.on_open_file(p, (int)strlen(p));
}

static NSURL* read_drop_url(id sender) {
    NSArray* urls = [[sender draggingPasteboard] readObjectsForClasses:@[[NSURL class]]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    return [urls count] > 0 ? urls[0] : nil;
}

// Document switch (issues #43/#46): the old selection belongs to the old
// text model. Zig calls this after swapping the mmap, before redraw.
void platform_clear_selection(void) {
    g_has_selection = NO;
    g_select_all = NO;
    g_selection_mode = 0;
}

#ifdef TEST_HOOKS
// Extension-gate contract probe (issue #43): 1 when this path would pass
// the Markdown filter. Headless-safe: no panel, no window.
int platform_test_markdown_ext(const char* path, int path_len) {
    if (!path || path_len <= 0) return 0;
    NSString* s = [[NSString alloc] initWithBytes:path length:(NSUInteger)path_len encoding:NSUTF8StringEncoding];
    if (!s) return 0;
    return read_url_is_markdown([NSURL fileURLWithPath:s]) ? 1 : 0;
}
#endif

// External-change watcher (issue #44): a GCD vnode dispatch source on the
// document. Event-driven on the main queue — no polling thread, no timer,
// zero idle cost — exactly what the issue prescribes (VISION.md forbids
// concurrency without a proven win; this is a main-queue event, not a hot
// thread). Kept at end-of-file per the SIZE NOTE.
static dispatch_source_t g_file_source = NULL;

void platform_unwatch_file(void) {
    // The cancel handler closes the fd; dropping our reference here is
    // enough (re-watch opens a fresh fd, so nothing double-closes).
    if (g_file_source) {
        dispatch_source_cancel(g_file_source);
        g_file_source = NULL;
    }
}

void platform_watch_file(const char* path, int path_len) {
    platform_unwatch_file();
    if (!path || path_len <= 0 || path_len >= 2048) return;
    char buf[2048];
    memcpy(buf, path, (size_t)path_len);
    buf[path_len] = '\0';
    int fd = open(buf, O_EVTONLY);
    if (fd < 0) return;
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE,
        (uintptr_t)fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE,
        dispatch_get_main_queue());
    if (!src) { close(fd); return; }
    g_file_source = src;
    dispatch_source_set_event_handler(src, ^{
        if (g_callbacks.on_file_changed) g_callbacks.on_file_changed();
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });
    dispatch_resume(src);
}

#ifdef TEST_HOOKS
// Watcher-arm probe (issue #44): 1 while a vnode source is armed.
// Headless-safe: firing needs a run loop, but arming does not.
int platform_test_watch_active(void) {
    return g_file_source ? 1 : 0;
}
#endif
// Find bar (issue #42): a minimal native panel — query field plus count
// label. Typing searches live through on_find_query; Enter and
// Shift+Enter cycle through on_find_next; Esc or the close button
// dismisses through on_find_closed and returns focus to the reading
// view, so single-letter keys work again immediately. NSTextField owns
// all editing behavior (typing, Cmd+A/C/V in the field), so the view's
// keyDown never sees find typing. End-of-file per the SIZE NOTE.
static NSPanel* g_find_panel = nil;
static NSTextField* g_find_field = nil;
static NSTextField* g_find_label = nil;
static BOOL g_find_had_query = NO;

void platform_find_show_count(int current, int total) {
    if (!g_find_label) return;
    if (!g_find_had_query) {
        [g_find_label setStringValue:@""];
    } else if (total <= 0) {
        [g_find_label setStringValue:@"No matches"];
    } else {
        [g_find_label setStringValue:[NSString stringWithFormat:@"%d of %d", current, total]];
    }
}

void platform_find_hide(void) {
    if (g_find_panel && [g_find_panel isVisible]) [g_find_panel orderOut:nil];
}

static void read_find_close(void) {
    if (g_callbacks.on_find_closed) g_callbacks.on_find_closed();
    if (g_window && g_main_view) [g_window makeFirstResponder:g_main_view];
}

static NSTextField* read_find_label(CGFloat y, CGFloat size) {
    NSTextField* l = [[NSTextField alloc] initWithFrame:NSMakeRect(12, y, 296, 20)];
    [l setBezeled:NO];
    [l setDrawsBackground:NO];
    [l setEditable:NO];
    [l setSelectable:NO];
    [[l cell] setFont:[NSFont systemFontOfSize:size]];
    [[l cell] setTextColor:[NSColor secondaryLabelColor]];
    return l;
}

static void read_find_show(void) {
    if (!g_find_panel) {
        NSRect fr = g_window ? [g_window frame] : NSMakeRect(0, 0, 1200, 800);
        CGFloat pw = 320.0, ph = 108.0;
        NSRect pr = NSMakeRect(fr.origin.x + fr.size.width - pw - 24.0,
                               fr.origin.y + fr.size.height - ph - 64.0, pw, ph);
        g_find_panel = [[NSPanel alloc] initWithContentRect:pr
            styleMask:NSTitledWindowMask|NSClosableWindowMask backing:NSBackingStoreBuffered defer:NO];
        [g_find_panel setTitle:@"Find"];
        [g_find_panel setFloatingPanel:YES];
        [g_find_panel setBecomesKeyOnlyIfNeeded:NO];
        [g_find_panel setHidesOnDeactivate:NO];
        [g_find_panel setDelegate:[NSApp delegate]];
        NSView* cv = [g_find_panel contentView];
        g_find_field = [[NSTextField alloc] initWithFrame:NSMakeRect(12, 60, 196, 24)];
        [g_find_field setPlaceholderString:@"Find in document"];
        [g_find_field setDelegate:[NSApp delegate]];
        [cv addSubview:g_find_field];
        g_find_label = read_find_label(62, 12.0);
        [g_find_label setFrame:NSMakeRect(214, 62, 94, 20)];
        [cv addSubview:g_find_label];
        NSTextField* hint = read_find_label(12, 11.0);
        [hint setStringValue:@"Enter next, Shift+Enter previous, Esc close"];
        [cv addSubview:hint];
    }
    [g_find_panel makeKeyAndOrderFront:nil];
    [g_find_field selectText:nil];
}

// Plugin launcher source (issue #323) lives in macos_plugin.m and is
// included here — one TU, so the -Oz machine outliner sees the same code
// as before the split and ship __TEXT stays byte-identical (AGENTS.md §7).
// READ_PLUGIN_STUB=1 (twin builds, -Dplugin_stub) includes the empty stub
// instead; same TU, same flags. Nothing plugin-shaped remains inline here.
#if READ_PLUGIN_STUB
#include "macos_plugin_stub.m"
#else
#include "macos_plugin.m"
#endif

// Prerendered pill cache (#389 GPU): rounded-rect rasters keyed by
// (geometry + fill + border). At EOF per the SIZE NOTE (see
// prime_frame_decode above): the cache body is the largest new code on the
// pill path, and mid-file bytes cascade ~3x via page-boundary shifts.
// Key covers every input, so a hit paints bit-identical pixels to the
// direct path (same radius clamp, same 1px hairline): one GPU textured
// quad instead of per-frame arcs + stroke.
#define PILL_CACHE_CAP 8
typedef struct {
    float w, h, r;
    uint32_t fill;   // packed RGBA
    uint32_t border; // packed RGBA
    CGImageRef img;  // retained raster at RASTER_SCALE, NULL when empty
    int iw, ih;      // raster px
} PillCacheEntry;
static PillCacheEntry g_pill_cache[PILL_CACHE_CAP]; // BSS: no binary cost

static inline uint32_t pill_pack(unsigned char r, unsigned char g, unsigned char b, unsigned char a) {
    return ((uint32_t)r << 24) | ((uint32_t)g << 16) | ((uint32_t)b << 8) | a;
}

// Shared rounded-rect path builder (pill + copy-button bg): identical arcs
// to the historical direct path, factored once.
static void pill_build_path(CGContextRef ctx, float x, float y, float w, float h, float radius) {
    float r = fminf(radius, fminf(w, h) * 0.5f);
    float x0 = x, y0 = y, x1 = x + w, y1 = y + h;
    CGContextMoveToPoint(ctx, x0 + r, y0);
    CGContextAddLineToPoint(ctx, x1 - r, y0);
    CGContextAddArcToPoint(ctx, x1, y0, x1, y0 + r, r);
    CGContextAddLineToPoint(ctx, x1, y1 - r);
    CGContextAddArcToPoint(ctx, x1, y1, x1 - r, y1, r);
    CGContextAddLineToPoint(ctx, x0 + r, y1);
    CGContextAddArcToPoint(ctx, x0, y1, x0, y1 - r, r);
    CGContextAddLineToPoint(ctx, x0, y0 + r);
    CGContextAddArcToPoint(ctx, x0, y0, x0 + r, y0, r);
    CGContextClosePath(ctx);
}

// noinline: called from 2 sites (pill dispatch above, EOF prerender);
// one shared copy keeps __TEXT small (same pattern as record_text_quad).
static __attribute__((noinline)) void pill_fill_stroke(CGContextRef ctx,
                        unsigned char fr, unsigned char fg, unsigned char fb, unsigned char fa,
                        unsigned char br, unsigned char bg, unsigned char bb, unsigned char ba) {
    CGContextSetRGBFillColor(ctx, fr / 255.0f, fg / 255.0f, fb / 255.0f, fa / 255.0f);
    CGContextSetRGBStrokeColor(ctx, br / 255.0f, bg / 255.0f, bb / 255.0f, ba / 255.0f);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextDrawPath(ctx, kCGPathFillStroke);
}

static void pill_draw_cached_or_direct(float x, float y, float w, float h, float radius,
                        unsigned char fr, unsigned char fg, unsigned char fb, unsigned char fa,
                        unsigned char br, unsigned char bg, unsigned char bb, unsigned char ba) {
    if (!g_current_cg_context) return;
    if (w <= 0.0f || h <= 0.0f) return;
    CGContextRef ctx = g_current_cg_context;

    // 1x destinations take the direct vector path (same clip-parity rule
    // as blit_tinted_mask_batched): the slot holds a 2x raster, whose
    // downsampled blit under a damage clip never matches a fresh render
    // pixel-exactly (2026-10 drag-back residue, gestures 5/13/18: pill
    // fringe rows differ on incremental passes that blit while fresh
    // passes draw direct). No lookup, no prerender churn on 1x.
    // g_pill_direct is the tier-isolation bypass (test binary only).
    if (g_pill_direct || g_output_scale < 1.5f) {
        pill_build_path(ctx, x, y, w, h, radius);
        pill_fill_stroke(ctx, fr, fg, fb, fa, br, bg, bb, ba);
        return;
    }

    // Device-snapped blit origin (same convention as
    // blit_tinted_mask_batched): fractional pill positions — cumulative
    // text advances are fractional at any scroll offset — must not
    // phase-shift the nearest-neighbor blit frame to frame, or pill
    // borders shimmer against their device-snapped glyphs while the
    // visible set churns (live flicker on pill-dense lines).
    float dest_x = roundf(x * g_output_scale) / g_output_scale;
    float dest_y = roundf(y * g_output_scale) / g_output_scale;

    float r = fminf(radius, fminf(w, h) * 0.5f);
    uint32_t fill = pill_pack(fr, fg, fb, fa);
    uint32_t border = pill_pack(br, bg, bb, ba);
    // Direct-mapped lookup: pills of one theme share few identities.
    uint32_t key = (uint32_t)(w * 13.0f + h * 7.0f + r * 3.0f) ^ fill ^ (border * 0x9E3779B1u);
    PillCacheEntry* slot = &g_pill_cache[key % PILL_CACHE_CAP];
    // A miss prerenders into the slot first; the blit below is then shared
    // by both states, so a miss paints bit-identically to later hits and
    // slot churn (8 entries vs dozens of pill identities, evicting every
    // scroll frame) costs only re-rasterization, never a pixel pop.
    // Direct vector paint survives only as the fallback when the prerender
    // cannot land (oversize pill or a failed bitmap); it stays contained
    // so the #389 batch prime never leaks.
    if (!(slot->img && slot->w == w && slot->h == h && slot->r == r &&
          slot->fill == fill && slot->border == border)) {
        // Prerender into the slot: rasterize the same path once into a 2x
        // bitmap (evicting the collision). Pixel-identical by construction
        // on native-scale dests: same path, same colors, same 1px hairline
        // (1x dests never reach here — direct path above, clip-parity).
        {
            int iw = (int)ceilf(w * RASTER_SCALE);
            int ih = (int)ceilf(h * RASTER_SCALE);
            if (iw > 0 && ih > 0 && iw <= 1024 && ih <= 256) {
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                CGContextRef bc = CGBitmapContextCreate(NULL, iw, ih, 8, iw * 4, cs,
                    kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
                CGColorSpaceRelease(cs);
                if (bc) {
                    CGContextScaleCTM(bc, (float)RASTER_SCALE, (float)RASTER_SCALE);
                    pill_build_path(bc, 0, 0, w, h, r);
                    pill_fill_stroke(bc, fr, fg, fb, fa, br, bg, bb, ba);
                    CGImageRef img = CGBitmapContextCreateImage(bc);
                    CGContextRelease(bc);
                    if (img) {
                        if (slot->img) CGImageRelease(slot->img);
                        slot->img = img;
                        slot->w = w; slot->h = h; slot->r = r;
                        slot->fill = fill; slot->border = border;
                        slot->iw = iw; slot->ih = ih;
                    }
                }
            }
        }
    }
    if (slot->img && slot->w == w && slot->h == h && slot->r == r &&
        slot->fill == fill && slot->border == border) {
        // Raster-sized blit rect (never the user-space w/h): the slot holds
        // ceil-sized texels, so sizing from iw/ih keeps the texel map 1:1
        // on the snapped origin above.
        float bw = (float)slot->iw / (float)RASTER_SCALE;
        float bh = (float)slot->ih / (float)RASTER_SCALE;
        CGContextSaveGState(ctx);
        CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
        CGContextTranslateCTM(ctx, dest_x, dest_y + bh);
        CGContextScaleCTM(ctx, 1.0f, -1.0f);
        CGContextDrawImage(ctx, CGRectMake(0, 0, bw, bh), slot->img);
        CGContextRestoreGState(ctx);
        return;
    }
    CGContextSaveGState(ctx);
    pill_build_path(ctx, dest_x, dest_y, w, h, r);
    pill_fill_stroke(ctx, fr, fg, fb, fa, br, bg, bb, ba);
    CGContextRestoreGState(ctx);
}

// ZaTeX runtime math backend (LaTeX math plugin) lives in macos_zatex.m
// and is included here — one TU, same outliner discipline as the plugin
// launcher above (AGENTS.md §7). READ_PLUGIN_STUB=1 includes the empty
// stub instead; same TU, same flags. dlopen only, never linked.
#if READ_PLUGIN_STUB
#include "macos_zatex_stub.m"
#else
#include "macos_zatex.m"
#endif

// Font-name diet (issue #391 __TEXT): PostScript-name literals are the
// long pole (~15 sites: "IBMPlexSerif-BoldItalic", "SpaceGrotesk-Bold",
// the Georgia rung). The bundled faces' FAMILY names are short prefixes
// of those literals, and NSFontManager:fontWithFamily:traits:weight:size:
// resolves the style from traits — one family literal per face. Lookup
// order is unchanged: bundled PostScript name first (exact face,
// byte-identical pixels), then family+traits here, then system
// fallbacks in get_font_for_style. EOF per the SIZE NOTE.
static NSFont* diet_traits_font(NSString* family, NSFontTraitMask traits, float size, int weight) {
    NSFont* f = [[NSFontManager sharedFontManager] fontWithFamily:family
        traits:traits weight:weight size:size];
    if (f) return f;
    // Unbold/unitalic mask variants: the manager answers 0 traits for a
    // plain request on some families; retry bare.
    if (traits != 0) {
        f = [[NSFontManager sharedFontManager] fontWithFamily:family
            traits:0 weight:5 size:size];
    }
    return f;
}

static NSFont* diet_body_font(float size, int is_bold, int is_italic) {
    NSFontTraitMask traits = 0;
    if (is_bold) traits |= NSBoldFontMask;
    if (is_italic) traits |= NSItalicFontMask;
    // Only Regular/Bold/Italic ship for IBM Plex Serif (no BoldItalic TTF),
    // so skip IBM Plex Serif for bold+italic — otherwise diet_traits_font
    // falls back to upright Regular/Bold instead of resolving Georgia-BoldItalic.
    if (!(is_bold && is_italic)) {
        NSFont* f = diet_traits_font(@"IBM Plex Serif", traits, size, is_bold ? 9 : 5);
        if (f) return f;
    }
    // Legacy serif rung (was four Georgia PostScript literals): the
    // family+traits form resolves Bold/Italic/BoldItalic the same way.
    NSFont* g = diet_traits_font(@"Georgia", traits, size, is_bold ? 9 : 5);
    if (g) return g;
    if (is_bold && is_italic) {
        return [NSFont fontWithName:@"IBMPlexSerif-Bold" size:size];
    }
    return nil;
}

// Detect Hebrew/Arabic RTL codepoints (mirrors src/core/bidi.zig ranges).
// Kept at EOF per SIZE NOTE.
static int run_has_rtl(const char* text, int len) {
    for (int i = 0; i < len; ) {
        unsigned char c = (unsigned char)text[i];
        if (c < 0x80) { i++; continue; }
        unsigned int cp = 0;
        int adv = 1;
        if ((c & 0xE0) == 0xC0 && i + 1 < len) {
            cp = ((unsigned int)(c & 0x1F) << 6) | ((unsigned char)text[i + 1] & 0x3F);
            adv = 2;
        } else if ((c & 0xF0) == 0xE0 && i + 2 < len) {
            cp = ((unsigned int)(c & 0x0F) << 12) |
                 (((unsigned int)(unsigned char)text[i + 1] & 0x3F) << 6) |
                 ((unsigned char)text[i + 2] & 0x3F);
            adv = 3;
        } else if ((c & 0xF8) == 0xF0 && i + 3 < len) {
            adv = 4;
        }
        if ((cp >= 0x0590 && cp <= 0x05FF) ||
            (cp >= 0x0600 && cp <= 0x08FF) ||
            (cp >= 0xFB1D && cp <= 0xFDFD) ||
            (cp >= 0xFE70 && cp <= 0xFEFC)) return 1;
        i += adv;
    }
    return 0;
}

// Horizontal fit factor (<= 1.0) so RTL fallback faces (Arial Hebrew, Geeza Pro)
// never overflow the word slot allocated by viewport.zig:measureTextEx and
// collapse inter-word spaces or collide with adjacent words.
static float rtl_fit_scale(const char* text, int len, float raw_w, float font_size,
                           int is_bold, int is_italic, int is_mono, int is_heading) {
    if (raw_w <= 0.0f || font_size <= 0.0f) return 1.0f;
    float budget;
    if (is_mono) {
        budget = (float)len * font_size * 0.60f;
    } else {
        float non_ascii = is_heading ? 0.239f : (is_italic && !is_bold ? 0.212f : 0.232f);
        float space_em  = is_heading ? 0.220f : non_ascii;
        float sum = 0.0f;
        for (int i = 0; i < len; i++) {
            unsigned char c = (unsigned char)text[i];
            if (c >= 0x80) sum += non_ascii;
            else if (c == ' ') sum += space_em;
            else if (c == '.' || c == ',' || c == ':' || c == ';' || c == '!' || c == '\'') sum += 0.268f;
            else sum += 0.500f;
        }
        budget = sum * font_size;
    }
    if (budget > 0.0f && raw_w > budget) {
        float sx = budget / raw_w;
        return sx < 0.50f ? 0.50f : sx;
    }
    return 1.0f;
}

static NSFont* diet_heading_font(float size, int is_bold) {
    NSFont* f = diet_traits_font(@"Space Grotesk", is_bold ? NSBoldFontMask : 0, size, is_bold ? 9 : 5);
    if (f) return f;
    return nil;
}

static NSFont* diet_mono_font(float size, int unused) {
    (void)unused;
    NSFont* f = diet_traits_font(@"JetBrains Mono", 0, size, 5);
    if (f) return f;
    return nil;
}
