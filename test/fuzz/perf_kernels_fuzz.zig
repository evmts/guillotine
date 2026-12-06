//! Differential & Concurrency Fuzz Suite for Hot Performance Kernels
//!
//! Directly fuzzes the newest high-ROI optimization kernels against independent
//! mathematical and reference oracles:
//!   1. `fuzzBarrettMulmodDifferential`: 4-way cached normalized Barrett `MULMOD`
//!      (`src/core/barrett_mulmod.zig`) across all 64 shift classes, cache thrashing
//!      (>4 rotating moduli), curve primes, and reduced/unreduced operands vs Knuth-D.
//!   2. `fuzzKeccakFastRound0Differential`: Round-0 specialized Keccak-256 + ARMv8.2
//!      SHA3 hardware asm (`lib/voltaire/src/crypto/keccak_fast.zig`) across all lengths
//!      0..512 (32B, 64B, <=135B, 136B rate boundary, multi-block) vs `std.crypto` Keccak256.
//!   3. `fuzzBn254FpMontCiosDifferential`: Hand-written ARM64 CIOS Montgomery assembly +
//!      `reduceSmallMultiple` table (`lib/voltaire/src/crypto/bn254/FpMont.zig`) vs
//!      pure `u512` modular arithmetic oracle.
//!   4. `fuzzNeonCalldataGasDifferential`: ARM64 NEON / x86-64 SIMD zero-byte calldata
//!      counting (`src/eips_and_hardforks/eips.zig`) across all sub-slice alignments
//!      (0..15) and SIMD tail / 255-vector batch boundaries vs scalar byte-by-byte oracle.
//!   5. `fuzzJitAsyncCompilerDifferential`: Off-thread `AsyncCompiler` + `JitCache`
//!      (byte-budget eviction, gas-weighted admission, OOM injection, concurrent submit/
//!      drain/waitIdle/deinit) + native execution parity vs Tier 1 interpreter.

const std = @import("std");
const builtin = @import("builtin");
const evm = @import("evm");
const crypto = @import("crypto");
const jit = evm.jit;
const primitives = @import("voltaire");
const fuzz_alloc = @import("fuzz_alloc.zig");

const barrett = evm.barrett_mulmod;
const wide_arith = evm.wide_arith;
const keccak_fast = crypto.keccak_fast;
const FpMont = crypto.bn254.FpMont;
const FP_MOD = crypto.bn254.FP_MOD;
const Eips = evm.Eips;
const Hardfork = evm.Hardfork;
const Address = primitives.Address.Address;

const ByteCursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn next(self: *ByteCursor) u8 {
        if (self.data.len == 0) return 0;
        const b = self.data[self.pos % self.data.len];
        self.pos +%= 1;
        return b;
    }

    fn nextU64(self: *ByteCursor) u64 {
        var v: u64 = 0;
        for (0..8) |_| v = (v << 8) | self.next();
        return v;
    }

    fn nextU256(self: *ByteCursor) u256 {
        return (@as(u256, self.nextU64()) << 192) |
            (@as(u256, self.nextU64()) << 128) |
            (@as(u256, self.nextU64()) << 64) |
            @as(u256, self.nextU64());
    }
};

