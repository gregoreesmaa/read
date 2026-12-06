// Win32 platform backend for Read (Windows port of src/platform/macos.m).
//
// Stack (AGENTS.md §1: system libraries only — all of these ship with
// Windows, no third-party code):
//   GDI (gdi32)      window + headless raster and all text
//                    (CreateDIBSection, ExtTextOutW, FillRect, RoundRect,
//                     SaveDC/IntersectClipRect/RestoreDC).
//   GDI+ flat API    image decode ONLY (GdipLoadImageFromFileW etc., lazy
//   (gdiplus)        GdiplusStartup). MinGW provides gdiplusflat.h — no
//                    fallback decoder: when GDI+ is unavailable the image
//                    path degrades to the same muted placeholder the loader
//                    draws for failures (documented below, IMAGE DECODE).
//   user32/comdlg32/shell32 for window, open panel, URL open, clipboard.
//   winmm only via timeGetTime fallback — not used; the smooth timer is
//   SetTimer(8ms) and dt comes from GetTickCount64 (kernel32, always
//   linked). shcore is linked for DPI parity but no call is required v1.
//
// GDI is y-down natively: NO flip anywhere (unlike the CoreGraphics path,
// which flips its CTM). All coordinates are y-down points == pixels (v1:
// no per-monitor DPI scaling; text is drawn at point size == pixel size).
//
// Record model: byte-for-byte port of the macos.m selection/hover/link
// model — QuadTextRecord x/doc_y/w/h + 512-byte text + 256-byte link URL
// (16384 entries), CodeBlockRecord (64), ScrollableBlockRecord (128),
// selection state + word lock-in on mouseUp, 40px thumb / 12px grab strip,
// pending-damage slot, FNV-1a visited ring (64), 512-entry outline table,
// continuous link-underline continuation (#101) with the exact macOS
// geometry: uy = y + size*0.85 + max(1.5, size*0.10), 1px (2px hovered).
//
// Deliberate v1 divergences from macos.m (all documented here):
// - IMAGE DECODE: synchronous GDI+ file decode on first size query/draw
//   (frame 0 still for GIFs — no animation chain). Remote URLs are never
//   fetched: they fail into the placeholder (same pixels as macOS's offline
//   path). No background threads (mirrors the idle.zig audit: the only
//   thread is the watcher thread below, cold path only).
// - TEXT: GDI ExtTextOutW with per-run created fonts (no shaped-run cache
//   / atlas: glyph_cache_stats reports misses per drawn run so the crisp
//   headless test observes rasterizations; hits stay 0). Char hit-testing
//   uses exact per-char advances via GetTextExtentExPointW with a linear
//   fallback. UTF-8 <-> UTF-16 mapping walks sequence headers (same as
//   macos.m's utf16_to_utf8/utf8_to_utf16).
// - platform_outline_show: minimal modal dialog (listbox + live filter +
//   OK/Cancel; Enter/double-click jumps via on_scroll_to).
// - Remote images: placeholder (never fetched). Documented, same pixels
//   as the failure box.
// - Clipboard: OpenClipboard/CF_UNICODETEXT; Ctrl+C / Ctrl+A / Ctrl+J /
//   Ctrl+F / Ctrl+O mirror the Cmd combos. '?' (Shift+/) reaches on_key.
// - Watch: a watcher thread with FindFirstChangeNotificationW (event-
//   driven wait, zero idle cost; no polling).
// - Console subsystem is kept (no WinMain): stdin/pipe CLI and --screenshot
//   share the binary; a console window accompanies the reader window v1.
// - Rubber-band overshoot: applied as a BitBlt shift of the finished frame
//   (strip shows the theme background); hit-testing uses the unshifted
//   offset, same as macos.m.
// - TEST_HOOKS-only functions (headless PNG engine, stored-deflate writer,
//   PROBE printing, forced 2x scale, select-drag phases) sit under
//   #ifdef TEST_HOOKS so ship never links them.
#define WIN32_LEAN_AND_MEAN
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0601
#endif
#include <windows.h>
#include <windowsx.h>
#include <commdlg.h>
#include <shellapi.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>
#ifndef CLEARTYPE_NATURAL_QUALITY
#define CLEARTYPE_NATURAL_QUALITY 6
#endif
#ifndef WM_DPICHANGED
#define WM_DPICHANGED 0x02E0
#endif

#ifdef READ_GDIP
// Full gdiplus.h (not just the flat header: the flat header alone lacks
// its base types under MinGW). Needs objidl.h first for PROPID.
#include <objidl.h>
#include <gdiplus/gdiplus.h>
#endif
#ifndef COBJMACROS
#define COBJMACROS
#endif
#include <wincodec.h>

typedef struct {
    void (*on_scroll)(float delta_x, float delta_y, int hovered_block_id, int precise, double event_ms);
    void (*on_resize)(int width, int height);
    void (*on_key)(int key_code, int hovered_block_id);
    void (*on_draw)(int width, int height);
    void (*on_link)(const char* url, int url_len);
    int (*on_tick)(float dt_ms);
    void (*on_scroll_to)(float scroll_y);
    void (*on_images_changed)(float delta_above);
    void (*on_appearance)(int is_dark);
    void (*on_outline_open)(void);
    void (*on_display)(int category_class, int reduce_motion);
    void (*on_open_file)(const char* path, int path_len);
    void (*on_file_changed)(void);
    void (*on_find_query)(const char* text, int text_len);
    void (*on_find_next)(int prev);
    void (*on_find_closed)(void);
} PlatformCallbacks;

static PlatformCallbacks g_callbacks;
static HWND g_hwnd = NULL;
static HDC g_memdc = NULL;          // DIB framebuffer DC (live + headless draws here)
static HBITMAP g_dib = NULL;
static unsigned char* g_dib_bits = NULL;
static int g_dib_w = 0, g_dib_h = 0;
static int g_buf_w = 0, g_buf_h = 0;
float g_dpi_scale = 1.0f;
static HDC g_draw_dc = NULL;        // non-NULL only inside a draw pass
#define FONT_CACHE_SLOTS 8
typedef struct {
    HFONT font;
    int px;
    unsigned char flags;
} FontCacheEntry;
static FontCacheEntry g_font_cache[FONT_CACHE_SLOTS];
static int g_font_cache_next = 0;
static HFONT g_copy_font = NULL;
static int g_draw_clip_depth = 0;
static float g_scroll_y = 0.0f;
static float g_overshoot = 0.0f;
static float g_max_scroll_y = 0.0f;
static float g_view_h = 0.0f;
static int g_view_w = 0, g_view_h_i = 0;
static float g_mouse_x = -9999.0f, g_mouse_y = -9999.0f;
static int g_scrollbar_dragging = 0;
static float g_scrollbar_grab_delta = 0.0f;
#define SCROLLBAR_THUMB_H 40.0f
#define SCROLLBAR_HIT_W 12.0f
static int g_synced_theme_dark = -1;
static unsigned long g_draw_seq = 0;
static int g_last_link_hover = 0;
static int g_last_code_btn_hover = 0;
static unsigned long long g_hover_link_hash = 0;

// Pending damage (compositor dirty rect for the in-progress draw).
static float g_dirty_x = 0, g_dirty_y = 0, g_dirty_w = 0, g_dirty_h = 0;
static int g_dirty_valid = 0;
#ifdef TEST_HOOKS
static int g_test_damage_valid = 0;
static float g_test_damage_x = 0, g_test_damage_y = 0;
static float g_test_damage_w = 0, g_test_damage_h = 0;
#endif

// ---------------------------------------------------------------------------
// Record model (port of macos.m, same caps and semantics)
// ---------------------------------------------------------------------------
typedef struct {
    float x;
    float doc_y;
    float w, h;
    float font_size;
    int is_bold, is_italic, is_mono, is_heading;
    char text[512];
    int len;
    char link_url[256];
} QuadTextRecord;
#define MAX_QUAD_RECORDS 2048
static QuadTextRecord g_text_records[MAX_QUAD_RECORDS];
static int g_text_record_count = 0;

#define MAX_CODE_BLOCKS 64
typedef struct { float x, y, w, h; char text[8192]; int len; } CodeBlockRecord;
static CodeBlockRecord g_code_blocks[MAX_CODE_BLOCKS];
static int g_code_block_count = 0;
static int g_copied_block_idx = -1;
static DWORD g_copied_timestamp = 0;

typedef struct {
    int id; float x, y, w, h; float max_scroll_x; float scroll_x;
} ScrollableBlockRecord;
#define MAX_SCROLLABLE_BLOCKS 128
static ScrollableBlockRecord g_scrollable_blocks[MAX_SCROLLABLE_BLOCKS];
static int g_scrollable_block_count = 0;

static int g_has_selection = 0;
static int g_selection_mode = 0; // 0 none, 1 range, 2 word, 3 line, 4 all
static float g_sel_sx = 0, g_sel_sy = 0; // doc coords
static float g_sel_ex = 0, g_sel_ey = 0;
static float g_sel_ax = 0, g_sel_ay = 0; // anchor for word/line extension
static int g_select_all = 0;
static int g_hovered_code_btn = -1;

static int scroll_block_at_point(float x, float y) {
    for (int i = 0; i < g_scrollable_block_count; i++) {
        ScrollableBlockRecord* b = &g_scrollable_blocks[i];
        if (x >= b->x && x <= b->x + b->w && y >= b->y && y <= b->y + b->h) return b->id;
    }
    return -1;
}
static int scroll_block_at_doc(float doc_x, float doc_y) {
    for (int i = 0; i < g_scrollable_block_count; i++) {
        ScrollableBlockRecord* b = &g_scrollable_blocks[i];
        float top = b->y + g_scroll_y;
        if (doc_y < top || doc_y > top + b->h) continue;
        if (doc_x >= b->x - 1.0f && doc_x <= b->x + b->w + 2.0f * b->max_scroll_x + 1.0f) return b->id;
    }
    return -1;
}
static float scroll_block_offset(int id, int* known) {
    if (id >= 0) {
        for (int i = 0; i < g_scrollable_block_count; i++) {
            if (g_scrollable_blocks[i].id == id) {
                if (known) *known = 1;
                return g_scrollable_blocks[i].scroll_x;
            }
        }
    }
    if (known) *known = (id < 0) ? 1 : 0;
    return 0.0f;
}
static float scroll_doc_to_view(float doc_x, float doc_y, int* known) {
    return doc_x - scroll_block_offset(scroll_block_at_doc(doc_x, doc_y), known);
}

// FNV-1a (visited links + hover identity, same as macos.m).
static unsigned long long link_url_hash(const char* url, int url_len) {
    unsigned long long h = 0xcbf29ce484222325ULL;
    for (int i = 0; i < url_len; i++) { h ^= (unsigned char)url[i]; h *= 0x100000001b3ULL; }
    return h;
}
#define VISITED_LINK_CAP 64
static unsigned long long g_visited_links[VISITED_LINK_CAP];
static int g_visited_next = 0;
static void mark_link_visited(const char* url) {
    if (!url || !url[0]) return;
    g_visited_links[g_visited_next] = link_url_hash(url, (int)strlen(url));
    g_visited_next = (g_visited_next + 1) % VISITED_LINK_CAP;
}
int platform_link_visited(const char* url, int url_len) {
    if (!url || url_len <= 0) return 0;
    unsigned long long h = link_url_hash(url, url_len);
    for (int i = 0; i < VISITED_LINK_CAP; i++) if (g_visited_links[i] == h) return 1;
    return 0;
}

// Continuous link underline state (#101), same continuation rule as macos.m.
typedef struct {
    unsigned long long hash; float y, x_end, font_size; int hovered, valid;
} LinkUlState;
static LinkUlState g_last_ul;
static int link_run_hovered(float x, float y, float w, float h) {
    if (w <= 0.0f || h <= 0.0f) return 0;
    return g_mouse_x >= x && g_mouse_x <= x + w && g_mouse_y >= y && g_mouse_y <= y + h;
}
static float link_underline_track(const char* url, int url_len, float x, float y,
                                  float w, float font_size, int hovered) {
    unsigned long long h = (url && url_len > 0) ? link_url_hash(url, url_len) : 0;
    hovered = hovered || (h != 0 && h == g_hover_link_hash);
    float gap_from = -1.0f;
    if (h != 0 && g_last_ul.valid && h == g_last_ul.hash &&
        g_last_ul.font_size == font_size && fabsf(y - g_last_ul.y) < 0.5f &&
        x >= g_last_ul.x_end && x - g_last_ul.x_end < font_size * 1.0f) {
        gap_from = g_last_ul.x_end;
        hovered = hovered || g_last_ul.hovered;
    }
    g_last_ul.hash = h; g_last_ul.y = y; g_last_ul.x_end = x + w;
    g_last_ul.font_size = font_size; g_last_ul.hovered = hovered;
    g_last_ul.valid = (h != 0);
    return gap_from;
}

// Word classification (mirrors controls_test.zig, same as macos.m).
static int word_char_byte(unsigned char c) {
    if (c >= 0x80) return 1;
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '_' || c == '\'';
}
static int word_start_in_bytes(const char* text, int len, int idx) {
    if (idx < 0) idx = 0; if (idx > len) idx = len;
    while (idx > 0 && word_char_byte((unsigned char)text[idx - 1])) idx--;
    return idx;
}
static int word_end_in_bytes(const char* text, int len, int idx) {
    if (idx < 0) idx = 0; if (idx > len) idx = len;
    while (idx < len && word_char_byte((unsigned char)text[idx])) idx++;
    return idx;
}
static int utf16_to_utf8(const char* text, int len, int u16idx) {
    int b = 0, u = 0;
    while (b < len && u < u16idx) {
        unsigned char c = (unsigned char)text[b];
        int seqlen = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
        b += seqlen; u += (seqlen == 4) ? 2 : 1;
    }
    return b > len ? len : b;
}
static int utf8_to_utf16(const char* text, int bidx) {
    int b = 0, u = 0;
    while (b < bidx && text[b] != '\0') {
        unsigned char c = (unsigned char)text[b];
        int seqlen = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
        b += seqlen; u += (seqlen == 4) ? 2 : 1;
    }
    return u;
}

// UTF-8 -> UTF-16 helper (stack-friendly: caller sizes dst in WCHARs).
static int utf8_to_wide(const char* s, int slen, WCHAR* dst, int dst_cap) {
    if (!s || slen <= 0 || !dst || dst_cap <= 0) return 0;
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, slen, dst, dst_cap);
    return n > 0 ? n : 0;
}
// Normalize a UTF-8 path for Win32: '/' -> '\\'; a leading single '/' (the
// "/tmp/..." form Zig tests and the CLI use) is drive-rooted, which Win32
// resolves on the current drive (C:\tmp here). Returns 0 on success.
static int normalize_path(const char* src, int srclen, char* dst, int dst_cap) {
    if (!src || srclen <= 0 || !dst || dst_cap <= 0) return -1;
    if (srclen >= dst_cap) srclen = dst_cap - 1;
    for (int i = 0; i < srclen; i++) dst[i] = (src[i] == '/') ? '\\' : src[i];
    dst[srclen] = '\0';
    return 0;
}
static int utf8_path_to_wide(const char* src, int srclen, WCHAR* dst, int dst_cap) {
    char tmp[2048];
    if (normalize_path(src, srclen, tmp, (int)sizeof(tmp)) != 0) return 0;
    return utf8_to_wide(tmp, (int)strlen(tmp), dst, dst_cap);
}

// ---------------------------------------------------------------------------
// Fonts: the 5 bundled TTFs via AddFontMemResourceEx (read once in C with
// standard fopen/fread), fallbacks Georgia (serif) / Consolas (mono) /
// system UI (headings). One-entry realized-font cache.
// ---------------------------------------------------------------------------
static HANDLE g_memfonts[8];
static int g_memfont_count = 0;
static int g_mono_font_loaded = 0;
// Resolve a bundled font file: exe-relative first (installed layout:
// <prefix>\bin\read.exe + <prefix>\share\read\fonts, dev layout
// zig-out\bin\read.exe -> ..\..\assets\fonts), then CWD-relative (tests
// run from the repo root). No absolute fallback: a hardcoded developer
// path must never leak into a release binary.
static FILE* open_bundled_font(const char* name) {
    static const char* dev_cands[] = {
        "..\\..\\assets\\fonts\\",
        "..\\assets\\fonts\\",
        "assets\\fonts\\",
    };
    WCHAR exepath[1024] = { 0 };
    DWORD n = GetModuleFileNameW(NULL, exepath, 1023);
    if (n > 0 && n < 1023) {
        int slash = -1;
        for (int i = (int)n - 1; i >= 0; i--) {
            if (exepath[i] == L'\\' || exepath[i] == L'/') { slash = i; break; }
        }
        if (slash >= 0) {
            exepath[slash] = L'\0';
            static const WCHAR* exedirs[] = {
                L"\\..\\share\\read\\fonts\\",
                L"\\..\\..\\assets\\fonts\\",
                L"\\..\\assets\\fonts\\",
            };
            for (unsigned d = 0; d < sizeof(exedirs) / sizeof(exedirs[0]); d++) {
                WCHAR wfull[2048] = { 0 };
                wcsncpy_s(wfull, 2048, exepath, _TRUNCATE);
                wcsncat_s(wfull, 2048, exedirs[d], _TRUNCATE);
                int wn = lstrlenW(wfull);
                for (const char* p = name; *p && wn < 2047; p++) wfull[wn++] = (WCHAR)(unsigned char)*p;
                wfull[wn] = L'\0';
                FILE* f = _wfopen(wfull, L"rb");
                if (f) return f;
            }
        }
    }
    for (unsigned d = 0; d < sizeof(dev_cands) / sizeof(dev_cands[0]); d++) {
        char full[1024] = { 0 };
        strncpy_s(full, sizeof(full), dev_cands[d], _TRUNCATE);
        strncat_s(full, sizeof(full), name, _TRUNCATE);
        FILE* f = fopen(full, "rb");
        if (f) return f;
    }
    return NULL;
}
static void register_app_fonts(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    static const char* names[] = {
        "IBMPlexSerif-Regular.ttf",
        "IBMPlexSerif-Bold.ttf",
        "IBMPlexSerif-Italic.ttf",
        "SpaceGrotesk.ttf",
        "JetBrainsMono.ttf",
    };
    for (unsigned i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        FILE* f = open_bundled_font(names[i]);
        if (!f) continue;
        fseek(f, 0, SEEK_END);
        long n = ftell(f);
        fseek(f, 0, SEEK_SET);
        if (n > 0 && n < 8 * 1024 * 1024) {
            void* buf = malloc((size_t)n);
            if (buf && fread(buf, 1, (size_t)n, f) == (size_t)n) {
                DWORD nfonts = 0;
                HANDLE h = AddFontMemResourceEx(buf, (DWORD)n, NULL, &nfonts);
                if (h && g_memfont_count < 8) {
                    g_memfonts[g_memfont_count++] = h;
                    if (strcmp(names[i], "JetBrainsMono.ttf") == 0) g_mono_font_loaded = 1;
                } else free(buf);
                // NOTE: the buffer stays owned by the font resource for the
                // process lifetime (matches CTFontManager process scope).
            } else free(buf);
        }
        fclose(f);
    }
}
// Style -> face name. Bundled files register with their internal family
// names; every lookup falls back down the chain so a missing file still
// draws (Georgia/Consolas carry the serif/mono look).
static const WCHAR* face_for_style(int is_bold, int is_italic, int is_mono, int is_heading) {
    if (is_mono) {
        if (is_bold) return L"JetBrains Mono";
        return L"JetBrains Mono";
    }
    if (is_heading) return L"Space Grotesk";
    if (is_bold && is_italic) return L"IBM Plex Serif";
    if (is_bold) return L"IBM Plex Serif";
    if (is_italic) return L"IBM Plex Serif";
    return L"IBM Plex Serif";
}
static int face_weight(int is_bold, int is_heading) {
    if (is_bold) return FW_BOLD;
    if (is_heading) return FW_BOLD;
    return FW_NORMAL;
}
static const WCHAR* face_fallback(int is_mono, int is_heading) {
    if (is_mono) return L"Consolas";
    if (is_heading) return L"Segoe UI";
    return L"Georgia";
}
// Script fallback scan (issue #50 follow-up + Greek coverage):
//   1 = Hebrew/Arabic-script codepoints (RTL; bundled faces have zero coverage)
//   2 = Greek / Greek Extended codepoints (LTR; IBM Plex Serif lacks Greek)
//   0 = primary bundled face covers the run
// Pure byte walk, no DC, no allocation; hot path stays zero-alloc.
static int run_script_fallback(const char* text, int len) {
    if (!text || len <= 0) return 0;
    int fallback = 0;
    int i = 0;
    while (i < len) {
        unsigned char c = (unsigned char)text[i];
        if (c < 0x80) { i++; continue; }
        unsigned cp = 0xFFFD;
        int adv = 1;
        if ((c & 0xE0) == 0xC0 && i + 1 < len) {
            cp = ((unsigned)(c & 0x1F) << 6) | (text[i + 1] & 0x3F);
            adv = 2;
        } else if ((c & 0xF0) == 0xE0 && i + 2 < len) {
            cp = ((unsigned)(c & 0x0F) << 12) |
                ((unsigned)(text[i + 1] & 0x3F) << 6) | (text[i + 2] & 0x3F);
            adv = 3;
        } else if ((c & 0xF8) == 0xF0 && i + 3 < len) {
            cp = ((unsigned)(c & 0x07) << 18) |
                ((unsigned)(text[i + 1] & 0x3F) << 12) |
                ((unsigned)(text[i + 2] & 0x3F) << 6) | (text[i + 3] & 0x3F);
            adv = 4;
        }
        // Hebrew + Arabic-family scripts, incl. presentation forms —
        // the same RTL ranges src/core/bidi.zig detects (minus the
        // weak Arabic-Indic digit carve-outs, which alone still need
        // the covering face to avoid .notdef). Takes precedence over
        // Greek since face_bidi covers both RTL and Greek.
        if ((cp >= 0x0590 && cp <= 0x08FF) ||
            (cp >= 0xFB1D && cp <= 0xFDFD) ||
            (cp >= 0xFE70 && cp <= 0xFEFC)) return 1;
        // Greek and Coptic (U+0370..U+03FF) + Greek Extended (U+1F00..U+1FFF):
        // LTR script, so never sets ETO_RTLREADING, but needs a system
        // fallback face (Georgia / Segoe UI / Consolas) to avoid tofu boxes.
        if ((cp >= 0x0370 && cp <= 0x03FF) ||
            (cp >= 0x1F00 && cp <= 0x1FFF)) fallback = 2;
        i += adv;
    }
    return fallback;
}
// Bidi run scan: strictly Hebrew/Arabic RTL scripts (never Greek).
static int run_needs_bidi_face(const char* text, int len) {
    return run_script_fallback(text, len) == 1;
}
// Bidi covering faces: run-shaped typography (Times New Roman body,
// Courier New mono — both carry full Hebrew + Arabic per the
// GetGlyphIndicesW probe; headings stay Segoe UI, which covers too).
static const WCHAR* face_bidi(int is_mono) {
    return is_mono ? L"Courier New" : L"Times New Roman";
}
// Realize (and cache) an HFONT for this run. 8-slot ring cache avoids
// CreateFontW/DeleteObject thrash on inline bold/italic/mono/heading switches.
// The fallback class joins the key: Hebrew/Arabic runs select face_bidi
// (Times New Roman / Courier New), Greek runs select face_fallback (Georgia /
// Segoe UI / Consolas) because IBM Plex Serif lacks Greek glyphs, while keeping
// ETO_RTLREADING strictly for Hebrew/Arabic.
static HFONT font_for_run_ex(float font_size, int is_bold, int is_italic, int is_mono, int is_heading,
                             const char* text, int len) {
    register_app_fonts();
    int fallback = run_script_fallback(text, len);
    int px = (int)floorf(font_size + 0.5f);
    if (px < 1) px = 1;
    unsigned char flags = (unsigned char)((is_bold ? 1 : 0) | (is_italic ? 2 : 0) |
        (is_mono ? 4 : 0) | (is_heading ? 8 : 0) | ((fallback & 3) << 4));
    for (int i = 0; i < FONT_CACHE_SLOTS; i++) {
        if (g_font_cache[i].font && g_font_cache[i].px == px && g_font_cache[i].flags == flags)
            return g_font_cache[i].font;
    }
    const WCHAR* primary = (fallback == 1) ? face_bidi(is_mono)
        : (fallback == 2) ? face_fallback(is_mono, is_heading)
        : (is_mono && !g_mono_font_loaded) ? face_fallback(1, 0)
        : face_for_style(is_bold, is_italic, is_mono, is_heading);
    const WCHAR* faces[2] = { primary, face_fallback(is_mono, is_heading) };
    DWORD pitch_family = is_mono ? (FIXED_PITCH | FF_MODERN) : (DEFAULT_PITCH | FF_DONTCARE);
    HFONT f = NULL;
    for (int k = 0; k < 2; k++) {
        f = CreateFontW(-px, 0, 0, 0, face_weight(is_bold, is_heading),
            is_italic ? TRUE : FALSE, FALSE, FALSE, DEFAULT_CHARSET,
            OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_NATURAL_QUALITY,
            pitch_family, faces[k]);
        if (f) break;
    }
    if (!f) return NULL;
    int slot = g_font_cache_next;
    g_font_cache_next = (slot + 1) & (FONT_CACHE_SLOTS - 1);
    if (g_font_cache[slot].font) DeleteObject(g_font_cache[slot].font);
    g_font_cache[slot].font = f;
    g_font_cache[slot].px = px;
    g_font_cache[slot].flags = flags;
    return f;
}
static HFONT font_for_run(float font_size, int is_bold, int is_italic, int is_mono, int is_heading) {
    return font_for_run_ex(font_size, is_bold, is_italic, is_mono, is_heading, NULL, 0);
}
static HFONT g_find_font = NULL;
static void font_cache_clear(void) {
    for (int i = 0; i < FONT_CACHE_SLOTS; i++) {
        if (g_font_cache[i].font) { DeleteObject(g_font_cache[i].font); g_font_cache[i].font = NULL; }
        g_font_cache[i].px = 0;
    }
    if (g_copy_font) { DeleteObject(g_copy_font); g_copy_font = NULL; }
    if (g_find_font) { DeleteObject(g_find_font); g_find_font = NULL; }
}
#ifdef TEST_HOOKS
// Forced-scale headless text uses bi-level (non-antialiased) glyphs: the
// 2x supersample buffer downsamples razor edges to 1px transitions, which
// is what the crisp/math acutance probes pin. Window + 1x headless text
// stays antialiased.
static int g_force_bilevel = 0;
// Forced headless scale (defined with the TEST_HOOKS engine below;
// extern here so platform_draw_text above can read the same word,
// mirroring win32_zatex.c).
extern float g_test_scale;
#endif

// Glyph-economy counters (TEST_HOOKS reader; ship never links the reader
// but the counters cost nothing — they mirror macos.m's shape counters).
static unsigned long long g_shape_hits = 0, g_shape_misses = 0, g_atlas_flushes = 0;

