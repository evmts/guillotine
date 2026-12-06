//! End-to-end tests for `WorldChainHost`: real Guillotine EVM + World Chain rules.
//!
//! Owned by the `chains` package module (`src/chains_package.zig`). Unit CI
//! instantiates three `EvmProfile`s (`portable`, `optimized`, `jit_aggressive`) and one
//! historical spec; `bench/chains/worldchain/bench_worldchain.zig` sweeps all seven.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const host_mod = @import("host.zig");

const wc = evm.chains.worldchain;
const sc = wc.system_contracts;
const pbh = wc.pbh;
const encode = wc.pbh_encode;
const vectors = wc.semaphore.test_vectors;
const WorldChainHost = host_mod.WorldChainHost;
const Block = host_mod.Block;
const Transaction = host_mod.Transaction;
const Address = primitives.Address;
const Database = evm.Database;
const EvmProfile = evm.chains.EvmProfile;

const testing = std.testing;
const SENDER = Address.fromU256(0xA11CE);
const BUNDLER = Address.fromU256(0xB0B);
const BUILDER = Address.fromU256(0xB111DE2);
const RECIPIENT = Address.fromU256(0xCAFE);
const CONTRACT = Address.fromU256(0xC0DE);
const ETHER: u256 = 1_000_000_000_000_000_000;
const BASE_FEE: u256 = 500_000;
/// First Jovian block of World Chain Mainnet: 2026-05-01T00:00:01Z.
const JOVIAN_TIME: u64 = wc.hardforks.MAINNET.jovian + 1;
const ENVELOPE = [_]u8{0x02} ++ @as([110]u8, @splat(0x5A));

/// Stand-in for `PBHEntryPointImplV1.spendNullifierHashes`: reverts unless
/// `authorizedBuilder[msg.sender]` (slot 52), then writes
/// `nullifierHashes[hash] = block.number` (slot 51) for every hash. Other selectors stop.
const ENTRY_POINT_FIXTURE = [_]u8{
    0x60, 0x00, 0x35, 0x60, 0xe0, 0x1c, 0x63, 0x62, 0x09, 0xdc, 0xcd, 0x14, 0x60, 0x10, 0x57, 0x00, 0x5b,
    0x33, 0x60, 0x00, 0x52, 0x60, 0x34, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x54, 0x60, 0x28,
    0x57, 0x60, 0x00, 0x60, 0x00, 0xfd, 0x5b, 0x60, 0x24, 0x35, 0x60, 0x00, 0x5b, 0x81, 0x81, 0x10, 0x15,
    0x60, 0x53, 0x57, 0x80, 0x60, 0x20, 0x02, 0x60, 0x44, 0x01, 0x35, 0x60, 0x00, 0x52, 0x60, 0x33, 0x60,
    0x20, 0x52, 0x43, 0x60, 0x40, 0x60, 0x00, 0x20, 0x55, 0x60, 0x01, 0x01, 0x60, 0x2e, 0x56, 0x5b, 0x00,
};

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

/// `PBHEntryPoint` with Mainnet limits and an authorized builder, plus the World ID root.
fn seedPbh(db: *Database, root: u256) !void {
    try seedContract(db, sc.PBH_ENTRY_POINT, &ENTRY_POINT_FIXTURE);
    const entry = sc.PBH_ENTRY_POINT.bytes;
    const packed_limit = (@as(u256, pbh.MAINNET_NUM_PBH_PER_MONTH) << 160) | sc.ERC4337_ENTRY_POINT.toU256();
    try db.set_storage(entry, pbh.PBH_NONCE_LIMIT_SLOT, packed_limit);
    try db.set_storage(entry, pbh.PBH_GAS_LIMIT_SLOT, pbh.MAINNET_PBH_GAS_LIMIT);
    try db.set_storage(entry, pbh.authorizedBuilderSlot(BUILDER), 1);
    try seedContract(db, sc.MAINNET_WORLD_ID, &.{0x00});
    try db.set_storage(sc.MAINNET_WORLD_ID.bytes, wc.pbh_builder.LATEST_ROOT_SLOT, root);
}

