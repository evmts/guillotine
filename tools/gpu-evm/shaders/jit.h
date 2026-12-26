// Runtime of compiled contracts: the frame, narrow arithmetic, gas, storage, memory, logs, exits.
//
// A compiled contract is a function void(Lane&, JFrame&). Gas is a local int of that function. It may
// become negative; the check happens at exits, loops, memory growth and calls, because everything
// that happened before is rolled back anyway.
#ifndef GE_JIT_H
#define GE_JIT_H
#include "interp_frame.h"
#include "precompile_gas.h"

// Id of the unit, see CodeRec.jit.
constant uint GE_UNIT [[function_constant(2)]];

#define J_GAS_MAX 0x3fffffffu  // gas fits in an int with room to go below zero
#define J_MEM_MAX 0x3ffffffu   // nobody can pay for memory that ends above
#define J_COLD 0x80000000u     // the access was cold, added to an index
#define J_LONG 4000000         // gas that one transaction can use here, so that a dispatch stays short
// Details of GE_ST_RETRY_JIT besides opcodes.
#define J_OTHER_CODE 0x100u    // the code is not in this unit
#define J_NO_CONTRACT 0x101u
#define J_DELEGATED 0x102u
#define J_TOO_LONG 0x103u
#define J_PRECOMPILE 0x200u    // added to the number of the precompile

// The call that a frame has asked for.
struct JCall {
    uint op;
    uint want;      // gas operand
    Addr to;
    U256 value;
    uint in_at;     // lane address of the input
    uint in_len;
    uint out_at;    // place of the output in the memory of the caller
    uint out_len;   // 0 when the caller takes the output as values
    uint mem;       // lane address where the memory of the callee can start
    uint save;      // where the callee can save values
};

struct JFrame {
    uint fn;        // contract of this unit
    uint entry;     // block to run
    int gas;
    uint status;    // GE_ST_* when the frame has ended, 0 when it waits for a call
    uint self;      // overlay account of ADDRESS
    uint code;      // code id
    uint depth;
    uint fixed;     // 1 in a static frame
    uint data_at;   // calldata: byte offset in Gpu.data at depth 0, lane address in deeper frames
    uint data_len;
    uint mem;       // lane address of memory byte 0, a multiple of 32
    uint mark;      // state mark to revert to
    uint save;      // entry of the lane stack where this frame saves values over a call
    int floor;      // the transaction moves to the interpreter when gas falls below
    uint out_at;    // of the call in progress: place of the output in lane memory
    uint out_len;
    Addr address;
    Addr caller;
    U256 value;
    uint ok;        // 1 when the last call succeeded
    uint top;       // end of the lane memory that frames can use
    uint ret_len;   // return data of the last call, or the output of the ended frame
    uint ret_at;    // lane address of it, GE_NONE when it is in ret
    U256 ret[4];
    JCall call;
};

// ------------------------------------------------------------ narrow values
GE_FN ulong j_long(U256 x) { return ge_join(x.l[1], x.l[0]); }
GE_FN ulong j_pair(constant uint* w) { return ge_join(w[1], w[0]); }
GE_FN U256 j_quad(constant uint* w) {
    U256 r = u256_zero();
    GE_UNROLL for (uint i = 0; i < 4u; ++i) r.l[i] = w[i];
    return r;
}
GE_FN uint j_limb(U256 x, uint i) { return i < 8u ? x.l[i & 7u] : 0u; }
template <uint S>
GE_FN uint j_bits32(U256 x) {
    return (j_limb(x, S / 32u) >> (S % 32u)) | ((j_limb(x, S / 32u + 1u) << 1) << (31u - S % 32u));
}
template <uint S>
GE_FN ulong j_bits64(U256 x) { return ge_join(j_bits32<S + 32u>(x), j_bits32<S>(x)); }
template <uint S>
GE_FN U256 j_shr(U256 x) {
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint at = i + S / 32u;
        r.l[i] = (j_limb(x, at) >> (S % 32u)) | ((j_limb(x, at + 1u) << 1) << (31u - S % 32u));
    }
    return r;
}
template <uint S>
GE_FN U256 j_shl(U256 x) {
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint at = i - S / 32u;  // wraps to a large number below limb 0
        r.l[i] = (j_limb(x, at) << (S % 32u)) | ((j_limb(x, at - 1u) >> 1) >> (31u - S % 32u));
    }
    return r;
}
GE_FN U256 j_shl_by(uint n, U256 x) { return u256_select(u256_zero(), u256_shl_bits(x, n & 255u), n < 256u); }
GE_FN U256 j_shr_by(uint n, U256 x) { return u256_select(u256_zero(), u256_shr_bits(x, n & 255u), n < 256u); }
GE_FN uint j_byte(uint k, U256 x) { return u256_byte(u256_u32(k), x).l[0]; }

