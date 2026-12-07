//! Gas, stack-bound and wide-operand tests for the superinstructions.
//!
//! Fused handlers charge no gas and check no stack bound of their own: the basic
//! block that contains them does, from the unfused instruction stream. These tests
//! pin that a fused build runs out of gas, underflows and overflows exactly where the
//! unfused build does, and that operands of every PUSH9..PUSH32 width are read back
//! from their inline limbs unchanged.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const Address = primitives.Address;
const validating: evm.TracerConfig = .{ .enabled = true, .enable_validation = true };

const FusedVm = evm.Evm(.{ .fusion_profile = .all });
const PlainVm = evm.Evm(.{ .enable_fusion = false });
const TracedVm = evm.Evm(.{ .fusion_profile = .all, .tracer_config = validating });

const tx: evm.TransactionContext = .{ .gas_limit = 16_000_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 };

test "gas: a program of every new fusion runs out of gas exactly where the unfused one does" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xC1)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xD1)) };

    const code = [_]u8{ 0x5F, 0x35 } ++ // 00 x = calldata word 0
        [_]u8{0x73} ++ @as([20]u8, @splat(0xFF)) ++ [_]u8{0x16} ++ // 02 AND_MASK160
        [_]u8{ 0x60, 0x04, 0x1B, 0x60, 0x02, 0x1C } ++ // 18 PUSH1 4 SHL; PUSH1 2 SHR
        [_]u8{0x7F} ++ @as([32]u8, @splat(0x5A)) ++ [_]u8{0x01} ++ // 1e PUSH32 ADD
        [_]u8{0x6F} ++ @as([16]u8, @splat(0xC3)) ++ [_]u8{0x18} ++ // 40 PUSH16 XOR
        [_]u8{ 0x80, 0x60, 0x20, 0x35, 0x11 } ++ // 52 DUP1; b = calldata word 1; GT
        [_]u8{ 0x61, 0x00, 0x5E, 0x57 } ++ //       57 PUSH2 0x005e JUMPI
        [_]u8{ 0x5F, 0x5F, 0x52 } ++ //             5b PUSH0; PUSH0 MSTORE
        [_]u8{0x5B} ++ //                           5e JUMPDEST
        [_]u8{ 0x5F, 0x51, 0x50 } ++ //             5f PUSH0 MLOAD; POP
        [_]u8{ 0x61, 0x01, 0x00, 0x52 } ++ //       62 PUSH2 0x0100 MSTORE
        [_]u8{ 0x60, 0x20, 0x5F, 0xF3 }; //         66 RETURN(0, 32)
    try std.testing.expectEqual(@as(u8, 0x5B), code[0x5E]);

    // Calldata word 1 decides whether the GT branch is taken.
    for ([_]u256{ 0, std.math.maxInt(u256) }) |second_word| {
        var calldata: [64]u8 = undefined;
        std.mem.writeInt(u256, calldata[0..32], 0x1234_5678_9abc_def0, .big);
        std.mem.writeInt(u256, calldata[32..64], second_word, .big);

        // Gas the whole call uses (intrinsic gas included) when it has plenty.
        var used: u64 = 0;
        {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var account = evm.Account.zero();
            account.code_hash = try db.set_code(&code);
            try db.set_account(target.bytes, account);
            var vm = try PlainVm.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
            defer vm.deinit();
            var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &calldata, .gas = 100_000 } });
            defer result.deinit(allocator);
            try std.testing.expect(result.success);
            used = 100_000 - result.gas_left;
        }

        // Sweep the limit across every block of the program: both builds succeed from
        // exactly `used` on, with the same gas left, and fail below it with none.
        var gas: u64 = used - 90;
        while (gas <= used + 4) : (gas += 1) {
            var success: [2]bool = undefined;
            var gas_left: [2]u64 = undefined;
            var output_len: [2]usize = undefined;
            inline for (.{ FusedVm, PlainVm }, 0..) |VmType, index| {
                var db = evm.Database.init(allocator);
                defer db.deinit();
                var account = evm.Account.zero();
                account.code_hash = try db.set_code(&code);
                try db.set_account(target.bytes, account);
                var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                defer vm.deinit();
                var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &calldata, .gas = gas } });
                defer result.deinit(allocator);
                success[index] = result.success;
                gas_left[index] = result.gas_left;
                output_len[index] = result.output.len;
            }
            try std.testing.expectEqual(success[1], success[0]);
            try std.testing.expectEqual(gas_left[1], gas_left[0]);
            try std.testing.expectEqual(output_len[1], output_len[0]);
            try std.testing.expectEqual(gas >= used, success[0]);
            try std.testing.expectEqual(if (gas >= used) gas - used else 0, gas_left[0]);
        }

        // The traced build agrees with MinimalEvm at the exact limit and one below it.
        for ([_]u64{ used - 1, used }) |limit| {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var account = evm.Account.zero();
            account.code_hash = try db.set_code(&code);
            try db.set_account(target.bytes, account);
            var vm = try TracedVm.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
            defer vm.deinit();
            var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &calldata, .gas = limit } });
            defer result.deinit(allocator);
            try std.testing.expectEqual(limit == used, result.success);
            try std.testing.expectEqual(@as(u64, 0), result.gas_left);
            try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
        }
    }
}

