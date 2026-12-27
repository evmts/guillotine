// Transaction envelope: validation, gas purchase, plain transfers, settlement and receipts.
//
// The order of the checks is the order of src/tx_runner.zig (validateTxEnvelope, then
// executeTxInternal), so the reported reason is the same when several apply:
//   type, access list of a legacy transaction, EIP-7825 cap, init code size, block gas limit,
//   priority fee above the maximum fee, maximum fee below the base fee, intrinsic gas and floor,
//   sender code, nonce, nonce overflow, balance.
// The caller runs what tx_begin prepares; it opens the first frame with state_mark, moves the
// value, and undoes the frame with state_revert when it does not succeed.
#ifndef GE_TX_H
#define GE_TX_H
#include "state_records.h"

#define GE_GAS_CAP 16777216u          // EIP-7825, Osaka
#define GE_INITCODE_MAX 49152u        // EIP-3860
// Details of GE_ST_UNSUPPORTED_TX above the transaction type.
#define GE_TX_OVERFLOW 0x100u         // a gas refund or fee credit exceeds 256 bits
#define GE_TX_TOO_MANY 0x101u         // more than 2^19 - 1 transactions in one group

struct TxRun {
    uint tx;         // transaction index
    uint sender;     // overlay account of the sender
    uint target;     // overlay account of the recipient, or of the address to create
    uint code;       // code to run; for a creation the init code as lane code
    uint gas;        // gas limit minus intrinsic gas
    uint flags;      // Tx.flags
    uint data_off;   // calldata in g->data, bytes
    uint data_len;   // 0 for a creation
    uint floor;      // least gas the transaction pays (EIP-7623), 0 before Prague
    U256 value;
    U256 price;      // effective gas price
};
struct RunResult {
    uint status;     // GE_ST_SUCCESS, GE_ST_REVERT or a halt
    uint gas_left;   // 0 after a halt
    uint out_off;    // from out_begin
    uint out_len;    // bytes
    uint detail;
    Addr created;    // creation that succeeded: the new address
};

// A suspended transaction as plain words.
#define GE_TXRUN_WORDS 25u
GE_FN void txrun_pack(thread const TxRun& t, thread uint* w) {
    w[0] = t.tx;
    w[1] = t.sender;
    w[2] = t.target;
    w[3] = t.code;
    w[4] = t.gas;
    w[5] = t.flags;
    w[6] = t.data_off;
    w[7] = t.data_len;
    w[8] = t.floor;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        w[9u + i] = t.value.l[i];
        w[17u + i] = t.price.l[i];
    }
}
GE_FN void txrun_unpack(thread TxRun& t, thread const uint* w) {
    t.tx = w[0];
    t.sender = w[1];
    t.target = w[2];
    t.code = w[3];
    t.gas = w[4];
    t.flags = w[5];
    t.data_off = w[6];
    t.data_len = w[7];
    t.floor = w[8];
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        t.value.l[i] = w[9u + i];
        t.price.l[i] = w[17u + i];
    }
}

// ------------------------------------------------------------ fees
GE_FN U256 fee_wide(uint a, uint b, uint c, uint d) { return {{a, b, c, d, 0, 0, 0, 0}}; }
GE_FN U256 fee_base(constant Params* p) {
    return fee_wide(p->base_fee[0], p->base_fee[1], p->base_fee[2], p->base_fee[3]);
}
// gas * price for a price below 2^128, at most 160 bits.
GE_FN U256 fee_mul(uint gas, U256 price) {
    U256 r = u256_zero();
    ulong c = 0;
    GE_UNROLL for (uint i = 0; i < 4u; ++i) {
        c = ulong(gas) * price.l[i] + (c >> 32);
        r.l[i] = uint(c);
    }
    r.l[4] = uint(c >> 32);
    return r;
}
// min(max fee, base fee + priority fee). Legacy transactions carry the gas price in both fields.
GE_FN U256 fee_price(constant Params* p, device const Tx& x) {
    U256 cap = fee_wide(x.max_fee[0], x.max_fee[1], x.max_fee[2], x.max_fee[3]);
    U256 tip = fee_wide(x.tip[0], x.tip[1], x.tip[2], x.tip[3]);
    U256 want = u256_add(fee_base(p), tip);
    return u256_select(want, cap, u256_lt(cap, want));
}
// Effective gas price of the running transaction, for GASPRICE.
GE_FN U256 tx_price(thread const Lane& L) { return fee_price(L.p, L.g->txs[L.tx]); }

