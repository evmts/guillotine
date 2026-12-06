//! x86_64 AVX-512VL (`vpternlogq` + `vprolq`) Keccak-f[1600] kernels.
//!
//! Holds all 25 64-bit Keccak lanes in `%xmm0..%xmm24` (128-bit EVEX, zero
//! `ymm`/`zmm` state, zero `vzeroupper`, zero AVX-512 frequency downclocking,
//! zero stack frame, zero callee-saved spills on SysV AMD64).
//!
//! Compact (~1.5 KB total `.text`, 100% L1i / uop-cache resident):
//! - Shared 1-round loop (`~650 B`) with fused `Rho+Pi` along the 24-cycle
//!   (only 1 `vmovdqa64` for `Pi`) and in-place `Chi` (only 10 `vmovdqa64`
//!   per round, zero `vmovdqa64` in parity).
//! - Round-0 specialized entrypoints for fixed 32B and 64B hashes.
//! - Multi-block `absorbBlocksAvx512` keeping all 25 lanes in `%xmm0..%xmm24`
//!   across consecutive 136-byte rate blocks.
//!
//! Dispatched at compile time when building with `+avx512f,+avx512vl`, or via
//! cached one-time CPUID + XGETBV runtime detection on generic SysV x86_64.

const std = @import("std");
const builtin = @import("builtin");

/// True when the compiler backend can emit SysV x86_64 EVEX assembly.
pub const asm_supported: bool = builtin.zig_backend == .stage2_llvm and
    builtin.mode != .small and
    builtin.cpu.arch == .x86_64 and
    builtin.cpu.arch.endian() == .little and
    (builtin.os.tag == .linux or builtin.os.tag == .macos);

/// True when AVX-512F and AVX-512VL are statically guaranteed by the target CPU.
pub const comptime_avx512vl: bool = asm_supported and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx512f) and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx512vl);

// 0 = unknown, 1 = unavailable, 2 = available.
var runtime_avx512vl_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

noinline fn detectAvx512VlSlow() bool {
    if (comptime !asm_supported) return false;
    var max_leaf: u32 = undefined;
    asm volatile ("cpuid"
        : [max_leaf] "={eax}" (max_leaf),
        : [_] "{eax}" (@as(u32, 0)),
        : .{ .rbx = true, .rcx = true, .rdx = true });
    if (max_leaf < 7) {
        runtime_avx512vl_state.store(1, .release);
        return false;
    }
    var ecx1: u32 = undefined;
    asm volatile ("cpuid"
        : [ecx1] "={ecx}" (ecx1),
        : [_] "{eax}" (@as(u32, 1)),
        : .{ .rax = true, .rbx = true, .rdx = true });
    const osxsave_avx: u32 = (1 << 27) | (1 << 28);
    if ((ecx1 & osxsave_avx) != osxsave_avx) {
        runtime_avx512vl_state.store(1, .release);
        return false;
    }
    // XCR0 via XGETBV(0): XMM(1), YMM(2), opmask(5), ZMM_Hi256(6), Hi16_ZMM(7) = 0xE6.
    var xcr0_lo: u32 = undefined;
    asm volatile ("xgetbv"
        : [lo] "={eax}" (xcr0_lo),
        : [_] "{ecx}" (@as(u32, 0)),
        : .{ .rdx = true });
    if ((xcr0_lo & 0xE6) != 0xE6) {
        runtime_avx512vl_state.store(1, .release);
        return false;
    }
    // Leaf 7, subleaf 0: AVX512F (EBX bit 16) and AVX512VL (EBX bit 31).
    var ebx7: u32 = undefined;
    asm volatile ("cpuid"
        : [ebx7] "={ebx}" (ebx7),
        : [_] "{eax}" (@as(u32, 7)),
          [_] "{ecx}" (@as(u32, 0)),
        : .{ .rax = true, .rcx = true, .rdx = true });
    const avx512_bits: u32 = (1 << 16) | (1 << 31);
    const ok = (ebx7 & avx512_bits) == avx512_bits;
    runtime_avx512vl_state.store(if (ok) 2 else 1, .release);
    return ok;
}

