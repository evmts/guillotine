//! Execution tests for the superinstructions: PUSH0 fusions, AND_MASK160,
//! PUSH_SHL_INLINE / PUSH_SHR_INLINE and EQ/LT/GT_JUMPI.
//!
//! Every program runs on an EVM with fusion, one without, and one with the tracer
//! validating each step against MinimalEvm. All three must agree on success, gas and
//! output, and the tracer must record no failed check.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const Address = primitives.Address;
const validating: evm.TracerConfig = .{ .enabled = true, .enable_validation = true };

const FusedVm = evm.Evm(.{ .fusion_profile = .all });
const PlainVm = evm.Evm(.{ .enable_fusion = false });
const TracedVm = evm.Evm(.{ .fusion_profile = .all, .tracer_config = validating });

const LondonFusedVm = evm.Evm(.{ .eips = .{ .hardfork = .LONDON }, .fusion_profile = .all });
const LondonPlainVm = evm.Evm(.{ .eips = .{ .hardfork = .LONDON }, .enable_fusion = false });
const LondonTracedVm = evm.Evm(.{ .eips = .{ .hardfork = .LONDON }, .fusion_profile = .all, .tracer_config = validating });
const ByzantiumFusedVm = evm.Evm(.{ .eips = .{ .hardfork = .BYZANTIUM }, .fusion_profile = .all });
const ByzantiumPlainVm = evm.Evm(.{ .eips = .{ .hardfork = .BYZANTIUM }, .enable_fusion = false });
const ByzantiumTracedVm = evm.Evm(.{ .eips = .{ .hardfork = .BYZANTIUM }, .fusion_profile = .all, .tracer_config = validating });

const tx: evm.TransactionContext = .{ .gas_limit = 16_000_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 };
const address_mask: u256 = (1 << 160) - 1;

test "AND_MASK160 equals PUSH20 mask AND for all-ones, zero, high-bit and address inputs" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA1)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB1)) };

    // x = calldata word 0; x & (2^160 - 1); return it. The mask is pushed once as
    // PUSH20 and once as PUSH32 with twelve leading zero bytes.
    const tail = [_]u8{ 0x16, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    const push20 = [_]u8{ 0x5F, 0x35, 0x73 } ++ @as([20]u8, @splat(0xFF)) ++ tail;
    const push32 = [_]u8{ 0x5F, 0x35, 0x7F } ++ @as([12]u8, @splat(0)) ++ @as([20]u8, @splat(0xFF)) ++ tail;
    const inputs = [_]u256{
        0,
        1,
        address_mask,
        address_mask + 1,
        std.math.maxInt(u256),
        @as(u256, 1) << 255,
        @as(u256, 0xFFFF_FFFF) << 128,
        @as(u256, 0xFFFF_FFFF_0000_0000) << 128,
        0xdeadbeef_00000000_11111111_22222222_33333333_44444444_55555555_66666666,
    };

    for ([_][]const u8{ &push20, &push32 }) |code| {
        for (inputs) |input| {
            var calldata: [32]u8 = undefined;
            std.mem.writeInt(u256, &calldata, input, .big);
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
                try std.testing.expectEqual(@as(usize, 32), result.output.len);
                try std.testing.expectEqual(input & address_mask, std.mem.readInt(u256, result.output[0..32], .big));
                try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                gas_left[index] = result.gas_left;
            }
            try std.testing.expectEqual(gas_left[1], gas_left[0]);
            try std.testing.expectEqual(gas_left[1], gas_left[2]);
        }
    }
}

test "PUSH1 SHL and SHR shift exactly for 0, 1, limb boundaries, 0xe0 and 0xff" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA2)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB2)) };

    const shifts = [_]u8{ 0, 1, 7, 8, 0x3F, 0x40, 0x41, 0x7F, 0x80, 0xBF, 0xC0, 0xE0, 0xFE, 0xFF };
    const inputs = [_]u256{
        1,
        std.math.maxInt(u256),
        @as(u256, 1) << 255,
        0x0123456789abcdef_fedcba9876543210_0f1e2d3c4b5a6978_8796a5b4c3d2e1f0,
        @as(u256, 0xa9059cbb) << 224,
    };

    for ([_]u8{ 0x1B, 0x1C }) |shift_opcode| {
        for (shifts) |shift| {
            // x = calldata word 0; PUSH1 shift; SHL or SHR; return the result.
            const code = [_]u8{ 0x5F, 0x35, 0x60, shift, shift_opcode, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
            for (inputs) |input| {
                const expected = if (shift_opcode == 0x1B) input << shift else input >> shift;
                var calldata: [32]u8 = undefined;
                std.mem.writeInt(u256, &calldata, input, .big);
                var gas_left: [3]u64 = undefined;
                inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, index| {
                    var db = evm.Database.init(allocator);
                    defer db.deinit();
                    var account = evm.Account.zero();
                    account.code_hash = try db.set_code(&code);
                    try db.set_account(target.bytes, account);
                    var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                    defer vm.deinit();
                    var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &calldata, .gas = 100_000 } });
                    defer result.deinit(allocator);

                    try std.testing.expect(result.success);
                    try std.testing.expectEqual(expected, std.mem.readInt(u256, result.output[0..32], .big));
                    try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                    gas_left[index] = result.gas_left;
                }
                try std.testing.expectEqual(gas_left[1], gas_left[0]);
                try std.testing.expectEqual(gas_left[1], gas_left[2]);
            }
        }
    }
}

test "PUSH0 shifts by zero and a PUSH2 shift of 256 or more gives zero" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA3)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB3)) };

    const input: u256 = 0x8000000000000000_0000000000000001_ffffffffffffffff_0123456789abcdef;
    var calldata: [32]u8 = undefined;
    std.mem.writeInt(u256, &calldata, input, .big);
    const tail = [_]u8{ 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    const Program = struct { code: []const u8, expected: u256 };
    const programs = [_]Program{
        // PUSH0 SHL and PUSH0 SHR are fused with a shift of zero.
        .{ .code = &([_]u8{ 0x5F, 0x35, 0x5F, 0x1B } ++ tail), .expected = input },
        .{ .code = &([_]u8{ 0x5F, 0x35, 0x5F, 0x1C } ++ tail), .expected = input },
        // PUSH2 is never fused with a shift: 0x0100 and 0xffff clear the word, 0x00ff does not.
        .{ .code = &([_]u8{ 0x5F, 0x35, 0x61, 0x01, 0x00, 0x1B } ++ tail), .expected = 0 },
        .{ .code = &([_]u8{ 0x5F, 0x35, 0x61, 0x01, 0x00, 0x1C } ++ tail), .expected = 0 },
        .{ .code = &([_]u8{ 0x5F, 0x35, 0x61, 0xFF, 0xFF, 0x1C } ++ tail), .expected = 0 },
        .{ .code = &([_]u8{ 0x5F, 0x35, 0x61, 0x00, 0xFF, 0x1B } ++ tail), .expected = input << 255 },
        .{ .code = &([_]u8{ 0x5F, 0x35, 0x61, 0x00, 0xFF, 0x1C } ++ tail), .expected = input >> 255 },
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
            var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &calldata, .gas = 100_000 } });
            defer result.deinit(allocator);

            try std.testing.expect(result.success);
            try std.testing.expectEqual(program.expected, std.mem.readInt(u256, result.output[0..32], .big));
            try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
            gas_left[index] = result.gas_left;
        }
        try std.testing.expectEqual(gas_left[1], gas_left[0]);
        try std.testing.expectEqual(gas_left[1], gas_left[2]);
    }
}

