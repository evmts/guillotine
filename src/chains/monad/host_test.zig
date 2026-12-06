//! End-to-end tests of `MonadHost`: the real Guillotine EVM under Monad consensus rules.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");
const monad_host = @import("host.zig");

const monad = evm.chains.monad;
const MonadHost = monad_host.MonadHost;
const EvmProfile = host_common.EvmProfile;
const Block = host_common.Block;
const Address = primitives.Address;
const Database = evm.Database;
const Account = evm.Account;

const testing = std.testing;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const DELEGATE = Address.fromU256(0xDE1E);
const COINBASE = Address.fromU256(0xC01B);
const MON: u256 = 1_000_000_000_000_000_000;
const GWEI: u64 = 1_000_000_000;
const BASE_FEE: u64 = 100 * GWEI;
const MAX_FEE: u256 = 102 * GWEI;
const TIP: u256 = 2 * GWEI;
const FEE = host_common.Fee{ .dynamic = .{ .max_fee_per_gas = MAX_FEE, .max_priority_fee_per_gas = TIP } };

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

fn seedDelegated(db: *Database, addr: Address, balance: u256, target: Address) !void {
    try db.set_account(addr.bytes, .{
        .balance = balance,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
        .delegated_address = target,
    });
}

fn block(rev: monad.MonadRevision) Block {
    return .{
        .chain_id = 143,
        .number = 40_000_000,
        .timestamp = monad.hardforks.MAINNET.activationOf(rev) orelse 1_762_266_600,
        .gas_limit = rev.blockGasLimit(),
        .coinbase = COINBASE,
        .base_fee = BASE_FEE,
    };
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |account| account.balance else 0;
}

/// `PUSH3 size; PUSH1 0; RETURN`: deploys `size` zero bytes.
fn deployZeros(size: u24) [7]u8 {
    return .{ 0x62, @truncate(size >> 16), @truncate(size >> 8), @truncate(size), 0x60, 0x00, 0xf3 };
}

test "E2E Monad: the sender pays for the gas limit, the tip goes to the beneficiary, the base fee burns" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * MON, 0);

    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    var receipt = try host.execute(.{
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 50_000,
        .fee = FEE,
        .value = MON,
    });
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(@as(u64, 50_000), receipt.gas_billed);
    try testing.expectEqual(MAX_FEE, receipt.effective_gas_price);
    try testing.expectEqual(@as(u256, 50_000) * BASE_FEE, receipt.base_fee_paid);
    try testing.expectEqual(@as(u256, 50_000) * TIP, receipt.priority_fee_paid);

    const sender_balance = try balanceOf(&db, SENDER);
    try testing.expectEqual(100 * MON - MON - @as(u256, 50_000) * MAX_FEE, sender_balance);
    try testing.expectEqual(MON, try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(@as(u256, 50_000) * TIP, try balanceOf(&db, COINBASE));
    // The base fee leaves supply: nothing is refunded for the 29,000 unused gas.
    const supply = sender_balance + try balanceOf(&db, RECIPIENT) + try balanceOf(&db, COINBASE);
    try testing.expectEqual(100 * MON - receipt.base_fee_paid, supply);
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);
}