fn blockAt(timestamp: u64) Block {
    return .{
        .chain_id = 480,
        .number = wc.hardforks.MAINNET.blockNumberAt(timestamp) orelse 1,
        .timestamp = timestamp,
        .gas_limit = 100_000_000,
        .coinbase = sc.SEQUENCER_FEE_VAULT,
        .base_fee = BASE_FEE,
    };
}

fn userTx(sender: Address, to: ?Address, nonce: u64, gas_limit: u64, input: []const u8) Transaction {
    return .{
        .sender = sender,
        .envelope = &ENVELOPE,
        .gas_limit = gas_limit,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 1_000_000, .max_priority_fee_per_gas = 100_000 } },
        .base_fee = BASE_FEE,
        .nonce = nonce,
        .to = to,
        .input = input,
        .is_call = to != null,
    };
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |account| account.balance else 0;
}

fn vaultTotal(db: *Database) !u256 {
    return (try balanceOf(db, sc.SEQUENCER_FEE_VAULT)) + (try balanceOf(db, sc.BASE_FEE_VAULT)) +
        (try balanceOf(db, sc.L1_FEE_VAULT)) + (try balanceOf(db, sc.OPERATOR_FEE_VAULT));
}

/// A two-UserOp PBH bundle carrying the real Semaphore proofs of `semaphore.test_vectors`.
fn pbhBundle(buf: []u8) ![]const u8 {
    const ops = [_]encode.UserOpSpec{
        .{ .sender = SENDER, .nonce = 7, .call_data = &.{ 0xde, 0xad, 0xbe, 0xef } },
        .{ .sender = SENDER, .nonce = 8, .call_data = &.{ 0xca, 0xfe } },
    };
    const payloads = [_]pbh.PbhPayload{
        .{
            .root = vectors.ROOT,
            .external_nullifier = vectors.OP0.external_nullifier,
            .nullifier_hash = vectors.OP0.nullifier_hash,
            .proof = vectors.OP0.proof,
        },
        .{
            .root = vectors.ROOT,
            .external_nullifier = vectors.OP1.external_nullifier,
            .nullifier_hash = vectors.OP1.nullifier_hash,
            .proof = vectors.OP1.compressed ++ [_]u256{ 0, 0, 0, 0 },
        },
    };
    const groups = [_]encode.GroupSpec{.{
        .ops = &ops,
        .aggregator = sc.MAINNET_PBH_SIGNATURE_AGGREGATOR,
        .payloads = &payloads,
    }};
    return encode.encodeBundle(buf, &groups, BUNDLER);
}

test "E2E World Chain: ETH transfer settles into the four fee vaults and conserves wei" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER);
    const Host = WorldChainHost(.mainnet, .JOVIAN, .optimized);
    var host = try Host.init(testing.allocator, &db, blockAt(JOVIAN_TIME));
    defer host.deinit();
    var attrs = wc.L1Attributes.MAINNET_OBSERVED;
    attrs.operator_fee_scalar = 2;
    attrs.operator_fee_constant = 1_000;
    try host.applyL1Attributes(attrs);

    var tx = userTx(SENDER, RECIPIENT, 0, 50_000, &.{});
    tx.value = ETHER;
    var receipt = try host.execute(tx);
    defer receipt.deinit(testing.allocator);

    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u64, 21_000), receipt.gas_used);
    try testing.expectEqual(@as(u256, 600_000), receipt.effective_gas_price);
    try testing.expectEqual(@as(u256, 21_000 * 500_000), receipt.base_fee_paid);
    try testing.expectEqual(@as(u256, 21_000 * 100_000), receipt.priority_fee_paid);
    // Jovian operator fee: gas_used * scalar * 100 + constant.
    try testing.expectEqual(@as(u256, 21_000 * 2 * 100 + 1_000), receipt.operator_fee_paid);
    var info = attrs.toL1BlockInfo(.JOVIAN, host.block.number);
    try testing.expectEqual(info.calculateTxL1Cost(&ENVELOPE, .JOVIAN), receipt.l1_fee_paid);
    try testing.expect(receipt.l1_fee_paid > 0);

    try testing.expectEqual(receipt.base_fee_paid, try balanceOf(&db, sc.BASE_FEE_VAULT));
    try testing.expectEqual(receipt.priority_fee_paid, try balanceOf(&db, sc.SEQUENCER_FEE_VAULT));
    try testing.expectEqual(receipt.l1_fee_paid, try balanceOf(&db, sc.L1_FEE_VAULT));
    try testing.expectEqual(receipt.operator_fee_paid, try balanceOf(&db, sc.OPERATOR_FEE_VAULT));
    try testing.expectEqual(ETHER, try balanceOf(&db, RECIPIENT));
    const total = (try balanceOf(&db, SENDER)) + (try balanceOf(&db, RECIPIENT)) + (try vaultTotal(&db));
    try testing.expectEqual(10 * ETHER, total);
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);
}

