//! Tables: load, lookup, growth, collisions and dump.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const types = gpu.types;
const State = gpu.state.State;

fn address(n: u64) types.Address {
    var out: types.Address = @splat(0);
    std.mem.writeInt(u64, out[0..8], n *% 0x9e3779b97f4a7c15, .big);
    std.mem.writeInt(u64, out[12..20], n, .big);
    return out;
}

/// Random accounts in random order; every seventh one is empty, every fifth slot is zero.
fn world(arena: std.mem.Allocator, random: std.Random, count: u32) ![]types.Account {
    const accounts = try arena.alloc(types.Account, count);
    const codes = [_][]const u8{ "", "\x60\x00", "\x5b\x60\x5b\x5b", "", "" };
    for (accounts, 0..) |*account, i| {
        const storage = try arena.alloc(types.Slot, random.uintLessThan(u32, 6));
        for (storage, 0..) |*slot, k| {
            slot.* = .{ .key = random.int(u256) *% 8 +% k, .value = if (k == 4) 0 else random.int(u256) };
        }
        account.* = .{
            .address = address(i + 1),
            .nonce = random.uintLessThan(u64, 3),
            .balance = random.int(u256) >> random.int(u8),
            .code = codes[random.uintLessThan(usize, codes.len)],
            .storage = storage,
        };
        if (i % 7 == 0) account.* = .{ .address = address(i + 1) };
    }
    random.shuffle(types.Account, accounts);
    return accounts;
}

fn less(_: void, a: types.Account, b: types.Account) bool {
    return std.mem.order(u8, &a.address, &b.address) == .lt;
}

fn slotLess(_: void, a: types.Slot, b: types.Slot) bool {
    return a.key < b.key;
}

/// What a dump of `accounts` has to look like.
fn canonical(arena: std.mem.Allocator, accounts: []const types.Account) ![]types.Account {
    var out: std.ArrayList(types.Account) = .empty;
    for (accounts) |account| {
        var slots: std.ArrayList(types.Slot) = .empty;
        for (account.storage) |slot| if (slot.value != 0) try slots.append(arena, slot);
        std.sort.pdq(types.Slot, slots.items, {}, slotLess);
        var copy = account;
        copy.storage = slots.items;
        if (copy.nonce == 0 and copy.balance == 0 and copy.code.len == 0 and slots.items.len == 0) continue;
        try out.append(arena, copy);
    }
    std.sort.pdq(types.Account, out.items, {}, less);
    return out.items;
}

test "a dump returns what was loaded, sorted and without empty entries" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var state = try State.init(std.testing.allocator, dev, .{ .accounts = 16, .slots = 16, .code_bytes = 4096 });
    defer state.deinit();
    var prng = std.Random.DefaultPrng.init(0x57a7e);
    for ([_]u32{ 0, 1, 10, 3000, 100 }) |count| {
        const accounts = try world(arena.allocator(), prng.random(), count);
        try state.load(accounts);
        const want = try canonical(arena.allocator(), accounts);
        try std.testing.expectEqualDeep(@as([]const types.Account, want), try state.dump(arena.allocator()));
        for (accounts) |account| {
            const rec = state.findAccount(.from(account.address)).?;
            try std.testing.expectEqual(account.balance, rec.balance.int());
            for (account.storage) |slot| {
                const found = state.findSlot(.from(account.address), .from(slot.key));
                try std.testing.expectEqual(slot.value, if (found) |s| s.value.int() else 0);
            }
        }
        try std.testing.expect(state.findAccount(.from(address(count + 1))) == null);
        try state.compact();
        try std.testing.expectEqualDeep(@as([]const types.Account, want), try state.dump(arena.allocator()));
    }
}

test "accounts with equal code share one record and codes keep their padding" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var state = try State.init(std.testing.allocator, dev, .{});
    defer state.deinit();
    var big: [20000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(&big);
    var delegate: [23]u8 = @splat(9);
    delegate[0..3].* = .{ 0xef, 0x01, 0x00 };
    try state.load(&.{
        .{ .address = address(1), .code = &big },
        .{ .address = address(2), .code = &delegate, .nonce = 1 },
        .{ .address = address(3), .code = &big },
        .{ .address = address(4), .storage = &.{.{ .key = 1, .value = 2 }} },
        .{ .address = address(5), .storage = &.{.{ .key = 1, .value = 2 }}, .nonce = 1 },
    });
    const one = state.findAccount(.from(address(1))).?.code;
    try std.testing.expectEqual(one, state.findAccount(.from(address(3))).?.code);
    try std.testing.expectEqual(@as(u32, 3), state.code.used.codes);
    const rec = state.code.record(one);
    try std.testing.expectEqualSlices(u8, &big, state.code.read(one));
    for (state.code.bytes.ptr[rec.off + rec.len ..][0..36]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    try std.testing.expectEqual(gpu.state.codes.hash(&big), rec.hash);
    try std.testing.expectEqual(@as(u32, 0), rec.flags);
    const designator = state.code.record(state.findAccount(.from(address(2))).?.code);
    try std.testing.expectEqual(abi.code_delegation, designator.flags);
    try std.testing.expectEqual(abi.acct_storage, state.findAccount(.from(address(4))).?.code);
    try std.testing.expectEqual(@as(u32, 0), state.findAccount(.from(address(5))).?.code);
}

test "duplicates in the input are errors" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var state = try State.init(std.testing.allocator, dev, .{});
    defer state.deinit();
    try std.testing.expectError(error.Duplicate, state.load(&.{
        .{ .address = address(1), .nonce = 1 }, .{ .address = address(1), .nonce = 2 },
    }));
    const twice = [_]types.Slot{ .{ .key = 5, .value = 1 }, .{ .key = 5, .value = 2 } };
    try std.testing.expectError(error.Duplicate, state.load(&.{.{ .address = address(1), .storage = &twice }}));
}

/// Addresses whose probe sequence starts at the same place for `seed`.
fn colliding(seed: u32, mask: u32, out: []types.Address) void {
    var n: u64 = 1;
    for (out) |*slot| {
        while (abi.hashAddr(seed, .from(address(n))) & mask != 5) n += 1;
        slot.* = address(n);
        n += 1;
    }
}

test "a cluster longer than the probe limit gets another seed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    const seed: u32 = 0xc0111de;
    var state = try State.init(std.testing.allocator, dev, .{ .accounts = 512, .slots = 16, .seed = seed });
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 1023), state.accts.mask);
    var bad: [300]types.Address = undefined;
    colliding(seed, 1023, &bad);
    const accounts = try arena.allocator().alloc(types.Account, bad.len);
    for (accounts, bad, 0..) |*account, addr, i| account.* = .{ .address = addr, .balance = i + 1 };
    try state.load(accounts[0..200]);
    try std.testing.expectEqual(seed, state.seed);
    try state.load(accounts);
    try std.testing.expect(state.seed != seed);
    for (accounts) |account| {
        try std.testing.expectEqual(account.balance, state.findAccount(.from(account.address)).?.balance.int());
    }
}

test "credits create accounts and refuse to overflow" {
    var dev = try gpu.device.Device.init(std.testing.allocator);
    defer dev.deinit();
    var state = try State.init(std.testing.allocator, dev, .{});
    defer state.deinit();
    try state.load(&.{});
    try state.credit(.from(address(1)), 0);
    try std.testing.expect(state.findAccount(.from(address(1))) == null);
    try state.credit(.from(address(1)), std.math.maxInt(u256) - 1);
    try state.credit(.from(address(1)), 1);
    try std.testing.expectError(error.BalanceOverflow, state.credit(.from(address(1)), 1));
}
