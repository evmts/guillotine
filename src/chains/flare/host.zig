//! Flare mainnet host. The node supplies authenticated cross-chain reads.
const std = @import("std");
const evm = @import("evm");
const common = @import("../host_common.zig");
const flare = evm.chains.flare;
const sys = flare.system_contracts;
const pre = flare.precompiles;
const warp = evm.chains.avalanche.precompiles;

pub fn FlareHost(comptime fork: flare.Fork, comptime profile: common.EvmProfile) type {
    const Hooks = struct {
        pub fn afterSettlement(self: anytype) !void {
            const db = self.database;
            if (try db.get_account(sys.DAEMON.bytes) == null) return;
            const depth = db.snapshot_depth();
            const snapshot = try db.create_snapshot();
            errdefer db.revert_to_depth(depth);
            const gas = self.block.gas_limit *| 100;
            const result = try protocolCall(self, sys.DAEMON, sys.DAEMON, "\x7f\xec\x8d\x38", gas);
            if (result.success and result.output.len == 32) {
                const mint = std.mem.readInt(u256, result.output[0..32], .big);
                if (mint > 60_000_000 * 1_000_000_000_000_000_000) return db.revert_to_snapshot(snapshot);
                if (mint > 0) {
                    var account = (try db.get_account(sys.DAEMON.bytes)) orelse evm.Account.zero();
                    account.balance = try std.math.add(u256, account.balance, mint);
                    try db.set_account(sys.DAEMON.bytes, account);
                }
            }
            try db.commit_snapshot(snapshot);
        }

        pub fn beforeSettlement(self: anytype, tx: common.Transaction, output: []const u8) !void {
            if (!fork.active(.Helicon)) try legacy(self, tx, output);
        }
        pub fn settle(
            block: common.Block,
            tx: common.Transaction,
            price: u256,
            used: u64,
            ok: bool,
            output: []const u8,
        ) !common.FeeSettlement {
            const floor = if (fork.active(.Helicon)) tx.gas_limit / 2 + tx.gas_limit % 2 else 0;
            const billed = @max(floor, used);
            const priority = ok and flare.fees.prioritised(block.timestamp, tx.to, tx.gas_limit, tx.input, output);
            const fees = try flare.fees.settle(tx.gas_limit, billed, block.base_fee, price, priority);
            return .{
                .gas_billed = billed,
                .base_fee_paid = fees.base,
                .priority_fee_paid = fees.tip,
                .sender_refund = fees.refund,
            };
        }
    };
    const Base = common.ChainHostWith(flare.chainSpec(fork), profile, Hooks);
    return struct {
        const Self = @This();
        pub const Spec = Base.Spec;
        inner: Base,
        external: ?evm.StatefulPrecompileDispatcher = null,
        failure: ?anyerror = null,
        p_chain_height: ?u64 = null,
        context: @import("../avalanche/warp.zig").Context = .{
            .network = 14,
            .source = pre.BLOCKCHAIN_ID,
            .granite = fork.active(.Granite),
            .predicates = &.{},
        },

        fn validate(block: common.Block) !void {
            if (block.chain_id != 14) return error.WrongChain;
            if (flare.Network.mainnet.forkAt(block.timestamp) != fork) return error.WrongFork;
            if (!block.coinbase.eql(sys.COINBASE)) return error.InvalidCoinbase;
            if (block.base_fee_sink_override != null or block.fee_recipient_override != null) {
                return error.InvalidFeeSink;
            }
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
            self.p_chain_height = null;
        }

        pub fn attachPrecompiles(self: *Self) void {
            self.inner.setStatefulPrecompileDispatcher(.{ .context = self, .execute = dispatch });
        }

        fn dispatch(ptr: ?*anyopaque, call: evm.StatefulPrecompileCall) anyerror!?evm.StatefulPrecompileOutput {
            const self: *Self = @ptrCast(@alignCast(ptr orelse return error.MissingContext));
            return self.native(call) catch |err| {
                self.failure = err;
                return err;
            };
        }
        fn native(self: *Self, call: evm.StatefulPrecompileCall) anyerror!?evm.StatefulPrecompileOutput {
            const addr = call.address;

            if (!(fork.active(.Durango) and addr.eql(pre.WARP)) and
                !(fork.active(.Helicon) and addr.eql(pre.GATEWAY)) and
                !addr.eql(pre.GENESIS) and !addr.eql(pre.BALANCE) and !addr.eql(pre.CALL)) return null;
            if (call.kind == .delegatecall or call.kind == .callcode) {
                if (fork.active(.Granite)) return .{ .status = .revert, .gas_used = call.gas_limit };
                if (call.timestamp >= 1754107200) return error.InvalidDelegate;
            }
            if (pre.deprecated(fork, addr)) return .{ .status = .revert, .gas_used = 0 };
            if (addr.eql(pre.CALL) and call.timestamp >= 1663347600) return .{
                .status = .halt,
                .gas_used = call.gas_limit,
            };
            if (addr.eql(pre.BALANCE)) {
                if (call.gas_limit < 2100) return .{ .status = .halt, .gas_used = call.gas_limit };
                if (call.input.len != 52) return .{ .status = .revert, .gas_used = 2100 };
                const key = std.mem.readInt(u256, call.input[20..52], .big) | evm.Database.asset_bit;
                const db = self.inner.database;
                const previous = db.partition_storage;
                db.partition_storage = false;
                defer db.partition_storage = previous;
                const value = try db.get_storage(call.input[0..20].*, key);
                const out = try call.allocator.alloc(u8, 32);
                std.mem.writeInt(u256, out[0..32], value, .big);
                return .{ .status = .success, .gas_used = 2100, .output = out };
            }
            if (addr.eql(pre.WARP)) return @import("../avalanche/warp.zig").Context.dispatch(&self.context, call);
            if (addr.eql(pre.GATEWAY)) {
                const height = std.mem.startsWith(u8, call.input, &pre.height_selector);
                if (height or std.mem.startsWith(u8, call.input, &pre.asset_selector)) {
                    if (call.gas_limit < 200) return .{ .status = .halt, .gas_used = call.gas_limit };
                    const out = try call.allocator.dupe(u8, &pre.NATIVE_ID);
                    if (height) {
                        const bound = self.p_chain_height orelse return error.MissingChainState;
                        std.mem.writeInt(u256, out[0..32], bound, .big);
                    }
                    return .{ .status = .success, .gas_used = 200, .output = out };
                }
            }
            if (self.external) |provider| {
                if (try provider.execute(provider.context, call)) |out| return out;
            }

            return error.MissingChainState;
        }

        pub fn execute(self: *Self, tx: common.Transaction) !common.ExecutionReceipt {
            return self.executeWithPredicates(tx, &.{});
        }

        pub fn executeWithPredicates(
            self: *Self,
            tx: common.Transaction,
            results: []const bool,
        ) !common.ExecutionReceipt {
            if (tx.kind == .eip4844) return error.TxTypeNotSupported;
            if (results.len > tx.access_list.len) return error.UnexpectedPredicate;
            var arena = std.heap.ArenaAllocator.init(self.inner.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const predicates = try alloc.alloc(warp.Predicate, results.len);
            var count: usize = 0;
            var gas: u128 = 0;
            for (tx.access_list) |entry| {
                if (!fork.active(.Durango) or !entry.address.eql(pre.WARP)) {
                    gas += 2400 + @as(u128, 1900) * entry.storage_keys.len;
                    continue;
                }
                if (count >= results.len) return error.MissingPredicateResult;
                const bytes = try alloc.alloc(u8, try std.math.mul(usize, entry.storage_keys.len, 32));
                for (entry.storage_keys, 0..) |key, i| std.mem.writeInt(u256, bytes[i * 32 ..][0..32], key, .big);
                predicates[count] = try warp.Predicate.parse(bytes, results[count]);
                gas += predicates[count].intrinsic(warp.Gas.schedule(fork.active(.Granite)));
                count += 1;
            }
            if (count != results.len) return error.UnexpectedPredicate;
            self.context.predicates = predicates;
            defer self.context.predicates = &.{};
            self.inner.list_gas = gas;
            defer self.inner.list_gas = null;
            self.failure = null;
            self.inner.setStatefulPrecompileDispatcher(.{ .context = self, .execute = dispatch });
            defer self.inner.setStatefulPrecompileDispatcher(null);
            const db = self.inner.database;
            const previous = db.partition_storage;
            db.partition_storage = true;
            defer db.partition_storage = previous;
            const depth = db.snapshot_depth();
            const snapshot = try db.create_snapshot();
            errdefer db.revert_to_depth(depth);
            var result = try self.inner.execute(tx);
            errdefer result.deinit(self.inner.allocator);
            if (self.failure) |err| return err;
            try db.commit_snapshot(snapshot);
            return result;
        }
    };
}

test "Flare E2E Helicon odd gas floor, FLR transfer, nominal refund, daemon and failed submission" {
    const alloc = std.testing.allocator;
    const sender = common.Address.fromU256(0xa11ce);
    const recipient = common.Address.fromU256(0xb0b);
    const initial: u256 = 100_000_000_000_000_000_000;
    inline for ([_]common.EvmProfile{ .portable, .optimized, .jit_aggressive }) |profile| {
        var db = evm.Database.init(alloc);
        defer db.deinit();
        var acc = evm.Account.zero();
        acc.balance = initial;
        try db.set_account(sender.bytes, acc);
        acc.balance = 0;
        acc.code_hash = try db.set_code("\x60\x01\x5f\x52\x60\x20\x5f\xf3");
        try db.set_account(sys.SUBMISSION.bytes, acc);
        try db.set_account(sys.DAEMON.bytes, acc);
        var host = try FlareHost(.Helicon, profile).init(alloc, &db, .{
            .chain_id = 14,
            .number = 1,
            .timestamp = 1794405600,
            .gas_limit = 15_000_000,
            .coinbase = sys.COINBASE,
            .base_fee = 500_000_000_000,
        });
        defer host.deinit();
        var tx = common.Transaction{
            .sender = sender,
            .to = recipient,
            .gas_limit = 100_001,
            .value = 100,
            .kind = .legacy,
            .fee = .{ .legacy = 501_000_000_000 },
        };
        var first = try host.execute(tx);
        defer first.deinit(alloc);
        try std.testing.expect(first.success);
        try std.testing.expectEqual(50_001, first.gas_used);
        try std.testing.expectEqual(100, (try db.get_account(recipient.bytes)).?.balance);
        tx.to = sys.SUBMISSION;
        tx.value = 0;
        tx.nonce = 1;
        tx.input = "\x6c\x53\x2f\xae";
        var second = try host.execute(tx);
        defer second.deinit(alloc);
        try std.testing.expect(second.success);
        try std.testing.expectEqual(flare.fees.NOMINAL, second.base_fee_paid + second.priority_fee_paid);
        acc.code_hash = try db.set_code("\x5f\x5f\xfd");
        try db.set_account(sys.SUBMISSION.bytes, acc);
        tx.nonce = 2;
        var third = try host.execute(tx);
        defer third.deinit(alloc);
        try std.testing.expect(!third.success);
        const total = 2 * 50_001 * 501_000_000_000 + flare.fees.NOMINAL;
        try std.testing.expectEqual(total, (try db.get_account(sys.BURN.bytes)).?.balance);
        try std.testing.expectEqual(initial - total - 100, (try db.get_account(sender.bytes)).?.balance);
        try std.testing.expectEqual(2, (try db.get_account(sys.DAEMON.bytes)).?.balance);
        try std.testing.expectEqual(0, db.snapshot_depth());
    }
}

const Address = common.Address;
const current = [_]Address{
    Address.fromU256(0x4E07E1F3DB3Dc9BAd56Cc829747cc0148234329F),
    Address.fromU256(0xB264Fad6Fdc65767998f93501945aB8F9108809d),
    Address.fromU256(0x366BeC54195bfD45DBB34b79Ad2dEC4010598947),
    Address.fromU256(0x2665B179d5fCE1118f06e23B5d6E7617c5Ff733A),
    Address.fromU256(0x65cBaFaDD7C914179aabcE9C35f918a4E36AfFf9),
    Address.fromU256(0x7eC6a7C7c4Ef003A75DC6c06352B48B37Ac2191B),
    Address.fromU256(0xEa9bC2F98eFFC6A27E2C31733c1905961826f73B),
    Address.fromU256(0xA4aA75a9B49c7f2B4be62b2999d7103E78D004C7),
    Address.fromU256(0x4DF8436D7578C2d3bc73d33B6644913e131B70FC),
};
const original = [_]Address{
    Address.fromU256(0x0988Cf4828F4e4eD0cE7c07467E70e19095Ee152),
    Address.fromU256(0x6BC7DCa62010D418eB72CCdc58561e00C5868Ef1),
    Address.fromU256(0xE34Bb361536610a9DCcEa5292262e36AfF65c06c),
    Address.fromU256(0x8A3D627D86A81F5D21683F4963565C63DB5e1309),
    Address.fromU256(0x2D3e7e4b19bDc920fd9C57BD3072A31F5a59FeC8),
    Address.fromU256(0x6455dC38fdF739b6fE021b30C7D9672C1c6DEb5c),
    Address.fromU256(0x49893c5Dfc035F4eE4E46faC014f6D4bC80F7f92),
    Address.fromU256(0x08e8b2Af4874e920de27723576A13d66008Af523),
    Address.fromU256(0x5D2f75392DdDa69a2818021dd6a64937904c8352),
};

// Protocol calls retain the transaction's origin, gas price, warm set and transient storage.
const ProtocolResult = struct { success: bool, output: []const u8 };
fn protocolCall(
    host: anytype,
    caller: Address,
    to: Address,
    data: []const u8,
    gas: u64,
) !ProtocolResult {
    var result = try host.runFrameChecked(.{ .call = .{
        .caller = caller,
        .to = to,
        .input = data,
        .gas = gas,
        .value = 0,
    } }, gas);
    defer if (result.trace) |*trace| trace.deinit();
    return .{ .success = result.success, .output = result.output };
}

fn signal(host: anytype, caller: Address, to: Address, input: []const u8) !bool {
    const original_block = host.block;
    var block = original_block;
    block.coinbase = caller;
    host.setBlock(block);
    defer host.setBlock(original_block);
    return (try protocolCall(host, caller, to, input, block.gas_limit)).success;
}

fn finalise(host: anytype, round: [32]u8) !void {
    const voters = if (host.block.timestamp > flare.fees.SUBMISSION_START) current else original;
    var votes: [9]?[32]u8 = @splat(null);
    const request = "\x29\xbe\x4d\xb2".* ++ round;
    for (voters, 0..) |voter, i| {
        const result = try protocolCall(host, voter, sys.STATE_CONNECTOR, &request, 21_000);
        if (result.output.len == 32) votes[i] = result.output[0..32].*;
    }
    for (votes) |vote| {
        const root = vote orelse continue;
        var count: usize = 0;
        for (votes) |other| {
            if (other) |bytes| if (std.mem.eql(u8, &root, &bytes)) {
                count += 1;
            };
        }
        if (count <= voters.len / 2) continue;
        const data = "\xea\xeb\xf6\xd3".* ++ round ++ root;
        if (!try signal(host, Address.fromU256(0xdead1), sys.STATE_CONNECTOR, &data)) {
            evm.log.warn("Flare StateConnector finaliseRound reverted", .{});
        }
        return;
    }
}

fn legacy(host: anytype, tx: common.Transaction, output: []const u8) !void {
    const time = host.block.timestamp;
    const to = tx.to orelse return;
    if (sys.attestation(time, to, tx.input, output)) |round| return finalise(host, round);
    if (tx.input.len < 4) return;
    const method = std.mem.readInt(u32, tx.input[0..4], .big);
    if (time >= 1662681600 and to.eql(Address.fromU256(0x1000000000000000000000000000000000000007)) and
        tx.input.len == 36 and method == 0x1e891c0a and std.mem.readInt(u64, tx.input[28..36], .big) == 3600)
    {
        if (!try signal(host, Address.fromU256(0xdead0), to, tx.input)) evm.log.warn("Flare timelock reverted", .{});
        return;
    }
    if (tx.input.len != 4) return;
    const airdrop = time >= 1668092400 and method == 0x7d1f9946 and
        to.eql(Address.fromU256(0x4AeE563140E36abA778944E2Ca68c3988CAd5730));
    const distribution = time >= 1677682800 and method == 0x5ace4f0d and
        to.eql(Address.fromU256(0x4d1c42F41555Ae35DfC1819bd718f7D9Fb28abdD));
    if (!airdrop and !distribution) return;
    if (!try signal(host, Address.fromU256(if (airdrop) 0xdead2 else 0xdead3), to, tx.input)) return;
    const source = Address.fromU256(0x1000000000000000000000000000000000000000 + @as(u160, if (airdrop) 6 else 4));
    const target = Address.fromU256(0xbe653C54DF337F13Fcb726101388F4a4803049F3);
    var account = (try host.database.get_account(source.bytes)) orelse return;
    if (account.balance == 0) return;
    var dest = (try host.database.get_account(target.bytes)) orelse evm.Account.zero();
    dest.balance = try std.math.add(u256, dest.balance, account.balance);
    account.balance = 0;
    try host.database.set_account(source.bytes, account);
    try host.database.set_account(target.bytes, dest);
}

test "Flare E2E pre-Durango StateConnector majority signal and no Helicon padding" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const sender = Address.fromU256(0xa11ce);
    var account = evm.Account.zero();
    account.balance = 1_000_000_000_000_000_000;
    try db.set_account(sender.bytes, account);
    account.balance = 0;
    // Record COINBASE and return a unanimous, non-zero word for all nine votes.
    account.code_hash = try db.set_code("\x41\x60\x00\x55\x60\x01\x60\x00\x52\x60\x20\x60\x00\xf3");
    try db.set_account(sys.STATE_CONNECTOR.bytes, account);
    var host = try FlareHost(.Cortina, .portable).init(alloc, &db, .{
        .chain_id = 14,
        .number = 100,
        .timestamp = 1754395199,
        .gas_limit = 15_000_000,
        .coinbase = sys.COINBASE,
        .base_fee = 25_000_000_000,
    });
    defer host.deinit();
    var receipt = try host.execute(.{
        .sender = sender,
        .to = sys.STATE_CONNECTOR,
        .gas_limit = 200_000,
        .input = &("\xcf\xd1\xfd\xad".* ++ @as([32]u8, @splat(0))),
        .kind = .legacy,
        .fee = .{ .legacy = 25_000_000_000 },
    });
    defer receipt.deinit(alloc);
    try std.testing.expect(receipt.success);
    try std.testing.expect(receipt.gas_used < 100_000);
    try std.testing.expectEqual(0xdead1, try db.get_storage(sys.STATE_CONNECTOR.bytes, 0));
    try std.testing.expect(sys.COINBASE.eql(host.inner.block.coinbase));
}

