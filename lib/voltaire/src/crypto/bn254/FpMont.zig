const std = @import("std");
const builtin = @import("builtin");
const curve_parameters = @import("curve_parameters.zig");
const modinv = @import("../secp256k1_modinv.zig");

const use_arm64_asm = builtin.cpu.arch == .aarch64 and
    (builtin.os.tag == .linux or builtin.os.tag == .macos);

pub const use_x86_adx_asm = builtin.cpu.arch == .x86_64 and
    (builtin.os.tag == .linux or builtin.os.tag == .macos) and
    std.Target.x86.featureSetHasAll(builtin.cpu.features, .{ .adx, .bmi2 });

comptime {
    if (use_x86_adx_asm or use_arm64_asm) {
        if (@sizeOf(u256) != 32 or @alignOf(u256) < @alignOf([4]u64) or builtin.cpu.arch.endian() != .little) {
            @compileError("BN254 asm kernels require 32-byte little-endian u256 aligned to >= 8 bytes");
        }
    }
}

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
    if (value == 0) return ZERO;
    return (FpMont{ .value = value }).mul(&FpMont{ .value = curve_parameters.MONTGOMERY_R2_MOD_P });
}

pub fn toStandardRepresentation(self: *const FpMont) u256 {
    return redc(self.value);
}

