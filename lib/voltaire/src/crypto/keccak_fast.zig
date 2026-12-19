//! Zero-FFI Keccak-256 with single-block fast paths (32B, 64B, <=135B),
//! ARMv8.2-A SHA3 hardware instructions (`EOR3`/`RAX1`/`XAR`/`BCAX`) on Apple Silicon,
//! and Round-0 specialized 2-round-unrolled scalar Keccak-f[1600] for x86_64/portable.
const std = @import("std");
const builtin = @import("builtin");
const keccak_x64 = @import("keccak_x64.zig");

pub const EMPTY_HASH_WORD: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
pub const EMPTY_HASH_BYTES: [32]u8 = .{
    0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c,
    0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0,
    0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b,
    0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70,
};

const RATE_BYTES: usize = 136;
const RATE_WORDS: usize = 17;

const RC: [24]u64 = .{
    0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000,
    0x000000000000808b, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
    0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a,
    0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003,
    0x8000000000008002, 0x8000000000000080, 0x000000000000800a, 0x800000008000000a,
    0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
};

/// FIPS-202 rotation offsets indexed by `x + 5 * y`, derived directly from the spec recurrence.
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

/// Pi destination index `y + 5 * ((2*x + 3*y) % 5)` for each source lane `x + 5 * y`.
const PI_DEST: [25]usize = blk: {
    var d: [25]usize = undefined;
    for (0..5) |y| {
        for (0..5) |x| {
            d[x + 5 * y] = y + 5 * ((2 * x + 3 * y) % 5);
        }
    }
    break :blk d;
};

const has_arm64_sha3 = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .sha3);

const AsmBuf = struct {
    data: [96 * 1024]u8 = undefined,
    len: usize = 0,

    fn str(self: *AsmBuf, s: []const u8) void {
        @memcpy(self.data[self.len..][0..s.len], s);
        self.len += s.len;
    }

    fn num(self: *AsmBuf, v: usize) void {
        if (v >= 100) self.data[self.len] = '0' + @as(u8, @intCast(v / 100));
        if (v >= 100) self.len += 1;
        if (v >= 10) self.data[self.len] = '0' + @as(u8, @intCast((v / 10) % 10));
        if (v >= 10) self.len += 1;
        self.data[self.len] = '0' + @as(u8, @intCast(v % 10));
        self.len += 1;
    }

    fn vreg(self: *AsmBuf, r: u8, suffix: []const u8) void {
        self.str("v");
        self.num(r);
        self.str(suffix);
    }

    fn dreg(self: *AsmBuf, r: u8) void {
        self.str("d");
        self.num(r);
    }

    fn slice(self: *const AsmBuf) []const u8 {
        return self.data[0..self.len];
    }
};

fn emitArm64Col(buf: *AsmBuf, reg: [25]u8, x: usize, d_reg: u8, zero_from: usize) void {
    for (0..5) |y| {
        const idx = x + 5 * y;
        const r = reg[idx];
        const is_zero = zero_from < 25 and idx > zero_from and idx != 16;
        const src_r: u8 = if (is_zero) 24 else r;
        if (RHO[idx] == 0) {
            buf.str("eor ");
            buf.vreg(r, ".16b, ");
            buf.vreg(src_r, ".16b, ");
            buf.vreg(d_reg, ".16b\n");
        } else {
            buf.str("xar ");
            buf.vreg(r, ".2d, ");
            buf.vreg(src_r, ".2d, ");
            buf.vreg(d_reg, ".2d, #");
            buf.num(64 - @as(usize, RHO[idx]));
            buf.str("\n");
        }
    }
}

fn emitArm64Parity(buf: *AsmBuf, reg: [25]u8, free: [5]u8) void {
    for (0..5) |x| {
        buf.str("eor3 ");
        buf.vreg(free[x], ".16b, ");
        buf.vreg(reg[x], ".16b, ");
        buf.vreg(reg[x + 5], ".16b, ");
        buf.vreg(reg[x + 10], ".16b\n");
    }
    for (0..5) |x| {
        buf.str("eor3 ");
        buf.vreg(free[x], ".16b, ");
        buf.vreg(free[x], ".16b, ");
        buf.vreg(reg[x + 15], ".16b, ");
        buf.vreg(reg[x + 20], ".16b\n");
    }
}