// ------------------------------------------------------------ created addresses
// keccak256(rlp([sender, nonce])) without the upper 96 bits.
GE_FN Addr addr_create(Addr sender, ulong nonce) {
    uint bytes = 0;
    if (nonce >= 0x80ul) bytes = (71u - uint(clz(nonce))) >> 3;
    uint tail = bytes + 1u;                           // bytes of the encoded nonce
    ulong low = nonce == 0 ? 0x80ul : nonce;          // 0x80 is the empty string
    U256 m = u256_addr(sender);
    m.l[5] = 0x94u | ((0xc0u + 21u + tail) << 8);     // list header, string header
    m = u256_shl_bits(m, 8u * tail);
    if (bytes != 0) m = u256_or(m, u256_shl_bits(u256_u32(0x80u + bytes), 8u * bytes));
    m = u256_or(m, u256_u64(low));
    U256 wire = u256_bswap(u256_shl_bits(m, 8u * (10u - tail)));
    Keccak k;
    keccak_init(k);
    uint len = 22u + tail;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint at = 4u * i;
        if (at + 4u <= len) keccak_word(k, wire.l[i]);
        else if (at <= len) keccak_tail(k, wire.l[i], len - at);
    }
    return addr_u256(keccak_final(k));
}
// keccak256(0xff ++ sender ++ salt ++ init code hash) without the upper 96 bits (EIP-1014).
GE_FN Addr addr_create2(Addr sender, U256 salt, U256 init_hash) {
    U256 a = u256_bswap(u256_shl_bits(u256_addr(sender), 96u));
    U256 b = u256_bswap(salt);
    U256 c = u256_bswap(init_hash);
    uint m[22];
    GE_UNROLL for (uint i = 0; i < 5u; ++i) m[i] = a.l[i];
    GE_UNROLL for (uint i = 0; i < 8u; ++i) m[5u + i] = b.l[i];
    GE_UNROLL for (uint i = 0; i < 8u; ++i) m[13u + i] = c.l[i];
    m[21] = 0;
    Keccak k;
    keccak_init(k);
    uint before = 0xffu;                              // the message is shifted by one byte
    GE_UNROLL for (uint i = 0; i < 21u; ++i) {
        keccak_word(k, before | (m[i] << 8));
        before = m[i] >> 24;
    }
    keccak_tail(k, before, 1u);
    return addr_u256(keccak_final(k));
}

// ------------------------------------------------------------ validation
// Everything that does not need the state. 0 when the transaction passes.
GE_FN uint tx_check(constant Params* p, device const Tx& x) {
    uint type = x.flags & GE_TX_TYPE_MASK;
    uint limit = x.gas_limit;
    if (type > 4u) return GE_ST_BAD_TYPE;
    if (type > 2u) return GE_ST_UNSUPPORTED_TX;
    if (type == 0 && x.acl_words != 0) return GE_ST_BAD_TYPE;
    if (GE_FORK >= GE_FORK_OSAKA && limit > GE_GAS_CAP) return GE_ST_BAD_GAS_CAP;
    if ((x.flags & GE_TX_CREATE) != 0 && x.data_len > GE_INITCODE_MAX) return GE_ST_BAD_INITCODE;
    if (p->block_gas[1] == 0 && limit > p->block_gas[0]) return GE_ST_BAD_BLOCK_GAS;
    U256 cap = fee_wide(x.max_fee[0], x.max_fee[1], x.max_fee[2], x.max_fee[3]);
    U256 tip = fee_wide(x.tip[0], x.tip[1], x.tip[2], x.tip[3]);
    if (u256_lt(cap, tip)) return GE_ST_BAD_TIP;
    if (u256_lt(cap, fee_base(p))) return GE_ST_BAD_FEE;
    return 0;
}

