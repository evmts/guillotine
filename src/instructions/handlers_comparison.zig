//! Comparison opcode handlers (LT, GT, SLT, SGT, EQ, ISZERO).
const std = @import("std");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");

/// Comparison opcode handlers for the EVM stack frame.
/// These are generic structs that return static handlers for a given FrameType.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const dispatch_next = @import("dispatch_next.zig");
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        /// LT opcode (0x10) - Less than comparison.
        pub fn lt(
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
            N.before(self, .LT, cursor, s, gas);
            // EVM: pops a (top), then b (second); pushes (a < b)
            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return @intFromBool(top < second);
                }
            }.op);
            return N.next(self, .LT, cursor, s, gas);
        }

        /// GT opcode (0x11) - Greater than comparison.
        pub fn gt(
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
            N.before(self, .GT, cursor, s, gas);
            // EVM: pops a (top), then b (second); pushes (a > b)
            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return @intFromBool(top > second);
                }
            }.op);
            return N.next(self, .GT, cursor, s, gas);
        }

        /// SLT opcode (0x12) - Signed less than comparison.
        pub fn slt(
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
            N.before(self, .SLT, cursor, s, gas);
            const a = s.pop_unsafe(); // Top of stack (second pushed value)
            const b = s.peek_unsafe(); // Second from top (first pushed value)
            const a_signed = @as(@Int(.signed, @bitSizeOf(WordType)), @bitCast(a));
            const b_signed = @as(@Int(.signed, @bitSizeOf(WordType)), @bitCast(b));
            // EVM: pops a (top), then b; pushes (a < b) with signed comparison
            const result: WordType = @intFromBool(a_signed < b_signed);
            s.set_top_unsafe(result);
            return N.next(self, .SLT, cursor, s, gas);
        }

        /// SGT opcode (0x13) - Signed greater than comparison.
        pub fn sgt(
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
            N.before(self, .SGT, cursor, s, gas);
            const a = s.pop_unsafe(); // Top of stack (second pushed value)
            const b = s.peek_unsafe(); // Second from top (first pushed value)
            const a_signed = @as(@Int(.signed, @bitSizeOf(WordType)), @bitCast(a));
            const b_signed = @as(@Int(.signed, @bitSizeOf(WordType)), @bitCast(b));
            // EVM: pops a (top), then b; pushes (a > b) with signed comparison
            const result: WordType = @intFromBool(a_signed > b_signed);
            s.set_top_unsafe(result);
            return N.next(self, .SGT, cursor, s, gas);
        }

        /// EQ opcode (0x14) - Equality comparison.
        pub fn eq(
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
            N.before(self, .EQ, cursor, s, gas);

            // EVM: pops top, then second, and pushes (top == second)
            s.binary_op_unsafe(struct {
                fn op(top: WordType, second: WordType) WordType {
                    return @intFromBool(top == second);
                }
            }.op);

            return N.next(self, .EQ, cursor, s, gas);
        }

        /// ISZERO opcode (0x15) - Check if value is zero.
        pub fn iszero(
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
            N.before(self, .ISZERO, cursor, s, gas);
            const value = s.peek_unsafe();
            const result: WordType = @intFromBool(value == 0);
            s.set_top_unsafe(result);
            return N.next(self, .ISZERO, cursor, s, gas);
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const Opcode = @import("../opcodes/opcode.zig").Opcode;
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only bytecode builder and runner. A test appends pushes and opcodes, asks for the
/// top stack items to be returned, and runs the program as the callee of one call.
const TestProgram = struct {
    code: [4096]u8 = undefined,
    len: usize = 0,

    const max_words = 8;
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
        try self.op(.PUSH1);
        try self.byte(0);
        try self.op(.RETURN);
    }

    fn run(self: *const TestProgram) !Outcome {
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

        const gas: u64 = 1_000_000;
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
            .gas_used = gas - result.gas_left,
            .data = undefined,
            .data_len = @min(result.output.len, max_words * 32),
        };
        @memcpy(outcome.data[0..outcome.data_len], result.output[0..outcome.data_len]);
        return outcome;
    }

    /// Runs `opcode` on `operands` and returns the single word it leaves on the stack.
    /// `operands[0]` is the top of the stack, as in the opcode's specification.
    fn eval(opcode: Opcode, operands: []const u256) !u256 {
        var program = TestProgram{};
        var index = operands.len;
        while (index > 0) : (index -= 1) try program.push(operands[index - 1]);
        try program.op(opcode);
        try program.returnTop(1);
        const outcome = try program.run();
        try testing.expect(outcome.success);
        try testing.expectEqual(@as(usize, 32), outcome.data_len);
        return outcome.word(0);
    }
};

// Comparison tests pass operands in reading order: `eval(.LT, &.{ a, b })` puts `a` on top
// of the stack and computes `a < b`, as the EVM specification defines LT.

test "LT opcode - less than comparison" {
    // Test: 5 < 10 = 1 (true)
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.LT, &.{ 5, 10 }));
}

