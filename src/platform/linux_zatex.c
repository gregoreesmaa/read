// ZaTeX runtime math backend for the Linux X11 port.
//
// Included by src/platform/linux.c — one TU, same discipline as
// macos.m including macos_zatex.m (AGENTS.md §7: this file plus its Zig
// seams count as plugin code; twin builds include linux_zatex_stub.c
// instead; same TU, same flags).
//
// Design mirrors macos_zatex.m: dlopen only, never linked. The engine
// (libzatex.so, built from the pinned third_party/zatex submodule)
// lays out synchronously over caller-owned BSS buffers. Absent engine
// (or any layout failure) reports fallback and the reader renders the
// source literally.
//
// Host duties (differs from macOS only in the font stack):
// - Glyph identity + advances come from one cached FreeType math face
//   (first layout resolves it via the per-glyph fontconfig fallback
//   path: STIX Two Math when installed, else the fontconfig match for
//   the probe codepoint — same "whatever covers math" stance as body
//   text; per-OS screenshot baselines absorb the raster difference).
// - Rule thickness is KaTeX parity 40/1000em for every kind (same
//   constant as macOS: explicit, not file truth, not NULL).
// - Variants, italic/kerning corrections, extents, ink bounds stay NULL
//   (deterministic engine fallbacks, same as macOS after the #380 diet).
// - ASCII formulas skip normalization zero-copy (already NFC); non-ASCII
//   passes through raw: the engine reports typed Invalid with offset
//   (no 100KB tables in-ship, same stance as macOS minus the NSString
//   pass — a divergence only for non-ASCII formulas, which still lay
//   out or fall back deterministically).
// - Draw consults the formula atlas (issue #355, same 2x/supersample
//   policy and key/identity contract as macos_zatex.m) with a FreeType
//   raster backend: a cached entry blits 1:1 at the snapped formula
//   origin; misses rasterize once at the destination scale into a
//   malloc'd 8-bit coverage slice. 1x draws and painted formulas
//   (issue #365: one white raster cannot tint two paints) stay on the
//   direct FreeType path below.
// - Caps negotiation (zatex_capabilities / _ex stride / x_scale / color
//   tails / typed latch) mirrors macos_zatex.m exactly.

#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <fontconfig/fontconfig.h>

#if defined(__clang__)
#pragma clang attribute push(__attribute__((minsize)), apply_to = function)
#endif

// ---------------------------------------------------------------------------
// C ABI mirror (must match zatex.h / macos_zatex.m; _Static_asserts below).
// ---------------------------------------------------------------------------

typedef struct {
    int32_t ha, db;
} ZatexExtents;

typedef struct {
    int32_t x0, y0, x1, y1;
} ZatexInkBox;

typedef struct {
    const void *ctx;
    uint16_t (*glyph_id)(const void *ctx, uint16_t font, uint32_t cp);
    int32_t (*advance)(const void *ctx, uint16_t font, uint16_t glyph);
    int32_t (*rule_thickness)(const void *ctx, uint16_t font, uint32_t kind);
    uint16_t (*glyph_variant)(const void *ctx, uint16_t font, uint16_t glyph, int32_t min_height);
    int32_t (*italic_correction)(const void *ctx, uint16_t font, uint16_t glyph);
    int32_t (*kern_correction)(const void *ctx, uint16_t font, uint16_t glyph, int32_t height, uint32_t corner);
    ZatexExtents (*extents)(const void *ctx, uint16_t font, uint16_t glyph);
    ZatexInkBox (*ink_bounds)(const void *ctx, uint16_t font, uint16_t glyph);
} ZatexMetrics;

typedef struct {
    uint16_t font_id;
    uint16_t size_units;
    int32_t x;
    int32_t baseline_y;
    uint32_t glyph_start;
    uint32_t glyph_count;
} ZatexRun;

#define ZATEX_RUN_SIZE_V1 20
#define ZATEX_RUN_SIZE_CUR 28
typedef struct {
    uint16_t font_id;
    uint16_t size_units;
    int32_t x;
    int32_t baseline_y;
    uint32_t glyph_start;
    uint32_t glyph_count;
    uint16_t x_scale;
    uint16_t _pad;
    uint32_t color;
} ZatexRunX;

typedef struct {
    int32_t x, y;
    uint32_t w, h;
} ZatexRule;

