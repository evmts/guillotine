const std = @import("std");
const curve_parameters = @import("curve_parameters.zig");

//
// Base field: F_p where p is the BN254 prime modulus
// We use Montgomery representation: elements are stored as a*R mod p where R = 2^256
//

pub const FpMont = @This();

value: u256,

pub const ZERO = FpMont{ .value = 0 };
pub const ONE = FpMont{ .value = curve_parameters.MONTGOMERY_R_MOD_P };
pub const FP_MOD = curve_parameters.FP_MOD;

/// Initialize a new FpMont element from a standard integer value
/// This converts the value to Montgomery form by multiplying by R^2 mod p
/// using Montgomery multiplication
pub fn init(value: u256) FpMont {
    const value_mod_p = value % curve_parameters.FP_MOD;

    const a = FpMont{
        .value = value_mod_p,
    };

    return a.mul(&FpMont{ .value = curve_parameters.MONTGOMERY_R2_MOD_P });
}

/// Initialize from a canonical integer encoding.
/// EIP-196/197 require every coordinate to satisfy `value < p`; unlike `init`,
/// this never reduces and returns `error.InvalidFieldElement` for `value >= p`.
pub fn initCanonical(value: u256) error{InvalidFieldElement}!FpMont {
    if (value >= curve_parameters.FP_MOD) return error.InvalidFieldElement;
    return FpMont.init(value);
}

pub fn toStandardRepresentation(self: *const FpMont) u256 {
    return redc(self.value);
}

/// Montgomery REDC algorithm
/// Reference: https://en.wikipedia.org/wiki/Montgomery_modular_multiplication
/// This is used to convert from Montgomery to standard representation
pub fn redc(T: u256) u256 {
    const a = T *% curve_parameters.MONTGOMERY_MINUS_P_INV_MOD_R;

    const u = T + (@as(u512, a) * @as(u512, FP_MOD));
    const u_div_R: u256 = @truncate(u >> 256); // upper 256 bits

    return if (u_div_R >= curve_parameters.FP_MOD) u_div_R - curve_parameters.FP_MOD else u_div_R;
}

pub fn add(self: *const FpMont, other: *const FpMont) FpMont {
    const sum = self.value +% other.value;
    const reduced = @subWithOverflow(sum, FP_MOD);
    return FpMont{
        .value = if (reduced[1] == 0) reduced[0] else sum,
    };
}

pub fn double(self: *const FpMont) FpMont {
    return self.add(self);
}

pub fn addAssign(self: *FpMont, other: *const FpMont) void {
    self.* = self.add(other);
}

pub fn neg(self: *const FpMont) FpMont {
    return ZERO.sub(self);
}

pub fn negAssign(self: *FpMont) void {
    self.* = self.neg();
}

pub fn sub(self: *const FpMont, other: *const FpMont) FpMont {
    const difference = @subWithOverflow(self.value, other.value);
    const mask: u256 = @bitCast(-@as(i256, difference[1]));
    return FpMont{
        .value = difference[0] +% (FP_MOD & mask),
    };
}

pub fn subAssign(self: *FpMont, other: *const FpMont) void {
    self.* = self.sub(other);
}

/// Largest multiple of p not above `top * 2^252`, for every `top` that the
/// top bits of a value below 10p can take. Stored modulo 2^256.
const SMALL_MULTIPLE_TABLE: [31]u256 = blk: {
    var table: [31]u256 = undefined;
    for (&table, 0..) |*entry, top| {
        const quotient = (@as(u512, top) << 252) / FP_MOD;
        entry.* = @truncate(quotient * FP_MOD);
    }
    break :blk table;
};