// Zero bytes among the first `len` bytes. At least 36 zero bytes follow the calldata.
GE_FN uint data_zeros(device const uint* words, uint len) {
    uint count = 0;
    uint rounds = (len >> 4) + ((len & 15u) != 0 ? 1u : 0u);
    for (uint i = 0; i < rounds; ++i) {
        uint4 w = uint4(((device const packed_uint4*)words)[i]);
        uint4 high = ((w & 0x7f7f7f7fu) + 0x7f7f7f7fu) | w | 0x7f7f7f7fu;  // 0xff per non-zero byte
        uint4 n = popcount(~high);
        count += n.x + n.y + n.z + n.w;
    }
    return count - (rounds * 16u - len);
}
// EIP-2930 cost of the access list: 2400 per address and 1900 per key.
GE_FN ulong acl_gas(thread const Lane& L, device const Tx& x) {
    ulong gas = 0;
    uint words = x.acl_words;
    device const uint* list = L.g->aux + x.acl_off;
    for (uint at = 0; at < words && words - at >= 6u;) {
        uint keys = min(list[at + 5u], (words - at - 6u) >> 3);
        gas += 2400u + 1900ul * keys;
        at += 6u + 8u * keys;
    }
    return gas;
}
// Intrinsic gas and EIP-7623 floor. False when the gas limit does not cover them.
GE_FN bool tx_gas(thread const Lane& L, device const Tx& x, thread uint& intrinsic, thread uint& floor) {
    uint len = x.data_len;
    // Every byte costs at least 4 gas. This bounds the scan by the gas limit.
    if (len > (x.gas_limit >> 2)) return false;
    ulong tokens = 0;
    if (len != 0) tokens = 4ul * len - 3ul * data_zeros(L.g->data + (x.data_off >> 2), len);
    ulong gas = 21000ul + 4ul * tokens;
    if ((x.flags & GE_TX_CREATE) != 0) gas += 32000ul + 2ul * ((ulong(len) + 31ul) >> 5);
    if (x.acl_words != 0) gas += acl_gas(L, x);
    ulong least = GE_FORK >= GE_FORK_PRAGUE ? 21000ul + 10ul * tokens : 0ul;
    intrinsic = uint(gas);
    floor = uint(least);
    return max(gas, least) <= ulong(x.gas_limit);
}
// Sender code (EIP-3607), nonce and balance. Marks what the answer depends on: the nonce and a
// sufficient balance are GE_ACC_SPEND, a balance that is too small is exact.
GE_FN uint tx_check_sender(thread Lane& L, device const Tx& x, uint sender) {
    uint at = ov_acct(sender);
    uint code = ov_get(L, at + GE_OA_CODE) & ~GE_ACCT_STORAGE;
    if (code != 0 && !code_delegates(L, code)) {
        acct_see(L, sender, GE_ACC_CODE);
        return GE_ST_BAD_SENDER;
    }
    ulong nonce = ov_get64(L, at + GE_OA_NONCE);
    U256 have = ov_load(L, at + GE_OA_BAL);
    U256 cap = fee_wide(x.max_fee[0], x.max_fee[1], x.max_fee[2], x.max_fee[3]);
    U256 need;
    bool over = u256_add_carry(fee_mul(x.gas_limit, cap), x.value, need);
    bool poor = u256_lt(have, need);
    uint status = over || poor ? GE_ST_BAD_BALANCE : 0u;
    if (nonce == ~0ul) status = GE_ST_BAD_NONCE_MAX;
    if (nonce != ge_join(x.nonce[1], x.nonce[0])) status = GE_ST_BAD_NONCE;
    // A cost above 2^256 is refused whatever the balance is.
    bool exact = status == GE_ST_BAD_BALANCE && !over;
    acct_see(L, sender, GE_ACC_CODE | (exact ? GE_ACC_BAL : acct_spends(have)));
    return status;
}