typedef struct {
    uint32_t width, height_above, depth_below;
    uint32_t nruns, nrules;
    int32_t status;
    uint32_t err_offset;
    const char *err_msg;
    size_t err_msg_len;
    int32_t err_code;
} ZatexLayout;

_Static_assert(sizeof(ZatexRun) == ZATEX_RUN_SIZE_V1, "ZatexRun must match zatex_run_v1_t");
_Static_assert(sizeof(ZatexRunX) == ZATEX_RUN_SIZE_CUR, "ZatexRunX must match zatex_run_t");
_Static_assert(__builtin_offsetof(ZatexRunX, x_scale) == 20, "x_scale at byte 20");
_Static_assert(__builtin_offsetof(ZatexRunX, color) == 24, "color at byte 24");
_Static_assert(sizeof(ZatexRule) == 16, "ZatexRule must match cabi.zig CRule");
_Static_assert(sizeof(ZatexLayout) == 56, "ZatexLayout must match cabi.zig CLayout");
_Static_assert(__builtin_offsetof(ZatexLayout, err_code) == 48, "err_code appended, old readers ignore the tail");

#define ZATEX_RUNS_CAP 256
#define ZATEX_RULES_CAP 64
#define ZATEX_GLYPHS_CAP 4096
#define ZATEX_INPUT_CAP 65536

enum { ZATEX_OK = 0, ZATEX_UNAVAILABLE = 1, ZATEX_FALLBACK = 2, ZATEX_OVERFLOW = 3, ZATEX_UNSUPPORTED = 4 };

// ---------------------------------------------------------------------------
// Engine loading (once per process).
// ---------------------------------------------------------------------------

typedef int32_t (*ZatexLayoutFn)(const char *, size_t, _Bool, const ZatexMetrics *,
                                 ZatexRun *, size_t, ZatexRule *, size_t,
                                 uint16_t *, size_t, ZatexLayout *);
typedef int32_t (*ZatexLayoutExFn)(const char *, size_t, _Bool, const ZatexMetrics *,
                                   void *, size_t, size_t, ZatexRule *, size_t,
                                   uint16_t *, size_t, ZatexLayout *);
typedef uint32_t (*ZatexCapsFn)(void);
#define ZATEX_CAP_X_SCALE (1u << 0)
#define ZATEX_CAP_RUN_COLOR (1u << 1)
#define ZATEX_CAP_NEED_COUNTS (1u << 2)
#define ZATEX_CAP_ERR_CODE (1u << 3)

#define ZATEX_FACE_SLOTS 16

static struct {
    ZatexLayoutExFn layout_ex;
    FT_Face face;
    FT_Face faces[ZATEX_FACE_SLOTS];
    uint64_t err_key;
    uint64_t last_diag_key;
    uint32_t err_offset;
    int32_t err_code;
    uint8_t tried_load;
    uint8_t missing_noticed;
#ifdef TEST_HOOKS
    ZatexLayoutFn layout;
    uint32_t engine_caps;
    uint32_t conform_ran;
    int32_t conform_count;
    uint8_t negotiated_ex;
    uint8_t has_color;
#endif
} z;

static int zatex_adopt_path(const char *p) {
    if (!p || !p[0]) return 0;
    void *h = dlopen(p, RTLD_NOW | RTLD_LOCAL);
    if (!h) return 0;
#ifdef TEST_HOOKS
    ZatexLayoutFn fn = (ZatexLayoutFn)dlsym(h, "zatex_layout_utf8");
    if (!fn) {
        dlclose(h);
        return 0;
    }
    z.layout = fn;
    z.layout_ex = (ZatexLayoutExFn)dlsym(h, "zatex_layout_utf8_ex");
    ZatexCapsFn cf = (ZatexCapsFn)dlsym(h, "zatex_capabilities");
    uint32_t caps = cf ? cf() : 0;
    z.engine_caps = caps;
    z.negotiated_ex = z.layout_ex != NULL && (!cf || (caps & ZATEX_CAP_X_SCALE) != 0);
#else
    ZatexLayoutExFn fn = (ZatexLayoutExFn)dlsym(h, "zatex_layout_utf8_ex");
    if (!fn) {
        dlclose(h);
        return 0;
    }
    z.layout_ex = fn;
#endif
    return 1;
}