// ------------------------------------------------------------ arithmetic
// a * b for operands with A and B significant limbs.
template <uint A, uint B>
GE_FN U256 j_mul(U256 a, U256 b) {
    U256 r = u256_zero();
    GE_UNROLL for (uint i = 0; i < A; ++i) {
        ulong c = 0;
        GE_UNROLL for (uint j = 0; j < B; ++j) {
            if (i + j < 8u) {
                c = ulong(a.l[i]) * b.l[j] + r.l[(i + j) & 7u] + (c >> 32);
                r.l[(i + j) & 7u] = uint(c);
            }
        }
        if (i + B < 8u) r.l[(i + B) & 7u] = uint(c >> 32);
    }
    return r;
}
GE_SLOW U256 j_div(U256 a, U256 b) { return u256_div(a, b); }
GE_SLOW U256 j_mod(U256 a, U256 b) { return u256_mod(a, b); }
GE_SLOW U256 j_sdiv(U256 a, U256 b) { return u256_sdiv(a, b); }
GE_SLOW U256 j_smod(U256 a, U256 b) { return u256_smod(a, b); }
GE_SLOW U256 j_addmod(U256 a, U256 b, U256 n) { return u256_addmod(a, b, n); }
GE_SLOW U256 j_mulmod(U256 a, U256 b, U256 n) { return u256_mulmod(a, b, n); }
GE_SLOW U256 j_exp(U256 a, U256 b) { return u256_exp(a, b); }
GE_FN uint j_div_uint(uint a, uint b) { return b == 0u ? 0u : a / b; }
GE_FN uint j_mod_uint(uint a, uint b) { return b == 0u ? 0u : a % b; }
GE_FN ulong j_div_ulong(ulong a, ulong b) { return b == 0ul ? 0ul : a / b; }
GE_FN ulong j_mod_ulong(ulong a, ulong b) { return b == 0ul ? 0ul : a % b; }
// True when a + b exceeds 256 bits.
GE_FN bool j_carry(U256 a, U256 b) {
    U256 r;
    return u256_add_carry(a, b, r);
}
GE_SLOW bool j_fits_wide(U256 a, U256 b) { return u256_is_zero(u256_mul_wide(a, b).hi); }
// True when a * b has at most 256 bits. The bit lengths decide unless they add up to 257.
GE_FN bool j_fits(U256 a, U256 b) {
    uint n = u256_bits(a) + u256_bits(b);
    return n <= 256u || (n == 257u && j_fits_wide(a, b));
}
// a * b / a == b with 256-bit wrapping and x / 0 = 0.
GE_FN bool j_back(U256 a, U256 b) { return u256_is_zero(a) ? u256_is_zero(b) : j_fits(a, b); }

// ------------------------------------------------------------ keccak
struct JWords {
    thread const U256* w;
    uint operator()(uint i) const { return bswap32(w[i >> 3].l[7u - (i & 7u)]); }
};
GE_SLOW U256 j_hash1(U256 a) { return keccak_word32(a); }
GE_SLOW U256 j_hash2(U256 a, U256 b) { return keccak_words64(a, b); }
GE_SLOW U256 j_hash(thread const U256* w, uint len) {
    JWords in = {w};
    return keccak_read(in, len);
}

