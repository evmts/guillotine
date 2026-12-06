//! secp256k1 base field arithmetic modulo p = 2^256 - 2^32 - 977.
//!
//! Field elements are canonical `u256` values in [0, p). Multiplication and
//! squaring work on four 64-bit limbs and reduce with the Solinas identity
//! 2^256 ≡ 0x1000003D1 (mod p), so no operation divides.
//!
//! WARNING: UNAUDITED and variable time. Use only on public data such as
//! signature recovery inputs.

const std = @import("std");
const builtin = @import("builtin");
const modinv = @import("secp256k1_modinv.zig");

const use_x86_adx = builtin.cpu.arch == .x86_64 and
    (builtin.os.tag == .linux or builtin.os.tag == .macos) and
    std.Target.x86.featureSetHas(builtin.cpu.features, .adx) and
    std.Target.x86.featureSetHas(builtin.cpu.features, .bmi2);

pub const P: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F;

/// 2^256 mod p.
pub const fold: u64 = 0x1000003D1;

/// A primitive cube root of unity modulo p. The map (x, y) -> (beta*x, y)
/// is the curve endomorphism that multiplies a point by `scalar.lambda`.
pub const beta: u256 = 0x7AE96A2B657C07106E64479EAC3434E99CF0497512F58995C1396C28719501EE;

// a + b - p when a + b >= p, else a + b, for a and b below p. Adding `fold`
// to the low 256 bits of the sum subtracts p modulo 2^256, and a + b >= p
// exactly when the sum or that addition carries out of 256 bits.
inline fn addCanonical(a: u256, b: u256) u256 {
    const sum = @addWithOverflow(a, b);
    const shifted = @addWithOverflow(sum[0], @as(u256, fold));
    return if ((sum[1] | shifted[1]) != 0) shifted[0] else sum[0];
}

/// Adds canonical field elements.
pub inline fn feAdd(a: u256, b: u256) u256 {
    if (!@inComptime() and builtin.mode == .small) return feAddSmall(a, b);
    return addCanonical(a, b);
}

noinline fn feAddSmall(a: u256, b: u256) u256 {
    return addCanonical(a, b);
}

/// Subtracts canonical field elements.
pub inline fn feSub(a: u256, b: u256) u256 {
    if (!@inComptime() and builtin.mode == .small) return feSubSmall(a, b);
    const diff = @subWithOverflow(a, b);
    return if (diff[1] != 0) diff[0] -% fold else diff[0];
}

noinline fn feSubSmall(a: u256, b: u256) u256 {
    const diff = @subWithOverflow(a, b);
    return if (diff[1] != 0) diff[0] -% fold else diff[0];
}

/// Halves a canonical field element: (a + p) / 2 when a is odd.
pub inline fn feHalf(a: u256) u256 {
    const odd: u256 = 0 -% (a & 1);
    const sum = @addWithOverflow(a, P & odd);
    return (sum[0] >> 1) | (@as(u256, sum[1]) << 255);
}

/// Negates a canonical field element.
pub inline fn feNeg(a: u256) u256 {
    return if (a == 0) 0 else P - a;
}

inline fn limbs(a: u256) [4]u64 {
    return .{
        @truncate(a),
        @truncate(a >> 64),
        @truncate(a >> 128),
        @truncate(a >> 192),
    };
}

// Canonical value of low + carries * 2^256 for carries of at most 2.
fn reduceCarries(low: u256, carries: u64) u256 {
    const first = @addWithOverflow(low, @as(u256, carries * fold));
    // A wrap leaves less than 2^35, so one more fold cannot wrap.
    const second = first[0] + @as(u256, first[1]) * fold;
    return if (second >= P) second - P else second;
}

/// Reduces a 512-bit value modulo p using the Solinas identity `2^256 ≡ fold (mod p)`.
pub inline fn reduce512(value: u512) u256 {
    const lo: u256 = @truncate(value);
    const hi: u256 = @truncate(value >> 256);
    const sum: u320 = if (comptime builtin.cpu.arch == .aarch64)
        @as(u320, lo) + (@as(u320, hi) << 32) + @as(u320, hi) * 977
    else
        @as(u320, lo) + @as(u320, hi) * fold;
    const sum_lo: u256 = @truncate(sum);
    const sum_hi: u64 = @intCast(sum >> 256);
    const folded: u320 = @as(u320, sum_lo) + @as(u128, sum_hi) * fold;
    const body: u256 = @truncate(folded);
    const carry: u64 = @intCast(folded >> 256);
    const s3: u64 = @truncate(body >> 192);
    if (carry != 0 or s3 == std.math.maxInt(u64)) {
        @branchHint(.unlikely);
        return reduceCarries(body, carry);
    }
    return body;
}

