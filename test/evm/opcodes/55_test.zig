const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const common = @import("common.zig");

test "opcode 0x55 differential test" {
    const allocator = std.testing.allocator;

    // Build bytecode for this opcode
    const bytecode = try common.build_bytecode(allocator, 0x55);
    defer allocator.free(bytecode);

    // Setup Guillotine EVM
    var database = evm.Database.init(allocator);
    defer database.deinit();

    const caller_address = primitives.Address{ .bytes = [_]u8{0x10} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x01} };
    const contract_address = primitives.Address{ .bytes = [_]u8{0x20} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x02} };

    // Set the bytecode on the contract account
    const code_hash = try database.set_code(bytecode);

    try database.set_account(contract_address.bytes, .{
        .balance = 0,
        .nonce = 0,
        .code_hash = code_hash,
        .storage_root = @as([32]u8, @splat(0)),
    });

    // Set up caller as EOA with balance
    try database.set_account(caller_address.bytes, .{
        .balance = std.math.maxInt(u256),
        .nonce = 0,
        .code_hash = @as([32]u8, @splat(0)), // Empty code hash for EOA
        .storage_root = @as([32]u8, @splat(0)),
    });

    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 20_000_000,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 1_000_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @as([32]u8, @splat(0)),
        .blob_base_fee = 1000000000,
        .blob_versioned_hashes = &.{},
    };

    const tx_context = evm.TransactionContext{
        .gas_limit = 1_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    var guillotine_evm = try evm.Evm(.{}).init(allocator, &database, block_info, tx_context, 0, caller_address);
    defer guillotine_evm.deinit();

    // Execute with Guillotine using call
    const call_params = evm.CallParams{
        .call = .{
            .caller = caller_address,
            .to = contract_address,
            .value = 0,
            .input = &.{}, // Empty input - code is on the account
            .gas = 1_000_000,
        },
    };

    var guillotine_result = guillotine_evm.call(call_params);
    defer guillotine_result.deinit(allocator);
}

test "sstore helper regression - fork pricing and signed refunds" {
    const cases = [_]struct { fork: evm.Hardfork, current: u256, new: u256, original: u256, gas: u64, refund: i64 }{
        .{ .fork = .PETERSBURG, .current = 0, .new = 0, .original = 0, .gas = 5000, .refund = 0 },
        .{ .fork = .ISTANBUL, .current = 0, .new = 0, .original = 0, .gas = 800, .refund = 0 },
        .{ .fork = .BERLIN, .current = 1, .new = 0, .original = 1, .gas = 2900, .refund = 15000 },
        .{ .fork = .BERLIN, .current = 0, .new = 1, .original = 1, .gas = 100, .refund = -12200 },
        .{ .fork = .LONDON, .current = 0, .new = 1, .original = 1, .gas = 100, .refund = -2000 },
    };
    for (cases) |case| {
        const cost = (evm.Eips{ .hardfork = case.fork }).sstore_gas_cost(case.current, case.new, case.original, false);
        try std.testing.expectEqual(case.gas, cost.gas);
        try std.testing.expectEqual(case.refund, cost.refund);
    }
}

test "sstore no-op followed by mutation and revert restores original value (Tier 1 and JIT)" {
    const allocator = std.testing.allocator;
    // Callee: SSTORE(0, 5) [no-op when slot 0 == 5], SSTORE(0, 7) [mutates],
    // SLOAD(0) -> MSTORE(0) -> REVERT(0, 32) so the revert payload proves 7 was written.
    const callee_code = [_]u8{
        0x60, 0x05, 0x5F, 0x55, // PUSH1 5; PUSH0; SSTORE (no-op)
        0x60, 0x07, 0x5F, 0x55, // PUSH1 7; PUSH0; SSTORE (mutates)
        0x5F, 0x54, 0x5F, 0x52, // PUSH0; SLOAD; PUSH0; MSTORE (proves live value == 7)
        0x60, 0x20, 0x5F, 0xFD, // PUSH1 32; PUSH0; REVERT
    };
    // Caller: CALL(gas=50000, to=callee, val=0, argsOff=0, argsLen=0, retOff=0, retLen=32)
    // Stores call status at mem[32], returns mem[0..64] = [revert_word, call_status].
    const callee_addr = primitives.Address{ .bytes = [_]u8{0x20} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x09} };
    const caller_addr = primitives.Address{ .bytes = [_]u8{0x10} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x09} };
    const parent_addr = primitives.Address{ .bytes = [_]u8{0x30} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x09} };
    var parent_code: std.ArrayList(u8) = .empty;
    defer parent_code.deinit(allocator);
    try parent_code.appendSlice(allocator, &.{ 0x60, 0x20, 0x5F, 0x5F, 0x5F, 0x5F, 0x73 });
    try parent_code.appendSlice(allocator, &callee_addr.bytes);
    try parent_code.appendSlice(allocator, &.{
        0x61, 0xC3, 0x50, 0xF1, // PUSH2 50000; CALL
        0x60, 0x20, 0x52, // PUSH1 32; MSTORE (store call status at offset 32)
        0x60, 0x40, 0x5F, 0xF3, // PUSH1 64; PUSH0; RETURN
    });

    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 20_000_000,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 1_000_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @as([32]u8, @splat(0)),
        .blob_base_fee = 1_000_000_000,
        .blob_versioned_hashes = &.{},
    };
    const tx_context = evm.TransactionContext{
        .gas_limit = 1_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    inline for (.{ false, true }) |use_jit| {
        var database = evm.Database.init(allocator);
        defer database.deinit();
        const callee_hash = try database.set_code(&callee_code);
        const parent_hash = try database.set_code(parent_code.items);
        try database.set_account(callee_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = callee_hash, .storage_root = @splat(0) });
        try database.set_account(parent_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = parent_hash, .storage_root = @splat(0) });
        try database.set_account(caller_addr.bytes, .{ .balance = std.math.maxInt(u256), .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
        try database.set_storage(callee_addr.bytes, 0, 5);

        const EvmT = evm.Evm(.{
            .enable_cold_tier0 = false,
            .enable_jit = use_jit,
            .jit_hot_threshold = 1,
        });
        var instance = try EvmT.init(allocator, &database, block_info, tx_context, 0, caller_addr);
        defer instance.deinit();

        for (0..2) |_| {
            var res = instance.call(.{ .call = .{
                .caller = caller_addr,
                .to = parent_addr,
                .value = 0,
                .input = &.{},
                .gas = 500_000,
            } });
            defer res.deinit(allocator);
            try std.testing.expect(res.success);
            try std.testing.expectEqual(@as(usize, 64), res.output.len);
            const observed_mutated = std.mem.readInt(u256, res.output[0..32], .big);
            const call_status = std.mem.readInt(u256, res.output[32..64], .big);
            try std.testing.expectEqual(@as(u256, 7), observed_mutated);
            try std.testing.expectEqual(@as(u256, 0), call_status);
            try std.testing.expectEqual(@as(u256, 5), try database.get_storage(callee_addr.bytes, 0));
        }
        if (comptime use_jit and EvmT.JitBridge.supported) {
            try std.testing.expect(instance.jit_bridge.stats.native_frames > 0);
        }
    }
}

