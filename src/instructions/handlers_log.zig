//! Event logging opcode handlers (LOG0..LOG4).
const std = @import("std");
const verified_ops = @import("../core/verified_ops.zig");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const primitives = @import("voltaire");
const Address = primitives.Address;
const GasConstants = primitives.GasConstants;
const Log = @import("../frame/call_result.zig").Log;
const Opcode = @import("../opcodes/opcode_data.zig").Opcode;

/// Log opcode handlers for the EVM stack frame.
/// These handle event emission (LOG0-LOG4).
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const dispatch_next = @import("dispatch_next.zig");
        const handler_abi = @import("../preprocessor/handler_abi.zig");

        /// Memory never grows past this many bytes: the frame's configured memory limit,
        /// capped at what the 32-bit offsets of the memory API can address.
        const MEMORY_LIMIT: u64 = @min(FrameType.Memory.MEMORY_LIMIT, std.math.maxInt(u32));

        /// Generate a log handler for LOG0-LOG4
        pub fn generateLogHandler(comptime topic_count: u8) FrameType.OpcodeHandler {
            if (topic_count > 4) @compileError("Only LOG0 to LOG4 is supported");
            const N = handler_abi.Native(FrameType);
            const unified_opcode: FrameType.Dispatch.UnifiedOpcode = comptime switch (topic_count) {
                0 => .LOG0,
                1 => .LOG1,
                2 => .LOG2,
                3 => .LOG3,
                4 => .LOG4,
                else => @compileError("Only LOG0 to LOG4 is supported"),
            };
            const general_handler = handler_abi.wrap(FrameType, struct {
                pub fn logHandler(
                    self: *FrameType,
                    cursor: [*]const Dispatch.Item,
                ) Error![*]const FrameType.Dispatch.Item {
                    const dispatch = Dispatch{ .cursor = cursor };
                    self.beforeInstruction(unified_opcode, cursor);

                    // EIP-214: WriteProtection is handled by host interface for static calls

                    // LOG0 requires 2 items, LOG1 requires 3, LOG2 requires 4, LOG3 requires 5, LOG4 requires 6
                    {
                        (&self.getEvm().tracer).assert(
                            self.stack.size() >= 2 + topic_count,
                            "LOG requires sufficient stack items",
                        );
                    }

                    // Pop offset and length first (they're on top of stack)
                    const offset = self.stack.pop_unsafe();
                    const length = self.stack.pop_unsafe();

                    // Pop topics in order (topic1 is deepest, topicN is shallowest)
                    var topics: [4]WordType = @as([4]WordType, @splat(0));
                    for (0..topic_count) |j| {
                        topics[j] = self.stack.pop_unsafe();
                    }

                    // A log without data touches no memory, so its offset is never
                    // inspected. A log with data must fit in addressable memory: a region
                    // past the frame's memory limit can never be paid for. Bounding both
                    // operands first keeps their sum from wrapping.
                    var offset_usize: usize = 0;
                    var length_usize: usize = 0;
                    var memory_expansion_cost: u64 = 0;
                    if (length != 0) {
                        if (offset > MEMORY_LIMIT or length > MEMORY_LIMIT) {
                            self.afterComplete(unified_opcode);
                            return Error.OutOfBounds;
                        }
                        offset_usize = @intCast(offset);
                        length_usize = @intCast(length);
                        const end_offset = @as(u64, offset_usize) + @as(u64, length_usize);
                        if (end_offset > MEMORY_LIMIT) {
                            self.afterComplete(unified_opcode);
                            return Error.OutOfBounds;
                        }
                        memory_expansion_cost = self.memory.get_expansion_cost(@as(u32, @intCast(end_offset)));
                    }

                    // Dynamic gas cost: data gas + memory expansion. The comparison is made
                    // in u64 before the subtraction, so the cost can neither wrap nor trap.
                    const data_gas_cost = @as(u64, length_usize) *| GasConstants.LogDataGas;
                    const total_dynamic_gas = verified_ops.saturatingGasSum(data_gas_cost, memory_expansion_cost);
                    if (!self.chargeDynamicGas(total_dynamic_gas)) {
                        self.afterComplete(unified_opcode);
                        return Error.OutOfGas;
                    }

                    // EIP-214: LOG is forbidden in a static context and must fail the call
                    // (emit_log silently drops the log, so the check must live here). Matches
                    // execution-specs (log.py): charge gas first, then raise on static.
                    if (self.getEvm().is_static_context()) {
                        self.afterComplete(unified_opcode);
                        return Error.WriteProtection;
                    }

                    // Ensure memory capacity
                    if (length_usize > 0) {
                        const memory_end = offset_usize + length_usize;
                        if (memory_end > std.math.maxInt(u32)) {
                            self.afterComplete(unified_opcode);
                            return Error.OutOfBounds;
                        }
                        const call_alloc = self.getEvm().getCallArenaAllocator();
                        self.memory.ensure_capacity(call_alloc, @as(u32, @intCast(memory_end))) catch |err| {
                            self.afterComplete(unified_opcode);
                            return FrameType.memoryHalt(err);
                        };
                    }

                    // Get data from memory
                    const data = if (length_usize > 0) blk: {
                        const off_u32: u32 = @intCast(offset_usize);
                        const len_u32: u32 = @intCast(length_usize);
                        break :blk self.memory.get_slice(off_u32, len_u32) catch {
                            self.afterComplete(unified_opcode);
                            return Error.OutOfBounds;
                        };
                    } else &[_]u8{};

                    // `emit_log` copies the topics and data into the call arena and
                    // records an allocation failure in `host_failure`: the host ran out
                    // of memory, so the failure must not decide the transaction.
                    var topic_words: [4]u256 = @as([4]u256, @splat(0));
                    for (0..topic_count) |j| {
                        topic_words[j] = @as(u256, topics[j]);
                    }
                    self.getEvm().emit_log(self.contract_address, topic_words[0..topic_count], data) catch {
                        self.afterComplete(unified_opcode);
                        return Error.AllocationError;
                    };

                    const op = dispatch.getOpData(unified_opcode);
                    self.afterInstruction(unified_opcode, op.next_handler, op.next_cursor.cursor);
                    return op.next_cursor.cursor;
                }
            }.logHandler);

            return &struct {
                fn nativeLog(
                    self: *FrameType,
                    cursor: [*]const Dispatch.Item,
                    sp: [*]WordType,
                    gas: FrameType.GasType,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
                    if (comptime @bitSizeOf(WordType) == 256 and FrameType.Memory.is_flat) {
                        const evm = self.getEvm();
                        if (!evm.is_static_context()) {
                            const length = sp[1];
                            const len_limbs = handler_abi.toLimbs(WordType, length);
                            const empty = length == 0;
                            const in_bounds = empty or
                                ((t1 | t2 | t3 | (t0 >> 32) | len_limbs[1] | len_limbs[2] | len_limbs[3] | (len_limbs[0] >> 32)) == 0 and
                                    t0 + len_limbs[0] <= @as(u64, self.memory.flat.len));
                            if (in_bounds) {
                                @branchHint(.likely);
                                const len_usize: usize = if (empty) 0 else @intCast(len_limbs[0]);
                                const data_gas: u64 = @as(u64, len_usize) * GasConstants.LogDataGas;
                                const gas_after = if (comptime FrameType.gas_checks_disabled)
                                    gas
                                else
                                    verified_ops.chargeGasChecked(FrameType.GasType, gas, data_gas) orelse {
                                        @branchHint(.cold);
                                        return @call(
                                            handler_abi.tail_mod,
                                            N.outlined(general_handler),
                                            .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                                        );
                                    };
                                var s = N.StackView.init(sp, t0, t1, t2, t3);
                                N.before(self, unified_opcode, cursor, s, gas);
                                const off_usize: usize = if (empty) 0 else @intCast(t0);
                                const topics_slice: []const u256 = if (comptime topic_count == 0) &.{} else sp[2 .. 2 + topic_count];
                                const data: []const u8 = if (empty) &.{} else self.memory.flat.data[off_usize .. off_usize + len_usize];
                                evm.emit_log_unchecked(self.contract_address, topics_slice, data) catch {
                                    @branchHint(.cold);
                                    s.sp = sp + (2 + topic_count);
                                    s.tos = s.sp[0];
                                    return N.exit(self, unified_opcode, s, gas_after, .allocation_error);
                                };
                                s.sp = sp + (2 + topic_count);
                                s.tos = s.sp[0];
                                return N.next(self, unified_opcode, cursor, s, gas_after);
                            }
                        }
                    }
                    return @call(
                        handler_abi.tail_mod,
                        N.outlined(general_handler),
                        .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                    );
                }
            }.nativeLog;
        }

        /// LOG0 opcode (0xA0) - Emit log with no topics
        pub const log0: FrameType.OpcodeHandler = generateLogHandler(0);

        /// LOG1 opcode (0xA1) - Emit log with one topic
        pub const log1: FrameType.OpcodeHandler = generateLogHandler(1);

        /// LOG2 opcode (0xA2) - Emit log with two topics
        pub const log2: FrameType.OpcodeHandler = generateLogHandler(2);

        /// LOG3 opcode (0xA3) - Emit log with three topics
        pub const log3: FrameType.OpcodeHandler = generateLogHandler(3);

        /// LOG4 opcode (0xA4) - Emit log with four topics
        pub const log4: FrameType.OpcodeHandler = generateLogHandler(4);
    };
}

