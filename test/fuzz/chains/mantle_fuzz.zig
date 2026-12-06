const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const m = chains.mantle;
const Address = chains.host_common.Address;
const fuzz_alloc = @import("../fuzz_alloc.zig");

fn word(data: []const u8, offset: usize) u64 {
    var bytes: [8]u8 = @splat(0);
    if (offset < data.len) {
        const len = @min(bytes.len, data.len - offset);
        @memcpy(bytes[0..len], data[offset..][0..len]);
    }
    return std.mem.readInt(u64, &bytes, .little);
}

pub fn schedule(_: void, data: []const u8) !void {
    const net: m.hardforks.Network = if (word(data, 0) & 1 == 0) .mainnet else .sepolia;
    const s = net.schedule();
    const forks = [_]m.hardforks.Fork{ .base_fee, .everest, .skadi, .limb, .arsia };
    const times = [_]u64{ @max(s.genesis, s.base_fee), s.everest, s.skadi, s.limb, s.arsia };
    const index = word(data, 8) % times.len;
    const delta = word(data, 16) % (7 * 86400);
    const time = if (word(data, 0) & 2 == 0) times[index] + delta else times[index] - delta;
    if (time < s.genesis) return std.testing.expectError(error.BeforeBedrock, s.at(time));
    const fork = try s.at(time);
    if (time < times[index]) {
        try std.testing.expect(@backingInt(fork) < @backingInt(forks[index]));
    } else {
        try std.testing.expectEqual(forks[index], fork);
    }
    try std.testing.expect(@backingInt(try s.at(time +| word(data, 24))) >= @backingInt(fork));
}

pub fn dataFee(_: void, data: []const u8) !void {
    const ratio = word(data, 0);
    const base = word(data, 8);
    const scalar = word(data, 16);
    const p = m.fees.Prices{ .base = base, .ratio = ratio, .scalar = scalar, .overhead = 188 };
    const raw = if (data.len == 0) &[_]u8{0} else data;
    const zeros = std.mem.count(u8, raw, &.{0});
    const gas = @as(u256, raw.len - zeros) * 16 + @as(u256, zeros) * 4 + 188;
    const expected = if (raw[0] == 0x7e) 0 else gas * base * ratio * scalar / 1_000_000;
    try std.testing.expectEqual(expected, try p.dataFee(.limb, raw));
    try std.testing.expectEqual(expected, try p.dataFee(.arsia, raw));
    // Up to 64 input bytes always fit below the 100-byte Fjord minimum.
    const small = raw[0..@min(raw.len, 64)];
    const fjord = m.fees.Prices{
        .base = base,
        .ratio = ratio,
        .base_scalar = @truncate(scalar),
        .blob_scalar = @truncate(scalar >> 32),
        .blob = 1 + @as(u256, word(data, 24)),
    };
    const eth = (fjord.base * fjord.base_scalar * 16 + fjord.blob * fjord.blob_scalar) * 100 / 1_000_000;
    try std.testing.expectEqual(if (small[0] == 0x7e) 0 else eth * ratio, try fjord.dataFee(.arsia, small));
}

pub fn legacyGas(_: void, data: []const u8) !void {
    const ratio = 1 + word(data, 0) % 4000;
    const extra = word(data, 8) % 1_000_000;
    const gas = m.fees.LegacyGas{ .ratio = ratio, .l1 = extra };
    const limit = 21_000 * ratio + extra + word(data, 16) % 1_000_000;
    const left = try gas.budget(limit, 21_000, 0);
    const used = gas.used(.limb, limit, left, 0, 0);
    try std.testing.expectEqual(limit, used + left * ratio);
    try std.testing.expect(used >= 21_000 * ratio + extra);
}

const Digest = struct {
    success: bool,
    gas: u64,
    sender: u256,
    l1: u256,
    operator: u256,
    collector: u256,
    author: u256,
    target: u256,
    storage: u256,
};

