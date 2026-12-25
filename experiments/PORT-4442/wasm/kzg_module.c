/*
 * Entry points of the bytecode build of c-kzg-4844.
 *
 * The unmodified c-kzg and blst sources are compiled next to this file. This file only supplies the
 * few C library functions they need and flat, exported entry points that take plain addresses.
 * There is no cryptography here.
 */
#include "ckzg.h"

#include <stdlib.h>
#include <string.h>

#define EXPORT(name) __attribute__((export_name(#name))) name

/* ---- C library ------------------------------------------------------------------------------ */

extern uint8_t __heap_base;
static size_t heap_top;

/*
 * A region allocator. Every public call runs in its own region, which Java discards in one step
 * when the call returns, fails or is cancelled. A cancelled call therefore cannot leak.
 */
void *malloc(size_t size) {
    size_t limit = __builtin_wasm_memory_size(0) * 65536u;
    if (heap_top == 0) heap_top = ((size_t)&__heap_base + 15u) & ~(size_t)15u;
    if (size > limit) return NULL;
    size = (size + 15u) & ~(size_t)15u;
    if (heap_top > limit || size > limit - heap_top) return NULL;
    void *p = (void *)heap_top;
    heap_top += size;
    return p;
}

void *calloc(size_t count, size_t size) {
    size_t total;
    if (__builtin_mul_overflow(count, size, &total)) return NULL;
    void *p = malloc(total);
    if (p != NULL) memset(p, 0, total);
    return p;
}

void free(void *ptr) { (void)ptr; }

_Noreturn void abort(void) { __builtin_trap(); }

/* no_builtin: the loop must not be turned back into a call to memcmp. */
__attribute__((no_builtin)) int memcmp(const void *a, const void *b, size_t n) {
    const uint8_t *x = a, *y = b;
    for (size_t i = 0; i < n; i++) {
        if (x[i] != y[i]) return x[i] < y[i] ? -1 : 1;
    }
    return 0;
}

void *memcpy(void *restrict dst, const void *restrict src, size_t n) {
    return __builtin_memcpy(dst, src, n);
}

void *memmove(void *dst, const void *src, size_t n) { return __builtin_memmove(dst, src, n); }

void *memset(void *dst, int value, size_t n) { return __builtin_memset(dst, value, n); }

__attribute__((no_builtin)) size_t strlen(const char *s) {
    size_t n = 0;
    while (s[n] != '\0') n++;
    return n;
}

int fscanf(FILE *in, const char *format, ...) {
    (void)in;
    (void)format;
    return -1;
}

int printf(const char *format, ...) {
    (void)format;
    return 0;
}

/* ---- Memory regions ------------------------------------------------------------------------- */

size_t EXPORT(region_mark)(void) {
    (void)malloc(0);
    return heap_top;
}

void EXPORT(region_reset)(size_t mark) { heap_top = mark; }

void *EXPORT(region_alloc)(size_t size) { return malloc(size); }

/* ---- KZG ------------------------------------------------------------------------------------ */

static KZGSettings settings;

int EXPORT(load_setup)(const uint8_t *g1_monomial, uint32_t g1_monomial_size,
                       const uint8_t *g1_lagrange, uint32_t g1_lagrange_size,
                       const uint8_t *g2_monomial, uint32_t g2_monomial_size, uint32_t precompute) {
    return load_trusted_setup(&settings, g1_monomial, g1_monomial_size, g1_lagrange,
                              g1_lagrange_size, g2_monomial, g2_monomial_size, precompute);
}

int EXPORT(blob_commit)(uint8_t *out, const uint8_t *blob) {
    return blob_to_kzg_commitment((KZGCommitment *)out, (const Blob *)blob, &settings);
}

int EXPORT(proof_at)(uint8_t *proof, uint8_t *y, const uint8_t *blob, const uint8_t *z) {
    return compute_kzg_proof((KZGProof *)proof, (Bytes32 *)y, (const Blob *)blob,
                             (const Bytes32 *)z, &settings);
}

int EXPORT(blob_proof)(uint8_t *proof, const uint8_t *blob, const uint8_t *commitment) {
    return compute_blob_kzg_proof((KZGProof *)proof, (const Blob *)blob,
                                  (const Bytes48 *)commitment, &settings);
}

/* The verify functions return the C_KZG_RET value, or 100 + result when it is C_KZG_OK. */
static int verdict(C_KZG_RET ret, bool ok) { return ret == C_KZG_OK ? 100 + (ok ? 1 : 0) : (int)ret; }

int EXPORT(verify_point)(const uint8_t *commitment, const uint8_t *z, const uint8_t *y,
                         const uint8_t *proof) {
    bool ok = false;
    C_KZG_RET ret =
        verify_kzg_proof(&ok, (const Bytes48 *)commitment, (const Bytes32 *)z, (const Bytes32 *)y,
                         (const Bytes48 *)proof, &settings);
    return verdict(ret, ok);
}

int EXPORT(verify_blobs)(const uint8_t *blobs, const uint8_t *commitments, const uint8_t *proofs,
                         uint32_t count) {
    bool ok = false;
    C_KZG_RET ret =
        verify_blob_kzg_proof_batch(&ok, (const Blob *)blobs, (const Bytes48 *)commitments,
                                    (const Bytes48 *)proofs, count, &settings);
    return verdict(ret, ok);
}

int EXPORT(verify_blob)(const uint8_t *blob, const uint8_t *commitment, const uint8_t *proof) {
    bool ok = false;
    C_KZG_RET ret = verify_blob_kzg_proof(&ok, (const Blob *)blob, (const Bytes48 *)commitment,
                                          (const Bytes48 *)proof, &settings);
    return verdict(ret, ok);
}

int EXPORT(cells)(uint8_t *cells_out, uint8_t *proofs_out, const uint8_t *blob) {
    return compute_cells_and_kzg_proofs((Cell *)cells_out, (KZGProof *)proofs_out,
                                        (const Blob *)blob, &settings);
}

int EXPORT(recover)(uint8_t *cells_out, uint8_t *proofs_out, const uint64_t *indices,
                    const uint8_t *cells_in, uint32_t count) {
    return recover_cells_and_kzg_proofs((Cell *)cells_out, (KZGProof *)proofs_out, indices,
                                        (const Cell *)cells_in, count, &settings);
}

int EXPORT(verify_cells)(const uint8_t *commitments, const uint64_t *indices, const uint8_t *cells_in,
                         const uint8_t *proofs, uint32_t count) {
    bool ok = false;
    C_KZG_RET ret =
        verify_cell_kzg_proof_batch(&ok, (const Bytes48 *)commitments, indices,
                                    (const Cell *)cells_in, (const Bytes48 *)proofs, count,
                                    &settings);
    return verdict(ret, ok);
}
