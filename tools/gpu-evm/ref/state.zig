//! Loads types of the C ABI into Guillotine's in-memory database and reads the whole database back.

const std = @import("std");
const evm = @import("evm");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const Account = evm.Account;
const Database = evm.Database;

/// A database on the heap with the given accounts. Every load makes a new one, so no cache of a VM can hold a
/// pointer into tables of the previous state.
pub fn create(gpa: Allocator, accounts: []const api.Account) !*Database {
    const db = try gpa.create(Database);
    errdefer gpa.destroy(db);
    db.* = Database.init(gpa);
    errdefer db.deinit();
    for (accounts) |*source| {
        var account = Account.zero();
        account.nonce = source.nonce;
        account.balance = api.int(source.balance);
        // `set_account` turns the hash of an EIP-7702 designator into a delegation.
        if (source.code.len > 0) account.code_hash = try db.set_code(source.code.get());
        try db.set_account(source.address, account);
        for (api.slice(api.Slot, source.slots, source.slot_count)) |slot| {
            const value = api.int(slot.value);
            if (value != 0) try db.set_storage(source.address, api.int(slot.key), value);
        }
    }
    return db;
}

pub fn destroy(gpa: Allocator, db: *Database) void {
    db.deinit();
    gpa.destroy(db);
}

const Entry = struct {
    address: [20]u8,
    key: u256,
    value: u256,

    fn before(_: void, a: Entry, b: Entry) bool {
        return switch (std.mem.order(u8, &a.address, &b.address)) {
            .lt => true,
            .gt => false,
            .eq => a.key < b.key,
        };
    }
};

fn addressBefore(_: void, a: [20]u8, b: [20]u8) bool {
    return std.mem.lessThan(u8, &a, &b);
}

/// The whole state: accounts by address, slots by key, no zero slots. An account without nonce, balance and
/// code is left out unless it still holds storage. EIP-161 calls such an account empty too, but it exists in
/// the state trie (EIP-7610 is about it), so leaving it out would hide a difference.
pub fn dump(arena: Allocator, db: *Database) ![]api.Account {
    var entries: std.ArrayList(Entry) = .empty;
    var storage = db.storage.iterator();
    while (storage.next()) |slot| {
        if (slot.value_ptr.* == 0) continue;
        try entries.append(arena, .{
            .address = slot.key_ptr.address,
            .key = slot.key_ptr.key,
            .value = slot.value_ptr.*,
        });
    }
    std.mem.sort(Entry, entries.items, {}, Entry.before);

    var addresses: std.ArrayList([20]u8) = .empty;
    var accounts = db.accounts.iterator();
    while (accounts.next()) |entry| {
        if (!entry.value_ptr.is_empty()) try addresses.append(arena, entry.key_ptr.*);
    }
    var last: ?[20]u8 = null;
    for (entries.items) |entry| {
        if (last) |address| if (std.mem.eql(u8, &address, &entry.address)) continue;
        last = entry.address;
        const account = db.accounts.get(entry.address) orelse Account.zero();
        if (account.is_empty()) try addresses.append(arena, entry.address);
    }
    std.mem.sort([20]u8, addresses.items, {}, addressBefore);

    const out = try arena.alloc(api.Account, addresses.items.len);
    var next: usize = 0;
    for (out, addresses.items) |*account, address| {
        const first = next;
        while (next < entries.items.len and std.mem.eql(u8, &entries.items[next].address, &address)) next += 1;
        account.* = try describe(arena, db, address, entries.items[first..next]);
    }
    if (next != entries.items.len) return error.StorageWithoutAccount;
    return out;
}

fn describe(arena: Allocator, db: *Database, address: [20]u8, entries: []const Entry) !api.Account {
    const account = db.accounts.get(address) orelse Account.zero();
    const slots = try arena.alloc(api.Slot, entries.len);
    for (slots, entries) |*slot, entry| slot.* = .{ .key = api.word(entry.key), .value = api.word(entry.value) };
    return .{
        .address = address,
        .nonce = account.nonce,
        .balance = api.word(account.balance),
        .code = .from(try codeOf(arena, db, account)),
        .slots = slots.ptr,
        .slot_count = slots.len,
    };
}

/// The code as the state trie sees it: a delegated account has the designator `0xef0100 || address`.
fn codeOf(arena: Allocator, db: *Database, account: Account) ![]const u8 {
    if (Account.is_code_hash_present(account.code_hash)) return db.get_code(account.code_hash);
    const target = account.delegated_address orelse return &.{};
    const code = try arena.alloc(u8, 23);
    @memcpy(code[0..3], &[_]u8{ 0xef, 0x01, 0x00 });
    @memcpy(code[3..], &target.bytes);
    return code;
}
