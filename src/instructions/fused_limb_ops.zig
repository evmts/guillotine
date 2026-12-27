//! Limb-level arithmetic of the fused handlers that work directly on the top-of-stack
//! registers. A 256-bit word is four 64-bit limbs, least significant first, exactly as
//! the handler ABI passes it (`handler_abi.toLimbs`).
//!
//! Every function here is pure and total. The SMT suite (`verify/smt/run_smt_suite.py`)
//! proves each one equal to the 256-bit operation of the instruction sequence it
//! replaces and pins this source, so a change here fails verification until the model
//! is reviewed.
const std = @import("std");

/// A 256-bit word as 64-bit limbs, least significant first.
pub const Limbs = [4]u64;

/// Bits of limb 2 that belong to the low 160 bits of a word.
pub const address_limb2_mask: u64 = 0xFFFF_FFFF;

/// `word & (2^160 - 1)`: the result of `PUSH20 0xff..ff; AND`.
pub fn maskAddressLimbs(word: Limbs) Limbs {
    return .{ word[0], word[1], word[2] & address_limb2_mask, 0 };
}

/// `word << shift` truncated to 256 bits: the result of `PUSH shift; SHL` for a shift
/// below 256, which is every value a `u8` holds.
pub fn shlLimbs(word: Limbs, shift: u8) Limbs {
    const bits: u6 = @truncate(shift);
    // `(limb >> 1) >> (63 - bits)` is `limb >> (64 - bits)`, and 0 when `bits` is 0.
    const back: u6 = 63 - bits;
    const b0 = word[0] << bits;
    const b1 = (word[1] << bits) | ((word[0] >> 1) >> back);
    const b2 = (word[2] << bits) | ((word[1] >> 1) >> back);
    const b3 = (word[3] << bits) | ((word[2] >> 1) >> back);
    const whole_limbs: u2 = @truncate(shift >> 6);
    return switch (whole_limbs) {
        0 => .{ b0, b1, b2, b3 },
        1 => .{ 0, b0, b1, b2 },
        2 => .{ 0, 0, b0, b1 },
        3 => .{ 0, 0, 0, b0 },
    };
}

/// `word >> shift` (logical): the result of `PUSH shift; SHR` for a shift below 256,
/// which is every value a `u8` holds.
pub fn shrLimbs(word: Limbs, shift: u8) Limbs {
    const bits: u6 = @truncate(shift);
    // `(limb << 1) << (63 - bits)` is `limb << (64 - bits)`, and 0 when `bits` is 0.
    const back: u6 = 63 - bits;
    const b0 = (word[0] >> bits) | ((word[1] << 1) << back);
    const b1 = (word[1] >> bits) | ((word[2] << 1) << back);
    const b2 = (word[2] >> bits) | ((word[3] << 1) << back);
    const b3 = word[3] >> bits;
    const whole_limbs: u2 = @truncate(shift >> 6);
    return switch (whole_limbs) {
        0 => .{ b0, b1, b2, b3 },
        1 => .{ b1, b2, b3, 0 },
        2 => .{ b2, b3, 0, 0 },
        3 => .{ b3, 0, 0, 0 },
    };
}

/// `word >> shift` (arithmetic): the result of `PUSH shift; SAR` for a shift below 256,
/// which is every value a `u8` holds.
pub fn sarLimbs(word: Limbs, shift: u8) Limbs {
    const sign: u64 = @bitCast(@as(i64, @bitCast(word[3])) >> 63);
    const bits: u6 = @truncate(shift);
    const back: u6 = 63 - bits;
    const b0 = (word[0] >> bits) | ((word[1] << 1) << back);
    const b1 = (word[1] >> bits) | ((word[2] << 1) << back);
    const b2 = (word[2] >> bits) | ((word[3] << 1) << back);
    const b3: u64 = @bitCast(@as(i64, @bitCast(word[3])) >> bits);
    const whole_limbs: u2 = @truncate(shift >> 6);
    return switch (whole_limbs) {
        0 => .{ b0, b1, b2, b3 },
        1 => .{ b1, b2, b3, sign },
        2 => .{ b2, b3, sign, sign },
        3 => .{ b3, sign, sign, sign },
    };
}

/// `top == second` as 256-bit words: the JUMPI condition `EQ` leaves on the stack.
pub fn eqLimbs(top: Limbs, second: Limbs) bool {
    const difference = (top[0] ^ second[0]) | (top[1] ^ second[1]) |
        (top[2] ^ second[2]) | (top[3] ^ second[3]);
    return difference == 0;
}

