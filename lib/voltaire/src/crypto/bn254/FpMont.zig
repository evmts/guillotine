const std = @import("std");
const builtin = @import("builtin");
const curve_parameters = @import("curve_parameters.zig");
const modinv = @import("../secp256k1_modinv.zig");

const use_arm64_asm = builtin.cpu.arch == .aarch64 and
    (builtin.os.tag == .linux or builtin.os.tag == .macos);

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
    if (!@inComptime() and builtin.mode == .small) {
        return addSmall(self, other);
    }
    return addBody(self, other);
}

noinline fn addSmall(self: *const FpMont, other: *const FpMont) FpMont {
    return addBody(self, other);
}

inline fn addBody(self: *const FpMont, other: *const FpMont) FpMont {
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
    if (!@inComptime() and builtin.mode == .small) {
        return subSmall(self, other);
    }
    return subBody(self, other);
}

noinline fn subSmall(self: *const FpMont, other: *const FpMont) FpMont {
    return subBody(self, other);
}

inline fn subBody(self: *const FpMont, other: *const FpMont) FpMont {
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

const MONT_CONSTS: [5]u64 = .{
    FP_MOD_LIMBS[0],
    FP_MOD_LIMBS[1],
    FP_MOD_LIMBS[2],
    FP_MOD_LIMBS[3],
    MINUS_P_INV_MOD_LIMB,
};

fn ciosReduceArm64(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "ldr x14, [x3, #32]\n" ++
        "mul x14, " ++ t0 ++ ", x14\n" ++
        "ldr x13, [x3]\n" ++
        "mul x16, x14, x13\n" ++
        "umulh x17, x14, x13\n" ++
        "adds xzr, " ++ t0 ++ ", x16\n" ++
        "ldr x13, [x3, #8]\n" ++
        "mul x16, x14, x13\n" ++
        "umulh x1, x14, x13\n" ++
        "adcs " ++ t1 ++ ", " ++ t1 ++ ", x16\n" ++
        "ldr x13, [x3, #16]\n" ++
        "mul x16, x14, x13\n" ++
        "umulh x15, x14, x13\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x16\n" ++
        "ldr x13, [x3, #24]\n" ++
        "mul x16, x14, x13\n" ++
        "umulh x13, x14, x13\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x16\n" ++
        "adc " ++ t4 ++ ", " ++ t4 ++ ", xzr\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x17\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x1\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adc " ++ t4 ++ ", " ++ t4 ++ ", x13\n";
}

fn ciosStepArm64(comptime b_off: []const u8, comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "ldr x14, [x2, #" ++ b_off ++ "]\n" ++
        "mul x16, x4, x14\n" ++
        "umulh x17, x4, x14\n" ++
        "adds " ++ t0 ++ ", " ++ t0 ++ ", x16\n" ++
        "mul x16, x5, x14\n" ++
        "umulh x1, x5, x14\n" ++
        "adcs " ++ t1 ++ ", " ++ t1 ++ ", x16\n" ++
        "mul x16, x6, x14\n" ++
        "umulh x15, x6, x14\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x16\n" ++
        "mul x16, x7, x14\n" ++
        "umulh x13, x7, x14\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x16\n" ++
        "adc " ++ t4 ++ ", xzr, xzr\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x17\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x1\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adc " ++ t4 ++ ", " ++ t4 ++ ", x13\n" ++
        ciosReduceArm64(t0, t1, t2, t3, t4);
}

const fp_mont_mul_arm64_asm =
    \\hint #34
    \\ldp x4, x5, [x1]
    \\ldp x6, x7, [x1, #16]
    \\ldr x14, [x2]
    \\mul x8, x4, x14
    \\umulh x9, x4, x14
    \\mul x16, x5, x14
    \\umulh x10, x5, x14
    \\adds x9, x9, x16
    \\mul x16, x6, x14
    \\umulh x11, x6, x14
    \\adcs x10, x10, x16
    \\mul x16, x7, x14
    \\umulh x12, x7, x14
    \\adcs x11, x11, x16
    \\adc x12, x12, xzr
++ "\n" ++ ciosReduceArm64("x8", "x9", "x10", "x11", "x12") ++
    ciosStepArm64("8", "x9", "x10", "x11", "x12", "x8") ++
    ciosStepArm64("16", "x10", "x11", "x12", "x8", "x9") ++
    ciosStepArm64("24", "x11", "x12", "x8", "x9", "x10") ++
    \\ldp x4, x5, [x3]
    \\ldp x6, x7, [x3, #16]
    \\subs x13, x12, x4
    \\sbcs x14, x8, x5
    \\sbcs x15, x9, x6
    \\sbcs x16, x10, x7
    \\csel x12, x13, x12, cs
    \\csel x8, x14, x8, cs
    \\csel x9, x15, x9, cs
    \\csel x10, x16, x10, cs
    \\stp x12, x8, [x0]
    \\stp x9, x10, [x0, #16]
    \\ret
;

fn redcStepArm64(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "ldr x12, [x2, #32]\n" ++
        "mul x12, " ++ t0 ++ ", x12\n" ++
        "ldr x13, [x2]\n" ++
        "mul x14, x12, x13\n" ++
        "umulh x17, x12, x13\n" ++
        "adds xzr, " ++ t0 ++ ", x14\n" ++
        "ldr x13, [x2, #8]\n" ++
        "mul x14, x12, x13\n" ++
        "umulh x1, x12, x13\n" ++
        "adcs " ++ t1 ++ ", " ++ t1 ++ ", x14\n" ++
        "ldr x13, [x2, #16]\n" ++
        "mul x14, x12, x13\n" ++
        "umulh x15, x12, x13\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x14\n" ++
        "ldr x13, [x2, #24]\n" ++
        "mul x14, x12, x13\n" ++
        "umulh x16, x12, x13\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x14\n" ++
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", x3\n" ++
        "adc x3, xzr, xzr\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x17\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x1\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", x16\n" ++
        "adc x3, x3, xzr\n";
}

const fp_mont_redc_wide_arm64_asm =
    \\hint #34
    \\ldp x4, x5, [x1]
    \\ldp x6, x7, [x1, #16]
    \\ldp x8, x9, [x1, #32]
    \\ldp x10, x11, [x1, #48]
    \\mov x3, xzr
++ "\n" ++ redcStepArm64("x4", "x5", "x6", "x7", "x8") ++
    redcStepArm64("x5", "x6", "x7", "x8", "x9") ++
    redcStepArm64("x6", "x7", "x8", "x9", "x10") ++
    redcStepArm64("x7", "x8", "x9", "x10", "x11") ++
    \\ldp x4, x5, [x2]
    \\ldp x6, x7, [x2, #16]
    \\subs x12, x8, x4
    \\sbcs x13, x9, x5
    \\sbcs x14, x10, x6
    \\sbcs x15, x11, x7
    \\csel x8, x12, x8, cs
    \\csel x9, x13, x9, cs
    \\csel x10, x14, x10, cs
    \\csel x11, x15, x11, cs
    \\stp x8, x9, [x0]
    \\stp x10, x11, [x0, #16]
    \\ret
;

fn fpMontMulArm64Impl() callconv(.naked) void {
    asm volatile (fp_mont_mul_arm64_asm);
}

fn fpMontRedcWideArm64Impl() callconv(.naked) void {
    asm volatile (fp_mont_redc_wide_arm64_asm);
}

const MontMulFn = *const fn (*[4]u64, *const [4]u64, *const [4]u64, *const [5]u64) callconv(.c) void;
const MontRedcWideFn = *const fn (*[4]u64, *const [8]u64, *const [5]u64) callconv(.c) void;

inline fn fpMontMulArm64(out: *[4]u64, a: *const [4]u64, b: *const [4]u64) void {
    @as(MontMulFn, @ptrCast(&fpMontMulArm64Impl))(out, a, b, &MONT_CONSTS);
}

inline fn fpMontRedcWideArm64(out: *[4]u64, wide: *const [8]u64) void {
    @as(MontRedcWideFn, @ptrCast(&fpMontRedcWideArm64Impl))(out, wide, &MONT_CONSTS);
}

/// Montgomery multiplication: (a*R) * (b*R) * R^-1 mod p = (a*b*R) mod p.
///
/// Both operands must be below p. 4-limb CIOS (p < 2^254 avoids a fifth limb).
/// Reference: https://eprint.iacr.org/2022/1400 (section 2.3.2).
pub inline fn mul(self: *const FpMont, other: *const FpMont) FpMont {
    if (!@inComptime() and builtin.mode == .small) {
        return mulSmall(self, other);
    }
    return mulBody(self, other);
}

noinline fn mulSmall(self: *const FpMont, other: *const FpMont) FpMont {
    return mulBody(self, other);
}

inline fn mulBody(self: *const FpMont, other: *const FpMont) FpMont {
    if (!@inComptime()) {
        if (comptime use_arm64_asm) {
            const a = toLimbs(self.value);
            const b = toLimbs(other.value);
            var out: Limbs = undefined;
            fpMontMulArm64(&out, &a, &b);
            return FpMont{ .value = fromLimbs(out) };
        }
    }
    const a = toLimbs(self.value);
    const b = toLimbs(other.value);
    var t: Limbs = @splat(0);
    if (comptime builtin.mode == .small) {
        for (0..4) |i| {
            var product: u128 = @as(u128, a[0]) * b[i] + t[0];
            var high: u64 = @truncate(product >> 64);
            const factor: u64 = @as(u64, @truncate(product)) *% MINUS_P_INV_MOD_LIMB;
            var reduced: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + @as(u64, @truncate(product));
            var carry: u64 = @truncate(reduced >> 64);
            for (1..4) |j| {
                product = @as(u128, a[j]) * b[i] + t[j] + high;
                high = @truncate(product >> 64);
                reduced = @as(u128, factor) * FP_MOD_LIMBS[j] + @as(u64, @truncate(product)) + carry;
                carry = @truncate(reduced >> 64);
                t[j - 1] = @truncate(reduced);
            }
            t[3] = high + carry;
        }
    } else {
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
    }
    const c = fromLimbs(t);
    const reduced = @subWithOverflow(c, FP_MOD);
    return FpMont{
        .value = if (reduced[1] == 0) reduced[0] else c,
    };
}

/// The unreduced 512-bit product of two 256-bit integers. Extension fields
/// add and subtract these products and reduce the sums once with `redcWide`.
pub inline fn mulWide(lhs: u256, rhs: u256) u512 {
    if (!@inComptime() and builtin.mode == .small) {
        return mulWideSmall(lhs, rhs);
    }
    return @as(u512, lhs) * rhs;
}

noinline fn mulWideSmall(lhs: u256, rhs: u256) u512 {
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

/// Montgomery reduction of a wide value: returns `wide * 2^-256 mod p`,
/// fully reduced.
///
/// `wide` must be below `p * 2^256`. Uses 4-limb CIOS reduction without `u576`.
pub inline fn redcWide(wide: u512) u256 {
    if (!@inComptime() and builtin.mode == .small) {
        return redcWideSmall(wide);
    }
    return redcWideBody(wide);
}

noinline fn redcWideSmall(wide: u512) u256 {
    return redcWideBody(wide);
}

inline fn redcWideBody(wide: u512) u256 {
    if (!@inComptime()) {
        if (comptime use_arm64_asm) {
            var limbs8: [8]u64 = undefined;
            inline for (0..8) |i| limbs8[i] = @truncate(wide >> (64 * i));
            var out: Limbs = undefined;
            fpMontRedcWideArm64(&out, &limbs8);
            return fromLimbs(out);
        }
    }
    var t: [8]u64 = undefined;
    inline for (0..8) |i| t[i] = @truncate(wide >> (64 * i));
    var carry_top: u64 = 0;
    if (comptime builtin.mode == .small) {
        for (0..4) |i| {
            const factor = t[i] *% MINUS_P_INV_MOD_LIMB;
            const p0: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + t[i];
            var carry: u64 = @truncate(p0 >> 64);
            for (1..4) |j| {
                const prod: u128 = @as(u128, factor) * FP_MOD_LIMBS[j] + t[i + j] + carry;
                t[i + j] = @truncate(prod);
                carry = @truncate(prod >> 64);
            }
            const hi: u128 = @as(u128, t[i + 4]) + carry + carry_top;
            t[i + 4] = @truncate(hi);
            carry_top = @truncate(hi >> 64);
        }
    } else {
        inline for (0..4) |i| {
            const factor = t[i] *% MINUS_P_INV_MOD_LIMB;
            const p0: u128 = @as(u128, factor) * FP_MOD_LIMBS[0] + t[i];
            var carry: u64 = @truncate(p0 >> 64);
            inline for (1..4) |j| {
                const prod: u128 = @as(u128, factor) * FP_MOD_LIMBS[j] + t[i + j] + carry;
                t[i + j] = @truncate(prod);
                carry = @truncate(prod >> 64);
            }
            const hi: u128 = @as(u128, t[i + 4]) + carry + carry_top;
            t[i + 4] = @truncate(hi);
            carry_top = @truncate(hi >> 64);
        }
    }
    const quotient = fromLimbs(.{ t[4], t[5], t[6], t[7] });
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

/// Modular inverse in Montgomery form via Bernstein-Yang safegcd:
/// `(aR)^-1 mod p = a^-1 * R^-1 mod p`, then Montgomery-multiplied by `R^3 mod p`
/// to yield `a^-1 * R mod p`.
pub fn inv(self: *const FpMont) !FpMont {
    if (self.value == 0) return error.DivisionByZero;
    const inv_val = modinv.inverse(self.value, FP_MOD) orelse return error.DivisionByZero;
    return (FpMont{ .value = inv_val }).mul(&FpMont{ .value = curve_parameters.MONTGOMERY_R3_MOD_P });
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

test "FpMont.mul and reduceWide match scalar reference on edge limbs and random inputs" {
    const edge_vals = [_]u256{
        0,
        1,
        2,
        FP_MOD - 1,
        FP_MOD - 2,
        curve_parameters.MONTGOMERY_R_MOD_P,
        curve_parameters.MONTGOMERY_R_MOD_P - 1,
        0x0000_0000_0000_0000_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff,
        0x3064_4e72_e131_a029_0000_0000_0000_0000_ffff_ffff_ffff_ffff_0000_0000_0000_0000,
        0x2fff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff_ffff,
    };
    const r_inv: u512 = comptime blk: {
        // R * R^-1 = 1 mod p; use Fermat inverse (2^256)^(p-2) mod p.
        var base: u512 = (@as(u512, 1) << 256) % FP_MOD;
        var exp: u256 = FP_MOD - 2;
        var acc: u512 = 1;
        while (exp != 0) : (exp >>= 1) {
            if ((exp & 1) != 0) acc = (acc * base) % FP_MOD;
            base = (base * base) % FP_MOD;
        }
        break :blk acc;
    };
    for (edge_vals) |a_val| {
        const a = FpMont{ .value = a_val % FP_MOD };
        for (edge_vals) |b_val| {
            const b = FpMont{ .value = b_val % FP_MOD };
            const wide: u512 = @as(u512, a.value) * b.value;
            const expected: u256 = @truncate(((wide % FP_MOD) * r_inv) % FP_MOD);
            try std.testing.expectEqual(expected, a.mul(&b).value);
            try std.testing.expectEqual(expected, redcWide(wide));
        }
    }
    var prng = std.Random.DefaultPrng.init(0x5eed_0005);
    const random = prng.random();
    for (0..512) |_| {
        const a = FpMont{ .value = random.int(u256) % FP_MOD };
        const b = FpMont{ .value = random.int(u256) % FP_MOD };
        const wide: u512 = @as(u512, a.value) * b.value;
        const expected: u256 = @truncate(((wide % FP_MOD) * r_inv) % FP_MOD);
        try std.testing.expectEqual(expected, a.mul(&b).value);
        try std.testing.expectEqual(expected, redcWide(wide));
    }
}
