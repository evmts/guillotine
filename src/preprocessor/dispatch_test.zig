//! Tests of the dispatch schedule builder: the handlers and metadata it emits for
//! instructions, the jump table, first-block metadata and memory ownership.
//!
//! Tests walk schedules through the public `Dispatch` API (`getOpData`,
//! `DispatchSchedule`, `JumpTable`) rather than through raw item indices, so they hold
//! while fusions and block metadata evolve.
const std = @import("std");
const bytecode_mod = @import("../bytecode/bytecode.zig");
const Opcode = @import("../opcodes/opcode_data.zig").Opcode;
const OpcodeSynthetic = @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic;
const frame_handlers = @import("../frame/frame_handlers.zig");
const testing = std.testing;

const TestEvm = @import("../evm.zig").Evm(.{ .fusion_profile = .all });
const TestFrame = TestEvm.Frame;
const TestDispatch = TestFrame.Dispatch;
const Schedule = TestDispatch.DispatchSchedule;

/// Bytecode as the EVM analyzes it, with fusion.
const Bytecode = bytecode_mod.Bytecode(.{
    .max_bytecode_size = TestFrame.config.max_bytecode_size,
    .max_initcode_size = TestFrame.config.max_initcode_size,
    .fusions_enabled = true,
    .fusion_profile = .all,
    .hardfork = TestFrame.config.hardfork,
});

/// Bytecode without fusion: every instruction gets its own handler.
const PlainBytecode = bytecode_mod.Bytecode(.{
    .max_bytecode_size = TestFrame.config.max_bytecode_size,
    .max_initcode_size = TestFrame.config.max_initcode_size,
    .fusions_enabled = false,
    .hardfork = TestFrame.config.hardfork,
});

fn handler(opcode: Opcode) TestFrame.OpcodeHandler {
    return TestFrame.opcode_handlers[@backingInt(opcode)];
}

fn synthetic(opcode: OpcodeSynthetic) TestFrame.OpcodeHandler {
    return frame_handlers.getSyntheticHandler(TestFrame, opcode);
}

/// True when `item` is the handler `expected`. Reads the tag first where items carry one.
fn isHandler(item: TestDispatch.Item, expected: TestFrame.OpcodeHandler) bool {
    if (comptime TestDispatch.item_tagged) {
        if (item != .opcode_handler) return false;
    }
    return item.opcode_handler == expected;
}

/// The dispatch at the first instruction, after the first block's metadata if any.
fn firstInstruction(schedule: *const Schedule) TestDispatch {
    return .{ .cursor = schedule.items.ptr + @intFromBool(schedule.has_first_block) };
}

/// Number of handler items equal to `expected` in the schedule.
fn countHandler(schedule: *const Schedule, expected: TestFrame.OpcodeHandler) usize {
    var count: usize = 0;
    for (schedule.items) |item| count += @intFromBool(isHandler(item, expected));
    return count;
}

/// The value of a PUSH9-PUSH32 rebuilt from its `limbs` inline limbs.
fn limbValue(limbs: [*]const TestDispatch.Item, count: usize) u256 {
    var value: u256 = 0;
    for (0..count) |limb| value |= @as(u256, limbs[limb].push_inline.value) << @intCast(64 * limb);
    return value;
}

test "Dispatch - basic initialization with empty bytecode" {
    const allocator = testing.allocator;
    var bytecode = try Bytecode.init(allocator, &[_]u8{});
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    // The implicit STOP runs first, and the schedule ends with two STOP handlers.
    try testing.expect(!schedule.has_first_block);
    try testing.expect(isHandler(schedule.items[0], handler(.STOP)));
    try testing.expect(schedule.endsWithStops());
    try testing.expect(schedule.validate());
}

test "Dispatch - simple bytecode with ADD" {
    const allocator = testing.allocator;
    var bytecode = try Bytecode.init(allocator, &[_]u8{@backingInt(Opcode.ADD)});
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    // ADD costs 3 and needs two items, so the first block has metadata.
    try testing.expect(schedule.has_first_block);
    try testing.expectEqual(@as(u32, 3), schedule.items[0].first_block_gas.gas);
    try testing.expectEqual(@as(i16, 2), schedule.items[0].first_block_gas.min_stack);
    const add = firstInstruction(&schedule);
    try testing.expect(isHandler(add.cursor[0], handler(.ADD)));
    try testing.expect(add.getOpData(.ADD).next_handler == handler(.STOP));
    try testing.expect(schedule.validate());
}

test "Dispatch - PUSH1 with inline metadata" {
    const allocator = testing.allocator;
    var bytecode = try Bytecode.init(allocator, &[_]u8{ @backingInt(Opcode.PUSH1), 42 });
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    const push = firstInstruction(&schedule);
    try testing.expect(isHandler(push.cursor[0], handler(.PUSH1)));
    const data = push.getOpData(.PUSH1);
    try testing.expectEqual(@as(u64, 42), data.metadata.value);
    try testing.expect(data.next_handler == handler(.STOP));
}