/// Montgomery REDC algorithm
/// Reference: https://en.wikipedia.org/wiki/Montgomery_modular_multiplication
/// This is used to convert from Montgomery to standard representation
pub fn redc(T: u256) u256 {
    if (!@inComptime() and comptime (use_arm64_asm or use_x86_adx_asm)) {
        return redcWide(@as(u512, T));
    }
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

fn ciosReducePinnedArm64(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "mul x14, " ++ t0 ++ ", x23\n" ++
        "mul x16, x14, x19\n" ++
        "umulh x17, x14, x19\n" ++
        "adds xzr, " ++ t0 ++ ", x16\n" ++
        "mul x16, x14, x20\n" ++
        "umulh x1, x14, x20\n" ++
        "adcs " ++ t1 ++ ", " ++ t1 ++ ", x16\n" ++
        "mul x16, x14, x21\n" ++
        "umulh x15, x14, x21\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x16\n" ++
        "mul x16, x14, x22\n" ++
        "umulh x13, x14, x22\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x16\n" ++
        "adc " ++ t4 ++ ", " ++ t4 ++ ", xzr\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x17\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x1\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adc " ++ t4 ++ ", " ++ t4 ++ ", x13\n";
}

fn ciosStepPinnedArm64(comptime b_off: []const u8, comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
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
        ciosReducePinnedArm64(t0, t1, t2, t3, t4);
}

fn ciosCorePinnedArm64(comptime off0: []const u8, comptime off1: []const u8) []const u8 {
    return "ldr x14, [x2]\n" ++
        "mul x8, x4, x14\n" ++
        "umulh x9, x4, x14\n" ++
        "mul x16, x5, x14\n" ++
        "umulh x10, x5, x14\n" ++
        "adds x9, x9, x16\n" ++
        "mul x16, x6, x14\n" ++
        "umulh x11, x6, x14\n" ++
        "adcs x10, x10, x16\n" ++
        "mul x16, x7, x14\n" ++
        "umulh x12, x7, x14\n" ++
        "adcs x11, x11, x16\n" ++
        "adc x12, x12, xzr\n" ++
        ciosReducePinnedArm64("x8", "x9", "x10", "x11", "x12") ++
        ciosStepPinnedArm64("8", "x9", "x10", "x11", "x12", "x8") ++
        ciosStepPinnedArm64("16", "x10", "x11", "x12", "x8", "x9") ++
        ciosStepPinnedArm64("24", "x11", "x12", "x8", "x9", "x10") ++
        "subs x13, x12, x19\n" ++
        "sbcs x14, x8, x20\n" ++
        "sbcs x15, x9, x21\n" ++
        "sbcs x16, x10, x22\n" ++
        "csel x12, x13, x12, cs\n" ++
        "csel x8, x14, x8, cs\n" ++
        "csel x9, x15, x9, cs\n" ++
        "csel x10, x16, x10, cs\n" ++
        "stp x12, x8, [x0, #" ++ off0 ++ "]\n" ++
        "stp x9, x10, [x0, #" ++ off1 ++ "]\n";
}

const fp_mont_mul_arm64_asm =
    \\hint #34
    \\stp x19, x20, [sp, #-48]!
    \\stp x21, x22, [sp, #16]
    \\str x23, [sp, #32]
    \\ldp x19, x20, [x3]
    \\ldp x21, x22, [x3, #16]
    \\ldr x23, [x3, #32]
    \\ldp x4, x5, [x1]
    \\ldp x6, x7, [x1, #16]
++ "\n" ++ ciosCorePinnedArm64("0", "16") ++
    \\ldr x23, [sp, #32]
    \\ldp x21, x22, [sp, #16]
    \\ldp x19, x20, [sp], #48
    \\ret
;

fn redcStepPinnedArm64(
    comptime m_reg: []const u8,
    comptime t0: []const u8,
    comptime t1: []const u8,
    comptime t2: []const u8,
    comptime t3: []const u8,
    comptime t4: []const u8,
    comptime preload_next_m: bool,
) []const u8 {
    // Pipeline `next_m = ((t1 + lo1 + c0) + hi0) * P_INV` into dead `t0` using
    // non-flag-setting `add` + `mul` right after `adcs t1`, hiding 4 cycles of
    // flag-serialization latency behind the t2..t4/x3 carry chain!
    const next_m_code = if (preload_next_m)
        "add " ++ t0 ++ ", " ++ t1 ++ ", x17\n" ++
            "mul " ++ t0 ++ ", " ++ t0 ++ ", x2\n"
    else
        "";
    return "mul x14, " ++ m_reg ++ ", x19\n" ++
        "umulh x17, " ++ m_reg ++ ", x19\n" ++
        "mul x16, " ++ m_reg ++ ", x20\n" ++
        "umulh x1, " ++ m_reg ++ ", x20\n" ++
        "adds xzr, " ++ t0 ++ ", x14\n" ++
        "adcs " ++ t1 ++ ", " ++ t1 ++ ", x16\n" ++
        next_m_code ++
        "mul x14, " ++ m_reg ++ ", x21\n" ++
        "umulh x15, " ++ m_reg ++ ", x21\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x14\n" ++
        "mul x14, " ++ m_reg ++ ", x22\n" ++
        "umulh x16, " ++ m_reg ++ ", x22\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x14\n" ++
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", x3\n" ++
        "adc x3, xzr, xzr\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x17\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x1\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", x16\n" ++
        "adc x3, x3, xzr\n";
}

fn redcWideCorePinnedArm64(comptime off0: []const u8, comptime off1: []const u8) []const u8 {
    return "mov x3, xzr\n" ++
        "mul x12, x4, x2\n" ++
        redcStepPinnedArm64("x12", "x4", "x5", "x6", "x7", "x8", true) ++
        redcStepPinnedArm64("x4", "x5", "x6", "x7", "x8", "x9", true) ++
        redcStepPinnedArm64("x5", "x6", "x7", "x8", "x9", "x10", true) ++
        redcStepPinnedArm64("x6", "x7", "x8", "x9", "x10", "x11", false) ++
        "subs x12, x8, x19\n" ++
        "sbcs x13, x9, x20\n" ++
        "sbcs x14, x10, x21\n" ++
        "sbcs x15, x11, x22\n" ++
        "csel x8, x12, x8, cs\n" ++
        "csel x9, x13, x9, cs\n" ++
        "csel x10, x14, x10, cs\n" ++
        "csel x11, x15, x11, cs\n" ++
        "stp x8, x9, [x0, #" ++ off0 ++ "]\n" ++
        "stp x10, x11, [x0, #" ++ off1 ++ "]\n";
}

const fp_mont_redc_wide_arm64_asm =
    \\hint #34
    \\stp x19, x20, [sp, #-32]!
    \\stp x21, x22, [sp, #16]
    \\ldp x19, x20, [x2]
    \\ldp x21, x22, [x2, #16]
    \\ldr x2, [x2, #32]
    \\ldp x4, x5, [x1]
    \\ldp x6, x7, [x1, #16]
    \\ldp x8, x9, [x1, #32]
    \\ldp x10, x11, [x1, #48]
++ "\n" ++ redcWideCorePinnedArm64("0", "16") ++
    \\ldp x21, x22, [sp, #16]
    \\ldp x19, x20, [sp], #32
    \\ret
;

/// Dedicated 10-mul 4x4 squaring + 16-mul pinned Montgomery reduction in registers (26 muls vs 32).
const fp_mont_sqr_arm64_asm =
    \\hint #34
    \\stp x19, x20, [sp, #-32]!
    \\stp x21, x22, [sp, #16]
    \\ldp x19, x20, [x2]
    \\ldp x21, x22, [x2, #16]
    \\ldr x2, [x2, #32]
    \\ldp x12, x13, [x1]
    \\ldp x14, x15, [x1, #16]
    // 6 cross products a[i]*a[j] (i < j) -> (x5..x10)
    \\mul x5, x12, x13
    \\umulh x6, x12, x13
    \\mul x16, x12, x14
    \\umulh x7, x12, x14
    \\adds x6, x6, x16
    \\mul x16, x12, x15
    \\umulh x8, x12, x15
    \\adcs x7, x7, x16
    \\adc x8, x8, xzr
    \\mul x16, x13, x14
    \\umulh x17, x13, x14
    \\mul x1, x13, x15
    \\umulh x9, x13, x15
    \\adds x7, x7, x16
    \\adcs x8, x8, x1
    \\adc x9, x9, xzr
    \\adds x8, x8, x17
    \\adc x9, x9, xzr
    \\mul x16, x14, x15
    \\umulh x10, x14, x15
    \\adds x9, x9, x16
    \\adc x10, x10, xzr
    // Double cross products << 1 -> (x5..x11)
    \\lsr x11, x10, #63
    \\extr x10, x10, x9, #63
    \\extr x9, x9, x8, #63
    \\extr x8, x8, x7, #63
    \\extr x7, x7, x6, #63
    \\extr x6, x6, x5, #63
    \\lsl x5, x5, #1
    // Add diagonal squares a[0]^2..a[3]^2 -> (x4..x11)
    \\mul x4, x12, x12
    \\umulh x16, x12, x12
    \\mul x17, x13, x13
    \\umulh x1, x13, x13
    \\adds x5, x5, x16
    \\adcs x6, x6, x17
    \\adcs x7, x7, x1
    \\mul x16, x14, x14
    \\umulh x17, x14, x14
    \\mul x1, x15, x15
    \\umulh x3, x15, x15
    \\adcs x8, x8, x16
    \\adcs x9, x9, x17
    \\adcs x10, x10, x1
    \\adc x11, x11, x3
++ "\n" ++ redcWideCorePinnedArm64("0", "16") ++
    \\ldp x21, x22, [sp, #16]
    \\ldp x19, x20, [sp], #32
    \\ret
;

fn mulWideStepArm64(comptime b_off: []const u8, comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "ldr x14, [x2, #" ++ b_off ++ "]\n" ++
        "mul x16, x4, x14\n" ++
        "umulh x17, x4, x14\n" ++
        "adds " ++ t0 ++ ", " ++ t0 ++ ", x16\n" ++
        "str " ++ t0 ++ ", [x0, #" ++ b_off ++ "]\n" ++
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
        "adc " ++ t4 ++ ", " ++ t4 ++ ", x13\n";
}

/// Computes `x4..x7 * [x2]`: stores low 4 limbs to `[x0, #0..24]`, leaves high 4 limbs in `(x12, x8, x9, x10)`.
const mul_wide_core_arm64 =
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
    \\str x8, [x0]
++ "\n" ++
    mulWideStepArm64("8", "x9", "x10", "x11", "x12", "x8") ++
    mulWideStepArm64("16", "x10", "x11", "x12", "x8", "x9") ++
    mulWideStepArm64("24", "x11", "x12", "x8", "x9", "x10");

/// Fused AArch64 Fp2 Karatsuba multiplication with lazy reduction and pinned constants:
/// (x0=out, x1=a0, x2=a1, x3=b0, x4=b1, x5=consts)
const fp2_mont_mul_arm64_asm =
    \\hint #34
    \\sub sp, sp, #288
    \\stp x19, x20, [sp, #192]
    \\stp x21, x22, [sp, #208]
    \\stp x23, x24, [sp, #224]
    \\stp x25, x26, [sp, #240]
    \\stp x27, x28, [sp, #256]
    \\mov x24, x0
    \\mov x25, x1
    \\mov x26, x2
    \\mov x27, x3
    \\mov x28, x4
    \\ldp x19, x20, [x5]
    \\ldp x21, x22, [x5, #16]
    \\ldr x23, [x5, #32]
    // v0 = a0 * b0 -> [sp, #0..56]
    \\ldp x4, x5, [x25]
    \\ldp x6, x7, [x25, #16]
    \\mov x2, x27
    \\mov x0, sp
++ "\n" ++ mul_wide_core_arm64 ++
    \\stp x12, x8, [x0, #32]
    \\stp x9, x10, [x0, #48]
    // v1 = a1 * b1 -> [sp, #64..120]
    \\ldp x4, x5, [x26]
    \\ldp x6, x7, [x26, #16]
    \\mov x2, x28
    \\add x0, sp, #64
++ "\n" ++ mul_wide_core_arm64 ++
    \\stp x12, x8, [x0, #32]
    \\stp x9, x10, [x0, #48]
    // w0 = subWide(v0, v1) -> (x4..x11), then reduce -> out[0]
    \\ldp x4, x5, [sp]
    \\ldp x6, x7, [sp, #16]
    \\ldp x8, x9, [sp, #32]
    \\ldp x10, x11, [sp, #48]
    \\ldp x12, x13, [sp, #64]
    \\ldp x14, x15, [sp, #80]
    \\subs x4, x4, x12
    \\sbcs x5, x5, x13
    \\sbcs x6, x6, x14
    \\sbcs x7, x7, x15
    \\ldp x12, x13, [sp, #96]
    \\ldp x14, x15, [sp, #112]
    \\sbcs x8, x8, x12
    \\sbcs x9, x9, x13
    \\sbcs x10, x10, x14
    \\sbcs x11, x11, x15
    \\csetm x12, cc
    \\and x13, x19, x12
    \\and x14, x20, x12
    \\and x15, x21, x12
    \\and x16, x22, x12
    \\adds x8, x8, x13
    \\adcs x9, x9, x14
    \\adcs x10, x10, x15
    \\adc x11, x11, x16
    \\mov x2, x23
    \\mov x0, x24
++ "\n" ++ redcWideCorePinnedArm64("0", "16") ++
    // sb = b0 + b1 (< 2p) -> [sp, #128..152]
    \\ldp x4, x5, [x27]
    \\ldp x6, x7, [x27, #16]
    \\ldp x8, x9, [x28]
    \\ldp x10, x11, [x28, #16]
    \\adds x4, x4, x8
    \\adcs x5, x5, x9
    \\adcs x6, x6, x10
    \\adc x7, x7, x11
    \\stp x4, x5, [sp, #128]
    \\stp x6, x7, [sp, #144]
    // sa = a0 + a1 (< 2p) -> x4..x7, v2 = sa * sb (low -> [sp, #160..184], hi -> x12,x8,x9,x10)
    \\ldp x4, x5, [x25]
    \\ldp x6, x7, [x25, #16]
    \\ldp x8, x9, [x26]
    \\ldp x10, x11, [x26, #16]
    \\adds x4, x4, x8
    \\adcs x5, x5, x9
    \\adcs x6, x6, x10
    \\adc x7, x7, x11
    \\add x2, sp, #128
    \\add x0, sp, #160
++ "\n" ++ mul_wide_core_arm64 ++
    // w1 = v2 - v0 - v1 -> (x4..x11), then reduce -> out[1]
    \\mov x11, x10
    \\mov x10, x9
    \\mov x9, x8
    \\mov x8, x12
    \\ldp x4, x5, [sp, #160]
    \\ldp x6, x7, [sp, #176]
    \\ldp x12, x13, [sp]
    \\ldp x14, x15, [sp, #16]
    \\subs x4, x4, x12
    \\sbcs x5, x5, x13
    \\sbcs x6, x6, x14
    \\sbcs x7, x7, x15
    \\ldp x12, x13, [sp, #32]
    \\ldp x14, x15, [sp, #48]
    \\sbcs x8, x8, x12
    \\sbcs x9, x9, x13
    \\sbcs x10, x10, x14
    \\sbc x11, x11, x15
    \\ldp x12, x13, [sp, #64]
    \\ldp x14, x15, [sp, #80]
    \\subs x4, x4, x12
    \\sbcs x5, x5, x13
    \\sbcs x6, x6, x14
    \\sbcs x7, x7, x15
    \\ldp x12, x13, [sp, #96]
    \\ldp x14, x15, [sp, #112]
    \\sbcs x8, x8, x12
    \\sbcs x9, x9, x13
    \\sbcs x10, x10, x14
    \\sbc x11, x11, x15
    \\mov x2, x23
    \\mov x0, x24
++ "\n" ++ redcWideCorePinnedArm64("32", "48") ++
    \\ldp x27, x28, [sp, #256]
    \\ldp x25, x26, [sp, #240]
    \\ldp x23, x24, [sp, #224]
    \\ldp x21, x22, [sp, #208]
    \\ldp x19, x20, [sp, #192]
    \\add sp, sp, #288
    \\ret
;

/// Fused AArch64 Fp2 squaring via 2x pinned 4-limb CIOS (no 512-bit buffer):
/// out[0] = CIOS(a0 + a1, a0 + p - a1), out[1] = CIOS(2*a0, a1).
/// (x0=out, x1=a0, x2=a1, x3=consts)
const fp2_mont_sqr_arm64_asm =
    \\hint #34
    \\sub sp, sp, #112
    \\stp x19, x20, [sp, #32]
    \\stp x21, x22, [sp, #48]
    \\stp x23, x24, [sp, #64]
    \\stp x25, x26, [sp, #80]
    \\stp x27, x28, [sp, #96]
    \\ldp x19, x20, [x3]
    \\ldp x21, x22, [x3, #16]
    \\ldr x23, [x3, #32]
    \\mov x28, x2
    \\ldp x24, x25, [x1]
    \\ldp x26, x27, [x1, #16]
    \\ldp x8, x9, [x2]
    \\ldp x10, x11, [x2, #16]
    // sum = a0 + a1 (< 2p) -> x4..x7
    \\adds x4, x24, x8
    \\adcs x5, x25, x9
    \\adcs x6, x26, x10
    \\adc x7, x27, x11
    // diff = (p - a1) + a0 (< 2p) -> [sp, #0..24]
    \\subs x8, x19, x8
    \\sbcs x9, x20, x9
    \\sbcs x10, x21, x10
    \\sbc x11, x22, x11
    \\adds x8, x8, x24
    \\adcs x9, x9, x25
    \\adcs x10, x10, x26
    \\adc x11, x11, x27
    \\stp x8, x9, [sp]
    \\stp x10, x11, [sp, #16]
    \\mov x2, sp
++ "\n" ++ ciosCorePinnedArm64("0", "16") ++
    // 2*a0 (< 2p) -> x4..x7, b_ptr = a1 (x28)
    \\adds x4, x24, x24
    \\adcs x5, x25, x25
    \\adcs x6, x26, x26
    \\adc x7, x27, x27
    \\mov x2, x28
++ "\n" ++ ciosCorePinnedArm64("32", "48") ++
    \\ldp x27, x28, [sp, #96]
    \\ldp x25, x26, [sp, #80]
    \\ldp x23, x24, [sp, #64]
    \\ldp x21, x22, [sp, #48]
    \\ldp x19, x20, [sp, #32]
    \\add sp, sp, #112
    \\ret
;

fn fpMontMulArm64Impl() callconv(.naked) void {
    asm volatile (fp_mont_mul_arm64_asm);
}

fn fpMontRedcWideArm64Impl() callconv(.naked) void {
    asm volatile (fp_mont_redc_wide_arm64_asm);
}

fn fpMontSqrArm64Impl() callconv(.naked) void {
    asm volatile (fp_mont_sqr_arm64_asm);
}

fn fp2MontMulArm64Impl() callconv(.naked) void {
    asm volatile (fp2_mont_mul_arm64_asm);
}

fn fp2MontSqrArm64Impl() callconv(.naked) void {
    asm volatile (fp2_mont_sqr_arm64_asm);
}

const MontMulFn = *const fn (*[4]u64, *const [4]u64, *const [4]u64, *const [5]u64) callconv(.c) void;
const MontSqrFn = *const fn (*[4]u64, *const [4]u64, *const [5]u64) callconv(.c) void;
const MontMulWideFn = *const fn (*[8]u64, *const [4]u64, *const [4]u64) callconv(.c) void;
const MontRedcWideFn = *const fn (*[4]u64, *const [8]u64, *const [5]u64) callconv(.c) void;
const Fp2MulFn = *const fn (*[2][4]u64, *const [4]u64, *const [4]u64, *const [4]u64, *const [4]u64, *const [5]u64) callconv(.c) void;
const Fp2SqrFn = *const fn (*[2][4]u64, *const [4]u64, *const [4]u64, *const [5]u64) callconv(.c) void;

inline fn fpMontMulArm64(out: *[4]u64, a: *const [4]u64, b: *const [4]u64) void {
    @as(MontMulFn, @ptrCast(&fpMontMulArm64Impl))(out, a, b, &MONT_CONSTS);
}

inline fn fpMontSqrArm64(out: *[4]u64, a: *const [4]u64) void {
    @as(MontSqrFn, @ptrCast(&fpMontSqrArm64Impl))(out, a, &MONT_CONSTS);
}

inline fn fpMontRedcWideArm64(out: *[4]u64, wide: *const [8]u64) void {
    @as(MontRedcWideFn, @ptrCast(&fpMontRedcWideArm64Impl))(out, wide, &MONT_CONSTS);
}

pub const use_arm64_fp2_asm = use_arm64_asm;

pub inline fn fp2MulArm64(out: *[2][4]u64, a0: *const [4]u64, a1: *const [4]u64, b0: *const [4]u64, b1: *const [4]u64) void {
    @as(Fp2MulFn, @ptrCast(&fp2MontMulArm64Impl))(out, a0, a1, b0, b1, &MONT_CONSTS);
}

pub inline fn fp2SqrArm64(out: *[2][4]u64, a0: *const [4]u64, a1: *const [4]u64) void {
    @as(Fp2SqrFn, @ptrCast(&fp2MontSqrArm64Impl))(out, a0, a1, &MONT_CONSTS);
}

fn ciosReduceX86Adx(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "mov " ++ t0 ++ ", %rdx\n" ++
        "imulq 32(%rcx), %rdx\n" ++
        "xor %eax, %eax\n" ++
        "mulx 0(%rcx), %r13, %rbp\n" ++
        "adcx %r13, " ++ t0 ++ "\n" ++
        "adox %rbp, " ++ t1 ++ "\n" ++
        "mulx 8(%rcx), %r13, %rbp\n" ++
        "adcx %r13, " ++ t1 ++ "\n" ++
        "adox %rbp, " ++ t2 ++ "\n" ++
        "mulx 16(%rcx), %r13, %rbp\n" ++
        "adcx %r13, " ++ t2 ++ "\n" ++
        "adox %rbp, " ++ t3 ++ "\n" ++
        "mulx 24(%rcx), %r13, %rbp\n" ++
        "adcx %r13, " ++ t3 ++ "\n" ++
        "adox %rbp, " ++ t4 ++ "\n" ++
        "adcx %rax, " ++ t4 ++ "\n";
}

fn ciosStepX86Adx(comptime b_off: []const u8, comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "mov " ++ b_off ++ "(%r12), %rdx\n" ++
        "xor %eax, %eax\n" ++
        "mulx 0(%rsi), %r13, %rbp\n" ++
        "adcx %r13, " ++ t0 ++ "\n" ++
        "adox %rbp, " ++ t1 ++ "\n" ++
        "mulx 8(%rsi), %r13, %rbp\n" ++
        "adcx %r13, " ++ t1 ++ "\n" ++
        "adox %rbp, " ++ t2 ++ "\n" ++
        "mulx 16(%rsi), %r13, %rbp\n" ++
        "adcx %r13, " ++ t2 ++ "\n" ++
        "adox %rbp, " ++ t3 ++ "\n" ++
        "mulx 24(%rsi), %r13, " ++ t4 ++ "\n" ++
        "adcx %r13, " ++ t3 ++ "\n" ++
        "adox %rax, " ++ t4 ++ "\n" ++
        "adcx %rax, " ++ t4 ++ "\n" ++
        ciosReduceX86Adx(t0, t1, t2, t3, t4);
}

fn ciosCoreX86Adx(comptime o0: []const u8, comptime o1: []const u8, comptime o2: []const u8, comptime o3: []const u8) []const u8 {
    return "mov 0(%r12), %rdx\n" ++
        "mulx 0(%rsi), %r8, %r9\n" ++
        "mulx 8(%rsi), %r13, %r10\n" ++
        "add %r13, %r9\n" ++
        "mulx 16(%rsi), %r13, %r11\n" ++
        "adc %r13, %r10\n" ++
        "mulx 24(%rsi), %r13, %rbx\n" ++
        "adc %r13, %r11\n" ++
        "adc $0, %rbx\n" ++
        ciosReduceX86Adx("%r8", "%r9", "%r10", "%r11", "%rbx") ++
        ciosStepX86Adx("8", "%r9", "%r10", "%r11", "%rbx", "%r8") ++
        ciosStepX86Adx("16", "%r10", "%r11", "%rbx", "%r8", "%r9") ++
        ciosStepX86Adx("24", "%r11", "%rbx", "%r8", "%r9", "%r10") ++
        "mov %rbx, %rax\n" ++
        "sub 0(%rcx), %rax\n" ++
        "mov %r8, %rdx\n" ++
        "sbb 8(%rcx), %rdx\n" ++
        "mov %r9, %r13\n" ++
        "sbb 16(%rcx), %r13\n" ++
        "mov %r10, %rbp\n" ++
        "sbb 24(%rcx), %rbp\n" ++
        "cmovnc %rax, %rbx\n" ++
        "cmovnc %rdx, %r8\n" ++
        "cmovnc %r13, %r9\n" ++
        "cmovnc %rbp, %r10\n" ++
        "mov %rbx, " ++ o0 ++ "(%rdi)\n" ++
        "mov %r8, " ++ o1 ++ "(%rdi)\n" ++
        "mov %r9, " ++ o2 ++ "(%rdi)\n" ++
        "mov %r10, " ++ o3 ++ "(%rdi)\n";
}

const fp_mont_mul_x86_adx_asm =
    \\push %rbx
    \\push %rbp
    \\push %r12
    \\push %r13
    \\mov %rdx, %r12
++ "\n" ++ ciosCoreX86Adx("0", "8", "16", "24") ++
    \\pop %r13
    \\pop %r12
    \\pop %rbp
    \\pop %rbx
    \\ret
;

fn mulWideRowX86Adx(comptime b_off: []const u8, comptime out_off: []const u8, comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "mov " ++ b_off ++ "(%r12), %rdx\n" ++
        "xor %eax, %eax\n" ++
        "mulx 0(%rsi), %r13, %rbp\n" ++
        "adcx %r13, " ++ t0 ++ "\n" ++
        "mov " ++ t0 ++ ", " ++ out_off ++ "(%rdi)\n" ++
        "adox %rbp, " ++ t1 ++ "\n" ++
        "mulx 8(%rsi), %r13, %rbp\n" ++
        "adcx %r13, " ++ t1 ++ "\n" ++
        "adox %rbp, " ++ t2 ++ "\n" ++
        "mulx 16(%rsi), %r13, %rbp\n" ++
        "adcx %r13, " ++ t2 ++ "\n" ++
        "adox %rbp, " ++ t3 ++ "\n" ++
        "mulx 24(%rsi), %r13, " ++ t4 ++ "\n" ++
        "adcx %r13, " ++ t3 ++ "\n" ++
        "adox %rax, " ++ t4 ++ "\n" ++
        "adcx %rax, " ++ t4 ++ "\n";
}

const mul_wide_core_no_hi_store_x86_adx =
    \\mov 0(%r12), %rdx
    \\mulx 0(%rsi), %rax, %r8
    \\mov %rax, 0(%rdi)
    \\mulx 8(%rsi), %r13, %r9
    \\add %r13, %r8
    \\mulx 16(%rsi), %r13, %r10
    \\adc %r13, %r9
    \\mulx 24(%rsi), %r13, %r11
    \\adc %r13, %r10
    \\adc $0, %r11
++ "\n" ++ mulWideRowX86Adx("8", "8", "%r8", "%r9", "%r10", "%r11", "%rbx") ++
    mulWideRowX86Adx("16", "16", "%r9", "%r10", "%r11", "%rbx", "%r8") ++
    mulWideRowX86Adx("24", "24", "%r10", "%r11", "%rbx", "%r8", "%r9");

const fp_mont_mul_wide_x86_adx_asm =
    \\push %rbx
    \\push %rbp
    \\push %r12
    \\push %r13
    \\mov %rdx, %r12
++ "\n" ++ mul_wide_core_no_hi_store_x86_adx ++
    \\mov %r11, 32(%rdi)
    \\mov %rbx, 40(%rdi)
    \\mov %r8, 48(%rdi)
    \\mov %r9, 56(%rdi)
    \\pop %r13
    \\pop %r12
    \\pop %rbp
    \\pop %rbx
    \\ret
;

fn redcStepX86Adx(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8, comptime update_carry: bool) []const u8 {
    return "mov " ++ t0 ++ ", %rdx\n" ++
        "imulq 32(%rcx), %rdx\n" ++
        "xor %eax, %eax\n" ++
        "mulx 0(%rcx), %rsi, %rbp\n" ++
        "adcx %rsi, " ++ t0 ++ "\n" ++
        "adox %rbp, " ++ t1 ++ "\n" ++
        "mulx 8(%rcx), %rsi, %rbp\n" ++
        "adcx %rsi, " ++ t1 ++ "\n" ++
        "adox %rbp, " ++ t2 ++ "\n" ++
        "mulx 16(%rcx), %rsi, %rbp\n" ++
        "adcx %rsi, " ++ t2 ++ "\n" ++
        "adox %rbp, " ++ t3 ++ "\n" ++
        "mulx 24(%rcx), %rsi, %rbp\n" ++
        "adcx %rsi, " ++ t3 ++ "\n" ++
        "adox %rbp, " ++ t4 ++ "\n" ++
        "adcx %r15, " ++ t4 ++ "\n" ++
        (if (update_carry)
            "mov %rax, %r15\n" ++
                "adox %rax, %r15\n" ++
                "adcx %rax, %r15\n"
        else
            "");
}

fn redcWideCoreX86Adx(comptime o0: []const u8, comptime o1: []const u8, comptime o2: []const u8, comptime o3: []const u8) []const u8 {
    return "xor %r15d, %r15d\n" ++
        redcStepX86Adx("%r8", "%r9", "%r10", "%r11", "%rbx", true) ++
        redcStepX86Adx("%r9", "%r10", "%r11", "%rbx", "%r12", true) ++
        redcStepX86Adx("%r10", "%r11", "%rbx", "%r12", "%r13", true) ++
        redcStepX86Adx("%r11", "%rbx", "%r12", "%r13", "%r14", false) ++
        "mov %rbx, %rax\n" ++
        "sub 0(%rcx), %rax\n" ++
        "mov %r12, %rdx\n" ++
        "sbb 8(%rcx), %rdx\n" ++
        "mov %r13, %rsi\n" ++
        "sbb 16(%rcx), %rsi\n" ++
        "mov %r14, %rbp\n" ++
        "sbb 24(%rcx), %rbp\n" ++
        "cmovnc %rax, %rbx\n" ++
        "cmovnc %rdx, %r12\n" ++
        "cmovnc %rsi, %r13\n" ++
        "cmovnc %rbp, %r14\n" ++
        "mov %rbx, " ++ o0 ++ "(%rdi)\n" ++
        "mov %r12, " ++ o1 ++ "(%rdi)\n" ++
        "mov %r13, " ++ o2 ++ "(%rdi)\n" ++
        "mov %r14, " ++ o3 ++ "(%rdi)\n";
}

const fp_mont_redc_wide_x86_adx_asm =
    \\push %rbx
    \\push %rbp
    \\push %r12
    \\push %r13
    \\push %r14
    \\push %r15
    \\mov %rdx, %rcx
    \\mov 0(%rsi), %r8
    \\mov 8(%rsi), %r9
    \\mov 16(%rsi), %r10
    \\mov 24(%rsi), %r11
    \\mov 32(%rsi), %rbx
    \\mov 40(%rsi), %r12
    \\mov 48(%rsi), %r13
    \\mov 56(%rsi), %r14
++ "\n" ++ redcWideCoreX86Adx("0", "8", "16", "24") ++
    \\pop %r15
    \\pop %r14
    \\pop %r13
    \\pop %r12
    \\pop %rbp
    \\pop %rbx
    \\ret
;

/// Fused Fp2 Karatsuba multiplication with lazy reduction in a single ADX+BMI2 leaf:
/// (out: *[2][4]u64, a0: *const [4]u64, a1: *const [4]u64, b0: *const [4]u64, b1: *const [4]u64, consts: *const [5]u64)
const fp2_mont_mul_x86_adx_asm =
    \\push %rbx
    \\push %rbp
    \\push %r12
    \\push %r13
    \\push %r14
    \\push %r15
    \\sub $264, %rsp
    \\mov %rdi, 224(%rsp)
    \\mov %r9, 232(%rsp)
    \\mov %rdx, 240(%rsp)
    \\mov %r8, 248(%rsp)
    // sa = a0 + a1 (< 2p < 2^255) -> 128..152(%rsp)
    \\mov 0(%rsi), %rax
    \\add 0(%rdx), %rax
    \\mov %rax, 128(%rsp)
    \\mov 8(%rsi), %r10
    \\adc 8(%rdx), %r10
    \\mov %r10, 136(%rsp)
    \\mov 16(%rsi), %r11
    \\adc 16(%rdx), %r11
    \\mov %r11, 144(%rsp)
    \\mov 24(%rsi), %rbx
    \\adc 24(%rdx), %rbx
    \\mov %rbx, 152(%rsp)
    // sb = b0 + b1 (< 2p < 2^255) -> 160..184(%rsp)
    \\mov 0(%rcx), %rax
    \\add 0(%r8), %rax
    \\mov %rax, 160(%rsp)
    \\mov 8(%rcx), %r10
    \\adc 8(%r8), %r10
    \\mov %r10, 168(%rsp)
    \\mov 16(%rcx), %r11
    \\adc 16(%r8), %r11
    \\mov %r11, 176(%rsp)
    \\mov 24(%rcx), %rbx
    \\adc 24(%r8), %rbx
    \\mov %rbx, 184(%rsp)
    // v0 = a0 * b0 -> 0..56(%rsp)
    \\mov %rcx, %r12
    \\mov %rsp, %rdi
++ "\n" ++ mul_wide_core_no_hi_store_x86_adx ++
    \\mov %r11, 32(%rdi)
    \\mov %rbx, 40(%rdi)
    \\mov %r8, 48(%rdi)
    \\mov %r9, 56(%rdi)
    // v1 = a1 * b1 -> 64..120(%rsp)
    \\mov 240(%rsp), %rsi
    \\mov 248(%rsp), %r12
    \\lea 64(%rsp), %rdi
++ "\n" ++ mul_wide_core_no_hi_store_x86_adx ++
    \\mov %r11, 32(%rdi)
    \\mov %rbx, 40(%rdi)
    \\mov %r8, 48(%rdi)
    \\mov %r9, 56(%rdi)
    // w0 = subWide(v0, v1) -> (%r8..%r11, %rbx, %r12..%r14), then reduce -> out[0]
    \\mov 232(%rsp), %rcx
    \\mov 0(%rsp), %r8
    \\sub 64(%rsp), %r8
    \\mov 8(%rsp), %r9
    \\sbb 72(%rsp), %r9
    \\mov 16(%rsp), %r10
    \\sbb 80(%rsp), %r10
    \\mov 24(%rsp), %r11
    \\sbb 88(%rsp), %r11
    \\mov 32(%rsp), %rbx
    \\sbb 96(%rsp), %rbx
    \\mov 40(%rsp), %r12
    \\sbb 104(%rsp), %r12
    \\mov 48(%rsp), %r13
    \\sbb 112(%rsp), %r13
    \\mov 56(%rsp), %r14
    \\sbb 120(%rsp), %r14
    \\sbb %rax, %rax
    \\mov 0(%rcx), %rdx
    \\mov 8(%rcx), %rsi
    \\mov 16(%rcx), %rbp
    \\mov 24(%rcx), %r15
    \\and %rax, %rdx
    \\and %rax, %rsi
    \\and %rax, %rbp
    \\and %rax, %r15
    \\add %rdx, %rbx
    \\adc %rsi, %r12
    \\adc %rbp, %r13
    \\adc %r15, %r14
    \\mov 224(%rsp), %rdi
++ "\n" ++ redcWideCoreX86Adx("0", "8", "16", "24") ++
    // v2 = sa * sb; low 4 limbs -> 192..216(%rsp), hi 4 limbs in (%r11, %rbx, %r8, %r9)
    \\lea 128(%rsp), %rsi
    \\lea 160(%rsp), %r12
    \\lea 192(%rsp), %rdi
++ "\n" ++ mul_wide_core_no_hi_store_x86_adx ++
    // w1 = v2 - v0 - v1 -> (%r8..%r11, %rbx, %r12..%r14), then reduce -> out[1]
    \\mov %r9, %r14
    \\mov %r8, %r13
    \\mov %rbx, %r12
    \\mov %r11, %rbx
    \\mov 192(%rsp), %r8
    \\sub 0(%rsp), %r8
    \\mov 200(%rsp), %r9
    \\sbb 8(%rsp), %r9
    \\mov 208(%rsp), %r10
    \\sbb 16(%rsp), %r10
    \\mov 216(%rsp), %r11
    \\sbb 24(%rsp), %r11
    \\sbb 32(%rsp), %rbx
    \\sbb 40(%rsp), %r12
    \\sbb 48(%rsp), %r13
    \\sbb 56(%rsp), %r14
    \\sub 64(%rsp), %r8
    \\sbb 72(%rsp), %r9
    \\sbb 80(%rsp), %r10
    \\sbb 88(%rsp), %r11
    \\sbb 96(%rsp), %rbx
    \\sbb 104(%rsp), %r12
    \\sbb 112(%rsp), %r13
    \\sbb 120(%rsp), %r14
    \\mov 232(%rsp), %rcx
    \\mov 224(%rsp), %rdi
++ "\n" ++ redcWideCoreX86Adx("32", "40", "48", "56") ++
    \\add $264, %rsp
    \\pop %r15
    \\pop %r14
    \\pop %r13
    \\pop %r12
    \\pop %rbp
    \\pop %rbx
    \\ret
;

/// Fused Fp2 squaring in a single ADX+BMI2 leaf via 2x 4-limb CIOS (no 512-bit buffer):
/// u0 = CIOS(a0 + a1, a0 + p - a1), u1 = CIOS(2*a0, a1).
/// Valid because BN254 p < 2^254 implies 3p < 2^256 (no 5th limb) and 4p < 2^256 (final < 2p).
const fp2_mont_sqr_x86_adx_asm =
    \\push %rbx
    \\push %rbp
    \\push %r12
    \\push %r13
    \\push %r14
    \\push %r15
    \\sub $72, %rsp
    \\mov %rsi, %r15
    \\mov %rdx, %r14
    // sum = a0 + a1 (< 2p) -> 0..24(%rsp)
    \\mov 0(%r15), %r8
    \\add 0(%r14), %r8
    \\mov %r8, 0(%rsp)
    \\mov 8(%r15), %r9
    \\adc 8(%r14), %r9
    \\mov %r9, 8(%rsp)
    \\mov 16(%r15), %r10
    \\adc 16(%r14), %r10
    \\mov %r10, 16(%rsp)
    \\mov 24(%r15), %r11
    \\adc 24(%r14), %r11
    \\mov %r11, 24(%rsp)
    // diff = (p - a1) + a0 (< 2p) -> 32..56(%rsp)
    \\mov 0(%rcx), %r8
    \\sub 0(%r14), %r8
    \\mov 8(%rcx), %r9
    \\sbb 8(%r14), %r9
    \\mov 16(%rcx), %r10
    \\sbb 16(%r14), %r10
    \\mov 24(%rcx), %r11
    \\sbb 24(%r14), %r11
    \\add 0(%r15), %r8
    \\mov %r8, 32(%rsp)
    \\adc 8(%r15), %r9
    \\mov %r9, 40(%rsp)
    \\adc 16(%r15), %r10
    \\mov %r10, 48(%rsp)
    \\adc 24(%r15), %r11
    \\mov %r11, 56(%rsp)
    // out[0] = CIOS(sum, diff)
    \\mov %rsp, %rsi
    \\lea 32(%rsp), %r12
++ "\n" ++ ciosCoreX86Adx("0", "8", "16", "24") ++
    // 2*a0 (< 2p) -> 0..24(%rsp), then out[1] = CIOS(2*a0, a1)
    \\mov 0(%r15), %r8
    \\add %r8, %r8
    \\mov %r8, 0(%rsp)
    \\mov 8(%r15), %r9
    \\adc %r9, %r9
    \\mov %r9, 8(%rsp)
    \\mov 16(%r15), %r10
    \\adc %r10, %r10
    \\mov %r10, 16(%rsp)
    \\mov 24(%r15), %r11
    \\adc %r11, %r11
    \\mov %r11, 24(%rsp)
    \\mov %rsp, %rsi
    \\mov %r14, %r12
++ "\n" ++ ciosCoreX86Adx("32", "40", "48", "56") ++
    \\add $72, %rsp
    \\pop %r15
    \\pop %r14
    \\pop %r13
    \\pop %r12
    \\pop %rbp
    \\pop %rbx
    \\ret
;

fn fpMontMulX86AdxImpl() callconv(.naked) void {
    asm volatile (fp_mont_mul_x86_adx_asm);
}

fn fpMontMulWideX86AdxImpl() callconv(.naked) void {
    asm volatile (fp_mont_mul_wide_x86_adx_asm);
}

fn fpMontRedcWideX86AdxImpl() callconv(.naked) void {
    asm volatile (fp_mont_redc_wide_x86_adx_asm);
}

fn fp2MontMulX86AdxImpl() callconv(.naked) void {
    asm volatile (fp2_mont_mul_x86_adx_asm);
}

fn fp2MontSqrX86AdxImpl() callconv(.naked) void {
    asm volatile (fp2_mont_sqr_x86_adx_asm);
}

inline fn fpMontMulX86Adx(out: *[4]u64, a: *const [4]u64, b: *const [4]u64) void {
    @as(MontMulFn, @ptrCast(&fpMontMulX86AdxImpl))(out, a, b, &MONT_CONSTS);
}

inline fn fpMontMulWideX86Adx(out: *[8]u64, a: *const [4]u64, b: *const [4]u64) void {
    @as(MontMulWideFn, @ptrCast(&fpMontMulWideX86AdxImpl))(out, a, b);
}

inline fn fpMontRedcWideX86Adx(out: *[4]u64, wide: *const [8]u64) void {
    @as(MontRedcWideFn, @ptrCast(&fpMontRedcWideX86AdxImpl))(out, wide, &MONT_CONSTS);
}

pub inline fn fp2MulX86Adx(out: *[2][4]u64, a0: *const [4]u64, a1: *const [4]u64, b0: *const [4]u64, b1: *const [4]u64) void {
    @as(Fp2MulFn, @ptrCast(&fp2MontMulX86AdxImpl))(out, a0, a1, b0, b1, &MONT_CONSTS);
}

pub inline fn fp2SqrX86Adx(out: *[2][4]u64, a0: *const [4]u64, a1: *const [4]u64) void {
    @as(Fp2SqrFn, @ptrCast(&fp2MontSqrX86AdxImpl))(out, a0, a1, &MONT_CONSTS);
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
            var out: Limbs = undefined;
            fpMontMulArm64(&out, @ptrCast(&self.value), @ptrCast(&other.value));
            return FpMont{ .value = @bitCast(out) };
        }
        if (comptime use_x86_adx_asm) {
            var out: Limbs = undefined;
            fpMontMulX86Adx(&out, @ptrCast(&self.value), @ptrCast(&other.value));
            return FpMont{ .value = @bitCast(out) };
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
    return mulWideBody(lhs, rhs);
}

noinline fn mulWideSmall(lhs: u256, rhs: u256) u512 {
    return mulWideBody(lhs, rhs);
}

inline fn mulWideBody(lhs: u256, rhs: u256) u512 {
    if (!@inComptime()) {
        if (comptime use_x86_adx_asm) {
            const a: Limbs = @bitCast(lhs);
            const b: Limbs = @bitCast(rhs);
            var out: [8]u64 = undefined;
            fpMontMulWideX86Adx(&out, &a, &b);
            return @bitCast(out);
        }
    }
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
            const limbs8: [8]u64 = @bitCast(wide);
            var out: Limbs = undefined;
            fpMontRedcWideArm64(&out, &limbs8);
            return @bitCast(out);
        }
        if (comptime use_x86_adx_asm) {
            const limbs8: [8]u64 = @bitCast(wide);
            var out: Limbs = undefined;
            fpMontRedcWideX86Adx(&out, &limbs8);
            return @bitCast(out);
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

pub inline fn square(self: *const FpMont) FpMont {
    if (!@inComptime() and comptime use_arm64_asm) {
        var out: Limbs = undefined;
        fpMontSqrArm64(&out, @ptrCast(&self.value));
        return FpMont{ .value = @bitCast(out) };
    }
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
            try std.testing.expectEqual(wide, mulWide(a.value, b.value));
            try std.testing.expectEqual(expected, a.mul(&b).value);
            try std.testing.expectEqual(expected, redcWide(wide));
        }
    }
    // Stress mulWide with full 256-bit values (including 2*p sums & all-ones limbs)
    const wide_inputs = [_]u256{
        0,
        1,
        std.math.maxInt(u64),
        std.math.maxInt(u128),
        FP_MOD - 1,
        2 * FP_MOD - 1,
        std.math.maxInt(u256),
        std.math.maxInt(u256) - 1,
    };
    for (wide_inputs) |x| {
        for (wide_inputs) |y| {
            try std.testing.expectEqual(@as(u512, x) * y, mulWide(x, y));
        }
    }
    // Stress redcWide right up to its upper bound `FP_MOD * 2^256 - 1` (forces carry_top == 2)
    const high_wide_cases = [_]u512{
        FP_MOD_WIDE - 1,
        FP_MOD_WIDE - 2,
        FP_MOD_WIDE - (@as(u512, 1) << 256),
        (@as(u512, FP_MOD - 1) << 256) | std.math.maxInt(u256),
        (@as(u512, FP_MOD - 1) << 256) | (@as(u512, std.math.maxInt(u64)) << 192) | std.math.maxInt(u128),
    };
    for (high_wide_cases) |w| {
        const expected: u256 = @truncate(((w % FP_MOD) * r_inv) % FP_MOD);
        try std.testing.expectEqual(expected, redcWide(w));
    }
    var prng = std.Random.DefaultPrng.init(0x5eed_0005);
    const random = prng.random();
    for (0..2048) |_| {
        const raw_a = random.int(u256);
        const raw_b = random.int(u256);
        try std.testing.expectEqual(@as(u512, raw_a) * raw_b, mulWide(raw_a, raw_b));
        const a = FpMont{ .value = raw_a % FP_MOD };
        const b = FpMont{ .value = raw_b % FP_MOD };
        const wide: u512 = @as(u512, a.value) * b.value;
        const expected: u256 = @truncate(((wide % FP_MOD) * r_inv) % FP_MOD);
        try std.testing.expectEqual(expected, a.mul(&b).value);
        try std.testing.expectEqual(expected, redcWide(wide));
        // Also test arbitrary wide in [0, p * 2^256)
        const wide_hi: u256 = random.int(u256) % FP_MOD;
        const wide_lo: u256 = random.int(u256);
        const wide_full: u512 = (@as(u512, wide_hi) << 256) | wide_lo;
        const exp_full: u256 = @truncate(((wide_full % FP_MOD) * r_inv) % FP_MOD);
        try std.testing.expectEqual(exp_full, redcWide(wide_full));
    }
    // Stress x86 ADX CIOS with unreduced < 2p inputs (used by fp2MontSqrX86AdxImpl)
    if (comptime use_x86_adx_asm) {
        const unreduced = [_]u256{ 0, 1, FP_MOD - 1, FP_MOD, FP_MOD + 1, 2 * FP_MOD - 2, 2 * FP_MOD - 1 };
        for (unreduced) |ua| {
            for (unreduced) |ub| {
                const a_l: Limbs = @bitCast(ua);
                const b_l: Limbs = @bitCast(ub);
                var out_l: Limbs = undefined;
                fpMontMulX86Adx(&out_l, &a_l, &b_l);
                const wide: u512 = @as(u512, ua) * ub;
                const exp: u256 = @truncate(((wide % FP_MOD) * r_inv) % FP_MOD);
                try std.testing.expectEqual(exp, @as(u256, @bitCast(out_l)));
            }
        }
    }
}
