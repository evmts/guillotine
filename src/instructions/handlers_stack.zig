//! Stack manipulation opcode handlers (POP, PUSH0..PUSH32, DUP1..DUP16, SWAP1..SWAP16).
const std = @import("std");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const UnifiedOpcode = @import("../opcodes/opcode.zig").UnifiedOpcode;

/// Stack manipulation opcode handlers for the EVM stack frame.
/// These are generic structs that return static handlers for a given FrameType.
///
/// Basic-block entry validation (first block, JUMPDEST, BLOCK_BEGIN) guarantees the
/// stack bounds for every instruction in the block, so these handlers do not check them.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);

        /// POP opcode (0x50) - Remove item from stack.
        pub fn pop(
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
            N.before(self, .POP, cursor, s, gas);
            _ = s.pop_unsafe();
            return N.next(self, .POP, cursor, s, gas);
        }

        /// PUSH0 opcode (0x5f) - Push 0 onto stack.
        pub fn push0(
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
            N.before(self, .PUSH0, cursor, s, gas);
            s.push_unsafe(0);
            return N.next(self, .PUSH0, cursor, s, gas);
        }

        fn pushLimbsHandler(comptime limbs: u8) FrameType.OpcodeHandler {
            const push_base = @backingInt(UnifiedOpcode.PUSH1);
            const canonical_n: u8 = (limbs - 1) * 8 + 1;
            const opcode: UnifiedOpcode = @fromBackingInt(@intCast(push_base + @as(u16, canonical_n) - 1));
            return &struct {
                pub fn pushHandler(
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
                    var value: u256 = cursor[1].push_inline.value;
                    inline for (1..@as(usize, limbs)) |limb| {
                        value |= @as(u256, cursor[1 + limb].push_inline.value) << (64 * limb);
                    }
                    s.push_unsafe(@as(WordType, @truncate(value)));
                    return N.next(self, opcode, cursor, s, gas);
                }
            }.pushHandler;
        }

        /// Generate a push handler for PUSH1-PUSH32
        pub fn generatePushHandler(comptime push_n: u8) FrameType.OpcodeHandler {
            if (push_n == 0 or push_n > 32) @compileError("Only PUSH1 to PUSH32 is supported");
            const limbs = comptime Dispatch.pushLimbCount(push_n);
            if (comptime !N.traced) return pushLimbsHandler(limbs);
            const push_base = @backingInt(UnifiedOpcode.PUSH1);
            const opcode: UnifiedOpcode = @fromBackingInt(@intCast(push_base + @as(u16, push_n) - 1));
            return &struct {
                pub fn pushHandler(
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
                    var value: u256 = cursor[1].push_inline.value;
                    inline for (1..@as(usize, limbs)) |limb| {
                        value |= @as(u256, cursor[1 + limb].push_inline.value) << (64 * limb);
                    }
                    s.push_unsafe(@as(WordType, @truncate(value)));
                    return N.next(self, opcode, cursor, s, gas);
                }
            }.pushHandler;
        }

        /// Generate a dup handler for DUP1-DUP16
        pub fn generateDupHandler(comptime dup_n: u8) FrameType.OpcodeHandler {
            if (dup_n == 0 or dup_n > 16) @compileError("Only DUP1 to DUP16 is supported");
            const dup_base = @backingInt(UnifiedOpcode.DUP1);
            const opcode: UnifiedOpcode = @fromBackingInt(@intCast(dup_base + @as(u16, dup_n) - 1));
            return &struct {
                pub fn dupHandler(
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
                    s.dup_n_unsafe(dup_n);
                    return N.next(self, opcode, cursor, s, gas);
                }
            }.dupHandler;
        }

        /// Generate a swap handler for SWAP1-SWAP16
        pub fn generateSwapHandler(comptime swap_n: u8) FrameType.OpcodeHandler {
            if (swap_n == 0 or swap_n > 16) @compileError("Only SWAP1 to SWAP16 is supported");
            const swap_base = @backingInt(UnifiedOpcode.SWAP1);
            const opcode: UnifiedOpcode = @fromBackingInt(@intCast(swap_base + @as(u16, swap_n) - 1));
            return &struct {
                pub fn swapHandler(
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
                    s.swap_n_unsafe(swap_n);
                    return N.next(self, opcode, cursor, s, gas);
                }
            }.swapHandler;
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const Opcode = @import("../opcodes/opcode.zig").Opcode;
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only bytecode builder and runner. A test appends pushes and stack opcodes, then
/// checks the resulting stack by running the program as the callee of one call.
const TestProgram = struct {
    code: [8192]u8 = undefined,
    len: usize = 0,

    const gas_limit: u64 = 1_000_000;

    const Outcome = struct {
        success: bool,
        reverted: bool,
        /// Gas charged to the transaction, including the 21000 intrinsic gas.
        gas_used: u64,
        output: []u8,

        fn deinit(self: *Outcome) void {
            testing.allocator.free(self.output);
        }

        /// The `index`-th returned word; word 0 is the item that was on top of the stack.
        fn word(self: *const Outcome, index: usize) !u256 {
            if ((index + 1) * 32 > self.output.len) return error.WordNotReturned;
            return std.mem.readInt(u256, self.output[index * 32 ..][0..32], .big);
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

    fn ops(self: *TestProgram, opcode: Opcode, count: usize) !void {
        for (0..count) |_| try self.op(opcode);
    }

    /// PUSH`width` `value`; `value` must fit in `width` bytes.
    fn pushN(self: *TestProgram, width: u8, value: u256) !void {
        if (width == 0 or width > 32) return error.InvalidPushWidth;
        if (width < 32 and (value >> @intCast(@as(u16, width) * 8)) != 0) return error.ValueTooWide;
        try self.byte(@backingInt(Opcode.PUSH1) + width - 1);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes[32 - width ..]) |b| try self.byte(b);
    }

    /// PUSH32 `value`.
    fn push(self: *TestProgram, value: u256) !void {
        try self.pushN(32, value);
    }

    /// Pushes `count` items with PUSH2: `first`, `first + 1`, ... (the last one on top).
    fn fill(self: *TestProgram, count: usize, first: u16) !void {
        for (0..count) |index| try self.pushN(2, first + index);
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    fn returnTop(self: *TestProgram, count: usize) !void {
        for (0..count) |index| {
            try self.pushN(2, index * 32);
            try self.op(.MSTORE);
        }
        try self.pushN(2, count * 32);
        try self.op(.PUSH0);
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

        var evm = try TestEvm.init(allocator, &db, .{
            .number = 1,
            .timestamp = 1000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = primitives.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = @as([32]u8, @splat(0)),
        }, .{
            .gas_limit = gas_limit,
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
            .gas = gas_limit,
        } });
        defer result.deinit(allocator);
        return .{
            .success = result.success,
            .reverted = result.reverted,
            .gas_used = gas_limit - result.gas_left,
            .output = try allocator.dupe(u8, result.output),
        };
    }

    /// Runs the program and expects an exceptional halt: no success, no revert, all gas used.
    fn expectHalt(self: *const TestProgram) !void {
        var outcome = try self.run();
        defer outcome.deinit();
        try testing.expect(!outcome.success);
        try testing.expect(!outcome.reverted);
        try testing.expectEqual(gas_limit, outcome.gas_used);
    }

    /// Runs the program and expects its top stack items to be `expected`, top first.
    fn expectTop(self: *const TestProgram, expected: []const u256) !void {
        var program = self.*;
        try program.returnTop(expected.len);
        var outcome = try program.run();
        defer outcome.deinit();
        try testing.expect(outcome.success);
        try testing.expectEqual(expected.len * 32, outcome.output.len);
        for (expected, 0..) |value, index| try testing.expectEqual(value, try outcome.word(index));
    }

    /// Expects the program to leave exactly `depth` items: `depth` POPs succeed, one more halts.
    fn expectDepth(self: *const TestProgram, depth: usize) !void {
        var exact = self.*;
        try exact.ops(.POP, depth);
        var outcome = try exact.run();
        defer outcome.deinit();
        try testing.expect(outcome.success);

        var under = exact;
        try under.op(.POP);
        try under.expectHalt();
    }

    /// Expects the program to leave a full stack: one more PUSH0 halts with a stack overflow.
    fn expectFull(self: *const TestProgram) !void {
        var exact = self.*;
        var outcome = try exact.run();
        defer outcome.deinit();
        try testing.expect(outcome.success);

        try exact.op(.PUSH0);
        try exact.expectHalt();
    }
};

test "POP opcode - basic pop" {
    var program = TestProgram{};
    try program.push(0xAA);
    try program.push(42);
    try program.op(.POP);
    try program.expectTop(&.{0xAA});
    try program.expectDepth(1);
}

test "POP opcode - stack underflow" {
    var program = TestProgram{};
    try program.op(.POP);
    try program.expectHalt();
}

test "PUSH0 opcode - push zero" {
    var program = TestProgram{};
    try program.op(.PUSH0);
    try program.expectTop(&.{0});
    try program.expectDepth(1);
}

test "PUSH0 opcode - costs 2 gas" {
    var base = TestProgram{};
    var outcome_base = try base.run();
    defer outcome_base.deinit();
    var program = TestProgram{};
    try program.op(.PUSH0);
    var outcome = try program.run();
    defer outcome.deinit();
    try testing.expect(outcome_base.success and outcome.success);
    try testing.expectEqual(@as(u64, 2), outcome.gas_used - outcome_base.gas_used);
}

test "DUP1 opcode - duplicate top" {
    var program = TestProgram{};
    try program.push(42);
    try program.op(.DUP1);
    try program.expectTop(&.{ 42, 42 });
    try program.expectDepth(2);
}

test "DUP16 opcode - duplicate 16th item" {
    var program = TestProgram{};
    try program.fill(16, 1);
    try program.op(.DUP16);
    try program.expectTop(&.{ 1, 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1 });
    try program.expectDepth(17);
}

test "SWAP1 opcode - swap top two" {
    var program = TestProgram{};
    try program.push(1);
    try program.push(2);
    try program.op(.SWAP1);
    try program.expectTop(&.{ 1, 2 });
}

test "SWAP16 opcode - swap with 16th item" {
    var program = TestProgram{};
    try program.fill(17, 1);
    try program.op(.SWAP16);
    // The top (17) and the 17th item (1) trade places; the 15 items between keep theirs.
    try program.expectTop(&.{ 1, 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 17 });
}

test "PUSH handler - inline metadata" {
    var program = TestProgram{};
    try program.pushN(1, 42);
    try program.expectTop(&.{42});
}

test "PUSH handler - pointer metadata" {
    var program = TestProgram{};
    try program.push(std.math.maxInt(u256));
    try program.expectTop(&.{std.math.maxInt(u256)});
}

test "POP opcode - multiple pops" {
    var program = TestProgram{};
    try program.fill(10, 1);
    try program.ops(.POP, 5);
    try program.expectTop(&.{ 5, 4, 3, 2, 1 });
    try program.expectDepth(5);
}

test "POP opcode - pop all elements" {
    var program = TestProgram{};
    try program.fill(100, 0);
    try program.ops(.POP, 100);
    try program.expectDepth(0);
}

test "PUSH0 opcode - multiple push0s" {
    var program = TestProgram{};
    try program.ops(.PUSH0, 10);
    try program.expectTop(&(@as([10]u256, @splat(0))));
    try program.expectDepth(10);
}

test "DUP opcodes - all DUP1 to DUP16" {
    inline for (1..17) |dup_n| {
        var program = TestProgram{};
        // Push 10, 20, ..., dup_n * 10: the deepest item, 10, is the one DUPn copies.
        for (1..dup_n + 1) |index| try program.pushN(2, index * 10);
        try program.op(@fromBackingInt(@backingInt(Opcode.DUP1) + dup_n - 1));
        var expected: [dup_n + 1]u256 = undefined;
        expected[0] = 10;
        for (0..dup_n) |index| expected[index + 1] = (dup_n - index) * 10;
        try program.expectTop(&expected);
    }
}

test "SWAP opcodes - all SWAP1 to SWAP16" {
    inline for (1..17) |swap_n| {
        var program = TestProgram{};
        // Push 0, 1, ..., swap_n: SWAPn trades the top (swap_n) with the deepest item (0).
        for (0..swap_n + 1) |index| try program.pushN(2, index);
        try program.op(@fromBackingInt(@backingInt(Opcode.SWAP1) + swap_n - 1));
        var expected: [swap_n + 1]u256 = undefined;
        for (0..swap_n + 1) |index| expected[index] = swap_n - index;
        expected[0] = 0;
        expected[swap_n] = swap_n;
        try program.expectTop(&expected);
    }
}

test "Stack operations - complex sequence" {
    var program = TestProgram{};
    try program.push(10);
    try program.push(20);
    try program.push(30);
    try program.op(.DUP2); // [20, 30, 20, 10] top first
    try program.op(.SWAP1); // [30, 20, 20, 10]
    try program.op(.POP); // [20, 20, 10]
    try program.op(.PUSH0); // [0, 20, 20, 10]
    try program.expectTop(&.{ 0, 20, 20, 10 });
    try program.expectDepth(4);
}

test "PUSH handlers - all sizes inline" {
    inline for (1..9) |push_n| {
        var program = TestProgram{};
        const value: u256 = (@as(u256, 1) << (push_n * 8)) - 1; // Max value for n bytes
        try program.pushN(push_n, value);
        try program.expectTop(&.{value});
    }
}

test "PUSH handlers - all sizes pointer" {
    inline for (9..33) |push_n| {
        var program = TestProgram{};
        // push_n * 0x0102...10, keeping only the push_n bytes the immediate can hold.
        const wide = @as(u256, push_n) * 0x0102030405060708090A0B0C0D0E0F10;
        const mask: u256 = if (push_n == 32) std.math.maxInt(u256) else (@as(u256, 1) << (push_n * 8)) - 1;
        const value = wide & mask;
        try program.pushN(push_n, value);
        try program.expectTop(&.{value});
    }
}

test "PUSH handlers - every width pushes its full immediate" {
    inline for (1..33) |push_n| {
        var program = TestProgram{};
        // Immediate bytes 0x81, 0x82, ...: a set top bit in every byte catches truncation.
        var value: u256 = 0;
        for (0..push_n) |index| value = (value << 8) | (0x81 + index);
        try program.pushN(push_n, value);
        try program.push(0xFEED);
        try program.op(.POP);
        try program.expectTop(&.{value});
    }
}

test "Stack operations - maximum depth" {
    var program = TestProgram{};
    try program.fill(1024, 0);
    try program.op(.POP);
    try program.op(.PUSH0);
    try program.expectFull();
    try program.expectDepth(1024);
}

test "DUP and SWAP - pattern verification" {
    var program = TestProgram{};
    for (1..9) |index| try program.pushN(1, index * 11); // 11, 22, ..., 88 (88 on top)
    try program.op(.DUP4); // copies 55: [55, 88, 77, 66, 55, 44, 33, 22, 11]
    try program.op(.SWAP3); // top <-> 4th: [66, 88, 77, 55, 55, 44, 33, 22, 11]
    try program.expectTop(&.{ 66, 88, 77, 55, 55, 44, 33, 22, 11 });
}

test "Stack operations - preservation test" {
    const values = [_]u256{ 0xDEADBEEF, 0xCAFEBABE, 0x12345678, 0x9ABCDEF0, 0xFEEDFACE };
    var program = TestProgram{};
    for (values) |value| try program.push(value);
    try program.op(.DUP5);
    try program.expectTop(&.{ values[0], values[4], values[3], values[2], values[1], values[0] });
    try program.expectDepth(6);
}

test "SWAP operations - circular swaps" {
    var program = TestProgram{};
    try program.push(100);
    try program.push(200);
    try program.push(300);
    try program.push(400);
    try program.op(.SWAP3);
    try program.op(.SWAP3);
    try program.expectTop(&.{ 400, 300, 200, 100 });
}

test "PUSH0 opcode - edge case" {
    var program = TestProgram{};
    try program.fill(1023, 1);
    try program.op(.PUSH0);
    try program.expectFull();
    // SWAP1 POP drops the item under the top so the result can be returned.
    try program.op(.SWAP1);
    try program.op(.POP);
    try program.expectTop(&.{ 0, 1022 });
}

test "DUP operations - boundary conditions" {
    var program = TestProgram{};
    for (1..17) |index| try program.pushN(2, index * 100);
    try program.op(.DUP16);
    try program.expectTop(&.{ 100, 1600 });
    try program.expectDepth(17);
}

test "SWAP operations - identity swaps" {
    var program = TestProgram{};
    for ([_]u256{ 10, 20, 30, 40, 50 }) |value| try program.push(value);
    try program.op(.SWAP1);
    try program.op(.SWAP1);
    try program.expectTop(&.{ 50, 40, 30, 20, 10 });
    try program.expectDepth(5);
}

test "PUSH handlers - edge values" {
    const cases = [_]struct { push_n: u8, value: u256 }{
        .{ .push_n = 1, .value = 0 },
        .{ .push_n = 1, .value = 0xFF },
        .{ .push_n = 2, .value = 0xFFFF },
        .{ .push_n = 4, .value = 0xFFFFFFFF },
        .{ .push_n = 8, .value = 0xFFFFFFFFFFFFFFFF },
        .{ .push_n = 16, .value = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF },
        .{ .push_n = 32, .value = std.math.maxInt(u256) },
    };
    var program = TestProgram{};
    for (cases) |case| try program.pushN(case.push_n, case.value);
    var expected: [cases.len]u256 = undefined;
    for (cases, 0..) |case, index| expected[cases.len - 1 - index] = case.value;
    try program.expectTop(&expected);
}

test "Stack operations - stress test with alternating operations" {
    // Cycles PUSH1 i, DUP1, SWAP1, POP for 100 steps; DUP1, SWAP1 and POP run only when
    // the stack holds enough items. A model of the same steps gives the expected stack.
    var program = TestProgram{};
    var model: [128]u256 = undefined;
    var depth: usize = 0;
    for (0..100) |step| {
        switch (step % 4) {
            0 => {
                try program.pushN(1, step);
                model[depth] = step;
                depth += 1;
            },
            1 => if (depth > 0) {
                try program.op(.DUP1);
                model[depth] = model[depth - 1];
                depth += 1;
            },
            2 => if (depth >= 2) {
                try program.op(.SWAP1);
                std.mem.swap(u256, &model[depth - 1], &model[depth - 2]);
            },
            else => if (depth > 0) {
                try program.op(.POP);
                depth -= 1;
            },
        }
    }
    try testing.expectEqual(@as(usize, 25), depth);
    var expected: [25]u256 = undefined;
    for (0..depth) |index| expected[index] = model[depth - 1 - index];
    try program.expectTop(&expected);
    try program.expectDepth(25);
}

test "DUP operations - maximum stack utilization" {
    var program = TestProgram{};
    try program.fill(1023, 0);
    try program.op(.DUP1);
    try program.expectFull();
    try program.op(.SWAP1);
    try program.op(.POP);
    try program.expectTop(&.{ 1022, 1021 });
}

test "SWAP operations - adjacent element preservation" {
    var program = TestProgram{};
    for ([_]u256{ 0x1111, 0x2222, 0x3333, 0x4444, 0x5555, 0x6666, 0x7777, 0x8888 }) |value| {
        try program.push(value);
    }
    try program.op(.SWAP4);
    try program.expectTop(&.{ 0x4444, 0x7777, 0x6666, 0x5555, 0x8888, 0x3333, 0x2222, 0x1111 });
}

test "PUSH handlers - inline vs pointer threshold" {
    var program = TestProgram{};
    try program.pushN(8, 0xFFFFFFFFFFFFFFFF);
    try program.pushN(9, 0xFFFFFFFFFFFFFFFFFF);
    try program.expectTop(&.{ 0xFFFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF });
}

// ====== STACK OVERFLOW/UNDERFLOW VALIDATION TESTS ======

test "PUSH0 - stack overflow at boundary (1023 -> 1024)" {
    var program = TestProgram{};
    try program.fill(1023, 0);
    try program.op(.PUSH0);
    try program.expectFull();
    try program.expectDepth(1024);
}

test "PUSH0 - stack overflow at maximum (1024 items)" {
    var program = TestProgram{};
    try program.ops(.PUSH0, 1024);
    try program.op(.PUSH0);
    try program.expectHalt();
}

test "PUSH1 - stack overflow at boundary" {
    var program = TestProgram{};
    try program.fill(1023, 0);
    try program.pushN(1, 42);
    try program.expectFull();

    var over = program;
    try over.pushN(1, 42);
    try over.expectHalt();

    try program.op(.SWAP1);
    try program.op(.POP);
    try program.expectTop(&.{42});
}

test "PUSH2-PUSH32 - boundary tests for all sizes" {
    inline for (2..33) |push_n| {
        const wide = @as(u256, push_n) * 0x1111111111111111;
        const mask: u256 = if (push_n == 32) std.math.maxInt(u256) else (@as(u256, 1) << (push_n * 8)) - 1;
        const value = wide & mask;

        var program = TestProgram{};
        try program.ops(.PUSH0, 1023);
        try program.pushN(push_n, value);
        var over = program;
        try over.pushN(push_n, value);
        try over.expectHalt();

        try program.op(.SWAP1);
        try program.op(.POP);
        try program.expectTop(&.{value});
    }
}

test "DUP1 - stack overflow at boundary (1023 -> 1024)" {
    var program = TestProgram{};
    try program.fill(1023, 1);
    try program.op(.DUP1);
    try program.expectFull();
    try program.op(.SWAP1);
    try program.op(.POP);
    try program.expectTop(&.{ 1023, 1022 });
}

test "DUP2-DUP16 - stack overflow at boundary for all" {
    inline for (2..17) |dup_n| {
        const dup: Opcode = @fromBackingInt(@backingInt(Opcode.DUP1) + dup_n - 1);
        var program = TestProgram{};
        // Items 1..1023 with 1023 on top: the dup_n-th item from the top is 1024 - dup_n.
        try program.fill(1023, 1);
        try program.op(dup);
        var over = program;
        try over.op(dup);
        try over.expectHalt();

        try program.op(.SWAP1);
        try program.op(.POP);
        try program.expectTop(&.{1024 - dup_n});
    }
}

test "DUP operations - underflow validation" {
    inline for (1..17) |dup_n| {
        var program = TestProgram{};
        try program.fill(dup_n - 1, 1);
        try program.op(@fromBackingInt(@backingInt(Opcode.DUP1) + dup_n - 1));
        try program.expectHalt();
    }
}

test "SWAP operations - underflow validation" {
    inline for (1..17) |swap_n| {
        var program = TestProgram{};
        try program.fill(swap_n, 1);
        try program.op(@fromBackingInt(@backingInt(Opcode.SWAP1) + swap_n - 1));
        try program.expectHalt();
    }
}

test "POP - underflow on empty stack" {
    var program = TestProgram{};
    try program.op(.PUSH0);
    try program.op(.POP);
    try program.expectDepth(0);
    try program.op(.POP);
    try program.expectHalt();
}

test "POP - multiple pops until underflow" {
    var program = TestProgram{};
    try program.fill(5, 1);
    try program.ops(.POP, 5);
    try program.expectDepth(0);
    try program.op(.POP);
    try program.expectHalt();
}

test "Stack operations - maximum capacity stress test" {
    var program = TestProgram{};
    try program.fill(1024, 0);
    try program.op(.POP);
    try program.op(.PUSH0);
    try program.expectFull();
    try program.op(.POP);
    try program.op(.DUP1);
    try program.expectFull();
    try program.op(.SWAP1);
    try program.op(.POP);
    try program.expectTop(&.{ 1022, 1021 });
}

test "PUSH operations - all sizes at exact boundary" {
    var program = TestProgram{};
    try program.ops(.PUSH0, 1023);
    try program.op(.PUSH0);
    try program.expectFull();
    try program.op(.POP);
    try program.pushN(1, 1);
    try program.expectFull();
    try program.op(.POP);
    try program.pushN(16, 0xFFFFFFFFFFFFFFFF);
    try program.expectFull();
    try program.op(.POP);
    try program.push(std.math.maxInt(u256));
    try program.expectFull();
    try program.op(.SWAP1);
    try program.op(.POP);
    try program.expectTop(&.{std.math.maxInt(u256)});
}

test "DUP16 - exact underflow boundary" {
    var short = TestProgram{};
    try short.fill(15, 1);
    try short.op(.DUP16);
    try short.expectHalt();

    var program = TestProgram{};
    try program.fill(15, 1);
    try program.pushN(1, 100);
    try program.op(.DUP16);
    try program.expectTop(&.{ 1, 100 });
    try program.expectDepth(17);
}

test "Stack operations - alternating overflow boundary" {
    var program = TestProgram{};
    try program.fill(1022, 0);
    try program.op(.PUSH0);
    try program.expectDepth(1023);
    try program.op(.DUP1);
    try program.expectFull();
    try program.op(.POP);
    try program.expectDepth(1023);
    try program.op(.PUSH0);
    try program.expectFull();
}

test "SWAP operations - do not affect stack size" {
    var program = TestProgram{};
    try program.fill(1024, 0);
    try program.op(.SWAP1);
    try program.expectFull();
    try program.op(.SWAP16);
    try program.expectFull();
    // Items 0..1023 with 1023 on top. SWAP1 then SWAP16 leave 1007 on top and 1022 in the
    // 17th slot; SWAP1 POP then drops 1023, so the 1022 moves up to the 16th slot.
    try program.op(.SWAP1);
    try program.op(.POP);
    try program.expectTop(&.{
        1007, 1021, 1020, 1019, 1018, 1017, 1016, 1015,
        1014, 1013, 1012, 1011, 1010, 1009, 1008, 1022,
    });
}

test "Stack validation - comprehensive boundary verification" {
    var program = TestProgram{};
    try program.ops(.PUSH0, 1024);
    try program.expectFull();
    try program.ops(.POP, 1024);
    try program.expectDepth(0);
    try program.fill(1023, 1);
    try program.op(.PUSH0);
    try program.expectFull();
    try program.op(.POP);
    try program.op(.DUP1);
    try program.expectFull();
    try program.op(.SWAP1);
    try program.op(.POP);
    try program.expectTop(&.{ 1023, 1022 });
}
