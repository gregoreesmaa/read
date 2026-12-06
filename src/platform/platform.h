#ifndef READ_PLATFORM_H
#define READ_PLATFORM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    void (*on_scroll)(float delta_x, float delta_y, int hovered_block_id, int precise);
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

void platform_outline_add(int level, float y, const char* text, int text_len);
void platform_outline_show(void);
int platform_test_outline_filter(const char* text, int text_len, const char* filter, int filter_len);
int platform_test_outline_build(void);

int platform_init(const char* title, int width, int height, PlatformCallbacks callbacks);
void platform_run_loop(void);
void platform_request_redraw(void);
void platform_request_redraw_rect(float x, float y, float w, float h);
int platform_get_pending_damage(float* x, float* y, float* w, float* h);
void platform_sync_scroll(float scroll_y);
void platform_sync_overshoot(float overshoot);
void platform_smooth_kick(void);
void platform_set_scroll_info(float scroll_y, float max_scroll_y, float view_h);
void platform_sync_theme(int dark);
int platform_test_theme_synced(void);
void platform_clear_selection(void);
void platform_watch_file(const char* path, int path_len);
void platform_unwatch_file(void);
int platform_test_watch_active(void);

void platform_draw_rect(float x, float y, float w, float h, unsigned char r, unsigned char g, unsigned char b, unsigned char a);
void platform_draw_pill(float x, float y, float w, float h, float radius, unsigned char fr, unsigned char fg, unsigned char fb, unsigned char fa, unsigned char br, unsigned char bg, unsigned char bb, unsigned char ba);
void platform_register_text_run(const char* text, int len, float x, float y, float w, float h, float font_size, int is_bold, int is_italic, int is_mono, int is_heading, const char* link_url, int link_url_len);
void platform_set_test_damage(float x, float y, float w, float h, int valid);
int platform_text_record_count(void);
void platform_set_test_selection(float x1, float y1, float x2, float y2, int enable);
void platform_set_test_hover(float x, float y);
void platform_test_button_damage(float bx, float by, float bw, float bh, float* ox, float* oy, float* ow, float* oh);
void platform_draw_text(const char* text, int len, float x, float y, float font_size, int is_bold, int is_italic, int is_mono, int is_heading, unsigned char r, unsigned char g, unsigned char b, unsigned char a, const char* link_url, int link_url_len);
int platform_link_visited(const char* url, int url_len);
void platform_draw_image(const char* url, int url_len, float x, float y, float w, float h, const char* alt, int alt_len);
void platform_open_url_external(const char* url, int url_len);
void platform_set_document_dir(const char* path, int path_len);
int platform_test_image_resolve(const char* dir, int dirlen, const char* rel, int rellen);
int platform_test_image_session(void);
void platform_get_image_size(const char* url, int url_len, float* out_w, float* out_h);
int platform_images_pending(void);
void platform_arm_images(void);
void platform_register_code_block(float x, float y, float w, float h, const char* code_text, int code_len);
void platform_register_scrollable_block(int block_id, float x, float y, float w, float h, float max_scroll_x, float scroll_x);
void platform_begin_clip(float x, float y, float w, float h);
void platform_end_clip(void);
void platform_glyph_cache_stats(uint64_t* hits, uint64_t* misses, uint64_t* flushes);

int platform_math_size(const char* tex, int tex_len, int display, float font_px, float* out_w, float* out_above, float* out_below);
int platform_math_last_error(const char* tex, int tex_len, int display, unsigned int* out_offset, int* out_code);
void platform_draw_math(const char* tex, int tex_len, int display, float font_px, float x, float y_top, unsigned char r, unsigned char g, unsigned char b, unsigned char a);
void platform_math_atlas_stats(uint64_t* hits, uint64_t* misses);
void platform_math_engine_info(uint32_t* version, uint32_t* use_ex, uint32_t* conform_ran, int32_t* conform_n, uint32_t* caps);

int launchPluginRender(const char* renderer, const char* srcfile, const char* outfile);
int pollPluginCompletions(void);
int pluginOutcomeFor(const char* outfile);
int platform_test_plugin_active(void);
void platform_probe_px_add(int x, int y);

unsigned long platform_test_image_draws(void);
int platform_test_tabbing(void);
int platform_test_appearance(void);
int platform_test_key_plain(unsigned long flags);
int platform_test_markdown_ext(const char* path, int path_len);
void platform_find_show_count(int current, int total);
void platform_find_hide(void);
void platform_test_image_primed(unsigned long* total_frames, unsigned long* primed_frames);
void platform_set_test_scale(float s);
int platform_render_select_drag_png(const char* output_path, int width, int height, void (*render_fn)(int width, int height), float ax1, float ay1, float ax2, float ay2, float bx1, float by1, float bx2, float by2);
int platform_render_to_png(const char* output_path, int width, int height, void (*render_fn)(int width, int height));

#ifdef __cplusplus
}
#endif

#endif // READ_PLATFORM_H