/// Reduces a value below 10p to its canonical residue.
///
/// The table subtracts a multiple of p chosen from the bits above 2^252.
/// That multiple is at most `wide`, and `wide` exceeds it by less than
/// p + 2^252 < 2p, so one conditional subtraction finishes. The difference
/// fits 256 bits, so the subtraction is done modulo 2^256.
pub fn reduceSmallMultiple(wide: u320) FpMont {
    const top: usize = @as(u8, @truncate(wide >> 252));
    const partial = @as(u256, @truncate(wide)) -% SMALL_MULTIPLE_TABLE[@min(top, SMALL_MULTIPLE_TABLE.len - 1)];
    const reduced = @subWithOverflow(partial, FP_MOD);
    return FpMont{ .value = if (reduced[1] == 0) reduced[0] else partial };
}

const Limbs = [4]u64;

fn toLimbs(value: u256) Limbs {
    return .{ @truncate(value), @truncate(value >> 64), @truncate(value >> 128), @truncate(value >> 192) };
}

fn fromLimbs(limbs: Limbs) u256 {
    return @as(u256, limbs[0]) | @as(u256, limbs[1]) << 64 | @as(u256, limbs[2]) << 128 | @as(u256, limbs[3]) << 192;
}

const FP_MOD_LIMBS: Limbs = toLimbs(FP_MOD);

/// `-p^-1 mod 2^64`, the per-limb Montgomery factor.
const MINUS_P_INV_MOD_LIMB: u64 = @truncate(curve_parameters.MONTGOMERY_MINUS_P_INV_MOD_R);

/// Montgomery multiplication: (a*R) * (b*R) * R^-1 mod p = (a*b*R) mod p.
///
/// Both operands must be below p. This is the coarsely integrated operand
/// scanning (CIOS) form on four 64-bit limbs. It multiplies by one limb of
/// `other` and reduces by one limb per round. Because p is below 2^254, each
/// round's two carries sum without overflowing a limb, so no fifth limb is kept.
/// Reference: https://eprint.iacr.org/2022/1400 (section 2.3.2).
pub inline fn mul(self: *const FpMont, other: *const FpMont) FpMont {
    const a = toLimbs(self.value);
    const b = toLimbs(other.value);
    var t: Limbs = @splat(0);
    inline for (0..4) |i| {
        var product: u128 = @as(u128, a[0]) * b[i] + t[0];
        var high: u64 = @truncate(product >> 64);
        const factor: u64 = @as(u64, @truncate(product)) *% MINUS_P_INV_MOD_LIMB;
        var reduced: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + @as(u64, @truncate(product));
        var carry: u64 = @truncate(reduced >> 64);
        inline for (1..4) |j| {
            product = @as(u128, a[j]) * b[i] + t[j] + high;
            high = @truncate(product >> 64);
            reduced = @as(u128, factor) * FP_MOD_LIMBS[j] + @as(u64, @truncate(product)) + carry;
            carry = @truncate(reduced >> 64);
            t[j - 1] = @truncate(reduced);
        }
        t[3] = high + carry;
    }
    const c = fromLimbs(t);
    const reduced = @subWithOverflow(c, FP_MOD);
    return FpMont{
        .value = if (reduced[1] == 0) reduced[0] else c,
    };
}

/// The unreduced 512-bit product of two 256-bit integers. Extension fields
/// add and subtract these products and reduce the sums once with `redcWide`.
pub fn mulWide(lhs: u256, rhs: u256) u512 {
    return @as(u512, lhs) * rhs;
}

/// `p * 2^256`. Adding it to a wide value leaves `redcWide` unchanged modulo p.
pub const FP_MOD_WIDE: u512 = @as(u512, FP_MOD) << 256;

/// `lhs - rhs` for wide products, kept non-negative by adding `p * 2^256`
/// when the difference borrows. With `lhs` and `rhs` below `p * 2^256` the
/// result is below `p * 2^256` and congruent to the difference modulo p.
pub fn subWide(lhs: u512, rhs: u512) u512 {
    const difference = @subWithOverflow(lhs, rhs);
    const mask: u512 = @bitCast(-@as(i512, difference[1]));
    return difference[0] +% (FP_MOD_WIDE & mask);
}

fn mulHigh(lhs: u64, rhs: u64) u64 {
    return @truncate((@as(u128, lhs) * rhs) >> 64);
}

