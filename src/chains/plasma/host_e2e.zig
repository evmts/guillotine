//! Plasma host E2E tests: fee lanes, Prague rules, and profile parity on the real EVM.
//!
//! Split from `host.zig` to keep both files small. Owned by `src/chains_package.zig`.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_common = @import("../host_common.zig");
const host_mod = @import("host.zig");

const plasma = evm.chains.plasma;
const pm = plasma.paymaster;
const PlasmaHost = host_mod.PlasmaHost;
const EvmProfile = host_common.EvmProfile;
const Block = host_common.Block;
const Address = primitives.Address;
const Database = evm.Database;

const testing = std.testing;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const PAYMASTER = Address.fromU256(0xFA7E);
const USDT0 = plasma.system_contracts.USDT0;
const BENEFICIARY = plasma.system_contracts.MAINNET_BENEFICIARY;
const XPL: u256 = 1_000_000_000_000_000_000;
const GWEI: u64 = 1_000_000_000;
const BASE_FEE: u64 = 10 * GWEI;
const TIP: u64 = 1 * GWEI;
const POLICY = pm.Policy{
    .gas_cap = 100_000,
    .window_seconds = 86_400,
    .max_calls_per_window = 2,
    .priority_fee_per_gas = TIP,
};

/// Minimal ERC-20: `transfer` and `transferFrom` with a `Transfer` log.
/// `balanceOf[a]` is slot `a`; `allowance[from][spender]` is slot `keccak256(from ++ spender)`.
const TOKEN_CODE = [_]u8{
    0x60, 0x00, 0x35, 0x60, 0xe0, 0x1c, 0x80, 0x63, 0xa9, 0x05, 0x9c, 0xbb, 0x14, 0x61, 0x00, 0x22,
    0x57, 0x80, 0x63, 0x23, 0xb8, 0x72, 0xdd, 0x14, 0x61, 0x00, 0x2f, 0x57, 0x5b, 0x60, 0x00, 0x60,
    0x00, 0xfd, 0x5b, 0x50, 0x33, 0x60, 0x04, 0x35, 0x60, 0x24, 0x35, 0x61, 0x00, 0x55, 0x56, 0x5b,
    0x50, 0x60, 0x04, 0x35, 0x60, 0x24, 0x35, 0x60, 0x44, 0x35, 0x82, 0x60, 0x00, 0x52, 0x33, 0x60,
    0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x80, 0x54, 0x82, 0x81, 0x10, 0x61, 0x00, 0x1c, 0x57,
    0x82, 0x90, 0x03, 0x90, 0x55, 0x5b, 0x82, 0x54, 0x81, 0x81, 0x10, 0x61, 0x00, 0x1c, 0x57, 0x81,
    0x90, 0x03, 0x83, 0x55, 0x81, 0x54, 0x81, 0x01, 0x82, 0x55, 0x60, 0x00, 0x52, 0x90, 0x7f, 0xdd,
    0xf2, 0x52, 0xad, 0x1b, 0xe2, 0xc8, 0x9b, 0x69, 0xc2, 0xb0, 0x68, 0xfc, 0x37, 0x8d, 0xaa, 0x95,
    0x2b, 0xa7, 0xf1, 0x63, 0xc4, 0xa1, 0x16, 0x28, 0xf5, 0x5a, 0x4d, 0xf5, 0x23, 0xb3, 0xef, 0x60,
    0x20, 0x60, 0x00, 0xa3, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
};

fn word(addr: Address) u256 {
    return std.mem.readInt(u160, &addr.bytes, .big);
}