test "E2E Monad: 96 KiB contract deploys on Monad and is rejected under the 24 KiB limit" {
    const init_96k = deployZeros(98_304);

    // Ethereum (EIP-170, 24 KiB): the deployment fails and leaves no account.
    {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 100 * MON, 0);
        const Host = host_common.ChainHost(evm.chains.registry.ETHEREUM_SPEC, .optimized);
        var host = try Host.init(testing.allocator, &db, .{
            .chain_id = 1,
            .number = 26_500_000,
            .timestamp = 1_765_000_000,
            .gas_limit = 36_000_000,
            .coinbase = COINBASE,
            .base_fee = 1_000_000_000,
        });
        defer host.deinit();
        var receipt = try host.execute(.{
            .sender = SENDER,
            .to = null,
            .nonce = 0,
            .gas_limit = 16_000_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 2_000_000_000, .max_priority_fee_per_gas = 1 } },
            .input = &init_96k,
        });
        defer receipt.deinit(testing.allocator);
        try testing.expect(!receipt.success);
        try testing.expect(receipt.created_address == null);
    }

    // Monad (128 KiB): 28,000 B (> 24 KiB), 40,000 B (> 32 KiB) and 98,304 B (96 KiB) all deploy.
    inline for (.{ 28_000, 40_000, 98_304 }) |size| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 100 * MON, 0);
        var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
        defer host.deinit();
        const init = deployZeros(size);
        var receipt = try host.execute(.{
            .sender = SENDER,
            .to = null,
            .nonce = 0,
            .gas_limit = 25_000_000,
            .fee = FEE,
            .input = &init,
        });
        defer receipt.deinit(testing.allocator);
        try testing.expect(receipt.success);
        const deployed = receipt.created_address orelse return error.MissingCreatedAddress;
        const code = try db.get_code((try db.get_account(deployed.bytes)).?.code_hash);
        try testing.expectEqual(@as(usize, size), code.len);
        // 200 gas per deployed byte dominates: the whole 25M limit is billed regardless.
        try testing.expect(receipt.gas_used > @as(u64, size) * 200);
        try testing.expectEqual(@as(u64, 25_000_000), receipt.gas_billed);
    }
}

test "E2E Monad: 131072-byte contract deploys, 131073 bytes is rejected, and the 30M gas cap holds" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * MON, 0);
    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    try testing.expectError(error.GasLimitExceedsCap, host.execute(.{
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 30_000_001,
        .fee = FEE,
    }));

    const too_big = deployZeros(131_073);
    var rejected = try host.execute(.{
        .sender = SENDER,
        .to = null,
        .nonce = 0,
        .gas_limit = 30_000_000,
        .fee = FEE,
        .input = &too_big,
    });
    defer rejected.deinit(testing.allocator);
    try testing.expect(!rejected.success);

    const max = deployZeros(131_072);
    var accepted = try host.execute(.{
        .sender = SENDER,
        .to = null,
        .nonce = 1,
        .gas_limit = 30_000_000,
        .fee = FEE,
        .input = &max,
    });
    defer accepted.deinit(testing.allocator);
    try testing.expect(accepted.success);
    const deployed = accepted.created_address orelse return error.MissingCreatedAddress;
    const code = try db.get_code((try db.get_account(deployed.bytes)).?.code_hash);
    try testing.expectEqual(@as(usize, 131_072), code.len);
}

/// `SLOAD(0)`, `BALANCE(0xB0B)`, `SSTORE(1, 1)`: one cold slot read, one cold
/// account access, one cold slot write.
const COLD_ACCESS_CODE = [_]u8{
    0x60, 0x00, 0x54, 0x50, // PUSH1 0; SLOAD; POP
    0x61, 0x0b, 0x0b, 0x31, 0x50, // PUSH2 0x0b0b; BALANCE; POP
    0x60, 0x01, 0x60, 0x01, 0x55, // PUSH1 1; PUSH1 1; SSTORE
    0x00,
};

fn coldAccessGas(comptime rev: monad.MonadRevision, comptime profile: EvmProfile) !u64 {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * MON, 0);
    try seedContract(&db, CONTRACT, &COLD_ACCESS_CODE);
    var host = try MonadHost(.mainnet, rev, profile).init(testing.allocator, &db, block(rev));
    defer host.deinit();
    var receipt = try host.execute(.{
        .sender = SENDER,
        .to = CONTRACT,
        .nonce = 0,
        .gas_limit = 200_000,
        .fee = FEE,
    });
    defer receipt.deinit(testing.allocator);
    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(CONTRACT.bytes, 1));
    return receipt.gas_used;
}

