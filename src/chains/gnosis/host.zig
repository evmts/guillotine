//! Gnosis transaction execution and block-level system transitions.
const std = @import("std");
const evm = @import("evm");
const gnosis = evm.chains.gnosis;
const common = @import("../host_common.zig");
pub const system = @import("system.zig");
const Address = common.Address;
const Receipt = common.ExecutionReceipt;
const Allocator = std.mem.Allocator;

/// Specialize once per active fork. init and setBlock check the actual block header.
pub fn GnosisHost(comptime net: gnosis.Network, comptime fork: evm.Hardfork, comptime profile: common.EvmProfile) type {
    const spec = gnosis.chainSpec(net, fork);
    const Base = common.ChainHost(spec, profile);
    return struct {
        const Self = @This();
        inner: Base,
        blob_count: usize = 0,
        deposits: std.ArrayList(u8) = .empty,

        fn resolve(header: common.Block) !common.Block {
            if (header.chain_id != spec.chain_id) return error.WrongChain;
            if (try net.schedule().forkAt(header.number, header.timestamp) != fork) return error.WrongFork;
            var block = header;
            block.base_fee_sink_override = spec.base_fee_sink;
            block.blob_base_fee = Base.Config.eips.blob_gas_price_wide(header.excess_blob_gas);
            return block;
        }

        pub fn init(allocator: Allocator, db: *evm.Database, block: common.Block) !Self {
            return .{ .inner = try Base.init(allocator, db, try resolve(block)) };
        }

        pub fn deinit(self: *Self) void {
            self.deposits.deinit(self.inner.allocator);
            self.inner.deinit();
        }

        pub fn setBlock(self: *Self, block: common.Block) !void {
            self.inner.setBlock(try resolve(block));
            self.blob_count = 0;
            self.deposits.clearRetainingCapacity();
        }

        pub fn execute(self: *Self, tx: common.Transaction) !Receipt {
            if (spec.blob_schedule) |schedule| {
                if (tx.blob_hashes.len > schedule.max - self.blob_count) return error.TooManyBlobs;
            }
            const db = self.inner.database;
            const depth = db.snapshot_depth();
            const snap = try db.create_snapshot();
            errdefer db.revert_to_depth(depth);
            var receipt = try self.inner.execute(tx);
            errdefer receipt.deinit(self.inner.allocator);
            const previous = self.deposits.items.len;
            errdefer self.deposits.shrinkRetainingCapacity(previous);
            if (spec.enable_validator_deposits and receipt.success) {
                for (0..self.inner.vm.logs.items.len) |i| {
                    const entry = self.inner.vm.logAt(i);
                    if (!std.meta.eql(entry.address, net.deposits()) or entry.topics.len == 0) continue;
                    const deposits = evm.validator_deposits;
                    if (entry.topics[0] != std.mem.readInt(
                        u256,
                        &deposits.DEPOSIT_EVENT_SIGNATURE_HASH,
                        .big,
                    )) continue;
                    const record = try deposits.extractDepositData(entry.data);
                    try self.deposits.appendSlice(self.inner.allocator, &record);
                }
            }
            try db.commit_snapshot(snap);
            self.blob_count += tx.blob_hashes.len;
            return receipt;
        }

        fn call(self: *Self, to: Address, input: []const u8) !Receipt {
            return self.inner.executeSystemCall(evm.beacon_roots.SYSTEM_ADDRESS, to, input, 30_000_000);
        }

        pub fn beginBlock(self: *Self, parent_hash: [32]u8, beacon_root: ?[32]u8) !void {
            if (spec.enable_beacon_roots != (beacon_root != null)) return error.InvalidBeaconRoot;
            if (self.inner.block.number == 0) return;
            const db = self.inner.database;
            const depth = db.snapshot_depth();
            const snap = try db.create_snapshot();
            errdefer db.revert_to_depth(depth);
            if (spec.enable_historical_block_hashes) {
                var result = try self.call(evm.historical_block_hashes.HISTORY_CONTRACT_ADDRESS, &parent_hash);
                result.deinit(self.inner.allocator);
            }
            if (beacon_root) |root| {
                var result = try self.call(evm.beacon_roots.BEACON_ROOTS_ADDRESS, &root);
                result.deinit(self.inner.allocator);
            }
            try db.commit_snapshot(snap);
        }

        fn checkedCall(self: *Self, to: Address, input: []const u8) !Receipt {
            var result = try self.call(to, input);
            if (result.success) return result;
            result.deinit(self.inner.allocator);
            return error.SystemCallFailed;
        }

        fn collectQueue(self: *Self, address: Address, kind: u8, hash: *Sha256) !void {
            if ((try self.inner.database.get_code_by_address(address.bytes)).len == 0) return error.EmptyQueueContract;
            var receipt = try self.checkedCall(address, &.{});
            defer receipt.deinit(self.inner.allocator);
            hashRequest(hash, kind, receipt.output);
        }

        /// Return the EIP-7685 requests hash from Prague. Apply GNO withdrawals and bridged xDAI rewards atomically.
        pub fn endBlock(self: *Self, withdrawals: ?[]const system.Withdrawal) !?[32]u8 {
            if (fork.isAtLeast(.SHANGHAI) != (withdrawals != null)) return error.InvalidWithdrawals;
            const db = self.inner.database;
            const depth = db.snapshot_depth();
            const snap = try db.create_snapshot();
            errdefer db.revert_to_depth(depth);
            var requests: ?[32]u8 = null;
            if (spec.enable_validator_withdrawals) {
                var hash = Sha256.init(.{});
                hashRequest(&hash, 0, self.deposits.items);
                try self.collectQueue(evm.eips.WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS, 1, &hash);
                try self.collectQueue(evm.eips.CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS, 2, &hash);
                requests = hash.finalResult();
            }
            if (withdrawals) |list| {
                var buffer: system.WithdrawalBuffer = undefined;
                var receipt = try self.checkedCall(net.deposits(), try system.withdrawalPayload(&buffer, list));
                receipt.deinit(self.inner.allocator);
            }
            const reward = net.rewards();
            if (try db.get_account(reward.bytes)) |_| {
                if ((try db.get_code_by_address(reward.bytes)).len != 0) {
                    var receipt = try self.checkedCall(reward, &system.rewardPayload(self.inner.block.coinbase));
                    defer receipt.deinit(self.inner.allocator);
                    try system.creditRewards(db, receipt.output);
                }
            }
            try db.commit_snapshot(snap);
            return requests;
        }
    };
}

