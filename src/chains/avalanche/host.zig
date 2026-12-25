//! C-Chain host. External consensus provides Warp predicate results, in
//! transaction access-list order, after validator-set signature verification.
const std = @import("std");
const evm = @import("evm");
const common = @import("../host_common.zig");
const ava = evm.chains.avalanche;
const warp = ava.precompiles;
const Context = @import("warp.zig").Context;

pub fn AvalancheHost(comptime net: ava.Network, comptime fork: ava.Fork, comptime profile: common.EvmProfile) type {
    const Base = common.ChainHost(ava.chainSpec(net, fork), profile);
    return struct {
        const Self = @This();
        pub const Spec = Base.Spec;
        inner: Base,

        fn validate(block: common.Block) !void {
            if (block.chain_id != net.id()) return error.WrongChain;
            if (net.forkAt(block.timestamp) != fork) return error.WrongFork;
            if (!block.coinbase.eql(ava.BLACKHOLE)) return error.InvalidCoinbase;
            if (block.base_fee_sink_override != null) return error.InvalidFeeSink;
            if (!fork.active(.ApricotPhase3) and block.base_fee != 0) return error.UnexpectedBaseFee;
        }
        pub fn init(allocator: std.mem.Allocator, db: *evm.Database, block: common.Block) !Self {
            try validate(block);
            return .{ .inner = try Base.init(allocator, db, block) };
        }
        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }
        pub fn setBlock(self: *Self, block: common.Block) !void {
            try validate(block);
            self.inner.setBlock(block);
        }
        pub fn execute(self: *Self, tx: common.Transaction) !common.ExecutionReceipt {
            return self.executeWithPredicates(tx, &.{});
        }
        pub fn executeWithPredicates(
            self: *Self,
            tx: common.Transaction,
            results: []const bool,
        ) !common.ExecutionReceipt {
            if (tx.kind == .eip2930 and !fork.active(.ApricotPhase2)) return error.TxTypeNotSupported;
            if (tx.kind == .eip1559 and !fork.active(.ApricotPhase3)) return error.TxTypeNotSupported;
            if (!fork.active(.Durango)) {
                if (results.len != 0) return error.UnexpectedPredicate;
                return self.inner.execute(tx);
            }
            var arena = std.heap.ArenaAllocator.init(self.inner.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            if (results.len > tx.access_list.len) return error.UnexpectedPredicate;
            const predicates = try alloc.alloc(warp.Predicate, results.len);
            var count: usize = 0;
            var gas: u128 = 0;
            for (tx.access_list) |entry| {
                if (!entry.address.eql(warp.WARP)) {
                    gas += 2400 + @as(u128, 1900) * entry.storage_keys.len;
                    continue;
                }
                if (count >= results.len) return error.MissingPredicateResult;
                const buf = try alloc.alloc(u8, try std.math.mul(usize, 32, entry.storage_keys.len));
                for (entry.storage_keys, 0..) |key, i| std.mem.writeInt(u256, buf[32 * i ..][0..32], key, .big);
                predicates[count] = try warp.Predicate.parse(buf, results[count]);
                gas += predicates[count].intrinsic(warp.Gas.schedule(fork.active(.Granite)));
                count += 1;
            }
            if (count != results.len) return error.UnexpectedPredicate;
            var ctx = Context{
                .network = if (net == .mainnet) 1 else 5,
                .source = warp.blockchainId(net),
                .granite = fork.active(.Granite),
                .predicates = predicates,
            };
            self.inner.list_gas = gas;
            defer self.inner.list_gas = null;
            self.inner.setStatefulPrecompileDispatcher(.{ .context = &ctx, .execute = Context.dispatch });
            defer self.inner.setStatefulPrecompileDispatcher(null);
            return self.inner.execute(tx);
        }
    };
}

test "Avalanche Granite Warp ID and AVAX burn across execution profiles" {
    const alloc = std.testing.allocator;
    const sender = common.Address.fromU256(0x1234);
    inline for ([_]common.EvmProfile{ .portable, .optimized, .jit_aggressive }) |profile| {
        var db = evm.Database.init(alloc);
        defer db.deinit();
        var acc = evm.Account.zero();
        acc.balance = 1_000_000;
        try db.set_account(sender.bytes, acc);
        var host = try AvalancheHost(.mainnet, .Granite, profile).init(alloc, &db, .{
            .number = 70_000_000,
            .timestamp = 1763568000,
            .chain_id = 43114,
            .coinbase = ava.BLACKHOLE,
            .gas_limit = 15_000_000,
            .base_fee = 10,
        });
        defer host.deinit();
        var res = try host.execute(.{
            .sender = sender,
            .to = warp.WARP,
            .input = &warp.get_id,
            .gas_limit = 50000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = 20, .max_priority_fee_per_gas = 3 } },
        });
        defer res.deinit(alloc);
        try std.testing.expect(res.success);
        try std.testing.expectEqualSlices(u8, &warp.blockchainId(.mainnet), res.output);
        try std.testing.expectEqual(21264, res.gas_used);
        try std.testing.expectEqual(res.gas_used * 13, (try db.get_account(ava.BLACKHOLE.bytes)).?.balance);
        try std.testing.expectEqual(1_000_000 - res.gas_used * 13, (try db.get_account(sender.bytes)).?.balance);
    }
}

