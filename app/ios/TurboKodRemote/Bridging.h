// The flat C ABI over libghostty-vt (app/turbokod-shim/src/tk_vt.c), the
// same file the Mac's core uses. Declared here rather than by including it,
// so Swift never sees Ghostty's own headers.
#include <stdint.h>

void *tk_vt_new(int64_t cols, int64_t rows, int64_t scrollback_lines);
int64_t tk_vt_free(void *h);
void tk_vt_write(void *h, const uint8_t *data, int64_t len);
void tk_vt_resize(void *h, int64_t cols, int64_t rows);
void tk_vt_scroll(void *h, int64_t older);
void tk_vt_scroll_to_bottom(void *h);
int64_t tk_vt_get(void *h, int64_t key);
int64_t tk_vt_peek(void *h, int64_t chan, const uint8_t **out);
void tk_vt_consume(void *h, int64_t chan);
const uint32_t *tk_vt_cells(void *h, int64_t area, int64_t out[3]);
int64_t tk_vt_encode_key(void *h, int64_t key, int64_t mods);
int64_t tk_vt_encode_mouse(void *h, int64_t action, int64_t button,
                           int64_t col, int64_t row, int64_t mods);
void tk_vt_notify_focus(void *h, int64_t focused);

// The Mac's editor, compiled for iOS (app/ios/core/ios_core.mojo).
#include "TurboKodCore.h"