// ====== TESTS ======

const testing = std.testing;
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });

/// Test-only address from its numeric value.
fn testAddress(value: u160) Address {
    var bytes: [20]u8 = undefined;
    std.mem.writeInt(u160, &bytes, value, .big);
    return .{ .bytes = bytes };
}

const origin_value: u160 = 0xA11CE;
const contract_value: u160 = 0xC0DE;
const entry_value: u160 = 0xCA11;

/// Test-only bytecode builder.
const TestProgram = struct {
    code: [8192]u8 = undefined,
    len: usize = 0,

    fn byte(self: *TestProgram, value: u8) !void {
        if (self.len == self.code.len) return error.ProgramTooLong;
        self.code[self.len] = value;
        self.len += 1;
    }

    fn op(self: *TestProgram, opcode: Opcode) !void {
        try self.byte(@backingInt(opcode));
    }

    /// Pushes `value` with the shortest PUSH (PUSH0 for zero).
    fn push(self: *TestProgram, value: u256) !void {
        const width: usize = (256 - @as(usize, @clz(value)) + 7) / 8;
        try self.byte(@intCast(0x5f + width));
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes[32 - width ..]) |b| try self.byte(b);
    }

    /// PUSH32 `value`: the same gas and code size whatever the value.
    fn push32(self: *TestProgram, value: u256) !void {
        try self.op(.PUSH32);
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        for (bytes) |b| try self.byte(b);
    }

    /// Writes `data` to memory at `offset`: whole words with MSTORE, the tail with MSTORE8.
    fn store(self: *TestProgram, offset: u32, data: []const u8) !void {
        var index: usize = 0;
        while (index + 32 <= data.len) : (index += 32) {
            try self.push(std.mem.readInt(u256, data[index..][0..32], .big));
            try self.push(offset + index);
            try self.op(.MSTORE);
        }
        while (index < data.len) : (index += 1) {
            try self.push(data[index]);
            try self.push(offset + index);
            try self.op(.MSTORE8);
        }
    }

    /// LOGn of memory `[offset, offset + length)` with `topics[0]` as the first topic.
    fn log(self: *TestProgram, topics: []const u256, offset: u256, length: u256) !void {
        if (topics.len > 4) return error.TooManyTopics;
        var index = topics.len;
        while (index > 0) : (index -= 1) try self.push(topics[index - 1]);
        try self.push(length);
        try self.push(offset);
        try self.byte(@intCast(0xa0 + topics.len));
    }

    /// Returns the top stack item as a 32-byte word.
    fn returnTop(self: *TestProgram) !void {
        try self.push(0);
        try self.op(.MSTORE);
        try self.push(32);
        try self.push(0);
        try self.op(.RETURN);
    }

    fn slice(self: *const TestProgram) []const u8 {
        return self.code[0..self.len];
    }
};