test "stack bounds: fused sequences underflow and overflow at block entry like the unfused ones" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xC2)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xD2)) };

    const full = @as([1024]u8, @splat(0x5F)); // 1024 PUSH0: a full stack
    const almost = @as([1023]u8, @splat(0x5F));
    const Program = struct { code: []const u8, succeeds: bool };
    const programs = [_]Program{
        // Underflow: each sequence needs more items than the stack holds.
        .{ .code = &.{ 0x60, 0x01, 0x14, 0x60, 0x07, 0x57, 0x00, 0x5B, 0x00 }, .succeeds = false }, // EQ on one item
        .{ .code = &.{ 0x10, 0x60, 0x05, 0x57, 0x00, 0x5B, 0x00 }, .succeeds = false }, // LT on none
        .{ .code = &.{ 0x60, 0x01, 0x1B, 0x00 }, .succeeds = false }, // PUSH1 SHL on none
        .{ .code = &.{ 0x60, 0xE0, 0x1C, 0x00 }, .succeeds = false }, // PUSH1 SHR on none
        .{ .code = &([_]u8{0x73} ++ @as([20]u8, @splat(0xFF)) ++ [_]u8{ 0x16, 0x00 }), .succeeds = false }, // mask on none
        .{ .code = &([_]u8{0x7F} ++ @as([32]u8, @splat(0xFF)) ++ [_]u8{ 0x01, 0x00 }), .succeeds = false }, // wide ADD on none
        .{ .code = &([_]u8{0x6F} ++ @as([16]u8, @splat(0xFF)) ++ [_]u8{ 0x01, 0x80, 0x00 }), .succeeds = false }, // wide ADD DUP1
        .{ .code = &.{ 0x5F, 0x52, 0x00 }, .succeeds = false }, // PUSH0 MSTORE on none
        .{ .code = &.{ 0x5F, 0x01, 0x00 }, .succeeds = false }, // PUSH0 ADD on none
        // Overflow: the PUSH inside the fusion is the 1025th item.
        .{ .code = &(full ++ [_]u8{ 0x60, 0xE0, 0x1C, 0x00 }), .succeeds = false },
        .{ .code = &(full ++ [_]u8{ 0x5F, 0x51, 0x00 }), .succeeds = false },
        .{ .code = &(full ++ [_]u8{0x73} ++ @as([20]u8, @splat(0xFF)) ++ [_]u8{ 0x16, 0x00 }), .succeeds = false },
        .{ .code = &(full ++ [_]u8{0x7F} ++ @as([32]u8, @splat(0xFF)) ++ [_]u8{ 0x16, 0x00 }), .succeeds = false },
        .{ .code = &(full ++ [_]u8{ 0x5F, 0x01, 0x80, 0x00 }), .succeeds = false },
        // One item fewer: the same sequences peak at exactly 1024 items.
        .{ .code = &(almost ++ [_]u8{ 0x60, 0xE0, 0x1C, 0x00 }), .succeeds = true },
        .{ .code = &(almost ++ [_]u8{ 0x5F, 0x51, 0x00 }), .succeeds = true },
        .{ .code = &(almost ++ [_]u8{0x73} ++ @as([20]u8, @splat(0xFF)) ++ [_]u8{ 0x16, 0x00 }), .succeeds = true },
        .{ .code = &(almost ++ [_]u8{0x7F} ++ @as([32]u8, @splat(0xFF)) ++ [_]u8{ 0x16, 0x00 }), .succeeds = true },
        // A full stack: EQ frees one slot before the PUSH, so the fused branch fits.
        // 0x0400 EQ; PUSH2 0x0406; JUMPI; STOP; JUMPDEST; STOP.
        .{ .code = &(full ++ [_]u8{ 0x14, 0x61, 0x04, 0x06, 0x57, 0x00, 0x5B, 0x00 }), .succeeds = true },
    };

    for (programs) |program| {
        var gas_left: [3]u64 = undefined;
        inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, index| {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var account = evm.Account.zero();
            account.code_hash = try db.set_code(program.code);
            try db.set_account(target.bytes, account);
            var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
            defer vm.deinit();
            var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
            defer result.deinit(allocator);

            try std.testing.expectEqual(program.succeeds, result.success);
            if (!program.succeeds) try std.testing.expectEqual(@as(u64, 0), result.gas_left);
            try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
            gas_left[index] = result.gas_left;
        }
        try std.testing.expectEqual(gas_left[1], gas_left[0]);
        try std.testing.expectEqual(gas_left[1], gas_left[2]);
    }
}