/// Returns true iff AVX-512F + AVX-512VL are supported by both CPU and OS.
pub inline fn hasAvx512Vl() bool {
    if (comptime !asm_supported) return false;
    if (comptime comptime_avx512vl) return true;
    const s = runtime_avx512vl_state.load(.acquire);
    if (s != 0) return s == 2;
    return detectAvx512VlSlow();
}

const RHO: [25]u6 = blk: {
    var r: [25]u6 = @splat(0);
    var x: usize = 1;
    var y: usize = 0;
    for (0..24) |t| {
        r[x + 5 * y] = @intCast(((t + 1) * (t + 2) / 2) % 64);
        const nx = y;
        const ny = (2 * x + 3 * y) % 5;
        x = nx;
        y = ny;
    }
    break :blk r;
};

const PI_DEST: [25]usize = blk: {
    var d: [25]usize = undefined;
    for (0..5) |y| {
        for (0..5) |x| {
            d[x + 5 * y] = y + 5 * ((2 * x + 3 * y) % 5);
        }
    }
    break :blk d;
};

/// Forward 24-cycle of Pi on lanes 1..24 (`PI_CYCLE[k+1] = PI_DEST[PI_CYCLE[k]]`).
const PI_CYCLE: [24]usize = blk: {
    var c: [24]usize = undefined;
    var cur: usize = 1;
    for (0..24) |i| {
        c[i] = cur;
        cur = PI_DEST[cur];
    }
    break :blk c;
};

const is_macos = builtin.os.tag == .macos;
const L = if (is_macos) "L_voltaire_k512_" else ".L_voltaire_k512_";

const AsmBuf = struct {
    data: [64 * 1024]u8 = undefined,
    len: usize = 0,

    fn str(self: *AsmBuf, s: []const u8) void {
        @memcpy(self.data[self.len..][0..s.len], s);
        self.len += s.len;
    }

    fn num(self: *AsmBuf, v: usize) void {
        if (v >= 100) {
            self.data[self.len] = '0' + @as(u8, @intCast(v / 100));
            self.len += 1;
        }
        if (v >= 10) {
            self.data[self.len] = '0' + @as(u8, @intCast((v / 10) % 10));
            self.len += 1;
        }
        self.data[self.len] = '0' + @as(u8, @intCast(v % 10));
        self.len += 1;
    }

    fn xmm(self: *AsmBuf, r: usize) void {
        self.str("%xmm");
        self.num(r);
    }

    fn entry(self: *AsmBuf, name: []const u8) void {
        if (is_macos) {
            self.str(".globl _");
            self.str(name);
            self.str("\n.private_extern _");
            self.str(name);
            self.str("\n.p2align 4\n_");
            self.str(name);
            self.str(":\n");
        } else {
            self.str(".globl ");
            self.str(name);
            self.str("\n.hidden ");
            self.str(name);
            self.str("\n.type ");
            self.str(name);
            self.str(", @function\n.p2align 4\n");
            self.str(name);
            self.str(":\n");
        }
    }
};

fn emitChiIota(buf: *AsmBuf, rc_base: []const u8) void {
    // Load RC early into xmm31 so the L1d load hides under row 0's Chi ops.
    buf.str("vmovq (");
    buf.str(rc_base);
    buf.str("), %xmm31\n");
    // In-place Chi per row (only 2 vmovdqa64 per row, rotated across xmm25..xmm30).
    const t0s = [5]usize{ 25, 27, 29, 25, 27 };
    const t1s = [5]usize{ 26, 28, 30, 26, 28 };
    for (0..5) |y| {
        const r = 5 * y;
        const t0 = t0s[y];
        const t1 = t1s[y];
        buf.str("vmovdqa64 ");
        buf.xmm(r + 0);
        buf.str(", ");
        buf.xmm(t0);
        buf.str("\nvmovdqa64 ");
        buf.xmm(r + 1);
        buf.str(", ");
        buf.xmm(t1);
        buf.str("\nvpternlogq $0xd2, ");
        buf.xmm(r + 2);
        buf.str(", ");
        buf.xmm(r + 1);
        buf.str(", ");
        buf.xmm(r + 0);
        buf.str("\n");
        if (y == 0) {
            buf.str("vpxorq %xmm31, %xmm0, %xmm0\n");
        }
        buf.str("vpternlogq $0xd2, ");
        buf.xmm(r + 3);
        buf.str(", ");
        buf.xmm(r + 2);
        buf.str(", ");
        buf.xmm(r + 1);
        buf.str("\nvpternlogq $0xd2, ");
        buf.xmm(r + 4);
        buf.str(", ");
        buf.xmm(r + 3);
        buf.str(", ");
        buf.xmm(r + 2);
        buf.str("\nvpternlogq $0xd2, ");
        buf.xmm(t0);
        buf.str(", ");
        buf.xmm(r + 4);
        buf.str(", ");
        buf.xmm(r + 3);
        buf.str("\nvpternlogq $0xd2, ");
        buf.xmm(t1);
        buf.str(", ");
        buf.xmm(t0);
        buf.str(", ");
        buf.xmm(r + 4);
        buf.str("\n");
    }
}