const fe_sqr_n_adx_asm =
    \\push %rbp
    \\push %rbx
    \\push %r12
    \\push %r13
    \\push %r14
    \\push %r15
    \\push %rsi
    \\push %rdi
    \\mov 8(%rdi), %rsi
    \\mov 16(%rdi), %rbp
    \\mov 24(%rdi), %rcx
    \\mov 0(%rdi), %rdi
    \\1:
    \\mov %rdi, %rdx
    \\mulx %rsi, %r9, %r10
    \\mulx %rbp, %rax, %r11
    \\add %rax, %r10
    \\mulx %rcx, %rax, %r12
    \\adc %rax, %r11
    \\adc $0, %r12
    \\mov %rsi, %rdx
    \\mulx %rbp, %rax, %rbx
    \\mulx %rcx, %r14, %r13
    \\add %rax, %r11
    \\adc %rbx, %r12
    \\adc $0, %r13
    \\add %r14, %r12
    \\adc $0, %r13
    \\mov %rbp, %rdx
    \\mulx %rcx, %rax, %r14
    \\add %rax, %r13
    \\adc $0, %r14
    \\xor %r15d, %r15d
    \\add %r9, %r9
    \\adc %r10, %r10
    \\adc %r11, %r11
    \\adc %r12, %r12
    \\adc %r13, %r13
    \\adc %r14, %r14
    \\adc $0, %r15
    \\mov %rdi, %rdx
    \\mulx %rdx, %r8, %rax
    \\add %rax, %r9
    \\mov %rsi, %rdx
    \\mulx %rdx, %rax, %rbx
    \\adc %rax, %r10
    \\adc %rbx, %r11
    \\mov %rbp, %rdx
    \\mulx %rdx, %rax, %rbx
    \\adc %rax, %r12
    \\adc %rbx, %r13
    \\mov %rcx, %rdx
    \\mulx %rdx, %rax, %rbx
    \\adc %rax, %r14
    \\adc %rbx, %r15
    \\movabs $0x1000003D1, %rdx
    \\xor %ecx, %ecx
    \\mulx %r12, %rax, %rbx
    \\adcx %rax, %r8
    \\adox %rbx, %r9
    \\mulx %r13, %rax, %rbx
    \\adcx %rax, %r9
    \\adox %rbx, %r10
    \\mulx %r14, %rax, %rbx
    \\adcx %rax, %r10
    \\adox %rbx, %r11
    \\mulx %r15, %rax, %rbx
    \\adcx %rax, %r11
    \\adox %rcx, %rbx
    \\adcx %rcx, %rbx
    \\mulx %rbx, %rax, %rcx
    \\add %rax, %r8
    \\adc %rcx, %r9
    \\adc $0, %r10
    \\adc $0, %r11
    \\sbb %rax, %rax
    \\and %rdx, %rax
    \\add %rax, %r8
    \\adc $0, %r9
    \\adc $0, %r10
    \\adc $0, %r11
    \\mov %r8, %rdi
    \\mov %r9, %rsi
    \\mov %r10, %rbp
    \\mov %r11, %rcx
    \\subq $1, 8(%rsp)
    \\jnz 1b
    \\add %rdx, %rdi
    \\adc $0, %rsi
    \\adc $0, %rbp
    \\adc $0, %rcx
    \\cmovc %rdi, %r8
    \\cmovc %rsi, %r9
    \\cmovc %rbp, %r10
    \\cmovc %rcx, %r11
    \\pop %rdi
    \\mov %r8, 0(%rdi)
    \\mov %r9, 8(%rdi)
    \\mov %r10, 16(%rdi)
    \\mov %r11, 24(%rdi)
    \\add $8, %rsp
    \\pop %r15
    \\pop %r14
    \\pop %r13
    \\pop %r12
    \\pop %rbx
    \\pop %rbp
    \\ret
;

