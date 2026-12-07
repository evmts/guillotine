//! Synthetic fused arithmetic opcode handlers (PUSH+ADD, PUSH+SUB, PUSH+MUL, PUSH+DIV, etc.).
const std = @import("std");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const wide_arith = @import("../core/wide_arith.zig");
const verified_ops = @import("../core/verified_ops.zig");
const OpcodeSynthetic = @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic;

/// Synthetic arithmetic opcode handlers for the EVM stack frame.
/// These handle fused PUSH+arithmetic operations for optimization.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;

        const dispatch_next = @import("dispatch_next.zig");
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);
        const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");

        /// PUSH_ADD_INLINE - Fused PUSH+ADD with inline value (≤8 bytes).
        /// Basic-block entry validation guarantees stack.size() >= 1 (proven by BLOCK-SOUND).
        pub fn push_add_inline(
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
            N.before(self, .PUSH_ADD_INLINE, cursor, s, gas);
            const op_data = dispatch_opcode_data.getOpData(.PUSH_ADD_INLINE, Dispatch, Dispatch.Item, cursor);
            s.set_top_unsafe(op_data.metadata.value +% s.peek_unsafe());
            return N.next(self, .PUSH_ADD_INLINE, cursor, s, gas);
        }

        /// PUSH_MUL_INLINE - Fused PUSH+MUL with inline value (≤8 bytes).
        pub fn push_mul_inline(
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
            N.before(self, .PUSH_MUL_INLINE, cursor, s, gas);

            const op_data = dispatch_opcode_data.getOpData(.PUSH_MUL_INLINE, Dispatch, Dispatch.Item, cursor);
            const factor: u64 = op_data.metadata.value;
            if (comptime WordType == u256) {
                if ((t1 | t2 | t3) == 0) {
                    @branchHint(.likely);
                    s.set_top_unsafe(@as(u128, factor) * @as(u128, t0));
                    return N.next(self, .PUSH_MUL_INLINE, cursor, s, gas);
                }
            }
            const top = s.peek_unsafe();
            s.set_top_unsafe(@as(WordType, @truncate(factor)) *% top);

            return N.next(self, .PUSH_MUL_INLINE, cursor, s, gas);
        }

        /// PUSH_DIV_INLINE - Fused PUSH+DIV with inline value (≤8 bytes).
        ///
        /// The pushed dividend fits 64 bits, so a divisor of 2^64 or more gives 0 and
        /// every other divisor needs one hardware divide. Division by zero gives 0.
        pub fn push_div_inline(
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
            N.before(self, .PUSH_DIV_INLINE, cursor, s, gas);
            const op_data = dispatch_opcode_data.getOpData(.PUSH_DIV_INLINE, Dispatch, Dispatch.Item, cursor);
            // PUSH puts its value on top and DIV computes `top / second`, so the pushed
            // value is the dividend and the item it replaces is the divisor.
            const dividend: u64 = op_data.metadata.value;
            const divisor = s.peek_unsafe();
            s.set_top_unsafe(verified_ops.pushDivU64(dividend, divisor));

            return N.next(self, .PUSH_DIV_INLINE, cursor, s, gas);
        }

        /// PUSH_SUB_INLINE - Fused PUSH+SUB with inline value (≤8 bytes).
        pub fn push_sub_inline(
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
            N.before(self, .PUSH_SUB_INLINE, cursor, s, gas);
            const op_data = dispatch_opcode_data.getOpData(.PUSH_SUB_INLINE, Dispatch, Dispatch.Item, cursor);
            const push_value = op_data.metadata.value;
            const top = s.peek_unsafe();
            const result = push_value -% top;
            s.set_top_unsafe(result);
            return N.next(self, .PUSH_SUB_INLINE, cursor, s, gas);
        }

        /// PUSH_SWAP1_SUB_INLINE - Fused `PUSH(<=8B) k; SWAP1; SUB` (`top -% k`).
        pub fn push_swap1_sub_inline(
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
            N.before(self, .PUSH_SWAP1_SUB_INLINE, cursor, s, gas);
            const subtrahend: WordType = @truncate(cursor[1].push_inline.value);
            s.set_top_unsafe(s.tos -% subtrahend);
            return N.next(self, .PUSH_SWAP1_SUB_INLINE, cursor, s, gas);
        }

        /// PUSH_SWAP1_DIV_INLINE - Fused `PUSH(<=8B) d; SWAP1; DIV` (`top / d`, 0 if `d == 0`).
        /// Fast-paths 64-bit dividends, power-of-two divisors (right shift), and 1-limb wide div.
        pub fn push_swap1_div_inline(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const fused_limb_ops = @import("fused_limb_ops.zig");
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
            if (comptime WordType != u256) {
                const d: WordType = @truncate(cursor[1].push_inline.value);
                s.set_top_unsafe(if (d == 0) 0 else s.tos / d);
                return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
            }
            const divisor: u64 = cursor[1].push_inline.value;
            if (divisor == 0) {
                s.set_top_unsafe(0);
                return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
            }
            if ((t1 | t2 | t3) == 0) {
                @branchHint(.likely);
                s.set_top_unsafe(t0 / divisor);
                return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
            }
            if ((divisor & (divisor - 1)) == 0) {
                const shift: u8 = @ctz(divisor);
                const shifted = fused_limb_ops.shrLimbs(.{ t0, t1, t2, t3 }, shift);
                return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, N.StackView.init(sp, shifted[0], shifted[1], shifted[2], shifted[3]), gas);
            }
            s.set_top_unsafe(wide_arith.div(s.tos, divisor));
            return N.next(self, .PUSH_SWAP1_DIV_INLINE, cursor, s, gas);
        }

        /// PUSH_SWAP1_MOD_INLINE - Fused `PUSH(<=8B) d; SWAP1; MOD` (`top % d`, 0 if `d == 0`).
        /// Fast-paths power-of-two moduli (single mask), 64-bit dividends, and 1-limb wide mod.
        pub fn push_swap1_mod_inline(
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
            N.before(self, .PUSH_SWAP1_MOD_INLINE, cursor, s, gas);
            if (comptime WordType != u256) {
                const d: WordType = @truncate(cursor[1].push_inline.value);
                s.set_top_unsafe(if (d == 0) 0 else s.tos % d);
                return N.next(self, .PUSH_SWAP1_MOD_INLINE, cursor, s, gas);
            }
            const divisor: u64 = cursor[1].push_inline.value;
            if (divisor == 0) {
                s.set_top_unsafe(0);
                return N.next(self, .PUSH_SWAP1_MOD_INLINE, cursor, s, gas);
            }
            if ((divisor & (divisor - 1)) == 0) {
                s.set_top_unsafe(t0 & (divisor - 1));
                return N.next(self, .PUSH_SWAP1_MOD_INLINE, cursor, s, gas);
            }
            if ((t1 | t2 | t3) == 0) {
                @branchHint(.likely);
                s.set_top_unsafe(t0 % divisor);
                return N.next(self, .PUSH_SWAP1_MOD_INLINE, cursor, s, gas);
            }
            s.set_top_unsafe(wide_arith.rem(s.tos, divisor));
            return N.next(self, .PUSH_SWAP1_MOD_INLINE, cursor, s, gas);
        }

        /// `PUSH pushed; ADD` on a wide operand: `pushed + top`, wrapping.
        fn pushAddWide(pushed: WordType, top: WordType) WordType {
            return pushed +% top;
        }

        /// `PUSH pushed; MUL` on a wide operand: `pushed * top`, wrapping.
        fn pushMulWide(pushed: WordType, top: WordType) WordType {
            return pushed *% top;
        }

        /// `PUSH pushed; SUB` on a wide operand: PUSH puts its value on top and SUB
        /// computes `top - second`, so the result is `pushed - top`, wrapping.
        fn pushSubWide(pushed: WordType, top: WordType) WordType {
            return pushed -% top;
        }

        /// `PUSH pushed; DIV` on a wide operand: the pushed value is the dividend and
        /// the item it replaces is the divisor. Division by zero gives 0.
        fn pushDivWide(pushed: WordType, top: WordType) WordType {
            return @intCast(wide_arith.div(pushed, top));
        }

        /// The handler of a fused PUSH + ADD/MUL/SUB/DIV whose operand is wider than
        /// 64 bits (`PUSH_ADD_LIMBS2` .. `PUSH_DIV_LIMBS4`). The operand is read from
        /// the 2, 3 or 4 inline limbs that follow the handler in the schedule.
        /// Basic-block entry validation guarantees one stack item.
        pub fn wide(comptime synthetic: OpcodeSynthetic) FrameType.OpcodeHandler {
            const limbs = comptime synthetic.wideLimbCount() orelse
                @compileError(@tagName(synthetic) ++ " is not a wide PUSH + op fusion");
            const op = comptime switch (synthetic) {
                .PUSH_ADD_LIMBS2, .PUSH_ADD_LIMBS3, .PUSH_ADD_LIMBS4 => pushAddWide,
                .PUSH_MUL_LIMBS2, .PUSH_MUL_LIMBS3, .PUSH_MUL_LIMBS4 => pushMulWide,
                .PUSH_SUB_LIMBS2, .PUSH_SUB_LIMBS3, .PUSH_SUB_LIMBS4 => pushSubWide,
                .PUSH_DIV_LIMBS2, .PUSH_DIV_LIMBS3, .PUSH_DIV_LIMBS4 => pushDivWide,
                else => @compileError(@tagName(synthetic) ++ " is not an arithmetic fusion"),
            };
            const opcode = comptime Dispatch.UnifiedOpcode.fromSynthetic(synthetic);
            return &struct {
                fn wideArithmeticHandler(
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
                    N.before(self, opcode, cursor, s, gas);
                    s.set_top_unsafe(op(N.inlineOperand(limbs, cursor), s.peek_unsafe()));
                    return N.next(self, opcode, cursor, s, gas);
                }
            }.wideArithmeticHandler;
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const Opcode = @import("../opcodes/opcode.zig").Opcode;
const bytecode_mod = @import("../bytecode/bytecode.zig");
const frame_handlers = @import("../frame/frame_handlers.zig");
const FusedEvm = @import("../evm.zig").Evm(.{ .fusion_profile = .all });
const PlainEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });
const FusedFrame = FusedEvm.Frame;
const FusedBytecode = bytecode_mod.Bytecode(.{
    .max_bytecode_size = FusedFrame.config.max_bytecode_size,
    .max_initcode_size = FusedFrame.config.max_initcode_size,
    .fusions_enabled = true,
    .fusion_profile = .all,
    .hardfork = FusedFrame.config.hardfork,
});