/// Fuzz Target 1: Cached normalized Barrett MULMOD vs Knuth-D oracle across
/// all 64 shift classes, 4-way cache thrashing (6 rotating moduli), and edge inputs.
pub fn fuzzBarrettMulmodDifferential(_: void, input: []const u8) !void {
    if (input.len < 4) return;
    var cur = ByteCursor{ .data = input };

    const fixed_primes = [_]u256{
        0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47, // BN254 Fp
        0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001, // BN254 Fr
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F, // secp256k1 P
        0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141, // secp256k1 N
        0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001, // BLS12-381 Fr
        (@as(u256, 1) << 192) + 1,
        (@as(u256, 1) << 255) + 1,
        std.math.maxInt(u256),
    };

    // Exercise 6 distinct moduli per input so the 4-way thread-local clock cache
    // experiences misses, hits, and evictions on every run.
    for (0..6) |round| {
        const mod_kind = cur.next() % 5;
        const m: u256 = switch (mod_kind) {
            0 => fixed_primes[(cur.next() + round) % fixed_primes.len],
            1 => blk: {
                // Arbitrary 4-limb non-power-of-two at fuzzed shift s in 0..63
                const s: u6 = @truncate(cur.next());
                const top_bit: u256 = @as(u256, 1) << (255 - @as(u8, s));
                const low_mask = top_bit - 1;
                break :blk top_bit | (cur.nextU256() & low_mask) | 1;
            },
            2 => blk: {
                // Boundary: power-of-two (must fall back safely)
                const bit: u8 = 192 + (cur.next() & 63);
                break :blk @as(u256, 1) << bit;
            },
            3 => blk: {
                // Boundary: < 4-limb modulus (must fall back safely)
                const small = cur.nextU64();
                break :blk if (small == 0) 1 else small;
            },
            else => cur.nextU256() | (@as(u256, 1) << 192) | 1,
        };

        const raw_a = cur.nextU256();
        const raw_b = cur.nextU256();
        const reduced = (cur.next() & 3) != 0;
        const a = if (reduced and m > 0) (raw_a % m) else raw_a;
        const b = if (reduced and m > 0) (raw_b % m) else raw_b;
        const wide: u512 = @as(u512, a) * @as(u512, b);

        const expected = wide_arith.mulmod(a, b, m);
        const actual = barrett.mulmod4Limbs(a, b, wide, m);
        try std.testing.expectEqual(expected, actual);

        // Repeat immediately with the same modulus to hit the warm cache path!
        if (m > 2) {
            const a2 = m - 1;
            const b2 = if ((round & 1) == 0) m - 1 else m - 2;
            const wide2: u512 = @as(u512, a2) * @as(u512, b2);
            try std.testing.expectEqual(
                wide_arith.mulmod(a2, b2, m),
                barrett.mulmod4Limbs(a2, b2, wide2, m),
            );
        }
    }
}

/// Fuzz Target 2: Round-0 specialized Keccak-256 (`keccak_fast`) vs `std.crypto.hash.sha3.Keccak256`.
pub fn fuzzKeccakFastRound0Differential(_: void, input: []const u8) !void {
    const StdKeccak = std.crypto.hash.sha3.Keccak256;

    // 1. Direct hash of exact fuzzed slice
    var expected: [32]u8 = undefined;
    StdKeccak.hash(input, &expected, .{});
    var actual: [32]u8 = undefined;
    keccak_fast.keccak256Bytes(input, &actual);
    try std.testing.expectEqualSlices(u8, &expected, &actual);

    const expected_word = std.mem.readInt(u256, &expected, .big);
    try std.testing.expectEqual(expected_word, keccak_fast.keccak256Word(input));

    // 2. Hit every critical rate & fixed-size specialization boundary derived from input:
    //    0B, 1B, 31B, 32B (storage slot), 33B, 63B, 64B (mapping slot), 65B,
    //    135B (single-block max), 136B (2-block boundary), 137B, 272B (3-block).
    var expanded: [300]u8 = undefined;
    for (&expanded, 0..) |*dst, idx| {
        dst.* = if (input.len == 0) @truncate(idx *% 37 +% 1) else input[idx % input.len] ^ @as(u8, @truncate(idx));
    }
    const critical_lens = [_]usize{ 0, 1, 31, 32, 33, 63, 64, 65, 135, 136, 137, 271, 272 };
    for (critical_lens) |len| {
        const sub = expanded[0..len];
        var exp_sub: [32]u8 = undefined;
        StdKeccak.hash(sub, &exp_sub, .{});
        var act_sub: [32]u8 = undefined;
        keccak_fast.keccak256Bytes(sub, &act_sub);
        try std.testing.expectEqualSlices(u8, &exp_sub, &act_sub);
        try std.testing.expectEqual(
            std.mem.readInt(u256, &exp_sub, .big),
            keccak_fast.keccak256Word(sub),
        );
    }
}