fn emitArm64RoundBody(
    buf: *AsmBuf,
    reg: *[25]u8,
    free: *[5]u8,
    round: usize,
    zero_from: usize,
    rc_reg: []const u8,
    comptime row0_only: bool,
) void {
    // Dual-interleave rax1 across v30/v31 so column X+1's D is ready before column X finishes.
    const d_regs = [5]u8{ 30, 31, 30, 31, 30 };
    buf.str("rax1 v30.2d, ");
    buf.vreg(free[4], ".2d, ");
    buf.vreg(free[1], ".2d\n");
    for (0..5) |x| {
        if (x < 4) {
            buf.str("rax1 ");
            buf.vreg(d_regs[x + 1], ".2d, ");
            buf.vreg(free[(x + 5) % 5], ".2d, ");
            buf.vreg(free[(x + 2) % 5], ".2d\n");
        } else {
            buf.str("ldr d31, [");
            buf.str(rc_reg);
            buf.str(", #");
            buf.num(round * 8);
            buf.str("]\n");
        }
        if (comptime row0_only) {
            // Only row y = 0 (lanes 0..3) is read after round 23; PI_SRC[0..4] = {0, 6, 12, 18, 24}.
            const idx = 6 * x;
            const r = reg[idx];
            if (RHO[idx] == 0) {
                buf.str("eor ");
                buf.vreg(r, ".16b, ");
                buf.vreg(r, ".16b, ");
                buf.vreg(d_regs[x], ".16b\n");
            } else {
                buf.str("xar ");
                buf.vreg(r, ".2d, ");
                buf.vreg(r, ".2d, ");
                buf.vreg(d_regs[x], ".2d, #");
                buf.num(64 - @as(usize, RHO[idx]));
                buf.str("\n");
            }
        } else {
            emitArm64Col(buf, reg.*, x, d_regs[x], zero_from);
        }
    }
    if (comptime row0_only) {
        const src = [5]u8{
            reg[PI_SRC[0]], reg[PI_SRC[1]], reg[PI_SRC[2]],
            reg[PI_SRC[3]], reg[PI_SRC[4]],
        };
        const dst = free.*;
        for (0..4) |x| {
            buf.str("bcax ");
            buf.vreg(dst[x], ".16b, ");
            buf.vreg(src[x], ".16b, ");
            buf.vreg(src[(x + 2) % 5], ".16b, ");
            buf.vreg(src[(x + 1) % 5], ".16b\n");
            reg[x] = dst[x];
        }
        buf.str("eor ");
        buf.vreg(dst[0], ".16b, ");
        buf.vreg(dst[0], ".16b, v31.16b\n");
        return;
    }
    var next_reg: [25]u8 = undefined;
    var dst = free.*;
    for (0..5) |y| {
        const row = 5 * y;
        const src = [5]u8{
            reg[PI_SRC[row + 0]], reg[PI_SRC[row + 1]], reg[PI_SRC[row + 2]],
            reg[PI_SRC[row + 3]], reg[PI_SRC[row + 4]],
        };
        for (0..5) |x| {
            buf.str("bcax ");
            buf.vreg(dst[x], ".16b, ");
            buf.vreg(src[x], ".16b, ");
            buf.vreg(src[(x + 2) % 5], ".16b, ");
            buf.vreg(src[(x + 1) % 5], ".16b\n");
            next_reg[row + x] = dst[x];
        }
        if (y == 0) {
            buf.str("eor ");
            buf.vreg(dst[0], ".16b, ");
            buf.vreg(dst[0], ".16b, v31.16b\n");
        }
        dst = src;
    }
    reg.* = next_reg;
    free.* = dst;
    if (round < 23) emitArm64Parity(buf, reg.*, free.*);
}

const Arm64RegState = struct {
    reg: [25]u8,
    free: [5]u8,
};

fn emitArm64Round0(buf: *AsmBuf, zero_from: usize, rc_reg: []const u8) Arm64RegState {
    var reg: [25]u8 = undefined;
    for (0..25) |i| reg[i] = @intCast(i);
    var free = [5]u8{ 25, 26, 27, 28, 29 };
    if (zero_from == 4) {
        buf.str("mov v25.16b, v0.16b\neor v26.16b, v1.16b, v16.16b\n");
        buf.str("mov v27.16b, v2.16b\nmov v28.16b, v3.16b\nmov v29.16b, v4.16b\n");
    } else if (zero_from == 8) {
        buf.str("eor v25.16b, v0.16b, v5.16b\neor3 v26.16b, v1.16b, v6.16b, v16.16b\n");
        buf.str("eor v27.16b, v2.16b, v7.16b\neor v28.16b, v3.16b, v8.16b\nmov v29.16b, v4.16b\n");
    } else {
        emitArm64Parity(buf, reg, free);
    }
    emitArm64RoundBody(buf, &reg, &free, 0, zero_from, rc_reg, false);
    return .{ .reg = reg, .free = free };
}

/// Shared register state after round 0 (identical regardless of `zero_from`) and
/// after round 22, plus the single shared rounds 1..22 assembly body (~5.8 KiB total
/// instead of 5 duplicated 6.5 KiB unrolled kernels).
const arm64_tail_build = blk: {
    @setEvalBranchQuota(500_000);
    var dummy: AsmBuf = .{};
    var st = emitArm64Round0(&dummy, 25, "x8");
    var buf: AsmBuf = .{};
    buf.str("hint #34\n");
    for (1..23) |r| emitArm64RoundBody(&buf, &st.reg, &st.free, r, 25, "x8", false);
    buf.str("ret\n");
    const code = buf.data[0..buf.len].*;
    break :blk .{ .code = code, .after_r22 = st };
};

