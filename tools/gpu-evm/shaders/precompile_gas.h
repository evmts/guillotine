// Gas schedule, length rules and the calls that can be answered without heavy arithmetic, for
// Cancun, Prague and Osaka. Everything here is cheap and part of every execution kernel.
#ifndef GE_PRECOMPILE_GAS_H
#define GE_PRECOMPILE_GAS_H
#include "precompile_input.h"

GE_FN ulong pre_words(uint len) { return (ulong(len) + 31ul) >> 5; }

// Cost of the identity precompile (0x04). The interpreter copies the bytes itself.
GE_FN ulong precompile_identity_gas(uint len) { return 15ul + 3ul * pre_words(len); }

// ------------------------------------------------------------ EIP-2537 multi-scalar multiplication
constant ushort GE_MSM_G1[128] = {
    1000, 949, 848, 797, 764, 750, 738, 728, 719, 712, 705, 698, 692, 687, 682, 677, 673, 669, 665, 661, 658, 654,
    651,  648, 645, 642, 640, 637, 635, 632, 630, 627, 625, 623, 621, 619, 617, 615, 613, 611, 609, 608, 606, 604,
    603,  601, 599, 598, 596, 595, 593, 592, 591, 589, 588, 586, 585, 584, 582, 581, 580, 579, 577, 576, 575, 574,
    573,  572, 570, 569, 568, 567, 566, 565, 564, 563, 562, 561, 560, 559, 558, 557, 556, 555, 554, 553, 552, 551,
    550,  549, 548, 547, 547, 546, 545, 544, 543, 542, 541, 540, 540, 539, 538, 537, 536, 536, 535, 534, 533, 532,
    532,  531, 530, 529, 528, 528, 527, 526, 525, 525, 524, 523, 522, 522, 521, 520, 520, 519,
};
constant ushort GE_MSM_G2[128] = {
    1000, 1000, 923, 884, 855, 832, 812, 796, 782, 770, 759, 749, 740, 732, 724, 717, 711, 704, 699, 693, 688, 683,
    679,  674,  670, 666, 663, 659, 655, 652, 649, 646, 643, 640, 637, 634, 632, 629, 627, 624, 622, 620, 618, 615,
    613,  611,  609, 607, 606, 604, 602, 600, 598, 597, 595, 593, 592, 590, 589, 587, 586, 584, 583, 582, 580, 579,
    578,  576,  575, 574, 573, 571, 570, 569, 568, 567, 566, 565, 563, 562, 561, 560, 559, 558, 557, 556, 555, 554,
    553,  552,  552, 551, 550, 549, 548, 547, 546, 545, 545, 544, 543, 542, 541, 541, 540, 539, 538, 537, 537, 536,
    535,  535,  534, 533, 532, 532, 531, 530, 530, 529, 528, 528, 527, 526, 526, 525, 524, 524,
};
GE_FN ulong pre_msm_gas(constant const ushort* discount, uint pairs, ulong price) {
    if (pairs == 0u) return 0ul;
    return ulong(pairs) * price * discount[min(pairs, 128u) - 1u] / 1000ul;
}

// ------------------------------------------------------------ MODEXP (EIP-2565, EIP-7823, EIP-7883)
struct ModexpLens { uint base; uint exponent; uint modulus; };

// Input word that starts at any byte.
template <typename In>
GE_FN uint pre_word_at(thread const In& in, uint len, uint byte) {
    uint i = byte >> 2;
    uint shift = (byte & 3u) * 8u;
    uint low = pre_word(in, len, i);
    return shift == 0u ? low : (low >> shift) | (pre_word(in, len, i + 1u) << (32u - shift));
}
// Bit length of the first min(n, 32) exponent bytes as a number.
template <typename In>
GE_FN uint modexp_head_bits(thread const In& in, uint len, uint start, uint n) {
    uint bytes = min(n, 32u);
    for (uint i = 0; i < 8u && i * 4u < bytes; ++i) {
        uint w = bswap32(pre_word_at(in, len, start + i * 4u));
        uint left = bytes - i * 4u;
        if (left < 4u) w &= ~(0xffffffffu >> (8u * left));
        if (w != 0u) return 8u * left - clz(w);
    }
    return 0u;
}
// Status GE_ST_NONE and the cost when the call has to compute something.
template <typename In>
GE_FN PreResult modexp_check(thread const In& in, uint len, uint gas, thread ModexpLens& n) {
    bool osaka = GE_FORK >= GE_FORK_OSAKA;
    n.base = u256_sat32(pre_u256(in, len, 0u));
    n.exponent = u256_sat32(pre_u256(in, len, 8u));
    n.modulus = u256_sat32(pre_u256(in, len, 16u));
    if (osaka && max(n.base, max(n.exponent, n.modulus)) > 1024u) return pre_fail(GE_ST_PRECOMPILE, gas);
    uint size = max(n.base, n.modulus);
    ulong cost = osaka ? 500ul : 200ul;
    if (size != 0u || osaka) {
        // Beyond these lengths the cost is above 2^32 whatever the rest of the input says.
        if (size >= 1u << 20 || n.exponent >= 1u << 31) return pre_fail(GE_ST_OUT_OF_GAS, gas);
        uint bits = modexp_head_bits(in, len, 96u + n.base, n.exponent);
        ulong turns = max(bits, 1u) - 1u;
        if (n.exponent > 32u) turns += ulong(osaka ? 16u : 8u) * (n.exponent - 32u);
        turns = max(turns, 1ul);
        ulong words = (size + 7u) >> 3;
        ulong area = osaka ? (size > 32u ? 2ul * words * words : 16ul) : words * words;
        if (float(area) * float(turns) > 1e12f) return pre_fail(GE_ST_OUT_OF_GAS, gas);
        cost = max(cost, osaka ? area * turns : area * turns / 3ul);
    }
    if (cost > gas) return pre_fail(GE_ST_OUT_OF_GAS, gas);
    if (n.modulus == 0u) return pre_done(uint(cost), 0u);
    return PreResult{GE_ST_NONE, uint(cost), 0u};
}

