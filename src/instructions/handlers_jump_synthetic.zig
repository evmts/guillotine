//! Synthetic fused control-flow opcode handlers (PUSH+JUMP, PUSH+JUMPI, static jump targets).
const std = @import("std");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const OpcodeSynthetic = @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic;
const jump_handlers = @import("handlers_jump.zig");

/// Synthetic jump opcode handlers for the EVM stack frame.
/// These handle statically optimized jump operations.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        /// The schedule cursor stored in a jump_static metadata item.
        inline fn staticTarget(item: Dispatch.Item) [*]const Dispatch.Item {
            return @ptrCast(@alignCast(item.jump_static.dispatch));
        }

        const Jump = jump_handlers.Handlers(FrameType);

        /// Jump directly to a statically known location without a jump table lookup,
        /// entering the target block here (`takeStaticJump`).
        /// The cursor points to: [0] = handler, [1] = jump_static metadata,
        /// [2] = jump_dest metadata of the target block.
        pub fn jump_to_static_location(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .JUMP_TO_STATIC_LOCATION, cursor, s, gas);
            return Jump.takeStaticJump(
                self,
                .JUMP_TO_STATIC_LOCATION,
                staticTarget(cursor[1]),
                cursor[2].jump_dest,
                s,
                gas,
            );
        }

        /// Conditionally jump to a statically known location without a jump table
        /// lookup. Either way the successor block is entered here.
        /// The cursor points to: [0] = handler, [1] = jump_static metadata,
        /// [2] = jump_dest metadata of the target block, [3] = jump_dest metadata of
        /// the fall-through block.
        pub fn jumpi_to_static_location(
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
            N.before(self, .JUMPI_TO_STATIC_LOCATION, cursor, s, gas);
            const condition = s.pop_unsafe();
            if (condition != 0) {
                return Jump.takeStaticJump(
                    self,
                    .JUMPI_TO_STATIC_LOCATION,
                    staticTarget(cursor[1]),
                    cursor[2].jump_dest,
                    s,
                    gas,
                );
            }
            return Jump.fallThroughStaticJump(self, .JUMPI_TO_STATIC_LOCATION, cursor, cursor[3].jump_dest, s, gas);
        }

        /// INVALID_JUMP_TARGET - where a static jump to a non-JUMPDEST lands. Invalid
        /// targets in unreachable code are legal, so preprocessing points such jumps here
        /// and the error surfaces only when the jump is taken. It maps to no bytecode
        /// instruction: the jump handler already stepped MinimalEvm through the failed JUMP.
        pub fn invalid_jump_target(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            _ = cursor;
            return N.exit(self, .INVALID_JUMP_TARGET, N.StackView.init(sp, t0, t1, t2, t3), gas, .invalid_jump);
        }

        /// BLOCK_BEGIN - start of a basic block reached by falling through a non-taken JUMPI
        /// or a gas-observing instruction. It maps to no bytecode instruction. Like JUMPDEST
        /// it charges the block's static gas and validates the block's stack bounds in one
        /// shot, but it charges no gas of its own.
        pub fn block_begin(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const stack_view = N.StackView.init(sp, t0, t1, t2, t3);
            return Jump.enterBlock(self, .BLOCK_BEGIN, cursor, stack_view, gas);
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const Opcode = @import("../opcodes/opcode.zig").Opcode;
const bytecode_mod = @import("../bytecode/bytecode.zig");
const frame_handlers = @import("../frame/frame_handlers.zig");
const FusedEvm = @import("../evm.zig").Evm(.{});
const PlainEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });
const FusedFrame = FusedEvm.Frame;
const FusedBytecode = bytecode_mod.Bytecode(.{
    .max_bytecode_size = FusedFrame.config.max_bytecode_size,
    .max_initcode_size = FusedFrame.config.max_initcode_size,
    .fusions_enabled = true,
    .hardfork = FusedFrame.config.hardfork,
});