test "EQ, LT and GT + PUSH + JUMPI branch exactly like the unfused sequence and pop two items" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA4)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB4)) };

    const high: u256 = @as(u256, 1) << 192;
    const pairs = [_][2]u256{
        .{ 0, 0 },
        .{ 0, 1 },
        .{ 1, 0 },
        .{ 5, 5 },
        .{ high, high },
        .{ high, high + 1 },
        .{ high + 1, high },
        // Equal low limbs, different high limbs, and the reverse.
        .{ high | 7, (high << 1) | 7 },
        .{ (@as(u256, 1) << 64) | 9, (@as(u256, 1) << 64) | 8 },
        .{ @as(u256, 1) << 128, @as(u256, 1) << 64 },
        .{ std.math.maxInt(u256), std.math.maxInt(u256) },
        .{ std.math.maxInt(u256), std.math.maxInt(u256) - 1 },
        .{ std.math.maxInt(u64), @as(u256, 1) << 64 },
    };

    for ([_]u8{ 0x10, 0x11, 0x14 }) |compare| {
        // Stack: sentinel 0x77, b = calldata word 1, a = calldata word 0 (top).
        // compare; PUSH1 0x16; JUMPI. Both exits return a marker and the item left on
        // the stack, which must be the sentinel.
        const code = [_]u8{
            0x60, 0x77, 0x60, 0x20, 0x35, 0x5F, 0x35, // 00
            compare, 0x60, 0x16, 0x57, //                 07
            0x60, 0xAA, 0x5F, 0x52, 0x60, 0x20, 0x52, 0x60, 0x40, 0x5F, 0xF3, // 0b
            0x5B, //                                      16
            0x60, 0xBB, 0x5F, 0x52, 0x60, 0x20, 0x52, 0x60, 0x40, 0x5F, 0xF3, // 17
        };
        try std.testing.expectEqual(@as(u8, 0x5B), code[0x16]);

        for (pairs) |pair| {
            const top = pair[0];
            const second = pair[1];
            const taken = switch (compare) {
                0x10 => top < second,
                0x11 => top > second,
                else => top == second,
            };
            var calldata: [64]u8 = undefined;
            std.mem.writeInt(u256, calldata[0..32], top, .big);
            std.mem.writeInt(u256, calldata[32..64], second, .big);
            var gas_left: [3]u64 = undefined;
            inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, index| {
                var db = evm.Database.init(allocator);
                defer db.deinit();
                var account = evm.Account.zero();
                account.code_hash = try db.set_code(&code);
                try db.set_account(target.bytes, account);
                var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                defer vm.deinit();
                var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &calldata, .gas = 100_000 } });
                defer result.deinit(allocator);

                try std.testing.expect(result.success);
                try std.testing.expectEqual(@as(usize, 64), result.output.len);
                const marker: u256 = if (taken) 0xBB else 0xAA;
                try std.testing.expectEqual(marker, std.mem.readInt(u256, result.output[0..32], .big));
                try std.testing.expectEqual(@as(u256, 0x77), std.mem.readInt(u256, result.output[32..64], .big));
                try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                gas_left[index] = result.gas_left;
            }
            try std.testing.expectEqual(gas_left[1], gas_left[0]);
            try std.testing.expectEqual(gas_left[1], gas_left[2]);
        }
    }
}

test "compare-and-branch to an invalid static target fails only when the branch is taken" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA5)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB5)) };

    // b, a from calldata; compare; PUSH target; JUMPI; fall through returns 0xAA.
    const head = [_]u8{ 0x60, 0x20, 0x35, 0x5F, 0x35 };
    const fall_through = [_]u8{ 0x57, 0x60, 0xAA, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
    // PUSH1 9 targets the PUSH1 0xAA instruction: no JUMPDEST. PUSH1 0x0a targets its
    // immediate. PUSH32 2^256 - 1 is wider than any program counter.
    const not_jumpdest = [_]u8{ 0x60, 0x09 };
    const push_data = [_]u8{ 0x60, 0x0A };
    const past_end = [_]u8{ 0x61, 0xFF, 0xFF };
    const huge = [_]u8{0x7F} ++ @as([32]u8, @splat(0xFF));
    const targets = [_][]const u8{ &not_jumpdest, &push_data, &past_end, &huge };

    for ([_]u8{ 0x10, 0x11, 0x14 }) |compare| {
        for (targets) |push_target| {
            var code_buffer: [64]u8 = undefined;
            var code_len: usize = 0;
            for ([_][]const u8{ &head, &.{compare}, push_target, &fall_through }) |part| {
                @memcpy(code_buffer[code_len..][0..part.len], part);
                code_len += part.len;
            }
            const code = code_buffer[0..code_len];

            // (top, second): one pair that makes the comparison true and one that makes it false.
            const true_pair: [2]u256 = switch (compare) {
                0x10 => .{ 1, 2 },
                0x11 => .{ 2, 1 },
                else => .{ 3, 3 },
            };
            const false_pair: [2]u256 = .{ 4, if (compare == 0x14) 5 else 4 };
            for ([_]bool{ true, false }) |taken| {
                const pair = if (taken) true_pair else false_pair;
                var calldata: [64]u8 = undefined;
                std.mem.writeInt(u256, calldata[0..32], pair[0], .big);
                std.mem.writeInt(u256, calldata[32..64], pair[1], .big);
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

                    try std.testing.expectEqual(!taken, result.success);
                    if (taken) {
                        try std.testing.expectEqual(@as(u64, 0), result.gas_left);
                        try std.testing.expectEqual(@as(usize, 0), result.output.len);
                    } else {
                        try std.testing.expectEqual(@as(u256, 0xAA), std.mem.readInt(u256, result.output[0..32], .big));
                    }
                    try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                    gas_left[index] = result.gas_left;
                }
                try std.testing.expectEqual(gas_left[1], gas_left[0]);
                try std.testing.expectEqual(gas_left[1], gas_left[2]);
            }
        }
    }
}