/// Fuzz Target 3: BN254 `FpMont` (hand-written ARM64 CIOS asm + `reduceSmallMultiple`)
/// vs exact `u512` modular arithmetic oracle over `FP_MOD`.
pub fn fuzzBn254FpMontCiosDifferential(_: void, input: []const u8) !void {
    if (input.len < 4) return;
    var cur = ByteCursor{ .data = input };

    // Pick canonical field elements (including boundaries 0, 1, p-1, p-2, random)
    const a_std: u256 = switch (cur.next() % 6) {
        0 => 0,
        1 => 1,
        2 => FP_MOD - 1,
        3 => FP_MOD - 2,
        4 => FP_MOD >> 1,
        else => cur.nextU256() % FP_MOD,
    };
    const b_std: u256 = switch (cur.next() % 6) {
        0 => 0,
        1 => 1,
        2 => FP_MOD - 1,
        3 => FP_MOD - 2,
        4 => FP_MOD >> 1,
        else => cur.nextU256() % FP_MOD,
    };

    const fa = FpMont.init(a_std);
    const fb = FpMont.init(b_std);
    try std.testing.expect(fa.value < FP_MOD);
    try std.testing.expect(fb.value < FP_MOD);
    try std.testing.expectEqual(a_std, fa.toStandardRepresentation());
    try std.testing.expectEqual(b_std, fb.toStandardRepresentation());

    // 1. Montgomery multiplication (ARM64 CIOS asm on aarch64, portable CIOS on x86_64)
    const prod = fa.mul(&fb);
    try std.testing.expect(prod.value < FP_MOD);
    const exp_mul: u256 = @intCast((@as(u512, a_std) * @as(u512, b_std)) % @as(u512, FP_MOD));
    try std.testing.expectEqual(exp_mul, prod.toStandardRepresentation());

    // 2. Squaring consistency: a.mul(&a) == a^2 mod p
    const sq = fa.mul(&fa);
    try std.testing.expect(sq.value < FP_MOD);
    const exp_sq: u256 = @intCast((@as(u512, a_std) * @as(u512, a_std)) % @as(u512, FP_MOD));
    try std.testing.expectEqual(exp_sq, sq.toStandardRepresentation());

    // 3. Branchless add, sub, neg
    const sum = fa.add(&fb);
    try std.testing.expect(sum.value < FP_MOD);
    const exp_add: u256 = @intCast((@as(u257, a_std) + @as(u257, b_std)) % @as(u257, FP_MOD));
    try std.testing.expectEqual(exp_add, sum.toStandardRepresentation());

    const diff = fa.sub(&fb);
    try std.testing.expect(diff.value < FP_MOD);
    const exp_sub: u256 = if (a_std >= b_std) a_std - b_std else (a_std + FP_MOD) - b_std;
    try std.testing.expectEqual(exp_sub, diff.toStandardRepresentation());

    // 4. `reduceSmallMultiple` across the full valid domain `[0, 10 * FP_MOD)`
    const mult_k: u320 = @as(u320, cur.next() % 10);
    const rem_w: u320 = cur.nextU256() % FP_MOD;
    const wide_val: u320 = mult_k * @as(u320, FP_MOD) + rem_w;
    const red = FpMont.reduceSmallMultiple(wide_val);
    try std.testing.expect(red.value < FP_MOD);
    try std.testing.expectEqual(@as(u256, @intCast(rem_w)), red.value);

    // 5. Boundary: `10 * FP_MOD - 1`
    const max_small: u320 = 10 * @as(u320, FP_MOD) - 1;
    const red_max = FpMont.reduceSmallMultiple(max_small);
    try std.testing.expectEqual(FP_MOD - 1, red_max.value);
}

/// Fuzz Target 4: ARM64 NEON / x86-64 SIMD calldata zero-byte counting across
/// all unaligned slice offsets (0..15) and SIMD tail / 255-chunk batch boundaries.
pub fn fuzzNeonCalldataGasDifferential(_: void, input: []const u8) !void {
    // Build a buffer long enough to exercise 16B NEON chunks, 32B AVX/SSE chunks,
    // scalar tails, AND > 255*16 = 4080-byte batch flushes (testing u8 lane saturation).
    const forks = [_]Hardfork{ .FRONTIER, .ISTANBUL, .OSAKA };
    inline for (forks) |fork| {
        const eips = Eips{ .hardfork = fork };
        const mult = eips.eip_2028_calldata_gas_cost_multiplier();

        // Check all 16 unaligned starting offsets on `input`
        const max_off = @min(input.len, 16);
        for (0..max_off + 1) |off| {
            const slice = input[off..];
            var scalar_zeros: u64 = 0;
            for (slice) |b| {
                if (b == 0) scalar_zeros += 1;
            }
            const scalar_nonzeros: u64 = @as(u64, slice.len) - scalar_zeros;
            const exp_tokens: u64 = scalar_zeros + scalar_nonzeros * mult;
            try std.testing.expectEqual(exp_tokens, eips.tokens_in_calldata(slice));
        }
    }

    // Stress the 255-vector NEON batch boundary (255 * 16 = 4080 bytes + tail = 4113 bytes)
    // using a deterministic pattern derived from `input`.
    if (input.len >= 2) {
        var big: [4113]u8 = undefined;
        const zero_mask: u8 = if ((input[0] & 3) == 0) 0 else if ((input[0] & 3) == 1) 0xFF else input[1];
        var scalar_zeros: u64 = 0;
        for (&big, 0..) |*dst, i| {
            const raw = input[i % input.len] & zero_mask;
            dst.* = raw;
            if (raw == 0) scalar_zeros += 1;
        }
        const eips_osaka = Eips{ .hardfork = .OSAKA };
        const exp_tokens = scalar_zeros + (@as(u64, big.len) - scalar_zeros) * 4;
        try std.testing.expectEqual(exp_tokens, eips_osaka.tokens_in_calldata(&big));
        // Also check 1-byte unaligned view across the 255-chunk boundary!
        const unaligned = big[1..];
        const unaligned_zeros = scalar_zeros - @intFromBool(big[0] == 0);
        const exp_unaligned = unaligned_zeros + (@as(u64, unaligned.len) - unaligned_zeros) * 4;
        try std.testing.expectEqual(exp_unaligned, eips_osaka.tokens_in_calldata(unaligned));
    }
}

