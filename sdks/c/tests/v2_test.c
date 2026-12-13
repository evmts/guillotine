#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "guillotine.h"

static BlockInfoFFI make_block(uint64_t number, uint64_t base_fee) {
    BlockInfoFFI b;
    memset(&b, 0, sizeof b);
    b.number = number;
    b.timestamp = 1700000000;
    b.gas_limit = 30000000;
    b.coinbase[19] = 0xCB;
    b.base_fee = base_fee;
    b.chain_id = 1;
    return b;
}

static void u256_from_u64(uint8_t out[32], uint64_t v) {
    memset(out, 0, 32);
    for (int i = 0; i < 8; i++) {
        out[31 - i] = (uint8_t)(v >> (i * 8));
    }
}

static uint64_t u256_tail_u64(const uint8_t word[32]) {
    uint64_t v = 0;
    for (int i = 24; i < 32; i++) {
        v = (v << 8) | word[i];
    }
    return v;
}

static void test_set_block_info(void) {
    BlockInfoFFI b = make_block(42, 10);
    EvmHandle *evm = guillotine_evm_create(&b);
    assert(evm != NULL);

    uint8_t target[20] = {0};
    target[18] = 0x10;
    target[19] = 0x10;
    /* NUMBER; PUSH1 0; MSTORE; PUSH1 32; PUSH1 0; RETURN */
    const uint8_t code[] = {0x43, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3};
    assert(guillotine_set_code(evm, target, code, sizeof code));

    CallParams p;
    memset(&p, 0, sizeof p);
    p.caller[19] = 0xA0;
    p.to[18] = 0x10;
    p.to[19] = 0x10;
    p.gas = 100000;
    p.call_type = GUILLOTINE_CALL;

    EvmResult *r1 = guillotine_call(evm, &p);
    assert(r1 != NULL && r1->success && r1->output_len == 32);
    assert(u256_tail_u64(r1->output) == 42);
    guillotine_free_result(r1);

    b.number = 999999;
    assert(guillotine_set_block_info(evm, &b));

    EvmResult *r2 = guillotine_call(evm, &p);
    assert(r2 != NULL && r2->success && r2->output_len == 32);
    assert(u256_tail_u64(r2->output) == 999999);
    guillotine_free_result(r2);

    guillotine_evm_destroy(evm);
    puts("ok: guillotine_set_block_info updates block context in place");
}

static void test_hardfork_selection(void) {
    BlockInfoFFI b = make_block(1, 0);
    /* Invalid fork returns NULL */
    assert(guillotine_evm_create_with_fork(&b, 99) == NULL);

    /* EIP-1153 TSTORE/TLOAD: invalid on Shanghai, valid on Cancun */
    const uint8_t tstore_code[] = {
        0x60, 0x77, 0x60, 0x00, 0x5D, /* PUSH1 0x77; PUSH1 0; TSTORE */
        0x60, 0x00, 0x5C,             /* PUSH1 0; TLOAD */
        0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3
    };
    uint8_t target[20] = {0};
    target[19] = 0x20;

    EvmHandle *shanghai = guillotine_evm_create_with_fork(&b, GUILLOTINE_FORK_SHANGHAI);
    assert(shanghai != NULL);
    assert(guillotine_set_code(shanghai, target, tstore_code, sizeof tstore_code));
    CallParams p;
    memset(&p, 0, sizeof p);
    p.caller[19] = 0x01;
    p.to[19] = 0x20;
    p.gas = 100000;
    EvmResult *rs = guillotine_call(shanghai, &p);
    assert(rs != NULL && !rs->success);
    guillotine_free_result(rs);
    guillotine_evm_destroy(shanghai);

    EvmHandle *cancun = guillotine_evm_create_with_fork(&b, GUILLOTINE_FORK_CANCUN);
    assert(cancun != NULL);
    assert(guillotine_set_code(cancun, target, tstore_code, sizeof tstore_code));
    EvmResult *rc = guillotine_call(cancun, &p);
    assert(rc != NULL && rc->success && rc->output_len == 32);
    assert(u256_tail_u64(rc->output) == 0x77);
    guillotine_free_result(rc);
    guillotine_evm_destroy(cancun);

    /* EIP-7939 CLZ: valid on Osaka */
    const uint8_t clz_code[] = {
        0x60, 0x01, 0x1E, /* PUSH1 1; CLZ => 255 */
        0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3
    };
    EvmHandle *osaka = guillotine_evm_create_with_fork(&b, GUILLOTINE_FORK_OSAKA);
    assert(osaka != NULL);
    assert(guillotine_set_code(osaka, target, clz_code, sizeof clz_code));
    EvmResult *ro = guillotine_call(osaka, &p);
    assert(ro != NULL && ro->success && ro->output_len == 32);
    assert(u256_tail_u64(ro->output) == 255);
    guillotine_free_result(ro);
    guillotine_evm_destroy(osaka);

    puts("ok: guillotine_evm_create_with_fork enforces Shanghai/Cancun/Osaka semantics");
}

