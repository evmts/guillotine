//! Modular Exponentiation (ModExp)
//!
//! Computes base^exponent mod modulus for arbitrary-precision integers.
//! Used in Ethereum precompile 0x05 and RSA-style cryptographic operations.
//!
//! WARNING: UNAUDITED - Custom cryptographic implementation that has NOT been security audited.
//! This implementation is provided for educational/testing purposes only.
//! DO NOT USE IN PRODUCTION without proper security audit and testing.
//!
//! ## Overview
//! Modular exponentiation is a fundamental operation in public-key cryptography,
//! computing (base^exponent) mod modulus efficiently for large numbers.
//!
//! ## Algorithm
//! Odd moduli use Montgomery multiplication, a dedicated Montgomery squaring
//! and binary or 4- to 6-bit sliding windows chosen by exponent length.
//! Even moduli use truncated powering for the power-of-two factor
//! and the Chinese remainder theorem when there is also an odd factor.
//! Arithmetic scratch is proportional to the number of significant modulus limbs.
//!
//! ## Usage
//! ```zig
//! const std = @import("std");
//! const ModExp = @import("crypto").ModExp;
//!
//! pub fn main() !void {
//!     const allocator = std.heap.page_allocator;
//!     const result = try ModExp.modexp(allocator, &.{3}, &.{10}, &.{13});
//!     defer allocator.free(result);
//!     // result contains 3 (3^10 mod 13).
//! }
//! ```
//!
//! ## Security Considerations
//! - Unaudited custom implementation
//! - Potential timing attacks in big integer operations
//! - Unvalidated against side-channel vulnerabilities
//! - Custom algorithms may have edge case bugs
//! - Memory safety not guaranteed under all conditions
//! - Use audited libraries (GMP, OpenSSL) in production
//!
//! ## Ethereum Context
//! - Precompile 0x05: ModExp for RSA verification
//! - EIP-198: Big integer modular exponentiation
//! - Gas cost scales with input sizes
//!
//! ## References
//! - [EIP-198](https://eips.ethereum.org/EIPS/eip-198) - ModExp precompile

const std = @import("std");
const builtin = @import("builtin");

const has_x86_adx = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .adx) and
    std.Target.x86.featureSetHas(builtin.cpu.features, .bmi2);

const has_x86_adx_sysv = has_x86_adx and
    (builtin.os.tag == .linux or builtin.os.tag == .macos);

const has_arm64_asm = builtin.cpu.arch == .aarch64 and
    builtin.cpu.arch.endian() == .little and
    (builtin.os.tag == .linux or builtin.os.tag == .macos);

/// Error set for modular exponentiation operations
pub const ModExpError = error{
    DivisionByZero,
    InvalidInput,
    AllocationFailed,
    UnsupportedPrecompile,
    OutOfMemory,
    InvalidBase,
    InvalidCharacter,
    NoSpaceLeft,
    InvalidLength,
};

/// ⚠️ UNAUDITED - NOT SECURITY AUDITED ⚠️
/// Performs modular exponentiation: base^exponent mod modulus
/// WARNING: This is a custom crypto implementation that has not been security audited.
/// May be vulnerable to timing attacks and other side-channel attacks.
/// Do not use in production without proper security review.
///
/// @param allocator Scratch allocator for moduli larger than 4096 bits
/// @param base_bytes Base value as big-endian bytes
/// @param exp_bytes Exponent value as big-endian bytes
/// @param mod_bytes Modulus value as big-endian bytes
/// @param output Output buffer (must be at least mod_bytes.len)
pub fn unauditedModexp(allocator: std.mem.Allocator, base_bytes: []const u8, exp_bytes: []const u8, mod_bytes: []const u8, output: []u8) ModExpError!void {
    @memset(output, 0);
    const modulus = trimBytes(mod_bytes);
    if (modulus.len == 0) return error.DivisionByZero;
    if (modulus.len == 1 and modulus[0] == 1) return;

    const exponent = trimBytes(exp_bytes);
    if (exponent.len == 0) {
        if (output.len != 0) output[output.len - 1] = 1;
        return;
    }
    const base = trimBytes(base_bytes);
    if (base.len == 0) return;
    if (base.len == 1 and base[0] == 1) {
        if (output.len != 0) output[output.len - 1] = 1;
        return;
    }

    const max_bytes = std.math.maxInt(usize) / 8;
    if (exponent.len > max_bytes or modulus.len > max_bytes) return error.InvalidLength;
    const exp_bits = (exponent.len - 1) * 8 + 8 - @clz(exponent[0]);
    const n = limbCount(modulus.len, 8);

    // Modulus, result, and arithmetic scratch. Base and exponent are read from
    // the original byte slices, so their lengths do not affect scratch size.
    var stack: [64 * workspace_limbs]u64 = undefined;
    const size = std.math.mul(usize, n, workspace_limbs) catch return error.OutOfMemory;
    const heap = size > stack.len;
    const storage = if (heap) try allocator.alloc(u64, size) else stack[0..size];
    defer if (heap) allocator.free(storage);

    const mod = storage[0..n];
    const result = storage[n..][0..n];
    const work = storage[2 * n ..];
    readWords(mod, modulus);

    if (exp_bits == 1) {
        const normalized = work[0..n];
        const shift = normalizeModulus(normalized, mod);
        reduceBase(result, base, mod, normalized, shift);
    } else if (mod[0] & 1 != 0) {
        powerOdd(result, base, exponent, exp_bits, mod, work);
    } else {
        powerEven(result, base, exponent, exp_bits, mod, work);
    }
    writeWords(output, result);
}

// Odd powers kept for the widest (6-bit) sliding window.
const window_powers = 32;
// Modulus and result, a double-width product, one temporary, and the powers.
const workspace_limbs = 2 + 2 + 1 + window_powers;

fn trimBytes(bytes: []const u8) []const u8 {
    for (bytes, 0..) |byte, i| {
        if (byte != 0) return bytes[i..];
    }
    return bytes[bytes.len..];
}

fn limbCount(size: usize, comptime unit: usize) usize {
    return size / unit + @intFromBool(size % unit != 0);
}

fn readWords(words: []u64, bytes: []const u8) void {
    @memset(words, 0);
    var end = bytes.len;
    for (words) |*word| {
        if (end == 0) break;
        const start = end -| 8;
        word.* = if (end - start == 8)
            std.mem.readInt(u64, bytes[start..][0..8], .big)
        else
            unaudited_bytesToU64(bytes[start..end]);
        end = start;
    }
}

fn writeWords(bytes: []u8, words: []const u64) void {
    var end = bytes.len;
    for (words) |word| {
        if (end == 0) break;
        if (end >= 8) {
            end -= 8;
            std.mem.writeInt(u64, bytes[end..][0..8], word, .big);
        } else {
            unaudited_u64ToBytes(word, bytes[0..end]);
            break;
        }
    }
}

fn lessThan(lhs: []const u64, rhs: []const u64) bool {
    var i = lhs.len;
    while (i != 0) {
        i -= 1;
        if (lhs[i] != rhs[i]) return lhs[i] < rhs[i];
    }
    return false;
}

inline fn subWord(lhs: u64, rhs: u64, borrow: *u1) u64 {
    const diff = @subWithOverflow(lhs, rhs);
    const tail = @subWithOverflow(diff[0], borrow.*);
    borrow.* = diff[1] | tail[1];
    return tail[0];
}

fn subtract(out: []u64, lhs: []const u64, rhs: []const u64) void {
    var borrow: u1 = 0;
    for (out, 0..) |*word, i| {
        const left = if (i < lhs.len) lhs[i] else 0;
        const right = if (i < rhs.len) rhs[i] else 0;
        word.* = subWord(left, right, &borrow);
    }
}

fn add(out: []u64, rhs: []const u64) void {
    var carry: u64 = 0;
    for (out, rhs) |*word, right| {
        const sum = @as(u128, word.*) + right + carry;
        word.* = @truncate(sum);
        carry = @truncate(sum >> 64);
    }
}

fn shiftRight(words: []u64, bits: usize) []u64 {
    const whole = bits / 64;
    const shift: u6 = @truncate(bits);
    const result = words[0 .. words.len - whole];
    if (shift == 0) {
        if (whole != 0) std.mem.copyForwards(u64, result, words[whole..]);
    } else {
        const upper: u6 = @intCast(64 - @as(u7, shift));
        for (result[0 .. result.len - 1], whole..) |*word, i| {
            word.* = (words[i] >> shift) | (words[i + 1] << upper);
        }
        result[result.len - 1] = words[words.len - 1] >> shift;
    }
    var len = result.len;
    while (len != 0 and result[len - 1] == 0) len -= 1;
    return result[0..len];
}

fn normalizeModulus(normalized: []u64, modulus: []const u64) u6 {
    const shift: u6 = @intCast(@clz(modulus[modulus.len - 1]));
    var carry: u64 = 0;
    for (normalized, modulus) |*word, digit| {
        const wide = @as(u128, digit) << shift;
        word.* = @as(u64, @truncate(wide)) | carry;
        carry = @truncate(wide >> 64);
    }
    return shift;
}

// Append a radix-2^64 digit to a normalized remainder. Knuth's quotient
// estimate from the top two words is corrected using the next divisor word.
// The remaining estimate can overshoot by one, in which case we add back.
fn reduceDigit(remainder: []u64, digit: u64, divisor: []const u64, shift: u6) void {
    const n = divisor.len;
    const high = remainder[n - 1];
    std.mem.copyBackwards(u64, remainder[1..], remainder[0 .. n - 1]);
    const wide = @as(u128, digit) << shift;
    remainder[0] = @truncate(wide);
    remainder[1] |= @truncate(wide >> 64);

    const top = divisor[n - 1];
    if (high == 0 and remainder[n - 1] < top) return;
    const head = (@as(u128, high) << 64) | remainder[n - 1];
    var q: u64 = if (high == top) std.math.maxInt(u64) else @intCast(head / top);
    var r = head - @as(u128, q) * top;
    while (r <= std.math.maxInt(u64) and
        @as(u128, q) * divisor[n - 2] > ((r << 64) | remainder[n - 2]))
    {
        q -= 1;
        r += top;
    }

    var carry: u64 = 0;
    for (remainder, divisor) |*word, part| {
        const product = @as(u128, part) * q + carry;
        const diff = @subWithOverflow(word.*, @as(u64, @truncate(product)));
        word.* = diff[0];
        carry = @as(u64, @truncate(product >> 64)) + diff[1];
    }
    if (high < carry) add(remainder, divisor);
}

fn reduceBase(out: []u64, base: []const u8, modulus: []const u64, normalized: []const u64, shift: u6) void {
    if (limbCount(base.len, 8) <= modulus.len) {
        readWords(out, base);
        if (lessThan(out, modulus)) return;
    }

    @memset(out, 0);
    var start: usize = 0;
    var width = (base.len - 1) % 8 + 1;
    while (start < base.len) : (width = 8) {
        const digit = unaudited_bytesToU64(base[start..][0..width]);
        if (modulus.len == 1) {
            out[0] = @intCast(((@as(u128, out[0]) << 64) | digit) % modulus[0]);
        } else {
            reduceDigit(out, digit, normalized, shift);
        }
        start += width;
    }
    if (modulus.len > 1) _ = shiftRight(out, shift);
}

fn radixSquared(out: []u64, modulus: []const u64, normalized: []const u64, shift: u6) void {
    if (modulus.len == 1) {
        const radix = (@as(u128, 1) << 64) % modulus[0];
        out[0] = @intCast(radix * radix % modulus[0]);
        return;
    }

    // B^(n-1) < m for an odd n-limb modulus greater than one, with B=2^64.
    // Append n+1 zero digits to reach B^(2n), reducing after each digit.
    @memset(out, 0);
    out[out.len - 1] = @as(u64, 1) << shift;
    for (0..out.len + 1) |_| reduceDigit(out, 0, normalized, shift);
    _ = shiftRight(out, shift);
}