/// Test-only bytecode builder and runner. Every program runs on an EVM with fusion
/// (where PUSH+JUMP and PUSH+JUMPI become static jumps) and on one without it, and
/// both runs must agree on success, gas and output.
const TestProgram = struct {
    code: [1024]u8 = undefined,
    len: usize = 0,

    const max_words = 4;
    const Outcome = struct {
        success: bool,
        reverted: bool,
        /// Gas charged to the transaction, including the 21000 intrinsic gas.
        gas_used: u64,
        gas_left: u64,
        data: [max_words * 32]u8,
        data_len: usize,

        /// The `index`-th returned word; word 0 is the item that was on top of the stack.
        fn word(self: *const Outcome, index: usize) !u256 {
            if ((index + 1) * 32 > self.data_len) return error.WordNotReturned;
            return std.mem.readInt(u256, self.data[index * 32 ..][0..32], .big);
        }

        /// An exceptional halt: not a REVERT, and every unit of gas consumed.
        fn expectHalt(self: *const Outcome) !void {
            try testing.expect(!self.success);
            try testing.expect(!self.reverted);
            try testing.expectEqual(@as(u64, 0), self.gas_left);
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

    fn push1(self: *TestProgram, value: u8) !void {
        try self.op(.PUSH1);
        try self.byte(value);
    }

    fn push2(self: *TestProgram, value: u16) !void {
        try self.op(.PUSH2);
        try self.byte(@intCast(value >> 8));
        try self.byte(@intCast(value & 0xff));
    }

    /// PUSH32 `value`.
    fn push32(self: *TestProgram, value: u256) !void {
        try self.op(.PUSH32);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes) |b| try self.byte(b);
    }

    /// `count` times PUSH1 0, POP: 5 gas per pair, stack unchanged.
    fn pushPop(self: *TestProgram, count: usize) !void {
        for (0..count) |_| {
            try self.push1(0);
            try self.op(.POP);
        }
    }

    /// PUSH2 of a forward jump destination that `jumpdest` fills in. Returns the label.
    fn pushLabel(self: *TestProgram) !usize {
        try self.push2(0);
        return self.len - 2;
    }

    /// Places a JUMPDEST here and points the PUSH2 of `label` at it.
    fn jumpdest(self: *TestProgram, label: usize) !void {
        self.code[label] = @intCast(self.len >> 8);
        self.code[label + 1] = @intCast(self.len & 0xff);
        try self.op(.JUMPDEST);
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    fn returnTop(self: *TestProgram, count: u8) !void {
        if (count > max_words) return error.TooManyWords;
        for (0..count) |index| {
            try self.push2(@intCast(index * 32));
            try self.op(.MSTORE);
        }
        try self.push2(@as(u16, count) * 32);
        try self.push1(0);
        try self.op(.RETURN);
    }

    /// True when the fused schedule of the program contains `opcode`'s handler.
    fn schedules(self: *const TestProgram, opcode: OpcodeSynthetic) !bool {
        const allocator = testing.allocator;
        var bytecode = try FusedBytecode.init(allocator, self.code[0..self.len]);
        defer bytecode.deinit();
        const Schedule = FusedFrame.Dispatch.DispatchSchedule;
        var schedule = try Schedule.init(allocator, &bytecode, &FusedFrame.opcode_handlers, null);
        defer schedule.deinit();
        const handler = frame_handlers.getSyntheticHandler(FusedFrame, opcode);
        for (schedule.items) |item| {
            if (comptime FusedFrame.Dispatch.item_tagged) {
                if (item != .opcode_handler) continue;
            }
            if (item.opcode_handler == handler) return true;
        }
        return false;
    }

    /// Runs the program with and without fusion, checks that both runs agree and
    /// returns the outcome.
    fn run(self: *const TestProgram, gas: u64) !Outcome {
        const fused = try self.runOn(FusedEvm, gas);
        const plain = try self.runOn(PlainEvm, gas);
        try testing.expectEqual(plain.success, fused.success);
        try testing.expectEqual(plain.reverted, fused.reverted);
        try testing.expectEqual(plain.gas_left, fused.gas_left);
        try testing.expectEqualSlices(u8, plain.data[0..plain.data_len], fused.data[0..fused.data_len]);
        return fused;
    }

    fn runOn(self: *const TestProgram, comptime EvmType: type, gas: u64) !Outcome {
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
            .reverted = result.reverted,
            .gas_used = gas - result.gas_left,
            .gas_left = result.gas_left,
            .data = undefined,
            .data_len = @min(result.output.len, max_words * 32),
        };
        @memcpy(outcome.data[0..outcome.data_len], result.output[0..outcome.data_len]);
        return outcome;
    }
};

test "jump_to_static_location - direct jump without search" {
    // PUSH2 target, JUMP, INVALID, JUMPDEST, PUSH1 0x42, return.
    var program = TestProgram{};
    const target = try program.pushLabel();
    try program.op(.JUMP);
    try program.op(.INVALID);
    try program.jumpdest(target);
    try program.push1(0x42);
    try program.returnTop(1);
    try testing.expect(try program.schedules(.JUMP_TO_STATIC_LOCATION));

    const outcome = try program.run(1_000_000);
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 0x42), try outcome.word(0));
}