test "E2E Monad: MONAD_SEVEN reprices cold SLOAD to 8100, cold account access to 10100, cold SSTORE +8100" {
    // 21000 intrinsic + four pushes (4 * 3) + two POP (2 * 2).
    const fixed: u64 = 21_000 + 4 * 3 + 2 * 2;
    // Ethereum prices: SLOAD 2100, BALANCE 2600, SSTORE set 20000 + 2100.
    const eth = try coldAccessGas(.MONAD_SIX, .optimized);
    try testing.expectEqual(fixed + 2_100 + 2_600 + 22_100, eth);
    // Monad pricing version 1: SLOAD 8100, BALANCE 10100, SSTORE set 20000 + 8100.
    const seven = try coldAccessGas(.MONAD_SEVEN, .optimized);
    try testing.expectEqual(fixed + 8_100 + 10_100 + 28_100, seven);
    try testing.expectEqual(seven, try coldAccessGas(.MONAD_EIGHT, .optimized));
    // Every execution tier charges the same prices.
    try testing.expectEqual(seven, try coldAccessGas(.MONAD_EIGHT, .portable));
    try testing.expectEqual(seven, try coldAccessGas(.MONAD_EIGHT, .jit_aggressive));
}

test "E2E Monad: ECRECOVER costs 6000 and the staking contract is warm" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * MON, 0);
    // BALANCE(0x1000): a warm access (100 gas) because 0x1000 is a precompile.
    try seedContract(&db, CONTRACT, &.{ 0x61, 0x10, 0x00, 0x31, 0x50, 0x00 });
    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    var input: [128]u8 = @splat(0);
    input[31] = 1;
    var recovered = try host.execute(.{
        .sender = SENDER,
        .to = monad.precompiles.ECRECOVER_ADDRESS,
        .nonce = 0,
        .gas_limit = 100_000,
        .fee = FEE,
        .input = &input,
    });
    defer recovered.deinit(testing.allocator);
    try testing.expect(recovered.success);
    // 21000 + calldata (127 zero bytes * 4 + 1 nonzero byte * 16) + 6000.
    try testing.expectEqual(@as(u64, 21_000 + 127 * 4 + 16 + 6_000), recovered.gas_used);

    var warm = try host.execute(.{
        .sender = SENDER,
        .to = CONTRACT,
        .nonce = 1,
        .gas_limit = 100_000,
        .fee = FEE,
    });
    defer warm.deinit(testing.allocator);
    try testing.expect(warm.success);
    try testing.expectEqual(@as(u64, 21_000 + 3 + 100 + 2), warm.gas_used);
}

/// Sends `CALLDATALOAD(0)` wei to the caller: `CALL(gas, caller, value, 0, 0, 0, 0)`.
const PAY_CALLER_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, // ret size, ret offset, args size, args offset
    0x60, 0x00, 0x35, // value = CALLDATALOAD(0)
    0x33, 0x5a, 0xf1, 0x00, // CALLER; GAS; CALL; STOP
};

fn word(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

test "E2E Monad: a transaction that drains a delegated account below its 10 MON reserve is reverted" {
    inline for (.{ monad.MonadRevision.MONAD_SEVEN, monad.MonadRevision.MONAD_EIGHT }) |rev| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 100 * MON, 0);
        try seedContract(&db, DELEGATE, &PAY_CALLER_CODE);
        try seedDelegated(&db, RECIPIENT, 30 * MON, DELEGATE);
        var host = try MonadHost(.mainnet, rev, .optimized).init(testing.allocator, &db, block(rev));
        defer host.deinit();

        // 30 MON -> 9 MON is below the reserve: reverted, fee and nonce stay.
        const drain = word(21 * MON);
        var reverted = try host.execute(.{
            .sender = SENDER,
            .to = RECIPIENT,
            .nonce = 0,
            .gas_limit = 200_000,
            .fee = FEE,
            .input = &drain,
        });
        defer reverted.deinit(testing.allocator);
        try testing.expect(!reverted.success);
        try testing.expectEqual(30 * MON, try balanceOf(&db, RECIPIENT));
        try testing.expectEqual(100 * MON - @as(u256, 200_000) * MAX_FEE, try balanceOf(&db, SENDER));
        try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);

        // 30 MON -> 10 MON keeps the reserve: succeeds.
        const keep = word(20 * MON);
        var kept = try host.execute(.{
            .sender = SENDER,
            .to = RECIPIENT,
            .nonce = 1,
            .gas_limit = 200_000,
            .fee = FEE,
            .input = &keep,
        });
        defer kept.deinit(testing.allocator);
        try testing.expect(kept.success);
        try testing.expectEqual(10 * MON, try balanceOf(&db, RECIPIENT));
    }
}

