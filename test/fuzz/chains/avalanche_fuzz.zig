//! Exercise arbitrary fee states, timestamps, Warp calldata and real EVM settlement.
const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const ava = chains.avalanche;
const warp = ava.precompiles;
const fuzz = @import("../fuzz_alloc.zig");

pub fn fuzzAvalanche(_: void, input: []const u8) anyerror!void {
    var buf: [48]u8 = @splat(0);
    const n = @min(input.len, buf.len);
    @memcpy(buf[0..n], input[0..n]);
    var state = try ava.acp176.State.parse(&buf);
    const elapsed = std.mem.readInt(u64, buf[24..32], .big);
    const used = std.mem.readInt(u64, buf[32..40], .big);
    const desired = std.mem.readInt(u64, buf[40..48], .big);
    for (std.enums.values(ava.Network)) |net| {
        const t = used % 2_000_000_000;
        if (!net.forkAt(t +| elapsed).active(net.forkAt(t))) return error.ForkRegression;
    }
    const before = state.gasPrice();
    if (buf[0] & 1 == 0) state.advanceSeconds(elapsed) else state.advanceMilliseconds(elapsed);
    if (state.gasPrice() > before or state.capacity > state.maxCapacity()) return error.Advance;
    const old = state;
    if (state.consume(used, buf[1])) {
        if (state.gasPrice() < old.gasPrice() or old.capacity - state.capacity != used + buf[1]) return error.Consume;
    } else |err| {
        if (err != error.InsufficientCapacity or !std.meta.eql(old, state)) return error.NonAtomic;
    }
    state.updateTargetExcess(desired);
    if (state.capacity > state.maxCapacity() or state.target_excess > old.target_excess +| 32768 or
        old.target_excess > state.target_excess +| 32768) return error.Vote;
    if (!std.meta.eql(state, try ava.acp176.State.parse(&state.bytes()))) return error.Encoding;
    if (warp.Predicate.parse(input, true)) |pred| {
        if (pred.chunks * 32 != input.len) return error.PredicateLength;
    } else |err| if (err != error.InvalidPredicate) return err;
    if (warp.decode(input)) |method| {
        if (method == .send and method.send.len > input.len) return error.Length;
    } else |err| if (err != error.InvalidAbi) return err;
    if (buf[0] % 16 == 0) try differential(input, buf[1]);
}

fn differential(input: []const u8, seed: u8) !void {
    const alloc = fuzz.get();
    const sender = chains.host_common.Address.fromU256(0xa11ce);
    const data: []const u8 = switch (seed % 3) {
        0 => &warp.get_id,
        1 => input,
        else => &(warp.get_hash ++ @as([32]u8, @splat(0))),
    };
    const price: u64 = 1 + @as(u64, seed);
    var baseline: ?u64 = null;
    inline for ([_]chains.EvmProfile{ .portable, .optimized, .jit_aggressive }) |profile| {
        var db = evm.Database.init(alloc);
        defer db.deinit();
        var account = evm.Account.zero();
        account.balance = 1_000_000_000;
        try db.set_account(sender.bytes, account);
        var host = try chains.AvalancheHost(.mainnet, .Granite, profile).init(alloc, &db, .{
            .number = 70_000_000,
            .timestamp = 1763568000,
            .chain_id = 43114,
            .coinbase = ava.BLACKHOLE,
            .gas_limit = 15_000_000,
            .base_fee = price,
        });
        defer host.deinit();
        var res = try host.execute(.{
            .sender = sender,
            .to = warp.WARP,
            .input = data,
            .gas_limit = 200000,
            .fee = .{ .dynamic = .{ .max_fee_per_gas = price + 10, .max_priority_fee_per_gas = 7 } },
        });
        defer res.deinit(alloc);
        const burned = (try db.get_account(ava.BLACKHOLE.bytes)) orelse return error.MissingBurn;
        if (burned.balance != res.gas_used * (price + 7) or
            burned.balance + (try db.get_account(sender.bytes)).?.balance != account.balance) return error.Conservation;
        if (db.snapshot_depth() != 0) return error.SnapshotLeak;
        if (baseline) |gas| if (gas != res.gas_used) return error.Parity;
        baseline = res.gas_used;
        if (seed % 3 == 0 and !std.mem.eql(u8, res.output, &warp.blockchainId(.mainnet))) return error.Id;
    }
}

test "fuzz Avalanche ACP-176, Warp, AVAX conservation and profile parity" {
    try std.testing.fuzz({}, fuzz.bytes(fuzzAvalanche), .{ .corpus = &.{
        "", "\x00\x01", "\x00\x02", &@as([48]u8, @splat(255)), &warp.get_id, &warp.send_message,
    } });
}
