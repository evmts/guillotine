//! Compact x86_64 ADX+BMI2 assembly kernels for NIST P-256 (`secp256r1`)
//! Shamir double-base scalar multiplication (`u1*G + u2*Q`).
//!
//! All assembly assumes SysV AMD64 ABI (`%rdi, %rsi, %rdx, %rcx, %r8, %r9`),
//! little-endian `[4]u64` Montgomery limbs (`x * 2^256 mod p`) in `[0, p)`,
//! and hardware `adx` + `bmi2`. Comptime-gated behind `enabled` so portable /
//! ARM64 / WASM targets emit no assembly.
//!
//! Design (~4.5 KB total hot `.text`, L1i & uop-cache resident, zero inner calls):
//! - `inlineFeMul`: 16-`mulx` CIOS P-256 Montgomery mul (zero-mul shift-sub reduction).
//! - `inlineFeSqr`: 10-`mulx` squaring + pipelined BMI2/ADX `LO` reduction + single `HI` add.
//! - `jac_double_pt`: Halved Jacobian `a = -3` doubling (`3M + 5S` with `div2`, 1 `dbl` only).
//! - `jac_add_mixed_pt`: Mixed Jacobian + affine addition (`7M + 4S`, madd-2007-bl).
//! - `voltaire_p256_shamir_loop`: Single-entry Shamir loop (saves callee-saved regs once).
//!
//! Variable-time public-input EVM precompile verifier (P256VERIFY). Do NOT use
//! for secret-key signing or operations on private key material.

const std = @import("std");
const builtin = @import("builtin");

/// True when building with LLVM for SysV x86_64 where the ADX+BMI2 assembly
/// kernels can be emitted and runtime-dispatched via CPUID.
pub const enabled: bool = builtin.zig_backend == .stage2_llvm and
    builtin.mode != .small and
    builtin.cpu.arch == .x86_64 and
    builtin.cpu.arch.endian() == .little and
    (builtin.os.tag == .linux or builtin.os.tag == .macos);

/// Cached runtime CPUID state for ADX + BMI2 (`0` = uninitialized, `1` = unavailable, `2` = available).
var cpuid_adx_bmi2: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

/// Returns true iff the host CPU supports both hardware ADX and BMI2 instructions
/// at runtime (safe even when a binary compiled on an ADX host runs on an older x86_64 CPU).
pub inline fn isAvailable() bool {
    if (comptime !enabled) return false;
    const cached = cpuid_adx_bmi2.load(.acquire);
    if (cached != 0) return cached == 2;
    return detectAdxBmi2Slow();
}

noinline fn detectAdxBmi2Slow() bool {
    if (comptime !enabled) return false;
    var max_leaf: u32 = undefined;
    var ebx0: u32 = undefined;
    var ecx0: u32 = undefined;
    var edx0: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (max_leaf),
          [ebx] "={ebx}" (ebx0),
          [ecx] "={ecx}" (ecx0),
          [edx] "={edx}" (edx0),
        : [in_eax] "{eax}" (@as(u32, 0)),
        : .{ .cc = true });
    var ok = false;
    if (max_leaf >= 7) {
        var eax7: u32 = undefined;
        var ebx7: u32 = undefined;
        var ecx7: u32 = undefined;
        var edx7: u32 = undefined;
        asm volatile ("cpuid"
            : [eax] "={eax}" (eax7),
              [ebx] "={ebx}" (ebx7),
              [ecx] "={ecx}" (ecx7),
              [edx] "={edx}" (edx7),
            : [in_eax] "{eax}" (@as(u32, 7)),
              [in_ecx] "{ecx}" (@as(u32, 0)),
            : .{ .cc = true });
        // CPUID.(EAX=7, ECX=0):EBX bit 8 = BMI2, bit 19 = ADX.
        const required: u32 = (1 << 8) | (1 << 19);
        ok = (ebx7 & required) == required;
    }
    cpuid_adx_bmi2.store(if (ok) 2 else 1, .release);
    return ok;
}

pub const Limbs = [4]u64;

pub const Aff = extern struct {
    x: Limbs,
    y: Limbs,
};

/// Jacobian point in Montgomery domain. `z == 0` encodes the point at infinity.
pub const Jac = extern struct {
    x: Limbs,
    y: Limbs,
    z: Limbs,
};

const is_macos = builtin.os.tag == .macos;
const L = if (is_macos) "L_voltaire_p256_" else ".L_voltaire_p256_";

fn asmEntry(comptime name: []const u8) []const u8 {
    return if (is_macos)
        ".globl _" ++ name ++ "\n.private_extern _" ++ name ++ "\n.p2align 4\n_" ++ name ++ ":\n"
    else
        ".globl " ++ name ++ "\n.hidden " ++ name ++ "\n.type " ++ name ++ ", @function\n.p2align 4\n" ++ name ++ ":\n";
}

fn loadR8Off(comptime o: usize, comptime base: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "mov {d}({s}), %r8; mov {d}({s}), %r9; mov {d}({s}), %r10; mov {d}({s}), %r11\n",
        .{ o, base, o + 8, base, o + 16, base, o + 24, base },
    );
}

fn storeR8Off(comptime o: usize, comptime base: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "mov %r8, {d}({s}); mov %r9, {d}({s}); mov %r10, {d}({s}); mov %r11, {d}({s})\n",
        .{ o, base, o + 8, base, o + 16, base, o + 24, base },
    );
}

