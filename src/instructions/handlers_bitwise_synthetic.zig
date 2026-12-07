//! Synthetic fused bitwise and shift opcode handlers (PUSH+AND, AND_MASK160, PUSH+OR/XOR/SHL/SHR).
const std = @import("std");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const OpcodeSynthetic = @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic;
const fused_limb_ops = @import("fused_limb_ops.zig");

/// Synthetic bitwise opcode handlers for the EVM stack frame.
/// These handle fused PUSH+bitwise operations for optimization.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        /// PUSH_AND_INLINE - Fused PUSH+AND with inline value (≤8 bytes).
        pub fn push_and_inline(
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
            N.before(self, .PUSH_AND_INLINE, cursor, s, gas);
            const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
            const op_data = dispatch_opcode_data.getOpData(.PUSH_AND_INLINE, Dispatch, Dispatch.Item, cursor);

            // For synthetic opcodes, cursor now points to metadata
            const push_value = op_data.metadata.value;

            const top = s.peek_unsafe();
            const result = top & push_value;
            s.set_top_unsafe(result);

            return N.next(self, .PUSH_AND_INLINE, cursor, s, gas);
        }

        /// PUSH_OR_INLINE - Fused PUSH+OR with inline value (≤8 bytes).
        pub fn push_or_inline(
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
            N.before(self, .PUSH_OR_INLINE, cursor, s, gas);
            const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
            const op_data = dispatch_opcode_data.getOpData(.PUSH_OR_INLINE, Dispatch, Dispatch.Item, cursor);

            // For synthetic opcodes, cursor now points to metadata
            const push_value = op_data.metadata.value;

            const top = s.peek_unsafe();
            const result = top | push_value;
            s.set_top_unsafe(result);

            return N.next(self, .PUSH_OR_INLINE, cursor, s, gas);
        }

        /// PUSH_XOR_INLINE - Fused PUSH+XOR with inline value (≤8 bytes).
        pub fn push_xor_inline(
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
            N.before(self, .PUSH_XOR_INLINE, cursor, s, gas);
            const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
            const op_data = dispatch_opcode_data.getOpData(.PUSH_XOR_INLINE, Dispatch, Dispatch.Item, cursor);

            // For synthetic opcodes, cursor now points to metadata
            const push_value = op_data.metadata.value;

            const top = s.peek_unsafe();
            const result = top ^ push_value;
            s.set_top_unsafe(result);

            return N.next(self, .PUSH_XOR_INLINE, cursor, s, gas);
        }

        /// `PUSH pushed; AND` on a wide operand.
        fn pushAndWide(pushed: WordType, top: WordType) WordType {
            return top & pushed;
        }

        /// `PUSH pushed; OR` on a wide operand.
        fn pushOrWide(pushed: WordType, top: WordType) WordType {
            return top | pushed;
        }

        /// `PUSH pushed; XOR` on a wide operand.
        fn pushXorWide(pushed: WordType, top: WordType) WordType {
            return top ^ pushed;
        }

        /// The handler of a fused PUSH + AND/OR/XOR whose operand is wider than 64 bits
        /// (`PUSH_AND_LIMBS2` .. `PUSH_XOR_LIMBS4`). The operand is read from the 2, 3
        /// or 4 inline limbs that follow the handler in the schedule.
        pub fn wide(comptime synthetic: OpcodeSynthetic) FrameType.OpcodeHandler {
            const limbs = comptime synthetic.wideLimbCount() orelse
                @compileError(@tagName(synthetic) ++ " is not a wide PUSH + op fusion");
            const op = comptime switch (synthetic) {
                .PUSH_AND_LIMBS2, .PUSH_AND_LIMBS3, .PUSH_AND_LIMBS4 => pushAndWide,
                .PUSH_OR_LIMBS2, .PUSH_OR_LIMBS3, .PUSH_OR_LIMBS4 => pushOrWide,
                .PUSH_XOR_LIMBS2, .PUSH_XOR_LIMBS3, .PUSH_XOR_LIMBS4 => pushXorWide,
                else => @compileError(@tagName(synthetic) ++ " is not a bitwise fusion"),
            };
            const opcode = comptime Dispatch.UnifiedOpcode.fromSynthetic(synthetic);
            return &struct {
                fn wideBitwiseHandler(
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
            }.wideBitwiseHandler;
        }

        /// AND_MASK160 - Fused `PUSH (2^160 - 1); AND`, the address mask.
        /// It has no metadata: the mask is applied to the top-of-stack registers, so
        /// limbs 0 and 1 pass through untouched.
        pub fn and_mask160(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            N.before(self, .AND_MASK160, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
            const masked = fused_limb_ops.maskAddressLimbs(.{ t0, t1, t2, t3 });
            const s = N.StackView.init(sp, masked[0], masked[1], masked[2], masked[3]);
            return N.next(self, .AND_MASK160, cursor, s, gas);
        }

        /// PUSH_SHL_INLINE - Fused `PUSH shift; SHL` with the shift stored inline.
        /// The schedule builder stores a shift below 256 (`Dispatch.handleShiftFusion`),
        /// so the `shift >= 256` case of SHL cannot occur here.
        pub fn push_shl_inline(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            N.before(self, .PUSH_SHL_INLINE, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
            const shift: u8 = @truncate(cursor[1].push_inline.value);
            const shifted = fused_limb_ops.shlLimbs(.{ t0, t1, t2, t3 }, shift);
            const s = N.StackView.init(sp, shifted[0], shifted[1], shifted[2], shifted[3]);
            return N.next(self, .PUSH_SHL_INLINE, cursor, s, gas);
        }

        /// PUSH_SHR_INLINE - Fused `PUSH shift; SHR` with the shift stored inline.
        /// The schedule builder stores a shift below 256 (`Dispatch.handleShiftFusion`),
        /// so the `shift >= 256` case of SHR cannot occur here.
        pub fn push_shr_inline(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            N.before(self, .PUSH_SHR_INLINE, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
            const shift: u8 = @truncate(cursor[1].push_inline.value);
            const shifted = fused_limb_ops.shrLimbs(.{ t0, t1, t2, t3 }, shift);
            const s = N.StackView.init(sp, shifted[0], shifted[1], shifted[2], shifted[3]);
            return N.next(self, .PUSH_SHR_INLINE, cursor, s, gas);
        }

        /// PUSH_SAR_INLINE - Fused `PUSH shift; SAR` with the shift stored inline (`shift < 256`).
        pub fn push_sar_inline(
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
            N.before(self, .PUSH_SAR_INLINE, cursor, s, gas);
            const shift: u8 = @truncate(cursor[1].push_inline.value);
            if (comptime WordType == u256) {
                const shifted = fused_limb_ops.sarLimbs(.{ t0, t1, t2, t3 }, shift);
                return N.next(self, .PUSH_SAR_INLINE, cursor, N.StackView.init(sp, shifted[0], shifted[1], shifted[2], shifted[3]), gas);
            }
            const Signed = @Int(.signed, @bitSizeOf(WordType));
            const signed_val: Signed = @bitCast(s.tos);
            const result: WordType = if (shift >= @bitSizeOf(WordType))
                @bitCast(signed_val >> (@bitSizeOf(WordType) - 1))
            else
                @bitCast(signed_val >> @intCast(shift));
            s.set_top_unsafe(result);
            return N.next(self, .PUSH_SAR_INLINE, cursor, s, gas);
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

test "PUSH_AND_INLINE - basic AND operation" {
    // Stack: [0xFF], then PUSH 0xF0 & AND = 0xF0
    try testing.expectEqual(@as(u256, 0xF0), try TestProgram.fused(.AND, .PUSH_AND_INLINE, 0xFF, 0xF0));
}

test "PUSH_AND_LIMBS4 - large value AND" {
    const mask = @as(u256, 0xFFFFFFFFFFFFFFFF) << 192; // High 64 bits set
    const result = try TestProgram.fused(.AND, .PUSH_AND_LIMBS4, std.math.maxInt(u256), mask);
    try testing.expectEqual(mask, result);
}

test "PUSH_OR_INLINE - basic OR operation" {
    // Stack: [0xF0], then PUSH 0x0F | OR = 0xFF
    try testing.expectEqual(@as(u256, 0xFF), try TestProgram.fused(.OR, .PUSH_OR_INLINE, 0xF0, 0x0F));
}

test "PUSH_XOR_INLINE - basic XOR operation" {
    // Stack: [0xFF], then PUSH 0xAA ^ XOR = 0x55
    try testing.expectEqual(@as(u256, 0x55), try TestProgram.fused(.XOR, .PUSH_XOR_INLINE, 0xFF, 0xAA));
}

test "synthetic bitwise - all operations" {
    // Test masking with AND
    const masked = try TestProgram.fused(.AND, .PUSH_AND_INLINE, 0xDEADBEEF, 0xFFFF0000);
    try testing.expectEqual(@as(u256, 0xDEAD0000), masked);

    // Test setting bits with OR
    try testing.expectEqual(@as(u256, 0x1111), try TestProgram.fused(.OR, .PUSH_OR_INLINE, 0x1000, 0x0111));

    // Test toggling with XOR
    try testing.expectEqual(@as(u256, 0b0110), try TestProgram.fused(.XOR, .PUSH_XOR_INLINE, 0b1010, 0b1100));
}

test "synthetic bitwise - four-limb variants" {
    // Test PUSH_OR_LIMBS4
    const or_value = @as(u256, 1) << 255; // Set highest bit
    try testing.expectEqual(42 | or_value, try TestProgram.fused(.OR, .PUSH_OR_LIMBS4, 42, or_value));

    // Test PUSH_XOR_LIMBS4
    const xor_value = std.math.maxInt(u256); // All bits set
    const value: u256 = 0x123456789ABCDEF0;
    try testing.expectEqual(~value, try TestProgram.fused(.XOR, .PUSH_XOR_LIMBS4, value, xor_value));
}

test "synthetic bitwise - inline immediates keep the high limbs of the stack operand" {
    // The inline immediate is 64 bits wide; the stack operand's upper 192 bits must be
    // cleared by AND and kept by OR and XOR.
    const max = std.math.maxInt(u256);
    const high: u256 = max ^ std.math.maxInt(u64);
    try testing.expectEqual(@as(u256, 0x0F), try TestProgram.fused(.AND, .PUSH_AND_INLINE, max, 0x0F));
    try testing.expectEqual(high | 0x0F, try TestProgram.fused(.OR, .PUSH_OR_INLINE, high, 0x0F));
    try testing.expectEqual(max - 0x0F, try TestProgram.fused(.XOR, .PUSH_XOR_INLINE, max, 0x0F));
}

test "synthetic bitwise - one-limb and two-limb boundary" {
    // 2^64 - 1 is the largest one-limb immediate; 2^64 takes two limbs.
    const max = std.math.maxInt(u256);
    const max_inline: u256 = std.math.maxInt(u64);
    try testing.expectEqual(max_inline, try TestProgram.fused(.AND, .PUSH_AND_INLINE, max, max_inline));
    try testing.expectEqual(max_inline + 1, try TestProgram.fused(.AND, .PUSH_AND_LIMBS2, max, max_inline + 1));
    try testing.expectEqual(max_inline + 1, try TestProgram.fused(.OR, .PUSH_OR_LIMBS2, 0, max_inline + 1));
    try testing.expectEqual(max_inline + 1, try TestProgram.fused(.XOR, .PUSH_XOR_LIMBS2, 0, max_inline + 1));
}

test "PUSH_AND_INLINE - empty stack halts" {
    // PUSH1 0xF0; AND with nothing below the pushed value underflows the stack. Both
    // executions halt exceptionally and consume all gas.
    var program = TestProgram{};
    try program.pushNarrow(0xF0);
    try program.op(.AND);
    try program.returnTop(1);
    try testing.expect(try program.selects(.PUSH_AND_INLINE));
    const outcome = try program.differential();
    try testing.expect(!outcome.success);
    try testing.expectEqual(@as(u64, 1_000_000), outcome.gas_used);
}
