//! Fast variable-time NIST P-256 (`secp256r1`) ECDSA signature verification
//! for EIP-7951 / RIP-7212 (`P256VERIFY`, precompile `0x100`).
//!
//! Variable-time public-input verifier for consensus signature verification
//! (`h`, `r`, `s`, `qx`, `qy`). Do NOT use for secret-key signing.
//!
//! Design:
//! - Specialized P-256 Montgomery arithmetic (`-p^-1 mod 2^64 == 1`, zero-multiply
//!   shift-add reduction) with inline x86_64 ADX+BMI2 (`mulx`/`adcx`/`adox`) kernels
//!   and a portable Zig fallback for non-ADX/ARM64/WASM targets.
//! - Reuses variable-time Pornin/Bernstein-Yang 62-bit `secp256k1_modinv.inverse`
//!   for `s^-1 mod n` and Co-Z `global_z^-1 mod p`.
//! - Comptime-generated `w = 9` affine odd-multiple table for `G` (`256` points,
//!   16 KiB in `.rodata`, zero heap allocations, zero runtime init).
//! - Runtime Co-Z `w = 5` affine odd-multiple table for `Q` (`8` points, single
//!   modular inversion).
//! - Jacobian `a = -3` doubling (`3M + 5S`), mixed addition (`7M + 4S`), and
//!   Z-free verification (`acc.x == r * acc.z^2` or `(r + n) * acc.z^2`).

const std = @import("std");
const builtin = @import("builtin");
const modinv = @import("secp256k1_modinv.zig");
const p256_x64 = @import("p256_x64.zig");

/// True when building with LLVM for SysV x86_64 where ADX+BMI2 kernels can be
/// runtime-dispatched via CPUID (`isX64AdxAvailable()`).
pub const has_x64_adx: bool = p256_x64.enabled;

/// Runtime CPUID check for x86_64 ADX+BMI2 acceleration.
pub inline fn isX64AdxAvailable() bool {
    return p256_x64.isAvailable();
}

/// True when inline x86_64 add/sub/double assembly is available.
const has_x64_asm: bool = builtin.zig_backend == .stage2_llvm and
    builtin.mode != .small and
    builtin.cpu.arch == .x86_64 and
    builtin.cpu.arch.endian() == .little and
    (builtin.os.tag == .linux or builtin.os.tag == .macos);

/// True when AArch64 P-256 Montgomery assembly kernels are available.
pub const has_arm64_asm: bool = builtin.zig_backend == .stage2_llvm and
    builtin.mode != .small and
    builtin.cpu.arch == .aarch64 and
    builtin.cpu.arch.endian() == .little and
    (builtin.os.tag == .linux or builtin.os.tag == .macos);

/// NIST P-256 base field prime `p = 2^256 - 2^224 + 2^192 + 2^96 - 1`.
pub const P_U256: u256 = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff;
/// NIST P-256 scalar group order `n`.
pub const N_U256: u256 = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551;
/// Curve equation constant `b` (`y^2 = x^3 - 3x + b`).
const B_U256: u256 = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b;
/// Standard generator `G = (GX, GY)`.
const GX_U256: u256 = 0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296;
const GY_U256: u256 = 0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5;

const Limbs = [4]u64;

inline fn toLimbs(v: u256) Limbs {
    return .{
        @truncate(v),
        @truncate(v >> 64),
        @truncate(v >> 128),
        @truncate(v >> 192),
    };
}

inline fn fromLimbs(l: Limbs) u256 {
    return @as(u256, l[0]) |
        (@as(u256, l[1]) << 64) |
        (@as(u256, l[2]) << 128) |
        (@as(u256, l[3]) << 192);
}

inline fn isZero(a: Limbs) bool {
    return (a[0] | a[1] | a[2] | a[3]) == 0;
}

inline fn feEql(a: Limbs, b: Limbs) bool {
    return ((a[0] ^ b[0]) | (a[1] ^ b[1]) | (a[2] ^ b[2]) | (a[3] ^ b[3])) == 0;
}

const P_LIMBS: Limbs = toLimbs(P_U256);
const N_LIMBS: Limbs = toLimbs(N_U256);

const R_P_U256: u256 = @intCast((@as(u512, 1) << 256) % P_U256);
const R2_P_U256: u256 = @intCast((@as(u512, R_P_U256) * R_P_U256) % P_U256);
const R_P: Limbs = toLimbs(R_P_U256);
const R2_P: Limbs = toLimbs(R2_P_U256);
const B_MONT: Limbs = toLimbs(@intCast((@as(u512, B_U256) * R_P_U256) % P_U256));

const R_N_U256: u256 = @intCast((@as(u512, 1) << 256) % N_U256);
const R2_N: Limbs = toLimbs(@intCast((@as(u512, R_N_U256) * R_N_U256) % N_U256));

/// `-N^-1 mod 2^64` for Montgomery scalar multiplication mod `N`.
const N_INV64: u64 = blk: {
    const low: u64 = @truncate(N_U256);
    var inv: u64 = low;
    for (0..6) |_| inv *%= 2 -% low *% inv;
    break :blk 0 -% inv;
};

const W_G: u5 = 9;
const G_TABLE_LEN: usize = 1 << (W_G - 2); // 256 affine points (16 KiB)

const W_Q: u5 = 5;
const Q_TABLE_LEN: usize = 1 << (W_Q - 2); // 8 affine points (512 B)

const Aff = p256_x64.Aff;

const Jac = struct {
    x: Limbs,
    y: Limbs,
    z: Limbs,
    inf: bool,

    const INF: Jac = .{
        .x = .{ 0, 0, 0, 0 },
        .y = .{ 0, 0, 0, 0 },
        .z = .{ 0, 0, 0, 0 },
        .inf = true,
    };

    inline fn fromAff(p: Aff) Jac {
        return .{ .x = p.x, .y = p.y, .z = R_P, .inf = false };
    }
};

// ============================================================================
// Portable 256-bit Limb Helpers
// ============================================================================

inline fn add256(a: Limbs, b: Limbs) struct { Limbs, u1 } {
    const sum = @addWithOverflow(fromLimbs(a), fromLimbs(b));
    return .{ toLimbs(sum[0]), sum[1] };
}

inline fn sub256(a: Limbs, b: Limbs) struct { Limbs, u1 } {
    const diff = @subWithOverflow(fromLimbs(a), fromLimbs(b));
    return .{ toLimbs(diff[0]), diff[1] };
}

inline fn mac(a: u64, b: u64, acc: u64, carry: u64) struct { u64, u64 } {
    const wide = @as(u128, a) * @as(u128, b) + @as(u128, acc) + @as(u128, carry);
    return .{ @truncate(wide), @truncate(wide >> 64) };
}

// ============================================================================
// P-256 Base Field Fp (Montgomery Domain: x_mont = x * 2^256 mod p)
// ============================================================================

