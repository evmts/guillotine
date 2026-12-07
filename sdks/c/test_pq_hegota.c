#include "guillotine.h"
#include <assert.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

_Static_assert(sizeof(GuillotineFrameTxFFI) == 192, "frame tx ABI");
_Static_assert(offsetof(GuillotineFrameTxFFI, frames) == 128, "frame pointer");
_Static_assert(sizeof(GuillotineFrameFFI) == 48, "frame ABI");
_Static_assert(sizeof(GuillotineClaimFFI) == 65, "claim ABI");

static bool verify(void *ctx, const GuillotineClaimFFI *claims, size_t count,
                   const uint8_t *proof, size_t length) {
    return ctx != NULL && count == 1 && claims[0].scheme == 1 && length == 1 && proof[0] == 42;
}

static void vector(EvmHandle *evm, unsigned address, const char *path) {
    uint8_t input[20000];
    FILE *file = fopen(path, "rb");
    assert(file);
    size_t length = fread(input, 1, sizeof(input), file);
    assert(length > 0 && length < sizeof(input) && !ferror(file));
    assert(fclose(file) == 0);
    CallParams call = {0};
    call.to[18] = (uint8_t)(address >> 8);
    call.to[19] = (uint8_t)address;
    call.gas = 1000000;
    call.input = input;
    call.input_len = length;
    EvmResult *result = guillotine_call(evm, &call);
    assert(result && result->success && result->output_len == 32 && result->output[31] == 1);
    guillotine_free_result(result);
    input[length - 1] ^= 1; /* changed message */
    result = guillotine_call(evm, &call);
    assert(result && result->success);
    assert(result->output_len == 0 || (result->output_len == 32 && result->output[31] == 0));
    guillotine_free_result(result);
}

int main(void) {
    guillotine_init();
    BlockInfoFFI block = {0};
    block.gas_limit = 30000000;
    block.chain_id = 1;
    EvmHandle *amsterdam = guillotine_evm_create_with_fork(&block, GUILLOTINE_FORK_AMSTERDAM);
    assert(amsterdam);
    guillotine_evm_destroy(amsterdam);
    EvmHandle *evm = guillotine_evm_create_with_fork(&block, GUILLOTINE_FORK_BOGOTA);
    assert(evm);
    assert(!guillotine_enable_pq_precompiles(NULL, true));
    assert(guillotine_enable_pq_precompiles(evm, true));
    /* Mounted precompiles reject insufficient gas; empty accounts would succeed. */
    for (unsigned address = 0x200; address <= 0x204; address++) {
        CallParams call = {0};
        call.to[18] = (uint8_t)(address >> 8);
        call.to[19] = (uint8_t)address;
        call.gas = 1;
        EvmResult *result = guillotine_call(evm, &call);
        assert(result && !result->success);
        guillotine_free_result(result);
    }
    vector(evm, 0x200, "sdks/c/testdata/mldsa44.bin");
    vector(evm, 0x204, "sdks/c/testdata/leansphincs.bin");
    uint8_t sender[20] = {0}, target[20] = {0}, balance[32] = {0};
    sender[19] = 0x41;
    target[19] = 0x42;
    balance[28] = 1;
    const uint8_t approve[] = {0x60, 2, 0x5f, 0x5f, 0xaa};
    const uint8_t store[] = {0x60, 42, 0x5f, 0x55, 0};
    assert(guillotine_set_balance(evm, sender, balance));
    assert(guillotine_set_code(evm, sender, approve, sizeof(approve)));
    assert(guillotine_set_code(evm, target, store, sizeof(store)));
    GuillotineFrameFFI frames[2] = {0};
    frames[0].mode = 1;
    memcpy(frames[0].target, sender, 20);
    frames[0].gas_limit = 100000;
    frames[1].mode = 2;
    memcpy(frames[1].target, target, 20);
    frames[1].gas_limit = 100000;
    GuillotineFrameTxFFI tx = {0};
    memcpy(tx.from, sender, 20);
    tx.nonce_key[23] = 7;
    tx.gas_limit = 300000;
    tx.max_fee_per_gas[31] = 1;
    tx.frames = frames;
    tx.frames_len = 2;
    GuillotineClaimFFI claim = {0};
    claim.scheme = 1;
    uint8_t proof = 42;
    tx.claims = &claim;
    tx.claims_len = 1;
    tx.proof = &proof;
    tx.proof_len = 1;
    assert(guillotine_execute_frame_tx(evm, &tx) == NULL);
    tx.verifier = verify;
    tx.verifier_context = &proof;
    EvmResult *result = guillotine_execute_frame_tx(evm, &tx);
    if (!result) fprintf(stderr, "%s\n", guillotine_get_last_error());
    assert(result && result->success);
    guillotine_free_result(result);
    uint8_t key[32] = {0}, value[32];
    assert(guillotine_get_storage(evm, target, key, value));
    assert(value[31] == 42);
    assert(guillotine_execute_frame_tx(evm, &tx) == NULL); /* replay */
    tx.nonce = 1;
    proof = 0;
    assert(guillotine_execute_frame_tx(evm, &tx) == NULL);
    proof = 42;
    result = guillotine_execute_frame_tx(evm, &tx);
    assert(result && result->success); /* invalid proof did not consume nonce */
    guillotine_free_result(result);
    assert(guillotine_enable_pq_precompiles(evm, false));
    guillotine_evm_destroy(evm);
    guillotine_cleanup();
    return 0;
}