test "Avalanche Warp event, indexed predicate and failed verification" {
    const alloc = std.testing.allocator;
    const sender = common.Address.fromU256(0x1234);
    var db = evm.Database.init(alloc);
    defer db.deinit();
    var acc = evm.Account.zero();
    acc.balance = 10_000_000;
    try db.set_account(sender.bytes, acc);
    var host = try AvalancheHost(.mainnet, .Granite, .optimized).init(alloc, &db, .{
        .number = 70_000_000,
        .timestamp = 1763568000,
        .chain_id = 43114,
        .coinbase = ava.BLACKHOLE,
        .gas_limit = 15_000_000,
        .base_fee = 1,
    });
    defer host.deinit();
    var input: [100]u8 = @splat(0);
    input[0..4].* = warp.send_message;
    input[35] = 32;
    input[67] = 3;
    @memcpy(input[68..71], "abc");
    var tx = common.Transaction{
        .sender = sender,
        .to = warp.WARP,
        .input = &input,
        .gas_limit = 300000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = 2, .max_priority_fee_per_gas = 1 } },
    };
    var sent = try host.execute(tx);
    defer sent.deinit(alloc);
    try std.testing.expect(sent.success);
    try std.testing.expectEqual(32, sent.output.len);
    try std.testing.expectEqual(
        0x06dfef3ed12bf762f7c27b4b27d4d3259137c2728d50df9ff7538757c38ca054,
        std.mem.readInt(u256, sent.output[0..32], .big),
    );
    try std.testing.expectEqual(1, host.inner.vm.logs.items.len);
    const log = host.inner.vm.logAt(0);
    try std.testing.expectEqual(sender.toU256(), log.topics[1]);
    try std.testing.expectEqual(std.mem.readInt(u256, sent.output[0..32], .big), log.topics[2]);
    var signed: [192]u8 = @splat(0);
    @memcpy(signed[0..79], log.data[64..143]);
    signed[86] = 1;
    signed[87] = 3;
    signed[184] = 0xff;
    var keys: [6]u256 = undefined;
    for (&keys, 0..) |*key, i| key.* = std.mem.readInt(u256, signed[i * 32 ..][0..32], .big);
    tx.access_list = &.{.{ .address = warp.WARP, .storage_keys = &keys }};
    tx.input = &(warp.get_message ++ (@as([32]u8, @splat(0))));
    tx.nonce = 1;
    try std.testing.expectError(error.MissingPredicateResult, host.execute(tx));
    var read = try host.executeWithPredicates(tx, &.{true});
    defer read.deinit(alloc);
    try std.testing.expectEqual(224, read.output.len);
    try std.testing.expectEqual(1, read.output[63]);
    try std.testing.expectEqualSlices(u8, "abc", read.output[192..195]);
    try std.testing.expectEqualSlices(u8, &sender.bytes, read.output[108..128]);
    tx.nonce = 2;
    var failed = try host.executeWithPredicates(tx, &.{false});
    defer failed.deinit(alloc);
    try std.testing.expectEqual(192, failed.output.len);
    try std.testing.expectEqual(0, failed.output[63]);
    try std.testing.expectEqual(6 * 512, read.gas_used - failed.gas_used);
    try std.testing.expectEqual(21000 + 4 * 16 + 32 * 4 + 125000 + 6 * 512 + 2 * 250 + 750, failed.gas_used);
}

test "Avalanche opcode 0x44 returns the header difficulty before and after Durango" {
    const alloc = std.testing.allocator;
    const sender = common.Address.fromU256(0x1234);
    const target = common.Address.fromU256(0xc0de);
    // DIFFICULTY; MSTORE(0); RETURN(0, 32)
    const code = [_]u8{ 0x44, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    inline for ([_]ava.Fork{ .Cortina, .Granite }) |fork| {
        var db = evm.Database.init(alloc);
        defer db.deinit();
        var acc = evm.Account.zero();
        acc.balance = 1_000_000;
        try db.set_account(sender.bytes, acc);
        acc.balance = 0;
        acc.code_hash = try db.set_code(&code);
        try db.set_account(target.bytes, acc);
        var host = try AvalancheHost(.mainnet, fork, .optimized).init(alloc, &db, .{
            .number = 70_000_000,
            .timestamp = ava.Network.mainnet.activation(fork),
            .chain_id = 43114,
            .coinbase = ava.BLACKHOLE,
            .gas_limit = 15_000_000,
            .base_fee = 1,
            .difficulty = 1,
        });
        defer host.deinit();
        var res = try host.execute(.{
            .kind = .legacy,
            .sender = sender,
            .to = target,
            .gas_limit = 50_000,
            .fee = .{ .legacy = 1 },
        });
        defer res.deinit(alloc);
        try std.testing.expect(res.success);
        try std.testing.expectEqual(1, std.mem.readInt(u256, res.output[0..32], .big));
    }
}