test "Dispatch - PC opcode with metadata" {
    const allocator = testing.allocator;
    // PC at pc 0, then PUSH1 1, POP, PC at pc 4.
    const code = [_]u8{ 0x58, 0x60, 0x01, 0x50, 0x58 };
    var bytecode = try PlainBytecode.init(allocator, &code);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    const first_pc = firstInstruction(&schedule);
    try testing.expect(isHandler(first_pc.cursor[0], handler(.PC)));
    const first_data = first_pc.getOpData(.PC);
    try testing.expectEqual(@as(TestFrame.PcType, 0), first_data.metadata.value);

    const push = first_data.next_cursor;
    try testing.expect(isHandler(push.cursor[0], handler(.PUSH1)));
    const pop = push.getOpData(.PUSH1).next_cursor;
    try testing.expect(isHandler(pop.cursor[0], handler(.POP)));
    const second_pc = pop.getOpData(.POP).next_cursor;
    try testing.expect(isHandler(second_pc.cursor[0], handler(.PC)));
    try testing.expectEqual(@as(TestFrame.PcType, 4), second_pc.getOpData(.PC).metadata.value);
}

test "Dispatch - getOpData for PC returns correct metadata and next" {
    const items = [_]TestDispatch.Item{
        .{ .opcode_handler = handler(.PC) },
        .{ .pc = .{ .value = 42 } },
        .{ .opcode_handler = handler(.ADD) },
    };
    const dispatch = TestDispatch{ .cursor = &items };
    const op_data = dispatch.getOpData(.PC);

    try testing.expectEqual(@as(TestFrame.PcType, 42), op_data.metadata.value);
    try testing.expect(op_data.next_cursor.cursor == dispatch.cursor + 2);
    try testing.expect(op_data.next_handler == handler(.ADD));
}

test "Dispatch - getOpData for regular opcode returns only next" {
    const items = [_]TestDispatch.Item{
        .{ .opcode_handler = handler(.ADD) },
        .{ .opcode_handler = handler(.STOP) },
    };
    const dispatch = TestDispatch{ .cursor = &items };
    const op_data = dispatch.getOpData(.ADD);

    try testing.expect(op_data.next_cursor.cursor == dispatch.cursor + 1);
    try testing.expect(op_data.next_handler == handler(.STOP));
    try testing.expect(!@hasField(@TypeOf(op_data), "metadata"));
}

test "Dispatch - complex bytecode sequence" {
    const allocator = testing.allocator;
    // PUSH1 10, PUSH1 20, ADD, STOP
    const code = [_]u8{ 0x60, 10, 0x60, 20, 0x01, 0x00 };
    var bytecode = try PlainBytecode.init(allocator, &code);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    // The first block: two PUSH1 (3 each) and ADD (3), growing the stack to 2.
    try testing.expect(schedule.has_first_block);
    try testing.expectEqual(@as(u32, 9), schedule.items[0].first_block_gas.gas);
    try testing.expectEqual(@as(i16, 0), schedule.items[0].first_block_gas.min_stack);
    try testing.expectEqual(@as(i16, 2), schedule.items[0].first_block_gas.max_stack);

    const first = firstInstruction(&schedule);
    try testing.expect(isHandler(first.cursor[0], handler(.PUSH1)));
    try testing.expectEqual(@as(u64, 10), first.getOpData(.PUSH1).metadata.value);
    const second = first.getOpData(.PUSH1).next_cursor;
    try testing.expect(isHandler(second.cursor[0], handler(.PUSH1)));
    try testing.expectEqual(@as(u64, 20), second.getOpData(.PUSH1).metadata.value);
    const add = second.getOpData(.PUSH1).next_cursor;
    try testing.expect(isHandler(add.cursor[0], handler(.ADD)));
    const stop = add.getOpData(.ADD).next_cursor;
    try testing.expect(isHandler(stop.cursor[0], handler(.STOP)));

    // The code's STOP, the implicit STOP and the two terminators.
    try testing.expectEqual(@as(usize, 4), countHandler(&schedule, handler(.STOP)));
    try testing.expect(schedule.validate());
}

test "Dispatch - metadata size constraints" {
    // Every metadata type fits one 8-byte schedule word.
    try testing.expectEqual(@as(usize, 8), @sizeOf(TestDispatch.JumpDestMetadata));
    try testing.expectEqual(@as(usize, 8), @sizeOf(TestDispatch.PushInlineMetadata));
    try testing.expectEqual(@as(usize, 8), @sizeOf(TestDispatch.PcMetadata));
    try testing.expectEqual(@as(usize, 8), @sizeOf(TestDispatch.JumpStaticMetadata));
    try testing.expectEqual(@as(usize, 8), @sizeOf(TestDispatch.FirstBlockMetadata));
}