test "PUSH0 fuses with MSTORE, MSTORE8, MLOAD, ADD, ADD DUP1 and JUMPI and computes the same result" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA6)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB6)) };

    const code = [_]u8{
        0x5B, //                   00 JUMPDEST
        0x59, 0x60, 0x0D, 0x57, // 01 MSIZE PUSH1 0x0d JUMPI   taken on the second pass
        0x60, 0x01, 0x5F, 0x52, // 05 PUSH1 1; PUSH0 MSTORE     memory word 0 = 1
        0x60, 0x01, 0x5F, 0x57, // 09 PUSH1 1; PUSH0 JUMPI      static jump to pc 0
        0x5B, //                   0d JUMPDEST
        0x60, 0x07, 0x5F, 0x01, // 0e PUSH1 7; PUSH0 ADD        7
        0x5F, 0x01, 0x80, 0x01, // 12 PUSH0 ADD DUP1; ADD       14
        0x5F, 0x51, 0x01, //       16 PUSH0 MLOAD; ADD          15
        0x60, 0xAB, 0x5F, 0x53, // 19 PUSH1 0xab; PUSH0 MSTORE8
        0x60, 0x20, 0x52, //       1d PUSH1 0x20 MSTORE         memory word 1 = 15
        0x60, 0x40, 0x5F, 0xF3, // 20 RETURN(0, 64)
    };
    try std.testing.expectEqual(@as(u8, 0x5B), code[0x0D]);

    var gas_left: [3]u64 = undefined;
    inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, index| {
        var db = evm.Database.init(allocator);
        defer db.deinit();
        var account = evm.Account.zero();
        account.code_hash = try db.set_code(&code);
        try db.set_account(target.bytes, account);
        var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
        defer vm.deinit();
        var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
        defer result.deinit(allocator);

        try std.testing.expect(result.success);
        try std.testing.expectEqual(@as(usize, 64), result.output.len);
        try std.testing.expectEqual((@as(u256, 0xAB) << 248) | 1, std.mem.readInt(u256, result.output[0..32], .big));
        try std.testing.expectEqual(@as(u256, 15), std.mem.readInt(u256, result.output[32..64], .big));
        try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
        gas_left[index] = result.gas_left;
    }
    try std.testing.expectEqual(gas_left[1], gas_left[0]);
    try std.testing.expectEqual(gas_left[1], gas_left[2]);
}

test "fork gating: PUSH0 before Shanghai and SHL/SHR before Constantinople halt as invalid opcodes" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA7)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB7)) };

    // London has no PUSH0: every program halts on 0x5F, fused build or not.
    const london_programs = [_][]const u8{
        &.{ 0x60, 0x01, 0x5F, 0x51, 0x00 }, // PUSH0 MLOAD
        &.{ 0x60, 0x01, 0x5F, 0x52, 0x00 }, // PUSH0 MSTORE
        &.{ 0x60, 0x01, 0x5F, 0x53, 0x00 }, // PUSH0 MSTORE8
        &.{ 0x60, 0x01, 0x5F, 0x01, 0x00 }, // PUSH0 ADD
        &.{ 0x60, 0x01, 0x5F, 0x01, 0x80, 0x00 }, // PUSH0 ADD DUP1
        &.{ 0x60, 0x01, 0x5F, 0x16, 0x00 }, // PUSH0 AND
        &.{ 0x60, 0x01, 0x5F, 0x1B, 0x00 }, // PUSH0 SHL
        &.{ 0x5B, 0x60, 0x00, 0x5F, 0x57, 0x00 }, // PUSH0 JUMPI
        &.{ 0x5B, 0x60, 0x01, 0x15, 0x5F, 0x57, 0x00 }, // ISZERO PUSH0 JUMPI
        &.{ 0x5B, 0x60, 0x01, 0x60, 0x02, 0x14, 0x5F, 0x57, 0x00 }, // EQ PUSH0 JUMPI
    };
    for (london_programs) |code| {
        inline for (.{ LondonFusedVm, LondonPlainVm, LondonTracedVm }) |VmType| {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var account = evm.Account.zero();
            account.code_hash = try db.set_code(code);
            try db.set_account(target.bytes, account);
            var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
            defer vm.deinit();
            var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
            defer result.deinit(allocator);

            try std.testing.expect(!result.success);
            try std.testing.expectEqual(@as(u64, 0), result.gas_left);
            try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
        }
    }

    // Byzantium has no SHL, SHR, or SAR: all three halt. The same PUSH1 before an ADD still runs.
    const Program = struct { code: []const u8, succeeds: bool };
    const byzantium_programs = [_]Program{
        .{ .code = &.{ 0x60, 0x05, 0x60, 0x01, 0x1B, 0x00 }, .succeeds = false },
        .{ .code = &.{ 0x60, 0x05, 0x60, 0x01, 0x1C, 0x00 }, .succeeds = false },
        .{ .code = &.{ 0x60, 0x05, 0x60, 0xE0, 0x1C, 0x00 }, .succeeds = false },
        .{ .code = &.{ 0x60, 0x05, 0x60, 0x01, 0x1D, 0x00 }, .succeeds = false },
        .{ .code = &.{ 0x60, 0x01, 0x60, 0x08, 0x1B, 0x00 }, .succeeds = false }, // CONST_FOLD3 SHL must halt on Byzantium
        .{ .code = &.{ 0x60, 0x01, 0x60, 0xA0, 0x1B, 0x00 }, .succeeds = false }, // CONST_FOLD3_WIDE SHL must halt on Byzantium
        .{ .code = &.{ 0x60, 0x05, 0x60, 0x01, 0x01, 0x00 }, .succeeds = true },
        .{ .code = &.{ 0x60, 0x05, 0x60, 0x06, 0x14, 0x60, 0x09, 0x57, 0x00, 0x5B, 0x00 }, .succeeds = true },
    };
    for (byzantium_programs) |program| {
        var gas_left: [3]u64 = undefined;
        inline for (.{ ByzantiumFusedVm, ByzantiumPlainVm, ByzantiumTracedVm }, 0..) |VmType, index| {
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

test "Wave 4: PUSH_SAR_INLINE matches unfused SAR on positive and negative 256-bit words" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA8)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB8)) };

    const shifts = [_]u8{ 0, 1, 7, 63, 64, 65, 127, 128, 191, 192, 254, 255 };
    const inputs = [_]u256{
        0,
        1,
        @as(u256, 1) << 255,
        std.math.maxInt(u256),
        std.math.maxInt(u256) - 0x1234_5678,
        0x7fedcba987654321_0123456789abcdef_fedcba9876543210_0f1e2d3c4b5a6978,
        0x8000000000000001_fedcba9876543210_0f1e2d3c4b5a6978_8796a5b4c3d2e1f0,
    };
    for (shifts) |shift| {
        const code = [_]u8{ 0x5F, 0x35, 0x60, shift, 0x1D, 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 };
        for (inputs) |input| {
            const expected: u256 = @bitCast(@as(i256, @bitCast(input)) >> shift);
            var calldata: [32]u8 = undefined;
            std.mem.writeInt(u256, &calldata, input, .big);
            var gas_left: [3]u64 = undefined;
            inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, index| {
                var db = evm.Database.init(allocator);
                defer db.deinit();
                var account = evm.Account.zero();
                account.code_hash = try db.set_code(&code);
                try db.set_account(target.bytes, account);
                var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                defer vm.deinit();
                var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &calldata, .gas = 100_000 } });
                defer result.deinit(allocator);
                try std.testing.expect(result.success);
                try std.testing.expectEqual(expected, std.mem.readInt(u256, result.output[0..32], .big));
                try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                gas_left[index] = result.gas_left;
            }
            try std.testing.expectEqual(gas_left[1], gas_left[0]);
            try std.testing.expectEqual(gas_left[1], gas_left[2]);
        }
    }
}

