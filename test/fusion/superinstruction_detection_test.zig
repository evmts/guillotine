//! Detection and schedule-layout tests for the superinstructions.
//!
//! The bytecode iterator decides which instruction sequences fuse; the schedule
//! builder decides which handler and how many inline items each fusion gets. These
//! tests pin both: what fuses on which fork, what never fuses, and the exact items
//! the schedule holds for the address mask, the immediate shifts, the
//! compare-and-branch forms and wide inline operands.

const std = @import("std");
const testing = std.testing;
const evm = @import("evm");

const OpcodeSynthetic = evm.opcode_synthetic.OpcodeSynthetic;
const frame_handlers = evm.frame_handlers;

const AllFusionEvm = evm.Evm(.{ .fusion_profile = .all });
const TestFrame = AllFusionEvm.Frame;
const TestDispatch = evm.FrameDispatch(TestFrame);
const size_limit = TestFrame.config.max_bytecode_size;
const DefaultBytecode = evm.Bytecode(.{
    .max_bytecode_size = size_limit,
    .hardfork = TestFrame.config.hardfork,
    .fusion_profile = .all,
});

/// What the iterator made of the instruction at one PC.
const Seen = struct { pc: usize, tag: []const u8 };

test "PUSH0 fuses from Shanghai on and stays a plain invalid opcode before it" {
    const allocator = testing.allocator;
    const Shanghai = evm.Bytecode(.{ .max_bytecode_size = size_limit, .hardfork = .SHANGHAI, .fusion_profile = .all });
    const London = evm.Bytecode(.{ .max_bytecode_size = size_limit, .hardfork = .LONDON, .fusion_profile = .all });
    try testing.expect(Shanghai.push0_fusable);
    try testing.expect(!London.push0_fusable);
    try testing.expectEqual(@as(?u8, 0), Shanghai.fusablePushSize(0x5F));
    try testing.expectEqual(@as(?u8, null), London.fusablePushSize(0x5F));
    try testing.expectEqual(@as(?u8, 1), London.fusablePushSize(0x60));
    try testing.expectEqual(@as(?u8, 32), London.fusablePushSize(0x7F));
    try testing.expect(std.mem.indexOfScalar(u8, &Shanghai.fusion_constituents, 0x5F) != null);
    try testing.expect(std.mem.indexOfScalar(u8, &London.fusion_constituents, 0x5F) == null);

    const Case = struct { code: []const u8, tag: []const u8 };
    const cases = [_]Case{
        .{ .code = &.{ 0x5F, 0x51, 0x00 }, .tag = "push_mload_fusion" },
        .{ .code = &.{ 0x5F, 0x52, 0x00 }, .tag = "push_mstore_fusion" },
        .{ .code = &.{ 0x5F, 0x53, 0x00 }, .tag = "push_mstore8_fusion" },
        .{ .code = &.{ 0x5F, 0x01, 0x00 }, .tag = "push_add_fusion" },
        .{ .code = &.{ 0x5F, 0x01, 0x80, 0x00 }, .tag = "push_add_dup1" },
        .{ .code = &.{ 0x5F, 0x03, 0x00 }, .tag = "push_sub_fusion" },
        .{ .code = &.{ 0x5F, 0x16, 0x00 }, .tag = "push_and_fusion" },
        .{ .code = &.{ 0x5F, 0x1B, 0x00 }, .tag = "push_shl_fusion" },
        .{ .code = &.{ 0x5F, 0x1C, 0x00 }, .tag = "push_shr_fusion" },
        .{ .code = &.{ 0x5F, 0x56, 0x00 }, .tag = "push_jump_fusion" },
        .{ .code = &.{ 0x5F, 0x57, 0x00 }, .tag = "push_jumpi_fusion" },
        .{ .code = &.{ 0x15, 0x5F, 0x57, 0x00 }, .tag = "iszero_jumpi" },
        .{ .code = &.{ 0x14, 0x5F, 0x57, 0x00 }, .tag = "compare_jumpi" },
        // PUSH0 followed by PUSH0 fuses to push_push_inline; followed by non-fusing op stays regular.
        .{ .code = &.{ 0x5F, 0x5F, 0x00 }, .tag = "push_push_inline" },
        .{ .code = &.{ 0x5F, 0x35, 0x00 }, .tag = "regular" },
        .{ .code = &.{0x5F}, .tag = "regular" },
    };
    for (cases) |case| {
        var fused = try Shanghai.init(allocator, case.code);
        defer fused.deinit();
        var fused_iter = fused.createIterator();
        const first = (try fused_iter.next()).?;
        try testing.expectEqualStrings(case.tag, @tagName(first));
        if (first == .regular) try testing.expectEqual(@as(u8, 0x5F), first.regular.opcode);
        if (first == .push_mload_fusion) try testing.expectEqual(@as(u256, 0), first.push_mload_fusion.value);

        // Before Shanghai nothing that involves 0x5F is a fusion candidate: the byte
        // is decoded on its own and dispatches to the invalid handler.
        var plain = try London.init(allocator, case.code);
        defer plain.deinit();
        var plain_iter = plain.createIterator();
        while (try plain_iter.next()) |op_data| {
            const tag = @tagName(op_data);
            try testing.expect(std.mem.indexOf(u8, tag, "fusion") == null);
            try testing.expect(!std.mem.eql(u8, tag, "iszero_jumpi"));
            try testing.expect(!std.mem.eql(u8, tag, "compare_jumpi"));
            try testing.expect(!std.mem.eql(u8, tag, "push_add_dup1"));
            try testing.expect(!std.mem.eql(u8, tag, "push_push_inline"));
        }
    }
}

