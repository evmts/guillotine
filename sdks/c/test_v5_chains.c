#include "guillotine.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static void test_ethereum_blob_settlement(void) {
    BlockInfoFFI block = {.chain_id = 1, .gas_limit = 30000000, .base_fee = 1};
    for (int chain = 0; chain < 2; ++chain) {
        EvmHandle *vm = chain ? guillotine_evm_create_for_chain(&block, 1, NULL) : guillotine_evm_create(&block);
        assert(vm);
        TxParamsFFI tx = {.tx_type = 3, .has_to = true, .gas_limit = 50000, .has_max_fee = true};
        tx.from[19] = 0xc1;
        tx.to[19] = 0xc2;
        tx.max_fee_per_gas[31] = 1;
        uint8_t funds[32] = {[27] = 1}, got[32];
        const uint8_t hashes[1][32] = {{1}};
        const uint8_t fee[32] = {[31] = 3}, low[32] = {[31] = 2};
        assert(guillotine_set_balance(vm, tx.from, funds));
        assert(guillotine_set_blob_hashes(vm, hashes, 1));
        assert(guillotine_set_blob_base_fee(vm, fee));
        assert(guillotine_set_max_fee_per_blob_gas(vm, low));
        EvmResult *r = chain ? guillotine_execute_chain_tx(vm, &tx, NULL) : guillotine_execute_tx(vm, &tx);
        assert(!r);
        uint64_t nonce;
        assert(guillotine_get_nonce(vm, tx.from, &nonce) && nonce == 0);
        assert(guillotine_get_balance(vm, tx.from, got) && !memcmp(got, funds, 32));
        assert(guillotine_set_max_fee_per_blob_gas(vm, fee));
        for (int updated = 0; updated < 2; ++updated) {
            if (updated) assert(guillotine_set_block_info(vm, &block));
            r = chain ? guillotine_execute_chain_tx(vm, &tx, NULL) : guillotine_execute_tx(vm, &tx);
            assert(r && r->success && r->gas_left == 29000);
            guillotine_free_result(r);
            assert(guillotine_get_balance(vm, tx.from, got));
            uint64_t balance = 0;
            for (size_t b = 24; b < 32; ++b) balance = (balance << 8) | got[b];
            assert(balance == (UINT64_C(1) << 32) - 3 * 131072 - (updated ? 42000 : 21000));
        }
        guillotine_evm_destroy(vm);
    }
}

static void test_arbitrum_deposit_logs(void) {
    BlockInfoFFI block = {.chain_id = 42161, .gas_limit = 30000000, .base_fee = 100000000};
    EvmHandle *vm = guillotine_evm_create_for_chain(&block, 42161, NULL);
    assert(vm);
    TxParamsFFI tx = {.has_to = true, .gas_limit = 500000};
    tx.from[18] = 0x12;
    tx.to[18] = 0x34;
    tx.gas_price[28] = 0x10;
    uint8_t funds[32] = {[23] = 1};
    const uint8_t code[] = {0x5f, 0x5f, 0xa0, 0x00}; /* LOG0 then STOP */
    assert(guillotine_set_balance(vm, tx.from, funds));
    assert(guillotine_set_code(vm, tx.to, code, sizeof(code)));
    const uint8_t envelope[] = {0xc0}, deposit[] = {0x64};
    GuillotineChainTxMeta meta = {.tx_envelope = envelope, .tx_envelope_len = sizeof(envelope), .has_l1_context = true};
    EvmResult *result = guillotine_execute_chain_tx(vm, &tx, &meta);
    assert(result && result->success && result->logs_len == 1);
    assert(!memcmp(result->logs[0].address, tx.to, 20));
    guillotine_free_result(result);
    meta.tx_envelope = deposit;
    meta.tx_envelope_len = sizeof(deposit);
    meta.is_deposit = true;
    tx.value[31] = 1;
    for (int i = 0; i < 2; ++i) {
        result = guillotine_execute_chain_tx(vm, &tx, &meta);
        assert(result && result->success && result->logs_len == 0);
        assert(result->selfdestructs_len == 0 && result->accessed_storage_len == 0);
        guillotine_free_result(result);
    }
    guillotine_evm_destroy(vm);
}

