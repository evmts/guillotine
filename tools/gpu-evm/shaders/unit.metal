// Unit kernels of u256.h and keccak.h. tests/arith.zig is the host side.
// Every kernel takes a table of GPU addresses at buffer(0) and its parameters at buffer(1).
#include "abi.h"
#include "u256.h"
#include "keccak.h"

// Function to run. Function constants 0 and 1 belong to abi.h.
constant uint UNIT_OP [[function_constant(2)]];

struct UnitTable {
    device const U256* a;
    device const U256* b;
    device const U256* c;
    device U256* out;
};
// Case i reads a[i % na], b[i / na % nb] and c[i / na / nb % nc]; with na = 0 entry i of each.
struct UnitParams { uint base; uint na; uint nb; uint nc; };

GE_FN U256 unit_flag(bool x) { return u256_u32(x ? 1u : 0u); }

// Codes below 0x100 are EVM opcodes with operands in stack order, the others are helpers.
GE_FN U256 unit_apply(uint op, U256 a, U256 b, U256 c) {
    U256 r = u256_zero();
    switch (op) {
        case 0x01u: return u256_add(a, b);
        case 0x02u: return u256_mul(a, b);
        case 0x03u: return u256_sub(a, b);
        case 0x04u: return u256_div(a, b);
        case 0x05u: return u256_sdiv(a, b);
        case 0x06u: return u256_mod(a, b);
        case 0x07u: return u256_smod(a, b);
        case 0x08u: return u256_addmod(a, b, c);
        case 0x09u: return u256_mulmod(a, b, c);
        case 0x0au: return u256_exp(a, b);
        case 0x0bu: return u256_signextend(a, b);
        case 0x10u: return unit_flag(u256_lt(a, b));
        case 0x11u: return unit_flag(u256_gt(a, b));
        case 0x12u: return unit_flag(u256_slt(a, b));
        case 0x13u: return unit_flag(u256_sgt(a, b));
        case 0x14u: return unit_flag(u256_eq(a, b));
        case 0x15u: return unit_flag(u256_is_zero(a));
        case 0x16u: return u256_and(a, b);
        case 0x17u: return u256_or(a, b);
        case 0x18u: return u256_xor(a, b);
        case 0x19u: return u256_not(a);
        case 0x1au: return u256_byte(a, b);
        case 0x1bu: return u256_shl(a, b);
        case 0x1cu: return u256_shr(a, b);
        case 0x1du: return u256_sar(a, b);
        case 0x1eu: return u256_clz(a);
        case 0x100u: u256_add_carry(a, b, r); return r;
        case 0x101u: return unit_flag(u256_add_carry(a, b, r));
        case 0x102u: u256_sub_borrow(a, b, r); return r;
        case 0x103u: return unit_flag(u256_sub_borrow(a, b, r));
        case 0x104u: return u256_u32(u256_sat32(a));
        case 0x105u: return u256_u32(u256_bits(a));
        case 0x106u: return u256_addr(addr_u256(a));
        case 0x107u: return unit_flag(addr_eq(addr_u256(a), addr_u256(b)));
        case 0x108u: return u256_bswap(a);
        case 0x109u: return u256_u64(ge_join(a.l[1], a.l[0]));
        case 0x10au: return u256_u32(bswap32(a.l[0]));
        case 0x10bu: return keccak_words64(a, b);
        case 0x10cu: return keccak_word32(a);
        case 0x10du: return u256_max();
        case 0x10eu: return ge_mod_wide(a, b, c);
        case 0x10fu: return u256_mul_wide(a, b).hi;
        case 0x110u: return u256_u32(ge_reciprocal(ge_join(a.l[1] | 0x80000000u, a.l[0])));
        case 0x111u: return u256_u64(ge_funnel(a.l[1], a.l[0], b.l[0] & 63u));
        default: return r;
    }
}

kernel void unit_arith(constant UnitTable& g [[buffer(0)]], constant UnitParams& p [[buffer(1)]],
                       uint t [[thread_position_in_grid]]) {
    uint i = p.base + t;
    bool all = p.na != 0;
    U256 a = g.a[all ? i % p.na : i];
    U256 b = g.b[all ? i / p.na % p.nb : i];
    U256 c = g.c[all ? i / p.na / p.nb % p.nc : i];
    g.out[i] = unit_apply(UNIT_OP, a, b, c);
}