test "PUSH1 SHL, SHR and SAR fuse from Constantinople on, and only with a one-byte immediate" {
    const allocator = testing.allocator;
    const Constantinople = evm.Bytecode(.{ .max_bytecode_size = size_limit, .hardfork = .CONSTANTINOPLE });
    const Byzantium = evm.Bytecode(.{ .max_bytecode_size = size_limit, .hardfork = .BYZANTIUM });
    try testing.expect(Constantinople.shift_fusable);
    try testing.expect(!Byzantium.shift_fusable);
    try testing.expect(Constantinople.fusesAfterPush(1, 0x1B));
    try testing.expect(Constantinople.fusesAfterPush(1, 0x1C));
    try testing.expect(Constantinople.fusesAfterPush(1, 0x1D));
    try testing.expect(!Constantinople.fusesAfterPush(2, 0x1B));
    try testing.expect(!Constantinople.fusesAfterPush(32, 0x1C));
    try testing.expect(!Constantinople.fusesAfterPush(2, 0x1D));
    try testing.expect(!Byzantium.fusesAfterPush(1, 0x1B));
    try testing.expect(!Byzantium.fusesAfterPush(1, 0x1C));
    try testing.expect(!Byzantium.fusesAfterPush(1, 0x1D));
    try testing.expect(std.mem.indexOfScalar(u8, &Byzantium.fusion_constituents, 0x1B) == null);
    try testing.expect(std.mem.indexOfScalar(u8, &Byzantium.fusion_constituents, 0x1D) == null);

    for ([_]u8{ 0x1B, 0x1C, 0x1D }) |shift_opcode| {
        const expected_tag = switch (shift_opcode) {
            0x1B => "push_shl_fusion",
            0x1C => "push_shr_fusion",
            else => "push_sar_fusion",
        };
        for ([_]u8{ 0x00, 0x01, 0xE0, 0xFF }) |shift| {
            const code = [_]u8{ 0x60, shift, shift_opcode, 0x00 };
            var fused = try Constantinople.init(allocator, &code);
            defer fused.deinit();
            var fused_iter = fused.createIterator();
            const first = (try fused_iter.next()).?;
            try testing.expectEqualStrings(expected_tag, @tagName(first));
            const value = switch (shift_opcode) {
                0x1B => first.push_shl_fusion.value,
                0x1C => first.push_shr_fusion.value,
                else => first.push_sar_fusion.value,
            };
            try testing.expectEqual(@as(u256, shift), value);
            try testing.expectEqualStrings("stop", @tagName((try fused_iter.next()).?));
            try testing.expect((try fused_iter.next()) == null);

            var plain = try Byzantium.init(allocator, &code);
            defer plain.deinit();
            var plain_iter = plain.createIterator();
            try testing.expectEqualStrings("push", @tagName((try plain_iter.next()).?));
            const shift_op = (try plain_iter.next()).?;
            try testing.expectEqual(shift_opcode, shift_op.regular.opcode);
        }

        // PUSH2..PUSH32 can hold a shift of 256 or more, so they are never fused.
        var size: u8 = 2;
        while (size <= 32) : (size += 1) {
            var code_buffer: [36]u8 = @splat(0);
            code_buffer[0] = 0x5F + size;
            code_buffer[1 + size] = shift_opcode;
            var wide = try Constantinople.init(allocator, code_buffer[0 .. 3 + @as(usize, size)]);
            defer wide.deinit();
            var wide_iter = wide.createIterator();
            try testing.expectEqualStrings("push", @tagName((try wide_iter.next()).?));
        }
    }
}