/// `p * digit` as a 320-bit integer. The four low and the four high product
/// halves form two rows, so their sum is a single carry chain.
fn modulusTimes(digit: u64) u320 {
    const p = FP_MOD_LIMBS;
    const low = fromLimbs(.{ p[0] *% digit, p[1] *% digit, p[2] *% digit, p[3] *% digit });
    const high = fromLimbs(.{ mulHigh(p[0], digit), mulHigh(p[1], digit), mulHigh(p[2], digit), mulHigh(p[3], digit) });
    return @as(u320, low) +% (@as(u320, high) << 64);
}

/// One Montgomery round: adds the multiple of p that clears the low limb,
/// then drops that limb.
fn redcRound(wide: u576) u576 {
    const factor = @as(u64, @truncate(wide)) *% MINUS_P_INV_MOD_LIMB;
    return (wide +% modulusTimes(factor)) >> 64;
}

/// Montgomery reduction of a wide value: returns `wide * 2^-256 mod p`,
/// fully reduced.
///
/// `wide` must be below `p * 2^256`. Four rounds add less than `p * 2^256`
/// in total, so the quotient is below 2p and one subtraction of p finishes.
pub inline fn redcWide(wide: u512) u256 {
    const quotient: u256 = @truncate(redcRound(redcRound(redcRound(redcRound(wide)))));
    const reduced = @subWithOverflow(quotient, FP_MOD);
    return if (reduced[1] == 0) reduced[0] else quotient;
}

pub fn mulAssign(self: *FpMont, other: *const FpMont) void {
    self.* = self.mul(other);
}

pub fn div(self: *const FpMont, other: *const FpMont) !FpMont {
    var inverse = try other.inv();
    return self.mul(&inverse);
}

pub fn divAssign(self: *FpMont, other: *const FpMont) !void {
    self.* = try self.div(other);
}

// we use double and add to multiply by a small integer, this is faster than Montgomery multiplication for very small hamming weights
pub fn mulBySmallInt(self: *const FpMont, other: u8) FpMont {
    var result = ZERO;
    var base = self.*;
    var exp = other;
    while (exp > 0) : (exp >>= 1) {
        if (exp & 1 == 1) {
            result.addAssign(&base);
        }
        base.addAssign(&base);
    }
    return result;
}

pub fn mulBySmallIntAssign(self: *FpMont, other: u8) void {
    self.* = self.mulBySmallInt(other);
}

pub fn square(self: *const FpMont) FpMont {
    return self.mul(self);
}

pub fn squareAssign(self: *FpMont) void {
    self.* = self.square();
}

// we get (aR)^(-1) mod P = a^-1 * R^-1 mod P with extended euclidean algorithm
// the we use montgomery multiplication by precomputed R^3 mod P to get a^-1 * R mod P
pub fn inv(self: *const FpMont) !FpMont {
    if (self.value == 0) {
        return error.DivisionByZero;
    }

    var old_r: u256 = self.value;
    var r: u256 = curve_parameters.FP_MOD;
    var old_s: u256 = 1;
    var s: u256 = 0;
    var old_t: u256 = 0;
    var t: u256 = 1;
    var i: u256 = 0;
    while (r != 0) {
        const quotient: u256 = old_r / r;

        // Update remainders: (old_r, r) := (r, old_r - quotient * r)
        const temp_r = r;
        r = old_r -% (quotient *% r);
        old_r = temp_r;

        // Update s coefficients: (old_s, s) := (s, old_s - quotient * s)
        const temp_s = s;
        s = old_s -% (quotient *% s);
        old_s = temp_s;

        // Update t coefficients: (old_t, t) := (t, old_t - quotient * t)
        const temp_t = t;
        t = old_t -% (quotient *% t);
        old_t = temp_t;
        i += 1;
    }
    const first_bit = old_s & (1 << 255);
    const x = FpMont{
        .value = if (first_bit == 0) old_s else old_s +% curve_parameters.FP_MOD,
    };

    return x.mul(&FpMont{ .value = curve_parameters.MONTGOMERY_R3_MOD_P });
}

