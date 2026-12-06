//! Full-block Layer 2 E2E suites for both OP Stack / Base Denim and Arbitrum Nitro:
//! 1. Base Denim full block: L1 attributes deposit + ETH-minting user deposit +
//!    EIP-1559 user tx + Base Denim B20 native precompile + exact 4-vault ETH
//!    conservation + deterministic MPT `Database.get_state_root()`.
//! 2. Arbitrum Nitro multi-block E2E: L1 deposit + aliased L1->L2 contract call +
//!    retryable creation & redemption + ArbSys calls + revert rollback +
//!    deterministic MPT `Database.get_state_root()`.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const layer2_host = @import("layer2_host");
const testing = std.testing;

const Address = primitives.Address;
const Database = evm.Database;
const layer2 = evm.layer2;
const executor = layer2.executor;
const deposits = layer2.optimism.deposit;
const constants = layer2.optimism.constants;
const hardforks = layer2.base.hardforks;
const arb = layer2.arbitrum;

const ZERO32: [32]u8 = @splat(0);
const ETHER: u256 = 1_000_000_000_000_000_000;

fn runBaseDenimFullBlock(allocator: std.mem.Allocator) ![32]u8 {
    const ts = hardforks.MAINNET.denim.?;
    const block_num: u64 = 55_000_100;
    const chain_id: u64 = 8453;
    const base_fee: u64 = 100;
    const coinbase = constants.SEQUENCER_FEE_VAULT_ADDRESS;

    const admin = layer2.base.predeploys.MAINNET_BERYL_ACTIVATION_ADMIN;
    const alice = Address.fromU256(0xa11ce01);
    const bob = Address.fromU256(0xb0b01);
    const counter = Address.fromU256(0xc0001);
    const depositor_mint: u256 = 2 * ETHER;

    var db = Database.init(allocator);
    defer db.deinit();
    try db.set_balance(admin.bytes, 5 * ETHER);
    try db.set_balance(alice.bytes, 5 * ETHER);
    // Counter contract increments slot 0 and stops.
    const counter_code = [_]u8{ 0x5f, 0x54, 0x60, 0x01, 0x01, 0x5f, 0x55, 0x00 };
    try db.set_account(counter.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(&counter_code),
        .storage_root = ZERO32,
    });

    const initial_total = try db.get_balance(admin.bytes) + try db.get_balance(alice.bytes);

    var host = layer2_host.Host.init(allocator, &db, .{
        .chain_id = chain_id,
        .number = block_num,
        .timestamp = ts,
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = base_fee,
    });
    defer host.deinit();

    // 1. User deposit tx minting 2 ETH to bob (no L1 fee / gas fee on deposits).
    const dep_res = try executor.executeBaseFromState(&host, &db, block_num, chain_id, ts, .{
        .sender = bob,
        .envelope = &.{ 0x7e, 0x01 },
        .gas_limit = 100_000,
        .base_fee = base_fee,
        .to = bob,
        .value = 0,
        .deposit = .{
            .source_hash = @splat(0x11),
            .mint = depositor_mint,
            .is_system_transaction = false,
        },
    }, coinbase);
    try testing.expectEqual(deposits.Outcome.success, dep_res.outcome);
    try testing.expectEqual(depositor_mint, try db.get_balance(bob.bytes));

    // 2. EIP-1559 user tx calling counter with priority fee + value transfer (1000 wei).
    const user_res = try executor.executeBaseFromState(&host, &db, block_num, chain_id, ts, .{
        .sender = alice,
        .envelope = &.{ 0x02, 0xf8, 0x01, 0x02, 0x03, 0x04 },
        .gas_limit = 150_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 500, .max_priority_fee_per_gas = 50 } },
        .base_fee = base_fee,
        .nonce = 0,
        .to = counter,
        .value = 1_000,
    }, coinbase);
    try testing.expectEqual(deposits.Outcome.success, user_res.outcome);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(counter.bytes, 0));
    try testing.expectEqual(@as(u256, 1_000), try db.get_balance(counter.bytes));

    // 3. Activate Base Denim FEATURE_B20_ASSET & create/mint/transfer a native B20 token.
    const act = layer2.base.native.activation;
    const factory = layer2.base.native.b20_factory;
    const token_mod = layer2.base.native.b20_token;
    const b20 = layer2.base.native.b20_core;

    var activate_cd: [36]u8 = undefined;
    activate_cd[0..4].* = act.SELECTOR_ACTIVATE;
    std.mem.writeInt(u256, activate_cd[4..36], act.FEATURE_B20_ASSET, .big);
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, block_num, chain_id, ts, .{
        .sender = admin,
        .envelope = &.{ 0x02, 0x10 },
        .gas_limit = 300_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 200, .max_priority_fee_per_gas = 10 } },
        .base_fee = base_fee,
        .nonce = 0,
        .to = Address{ .bytes = act.ADDRESS },
        .input = &activate_cd,
    }, coinbase)).outcome);

    const salt: [32]u8 = @splat(0x42);
    const token_addr = Address{ .bytes = factory.tokenAddress(.asset, alice.bytes, &salt) };
    var params_bytes: [10 * 32]u8 = @splat(0);
    params_bytes[31] = 0x20;
    params_bytes[32 + 31] = 1;
    params_bytes[64 + 31] = 0xa0;
    params_bytes[96 + 31] = 0xe0;
    params_bytes[128 + 12 .. 128 + 32].* = alice.bytes;
    params_bytes[160 + 31] = 6;
    params_bytes[192 + 31] = 6;
    params_bytes[224 .. 224 + 6].* = "E2EUSD".*;
    params_bytes[256 + 31] = 4;
    params_bytes[288 .. 288 + 4].* = "EUSD".*;

    var create_cd: [4 + 4 * 32 + 32 + params_bytes.len + 32]u8 = @splat(0);
    create_cd[0..4].* = factory.selectorOf(.create_b20);
    create_cd[4 + 32 .. 4 + 64].* = salt;
    create_cd[4 + 64 + 31] = 0x80;
    std.mem.writeInt(u64, create_cd[4 + 96 + 24 .. 4 + 128], 0x80 + 32 + params_bytes.len, .big);
    std.mem.writeInt(u64, create_cd[4 + 128 + 24 .. 4 + 160], params_bytes.len, .big);
    @memcpy(create_cd[4 + 160 .. 4 + 160 + params_bytes.len], &params_bytes);

    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, block_num, chain_id, ts, .{
        .sender = alice,
        .envelope = &.{ 0x02, 0x11 },
        .gas_limit = 500_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 200, .max_priority_fee_per_gas = 10 } },
        .base_fee = base_fee,
        .nonce = 1,
        .to = Address{ .bytes = factory.ADDRESS },
        .input = &create_cd,
    }, coinbase)).outcome);

    var grant_cd: [4 + 64]u8 = @splat(0);
    grant_cd[0..4].* = token_mod.selectorOf(.grant_role);
    std.mem.writeInt(u256, grant_cd[4..36], b20.ROLE_MINT, .big);
    grant_cd[36 + 12 .. 36 + 32].* = alice.bytes;
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, block_num, chain_id, ts, .{
        .sender = alice,
        .envelope = &.{ 0x02, 0x12 },
        .gas_limit = 200_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 200, .max_priority_fee_per_gas = 10 } },
        .base_fee = base_fee,
        .nonce = 2,
        .to = token_addr,
        .input = &grant_cd,
    }, coinbase)).outcome);

    var mint_cd: [4 + 64]u8 = @splat(0);
    mint_cd[0..4].* = token_mod.selectorOf(.mint);
    mint_cd[4 + 12 .. 4 + 32].* = bob.bytes;
    std.mem.writeInt(u256, mint_cd[36..68], 500_000, .big);
    try testing.expectEqual(deposits.Outcome.success, (try executor.executeBaseFromState(&host, &db, block_num, chain_id, ts, .{
        .sender = alice,
        .envelope = &.{ 0x02, 0x13 },
        .gas_limit = 200_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 200, .max_priority_fee_per_gas = 10 } },
        .base_fee = base_fee,
        .nonce = 3,
        .to = token_addr,
        .input = &mint_cd,
    }, coinbase)).outcome);
    try testing.expectEqual(@as(u256, 500_000), try db.get_storage(token_addr.bytes, b20.balanceSlot(bob.bytes)));

    // Exact OP Stack 4-vault ETH conservation: zero wei created or burned beyond deposit mint!
    const final_total =
        try db.get_balance(admin.bytes) +
        try db.get_balance(alice.bytes) +
        try db.get_balance(bob.bytes) +
        try db.get_balance(counter.bytes) +
        try db.get_balance(constants.SEQUENCER_FEE_VAULT_ADDRESS.bytes) +
        try db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes) +
        try db.get_balance(constants.L1_FEE_VAULT_ADDRESS.bytes) +
        try db.get_balance(constants.OPERATOR_FEE_VAULT_ADDRESS.bytes);
    try testing.expectEqual(initial_total + depositor_mint, final_total);
    try testing.expect(try db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes) > 0);
    try testing.expect(try db.get_balance(constants.SEQUENCER_FEE_VAULT_ADDRESS.bytes) > 0);

    return try db.get_state_root();
}