fn run(comptime profile: chains.EvmProfile, data: []const u8) !Digest {
    const alloc = fuzz_alloc.get();
    var db = evm.Database.init(alloc);
    defer db.deinit();
    const seed = word(data, 0);
    const sender = Address.fromU256(0xa11ce);
    const target = Address.fromU256(0xc0de);
    const author = Address.fromU256(0xbeef);
    const initial = std.math.maxInt(u128);
    try db.set_balance(sender.bytes, initial);
    var account = evm.Account.zero();
    const revert = seed & 1 == 1;
    const store = [_]u8{ 0x5f, 0x35, 0x5f, 0x55 };
    account.code_hash = try db.set_code(if (revert) &(store ++ .{ 0x5f, 0x5f, 0xfd }) else &(store ++ .{0}));
    try db.set_account(target.bytes, account);
    const basefee = 1 + word(data, 8) % 50_000_000;
    const tip = word(data, 16) % 1000;
    const ratio = 1 + seed % 4000;
    try db.set_storage(m.system_contracts.ORACLE.bytes, 0, ratio);
    try db.set_storage(m.system_contracts.L1_BLOCK.bytes, 1, basefee);
    try db.set_storage(m.system_contracts.L1_BLOCK.bytes, 3, @as(u256, 100) << 96);
    try db.set_storage(m.system_contracts.L1_BLOCK.bytes, 8, @as(u256, 1) << 64 | 5);
    var host = try chains.MantleHost(.mainnet, .arsia, profile).init(alloc, &db, .{
        .chain_id = 5000,
        .number = 100_000_000,
        .timestamp = m.hardforks.MAINNET.arsia + 2,
        .gas_limit = 17_000_000,
        .base_fee = basefee,
        .coinbase = author,
    });
    defer host.deinit();
    const value = word(data, 24);
    const input = data[0..@min(32, data.len)];
    var raw: [33]u8 = undefined;
    raw[0] = 2;
    @memcpy(raw[1..][0..input.len], input);
    var receipt = try host.execute(.{
        .kind = .eip1559,
        .sender = sender,
        .to = target,
        .gas_limit = 100_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = basefee + tip, .max_priority_fee_per_gas = tip } },
        .value = value,
        .input = input,
    }, raw[0 .. input.len + 1]);
    defer receipt.deinit(alloc);
    const result = Digest{
        .success = receipt.success,
        .gas = receipt.gas_used,
        .sender = try db.get_balance(sender.bytes),
        .collector = try db.get_balance(m.MAINNET_SPEC.base_fee_sink.collector.bytes),
        .author = try db.get_balance(author.bytes),
        .target = try db.get_balance(target.bytes),
        .l1 = try db.get_balance(m.system_contracts.L1.bytes),
        .operator = try db.get_balance(m.system_contracts.OPERATOR.bytes),
        .storage = try db.get_storage(target.bytes, 0),
    };
    try std.testing.expectEqual(!revert, receipt.success);
    try std.testing.expectEqual(if (revert) 0 else value, result.target);
    var stored: [32]u8 = @splat(0);
    if (!revert) @memcpy(stored[0..input.len], input);
    try std.testing.expectEqual(std.mem.readInt(u256, &stored, .big), result.storage);
    try std.testing.expectEqual(@as(u256, basefee) * 16 * 100 * 100 / 1_000_000 * ratio, result.l1);
    try std.testing.expectEqual(@as(u256, result.gas) * 100 + 5, result.operator);
    try std.testing.expectEqual(@as(u256, result.gas) * basefee, result.collector);
    try std.testing.expectEqual(@as(u256, result.gas) * tip, result.author);
    try std.testing.expectEqual(initial, result.sender + result.collector + result.author + result.target + result.l1 + result.operator);
    try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    return result;
}

pub fn differential(_: void, data: []const u8) !void {
    const reference = try run(.portable, data);
    inline for (.{ .optimized, .jit_aggressive }) |profile| {
        try std.testing.expectEqual(reference, try run(profile, data));
    }
}

test "fuzz Mantle schedule" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(schedule), .{ .corpus = &.{ "", "\x01", "Mantle" } });
}

test "fuzz Mantle dataFee" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(dataFee), .{ .corpus = &.{ "", "\x01", "Mantle" } });
}

test "fuzz Mantle legacyGas" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(legacyGas), .{ .corpus = &.{ "", "\x01", "Mantle" } });
}

test "fuzz Mantle differential" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(differential), .{ .corpus = &.{ "", "\x01", "Mantle" } });
}