test "Flare E2E Warp ID, gateway height, missing state rollback and blob rejection" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const sender = Address.fromU256(0xa11ce);
    var account = evm.Account.zero();
    account.balance = 1_000_000_000_000_000_000;
    try db.set_account(sender.bytes, account);
    var host = try FlareHost(.Helicon, .portable).init(alloc, &db, .{
        .chain_id = 14,
        .number = 100,
        .timestamp = 1794405600,
        .gas_limit = 20_000_000,
        .coinbase = sys.COINBASE,
        .base_fee = 500_000_000_000,
    });
    defer host.deinit();
    var tx = common.Transaction{
        .sender = sender,
        .to = pre.GATEWAY,
        .gas_limit = 40_000,
        .input = &pre.height_selector,
        .kind = .legacy,
        .fee = .{ .legacy = 500_000_000_000 },
    };
    try std.testing.expectError(error.MissingChainState, host.execute(tx));
    try std.testing.expectEqual(0, (try db.get_account(sender.bytes)).?.nonce);
    host.p_chain_height = 123;
    var result = try host.execute(tx);
    defer result.deinit(alloc);
    try std.testing.expectEqual(32, result.output.len);
    try std.testing.expectEqual(123, std.mem.readInt(u256, result.output[0..32], .big));
    tx.to = pre.WARP;
    tx.input = &warp.get_id;
    tx.nonce = 1;
    var id = try host.execute(tx);
    defer id.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &pre.BLOCKCHAIN_ID, id.output);
    tx.kind = .eip4844;
    try std.testing.expectError(error.TxTypeNotSupported, host.execute(tx));
    try std.testing.expectEqual(0, db.snapshot_depth());
}