// ------------------------------------------------------------ settlement
// Adds to a balance outside of any call frame, so without a journal entry.
GE_FN void acct_fund(thread Lane& L, uint ai, U256 amount) {
    if (u256_is_zero(amount)) return;
    U256 old;
    U256 value;
    if (!acct_raise(L, ai, amount, old, value)) {
        lane_fault(L, GE_ST_UNSUPPORTED_TX, GE_TX_OVERFLOW);
        return;
    }
    acct_start(L, ai, false);
    ov_store(L, ov_acct(ai) + GE_OA_BAL, value);
}
// With GE_PF_SERIAL the coinbase is an ordinary account that earns the fee after every transaction.
// Otherwise the host adds the sum of the fees after the commit. A high base balance cannot defer a
// nonzero fee: even a transaction that never loads the coinbase must be replayed in serial order,
// where acct_fund checks overflow before commit. Mark the receipt, without warming/loading an overlay
// account or paying the fee here. Explicit credits that reach 2^255 already mark in acct_raise.
GE_FN void tx_pay_coinbase(thread Lane& L, uint used, U256 price) {
    if (L.fault != 0 || used == 0u) return;
    U256 tip = u256_sub(price, fee_base(L.p));
    if (u256_is_zero(tip)) return;
    if ((L.p->flags & GE_PF_SERIAL) == 0) {
        Addr addr = L.p->coinbase;
        uint id = table_acct(L.g, L.p, ge_hash_addr(L.p->hash_seed, addr), addr);
        if (id != GE_NONE && (L.g->accts[id].balance.l[7] >> 31) != 0u) L.coinbase |= 1u;
        return;
    }
    acct_fund(L, acct_get(L, L.p->coinbase), fee_mul(used, tip));
}

// A call without code and without a precompile. It cannot fail except by overflow of the
// recipient's balance, which consumes all gas. Sender and recipient are written once. The sender
// has the mark of tx_check_sender, the recipient a blind credit.
GE_FN void tx_plain(thread Lane& L, device const Tx& x, uint sender, uint target, uint used, U256 price) {
    uint from = ov_acct(sender);
    U256 balance = ov_load(L, from + GE_OA_BAL);
    U256 value = x.value;
    uint status = GE_ST_SUCCESS;
    if (sender != target && !u256_is_zero(value)) {
        U256 old;
        U256 sum;
        if (!acct_raise(L, target, value, old, sum)) {
            status = GE_ST_CALL_BALANCE;
            used = x.gas_limit;
        } else {
            uint to = ov_acct(target);
            ov_store(L, to + GE_OA_BAL, sum);
            ov_put(L, to + GE_OA_STATE, ov_get(L, to + GE_OA_STATE) | GE_ACC_WRITE);
            balance = u256_sub(balance, value);
        }
    }
    ov_store(L, from + GE_OA_BAL, u256_sub(balance, fee_mul(used, price)));
    ov_put64(L, from + GE_OA_NONCE, ov_get64(L, from + GE_OA_NONCE) + 1ul);
    ov_put(L, from + GE_OA_STATE, ov_get(L, from + GE_OA_STATE) | GE_ACC_WRITE);
    tx_pay_coinbase(L, used, price);
    Receipt r = receipt_new(status);
    r.gas_used = used;
    receipt_put(L, r);
}

// ------------------------------------------------------------ begin
// Warms an account before the first call frame opens.
GE_FN void acct_preheat(thread Lane& L, uint ai) {
    uint at = ov_acct(ai) + GE_OA_STATE;
    ov_put(L, at, ov_state(L, at) | GE_OV_WARM);
}
GE_FN void acl_warm(thread Lane& L, device const Tx& x) {
    uint words = x.acl_words;
    device const uint* list = L.g->aux + x.acl_off;
    for (uint at = 0; at < words && words - at >= 6u && L.fault == 0;) {
        Addr addr;
        GE_UNROLL for (uint i = 0; i < 5u; ++i) addr.w[i] = list[at + i];
        uint keys = min(list[at + 5u], (words - at - 6u) >> 3);
        at += 6u;
        uint ai = acct_get(L, addr);
        acct_preheat(L, ai);
        for (uint k = 0; k < keys && L.fault == 0; ++k) {
            U256 key;
            GE_UNROLL for (uint i = 0; i < 8u; ++i) key.l[i] = list[at + 8u * k + i];
            uint si = slot_get(L, ai << 1, key, true);
            uint state = ov_slot(L, si) + GE_OS_STATE;
            ov_put(L, state, ov_state(L, state) | GE_OV_WARM);
        }
        at += 8u * keys;
    }
}
// The address of the new contract and its init code. Collision, nonce and value belong to the
// caller, as for a nested creation.
GE_FN void tx_creation(thread Lane& L, device const Tx& x, thread TxRun& t) {
    t.target = acct_get(L, addr_create(x.from, ge_join(x.nonce[1], x.nonce[0])));
    uint len = x.data_len;
    t.code = code_begin(L, len);
    device const uint* data = L.g->data + (x.data_off >> 2);
    uint words = code_words(len);
    for (uint i = 0; i < words && L.fault == 0; ++i) code_word(L, t.code, i, data[i]);
    code_finish(L, t.code, false);
    t.data_len = 0;
}