test "wide operands: PUSH9..PUSH32 fused with ADD, MUL, SUB, DIV, AND, OR and XOR" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xC3)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xD3)) };

    const stack_values = [_]u256{
        0x0123456789abcdef_fedcba9876543210_0f1e2d3c4b5a6978_8796a5b4c3d2e1f0,
        std.math.maxInt(u256),
        3,
        0,
    };

    var size: u8 = 9;
    while (size <= 32) : (size += 1) {
        // An operand with a non-zero top byte, so it needs every limb of its width class.
        var operand_bytes: [32]u8 = undefined;
        for (operand_bytes[0..size], 0..) |*byte, index| byte.* = @truncate(0x81 + index * 37 + size);
        var operand: u256 = 0;
        for (operand_bytes[0..size]) |byte| operand = (operand << 8) | byte;

        for ([_]u8{ 0x01, 0x02, 0x03, 0x04, 0x16, 0x17, 0x18 }) |opcode| {
            // x = calldata word 0; PUSHn operand; op; return the result.
            var code_buffer: [48]u8 = undefined;
            code_buffer[0..3].* = .{ 0x5F, 0x35, 0x5F + size };
            @memcpy(code_buffer[3..][0..size], operand_bytes[0..size]);
            code_buffer[3 + size ..][0..7].* = .{ opcode, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
            const code = code_buffer[0 .. 10 + @as(usize, size)];

            var gas_left: [3][stack_values.len]u64 = undefined;
            inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, vm_index| {
                var db = evm.Database.init(allocator);
                defer db.deinit();
                var account = evm.Account.zero();
                account.code_hash = try db.set_code(code);
                try db.set_account(target.bytes, account);
                var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                defer vm.deinit();

                for (stack_values, 0..) |below, value_index| {
                    // The pushed operand is the top item, `below` the second.
                    const expected: u256 = switch (opcode) {
                        0x01 => operand +% below,
                        0x02 => operand *% below,
                        0x03 => operand -% below,
                        0x04 => if (below == 0) 0 else operand / below,
                        0x16 => operand & below,
                        0x17 => operand | below,
                        else => operand ^ below,
                    };
                    var calldata: [32]u8 = undefined;
                    std.mem.writeInt(u256, &calldata, below, .big);
                    var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &calldata, .gas = 100_000 } });
                    defer result.deinit(allocator);
                    try std.testing.expect(result.success);
                    try std.testing.expectEqual(expected, std.mem.readInt(u256, result.output[0..32], .big));
                    gas_left[vm_index][value_index] = result.gas_left;
                }
                try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
            }
            try std.testing.expectEqualSlices(u64, &gas_left[1], &gas_left[0]);
            try std.testing.expectEqualSlices(u64, &gas_left[1], &gas_left[2]);
        }
    }
}