test "jumpi_to_static_location - conditional jump taken" {
    // PUSH1 1, PUSH2 target, JUMPI, INVALID, JUMPDEST, PUSH1 0x42, return.
    var program = TestProgram{};
    try program.push1(1);
    const target = try program.pushLabel();
    try program.op(.JUMPI);
    try program.op(.INVALID);
    try program.jumpdest(target);
    try program.push1(0x42);
    try program.returnTop(1);
    try testing.expect(try program.schedules(.JUMPI_TO_STATIC_LOCATION));

    const outcome = try program.run(1_000_000);
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 0x42), try outcome.word(0));

    // The condition is popped: the stack is empty at the target.
    var popped = TestProgram{};
    try popped.push1(1);
    const popped_target = try popped.pushLabel();
    try popped.op(.JUMPI);
    try popped.op(.STOP);
    try popped.jumpdest(popped_target);
    try popped.op(.POP);
    const underflow = try popped.run(1_000_000);
    try underflow.expectHalt();
}

test "jumpi_to_static_location - conditional jump not taken" {
    // PUSH1 0, PUSH2 target, JUMPI, PUSH1 0x11, return, JUMPDEST, PUSH1 0x42, return.
    var program = TestProgram{};
    try program.push1(0);
    const target = try program.pushLabel();
    try program.op(.JUMPI);
    try program.push1(0x11);
    try program.returnTop(1);
    try program.jumpdest(target);
    try program.push1(0x42);
    try program.returnTop(1);
    try testing.expect(try program.schedules(.JUMPI_TO_STATIC_LOCATION));

    const outcome = try program.run(1_000_000);
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 0x11), try outcome.word(0));

    // The condition is popped: the fall-through block finds an empty stack.
    var popped = TestProgram{};
    try popped.push1(0);
    const popped_target = try popped.pushLabel();
    try popped.op(.JUMPI);
    try popped.op(.POP);
    try popped.jumpdest(popped_target);
    const underflow = try popped.run(1_000_000);
    try underflow.expectHalt();
}