/// SysV x86_64 ADX+BMI2 repeated modular squaring (`n >= 1`) mod secp256k1 P.
///
/// The four limbs stay in rdi, rsi, rbp and rcx between rounds, so a round
/// does not wait on a store. Each round leaves any 256-bit representative of
/// the square (three Solinas folds, no comparison with p), which the next
/// round accepts; the single conditional subtraction of p runs after the loop.
fn feSqrNAdxImpl() callconv(.naked) void {
    asm volatile (fe_sqr_n_adx_asm);
}

const FeSqrNFn = *const fn (*[4]u64, usize) callconv(.c) void;

inline fn feSqrNAdx(inout: *[4]u64, n: usize) void {
    @as(FeSqrNFn, @ptrCast(&feSqrNAdxImpl))(inout, n);
}

inline fn pack(l: [4]u64) u256 {
    return @as(u256, l[0]) | (@as(u256, l[1]) << 64) | (@as(u256, l[2]) << 128) | (@as(u256, l[3]) << 192);
}

/// Multiplies two 256-bit values modulo p. Inputs need not be canonical;
/// the result is.
pub inline fn feMul(a: u256, b: u256) u256 {
    if (!@inComptime() and builtin.mode == .small) return feMulSmall(a, b);
    return reduce512(mulWide(a, b));
}

/// The 512-bit product a*b. On x86_64 it is built by operand scanning: four
/// rows of four 64x64 products, each row added into the running sum through
/// one carry chain. LLVM lowers that to 16 `mulx` with fewer spills than its
/// generic 512-bit multiply.
pub inline fn mulWide(a: u256, b: u256) u512 {
    if (@inComptime() or builtin.cpu.arch != .x86_64) return @as(u512, a) * b;
    const x = limbs(a);
    const y = limbs(b);
    var r: [8]u64 = @splat(0);
    inline for (0..4) |i| {
        var carry: u64 = 0;
        inline for (0..4) |j| {
            // At most (2^64-1)^2 + 2*(2^64-1) = 2^128 - 1.
            const t = @as(u128, x[j]) * y[i] + r[i + j] + carry;
            r[i + j] = @truncate(t);
            carry = @intCast(t >> 64);
        }
        r[i + 4] = carry;
    }
    var out: u512 = 0;
    inline for (0..8) |i| out |= @as(u512, r[i]) << (64 * i);
    return out;
}

noinline fn feMulSmall(a: u256, b: u256) u256 {
    return reduce512(@as(u512, a) * b);
}

/// Squares a 256-bit value modulo p. The six cross products are computed
/// once and doubled, so squaring takes ten limb products instead of sixteen.
pub inline fn feSqr(a: u256) u256 {
    if (!@inComptime() and builtin.mode == .small) return feMulSmall(a, a);
    const x = limbs(a);

    // Cross products x[i]*x[j] for i < j, as rows at limbs 1, 3 and 5:
    // x0*(x1, x2, x3), x1*(x2, x3) and x2*x3. Each row is exact in its width.
    const w01 = @as(u128, x[0]) * x[1];
    const w02 = @as(u128, x[0]) * x[2];
    const w03 = @as(u128, x[0]) * x[3];
    const w12 = @as(u128, x[1]) * x[2];
    const w13 = @as(u128, x[1]) * x[3];
    const w23 = @as(u128, x[2]) * x[3];
    const row0: u256 = @as(u256, w01) + (@as(u256, w02) << 64) + (@as(u256, w03) << 128);
    const row1: u192 = @as(u192, w12) + (@as(u192, w13) << 64);
    // Their sum is below 2^384 and sits at limb 1 of the square.
    const cross: u384 = @as(u384, row0) + (@as(u384, row1) << 128) + (@as(u384, w23) << 256);

    // The diagonal squares x[i]^2 tile the eight limbs without overlap.
    var diagonal: u512 = 0;
    inline for (0..4) |i| diagonal |= @as(u512, @as(u128, x[i]) * x[i]) << (128 * i);

    // a^2 = diagonal + 2 * cross * 2^64, which is below 2^512.
    return reduce512(diagonal + (@as(u512, cross) << 65));
}

/// Squares `a` `n` times.
pub fn feSqrN(a: u256, n: usize) u256 {
    if (n == 0) return a;
    if (comptime use_x86_adx) {
        var cur = limbs(a);
        feSqrNAdx(&cur, n);
        return pack(cur);
    }
    var result = a;
    for (0..n) |_| result = feSqr(result);
    return result;
}

