//! Control-flow opcode handlers (JUMP, JUMPI, PC, JUMPDEST).
const std = @import("std");
const builtin = @import("builtin");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const verified_ops = @import("../core/verified_ops.zig");

/// Jump operation handlers for the EVM stack frame.
/// These handle control flow operations including JUMP, JUMPI, and JUMPDEST.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);
        const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");

        /// Resolve a dynamic jump destination to the schedule cursor of its JUMPDEST.
        /// Returns null when the destination is not a JUMPDEST.
        inline fn resolve(self: *FrameType, dest: WordType) ?[*]const Dispatch.Item {
            if (dest > std.math.maxInt(FrameType.PcType)) return null;
            const dest_pc: FrameType.PcType = @intCast(dest);
            const target = self.jump_table.findJumpTarget(dest_pc) orelse return null;
            return target.cursor;
        }

        /// JUMP opcode (0x56) - Unconditional jump.
        /// Pops destination from stack and transfers control to that location.
        /// The destination must be a valid JUMPDEST.
        ///
        /// The handler does not check the stack depth: the entry of the basic block
        /// that contains this JUMP validated the block's deepest stack access, and
        /// JUMP's one input is part of it (`Iterator.calculateBlockInfo`).
        pub fn jump(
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
            N.before(self, .JUMP, cursor, s, gas);
            if (comptime N.traced) (&self.getEvm().tracer).assert(
                s.size(self) >= 1,
                "JUMP: block entry must have validated one stack item",
            );
            const dest = s.pop_unsafe();
            const target = resolve(self, dest) orelse return N.exit(self, .JUMP, s, gas, .invalid_jump);
            return N.jump(self, .JUMP, target, s, gas);
        }

        /// JUMPI opcode (0x57) - Conditional jump.
        /// Pops destination and condition from stack.
        /// Jumps to destination if condition is non-zero, otherwise continues to next instruction.
        /// As for JUMP, block entry validated the two stack inputs.
        pub fn jumpi(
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
            N.before(self, .JUMPI, cursor, s, gas);
            if (comptime N.traced) (&self.getEvm().tracer).assert(
                s.size(self) >= 2,
                "JUMPI: block entry must have validated two stack items",
            );
            const dest = s.pop_unsafe();
            const condition = s.pop_unsafe();
            if (condition == 0) return N.next(self, .JUMPI, cursor, s, gas);
            const target = resolve(self, dest) orelse return N.exit(self, .JUMPI, s, gas, .invalid_jump);
            return N.jump(self, .JUMPI, target, s, gas);
        }

        /// Outcome of entering a basic block: the gas left after its static charge, or
        /// the reason the frame halts and the gas to report with it.
        pub const BlockCheck = union(enum) {
            ok: FrameType.GasType,
            halt: struct { gas: FrameType.GasType, code: handler_abi.ExitCode },
        };

        /// Charge the static gas of the block `meta` describes and validate its stack
        /// bounds against the current stack size. Shared by every way of entering a
        /// block: JUMPDEST, BLOCK_BEGIN and the static jumps that enter their
        /// successor block themselves.
        pub inline fn checkBlock(
            self: *FrameType,
            meta: Dispatch.JumpDestMetadata,
            s: N.StackView,
            gas_before: FrameType.GasType,
        ) BlockCheck {
            // With `FrameType.gas_checks_disabled` a block charges nothing, the same
            // as the first block and every dynamic charge; its stack bounds are still
            // validated.
            // A u32 block charge fits directly in i64. On narrower targets the
            // comparison must precede the signed conversion.
            const gas = if (comptime FrameType.gas_checks_disabled)
                gas_before
            else if (@bitSizeOf(FrameType.GasType) > @bitSizeOf(@TypeOf(meta.gas))) blk: {
                const remaining = gas_before - @as(FrameType.GasType, meta.gas);
                if (remaining < 0) {
                    @branchHint(.unlikely);
                    return .{ .halt = .{ .gas = remaining, .code = .out_of_gas } };
                }
                break :blk remaining;
            } else verified_ops.chargeGasChecked(FrameType.GasType, gas_before, meta.gas) orelse {
                @branchHint(.unlikely);
                return .{ .halt = .{ .gas = 0, .code = .out_of_gas } };
            };

            const size: u32 = @intCast(s.size(self));
            switch (verified_ops.blockStackGuardSpan(size, meta.min_stack, meta.entry_span)) {
                .ok => {},
                .underflow => {
                    @branchHint(.unlikely);
                    return .{ .halt = .{ .gas = gas, .code = .stack_underflow } };
                },
                .overflow => {
                    @branchHint(.unlikely);
                    return .{ .halt = .{ .gas = gas, .code = .stack_overflow } };
                },
            }
            return .{ .ok = gas };
        }

        /// Enter a basic block: charge its static gas and validate its stack bounds in one
        /// shot. Every instruction in the block then runs without gas or bounds checks.
        /// Shared by JUMPDEST and BLOCK_BEGIN. The cursor points to: [0] = handler,
        /// [1] = jump_dest metadata for the block.
        pub inline fn enterBlock(
            self: *FrameType,
            comptime opcode: Dispatch.UnifiedOpcode,
            cursor: [*]const Dispatch.Item,
            s: N.StackView,
            gas_before: FrameType.GasType,
        ) handler_abi.ExitCode {
            N.before(self, opcode, cursor, s, gas_before);
            switch (checkBlock(self, cursor[1].jump_dest, s, gas_before)) {
                .halt => |halt| return N.exit(self, opcode, s, halt.gas, halt.code),
                .ok => |gas| return N.next(self, opcode, cursor, s, gas),
            }
        }

        /// Take a static jump whose item carries its target block's metadata.
        ///
        /// `target` is the `jump_static` cursor of the item at `cursor` and `meta` the
        /// `jump_dest` item after it (`Dispatch.resolveStaticJumps`). For a jump to a
        /// JUMPDEST, `target` is the first instruction after the JUMPDEST and `meta`
        /// is a copy of the JUMPDEST's metadata: the block is charged and validated
        /// here and execution continues at `target`, with no dispatch through the
        /// JUMPDEST handler. For a jump to anything else, `target` is the
        /// invalid-jump item and `meta` charges nothing.
        ///
        /// Builds with instruction hooks instead run the JUMPDEST handler's own
        /// logic on the JUMPDEST's cursor, so the tracer and MinimalEvm see the
        /// JUMPDEST as its own step, exactly as after a dynamic jump. They also
        /// check that the copied metadata equals the JUMPDEST's.
        pub inline fn takeStaticJump(
            self: *FrameType,
            comptime opcode: Dispatch.UnifiedOpcode,
            target: [*]const Dispatch.Item,
            meta: Dispatch.JumpDestMetadata,
            s: N.StackView,
            gas_before: FrameType.GasType,
        ) handler_abi.ExitCode {
            if (comptime N.traced) {
                // Items carry their tag in these builds. Only a JUMPDEST's first
                // instruction is preceded by `jump_dest` metadata among jump targets.
                if ((target - 1)[0] != .jump_dest) return N.jump(self, opcode, target, s, gas_before);
                const landing = target - Dispatch.jumpdest_items;
                (&self.getEvm().tracer).assert(
                    @as(u64, @bitCast(landing[1].jump_dest)) == @as(u64, @bitCast(meta)),
                    "static jump: folded block metadata differs from its JUMPDEST's",
                );
                N.flush(self, s, gas_before);
                self.afterInstruction(opcode, landing[0].opcode_handler, landing);
                return enterBlock(self, .JUMPDEST, landing, s, gas_before);
            }
            switch (checkBlock(self, meta, s, gas_before)) {
                .halt => |halt| return N.exit(self, opcode, s, halt.gas, halt.code),
                .ok => |gas| return N.jump(self, opcode, target, s, gas),
            }
        }

        /// Fall through a conditional static jump that was not taken.
        ///
        /// `meta` is the last item of the jump at `cursor`: the metadata of the block
        /// that starts at the next instruction. It is charged and validated here, so
        /// the schedule holds no BLOCK_BEGIN after the jump. When the next
        /// instruction is a JUMPDEST, or the code ends, `meta` charges nothing and
        /// the JUMPDEST (or the implicit STOP) runs as usual.
        ///
        /// Builds with instruction hooks report the block entry to the tracer as the
        /// BLOCK_BEGIN step it replaces.
        pub inline fn fallThroughStaticJump(
            self: *FrameType,
            comptime opcode: Dispatch.UnifiedOpcode,
            cursor: [*]const Dispatch.Item,
            meta: Dispatch.JumpDestMetadata,
            s: N.StackView,
            gas_before: FrameType.GasType,
        ) handler_abi.ExitCode {
            const count = comptime dispatch_opcode_data.itemCount(opcode);
            const next_cursor = cursor + count;
            const next_handler = next_cursor[0].opcode_handler;
            if (comptime N.traced) {
                N.flush(self, s, gas_before);
                self.afterInstruction(opcode, next_handler, next_cursor);
                // The tracer reads a block's metadata from the item after the cursor
                // it is given: `meta` is this jump's last item.
                (&self.getEvm().tracer).before_instruction(self, .BLOCK_BEGIN, cursor + count - 2);
            }
            const gas = switch (checkBlock(self, meta, s, gas_before)) {
                .halt => |halt| return N.exit(
                    self,
                    if (comptime N.traced) .BLOCK_BEGIN else opcode,
                    s,
                    halt.gas,
                    halt.code,
                ),
                .ok => |gas| gas,
            };
            if (comptime N.traced) {
                N.flush(self, s, gas);
                self.afterInstruction(.BLOCK_BEGIN, next_handler, next_cursor);
            }
            const tos = handler_abi.toLimbs(WordType, s.tos);
            return @call(
                handler_abi.tail_mod,
                next_handler,
                .{ self, next_cursor, s.sp, gas, tos[0], tos[1], tos[2], tos[3] },
            );
        }

        /// JUMPDEST opcode (0x5b) - Mark valid jump destination.
        /// It is also the gas consumption and stack validation point for its basic block.
        pub fn jumpdest(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            return enterBlock(self, .JUMPDEST, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const Opcode = @import("../opcodes/opcode.zig").Opcode;
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only bytecode builder and runner. A test appends instructions, places jump
/// destinations, and runs the program as the callee of one call.
const TestProgram = struct {
    code: [max_code]u8 = undefined,
    len: usize = 0,

    /// The largest code an account can hold (EIP-170).
    const max_code = 24576;
    /// Bytes `returnTop(1)` appends.
    const return_one_len = 10;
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

    fn repeat(self: *TestProgram, opcode: Opcode, count: usize) !void {
        for (0..count) |_| try self.op(opcode);
    }

    fn push1(self: *TestProgram, value: u8) !void {
        try self.op(.PUSH1);
        try self.byte(value);
    }

    /// PUSH32 `value`.
    fn push32(self: *TestProgram, value: u256) !void {
        try self.op(.PUSH32);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes) |b| try self.byte(b);
    }

    /// `count` times PUSH1 0, POP: a block body of 5 gas per pair that leaves the stack as it was.
    fn pushPop(self: *TestProgram, count: usize) !void {
        for (0..count) |_| {
            try self.push1(0);
            try self.op(.POP);
        }
    }

    /// PUSH2 of a forward jump destination that `jumpdest` fills in. Returns the label.
    fn pushLabel(self: *TestProgram) !usize {
        try self.op(.PUSH2);
        const label = self.len;
        try self.byte(0);
        try self.byte(0);
        return label;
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
            try self.op(.PUSH2);
            try self.byte(@intCast((index * 32) >> 8));
            try self.byte(@intCast((index * 32) & 0xff));
            try self.op(.MSTORE);
        }
        try self.op(.PUSH2);
        try self.byte(@intCast((@as(usize, count) * 32) >> 8));
        try self.byte(@intCast((@as(usize, count) * 32) & 0xff));
        try self.push1(0);
        try self.op(.RETURN);
    }

    /// Appends `PUSH2 taken; JUMPI`, code that returns 0 on the fall-through path and
    /// 1 at `taken`, runs the program, and returns which path ran.
    fn branch(self: *TestProgram) !u256 {
        const taken = try self.pushLabel();
        try self.op(.JUMPI);
        try self.push1(0);
        try self.returnTop(1);
        try self.jumpdest(taken);
        try self.push1(1);
        try self.returnTop(1);
        const outcome = try self.run();
        try testing.expect(outcome.success);
        return outcome.word(0);
    }

    /// 1 when JUMPI with `condition` jumps, 0 when it falls through.
    fn jumpiTaken(condition: u256) !u256 {
        var program = TestProgram{};
        try program.push32(condition);
        return program.branch();
    }

    /// The value PC pushes when it sits at `position`, after `position` JUMPDESTs.
    fn pcAt(position: usize) !u256 {
        var program = TestProgram{};
        try program.repeat(.JUMPDEST, position);
        try program.op(.PC);
        try program.returnTop(1);
        const outcome = try program.run();
        try testing.expect(outcome.success);
        return outcome.word(0);
    }

    fn run(self: *const TestProgram) !Outcome {
        return self.runWithGas(1_000_000);
    }

    fn runWithGas(self: *const TestProgram, gas: u64) !Outcome {
        const allocator = testing.allocator;
        var db = TestEvm.Db.init(allocator);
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

        var evm = try TestEvm.init(allocator, &db, .{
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

test "JUMP opcode - basic jump" {
    var program = TestProgram{};
    const target = try program.pushLabel();
    try program.op(.JUMP);
    try program.op(.INVALID);
    try program.jumpdest(target);
    try program.push1(0x42);
    try program.returnTop(1);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 0x42), try outcome.word(0));

    // JUMP pops its destination: the stack is empty at the target.
    var popped = TestProgram{};
    const popped_target = try popped.pushLabel();
    try popped.op(.JUMP);
    try popped.jumpdest(popped_target);
    try popped.op(.POP);
    const underflow = try popped.run();
    try underflow.expectHalt();
}

test "JUMPI opcode - conditional jump taken" {
    try testing.expectEqual(@as(u256, 1), try TestProgram.jumpiTaken(1));

    // JUMPI pops destination and condition: the stack is empty at the target.
    var program = TestProgram{};
    try program.push1(1);
    const target = try program.pushLabel();
    try program.op(.JUMPI);
    try program.op(.STOP);
    try program.jumpdest(target);
    try program.op(.POP);
    const underflow = try program.run();
    try underflow.expectHalt();
}

test "JUMPI opcode - conditional jump not taken" {
    try testing.expectEqual(@as(u256, 0), try TestProgram.jumpiTaken(0));

    // JUMPI pops destination and condition: the stack is empty after the fall-through.
    var program = TestProgram{};
    try program.push1(0);
    const target = try program.pushLabel();
    try program.op(.JUMPI);
    try program.op(.POP);
    try program.jumpdest(target);
    const underflow = try program.run();
    try underflow.expectHalt();
}

test "JUMPDEST opcode - gas consumption" {
    // PUSH2 (3) + JUMP (8) + JUMPDEST (1).
    var empty_block = TestProgram{};
    const empty_target = try empty_block.pushLabel();
    try empty_block.op(.JUMP);
    try empty_block.jumpdest(empty_target);
    try empty_block.op(.STOP);
    const empty = try empty_block.run();
    try testing.expect(empty.success);
    try testing.expectEqual(@as(u64, 21000 + 12), empty.gas_used);

    // The block a JUMPDEST heads is charged in full: PUSH1 (3) + POP (2) more.
    var program = TestProgram{};
    const target = try program.pushLabel();
    try program.op(.JUMP);
    try program.jumpdest(target);
    try program.pushPop(1);
    try program.op(.STOP);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u64, 21000 + 17), outcome.gas_used);
}