/// Test-only bytecode builder and runner. Each program runs on an EVM with fusion and on
/// one without it; both runs must agree on success, gas and output.
const TestProgram = struct {
    code: [256]u8 = undefined,
    len: usize = 0,

    const max_words = 2;
    /// Item left below the fused operand; it must survive the fused instruction.
    const sentinel: u256 = 0xAA;
    const Outcome = struct {
        success: bool,
        /// Gas charged to the transaction, including the 21000 intrinsic gas.
        gas_used: u64,
        data: [max_words * 32]u8,
        data_len: usize,

        /// The `index`-th returned word; word 0 is the item that was on top of the stack.
        fn word(self: *const Outcome, index: usize) !u256 {
            if ((index + 1) * 32 > self.data_len) return error.WordNotReturned;
            return std.mem.readInt(u256, self.data[index * 32 ..][0..32], .big);
        }
    };

    fn byte(self: *TestProgram, value: u8) !void {
        if (self.len == self.code.len) return error.ProgramTooLong;
        self.code[self.len] = value;
        self.len += 1;
    }

    fn op(self: *TestProgram, opcode: Opcode) !void {
        try self.byte(@backingInt(opcode));
    }

    /// PUSH32 `value`.
    fn push(self: *TestProgram, value: u256) !void {
        try self.op(.PUSH32);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes) |b| try self.byte(b);
    }

    /// The narrowest PUSH1..PUSH32 that holds `value`, as compilers emit it.
    fn pushNarrow(self: *TestProgram, value: u256) !void {
        var size: u8 = 1;
        while (size < 32 and (value >> @intCast(@as(u16, size) * 8)) != 0) size += 1;
        try self.byte(@backingInt(Opcode.PUSH1) + size - 1);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes[32 - size ..]) |b| try self.byte(b);
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    fn returnTop(self: *TestProgram, count: u8) !void {
        if (count > max_words) return error.TooManyWords;
        for (0..count) |index| {
            try self.op(.PUSH1);
            try self.byte(@intCast(index * 32));
            try self.op(.MSTORE);
        }
        try self.op(.PUSH1);
        try self.byte(count * 32);
        try self.op(.PUSH1);
        try self.byte(0);
        try self.op(.RETURN);
    }

    fn run(self: *const TestProgram, comptime EvmType: type) !Outcome {
        const allocator = testing.allocator;
        var db = EvmType.Db.init(allocator);
        defer db.deinit();

        const caller: primitives.Address = .{ .bytes = [_]u8{0x10} ++ @as([19]u8, @splat(0)) };
        const contract: primitives.Address = .{ .bytes = [_]u8{0x20} ++ @as([19]u8, @splat(0)) };
        const code_hash = try db.set_code(self.code[0..self.len]);
        try db.set_account(contract.bytes, .{
            .balance = 0,
            .nonce = 0,
            .code_hash = code_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });

        const gas: u64 = 1_000_000;
        var evm = try EvmType.init(allocator, &db, .{
            .number = 1,
            .timestamp = 1000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = primitives.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = @as([32]u8, @splat(0)),
        }, .{
            .gas_limit = gas,
            .coinbase = primitives.ZERO_ADDRESS,
            .chain_id = 1,
            .allow_gas_price_below_base_fee = true,
        }, 0, caller);
        defer evm.deinit();

        var result = evm.call(.{ .call = .{
            .caller = caller,
            .to = contract,
            .value = 0,
            .input = &.{},
            .gas = gas,
        } });
        defer result.deinit(allocator);
        var outcome = Outcome{
            .success = result.success,
            .gas_used = gas - result.gas_left,
            .data = undefined,
            .data_len = @min(result.output.len, max_words * 32),
        };
        @memcpy(outcome.data[0..outcome.data_len], result.output[0..outcome.data_len]);
        return outcome;
    }

    /// Runs the program with and without fusion, checks that both runs agree, and returns
    /// the fused run's outcome.
    fn differential(self: *const TestProgram) !Outcome {
        const with_fusion = try self.run(FusedEvm);
        const plain = try self.run(PlainEvm);
        try testing.expectEqual(plain.success, with_fusion.success);
        try testing.expectEqual(plain.gas_used, with_fusion.gas_used);
        try testing.expectEqualSlices(u8, plain.data[0..plain.data_len], with_fusion.data[0..with_fusion.data_len]);
        return with_fusion;
    }

    /// True when the fusion-enabled dispatch schedule for this program contains the
    /// handler of `synthetic`.
    fn selects(self: *const TestProgram, synthetic: OpcodeSynthetic) !bool {
        const allocator = testing.allocator;
        var bytecode = try FusedBytecode.init(allocator, self.code[0..self.len]);
        defer bytecode.deinit();
        var schedule = try FusedFrame.Dispatch.DispatchSchedule.init(
            allocator,
            &bytecode,
            &FusedFrame.opcode_handlers,
            null,
        );
        defer schedule.deinit();
        const handler = frame_handlers.getSyntheticHandler(FusedFrame, synthetic);
        for (schedule.items) |item| {
            if (comptime FusedFrame.Dispatch.item_tagged) {
                if (item == .opcode_handler and item.opcode_handler == handler) return true;
            } else if (item.opcode_handler == handler) return true;
        }
        return false;
    }

    /// Runs `PUSH immediate; opcode` over `below`, checks that dispatch fuses the pair into
    /// `synthetic` and that fused and plain execution agree, and returns the result.
    /// The pushed `immediate` is the top operand: `SUB` gives `immediate - below`.
    fn fused(opcode: Opcode, synthetic: OpcodeSynthetic, below: u256, immediate: u256) !u256 {
        var program = TestProgram{};
        try program.push(sentinel);
        try program.push(below);
        try program.pushNarrow(immediate);
        try program.op(opcode);
        try program.returnTop(2);
        try testing.expect(try program.selects(synthetic));
        const outcome = try program.differential();
        try testing.expect(outcome.success);
        try testing.expectEqual(sentinel, try outcome.word(1));
        return outcome.word(0);
    }
};