test "compare-and-branch fuses EQ, LT and GT with PUSH JUMPI and never across a JUMPDEST" {
    const allocator = testing.allocator;

    const Case = struct { code: []const u8, expected: []const Seen };
    const cases = [_]Case{
        // PUSH1 1; EQ PUSH1 7 JUMPI; STOP; JUMPDEST; STOP: one fused item covers pc 2..5.
        .{ .code = &.{ 0x60, 0x01, 0x14, 0x60, 0x07, 0x57, 0x00, 0x5B, 0x00 }, .expected = &.{
            .{ .pc = 0, .tag = "push" },
            .{ .pc = 2, .tag = "compare_jumpi" },
            .{ .pc = 6, .tag = "stop" },
            .{ .pc = 7, .tag = "jumpdest" },
            .{ .pc = 8, .tag = "stop" },
        } },
        // LT PUSH2 JUMPI and GT PUSH32 JUMPI.
        .{ .code = &.{ 0x10, 0x61, 0x00, 0x05, 0x57, 0x5B, 0x00 }, .expected = &.{
            .{ .pc = 0, .tag = "compare_jumpi" },
            .{ .pc = 5, .tag = "jumpdest" },
            .{ .pc = 6, .tag = "stop" },
        } },
        .{ .code = &([_]u8{ 0x11, 0x7F } ++ @as([32]u8, @splat(0)) ++ [_]u8{ 0x57, 0x00 }), .expected = &.{
            .{ .pc = 0, .tag = "compare_jumpi" },
            .{ .pc = 35, .tag = "stop" },
        } },
        // A JUMPDEST between the comparison and the PUSH is a jump target: the
        // comparison stays alone and the PUSH JUMPI after the JUMPDEST fuses on its own.
        .{ .code = &.{ 0x14, 0x5B, 0x60, 0x01, 0x57, 0x00 }, .expected = &.{
            .{ .pc = 0, .tag = "regular" },
            .{ .pc = 1, .tag = "jumpdest" },
            .{ .pc = 2, .tag = "push_jumpi_fusion" },
            .{ .pc = 5, .tag = "stop" },
        } },
        // A JUMPDEST between the PUSH and the JUMPI: nothing fuses.
        .{ .code = &.{ 0x14, 0x60, 0x01, 0x5B, 0x57, 0x00 }, .expected = &.{
            .{ .pc = 0, .tag = "regular" },
            .{ .pc = 1, .tag = "push" },
            .{ .pc = 3, .tag = "jumpdest" },
            .{ .pc = 4, .tag = "jumpi" },
            .{ .pc = 5, .tag = "stop" },
        } },
        // The 0x5B inside the PUSH immediate is data, not a JUMPDEST: still fused.
        .{ .code = &.{ 0x14, 0x60, 0x5B, 0x57, 0x00 }, .expected = &.{
            .{ .pc = 0, .tag = "compare_jumpi" },
            .{ .pc = 4, .tag = "stop" },
        } },
        // The code ends inside the PUSH, or before the JUMPI: no fusion.
        .{ .code = &.{ 0x14, 0x61, 0x00 }, .expected = &.{
            .{ .pc = 0, .tag = "regular" },
            .{ .pc = 1, .tag = "push" },
        } },
        .{ .code = &.{ 0x10, 0x60, 0x04 }, .expected = &.{
            .{ .pc = 0, .tag = "regular" },
            .{ .pc = 1, .tag = "push" },
        } },
        // SLT, SGT and other comparisons are not fused with the branch; the PUSH JUMPI is.
        .{ .code = &.{ 0x12, 0x60, 0x04, 0x57, 0x5B }, .expected = &.{
            .{ .pc = 0, .tag = "regular" },
            .{ .pc = 1, .tag = "push_jumpi_fusion" },
            .{ .pc = 4, .tag = "jumpdest" },
        } },
        // ISZERO keeps its own fusion.
        .{ .code = &.{ 0x15, 0x60, 0x04, 0x57, 0x5B }, .expected = &.{
            .{ .pc = 0, .tag = "iszero_jumpi" },
            .{ .pc = 4, .tag = "jumpdest" },
        } },
    };

    for (cases) |case| {
        var bytecode = try DefaultBytecode.init(allocator, case.code);
        defer bytecode.deinit();
        var iter = bytecode.createIterator();
        for (case.expected) |expected| {
            const pc: usize = iter.pc;
            const op_data = (try iter.next()).?;
            try testing.expectEqual(expected.pc, pc);
            try testing.expectEqualStrings(expected.tag, @tagName(op_data));
        }
        try testing.expect((try iter.next()) == null);
    }

    // The fused item records which comparison it holds and the pushed target.
    const code = [_]u8{ 0x11, 0x61, 0x12, 0x34, 0x57 };
    var bytecode = try DefaultBytecode.init(allocator, &code);
    defer bytecode.deinit();
    var iter = bytecode.createIterator();
    const fused = (try iter.next()).?.compare_jumpi;
    try testing.expectEqual(@as(u8, 0x11), fused.compare);
    try testing.expectEqual(@as(u256, 0x1234), fused.target);
    try testing.expectEqual(@as(u8, 5), fused.original_length);
}

test "schedule: the address mask, shifts and compare-and-branch get their handlers and exact items" {
    const allocator = testing.allocator;

    // 00 PUSH1 1  02 PUSH20 mask AND  18 PUSH32 mask AND  3a PUSH20 (mask - 1) AND
    // 50 PUSH1 0xe0 SHR  53 PUSH1 4 SHL  56 PUSH1 9  58 EQ PUSH1 0x5e JUMPI
    // 5c PUSH1 0  5e JUMPDEST  5f STOP
    const mask20 = @as([20]u8, @splat(0xFF));
    const code = [_]u8{ 0x60, 0x01 } ++
        [_]u8{0x73} ++ mask20 ++ [_]u8{0x16} ++
        [_]u8{0x7F} ++ @as([12]u8, @splat(0)) ++ mask20 ++ [_]u8{0x16} ++
        [_]u8{0x73} ++ @as([19]u8, @splat(0xFF)) ++ [_]u8{ 0xFE, 0x16 } ++
        [_]u8{ 0x60, 0xE0, 0x1C, 0x60, 0x04, 0x1B, 0x60, 0x09 } ++
        [_]u8{ 0x14, 0x60, 0x5E, 0x57, 0x60, 0x00, 0x5B, 0x00 };
    try testing.expectEqual(@as(u8, 0x5B), code[0x5E]);

    var bytecode = try DefaultBytecode.init(allocator, &code);
    defer bytecode.deinit();
    const opcode_handlers = frame_handlers.getOpcodeHandlers(TestFrame, &.{});
    var schedule = try TestDispatch.DispatchSchedule.init(allocator, &bytecode, &opcode_handlers, null);
    defer schedule.deinit();
    try testing.expect(schedule.validate());

    // [0] first block  [1..2] PUSH1 1  [3] AND_MASK160  [4] AND_MASK160
    // [5..8] PUSH_AND_LIMBS3 + 3 limbs  [9..10] PUSH_SHR_INLINE 0xe0  [11..12] PUSH_SHL_INLINE 4
    // [13..14] PUSH1 9  [15..18] EQ_JUMPI, target cursor, target block, fall-through block
    // [19..20] PUSH1 0  [21..22] JUMPDEST + block  [23] STOP  [24] implicit STOP
    // [25] INVALID_JUMP_TARGET  [26] STOP  [27] STOP
    const items = schedule.items;
    try testing.expectEqual(@as(usize, 28), items.len);
    const mask_handler = frame_handlers.getSyntheticHandler(TestFrame, .AND_MASK160);
    try testing.expectEqual(mask_handler, items[3].opcode_handler);
    try testing.expectEqual(mask_handler, items[4].opcode_handler);
    try testing.expectEqual(frame_handlers.getSyntheticHandler(TestFrame, .PUSH_AND_LIMBS3), items[5].opcode_handler);
    try testing.expectEqual(~@as(u64, 1), items[6].push_inline.value);
    try testing.expectEqual(~@as(u64, 0), items[7].push_inline.value);
    try testing.expectEqual(@as(u64, 0xFFFF_FFFF), items[8].push_inline.value);
    try testing.expectEqual(frame_handlers.getSyntheticHandler(TestFrame, .PUSH_SHR_INLINE), items[9].opcode_handler);
    try testing.expectEqual(@as(u64, 0xE0), items[10].push_inline.value);
    try testing.expectEqual(frame_handlers.getSyntheticHandler(TestFrame, .PUSH_SHL_INLINE), items[11].opcode_handler);
    try testing.expectEqual(@as(u64, 4), items[12].push_inline.value);
    try testing.expectEqual(frame_handlers.getSyntheticHandler(TestFrame, .EQ_JUMPI), items[15].opcode_handler);

    // The branch lands on the instruction after the JUMPDEST and carries a copy of the
    // JUMPDEST's block; its fall-through block (PUSH1 0, 3 gas, one push) follows, and
    // no BLOCK_BEGIN is scheduled after it.
    try testing.expectEqual(@intFromPtr(&items[23]), @intFromPtr(items[16].jump_static.dispatch));
    try testing.expectEqual(@as(u64, @bitCast(items[22].jump_dest)), @as(u64, @bitCast(items[17].jump_dest)));
    try testing.expectEqual(@as(u32, 3), items[18].jump_dest.gas);
    try testing.expectEqual(opcode_handlers[0x60], items[19].opcode_handler);
    try testing.expectEqual(opcode_handlers[0x5B], items[21].opcode_handler);
    if (comptime TestDispatch.item_tagged) {
        try testing.expect(items[4] == .opcode_handler);
        try testing.expect(items[8] == .push_inline);
        try testing.expect(items[16] == .jump_static);
        try testing.expect(items[17] == .jump_dest);
        try testing.expect(items[18] == .jump_dest);
        try testing.expect(items[19] == .opcode_handler);
    }

    // The pretty-printer walks the same layout without reporting a mismatch.
    const printed = try TestDispatch.pretty_print(allocator, schedule.items, &bytecode);
    defer allocator.free(printed);
    try testing.expect(std.mem.indexOf(u8, printed, "AND_MASK160") != null);
    try testing.expect(std.mem.indexOf(u8, printed, "EQ_JUMPI") != null);
    try testing.expect(std.mem.indexOf(u8, printed, "PUSH_AND_LIMBS3") != null);
}