const Setup = struct {
    code: []const u8,
    /// Address the code runs at.
    address: Address = testAddress(contract_value),
    /// Run the code through an entry contract that STATICCALLs it and returns the
    /// call's success flag.
    static: bool = false,
    gas: u64 = 1_000_000,
};

/// Runs `setup.code` as the callee of one transaction. The caller owns the result.
fn run(setup: Setup) !TestEvm.CallResult {
    const allocator = testing.allocator;
    var db = TestEvm.Db.init(allocator);
    defer db.deinit();

    const storage_root: [32]u8 = @splat(0);
    const code_hash = try db.set_code(setup.code);
    try db.set_account(setup.address.bytes, .{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = storage_root,
    });

    var to = setup.address;
    if (setup.static) {
        var entry = TestProgram{};
        for (0..4) |_| try entry.push(0);
        try entry.push(std.mem.readInt(u160, &setup.address.bytes, .big));
        try entry.op(.GAS);
        try entry.op(.STATICCALL);
        try entry.returnTop();
        const entry_hash = try db.set_code(entry.slice());
        to = testAddress(entry_value);
        try db.set_account(to.bytes, .{
            .balance = 0,
            .nonce = 0,
            .code_hash = entry_hash,
            .storage_root = storage_root,
        });
    }

    const origin = testAddress(origin_value);
    var evm = try TestEvm.init(allocator, &db, .{
        .number = 1,
        .timestamp = 1000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    }, .{
        .gas_limit = setup.gas,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    }, 0, origin);
    defer evm.deinit();

    return evm.call(.{ .call = .{
        .caller = origin,
        .to = to,
        .value = 0,
        .input = &.{},
        .gas = setup.gas,
    } });
}