pub fn invAssign(self: *FpMont) !void {
    self.* = try self.inv();
}

pub fn pow(self: *const FpMont, exponent: u256) FpMont {
    var result = ONE;
    var base = self.*;
    var exp = exponent;
    while (exp > 0) : (exp >>= 1) {
        if (exp & 1 == 1) {
            result.mulAssign(&base);
        }
        base.mulAssign(&base);
    }
    return result;
}

pub fn powAssign(self: *FpMont, exponent: u256) void {
    self.* = self.pow(exponent);
}

pub fn equal(self: *const FpMont, other: *const FpMont) bool {
    return self.value == other.value;
}

// ============================================================================
// TESTS - Adapted from Fp.zig for Montgomery form
// ============================================================================

test "FpMont.init basic initialization" {
    const a = FpMont.init(123);
    const result = a.toStandardRepresentation();
    try std.testing.expect(result == 123);
}

test "FpMont.init with modular reduction" {
    const a = FpMont.init(curve_parameters.FP_MOD + 5);
    const result = a.toStandardRepresentation();
    try std.testing.expect(result == 5);
}

test "FpMont.initCanonical accepts values below p" {
    const zero = try FpMont.initCanonical(0);
    try std.testing.expect(zero.equal(&FpMont.ZERO));
    const top = try FpMont.initCanonical(curve_parameters.FP_MOD - 1);
    try std.testing.expectEqual(curve_parameters.FP_MOD - 1, top.toStandardRepresentation());
}

test "FpMont.initCanonical rejects p and above" {
    try std.testing.expectError(error.InvalidFieldElement, FpMont.initCanonical(curve_parameters.FP_MOD));
    try std.testing.expectError(error.InvalidFieldElement, FpMont.initCanonical(curve_parameters.FP_MOD + 1));
    try std.testing.expectError(error.InvalidFieldElement, FpMont.initCanonical(std.math.maxInt(u256)));
}

test "FpMont.add basic addition" {
    const a = FpMont.init(10);
    const b = FpMont.init(20);
    const result = a.add(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 30);
}

test "FpMont.add with modular reduction" {
    const a = FpMont.init(curve_parameters.FP_MOD - 1);
    const b = FpMont.init(5);
    const result = a.add(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 4);
}

test "FpMont.add with zero" {
    const a = FpMont.init(100);
    const b = FpMont.init(0);
    const result = a.add(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 100);
}

test "FpMont.add resulting in modulus" {
    const a = FpMont.init(curve_parameters.FP_MOD - 10);
    const b = FpMont.init(10);
    const result = a.add(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 0);
}

test "FpMont.neg basic negation" {
    const a = FpMont.init(100);
    const result = a.neg();
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == curve_parameters.FP_MOD - 100);
}

test "FpMont.neg of zero" {
    const a = FpMont.init(0);
    const result = a.neg();
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 0);
}

test "FpMont.neg of maximum value" {
    const a = FpMont.init(curve_parameters.FP_MOD - 1);
    const result = a.neg();
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 1);
}

test "FpMont.sub basic subtraction" {
    const a = FpMont.init(50);
    const b = FpMont.init(20);
    const result = a.sub(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 30);
}

test "FpMont.sub with underflow" {
    const a = FpMont.init(10);
    const b = FpMont.init(20);
    const result = a.sub(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == curve_parameters.FP_MOD - 10);
}

test "FpMont.sub with zero" {
    const a = FpMont.init(100);
    const b = FpMont.init(0);
    const result = a.sub(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 100);
}

test "FpMont.sub from zero" {
    const a = FpMont.init(0);
    const b = FpMont.init(25);
    const result = a.sub(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == curve_parameters.FP_MOD - 25);
}

test "FpMont.mul basic multiplication" {
    const a = FpMont.init(6);
    const b = FpMont.init(5);
    const result = a.mul(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 30);
}

