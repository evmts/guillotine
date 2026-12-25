/*
 * One small function per operator, to test the translator on boundary values. Java computes the
 * expected results. Comparisons appear twice: as a value, and as a branch condition.
 */
#include <stdint.h>

#define EXPORT(name) __attribute__((export_name(#name))) name
#define OPAQUE __attribute__((noinline))

static volatile uint32_t sink;

OPAQUE static uint32_t yes(void) { sink = 1; return 1; }
OPAQUE static uint32_t no(void) { sink = 0; return 0; }

#define COMPARE(suffix, type, op) \
    uint32_t EXPORT(value_##suffix)(type a, type b) { return a op b; } \
    uint32_t EXPORT(branch_##suffix)(type a, type b) { if (a op b) return yes(); return no(); }

#define COMPARES(bits) \
    COMPARE(eq##bits, uint##bits##_t, ==) COMPARE(ne##bits, uint##bits##_t, !=) \
    COMPARE(ltu##bits, uint##bits##_t, <) COMPARE(lts##bits, int##bits##_t, <) \
    COMPARE(gtu##bits, uint##bits##_t, >) COMPARE(gts##bits, int##bits##_t, >) \
    COMPARE(leu##bits, uint##bits##_t, <=) COMPARE(les##bits, int##bits##_t, <=) \
    COMPARE(geu##bits, uint##bits##_t, >=) COMPARE(ges##bits, int##bits##_t, >=)

#define BINARY(name, type, expression) \
    type EXPORT(name)(type a, type b) { return expression; }

#define ARITHMETIC(bits) \
    BINARY(add##bits, uint##bits##_t, a + b) BINARY(sub##bits, uint##bits##_t, a - b) \
    BINARY(mul##bits, uint##bits##_t, a * b) BINARY(and##bits, uint##bits##_t, a & b) \
    BINARY(or##bits, uint##bits##_t, a | b) BINARY(xor##bits, uint##bits##_t, a ^ b) \
    BINARY(divu##bits, uint##bits##_t, a / b) BINARY(remu##bits, uint##bits##_t, a % b) \
    BINARY(shl##bits, uint##bits##_t, a << (b & (bits - 1))) \
    BINARY(shru##bits, uint##bits##_t, a >> (b & (bits - 1))) \
    BINARY(shrs##bits, int##bits##_t, a >> (b & (bits - 1))) \
    BINARY(rotl##bits, uint##bits##_t, __builtin_rotateleft##bits(a, b)) \
    BINARY(rotr##bits, uint##bits##_t, __builtin_rotateright##bits(a, b)) \
    BINARY(select##bits, uint##bits##_t, (a & 1) ? a : b)

COMPARES(32)
COMPARES(64)
ARITHMETIC(32)
ARITHMETIC(64)

uint64_t EXPORT(extend_u)(uint32_t a) { return a; }
uint64_t EXPORT(extend_s)(int32_t a) { return (uint64_t)(int64_t)a; }
uint64_t EXPORT(shift_constant)(uint64_t a) { return (a >> 33) ^ (a << 7) ^ (uint64_t)((int64_t)a >> 9); }
uint32_t EXPORT(eqz32)(uint32_t a) { return a == 0; }
uint32_t EXPORT(eqz64)(uint64_t a) { return a == 0; }
uint32_t EXPORT(branch_eqz64)(uint64_t a) { if (a == 0) return yes(); return no(); }

uint32_t EXPORT(popcnt32)(uint32_t a) { return (uint32_t)__builtin_popcount(a); }
uint32_t EXPORT(popcnt64)(uint64_t a) { return (uint32_t)__builtin_popcountll(a); }
uint32_t EXPORT(narrow8)(uint32_t a) { return (uint32_t)(int32_t)(int8_t)a; }

/* Stores with one width and reads back with every width and sign. */
uint64_t EXPORT(memory)(uint64_t *p, uint64_t v, uint32_t how) {
    volatile uint64_t *cell = p + 1;
    *cell = 0x1122334455667788u;
    switch (how) {
        case 0: *cell = v; return *(volatile uint8_t *)cell;
        case 1: *(volatile uint8_t *)cell = (uint8_t)v; return *cell;
        case 2: *(volatile uint16_t *)cell = (uint16_t)v; return *cell;
        case 3: *(volatile uint32_t *)cell = (uint32_t)v; return *cell;
        case 4: *cell = v; return (uint64_t)(int64_t)*(volatile int8_t *)cell;
        case 5: *cell = v; return *(volatile uint16_t *)cell;
        case 6: *cell = v; return (uint64_t)(int64_t)*(volatile int16_t *)cell;
        case 7: *cell = v; return *(volatile uint32_t *)cell;
        case 8: *cell = v; return (uint64_t)(int64_t)*(volatile int32_t *)cell;
        case 9: *cell = v; return *cell;
        default: return 99;
    }
}

/* The same for loads into 32 bits. */
uint32_t EXPORT(memory32)(uint32_t *p, uint32_t v, uint32_t how) {
    volatile uint32_t *cell = p + 1;
    *cell = v;
    switch (how) {
        case 0: return *(volatile uint8_t *)cell;
        case 1: return (uint32_t)(int32_t)*(volatile int8_t *)cell;
        case 2: return *(volatile uint16_t *)cell;
        case 3: return (uint32_t)(int32_t)*(volatile int16_t *)cell;
        case 4: *(volatile uint8_t *)cell = 0xa5; return *cell;
        case 5: *(volatile uint16_t *)cell = 0xa55a; return *cell;
        default: return *cell;
    }
}

/* Nested loops with an early exit, to exercise labels and the operand stack. */
uint32_t EXPORT(control)(uint32_t n) {
    uint32_t sum = 0;
    for (uint32_t i = 0; i < n; i++) {
        for (uint32_t j = i; j < n; j++) {
            if ((i ^ j) == 5) continue;
            if (i * j > 700) goto done;
            sum += (i & 1) ? yes() + j : no() + i;
        }
    }
done:
    return sum;
}