/// Gas the transaction used, including the 21000 intrinsic gas.
fn gasUsed(code: []const u8) !u64 {
    var result = try run(.{ .code = code });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    return 1_000_000 - result.gas_left;
}

/// Asserts `result` is an exceptional halt: no success, no REVERT, all gas spent, no logs.
fn expectHalt(result: *const TestEvm.CallResult) !void {
    try testing.expect(!result.success);
    try testing.expect(!result.reverted);
    try testing.expectEqual(@as(u64, 0), result.gas_left);
    try testing.expectEqual(@as(usize, 0), result.logs.len);
}

test "LOG0 opcode - empty data" {
    var program = TestProgram{};
    try program.log(&.{}, 0, 0);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u8, &testAddress(contract_value).bytes, &result.logs[0].address.bytes);
    try testing.expectEqual(@as(usize, 0), result.logs[0].topics.len);
    try testing.expectEqual(@as(usize, 0), result.logs[0].data.len);
}

test "LOG0 opcode - with data" {
    const data = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    var program = TestProgram{};
    try program.store(0, &data);
    try program.log(&.{}, 0, 4);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u8, &testAddress(contract_value).bytes, &result.logs[0].address.bytes);
    try testing.expectEqual(@as(usize, 0), result.logs[0].topics.len);
    try testing.expectEqualSlices(u8, &data, result.logs[0].data);
}

test "LOG1 opcode - with topic" {
    const data = [_]u8{ 0x11, 0x22 };
    var program = TestProgram{};
    try program.store(0, &data);
    try program.log(&.{0x1234}, 0, 2);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u256, &.{0x1234}, result.logs[0].topics);
    try testing.expectEqualSlices(u8, &data, result.logs[0].data);
}

test "LOG2 opcode - with two topics" {
    var program = TestProgram{};
    try program.log(&.{ 0xAAAA, 0xBBBB }, 0, 0);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u256, &.{ 0xAAAA, 0xBBBB }, result.logs[0].topics);
    try testing.expectEqual(@as(usize, 0), result.logs[0].data.len);
}

test "LOG3 opcode - with three topics" {
    var program = TestProgram{};
    try program.log(&.{ 0x1111, 0x2222, 0x3333 }, 0, 0);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u256, &.{ 0x1111, 0x2222, 0x3333 }, result.logs[0].topics);
}

test "LOG4 opcode - with four topics" {
    var program = TestProgram{};
    try program.log(&.{ 0xAAAA, 0xBBBB, 0xCCCC, 0xDDDD }, 0, 0);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u256, &.{ 0xAAAA, 0xBBBB, 0xCCCC, 0xDDDD }, result.logs[0].topics);
}

test "LOG opcodes - static context error" {
    var program = TestProgram{};
    try program.log(&.{}, 0, 0);
    var result = try run(.{ .code = program.slice(), .static = true });
    defer result.deinit(testing.allocator);
    // The entry contract survives and reports that its STATICCALL failed.
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 32), result.output.len);
    try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, result.output[0..32], .big));
    try testing.expectEqual(@as(usize, 0), result.logs.len);
}

test "LOG opcodes - out of bounds" {
    var program = TestProgram{};
    try program.log(&.{}, std.math.maxInt(u256), 10);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try expectHalt(&result);
}

test "LOG opcodes - large data" {
    var data: [256]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast(i & 0xFF);
    var program = TestProgram{};
    try program.store(0, &data);
    try program.log(&.{0x12345678}, 0, 256);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u256, &.{0x12345678}, result.logs[0].topics);
    try testing.expectEqualSlices(u8, &data, result.logs[0].data);
}