test "JUMPDEST opcode - out of gas" {
    // First block: PUSH2 + JUMP = 11. Target block: JUMPDEST + 200 * (PUSH1 + POP) = 1001.
    var program = TestProgram{};
    const target = try program.pushLabel();
    try program.op(.JUMP);
    try program.jumpdest(target);
    try program.pushPop(200);
    try program.op(.STOP);
    const outcome = try program.runWithGas(21000 + 11 + 500);
    try outcome.expectHalt();
}

test "PC opcode - push program counter" {
    try testing.expectEqual(@as(u256, 42), try TestProgram.pcAt(42));
}

test "JUMPI opcode - various conditions" {
    const test_cases = [_]struct { condition: u256, should_jump: bool }{
        .{ .condition = 0, .should_jump = false },
        .{ .condition = 1, .should_jump = true },
        .{ .condition = 0xFF, .should_jump = true },
        .{ .condition = std.math.maxInt(u256), .should_jump = true },
        .{ .condition = 0x8000000000000000, .should_jump = true },
    };
    for (test_cases) |tc| {
        const expected: u256 = @intFromBool(tc.should_jump);
        try testing.expectEqual(expected, try TestProgram.jumpiTaken(tc.condition));
    }
}

test "Jump operations - stack underflow" {
    // JUMP with an empty stack.
    var jump = TestProgram{};
    try jump.op(.JUMP);
    const jump_outcome = try jump.run();
    try jump_outcome.expectHalt();

    // JUMPI with one item.
    var jumpi_one = TestProgram{};
    try jumpi_one.push1(100);
    try jumpi_one.op(.JUMPI);
    const jumpi_one_outcome = try jumpi_one.run();
    try jumpi_one_outcome.expectHalt();

    // JUMPI with an empty stack.
    var jumpi_empty = TestProgram{};
    try jumpi_empty.op(.JUMPI);
    const jumpi_empty_outcome = try jumpi_empty.run();
    try jumpi_empty_outcome.expectHalt();
}