const Sha256 = std.crypto.hash.sha2.Sha256;

fn hashRequest(hash: *Sha256, kind: u8, data: []const u8) void {
    if (data.len == 0) return;
    var request = Sha256.init(.{});
    request.update(&.{kind});
    request.update(data);
    hash.update(&request.finalResult());
}

test "Gnosis blob pricing, collector credit at Prague and block quota" {
    const testing = std.testing;
    inline for ([_]evm.Hardfork{ .CANCUN, .OSAKA }) |fork| {
        const timestamp = if (fork == .CANCUN) gnosis.MAINNET.cancun else gnosis.MAINNET.osaka;
        const sender = Address.fromU256(0x11111);
        const target = Address.fromU256(0x22222);
        var db = evm.Database.init(testing.allocator);
        defer db.deinit();
        const initial: u256 = 1_000_000_000_000_000_000;
        try db.set_balance(sender.bytes, initial);
        const code = try db.set_code(&.{ 0x4a, 0x5f, 0x55, 0x5f, 0x49, 0x60, 1, 0x55, 0x00 });
        var contract = evm.Account.zero();
        contract.code_hash = code;
        try db.set_account(target.bytes, contract);
        const Host = GnosisHost(.mainnet, fork, .optimized);
        var host = try Host.init(testing.allocator, &db, .{
            .chain_id = 100,
            .number = 40_000_000,
            .timestamp = timestamp,
            .gas_limit = 17_000_000,
            .coinbase = Address.fromU256(0x4444),
            .base_fee = 9,
            .excess_blob_gas = 1,
            .base_fee_sink_override = .burn,
        });
        defer host.deinit();
        // fake_exponential(10^9, 1, 1112826), including rounding within the series.
        const price: u256 = 1_000_000_898;
        try testing.expectEqual(price, host.inner.block.blob_base_fee);
        const hash = [1]u8{1} ++ @as([31]u8, @splat(0xab));
        const tx = common.Transaction{
            .kind = .eip4844,
            .sender = sender,
            .to = target,
            .gas_limit = 120_000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 12, .max_priority_fee_per_gas = 2 } },
            .max_fee_per_blob_gas = price + 1,
            .blob_hashes = &.{ hash, hash },
        };
        var result = try host.execute(tx);
        defer result.deinit(testing.allocator);
        try testing.expect(result.success);
        try testing.expectEqual(price, try db.get_storage(target.bytes, 0));
        try testing.expectEqual(std.mem.readInt(u256, &hash, .big), try db.get_storage(target.bytes, 1));
        try testing.expectEqual(price * 262_144, result.blob_fee_paid);
        const collector = gnosis.MAINNET_SPEC.base_fee_sink.collector;
        const extra = if (fork == .OSAKA) result.blob_fee_paid else 0;
        try testing.expectEqual(result.base_fee_paid + extra, try db.get_balance(collector.bytes));
        try testing.expectEqual(
            initial - result.blob_fee_paid - result.base_fee_paid - result.priority_fee_paid,
            try db.get_balance(sender.bytes),
        );
        try testing.expectError(error.TooManyBlobs, host.execute(tx));
        try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    }
}