fn seedEoa(db: *Database, addr: Address, balance: u256) !void {
    try db.set_account(addr.bytes, .{
        .balance = balance,
        .nonce = 0,
        .code_hash = primitives.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
}

fn seedContract(db: *Database, addr: Address, code: []const u8) !void {
    const hash = try db.set_code(code);
    try db.set_account(addr.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

fn transferData(to: Address, amount: u256) [68]u8 {
    var out: [68]u8 = @splat(0);
    std.mem.writeInt(u32, out[0..4], pm.SELECTOR_TRANSFER, .big);
    std.mem.writeInt(u256, out[4..36], word(to), .big);
    std.mem.writeInt(u256, out[36..68], amount, .big);
    return out;
}

fn allowanceSlot(owner: Address, spender: Address) u256 {
    var preimage: [64]u8 = @splat(0);
    @memcpy(preimage[12..32], &owner.bytes);
    @memcpy(preimage[44..64], &spender.bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&preimage, &digest, .{});
    return std.mem.readInt(u256, &digest, .big);
}

fn defaultBlock() Block {
    return .{
        .chain_id = 9_745,
        .number = 33_300_000,
        .timestamp = 1_790_000_000,
        .gas_limit = 36_000_000,
        .coinbase = BENEFICIARY,
        .base_fee = BASE_FEE,
    };
}

test "E2E Plasma: standard XPL transfer burns the base fee and pays the tip to the beneficiary" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * XPL);
    var host = try PlasmaHost(.mainnet, .optimized).init(testing.allocator, &db, defaultBlock());
    defer host.deinit();

    var receipt = try host.execute(.{
        .sender = SENDER,
        .to = RECIPIENT,
        .gas_limit = 50_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2 * BASE_FEE, .max_priority_fee_per_gas = TIP } },
        .value = XPL,
    });
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(@as(u256, BASE_FEE + TIP), receipt.effective_gas_price);
    const burned: u256 = 21_000 * @as(u256, BASE_FEE);
    try testing.expectEqual(burned, receipt.base_fee_paid);
    try testing.expectEqual(XPL, try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(@as(u256, 21_000 * @as(u256, TIP)), try balanceOf(&db, BENEFICIARY));
    // The base fee leaves supply: accounts sum to the initial balance minus the burn.
    const total = try balanceOf(&db, SENDER) + try balanceOf(&db, RECIPIENT) + try balanceOf(&db, BENEFICIARY);
    try testing.expectEqual(10 * XPL - burned, total);
}

test "E2E Plasma: sponsored USDT0 transfer charges the paymaster and the sender zero XPL" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, PAYMASTER, 5 * XPL);
    try seedContract(&db, USDT0, &TOKEN_CODE);
    try db.set_storage(USDT0.bytes, word(SENDER), 1_000_000);
    var host = try PlasmaHost(.mainnet, .optimized).init(testing.allocator, &db, defaultBlock());
    defer host.deinit();

    const data = transferData(RECIPIENT, 250_000);
    try testing.expectError(error.PaymasterNotConfigured, host.executeSponsored(.{
        .sender = SENDER,
        .to = USDT0,
        .gas_limit = 80_000,
        .input = &data,
    }));
    host.sponsor = .{ .paymaster = PAYMASTER, .policy = POLICY };

    // The sender holds no XPL at all.
    var sponsored = try host.executeSponsored(.{ .sender = SENDER, .to = USDT0, .gas_limit = 80_000, .input = &data });
    defer sponsored.deinit(testing.allocator);
    try testing.expect(sponsored.receipt.success);
    try testing.expectEqual(pm.SponsoredCall.transfer, sponsored.call);
    try testing.expectEqual(@as(u256, 750_000), try db.get_storage(USDT0.bytes, word(SENDER)));
    try testing.expectEqual(@as(u256, 250_000), try db.get_storage(USDT0.bytes, word(RECIPIENT)));

    const gas: u256 = sponsored.receipt.gas_used;
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u256, 0), sponsored.settlement.user_charge);
    try testing.expectEqual(gas * (BASE_FEE + TIP), sponsored.settlement.paymaster_charge);
    try testing.expectEqual(5 * XPL - gas * (BASE_FEE + TIP), try balanceOf(&db, PAYMASTER));
    try testing.expectEqual(gas * TIP, try balanceOf(&db, BENEFICIARY));
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);
    const ledger = pm.RateWindow.unpack(try db.get_storage(PAYMASTER.bytes, pm.ledgerSlot(SENDER)));
    try testing.expectEqual(pm.RateWindow{ .start = 1_790_000_000, .count = 1 }, ledger);
}