test "Flare E2E SSTORE cannot overwrite the imported asset partition" {
    const alloc = std.testing.allocator;
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const sender = Address.fromU256(0xa11ce);
    const target = Address.fromU256(0xc0de);
    var account = evm.Account.zero();
    account.balance = 1_000_000_000_000_000_000;
    try db.set_account(sender.bytes, account);
    account.balance = 0;
    account.code_hash = try db.set_code("\x60\x42\x60\x01\x60\xf8\x1b\x55\x00");
    try db.set_account(target.bytes, account);
    try db.set_storage(target.bytes, evm.Database.asset_bit, 7);
    var host = try FlareHost(.Helicon, .portable).init(alloc, &db, .{
        .chain_id = 14,
        .number = 100,
        .timestamp = 1794405600,
        .gas_limit = 20_000_000,
        .coinbase = sys.COINBASE,
        .base_fee = 500_000_000_000,
    });
    defer host.deinit();
    var result = try host.execute(.{
        .sender = sender,
        .to = target,
        .gas_limit = 100_000,
        .kind = .legacy,
        .fee = .{ .legacy = 500_000_000_000 },
    });
    defer result.deinit(alloc);
    try std.testing.expect(result.success);
    try std.testing.expectEqual(66, try db.get_storage(target.bytes, 0));
    try std.testing.expectEqual(7, try db.get_storage(target.bytes, evm.Database.asset_bit));
}