/// Fuzz Target 5: Off-thread `AsyncCompiler` + `JitCache` (byte-budget eviction,
/// gas-weighted admission, OOM resilience, rapid shutdown) + EVM execution parity.
pub fn fuzzJitAsyncCompilerDifferential(_: void, input: []const u8) !void {
    if (input.len < 6) return;
    if (!jit.compiler.native_supported or builtin.single_threaded) return;

    const allocator = fuzz_alloc.get();
    var cur = ByteCursor{ .data = input };

    // 1. Stress `JitCache` with background workers, byte-budget eviction, and gas weighting.
    const capacity: usize = 2 + (cur.next() % 6);
    const max_code_bytes: usize = if ((cur.next() & 1) == 0) 0 else 4096 + (@as(usize, cur.next() % 4) * 4096);
    const gas_shift: u6 = @intCast(cur.next() % 12);
    const workers: usize = 1 + (cur.next() % 2);

    var cache = try jit.JitCache.init(allocator, .{
        .capacity = capacity,
        .hot_threshold = 2,
        .max_code_bytes = max_code_bytes,
        .bg_workers = workers,
        .bg_queue_capacity = 16,
        .gas_weight_shift = gas_shift,
        .options = jit.Options.forFork(.osaka),
    });
    defer cache.deinit();

    // Generate 4 distinct valid small contracts so workers compile concurrently & cache evicts.
    var codes: [4][16]u8 = undefined;
    var hashes: [4][32]u8 = undefined;
    for (0..4) |k| {
        const c1 = cur.next();
        const c2 = cur.next();
        const op: u8 = switch (cur.next() % 4) {
            0 => 0x01, // ADD
            1 => 0x02, // MUL
            2 => 0x03, // SUB
            else => 0x18, // XOR
        };
        codes[k] = .{
            0x60, c1, // PUSH1 c1
            0x60, c2, // PUSH1 c2
            op, // binary op
            0x5F, 0x52, // PUSH0 MSTORE
            0x60, 0x20, 0x5F, 0xF3, // PUSH1 32 PUSH0 RETURN
            0x00, 0x00, 0x00, 0x00,
            0x00,
        };
        keccak_fast.keccak256Bytes(codes[k][0..11], &hashes[k]);
    }

    // Drive randomized lookup / recordGas / waitIdle / pin-unpin operations.
    const steps: usize = 4 + (cur.next() % 12);
    for (0..steps) |_| {
        const idx = cur.next() & 3;
        const action = cur.next() % 4;
        const code = codes[idx][0..11];
        switch (action) {
            0, 1 => {
                if (try cache.lookup(&hashes[idx], code)) |prog| {
                    cache.pin(prog);
                    defer cache.unpin(prog);
                    // Execute the async-compiled native program and verify exact result!
                    const frame = try allocator.create(jit.Frame);
                    defer allocator.destroy(frame);
                    frame.init(100_000, &.{}, &jit.default_helpers);
                    defer frame.deinit();
                    const exit = prog.run(&frame.ctx);
                    try std.testing.expectEqual(jit.ExitCode.return_ok, exit);
                    try std.testing.expectEqual(@as(usize, 32), frame.output().len);
                    const got = std.mem.readInt(u256, frame.output()[0..32], .big);
                    const c1: u256 = code[1];
                    const c2: u256 = code[3];
                    const want: u256 = switch (code[4]) {
                        0x01 => c2 +% c1,
                        0x02 => c2 *% c1,
                        0x03 => c2 -% c1,
                        else => c2 ^ c1,
                    };
                    try std.testing.expectEqual(want, got);
                }
            },
            2 => {
                const gas_used: u64 = (@as(u64, cur.next()) + 1) << 8;
                cache.recordGas(&hashes[idx], code, gas_used);
            },
            else => {
                cache.waitIdle();
            },
        }
    }
    cache.waitIdle();
    // Byte-budget invariant: live bytes must never exceed configured max_code_bytes.
    if (max_code_bytes > 0) {
        try std.testing.expect(cache.total_code_bytes <= max_code_bytes);
    }

    // 2. OOM injection on `AsyncCompiler.submit` must NEVER leak or corrupt reserved_completed!
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 + (cur.next() % 6) });
    const oom_pool = jit.async_compiler.AsyncCompiler.init(failing.allocator(), 1, 4) catch |err| switch (err) {
        error.OutOfMemory => return,
        else => return err,
    };
    defer oom_pool.deinit();
    const opts = jit.Options.forFork(.osaka);
    const bits = opts.bits();
    for (0..6) |i| {
        _ = oom_pool.submit(hashes[i & 3], i + 1, i + 1, opts, bits, 2, codes[i & 3][0..11]);
    }
    oom_pool.waitIdle();
    var drained: std.ArrayList(jit.async_compiler.Result) = .empty;
    defer {
        for (drained.items) |*r| r.deinit(failing.allocator());
        drained.deinit(allocator);
    }
    try oom_pool.drain(allocator, &drained);
}