fn keccakArm64Rounds1To22Impl() callconv(.naked) void {
    asm volatile (&arm64_tail_build.code);
}

fn emitArm64AllRoundsViaTail(buf: *AsmBuf, zero_from: usize, comptime row0_only: bool) [25]u8 {
    _ = emitArm64Round0(buf, zero_from, "x8");
    // Preserve LR in x12 (explicitly clobbered) across `blr` so leaf callers never lose x30
    // even when LLVM omits a frame pointer under ReleaseFast.
    buf.str("mov x12, x30\nblr %[tail]\nmov x30, x12\n");
    var st = arm64_tail_build.after_r22;
    emitArm64RoundBody(buf, &st.reg, &st.free, 23, 25, "x8", row0_only);
    return st.reg;
}

const arm64_permute_asm: []const u8 = blk: {
    @setEvalBranchQuota(500_000);
    var buf: AsmBuf = .{};
    for (0..12) |k| {
        buf.str("ldp ");
        buf.dreg(@intCast(2 * k));
        buf.str(", ");
        buf.dreg(@intCast(2 * k + 1));
        buf.str(", [%[st], #");
        buf.num(16 * k);
        buf.str("]\n");
    }
    buf.str("ldr d24, [%[st], #192]\n");
    const reg = emitArm64AllRoundsViaTail(&buf, 25, false);
    for (0..12) |k| {
        buf.str("stp ");
        buf.dreg(reg[2 * k]);
        buf.str(", ");
        buf.dreg(reg[2 * k + 1]);
        buf.str(", [%[st], #");
        buf.num(16 * k);
        buf.str("]\n");
    }
    buf.str("str ");
    buf.dreg(reg[24]);
    buf.str(", [%[st], #192]\n");
    const out = buf.data[0..buf.len].*;
    break :blk &out;
};

fn buildArm64DirectBytesAsm(comptime words: usize) []const u8 {
    @setEvalBranchQuota(500_000);
    var buf: AsmBuf = .{};
    for (0..words / 2) |k| {
        buf.str("ldp ");
        buf.dreg(@intCast(2 * k));
        buf.str(", ");
        buf.dreg(@intCast(2 * k + 1));
        buf.str(", [%[in], #");
        buf.num(16 * k);
        buf.str("]\n");
    }
    buf.str("fmov ");
    buf.dreg(@intCast(words));
    buf.str(", %[pad_lo]\nfmov d16, %[pad_hi]\nmovi v24.16b, #0\n");
    const reg = emitArm64AllRoundsViaTail(&buf, words, true);
    buf.str("zip1 v30.2d, ");
    buf.vreg(reg[0], ".2d, ");
    buf.vreg(reg[1], ".2d\nzip1 v31.2d, ");
    buf.vreg(reg[2], ".2d, ");
    buf.vreg(reg[3], ".2d\nstp q30, q31, [%[out]]\n");
    const out = buf.data[0..buf.len].*;
    return &out;
}

fn emitArm64AllRoundsUnrolled(buf: *AsmBuf, zero_from: usize, rc_reg: []const u8, comptime row0_only: bool) [25]u8 {
    var st = emitArm64Round0(buf, zero_from, rc_reg);
    for (1..23) |r| emitArm64RoundBody(buf, &st.reg, &st.free, r, 25, rc_reg, false);
    emitArm64RoundBody(buf, &st.reg, &st.free, 23, 25, rc_reg, row0_only);
    return st.reg;
}

fn buildArm64DirectWordAsm(comptime words: usize) []const u8 {
    @setEvalBranchQuota(500_000);
    var buf: AsmBuf = .{};
    for (0..words / 2) |k| {
        buf.str("ldp ");
        buf.dreg(@intCast(2 * k));
        buf.str(", ");
        buf.dreg(@intCast(2 * k + 1));
        buf.str(", [%[in], #");
        buf.num(16 * k);
        buf.str("]\n");
    }
    buf.str("fmov ");
    buf.dreg(@intCast(words));
    buf.str(", %[pad_lo]\nfmov d16, %[pad_hi]\nmovi v24.16b, #0\n");
    // Unrolled hot 32B/64B word paths (zero indirect blr overhead) + truncated
    // 16-insn round 23 (-41 dead SHA3 ops) + 64-bit GPR stores (`stp x`) to avoid
    // Apple Silicon 128b-SIMD -> 64b-GPR store-forwarding stalls.
    const reg = emitArm64AllRoundsUnrolled(&buf, words, "%[rc]", true);
    buf.str("fmov x9, ");
    buf.dreg(reg[3]);
    buf.str("\nfmov x10, ");
    buf.dreg(reg[2]);
    buf.str("\nfmov x11, ");
    buf.dreg(reg[1]);
    buf.str("\nfmov x12, ");
    buf.dreg(reg[0]);
    buf.str("\nrev x9, x9\nrev x10, x10\nrev x11, x11\nrev x12, x12\n");
    buf.str("stp x9, x10, [%[out]]\nstp x11, x12, [%[out], #16]\n");
    const out = buf.data[0..buf.len].*;
    return &out;
}