test "LT opcode - consumes both operands" {
    var program = TestProgram{};
    try program.push(0xAA);
    try program.push(10);
    try program.push(5);
    try program.op(.LT);
    try program.returnTop(2);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 1), try outcome.word(0));
    try testing.expectEqual(@as(u256, 0xAA), try outcome.word(1));
}

test "LT opcode - not less than" {
    // Test: 10 < 5 = 0 (false)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.LT, &.{ 10, 5 }));
}

test "LT opcode - equal values" {
    // Test: 5 < 5 = 0 (false)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.LT, &.{ 5, 5 }));
}

test "GT opcode - greater than comparison" {
    // Test: 10 > 5 = 1 (true)
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.GT, &.{ 10, 5 }));
}

test "GT opcode - not greater than" {
    // Test: 5 > 10 = 0 (false)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.GT, &.{ 5, 10 }));
}

test "SLT opcode - signed less than positive" {
    // Test: 5 < 10 = 1 (true)
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SLT, &.{ 5, 10 }));
}

test "SLT opcode - signed less than negative" {
    // Test: -5 < 5 = 1 (true)
    const neg_5 = std.math.maxInt(u256) - 4;
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SLT, &.{ neg_5, 5 }));
}

test "SLT opcode - signed comparison with max values" {
    // Test: MAX_SIGNED < MIN_SIGNED = 0 (false)
    const max_signed = std.math.shl(u256, @as(u256, 1), 255) - 1;
    const min_signed = std.math.shl(u256, @as(u256, 1), 255);
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SLT, &.{ max_signed, min_signed }));
}

test "SGT opcode - signed greater than positive" {
    // Test: 10 > 5 = 1 (true)
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SGT, &.{ 10, 5 }));
}

test "SGT opcode - signed greater than negative" {
    // Test: 5 > -5 = 1 (true)
    const neg_5 = std.math.maxInt(u256) - 4;
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SGT, &.{ 5, neg_5 }));
}

test "SGT opcode - two negative numbers" {
    // Test: -5 > -10 = 1 (true)
    const neg_5 = std.math.maxInt(u256) - 4;
    const neg_10 = std.math.maxInt(u256) - 9;
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SGT, &.{ neg_5, neg_10 }));
}

test "EQ opcode - equal values" {
    // Test: 42 == 42 = 1 (true)
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.EQ, &.{ 42, 42 }));
}

test "EQ opcode - not equal values" {
    // Test: 42 == 43 = 0 (false)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.EQ, &.{ 42, 43 }));
}

test "EQ opcode - max value comparison" {
    // Test: MAX == MAX = 1 (true)
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.EQ, &.{ max, max }));
}

test "EQ opcode - values differing only in the high limb" {
    // Test: 2^192 + 7 == 7 = 0 (all 256 bits take part)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.EQ, &.{ (@as(u256, 1) << 192) + 7, 7 }));
}

test "ISZERO opcode - zero value" {
    // Test: is 0 zero? = 1 (true)
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.ISZERO, &.{0}));
}

test "ISZERO opcode - non-zero value" {
    // Test: is 42 zero? = 0 (false)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.ISZERO, &.{42}));
}

test "ISZERO opcode - max value" {
    // Test: is MAX_U256 zero? = 0 (false)
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.ISZERO, &.{std.math.maxInt(u256)}));
}

test "comparison opcodes - boundary values" {
    // Test LT: 0 < 1 = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.LT, &.{ 0, 1 }));
    // Test GT: MAX > MAX-1 = 1
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.GT, &.{ max, max - 1 }));
}

test "LT opcode - max values" {
    // Test: MAX-1 < MAX = 1
    const max = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.LT, &.{ max - 1, max }));
}

test "LT opcode - unsigned view of the sign bit" {
    // Test: 1 < 2^255 = 1 (LT is unsigned; SLT gives 0 for the same operands)
    const high_bit = @as(u256, 1) << 255;
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.LT, &.{ 1, high_bit }));
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SLT, &.{ 1, high_bit }));
}

test "GT opcode - zero comparison" {
    // Test: 1 > 0 = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.GT, &.{ 1, 0 }));
}

test "GT opcode - equal values" {
    // Test: 42 > 42 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.GT, &.{ 42, 42 }));
}

test "SLT opcode - mixed signs" {
    // Test: 5 < -5 = 0 (false, positive is greater than negative)
    const neg_5 = std.math.maxInt(u256) - 4;
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SLT, &.{ 5, neg_5 }));
}

test "SLT opcode - zero comparisons" {
    // Test: 0 < -1 = 0 (false, 0 is greater than -1)
    const neg_1 = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SLT, &.{ 0, neg_1 }));
}

test "SLT opcode - edge case MIN and MAX" {
    // Test: MIN_SIGNED < MAX_SIGNED = 1 (true)
    const min_signed = std.math.shl(u256, @as(u256, 1), 255);
    const max_signed = std.math.shl(u256, @as(u256, 1), 255) - 1;
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SLT, &.{ min_signed, max_signed }));
}