test "PC opcode - different values" {
    // The last position is the largest one that leaves room for PC and the return code.
    const positions = [_]usize{ 0, 1, 100, 1000, TestProgram.max_code - 1 - TestProgram.return_one_len };
    for (positions) |position| {
        try testing.expectEqual(@as(u256, position), try TestProgram.pcAt(position));
    }
}

test "JUMPDEST opcode - empty block charges only the JUMPDEST" {
    // A JUMPDEST at the end of the code heads an empty block: PUSH2 (3) + JUMP (8) + JUMPDEST (1).
    var program = TestProgram{};
    const target = try program.pushLabel();
    try program.op(.JUMP);
    try program.jumpdest(target);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u64, 21000 + 12), outcome.gas_used);

    // Consecutive JUMPDESTs each head an empty block of 1 gas.
    var chain = TestProgram{};
    try chain.repeat(.JUMPDEST, 3);
    const chain_outcome = try chain.run();
    try testing.expect(chain_outcome.success);
    try testing.expectEqual(@as(u64, 21000 + 3), chain_outcome.gas_used);
}

test "JUMP opcode - dynamic validation with valid destination" {
    // PUSH1 5, JUMP, INVALID, INVALID, JUMPDEST (pc 5), PUSH1 0x42, return.
    var program = TestProgram{};
    try program.push1(5);
    try program.op(.JUMP);
    try program.op(.INVALID);
    try program.op(.INVALID);
    try testing.expectEqual(@as(usize, 5), program.len);
    try program.op(.JUMPDEST);
    try program.push1(0x42);
    try program.returnTop(1);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 0x42), try outcome.word(0));
}