const arm64_bytes32_asm = buildArm64DirectBytesAsm(4);
const arm64_bytes64_asm = buildArm64DirectBytesAsm(8);
const arm64_word32_asm = buildArm64DirectWordAsm(4);
const arm64_word64_asm = buildArm64DirectWordAsm(8);

pub const has_arm64_direct_word = has_arm64_sha3;
pub const has_direct_word = true;

inline fn runArm64DirectWord(comptime words: usize, input: *const [words * 8]u8, out: *u256) u32 {
    const code = comptime if (words == 4) arm64_word32_asm else arm64_word64_asm;
    return asm volatile (code ++ "mov %[ret:w], #0\n"
        : [ret] "=r" (-> u32),
        : [in] "r" (input),
          [out] "r" (out),
          [rc] "r" (&RC),
          [pad_lo] "r" (@as(u64, 0x01)),
          [pad_hi] "r" (@as(u64, 0x8000_0000_0000_0000)),
        : .{
          .x9 = true,
          .x10 = true,
          .x11 = true,
          .x12 = true,
          .v0 = true,
          .v1 = true,
          .v2 = true,
          .v3 = true,
          .v4 = true,
          .v5 = true,
          .v6 = true,
          .v7 = true,
          .v8 = true,
          .v9 = true,
          .v10 = true,
          .v11 = true,
          .v12 = true,
          .v13 = true,
          .v14 = true,
          .v15 = true,
          .v16 = true,
          .v17 = true,
          .v18 = true,
          .v19 = true,
          .v20 = true,
          .v21 = true,
          .v22 = true,
          .v23 = true,
          .v24 = true,
          .v25 = true,
          .v26 = true,
          .v27 = true,
          .v28 = true,
          .v29 = true,
          .v30 = true,
          .v31 = true,
          .memory = true,
        });
}

/// Direct C-ABI 32B Keccak-256 writing the big-endian EVM `u256` word directly to `out`
/// and returning `0` so callers (such as JIT trampolines) can tail-call it with zero stack frame.
pub noinline fn keccak256Arm64Word32(input: *const [32]u8, out: *u256) callconv(.c) u32 {
    return runArm64DirectWord(4, input, out);
}

/// Direct C-ABI 64B Keccak-256 writing the big-endian EVM `u256` word directly to `out`
/// and returning `0`.
pub noinline fn keccak256Arm64Word64(input: *const [64]u8, out: *u256) callconv(.c) u32 {
    return runArm64DirectWord(8, input, out);
}

noinline fn permuteArm64Sha3(state: *[25]u64) void {
    const tail: *const fn () callconv(.naked) void = &keccakArm64Rounds1To22Impl;
    asm volatile (arm64_permute_asm
        :
        : [st] "r" (state),
          [rc] "{x8}" (&RC),
          [tail] "r" (tail),
        : .{
          .x12 = true,
          .x30 = true,
          .v0 = true,
          .v1 = true,
          .v2 = true,
          .v3 = true,
          .v4 = true,
          .v5 = true,
          .v6 = true,
          .v7 = true,
          .v8 = true,
          .v9 = true,
          .v10 = true,
          .v11 = true,
          .v12 = true,
          .v13 = true,
          .v14 = true,
          .v15 = true,
          .v16 = true,
          .v17 = true,
          .v18 = true,
          .v19 = true,
          .v20 = true,
          .v21 = true,
          .v22 = true,
          .v23 = true,
          .v24 = true,
          .v25 = true,
          .v26 = true,
          .v27 = true,
          .v28 = true,
          .v29 = true,
          .v30 = true,
          .v31 = true,
          .memory = true,
        });
}

noinline fn keccak256Arm64DirectBytes(comptime words: usize, input: *const [words * 8]u8, out: *[32]u8) void {
    const code = comptime if (words == 4) arm64_bytes32_asm else arm64_bytes64_asm;
    const tail: *const fn () callconv(.naked) void = &keccakArm64Rounds1To22Impl;
    asm volatile (code
        :
        : [in] "r" (input),
          [out] "r" (out),
          [rc] "{x8}" (&RC),
          [tail] "r" (tail),
          [pad_lo] "r" (@as(u64, 0x01)),
          [pad_hi] "r" (@as(u64, 0x8000_0000_0000_0000)),
        : .{
          .x12 = true,
          .x30 = true,
          .v0 = true,
          .v1 = true,
          .v2 = true,
          .v3 = true,
          .v4 = true,
          .v5 = true,
          .v6 = true,
          .v7 = true,
          .v8 = true,
          .v9 = true,
          .v10 = true,
          .v11 = true,
          .v12 = true,
          .v13 = true,
          .v14 = true,
          .v15 = true,
          .v16 = true,
          .v17 = true,
          .v18 = true,
          .v19 = true,
          .v20 = true,
          .v21 = true,
          .v22 = true,
          .v23 = true,
          .v24 = true,
          .v25 = true,
          .v26 = true,
          .v27 = true,
          .v28 = true,
          .v29 = true,
          .v30 = true,
          .v31 = true,
          .memory = true,
        });
}

