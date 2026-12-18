//! AArch64 assembly kernels for secp256k1 field arithmetic and GLV scalar multiplication.
//!
//! All assembly targets AAPCS64 (macOS/Linux little-endian, never touching platform
//! register `x18`, preserving 16-byte stack alignment and `x19..x30`), operates on
//! little-endian `[4]u64` limbs in `[0, p)`, and reduces modulo `p = 2^256 - 0x1000003D1`
//! with `x28 = 0x1000003D1` pinned across all internal helpers.
//!
//! Variable-time public-input EVM precompile verifier (ECRECOVER). Do NOT use
//! for secret-key signing or operations on private key material.

const std = @import("std");
const builtin = @import("builtin");

/// True when building with LLVM for little-endian AArch64 (macOS or Linux) where
/// the assembly kernels can be emitted directly.
pub const enabled: bool = builtin.zig_backend == .stage2_llvm and
    builtin.mode != .small and
    builtin.cpu.arch == .aarch64 and
    builtin.cpu.arch.endian() == .little and
    (builtin.os.tag == .linux or builtin.os.tag == .macos);

const is_macos = builtin.os.tag == .macos;
const L = if (is_macos) "_voltaire_s256a_" else ".L_voltaire_s256a_";

fn asmEntry(comptime name: []const u8) []const u8 {
    return if (is_macos)
        ".globl _" ++ name ++ "\n.private_extern _" ++ name ++ "\n.p2align 4\n_" ++ name ++ ":\nhint #34\n"
    else
        ".globl " ++ name ++ "\n.hidden " ++ name ++ "\n.type " ++ name ++ ", %function\n.p2align 4\n" ++ name ++ ":\nhint #34\n";
}

// Multiply-accumulate row: (r0..r4) += a[0..3] (in x4..x7) * bk.
// Clobbers x13..x17; r4 starts at 0 (no carry out of r4 since sum < 2^320).
fn mulRow(
    comptime bk: []const u8,
    comptime r0: []const u8,
    comptime r1: []const u8,
    comptime r2: []const u8,
    comptime r3: []const u8,
    comptime r4: []const u8,
) []const u8 {
    return "mul x13, x4, " ++ bk ++ "\n" ++
        "umulh x14, x4, " ++ bk ++ "\n" ++
        "adds " ++ r0 ++ ", " ++ r0 ++ ", x13\n" ++
        "mul x13, x5, " ++ bk ++ "\n" ++
        "umulh x15, x5, " ++ bk ++ "\n" ++
        "adcs " ++ r1 ++ ", " ++ r1 ++ ", x13\n" ++
        "mul x13, x6, " ++ bk ++ "\n" ++
        "umulh x16, x6, " ++ bk ++ "\n" ++
        "adcs " ++ r2 ++ ", " ++ r2 ++ ", x13\n" ++
        "mul x13, x7, " ++ bk ++ "\n" ++
        "umulh x17, x7, " ++ bk ++ "\n" ++
        "adcs " ++ r3 ++ ", " ++ r3 ++ ", x13\n" ++
        "adc " ++ r4 ++ ", xzr, xzr\n" ++
        "adds " ++ r1 ++ ", " ++ r1 ++ ", x14\n" ++
        "adcs " ++ r2 ++ ", " ++ r2 ++ ", x15\n" ++
        "adcs " ++ r3 ++ ", " ++ r3 ++ ", x16\n" ++
        "adc " ++ r4 ++ ", " ++ r4 ++ ", x17\n";
}

// 10-mul squaring of x4..x7 -> 512-bit product in (x0, x1, x2, x3, x12, x8, x9, x10).
const sqr_x4_x7_body =
    // Cross products a0*(a1, a2, a3) -> limbs 1..4 in (x1, x2, x3, x12).
    "mul x1, x4, x5\n" ++
    "umulh x2, x4, x5\n" ++
    "mul x13, x4, x6\n" ++
    "umulh x3, x4, x6\n" ++
    "adds x2, x2, x13\n" ++
    "mul x13, x4, x7\n" ++
    "umulh x12, x4, x7\n" ++
    "adcs x3, x3, x13\n" ++
    "adc x12, x12, xzr\n" ++
    // Cross products a1*(a2, a3) added at limbs 3..5 -> (x3, x12, x8).
    "mul x13, x5, x6\n" ++
    "umulh x14, x5, x6\n" ++
    "mul x15, x5, x7\n" ++
    "umulh x8, x5, x7\n" ++
    "adds x3, x3, x13\n" ++
    "adcs x12, x12, x15\n" ++
    "adc x8, x8, xzr\n" ++
    "adds x12, x12, x14\n" ++
    "adc x8, x8, xzr\n" ++
    // Cross product a2*a3 added at limbs 5..6 -> (x8, x9).
    "mul x13, x6, x7\n" ++
    "umulh x9, x6, x7\n" ++
    "adds x8, x8, x13\n" ++
    "adc x9, x9, xzr\n" ++
    // Double cross products << 1 with carry into x10 (limb 7).
    "adds x1, x1, x1\n" ++
    "adcs x2, x2, x2\n" ++
    "adcs x3, x3, x3\n" ++
    "adcs x12, x12, x12\n" ++
    "adcs x8, x8, x8\n" ++
    "adcs x9, x9, x9\n" ++
    "adc x10, xzr, xzr\n" ++
    // Add diagonal squares a0^2, a1^2, a2^2, a3^2.
    "mul x0, x4, x4\n" ++
    "umulh x13, x4, x4\n" ++
    "mul x14, x5, x5\n" ++
    "umulh x15, x5, x5\n" ++
    "adds x1, x1, x13\n" ++
    "adcs x2, x2, x14\n" ++
    "adcs x3, x3, x15\n" ++
    "mul x14, x6, x6\n" ++
    "umulh x15, x6, x6\n" ++
    "adcs x12, x12, x14\n" ++
    "adcs x8, x8, x15\n" ++
    "mul x14, x7, x7\n" ++
    "umulh x15, x7, x7\n" ++
    "adcs x9, x9, x14\n" ++
    "adc x10, x10, x15\n";

// Solinas fold 512->256 core: inputs (x0, x1, x2, x3, x12, x8, x9, x10), x28 = 0x1000003D1.
// Leaves carry flag (cs) set iff step 2 wrapped past 2^256 (probability < 2^-190).
const solinas_fold_to_256_core =
    "mul x13, x12, x28\n" ++
    "umulh x14, x12, x28\n" ++
    "adds x0, x0, x13\n" ++
    "mul x13, x8, x28\n" ++
    "umulh x15, x8, x28\n" ++
    "adcs x1, x1, x13\n" ++
    "mul x13, x9, x28\n" ++
    "umulh x16, x9, x28\n" ++
    "adcs x2, x2, x13\n" ++
    "mul x13, x10, x28\n" ++
    "umulh x17, x10, x28\n" ++
    "adcs x3, x3, x13\n" ++
    "adc x11, xzr, xzr\n" ++
    "adds x1, x1, x14\n" ++
    "adcs x2, x2, x15\n" ++
    "adcs x3, x3, x16\n" ++
    "adc x11, x11, x17\n" ++
    "mul x13, x11, x28\n" ++
    "umulh x14, x11, x28\n" ++
    "adds x0, x0, x13\n" ++
    "adcs x1, x1, x14\n" ++
    "adcs x2, x2, xzr\n" ++
    "adcs x3, x3, xzr\n";