// Build powers a^(2^k-1) and the common 246-bit exponent prefix of
// p-2 and (p+1)/4 (223 one bits, a zero bit, then 22 one bits).
fn fePowerPrefix(a: u256, x2: u256) u256 {
    const x3 = feMul(feSqr(x2), a);
    const x6 = feMul(feSqrN(x3, 3), x3);
    const x9 = feMul(feSqrN(x6, 3), x3);
    const x11 = feMul(feSqrN(x9, 2), x2);
    const x22 = feMul(feSqrN(x11, 11), x11);
    const x44 = feMul(feSqrN(x22, 22), x22);
    const x88 = feMul(feSqrN(x44, 44), x44);
    const x176 = feMul(feSqrN(x88, 88), x88);
    const x220 = feMul(feSqrN(x176, 44), x44);
    const x223 = feMul(feSqrN(x220, 3), x3);
    return feMul(feSqrN(x223, 23), x22);
}

/// Inverts a field element. Returns 0 for 0; the input need not be canonical.
pub fn feInv(a: u256) u256 {
    const canonical = if (a >= P) a - P else a;
    return modinv.inverse(canonical, P) orelse 0;
}

// a^(p-2) by Fermat's theorem: the common prefix with 0000101101 appended,
// for 255 squarings and 15 multiplications. Kept as an independent check on
// `feInv`.
fn feInvFermat(a: u256) u256 {
    const x2 = feMul(feSqr(a), a);
    const prefix = fePowerPrefix(a, x2);
    const t = feMul(feSqrN(prefix, 5), a);
    const u = feMul(feSqrN(t, 3), x2);
    return feMul(feSqrN(u, 2), a);
}

/// Returns a square root of the canonical element `a`, or null when `a` is
/// not a quadratic residue.
pub fn feSqrt(a: u256) ?u256 {
    // p ≡ 3 mod 4. Append 00001100 for a^((p+1)/4).
    const x2 = feMul(feSqr(a), a);
    const prefix = fePowerPrefix(a, x2);
    const root = feSqrN(feMul(feSqrN(prefix, 6), x2), 2);
    return if (feSqr(root) == a) root else null;
}

test "field multiplication and squaring match wide modular arithmetic" {
    const max: u256 = std.math.maxInt(u256);
    const wide_fold: u256 = fold;
    const edge = [_]u256{
        0,
        1,
        2,
        wide_fold,
        P - 1,
        P,
        P + 1,
        max,
        max - wide_fold,
        1 << 255,
        (1 << 128) - 1,
        (1 << 192) - 1,
        std.math.maxInt(u64),
        1 << 64,
        max ^ ((1 << 64) - 1),
        max >> 1,
        0xFFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000,
    };
    for (edge) |a| {
        try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * a % P)), feSqr(a));
        for (edge) |b| {
            try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * b % P)), feMul(a, b));
        }
    }

    var prng = std.Random.DefaultPrng.init(0x6669656c64);
    const random = prng.random();
    for (0..4000) |i| {
        // Mix dense, sparse and near-boundary operands.
        var a = random.int(u256);
        var b = random.int(u256);
        if (i % 4 == 1) a |= max << 128;
        if (i % 4 == 2) b = max - (b >> 200);
        if (i % 4 == 3) a = P - (a >> 220);
        try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * b % P)), feMul(a, b));
        try std.testing.expectEqual(@as(u256, @intCast(@as(u512, a) * a % P)), feSqr(a));
        try std.testing.expectEqual(@as(u256, @intCast(@as(u512, b) * b % P)), feSqr(b));
    }
}

