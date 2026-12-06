//! Cronos transaction and block context adapter over Guillotine's EVM.

const std = @import("std");
const evm = @import("evm");
const host = @import("../host_common.zig");

const cronos = evm.chains.cronos;
pub const native = @import("native.zig");
pub const Params = cronos.fee_market.Params;
pub const Network = cronos.Network;

pub const Block = struct {
    number: u64,
    timestamp: u64,
    proposer: host.Address,
    gas_limit: ?u64 = null,
    /// Base fee already set by the fee-market BeginBlock transition.
    base_fee: u256,
    fee_market: Params = .{},
    block_hashes: []const [32]u8 = &.{},
    max_callback_gas: u64 = 50_000,
};

pub fn CronosHost(comptime network: Network, comptime fork: evm.Hardfork, comptime profile: host.EvmProfile) type {
    const spec = comptime cronos.chainSpec(network, fork);
    const Inner = host.ChainHost(spec, profile);

    return struct {
        const Self = @This();
        pub const Spec = spec;

        inner: Inner,
        fee_market: Params,
        dispatcher: native.Dispatcher,
        gas_remaining: u64,

        pub fn init(allocator: std.mem.Allocator, db: *evm.Database, block: Block, keepers: ?native.Keepers) !Self {
            const resolved = try resolveBlock(block);
            return .{
                .inner = try Inner.init(allocator, db, resolved),
                .fee_market = block.fee_market,
                .dispatcher = .{
                    .keepers = keepers,
                    .version = nativeVersion(network, block.number),
                    .max_callback_gas = block.max_callback_gas,
                },
                .gas_remaining = resolved.gas_limit,
            };
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn setBlock(self: *Self, block: Block) !void {
            const resolved = try resolveBlock(block);
            self.inner.setBlock(resolved);
            self.fee_market = block.fee_market;
            self.dispatcher.version = nativeVersion(network, block.number);
            self.dispatcher.max_callback_gas = block.max_callback_gas;
            self.gas_remaining = resolved.gas_limit;
        }

        pub fn execute(self: *Self, tx: host.Transaction) !host.ExecutionReceipt {
            if (tx.gas_limit > self.gas_remaining) return error.GasLimitExceedsBlockLimit;
            const price = try tx.fee.effectiveGasPrice(self.inner.block.base_fee);
            if (!self.fee_market.acceptsPrice(price)) return error.GasPriceBelowMinimum;
            if (self.dispatcher.version != null) self.inner.setStatefulPrecompileDispatcher(self.dispatcher.runtime());
            defer self.inner.setStatefulPrecompileDispatcher(null);
            const receipt = try self.inner.execute(tx);
            self.gas_remaining -= receipt.gas_billed;
            return receipt;
        }

        fn resolveBlock(block: Block) !host.Block {
            try block.fee_market.validate();
            if (network.schedule().hardforkAt(block.number) != fork) return error.WrongCronosHardfork;
            const gas_limit = block.gas_limit orelse network.gasLimitAt(block.number);
            if (gas_limit == 0 or gas_limit > std.math.maxInt(i64)) return error.InvalidBlockGasLimit;
            return .{
                .chain_id = network.chainId(),
                .number = block.number,
                .timestamp = block.timestamp,
                .gas_limit = gas_limit,
                .coinbase = block.proposer,
                .base_fee = if (fork == .BERLIN or block.fee_market.no_base_fee) 0 else block.base_fee,
                .block_hashes = block.block_hashes,
                .min_gas_multiplier = block.fee_market.min_gas_multiplier,
                .bill_pre_refund_gas = block.number >= network.schedule().v1_1,
            };
        }
    };
}

fn nativeVersion(network: Network, height: u64) ?native.methods.Version {
    const schedule = network.schedule();
    if (height >= schedule.v1_5) return .v1_5;
    if (height >= schedule.v1_4) return .v1_4;
    if (height >= schedule.shanghai) return .v1_1;
    if (height >= schedule.v1_1) return .v1_1_rc0;
    return null;
}

test "Cronos collector receives the base fee and tip with Ethermint minimum billed gas" {
    const Host = CronosHost(.mainnet, .PRAGUE, .portable);
    const allocator = std.testing.allocator;
    var db = evm.Database.init(allocator);
    defer db.deinit();
    const sender = host.Address.fromU256(0xa1);
    const recipient = host.Address.fromU256(0xa2);
    const proposer = host.Address.fromU256(0xa3);
    const initial = 100_000_000_000_000_000;
    const base = 375_000_000_000;
    try db.set_account(
        sender.bytes,
        .{ .balance = initial, .nonce = 0, .code_hash = @splat(0), .storage_root = @splat(0) },
    );
    var instance = try Host.init(allocator, &db, .{
        .number = cronos.hardforks.MAINNET.v1_5,
        .timestamp = 0,
        .proposer = proposer,
        .base_fee = base,
    }, null);
    defer instance.deinit();
    var receipt = try instance.execute(.{
        .sender = sender,
        .to = recipient,
        .gas_limit = 60_001,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = base + 7, .max_priority_fee_per_gas = 2 } },
        .value = 50,
    });
    defer receipt.deinit(allocator);

    try std.testing.expect(receipt.success);
    try std.testing.expectEqual(@as(u64, 30_000), receipt.gas_used);
    try std.testing.expectEqual(@as(u256, 30_000 * base), receipt.base_fee_paid);
    try std.testing.expectEqual(@as(u256, 60_000), receipt.priority_fee_paid);
    const balance = (try db.get_account(cronos.fee_market.collector.bytes)).?.balance;
    try std.testing.expectEqual(receipt.base_fee_paid + receipt.priority_fee_paid, balance);
    try std.testing.expectEqual(@as(u256, initial) - balance - 50, (try db.get_account(sender.bytes)).?.balance);
    try std.testing.expectEqual(@as(u256, 50), (try db.get_account(recipient.bytes)).?.balance);
    try std.testing.expectEqual(null, try db.get_account(proposer.bytes));
    try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
}