// ------------------------------------------------------------ all precompiles
// Active precompiles of the fork: 0x01..0x0a, Prague adds 0x0b..0x11, Osaka adds 0x100.
GE_FN bool precompile_active(uint id) {
    uint last = GE_FORK >= GE_FORK_PRAGUE ? 0x11u : 0x0au;
    return id - 1u < last || (GE_FORK >= GE_FORK_OSAKA && id == 0x100u);
}

// The input length is legal for the precompile.
GE_FN bool precompile_len_ok(uint id, uint len) {
    switch (id) {
        case 0x08u: return len % 192u == 0u;
        case 0x09u: return len == 213u;
        case 0x0au: return len == 192u;
        case 0x0bu: return len == 256u;
        case 0x0cu: return len != 0u && len % 160u == 0u;
        case 0x0du: return len == 512u;
        case 0x0eu: return len != 0u && len % 288u == 0u;
        case 0x0fu: return len != 0u && len % 384u == 0u;
        case 0x10u: return len == 64u;
        case 0x11u: return len == 128u;
        default: return true;
    }
}
// Cost of a call with a legal length. Not for MODEXP (modexp_check) and BLAKE2F (the rounds).
GE_FN ulong precompile_cost(uint id, uint len) {
    switch (id) {
        case 0x01u: return 3000ul;
        case 0x02u: return 60ul + 12ul * pre_words(len);
        case 0x03u: return 600ul + 120ul * pre_words(len);
        case 0x04u: return precompile_identity_gas(len);
        case 0x06u: return 150ul;
        case 0x07u: return 6000ul;
        case 0x08u: return 45000ul + 34000ul * (len / 192u);
        case 0x0au: return 50000ul;
        case 0x0bu: return 375ul;
        case 0x0cu: return pre_msm_gas(GE_MSM_G1, len / 160u, 12000ul);
        case 0x0du: return 600ul;
        case 0x0eu: return pre_msm_gas(GE_MSM_G2, len / 288u, 22500ul);
        case 0x0fu: return 37700ul + 32600ul * (len / 384u);
        case 0x10u: return 5500ul;
        case 0x11u: return 23800ul;
        default: return 6900ul;
    }
}
// v of ECRECOVER: the 32-byte word must be 27 or 28.
template <typename In>
GE_FN bool ecrecover_v_ok(thread const In& in, uint len) {
    uint high = 0u;
    for (uint i = 8u; i < 15u; ++i) high |= pre_word(in, len, i);
    uint low = bswap32(pre_word(in, len, 15u));
    return high == 0u && (low == 27u || low == 28u);
}
// Length rules, gas and answers that need no arithmetic. Status GE_ST_NONE and the cost when
// the call has to compute something.
template <typename In>
GE_FN PreResult precompile_check(uint id, thread const In& in, uint len, uint gas, thread ModexpLens& n) {
    if (id == 0x05u) return modexp_check(in, len, gas, n);
    if (!precompile_len_ok(id, len)) return pre_fail(GE_ST_PRECOMPILE, gas);
    ulong cost = id == 0x09u ? ulong(bswap32(in(0u))) : precompile_cost(id, len);
    if (cost > gas) return pre_fail(GE_ST_OUT_OF_GAS, gas);
    if (id == 0x01u && !ecrecover_v_ok(in, len)) return pre_done(uint(cost), 0u);
    if (id == 0x09u && (in(53u) & 0xffu) > 1u) return pre_fail(GE_ST_PRECOMPILE, gas);
    if (id == 0x100u && len != 160u) return pre_done(uint(cost), 0u);
    return PreResult{GE_ST_NONE, uint(cost), 0u};
}
#endif