// Engine search order: $READ_ZATEX_LIB (CI/test) → /usr/local/lib/libzatex.so.
// dlopen only, never linked.
static void zatex_try_load(void) {
    if (z.tried_load) return;
    z.tried_load = 1;
#ifdef TEST_HOOKS
    if (zatex_adopt_path(getenv("ZATEX_TEST_DYLIB"))) return;
#endif
    if (zatex_adopt_path(getenv("READ_ZATEX_LIB"))) return;
    (void)zatex_adopt_path("/usr/local/lib/libzatex.so");
}

// ---------------------------------------------------------------------------
// Metrics provider over one cached FreeType math face.
// ---------------------------------------------------------------------------
// linux.c owns: g_ft (FT_Library), fb_face_for(cp, is_mono) (per-glyph
// fontconfig fallback), blend_px, fill_rect_px, g_output_scale.

static void zatex_ensure_face(void) {
    if (z.face) return;
    register_app_fonts();
    if (!g_ft) return;
    // Probe codepoint in the math core (infix fraction slash).
    z.face = fb_face_for(0x2215, 0);
}

static FT_Face zatex_face_for(uint16_t font) {
    return (font < ZATEX_FACE_SLOTS && font && z.faces[font]) ? z.faces[font] : z.face;
}

static uint16_t zatex_glyph_id(const void *ctx, uint16_t font, uint32_t cp) {
    (void)ctx;
    zatex_ensure_face();
    if (!z.face || cp > 0x10FFFF) return 0;
    FT_Face face = z.face;
    if (font < ZATEX_FACE_SLOTS && font) {
        if (!z.faces[font]) {
            FT_Face cand = fb_face_for(cp, 0);
            z.faces[font] = cand ? cand : z.face;
        }
        face = z.faces[font];
    }
    FT_UInt gi = FT_Get_Char_Index(face, (FT_ULong)cp);
    if (!gi && cp == 0x20D7u) gi = FT_Get_Char_Index(face, 0x2192u);
    return (uint16_t)gi;
}

// Advance in thousandths of an em (engine unit), at the 100-unit face.
#define ZATEX_FONT_PX 100

static int32_t zatex_advance(const void *ctx, uint16_t font, uint16_t glyph) {
    (void)ctx;
    zatex_ensure_face();
    if (!z.face || glyph == 0) return 500;
    FT_Face face = zatex_face_for(font);
    if (FT_Set_Pixel_Sizes(face, 0, ZATEX_FONT_PX) != 0) return 500;
    if (FT_Load_Glyph(face, (FT_UInt)glyph, FT_LOAD_DEFAULT) != 0) return 500;
    // 26.6 fixed-point advance at 100px: * 10 / 64 = thousandths of an em.
    if (face->glyph->advance.x < 0) return 500;
    return (int32_t)(((int64_t)face->glyph->advance.x * 10 + 32) >> 6);
}

// KaTeX parity 40/1000em for every rule kind (macos_zatex.m: explicit,
// not file truth, not NULL — same reasoning).
static int32_t zatex_rule_thickness(const void *ctx, uint16_t font, uint32_t kind) {
    (void)ctx;
    (void)font;
    (void)kind;
    return 40;
}

static const ZatexMetrics zatex_metrics = {
    NULL, zatex_glyph_id, zatex_advance, zatex_rule_thickness, NULL, NULL, NULL,
    NULL, NULL,
};

// ---------------------------------------------------------------------------
// Layout buffers (BSS; main thread only).
// ---------------------------------------------------------------------------

static ZatexRule zatex_rules[ZATEX_RULES_CAP];
static uint16_t zatex_glyphs[ZATEX_GLYPHS_CAP];
static ZatexRunX zatex_runs_x[ZATEX_RUNS_CAP];
static int16_t zatex_adv_cache[ZATEX_GLYPHS_CAP];

static uint64_t zatex_key_of(const char *s, int n, int display) {
    uint64_t h = 0xcbf29ce484222325ULL;
    for (int i = 0; i < n; i++) {
        h ^= (unsigned char)s[i];
        h *= 0x100000001b3ULL;
    }
    h ^= (uint64_t)(display != 0);
    h *= 0x100000001b3ULL;
    return h ? h : 1;
}