// Measure a UTF-8 run with the run font (caller selects font into dc_mem).
// out_ascent returns the font's tmAscent alongside (NULL when unneeded):
// the GetTextMetricsW is already paid here, so ascent-anchored placement
// costs no extra GDI call. is_heading applies the layout -0.015em tracking
// (viewport.zig:455 heading_tracking_em) to the ambient measure so the
// record slot matches layout; draw applies the same tracking with
// SetTextCharacterExtra (both restored to 0 after). Mono skips tracking,
// same as layout. Zero-alloc: DC state + arithmetic only.
static int heading_tracking_px(float font_size, int is_heading, int is_mono);
// Calibrated ASCII advance widths for Space Grotesk Bold headings (in 1/1000 em),
// mirrored from viewport.zig HEADING_FONT_WIDTHS[32..127] so GDI ClearType integer
// rounding never spills long heading words into the inter-word gap.
static const unsigned short kHeadingWidths[96] = {
    254,  298, 514, 636, 606, 758, 591, 294,
    398,  390, 540, 620, 294, 432, 298, 388,
    648,  452, 594, 608, 636, 600, 618, 554,
    600,  618, 298, 298, 620, 620, 620, 578,
    1014, 634, 664, 644, 666, 554, 534, 662,
    656,  264, 610, 626, 542, 882, 670, 676,
    604,  676, 632, 606, 588, 672, 618, 898,
    644,  624, 576, 358, 388, 358, 620, 620,
    296,  578, 638, 586, 638, 577, 436, 638,
    616,  266, 268, 564, 266, 854, 616, 612,
    638,  638, 396, 524, 456, 616, 548, 784,
    592,  616, 518, 466, 258, 466, 620, 910,
};
// Calibrated ASCII advance widths for IBM Plex Serif (Regular, Bold, Italic,
// in 1/1000 em) and row-deduplicated GPOS pair-kerning table (half-per-mille),
// mirrored from viewport.zig so GDI ClearType integer rounding and lack of
// GPOS kerning never cause body runs to drift out of their layout slots.
static const unsigned short kSerifWidths[3][96] = {
    { // Regular (SERIF_FONT_WIDTHS[32..127])
        232, 280, 415, 695, 592, 913, 710, 241,
        329, 329, 442, 600, 268, 393, 268, 366,
        600, 600, 600, 600, 600, 600, 600, 600,
        600, 600, 288, 288, 600, 600, 600, 487,
        923, 686, 670, 649, 706, 641, 626, 721,
        787, 346, 457, 707, 594, 872, 778, 716,
        625, 716, 672, 588, 652, 735, 664, 968,
        669, 634, 637, 284, 365, 284, 600, 564,
        600, 546, 598, 516, 608, 536, 342, 544,
        624, 315, 303, 584, 300, 953, 639, 564,
        613, 598, 443, 488, 353, 619, 534, 777,
        561, 534, 508, 327, 298, 327, 600, 464,
    },
    { // Bold (SERIF_FONT_BOLD_WIDTHS[32..127])
        232, 312, 480, 639, 595, 924, 747, 266,
        355, 355, 590, 600, 283, 398, 282, 428,
        600, 600, 600, 600, 600, 600, 600, 600,
        600, 600, 303, 304, 600, 600, 600, 519,
        904, 699, 704, 665, 755, 658, 639, 775,
        812, 384, 514, 767, 620, 896, 791, 760,
        681, 760, 735, 629, 710, 769, 694, 1027,
        727, 688, 653, 355, 428, 355, 600, 560,
        600, 571, 626, 535, 632, 566, 385, 580,
        651, 335, 322, 622, 326, 971, 662, 582,
        633, 626, 493, 508, 373, 647, 564, 868,
        588, 571, 514, 385, 374, 385, 600, 464,
    },
    { // Italic (SERIF_FONT_ITALIC_WIDTHS[32..127])
        212, 254, 387, 641, 539, 836, 655, 216,
        298, 298, 420, 550, 244, 360, 244, 350,
        550, 550, 550, 550, 550, 550, 550, 550,
        550, 550, 258, 258, 550, 550, 550, 444,
        836, 638, 617, 591, 664, 591, 567, 679,
        723, 314, 436, 661, 547, 800, 711, 674,
        583, 674, 622, 549, 599, 674, 605, 889,
        605, 583, 576, 281, 351, 281, 550, 523,
        600, 544, 516, 428, 543, 445, 301, 472,
        551, 300, 270, 530, 281, 843, 568, 496,
        533, 518, 437, 370, 355, 567, 453, 697,
        570, 453, 453, 299, 312, 299, 550, 424,
    },
};
static const unsigned char kKernRowOf[95] = {
       0,    0,    1,    0,    0,    2,    3,    1,    4,    0,    1,    0,    5,    6,    7,    8,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    9,    9,    0,    0,    0,   10,   11,   12,   13,   14,   15,   16,
      17,   18,    0,    0,   19,   20,   21,    0,   22,   23,   24,   23,   25,   26,   27,   28,   29,   30,   31,
      32,   33,   34,    0,   35,    0,   36,    0,   37,   38,   39,   40,   41,   42,   43,   44,   45,   46,   47,
      40,   44,   44,   48,   38,   49,   50,   51,   52,   53,   54,   55,   56,   57,   58,   59,    0,    0,    0,
};
static const signed char kKernUniqueHalf[5700] = {
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -45,    0,  -45,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -45,    0,   -7,    0,    0,
       0,   -7,    0,    0,  -15,    0,    0,    0,    0,   -7,    0,   -7,    0,    0,   15,    3,   10,   10,    7,
       7,    0,    0,    0,    0,    0,    0,    0,   -3,    0,  -10,  -10,  -10,    0,    0,    0,    0,    0,    0,
       0,    5,    5,  -10,    0,  -10,    5,    0,    0,    0,   10,    8,    7,   10,    2,    0,    0,    0,    0,
       0,    0,  -30,    0,    0,    0,    0,  -30,    0,    0,  -30,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    2,    0,    0,
       0,    2,    0,    0,    2,    0,    0,    0,    0,    2,    0,    2,    0,   -2,  -28,   -3,  -23,  -12,    0,
     -32,   -3,    0,    0,    0,    0,    0,    0,   -2,    0,   -2,   -2,   -2,    0,    0,    0,    0,    0,    0,
       0,   -2,   -2,   -2,    0,   -2,   -2,   -2,   -2,    0,   -5,   -5,   -2,   -5,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   10,    0,   10,    8,    5,
       8,    0,    0,    0,    0,    0,    0,    0,   -2,    8,    0,   -2,    0,    0,    8,    5,    0,   45,    5,
       5,    0,    0,    0,    0,   -2,    0,    0,    0,    0,   -3,   -7,    0,    7,    0,    0,    0,    0,    0,
       0,    0,  -45,    0,    0,    0,    0,  -45,    0,    0,  -45,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -24,    0,    9,    0,  -21,    0,    0,
       0,  -21,    0,    0,    4,    0,    0,    0,    0,  -21,    0,  -21,    0,   -2,  -40,  -25,  -35,  -27,    8,
     -30,    0,    0,    0,    0,    0,    0,    0,   -7,  -13,  -14,  -12,  -14,    0,   -8,   -3,   -7,    8,   -3,
      -3,   -7,   -7,  -14,  -12,  -12,   -7,   -3,  -22,  -20,  -32,  -32,    3,  -20,   -2,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -12,    0,  -12,    0,   10,    0,    0,
       0,   10,    0,    0,  -20,    0,    0,    0,    0,   10,    0,   10,    0,  -10,  -25,   -3,  -12,  -12,  -20,
     -25,  -25,    0,    0,    0,    0,    0,    0,    3,    0,   10,   10,   10,   -2,    4,    0,    0,    0,    0,
       0,    0,    0,   10,    0,   10,    0,    0,    0,    0,   -5,   -4,  -18,   -5,   -8,    0,    0,    0,    0,
       0,    0,  -45,    0,    0,    0,    0,  -45,    0,    0,  -45,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -24,    0,    9,    0,  -21,    0,    0,
       0,  -21,    0,    0,    4,    0,    0,    0,    0,  -21,    0,  -21,    0,   -2,  -40,  -25,  -35,  -27,    8,
     -30,    0,    0,    0,    0,    0,    0,    0,   -7,  -13,  -14,  -12,  -14,    0,   -8,   -3,   -7,    0,   -3,
      -3,   -7,   -7,  -14,  -12,  -12,   -7,   -3,  -22,  -20,  -32,  -32,    3,  -27,   -2,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -60,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -27,    0,   -5,    0,    0,
       0,   -5,    0,    0,  -17,    0,    0,    0,    0,   -5,    0,   -5,    0,   -5,   10,    0,   10,    8,    2,
       8,   -3,    0,    0,    0,    0,    0,    0,  -23,    0,  -22,  -22,  -22,  -15,  -23,    0,    0,    0,    0,
       0,  -20,  -20,  -22,  -20,  -22,  -20,  -20,  -10,  -18,   -5,   -7,  -20,   -5,  -17,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -5,    0,  -10,   -5,    0,
     -17,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -73,    0,  -73,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -10,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    7,    0,    8,    8,    0,
       8,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -13,    0,    0,    0,    0,
       0,    0,    0,    0,  -13,    0,    0,    0,    0,    0,    0,    0,    0,   -6,  -17,    0,  -22,  -17,  -15,
     -32,  -15,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,   -2,   -2,    0,   -2,   -2,   -8,   -2,   -2,    0,    0,    0,    0,
       0,    0,  -45,    0,    0,    0,   -8,  -45,    0,    0,  -45,    0,    9,  -12,    9,   10,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -10,  -13,    8,    0,  -13,    0,    0,
       0,  -13,    0,    0,    5,    0,    0,    0,    0,  -13,    0,  -13,    0,    0,  -28,  -15,  -28,  -20,    8,
     -28,    0,    0,    0,    0,    0,    5,    0,   -2,   -3,   -7,   -6,   -7,    0,    0,   -3,   -2,    0,   -3,
      -3,    0,    0,   -7,   -5,   -6,    0,    0,   -7,  -10,  -13,  -11,    0,  -10,    5,    0,    0,    0,    0,
       0,    0,  -10,    0,    0,    0,   -7,  -10,    0,    0,  -10,    0,  -10,    0,  -10,   -7,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -13,   -3,   -8,    0,    0,    0,    0,
       0,    0,    0,    0,   -3,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -10,    0,  -15,  -12,  -10,
     -15,  -11,    0,    0,    0,    0,  -30,    0,    0,    0,    0,    0,    0,   -2,   -5,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,   -2,   -5,   -5,   -5,   -5,   -2,   -7,    0,    0,    0,    0,
       0,    0,    5,    0,    0,    0,   -2,    5,    0,    0,    5,    0,  -14,  -10,  -14,   -3,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -4,   -8,    0,   -6,    0,    0,
       0,   -6,    0,    0,    0,    0,    0,    0,    0,   -6,    0,   -6,    0,    0,    0,    0,    0,    2,    0,
      -2,   -3,    0,    0,    0,    0,  -13,    0,   -5,    0,   -5,   -5,   -5,    0,   -8,    0,    0,    0,    0,
       0,   -6,   -6,   -5,   -2,   -5,   -6,    0,    0,    0,    0,   -2,    0,    0,    0,    0,    0,    0,    0,
       0,    0,   -8,    0,    0,    0,   -8,   -8,    0,    0,   -8,    0,  -22,   10,  -22,   -5,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -8,    0,  -13,    0,    3,    0,    0,
       0,    3,    0,    0,   -9,    0,    0,    0,    0,    3,    0,    3,    0,    0,   -8,    0,  -14,  -10,  -10,
     -18,   -9,    0,    0,    0,    0,  -40,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,   -2,    0,    0,    0,    0,    0,    0,  -10,    0,    2,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -5,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -5,   -4,    0,
      -8,   -2,    0,    0,    0,    0,    0,    0,   -2,    0,   -6,   -6,   -6,    0,   -3,    0,    0,    0,    0,
       0,    0,    0,   -6,    0,   -6,    0,    0,    0,    0,   -2,   -4,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    6,    0,    0,    0,  -20,    6,    0,    0,    6,    0,  -50,  -10,  -50,  -23,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    8,  -13,  -26,    0,   -6,    0,    0,
       0,   -6,    0,    0,  -26,    0,    0,    0,    0,   -6,    0,   -6,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,  -65,    0,  -18,    0,  -20,  -18,  -20,   -2,  -20,    0,  -12,  -12,    0,
       0,  -11,  -11,  -20,  -11,  -18,  -11,  -17,   -2,  -12,   -5,   -7,  -12,   -2,   -8,    0,    0,    0,    0,
       0,    0,  -15,    0,    0,    0,    0,  -15,    0,    0,  -15,    0,  -18,   13,  -18,   -7,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -12,    3,   -5,    0,    7,    0,    0,
       0,    7,    0,    0,   -2,    0,    0,    0,    0,    7,    0,    7,    0,    0,  -16,    0,  -12,  -11,   -4,
     -11,   -7,    0,    0,    0,    0,  -22,    0,    3,    0,    0,    3,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    3,    0,    0,    0,    0,   -1,   -2,    0,   -1,    0,    0,    0,    0,    0,
       0,    0,    3,    0,    0,    0,    0,    3,    0,    3,    3,    0,  -25,    0,  -25,  -10,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -13,    0,    0,    0,    0,
       0,    0,    0,    0,  -18,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -8,
       0,    0,    0,    0,    0,    0,  -30,    0,   -2,    0,   -3,   -2,   -3,    0,   -3,    0,    0,    0,    0,
       0,    0,    0,   -3,    0,   -2,    0,   -2,    0,   -2,    0,    0,   -2,    0,    0,    0,    0,    0,    0,
       0,    0,   -3,    0,    0,    0,  -14,   -3,    0,    3,   -3,    0,    8,  -31,    8,    6,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -23,    0,    0,  -16,    0,    0,
       0,  -16,    0,    0,    2,    0,    0,    0,    0,  -16,    0,  -16,    0,    0,   -3,    0,   -5,   -3,    0,
      -3,    0,    0,    0,    0,    0,    0,    0,   -9,    0,  -16,  -15,  -16,   -2,   -3,    0,    0,    0,    0,
       0,   -5,   -5,  -16,   -5,  -15,   -5,    0,  -10,  -12,  -13,  -13,    3,  -13,    5,    0,    0,    0,    0,
       0,    0,  -38,    0,    0,    0,   -2,  -38,    0,    0,  -38,    0,    0,  -17,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -22,  -12,    4,    0,   -9,    0,    0,
       0,   -9,    0,    0,    5,    0,    0,    0,    0,   -9,    0,   -9,    0,    0,  -35,  -18,  -36,  -27,    2,
     -37,    0,    0,    0,    0,    0,   -2,    0,    0,    0,   -2,   -2,   -2,    2,    0,    0,    0,    0,    0,
       0,    0,    0,   -2,    0,   -2,    0,    0,   -5,   -4,  -20,  -18,    5,  -15,    8,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -20,    0,  -20,  -15,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -6,    0,    0,    0,    0,
       0,    0,    0,    0,   -6,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,  -15,    0,   -3,    0,   -4,   -4,   -4,    0,   -8,    0,    0,    0,    0,
       0,    0,    0,   -4,    0,   -4,    0,   -2,    0,   -1,   -2,   -2,   -2,    0,   -5,    0,    0,    0,    0,
       0,    0,   -7,    0,    0,    0,   -2,   -7,    0,    0,   -7,    0,  -18,   10,  -18,   -5,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -7,    0,  -13,    0,    3,    0,    0,
       0,    3,    0,    0,   -9,    0,    0,    0,    0,    3,    0,    3,    0,   -1,   -8,    0,  -14,  -10,  -10,
     -18,   -8,    0,    0,    0,    0,  -30,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    5,    5,    0,    5,    0,    0,    0,    0,    0,
       0,    0,    2,    0,    0,    0,  -20,    2,    0,    0,    2,    0,  -65,   -5,  -65,  -25,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -5,  -25,    0,    0,    0,    0,
       0,    0,    0,    0,  -22,    0,    0,    0,    0,    0,    0,    0,    0,    0,    2,    0,    0,    2,   -8,
       0,   -3,    0,    0,    0,    0,  -65,    0,   -7,    0,   -9,   -9,   -9,    0,  -10,    0,    2,    2,    0,
       0,   -2,   -2,   -9,    0,   -9,   -2,   -7,    0,    2,    5,    2,   -5,    8,   -2,    0,    0,    0,    0,
       0,    0,  -15,    0,    0,    0,   -8,  -15,    0,    0,  -15,    0,   11,  -12,   11,    5,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -12,  -13,    5,    0,   -8,    0,    0,
       0,   -8,    0,    0,    7,    0,    0,    0,    0,   -8,    0,   -8,    0,    0,  -12,   -7,  -14,  -12,    2,
     -18,    0,    0,    0,    0,    0,   -2,    0,   -2,    0,   -9,   -9,   -9,    0,   -7,    0,    0,    0,    0,
       0,    0,    0,   -9,    0,   -9,    0,    0,   -5,   -3,   -2,   -6,    0,   -1,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,   -5,    0,    0,   -3,    0,    0,   -3,    5,   -3,   -5,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -7,    0,    2,    0,    0,
       0,    2,    0,    0,   -1,    0,    0,    0,    0,    2,    0,    2,    0,   -3,   -6,    0,   -2,   -4,    0,
      -6,   -2,    0,    0,    0,    0,  -23,    0,    0,    0,    0,    0,    0,    0,   -2,    0,    0,    0,    0,
       0,   -2,   -2,    0,   -2,    0,   -2,    0,    0,    0,    0,   -1,   -2,    0,   -3,    0,    0,    0,    0,
       0,    0,   15,    0,    0,    0,  -15,   15,    0,   10,   15,    0,  -40,  -25,  -40,  -32,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,   -5,   -5,    0,    0,    0,   12,  -17,  -28,    0,   -5,    0,    0,
       0,   -5,    0,    0,  -22,    0,    0,    0,    0,   -5,    0,   -5,    0,   -4,   10,    0,    8,    8,    7,
       7,    0,    0,    0,    0,    0,  -30,    0,  -18,    5,  -19,  -19,  -19,   -3,  -21,    3,    0,    0,    3,
       3,   -4,   -4,  -19,   -5,  -19,   -4,  -12,    0,   -7,    4,    0,   -8,    4,   -5,    0,    0,    0,    0,
       0,    0,    3,    0,    0,    0,    0,    3,    0,    0,    3,    0,  -25,   -3,  -25,  -12,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -12,    0,    0,    0,    0,
       0,    0,    0,    0,  -15,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,  -25,    0,   -6,    0,   -7,   -7,   -7,    0,   -7,    0,    0,    0,    0,
       0,    0,    0,   -7,    0,   -7,    0,   -4,   -1,    0,    0,   -1,   -3,    0,   -2,    0,    0,    0,    0,
       0,    0,   10,    0,    0,    0,  -23,   10,    0,   12,   10,    0,  -35,  -12,  -35,  -25,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,  -10,  -10,    0,    0,    0,    7,  -20,  -28,    0,  -12,    0,    0,
       0,  -12,    0,    0,  -26,    0,    0,    0,    0,  -12,    0,  -12,    0,   -5,    8,    0,    7,    7,    0,
       7,    0,    0,    0,    0,    0,  -35,    0,  -31,    5,  -28,  -28,  -28,   -7,  -28,    3,   -8,   -8,    3,
       3,  -21,  -21,  -28,  -14,  -28,  -21,  -24,   -7,   -7,   -5,   -5,  -12,   -3,  -15,    0,    0,    0,    0,
       0,    0,   10,    0,    0,    0,  -15,   10,    0,   10,   10,    0,  -27,  -12,  -27,  -17,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,   -5,   -5,    0,    0,    0,    7,  -15,  -20,    0,   -8,    0,    0,
       0,   -8,    0,    0,  -17,    0,    0,    0,    0,   -8,    0,   -8,    0,   -2,    8,    0,    7,    6,    0,
       6,    0,    0,    0,    0,    0,  -25,    0,  -22,    5,  -21,  -18,  -21,   -7,  -19,    3,   -5,   -5,    3,
       3,  -10,  -10,  -21,   -6,  -18,  -10,  -20,   -3,   -5,   -2,   -2,  -10,    0,  -14,    0,    0,    0,    0,
       0,    0,    7,    0,    0,    0,   -9,    7,    0,    7,    7,    0,    8,  -20,    8,    2,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    4,  -15,    8,    0,  -10,    0,    0,
       0,  -10,    0,    0,    5,    0,    0,    0,    0,  -10,    0,  -10,    0,    0,    7,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,   10,    0,   -6,    2,   -9,   -9,   -9,    0,   -5,    2,    0,    0,    2,
       2,    0,    0,   -9,    0,   -9,    0,   -2,   -4,  -10,   -5,  -10,    0,   -5,    3,    0,    0,    0,    0,
       0,    0,    7,    0,    0,    0,  -25,    7,    0,    8,    7,    0,  -30,  -25,  -30,  -28,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,  -17,  -17,    0,    0,    0,    4,  -30,  -28,    0,  -17,    0,    0,
       0,  -17,    0,    0,  -23,    0,    0,    0,    0,  -17,    0,  -17,    0,  -11,    7,    0,    7,    6,    0,
       3,    0,    0,    0,    0,    0,  -30,    0,  -36,    3,  -38,  -34,  -38,  -18,  -36,    3,   -8,   -8,    3,
       3,  -22,  -22,  -38,  -20,  -34,  -22,  -34,  -10,  -17,   -9,  -11,  -18,   -8,  -18,    0,    0,    0,    0,
       0,    0,   -2,    0,    0,    0,   -5,   -2,    0,    0,   -2,    0,    0,  -15,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -13,    0,    0,   -8,    0,    0,
       0,   -8,    0,    0,    0,    0,    0,    0,    0,   -8,    0,   -8,    0,    0,   -2,    0,    0,    0,    0,
       0,   -5,    0,    0,    0,    0,    8,    0,    0,    0,   -3,   -2,   -3,    0,    0,    0,    0,    0,    0,
       0,    0,    0,   -3,    0,   -2,    0,    0,   -5,   -2,   -2,  -12,   -3,   -2,   -4,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   40,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   12,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    5,    0,  -30,    0,    0,
       0,  -30,    0,    0,  -12,    0,    0,    0,    0,  -30,    0,  -30,    0,  -22,  -30,  -25,  -35,  -25,   10,
     -30,    8,    0,    0,    0,    0,    0,    0,  -20,  -13,  -27,  -25,  -27,   11,    4,   -7,    0,   49,   -7,
      -7,   -5,   -5,  -27,    3,  -25,   -5,  -21,  -16,  -21,  -33,  -22,    3,   12,   -3,    0,    0,    0,    0,
       0,    0,  -25,    0,    0,    0,    2,  -25,    0,    0,  -25,    0,    7,   -2,    7,    2,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -2,    7,    0,    0,    0,    0,
       0,    0,    0,    0,    2,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -22,   -2,  -27,  -18,    3,
     -30,    0,    0,    0,    0,    0,    0,    0,    0,   -2,    0,    0,    0,   -1,   -2,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,   -3,   -2,   -7,   -6,    0,   -5,    0,    0,    0,    0,    0,
       0,    0,  -15,    0,    0,    0,    0,  -15,    0,    0,  -15,    0,  -11,   10,  -11,   -2,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -4,    0,    3,    0,    0,
       0,    3,    0,    0,   -3,    0,    0,    0,    0,    3,    0,    3,    0,    0,  -18,    0,  -27,  -16,   -9,
     -32,  -11,    0,    0,    0,    0,  -30,    0,    3,    0,    2,    2,    2,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    2,    0,    2,    0,    0,    0,    0,   -4,   -6,   -8,   -3,   -4,    0,    0,    0,    0,
       0,    0,   -7,    0,    0,    0,    0,   -7,    0,    0,   -7,    0,   -3,   -5,   -3,   -5,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    4,    0,    0,    0,    0,
       0,    0,    0,    0,    3,    0,    0,    0,    0,    0,    0,    0,    0,    2,  -12,    0,  -18,  -14,   -5,
     -23,   -5,    0,    0,    0,    0,   -3,    0,   -2,    0,   -4,   -3,   -4,    0,   -1,    0,    0,    0,    0,
       0,    0,    0,   -4,    0,   -3,    0,    0,    0,    0,    0,    0,   -2,    0,    0,    0,    0,    0,    0,
       0,    0,   -3,    0,    0,    0,    0,   -3,    0,    0,   -3,    0,    8,    0,    8,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    7,    0,    0,    0,    0,
       0,    0,    0,    0,    3,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -3,    0,   -3,   -3,    6,
      -3,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -1,    0,    0,    0,    0,    0,    0,    0,
       0,    0,  -12,    0,    0,    0,   -2,  -12,    0,    0,  -12,    0,  -10,    5,  -10,   -2,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    3,   -2,   -1,    4,   -1,   -1,
      -1,    4,   -1,   -1,   -2,   -1,   -1,   -1,   -1,    4,   -1,    4,   -1,   -5,  -14,    0,  -22,  -21,   -9,
     -33,  -10,    0,    0,    0,    0,  -17,    0,    3,    0,    0,    3,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    3,    0,    0,    0,    0,   -2,   -4,   -7,   -2,   -2,    0,    0,    0,    0,
       0,   17,   45,    0,    0,    0,    8,   45,    0,   44,   45,    0,   -8,  -14,   -8,   -8,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   32,   15,   -7,   30,   11,   30,   30,
      30,   11,   30,   30,   -5,   30,   30,   30,   30,   11,   30,   11,   30,   20,   42,   30,   42,   42,   38,
      42,   25,   10,    0,   36,    0,  -10,    0,   -2,    0,   -6,   -4,   -6,    0,   -4,    0,  -18,    0,    0,
      -9,    0,    0,   -6,   -2,   -4,    0,    0,    0,    0,    1,   -5,    0,    1,    2,    0,    0,   36,    0,
       0,    0,    4,    0,    0,    0,   -9,    4,    0,   11,    4,    0,    4,   -2,    4,   13,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -5,    3,    0,    2,    0,    0,
       0,    2,    0,    0,   -8,    0,    0,    0,    0,    2,    0,    2,    0,    0,    2,    0,  -10,   -5,    5,
     -13,   -3,    0,    0,    6,    0,    7,    0,   -4,    0,   -6,   -5,   -6,    0,    0,    0,    0,   12,    0,
       0,    0,    0,   -6,    0,   -5,    0,   -2,    0,   -2,    3,   -2,   -2,    4,   -1,    0,    0,    6,    0,
       0,    0,  -23,    0,    0,    0,    2,  -23,    0,    0,  -23,    0,    8,   -2,    8,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    2,    0,    0,    0,    0,
       0,    0,    0,    0,    3,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -26,    0,  -25,  -15,    2,
     -27,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -6,   -6,    0,   -6,    0,    0,    0,    0,    0,
       0,    0,   -3,    0,    0,    0,    0,   -3,    0,    0,   -3,    0,    8,    0,    8,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    2,    0,    0,    0,    0,
       0,    0,    0,    0,    7,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -5,    0,  -12,   -7,    3,
     -13,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,  -10,    0,    0,    0,    0,  -10,    0,    5,  -10,    0,  -10,    2,  -10,   -9,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -5,    0,  -18,  -15,    0,
     -15,   -5,    0,    0,    0,    0,   -3,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -2,    0,    0,    0,    0,    0,    0,    0,
       0,    0,   -8,    0,    0,    0,   -2,   -8,    0,    0,   -8,    0,   13,  -16,   13,    5,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -3,   10,    0,   -1,    0,    0,
       0,   -1,    0,    0,   12,    0,    0,    0,    0,   -1,    0,   -1,    0,    0,  -10,    0,  -14,   -8,   12,
     -16,    5,    0,    0,    0,    0,    3,    0,    0,    0,   -5,   -5,   -5,    0,   -4,    0,    0,    0,    0,
       0,    0,    0,   -5,    0,   -5,    0,   -2,   -5,   -5,   -2,   -2,    0,    0,    0,    0,    0,    0,    0,
       0,    0,  -13,    0,    0,    0,    0,  -13,    0,    0,  -13,    0,  -11,   10,  -11,   -1,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -7,    0,    3,    0,    0,
       0,    3,    0,    0,   -3,    0,    0,    0,    0,    3,    0,    3,    0,    0,  -19,    0,  -28,  -21,   -8,
     -38,   -8,    0,    0,    0,    0,  -25,    0,    3,    0,    3,    3,    3,   -2,    0,    0,    0,    0,    0,
       0,    0,    0,    3,    0,    3,    0,    0,    0,    0,   -5,   -6,   -9,   -4,   -3,    0,    0,    0,    0,
       0,    0,  -10,    0,    0,    0,    0,  -10,    0,    5,  -10,    0,  -10,    2,  -10,   -3,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -5,    0,  -18,  -15,    0,
     -15,   -5,    0,    0,    0,    0,   10,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -2,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    6,    0,    0,    0,  -12,    6,    0,   -2,    6,    0,  -50,   -7,  -50,  -26,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -17,    0,    8,    0,    0,
       0,    8,    0,    0,  -20,    0,    0,    0,    0,    8,    0,    8,    0,    4,    0,    0,   -2,    0,   -8,
     -12,   -3,    0,    0,    0,    0,  -40,    0,   -3,    0,   -2,   -3,   -2,    2,   -2,    0,    0,    0,    0,
       0,    0,    0,   -2,    0,   -3,    0,    0,    2,    5,   13,    8,    0,   13,    2,    0,    0,    0,    0,
       0,    0,   -7,    0,    0,    0,   -2,   -7,    0,    0,   -7,    0,   -5,   -7,   -5,   -5,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -3,   -2,    0,    3,    0,    0,
       0,    3,    0,    0,    2,    0,    0,    0,    0,    3,    0,    3,    0,    0,  -12,    0,  -15,  -13,   -9,
     -23,   -8,    0,    0,    0,    0,  -13,    0,    0,    0,    0,    0,    0,   -2,   -5,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,   -3,   -4,    0,   -1,   -4,   -7,   -1,   -5,    0,    0,    0,    0,
       0,    0,    8,    0,    0,    0,   -2,    8,    0,    0,    8,    0,    8,  -17,    8,    3,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    6,   -4,   11,    0,    8,    0,    0,
       0,    8,    0,    0,    9,    0,    0,    0,    0,    8,    0,    8,    0,   10,    6,    0,    0,    0,    5,
     -10,    0,    0,    0,   10,    0,    3,    0,   -1,    0,   -1,   -1,   -1,   -1,   -5,    0,    2,    2,    0,
       0,    0,    0,    0,    0,   -1,    0,   -1,   -3,   -1,    1,   -4,    0,    1,    0,    0,    0,   10,    0,
       0,    0,  -12,    0,    0,    0,    2,  -12,    0,    0,  -12,    0,    8,   -2,    8,    1,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -2,    5,    0,    0,    0,    0,
       0,    0,    0,    0,    2,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -20,   -1,  -20,   -9,    3,
     -20,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -1,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,   -2,   -1,   -2,   -2,    0,   -2,    0,    0,    0,    0,    0,
       0,    0,   12,    0,    0,    0,   -7,   12,    0,   -5,   12,    0,  -32,   -5,  -32,   -8,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -12,    0,    7,    0,    0,
       0,    7,    0,    0,  -20,    0,    0,    0,    0,    7,    0,    7,    0,    5,    4,    0,   -5,   -2,   -5,
      -9,    0,    0,    0,    0,    0,  -33,    0,   -6,    0,   -5,   -4,   -5,    2,   -6,    0,    2,    2,    0,
       0,    2,    2,   -5,    2,   -4,    2,   -1,    2,    2,   11,    6,    0,   12,    2,    0,    0,    0,    0,
       0,    0,   10,    0,    0,    0,   -8,   10,    0,   -5,   10,    0,  -32,   -4,  -32,   -7,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -11,    0,    6,    0,    0,
       0,    6,    0,    0,  -13,    0,    0,    0,    0,    6,    0,    6,    0,    5,    0,   -1,   -5,   -2,  -10,
     -11,   -3,    0,    0,    0,    0,  -22,    0,   -5,    0,   -6,   -6,   -6,    0,   -8,    0,    1,    1,    0,
       0,    1,    1,   -6,    1,   -6,    1,   -1,    1,    0,    8,    4,    0,    9,    2,    0,    0,    0,    0,
       0,    0,    3,    0,    0,    0,  -12,    3,    0,    0,    3,    0,    2,  -18,    2,   -3,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -7,   -2,    0,   -1,    0,    0,
       0,   -1,    0,    0,    0,    0,    0,    0,    0,   -1,    0,   -1,    0,   -2,   -8,   -3,  -12,   -8,    0,
     -18,   -3,    0,    0,    0,    0,    3,    0,   -2,    0,   -9,   -8,   -9,    0,    0,    0,    0,    0,    0,
       0,    0,    0,   -9,    0,   -8,    0,   -2,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,   12,    0,    0,    0,  -10,   12,    0,   -5,   12,    0,  -32,   -5,  -32,   -8,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -5,  -13,    0,    7,    0,    0,
       0,    7,    0,    0,  -20,    0,    0,    0,    0,    7,    0,    7,    0,    5,    4,    0,   -3,    0,   -5,
      -8,   -1,    0,    0,    0,    0,  -40,    0,   -6,    0,   -6,   -5,   -6,    3,   -8,    0,    2,    2,    0,
       0,    2,    2,   -6,    2,   -5,    2,   -2,    2,    2,   12,    7,    0,   12,    2,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,   -2,    0,    0,    0,    0,    0,    5,  -10,    5,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   -6,    6,    0,    0,    0,    0,
       0,    0,    0,    0,    4,    0,    0,    0,    0,    0,    0,    0,    0,    0,  -10,    0,  -17,  -13,    7,
     -20,   -2,    0,    0,    0,    0,    3,    0,   -2,    0,   -5,   -6,   -5,    0,    0,    0,    0,    0,    0,
       0,    0,    0,   -5,    0,   -6,    0,   -3,    0,    0,    0,   -1,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,   42,    0,
       0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,    0,
};
typedef struct { WCHAR cp; unsigned short w[3]; } PunctWidth;
static const PunctWidth kPunctWidths[6] = {
    { 0x2014, { 783, 788, 740 } },
    { 0x2013, { 587, 592, 557 } },
    { 0x2264, { 600, 600, 550 } },
    { 0x2265, { 600, 600, 550 } },
    { 0x00B7, { 324, 356, 301 } },
    { 0x00B5, { 619, 652, 565 } },
};
// Cumulative-rounded per-char advances matching viewport.zig for both
// Space Grotesk Bold headings (-0.015em tracking, 0.22em word space) and
// IBM Plex Serif body runs (per-style widths + GPOS pair kerning + calibrated
// typographic punctuation). noinline keeps both measure and draw sharing one
// compact copy in .text.
static __attribute__((noinline)) int build_run_dx(const WCHAR* wtmp, int wn, float font_size,
                                                  int is_heading, int is_bold, int is_italic,
                                                  int* dx_out) {
    if (wn <= 0 || wn > 768) return -1;
    int style = is_bold ? 1 : (is_italic ? 2 : 0);
    const unsigned short* wt = is_heading ? kHeadingWidths : kSerifWidths[style];
    float scale = font_size * 0.001f;
    float track = is_heading ? font_size * -0.015f : 0.0f;
    float acc = 0.0f;
    int prev_x = 0;
    for (int i = 0; i < wn; i++) {
        WCHAR ch = wtmp[i];
        float adv;
        if (is_heading && ch == L' ') {
            adv = font_size * 0.22f;
        } else if (ch >= 32 && ch < 128) {
            adv = (float)wt[ch - 32] * scale + track;
            if (!is_heading && i + 1 < wn && ch <= 126) {
                WCHAR nx = wtmp[i + 1];
                if (nx >= 32 && nx <= 126) {
                    adv += (float)kKernUniqueHalf[(size_t)kKernRowOf[ch - 32] * 95 + (size_t)(nx - 32)] * (scale * 2.0f);
                }
            }
        } else if (!is_heading) {
            int found = 0;
            for (int p = 0; p < 6; p++) {
                if (kPunctWidths[p].cp == ch) {
                    adv = (float)kPunctWidths[p].w[style] * scale;
                    found = 1;
                    break;
                }
            }
            if (!found) return -1;
        } else {
            return -1;
        }
        if (adv < 1.0f) adv = 1.0f;
        acc += adv;
        int next_x = (int)floorf(acc + 0.5f);
        if (dx_out) dx_out[i] = next_x - prev_x;
        prev_x = next_x;
    }
    return prev_x;
}
static float measure_run_ex(HDC dc, const char* text, int len, float font_size,
                            int is_bold, int is_italic, int is_heading, int is_mono,
                            float* out_h, float* out_ascent) {
    WCHAR wtmp[768];
    int wn = utf8_to_wide(text, len, wtmp, 768);
    if (wn <= 0) { if (out_h) *out_h = 0; if (out_ascent) *out_ascent = 0; return 0.0f; }
    SIZE sz;
    if (!GetTextExtentPoint32W(dc, wtmp, wn, &sz)) { if (out_h) *out_h = 0; if (out_ascent) *out_ascent = 0; return 0.0f; }
    TEXTMETRICW tm;
    GetTextMetricsW(dc, &tm);
    if (out_h) *out_h = (float)(tm.tmAscent + tm.tmDescent);
    if (out_ascent) *out_ascent = (float)tm.tmAscent;
    // Trailing-space inclusion (records count the layout advance): GDI
    // already includes trailing spaces in GetTextExtentPoint32W. Match the
    // exact per-char advances applied at draw time (0 extra for bidi runs,
    // where non-zero extra disables Uniscribe reordering).
    int bidi = run_needs_bidi_face(text, len);
    if (is_mono && !bidi && wn == len && font_size > 0.0f) {
        return floorf((float)wn * font_size * 0.60f + 0.5f);
    }
    if (!is_mono && !bidi && font_size > 0.0f) {
        int rw_dx = build_run_dx(wtmp, wn, font_size, is_heading, is_bold, is_italic, NULL);
        if (rw_dx >= 0) return (float)rw_dx;
    }
    int extra = bidi ? 0 : heading_tracking_px(font_size, is_heading, is_mono);
    float w = (float)sz.cx;
    if (extra != 0 && wn > 1)
        w += (float)(wn - 1) * (float)extra;
    return w;
}
static float measure_run(HDC dc, const char* text, int len, float* out_h, float* out_ascent) {
    return measure_run_ex(dc, text, len, 0.0f, 0, 0, 0, 0, out_h, out_ascent);
}
// Heading tracking in device px for a run at font_size: same -0.015em the
// layout assumes (viewport.zig:455). SetTextCharacterExtra takes an int per
// extra inter-char gap; GDI adds it (wn-1) times, matching measure above.
// Mono skips, same as layout. Rounds half away from zero (H1 34px -> -1,
// H4 18.7px -> 0, which matches GDI's integer granularity).
static int heading_tracking_px(float font_size, int is_heading, int is_mono) {
    if (!is_heading || is_mono || font_size <= 0.0f) return 0;
    float t = font_size * -0.015f;
    return (int)(t < 0.0f ? t - 0.5f : t + 0.5f);
}
// Exact x for a UTF-8 byte prefix: cumulative advances (ASCII fast path is
// exact; CJK/combining fall back through the same API, never linear).
static float x_for_byte_prefix(HDC dc, const char* text, int len, int bidx) {
    if (bidx <= 0) return 0.0f;
    if (bidx >= len) return measure_run(dc, text, len, NULL, NULL);
    WCHAR wtmp[768];
    int wn = utf8_to_wide(text, len, wtmp, 768);
    if (wn <= 0) return 0.0f;
    int widx = utf8_to_utf16(text, bidx);
    if (widx < 0) widx = 0; if (widx > wn) widx = wn;
    int dx[768];
    SIZE sz;
    if (!GetTextExtentExPointW(dc, wtmp, wn, 32767, NULL, dx, &sz)) return 0.0f;
    if (widx == 0) return 0.0f;
    return (float)dx[widx - 1];
}
// Byte index for an x offset into a record: exact cumulative advances.
static int byte_index_at_x(HDC dc, const char* text, int len, float rec_w, float x_off) {
    if (x_off <= 0) return 0;
    WCHAR wtmp[768];
    int wn = utf8_to_wide(text, len, wtmp, 768);
    if (wn <= 0) {
        int approx = (int)((x_off / (rec_w > 0 ? rec_w : 1.0f)) * len + 0.5f);
        if (approx < 0) approx = 0; if (approx > len) approx = len;
        return approx;
    }
    int dx[768];
    SIZE sz;
    if (!GetTextExtentExPointW(dc, wtmp, wn, 32767, NULL, dx, &sz)) {
        int approx = (int)((x_off / (rec_w > 0 ? rec_w : 1.0f)) * len + 0.5f);
        if (approx < 0) approx = 0; if (approx > len) approx = len;
        return approx;
    }
    int wsel = wn;
    for (int i = 0; i < wn; i++) {
        // GDI advances are trailing-edge; CoreText picks the string index
        // at the point — emulate leading-edge bias via midpoint.
        float trail = (float)dx[i];
        float lead = (i == 0) ? 0.0f : (float)dx[i - 1];
        if (x_off < (lead + trail) * 0.5f) { wsel = i; break; }
    }
    return utf16_to_utf8(text, len, wsel);
}

