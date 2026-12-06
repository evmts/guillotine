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
