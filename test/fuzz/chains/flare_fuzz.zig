//! Flare fork, gas, fee and EVM differential properties.
const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const fuzz_alloc = @import("../fuzz_alloc.zig");
const flare = chains.flare;
const sys = flare.system_contracts;
const pricing = flare.eip1559;
const expect = std.testing.expect;
const Address = @import("voltaire").Address;
fn readIntAt(comptime T: type, input: []const u8, offset: usize) T {
    const size = @sizeOf(T);
    var buf: [size]u8 = @splat(0);
    if (offset < input.len) {
        const avail = @min(size, input.len - offset);
        @memcpy(buf[0..avail], input[offset .. offset + avail]);
    }
    return std.mem.readInt(T, &buf, .big);
}

pub fn fuzzFlareSchedule(_: void, input: []const u8) anyerror!void {
    const time = readIntAt(u32, input, 0);
    inline for (std.enums.values(flare.Network)) |net| {
        const fork = net.forkAt(time);
        for (std.enums.values(flare.Fork)) |candidate| {
            try expect(fork.active(candidate) == (time >= net.activation(candidate)));
        }
    }
}

pub fn fuzzFlarePrice(_: void, input: []const u8) anyerror!void {
    const excess = readIntAt(u64, input, 0);
    const state = pricing.State{ .excess = excess, .target_excess = readIntAt(u64, input, 8) };
    const exp = readIntAt(u64, input, 16);
    const price = try pricing.price(.Helicon, state, exp);
    try expect(price >= pricing.minimum(exp));
    try expect(price >= try pricing.price(.Fortuna, state, 0));
    const window = pricing.roll(@splat(0), excess, exp, 0);
    const base = readIntAt(u256, input, 8) | 25_000_000_000;
    const child = pricing.windowPrice(base, window, 0);
    if (window[9] > 15_000_000) try expect(child >= base) else try expect(child <= base);
}

pub fn fuzzFlareFees(_: void, input: []const u8) anyerror!void {
    const limit = readIntAt(u64, input, 0);
    const used = @min(limit, readIntAt(u64, input, 8));
    const base = readIntAt(u128, input, 16);
    const price = @as(u256, base) + readIntAt(u64, input, 32);
    const priority = readIntAt(u8, input, 0) % 2 == 0;
    const paid = try flare.fees.settle(limit, used, base, price, priority);
    try expect(paid.base + paid.tip + paid.refund == price * limit);
    try expect(paid.base + paid.tip == if (priority) @min(price * used, flare.fees.NOMINAL) else price * used);
}

const Digest = struct { success: bool, gas: u64, burn: u256, slot: u256 };
fn run(comptime profile: chains.EvmProfile, input: []const u8) !Digest {
    const alloc = fuzz_alloc.get();
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const sender = Address.fromU256(0xa11ce);
    const initial: u256 = 1_000_000_000_000_000_000_000;
    var account = evm.Account.zero();
    account.balance = initial;
    try db.set_account(sender.bytes, account);
    account.balance = 0;
    const flags = readIntAt(u8, input, 0);
    const code = if (flags & 1 == 0) "\x60\x04\x35\x80\x5f\x55\x5f\x52\x60\x20\x5f\xf3" else "\x5f\x5f\xfd";
    account.code_hash = try db.set_code(code);
    try db.set_account(sys.SUBMISSION.bytes, account);
    var host = try chains.FlareHost(.Helicon, profile).init(alloc, &db, .{
        .chain_id = 14,
        .number = 123,
        .timestamp = 1794405600,
        .gas_limit = 15_000_000,
        .base_fee = 500_000_000_000,
        .coinbase = sys.COINBASE,
    });
    defer host.deinit();
    var data: [36]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], if (flags & 2 == 0) 0x6c532fae else 0, .big);
    const value = readIntAt(u256, input, 1);
    std.mem.writeInt(u256, data[4..36], value, .big);
    const limit = 50_000 + @as(u64, readIntAt(u32, input, 1)) % 3_100_000;
    var receipt = try host.execute(.{ .sender = sender, .to = sys.SUBMISSION, .input = &data, .gas_limit = limit, .kind = .legacy, .fee = .{ .legacy = 501_000_000_000 } });
    defer receipt.deinit(alloc);
    const burn = (try db.get_account(sys.BURN.bytes)).?.balance;
    const slot = try db.get_storage(sys.SUBMISSION.bytes, 0);
    try expect(db.snapshot_depth() == 0);
    try expect(burn + (try db.get_account(sender.bytes)).?.balance == initial);
    try expect(receipt.success == (flags & 1 == 0));
    try expect(slot == if (receipt.success) value else 0);
    const nominal = flags & 3 == 0 and value != 0 and limit <= 3_000_000;
    try expect(burn == if (nominal) flare.fees.NOMINAL else @as(u256, receipt.gas_used) * 501_000_000_000);
    return .{ .success = receipt.success, .gas = receipt.gas_used, .burn = burn, .slot = slot };
}
pub fn fuzzFlareHost(_: void, input: []const u8) anyerror!void {
    const baseline = try run(.portable, input);
    inline for ([_]chains.EvmProfile{ .optimized, .jit_aggressive }) |profile| {
        try std.testing.expectEqualDeep(baseline, try run(profile, input));
    }
}
test "fuzz Flare Schedule" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzFlareSchedule), .{ .corpus = &.{ "", "\x00\x01", "\xff\xff\xff\xff", "\x02\x80" } });
}
test "fuzz Flare Price" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzFlarePrice), .{ .corpus = &.{ "", "\x00\x01", "\xff\xff\xff\xff", "\x02\x80" } });
}
test "fuzz Flare Fees" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzFlareFees), .{ .corpus = &.{ "", "\x00\x01", "\xff\xff\xff\xff", "\x02\x80" } });
}
test "fuzz Flare Host" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzFlareHost), .{ .corpus = &.{ "", "\x00\x01", "\xff\xff\xff\xff", "\x02\x80" } });
}