static void zatex_diag(const char *msg) {
    fputs(msg, stderr);
}

static int zatex_layout_once(const char *tex, int tex_len, int display, ZatexLayout *out) {
    if (!tex || (uint32_t)(tex_len - 1) >= ZATEX_INPUT_CAP) return ZATEX_FALLBACK;
    zatex_try_load();
    zatex_ensure_face();
#ifdef TEST_HOOKS
    if (!z.layout || !z.face) return ZATEX_UNAVAILABLE;
    memset(out, 0, sizeof(*out));
    int32_t rc = z.negotiated_ex
        ? z.layout_ex(tex, (size_t)tex_len, display, &zatex_metrics,
                      zatex_runs_x, ZATEX_RUNS_CAP, ZATEX_RUN_SIZE_CUR,
                      zatex_rules, ZATEX_RULES_CAP,
                      zatex_glyphs, ZATEX_GLYPHS_CAP, out)
        : z.layout(tex, (size_t)tex_len, display, &zatex_metrics,
                   (ZatexRun *)zatex_runs_x, ZATEX_RUNS_CAP, zatex_rules, ZATEX_RULES_CAP,
                   zatex_glyphs, ZATEX_GLYPHS_CAP, out);
#else
    if (!z.layout_ex || !z.face) return ZATEX_UNAVAILABLE;
    memset(out, 0, sizeof(*out));
    int32_t rc = z.layout_ex(tex, (size_t)tex_len, display, &zatex_metrics,
                             zatex_runs_x, ZATEX_RUNS_CAP, ZATEX_RUN_SIZE_CUR,
                             zatex_rules, ZATEX_RULES_CAP,
                             zatex_glyphs, ZATEX_GLYPHS_CAP, out);
#endif
    if (rc == 0) {
        uint32_t n = out->nruns < ZATEX_RUNS_CAP ? out->nruns : ZATEX_RUNS_CAP;
#ifdef TEST_HOOKS
        if (!z.negotiated_ex) {
            for (int i = (int)n - 1; i >= 0; i--) {
                ZatexRun tmp = ((ZatexRun *)zatex_runs_x)[i];
                memcpy(&zatex_runs_x[i], &tmp, sizeof(ZatexRun));
                zatex_runs_x[i].x_scale = 0;
                zatex_runs_x[i].color = 0;
            }
        }
        uint8_t any = 0;
        for (uint32_t i = 0; i < n; i++) if (zatex_runs_x[i].color) any = 1;
        z.has_color = any;
#endif
        for (uint32_t i = 0; i < n; i++) {
            ZatexRunX *rn = &zatex_runs_x[i];
            if (rn->glyph_start + rn->glyph_count > ZATEX_GLYPHS_CAP) continue;
            for (uint32_t k = 0; k < rn->glyph_count; k++) {
                uint32_t idx = rn->glyph_start + k;
                int32_t a = zatex_advance(NULL, rn->font_id, zatex_glyphs[idx]);
                zatex_adv_cache[idx] = a > 32767 ? 32767 : (int16_t)a;
            }
        }
        return ZATEX_OK;
    }
    z.err_key = zatex_key_of(tex, tex_len, display);
    z.err_offset = out->err_offset;
    z.err_code = out->err_code;
    if (rc == 1) return ZATEX_UNSUPPORTED;
    if (rc == 7 || (rc == 6 && (out->nruns > ZATEX_RUNS_CAP || out->nrules > ZATEX_RULES_CAP ||
                                !(out->nruns | out->nrules)))) {
        if (z.last_diag_key != z.err_key) {
            z.last_diag_key = z.err_key;
            zatex_diag("read: math overflow\n");
        }
        return ZATEX_OVERFLOW;
    }
    return ZATEX_FALLBACK;
}

int platform_math_last_error(const char *tex, int tex_len, int display,
                             unsigned int *out_offset, int *out_code) {
    if (!tex || tex_len <= 0 || !z.err_key || zatex_key_of(tex, tex_len, display) != z.err_key)
        return 0;
    if (out_offset) *out_offset = z.err_offset;
    if (out_code) *out_code = z.err_code;
    return 1;
}