test "LOG opcodes - boundary value topics" {
    var program = TestProgram{};
    try program.log(&.{ 0, std.math.maxInt(u256) }, 0, 0);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u256, &.{ 0, std.math.maxInt(u256) }, result.logs[0].topics);
}

test "LOG opcodes - all topics patterns" {
    const topics = [_]u256{
        0xFF,
        0x8000000000000000,
        (@as(u256, 1) << 128) - 1,
        std.math.maxInt(u256) - 1,
    };
    var program = TestProgram{};
    try program.log(&topics, 0, 0);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u256, &topics, result.logs[0].topics);
}

test "LOG opcodes - memory boundary access" {
    var program = TestProgram{};
    try program.store(31, &.{ 0xAA, 0xBB, 0xCC });
    try program.log(&.{}, 31, 3);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC }, result.logs[0].data);
}

test "LOG opcodes - zero length edge cases" {
    // A log without data reads no memory: any offset is accepted and costs the same gas.
    const offsets = [_]u256{ 0, 100, std.math.maxInt(u32), std.math.maxInt(u64), std.math.maxInt(u256) };
    var expected_gas: ?u64 = null;
    for (offsets) |offset| {
        var program = TestProgram{};
        try program.push32(0);
        try program.push32(offset);
        try program.op(.LOG0);
        var result = try run(.{ .code = program.slice() });
        defer result.deinit(testing.allocator);
        try testing.expect(result.success);
        try testing.expectEqual(@as(usize, 1), result.logs.len);
        try testing.expectEqual(@as(usize, 0), result.logs[0].data.len);
        const gas = 1_000_000 - result.gas_left;
        if (expected_gas) |gas_first| try testing.expectEqual(gas_first, gas);
        expected_gas = gas;
    }
}

test "LOG opcodes - maximum data sizes" {
    const sizes = [_]usize{ 1, 31, 32, 33, 64, 1024, 4096 };
    var data: [4096]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast((i * 17) & 0xFF);
    var program = TestProgram{};
    try program.store(0, &data);
    for (sizes) |size| try program.log(&.{}, 0, size);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(sizes.len, result.logs.len);
    for (sizes, result.logs) |size, entry| {
        try testing.expectEqualSlices(u8, data[0..size], entry.data);
    }
}

test "LOG opcodes - stack underflow protection" {
    // LOGn needs n + 2 stack items; one fewer is an exceptional halt.
    const cases = [_]struct { items: usize, opcode: Opcode }{
        .{ .items = 0, .opcode = .LOG0 },
        .{ .items = 1, .opcode = .LOG0 },
        .{ .items = 2, .opcode = .LOG1 },
        .{ .items = 5, .opcode = .LOG4 },
    };
    for (cases) |case| {
        var program = TestProgram{};
        for (0..case.items) |_| try program.push(0);
        try program.op(case.opcode);
        var result = try run(.{ .code = program.slice() });
        defer result.deinit(testing.allocator);
        try expectHalt(&result);
    }
}

test "LOG opcodes - memory expansion" {
    var program = TestProgram{};
    try program.log(&.{}, 1000, 100);
    try program.op(.MSIZE);
    try program.returnTop();
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u8, &(@as([100]u8, @splat(0))), result.logs[0].data);
    // Memory grows to the word boundary past byte 1100.
    try testing.expectEqual(@as(u256, 1120), std.mem.readInt(u256, result.output[0..32], .big));

    // 8 gas per data byte plus the expansion to 35 words (3 * 35 + 35 * 35 / 512).
    var with_data = TestProgram{};
    try with_data.push32(100);
    try with_data.push32(1000);
    try with_data.op(.LOG0);
    var without_data = TestProgram{};
    try without_data.push32(0);
    try without_data.push32(0);
    try without_data.op(.LOG0);
    const gas_with = try gasUsed(with_data.slice());
    const gas_without = try gasUsed(without_data.slice());
    try testing.expectEqual(@as(u64, 800 + 107), gas_with - gas_without);
}

