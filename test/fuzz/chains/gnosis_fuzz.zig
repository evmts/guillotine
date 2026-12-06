const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const gnosis = chains.gnosis;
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
    const seed = word(data, 0);
    const net: gnosis.Network = if (seed & 1 == 0) .mainnet else .chiado;
    const activation = net.schedule();
    const block = if (seed & 2 == 0) activation.merge else word(data, 8);
    const times = [_]u64{ activation.shanghai, activation.cancun, activation.prague, activation.osaka };
    const ts = times[(seed >> 2) % times.len] -| (seed >> 8) % 4;
    if (block < activation.london) {
        try std.testing.expectError(error.PreLondonBlock, activation.forkAt(block, ts));
        return;
    }
    const before = try activation.forkAt(block, ts);
    const after = try activation.forkAt(block +| word(data, 16), ts +| word(data, 24));
    try std.testing.expect(after.isAtLeast(before));
    const rules = chains.evm_profiles.buildEvmConfig(gnosis.MAINNET_SPEC, .optimized).eips;
    const excess = word(data, 8) % 30_000_000;
    try std.testing.expect(rules.blob_gas_price(excess) >= 1_000_000_000);
    try std.testing.expect(rules.blob_gas_price(excess + 1) >= rules.blob_gas_price(excess));
}

const Digest = struct {
    success: bool,
    gas: u64,
    sender: u256,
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
    var host = try chains.GnosisHost(.mainnet, .OSAKA, profile).init(alloc, &db, .{
        .chain_id = 100,
        .number = 45_000_000,
        .timestamp = gnosis.MAINNET.osaka,
        .gas_limit = 17_000_000,
        .base_fee = basefee,
        .coinbase = author,
        .excess_blob_gas = seed % 1_112_826,
    });
    defer host.deinit();
    const blob = seed & 2 == 2;
    const hash = [1]u8{1} ++ @as([31]u8, @splat(0x99));
    const value = word(data, 24);
    const input = data[0..@min(32, data.len)];
    var receipt = try host.execute(.{
        .kind = if (blob) .eip4844 else .eip1559,
        .sender = sender,
        .to = target,
        .gas_limit = 100_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = basefee + tip, .max_priority_fee_per_gas = tip } },
        .blob_hashes = if (blob) &.{hash} else &.{},
        .max_fee_per_blob_gas = if (blob) 4_000_000_000 else null,
        .value = value,
        .input = input,
    });
    defer receipt.deinit(alloc);
    const result = Digest{ .success = receipt.success, .gas = receipt.gas_used, .sender = try db.get_balance(sender.bytes), .collector = try db.get_balance(gnosis.MAINNET_SPEC.base_fee_sink.collector.bytes), .author = try db.get_balance(author.bytes), .target = try db.get_balance(target.bytes), .storage = try db.get_storage(target.bytes, 0) };
    try std.testing.expectEqual(!revert, receipt.success);
    try std.testing.expectEqual(if (revert) 0 else value, result.target);
    var stored: [32]u8 = @splat(0);
    if (!revert) @memcpy(stored[0..input.len], input);
    try std.testing.expectEqual(std.mem.readInt(u256, &stored, .big), result.storage);
    const blob_fee = if (blob) host.inner.block.blob_base_fee * 131_072 else 0;
    try std.testing.expectEqual(@as(u256, result.gas) * basefee + blob_fee, result.collector);
    try std.testing.expectEqual(@as(u256, result.gas) * tip, result.author);
    try std.testing.expectEqual(initial, result.sender + result.collector + result.author + result.target);
    try std.testing.expectEqual(@as(usize, 0), db.snapshot_depth());
    return result;
}

pub fn differential(_: void, data: []const u8) !void {
    const reference = try run(.portable, data);
    inline for (.{ .optimized, .jit_aggressive }) |profile| {
        try std.testing.expectEqual(reference, try run(profile, data));
    }
}

test "Gnosis fork and blob schedule fuzz" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(schedule), .{ .corpus = &.{ "", "Gnosis" } });
}

test "Gnosis collector, blob fees and revert parity" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(differential), .{ .corpus = &.{ "", "\x01", "\x02", "\x03" } });
}