// Checks ge_reciprocal_word(d) for d = 2^31 + p.x + t: v is right when 0 <= 2^64 - 1 - (2^32 + v) * d < d.
struct ReciprocalTable { device atomic_uint* wrong; device atomic_uint* example; };

kernel void unit_reciprocal(constant ReciprocalTable& g [[buffer(0)]], constant uint& base [[buffer(1)]],
                            uint t [[thread_position_in_grid]]) {
    uint d = 0x80000000u + base + t;
    ulong product = ulong(ge_reciprocal_word(d)) * d;
    ulong limit = ge_join(~d, 0xffffffffu);
    if (product > limit || limit - product >= d) {
        atomic_fetch_add_explicit(g.wrong, 1u, memory_order_relaxed);
        atomic_store_explicit(g.example, d, memory_order_relaxed);
    }
}

// ------------------------------------------------------------ keccak over byte strings
struct HashTable {
    device const uint* data;
    device const uint2* items;  // word offset, length in bytes
    device U256* out;
};
struct ArenaReader {
    device const uint* at;
    uint operator()(uint i) const { return at[i]; }
};

// Word by word through the sponge interface.
kernel void unit_sponge(constant HashTable& g [[buffer(0)]], uint t [[thread_position_in_grid]]) {
    uint2 item = g.items[t];
    Keccak k;
    keccak_init(k);
    uint words = item.y >> 2;
    for (uint i = 0; i < words; ++i) keccak_word(k, g.data[item.x + i]);
    keccak_tail(k, g.data[item.x + words], item.y & 3u);
    g.out[t] = keccak_final(k);
}
// Block by block through a reader.
kernel void unit_read(constant HashTable& g [[buffer(0)]], uint t [[thread_position_in_grid]]) {
    uint2 item = g.items[t];
    ArenaReader in = {g.data + item.x};
    g.out[t] = keccak_read(in, item.y);
}

// ------------------------------------------------------------ rates
struct RateTable { device uint* out; };
// `rounds` operations per thread on operands of `a`, `b` and `c` bits. `hide` is 0; the compiler does not
// know it, so it cannot move work out of the loop.
struct RateParams { uint rounds; uint a; uint b; uint c; uint hide; };

GE_FN uint unit_random(uint x) { return ge_fmix(ge_mix(0x9e3779b9u, x)); }
GE_FN U256 unit_operand(uint seed, uint bits) {
    U256 r;
    GE_UNROLL for (uint i = 0; i < 8u; ++i) {
        uint have = bits > 32u * i ? min(bits - 32u * i, 32u) : 0u;
        uint x = unit_random(seed * 8u + i);
        r.l[i] = have == 0 ? 0u : (x >> (32u - have)) | (1u << (have - 1u));
    }
    return r;
}
kernel void unit_rate(constant RateTable& g [[buffer(0)]], constant RateParams& p [[buffer(1)]],
                      uint t [[thread_position_in_grid]]) {
    U256 a = unit_operand(3u * t, p.a);
    U256 b = unit_operand(3u * t + 1u, p.b);
    U256 c = unit_operand(3u * t + 2u, p.c);
    uint x = 0;
    for (uint i = 0; i < p.rounds; ++i) {
        U256 r = unit_apply(UNIT_OP, a, b, c);
        GE_UNROLL for (uint k = 0; k < 8u; ++k) x ^= r.l[k];
        uint z = x & p.hide;
        GE_UNROLL for (uint k = 0; k < 8u; ++k) {
            a.l[k] ^= z;
            b.l[k] ^= z;
            c.l[k] ^= z;
        }
    }
    g.out[t] = x;
}

// ------------------------------------------------------------ index hashes of abi.h
struct IndexHashTable { device const U256* keys; device const Addr* addrs; device uint2* out; };

kernel void unit_index_hash(constant IndexHashTable& g [[buffer(0)]], constant uint& seed [[buffer(1)]],
                            uint t [[thread_position_in_grid]]) {
    g.out[t] = uint2(ge_hash_addr(seed, g.addrs[t]), ge_hash_slot(seed, g.addrs[t], g.keys[t]));
}
