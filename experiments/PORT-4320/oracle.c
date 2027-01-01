/* Nitro's CompressLevel over the vendored encoder: one FINISH call, 22-bit window.
 *
 * `pooled` serves every allocation from a per-thread bump arena. That is the strongest
 * configuration of the existing encoder: same code, no malloc or free per transaction. */
#include <brotli/encode.h>

static _Thread_local struct {
    _Alignas(16) uint8_t bytes[8 << 20];
    size_t used;
} arena;

static void *arena_alloc(void *opaque, size_t size) {
    (void)opaque;
    const size_t start = arena.used;
    size = (size + 15) & ~(size_t)15;
    if (size > sizeof(arena.bytes) - start) return NULL;
    arena.used = start + size;
    return arena.bytes + start;
}

static void arena_free(void *opaque, void *address) {
    (void)opaque;
    (void)address;
}

int port4320_brotli_len(const uint8_t *input, size_t length, uint32_t level, int pooled,
                        uint8_t *output, size_t capacity, size_t *size) {
    arena.used = 0;
    BrotliEncoderState *state = pooled
        ? BrotliEncoderCreateInstance(arena_alloc, arena_free, NULL)
        : BrotliEncoderCreateInstance(NULL, NULL, NULL);
    if (state == NULL) return 0;
    const int ok = BrotliEncoderSetParameter(state, BROTLI_PARAM_QUALITY, level) &&
        BrotliEncoderSetParameter(state, BROTLI_PARAM_LGWIN, 22) &&
        BrotliEncoderCompressStream(state, BROTLI_OPERATION_FINISH, &length, &input,
                                    &capacity, &output, size) &&
        BrotliEncoderIsFinished(state) && length == 0;
    BrotliEncoderDestroyInstance(state);
    return ok;
}