test "JUMP opcode - dynamic validation with invalid destination" {
    // PUSH1 10, JUMP, STOP * 8 (pc 3..10), JUMPDEST (pc 11): pc 10 is a STOP.
    var program = TestProgram{};
    try program.push1(10);
    try program.op(.JUMP);
    try program.repeat(.STOP, 8);
    try program.op(.JUMPDEST);
    const outcome = try program.run();
    try outcome.expectHalt();
}

test "JUMPI opcode - dynamic validation with valid destination when taken" {
    // PUSH1 1, PUSH1 6, JUMPI, INVALID, JUMPDEST (pc 6), PUSH1 0x42, return.
    var program = TestProgram{};
    try program.push1(1);
    try program.push1(6);
    try program.op(.JUMPI);
    try program.op(.INVALID);
    try testing.expectEqual(@as(usize, 6), program.len);
    try program.op(.JUMPDEST);
    try program.push1(0x42);
    try program.returnTop(1);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 0x42), try outcome.word(0));
}

test "JUMPI opcode - dynamic validation with invalid destination when taken" {
    // PUSH1 1, PUSH1 10, JUMPI, STOP * 6 (pc 5..10), JUMPDEST (pc 11): pc 10 is a STOP.
    var program = TestProgram{};
    try program.push1(1);
    try program.push1(10);
    try program.op(.JUMPI);
    try program.repeat(.STOP, 6);
    try program.op(.JUMPDEST);
    const outcome = try program.run();
    try outcome.expectHalt();
}