GE_FN bool tx_reject(thread const Lane& L, uint status) {
    receipt_put(L, receipt_new(status));
    return false;
}

// Starts a transaction. Returns true when code has to run. After false the receipt is final:
// the transaction was invalid, was a plain transfer, or raised a fault.
GE_FN bool tx_begin(thread Lane& L, uint tx_index, thread TxRun& t) {
    L.tx = tx_index;
    L.seq += 1u;
    L.journal = 0;
    L.logs = 0;
    L.log_count = 0;
    L.destroyed = 0;
    L.coinbase = L.coinbase != 0 ? 2u : 0u;
    L.refund = 0;
    L.steps = 0;
    device const Tx& x = L.g->txs[tx_index];
    uint status = tx_check(L.p, x);
    if (L.seq >> (32u - GE_OV_SEQ) != 0) lane_fault(L, GE_ST_UNSUPPORTED_TX, GE_TX_TOO_MANY);
    if (status == GE_ST_UNSUPPORTED_TX) lane_fault(L, status, x.flags & GE_TX_TYPE_MASK);
    if (L.fault != 0) return false;
    if (status != 0) return tx_reject(L, status);
    uint intrinsic;
    uint floor;
    if (!tx_gas(L, x, intrinsic, floor)) return tx_reject(L, GE_ST_BAD_INTRINSIC);
    uint sender = acct_get(L, x.from);
    status = tx_check_sender(L, x, sender);
    if (L.fault != 0) return false;
    if (status != 0) return tx_reject(L, status);

    U256 price = fee_price(L.p, x);
    bool create = (x.flags & GE_TX_CREATE) != 0;
    if (!create) {
        t.target = acct_get(L, x.to);
        t.code = acct_code(L, t.target);
        if (code_delegates(L, t.code)) lane_fault(L, GE_ST_UNSUPPORTED_DELEGATION, 0);
        if (L.fault != 0) return false;
        if (t.code == 0 && !addr_precompile(x.to)) {
            tx_plain(L, x, sender, t.target, max(intrinsic, floor), price);
            return false;
        }
    }
    uint from = ov_acct(sender);
    ov_store(L, from + GE_OA_BAL, u256_sub(ov_load(L, from + GE_OA_BAL), fee_mul(x.gas_limit, price)));
    ov_put64(L, from + GE_OA_NONCE, ov_get64(L, from + GE_OA_NONCE) + 1ul);
    ov_put(L, from + GE_OA_STATE, ov_state(L, from + GE_OA_STATE) | GE_ACC_WRITE | GE_OV_WARM);
    t.tx = tx_index;
    t.sender = sender;
    t.gas = x.gas_limit - intrinsic;
    t.flags = x.flags;
    t.data_off = x.data_off;
    t.data_len = x.data_len;
    t.floor = floor;
    t.value = x.value;
    t.price = price;
    if (create) tx_creation(L, x, t);
    acct_preheat(L, t.target);
    if (x.acl_words != 0) acl_warm(L, x);
    return L.fault == 0;
}

// ------------------------------------------------------------ output
// Reserves `bytes` in the output arena. One atomic operation per SIMD group.
GE_FN uint out_begin(thread Lane& L, uint bytes) {
    uint words = code_words(bytes);
    uint at = lane_reserve(&L.g->counters[GE_CT_OUT], words);
    if (words == 0) return 0;
    if (lane_fits(at, words, L.p->out_cap)) return at;
    lane_fault(L, GE_ST_RETRY_OUT, words);
    return 0;
}
// Stores output bytes 4 * i .. 4 * i + 3 in wire order.
GE_FN void out_word(thread Lane& L, uint out, uint i, uint w) {
    if (L.fault == 0 && out < L.p->out_cap && i < L.p->out_cap - out) L.g->out[out + i] = w;
}

