//! Fusion handlers for repeated same-depth `DUPn; OP` and `DUPn; SWAP1; SUB` runs.
//!
//! Every handler collapses `k >= 2` consecutive identical pairs (or triples) inside a
//! single basic block into one closed-form or O(log k) dispatch step:
//! - `DUP_ADD_REPEAT`: `(DUPn; ADD)^k` -> `tos << k` (n=1, 0 if k>=256) or `tos +% k *% sp[n-1]`
//! - `DUP_MUL_REPEAT`: `(DUPn; MUL)^k` -> `tos^(2^k)` (n=1) or `tos *% sp[n-1]^k`
//! - `DUP_SUB_REPEAT`: `(DUPn; SUB)^k` -> `0` (n=1) or `odd(k) ? sp[n-1] -% tos : tos`
//! - `DUP_AND_REPEAT`: `(DUPn; AND)^k` -> `tos` (n=1) or `tos & sp[n-1]`
//! - `DUP_OR_REPEAT`:  `(DUPn; OR)^k`  -> `tos` (n=1) or `tos | sp[n-1]`
//! - `DUP_XOR_REPEAT`: `(DUPn; XOR)^k` -> `0` (n=1) or `odd(k) ? tos ^ sp[n-1] : tos`
//! - `DUP_SWAP1_SUB_REPEAT`: `(DUPn; SWAP1; SUB)^k` -> `0` (n=1) or `tos -% k *% sp[n-1]`
//!
//! Block entry already charged the exact static gas of all `2*k` (or `3*k`) constituent
//! instructions and validated both `size >= n` and `size + 1 <= stack_capacity`.
const std = @import("std");
const fused_limb_ops = @import("fused_limb_ops.zig");
const invariant = @import("../internal/invariant.zig");

/// Pack `(dup_n in 1..16, count >= 2)` into one 64-bit `push_inline` schedule item.
pub inline fn packMeta(dup_n: u8, count: u32) u64 {
    invariant.assert(dup_n >= 1 and dup_n <= 16, "handlers_repeat_synthetic.packMeta: dup_n out of 1..16");
    invariant.assert(count >= 2, "handlers_repeat_synthetic.packMeta: count below 2");
    return (@as(u64, count) << 8) | dup_n;
}

/// Extract `dup_n` (1..16) from a packed `push_inline` metadata word.
pub inline fn unpackDupN(meta: u64) u8 {
    return @truncate(meta & 0xFF);
}

/// Extract repetition count (`>= 2`) from a packed `push_inline` metadata word.
pub inline fn unpackCount(meta: u64) u64 {
    return meta >> 8;
}