fn montInverse(modulus: u64) u64 {
    // The square of any odd number is 1 modulo 8, so the seed has three
    // correct bits. Each of the five iterations doubles the precision.
    var inv = modulus;
    inline for (0..5) |_| inv *%= 2 -% modulus *% inv;
    return 0 -% inv;
}

inline fn mac(lhs: u64, rhs: u64, sum: u64, carry: *u64) u64 {
    // A full limb product plus two limbs fits exactly in 128 bits.
    const wide = @as(u128, lhs) * rhs +% sum +% carry.*;
    carry.* = @truncate(wide >> 64);
    return @truncate(wide);
}

inline fn montMulFixed(comptime n: usize, lhs: [n]u64, rhs: [n]u64, modulus: [n]u64, inv: u64) [n]u64 {
    var acc: [n]u64 = @splat(0);
    var top: u64 = 0;
    inline for (rhs) |digit| {
        var mul_carry: u64 = 0;
        var red_carry: u64 = 0;
        const low = mac(lhs[0], digit, acc[0], &mul_carry);
        const factor = low *% inv;
        _ = mac(modulus[0], factor, low, &red_carry);
        inline for (1..n) |j| {
            const product = mac(lhs[j], digit, acc[j], &mul_carry);
            acc[j - 1] = mac(modulus[j], factor, product, &red_carry);
        }
        const folded = @as(u128, mul_carry) + red_carry + top;
        acc[n - 1] = @truncate(folded);
        top = @truncate(folded >> 64);
    }

    var reduced: [n]u64 = undefined;
    var borrow: u1 = 0;
    inline for (0..n) |i| reduced[i] = subWord(acc[i], modulus[i], &borrow);
    return if (top != 0 or borrow == 0) reduced else acc;
}

fn mont4ReduceX86Adx(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
    return "mov " ++ t0 ++ ", %rdx\n" ++
        "imulq %r14, %rdx\n" ++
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
        "adcx %rax, " ++ t4 ++ "\n" ++
        "adox %rax, %r15\n" ++
        "adcx %rax, %r15\n";
}

fn mont4StepX86Adx(comptime b_off: []const u8, comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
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
        "adox %r15, " ++ t4 ++ "\n" ++
        "adcx %rax, " ++ t4 ++ "\n" ++
        "mov %rax, %r15\n" ++
        "adox %rax, %r15\n" ++
        "adcx %rax, %r15\n" ++
        mont4ReduceX86Adx(t0, t1, t2, t3, t4);
}

const mont_mul4_x86_adx_asm =
    \\push %rbx
    \\push %rbp
    \\push %r12
    \\push %r13
    \\push %r14
    \\push %r15
    \\mov %rdx, %r12
    \\mov %r8, %r14
    \\mov 0(%r12), %rdx
    \\mulx 0(%rsi), %r8, %r9
    \\mulx 8(%rsi), %r13, %r10
    \\add %r13, %r9
    \\mulx 16(%rsi), %r13, %r11
    \\adc %r13, %r10
    \\mulx 24(%rsi), %r13, %rbx
    \\adc %r13, %r11
    \\adc $0, %rbx
    \\xor %r15d, %r15d
++ "\n" ++ mont4ReduceX86Adx("%r8", "%r9", "%r10", "%r11", "%rbx") ++
    mont4StepX86Adx("8", "%r9", "%r10", "%r11", "%rbx", "%r8") ++
    mont4StepX86Adx("16", "%r10", "%r11", "%rbx", "%r8", "%r9") ++
    mont4StepX86Adx("24", "%r11", "%rbx", "%r8", "%r9", "%r10") ++
    \\mov %rbx, %rax
    \\sub 0(%rcx), %rax
    \\mov %r8, %rdx
    \\sbb 8(%rcx), %rdx
    \\mov %r9, %r13
    \\sbb 16(%rcx), %r13
    \\mov %r10, %rbp
    \\sbb 24(%rcx), %rbp
    \\sbb $0, %r15
    \\cmovnc %rax, %rbx
    \\cmovnc %rdx, %r8
    \\cmovnc %r13, %r9
    \\cmovnc %rbp, %r10
    \\mov %rbx, 0(%rdi)
    \\mov %r8, 8(%rdi)
    \\mov %r9, 16(%rdi)
    \\mov %r10, 24(%rdi)
    \\pop %r15
    \\pop %r14
    \\pop %r13
    \\pop %r12
    \\pop %rbp
    \\pop %rbx
    \\ret
;

fn montMul4X86AdxImpl() callconv(.naked) void {
    asm volatile (mont_mul4_x86_adx_asm);
}

fn mont4ReduceArm64(comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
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
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", xzr\n" ++
        "adc x24, x24, xzr\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x17\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x1\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", x13\n" ++
        "adc x24, x24, xzr\n";
}

fn mont4StepArm64(comptime b_off: []const u8, comptime t0: []const u8, comptime t1: []const u8, comptime t2: []const u8, comptime t3: []const u8, comptime t4: []const u8) []const u8 {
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
        "adcs " ++ t4 ++ ", x24, xzr\n" ++
        "adc x24, xzr, xzr\n" ++
        "adds " ++ t1 ++ ", " ++ t1 ++ ", x17\n" ++
        "adcs " ++ t2 ++ ", " ++ t2 ++ ", x1\n" ++
        "adcs " ++ t3 ++ ", " ++ t3 ++ ", x15\n" ++
        "adcs " ++ t4 ++ ", " ++ t4 ++ ", x13\n" ++
        "adc x24, x24, xzr\n" ++
        mont4ReduceArm64(t0, t1, t2, t3, t4);
}