/// `%r8..%r11 = (%r8..%r11 + mem[o..o+32]) mod p`. Clobbers `%rax, %rcx, %rdx, %r12..%r15`.
fn addMemR8(comptime o: usize, comptime base: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "add {d}({s}), %r8; adc {d}({s}), %r9; adc {d}({s}), %r10; adc {d}({s}), %r11\n",
        .{ o, base, o + 8, base, o + 16, base, o + 24, base },
    ) ++
        "mov $0, %ecx; adc $0, %rcx\n" ++
        "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
        "sub $-1, %r12\n" ++
        "mov $0xffffffff, %eax; sbb %rax, %r13\n" ++
        "sbb $0, %r14\n" ++
        "movabs $0xffffffff00000001, %rdx; sbb %rdx, %r15\n" ++
        "sbb $0, %rcx\n" ++
        "cmovnc %r12, %r8; cmovnc %r13, %r9; cmovnc %r14, %r10; cmovnc %r15, %r11\n";
}

/// `%r8..%r11 = (%r8..%r11 - mem[o..o+32]) mod p`. Clobbers `%rax, %rcx, %rdx`.
fn subMemR8(comptime o: usize, comptime base: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "sub {d}({s}), %r8; sbb {d}({s}), %r9; sbb {d}({s}), %r10; sbb {d}({s}), %r11\n",
        .{ o, base, o + 8, base, o + 16, base, o + 24, base },
    ) ++
        "sbb %rcx, %rcx\n" ++
        "mov $0xffffffff, %eax; and %rcx, %rax\n" ++
        "movabs $0xffffffff00000001, %rdx; and %rcx, %rdx\n" ++
        "add %rcx, %r8; adc %rax, %r9; adc $0, %r10; adc %rdx, %r11\n";
}

/// `%r8..%r11 = (2 * %r8..%r11) mod p`. Clobbers `%rax, %rcx, %rdx, %r12..%r15`.
const dblR8 =
    "add %r8, %r8; adc %r9, %r9; adc %r10, %r10; adc %r11, %r11\n" ++
    "mov $0, %ecx; adc $0, %rcx\n" ++
    "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
    "sub $-1, %r12\n" ++
    "mov $0xffffffff, %eax; sbb %rax, %r13\n" ++
    "sbb $0, %r14\n" ++
    "movabs $0xffffffff00000001, %rdx; sbb %rdx, %r15\n" ++
    "sbb $0, %rcx\n" ++
    "cmovnc %r12, %r8; cmovnc %r13, %r9; cmovnc %r14, %r10; cmovnc %r15, %r11\n";

/// `%r8..%r11 = (%r8..%r11 / 2) mod p`. Result is always in `[0, p)`.
/// Clobbers `%rax, %rcx, %rdx`.
const div2R8 =
    "mov %r8, %rdx; and $1, %rdx; neg %rdx\n" ++
    "mov $0xffffffff, %eax; and %rdx, %rax\n" ++
    "movabs $0xffffffff00000001, %rcx; and %rdx, %rcx\n" ++
    "add %rdx, %r8; adc %rax, %r9; adc $0, %r10; adc %rcx, %r11\n" ++
    "mov $0, %ecx; adc $0, %rcx\n" ++
    "shrd $1, %r9, %r8; shrd $1, %r10, %r9; shrd $1, %r11, %r10; shrd $1, %rcx, %r11\n";

/// `%r8..%r11 = (-%r8..%r11) mod p`. Clobbers `%rax, %r12..%r15`.
const negR8 =
    "mov %r8, %rax; or %r9, %rax; or %r10, %rax; or %r11, %rax\n" ++
    "jz 99f\n" ++
    "mov $-1, %r12\n" ++
    "mov $0xffffffff, %r13d\n" ++
    "xor %r14d, %r14d\n" ++
    "movabs $0xffffffff00000001, %r15\n" ++
    "sub %r8, %r12; sbb %r9, %r13; sbb %r10, %r14; sbb %r11, %r15\n" ++
    "mov %r12, %r8; mov %r13, %r9; mov %r14, %r10; mov %r15, %r11\n" ++
    "99:\n";

fn memOp(comptime o: usize, comptime base: []const u8) []const u8 {
    @setEvalBranchQuota(200_000);
    return std.fmt.comptimePrint("{d}({s})", .{ o, base });
}