test "Dispatch - invalid bytecode handling" {
    const allocator = testing.allocator;
    var bytecode = try Bytecode.init(allocator, &[_]u8{0xFE});
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    // INVALID charges nothing statically, so no first-block metadata precedes it.
    try testing.expect(!schedule.has_first_block);
    try testing.expect(isHandler(schedule.items[0], handler(.INVALID)));
    try testing.expect(schedule.validate());
}

test "Dispatch - JUMPDEST with gas metadata" {
    const allocator = testing.allocator;
    // JUMPDEST, PUSH1 1, POP: the block costs JUMPDEST (1) + PUSH1 (3) + POP (2).
    const code = [_]u8{ @backingInt(Opcode.JUMPDEST), @backingInt(Opcode.PUSH1), 1, @backingInt(Opcode.POP) };
    var bytecode = try PlainBytecode.init(allocator, &code);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    // The JUMPDEST heads the code, so the first block is empty.
    try testing.expect(!schedule.has_first_block);
    const jumpdest = firstInstruction(&schedule);
    try testing.expect(isHandler(jumpdest.cursor[0], handler(.JUMPDEST)));
    const data = jumpdest.getOpData(.JUMPDEST);
    // Block gas 6, no items required on entry, one item of growth.
    try testing.expectEqual(TestDispatch.JumpDestMetadata.init(6, 0, 1), data.metadata);
    try testing.expect(data.next_handler == handler(.PUSH1));
}

test "Dispatch - PUSH32 stores its value as four inline limbs" {
    const allocator = testing.allocator;
    const push32_data = [_]u8{@backingInt(Opcode.PUSH32)} ++ @as([32]u8, @splat(0xFF));
    var bytecode = try Bytecode.init(allocator, &push32_data);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    const push = firstInstruction(&schedule);
    try testing.expect(isHandler(push.cursor[0], handler(.PUSH32)));
    const data = push.getOpData(.PUSH32);
    try testing.expectEqual(@as(u8, 4), TestDispatch.pushLimbCount(32));
    try testing.expectEqual(@as(u256, std.math.maxInt(u256)), limbValue(data.limbs, 4));
    try testing.expect(data.next_handler == handler(.STOP));
}

test "Dispatch - PUSH9 boundary test (first two-limb push)" {
    const allocator = testing.allocator;
    const push9_data = [_]u8{ @backingInt(Opcode.PUSH9), 0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0, 0x11 };
    var bytecode = try Bytecode.init(allocator, &push9_data);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    const push = firstInstruction(&schedule);
    try testing.expect(isHandler(push.cursor[0], handler(.PUSH9)));
    try testing.expectEqual(@as(u8, 2), TestDispatch.pushLimbCount(9));
    const data = push.getOpData(.PUSH9);
    try testing.expectEqual(@as(u256, 0x123456789ABCDEF011), limbValue(data.limbs, 2));
    try testing.expect(data.next_handler == handler(.STOP));
}

test "Dispatch - PUSH8 boundary test (last single-limb push)" {
    const allocator = testing.allocator;
    const push8_data = [_]u8{@backingInt(Opcode.PUSH8)} ++ [_]u8{ 0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0 };
    var bytecode = try Bytecode.init(allocator, &push8_data);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    const push = firstInstruction(&schedule);
    try testing.expect(isHandler(push.cursor[0], handler(.PUSH8)));
    try testing.expectEqual(@as(u8, 1), TestDispatch.pushLimbCount(8));
    const data = push.getOpData(.PUSH8);
    try testing.expectEqual(@as(u64, 0x123456789ABCDEF0), data.metadata.value);
    try testing.expect(data.next_handler == handler(.STOP));
}

test "Dispatch - large value no longer truncated" {
    const allocator = testing.allocator;

    // PUSH4 0x0000FFFF fits one limb.
    const push4_small_data = [_]u8{@backingInt(Opcode.PUSH4)} ++ [_]u8{ 0x00, 0x00, 0xFF, 0xFF };
    var bytecode_small = try Bytecode.init(allocator, &push4_small_data);
    defer bytecode_small.deinit();
    var schedule_small = try Schedule.init(allocator, &bytecode_small, &TestFrame.opcode_handlers, null);
    defer schedule_small.deinit();
    const small = firstInstruction(&schedule_small);
    try testing.expect(isHandler(small.cursor[0], handler(.PUSH4)));
    try testing.expectEqual(@as(u64, 0x0000FFFF), small.getOpData(.PUSH4).metadata.value);

    // PUSH8 with the maximum u64 still fits one limb.
    const push8_max_data = [_]u8{@backingInt(Opcode.PUSH8)} ++ @as([8]u8, @splat(0xFF));
    var bytecode_max = try Bytecode.init(allocator, &push8_max_data);
    defer bytecode_max.deinit();
    var schedule_max = try Schedule.init(allocator, &bytecode_max, &TestFrame.opcode_handlers, null);
    defer schedule_max.deinit();
    const max = firstInstruction(&schedule_max);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), max.getOpData(.PUSH8).metadata.value);

    // PUSH16 with every bit set keeps all 128 bits.
    const push16_data = [_]u8{@backingInt(Opcode.PUSH16)} ++ @as([16]u8, @splat(0xFF));
    var bytecode_wide = try Bytecode.init(allocator, &push16_data);
    defer bytecode_wide.deinit();
    var schedule_wide = try Schedule.init(allocator, &bytecode_wide, &TestFrame.opcode_handlers, null);
    defer schedule_wide.deinit();
    const wide = firstInstruction(&schedule_wide);
    try testing.expectEqual(@as(u256, std.math.maxInt(u128)), limbValue(wide.getOpData(.PUSH16).limbs, 2));
}

