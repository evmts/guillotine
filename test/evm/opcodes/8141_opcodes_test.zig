const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const common = @import("common.zig");

test "EIP-8141 opcodes (0xaa, 0xb0..0xb5) reject on OSAKA across all 4 engines" {
    const allocator = std.testing.allocator;
    const opcodes = [_]u8{ 0xaa, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5 };
    for (opcodes) |op| {
        const code = [_]u8{ 0x5f, 0x5f, 0x5f, 0x5f, op, 0x00 };
        const out = try common.expectDifferential(allocator, &code, .{
            .expected_success = false,
        });
        try std.testing.expectEqual(@as(u64, 0), out.gas_left);
    }
}

test "EIP-8141 opcodes (0xaa, 0xb0..0xb5) reject cleanly outside Type 0x06 on BOGOTA" {
    const allocator = std.testing.allocator;
    const BogotaEvm = evm.Evm(.{ .eips = .{ .hardfork = .BOGOTA } });

    const opcodes = [_]u8{ 0xaa, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5 };
    for (opcodes) |op| {
        const code = [_]u8{ 0x5f, 0x5f, 0x5f, 0x5f, op, 0x00 };
        inline for (.{BogotaEvm}) |Engine| {
            var db = evm.Database.init(allocator);
            defer db.deinit();
            const hash = try db.set_code(&code);
            try db.set_account(common.default_contract.bytes, .{
                .balance = 0,
                .nonce = 0,
                .code_hash = hash,
                .storage_root = @as([32]u8, @splat(0)),
            });
            try db.set_account(common.default_caller.bytes, .{
                .balance = 1_000_000_000,
                .nonce = 0,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
            });
            var vm = try Engine.init(allocator, &db, .{
                .chain_id = 1,
                .number = 1,
                .timestamp = 1_800_000_000,
                .difficulty = 0,
                .gas_limit = 30_000_000,
                .coinbase = primitives.ZERO_ADDRESS,
                .base_fee = 0,
                .prev_randao = @as([32]u8, @splat(0)),
            }, .{
                .gas_limit = 100_000,
                .coinbase = primitives.ZERO_ADDRESS,
                .chain_id = 1,
                .allow_gas_price_below_base_fee = true,
            }, 0, common.default_caller);
            defer vm.deinit();
            var res = vm.call(.{ .call = .{
                .caller = common.default_caller,
                .to = common.default_contract,
                .value = 0,
                .input = &.{},
                .gas = 100_000,
            } });
            defer res.deinit(allocator);
            try std.testing.expect(!res.success);
            try std.testing.expectEqual(@as(u64, 0), res.gas_left);
        }
    }
}