// ------------------------------------------------------------ gas
GE_FN void j_charge(thread int& gas, ulong cost) {
    gas = gas < 0 || cost > ulong(J_GAS_MAX) ? -1 : gas - int(cost);
}
GE_FN void j_charge_words(thread int& gas, uint rate, uint len) {
    j_charge(gas, ulong(rate) * ((ulong(len) + 31ul) >> 5));
}

// ------------------------------------------------------------ state
GE_SLOW uint j_touch(thread Lane& L, U256 who) {
    bool cold = false;
    uint ai = acct_warm(L, addr_u256(who), cold);
    return ai | (cold ? J_COLD : 0u);
}
GE_FN uint j_account(thread Lane& L, thread int& gas, U256 who) {
    uint a = j_touch(L, who);
    gas -= (a & J_COLD) != 0u ? 2600 : 100;
    return a & ~J_COLD;
}
GE_SLOW U256 j_hash_of(thread Lane& L, uint ai) {
    uint code = acct_code(L, ai);
    return code == 0u && acct_empty(L, ai) ? u256_zero() : code_hash(L, code);
}
GE_FN U256 j_balance(thread Lane& L, thread int& gas, U256 who) { return acct_balance(L, j_account(L, gas, who)); }
GE_FN uint j_codesize(thread Lane& L, thread int& gas, U256 who) {
    return code_view(L, acct_code(L, j_account(L, gas, who))).len;
}
GE_FN U256 j_codehash(thread Lane& L, thread int& gas, U256 who) { return j_hash_of(L, j_account(L, gas, who)); }
GE_FN U256 j_blockhash(thread const Lane& L, U256 number) {
    ulong now = j_pair(L.p->number);
    ulong n = j_long(number);
    uint high = 0;
    GE_UNROLL for (uint i = 2; i < 8u; ++i) high |= number.l[i];
    if (high != 0u || n >= now || now - n > 256ul) return u256_zero();
    return L.g->blockhashes[uint(n) & 255u];
}

GE_SLOW uint j_find(thread Lane& L, uint ai, U256 key) {
    bool cold = false;
    uint si = slot_warm(L, ai, key, cold);
    return si | (cold ? J_COLD : 0u);
}
// Overlay index of a slot. A warm access costs `warm`, a cold one 2100.
GE_FN uint j_slot(thread Lane& L, thread int& gas, int warm, U256 key, uint ai) {
    uint s = j_find(L, ai, key);
    gas -= (s & J_COLD) != 0u ? 2100 : warm;
    return s & ~J_COLD;
}
// EIP-2200 with the prices of EIP-2929 and the refunds of EIP-3529. Returns the cost without the
// price of a cold access. Fuses overlay value, original value and write to avoid redundant loads.
GE_SLOW uint j_store(thread Lane& L, uint si, U256 next) {
    uint at = ov_slot(L, si);
    U256 now = ov_load(L, at + GE_OS_VALUE);
    if (u256_eq(now, next)) return 100u;
    uint w = ov_state(L, at + GE_OS_STATE);
    bool started = (w & GE_OV_STARTED) != 0u;
    U256 old = started ? ov_load(L, at + GE_OS_VALUE0) : now;
    bool unset = u256_is_zero(old);
    uint cost = (!started || u256_eq(old, now)) ? (unset ? 20000u : 2900u) : 100u;
    int back = 0;
    if (!unset && u256_is_zero(next)) back += 4800;
    if (!unset && u256_is_zero(now)) back -= 4800;
    if (u256_eq(old, next)) back += unset ? 19900 : 2800;
    L.refund += back;
    if (!started) {
        if (slot_changed(L, at, w, now)) w |= GE_ACC_WRITE;
        ov_store(L, at + GE_OS_VALUE0, now);
        ov_put(L, at + GE_OS_STATE, w | GE_OV_STARTED | GE_OV_DIRTY);
    }
    journal_push_old(L, GE_J_VALUE, at + GE_OS_VALUE, now);
    ov_store(L, at + GE_OS_VALUE, next);
    return cost;
}
GE_FN void j_sstore(thread Lane& L, thread int& gas, uint si, U256 next) { gas -= int(j_store(L, si, next)); }
GE_SLOW U256 j_tload(thread Lane& L, uint ai, U256 key) { return tload(L, ai, key); }
GE_SLOW void j_tstore(thread Lane& L, uint ai, U256 key, U256 value) { tstore(L, ai, key, value); }

