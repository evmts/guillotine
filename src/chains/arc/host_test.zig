//! End-to-end tests for `ArcHost`: real Guillotine EVM + Arc consensus rules.
//!
//! Native transfers and fee routing, transaction-level blocklist, blob and gas-cap
//! rejection, the stateful precompiles reached directly, frame-rule detection, and
//! end-of-block gas accounting. USDC ERC-20 tests, including replays of Mainnet
//! transactions, are in `host_usdc_test.zig`.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");
const arc_host = @import("host.zig");

const arc = evm.chains.arc;
const contracts = arc.system_contracts;
const ArcHost = arc_host.ArcHost;
const Block = host_common.Block;
const Address = primitives.Address;
const Database = evm.Database;

const testing = std.testing;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const VALIDATOR = Address.fromU256(0xFEE);
const USDC: u256 = 1_000_000_000_000_000_000;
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

fn seedContract(db: *Database, addr: Address, code: []const u8) !void {
    const hash = try db.set_code(code);
    try db.set_account(addr.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = hash,
        .storage_root = @splat(0),
    });
}

fn zero8Block() Block {
    return .{
        .chain_id = 5_042,
        .number = 34_927_732,
        .timestamp = 1_796_550_599,
        .gas_limit = 30_000_000,
        .coinbase = VALIDATOR,
        .base_fee = BASE_FEE,
    };
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |account| account.balance else 0;
}

fn dynamicFee() host_common.Fee {
    return .{ .dynamic = .{ .max_fee_per_gas = 40 * GWEI, .max_priority_fee_per_gas = 5 * GWEI } };
}

test "E2E Arc: native USDC transfer pays base and priority fee to the beneficiary, burns nothing" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * USDC, 0);

    var host = try ArcHost(.mainnet, .ZERO8, .optimized).init(testing.allocator, &db, zero8Block());
    defer host.deinit();

    var receipt = try host.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 50_000,
        .fee = dynamicFee(),
        .value = USDC,
    });
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(@as(u256, 25 * GWEI), receipt.effective_gas_price);
    const expected = try arc.fees.settle(50_000, 21_000, BASE_FEE, 25 * GWEI);
    try testing.expectEqual(expected.base_fee_part, receipt.base_fee_paid);
    try testing.expectEqual(expected.priority_fee_part, receipt.priority_fee_paid);

    const validator = try balanceOf(&db, VALIDATOR);
    try testing.expectEqual(expected.beneficiary_credit, validator);
    try testing.expectEqual(USDC, try balanceOf(&db, RECIPIENT));
    // Exact conservation: no wei leaves supply.
    try testing.expectEqual(10 * USDC, (try balanceOf(&db, SENDER)) + USDC + validator);
}

test "E2E Arc: blocklisted sender, recipient of value and beneficiary make the transaction invalid" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * USDC, 0);
    const control = contracts.NATIVE_COIN_CONTROL.bytes;
    var host = try ArcHost(.mainnet, .ZERO8, .optimized).init(testing.allocator, &db, zero8Block());
    defer host.deinit();
    const tx = host_common.Transaction{
        .kind = .eip1559,
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 50_000,
        .fee = dynamicFee(),
        .value = 1,
    };

    try db.set_storage(control, contracts.blocklistSlot(RECIPIENT), 1);
    try testing.expectError(error.BlockedAddress, host.execute(tx));
    // Without value the recipient is not checked.
    var zero_value = tx;
    zero_value.value = 0;
    var ok = try host.execute(zero_value);
    defer ok.deinit(testing.allocator);
    try testing.expect(ok.success);
    try db.set_storage(control, contracts.blocklistSlot(RECIPIENT), 0);

    try db.set_storage(control, contracts.blocklistSlot(SENDER), 7);
    var next = tx;
    next.nonce = 1;
    try testing.expectError(error.BlockedAddress, host.execute(next));
    try db.set_storage(control, contracts.blocklistSlot(SENDER), 0);

    try db.set_storage(control, contracts.blocklistSlot(VALIDATOR), 1);
    try testing.expectError(error.BlockedBeneficiary, host.execute(next));
    try db.set_storage(control, contracts.blocklistSlot(VALIDATOR), 0);

    // Rejected transactions changed nothing: the nonce is still 1.
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, RECIPIENT));
}

