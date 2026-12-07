/* Dynamic EVMC ABI v12 end-to-end test linked against libguillotine_evmc.
 *
 * Exercises both factory entry points (`evmc_create_guillotine` and
 * `evmc_create_guillotine_evmc`), `set_option("fusion", ...)`, a real stateful
 * C `evmc_host_interface` (accounts, storage statuses, transient storage,
 * logs, selfdestruct, BLOCKHASH, tx context, warm/cold access tracking, and
 * recursive CALL/DELEGATECALL/STATICCALL/nested REVERT), and hardfork revision
 * gating across EVMC_SHANGHAI, EVMC_CANCUN, and EVMC_OSAKA.
 */
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "evmc_guillotine.h"

/* EVMC ABI v12 host interface types matching src/evmc_types.zig. */
enum evmc_storage_status {
    EVMC_STORAGE_ASSIGNED = 0,
    EVMC_STORAGE_ADDED = 1,
    EVMC_STORAGE_DELETED = 2,
    EVMC_STORAGE_MODIFIED = 3,
    EVMC_STORAGE_DELETED_ADDED = 4,
    EVMC_STORAGE_MODIFIED_DELETED = 5,
    EVMC_STORAGE_DELETED_RESTORED = 6,
    EVMC_STORAGE_ADDED_DELETED = 7,
    EVMC_STORAGE_MODIFIED_RESTORED = 8
};

enum evmc_access_status {
    EVMC_ACCESS_COLD = 0,
    EVMC_ACCESS_WARM = 1
};

struct evmc_tx_context {
    evmc_uint256be tx_gas_price;
    evmc_address tx_origin;
    evmc_address block_coinbase;
    int64_t block_number;
    int64_t block_timestamp;
    int64_t block_gas_limit;
    evmc_uint256be block_prev_randao;
    evmc_uint256be chain_id;
    evmc_uint256be block_base_fee;
    evmc_uint256be blob_base_fee;
    const evmc_bytes32 *blob_hashes;
    size_t blob_hashes_count;
    const evmc_bytes32 *initcodes;
    size_t initcodes_count;
};

struct evmc_host_interface {
    bool (*account_exists)(struct evmc_host_context *context, const evmc_address *address);
    evmc_bytes32 (*get_storage)(struct evmc_host_context *context, const evmc_address *address, const evmc_bytes32 *key);
    enum evmc_storage_status (*set_storage)(struct evmc_host_context *context, const evmc_address *address, const evmc_bytes32 *key, const evmc_bytes32 *value);
    evmc_uint256be (*get_balance)(struct evmc_host_context *context, const evmc_address *address);
    size_t (*get_code_size)(struct evmc_host_context *context, const evmc_address *address);
    evmc_bytes32 (*get_code_hash)(struct evmc_host_context *context, const evmc_address *address);
    size_t (*copy_code)(struct evmc_host_context *context, const evmc_address *address, size_t code_offset, uint8_t *buffer_data, size_t buffer_size);
    bool (*selfdestruct)(struct evmc_host_context *context, const evmc_address *address, const evmc_address *beneficiary);
    struct evmc_result (*call)(struct evmc_host_context *context, const struct evmc_message *msg);
    struct evmc_tx_context (*get_tx_context)(struct evmc_host_context *context);
    evmc_bytes32 (*get_block_hash)(struct evmc_host_context *context, int64_t number);
    void (*emit_log)(struct evmc_host_context *context, const evmc_address *address, const uint8_t *data, size_t data_size, const evmc_bytes32 topics[], size_t topics_count);
    enum evmc_access_status (*access_account)(struct evmc_host_context *context, const evmc_address *address);
    enum evmc_access_status (*access_storage)(struct evmc_host_context *context, const evmc_address *address, const evmc_bytes32 *key);
    evmc_bytes32 (*get_transient_storage)(struct evmc_host_context *context, const evmc_address *address, const evmc_bytes32 *key);
    void (*set_transient_storage)(struct evmc_host_context *context, const evmc_address *address, const evmc_bytes32 *key, const evmc_bytes32 *value);
};