test "FpMont.mul with zero" {
    const a = FpMont.init(100);
    const b = FpMont.init(0);
    const result = a.mul(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 0);
}

test "FpMont.mul with one" {
    const a = FpMont.init(123);
    const b = FpMont.init(1);
    const result = a.mul(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 123);
}

test "FpMont.mul with modular reduction" {
    const a = FpMont.init(curve_parameters.FP_MOD - 1);
    const b = FpMont.init(2);
    const result = a.mul(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == curve_parameters.FP_MOD - 2);
}

test "FpMont.mul large values" {
    const a = FpMont.init(0x1000000000000000000000000000000000000000000000000000000000000000);
    const b = FpMont.init(0x2000000000000000000000000000000000000000000000000000000000000000);
    const result = a.mul(&b);
    const result_std = result.toStandardRepresentation();
    // This will test the modular reduction behavior with large numbers
    try std.testing.expect(result_std < curve_parameters.FP_MOD);
}

test "FpMont.mulBySmallInt basic multiplication" {
    const a = FpMont.init(2);
    const result = a.mulBySmallInt(3);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 6);
}

test "FpMont.square basic squaring" {
    const a = FpMont.init(7);
    const result = a.square();
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 49);
}

test "FpMont.pow basic power" {
    const a = FpMont.init(2);
    const result = a.pow(3);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 8);
}

test "FpMont.pow to power of zero" {
    const a = FpMont.init(123);
    const result = a.pow(0);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 1);
}

test "FpMont.pow to power of one" {
    const a = FpMont.init(456);
    const result = a.pow(1);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 456);
}

test "FpMont.pow with base zero" {
    const a = FpMont.init(0);
    const result = a.pow(5);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 0);
}

test "FpMont.pow with base one" {
    const a = FpMont.init(1);
    const result = a.pow(100);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 1);
}

test "FpMont.pow large exponent" {
    const a = FpMont.init(3);
    const result = a.pow(10);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 59049);
}

test "FpMont.pow with modular reduction" {
    const a = FpMont.init(curve_parameters.FP_MOD - 1);
    const result = a.pow(2);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 1);
}

test "FpMont.inv basic inverse" {
    const a = FpMont.init(2);
    const a_inv = try a.inv();
    const product = a.mul(&a_inv);
    const product_std = product.toStandardRepresentation();
    try std.testing.expect(product_std == 1);
}

test "FpMont.inv of one" {
    const a = FpMont.init(1);
    const result = try a.inv();
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 1);
}

test "FpMont.inv double inverse" {
    const a = FpMont.init(17);
    const a_inv = try a.inv();
    const a_double_inv = try a_inv.inv();
    const a_std = a.toStandardRepresentation();
    const a_double_inv_std = a_double_inv.toStandardRepresentation();
    try std.testing.expect(a_double_inv_std == a_std);
}

test "FpMont.inv with known value" {
    const a = FpMont.init(3);
    const a_inv = try a.inv();
    const product = a.mul(&a_inv);
    const product_std = product.toStandardRepresentation();
    try std.testing.expect(product_std == 1);
}

test "FpMont.inv large value" {
    const a = FpMont.init(12345678);
    const a_inv = try a.inv();
    const product = a.mul(&a_inv);
    const product_std = product.toStandardRepresentation();
    try std.testing.expect(product_std == 1);
}

test "FpMont.inv division by zero" {
    const a = FpMont.init(0);
    try std.testing.expectError(error.DivisionByZero, a.inv());
}

test "FpMont.equal basic equality" {
    const a = FpMont.init(123);
    const b = FpMont.init(123);
    try std.testing.expect(a.equal(&b));
}

test "FpMont.equal different values" {
    const a = FpMont.init(123);
    const b = FpMont.init(456);
    try std.testing.expect(!a.equal(&b));
}