test "Dispatch - fused PUSH operand wider than 64 bits is stored as inline limbs" {
    const allocator = testing.allocator;

    // PUSH8 <max u64>, ADD fuses with its operand inline.
    const inline_code = [_]u8{@backingInt(Opcode.PUSH8)} ++ @as([8]u8, @splat(0xFF)) ++ [_]u8{@backingInt(Opcode.ADD)};
    var inline_bytecode = try Bytecode.init(allocator, &inline_code);
    defer inline_bytecode.deinit();
    var inline_schedule = try Schedule.init(allocator, &inline_bytecode, &TestFrame.opcode_handlers, null);
    defer inline_schedule.deinit();
    const inline_add = firstInstruction(&inline_schedule);
    try testing.expect(isHandler(inline_add.cursor[0], synthetic(.PUSH_ADD_INLINE)));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), inline_add.getOpData(.PUSH_ADD_INLINE).metadata.value);

    // PUSH9 2^64, ADD fuses with its operand as two inline limbs after the handler.
    const wide_code = [_]u8{ 0x68, 0x01 } ++ @as([8]u8, @splat(0)) ++ [_]u8{0x01};
    var wide_bytecode = try Bytecode.init(allocator, &wide_code);
    defer wide_bytecode.deinit();
    var wide_schedule = try Schedule.init(allocator, &wide_bytecode, &TestFrame.opcode_handlers, null);
    defer wide_schedule.deinit();
    const wide_add = firstInstruction(&wide_schedule);
    try testing.expect(isHandler(wide_add.cursor[0], synthetic(.PUSH_ADD_LIMBS2)));
    try testing.expectEqual(@as(u256, 1) << 64, limbValue(wide_add.getOpData(.PUSH_ADD_LIMBS2).limbs, 2));
}

test "JumpTable - empty jump table" {
    const jump_table = TestDispatch.JumpTable.empty;
    try testing.expectEqual(@as(usize, 0), jump_table.count());
    try testing.expect(jump_table.findJumpTarget(0) == null);
    try testing.expect(jump_table.findJumpTarget(100) == null);
    try testing.expect(jump_table.findJumpTarget(0xFFFF) == null);
}

test "JumpTable - single entry" {
    const allocator = testing.allocator;
    const code = [_]u8{
        @backingInt(Opcode.PUSH1), 10, // PC 0-1
        @backingInt(Opcode.PUSH1), 20, // PC 2-3
        @backingInt(Opcode.ADD), // PC 4
        @backingInt(Opcode.JUMPDEST), // PC 5 <- target
        @backingInt(Opcode.STOP), // PC 6
    };
    var bytecode = try Bytecode.init(allocator, &code);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    try testing.expectEqual(@as(usize, 1), schedule.jump_table.count());
    const target = schedule.jump_table.findJumpTarget(5) orelse return error.TestUnexpectedResult;
    try testing.expect(isHandler(target.cursor[0], handler(.JUMPDEST)));
    try testing.expect(target.getOpData(.JUMPDEST).next_handler == handler(.STOP));
    try testing.expect(schedule.jump_table.findJumpTarget(0) == null);
    try testing.expect(schedule.jump_table.findJumpTarget(4) == null);
    try testing.expect(schedule.jump_table.findJumpTarget(6) == null);
}