fn emitFusedRhoPi(buf: *AsmBuf) void {
    // Walk the 24-cycle backwards so every vprolq writes directly to PI_DEST[src].
    buf.str("vprolq $");
    buf.num(RHO[PI_CYCLE[0]]);
    buf.str(", ");
    buf.xmm(PI_CYCLE[0]);
    buf.str(", %xmm30\n");
    var k: usize = 23;
    while (k > 0) : (k -= 1) {
        const src = PI_CYCLE[k];
        const dst = PI_CYCLE[(k + 1) % 24];
        buf.str("vprolq $");
        buf.num(RHO[src]);
        buf.str(", ");
        buf.xmm(src);
        buf.str(", ");
        buf.xmm(dst);
        buf.str("\n");
    }
    buf.str("vmovdqa64 %xmm30, ");
    buf.xmm(PI_CYCLE[1]);
    buf.str("\n");
}

fn emitRound0Specialized(buf: *AsmBuf, zero_from: usize, rc_base: []const u8) void {
    // Parity C[0..4] is already in xmm25..xmm29.
    // Compute D[x] = C[x-1] ^ rotl(C[x+1], 1) into xmm30/31 and apply to live/zero lanes.
    const d_regs = [5]usize{ 30, 31, 30, 31, 30 };
    for (0..5) |x| {
        const d_reg = d_regs[x];
        buf.str("vprolq $1, ");
        buf.xmm(25 + (x + 1) % 5);
        buf.str(", ");
        buf.xmm(d_reg);
        buf.str("\nvpxorq ");
        buf.xmm(25 + (x + 4) % 5);
        buf.str(", ");
        buf.xmm(d_reg);
        buf.str(", ");
        buf.xmm(d_reg);
        buf.str("\n");
        for (0..5) |y| {
            const idx = x + 5 * y;
            const is_zero = idx > zero_from and idx != 16;
            if (is_zero) {
                buf.str("vmovdqa64 ");
                buf.xmm(d_reg);
                buf.str(", ");
                buf.xmm(idx);
                buf.str("\n");
            } else {
                buf.str("vpxorq ");
                buf.xmm(d_reg);
                buf.str(", ");
                buf.xmm(idx);
                buf.str(", ");
                buf.xmm(idx);
                buf.str("\n");
            }
        }
    }
    emitFusedRhoPi(buf);
    emitChiIota(buf, rc_base);
}