/// Inline 16-`mulx` CIOS P-256 Montgomery multiplication:
/// `mem[a_off(a_base)] * mem[b_off(b_base)] * 2^-256 mod p -> %r8..%r11`.
/// Neither `a_base` nor `b_base` may be `%rax, %rbx, %rcx, %rdx, %r8..%r15`;
/// `%rdi`, `%rsp`, and `%rsi` (read-only) are safe base registers.
fn inlineFeMul(
    comptime a_off: usize,
    comptime a_base: []const u8,
    comptime b_off: usize,
    comptime b_base: []const u8,
) []const u8 {
    const a0 = memOp(a_off, a_base);
    const a1 = memOp(a_off + 8, a_base);
    const a2 = memOp(a_off + 16, a_base);
    const a3 = memOp(a_off + 24, a_base);
    const b0 = memOp(b_off, b_base);
    const b1 = memOp(b_off + 8, b_base);
    const b2 = memOp(b_off + 16, b_base);
    const b3 = memOp(b_off + 24, b_base);
    return
    // Round 0: [r8..r12] = a * b[0], r13 = 0; reduce m = r8 -> [r9..r13].
    "mov " ++ b0 ++ ", %rdx\n" ++
        "mulx " ++ a0 ++ ", %r8, %r9\n" ++
        "mulx " ++ a1 ++ ", %rax, %r10; add %rax, %r9\n" ++
        "mulx " ++ a2 ++ ", %rax, %r11; adc %rax, %r10\n" ++
        "mulx " ++ a3 ++ ", %rax, %r12; adc %rax, %r11; adc $0, %r12\n" ++
        "xor %r13d, %r13d\n" ++
        "mov %r8, %rax; shl $32, %rax\n" ++
        "mov %r8, %rcx; shr $32, %rcx\n" ++
        "mov %r8, %rdx; sub %rax, %rdx; sbb %rcx, %r8\n" ++
        "add %rax, %r9; adc %rcx, %r10; adc %rdx, %r11; adc %r8, %r12; adc $0, %r13\n" ++
        // Round 1: [r9..r13, r8] += a * b[1]; reduce m = r9 -> [r10..r13, r8].
        "xor %r8d, %r8d\n" ++
        "mov " ++ b1 ++ ", %rdx\n" ++
        "mulx " ++ a0 ++ ", %rax, %rbx; adcx %rax, %r9;  adox %rbx, %r10\n" ++
        "mulx " ++ a1 ++ ", %rax, %rbx; adcx %rax, %r10; adox %rbx, %r11\n" ++
        "mulx " ++ a2 ++ ", %rax, %rbx; adcx %rax, %r11; adox %rbx, %r12\n" ++
        "mulx " ++ a3 ++ ", %rax, %rbx; adcx %rax, %r12; adox %rbx, %r13\n" ++
        "mov $0, %eax; adcx %rax, %r13; adox %rax, %r8; adcx %rax, %r8\n" ++
        "mov %r9, %rax; shl $32, %rax\n" ++
        "mov %r9, %rcx; shr $32, %rcx\n" ++
        "mov %r9, %rdx; sub %rax, %rdx; sbb %rcx, %r9\n" ++
        "add %rax, %r10; adc %rcx, %r11; adc %rdx, %r12; adc %r9, %r13; adc $0, %r8\n" ++
        // Round 2: [r10..r13, r8, r9] += a * b[2]; reduce m = r10 -> [r11..r13, r8, r9].
        "xor %r9d, %r9d\n" ++
        "mov " ++ b2 ++ ", %rdx\n" ++
        "mulx " ++ a0 ++ ", %rax, %rbx; adcx %rax, %r10; adox %rbx, %r11\n" ++
        "mulx " ++ a1 ++ ", %rax, %rbx; adcx %rax, %r11; adox %rbx, %r12\n" ++
        "mulx " ++ a2 ++ ", %rax, %rbx; adcx %rax, %r12; adox %rbx, %r13\n" ++
        "mulx " ++ a3 ++ ", %rax, %rbx; adcx %rax, %r13; adox %rbx, %r8\n" ++
        "mov $0, %eax; adcx %rax, %r8; adox %rax, %r9; adcx %rax, %r9\n" ++
        "mov %r10, %rax; shl $32, %rax\n" ++
        "mov %r10, %rcx; shr $32, %rcx\n" ++
        "mov %r10, %rdx; sub %rax, %rdx; sbb %rcx, %r10\n" ++
        "add %rax, %r11; adc %rcx, %r12; adc %rdx, %r13; adc %r10, %r8; adc $0, %r9\n" ++
        // Round 3: [r11..r13, r8, r9, r10] += a * b[3]; reduce m = r11 -> [r12, r13, r8, r9, r10].
        "xor %r10d, %r10d\n" ++
        "mov " ++ b3 ++ ", %rdx\n" ++
        "mulx " ++ a0 ++ ", %rax, %rbx; adcx %rax, %r11; adox %rbx, %r12\n" ++
        "mulx " ++ a1 ++ ", %rax, %rbx; adcx %rax, %r12; adox %rbx, %r13\n" ++
        "mulx " ++ a2 ++ ", %rax, %rbx; adcx %rax, %r13; adox %rbx, %r8\n" ++
        "mulx " ++ a3 ++ ", %rax, %rbx; adcx %rax, %r8;  adox %rbx, %r9\n" ++
        "mov $0, %eax; adcx %rax, %r9; adox %rax, %r10; adcx %rax, %r10\n" ++
        "mov %r11, %rax; shl $32, %rax\n" ++
        "mov %r11, %rcx; shr $32, %rcx\n" ++
        "mov %r11, %rdx; sub %rax, %rdx; sbb %rcx, %r11\n" ++
        "add %rax, %r12; adc %rcx, %r13; adc %rdx, %r8; adc %r11, %r9; adc $0, %r10\n" ++
        // Conditional subtract P -> canonical [0, p) in %r8..%r11.
        // Inputs: [o0=r12, o1=r13, o2=r8, o3=r9], carry=r10.
        "mov %r12, %r11; mov %r13, %r14; mov %r8, %r15; mov %r9, %rcx\n" ++
        "sub $-1, %r11\n" ++
        "mov $0xffffffff, %eax; sbb %rax, %r14\n" ++
        "sbb $0, %r15\n" ++
        "movabs $0xffffffff00000001, %rdx; sbb %rdx, %rcx\n" ++
        "sbb $0, %r10\n" ++
        "cmovc %r12, %r11; cmovc %r13, %r14; cmovc %r8, %r15; cmovc %r9, %rcx\n" ++
        "mov %r11, %r8; mov %r14, %r9; mov %r15, %r10; mov %rcx, %r11\n";
}