test "FpMont.mul near modulus boundary" {
    const a = FpMont.init(curve_parameters.FP_MOD - 1);
    const b = FpMont.init(curve_parameters.FP_MOD - 1);
    const result = a.mul(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == 1);
}

test "FpMont.mul maximum values causing overflow" {
    const a = FpMont.init(0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF);
    const b = FpMont.init(0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF);
    const result = a.mul(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std < curve_parameters.FP_MOD);
}

test "FpMont.mul distributive property" {
    const a = FpMont.init(123);
    const b = FpMont.init(456);
    const c = FpMont.init(789);
    const left = a.mul(&b.add(&c));
    const right = a.mul(&b).add(&a.mul(&c));
    const left_std = left.toStandardRepresentation();
    const right_std = right.toStandardRepresentation();
    try std.testing.expect(left_std == right_std);
}

test "FpMont.mul associative property" {
    const a = FpMont.init(123);
    const b = FpMont.init(456);
    const c = FpMont.init(789);
    const left = a.mul(&b).mul(&c);
    const right = a.mul(&b.mul(&c));
    const left_std = left.toStandardRepresentation();
    const right_std = right.toStandardRepresentation();
    try std.testing.expect(left_std == right_std);
}

test "FpMont.add modular wraparound edge case" {
    const a = FpMont.init(curve_parameters.FP_MOD - 1);
    const b = FpMont.init(curve_parameters.FP_MOD - 1);
    const result = a.add(&b);
    const result_std = result.toStandardRepresentation();
    try std.testing.expect(result_std == curve_parameters.FP_MOD - 2);
}

test "FpMont.pow edge case with large exponent" {
    const a = FpMont.init(2);
    const result = a.pow(256);
    const result_std = result.toStandardRepresentation();
    // 2^256 mod FP_MOD should be computed correctly
    try std.testing.expect(result_std < curve_parameters.FP_MOD);
}

test "FpMont.inv mathematical property a * a^-1 = 1" {
    const values = [_]u256{ 2, 3, 7, 11, 13, 17, 65537, curve_parameters.FP_MOD - 1 };
    for (values) |val| {
        const a = FpMont.init(val);
        const a_inv = try a.inv();
        const product = a.mul(&a_inv);
        const product_std = product.toStandardRepresentation();
        try std.testing.expect(product_std == 1);
    }
}

// Additional tests for methods that exist in FpMont but not in Fp

test "FpMont.addAssign basic assignment" {
    var a = FpMont.init(10);
    const b = FpMont.init(20);
    a.addAssign(&b);
    const result_std = a.toStandardRepresentation();
    try std.testing.expect(result_std == 30);
}

test "FpMont.subAssign basic assignment" {
    var a = FpMont.init(50);
    const b = FpMont.init(20);
    a.subAssign(&b);
    const result_std = a.toStandardRepresentation();
    try std.testing.expect(result_std == 30);
}

test "FpMont.mulAssign basic assignment" {
    var a = FpMont.init(6);
    const b = FpMont.init(5);
    a.mulAssign(&b);
    const result_std = a.toStandardRepresentation();
    try std.testing.expect(result_std == 30);
}

test "FpMont.mulBySmallIntAssign basic assignment" {
    var a = FpMont.init(2);
    a.mulBySmallIntAssign(3);
    const result_std = a.toStandardRepresentation();
    try std.testing.expect(result_std == 6);
}

test "FpMont.squareAssign basic assignment" {
    var a = FpMont.init(7);
    a.squareAssign();
    const result_std = a.toStandardRepresentation();
    try std.testing.expect(result_std == 49);
}

test "FpMont.powAssign basic assignment" {
    var a = FpMont.init(2);
    a.powAssign(3);
    const result_std = a.toStandardRepresentation();
    try std.testing.expect(result_std == 8);
}

test "FpMont.negAssign basic assignment" {
    var a = FpMont.init(100);
    a.negAssign();
    const result_std = a.toStandardRepresentation();
    try std.testing.expect(result_std == curve_parameters.FP_MOD - 100);
}