test "E2E Monad: a sender with a pending transaction cannot spend its reserve; a fresh sender can" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 12 * MON, 0);
    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    // The sender also sent in the parent block: it must keep 10 MON minus this fee.
    const parent = [_]Address{SENDER};
    host.setReserveContext(.{ .parent = &parent });
    var blocked = try host.execute(.{
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 21_000,
        .fee = FEE,
        .value = 5 * MON,
    });
    defer blocked.deinit(testing.allocator);
    try testing.expect(!blocked.success);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, RECIPIENT));

    // With no pending activity the same transfer goes through.
    host.setReserveContext(.{});
    var allowed = try host.execute(.{
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 1,
        .gas_limit = 21_000,
        .fee = FEE,
        .value = 5 * MON,
    });
    defer allowed.deinit(testing.allocator);
    try testing.expect(allowed.success);
    try testing.expectEqual(5 * MON, try balanceOf(&db, RECIPIENT));
}

test "E2E Monad: a value the sender cannot fund fails the call, not the transaction" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, MON, 0);
    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    var receipt = try host.execute(.{
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 21_000,
        .fee = FEE,
        .value = 5 * MON,
    });
    defer receipt.deinit(testing.allocator);
    try testing.expect(!receipt.success);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(MON - @as(u256, 21_000) * MAX_FEE, try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);

    // Below the gas fee the transaction itself is invalid.
    try seedEoa(&db, CONTRACT, 1_000, 0);
    try testing.expectError(error.InsufficientBalance, host.execute(.{
        .sender = CONTRACT,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 21_000,
        .fee = FEE,
    }));
}

/// `CREATE(0, 0, 0)` then `SSTORE(0, 1)`.
const CREATE_THEN_STORE_CODE = [_]u8{ 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0xf0, 0x50, 0x60, 0x01, 0x60, 0x00, 0x55, 0x00 };

test "E2E Monad: CREATE halts in code running as an EIP-7702 delegated account" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * MON, 0);
    try seedContract(&db, DELEGATE, &CREATE_THEN_STORE_CODE);
    try seedDelegated(&db, RECIPIENT, 0, DELEGATE);
    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    var delegated = try host.execute(.{
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 0,
        .gas_limit = 200_000,
        .fee = FEE,
    });
    defer delegated.deinit(testing.allocator);
    try testing.expect(!delegated.success);
    try testing.expectEqual(@as(u64, 200_000), delegated.gas_used);
    try testing.expectEqual(@as(u256, 0), try db.get_storage(RECIPIENT.bytes, 0));

    // The same code as an ordinary contract creates and stores.
    var direct = try host.execute(.{
        .sender = SENDER,
        .to = DELEGATE,
        .nonce = 1,
        .gas_limit = 200_000,
        .fee = FEE,
    });
    defer direct.deinit(testing.allocator);
    try testing.expect(direct.success);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(DELEGATE.bytes, 0));
}