static void test_call_tracer(void) {
    BlockInfoFFI b = make_block(1, 0);
    EvmHandle *evm = guillotine_evm_create_call_tracer(&b);
    assert(evm != NULL);

    uint8_t parent[20] = {0}, child[20] = {0};
    parent[19] = 0xC1;
    child[19] = 0xC2;

    const uint8_t child_code[] = {0x60, 0x2A, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3};
    const uint8_t parent_code[] = {
        0x60, 0x20, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00,
        0x60, 0xC2, 0x61, 0xC3, 0x50, 0xFA, 0x50,
        0x60, 0x20, 0x60, 0x00, 0xF3
    };
    assert(guillotine_set_code(evm, child, child_code, sizeof child_code));
    assert(guillotine_set_code(evm, parent, parent_code, sizeof parent_code));

    CallParams p;
    memset(&p, 0, sizeof p);
    p.caller[19] = 0xA1;
    p.to[19] = 0xC1;
    p.gas = 200000;

    EvmResult *r = guillotine_call(evm, &p);
    assert(r != NULL && r->success);
    assert(r->trace_json_len > 0 && r->trace_json_len < 4096);
    char trace_buf[4096];
    memcpy(trace_buf, r->trace_json, r->trace_json_len);
    trace_buf[r->trace_json_len] = '\0';
    assert(strstr(trace_buf, "\"type\":\"STATICCALL\"") != NULL);
    assert(strstr(trace_buf, "\"type\":\"CALL\"") != NULL);
    guillotine_free_result(r);
    guillotine_evm_destroy(evm);

    puts("ok: guillotine_evm_create_call_tracer emits structured nested call JSON");
}

typedef struct MockHost {
    int account_calls;
    int storage_calls;
    int code_calls;
} MockHost;

/* Reads slot 0, adds 1, stores back to slot 0, returns new value. */
static const uint8_t HOST_INC_CODE[] = {
    0x60, 0x00, 0x54, /* PUSH1 0; SLOAD */
    0x60, 0x01, 0x01, /* PUSH1 1; ADD */
    0x80, 0x60, 0x00, 0x55, /* DUP1; PUSH1 0; SSTORE */
    0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3
};

static bool mock_get_account(void *ctx, const uint8_t address[20], GuillotineHostAccount *out) {
    MockHost *h = (MockHost *)ctx;
    h->account_calls++;
    if (address[19] == 0x55) {
        u256_from_u64(out->balance, 5000);
        out->nonce = 3;
        out->exists = true;
    } else {
        out->exists = false;
    }
    return true;
}

static bool mock_get_storage(void *ctx, const uint8_t address[20], const uint8_t key[32], uint8_t value_out[32]) {
    MockHost *h = (MockHost *)ctx;
    h->storage_calls++;
    if (address[19] == 0x55 && u256_tail_u64(key) == 0) {
        u256_from_u64(value_out, 41);
    } else {
        memset(value_out, 0, 32);
    }
    return true;
}