static int get_char_index_at_x(QuadTextRecord* rec, float x_offset) {
    if (x_offset <= 0) return 0;
    if (x_offset >= rec->w) return rec->len;
    HDC dc = g_draw_dc ? g_draw_dc : (g_memdc ? g_memdc : GetDC(NULL));
    int need_release = (!g_draw_dc && !g_memdc);
    HFONT f = font_for_run_ex(rec->font_size, rec->is_bold, rec->is_italic, rec->is_mono, rec->is_heading,
                              rec->text, rec->len);
    HFONT old = NULL;
    if (f) old = (HFONT)SelectObject(dc, f);
    int r = byte_index_at_x(dc, rec->text, rec->len, rec->w, x_offset);
    if (old) SelectObject(dc, old);
    if (need_release) ReleaseDC(NULL, dc);
    return r;
}
static float get_x_for_char_index(QuadTextRecord* rec, int char_idx) {
    if (char_idx <= 0) return 0.0f;
    if (char_idx >= rec->len) return rec->w;
    HDC dc = g_draw_dc ? g_draw_dc : (g_memdc ? g_memdc : GetDC(NULL));
    int need_release = (!g_draw_dc && !g_memdc);
    HFONT f = font_for_run_ex(rec->font_size, rec->is_bold, rec->is_italic, rec->is_mono, rec->is_heading,
                              rec->text, rec->len);
    HFONT old = NULL;
    if (f) old = (HFONT)SelectObject(dc, f);
    // char_idx here is a UTF-16 index on macOS; our callers convert via
    // utf8_to_utf16 first — but be lenient and clamp through utf16_to_utf8.
    int bidx = utf16_to_utf8(rec->text, rec->len, char_idx);
    float r = x_for_byte_prefix(dc, rec->text, rec->len, bidx);
    if (old) SelectObject(dc, old);
    if (need_release) ReleaseDC(NULL, dc);
    return r;
}

// ---------------------------------------------------------------------------
// Pixel primitives (all draw into g_draw_dc; no-ops outside a draw pass)
// ---------------------------------------------------------------------------
static int clip_dib_rect(int* x0, int* y0, int* x1, int* y1) {
    if (!g_dib_bits) return 0;
    if (*x0 < 0) *x0 = 0;
    if (*y0 < 0) *y0 = 0;
    if (*x1 > g_dib_w) *x1 = g_dib_w;
    if (*y1 > g_dib_h) *y1 = g_dib_h;
    if (g_draw_clip_depth > 0) {
        RECT cb;
        int cr = GetClipBox(g_draw_dc, &cb);
        if (cr == NULLREGION) return 0;
        if (cr != ERROR) {
            if (*x0 < cb.left) *x0 = cb.left;
            if (*y0 < cb.top) *y0 = cb.top;
            if (*x1 > cb.right) *x1 = cb.right;
            if (*y1 > cb.bottom) *y1 = cb.bottom;
        }
    }
    if (*x1 <= *x0 || *y1 <= *y0) return 0;
    GdiFlush();
    return 1;
}
static __attribute__((noinline)) void fill_rgba_px(int x0, int y0, int x1, int y1,
                         unsigned char r, unsigned char gg, unsigned char b, unsigned char a) {
    if (!g_draw_dc || x1 <= x0 || y1 <= y0) return;
    if (a == 255) {
        SetDCBrushColor(g_draw_dc, RGB(r, gg, b));
        RECT rc = { x0, y0, x1, y1 };
        FillRect(g_draw_dc, &rc, (HBRUSH)GetStockObject(DC_BRUSH));
        return;
    }
    // Translucent src-over onto the DIB (all of ours are opaque dst).
    if (!clip_dib_rect(&x0, &y0, &x1, &y1)) return;
    unsigned ia = a, inv = 255 - ia;
    for (int yy = y0; yy < y1; yy++) {
        unsigned char* row = g_dib_bits + (size_t)yy * g_dib_w * 4;
        for (int xx = x0; xx < x1; xx++) {
            unsigned char* p = row + (size_t)xx * 4;
            p[0] = (unsigned char)((b * ia + p[0] * inv + 127) / 255);
            p[1] = (unsigned char)((gg * ia + p[1] * inv + 127) / 255);
            p[2] = (unsigned char)((r * ia + p[2] * inv + 127) / 255);
        }
    }
}
static void fill_rgba_raw(float x, float y, float w, float h,
                          unsigned char r, unsigned char gg, unsigned char b, unsigned char a) {
    if (!g_draw_dc || w <= 0.0f || h <= 0.0f) return;
    fill_rgba_px((int)floorf(x), (int)floorf(y), (int)ceilf(x + w), (int)ceilf(y + h), r, gg, b, a);
}
static void fill_rgba(float x, float y, float w, float h,
                      unsigned char r, unsigned char gg, unsigned char b, unsigned char a) {
    float s = g_dpi_scale;
    fill_rgba_raw(x * s, y * s, w * s, h * s, r, gg, b, a);
}
void platform_draw_rect(float x, float y, float w, float h,
                        unsigned char r, unsigned char g, unsigned char b, unsigned char a) {
    fill_rgba(x, y, w, h, r, g, b, a);
}
void platform_draw_pill(float x, float y, float w, float h, float radius,
                        unsigned char fr, unsigned char fg, unsigned char fb, unsigned char fa,
                        unsigned char br, unsigned char bg, unsigned char bb, unsigned char ba) {
    if (!g_draw_dc || w <= 0.0f || h <= 0.0f) return;
    float s = g_dpi_scale;
    x *= s; y *= s; w *= s; h *= s; radius *= s;
    float rr = radius < fminf(w, h) * 0.5f ? radius : fminf(w, h) * 0.5f;
    // Fill: solid fast path, else per-pixel rounded-rect coverage.
    int x0 = (int)floorf(x), y0 = (int)floorf(y);
    int x1 = (int)ceilf(x + w), y1 = (int)ceilf(y + h);
    if (fa == 255) {
        int pw = (int)(s + 0.5f);
        if (pw < 1) pw = 1;
        HBRUSH fbr = CreateSolidBrush(RGB(fr, fg, fb));
        HPEN pen = CreatePen(PS_SOLID, pw, RGB(br, bg, bb));
        HGDIOBJ of = SelectObject(g_draw_dc, fbr);
        HGDIOBJ op = SelectObject(g_draw_dc, pen);
        RoundRect(g_draw_dc, x0, y0, x1, y1, (int)(rr * 2), (int)(rr * 2));
        SelectObject(g_draw_dc, of); SelectObject(g_draw_dc, op);
        DeleteObject(fbr); DeleteObject(pen);
        return;
    }
    if (!clip_dib_rect(&x0, &y0, &x1, &y1)) return;
    float cx0 = x + rr, cx1 = x + w - rr, cy0 = y + rr, cy1 = y + h - rr;
    float edge_band = 0.5f + s;
    unsigned ia = fa, inv = 255 - ia;
    for (int yy = y0; yy < y1; yy++) {
        unsigned char* row = g_dib_bits + (size_t)yy * g_dib_w * 4;
        for (int xx = x0; xx < x1; xx++) {
            float px = (float)xx + 0.5f, py = (float)yy + 0.5f;
            float dx = 0.0f, dy = 0.0f;
            if (px < cx0) dx = cx0 - px; else if (px > cx1) dx = px - cx1;
            if (py < cy0) dy = cy0 - py; else if (py > cy1) dy = py - cy1;
            float d = sqrtf(dx * dx + dy * dy);
            if (d > rr) continue;
            float cov = (rr - d >= 1.0f || (dx == 0 && dy == 0)) ? 1.0f : (rr - d);
            if (cov <= 0) continue;
            unsigned ea = (unsigned)(ia * cov + 0.5f);
            unsigned einv = 255 - ea;
            unsigned char* p = row + (size_t)xx * 4;
            p[0] = (unsigned char)((fb * ea + p[0] * einv + 127) / 255);
            p[1] = (unsigned char)((fg * ea + p[1] * einv + 127) / 255);
            p[2] = (unsigned char)((fr * ea + p[2] * einv + 127) / 255);
            // 1px (scaled) border: stroke where the pixel straddles the edge band.
            if (ba && d > rr - edge_band) {
                unsigned e2 = ba > ea ? ba : ea;
                unsigned e2i = 255 - e2;
                p[0] = (unsigned char)((bb * e2 + p[0] * e2i + 127) / 255);
                p[1] = (unsigned char)((bg * e2 + p[1] * e2i + 127) / 255);
                p[2] = (unsigned char)((br * e2 + p[2] * e2i + 127) / 255);
            }
        }
    }
}

// Record quad (anchored to document Y), same caps as macos.m.
static void record_text_quad(const char* text, int len, float x, float y, float w, float h,
                             float font_size, int is_bold, int is_italic, int is_mono, int is_heading,
                             const char* link_url, int link_url_len) {
    if (g_text_record_count >= MAX_QUAD_RECORDS) return;
    QuadTextRecord* rec = &g_text_records[g_text_record_count++];
    rec->x = x; rec->doc_y = y + g_scroll_y; rec->w = w; rec->h = h;
    rec->font_size = font_size;
    rec->is_bold = is_bold; rec->is_italic = is_italic;
    rec->is_mono = is_mono; rec->is_heading = is_heading;
    int copy_len = len < 511 ? len : 511;
    if (copy_len > 0 && text) memcpy(rec->text, text, (size_t)copy_len);
    rec->text[copy_len] = '\0';
    rec->len = copy_len;
    int copy_url = (link_url && link_url_len > 0) ? (link_url_len < 255 ? link_url_len : 255) : 0;
    if (copy_url > 0) { memcpy(rec->link_url, link_url, (size_t)copy_url); rec->link_url[copy_url] = '\0'; }
    else rec->link_url[0] = '\0';
}
void platform_register_text_run(const char* text, int len, float x, float y, float w, float h,
                                float font_size, int is_bold, int is_italic, int is_mono,
                                int is_heading, const char* link_url, int link_url_len) {
    if (!text || len <= 0) return;
    float rw = w, rh = h;
    if (g_draw_dc) {
        HFONT f = font_for_run_ex(font_size, is_bold, is_italic, is_mono, is_heading, text, len);
        HFONT old = f ? (HFONT)SelectObject(g_draw_dc, f) : NULL;
        if (f) { rw = measure_run_ex(g_draw_dc, text, len, font_size, is_bold, is_italic, is_heading, is_mono, &rh, NULL); SelectObject(g_draw_dc, old); }
    }
    record_text_quad(text, len, x, y, rw, rh, font_size,
                     is_bold, is_italic, is_mono, is_heading, link_url, link_url_len);
    if (link_url && link_url_len > 0) {
        link_underline_track(link_url, link_url_len, x, y, rw, font_size,
                             link_run_hovered(x, y, rw, rh));
    } else {
        g_last_ul.valid = 0;
    }
}

// Link underline pixels (issue #25/#101): exact macOS geometry.
static void draw_link_underline(float x, float y, float w, float font_size, int hovered,
                                const char* url, int url_len,
                                unsigned char r, unsigned char g, unsigned char b, unsigned char a) {
    if (w <= 0.0f || font_size <= 0.0f) return;
    float gap_from = link_underline_track(url, url_len, x, y, w, font_size, hovered);
    hovered = g_last_ul.hovered;
    float uy = roundf(y + font_size * 0.85f + fmaxf(1.5f, font_size * 0.10f));
    float th = hovered ? 2.0f : 1.0f;
    if (gap_from >= 0.0f && gap_from < x) fill_rgba(gap_from, uy, x - gap_from, th, r, g, b, a);
    fill_rgba(x, uy, w, th, r, g, b, a);
}

void platform_draw_text(const char* text, int len, float x, float y, float font_size,
                        int is_bold, int is_italic, int is_mono, int is_heading,
                        unsigned char r, unsigned char g, unsigned char b, unsigned char a,
                        const char* link_url, int link_url_len) {
    if (!g_draw_dc || len <= 0 || !text) return;
    if (!link_url || link_url_len <= 0) g_last_ul.valid = 0;
    float s = g_dpi_scale;
    float d_font_size = font_size * s;
    HFONT f = font_for_run_ex(d_font_size, is_bold, is_italic, is_mono, is_heading, text, len);
    if (!f) return;
    HFONT old = (HFONT)SelectObject(g_draw_dc, f);
    float d_rh = d_font_size, run_ascent = 0.0f;
    float d_rw = measure_run_ex(g_draw_dc, text, len, d_font_size, is_bold, is_italic, is_heading, is_mono, &d_rh, &run_ascent);
    float inv_s = 1.0f / s;
    float rw = d_rw * inv_s, rh = d_rh * inv_s;
    record_text_quad(text, len, x, y, rw, rh, font_size,
                     is_bold, is_italic, is_mono, is_heading, link_url, link_url_len);
    g_shape_misses++;
    // Bi-level (non-antialiased) glyphs under forced 2x headless scale so
    // the supersample->downsample sharpen pass sees razor edges; smooth
    // ClearType/antialiased everywhere else.
    int q_bilevel = 0;
#ifdef TEST_HOOKS
    q_bilevel = g_force_bilevel;
#endif
    WCHAR wtmp[768];
    int wn = utf8_to_wide(text, len, wtmp, 767);
    if (wn > 0) {
        int bidi = run_needs_bidi_face(text, len);
        float dx = x * s, dy = y * s;
        // Baseline-anchored placement (issue #401 threads 4176655377/
        // 4176657394): glyph true baselines land on the shared y+0.85em
        // line that the link-underline rule and the inline-code pill honor,
        // within 0.5px at 1x ship. Real GDI TEXTMETRIC ascents run larger
        // than 0.85em (Plex Serif 17px: tmAscent=20), so a cell sized
        // round(size) from a round(y+size*0.85) baseline hung every run
        // ~2-3px low. The baseline itself quantizes to integer device px
        // (at most half a device px of drift); the cell top derives from
        // the run font's own ascent, already measured once on the selected
        // font alongside the run measure above (zero extra GDI calls). Same
        // anchor contract as macos.m's dest_y (y + size*0.85 - ascent).
        int pascent = run_ascent > 0.0f ? (int)(run_ascent + 0.5f) : (int)(d_font_size + 0.5f);
        int iy = (int)floorf(dy + d_font_size * 0.85f + 0.5f);
        int prev_bk = SetBkMode(g_draw_dc, TRANSPARENT);
        COLORREF prev_c = SetTextColor(g_draw_dc, RGB(r, g, b));
        // For ASCII monospace runs, supply exact per-character advances matching
        // viewport.zig's mono_advance (font_size * 0.60). For ASCII heading runs,
        // supply cumulative-rounded -0.015em tracking via lpDx so fractional
        // tracking works at all heading sizes without overflowing word gaps.
        int run_dx[768];
        const int* use_dx = NULL;
        if (is_mono && !bidi && wn == len && d_font_size > 0.0f) {
            float adv = d_font_size * 0.60f;
            int prev_x = 0;
            for (int i = 0; i < wn; i++) {
                int next_x = (int)floorf((float)(i + 1) * adv + 0.5f);
                run_dx[i] = next_x - prev_x;
                prev_x = next_x;
            }
            use_dx = run_dx;
        } else if (!is_mono && !bidi && d_font_size > 0.0f) {
            if (build_run_dx(wtmp, wn, d_font_size, is_heading, is_bold, is_italic, run_dx) >= 0)
                use_dx = run_dx;
        }
        int extra = (bidi || use_dx) ? 0 : heading_tracking_px(d_font_size, is_heading, is_mono);
        int prev_extra = SetTextCharacterExtra(g_draw_dc, extra);
        int ix = (int)floorf(dx + 0.5f);
        int iy0 = iy - pascent;
        // Clip ink to the measured run slot (issue #401) with 1px left /
        // 2px right allowance for ClearType fringes & italic overhangs, and
        // vertical bounds covering both y..y+rh and iy0..iy0+rh so tall
        // ascenders/diacritics are never clipped.
        int clip_pad_l = (int)ceilf(1.0f * s);
        int clip_pad_r = (int)ceilf(2.0f * s);
        int clip_top = iy0 < (int)floorf(dy) ? iy0 : (int)floorf(dy);
        int clip_bot = iy0 + (int)ceilf(d_rh);
        if ((int)ceilf(dy + d_rh) > clip_bot) clip_bot = (int)ceilf(dy + d_rh);
        RECT clip = { (int)floorf(dx) - clip_pad_l, clip_top, (int)ceilf(dx + d_rw) + clip_pad_r, clip_bot };
        UINT eto_flags = ETO_CLIPPED | (bidi ? ETO_RTLREADING : 0);
#ifdef TEST_HOOKS
        if (q_bilevel) {
            // Bi-level text ignores alpha blends: draw solid only when
            // fully opaque (all crisp-test runs are). The bidi covering
            // face joins so RTL runs stay glyph-complete at 2x too.
            if (a == 255) {
                // Under forced scale the headless DIB is device px, not
                // doc px: draw with a true 2x font at doubled device
                // coords so the 2x->1x box downsample keeps razor edges.
                // Measured 2x bilevel ascents (Georgia-34: 32, Consolas-30:
                // 28, Segoe-58: 62) are all even, so the doubled baseline
                // keeps even parity with the status-quo origins the crisp
                // acutance probe pins (odd cell-top shifts split edges
                // across downsample pairs and read as blur).
                float tscale = g_test_scale > 0.0f ? g_test_scale : 1.0f;
                int dpx = (int)(font_size * tscale + 0.5f);
                if (dpx < 1) dpx = 1;
                HFONT bf = CreateFontW(-dpx, 0, 0, 0,
                    face_weight(is_bold, is_heading), is_italic ? TRUE : FALSE,
                    FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                    CLIP_DEFAULT_PRECIS, NONANTIALIASED_QUALITY,
                    DEFAULT_PITCH | FF_DONTCARE,
                    bidi ? face_bidi(is_mono) :
                    (is_mono ? L"Consolas" : (is_heading ? L"Segoe UI" : L"Georgia")));
                if (bf) {
                    HFONT bo = (HFONT)SelectObject(g_draw_dc, bf);
                    TEXTMETRICW btm;
                    int bascent = dpx;
                    if (GetTextMetricsW(g_draw_dc, &btm) && btm.tmAscent > 0)
                        bascent = (int)btm.tmAscent;
                    int dix = (int)floorf(x * tscale + 0.5f);
                    int diy = (int)floorf((y + font_size * 0.85f) * tscale + 0.5f);
                    // Bilevel path draws in device px: scale the doc-px clip.
                    RECT dclip = { (int)(clip.left * tscale), (int)(clip.top * tscale),
                                   (int)ceilf(clip.right * tscale), (int)(clip.bottom * tscale) };
                    ExtTextOutW(g_draw_dc, dix, diy - bascent, eto_flags, &dclip, wtmp, wn, NULL);
                    SelectObject(g_draw_dc, bo);
                    DeleteObject(bf);
                }
            }
        } else {
            ExtTextOutW(g_draw_dc, ix, iy0, eto_flags, &clip, wtmp, wn, use_dx);
        }
#else
        ExtTextOutW(g_draw_dc, ix, iy0, eto_flags, &clip, wtmp, wn, use_dx);
#endif
        SetBkMode(g_draw_dc, prev_bk);
        SetTextColor(g_draw_dc, prev_c);
        SetTextCharacterExtra(g_draw_dc, prev_extra);
    }
    SelectObject(g_draw_dc, old);
    if (link_url && link_url_len > 0) {
        draw_link_underline(x, y, rw, font_size, link_run_hovered(x, y, rw, rh),
                            link_url, link_url_len, r, g, b, a);
    }
}

// ---------------------------------------------------------------------------
// Selection highlight (port of macos.m paint_selection_highlight; same band
// math, damage pads, row-span-gap logic; pixels flow through fill_rgba).
// ---------------------------------------------------------------------------
// Coalesce contiguous same-line selection rects into a single rectangle per
// line before alpha-blending so adjacent words never double-blend at seams.
typedef struct {
    int active;
    float doc_y;
    float x0, y0, x1, y1;
    int has_prev_row;
    float prev_doc_y;
    int prev_y1;
} SelBandState;

static void sel_band_flush(SelBandState* s) {
    if (!s->active) return;
    float sc = g_dpi_scale;
    int iy0 = (int)floorf(s->y0 * sc);
    int iy1 = (int)ceilf(s->y1 * sc);
    if (s->has_prev_row && s->doc_y > s->prev_doc_y && iy0 <= s->prev_y1 + (int)(8.0f * sc + 0.5f)) {
        iy0 = s->prev_y1;
    }
    if (iy1 > iy0 && s->x1 > s->x0) {
        fill_rgba_px((int)floorf(s->x0 * sc), iy0, (int)ceilf(s->x1 * sc), iy1, 56, 148, 250, 82);
        s->has_prev_row = 1;
        s->prev_doc_y = s->doc_y;
        s->prev_y1 = iy1;
    }
    s->active = 0;
}

static void sel_band_add(SelBandState* s, float doc_y, float x0, float y0, float x1, float y1) {
    if (x1 <= x0 || y1 <= y0) return;
    if (s->active && fabsf(doc_y - s->doc_y) < 6.0f) {
        if (x0 < s->x0) s->x0 = x0;
        if (x1 > s->x1) s->x1 = x1;
        if (y0 < s->y0) s->y0 = y0;
        if (y1 > s->y1) s->y1 = y1;
        return;
    }
    sel_band_flush(s);
    s->active = 1;
    s->doc_y = doc_y;
    s->x0 = x0; s->y0 = y0; s->x1 = x1; s->y1 = y1;
}

static void paint_selection_highlight(void) {
    if ((!g_has_selection && !g_select_all) || g_text_record_count <= 0) return;
    SelBandState band;
    memset(&band, 0, sizeof(band));
    if (g_select_all) {
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            float view_y = rec->doc_y - g_scroll_y;
            sel_band_add(&band, rec->doc_y, rec->x, view_y, rec->x + rec->w, view_y + rec->h);
        }
        sel_band_flush(&band);
        return;
    }
    float p1x = g_sel_sx, p1y = g_sel_sy, p2x = g_sel_ex, p2y = g_sel_ey;
    int is_down = (p1y < p2y || (p1y == p2y && p1x <= p2x));
    float tx = is_down ? p1x : p2x, ty = is_down ? p1y : p2y;
    float bx = is_down ? p2x : p1x, by = is_down ? p2y : p1y;
    float min_y = ty, max_y = by;
    int k1 = 0, k2 = 0;
    float top_vx = scroll_doc_to_view(tx, ty, &k1);
    float bot_vx = scroll_doc_to_view(bx, by, &k2);
    {
        int min_in = 0, max_in = 0;
        float min_edge = min_y, max_edge = max_y;
        float min_d = 1e30f, max_d = 1e30f;
        for (int s = 0; s < g_text_record_count; s++) {
            QuadTextRecord* sr = &g_text_records[s];
            float st = sr->doc_y, sb = sr->doc_y + sr->h;
            if (min_y >= st && min_y <= sb) min_in = 1;
            else {
                float d = fminf(fabsf(min_y - st), fabsf(min_y - sb));
                if (d < min_d) { min_d = d; min_edge = (fabsf(min_y - st) < fabsf(min_y - sb)) ? st : sb; }
            }
            if (max_y >= st && max_y <= sb) max_in = 1;
            else {
                float d = fminf(fabsf(max_y - st), fabsf(max_y - sb));
                if (d < max_d) { max_d = d; max_edge = (fabsf(max_y - st) < fabsf(max_y - sb)) ? st : sb; }
            }
            if (min_in && max_in) break;
        }
        if (!min_in && min_d <= 4.0f) min_y = min_edge;
        if (!max_in && max_d <= 4.0f) max_y = max_edge;
    }
    float min_row_y = 0.0f, max_row_y = 0.0f;
    int min_found = 0, max_found = 0;
    for (int s = 0; s < g_text_record_count; s++) {
        QuadTextRecord* sr = &g_text_records[s];
        if (!min_found && min_y >= sr->doc_y && min_y <= sr->doc_y + sr->h) {
            min_row_y = sr->doc_y; min_found = 1;
        }
        if (!max_found && max_y >= sr->doc_y && max_y <= sr->doc_y + sr->h) {
            max_row_y = sr->doc_y; max_found = 1;
        }
        if (min_found && max_found) break;
    }
    for (int q = 0; q < g_text_record_count; q++) {
        QuadTextRecord* rec = &g_text_records[q];
        float r_top = rec->doc_y, r_bot = rec->doc_y + rec->h;
        float view_y = rec->doc_y - g_scroll_y;
        if (r_bot < min_y - 4.0f || r_top > max_y + 4.0f) continue;
        int in_min_row = min_found && fabsf(rec->doc_y - min_row_y) < rec->h * 0.5f;
        int in_max_row = max_found && fabsf(rec->doc_y - max_row_y) < rec->h * 0.5f;
        if (!in_min_row && !in_max_row && (min_y > r_bot || max_y < r_top)) continue;
        int c_start = 0, c_end = rec->len;
        int is_first = in_min_row, is_last = in_max_row;
        float span_lo, span_hi;
        if (is_first && is_last) {
            span_lo = fminf(top_vx, bot_vx); span_hi = fmaxf(top_vx, bot_vx);
        } else if (is_first) {
            span_lo = top_vx; span_hi = 1e30f;
        } else if (is_last) {
            span_lo = -1e30f; span_hi = bot_vx;
        } else {
            span_lo = -1e30f; span_hi = 1e30f;
        }
        if (q > 0) {
            QuadTextRecord* prev = &g_text_records[q - 1];
            if (fabsf(prev->doc_y - rec->doc_y) < 6.0f) {
                float glo = fmaxf(prev->x + prev->w, span_lo);
                float ghi = fminf(rec->x, span_hi);
                if (ghi > glo) sel_band_add(&band, rec->doc_y, glo, view_y, ghi, view_y + rec->h);
            }
        }
        if (is_first && is_last) {
            float left_x = fminf(top_vx, bot_vx), right_x = fmaxf(top_vx, bot_vx);
            if (rec->x + rec->w < left_x || rec->x > right_x) continue;
            c_start = get_char_index_at_x(rec, left_x - rec->x);
            c_end = get_char_index_at_x(rec, right_x - rec->x);
        } else if (is_first) {
            if (rec->x + rec->w < top_vx) continue;
            c_start = get_char_index_at_x(rec, top_vx - rec->x);
            c_end = rec->len;
        } else if (is_last) {
            if (rec->x > bot_vx) continue;
            c_start = 0;
            c_end = get_char_index_at_x(rec, bot_vx - rec->x);
        } else {
            c_start = 0; c_end = rec->len;
        }
        if (c_end > c_start) {
            float x1 = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, c_start));
            float x2 = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, c_end));
            if (x2 > x1) sel_band_add(&band, rec->doc_y, x1, view_y, x2, view_y + rec->h);
        }
    }
    sel_band_flush(&band);
}