/// Source lane index `((x + 3*y) % 5) + 5*x` that lands at output `(x, y)` after Pi.
const PI_SRC: [25]usize = blk: {
    var s: [25]usize = undefined;
    for (0..5) |y| {
        for (0..5) |x| {
            s[x + 5 * y] = ((x + 3 * y) % 5) + 5 * x;
        }
    }
    break :blk s;
};

/// Source X column `(x + 3*y) % 5` for output `(x, y)`.
const PI_SRC_X: [25]usize = blk: {
    var sx: [25]usize = undefined;
    for (0..5) |y| {
        for (0..5) |x| {
            sx[x + 5 * y] = (x + 3 * y) % 5;
        }
    }
    break :blk sx;
};

inline fn scalarRoundRowByRow(in: *const [25]u64, out: *[25]u64, c_in: [5]u64, rc: u64) [5]u64 {
    var d: [5]u64 = undefined;
    inline for (0..5) |x| {
        d[x] = c_in[(x + 4) % 5] ^ std.math.rotl(u64, c_in[(x + 1) % 5], 1);
    }
    var c_next: [5]u64 = @splat(0);
    inline for (0..5) |y| {
        const row = 5 * y;
        var b: [5]u64 = undefined;
        inline for (0..5) |x| {
            const src = PI_SRC[row + x];
            b[x] = std.math.rotl(u64, in[src] ^ d[PI_SRC_X[row + x]], RHO[src]);
        }
        inline for (0..5) |x| {
            var v = b[x] ^ (~b[(x + 1) % 5] & b[(x + 2) % 5]);
            if (comptime y == 0 and x == 0) v ^= rc;
            out[row + x] = v;
            c_next[x] ^= v;
        }
    }
    return c_next;
}

inline fn permuteScalarImpl(state: *[25]u64) void {
    var tmp: [25]u64 = undefined;
    var c: [5]u64 = undefined;
    inline for (0..5) |x| {
        c[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20];
    }
    if (comptime builtin.mode == .small) {
        var r: usize = 0;
        while (r < 24) : (r += 1) {
            c = scalarRoundRowByRow(state, &tmp, c, RC[r]);
            state.* = tmp;
        }
        return;
    }
    var r: usize = 0;
    while (r < 24) : (r += 2) {
        c = scalarRoundRowByRow(state, &tmp, c, RC[r]);
        c = scalarRoundRowByRow(&tmp, state, c, RC[r + 1]);
    }
}

/// Round-0 specialized scalar Keccak-256 for fixed 32B (`words=4`) and 64B (`words=8`)
/// inputs: skips zeroing the 200-byte state buffer and keeps parity `c[0..4]` live in
/// registers across all 24 rounds (LLVM emits optimal BMI1/BMI2 `andn`/`rorx` inline).
inline fn scalarFixedHashImpl(comptime words: usize, input: *const [words * 8]u8) [4]u64 {
    var in_w: [words]u64 = undefined;
    inline for (0..words) |i| in_w[i] = loadLe64(input[i * 8 ..][0..8]);
    var c: [5]u64 = undefined;
    if (words == 4) {
        c[0] = in_w[0];
        c[1] = in_w[1] ^ 0x8000_0000_0000_0000;
        c[2] = in_w[2];
        c[3] = in_w[3];
        c[4] = 0x01;
    } else {
        c[0] = in_w[0] ^ in_w[5];
        c[1] = in_w[1] ^ in_w[6] ^ 0x8000_0000_0000_0000;
        c[2] = in_w[2] ^ in_w[7];
        c[3] = in_w[3] ^ 0x01;
        c[4] = in_w[4];
    }
    var d: [5]u64 = undefined;
    inline for (0..5) |x| {
        d[x] = c[(x + 4) % 5] ^ std.math.rotl(u64, c[(x + 1) % 5], 1);
    }
    var a: [25]u64 = undefined;
    var tmp: [25]u64 = undefined;
    var c_next: [5]u64 = @splat(0);
    inline for (0..5) |y| {
        const row = 5 * y;
        var b: [5]u64 = undefined;
        inline for (0..5) |x| {
            const src = PI_SRC[row + x];
            const lane: u64 = if (src < words)
                in_w[src]
            else if (src == words)
                0x01
            else if (src == RATE_WORDS - 1)
                0x8000_0000_0000_0000
            else
                0;
            b[x] = std.math.rotl(u64, lane ^ d[PI_SRC_X[row + x]], RHO[src]);
        }
        inline for (0..5) |x| {
            var v = b[x] ^ (~b[(x + 1) % 5] & b[(x + 2) % 5]);
            if (comptime y == 0 and x == 0) v ^= RC[0];
            tmp[row + x] = v;
            c_next[x] ^= v;
        }
    }
    c = scalarRoundRowByRow(&tmp, &a, c_next, RC[1]);
    var r: usize = 2;
    while (r < 22) : (r += 2) {
        c = scalarRoundRowByRow(&a, &tmp, c, RC[r]);
        c = scalarRoundRowByRow(&tmp, &a, c, RC[r + 1]);
    }
    c = scalarRoundRowByRow(&a, &tmp, c, RC[22]);
    // Round 23: only row y = 0 (lanes 0..3) is read; PI_SRC[0..4] = {0, 6, 12, 18, 24}.
    var d_last: [5]u64 = undefined;
    inline for (0..5) |x| {
        d_last[x] = c[(x + 4) % 5] ^ std.math.rotl(u64, c[(x + 1) % 5], 1);
    }
    var b_last: [5]u64 = undefined;
    inline for (0..5) |x| {
        const src = PI_SRC[x];
        b_last[x] = std.math.rotl(u64, tmp[src] ^ d_last[PI_SRC_X[x]], RHO[src]);
    }
    var out4: [4]u64 = undefined;
    inline for (0..4) |x| {
        var v = b_last[x] ^ (~b_last[(x + 1) % 5] & b_last[(x + 2) % 5]);
        if (comptime x == 0) v ^= RC[23];
        out4[x] = v;
    }
    return out4;
}

