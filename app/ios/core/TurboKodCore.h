// The Mojo editor core for the iOS app (app/ios/core/ios_core.mojo).
#include <stdint.h>

int64_t tk_ios_core_new(void);
void tk_ios_core_set_palette(int64_t core, const uint32_t *rgb, int64_t n);
int64_t tk_ios_theme_count(void);
int64_t tk_ios_theme_name(int64_t index, uint8_t *out, int64_t cap);
int64_t tk_ios_theme_palette(int64_t index, uint32_t *out);
int64_t tk_ios_doc_new(int64_t core, const char *text, int64_t text_len,
                       const char *path, int64_t path_len);
void tk_ios_doc_free(int64_t doc);
int64_t tk_ios_doc_highlights(int64_t doc);
void tk_ios_doc_no_spelling(int64_t doc);
void tk_ios_doc_set_view(int64_t doc, int64_t wrap_mode, int64_t line_numbers,
                         int64_t comma_threshold, int64_t compress_kwargs,
                         int64_t indent_size);
void tk_ios_doc_set_cursor(int64_t doc, int64_t row, int64_t col);
void tk_ios_doc_follow(int64_t doc, int64_t anchor_row, int64_t anchor_col, int64_t row, int64_t col);
int64_t tk_ios_doc_layout(int64_t doc, int64_t cols);
int64_t tk_ios_doc_width(int64_t doc);
int64_t tk_ios_doc_gutter(int64_t doc);
int64_t tk_ios_doc_row_of_line(int64_t doc, int64_t line);
int64_t tk_ios_doc_line_of_row(int64_t doc, int64_t row);
int64_t tk_ios_doc_mouse(int64_t doc, int64_t row, int64_t x, int64_t phase);
void tk_ios_doc_select_all(int64_t doc);
int64_t tk_ios_doc_selection(int64_t doc, uint8_t *out, int64_t cap);
int64_t tk_ios_doc_paint(int64_t core, int64_t doc, int64_t first, int64_t n,
                         uint32_t *out);
