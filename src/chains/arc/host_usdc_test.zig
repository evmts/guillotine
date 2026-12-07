//! End-to-end USDC ERC-20 tests for `ArcHost`, running the Mainnet genesis
//! `FiatTokenProxy` + `NativeFiatTokenV2_2` bytecode against the native-coin precompiles.
//!
//! Two tests replay real Arc Mainnet transactions (read from `rpc.mainnet.arc.io` on
//! 2026-12-06) from their exact pre-state and require the on-chain gas used, logs and
//! post-balances, bit for bit.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");
const arc_host = @import("host.zig");

const arc = evm.chains.arc;
const contracts = arc.system_contracts;
const usdc = arc.usdc;
const ArcHost = arc_host.ArcHost;
const Block = host_common.Block;
const EvmProfile = host_common.EvmProfile;
const Address = primitives.Address;
const Database = evm.Database;

const testing = std.testing;
const TOKEN = contracts.NATIVE_FIAT_TOKEN;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const SPENDER = Address.fromU256(0x5BE4DE5);
const VALIDATOR = Address.fromU256(0xFEE);
const GWEI: u64 = 1_000_000_000;
const BASE_FEE: u64 = 20 * GWEI;

fn seedEoa(db: *Database, addr: Address, balance: u256, nonce: u64) !void {
    try db.set_account(addr.bytes, .{
        .balance = balance,
        .nonce = nonce,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
}

fn mainnetBlock(number: u64, timestamp: u64, coinbase: Address) Block {
    return .{
        .chain_id = 5_042,
        .number = number,
        .timestamp = timestamp,
        .gas_limit = 30_000_000,
        .coinbase = coinbase,
        .base_fee = BASE_FEE,
    };
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |account| account.balance else 0;
}

/// Live `FiatTokenProxy` storage that differs from genesis at block 34,927,731:
/// pauser (slot 1), blacklister (slot 2) and master minter (slot 8).
fn applyLiveTokenStorage(db: *Database) !void {
    try db.set_storage(TOKEN.bytes, 1, 0x51fa31e029abf0ce307bca9ee6bf48aed6345212);
    try db.set_storage(TOKEN.bytes, 2, 0x2a2b7ff330f15f9a8c52af5fec27d775f5138467);
    try db.set_storage(TOKEN.bytes, 8, 0x15a6e6899ad7387ee1aae23041e3eb29ba11140e3);
}

fn tokenCall(nonce: u64, input: []const u8) host_common.Transaction {
    return .{
        .kind = .eip1559,
        .sender = SENDER,
        .to = TOKEN,
        .nonce = nonce,
        .gas_limit = 200_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 40 * GWEI, .max_priority_fee_per_gas = 5 * GWEI } },
        .input = input,
    };
}