test "E2E World Chain: blocks outside the chain's rules and invalid transactions are rejected" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER);
    const Host = WorldChainHost(.mainnet, .JOVIAN, .optimized);
    const good = blockAt(JOVIAN_TIME);

    var wrong_chain = good;
    wrong_chain.chain_id = 10;
    try testing.expectError(error.ChainIdMismatch, Host.init(testing.allocator, &db, wrong_chain));
    try testing.expectError(error.SpecMismatch, Host.init(testing.allocator, &db, blockAt(JOVIAN_TIME - 2)));
    const karst = blockAt(wc.hardforks.MAINNET.karst);
    try testing.expectError(error.UnmodeledKarstUpgrade, Host.init(testing.allocator, &db, karst));
    var wrong_coinbase = good;
    wrong_coinbase.coinbase = RECIPIENT;
    try testing.expectError(error.InvalidCoinbase, Host.init(testing.allocator, &db, wrong_coinbase));
    var no_gas = good;
    no_gas.gas_limit = 0;
    try testing.expectError(error.ZeroBlockGasLimit, Host.init(testing.allocator, &db, no_gas));

    var host = try Host.init(testing.allocator, &db, good);
    defer host.deinit();
    try host.applyL1Attributes(wc.L1Attributes.MAINNET_OBSERVED);
    try testing.expectError(error.SpecMismatch, host.setBlock(blockAt(JOVIAN_TIME - 2)));
    try testing.expectError(error.NonceTooHigh, host.execute(userTx(SENDER, RECIPIENT, 1, 50_000, &.{})));
    try testing.expectError(error.IntrinsicGasTooLow, host.execute(userTx(SENDER, RECIPIENT, 0, 20_999, &.{})));
    var stale_fee = userTx(SENDER, RECIPIENT, 0, 50_000, &.{});
    stale_fee.base_fee = BASE_FEE + 1;
    try testing.expectError(error.BaseFeeMismatch, host.execute(stale_fee));
    var poor = userTx(RECIPIENT, SENDER, 0, 50_000, &.{});
    poor.value = 1;
    try testing.expectError(error.InsufficientBalance, host.execute(poor));
    // No rejected transaction left a trace.
    try testing.expectEqual(10 * ETHER, try balanceOf(&db, SENDER));
    try testing.expectEqual(@as(u256, 0), try vaultTotal(&db));
    try testing.expect(db.snapshot_depth() == 0);
}

test "E2E World Chain: a deposit mints ETH, pays no fee and credits no vault" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    const Host = WorldChainHost(.mainnet, .JOVIAN, .optimized);
    var host = try Host.init(testing.allocator, &db, blockAt(JOVIAN_TIME));
    defer host.deinit();

    const deposit_envelope = [_]u8{0x7E} ++ @as([80]u8, @splat(0x11));
    var receipt = try host.execute(.{
        .sender = SENDER,
        .envelope = &deposit_envelope,
        .gas_limit = 100_000,
        .base_fee = BASE_FEE,
        .value = 3 * ETHER,
        .to = RECIPIENT,
        .deposit = host_mod.DepositParts.deposit(@as([32]u8, @splat(0xD0)), 5_000_000_000_000_000_000, false),
    });
    defer receipt.deinit(testing.allocator);
    try testing.expect(receipt.success);
    try testing.expectEqual(@as(u256, 0), receipt.effective_gas_price);
    try testing.expectEqual(@as(u256, 0), receipt.l1_fee_paid + receipt.base_fee_paid + receipt.operator_fee_paid);
    try testing.expectEqual(2 * ETHER, try balanceOf(&db, SENDER));
    try testing.expectEqual(3 * ETHER, try balanceOf(&db, RECIPIENT));
    try testing.expectEqual(@as(u256, 0), try vaultTotal(&db));
    try testing.expectEqual(@as(u64, 1), (try db.get_account(SENDER.bytes)).?.nonce);
}