// Test Montgomery representation consistency
test "FpMont.toStandardRepresentation round trip" {
    const values = [_]u256{ 0, 1, 2, 123, 456, 789, curve_parameters.FP_MOD - 1 };
    for (values) |val| {
        const mont = FpMont.init(val);
        const back_to_std = mont.toStandardRepresentation();
        try std.testing.expect(back_to_std == val);
    }
}

test "FpMont.mul matches the wide-integer Montgomery definition" {
    var prng = std.Random.DefaultPrng.init(0xb254);
    const random = prng.random();
    for (0..20000) |round| {
        var a = random.int(u256) % FP_MOD;
        var b = random.int(u256) % FP_MOD;
        // The extremes of the operand range.
        if (round < 9) {
            const edges = [_]u256{ 0, 1, FP_MOD - 1 };
            a = edges[round / 3];
            b = edges[round % 3];
        }
        if (round == 9) a = fromLimbs(.{ std.math.maxInt(u64), 0, std.math.maxInt(u64), FP_MOD_LIMBS[3] - 1 });

        const ab: u512 = @as(u512, a) * @as(u512, b);
        const k = @as(u256, @truncate(ab)) *% curve_parameters.MONTGOMERY_MINUS_P_INV_MOD_R;
        const c: u256 = @truncate((ab + @as(u512, k) * @as(u512, FP_MOD)) >> 256);
        const expected = if (c >= FP_MOD) c - FP_MOD else c;

        const actual = (FpMont{ .value = a }).mul(&FpMont{ .value = b });
        try std.testing.expectEqual(expected, actual.value);
    }
}

test "FpMont add, sub and neg match wide-integer modular arithmetic" {
    var prng = std.Random.DefaultPrng.init(0xb255);
    const random = prng.random();
    for (0..5000) |round| {
        var a = FpMont{ .value = random.int(u256) % FP_MOD };
        var b = FpMont{ .value = random.int(u256) % FP_MOD };
        if (round == 0) a.value = 0;
        if (round == 1) b.value = 0;
        if (round == 2) b.value = a.value;
        if (round == 3) a.value = FP_MOD - 1;
        if (round == 4) b.value = FP_MOD - 1;
        if (round == 5) b.value = FP_MOD - a.value;

        const wide_a: u512 = a.value;
        const wide_b: u512 = b.value;
        try std.testing.expectEqual(@as(u256, @intCast((wide_a + wide_b) % FP_MOD)), a.add(&b).value);
        try std.testing.expectEqual(@as(u256, @intCast((wide_a + FP_MOD - wide_b) % FP_MOD)), a.sub(&b).value);
        try std.testing.expectEqual(@as(u256, @intCast((FP_MOD - wide_a) % FP_MOD)), a.neg().value);
        try std.testing.expectEqual(@as(u256, @intCast((wide_a * 2) % FP_MOD)), a.double().value);
    }
}

test "FpMont.redcWide divides by 2^256 modulo p up to the input bound" {
    const bound = FP_MOD_WIDE;
    const top = FP_MOD - 1;
    var prng = std.Random.DefaultPrng.init(0x5eed_0001);
    const random = prng.random();
    var samples: [1024 + 9]u512 = undefined;
    samples[0..9].* = .{
        0,
        1,
        FP_MOD,
        bound - 1,
        bound - FP_MOD,
        @as(u512, top) * top,
        2 * @as(u512, top) * top,
        4 * @as(u512, top) * top,
        @as(u512, std.math.maxInt(u256)),
    };
    for (samples[9..]) |*sample| sample.* = random.int(u512) % bound;
    for (samples) |wide| {
        const reduced = redcWide(wide);
        try std.testing.expect(reduced < FP_MOD);
        try std.testing.expectEqual(wide % FP_MOD, (@as(u512, reduced) << 256) % FP_MOD);
    }
}