test "E2E Arc: replay of Mainnet USDC transfer 0x0efdcf7b... matches gas, logs and balances" {
    // Block 34,927,732, the only transaction in the block. Sender and recipient are
    // EIP-7702 delegated accounts.
    const from = Address.fromU256(0xabb2b9f68e78895de8d108c393cf72695b816f42);
    const to = Address.fromU256(0x8f811d0f6628cf282dc9195178518dac440d318e);
    const miner = Address.fromU256(0xefd77206fec6a50e653e4dfaac0197b44d00a4fd);
    const from_before: u256 = 0x4128a84e9311531da3;
    const miner_before: u256 = 0xa20c239114f0bb6175c;
    const amount: u256 = 0x22ea64; // 2.288228 USDC

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try arc_host.installMainnetGenesis(&db);
    try applyLiveTokenStorage(&db);
    try seedEoa(&db, from, from_before, 0xe1f);
    try db.set_delegation(from.bytes, Address.fromU256(0x63c0c19a282a1b52b07dd5a65b58948a07dae32b).bytes);
    try seedEoa(&db, to, 0, 1);
    try db.set_delegation(to.bytes, Address.fromU256(0xccdd769b4946ffa1f2ca06ee022d0b8df068547d).bytes);
    try seedEoa(&db, miner, miner_before, 1);

    const block = mainnetBlock(34_927_732, 0x6b152fc7, miner);
    try testing.expectEqual(arc.ArcSpecId.ZERO8, try arc.hardforks.MAINNET.specAt(block.timestamp));
    var host = try ArcHost(.mainnet, .ZERO8, .optimized).init(testing.allocator, &db, block);
    defer host.deinit();

    const input = usdc.encodeTransfer(to, amount);
    var receipt = try host.execute(.{
        .kind = .eip1559,
        .sender = from,
        .to = TOKEN,
        .nonce = 0xe1f,
        .gas_limit = 0xc0ba,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 0x9502f9000, .max_priority_fee_per_gas = 0x12a05f200 } },
        .input = &input,
    });
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 0xbf36), receipt.gas_used); // 48,950
    try testing.expectEqual(@as(u256, 0x5d21dba00), receipt.effective_gas_price);
    try testing.expectEqual(@as(u8, 1), receipt.output[31]);

    // On-chain post-state: the miner received the whole fee, the recipient 2.288228e18 wei.
    try testing.expectEqual(@as(u256, 0x4108e28a56802da1a3), try balanceOf(&db, from));
    try testing.expectEqual(@as(u256, 0x1fc16b3e111a4000), try balanceOf(&db, to));
    try testing.expectEqual(@as(u256, 0xa20c23d6a4d8bc1535c), try balanceOf(&db, miner));
    try testing.expectEqual(try usdc.toNative(amount), try balanceOf(&db, to));

    // Receipt logs: the 18-decimal system Transfer, then the 6-decimal token Transfer.
    try testing.expectEqual(@as(usize, 2), host.inner.vm.logs.items.len);
    const log0 = host.inner.vm.logAt(0);
    const log1 = host.inner.vm.logAt(1);
    try testing.expect(log0.address.equals(contracts.SYSTEM_ADDRESS));
    try testing.expect(log1.address.equals(TOKEN));
    for ([_]@TypeOf(log0){ log0, log1 }) |log| {
        try testing.expectEqual(contracts.TRANSFER_TOPIC, log.topics[0]);
        try testing.expectEqual(from.toU256(), log.topics[1]);
        try testing.expectEqual(to.toU256(), log.topics[2]);
    }
    try testing.expectEqual(@as(u256, 0x1fc16b3e111a4000), std.mem.readInt(u256, log0.data[0..32], .big));
    try testing.expectEqual(amount, std.mem.readInt(u256, log1.data[0..32], .big));

    // The block's extra_data (0x00000004a817c800) is the next base fee it computed.
    const values = try host.finishBlock(receipt.gas_used);
    try arc.eip1559.verifyExtraData(&.{ 0, 0, 0, 4, 0xa8, 0x17, 0xc8, 0 }, values.next_base_fee);
}

test "E2E Arc: replay of Mainnet USDC self-transfer 0x3eeb99b9... (legacy tx) matches gas and logs" {
    // Block 34,927,709, the only transaction in the block: transfer(self, 2.998718 USDC).
    const from = Address.fromU256(0x9f96307675678b23c0436844a3f5f971d6269445);
    const miner = Address.fromU256(0x2756042d816a74117c0bc0bb2caed145ecf88b3f);
    const from_before: u256 = 0x29a5aac2b804c000;
    const miner_before: u256 = 0x47122c132b3a08cd33c;

    var db = Database.init(testing.allocator);
    defer db.deinit();
    try arc_host.installMainnetGenesis(&db);
    try applyLiveTokenStorage(&db);
    try seedEoa(&db, from, from_before, 2);
    try db.set_delegation(from.bytes, Address.fromU256(0x1c08930b2d330447e6c05b5be8c4caf172b4a174).bytes);
    try seedEoa(&db, miner, miner_before, 0);

    var host = try ArcHost(.mainnet, .ZERO8, .optimized).init(
        testing.allocator,
        &db,
        mainnetBlock(34_927_709, 0x6b152fba, miner),
    );
    defer host.deinit();

    const input = usdc.encodeTransfer(from, 0x2dc1be);
    var receipt = try host.execute(.{
        .kind = .legacy,
        .sender = from,
        .to = TOKEN,
        .nonce = 2,
        .gas_limit = 0xc9e2,
        .fee = .{ .legacy = 0x9502f9000 },
        .input = &input,
    });
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 0xa6c6), receipt.gas_used); // 42,694
    try testing.expectEqual(@as(u256, 0x299f998fdbdb6000), try balanceOf(&db, from));
    try testing.expectEqual(@as(u256, 0x47122c743e67cb6333c), try balanceOf(&db, miner));
    // A self-transfer emits no system log: only the token's own Transfer.
    const logs = host.inner.vm.logs.items;
    try testing.expectEqual(@as(usize, 1), logs.len);
    try testing.expect(logs[0].address.equals(TOKEN));
}