noinline fn scalarFixedHash(comptime words: usize, input: *const [words * 8]u8) [4]u64 {
    return scalarFixedHashImpl(words, input);
}

/// Out-of-line dispatcher for fixed 32B/64B Keccak-256. Keeping runtime CPUID
/// dispatch and extern `.c` AVX-512 calls out of inline `keccak256Word` avoids
/// spilling registers inside `preserve_none` opcode handlers on non-AVX-512 CPUs.
noinline fn fixedHash(comptime words: usize, input: *const [words * 8]u8) [4]u64 {
    if (comptime keccak_x64.asm_supported) {
        if (keccak_x64.hasAvx512Vl()) {
            return if (words == 4) keccak_x64.fixed32Avx512(input, &RC) else keccak_x64.fixed64Avx512(input, &RC);
        }
    }
    return scalarFixedHashImpl(words, input);
}

pub noinline fn permute(state: *[25]u64) void {
    if (comptime has_arm64_sha3) {
        permuteArm64Sha3(state);
    } else if (comptime keccak_x64.asm_supported) {
        if (keccak_x64.hasAvx512Vl()) {
            keccak_x64.permuteAvx512(state, &RC);
        } else {
            permuteScalarImpl(state);
        }
    } else {
        permuteScalarImpl(state);
    }
}

pub noinline fn keccak256DirectWord32(input: *const [32]u8, out: *u256) callconv(.c) u32 {
    if (comptime has_arm64_sha3) return keccak256Arm64Word32(input, out);
    if (comptime builtin.mode == .small) {
        const state = absorbAndSqueeze(input);
        out.* = stateToWord(&state);
        return 0;
    }
    if (comptime keccak_x64.asm_supported) {
        if (keccak_x64.hasAvx512Vl()) {
            out.* = words4ToWord(keccak_x64.fixed32Avx512(input, &RC));
            return 0;
        }
    }
    out.* = words4ToWord(scalarFixedHashImpl(4, input));
    return 0;
}

pub noinline fn keccak256DirectWord64(input: *const [64]u8, out: *u256) callconv(.c) u32 {
    if (comptime has_arm64_sha3) return keccak256Arm64Word64(input, out);
    if (comptime builtin.mode == .small) {
        const state = absorbAndSqueeze(input);
        out.* = stateToWord(&state);
        return 0;
    }
    if (comptime keccak_x64.asm_supported) {
        if (keccak_x64.hasAvx512Vl()) {
            out.* = words4ToWord(keccak_x64.fixed64Avx512(input, &RC));
            return 0;
        }
    }
    out.* = words4ToWord(scalarFixedHashImpl(8, input));
    return 0;
}

inline fn loadLe64(bytes: *const [8]u8) u64 {
    return std.mem.littleToNative(u64, @bitCast(bytes.*));
}

inline fn stateToWord(state: *const [25]u64) u256 {
    const l3: u64 = @byteSwap(state[0]);
    const l2: u64 = @byteSwap(state[1]);
    const l1: u64 = @byteSwap(state[2]);
    const l0: u64 = @byteSwap(state[3]);
    return (@as(u256, l3) << 192) | (@as(u256, l2) << 128) | (@as(u256, l1) << 64) | @as(u256, l0);
}