// ------------------------------------------------------------ memory
GE_FN ulong j_mem_cost(uint words) { return ulong(words) * 3ul + ((ulong(words) * words) >> 9); }
// The last bytes of lane memory stay free for return data that has to be moved there.
GE_FN uint j_top(thread const Lane& L) { return mem_limit(*L.p) - min(128u, mem_limit(*L.p)); }
// False: the lane memory is too small, the lane faults.
GE_FN bool j_room(thread Lane& L, thread const JFrame& f, uint words) {
    if (f.mem + words * 32u <= f.top) return true;
    lane_fault(L, GE_ST_RETRY_MEMORY, f.mem + words * 32u);
    return false;
}
GE_FN void j_zero(Space m, uint chunk, uint from, uint to) {
    if (from < to) mem_zero(m, (chunk + from) * 32u, (chunk + to) * 32u);
}
GE_FN bool j_extend(thread Lane& L, thread const JFrame& f, Space m, uint from, uint to) {
    if (!j_room(L, f, to)) return false;
    j_zero(m, f.mem >> 5, from, to);
    return true;
}
// Memory size in words after an access of `len` bytes at `off`. GE_NONE: out of gas or no room.
// `real` is 1 when lane memory is in use.
GE_FN uint j_grow(thread Lane& L, thread const JFrame& f, Space m, thread int& gas, uint real, uint words, uint off,
                  uint len) {
    if (len == 0u) return words;
    if (off > J_MEM_MAX || len > J_MEM_MAX) {
        gas = -1;
        return GE_NONE;
    }
    uint want = (off + len + 31u) >> 5;
    if (want <= words) return words;
    j_charge(gas, j_mem_cost(want) - j_mem_cost(words));
    if (gas < 0) return GE_NONE;
    if (real != 0u && !j_extend(L, f, m, words, want)) return GE_NONE;
    return want;
}
// Stores the bytes of `value` whose bit is set in `bytes`. Bit 0 is the first byte.
GE_FN void j_put(Space m, uint chunk, U256 value, uint bytes) {
    U256 old = mem_chunk(m, chunk);
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint four = (bytes >> (28u - 4u * i)) & 15u;
        uint set = ((four & 1u) * 0xff000000u) | (((four >> 1) & 1u) * 0xff0000u) | (((four >> 2) & 1u) * 0xff00u) |
                   ((four >> 3) * 0xffu);
        value.l[i] = (value.l[i] & set) | (old.l[i] & ~set);
    }
    mem_put(m, chunk, value);
}
GE_FN void j_move(Space m, uint base, uint dst, uint src, uint len) {
    if (len != 0u) mem_move(m, base + dst, base + src, len);
}