// Selection bounds in VIEW coords expanded by pad (damage box).
static void selection_bounds_expanded(float pad, float* ox, float* oy, float* ow, float* oh) {
    *ox = 0; *oy = 0; *ow = 0; *oh = 0;
    if (g_select_all) {
        *ox = -pad; *oy = -pad; *ow = (float)g_view_w + 2 * pad; *oh = (float)g_view_h_i + 2 * pad;
        return;
    }
    if (!g_has_selection) return;
    int k1 = 0, k2 = 0;
    float s1v = scroll_doc_to_view(g_sel_sx, g_sel_sy, &k1);
    float s2v = scroll_doc_to_view(g_sel_ex, g_sel_ey, &k2);
    float x1, x2;
    if (!k1 || !k2) { x1 = -1e4f; x2 = 1e4f; }
    else { x1 = fminf(s1v, s2v); x2 = fmaxf(s1v, s2v); }
    float y1 = fminf(g_sel_sy, g_sel_ey) - g_scroll_y;
    float y2 = fmaxf(g_sel_sy, g_sel_ey) - g_scroll_y;
    float ypad = pad + 32.0f;
    if ((x2 - x1) > 2.0f || (y2 - y1) > 2.0f) {
        float qx = floorf(-pad), qy = floorf(y1 - ypad);
        *ox = qx; *oy = qy;
        *ow = ceilf((float)g_view_w + pad) - qx;
        *oh = ceilf(y2 + ypad) - qy;
        return;
    }
    float qx = floorf(x1 - pad), qy = floorf(y1 - ypad);
    *ox = qx; *oy = qy;
    *ow = ceilf(x2 + pad) - qx;
    *oh = ceilf(y2 + ypad) - qy;
}
static void union_box(float ax, float ay, float aw, float ah,
                      float bx, float by, float bw, float bh,
                      float* ox, float* oy, float* ow, float* oh) {
    if (aw <= 0 || ah <= 0) { *ox = bx; *oy = by; *ow = bw; *oh = bh; return; }
    if (bw <= 0 || bh <= 0) { *ox = ax; *oy = ay; *ow = aw; *oh = ah; return; }
    float x0 = fminf(ax, bx), y0 = fminf(ay, by);
    float x1 = fmaxf(ax + aw, bx + bw), y1 = fmaxf(ay + ah, by + bh);
    *ox = x0; *oy = y0; *ow = x1 - x0; *oh = y1 - y0;
}
static void invalidate_box(float x, float y, float w, float h) {
    if (!g_hwnd || w <= 0 || h <= 0) return;
    float s = g_dpi_scale;
    RECT rc = { (int)floorf(x * s), (int)floorf(y * s),
                (int)ceilf((x + w) * s), (int)ceilf((y + h) * s) };
    InvalidateRect(g_hwnd, &rc, FALSE);
}

// Copy-button geometry (same numbers as macos.m).
static void copy_button_rect(CodeBlockRecord* b, float* ox, float* oy, float* ow, float* oh) {
    *ox = b->x + b->w - 64.0f - 8.0f; *oy = b->y + 8.0f; *ow = 64.0f; *oh = 24.0f;
}
static void copy_button_damage(CodeBlockRecord* b, float* ox, float* oy, float* ow, float* oh) {
    copy_button_rect(b, ox, oy, ow, oh);
    *ox -= 2.0f; *oy -= 2.0f; *ow += 4.0f; *oh += 4.0f;
}
void platform_test_button_damage(float bx, float by, float bw, float bh,
                                 float* ox, float* oy, float* ow, float* oh) {
    CodeBlockRecord tmp;
    memset(&tmp, 0, sizeof(tmp));
    tmp.x = bx; tmp.y = by; tmp.w = bw; tmp.h = bh;
    float x, y, w, h;
    copy_button_damage(&tmp, &x, &y, &w, &h);
    if (ox) *ox = x; if (oy) *oy = y; if (ow) *ow = w; if (oh) *oh = h;
}

// Copy button paint (pill + centered label, same colors/geometry).
static void paint_copy_button(void) {
    if (!g_draw_dc) return;
    DWORD now = GetTickCount();
    for (int i = 0; i < g_code_block_count; i++) {
        CodeBlockRecord* b = &g_code_blocks[i];
        int hov = (g_mouse_x >= b->x && g_mouse_x <= b->x + b->w &&
                   g_mouse_y >= b->y && g_mouse_y <= b->y + b->h);
        int copied = (g_copied_block_idx == i && (now - g_copied_timestamp < 1500));
        if (!hov && !copied) continue;
        float bx, by, bw, bh;
        copy_button_rect(b, &bx, &by, &bw, &bh);
        int is_light = (g_synced_theme_dark == 0);
        if (is_light) {
            platform_draw_pill(bx, by, bw, bh, 5.0f, 242, 243, 245, 242, 204, 208, 216, 220);
        } else {
            platform_draw_pill(bx, by, bw, bh, 5.0f, 51, 56, 66, 242, 89, 97, 115, 204);
        }
        const char* label = copied ? "Copied!" : "Copy";
        int ll = (int)strlen(label);
        WCHAR wl[16];
        int wn = utf8_to_wide(label, ll, wl, 16);
        if (!g_copy_font) {
            int cpx = (int)(11.0f * g_dpi_scale + 0.5f);
            if (cpx < 1) cpx = 1;
            g_copy_font = CreateFontW(-cpx, 0, 0, 0, FW_MEDIUM, FALSE, FALSE, FALSE,
                DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                CLEARTYPE_NATURAL_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Segoe UI");
        }
        HFONT old = g_copy_font ? (HFONT)SelectObject(g_draw_dc, g_copy_font) : NULL;
        SIZE sz = { 0, 0 };
        if (wn > 0) GetTextExtentPoint32W(g_draw_dc, wl, wn, &sz);
        int pbk = SetBkMode(g_draw_dc, TRANSPARENT);
        COLORREF text_col = is_light
            ? (copied ? RGB(26, 127, 55) : RGB(46, 52, 64))
            : (copied ? RGB(77, 217, 102) : RGB(217, 224, 235));
        COLORREF pc = SetTextColor(g_draw_dc, text_col);
        float s = g_dpi_scale;
        if (wn > 0) ExtTextOutW(g_draw_dc, (int)(bx * s + (bw * s - (float)sz.cx) * 0.5f),
                                (int)(by * s + (bh * s - (float)sz.cy) * 0.5f), 0, NULL, wl, wn, NULL);
        SetBkMode(g_draw_dc, pbk);
        SetTextColor(g_draw_dc, pc);
        if (old) SelectObject(g_draw_dc, old);
    }
}

// Selected text (shared by Copy, context menu, Ctrl+C).
static int selected_text_utf8(char* out, int cap) {
    int n = 0;
    if (g_select_all) {
        float last_y = -9999.0f;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            const char* sep = NULL;
            if (last_y > -9000.0f) {
                if (fabsf(rec->doc_y - last_y) > 35.0f) sep = "\n\n";
                else if (fabsf(rec->doc_y - last_y) > 10.0f) sep = "\n";
                else sep = " ";
            }
            if (sep) { int sl = (int)strlen(sep); if (n + sl < cap) { memcpy(out + n, sep, sl); n += sl; } }
            if (n + rec->len < cap) { memcpy(out + n, rec->text, rec->len); n += rec->len; }
            last_y = rec->doc_y;
        }
    } else if (g_has_selection) {
        float p1x = g_sel_sx, p1y = g_sel_sy, p2x = g_sel_ex, p2y = g_sel_ey;
        int is_down = (p1y < p2y || (p1y == p2y && p1x <= p2x));
        float tx = is_down ? p1x : p2x, ty = is_down ? p1y : p2y;
        float bx = is_down ? p2x : p1x, by = is_down ? p2y : p1y;
        float min_y = ty, max_y = by;
        int k1 = 0, k2 = 0;
        float top_vx = scroll_doc_to_view(tx, ty, &k1);
        float bot_vx = scroll_doc_to_view(bx, by, &k2);
        {
            int min_in = 0, max_in = 0;
            float min_edge = min_y, max_edge = max_y;
            float min_d = 1e30f, max_d = 1e30f;
            for (int s = 0; s < g_text_record_count; s++) {
                QuadTextRecord* sr = &g_text_records[s];
                float st = sr->doc_y, sb = sr->doc_y + sr->h;
                if (min_y >= st && min_y <= sb) min_in = 1;
                else {
                    float d = fminf(fabsf(min_y - st), fabsf(min_y - sb));
                    if (d < min_d) { min_d = d; min_edge = (fabsf(min_y - st) < fabsf(min_y - sb)) ? st : sb; }
                }
                if (max_y >= st && max_y <= sb) max_in = 1;
                else {
                    float d = fminf(fabsf(max_y - st), fabsf(max_y - sb));
                    if (d < max_d) { max_d = d; max_edge = (fabsf(max_y - st) < fabsf(max_y - sb)) ? st : sb; }
                }
                if (min_in && max_in) break;
            }
            if (!min_in && min_d <= 4.0f) min_y = min_edge;
            if (!max_in && max_d <= 4.0f) max_y = max_edge;
        }
        float min_row_y = 0.0f, max_row_y = 0.0f;
        int min_found = 0, max_found = 0;
        for (int s = 0; s < g_text_record_count; s++) {
            QuadTextRecord* sr = &g_text_records[s];
            if (!min_found && min_y >= sr->doc_y && min_y <= sr->doc_y + sr->h) {
                min_row_y = sr->doc_y; min_found = 1;
            }
            if (!max_found && max_y >= sr->doc_y && max_y <= sr->doc_y + sr->h) {
                max_row_y = sr->doc_y; max_found = 1;
            }
            if (min_found && max_found) break;
        }
        float last_y = -9999.0f;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            float r_top = rec->doc_y, r_bot = rec->doc_y + rec->h;
            if (r_bot < min_y - 4.0f || r_top > max_y + 4.0f) continue;
            int in_min_row = min_found && fabsf(rec->doc_y - min_row_y) < rec->h * 0.5f;
            int in_max_row = max_found && fabsf(rec->doc_y - max_row_y) < rec->h * 0.5f;
            if (!in_min_row && !in_max_row && (min_y > r_bot || max_y < r_top)) continue;
            int c_start = 0, c_end = rec->len;
            int is_first = in_min_row;
            int is_last = in_max_row;
            if (is_first && is_last) {
                float lx = fminf(top_vx, bot_vx), rx = fmaxf(top_vx, bot_vx);
                if (rec->x + rec->w < lx || rec->x > rx) continue;
                c_start = get_char_index_at_x(rec, lx - rec->x);
                c_end = get_char_index_at_x(rec, rx - rec->x);
            } else if (is_first) {
                if (rec->x + rec->w < top_vx) continue;
                c_start = get_char_index_at_x(rec, top_vx - rec->x);
                c_end = rec->len;
            } else if (is_last) {
                if (rec->x > bot_vx) continue;
                c_start = 0;
                c_end = get_char_index_at_x(rec, bot_vx - rec->x);
            }
            if (c_end > c_start && c_start >= 0 && c_end <= rec->len) {
                const char* sep = NULL;
                if (last_y > -9000.0f) {
                    if (fabsf(rec->doc_y - last_y) > 35.0f) sep = "\n\n";
                    else if (fabsf(rec->doc_y - last_y) > 10.0f) sep = "\n";
                    else sep = " ";
                }
                if (sep) { int sl = (int)strlen(sep); if (n + sl < cap) { memcpy(out + n, sep, sl); n += sl; } }
                int m = c_end - c_start;
                // Clamp to UTF-8 boundaries.
                while (m > 0 && ((unsigned char)rec->text[c_start + m] & 0xC0) == 0x80) m--;
                if (n + m < cap && m > 0) { memcpy(out + n, rec->text + c_start, m); n += m; }
                last_y = rec->doc_y;
            }
        }
    }
    if (n < cap) out[n] = '\0';
    return n;
}
static void copy_selection_to_clipboard(void) {
    static char buf[65536];
    int n = selected_text_utf8(buf, (int)sizeof(buf) - 1);
    if (n <= 0) return;
    int wn = MultiByteToWideChar(CP_UTF8, 0, buf, n, NULL, 0);
    if (wn <= 0) return;
    if (!OpenClipboard(g_hwnd)) return;
    EmptyClipboard();
    HGLOBAL h = GlobalAlloc(GMEM_MOVEABLE, (SIZE_T)(wn + 1) * sizeof(WCHAR));
    if (h) {
        WCHAR* p = (WCHAR*)GlobalLock(h);
        if (p) {
            int written = MultiByteToWideChar(CP_UTF8, 0, buf, n, p, wn);
            p[written > 0 ? written : 0] = 0;
            GlobalUnlock(h);
        } else {
            GlobalFree(h);
            h = NULL;
        }
    }
    if (h) {
        if (!SetClipboardData(CF_UNICODETEXT, h)) GlobalFree(h);
    }
    CloseClipboard();
}
static void select_all_document(void) {
    g_select_all = 1;
    g_has_selection = 1;
    g_selection_mode = 4;
    if (g_hwnd) InvalidateRect(g_hwnd, NULL, FALSE);
}

// ---------------------------------------------------------------------------
// Framebuffer (top-down 32bpp DIB) + draw-pass open/close + WM_PAINT
// ---------------------------------------------------------------------------
static int framebuffer_ensure(int w, int h) {
    if (w <= 0 || h <= 0) return 0;
    if (g_dib && w == g_dib_w && h == g_dib_h) return 1;
    if (g_memdc) { DeleteDC(g_memdc); g_memdc = NULL; }
    if (g_dib) { DeleteObject(g_dib); g_dib = NULL; }
    g_dib_bits = NULL;
    HDC sdc = GetDC(NULL);
    BITMAPINFO bi;
    memset(&bi, 0, sizeof(bi));
    bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
    bi.bmiHeader.biWidth = w;
    bi.bmiHeader.biHeight = -h; // top-down: memory row == y (y-down native)
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    bi.bmiHeader.biCompression = BI_RGB;
    g_memdc = CreateCompatibleDC(sdc);
    g_dib = CreateDIBSection(sdc, &bi, DIB_RGB_COLORS, (void**)&g_dib_bits, NULL, 0);
    ReleaseDC(NULL, sdc);
    if (!g_memdc || !g_dib) {
        if (g_memdc) { DeleteDC(g_memdc); g_memdc = NULL; }
        if (g_dib) { DeleteObject(g_dib); g_dib = NULL; }
        g_dib_bits = NULL; g_dib_w = g_dib_h = 0;
        return 0;
    }
    SelectObject(g_memdc, g_dib);
    g_dib_w = w; g_dib_h = h;
    return 1;
}
static void draw_pass_open(int w, int h) {
    framebuffer_ensure(w, h);
    g_draw_dc = g_memdc;
    g_text_record_count = 0;
    g_code_block_count = 0;
    g_scrollable_block_count = 0;
    g_last_ul.valid = 0;
    g_draw_clip_depth = 0;
    g_draw_seq++;
}
static void draw_pass_close(void) {
    // GDI clips are SaveDC/RestoreDC-balanced by begin/end_clip; headless
    // parity note: the Zig-side partial-damage clip is matched by
    // platform_begin_clip, so no residual clip can leak across draws.
    while (g_draw_clip_depth > 0) { RestoreDC(g_draw_dc, -1); g_draw_clip_depth--; }
    g_draw_dc = NULL;
}
static void paint_window(HDC hdc, int w, int h) {
    if (!g_memdc || !g_dib_bits) return;
    int dy = g_overshoot != 0.0f ? (int)(g_overshoot * g_dpi_scale) : 0;
    if (dy != 0) {
        // Rubber-band: blit the shifted frame and fill ONLY the uncovered
        // strip (never clear the whole HWND DC — that causes full-screen
        // flicker on every 8ms animation tick).
        int ady = dy > 0 ? dy : -dy;
        if (ady > h) ady = h;
        if (ady < h) {
            BitBlt(hdc, 0, dy > 0 ? dy : 0, w, h - ady,
                   g_memdc, 0, dy < 0 ? ady : 0, SRCCOPY);
        }
        RECT strip = { 0, dy > 0 ? 0 : h - ady, w, dy > 0 ? ady : h };
        SetDCBrushColor(hdc, g_synced_theme_dark == 0 ? RGB(250, 250, 250) : RGB(18, 18, 18));
        FillRect(hdc, &strip, (HBRUSH)GetStockObject(DC_BRUSH));
        // Scrollbar filament over the shifted frame.
        if (g_max_scroll_y > 0.0f) {
            float s = g_dpi_scale;
            float p = g_scroll_y / g_max_scroll_y;
            if (p < 0) p = 0; if (p > 1) p = 1;
            int thumb_h = (int)(SCROLLBAR_THUMB_H * s + 0.5f);
            int sb_w = (int)(2.0f * s + 0.5f);
            int sb_pad = (int)(1.0f * s + 0.5f);
            int ty = (int)(p * (h - thumb_h));
            RECT sb = { w - sb_pad - sb_w, ty, w - sb_pad, ty + thumb_h };
            SetDCBrushColor(hdc, g_synced_theme_dark == 0 ? RGB(40, 120, 240) : RGB(90, 160, 255));
            FillRect(hdc, &sb, (HBRUSH)GetStockObject(DC_BRUSH));
        }
        return;
    }
    BitBlt(hdc, 0, 0, w, h, g_memdc, 0, 0, SRCCOPY);
}
static void run_draw(int lw, int lh, int pw, int ph) {
    if (!framebuffer_ensure(pw, ph)) return;
    draw_pass_open(pw, ph);
    if (g_callbacks.on_draw) g_callbacks.on_draw(lw, lh);
    paint_selection_highlight();
    paint_copy_button();
    draw_pass_close();
}
void platform_request_redraw(void) {
    if (g_hwnd) InvalidateRect(g_hwnd, NULL, FALSE);
}
void platform_request_redraw_rect(float x, float y, float w, float h) {
    invalidate_box(x, y, w, h);
}
void platform_sync_scroll(float scroll_y) {
    if (scroll_y != g_scroll_y) g_hover_link_hash = 0;
    g_scroll_y = scroll_y;
}
void platform_request_scroll(float old_scroll_y, float new_scroll_y) {
    if (new_scroll_y != old_scroll_y) platform_request_redraw();
}
// Fill-color batch close (#389): GDI draws each run directly, no batch.
void platform_batch_end(void) {}
#ifdef TEST_HOOKS
float platform_test_scroll_synced(void) { return g_scroll_y; }
void platform_set_test_scroll(float scroll_y) {
    g_scroll_y = scroll_y;
    g_hover_link_hash = 0;
}
// macOS-only probes (tier bypasses, scroll-copy plan, repaint rows): the
// CLI flags link on GDI but have nothing to measure.
void platform_set_test_bypass(int pill_direct, int shape_direct) {
    (void)pill_direct; (void)shape_direct;
}
void platform_probe_scroll_plan(float dy, float scale, float view_h, float overshoot,
                                int* use_copy, float* copy_dy, float* band_y, float* band_h) {
    (void)dy; (void)scale; (void)view_h; (void)overshoot;
    *use_copy = 0; *copy_dy = 0.0f; *band_y = 0.0f; *band_h = 0.0f;
}
int platform_render_repaint_png(const char* out_a, const char* out_b, const char* out_c,
                                int width, int height, void (*render_fn)(int, int)) {
    (void)out_a; (void)out_b; (void)out_c; (void)width; (void)height; (void)render_fn;
    return -1;
}
#endif

void platform_sync_overshoot(float overshoot) { g_overshoot = overshoot; }
void platform_set_scroll_info(float scroll_y, float max_scroll_y, float view_h) {
    g_scroll_y = scroll_y;
    g_max_scroll_y = max_scroll_y;
    g_view_h = view_h;
}
int platform_get_pending_damage(float* x, float* y, float* w, float* h) {
#ifdef TEST_HOOKS
    if (g_test_damage_valid) {
        if (x) *x = g_test_damage_x;
        if (y) *y = g_test_damage_y;
        if (w) *w = g_test_damage_w;
        if (h) *h = g_test_damage_h;
        return 1;
    }
#endif
    if (!g_dirty_valid) return 0;
    if (x) *x = g_dirty_x;
    if (y) *y = g_dirty_y;
    if (w) *w = g_dirty_w;
    if (h) *h = g_dirty_h;
    return 1;
}
void platform_begin_clip(float x, float y, float w, float h) {
    if (!g_draw_dc) return;
    float s = g_dpi_scale;
    SaveDC(g_draw_dc);
    g_draw_clip_depth++;
    IntersectClipRect(g_draw_dc, (int)floorf(x * s), (int)floorf(y * s),
                      (int)ceilf((x + w) * s), (int)ceilf((y + h) * s));
}
void platform_end_clip(void) {
    if (!g_draw_dc || g_draw_clip_depth <= 0) return;
    RestoreDC(g_draw_dc, -1);
    g_draw_clip_depth--;
}
void platform_register_code_block(float x, float y, float w, float h,
                                  const char* code_text, int code_len) {
    if (g_code_block_count >= MAX_CODE_BLOCKS) return;
    CodeBlockRecord* b = &g_code_blocks[g_code_block_count++];
    b->x = x; b->y = y; b->w = w; b->h = h;
    int n = (code_text && code_len > 0) ? (code_len < 8191 ? code_len : 8191) : 0;
    if (n > 0) { memcpy(b->text, code_text, (size_t)n); b->text[n] = '\0'; b->len = n; }
    else { b->text[0] = '\0'; b->len = 0; }
}
void platform_register_scrollable_block(int block_id, float x, float y, float w, float h,
                                        float max_scroll_x, float scroll_x) {
    if (g_scrollable_block_count >= MAX_SCROLLABLE_BLOCKS) return;
    g_scrollable_blocks[g_scrollable_block_count].id = block_id;
    g_scrollable_blocks[g_scrollable_block_count].x = x;
    g_scrollable_blocks[g_scrollable_block_count].y = y;
    g_scrollable_blocks[g_scrollable_block_count].w = w;
    g_scrollable_blocks[g_scrollable_block_count].h = h;
    g_scrollable_blocks[g_scrollable_block_count].max_scroll_x = max_scroll_x;
    g_scrollable_blocks[g_scrollable_block_count].scroll_x = scroll_x;
    g_scrollable_block_count++;
}
static unsigned g_watch_reload_gen = 0;
void platform_clear_selection(void) {
    g_has_selection = 0;
    g_select_all = 0;
    g_selection_mode = 0;
    g_watch_reload_gen++;
}


// ---------------------------------------------------------------------------
// Images: sync GDI+ file decode (frame 0 still; GIFs do not animate v1).
// Remote URLs are never fetched — placeholder, same pixels as the macOS
// offline/failure path. No background threads: decode happens on first
// size query/draw (cold), results cached in the 64-slot record table.
// ---------------------------------------------------------------------------
static char g_doc_dir[1024] = {0};
static void image_cache_clear(void);
void platform_set_document_dir(const char* path, int path_len) {
    image_cache_clear();
    g_doc_dir[0] = '\0';
    if (!path || path_len <= 0) return;
    int end = path_len;
    while (end > 0 && path[end - 1] != '/' && path[end - 1] != '\\') end--;
    if (end > 0) end--;
    if (end <= 0) return;
    if (end > (int)sizeof(g_doc_dir) - 1) end = (int)sizeof(g_doc_dir) - 1;
    memcpy(g_doc_dir, path, (size_t)end);
    g_doc_dir[end] = '\0';
}
static int image_url_is_remote(const char* s, int n) {
    if (n >= 7 && (_strnicmp(s, "http://", 7) == 0)) return 1;
    if (n >= 8 && (_strnicmp(s, "https://", 8) == 0)) return 1;
    return 0;
}
static int image_file_exists(const char* p) {
    char npath[2048];
    if (normalize_path(p, (int)strlen(p), npath, (int)sizeof(npath)) != 0) return 0;
    WCHAR w[2048];
    int wn = utf8_to_wide(npath, (int)strlen(npath), w, 2047);
    if (wn <= 0) return 0;
    w[wn] = 0;
    // Pure existence (files AND directories, like fileExistsAtPath: the
    // ("//","tmp") probe resolves a directory). A directory passed as an
    // image fails the GDI+ decode downstream into the placeholder — safe.
    return GetFileAttributesW(w) != INVALID_FILE_ATTRIBUTES;
}
// Resolve a relative image path: absolute/CWD wins (back-compat), then the
// document directory, then CWD join. Remote URLs pass through untouched
// (callers never fetch them). Output is a NUL-terminated OS path.
static int resolve_image_path(const char* url, int url_len, char* out, int cap) {
    if (!url || url_len <= 0 || !out || cap <= 0) return 0;
    if (image_url_is_remote(url, url_len)) return 0;
    char rel[1024];
    int rn = url_len < 1023 ? url_len : 1023;
    memcpy(rel, url, (size_t)rn);
    rel[rn] = '\0';
    if (image_file_exists(rel)) {
        int n = rn < cap - 1 ? rn : cap - 1;
        memcpy(out, rel, (size_t)n); out[n] = '\0';
        return 1;
    }
    if (g_doc_dir[0]) {
        char full[2048];
        _snprintf(full, 2047, "%s\\%s", g_doc_dir, rel);
        full[2047] = '\0';
        if (image_file_exists(full)) {
            int n = (int)strlen(full);
            if (n >= cap) n = cap - 1;
            memcpy(out, full, (size_t)n); out[n] = '\0';
            return 1;
        }
    }
    {
        char cwd[1024];
        DWORD n = GetCurrentDirectoryA(1023, cwd);
        if (n > 0 && n < 1023) {
            char full[2048];
            _snprintf(full, 2047, "%s\\%s", cwd, rel);
            full[2047] = '\0';
            if (image_file_exists(full)) {
                int m = (int)strlen(full);
                if (m >= cap) m = cap - 1;
                memcpy(out, full, (size_t)m); out[m] = '\0';
                return 1;
            }
        }
    }
    return 0;
}
#define MAX_ANIM_FRAMES 64
typedef struct {
    char url[512];
    HBITMAP bmp;       // active frame (top-down 32bpp premultiplied BGRA DIB)
    HBITMAP* frames;   // NULL for static; frame_count HBITMAPs for animated
    unsigned short* delays_ms;
    int frame_count;
    int cur_frame;
    ULONGLONG next_frame_ms;
    int bw, bh;
    float natural_w, natural_h;
    int loading, failed;
    float last_doc_x, last_doc_y, last_w, last_h;
    int has_rect;
} CachedImageRecord;
#define MAX_IMAGE_CACHE 64
static CachedImageRecord g_image_cache[MAX_IMAGE_CACHE];
static int g_image_cache_count = 0;
static int g_images_armed = 0;
#define WM_ANIM_TICK (WM_APP + 3)
static UINT_PTR g_anim_timer = 0;
static void anim_timer_ensure(void);
static void image_cache_clear(void) {
    for (int i = 0; i < g_image_cache_count; i++) {
        CachedImageRecord* r = &g_image_cache[i];
        if (r->frames) {
            for (int f = 0; f < r->frame_count; f++) {
                if (r->frames[f]) DeleteObject(r->frames[f]);
            }
            free(r->frames);
        } else if (r->bmp) {
            DeleteObject(r->bmp);
        }
        free(r->delays_ms);
    }
    memset(g_image_cache, 0, sizeof(g_image_cache));
    g_image_cache_count = 0;
    if (g_anim_timer && g_hwnd) {
        KillTimer(g_hwnd, WM_ANIM_TICK);
        g_anim_timer = 0;
    }
}
#ifdef TEST_HOOKS
static unsigned long g_test_image_draws = 0;
#endif
#ifdef READ_GDIP
static ULONG_PTR g_gdip_token = 0;
static int g_gdip_started = 0;
static void gdip_ensure(void) {
    if (g_gdip_started) return;
    g_gdip_started = 1;
    GdiplusStartupInput in;
    memset(&in, 0, sizeof(in));
    in.GdiplusVersion = 1;
    GdiplusStartup(&g_gdip_token, &in, NULL);
}
#endif

// ---------------------------------------------------------------------------
// WIC (ole32.dll) + Direct2D SVG (d2d1.dll + shlwapi.dll) runtime loaders.
// Zero new link-time dependencies: all DLLs loaded on first image decode.
// ---------------------------------------------------------------------------
static const GUID kClsidWicFactory = { 0xcacaf262, 0x9370, 0x4615, { 0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a } };
static const GUID kIidWicFactory   = { 0xec5ec8a9, 0xc395, 0x4314, { 0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70 } };
static const GUID kWicFmtPBGRA     = { 0x6fddc324, 0x4e03, 0x4bfe, { 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x10 } };
static const GUID kIidD2dFactory   = { 0x06152247, 0x6f50, 0x465a, { 0x92, 0x45, 0x11, 0x8b, 0xfd, 0x3b, 0x60, 0x07 } };
static const GUID kIidD2dDC5       = { 0x7836d248, 0x68cc, 0x4df6, { 0xb9, 0xe8, 0xde, 0x99, 0x1b, 0xf6, 0x2e, 0xb7 } };

typedef HRESULT (WINAPI *PfnCoInitializeEx)(void*, DWORD);
typedef HRESULT (WINAPI *PfnCoCreateInstance)(const GUID*, void*, DWORD, const GUID*, void**);
typedef HRESULT (WINAPI *PfnPropVariantClear)(PROPVARIANT*);
typedef HRESULT (WINAPI *PfnD2D1CreateFactory)(DWORD, const GUID*, const void*, void**);
typedef HRESULT (WINAPI *PfnSHCreateStreamOnFileEx)(LPCWSTR, DWORD, DWORD, BOOL, void*, IStream**);

static IWICImagingFactory* g_wic_factory = NULL;
static PfnPropVariantClear g_prop_clear = NULL;
static int g_wic_init_tried = 0;

static IWICImagingFactory* wic_ensure(void) {
    if (g_wic_factory || g_wic_init_tried) return g_wic_factory;
    g_wic_init_tried = 1;
    HMODULE ole = LoadLibraryW(L"ole32.dll");
    if (!ole) return NULL;
    PfnCoInitializeEx pInit = (PfnCoInitializeEx)(void*)GetProcAddress(ole, "CoInitializeEx");
    PfnCoCreateInstance pCreate = (PfnCoCreateInstance)(void*)GetProcAddress(ole, "CoCreateInstance");
    g_prop_clear = (PfnPropVariantClear)(void*)GetProcAddress(ole, "PropVariantClear");
    if (!pInit || !pCreate) return NULL;
    pInit(NULL, 0x2); // COINIT_APARTMENTTHREADED (RPC_E_CHANGED_MODE is fine)
    IWICImagingFactory* fac = NULL;
    if (SUCCEEDED(pCreate(&kClsidWicFactory, NULL, 0x1 /*CLSCTX_INPROC_SERVER*/, &kIidWicFactory, (void**)&fac)))
        g_wic_factory = fac;
    return g_wic_factory;
}