/// `top < second` as unsigned 256-bit words: the JUMPI condition `LT` leaves on the
/// stack. It is the final borrow of the limb-wise subtraction `top - second`.
/// `GT` is the same test with the operands exchanged.
pub fn ltLimbs(top: Limbs, second: Limbs) bool {
    var borrow: u1 = 0;
    inline for (0..4) |index| {
        const first = @subWithOverflow(top[index], second[index]);
        const rest = @subWithOverflow(first[0], @as(u64, borrow));
        borrow = first[1] | rest[1];
    }
    return borrow == 1;
}

/// `(x * k) mod 2^256` for a 256-bit `x` and 64-bit multiplier `k`.
/// Max `u128` intermediate is `(2^64 - 1)^2 + (2^64 - 1) = 2^128 - 2^64 < 2^128`.
pub fn mulU64Limbs(x: Limbs, k: u64) Limbs {
    const p0: u128 = @as(u128, x[0]) * k;
    const p1: u128 = @as(u128, x[1]) * k + (p0 >> 64);
    const p2: u128 = @as(u128, x[2]) * k + (p1 >> 64);
    const r3: u64 = x[3] *% k +% @as(u64, @truncate(p2 >> 64));
    return .{ @truncate(p0), @truncate(p1), @truncate(p2), r3 };
}

/// `(acc + x * k) mod 2^256` for 256-bit `acc`, `x` and 64-bit multiplier `k`.
/// Max `u128` intermediate is `(2^64 - 1)^2 + 2*(2^64 - 1) = 2^128 - 1`, never overflowing.
pub fn mulAddU64Limbs(acc: Limbs, x: Limbs, k: u64) Limbs {
    const p0: u128 = @as(u128, x[0]) * k + acc[0];
    const p1: u128 = @as(u128, x[1]) * k + acc[1] + (p0 >> 64);
    const p2: u128 = @as(u128, x[2]) * k + acc[2] + (p1 >> 64);
    const r3: u64 = x[3] *% k +% acc[3] +% @as(u64, @truncate(p2 >> 64));
    return .{ @truncate(p0), @truncate(p1), @truncate(p2), r3 };
}

/// `(a - b) mod 2^256` limb-wise wrapping subtraction.
pub fn subLimbs(a: Limbs, b: Limbs) Limbs {
    const s0 = @subWithOverflow(a[0], b[0]);
    const s1a = @subWithOverflow(a[1], b[1]);
    const s1b = @subWithOverflow(s1a[0], @as(u64, s0[1]));
    const b1: u1 = s1a[1] | s1b[1];
    const s2a = @subWithOverflow(a[2], b[2]);
    const s2b = @subWithOverflow(s2a[0], @as(u64, b1));
    const b2: u1 = s2a[1] | s2b[1];
    const r3: u64 = a[3] -% b[3] -% @as(u64, b2);
    return .{ s0[0], s1b[0], s2b[0], r3 };
}

/// `(acc - x * k) mod 2^256` for 256-bit `acc`, `x` and 64-bit multiplier `k`.
pub fn mulSubU64Limbs(acc: Limbs, x: Limbs, k: u64) Limbs {
    return subLimbs(acc, mulU64Limbs(x, k));
}

/// Repeated `(DUP1; MUL)^k`: computes `a^(2^k) mod 2^W` for `count >= 1`.
/// Even inputs reach 0 once `2^k >= W` (`k >= 8` for `W <= 256`); odd inputs reach 1
/// once `k >= max(1, W - 2)` because `a^(2^(W-2)) == 1 (mod 2^W)` for all odd `a`.
pub fn repeatSquareWord(comptime Word: type, value: Word, count: u64) Word {
    const bits: u64 = @bitSizeOf(Word);
    if ((value & 1) == 0) {
        if (count >= 8 and bits <= 256) return 0;
        var acc = value;
        var step: u64 = 0;
        while (step < count and acc != 0) : (step += 1) acc *%= acc;
        return acc;
    }
    const odd_bound: u64 = if (bits <= 2) 1 else bits - 2;
    if (count >= odd_bound) return 1;
    var acc = value;
    var step: u64 = 0;
    while (step < count and acc != 1) : (step += 1) acc *%= acc;
    return acc;
}