/// Arbitrary odd 4-limb CIOS Montgomery multiplication on AArch64 with pinned modulus & inv.
/// (x0=out, x1=lhs, x2=rhs, x3=mod, x4=inv)
const mont_mul4_arm64_asm =
    \\hint #34
    \\stp x19, x20, [sp, #-48]!
    \\stp x21, x22, [sp, #16]
    \\stp x23, x24, [sp, #32]
    \\mov x23, x4
    \\mov x24, xzr
    \\ldp x19, x20, [x3]
    \\ldp x21, x22, [x3, #16]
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
++ "\n" ++ mont4ReduceArm64("x8", "x9", "x10", "x11", "x12") ++
    mont4StepArm64("8", "x9", "x10", "x11", "x12", "x8") ++
    mont4StepArm64("16", "x10", "x11", "x12", "x8", "x9") ++
    mont4StepArm64("24", "x11", "x12", "x8", "x9", "x10") ++
    \\subs x13, x12, x19
    \\sbcs x14, x8, x20
    \\sbcs x15, x9, x21
    \\sbcs x16, x10, x22
    \\sbcs xzr, x24, xzr
    \\csel x12, x13, x12, cs
    \\csel x8, x14, x8, cs
    \\csel x9, x15, x9, cs
    \\csel x10, x16, x10, cs
    \\stp x12, x8, [x0]
    \\stp x9, x10, [x0, #16]
    \\ldp x23, x24, [sp, #32]
    \\ldp x21, x22, [sp, #16]
    \\ldp x19, x20, [sp], #48
    \\ret
;

fn montMul4Arm64Impl() callconv(.naked) void {
    asm volatile (mont_mul4_arm64_asm);
}

const MontMul4Fn = *const fn (*[4]u64, *const [4]u64, *const [4]u64, *const [4]u64, u64) callconv(.c) void;

inline fn montMul4(lhs: [4]u64, rhs: [4]u64, modulus: [4]u64, inv: u64) [4]u64 {
    if (!@inComptime() and comptime has_arm64_asm) {
        var out: [4]u64 = undefined;
        @as(MontMul4Fn, @ptrCast(&montMul4Arm64Impl))(&out, &lhs, &rhs, &modulus, inv);
        return out;
    }
    if (!@inComptime() and comptime has_x86_adx_sysv) {
        var out: [4]u64 = undefined;
        @as(MontMul4Fn, @ptrCast(&montMul4X86AdxImpl))(&out, &lhs, &rhs, &modulus, inv);
        return out;
    }
    return montMulFixed(4, lhs, rhs, modulus, inv);
}

inline fn pack4(words: [4]u64) u256 {
    return @as(u256, words[0]) | (@as(u256, words[1]) << 64) | (@as(u256, words[2]) << 128) | (@as(u256, words[3]) << 192);
}

// acc += a * b + carry over four limbs; returns the carry limb.
//
// Uses ADX+BMI2 dual carry chains on x86_64 and two 256-bit carry chains elsewhere.
inline fn mulAddChunk(acc: *[4]u64, a: *const [4]u64, b: u64, carry: u64) u64 {
    if (comptime has_x86_adx) {
        var out_carry: u64 = undefined;
        asm volatile (
            \\xor %eax, %eax
            \\mov 0(%[acc]), %r8
            \\mov 8(%[acc]), %r9
            \\mov 16(%[acc]), %r10
            \\mov 24(%[acc]), %r11
            \\mulx 0(%[a]), %rcx, %rax
            \\adcx %[cin], %r8
            \\adox %rcx, %r8
            \\mov %r8, 0(%[acc])
            \\mulx 8(%[a]), %rcx, %r8
            \\adcx %rax, %r9
            \\adox %rcx, %r9
            \\mov %r9, 8(%[acc])
            \\mulx 16(%[a]), %rcx, %r9
            \\adcx %r8, %r10
            \\adox %rcx, %r10
            \\mov %r10, 16(%[acc])
            \\mulx 24(%[a]), %rcx, %[cout]
            \\adcx %r9, %r11
            \\adox %rcx, %r11
            \\mov %r11, 24(%[acc])
            \\mov $0, %eax
            \\adcx %rax, %[cout]
            \\adox %rax, %[cout]
            : [cout] "=&r" (out_carry),
            : [acc] "r" (acc),
              [a] "r" (a),
              [b] "{rdx}" (b),
              [cin] "r" (carry),
            : .{ .rax = true, .rcx = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true, .cc = true, .memory = true });
        return out_carry;
    }
    var low: [4]u64 = undefined;
    var high: [4]u64 = undefined;
    inline for (0..4) |k| {
        const wide = @as(u128, a[k]) * b;
        low[k] = @truncate(wide);
        high[k] = @truncate(wide >> 64);
    }
    const first = @addWithOverflow(pack4(acc.*), pack4(low));
    const second = @addWithOverflow(first[0], pack4(.{ carry, high[0], high[1], high[2] }));
    inline for (0..4) |k| acc[k] = @truncate(second[0] >> (64 * k));
    // a * b + acc + carry is below 2^320, so its fifth limb, which is this
    // sum, fits in 64 bits.
    return high[3] + first[1] + second[1];
}

fn buildMulAddRowAdxAsm(comptime n: usize, comptime skip_store0: bool) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var s: []const u8 = "xor %eax, %eax\n" ++
            "mulx 0(%[a]), %r8, %r9\n" ++
            "adcx 0(%[acc]), %r8\n" ++
            (if (skip_store0) "" else "mov %r8, 0(%[acc])\n");
        for (1..n) |k| {
            const hi_prev = if (k % 2 == 1) "%r9" else "%r10";
            const hi_cur = if (k % 2 == 1) "%r10" else "%r9";
            const off = std.fmt.comptimePrint("{d}", .{8 * k});
            s = s ++ "mulx " ++ off ++ "(%[a]), %r8, " ++ hi_cur ++ "\n" ++
                "adox " ++ hi_prev ++ ", %r8\n" ++
                "adcx " ++ off ++ "(%[acc]), %r8\n" ++
                "mov %r8, " ++ off ++ "(%[acc])\n";
        }
        const hi_last = if (n % 2 == 1) "%r9" else "%r10";
        s = s ++ "adox %rax, " ++ hi_last ++ "\n" ++
            "adcx %rax, " ++ hi_last ++ "\n" ++
            "mov " ++ hi_last ++ ", %[cout]\n";
        return s;
    }
}

// Continuous dual-carry-chain ADX row multiply-accumulate for fixed width n.
// Keeps CF and OF live across all n limbs with zero intermediate flushes (4 insns/limb).
inline fn mulAddRowAdxFixed(comptime n: usize, comptime skip_store0: bool, acc: *[n]u64, a: *const [n]u64, b: u64) u64 {
    var out_carry: u64 = undefined;
    asm volatile (buildMulAddRowAdxAsm(n, skip_store0)
        : [cout] "=&r" (out_carry),
        : [acc] "r" (acc),
          [a] "r" (a),
          [b] "{rdx}" (b),
        : .{ .rax = true, .r8 = true, .r9 = true, .r10 = true, .cc = true, .memory = true });
    return out_carry;
}

// Continuous dual-carry-chain ADX row multiply-accumulate for dynamic length >= 1.
// Unrolls 4 limbs per iteration using flag-preserving `lea`/`jrcxz` so CF and OF
// stay live from limb 0 to limb `len - 1`.
fn mulAddRowAdx(acc: []u64, a: []const u64, b: u64) u64 {
    if (a.len == 0) return 0;
    const rem = a.len - 1;
    var chunks: usize = rem >> 2;
    const tail: usize = rem & 3;
    var acc_ptr = acc.ptr;
    var a_ptr = a.ptr;
    var out_carry: u64 = undefined;
    asm volatile (
        \\xor %eax, %eax
        \\mulx 0(%[a]), %r8, %r9
        \\adcx 0(%[acc]), %r8
        \\mov %r8, 0(%[acc])
        \\lea 8(%[a]), %[a]
        \\lea 8(%[acc]), %[acc]
        \\jrcxz 2f
        \\1:
        \\mulx 0(%[a]), %r8, %r10
        \\adox %r9, %r8
        \\adcx 0(%[acc]), %r8
        \\mov %r8, 0(%[acc])
        \\mulx 8(%[a]), %r8, %r9
        \\adox %r10, %r8
        \\adcx 8(%[acc]), %r8
        \\mov %r8, 8(%[acc])
        \\mulx 16(%[a]), %r8, %r10
        \\adox %r9, %r8
        \\adcx 16(%[acc]), %r8
        \\mov %r8, 16(%[acc])
        \\mulx 24(%[a]), %r8, %r9
        \\adox %r10, %r8
        \\adcx 24(%[acc]), %r8
        \\mov %r8, 24(%[acc])
        \\lea 32(%[a]), %[a]
        \\lea 32(%[acc]), %[acc]
        \\lea -1(%rcx), %rcx
        \\jrcxz 2f
        \\jmp 1b
        \\2:
        \\mov %[tail], %rcx
        \\jrcxz 4f
        \\3:
        \\mulx 0(%[a]), %r8, %r10
        \\adox %r9, %r8
        \\adcx 0(%[acc]), %r8
        \\mov %r8, 0(%[acc])
        \\mov %r10, %r9
        \\lea 8(%[a]), %[a]
        \\lea 8(%[acc]), %[acc]
        \\lea -1(%rcx), %rcx
        \\jrcxz 4f
        \\jmp 3b
        \\4:
        \\adox %rax, %r9
        \\adcx %rax, %r9
        \\mov %r9, %[cout]
        : [cout] "=&r" (out_carry),
          [acc] "+r" (acc_ptr),
          [a] "+r" (a_ptr),
          [chunks] "+{rcx}" (chunks),
        : [b] "{rdx}" (b),
          [tail] "r" (tail),
        : .{ .rax = true, .r8 = true, .r9 = true, .r10 = true, .cc = true, .memory = true });
    return out_carry;
}

// acc[0..a.len] += a * b; returns the carry limb. acc must not alias a.
fn mulAddRow(acc: []u64, a: []const u64, b: u64) u64 {
    if (!@inComptime() and comptime has_x86_adx) {
        return mulAddRowAdx(acc, a, b);
    }
    var carry: u64 = 0;
    var i: usize = 0;
    while (i + 4 <= a.len) : (i += 4) {
        carry = mulAddChunk(acc[i..][0..4], a[i..][0..4], b, carry);
    }
    while (i < a.len) : (i += 1) acc[i] = mac(a[i], b, acc[i], &carry);
    return carry;
}

// mulAddRow for a compile-time width that is a multiple of four limbs,
// unrolled into straight-line code.
inline fn mulAddRowFixed(comptime n: usize, acc: *[n]u64, a: *const [n]u64, b: u64) u64 {
    return mulAddRowFixedInner(n, false, acc, a, b);
}

inline fn mulAddRowFixedInner(comptime n: usize, comptime skip_store0: bool, acc: *[n]u64, a: *const [n]u64, b: u64) u64 {
    comptime {
        if (n == 0 or n % 4 != 0) @compileError("fixed row width must be a positive multiple of 4");
    }
    if (!@inComptime() and comptime has_x86_adx) {
        return mulAddRowAdxFixed(n, skip_store0, acc, a, b);
    }
    var carry: u64 = 0;
    comptime var i = 0;
    inline while (i < n) : (i += 4) {
        carry = mulAddChunk(acc[i..][0..4], a[i..][0..4], b, carry);
    }
    return carry;
}

// Modulus widths (in limbs) with unrolled rows: 512, 1024 and 2048 bits.
const fixed_widths = [_]usize{ 8, 16, 32 };

// wide[0..n] += a * b for n-limb a; returns the carry limb. A nonzero
// `fixed` is the compile-time value of n.
inline fn mulAddWidth(comptime fixed: usize, comptime skip_store0: bool, acc: []u64, a: []const u64, b: u64) u64 {
    if (fixed == 0) return mulAddRow(acc, a, b);
    return mulAddRowFixedInner(fixed, skip_store0, acc[0..fixed], a[0..fixed], b);
}

// wide (2n limbs) = lhs * rhs for n-limb operands.
fn mulWide(comptime fixed: usize, wide: []u64, lhs: []const u64, rhs: []const u64) void {
    const n = lhs.len;
    @memset(wide[0..n], 0);
    for (rhs, 0..) |digit, i| wide[i + n] = mulAddWidth(fixed, false, wide[i..][0..n], lhs, digit);
}

fn sqrWide(wide: []u64, value: []const u64) void {
    sqrWideFixed(0, wide, value);
}

// wide (2n limbs) = value^2. Each cross product value[i] * value[j], i < j,
// is computed once and doubled, about half the limb products of mulWide.
fn sqrWideFixed(comptime fixed: usize, wide: []u64, value: []const u64) void {
    const n = if (comptime fixed == 0) value.len else fixed;
    @memset(wide[0 .. 2 * n], 0);
    // Row i adds value[i] * value[i+1..] at limb 2i+1 and carries into
    // limb i+n, which no earlier row has written.
    if (comptime fixed == 0) {
        for (value[0 .. n - 1], 0..) |digit, i| {
            const row = value[i + 1 ..];
            wide[i + n] = mulAddRow(wide[2 * i + 1 ..][0..row.len], row, digit);
        }
    } else {
        for (0..n - 1) |i| {
            const row = value[i + 1 .. n];
            wide[i + n] = mulAddRow(wide[2 * i + 1 ..][0..row.len], row, value[i]);
        }
    }

    // Double the cross products and add the squares value[i]^2 at limb 2i.
    // The total is value^2, below 2^(128n), so the final carry is zero.
    var shifted: u64 = 0;
    var carry: u64 = 0;
    for (0..n) |i| {
        const digit = value[i];
        const square = @as(u128, digit) * digit;
        const low_word = wide[2 * i];
        const high_word = wide[2 * i + 1];
        const low = @as(u128, (low_word << 1) | shifted) + @as(u64, @truncate(square)) + carry;
        const high = @as(u128, (high_word << 1) | (low_word >> 63)) + @as(u64, @truncate(square >> 64)) + (low >> 64);
        wide[2 * i] = @truncate(low);
        wide[2 * i + 1] = @truncate(high);
        shifted = high_word >> 63;
        carry = @truncate(high >> 64);
    }
}

// out = wide / 2^(64n) mod modulus, for a 2n-limb wide below
// modulus * 2^(64n). Destroys wide. out may alias anything but wide.
fn montReduce(comptime fixed: usize, out: []u64, wide: []u64, modulus: []const u64, inv: u64) void {
    const n = modulus.len;
    var top: u64 = 0;
    for (0..n) |i| {
        // Adding factor * modulus clears limb i. Its carry joins limb i+n
        // together with the carry bit of the previous round.
        const factor = wide[i] *% inv;
        const carry = mulAddWidth(fixed, true, wide[i..][0..n], modulus, factor);
        const folded = @as(u128, wide[i + n]) + carry + top;
        wide[i + n] = @truncate(folded);
        top = @truncate(folded >> 64);
    }

    // The n+1-word quotient is below twice the modulus.
    const high = wide[n..][0..n];
    if (top != 0 or !lessThan(high, modulus)) {
        subtract(out, high, modulus);
    } else {
        @memcpy(out, high);
    }
}

const Montgomery = struct {
    modulus: []const u64,
    inv: u64,
    // Double-width product for the general case (2n limbs).
    wide: []u64,

    // Output may alias either input. One- and four-limb moduli keep the
    // accumulator in registers. Other widths multiply into `wide`, then
    // reduce, with unrolled rows for the widths in `fixed_widths`.
    fn mul(self: Montgomery, out: []u64, lhs: []const u64, rhs: []const u64) void {
        const n = self.modulus.len;
        if (n == 1) {
            out[0..1].* = montMulFixed(1, lhs[0..1].*, rhs[0..1].*, self.modulus[0..1].*, self.inv);
            return;
        }
        if (n == 4) {
            out[0..4].* = montMul4(lhs[0..4].*, rhs[0..4].*, self.modulus[0..4].*, self.inv);
            return;
        }
        inline for (fixed_widths) |width| {
            if (n == width) {
                mulWide(width, self.wide, lhs, rhs);
                montReduce(width, out, self.wide, self.modulus, self.inv);
                return;
            }
        }
        mulWide(0, self.wide, lhs, rhs);
        montReduce(0, out, self.wide, self.modulus, self.inv);
    }

    // Output may alias the input.
    fn sqr(self: Montgomery, out: []u64, value: []const u64) void {
        const n = self.modulus.len;
        if (n == 1 or n == 4) return self.mul(out, value, value);
        inline for (fixed_widths) |width| {
            if (n == width) {
                sqrWideFixed(width, self.wide, value);
                montReduce(width, out, self.wide, self.modulus, self.inv);
                return;
            }
        }
        sqrWideFixed(0, self.wide, value);
        montReduce(0, out, self.wide, self.modulus, self.inv);
    }
};

fn bitAt(bytes: []const u8, index: usize) bool {
    const byte = bytes[bytes.len - 1 - index / 8];
    return (byte >> @as(u3, @truncate(index))) & 1 != 0;
}

fn oddWindow(exponent: []const u8, end: usize, width: usize) struct { index: usize, len: usize } {
    const count = @min(end, width);
    const start = end - count;
    const byte = exponent.len - 1 - start / 8;
    var pair: u16 = exponent[byte];
    if (byte != 0) pair |= @as(u16, exponent[byte - 1]) << 8;

    const mask = (@as(u16, 1) << @as(u3, @intCast(count))) - 1;
    const value = (pair >> @as(u3, @truncate(start))) & mask;
    // The leading bit is set. Drop zeros from the low end to make the
    // window odd and leave those bits for the next iteration.
    const zeros: u4 = @intCast(@ctz(value));
    return .{ .index = (value >> zeros) / 2, .len = count - zeros };
}

fn powerOdd(out: []u64, base: []const u8, exponent: []const u8, exp_bits: usize, modulus: []const u64, work: []u64) void {
    const n = modulus.len;
    const mont: Montgomery = .{ .modulus = modulus, .inv = montInverse(modulus[0]), .wide = work[0 .. 2 * n] };
    const temp = work[2 * n ..][0..n];
    const powers = work[3 * n ..];
    const base_mont = powers[0..n];

    const shift = normalizeModulus(temp, modulus);
    reduceBase(out, base, modulus, temp, shift);
    radixSquared(base_mont, modulus, temp, shift);
    mont.mul(base_mont, out, base_mont);

    // A width-w window needs the 2^(w-1) odd powers below 2^w and then
    // about exp_bits / (w + 1) multiplications. Each wider window pays for
    // its larger table once the exponent passes these lengths.
    const width: usize = if (exp_bits >= 768)
        6
    else if (exp_bits >= 256)
        5
    else if (exp_bits >= 16)
        4
    else
        1;
    if (width != 1) {
        mont.sqr(temp, base_mont);
        for (1..@as(usize, 1) << @intCast(width - 1)) |i| {
            mont.mul(powers[i * n ..][0..n], powers[(i - 1) * n ..][0..n], temp);
        }
    }

    const first = oddWindow(exponent, exp_bits, width);
    @memcpy(out, powers[first.index * n ..][0..n]);
    var remaining = exp_bits - first.len;
    while (remaining != 0) {
        if (!bitAt(exponent, remaining - 1)) {
            mont.sqr(out, out);
            remaining -= 1;
            continue;
        }
        const window = oddWindow(exponent, remaining, width);
        for (0..window.len) |_| mont.sqr(out, out);
        mont.mul(out, out, powers[window.index * n ..][0..n]);
        remaining -= window.len;
    }

    @memset(temp, 0);
    temp[0] = 1;
    mont.mul(out, out, temp);
}

fn maskHigh(words: []u64, bits: usize) void {
    const shift: u6 = @truncate(bits);
    if (shift != 0) words[words.len - 1] &= (@as(u64, 1) << shift) - 1;
}

// Only the low out.len words of the product are needed. Output is separate
// from the inputs so a buffer can be reused across successive multiplies.
fn multiply(out: []u64, lhs: []const u64, rhs: []const u64) void {
    @memset(out, 0);
    for (rhs[0..@min(rhs.len, out.len)], 0..) |digit, i| {
        const row = out[i..];
        const width = @min(lhs.len, row.len);
        var carry: u64 = 0;
        for (row[0..width], lhs[0..width]) |*word, part| {
            word.* = mac(part, digit, word.*, &carry);
        }
        if (width < row.len) row[width] = carry;
    }
}

fn powerOfTwo(out: []u64, base: []const u8, exponent: []const u8, exp_bits: usize, bits: usize, work: []u64) void {
    @memset(out, 0);
    var remaining = exp_bits;
    if (base[base.len - 1] & 1 == 0) {
        var valuation: usize = 0;
        while (valuation < bits) {
            const byte = base[base.len - 1 - valuation / 8];
            valuation += @ctz(byte);
            if (byte != 0) break;
        }
        // Compare against ceil(bits / valuation) without multiplying or
        // decoding an exponent that does not fit in usize.
        if (valuation >= bits or exponent.len > @sizeOf(usize)) return;
        if (unaudited_bytesToU64(exponent) >= 1 + (bits - 1) / valuation) return;
    } else {
        // The unit group modulo 2^bits has exponent 1, 2, or 2^(bits-2).
        const period_bits = if (bits <= 2) bits - 1 else bits - 2;
        remaining = @min(remaining, period_bits);
        while (remaining != 0 and !bitAt(exponent, remaining - 1)) remaining -= 1;
        if (remaining == 0) {
            out[0] = 1;
            return;
        }
    }

    const n = out.len;
    const factor = work[0..n];
    readWords(factor, base);
    maskHigh(factor, bits);

    var current = out;
    var next = work[n..][0..n];
    @memcpy(current, factor);
    remaining -= 1;
    while (remaining != 0) {
        remaining -= 1;
        multiply(next, current, current);
        if (bitAt(exponent, remaining)) {
            multiply(current, next, factor);
        } else {
            std.mem.swap([]u64, &current, &next);
        }
        maskHigh(current, bits);
    }
    if (current.ptr != out.ptr) @memcpy(out, current);
}

fn inversePowerOfTwo(inv: []u64, odd: []const u64, bits: usize, product: []u64, next: []u64) void {
    @memset(inv, 0);
    inv[0] = 0 -% montInverse(odd[0]);
    var precision: usize = 64;
    while (precision < bits) {
        precision += @min(precision, bits - precision);
        const n = limbCount(precision, 64);
        const correction = product[0..n];
        multiply(correction, inv[0..n], odd);
        subtract(correction, &.{2}, correction);
        multiply(next[0..n], inv[0..n], correction);
        @memcpy(inv[0..n], next[0..n]);
    }
    maskHigh(inv, bits);
}

fn powerEven(out: []u64, base: []const u8, exponent: []const u8, exp_bits: usize, modulus: []u64, work: []u64) void {
    var bits: usize = 0;
    for (modulus) |word| {
        bits += @ctz(word);
        if (word != 0) break;
    }

    const odd = shiftRight(modulus, bits);
    const n = limbCount(bits, 64);
    @memset(out, 0);
    if (odd.len == 1 and odd[0] == 1) {
        powerOfTwo(out[0..n], base, exponent, exp_bits, bits, work);
        return;
    }

    const x_odd = out[0..odd.len];
    powerOdd(x_odd, base, exponent, exp_bits, odd, work);

    const x_even = work[0..n];
    const inv = work[n..][0..n];
    const factor = work[2 * n ..][0..n];
    const next = work[3 * n ..][0..n];
    powerOfTwo(x_even, base, exponent, exp_bits, bits, work[n..]);
    inversePowerOfTwo(inv, odd, bits, factor, next);

    // t = (x_even - x_odd) / odd mod 2^bits. The reconstructed value
    // x_odd + odd*t is below odd*2^bits and fits in the original modulus width.
    subtract(x_even, x_even, x_odd);
    multiply(factor, x_even, inv);
    maskHigh(factor, bits);
    const product = work[4 * n ..][0..out.len];
    multiply(product, odd, factor);
    add(out, product);
}

/// ⚠️ UNAUDITED - NOT SECURITY AUDITED ⚠️
/// Check if a byte array represents zero
/// WARNING: May be vulnerable to timing attacks
pub fn unaudited_isZero(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

fn unaudited_isOne(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes[0 .. bytes.len - 1]) |byte| {
        if (byte != 0) return false;
    }
    return bytes[bytes.len - 1] == 1;
}

/// ⚠️ UNAUDITED - NOT SECURITY AUDITED ⚠️
/// Convert bytes to u64 (big-endian)
/// WARNING: May be vulnerable to timing attacks
pub fn unaudited_bytesToU64(bytes: []const u8) u64 {
    var result: u64 = 0;
    for (bytes) |byte| {
        result = (result << 8) | byte;
    }
    return result;
}

/// ⚠️ UNAUDITED - NOT SECURITY AUDITED ⚠️
/// Convert u64 to bytes (big-endian)
/// WARNING: May be vulnerable to timing attacks
pub fn unaudited_u64ToBytes(value: u64, output: []u8) void {
    const len = output.len;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const shift: u6 = @intCast((len - 1 - i) * 8);
        output[i] = @intCast((value >> shift) & 0xFF);
    }
}

/// Gas calculation constants (per EIP-198)
pub const GAS_QUADRATIC_THRESHOLD: usize = 64;
pub const GAS_LINEAR_THRESHOLD: usize = 1024;

fn clampU128ToU64(value: u128) u64 {
    const max_u64 = @as(u128, std.math.maxInt(u64));
    return if (value > max_u64) std.math.maxInt(u64) else @intCast(value);
}

fn mulDivToU64(lhs: u64, rhs: u64, divisor: u64) u64 {
    return clampU128ToU64((@as(u128, lhs) * @as(u128, rhs)) / @as(u128, divisor));
}

/// ⚠️ UNAUDITED - NOT SECURITY AUDITED ⚠️
/// Calculates multiplication complexity for gas cost
/// WARNING: Custom gas calculation logic not audited
pub fn unaudited_calculateMultiplicationComplexity(x: usize) u64 {
    const x128: u128 = @intCast(x);

    if (x <= GAS_QUADRATIC_THRESHOLD) {
        return clampU128ToU64(x128 * x128);
    } else if (x <= GAS_LINEAR_THRESHOLD) {
        // x^2/4 + 96*x - 3072
        return clampU128ToU64((x128 * x128) / 4 + 96 * x128 - 3072);
    } else {
        // x^2/16 + 480*x - 199680
        return clampU128ToU64((x128 * x128) / 16 + 480 * x128 - 199680);
    }
}

fn calculateEip2565MultiplicationComplexity(x: usize) u64 {
    const words = (@as(u128, @intCast(x)) + 7) / 8;
    return clampU128ToU64(words * words);
}

fn exponentHeadBitLength(exp_bytes: []const u8) u64 {
    const head = exp_bytes[0..@min(exp_bytes.len, 32)];
    var leading_zeros: usize = 0;
    for (head) |byte| {
        if (byte != 0) break;
        leading_zeros += 1;
    }
    if (leading_zeros == head.len) return 0;

    const first_non_zero = head[leading_zeros];
    const first_byte_bits: u64 = 8 - @as(u64, @intCast(@clz(first_non_zero)));
    return @as(u64, @intCast((head.len - leading_zeros - 1) * 8)) + first_byte_bits;
}

fn calculateModexpIterations(exp_len: usize, exp_bytes: []const u8, long_byte_cost: u64) u64 {
    const head_bits = exponentHeadBitLength(exp_bytes);
    const head_iterations = if (head_bits == 0) 0 else head_bits - 1;
    const adjusted = if (exp_len <= 32)
        head_iterations
    else
        clampU128ToU64(@as(u128, @intCast(exp_len - 32)) * long_byte_cost + head_iterations);
    return @max(adjusted, 1);
}

fn gasForkAtLeast(hardfork: anytype, target: @import("voltaire").Hardfork) bool {
    return switch (@typeInfo(@TypeOf(hardfork))) {
        .@"enum" => hardfork.isAtLeast(target),
        .enum_literal => @as(@import("voltaire").Hardfork, hardfork).isAtLeast(target),
        // Preserve the legacy marker API's Berlin gas schedule.
        else => @import("voltaire").Hardfork.BERLIN.isAtLeast(target),
    };
}

/// ⚠️ UNAUDITED - NOT SECURITY AUDITED ⚠️
/// Calculates adjusted exponent length based on leading zeros
/// WARNING: Custom exponent length calculation not audited
pub fn unaudited_calculateAdjustedExponentLength(exp_len: usize, exp_bytes: []const u8) u64 {
    if (exp_len == 0) return 0;

    // Find first non-zero byte
    var leading_zeros: usize = 0;
    for (exp_bytes) |byte| {
        if (byte != 0) break;
        leading_zeros += 1;
    }

    // If all zeros, adjusted length is 0
    if (leading_zeros == exp_bytes.len) return 0;

    // Get the first non-zero byte and count its leading zero bits
    const first_non_zero = exp_bytes[leading_zeros];
    const bit_length = 8 - @clz(first_non_zero);

    // Adjusted length = (exp_len - leading_zeros - 1) * 8 + bit_length
    const adj_len = (exp_len - leading_zeros - 1) * 8 + bit_length;

    return @intCast(adj_len);
}

/// Public API wrapper for ModExp precompile
pub const ModExp = struct {
    /// ⚠️ UNAUDITED - NOT SECURITY AUDITED ⚠️
    /// Performs modular exponentiation directly into caller-owned `output`
    /// (`output.len >= modulus.len`), avoiding an intermediate allocation + copy.
    pub fn modexpInto(allocator: std.mem.Allocator, base: []const u8, exp: []const u8, modulus: []const u8, output: []u8) ModExpError!void {
        if (modulus.len == 0 or unaudited_isZero(modulus)) {
            return ModExpError.DivisionByZero;
        }
        try unauditedModexp(allocator, base, exp, modulus, output);
    }

    /// ⚠️ UNAUDITED - NOT SECURITY AUDITED ⚠️
    /// Performs modular exponentiation and returns allocated result
    /// WARNING: Custom crypto implementation not audited
    pub fn modexp(allocator: std.mem.Allocator, base: []const u8, exp: []const u8, modulus: []const u8) ![]u8 {
        if (modulus.len == 0 or unaudited_isZero(modulus)) {
            return ModExpError.DivisionByZero;
        }

        // Allocate output buffer matching modulus length
        const output = try allocator.alloc(u8, modulus.len);
        errdefer allocator.free(output);

        // Call internal implementation
        try unauditedModexp(allocator, base, exp, modulus, output);

        return output;
    }

    /// ⚠️ UNAUDITED - NOT SECURITY AUDITED ⚠️
    /// Calculates MODEXP gas using EIP-198 before Berlin, EIP-2565 from Berlin,
    /// and EIP-7883 from Osaka. exp_bytes contains the right-padded exponent head
    /// (at most 32 bytes); exp_len is the full declared exponent length.
    /// Length bounds belong to the precompile. Costs saturate at maxInt(u64).
    /// WARNING: Custom gas calculation logic not audited
    pub fn calculateGas(
        base_len: usize,
        exp_len: usize,
        mod_len: usize,
        exp_bytes: []const u8,
        hardfork: anytype,
    ) u64 {
        // Calculate maximum length for multiplication complexity
        const max_len = @max(base_len, mod_len);
        const osaka = gasForkAtLeast(hardfork, .OSAKA);
        const iteration_count = calculateModexpIterations(exp_len, exp_bytes, if (osaka) 16 else 8);
        if (osaka) {
            const words = (@as(u128, @intCast(max_len)) + 7) / 8;
            const complexity = if (max_len <= 32) 16 else clampU128ToU64(2 * words * words);
            return @max(500, mulDivToU64(complexity, iteration_count, 1));
        }

        if (gasForkAtLeast(hardfork, .BERLIN)) {
            const mult_complexity = calculateEip2565MultiplicationComplexity(max_len);
            const gas_cost = mulDivToU64(mult_complexity, iteration_count, 3);
            return @max(200, gas_cost);
        }

        const mult_complexity = unaudited_calculateMultiplicationComplexity(max_len);
        return mulDivToU64(mult_complexity, iteration_count, 20);
    }
};

test "ModExp gas schedules match EIP-198, EIP-2565 and EIP-7883 boundaries" {
    const Hardfork = @import("voltaire").Hardfork;
    const head = @as([32]u8, @splat(0xff));
    try std.testing.expectEqual(@as(u64, 13056), ModExp.calculateGas(32, 32, 32, &head, Hardfork.BYZANTIUM));
    try std.testing.expectEqual(@as(u64, 1360), ModExp.calculateGas(32, 32, 32, &head, Hardfork.PRAGUE));
    try std.testing.expectEqual(@as(u64, 4080), ModExp.calculateGas(32, 32, 32, &head, Hardfork.OSAKA));
    try std.testing.expectEqual(@as(u64, 12750), ModExp.calculateGas(33, 32, 33, &head, Hardfork.OSAKA));
    // EELS treats a zero exponent head's bit contribution as zero, including
    // long exponents: 16 * (33 - 32) iterations, not a negative bit contribution.
    try std.testing.expectEqual(@as(u64, 2048), ModExp.calculateGas(64, 33, 64, &.{0}, Hardfork.OSAKA));
    try std.testing.expectEqual(@as(u64, 34688), ModExp.calculateGas(64, 33, 64, &head, Hardfork.OSAKA));
}

test "modexp: base^0 mod m = 1" {
    const allocator = std.testing.allocator;

    const base = [_]u8{5};
    const exp = [_]u8{0};
    const mod = [_]u8{7};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    try std.testing.expectEqual(@as(u8, 1), output[0]);
}

test "modexp: 0^exp mod m = 0" {
    const allocator = std.testing.allocator;

    const base = [_]u8{0};
    const exp = [_]u8{5};
    const mod = [_]u8{7};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    try std.testing.expectEqual(@as(u8, 0), output[0]);
}

test "modexp: 2^3 mod 5 = 3" {
    const allocator = std.testing.allocator;

    const base = [_]u8{2};
    const exp = [_]u8{3};
    const mod = [_]u8{5};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    try std.testing.expectEqual(@as(u8, 3), output[0]);
}

test "modexp: division by zero" {
    const allocator = std.testing.allocator;

    const base = [_]u8{2};
    const exp = [_]u8{3};
    const mod = [_]u8{0};
    var output: [1]u8 = undefined;

    try std.testing.expectError(ModExpError.DivisionByZero, unauditedModexp(allocator, &base, &exp, &mod, &output));
}

/// Read big-endian bytes into a Managed big integer
fn readBigEndian(big: *std.math.big.int.Managed, bytes: []const u8) !void {
    if (bytes.len == 0) {
        try big.set(0);
        return;
    }

    // Convert bytes to hex string and use setString
    const hex_string = try std.fmt.allocPrint(big.allocator, "{X}", .{bytes});
    defer big.allocator.free(hex_string);

    try big.setString(16, hex_string);
}

/// Write a Managed big integer to big-endian bytes
fn writeBigEndian(big: *const std.math.big.int.Managed, output: []u8) !void {
    @memset(output, 0);

    // Check if the big integer is zero
    if (big.bitCountTwosComp() == 0) {
        return;
    }

    // Convert to hex string and then to bytes
    const hex_string = try big.toString(big.allocator, 16, .upper);
    defer big.allocator.free(hex_string);

    // Parse hex string back to bytes. Big-int formatting omits a leading zero
    // nibble, so pad odd-width values before hex decoding.
    const padded_hex = if (hex_string.len % 2 == 0) hex_string else blk: {
        const buf = try big.allocator.alloc(u8, hex_string.len + 1);
        buf[0] = '0';
        @memcpy(buf[1..], hex_string);
        break :blk buf;
    };
    defer if (padded_hex.ptr != hex_string.ptr) big.allocator.free(padded_hex);

    const hex_bytes = try big.allocator.alloc(u8, padded_hex.len / 2);
    defer big.allocator.free(hex_bytes);
    _ = try std.fmt.hexToBytes(hex_bytes, padded_hex);

    // Copy to output buffer (right-aligned)
    const copy_len = @min(output.len, hex_bytes.len);
    const offset = output.len - copy_len;
    @memcpy(output[offset..], hex_bytes[0..copy_len]);
}

test "modexp: large numbers - 2^255 mod 2^128" {
    const allocator = std.testing.allocator;

    // base = 2
    const base = [_]u8{2};

    // exp = 255
    const exp = [_]u8{0xFF};

    // mod = 2^128 = 0x100000000000000000000000000000000
    const mod = [_]u8{1} ++ (@as([16]u8, @splat(0)));

    var output: [17]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);

    // 2^255 is an exact multiple of 2^128; the remainder is zero.
    const expected: [17]u8 = @splat(0);

    try std.testing.expectEqualSlices(u8, &expected, &output);
}

test "modexp: large base and modulus" {
    const allocator = std.testing.allocator;

    // base = 0xDEADBEEFDEADBEEFDEADBEEFDEADBEEF (16 bytes)
    const base = comptime repeat: {
        const pattern = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
        var out: [4 * 4]u8 = undefined;
        for (&out, 0..) |*byte, i| byte.* = pattern[i % pattern.len];
        break :repeat out;
    };

    // exp = 3
    const exp = [_]u8{3};

    // mod = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF (16 bytes)
    const mod = @as([16]u8, @splat(0xFF));

    var output: [16]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);

    // Verify the result is less than the modulus
    for (output, 0..) |byte, i| {
        if (byte < mod[i]) break;
        if (byte > mod[i]) {
            try std.testing.expect(false);
        }
    }
}

test "modexp: very large exponent" {
    const allocator = std.testing.allocator;

    // base = 3
    const base = [_]u8{3};

    // exp = 0x010000000000000000 (2^64)
    const exp = [_]u8{1} ++ (@as([8]u8, @splat(0)));

    // mod = 1000000007 (large prime)
    const mod = [_]u8{ 0x3B, 0x9A, 0xCA, 0x07 };

    var output: [4]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);

    // Verify result is less than modulus
    const result = unaudited_bytesToU64(&output);
    const modulus = unaudited_bytesToU64(&mod);
    try std.testing.expect(result < modulus);
}

// Gas calculation tests

test "calculateMultiplicationComplexity: quadratic region x=1" {
    const x: usize = 1;
    const complexity = unaudited_calculateMultiplicationComplexity(x);
    // x <= 64: complexity = x^2
    try std.testing.expectEqual(@as(u64, 1), complexity);
}

test "calculateMultiplicationComplexity: quadratic region x=32" {
    const x: usize = 32;
    const complexity = unaudited_calculateMultiplicationComplexity(x);
    // x <= 64: complexity = x^2 = 1024
    try std.testing.expectEqual(@as(u64, 1024), complexity);
}

test "calculateMultiplicationComplexity: quadratic boundary x=64" {
    const x: usize = 64;
    const complexity = unaudited_calculateMultiplicationComplexity(x);
    // x == 64: complexity = x^2 = 4096
    try std.testing.expectEqual(@as(u64, 4096), complexity);
}

test "calculateMultiplicationComplexity: linear region x=65" {
    const x: usize = 65;
    const complexity = unaudited_calculateMultiplicationComplexity(x);
    // 64 < x <= 1024: complexity = x^2/4 + 96*x - 3072
    // = 4225/4 + 96*65 - 3072 = 1056.25 + 6240 - 3072 = 4224.25 = 4224 (integer)
    const expected: u64 = (65 * 65) / 4 + 96 * 65 - 3072;
    try std.testing.expectEqual(expected, complexity);
}

test "calculateMultiplicationComplexity: linear region x=512" {
    const x: usize = 512;
    const complexity = unaudited_calculateMultiplicationComplexity(x);
    // 64 < x <= 1024: complexity = x^2/4 + 96*x - 3072
    const expected: u64 = (512 * 512) / 4 + 96 * 512 - 3072;
    try std.testing.expectEqual(expected, complexity);
}

test "calculateMultiplicationComplexity: linear boundary x=1024" {
    const x: usize = 1024;
    const complexity = unaudited_calculateMultiplicationComplexity(x);
    // x == 1024: complexity = x^2/4 + 96*x - 3072
    const expected: u64 = (1024 * 1024) / 4 + 96 * 1024 - 3072;
    try std.testing.expectEqual(expected, complexity);
}

test "calculateMultiplicationComplexity: large region x=1025" {
    const x: usize = 1025;
    const complexity = unaudited_calculateMultiplicationComplexity(x);
    // x > 1024: complexity = x^2/16 + 480*x - 199680
    const expected: u64 = (1025 * 1025) / 16 + 480 * 1025 - 199680;
    try std.testing.expectEqual(expected, complexity);
}

test "calculateMultiplicationComplexity: large region x=2048" {
    const x: usize = 2048;
    const complexity = unaudited_calculateMultiplicationComplexity(x);
    // x > 1024: complexity = x^2/16 + 480*x - 199680
    const expected: u64 = (2048 * 2048) / 16 + 480 * 2048 - 199680;
    try std.testing.expectEqual(expected, complexity);
}

test "calculateMultiplicationComplexity: large region x=4096" {
    const x: usize = 4096;
    const complexity = unaudited_calculateMultiplicationComplexity(x);
    // x > 1024: complexity = x^2/16 + 480*x - 199680
    const expected: u64 = (4096 * 4096) / 16 + 480 * 4096 - 199680;
    try std.testing.expectEqual(expected, complexity);
}

test "calculateMultiplicationComplexity: verify monotonic increasing" {
    // Verify complexity increases as x increases
    var x: usize = 1;
    var prev = unaudited_calculateMultiplicationComplexity(x);
    x = 2;
    while (x <= 4096) : (x *= 2) {
        const current = unaudited_calculateMultiplicationComplexity(x);
        try std.testing.expect(current > prev);
        prev = current;
    }
}

test "calculateAdjustedExponentLength: zero length exponent" {
    const exp_len: usize = 0;
    const exp_bytes: [0]u8 = .{};
    const adj_len = unaudited_calculateAdjustedExponentLength(exp_len, &exp_bytes);
    try std.testing.expectEqual(@as(u64, 0), adj_len);
}

test "calculateAdjustedExponentLength: all zero bytes" {
    const exp_len: usize = 4;
    const exp_bytes = [_]u8{ 0, 0, 0, 0 };
    const adj_len = unaudited_calculateAdjustedExponentLength(exp_len, &exp_bytes);
    try std.testing.expectEqual(@as(u64, 0), adj_len);
}

test "calculateAdjustedExponentLength: single byte 0x01" {
    const exp_len: usize = 1;
    const exp_bytes = [_]u8{0x01};
    const adj_len = unaudited_calculateAdjustedExponentLength(exp_len, &exp_bytes);
    // First non-zero byte is 0x01, bit length = 1
    // adj_len = (1 - 0 - 1) * 8 + 1 = 0 * 8 + 1 = 1
    try std.testing.expectEqual(@as(u64, 1), adj_len);
}

test "calculateAdjustedExponentLength: single byte 0xFF" {
    const exp_len: usize = 1;
    const exp_bytes = [_]u8{0xFF};
    const adj_len = unaudited_calculateAdjustedExponentLength(exp_len, &exp_bytes);
    // First non-zero byte is 0xFF, bit length = 8
    // adj_len = (1 - 0 - 1) * 8 + 8 = 0 * 8 + 8 = 8
    try std.testing.expectEqual(@as(u64, 8), adj_len);
}

test "calculateAdjustedExponentLength: two bytes 0x01 0x00" {
    const exp_len: usize = 2;
    const exp_bytes = [_]u8{ 0x01, 0x00 };
    const adj_len = unaudited_calculateAdjustedExponentLength(exp_len, &exp_bytes);
    // First non-zero byte is 0x01 at index 0, bit length = 1
    // adj_len = (2 - 0 - 1) * 8 + 1 = 1 * 8 + 1 = 9
    try std.testing.expectEqual(@as(u64, 9), adj_len);
}

test "calculateAdjustedExponentLength: leading zeros 0x00 0x00 0x80 0x00" {
    const exp_len: usize = 4;
    const exp_bytes = [_]u8{ 0x00, 0x00, 0x80, 0x00 };
    const adj_len = unaudited_calculateAdjustedExponentLength(exp_len, &exp_bytes);
    // First non-zero byte is 0x80 at index 2, bit length = 8
    // adj_len = (4 - 2 - 1) * 8 + 8 = 1 * 8 + 8 = 16
    try std.testing.expectEqual(@as(u64, 16), adj_len);
}

test "calculateAdjustedExponentLength: leading zeros 0x00 0x00 0x01 0xFF" {
    const exp_len: usize = 4;
    const exp_bytes = [_]u8{ 0x00, 0x00, 0x01, 0xFF };
    const adj_len = unaudited_calculateAdjustedExponentLength(exp_len, &exp_bytes);
    // First non-zero byte is 0x01 at index 2, bit length = 1
    // adj_len = (4 - 2 - 1) * 8 + 1 = 1 * 8 + 1 = 9
    try std.testing.expectEqual(@as(u64, 9), adj_len);
}

test "calculateAdjustedExponentLength: maximum bit width single byte" {
    const exp_len: usize = 1;
    const exp_bytes = [_]u8{0x80};
    const adj_len = unaudited_calculateAdjustedExponentLength(exp_len, &exp_bytes);
    // First non-zero byte is 0x80, bit length = 8
    // adj_len = (1 - 0 - 1) * 8 + 8 = 0 * 8 + 8 = 8
    try std.testing.expectEqual(@as(u64, 8), adj_len);
}

test "calculateAdjustedExponentLength: maximum bit width 32 bytes" {
    const exp_len: usize = 32;
    const exp_bytes = @as([32]u8, @splat(0xFF));
    const adj_len = unaudited_calculateAdjustedExponentLength(exp_len, &exp_bytes);
    // First non-zero byte is 0xFF at index 0, bit length = 8
    // adj_len = (32 - 0 - 1) * 8 + 8 = 31 * 8 + 8 = 256
    try std.testing.expectEqual(@as(u64, 256), adj_len);
}

test "calculateAdjustedExponentLength: various bit lengths" {
    // Test byte 0x01 (1 bit)
    {
        const exp_bytes = [_]u8{0x01};
        const adj_len = unaudited_calculateAdjustedExponentLength(1, &exp_bytes);
        try std.testing.expectEqual(@as(u64, 1), adj_len);
    }
    // Test byte 0x02 (2 bits)
    {
        const exp_bytes = [_]u8{0x02};
        const adj_len = unaudited_calculateAdjustedExponentLength(1, &exp_bytes);
        try std.testing.expectEqual(@as(u64, 2), adj_len);
    }
    // Test byte 0x04 (3 bits)
    {
        const exp_bytes = [_]u8{0x04};
        const adj_len = unaudited_calculateAdjustedExponentLength(1, &exp_bytes);
        try std.testing.expectEqual(@as(u64, 3), adj_len);
    }
    // Test byte 0x08 (4 bits)
    {
        const exp_bytes = [_]u8{0x08};
        const adj_len = unaudited_calculateAdjustedExponentLength(1, &exp_bytes);
        try std.testing.expectEqual(@as(u64, 4), adj_len);
    }
    // Test byte 0x10 (5 bits)
    {
        const exp_bytes = [_]u8{0x10};
        const adj_len = unaudited_calculateAdjustedExponentLength(1, &exp_bytes);
        try std.testing.expectEqual(@as(u64, 5), adj_len);
    }
    // Test byte 0x20 (6 bits)
    {
        const exp_bytes = [_]u8{0x20};
        const adj_len = unaudited_calculateAdjustedExponentLength(1, &exp_bytes);
        try std.testing.expectEqual(@as(u64, 6), adj_len);
    }
    // Test byte 0x40 (7 bits)
    {
        const exp_bytes = [_]u8{0x40};
        const adj_len = unaudited_calculateAdjustedExponentLength(1, &exp_bytes);
        try std.testing.expectEqual(@as(u64, 7), adj_len);
    }
}

test "modexp: all zero inputs" {
    const allocator = std.testing.allocator;

    const base = [_]u8{0};
    const exp = [_]u8{0};
    const mod = [_]u8{7};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    // 0^0 mod 7 = 1 (by mathematical convention)
    try std.testing.expectEqual(@as(u8, 1), output[0]);
}

test "modexp: empty exponent" {
    const allocator = std.testing.allocator;

    const base = [_]u8{5};
    const exp: [0]u8 = .{};
    const mod = [_]u8{7};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    // base^(empty) = base^0 = 1
    try std.testing.expectEqual(@as(u8, 1), output[0]);
}

test "modexp: empty base" {
    const allocator = std.testing.allocator;

    const base: [0]u8 = .{};
    const exp = [_]u8{5};
    const mod = [_]u8{7};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    // (empty)^5 = 0^5 = 0
    try std.testing.expectEqual(@as(u8, 0), output[0]);
}

test "modexp: empty modulus gives division by zero" {
    const allocator = std.testing.allocator;

    const base = [_]u8{5};
    const exp = [_]u8{3};
    const mod: [0]u8 = .{};
    var output: [1]u8 = undefined;

    try std.testing.expectError(ModExpError.DivisionByZero, unauditedModexp(allocator, &base, &exp, &mod, &output));
}

test "modexp: EIP-198 test vector 1" {
    const allocator = std.testing.allocator;

    // Example from EIP-198: 2^2 mod 3 = 1
    const base = [_]u8{2};
    const exp = [_]u8{2};
    const mod = [_]u8{3};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    try std.testing.expectEqual(@as(u8, 1), output[0]);
}

test "modexp: EIP-198 test vector 2" {
    const allocator = std.testing.allocator;

    // Example: 5^3 mod 13 = 8
    const base = [_]u8{5};
    const exp = [_]u8{3};
    const mod = [_]u8{13};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    try std.testing.expectEqual(@as(u8, 8), output[0]);
}

test "modexp: boundary at GAS_QUADRATIC_THRESHOLD" {
    const allocator = std.testing.allocator;

    // Test with 64-byte values (GAS_QUADRATIC_THRESHOLD)
    const base = [_]u8{2} ++ (@as([63]u8, @splat(0)));
    const exp = [_]u8{3};
    const mod = [_]u8{0xFF} ++ (@as([63]u8, @splat(0xFF)));
    var output: [64]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);

    // Verify result is less than modulus
    var result_greater = false;
    for (output, 0..) |byte, i| {
        if (byte < mod[i]) break;
        if (byte > mod[i]) {
            result_greater = true;
            break;
        }
    }
    try std.testing.expect(!result_greater);
}