// ------------------------------------------------------------ end
// Deletes an account. When it was not empty before the transaction, groups that saw it "not empty"
// depend on that. They have marked its code, so the deletion counts as a code write (acct_empty).
// A creation needs an account without nonce and code, so only the balance has to be looked at. Its
// start value is not known when an earlier transaction of the group has changed it.
GE_FN void delete_acct(thread Lane& L, uint ai) {
    uint at = ov_acct(ai);
    acct_see(L, ai, GE_ACC_BAL | GE_ACC_CODE);
    acct_start(L, ai, true);
    uint w = ov_get(L, at + GE_OA_STATE);
    if ((w & GE_ACC_WRITE) != 0 || !u256_is_zero(ov_load(L, at + GE_OA_BAL0))) {
        ov_put(L, at + GE_OA_STATE, w | GE_ACC_CODE_WRITE);
    }
    ov_store(L, at + GE_OA_BAL, u256_zero());
    ov_put64(L, at + GE_OA_NONCE, 0);
    ov_put(L, at + GE_OA_CODE, 0);
}
// EIP-6780: deletes the accounts that were created and destroyed by this transaction. All storage
// they have was written by this transaction, so the journal names every slot.
GE_FN void tx_delete(thread Lane& L) {
    uint slots = ov_slot(L, 0);
    for (uint i = 0; i < L.journal; ++i) {
        uint meta = journal_meta(L, i);
        uint at = meta & GE_J_AT;
        if (meta >> 28 == GE_J_DESTROYED) {
            delete_acct(L, (at - GE_OV_HEAD) / GE_OV_ENTRY);
        } else if (meta >> 28 == GE_J_VALUE && at >= slots) {
            uint owner = ov_get(L, at - GE_OS_VALUE + GE_OS_OWNER);
            if ((owner & 1u) == 0 && acct_bit(L, owner >> 1, GE_OV_DESTROYED)) ov_store(L, at, u256_zero());
        }
    }
}
// Copies the logs of a successful transaction to the arena, one reservation per SIMD group.
GE_FN void tx_logs(thread Lane& L, thread Receipt& r) {
    uint n = r.status == GE_ST_SUCCESS ? L.logs : 0u;
    uint at = lane_reserve(&L.g->counters[GE_CT_LOG], n);
    if (n == 0) return;
    if (!lane_fits(at, n, L.p->log_cap)) {
        lane_fault(L, GE_ST_RETRY_LOG, n);
        return;
    }
    uint cap = lane_log_words(*L.p);
    device uint* dst = L.g->logs + at;
    uint i = 0u;
    if (GE_LANE_CHUNK == 8u) {
        device const uint* src_base = L.g->lane_logs + (L.lane & ~31u) * lane_cap(cap) + (L.lane & 31u) * GE_LANE_CHUNK;
        for (; i + 8u <= n; i += 8u) {
            device const packed_uint4* sp = (device const packed_uint4*)(src_base + i * 32u);
            device packed_uint4* dp = (device packed_uint4*)(dst + i);
            dp[0] = uint4(sp[0]);
            dp[1] = uint4(sp[1]);
        }
    }
    for (; i < n; ++i) dst[i] = L.g->lane_logs[lane_ix(L.lane, cap, i)];
    r.log_off = at;
    r.log_count = L.log_count;
    r.log_words = n;
}

// Settles a transaction whose code ran: refund cap (EIP-3529), calldata floor (EIP-7623), unused
// gas, coinbase, deletions, logs, receipt. The caller has undone the frame if it did not succeed.
GE_FN void tx_end(thread Lane& L, thread const TxRun& t, thread const RunResult& run) {
    uint limit = L.g->txs[t.tx].gas_limit;
    uint used = limit - min(run.gas_left, limit);
    Receipt r = receipt_new(run.status);
    if (run.status == GE_ST_SUCCESS) {
        r.gas_refund = min(used / 5u, uint(max(L.refund, 0)));
        r.created = run.created;
    }
    used = min(max(used - r.gas_refund, t.floor), limit);
    if (limit > used) acct_fund(L, t.sender, fee_mul(limit - used, t.price));
    tx_pay_coinbase(L, used, t.price);
    if (L.destroyed != 0 && L.fault == 0 && run.status == GE_ST_SUCCESS) tx_delete(L);
    if ((t.flags & GE_TX_CREATE) != 0) code_release(L, t.code & GE_CODE_MASK);
    else GE_UNROLL for (uint i = 0; i < 5u; ++i) r.created.w[i] = 0;
    tx_logs(L, r);
    r.gas_used = used;
    r.out_off = run.out_off;
    r.out_len = run.out_len;
    r.steps = L.steps;
    r.detail = run.detail;
    if (L.fault == 0) receipt_put(L, r);
}
#endif