inline fn feAdd(a: Limbs, b: Limbs) Limbs {
    if (comptime has_x64_asm) {
        var a0 = a[0];
        var a1 = a[1];
        var a2 = a[2];
        var a3 = a[3];
        var t0 = b[0];
        var t1 = b[1];
        var t2 = b[2];
        var t3 = b[3];
        var c: u64 = undefined;
        var tmp: u64 = undefined;
        asm (
            \\addq %[t0], %[a0]
            \\adcq %[t1], %[a1]
            \\adcq %[t2], %[a2]
            \\adcq %[t3], %[a3]
            \\movq $0, %[c]
            \\adcq $0, %[c]
            \\movq %[a0], %[t0]
            \\movq %[a1], %[t1]
            \\movq %[a2], %[t2]
            \\movq %[a3], %[t3]
            \\subq $-1, %[t0]
            \\movabsq $0x00000000ffffffff, %[tmp]
            \\sbbq %[tmp], %[t1]
            \\sbbq $0, %[t2]
            \\movabsq $0xffffffff00000001, %[tmp]
            \\sbbq %[tmp], %[t3]
            \\sbbq $0, %[c]
            \\cmovncq %[t0], %[a0]
            \\cmovncq %[t1], %[a1]
            \\cmovncq %[t2], %[a2]
            \\cmovncq %[t3], %[a3]
            : [a0] "+r" (a0),
              [a1] "+r" (a1),
              [a2] "+r" (a2),
              [a3] "+r" (a3),
              [t0] "+r" (t0),
              [t1] "+r" (t1),
              [t2] "+r" (t2),
              [t3] "+r" (t3),
              [c] "=&r" (c),
              [tmp] "=&r" (tmp),
            :
            : .{ .cc = true });
        return .{ a0, a1, a2, a3 };
    }
    if (comptime has_arm64_asm) {
        if (!@inComptime()) {
            var a0 = a[0];
            var a1 = a[1];
            var a2 = a[2];
            var a3 = a[3];
            var t0: u64 = undefined;
            var t1: u64 = undefined;
            var t2: u64 = undefined;
            var t3: u64 = undefined;
            var c: u64 = undefined;
            var p1: u64 = undefined;
            var p3: u64 = undefined;
            asm (
                \\adds %[a0], %[a0], %[b0]
                \\adcs %[a1], %[a1], %[b1]
                \\adcs %[a2], %[a2], %[b2]
                \\adcs %[a3], %[a3], %[b3]
                \\adc %[c], xzr, xzr
                \\orr %[p1], xzr, #0xffffffff
                \\neg %[p3], %[p1]
                \\adds %[t0], %[a0], #1
                \\sbcs %[t1], %[a1], %[p1]
                \\sbcs %[t2], %[a2], xzr
                \\sbcs %[t3], %[a3], %[p3]
                \\sbcs xzr, %[c], xzr
                \\csel %[a0], %[t0], %[a0], cs
                \\csel %[a1], %[t1], %[a1], cs
                \\csel %[a2], %[t2], %[a2], cs
                \\csel %[a3], %[t3], %[a3], cs
                : [a0] "+&r" (a0),
                  [a1] "+&r" (a1),
                  [a2] "+&r" (a2),
                  [a3] "+&r" (a3),
                  [t0] "=&r" (t0),
                  [t1] "=&r" (t1),
                  [t2] "=&r" (t2),
                  [t3] "=&r" (t3),
                  [c] "=&r" (c),
                  [p1] "=&r" (p1),
                  [p3] "=&r" (p3),
                : [b0] "r" (b[0]),
                  [b1] "r" (b[1]),
                  [b2] "r" (b[2]),
                  [b3] "r" (b[3]),
                : .{ .nzcv = true });
            return .{ a0, a1, a2, a3 };
        }
    }
    const s = add256(a, b);
    const r = sub256(s[0], P_LIMBS);
    return if (s[1] != 0 or r[1] == 0) r[0] else s[0];
}

inline fn feSub(a: Limbs, b: Limbs) Limbs {
    if (comptime has_x64_asm) {
        var a0 = a[0];
        var a1 = a[1];
        var a2 = a[2];
        var a3 = a[3];
        var mask: u64 = undefined;
        var t1: u64 = undefined;
        var t3: u64 = undefined;
        asm (
            \\subq %[b0], %[a0]
            \\sbbq %[b1], %[a1]
            \\sbbq %[b2], %[a2]
            \\sbbq %[b3], %[a3]
            \\sbbq %[mask], %[mask]
            \\movabsq $0x00000000ffffffff, %[t1]
            \\andq %[mask], %[t1]
            \\movabsq $0xffffffff00000001, %[t3]
            \\andq %[mask], %[t3]
            \\addq %[mask], %[a0]
            \\adcq %[t1], %[a1]
            \\adcq $0, %[a2]
            \\adcq %[t3], %[a3]
            : [a0] "+&r" (a0),
              [a1] "+&r" (a1),
              [a2] "+&r" (a2),
              [a3] "+&r" (a3),
              [mask] "=&r" (mask),
              [t1] "=&r" (t1),
              [t3] "=&r" (t3),
            : [b0] "r" (b[0]),
              [b1] "r" (b[1]),
              [b2] "r" (b[2]),
              [b3] "r" (b[3]),
            : .{ .cc = true });
        return .{ a0, a1, a2, a3 };
    }
    if (comptime has_arm64_asm) {
        if (!@inComptime()) {
            var a0 = a[0];
            var a1 = a[1];
            var a2 = a[2];
            var a3 = a[3];
            var mask: u64 = undefined;
            var p1: u64 = undefined;
            var p3: u64 = undefined;
            asm (
                \\subs %[a0], %[a0], %[b0]
                \\sbcs %[a1], %[a1], %[b1]
                \\sbcs %[a2], %[a2], %[b2]
                \\sbcs %[a3], %[a3], %[b3]
                \\csetm %[mask], cc
                \\orr %[p1], xzr, #0xffffffff
                \\neg %[p3], %[p1]
                \\and %[p1], %[p1], %[mask]
                \\and %[p3], %[p3], %[mask]
                \\adds %[a0], %[a0], %[mask]
                \\adcs %[a1], %[a1], %[p1]
                \\adcs %[a2], %[a2], xzr
                \\adc %[a3], %[a3], %[p3]
                : [a0] "+&r" (a0),
                  [a1] "+&r" (a1),
                  [a2] "+&r" (a2),
                  [a3] "+&r" (a3),
                  [mask] "=&r" (mask),
                  [p1] "=&r" (p1),
                  [p3] "=&r" (p3),
                : [b0] "r" (b[0]),
                  [b1] "r" (b[1]),
                  [b2] "r" (b[2]),
                  [b3] "r" (b[3]),
                : .{ .nzcv = true });
            return .{ a0, a1, a2, a3 };
        }
    }
    const d = sub256(a, b);
    return if (d[1] != 0) add256(d[0], P_LIMBS)[0] else d[0];
}

inline fn feNeg(a: Limbs) Limbs {
    return if (isZero(a)) .{ 0, 0, 0, 0 } else sub256(P_LIMBS, a)[0];
}

inline fn feDouble(a: Limbs) Limbs {
    if (comptime has_x64_asm) {
        var a0 = a[0];
        var a1 = a[1];
        var a2 = a[2];
        var a3 = a[3];
        var t0: u64 = undefined;
        var t1: u64 = undefined;
        var t2: u64 = undefined;
        var t3: u64 = undefined;
        var c: u64 = undefined;
        var tmp: u64 = undefined;
        asm (
            \\addq %[a0], %[a0]
            \\adcq %[a1], %[a1]
            \\adcq %[a2], %[a2]
            \\adcq %[a3], %[a3]
            \\movq $0, %[c]
            \\adcq $0, %[c]
            \\movq %[a0], %[t0]
            \\movq %[a1], %[t1]
            \\movq %[a2], %[t2]
            \\movq %[a3], %[t3]
            \\subq $-1, %[t0]
            \\movabsq $0x00000000ffffffff, %[tmp]
            \\sbbq %[tmp], %[t1]
            \\sbbq $0, %[t2]
            \\movabsq $0xffffffff00000001, %[tmp]
            \\sbbq %[tmp], %[t3]
            \\sbbq $0, %[c]
            \\cmovncq %[t0], %[a0]
            \\cmovncq %[t1], %[a1]
            \\cmovncq %[t2], %[a2]
            \\cmovncq %[t3], %[a3]
            : [a0] "+r" (a0),
              [a1] "+r" (a1),
              [a2] "+r" (a2),
              [a3] "+r" (a3),
              [t0] "=&r" (t0),
              [t1] "=&r" (t1),
              [t2] "=&r" (t2),
              [t3] "=&r" (t3),
              [c] "=&r" (c),
              [tmp] "=&r" (tmp),
            :
            : .{ .cc = true });
        return .{ a0, a1, a2, a3 };
    }
    return feAdd(a, a);
}

inline fn feTriple(a: Limbs) Limbs {
    return feAdd(feDouble(a), a);
}