/// Repeated-arithmetic synthetic opcode handlers.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        /// DUP_ADD_REPEAT - Fused `(DUPn; ADD)^k` (`n in 1..16`, `k >= 2`).
        pub fn dup_add_repeat(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUP_ADD_REPEAT, cursor, s, gas);
            const meta = cursor[1].push_inline.value;
            const n: usize = unpackDupN(meta);
            const count = unpackCount(meta);
            if (n == 1) {
                if (count >= @bitSizeOf(WordType)) {
                    return N.next(self, .DUP_ADD_REPEAT, cursor, N.StackView.init(sp, 0, 0, 0, 0), gas);
                }
                if (comptime WordType == u256) {
                    const shifted = fused_limb_ops.shlLimbs(.{ t0, t1, t2, t3 }, @intCast(count));
                    const next_s = N.StackView.init(sp, shifted[0], shifted[1], shifted[2], shifted[3]);
                    return N.next(self, .DUP_ADD_REPEAT, cursor, next_s, gas);
                }
                s.tos = s.tos << @intCast(count);
                return N.next(self, .DUP_ADD_REPEAT, cursor, s, gas);
            }
            if (comptime WordType == u256) {
                const res = fused_limb_ops.mulAddU64Limbs(
                    .{ t0, t1, t2, t3 },
                    handler_abi.toLimbs(WordType, sp[n - 1]),
                    count,
                );
                return N.next(self, .DUP_ADD_REPEAT, cursor, N.StackView.init(sp, res[0], res[1], res[2], res[3]), gas);
            }
            s.tos = s.tos +% (sp[n - 1] *% @as(WordType, @truncate(@as(u256, count))));
            return N.next(self, .DUP_ADD_REPEAT, cursor, s, gas);
        }

        /// DUP_MUL_REPEAT - Fused `(DUPn; MUL)^k` (`n in 1..16`, `k >= 2`).
        pub fn dup_mul_repeat(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUP_MUL_REPEAT, cursor, s, gas);
            const meta = cursor[1].push_inline.value;
            const n: usize = unpackDupN(meta);
            const count = unpackCount(meta);
            if (n == 1) {
                s.tos = fused_limb_ops.repeatSquareWord(WordType, s.tos, count);
            } else {
                s.tos = fused_limb_ops.mulPowWord(WordType, s.tos, sp[n - 1], count);
            }
            return N.next(self, .DUP_MUL_REPEAT, cursor, s, gas);
        }

        /// DUP_SUB_REPEAT - Fused `(DUPn; SUB)^k` (`n in 1..16`, `k >= 2`).
        /// EVM `DUPn; SUB` computes `item(n) -% tos`, which is an involution for `n >= 2`
        /// and identically `0` for `n == 1`.
        pub fn dup_sub_repeat(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUP_SUB_REPEAT, cursor, s, gas);
            const meta = cursor[1].push_inline.value;
            const n: usize = unpackDupN(meta);
            const count = unpackCount(meta);
            if (n == 1) {
                return N.next(self, .DUP_SUB_REPEAT, cursor, N.StackView.init(sp, 0, 0, 0, 0), gas);
            }
            if ((count & 1) != 0) s.tos = sp[n - 1] -% s.tos;
            return N.next(self, .DUP_SUB_REPEAT, cursor, s, gas);
        }

        /// DUP_AND_REPEAT - Fused `(DUPn; AND)^k` (`n in 1..16`, `k >= 2`).
        pub fn dup_and_repeat(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUP_AND_REPEAT, cursor, s, gas);
            const n: usize = unpackDupN(cursor[1].push_inline.value);
            if (n != 1) s.tos = s.tos & sp[n - 1];
            return N.next(self, .DUP_AND_REPEAT, cursor, s, gas);
        }

        /// DUP_OR_REPEAT - Fused `(DUPn; OR)^k` (`n in 1..16`, `k >= 2`).
        pub fn dup_or_repeat(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUP_OR_REPEAT, cursor, s, gas);
            const n: usize = unpackDupN(cursor[1].push_inline.value);
            if (n != 1) s.tos = s.tos | sp[n - 1];
            return N.next(self, .DUP_OR_REPEAT, cursor, s, gas);
        }

        /// DUP_XOR_REPEAT - Fused `(DUPn; XOR)^k` (`n in 1..16`, `k >= 2`).
        pub fn dup_xor_repeat(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUP_XOR_REPEAT, cursor, s, gas);
            const meta = cursor[1].push_inline.value;
            const n: usize = unpackDupN(meta);
            const count = unpackCount(meta);
            if (n == 1) {
                return N.next(self, .DUP_XOR_REPEAT, cursor, N.StackView.init(sp, 0, 0, 0, 0), gas);
            }
            if ((count & 1) != 0) s.tos = s.tos ^ sp[n - 1];
            return N.next(self, .DUP_XOR_REPEAT, cursor, s, gas);
        }

        /// DUP_SWAP1_SUB_REPEAT - Fused `(DUPn; SWAP1; SUB)^k` (`n in 1..16`, `k >= 2`).
        /// EVM `DUPn; SWAP1; SUB` computes `tos -% item(n)` on each iteration.
        pub fn dup_swap1_sub_repeat(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUP_SWAP1_SUB_REPEAT, cursor, s, gas);
            const meta = cursor[1].push_inline.value;
            const n: usize = unpackDupN(meta);
            const count = unpackCount(meta);
            if (n == 1) {
                return N.next(self, .DUP_SWAP1_SUB_REPEAT, cursor, N.StackView.init(sp, 0, 0, 0, 0), gas);
            }
            if (comptime WordType == u256) {
                const res = fused_limb_ops.mulSubU64Limbs(
                    .{ t0, t1, t2, t3 },
                    handler_abi.toLimbs(WordType, sp[n - 1]),
                    count,
                );
                const next_s = N.StackView.init(sp, res[0], res[1], res[2], res[3]);
                return N.next(self, .DUP_SWAP1_SUB_REPEAT, cursor, next_s, gas);
            }
            s.tos = s.tos -% (sp[n - 1] *% @as(WordType, @truncate(@as(u256, count))));
            return N.next(self, .DUP_SWAP1_SUB_REPEAT, cursor, s, gas);
        }
    };
}

test "packMeta round-trips dup_n and count across full valid range" {
    const counts = [_]u32{ 2, 3, 255, 256, 12_280, 65_535, std.math.maxInt(u32) };
    for (1..17) |n| {
        for (counts) |count| {
            const packed_meta = packMeta(@intCast(n), count);
            try std.testing.expectEqual(@as(u8, @intCast(n)), unpackDupN(packed_meta));
            try std.testing.expectEqual(@as(u64, count), unpackCount(packed_meta));
        }
    }
}

test "Handlers type constructor is generic over FrameType" {
    try std.testing.expect(@typeInfo(@TypeOf(Handlers)) == .@"fn");
}