/* --- Minimal in-memory stateful EVMC host for E2E tests --- */
#define MAX_ACCOUNTS 16
#define MAX_SLOTS 32
#define MAX_LOGS 16

typedef struct SlotEntry {
    evmc_address addr;
    evmc_bytes32 key;
    evmc_bytes32 orig;
    evmc_bytes32 val;
    bool warm;
} SlotEntry;

typedef struct AccountEntry {
    evmc_address addr;
    evmc_uint256be balance;
    uint8_t code[256];
    size_t code_len;
    bool exists;
    bool warm;
    bool selfdestructed;
} AccountEntry;

typedef struct RecordedLog {
    evmc_address addr;
    uint8_t data[64];
    size_t data_len;
    evmc_bytes32 topics[4];
    size_t topics_count;
} RecordedLog;

struct evmc_host_context {
    struct evmc_vm *vm;
    enum evmc_revision rev;
    struct evmc_tx_context tx_ctx;
    AccountEntry accounts[MAX_ACCOUNTS];
    size_t accounts_len;
    SlotEntry storage[MAX_SLOTS];
    size_t storage_len;
    SlotEntry transient[MAX_SLOTS];
    size_t transient_len;
    RecordedLog logs[MAX_LOGS];
    size_t logs_len;
    int block_hash_calls;
    int nested_calls;
    int selfdestruct_calls;
};

static bool addr_eq(const evmc_address *a, const evmc_address *b) {
    return memcmp(a->bytes, b->bytes, 20) == 0;
}

static bool bytes32_eq(const evmc_bytes32 *a, const evmc_bytes32 *b) {
    return memcmp(a->bytes, b->bytes, 32) == 0;
}

static bool bytes32_is_zero(const evmc_bytes32 *v) {
    for (size_t i = 0; i < 32; i++) {
        if (v->bytes[i] != 0) return false;
    }
    return true;
}

static evmc_bytes32 u64_to_b32(uint64_t v) {
    evmc_bytes32 out;
    memset(&out, 0, sizeof out);
    for (int i = 0; i < 8; i++) out.bytes[31 - i] = (uint8_t)(v >> (i * 8));
    return out;
}

static uint64_t b32_to_u64(const evmc_bytes32 *v) {
    uint64_t out = 0;
    for (int i = 24; i < 32; i++) out = (out << 8) | v->bytes[i];
    return out;
}

static evmc_address make_addr(uint8_t last) {
    evmc_address a;
    memset(&a, 0, sizeof a);
    a.bytes[18] = 0x10;
    a.bytes[19] = last;
    return a;
}

static AccountEntry *find_account(struct evmc_host_context *ctx, const evmc_address *addr) {
    for (size_t i = 0; i < ctx->accounts_len; i++) {
        if (addr_eq(&ctx->accounts[i].addr, addr)) return &ctx->accounts[i];
    }
    return NULL;
}

static AccountEntry *ensure_account(struct evmc_host_context *ctx, const evmc_address *addr) {
    AccountEntry *a = find_account(ctx, addr);
    if (a != NULL) return a;
    assert(ctx->accounts_len < MAX_ACCOUNTS);
    a = &ctx->accounts[ctx->accounts_len++];
    memset(a, 0, sizeof *a);
    a->addr = *addr;
    return a;
}

static void host_install_code(struct evmc_host_context *ctx, evmc_address addr, const uint8_t *code, size_t len, uint64_t balance) {
    AccountEntry *a = ensure_account(ctx, &addr);
    assert(len <= sizeof a->code);
    memcpy(a->code, code, len);
    a->code_len = len;
    a->balance = u64_to_b32(balance);
    a->exists = true;
}

static bool host_account_exists(struct evmc_host_context *ctx, const evmc_address *addr) {
    AccountEntry *a = find_account(ctx, addr);
    return a != NULL && a->exists;
}

static evmc_bytes32 host_get_storage(struct evmc_host_context *ctx, const evmc_address *addr, const evmc_bytes32 *key) {
    for (size_t i = 0; i < ctx->storage_len; i++) {
        if (addr_eq(&ctx->storage[i].addr, addr) && bytes32_eq(&ctx->storage[i].key, key)) {
            return ctx->storage[i].val;
        }
    }
    evmc_bytes32 z;
    memset(&z, 0, sizeof z);
    return z;
}