// ------------------------------------------------------------ calldata and code
GE_FN Bytes j_data(thread const Lane& L, thread const JFrame& f, Space m) {
    if (f.depth == 0u) return bytes_arena(L.g->data, f.data_at, f.data_len);
    return bytes_lane(m, f.data_at, f.data_len);
}
GE_FN Bytes j_code(thread const Lane& L, thread const JFrame& f) {
    CodeView c = code_view(L, f.code);
    return bytes_arena(c.words, 0u, c.len);
}
GE_SLOW U256 j_calldata_lane(thread const Lane& L, thread const JFrame& f, uint off) {
    return bytes_read(bytes_lane(mem_space(L), f.data_at, f.data_len), off);
}
GE_FN U256 j_calldata(thread const Lane& L, thread const JFrame& f, uint off) {
    if (off >= f.data_len) return u256_zero();
    if (f.depth == 0u) return arena_read(L.g->data + (f.data_at >> 2), off);  // calldata starts at a word
    uint at = f.data_at + off;
    if ((at & 31u) == 0u && off + 32u <= f.data_len) return mem_chunk(mem_space(L), at >> 5);
    return j_calldata_lane(L, f, off);
}

// ------------------------------------------------------------ return data
GE_SLOW U256 j_returned_lane(thread const Lane& L, thread const JFrame& f, uint off) {
    return bytes_read(bytes_lane(mem_space(L), f.ret_at, f.ret_len), off);
}
// Word i of the return data with zeros behind the end.
GE_FN U256 j_returned(thread const Lane& L, thread const JFrame& f, uint i) {
    if (i * 32u >= f.ret_len) return u256_zero();
    return f.ret_at == GE_NONE ? f.ret[i & 3u] : j_returned_lane(L, f, i * 32u);
}
// The same with bytes of `old` behind the end.
GE_FN U256 j_returned_over(thread const Lane& L, thread const JFrame& f, uint i, U256 old) {
    if (i * 32u >= f.ret_len) return old;
    U256 word = j_returned(L, f, i);
    uint have = f.ret_len - i * 32u;
    if (have >= 32u) return word;
    U256 head = u256_head(have);
    GE_UNROLL for (uint k = 0; k < 8u; ++k) word.l[k] = (word.l[k] & head.l[k]) | (old.l[k] & ~head.l[k]);
    return word;
}
// The return data as a range of lane memory. Words move to the end that j_top keeps free.
GE_SLOW Bytes j_output(thread Lane& L, thread JFrame& f, Space m) {
    if (f.ret_len != 0u && f.ret_at == GE_NONE) {
        if (mem_limit(*L.p) < 128u) {
            lane_fault(L, GE_ST_RETRY_MEMORY, 128u);
            return bytes_lane(m, 0u, 0u);
        }
        uint at = j_top(L);
        for (uint i = 0; i * 32u < f.ret_len; ++i) mem_put(m, (at >> 5) + i, f.ret[i & 3u]);
        f.ret_at = at;
    }
    return bytes_lane(m, f.ret_at, f.ret_len);
}
GE_FN bool j_inside(thread const JFrame& f, uint off, uint len) {
    return ulong(off) + ulong(len) <= ulong(f.ret_len);
}

// ------------------------------------------------------------ calls
// Values that are saved over a call lie on the lane stack.
GE_FN Space j_stack(thread const Lane& L) { return Space{L.g->lane_stack, L.lane, L.p->stack_cap * 8u}; }
GE_FN uint j_saved_word(Space s, uint at) { return s.base[lane_ix(s.lane, s.cap, at)]; }
GE_FN ulong j_saved_long(Space s, uint at) { return ge_join(j_saved_word(s, at + 1u), j_saved_word(s, at)); }
GE_FN void j_save_word(Space s, uint at, uint x) { s.base[lane_ix(s.lane, s.cap, at)] = x; }
GE_FN void j_save_long(Space s, uint at, ulong x) {
    j_save_word(s, at, uint(x));
    j_save_word(s, at + 1u, uint(x >> 32));
}
// Room for the saved values of this frame. False: the lane stack is too small, the lane faults.
GE_FN bool j_keep(thread Lane& L, thread JFrame& f, uint entries) {
    f.call.save = f.save + entries;
    if (f.call.save <= L.p->stack_cap) return true;
    lane_fault(L, GE_ST_RETRY_STACK, f.call.save);
    return false;
}
// Room for an input that the caller writes as words. Its first four bytes end at a chunk boundary.
GE_FN bool j_input(thread Lane& L, thread JFrame& f, uint chunks) {
    f.call.in_at = f.call.mem + 28u;
    f.call.mem += chunks * 32u;
    if (f.call.mem <= f.top) return true;
    lane_fault(L, GE_ST_RETRY_MEMORY, f.call.mem);
    return false;
}
// Leaves the function until the call in f.call is done. The function continues at f.entry.
GE_FN void j_pause(thread Lane& L, thread JFrame& f, int gas, uint steps) {
    L.steps += steps;
    f.gas = gas;
    f.status = 0u;
}