test "E2E Plasma: sponsored lane enforces token, selector, gas cap, and rate limit atomically" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, PAYMASTER, 5 * XPL);
    try seedContract(&db, USDT0, &TOKEN_CODE);
    try db.set_storage(USDT0.bytes, word(SENDER), 100);
    var host = try PlasmaHost(.mainnet, .optimized).init(testing.allocator, &db, defaultBlock());
    defer host.deinit();
    host.sponsor = .{ .paymaster = PAYMASTER, .policy = POLICY };

    const data = transferData(RECIPIENT, 60);
    var approve = data;
    std.mem.writeInt(u32, approve[0..4], 0x095ea7b3, .big);
    try testing.expectError(error.NotSponsoredToken, host.executeSponsored(.{
        .sender = SENDER,
        .to = CONTRACT,
        .gas_limit = 80_000,
        .input = &data,
    }));
    try testing.expectError(error.NotSponsoredSelector, host.executeSponsored(.{
        .sender = SENDER,
        .to = USDT0,
        .gas_limit = 80_000,
        .input = &approve,
    }));
    try testing.expectError(error.GasLimitExceedsSponsorCap, host.executeSponsored(.{
        .sender = SENDER,
        .to = USDT0,
        .gas_limit = 100_001,
        .input = &data,
    }));
    try testing.expectError(error.ValueNotZero, host.executeSponsored(.{
        .sender = SENDER,
        .to = USDT0,
        .gas_limit = 80_000,
        .value = 1,
        .input = &data,
    }));
    try testing.expectEqual(5 * XPL, try balanceOf(&db, PAYMASTER));

    // Call 1 succeeds. Call 2 reverts in the token (40 < 60) yet still bills the paymaster.
    var first = try host.executeSponsored(.{ .sender = SENDER, .to = USDT0, .gas_limit = 80_000, .input = &data });
    defer first.deinit(testing.allocator);
    try testing.expect(first.receipt.success);
    var second = try host.executeSponsored(.{
        .sender = SENDER,
        .to = USDT0,
        .nonce = 1,
        .gas_limit = 80_000,
        .input = &data,
    });
    defer second.deinit(testing.allocator);
    try testing.expect(!second.receipt.success);
    try testing.expectEqual(@as(u256, 40), try db.get_storage(USDT0.bytes, word(SENDER)));
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u32, 2), second.window.count);

    // Call 3 exceeds the window and changes nothing.
    const before = try balanceOf(&db, PAYMASTER);
    const depth = db.snapshot_depth();
    try testing.expectError(error.RateLimitExceeded, host.executeSponsored(.{
        .sender = SENDER,
        .to = USDT0,
        .nonce = 2,
        .gas_limit = 80_000,
        .input = &data,
    }));
    try testing.expectEqual(before, try balanceOf(&db, PAYMASTER));
    try testing.expectEqual(depth, db.snapshot_depth());

    // A new window opens one day later; an unfunded paymaster rolls back cleanly.
    var later = defaultBlock();
    later.timestamp += 86_400;
    try host.setBlock(later);
    try seedEoa(&db, PAYMASTER, 1);
    try testing.expectError(error.PaymasterInsufficientBalance, host.executeSponsored(.{
        .sender = SENDER,
        .to = USDT0,
        .nonce = 2,
        .gas_limit = 80_000,
        .input = &data,
    }));
    try testing.expectEqual(@as(u256, 1), try balanceOf(&db, PAYMASTER));
    try testing.expectEqual(depth, db.snapshot_depth());
}