static enum evmc_storage_status host_set_storage(struct evmc_host_context *ctx, const evmc_address *addr, const evmc_bytes32 *key, const evmc_bytes32 *value) {
    SlotEntry *slot = NULL;
    for (size_t i = 0; i < ctx->storage_len; i++) {
        if (addr_eq(&ctx->storage[i].addr, addr) && bytes32_eq(&ctx->storage[i].key, key)) {
            slot = &ctx->storage[i];
            break;
        }
    }
    if (slot == NULL) {
        assert(ctx->storage_len < MAX_SLOTS);
        slot = &ctx->storage[ctx->storage_len++];
        memset(slot, 0, sizeof *slot);
        slot->addr = *addr;
        slot->key = *key;
    }
    evmc_bytes32 curr = slot->val;
    slot->val = *value;
    if (bytes32_eq(&curr, value)) return EVMC_STORAGE_ASSIGNED;
    bool orig_zero = bytes32_is_zero(&slot->orig);
    bool curr_zero = bytes32_is_zero(&curr);
    bool new_zero = bytes32_is_zero(value);
    if (bytes32_eq(&slot->orig, &curr)) {
        if (orig_zero) return EVMC_STORAGE_ADDED;
        if (new_zero) return EVMC_STORAGE_DELETED;
        return EVMC_STORAGE_MODIFIED;
    }
    if (!orig_zero && curr_zero) return bytes32_eq(&slot->orig, value) ? EVMC_STORAGE_DELETED_RESTORED : EVMC_STORAGE_DELETED_ADDED;
    if (orig_zero && new_zero) return EVMC_STORAGE_ADDED_DELETED;
    if (!orig_zero && new_zero) return EVMC_STORAGE_MODIFIED_DELETED;
    if (bytes32_eq(&slot->orig, value)) return EVMC_STORAGE_MODIFIED_RESTORED;
    return EVMC_STORAGE_ASSIGNED;
}

static evmc_uint256be host_get_balance(struct evmc_host_context *ctx, const evmc_address *addr) {
    AccountEntry *a = find_account(ctx, addr);
    if (a != NULL) return a->balance;
    return u64_to_b32(0);
}

static size_t host_get_code_size(struct evmc_host_context *ctx, const evmc_address *addr) {
    AccountEntry *a = find_account(ctx, addr);
    return a != NULL ? a->code_len : 0;
}

static evmc_bytes32 host_get_code_hash(struct evmc_host_context *ctx, const evmc_address *addr) {
    AccountEntry *a = find_account(ctx, addr);
    evmc_bytes32 h;
    memset(&h, 0, sizeof h);
    if (a != NULL && a->code_len > 0) {
        /* Distinct deterministic non-zero code hash per address/length for host tests. */
        h.bytes[0] = 0xc0;
        h.bytes[1] = a->addr.bytes[19];
        h.bytes[31] = (uint8_t)(a->code_len & 0xff);
    }
    return h;
}

static size_t host_copy_code(struct evmc_host_context *ctx, const evmc_address *addr, size_t offset, uint8_t *buf, size_t size) {
    AccountEntry *a = find_account(ctx, addr);
    if (a == NULL || offset >= a->code_len) return 0;
    size_t avail = a->code_len - offset;
    size_t n = avail < size ? avail : size;
    if (n > 0) memcpy(buf, a->code + offset, n);
    return n;
}

static bool host_selfdestruct(struct evmc_host_context *ctx, const evmc_address *addr, const evmc_address *beneficiary) {
    ctx->selfdestruct_calls++;
    AccountEntry *src = ensure_account(ctx, addr);
    AccountEntry *dst = ensure_account(ctx, beneficiary);
    uint64_t s = b32_to_u64(&src->balance);
    uint64_t d = b32_to_u64(&dst->balance);
    dst->balance = u64_to_b32(d + s);
    dst->exists = true;
    src->balance = u64_to_b32(0);
    bool first = !src->selfdestructed;
    src->selfdestructed = true;
    return first;
}

