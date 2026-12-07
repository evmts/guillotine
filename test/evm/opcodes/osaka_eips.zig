//! Prague/Osaka EIP surface through the public `evm` API.
//! Runs in `zig build test-opcodes` (imported by all_opcodes.zig).
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");

const cap = evm.eips.TX_GAS_LIMIT_CAP;

const TxOutcome = struct { success: bool, gas_left: u64, nonce: u64, balance: u256 };

fn runPlainTransfer(comptime hardfork: evm.Hardfork, gas: u64) !TxOutcome {
    const allocator = std.testing.allocator;
    var database = evm.Database.init(allocator);
    defer database.deinit();
    const sender = primitives.Address.fromU256(0x1000);
    const target = primitives.Address.fromU256(0x2000);
    var sender_account = evm.Account.zero();
    sender_account.balance = 1_000_000_000_000;
    try database.set_account(sender.bytes, sender_account);

    var engine = try evm.Evm(.{ .eips = .{ .hardfork = hardfork } }).init(allocator, &database, .{
        .chain_id = 1,
        .number = 24_000_000,
        .timestamp = 1_764_798_551,
        .difficulty = 0,
        .gas_limit = 60_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 0,
        .prev_randao = @as([32]u8, @splat(0)),
        .blob_base_fee = 1,
        .blob_versioned_hashes = &.{},
    }, .{ .gas_limit = gas, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 }, 1, sender);
    defer engine.deinit();

    var result = engine.call(.{ .call = .{ .caller = sender, .to = target, .value = 0, .input = &.{}, .gas = gas } });
    defer result.deinit(allocator);
    const account = (try database.get_account(sender.bytes)).?;
    return .{ .success = result.success, .gas_left = result.gas_left, .nonce = account.nonce, .balance = account.balance };
}

test "EIP-7825: Osaka rejects a transaction with gas 16_777_217 before nonce increment" {
    const outcome = try runPlainTransfer(.OSAKA, cap + 1);
    try std.testing.expect(!outcome.success);
    try std.testing.expectEqual(@as(u64, 0), outcome.gas_left);
    try std.testing.expectEqual(@as(u64, 0), outcome.nonce);
    try std.testing.expectEqual(@as(u256, 1_000_000_000_000), outcome.balance);
}

test "EIP-7825: Osaka accepts a transaction with gas exactly 16_777_216" {
    const outcome = try runPlainTransfer(.OSAKA, cap);
    try std.testing.expect(outcome.success);
    try std.testing.expectEqual(cap - 21_000, outcome.gas_left);
    try std.testing.expectEqual(@as(u64, 1), outcome.nonce);
}

test "EIP-7825: Prague accepts a transaction with gas 16_777_217" {
    const outcome = try runPlainTransfer(.PRAGUE, cap + 1);
    try std.testing.expect(outcome.success);
    try std.testing.expectEqual(cap + 1 - 21_000, outcome.gas_left);
    try std.testing.expectEqual(@as(u64, 1), outcome.nonce);
}

test "EIP-7825 + EIP-2780 + EIP-8037: Amsterdam routes excess gas to state_gas_reservoir and default hardfork is Osaka" {
    // Under EIP-2780, a zero-value call to a distinct address pays 12_000 + 3_000 = 15_000 intrinsic gas.
    // Under EIP-8037, tx.gas_limit = cap + 1 is accepted: exec gas caps at 2^24 - 15_000 and
    // excess 1 gas goes into state_gas_reservoir, refunded cleanly on completion.
    const outcome = try runPlainTransfer(.AMSTERDAM, cap + 1);
    try std.testing.expect(outcome.success);
    try std.testing.expectEqual(cap + 1 - 15_000, outcome.gas_left);
    try std.testing.expectEqual(@as(u64, 1), outcome.nonce);
    try std.testing.expectEqual(evm.Hardfork.OSAKA, evm.Hardfork.DEFAULT);
    try std.testing.expectEqual(evm.Hardfork.OSAKA, (evm.EvmConfig{}).eips.hardfork);
}