test "E2E World Chain PBH: a World ID bundle gets verified blockspace and its nullifiers are spent" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, BUNDLER, 10 * ETHER);
    try seedEoa(&db, BUILDER, 10 * ETHER);
    try seedPbh(&db, vectors.ROOT);
    const Host = WorldChainHost(.mainnet, .JOVIAN, .optimized);
    var host = try Host.init(testing.allocator, &db, blockAt(JOVIAN_TIME));
    defer host.deinit();
    try host.applyL1Attributes(wc.L1Attributes.MAINNET_OBSERVED);
    try testing.expectEqual(pbh.Limits.MAINNET, try host.pbhLimits());
    try testing.expect(try host.isAuthorizedBuilder(BUILDER));
    try testing.expect(!(try host.isAuthorizedBuilder(BUNDLER)));

    var buf: [4096]u8 = undefined;
    const bundle = try pbhBundle(&buf);
    const tx = userTx(BUNDLER, sc.PBH_ENTRY_POINT, 0, 1_000_000, bundle);
    try testing.expect((try host.classify(tx)) == .pbh);

    var included = try host.include(tx);
    defer included.receipt.deinit(testing.allocator);
    try testing.expect(included.is_pbh);
    try testing.expectEqual(@as(usize, 2), included.payload_count);
    try testing.expect(included.receipt.success);
    // PBH is priority, not a fee waiver: the bundler paid base, priority and L1 fees.
    try testing.expect(included.receipt.base_fee_paid > 0 and included.receipt.l1_fee_paid > 0);
    try testing.expectEqual(included.receipt.gas_used, host.space.cumulative_gas_used);
    try testing.expectEqual(@as(u64, 100_000_000 - 140_000), host.space.effective_gas_limit);

    // The same nullifier hashes cannot be used twice in one block.
    const again = userTx(BUNDLER, sc.PBH_ENTRY_POINT, 1, 1_000_000, bundle);
    try testing.expectError(error.DuplicateNullifierInBlock, host.include(again));
    try testing.expectEqual(@as(u256, 0), try host.nullifierSpentAt(vectors.OP0.nullifier_hash));

    // The builder closes the block by spending both nullifier hashes.
    var spend_buf: [4 + 64 + 64]u8 = undefined;
    const spend = (try host.spendNullifiersCall(&spend_buf)).?;
    try testing.expect(spend.to.equals(sc.PBH_ENTRY_POINT));
    try testing.expectEqual(@as(u64, 140_000), spend.gas_limit);
    try testing.expectEqual(BASE_FEE, spend.max_fee_per_gas);
    var spend_tx = userTx(BUILDER, spend.to, 0, spend.gas_limit, spend.input);
    spend_tx.fee = .{ .dynamic = .{
        .max_fee_per_gas = spend.max_fee_per_gas,
        .max_priority_fee_per_gas = spend.max_priority_fee_per_gas,
    } };
    var spent = try host.execute(spend_tx);
    defer spent.deinit(testing.allocator);
    try testing.expect(spent.success);
    try testing.expect(spent.gas_used <= spend.gas_limit);
    try testing.expectEqual(@as(u256, host.block.number), try host.nullifierSpentAt(vectors.OP0.nullifier_hash));
    try testing.expectEqual(@as(u256, host.block.number), try host.nullifierSpentAt(vectors.OP1.nullifier_hash));

    // An unauthorized account cannot spend nullifier hashes.
    var rogue = try host.execute(userTx(BUNDLER, spend.to, 1, spend.gas_limit, spend.input));
    defer rogue.deinit(testing.allocator);
    try testing.expect(!rogue.success);
}