test "wide operands: PUSH9..PUSH32 fused with ADD DUP1, and wide immediates with small values" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xC4)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xD4)) };

    const below: u256 = 0xfedcba9876543210_0123456789abcdef_ffffffffffffffff_8000000000000001;
    var calldata: [32]u8 = undefined;
    std.mem.writeInt(u256, &calldata, below, .big);

    var size: u8 = 9;
    while (size <= 32) : (size += 1) {
        // Two operands per width: one that fills it and one whose leading bytes are
        // zero, which the schedule stores in fewer limbs.
        for ([_]bool{ true, false }) |fills_width| {
            var operand_bytes: [32]u8 = @splat(0);
            const first: usize = if (fills_width) 0 else size - 3;
            for (operand_bytes[first..size], first..) |*byte, index| byte.* = @truncate(0xF1 + index * 11);
            var operand: u256 = 0;
            for (operand_bytes[0..size]) |byte| operand = (operand << 8) | byte;

            // x; PUSHn operand; ADD; DUP1; MSTORE(0, sum); MSTORE(0x20, sum); RETURN(0, 64)
            var code_buffer: [56]u8 = undefined;
            code_buffer[0..3].* = .{ 0x5F, 0x35, 0x5F + size };
            @memcpy(code_buffer[3..][0..size], operand_bytes[0..size]);
            code_buffer[3 + size ..][0..11].* = .{ 0x01, 0x80, 0x5F, 0x52, 0x60, 0x20, 0x52, 0x60, 0x40, 0x5F, 0xF3 };
            const code = code_buffer[0 .. 14 + @as(usize, size)];

            var gas_left: [3]u64 = undefined;
            inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, index| {
                var db = evm.Database.init(allocator);
                defer db.deinit();
                var account = evm.Account.zero();
                account.code_hash = try db.set_code(code);
                try db.set_account(target.bytes, account);
                var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                defer vm.deinit();
                var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &calldata, .gas = 100_000 } });
                defer result.deinit(allocator);

                try std.testing.expect(result.success);
                try std.testing.expectEqual(@as(usize, 64), result.output.len);
                try std.testing.expectEqual(operand +% below, std.mem.readInt(u256, result.output[0..32], .big));
                try std.testing.expectEqual(operand +% below, std.mem.readInt(u256, result.output[32..64], .big));
                try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                gas_left[index] = result.gas_left;
            }
            try std.testing.expectEqual(gas_left[1], gas_left[0]);
            try std.testing.expectEqual(gas_left[1], gas_left[2]);
        }
    }
}

test "memory fusions: an offset wider than 64 bits halts like the unfused MLOAD, MSTORE and MSTORE8" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xC5)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xD5)) };

    for ([_]u8{ 0x51, 0x52, 0x53 }) |opcode| {
        var size: u8 = 8;
        while (size <= 32) : (size += 1) {
            // Three offsets per width: every byte set (out of range for every width,
            // PUSH8 included), only the top byte set, and a small in-range offset.
            for ([_]u8{ 0, 1, 2 }) |shape| {
                var offset_bytes: [32]u8 = @splat(0);
                switch (shape) {
                    0 => @memset(offset_bytes[0..size], 0xFF),
                    1 => offset_bytes[0] = 0x01,
                    else => offset_bytes[size - 1] = 0x40,
                }
                // PUSH1 0x2a (the value to store); PUSHn offset; op; STOP
                var code_buffer: [40]u8 = undefined;
                code_buffer[0..3].* = .{ 0x60, 0x2A, 0x5F + size };
                @memcpy(code_buffer[3..][0..size], offset_bytes[0..size]);
                code_buffer[3 + size ..][0..2].* = .{ opcode, 0x00 };
                const code = code_buffer[0 .. 5 + @as(usize, size)];

                var gas_left: [3]u64 = undefined;
                inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, index| {
                    var db = evm.Database.init(allocator);
                    defer db.deinit();
                    var account = evm.Account.zero();
                    account.code_hash = try db.set_code(code);
                    try db.set_account(target.bytes, account);
                    var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                    defer vm.deinit();
                    var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
                    defer result.deinit(allocator);

                    try std.testing.expectEqual(shape == 2, result.success);
                    if (shape != 2) try std.testing.expectEqual(@as(u64, 0), result.gas_left);
                    try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                    gas_left[index] = result.gas_left;
                }
                try std.testing.expectEqual(gas_left[1], gas_left[0]);
                try std.testing.expectEqual(gas_left[1], gas_left[2]);
            }
        }
    }
}