test "E2E Arc: blob transactions, the EIP-7825 cap and invalid headers are rejected; KZG stays active" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * USDC, 0);
    const Host = ArcHost(.mainnet, .ZERO8, .optimized);
    var bad_block = zero8Block();
    bad_block.coinbase = primitives.ZERO_ADDRESS;
    try testing.expectError(error.ZeroBeneficiary, Host.init(testing.allocator, &db, bad_block));

    var host = try Host.init(testing.allocator, &db, zero8Block());
    defer host.deinit();
    try testing.expectError(error.ChainIdMismatch, host.setBlock(bad: {
        var block = zero8Block();
        block.chain_id = 1;
        break :bad block;
    }));

    var blob_hash: [32]u8 = @splat(0xaa);
    blob_hash[0] = 0x01;
    try testing.expectError(error.BlobTransactionsNotSupported, host.execute(.{
        .kind = .eip4844,
        .sender = SENDER,
        .to = RECIPIENT,
        .gas_limit = 50_000,
        .fee = dynamicFee(),
        .blob_hashes = &.{blob_hash},
        .max_fee_per_blob_gas = 10,
    }));
    try testing.expectError(error.GasLimitExceedsCap, host.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = RECIPIENT,
        .gas_limit = 16_777_217,
        .fee = dynamicFee(),
    }));

    // Arc keeps the KZG point evaluation precompile: malformed input fails the call.
    var kzg = try host.execute(.{
        .kind = .eip1559,
        .sender = SENDER,
        .to = arc.precompiles.KZG_POINT_EVAL_ADDRESS,
        .nonce = 0,
        .gas_limit = 100_000,
        .fee = dynamicFee(),
        .input = &.{ 0xde, 0xad },
    });
    defer kzg.deinit(testing.allocator);
    try testing.expect(!kzg.success);
    try testing.expectEqual(@as(u64, 100_000), kzg.gas_used);
}

test "E2E Arc: NativeCoinAuthority mint, failed mint rollback, and out-of-gas transfer rollback" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    // The token contract address as a funded code-less account, so it can call the
    // precompile directly as the only allowed caller.
    const token = contracts.NATIVE_FIAT_TOKEN;
    try seedEoa(&db, token, 10 * USDC, 0);
    try seedEoa(&db, SENDER, 3 * USDC, 0);
    const whale = Address.fromU256(0x77A1E);
    try seedEoa(&db, whale, std.math.maxInt(u256), 0);
    const authority = contracts.NATIVE_COIN_AUTHORITY;
    try db.set_storage(authority.bytes, contracts.TOTAL_SUPPLY_SLOT, 1_000);

    var host = try ArcHost(.mainnet, .ZERO8, .optimized).init(testing.allocator, &db, zero8Block());
    defer host.deinit();
    const selectors = arc.native_coin_authority;

    var mint_input: [68]u8 = undefined;
    mint_input[0..4].* = selectors.MINT_SELECTOR;
    std.mem.writeInt(u256, mint_input[4..36], RECIPIENT.toU256(), .big);
    std.mem.writeInt(u256, mint_input[36..68], 500, .big);
    var minted = try host.execute(.{
        .sender = token,
        .to = authority,
        .nonce = 0,
        .gas_limit = 200_000,
        .fee = dynamicFee(),
        .input = &mint_input,
    });
    defer minted.deinit(testing.allocator);
    try testing.expect(minted.success);
    try testing.expectEqual(@as(u8, 1), minted.output[31]);
    try testing.expectEqual(@as(u256, 500), try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(@as(u256, 1_500), try db.get_storage(authority.bytes, contracts.TOTAL_SUPPLY_SLOT));

    // Supply is written before the credit overflows; the revert must undo the write.
    std.mem.writeInt(u256, mint_input[4..36], whale.toU256(), .big);
    var overflow = try host.execute(.{
        .sender = token,
        .to = authority,
        .nonce = 1,
        .gas_limit = 200_000,
        .fee = dynamicFee(),
        .input = &mint_input,
    });
    defer overflow.deinit(testing.allocator);
    try testing.expect(!overflow.success);
    try testing.expectEqualSlices(u8, arc.precompile_state.ERR_OVERFLOW, overflow.output);
    try testing.expectEqual(@as(u256, 1_500), try db.get_storage(authority.bytes, contracts.TOTAL_SUPPLY_SLOT));
    try testing.expectEqual(@as(u256, std.math.maxInt(u256)), try balanceOf(&db, whale));

    // transfer(SENDER -> RECIPIENT): enough gas for the balance move, not for the log.
    var transfer_input: [100]u8 = undefined;
    transfer_input[0..4].* = selectors.TRANSFER_SELECTOR;
    std.mem.writeInt(u256, transfer_input[4..36], SENDER.toU256(), .big);
    std.mem.writeInt(u256, transfer_input[36..68], RECIPIENT.toU256(), .big);
    std.mem.writeInt(u256, transfer_input[68..100], USDC, .big);
    var intrinsic: u64 = 21_000;
    for (transfer_input) |byte| intrinsic += if (byte == 0) 4 else 16;
    // Two cold blocklist reads, cold `from`, cold `to`, two balance writes; log needs 1756 more.
    const before_log: u64 = 4_200 + 2_600 + 2_900 + 2_600 + 2_900;
    var starved = try host.execute(.{
        .sender = token,
        .to = authority,
        .nonce = 2,
        .gas_limit = intrinsic + before_log + 1_755,
        .fee = dynamicFee(),
        .input = &transfer_input,
    });
    defer starved.deinit(testing.allocator);
    try testing.expect(!starved.success);
    try testing.expectEqual(3 * USDC, try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u256, 500), try balanceOf(&db, RECIPIENT));

    var moved = try host.execute(.{
        .sender = token,
        .to = authority,
        .nonce = 3,
        .gas_limit = intrinsic + before_log + 1_756,
        .fee = dynamicFee(),
        .input = &transfer_input,
    });
    defer moved.deinit(testing.allocator);
    try testing.expect(moved.success);
    try testing.expectEqual(intrinsic + before_log + 1_756, moved.gas_used);
    try testing.expectEqual(2 * USDC, try balanceOf(&db, SENDER));
    try testing.expectEqual(USDC + 500, try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(@as(usize, 1), host.inner.vm.logs.items.len);
    const log0 = host.inner.vm.logAt(0);
    try testing.expect(log0.address.equals(contracts.SYSTEM_ADDRESS));
    try testing.expectEqual(contracts.TRANSFER_TOPIC, log0.topics[0]);
}

