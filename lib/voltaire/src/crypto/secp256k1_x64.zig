//! x86_64 ADX+BMI2 kernels for secp256k1 field arithmetic and GLV scalar multiplication.
//!
//! All assembly assumes SysV AMD64 ABI (`%rdi, %rsi, %rdx, %rcx, %r8, %r9`),
//! little-endian `[4]u64` limbs in `[0, p)`, and hardware `adx` + `bmi2`.
//! Comptime-gated behind `enabled` so portable/ARM64/WASM targets emit no assembly.
//!
//! Variable-time public-input EVM precompile verifier (ECRECOVER). Do NOT use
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

const is_macos = builtin.os.tag == .macos;
const L = if (is_macos) "L_voltaire_s256_" else ".L_voltaire_s256_";

fn asmEntry(comptime name: []const u8) []const u8 {
    return if (is_macos)
        ".globl _" ++ name ++ "\n.private_extern _" ++ name ++ "\n.p2align 4\n_" ++ name ++ ":\n"
    else
        ".globl " ++ name ++ "\n.hidden " ++ name ++ "\n.type " ++ name ++ ", @function\n.p2align 4\n" ++ name ++ ":\n";
}

// Keep all internal labels assembly-local so object/shared-library symbol tables stay clean.
const adx_kernels_asm =
    // Internal helper: multiplies 4-limb values at (%rsi) and (%rcx), leaving canonical
    // [0, p) result in %r8..%r11. Clobbers %rax, %rbx, %rcx, %rdx, %rsi, %r8..%r15. Preserves %rdi, %rbp.
    L ++ "fe_mul_core:\n" ++
    "mov 0(%rsi), %rdx\n" ++
    "mulx 0(%rcx), %r8, %r9\n" ++
    "mulx 8(%rcx), %rax, %r10\n" ++
    "add %rax, %r9\n" ++
    "mulx 16(%rcx), %rax, %r11\n" ++
    "adc %rax, %r10\n" ++
    "mulx 24(%rcx), %rax, %r12\n" ++
    "adc %rax, %r11\n" ++
    "adc $0, %r12\n" ++
    "xor %r15d, %r15d\n" ++
    "mov 8(%rsi), %rdx\n" ++
    "mulx 0(%rcx), %rax, %rbx; adcx %rax, %r9;  adox %rbx, %r10\n" ++
    "mulx 8(%rcx), %rax, %rbx; adcx %rax, %r10; adox %rbx, %r11\n" ++
    "mulx 16(%rcx), %rax, %rbx; adcx %rax, %r11; adox %rbx, %r12\n" ++
    "mulx 24(%rcx), %rax, %r13; adcx %rax, %r12; adox %r15, %r13; adcx %r15, %r13\n" ++
    "xor %r15d, %r15d\n" ++
    "mov 16(%rsi), %rdx\n" ++
    "mulx 0(%rcx), %rax, %rbx; adcx %rax, %r10; adox %rbx, %r11\n" ++
    "mulx 8(%rcx), %rax, %rbx; adcx %rax, %r11; adox %rbx, %r12\n" ++
    "mulx 16(%rcx), %rax, %rbx; adcx %rax, %r12; adox %rbx, %r13\n" ++
    "mulx 24(%rcx), %rax, %r14; adcx %rax, %r13; adox %r15, %r14; adcx %r15, %r14\n" ++
    "xor %r15d, %r15d\n" ++
    "mov 24(%rsi), %rdx\n" ++
    "mulx 0(%rcx), %rax, %rbx; adcx %rax, %r11; adox %rbx, %r12\n" ++
    "mulx 8(%rcx), %rax, %rbx; adcx %rax, %r12; adox %rbx, %r13\n" ++
    "mulx 16(%rcx), %rax, %rbx; adcx %rax, %r13; adox %rbx, %r14\n" ++
    "mulx 24(%rcx), %rax, %r15; mov $0, %ecx; adcx %rax, %r14; adox %rcx, %r15; adcx %rcx, %r15\n" ++
    // Solinas fold 512->256 mod p = 2^256 - 0x1000003D1. Only canonicalize the ~2^-64 tail where top limb == all 1s.
    L ++ "fe_reduce_fast:\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "xor %ecx, %ecx\n" ++
    "mulx %r12, %rax, %rbx; adcx %rax, %r8;  adox %rbx, %r9\n" ++
    "mulx %r13, %rax, %rbx; adcx %rax, %r9;  adox %rbx, %r10\n" ++
    "mulx %r14, %rax, %rbx; adcx %rax, %r10; adox %rbx, %r11\n" ++
    "mulx %r15, %rax, %rbx; adcx %rax, %r11; adox %rcx, %rbx; adcx %rcx, %rbx\n" ++
    "mulx %rbx, %rax, %rcx\n" ++
    "add %rax, %r8; adc %rcx, %r9; adc $0, %r10; adc $0, %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax\n" ++
    "add %rax, %r8; adc $0, %r9; adc $0, %r10; adc $0, %r11\n" ++
    "cmp $-1, %r11\n" ++
    "je 1f\n" ++
    "ret\n" ++
    "1:\n" ++
    "mov %r8, %rax; mov %r9, %rbx; mov %r10, %rcx; mov %r11, %r12\n" ++
    "add %rdx, %rax; adc $0, %rbx; adc $0, %rcx; adc $0, %r12\n" ++
    "cmovc %rax, %r8; cmovc %rbx, %r9; cmovc %rcx, %r10; cmovc %r12, %r11\n" ++
    "ret\n" ++

    // Internal helper: squares (%rsi) -> %r8..%r11. Preserves %rdi, %rbp.
    L ++ "fe_sqr_core:\n" ++
    "mov 0(%rsi), %rdx\n" ++
    "mulx 8(%rsi), %r9, %r10\n" ++
    "mulx 16(%rsi), %rax, %r11; add %rax, %r10\n" ++
    "mulx 24(%rsi), %rax, %r12; adc %rax, %r11; adc $0, %r12\n" ++
    "xor %ecx, %ecx\n" ++
    "mov 8(%rsi), %rdx\n" ++
    "mulx 16(%rsi), %rax, %rbx; adcx %rax, %r11; adox %rbx, %r12\n" ++
    "mulx 24(%rsi), %rax, %r13; adcx %rax, %r12; adox %rcx, %r13; adcx %rcx, %r13\n" ++
    "mov 16(%rsi), %rdx\n" ++
    "mulx 24(%rsi), %rax, %r14; add %rax, %r13; adc $0, %r14\n" ++
    "xor %r15d, %r15d\n" ++
    "add %r9, %r9; adc %r10, %r10; adc %r11, %r11; adc %r12, %r12\n" ++
    "adc %r13, %r13; adc %r14, %r14; adc $0, %r15\n" ++
    "mov 0(%rsi), %rdx; mulx %rdx, %r8, %rax; add %rax, %r9\n" ++
    "mov 8(%rsi), %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r10; adc %rbx, %r11\n" ++
    "mov 16(%rsi), %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r12; adc %rbx, %r13\n" ++
    "mov 24(%rsi), %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r14; adc %rbx, %r15\n" ++
    "jmp " ++ L ++ "fe_reduce_fast\n" ++

    // Register-resident single square (%r8..%r11 -> %r8..%r11). Avoids caller spill + store-forwarding latency.
    L ++ "fe_sqr_reg:\n" ++
    "sub $40, %rsp\n" ++
    "mov %r8, 0(%rsp); mov %r9, 8(%rsp); mov %r10, 16(%rsp); mov %r11, 24(%rsp)\n" ++
    "mov %r8, %rdx\n" ++
    "mulx %r9, %rbx, %rcx\n" ++
    "mulx %r10, %rax, %r13; add %rax, %rcx\n" ++
    "mulx %r11, %rax, %r12; adc %rax, %r13; adc $0, %r12\n" ++
    "xor %r15d, %r15d\n" ++
    "mov %r9, %rdx\n" ++
    "mulx %r10, %rax, %r14; adcx %rax, %r13; adox %r14, %r12\n" ++
    "mulx %r11, %rax, %r14; adcx %rax, %r12; adox %r15, %r14; adcx %r15, %r14\n" ++
    "mov %r10, %rdx\n" ++
    "mulx %r11, %rax, %rdx; add %rax, %r14; adc $0, %rdx\n" ++
    "add %rbx, %rbx; adc %rcx, %rcx; adc %r13, %r13; adc %r12, %r12\n" ++
    "adc %r14, %r14; adc %rdx, %rdx; adc $0, %r15\n" ++
    "mov %rbx, %r9; mov %rcx, %r10; mov %r13, %r11; mov %r14, %r13; mov %rdx, %r14\n" ++
    "mov 0(%rsp), %rdx; mulx %rdx, %r8, %rax; add %rax, %r9\n" ++
    "mov 8(%rsp), %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r10; adc %rbx, %r11\n" ++
    "mov 16(%rsp), %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r12; adc %rbx, %r13\n" ++
    "mov 24(%rsp), %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r14; adc %rbx, %r15\n" ++
    "add $40, %rsp\n" ++
    "jmp " ++ L ++ "fe_reduce_fast\n" ++

    // Repeated squaring (%r8..%r11 inout, %rsi = count >= 1). Keeps intermediate carries folded in [0, 2^256)
    // and reduces into [0, p) once on exit. Preserves %rdi, %rbp.
    L ++ "fe_sqr_n_core:\n" ++
    "push %rbp\n" ++
    "sub $32, %rsp\n" ++
    "mov %rsi, %rbp\n" ++
    "2:\n" ++
    "mov %r8, 0(%rsp); mov %r9, 8(%rsp); mov %r10, 16(%rsp); mov %r11, 24(%rsp)\n" ++
    "mov %r8, %rdx\n" ++
    "mulx %r9, %rbx, %rcx\n" ++
    "mulx %r10, %rax, %r13; add %rax, %rcx\n" ++
    "mulx %r11, %rax, %r12; adc %rax, %r13; adc $0, %r12\n" ++
    "xor %r15d, %r15d\n" ++
    "mov %r9, %rdx\n" ++
    "mulx %r10, %rax, %r14; adcx %rax, %r13; adox %r14, %r12\n" ++
    "mulx %r11, %rax, %r14; adcx %rax, %r12; adox %r15, %r14; adcx %r15, %r14\n" ++
    "mov %r10, %rdx\n" ++
    "mulx %r11, %rax, %rsi; add %rax, %r14; adc $0, %rsi\n" ++
    "add %rbx, %rbx; adc %rcx, %rcx; adc %r13, %r13; adc %r12, %r12\n" ++
    "adc %r14, %r14; adc %rsi, %rsi; adc $0, %r15\n" ++
    "mov %rbx, %r9; mov %rcx, %r10; mov %r13, %r11; mov %r14, %r13; mov %rsi, %r14\n" ++
    "mov 0(%rsp), %rdx; mulx %rdx, %r8, %rax; add %rax, %r9\n" ++
    "mov 8(%rsp), %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r10; adc %rbx, %r11\n" ++
    "mov 16(%rsp), %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r12; adc %rbx, %r13\n" ++
    "mov 24(%rsp), %rdx; mulx %rdx, %rax, %rbx; adc %rax, %r14; adc %rbx, %r15\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "xor %ecx, %ecx\n" ++
    "mulx %r12, %rax, %rbx; adcx %rax, %r8; adox %rbx, %r9\n" ++
    "mulx %r13, %rax, %rbx; adcx %rax, %r9; adox %rbx, %r10\n" ++
    "mulx %r14, %rax, %rbx; adcx %rax, %r10; adox %rbx, %r11\n" ++
    "mulx %r15, %rax, %rbx; adcx %rax, %r11; adox %rcx, %rbx; adcx %rcx, %rbx\n" ++
    "mulx %rbx, %rax, %rcx\n" ++
    "add %rax, %r8; adc %rcx, %r9; adc $0, %r10; adc $0, %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax\n" ++
    "add %rax, %r8; adc $0, %r9; adc $0, %r10; adc $0, %r11\n" ++
    "dec %rbp\n" ++
    "jnz 2b\n" ++
    "cmp $-1, %r11\n" ++
    "je 3f\n" ++
    "add $32, %rsp\n" ++
    "pop %rbp\n" ++
    "ret\n" ++
    "3:\n" ++
    "mov %r8, %rax; mov %r9, %rbx; mov %r10, %rcx; mov %r11, %r12\n" ++
    "add %rdx, %rax; adc $0, %rbx; adc $0, %rcx; adc $0, %r12\n" ++
    "cmovc %rax, %r8; cmovc %rbx, %r9; cmovc %rcx, %r10; cmovc %r12, %r11\n" ++
    "add $32, %rsp\n" ++
    "pop %rbp\n" ++
    "ret\n" ++

    // Copies 4 limbs from (%rax) to (%r12), negating mod p when %rdx < 0.
    L ++ "load_maybe_neg:\n" ++
    "mov 0(%rax), %r8; mov 8(%rax), %r9; mov 16(%rax), %r10; mov 24(%rax), %r11\n" ++
    "test %rdx, %rdx\n" ++
    "jns 4f\n" ++
    "mov %r8, %rsi; or %r9, %rsi; or %r10, %rsi; or %r11, %rsi\n" ++
    "jz 4f\n" ++
    "movabs $0xFFFFFFFEFFFFFC2F, %rax\n" ++
    "sub %r8, %rax; mov %rax, 0(%r12)\n" ++
    "mov $-1, %rsi\n" ++
    "mov %rsi, %rax; sbb %r9, %rax; mov %rax, 8(%r12)\n" ++
    "mov %rsi, %rax; sbb %r10, %rax; mov %rax, 16(%r12)\n" ++
    "sbb %r11, %rsi; mov %rsi, 24(%r12)\n" ++
    "ret\n" ++
    "4:\n" ++
    "mov %r8, 0(%r12); mov %r9, 8(%r12); mov %r10, 16(%r12); mov %r11, 24(%r12)\n" ++
    "ret\n" ++

    // Scheduled Jacobian point doubling (%rdi = pt: *[3][4]u64) using 3M + 4S.
    // Interleaves yy/xx/t/Z' stores before dependent squarings to hide store-to-load forwarding latency.
    L ++ "ec_double_pt:\n" ++
    "mov 64(%rdi), %rax; or 72(%rdi), %rax; or 80(%rdi), %rax; or 88(%rdi), %rax\n" ++
    "jz 9f\n" ++
    "mov 32(%rdi), %rax; or 40(%rdi), %rax; or 48(%rdi), %rax; or 56(%rdi), %rax\n" ++
    "jz 9f\n" ++
    "sub $168, %rsp\n" ++
    "lea 32(%rdi), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 32(%rsp); mov %r9, 40(%rsp); mov %r10, 48(%rsp); mov %r11, 56(%rsp)\n" ++
    "mov %rdi, %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "xor %ebx, %ebx\n" ++
    "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
    "add %r8, %r12; adc %r9, %r13; adc %r10, %r14; adc %r11, %r15; adc $0, %rbx\n" ++
    "add %r8, %r12; adc %r9, %r13; adc %r10, %r14; adc %r11, %r15; adc $0, %rbx\n" ++
    "mov %r12, %rdx; and $1, %rdx; neg %rdx\n" ++
    "movabs $0xFFFFFFFEFFFFFC2F, %rax; and %rdx, %rax\n" ++
    "add %rax, %r12; adc %rdx, %r13; adc %rdx, %r14; adc %rdx, %r15; adc $0, %rbx\n" ++
    "shrd $1, %r13, %r12; shrd $1, %r14, %r13; shrd $1, %r15, %r14; shrd $1, %rbx, %r15\n" ++
    "shr $1, %rbx\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "mov %r12, %r8; mov %r13, %r9; mov %r14, %r10; mov %r15, %r11\n" ++
    "add %rdx, %r8; adc $0, %r9; adc $0, %r10; adc $0, %r11; sbb %rax, %rax\n" ++
    "or %rax, %rbx\n" ++
    "cmovz %r12, %r8; cmovz %r13, %r9; cmovz %r14, %r10; cmovz %r15, %r11\n" ++
    "mov %r8, 64(%rsp); mov %r9, 72(%rsp); mov %r10, 80(%rsp); mov %r11, 88(%rsp)\n" ++
    "mov %rdi, %rsi; lea 32(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 96(%rsp); mov %r9, 104(%rsp); mov %r10, 112(%rsp); mov %r11, 120(%rsp)\n" ++
    "add %r8, %r8; adc %r9, %r9; adc %r10, %r10; adc %r11, %r11; sbb %rax, %rax\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
    "add %rdx, %r12; adc $0, %r13; adc $0, %r14; adc $0, %r15; sbb %rbx, %rbx\n" ++
    "or %rax, %rbx\n" ++
    "cmovnz %r12, %r8; cmovnz %r13, %r9; cmovnz %r14, %r10; cmovnz %r15, %r11\n" ++
    "mov %r8, 128(%rsp); mov %r9, 136(%rsp); mov %r10, 144(%rsp); mov %r11, 152(%rsp)\n" ++
    "lea 32(%rdi), %rsi; lea 64(%rdi), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 64(%rdi); mov %r9, 72(%rdi); mov %r10, 80(%rdi); mov %r11, 88(%rdi)\n" ++
    "lea 64(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 128(%rsp), %r8; sbb 136(%rsp), %r9; sbb 144(%rsp), %r10; sbb 152(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 0(%rdi); mov %r9, 8(%rdi); mov %r10, 16(%rdi); mov %r11, 24(%rdi)\n" ++
    "mov 96(%rsp), %r12; mov 104(%rsp), %r13; mov 112(%rsp), %r14; mov 120(%rsp), %r15\n" ++
    "sub %r8, %r12; sbb %r9, %r13; sbb %r10, %r14; sbb %r11, %r15\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r12; sbb $0, %r13; sbb $0, %r14; sbb $0, %r15\n" ++
    "mov %r12, 96(%rsp); mov %r13, 104(%rsp); mov %r14, 112(%rsp); mov %r15, 120(%rsp)\n" ++
    "lea 32(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 32(%rsp); mov %r9, 40(%rsp); mov %r10, 48(%rsp); mov %r11, 56(%rsp)\n" ++
    "lea 64(%rsp), %rsi; lea 96(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 32(%rsp), %r8; sbb 40(%rsp), %r9; sbb 48(%rsp), %r10; sbb 56(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 32(%rdi); mov %r9, 40(%rdi); mov %r10, 48(%rdi); mov %r11, 56(%rdi)\n" ++
    "add $168, %rsp\n" ++
    "ret\n" ++
    "9:\n" ++
    "xor %eax, %eax\n" ++
    "mov %rax, 0(%rdi); mov %rax, 8(%rdi); mov %rax, 16(%rdi); mov %rax, 24(%rdi)\n" ++
    "mov %rax, 32(%rdi); mov %rax, 40(%rdi); mov %rax, 48(%rdi); mov %rax, 56(%rdi)\n" ++
    "mov %rax, 64(%rdi); mov %rax, 72(%rdi); mov %rax, 80(%rdi); mov %rax, 88(%rdi)\n" ++
    "ret\n" ++

    // Mixed addition (%rdi = pt, %rsi = x*, %rdx = y*), 8M + 3S.
    L ++ "ec_add_xy_pt:\n" ++
    "mov 64(%rdi), %rax; or 72(%rdi), %rax; or 80(%rdi), %rax; or 88(%rdi), %rax\n" ++
    "jz 11f\n" ++
    "sub $216, %rsp\n" ++
    "mov %rsi, 192(%rsp); mov %rdx, 200(%rsp)\n" ++
    "lea 64(%rdi), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 0(%rsp); mov %r9, 8(%rsp); mov %r10, 16(%rsp); mov %r11, 24(%rsp)\n" ++
    "mov 200(%rsp), %rsi; lea 64(%rdi), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 160(%rsp); mov %r9, 168(%rsp); mov %r10, 176(%rsp); mov %r11, 184(%rsp)\n" ++
    "mov 192(%rsp), %rsi; mov %rsp, %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 0(%rdi), %r8; sbb 8(%rdi), %r9; sbb 16(%rdi), %r10; sbb 24(%rdi), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 32(%rsp); mov %r9, 40(%rsp); mov %r10, 48(%rsp); mov %r11, 56(%rsp)\n" ++
    "lea 160(%rsp), %rsi; mov %rsp, %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 32(%rdi), %r8; sbb 40(%rdi), %r9; sbb 48(%rdi), %r10; sbb 56(%rdi), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 64(%rsp); mov %r9, 72(%rsp); mov %r10, 80(%rsp); mov %r11, 88(%rsp)\n" ++
    "mov 32(%rsp), %rax; or 40(%rsp), %rax; or 48(%rsp), %rax; or 56(%rsp), %rax\n" ++
    "jz 12f\n" ++
    L ++ "ec_add_scaled_tail:\n" ++
    "lea 32(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 0(%rsp); mov %r9, 8(%rsp); mov %r10, 16(%rsp); mov %r11, 24(%rsp)\n" ++
    "lea 64(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 160(%rsp); mov %r9, 168(%rsp); mov %r10, 176(%rsp); mov %r11, 184(%rsp)\n" ++
    "lea 32(%rsp), %rsi; mov %rsp, %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 96(%rsp); mov %r9, 104(%rsp); mov %r10, 112(%rsp); mov %r11, 120(%rsp)\n" ++
    "lea 64(%rdi), %rsi; lea 32(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 64(%rdi); mov %r9, 72(%rdi); mov %r10, 80(%rdi); mov %r11, 88(%rdi)\n" ++
    "mov %rdi, %rsi; mov %rsp, %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 128(%rsp); mov %r9, 136(%rsp); mov %r10, 144(%rsp); mov %r11, 152(%rsp)\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "add %r8, %r8; adc %r9, %r9; adc %r10, %r10; adc %r11, %r11; sbb %rax, %rax\n" ++
    "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
    "add %rdx, %r12; adc $0, %r13; adc $0, %r14; adc $0, %r15; sbb %rbx, %rbx\n" ++
    "or %rax, %rbx; cmovnz %r12, %r8; cmovnz %r13, %r9; cmovnz %r14, %r10; cmovnz %r15, %r11\n" ++
    "add 96(%rsp), %r8; adc 104(%rsp), %r9; adc 112(%rsp), %r10; adc 120(%rsp), %r11; sbb %rax, %rax\n" ++
    "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
    "add %rdx, %r12; adc $0, %r13; adc $0, %r14; adc $0, %r15; sbb %rbx, %rbx\n" ++
    "or %rax, %rbx; cmovnz %r12, %r8; cmovnz %r13, %r9; cmovnz %r14, %r10; cmovnz %r15, %r11\n" ++
    "mov %r8, 0(%rsp); mov %r9, 8(%rsp); mov %r10, 16(%rsp); mov %r11, 24(%rsp)\n" ++
    "lea 32(%rdi), %rsi; lea 96(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 96(%rsp); mov %r9, 104(%rsp); mov %r10, 112(%rsp); mov %r11, 120(%rsp)\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "mov 160(%rsp), %r8; mov 168(%rsp), %r9; mov 176(%rsp), %r10; mov 184(%rsp), %r11\n" ++
    "sub 0(%rsp), %r8; sbb 8(%rsp), %r9; sbb 16(%rsp), %r10; sbb 24(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 0(%rdi); mov %r9, 8(%rdi); mov %r10, 16(%rdi); mov %r11, 24(%rdi)\n" ++
    "mov 128(%rsp), %r12; mov 136(%rsp), %r13; mov 144(%rsp), %r14; mov 152(%rsp), %r15\n" ++
    "sub %r8, %r12; sbb %r9, %r13; sbb %r10, %r14; sbb %r11, %r15\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r12; sbb $0, %r13; sbb $0, %r14; sbb $0, %r15\n" ++
    "mov %r12, 128(%rsp); mov %r13, 136(%rsp); mov %r14, 144(%rsp); mov %r15, 152(%rsp)\n" ++
    "lea 64(%rsp), %rsi; lea 128(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 96(%rsp), %r8; sbb 104(%rsp), %r9; sbb 112(%rsp), %r10; sbb 120(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 32(%rdi); mov %r9, 40(%rdi); mov %r10, 48(%rdi); mov %r11, 56(%rdi)\n" ++
    "add $216, %rsp\n" ++
    "ret\n" ++
    "11:\n" ++
    "mov 0(%rsi), %rax; mov %rax, 0(%rdi); mov 8(%rsi), %rax; mov %rax, 8(%rdi)\n" ++
    "mov 16(%rsi), %rax; mov %rax, 16(%rdi); mov 24(%rsi), %rax; mov %rax, 24(%rdi)\n" ++
    "mov 0(%rdx), %rax; mov %rax, 32(%rdi); mov 8(%rdx), %rax; mov %rax, 40(%rdi)\n" ++
    "mov 16(%rdx), %rax; mov %rax, 48(%rdi); mov 24(%rdx), %rax; mov %rax, 56(%rdi)\n" ++
    "movq $1, 64(%rdi); xor %eax, %eax; mov %rax, 72(%rdi); mov %rax, 80(%rdi); mov %rax, 88(%rdi)\n" ++
    "ret\n" ++
    "12:\n" ++
    "mov 64(%rsp), %rax; or 72(%rsp), %rax; or 80(%rsp), %rax; or 88(%rsp), %rax\n" ++
    "lea 216(%rsp), %rsp\n" ++
    "jz " ++ L ++ "ec_double_pt\n" ++
    "xor %eax, %eax\n" ++
    "mov %rax, 0(%rdi); mov %rax, 8(%rdi); mov %rax, 16(%rdi); mov %rax, 24(%rdi)\n" ++
    "mov %rax, 32(%rdi); mov %rax, 40(%rdi); mov %rax, 48(%rdi); mov %rax, 56(%rdi)\n" ++
    "mov %rax, 64(%rdi); mov %rax, 72(%rdi); mov %rax, 80(%rdi); mov %rax, 88(%rdi)\n" ++
    "ret\n" ++

    // Mixed addition with common-Z factor (%rdi = pt whose true Z is pt.z * gz, %rsi = x*, %rdx = y*, %rcx = gz*), 9M + 3S.
    L ++ "ec_add_xy_gz_pt:\n" ++
    "sub $216, %rsp\n" ++
    "mov %rsi, 192(%rsp); mov %rdx, 200(%rsp); mov %rcx, 208(%rsp)\n" ++
    "mov 64(%rdi), %rax; or 72(%rdi), %rax; or 80(%rdi), %rax; or 88(%rdi), %rax\n" ++
    "jz 21f\n" ++
    "lea 64(%rdi), %rsi; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 160(%rsp); mov %r9, 168(%rsp); mov %r10, 176(%rsp); mov %r11, 184(%rsp)\n" ++
    "call " ++ L ++ "fe_sqr_reg\n" ++
    "mov %r8, 0(%rsp); mov %r9, 8(%rsp); mov %r10, 16(%rsp); mov %r11, 24(%rsp)\n" ++
    "mov 200(%rsp), %rsi; lea 160(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 160(%rsp); mov %r9, 168(%rsp); mov %r10, 176(%rsp); mov %r11, 184(%rsp)\n" ++
    "mov 192(%rsp), %rsi; mov %rsp, %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 0(%rdi), %r8; sbb 8(%rdi), %r9; sbb 16(%rdi), %r10; sbb 24(%rdi), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 32(%rsp); mov %r9, 40(%rsp); mov %r10, 48(%rsp); mov %r11, 56(%rsp)\n" ++
    "lea 160(%rsp), %rsi; mov %rsp, %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 32(%rdi), %r8; sbb 40(%rdi), %r9; sbb 48(%rdi), %r10; sbb 56(%rdi), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 64(%rsp); mov %r9, 72(%rsp); mov %r10, 80(%rsp); mov %r11, 88(%rsp)\n" ++
    "mov 32(%rsp), %rax; or 40(%rsp), %rax; or 48(%rsp), %rax; or 56(%rsp), %rax\n" ++
    "jz 12b\n" ++
    "jmp " ++ L ++ "ec_add_scaled_tail\n" ++
    "21:\n" ++
    "mov 208(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 0(%rsp); mov %r9, 8(%rsp); mov %r10, 16(%rsp); mov %r11, 24(%rsp)\n" ++
    "mov %rsp, %rsi; mov 208(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 160(%rsp); mov %r9, 168(%rsp); mov %r10, 176(%rsp); mov %r11, 184(%rsp)\n" ++
    "mov 192(%rsp), %rsi; mov %rsp, %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 0(%rdi); mov %r9, 8(%rdi); mov %r10, 16(%rdi); mov %r11, 24(%rdi)\n" ++
    "mov 200(%rsp), %rsi; lea 160(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 32(%rdi); mov %r9, 40(%rdi); mov %r10, 48(%rdi); mov %r11, 56(%rdi)\n" ++
    "movq $1, 64(%rdi); xor %eax, %eax; mov %rax, 72(%rdi); mov %rax, 80(%rdi); mov %rax, 88(%rdi)\n" ++
    "add $216, %rsp\n" ++
    "ret\n" ++

    // Exported: voltaire_secp256k1_fe_mul_limbs(out: *[4]u64, a: *const [4]u64, b: *const [4]u64)
    asmEntry("voltaire_secp256k1_fe_mul_limbs") ++
    "push %rbp; push %rbx; push %r12; push %r13; push %r14; push %r15\n" ++
    "mov %rdx, %rcx\n" ++
    "call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 0(%rdi); mov %r9, 8(%rdi); mov %r10, 16(%rdi); mov %r11, 24(%rdi)\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n" ++

    // Exported: voltaire_secp256k1_fe_sqr_limbs(out: *[4]u64, a: *const [4]u64)
    asmEntry("voltaire_secp256k1_fe_sqr_limbs") ++
    "push %rbp; push %rbx; push %r12; push %r13; push %r14; push %r15\n" ++
    "call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 0(%rdi); mov %r9, 8(%rdi); mov %r10, 16(%rdi); mov %r11, 24(%rdi)\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n" ++

    // Exported: voltaire_secp256k1_fe_sqr_n(inout: *[4]u64, n: usize)
    asmEntry("voltaire_secp256k1_fe_sqr_n") ++
    "test %rsi, %rsi\n" ++
    "jz 91f\n" ++
    "push %rbp; push %rbx; push %r12; push %r13; push %r14; push %r15\n" ++
    "mov 0(%rdi), %r8; mov 8(%rdi), %r9; mov 16(%rdi), %r10; mov 24(%rdi), %r11\n" ++
    "call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 0(%rdi); mov %r9, 8(%rdi); mov %r10, 16(%rdi); mov %r11, 24(%rdi)\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "91:\n" ++
    "ret\n" ++

    // Exported: voltaire_secp256k1_fe_sqrt(a: *const [4]u64, out: *[4]u64) bool
    // Addition chain for a^((p+1)/4) mod p followed by root^2 == a check.
    asmEntry("voltaire_secp256k1_fe_sqrt") ++
    "push %rbp; push %rbx; push %r12; push %r13; push %r14; push %r15\n" ++
    "sub $232, %rsp\n" ++
    "mov %rsi, 224(%rsp)\n" ++
    "mov 0(%rdi), %r8; mov 8(%rdi), %r9; mov 16(%rdi), %r10; mov 24(%rdi), %r11\n" ++
    "mov %r8, 0(%rsp); mov %r9, 8(%rsp); mov %r10, 16(%rsp); mov %r11, 24(%rsp)\n" ++
    "call " ++ L ++ "fe_sqr_reg\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; mov %rsp, %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 32(%rsp); mov %r9, 40(%rsp); mov %r10, 48(%rsp); mov %r11, 56(%rsp)\n" ++
    "call " ++ L ++ "fe_sqr_reg\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; mov %rsp, %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 64(%rsp); mov %r9, 72(%rsp); mov %r10, 80(%rsp); mov %r11, 88(%rsp)\n" ++
    "mov $3, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 64(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov $3, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 64(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov $2, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 32(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 96(%rsp); mov %r9, 104(%rsp); mov %r10, 112(%rsp); mov %r11, 120(%rsp)\n" ++
    "mov $11, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 96(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 128(%rsp); mov %r9, 136(%rsp); mov %r10, 144(%rsp); mov %r11, 152(%rsp)\n" ++
    "mov $22, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 128(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 160(%rsp); mov %r9, 168(%rsp); mov %r10, 176(%rsp); mov %r11, 184(%rsp)\n" ++
    "mov $44, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 160(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 96(%rsp); mov %r9, 104(%rsp); mov %r10, 112(%rsp); mov %r11, 120(%rsp)\n" ++
    "mov $88, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 96(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov $44, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 160(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov $3, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 64(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov $23, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 128(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov $6, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov %r8, 192(%rsp); mov %r9, 200(%rsp); mov %r10, 208(%rsp); mov %r11, 216(%rsp)\n" ++
    "lea 192(%rsp), %rsi; lea 32(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov $2, %esi; call " ++ L ++ "fe_sqr_n_core\n" ++
    "mov 224(%rsp), %rdi\n" ++
    "mov %r8, 0(%rdi); mov %r9, 8(%rdi); mov %r10, 16(%rdi); mov %r11, 24(%rdi)\n" ++
    "call " ++ L ++ "fe_sqr_reg\n" ++
    "xor %r8, 0(%rsp); xor %r9, 8(%rsp); xor %r10, 16(%rsp); xor %r11, 24(%rsp)\n" ++
    "mov 0(%rsp), %rax; or 8(%rsp), %rax; or 16(%rsp), %rax; or 24(%rsp), %rax\n" ++
    "setz %al; movzbl %al, %eax\n" ++
    "add $232, %rsp\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n" ++

    // Exported: voltaire_secp256k1_build_odd_multiples(x0, y0, table, endo_x, gz_out, beta) bool
    // Builds odd multiples (2i+1)*P for i in 0..7 sharing a common Z factor (Co-Z stepping, 0 inversions).
    asmEntry("voltaire_secp256k1_build_odd_multiples") ++
    "push %rbp; push %rbx; push %r12; push %r13; push %r14; push %r15\n" ++
    "sub $696, %rsp\n" ++
    "mov %rsi, 640(%rsp); mov %rdx, 648(%rsp); mov %rcx, 656(%rsp); mov %r8, 664(%rsp); mov %r9, 672(%rsp)\n" ++
    "mov %rdi, %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, %rdx; and $1, %rdx; neg %rdx\n" ++
    "movabs $0xFFFFFFFEFFFFFC2F, %rax; and %rdx, %rax\n" ++
    "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
    "add %rax, %r12; adc %rdx, %r13; adc %rdx, %r14; adc %rdx, %r15; sbb %rax, %rax\n" ++
    "shrd $1, %r13, %r12; shrd $1, %r14, %r13; shrd $1, %r15, %r14; shrd $1, %rax, %r15\n" ++
    "add %r12, %r8; adc %r13, %r9; adc %r14, %r10; adc %r15, %r11; sbb %rax, %rax\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
    "add %rdx, %r12; adc $0, %r13; adc $0, %r14; adc $0, %r15\n" ++
    "sbb %rbx, %rbx; or %rax, %rbx; test %rbx, %rbx\n" ++
    "cmovnz %r12, %r8; cmovnz %r13, %r9; cmovnz %r14, %r10; cmovnz %r15, %r11\n" ++
    "mov %r8, 544(%rsp); mov %r9, 552(%rsp); mov %r10, 560(%rsp); mov %r11, 568(%rsp)\n" ++
    "mov 640(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 576(%rsp); mov %r9, 584(%rsp); mov %r10, 592(%rsp); mov %r11, 600(%rsp)\n" ++
    "mov %rdi, %rsi; lea 576(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 320(%rsp); mov %r9, 328(%rsp); mov %r10, 336(%rsp); mov %r11, 344(%rsp)\n" ++
    "mov 648(%rsp), %rax\n" ++
    "mov %r8, 0(%rax); mov %r9, 8(%rax); mov %r10, 16(%rax); mov %r11, 24(%rax)\n" ++
    "lea 576(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 352(%rsp); mov %r9, 360(%rsp); mov %r10, 368(%rsp); mov %r11, 376(%rsp)\n" ++
    "mov 648(%rsp), %rax\n" ++
    "mov %r8, 32(%rax); mov %r9, 40(%rax); mov %r10, 48(%rax); mov %r11, 56(%rax)\n" ++
    "lea 544(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 320(%rsp), %r8; sbb 328(%rsp), %r9; sbb 336(%rsp), %r10; sbb 344(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "sub 320(%rsp), %r8; sbb 328(%rsp), %r9; sbb 336(%rsp), %r10; sbb 344(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 256(%rsp); mov %r9, 264(%rsp); mov %r10, 272(%rsp); mov %r11, 280(%rsp)\n" ++
    "mov 320(%rsp), %r12; mov 328(%rsp), %r13; mov 336(%rsp), %r14; mov 344(%rsp), %r15\n" ++
    "sub %r8, %r12; sbb %r9, %r13; sbb %r10, %r14; sbb %r11, %r15\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r12; sbb $0, %r13; sbb $0, %r14; sbb $0, %r15\n" ++
    "mov %r12, 576(%rsp); mov %r13, 584(%rsp); mov %r14, 592(%rsp); mov %r15, 600(%rsp)\n" ++
    "lea 544(%rsp), %rsi; lea 576(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 352(%rsp), %r8; sbb 360(%rsp), %r9; sbb 368(%rsp), %r10; sbb 376(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 288(%rsp); mov %r9, 296(%rsp); mov %r10, 304(%rsp); mov %r11, 312(%rsp)\n" ++
    "mov $1, %ebp\n" ++
    "40:\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "mov 256(%rsp), %r8; mov 264(%rsp), %r9; mov 272(%rsp), %r10; mov 280(%rsp), %r11\n" ++
    "sub 320(%rsp), %r8; sbb 328(%rsp), %r9; sbb 336(%rsp), %r10; sbb 344(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, %rax; or %r9, %rax; or %r10, %rax; or %r11, %rax\n" ++
    "jz 49f\n" ++
    "mov %r8, 384(%rsp); mov %r9, 392(%rsp); mov %r10, 400(%rsp); mov %r11, 408(%rsp)\n" ++
    "mov %rbp, %rax; shl $5, %rax\n" ++
    "mov %r8, (%rsp, %rax); mov %r9, 8(%rsp, %rax); mov %r10, 16(%rsp, %rax); mov %r11, 24(%rsp, %rax)\n" ++
    "mov 288(%rsp), %r8; mov 296(%rsp), %r9; mov 304(%rsp), %r10; mov 312(%rsp), %r11\n" ++
    "sub 352(%rsp), %r8; sbb 360(%rsp), %r9; sbb 368(%rsp), %r10; sbb 376(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 416(%rsp); mov %r9, 424(%rsp); mov %r10, 432(%rsp); mov %r11, 440(%rsp)\n" ++
    "lea 384(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 448(%rsp); mov %r9, 456(%rsp); mov %r10, 464(%rsp); mov %r11, 472(%rsp)\n" ++
    "lea 416(%rsp), %rsi; call " ++ L ++ "fe_sqr_core\n" ++
    "mov %r8, 544(%rsp); mov %r9, 552(%rsp); mov %r10, 560(%rsp); mov %r11, 568(%rsp)\n" ++
    "lea 384(%rsp), %rsi; lea 448(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 480(%rsp); mov %r9, 488(%rsp); mov %r10, 496(%rsp); mov %r11, 504(%rsp)\n" ++
    "lea 320(%rsp), %rsi; lea 448(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 512(%rsp); mov %r9, 520(%rsp); mov %r10, 528(%rsp); mov %r11, 536(%rsp)\n" ++
    "lea 352(%rsp), %rsi; lea 480(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 608(%rsp); mov %r9, 616(%rsp); mov %r10, 624(%rsp); mov %r11, 632(%rsp)\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "mov 544(%rsp), %r8; mov 552(%rsp), %r9; mov 560(%rsp), %r10; mov 568(%rsp), %r11\n" ++
    "sub 480(%rsp), %r8; sbb 488(%rsp), %r9; sbb 496(%rsp), %r10; sbb 504(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "sub 512(%rsp), %r8; sbb 520(%rsp), %r9; sbb 528(%rsp), %r10; sbb 536(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "sub 512(%rsp), %r8; sbb 520(%rsp), %r9; sbb 528(%rsp), %r10; sbb 536(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 320(%rsp); mov %r9, 328(%rsp); mov %r10, 336(%rsp); mov %r11, 344(%rsp)\n" ++
    "mov %rbp, %rax; shl $6, %rax; add 648(%rsp), %rax\n" ++
    "mov %r8, 0(%rax); mov %r9, 8(%rax); mov %r10, 16(%rax); mov %r11, 24(%rax)\n" ++
    "mov 512(%rsp), %r12; mov 520(%rsp), %r13; mov 528(%rsp), %r14; mov 536(%rsp), %r15\n" ++
    "sub %r8, %r12; sbb %r9, %r13; sbb %r10, %r14; sbb %r11, %r15\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r12; sbb $0, %r13; sbb $0, %r14; sbb $0, %r15\n" ++
    "mov %r12, 576(%rsp); mov %r13, 584(%rsp); mov %r14, 592(%rsp); mov %r15, 600(%rsp)\n" ++
    "lea 416(%rsp), %rsi; lea 576(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "movabs $0x1000003D1, %rdx\n" ++
    "sub 608(%rsp), %r8; sbb 616(%rsp), %r9; sbb 624(%rsp), %r10; sbb 632(%rsp), %r11\n" ++
    "sbb %rax, %rax; and %rdx, %rax; sub %rax, %r8; sbb $0, %r9; sbb $0, %r10; sbb $0, %r11\n" ++
    "mov %r8, 352(%rsp); mov %r9, 360(%rsp); mov %r10, 368(%rsp); mov %r11, 376(%rsp)\n" ++
    "mov %rbp, %rax; shl $6, %rax; add 648(%rsp), %rax\n" ++
    "mov %r8, 32(%rax); mov %r9, 40(%rax); mov %r10, 48(%rax); mov %r11, 56(%rax)\n" ++
    "cmp $7, %ebp\n" ++
    "je 41f\n" ++
    "mov 512(%rsp), %r8; mov 520(%rsp), %r9; mov 528(%rsp), %r10; mov 536(%rsp), %r11\n" ++
    "add 480(%rsp), %r8; adc 488(%rsp), %r9; adc 496(%rsp), %r10; adc 504(%rsp), %r11\n" ++
    "sbb %rax, %rax; movabs $0x1000003D1, %rdx\n" ++
    "mov %r8, %r12; mov %r9, %r13; mov %r10, %r14; mov %r11, %r15\n" ++
    "add %rdx, %r12; adc $0, %r13; adc $0, %r14; adc $0, %r15\n" ++
    "sbb %rbx, %rbx; or %rax, %rbx; cmovnz %r12, %r8; cmovnz %r13, %r9; cmovnz %r14, %r10; cmovnz %r15, %r11\n" ++
    "mov %r8, 256(%rsp); mov %r9, 264(%rsp); mov %r10, 272(%rsp); mov %r11, 280(%rsp)\n" ++
    "lea 288(%rsp), %rsi; lea 480(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 288(%rsp); mov %r9, 296(%rsp); mov %r10, 304(%rsp); mov %r11, 312(%rsp)\n" ++
    "inc %ebp\n" ++
    "jmp 40b\n" ++
    "41:\n" ++
    "mov 648(%rsp), %rsi; add $448, %rsi\n" ++
    "mov 672(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov 656(%rsp), %rax\n" ++
    "mov %r8, 224(%rax); mov %r9, 232(%rax); mov %r10, 240(%rax); mov %r11, 248(%rax)\n" ++
    "movq $1, 544(%rsp); xor %eax, %eax; mov %rax, 552(%rsp); mov %rax, 560(%rsp); mov %rax, 568(%rsp)\n" ++
    "mov $6, %ebp\n" ++
    "42:\n" ++
    "lea 1(%ebp), %eax; shl $5, %rax; lea (%rsp, %rax), %rcx\n" ++
    "lea 544(%rsp), %rsi; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 544(%rsp); mov %r9, 552(%rsp); mov %r10, 560(%rsp); mov %r11, 568(%rsp)\n" ++
    "call " ++ L ++ "fe_sqr_reg\n" ++
    "mov %r8, 576(%rsp); mov %r9, 584(%rsp); mov %r10, 592(%rsp); mov %r11, 600(%rsp)\n" ++
    "lea 576(%rsp), %rsi; lea 544(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 608(%rsp); mov %r9, 616(%rsp); mov %r10, 624(%rsp); mov %r11, 632(%rsp)\n" ++
    "mov %ebp, %eax; shl $6, %rax; add 648(%rsp), %rax; mov %rax, %rsi; mov %rax, 448(%rsp)\n" ++
    "lea 576(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov 448(%rsp), %rax\n" ++
    "mov %r8, 0(%rax); mov %r9, 8(%rax); mov %r10, 16(%rax); mov %r11, 24(%rax)\n" ++
    "mov %rax, %rsi; mov 672(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov %ebp, %eax; shl $5, %rax; add 656(%rsp), %rax\n" ++
    "mov %r8, 0(%rax); mov %r9, 8(%rax); mov %r10, 16(%rax); mov %r11, 24(%rax)\n" ++
    "mov 448(%rsp), %rsi; add $32, %rsi\n" ++
    "lea 608(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov 448(%rsp), %rax\n" ++
    "mov %r8, 32(%rax); mov %r9, 40(%rax); mov %r10, 48(%rax); mov %r11, 56(%rax)\n" ++
    "dec %ebp\n" ++
    "jns 42b\n" ++
    "mov 640(%rsp), %rsi; lea 544(%rsp), %rcx; call " ++ L ++ "fe_mul_core\n" ++
    "mov 664(%rsp), %rax\n" ++
    "mov %r8, 0(%rax); mov %r9, 8(%rax); mov %r10, 16(%rax); mov %r11, 24(%rax)\n" ++
    "mov $1, %eax\n" ++
    "add $696, %rsp\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n" ++
    "49:\n" ++
    "xor %eax, %eax\n" ++
    "add $696, %rsp\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n" ++

    // Exported: voltaire_secp256k1_ec_glv_loop(pt, gz, ptable, endo_x, gen_tbl, dg0, dg1, dp0, dp1, len)
    // Executes Shamir/GLV double-and-add loop across len bits in a single stack frame without per-op prologue overhead.
    asmEntry("voltaire_secp256k1_ec_glv_loop") ++
    "push %rbp; push %rbx; push %r12; push %r13; push %r14; push %r15\n" ++
    "sub $184, %rsp\n" ++
    "mov %rsi, 64(%rsp)\n" ++
    "mov %rdx, 72(%rsp)\n" ++
    "mov %rcx, 80(%rsp)\n" ++
    "mov %r8, 88(%rsp)\n" ++
    "mov %r9, 96(%rsp)\n" ++
    "mov 240(%rsp), %rax; mov %rax, 104(%rsp)\n" ++
    "mov 248(%rsp), %rax; mov %rax, 112(%rsp)\n" ++
    "mov 256(%rsp), %rax; mov %rax, 120(%rsp)\n" ++
    "mov 264(%rsp), %rbp\n" ++
    // Keep secp256k1 endomorphism beta on stack so code remains execute-only and position-independent.
    "movabs $0xC1396C28719501EE, %rax; mov %rax, 144(%rsp)\n" ++
    "movabs $0x9CF0497512F58995, %rax; mov %rax, 152(%rsp)\n" ++
    "movabs $0x6E64479EAC3434E9, %rax; mov %rax, 160(%rsp)\n" ++
    "movabs $0x7AE96A2B657C0710, %rax; mov %rax, 168(%rsp)\n" ++
    "test %rbp, %rbp\n" ++
    "jz 99f\n" ++
    "30:\n" ++
    "dec %rbp\n" ++
    "call " ++ L ++ "ec_double_pt\n" ++
    // dg0: lookup generator_table[|dg0| >> 1]; skip copy when positive.
    "mov 96(%rsp), %rax\n" ++
    "movswq (%rax, %rbp, 2), %rdx\n" ++
    "test %rdx, %rdx\n" ++
    "jz 31f\n" ++
    "mov %rdx, %rax; neg %rax; cmovs %rdx, %rax; shr $1, %rax; shl $6, %rax\n" ++
    "add 88(%rsp), %rax\n" ++
    "test %rdx, %rdx\n" ++
    "js 301f\n" ++
    "mov %rax, %rsi\n" ++
    "lea 32(%rax), %rdx\n" ++
    "mov 64(%rsp), %rcx\n" ++
    "call " ++ L ++ "ec_add_xy_gz_pt\n" ++
    "jmp 31f\n" ++
    "301:\n" ++
    "mov %rax, 128(%rsp)\n" ++
    "add $32, %rax\n" ++
    "lea 32(%rsp), %r12\n" ++
    "call " ++ L ++ "load_maybe_neg\n" ++
    "mov 128(%rsp), %rsi\n" ++
    "lea 32(%rsp), %rdx\n" ++
    "mov 64(%rsp), %rcx\n" ++
    "call " ++ L ++ "ec_add_xy_gz_pt\n" ++
    "31:\n" ++
    // dg1: compute beta * entry.x on demand and add.
    "mov 104(%rsp), %rax\n" ++
    "movswq (%rax, %rbp, 2), %rdx\n" ++
    "test %rdx, %rdx\n" ++
    "jz 32f\n" ++
    "mov %rdx, %rax; neg %rax; cmovs %rdx, %rax; shr $1, %rax; shl $6, %rax\n" ++
    "add 88(%rsp), %rax\n" ++
    "mov %rax, 128(%rsp)\n" ++
    "mov %rdx, 136(%rsp)\n" ++
    "mov %rax, %rsi\n" ++
    "lea 144(%rsp), %rcx\n" ++
    "call " ++ L ++ "fe_mul_core\n" ++
    "mov %r8, 0(%rsp); mov %r9, 8(%rsp); mov %r10, 16(%rsp); mov %r11, 24(%rsp)\n" ++
    "mov 136(%rsp), %rdx\n" ++
    "mov 128(%rsp), %rax\n" ++
    "add $32, %rax\n" ++
    "test %rdx, %rdx\n" ++
    "js 311f\n" ++
    "mov %rax, %rdx\n" ++
    "mov %rsp, %rsi\n" ++
    "mov 64(%rsp), %rcx\n" ++
    "call " ++ L ++ "ec_add_xy_gz_pt\n" ++
    "jmp 32f\n" ++
    "311:\n" ++
    "lea 32(%rsp), %r12\n" ++
    "call " ++ L ++ "load_maybe_neg\n" ++
    "mov %rsp, %rsi\n" ++
    "lea 32(%rsp), %rdx\n" ++
    "mov 64(%rsp), %rcx\n" ++
    "call " ++ L ++ "ec_add_xy_gz_pt\n" ++
    "32:\n" ++
    // dp0: lookup ptable[|dp0| >> 1] (already scaled by gz).
    "mov 112(%rsp), %rax\n" ++
    "movsbq (%rax, %rbp, 1), %rdx\n" ++
    "test %rdx, %rdx\n" ++
    "jz 33f\n" ++
    "mov %rdx, %rax; neg %rax; cmovs %rdx, %rax; shr $1, %rax; shl $6, %rax\n" ++
    "add 72(%rsp), %rax\n" ++
    "test %rdx, %rdx\n" ++
    "js 321f\n" ++
    "mov %rax, %rsi\n" ++
    "lea 32(%rax), %rdx\n" ++
    "call " ++ L ++ "ec_add_xy_pt\n" ++
    "jmp 33f\n" ++
    "321:\n" ++
    "mov %rax, 128(%rsp)\n" ++
    "add $32, %rax\n" ++
    "lea 32(%rsp), %r12\n" ++
    "call " ++ L ++ "load_maybe_neg\n" ++
    "mov 128(%rsp), %rsi\n" ++
    "lea 32(%rsp), %rdx\n" ++
    "call " ++ L ++ "ec_add_xy_pt\n" ++
    "33:\n" ++
    // dp1: pair endo_x[|dp1| >> 1] with ptable[|dp1| >> 1].y.
    "mov 120(%rsp), %rax\n" ++
    "movsbq (%rax, %rbp, 1), %rdx\n" ++
    "test %rdx, %rdx\n" ++
    "jz 34f\n" ++
    "mov %rdx, %rax; neg %rax; cmovs %rdx, %rax; shr $1, %rax\n" ++
    "mov %rax, %r12\n" ++
    "shl $5, %rax; add 80(%rsp), %rax\n" ++
    "mov %rax, 128(%rsp)\n" ++
    "shl $6, %r12; add 72(%rsp), %r12\n" ++
    "lea 32(%r12), %rax\n" ++
    "test %rdx, %rdx\n" ++
    "js 331f\n" ++
    "mov %rax, %rdx\n" ++
    "mov 128(%rsp), %rsi\n" ++
    "call " ++ L ++ "ec_add_xy_pt\n" ++
    "jmp 34f\n" ++
    "331:\n" ++
    "lea 32(%rsp), %r12\n" ++
    "call " ++ L ++ "load_maybe_neg\n" ++
    "mov 128(%rsp), %rsi\n" ++
    "lea 32(%rsp), %rdx\n" ++
    "call " ++ L ++ "ec_add_xy_pt\n" ++
    "34:\n" ++
    "test %rbp, %rbp\n" ++
    "jnz 30b\n" ++
    "99:\n" ++
    "add $184, %rsp\n" ++
    "pop %r15; pop %r14; pop %r13; pop %r12; pop %rbx; pop %rbp\n" ++
    "ret\n";

comptime {
    if (enabled) {
        asm (adx_kernels_asm);
    }
}

extern fn voltaire_secp256k1_fe_mul_limbs(out: *[4]u64, a: *const [4]u64, b: *const [4]u64) callconv(.c) void;
extern fn voltaire_secp256k1_fe_sqr_limbs(out: *[4]u64, a: *const [4]u64) callconv(.c) void;
extern fn voltaire_secp256k1_fe_sqr_n(inout: *[4]u64, n: usize) callconv(.c) void;
extern fn voltaire_secp256k1_fe_sqrt(a: *const [4]u64, out: *[4]u64) callconv(.c) bool;
extern fn voltaire_secp256k1_build_odd_multiples(
    x0: *const [4]u64,
    y0: *const [4]u64,
    table: *[8][2][4]u64,
    endo_x: *[8][4]u64,
    gz_out: *[4]u64,
    beta: *const [4]u64,
) callconv(.c) bool;
extern fn voltaire_secp256k1_ec_glv_loop(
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

/// Multiplies two 4-limb field elements modulo `p` using ADX+BMI2.
pub inline fn feMulLimbs(a: *const [4]u64, b: *const [4]u64) [4]u64 {
    var out: [4]u64 = undefined;
    voltaire_secp256k1_fe_mul_limbs(&out, a, b);
    return out;
}

/// Squares a 4-limb field element modulo `p` using ADX+BMI2.
pub inline fn feSqrLimbs(a: *const [4]u64) [4]u64 {
    var out: [4]u64 = undefined;
    voltaire_secp256k1_fe_sqr_limbs(&out, a);
    return out;
}

/// Squares `a` `n` times modulo `p` using register-resident ADX+BMI2.
pub inline fn feSqrN(a: u256, n: usize) u256 {
    if (n == 0) return a;
    var cur = u256ToLimbs(a);
    voltaire_secp256k1_fe_sqr_n(&cur, n);
    return limbsToU256(cur);
}

/// Returns a canonical square root of `a` mod `p`, or null when `a` is a non-residue.
pub inline fn feSqrt(a: u256) ?u256 {
    const a_limbs = u256ToLimbs(a);
    var root: [4]u64 = undefined;
    if (!voltaire_secp256k1_fe_sqrt(&a_limbs, &root)) return null;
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
    return voltaire_secp256k1_build_odd_multiples(x0, y0, table, endo_x, gz_out, beta);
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
    voltaire_secp256k1_ec_glv_loop(pt, gz, ptable, endo_x, gen_tbl, dg0, dg1, dp0, dp1, len);
}

test "x64 limb packing roundtrips and ADX kernels match wide arithmetic" {
    const max: u256 = std.math.maxInt(u256);
    for ([_]u256{ 0, 1, 0x1000003D1, (1 << 128) - 1, max }) |v| {
        try std.testing.expectEqual(v, limbsToU256(u256ToLimbs(v)));
    }
    if (comptime enabled) {
        if (!isAvailable()) return;
        const p: u512 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F;
        var prng = std.Random.DefaultPrng.init(0x783634616478);
        const random = prng.random();
        for (0..500) |_| {
            const a = random.int(u256);
            const b = random.int(u256);
            const al = u256ToLimbs(a);
            const bl = u256ToLimbs(b);
            try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) * b) % p)), limbsToU256(feMulLimbs(&al, &bl)));
            try std.testing.expectEqual(@as(u256, @intCast((@as(u512, a) * a) % p)), limbsToU256(feSqrLimbs(&al)));
            try std.testing.expectEqual(limbsToU256(feSqrLimbs(&al)), feSqrN(a, 1));
            const sq2: u256 = @intCast((@as(u512, a) * a) % p);
            const sq4: u256 = @intCast((@as(u512, sq2) * sq2) % p);
            try std.testing.expectEqual(sq4, feSqrN(a, 2));
        }
        try std.testing.expectEqual(@as(?u256, 0), feSqrt(0));
        try std.testing.expectEqual(@as(?u256, null), feSqrt(@as(u256, @intCast(p - 1))));
    }
}