// `TestProgram.fused(op, synthetic, below, immediate)` runs `PUSH immediate; op` with
// `below` under the pushed value, so the immediate is the top operand of `op`.

test "PUSH_ADD_INLINE - basic addition" {
    // Stack: [10], then PUSH 5 + ADD = 15
    try testing.expectEqual(@as(u256, 15), try TestProgram.fused(.ADD, .PUSH_ADD_INLINE, 10, 5));
}

test "PUSH_ADD_LIMBS4 - large value addition" {
    // (MAX - 100) + 50 = MAX - 50; the immediate needs all four limbs.
    const large_value = std.math.maxInt(u256) - 100;
    const result = try TestProgram.fused(.ADD, .PUSH_ADD_LIMBS4, 50, large_value);
    try testing.expectEqual(@as(u256, std.math.maxInt(u256) - 50), result);
}

test "PUSH_MUL_INLINE - multiplication" {
    // 6 * 7 = 42
    try testing.expectEqual(@as(u256, 42), try TestProgram.fused(.MUL, .PUSH_MUL_INLINE, 7, 6));
}

test "PUSH_DIV_INLINE - division" {
    // DIV divides the pushed value by the item below it: 100 / 4 = 25
    try testing.expectEqual(@as(u256, 25), try TestProgram.fused(.DIV, .PUSH_DIV_INLINE, 4, 100));
}