/// Pipelined 4-round P-256 Montgomery reduction on `[r8..r11] + 2^256*[r12..r15]` -> `%r8..%r11`.
/// Clobbers `%rax, %rbx, %rcx, %rdx, %rsi, %r8..%r15`.
const inlineMontReduce =
    "movabs $0xffffffff00000001, %rdx\n" ++
    "mov $32, %ebx\n" ++
    "xor %eax, %eax\n" ++
    "shlx %rbx, %r8, %rax\n" ++
    "shrx %rbx, %r8, %rcx\n" ++
    "mulx %r8, %rsi, %r8\n" ++
    "adcx %rax, %r9\n" ++
    "shlx %rbx, %r9, %rax\n" ++
    "adcx %rcx, %r10\n" ++
    "adox %rax, %r10\n" ++
    "shrx %rbx, %r9, %rcx\n" ++
    "adcx %rsi, %r11\n" ++
    "adox %rcx, %r11\n" ++
    "mulx %r9, %rsi, %r9\n" ++
    "mov $0, %eax\n" ++
    "adcx %rax, %r8\n" ++
    "adox %rsi, %r8\n" ++
    "adox %rax, %r9\n" ++
    "shlx %rbx, %r10, %rax\n" ++
    "shrx %rbx, %r10, %rcx\n" ++
    "mulx %r10, %rsi, %r10\n" ++
    "adcx %rax, %r11\n" ++
    "shlx %rbx, %r11, %rax\n" ++
    "adcx %rcx, %r8\n" ++
    "adox %rax, %r8\n" ++
    "shrx %rbx, %r11, %rcx\n" ++
    "adcx %rsi, %r9\n" ++
    "adox %rcx, %r9\n" ++
    "mulx %r11, %rsi, %r11\n" ++
    "mov $0, %eax\n" ++
    "adcx %rax, %r10\n" ++
    "adox %rsi, %r10\n" ++
    "adox %rax, %r11\n" ++
    "add %r12, %r8; adc %r13, %r9; adc %r14, %r10; adc %r15, %r11\n" ++
    "mov $0, %esi; adc $0, %rsi\n" ++
    "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
    "sub $-1, %r12\n" ++
    "mov $0xffffffff, %eax; sbb %rax, %r13\n" ++
    "sbb $0, %r14\n" ++
    "sbb %rdx, %r15\n" ++
    "sbb $0, %rsi\n" ++
    "cmovnc %r12, %r8; cmovnc %r13, %r9; cmovnc %r14, %r10; cmovnc %r15, %r11\n";

/// Inline 10-`mulx` squaring + pipelined P-256 Montgomery reduction:
/// `mem[a_off(a_base)]^2 * 2^-256 mod p -> %r8..%r11`.
fn inlineFeSqr(comptime a_off: usize, comptime a_base: []const u8) []const u8 {
    const a0 = memOp(a_off, a_base);
    const a1 = memOp(a_off + 8, a_base);
    const a2 = memOp(a_off + 16, a_base);
    const a3 = memOp(a_off + 24, a_base);
    return "mov " ++ a0 ++ ", %rdx\n" ++
        "mulx " ++ a1 ++ ", %r9, %r10\n" ++
        "mulx " ++ a2 ++ ", %rax, %r11; add %rax, %r10\n" ++
        "mulx " ++ a3 ++ ", %rax, %r12; adc %rax, %r11; adc $0, %r12\n" ++
        "xor %ecx, %ecx\n" ++
        "mov " ++ a1 ++ ", %rdx\n" ++
        "mulx " ++ a2 ++ ", %rax, %rbx; adcx %rax, %r11; adox %rbx, %r12\n" ++
        "mulx " ++ a3 ++ ", %rax, %r13; adcx %rax, %r12; adox %rcx, %r13; adcx %rcx, %r13\n" ++
        "mov " ++ a2 ++ ", %rdx\n" ++
        "mulx " ++ a3 ++ ", %rax, %r14; add %rax, %r13; adc $0, %r14\n" ++
        "xor %r15d, %r15d\n" ++
        "add %r9, %r9; adc %r10, %r10; adc %r11, %r11; adc %r12, %r12\n" ++
        "adc %r13, %r13; adc %r14, %r14; adc $0, %r15\n" ++
        "mov " ++ a0 ++ ", %rdx; mulx %rdx, %r8, %rax; add %rax, %r9\n" ++
        "mov " ++ a1 ++ ", %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r10; adc %rbx, %r11\n" ++
        "mov " ++ a2 ++ ", %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r12; adc %rbx, %r13\n" ++
        "mov " ++ a3 ++ ", %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r14; adc %rbx, %r15\n" ++
        inlineMontReduce;
}