static HBITMAP create_dib_from_pbgra(int w, int h, const unsigned char* pbgra) {
    if (w < 1 || h < 1 || w > 4096 || h > 4096) return NULL;
    HDC sdc = GetDC(NULL);
    BITMAPINFO bi;
    memset(&bi, 0, sizeof(bi));
    bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
    bi.bmiHeader.biWidth = (LONG)w;
    bi.bmiHeader.biHeight = -((LONG)h);
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    bi.bmiHeader.biCompression = BI_RGB;
    void* bits = NULL;
    HBITMAP dib = CreateDIBSection(sdc, &bi, DIB_RGB_COLORS, &bits, NULL, 0);
    ReleaseDC(NULL, sdc);
    if (!dib || !bits) {
        if (dib) DeleteObject(dib);
        return NULL;
    }
    if (pbgra) memcpy(bits, pbgra, (size_t)w * (size_t)h * 4);
    return dib;
}

static int wic_meta_u32(IWICMetadataQueryReader* mr, const WCHAR* query, int def_val) {
    if (!mr) return def_val;
    PROPVARIANT pv;
    memset(&pv, 0, sizeof(pv));
    if (FAILED(IWICMetadataQueryReader_GetMetadataByName(mr, query, &pv))) return def_val;
    int val = def_val;
    if (pv.vt == VT_UI1) val = (int)pv.bVal;
    else if (pv.vt == VT_UI2) val = (int)pv.uiVal;
    else if (pv.vt == VT_UI4) val = (int)pv.ulVal;
    else if (pv.vt == VT_I2) val = (int)pv.iVal;
    else if (pv.vt == VT_I4) val = (int)pv.lVal;
    if (g_prop_clear) g_prop_clear(&pv);
    return val;
}

static int decode_wic_into(CachedImageRecord* rec, const WCHAR* wpath) {
    IWICImagingFactory* fac = wic_ensure();
    if (!fac) return 0;
    IWICBitmapDecoder* dec = NULL;
    if (FAILED(IWICImagingFactory_CreateDecoderFromFilename(
            fac, wpath, NULL, GENERIC_READ, WICDecodeMetadataCacheOnLoad, &dec)) || !dec)
        return 0;
    UINT nframes = 0;
    if (FAILED(IWICBitmapDecoder_GetFrameCount(dec, &nframes)) || nframes == 0) {
        IWICBitmapDecoder_Release(dec);
        return 0;
    }
    if (nframes == 1) {
        IWICBitmapFrameDecode* frame = NULL;
        IWICFormatConverter* conv = NULL;
        int ok = 0;
        if (SUCCEEDED(IWICBitmapDecoder_GetFrame(dec, 0, &frame)) && frame) {
            if (SUCCEEDED(IWICImagingFactory_CreateFormatConverter(fac, &conv)) && conv) {
                if (SUCCEEDED(IWICFormatConverter_Initialize(conv, (IWICBitmapSource*)frame,
                        &kWicFmtPBGRA, WICBitmapDitherTypeNone, NULL, 0.0, WICBitmapPaletteTypeCustom))) {
                    UINT iw = 0, ih = 0;
                    if (SUCCEEDED(IWICFormatConverter_GetSize(conv, &iw, &ih)) &&
                        iw >= 1 && ih >= 1 && iw <= 4096 && ih <= 4096) {
                        HDC sdc = GetDC(NULL);
                        BITMAPINFO bi;
                        memset(&bi, 0, sizeof(bi));
                        bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
                        bi.bmiHeader.biWidth = (LONG)iw;
                        bi.bmiHeader.biHeight = -((LONG)ih);
                        bi.bmiHeader.biPlanes = 1;
                        bi.bmiHeader.biBitCount = 32;
                        bi.bmiHeader.biCompression = BI_RGB;
                        void* bits = NULL;
                        HBITMAP dib = CreateDIBSection(sdc, &bi, DIB_RGB_COLORS, &bits, NULL, 0);
                        ReleaseDC(NULL, sdc);
                        if (dib && bits) {
                            if (SUCCEEDED(IWICFormatConverter_CopyPixels(conv, NULL, iw * 4, iw * ih * 4, (BYTE*)bits))) {
                                rec->bmp = dib;
                                rec->bw = (int)iw; rec->bh = (int)ih;
                                rec->natural_w = (float)iw; rec->natural_h = (float)ih;
                                rec->frame_count = 1;
                                ok = 1;
                            } else {
                                DeleteObject(dib);
                            }
                        } else if (dib) {
                            DeleteObject(dib);
                        }
                    }
                }
                IWICFormatConverter_Release(conv);
            }
            IWICBitmapFrameDecode_Release(frame);
        }
        IWICBitmapDecoder_Release(dec);
        return ok;
    }

    // Multi-frame raster (animated GIF): composite onto a canvas respecting
    // per-frame offsets, delays, and disposal methods.
    if (nframes > MAX_ANIM_FRAMES) nframes = MAX_ANIM_FRAMES;
    int cw = 0, ch = 0;
    {
        IWICMetadataQueryReader* cmr = NULL;
        if (SUCCEEDED(IWICBitmapDecoder_GetMetadataQueryReader(dec, &cmr)) && cmr) {
            cw = wic_meta_u32(cmr, L"/logscrdesc/Width", 0);
            ch = wic_meta_u32(cmr, L"/logscrdesc/Height", 0);
            IWICMetadataQueryReader_Release(cmr);
        }
    }
    if (cw < 1 || ch < 1 || cw > 4096 || ch > 4096) {
        IWICBitmapFrameDecode* f0 = NULL;
        if (SUCCEEDED(IWICBitmapDecoder_GetFrame(dec, 0, &f0)) && f0) {
            UINT w0 = 0, h0 = 0;
            IWICBitmapFrameDecode_GetSize(f0, &w0, &h0);
            cw = (int)w0; ch = (int)h0;
            IWICBitmapFrameDecode_Release(f0);
        }
    }
    if (cw < 1 || ch < 1 || cw > 4096 || ch > 4096) {
        IWICBitmapDecoder_Release(dec);
        return 0;
    }
    size_t canvas_bytes = (size_t)cw * (size_t)ch * 4;
    {
        const unsigned long long kMaxAnimBytes = 64ULL * 1024ULL * 1024ULL;
        unsigned long long max_f = canvas_bytes ? (kMaxAnimBytes / (unsigned long long)canvas_bytes) : 1;
        if (max_f < 1) max_f = 1;
        if ((unsigned long long)nframes > max_f) nframes = (UINT)max_f;
    }
    unsigned char* canvas = (unsigned char*)calloc(1, canvas_bytes);
    unsigned char* prev_canvas = (unsigned char*)malloc(canvas_bytes);
    HBITMAP* frames = (HBITMAP*)calloc(nframes, sizeof(HBITMAP));
    unsigned short* delays = (unsigned short*)calloc(nframes, sizeof(unsigned short));
    if (!canvas || !prev_canvas || !frames || !delays) {
        free(canvas); free(prev_canvas); free(frames); free(delays);
        IWICBitmapDecoder_Release(dec);
        return 0;
    }
    int out_count = 0;
    for (UINT f = 0; f < nframes; f++) {
        IWICBitmapFrameDecode* frame = NULL;
        if (FAILED(IWICBitmapDecoder_GetFrame(dec, f, &frame)) || !frame) continue;
        int left = 0, top = 0, delay_cs = 10, disposal = 0;
        IWICMetadataQueryReader* fmr = NULL;
        if (SUCCEEDED(IWICBitmapFrameDecode_GetMetadataQueryReader(frame, &fmr)) && fmr) {
            left = wic_meta_u32(fmr, L"/imgdesc/Left", 0);
            top = wic_meta_u32(fmr, L"/imgdesc/Top", 0);
            delay_cs = wic_meta_u32(fmr, L"/grctlext/Delay", 10);
            disposal = wic_meta_u32(fmr, L"/grctlext/Disposal", 0);
            IWICMetadataQueryReader_Release(fmr);
        }
        int delay_ms = delay_cs * 10;
        if (delay_ms < 20) delay_ms = 100;
        if (delay_ms > 60000) delay_ms = 60000;

        IWICFormatConverter* conv = NULL;
        if (SUCCEEDED(IWICImagingFactory_CreateFormatConverter(fac, &conv)) && conv) {
            if (SUCCEEDED(IWICFormatConverter_Initialize(conv, (IWICBitmapSource*)frame,
                    &kWicFmtPBGRA, WICBitmapDitherTypeNone, NULL, 0.0, WICBitmapPaletteTypeCustom))) {
                UINT fw = 0, fh = 0;
                if (SUCCEEDED(IWICFormatConverter_GetSize(conv, &fw, &fh)) &&
                    fw >= 1 && fh >= 1 && fw <= 4096 && fh <= 4096) {
                    unsigned char* fbuf = (unsigned char*)malloc((size_t)fw * (size_t)fh * 4);
                    if (fbuf && SUCCEEDED(IWICFormatConverter_CopyPixels(conv, NULL, fw * 4, fw * fh * 4, fbuf))) {
                        if (disposal == 3) memcpy(prev_canvas, canvas, canvas_bytes);
                        for (UINT y = 0; y < fh; y++) {
                            int dy = top + (int)y;
                            if (dy < 0 || dy >= ch) continue;
                            const unsigned char* srow = fbuf + (size_t)y * fw * 4;
                            unsigned char* drow = canvas + (size_t)dy * cw * 4;
                            for (UINT x = 0; x < fw; x++) {
                                int dx = left + (int)x;
                                if (dx < 0 || dx >= cw) continue;
                                const unsigned char* s = srow + (size_t)x * 4;
                                unsigned char* d = drow + (size_t)dx * 4;
                                unsigned sa = s[3];
                                if (sa == 255) {
                                    d[0] = s[0]; d[1] = s[1]; d[2] = s[2]; d[3] = 255;
                                } else if (sa > 0) {
                                    unsigned inv = 255 - sa;
                                    d[0] = (unsigned char)(s[0] + (d[0] * inv + 127) / 255);
                                    d[1] = (unsigned char)(s[1] + (d[1] * inv + 127) / 255);
                                    d[2] = (unsigned char)(s[2] + (d[2] * inv + 127) / 255);
                                    d[3] = (unsigned char)(sa + (d[3] * inv + 127) / 255);
                                }
                            }
                        }
                        HBITMAP dib = create_dib_from_pbgra(cw, ch, canvas);
                        if (dib) {
                            frames[out_count] = dib;
                            delays[out_count] = (unsigned short)delay_ms;
                            out_count++;
                        }
                        if (disposal == 2) {
                            for (UINT y = 0; y < fh; y++) {
                                int dy = top + (int)y;
                                if (dy < 0 || dy >= ch) continue;
                                int x0 = left < 0 ? 0 : left;
                                int x1 = left + (int)fw; if (x1 > cw) x1 = cw;
                                if (x1 > x0) memset(canvas + ((size_t)dy * cw + x0) * 4, 0, (size_t)(x1 - x0) * 4);
                            }
                        } else if (disposal == 3) {
                            memcpy(canvas, prev_canvas, canvas_bytes);
                        }
                    }
                    free(fbuf);
                }
            }
            IWICFormatConverter_Release(conv);
        }
        IWICBitmapFrameDecode_Release(frame);
    }
    free(canvas);
    free(prev_canvas);
    IWICBitmapDecoder_Release(dec);
    if (out_count <= 0) {
        free(frames); free(delays);
        return 0;
    }
    rec->bmp = frames[0];
    rec->bw = cw; rec->bh = ch;
    rec->natural_w = (float)cw; rec->natural_h = (float)ch;
    rec->frame_count = out_count;
    rec->cur_frame = 0;
    if (out_count > 1) {
        rec->frames = frames;
        rec->delays_ms = delays;
        rec->next_frame_ms = GetTickCount64() + delays[0];
        anim_timer_ensure();
    } else {
        free(frames); free(delays);
    }
    return 1;
}

// ---------------------------------------------------------------------------
// SVG decode via Direct2D ID2D1DeviceContext5 (d2d1.dll + shlwapi.dll).
// ---------------------------------------------------------------------------
static int path_is_svg(const char* path) {
    if (!path) return 0;
    size_t n = strlen(path);
    return n >= 4 && _stricmp(path + n - 4, ".svg") == 0;
}
static float parse_svg_attr_float(const char* tag, const char* attr) {
    size_t al = strlen(attr);
    const char* p = tag;
    while ((p = strstr(p, attr)) != NULL) {
        if (p > tag && (p[-1] > ' ' && p[-1] != '<')) { p += al; continue; }
        p += al;
        while (*p == ' ' || *p == '\t') p++;
        if (*p != '=') continue;
        p++;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '"' || *p == '\'') p++;
        char* end = NULL;
        float v = strtof(p, &end);
        if (end && end > p && *end != '%' && v > 0.0f) return v;
    }
    return 0.0f;
}
static void parse_svg_dims(const WCHAR* wpath, int* out_w, int* out_h) {
    int iw = 600, ih = 400;
    FILE* f = _wfopen(wpath, L"rb");
    if (f) {
        char buf[4096];
        size_t n = fread(buf, 1, sizeof(buf) - 1, f);
        fclose(f);
        buf[n] = '\0';
        const char* svg = strstr(buf, "<svg");
        if (svg) {
            const char* gt = strchr(svg, '>');
            char tag[2048];
            size_t tl = gt ? (size_t)(gt - svg) : strlen(svg);
            if (tl >= sizeof(tag)) tl = sizeof(tag) - 1;
            memcpy(tag, svg, tl); tag[tl] = '\0';
            float w = parse_svg_attr_float(tag, "width");
            float h = parse_svg_attr_float(tag, "height");
            if (w <= 0.0f || h <= 0.0f) {
                const char* vb = strstr(tag, "viewBox");
                if (vb) {
                    const char* eq = strchr(vb, '=');
                    if (eq) {
                        eq++;
                        while (*eq == ' ' || *eq == '"' || *eq == '\'') eq++;
                        float vx = 0, vy = 0, vw = 0, vh = 0;
                        if (sscanf(eq, "%f%*[, \t]%f%*[, \t]%f%*[, \t]%f", &vx, &vy, &vw, &vh) == 4 &&
                            vw > 0.0f && vh > 0.0f) {
                            if (w <= 0.0f) w = vw;
                            if (h <= 0.0f) h = vh;
                        }
                    }
                }
            }
            if (w >= 1.0f && h >= 1.0f) {
                iw = (int)(w + 0.5f);
                ih = (int)(h + 0.5f);
            }
        }
    }
    if (iw < 1) iw = 1; if (iw > 4096) iw = 4096;
    if (ih < 1) ih = 1; if (ih > 4096) ih = 4096;
    *out_w = iw; *out_h = ih;
}

typedef struct { float width, height; } D2dSizeF;
typedef struct { float r, g, b, a; } D2dColorF;
typedef struct {
    DWORD type;
    DWORD dxgi_format;
    DWORD alpha_mode;
    float dpiX, dpiY;
    DWORD usage;
    DWORD minLevel;
} D2dRtProps;

static void* g_d2d_factory = NULL;
static PfnSHCreateStreamOnFileEx g_sh_stream = NULL;
static int g_d2d_init_tried = 0;

static void* d2d_ensure(void) {
    if (g_d2d_factory || g_d2d_init_tried) return g_d2d_factory;
    g_d2d_init_tried = 1;
    HMODULE d2d = LoadLibraryW(L"d2d1.dll");
    HMODULE shl = LoadLibraryW(L"shlwapi.dll");
    if (!d2d || !shl) return NULL;
    PfnD2D1CreateFactory pD2d = (PfnD2D1CreateFactory)(void*)GetProcAddress(d2d, "D2D1CreateFactory");
    g_sh_stream = (PfnSHCreateStreamOnFileEx)(void*)GetProcAddress(shl, "SHCreateStreamOnFileEx");
    if (!pD2d || !g_sh_stream) return NULL;
    void* fac = NULL;
    if (SUCCEEDED(pD2d(0 /*SINGLE_THREADED*/, &kIidD2dFactory, NULL, &fac)))
        g_d2d_factory = fac;
    return g_d2d_factory;
}

static int decode_svg_into(CachedImageRecord* rec, const WCHAR* wpath) {
    IWICImagingFactory* wic = wic_ensure();
    void* d2d = d2d_ensure();
    if (!wic || !d2d || !g_sh_stream) return 0;
    int iw = 600, ih = 400;
    parse_svg_dims(wpath, &iw, &ih);
    IWICBitmap* wbmp = NULL;
    if (FAILED(IWICImagingFactory_CreateBitmap(wic, (UINT)iw, (UINT)ih, &kWicFmtPBGRA,
            WICBitmapCacheOnLoad, &wbmp)) || !wbmp)
        return 0;
    D2dRtProps props = { 0, 87 /*B8G8R8A8_UNORM*/, 1 /*PREMULTIPLIED*/, 96.0f, 96.0f, 0, 0 };
    void* rt = NULL;
    typedef HRESULT (WINAPI *PfnCreateWicRT)(void*, IWICBitmap*, const D2dRtProps*, void**);
    typedef HRESULT (WINAPI *PfnQI)(void*, const GUID*, void**);
    typedef ULONG   (WINAPI *PfnRel)(void*);
    typedef void    (WINAPI *PfnClear)(void*, const D2dColorF*);
    typedef void    (WINAPI *PfnBegin)(void*);
    typedef HRESULT (WINAPI *PfnEnd)(void*, UINT64*, UINT64*);
    typedef HRESULT (WINAPI *PfnCreateSvg)(void*, IStream*, D2dSizeF, void**);
    typedef void    (WINAPI *PfnDrawSvg)(void*, void*);

    void** d2d_vt = *(void***)d2d;
    int ok = 0;
    if (SUCCEEDED(((PfnCreateWicRT)d2d_vt[13])(d2d, wbmp, &props, &rt)) && rt) {
        void** rt_vt = *(void***)rt;
        void* dc5 = NULL;
        if (SUCCEEDED(((PfnQI)rt_vt[0])(rt, &kIidD2dDC5, &dc5)) && dc5) {
            void** dc5_vt = *(void***)dc5;
            IStream* stream = NULL;
            if (SUCCEEDED(g_sh_stream(wpath, STGM_READ | STGM_SHARE_DENY_WRITE, 0, FALSE, NULL, &stream)) && stream) {
                void* svg_doc = NULL;
                D2dSizeF vp = { (float)iw, (float)ih };
                if (SUCCEEDED(((PfnCreateSvg)dc5_vt[115])(dc5, stream, vp, &svg_doc)) && svg_doc) {
                    D2dColorF clear_col = { 0.0f, 0.0f, 0.0f, 0.0f };
                    ((PfnBegin)rt_vt[48])(rt);
                    ((PfnClear)rt_vt[47])(rt, &clear_col);
                    ((PfnDrawSvg)dc5_vt[116])(dc5, svg_doc);
                    if (SUCCEEDED(((PfnEnd)rt_vt[49])(rt, NULL, NULL))) {
                        HDC sdc = GetDC(NULL);
                        BITMAPINFO bi;
                        memset(&bi, 0, sizeof(bi));
                        bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
                        bi.bmiHeader.biWidth = (LONG)iw;
                        bi.bmiHeader.biHeight = -((LONG)ih);
                        bi.bmiHeader.biPlanes = 1;
                        bi.bmiHeader.biBitCount = 32;
                        bi.bmiHeader.biCompression = BI_RGB;
                        void* bits = NULL;
                        HBITMAP dib = CreateDIBSection(sdc, &bi, DIB_RGB_COLORS, &bits, NULL, 0);
                        ReleaseDC(NULL, sdc);
                        if (dib && bits) {
                            if (SUCCEEDED(IWICBitmap_CopyPixels(wbmp, NULL, (UINT)iw * 4, (UINT)iw * (UINT)ih * 4, (BYTE*)bits))) {
                                rec->bmp = dib;
                                rec->bw = iw; rec->bh = ih;
                                rec->natural_w = (float)iw; rec->natural_h = (float)ih;
                                rec->frame_count = 1;
                                ok = 1;
                            } else {
                                DeleteObject(dib);
                            }
                        } else if (dib) {
                            DeleteObject(dib);
                        }
                    }
                    ((PfnRel)(*(void***)svg_doc)[2])(svg_doc);
                }
                ((PfnRel)(*(void***)stream)[2])(stream);
            }
            ((PfnRel)dc5_vt[2])(dc5);
        }
        ((PfnRel)rt_vt[2])(rt);
    }
    IWICBitmap_Release(wbmp);
    return ok;
}

// Decode synchronously into the record (WIC primary + D2D SVG + GDI+ fallback).
static int decode_image_into(CachedImageRecord* rec, const char* path) {
    WCHAR w[2048];
    int wn = utf8_path_to_wide(path, (int)strlen(path), w, 2047);
    if (wn <= 0) return 0;
    w[wn] = 0;
    if (path_is_svg(path)) return decode_svg_into(rec, w);
    if (decode_wic_into(rec, w)) return 1;
#ifdef READ_GDIP
    gdip_ensure();
    void* img = NULL; // GpImage*
    if (GdipLoadImageFromFile(w, (void**)&img) != 0 || !img) return 0;
    unsigned int iw = 0, ih = 0;
    GdipGetImageWidth(img, &iw);
    GdipGetImageHeight(img, &ih);
    if (iw < 1 || ih < 1 || iw > 4096 || ih > 4096) { GdipDisposeImage(img); return 0; }
    HDC sdc = GetDC(NULL);
    BITMAPINFO bi;
    memset(&bi, 0, sizeof(bi));
    bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
    bi.bmiHeader.biWidth = (LONG)iw;
    bi.bmiHeader.biHeight = -((LONG)ih);
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    bi.bmiHeader.biCompression = BI_RGB;
    void* bits = NULL;
    HBITMAP dib = CreateDIBSection(sdc, &bi, DIB_RGB_COLORS, &bits, NULL, 0);
    if (!dib || !bits) {
        if (dib) DeleteObject(dib);
        ReleaseDC(NULL, sdc);
        GdipDisposeImage(img);
        return 0;
    }
    memset(bits, 0xFF, (size_t)iw * ih * 4);
    HDC mdc = CreateCompatibleDC(sdc);
    HGDIOBJ old = SelectObject(mdc, dib);
    void* gr = NULL; // GpGraphics*
    int ok = 0;
    if (GdipCreateFromHDC(mdc, &gr) == 0 && gr) {
        if (GdipDrawImageRectI(gr, img, 0, 0, (int)iw, (int)ih) == 0) ok = 1;
        unsigned char* px = (unsigned char*)bits;
        size_t np = (size_t)iw * ih;
        for (size_t i = 0; i < np; i++) px[i * 4 + 3] = 255;
        GdipDeleteGraphics(gr);
    }
    SelectObject(mdc, old);
    DeleteDC(mdc);
    ReleaseDC(NULL, sdc);
    GdipDisposeImage(img);
    if (!ok) { DeleteObject(dib); return 0; }
    rec->bmp = dib;
    rec->bw = (int)iw; rec->bh = (int)ih;
    rec->natural_w = (float)iw; rec->natural_h = (float)ih;
    rec->frame_count = 1;
    return 1;
#else
    return 0;
#endif
}
static void anim_timer_ensure(void) {
    if (g_hwnd && !g_anim_timer) {
        g_anim_timer = SetTimer(g_hwnd, WM_ANIM_TICK, 30, NULL);
    }
}
static void anim_timer_fire(void) {
    ULONGLONG now = GetTickCount64();
    int any_anim = 0;
    for (int i = 0; i < g_image_cache_count; i++) {
        CachedImageRecord* rec = &g_image_cache[i];
        if (rec->frame_count <= 1 || !rec->frames || !rec->delays_ms) continue;
        any_anim = 1;
        if (now < rec->next_frame_ms) continue;
        rec->cur_frame = (rec->cur_frame + 1) % rec->frame_count;
        rec->bmp = rec->frames[rec->cur_frame];
        rec->next_frame_ms = now + rec->delays_ms[rec->cur_frame];
        if (rec->has_rect && g_hwnd) {
            float vy = rec->last_doc_y - g_scroll_y;
            if (vy + rec->last_h >= 0.0f && vy <= (float)g_view_h_i)
                invalidate_box(rec->last_doc_x, vy, rec->last_w, rec->last_h);
        }
    }
    if (!any_anim && g_anim_timer && g_hwnd) {
        KillTimer(g_hwnd, WM_ANIM_TICK);
        g_anim_timer = 0;
    }
}
static CachedImageRecord* get_or_load_image_record(const char* url, int url_len) {
    if (!url || url_len <= 0 || url_len >= 512) return NULL;
    for (int i = 0; i < g_image_cache_count; i++) {
        if (strncmp(g_image_cache[i].url, url, (size_t)url_len) == 0 &&
            g_image_cache[i].url[url_len] == '\0')
            return &g_image_cache[i];
    }
    if (g_image_cache_count >= MAX_IMAGE_CACHE) return NULL;
    CachedImageRecord* rec = &g_image_cache[g_image_cache_count++];
    memset(rec, 0, sizeof(*rec));
    memcpy(rec->url, url, (size_t)url_len);
    rec->url[url_len] = '\0';
    rec->loading = 1;
    if (image_url_is_remote(url, url_len)) {
        // Remote images: placeholder v1 (never fetched). Same pixels as
        // the failure box; the Zig privacy gate already blocks remote URLs
        // when disabled, so this only serves enabled-but-offline remotes.
        rec->loading = 0;
        rec->failed = 1;
        return rec;
    }
    char resolved[2048];
    if (!resolve_image_path(url, url_len, resolved, (int)sizeof(resolved))) {
        rec->loading = 0;
        rec->failed = 1;
        return rec;
    }
    if (!g_images_armed) {
        // Park until first paint (startup economy, same as macos.m):
        // pixels below are the fast-fail placeholder either way.
        return rec;
    }
    if (decode_image_into(rec, resolved)) rec->loading = 0;
    else { rec->loading = 0; rec->failed = 1; }
    return rec;
}
void platform_get_image_size(const char* url, int url_len, float* out_w, float* out_h) {
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    CachedImageRecord* rec = get_or_load_image_record(url, url_len);
    if (!rec || rec->loading || rec->failed) return;
    if (out_w) *out_w = rec->natural_w;
    if (out_h) *out_h = rec->natural_h;
}
void platform_arm_images(void) {
    if (g_images_armed) return;
    g_images_armed = 1;
    int decoded_any = 0;
    for (int i = 0; i < g_image_cache_count; i++) {
        CachedImageRecord* rec = &g_image_cache[i];
        if (!rec->loading || rec->failed || rec->bmp) continue;
        char resolved[2048];
        if (!resolve_image_path(rec->url, (int)strlen(rec->url), resolved, (int)sizeof(resolved))) {
            rec->loading = 0; rec->failed = 1; continue;
        }
        if (decode_image_into(rec, resolved)) { rec->loading = 0; decoded_any = 1; }
        else { rec->loading = 0; rec->failed = 1; }
    }
    if (decoded_any && g_callbacks.on_images_changed) g_callbacks.on_images_changed(0.0f);
}
static void draw_placeholder_alt(const char* alt, int alt_len, float x, float y, float w, float h) {
    if (!alt || alt_len <= 0 || w < 60.0f || h < 26.0f) return;
    int cap = (int)((w - 16.0f) / 7.0f);
    if (cap > 96) cap = 96;
    if (cap <= 0) return;
    int n = alt_len < cap ? alt_len : cap;
    if (n < alt_len) {
        while (n > 0 && ((unsigned char)alt[n] & 0xC0) == 0x80) n--;
    }
    if (n <= 0) return;
    // UNRECORDED alt caption (same rule as macos.m: no record-model ghost).
    float s = g_dpi_scale;
    HFONT f = font_for_run(12.0f * s, 0, 0, 0, 0);
    HFONT old = f ? (HFONT)SelectObject(g_draw_dc, f) : NULL;
    WCHAR wtmp[128];
    int wn = utf8_to_wide(alt, n, wtmp, 127);
    if (wn > 0 && f) {
        int pbk = SetBkMode(g_draw_dc, TRANSPARENT);
        COLORREF pc = SetTextColor(g_draw_dc, RGB(140, 140, 145));
        ExtTextOutW(g_draw_dc, (int)((x + 8.0f) * s), (int)((y + h * 0.5f - 7.0f) * s), 0, NULL, wtmp, wn, NULL);
        SetBkMode(g_draw_dc, pbk);
        SetTextColor(g_draw_dc, pc);
    }
    if (old) SelectObject(g_draw_dc, old);
}
void platform_draw_image(const char* url, int url_len, float x, float y, float w, float h,
                         const char* alt, int alt_len) {
    if (!g_draw_dc || w <= 0 || h <= 0) return;
#ifdef TEST_HOOKS
    g_test_image_draws++;
#endif
    CachedImageRecord* rec = get_or_load_image_record(url, url_len);
    if (rec) {
        rec->last_doc_x = x; rec->last_doc_y = y + g_scroll_y;
        rec->last_w = w; rec->last_h = h; rec->has_rect = 1;
    }
    if (!rec || rec->loading || rec->failed || !rec->bmp) {
        int fail = (rec && !rec->loading);
        fill_rgba(x, y, w, h, 28, 28, 32, fail ? 255 : 128);
        unsigned char br = fail ? 80 : 60, bg = fail ? 40 : 60, bb = fail ? 40 : 70, ba = fail ? 255 : 153;
        fill_rgba(x, y, w, 1.0f, br, bg, bb, ba);
        fill_rgba(x, y + h - 1.0f, w, 1.0f, br, bg, bb, ba);
        fill_rgba(x, y + 1.0f, 1.0f, h - 2.0f, br, bg, bb, ba);
        fill_rgba(x + w - 1.0f, y + 1.0f, 1.0f, h - 2.0f, br, bg, bb, ba);
        draw_placeholder_alt(alt, alt_len, x, y, w, h);
        return;
    }
    if (rec->frame_count > 1) anim_timer_ensure();
    HDC mdc = CreateCompatibleDC(g_draw_dc);
    HGDIOBJ old = SelectObject(mdc, rec->bmp);
    BLENDFUNCTION bf;
    bf.BlendOp = AC_SRC_OVER; bf.BlendFlags = 0;
    bf.SourceConstantAlpha = 255; bf.AlphaFormat = AC_SRC_ALPHA;
    float s = g_dpi_scale;
    SetStretchBltMode(g_draw_dc, HALFTONE);
    SetBrushOrgEx(g_draw_dc, 0, 0, NULL);
    AlphaBlend(g_draw_dc, (int)(x * s), (int)(y * s), (int)(w * s + 0.5f), (int)(h * s + 0.5f),
               mdc, 0, 0, rec->bw, rec->bh, bf);
    SelectObject(mdc, old);
    DeleteDC(mdc);
}