test "E2E Plasma: gas paid in USDT0 settles prepay into charge plus refund" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, PAYMASTER, 5 * XPL);
    try seedEoa(&db, SENDER, XPL);
    try seedContract(&db, USDT0, &TOKEN_CODE);
    try db.set_storage(USDT0.bytes, word(SENDER), 1_000_000);
    try db.set_storage(USDT0.bytes, allowanceSlot(SENDER, PAYMASTER), 500_000);
    var host = try PlasmaHost(.mainnet, .optimized).init(testing.allocator, &db, defaultBlock());
    defer host.deinit();
    host.gas_token = .{
        .paymaster = PAYMASTER,
        .limits = .{ .max_rate_deviation_bps = 500, .max_quote_age_seconds = 300 },
    };

    // 0.25 USDT0 per XPL. 100k gas at 20 gwei reserves 0.002 XPL = 500 base units.
    const quote = plasma.gas_token.Quote{
        .rate = 250_000,
        .reference_rate = 250_000,
        .issued_at = 1_790_000_000 - 10,
        .max_token_cost = 500,
    };
    const tx = host_common.Transaction{
        .sender = SENDER,
        .to = RECIPIENT,
        .gas_limit = 100_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2 * BASE_FEE, .max_priority_fee_per_gas = TIP } },
        .value = XPL / 2,
    };
    var stale = quote;
    stale.issued_at -= 300;
    try testing.expectError(error.StaleQuote, host.executeWithGasToken(tx, stale));

    var paid = try host.executeWithGasToken(tx, quote);
    defer paid.deinit(testing.allocator);
    try testing.expect(paid.receipt.success);
    // 21,000 gas at 11 gwei = 0.000231 XPL -> ceil(57.75) = 58 base units.
    try testing.expectEqual(@as(u256, 500), paid.settlement.token_prepay);
    try testing.expectEqual(@as(u256, 58), paid.settlement.token_charge);
    try testing.expectEqual(@as(u256, 442), paid.settlement.token_refund);
    try testing.expectEqual(@as(u256, 1_000_000 - 58), try db.get_storage(USDT0.bytes, word(SENDER)));
    try testing.expectEqual(@as(u256, 58), try db.get_storage(USDT0.bytes, word(PAYMASTER)));
    try testing.expectEqual(@as(u256, 499_500), try db.get_storage(USDT0.bytes, allowanceSlot(SENDER, PAYMASTER)));
    // The sender's XPL changes by the transferred value only; the paymaster pays the gas.
    try testing.expectEqual(XPL / 2, try balanceOf(&db, SENDER));
    try testing.expectEqual(XPL / 2, try balanceOf(&db, RECIPIENT));
    const spent: u256 = 21_000 * @as(u256, BASE_FEE + TIP);
    try testing.expectEqual(5 * XPL - spent, try balanceOf(&db, PAYMASTER));

    // Once the allowance is revoked the pull fails and nothing changes.
    try db.set_storage(USDT0.bytes, allowanceSlot(SENDER, PAYMASTER), 0);
    const depth = db.snapshot_depth();
    var next = tx;
    next.nonce = 1;
    try testing.expectError(error.GasTokenTransferFailed, host.executeWithGasToken(next, quote));
    try testing.expectEqual(depth, db.snapshot_depth());
    try testing.expectEqual(5 * XPL - spent, try balanceOf(&db, PAYMASTER));
}