test "E2E World Chain PBH: quota, period, root window and blockspace limits reject bundles" {
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, BUNDLER, 10 * ETHER);
    try seedPbh(&db, vectors.ROOT);
    const Host = WorldChainHost(.mainnet, .JOVIAN, .optimized);
    var host = try Host.init(testing.allocator, &db, blockAt(JOVIAN_TIME));
    defer host.deinit();
    try host.applyL1Attributes(wc.L1Attributes.MAINNET_OBSERVED);
    var buf: [4096]u8 = undefined;
    const bundle = try pbhBundle(&buf);
    const entry = sc.PBH_ENTRY_POINT;

    // Gas limit above `pbhGasLimit`, for any call to the entry point.
    const over_gas = userTx(BUNDLER, entry, 0, 15_000_001, bundle);
    try testing.expectError(error.PbhGasLimitExceeded, host.include(over_gas));
    // A 1% verified share of a 100M block is 1M gas: a 1,000,001 gas bundle does not fit.
    try host.setVerifiedCapacity(1);
    const over_share = userTx(BUNDLER, entry, 0, 1_000_001, bundle);
    try testing.expectError(error.VerifiedGasLimitExceeded, host.include(over_share));
    try testing.expectError(error.InvalidCapacity, host.setVerifiedCapacity(101));
    try host.setVerifiedCapacity(70);

    // A monthly quota of one transaction per World ID rejects the UserOp with PBH nonce 1.
    const bundle_tx = userTx(BUNDLER, entry, 0, 1_000_000, bundle);
    const one_per_month = (@as(u256, 1) << 160) | sc.ERC4337_ENTRY_POINT.toU256();
    try db.set_storage(entry.bytes, pbh.PBH_NONCE_LIMIT_SLOT, one_per_month);
    try testing.expectError(error.InvalidExternalNullifierNonce, host.classify(bundle_tx));
    const mainnet_quota = (@as(u256, pbh.MAINNET_NUM_PBH_PER_MONTH) << 160) | sc.ERC4337_ENTRY_POINT.toU256();
    try db.set_storage(entry.bytes, pbh.PBH_NONCE_LIMIT_SLOT, mainnet_quota);
    try host.setBlock(blockAt(JOVIAN_TIME + 2));
    try testing.expect((try host.classify(bundle_tx)) == .pbh);

    // Eight days after World ID moved to a new root, the old root has left the window.
    const root_slot = wc.pbh_builder.LATEST_ROOT_SLOT;
    try db.set_storage(sc.MAINNET_WORLD_ID.bytes, root_slot, vectors.ROOT + 1);
    try host.setBlock(blockAt(JOVIAN_TIME + 8 * 86_400));
    try testing.expectError(error.InvalidRoot, host.classify(bundle_tx));
    // Once a block observes the root again it is valid again.
    try db.set_storage(sc.MAINNET_WORLD_ID.bytes, root_slot, vectors.ROOT);
    try host.setBlock(blockAt(JOVIAN_TIME + 8 * 86_400 + 2));
    try testing.expect((try host.classify(bundle_tx)) == .pbh);

    // June 2026: the May proofs are out of period.
    try host.setBlock(blockAt(JOVIAN_TIME + 31 * 86_400));
    try testing.expectError(error.InvalidExternalNullifierPeriod, host.classify(bundle_tx));

    // Ordinary transactions are unaffected and nothing was charged along the way.
    try testing.expect((try host.classify(userTx(BUNDLER, RECIPIENT, 0, 50_000, &.{}))) == .ordinary);
    try testing.expectEqual(10 * ETHER, try balanceOf(&db, BUNDLER));
    try testing.expect(host.space.spendGasLimit() == null);
    var no_spend: [68]u8 = undefined;
    try testing.expect((try host.spendNullifiersCall(&no_spend)) == null);
}