static size_t mock_get_code(void *ctx, const uint8_t address[20], uint8_t *buf, size_t buf_len) {
    MockHost *h = (MockHost *)ctx;
    h->code_calls++;
    if (address[19] != 0x55) return 0;
    if (buf == NULL || buf_len == 0) return sizeof HOST_INC_CODE;
    size_t n = buf_len < sizeof HOST_INC_CODE ? buf_len : sizeof HOST_INC_CODE;
    memcpy(buf, HOST_INC_CODE, n);
    return n;
}

static void test_host_vtable(void) {
    BlockInfoFFI b = make_block(10, 0);
    MockHost host = {0, 0, 0};
    GuillotineHostVTable vt = {
        .get_account = mock_get_account,
        .get_storage = mock_get_storage,
        .get_code = mock_get_code,
    };

    EvmHandle *evm = guillotine_evm_create_with_host(&b, &vt, &host);
    assert(evm != NULL);

    uint8_t target[20] = {0};
    target[19] = 0x55;
    uint8_t balance[32] = {0};
    for (unsigned i = 0; i < 32; ++i) assert(guillotine_get_balance(evm, target, balance));
    assert(u256_tail_u64(balance) == 5000 && host.code_calls == 0 && host.account_calls == 1);
    uint64_t nonce = 0;
    assert(guillotine_get_nonce(evm, target, &nonce));
    assert(host.code_calls == 2 && host.account_calls == 1);
    assert(nonce == 3);

    CallParams p;
    memset(&p, 0, sizeof p);
    p.caller[19] = 0x01;
    p.to[19] = 0x55;
    p.gas = 100000;

    EvmResult *r = guillotine_call(evm, &p);
    assert(r != NULL && r->success && r->output_len == 32);
    assert(u256_tail_u64(r->output) == 42);
    guillotine_free_result(r);

    uint8_t slot0[32] = {0}, val[32] = {0};
    assert(guillotine_get_storage(evm, target, slot0, val));
    assert(u256_tail_u64(val) == 42);
    assert(host.storage_calls == 1);

    guillotine_evm_destroy(evm);
    puts("ok: guillotine_evm_create_with_host lazily loads and caches external state");
}

/* CREATE from the zero address at nonce zero. */
static const uint8_t destination[20] = {
    0xbd, 0x77, 0x04, 0x16, 0xa3, 0x34, 0x5f, 0x91, 0xe4, 0xb3,
    0x45, 0x76, 0xcb, 0x80, 0x4a, 0x57, 0x6f, 0xa4, 0x8e, 0xb1,
};

static bool collision_account(void *ctx, const uint8_t address[20], GuillotineHostAccount *out) {
    (void)ctx;
    memset(out, 0, sizeof *out);
    out->exists = memcmp(address, destination, 20) == 0;
    return true;
}

static bool collision_slot(void *ctx, const uint8_t address[20], const uint8_t key[32], uint8_t out[32]) {
    (void)ctx;
    u256_from_u64(out, !memcmp(address, destination, 20) && u256_tail_u64(key) == 42 ? 7 : 0);
    return true;
}

static bool collision_presence(void *ctx, const uint8_t address[20], const uint8_t (*keys)[32],
                               size_t count, bool *out) {
    if (*(bool *)ctx) return false;
    *out = !memcmp(address, destination, 20);
    for (size_t i = 0; i < count; ++i) {
        if (u256_tail_u64(keys[i]) == 42) *out = false;
    }
    return true;
}