test "Wave 4: COUNTDOWN_JUMPI, DUP*_ISZERO_JUMPI, inverted compare-jumpi, SWAP1 arith, stack, fold3 & mstore fusions" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xA9)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xB9)) };

    // Program 1: COUNTDOWN_JUMPI loop summing 1..N (N = 10 -> 55), plus DUP1_ISZERO_JUMPI & DUP2_ISZERO_JUMPI.
    // 00: PUSH1 0 (sum); PUSH1 10 (i)
    // 04: JUMPDEST -> DUP1; SWAP1; DUP3; ADD; SWAP2; POP -> sum += i
    // Simplified: [sum, i] -> DUP1 (i) -> SWAP2 ([i, i, sum]) -> ADD ([i+sum, i]) -> SWAP1 ([i, i+sum])
    //   -> PUSH1 1; SWAP1; SUB; DUP1; PUSH1 0x04; JUMPI (COUNTDOWN_JUMPI!)
    // After loop: [0, 55] -> DUP1; ISZERO; PUSH1 0x16; JUMPI (DUP1_ISZERO_JUMPI taken!) -> INVALID -> JUMPDEST
    //   -> SWAP1_POP ([0]? wait: SWAP1_POP drops sp[1], keep top; instead POP -> [55])
    //   -> PUSH1 55; EQ; ISZERO; PUSH1 0x20; JUMPI (NOT_EQ_JUMPI not taken!) -> RETURN 55
    const loop_prog = [_]u8{
        0x60, 0x00, 0x60, 0x0A, // 00: sum=0, i=10
        0x5B, //                   04: JUMPDEST
        0x80, 0x91, 0x01, 0x90, // 05: DUP1; SWAP2? wait: stack [i, sum] -> DUP1 [i, i, sum] -> SWAP2? no, SWAP1 [i, i, sum]
        0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, // 09: COUNTDOWN_JUMPI to 0x04
        0x80, 0x15, 0x60, 0x16, 0x57, // 11: DUP1_ISZERO_JUMPI to 0x16
        0xFE, //                   16? wait: 0x11+5=0x16! Adjust target to 0x17
    };
    _ = loop_prog;

    // Self-contained programs exercising every single Wave 4 fusion and comparing Fused vs Plain vs Traced.
    const prog_countdown = [_]u8{
        0x60, 0x00, 0x60, 0x07, // 00: [7, 0]
        0x5B, //                   04: JUMPDEST
        0x90, 0x60, 0x03, 0x01, 0x90, // 05: [7, sum+3]
        0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, // 0a: COUNTDOWN_JUMPI -> 0x04
        0x80, 0x15, 0x60, 0x18, 0x57, // 12: DUP1_ISZERO_JUMPI -> 0x18
        0xFE, //                   17: INVALID
        0x5B, //                   18: JUMPDEST ([0, 21])
        0x50, //                   19: POP ([21])
        0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3, // 1a: RETURN(21)
    };
    try std.testing.expectEqual(@as(u8, 0x5B), prog_countdown[0x18]);

    // Program 2: DUPN_ISZERO_JUMPI (DUP2, DUP3), NOT_EQ_JUMPI, LT_ISZERO_JUMPI, GT_ISZERO_JUMPI
    const prog_branches = [_]u8{
        0x60, 0x00, 0x60, 0x05, // 00: [5, 0]
        0x81, 0x15, 0x60, 0x0A, 0x57, // 04: DUP2_ISZERO_JUMPI -> 0x0a (taken, stack stays [5, 0])
        0xFE, //                   09: INVALID
        0x5B, //                   0a: JUMPDEST ([5, 0])
        0x60, 0x06, 0x14, 0x15, 0x60, 0x13, 0x57, // 0b: PUSH1 6; EQ; ISZERO; PUSH1 0x13; JUMPI (NOT_EQ_JUMPI taken, [0])
        0xFE, //                   12: INVALID
        0x5B, //                   13: JUMPDEST ([0])
        0x60, 0x09, 0x60, 0x09, 0x10, 0x15, 0x60, 0x1E, 0x57, // 14: 9 < 9 is false -> LT_ISZERO_JUMPI taken ([0])
        0xFE, //                   1d: INVALID
        0x5B, //                   1e: JUMPDEST ([0])
        0x60, 0x03, 0x60, 0x02, 0x11, 0x15, 0x60, 0x29, 0x57, // 1f: 2 > 3 is false -> GT_ISZERO_JUMPI taken ([0])
        0xFE, //                   28: INVALID
        0x5B, //                   29: JUMPDEST ([0])
        0x60,
        0x42,
        0x5F,
        0x52,
        0x60,
        0x20,
        0x5F,
        0xF3,
    };
    try std.testing.expectEqual(@as(u8, 0x5B), prog_branches[0x0A]);
    try std.testing.expectEqual(@as(u8, 0x5B), prog_branches[0x13]);
    try std.testing.expectEqual(@as(u8, 0x5B), prog_branches[0x1E]);
    try std.testing.expectEqual(@as(u8, 0x5B), prog_branches[0x29]);

    // Program 3: PUSH_SWAP1_{SUB,DIV,MOD} (including d=0, pow2, non-pow2, wide dividend),
    // SWAP1_POP, SWAP2_POP, POP2, POP3, PUSH_PUSH_INLINE, CONST_FOLD3_{INLINE,WIDE},
    // DUP_ADD, ISZERO_ISZERO, DUP2_MSTORE, ADD_MSTORE.
    const prog_ops = [_]u8{
        // CONST_FOLD3_WIDE: 1 << 160; then PUSH_SWAP1_DIV by 2^32 (pow2 wide!), then MOD by 2^16 (pow2),
        // then PUSH1 7; SWAP1; DIV (u64), PUSH1 5; SWAP1; MOD (u64), PUSH1 0; SWAP1; DIV (d=0), PUSH1 0; SWAP1; MOD (d=0)
        0x60, 0x01, 0x60, 0xA0, 0x1B, // CONST_FOLD3_WIDE = 1<<160
        0x64, 0x01, 0x00, 0x00, 0x00, 0x00, 0x90, 0x04, // PUSH_SWAP1_DIV by 2^32 -> 1<<128
        0x60, 0x03, 0x90, 0x04, // PUSH_SWAP1_DIV by 3 (wide non-pow2)
        0x61, 0x01, 0x00, 0x90, 0x06, // PUSH_SWAP1_MOD by 256 (pow2)
        0x60, 0x07, 0x90, 0x06, // PUSH_SWAP1_MOD by 7 (u64 non-pow2)
        0x60, 0x02, 0x90, 0x03, // PUSH_SWAP1_SUB by 2
        0x60, 0x00, 0x90, 0x04, // PUSH_SWAP1_DIV by 0 -> 0
        0x60, 0x00, 0x90, 0x06, // PUSH_SWAP1_MOD by 0 -> 0
        // CONST_FOLD3_INLINE: 3 << 4 = 48; ISZERO_ISZERO -> 1; PUSH0; ISZERO_ISZERO -> 0
        0x60, 0x03, 0x60, 0x04, 0x1B, // 48
        0x15, 0x15, // 1
        0x5F, 0x15, 0x15, // 0
        // SWAP1_POP: [0, 1, 0] -> [0, 0]; PUSH_PUSH_INLINE: [20, 10, 0, 0]
        0x90, 0x50,
        0x60, 0x0A, 0x60, 0x14, // PUSH_PUSH_INLINE (10, 20)
        0x80, 0x01, // DUP_ADD (DUP1 + ADD -> 40)
        0x81, 0x01, // DUP_ADD (DUP2 + ADD -> 50)
        // SWAP2_POP: [50, 10, 0, 0] -> [10, 50, 0]
        0x91, 0x50,
        // POP2: [10, 50, 0] -> [0]; push 3 items + POP3
        0x50, 0x50,
        0x60, 0x01,
        0x60, 0x02,
        0x60, 0x03,
        0x50, 0x50,
        0x50,
        // DUP2_MSTORE: [val=0xBEEF, off=0x20] -> stores 0xBEEF at 0x20, leaves [0x20]
        0x60,
        0x20, 0x61,
        0xBE, 0xEF,
        0x81, 0x52,
        // ADD_MSTORE: [a=0x20, b=0x20, val=0xCAFE] -> stores 0xCAFE at 0x40
        0x61, 0xCA,
        0xFE, 0x60,
        0x20, 0x60,
        0x20, 0x01,
        0x52,
        // Return 96 bytes from 0x00 (checks memory at 0x20 and 0x40 + leftover stack [0x20, 0])
        0x5F, 0x52, // store 0x20 at 0x00
        0x60, 0x60,
        0x5F, 0xF3,
    };

    const cases = [_]struct { code: []const u8, expected_word0: u256 }{
        .{ .code = &prog_countdown, .expected_word0 = 21 },
        .{ .code = &prog_branches, .expected_word0 = 0x42 },
        .{ .code = &prog_ops, .expected_word0 = 0x20 },
    };

    for (cases) |case| {
        var gas_left: [3]u64 = undefined;
        var out_len: [3]usize = undefined;
        var out_buf: [3][96]u8 = undefined;
        inline for (.{ FusedVm, PlainVm, TracedVm }, 0..) |VmType, index| {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var account = evm.Account.zero();
            account.code_hash = try db.set_code(case.code);
            try db.set_account(target.bytes, account);
            var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
            defer vm.deinit();
            var result = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 200_000 } });
            defer result.deinit(allocator);
            try std.testing.expect(result.success);
            try std.testing.expectEqual(case.expected_word0, std.mem.readInt(u256, result.output[0..32], .big));
            try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
            gas_left[index] = result.gas_left;
            out_len[index] = result.output.len;
            @memcpy(out_buf[index][0..result.output.len], result.output);
        }
        try std.testing.expectEqual(gas_left[1], gas_left[0]);
        try std.testing.expectEqual(gas_left[1], gas_left[2]);
        try std.testing.expectEqual(out_len[1], out_len[0]);
        try std.testing.expectEqualSlices(u8, out_buf[1][0..out_len[1]], out_buf[0][0..out_len[0]]);
        try std.testing.expectEqualSlices(u8, out_buf[1][0..out_len[1]], out_buf[2][0..out_len[2]]);
    }
}

