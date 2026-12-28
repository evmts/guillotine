//! The examples of `docs/src/pages/getting-started.mdx`, in page order.
//! `sdks/typescript/test/docs-pages.test.ts` fails when the page and this file differ.
const std = @import("std");
const Evm = @import("evm").Evm;
const Database = @import("evm").Database;
const BlockInfo = @import("evm").BlockInfo;
const TransactionContext = @import("evm").TransactionContext;
const primitives = @import("voltaire");
const Address = primitives.Address.Address;

test "deploy runtime code and call it" {
    const allocator = std.testing.allocator;

    // Runtime code: PUSH1 0x2a, PUSH1 0x00, MSTORE, PUSH1 0x20, PUSH1 0x00, RETURN
    // Returns the 32-byte big-endian encoding of 42.
    const runtime_code = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };

    var db = Database.init(allocator);
    defer db.deinit();

    const contract_address = Address{ .bytes = @as([20]u8, @splat(0xC0)) };
    const code_hash = try db.set_code(&runtime_code);
    try db.set_account(contract_address.bytes, .{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };

    const tx_context = TransactionContext{
        .gas_limit = 1_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
    };

    const MyEvm = Evm(.{});
    var evm = try MyEvm.init(allocator, &db, block_info, tx_context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    var result = evm.call(.{ .call = .{
        .caller = primitives.ZERO_ADDRESS,
        .to = contract_address,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    defer result.deinit(allocator);

    try std.testing.expect(result.success);
    try std.testing.expectEqual(@as(usize, 32), result.output.len);
    try std.testing.expectEqual(@as(u8, 42), result.output[31]);
}

test "revert is reported as failure, not a Zig error" {
    const allocator = std.testing.allocator;

    // PUSH1 0x00, PUSH1 0x00, REVERT
    const runtime_code = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0xfd };

    var db = Database.init(allocator);
    defer db.deinit();

    const contract_address = Address{ .bytes = @as([20]u8, @splat(0xC1)) };
    const code_hash = try db.set_code(&runtime_code);
    try db.set_account(contract_address.bytes, .{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const tx_context = TransactionContext{
        .gas_limit = 1_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
    };

    const MyEvm = Evm(.{});
    var evm = try MyEvm.init(allocator, &db, block_info, tx_context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    var result = evm.call(.{ .call = .{
        .caller = primitives.ZERO_ADDRESS,
        .to = contract_address,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    defer result.deinit(allocator);

    try std.testing.expect(!result.success);
}

test "hardfork is a comptime config knob" {
    const allocator = std.testing.allocator;
    const eips = @import("evm").Eips;

    var db = Database.init(allocator);
    defer db.deinit();

    const block_info = BlockInfo{
        .chain_id = 1,
        .number = 1,
        .timestamp = 1_700_000_000,
        .difficulty = 0,
        .gas_limit = 30_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
    };
    const tx_context = TransactionContext{
        .gas_limit = 1_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
    };

    const BerlinEvm = Evm(.{ .eips = eips{ .hardfork = .BERLIN } });
    var evm = try BerlinEvm.init(allocator, &db, block_info, tx_context, 0, primitives.ZERO_ADDRESS);
    defer evm.deinit();

    try std.testing.expect(evm.depth == 0);
}

test "bytecode analysis" {
    const allocator = std.testing.allocator;
    const Bytecode = @import("evm").Bytecode;

    // PUSH1 0x01, PUSH1 0x02, ADD, STOP, JUMPDEST
    const code = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00, 0x5b };

    const Analyzed = Bytecode(.{});
    var analyzed = try Analyzed.init(allocator, &code);
    defer analyzed.deinit();

    // Offset 6 is a JUMPDEST; offset 1 is PUSH1 data, never a valid target.
    try std.testing.expect(analyzed.isValidJumpDest(6));
    try std.testing.expect(!analyzed.isValidJumpDest(1));
}