/// Fused in-register x86_64 ADX+BMI2 CIOS P-256 Montgomery multiplication
/// (`a * b * 2^-256 mod p`). Interleaves each `a * b[i]` row with zero-multiply
/// P-256 Montgomery reduction across 5 rotating accumulator registers.
noinline fn feMulAdx(a: *const Limbs, b: *const Limbs) Limbs {
    var o0: u64 = undefined;
    var o1: u64 = undefined;
    var o2: u64 = undefined;
    var o3: u64 = undefined;
    asm (
    // Round 0: [r8..r12] = a * b[0], r13 = 0; reduce m = r8 -> [r9..r13].
        \\movq 0(%rsi), %rdx
        \\mulx 0(%rdi), %r8, %r9
        \\mulx 8(%rdi), %rax, %r10
        \\addq %rax, %r9
        \\mulx 16(%rdi), %rax, %r11
        \\adcq %rax, %r10
        \\mulx 24(%rdi), %rax, %r12
        \\adcq %rax, %r11
        \\adcq $0, %r12
        \\xorl %r13d, %r13d
        \\movq %r8, %rax
        \\shlq $32, %rax
        \\movq %r8, %rcx
        \\shrq $32, %rcx
        \\movq %r8, %rdx
        \\subq %rax, %rdx
        \\sbbq %rcx, %r8
        \\addq %rax, %r9
        \\adcq %rcx, %r10
        \\adcq %rdx, %r11
        \\adcq %r8, %r12
        \\adcq $0, %r13
        // Round 1: [r9..r13, r8] += a * b[1]; reduce m = r9 -> [r10..r13, r8].
        \\xorl %r8d, %r8d
        \\movq 8(%rsi), %rdx
        \\mulx 0(%rdi), %rax, %rcx
        \\adcxq %rax, %r9
        \\adoxq %rcx, %r10
        \\mulx 8(%rdi), %rax, %rcx
        \\adcxq %rax, %r10
        \\adoxq %rcx, %r11
        \\mulx 16(%rdi), %rax, %rcx
        \\adcxq %rax, %r11
        \\adoxq %rcx, %r12
        \\mulx 24(%rdi), %rax, %rcx
        \\adcxq %rax, %r12
        \\adoxq %rcx, %r13
        \\movl $0, %eax
        \\adcxq %rax, %r13
        \\adoxq %rax, %r8
        \\adcxq %rax, %r8
        \\movq %r9, %rax
        \\shlq $32, %rax
        \\movq %r9, %rcx
        \\shrq $32, %rcx
        \\movq %r9, %rdx
        \\subq %rax, %rdx
        \\sbbq %rcx, %r9
        \\addq %rax, %r10
        \\adcq %rcx, %r11
        \\adcq %rdx, %r12
        \\adcq %r9, %r13
        \\adcq $0, %r8
        // Round 2: [r10..r13, r8, r9] += a * b[2]; reduce m = r10 -> [r11..r13, r8, r9].
        \\xorl %r9d, %r9d
        \\movq 16(%rsi), %rdx
        \\mulx 0(%rdi), %rax, %rcx
        \\adcxq %rax, %r10
        \\adoxq %rcx, %r11
        \\mulx 8(%rdi), %rax, %rcx
        \\adcxq %rax, %r11
        \\adoxq %rcx, %r12
        \\mulx 16(%rdi), %rax, %rcx
        \\adcxq %rax, %r12
        \\adoxq %rcx, %r13
        \\mulx 24(%rdi), %rax, %rcx
        \\adcxq %rax, %r13
        \\adoxq %rcx, %r8
        \\movl $0, %eax
        \\adcxq %rax, %r8
        \\adoxq %rax, %r9
        \\adcxq %rax, %r9
        \\movq %r10, %rax
        \\shlq $32, %rax
        \\movq %r10, %rcx
        \\shrq $32, %rcx
        \\movq %r10, %rdx
        \\subq %rax, %rdx
        \\sbbq %rcx, %r10
        \\addq %rax, %r11
        \\adcq %rcx, %r12
        \\adcq %rdx, %r13
        \\adcq %r10, %r8
        \\adcq $0, %r9
        // Round 3: [r11..r13, r8, r9, r10] += a * b[3]; reduce m = r11 -> [r12, r13, r8, r9, r10].
        \\xorl %r10d, %r10d
        \\movq 24(%rsi), %rdx
        \\mulx 0(%rdi), %rax, %rcx
        \\adcxq %rax, %r11
        \\adoxq %rcx, %r12
        \\mulx 8(%rdi), %rax, %rcx
        \\adcxq %rax, %r12
        \\adoxq %rcx, %r13
        \\mulx 16(%rdi), %rax, %rcx
        \\adcxq %rax, %r13
        \\adoxq %rcx, %r8
        \\mulx 24(%rdi), %rax, %rcx
        \\adcxq %rax, %r8
        \\adoxq %rcx, %r9
        \\movl $0, %eax
        \\adcxq %rax, %r9
        \\adoxq %rax, %r10
        \\adcxq %rax, %r10
        \\movq %r11, %rax
        \\shlq $32, %rax
        \\movq %r11, %rcx
        \\shrq $32, %rcx
        \\movq %r11, %rdx
        \\subq %rax, %rdx
        \\sbbq %rcx, %r11
        \\addq %rax, %r12
        \\adcq %rcx, %r13
        \\adcq %rdx, %r8
        \\adcq %r11, %r9
        \\adcq $0, %r10
        // Conditional subtract P.
        \\movq %r12, %r11
        \\movq %r13, %r14
        \\movq %r8, %r15
        \\movq %r9, %rcx
        \\subq $-1, %r11
        \\movl $0xffffffff, %eax
        \\sbbq %rax, %r14
        \\sbbq $0, %r15
        \\movabsq $0xffffffff00000001, %rdx
        \\sbbq %rdx, %rcx
        \\sbbq $0, %r10
        \\cmovncq %r11, %r12
        \\cmovncq %r14, %r13
        \\cmovncq %r15, %r8
        \\cmovncq %rcx, %r9
        : [o0] "={r12}" (o0),
          [o1] "={r13}" (o1),
          [o2] "={r8}" (o2),
          [o3] "={r9}" (o3),
        : [a] "{rdi}" (a),
          [b] "{rsi}" (b),
        : .{ .rax = true, .rcx = true, .rdx = true, .r10 = true, .r11 = true, .r14 = true, .r15 = true, .cc = true, .memory = true });
    return .{ o0, o1, o2, o3 };
}