test "E2E Plasma: Prague rules - no CLZ, no P256VERIFY, no blobs, no EIP-7825 cap" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10_000 * XPL);
    // PUSH1 1; CLZ (0x1e, Osaka); PUSH1 0; SSTORE; STOP.
    try seedContract(&db, CONTRACT, &.{ 0x60, 0x01, 0x1e, 0x60, 0x00, 0x55, 0x00 });
    // BLOBBASEFEE; PUSH1 0; SSTORE; STOP.
    try seedContract(&db, RECIPIENT, &.{ 0x4a, 0x60, 0x00, 0x55, 0x00 });
    var host = try PlasmaHost(.mainnet, .optimized).init(testing.allocator, &db, defaultBlock());
    defer host.deinit();
    const fee: host_common.Fee = .{ .dynamic = .{ .max_fee_per_gas = 2 * BASE_FEE, .max_priority_fee_per_gas = TIP } };

    // 1. CLZ is an invalid opcode before Osaka: the call fails and consumes all gas.
    var r_clz = try host.execute(.{ .sender = SENDER, .to = CONTRACT, .gas_limit = 100_000, .fee = fee });
    defer r_clz.deinit(testing.allocator);
    try testing.expect(!r_clz.success);
    try testing.expectEqual(@as(u64, 100_000), r_clz.gas_used);

    // 2. 0x100 is an empty account, not P256VERIFY: the call succeeds with no output.
    var r_p256 = try host.execute(.{
        .sender = SENDER,
        .to = plasma.precompiles.P256_VERIFY_ADDRESS,
        .nonce = 1,
        .gas_limit = 100_000,
        .fee = fee,
        .input = &.{ 0xde, 0xad },
    });
    defer r_p256.deinit(testing.allocator);
    try testing.expect(r_p256.success);
    try testing.expectEqual(@as(usize, 0), r_p256.output.len);

    // 3. A 20M-gas transaction is valid: Prague has no 16,777,216 cap. BLOBBASEFEE reads 1.
    var r_big = try host.execute(.{
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 2,
        .gas_limit = 20_000_000,
        .fee = fee,
    });
    defer r_big.deinit(testing.allocator);
    try testing.expect(r_big.success);
    try testing.expectEqual(@as(u256, 1), try db.get_storage(RECIPIENT.bytes, 0));

    // 4. The blob schedule is zero, so any blob transaction is invalid.
    var blob_hash: [32]u8 = @splat(0);
    blob_hash[0] = 0x01;
    try testing.expectError(error.TooManyBlobs, host.execute(.{
        .kind = .eip4844,
        .sender = SENDER,
        .to = RECIPIENT,
        .nonce = 3,
        .gas_limit = 100_000,
        .fee = fee,
        .blob_hashes = &.{blob_hash},
        .max_fee_per_blob_gas = 1,
    }));
    var foreign = defaultBlock();
    foreign.chain_id = 9_746;
    try testing.expectError(error.WrongChain, host.setBlock(foreign));
}

test "E2E Plasma: portable, optimized, and JIT EvmProfiles produce bit-identical parity" {
    var baseline: ?[4]u256 = null;
    const data = transferData(RECIPIENT, 1);
    // All 7 profiles are parity-checked in bench_plasma.zig.
    const ci_profiles = [_]EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, PAYMASTER, 5 * XPL);
        try seedContract(&db, USDT0, &TOKEN_CODE);
        try db.set_storage(USDT0.bytes, word(SENDER), 1_000);
        var host = try PlasmaHost(.mainnet, profile).init(testing.allocator, &db, defaultBlock());
        defer host.deinit();
        var policy = POLICY;
        policy.max_calls_per_window = 8;
        host.sponsor = .{ .paymaster = PAYMASTER, .policy = policy };

        // 4 sequential sponsored transfers also exercise Tier 1 promotion and JIT admission.
        var gas_sum: u256 = 0;
        var nonce: u64 = 0;
        while (nonce < 4) : (nonce += 1) {
            var res = try host.executeSponsored(.{
                .sender = SENDER,
                .to = USDT0,
                .nonce = nonce,
                .gas_limit = 80_000,
                .input = &data,
            });
            defer res.deinit(testing.allocator);
            try testing.expect(res.receipt.success);
            gas_sum += res.receipt.gas_used;
        }
        const digest = [4]u256{
            gas_sum,
            try balanceOf(&db, PAYMASTER),
            try balanceOf(&db, BENEFICIARY),
            try db.get_storage(USDT0.bytes, word(RECIPIENT)),
        };
        try testing.expectEqual(@as(u256, 4), digest[3]);
        if (baseline) |expected| try testing.expectEqual(expected, digest) else baseline = digest;
    }
}