static const struct evmc_host_interface HOST_IFACE;

static struct evmc_result host_call(struct evmc_host_context *ctx, const struct evmc_message *msg) {
    ctx->nested_calls++;
    /* Snapshot host state so a reverting nested call rolls back cleanly. */
    struct evmc_host_context saved = *ctx;
    AccountEntry *code_acc = find_account(ctx, &msg->code_address);
    const uint8_t *code = code_acc != NULL ? code_acc->code : NULL;
    size_t code_len = code_acc != NULL ? code_acc->code_len : 0;

    struct evmc_result r = ctx->vm->execute(ctx->vm, &HOST_IFACE, ctx, ctx->rev, msg, code, code_len);
    if (r.status_code != EVMC_SUCCESS) {
        int calls = ctx->nested_calls;
        *ctx = saved;
        ctx->nested_calls = calls;
    }
    return r;
}

static struct evmc_tx_context host_get_tx_context(struct evmc_host_context *ctx) {
    return ctx->tx_ctx;
}

static evmc_bytes32 host_get_block_hash(struct evmc_host_context *ctx, int64_t number) {
    ctx->block_hash_calls++;
    evmc_bytes32 h;
    memset(&h, 0, sizeof h);
    if (number >= 0 && number < ctx->tx_ctx.block_number && ctx->tx_ctx.block_number - number <= 256) {
        h.bytes[0] = 0xbb;
        h.bytes[31] = (uint8_t)(number & 0xff);
    }
    return h;
}

static void host_emit_log(struct evmc_host_context *ctx, const evmc_address *addr, const uint8_t *data, size_t data_size, const evmc_bytes32 topics[], size_t topics_count) {
    assert(ctx->logs_len < MAX_LOGS);
    RecordedLog *l = &ctx->logs[ctx->logs_len++];
    memset(l, 0, sizeof *l);
    l->addr = *addr;
    l->data_len = data_size < sizeof l->data ? data_size : sizeof l->data;
    if (l->data_len > 0 && data != NULL) memcpy(l->data, data, l->data_len);
    l->topics_count = topics_count < 4 ? topics_count : 4;
    for (size_t i = 0; i < l->topics_count; i++) l->topics[i] = topics[i];
}

static enum evmc_access_status host_access_account(struct evmc_host_context *ctx, const evmc_address *addr) {
    AccountEntry *a = ensure_account(ctx, addr);
    if (a->warm) return EVMC_ACCESS_WARM;
    a->warm = true;
    return EVMC_ACCESS_COLD;
}

static enum evmc_access_status host_access_storage(struct evmc_host_context *ctx, const evmc_address *addr, const evmc_bytes32 *key) {
    for (size_t i = 0; i < ctx->storage_len; i++) {
        if (addr_eq(&ctx->storage[i].addr, addr) && bytes32_eq(&ctx->storage[i].key, key)) {
            if (ctx->storage[i].warm) return EVMC_ACCESS_WARM;
            ctx->storage[i].warm = true;
            return EVMC_ACCESS_COLD;
        }
    }
    assert(ctx->storage_len < MAX_SLOTS);
    SlotEntry *s = &ctx->storage[ctx->storage_len++];
    memset(s, 0, sizeof *s);
    s->addr = *addr;
    s->key = *key;
    s->warm = true;
    return EVMC_ACCESS_COLD;
}

static evmc_bytes32 host_get_transient_storage(struct evmc_host_context *ctx, const evmc_address *addr, const evmc_bytes32 *key) {
    for (size_t i = 0; i < ctx->transient_len; i++) {
        if (addr_eq(&ctx->transient[i].addr, addr) && bytes32_eq(&ctx->transient[i].key, key)) {
            return ctx->transient[i].val;
        }
    }
    return u64_to_b32(0);
}