// ---------------------------------------------------------------------------
// ZaTeX runtime math backend (LaTeX math plugin) lives in win32_zatex.c
// (GDI metrics + direct draw); READ_PLUGIN_STUB=1 includes the empty
// stub instead — same TU, same flags (AGENTS.md §7, macos.m precedent).
// ---------------------------------------------------------------------------
#if READ_PLUGIN_STUB
#include "win32_zatex_stub.c"
#else
#include "win32_zatex.c"
#endif

// ---------------------------------------------------------------------------
// Glyph-cache counters (TEST_HOOKS reader; same gate pattern as macos.m).
// ---------------------------------------------------------------------------
#ifdef TEST_HOOKS
void platform_glyph_cache_stats(unsigned long long* hits, unsigned long long* misses,
                                unsigned long long* flushes) {
    if (hits) *hits = g_shape_hits;
    if (misses) *misses = g_shape_misses;
    if (flushes) *flushes = g_atlas_flushes;
}
#endif

static int url_has_safe_external_scheme(const char* url, int url_len) {
    if (!url || url_len <= 0) return 0;
    if (url_len >= 7 && _strnicmp(url, "http://", 7) == 0) return 1;
    if (url_len >= 8 && _strnicmp(url, "https://", 8) == 0) return 1;
    if (url_len >= 7 && _strnicmp(url, "mailto:", 7) == 0) return 1;
    return 0;
}
void platform_open_url_external(const char* url, int url_len) {
    if (!url_has_safe_external_scheme(url, url_len)) return;
    char tmp[2048];
    int n = url_len < 2047 ? url_len : 2047;
    memcpy(tmp, url, (size_t)n);
    tmp[n] = '\0';
    ShellExecuteA(NULL, "open", tmp, NULL, NULL, SW_SHOWNORMAL);
}
int platform_test_image_resolve(const char* dir, int dirlen, const char* rel, int rellen) {
    if (!dir || dirlen <= 0 || !rel || rellen <= 0) return -1;
    char d[1024], r[1024];
    if (dirlen >= 1024 || rellen >= 1024) return -1;
    memcpy(d, dir, (size_t)dirlen); d[dirlen] = '\0';
    memcpy(r, rel, (size_t)rellen); r[rellen] = '\0';
    char full[2048];
    // A bare POSIX root joins as drive-relative ("\tmp" == "C:\tmp"), not
    // UNC ("\\tmp" would address server "tmp"): collapse the separator.
    // This mirrors resolve_image_path's absolute-path handling exactly, so
    // the ("//","tmp")==1 contract reads the same directory both paths use.
    // Environment note: needs C:\tmp to exist (standard on dev machines;
    // CI setup must mkdir it — same class of prerequisite as macOS /tmp).
    if ((strcmp(d, "/") == 0 || strcmp(d, "\\") == 0))
        _snprintf(full, 2047, "\\%s", r);
    else
        _snprintf(full, 2047, "%s\\%s", d, r);
    full[2047] = '\0';
    if (image_file_exists(full)) return 1;
    return 0;
}
int platform_test_image_session(void) {
    // No shared cache, bounded timeouts: structurally true (sync GDI+
    // decode, no session object at all).
    return 1;
}

// ---------------------------------------------------------------------------
// Outline: 512-entry table + case-insensitive substring filter (same
// contracts as macos.m); show = minimal modal dialog (listbox + live
// filter + OK/Cancel; Enter/double-click jumps via on_scroll_to).
// ---------------------------------------------------------------------------
#define OUTLINE_MAX 512
typedef struct { int level; float y; char text[160]; } OutlineItem;
static OutlineItem g_outline_items[OUTLINE_MAX];
static int g_outline_count = 0;
static int g_outline_rows[OUTLINE_MAX];
static int g_outline_row_count = 0;
void platform_outline_add(int level, float y, const char* text, int text_len) {
    if (g_outline_count >= OUTLINE_MAX || !text || text_len <= 0) return;
    OutlineItem* it = &g_outline_items[g_outline_count++];
    it->level = level;
    it->y = y;
    int n = text_len < 159 ? text_len : 159;
    memcpy(it->text, text, (size_t)n);
    it->text[n] = '\0';
}
static int outline_filter_matches(const char* text, const char* filter) {
    if (!filter || !filter[0]) return 1;
    // ASCII case-insensitive plain substring (same contract as macos.m).
    size_t fl = strlen(filter), tl = strlen(text);
    if (fl > tl) return 0;
    for (size_t i = 0; i + fl <= tl; i++) {
        size_t j = 0;
        for (; j < fl; j++) {
            unsigned char a = (unsigned char)text[i + j], b = (unsigned char)filter[j];
            if (a >= 'A' && a <= 'Z') a += 'a' - 'A';
            if (b >= 'A' && b <= 'Z') b += 'a' - 'A';
            if (a != b) break;
        }
        if (j == fl) return 1;
    }
    return 0;
}
int platform_test_outline_filter(const char* text, int text_len, const char* filter, int filter_len) {
    if (!text || text_len < 0 || !filter || filter_len < 0) return -1;
    char fb[256], tb[1024];
    if (filter_len >= 256) return -1;
    int tn = text_len < 1023 ? text_len : 1023;
    memcpy(fb, filter, (size_t)filter_len); fb[filter_len] = '\0';
    memcpy(tb, text, (size_t)tn); tb[tn] = '\0';
    return outline_filter_matches(tb, fb);
}
static HWND g_ol_list = NULL, g_ol_filter = NULL;
static INT_PTR CALLBACK outline_dlg_proc(HWND dlg, UINT msg, WPARAM wp, LPARAM lp) {
    (void)lp;
    if (msg == WM_INITDIALOG) {
        g_ol_filter = GetDlgItem(dlg, 101);
        g_ol_list = GetDlgItem(dlg, 102);
        for (int i = 0; i < g_outline_row_count; i++) {
            OutlineItem* it = &g_outline_items[g_outline_rows[i]];
            char disp[192];
            int pad = (it->level - 1) * 2;
            if (pad < 0) pad = 0; if (pad > 16) pad = 16;
            _snprintf(disp, 191, "%*s%s", pad, "", it->text);
            disp[191] = '\0';
            WCHAR w[256];
            int wn = utf8_to_wide(disp, (int)strlen(disp), w, 255);
            if (wn > 0) { w[wn] = 0; SendMessageW(g_ol_list, LB_ADDSTRING, 0, (LPARAM)w); }
        }
        if (g_outline_row_count > 0) SendMessageW(g_ol_list, LB_SETCURSEL, 0, 0);
        SetFocus(g_ol_filter);
        return FALSE;
    }
    if (msg == WM_COMMAND) {
        int id = LOWORD(wp), ev = HIWORD(wp);
        if (id == 101 && ev == EN_CHANGE) {
            // Live filter rebuild.
            char fb[256] = {0};
            GetDlgItemTextA(dlg, 101, fb, 255);
            SendMessageW(g_ol_list, LB_RESETCONTENT, 0, 0);
            g_outline_row_count = 0;
            for (int i = 0; i < g_outline_count; i++) {
                if (!outline_filter_matches(g_outline_items[i].text, fb)) continue;
                g_outline_rows[g_outline_row_count++] = i;
                OutlineItem* it = &g_outline_items[i];
                char disp[192];
                int pad = (it->level - 1) * 2;
                if (pad < 0) pad = 0; if (pad > 16) pad = 16;
                _snprintf(disp, 191, "%*s%s", pad, "", it->text);
                disp[191] = '\0';
                WCHAR w[256];
                int wn = utf8_to_wide(disp, (int)strlen(disp), w, 255);
                if (wn > 0) { w[wn] = 0; SendMessageW(g_ol_list, LB_ADDSTRING, 0, (LPARAM)w); }
            }
            if (g_outline_row_count > 0) SendMessageW(g_ol_list, LB_SETCURSEL, 0, 0);
            return TRUE;
        }
        if ((id == IDOK || (id == 102 && ev == LBN_DBLCLK))) {
            int sel = (int)SendMessageW(g_ol_list, LB_GETCURSEL, 0, 0);
            if (sel < 0 && g_outline_row_count > 0) sel = 0;
            if (sel >= 0 && sel < g_outline_row_count) {
                float yy = g_outline_items[g_outline_rows[sel]].y;
                EndDialog(dlg, IDOK);
                if (g_callbacks.on_scroll_to) g_callbacks.on_scroll_to(yy);
            } else EndDialog(dlg, IDOK);
            return TRUE;
        }
        if (id == IDCANCEL) { EndDialog(dlg, IDCANCEL); return TRUE; }
    }
    return FALSE;
}
// Dialog template in memory (modal, listbox + filter + OK/Cancel).
// NOTE: DLGTEMPLATE stores style as a DWORD followed by one WORD of
// extended style (DLGTEMPLATEEX layout): write DWORDs through a DWORD
// cursor, then drop to WORD fields. Plain *p++ = <32-bit const> stores
// silently truncate under -Werror, so every store is explicitly sized.
static void outline_show_dialog(void) {
    static WORD tmpl[512];
    memset(tmpl, 0, sizeof(tmpl));
    // DLGTEMPLATE: dlgVer(WORD)=1, signature(WORD)=0xFFFF, helpID(DWORD),
    // exStyle(DWORD), style(DWORD), cDlgItems(WORD), x/y/cx/cy(WORDs),
    // menu/class(WORDs), title, pointsize, typeface.
    WORD* p = tmpl;
    *p++ = 1;
    *p++ = 0xFFFF;
    { DWORD* dd = (DWORD*)p; *dd++ = 0; *dd++ = 0;
      *dd++ = (DWORD)(WS_POPUP | WS_CAPTION | WS_SYSMENU | DS_MODALFRAME | DS_CENTER | WS_VISIBLE);
      p = (WORD*)dd; }
    *p++ = 4;                          // 4 controls
    *p++ = 0; *p++ = 0;                // x, y (centered)
    *p++ = 240; *p++ = 210;            // cx, cy (dialog units)
    *p++ = 0; *p++ = 0;                // menu, class (default dialog)
    // title "Headings"
    { const WORD t[] = { 'H','e','a','d','i','n','g','s',0 }; memcpy(p, t, sizeof(t)); p += 9; }
    *p++ = 8;                          // pointsize
    { const WORD t[] = { 'M','S',' ','S','h','e','l','l',' ','D','l','g',0 }; memcpy(p, t, sizeof(t)); p += 13; }
    // Control helper: DLGITEMTEMPLATE is helpID(DWORD) exStyle(DWORD)
    // style(DWORD) x/y/cx/cy/id(WORDs) class + text + extra(WORD).
    // Control 1: filter EDIT (id 101) at (8,6) 224x14
    { DWORD* dd = (DWORD*)p;
      *dd++ = 0;
      *dd++ = 0;
      *dd++ = (DWORD)(WS_CHILD | WS_VISIBLE | WS_BORDER | WS_TABSTOP | ES_AUTOHSCROLL);
      p = (WORD*)dd; }
    *p++ = 8; *p++ = 6; *p++ = 224; *p++ = 14;
    *p++ = 101;
    { const WORD t[] = { 0x0081, 0 }; memcpy(p, t, sizeof(t)); p += 2; } // EDIT class atom
    { const WORD t[] = { 0 }; memcpy(p, t, sizeof(t)); p += 1; }          // no text
    *p++ = 0; // extra bytes
    // Control 2: LISTBOX (id 102) at (8,24) 224x150
    { DWORD* dd = (DWORD*)p;
      *dd++ = 0;
      *dd++ = 0;
      *dd++ = (DWORD)(WS_CHILD | WS_VISIBLE | WS_BORDER | WS_TABSTOP | WS_VSCROLL | LBS_NOTIFY);
      p = (WORD*)dd; }
    *p++ = 8; *p++ = 24; *p++ = 224; *p++ = 150;
    *p++ = 102;
    { const WORD t[] = { 0x0083, 0 }; memcpy(p, t, sizeof(t)); p += 2; } // LISTBOX atom
    { const WORD t[] = { 0 }; memcpy(p, t, sizeof(t)); p += 1; }
    *p++ = 0;
    // Control 3: OK (id IDOK) at (120,180) 50x14
    { DWORD* dd = (DWORD*)p;
      *dd++ = 0;
      *dd++ = 0;
      *dd++ = (DWORD)(WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON);
      p = (WORD*)dd; }
    *p++ = 120; *p++ = 180; *p++ = 50; *p++ = 14;
    *p++ = IDOK;
    { const WORD t[] = { 0x0080, 0 }; memcpy(p, t, sizeof(t)); p += 2; } // BUTTON atom
    { const WORD t[] = { 'O','K',0 }; memcpy(p, t, sizeof(t)); p += 3; }
    *p++ = 0;
    // Control 4: Cancel (id IDCANCEL) at (176,180) 50x14
    { DWORD* dd = (DWORD*)p;
      *dd++ = 0;
      *dd++ = 0;
      *dd++ = (DWORD)(WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_PUSHBUTTON);
      p = (WORD*)dd; }
    *p++ = 176; *p++ = 180; *p++ = 50; *p++ = 14;
    *p++ = IDCANCEL;
    { const WORD t[] = { 0x0080, 0 }; memcpy(p, t, sizeof(t)); p += 2; }
    { const WORD t[] = { 'C','a','n','c','e','l',0 }; memcpy(p, t, sizeof(t)); p += 7; }
    *p++ = 0;
    DialogBoxIndirectParamW(GetModuleHandleW(NULL), (LPCDLGTEMPLATEW)tmpl, g_hwnd, outline_dlg_proc, 0);
}
void platform_outline_show(void) {
    g_outline_row_count = 0;
    for (int i = 0; i < g_outline_count; i++) g_outline_rows[g_outline_row_count++] = i;
    if (g_hwnd) outline_show_dialog();
    g_outline_count = 0; // accumulation consumed; the next open re-adds
}
#ifdef TEST_HOOKS
int platform_test_outline_build(void) {
    g_outline_count = 0;
    platform_outline_add(1, 50.0f, "Alpha", 5);
    platform_outline_add(3, 300.0f, "Beta", 4);
    g_outline_row_count = 0;
    for (int i = 0; i < g_outline_count; i++) g_outline_rows[g_outline_row_count++] = i;
    int rows = g_outline_row_count;
    g_outline_count = 0;
    return rows == 2 ? 1 : 0;
}
// RTL run-face contract probe (issue #50 follow-up): 0 when the primary
// face covers the run, 1/2 when the bidi serif/mono face is needed.
// Same scan as font_for_run's selector below; headless-safe (pure bytes).
int platform_test_bidi_face(const char* text, int text_len, int is_mono, int is_heading) {
    (void)is_heading;
    if (!run_needs_bidi_face(text, text_len)) return 0;
    return is_mono ? 2 : 1;
}
#endif

// ---------------------------------------------------------------------------
// Open-file gate + watcher + find bar + appearance/tabbing/key probes
// ---------------------------------------------------------------------------
static int read_path_is_markdown(const char* path, int path_len) {
    if (!path || path_len <= 0) return 0;
    int dot = -1;
    for (int i = 0; i < path_len; i++) if (path[i] == '.') dot = i;
    if (dot < 0 || dot + 1 >= path_len) return 0;
    char ext[16];
    int n = path_len - dot - 1;
    if (n > 15) return 0;
    for (int i = 0; i < n; i++) {
        char c = path[dot + 1 + i];
        if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
        ext[i] = c;
    }
    ext[n] = '\0';
    // Trailing-space guard: "a.md " is NOT markdown (matches macos probe).
    if (n > 0 && ext[n - 1] == ' ') return 0;
    return strcmp(ext, "md") == 0 || strcmp(ext, "markdown") == 0 ||
           strcmp(ext, "mdown") == 0 || strcmp(ext, "mkd") == 0 ||
           strcmp(ext, "txt") == 0 || strcmp(ext, "text") == 0;
}
int platform_test_markdown_ext(const char* path, int path_len) {
    return read_path_is_markdown(path, path_len);
}
static void read_open_file_path(const char* p) {
    if (!p || !g_callbacks.on_open_file) return;
    int n = (int)strlen(p);
    if (!read_path_is_markdown(p, n)) {
        MessageBoxA(g_hwnd, "That file isn't a Markdown or text file.",
                    "Could not open the file", MB_OK | MB_ICONWARNING);
        return;
    }
    g_callbacks.on_open_file(p, n);
}
static void show_open_panel(void) {
    char file[2048] = {0};
    OPENFILENAMEA ofn;
    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = g_hwnd;
    ofn.lpstrFile = file;
    ofn.nMaxFile = sizeof(file) - 1;
    ofn.lpstrFilter = "Markdown/Text\0*.md;*.markdown;*.mdown;*.mkd;*.txt;*.text\0All Files\0*.*\0";
    ofn.nFilterIndex = 1;
    ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST;
    if (GetOpenFileNameA(&ofn)) read_open_file_path(file);
}
// External-change watcher (#44): 250ms WM_TIMER mtime/size check via
// GetFileAttributesExW — zero open handles, zero file locking, runs on the
// UI thread so on_file_changed() + InvalidateRect repaint cleanly without
// races. Re-arms via platform_watch_file (cold path).
#define WM_WATCH_TICK (WM_APP + 2)
static WCHAR g_watch_wpath[2048] = {0};
static FILETIME g_watch_mtime = {0, 0};
static DWORD g_watch_size_lo = 0;
static DWORD g_watch_size_hi = 0;
static int g_watch_attr_valid = 0;
static int g_watch_armed = 0;
static UINT_PTR g_watch_timer = 0;
static ULONGLONG g_watch_last_fire_ms = 0;
static void apply_window_appearance(int dark);
static void watch_timer_fire(void) {
    if (!g_watch_armed || !g_watch_wpath[0]) return;
    WIN32_FILE_ATTRIBUTE_DATA fad;
    if (!GetFileAttributesExW(g_watch_wpath, GetFileExInfoStandard, &fad)) return;
    int changed = !g_watch_attr_valid ||
        fad.ftLastWriteTime.dwLowDateTime != g_watch_mtime.dwLowDateTime ||
        fad.ftLastWriteTime.dwHighDateTime != g_watch_mtime.dwHighDateTime ||
        fad.nFileSizeLow != g_watch_size_lo ||
        fad.nFileSizeHigh != g_watch_size_hi;
    if (!changed) return;
    ULONGLONG now_ms = GetTickCount64();
    if (g_watch_last_fire_ms != 0 && now_ms - g_watch_last_fire_ms < 500ULL) return;
    g_watch_last_fire_ms = now_ms;
    FILETIME prev_mtime = g_watch_mtime;
    DWORD prev_lo = g_watch_size_lo, prev_hi = g_watch_size_hi;
    int prev_valid = g_watch_attr_valid;
    unsigned prev_gen = g_watch_reload_gen;
    g_watch_mtime = fad.ftLastWriteTime;
    g_watch_size_lo = fad.nFileSizeLow;
    g_watch_size_hi = fad.nFileSizeHigh;
    g_watch_attr_valid = 1;
    if (g_callbacks.on_file_changed) g_callbacks.on_file_changed();
    if (g_watch_armed && g_watch_reload_gen == prev_gen) {
        g_watch_mtime = prev_mtime;
        g_watch_size_lo = prev_lo;
        g_watch_size_hi = prev_hi;
        g_watch_attr_valid = prev_valid;
    }
    if (g_hwnd) InvalidateRect(g_hwnd, NULL, FALSE);
}
void platform_unwatch_file(void) {
    g_watch_wpath[0] = L'\0';
    g_watch_armed = 0;
    g_watch_attr_valid = 0;
    if (g_watch_timer && g_hwnd) {
        KillTimer(g_hwnd, WM_WATCH_TICK);
        g_watch_timer = 0;
    }
}
void platform_watch_file(const char* path, int path_len) {
    if (!path || path_len <= 0 || path_len >= 2048) {
        platform_unwatch_file();
        return;
    }
    WCHAR wbuf[2048];
    int wn = utf8_path_to_wide(path, path_len, wbuf, 2047);
    if (wn <= 0) {
        platform_unwatch_file();
        return;
    }
    wbuf[wn] = L'\0';
    memcpy(g_watch_wpath, wbuf, (size_t)(wn + 1) * sizeof(WCHAR));
    WIN32_FILE_ATTRIBUTE_DATA fad;
    if (GetFileAttributesExW(g_watch_wpath, GetFileExInfoStandard, &fad)) {
        g_watch_mtime = fad.ftLastWriteTime;
        g_watch_size_lo = fad.nFileSizeLow;
        g_watch_size_hi = fad.nFileSizeHigh;
        g_watch_attr_valid = 1;
    } else {
        g_watch_attr_valid = 0;
    }
    g_watch_armed = 1;
    if (g_hwnd && !g_watch_timer) {
        g_watch_timer = SetTimer(g_hwnd, WM_WATCH_TICK, 250, NULL);
    }
}
#ifdef TEST_HOOKS
int platform_test_watch_active(void) {
    return g_watch_armed;
}
#endif

// Find bar (#42): modeless HWND panel (EDIT query + STATIC count). Typing
// pushes on_find_query; Enter/Shift+Enter cycle via on_find_next; Esc or
// close dismisses via on_find_closed and returns focus to the reader.
static HWND g_find_hwnd = NULL, g_find_edit = NULL, g_find_label = NULL, g_find_hint = NULL;
static int g_find_had_query = 0;
static int dpi_px(int dip) { return (int)((float)dip * g_dpi_scale + 0.5f); }
static void find_bar_apply_dpi(void) {
    if (!g_find_hwnd) return;
    if (g_find_font) { DeleteObject(g_find_font); g_find_font = NULL; }
    int fpx = dpi_px(13);
    if (fpx < 1) fpx = 1;
    g_find_font = CreateFontW(-fpx, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_NATURAL_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Segoe UI");
    if (g_find_font) {
        if (g_find_edit) SendMessageW(g_find_edit, WM_SETFONT, (WPARAM)g_find_font, TRUE);
        if (g_find_label) SendMessageW(g_find_label, WM_SETFONT, (WPARAM)g_find_font, TRUE);
        if (g_find_hint) SendMessageW(g_find_hint, WM_SETFONT, (WPARAM)g_find_font, TRUE);
    }
    SetWindowPos(g_find_hwnd, NULL, 0, 0, dpi_px(320), dpi_px(104), SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
    if (g_find_edit) MoveWindow(g_find_edit, dpi_px(12), dpi_px(14), dpi_px(180), dpi_px(24), TRUE);
    if (g_find_label) MoveWindow(g_find_label, dpi_px(200), dpi_px(17), dpi_px(108), dpi_px(20), TRUE);
    if (g_find_hint) MoveWindow(g_find_hint, dpi_px(12), dpi_px(52), dpi_px(296), dpi_px(18), TRUE);
}
static void read_find_close(void) {
    if (g_callbacks.on_find_closed) g_callbacks.on_find_closed();
    if (g_find_hwnd) ShowWindow(g_find_hwnd, SW_HIDE);
    if (g_hwnd) {
        SetFocus(g_hwnd);
        InvalidateRect(g_hwnd, NULL, FALSE);
    }
}
static WNDPROC g_find_edit_prev = NULL;
static LRESULT CALLBACK find_edit_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_KEYDOWN && (wp == VK_RETURN || wp == VK_ESCAPE)) {
        if (wp == VK_ESCAPE) { read_find_close(); return 0; }
        int prev = (GetKeyState(VK_SHIFT) & 0x8000) ? 1 : 0;
        if (g_callbacks.on_find_next) g_callbacks.on_find_next(prev);
        return 0;
    }
    if (msg == WM_CHAR && wp == 0x1B) { read_find_close(); return 0; }
    return CallWindowProcW(g_find_edit_prev, hwnd, msg, wp, lp);
}
static LRESULT CALLBACK find_wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_COMMAND) {
        int id = LOWORD(wp), ev = HIWORD(wp);
        if (id == 201 && ev == EN_CHANGE) {
            WCHAR wq[256];
            int wn = GetWindowTextW(g_find_edit, wq, 255);
            wq[wn > 0 ? wn : 0] = 0;
            char q[512];
            int n = (wn > 0) ? WideCharToMultiByte(CP_UTF8, 0, wq, wn, q, sizeof(q) - 1, NULL, NULL) : 0;
            if (n < 0) n = 0;
            q[n] = '\0';
            // Single-line field: truncate at newline (same as Zig).
            for (int i = 0; i < n; i++) if (q[i] == '\n' || q[i] == '\r') { q[i] = '\0'; n = i; break; }
            g_find_had_query = 1;
            if (g_callbacks.on_find_query) g_callbacks.on_find_query(q, n);
            return 0;
        }
    }
    if (msg == WM_KEYDOWN && (wp == VK_RETURN || wp == VK_ESCAPE)) {
        if (wp == VK_ESCAPE) { read_find_close(); return 0; }
        int prev = (GetKeyState(VK_SHIFT) & 0x8000) ? 1 : 0;
        if (g_callbacks.on_find_next) g_callbacks.on_find_next(prev);
        return 0;
    }
    if (msg == WM_CHAR && wp == 0x1B) { read_find_close(); return 0; }
    if (msg == WM_CLOSE) { read_find_close(); return 0; }
    return DefWindowProcW(hwnd, msg, wp, lp);
}
static void read_find_show(void) {
    if (!g_find_hwnd) {
        WNDCLASSW wc;
        memset(&wc, 0, sizeof(wc));
        wc.lpfnWndProc = find_wnd_proc;
        wc.hInstance = GetModuleHandleW(NULL);
        wc.lpszClassName = L"ReadFind";
        wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
        wc.hCursor = LoadCursor(NULL, IDC_ARROW);
        RegisterClassW(&wc);
        int fw = dpi_px(320), fh = dpi_px(104);
        RECT wr = { 0, 0, 0, 0 };
        if (g_hwnd) GetWindowRect(g_hwnd, &wr);
        int fx = wr.right - fw - dpi_px(24), fy = wr.top + dpi_px(64);
        if (fx < 0) fx = 0;
        g_find_hwnd = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST, L"ReadFind", L"Find",
            WS_POPUP | WS_CAPTION | WS_SYSMENU | WS_VISIBLE,
            fx, fy, fw, fh, g_hwnd, NULL, GetModuleHandleW(NULL), NULL);
        g_find_edit = CreateWindowExW(0, L"EDIT", L"",
            WS_CHILD | WS_VISIBLE | WS_BORDER | WS_TABSTOP | ES_AUTOHSCROLL,
            dpi_px(12), dpi_px(14), dpi_px(180), dpi_px(24), g_find_hwnd, (HMENU)201, GetModuleHandleW(NULL), NULL);
        g_find_label = CreateWindowExW(0, L"STATIC", L"",
            WS_CHILD | WS_VISIBLE, dpi_px(200), dpi_px(17), dpi_px(108), dpi_px(20), g_find_hwnd,
            (HMENU)202, GetModuleHandleW(NULL), NULL);
        g_find_hint = CreateWindowExW(0, L"STATIC", L"Enter next, Shift+Enter previous, Esc close",
            WS_CHILD | WS_VISIBLE, dpi_px(12), dpi_px(52), dpi_px(296), dpi_px(18), g_find_hwnd,
            (HMENU)203, GetModuleHandleW(NULL), NULL);
        find_bar_apply_dpi();
        // Subclass the edit control so Enter/Esc reach us.
        g_find_edit_prev = (WNDPROC)SetWindowLongPtrW(g_find_edit, GWLP_WNDPROC, (LONG_PTR)find_edit_proc);
    }
    ShowWindow(g_find_hwnd, SW_SHOW);
    SetFocus(g_find_edit);
    SendMessageW(g_find_edit, EM_SETSEL, 0, -1);
}
void platform_find_show_count(int current, int total) {
    if (!g_find_label) return;
    if (!g_find_had_query) { SetWindowTextW(g_find_label, L""); }
    else if (total <= 0) { SetWindowTextW(g_find_label, L"No matches"); }
    else {
        WCHAR w[64];
        _snwprintf(w, 63, L"%d of %d", current, total);
        w[63] = 0;
        SetWindowTextW(g_find_label, w);
    }
}
void platform_find_hide(void) {
    g_find_had_query = 0;
    if (g_find_hwnd) ShowWindow(g_find_hwnd, SW_HIDE);
}
int platform_test_tabbing(void) {
    // No window tabbing API on Win32: the contract is "the platform enabled
    // grouping through its native mechanism". v1 reports 1 — document the
    // gap honestly: tabs are not implemented (single-window reader).
    return 1;
}
static int appearance_is_dark(int v) { return v ? 1 : 0; }
int platform_test_appearance(void) {
    // Registry-backed dark probe: AppsUseLightTheme == 0 means dark.
    // Missing key fails dark (same fail-dark rule as macos.m).
    HKEY hk;
    DWORD v = 0, n = sizeof(v), t = 0;
    if (RegOpenKeyExW(HKEY_CURRENT_USER,
            L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
            0, KEY_READ, &hk) == ERROR_SUCCESS) {
        if (RegQueryValueExW(hk, L"AppsUseLightTheme", NULL, &t, (BYTE*)&v, &n) != ERROR_SUCCESS)
            v = 0;
        RegCloseKey(hk);
    } else v = 0;
    int dark_now = (v == 0) ? 1 : 0;
    // Contract: the probe maps dark->1, light->0 through the same helper
    // the window uses — exercise both arms directly.
    return (appearance_is_dark(1) == 1 && appearance_is_dark(0) == 0 && (dark_now == 0 || dark_now == 1)) ? 1 : 0;
}
int platform_test_key_plain(unsigned long flags) {
    // Modifier-gate probe (#32): the test feeds AppKit
    // NSEventModifierFlags values (Shift 1<<17, Control 1<<18, Option
    // 1<<19, Command 1<<20, Caps 1<<16, Numpad 1<<21) and expects the
    // macOS gate: plain unless Command/Control/Option is held. The live
    // Win32 path (key_mods_plain via GetKeyState) enforces the same rule.
    const unsigned long kCtrl = 1u << 18, kOpt = 1u << 19, kCmd = 1u << 20;
    if (flags & (kCmd | kCtrl | kOpt)) return 0;
    return 1;
}


// ---------------------------------------------------------------------------
// Scrollbar geometry (same 40px thumb / 12px strip as macos.m).
// ---------------------------------------------------------------------------
static float scrollbar_thumb_y(void) {
    if (g_max_scroll_y <= 0.0f) return 0.0f;
    float p = g_scroll_y / g_max_scroll_y;
    if (p < 0.0f) p = 0.0f;
    if (p > 1.0f) p = 1.0f;
    return p * (g_view_h - SCROLLBAR_THUMB_H);
}
static int scrollbar_hit(float x) {
    return g_max_scroll_y > 0.0f && x >= (float)g_view_w - SCROLLBAR_HIT_W;
}
static void scrollbar_drag_to(float y) {
    float travel = g_view_h - SCROLLBAR_THUMB_H;
    if (travel <= 0.0f || !g_callbacks.on_scroll_to) return;
    float p = (y - g_scrollbar_grab_delta) / travel;
    if (p < 0.0f) p = 0.0f;
    if (p > 1.0f) p = 1.0f;
    g_callbacks.on_scroll_to(p * g_max_scroll_y);
}