test "PUSH_DIV_INLINE - division by zero" {
    // EVM spec: division by zero returns 0 (42 / 0)
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.DIV, .PUSH_DIV_INLINE, 0, 42));
}

test "PUSH_DIV_INLINE - divisor wider than 64 bits" {
    // A 64-bit dividend divided by 2^64 + 1 is 0; the divisor must not be truncated to 1.
    const divisor = (@as(u256, 1) << 64) + 1;
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.DIV, .PUSH_DIV_INLINE, divisor, 100));
}

test "PUSH_DIV_INLINE - largest inline dividend" {
    // (2^64 - 1) / 3 = 0x5555555555555555
    const dividend: u256 = std.math.maxInt(u64);
    const result = try TestProgram.fused(.DIV, .PUSH_DIV_INLINE, 3, dividend);
    try testing.expectEqual(@as(u256, 0x5555555555555555), result);
}

test "PUSH_SUB_INLINE - subtraction" {
    // SUB subtracts the item below from the pushed value: 100 - 30 = 70
    try testing.expectEqual(@as(u256, 70), try TestProgram.fused(.SUB, .PUSH_SUB_INLINE, 30, 100));
}

test "PUSH_SUB_INLINE - underflow" {
    // 10 - 20 wraps to MAX - 9
    const result = try TestProgram.fused(.SUB, .PUSH_SUB_INLINE, 20, 10);
    try testing.expectEqual(std.math.maxInt(u256) - 9, result);
}