inline fn stateToBytes(state: *const [25]u64, out: *[32]u8) void {
    inline for (0..4) |i| {
        out[i * 8 ..][0..8].* = @bitCast(std.mem.nativeToLittle(u64, state[i]));
    }
}

inline fn absorbAndSqueeze(data: []const u8) [25]u64 {
    var state: [25]u64 = @splat(0);
    if (data.len == 32) {
        @branchHint(.likely);
        inline for (0..4) |i| state[i] = loadLe64(data[i * 8 ..][0..8]);
        state[4] = 0x01;
        state[RATE_WORDS - 1] = 0x8000_0000_0000_0000;
        permute(&state);
        return state;
    }
    if (data.len == 64) {
        @branchHint(.likely);
        inline for (0..8) |i| state[i] = loadLe64(data[i * 8 ..][0..8]);
        state[8] = 0x01;
        state[RATE_WORDS - 1] = 0x8000_0000_0000_0000;
        permute(&state);
        return state;
    }
    if (data.len < RATE_BYTES) {
        var block: [RATE_BYTES]u8 align(8) = @splat(0);
        @memcpy(block[0..data.len], data);
        block[data.len] = 0x01;
        block[RATE_BYTES - 1] |= 0x80;
        inline for (0..RATE_WORDS) |i| state[i] = loadLe64(block[i * 8 ..][0..8]);
        permute(&state);
        return state;
    }
    absorbMulti(&state, data);
    return state;
}

noinline fn absorbMulti(state: *[25]u64, data: []const u8) void {
    var off: usize = 0;
    if (comptime keccak_x64.asm_supported) {
        if (keccak_x64.hasAvx512Vl()) {
            const blocks = data.len / RATE_BYTES;
            if (blocks != 0) {
                keccak_x64.absorbBlocksAvx512(state, data.ptr, blocks, &RC);
                off = blocks * RATE_BYTES;
            }
            var tail: [RATE_BYTES]u8 align(8) = @splat(0);
            const rem = data.len - off;
            @memcpy(tail[0..rem], data[off..]);
            tail[rem] = 0x01;
            tail[RATE_BYTES - 1] |= 0x80;
            inline for (0..RATE_WORDS) |i| state[i] ^= loadLe64(tail[i * 8 ..][0..8]);
            keccak_x64.permuteAvx512(state, &RC);
            return;
        }
    }
    while (off + RATE_BYTES <= data.len) : (off += RATE_BYTES) {
        const chunk = data[off..][0..RATE_BYTES];
        inline for (0..RATE_WORDS) |i| state[i] ^= loadLe64(chunk[i * 8 ..][0..8]);
        if (comptime has_arm64_sha3) {
            permuteArm64Sha3(state);
        } else {
            permuteScalarImpl(state);
        }
    }
    var tail: [RATE_BYTES]u8 align(8) = @splat(0);
    const rem = data.len - off;
    @memcpy(tail[0..rem], data[off..]);
    tail[rem] = 0x01;
    tail[RATE_BYTES - 1] |= 0x80;
    inline for (0..RATE_WORDS) |i| state[i] ^= loadLe64(tail[i * 8 ..][0..8]);
    if (comptime has_arm64_sha3) {
        permuteArm64Sha3(state);
    } else {
        permuteScalarImpl(state);
    }
}

inline fn words4ToWord(w: [4]u64) u256 {
    const l3: u64 = @byteSwap(w[0]);
    const l2: u64 = @byteSwap(w[1]);
    const l1: u64 = @byteSwap(w[2]);
    const l0: u64 = @byteSwap(w[3]);
    return (@as(u256, l3) << 192) | (@as(u256, l2) << 128) | (@as(u256, l1) << 64) | @as(u256, l0);
}

inline fn words4ToBytes(w: [4]u64, out: *[32]u8) void {
    inline for (0..4) |i| {
        out[i * 8 ..][0..8].* = @bitCast(std.mem.nativeToLittle(u64, w[i]));
    }
}

/// Compute Keccak-256 directly as a big-endian EVM `u256` word (zero intermediate copy).
pub inline fn keccak256Word(data: []const u8) u256 {
    if (data.len == 0) return EMPTY_HASH_WORD;
    if (comptime has_arm64_sha3) {
        if (data.len == 32) {
            @branchHint(.likely);
            var out: u256 = undefined;
            _ = keccak256Arm64Word32(data[0..32], &out);
            return out;
        }
        if (data.len == 64) {
            @branchHint(.likely);
            var out: u256 = undefined;
            _ = keccak256Arm64Word64(data[0..64], &out);
            return out;
        }
    } else if (comptime builtin.mode != .small) {
        if (data.len == 32) {
            @branchHint(.likely);
            return words4ToWord(fixedHash(4, data[0..32]));
        }
        if (data.len == 64) {
            @branchHint(.likely);
            return words4ToWord(fixedHash(8, data[0..64]));
        }
    }
    const state = absorbAndSqueeze(data);
    return stateToWord(&state);
}