/// Repeated `(DUPn; MUL)^k` for `n >= 2`: computes `(tos * operand^count) mod 2^W`
/// via O(log count) binary exponentiation.
pub fn mulPowWord(comptime Word: type, tos: Word, operand: Word, count: u64) Word {
    var acc = tos;
    var base = operand;
    var exp = count;
    while (exp > 0) : (exp >>= 1) {
        if ((exp & 1) != 0) acc *%= base;
        if (exp > 1) base *%= base;
    }
    return acc;
}

fn toLimbs(word: u256) Limbs {
    return .{ @truncate(word), @truncate(word >> 64), @truncate(word >> 128), @truncate(word >> 192) };
}

fn fromLimbs(limbs: Limbs) u256 {
    return @as(u256, limbs[0]) | (@as(u256, limbs[1]) << 64) | (@as(u256, limbs[2]) << 128) |
        (@as(u256, limbs[3]) << 192);
}

const sample_words = [_]u256{
    0,
    1,
    2,
    0xFFFF_FFFF,
    std.math.maxInt(u64),
    @as(u256, 1) << 64,
    (@as(u256, 1) << 160) - 1,
    @as(u256, 1) << 160,
    @as(u256, 0xdead_beef) << 224,
    @as(u256, 1) << 255,
    std.math.maxInt(u256) - 1,
    std.math.maxInt(u256),
    0x0123456789abcdef_fedcba9876543210_0f1e2d3c4b5a6978_8796a5b4c3d2e1f0,
};

test "maskAddressLimbs keeps exactly the low 160 bits" {
    const mask: u256 = (1 << 160) - 1;
    for (sample_words) |word| {
        try std.testing.expectEqual(word & mask, fromLimbs(maskAddressLimbs(toLimbs(word))));
    }
}

test "shlLimbs, shrLimbs, and sarLimbs equal the 256-bit shifts for every shift below 256" {
    for (sample_words) |word| {
        var shift: u16 = 0;
        while (shift < 256) : (shift += 1) {
            const amount: u8 = @intCast(shift);
            try std.testing.expectEqual(word << amount, fromLimbs(shlLimbs(toLimbs(word), amount)));
            try std.testing.expectEqual(word >> amount, fromLimbs(shrLimbs(toLimbs(word), amount)));
            const signed_expected: u256 = @bitCast(@as(i256, @bitCast(word)) >> amount);
            try std.testing.expectEqual(signed_expected, fromLimbs(sarLimbs(toLimbs(word), amount)));
        }
    }
}

test "eqLimbs and ltLimbs equal the 256-bit comparisons" {
    for (sample_words) |top| {
        for (sample_words) |second| {
            try std.testing.expectEqual(top == second, eqLimbs(toLimbs(top), toLimbs(second)));
            try std.testing.expectEqual(top < second, ltLimbs(toLimbs(top), toLimbs(second)));
            try std.testing.expectEqual(top > second, ltLimbs(toLimbs(second), toLimbs(top)));
        }
    }
}

test "mulAddU64Limbs and mulSubU64Limbs match 256-bit wrapping arithmetic across boundaries" {
    const counts = [_]u64{ 0, 1, 2, 3, 7, 16, 255, 256, 12280, 65535, std.math.maxInt(u32), std.math.maxInt(u64) };
    for (sample_words) |acc| {
        for (sample_words) |x| {
            for (counts) |k| {
                const expected_add = acc +% (x *% @as(u256, k));
                const expected_sub = acc -% (x *% @as(u256, k));
                try std.testing.expectEqual(expected_add, fromLimbs(mulAddU64Limbs(toLimbs(acc), toLimbs(x), k)));
                try std.testing.expectEqual(expected_sub, fromLimbs(mulSubU64Limbs(toLimbs(acc), toLimbs(x), k)));
            }
        }
    }
}

test "repeatSquareWord and mulPowWord match sequential MUL iteration" {
    const small_counts = [_]u64{ 1, 2, 3, 4, 7, 8, 9, 15, 64, 253, 254, 255, 256, 500 };
    for (sample_words) |a| {
        for (small_counts) |k| {
            var seq_sq = a;
            for (0..k) |_| seq_sq *%= seq_sq;
            try std.testing.expectEqual(seq_sq, repeatSquareWord(u256, a, k));
        }
        for (sample_words) |x| {
            for ([_]u64{ 1, 2, 3, 5, 16, 63, 257 }) |k| {
                var seq_mul = a;
                for (0..k) |_| seq_mul *%= x;
                try std.testing.expectEqual(seq_mul, mulPowWord(u256, a, x, k));
            }
        }
    }
}