// Fresh straight-line calls would otherwise stay in the baseline interpreter.
const ScheduledFusedVm = evm.Evm(.{ .fusion_profile = .all, .enable_cold_tier0 = false });

test "DUP_*_REPEAT: all 7 fusions match PlainVm and MinimalEvm across depths 1..16, counts, and 256-bit edge values" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xAA)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xBA)) };

    const inputs = [_][2]u256{
        .{ 0, 0 },
        .{ 1, 1 },
        .{ 2, 3 },
        .{ 3, 2 },
        .{ std.math.maxInt(u256), 1 },
        .{ std.math.maxInt(u256) - 1, std.math.maxInt(u256) },
        .{
            0x0123456789abcdef_fedcba9876543210_0f1e2d3c4b5a6978_8796a5b4c3d2e1f1,
            0xfedcba9876543210_0123456789abcdef_8796a5b4c3d2e1f0_0f1e2d3c4b5a6979,
        },
        .{
            0x8000000000000000_0000000000000000_0000000000000000_0000000000000002,
            0x0000000000000000_ffffffffffffffff_0000000000000000_ffffffffffffffff,
        },
    };
    const counts = [_]usize{ 2, 3, 7, 8, 9, 16, 17, 253, 254, 255, 256, 257 };
    const depths = [_]u8{ 1, 2, 3, 8, 16 };
    const pair_ops = [_]u8{ 0x01, 0x02, 0x03, 0x16, 0x17, 0x18 };

    // Test all 6 binary pairs + SWAP1+SUB (represented by sentinel 0x90).
    for (pair_ops ++ [_]u8{0x90}) |op| {
        const is_triple = op == 0x90;
        for (depths) |dup_n| {
            const dup_op: u8 = 0x7F + dup_n;
            for (counts) |count| {
                // Keep total matrix fast while hitting every boundary for every op/depth.
                if (dup_n == 3 and count > 17) continue;
                if (dup_n == 8 and count != 2 and count != 9 and count != 256) continue;
                if (dup_n == 16 and count != 2 and count != 17 and count != 257) continue;

                var code = std.ArrayList(u8).empty;
                defer code.deinit(allocator);
                // Stack setup: bottom = calldata[32..64] (x), filler zeros if dup_n > 2, top = calldata[0..32] (tos).
                // For dup_n == 1, top is calldata[0..32]; for dup_n >= 2, sp[dup_n - 1] is calldata[32..64].
                if (dup_n >= 2) {
                    try code.appendSlice(allocator, &.{ 0x60, 0x20, 0x35 }); // push x
                    for (2..dup_n) |_| try code.append(allocator, 0x5F); // push (dup_n - 2) zeros
                }
                try code.appendSlice(allocator, &.{ 0x5F, 0x35 }); // push tos
                for (0..count) |_| {
                    if (is_triple) {
                        try code.appendSlice(allocator, &.{ dup_op, 0x90, 0x03 });
                    } else {
                        try code.appendSlice(allocator, &.{ dup_op, op });
                    }
                }
                try code.appendSlice(allocator, &.{ 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 }); // RETURN(tos)

                for (inputs, 0..) |pair, in_idx| {
                    // For long counts, run representative odd/even/high-bit inputs; for small counts run all.
                    if (count >= 254 and in_idx > 3 and in_idx != 6 and in_idx != 7) continue;
                    var calldata: [64]u8 = undefined;
                    std.mem.writeInt(u256, calldata[0..32], pair[0], .big);
                    std.mem.writeInt(u256, calldata[32..64], pair[1], .big);

                    var gas_left: [3]u64 = undefined;
                    var out_word: [3]u256 = undefined;
                    inline for (.{ ScheduledFusedVm, PlainVm, TracedVm }, 0..) |VmType, idx| {
                        var db = evm.Database.init(allocator);
                        defer db.deinit();
                        var account = evm.Account.zero();
                        account.code_hash = try db.set_code(code.items);
                        try db.set_account(target.bytes, account);
                        var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                        defer vm.deinit();
                        var res = vm.call(.{ .call = .{
                            .caller = origin,
                            .to = target,
                            .value = 0,
                            .input = &calldata,
                            .gas = 500_000,
                        } });
                        defer res.deinit(allocator);

                        try std.testing.expect(res.success);
                        try std.testing.expectEqual(@as(usize, 32), res.output.len);
                        try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                        gas_left[idx] = res.gas_left;
                        out_word[idx] = std.mem.readInt(u256, res.output[0..32], .big);
                    }
                    if (dup_n == 1 and op == 0x02 and pair[0] == 3 and count >= 253) {
                        const expected: u256 = if (count == 253) (@as(u256, 1) << 255) | 1 else 1;
                        try std.testing.expectEqual(expected, out_word[0]);
                    }
                    try std.testing.expectEqual(out_word[1], out_word[0]);
                    try std.testing.expectEqual(out_word[1], out_word[2]);
                    try std.testing.expectEqual(gas_left[1], gas_left[0]);
                    try std.testing.expectEqual(gas_left[1], gas_left[2]);
                }
            }
        }
    }
}