static void test_host_create_collision(void) {
    BlockInfoFFI block = make_block(10, 0);
    GuillotineHostVTableV2 vt = {
        .base = { .get_account = collision_account, .get_storage = collision_slot },
    };
    bool fail = true;
    assert(!guillotine_evm_create_with_host_v2(&block, &vt, &fail));
    vt.has_storage = collision_presence;
    TxParamsFFI tx = { .has_nonce = true, .gas_limit = 100000 };
    uint8_t key[32] = {0}, value[32] = {0};
    key[31] = 42;
    for (int warm = 0; warm < 2; ++warm) {
        EvmHandle *evm = guillotine_evm_create_with_host_v2(&block, &vt, &fail);
        assert(evm);
        uint64_t nonce = 0;
        if (warm) {
            assert(guillotine_get_storage(evm, destination, key, value));
            assert(u256_tail_u64(value) == 7);
        } else {
            assert(!guillotine_execute_tx(evm, &tx));
            assert(guillotine_get_nonce(evm, tx.from, &nonce) && nonce == 0);
            fail = false;
        }
        EvmResult *sim = guillotine_simulate_tx(evm, &tx);
        assert(sim && !sim->success && sim->gas_left == 0 && sim->output_len == 0);
        guillotine_free_result(sim);
        assert(guillotine_get_nonce(evm, tx.from, &nonce) && nonce == 0);
        EvmResult *res = guillotine_execute_tx(evm, &tx);
        assert(res && !res->success && res->gas_left == 0 && res->output_len == 0);
        guillotine_free_result(res);
        assert(guillotine_get_nonce(evm, tx.from, &nonce) && nonce == 1);
        assert(guillotine_get_nonce(evm, destination, &nonce) && nonce == 0);
        assert(guillotine_get_storage(evm, destination, key, value) && u256_tail_u64(value) == 7);
        guillotine_evm_destroy(evm);
    }
    puts("ok: callback CREATE checks unseen storage, preserves state, and propagates host failure");
}

static void test_host_balance_then_extcodehash(void) {
    BlockInfoFFI block = make_block(10, 0);
    MockHost host = {0};
    GuillotineHostVTable vt = { .get_account = mock_get_account, .get_code = mock_get_code };
    EvmHandle *evm = guillotine_evm_create_with_host(&block, &vt, &host);
    EvmHandle *local = guillotine_evm_create(&block);
    assert(evm && local);
    uint8_t target[20] = {0}, balance[32];
    target[19] = 0x55;
    u256_from_u64(balance, 5000);
    assert(guillotine_set_balance(local, target, balance));
    assert(guillotine_set_code(local, target, HOST_INC_CODE, sizeof HOST_INC_CODE));
    CallParams p = { .gas = 100000 };
    p.caller[19] = 0x30;
    p.to[19] = 0x60;
    /* BALANCE or EXTCODEHASH of 0x55, returned as a word. */
    uint8_t code[] = {0x60, 0x55, 0x31, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3};
    for (int hash = 0; hash < 2; ++hash) {
        if (hash) code[2] = 0x3f;
        assert(guillotine_set_code(evm, p.to, code, sizeof code));
        assert(guillotine_set_code(local, p.to, code, sizeof code));
        EvmResult *actual = guillotine_call(evm, &p);
        EvmResult *expected = guillotine_call(local, &p);
        assert(actual && actual->success && expected && expected->success);
        assert(actual->gas_left == expected->gas_left && actual->output_len == 32 && expected->output_len == 32);
        assert(!memcmp(actual->output, expected->output, 32));
        assert(host.code_calls == (hash ? 2 : 0));
        guillotine_free_result(actual);
        guillotine_free_result(expected);
    }
    guillotine_evm_destroy(local);
    guillotine_evm_destroy(evm);
    puts("ok: callback BALANCE defers bytecode and EXTCODEHASH matches the local database");
}