test "schedule: a compare-and-branch to a non-JUMPDEST targets the invalid-jump item" {
    const allocator = testing.allocator;

    // LT PUSH1 4 JUMPI STOP STOP: pc 4 is a STOP, not a JUMPDEST.
    const code = [_]u8{ 0x10, 0x60, 0x04, 0x57, 0x00, 0x00 };
    var bytecode = try DefaultBytecode.init(allocator, &code);
    defer bytecode.deinit();
    const opcode_handlers = frame_handlers.getOpcodeHandlers(TestFrame, &.{});
    var schedule = try TestDispatch.DispatchSchedule.init(allocator, &bytecode, &opcode_handlers, null);
    defer schedule.deinit();
    try testing.expect(schedule.validate());

    // [0] first block  [1..4] LT_JUMPI  [5] STOP  [6] STOP  [7] implicit STOP
    // [8] INVALID_JUMP_TARGET  [9] STOP  [10] STOP
    const items = schedule.items;
    try testing.expectEqual(@as(usize, 11), items.len);
    try testing.expectEqual(frame_handlers.getSyntheticHandler(TestFrame, .LT_JUMPI), items[1].opcode_handler);
    try testing.expectEqual(frame_handlers.getSyntheticHandler(TestFrame, .INVALID_JUMP_TARGET), items[8].opcode_handler);
    try testing.expectEqual(@intFromPtr(&items[8]), @intFromPtr(items[2].jump_static.dispatch));
    // The fall-through block is empty: no gas, nothing required, nothing pushed.
    try testing.expectEqual(TestDispatch.JumpDestMetadata.init(0, 0, 0), items[3].jump_dest);
    // The first block needs the two compared items and ends at the JUMPI.
    try testing.expectEqual(@as(i16, 2), items[0].first_block_gas.min_stack);
    try testing.expectEqual(@as(u32, 3 + 3 + 10), items[0].first_block_gas.gas);
}