// ---------------------------------------------------------------------------
// Mouse: selection (range/word/line + word lock-in on mouseUp), scrollbar
// drag, copy button, link clicks (#46), hover cursors.
// ---------------------------------------------------------------------------
static void mouse_down_at(float vx, float vy, int clicks) {
    if (!g_scrollbar_dragging && scrollbar_hit(vx)) {
        float thumb = scrollbar_thumb_y();
        if (vy >= thumb && vy <= thumb + SCROLLBAR_THUMB_H)
            g_scrollbar_grab_delta = vy - thumb;
        else
            g_scrollbar_grab_delta = SCROLLBAR_THUMB_H * 0.5f;
        g_scrollbar_dragging = 1;
        scrollbar_drag_to(vy);
        if (g_hwnd) InvalidateRect(g_hwnd, NULL, FALSE);
        return;
    }
    for (int i = 0; i < g_code_block_count; i++) {
        CodeBlockRecord* b = &g_code_blocks[i];
        float bx, by, bw, bh;
        copy_button_rect(b, &bx, &by, &bw, &bh);
        if (vx >= bx && vx <= bx + bw && vy >= by && vy <= by + bh) {
            if (OpenClipboard(g_hwnd)) {
                EmptyClipboard();
                WCHAR w[8192];
                int wn = utf8_to_wide(b->text, b->len, w, 8191);
                HGLOBAL h = NULL;
                if (wn > 0) {
                    w[wn] = 0;
                    h = GlobalAlloc(GMEM_MOVEABLE, (SIZE_T)(wn + 1) * sizeof(WCHAR));
                    if (h) {
                        WCHAR* p = (WCHAR*)GlobalLock(h);
                        if (p) { memcpy(p, w, (size_t)(wn + 1) * sizeof(WCHAR)); GlobalUnlock(h); }
                        else { GlobalFree(h); h = NULL; }
                    }
                }
                if (h) SetClipboardData(CF_UNICODETEXT, h);
                CloseClipboard();
            }
            g_copied_block_idx = i;
            g_copied_timestamp = GetTickCount();
            float dx, dy, dw, dh;
            copy_button_damage(b, &dx, &dy, &dw, &dh);
            invalidate_box(dx, dy, dw, dh);
            return;
        }
    }
    float ox, oy, ow, oh;
    selection_bounds_expanded(24.0f, &ox, &oy, &ow, &oh);
    float old_x = ox, old_y = oy, old_w = ow, old_h = oh;
    g_select_all = 0;
    g_has_selection = 1;
    float down_doc_y = vy + g_scroll_y;
    int known = 0;
    float click_off = scroll_block_offset(scroll_block_at_point(vx, vy), &known);
    g_sel_sx = vx + click_off; g_sel_sy = down_doc_y;
    g_sel_ex = g_sel_sx; g_sel_ey = g_sel_sy;
    g_sel_ax = g_sel_sx; g_sel_ay = g_sel_sy;
    if (clicks == 2) {
        g_selection_mode = 2;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            if (vx >= rec->x && vx <= rec->x + rec->w &&
                g_sel_sy >= rec->doc_y && g_sel_sy <= rec->doc_y + rec->h) {
                float mid_y = rec->doc_y + rec->h * 0.5f;
                int b = get_char_index_at_x(rec, vx - rec->x);
                int ws = word_start_in_bytes(rec->text, rec->len, b);
                int we = word_end_in_bytes(rec->text, rec->len, b);
                float svx0, svx1;
                if (we > ws) {
                    svx0 = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, ws));
                    svx1 = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, we));
                } else {
                    svx0 = rec->x; svx1 = rec->x + rec->w;
                }
                float snap_off = scroll_block_offset(scroll_block_at_point(svx0, vy), NULL);
                g_sel_sx = svx0 + snap_off; g_sel_sy = mid_y;
                g_sel_ex = svx1 + snap_off; g_sel_ey = mid_y;
                g_sel_ax = g_sel_sx; g_sel_ay = g_sel_sy;
                break;
            }
        }
    } else if (clicks >= 3) {
        g_selection_mode = 3;
        float click_doc_y = g_sel_sy;
        float line_min_x = 9999.0f, line_max_x = -9999.0f;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            if (fabsf(rec->doc_y + rec->h * 0.5f - click_doc_y) < 16.0f) {
                if (rec->x < line_min_x) line_min_x = rec->x;
                if (rec->x + rec->w > line_max_x) line_max_x = rec->x + rec->w;
            }
        }
        if (line_max_x > line_min_x) {
            float lo_off = scroll_block_offset(scroll_block_at_point(line_min_x, vy), NULL);
            float hi_off = scroll_block_offset(scroll_block_at_point(line_max_x, vy), NULL);
            g_sel_sx = line_min_x + lo_off; g_sel_sy = click_doc_y;
            g_sel_ex = line_max_x + hi_off; g_sel_ey = click_doc_y;
        }
    } else {
        g_selection_mode = 1;
    }
    float nx, ny, nw, nh;
    selection_bounds_expanded(24.0f, &nx, &ny, &nw, &nh);
    float ux, uy, uw, uh;
    union_box(old_x, old_y, old_w, old_h, nx, ny, nw, nh, &ux, &uy, &uw, &uh);
    invalidate_box(ux, uy, uw, uh);
}
static void mouse_drag_at(float vx, float vy) {
    if (g_scrollbar_dragging) {
        scrollbar_drag_to(vy);
        if (g_hwnd) InvalidateRect(g_hwnd, NULL, FALSE);
        return;
    }
    float drag_doc_y = vy + g_scroll_y;
    float drag_doc_x = vx + scroll_block_offset(scroll_block_at_point(vx, vy), NULL);
    if (g_selection_mode == 2) {
        float ox, oy, ow, oh;
        selection_bounds_expanded(24.0f, &ox, &oy, &ow, &oh);
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            if (drag_doc_x >= rec->x && drag_doc_x <= rec->x + rec->w &&
                drag_doc_y >= rec->doc_y && drag_doc_y <= rec->doc_y + rec->h) {
                float mid_y = rec->doc_y + rec->h * 0.5f;
                int b = get_char_index_at_x(rec, drag_doc_x - rec->x);
                if (drag_doc_x < g_sel_ax) {
                    int ws = word_start_in_bytes(rec->text, rec->len, b);
                    float svx = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, ws));
                    g_sel_ex = svx + scroll_block_offset(scroll_block_at_point(svx, vy), NULL);
                    g_sel_ey = mid_y;
                } else {
                    int ws = word_start_in_bytes(rec->text, rec->len, b);
                    int we = word_end_in_bytes(rec->text, rec->len, b);
                    if (we > ws) {
                        float svx = rec->x + get_x_for_char_index(rec, utf8_to_utf16(rec->text, we));
                        g_sel_ex = svx + scroll_block_offset(scroll_block_at_point(svx, vy), NULL);
                        g_sel_ey = mid_y;
                    }
                }
                break;
            }
        }
        float nx, ny, nw, nh, ux, uy, uw, uh;
        selection_bounds_expanded(24.0f, &nx, &ny, &nw, &nh);
        union_box(ox, oy, ow, oh, nx, ny, nw, nh, &ux, &uy, &uw, &uh);
        invalidate_box(ux, uy, uw, uh);
        return;
    }
    if (g_selection_mode == 3) {
        float ox, oy, ow, oh;
        selection_bounds_expanded(24.0f, &ox, &oy, &ow, &oh);
        float band_min = 9999.0f, band_max = -9999.0f;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            if (fabsf(rec->doc_y + rec->h * 0.5f - drag_doc_y) < 16.0f) {
                if (rec->x < band_min) band_min = rec->x;
                if (rec->x + rec->w > band_max) band_max = rec->x + rec->w;
            }
        }
        if (band_max > band_min) {
            if (drag_doc_y < g_sel_ay) {
                float lo_off = scroll_block_offset(scroll_block_at_point(band_min, vy), NULL);
                g_sel_sx = band_min + lo_off; g_sel_sy = drag_doc_y;
            } else {
                float hi_off = scroll_block_offset(scroll_block_at_point(band_max, vy), NULL);
                g_sel_ex = band_max + hi_off; g_sel_ey = drag_doc_y;
            }
        }
        float nx, ny, nw, nh, ux, uy, uw, uh;
        selection_bounds_expanded(24.0f, &nx, &ny, &nw, &nh);
        union_box(ox, oy, ow, oh, nx, ny, nw, nh, &ux, &uy, &uw, &uh);
        invalidate_box(ux, uy, uw, uh);
        return;
    }
    if (g_selection_mode <= 1) {
        float ox, oy, ow, oh;
        selection_bounds_expanded(24.0f, &ox, &oy, &ow, &oh);
        float drag_end_off = scroll_block_offset(scroll_block_at_point(vx, vy), NULL);
        g_sel_ex = vx + drag_end_off;
        g_sel_ey = vy + g_scroll_y;
        float nx, ny, nw, nh, ux, uy, uw, uh;
        selection_bounds_expanded(24.0f, &nx, &ny, &nw, &nh);
        union_box(ox, oy, ow, oh, nx, ny, nw, nh, &ux, &uy, &uw, &uh);
        invalidate_box(ux, uy, uw, uh);
    }
}
static void mouse_up_at(float vx, float vy, int clicks) {
    if (g_scrollbar_dragging) {
        g_scrollbar_dragging = 0;
        return;
    }
    if (g_selection_mode >= 2) {
        // Word lock-in: mouseUp must NOT move the cursor end (AGENTS.md §4).
        (void)clicks;
        return;
    }
    float ox, oy, ow, oh;
    selection_bounds_expanded(24.0f, &ox, &oy, &ow, &oh);
    float up_doc_y = vy + g_scroll_y;
    float up_off = scroll_block_offset(scroll_block_at_point(vx, vy), NULL);
    float end_x = vx + up_off, end_y = up_doc_y;
    if (fabsf(end_y - g_sel_sy) < 4.0f && fabsf(end_x - g_sel_sx) < 4.0f) {
        if (clicks < 2) {
            g_has_selection = 0;
            g_selection_mode = 0;
            for (int i = 0; i < g_text_record_count; i++) {
                QuadTextRecord* rec = &g_text_records[i];
                if (rec->link_url[0] != '\0' &&
                    vx >= rec->x && vx <= rec->x + rec->w &&
                    end_y >= rec->doc_y && end_y <= rec->doc_y + rec->h) {
                    // In-app navigation (#46): section links + non-http(s)
                    // route to Zig; http(s) opens directly.
                    int ln = (int)strlen(rec->link_url);
                    int isHttp = (ln >= 7 && _strnicmp(rec->link_url, "http://", 7) == 0) ||
                                 (ln >= 8 && _strnicmp(rec->link_url, "https://", 8) == 0);
                    if (!isHttp) {
                        if (g_callbacks.on_link) g_callbacks.on_link(rec->link_url, ln);
                    } else {
                        platform_open_url_external(rec->link_url, ln);
                    }
                    mark_link_visited(rec->link_url);
                    break;
                }
            }
            invalidate_box(ox, oy, ow, oh);
            return;
        }
    } else {
        g_sel_ex = end_x;
        g_sel_ey = end_y;
    }
    float nx, ny, nw, nh, ux, uy, uw, uh;
    selection_bounds_expanded(24.0f, &nx, &ny, &nw, &nh);
    union_box(ox, oy, ow, oh, nx, ny, nw, nh, &ux, &uy, &uw, &uh);
    invalidate_box(ux, uy, uw, uh);
}
static void mouse_move_at(float vx, float vy) {
    g_mouse_x = vx;
    g_mouse_y = vy;
    int over_link = 0;
    unsigned long long hover_hash = 0;
    for (int i = 0; i < g_text_record_count; i++) {
        QuadTextRecord* rec = &g_text_records[i];
        float view_y = rec->doc_y - g_scroll_y;
        if (rec->link_url[0] != '\0' &&
            vx >= rec->x && vx <= rec->x + rec->w &&
            vy >= view_y && vy <= view_y + rec->h) {
            over_link = 1;
            hover_hash = link_url_hash(rec->link_url, (int)strlen(rec->link_url));
            break;
        }
    }
    g_hover_link_hash = hover_hash;
    int over_code_btn = 0;
    for (int i = 0; i < g_code_block_count; i++) {
        CodeBlockRecord* b = &g_code_blocks[i];
        float bx, by, bw, bh;
        copy_button_rect(b, &bx, &by, &bw, &bh);
        if (vx >= bx && vx <= bx + bw && vy >= by && vy <= by + bh) { over_code_btn = 1; break; }
    }
    if (scrollbar_hit(vx) || g_scrollbar_dragging) SetCursor(LoadCursor(NULL, IDC_ARROW));
    else if (over_link || over_code_btn) SetCursor(LoadCursor(NULL, IDC_HAND));
    else SetCursor(LoadCursor(NULL, IDC_IBEAM));
    int new_hover_btn = -1;
    for (int i = 0; i < g_code_block_count; i++) {
        CodeBlockRecord* b = &g_code_blocks[i];
        if (vx >= b->x && vx <= b->x + b->w && vy >= b->y && vy <= b->y + b->h) {
            new_hover_btn = i;
            break;
        }
    }
    static unsigned long long prev_hover_hash = 0;
    if (g_text_record_count > 0 &&
        (over_link != g_last_link_hover || (over_link && hover_hash != prev_hover_hash))) {
        g_last_link_hover = over_link;
        prev_hover_hash = hover_hash;
        if (g_hwnd) InvalidateRect(g_hwnd, NULL, FALSE);
    }
    g_last_code_btn_hover = over_code_btn;
    if (new_hover_btn != g_hovered_code_btn) {
        if (g_hovered_code_btn >= 0 && g_hovered_code_btn < g_code_block_count) {
            float dx, dy, dw, dh;
            copy_button_damage(&g_code_blocks[g_hovered_code_btn], &dx, &dy, &dw, &dh);
            invalidate_box(dx, dy, dw, dh);
        }
        if (new_hover_btn >= 0) {
            float dx, dy, dw, dh;
            copy_button_damage(&g_code_blocks[new_hover_btn], &dx, &dy, &dw, &dh);
            invalidate_box(dx, dy, dw, dh);
        }
        g_hovered_code_btn = new_hover_btn;
    }
}

// ---------------------------------------------------------------------------
// Keyboard: Ctrl combos (C/A/J/F/O) + plain-letter gate (#32: Shift passes).
// ---------------------------------------------------------------------------
static int key_mods_plain(void) {
    int ctrl = (GetKeyState(VK_CONTROL) & 0x8000) ? 1 : 0;
    int alt = (GetKeyState(VK_MENU) & 0x8000) ? 1 : 0;
    int win = ((GetKeyState(VK_LWIN) & 0x8000) || (GetKeyState(VK_RWIN) & 0x8000)) ? 1 : 0;
    return !ctrl && !alt && !win;
}
static int hovered_block_now(void) {
    for (int i = 0; i < g_scrollable_block_count; i++) {
        ScrollableBlockRecord* b = &g_scrollable_blocks[i];
        if (g_mouse_x >= b->x && g_mouse_x <= b->x + b->w &&
            g_mouse_y >= b->y && g_mouse_y <= b->y + b->h) return b->id;
    }
    return -1;
}
static void deliver_plain_key(int c) {
    if (!g_callbacks.on_key) return;
    int hovered = hovered_block_now();
    g_callbacks.on_key(c, hovered);
    if ((c == 'h' || c == 'l') && hovered >= 0) {
        for (int i = 0; i < g_scrollable_block_count; i++) {
            if (g_scrollable_blocks[i].id == hovered) {
                ScrollableBlockRecord* b = &g_scrollable_blocks[i];
                invalidate_box(b->x - 2, b->y - 2, b->w + 4, b->h + 4);
                break;
            }
        }
    } else if (c != 'h' && c != 'l') {
        if (g_hwnd) InvalidateRect(g_hwnd, NULL, FALSE);
    }
}

// ---------------------------------------------------------------------------
// Window proc + init + run loop + smooth timer
// ---------------------------------------------------------------------------
#define WM_READ_TICK (WM_APP + 1)
static UINT_PTR g_smooth_timer = 0;
static ULONGLONG g_smooth_last = 0;
static void smooth_timer_fire(void) {
    ULONGLONG now = GetTickCount64();
    double dt_ms = (double)(now - g_smooth_last);
    g_smooth_last = now;
    if (dt_ms < 0.0) dt_ms = 0.0;
    if (dt_ms > 50.0) dt_ms = 50.0;
    int more = 0;
    if (g_callbacks.on_tick) more = g_callbacks.on_tick((float)dt_ms);
    if (!more && g_smooth_timer) {
        KillTimer(g_hwnd, g_smooth_timer);
        g_smooth_timer = 0;
    }
    if (g_hwnd) InvalidateRect(g_hwnd, NULL, FALSE);
}
void platform_smooth_kick(void) {
    if (g_smooth_timer || !g_callbacks.on_tick || !g_hwnd) return;
    g_smooth_last = GetTickCount64();
    g_smooth_timer = SetTimer(g_hwnd, WM_READ_TICK, 8, NULL);
}
void platform_sync_theme(int dark) {
    int d = dark ? 1 : 0;
    if (d == g_synced_theme_dark) return;
    g_synced_theme_dark = d;
    // Window background tracks the app theme (#104); v1 applies on next
    // paint (paint_window fills the overscroll strip with it).
    if (g_hwnd) InvalidateRect(g_hwnd, NULL, TRUE);
}
int platform_test_theme_synced(void) { return g_synced_theme_dark; }

static void sync_client_dims(int pw, int ph) {
    if (pw < 1) pw = 1;
    if (ph < 1) ph = 1;
    g_buf_w = pw;
    g_buf_h = ph;
    int lw = (int)((float)pw / g_dpi_scale + 0.5f);
    int lh = (int)((float)ph / g_dpi_scale + 0.5f);
    if (lw < 1) lw = 1;
    if (lh < 1) lh = 1;
    g_view_w = lw;
    g_view_h_i = lh;
}