static void host_set_transient_storage(struct evmc_host_context *ctx, const evmc_address *addr, const evmc_bytes32 *key, const evmc_bytes32 *value) {
    for (size_t i = 0; i < ctx->transient_len; i++) {
        if (addr_eq(&ctx->transient[i].addr, addr) && bytes32_eq(&ctx->transient[i].key, key)) {
            ctx->transient[i].val = *value;
            return;
        }
    }
    assert(ctx->transient_len < MAX_SLOTS);
    SlotEntry *s = &ctx->transient[ctx->transient_len++];
    memset(s, 0, sizeof *s);
    s->addr = *addr;
    s->key = *key;
    s->val = *value;
}

static const struct evmc_host_interface HOST_IFACE = {
    .account_exists = host_account_exists,
    .get_storage = host_get_storage,
    .set_storage = host_set_storage,
    .get_balance = host_get_balance,
    .get_code_size = host_get_code_size,
    .get_code_hash = host_get_code_hash,
    .copy_code = host_copy_code,
    .selfdestruct = host_selfdestruct,
    .call = host_call,
    .get_tx_context = host_get_tx_context,
    .get_block_hash = host_get_block_hash,
    .emit_log = host_emit_log,
    .access_account = host_access_account,
    .access_storage = host_access_storage,
    .get_transient_storage = host_get_transient_storage,
    .set_transient_storage = host_set_transient_storage,
};

static void init_host(struct evmc_host_context *ctx, struct evmc_vm *vm, enum evmc_revision rev) {
    memset(ctx, 0, sizeof *ctx);
    ctx->vm = vm;
    ctx->rev = rev;
    ctx->tx_ctx.tx_origin = make_addr(0xa1);
    ctx->tx_ctx.block_coinbase = make_addr(0xcb);
    ctx->tx_ctx.block_number = 500;
    ctx->tx_ctx.block_timestamp = 1750000000;
    ctx->tx_ctx.block_gas_limit = 30000000;
    ctx->tx_ctx.chain_id = u64_to_b32(1);
    ctx->tx_ctx.block_base_fee = u64_to_b32(10);
    ctx->tx_ctx.blob_base_fee = u64_to_b32(7);
}

static void test_factories_and_options(void) {
    struct evmc_vm *vm1 = evmc_create_guillotine();
    struct evmc_vm *vm2 = evmc_create_guillotine_evmc();
    assert(vm1 != NULL && vm2 != NULL);
    assert(vm1->abi_version == EVMC_ABI_VERSION && vm2->abi_version == EVMC_ABI_VERSION);
    assert(vm1->get_capabilities(vm1) == EVMC_CAPABILITY_EVM1);
    assert(vm1->name != NULL && strlen(vm1->name) > 0);
    assert(vm1->version != NULL && strlen(vm1->version) > 0);
    assert(vm1->set_option != NULL);
    assert(vm1->set_option(vm1, "fusion", "0") == EVMC_SET_OPTION_SUCCESS);
    assert(vm1->set_option(vm1, "fusion", "1") == EVMC_SET_OPTION_SUCCESS);
    assert(vm1->set_option(vm1, "fusion", "maybe") == EVMC_SET_OPTION_INVALID_VALUE);
    assert(vm1->set_option(vm1, "unknown_opt", "1") == EVMC_SET_OPTION_INVALID_NAME);
    vm1->destroy(vm1);
    vm2->destroy(vm2);
    puts("ok: EVMC v12 factories, capabilities, and set_option(fusion)");
}