test "Flare E2E opcode 0x44 returns the header difficulty before and after Durango" {
    const alloc = std.testing.allocator;
    const sender = Address.fromU256(0xa11ce);
    const target = Address.fromU256(0xc0de);
    // DIFFICULTY; MSTORE(0); RETURN(0, 32)
    const code = [_]u8{ 0x44, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    inline for ([_]flare.Fork{ .Cortina, .Helicon }, [_]u64{ 1754395199, 1794405600 }) |fork, time| {
        var db = evm.Database.init(alloc);
        defer db.deinit();
        var account = evm.Account.zero();
        account.balance = 1_000_000_000_000_000_000;
        try db.set_account(sender.bytes, account);
        account.balance = 0;
        account.code_hash = try db.set_code(&code);
        try db.set_account(target.bytes, account);
        var host = try FlareHost(fork, .portable).init(alloc, &db, .{
            .chain_id = 14,
            .number = 100,
            .timestamp = time,
            .gas_limit = 15_000_000,
            .coinbase = sys.COINBASE,
            .base_fee = 500_000_000_000,
            .difficulty = 1,
        });
        defer host.deinit();
        var receipt = try host.execute(.{
            .sender = sender,
            .to = target,
            .gas_limit = 100_000,
            .kind = .legacy,
            .fee = .{ .legacy = 500_000_000_000 },
        });
        defer receipt.deinit(alloc);
        try std.testing.expect(receipt.success);
        try std.testing.expectEqual(1, std.mem.readInt(u256, receipt.output[0..32], .big));
    }
}