// Formula atlas (issue #355): TEST_HOOKS-only Retina pre-raster for
// math runs (the read-test 2x supersample exercise). X11 has no live
// Retina scale, so ship draws direct every frame — but the atlas
// counters and reuse contract still pin through the test binary, which
// shares this TU. Each unique formula — TeX bytes + font size +
// display mode — rasterizes ONCE into a cached 8-bit coverage slice and
// blits thereafter: steady-state draws are one masked blit with no
// shaping, no copy, no allocation. Rules stay direct fills (already
// device-snapped); intra-run advances stay exact (never rounded); only
// the blit origin snaps, exactly like the body blit.
// Key byte order mirrors zatex_atlas_key in macos_zatex.m (pinned in
// cross-platform tests there): tex bytes, then font-bits LE bytes, then
// the display byte. Entry identity (key + len + 8-byte head) and
// slot/eviction/counter semantics match macos_zatex.m exactly; only the
// raster backend differs (FreeType gray coverage instead of CoreText).
// Ship builds compile all of it out (BSS + code): the q == 1 fold in
// platform_draw_math below is the only ship survivor.
#define ZATEX_ATLAS_CAP 64
// Cacheable TeX length: the key hashes every byte per draw, so
// pathological inputs skip the cache and draw direct (macOS parity).
#define ZATEX_ATLAS_TEX_CAP 4096
#ifdef TEST_HOOKS
typedef struct {
    uint64_t key; // FNV-1a(tex bytes, font bits, display)
    int len; // > 0 once inserted (cold slots are BSS-zero)
    char head[8]; // first bytes (cheap collision guard)
    int w, h; // slice size in device px (dest size exactly, never scaled)
    int ox, oy; // formula origin inside the slice, device px
    unsigned char *px; // coverage slice (malloc'd, freed on evict/flush)
} ZatexAtlasEntry;
static ZatexAtlasEntry zatex_atlas[ZATEX_ATLAS_CAP]; // BSS: no binary cost
static uint64_t zatex_atlas_hits = 0, zatex_atlas_misses = 0;
static uint64_t zatex_atlas_key(const char *tex, int len, float font_px, int display) {
    uint64_t h = 0xcbf29ce484222325ULL;
    for (int i = 0; i < len; i++) {
        h ^= (unsigned char)tex[i];
        h *= 0x100000001b3ULL;
    }
    uint32_t fb = 0;
    memcpy(&fb, &font_px, 4);
    for (int i = 0; i < 4; i++) {
        h ^= (uint64_t)((fb >> (i * 8)) & 255);
        h *= 0x100000001b3ULL;
    }
    h ^= display ? (uint64_t)1 : (uint64_t)0;
    h *= 0x100000001b3ULL;
    return h;
}
#endif
#ifdef TEST_HOOKS
void platform_math_atlas_stats(uint64_t *hits, uint64_t *misses) {
    if (hits) *hits = zatex_atlas_hits;
    if (misses) *misses = zatex_atlas_misses;
}
void platform_math_engine_info(unsigned int *version, unsigned int *use_ex,
                               unsigned int *conform_ran, int *conform_n,
                               unsigned int *caps) {
    if (version) *version = 0;
    if (use_ex) *use_ex = z.negotiated_ex ? 1 : 0;
    if (conform_ran) *conform_ran = z.conform_ran;
    if (conform_n) *conform_n = z.conform_count;
    if (caps) *caps = z.engine_caps;
}
#endif

#ifdef TEST_HOOKS
// Generational flush hook, called from the shape-cache flush in linux.c
// (forward declared there): evictions must never leave stale math
// slices. Freed entries re-rasterize lazily on next draw.
void zatex_drop_math_rasters(void) {
    for (unsigned i = 0; i < ZATEX_ATLAS_CAP; i++) {
        if (zatex_atlas[i].px) { free(zatex_atlas[i].px); zatex_atlas[i].px = NULL; }
        zatex_atlas[i].w = 0;
        zatex_atlas[i].h = 0;
    }
}
#else
void zatex_drop_math_rasters(void) {}
#endif