test "synthetic arithmetic - all two-limb variants" {
    // Each immediate exceeds 64 bits and fits 128, so dispatch stores two inline limbs.
    const limb = @as(u256, 1) << 64;

    // PUSH_MUL_LIMBS2: (1000 * 2^64) * 5 = 5000 * 2^64
    try testing.expectEqual(5000 * limb, try TestProgram.fused(.MUL, .PUSH_MUL_LIMBS2, 5, 1000 * limb));

    // PUSH_DIV_LIMBS2: (64 * 2^64) / 8 = 8 * 2^64
    try testing.expectEqual(8 * limb, try TestProgram.fused(.DIV, .PUSH_DIV_LIMBS2, 8, 64 * limb));

    // PUSH_SUB_LIMBS2: 200 * 2^64 - 150 * 2^64 = 50 * 2^64
    try testing.expectEqual(50 * limb, try TestProgram.fused(.SUB, .PUSH_SUB_LIMBS2, 150 * limb, 200 * limb));
}

test "PUSH_ADD_INLINE - overflow wrapping" {
    // Test: MAX + 1 = 0 (wraps around)
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.ADD, .PUSH_ADD_INLINE, max, 1));
}

test "PUSH_MUL_INLINE - overflow wrapping" {
    // Test: MAX * 2 = MAX - 1 (overflow wraps)
    const max = std.math.maxInt(u256);
    try testing.expectEqual(max - 1, try TestProgram.fused(.MUL, .PUSH_MUL_INLINE, max, 2));
}

test "PUSH_SUB_LIMBS2 - underflow wrapping" {
    // (2^64 + 5) - (2^64 + 10) = -5 = MAX - 4 (underflow wraps)
    const limb = @as(u256, 1) << 64;
    const result = try TestProgram.fused(.SUB, .PUSH_SUB_LIMBS2, limb + 10, limb + 5);
    try testing.expectEqual(std.math.maxInt(u256) - 4, result);
}