test "Gnosis system calls run in order and roll back invalid bridge rewards" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const author = Address.fromU256(0x4444);
    const recipient = Address.fromU256(0x5555);
    var host = try GnosisHost(.mainnet, .OSAKA, .optimized).init(alloc, &db, .{
        .chain_id = 100,
        .number = 45_000_000,
        .timestamp = gnosis.MAINNET.osaka,
        .gas_limit = 17_000_000,
        .coinbase = author,
        .base_fee = 1,
    });
    defer host.deinit();
    var contract = evm.Account.zero();
    contract.code_hash = try db.set_code(&.{ 0x5f, 0x35, 0x5f, 0x55, 0x33, 0x60, 1, 0x55, 0x00 });
    for ([_]Address{ evm.historical_block_hashes.HISTORY_CONTRACT_ADDRESS, evm.beacon_roots.BEACON_ROOTS_ADDRESS, gnosis.Network.mainnet.deposits() }) |target| try db.set_account(target.bytes, contract);
    const hash = @as([32]u8, @splat(0xaa));
    const root = @as([32]u8, @splat(0xbb));
    try host.beginBlock(hash, root);
    try testing.expectEqual(
        std.mem.readInt(u256, &hash, .big),
        try db.get_storage(evm.historical_block_hashes.HISTORY_CONTRACT_ADDRESS.bytes, 0),
    );
    try testing.expectEqual(
        std.mem.readInt(u256, &root, .big),
        try db.get_storage(evm.beacon_roots.BEACON_ROOTS_ADDRESS.bytes, 0),
    );
    try testing.expectEqual(
        std.mem.readInt(u160, &evm.beacon_roots.SYSTEM_ADDRESS.bytes, .big),
        try db.get_storage(evm.beacon_roots.BEACON_ROOTS_ADDRESS.bytes, 1),
    );

    // Each request queue returns one byte. Check both payloads and their ordering in requests_hash.
    contract.code_hash = try db.set_code(&.{ 0x60, 1, 0x5f, 0x53, 0x60, 1, 0x5f, 0xf3 });
    try db.set_account(evm.eips.WITHDRAWAL_REQUEST_PREDEPLOY_ADDRESS.bytes, contract);
    try db.set_account(evm.eips.CONSOLIDATION_REQUEST_PREDEPLOY_ADDRESS.bytes, contract);
    const rewards = gnosis.Network.mainnet.rewards();
    try db.set_account(rewards.bytes, contract);
    const transfers = [_]system.Withdrawal{.{ .address = recipient, .amount_gwei = 123 }};
    try testing.expectError(error.InvalidRewardOutput, host.endBlock(&transfers));
    try testing.expectEqual(@as(u256, 0), try db.get_storage(gnosis.Network.mainnet.deposits().bytes, 0));

    // Return ABI (address[], uint256[]) containing one bridged mint of 42 wei.
    var reward_code = [_]u8{ 0x60, 192, 0x60, 10, 0x5f, 0x39, 0x60, 192, 0x5f, 0xf3 } ++ @as([192]u8, @splat(0));
    const output = reward_code[10..];
    output[31] = 64;
    output[63] = 128;
    output[95] = 1;
    @memcpy(output[108..128], &recipient.bytes);
    output[159] = 1;
    output[191] = 42;
    contract.code_hash = try db.set_code(&reward_code);
    try db.set_account(rewards.bytes, contract);
    const requests = (try host.endBlock(&transfers)).?;
    try testing.expectEqual(try evm.eips.computeRequestsHash(&.{ &.{ 1, 1 }, &.{ 2, 1 } }), requests);
    try testing.expectEqual(@as(u256, 42), try db.get_balance(recipient.bytes));
    try testing.expectEqual(@as(u256, 0), try db.get_balance(author.bytes));
    try testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "Gnosis EIP-6110 filters by network deposit address and rolls back malformed events" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const sender = Address.fromU256(0xa11ce);
    const foreign = gnosis.Network.chiado.deposits();
    const local = gnosis.Network.mainnet.deposits();
    try db.set_balance(sender.bytes, 1_000_000_000);
    // CALLDATACOPY followed by LOG1(0, calldatasize, DepositEvent signature).
    const logger = [_]u8{ 0x36, 0x5f, 0x5f, 0x37, 0x7f } ++ evm.validator_deposits.DEPOSIT_EVENT_SIGNATURE_HASH ++
        [_]u8{ 0x36, 0x5f, 0xa1, 0x00 };
    var account = evm.Account.zero();
    account.code_hash = try db.set_code(&logger);
    try db.set_account(local.bytes, account);
    try db.set_account(foreign.bytes, account);
    var host = try GnosisHost(.mainnet, .OSAKA, .optimized).init(alloc, &db, .{
        .chain_id = 100,
        .number = 45_000_000,
        .timestamp = gnosis.MAINNET.osaka,
        .gas_limit = 17_000_000,
        .coinbase = Address.fromU256(0xbeef),
        .base_fee = 1,
    });
    defer host.deinit();
    var tx = common.Transaction{
        .to = foreign,
        .sender = sender,
        .gas_limit = 200_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2, .max_priority_fee_per_gas = 1 } },
    };
    var ignored = try host.execute(tx);
    defer ignored.deinit(alloc);
    try testing.expect(ignored.success);
    tx.to = local;
    tx.nonce = 1;
    try testing.expectError(error.InvalidDepositEventLength, host.execute(tx));
    try testing.expectEqual(@as(u64, 1), (try db.get_account(sender.bytes)).?.nonce);
    var data: [576]u8 = @splat(0);
    for ([_]u16{ 160, 256, 320, 384, 512 }, [_]u8{ 48, 32, 8, 96, 8 }, 0..) |offset, len, i| {
        std.mem.writeInt(u256, data[i * 32 ..][0..32], offset, .big);
        std.mem.writeInt(u256, data[offset..][0..32], len, .big);
    }
    data[192] = 0x77;
    tx.input = &data;
    var accepted = try host.execute(tx);
    defer accepted.deinit(alloc);
    try testing.expect(accepted.success);
    const expected = try evm.validator_deposits.extractDepositData(&data);
    try testing.expectEqualSlices(u8, &expected, host.deposits.items);
}

test "Gnosis Osaka EIP-7918 reserve uses the network's one gwei floor" {
    const rules = common.ChainHost(gnosis.MAINNET_SPEC, .optimized).Config.eips;
    try std.testing.expectEqual(@as(u64, 0), rules.excess_blob_gas(0, 131_072, 16_000_000_000));
    try std.testing.expectEqual(@as(u64, 65_536), rules.excess_blob_gas(0, 131_072, 16_000_000_001));
}