static void test_execute_tx(void) {
    BlockInfoFFI b = make_block(100, 10);
    EvmHandle *evm = guillotine_evm_create(&b);
    assert(evm != NULL);

    uint8_t sender[20] = {0}, target[20] = {0}, bal[32] = {0};
    sender[19] = 0xA1;
    target[19] = 0xB1;
    u256_from_u64(bal, 1000000000ULL);
    assert(guillotine_set_balance(evm, sender, bal));

    /* PUSH1 7; PUSH1 5; ADD; PUSH1 0; MSTORE; PUSH1 32; PUSH1 0; RETURN => 12 */
    const uint8_t code[] = {0x60, 0x07, 0x60, 0x05, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3};
    assert(guillotine_set_code(evm, target, code, sizeof code));

    TxParamsFFI tx;
    memset(&tx, 0, sizeof tx);
    tx.tx_type = 2;
    tx.from[19] = 0xA1;
    tx.to[19] = 0xB1;
    tx.has_to = true;
    tx.nonce = 0;
    tx.has_nonce = true;
    tx.gas_limit = 100000;
    u256_from_u64(tx.max_fee_per_gas, 20);
    tx.has_max_fee = true;
    u256_from_u64(tx.max_priority_fee_per_gas, 5);

    EvmResult *r = guillotine_execute_tx(evm, &tx);
    assert(r != NULL && r->success && r->output_len == 32);
    assert(u256_tail_u64(r->output) == 12);
    uint64_t gas_used = tx.gas_limit - r->gas_left;
    assert(gas_used > 21000);
    guillotine_free_result(r);

    uint64_t next_nonce = 0;
    assert(guillotine_get_nonce(evm, sender, &next_nonce));
    assert(next_nonce == 1);

    uint8_t cb_bal[32] = {0};
    assert(guillotine_get_balance(evm, b.coinbase, cb_bal));
    assert(u256_tail_u64(cb_bal) == gas_used * 5);

    /* EIP-7825 Osaka gas limit cap rejection */
    tx.gas_limit = 20000000;
    tx.nonce = 1;
    assert(guillotine_execute_tx(evm, &tx) == NULL);

    /* guillotine_simulate_tx must leave sender nonce, balance, and target untouched */
    uint64_t nonce_before = 0;
    assert(guillotine_get_nonce(evm, sender, &nonce_before));
    uint8_t bal_before[32] = {0}, bal_after[32] = {0};
    assert(guillotine_get_balance(evm, sender, bal_before));
    tx.gas_limit = 100000;
    tx.nonce = nonce_before;
    EvmResult *sim = guillotine_simulate_tx(evm, &tx);
    assert(sim != NULL && sim->success && sim->output_len == 32);
    assert(u256_tail_u64(sim->output) == 12);
    guillotine_free_result(sim);
    uint64_t nonce_after = 0;
    assert(guillotine_get_nonce(evm, sender, &nonce_after));
    assert(nonce_after == nonce_before);
    assert(guillotine_get_balance(evm, sender, bal_after));
    assert(memcmp(bal_before, bal_after, 32) == 0);

    guillotine_evm_destroy(evm);
    puts("ok: guillotine_execute_tx and guillotine_simulate_tx enforce EIP-1559, EIP-7825, and simulation isolation");
}

static bool fail_get_storage(void *ctx, const uint8_t address[20], const uint8_t key[32], uint8_t value_out[32]) {
    (void)ctx;
    (void)address;
    (void)key;
    (void)value_out;
    return false;
}