const avx512_kernels_asm: []const u8 = blk: {
    @setEvalBranchQuota(1_000_000);
    var buf: AsmBuf = .{};

    // =========================================================================
    // Shared 1-round loop: %rcx = remaining rounds (1..24), %r8 = &RC[start]
    // Preserves %rdi, %rsi, %rdx, %r9, %r10. Clobbers %rcx, %r8, %xmm0..%xmm31.
    // =========================================================================
    buf.str(".p2align 4\n");
    buf.str(L);
    buf.str("round_loop:\n");
    // 1. Parity C[0..4] -> xmm25..xmm29 (zero vmovdqa64).
    for (0..5) |x| {
        buf.str("vpxorq ");
        buf.xmm(x + 5);
        buf.str(", ");
        buf.xmm(x);
        buf.str(", ");
        buf.xmm(25 + x);
        buf.str("\nvpternlogq $0x96, ");
        buf.xmm(x + 15);
        buf.str(", ");
        buf.xmm(x + 10);
        buf.str(", ");
        buf.xmm(25 + x);
        buf.str("\nvpxorq ");
        buf.xmm(x + 20);
        buf.str(", ");
        buf.xmm(25 + x);
        buf.str(", ");
        buf.xmm(25 + x);
        buf.str("\n");
    }
    // 2. Theta: dual-interleave rotl(C[x+1], 1) + vpternlogq $0x96.
    const d_regs = [5]usize{ 30, 31, 30, 31, 30 };
    buf.str("vprolq $1, %xmm26, %xmm30\n");
    for (0..5) |x| {
        if (x < 4) {
            buf.str("vprolq $1, ");
            buf.xmm(25 + (x + 2) % 5);
            buf.str(", ");
            buf.xmm(d_regs[x + 1]);
            buf.str("\n");
        }
        for (0..5) |y| {
            buf.str("vpternlogq $0x96, ");
            buf.xmm(d_regs[x]);
            buf.str(", ");
            buf.xmm(25 + (x + 4) % 5);
            buf.str(", ");
            buf.xmm(x + 5 * y);
            buf.str("\n");
        }
    }
    // 3. Fused Rho+Pi + in-place Chi + Iota.
    emitFusedRhoPi(&buf);
    emitChiIota(&buf, "%r8");
    buf.str("add $8, %r8\ndec %ecx\njnz ");
    buf.str(L);
    buf.str("round_loop\nret\n");

    // =========================================================================
    // voltaire_keccak_permute_avx512(state=%rdi, rc=%rsi)
    // =========================================================================
    buf.entry("voltaire_keccak_permute_avx512");
    for (0..25) |i| {
        buf.str("vmovq ");
        buf.num(i * 8);
        buf.str("(%rdi), ");
        buf.xmm(i);
        buf.str("\n");
    }
    buf.str("mov %rsi, %r8\nmov $24, %ecx\ncall ");
    buf.str(L);
    buf.str("round_loop\n");
    for (0..25) |i| {
        buf.str("vmovq ");
        buf.xmm(i);
        buf.str(", ");
        buf.num(i * 8);
        buf.str("(%rdi)\n");
    }
    buf.str("ret\n");

    // =========================================================================
    // voltaire_keccak_absorb_avx512(state=%rdi, data=%rsi, blocks=%rdx, rc=%rcx)
    // Absorbs `blocks` 136-byte rate blocks keeping xmm0..xmm24 live across all blocks.
    // =========================================================================
    buf.entry("voltaire_keccak_absorb_avx512");
    buf.str("test %rdx, %rdx\njz 9f\n");
    buf.str("mov %rcx, %r9\n");
    for (0..25) |i| {
        buf.str("vmovq ");
        buf.num(i * 8);
        buf.str("(%rdi), ");
        buf.xmm(i);
        buf.str("\n");
    }
    buf.str(".p2align 4\n8:\n");
    for (0..17) |i| {
        buf.str("vmovq ");
        buf.num(i * 8);
        buf.str("(%rsi), %xmm30\nvpxorq %xmm30, ");
        buf.xmm(i);
        buf.str(", ");
        buf.xmm(i);
        buf.str("\n");
    }
    buf.str("mov %r9, %r8\nmov $24, %ecx\ncall ");
    buf.str(L);
    buf.str("round_loop\nadd $136, %rsi\ndec %rdx\njnz 8b\n");
    for (0..25) |i| {
        buf.str("vmovq ");
        buf.xmm(i);
        buf.str(", ");
        buf.num(i * 8);
        buf.str("(%rdi)\n");
    }
    buf.str("9:\nret\n");

    // =========================================================================
    // voltaire_keccak_fixed32_avx512(in=%rdi, out=%rsi, rc=%rdx)
    // =========================================================================
    buf.entry("voltaire_keccak_fixed32_avx512");
    for (0..4) |i| {
        buf.str("vmovq ");
        buf.num(i * 8);
        buf.str("(%rdi), ");
        buf.xmm(i);
        buf.str("\n");
    }
    buf.str("mov $1, %eax; vmovq %rax, %xmm4\n");
    buf.str("movabs $0x8000000000000000, %rax; vmovq %rax, %xmm16\n");
    buf.str("vmovdqa64 %xmm0, %xmm25\n");
    buf.str("vpxorq %xmm16, %xmm1, %xmm26\n");
    buf.str("vmovdqa64 %xmm2, %xmm27\n");
    buf.str("vmovdqa64 %xmm3, %xmm28\n");
    buf.str("vmovdqa64 %xmm4, %xmm29\n");
    emitRound0Specialized(&buf, 4, "%rdx");
    buf.str("lea 8(%rdx), %r8\nmov $23, %ecx\ncall ");
    buf.str(L);
    buf.str("round_loop\n");
    for (0..4) |i| {
        buf.str("vmovq ");
        buf.xmm(i);
        buf.str(", ");
        buf.num(i * 8);
        buf.str("(%rsi)\n");
    }
    buf.str("ret\n");

    // =========================================================================
    // voltaire_keccak_fixed64_avx512(in=%rdi, out=%rsi, rc=%rdx)
    // =========================================================================
    buf.entry("voltaire_keccak_fixed64_avx512");
    for (0..8) |i| {
        buf.str("vmovq ");
        buf.num(i * 8);
        buf.str("(%rdi), ");
        buf.xmm(i);
        buf.str("\n");
    }
    buf.str("mov $1, %eax; vmovq %rax, %xmm8\n");
    buf.str("movabs $0x8000000000000000, %rax; vmovq %rax, %xmm16\n");
    buf.str("vpxorq %xmm5, %xmm0, %xmm25\n");
    buf.str("vmovdqa64 %xmm1, %xmm26; vpternlogq $0x96, %xmm16, %xmm6, %xmm26\n");
    buf.str("vpxorq %xmm7, %xmm2, %xmm27\n");
    buf.str("vpxorq %xmm8, %xmm3, %xmm28\n");
    buf.str("vmovdqa64 %xmm4, %xmm29\n");
    emitRound0Specialized(&buf, 8, "%rdx");
    buf.str("lea 8(%rdx), %r8\nmov $23, %ecx\ncall ");
    buf.str(L);
    buf.str("round_loop\n");
    for (0..4) |i| {
        buf.str("vmovq ");
        buf.xmm(i);
        buf.str(", ");
        buf.num(i * 8);
        buf.str("(%rsi)\n");
    }
    buf.str("ret\n");

    const out = buf.data[0..buf.len].*;
    break :blk &out;
};