test "JumpTable - multiple entries" {
    const allocator = testing.allocator;
    const code = [_]u8{
        @backingInt(Opcode.JUMPDEST), // PC 0
        @backingInt(Opcode.PUSH1), 10, // PC 1-2
        @backingInt(Opcode.JUMPDEST), // PC 3
        @backingInt(Opcode.ADD), // PC 4
        @backingInt(Opcode.JUMPDEST), // PC 5
        @backingInt(Opcode.STOP), // PC 6
    };
    var bytecode = try Bytecode.init(allocator, &code);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    try testing.expectEqual(@as(usize, 3), schedule.jump_table.count());

    // Every JUMPDEST resolves to its own handler, in code order within the schedule.
    var previous: usize = 0;
    for ([_]TestFrame.PcType{ 0, 3, 5 }) |pc| {
        const target = schedule.jump_table.findJumpTarget(pc) orelse return error.TestUnexpectedResult;
        try testing.expect(isHandler(target.cursor[0], handler(.JUMPDEST)));
        try testing.expect(@intFromPtr(target.cursor) >= @intFromPtr(schedule.items.ptr));
        try testing.expect(@intFromPtr(target.cursor) > previous);
        previous = @intFromPtr(target.cursor);
        try testing.expectEqual(@as(?TestFrame.PcType, pc), schedule.jump_table.findPc(target));
    }
    for ([_]TestFrame.PcType{ 1, 2, 4, 6, 7 }) |pc| {
        try testing.expect(schedule.jump_table.findJumpTarget(pc) == null);
    }
}

test "JumpTable - lookup edge cases" {
    const allocator = testing.allocator;
    var items: [8]TestDispatch.Item = @splat(.{ .opcode_handler = handler(.STOP) });
    const pcs = [_]TestFrame.PcType{ 0, 1, 100, 0xFFFE, 0xFFFF };
    var table = try TestDispatch.JumpTable.create(allocator, pcs.len, &items);
    defer table.deinit(allocator);
    for (pcs, 0..) |pc, index| try table.insert(pc, index);

    for (pcs, 0..) |pc, index| {
        const target = table.findJumpTarget(pc) orelse return error.TestUnexpectedResult;
        try testing.expect(target.cursor == @as([*]const TestDispatch.Item, &items) + index);
    }
    for ([_]TestFrame.PcType{ 2, 99, 101, 0x8000, 0xFFFD }) |pc| {
        try testing.expect(table.findJumpTarget(pc) == null);
    }
}

test "JumpTable - large jump table" {
    const allocator = testing.allocator;
    const items = try allocator.alloc(TestDispatch.Item, 1000);
    defer allocator.free(items);
    @memset(items, .{ .opcode_handler = handler(.STOP) });

    // Every 10th PC is a JUMPDEST.
    var table = try TestDispatch.JumpTable.create(allocator, 1000, items.ptr);
    defer table.deinit(allocator);
    for (0..1000) |i| try table.insert(@intCast(i * 10), i);

    for (0..1000) |i| {
        try testing.expectEqual(@as(?u32, @intCast(i)), table.findOffset(@intCast(i * 10)));
        try testing.expect(table.findJumpTarget(@intCast(i * 10 + 5)) == null);
    }
}

test "Dispatch - fusion operations use the matching synthetic handlers" {
    const allocator = testing.allocator;
    const cases = [_]struct { code: []const u8, opcode: OpcodeSynthetic }{
        .{ .code = &.{ 0x60, 0x05, 0x01 }, .opcode = .PUSH_ADD_INLINE },
        .{ .code = &.{ 0x60, 0x05, 0x02 }, .opcode = .PUSH_MUL_INLINE },
        .{ .code = &.{ 0x60, 0x05, 0x03 }, .opcode = .PUSH_SUB_INLINE },
        .{ .code = &.{ 0x60, 0x05, 0x18 }, .opcode = .PUSH_XOR_INLINE },
        .{ .code = &.{ 0x68, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0x18 }, .opcode = .PUSH_XOR_LIMBS2 },
        .{ .code = &.{ 0x60, 0x00, 0x51 }, .opcode = .PUSH_MLOAD_INLINE },
    };
    for (cases) |case| {
        var bytecode = try Bytecode.init(allocator, case.code);
        defer bytecode.deinit();
        var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
        defer schedule.deinit();
        try testing.expect(isHandler(firstInstruction(&schedule).cursor[0], synthetic(case.opcode)));
        try testing.expect(schedule.validate());
    }
}

test "Dispatch - a fused wide operand allocates nothing outside the schedule" {
    const allocator = testing.allocator;
    // PUSH16 <max u128>, ADD: a fused operand wider than 64 bits is two inline limbs.
    const code = [_]u8{@backingInt(Opcode.PUSH16)} ++ @as([16]u8, @splat(0xFF)) ++ [_]u8{@backingInt(Opcode.ADD)};
    var bytecode = try Bytecode.init(allocator, &code);
    defer bytecode.deinit();

    // deinit frees the items, which hold the operand; the testing allocator reports any leak.
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();
    const add = firstInstruction(&schedule);
    try testing.expect(isHandler(add.cursor[0], synthetic(.PUSH_ADD_LIMBS2)));
    try testing.expectEqual(@as(u256, std.math.maxInt(u128)), limbValue(add.getOpData(.PUSH_ADD_LIMBS2).limbs, 2));
}