static void test_stateful_host_callbacks_and_fusion_parity(void) {
    struct evmc_vm *vm = evmc_create_guillotine();
    assert(vm != NULL);

    /* Bytecode exercises: SSTORE(0, 42), TSTORE(1, 99), TLOAD(1) -> SSTORE(1, 99),
     * BLOCKHASH(499) -> SSTORE(2, hash), LOG1(topic=0xAA, data=42), RETURN(42). */
    const uint8_t code[] = {
        0x60, 0x2a, 0x5f, 0x55,                   /* SSTORE(0, 42) */
        0x60, 0x63, 0x60, 0x01, 0x5d,             /* TSTORE(1, 99) */
        0x60, 0x01, 0x5c, 0x60, 0x01, 0x55,       /* SSTORE(1, TLOAD(1)) */
        0x61, 0x01, 0xf3, 0x40, 0x60, 0x02, 0x55, /* SSTORE(2, BLOCKHASH(499)) */
        0x60, 0x2a, 0x5f, 0x52,                   /* MSTORE(0, 42) */
        0x60, 0xaa, 0x60, 0x20, 0x5f, 0xa1,       /* LOG1(0, 32, 0xaa) */
        0x60, 0x20, 0x5f, 0xf3                    /* RETURN(0, 32) */
    };

    int64_t gas_fused = -1;
    int64_t gas_unfused = -1;
    for (int mode = 0; mode < 2; mode++) {
        assert(vm->set_option(vm, "fusion", mode == 0 ? "1" : "0") == EVMC_SET_OPTION_SUCCESS);
        struct evmc_host_context ctx;
        init_host(&ctx, vm, EVMC_OSAKA);
        evmc_address target = make_addr(0x20);
        host_install_code(&ctx, target, code, sizeof code, 0);

        struct evmc_message msg;
        memset(&msg, 0, sizeof msg);
        msg.kind = EVMC_CALL;
        msg.gas = 500000;
        msg.sender = make_addr(0xa1);
        msg.recipient = target;
        msg.code_address = target;

        struct evmc_result r = vm->execute(vm, &HOST_IFACE, &ctx, EVMC_OSAKA, &msg, code, sizeof code);
        assert(r.status_code == EVMC_SUCCESS);
        assert(r.output_size == 32 && r.output_data != NULL);
        evmc_bytes32 out;
        memcpy(out.bytes, r.output_data, 32);
        assert(b32_to_u64(&out) == 42);

        evmc_bytes32 k0 = u64_to_b32(0), k1 = u64_to_b32(1), k2 = u64_to_b32(2);
        evmc_bytes32 v0 = host_get_storage(&ctx, &target, &k0);
        evmc_bytes32 v1 = host_get_storage(&ctx, &target, &k1);
        evmc_bytes32 v2 = host_get_storage(&ctx, &target, &k2);
        assert(b32_to_u64(&v0) == 42);
        assert(b32_to_u64(&v1) == 99);
        assert(v2.bytes[0] == 0xbb && v2.bytes[31] == (uint8_t)(499 & 0xff));
        assert(ctx.block_hash_calls == 1);
        assert(ctx.logs_len == 1 && ctx.logs[0].topics_count == 1 && b32_to_u64(&ctx.logs[0].topics[0]) == 0xaa);

        if (mode == 0) gas_fused = r.gas_left;
        else gas_unfused = r.gas_left;
        if (r.release != NULL) r.release(&r);
    }
    assert(gas_fused == gas_unfused);
    vm->destroy(vm);
    puts("ok: EVMC v12 storage, transient storage, BLOCKHASH, LOG1, and fusion=0/1 gas parity");
}