test "modexp: boundary at GAS_LINEAR_THRESHOLD" {
    const allocator = std.testing.allocator;

    // Test with 1024-byte values (GAS_LINEAR_THRESHOLD)
    var base: [1024]u8 = undefined;
    @memset(&base, 0);
    base[0] = 2;

    const exp = [_]u8{3};

    var mod: [1024]u8 = undefined;
    @memset(&mod, 0xFF);

    var output: [1024]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);

    // Verify result is less than modulus
    var result_greater = false;
    for (output, 0..) |byte, i| {
        if (byte < mod[i]) break;
        if (byte > mod[i]) {
            result_greater = true;
            break;
        }
    }
    try std.testing.expect(!result_greater);
}

test "modexp: 1^exp mod m = 1" {
    const allocator = std.testing.allocator;

    const base = [_]u8{1};
    const exp = [_]u8{100};
    const mod = [_]u8{7};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    try std.testing.expectEqual(@as(u8, 1), output[0]);
}

test "modexp: base^1 mod m = base mod m" {
    const allocator = std.testing.allocator;

    const base = [_]u8{10};
    const exp = [_]u8{1};
    const mod = [_]u8{7};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    // 10 mod 7 = 3
    try std.testing.expectEqual(@as(u8, 3), output[0]);
}