test "SGT opcode - zero comparison" {
    // Test: -1 > 0 = 0 (false)
    const neg_1 = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SGT, &.{ neg_1, 0 }));
}

test "SGT opcode - equal negative values" {
    // Test: -42 > -42 = 0
    const neg_42 = std.math.maxInt(u256) - 41;
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.SGT, &.{ neg_42, neg_42 }));
}

test "EQ opcode - zero comparison" {
    // Test: 0 == 0 = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.EQ, &.{ 0, 0 }));
}

test "EQ opcode - one off comparison" {
    // Test: 1000000 == 1000001 = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.EQ, &.{ 1000000, 1000001 }));
}

test "ISZERO opcode - one value" {
    // Test: is 1 zero? = 0
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.ISZERO, &.{1}));
}

test "ISZERO opcode - large value" {
    // Test: is 2^200 zero? = 0
    const large = std.math.shl(u256, @as(u256, 1), 200);
    try testing.expectEqual(@as(u256, 0), try TestProgram.eval(.ISZERO, &.{large}));
}

test "ISZERO opcode - keeps the stack below" {
    var program = TestProgram{};
    try program.push(0xAA);
    try program.push(0);
    try program.op(.ISZERO);
    try program.returnTop(2);
    const outcome = try program.run();
    try testing.expect(outcome.success);
    try testing.expectEqual(@as(u256, 1), try outcome.word(0));
    try testing.expectEqual(@as(u256, 0xAA), try outcome.word(1));
}

test "comparison consistency - LT and GT" {
    // If a < b, then b > a
    const lt_result = try TestProgram.eval(.LT, &.{ 5, 10 });
    const gt_result = try TestProgram.eval(.GT, &.{ 10, 5 });
    try testing.expectEqual(lt_result, gt_result);
    try testing.expectEqual(@as(u256, 1), lt_result);
}

test "comparison consistency - signed operations" {
    const neg_10 = std.math.maxInt(u256) - 9;
    const neg_5 = std.math.maxInt(u256) - 4;
    // Test: -10 < -5 = 1 and -5 > -10 = 1
    const slt_result = try TestProgram.eval(.SLT, &.{ neg_10, neg_5 });
    const sgt_result = try TestProgram.eval(.SGT, &.{ neg_5, neg_10 });
    try testing.expectEqual(slt_result, sgt_result);
    try testing.expectEqual(@as(u256, 1), slt_result);
}

test "EQ and ISZERO relationship" {
    // Test: (x == 0) is ISZERO(x), for zero and non-zero x
    for ([_]u256{ 0, 7 }) |value| {
        const eq_result = try TestProgram.eval(.EQ, &.{ value, 0 });
        const iszero_result = try TestProgram.eval(.ISZERO, &.{value});
        try testing.expectEqual(eq_result, iszero_result);
        try testing.expectEqual(@as(u256, @intFromBool(value == 0)), eq_result);
    }
}

test "LT and GT with extreme values" {
    const max = std.math.maxInt(u256);
    // Test: 0 < MAX = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.LT, &.{ 0, max }));
    // Test: MAX > 0 = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.GT, &.{ max, 0 }));
}

test "signed comparisons - boundary edge cases" {
    const min_signed = std.math.shl(u256, @as(u256, 1), 255);
    const max_signed = std.math.shl(u256, @as(u256, 1), 255) - 1;
    // Test: MIN_SIGNED < 0 = 1 (most negative is less than 0)
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SLT, &.{ min_signed, 0 }));
    // Test: 0 > MIN_SIGNED = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SGT, &.{ 0, min_signed }));
    // Test: MAX_SIGNED > 0 = 1
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.SGT, &.{ max_signed, 0 }));
}

test "EQ opcode - negative values" {
    // Test: -1 == -1 = 1
    const neg_1 = std.math.maxInt(u256);
    try testing.expectEqual(@as(u256, 1), try TestProgram.eval(.EQ, &.{ neg_1, neg_1 }));
}

test "comparison opcodes - static gas" {
    // LT, GT, SLT, SGT and EQ cost 3 gas (Yellow Paper W_verylow).
    var base = TestProgram{};
    try base.push(2);
    try base.push(1);
    try base.op(.POP);
    try base.returnTop(1);
    const base_outcome = try base.run();
    try testing.expect(base_outcome.success);

    for ([_]Opcode{ .LT, .GT, .SLT, .SGT, .EQ }) |opcode| {
        var program = TestProgram{};
        try program.push(2);
        try program.push(1);
        try program.op(opcode);
        try program.returnTop(1);
        const outcome = try program.run();
        try testing.expect(outcome.success);
        // POP costs 2 gas, the comparison 3.
        try testing.expectEqual(base_outcome.gas_used + 1, outcome.gas_used);
    }
}