/// Compute Keccak-256 into a 32-byte digest buffer.
pub fn keccak256Bytes(data: []const u8, out: *[32]u8) void {
    if (data.len == 0) {
        out.* = EMPTY_HASH_BYTES;
        return;
    }
    if (comptime has_arm64_sha3) {
        if (data.len == 32) {
            @branchHint(.likely);
            keccak256Arm64DirectBytes(4, data[0..32], out);
            return;
        }
        if (data.len == 64) {
            @branchHint(.likely);
            keccak256Arm64DirectBytes(8, data[0..64], out);
            return;
        }
    } else if (comptime builtin.mode != .small) {
        if (data.len == 32) {
            @branchHint(.likely);
            words4ToBytes(fixedHash(4, data[0..32]), out);
            return;
        }
        if (data.len == 64) {
            @branchHint(.likely);
            words4ToBytes(fixedHash(8, data[0..64]), out);
            return;
        }
    }
    const state = absorbAndSqueeze(data);
    stateToBytes(&state, out);
}

test "keccak_fast matches std Keccak256 across 0..420 byte lengths" {
    var buf: [420]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);

    for (0..buf.len + 1) |len| {
        const slice = buf[0..len];
        var expected: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(slice, &expected, .{});
        var actual: [32]u8 = undefined;
        keccak256Bytes(slice, &actual);
        try std.testing.expectEqualSlices(u8, &expected, &actual);

        const expected_word = std.mem.readInt(u256, &expected, .big);
        try std.testing.expectEqual(expected_word, keccak256Word(slice));
    }
}

test "scalarFixedHash matches std Keccak256 on all architectures (32B and 64B)" {
    var prng = std.Random.DefaultPrng.init(0x1ecca_0001);
    const rand = prng.random();

    const patterns = [_]u8{ 0x00, 0xFF, 0x01, 0x80, 0xAA, 0x55 };
    for (patterns) |pat| {
        const in32: [32]u8 = @splat(pat);
        var exp32: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&in32, &exp32, .{});
        var act32: [32]u8 = undefined;
        words4ToBytes(scalarFixedHash(4, &in32), &act32);
        try std.testing.expectEqualSlices(u8, &exp32, &act32);

        const in64: [64]u8 = @splat(pat);
        var exp64: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&in64, &exp64, .{});
        var act64: [32]u8 = undefined;
        words4ToBytes(scalarFixedHash(8, &in64), &act64);
        try std.testing.expectEqualSlices(u8, &exp64, &act64);
    }

    for (0..128) |_| {
        var in32: [32]u8 = undefined;
        rand.bytes(&in32);
        var exp32: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&in32, &exp32, .{});
        var act32: [32]u8 = undefined;
        words4ToBytes(scalarFixedHash(4, &in32), &act32);
        try std.testing.expectEqualSlices(u8, &exp32, &act32);
        try std.testing.expectEqual(std.mem.readInt(u256, &exp32, .big), words4ToWord(scalarFixedHash(4, &in32)));

        var in64: [64]u8 = undefined;
        rand.bytes(&in64);
        var exp64: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&in64, &exp64, .{});
        var act64: [32]u8 = undefined;
        words4ToBytes(scalarFixedHash(8, &in64), &act64);
        try std.testing.expectEqualSlices(u8, &exp64, &act64);
        try std.testing.expectEqual(std.mem.readInt(u256, &exp64, .big), words4ToWord(scalarFixedHash(8, &in64)));
    }
}

test "keccak_fast direct 32B/64B and multi-block 10KB match std Keccak256" {
    var prng = std.Random.DefaultPrng.init(0x1ecca_0002);
    const rand = prng.random();

    for (0..64) |_| {
        var in32: [32]u8 = undefined;
        rand.bytes(&in32);
        var exp32: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&in32, &exp32, .{});
        var w32: u256 = 0;
        try std.testing.expectEqual(@as(u32, 0), keccak256DirectWord32(&in32, &w32));
        try std.testing.expectEqual(std.mem.readInt(u256, &exp32, .big), w32);

        var in64: [64]u8 = undefined;
        rand.bytes(&in64);
        var exp64: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&in64, &exp64, .{});
        var w64: u256 = 0;
        try std.testing.expectEqual(@as(u32, 0), keccak256DirectWord64(&in64, &w64));
        try std.testing.expectEqual(std.mem.readInt(u256, &exp64, .big), w64);
    }

    var big: [10240]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i *% 131 +% 7);
    const sizes = [_]usize{ 135, 136, 137, 271, 272, 273, 1024, 4096, 10000, 10240 };
    for (sizes) |sz| {
        var exp: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(big[0..sz], &exp, .{});
        var act: [32]u8 = undefined;
        keccak256Bytes(big[0..sz], &act);
        try std.testing.expectEqualSlices(u8, &exp, &act);
        try std.testing.expectEqual(std.mem.readInt(u256, &exp, .big), keccak256Word(big[0..sz]));
    }
}