// Branchless canonicalize [0, 2^256) -> [0, p) in x0..x3 with x28 = 0x1000003D1.
const canonicalize_x0_x3 =
    "adds x13, x0, x28\n" ++
    "adcs x14, x1, xzr\n" ++
    "adcs x15, x2, xzr\n" ++
    "adcs x16, x3, xzr\n" ++
    "csel x0, x13, x0, cs\n" ++
    "csel x1, x14, x1, cs\n" ++
    "csel x2, x15, x2, cs\n" ++
    "csel x3, x16, x3, cs\n";

// Load 0x1000003D1 into x28.
const load_fold_x28 =
    "movz x28, #0x03D1\n" ++
    "movk x28, #0x0001, lsl #32\n";

// Branchless canonical subtraction: (x0..x3) = (x0..x3) - (x4..x7) mod p. Clobbers x8.
const sub_x0_x4_mod_p =
    "subs x0, x0, x4\n" ++
    "sbcs x1, x1, x5\n" ++
    "sbcs x2, x2, x6\n" ++
    "sbcs x3, x3, x7\n" ++
    "csel x8, x28, xzr, cc\n" ++
    "subs x0, x0, x8\n" ++
    "sbcs x1, x1, xzr\n" ++
    "sbcs x2, x2, xzr\n" ++
    "sbc x3, x3, xzr\n";

// Branchless canonical addition: (x0..x3) = (x0..x3) + (x4..x7) mod p. Clobbers x4..x9.
const add_x0_x4_mod_p =
    "adds x0, x0, x4\n" ++
    "adcs x1, x1, x5\n" ++
    "adcs x2, x2, x6\n" ++
    "adcs x3, x3, x7\n" ++
    "adc x8, xzr, xzr\n" ++
    "adds x4, x0, x28\n" ++
    "adcs x5, x1, xzr\n" ++
    "adcs x6, x2, xzr\n" ++
    "adcs x7, x3, xzr\n" ++
    "adc x9, x8, xzr\n" ++
    "cmp x9, #0\n" ++
    "csel x0, x4, x0, ne\n" ++
    "csel x1, x5, x1, ne\n" ++
    "csel x2, x6, x2, ne\n" ++
    "csel x3, x7, x3, ne\n";

// Branchless canonical doubling: (x0..x3) = 2 * (x0..x3) mod p. Clobbers x4..x9.
const double_x0_mod_p =
    "adds x0, x0, x0\n" ++
    "adcs x1, x1, x1\n" ++
    "adcs x2, x2, x2\n" ++
    "adcs x3, x3, x3\n" ++
    "adc x8, xzr, xzr\n" ++
    "adds x4, x0, x28\n" ++
    "adcs x5, x1, xzr\n" ++
    "adcs x6, x2, xzr\n" ++
    "adcs x7, x3, xzr\n" ++
    "adc x9, x8, xzr\n" ++
    "cmp x9, #0\n" ++
    "csel x0, x4, x0, ne\n" ++
    "csel x1, x5, x1, ne\n" ++
    "csel x2, x6, x2, ne\n" ++
    "csel x3, x7, x3, ne\n";

// (x0..x3) = (3/2) * (x0..x3) mod p = x + half(x) mod p. Clobbers x4..x9.
const mul_three_halves_x0_mod_p =
    "and x8, x0, #1\n" ++
    "neg x8, x8\n" ++
    "neg x9, x28\n" ++
    "and x9, x9, x8\n" ++
    "adds x4, x0, x9\n" ++
    "adcs x5, x1, x8\n" ++
    "adcs x6, x2, x8\n" ++
    "adcs x7, x3, x8\n" ++
    "adc x8, xzr, xzr\n" ++
    "extr x4, x5, x4, #1\n" ++
    "extr x5, x6, x5, #1\n" ++
    "extr x6, x7, x6, #1\n" ++
    "extr x7, x8, x7, #1\n" ++
    add_x0_x4_mod_p;

// Helper to store x0..x3 to [base, #off].
fn st4(comptime base: []const u8, comptime off: []const u8, comptime off16: []const u8) []const u8 {
    return "stp x0, x1, [" ++ base ++ ", #" ++ off ++ "]\n" ++
        "stp x2, x3, [" ++ base ++ ", #" ++ off16 ++ "]\n";
}

// Helper to load [base, #off] into x0..x3 (loads high pair first so base == x0 is safe).
fn ld4_0(comptime base: []const u8, comptime off: []const u8, comptime off16: []const u8) []const u8 {
    return "ldp x2, x3, [" ++ base ++ ", #" ++ off16 ++ "]\n" ++
        "ldp x0, x1, [" ++ base ++ ", #" ++ off ++ "]\n";
}

// Helper to load [base, #off] into x4..x7.
fn ld4_4(comptime base: []const u8, comptime off: []const u8, comptime off16: []const u8) []const u8 {
    return "ldp x4, x5, [" ++ base ++ ", #" ++ off ++ "]\n" ++
        "ldp x6, x7, [" ++ base ++ ", #" ++ off16 ++ "]\n";
}

// Zero 96-byte JacobianPoint at [x19].
const zero_pt_x19 =
    "stp xzr, xzr, [x19, #0]\n" ++
    "stp xzr, xzr, [x19, #16]\n" ++
    "stp xzr, xzr, [x19, #32]\n" ++
    "stp xzr, xzr, [x19, #48]\n" ++
    "stp xzr, xzr, [x19, #64]\n" ++
    "stp xzr, xzr, [x19, #80]\n";