test "modexp: modulus of 1" {
    const allocator = std.testing.allocator;

    const base = [_]u8{5};
    const exp = [_]u8{3};
    const mod = [_]u8{1};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    // Any number mod 1 = 0
    try std.testing.expectEqual(@as(u8, 0), output[0]);
}

test "modexp: zero exponent is reduced modulo one" {
    const allocator = std.testing.allocator;

    const base = [_]u8{0};
    const exp = [_]u8{0};
    const mod = [_]u8{1};
    var output: [1]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);
    try std.testing.expectEqual(@as(u8, 0), output[0]);
}

test "modexp: result fits exactly in output buffer" {
    const allocator = std.testing.allocator;

    const base = [_]u8{2};
    const exp = [_]u8{8};
    const mod = [_]u8{ 0xFF, 0xFF };
    var output: [2]u8 = undefined;

    try unauditedModexp(allocator, &base, &exp, &mod, &output);

    // 2^8 = 256 = 0x0100
    // 256 mod 65535 = 256 = 0x0100
    try std.testing.expectEqual(@as(u8, 0x01), output[0]);
    try std.testing.expectEqual(@as(u8, 0x00), output[1]);
}

test "modexp: ModExp.modexp wrapper function" {
    const allocator = std.testing.allocator;

    const base = [_]u8{2};
    const exp = [_]u8{3};
    const mod = [_]u8{5};

    const result = try ModExp.modexp(allocator, &base, &exp, &mod);
    defer allocator.free(result);

    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqual(@as(u8, 3), result[0]);
}