// ------------------------------------------------------------ logs
// `w` holds the topics, then the data words, the last one padded with zeros.
GE_SLOW void j_log(thread Lane& L, uint ai, uint topics, thread const U256* w, uint len) {
    uint log = log_begin(L, acct_addr(L, ai), topics, len);
    if (L.fault != 0u) return;
    for (uint i = 0; i < topics; ++i) log_topic(L, log, i, w[i]);
    uint data_words = code_words(len);
    uint base = (log & 0x0fffffffu) + GE_LOG_HEADER + 8u * topics;
    uint cap = lane_log_words(*L.p);
    device uint* dst = L.g->lane_logs;
    for (uint i = 0; i < data_words; ++i) {
        dst[lane_ix(L.lane, cap, base + i)] = bswap32(w[topics + (i >> 3)].l[7u - (i & 7u)]);
    }
}
GE_SLOW void j_log_memory(thread Lane& L, uint ai, uint topics, thread const U256* w, Space m, uint base, uint off,
                          uint len) {
    uint log = log_begin(L, acct_addr(L, ai), topics, len);
    if (L.fault != 0u) return;
    for (uint i = 0; i < topics; ++i) log_topic(L, log, i, w[i]);
    uint at = base + off;
    for (uint i = 0; i * 4u < len; ++i) log_word(L, log, i, mem_wire_to(m, at + i * 4u, at + len));
}

// ------------------------------------------------------------ exits
// Ends the frame. A frame that ran out of gas on the way reports that first.
GE_FN void j_end(thread Lane& L, thread JFrame& f, int gas, uint steps, uint status, uint at, uint len) {
    L.steps += steps;
    bool halted = gas < 0 || status > GE_ST_REVERT;
    f.status = gas < 0 ? GE_ST_OUT_OF_GAS : status;
    f.gas = halted ? 0 : gas;
    f.ret_len = halted ? 0u : len;
    f.ret_at = at;
}
// The output lies in f.ret.
GE_FN void j_finish(thread Lane& L, thread JFrame& f, int gas, uint steps, uint status, uint len) {
    j_end(L, f, gas, steps, status, GE_NONE, len);
}
GE_FN void j_finish_memory(thread Lane& L, thread JFrame& f, int gas, uint steps, uint status, uint off, uint len) {
    j_end(L, f, gas, steps, status, f.mem + off, len);
}
GE_FN void j_halt(thread Lane& L, thread JFrame& f, int gas, uint steps, uint status) {
    j_end(L, f, gas, steps, status, GE_NONE, 0u);
}
// Out of gas, the lane has a fault, or the transaction takes too long for this kernel, which cannot stop
// in the middle of a transaction.
GE_FN void j_stop(thread Lane& L, thread JFrame& f, int gas, uint steps) {
    if (gas >= 0 && gas < f.floor) lane_fault(L, GE_ST_RETRY_JIT, J_TOO_LONG);
    j_end(L, f, gas, steps, GE_ST_OUT_OF_GAS, GE_NONE, 0u);
}
// Leaves the compiled subset. The group runs again on the interpreter.
GE_FN void j_cold(thread Lane& L, thread JFrame& f, int gas, uint steps, uint reason) {
    if (gas >= 0) lane_fault(L, GE_ST_RETRY_JIT, reason);
    j_stop(L, f, gas, steps);
}
#endif