const p256_kernels_asm =
    // =========================================================================
    // jac_double_pt: in-place halved Jacobian doubling at (%rdi), a = -3 (3M + 5S)
    // Uses M = (3/2)*(X - Z^2)*(X + Z^2), Z3 = ((Y + Z)^2 - Y^2 - Z^2)/2,
    // X3 = M^2 - 2*beta, Y3 = M*(beta - X3) - Y^4 (scheduled to avoid store-forwarding stalls).
    // Preserves %rdi, %rbp, %rsp.
    // Stack (200 B): 0=delta, 32=gamma, 64=X-d/M, 96=beta, 128=Y+Z/gamma2, 160=X+d/beta-X3.
    // =========================================================================
    ".p2align 4\n" ++
    L ++ "jac_double_pt:\n" ++
    "mov 64(%rdi), %rax; or 72(%rdi), %rax; or 80(%rdi), %rax; or 88(%rdi), %rax\n" ++
    "jz 9f\n" ++
    "mov 32(%rdi), %rax; or 40(%rdi), %rax; or 48(%rdi), %rax; or 56(%rdi), %rax\n" ++
    "jz 9f\n" ++
    "sub $200, %rsp\n" ++
    // delta = Z^2 -> 0(%rsp)
    inlineFeSqr(64, "%rdi") ++ storeR8Off(0, "%rsp") ++
    // gamma = Y^2 -> 32(%rsp)
    inlineFeSqr(32, "%rdi") ++ storeR8Off(32, "%rsp") ++
    // Y + Z -> 128(%rsp)
    loadR8Off(32, "%rdi") ++ addMemR8(64, "%rdi") ++ storeR8Off(128, "%rsp") ++
    // X - delta -> 64(%rsp), X + delta -> 160(%rsp)
    loadR8Off(0, "%rdi") ++ subMemR8(0, "%rsp") ++ storeR8Off(64, "%rsp") ++
    loadR8Off(0, "%rdi") ++ addMemR8(0, "%rsp") ++ storeR8Off(160, "%rsp") ++
    // beta = X * gamma -> 96(%rsp)
    inlineFeMul(0, "%rdi", 32, "%rsp") ++ storeR8Off(96, "%rsp") ++
    // Z3 = ((Y + Z)^2 - gamma - delta) / 2 -> 64(%rdi)
    inlineFeSqr(128, "%rsp") ++ subMemR8(32, "%rsp") ++ subMemR8(0, "%rsp") ++ div2R8 ++
    storeR8Off(64, "%rdi") ++
    // M = (3/2) * (X - delta) * (X + delta) -> 64(%rsp)
    inlineFeMul(64, "%rsp", 160, "%rsp") ++ storeR8Off(64, "%rsp") ++
    dblR8 ++ addMemR8(64, "%rsp") ++ div2R8 ++ storeR8Off(64, "%rsp") ++
    // gamma2 = gamma^2 -> 128(%rsp)
    inlineFeSqr(32, "%rsp") ++ storeR8Off(128, "%rsp") ++
    // X3 = M^2 - 2*beta -> 0(%rdi), and beta - X3 -> 160(%rsp) directly from %r8..%r11
    inlineFeSqr(64, "%rsp") ++ subMemR8(96, "%rsp") ++ subMemR8(96, "%rsp") ++
    storeR8Off(0, "%rdi") ++
    "mov 96(%rsp), %r12; mov 104(%rsp), %r13; mov 112(%rsp), %r14; mov 120(%rsp), %r15\n" ++
    "sub %r8, %r12; sbb %r9, %r13; sbb %r10, %r14; sbb %r11, %r15\n" ++
    "sbb %rcx, %rcx\n" ++
    "mov $0xffffffff, %eax; and %rcx, %rax\n" ++
    "movabs $0xffffffff00000001, %rdx; and %rcx, %rdx\n" ++
    "add %rcx, %r12; adc %rax, %r13; adc $0, %r14; adc %rdx, %r15\n" ++
    "mov %r12, 160(%rsp); mov %r13, 168(%rsp); mov %r14, 176(%rsp); mov %r15, 184(%rsp)\n" ++
    // Y3 = M*(beta - X3) - gamma^2 -> 32(%rdi)
    inlineFeMul(64, "%rsp", 160, "%rsp") ++ subMemR8(128, "%rsp") ++
    storeR8Off(32, "%rdi") ++
    "add $200, %rsp\n" ++
    "ret\n" ++
    "9:\n" ++
    "xor %eax, %eax\n" ++
    "mov %rax, 64(%rdi); mov %rax, 72(%rdi); mov %rax, 80(%rdi); mov %rax, 88(%rdi)\n" ++
    "ret\n" ++

    // =========================================================================
    // jac_add_mixed_pt: (%rdi) += ±(%rsi) (7M + 4S, madd-2007-bl, zero-stall schedule)
    // Inputs: %rdi = *Jac, %rsi = *const Aff, %edx = negate_y (0 or 1).
    // Preserves %rdi, %rbp, %rsp.
    // Stack (264 B):
    //   0=z1z1, 32=H, 64=r, 96=HH, 128=qy/I/2Y1J, 160=Z1*Z1Z1/J,
    //   192=V/V-X3, 224=Z1+H/2Y1, 256=q_ptr.
    // =========================================================================
    ".p2align 4\n" ++
    L ++ "jac_add_mixed_pt:\n" ++
    "mov 64(%rdi), %rax; or 72(%rdi), %rax; or 80(%rdi), %rax; or 88(%rdi), %rax\n" ++
    "jz 11f\n" ++
    "sub $264, %rsp\n" ++
    "mov %rsi, 256(%rsp)\n" ++
    // Load q.y (negate mod p if %edx != 0) -> 128(%rsp)
    loadR8Off(32, "%rsi") ++
    "test %edx, %edx\n" ++
    "jz 10f\n" ++
    negR8 ++
    "10:\n" ++
    storeR8Off(128, "%rsp") ++
    // z1z1 = Z1^2 -> 0(%rsp)
    inlineFeSqr(64, "%rdi") ++ storeR8Off(0, "%rsp") ++
    // Z1 * z1z1 -> 160(%rsp)
    inlineFeMul(64, "%rdi", 0, "%rsp") ++ storeR8Off(160, "%rsp") ++
    // U2 = q.x * z1z1; H = U2 - X1 -> 32(%rsp)
    "mov 256(%rsp), %rsi\n" ++
    inlineFeMul(0, "%rsi", 0, "%rsp") ++ subMemR8(0, "%rdi") ++ storeR8Off(32, "%rsp") ++
    // S2 = qy_eff * Z1 * z1z1; s_diff = S2 - Y1 -> 64(%rsp)
    inlineFeMul(128, "%rsp", 160, "%rsp") ++ subMemR8(32, "%rdi") ++ storeR8Off(64, "%rsp") ++
    // Check H == 0
    "mov 32(%rsp), %rax; or 40(%rsp), %rax; or 48(%rsp), %rax; or 56(%rsp), %rax\n" ++
    "jz 12f\n" ++
    // HH = H^2 -> 96(%rsp); I = 4*HH -> 128(%rsp)
    inlineFeSqr(32, "%rsp") ++ storeR8Off(96, "%rsp") ++
    dblR8 ++ dblR8 ++ storeR8Off(128, "%rsp") ++
    // r = 2 * s_diff -> 64(%rsp) (scheduled between I store and I load)
    loadR8Off(64, "%rsp") ++ dblR8 ++ storeR8Off(64, "%rsp") ++
    // Z1 + H -> 224(%rsp) (scheduled early to avoid stall before (Z1+H)^2)
    loadR8Off(64, "%rdi") ++ addMemR8(32, "%rsp") ++ storeR8Off(224, "%rsp") ++
    // J = H * I -> 160(%rsp)
    inlineFeMul(32, "%rsp", 128, "%rsp") ++ storeR8Off(160, "%rsp") ++
    // V = X1 * I -> 192(%rsp)
    inlineFeMul(0, "%rdi", 128, "%rsp") ++ storeR8Off(192, "%rsp") ++
    // Z3 = (Z1 + H)^2 - z1z1 - HH -> 64(%rdi)
    inlineFeSqr(224, "%rsp") ++ subMemR8(0, "%rsp") ++ subMemR8(96, "%rsp") ++
    storeR8Off(64, "%rdi") ++
    // 2 * Y1 -> 224(%rsp) (scheduled early before 2*Y1*J)
    loadR8Off(32, "%rdi") ++ dblR8 ++ storeR8Off(224, "%rsp") ++
    // X3 = r^2 - J - 2*V -> 0(%rdi), and V - X3 -> 192(%rsp) directly from %r8..%r11
    inlineFeSqr(64, "%rsp") ++ subMemR8(160, "%rsp") ++ subMemR8(192, "%rsp") ++ subMemR8(192, "%rsp") ++
    storeR8Off(0, "%rdi") ++
    "mov 192(%rsp), %r12; mov 200(%rsp), %r13; mov 208(%rsp), %r14; mov 216(%rsp), %r15\n" ++
    "sub %r8, %r12; sbb %r9, %r13; sbb %r10, %r14; sbb %r11, %r15\n" ++
    "sbb %rcx, %rcx\n" ++
    "mov $0xffffffff, %eax; and %rcx, %rax\n" ++
    "movabs $0xffffffff00000001, %rdx; and %rcx, %rdx\n" ++
    "add %rcx, %r12; adc %rax, %r13; adc $0, %r14; adc %rdx, %r15\n" ++
    "mov %r12, 192(%rsp); mov %r13, 200(%rsp); mov %r14, 208(%rsp); mov %r15, 216(%rsp)\n" ++
    // 2 * Y1 * J -> 128(%rsp)
    inlineFeMul(224, "%rsp", 160, "%rsp") ++ storeR8Off(128, "%rsp") ++
    // Y3 = r * (V - X3) - 2*Y1*J -> 32(%rdi)
    inlineFeMul(64, "%rsp", 192, "%rsp") ++ subMemR8(128, "%rsp") ++
    storeR8Off(32, "%rdi") ++
    "add $264, %rsp\n" ++
    "ret\n" ++
    // Degenerate: p is infinity -> copy q (with optional negate_y) and Z = R_P.
    "11:\n" ++
    loadR8Off(0, "%rsi") ++ storeR8Off(0, "%rdi") ++
    loadR8Off(32, "%rsi") ++
    "test %edx, %edx\n" ++
    "jz 13f\n" ++
    negR8 ++
    "13:\n" ++
    storeR8Off(32, "%rdi") ++
    "mov $1, %eax; mov %rax, 64(%rdi)\n" ++
    "movabs $0xffffffff00000000, %rax; mov %rax, 72(%rdi)\n" ++
    "mov $-1, %rax; mov %rax, 80(%rdi)\n" ++
    "mov $0x00000000fffffffe, %eax; mov %rax, 88(%rdi)\n" ++
    "ret\n" ++
    // Degenerate: H == 0 -> double if s_diff == 0 else infinity.
    "12:\n" ++
    "mov 64(%rsp), %rax; or 72(%rsp), %rax; or 80(%rsp), %rax; or 88(%rsp), %rax\n" ++
    "jz 14f\n" ++
    "xor %eax, %eax\n" ++
    "mov %rax, 64(%rdi); mov %rax, 72(%rdi); mov %rax, 80(%rdi); mov %rax, 88(%rdi)\n" ++
    "add $264, %rsp\n" ++
    "ret\n" ++
    "14:\n" ++
    "add $264, %rsp\n" ++
    "jmp " ++ L ++ "jac_double_pt\n" ++

    // =========================================================================
    // voltaire_p256_build_coz(p=%rdi, table=%rsi, z_ratios=%rdx, global_z=%rcx, len=%r8) -> u8
    // Builds Co-Z odd multiples [1, 3, ..., 2*len-1]*p in Montgomery domain.
    // Returns 1 on success, 0 if 2*p is infinity.
    // =========================================================================
    asmEntry("voltaire_p256_build_coz") ++
    "push %rbp; push %rbx; push %r12; push %r13; push %r14; push %r15\n" ++
    // Stack (392 B):
    //   0..96: p2 (Jac: X=0, Y=32, Z=64)
    //   96..160: cur (Aff: X=96, Y=128)
    //   160..224: step (Aff: X=160, Y=192)
    //   224=h, 256=r, 288=hh, 320=hhh, 352=v/z2
    //   384=table_ptr, 392=z_ratios_ptr, 400=global_z_ptr, 408=p_ptr, 416=len
    "sub $424, %rsp\n" ++
    "mov %rdi, 408(%rsp)\n" ++
    "mov %rsi, 384(%rsp)\n" ++
    "mov %rdx, 392(%rsp)\n" ++
    "mov %rcx, 400(%rsp)\n" ++
    "mov %r8, 416(%rsp)\n" ++
    // Init p2 = Jac.fromAff(p) at 0(%rsp) and double it.
    loadR8Off(0, "%rdi") ++ storeR8Off(0, "%rsp") ++
    loadR8Off(32, "%rdi") ++ storeR8Off(32, "%rsp") ++
    "mov $1, %eax; mov %rax, 64(%rsp)\n" ++
    "movabs $0xffffffff00000000, %rax; mov %rax, 72(%rsp)\n" ++
    "mov $-1, %rax; mov %rax, 80(%rsp)\n" ++
    "mov $0x00000000fffffffe, %eax; mov %rax, 88(%rsp)\n" ++
    "mov %rsp, %rdi\n" ++
    "call " ++ L ++ "jac_double_pt\n" ++
    "mov 64(%rsp), %rax; or 72(%rsp), %rax; or 80(%rsp), %rax; or 88(%rsp), %rax\n" ++
    "jz 29f\n" ++
    // z2 = p2.z^2 -> 352(%rsp); z3 = z2 * p2.z -> 288(%rsp)
    inlineFeSqr(64, "%rsp") ++ storeR8Off(352, "%rsp") ++
    inlineFeMul(352, "%rsp", 64, "%rsp") ++ storeR8Off(288, "%rsp") ++
    // cur.x = p.x * z2 -> 96(%rsp) & table[0].x; cur.y = p.y * z3 -> 128(%rsp) & table[0].y
    "mov 408(%rsp), %rsi\n" ++
    inlineFeMul(0, "%rsi", 352, "%rsp") ++ storeR8Off(96, "%rsp") ++
    "mov 384(%rsp), %rdi\n" ++ storeR8Off(0, "%rdi") ++
    "mov 408(%rsp), %rsi\n" ++
    inlineFeMul(32, "%rsi", 288, "%rsp") ++ storeR8Off(128, "%rsp") ++
    "mov 384(%rsp), %rdi\n" ++ storeR8Off(32, "%rdi") ++
    // step = (p2.x, p2.y) -> 160(%rsp), 192(%rsp)
    loadR8Off(0, "%rsp") ++ storeR8Off(160, "%rsp") ++
    loadR8Off(32, "%rsp") ++ storeR8Off(192, "%rsp") ++
    // global_z = p2.z -> 0(%rsp) (reuse 0..32 for global_z!)
    loadR8Off(64, "%rsp") ++ storeR8Off(0, "%rsp") ++
    // Loop i = 1..len in %rbp
    "mov $1, %rbp\n" ++
    "cmp 416(%rsp), %rbp\n" ++
    "jae 28f\n" ++
    ".p2align 4\n" ++
    "21:\n" ++
    // h = step.x - cur.x -> 224(%rsp) & z_ratios[i]
    loadR8Off(160, "%rsp") ++ subMemR8(96, "%rsp") ++ storeR8Off(224, "%rsp") ++
    "mov %rbp, %rax; shl $5, %rax; add 392(%rsp), %rax\n" ++ storeR8Off(0, "%rax") ++
    // r = step.y - cur.y -> 256(%rsp)
    loadR8Off(192, "%rsp") ++ subMemR8(128, "%rsp") ++ storeR8Off(256, "%rsp") ++
    // hh = h^2 -> 288(%rsp)
    inlineFeSqr(224, "%rsp") ++ storeR8Off(288, "%rsp") ++
    // global_z = global_z * h -> 0(%rsp)
    inlineFeMul(0, "%rsp", 224, "%rsp") ++ storeR8Off(0, "%rsp") ++
    // hhh = h * hh -> 320(%rsp)
    inlineFeMul(224, "%rsp", 288, "%rsp") ++ storeR8Off(320, "%rsp") ++
    // v = cur.x * hh -> 352(%rsp)
    inlineFeMul(96, "%rsp", 288, "%rsp") ++ storeR8Off(352, "%rsp") ++
    // step.x = step.x * hh -> 160(%rsp); step.y = step.y * hhh -> 192(%rsp)
    inlineFeMul(160, "%rsp", 288, "%rsp") ++ storeR8Off(160, "%rsp") ++
    inlineFeMul(192, "%rsp", 320, "%rsp") ++ storeR8Off(192, "%rsp") ++
    // x3 = r^2 - hhh - 2*v -> 96(%rsp) & table[i].x, and v - x3 -> 352(%rsp)
    inlineFeSqr(256, "%rsp") ++ subMemR8(320, "%rsp") ++ subMemR8(352, "%rsp") ++ subMemR8(352, "%rsp") ++
    storeR8Off(96, "%rsp") ++
    "mov %rbp, %rax; shl $6, %rax; add 384(%rsp), %rax\n" ++ storeR8Off(0, "%rax") ++
    "mov 352(%rsp), %r12; mov 360(%rsp), %r13; mov 368(%rsp), %r14; mov 376(%rsp), %r15\n" ++
    "sub %r8, %r12; sbb %r9, %r13; sbb %r10, %r14; sbb %r11, %r15\n" ++
    "sbb %rcx, %rcx\n" ++
    "mov $0xffffffff, %eax; and %rcx, %rax\n" ++
    "movabs $0xffffffff00000001, %rdx; and %rcx, %rdx\n" ++
    "add %rcx, %r12; adc %rax, %r13; adc $0, %r14; adc %rdx, %r15\n" ++
    "mov %r12, 352(%rsp); mov %r13, 360(%rsp); mov %r14, 368(%rsp); mov %r15, 376(%rsp)\n" ++
    // cur.y * hhh -> 224(%rsp)
    inlineFeMul(128, "%rsp", 320, "%rsp") ++ storeR8Off(224, "%rsp") ++
    // y3 = r*(v - x3) - cur.y*hhh -> 128(%rsp) & table[i].y
    inlineFeMul(256, "%rsp", 352, "%rsp") ++ subMemR8(224, "%rsp") ++
    storeR8Off(128, "%rsp") ++
    "mov %rbp, %rax; shl $6, %rax; add 384(%rsp), %rax\n" ++ storeR8Off(32, "%rax") ++
    "inc %rbp\n" ++
    "cmp 416(%rsp), %rbp\n" ++
    "jb 21b\n" ++
    "28:\n" ++
    "mov 400(%rsp), %rax\n" ++
    loadR8Off(0, "%rsp") ++ storeR8Off(0, "%rax") ++
    "mov $1, %eax\n" ++
    "add $424, %rsp\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n" ++
    "29:\n" ++
    "xor %eax, %eax\n" ++
    "add $424, %rsp\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n" ++

    // =========================================================================
    // voltaire_p256_norm_coz(table=%rdi, z_ratios=%rsi, z_inv=%rdx, len=%rcx)
    // Normalizes table[len-1..0] in-place using acc_z_inv and z_ratios[i+1].
    // =========================================================================
    asmEntry("voltaire_p256_norm_coz") ++
    "push %rbp; push %rbx; push %r12; push %r13; push %r14; push %r15\n" ++
    // Stack (136 B): 0=acc_z_inv, 32=az2, 64=az3, 96=table, 104=z_ratios, 112=cur_pt
    "sub $136, %rsp\n" ++
    "mov %rdi, 96(%rsp)\n" ++
    "mov %rsi, 104(%rsp)\n" ++
    loadR8Off(0, "%rdx") ++ storeR8Off(0, "%rsp") ++
    "mov %rcx, %rbp\n" ++
    "test %rbp, %rbp\n" ++
    "jz 32f\n" ++
    "dec %rbp\n" ++
    ".p2align 4\n" ++
    "31:\n" ++
    // pt = &table[rbp] -> %rdi (preserved through inlineFeSqr/inlineFeMul!)
    "mov %rbp, %rdi; shl $6, %rdi; add 96(%rsp), %rdi\n" ++
    inlineFeSqr(0, "%rsp") ++ storeR8Off(32, "%rsp") ++
    inlineFeMul(32, "%rsp", 0, "%rsp") ++ storeR8Off(64, "%rsp") ++
    inlineFeMul(0, "%rdi", 32, "%rsp") ++ storeR8Off(0, "%rdi") ++
    inlineFeMul(32, "%rdi", 64, "%rsp") ++ storeR8Off(32, "%rdi") ++
    "test %rbp, %rbp\n" ++
    "jz 32f\n" ++
    // acc_z_inv = acc_z_inv * z_ratios[rbp]
    "mov %rbp, %rsi; shl $5, %rsi; add 104(%rsp), %rsi\n" ++
    inlineFeMul(0, "%rsp", 0, "%rsi") ++ storeR8Off(0, "%rsp") ++
    "dec %rbp\n" ++
    "jmp 31b\n" ++
    "32:\n" ++
    "add $136, %rsp\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n" ++

    // =========================================================================
    // voltaire_p256_shamir_loop(acc=%rdi, g_tbl=%rsi, q_tbl=%rdx, wg=%rcx, wq=%r8, max_len=%r9)
    // =========================================================================
    asmEntry("voltaire_p256_shamir_loop") ++
    "push %rbp; push %rbx; push %r12; push %r13; push %r14; push %r15\n" ++
    "sub $40, %rsp\n" ++
    "mov %rsi, 0(%rsp)\n" ++
    "mov %rdx, 8(%rsp)\n" ++
    "mov %rcx, 16(%rsp)\n" ++
    "mov %r8, 24(%rsp)\n" ++
    "mov %r9, %rbp\n" ++
    "test %rbp, %rbp\n" ++
    "jz 4f\n" ++
    ".p2align 4\n" ++
    "1:\n" ++
    "dec %rbp\n" ++
    // Double if acc.z != 0
    "mov 64(%rdi), %rax; or 72(%rdi), %rax; or 80(%rdi), %rax; or 88(%rdi), %rax\n" ++
    "jz 2f\n" ++
    "call " ++ L ++ "jac_double_pt\n" ++
    "2:\n" ++
    // G wNAF digit
    "mov 16(%rsp), %rax\n" ++
    "movswl (%rax, %rbp, 2), %eax\n" ++
    "test %eax, %eax\n" ++
    "jz 3f\n" ++
    "mov %eax, %edx\n" ++
    "sar $31, %edx\n" ++
    "xor %edx, %eax\n" ++
    "sub %edx, %eax\n" ++
    "shr $1, %eax\n" ++
    "shl $6, %rax\n" ++
    "add 0(%rsp), %rax\n" ++
    "mov %rax, %rsi\n" ++
    "and $1, %edx\n" ++
    "call " ++ L ++ "jac_add_mixed_pt\n" ++
    "3:\n" ++
    // Q wNAF digit
    "mov 24(%rsp), %rax\n" ++
    "movswl (%rax, %rbp, 2), %eax\n" ++
    "test %eax, %eax\n" ++
    "jz 5f\n" ++
    "mov %eax, %edx\n" ++
    "sar $31, %edx\n" ++
    "xor %edx, %eax\n" ++
    "sub %edx, %eax\n" ++
    "shr $1, %eax\n" ++
    "shl $6, %rax\n" ++
    "add 8(%rsp), %rax\n" ++
    "mov %rax, %rsi\n" ++
    "and $1, %edx\n" ++
    "call " ++ L ++ "jac_add_mixed_pt\n" ++
    "5:\n" ++
    "test %rbp, %rbp\n" ++
    "jnz 1b\n" ++
    "4:\n" ++
    "add $40, %rsp\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n";