test "LOG opcodes - multiple logs in sequence" {
    var program = TestProgram{};
    try program.store(0, &.{ 0x11, 0x11 });
    try program.store(10, &.{ 0x22, 0x22 });
    try program.store(20, &.{ 0x33, 0x33 });
    try program.log(&.{}, 0, 2);
    try program.log(&.{0xAA}, 10, 2);
    try program.log(&.{ 0xBB, 0xCC }, 20, 2);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 3), result.logs.len);
    try testing.expectEqual(@as(usize, 0), result.logs[0].topics.len);
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x11 }, result.logs[0].data);
    try testing.expectEqualSlices(u256, &.{0xAA}, result.logs[1].topics);
    try testing.expectEqualSlices(u8, &.{ 0x22, 0x22 }, result.logs[1].data);
    try testing.expectEqualSlices(u256, &.{ 0xBB, 0xCC }, result.logs[2].topics);
    try testing.expectEqualSlices(u8, &.{ 0x33, 0x33 }, result.logs[2].data);
}

test "LOG opcodes - contract address tracking" {
    const addresses = [_]Address{
        testAddress(0),
        testAddress(std.math.maxInt(u160)),
        testAddress(0x123456 << 136),
    };
    var program = TestProgram{};
    try program.log(&.{}, 0, 0);
    for (addresses) |address| {
        var result = try run(.{ .code = program.slice(), .address = address });
        defer result.deinit(testing.allocator);
        try testing.expect(result.success);
        try testing.expectEqual(@as(usize, 1), result.logs.len);
        try testing.expectEqualSlices(u8, &address.bytes, &result.logs[0].address.bytes);
    }
}

test "LOG opcodes - topic order preservation" {
    // The item just below the length is the first topic; the deepest item is the last.
    var program = TestProgram{};
    try program.push(0x01);
    try program.push(0x02);
    try program.push(0x03);
    try program.push(0x04);
    try program.push(0); // length
    try program.push(0); // offset
    try program.op(.LOG4);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(result.success);
    try testing.expectEqual(@as(usize, 1), result.logs.len);
    try testing.expectEqualSlices(u256, &.{ 0x04, 0x03, 0x02, 0x01 }, result.logs[0].topics);
}

test "LOG opcodes - offset plus length overflow" {
    const cases = [_]struct { offset: u256, length: u256 }{
        .{ .offset = std.math.maxInt(u256) - 10, .length = 20 },
        .{ .offset = std.math.maxInt(u64), .length = std.math.maxInt(u64) },
    };
    for (cases) |case| {
        var program = TestProgram{};
        try program.log(&.{}, case.offset, case.length);
        var result = try run(.{ .code = program.slice() });
        defer result.deinit(testing.allocator);
        try expectHalt(&result);
    }
}

test "LOG opcodes - static context protection for all variants" {
    const topics = [_]u256{ 1, 2, 3, 4 };
    for (0..5) |count| {
        var program = TestProgram{};
        try program.log(topics[0..count], 0, 0);
        var result = try run(.{ .code = program.slice(), .static = true });
        defer result.deinit(testing.allocator);
        try testing.expect(result.success);
        try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, result.output[0..32], .big));
        try testing.expectEqual(@as(usize, 0), result.logs.len);
    }
}

test "LOG opcodes - memory limit enforcement" {
    // The data would end 100 bytes past the 0xFFFFFF-byte memory limit.
    var program = TestProgram{};
    try program.log(&.{}, 0xFFFFFF - 100, 200);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try expectHalt(&result);
}

test "LOG opcodes - gas for topics and data" {
    // LOG2 of 10 bytes: 375 + 2 * 375 static, 8 * 10 data, 3 for one memory word.
    // The program without the log pops the four operands instead (4 * 2 gas).
    var with_log = TestProgram{};
    var without_log = TestProgram{};
    for ([_]*TestProgram{ &with_log, &without_log }) |program| {
        try program.push32(0x22);
        try program.push32(0x11);
        try program.push32(10);
        try program.push32(0);
    }
    try with_log.op(.LOG2);
    for (0..4) |_| try without_log.op(.POP);
    const gas_with = try gasUsed(with_log.slice());
    const gas_without = try gasUsed(without_log.slice());
    try testing.expectEqual(@as(u64, 1125 + 80 + 3 - 8), gas_with - gas_without);
}

test "LOG opcodes - logs of a reverted call are discarded" {
    var program = TestProgram{};
    try program.log(&.{0x77}, 0, 0);
    try program.push(0);
    try program.push(0);
    try program.op(.REVERT);
    var result = try run(.{ .code = program.slice() });
    defer result.deinit(testing.allocator);
    try testing.expect(!result.success);
    try testing.expect(result.reverted);
    try testing.expectEqual(@as(usize, 0), result.logs.len);
}
