// mlx-serve's image loader can decode WebP via libwebp. IdolAR only ever sends PNG cut-outs,
// so these stand in for libwebp on iOS (no libwebp is linked). They report "can't decode".
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

__attribute__((weak)) uint8_t *WebPDecodeRGBA(const uint8_t *data, size_t size, int *w, int *h) { return NULL; }
__attribute__((weak)) uint8_t *WebPDecodeRGB(const uint8_t *data, size_t size, int *w, int *h) { return NULL; }
__attribute__((weak)) void WebPFree(void *ptr) { free(ptr); }