test "schedule: wide fused operands are stored as the inline limbs of their value" {
    const allocator = testing.allocator;
    const opcode_handlers = frame_handlers.getOpcodeHandlers(TestFrame, &.{});

    const Fused = struct { opcode: u8, variants: [4]OpcodeSynthetic };
    const fused_ops = [_]Fused{
        .{ .opcode = 0x01, .variants = .{ .PUSH_ADD_INLINE, .PUSH_ADD_LIMBS2, .PUSH_ADD_LIMBS3, .PUSH_ADD_LIMBS4 } },
        .{ .opcode = 0x02, .variants = .{ .PUSH_MUL_INLINE, .PUSH_MUL_LIMBS2, .PUSH_MUL_LIMBS3, .PUSH_MUL_LIMBS4 } },
        .{ .opcode = 0x03, .variants = .{ .PUSH_SUB_INLINE, .PUSH_SUB_LIMBS2, .PUSH_SUB_LIMBS3, .PUSH_SUB_LIMBS4 } },
        .{ .opcode = 0x04, .variants = .{ .PUSH_DIV_INLINE, .PUSH_DIV_LIMBS2, .PUSH_DIV_LIMBS3, .PUSH_DIV_LIMBS4 } },
        .{ .opcode = 0x16, .variants = .{ .PUSH_AND_INLINE, .PUSH_AND_LIMBS2, .PUSH_AND_LIMBS3, .PUSH_AND_LIMBS4 } },
        .{ .opcode = 0x17, .variants = .{ .PUSH_OR_INLINE, .PUSH_OR_LIMBS2, .PUSH_OR_LIMBS3, .PUSH_OR_LIMBS4 } },
        .{ .opcode = 0x18, .variants = .{ .PUSH_XOR_INLINE, .PUSH_XOR_LIMBS2, .PUSH_XOR_LIMBS3, .PUSH_XOR_LIMBS4 } },
    };

    var size: u8 = 1;
    while (size <= 32) : (size += 1) {
        // `leading_zeros` zero bytes, then bytes with every bit pattern distinct.
        var leading_zeros: u8 = 0;
        while (leading_zeros < size) : (leading_zeros += 7) {
            var operand_bytes: [32]u8 = @splat(0);
            for (operand_bytes[leading_zeros..size], leading_zeros..) |*byte, index| byte.* = @truncate(0x91 + index * 5);
            var operand: u256 = 0;
            for (operand_bytes[0..size]) |byte| operand = (operand << 8) | byte;
            const limbs = TestDispatch.operandLimbCount(operand);
            try testing.expectEqual((@as(u8, size - leading_zeros) + 7) / 8, limbs);

            for (fused_ops) |fused| {
                // PUSH1 1; PUSHn operand; op; STOP
                var code_buffer: [40]u8 = undefined;
                code_buffer[0..3].* = .{ 0x60, 0x01, 0x5F + size };
                @memcpy(code_buffer[3..][0..size], operand_bytes[0..size]);
                code_buffer[3 + size ..][0..2].* = .{ fused.opcode, 0x00 };
                var bytecode = try DefaultBytecode.init(allocator, code_buffer[0 .. 5 + @as(usize, size)]);
                defer bytecode.deinit();
                var schedule = try TestDispatch.DispatchSchedule.init(allocator, &bytecode, &opcode_handlers, null);
                defer schedule.deinit();
                try testing.expect(schedule.validate());

                // [0] first block  [1..2] PUSH1 1  [3] fused handler  [4..] limbs  then STOP.
                const items = schedule.items;
                const handler = frame_handlers.getSyntheticHandler(TestFrame, fused.variants[limbs - 1]);
                try testing.expectEqual(handler, items[3].opcode_handler);
                var rebuilt: u256 = 0;
                for (0..limbs) |limb| {
                    if (comptime TestDispatch.item_tagged) try testing.expect(items[4 + limb] == .push_inline);
                    rebuilt |= @as(u256, items[4 + limb].push_inline.value) << @intCast(64 * limb);
                }
                try testing.expectEqual(operand, rebuilt);
                try testing.expectEqual(opcode_handlers[0x00], items[4 + @as(usize, limbs)].opcode_handler);
                try testing.expectEqual(@as(usize, 4 + @as(usize, limbs) + 5), items.len);
            }
        }
    }
}

test "schedule: a fused memory offset wider than 64 bits becomes one handler without metadata" {
    const allocator = testing.allocator;
    const opcode_handlers = frame_handlers.getOpcodeHandlers(TestFrame, &.{});
    const trap = frame_handlers.getSyntheticHandler(TestFrame, .PUSH_MEMORY_OUT_OF_BOUNDS);

    const Fused = struct { opcode: u8, inline_handler: OpcodeSynthetic };
    const fused_ops = [_]Fused{
        .{ .opcode = 0x51, .inline_handler = .PUSH_MLOAD_INLINE },
        .{ .opcode = 0x52, .inline_handler = .PUSH_MSTORE_INLINE },
        .{ .opcode = 0x53, .inline_handler = .PUSH_MSTORE8_INLINE },
    };
    for (fused_ops) |fused| {
        // PUSH1 1; PUSH9 2^64; op; PUSH9 0x40; op; STOP. The second offset has a wide
        // immediate but fits 64 bits, so it stays an inline, bounds-checked access.
        const code = [_]u8{ 0x60, 0x01, 0x68, 0x01 } ++ @as([8]u8, @splat(0)) ++ [_]u8{fused.opcode} ++
            [_]u8{0x68} ++ @as([8]u8, @splat(0)) ++ [_]u8{ 0x40, fused.opcode, 0x00 };
        var bytecode = try DefaultBytecode.init(allocator, &code);
        defer bytecode.deinit();
        var schedule = try TestDispatch.DispatchSchedule.init(allocator, &bytecode, &opcode_handlers, null);
        defer schedule.deinit();
        try testing.expect(schedule.validate());

        // [0] first block  [1..2] PUSH1 1  [3] trap  [4..5] inline handler + offset  [6] STOP ...
        const items = schedule.items;
        try testing.expectEqual(trap, items[3].opcode_handler);
        try testing.expectEqual(frame_handlers.getSyntheticHandler(TestFrame, fused.inline_handler), items[4].opcode_handler);
        try testing.expectEqual(@as(u64, 0x40), items[5].push_inline.value);
        try testing.expectEqual(opcode_handlers[0x00], items[6].opcode_handler);
        try testing.expectEqual(@as(usize, 11), items.len);
    }
}