test "E2E World Chain: Granite runs P256VERIFY at 3450 gas with no operator fee" {
    var vec: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&vec, "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e");
    var db = Database.init(testing.allocator);
    defer db.deinit();
    try seedEoa(&db, SENDER, 10 * ETHER);
    const Host = WorldChainHost(.mainnet, .GRANITE, .optimized);
    var host = try Host.init(testing.allocator, &db, blockAt(wc.hardforks.MAINNET.granite + 1));
    defer host.deinit();
    var attrs = wc.L1Attributes.MAINNET_OBSERVED;
    attrs.operator_fee_scalar = 9;
    attrs.operator_fee_constant = 9;
    try host.applyL1Attributes(attrs);

    var receipt = try host.execute(userTx(SENDER, wc.precompiles.P256_VERIFY_ADDRESS, 0, 100_000, &vec));
    defer receipt.deinit(testing.allocator);
    try testing.expect(receipt.success);
    try testing.expectEqual(@as(usize, 32), receipt.output.len);
    try testing.expectEqual(@as(u8, 1), receipt.output[31]);
    // Granite (Cancun): 21,000 + calldata + 3,450, and the operator fee does not exist yet.
    const zero_bytes = std.mem.count(u8, &vec, &.{0x00});
    const calldata_gas: u64 = @intCast(zero_bytes * 4 + (vec.len - zero_bytes) * 16);
    try testing.expectEqual(21_000 + calldata_gas + 3_450, receipt.gas_used);
    try testing.expectEqual(@as(u256, 0), receipt.operator_fee_paid);
    try testing.expectEqual(@as(u256, 0), try balanceOf(&db, sc.OPERATOR_FEE_VAULT));
    // Type 0x04 (EIP-7702) transactions do not exist before Isthmus.
    const set_code_envelope = [_]u8{0x04} ++ @as([40]u8, @splat(1));
    var set_code = userTx(SENDER, RECIPIENT, 1, 100_000, &.{});
    set_code.envelope = &set_code_envelope;
    try testing.expectError(error.TxTypeNotSupported, host.execute(set_code));
}

test "E2E World Chain: portable, optimized and JIT EvmProfiles produce bit-identical results" {
    // Sum 1..50 into slot 0.
    const loop_code = [_]u8{
        0x60, 0x00, 0x60, 0x32, 0x5b, 0x80, 0x91, 0x01,
        0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
        0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
    };
    var baseline_gas: ?u64 = null;
    var baseline_vaults: ?u256 = null;
    const ci_profiles = [_]EvmProfile{ .portable, .optimized, .jit_aggressive };
    inline for (ci_profiles) |profile| {
        var db = Database.init(testing.allocator);
        defer db.deinit();
        try seedEoa(&db, SENDER, 10 * ETHER);
        try seedContract(&db, CONTRACT, &loop_code);
        var host = try WorldChainHost(.mainnet, .JOVIAN, profile).init(testing.allocator, &db, blockAt(JOVIAN_TIME));
        defer host.deinit();
        try host.applyL1Attributes(wc.L1Attributes.MAINNET_OBSERVED);

        // Four transactions also exercise Tier 1 promotion and JIT admission (threshold 2).
        var gas_sum: u64 = 0;
        var nonce: u64 = 0;
        while (nonce < 4) : (nonce += 1) {
            var res = try host.execute(userTx(SENDER, CONTRACT, nonce, 500_000, &.{}));
            defer res.deinit(testing.allocator);
            try testing.expect(res.success);
            try testing.expectEqual(@as(u256, 1275), try db.get_storage(CONTRACT.bytes, 0));
            gas_sum += res.gas_used;
        }
        const vaults = try vaultTotal(&db);
        try testing.expectEqual(10 * ETHER, (try balanceOf(&db, SENDER)) + vaults);
        if (baseline_gas) |gas| {
            try testing.expectEqual(gas, gas_sum);
            try testing.expectEqual(baseline_vaults.?, vaults);
        } else {
            baseline_gas = gas_sum;
            baseline_vaults = vaults;
        }
    }
}