test "E2E Monad: portable, optimized, and JIT EvmProfiles produce bit-identical results" {
    // Sum 1..50 and store it in slot 0.
    const loop_code = [_]u8{
        0x60, 0x00, 0x60, 0x32, 0x5b, 0x80, 0x91, 0x01,
        0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
        0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
    };
    var baseline_gas: ?u64 = null;
    var baseline_sender: ?u256 = null;

    const ci_profiles = [_]EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 100 * MON, 0);
        try seedContract(&db, CONTRACT, &loop_code);
        var host = try MonadHost(.mainnet, .MONAD_EIGHT, profile).init(testing.allocator, &db, block(.MONAD_EIGHT));
        defer host.deinit();

        // Four transactions also exercise Tier 1 promotion and JIT admission (threshold 2).
        var nonce: u64 = 0;
        var gas: u64 = 0;
        while (nonce < 4) : (nonce += 1) {
            var res = try host.execute(.{
                .sender = SENDER,
                .to = CONTRACT,
                .nonce = nonce,
                .gas_limit = 500_000,
                .fee = FEE,
            });
            defer res.deinit(testing.allocator);
            try testing.expect(res.success);
            try testing.expectEqual(@as(u64, 500_000), res.gas_billed);
            try testing.expectEqual(@as(u256, 1275), try db.get_storage(CONTRACT.bytes, 0));
            gas += res.gas_used;
        }
        const sender_balance = try balanceOf(&db, SENDER);
        if (baseline_gas) |expected| {
            try testing.expectEqual(expected, gas);
            try testing.expectEqual(baseline_sender.?, sender_balance);
        } else {
            baseline_gas = gas;
            baseline_sender = sender_balance;
        }
    }
}

const GET_EPOCH = [_]u8{ 0x75, 0x79, 0x91, 0xa8 };

test "E2E Monad: staking getEpoch() through the precompile after an epoch-change system transaction" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * MON, 0);
    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    const epoch_call = monad.system.encodeOnEpochChange(5);
    var changed = try host.executeSystemTransaction(.{ .nonce = 0, .input = &epoch_call });
    defer changed.deinit(testing.allocator);
    try testing.expect(changed.success);
    try testing.expectEqual(@as(u64, 0), changed.gas_billed);
    try testing.expectEqual(@as(u64, 1), (try db.get_account(monad_host.SYSTEM_SENDER.bytes)).?.nonce);
    // The epoch is a big-endian u64 in the first 8 bytes of slot 1.
    try testing.expectEqual(@as(u256, 5) << 192, try db.get_storage(monad_host.STAKING_ADDRESS.bytes, 1));

    var receipt = try host.execute(.{
        .sender = SENDER,
        .to = monad_host.STAKING_ADDRESS,
        .nonce = 0,
        .gas_limit = 100_000,
        .fee = FEE,
        .input = &GET_EPOCH,
    });
    defer receipt.deinit(testing.allocator);
    try testing.expect(receipt.success);
    // 21000 + 4 nonzero calldata bytes * 16 + getEpoch 200 (0x1000 is warm).
    try testing.expectEqual(@as(u64, 21_000 + 4 * 16 + 200), receipt.gas_used);
    try testing.expectEqual(@as(usize, 64), receipt.output.len);
    try testing.expectEqual(@as(u8, 5), receipt.output[31]);
    try testing.expectEqual(@as(u8, 0), receipt.output[63]);
}

test "E2E Monad: staking reverts carry the upstream message and keep no gas or value" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * MON, 0);
    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    // Unknown selector: the 40000-gas fallback reverts.
    var unknown = try host.execute(.{
        .sender = SENDER,
        .to = monad_host.STAKING_ADDRESS,
        .nonce = 0,
        .gas_limit = 100_000,
        .fee = FEE,
        .input = &.{ 0xde, 0xad, 0xbe, 0xef },
    });
    defer unknown.deinit(testing.allocator);
    try testing.expect(!unknown.success);
    try testing.expectEqualStrings("method not supported", unknown.output);
    try testing.expectEqual(@as(u64, 100_000), unknown.gas_used);

    // delegate(7) with 3 MON to a validator that does not exist: the value comes back.
    var delegate: [36]u8 = @splat(0);
    delegate[0..4].* = .{ 0x84, 0x99, 0x4f, 0xec };
    delegate[35] = 7;
    var rejected = try host.execute(.{
        .sender = SENDER,
        .to = monad_host.STAKING_ADDRESS,
        .nonce = 1,
        .gas_limit = 400_000,
        .fee = FEE,
        .value = 3 * MON,
        .input = &delegate,
    });
    defer rejected.deinit(testing.allocator);
    try testing.expect(!rejected.success);
    try testing.expectEqualStrings("unknown validator", rejected.output);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, monad_host.STAKING_ADDRESS));
    try testing.expectEqual(100 * MON - @as(u256, 500_000) * MAX_FEE, try balanceOf(&db, SENDER));

    // Below the method's gas cost (delegate: 260850) the call runs out of gas.
    var starved = try host.execute(.{
        .sender = SENDER,
        .to = monad_host.STAKING_ADDRESS,
        .nonce = 2,
        .gas_limit = 200_000,
        .fee = FEE,
        .input = &delegate,
    });
    defer starved.deinit(testing.allocator);
    try testing.expect(!starved.success);
    try testing.expectEqual(@as(usize, 0), starved.output.len);
}