test "JUMPI opcode - no validation when not taken" {
    // A zero condition ignores the destination, even one that is not a JUMPDEST.
    var program = TestProgram{};
    try program.push1(0);
    try program.push1(10);
    try program.op(.JUMPI);
    try program.push1(0x42);
    try program.returnTop(1);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 0x42), try outcome.word(0));
}

test "JUMP opcode - invalid destination halts exceptionally" {
    // PUSH1 dest, JUMP, STOP (pc 3), JUMPDEST (pc 4), STOP.
    const code = [_]u8{ 0x60, 0x03, 0x56, 0x00, 0x5b, 0x00 };
    var invalid = TestProgram{};
    for (code) |b| try invalid.byte(b);
    const invalid_outcome = try invalid.run();
    try invalid_outcome.expectHalt();

    // The same code jumping to pc 4 reaches the JUMPDEST and stops.
    var valid = invalid;
    valid.code[1] = 0x04;
    const valid_outcome = try valid.run();
    try testing.expect(valid_outcome.success);
}

test "JUMPI opcode - invalid destination halts when taken" {
    // PUSH1 1, PUSH1 dest, JUMPI (pc 4), JUMPDEST (pc 5), STOP.
    const code = [_]u8{ 0x60, 0x01, 0x60, 0x04, 0x57, 0x5b, 0x00 };
    var invalid = TestProgram{};
    for (code) |b| try invalid.byte(b);
    const invalid_outcome = try invalid.run();
    try invalid_outcome.expectHalt();

    var valid = invalid;
    valid.code[3] = 0x05;
    const valid_outcome = try valid.run();
    try testing.expect(valid_outcome.success);
}