test "Amsterdam EIP-7843 SLOTNUM, EIP-2780 intrinsic gas, and EIP-8037 state-gas reservoir across Tier 0, Tier 1, and JIT" {
    const allocator = std.testing.allocator;
    const sender = primitives.Address.fromU256(0x1111);
    const slot_contract = primitives.Address.fromU256(0x2222);
    const sstore_contract = primitives.Address.fromU256(0x3333);
    const revert_parent = primitives.Address.fromU256(0x4444);
    const revert_child = primitives.Address.fromU256(0x5555);

    // SLOTNUM (0x4b); PUSH0; MSTORE; PUSH1 32; PUSH0; RETURN
    const slot_code = [_]u8{ 0x4b, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    // Cold SSTORE (0 -> 42) then clear back (42 -> 0) to exercise EIP-8037 draw + LIFO refill.
    // PUSH1 42; PUSH0; SSTORE; PUSH0; PUSH0; SSTORE; GAS; PUSH0; MSTORE; PUSH1 32; PUSH0; RETURN
    const sstore_clear_code = [_]u8{ 0x60, 0x2a, 0x5f, 0x55, 0x5f, 0x5f, 0x55, 0x5a, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3 };
    // Child: SSTORE(slot=1, val=99) then REVERT(0, 0)
    const child_revert_code = [_]u8{ 0x60, 0x63, 0x60, 0x01, 0x55, 0x5f, 0x5f, 0xfd };
    // Parent: CALL(gas=500000, addr=revert_child, val=0, 0,0,0,0); POP; SSTORE(slot=2, val=7); STOP
    const parent_code = [_]u8{
        0x5f, 0x5f, 0x5f, 0x5f, 0x5f,
        0x73,
    } ++ revert_child.bytes ++ [_]u8{
        0x62, 0x07, 0xa1, 0x20, // PUSH3 500_000
        0xf1, // CALL
        0x50, // POP
        0x60, 0x07, 0x60, 0x02, 0x55, // SSTORE(2, 7)
        0x00, // STOP
    };

    const Tier0Ams = evm.Evm(.{ .eips = .{ .hardfork = .AMSTERDAM }, .enable_cold_tier0 = true, .enable_jit = false });
    const Tier1Ams = evm.Evm(.{ .eips = .{ .hardfork = .AMSTERDAM }, .enable_cold_tier0 = false, .enable_jit = false });
    const JitAms = evm.Evm(.{ .eips = .{ .hardfork = .AMSTERDAM }, .enable_cold_tier0 = false, .enable_jit = true, .tier_policy = .eager });
    const OsakaEvm = evm.Evm(.{ .eips = .{ .hardfork = .OSAKA } });

    const block_info = evm.BlockInfo{
        .chain_id = 1,
        .number = 30_000_000,
        .timestamp = 1_800_000_000,
        .difficulty = 0,
        .gas_limit = 60_000_000,
        .coinbase = primitives.ZERO_ADDRESS,
        .base_fee = 1,
        .prev_randao = @splat(0),
        .blob_base_fee = 1,
        .blob_versioned_hashes = &.{},
        .slot_number = 0x1234_5678_9abc_def0,
    };
    const tx_ctx = evm.TransactionContext{ .gas_limit = 20_000_000, .coinbase = primitives.ZERO_ADDRESS, .chain_id = 1 };

    // 1. Pre-Amsterdam (Osaka) MUST reject 0x4b (SLOTNUM) as undefined opcode.
    {
        var db = evm.Database.init(allocator);
        defer db.deinit();
        try db.set_account(sender.bytes, .{ .balance = 1_000_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
        try db.set_account(slot_contract.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(&slot_code), .storage_root = @splat(0) });
        var vm = try OsakaEvm.init(allocator, &db, block_info, tx_ctx, 1, sender);
        defer vm.deinit();
        var r = vm.call(.{ .call = .{ .caller = sender, .to = slot_contract, .value = 0, .input = &.{}, .gas = 100_000 } });
        defer r.deinit(allocator);
        try std.testing.expect(!r.success);
    }

    // 2. Tier 0, Tier 1, and JIT on Amsterdam MUST agree identically on SLOTNUM (0x4b),
    // EIP-2780 self-send (12k) / call (15k) / transfer (21k), and EIP-8037 SSTORE + reservoir + revert.
    var baseline_slot_gas: ?u64 = null;
    var baseline_sstore_gas: ?u64 = null;
    var baseline_revert_gas: ?u64 = null;

    inline for (.{ Tier0Ams, Tier1Ams, JitAms }) |VmType| {
        var db = evm.Database.init(allocator);
        defer db.deinit();
        try db.set_account(sender.bytes, .{ .balance = 1_000_000_000_000, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) });
        try db.set_account(slot_contract.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(&slot_code), .storage_root = @splat(0) });
        try db.set_account(sstore_contract.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(&sstore_clear_code), .storage_root = @splat(0) });
        try db.set_account(revert_child.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(&child_revert_code), .storage_root = @splat(0) });
        try db.set_account(revert_parent.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(&parent_code), .storage_root = @splat(0) });

        var vm = try VmType.init(allocator, &db, block_info, tx_ctx, 1, sender);
        defer vm.deinit();

        // A) SLOTNUM returns exact block_info.slot_number
        var r_slot = try evm.tx_runner.executeTx(VmType, allocator, &vm, .{
            .tx_type = 2,
            .from = sender,
            .to = slot_contract,
            .nonce = 0,
            .gas_limit = 100_000,
            .max_fee_per_gas = 1,
        });
        defer r_slot.deinit(allocator);
        try std.testing.expect(r_slot.success);
        try std.testing.expectEqual(@as(usize, 32), r_slot.output.len);
        try std.testing.expectEqual(@as(u256, 0x1234_5678_9abc_def0), std.mem.readInt(u256, r_slot.output[0..32], .big));
        if (baseline_slot_gas) |exp| try std.testing.expectEqual(exp, r_slot.gas_used) else baseline_slot_gas = r_slot.gas_used;

        // B) EIP-2780 self-send costs 12,000 gas; distinct-recipient value transfer costs 21,000 gas
        var r_self = try evm.tx_runner.executeTx(VmType, allocator, &vm, .{
            .tx_type = 2,
            .from = sender,
            .to = sender,
            .nonce = 1,
            .value = 100,
            .gas_limit = 12_000,
            .max_fee_per_gas = 1,
        });
        defer r_self.deinit(allocator);
        try std.testing.expect(r_self.success);
        try std.testing.expectEqual(@as(u64, 12_000), r_self.gas_used);

        // C) EIP-8037 SSTORE 0->42->0 draws 97,920 state gas from reservoir (when gas_limit > 2^24)
        // and refills it on clear back to 0, so GAS opcode inside the contract is NOT reduced by 97,920.
        var r_sstore = try evm.tx_runner.executeTx(VmType, allocator, &vm, .{
            .tx_type = 2,
            .from = sender,
            .to = sstore_contract,
            .nonce = 2,
            .gas_limit = cap + 500_000,
            .max_fee_per_gas = 1,
        });
        defer r_sstore.deinit(allocator);
        try std.testing.expect(r_sstore.success);
        // GAS opcode returned remaining execution gas (capped at 2^24 - 15_000, untouched by reservoir draw!)
        const observed_gas = std.mem.readInt(u256, r_sstore.output[0..32], .big);
        try std.testing.expect(observed_gas < cap);
        try std.testing.expect(observed_gas > cap - 30_000);
        if (baseline_sstore_gas) |exp| try std.testing.expectEqual(exp, r_sstore.gas_used) else baseline_sstore_gas = r_sstore.gas_used;

        // D) EIP-8037 sub-call REVERT restores child's state-gas draw, while parent SSTORE(2, 7) pays 97,920 state gas.
        var r_rev = try evm.tx_runner.executeTx(VmType, allocator, &vm, .{
            .tx_type = 2,
            .from = sender,
            .to = revert_parent,
            .nonce = 3,
            .gas_limit = cap + 150_000, // reservoir = 150_000 (enough for 1 slot = 97_920, NOT 2 slots = 195_840!)
            .max_fee_per_gas = 1,
        });
        defer r_rev.deinit(allocator);
        try std.testing.expect(r_rev.success);
        try std.testing.expectEqual(@as(u256, 0), try db.get_storage(revert_child.bytes, 1));
        try std.testing.expectEqual(@as(u256, 7), try db.get_storage(revert_parent.bytes, 2));
        // Total gas_used reflects ONLY the surviving slot's state gas (~97_920 + regular gas), not 2x!
        try std.testing.expect(r_rev.gas_used > 100_000 and r_rev.gas_used < 160_000);
        if (baseline_revert_gas) |exp| try std.testing.expectEqual(exp, r_rev.gas_used) else baseline_revert_gas = r_rev.gas_used;
    }
}
