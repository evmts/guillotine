#include <stddef.h>
#include <stdio.h>
#include "guillotine.h"

/* Header-only check; this does not load or execute the native EVM. */
int main(void) {
    if (sizeof(((BlockInfoFFI *)0)->coinbase) != 20 ||
        sizeof(((CallParams *)0)->value) != 32 ||
        sizeof(EvmConfiguration) != 1 || sizeof(CFusionType) != 1) {
        fputs("C ABI array or enum width mismatch\n", stderr);
        return 1;
    }
#if UINTPTR_MAX == UINT64_MAX && defined(__LP64__)
    if (sizeof(BlockInfoFFI) != 104 || sizeof(CallParams) != 136 ||
        sizeof(EvmResult) != 144 || sizeof(AccountStateFFI) != 104 ||
        offsetof(CallParams, salt) != 97 ||
        offsetof(EvmResult, trace_json) != 128) {
        fputs("64-bit C ABI layout mismatch\n", stderr);
        return 1;
    }
    /* C ABI v4. The TypeScript bindings pack these layouts by offset. */
    if (sizeof(GuillotineExecutionOptions) != 24 ||
        offsetof(GuillotineExecutionOptions, enable_cold_tier0) != 4 ||
        offsetof(GuillotineExecutionOptions, enable_jit) != 5 ||
        offsetof(GuillotineExecutionOptions, enable_fusion) != 6 ||
        offsetof(GuillotineExecutionOptions, jit_hot_threshold) != 8 ||
        offsetof(GuillotineExecutionOptions, cold_tier0_osr_gas) != 16 ||
        sizeof(GuillotineJitStats) != 32 ||
        sizeof(TxParamsFFI) != 232 || offsetof(TxParamsFFI, input) != 208 ||
        offsetof(TxParamsFFI, disable_balance_check) != 224 ||
        sizeof(GuillotineBlockTx) != 288 || offsetof(GuillotineBlockTx, access_list) != 232 ||
        offsetof(GuillotineBlockTx, authorizations_len) != 280 ||
        sizeof(GuillotineBlockTxResult) != 80 || offsetof(GuillotineBlockTxResult, output) != 24 ||
        offsetof(GuillotineBlockTxResult, logs) != 40 ||
        offsetof(GuillotineBlockTxResult, created_address) != 56 ||
        offsetof(GuillotineBlockTxResult, has_created_address) != 76 ||
        sizeof(GuillotineBlockResult) != 56 || offsetof(GuillotineBlockResult, gas_used) != 16 ||
        offsetof(GuillotineBlockResult, threads) != 24 ||
        offsetof(GuillotineBlockResult, executions) != 32 ||
        offsetof(GuillotineBlockResult, validations) != 48) {
        fputs("64-bit C ABI v4 layout mismatch\n", stderr);
        return 1;
    }
#endif
    puts("C header types and layout checks passed; native execution not tested.");
    return 0;
}