test "E2E Arc: unmodeled precompiles and frame-level transfer rules fail loudly" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * USDC, 0);
    // Forwards its call value to the address in calldata word 0.
    const forwarder = [_]u8{ 0x5f, 0x5f, 0x5f, 0x5f, 0x34, 0x5f, 0x35, 0x5a, 0xf1, 0x00 };
    try seedContract(&db, CONTRACT, &forwarder);
    const blocked = Address.fromU256(0xBADBAD);
    try db.set_storage(contracts.NATIVE_COIN_CONTROL.bytes, contracts.blocklistSlot(blocked), 1);

    var host = try ArcHost(.mainnet, .ZERO8, .optimized).init(testing.allocator, &db, zero8Block());
    defer host.deinit();

    try testing.expectError(error.ArcPrecompileNotModeled, host.execute(.{
        .sender = SENDER,
        .to = contracts.PQ_VERIFY,
        .gas_limit = 300_000,
        .fee = dynamicFee(),
    }));
    try testing.expectError(error.ArcPrecompileNotModeled, host.execute(.{
        .sender = SENDER,
        .to = contracts.CALL_FROM,
        .gas_limit = 300_000,
        .fee = dynamicFee(),
    }));
    try testing.expectError(error.ArcValueTransferRuleNotModeled, host.execute(.{
        .sender = SENDER,
        .to = primitives.ZERO_ADDRESS,
        .gas_limit = 50_000,
        .fee = dynamicFee(),
        .value = 1,
    }));

    var target: [32]u8 = @splat(0);
    @memcpy(target[12..], &blocked.bytes);
    try testing.expectError(error.ArcValueTransferRuleNotModeled, host.execute(.{
        .sender = SENDER,
        .to = CONTRACT,
        .gas_limit = 100_000,
        .fee = dynamicFee(),
        .value = 5,
        .input = &target,
    }));
    // Every failed attempt rolled back: nonce and balances are untouched.
    try testing.expectEqual(@as(u64, 0), (try db.get_account(SENDER.bytes)).?.nonce);
    try testing.expectEqual(10 * USDC, try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, blocked));

    @memcpy(target[12..], &RECIPIENT.bytes);
    var forwarded = try host.execute(.{
        .sender = SENDER,
        .to = CONTRACT,
        .gas_limit = 100_000,
        .fee = dynamicFee(),
        .value = 5,
        .input = &target,
    });
    defer forwarded.deinit(testing.allocator);
    try testing.expect(forwarded.success);
    try testing.expectEqual(@as(u256, 5), try balanceOf(&db, RECIPIENT));
}