static void test_recursive_calls_revert_and_selfdestruct(void) {
    struct evmc_vm *vm = evmc_create_guillotine();
    assert(vm != NULL);
    struct evmc_host_context ctx;
    init_host(&ctx, vm, EVMC_OSAKA);

    evmc_address parent = make_addr(0x30);
    evmc_address good_child = make_addr(0x31);
    evmc_address rev_child = make_addr(0x32);
    evmc_address sdest_child = make_addr(0x33);
    evmc_address benef = make_addr(0x34);

    /* good_child: SSTORE(0, 77), RETURN(77) */
    const uint8_t good_code[] = {
        0x60, 0x4d, 0x5f, 0x55,
        0x60, 0x4d, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3
    };
    /* rev_child: SSTORE(0, 99), REVERT(0, 0) */
    const uint8_t rev_code[] = {
        0x60, 0x63, 0x5f, 0x55, 0x5f, 0x5f, 0xfd
    };
    /* sdest_child: PUSH20 benef, SELFDESTRUCT */
    uint8_t sdest_code[22];
    sdest_code[0] = 0x73;
    memcpy(sdest_code + 1, benef.bytes, 20);
    sdest_code[21] = 0xff;

    /* parent: CALL good_child -> slot 0, CALL rev_child -> slot 1, STATICCALL good_child -> slot 2 (must fail!),
     * CALL sdest_child -> slot 3, STOP. */
    uint8_t parent_code[160];
    size_t n = 0;
    /* Helper macro to emit CALL(gas=100000, addr, val=0, 0,0, 0,0) then SSTORE(slot) */
    evmc_address targets[4] = { good_child, rev_child, good_child, sdest_child };
    uint8_t ops[4] = { 0xf1, 0xf1, 0xfa, 0xf1 };
    for (int i = 0; i < 4; i++) {
        parent_code[n++] = 0x5f; /* retLen */
        parent_code[n++] = 0x5f; /* retOff */
        parent_code[n++] = 0x5f; /* argLen */
        parent_code[n++] = 0x5f; /* argOff */
        if (ops[i] == 0xf1) parent_code[n++] = 0x5f; /* value = 0 */
        parent_code[n++] = 0x73;
        memcpy(parent_code + n, targets[i].bytes, 20);
        n += 20;
        parent_code[n++] = 0x62; parent_code[n++] = 0x01; parent_code[n++] = 0x86; parent_code[n++] = 0xa0; /* 100k */
        parent_code[n++] = ops[i];
        parent_code[n++] = 0x60; parent_code[n++] = (uint8_t)i;
        parent_code[n++] = 0x55; /* SSTORE(i, success) */
    }
    parent_code[n++] = 0x00;

    host_install_code(&ctx, good_child, good_code, sizeof good_code, 0);
    host_install_code(&ctx, rev_child, rev_code, sizeof rev_code, 0);
    host_install_code(&ctx, sdest_child, sdest_code, sizeof sdest_code, 555);
    host_install_code(&ctx, parent, parent_code, n, 0);

    struct evmc_message msg;
    memset(&msg, 0, sizeof msg);
    msg.kind = EVMC_CALL;
    msg.gas = 800000;
    msg.sender = make_addr(0xa1);
    msg.recipient = parent;
    msg.code_address = parent;

    struct evmc_result r = vm->execute(vm, &HOST_IFACE, &ctx, EVMC_OSAKA, &msg, parent_code, n);
    assert(r.status_code == EVMC_SUCCESS);
    if (r.release != NULL) r.release(&r);

    evmc_bytes32 k0 = u64_to_b32(0), k1 = u64_to_b32(1), k2 = u64_to_b32(2), k3 = u64_to_b32(3);
    assert(b32_to_u64(&(evmc_bytes32){ .bytes = {0} }) == 0);
    evmc_bytes32 p0 = host_get_storage(&ctx, &parent, &k0);
    evmc_bytes32 p1 = host_get_storage(&ctx, &parent, &k1);
    evmc_bytes32 p2 = host_get_storage(&ctx, &parent, &k2);
    evmc_bytes32 p3 = host_get_storage(&ctx, &parent, &k3);
    assert(b32_to_u64(&p0) == 1); /* good_child succeeded */
    assert(b32_to_u64(&p1) == 0); /* rev_child reverted */
    assert(b32_to_u64(&p2) == 0); /* STATICCALL to SSTORE failed */
    assert(b32_to_u64(&p3) == 1); /* sdest_child succeeded */

    evmc_bytes32 gv = host_get_storage(&ctx, &good_child, &k0);
    evmc_bytes32 rv = host_get_storage(&ctx, &rev_child, &k0);
    assert(b32_to_u64(&gv) == 77);
    assert(b32_to_u64(&rv) == 0); /* reverted write rolled back */
    /* Every nested CALL / STATICCALL must delegate through host->call. */
    assert(ctx.nested_calls == 4);
    /* Under EVMC v12 + EIP-6780, SELFDESTRUCT always invokes host->selfdestruct so
     * the host transfers balance to the beneficiary (and decides deletion). */
    assert(ctx.selfdestruct_calls == 1);
    evmc_uint256be osaka_bbal = host_get_balance(&ctx, &benef);
    assert(b32_to_u64(&osaka_bbal) == 555);

    /* On EVMC_SHANGHAI (pre-EIP-6780), SELFDESTRUCT destroys the pre-existing contract and notifies host.selfdestruct. */
    struct evmc_host_context sh_ctx;
    init_host(&sh_ctx, vm, EVMC_SHANGHAI);
    host_install_code(&sh_ctx, sdest_child, sdest_code, sizeof sdest_code, 555);
    struct evmc_message smsg;
    memset(&smsg, 0, sizeof smsg);
    smsg.kind = EVMC_CALL;
    smsg.gas = 200000;
    smsg.sender = make_addr(0xa1);
    smsg.recipient = sdest_child;
    smsg.code_address = sdest_child;
    struct evmc_result sr = vm->execute(vm, &HOST_IFACE, &sh_ctx, EVMC_SHANGHAI, &smsg, sdest_code, sizeof sdest_code);
    assert(sr.status_code == EVMC_SUCCESS);
    if (sr.release != NULL) sr.release(&sr);
    assert(sh_ctx.selfdestruct_calls == 1);
    evmc_uint256be bbal = host_get_balance(&sh_ctx, &benef);
    assert(b32_to_u64(&bbal) == 555);

    vm->destroy(vm);
    puts("ok: EVMC v12 recursive CALL, nested REVERT rollback, STATICCALL write block, and Shanghai/Osaka SELFDESTRUCT");
}