test "DUP_*_REPEAT: step-by-step trace capture matches unfused execution identically" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xAB)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xBB)) };
    const capture_cfg: evm.TracerConfig = .{ .enabled = true, .enable_step_capture = true };
    const FusedCap = evm.Evm(.{ .fusion_profile = .all, .tracer_config = capture_cfg });
    const PlainCap = evm.Evm(.{ .enable_fusion = false, .tracer_config = capture_cfg });

    // Program exercises all 7 repeated fusions including a 40-pair run (>64 steps, testing capacity growth).
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    try code.appendSlice(allocator, &.{ 0x60, 0x07, 0x60, 0x05, 0x60, 0x03 }); // stack [3, 5, 7]
    for (0..40) |_| try code.appendSlice(allocator, &.{ 0x81, 0x01 }); // (DUP2 ADD)^40 = 80 steps
    for (0..3) |_| try code.appendSlice(allocator, &.{ 0x82, 0x02 }); // (DUP3 MUL)^3
    for (0..3) |_| try code.appendSlice(allocator, &.{ 0x81, 0x03 }); // (DUP2 SUB)^3
    for (0..2) |_| try code.appendSlice(allocator, &.{ 0x81, 0x16 }); // (DUP2 AND)^2
    for (0..2) |_| try code.appendSlice(allocator, &.{ 0x82, 0x17 }); // (DUP3 OR)^2
    for (0..3) |_| try code.appendSlice(allocator, &.{ 0x81, 0x18 }); // (DUP2 XOR)^3
    for (0..4) |_| try code.appendSlice(allocator, &.{ 0x81, 0x90, 0x03 }); // (DUP2 SWAP1 SUB)^4
    try code.appendSlice(allocator, &.{ 0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3 });

    var db_f = evm.Database.init(allocator);
    defer db_f.deinit();
    var acc_f = evm.Account.zero();
    acc_f.code_hash = try db_f.set_code(code.items);
    try db_f.set_account(target.bytes, acc_f);
    var vm_f = try FusedCap.init(allocator, &db_f, evm.BlockInfo.init(), tx, 0, origin);
    defer vm_f.deinit();
    var res_f = vm_f.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 500_000 } });
    defer res_f.deinit(allocator);

    var db_p = evm.Database.init(allocator);
    defer db_p.deinit();
    var acc_p = evm.Account.zero();
    acc_p.code_hash = try db_p.set_code(code.items);
    try db_p.set_account(target.bytes, acc_p);
    var vm_p = try PlainCap.init(allocator, &db_p, evm.BlockInfo.init(), tx, 0, origin);
    defer vm_p.deinit();
    var res_p = vm_p.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 500_000 } });
    defer res_p.deinit(allocator);

    try std.testing.expect(res_f.success and res_p.success);
    try std.testing.expectEqual(res_p.gas_left, res_f.gas_left);
    try std.testing.expectEqualSlices(u8, res_p.output, res_f.output);

    const steps_f = res_f.trace.?.steps;
    const steps_p = res_p.trace.?.steps;
    try std.testing.expectEqual(steps_p.len, steps_f.len);
    for (steps_p, steps_f) |sp, sf| {
        try std.testing.expectEqual(sp.pc, sf.pc);
        try std.testing.expectEqual(sp.opcode, sf.opcode);
        try std.testing.expectEqual(sp.gas, sf.gas);
        try std.testing.expectEqual(sp.gas_cost, sf.gas_cost);
        try std.testing.expectEqualSlices(u256, sp.stack, sf.stack);
    }

    // Stop inside the 80-step run after the first 16-step reservation.
    // A trace budget must never change the EVM result.
    const keep = 39;
    try std.testing.expect(steps_p.len > keep);
    var byte_limit: usize = 0;
    for (vm_p.tracer.steps.items[0..keep]) |step| {
        byte_limit += @sizeOf(@TypeOf(step)) + step.stack_before.len * @sizeOf(u256);
    }
    for ([_]bool{ false, true }) |by_bytes| {
        var limited = try FusedCap.init(allocator, &db_f, evm.BlockInfo.init(), tx, 0, origin);
        defer limited.deinit();
        if (by_bytes) {
            limited.tracer.config.max_bytes = byte_limit;
        } else {
            limited.tracer.config.max_steps = keep;
        }
        var result = limited.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 500_000 } });
        defer result.deinit(allocator);
        try std.testing.expect(result.success);
        try std.testing.expectEqual(res_p.gas_left, result.gas_left);
        try std.testing.expectEqualSlices(u8, res_p.output, result.output);
        try std.testing.expect(limited.tracer.isTruncated());
        const reason: evm.TracerConfig.TruncationReason = if (by_bytes) .max_bytes else .max_steps;
        try std.testing.expectEqual(reason, limited.tracer.truncationReason());
        try std.testing.expectEqual(byte_limit, limited.tracer.captured_bytes);
        const prefix = result.trace.?.steps;
        try std.testing.expectEqual(@as(usize, keep), prefix.len);
        for (steps_p[0..keep], prefix) |sp, sf| {
            try std.testing.expectEqual(sp.pc, sf.pc);
            try std.testing.expectEqual(sp.opcode, sf.opcode);
            try std.testing.expectEqual(sp.gas, sf.gas);
            try std.testing.expectEqual(sp.gas_cost, sf.gas_cost);
            try std.testing.expectEqualSlices(u256, sp.stack, sf.stack);
        }
    }
}