/// `MSTORE(0, getEpoch selector)`, then call `0x1000` with those 4 bytes and store
/// `result + 1` in slot 0. `call_op` is `0xfa` (STATICCALL) or `0xf1` (CALL).
fn stakingCaller(comptime call_op: u8) []const u8 {
    const prelude = [_]u8{ 0x63, 0x75, 0x79, 0x91, 0xa8, 0x60, 0x00, 0x52, 0x60, 0x00, 0x60, 0x00, 0x60, 0x04, 0x60, 0x1c };
    const value = if (call_op == 0xf1) [_]u8{ 0x60, 0x00 } else [_]u8{};
    const tail = [_]u8{ 0x61, 0x10, 0x00, 0x5a, call_op, 0x60, 0x01, 0x01, 0x60, 0x00, 0x55, 0x00 };
    const code = prelude ++ value ++ tail;
    return &code;
}

test "E2E Monad: the staking contract answers CALL and rejects STATICCALL" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 100 * MON, 0);
    try seedContract(&db, CONTRACT, comptime stakingCaller(0xf1));
    try seedContract(&db, DELEGATE, comptime stakingCaller(0xfa));
    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    var called = try host.execute(.{
        .sender = SENDER,
        .to = CONTRACT,
        .nonce = 0,
        .gas_limit = 5_000_000,
        .fee = FEE,
    });
    defer called.deinit(testing.allocator);
    try testing.expect(called.success);
    try testing.expectEqual(@as(u256, 2), try db.get_storage(CONTRACT.bytes, 0));

    var static = try host.execute(.{
        .sender = SENDER,
        .to = DELEGATE,
        .nonce = 1,
        .gas_limit = 5_000_000,
        .fee = FEE,
    });
    defer static.deinit(testing.allocator);
    try testing.expect(static.success);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(DELEGATE.bytes, 0));
    // The rejected STATICCALL consumed the 63/64 of gas it was given.
    try testing.expect(static.gas_used > 4_800_000);
}

test "E2E Monad: an invalid system transaction is an error and leaves no state behind" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    var host = try MonadHost(.mainnet, .MONAD_EIGHT, .optimized).init(testing.allocator, &db, block(.MONAD_EIGHT));
    defer host.deinit();

    const epoch_call = monad.system.encodeOnEpochChange(3);
    try testing.expectError(error.NonceMismatch, host.executeSystemTransaction(.{ .nonce = 1, .input = &epoch_call }));

    // A reward for an author that is no validator fails: the block would be invalid.
    const reward = monad.system.encodeReward(COINBASE);
    try testing.expectError(
        error.SystemTransactionFailed,
        host.executeSystemTransaction(.{ .nonce = 0, .input = &reward, .value = MON }),
    );
    try testing.expect((try db.get_account(monad_host.SYSTEM_SENDER.bytes)) == null);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, monad_host.STAKING_ADDRESS));
    try testing.expectError(
        error.BlockRewardTooLarge,
        host.executeSystemTransaction(.{ .nonce = 0, .input = &reward, .value = 25 * MON + 1 }),
    );

    // Epochs only move forward.
    var first = try host.executeSystemTransaction(.{ .nonce = 0, .input = &epoch_call });
    defer first.deinit(testing.allocator);
    try testing.expectError(
        error.SystemTransactionFailed,
        host.executeSystemTransaction(.{ .nonce = 1, .input = &epoch_call }),
    );
    try testing.expectEqual(@as(u64, 1), (try db.get_account(monad_host.SYSTEM_SENDER.bytes)).?.nonce);
}
