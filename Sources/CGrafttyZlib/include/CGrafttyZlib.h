#ifndef CGRAFTTY_ZLIB_H
#define CGRAFTTY_ZLIB_H

#include <zlib.h>

static inline int graftty_deflate_init2(
    z_streamp strm,
    int level,
    int method,
    int windowBits,
    int memLevel,
    int strategy
) {
    return deflateInit2(strm, level, method, windowBits, memLevel, strategy);
}

static inline int graftty_inflate_init2(z_streamp strm, int windowBits) {
    return inflateInit2(strm, windowBits);
}

#endif