/// Fused in-register x86_64 ADX+BMI2 P-256 Montgomery squaring (`a^2 * 2^-256 mod p`).
noinline fn feSqrAdx(a: *const Limbs) Limbs {
    var o0: u64 = undefined;
    var o1: u64 = undefined;
    var o2: u64 = undefined;
    var o3: u64 = undefined;
    asm (
    // Upper-triangle cross products (6 mulx).
        \\movq 0(%rdi), %rdx
        \\mulx 8(%rdi), %r9, %r10
        \\mulx 16(%rdi), %rax, %r11
        \\addq %rax, %r10
        \\mulx 24(%rdi), %rax, %r12
        \\adcq %rax, %r11
        \\adcq $0, %r12
        \\xorl %r13d, %r13d
        \\movq 8(%rdi), %rdx
        \\mulx 16(%rdi), %rax, %rcx
        \\adcxq %rax, %r11
        \\adoxq %rcx, %r12
        \\mulx 24(%rdi), %rax, %rcx
        \\adcxq %rax, %r12
        \\adoxq %rcx, %r13
        \\movl $0, %eax
        \\adcxq %rax, %r13
        \\movq 16(%rdi), %rdx
        \\mulx 24(%rdi), %rax, %r14
        \\addq %rax, %r13
        \\adcq $0, %r14
        // Double cross products.
        \\xorl %r15d, %r15d
        \\addq %r9, %r9
        \\adcq %r10, %r10
        \\adcq %r11, %r11
        \\adcq %r12, %r12
        \\adcq %r13, %r13
        \\adcq %r14, %r14
        \\adcq $0, %r15
        // Add diagonals a[i]^2 (4 mulx).
        \\movq 0(%rdi), %rdx
        \\mulx %rdx, %r8, %rax
        \\addq %rax, %r9
        \\movq 8(%rdi), %rdx
        \\mulx %rdx, %rax, %rcx
        \\adcq %rax, %r10
        \\adcq %rcx, %r11
        \\movq 16(%rdi), %rdx
        \\mulx %rdx, %rax, %rcx
        \\adcq %rax, %r12
        \\adcq %rcx, %r13
        \\movq 24(%rdi), %rdx
        \\mulx %rdx, %rax, %rcx
        \\adcq %rax, %r14
        \\adcq %rcx, %r15
        // Zero-multiply P-256 Montgomery reduction across 4 rounds (top carry in rsi).
        \\xorl %esi, %esi
        \\movq %r8, %rax
        \\shlq $32, %rax
        \\movq %r8, %rcx
        \\shrq $32, %rcx
        \\movq %r8, %rdx
        \\subq %rax, %rdx
        \\sbbq %rcx, %r8
        \\addq %rax, %r9
        \\adcq %rcx, %r10
        \\adcq %rdx, %r11
        \\adcq %r8, %r12
        \\adcq $0, %r13
        \\adcq $0, %r14
        \\adcq $0, %r15
        \\adcq $0, %rsi
        \\movq %r9, %rax
        \\shlq $32, %rax
        \\movq %r9, %rcx
        \\shrq $32, %rcx
        \\movq %r9, %rdx
        \\subq %rax, %rdx
        \\sbbq %rcx, %r9
        \\addq %rax, %r10
        \\adcq %rcx, %r11
        \\adcq %rdx, %r12
        \\adcq %r9, %r13
        \\adcq $0, %r14
        \\adcq $0, %r15
        \\adcq $0, %rsi
        \\movq %r10, %rax
        \\shlq $32, %rax
        \\movq %r10, %rcx
        \\shrq $32, %rcx
        \\movq %r10, %rdx
        \\subq %rax, %rdx
        \\sbbq %rcx, %r10
        \\addq %rax, %r11
        \\adcq %rcx, %r12
        \\adcq %rdx, %r13
        \\adcq %r10, %r14
        \\adcq $0, %r15
        \\adcq $0, %rsi
        \\movq %r11, %rax
        \\shlq $32, %rax
        \\movq %r11, %rcx
        \\shrq $32, %rcx
        \\movq %r11, %rdx
        \\subq %rax, %rdx
        \\sbbq %rcx, %r11
        \\addq %rax, %r12
        \\adcq %rcx, %r13
        \\adcq %rdx, %r14
        \\adcq %r11, %r15
        \\adcq $0, %rsi
        // Conditional subtract P.
        \\movq %r12, %r8
        \\movq %r13, %r9
        \\movq %r14, %r10
        \\movq %r15, %r11
        \\subq $-1, %r8
        \\movl $0xffffffff, %eax
        \\sbbq %rax, %r9
        \\sbbq $0, %r10
        \\movabsq $0xffffffff00000001, %rdx
        \\sbbq %rdx, %r11
        \\sbbq $0, %rsi
        \\cmovncq %r8, %r12
        \\cmovncq %r9, %r13
        \\cmovncq %r10, %r14
        \\cmovncq %r11, %r15
        : [o0] "={r12}" (o0),
          [o1] "={r13}" (o1),
          [o2] "={r14}" (o2),
          [o3] "={r15}" (o3),
        : [a] "{rdi}" (a),
        : .{ .rax = true, .rcx = true, .rdx = true, .rsi = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true, .cc = true, .memory = true });
    return .{ o0, o1, o2, o3 };
}

fn montReducePortable(t_in: [8]u64) Limbs {
    var t = t_in;
    var top_carry: u64 = 0;
    inline for (0..4) |i| {
        const m = t[i];
        const c0 = m << 32;
        const c1 = m >> 32;
        const sub_c2 = @subWithOverflow(m, c0);
        const c2 = sub_c2[0];
        const c3 = m -% c1 -% sub_c2[1];

        const s0 = @addWithOverflow(t[i + 1], c0);
        t[i + 1] = s0[0];
        const s1a = @addWithOverflow(t[i + 2], c1);
        const s1b = @addWithOverflow(s1a[0], s0[1]);
        t[i + 2] = s1b[0];
        const cf1: u1 = s1a[1] | s1b[1];
        const s2a = @addWithOverflow(t[i + 3], c2);
        const s2b = @addWithOverflow(s2a[0], cf1);
        t[i + 3] = s2b[0];
        const cf2: u1 = s2a[1] | s2b[1];
        const s3a = @addWithOverflow(t[i + 4], c3);
        const s3b = @addWithOverflow(s3a[0], cf2);
        t[i + 4] = s3b[0];
        var cf: u64 = s3a[1] | s3b[1];
        inline for (i + 5..8) |j| {
            const sj = @addWithOverflow(t[j], cf);
            t[j] = sj[0];
            cf = sj[1];
        }
        top_carry += cf;
    }
    const res: Limbs = .{ t[4], t[5], t[6], t[7] };
    const sub = sub256(res, P_LIMBS);
    return if (top_carry != 0 or sub[1] == 0) sub[0] else res;
}

fn feMulPortable(a: Limbs, b: Limbs) Limbs {
    var t: [8]u64 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
    inline for (0..4) |i| {
        var carry: u64 = 0;
        inline for (0..4) |j| {
            const p = mac(a[i], b[j], t[i + j], carry);
            t[i + j] = p[0];
            carry = p[1];
        }
        t[i + 4] = carry;
    }
    return montReducePortable(t);
}

fn p256ReduceArm64(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8, comptime t5: []const u8) []const u8 {
    return "lsl x13, " ++ t0 ++ ", #32\n" ++
        "lsr x14, " ++ t0 ++ ", #32\n" ++
        "subs x15, " ++ t0 ++ ", x13\n" ++
        "sbc x16, " ++ t0 ++ ", x14\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x13\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x14\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", x16\n" ++
        "adc " ++ t5 ++ ", " ++ t5 ++ ", xzr\n";
}

fn p256MulStepArm64(comptime b_off: []const u8, comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8, comptime t5: []const u8) []const u8 {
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
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", xzr\n" ++
        "adc " ++ t5 ++ ", xzr, xzr\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x17\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x1\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", x13\n" ++
        "adc " ++ t5 ++ ", " ++ t5 ++ ", xzr\n" ++
        p256ReduceArm64(t0, t1, t2, t3, t4, t5);
}

/// Leaf AArch64 P-256 Montgomery multiplication (zero stack frame, zero callee-saved regs, zero-mul shift-add reduction).
/// (x0=out, x1=a, x2=b)
const p256_fe_mul_arm64_asm =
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
    \\mov x3, xzr
