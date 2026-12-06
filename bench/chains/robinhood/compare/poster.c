#include <brotli/encode.h>

/* Use Nitro's single FINISH operation. The one-shot helper supplies a size hint. */
int robinhood_poster_size(const uint8_t *input, size_t length, uint32_t quality,
                         uint8_t *output, size_t capacity, size_t *size) {
    BrotliEncoderState *state = BrotliEncoderCreateInstance(NULL, NULL, NULL);
    if (state == NULL) return 0;
    const int ok = BrotliEncoderSetParameter(state, BROTLI_PARAM_QUALITY, quality) &&
        BrotliEncoderSetParameter(state, BROTLI_PARAM_LGWIN, 22) &&
        BrotliEncoderCompressStream(state, BROTLI_OPERATION_FINISH, &length, &input,
                                    &capacity, &output, size) &&
        BrotliEncoderIsFinished(state) && length == 0;
    BrotliEncoderDestroyInstance(state);
    return ok;
}