test "E2E Arc: USDC metadata, 6-decimal balanceOf truncation and totalSupply" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try arc_host.installMainnetGenesis(&db);
    // 5 USDC, 1 micro-USDC, and 999,999,999,999 wei of dust the ERC-20 view cannot see.
    const native: u256 = 5 * usdc.ONE_USDC_NATIVE + 1_999_999_999_999;
    try seedEoa(&db, SENDER, native + usdc.ONE_USDC_NATIVE, 0);
    try seedEoa(&db, RECIPIENT, native, 0);
    var host = try ArcHost(.mainnet, .ZERO8, .optimized).init(
        testing.allocator,
        &db,
        mainnetBlock(34_927_732, 0x6b152fc7, VALIDATOR),
    );
    defer host.deinit();

    var balance = try host.execute(tokenCall(0, &usdc.encodeBalanceOf(RECIPIENT)));
    defer balance.deinit(testing.allocator);
    try testing.expectEqual(@as(u256, 5_000_001), std.mem.readInt(u256, balance.output[0..32], .big));
    try testing.expectEqual(usdc.fromNative(native), std.mem.readInt(u256, balance.output[0..32], .big));

    var decimals = try host.execute(tokenCall(1, &usdc.DECIMALS_SELECTOR));
    defer decimals.deinit(testing.allocator);
    try testing.expectEqual(@as(u256, 6), std.mem.readInt(u256, decimals.output[0..32], .big));

    var symbol = try host.execute(tokenCall(2, &usdc.SYMBOL_SELECTOR));
    defer symbol.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 96), symbol.output.len);
    try testing.expectEqualStrings(usdc.SYMBOL, symbol.output[64..68]);

    var name = try host.execute(tokenCall(3, &usdc.NAME_SELECTOR));
    defer name.deinit(testing.allocator);
    try testing.expectEqualStrings(usdc.NAME, name.output[64..68]);

    // totalSupply() is the NativeCoinAuthority supply slot scaled down to 6 decimals.
    var supply = try host.execute(tokenCall(4, &usdc.TOTAL_SUPPLY_SELECTOR));
    defer supply.deinit(testing.allocator);
    try testing.expectEqual(@as(u256, 10_000 * usdc.ONE_USDC_ERC20), std.mem.readInt(u256, supply.output[0..32], .big));
}