test "schedule: Wave 4 superinstructions fuse, validate, and pretty-print cleanly" {
    const allocator = testing.allocator;
    const opcode_handlers = frame_handlers.getOpcodeHandlers(TestFrame, &.{});

    const Case = struct { code: []const u8, expected: OpcodeSynthetic };
    const cases = [_]Case{
        // COUNTDOWN_JUMPI: PUSH1 1; SWAP1; SUB; DUP1; PUSH1 8; JUMPI; STOP; JUMPDEST; STOP
        .{ .code = &.{ 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x08, 0x57, 0x00, 0x5B, 0x00 }, .expected = .COUNTDOWN_JUMPI },
        // DUP1_ISZERO_JUMPI
        .{ .code = &.{ 0x80, 0x15, 0x60, 0x06, 0x57, 0x00, 0x5B, 0x00 }, .expected = .DUP1_ISZERO_JUMPI },
        // DUPN_ISZERO_JUMPI (DUP3)
        .{ .code = &.{ 0x82, 0x15, 0x60, 0x06, 0x57, 0x00, 0x5B, 0x00 }, .expected = .DUPN_ISZERO_JUMPI },
        // NOT_EQ_JUMPI, LT_ISZERO_JUMPI, GT_ISZERO_JUMPI
        .{ .code = &.{ 0x14, 0x15, 0x60, 0x06, 0x57, 0x00, 0x5B, 0x00 }, .expected = .NOT_EQ_JUMPI },
        .{ .code = &.{ 0x10, 0x15, 0x60, 0x06, 0x57, 0x00, 0x5B, 0x00 }, .expected = .LT_ISZERO_JUMPI },
        .{ .code = &.{ 0x11, 0x15, 0x60, 0x06, 0x57, 0x00, 0x5B, 0x00 }, .expected = .GT_ISZERO_JUMPI },
        // PUSH_SWAP1_{SUB,DIV,MOD}_INLINE
        .{ .code = &.{ 0x60, 0x05, 0x90, 0x03, 0x00 }, .expected = .PUSH_SWAP1_SUB_INLINE },
        .{ .code = &.{ 0x60, 0x05, 0x90, 0x04, 0x00 }, .expected = .PUSH_SWAP1_DIV_INLINE },
        .{ .code = &.{ 0x60, 0x05, 0x90, 0x06, 0x00 }, .expected = .PUSH_SWAP1_MOD_INLINE },
        // SWAP{1,2}_POP, POP{2,3}
        .{ .code = &.{ 0x90, 0x50, 0x00 }, .expected = .SWAP1_POP },
        .{ .code = &.{ 0x91, 0x50, 0x00 }, .expected = .SWAP2_POP },
        .{ .code = &.{ 0x50, 0x50, 0x00 }, .expected = .POP2 },
        .{ .code = &.{ 0x50, 0x50, 0x50, 0x00 }, .expected = .POP3 },
        // PUSH_PUSH_INLINE (second PUSH does not start a higher fusion)
        .{ .code = &.{ 0x60, 0x01, 0x60, 0x02, 0x35, 0x00 }, .expected = .PUSH_PUSH_INLINE },
        // CONST_FOLD3_INLINE (1 << 8) and CONST_FOLD3_WIDE (1 << 160)
        .{ .code = &.{ 0x60, 0x01, 0x60, 0x08, 0x1B, 0x00 }, .expected = .CONST_FOLD3_INLINE },
        .{ .code = &.{ 0x60, 0x01, 0x60, 0xA0, 0x1B, 0x00 }, .expected = .CONST_FOLD3_WIDE },
        // DUP2_MSTORE, ADD_MSTORE, DUP_ADD, PUSH_SAR_INLINE, ISZERO_ISZERO
        .{ .code = &.{ 0x81, 0x52, 0x00 }, .expected = .DUP2_MSTORE },
        .{ .code = &.{ 0x01, 0x52, 0x00 }, .expected = .ADD_MSTORE },
        .{ .code = &.{ 0x82, 0x01, 0x00 }, .expected = .DUP_ADD },
        .{ .code = &.{ 0x60, 0x08, 0x1D, 0x00 }, .expected = .PUSH_SAR_INLINE },
        .{ .code = &.{ 0x15, 0x15, 0x00 }, .expected = .ISZERO_ISZERO },
    };

    for (cases) |case| {
        var bytecode = try DefaultBytecode.init(allocator, case.code);
        defer bytecode.deinit();
        var schedule = try TestDispatch.DispatchSchedule.init(allocator, &bytecode, &opcode_handlers, null);
        defer schedule.deinit();
        try testing.expect(schedule.validate());
        try testing.expectEqual(
            frame_handlers.getSyntheticHandler(TestFrame, case.expected),
            schedule.items[1].opcode_handler,
        );
        const printed = try TestDispatch.pretty_print(allocator, schedule.items, &bytecode);
        defer allocator.free(printed);
        try testing.expect(std.mem.indexOf(u8, printed, @tagName(case.expected)) != null);
    }

    // PUSH_PUSH_INLINE must not steal a second PUSH that starts a higher-priority fusion.
    const no_steal = [_]u8{ 0x60, 0x01, 0x60, 0x05, 0x56, 0x5B, 0x00 };
    var ns_bc = try DefaultBytecode.init(allocator, &no_steal);
    defer ns_bc.deinit();
    var ns_iter = ns_bc.createIterator();
    try testing.expectEqualStrings("push", @tagName((try ns_iter.next()).?));
    try testing.expectEqualStrings("push_jump_fusion", @tagName((try ns_iter.next()).?));
}

