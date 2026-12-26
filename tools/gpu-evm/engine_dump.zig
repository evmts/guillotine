//! Reads the whole state back in a canonical order.
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const state = @import("state.zig");

/// Sort key of a record: the address as a number, then the storage key.
const Key = struct { addr: u160, id: u32 };

fn number(addr: abi.Addr) u160 {
    return @bitCast(addr.w);
}

fn accountLess(_: void, a: Key, b: Key) bool {
    return a.addr < b.addr;
}

fn slotLess(records: []const abi.SlotRec, a: Key, b: Key) bool {
    if (a.addr != b.addr) return a.addr < b.addr;
    return records[a.id].key.int() < records[b.id].key.int();
}

fn accountKeys(allocator: std.mem.Allocator, records: []const abi.AccountRec) ![]Key {
    const keys = try allocator.alloc(Key, records.len);
    for (keys, records, 0..) |*key, rec, id| key.* = .{ .addr = number(rec.addr), .id = @intCast(id) };
    std.sort.pdq(Key, keys, {}, accountLess);
    return keys;
}

/// Keys of the slots that are not zero.
fn slotKeys(allocator: std.mem.Allocator, records: []const abi.SlotRec) ![]Key {
    var keys: std.ArrayList(Key) = .empty;
    errdefer keys.deinit(allocator);
    for (records, 0..) |rec, id| {
        if (rec.value.int() == 0) continue;
        try keys.append(allocator, .{ .addr = number(rec.addr), .id = @intCast(id) });
    }
    std.sort.pdq(Key, keys.items, records, slotLess);
    return keys.toOwnedSlice(allocator);
}

fn empty(account: types.Account) bool {
    return account.nonce == 0 and account.balance == 0 and account.code.len == 0 and account.storage.len == 0;
}

/// Accounts sorted by address, storage sorted by key. Accounts that share code share its copy.
pub fn dump(world: *const state.State, allocator: std.mem.Allocator) ![]types.Account {
    const scratch = std.heap.smp_allocator;
    const accts = world.accts.list();
    const records = world.slots.list();
    const order = try accountKeys(scratch, accts);
    defer scratch.free(order);
    const sorted = try slotKeys(scratch, records);
    defer scratch.free(sorted);
    const codes = try scratch.alloc(?[]const u8, world.code.used.codes);
    defer scratch.free(codes);
    @memset(codes, null);

    const slots = try allocator.alloc(types.Slot, sorted.len);
    for (slots, sorted) |*slot, key| {
        slot.* = .{ .key = records[key.id].key.int(), .value = records[key.id].value.int() };
    }
    var out: std.ArrayList(types.Account) = try .initCapacity(allocator, order.len);
    var at: usize = 0;
    for (order) |key| {
        const rec = accts[key.id];
        // Storage without an account record cannot exist: every storage access loads the account.
        if (at < sorted.len and sorted[at].addr < key.addr) return error.OrphanStorage;
        const first = at;
        while (at < sorted.len and sorted[at].addr == key.addr) at += 1;
        const id = rec.code & abi.code_mask;
        if (id >= codes.len) return error.CorruptCode;
        const code = codes[id] orelse try allocator.dupe(u8, world.code.read(id));
        codes[id] = code;
        const account: types.Account = .{
            .address = rec.addr.wire(),
            .nonce = @bitCast(rec.nonce),
            .balance = rec.balance.int(),
            .code = code,
            .storage = slots[first..at],
        };
        if (!empty(account)) out.appendAssumeCapacity(account);
    }
    if (at != sorted.len) return error.OrphanStorage;
    return out.items;
}