test "PUSH_DIV_LIMBS2 - division by zero" {
    // Test: (42 * 2^64) / 0 = 0 (EVM specification)
    const dividend = @as(u256, 42) << 64;
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.DIV, .PUSH_DIV_LIMBS2, 0, dividend));
}

test "PUSH_DIV_LIMBS2 - divisor larger than dividend" {
    // 2^64 / (2^64 + 1) = 0
    const limb = @as(u256, 1) << 64;
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.DIV, .PUSH_DIV_LIMBS2, limb + 1, limb));
}

test "PUSH_DIV_LIMBS4 - full-width quotient" {
    // MAX / 3 = 0x5555...5555
    const max = std.math.maxInt(u256);
    try testing.expectEqual(max / 3, try TestProgram.fused(.DIV, .PUSH_DIV_LIMBS4, 3, max));
}

test "PUSH_MUL_LIMBS3 - large value multiplication" {
    // Test: (2^128) * (2^128) = 0 (overflow wraps)
    const large: u256 = @as(u256, 1) << 128;
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.MUL, .PUSH_MUL_LIMBS3, large, large));
}

test "synthetic arithmetic - maximum value operations" {
    const max = std.math.maxInt(u256);
    const max_inline: u256 = std.math.maxInt(u64);

    // The largest inline immediate, 2^64 - 1.
    try testing.expectEqual(max_inline - 1, try TestProgram.fused(.ADD, .PUSH_ADD_INLINE, max, max_inline));
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.SUB, .PUSH_SUB_INLINE, max_inline, max_inline));
    try testing.expectEqual(@as(u256, 1), try TestProgram.fused(.DIV, .PUSH_DIV_INLINE, max_inline, max_inline));

    // The full-width immediate MAX takes four inline limbs.
    try testing.expectEqual(max - 1, try TestProgram.fused(.ADD, .PUSH_ADD_LIMBS4, max, max));
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.SUB, .PUSH_SUB_LIMBS4, max, max));
    try testing.expectEqual(@as(u256, 1), try TestProgram.fused(.DIV, .PUSH_DIV_LIMBS4, max, max));
}

test "synthetic arithmetic - zero operations" {
    const max = std.math.maxInt(u256);
    // A zero stack operand under the immediate 42.
    try testing.expectEqual(@as(u256, 42), try TestProgram.fused(.ADD, .PUSH_ADD_INLINE, 0, 42));
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.MUL, .PUSH_MUL_INLINE, 0, 42));
    try testing.expectEqual(@as(u256, 42), try TestProgram.fused(.SUB, .PUSH_SUB_INLINE, 0, 42));
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.DIV, .PUSH_DIV_INLINE, 0, 42));
    // A zero immediate over the stack operand 42.
    try testing.expectEqual(max - 41, try TestProgram.fused(.SUB, .PUSH_SUB_INLINE, 42, 0));
    try testing.expectEqual(@as(u256, 0), try TestProgram.fused(.DIV, .PUSH_DIV_INLINE, 42, 0));
}

test "synthetic arithmetic - one-limb and two-limb boundary" {
    // 2^64 - 1 is the largest one-limb immediate; 2^64 takes two limbs.
    const max_inline: u256 = std.math.maxInt(u64);
    try testing.expectEqual(max_inline + 1, try TestProgram.fused(.ADD, .PUSH_ADD_INLINE, 1, max_inline));
    try testing.expectEqual(max_inline + 2, try TestProgram.fused(.ADD, .PUSH_ADD_LIMBS2, 1, max_inline + 1));
}

test "PUSH_ADD_INLINE - empty stack halts" {
    // PUSH1 5; ADD with nothing below the pushed value underflows the stack. Both
    // executions halt exceptionally and consume all gas.
    var program = TestProgram{};
    try program.pushNarrow(5);
    try program.op(.ADD);
    try program.returnTop(1);
    try testing.expect(try program.selects(.PUSH_ADD_INLINE));
    const outcome = try program.differential();
    try testing.expect(!outcome.success);
    try testing.expectEqual(@as(u64, 1_000_000), outcome.gas_used);
}