test "jump_to_static_location - loop of static jumps matches dynamic jumps" {
    // PUSH1 100; loop: JUMPDEST, PUSH1 1, SWAP1, SUB, DUP1, PUSH1 0, ADD, PUSH2 loop, JUMPI; return the counter.
    // The trailing `PUSH1 0, ADD` keeps `PUSH2 loop, JUMPI` scheduled as `JUMPI_TO_STATIC_LOCATION`
    // rather than fusing the whole decrement-branch idiom into `COUNTDOWN_JUMPI`.
    var program = TestProgram{};
    try program.push1(100);
    const loop: u16 = @intCast(program.len);
    try program.op(.JUMPDEST);
    try program.push1(1);
    try program.op(.SWAP1);
    try program.op(.SUB);
    try program.op(.DUP1);
    try program.push1(0);
    try program.op(.ADD);
    try program.push2(loop);
    try program.op(.JUMPI);
    try program.returnTop(1);
    try testing.expect(try program.schedules(.JUMPI_TO_STATIC_LOCATION));

    const outcome = try program.run(1_000_000);
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 0), try outcome.word(0));
    // PUSH1 (3), then 100 loop blocks of JUMPDEST (1) + 3 * 7 (PUSH1, SWAP1, SUB, DUP1, PUSH1, ADD, PUSH2) + JUMPI (10).
    // The return code costs PUSH2 (3) + MSTORE (3 + 3 memory) + PUSH2 (3) + PUSH1 (3) + RETURN (0) = 15.
    try testing.expectEqual(@as(u64, 21000 + 3 + 100 * 32 + 15), outcome.gas_used);
}

test "jump_to_static_location - a target that is not a JUMPDEST halts" {
    // PUSH2 4, JUMP, STOP (pc 4).
    var stop_target = TestProgram{};
    try stop_target.push2(4);
    try stop_target.op(.JUMP);
    try stop_target.op(.STOP);
    try stop_target.op(.STOP);
    try testing.expect(try stop_target.schedules(.JUMP_TO_STATIC_LOCATION));
    const stop_outcome = try stop_target.run(1_000_000);
    try stop_outcome.expectHalt();

    // A target beyond any program counter.
    var far = TestProgram{};
    try far.push32(std.math.maxInt(u256));
    try far.op(.JUMP);
    try far.op(.JUMPDEST);
    const far_outcome = try far.run(1_000_000);
    try far_outcome.expectHalt();
}

test "jumpi_to_static_location - an invalid target matters only when taken" {
    for ([_]struct { condition: u8, taken: bool }{
        .{ .condition = 0, .taken = false },
        .{ .condition = 1, .taken = true },
    }) |case| {
        // PUSH1 condition, PUSH2 0x00ff, JUMPI, PUSH1 0x42, return.
        var program = TestProgram{};
        try program.push1(case.condition);
        try program.push2(0x00ff);
        try program.op(.JUMPI);
        try program.push1(0x42);
        try program.returnTop(1);
        const outcome = try program.run(1_000_000);
        if (case.taken) {
            try outcome.expectHalt();
        } else {
            try testing.expect(outcome.success);
            try testing.expectEqual(@as(u256, 0x42), try outcome.word(0));
        }
    }
}

test "static jumps charge the successor block exactly at the gas boundary" {
    // Taken: PUSH2 (3) + JUMP (8), then JUMPDEST (1) + 10 * (PUSH1 + POP) (50).
    var jump = TestProgram{};
    const jump_target = try jump.pushLabel();
    try jump.op(.JUMP);
    try jump.jumpdest(jump_target);
    try jump.pushPop(10);
    try jump.op(.STOP);
    const jump_exact = try jump.run(21000 + 62);
    try testing.expect(jump_exact.success);
    try testing.expectEqual(@as(u64, 0), jump_exact.gas_left);
    const jump_short = try jump.run(21000 + 61);
    try jump_short.expectHalt();

    // Fall-through: PUSH1 (3) + PUSH2 (3) + JUMPI (10), then 10 * (PUSH1 + POP) (50).
    var fall = TestProgram{};
    try fall.push1(0);
    const fall_target = try fall.pushLabel();
    try fall.op(.JUMPI);
    try fall.pushPop(10);
    try fall.op(.STOP);
    try fall.jumpdest(fall_target);
    const fall_exact = try fall.run(21000 + 66);
    try testing.expect(fall_exact.success);
    try testing.expectEqual(@as(u64, 0), fall_exact.gas_left);
    const fall_short = try fall.run(21000 + 65);
    try fall_short.expectHalt();
}