const barrett_corpus: []const []const u8 = &.{
    &.{ 0, 0, 0xFF, 0xFF, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08 },
    &.{ 1, 0, 0x80, 0x00, 0xFF, 0xFE, 0x00, 0x01, 1, 63, 0xAA, 0xBB },
    &.{ 2, 10, 0x11, 0x22, 3, 5, 0xFF, 0xFF, 4, 0x99, 0x88, 0x77 },
};

const keccak_corpus: []const []const u8 = &.{
    &.{},
    &.{0x00},
    "hello world",
    &@as([32]u8, @splat(0xAB)),
    &@as([64]u8, @splat(0xCD)),
    &@as([135]u8, @splat(0xEF)),
    &@as([136]u8, @splat(0x5A)),
    &@as([200]u8, @splat(0x99)),
};

const bn254_corpus: []const []const u8 = &.{
    &.{ 2, 2, 9, 0xFF, 0xFE, 0xFD, 0xFC }, // (p-1) * (p-1) + 9*p + rem
    &.{ 0, 1, 0, 0x00, 0x01, 0x02, 0x03 },
    &.{ 5, 5, 7, 0xDE, 0xAD, 0xBE, 0xEF, 0x12, 0x34, 0x56, 0x78 },
};

const neon_corpus: []const []const u8 = &.{
    &.{},
    &.{ 0, 0 },
    &.{ 1, 0xFF, 0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 8, 0 },
    &.{ 2, 0x0F, 0x00, 0x10, 0x20, 0x00, 0xFF, 0x00, 0x01, 0x02 },
};

const async_corpus: []const []const u8 = &.{
    &.{ 2, 0, 4, 1, 7, 3, 0, 11, 22, 1, 33, 44, 2, 55, 66, 3, 6, 0, 2, 1, 3 },
    &.{ 4, 1, 8, 0, 1, 2, 1, 9, 8, 2, 5, 6, 3, 7, 8, 0, 8, 2, 0, 1, 2, 3 },
};

test "fuzz Barrett MULMOD differential vs Knuth-D oracle" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBarrettMulmodDifferential), .{ .corpus = barrett_corpus });
}

test "fuzz Round-0 Keccak-256 differential vs std.crypto oracle" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzKeccakFastRound0Differential), .{ .corpus = keccak_corpus });
}

test "fuzz BN254 FpMont ARM64 CIOS & reduceSmallMultiple vs u512 oracle" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzBn254FpMontCiosDifferential), .{ .corpus = bn254_corpus });
}

test "fuzz NEON/SIMD calldata zero-byte gas vs scalar oracle" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzNeonCalldataGasDifferential), .{ .corpus = neon_corpus });
}

test "fuzz AsyncCompiler & JitCache byte-budget/gas-weight/OOM differential" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzJitAsyncCompilerDifferential), .{ .corpus = async_corpus });
}