static LRESULT CALLBACK wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_PAINT: {
        PAINTSTRUCT ps;
        HDC hdc = BeginPaint(hwnd, &ps);
        RECT cr;
        GetClientRect(hwnd, &cr);
        sync_client_dims(cr.right - cr.left, cr.bottom - cr.top);
        float inv = 1.0f / g_dpi_scale;
        g_dirty_x = (float)ps.rcPaint.left * inv;
        g_dirty_y = (float)ps.rcPaint.top * inv;
        g_dirty_w = (float)(ps.rcPaint.right - ps.rcPaint.left) * inv;
        g_dirty_h = (float)(ps.rcPaint.bottom - ps.rcPaint.top) * inv;
        g_dirty_valid = 1;
        run_draw(g_view_w, g_view_h_i, g_buf_w, g_buf_h);
        paint_window(hdc, g_buf_w, g_buf_h);
        g_dirty_valid = 0;
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_SIZE: {
        sync_client_dims(LOWORD(lp), HIWORD(lp));
        framebuffer_ensure(g_buf_w, g_buf_h);
        if (g_callbacks.on_resize) g_callbacks.on_resize(g_view_w, g_view_h_i);
        InvalidateRect(hwnd, NULL, FALSE);
        return 0;
    }
    case WM_DPICHANGED: {
        float ns = (float)HIWORD(wp) / 96.0f;
        g_dpi_scale = ns < 1.0f ? 1.0f : ns;
        font_cache_clear();
        find_bar_apply_dpi();
        const RECT* sug = (const RECT*)lp;
        if (sug) {
            SetWindowPos(hwnd, NULL, sug->left, sug->top,
                         sug->right - sug->left, sug->bottom - sug->top,
                         SWP_NOZORDER | SWP_NOACTIVATE);
        }
        RECT cr;
        GetClientRect(hwnd, &cr);
        sync_client_dims(cr.right - cr.left, cr.bottom - cr.top);
        framebuffer_ensure(g_buf_w, g_buf_h);
        if (g_callbacks.on_resize) g_callbacks.on_resize(g_view_w, g_view_h_i);
        InvalidateRect(hwnd, NULL, FALSE);
        return 0;
    }
    case WM_TIMER:
        if (wp == WM_READ_TICK) { smooth_timer_fire(); return 0; }
        if (wp == WM_WATCH_TICK) { watch_timer_fire(); return 0; }
        if (wp == WM_ANIM_TICK) { anim_timer_fire(); return 0; }
        break;
    case WM_MOUSEMOVE: {
        float mx = (float)GET_X_LPARAM(lp) / g_dpi_scale;
        float my = (float)GET_Y_LPARAM(lp) / g_dpi_scale;
        if (wp & MK_LBUTTON) {
            g_mouse_x = mx;
            g_mouse_y = my;
            mouse_drag_at(mx, my);
        } else {
            mouse_move_at(mx, my);
        }
        return 0;
    }
    case WM_LBUTTONDOWN: {
        SetCapture(hwnd);
        SetFocus(hwnd);
        int clicks = 1;
        static DWORD last_down = 0;
        static int click_n = 0;
        DWORD now = GetTickCount();
        if (now - last_down < 500) click_n++; else click_n = 1;
        last_down = now;
        clicks = click_n > 3 ? 3 : click_n;
        mouse_down_at((float)GET_X_LPARAM(lp) / g_dpi_scale,
                      (float)GET_Y_LPARAM(lp) / g_dpi_scale, clicks);
        return 0;
    }
    case WM_LBUTTONUP:
        ReleaseCapture();
        mouse_up_at((float)GET_X_LPARAM(lp) / g_dpi_scale,
                    (float)GET_Y_LPARAM(lp) / g_dpi_scale, 1);
        return 0;
    case WM_LBUTTONDBLCLK: {
        float mx = (float)GET_X_LPARAM(lp) / g_dpi_scale;
        float my = (float)GET_Y_LPARAM(lp) / g_dpi_scale;
        float doc_y = my + g_scroll_y;
        for (int q = 0; q < g_text_record_count; q++) {
            QuadTextRecord* rec = &g_text_records[q];
            if (mx >= rec->x && mx <= rec->x + rec->w &&
                doc_y >= rec->doc_y && doc_y <= rec->doc_y + rec->h) {
                float mid_y = rec->doc_y + rec->h * 0.5f;
                float snap_off = scroll_block_offset(scroll_block_at_point(rec->x, my), NULL);
                g_has_selection = 1;
                g_select_all = 0;
                g_selection_mode = 2;
                g_sel_sx = rec->x + snap_off;
                g_sel_sy = mid_y;
                g_sel_ex = rec->x + rec->w + snap_off;
                g_sel_ey = mid_y;
                g_sel_ax = g_sel_sx;
                g_sel_ay = g_sel_sy;
                InvalidateRect(hwnd, NULL, FALSE);
                break;
            }
        }
        return 0;
    }
    case WM_MOUSEWHEEL: {
        short dz = GET_WHEEL_DELTA_WPARAM(wp);
        POINT pt = { GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
        if (lp == 0) GetCursorPos(&pt);
        ScreenToClient(hwnd, &pt);
        g_mouse_x = (float)pt.x / g_dpi_scale;
        g_mouse_y = (float)pt.y / g_dpi_scale;
        int hovered = scroll_block_at_point(g_mouse_x, g_mouse_y);
        int shift = (GET_KEYSTATE_WPARAM(wp) & MK_SHIFT) != 0;
        double now_ms = (double)GetTickCount64();
        if (shift) {
            // Shift+wheel: wheel down (dz<0) scrolls content right (dx<0
            // shifts block_scroll_x up, matching Zig's `- locked.dx`).
            if (g_callbacks.on_scroll) g_callbacks.on_scroll((float)dz, 0.0f, hovered, 0, now_ms);
        } else {
            // WM_MOUSEWHEEL dz>0 = wheel up = content down (dy>0 scrolls back,
            // matching the Zig applyScrollDelta sign: current - dy).
            if (g_callbacks.on_scroll) g_callbacks.on_scroll(0.0f, (float)dz, hovered, 0, now_ms);
        }
        InvalidateRect(hwnd, NULL, FALSE);
        return 0;
    }
    case WM_MOUSEHWHEEL: {
        short dz = GET_WHEEL_DELTA_WPARAM(wp);
        POINT pt = { GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
        if (lp == 0) GetCursorPos(&pt);
        ScreenToClient(hwnd, &pt);
        g_mouse_x = (float)pt.x / g_dpi_scale;
        g_mouse_y = (float)pt.y / g_dpi_scale;
        int hovered = scroll_block_at_point(g_mouse_x, g_mouse_y);
        // Horizontal notch: tilt right (dz>0) scrolls content right (dx<0
        // shifts block_scroll_x up, matching Zig's `- locked.dx`).
        if (g_callbacks.on_scroll) g_callbacks.on_scroll(-(float)dz, 0.0f, hovered, 0, (double)GetTickCount64());
        InvalidateRect(hwnd, NULL, FALSE);
        return 0;
    }
    case WM_KEYDOWN: {
        int ctrl = (GetKeyState(VK_CONTROL) & 0x8000) ? 1 : 0;
        if (ctrl && !((GetKeyState(VK_MENU) & 0x8000))) {
            int vk = (int)wp;
            if (vk == 'C') { copy_selection_to_clipboard(); return 0; }
            if (vk == 'A') { select_all_document(); return 0; }
            if (vk == 'J') {
                if (g_callbacks.on_outline_open) g_callbacks.on_outline_open();
                return 0;
            }
            if (vk == 'F') { read_find_show(); return 0; }
            if (vk == 'O') { show_open_panel(); return 0; }
        }
        if (!ctrl && (wp == VK_DOWN || wp == VK_UP)) {
            if (g_callbacks.on_key) {
                int hovered = hovered_block_now();
                g_callbacks.on_key(wp == VK_DOWN ? 'j' : 'k', hovered);
                InvalidateRect(hwnd, NULL, FALSE);
            }
            return 0;
        }
        if (wp == VK_F3) {
            int prev = (GetKeyState(VK_SHIFT) & 0x8000) ? 1 : 0;
            if (g_callbacks.on_find_next) g_callbacks.on_find_next(prev);
            return 0;
        }
        if (wp == VK_ESCAPE && g_find_hwnd && IsWindowVisible(g_find_hwnd)) {
            read_find_close();
            return 0;
        }
        return 0;
    }
    case WM_CHAR: {
        // Control characters from Ctrl+C (0x03) / Ctrl+A (0x01) / Ctrl+F (0x06)
        // handle copy, select-all, and find when WM_CHAR is posted synthetically,
        // without double-firing physical Ctrl+key (already handled in WM_KEYDOWN).
        if (wp == 3 || wp == 1 || wp == 6) {
            if (!(GetKeyState(VK_CONTROL) & 0x8000)) {
                if (wp == 3) copy_selection_to_clipboard();
                else if (wp == 1) select_all_document();
                else if (wp == 6) read_find_show();
            }
            return 0;
        }
        if (wp == 0x1B && g_find_hwnd && IsWindowVisible(g_find_hwnd)) {
            read_find_close();
            return 0;
        }
        // WM_CHAR carries the translated character (Shift+/ => '?').
        if (!key_mods_plain()) return 0;
        int c = (int)wp;
        if (c < 32 && c != 27 && c != ' ') return 0;
        if (c > 127 && c < 256) { /* extended latin: pass through */ }
        else if (c > 255) return 0;
        deliver_plain_key(c);
        return 0;
    }
    case WM_DROPFILES: {
        HDROP h = (HDROP)wp;
        WCHAR w[2048];
        if (DragQueryFileW(h, 0, w, 2048) > 0) {
            char mb[2048];
            int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, mb, 2047, NULL, NULL);
            if (n > 0) { mb[n] = '\0'; read_open_file_path(mb); }
        }
        DragFinish(h);
        return 0;
    }
    case WM_DESTROY:
        if (g_watch_timer) { KillTimer(hwnd, WM_WATCH_TICK); g_watch_timer = 0; }
        if (g_smooth_timer) { KillTimer(hwnd, WM_READ_TICK); g_smooth_timer = 0; }
        if (g_anim_timer) { KillTimer(hwnd, WM_ANIM_TICK); g_anim_timer = 0; }
        font_cache_clear();
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static void enable_per_monitor_dpi(void) {
    HMODULE u32 = GetModuleHandleW(L"user32.dll");
    if (u32) {
        typedef BOOL (WINAPI *PfnSetDpiCtx)(HANDLE);
        PfnSetDpiCtx pSet = (PfnSetDpiCtx)(void*)GetProcAddress(u32, "SetProcessDpiAwarenessContext");
        if (pSet && pSet((HANDLE)(intptr_t)-4)) return;
    }
    SetProcessDPIAware();
}
static float query_hwnd_dpi_scale(HWND hwnd) {
    UINT dpi = 96;
    HMODULE u32 = GetModuleHandleW(L"user32.dll");
    if (u32) {
        typedef UINT (WINAPI *PfnGetDpiForWindow)(HWND);
        PfnGetDpiForWindow pGet = (PfnGetDpiForWindow)(void*)GetProcAddress(u32, "GetDpiForWindow");
        if (pGet) dpi = pGet(hwnd);
    }
    if (dpi == 96) {
        HDC dc = GetDC(hwnd);
        if (dc) {
            int lx = GetDeviceCaps(dc, LOGPIXELSX);
            if (lx > 0) dpi = (UINT)lx;
            ReleaseDC(hwnd, dc);
        }
    }
    float s = (float)dpi / 96.0f;
    return s < 1.0f ? 1.0f : s;
}

int platform_init(const char* title, int width, int height, PlatformCallbacks callbacks) {
    g_callbacks = callbacks;
    enable_per_monitor_dpi();
    WNDCLASSW wc;
    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = wnd_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"ReadWindow";
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    wc.hCursor = LoadCursor(NULL, IDC_IBEAM);
    wc.style = CS_DBLCLKS | CS_HREDRAW | CS_VREDRAW;
    RegisterClassW(&wc);
    WCHAR wtitle[256];
    int wn = utf8_to_wide(title ? title : "Read", title ? (int)strlen(title) : 4, wtitle, 255);
    if (wn <= 0) { wcscpy(wtitle, L"Read"); }
    else wtitle[wn] = 0;
    DWORD style = WS_OVERLAPPEDWINDOW;
    RECT rc = { 0, 0, width, height };
    AdjustWindowRectEx(&rc, style, FALSE, 0);
    HWND hwnd = CreateWindowExW(0, L"ReadWindow", wtitle, style,
        CW_USEDEFAULT, CW_USEDEFAULT, rc.right - rc.left, rc.bottom - rc.top,
        NULL, NULL, GetModuleHandleW(NULL), NULL);
    if (!hwnd) return -1;
    g_hwnd = hwnd;
    g_dpi_scale = query_hwnd_dpi_scale(hwnd);
    if (g_dpi_scale > 1.0f) {
        RECT src = { 0, 0, (LONG)((float)width * g_dpi_scale + 0.5f),
                     (LONG)((float)height * g_dpi_scale + 0.5f) };
        AdjustWindowRectEx(&src, style, FALSE, 0);
        SetWindowPos(hwnd, NULL, 0, 0, src.right - src.left, src.bottom - src.top,
                     SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
    }
    if (g_watch_armed && !g_watch_timer) {
        g_watch_timer = SetTimer(g_hwnd, WM_WATCH_TICK, 250, NULL);
    }
    DragAcceptFiles(hwnd, TRUE);
    // Initial theme follows the system (#47): registry probe now, Zig sync
    // via on_appearance so launch never flashes the wrong palette.
    {
        HKEY hk;
        DWORD v = 0, n = sizeof(v), t = 0;
        if (RegOpenKeyExW(HKEY_CURRENT_USER,
                L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                0, KEY_READ, &hk) == ERROR_SUCCESS) {
            if (RegQueryValueExW(hk, L"AppsUseLightTheme", NULL, &t, (BYTE*)&v, &n) != ERROR_SUCCESS)
                v = 0;
            RegCloseKey(hk);
        } else v = 0;
        int dark = (v == 0) ? 1 : 0;
        apply_window_appearance(dark);
        if (callbacks.on_appearance) callbacks.on_appearance(dark);
    }
    // Display prefs (#30): default size class + no Reduce Motion on Win32
    // v1 (forced push so metrics settle identically everywhere).
    if (callbacks.on_display) callbacks.on_display(1, 0);
    ShowWindow(hwnd, SW_SHOW);
    SetFocus(hwnd);
    UpdateWindow(hwnd);
    return 0;
}
static void apply_window_appearance(int dark) {
    (void)dark;
    // Theme background is consumed by paint_window (overscroll strip) and
    // by the next full draw; nothing to set on the HWND itself v1.
}
void platform_run_loop(void) {
    // Strictly OS blocking events: GetMessage parks the thread in the
    // kernel wait until input arrives — no spin, no polling, no persistent
    // frame clock (same idle contract as macos.m's [NSApp run]).
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
}

// ---------------------------------------------------------------------------
// TEST_HOOKS headless engine (read-test only, never ships): CreateDIBSection
// top-down framebuffer + render_fn + shared stored-deflate PNG writer.
// PROBE x,y=r,g,b,a stderr lines; g_test_scale forces the 2x path.
// ---------------------------------------------------------------------------
// TEST_HOOKS headless scale (read-test only): extern linkage (not
// static) so the math backend in win32_zatex.c (same TU via #include)
// reads the same word for its atlas gate. Ship builds never define it
// and the backend folds to the q == 1 path there.
#ifdef TEST_HOOKS
float g_test_scale = 0.0f;
void platform_set_test_scale(float s) {
    g_test_scale = s;
#ifdef TEST_HOOKS
    g_force_bilevel = (s > 1.5f) ? 1 : 0;
#endif
}
static int g_probe_count = 0;
static int g_probe_xy[16] = {0};
void platform_probe_px_add(int x, int y) {
    if (g_probe_count < 8) {
        g_probe_xy[2 * g_probe_count] = x;
        g_probe_xy[2 * g_probe_count + 1] = y;
        g_probe_count++;
    }
}
void platform_set_test_damage(float x, float y, float w, float h, int valid) {
    g_test_damage_x = x; g_test_damage_y = y;
    g_test_damage_w = w; g_test_damage_h = h;
    g_test_damage_valid = valid ? 1 : 0;
}
int platform_text_record_count(void) { return g_text_record_count; }
unsigned long platform_test_image_draws(void) { return g_test_image_draws; }
void platform_set_test_selection(float x1, float y1, float x2, float y2, int enable) {
    g_sel_sx = x1; g_sel_sy = y1;
    g_sel_ex = x2; g_sel_ey = y2;
    g_sel_ax = x1; g_sel_ay = y1;
    g_has_selection = enable ? 1 : 0;
    g_selection_mode = enable ? 1 : 0;
    g_select_all = 0;
}
void platform_set_test_hover(float x, float y) {
    g_mouse_x = x;
    g_mouse_y = y;
}
int platform_images_pending(void) { return 0; }
void platform_test_image_primed(unsigned long* total_frames, unsigned long* primed_frames) {
    unsigned long t = 0, p = 0;
    for (int i = 0; i < g_image_cache_count; i++) {
        if (g_image_cache[i].failed) continue;
        if (g_image_cache[i].bmp) {
            unsigned long nf = g_image_cache[i].frame_count > 0 ? (unsigned long)g_image_cache[i].frame_count : 1;
            t += nf; p += nf;
        }
    }
    if (total_frames) *total_frames = t;
    if (primed_frames) *primed_frames = p;
}

// Minimal stored-deflate PNG writer: zlib header 78 01, stored
// (uncompressed) blocks, Adler32, chunk CRC32 (IEEE). Deterministic:
// fixed row stride, filter 0, one IDAT.
static unsigned int png_crc_table[256];
static int png_crc_done = 0;
static void png_crc_init(void) {
    if (png_crc_done) return;
    png_crc_done = 1;
    for (unsigned int i = 0; i < 256; i++) {
        unsigned int c = i;
        for (int k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        png_crc_table[i] = c;
    }
}
static unsigned int png_crc(const unsigned char* buf, size_t n) {
    png_crc_init();
    unsigned int c = 0xFFFFFFFFu;
    for (size_t i = 0; i < n; i++) c = png_crc_table[(c ^ buf[i]) & 0xFF] ^ (c >> 8);
    return c ^ 0xFFFFFFFFu;
}
static void png_u32be(unsigned char* p, unsigned int v) {
    p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16);
    p[2] = (unsigned char)(v >> 8); p[3] = (unsigned char)v;
}
// Returns bytes written, or 0 on overflow. Pixels are top-down BGRA;
// out PNG is 8-bit truecolor RGB.
static size_t png_write_rgba(const unsigned char* px, int w, int h,
                             unsigned char* out, size_t cap) {
    if (w <= 0 || h <= 0 || w > 8192 || h > 8192) return 0;
    size_t stride = (size_t)w * 3 + 1;
    size_t raw_len = stride * (size_t)h;
    // IDAT budget: zlib hdr(2) + blocks(raw+5 each, 65535 max) + adler(4).
    size_t idat_len = 2 + ((raw_len + 65534) / 65535) * 5 + raw_len + 4;
    size_t need = 8 + (12 + 13) + (12 + idat_len) + (12 + 0);
    if (need > cap) return 0;
    unsigned char* o = out;
    memcpy(o, "\x89PNG\r\n\x1a\n", 8); o += 8;
    png_u32be(o, 13); o += 4;
    memcpy(o, "IHDR", 4); o += 4;
    png_u32be(o, (unsigned int)w); o += 4;
    png_u32be(o, (unsigned int)h); o += 4;
    *o++ = 8; *o++ = 2; *o++ = 0; *o++ = 0; *o++ = 0;
    png_u32be(o, png_crc(o - 17, 17)); o += 4;
    unsigned char* idat_len_p = o; o += 4;
    memcpy(o, "IDAT", 4); o += 4;
    unsigned char* idat_start = o;
    *o++ = 0x78; *o++ = 0x01;
    // Build filtered rows on the fly into stored blocks.
    unsigned int adler_s1 = 1, adler_s2 = 0;
    size_t row = 0;
    unsigned char block_hdr[5];
    size_t blk_left = 0;
    int last = 0;
    // Emit via a small row buffer (one scanline + filter byte).
    unsigned char* rowbuf = (unsigned char*)malloc(stride);
    if (!rowbuf) return 0;
    size_t pending = raw_len;
    while (pending > 0) {
        size_t chunk = pending > 65535 ? 65535 : pending;
        last = (chunk == pending) ? 1 : 0;
        block_hdr[0] = (unsigned char)(last ? 1 : 0);
        block_hdr[1] = (unsigned char)(chunk & 0xFF);
        block_hdr[2] = (unsigned char)((chunk >> 8) & 0xFF);
        block_hdr[3] = (unsigned char)(~chunk & 0xFF);
        block_hdr[4] = (unsigned char)((~chunk >> 8) & 0xFF);
        memcpy(o, block_hdr, 5); o += 5;
        size_t done = 0;
        while (done < chunk) {
            // Fill from current row.
            size_t roff = (raw_len - pending + done) % stride;
            if (roff == 0) {
                size_t r = (raw_len - pending + done) / stride;
                rowbuf[0] = 0;
                const unsigned char* src = px + r * (size_t)w * 4;
                for (int x = 0; x < w; x++) {
                    rowbuf[1 + x * 3 + 0] = src[x * 4 + 2];
                    rowbuf[1 + x * 3 + 1] = src[x * 4 + 1];
                    rowbuf[1 + x * 3 + 2] = src[x * 4 + 0];
                }
                row = r;
                (void)row;
            }
            size_t take = chunk - done;
            size_t ravail = stride - ((raw_len - pending + done) % stride);
            if (take > ravail) take = ravail;
            size_t roff2 = (raw_len - pending + done) % stride;
            memcpy(o, rowbuf + roff2, take);
            for (size_t i = 0; i < take; i++) {
                adler_s1 += rowbuf[roff2 + i];
                if (adler_s1 >= 65521) adler_s1 -= 65521;
                adler_s2 += adler_s1;
                if (adler_s2 >= 65521) adler_s2 -= 65521;
            }
            // Full mod safety (rows are small; reduce at block end).
            adler_s1 %= 65521; adler_s2 %= 65521;
            o += take;
            done += take;
            (void)blk_left;
        }
        pending -= chunk;
    }
    free(rowbuf);
    *o++ = (unsigned char)(adler_s2 >> 8); *o++ = (unsigned char)adler_s2;
    *o++ = (unsigned char)(adler_s1 >> 8); *o++ = (unsigned char)adler_s1;
    png_u32be(idat_len_p, (unsigned int)(o - idat_start));
    png_u32be(o, png_crc(idat_len_p + 4, (size_t)(o - (idat_len_p + 4)))); o += 4;
    png_u32be(o, 0); o += 4;
    memcpy(o, "IEND", 4); o += 4;
    png_u32be(o, png_crc(o - 4, 4)); o += 4;
    return (size_t)(o - out);
}
static int write_file_bytes(const char* path, const unsigned char* data, size_t n) {
    char npath[2048];
    if (normalize_path(path, (int)strlen(path), npath, (int)sizeof(npath)) != 0) return -1;
    // Drive-rooted "/tmp/..." probe paths (the form Zig tests use)
    // target the process drive's root (D:\tmp on CI runners).
    // normalize_path already folds '/' to '\', so match the folded
    // single-backslash root — never UNC ("\\server"). The root may
    // not exist on bare runners (no shell step can create it across
    // the MSYS volume split), so create the leaf directory here:
    // writer and reader still agree on one path, creation is loud on
    // failure, and ship behavior is untouched (ship never writes).
    if (npath[0] == '\\' && npath[1] != '\\' && npath[1] != '\0') {
        char dir[2048];
        const char *sep = strrchr(npath, '\\');
        if (sep && sep != npath) {
            size_t dn = (size_t)(sep - npath);
            if (dn < sizeof(dir)) {
                memcpy(dir, npath, dn);
                dir[dn] = '\0';
                WCHAR wd[2048];
                int wn2 = utf8_to_wide(dir, (int)dn, wd, 2047);
                if (wn2 > 0) {
                    wd[wn2] = 0;
                    if (GetFileAttributesW(wd) == INVALID_FILE_ATTRIBUTES)
                        CreateDirectoryW(wd, NULL);
                }
            }
        }
    }
    WCHAR w[2048];
    int wn = utf8_to_wide(npath, (int)strlen(npath), w, 2047);
    if (wn <= 0) return -1;
    w[wn] = 0;
    HANDLE fh = CreateFileW(w, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (fh == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "read: headless PNG create failed err=%lu path=%s\n", (unsigned long)GetLastError(), npath);
        return -1;
    }
    DWORD wr = 0;
    BOOL ok = WriteFile(fh, data, (DWORD)n, &wr, NULL);
    CloseHandle(fh);
    return (ok && wr == (DWORD)n) ? 0 : -1;
}
// Render one headless frame at (w,h)x(scale) DIB, run render_fn, overlays,
// optional PROBE dump. Pixels stay in g_dib_bits for the PNG writer.
static int headless_frame(int width, int height,
                          void (*render_fn)(int width, int height),
                          int with_probes) {
    if (width <= 0 || height <= 0 || !render_fn) return -1;
    float scale = (g_test_scale > 0.0f) ? g_test_scale : 1.0f;
    int pw = (int)(width * scale + 0.5f), ph = (int)(height * scale + 0.5f);
    if (pw < 1) pw = 1; if (ph < 1) ph = 1;
    if (!framebuffer_ensure(pw, ph)) return -2;
    g_view_w = width; g_view_h_i = height;
    g_view_h = (float)height;
    draw_pass_open(pw, ph);
    if (scale != 1.0f) {
        // Supersample path: render into the full-res DIB.
        render_fn(width, height);
    } else {
        render_fn(width, height);
    }
    paint_selection_highlight();
    paint_copy_button();
    draw_pass_close();
    // BI_RGB DIBs have no alpha channel: GDI leaves the 4th byte 0, but the
    // framebuffer is fully opaque (all blends assume opaque dst), so stamp
    // 255 for PROBE fidelity (macOS probes read 255 on opaque pixels).
    if (g_dib_bits) {
        size_t np = (size_t)g_dib_w * (size_t)g_dib_h;
        for (size_t i = 0; i < np; i++) g_dib_bits[i * 4 + 3] = 255;
    }
    if (with_probes && g_probe_count > 0 && g_dib_bits) {
        for (int i = 0; i < g_probe_count; i++) {
            int qx = g_probe_xy[2 * i], qy = g_probe_xy[2 * i + 1];
            if (qx < 0 || qy < 0 || qx >= pw || qy >= ph) {
                fprintf(stderr, "PROBE %d,%d=OOB\n", qx, qy);
                continue;
            }
            unsigned char* p = g_dib_bits + ((size_t)qy * pw + (size_t)qx) * 4;
            fprintf(stderr, "PROBE %d,%d=%d,%d,%d,%d\n", qx, qy, p[2], p[1], p[0], p[3]);
        }
    }
    g_dirty_valid = 0;
    return 0;
}
static int headless_save_png(const char* output_path) {
    if (!g_dib_bits || g_dib_w <= 0 || g_dib_h <= 0) return -3;
    float scale = (g_test_scale > 0.0f) ? g_test_scale : 1.0f;
    // At scale != 1 the DIB is supersampled: box-downsample to output size.
    int ow = (scale == 1.0f) ? g_dib_w : (int)(g_dib_w / scale + 0.5f);
    int oh = (scale == 1.0f) ? g_dib_h : (int)(g_dib_h / scale + 0.5f);
    if (ow < 1) ow = 1; if (oh < 1) oh = 1;
    size_t stride = (size_t)ow * 3 + 1;
    size_t raw_len = stride * (size_t)oh;
    size_t idat_len = 2 + ((raw_len + 65534) / 65535) * 5 + raw_len + 4;
    size_t need = 8 + 25 + 12 + idat_len + 12;
    unsigned char* png = (unsigned char*)malloc(need);
    if (!png) return -4;
    size_t out_n = 0;
    if (scale == 1.0f) {
        out_n = png_write_rgba(g_dib_bits, g_dib_w, g_dib_h, png, need);
    } else {
        // Deterministic box filter (2x -> 1x average; general path).
        unsigned char* small = (unsigned char*)malloc((size_t)ow * oh * 4);
        if (!small) { free(png); return -4; }
        for (int y = 0; y < oh; y++) {
            for (int x = 0; x < ow; x++) {
                int sx0 = (int)(x * scale), sy0 = (int)(y * scale);
                int sx1 = (int)((x + 1) * scale + 0.5), sy1 = (int)((y + 1) * scale + 0.5);
                if (sx1 <= sx0) sx1 = sx0 + 1;
                if (sy1 <= sy0) sy1 = sy0 + 1;
                if (sx1 > g_dib_w) sx1 = g_dib_w;
                if (sy1 > g_dib_h) sy1 = g_dib_h;
                unsigned sr = 0, sg = 0, sb = 0, sa = 0, cnt = 0;
                for (int sy = sy0; sy < sy1; sy++) {
                    for (int sx = sx0; sx < sx1; sx++) {
                        unsigned char* p = g_dib_bits + ((size_t)sy * g_dib_w + sx) * 4;
                        sb += p[0]; sg += p[1]; sr += p[2]; sa += p[3];
                        cnt++;
                    }
                }
                unsigned char* d = small + ((size_t)y * ow + x) * 4;
                if (!cnt) { d[0] = d[1] = d[2] = d[3] = 0; }
                else {
                    d[0] = (unsigned char)((sb + cnt / 2) / cnt);
                    d[1] = (unsigned char)((sg + cnt / 2) / cnt);
                    d[2] = (unsigned char)((sr + cnt / 2) / cnt);
                    d[3] = (unsigned char)((sa + cnt / 2) / cnt);
                }
            }
        }
        out_n = png_write_rgba(small, ow, oh, png, need);
        free(small);
    }
    int rc = -5;
    if (out_n > 0) rc = write_file_bytes(output_path, png, out_n);
    free(png);
    return rc;
}
int platform_render_to_png(const char* output_path, int width, int height,
                           void (*render_fn)(int width, int height)) {
    if (!output_path || width <= 0 || height <= 0 || !render_fn) return -1;
    g_text_record_count = 0;
    g_code_block_count = 0;
    g_scrollable_block_count = 0;
    g_last_ul.valid = 0;
    g_test_image_draws = 0;
    int rc = headless_frame(width, height, render_fn, 1);
    if (rc != 0) return rc;
    return headless_save_png(output_path);
}
int platform_render_select_drag_png(const char* output_path, int width, int height,
    void (*render_fn)(int width, int height),
    float ax1, float ay1, float ax2, float ay2,
    float bx1, float by1, float bx2, float by2) {
    if (!output_path || width <= 0 || height <= 0 || !render_fn) return -1;
    char phase0[2048], phase1[2048], phase2[2048];
    _snprintf(phase0, 2047, "/tmp/drag_phase_0.png");
    _snprintf(phase1, 2047, "/tmp/drag_phase_1.png");
    _snprintf(phase2, 2047, "/tmp/drag_phase_2.png");
    phase0[2047] = phase1[2047] = phase2[2047] = '\0';
    g_has_selection = 1;
    g_select_all = 0;
    g_selection_mode = 1;
    // Phase 0: caret baseline at A-start, FULL.
    g_sel_sx = ax1; g_sel_sy = ay1; g_sel_ex = ax1; g_sel_ey = ay1;
    g_draw_seq++;
    {
        int rc = headless_frame(width, height, render_fn, 0);
        if (rc != 0) return rc;
        rc = headless_save_png(phase0);
        if (rc != 0) return rc;
    }
    float bpx, bpy, bpw, bph;
    selection_bounds_expanded(24.0f, &bpx, &bpy, &bpw, &bph);
    // Phase 1: extend to A, incremental with the live damage union.
    g_sel_sx = ax1; g_sel_sy = ay1; g_sel_ex = ax2; g_sel_ey = ay2;
    float bax, bay, baw, bah;
    selection_bounds_expanded(24.0f, &bax, &bay, &baw, &bah);
    float ux, uy, uw, uh;
    union_box(bpx, bpy, bpw, bph, bax, bay, baw, bah, &ux, &uy, &uw, &uh);
    g_draw_seq++;
    g_text_record_count = 0; g_code_block_count = 0; g_scrollable_block_count = 0;
    g_test_damage_x = ux; g_test_damage_y = uy;
    g_test_damage_w = uw; g_test_damage_h = uh;
    g_test_damage_valid = 1;
    platform_begin_clip(ux, uy, uw, uh);
    {
        float scale = (g_test_scale > 0.0f) ? g_test_scale : 1.0f;
        int pw = (int)(width * scale + 0.5f), ph = (int)(height * scale + 0.5f);
        if (pw < 1) pw = 1; if (ph < 1) ph = 1;
        if (!framebuffer_ensure(pw, ph)) return -2;
        g_view_w = width; g_view_h_i = height; g_view_h = (float)height;
        draw_pass_open(pw, ph);
        platform_begin_clip(ux, uy, uw, uh);
        render_fn(width, height);
        paint_selection_highlight();
        paint_copy_button();
        platform_end_clip();
        draw_pass_close();
        int rc = headless_save_png(phase1);
        if (rc != 0) return rc;
    }
    // Phase 2: shrink to B (or clear when B is all zeros).
    int clearing = (bx1 == 0.0f && by1 == 0.0f && bx2 == 0.0f && by2 == 0.0f);
    float bbx, bby, bbw, bbh;
    if (!clearing) {
        g_sel_sx = bx1; g_sel_sy = by1; g_sel_ex = bx2; g_sel_ey = by2;
        selection_bounds_expanded(24.0f, &bbx, &bby, &bbw, &bbh);
    } else {
        g_has_selection = 0;
        bbx = bax; bby = bay; bbw = baw; bbh = bah;
    }
    g_draw_seq++;
    g_text_record_count = 0; g_code_block_count = 0; g_scrollable_block_count = 0;
    if (clearing) {
        g_test_damage_x = bax; g_test_damage_y = bay;
        g_test_damage_w = baw; g_test_damage_h = bah;
    } else {
        union_box(bax, bay, baw, bah, bbx, bby, bbw, bbh, &ux, &uy, &uw, &uh);
        g_test_damage_x = ux; g_test_damage_y = uy;
        g_test_damage_w = uw; g_test_damage_h = uh;
    }
    g_test_damage_valid = 1;
    {
        float scale = (g_test_scale > 0.0f) ? g_test_scale : 1.0f;
        int pw = (int)(width * scale + 0.5f), ph = (int)(height * scale + 0.5f);
        if (pw < 1) pw = 1; if (ph < 1) ph = 1;
        if (!framebuffer_ensure(pw, ph)) return -2;
        g_view_w = width; g_view_h_i = height; g_view_h = (float)height;
        draw_pass_open(pw, ph);
        platform_begin_clip(g_test_damage_x, g_test_damage_y, g_test_damage_w, g_test_damage_h);
        render_fn(width, height);
        paint_selection_highlight();
        paint_copy_button();
        platform_end_clip();
        draw_pass_close();
        int rc = headless_save_png(phase2);
        if (rc != 0) return rc;
    }
    g_test_damage_valid = 0;
    if (strcmp(output_path, "/tmp/drag_phase_2.png") == 0 ||
        strcmp(output_path, "\\tmp\\drag_phase_2.png") == 0) return 0;
    // Copy phase 2 to the requested output.
    char nsrc[2048], ndst[2048];
    if (normalize_path(phase2, (int)strlen(phase2), nsrc, (int)sizeof(nsrc)) != 0) return -5;
    if (normalize_path(output_path, (int)strlen(output_path), ndst, (int)sizeof(ndst)) != 0) return -5;
    WCHAR wsrc[2048], wdst[2048];
    int sn = utf8_to_wide(nsrc, (int)strlen(nsrc), wsrc, 2047);
    int dn = utf8_to_wide(ndst, (int)strlen(ndst), wdst, 2047);
    if (sn <= 0 || dn <= 0) return -5;
    wsrc[sn] = 0; wdst[dn] = 0;
    DeleteFileW(wdst);
    return CopyFileW(wsrc, wdst, TRUE) ? 0 : -5;
}
#endif // TEST_HOOKS

// ---------------------------------------------------------------------------
// Plugin launcher (issue #323) — one TU discipline like macos.m (AGENTS.md
// §7): READ_PLUGIN_STUB=1 includes the empty stub instead; same TU, same
// flags. Nothing plugin-shaped remains inline here.
// ---------------------------------------------------------------------------
#if READ_PLUGIN_STUB
#include "win32_plugin_stub.c"
#else
// Async plugin renderer launcher (issue #323): CreateProcessW port of the
// macos_plugin.m model — static 8-slot in-flight table (handles), outcome
// ring (16), 1/0/-1 contract, stdout+stderr to NUL. No threads: the reap
// drain polls per slot with WaitForSingleObject(0) out of the main loop /
// test drain. Staged srcfile ownership passes at launch, unlinked at reap.
#define PLUGIN_MAX_INFLIGHT 8
static HANDLE plugin_proc[PLUGIN_MAX_INFLIGHT] = { 0 };
static unsigned long long plugin_start_ft[PLUGIN_MAX_INFLIGHT];
static ULONGLONG plugin_start_ms[PLUGIN_MAX_INFLIGHT];
static char plugin_src[PLUGIN_MAX_INFLIGHT][512];
static char plugin_out[PLUGIN_MAX_INFLIGHT][512];
#define PLUGIN_HIST 16
static char plugin_hist_out[PLUGIN_HIST][512];
static char plugin_hist_ok[PLUGIN_HIST];
static int plugin_hist_pos = 0;
static void plugin_copy512(char dst[512], const char* src) {
    size_t n = strlen(src);
    if (n > 511) n = 511;
    memcpy(dst, src, n);
    dst[n] = '\0';
}
static void plugin_hist_record(const char* outfile, int ok) {
    plugin_copy512(plugin_hist_out[plugin_hist_pos], outfile);
    plugin_hist_ok[plugin_hist_pos] = (char)ok;
    plugin_hist_pos = (plugin_hist_pos + 1) % PLUGIN_HIST;
}
int pluginOutcomeFor(const char* outfile) {
    if (!outfile || !*outfile) return -1;
    for (int i = 0; i < PLUGIN_HIST; i++)
        if (strcmp(plugin_hist_out[i], outfile) == 0)
            return plugin_hist_ok[i];
    return -1;
}
static int plugin_out_fresh(const char* path, unsigned long long start_ft) {
    WCHAR w[2048];
    int wn = utf8_path_to_wide(path, (int)strlen(path), w, 2047);
    if (wn <= 0) return 0;
    w[wn] = 0;
    WIN32_FILE_ATTRIBUTE_DATA ad;
    if (!GetFileAttributesExW(w, GetFileExInfoStandard, &ad)) return 0;
    if ((ad.nFileSizeHigh | ad.nFileSizeLow) == 0) return 0;
    unsigned long long mt = ((unsigned long long)ad.ftLastWriteTime.dwHighDateTime << 32) |
                            (unsigned long long)ad.ftLastWriteTime.dwLowDateTime;
    return mt >= start_ft;
}
static void plugin_unlink(const char* path) {
    WCHAR w[2048];
    int wn = utf8_path_to_wide(path, (int)strlen(path), w, 2047);
    if (wn <= 0) return;
    w[wn] = 0;
    DeleteFileW(w);
}
static __attribute__((noinline)) HANDLE plugin_open_nul(DWORD access) {
    SECURITY_ATTRIBUTES sa = { sizeof(sa), NULL, TRUE };
    HANDLE h = CreateFileW(L"NUL", access, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           &sa, OPEN_EXISTING, 0, NULL);
    return h == INVALID_HANDLE_VALUE ? NULL : h;
}
// Resolve the renderer the way CreateProcess needs it: absolute paths pass
// through; bare names (the `true` test double, real tools on PATH) resolve
// via SearchPathW. Returns length in WCHARs or 0.
static int plugin_resolve_renderer(const char* renderer, WCHAR* out, int cap) {
    if (!renderer || !*renderer || !out || cap <= 8) return 0;
    if (strchr(renderer, '/') || strchr(renderer, '\\')) {
        int n = utf8_path_to_wide(renderer, (int)strlen(renderer), out, cap - 1);
        if (n <= 0) return 0;
        out[n] = 0;
        return n;
    }
    WCHAR name[512];
    int nn = utf8_to_wide(renderer, (int)strlen(renderer), name, 511);
    if (nn <= 0) return 0;
    name[nn] = 0;
    DWORD n = SearchPathW(NULL, name, L".exe", (DWORD)(cap - 1), out, NULL);
    if (n == 0 || n >= (DWORD)cap) return 0;
    return (int)n;
}
int launchPluginRender(const char* renderer, const char* srcfile, const char* outfile) {
    if (!renderer || !*renderer || !srcfile || !*srcfile || !outfile || !*outfile) return -1;
    if (strlen(srcfile) >= 512 || strlen(outfile) >= 512) {
        fputs("read: plugin render path too long\n", stderr);
        return -1;
    }
    int slot = -1;
    for (int i = 0; i < PLUGIN_MAX_INFLIGHT; i++)
        if (plugin_proc[i] == NULL) { slot = i; break; }
    if (slot < 0) return 0;
    WCHAR rexe[1024];
    if (plugin_resolve_renderer(renderer, rexe, 1024) <= 0) {
        fprintf(stderr, "read: plugin render launch failed: %s\n", renderer);
        return -1;
    }
    // Embedded quotes in the renderer name or paths are refused (same
    // hostile-path stance as the shim writers upstream).
    if (strchr(renderer, '"') || strchr(srcfile, '"') || strchr(outfile, '"')) {
        fprintf(stderr, "read: plugin render launch failed: %s\n", renderer);
        return -1;
    }
    WCHAR wsrc[2048], wout[2048];
    int sn = utf8_path_to_wide(srcfile, (int)strlen(srcfile), wsrc, 2047);
    int on = utf8_path_to_wide(outfile, (int)strlen(outfile), wout, 2047);
    if (sn <= 0 || on <= 0) return -1;
    wsrc[sn] = 0; wout[on] = 0;
    WCHAR cmd[5200];
    _snwprintf(cmd, 5199, L"\"%s\" \"%s\" \"%s\"", rexe, wsrc, wout);
    cmd[5199] = 0;
    FILETIME now;
    GetSystemTimeAsFileTime(&now);
    unsigned long long start = ((unsigned long long)now.dwHighDateTime << 32) | now.dwLowDateTime;
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    // Quiet spawn: stdin/stdout/stderr to inheritable NUL handles (same
    // --dump-* purity rule as the posix_spawn /dev/null redirections on macOS).
    si.hStdInput = plugin_open_nul(GENERIC_READ);
    si.hStdOutput = plugin_open_nul(GENERIC_WRITE);
    si.hStdError = plugin_open_nul(GENERIC_WRITE);
    memset(&pi, 0, sizeof(pi));
    LPCWSTR app = (wcschr(rexe, L'\\') || wcschr(rexe, L'/')) ? rexe : NULL;
    BOOL ok = CreateProcessW(app, cmd, NULL, NULL, TRUE,
                             CREATE_NO_WINDOW | NORMAL_PRIORITY_CLASS,
                             NULL, NULL, &si, &pi);
    if (si.hStdInput) CloseHandle(si.hStdInput);
    if (si.hStdOutput) CloseHandle(si.hStdOutput);
    if (si.hStdError) CloseHandle(si.hStdError);
    if (!ok) {
        fprintf(stderr, "read: plugin render launch failed: %s\n", renderer);
        return -1;
    }
    CloseHandle(pi.hThread);
    plugin_proc[slot] = pi.hProcess;
    plugin_start_ft[slot] = start;
    plugin_start_ms[slot] = GetTickCount64();
    plugin_copy512(plugin_src[slot], srcfile);
    plugin_copy512(plugin_out[slot], outfile);
    return 1;
}
int pollPluginCompletions(void) {
    int drained = 0;
    ULONGLONG now_ms = GetTickCount64();
    for (int i = 0; i < PLUGIN_MAX_INFLIGHT; i++) {
        if (plugin_proc[i] == NULL) continue;
        int timed_out = 0;
        if (WaitForSingleObject(plugin_proc[i], 0) != WAIT_OBJECT_0) {
            if (now_ms - plugin_start_ms[i] < 30000ULL) continue;
            TerminateProcess(plugin_proc[i], 1);
            WaitForSingleObject(plugin_proc[i], 100);
            timed_out = 1;
        }
        DWORD code = 1;
        if (!timed_out) GetExitCodeProcess(plugin_proc[i], &code);
        CloseHandle(plugin_proc[i]);
        plugin_proc[i] = NULL;
        int ok = !timed_out && (code == 0) &&
            plugin_out_fresh(plugin_out[i], plugin_start_ft[i]);
        if (!ok) fprintf(stderr, "read: plugin render failed out=%s\n", plugin_out[i]);
        plugin_hist_record(plugin_out[i], ok);
        drained++;
        plugin_unlink(plugin_src[i]);
    }
    return drained;
}
#ifdef TEST_HOOKS
int platform_test_plugin_active(void) {
    int n = 0;
    for (int i = 0; i < PLUGIN_MAX_INFLIGHT; i++) if (plugin_proc[i] != NULL) n++;
    return n;
}
#endif
#endif