++ "\n" ++ p256ReduceArm64("x8", "x9", "x10", "x11", "x12", "x3") ++
    p256MulStepArm64("8", "x9", "x10", "x11", "x12", "x3", "x8") ++
    p256MulStepArm64("16", "x10", "x11", "x12", "x3", "x8", "x9") ++
    p256MulStepArm64("24", "x11", "x12", "x3", "x8", "x9", "x10") ++
    \\mov x13, #-1
    \\orr x14, xzr, #0xffffffff
    \\neg x15, x14
    \\subs x4, x12, x13
    \\sbcs x5, x3, x14
    \\sbcs x6, x8, xzr
    \\sbcs x7, x9, x15
    \\sbcs xzr, x10, xzr
    \\csel x12, x4, x12, cs
    \\csel x3, x5, x3, cs
    \\csel x8, x6, x8, cs
    \\csel x9, x7, x9, cs
    \\stp x12, x3, [x0]
    \\stp x8, x9, [x0, #16]
    \\ret
;

fn p256RedcWideStepArm64(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "lsl x13, " ++ t0 ++ ", #32\n" ++
        "lsr x14, " ++ t0 ++ ", #32\n" ++
        "subs x15, " ++ t0 ++ ", x13\n" ++
        "sbc x16, " ++ t0 ++ ", x14\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x13\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x14\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", x16\n" ++
        "adc x17, xzr, xzr\n" ++
        "adds " ++ t4 ++ ", " ++ t4 ++ ", x2\n" ++
        "adc x2, x17, xzr\n";
}

/// Leaf AArch64 P-256 Montgomery squaring (10-mul 4x4 squaring + 4x zero-mul shift-add reduction, zero stack frame).
/// (x0=out, x1=a)
const p256_fe_sqr_arm64_asm =
    \\hint #34
    \\ldp x12, x13, [x1]
    \\ldp x14, x15, [x1, #16]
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
    \\lsr x11, x10, #63
    \\extr x10, x10, x9, #63
    \\extr x9, x9, x8, #63
    \\extr x8, x8, x7, #63
    \\extr x7, x7, x6, #63
    \\extr x6, x6, x5, #63
    \\lsl x5, x5, #1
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
    \\mov x2, xzr
++ "\n" ++ p256RedcWideStepArm64("x4", "x5", "x6", "x7", "x8") ++
    p256RedcWideStepArm64("x5", "x6", "x7", "x8", "x9") ++
    p256RedcWideStepArm64("x6", "x7", "x8", "x9", "x10") ++
    p256RedcWideStepArm64("x7", "x8", "x9", "x10", "x11") ++
    \\mov x13, #-1
    \\orr x14, xzr, #0xffffffff
    \\neg x15, x14
    \\subs x4, x8, x13
    \\sbcs x5, x9, x14
    \\sbcs x6, x10, xzr
    \\sbcs x7, x11, x15
    \\sbcs xzr, x2, xzr
    \\csel x8, x4, x8, cs
    \\csel x9, x5, x9, cs
    \\csel x10, x6, x10, cs
    \\csel x11, x7, x11, cs
    \\stp x8, x9, [x0]
    \\stp x10, x11, [x0, #16]
    \\ret
;

fn p256FeMulArm64Impl() callconv(.naked) void {
    asm volatile (p256_fe_mul_arm64_asm);
}

fn p256FeSqrArm64Impl() callconv(.naked) void {
    asm volatile (p256_fe_sqr_arm64_asm);
}

const P256MulFn = *const fn (*Limbs, *const Limbs, *const Limbs) callconv(.c) void;
const P256SqrFn = *const fn (*Limbs, *const Limbs) callconv(.c) void;

inline fn feMul(a: Limbs, b: Limbs) Limbs {
    if (comptime has_arm64_asm) {
        if (!@inComptime()) {
            var out: Limbs = undefined;
            @as(P256MulFn, @ptrCast(&p256FeMulArm64Impl))(&out, &a, &b);
            return out;
        }
    }
    if (comptime has_x64_adx) {
        if (!@inComptime() and p256_x64.isAvailable()) {
            return feMulAdx(&a, &b);
        }
    }
    return feMulPortable(a, b);
}

inline fn feSqr(a: Limbs) Limbs {
    if (comptime has_arm64_asm) {
        if (!@inComptime()) {
            var out: Limbs = undefined;
            @as(P256SqrFn, @ptrCast(&p256FeSqrArm64Impl))(&out, &a);
            return out;
        }
    }
    if (comptime has_x64_adx) {
        if (!@inComptime() and p256_x64.isAvailable()) {
            return feSqrAdx(&a);
        }
    }
    return feMul(a, a);
}

inline fn feToMont(a: Limbs) Limbs {
    return feMul(a, R2_P);
}

inline fn feInvMont(a_mont: Limbs) ?Limbs {
    const a = feMul(a_mont, .{ 1, 0, 0, 0 });
    const inv = modinv.inverse(fromLimbs(a), P_U256) orelse return null;
    return feToMont(toLimbs(inv));
}

// ============================================================================
// Scalar Arithmetic mod N
// ============================================================================

fn scalarMontMul(a: Limbs, b: Limbs) Limbs {
    var t: [9]u64 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    inline for (0..4) |i| {
        var carry: u64 = 0;
        inline for (0..4) |j| {
            const p = mac(a[i], b[j], t[i + j], carry);
            t[i + j] = p[0];
            carry = p[1];
        }
        const s = @addWithOverflow(t[i + 4], carry);
        t[i + 4] = s[0];
        t[i + 5] = s[1];

        const m = t[i] *% N_INV64;
        carry = 0;
        inline for (0..4) |j| {
            const p = mac(m, N_LIMBS[j], t[i + j], carry);
            t[i + j] = p[0];
            carry = p[1];
        }
        const s1 = @addWithOverflow(t[i + 4], carry);
        t[i + 4] = s1[0];
        t[i + 5] += s1[1];
    }
    const res: Limbs = .{ t[4], t[5], t[6], t[7] };
    const sub = sub256(res, N_LIMBS);
    return if (t[8] != 0 or sub[1] == 0) sub[0] else res;
}

inline fn scalarMul(a: Limbs, b: Limbs) Limbs {
    const a_mont = scalarMontMul(a, R2_N);
    return scalarMontMul(a_mont, b);
}

// ============================================================================
// Elliptic Curve Operations on P-256 (y^2 = x^3 - 3x + b, Montgomery Fp)
// ============================================================================

/// Jacobian doubling in-place for `a = -3` (`3M + 5S`, dbl-2001-b).
/// Marked `noinline` so the Shamir loop stays compact in L1i / uop cache.
noinline fn jacDoubleInPlace(p: *Jac) void {
    if (p.inf or isZero(p.y)) {
        p.* = Jac.INF;
        return;
    }
    const delta = feSqr(p.z);
    const gamma = feSqr(p.y);
    const beta = feMul(p.x, gamma);
    const alpha = feTriple(feMul(feSub(p.x, delta), feAdd(p.x, delta)));
    const four_beta = feDouble(feDouble(beta));
    const eight_beta = feDouble(four_beta);
    const x3 = feSub(feSqr(alpha), eight_beta);
    const y_plus_z = feAdd(p.y, p.z);
    const z3 = feSub(feSub(feSqr(y_plus_z), gamma), delta);
    const gamma2 = feSqr(gamma);
    const eight_gamma2 = feDouble(feDouble(feDouble(gamma2)));
    const y3 = feSub(feMul(alpha, feSub(four_beta, x3)), eight_gamma2);
    p.x = x3;
    p.y = y3;
    p.z = z3;
    p.inf = false;
}

/// Mixed Jacobian + affine addition in-place (`7M + 4S`, madd-2007-bl).
/// Marked `noinline` so G/Q additions share one compact L1i / uop-cache body.
noinline fn jacAddMixedInPlace(p: *Jac, q: *const Aff) void {
    if (p.inf) {
        p.* = Jac.fromAff(q.*);
        return;
    }
    const z1z1 = feSqr(p.z);
    const x2 = feMul(q.x, z1z1);
    const s2 = feMul(q.y, feMul(p.z, z1z1));
    const h = feSub(x2, p.x);
    const s_diff = feSub(s2, p.y);
    if (isZero(h)) {
        if (isZero(s_diff)) {
            jacDoubleInPlace(p);
        } else {
            p.* = Jac.INF;
        }
        return;
    }
    const hh = feSqr(h);
    const i_val = feDouble(feDouble(hh));
    const j_val = feMul(h, i_val);
    const r = feDouble(s_diff);
    const v = feMul(p.x, i_val);
    const x3 = feSub(feSub(feSqr(r), j_val), feDouble(v));
    const two_y1 = feDouble(p.y);
    const y3 = feSub(feMul(r, feSub(v, x3)), feMul(two_y1, j_val));
    const z3 = feSub(feSub(feSqr(feAdd(p.z, h)), z1z1), hh);
    p.x = x3;
    p.y = y3;
    p.z = z3;
    p.inf = false;
}

/// One Co-Z addition step `(cur, step, global_z) -> (cur + step, rescaled step, global_z * h)`.
/// Factored `noinline` so `buildOddAffineTable` never unrolls into 100+ inline asm copies.
noinline fn coZAddStep(cur: *Aff, step: *Aff, global_z: *Limbs) Limbs {
    const h = feSub(step.x, cur.x);
    const r = feSub(step.y, cur.y);
    const hh = feSqr(h);
    const hhh = feMul(h, hh);
    const v = feMul(cur.x, hh);
    const x3 = feSub(feSub(feSqr(r), hhh), feDouble(v));
    const y3 = feSub(feMul(r, feSub(v, x3)), feMul(cur.y, hhh));
    step.* = .{ .x = feMul(step.x, hh), .y = feMul(step.y, hhh) };
    cur.* = .{ .x = x3, .y = y3 };
    global_z.* = feMul(global_z.*, h);
    return h;
}

/// Normalizes a single table entry `pt` by `z_inv` (`(x * z_inv^2, y * z_inv^3)`).
noinline fn normalizeAffStep(pt: *Aff, z_inv: Limbs) void {
    const az2 = feSqr(z_inv);
    const az3 = feMul(az2, z_inv);
    pt.x = feMul(pt.x, az2);
    pt.y = feMul(pt.y, az3);
}

/// Builds odd affine multiples `[1, 3, 5, ..., 2*LEN-1] * P` in Montgomery domain
/// directly into `table` using Co-Z additions and a single modular inversion.
noinline fn buildOddAffineTable(comptime len: usize, p: Aff, table: *[len]Aff) bool {
    var z_ratios: [len]Limbs = undefined;
    if (comptime p256_x64.enabled) {
        if (p256_x64.isAvailable()) {
            var global_z: Limbs = undefined;
            if (!p256_x64.buildCoZ(&p, table, &z_ratios, &global_z, len)) return false;
            const z_inv = feInvMont(global_z) orelse return false;
            p256_x64.normCoZ(table, &z_ratios, &z_inv, len);
            return true;
        }
    }

    var p2 = Jac.fromAff(p);
    jacDoubleInPlace(&p2);
    if (p2.inf) return false;
    const z2 = feSqr(p2.z);
    const z3 = feMul(z2, p2.z);
    var cur: Aff = .{ .x = feMul(p.x, z2), .y = feMul(p.y, z3) };
    var global_z = p2.z;
    var step: Aff = .{ .x = p2.x, .y = p2.y };
    table[0] = cur;
    z_ratios[0] = R_P;

    for (1..len) |i| {
        z_ratios[i] = coZAddStep(&cur, &step, &global_z);
        table[i] = cur;
    }

    var acc_z_inv = feInvMont(global_z) orelse return false;
    normalizeAffStep(&table[len - 1], acc_z_inv);
    var idx: usize = len - 1;
    while (idx > 0) {
        idx -= 1;
        acc_z_inv = feMul(acc_z_inv, z_ratios[idx + 1]);
        normalizeAffStep(&table[idx], acc_z_inv);
    }
    return true;
}

// ============================================================================
// Comptime Precomputed G Table (w = 8: 128 Odd Multiples in Montgomery Form)
// ============================================================================

fn ctAddP(a: u256, b: u256) u256 {
    const s = @addWithOverflow(a, b);
    if (s[1] != 0 or s[0] >= P_U256) return s[0] -% P_U256;
    return s[0];
}

fn ctSubP(a: u256, b: u256) u256 {
    return if (a >= b) a - b else (a +% (P_U256 - b));
}

fn ctMulP(a: u256, b: u256) u256 {
    return @intCast((@as(u512, a) * b) % P_U256);
}

fn ctPowModP(base: u256, exp: u256) u256 {
    var result: u256 = 1;
    var b = base;
    var e = exp;
    while (e != 0) : (e >>= 1) {
        if ((e & 1) != 0) result = ctMulP(result, b);
        b = ctMulP(b, b);
    }
    return result;
}

fn buildComptimeGTable() [G_TABLE_LEN]Aff {
    @setEvalBranchQuota(4_000_000);
    const Pt = struct { x: u256, y: u256 };
    var raw: [G_TABLE_LEN]Pt = undefined;
    var z_ratios: [G_TABLE_LEN]u256 = undefined;

    // 2 * G in Jacobian (Z1 = 1, a = -3).
    const gx = GX_U256;
    const gy = GY_U256;
    const gamma = ctMulP(gy, gy);
    const beta = ctMulP(gx, gamma);
    const alpha = ctMulP(3, ctMulP(ctSubP(gx, 1), ctAddP(gx, 1)));
    const four_beta = ctAddP(ctAddP(beta, beta), ctAddP(beta, beta));
    const x2 = ctSubP(ctMulP(alpha, alpha), ctAddP(four_beta, four_beta));
    const z2_raw = ctAddP(gy, gy);
    const gamma2 = ctMulP(gamma, gamma);
    const four_g2 = ctAddP(ctAddP(gamma2, gamma2), ctAddP(gamma2, gamma2));
    const y2 = ctSubP(ctMulP(alpha, ctSubP(four_beta, x2)), ctAddP(four_g2, four_g2));

    const z2_sq = ctMulP(z2_raw, z2_raw);
    const z2_cu = ctMulP(z2_sq, z2_raw);
    var cur: Pt = .{ .x = ctMulP(gx, z2_sq), .y = ctMulP(gy, z2_cu) };
    var step: Pt = .{ .x = x2, .y = y2 };
    var global_z: u256 = z2_raw;
    raw[0] = cur;
    z_ratios[0] = 1;

    for (1..G_TABLE_LEN) |i| {
        const h = ctSubP(step.x, cur.x);
        const r = ctSubP(step.y, cur.y);
        const hh = ctMulP(h, h);
        const hhh = ctMulP(h, hh);
        const v = ctMulP(cur.x, hh);
        const x3 = ctSubP(ctSubP(ctMulP(r, r), hhh), ctAddP(v, v));
        const y3 = ctSubP(ctMulP(r, ctSubP(v, x3)), ctMulP(cur.y, hhh));
        step = .{ .x = ctMulP(step.x, hh), .y = ctMulP(step.y, hhh) };
        cur = .{ .x = x3, .y = y3 };
        global_z = ctMulP(global_z, h);
        raw[i] = cur;
        z_ratios[i] = h;
    }

    var out: [G_TABLE_LEN]Aff = undefined;
    var acc_z_inv = ctPowModP(global_z, P_U256 - 2);
    var idx: usize = G_TABLE_LEN;
    while (idx > 0) {
        idx -= 1;
        if (idx + 1 < G_TABLE_LEN) {
            acc_z_inv = ctMulP(acc_z_inv, z_ratios[idx + 1]);
        }
        const az2 = ctMulP(acc_z_inv, acc_z_inv);
        const az3 = ctMulP(az2, acc_z_inv);
        const ax = ctMulP(raw[idx].x, az2);
        const ay = ctMulP(raw[idx].y, az3);
        out[idx] = .{
            .x = toLimbs(ctMulP(ax, R_P_U256)),
            .y = toLimbs(ctMulP(ay, R_P_U256)),
        };
    }
    return out;
}

const G_TABLE: [G_TABLE_LEN]Aff = buildComptimeGTable();

// ============================================================================
// Width-W Signed wNAF & ECDSA Verification
// ============================================================================

/// Width-`w` signed wNAF encoding with `@ctz` zero-run skipping.
/// Pre-zeros `out` once (SIMD) and jumps directly over each zero run in 1 cycle
/// (~6-10x fewer iterations/branches than bit-by-bit scanning).
fn wnaf256(comptime w: u5, scalar: u256, out: *[257]i16) usize {
    const mask: u64 = (@as(u64, 1) << w) - 1;
    const half: i32 = @as(i32, 1) << (w - 1);
    const full: i32 = @as(i32, 1) << w;
    out.* = @splat(0);
    var k: u257 = scalar;
    var i: usize = 0;
    while (k != 0) {
        const tz: u9 = @ctz(k);
        i += tz;
        k >>= @intCast(tz);
        var d: i32 = @intCast(@as(u64, @truncate(k)) & mask);
        if (d >= half) {
            d -= full;
            k += @as(u257, @intCast(-d));
        } else {
            k -= @as(u257, @intCast(d));
        }
        out[i] = @intCast(d);
        i += 1;
        k >>= 1;
    }
    return i;
}

/// Variable-time EIP-7951 / RIP-7212 P-256 ECDSA signature verification.
///
/// All arguments are 32-byte big-endian integers. Returns true iff:
/// 1. `0 < r < n` and `0 < s < n` (accepts both low-s and high-s)
/// 2. `qx < p`, `qy < p`, `(qx, qy) != (0, 0)`, and `qy^2 == qx^3 - 3*qx + b (mod p)`
/// 3. `R' = (h * s^-1) * G + (r * s^-1) * Q != infinity` and `R'.x mod n == r`.
pub fn verify(
    hash: *const [32]u8,
    r_bytes: *const [32]u8,
    s_bytes: *const [32]u8,
    x_bytes: *const [32]u8,
    y_bytes: *const [32]u8,
) bool {
    const r_u256 = std.mem.readInt(u256, r_bytes, .big);
    const s_u256 = std.mem.readInt(u256, s_bytes, .big);
    if (r_u256 == 0 or r_u256 >= N_U256 or s_u256 == 0 or s_u256 >= N_U256) return false;

    const qx_u256 = std.mem.readInt(u256, x_bytes, .big);
    const qy_u256 = std.mem.readInt(u256, y_bytes, .big);
    if (qx_u256 >= P_U256 or qy_u256 >= P_U256 or (qx_u256 == 0 and qy_u256 == 0)) return false;

    const qx = feToMont(toLimbs(qx_u256));
    const qy = feToMont(toLimbs(qy_u256));
    const lhs = feSqr(qy);
    const x2 = feSqr(qx);
    const x3 = feMul(x2, qx);
    const rhs = feAdd(feSub(x3, feTriple(qx)), B_MONT);
    if (!feEql(lhs, rhs)) return false;

    var h_u256 = std.mem.readInt(u256, hash, .big);
    if (h_u256 >= N_U256) h_u256 -= N_U256;

    const s_inv_u256 = modinv.inverse(s_u256, N_U256) orelse return false;
    const s_inv = toLimbs(s_inv_u256);
    const r_limbs = toLimbs(r_u256);
    const scalar1 = fromLimbs(scalarMul(toLimbs(h_u256), s_inv));
    const scalar2 = fromLimbs(scalarMul(r_limbs, s_inv));

    var wg_digits: [257]i16 = undefined;
    var wq_digits: [257]i16 = undefined;
    const lg = wnaf256(W_G, scalar1, &wg_digits);
    const lq = wnaf256(W_Q, scalar2, &wq_digits);
    const max_len = @max(lg, lq);
    if (max_len == 0) return false;

    var q_table: [Q_TABLE_LEN]Aff = undefined;
    if (!buildOddAffineTable(Q_TABLE_LEN, .{ .x = qx, .y = qy }, &q_table)) return false;

    var acc_x: Limbs = undefined;
    var acc_z: Limbs = undefined;
    if (comptime p256_x64.enabled) {
        if (p256_x64.isAvailable()) {
            for (lg..max_len) |j| wg_digits[j] = 0;
            for (lq..max_len) |j| wq_digits[j] = 0;
            var acc_asm: p256_x64.Jac = .{
                .x = .{ 0, 0, 0, 0 },
                .y = .{ 0, 0, 0, 0 },
                .z = .{ 0, 0, 0, 0 },
            };
            p256_x64.shamirLoop(&acc_asm, &G_TABLE, &q_table, &wg_digits, &wq_digits, max_len);
            if (isZero(acc_asm.z)) return false;
            acc_x = acc_asm.x;
            acc_z = acc_asm.z;
        } else {
            var acc = Jac.INF;
            var i: usize = max_len;
            while (i > 0) {
                i -= 1;
                if (!acc.inf) jacDoubleInPlace(&acc);
                if (i < lg) {
                    const dg = wg_digits[i];
                    if (dg != 0) {
                        const idx: usize = @intCast((@abs(dg) - 1) >> 1);
                        var pt = G_TABLE[idx];
                        if (dg < 0) pt.y = feNeg(pt.y);
                        jacAddMixedInPlace(&acc, &pt);
                    }
                }
                if (i < lq) {
                    const dq = wq_digits[i];
                    if (dq != 0) {
                        const idx: usize = @intCast((@abs(dq) - 1) >> 1);
                        var pt = q_table[idx];
                        if (dq < 0) pt.y = feNeg(pt.y);
                        jacAddMixedInPlace(&acc, &pt);
                    }
                }
            }
            if (acc.inf or isZero(acc.z)) return false;
            acc_x = acc.x;
            acc_z = acc.z;
        }
    } else {
        var acc = Jac.INF;
        var i: usize = max_len;
        while (i > 0) {
            i -= 1;
            if (!acc.inf) jacDoubleInPlace(&acc);
            if (i < lg) {
                const dg = wg_digits[i];
                if (dg != 0) {
                    const idx: usize = @intCast(@abs(dg) >> 1);
                    var pt = G_TABLE[idx];
                    // Branchless conditional negation avoids ~50% entropy mispredicts on dg < 0.
                    const neg_y = sub256(P_LIMBS, pt.y)[0];
                    const neg = dg < 0 and !isZero(pt.y);
                    inline for (0..4) |k| pt.y[k] = if (neg) neg_y[k] else pt.y[k];
                    jacAddMixedInPlace(&acc, &pt);
                }
            }
            if (i < lq) {
                const dq = wq_digits[i];
                if (dq != 0) {
                    const idx: usize = @intCast(@abs(dq) >> 1);
                    var pt = q_table[idx];
                    const neg_y = sub256(P_LIMBS, pt.y)[0];
                    const neg = dq < 0 and !isZero(pt.y);
                    inline for (0..4) |k| pt.y[k] = if (neg) neg_y[k] else pt.y[k];
                    jacAddMixedInPlace(&acc, &pt);
                }
            }
        }
        if (acc.inf or isZero(acc.z)) return false;
        acc_x = acc.x;
        acc_z = acc.z;
    }

    // Z-free verification: R'.x = acc.x / acc.z^2; check R'.x == r or r + n (when r + n < p).
    const z2 = feSqr(acc_z);
    if (feEql(feMul(feToMont(r_limbs), z2), acc_x)) return true;
    const r_plus_n = @addWithOverflow(r_u256, N_U256);
    if (r_plus_n[1] == 0 and r_plus_n[0] < P_U256) {
        if (feEql(feMul(feToMont(toLimbs(r_plus_n[0])), z2), acc_x)) return true;
    }
    return false;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn refMulModP(a: u256, b: u256) u256 {
    return @intCast((@as(u512, a) * b) % P_U256);
}

fn refMulModN(a: u256, b: u256) u256 {
    return @intCast((@as(u512, a) * b) % N_U256);
}

test "p256_fast field ops match exact u512 arithmetic across edges and random inputs" {
    const edges = [_]u256{
        0,
        1,
        2,
        std.math.maxInt(u64),
        (@as(u256, 1) << 64) - 1,
        (@as(u256, 1) << 128) - 1,
        (@as(u256, 1) << 192) - 1,
        P_U256 - 1,
        P_U256 - 2,
        R_P_U256,
        R2_P_U256,
    };

    for (edges) |a| {
        const al = toLimbs(a);
        const exp_dbl: u256 = @intCast((@as(u512, a) + a) % P_U256);
        try testing.expectEqual(exp_dbl, fromLimbs(feDouble(al)));

        const am = feToMont(al);
        const sqr_res = fromLimbs(feMul(feSqr(am), .{ 1, 0, 0, 0 }));
        try testing.expectEqual(refMulModP(a, a), sqr_res);

        for (edges) |b| {
            const bl = toLimbs(b);
            const exp_add: u256 = @intCast((@as(u512, a) + b) % P_U256);
            try testing.expectEqual(exp_add, fromLimbs(feAdd(al, bl)));

            const exp_sub: u256 = if (a >= b) a - b else P_U256 - (b - a);
            try testing.expectEqual(exp_sub, fromLimbs(feSub(al, bl)));

            const bm = feToMont(bl);
            const mul_res = fromLimbs(feMul(feMul(am, bm), .{ 1, 0, 0, 0 }));
            try testing.expectEqual(refMulModP(a, b), mul_res);
        }
    }

    var prng = std.Random.DefaultPrng.init(0x70323536_66617374);
    const rng = prng.random();
    for (0..500) |_| {
        const a = rng.int(u256) % P_U256;
        const b = rng.int(u256) % P_U256;
        const al = toLimbs(a);
        const bl = toLimbs(b);
        try testing.expectEqual(@as(u256, @intCast((@as(u512, a) + b) % P_U256)), fromLimbs(feAdd(al, bl)));
        try testing.expectEqual(if (a >= b) a - b else P_U256 - (b - a), fromLimbs(feSub(al, bl)));
        try testing.expectEqual(@as(u256, @intCast((@as(u512, a) + a) % P_U256)), fromLimbs(feDouble(al)));

        const am = feToMont(al);
        const bm = feToMont(bl);
        try testing.expectEqual(refMulModP(a, b), fromLimbs(feMul(feMul(am, bm), .{ 1, 0, 0, 0 })));
        try testing.expectEqual(refMulModP(a, a), fromLimbs(feMul(feSqr(am), .{ 1, 0, 0, 0 })));

        const sa = rng.int(u256) % N_U256;
        const sb = rng.int(u256) % N_U256;
        try testing.expectEqual(refMulModN(sa, sb), fromLimbs(scalarMul(toLimbs(sa), toLimbs(sb))));
    }
}

test "p256_fast modinv works for P-256 P and N" {
    var prng = std.Random.DefaultPrng.init(0x70323536_696e76);
    const rng = prng.random();
    inline for ([_]u256{ P_U256, N_U256 }) |m| {
        try testing.expectEqual(@as(?u256, null), modinv.inverse(0, m));
        try testing.expectEqual(@as(?u256, null), modinv.inverse(m, m));
        try testing.expectEqual(@as(?u256, 1), modinv.inverse(1, m));
        try testing.expectEqual(@as(?u256, m - 1), modinv.inverse(m - 1, m));
        for (0..300) |_| {
            var a = rng.int(u256) % m;
            if (a == 0) a = 1;
            const inv = modinv.inverse(a, m) orelse return error.TestUnexpectedResult;
            try testing.expect(inv < m);
            try testing.expectEqual(@as(u512, 1), (@as(u512, a) * inv) % m);
        }
    }
}

test "p256_fast comptime G_TABLE matches runtime buildOddAffineTable" {
    const g_aff: Aff = .{
        .x = feToMont(toLimbs(GX_U256)),
        .y = feToMont(toLimbs(GY_U256)),
    };
    var runtime_table: [G_TABLE_LEN]Aff = undefined;
    try testing.expect(buildOddAffineTable(G_TABLE_LEN, g_aff, &runtime_table));
    for (0..G_TABLE_LEN) |i| {
        try testing.expectEqual(G_TABLE[i].x, runtime_table[i].x);
        try testing.expectEqual(G_TABLE[i].y, runtime_table[i].y);
    }
}

test "p256_fast differential against std.crypto ECDSA across 200 random signatures" {
    const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    var prng = std.Random.DefaultPrng.init(0x70323536_64696666);
    const rng = prng.random();

    for (0..200) |i| {
        var seed: [Ecdsa.KeyPair.seed_length]u8 = undefined;
        rng.bytes(&seed);
        const kp = try Ecdsa.KeyPair.generateDeterministic(seed);
        var msg: [32]u8 = undefined;
        rng.bytes(&msg);
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&msg, &h, .{});
        const sig = try kp.sign(&msg, null);
        const pk = kp.public_key.toUncompressedSec1();

        // Valid signature must pass.
        try testing.expect(verify(&h, &sig.r, &sig.s, pk[1..33], pk[33..65]));

        // Malleable n - s must also pass per EIP-7951.
        const s_val = std.mem.readInt(u256, &sig.s, .big);
        var s_neg: [32]u8 = undefined;
        std.mem.writeInt(u256, &s_neg, N_U256 - s_val, .big);
        try testing.expect(verify(&h, &sig.r, &s_neg, pk[1..33], pk[33..65]));

        // Perturbed bit must fail.
        var bad_r = sig.r;
        bad_r[i % 32] ^= 1;
        try testing.expect(!verify(&h, &bad_r, &sig.s, pk[1..33], pk[33..65]));
    }
}

test "p256_fast accepts r + n < p wrap-around x-coordinate" {
    // Construct a valid signature whose R'.x = r + n < p by choosing Q = G and scanning
    // small k*G or explicitly picking k with x >= n? Even simpler: find a point k*G?
    // Probability of x >= n is (p - n)/p ≈ 2^-32, so instead pick a valid curve point
    // directly with x in [n, p): x = n + delta where x^3 - 3x + b is a quadratic residue mod p.
    var x: u256 = N_U256 + 1;
    var found_x: u256 = 0;
    var found_y: u256 = 0;
    // P-256 has p ≡ 3 (mod 4), so sqrt(z) = z^((p+1)/4) mod p.
    const exp = (P_U256 + 1) >> 2;
    for (0..64) |_| {
        const x2 = refMulModP(x, x);
        const x3 = refMulModP(x2, x);
        const three_x = refMulModP(3, x);
        const rhs = ctAddP(ctSubP(x3, three_x), B_U256);
        const y = ctPowModP(rhs, exp);
        if (refMulModP(y, y) == rhs) {
            found_x = x;
            found_y = y;
            break;
        }
        x += 1;
    }
    try testing.expect(found_x > N_U256 and found_x < P_U256);

    // Choose h = 0, r = found_x - n, s = r, Q = (found_x, found_y):
    // u1 = 0, u2 = r * r^-1 = 1, so R' = 1 * Q = (found_x, found_y), and R'.x mod n == r!
    const r_val = found_x - N_U256;
    const h: [32]u8 = @splat(0);
    var r_bytes: [32]u8 = undefined;
    var qx_bytes: [32]u8 = undefined;
    var qy_bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &r_bytes, r_val, .big);
    std.mem.writeInt(u256, &qx_bytes, found_x, .big);
    std.mem.writeInt(u256, &qy_bytes, found_y, .big);

    try testing.expect(verify(&h, &r_bytes, &r_bytes, &qx_bytes, &qy_bytes));

    // And r + 1 must fail.
    var bad_r: [32]u8 = undefined;
    std.mem.writeInt(u256, &bad_r, r_val + 1, .big);
    try testing.expect(!verify(&h, &bad_r, &r_bytes, &qx_bytes, &qy_bytes));
}
fn wnaf256Ref(comptime w: u5, scalar: u256, out: *[257]i16) usize {
    const mask: u64 = (@as(u64, 1) << w) - 1;
    const half: i32 = @as(i32, 1) << (w - 1);
    const full: i32 = @as(i32, 1) << w;
    var k: u257 = scalar;
    var i: usize = 0;
    while (k != 0) : (i += 1) {
        if ((@as(u64, @truncate(k)) & 1) != 0) {
            var d: i32 = @intCast(@as(u64, @truncate(k)) & mask);
            if (d >= half) {
                d -= full;
                k += @as(u257, @intCast(-d));
            } else {
                k -= @as(u257, @intCast(d));
            }
            out[i] = @intCast(d);
        } else {
            out[i] = 0;
        }
        k >>= 1;
    }
    return i;
}

test "p256_fast ctz-skip wnaf256 matches bit-by-bit reference identically for W_G=9 and W_Q=5" {
    var prng = std.Random.DefaultPrng.init(0x256_c72_beef);
    const rng = prng.random();
    const edge_scalars = [_]u256{
        0,
        1,
        2,
        3,
        15,
        16,
        31,
        32,
        255,
        256,
        511,
        512,
        @as(u256, 1) << 255,
        (@as(u256, 1) << 255) - 1,
        N_U256 - 1,
        std.math.maxInt(u256),
        0xAAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA_AAAA,
        0x5555_5555_5555_5555_5555_5555_5555_5555_5555_5555_5555_5555_5555_5555_5555_5555,
    };
    inline for (.{ W_G, W_Q }) |w| {
        var got: [257]i16 = undefined;
        var ref: [257]i16 = undefined;
        for (edge_scalars) |s| {
            @memset(&got, 0x77);
            @memset(&ref, 0x77);
            const lg = wnaf256(w, s, &got);
            const lr = wnaf256Ref(w, s, &ref);
            try testing.expectEqual(lr, lg);
            try testing.expectEqualSlices(i16, ref[0..lr], got[0..lg]);
            for (got[lg..]) |tail| try testing.expectEqual(@as(i16, 0), tail);
        }
        for (0..256) |_| {
            const s = rng.int(u256);
            const lg = wnaf256(w, s, &got);
            const lr = wnaf256Ref(w, s, &ref);
            try testing.expectEqual(lr, lg);
            try testing.expectEqualSlices(i16, ref[0..lr], got[0..lg]);
        }
    }
}

test "p256_fast feSub handles aliased, zero, and constant limbs without register clobber" {
    const zero: Limbs = .{ 0, 0, 0, 0 };
    const one: Limbs = .{ 1, 0, 0, 0 };
    const p_minus_1: Limbs = toLimbs(P_U256 - 1);
    const same_limbs: Limbs = .{ 0x1111111111111111, 0x1111111111111111, 0x1111111111111111, 0x1111111111111111 };
    const cases = [_]Limbs{ zero, one, p_minus_1, same_limbs, .{ 0, 1, 0, 1 }, .{ 1, 0, 1, 0 }, R_P, R2_P };
    for (cases) |a| {
        for (cases) |b| {
            const got = fromLimbs(feSub(a, b));
            const want = ctSubP(fromLimbs(a), fromLimbs(b));
            try testing.expectEqual(want, got);
        }
    }
}