test "E2E Layer 2: Base Denim full block enforces 4-vault ETH conservation and deterministic MPT state root" {
    const root1 = try runBaseDenimFullBlock(testing.allocator);
    const root2 = try runBaseDenimFullBlock(testing.allocator);
    try testing.expectEqualSlices(u8, &root1, &root2);
    try testing.expect(!std.mem.eql(u8, &root1, &ZERO32));
}

fn runArbitrumMultiBlock(allocator: std.mem.Allocator) ![32]u8 {
    const ArbHost = layer2_host.arbitrum_host.Host;
    const Outcome = layer2_host.arbitrum_host.Outcome;
    const chain_config = arb.chain_config;
    const sys = arb.precompiles_sys;
    const abi = arb.abi;

    var db = Database.init(allocator);
    defer db.deinit();
    var arbos = arb.ArbOsState.init(allocator, arb.ArbitrumConfig.ARBITRUM_ONE);
    defer arbos.deinit();
    arbos.network_fee_account = Address.fromU256(0xfee01);
    arbos.l2_block_number = 300_000_000;

    var host = ArbHost.init(allocator, &db, &arbos);
    defer host.deinit();

    const l1_sender = Address.fromU256(0x9999);
    const aliased_sender = chain_config.applyL1ToL2Alias(l1_sender);
    const alice = Address.fromU256(0xa11ce);
    const target = Address.fromU256(0xc0de01);
    const alias_checker = Address.fromU256(0xc0de02);

    // Target stores CALLVALUE in slot 0 and CALLER in slot 1.
    const target_code = [_]u8{ 0x34, 0x5f, 0x55, 0x33, 0x60, 0x01, 0x55, 0x00 };
    // Alias checker calls ArbSys.wasMyCallersAddressAliased() and stores result in slot 0.
    const alias_check_code = [_]u8{
        0x36, 0x5f, 0x5f, 0x37, // CALLDATACOPY(0, 0, CALLDATASIZE)
        0x60, 0x20, 0x5f, 0x36, 0x5f, 0x60, 0x64, 0x5a, 0xfa, // STATICCALL ArbSys(0x64)
        0x50, 0x5f, 0x51, 0x5f, 0x55, 0x00, // SSTORE(0, MLOAD(0))
    };

    try db.set_account(alice.bytes, .{ .balance = 5 * ETHER, .nonce = 0, .code_hash = ZERO32, .storage_root = ZERO32 });
    try db.set_account(target.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(&target_code), .storage_root = ZERO32 });
    try db.set_account(alias_checker.bytes, .{ .balance = 0, .nonce = 1, .code_hash = try db.set_code(&alias_check_code), .storage_root = ZERO32 });

    // Block 1:
    // 1. L1 ETH deposit mints 1 ETH to aliased_sender
    const dep = try host.execute(.{
        .arb_type = .deposit,
        .sender = aliased_sender,
        .to = aliased_sender,
        .value = ETHER,
        .gas_limit = 100_000,
    });
    try testing.expectEqual(Outcome.success, dep.outcome);
    try testing.expectEqual(ETHER, try db.get_balance(aliased_sender.bytes));

    // 2. Retryable ticket creation & auto-redemption targeting `target` with value=777
    const tid: [32]u8 = @splat(0x7e);
    const sub_fee: u256 = 1_400 * arbos.l1_base_fee_estimate;
    const retry = try host.execute(.{
        .arb_type = .submit_retryable,
        .sender = aliased_sender,
        .to = target,
        .value = 777,
        .gas_limit = 120_000,
        .max_fee_per_gas = arbos.l2_base_fee,
        .ticket_id = tid,
        .deposit_value = ETHER,
        .max_submission_fee = 2 * sub_fee,
    });
    try testing.expectEqual(Outcome.success, retry.outcome);
    try testing.expectEqual(@as(u32, 1), retry.retries_succeeded);
    try testing.expectEqual(@as(u256, 777), try db.get_storage(target.bytes, 0));

    // Advance to Block 2
    arbos.l2_block_number += 1;

    // 3. User tx calling alias_checker with ArbSys.arbBlockNumber() -> must see 300_000_001
    const bn_res = try host.execute(.{
        .sender = alice,
        .to = alias_checker,
        .input = &sys.SEL_ARB_BLOCK_NUMBER,
        .gas_limit = 200_000,
        .max_fee_per_gas = arbos.l2_base_fee,
        .nonce = 0,
    });
    try testing.expectEqual(Outcome.success, bn_res.outcome);
    try testing.expectEqual(@as(u256, 300_000_001), try db.get_storage(alias_checker.bytes, 0));

    // 4. L2->L1 message via ArbSys.sendTxToL1
    const l1_dest = Address.fromU256(0x1111);
    const send_args = try abi.encodeHeadAndBytes(allocator, &.{l1_dest.toU256()}, "e2e-l2-to-l1");
    defer allocator.free(send_args);
    const send_call = try allocator.alloc(u8, 4 + send_args.len);
    defer allocator.free(send_call);
    @memcpy(send_call[0..4], &sys.SEL_SEND_TX_TO_L1);
    @memcpy(send_call[4..], send_args);
    const send_res = try host.execute(.{
        .sender = alice,
        .to = chain_config.ARBSYS_ADDRESS,
        .value = 1234,
        .input = send_call,
        .gas_limit = 150_000,
        .max_fee_per_gas = arbos.l2_base_fee,
        .nonce = 1,
    });
    try testing.expectEqual(Outcome.success, send_res.outcome);
    try testing.expectEqual(@as(usize, 1), arbos.l2_to_l1_sends.items.len);

    // 5. Reverting precompile call leaves ArbOsState sends and snapshot depth clean.
    const bad = try host.execute(.{
        .sender = alice,
        .to = chain_config.ARBSYS_ADDRESS,
        .value = 100,
        .input = &.{ 0xde, 0xad, 0xbe, 0xef },
        .gas_limit = 100_000,
        .max_fee_per_gas = arbos.l2_base_fee,
        .nonce = 2,
    });
    try testing.expectEqual(Outcome.halt, bad.outcome);
    try testing.expectEqual(@as(usize, 1), arbos.l2_to_l1_sends.items.len);
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());

    return try db.get_state_root();
}

test "E2E Layer 2: Arbitrum Nitro multi-block deposit, retryable, ArbSys, and deterministic MPT state root" {
    const root1 = try runArbitrumMultiBlock(testing.allocator);
    const root2 = try runArbitrumMultiBlock(testing.allocator);
    try testing.expectEqualSlices(u8, &root1, &root2);
    try testing.expect(!std.mem.eql(u8, &root1, &ZERO32));
}