test "child EXTCODECOPY exceeding configured memory_limit returns OutOfBounds without host_failure" {
    const allocator = std.testing.allocator;
    // Callee: EXTCODECOPY(addr=self, destOffset=98304, offset=0, size=1); STOP
    const callee_code = [_]u8{
        0x60, 0x01, // PUSH1 1 (size)
        0x5F, // PUSH0 (code offset)
        0x62, 0x01, 0x80, 0x00, // PUSH3 98304 (destOffset + 1 > 98304 memory_limit, still <= 0x100000)
        0x30, // ADDRESS
        0x3C, // EXTCODECOPY
        0x00, // STOP
    };
    const callee_addr = primitives.Address{ .bytes = [_]u8{0x21} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x09} };
    const caller_addr = primitives.Address{ .bytes = [_]u8{0x11} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x09} };
    const parent_addr = primitives.Address{ .bytes = [_]u8{0x31} ++ @as([18]u8, @splat(0)) ++ [_]u8{0x09} };
    var parent_code: std.ArrayList(u8) = .empty;
    defer parent_code.deinit(allocator);
    try parent_code.appendSlice(allocator, &.{ 0x5F, 0x5F, 0x5F, 0x5F, 0x5F, 0x73 });
    try parent_code.appendSlice(allocator, &callee_addr.bytes);
    try parent_code.appendSlice(allocator, &.{
        0x62, 0x03, 0x0D, 0x40, 0xF1, // PUSH3 200000; CALL
        0x5F, 0x52, // PUSH0; MSTORE (store call status)
        0x60, 0x20, 0x5F, 0xF3, // PUSH1 32; PUSH0; RETURN
    });

    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 20_000_000,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 1_000_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 7,
        .prev_randao = @as([32]u8, @splat(0)),
        .blob_base_fee = 1_000_000_000,
        .blob_versioned_hashes = &.{},
    };
    const tx_context = evm.TransactionContext{
        .gas_limit = 1_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .chain_id = 1,
        .allow_gas_price_below_base_fee = true,
    };

    inline for (.{ false, true }) |use_jit| {
        var database = evm.Database.init(allocator);
        defer database.deinit();
        const callee_hash = try database.set_code(&callee_code);
        const parent_hash = try database.set_code(parent_code.items);
        try database.set_account(callee_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = callee_hash, .storage_root = @splat(0) });
        try database.set_account(parent_addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = parent_hash, .storage_root = @splat(0) });
        try database.set_account(caller_addr.bytes, .{ .balance = std.math.maxInt(u256), .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });

        const EvmT = evm.Evm(.{
            .enable_cold_tier0 = false,
            .enable_jit = use_jit,
            .jit_hot_threshold = 1,
            .memory_limit = 98304,
        });
        var instance = try EvmT.init(allocator, &database, block_info, tx_context, 0, caller_addr);
        defer instance.deinit();

        var res = instance.call(.{ .call = .{
            .caller = caller_addr,
            .to = parent_addr,
            .value = 0,
            .input = &.{},
            .gas = 500_000,
        } });
        defer res.deinit(allocator);
        try std.testing.expect(res.success);
        try std.testing.expect(instance.host_failure == null);
        try std.testing.expectEqual(@as(usize, 32), res.output.len);
        try std.testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, res.output[0..32], .big));
        if (comptime use_jit and EvmT.JitBridge.supported) {
            try std.testing.expect(instance.jit_bridge.stats.native_frames > 0);
        }
    }
}