test "JUMP opcode - a 0x5b byte inside PUSH data is not a destination" {
    // PUSH1 4, JUMP, PUSH1 0x5b (pc 3, its data byte at pc 4), STOP.
    const code = [_]u8{ 0x60, 0x04, 0x56, 0x60, 0x5b, 0x00 };
    var program = TestProgram{};
    for (code) |b| try program.byte(b);
    const outcome = try program.run();
    try outcome.expectHalt();
}

test "Jump operations - integration test" {
    // PC at pc 50, compared with 50, decides a JUMPI.
    var program = TestProgram{};
    try program.repeat(.JUMPDEST, 50);
    try program.op(.PC);
    try program.push1(50);
    try program.op(.EQ);
    try testing.expectEqual(@as(u256, 1), try program.branch());

    var unequal = TestProgram{};
    try unequal.repeat(.JUMPDEST, 50);
    try unequal.op(.PC);
    try unequal.push1(51);
    try unequal.op(.EQ);
    try testing.expectEqual(@as(u256, 0), try unequal.branch());
}

// ====== COMPREHENSIVE TESTS ======

test "JUMP opcode - boundary destinations" {
    // PUSH32 dest, JUMP, STOP: the code holds no JUMPDEST, so every destination halts.
    const destinations = [_]u256{
        0, // Beginning of code
        1, // Inside PUSH data
        0x5B, // JUMPDEST opcode value
        0xFF, // Byte boundary
        0xFFFF, // Word boundary
        0xFFFFFF, // 3-byte boundary
        std.math.maxInt(u32), // Max 32-bit value
        std.math.maxInt(u256), // Max destination
    };
    for (destinations) |dest| {
        var program = TestProgram{};
        try program.push32(dest);
        try program.op(.JUMP);
        try program.op(.STOP);
        const outcome = try program.run();
        try outcome.expectHalt();
    }
}

test "JUMPI opcode - edge case conditions" {
    const edge_cases = [_]struct { condition: u256, should_jump: bool }{
        .{ .condition = 0, .should_jump = false },
        .{ .condition = 1, .should_jump = true },
        .{ .condition = 2, .should_jump = true },
        .{ .condition = 0x80, .should_jump = true },
        .{ .condition = 0xFF, .should_jump = true },
        .{ .condition = 0x100, .should_jump = true },
        .{ .condition = 0x8000000000000000, .should_jump = true },
        .{ .condition = std.math.maxInt(u128), .should_jump = true },
        .{ .condition = std.math.maxInt(u256) - 1, .should_jump = true },
        .{ .condition = std.math.maxInt(u256), .should_jump = true },
        .{ .condition = @as(u256, 1) << 255, .should_jump = true },
    };
    for (edge_cases) |tc| {
        const expected: u256 = @intFromBool(tc.should_jump);
        try testing.expectEqual(expected, try TestProgram.jumpiTaken(tc.condition));
    }
}