test "E2E Arc: Zero9 rejects a value-bearing CREATE whose deploy address is blocklisted" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * USDC, 4);
    const deployed = contracts.createAddress(SENDER, 4);
    try db.set_storage(contracts.NATIVE_COIN_CONTROL.bytes, contracts.blocklistSlot(deployed), 1);
    var block = zero8Block();
    block.timestamp = arc.hardforks.MAINNET.zero9;

    var host = try ArcHost(.mainnet, .ZERO9, .optimized).init(testing.allocator, &db, block);
    defer host.deinit();
    const create = host_common.Transaction{
        .sender = SENDER,
        .to = null,
        .nonce = 4,
        .gas_limit = 200_000,
        .fee = dynamicFee(),
        .value = 1,
        .input = &.{0x00},
    };
    try testing.expectError(error.BlockedAddress, host.execute(create));
    try testing.expectError(error.ArcPrecompileNotModeled, host.execute(.{
        .sender = SENDER,
        .to = contracts.ED25519_VERIFY,
        .nonce = 4,
        .gas_limit = 100_000,
        .fee = dynamicFee(),
    }));

    var no_value = create;
    no_value.value = 0;
    var receipt = try host.execute(no_value);
    defer receipt.deinit(testing.allocator);
    try testing.expect(receipt.success);
    try testing.expect(receipt.created_address.?.equals(deployed));
}

test "E2E Arc: finishBlock reads ProtocolConfig, smooths gas used and stores the next base fee" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try arc_host.installMainnetGenesis(&db);
    var host = try ArcHost(.mainnet, .ZERO8, .optimized).init(testing.allocator, &db, zero8Block());
    defer host.deinit();

    // The genesis ProtocolConfig proxy and implementation bytecode answer feeParams().
    const params = (try host.feeParams()).?;
    try testing.expectEqual(arc.FeeParams.LIVE, params);

    // Quiet block: smoothed usage far below the 15M target, base fee held at the 20 gwei floor.
    const quiet = try host.finishBlock(48_950);
    try testing.expectEqual(@as(u64, 48_950), quiet.gas_used);
    try testing.expectEqual(@as(u64, 9_790), quiet.gas_used_smoothed);
    try testing.expectEqual(arc.eip1559.LIVE_MIN_BASE_FEE, quiet.next_base_fee);
    try testing.expectEqual(quiet, try host.gasValues(34_927_732));
    try arc.eip1559.verifyExtraData(&.{ 0, 0, 0, 4, 0xa8, 0x17, 0xc8, 0 }, quiet.next_base_fee);

    // Four full blocks pull the EMA over the 15M target and the base fee off the floor.
    var number: u64 = 34_927_733;
    var base_fee = quiet.next_base_fee;
    var last = quiet;
    while (number < 34_927_737) : (number += 1) {
        var block = zero8Block();
        block.number = number;
        block.base_fee = base_fee;
        try host.setBlock(block);
        last = try host.finishBlock(30_000_000);
        const expected = arc.eip1559.computeGasValues(
            .{ .gas_used = 30_000_000, .gas_limit = 30_000_000, .base_fee = base_fee },
            (try host.gasValues(number - 1)).gas_used_smoothed,
            params,
        );
        try testing.expectEqual(expected, last);
        base_fee = last.next_base_fee;
    }
    try testing.expect(last.gas_used_smoothed > 15_000_000);
    try testing.expect(last.next_base_fee > arc.eip1559.LIVE_MIN_BASE_FEE);
    try testing.expectError(error.BlockGasUsedExceedsLimit, host.finishBlock(30_000_001));
}

test {
    _ = @import("host_usdc_test.zig");
}