const arm64_kernels_asm =
    ".text\n" ++
    // =========================================================================
    // Internal leaf field helpers (x28 = 0x1000003D1 pinned, never touches x18..x30)
    // =========================================================================

    // fe_mul_core(x0 = a*, x1 = b*) -> canonical [0, p) in x0..x3
    ".p2align 4\n" ++
    L ++ "fe_mul_core:\n" ++
    "ldp x4, x5, [x0, #0]\n" ++
    "ldp x6, x7, [x0, #16]\n" ++
    "ldp x8, x9, [x1, #0]\n" ++
    "ldp x10, x11, [x1, #16]\n" ++
    "mul x0, x4, x8\n" ++
    "umulh x1, x4, x8\n" ++
    "mul x13, x5, x8\n" ++
    "umulh x2, x5, x8\n" ++
    "adds x1, x1, x13\n" ++
    "mul x13, x6, x8\n" ++
    "umulh x3, x6, x8\n" ++
    "adcs x2, x2, x13\n" ++
    "mul x13, x7, x8\n" ++
    "umulh x12, x7, x8\n" ++
    "adcs x3, x3, x13\n" ++
    "adc x12, x12, xzr\n" ++
    mulRow("x9", "x1", "x2", "x3", "x12", "x8") ++
    mulRow("x10", "x2", "x3", "x12", "x8", "x9") ++
    mulRow("x11", "x3", "x12", "x8", "x9", "x10") ++
    "b " ++ L ++ "fe_reduce_fast\n" ++
    ".p2align 4\n" ++
    L ++ "fe_reduce_fast:\n" ++
    solinas_fold_to_256_core ++
    "b.cs 1f\n" ++
    "cmn x3, #1\n" ++
    "b.eq 2f\n" ++
    "ret\n" ++
    "1:\n" ++
    "adds x0, x0, x28\n" ++
    "adcs x1, x1, xzr\n" ++
    "adcs x2, x2, xzr\n" ++
    "adc x3, x3, xzr\n" ++
    "ret\n" ++
    "2:\n" ++
    canonicalize_x0_x3 ++
    "ret\n" ++

    // fe_sqr_core(x0 = a*) -> canonical [0, p) in x0..x3
    ".p2align 4\n" ++
    L ++ "fe_sqr_core:\n" ++
    "ldp x4, x5, [x0, #0]\n" ++
    "ldp x6, x7, [x0, #16]\n" ++
    "b " ++ L ++ "fe_sqr_x4_x7\n" ++

    // fe_sqr_reg(x0..x3) -> canonical [0, p) in x0..x3
    ".p2align 4\n" ++
    L ++ "fe_sqr_reg:\n" ++
    "mov x4, x0\n" ++
    "mov x5, x1\n" ++
    "mov x6, x2\n" ++
    "mov x7, x3\n" ++
    "b " ++ L ++ "fe_sqr_x4_x7\n" ++
    ".p2align 4\n" ++
    L ++ "fe_sqr_x4_x7:\n" ++
    sqr_x4_x7_body ++
    "b " ++ L ++ "fe_reduce_fast\n" ++

    // fe_sqr_n_core(x0..x3 inout, x26 = count >= 1, x28 = fold).
    // Keeps all limbs in registers across all iterations, canonicalizes once on exit.
    ".p2align 4\n" ++
    L ++ "fe_sqr_n_core:\n" ++
    "1:\n" ++
    "mov x4, x0\n" ++
    "mov x5, x1\n" ++
    "mov x6, x2\n" ++
    "mov x7, x3\n" ++
    sqr_x4_x7_body ++
    solinas_fold_to_256_core ++
    "b.cs 2f\n" ++
    "3:\n" ++
    "subs x26, x26, #1\n" ++
    "b.ne 1b\n" ++
    "cmn x3, #1\n" ++
    "b.eq 4f\n" ++
    "ret\n" ++
    "2:\n" ++
    "adds x0, x0, x28\n" ++
    "adcs x1, x1, xzr\n" ++
    "adcs x2, x2, xzr\n" ++
    "adc x3, x3, xzr\n" ++
    "b 3b\n" ++
    "4:\n" ++
    canonicalize_x0_x3 ++
    "ret\n" ++

    // load_neg_to_buf(x0 = src*, x1 = dst*): writes (-src mod p) to dst*.
    // Leaf helper; clobbers x4..x9.
    ".p2align 4\n" ++
    L ++ "load_neg_to_buf:\n" ++
    "ldp x4, x5, [x0, #0]\n" ++
    "ldp x6, x7, [x0, #16]\n" ++
    "orr x8, x4, x5\n" ++
    "orr x9, x6, x7\n" ++
    "orr x8, x8, x9\n" ++
    "cbz x8, 2f\n" ++
    "neg x8, x28\n" ++
    "mov x9, #-1\n" ++
    "subs x4, x8, x4\n" ++
    "sbcs x5, x9, x5\n" ++
    "sbcs x6, x9, x6\n" ++
    "sbc x7, x9, x7\n" ++
    "2:\n" ++
    "stp x4, x5, [x1, #0]\n" ++
    "stp x6, x7, [x1, #16]\n" ++
    "ret\n" ++

    // =========================================================================
    // Internal Jacobian point operations (x19 = pt: *[3][4]u64, x28 = fold)
    // Preserve x19..x28, x29; save/restore x30.
    // =========================================================================

    // ec_double_pt(x19 = pt): 3M + 4S in place.
    // Frame (176 bytes): [0]=yy, [32]=l, [64]=t, [96]=2t, [128]=t-x', [160]=x29,x30
    ".p2align 4\n" ++
    L ++ "ec_double_pt:\n" ++
    "ldp x0, x1, [x19, #64]\n" ++
    "ldp x2, x3, [x19, #80]\n" ++
    "orr x4, x0, x1\n" ++
    "orr x5, x2, x3\n" ++
    "orr x4, x4, x5\n" ++
    "cbz x4, 9f\n" ++
    "ldp x0, x1, [x19, #32]\n" ++
    "ldp x2, x3, [x19, #48]\n" ++
    "orr x4, x0, x1\n" ++
    "orr x5, x2, x3\n" ++
    "orr x4, x4, x5\n" ++
    "cbz x4, 9f\n" ++
    "sub sp, sp, #176\n" ++
    "stp x29, x30, [sp, #160]\n" ++
    // yy = Y^2 -> [sp, #0]
    "bl " ++ L ++ "fe_sqr_reg\n" ++
    st4("sp", "0", "16") ++
    // xx = X^2, l = (3/2)*xx -> [sp, #32]
    "mov x0, x19\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    mul_three_halves_x0_mod_p ++
    st4("sp", "32", "48") ++
    // t = X * yy -> [sp, #64], 2t -> [sp, #96]
    "mov x0, x19\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "64", "80") ++
    double_x0_mod_p ++
    st4("sp", "96", "112") ++
    // Z' = Y * Z -> [x19, #64]
    "add x0, x19, #32\n" ++
    "add x1, x19, #64\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x19", "64", "80") ++
    // X' = l^2 - 2t -> [x19, #0]
    "add x0, sp, #32\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    ld4_4("sp", "96", "112") ++
    sub_x0_x4_mod_p ++
    st4("x19", "0", "16") ++
    // t - X' -> [sp, #128]
    "mov x4, x0\n" ++
    "mov x5, x1\n" ++
    "mov x6, x2\n" ++
    "mov x7, x3\n" ++
    ld4_0("sp", "64", "80") ++
    sub_x0_x4_mod_p ++
    st4("sp", "128", "144") ++
    // yyyy = yy^2 -> [sp, #0]
    "mov x0, sp\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    st4("sp", "0", "16") ++
    // Y' = l * (t - X') - yyyy -> [x19, #32]
    "add x0, sp, #32\n" ++
    "add x1, sp, #128\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    ld4_4("sp", "0", "16") ++
    sub_x0_x4_mod_p ++
    st4("x19", "32", "48") ++
    "ldp x29, x30, [sp, #160]\n" ++
    "add sp, sp, #176\n" ++
    "ret\n" ++
    "9:\n" ++
    zero_pt_x19 ++
    "ret\n" ++

    // ec_add_xy_pt(x19 = pt, x0 = x*, x1 = y*): 8M + 3S mixed addition.
    // Frame (240 bytes):
    //   [0]=zz / hh / 2v+hhh, [32]=h, [64]=r, [96]=hhh / y1*hhh, [128]=v / v-x',
    //   [160]=y*z / r^2, [192]=x_ptr, [200]=y_ptr, [208]=gz_ptr, [224]=x29,x30
    ".p2align 4\n" ++
    L ++ "ec_add_xy_pt:\n" ++
    "ldp x4, x5, [x19, #64]\n" ++
    "ldp x6, x7, [x19, #80]\n" ++
    "orr x8, x4, x5\n" ++
    "orr x9, x6, x7\n" ++
    "orr x8, x8, x9\n" ++
    "cbz x8, 11f\n" ++
    "sub sp, sp, #240\n" ++
    "stp x29, x30, [sp, #224]\n" ++
    "stp x0, x1, [sp, #192]\n" ++
    // zz = Z^2 -> [sp, #0] (x4..x7 already hold Z!)
    "bl " ++ L ++ "fe_sqr_x4_x7\n" ++
    st4("sp", "0", "16") ++
    // y*Z -> [sp, #160]
    "ldr x0, [sp, #200]\n" ++
    "add x1, x19, #64\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "160", "176") ++
    // h = x*zz - X1 -> [sp, #32]
    "ldr x0, [sp, #192]\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    ld4_4("x19", "0", "16") ++
    sub_x0_x4_mod_p ++
    st4("sp", "32", "48") ++
    // r = (y*Z)*zz - Y1 -> [sp, #64]
    "add x0, sp, #160\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    ld4_4("x19", "32", "48") ++
    sub_x0_x4_mod_p ++
    st4("sp", "64", "80") ++
    // Check h == 0
    "ldp x4, x5, [sp, #32]\n" ++
    "ldp x6, x7, [sp, #48]\n" ++
    "orr x8, x4, x5\n" ++
    "orr x9, x6, x7\n" ++
    "orr x8, x8, x9\n" ++
    "cbnz x8, 13f\n" ++
    "b " ++ L ++ "ec_add_zero_h\n" ++
    "13:\n" ++
    "b " ++ L ++ "ec_add_scaled_tail\n" ++
    "11:\n" ++
    // pt is infinity: pt = (x, y, 1)
    "ldp x4, x5, [x0, #0]\n" ++
    "ldp x6, x7, [x0, #16]\n" ++
    "stp x4, x5, [x19, #0]\n" ++
    "stp x6, x7, [x19, #16]\n" ++
    "ldp x4, x5, [x1, #0]\n" ++
    "ldp x6, x7, [x1, #16]\n" ++
    "stp x4, x5, [x19, #32]\n" ++
    "stp x6, x7, [x19, #48]\n" ++
    "mov x4, #1\n" ++
    "stp x4, xzr, [x19, #64]\n" ++
    "stp xzr, xzr, [x19, #80]\n" ++
    "ret\n" ++
    ".p2align 4\n" ++
    L ++ "ec_add_scaled_tail:\n" ++
    // hh = h^2 -> [sp, #0] (x4..x7 already hold h!)
    "bl " ++ L ++ "fe_sqr_x4_x7\n" ++
    st4("sp", "0", "16") ++
    // r^2 -> [sp, #160]
    "add x0, sp, #64\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    st4("sp", "160", "176") ++
    // hhh = h * hh -> [sp, #96]
    "add x0, sp, #32\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "96", "112") ++
    // Z' = Z * h -> [x19, #64]
    "add x0, x19, #64\n" ++
    "add x1, sp, #32\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x19", "64", "80") ++
    // v = X1 * hh -> [sp, #128]; compute 2v + hhh -> [sp, #0]
    "mov x0, x19\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "128", "144") ++
    double_x0_mod_p ++
    ld4_4("sp", "96", "112") ++
    add_x0_x4_mod_p ++
    st4("sp", "0", "16") ++
    // Y1 * hhh -> [sp, #96]
    "add x0, x19, #32\n" ++
    "add x1, sp, #96\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "96", "112") ++
    // X' = r^2 - (2v + hhh) -> [x19, #0]
    ld4_0("sp", "160", "176") ++
    ld4_4("sp", "0", "16") ++
    sub_x0_x4_mod_p ++
    st4("x19", "0", "16") ++
    // v - X' -> [sp, #128]
    "mov x4, x0\n" ++
    "mov x5, x1\n" ++
    "mov x6, x2\n" ++
    "mov x7, x3\n" ++
    ld4_0("sp", "128", "144") ++
    sub_x0_x4_mod_p ++
    st4("sp", "128", "144") ++
    // Y' = r * (v - X') - Y1 * hhh -> [x19, #32]
    "add x0, sp, #64\n" ++
    "add x1, sp, #128\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    ld4_4("sp", "96", "112") ++
    sub_x0_x4_mod_p ++
    st4("x19", "32", "48") ++
    "ldp x29, x30, [sp, #224]\n" ++
    "add sp, sp, #240\n" ++
    "ret\n" ++
    ".p2align 4\n" ++
    L ++ "ec_add_zero_h:\n" ++
    // h == 0: if r == 0 double, else infinity.
    "ldp x4, x5, [sp, #64]\n" ++
    "ldp x6, x7, [sp, #80]\n" ++
    "orr x8, x4, x5\n" ++
    "orr x9, x6, x7\n" ++
    "orr x8, x8, x9\n" ++
    "ldp x29, x30, [sp, #224]\n" ++
    "add sp, sp, #240\n" ++
    "cbnz x8, 14f\n" ++
    "b " ++ L ++ "ec_double_pt\n" ++
    "14:\n" ++
    zero_pt_x19 ++
    "ret\n" ++

    // ec_add_xy_gz_pt(x19 = pt, x0 = x*, x1 = y*, x2 = gz*): 9M + 3S global-Z mixed addition.
    ".p2align 4\n" ++
    L ++ "ec_add_xy_gz_pt:\n" ++
    "sub sp, sp, #240\n" ++
    "stp x29, x30, [sp, #224]\n" ++
    "stp x0, x1, [sp, #192]\n" ++
    "str x2, [sp, #208]\n" ++
    "ldp x4, x5, [x19, #64]\n" ++
    "ldp x6, x7, [x19, #80]\n" ++
    "orr x8, x4, x5\n" ++
    "orr x9, x6, x7\n" ++
    "orr x8, x8, x9\n" ++
    "cbz x8, 21f\n" ++
    // z_eff = Z * gz -> [sp, #160], zz = z_eff^2 -> [sp, #0]
    "add x0, x19, #64\n" ++
    "mov x1, x2\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "160", "176") ++
    "bl " ++ L ++ "fe_sqr_reg\n" ++
    st4("sp", "0", "16") ++
    // y * z_eff -> [sp, #160]
    "ldr x0, [sp, #200]\n" ++
    "add x1, sp, #160\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "160", "176") ++
    // h = x * zz - X1 -> [sp, #32]
    "ldr x0, [sp, #192]\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    ld4_4("x19", "0", "16") ++
    sub_x0_x4_mod_p ++
    st4("sp", "32", "48") ++
    // r = (y * z_eff) * zz - Y1 -> [sp, #64]
    "add x0, sp, #160\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    ld4_4("x19", "32", "48") ++
    sub_x0_x4_mod_p ++
    st4("sp", "64", "80") ++
    // Check h == 0
    "ldp x4, x5, [sp, #32]\n" ++
    "ldp x6, x7, [sp, #48]\n" ++
    "orr x8, x4, x5\n" ++
    "orr x9, x6, x7\n" ++
    "orr x8, x8, x9\n" ++
    "cbnz x8, 22f\n" ++
    "b " ++ L ++ "ec_add_zero_h\n" ++
    "22:\n" ++
    "b " ++ L ++ "ec_add_scaled_tail\n" ++
    "21:\n" ++
    // pt is infinity: pt = (x * gz^2, y * gz^3, 1)
    "ldr x0, [sp, #208]\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    st4("sp", "0", "16") ++
    "mov x0, sp\n" ++
    "ldr x1, [sp, #208]\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "160", "176") ++
    "ldr x0, [sp, #192]\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x19", "0", "16") ++
    "ldr x0, [sp, #200]\n" ++
    "add x1, sp, #160\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x19", "32", "48") ++
    "mov x4, #1\n" ++
    "stp x4, xzr, [x19, #64]\n" ++
    "stp xzr, xzr, [x19, #80]\n" ++
    "ldp x29, x30, [sp, #224]\n" ++
    "add sp, sp, #240\n" ++
    "ret\n" ++

    // =========================================================================
    // Exported C ABI functions
    // =========================================================================

    // voltaire_secp256k1_arm64_fe_mul_limbs(x0=out, x1=a, x2=b)
    asmEntry("voltaire_secp256k1_arm64_fe_mul_limbs") ++
    "stp x29, x30, [sp, #-32]!\n" ++
    "stp x19, x28, [sp, #16]\n" ++
    "mov x19, x0\n" ++
    "mov x0, x1\n" ++
    "mov x1, x2\n" ++
    load_fold_x28 ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x19", "0", "16") ++
    "ldp x19, x28, [sp, #16]\n" ++
    "ldp x29, x30, [sp], #32\n" ++
    "ret\n" ++

    // voltaire_secp256k1_arm64_fe_sqr_limbs(x0=out, x1=a)
    asmEntry("voltaire_secp256k1_arm64_fe_sqr_limbs") ++
    "stp x29, x30, [sp, #-32]!\n" ++
    "stp x19, x28, [sp, #16]\n" ++
    "mov x19, x0\n" ++
    "mov x0, x1\n" ++
    load_fold_x28 ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    st4("x19", "0", "16") ++
    "ldp x19, x28, [sp, #16]\n" ++
    "ldp x29, x30, [sp], #32\n" ++
    "ret\n" ++

    // voltaire_secp256k1_arm64_fe_sqr_n(x0=inout, x1=n)
    asmEntry("voltaire_secp256k1_arm64_fe_sqr_n") ++
    "cbz x1, 91f\n" ++
    "stp x29, x30, [sp, #-48]!\n" ++
    "stp x19, x26, [sp, #16]\n" ++
    "str x28, [sp, #32]\n" ++
    "mov x19, x0\n" ++
    "mov x26, x1\n" ++
    load_fold_x28 ++
    ld4_0("x19", "0", "16") ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("x19", "0", "16") ++
    "ldr x28, [sp, #32]\n" ++
    "ldp x19, x26, [sp, #16]\n" ++
    "ldp x29, x30, [sp], #48\n" ++
    "91:\n" ++
    "ret\n" ++

    // voltaire_secp256k1_arm64_fe_sqrt(x0=a*, x1=out*) bool
    // Addition chain for a^((p+1)/4) mod p + root^2 == a check.
    // Stack (256 bytes): [0]=a, [32]=x2, [64]=x3, [96]=x11/x88, [128]=x22, [160]=x44, [192]=tmp, [224]=x29,x30, [240]=x19,x26, ...
    asmEntry("voltaire_secp256k1_arm64_fe_sqrt") ++
    "sub sp, sp, #272\n" ++
    "stp x29, x30, [sp, #224]\n" ++
    "stp x19, x26, [sp, #240]\n" ++
    "str x28, [sp, #256]\n" ++
    "mov x19, x1\n" ++
    load_fold_x28 ++
    ld4_0("x0", "0", "16") ++
    st4("sp", "0", "16") ++
    // x2 = a^2 * a -> [sp, #32]
    "bl " ++ L ++ "fe_sqr_reg\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "32", "48") ++
    // x3 = x2^2 * a -> [sp, #64]
    "bl " ++ L ++ "fe_sqr_reg\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "mov x1, sp\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "64", "80") ++
    // x6 = x3^(2^3) * x3
    "mov x26, #3\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #64\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    // x9 = x6^(2^3) * x3
    "mov x26, #3\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #64\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    // x11 = x9^(2^2) * x2 -> [sp, #96]
    "mov x26, #2\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #32\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "96", "112") ++
    // x22 = x11^(2^11) * x11 -> [sp, #128]
    "mov x26, #11\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #96\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "128", "144") ++
    // x44 = x22^(2^22) * x22 -> [sp, #160]
    "mov x26, #22\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #128\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "160", "176") ++
    // x88 = x44^(2^44) * x44 -> [sp, #96]
    "mov x26, #44\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #160\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "96", "112") ++
    // x176 = x88^(2^88) * x88
    "mov x26, #88\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #96\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    // x220 = x176^(2^44) * x44
    "mov x26, #44\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #160\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    // x223 = x220^(2^3) * x3
    "mov x26, #3\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #64\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    // prefix = x223^(2^23) * x22
    "mov x26, #23\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #128\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    // t = prefix^(2^6) * x2
    "mov x26, #6\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("sp", "192", "208") ++
    "add x0, sp, #192\n" ++
    "add x1, sp, #32\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    // root = t^(2^2) -> out*
    "mov x26, #2\n" ++
    "bl " ++ L ++ "fe_sqr_n_core\n" ++
    st4("x19", "0", "16") ++
    // Check root^2 == a
    "bl " ++ L ++ "fe_sqr_reg\n" ++
    ld4_4("sp", "0", "16") ++
    "eor x0, x0, x4\n" ++
    "eor x1, x1, x5\n" ++
    "eor x2, x2, x6\n" ++
    "eor x3, x3, x7\n" ++
    "orr x0, x0, x1\n" ++
    "orr x2, x2, x3\n" ++
    "orr x0, x0, x2\n" ++
    "cmp x0, #0\n" ++
    "cset x0, eq\n" ++
    "ldr x28, [sp, #256]\n" ++
    "ldp x19, x26, [sp, #240]\n" ++
    "ldp x29, x30, [sp, #224]\n" ++
    "add sp, sp, #272\n" ++
    "ret\n" ++

    // voltaire_secp256k1_arm64_build_odd_multiples(x0=x0*, x1=y0*, x2=table*, x3=endo_x*, x4=gz_out*, x5=beta*) bool
    // Callee-saved regs: x19=x0*, x20=y0*, x21=table*, x22=endo_x*, x23=gz_out*, x24=beta*, x25=loop idx, x28=fold
    // Frame pointer x29 = sp + 640 (all ldp/stp offsets stay strictly in [-512, 504]):
    //   [sp, #0..255]    zr[0..7] (32B each)
    //   [sp, #256..287]  step_x
    //   [sp, #288..319]  step_y
    //   [sp, #320..351]  cur_x
    //   [sp, #352..383]  cur_y
    //   [sp, #384..415]  h
    //   [sp, #416..447]  r
    //   [sp, #448..479]  hh / cur_entry_ptr
    //   [sp, #480..511]  hhh
    //   [x29, #-128..-97] v
    //   [x29, #-96..-65]  l / r^2 / zs
    //   [x29, #-64..-33]  yy / t-step_x / v-nx / zs^2
    //   [x29, #-32..-1]   cur_y*hhh / zs^3
    //   [x29, #0..79]     saved x29, x30, x19..x25, x28
    asmEntry("voltaire_secp256k1_arm64_build_odd_multiples") ++
    "stp x29, x30, [sp, #-80]!\n" ++
    "mov x29, sp\n" ++
    "stp x19, x20, [x29, #16]\n" ++
    "stp x21, x22, [x29, #32]\n" ++
    "stp x23, x24, [x29, #48]\n" ++
    "stp x25, x28, [x29, #64]\n" ++
    "sub sp, sp, #640\n" ++
    "mov x19, x0\n" ++
    "mov x20, x1\n" ++
    "mov x21, x2\n" ++
    "mov x22, x3\n" ++
    "mov x23, x4\n" ++
    "mov x24, x5\n" ++
    load_fold_x28 ++
    // l = (3/2) * x0^2 -> [x29, #-96]
    "mov x0, x19\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    mul_three_halves_x0_mod_p ++
    st4("x29", "-96", "-80") ++
    // yy = y0^2 -> [x29, #-64]
    "mov x0, x20\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    st4("x29", "-64", "-48") ++
    // t = x0 * yy -> cur_x [sp, #320] & table[0].x
    "mov x0, x19\n" ++
    "sub x1, x29, #64\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "320", "336") ++
    st4("x21", "0", "16") ++
    // yyyy = yy^2 -> cur_y [sp, #352] & table[0].y
    "sub x0, x29, #64\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    st4("sp", "352", "368") ++
    st4("x21", "32", "48") ++
    // step_x = l^2 - 2*t -> [sp, #256]
    "sub x0, x29, #96\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    ld4_4("sp", "320", "336") ++
    sub_x0_x4_mod_p ++
    ld4_4("sp", "320", "336") ++
    sub_x0_x4_mod_p ++
    st4("sp", "256", "272") ++
    // t - step_x -> [x29, #-64]
    "mov x4, x0\n" ++
    "mov x5, x1\n" ++
    "mov x6, x2\n" ++
    "mov x7, x3\n" ++
    ld4_0("sp", "320", "336") ++
    sub_x0_x4_mod_p ++
    st4("x29", "-64", "-48") ++
    // step_y = l * (t - step_x) - yyyy -> [sp, #288]
    "sub x0, x29, #96\n" ++
    "sub x1, x29, #64\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    ld4_4("sp", "352", "368") ++
    sub_x0_x4_mod_p ++
    st4("sp", "288", "304") ++
    // Loop idx = 1..7
    "mov x25, #1\n" ++
    "40:\n" ++
    // h = step_x - cur_x; abort if 0
    ld4_0("sp", "256", "272") ++
    ld4_4("sp", "320", "336") ++
    sub_x0_x4_mod_p ++
    "orr x8, x0, x1\n" ++
    "orr x9, x2, x3\n" ++
    "orr x8, x8, x9\n" ++
    "cbz x8, 49f\n" ++
    st4("sp", "384", "400") ++
    "lsl x10, x25, #5\n" ++
    "add x10, sp, x10\n" ++
    st4("x10", "0", "16") ++
    // r = step_y - cur_y -> [sp, #416]
    ld4_0("sp", "288", "304") ++
    ld4_4("sp", "352", "368") ++
    sub_x0_x4_mod_p ++
    st4("sp", "416", "432") ++
    // hh = h^2 -> [sp, #448]
    "add x0, sp, #384\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    st4("sp", "448", "464") ++
    // r^2 -> [x29, #-96]
    "add x0, sp, #416\n" ++
    "bl " ++ L ++ "fe_sqr_core\n" ++
    st4("x29", "-96", "-80") ++
    // hhh = h * hh -> [sp, #480]
    "add x0, sp, #384\n" ++
    "add x1, sp, #448\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "480", "496") ++
    // v = cur_x * hh -> [x29, #-128]
    "add x0, sp, #320\n" ++
    "add x1, sp, #448\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x29", "-128", "-112") ++
    // cur_y * hhh -> [x29, #-32]
    "add x0, sp, #352\n" ++
    "add x1, sp, #480\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x29", "-32", "-16") ++
    // nx = r^2 - hhh - 2*v -> cur_x [sp, #320] & table[idx].x
    ld4_0("x29", "-96", "-80") ++
    ld4_4("sp", "480", "496") ++
    sub_x0_x4_mod_p ++
    ld4_4("x29", "-128", "-112") ++
    sub_x0_x4_mod_p ++
    ld4_4("x29", "-128", "-112") ++
    sub_x0_x4_mod_p ++
    st4("sp", "320", "336") ++
    "add x10, x21, x25, lsl #6\n" ++
    st4("x10", "0", "16") ++
    // v - nx -> [x29, #-64]
    "mov x4, x0\n" ++
    "mov x5, x1\n" ++
    "mov x6, x2\n" ++
    "mov x7, x3\n" ++
    ld4_0("x29", "-128", "-112") ++
    sub_x0_x4_mod_p ++
    st4("x29", "-64", "-48") ++
    // ny = r * (v - nx) - cur_y*hhh -> cur_y [sp, #352] & table[idx].y
    "add x0, sp, #416\n" ++
    "sub x1, x29, #64\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    ld4_4("x29", "-32", "-16") ++
    sub_x0_x4_mod_p ++
    st4("sp", "352", "368") ++
    "add x10, x21, x25, lsl #6\n" ++
    st4("x10", "32", "48") ++
    "cmp x25, #7\n" ++
    "b.eq 41f\n" ++
    // step_x = v + hhh -> [sp, #256]
    ld4_0("x29", "-128", "-112") ++
    ld4_4("sp", "480", "496") ++
    add_x0_x4_mod_p ++
    st4("sp", "256", "272") ++
    // step_y = step_y * hhh -> [sp, #288]
    "add x0, sp, #288\n" ++
    "add x1, sp, #480\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "288", "304") ++
    "add x25, x25, #1\n" ++
    "b 40b\n" ++
    "41:\n" ++
    // endo_x[7] = table[7].x * beta
    "add x0, x21, #448\n" ++
    "mov x1, x24\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x22", "224", "240") ++
    // Backward Z-scaling: zs = 1 -> [x29, #-96]; k = 6..0
    "mov x0, #1\n" ++
    "stp x0, xzr, [x29, #-96]\n" ++
    "stp xzr, xzr, [x29, #-80]\n" ++
    "mov x25, #6\n" ++
    "42:\n" ++
    // zs = zs * zr[k + 1] -> [x29, #-96]
    "sub x0, x29, #96\n" ++
    "add x1, x25, #1\n" ++
    "lsl x1, x1, #5\n" ++
    "add x1, sp, x1\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x29", "-96", "-80") ++
    // zs2 = zs^2 -> [x29, #-64]
    "bl " ++ L ++ "fe_sqr_reg\n" ++
    st4("x29", "-64", "-48") ++
    // zs3 = zs2 * zs -> [x29, #-32]
    "sub x0, x29, #64\n" ++
    "sub x1, x29, #96\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x29", "-32", "-16") ++
    // table[k].x = table[k].x * zs2
    "add x0, x21, x25, lsl #6\n" ++
    "str x0, [sp, #448]\n" ++
    "sub x1, x29, #64\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    "ldr x10, [sp, #448]\n" ++
    st4("x10", "0", "16") ++
    // endo_x[k] = table[k].x * beta
    "mov x0, x10\n" ++
    "mov x1, x24\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    "add x10, x22, x25, lsl #5\n" ++
    st4("x10", "0", "16") ++
    // table[k].y = table[k].y * zs3
    "ldr x0, [sp, #448]\n" ++
    "add x0, x0, #32\n" ++
    "sub x1, x29, #32\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    "ldr x10, [sp, #448]\n" ++
    st4("x10", "32", "48") ++
    "subs x25, x25, #1\n" ++
    "b.pl 42b\n" ++
    // gz_out = y0 * zs
    "mov x0, x20\n" ++
    "sub x1, x29, #96\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("x23", "0", "16") ++
    "mov x0, #1\n" ++
    "b 50f\n" ++
    "49:\n" ++
    "mov x0, #0\n" ++
    "50:\n" ++
    "mov sp, x29\n" ++
    "ldp x25, x28, [x29, #64]\n" ++
    "ldp x23, x24, [x29, #48]\n" ++
    "ldp x21, x22, [x29, #32]\n" ++
    "ldp x19, x20, [x29, #16]\n" ++
    "ldp x29, x30, [sp], #80\n" ++
    "ret\n" ++

    // voltaire_secp256k1_arm64_ec_glv_loop(
    //   x0=pt, x1=gz, x2=ptable, x3=endo_x, x4=gen_tbl, x5=dg0, x6=dg1, x7=dp0,
    //   [sp_in+0]=dp1, [sp_in+8]=len)
    // Callee-saved regs:
    //   x19=pt, x20=gz, x21=ptable, x22=endo_x, x23=gen_tbl,
    //   x24=dg0, x25=dg1, x26=len (loop i), x27=dp0, x28=fold
    // Local stack (224 bytes; caller stack args at [sp + 224], [sp + 232]):
    //   [0..31]   tmp_x (beta * entry.x)
    //   [32..63]  tmp_y (negated y)
    //   [64..71]  dp1
    //   [72..79]  saved entry_ptr
    //   [80..87]  saved digit
    //   [96..127] beta
    //   [128..223] saved x19..x30 (96 bytes: 6 pairs)
    asmEntry("voltaire_secp256k1_arm64_ec_glv_loop") ++
    "sub sp, sp, #224\n" ++
    "stp x29, x30, [sp, #128]\n" ++
    "stp x19, x20, [sp, #144]\n" ++
    "stp x21, x22, [sp, #160]\n" ++
    "stp x23, x24, [sp, #176]\n" ++
    "stp x25, x26, [sp, #192]\n" ++
    "stp x27, x28, [sp, #208]\n" ++
    "mov x19, x0\n" ++
    "mov x20, x1\n" ++
    "mov x21, x2\n" ++
    "mov x22, x3\n" ++
    "mov x23, x4\n" ++
    "mov x24, x5\n" ++
    "mov x25, x6\n" ++
    "mov x27, x7\n" ++
    "ldr x8, [sp, #224]\n" ++
    "str x8, [sp, #64]\n" ++
    "ldr x26, [sp, #232]\n" ++
    "cbz x26, 99f\n" ++
    load_fold_x28 ++
    // Materialize secp256k1 beta at [sp, #96..127] (execute-only / PIC safe).
    "movz x8, #0x01EE\n" ++
    "movk x8, #0x7195, lsl #16\n" ++
    "movk x8, #0x6C28, lsl #32\n" ++
    "movk x8, #0xC139, lsl #48\n" ++
    "movz x9, #0x8995\n" ++
    "movk x9, #0x12F5, lsl #16\n" ++
    "movk x9, #0x4975, lsl #32\n" ++
    "movk x9, #0x9CF0, lsl #48\n" ++
    "stp x8, x9, [sp, #96]\n" ++
    "movz x8, #0x34E9\n" ++
    "movk x8, #0xAC34, lsl #16\n" ++
    "movk x8, #0x479E, lsl #32\n" ++
    "movk x8, #0x6E64, lsl #48\n" ++
    "movz x9, #0x0710\n" ++
    "movk x9, #0x657C, lsl #16\n" ++
    "movk x9, #0x6A2B, lsl #32\n" ++
    "movk x9, #0x7AE9, lsl #48\n" ++
    "stp x8, x9, [sp, #112]\n" ++
    "30:\n" ++
    "sub x26, x26, #1\n" ++
    "bl " ++ L ++ "ec_double_pt\n" ++
    // dg0: i16 at [x24, x26, lsl #1]
    "ldrsh x8, [x24, x26, lsl #1]\n" ++
    "cbz x8, 31f\n" ++
    "cmp x8, #0\n" ++
    "cneg x9, x8, lt\n" ++
    "lsr x9, x9, #1\n" ++
    "add x0, x23, x9, lsl #6\n" ++
    "b.lt 301f\n" ++
    "add x1, x0, #32\n" ++
    "mov x2, x20\n" ++
    "bl " ++ L ++ "ec_add_xy_gz_pt\n" ++
    "b 31f\n" ++
    "301:\n" ++
    "str x0, [sp, #72]\n" ++
    "add x0, x0, #32\n" ++
    "add x1, sp, #32\n" ++
    "bl " ++ L ++ "load_neg_to_buf\n" ++
    "ldr x0, [sp, #72]\n" ++
    "add x1, sp, #32\n" ++
    "mov x2, x20\n" ++
    "bl " ++ L ++ "ec_add_xy_gz_pt\n" ++
    "31:\n" ++
    // dg1: i16 at [x25, x26, lsl #1]
    "ldrsh x8, [x25, x26, lsl #1]\n" ++
    "cbz x8, 32f\n" ++
    "cmp x8, #0\n" ++
    "cneg x9, x8, lt\n" ++
    "lsr x9, x9, #1\n" ++
    "add x0, x23, x9, lsl #6\n" ++
    "stp x0, x8, [sp, #72]\n" ++
    "add x1, sp, #96\n" ++
    "bl " ++ L ++ "fe_mul_core\n" ++
    st4("sp", "0", "16") ++
    "ldp x9, x8, [sp, #72]\n" ++
    "add x1, x9, #32\n" ++
    "tbnz x8, #63, 311f\n" ++
    "mov x0, sp\n" ++
    "mov x2, x20\n" ++
    "bl " ++ L ++ "ec_add_xy_gz_pt\n" ++
    "b 32f\n" ++
    "311:\n" ++
    "mov x0, x1\n" ++
    "add x1, sp, #32\n" ++
    "bl " ++ L ++ "load_neg_to_buf\n" ++
    "mov x0, sp\n" ++
    "add x1, sp, #32\n" ++
    "mov x2, x20\n" ++
    "bl " ++ L ++ "ec_add_xy_gz_pt\n" ++
    "32:\n" ++
    // dp0: i8 at [x27, x26]
    "ldrsb x8, [x27, x26]\n" ++
    "cbz x8, 33f\n" ++
    "cmp x8, #0\n" ++
    "cneg x9, x8, lt\n" ++
    "lsr x9, x9, #1\n" ++
    "add x0, x21, x9, lsl #6\n" ++
    "b.lt 321f\n" ++
    "add x1, x0, #32\n" ++
    "bl " ++ L ++ "ec_add_xy_pt\n" ++
    "b 33f\n" ++
    "321:\n" ++
    "str x0, [sp, #72]\n" ++
    "add x0, x0, #32\n" ++
    "add x1, sp, #32\n" ++
    "bl " ++ L ++ "load_neg_to_buf\n" ++
    "ldr x0, [sp, #72]\n" ++
    "add x1, sp, #32\n" ++
    "bl " ++ L ++ "ec_add_xy_pt\n" ++
    "33:\n" ++
    // dp1: i8 at [[sp, #64], x26]
    "ldr x10, [sp, #64]\n" ++
    "ldrsb x8, [x10, x26]\n" ++
    "cbz x8, 34f\n" ++
    "cmp x8, #0\n" ++
    "cneg x9, x8, lt\n" ++
    "lsr x9, x9, #1\n" ++
    "add x0, x22, x9, lsl #5\n" ++
    "add x1, x21, x9, lsl #6\n" ++
    "add x1, x1, #32\n" ++
    "b.lt 331f\n" ++
    "bl " ++ L ++ "ec_add_xy_pt\n" ++
    "b 34f\n" ++
    "331:\n" ++
    "str x0, [sp, #72]\n" ++
    "mov x0, x1\n" ++
    "add x1, sp, #32\n" ++
    "bl " ++ L ++ "load_neg_to_buf\n" ++
    "ldr x0, [sp, #72]\n" ++
    "add x1, sp, #32\n" ++
    "bl " ++ L ++ "ec_add_xy_pt\n" ++
    "34:\n" ++
    "cbnz x26, 30b\n" ++
    "99:\n" ++
    "ldp x27, x28, [sp, #208]\n" ++
    "ldp x25, x26, [sp, #192]\n" ++
    "ldp x23, x24, [sp, #176]\n" ++
    "ldp x21, x22, [sp, #160]\n" ++
    "ldp x19, x20, [sp, #144]\n" ++
    "ldp x29, x30, [sp, #128]\n" ++
    "add sp, sp, #224\n" ++
    "ret\n";

comptime {
    if (enabled) {
        asm (arm64_kernels_asm);
    }
}

extern fn voltaire_secp256k1_arm64_fe_mul_limbs(out: *[4]u64, a: *const [4]u64, b: *const [4]u64) callconv(.c) void;
extern fn voltaire_secp256k1_arm64_fe_sqr_limbs(out: *[4]u64, a: *const [4]u64) callconv(.c) void;
extern fn voltaire_secp256k1_arm64_fe_sqr_n(inout: *[4]u64, n: usize) callconv(.c) void;
extern fn voltaire_secp256k1_arm64_fe_sqrt(a: *const [4]u64, out: *[4]u64) callconv(.c) bool;
extern fn voltaire_secp256k1_arm64_build_odd_multiples(
    x0: *const [4]u64,
    y0: *const [4]u64,
    table: *[8][2][4]u64,
    endo_x: *[8][4]u64,
    gz_out: *[4]u64,
    beta: *const [4]u64,
) callconv(.c) bool;
extern fn voltaire_secp256k1_arm64_ec_glv_loop(
    pt: *[3][4]u64,
    gz: *const [4]u64,
    ptable: *const [8][2][4]u64,
    endo_x: *const [8][4]u64,
    gen_tbl: *const anyopaque,
    dg0: [*]const i16,
    dg1: [*]const i16,
    dp0: [*]const i8,
    dp1: [*]const i8,
    len: usize,
) callconv(.c) void;

pub inline fn u256ToLimbs(a: u256) [4]u64 {
    return .{
        @truncate(a),
        @truncate(a >> 64),
        @truncate(a >> 128),
        @truncate(a >> 192),
    };
}

pub inline fn limbsToU256(l: [4]u64) u256 {
    return @as(u256, l[0]) |
        (@as(u256, l[1]) << 64) |
        (@as(u256, l[2]) << 128) |
        (@as(u256, l[3]) << 192);
}

/// Multiplies two 4-limb field elements modulo `p` using AArch64 assembly.
pub inline fn feMulLimbs(a: *const [4]u64, b: *const [4]u64) [4]u64 {
    var out: [4]u64 = undefined;
    voltaire_secp256k1_arm64_fe_mul_limbs(&out, a, b);
    return out;
}

/// Multiplies two `u256` field elements modulo `p` using AArch64 assembly.
pub inline fn feMul(a: u256, b: u256) u256 {
    const al = u256ToLimbs(a);
    const bl = u256ToLimbs(b);
    return limbsToU256(feMulLimbs(&al, &bl));
}

/// Squares a 4-limb field element modulo `p` using 10-mul AArch64 assembly.
pub inline fn feSqrLimbs(a: *const [4]u64) [4]u64 {
    var out: [4]u64 = undefined;
    voltaire_secp256k1_arm64_fe_sqr_limbs(&out, a);
    return out;
}

/// Squares a `u256` field element modulo `p` using 10-mul AArch64 assembly.
pub inline fn feSqr(a: u256) u256 {
    const al = u256ToLimbs(a);
    return limbsToU256(feSqrLimbs(&al));
}

/// Squares `a` `n` times modulo `p` in registers using AArch64 assembly.
pub inline fn feSqrN(a: u256, n: usize) u256 {
    if (n == 0) return a;
    var cur = u256ToLimbs(a);
    voltaire_secp256k1_arm64_fe_sqr_n(&cur, n);
    return limbsToU256(cur);
}

/// Returns a canonical square root of `a` mod `p`, or null when `a` is a non-residue.
pub inline fn feSqrt(a: u256) ?u256 {
    const a_limbs = u256ToLimbs(a);
    var root: [4]u64 = undefined;
    if (!voltaire_secp256k1_arm64_fe_sqrt(&a_limbs, &root)) return null;
    return limbsToU256(root);
}

/// Builds odd multiples `(2i+1)*P` sharing a common Jacobian factor returned in `gz_out`,
/// plus `endo_x[i] = beta * table[i].x mod p`. Returns `false` if stepping meets infinity.
pub inline fn buildOddMultiples(
    x0: *const [4]u64,
    y0: *const [4]u64,
    table: *[8][2][4]u64,
    endo_x: *[8][4]u64,
    gz_out: *[4]u64,
    beta: *const [4]u64,
) bool {
    return voltaire_secp256k1_arm64_build_odd_multiples(x0, y0, table, endo_x, gz_out, beta);
}

/// Executes the 4-stream GLV double-and-add wNAF loop in `pt` (`[X, Y, Z]` with shared `gz`).
pub inline fn ecGlvLoop(
    pt: *[3][4]u64,
    gz: *const [4]u64,
    ptable: *const [8][2][4]u64,
    endo_x: *const [8][4]u64,
    gen_tbl: *const anyopaque,
    dg0: [*]const i16,
    dg1: [*]const i16,
    dp0: [*]const i8,
    dp1: [*]const i8,
    len: usize,
) void {
    voltaire_secp256k1_arm64_ec_glv_loop(pt, gz, ptable, endo_x, gen_tbl, dg0, dg1, dp0, dp1, len);
}

test "arm64 limb packing and secp256k1 field kernels match wide arithmetic" {
    const max: u256 = std.math.maxInt(u256);
    for ([_]u256{ 0, 1, 0x1000003D1, (1 << 128) - 1, max }) |v| {
        try std.testing.expectEqual(v, limbsToU256(u256ToLimbs(v)));
    }
    if (comptime enabled) {
        const p: u512 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F;
        const p_u256: u256 = @intCast(p);
        const fold: u256 = 0x1000003D1;
        const edges = [_]u256{
            0,
            1,
            2,
            fold,
            fold - 1,
            p_u256 - 1,
            p_u256,
            p_u256 + 1,
            max,
            max - 1,
            max - fold,
            1 << 255,
            (1 << 255) - 1,
            (1 << 128) - 1,
            (1 << 192) - 1,
            std.math.maxInt(u64),
            0xFFFFFFFFFFFFFFFF0000000000000000FFFFFFFFFFFFFFFF0000000000000000,
        };
        for (edges) |a| {
            const al = u256ToLimbs(a);
            const expected_sq: u256 = @intCast((@as(u512, a) * a) % p);
            try std.testing.expectEqual(expected_sq, limbsToU256(feSqrLimbs(&al)));
            try std.testing.expectEqual(expected_sq, feSqrN(a, 1));
            const expected_sq2: u256 = @intCast((@as(u512, expected_sq) * expected_sq) % p);
            try std.testing.expectEqual(expected_sq2, feSqrN(a, 2));
            for (edges) |b| {
                const bl = u256ToLimbs(b);
                try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) * b) % p)), limbsToU256(feMulLimbs(&al, &bl)));
            }
        }
        try std.testing.expectEqual(max, feSqrN(max, 0));
        try std.testing.expectEqual(@as(?u256, 0), feSqrt(0));
        try std.testing.expectEqual(@as(?u256, null), feSqrt(p_u256 - 1));

        // Seeded fuzz across dense, saturated, and near-modulus inputs.
        var prng = std.Random.DefaultPrng.init(0x61726d3634733235);
        const random = prng.random();
        for (0..4000) |i| {
            var a = random.int(u256);
            var b = random.int(u256);
            if (i % 5 == 1) a |= max << 128;
            if (i % 5 == 2) b = max - (b >> 200);
            if (i % 5 == 3) a = p_u256 - (a >> 220);
            if (i % 5 == 4) b = a;
            const al = u256ToLimbs(a);
            const bl = u256ToLimbs(b);
            try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) * b) % p)), limbsToU256(feMulLimbs(&al, &bl)));
            try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) * a) % p)), limbsToU256(feSqrLimbs(&al)));
            const n: usize = 1 + random.uintLessThan(usize, if (i % 40 == 0) 90 else 5);
            var expected_n = a;
            for (0..n) |_| expected_n = @intCast((@as(u512, expected_n) * expected_n) % p);
            try std.testing.expectEqual(expected_n, feSqrN(a, n));
            const a_mod = a % p_u256;
            const sq = feSqr(a_mod);
            const root = feSqrt(sq) orelse return error.TestUnexpectedResult;
            try std.testing.expect(root == a_mod or root == (if (a_mod == 0) 0 else p_u256 - a_mod));
        }
    }
}