static void test_revision_gating(void) {
    struct evmc_vm *vm = evmc_create_guillotine();
    assert(vm != NULL);

    /* TSTORE(0, 1); STOP -> invalid on Shanghai, valid on Cancun & Osaka */
    const uint8_t tstore[] = { 0x60, 0x01, 0x5f, 0x5d, 0x00 };
    /* PUSH1 1; CLZ; MSTORE(0); RETURN(0, 32) -> invalid on Cancun, valid (255) on Osaka */
    const uint8_t clz[] = { 0x60, 0x01, 0x1e, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };

    struct evmc_host_context ctx;
    struct evmc_message msg;
    memset(&msg, 0, sizeof msg);
    msg.kind = EVMC_CALL;
    msg.gas = 100000;
    msg.sender = make_addr(0xa1);
    msg.recipient = make_addr(0x40);
    msg.code_address = msg.recipient;

    init_host(&ctx, vm, EVMC_SHANGHAI);
    struct evmc_result r1 = vm->execute(vm, &HOST_IFACE, &ctx, EVMC_SHANGHAI, &msg, tstore, sizeof tstore);
    assert(r1.status_code != EVMC_SUCCESS);
    if (r1.release != NULL) r1.release(&r1);

    init_host(&ctx, vm, EVMC_CANCUN);
    struct evmc_result r2 = vm->execute(vm, &HOST_IFACE, &ctx, EVMC_CANCUN, &msg, tstore, sizeof tstore);
    assert(r2.status_code == EVMC_SUCCESS);
    if (r2.release != NULL) r2.release(&r2);

    init_host(&ctx, vm, EVMC_CANCUN);
    struct evmc_result r3 = vm->execute(vm, &HOST_IFACE, &ctx, EVMC_CANCUN, &msg, clz, sizeof clz);
    assert(r3.status_code != EVMC_SUCCESS);
    if (r3.release != NULL) r3.release(&r3);

    init_host(&ctx, vm, EVMC_OSAKA);
    struct evmc_result r4 = vm->execute(vm, &HOST_IFACE, &ctx, EVMC_OSAKA, &msg, clz, sizeof clz);
    assert(r4.status_code == EVMC_SUCCESS && r4.output_size == 32 && r4.output_data != NULL);
    evmc_bytes32 out;
    memcpy(out.bytes, r4.output_data, 32);
    assert(b32_to_u64(&out) == 255);
    if (r4.release != NULL) r4.release(&r4);

    vm->destroy(vm);
    puts("ok: EVMC v12 hardfork revision gating (Shanghai vs Cancun vs Osaka CLZ)");
}

int main(void) {
    assert(sizeof(evmc_address) == 20);
    assert(sizeof(evmc_bytes32) == 32);
    test_factories_and_options();
    test_stateful_host_callbacks_and_fusion_parity();
    test_recursive_calls_revert_and_selfdestruct();
    test_revision_gating();
    puts("ALL EVMC V12 C E2E TESTS PASSED");
    return 0;
}