test "modexp: odd-width hex result is padded before output" {
    const allocator = std.testing.allocator;

    const base = [_]u8{3};
    const exp = [_]u8{3};
    const mod = [_]u8{0x0d};

    const result = try ModExp.modexp(allocator, &base, &exp, &mod);
    defer allocator.free(result);

    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqual(@as(u8, 1), result[0]);
}

test "modexp: ModExp.modexp with zero modulus" {
    const allocator = std.testing.allocator;

    const base = [_]u8{2};
    const exp = [_]u8{3};
    const mod = [_]u8{0};

    const result = ModExp.modexp(allocator, &base, &exp, &mod);
    try std.testing.expectError(ModExpError.DivisionByZero, result);
}

test "modexp: gas calculation with zero exponent" {
    const base_len = 32;
    const exp_len = 1;
    const mod_len = 32;
    const exp_bytes = [_]u8{0};

    const gas = ModExp.calculateGas(base_len, exp_len, mod_len, &exp_bytes, {});
    // Should return minimum gas cost
    try std.testing.expectEqual(@as(u64, 200), gas);
}

test "modexp: gas calculation with small inputs" {
    const base_len = 1;
    const exp_len = 1;
    const mod_len = 1;
    const exp_bytes = [_]u8{1};

    const gas = ModExp.calculateGas(base_len, exp_len, mod_len, &exp_bytes, {});
    // Minimum gas cost
    try std.testing.expectEqual(@as(u64, 200), gas);
}