/* Ethereum returns prev_randao. BSC, Polygon, Avalanche and Flare return difficulty. */
static void test_opcode_0x44(void) {
    /* DIFFICULTY, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN */
    const uint8_t code[] = {0x44, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3};
    const uint64_t chains[] = {1, 56, 137, 43114, 14};
    for (size_t i = 0; i < sizeof(chains) / sizeof(chains[0]); ++i) {
        BlockInfoFFI block = {.number = 90000000, .timestamp = 1794405600, .gas_limit = 30000000, .chain_id = chains[i], .difficulty = 2};
        if (chains[i] == 43114 || chains[i] == 14) block.coinbase[0] = 1;
        memset(block.prev_randao, 0x77, 32);
        EvmHandle *vm = guillotine_evm_create_for_chain(&block, chains[i], NULL);
        if (!vm) fprintf(stderr, "chain %zu: %s\n", i, guillotine_get_last_error());
        assert(vm);
        CallParams call = {.gas = 100000};
        call.caller[19] = 0xc1;
        call.to[19] = 0xc2;
        assert(guillotine_set_code(vm, call.to, code, sizeof(code)));
        for (int updated = 0; updated < 2; ++updated) {
            if (updated) {
                block.difficulty = 1;
                assert(guillotine_set_block_info(vm, &block));
            }
            uint8_t expected[32] = {0};
            if (chains[i] == 1) memset(expected, 0x77, 32);
            else expected[31] = (uint8_t)block.difficulty;
            EvmResult *result = guillotine_simulate(vm, &call);
            assert(result && result->success && result->output_len == 32);
            assert(!memcmp(result->output, expected, 32));
            guillotine_free_result(result);
        }
        guillotine_evm_destroy(vm);
    }
}

