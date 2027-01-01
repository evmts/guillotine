/* Stand-in for an in-process native dependency. No project code or crypto. */
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#ifdef DEMO_MS_ABI
#define CALL __attribute__((ms_abi))
#define TAG UINT32_C(2)
#else
#define CALL
#define TAG UINT32_C(1)
#endif

extern const uint32_t demo_abi_tag;
int CALL demo_decimal(const char *text, size_t n, uint32_t *out,
                      uint32_t limit, unsigned radix);

#ifndef DEMO_CONSUMER
const uint32_t demo_abi_tag = TAG;

int CALL demo_decimal(const char *text, size_t n, uint32_t *out,
                      uint32_t limit, unsigned radix) {
    if (n == 0 || n > 10 || radix != 10) return 0;
    uint64_t value = 0;
    for (size_t i = 0; i < n; ++i) {
        if (text[i] < '0' || text[i] > '9') return 0;
        value = value * radix + (unsigned)(text[i] - '0');
        if (value > limit) return 0;
    }
    *out = (uint32_t)value;
    return 1;
}
#else
int main(void) {
    if (demo_abi_tag != TAG) {
        fputs("linked ABI tag mismatch\n", stderr);
        return 3;
    }
    uint32_t out = 99;
    assert(demo_decimal("042", 3, &out, 100, 10) && out == 42);
    assert(demo_decimal("0", 1, &out, 0, 10) && out == 0);
    assert(demo_decimal("4294967295", 10, &out, UINT32_MAX, 10) && out == UINT32_MAX);
    assert(!demo_decimal("4294967296", 10, &out, UINT32_MAX, 10) && out == UINT32_MAX);
    assert(!demo_decimal("1", 1, &out, 0, 10) && out == UINT32_MAX);
    assert(!demo_decimal("", 0, &out, UINT32_MAX, 10) && out == UINT32_MAX);
    assert(!demo_decimal("4\0" "2", 3, &out, UINT32_MAX, 10) && out == UINT32_MAX);
    assert(!demo_decimal("4", 1, &out, UINT32_MAX, 16) && out == UINT32_MAX);
    puts("8 ABI cases passed");
    return 0;
}
#endif