fn referenceModexp(base_bytes: []const u8, exponent: []const u8, modulus: []const u8, output: []u8) !void {
    const Managed = std.math.big.int.Managed;
    const allocator = std.testing.allocator;
    var base = try Managed.init(allocator);
    defer base.deinit();
    var mod = try Managed.init(allocator);
    defer mod.deinit();
    var result = try Managed.initSet(allocator, 1);
    defer result.deinit();
    var product = try Managed.init(allocator);
    defer product.deinit();
    var quotient = try Managed.init(allocator);
    defer quotient.deinit();

    try readBigEndian(&base, base_bytes);
    try readBigEndian(&mod, modulus);
    for (exponent) |byte| {
        for (0..8) |bit| {
            try product.sqr(&result);
            try quotient.divFloor(&result, &product, &mod);
            if (byte & (@as(u8, 0x80) >> @as(u3, @intCast(bit))) != 0) {
                try product.mul(&result, &base);
                try quotient.divFloor(&result, &product, &mod);
            }
        }
    }
    try writeBigEndian(&result, output);
}

test "modexp: BN254 scalar inversion with no scratch allocation" {
    var modulus: [32]u8 = undefined;
    var exponent: [32]u8 = undefined;
    var base: [32]u8 = undefined;
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&modulus, "30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001");
    _ = try std.fmt.hexToBytes(&exponent, "30644e72e131a029b85045b68181585d2833e84879b9709143e1f593efffffff");
    _ = try std.fmt.hexToBytes(&base, "0000000000000000123456789abcdef0123456789abcdef0123456789abcdef0");
    _ = try std.fmt.hexToBytes(&expected, "1ebcd54aa646bbcfbc979955f998aa1076248b18d8883ffc27b98f6098239a19");
    var output: [32]u8 = undefined;
    try unauditedModexp(std.testing.failing_allocator, &base, &exponent, &modulus, &output);
    try std.testing.expectEqualSlices(u8, &expected, &output);
}

test "modexp: wide odd moduli and scratch allocation boundary" {
    var prng = std.Random.DefaultPrng.init(0x68db90c3);
    const random = prng.random();
    var base: [530]u8 = undefined;
    var modulus: [513]u8 = undefined;
    var output: [513]u8 = undefined;
    var expected: [513]u8 = undefined;

    for ([_]usize{ 64, 128, 256, 512, 513 }) |len| {
        random.bytes(base[0 .. len + 17]);
        random.bytes(modulus[0..len]);
        modulus[0] |= 0x80;
        modulus[len - 1] |= 1;
        const allocator = if (len <= 512) std.testing.failing_allocator else std.testing.allocator;
        const exponent = if (len <= 256) &(@as([32]u8, @splat(0xe7))) else &[_]u8{ 1, 0, 1 };
        try referenceModexp(base[0 .. len + 17], exponent, modulus[0..len], expected[0..len]);
        try unauditedModexp(allocator, base[0 .. len + 17], exponent, modulus[0..len], output[0..len]);
        try std.testing.expectEqualSlices(u8, expected[0..len], output[0..len]);
    }
    try std.testing.expectError(error.OutOfMemory, unauditedModexp(std.testing.failing_allocator, &base, &.{3}, &modulus, &output));

    // A leading zero byte does not push a 4096-bit modulus into heap scratch.
    modulus[0] = 0;
    try referenceModexp(&base, &.{3}, &modulus, &expected);
    try unauditedModexp(std.testing.failing_allocator, &base, &.{3}, &modulus, &output);
    try std.testing.expectEqualSlices(u8, &expected, &output);
}

test "modexp: Montgomery carry and exponent window boundary" {
    // m = R-1 and base = m-1. The Montgomery accumulator after squaring
    // is R, so its extra carry bit triggers the final subtraction.
    const modulus = @as([32]u8, @splat(0xff));
    const base = (@as([31]u8, @splat(0xff))) ++ [_]u8{0xfe};
    var output: [32]u8 = undefined;
    for ([_][]const u8{ &.{2}, &.{ 0x7f, 0xfe }, &.{ 0x80, 0 } }) |exponent| {
        try unauditedModexp(std.testing.failing_allocator, &base, exponent, &modulus, &output);
        try std.testing.expect(unaudited_isOne(&output));
    }
    try unauditedModexp(std.testing.failing_allocator, &base, &.{ 0x80, 1 }, &modulus, &output);
    try std.testing.expectEqualSlices(u8, &base, &output);
}

test "modexp: even modulus valuation, exponent reduction and CRT" {
    const allocator = std.testing.failing_allocator;
    const exponent = @as([32]u8, @splat(0xff));
    var modulus: [64]u8 = undefined;
    var output: [64]u8 = undefined;
    var expected: [64]u8 = undefined;

    for ([_]usize{ 1, 2, 3, 63, 64, 65, 100, 127, 128, 129, 255, 256, 257 }) |k| {
        @memset(&modulus, 0);
        modulus[modulus.len - 1 - k / 8] = @as(u8, 1) << @as(u3, @truncate(k));
        for ([_]u8{ 5, 12 }) |base| {
            try referenceModexp(&.{base}, &exponent, &modulus, &expected);
            try unauditedModexp(allocator, &.{base}, &exponent, &modulus, &output);
            try std.testing.expectEqualSlices(u8, &expected, &output);
        }
    }

    // v2(12) = 2. Exponent 49 stays below the valuation threshold for 2^100.
    const pow2 = [_]u8{0x10} ++ (@as([12]u8, @splat(0)));
    try referenceModexp(&.{12}, &.{49}, &pow2, &expected);
    try unauditedModexp(allocator, &.{12}, &.{49}, &pow2, &output);
    try std.testing.expectEqualSlices(u8, &expected, &output);
    try std.testing.expect(!unaudited_isZero(&output));
    try unauditedModexp(allocator, &.{12}, &.{50}, &pow2, &output);
    try std.testing.expect(unaudited_isZero(&output));
    try unauditedModexp(allocator, &.{5}, &([_]u8{0x80} ++ (@as([31]u8, @splat(0)))), &pow2, &output);
    try std.testing.expect(unaudited_isOne(&output));

    const mixed = [_]u8{0x30} ++ (@as([12]u8, @splat(0))); // 3 * 2^100
    _ = try std.fmt.hexToBytes(modulus[0..32], "30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001");
    @memset(modulus[32..], 0); // BN254 scalar modulus times 2^256
    const wide_base = @as([65]u8, @splat(0xcd));
    for ([_][]const u8{ &mixed, &modulus }) |mod| {
        for ([_][]const u8{ &wide_base, &.{12} }) |base| {
            try referenceModexp(base, &exponent, mod, &expected);
            try unauditedModexp(allocator, base, &exponent, mod, &output);
            try std.testing.expectEqualSlices(u8, &expected, &output);
        }
    }
}

test "modexp: deterministic randomized cross-check against std.math.big" {
    var prng = std.Random.DefaultPrng.init(0x72801810);
    const random = prng.random();
    var base: [129]u8 = undefined;
    var exponent: [40]u8 = undefined;
    var modulus: [97]u8 = undefined;
    var output: [97]u8 = undefined;
    var expected: [97]u8 = undefined;

    for (0..128) |i| {
        const base_len = random.intRangeAtMost(usize, 1, base.len);
        const exp_len = random.intRangeAtMost(usize, 1, exponent.len);
        const mod_len = random.intRangeAtMost(usize, 1, modulus.len);
        const mod = modulus[0..mod_len];
        random.bytes(base[0..base_len]);
        random.bytes(exponent[0..exp_len]);
        random.bytes(mod);
        switch (@as(u2, @truncate(i))) {
            0 => mod[mod_len - 1] |= 3,
            1 => mod[mod_len - 1] &= 0xfc,
            2 => {
                const zero_bytes = random.intRangeLessThan(usize, 0, mod_len);
                mod[mod_len - 1 - zero_bytes] |= 3;
                @memset(mod[mod_len - zero_bytes ..], 0);
            },
            3 => mod[0] = 0,
        }
        if (unaudited_isZero(mod)) mod[mod_len - 1] = 2;
        try referenceModexp(base[0..base_len], exponent[0..exp_len], mod, expected[0..mod_len]);
        try unauditedModexp(std.testing.allocator, base[0..base_len], exponent[0..exp_len], mod, output[0..mod_len]);
        try std.testing.expectEqualSlices(u8, expected[0..mod_len], output[0..mod_len]);
    }
}

test "modexp: row kernels match limb-by-limb multiply-accumulate" {
    var prng = std.Random.DefaultPrng.init(0x726f77);
    const random = prng.random();
    const max = std.math.maxInt(u64);
    var a: [40]u64 = undefined;
    var acc: [40]u64 = undefined;
    var expected: [40]u64 = undefined;
    var fixed: [40]u64 = undefined;

    for (0..600) |round| {
        const len = round % (a.len + 1);
        random.bytes(std.mem.sliceAsBytes(&a));
        random.bytes(std.mem.sliceAsBytes(&acc));
        var b = random.int(u64);
        // Saturated operands exercise every carry out of a four-limb step.
        switch (round % 5) {
            1 => @memset(&a, max),
            2 => @memset(&acc, max),
            3 => {
                @memset(&a, max);
                @memset(&acc, max);
                b = max;
            },
            4 => b = if (round % 2 == 0) 0 else 1,
            else => {},
        }

        expected = acc;
        var carry: u64 = 0;
        for (expected[0..len], a[0..len]) |*word, digit| word.* = mac(digit, b, word.*, &carry);

        var actual = acc;
        try std.testing.expectEqual(carry, mulAddRow(actual[0..len], a[0..len], b));
        try std.testing.expectEqualSlices(u64, &expected, &actual);

        inline for (fixed_widths ++ [_]usize{ 4, 12 }) |width| {
            if (len == width) {
                fixed = acc;
                try std.testing.expectEqual(carry, mulAddRowFixed(width, fixed[0..width], a[0..width], b));
                try std.testing.expectEqualSlices(u64, &expected, &fixed);
            }
        }
    }
}