test "Dispatch - allocation failure handling" {
    // Every allocation that can fail is made to fail once; each attempt must report
    // OutOfMemory and free what it had allocated (the testing allocator checks).
    const code = [_]u8{ 0x5b, 0x60, 0x01, 0x60, 0x00, 0x57, 0x69 } ++ @as([10]u8, @splat(0xFF)) ++ [_]u8{ 0x01, 0x00 };
    var bytecode = try Bytecode.init(testing.allocator, &code);
    defer bytecode.deinit();

    var fail_index: usize = 0;
    const succeeded = while (fail_index < 64) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (Schedule.init(failing.allocator(), &bytecode, &TestFrame.opcode_handlers, null)) |built| {
            var schedule = built;
            schedule.deinit();
            break true;
        } else |err| {
            try testing.expectEqual(@as(anyerror, error.OutOfMemory), err);
        }
    } else false;
    try testing.expect(succeeded);
    // The schedule and the jump table each allocate at least once.
    try testing.expect(fail_index >= 2);
}

test "Dispatch - edge case empty bytecode safety" {
    const allocator = testing.allocator;
    var bytecode = try Bytecode.init(allocator, &[_]u8{});
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    // The dispatch starts at the first item, a STOP that ends the frame.
    const dispatch = schedule.getDispatch();
    try testing.expect(dispatch.cursor == schedule.items.ptr);
    try testing.expect(isHandler(dispatch.cursor[0], handler(.STOP)));
    try testing.expect(dispatch.getOpData(.STOP).next_cursor.cursor == dispatch.cursor + 1);
    try testing.expect(schedule.endsWithStops());
    try testing.expectEqual(@as(usize, 0), schedule.jump_table.count());
}

test "Dispatch - getOpData compilation and type safety" {
    const items = [_]TestDispatch.Item{
        .{ .opcode_handler = handler(.PC) },
        .{ .pc = .{ .value = 42 } },
        .{ .opcode_handler = handler(.PUSH1) },
        .{ .push_inline = .{ .value = 123 } },
        .{ .opcode_handler = synthetic(.PUSH_ADD_LIMBS2) },
        .{ .push_inline = .{ .value = 0xABCDEF } },
        .{ .push_inline = .{ .value = 9 } },
        .{ .opcode_handler = handler(.JUMPDEST) },
        .{ .jump_dest = .init(100, 0, 0) },
        .{ .opcode_handler = handler(.PUSH9) },
        .{ .push_inline = .{ .value = 7 } },
        .{ .push_inline = .{ .value = 1 } },
        .{ .opcode_handler = handler(.ADD) },
        .{ .opcode_handler = handler(.STOP) },
    };
    const base: [*]const TestDispatch.Item = &items;

    const pc_data = (TestDispatch{ .cursor = base }).getOpData(.PC);
    try testing.expect(@TypeOf(pc_data.metadata) == TestDispatch.PcMetadata);
    try testing.expectEqual(@as(TestFrame.PcType, 42), pc_data.metadata.value);

    const push1_data = pc_data.next_cursor.getOpData(.PUSH1);
    try testing.expect(@TypeOf(push1_data.metadata) == TestDispatch.PushInlineMetadata);
    try testing.expectEqual(@as(u64, 123), push1_data.metadata.value);

    const fused_data = push1_data.next_cursor.getOpData(.PUSH_ADD_LIMBS2);
    try testing.expect(@TypeOf(fused_data.limbs) == [*]const TestDispatch.Item);
    try testing.expectEqual((@as(u256, 9) << 64) | 0xABCDEF, limbValue(fused_data.limbs, 2));

    const jumpdest_data = fused_data.next_cursor.getOpData(.JUMPDEST);
    try testing.expect(@TypeOf(jumpdest_data.metadata) == TestDispatch.JumpDestMetadata);
    try testing.expectEqual(@as(u32, 100), jumpdest_data.metadata.gas);

    const push9_data = jumpdest_data.next_cursor.getOpData(.PUSH9);
    try testing.expect(@TypeOf(push9_data.limbs) == [*]const TestDispatch.Item);
    try testing.expectEqual((@as(u256, 1) << 64) | 7, limbValue(push9_data.limbs, 2));
    try testing.expect(push9_data.next_cursor.cursor == base + 12);

    // Opcodes without metadata only report the next handler.
    const add_data = push9_data.next_cursor.getOpData(.ADD);
    try testing.expect(!@hasField(@TypeOf(add_data), "metadata"));
    try testing.expect(add_data.next_handler == handler(.STOP));
}

test "Dispatch - jump table of arithmetic bytecode is empty" {
    const allocator = testing.allocator;
    // PUSH1 5, PUSH1 3, ADD, PUSH1 10, PUSH1 4, SUB, MUL, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
    const code = [_]u8{
        0x60, 0x05, 0x60, 0x03, 0x01, 0x60, 0x0a, 0x60, 0x04, 0x03,
        0x02, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
    };
    var bytecode = try Bytecode.init(allocator, &code);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    // No JUMPDEST: the table is empty and every lookup misses.
    try testing.expectEqual(@as(usize, 0), schedule.jump_table.count());
    for (0..code.len) |pc| try testing.expect(schedule.jump_table.findJumpTarget(@intCast(pc)) == null);
    try testing.expect(schedule.validate());
}