test "Cronos dispatch meters ICA, validates ABI, and rolls keeper writes back on rejection" {
    const Keeper = struct {
        fn receive(_: ?*anyopaque, _: native.Request) !bool {
            return error.UnexpectedMethod;
        }

        fn execute(_: ?*anyopaque, request: native.Request) !native.Reply {
            const context = request.call.host;
            if (std.mem.eql(u8, request.method.name, "queryAccount")) {
                try std.testing.expectEqualStrings("connection-0", request.args[0].bytes);
                const state = try context.sload(context.context, native.methods.ica, 1);
                return .{ .bytes = if (state.value == 0) "" else "crc1controller" };
            }
            try std.testing.expectEqualStrings("registerAccount", request.method.name);
            try context.sstore(context.context, native.methods.ica, 1, 1);
            if (request.args[2].int32 != 2) return error.NativeRejected;
            return .{ .boolean = true };
        }
    };
    const abi = @import("abi.zig");
    const Host = CronosHost(.mainnet, .PRAGUE, .optimized);
    const allocator = std.testing.allocator;
    const sender = host.Address.fromU256(0xa1);
    var db = evm.Database.init(allocator);
    defer db.deinit();
    var instance = try Host.init(allocator, &db, .{
        .number = cronos.hardforks.MAINNET.v1_5,
        .timestamp = 0,
        .proposer = host.Address.fromU256(0xa2),
        .base_fee = 0,
        .fee_market = .{ .min_gas_price = 0, .min_gas_multiplier = 0 },
    }, .{ .execute = Keeper.execute, .receiver_is_source = Keeper.receive });
    defer instance.deinit();

    var query: [132]u8 = @splat(0);
    query[0..4].* = abi.selector("queryAccount(string,address)");
    query[35] = 64;
    query[99] = 12;
    query[100..112].* = "connection-0".*;
    var tx: host.Transaction = .{ .sender = sender, .to = native.methods.ica, .gas_limit = 400_000, .input = &query };
    var receipt = try instance.execute(tx);
    defer receipt.deinit(allocator);
    try std.testing.expect(receipt.success);
    try std.testing.expectEqual(@as(usize, 64), receipt.output.len);
    try std.testing.expectEqual(@as(u8, 32), receipt.output[31]);
    var intrinsic: u64 = 21_000;
    for (query) |byte| intrinsic += if (byte == 0) @as(u64, 4) else 16;
    try std.testing.expectEqual(intrinsic + 100_000 + query.len * 3, receipt.gas_used);

    query[35] = 255;
    tx.nonce += 1;
    var malformed = try instance.execute(tx);
    defer malformed.deinit(allocator);
    try std.testing.expect(!malformed.success);
    try std.testing.expectEqual(tx.gas_limit, malformed.gas_used);

    var register: [164]u8 = @splat(0);
    register[0..4].* = abi.selector("registerAccount(string,string,int32)");
    register[35] = 96;
    register[67] = 128;
    tx.input = &register;
    tx.nonce += 1;
    var rejected = try instance.execute(tx);
    defer rejected.deinit(allocator);
    try std.testing.expect(!rejected.success);
    try std.testing.expectEqual(@as(u256, 0), try db.get_storage(native.methods.ica.bytes, 1));

    register[99] = 2;
    tx.nonce += 1;
    var accepted = try instance.execute(tx);
    defer accepted.deinit(allocator);
    try std.testing.expect(accepted.success);
    try std.testing.expectEqual(@as(u8, 1), accepted.output[31]);
    try std.testing.expectEqual(@as(u256, 1), try db.get_storage(native.methods.ica.bytes, 1));

    tx.to = native.methods.bank;
    tx.nonce += 1;
    var bank = try instance.execute(tx);
    defer bank.deinit(allocator);
    try std.testing.expect(bank.success);
    try std.testing.expectEqual(@as(usize, 0), bank.output.len);
}
