// What the Mojo core (ios_core.mojo) calls that, on the Mac, comes from the
// Rust shim (app/turbokod-shim) or the Mojo runtime library. The iOS build
// links these instead (scripts/build_ios_core.sh).
#include <dirent.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// --- Mojo runtime (libKGENCompilerRTShared on the Mac) ---------------------

void *KGEN_CompilerRT_AlignedAlloc(int64_t align, int64_t size) {
    void *p = NULL;
    if (align < (int64_t)sizeof(void *)) align = sizeof(void *);
    if (posix_memalign(&p, (size_t)align, (size_t)(size > 0 ? size : 1)) != 0) return NULL;
    return p;
}

void KGEN_CompilerRT_AlignedFree(void *p) { free(p); }

int64_t KGEN_CompilerRT_GetStackTrace(void *buf, int64_t n) {
    (void)buf; (void)n;
    return 0;
}

int32_t KGEN_CompilerRT_fprintf(int64_t fd, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int r = vfprintf(fd == 1 ? stdout : stderr, fmt, ap);
    va_end(ap);
    return r;
}

// --- libonig globals ---------------------------------------------------------
// Their addresses, as the Mac's shim gives them (lib.rs): referencing them
// here is also what keeps them in the statically linked libonig.

struct OnigEncodingTypeST;
struct OnigSyntaxType;
extern struct OnigEncodingTypeST OnigEncodingUTF8;
extern struct OnigSyntaxType OnigSyntaxRuby;

const void *tk_onig_encoding_utf8(void) { return &OnigEncodingUTF8; }
const void *tk_onig_syntax_ruby(void) { return &OnigSyntaxRuby; }

// --- libonig handle registry ------------------------------------------------
// The Mac frees every compiled regex at exit and on release; the phone keeps
// its grammars for the life of the app, so nothing is tracked or freed.

void tk_onig_track(void *reg, void *region) { (void)reg; (void)region; }
int tk_onig_free_one(void *reg, void *region) { (void)reg; (void)region; return 0; }

// --- directory listing ------------------------------------------------------

static char **ld_names;
static unsigned char *ld_types;
static int ld_count;

void tk_listdir_done(void) {
    for (int entry = 0; entry < ld_count; entry++) free(ld_names[entry]);
    free(ld_names);
    free(ld_types);
    ld_names = NULL;
    ld_types = NULL;
    ld_count = 0;
}

int tk_listdir(const char *path) {
    if (!path) return -1;
    DIR *dir = opendir(path);
    if (!dir) return -1;
    tk_listdir_done();
    int cap = 0;
    struct dirent *e;
    while ((e = readdir(dir))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (ld_count == cap) {
            cap = cap ? cap * 2 : 32;
            ld_names = realloc(ld_names, cap * sizeof(char *));
            ld_types = realloc(ld_types, cap);
        }
        ld_names[ld_count] = strdup(e->d_name);
        ld_types[ld_count] = e->d_type;
        ld_count++;
    }
    closedir(dir);
    return ld_count;
}

int tk_listdir_get_name(int index, char *out, int cap) {
    if (!out || cap <= 1 || index < 0 || index >= ld_count) return -1;
    size_t n = strlen(ld_names[index]);
    if ((int)n + 1 > cap) return -1;
    memcpy(out, ld_names[index], n + 1);
    return (int)n;
}

int tk_listdir_get_type(int index) {
    return index >= 0 && index < ld_count ? ld_types[index] : -1;
}
