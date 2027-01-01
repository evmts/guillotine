/*
 * WebAssembly entry points for the unmodified c-kzg library.
 *
 * This file contains no cryptography. It owns one KZGSettings value, exposes the
 * public c-kzg functions through flat pointers, and lets the host allocate
 * buffers. Every function returns the C_KZG_RET of the library call it wraps.
 */
#include "ckzg.h"

#include <malloc.h>
#include <stdlib.h>
#include <string.h>

#define EXPORT(name) __attribute__((export_name(name), used))

/* Sizes of the Ethereum trusted setup; c-kzg keeps its own copies private. */
#define SETUP_G1_BYTES (FIELD_ELEMENTS_PER_BLOB * 48)
#define SETUP_G2_BYTES (65 * 96)

static KZGSettings settings;

EXPORT("kz_malloc") void *kz_malloc(size_t size) {
    return malloc(size);
}

/*
 * The build maps `free` to this function in the c-kzg sources. Memory that is
 * zero once it is unused keeps the snapshot small: only live data has to ship.
 */
#undef free
void free(void *ptr);

EXPORT("kz_free") void kz_free(void *ptr) {
    if (ptr == NULL) return;
    memset(ptr, 0, malloc_usable_size(ptr));
    free(ptr);
}

EXPORT("kz_load")
int kz_load(const uint8_t *g1_monomial, const uint8_t *g1_lagrange, const uint8_t *g2_monomial, uint32_t precompute) {
    return load_trusted_setup(
        &settings,
        g1_monomial,
        SETUP_G1_BYTES,
        g1_lagrange,
        SETUP_G1_BYTES,
        g2_monomial,
        SETUP_G2_BYTES,
        precompute
    );
}

EXPORT("kz_blob_to_commitment")
int kz_blob_to_commitment(KZGCommitment *out, const Blob *blob) {
    return blob_to_kzg_commitment(out, blob, &settings);
}

EXPORT("kz_compute_proof")
int kz_compute_proof(KZGProof *proof, Bytes32 *y, const Blob *blob, const Bytes32 *z) {
    return compute_kzg_proof(proof, y, blob, z, &settings);
}

EXPORT("kz_compute_blob_proof")
int kz_compute_blob_proof(KZGProof *out, const Blob *blob, const Bytes48 *commitment) {
    return compute_blob_kzg_proof(out, blob, commitment, &settings);
}

EXPORT("kz_verify_proof")
int kz_verify_proof(
    bool *ok, const Bytes48 *commitment, const Bytes32 *z, const Bytes32 *y, const Bytes48 *proof
) {
    return verify_kzg_proof(ok, commitment, z, y, proof, &settings);
}

EXPORT("kz_verify_blob_proof")
int kz_verify_blob_proof(bool *ok, const Blob *blob, const Bytes48 *commitment, const Bytes48 *proof) {
    return verify_blob_kzg_proof(ok, blob, commitment, proof, &settings);
}

EXPORT("kz_verify_blob_batch")
int kz_verify_blob_batch(
    bool *ok, const Blob *blobs, const Bytes48 *commitments, const Bytes48 *proofs, uint32_t count
) {
    return verify_blob_kzg_proof_batch(ok, blobs, commitments, proofs, count, &settings);
}

/* Either output may be NULL; c-kzg then skips it. */
EXPORT("kz_cells_and_proofs")
int kz_cells_and_proofs(Cell *cells, KZGProof *proofs, const Blob *blob) {
    return compute_cells_and_kzg_proofs(cells, proofs, blob, &settings);
}

EXPORT("kz_recover")
int kz_recover(
    Cell *cells_out, KZGProof *proofs_out, const uint64_t *indices, const Cell *cells, uint32_t count
) {
    return recover_cells_and_kzg_proofs(cells_out, proofs_out, indices, cells, count, &settings);
}

EXPORT("kz_verify_cells")
int kz_verify_cells(
    bool *ok,
    const Bytes48 *commitments,
    const uint64_t *indices,
    const Cell *cells,
    const Bytes48 *proofs,
    uint32_t count
) {
    return verify_cell_kzg_proof_batch(ok, commitments, indices, cells, proofs, count, &settings);
}