test "E2E Arc: USDC approve, allowance, transferFrom and blacklisted recipient" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try arc_host.installMainnetGenesis(&db);
    try seedEoa(&db, SENDER, 10 * usdc.ONE_USDC_NATIVE, 0);
    try seedEoa(&db, SPENDER, usdc.ONE_USDC_NATIVE, 0);
    var host = try ArcHost(.mainnet, .ZERO8, .optimized).init(
        testing.allocator,
        &db,
        mainnetBlock(34_927_732, 0x6b152fc7, VALIDATOR),
    );
    defer host.deinit();

    var approve = try host.execute(tokenCall(0, &usdc.encodeApprove(SPENDER, 3_000_000)));
    defer approve.deinit(testing.allocator);
    try testing.expect(approve.success);

    var allowance = try host.execute(tokenCall(1, &usdc.encodeAllowance(SENDER, SPENDER)));
    defer allowance.deinit(testing.allocator);
    try testing.expectEqual(@as(u256, 3_000_000), std.mem.readInt(u256, allowance.output[0..32], .big));

    const sender_before = try balanceOf(&db, SENDER);
    var pull = tokenCall(0, &usdc.encodeTransferFrom(SENDER, RECIPIENT, 2_500_000));
    pull.sender = SPENDER;
    var pulled = try host.execute(pull);
    defer pulled.deinit(testing.allocator);
    try testing.expect(pulled.success);
    try testing.expectEqual(@as(u256, 2_500_000) * usdc.DECIMALS_SCALING_FACTOR, try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(sender_before - 2_500_000 * usdc.DECIMALS_SCALING_FACTOR, try balanceOf(&db, SENDER));

    // The allowance is spent: a second pull of 1 USDC exceeds the remaining 0.5.
    var over = tokenCall(1, &usdc.encodeTransferFrom(SENDER, RECIPIENT, 1_000_000));
    over.sender = SPENDER;
    var rejected = try host.execute(over);
    defer rejected.deinit(testing.allocator);
    try testing.expect(!rejected.success);

    // A blocklisted recipient makes the token revert; the transaction itself is valid.
    const blocked = Address.fromU256(0xBADBAD);
    try db.set_storage(contracts.NATIVE_COIN_CONTROL.bytes, contracts.blocklistSlot(blocked), 1);
    var to_blocked = try host.execute(tokenCall(2, &usdc.encodeTransfer(blocked, 1)));
    defer to_blocked.deinit(testing.allocator);
    try testing.expect(!to_blocked.success);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, blocked));

    // More than the balance: SafeMath and the native balance check revert.
    var too_much = try host.execute(tokenCall(3, &usdc.encodeTransfer(RECIPIENT, 1_000_000_000_000)));
    defer too_much.deinit(testing.allocator);
    try testing.expect(!too_much.success);
}

test "E2E Arc: portable, optimized and JIT EvmProfiles agree on USDC transfers" {
    var baseline_gas: ?[4]u64 = null;
    var baseline_validator: ?u256 = null;

    // All 7 profiles are parity-checked in bench/chains/arc/bench_arc.zig.
    const ci_profiles = [_]EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try arc_host.installMainnetGenesis(&db);
        try seedEoa(&db, SENDER, 100 * usdc.ONE_USDC_NATIVE, 0);

        var host = try ArcHost(.mainnet, .ZERO8, profile).init(
            testing.allocator,
            &db,
            mainnetBlock(34_927_732, 0x6b152fc7, VALIDATOR),
        );
        defer host.deinit();

        // Four sequential transfers exercise Tier 1 promotion and JIT admission (threshold 2).
        var gas: [4]u64 = undefined;
        var nonce: u64 = 0;
        while (nonce < 4) : (nonce += 1) {
            var receipt = try host.execute(tokenCall(nonce, &usdc.encodeTransfer(RECIPIENT, 1_250_000)));
            defer receipt.deinit(testing.allocator);
            try testing.expect(receipt.success);
            gas[nonce] = receipt.gas_used;
        }
        try testing.expectEqual(@as(u256, 5 * usdc.ONE_USDC_NATIVE), try balanceOf(&db, RECIPIENT));
        // The first transfer creates the recipient account (25,000 gas); later ones do not.
        try testing.expectEqual(gas[0] - 25_000, gas[1]);
        try testing.expectEqual(gas[1], gas[3]);
        const validator = try balanceOf(&db, VALIDATOR);
        if (baseline_gas) |expected| {
            try testing.expectEqual(expected, gas);
            try testing.expectEqual(baseline_validator.?, validator);
        } else {
            baseline_gas = gas;
            baseline_validator = validator;
        }
        // Conservation across sender, recipient and validator.
        const total = (try balanceOf(&db, SENDER)) + (try balanceOf(&db, RECIPIENT)) + validator;
        try testing.expectEqual(@as(u256, 100 * usdc.ONE_USDC_NATIVE), total);
    }
}