test "DUP_*_REPEAT: stack underflow, 1024 intermediate overflow, OOG rollback, GAS/JUMPDEST/invalid-jump, and hardforks" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xAC)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xBC)) };

    // 1. Stack underflow: DUP2 needs 2 items, DUP16 needs 16 items.
    const underflow_cases = [_][]const u8{
        &.{ 0x60, 0x01, 0x81, 0x01, 0x81, 0x01, 0x00 }, // size=1 < 2
        &.{ 0x60, 0x01, 0x8F, 0x90, 0x03, 0x8F, 0x90, 0x03, 0x00 }, // size=1 < 16
    };
    for (underflow_cases) |code| {
        inline for (.{ ScheduledFusedVm, PlainVm, TracedVm }) |VmType| {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var acc = evm.Account.zero();
            acc.code_hash = try db.set_code(code);
            try db.set_account(target.bytes, acc);
            var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
            defer vm.deinit();
            var res = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
            defer res.deinit(allocator);
            try std.testing.expect(!res.success);
            try std.testing.expectEqual(@as(u64, 0), res.gas_left);
            try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
        }
    }

    // 2. Intermediate stack overflow at size=1024: push 1024 items, then net-0 repeat MUST overflow!
    for ([_]bool{ false, true }) |is_triple| {
        var code = std.ArrayList(u8).empty;
        defer code.deinit(allocator);
        // Push 1024 items via a small loop: [counter=1023] -> JUMPDEST; PUSH1 1; SWAP1; PUSH1 1; SWAP1; SUB; ...
        // Simpler: emit 1024 PUSH0 bytes followed by JUMPDEST (new block entered with size=1024!) then repeat.
        try code.appendNTimes(allocator, 0x5F, 1024);
        try code.append(allocator, 0x5B); // JUMPDEST so stack is at 1024 on block entry
        for (0..4) |_| {
            if (is_triple) {
                try code.appendSlice(allocator, &.{ 0x81, 0x90, 0x03 });
            } else {
                try code.appendSlice(allocator, &.{ 0x81, 0x01 });
            }
        }
        try code.append(allocator, 0x00);

        inline for (.{ ScheduledFusedVm, PlainVm, TracedVm }) |VmType| {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var acc = evm.Account.zero();
            acc.code_hash = try db.set_code(code.items);
            try db.set_account(target.bytes, acc);
            var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
            defer vm.deinit();
            var res = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 500_000 } });
            defer res.deinit(allocator);
            try std.testing.expect(!res.success);
            try std.testing.expectEqual(@as(u64, 0), res.gas_left);
            try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
        }
    }

    // 3. Exact OOG boundary & SSTORE rollback:
    //    PUSH1 42; PUSH0; SSTORE (22100 + 5 = 22105); PUSH1 1; PUSH1 2; (DUP2 ADD)^10 (60 gas); STOP
    {
        var code = std.ArrayList(u8).empty;
        defer code.deinit(allocator);
        try code.appendSlice(allocator, &.{ 0x60, 0x2A, 0x5F, 0x55, 0x60, 0x01, 0x60, 0x02 });
        for (0..10) |_| try code.appendSlice(allocator, &.{ 0x81, 0x01 });
        try code.append(allocator, 0x00);

        // First find exact gas used on PlainVm with ample gas.
        var exact_used: u64 = 0;
        {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var acc = evm.Account.zero();
            acc.code_hash = try db.set_code(code.items);
            try db.set_account(target.bytes, acc);
            var vm = try PlainVm.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
            defer vm.deinit();
            var res = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
            defer res.deinit(allocator);
            try std.testing.expect(res.success);
            exact_used = 100_000 - res.gas_left;
        }
        // Stop halfway through the run and one gas short. Both failures must roll back the write.
        for ([_]u64{ exact_used - 30, exact_used - 1, exact_used }) |budget| {
            const should_succeed = budget == exact_used;
            inline for (.{ ScheduledFusedVm, PlainVm, TracedVm }) |VmType| {
                var db = evm.Database.init(allocator);
                defer db.deinit();
                var acc = evm.Account.zero();
                acc.code_hash = try db.set_code(code.items);
                try db.set_account(target.bytes, acc);
                var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                defer vm.deinit();
                var res = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = budget } });
                defer res.deinit(allocator);
                try std.testing.expectEqual(should_succeed, res.success);
                try std.testing.expectEqual(@as(u64, 0), res.gas_left);
                try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                const stored = db.get_storage(target.bytes, 0) catch 0;
                try std.testing.expectEqual(if (should_succeed) @as(u256, 42) else @as(u256, 0), stored);
            }
        }
    }

    // 4. GAS observation across repeat boundary + invalid JUMP into interior of a repeat run.
    {
        // Return both GAS readings across the fused run and compare them with plain execution.
        const gas_prog = [_]u8{
            0x60, 0x03, 0x60, 0x05, // [5, 3]
            0x5A, 0x5F, 0x52, // MSTORE(0, gas_before)
            0x81, 0x01, 0x81, 0x01, 0x81, 0x01, 0x81, 0x01, // (DUP2 ADD)^4 -> 5 + 12 = 17
            0x5A, 0x60, 0x20, 0x52, // MSTORE(32, gas_after)
            0x60, 0x40, 0x52, // MSTORE(64, 17)
            0x60, 0x60, 0x5F, 0xF3, // RETURN(0, 96)
        };
        // Invalid jump targeting PC=6 (interior of DUP2 ADD DUP2 ADD at PC=4..8).
        const bad_jump = [_]u8{
            0x60, 0x06, 0x56, // JUMP 6 (points at second DUP2, not JUMPDEST)
            0x5B, // PC=3 JUMPDEST
            0x81,
            0x01,
            0x81,
            0x01,
            0x00,
        };
        for ([_][]const u8{ &gas_prog, &bad_jump }) |code| {
            var gas_left: [3]u64 = undefined;
            var ok: [3]bool = undefined;
            var out_len: [3]usize = undefined;
            var out_buf: [3][96]u8 = undefined;
            inline for (.{ ScheduledFusedVm, PlainVm, TracedVm }, 0..) |VmType, idx| {
                var db = evm.Database.init(allocator);
                defer db.deinit();
                var acc = evm.Account.zero();
                acc.code_hash = try db.set_code(code);
                try db.set_account(target.bytes, acc);
                var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                defer vm.deinit();
                var res = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
                defer res.deinit(allocator);
                try std.testing.expectEqual(@as(u64, 0), vm.tracer.failed_checks);
                ok[idx] = res.success;
                gas_left[idx] = res.gas_left;
                out_len[idx] = res.output.len;
                @memcpy(out_buf[idx][0..res.output.len], res.output);
            }
            try std.testing.expectEqual(ok[1], ok[0]);
            try std.testing.expectEqual(ok[1], ok[2]);
            try std.testing.expectEqual(gas_left[1], gas_left[0]);
            try std.testing.expectEqual(gas_left[1], gas_left[2]);
            try std.testing.expectEqual(out_len[1], out_len[0]);
            try std.testing.expectEqualSlices(u8, out_buf[1][0..out_len[1]], out_buf[0][0..out_len[0]]);
            try std.testing.expectEqualSlices(u8, out_buf[1][0..out_len[1]], out_buf[2][0..out_len[2]]);
        }
    }

    // 5. Hardfork parity (Byzantium, London, Prague, Osaka) using Frontier-safe opcodes (no PUSH0).
    {
        const fork_prog = [_]u8{
            0x60, 0x07, 0x60, 0x05, // [5, 7]
            0x81, 0x01, 0x81, 0x01, 0x81, 0x01, // (DUP2 ADD)^3 -> 26
            0x81, 0x02, 0x81, 0x02, // (DUP2 MUL)^2 -> 26 * 49 = 1274
            0x81, 0x90, 0x03, 0x81, 0x90, 0x03, // (DUP2 SWAP1 SUB)^2 -> 1260
            0x60, 0x00, 0x52, 0x60, 0x20, 0x60,
            0x00, 0xF3,
        };
        const ScheduledByzantium = evm.Evm(.{ .eips = .{ .hardfork = .BYZANTIUM }, .fusion_profile = .all, .enable_cold_tier0 = false });
        const ScheduledLondon = evm.Evm(.{ .eips = .{ .hardfork = .LONDON }, .fusion_profile = .all, .enable_cold_tier0 = false });
        const PragueFused = evm.Evm(.{ .eips = .{ .hardfork = .PRAGUE }, .fusion_profile = .all, .enable_cold_tier0 = false });
        const PraguePlain = evm.Evm(.{ .eips = .{ .hardfork = .PRAGUE }, .enable_fusion = false });
        const OsakaFused = evm.Evm(.{ .eips = .{ .hardfork = .OSAKA }, .fusion_profile = .all, .enable_cold_tier0 = false });
        const OsakaPlain = evm.Evm(.{ .eips = .{ .hardfork = .OSAKA }, .enable_fusion = false });

        inline for (.{
            .{ ScheduledByzantium, ByzantiumPlainVm },
            .{ ScheduledLondon, LondonPlainVm },
            .{ PragueFused, PraguePlain },
            .{ OsakaFused, OsakaPlain },
        }) |pair| {
            var gas_pair: [2]u64 = undefined;
            var word_pair: [2]u256 = undefined;
            inline for (.{ pair[0], pair[1] }, 0..) |VmType, idx| {
                var db = evm.Database.init(allocator);
                defer db.deinit();
                var acc = evm.Account.zero();
                acc.code_hash = try db.set_code(&fork_prog);
                try db.set_account(target.bytes, acc);
                var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
                defer vm.deinit();
                var res = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = 100_000 } });
                defer res.deinit(allocator);
                try std.testing.expect(res.success);
                gas_pair[idx] = res.gas_left;
                word_pair[idx] = std.mem.readInt(u256, res.output[0..32], .big);
            }
            try std.testing.expectEqual(@as(u256, 1260), word_pair[0]);
            try std.testing.expectEqual(word_pair[1], word_pair[0]);
            try std.testing.expectEqual(gas_pair[1], gas_pair[0]);
        }
    }
}