test "schedule: DUP_*_REPEAT fusions detect arbitrary lengths, depths 1..16, validate, and pretty-print" {
    const allocator = testing.allocator;
    const opcode_handlers = frame_handlers.getOpcodeHandlers(TestFrame, &.{});

    const PairSpec = struct { op: u8, expected: OpcodeSynthetic, pair_gas: u32 };
    const pair_specs = [_]PairSpec{
        .{ .op = 0x01, .expected = .DUP_ADD_REPEAT, .pair_gas = 6 },
        .{ .op = 0x02, .expected = .DUP_MUL_REPEAT, .pair_gas = 8 },
        .{ .op = 0x03, .expected = .DUP_SUB_REPEAT, .pair_gas = 6 },
        .{ .op = 0x16, .expected = .DUP_AND_REPEAT, .pair_gas = 6 },
        .{ .op = 0x17, .expected = .DUP_OR_REPEAT, .pair_gas = 6 },
        .{ .op = 0x18, .expected = .DUP_XOR_REPEAT, .pair_gas = 6 },
    };
    const counts = [_]usize{ 2, 3, 7, 8, 9, 15, 16, 17, 33, 500 };

    for (pair_specs) |spec| {
        for ([_]u8{ 1, 2, 8, 16 }) |dup_n| {
            const dup_op: u8 = 0x7F + dup_n;
            for (counts) |count| {
                const code = try allocator.alloc(u8, count * 2 + 1);
                defer allocator.free(code);
                for (0..count) |i| {
                    code[i * 2] = dup_op;
                    code[i * 2 + 1] = spec.op;
                }
                code[count * 2] = 0x00;

                var bytecode = try DefaultBytecode.init(allocator, code);
                defer bytecode.deinit();
                var schedule = try TestDispatch.DispatchSchedule.init(allocator, &bytecode, &opcode_handlers, null);
                defer schedule.deinit();
                var single_pass = try TestDispatch.initFromCode(DefaultBytecode, allocator, code, &opcode_handlers);
                defer single_pass.deinit();

                try testing.expect(schedule.validate());
                try testing.expect(single_pass.validate());
                try testing.expectEqual(schedule.items.len, single_pass.items.len);
                // [0] first_block_gas, [1] handler, [2] packed meta, [3] STOP, [4] impl STOP, [5] INVALID_JUMP, [6..7] STOPs
                try testing.expectEqual(@as(usize, 8), schedule.items.len);
                try testing.expectEqual(@as(u32, @intCast(count)) * spec.pair_gas, schedule.items[0].first_block_gas.gas);
                try testing.expectEqual(@as(i16, dup_n), schedule.items[0].first_block_gas.min_stack);
                try testing.expectEqual(@as(i16, 1), schedule.items[0].first_block_gas.max_stack);
                try testing.expectEqual(
                    frame_handlers.getSyntheticHandler(TestFrame, spec.expected),
                    schedule.items[1].opcode_handler,
                );
                const expected_meta: u64 = (@as(u64, @intCast(count)) << 8) | dup_n;
                try testing.expectEqual(expected_meta, schedule.items[2].push_inline.value);
                try testing.expectEqual(expected_meta, single_pass.items[2].push_inline.value);

                if (count == 2 or count == 17) {
                    const printed = try TestDispatch.pretty_print(allocator, schedule.items, &bytecode);
                    defer allocator.free(printed);
                    try testing.expect(std.mem.indexOf(u8, printed, @tagName(spec.expected)) != null);
                }
            }
        }
    }

    // DUP_SWAP1_SUB_REPEAT across depths 1, 2, 16 and counts 2, 3, 17, 200.
    for ([_]u8{ 1, 2, 16 }) |dup_n| {
        const dup_op: u8 = 0x7F + dup_n;
        for ([_]usize{ 2, 3, 17, 200 }) |count| {
            const code = try allocator.alloc(u8, count * 3 + 1);
            defer allocator.free(code);
            for (0..count) |i| {
                code[i * 3] = dup_op;
                code[i * 3 + 1] = 0x90;
                code[i * 3 + 2] = 0x03;
            }
            code[count * 3] = 0x00;

            var bytecode = try DefaultBytecode.init(allocator, code);
            defer bytecode.deinit();
            var schedule = try TestDispatch.DispatchSchedule.init(allocator, &bytecode, &opcode_handlers, null);
            defer schedule.deinit();
            var single_pass = try TestDispatch.initFromCode(DefaultBytecode, allocator, code, &opcode_handlers);
            defer single_pass.deinit();

            try testing.expect(schedule.validate());
            try testing.expect(single_pass.validate());
            try testing.expectEqual(@as(usize, 8), schedule.items.len);
            try testing.expectEqual(@as(u32, @intCast(count)) * 9, schedule.items[0].first_block_gas.gas);
            try testing.expectEqual(@as(i16, dup_n), schedule.items[0].first_block_gas.min_stack);
            try testing.expectEqual(@as(i16, 1), schedule.items[0].first_block_gas.max_stack);
            try testing.expectEqual(
                frame_handlers.getSyntheticHandler(TestFrame, .DUP_SWAP1_SUB_REPEAT),
                schedule.items[1].opcode_handler,
            );
            const expected_meta: u64 = (@as(u64, @intCast(count)) << 8) | dup_n;
            try testing.expectEqual(expected_meta, schedule.items[2].push_inline.value);
            try testing.expectEqual(expected_meta, single_pass.items[2].push_inline.value);
            if (count == 2) {
                const printed = try TestDispatch.pretty_print(allocator, schedule.items, &bytecode);
                defer allocator.free(printed);
                try testing.expect(std.mem.indexOf(u8, printed, "DUP_SWAP1_SUB_REPEAT") != null);
            }
        }
    }
}