test "JumpTable - insertion order does not affect lookups" {
    const allocator = testing.allocator;
    var items: [4]TestDispatch.Item = @splat(.{ .opcode_handler = handler(.STOP) });
    var table = try TestDispatch.JumpTable.create(allocator, 3, &items);
    defer table.deinit(allocator);

    // PCs inserted out of order.
    try table.insert(100, 2);
    try table.insert(10, 0);
    try table.insert(50, 1);
    try testing.expectEqual(@as(?u32, 0), table.findOffset(10));
    try testing.expectEqual(@as(?u32, 1), table.findOffset(50));
    try testing.expectEqual(@as(?u32, 2), table.findOffset(100));
    try testing.expectError(error.DuplicateJumpDest, table.insert(50, 3));
}

test "Dispatch - calculateFirstBlockGas helper function" {
    const allocator = testing.allocator;

    // Empty code and a lone STOP cost nothing.
    var empty = try Bytecode.init(allocator, &[_]u8{});
    defer empty.deinit();
    try testing.expectEqual(@as(u64, 0), TestDispatch.calculateFirstBlockGas(&empty));

    var stop = try Bytecode.init(allocator, &[_]u8{@backingInt(Opcode.STOP)});
    defer stop.deinit();
    try testing.expectEqual(@as(u64, 0), TestDispatch.calculateFirstBlockGas(&stop));

    // A JUMPDEST ends the first block and charges its own: PUSH1 (3) + ADD (3).
    const before_jumpdest = [_]u8{ 0x60, 42, 0x01, 0x5b };
    var to_jumpdest = try Bytecode.init(allocator, &before_jumpdest);
    defer to_jumpdest.deinit();
    try testing.expectEqual(@as(u64, 6), TestDispatch.calculateFirstBlockGas(&to_jumpdest));

    // A JUMP belongs to the block it ends: PUSH1 (3) + PUSH1 (3) + MUL (5) + JUMP (8).
    const ending_jump = [_]u8{ 0x60, 10, 0x60, 20, 0x02, 0x56 };
    var to_jump = try Bytecode.init(allocator, &ending_jump);
    defer to_jump.deinit();
    try testing.expectEqual(@as(u64, 19), TestDispatch.calculateFirstBlockGas(&to_jump));

    // A long block sums exactly: 8000 * (PUSH1 (3) + POP (2)).
    var long_code = std.ArrayList(u8).empty;
    defer long_code.deinit(allocator);
    for (0..8000) |_| try long_code.appendSlice(allocator, &.{ @backingInt(Opcode.PUSH1), 1, @backingInt(Opcode.POP) });
    var long = try Bytecode.init(allocator, long_code.items);
    defer long.deinit();
    try testing.expectEqual(@as(u64, 40_000), TestDispatch.calculateFirstBlockGas(&long));
    const info = TestDispatch.calculateFirstBlockInfo(&long);
    try testing.expectEqual(@as(i16, 0), info.min_stack);
    try testing.expectEqual(@as(i16, 1), info.max_stack);
}

test "JumpTable dispatch pointers reference their own schedule buffer" {
    const allocator = testing.allocator;
    var bytecode = try Bytecode.init(allocator, &[_]u8{@backingInt(Opcode.JUMPDEST)});
    defer bytecode.deinit();

    // Two schedules built from the same code each resolve into their own items.
    var first = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer first.deinit();
    var second = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer second.deinit();

    const first_target = first.jump_table.findJumpTarget(0) orelse return error.TestUnexpectedResult;
    const second_target = second.jump_table.findJumpTarget(0) orelse return error.TestUnexpectedResult;
    // The JUMPDEST heads the code, so its handler is the first item.
    try testing.expect(!first.has_first_block);
    try testing.expect(first_target.cursor == first.items.ptr);
    try testing.expect(second_target.cursor == second.items.ptr);
    try testing.expect(first.items.ptr != second.items.ptr);
}

test "Aligned bytes can be safely reinterpreted as schedule" {
    const allocator = testing.allocator;
    var bytecode = try Bytecode.init(allocator, &[_]u8{ @backingInt(Opcode.PUSH1), 7, @backingInt(Opcode.STOP) });
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    // Copy the schedule into an aligned byte buffer, then reinterpret it as items.
    const bytes = std.mem.sliceAsBytes(schedule.items);
    const buf = try allocator.alignedAlloc(u8, .of(TestDispatch.Item), bytes.len);
    defer allocator.free(buf);
    @memcpy(buf, bytes);
    const typed: []const TestDispatch.Item = std.mem.bytesAsSlice(TestDispatch.Item, buf);

    try testing.expectEqual(schedule.items.len, typed.len);
    try testing.expect(@intFromPtr(typed.ptr) % @alignOf(TestDispatch.Item) == 0);
    const push = TestDispatch{ .cursor = typed.ptr + @intFromBool(schedule.has_first_block) };
    try testing.expect(isHandler(push.cursor[0], handler(.PUSH1)));
    try testing.expectEqual(@as(u64, 7), push.getOpData(.PUSH1).metadata.value);
}