test "DUP_ADD_REPEAT: 24 KiB loop exercises cold Tier 0 -> OSR -> Tier 1 identically to PlainVm" {
    const allocator = std.testing.allocator;
    const origin = Address{ .bytes = @as([20]u8, @splat(0xAD)) };
    const target = Address{ .bytes = @as([20]u8, @splat(0xBD)) };

    // Cross the 24-backedge promotion threshold before both the success and OOG exits.
    // Build a ~24 KiB bounded loop: PUSH1 28 (iters); PUSH1 7 (step); PUSH1 1 (acc);
    // JUMPDEST; (DUP2 ADD)^12200; SWAP2; PUSH1 1; SWAP1; SUB; SWAP2; DUP3; PUSH1 loop_pc; JUMPI; RETURN(acc)
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);
    try code.appendSlice(allocator, &.{ 0x60, 0x1C, 0x60, 0x07, 0x60, 0x01 }); // [acc=1, step=7, iters=28]
    const loop_pc = code.items.len;
    try code.append(allocator, 0x5B); // JUMPDEST
    for (0..12_200) |_| try code.appendSlice(allocator, &.{ 0x81, 0x01 }); // (DUP2 ADD)^12200
    // Decrement iters: [acc, step, iters] -> SWAP2 [iters, step, acc] -> PUSH1 1; SWAP1; SUB [iters-1, step, acc]
    // SWAP2 restores [acc, step, iters-1], then DUP3 supplies the condition for JUMPI.
    try code.appendSlice(allocator, &.{
        0x91, // SWAP2 -> [iters, step, acc]
        0x60, 0x01, 0x90, 0x03, // iters - 1
        0x91, // SWAP2 -> [acc, step, iters-1]
        0x82, // DUP3 -> [iters-1, acc, step, iters-1]
        0x60, @intCast(loop_pc), 0x57, // JUMPI loop_pc
        0x5F, 0x52, 0x60, 0x20, 0x5F, 0xF3, // RETURN(acc)
    });
    try std.testing.expect(code.items.len >= 24_400);

    const expected_acc: u256 = 1 + 28 * 12_200 * 7;
    // Test both bounded success (ample gas) and OOG mid-loop across multiple frames (testing cached schedule reuse).
    for ([_]u64{ 1_950_000, 3_000_000 }) |budget| {
        var gas_by_call: [4]u64 = undefined;
        inline for (.{ FusedVm, PlainVm }, 0..) |VmType, idx| {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            var acc = evm.Account.zero();
            acc.code_hash = try db.set_code(code.items);
            try db.set_account(target.bytes, acc);
            var vm = try VmType.init(allocator, &db, evm.BlockInfo.init(), tx, 0, origin);
            defer vm.deinit();
            // Run 4 sequential calls on the same EVM to cover cold OSR + warm schedule paths.
            for (0..gas_by_call.len) |call_idx| {
                var res = vm.call(.{ .call = .{ .caller = origin, .to = target, .value = 0, .input = &.{}, .gas = budget } });
                defer res.deinit(allocator);
                try std.testing.expectEqual(budget == 3_000_000, res.success);
                if (res.success) {
                    try std.testing.expectEqual(@as(usize, 32), res.output.len);
                    try std.testing.expectEqual(expected_acc, std.mem.readInt(u256, res.output[0..32], .big));
                } else {
                    try std.testing.expectEqual(@as(usize, 0), res.output.len);
                    try std.testing.expectEqual(@as(u64, 0), res.gas_left);
                }
                if (idx == 0) {
                    gas_by_call[call_idx] = res.gas_left;
                } else {
                    try std.testing.expectEqual(gas_by_call[call_idx], res.gas_left);
                }
            }
        }
    }
}