test "JUMPDEST opcode - various gas costs" {
    // Blocks of JUMPDEST + n * (PUSH1 + POP): 1 + 5n gas after the 11-gas first block.
    const pairs = [_]usize{ 0, 1, 3, 10, 100, 1000 };
    for (pairs) |n| {
        var program = TestProgram{};
        const target = try program.pushLabel();
        try program.op(.JUMP);
        try program.jumpdest(target);
        try program.pushPop(n);
        try program.op(.STOP);
        const outcome = try program.run();
        try testing.expect(outcome.success);
        try testing.expectEqual(@as(u64, 21000 + 11 + 1 + 5 * n), outcome.gas_used);
    }
}

test "JUMPDEST opcode - exact gas boundary" {
    // First block 11 gas, target block JUMPDEST + 20 * (PUSH1 + POP) = 101 gas.
    var program = TestProgram{};
    const target = try program.pushLabel();
    try program.op(.JUMP);
    try program.jumpdest(target);
    try program.pushPop(20);
    try program.op(.STOP);
    const required: u64 = 21000 + 112;

    const spare = try program.runWithGas(required + 1);
    try testing.expect(spare.success);
    try testing.expectEqual(@as(u64, 1), spare.gas_left);

    const exact = try program.runWithGas(required);
    try testing.expect(exact.success);
    try testing.expectEqual(@as(u64, 0), exact.gas_left);

    const short = try program.runWithGas(required - 1);
    try short.expectHalt();

    // Code that is a lone JUMPDEST needs 1 gas beyond the intrinsic gas.
    var lone = TestProgram{};
    try lone.op(.JUMPDEST);
    const lone_short = try lone.runWithGas(21000);
    try lone_short.expectHalt();
    const lone_exact = try lone.runWithGas(21001);
    try testing.expect(lone_exact.success);
    try testing.expectEqual(@as(u64, 0), lone_exact.gas_left);

    // Empty code needs nothing beyond the intrinsic gas.
    const empty = TestProgram{};
    const empty_outcome = try empty.runWithGas(21000);
    try testing.expect(empty_outcome.success);
    try testing.expectEqual(@as(u64, 0), empty_outcome.gas_left);
}

test "PC opcode - boundary values" {
    const positions = [_]usize{ 0x5B, 0xFF, 0x100, 0xFFF, 0x1000, 0x4000 };
    for (positions) |position| {
        try testing.expectEqual(@as(u256, position), try TestProgram.pcAt(position));
    }
}

test "Jump operations - gas consumption patterns" {
    // JUMP costs 8: PUSH2 (3) + JUMP (8) + JUMPDEST (1).
    var jump = TestProgram{};
    const jump_target = try jump.pushLabel();
    try jump.op(.JUMP);
    try jump.jumpdest(jump_target);
    const jump_outcome = try jump.run();
    try testing.expectEqual(@as(u64, 21000 + 12), jump_outcome.gas_used);

    // JUMPI costs 10 taken or not: PUSH1 (3) + PUSH2 (3) + JUMPI (10) + JUMPDEST (1).
    for ([_]u8{ 1, 0 }) |condition| {
        var jumpi = TestProgram{};
        try jumpi.push1(condition);
        const jumpi_target = try jumpi.pushLabel();
        try jumpi.op(.JUMPI);
        try jumpi.jumpdest(jumpi_target);
        const jumpi_outcome = try jumpi.run();
        try testing.expect(jumpi_outcome.success);
        try testing.expectEqual(@as(u64, 21000 + 17), jumpi_outcome.gas_used);
    }

    // PC costs 2: PC (2) + POP (2).
    var pc = TestProgram{};
    try pc.op(.PC);
    try pc.op(.POP);
    const pc_outcome = try pc.run();
    try testing.expect(pc_outcome.success);
    try testing.expectEqual(@as(u64, 21000 + 4), pc_outcome.gas_used);
}