test "Dispatch - DispatchSchedule frees what it owns" {
    const allocator = testing.allocator;

    // A fused wide operand: deinit releases the items that hold its limbs.
    {
        const code = [_]u8{@backingInt(Opcode.PUSH16)} ++ @as([16]u8, @splat(0xFF)) ++ [_]u8{@backingInt(Opcode.MUL)};
        var bytecode = try Bytecode.init(allocator, &code);
        defer bytecode.deinit();
        var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
        defer schedule.deinit();
        const mul = firstInstruction(&schedule);
        try testing.expect(isHandler(mul.cursor[0], synthetic(.PUSH_MUL_LIMBS2)));
        const value = limbValue(mul.getOpData(.PUSH_MUL_LIMBS2).limbs, 2);
        try testing.expectEqual(@as(u256, std.math.maxInt(u128)), value);
    }

    // A failed build frees what it had allocated.
    {
        var failing = testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        const code = [_]u8{@backingInt(Opcode.PUSH32)} ++ @as([32]u8, @splat(0xFF));
        var bytecode = try Bytecode.init(allocator, &code);
        defer bytecode.deinit();
        const result = Schedule.init(failing.allocator(), &bytecode, &TestFrame.opcode_handlers, null);
        try testing.expectError(error.OutOfMemory, result);
    }

    // Plain pushes of every width store inline limbs (separated by POP so PUSH1+PUSH8 don't fuse).
    {
        const code = [_]u8{ @backingInt(Opcode.PUSH1), 42, @backingInt(Opcode.POP), @backingInt(Opcode.PUSH8), 1, 2, 3, 4, 5, 6, 7, 8, @backingInt(Opcode.POP) } ++
            [_]u8{@backingInt(Opcode.PUSH16)} ++ @as([16]u8, @splat(0xFF));
        var bytecode = try Bytecode.init(allocator, &code);
        defer bytecode.deinit();
        var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
        defer schedule.deinit();

        const push1 = firstInstruction(&schedule);
        try testing.expectEqual(@as(u64, 42), push1.getOpData(.PUSH1).metadata.value);
        const pop1 = push1.getOpData(.PUSH1).next_cursor;
        const push8 = pop1.getOpData(.POP).next_cursor;
        try testing.expectEqual(@as(u64, 0x0102030405060708), push8.getOpData(.PUSH8).metadata.value);
        const pop2 = push8.getOpData(.PUSH8).next_cursor;
        const push16 = pop2.getOpData(.POP).next_cursor;
        try testing.expectEqual(@as(u256, std.math.maxInt(u128)), limbValue(push16.getOpData(.PUSH16).limbs, 2));
        try testing.expect(schedule.validate());
    }
}

test "Dispatch - pretty_print basic functionality" {
    const allocator = testing.allocator;
    // PUSH1 0x42, ADD, STOP
    const code = [_]u8{ @backingInt(Opcode.PUSH1), 0x42, @backingInt(Opcode.ADD), @backingInt(Opcode.STOP) };
    var bytecode = try Bytecode.init(allocator, &code);
    defer bytecode.deinit();
    var schedule = try Schedule.init(allocator, &bytecode, &TestFrame.opcode_handlers, null);
    defer schedule.deinit();

    const formatted = try TestDispatch.pretty_print(allocator, schedule.items, &bytecode);
    defer allocator.free(formatted);

    try testing.expect(std.mem.indexOf(u8, formatted, "=== EVM Dispatch Instruction Stream ===") != null);
    try testing.expect(std.mem.indexOf(u8, formatted, "--- Original Bytecode ---") != null);
    try testing.expect(std.mem.indexOf(u8, formatted, "--- Dispatch Instruction Stream ---") != null);
    try testing.expect(std.mem.indexOf(u8, formatted, "--- Summary ---") != null);
    try testing.expect(std.mem.indexOf(u8, formatted, "PUSH1") != null);
    try testing.expect(std.mem.indexOf(u8, formatted, "0x42") != null);
    // Handlers are named: PUSH1 0x42, ADD fuses into PUSH_ADD_INLINE.
    try testing.expect(std.mem.indexOf(u8, formatted, "PUSH_ADD_INLINE") != null);
    try testing.expect(std.mem.indexOf(u8, formatted, "STOP") != null);
    try testing.expect(std.mem.indexOf(u8, formatted, "FIRST_BLOCK_GAS") != null);
    // The schedule agrees with the bytecode.
    try testing.expect(std.mem.indexOf(u8, formatted, "VALIDATION ERRORS") == null);
}