comptime {
    if (enabled) {
        asm (p256_kernels_asm);
    }
}

extern fn voltaire_p256_build_coz(
    p: *const Aff,
    table: [*]Aff,
    z_ratios: [*]Limbs,
    global_z: *Limbs,
    len: usize,
) callconv(.c) u8;

extern fn voltaire_p256_norm_coz(
    table: [*]Aff,
    z_ratios: [*]const Limbs,
    z_inv: *const Limbs,
    len: usize,
) callconv(.c) void;

extern fn voltaire_p256_shamir_loop(
    acc: *Jac,
    g_table: [*]const Aff,
    q_table: [*]const Aff,
    wg: [*]const i16,
    wq: [*]const i16,
    max_len: usize,
) callconv(.c) void;

pub inline fn buildCoZ(p: *const Aff, table: [*]Aff, z_ratios: [*]Limbs, global_z: *Limbs, len: usize) bool {
    return voltaire_p256_build_coz(p, table, z_ratios, global_z, len) != 0;
}

pub inline fn normCoZ(table: [*]Aff, z_ratios: [*]const Limbs, z_inv: *const Limbs, len: usize) void {
    voltaire_p256_norm_coz(table, z_ratios, z_inv, len);
}

pub inline fn shamirLoop(
    acc: *Jac,
    g_table: [*]const Aff,
    q_table: [*]const Aff,
    wg: [*]const i16,
    wq: [*]const i16,
    max_len: usize,
) void {
    voltaire_p256_shamir_loop(acc, g_table, q_table, wg, wq, max_len);
}