test "operand-scanning product equals the 512-bit product" {
    const max: u256 = std.math.maxInt(u256);
    const low: u256 = std.math.maxInt(u64);
    const edge = [_]u256{
        0,                  1,                  2,               low,              low + 1,       low << 64,
        low << 128,         low << 192,         max,             max - 1,          max >> 1,      1 << 255,
        P,                  P - 1,              (1 << 128) - 1,  (1 << 192) - 1,   max ^ low,     max ^ (low << 64),
        max ^ (low << 128), max ^ (low << 192), (low << 64) | 1, (1 << 192) | low, (1 << 64) | 1, 0xFFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000,
    };
    for (edge) |a| {
        for (edge) |b| try std.testing.expectEqual(@as(u512, a) * b, mulWide(a, b));
    }

    var prng = std.Random.DefaultPrng.init(0x6d756c57696465);
    const random = prng.random();
    for (0..20000) |i| {
        var a = random.int(u256);
        var b = random.int(u256);
        // Saturated and empty limbs drive every carry of the four rows.
        inline for (0..4) |limb| {
            const pick = random.uintLessThan(u8, 8);
            if (pick == 0) a |= low << (64 * limb);
            if (pick == 1) a &= ~(low << (64 * limb));
            if (pick == 2) b |= low << (64 * limb);
            if (pick == 3) b &= ~(low << (64 * limb));
        }
        if (i % 16 == 0) b = a;
        try std.testing.expectEqual(@as(u512, a) * b, mulWide(a, b));
    }
}

test "repeated squaring matches wide modular arithmetic for any 256-bit input" {
    const max: u256 = std.math.maxInt(u256);
    const wide_fold: u256 = fold;
    const edge = [_]u256{
        0,                                                                  1,                                                                  2,         wide_fold,      wide_fold - 1,   P - 1,
        P,                                                                  P + 1,                                                              max,       max - 1,        max - wide_fold, max - wide_fold + 1,
        1 << 255,                                                           (1 << 255) - 1,                                                     1 << 128,  (1 << 128) - 1, (1 << 192) - 1,  max << 64,
        max << 128,                                                         max << 192,                                                         max >> 64, P - wide_fold,  (P + 1) / 2,     (P - 1) / 2,
        // Square roots of values at the top of the range, which reduce through the rare carries.
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF00000000000000000000000000000000, 0x00000000000000000000000000000001000000000000000000000000000003D1,
    };
    for (edge) |a| {
        var expected: u256 = a;
        for (1..9) |n| {
            expected = @intCast(@as(u512, expected) * expected % P);
            try std.testing.expectEqual(expected, feSqrN(a, n));
        }
    }
    try std.testing.expectEqual(max, feSqrN(max, 0));

    var prng = std.Random.DefaultPrng.init(0x7371724e);
    const random = prng.random();
    for (0..3000) |i| {
        var a = random.int(u256);
        if (i % 4 == 1) a |= max << 128;
        if (i % 4 == 2) a = max - (a >> 200);
        if (i % 4 == 3) a = P - (a >> 220);
        const n = 1 + random.uintLessThan(usize, if (i % 50 == 0) 300 else 6);
        var expected: u256 = a;
        for (0..n) |_| expected = @intCast(@as(u512, expected) * expected % P);
        try std.testing.expectEqual(expected, feSqrN(a, n));
    }
}

test "field addition matches wide modular arithmetic on canonical boundaries" {
    const wide_fold: u256 = fold;
    const edge = [_]u256{
        0,           1,             2,              wide_fold,         wide_fold - 1,        wide_fold + 1,
        P - 1,       P - 2,         P - wide_fold,  P - wide_fold - 1, P - wide_fold + 1,    (P - 1) / 2,
        (P + 1) / 2, 1 << 255,      (1 << 255) - 1, (1 << 255) + 1,    P - (wide_fold << 1), P - (wide_fold << 1) - 1,
        1 << 32,     (1 << 64) - 1, 1 << 64,        (1 << 192) - 1,
    };
    for (edge) |a| {
        for (edge) |b| {
            try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) + b) % P)), feAdd(a, b));
        }
    }
    var prng = std.Random.DefaultPrng.init(0x6665416464);
    const random = prng.random();
    for (0..20000) |i| {
        var a = random.int(u256) % P;
        var b = random.int(u256) % P;
        if (i % 4 == 1) a = P - 1 - (a >> 200);
        if (i % 4 == 2) b = P - 1 - (b >> 220);
        if (i % 4 == 3) b = P - a - 1 + random.uintLessThan(u256, 3);
        if (b >= P) b = P - 1;
        try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) + b) % P)), feAdd(a, b));
    }
}