comptime {
    if (asm_supported) {
        asm (avx512_kernels_asm);
    }
}

extern fn voltaire_keccak_permute_avx512(state: *[25]u64, rc: *const [24]u64) callconv(.c) void;
extern fn voltaire_keccak_absorb_avx512(
    state: *[25]u64,
    data: [*]const u8,
    blocks: usize,
    rc: *const [24]u64,
) callconv(.c) void;
extern fn voltaire_keccak_fixed32_avx512(input: *const [32]u8, out: *[4]u64, rc: *const [24]u64) callconv(.c) void;
extern fn voltaire_keccak_fixed64_avx512(input: *const [64]u8, out: *[4]u64, rc: *const [24]u64) callconv(.c) void;

pub inline fn permuteAvx512(state: *[25]u64, rc: *const [24]u64) void {
    voltaire_keccak_permute_avx512(state, rc);
}

pub inline fn absorbBlocksAvx512(state: *[25]u64, data: [*]const u8, blocks: usize, rc: *const [24]u64) void {
    voltaire_keccak_absorb_avx512(state, data, blocks, rc);
}

pub inline fn fixed32Avx512(input: *const [32]u8, rc: *const [24]u64) [4]u64 {
    var out: [4]u64 = undefined;
    voltaire_keccak_fixed32_avx512(input, &out, rc);
    return out;
}

pub inline fn fixed64Avx512(input: *const [64]u8, rc: *const [24]u64) [4]u64 {
    var out: [4]u64 = undefined;
    voltaire_keccak_fixed64_avx512(input, &out, rc);
    return out;
}