test "JUMPDEST opcode - stack requirements validation" {
    // The target block needs 3 items (ADD, ADD) but the stack holds 2.
    var underflow = TestProgram{};
    try underflow.push1(100);
    try underflow.push1(200);
    const underflow_target = try underflow.pushLabel();
    try underflow.op(.JUMP);
    try underflow.jumpdest(underflow_target);
    try underflow.repeat(.ADD, 2);
    try underflow.op(.STOP);
    const underflow_outcome = try underflow.run();
    try underflow_outcome.expectHalt();

    // 1020 items: a block that pushes 4 more fits, one that pushes 5 overflows.
    for ([_]struct { pushes: usize, fits: bool }{
        .{ .pushes = 4, .fits = true },
        .{ .pushes = 5, .fits = false },
    }) |case| {
        var program = TestProgram{};
        try program.repeat(.PUSH0, 1020);
        const target = try program.pushLabel();
        try program.op(.JUMP);
        try program.jumpdest(target);
        try program.repeat(.PUSH0, case.pushes);
        try program.op(.STOP);
        const outcome = try program.run();
        if (case.fits) try testing.expect(outcome.success) else try outcome.expectHalt();
    }

    // 5 items: a block that needs 3 and grows the stack by 1 runs.
    var valid = TestProgram{};
    try valid.repeat(.PUSH0, 5);
    const valid_target = try valid.pushLabel();
    try valid.op(.JUMP);
    try valid.jumpdest(valid_target);
    try valid.repeat(.ADD, 2);
    try valid.repeat(.PUSH0, 3);
    try valid.returnTop(1);
    const valid_outcome = try valid.run();
    try testing.expect(valid_outcome.success);
    try testing.expectEqual(@as(u256, 0), try valid_outcome.word(0));
}

/// 1022 items, a JUMP and a taken JUMPI, then two pushes fill the stack to 1024;
/// `with_pc` appends a PC that has no room left.
fn maxDepthProgram(with_pc: bool) !TestProgram.Outcome {
    var program = TestProgram{};
    try program.repeat(.PUSH0, 1022);
    const after_jump = try program.pushLabel();
    try program.op(.JUMP);
    try program.jumpdest(after_jump);
    try program.push1(1);
    const after_jumpi = try program.pushLabel();
    try program.op(.JUMPI);
    try program.jumpdest(after_jumpi);
    try program.repeat(.PUSH0, 2);
    if (with_pc) try program.op(.PC);
    try program.op(.STOP);
    return program.run();
}

test "Jump operations - maximum stack depth" {
    const full = try maxDepthProgram(false);
    try testing.expect(full.success);
    const overflow = try maxDepthProgram(true);
    try overflow.expectHalt();
}

test "JUMPI opcode - pattern analysis" {
    const patterns = [_]struct { name: []const u8, code: []const u8, should_jump: bool }{
        // PUSH1 5, PUSH1 5, EQ
        .{ .name = "after equality check", .code = &.{ 0x60, 0x05, 0x60, 0x05, 0x14 }, .should_jump = true },
        // PUSH1 5, PUSH1 6, EQ
        .{ .name = "after inequality check", .code = &.{ 0x60, 0x05, 0x60, 0x06, 0x14 }, .should_jump = false },
        // PUSH1 0, ISZERO
        .{ .name = "after ISZERO true", .code = &.{ 0x60, 0x00, 0x15 }, .should_jump = true },
        // PUSH1 5, ISZERO
        .{ .name = "after ISZERO false", .code = &.{ 0x60, 0x05, 0x15 }, .should_jump = false },
        // PUSH1 10, PUSH1 5, LT: 5 < 10
        .{ .name = "after LT true", .code = &.{ 0x60, 0x0a, 0x60, 0x05, 0x10 }, .should_jump = true },
        // PUSH1 5, PUSH1 10, LT: 10 < 5
        .{ .name = "after LT false", .code = &.{ 0x60, 0x05, 0x60, 0x0a, 0x10 }, .should_jump = false },
    };
    for (patterns) |pattern| {
        var program = TestProgram{};
        for (pattern.code) |b| try program.byte(b);
        const expected: u256 = @intFromBool(pattern.should_jump);
        testing.expectEqual(expected, try program.branch()) catch |err| {
            log.err("JUMPI pattern '{s}' took the wrong path", .{pattern.name});
            return err;
        };
    }
}