test "512-bit reduction matches wide modular arithmetic on carry boundaries" {
    const max: u256 = std.math.maxInt(u256);
    const wide_fold: u256 = fold;
    const lows = [_]u256{
        0,                   1,                      P - 1,               P,
        P + 1,               max,                    max - 1,             max - wide_fold,
        max - wide_fold + 1, max - (wide_fold << 1), max - (1 << 35),     max - (1 << 66),
        max - (1 << 67),     max << 64,              (max << 64) | 0x3D0, (max << 64) | (wide_fold - 1),
        max >> 1,            (max << 64) - 1,        wide_fold,           (1 << 255) + 5,
    };
    const highs = [_]u256{
        0,               1,                   2,                   3,             wide_fold, max,
        max - 1,         max >> 1,            P,                   P - 1,         1 << 255,  (1 << 224) - 1,
        max / wide_fold, max / wide_fold + 1, max / wide_fold - 1, (1 << 64) - 1, 1 << 64,   1 << 192,
    };
    for (lows) |low| {
        for (highs) |high| {
            const value = (@as(u512, high) << 256) | low;
            try std.testing.expectEqual(@as(u256, @intCast(value % P)), reduce512(value));
        }
    }
    for ([_]u256{ 0, 1, 2, P - 1, P, P + 1, max, max - wide_fold, max - (wide_fold << 1) + 1 }) |low| {
        for ([_]u64{ 0, 1, 2 }) |carries| {
            const value = (@as(u512, carries) << 256) | low;
            try std.testing.expectEqual(@as(u256, @intCast(value % P)), reduceCarries(low, carries));
        }
    }

    var prng = std.Random.DefaultPrng.init(0x726564756365);
    const random = prng.random();
    for (0..4000) |i| {
        var low = random.int(u256);
        var high = random.int(u256);
        if (i % 4 == 1) low |= max << 64;
        if (i % 4 == 2) low = max - (low >> 190);
        if (i % 4 == 3) high = max - (high >> 190);
        const value = (@as(u512, high) << 256) | low;
        try std.testing.expectEqual(@as(u256, @intCast(value % P)), reduce512(value));
    }
}

test "field addition, negation, inversion and square roots" {
    try std.testing.expectEqual(@as(u256, 0), feAdd(P - 1, 1));
    try std.testing.expectEqual(P - 2, feAdd(P - 1, P - 1));
    try std.testing.expectEqual(P - 1, feSub(0, 1));
    try std.testing.expectEqual(@as(u256, 0), feNeg(0));
    try std.testing.expectEqual(@as(u256, 0), feHalf(0));
    try std.testing.expectEqual((P + 1) / 2, feHalf(1));
    try std.testing.expectEqual((P - 1) / 2, feHalf(P - 1));
    try std.testing.expectEqual(@as(u256, 1), feNeg(P - 1));
    try std.testing.expectEqual(@as(u256, 0), feInv(0));
    try std.testing.expectEqual(@as(u256, 1), feInv(1));
    try std.testing.expectEqual(P - 1, feInv(P - 1));
    try std.testing.expectEqual(@as(u256, 0), feInv(P));
    try std.testing.expectEqual(@as(u256, 1), feInv(P + 1));
    try std.testing.expectEqual(@as(u256, 0), feInvFermat(0));
    try std.testing.expectEqual(@as(?u256, 0), feSqrt(0));
    try std.testing.expectEqual(@as(?u256, null), feSqrt(P - 1));

    // beta is a primitive cube root of unity.
    try std.testing.expect(beta != 1);
    try std.testing.expectEqual(@as(u256, 1), feMul(feSqr(beta), beta));

    var prng = std.Random.DefaultPrng.init(0x736563703235366b);
    const random = prng.random();
    for (0..200) |_| {
        const a = random.int(u256) % P;
        const b = random.int(u256) % P;
        try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) + b) % P)), feAdd(a, b));
        try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) + P - b) % P)), feSub(a, b));
        try std.testing.expectEqual(feSub(0, a), feNeg(a));
        try std.testing.expectEqual(a, feAdd(feHalf(a), feHalf(a)));
        try std.testing.expect(feHalf(a) < P);
        if (a != 0) try std.testing.expectEqual(@as(u256, 1), feMul(a, feInv(a)));
        try std.testing.expectEqual(feInvFermat(a), feInv(a));
        const squared = feSqr(a);
        const root = feSqrt(squared) orelse return error.TestUnexpectedResult;
        try std.testing.expect(root == a or root == feNeg(a));
    }
}