int main(void) {
    size_t count = guillotine_chain_count();
    assert(count > 0);
    for (size_t i = 0; i < count; ++i) {
        GuillotineChainInfo info, found;
        uint64_t id = 0;
        assert(guillotine_chain_info_at(i, &info));
        assert(info.is_supported && info.chain_id != 0);
        assert(info.name_len > 0 && info.name_len < sizeof(info.name));
        assert(info.name[info.name_len] == 0);
        assert(guillotine_chain_id_from_name(info.name, info.name_len, &id));
        assert(id == info.chain_id);
        assert(guillotine_chain_info(id, &found));
        assert(memcmp(&info, &found, sizeof(info)) == 0);
        assert(info.max_initcode_size >= info.max_bytecode_size);
        assert(info.block_gas_limit > 0);
        for (size_t j = 0; j < i; ++j) {
            GuillotineChainInfo previous;
            assert(guillotine_chain_info_at(j, &previous));
            assert(previous.chain_id != id);
        }
    }
    GuillotineChainInfo out;
    memset(&out, 0xa5, sizeof(out));
    GuillotineChainInfo saved = out;
    assert(!guillotine_chain_info(999999999, &out));
    assert(strstr(guillotine_get_last_error(), "registered"));
    assert(memcmp(&out, &saved, sizeof(out)) == 0);
    assert(guillotine_chain_info(4663, &out) && out.chain_id == 4663);
    assert(!guillotine_chain_info_at(count, &out));
    assert(!guillotine_chain_info_at(SIZE_MAX, &out));
    assert(!guillotine_chain_info(1, NULL));
    assert(!guillotine_chain_info_at(0, NULL));
    uint64_t id = 123;
    assert(!guillotine_chain_id_from_name(NULL, 1, &id));
    assert(!guillotine_chain_id_from_name(NULL, 0, &id));
    assert(!guillotine_chain_id_from_name("unregistered-chain", 18, &id));
    assert(id == 123);
    assert(guillotine_chain_id_from_name("robinhood", 9, &id) && id == 4663);
    assert(!guillotine_chain_id_from_name("ethereum", 8, NULL));
    assert(guillotine_chain_id_from_name("optimism", 8, &id) && id == 10);
    assert(guillotine_chain_id_from_name("op_mainnet", 10, &id) && id == 10);
    assert(guillotine_chain_id_from_name("arbitrum", 8, &id) && id == 42161);
    assert(!guillotine_chain_id_from_name("base\0extra", 10, &id));
    assert(!guillotine_get_chain_id(NULL, &id));
    guillotine_init();
    test_ethereum_blob_settlement();
    test_arbitrum_deposit_logs();
    test_opcode_0x44();
    BlockInfoFFI block = {0};
    block.chain_id = UINT64_MAX;
    block.gas_limit = 30000000;
    EvmHandle *handle = guillotine_evm_create(&block);
    assert(handle != NULL);
    assert(guillotine_get_chain_id(handle, &id) && id == UINT64_MAX);
    assert(!guillotine_get_chain_id(handle, NULL));
    block.chain_id = 8453;
    assert(guillotine_set_block_info(handle, &block));
    assert(guillotine_get_chain_id(handle, &id) && id == 8453);
    guillotine_evm_destroy(handle);
    assert(!guillotine_get_chain_id(handle, &id));
    assert(id == 8453);
    block.number = 90000000;
    block.timestamp = 1800000000;
    block.base_fee = 100;
    block.gas_limit = 60000000;
    assert(guillotine_evm_create_for_chain(&block, 999999999, NULL) == NULL);
    assert(strstr(guillotine_get_last_error(), "registered"));
    for (size_t which = 0; which < 2; ++which) {
        uint64_t chain = which ? 143 : 137;
        EvmHandle *vm = guillotine_evm_create_for_chain(&block, chain, NULL);
        assert(vm);
        uint8_t sender[20] = {0}, receiver[20] = {0}, balance[32] = {0};
        sender[19] = 0xc1;
        receiver[19] = 0xc2;
        balance[27] = 1; /* 2^32 wei */
        assert(guillotine_set_balance(vm, sender, balance));
        TxParamsFFI tx = {0};
        memcpy(tx.from, sender, 20);
        memcpy(tx.to, receiver, 20);
        tx.has_to = true;
        tx.gas_limit = 50000;
        tx.gas_price[31] = 100;
        EvmResult *result = guillotine_execute_chain_tx(vm, &tx, NULL);
        assert(result && result->success);
        guillotine_free_result(result);
        uint8_t got[32];
        assert(guillotine_get_balance(vm, sender, got));
        uint64_t remaining = 0;
        for (size_t b = 24; b < 32; ++b) remaining = (remaining << 8) | got[b];
        assert(remaining == (UINT64_C(1) << 32) - (which ? 50000 : 21000) * 100);
        if (!which) {
            GuillotineChainInfo polygon;
            assert(guillotine_chain_info(137, &polygon));
            assert(guillotine_get_balance(vm, polygon.base_fee_collector, got));
            uint64_t collected = 0;
            for (size_t b = 24; b < 32; ++b) collected = (collected << 8) | got[b];
            assert(collected == 2100000);
        }
        guillotine_evm_destroy(vm);
    }
    block.chain_id = 8453;
    memset(block.coinbase, 0, 20);
    block.coinbase[0] = 0x42;
    block.coinbase[19] = 0x11;
    EvmHandle *base = guillotine_evm_create_for_chain(&block, 8453, NULL);
    if (!base) fprintf(stderr, "Base creation failed: %s\n", guillotine_get_last_error());
    assert(base);
    TxParamsFFI tx = {0};
    const uint8_t base_sender[20] = {0x7e, 0x5f, 0x45, 0x52, 0x09, 0x1a, 0x69, 0x12, 0x5d, 0x5d, 0xfc, 0xb7, 0xb8, 0xc2, 0x65, 0x90, 0x29, 0x39, 0x5b, 0xdf};
    memcpy(tx.from, base_sender, 20);
    tx.to[19] = 0xc2;
    tx.has_to = true;
    tx.gas_limit = 50000;
    tx.gas_price[31] = 103;
    uint8_t funded[32] = {0};
    funded[26] = 1;
    assert(guillotine_set_balance(base, tx.from, funded));
    assert(!guillotine_execute_chain_tx(base, &tx, NULL));
    assert(strstr(guillotine_get_last_error(), "MissingTxEnvelope"));
    /* Signed Base legacy transfer, test private key 1, nonce 0, gas price 103. */
    const uint8_t envelope[] = {0xf8, 0x61, 0x80, 0x67, 0x82, 0xc3, 0x50, 0x94, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xc2, 0x80, 0x80, 0x82, 0x42, 0x2d, 0xa0, 0x79, 0xbe, 0x66, 0x7e, 0xf9, 0xdc, 0xbb, 0xac, 0x55, 0xa0, 0x62, 0x95, 0xce, 0x87, 0x0b, 0x07, 0x02, 0x9b, 0xfc, 0xdb, 0x2d, 0xce, 0x28, 0xd9, 0x59, 0xf2, 0x81, 0x5b, 0x16, 0xf8, 0x17, 0x98, 0xa0, 0x2b, 0xf1, 0x41, 0xf4, 0x8f, 0x6d, 0x39, 0x2a, 0x50, 0xeb, 0x42, 0x79, 0xbe, 0x11, 0xe9, 0x91, 0x06, 0xa2, 0xd4, 0x47, 0x4b, 0x91, 0x1c, 0x93, 0x07, 0x31, 0xf8, 0x96, 0x46, 0x67, 0xfd, 0x6e};
    GuillotineChainTxMeta meta = {0};
    meta.tx_envelope = envelope;
    meta.tx_envelope_len = sizeof(envelope);
    meta.has_l1_context = true;
    meta.l1_base_fee[30] = 3;
    meta.l1_base_fee[31] = 232;
    meta.l1_base_fee_scalar = 1000000;
    meta.operator_fee_constant = 7;
    EvmResult *result = guillotine_execute_chain_tx(base, &tx, &meta);
    if (!result) fprintf(stderr, "%s\n", guillotine_get_last_error());
    assert(result && result->success);
    guillotine_free_result(result);
    uint8_t vault[20] = {0x42}, got[32];
    vault[19] = 0x19;
    assert(guillotine_get_balance(base, vault, got));
    uint64_t collected = 0;
    for (size_t b = 24; b < 32; ++b) collected = (collected << 8) | got[b];
    assert(collected == 2100000);
    vault[19] = 0x1a;
    assert(guillotine_get_balance(base, vault, got));
    collected = 0;
    for (size_t b = 24; b < 32; ++b) collected = (collected << 8) | got[b];
    assert(collected > 0);
    vault[19] = 0x1b;
    assert(guillotine_get_balance(base, vault, got));
    assert(got[31] == 7);
    /* BALANCE of Base's ActivationRegistry is warm from message-call entry. */
    uint8_t code[] = {0x73, 0x84, 0x53, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0x31, 0x50, 0x00};
    assert(guillotine_set_code(base, tx.to, code, sizeof(code)));
    CallParams call = {0};
    memcpy(call.caller, tx.from, 20);
    memcpy(call.to, tx.to, 20);
    call.gas = 100000;
    result = guillotine_simulate(base, &call);
    assert(result && result->success && result->gas_left == 78895);
    guillotine_free_result(result);
    StateDumpFFI *dump = guillotine_dump_state(base);
    assert(dump && dump->accounts_count >= 5);
    guillotine_free_state_dump(dump);
    guillotine_evm_destroy(base);
    guillotine_cleanup();
    printf("v5 chain registry: %zu entries passed\n", count);
    return 0;
}