test "schedule: single DUP pairs stay single-pair/plain, and block boundaries or PUSH data never fuse across" {
    const allocator = testing.allocator;
    const opcode_handlers = frame_handlers.getOpcodeHandlers(TestFrame, &.{});

    // k=1 preserves DUP_ADD, DUP_AND, and plain handlers for MUL/SUB/OR/XOR/SWAP1+SUB.
    {
        const code = [_]u8{ 0x81, 0x01, 0x81, 0x16, 0x81, 0x02, 0x81, 0x90, 0x03, 0x00 };
        var bytecode = try DefaultBytecode.init(allocator, &code);
        defer bytecode.deinit();
        var iter = bytecode.createIterator();
        try testing.expectEqualStrings("dup_add", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("dup_and", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("regular", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("regular", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("regular", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("regular", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("regular", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("stop", @tagName((try iter.next()).?));
    }

    // JUMPDEST and GAS split repeated runs cleanly; PUSH4 bytes mimicking DUP2 ADD DUP2 ADD do not fuse.
    {
        const code = [_]u8{
            0x63, 0x81, 0x01, 0x81, 0x01, // PUSH4 0x81018101
            0x81, 0x01, 0x81, 0x01, // DUP_ADD_REPEAT(2, 2)
            0x5B, // JUMPDEST
            0x81, 0x01, 0x81, 0x01, 0x81, 0x01, // DUP_ADD_REPEAT(2, 3)
            0x5A, // GAS
            0x81, 0x01, // single DUP_ADD
            0x81, 0x52, // DUP2_MSTORE
            0x00,
        };
        var bytecode = try DefaultBytecode.init(allocator, &code);
        defer bytecode.deinit();
        var iter = bytecode.createIterator();
        try testing.expectEqualStrings("push", @tagName((try iter.next()).?));
        const r1 = (try iter.next()).?;
        try testing.expectEqual(@as(u8, 2), r1.dup_add_repeat.dup_n);
        try testing.expectEqual(@as(u32, 2), r1.dup_add_repeat.count);
        try testing.expectEqualStrings("jumpdest", @tagName((try iter.next()).?));
        const r2 = (try iter.next()).?;
        try testing.expectEqual(@as(u8, 2), r2.dup_add_repeat.dup_n);
        try testing.expectEqual(@as(u32, 3), r2.dup_add_repeat.count);
        try testing.expectEqualStrings("regular", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("dup_add", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("dup2_mstore", @tagName((try iter.next()).?));
        try testing.expectEqualStrings("stop", @tagName((try iter.next()).?));

        var schedule = try TestDispatch.DispatchSchedule.init(allocator, &bytecode, &opcode_handlers, null);
        defer schedule.deinit();
        try testing.expect(schedule.validate());
    }

    // Selective FusionProfile: DUP_ADD_REPEAT only vs DUP_ADD only vs legacy.
    {
        const only_repeat = comptime evm.FusionProfile{ .mask = evm.FusionMask.initMany(&.{.DUP_ADD_REPEAT}) };
        const only_single = comptime evm.FusionProfile{ .mask = evm.FusionMask.initMany(&.{.DUP_ADD}) };
        const code = [_]u8{ 0x81, 0x01, 0x81, 0x01, 0x5B, 0x81, 0x01, 0x00 };

        const RepeatBc = evm.Bytecode(.{ .max_bytecode_size = size_limit, .fusion_profile = only_repeat });
        var r_bc = try RepeatBc.init(allocator, &code);
        defer r_bc.deinit();
        var r_it = r_bc.createIterator();
        try testing.expectEqualStrings("dup_add_repeat", @tagName((try r_it.next()).?));
        try testing.expectEqualStrings("jumpdest", @tagName((try r_it.next()).?));
        try testing.expectEqualStrings("regular", @tagName((try r_it.next()).?));
        try testing.expectEqualStrings("regular", @tagName((try r_it.next()).?));

        const SingleBc = evm.Bytecode(.{ .max_bytecode_size = size_limit, .fusion_profile = only_single });
        var s_bc = try SingleBc.init(allocator, &code);
        defer s_bc.deinit();
        var s_it = s_bc.createIterator();
        try testing.expectEqualStrings("dup_add", @tagName((try s_it.next()).?));
        try testing.expectEqualStrings("dup_add", @tagName((try s_it.next()).?));
        try testing.expectEqualStrings("jumpdest", @tagName((try s_it.next()).?));
        try testing.expectEqualStrings("dup_add", @tagName((try s_it.next()).?));
    }
}

test "PUSH_DUP1_INLINE defers to both repeat shapes in either schedule builder" {
    const allocator = testing.allocator;
    const opcode_handlers = frame_handlers.getOpcodeHandlers(TestFrame, &.{});
    const pair = [_]u8{ 0x60, 7, 0x80, 0x01, 0x80, 0x01, 0x00 };
    const triple = [_]u8{ 0x67, 1, 2, 3, 4, 5, 6, 7, 8, 0x80, 0x90, 0x03, 0x80, 0x90, 0x03, 0x00 };
    inline for (.{ &pair, &triple }, .{ OpcodeSynthetic.DUP_ADD_REPEAT, OpcodeSynthetic.DUP_SWAP1_SUB_REPEAT }) |code, op| {
        var bytecode = try DefaultBytecode.init(allocator, code);
        defer bytecode.deinit();
        var iter = bytecode.createIterator();
        try testing.expectEqualStrings("push", @tagName((try iter.next()).?));
        const run = (try iter.next()).?;
        try testing.expectEqualStrings(if (op == .DUP_ADD_REPEAT) "dup_add_repeat" else "dup_swap1_sub_repeat", @tagName(run));
        try testing.expectEqualStrings("stop", @tagName((try iter.next()).?));
        var schedule = try TestDispatch.DispatchSchedule.init(allocator, &bytecode, &opcode_handlers, null);
        defer schedule.deinit();
        var single = try TestDispatch.initFromCode(DefaultBytecode, allocator, code, &opcode_handlers);
        defer single.deinit();
        inline for (.{ schedule.items, single.items }) |items| {
            try testing.expectEqual(frame_handlers.getSyntheticHandler(TestFrame, op), items[3].opcode_handler);
            try testing.expectEqual(@as(u64, 0x201), items[4].push_inline.value);
        }
    }
}