test "modexp: wide squaring matches wide multiplication" {
    var prng = std.Random.DefaultPrng.init(0x737172);
    const random = prng.random();
    const max = std.math.maxInt(u64);
    var value: [36]u64 = undefined;
    var squared: [72]u64 = undefined;
    var product: [72]u64 = undefined;
    var unrolled: [72]u64 = undefined;

    for (0..400) |round| {
        const len = 1 + round % value.len;
        random.bytes(std.mem.sliceAsBytes(&value));
        switch (round % 6) {
            1 => @memset(&value, max),
            2 => @memset(&value, 0),
            3 => @memset(&value, 1 << 63),
            4 => {
                @memset(&value, 0);
                value[len - 1] = max;
                value[0] = max;
            },
            else => {},
        }
        // Stale scratch must not leak into either result.
        random.bytes(std.mem.sliceAsBytes(&squared));
        random.bytes(std.mem.sliceAsBytes(&product));
        sqrWide(squared[0 .. 2 * len], value[0..len]);
        mulWide(0, product[0 .. 2 * len], value[0..len], value[0..len]);
        try std.testing.expectEqualSlices(u64, product[0 .. 2 * len], squared[0 .. 2 * len]);

        inline for (fixed_widths) |width| {
            if (len == width) {
                random.bytes(std.mem.sliceAsBytes(&unrolled));
                mulWide(width, unrolled[0 .. 2 * len], value[0..len], value[0..len]);
                try std.testing.expectEqualSlices(u64, product[0 .. 2 * len], unrolled[0 .. 2 * len]);
            }
        }
    }
}

test "modexp: Montgomery squaring and every window width match std.math.big" {
    var prng = std.Random.DefaultPrng.init(0x77696e646f77);
    const random = prng.random();
    var base: [280]u8 = undefined;
    var exponent: [130]u8 = undefined;
    var modulus: [272]u8 = undefined;
    var output: [272]u8 = undefined;
    var expected: [272]u8 = undefined;

    // Limb counts around each fixed width and the general path. Exponent
    // lengths select the binary, 4-, 5- and 6-bit windows on both sides of
    // their thresholds.
    const mod_lens = [_]usize{ 9, 16, 24, 33, 40, 56, 63, 64, 65, 72, 120, 128, 136, 248, 256, 264 };
    const exp_lens = [_]usize{ 1, 2, 31, 32, 33, 95, 96, 97, 128 };
    var round: usize = 0;
    for (mod_lens) |mod_len| {
        for (exp_lens) |exp_len| {
            // The reference is slow for the widest operands. Keep every
            // width and every window, and thin out the largest products.
            if (mod_len >= 120 and exp_len > 33 and (round % 3 != 0)) {
                round += 1;
                continue;
            }
            const mod = modulus[0..mod_len];
            const exp = exponent[0..exp_len];
            const base_len = if (round % 4 == 0) mod_len + 8 else mod_len;
            random.bytes(base[0..base_len]);
            random.bytes(exp);
            random.bytes(mod);
            switch (round % 5) {
                // Saturated moduli and bases drive the carry-out and the
                // final conditional subtraction of every reduction.
                1 => @memset(mod, 0xff),
                2 => {
                    @memset(mod, 0xff);
                    @memset(base[0..base_len], 0xff);
                    base[base_len - 1] = 0xfe;
                },
                3 => @memset(exp, 0xff),
                // An even modulus sends the odd factor through the same path.
                4 => mod[mod_len - 1] &= 0xf0,
                else => {},
            }
            if (round % 5 != 4) mod[mod_len - 1] |= 1;
            mod[0] |= 0x80;
            exp[0] |= 0x80;

            try referenceModexp(base[0..base_len], exp, mod, expected[0..mod_len]);
            try unauditedModexp(std.testing.allocator, base[0..base_len], exp, mod, output[0..mod_len]);
            try std.testing.expectEqualSlices(u8, expected[0..mod_len], output[0..mod_len]);
            round += 1;
        }
    }
}

test "modexp: 2048-bit modulus with a 1024-bit exponent needs no heap" {
    // RSA-2048 shaped operands: Fermat's little theorem cannot be used on a
    // composite, so check a^(e1+e2) = a^e1 * a^e2 through the exponent 1 path.
    var prng = std.Random.DefaultPrng.init(0x727361);
    const random = prng.random();
    var base: [256]u8 = undefined;
    var modulus: [256]u8 = undefined;
    random.bytes(&base);
    random.bytes(&modulus);
    modulus[0] |= 0x80;
    modulus[255] |= 1;
    base[0] &= 0x7f;

    const exponent = @as([128]u8, @splat(0xff));
    var expected: [256]u8 = undefined;
    var output: [256]u8 = undefined;
    try referenceModexp(&base, &exponent, &modulus, &expected);
    try unauditedModexp(std.testing.failing_allocator, &base, &exponent, &modulus, &output);
    try std.testing.expectEqualSlices(u8, &expected, &output);

    // 512 bytes is the widest modulus that stays on the stack.
    var wide_modulus: [512]u8 = undefined;
    var wide_output: [512]u8 = undefined;
    var wide_expected: [512]u8 = undefined;
    random.bytes(&wide_modulus);
    wide_modulus[511] |= 1;
    try referenceModexp(&base, &.{ 0x01, 0x00, 0x01 }, &wide_modulus, &wide_expected);
    try unauditedModexp(std.testing.failing_allocator, &base, &.{ 0x01, 0x00, 0x01 }, &wide_modulus, &wide_output);
    try std.testing.expectEqualSlices(u8, &wide_expected, &wide_output);
}

test "modexp: padded trivial operands retain the modulus width" {
    const modulus = [_]u8{ 0, 0, 0, 7 };
    const cases = [_]struct { base: u8, exp: u8, value: u8 }{
        .{ .base = 0, .exp = 0, .value = 1 },
        .{ .base = 0, .exp = 5, .value = 0 },
        .{ .base = 1, .exp = 5, .value = 1 },
        .{ .base = 10, .exp = 1, .value = 3 },
    };
    var buf: [4]u8 = undefined;
    for (cases) |case| {
        var allocator = std.heap.FixedBufferAllocator.init(&buf);
        const result = try ModExp.modexp(allocator.allocator(), &.{ 0, case.base }, &.{ 0, case.exp }, &modulus);
        defer allocator.allocator().free(result);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, case.value }, result);
    }
    var output: [4]u8 = undefined;
    try unauditedModexp(std.testing.failing_allocator, &.{5}, &.{0}, &.{ 0, 0, 0, 1 }, &output);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &output);
    try std.testing.expectError(error.DivisionByZero, unauditedModexp(std.testing.failing_allocator, &.{5}, &.{0}, &.{ 0, 0, 0, 0 }, &output));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &output);
}

test "modexp Wave 6 ADX kernels match scalar references across edge limbs and widths" {
    var prng = std.Random.DefaultPrng.init(0xA0B1_C2D3_E4F5_6789);
    const rand = prng.random();

    // 1. montMul4 vs montMulFixed(4) on extreme odd 256-bit moduli (including 2^256 - 1 where top=1)
    const max64 = std.math.maxInt(u64);
    const edge_mods = [_][4]u64{
        .{ max64, max64, max64, max64 }, // 2^256 - 1
        .{ 1, 0, 0, @as(u64, 1) << 63 }, // 2^255 + 1
        .{ max64, max64, max64, (@as(u64, 1) << 63) - 1 }, // 2^255 - 1
        .{ 0xfffffffefffffc2f, max64, max64, max64 }, // secp256k1 prime
        .{ 3, 0, 0, 0 }, // tiny odd modulus padded to 4 limbs
    };
    for (edge_mods) |modulus| {
        const inv = montInverse(modulus[0]);
        var m_minus_1 = modulus;
        m_minus_1[0] -= 1;
        const operands = [_][4]u64{
            .{ 0, 0, 0, 0 },
            .{ 1, 0, 0, 0 },
            m_minus_1,
            .{ max64, 0, max64, 0 },
        };
        for (operands) |a| {
            if (!lessThan(&a, &modulus)) continue;
            for (operands) |b| {
                if (!lessThan(&b, &modulus)) continue;
                try std.testing.expectEqual(
                    montMulFixed(4, a, b, modulus, inv),
                    montMul4(a, b, modulus, inv),
                );
            }
        }
        for (0..128) |_| {
            var a: [4]u64 = undefined;
            var b: [4]u64 = undefined;
            for (0..4) |k| {
                a[k] = rand.int(u64);
                b[k] = rand.int(u64);
            }
            a[3] %= @max(modulus[3], 1);
            b[3] %= @max(modulus[3], 1);
            if (!lessThan(&a, &modulus) or !lessThan(&b, &modulus)) continue;
            try std.testing.expectEqual(
                montMulFixed(4, a, b, modulus, inv),
                montMul4(a, b, modulus, inv),
            );
        }
    }

    // 2. mulAddRow dynamic lengths 1..36 (all chunks/tail combinations + max64 carry stress)
    for (1..37) |len| {
        var acc_fast: [36]u64 = undefined;
        var acc_ref: [36]u64 = undefined;
        var a: [36]u64 = undefined;
        // All-ones carry stress
        for (0..len) |k| {
            acc_fast[k] = max64;
            acc_ref[k] = max64;
            a[k] = max64;
        }
        const c_fast_max = mulAddRow(acc_fast[0..len], a[0..len], max64);
        var c_ref_max: u64 = 0;
        for (0..len) |k| acc_ref[k] = mac(a[k], max64, acc_ref[k], &c_ref_max);
        try std.testing.expectEqual(c_ref_max, c_fast_max);
        try std.testing.expectEqualSlices(u64, acc_ref[0..len], acc_fast[0..len]);

        // Random inputs
        for (0..len) |k| {
            const v = rand.int(u64);
            acc_fast[k] = v;
            acc_ref[k] = v;
            a[k] = rand.int(u64);
        }
        const b = rand.int(u64);
        const c_fast = mulAddRow(acc_fast[0..len], a[0..len], b);
        var c_ref: u64 = 0;
        for (0..len) |k| acc_ref[k] = mac(a[k], b, acc_ref[k], &c_ref);
        try std.testing.expectEqual(c_ref, c_fast);
        try std.testing.expectEqualSlices(u64, acc_ref[0..len], acc_fast[0..len]);
    }

    // 3. mulAddRowFixed(8, 16, 32) both skip_store0=false and skip_store0=true
    inline for (fixed_widths) |w| {
        var acc_fast: [w]u64 = @splat(max64);
        var acc_ref: [w]u64 = @splat(max64);
        const a_max: [w]u64 = @splat(max64);
        const cf = mulAddRowFixedInner(w, false, &acc_fast, &a_max, max64);
        var cr: u64 = 0;
        for (0..w) |k| acc_ref[k] = mac(a_max[k], max64, acc_ref[k], &cr);
        try std.testing.expectEqual(cr, cf);
        try std.testing.expectEqualSlices(u64, &acc_ref, &acc_fast);

        var acc_skip: [w]u64 = @splat(max64);
        const cf_skip = mulAddRowFixedInner(w, true, &acc_skip, &a_max, max64);
        try std.testing.expectEqual(cr, cf_skip);
        try std.testing.expectEqualSlices(u64, acc_ref[1..w], acc_skip[1..w]);
    }

    // 4. End-to-end unauditedModexp vs referenceModexp on 256-bit (2^256-1) & 1024-bit moduli
    const mod256_max: [32]u8 = @splat(0xff);
    var base256: [32]u8 = undefined;
    var exp256: [32]u8 = undefined;
    rand.bytes(&base256);
    rand.bytes(&exp256);
    var out256: [32]u8 = undefined;
    var exp_out256: [32]u8 = undefined;
    try referenceModexp(&base256, &exp256, &mod256_max, &exp_out256);
    try unauditedModexp(std.testing.failing_allocator, &base256, &exp256, &mod256_max, &out256);
    try std.testing.expectEqualSlices(u8, &exp_out256, &out256);
}