test "FpMont.mul matches wide integer multiplication at the operand bounds" {
    const edges = [_]u256{ 0, 1, 2, FP_MOD - 2, FP_MOD - 1, ONE.value, FP_MOD >> 1, std.math.maxInt(u64), 1 << 192 };
    for (edges) |lhs| {
        for (edges) |rhs| {
            const product = (FpMont{ .value = lhs }).mul(&FpMont{ .value = rhs });
            try std.testing.expect(product.value < FP_MOD);
            const expected = @as(u512, lhs) * rhs % FP_MOD;
            try std.testing.expectEqual(expected, (@as(u512, product.value) << 256) % FP_MOD);
        }
    }
    var prng = std.Random.DefaultPrng.init(0x5eed_0002);
    const random = prng.random();
    for (0..2048) |_| {
        const lhs = random.int(u256) % FP_MOD;
        const rhs = random.int(u256) % FP_MOD;
        const product = (FpMont{ .value = lhs }).mul(&FpMont{ .value = rhs });
        try std.testing.expect(product.value < FP_MOD);
        try std.testing.expectEqual(@as(u512, lhs) * rhs % FP_MOD, (@as(u512, product.value) << 256) % FP_MOD);
    }
}

test "FpMont.subWide stays below p * 2^256 and matches modular subtraction" {
    const top = FP_MOD - 1;
    const square_wide = @as(u512, top) * top;
    const edges = [_]u512{ 0, 1, FP_MOD, square_wide, square_wide - 1, 2 * square_wide, FP_MOD_WIDE - 1, @as(u512, 1) << 256 };
    for (edges) |lhs| {
        for (edges) |rhs| {
            const difference = subWide(lhs, rhs);
            try std.testing.expect(difference < FP_MOD_WIDE);
            const expected = (lhs % FP_MOD + FP_MOD - rhs % FP_MOD) % FP_MOD;
            try std.testing.expectEqual(expected, difference % FP_MOD);
        }
    }
    var prng = std.Random.DefaultPrng.init(0x5eed_0003);
    const random = prng.random();
    for (0..2048) |_| {
        const lhs = random.int(u512) % FP_MOD_WIDE;
        const rhs = random.int(u512) % FP_MOD_WIDE;
        const difference = subWide(lhs, rhs);
        try std.testing.expect(difference < FP_MOD_WIDE);
        try std.testing.expectEqual((lhs % FP_MOD + FP_MOD - rhs % FP_MOD) % FP_MOD, difference % FP_MOD);
    }
}

test "FpMont.reduceSmallMultiple reduces every value class below 10p" {
    const limit = 10 * @as(u320, FP_MOD);
    // Around every multiple of p.
    for (0..10) |multiple| {
        const base = @as(u320, multiple) * FP_MOD;
        const offsets = [_]u320{ 0, 1, 2, FP_MOD >> 1, FP_MOD - 2, FP_MOD - 1 };
        for (offsets) |offset| {
            const wide = base + offset;
            try std.testing.expectEqual(@as(u256, @truncate(wide % FP_MOD)), reduceSmallMultiple(wide).value);
        }
    }
    // Around every table boundary top * 2^252.
    for (1..SMALL_MULTIPLE_TABLE.len) |top| {
        const boundary = @as(u320, top) << 252;
        const candidates = [_]u320{ boundary - 1, boundary, boundary + 1, boundary + (@as(u320, 1) << 252) - 1 };
        for (candidates) |wide| {
            if (wide >= limit) continue;
            try std.testing.expectEqual(@as(u256, @truncate(wide % FP_MOD)), reduceSmallMultiple(wide).value);
        }
    }
    try std.testing.expectEqual(@as(u256, @truncate((limit - 1) % FP_MOD)), reduceSmallMultiple(limit - 1).value);
    var prng = std.Random.DefaultPrng.init(0x5eed_0004);
    const random = prng.random();
    for (0..4096) |_| {
        const wide = random.int(u320) % limit;
        try std.testing.expectEqual(@as(u256, @truncate(wide % FP_MOD)), reduceSmallMultiple(wide).value);
    }
}