static void test_v3_setters_and_host_error(void) {
    BlockInfoFFI b = make_block(100, 10);
    EvmHandle *evm = guillotine_evm_create_tracing(&b);
    assert(evm != NULL);

    uint8_t gas_price[32], blob_fee[32], blob_cap[32];
    u256_from_u64(gas_price, 33);
    u256_from_u64(blob_fee, 7);
    u256_from_u64(blob_cap, 15);
    assert(guillotine_set_gas_price(evm, gas_price));
    assert(guillotine_set_blob_base_fee(evm, blob_fee));
    assert(guillotine_set_max_fee_per_blob_gas(evm, blob_cap));

    uint8_t bhashes[2][32];
    memset(bhashes, 0, sizeof bhashes);
    bhashes[0][31] = 0x99; /* block 99 */
    bhashes[1][31] = 0x98; /* block 98 */
    assert(guillotine_set_block_hashes(evm, bhashes, 2));
    uint8_t h97[32] = {0};
    h97[31] = 0x97;
    assert(guillotine_set_block_hash(evm, 97, h97));
    /* Out-of-range block number (>= current block) must be rejected */
    assert(!guillotine_set_block_hash(evm, 100, h97));

    uint8_t blobs[1][32];
    memset(blobs, 0, sizeof blobs);
    blobs[0][0] = 0x01;
    blobs[0][31] = 0x44;
    assert(guillotine_set_blob_hashes(evm, blobs, 1));

    /* Contract reads GASPRICE, BLOBBASEFEE, BLOBHASH(0), BLOCKHASH(97), returns sum of last bytes */
    uint8_t target[20] = {0};
    target[18] = 0x20;
    target[19] = 0x01;
    const uint8_t code[] = {
        0x3a,                   /* GASPRICE = 33 */
        0x4a, 0x01,             /* + BLOBBASEFEE (7) = 40 */
        0x60, 0x61, 0x40, 0x01, /* + BLOCKHASH(97) (0x97 = 151) = 191 */
        0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3
    };
    assert(guillotine_set_code(evm, target, code, sizeof code));

    AccessListEntryFFI al;
    memset(&al, 0, sizeof al);
    memcpy(al.address, target, 20);
    assert(guillotine_set_access_list(evm, &al, 1));
    assert(guillotine_set_authorization_list(evm, NULL, 0));
    assert(guillotine_set_trace_limits(evm, 3, GUILLOTINE_TRACE_UNLIMITED));

    CallParams p;
    memset(&p, 0, sizeof p);
    p.caller[19] = 0xA2;
    memcpy(p.to, target, 20);
    p.gas = 200000;
    uint8_t caller_bal[32];
    u256_from_u64(caller_bal, 1000000000ULL);
    assert(guillotine_set_balance(evm, p.caller, caller_bal));
    EvmResult *r = guillotine_call(evm, &p);
    assert(r != NULL && r->success && r->output_len == 32);
    assert(u256_tail_u64(r->output) == 33 + 7 + 0x97);
    /* max_steps=3 must truncate trace JSON cleanly without altering execution */
    assert(r->trace_json != NULL && r->trace_json_len > 0);
    char tbuf[4096];
    size_t copy_len = r->trace_json_len < sizeof tbuf - 1 ? r->trace_json_len : sizeof tbuf - 1;
    memcpy(tbuf, r->trace_json, copy_len);
    tbuf[copy_len] = '\0';
    assert(strstr(tbuf, "\"truncated\":true") != NULL);
    guillotine_free_result(r);

    assert(guillotine_reset_touched(evm));
    assert(guillotine_set_access_list(evm, NULL, 0));
    assert(guillotine_set_blob_hashes(evm, NULL, 0));
    assert(guillotine_set_max_fee_per_blob_gas(evm, NULL));
    guillotine_evm_destroy(evm);

    /* Host error injection: get_storage returning false must fail cleanly (no crash) */
    MockHost host = {0, 0, 0};
    GuillotineHostVTable bad_vt = {
        .get_account = mock_get_account,
        .get_storage = fail_get_storage,
        .get_code = mock_get_code,
    };
    EvmHandle *bad_evm = guillotine_evm_create_with_host(&b, &bad_vt, &host);
    assert(bad_evm != NULL);
    CallParams bp;
    memset(&bp, 0, sizeof bp);
    bp.caller[19] = 0x01;
    bp.to[19] = 0x55;
    bp.gas = 100000;
    EvmResult *br = guillotine_call(bad_evm, &bp);
    assert(br == NULL || !br->success);
    if (br != NULL) guillotine_free_result(br);
    guillotine_evm_destroy(bad_evm);

    puts("ok: C ABI v3 setters, bounded tracing, reset_touched, and host error injection");
}

int main(void) {
    guillotine_init();
    test_set_block_info();
    test_hardfork_selection();
    test_call_tracer();
    test_host_vtable();
    test_host_create_collision();
    test_host_balance_then_extcodehash();
    test_execute_tx();
    test_v3_setters_and_host_error();
    guillotine_cleanup();
    puts("ALL C ABI V2 TESTS PASSED");
    return 0;
}
