/* C ABI v4: execution tiers (guillotine_evm_create_with_options) and deterministic
 * parallel block execution (guillotine_execute_block_parallel). */
#define _POSIX_C_SOURCE 200809L
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "guillotine.h"

static int failures = 0;
#define CHECK(cond)                                                             \
    do {                                                                        \
        if (!(cond)) {                                                          \
            fprintf(stderr, "FAIL %s:%d: %s (last error: %s)\n", __FILE__,      \
                    __LINE__, #cond, guillotine_get_last_error());              \
            failures++;                                                         \
        }                                                                       \
    } while (0)

static BlockInfoFFI make_block(uint64_t base_fee) {
    BlockInfoFFI b;
    memset(&b, 0, sizeof b);
    b.number = 100;
    b.timestamp = 1700000000;
    b.gas_limit = 30000000;
    b.coinbase[19] = 0xCB;
    b.base_fee = base_fee;
    b.chain_id = 1;
    return b;
}

static void addr(uint8_t out[20], uint8_t last) {
    memset(out, 0, 20);
    out[19] = last;
}

static void u256_from_u64(uint8_t out[32], uint64_t v) {
    memset(out, 0, 32);
    for (int i = 0; i < 8; i++) out[31 - i] = (uint8_t)(v >> (i * 8));
}

static uint64_t u256_tail_u64(const uint8_t word[32]) {
    uint64_t v = 0;
    for (int i = 24; i < 32; i++) v = (v << 8) | word[i];
    return v;
}

/* Counts 4096 down to 0 (106496 static gas, above the 50000 Tier 0 promotion
 * threshold), then increments slot 0 and returns it:
 *   PUSH2 0x1000
 *   JUMPDEST            pc 3
 *   PUSH1 1 SWAP1 SUB   i = i - 1
 *   DUP1 PUSH1 3 JUMPI  loop while i != 0
 *   PUSH1 0 SLOAD PUSH1 1 ADD DUP1 PUSH1 0 SSTORE
 *   PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN */
static const uint8_t LOOP_CODE[] = {
    0x61, 0x10, 0x00, 0x5b, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x03, 0x57,
    0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x80, 0x60, 0x00, 0x55,
    0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3};

/* PUSH1 0 SLOAD PUSH1 1 ADD DUP1 PUSH1 0 SSTORE PUSH1 0 MSTORE PUSH1 32 PUSH1 0 RETURN */
static const uint8_t COUNTER_CODE[] = {
    0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x80, 0x60, 0x00, 0x55,
    0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3};
/* PUSH1 18 PUSH1 12 PUSH1 0 CODECOPY PUSH1 18 PUSH1 0 RETURN, then COUNTER_CODE. */
static const uint8_t COUNTER_INITCODE[] = {
    0x60, 0x12, 0x60, 0x0c, 0x60, 0x00, 0x39, 0x60, 0x12, 0x60, 0x00, 0xf3,
    0x60, 0x00, 0x54, 0x60, 0x01, 0x01, 0x80, 0x60, 0x00, 0x55,
    0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3};
/* PUSH1 0xAA PUSH1 0 PUSH1 0 LOG1 STOP: one log with topic 0xAA and no data. */
static const uint8_t LOG_CODE[] = {0x60, 0xaa, 0x60, 0x00, 0x60, 0x00, 0xa1, 0x00};
/* PUSH1 42 PUSH1 0 MSTORE PUSH1 32 PUSH1 0 REVERT: reverts with the word 42. */
static const uint8_t REVERT_CODE[] = {0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xfd};

#define LOOP_CALLS 6

typedef struct LoopRun {
    bool success[LOOP_CALLS];
    uint64_t gas_left[LOOP_CALLS];
    uint64_t output[LOOP_CALLS];
} LoopRun;

/* Call the loop contract LOOP_CALLS times: the first call is cold (Tier 0 and its
 * promotion), later ones are cached, and with the JIT the code turns hot. */
static void run_loop(EvmHandle *evm, LoopRun *run) {
    /* 0x1010: addresses up to 0x11 are precompiles on Osaka. */
    uint8_t target[20];
    addr(target, 0x10);
    target[18] = 0x10;
    CHECK(guillotine_set_code(evm, target, LOOP_CODE, sizeof LOOP_CODE));
    CallParams p;
    memset(&p, 0, sizeof p);
    p.caller[19] = 0xA0;
    memcpy(p.to, target, 20);
    p.gas = 1000000;
    p.call_type = GUILLOTINE_CALL;
    for (int i = 0; i < LOOP_CALLS; i++) {
        EvmResult *r = guillotine_call(evm, &p);
        CHECK(r != NULL);
        if (r == NULL) return;
        run->success[i] = r->success;
        run->gas_left[i] = r->gas_left;
        CHECK(r->output_len == 32);
        run->output[i] = r->output_len == 32 ? u256_tail_u64(r->output) : 0;
        guillotine_free_result(r);
    }
}

static void test_options_default(void) {
    GuillotineExecutionOptions o;
    memset(&o, 0xff, sizeof o);
    guillotine_execution_options_default(&o);
    CHECK(o.struct_size == sizeof o);
    CHECK(o.enable_cold_tier0 && o.enable_fusion && !o.enable_jit);
    CHECK(o.jit_hot_threshold == GUILLOTINE_JIT_HOT_THRESHOLD_DEFAULT);
    CHECK(o.cold_tier0_osr_gas == GUILLOTINE_COLD_TIER0_OSR_GAS_DEFAULT);
    guillotine_execution_options_default(NULL);

    BlockInfoFFI b = make_block(0);
    EvmHandle *evm = guillotine_evm_create_with_options(&b, NULL);
    CHECK(evm != NULL);
    GuillotineExecutionOptions got;
    memset(&got, 0, sizeof got);
    CHECK(guillotine_get_execution_options(evm, &got));
    CHECK(got.struct_size == sizeof got);
    CHECK(got.enable_cold_tier0 && got.enable_fusion && !got.enable_jit);
    CHECK(got.cold_tier0_osr_gas == GUILLOTINE_COLD_TIER0_OSR_GAS_DEFAULT);
    GuillotineJitStats stats;
    CHECK(!guillotine_get_jit_stats(evm, &stats));
    CHECK(!guillotine_get_execution_options(evm, NULL));
    guillotine_evm_destroy(evm);

    /* The tracer follows Tier 1 schedules, so a tracing handle reports Tier 0 off. */
    EvmHandle *tracing = guillotine_evm_create_tracing(&b);
    CHECK(tracing != NULL);
    CHECK(guillotine_get_execution_options(tracing, &got));
    CHECK(!got.enable_cold_tier0 && !got.enable_jit);
    guillotine_evm_destroy(tracing);
    CHECK(!guillotine_get_execution_options(NULL, &got));
    puts("ok: default execution options match guillotine_evm_create and are reported back");
}

static void test_options_rejected(void) {
    BlockInfoFFI b = make_block(0);
    GuillotineExecutionOptions o;
    guillotine_execution_options_default(&o);
    CHECK(guillotine_evm_create_with_options(NULL, &o) == NULL);

    o.struct_size = (uint32_t)sizeof o - 1;
    CHECK(guillotine_evm_create_with_options(&b, &o) == NULL);
    CHECK(strstr(guillotine_get_last_error(), "struct_size") != NULL);

    guillotine_execution_options_default(&o);
    o.cold_tier0_osr_gas = 1;
    CHECK(guillotine_evm_create_with_options(&b, &o) == NULL);
    CHECK(strstr(guillotine_get_last_error(), "cold_tier0_osr_gas") != NULL);

    /* Without Tier 0 there is no promotion, so the threshold is not read. */
    o.enable_cold_tier0 = false;
    EvmHandle *evm = guillotine_evm_create_with_options(&b, &o);
    CHECK(evm != NULL);
    guillotine_evm_destroy(evm);

    /* A struct from a later header: the known prefix is read. */
    guillotine_execution_options_default(&o);
    o.struct_size = (uint32_t)sizeof o + 16;
    evm = guillotine_evm_create_with_options(&b, &o);
    CHECK(evm != NULL);
    guillotine_evm_destroy(evm);
    puts("ok: unreadable options and unsupported thresholds are rejected");
}

/* Every tier combination returns the results of the default handle, call by call. */
static void test_tiers_agree(void) {
    BlockInfoFFI b = make_block(0);
    EvmHandle *reference = guillotine_evm_create(&b);
    CHECK(reference != NULL);
    LoopRun expected;
    memset(&expected, 0, sizeof expected);
    run_loop(reference, &expected);
    guillotine_evm_destroy(reference);
    for (int i = 0; i < LOOP_CALLS; i++) {
        CHECK(expected.success[i]);
        CHECK(expected.output[i] == (uint64_t)i + 1);
        CHECK(expected.gas_left[i] < 1000000 - 106496);
    }

    int native_handles = 0;
    for (int bits = 0; bits < 8; bits++) {
        GuillotineExecutionOptions o;
        guillotine_execution_options_default(&o);
        o.enable_fusion = (bits & 1) != 0;
        o.enable_cold_tier0 = (bits & 2) != 0;
        o.enable_jit = (bits & 4) != 0;
        o.jit_hot_threshold = 3;
        EvmHandle *evm = guillotine_evm_create_with_options(&b, &o);
        CHECK(evm != NULL);
        if (evm == NULL) continue;

        GuillotineExecutionOptions got;
        memset(&got, 0, sizeof got);
        CHECK(guillotine_get_execution_options(evm, &got));
        CHECK(got.enable_fusion == o.enable_fusion);
        CHECK(got.enable_cold_tier0 == o.enable_cold_tier0);
        CHECK(got.enable_jit == (o.enable_jit && guillotine_jit_supported()));
        if (got.enable_jit) CHECK(got.jit_hot_threshold == 3);

        LoopRun run;
        memset(&run, 0, sizeof run);
        run_loop(evm, &run);
        for (int i = 0; i < LOOP_CALLS; i++) {
            CHECK(run.success[i] == expected.success[i]);
            CHECK(run.output[i] == expected.output[i]);
            CHECK(run.gas_left[i] == expected.gas_left[i]);
        }

        GuillotineJitStats stats;
        memset(&stats, 0, sizeof stats);
        if (got.enable_jit) {
            CHECK(guillotine_get_jit_stats(evm, &stats));
            /* Calls 1 and 2 are below the threshold of 3; calls 3 to 6 are native. */
            CHECK(stats.compile_failures == 0);
            CHECK(stats.interpreted_frames == 2);
            CHECK(stats.native_frames == LOOP_CALLS - 2);
            native_handles++;
        } else {
            CHECK(!guillotine_get_jit_stats(evm, &stats));
        }
        guillotine_evm_destroy(evm);
    }
    CHECK(native_handles == (guillotine_jit_supported() ? 4 : 0));
    printf("ok: 8 tier combinations agree on %d calls each (%d handles ran native code)\n",
           LOOP_CALLS, native_handles);
}

/* ------------------------------------------------------------------------- */
/* Parallel block execution                                                   */
/* ------------------------------------------------------------------------- */

#define SENDERS 4
#define BLOCK_TXS 28
static const uint8_t SENDER_IDS[SENDERS] = {0xA1, 0xA2, 0xA3, 0xA4};
#define RECIPIENT 0xB0
#define COUNTER 0xC1
#define LOGGER 0xC2
#define REVERTER 0xC3

static EvmHandle *block_handle(void) {
    BlockInfoFFI b = make_block(10);
    EvmHandle *evm = guillotine_evm_create(&b);
    CHECK(evm != NULL);
    uint8_t a[20], bal[32];
    u256_from_u64(bal, 1000000000000ULL);
    for (int i = 0; i < SENDERS; i++) {
        addr(a, SENDER_IDS[i]);
        CHECK(guillotine_set_balance(evm, a, bal));
    }
    addr(a, COUNTER);
    CHECK(guillotine_set_code(evm, a, COUNTER_CODE, sizeof COUNTER_CODE));
    addr(a, LOGGER);
    CHECK(guillotine_set_code(evm, a, LOG_CODE, sizeof LOG_CODE));
    addr(a, REVERTER);
    CHECK(guillotine_set_code(evm, a, REVERT_CODE, sizeof REVERT_CODE));
    return evm;
}

/* An EIP-1559 transaction from sender `s` paying a tip of 2 over the base fee of 10. */
static GuillotineBlockTx tx_from(int s, uint64_t nonces[SENDERS]) {
    GuillotineBlockTx tx;
    memset(&tx, 0, sizeof tx);
    tx.params.tx_type = 2;
    tx.params.from[19] = SENDER_IDS[s];
    tx.params.nonce = nonces[s]++;
    tx.params.has_nonce = true;
    tx.params.gas_limit = 200000;
    u256_from_u64(tx.params.max_fee_per_gas, 20);
    tx.params.has_max_fee = true;
    u256_from_u64(tx.params.max_priority_fee_per_gas, 2);
    return tx;
}

static GuillotineBlockTx call_tx(int s, uint64_t nonces[SENDERS], uint8_t to, uint64_t value) {
    GuillotineBlockTx tx = tx_from(s, nonces);
    tx.params.to[19] = to;
    tx.params.has_to = true;
    u256_from_u64(tx.params.value, value);
    return tx;
}

/* Nonce chains of four senders, a contended storage slot, transfers between the
 * senders, a log, a revert and a contract creation. */
static void build_block(GuillotineBlockTx txs[BLOCK_TXS]) {
    uint64_t nonces[SENDERS] = {0, 0, 0, 0};
    int n = 0;
    txs[n++] = call_tx(0, nonces, RECIPIENT, 1000);
    txs[n++] = call_tx(1, nonces, COUNTER, 0);
    txs[n++] = call_tx(0, nonces, COUNTER, 0);
    txs[n++] = call_tx(2, nonces, LOGGER, 0);
    txs[n++] = call_tx(1, nonces, REVERTER, 0);
    txs[n] = tx_from(3, nonces);
    txs[n].params.input = COUNTER_INITCODE;
    txs[n].params.input_len = sizeof COUNTER_INITCODE;
    n++;
    txs[n++] = call_tx(2, nonces, SENDER_IDS[3], 5);
    txs[n++] = call_tx(0, nonces, COUNTER, 0);
    while (n < BLOCK_TXS) {
        int s = n % SENDERS;
        txs[n] = (n % 5 == 0) ? call_tx(s, nonces, SENDER_IDS[(s + 1) % SENDERS], (uint64_t)n)
                              : call_tx(s, nonces, n % 7 == 0 ? LOGGER : COUNTER, 0);
        n++;
    }
}

typedef struct PostState {
    uint64_t balances[SENDERS + 2]; /* low 64 bits: senders, recipient, coinbase */
    uint64_t nonces[SENDERS];
    uint64_t counter;
} PostState;

static void read_post_state(EvmHandle *evm, PostState *out) {
    uint8_t a[20], word[32], zero[32] = {0};
    for (int i = 0; i < SENDERS; i++) {
        addr(a, SENDER_IDS[i]);
        CHECK(guillotine_get_balance(evm, a, word));
        out->balances[i] = u256_tail_u64(word);
        CHECK(guillotine_get_nonce(evm, a, &out->nonces[i]));
    }
    addr(a, RECIPIENT);
    CHECK(guillotine_get_balance(evm, a, word));
    out->balances[SENDERS] = u256_tail_u64(word);
    addr(a, 0xCB);
    CHECK(guillotine_get_balance(evm, a, word));
    out->balances[SENDERS + 1] = u256_tail_u64(word);
    addr(a, COUNTER);
    CHECK(guillotine_get_storage(evm, a, zero, word));
    out->counter = u256_tail_u64(word);
}

static bool same_logs(const LogEntry *a, size_t a_len, const LogEntry *b, size_t b_len) {
    if (a_len != b_len) return false;
    for (size_t i = 0; i < a_len; i++) {
        if (memcmp(a[i].address, b[i].address, 20) != 0) return false;
        if (a[i].topics_len != b[i].topics_len || a[i].data_len != b[i].data_len) return false;
        if (memcmp(a[i].topics, b[i].topics, a[i].topics_len * 32) != 0) return false;
        if (memcmp(a[i].data, b[i].data, a[i].data_len) != 0) return false;
    }
    return true;
}

static bool same_tx_result(const GuillotineBlockTxResult *a, const GuillotineBlockTxResult *b) {
    return a->success == b->success && a->gas_used == b->gas_used && a->gas_left == b->gas_left &&
           a->output_len == b->output_len && memcmp(a->output, b->output, a->output_len) == 0 &&
           same_logs(a->logs, a->logs_len, b->logs, b->logs_len) &&
           a->has_created_address == b->has_created_address &&
           memcmp(a->created_address, b->created_address, 20) == 0;
}

static void test_parallel_block(void) {
    GuillotineBlockTx txs[BLOCK_TXS];
    build_block(txs);

    /* The oracle: the same transactions, one guillotine_execute_tx at a time. */
    EvmHandle *serial = block_handle();
    EvmHandle *one = block_handle();
    EvmHandle *four = block_handle();
    GuillotineBlockResult *r1 = guillotine_execute_block_parallel(one, txs, BLOCK_TXS, 1);
    GuillotineBlockResult *r4 = guillotine_execute_block_parallel(four, txs, BLOCK_TXS, 4);
    CHECK(r1 != NULL && r4 != NULL);
    if (r1 == NULL || r4 == NULL) return;
    CHECK(r1->results_len == BLOCK_TXS && r4->results_len == BLOCK_TXS);
    CHECK(r1->threads == 1 && r4->threads == 4);
    CHECK(r1->executions == BLOCK_TXS + r1->reexecutions);
    CHECK(r4->executions == BLOCK_TXS + r4->reexecutions);
    CHECK(r1->gas_used == r4->gas_used);

    uint64_t total_gas = 0, logs = 0, reverted = 0, created = 0;
    for (size_t i = 0; i < BLOCK_TXS; i++) {
        const GuillotineBlockTxResult *a = &r1->results[i], *b = &r4->results[i];
        CHECK(same_tx_result(a, b));
        EvmResult *s = guillotine_execute_tx(serial, &txs[i].params);
        CHECK(s != NULL);
        if (s == NULL) continue;
        CHECK(s->success == b->success);
        CHECK(s->gas_left == b->gas_left);
        CHECK(txs[i].params.gas_limit - s->gas_left == b->gas_used);
        CHECK(s->output_len == b->output_len && memcmp(s->output, b->output, b->output_len) == 0);
        CHECK(same_logs(s->logs, s->logs_len, b->logs, b->logs_len));
        CHECK(s->has_created_address == b->has_created_address);
        CHECK(memcmp(s->created_address, b->created_address, 20) == 0);
        guillotine_free_result(s);
        total_gas += b->gas_used;
        logs += b->logs_len;
        if (!b->success) reverted++;
        if (b->has_created_address) created++;
    }
    CHECK(r4->gas_used == total_gas);
    CHECK(reverted == 1 && created == 1 && logs >= 1);
    /* Transaction 4 reverts with the word 42; transaction 3 logs topic 0xAA. */
    CHECK(!r4->results[4].success && r4->results[4].output_len == 32);
    CHECK(u256_tail_u64(r4->results[4].output) == 42);
    CHECK(r4->results[3].logs_len == 1 && r4->results[3].logs[0].topics_len == 1);
    CHECK(r4->results[3].logs[0].topics[0][31] == 0xaa && r4->results[3].logs[0].address[19] == LOGGER);
    /* Transaction 1 is the first counter call and returns 1. */
    CHECK(r4->results[1].success && u256_tail_u64(r4->results[1].output) == 1);

    PostState ps, p1, p4;
    read_post_state(serial, &ps);
    read_post_state(one, &p1);
    read_post_state(four, &p4);
    CHECK(memcmp(&ps, &p1, sizeof ps) == 0);
    CHECK(memcmp(&ps, &p4, sizeof ps) == 0);
    /* The coinbase earned the tip of 2 per gas; the base fee of 10 is burned. */
    CHECK(p4.balances[SENDERS + 1] == total_gas * 2);
    CHECK(p4.counter >= 3);

    /* The created contract holds the counter runtime on every handle. */
    uint8_t *code = NULL;
    size_t code_len = 0;
    CHECK(guillotine_get_code(four, r4->results[5].created_address, &code, &code_len));
    CHECK(code_len == sizeof COUNTER_CODE && memcmp(code, COUNTER_CODE, code_len) == 0);
    guillotine_free_code(code, code_len);

    guillotine_free_block_result(r1);
    guillotine_free_block_result(r4);
    guillotine_free_block_result(NULL);
    guillotine_evm_destroy(serial);
    guillotine_evm_destroy(one);
    guillotine_evm_destroy(four);
    printf("ok: a %d-transaction block gives identical results and post-state serially, "
           "with 1 worker and with 4 workers\n", BLOCK_TXS);
}

static void test_block_rejected(void) {
    GuillotineBlockTx txs[BLOCK_TXS];
    build_block(txs);
    EvmHandle *evm = block_handle();
    PostState before, after;
    read_post_state(evm, &before);

    /* Transaction 2 is sender 0's second one: its nonce must be 1. */
    txs[2].params.nonce = 7;
    CHECK(guillotine_execute_block_parallel(evm, txs, BLOCK_TXS, 4) == NULL);
    CHECK(strstr(guillotine_get_last_error(), "transaction 2") != NULL);
    CHECK(strstr(guillotine_get_last_error(), "NonceMismatch") != NULL);
    read_post_state(evm, &after);
    CHECK(memcmp(&before, &after, sizeof before) == 0);
    txs[2].params.nonce = 1;

    /* An access list cannot ride on a legacy transaction. */
    AccessListEntryFFI entry;
    memset(&entry, 0, sizeof entry);
    txs[0].params.tx_type = 0;
    txs[0].access_list = &entry;
    txs[0].access_list_len = 1;
    CHECK(guillotine_execute_block_parallel(evm, txs, BLOCK_TXS, 2) == NULL);
    CHECK(strstr(guillotine_get_last_error(), "transaction 0") != NULL);
    txs[0].params.tx_type = 2;
    txs[0].access_list = NULL;
    txs[0].access_list_len = 0;

    CHECK(guillotine_execute_block_parallel(evm, txs, BLOCK_TXS, 0) == NULL);
    CHECK(guillotine_execute_block_parallel(evm, txs, BLOCK_TXS, GUILLOTINE_MAX_BLOCK_THREADS + 1) == NULL);
    CHECK(guillotine_execute_block_parallel(evm, NULL, BLOCK_TXS, 2) == NULL);
    CHECK(guillotine_execute_block_parallel(NULL, txs, BLOCK_TXS, 2) == NULL);
    read_post_state(evm, &after);
    CHECK(memcmp(&before, &after, sizeof before) == 0);

    /* An empty block is valid and changes nothing. */
    GuillotineBlockResult *empty = guillotine_execute_block_parallel(evm, NULL, 0, 4);
    CHECK(empty != NULL && empty->results_len == 0 && empty->gas_used == 0);
    guillotine_free_block_result(empty);

    /* After the rejections the handle still executes the valid block. */
    GuillotineBlockResult *ok = guillotine_execute_block_parallel(evm, txs, BLOCK_TXS, 3);
    CHECK(ok != NULL && ok->results_len == BLOCK_TXS);
    guillotine_free_block_result(ok);
    guillotine_evm_destroy(evm);

    /* Block execution is Osaka with in-memory state only. */
    BlockInfoFFI b = make_block(10);
    EvmHandle *shanghai = guillotine_evm_create_with_fork(&b, GUILLOTINE_FORK_SHANGHAI);
    CHECK(shanghai != NULL);
    CHECK(guillotine_execute_block_parallel(shanghai, txs, BLOCK_TXS, 2) == NULL);
    guillotine_evm_destroy(shanghai);
    puts("ok: an invalid block is rejected with its transaction index and leaves the state unchanged");
}

/* A handle created with the JIT and Tier 0 runs blocks too, and its own calls
 * afterwards see the state the block installed. */
static void test_block_on_tier_handle(void) {
    GuillotineBlockTx txs[BLOCK_TXS];
    build_block(txs);
    EvmHandle *plain = block_handle();
    GuillotineBlockResult *expected = guillotine_execute_block_parallel(plain, txs, BLOCK_TXS, 2);
    CHECK(expected != NULL);

    BlockInfoFFI b = make_block(10);
    GuillotineExecutionOptions o;
    guillotine_execution_options_default(&o);
    o.enable_jit = true;
    o.enable_cold_tier0 = true;
    o.jit_hot_threshold = 1;
    EvmHandle *evm = guillotine_evm_create_with_options(&b, &o);
    CHECK(evm != NULL);
    uint8_t a[20], bal[32];
    u256_from_u64(bal, 1000000000000ULL);
    for (int i = 0; i < SENDERS; i++) {
        addr(a, SENDER_IDS[i]);
        CHECK(guillotine_set_balance(evm, a, bal));
    }
    addr(a, COUNTER);
    CHECK(guillotine_set_code(evm, a, COUNTER_CODE, sizeof COUNTER_CODE));
    addr(a, LOGGER);
    CHECK(guillotine_set_code(evm, a, LOG_CODE, sizeof LOG_CODE));
    addr(a, REVERTER);
    CHECK(guillotine_set_code(evm, a, REVERT_CODE, sizeof REVERT_CODE));

    GuillotineBlockResult *r = guillotine_execute_block_parallel(evm, txs, BLOCK_TXS, 4);
    CHECK(r != NULL);
    if (r != NULL && expected != NULL) {
        CHECK(r->results_len == expected->results_len);
        for (size_t i = 0; i < r->results_len && i < expected->results_len; i++) {
            CHECK(same_tx_result(&r->results[i], &expected->results[i]));
        }
    }
    PostState want, got;
    read_post_state(plain, &want);
    read_post_state(evm, &got);
    CHECK(memcmp(&want, &got, sizeof want) == 0);

    /* The handle's own (JIT) call continues from the counter the block left. */
    CallParams p;
    memset(&p, 0, sizeof p);
    p.caller[19] = 0x77;
    p.to[19] = COUNTER;
    p.gas = 100000;
    EvmResult *call = guillotine_call(evm, &p);
    CHECK(call != NULL && call->success && call->output_len == 32);
    if (call != NULL && call->output_len == 32) CHECK(u256_tail_u64(call->output) == want.counter + 1);
    guillotine_free_result(call);

    guillotine_free_block_result(r);
    guillotine_free_block_result(expected);
    guillotine_evm_destroy(evm);
    guillotine_evm_destroy(plain);
    puts("ok: a JIT + Tier 0 handle executes a parallel block and continues from its post-state");
}

/* PUSH1 0 x5, ADDRESS, GAS, CALL, STOP: the contract calls itself with all its gas
 * until the 1024 call depth limit stops it. One code hash runs at every depth, so the
 * outer frame is cold and the nested ones are cached or hot. */
static void test_recursion_agrees(void) {
    static const uint8_t RECURSIVE_CODE[] = {0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00,
                                             0x60, 0x00, 0x30, 0x5a, 0xf1, 0x00};
    const uint64_t gas = 16000000; /* below the EIP-7825 transaction gas cap */
    BlockInfoFFI b = make_block(0);
    uint64_t expected_left = 0;
    for (int bits = 0; bits < 8; bits++) {
        GuillotineExecutionOptions o;
        guillotine_execution_options_default(&o);
        o.enable_fusion = (bits & 1) != 0;
        o.enable_cold_tier0 = (bits & 2) != 0;
        o.enable_jit = (bits & 4) != 0;
        o.jit_hot_threshold = 1;
        EvmHandle *evm = guillotine_evm_create_with_options(&b, &o);
        CHECK(evm != NULL);
        if (evm == NULL) continue;
        uint8_t target[20];
        addr(target, 0x42);
        target[0] = 0x42;
        CHECK(guillotine_set_code(evm, target, RECURSIVE_CODE, sizeof RECURSIVE_CODE));
        CallParams p;
        memset(&p, 0, sizeof p);
        p.caller[19] = 0xA0;
        memcpy(p.to, target, 20);
        p.gas = gas;
        EvmResult *r = guillotine_call(evm, &p);
        CHECK(r != NULL && r->success);
        if (r != NULL) {
            /* Every frame returns its unused gas, so the chain costs far less than
             * it was given: the intrinsic 21000 and a few dozen gas per level. */
            CHECK(r->gas_left < gas - 21000 && r->gas_left > gas - 200000);
            if (bits == 0) expected_left = r->gas_left;
            CHECK(r->gas_left == expected_left);
        }
        guillotine_free_result(r);
        guillotine_evm_destroy(evm);
    }
    puts("ok: a self-recursive contract reaches the depth limit with the same gas in all 8 tier combinations");
}

static void test_parallel_block_mixed_tx_types(void) {
    BlockInfoFFI b = make_block(10);
    EvmHandle *evm = guillotine_evm_create(&b);
    CHECK(evm != NULL);
    if (evm == NULL) return;

    uint8_t blob_fee[32], blob_cap[32];
    u256_from_u64(blob_fee, 5);
    u256_from_u64(blob_cap, 10);
    CHECK(guillotine_set_blob_base_fee(evm, blob_fee));

    uint8_t s0[20], s1[20], s2[20], s3[20], s4[20], target[20], bal[32];
    addr(s0, 0x50); addr(s1, 0x51); addr(s2, 0x52); addr(s3, 0x53); addr(s4, 0x54);
    addr(target, 0x60); target[18] = 0x20;
    u256_from_u64(bal, 100000000000ULL);
    CHECK(guillotine_set_balance(evm, s0, bal));
    CHECK(guillotine_set_balance(evm, s1, bal));
    CHECK(guillotine_set_balance(evm, s2, bal));
    CHECK(guillotine_set_balance(evm, s3, bal));
    CHECK(guillotine_set_balance(evm, s4, bal));
    CHECK(guillotine_set_code(evm, target, COUNTER_CODE, sizeof COUNTER_CODE));

    uint8_t slot0[1][32];
    memset(slot0, 0, sizeof slot0);
    AccessListEntryFFI al;
    memset(&al, 0, sizeof al);
    memcpy(al.address, target, 20);
    al.storage_keys = slot0;
    al.storage_keys_len = 1;

    uint8_t bhash[1][32];
    memset(bhash, 0, sizeof bhash);
    bhash[0][0] = 0x01;
    bhash[0][31] = 0xab;

    AuthorizationFFI auth;
    memset(&auth, 0, sizeof auth);
    auth.chain_id = 1;
    memcpy(auth.address, target, 20);
    auth.nonce = 0;
    auth.y_parity = 0;
    auth.r[31] = 1;
    auth.s[31] = 1;

    GuillotineBlockTx txs[5];
    memset(txs, 0, sizeof txs);
    /* Tx 0: Legacy (type 0) */
    txs[0].params.tx_type = 0;
    memcpy(txs[0].params.from, s0, 20);
    memcpy(txs[0].params.to, target, 20);
    txs[0].params.has_to = true;
    txs[0].params.has_nonce = true;
    txs[0].params.gas_limit = 100000;
    u256_from_u64(txs[0].params.gas_price, 15);

    /* Tx 1: EIP-2930 (type 1) with access list */
    txs[1].params.tx_type = 1;
    memcpy(txs[1].params.from, s1, 20);
    memcpy(txs[1].params.to, target, 20);
    txs[1].params.has_to = true;
    txs[1].params.has_nonce = true;
    txs[1].params.gas_limit = 100000;
    u256_from_u64(txs[1].params.gas_price, 15);
    txs[1].access_list = &al;
    txs[1].access_list_len = 1;

    /* Tx 2: EIP-1559 (type 2) */
    txs[2].params.tx_type = 2;
    memcpy(txs[2].params.from, s2, 20);
    memcpy(txs[2].params.to, target, 20);
    txs[2].params.has_to = true;
    txs[2].params.has_nonce = true;
    txs[2].params.gas_limit = 100000;
    u256_from_u64(txs[2].params.max_fee_per_gas, 20);
    txs[2].params.has_max_fee = true;
    u256_from_u64(txs[2].params.max_priority_fee_per_gas, 2);

    /* Tx 3: EIP-4844 (type 3) with blob hash + cap */
    txs[3].params.tx_type = 3;
    memcpy(txs[3].params.from, s3, 20);
    memcpy(txs[3].params.to, target, 20);
    txs[3].params.has_to = true;
    txs[3].params.has_nonce = true;
    txs[3].params.gas_limit = 100000;
    u256_from_u64(txs[3].params.max_fee_per_gas, 20);
    txs[3].params.has_max_fee = true;
    u256_from_u64(txs[3].params.max_priority_fee_per_gas, 2);
    txs[3].blob_hashes = bhash;
    txs[3].blob_hashes_len = 1;
    txs[3].max_fee_per_blob_gas = blob_cap;

    /* Tx 4: EIP-7702 (type 4) with authorization tuple */
    txs[4].params.tx_type = 4;
    memcpy(txs[4].params.from, s4, 20);
    memcpy(txs[4].params.to, target, 20);
    txs[4].params.has_to = true;
    txs[4].params.has_nonce = true;
    txs[4].params.gas_limit = 150000;
    u256_from_u64(txs[4].params.max_fee_per_gas, 20);
    txs[4].params.has_max_fee = true;
    u256_from_u64(txs[4].params.max_priority_fee_per_gas, 2);
    txs[4].authorizations = &auth;
    txs[4].authorizations_len = 1;

    GuillotineBlockResult *r = guillotine_execute_block_parallel(evm, txs, 5, 4);
    CHECK(r != NULL);
    if (r != NULL) {
        CHECK(r->results_len == 5);
        for (size_t i = 0; i < 5; i++) {
            CHECK(r->results[i].success);
            CHECK(r->results[i].output_len == 32);
            if (r->results[i].output_len == 32) {
                CHECK(u256_tail_u64(r->results[i].output) == (uint64_t)(i + 1));
            }
        }
        guillotine_free_block_result(r);
    }
    guillotine_evm_destroy(evm);
    puts("ok: parallel block execution handles mixed tx types 0, 1, 2, 3, and 4");
}

int main(void) {
    if (sizeof(GuillotineExecutionOptions) != 24 || sizeof(GuillotineJitStats) != 32 ||
        offsetof(GuillotineExecutionOptions, cold_tier0_osr_gas) != 16) {
        fputs("C ABI v4 option layout mismatch\n", stderr);
        return 1;
    }
#if UINTPTR_MAX == UINT64_MAX && defined(__LP64__)
    if (sizeof(GuillotineBlockTx) != 288 || sizeof(GuillotineBlockTxResult) != 80 ||
        sizeof(GuillotineBlockResult) != 56 || offsetof(GuillotineBlockTx, access_list) != 232 ||
        offsetof(GuillotineBlockResult, executions) != 32) {
        fputs("64-bit C ABI v4 block layout mismatch\n", stderr);
        return 1;
    }
#endif
    guillotine_init();
    test_options_default();
    test_options_rejected();
    test_tiers_agree();
    test_recursion_agrees();
    test_parallel_block();
    test_block_rejected();
    test_block_on_tier_handle();
    test_parallel_block_mixed_tx_types();
    guillotine_cleanup();
    if (failures != 0) {
        fprintf(stderr, "%d C ABI V4 CHECK(S) FAILED\n", failures);
        return 1;
    }
    puts("ALL C ABI V4 TESTS PASSED");
    return 0;
}