// One cached-slice blit at the snapped formula origin. Dest size is the
// slice size exactly (never the laid-out advance — no sub-pixel
// stretch), mirroring the macOS blit. Coverage tints by the ambient
// paint through the same blend_px the direct path uses.
#ifdef TEST_HOOKS
static void zatex_blit_cached(ZatexAtlasEntry *e, float x, float y_top,
                              unsigned char r, unsigned char g, unsigned char b, unsigned char a) {
    // No live Retina scale on X11: the headless supersample factor
    // (g_test_scale, TEST_HOOKS only, defined in linux.c) is the only
    // >1x destination. Ship builds fold to q == 1.
    extern float g_test_scale;
    float q = g_test_scale > 0.0f ? g_test_scale : 1.0f;
    // Blend core lives in linux.c (same TU via #include): BGRX order,
    // like blend_px. Canvas words are extern there, not static, so the
    // backend reads them directly.
    extern unsigned char *g_canvas_px;
    extern int g_win_w, g_win_h;
    if (!e->px || !g_canvas_px) return;
    int dx = (int)(x * q + 0.5f);
    int dy = (int)(y_top * q + 0.5f);
    unsigned ia = a;
    for (int row = 0; row < e->h; row++) {
        int yy = dy + e->oy + row;
        if (yy < 0 || yy >= g_win_h) continue;
        unsigned char *srow = e->px + (size_t)row * e->w;
        for (int col = 0; col < e->w; col++) {
            int xx = dx + e->ox + col;
            if (xx < 0 || xx >= g_win_w) continue;
            unsigned cov = srow[col];
            unsigned eff = cov * ia / 255;
            if (!eff) continue;
            size_t o = ((size_t)yy * g_win_w + (size_t)xx) * 4;
            unsigned inv = 255 - eff;
            // BGRX order, like blend_px.
            g_canvas_px[o] = (unsigned char)((b * eff + g_canvas_px[o] * inv + 127) / 255);
            g_canvas_px[o + 1] = (unsigned char)((g * eff + g_canvas_px[o + 1] * inv + 127) / 255);
            g_canvas_px[o + 2] = (unsigned char)((r * eff + g_canvas_px[o + 2] * inv + 127) / 255);
        }
    }
}
#endif

#ifdef TEST_HOOKS
// Rasterize a laid-out formula into a cached 8-bit coverage slice at
// the destination device scale: one FreeType gray render per glyph at
// run_px * q, composited max-coverage into the slice. Returns 1 with a
// live slice, 0 to draw direct.
static int zatex_rasterize(ZatexAtlasEntry *e, const ZatexLayout *lo, double s, float font_px) {
    extern float g_test_scale;
    float q = g_test_scale > 0.0f ? g_test_scale : 1.0f;
    int pw = (int)((double)lo->width * s * q + 0.5);
    int ph = (int)(((double)lo->height_above + (double)lo->depth_below) * s * q + 0.5);
    // Larger than a working-set slice: draw direct every frame.
    if (pw <= 0 || ph <= 0 || pw > 1024 || ph > 1024 || !z.face) return 0;
    unsigned char *slice = (unsigned char *)calloc((size_t)pw * ph, 1);
    if (!slice) return 0;
    // Formula-local origin maps to slice (0,0); blit re-adds snapped (x, y_top).
    double s2 = s * q;
    for (uint32_t i = 0; i < lo->nrules; i++) {
        const ZatexRule *rl = &zatex_rules[i];
        int rx = (int)((double)rl->x * s2 + 0.5);
        int ry = (int)((double)rl->y * s2 + 0.5);
        int rw = (int)((double)rl->w * s2 + 0.5), rh = (int)((double)rl->h * s2 + 0.5);
        if (rh <= 0) rh = 1;
        for (int yy = ry; yy < ry + rh; yy++) {
            if (yy < 0 || yy >= ph) continue;
            for (int xx = rx; xx < rx + rw; xx++) {
                if (xx < 0 || xx >= pw) continue;
                slice[(size_t)yy * pw + xx] = 255;
            }
        }
    }
    for (uint32_t i = 0; i < lo->nruns; i++) {
        const ZatexRunX *rn = &zatex_runs_x[i];
        if (rn->glyph_count == 0 || rn->glyph_start + rn->glyph_count > ZATEX_GLYPHS_CAP) continue;
        // Same per-font-id face as the direct path (ids are face-local).
        FT_Face face = zatex_face_for(rn->font_id);
        double run_px = (double)font_px * (double)rn->size_units / 1000.0 * q;
        if (run_px <= 0) continue;
        if (FT_Set_Pixel_Sizes(face, 0, (FT_UInt)(run_px + 0.5)) != 0) continue;
        // Stretched runs (issue #354): ink AND pen scale about the run
        // origin by x_scale/1000 (same recipe as the direct path).
        uint16_t xs_u = rn->x_scale ? rn->x_scale : 1000;
        double xs = (double)xs_u / 1000.0;
        double bx = (double)rn->x * s2;
        double baseline = (double)rn->baseline_y * s2;
        double acc = 0.0;
        for (uint32_t k = 0; k < rn->glyph_count; k++) {
            uint16_t gl = zatex_glyphs[rn->glyph_start + k];
            if (!gl || FT_Load_Glyph(face, (FT_UInt)gl, FT_LOAD_RENDER) != 0) {
                acc += zatex_adv_cache[rn->glyph_start + k];
                continue;
            }
            FT_Bitmap *bm = &face->glyph->bitmap;
            double s_run = run_px / 1000.0;
            int dx = (int)(bx + acc * s_run * xs + 0.5) + face->glyph->bitmap_left;
            int dy = (int)(baseline - face->glyph->bitmap_top + 0.5);
            for (int row = 0; row < (int)bm->rows; row++) {
                int yy = dy + row;
                if (yy < 0 || yy >= ph) continue;
                for (int col = 0; col < (int)bm->width; col++) {
                    int xx = dx + col;
                    if (xx < 0 || xx >= pw) continue;
                    unsigned char cov = bm->buffer[row * bm->pitch + col];
                    unsigned char *dst = &slice[(size_t)yy * pw + xx];
                    if (cov > *dst) *dst = cov;
                }
            }
            acc += zatex_adv_cache[rn->glyph_start + k];
        }
    }
    if (e->px) free(e->px);
    e->px = slice;
    e->w = pw;
    e->h = ph;
    e->ox = 0;
    e->oy = 0;
    return 1;
}
#endif

