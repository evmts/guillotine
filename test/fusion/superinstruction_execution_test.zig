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

const FusedVm = evm.Evm(.{});
const PlainVm = evm.Evm(.{ .enable_fusion = false });
const TracedVm = evm.Evm(.{ .tracer_config = validating });

const LondonFusedVm = evm.Evm(.{ .eips = .{ .hardfork = .LONDON } });
const LondonPlainVm = evm.Evm(.{ .eips = .{ .hardfork = .LONDON }, .enable_fusion = false });
const LondonTracedVm = evm.Evm(.{ .eips = .{ .hardfork = .LONDON }, .tracer_config = validating });
const ByzantiumFusedVm = evm.Evm(.{ .eips = .{ .hardfork = .BYZANTIUM } });
const ByzantiumPlainVm = evm.Evm(.{ .eips = .{ .hardfork = .BYZANTIUM }, .enable_fusion = false });
const ByzantiumTracedVm = evm.Evm(.{ .eips = .{ .hardfork = .BYZANTIUM }, .tracer_config = validating });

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

    // Byzantium has no SHL or SHR: both halt. The same PUSH1 before an ADD still runs.
    const Program = struct { code: []const u8, succeeds: bool };
    const byzantium_programs = [_]Program{
        .{ .code = &.{ 0x60, 0x05, 0x60, 0x01, 0x1B, 0x00 }, .succeeds = false },
        .{ .code = &.{ 0x60, 0x05, 0x60, 0x01, 0x1C, 0x00 }, .succeeds = false },
        .{ .code = &.{ 0x60, 0x05, 0x60, 0xE0, 0x1C, 0x00 }, .succeeds = false },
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