int platform_math_size(const char *tex, int tex_len, int display, float font_px,
                       float *out_w, float *out_above, float *out_below) {
    float w = 0, above = 0, below = 0;
    int st = ZATEX_FALLBACK;
    if (font_px > 0) {
        ZatexLayout lo;
        st = zatex_layout_once(tex, tex_len, display, &lo);
        if (st == ZATEX_UNAVAILABLE && !z.missing_noticed) {
            z.missing_noticed = 1;
            zatex_diag("read: libzatex.so unavailable\n");
        }
        if (st == ZATEX_OK) {
            float s = font_px * 0.001f;
            w = (float)(int32_t)lo.width * s;
            above = (float)(int32_t)lo.height_above * s;
            below = (float)(int32_t)lo.depth_below * s;
        }
    }
    if (out_w) *out_w = w;
    if (out_above) *out_above = above;
    if (out_below) *out_below = below;
    return st;
}

// Draw a laid-out formula: rules as filled rects, runs as FreeType glyph
// blits at the run baseline. y_top is the formula ink top from the same
// dims platform_math_size reported.
void platform_draw_math(const char *tex, int tex_len, int display, float font_px,
                        float x, float y_top,
                        unsigned char r, unsigned char g, unsigned char b, unsigned char a) {
    if (!g_draw_px || font_px <= 0) return;
    ZatexLayout lo;
    if (zatex_layout_once(tex, tex_len, display, &lo) != ZATEX_OK) return;
    float s = font_px * 0.001f;
    // Redirect to the active draw buffer (live canvas or headless scratch),
    // matching platform_draw_rect / draw_text_common in linux.c.
    unsigned char *saved_px = g_canvas_px;
    int saved_w = g_win_w, saved_h = g_win_h;
    g_canvas_px = g_draw_px; g_win_w = g_draw_w; g_win_h = g_draw_h;
#ifdef TEST_HOOKS
    // Formula atlas (issue #355): on supersampled destinations a cached
    // raster blits 1:1 at the snapped formula origin; everywhere else
    // (1x, or uncacheable input) the legacy direct path below draws.
    // Painted formulas (issue #365) skip the cache and draw direct: one
    // white raster cannot tint two paints.
    extern float g_test_scale;
    if (g_test_scale > 1.5f && tex_len <= ZATEX_ATLAS_TEX_CAP && !z.has_color) {
        uint64_t key = zatex_atlas_key(tex, tex_len, font_px, display);
        ZatexAtlasEntry *e = &zatex_atlas[key % ZATEX_ATLAS_CAP];
        int hl = tex_len < 8 ? tex_len : 8;
        if (e->px && e->key == key && e->len == tex_len &&
            memcmp(e->head, tex, (size_t)hl) == 0) {
            zatex_blit_cached(e, x, y_top, r, g, b, a);
            zatex_atlas_hits++;
            goto done;
        }
        // Miss: evict the collision (if any) and take the slot. A failed
        // rasterize leaves the slot cold (NULL slice) and draws direct.
        if (e->px) { free(e->px); e->px = NULL; }
        e->key = key;
        e->len = tex_len;
        memcpy(e->head, tex, (size_t)hl);
        if (zatex_rasterize(e, &lo, (double)s, font_px)) {
            zatex_blit_cached(e, x, y_top, r, g, b, a);
            zatex_atlas_misses++;
            goto done;
        }
    }
#endif
    for (uint32_t i = 0; i < lo.nrules; i++) {
        ZatexRule *rl = &zatex_rules[i];
        float ry = y_top + (float)rl->y * s;
        int y0 = (int)(ry + 0.5f), y1 = (int)(ry + (float)(int32_t)rl->h * s + 0.5f);
        if (y1 <= y0) y1 = y0 + 1;
        fill_rect_px(x + (float)rl->x * s, (float)y0, (float)(int32_t)rl->w * s, (float)(y1 - y0), r, g, b, a);
    }
    for (uint32_t i = 0; i < lo.nruns; i++) {
        ZatexRunX *rn = &zatex_runs_x[i];
        if (rn->glyph_count == 0 || rn->glyph_start + rn->glyph_count > ZATEX_GLYPHS_CAP) continue;
        FT_Face face = zatex_face_for(rn->font_id);
        float run_px = s * (float)rn->size_units;
        if (run_px <= 0.0f) continue;
        if (FT_Set_Pixel_Sizes(face, 0, (FT_UInt)(run_px + 0.5f)) != 0) continue;
        float xs = (float)(rn->x_scale ? rn->x_scale : 1000) * 0.001f;
        float step = run_px * 0.001f * xs;
        float bx = x + (float)rn->x * s;
        float baseline = y_top + (float)rn->baseline_y * s;
        unsigned char pr = r, pg = g, pb = b, pa = a;
        if (rn->color) {
            uint32_t c = rn->color;
            pr = (unsigned char)(c >> 24); pg = (unsigned char)((c >> 16) & 255);
            pb = (unsigned char)((c >> 8) & 255); pa = (unsigned char)(c & 255);
        }
        int acc = 0;
        for (uint32_t k = 0; k < rn->glyph_count; k++) {
            uint32_t idx = rn->glyph_start + k;
            int adv = zatex_adv_cache[idx];
            uint16_t gl = zatex_glyphs[idx];
            if (gl && FT_Load_Glyph(face, (FT_UInt)gl, FT_LOAD_RENDER) == 0) {
                FT_Bitmap *bm = &face->glyph->bitmap;
                int dx = (int)(bx + (float)acc * step + 0.5f) + face->glyph->bitmap_left;
                int dy = (int)(baseline - (float)face->glyph->bitmap_top + 0.5f);
                int c0 = dx < g_clip_x0 ? (int)(g_clip_x0 - dx) : 0;
                int r0 = dy < g_clip_y0 ? (int)(g_clip_y0 - dy) : 0;
                int c1 = (int)bm->width, r1 = (int)bm->rows;
                if (dx + c1 > g_clip_x1) c1 = (int)(g_clip_x1 - dx);
                if (dy + r1 > g_clip_y1) r1 = (int)(g_clip_y1 - dy);
                for (int row = r0; row < r1; row++) {
                    for (int col = c0; col < c1; col++) {
                        unsigned char cov = bm->buffer[row * bm->pitch + col];
                        if (cov) blend_px(dx + col, dy + row, pr, pg, pb, (unsigned char)((unsigned)cov * pa / 255));
                    }
                }
            }
            acc += adv;
        }
    }
#ifdef TEST_HOOKS
done:
#endif
    g_canvas_px = saved_px; g_win_w = saved_w; g_win_h = saved_h;
}

#if defined(__clang__)
#pragma clang attribute pop
#endif
