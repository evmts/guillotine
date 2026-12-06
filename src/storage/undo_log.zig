//! Undo log of `Database`: what every write replaced, in the order written.
//!
//! The log is split by what a rollback reads when:
//!
//! - `tags` is the order stream, one byte per write: which kind of write it
//!   was, which layer it landed in, what the layer held before (nothing, a
//!   tombstone or a value) and whether the record is still live.
//! - `accounts`, `slots` and `code` hold the payloads, one array per kind, so a
//!   storage write records 84 bytes instead of an entry sized for an account.
//!
//! A tag carries no payload index. The n-th tag of a kind owns the n-th element
//! of that kind's array, and records leave in exactly the reverse of the order
//! they entered, so the payload of the newest tag is always the last element.
//!
//! A snapshot is the length of `tags`. Discarding a layer or clearing transient
//! storage marks tags dead in place; a dead record keeps its payload until it is
//! popped, which keeps the tag/payload pairing intact.
//!
//! `reserve` is the only function that allocates. A write reserves first, then
//! changes its map, then pushes; `pop`, the discards and `clear` cannot fail.

const std = @import("std");
const invariant = @import("../internal/invariant.zig");
const Account = @import("database_interface_account.zig").Account;
const slot_key = @import("slot_key.zig");
const SlotKey = slot_key.SlotKey;

/// The map a write landed in.
pub const Layer = enum(u1) { base, overlay };

/// What a write changed. Persistent and transient slots share one payload array.
pub const Kind = enum(u2) { account, storage, transient, code };

/// What the layer held under the written key before the write.
pub const Previous = enum(u2) {
    /// No entry.
    absent,
    /// A deletion tombstone (overlay accounts only).
    deleted,
    /// A value, kept in the payload.
    present,
};

/// One entry of the order stream.
pub const Tag = packed struct(u8) {
    kind: Kind,
    layer: Layer,
    previous: Previous,
    /// False once the record's layer was discarded: popping it undoes nothing.
    live: bool = true,
    _: u2 = 0,
};

/// Payload of an account write. `previous` is meaningful only for `.present`.
pub const AccountUndo = struct {
    previous: Account,
    address: [20]u8,
};

/// Payload of a persistent or transient slot write. `previous` is meaningful
/// only for `.present`. Under-aligned like the key: no padding.
pub const SlotUndo = struct {
    key: SlotKey,
    previous: u256 align(slot_key.key_alignment),
};

comptime {
    if (@sizeOf(Tag) != 1) @compileError("undo tag must be one byte");
    if (@sizeOf(SlotUndo) != 84) @compileError("slot undo payload must be 84 bytes");
    if (@alignOf(SlotUndo) != slot_key.key_alignment) @compileError("slot undo payload must be 4-byte aligned");
    // The account, its address, and the padding the account's alignment forces.
    const account_size = std.mem.alignForward(usize, @sizeOf(Account) + 20, @alignOf(Account));
    if (@sizeOf(AccountUndo) != account_size) @compileError("account undo payload gained padding");
    if (@sizeOf(AccountUndo) > 160) @compileError("account undo payload exceeds 160 bytes");
}

/// What a layer held for an account before a write.
pub const PreviousAccount = union(Previous) {
    absent,
    deleted,
    present: Account,
};

/// A popped slot record. `previous` is null when the layer had no entry.
pub const SlotRecord = struct { layer: Layer, key: SlotKey, hash: u64, previous: ?u256 };

/// A popped, live record: everything needed to undo one write.
pub const Record = union(Kind) {
    account: struct { layer: Layer, address: [20]u8, previous: PreviousAccount },
    storage: SlotRecord,
    transient: SlotRecord,
    /// Code inserted under `hash`. Code is content-addressed, so undo removes it.
    code: struct { layer: Layer, hash: [32]u8 },
};

pub const UndoLog = struct {
    tags: std.ArrayList(Tag) = .empty,
    accounts: std.ArrayList(AccountUndo) = .empty,
    slots: std.ArrayList(SlotUndo) = .empty,
    slot_hashes: std.ArrayList(u64) = .empty,
    code: std.ArrayList([32]u8) = .empty,

    pub const empty: UndoLog = .{};

    pub fn deinit(self: *UndoLog, allocator: std.mem.Allocator) void {
        self.tags.deinit(allocator);
        self.accounts.deinit(allocator);
        self.slots.deinit(allocator);
        self.slot_hashes.deinit(allocator);
        self.code.deinit(allocator);
    }

    /// Number of records, dead ones included. This is a snapshot's position.
    pub fn len(self: *const UndoLog) usize {
        return self.tags.items.len;
    }

    /// True when the record at `index` was discarded with its layer.
    pub fn isDead(self: *const UndoLog, index: usize) bool {
        return !self.tags.items[index].live;
    }

    /// Make room for one record of `kind`, so that the push after the map
    /// write cannot fail. On error the log holds exactly what it held before.
    pub inline fn reserve(self: *UndoLog, allocator: std.mem.Allocator, kind: Kind) std.mem.Allocator.Error!void {
        const need_grow = self.tags.items.len == self.tags.capacity or switch (kind) {
            .account => self.accounts.items.len == self.accounts.capacity,
            .storage, .transient => self.slots.items.len == self.slots.capacity or
                self.slot_hashes.items.len == self.slot_hashes.capacity,
            .code => self.code.items.len == self.code.capacity,
        };
        if (need_grow) {
            @branchHint(.cold);
            return @call(.never_inline, reserveSlow, .{ self, allocator, kind });
        }
    }

    fn reserveSlow(self: *UndoLog, allocator: std.mem.Allocator, kind: Kind) std.mem.Allocator.Error!void {
        try self.tags.ensureUnusedCapacity(allocator, 1);
        switch (kind) {
            .account => try self.accounts.ensureUnusedCapacity(allocator, 1),
            .storage, .transient => {
                try self.slots.ensureUnusedCapacity(allocator, 1);
                try self.slot_hashes.ensureUnusedCapacity(allocator, 1);
            },
            .code => try self.code.ensureUnusedCapacity(allocator, 1),
        }
    }

    /// True when one of the newest live slot records in the current snapshot
    /// (`len > min_len`, up to 4 back across consecutive slot records) already
    /// records the exact same `(kind, layer, key)` slot. In that case a later
    /// overwrite within the same snapshot needs no duplicate undo record because
    /// rolling back to `min_len` still restores the earlier original value.
    pub inline fn isTopLiveSlot(self: *const UndoLog, min_len: usize, comptime kind: Kind, layer: Layer, key: SlotKey) bool {
        var tag_idx = self.tags.items.len;
        var slot_idx = self.slots.items.len;
        var checked: usize = 0;
        while (tag_idx > min_len and checked < 4) : (checked += 1) {
            tag_idx -= 1;
            const tag = self.tags.items[tag_idx];
            if (tag.kind != kind) return false;
            slot_idx -= 1;
            if (tag.live and tag.kind == kind and tag.layer == layer and self.slots.items[slot_idx].key.eql(key)) {
                return true;
            }
        }
        return false;
    }

    /// Record an account write in space reserved by `reserve(.account)`.
    pub fn pushAccount(self: *UndoLog, layer: Layer, address: [20]u8, previous: PreviousAccount) void {
        invariant.assert(self.accounts.items.len < self.accounts.capacity, "pushAccount: accounts not reserved");
        invariant.assert(self.tags.items.len < self.tags.capacity, "UndoLog.pushAccount: tags not reserved");
        const entry = self.accounts.addOneAssumeCapacity();
        entry.address = address;
        switch (previous) {
            .present => |account| entry.previous = account,
            .absent, .deleted => {},
        }
        self.tags.appendAssumeCapacity(.{ .kind = .account, .layer = layer, .previous = previous });
        invariant.assert(
            self.tags.items.len == self.accounts.items.len + self.slots.items.len + self.code.items.len,
            "UndoLog.pushAccount: tag/payload count mismatch",
        );
    }

    /// Record a slot write in space reserved by `reserve(kind)`. `kind` is
    /// `.storage` or `.transient`; `previous` is null when the layer had no entry.
    pub fn pushSlot(self: *UndoLog, kind: Kind, layer: Layer, key: SlotKey, previous: ?u256) void {
        self.pushSlotHashed(kind, layer, key, key.hash(), previous);
    }

    /// Like `pushSlot`, preserving a caller-computed `slot_hash` so rollbacks avoid
    /// re-hashing 52-byte slot keys during `SlotStore.restoreHashed`.
    pub inline fn pushSlotHashed(self: *UndoLog, kind: Kind, layer: Layer, key: SlotKey, hash: u64, previous: ?u256) void {
        invariant.assert(kind == .storage or kind == .transient, "UndoLog.pushSlotHashed: invalid slot kind");
        invariant.assert(self.slots.items.len < self.slots.capacity, "UndoLog.pushSlotHashed: slots not reserved");
        invariant.assert(self.slot_hashes.items.len < self.slot_hashes.capacity, "UndoLog.pushSlotHashed: slot_hashes not reserved");
        const entry = self.slots.addOneAssumeCapacity();
        entry.key = key;
        if (previous) |value| entry.previous = value;
        self.slot_hashes.appendAssumeCapacity(hash);
        const held: Previous = if (previous == null) .absent else .present;
        self.tags.appendAssumeCapacity(.{ .kind = kind, .layer = layer, .previous = held });
    }

    /// Record a code insertion in space reserved by `reserve(.code)`.
    pub fn pushCode(self: *UndoLog, layer: Layer, hash: [32]u8) void {
        invariant.assert(self.code.items.len < self.code.capacity, "UndoLog.pushCode: code not reserved");
        self.code.appendAssumeCapacity(hash);
        self.tags.appendAssumeCapacity(.{ .kind = .code, .layer = layer, .previous = .absent });
    }

    /// Remove the newest record and return it, or null when it was dead. The
    /// log must not be empty. Never allocates. Inline so that the caller's
    /// switch on the record reads the payload in place instead of copying it.
    pub inline fn pop(self: *UndoLog) ?Record {
        invariant.assert(self.tags.items.len > 0, "UndoLog.pop: empty undo log");
        const tag = self.tags.items[self.tags.items.len - 1];
        self.tags.items.len -= 1;
        switch (tag.kind) {
            .account => {
                invariant.assert(self.accounts.items.len > 0, "UndoLog.pop: missing account payload");
                const entry = &self.accounts.items[self.accounts.items.len - 1];
                self.accounts.items.len -= 1;
                if (!tag.live) return null;
                const previous: PreviousAccount = switch (tag.previous) {
                    .absent => .absent,
                    .deleted => .deleted,
                    .present => .{ .present = entry.previous },
                };
                return .{ .account = .{ .layer = tag.layer, .address = entry.address, .previous = previous } };
            },
            .storage, .transient => {
                invariant.assert(self.slots.items.len > 0, "UndoLog.pop: missing slot payload");
                const entry = &self.slots.items[self.slots.items.len - 1];
                self.slots.items.len -= 1;
                const hash = self.slot_hashes.items[self.slot_hashes.items.len - 1];
                self.slot_hashes.items.len -= 1;
                if (!tag.live) return null;
                const record = SlotRecord{
                    .layer = tag.layer,
                    .key = entry.key,
                    .hash = hash,
                    .previous = if (tag.previous == .present) entry.previous else null,
                };
                return if (tag.kind == .storage) .{ .storage = record } else .{ .transient = record };
            },
            .code => {
                invariant.assert(self.code.items.len > 0, "UndoLog.pop: missing code payload");
                const hash = self.code.items[self.code.items.len - 1];
                self.code.items.len -= 1;
                if (!tag.live) return null;
                return .{ .code = .{ .layer = tag.layer, .hash = hash } };
            },
        }
    }

    /// Mark every record of `layer` dead. Reads only the order stream.
    pub fn discardLayer(self: *UndoLog, layer: Layer) void {
        for (self.tags.items) |*tag| {
            if (tag.layer == layer) tag.live = false;
        }
    }

    /// Mark the transient-slot records of `layer` at `start` and above dead.
    pub fn discardTransient(self: *UndoLog, layer: Layer, start: usize) void {
        invariant.assert(start <= self.tags.items.len, "UndoLog.discardTransient: start > tags.len");
        for (self.tags.items[start..]) |*tag| {
            if (tag.kind == .transient and tag.layer == layer) tag.live = false;
        }
    }

    /// Forget every record and keep the capacity.
    pub fn clear(self: *UndoLog) void {
        self.tags.clearRetainingCapacity();
        self.accounts.clearRetainingCapacity();
        self.slots.clearRetainingCapacity();
        self.slot_hashes.clearRetainingCapacity();
        self.code.clearRetainingCapacity();
    }
};

const testing = std.testing;

test "UndoLog pops interleaved kinds in exact reverse order with their payloads" {
    var log: UndoLog = .empty;
    defer log.deinit(testing.allocator);
    const address = @as([20]u8, @splat(0xA1));
    var account = Account.zero();
    account.balance = 77;
    account.nonce = 3;

    try log.reserve(testing.allocator, .account);
    log.pushAccount(.base, address, .{ .present = account });
    try log.reserve(testing.allocator, .storage);
    log.pushSlot(.storage, .base, SlotKey.init(address, 1), 10);
    try log.reserve(testing.allocator, .code);
    log.pushCode(.overlay, @splat(0xC0));
    try log.reserve(testing.allocator, .transient);
    log.pushSlot(.transient, .overlay, SlotKey.init(address, 2), null);
    try log.reserve(testing.allocator, .account);
    log.pushAccount(.overlay, address, .deleted);
    try log.reserve(testing.allocator, .storage);
    log.pushSlot(.storage, .overlay, SlotKey.init(address, 3), 0);
    try log.reserve(testing.allocator, .account);
    log.pushAccount(.base, address, .absent);
    try testing.expectEqual(@as(usize, 7), log.len());

    try testing.expectEqual(@as(PreviousAccount, .absent), log.pop().?.account.previous);
    const zero_slot = log.pop().?.storage;
    try testing.expectEqual(Layer.overlay, zero_slot.layer);
    try testing.expectEqual(@as(u256, 3), zero_slot.key.key);
    // A slot that held zero is present, not absent.
    try testing.expectEqual(@as(?u256, 0), zero_slot.previous);
    const tombstone = log.pop().?.account;
    try testing.expectEqual(Layer.overlay, tombstone.layer);
    try testing.expectEqual(@as(PreviousAccount, .deleted), tombstone.previous);
    const transient = log.pop().?.transient;
    try testing.expectEqual(@as(u256, 2), transient.key.key);
    try testing.expectEqual(@as(?u256, null), transient.previous);
    const code = log.pop().?.code;
    try testing.expectEqual(Layer.overlay, code.layer);
    try testing.expectEqual(@as([32]u8, @splat(0xC0)), code.hash);
    const slot = log.pop().?.storage;
    try testing.expectEqual(Layer.base, slot.layer);
    try testing.expectEqual(@as(?u256, 10), slot.previous);
    const first = log.pop().?.account;
    try testing.expectEqualSlices(u8, &address, &first.address);
    try testing.expectEqual(@as(u256, 77), first.previous.present.balance);
    try testing.expectEqual(@as(u64, 3), first.previous.present.nonce);

    try testing.expectEqual(@as(usize, 0), log.len());
    try testing.expectEqual(@as(usize, 0), log.accounts.items.len);
    try testing.expectEqual(@as(usize, 0), log.slots.items.len);
    try testing.expectEqual(@as(usize, 0), log.code.items.len);
}

test "UndoLog discardLayer kills only that layer and keeps payloads paired" {
    var log: UndoLog = .empty;
    defer log.deinit(testing.allocator);
    const address = @as([20]u8, @splat(0xB2));
    for (0..40) |index| {
        const layer: Layer = if (index % 3 == 0) .overlay else .base;
        if (index % 2 == 0) {
            try log.reserve(testing.allocator, .storage);
            log.pushSlot(.storage, layer, SlotKey.init(address, index), index);
            continue;
        }
        try log.reserve(testing.allocator, .code);
        log.pushCode(layer, @splat(@intCast(index)));
    }
    log.discardLayer(.overlay);
    for (0..40) |index| try testing.expectEqual(index % 3 == 0, log.isDead(index));

    var index: usize = 40;
    while (index > 0) {
        index -= 1;
        const record = log.pop();
        if (index % 3 == 0) {
            try testing.expect(record == null);
            continue;
        }
        // A dead record below a live one did not shift the live one's payload.
        if (index % 2 == 0) {
            try testing.expectEqual(@as(u256, index), record.?.storage.key.key);
            try testing.expectEqual(@as(?u256, index), record.?.storage.previous);
            continue;
        }
        try testing.expectEqual(@as([32]u8, @splat(@intCast(index))), record.?.code.hash);
    }
    try testing.expectEqual(@as(usize, 0), log.slots.items.len);
    try testing.expectEqual(@as(usize, 0), log.code.items.len);
}

test "UndoLog discardTransient spares storage records, other layers and older records" {
    var log: UndoLog = .empty;
    defer log.deinit(testing.allocator);
    const address = @as([20]u8, @splat(0xC3));
    const kinds = [_]Kind{ .transient, .storage, .transient, .transient, .storage, .transient };
    const layers = [_]Layer{ .overlay, .overlay, .base, .overlay, .base, .overlay };
    for (kinds, layers, 0..) |kind, layer, index| {
        try log.reserve(testing.allocator, kind);
        log.pushSlot(kind, layer, SlotKey.init(address, index), index);
    }
    log.discardTransient(.overlay, 1);
    const dead = [_]bool{ false, false, false, true, false, true };
    for (dead, 0..) |expected, index| try testing.expectEqual(expected, log.isDead(index));

    try testing.expect(log.pop() == null);
    try testing.expectEqual(@as(u256, 4), log.pop().?.storage.key.key);
    try testing.expect(log.pop() == null);
    try testing.expectEqual(@as(u256, 2), log.pop().?.transient.key.key);
    try testing.expectEqual(@as(u256, 1), log.pop().?.storage.key.key);
    try testing.expectEqual(@as(u256, 0), log.pop().?.transient.key.key);
}

test "UndoLog reserve fails cleanly for every kind and push never allocates" {
    for ([_]Kind{ .account, .storage, .transient, .code }) |kind| {
        // A fresh log needs two allocations per record: the tag and the payload.
        for (0..2) |fail_index| {
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
            var log: UndoLog = .empty;
            defer log.deinit(failing.allocator());
            try testing.expectError(error.OutOfMemory, log.reserve(failing.allocator(), kind));
            try testing.expectEqual(@as(usize, 0), log.len());
            try testing.expectEqual(@as(usize, 0), log.accounts.items.len);
            try testing.expectEqual(@as(usize, 0), log.slots.items.len);
            try testing.expectEqual(@as(usize, 0), log.code.items.len);
        }
    }

    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var log: UndoLog = .empty;
    defer log.deinit(failing.allocator());
    try log.reserve(failing.allocator(), .account);
    try log.reserve(failing.allocator(), .storage);
    try log.reserve(failing.allocator(), .code);
    // Every allocation from here on fails; pushes into reserved space and pops
    // must not notice.
    failing.fail_index = failing.alloc_index;
    const allocations = failing.allocations;
    log.pushAccount(.base, @splat(1), .absent);
    log.pushSlot(.storage, .base, SlotKey.init(@splat(1), 1), 5);
    log.pushCode(.base, @splat(2));
    log.discardLayer(.overlay);
    log.discardTransient(.base, 0);
    try testing.expect(log.pop() != null);
    try testing.expect(log.pop() != null);
    try testing.expect(log.pop() != null);
    log.clear();
    try testing.expectEqual(allocations, failing.allocations);
}

test "UndoLog clear empties every array and keeps capacity" {
    var log: UndoLog = .empty;
    defer log.deinit(testing.allocator);
    try log.reserve(testing.allocator, .account);
    log.pushAccount(.base, @splat(1), .absent);
    try log.reserve(testing.allocator, .transient);
    log.pushSlot(.transient, .base, SlotKey.init(@splat(1), 1), null);
    try log.reserve(testing.allocator, .code);
    log.pushCode(.base, @splat(2));
    const capacity = log.tags.capacity;

    log.clear();
    try testing.expectEqual(@as(usize, 0), log.len());
    try testing.expectEqual(@as(usize, 0), log.accounts.items.len);
    try testing.expectEqual(@as(usize, 0), log.slots.items.len);
    try testing.expectEqual(@as(usize, 0), log.code.items.len);
    try testing.expectEqual(capacity, log.tags.capacity);
}

test "UndoLog matches a naive record list under random pushes, discards and pops" {
    const Naive = struct { kind: Kind, layer: Layer, value: u64, live: bool };
    var prng = std.Random.DefaultPrng.init(0x756e646f);
    const random = prng.random();
    var log: UndoLog = .empty;
    defer log.deinit(testing.allocator);
    var naive: std.ArrayList(Naive) = .empty;
    defer naive.deinit(testing.allocator);

    for (0..20_000) |step| {
        const choice = random.uintLessThan(u8, 100);
        if (choice < 55) {
            const kind = random.enumValue(Kind);
            const layer = random.enumValue(Layer);
            try log.reserve(testing.allocator, kind);
            switch (kind) {
                .account => {
                    var account = Account.zero();
                    account.nonce = step;
                    log.pushAccount(layer, @splat(0), .{ .present = account });
                },
                .storage, .transient => log.pushSlot(kind, layer, SlotKey.init(@splat(0), step), step),
                .code => {
                    var hash: [32]u8 = @splat(0);
                    std.mem.writeInt(u64, hash[0..8], step, .little);
                    log.pushCode(layer, hash);
                },
            }
            try naive.append(testing.allocator, .{ .kind = kind, .layer = layer, .value = step, .live = true });
        } else if (choice < 93) {
            if (naive.items.len == 0) continue;
            const expected = naive.pop().?;
            const record = log.pop();
            if (!expected.live) {
                try testing.expect(record == null);
                continue;
            }
            const value: u64 = switch (record.?) {
                .account => |r| r.previous.present.nonce,
                .storage, .transient => |r| @intCast(r.previous.?),
                .code => |r| std.mem.readInt(u64, r.hash[0..8], .little),
            };
            try testing.expectEqual(expected.kind, std.meta.activeTag(record.?));
            try testing.expectEqual(expected.value, value);
        } else if (choice < 96) {
            const layer = random.enumValue(Layer);
            log.discardLayer(layer);
            for (naive.items) |*entry| {
                if (entry.layer == layer) entry.live = false;
            }
        } else if (choice < 99) {
            const layer = random.enumValue(Layer);
            const start = random.uintAtMost(usize, naive.items.len);
            log.discardTransient(layer, start);
            for (naive.items[start..]) |*entry| {
                if (entry.kind == .transient and entry.layer == layer) entry.live = false;
            }
        } else {
            log.clear();
            naive.clearRetainingCapacity();
        }
        try testing.expectEqual(naive.items.len, log.len());
    }
}

test "UndoLog isTopLiveSlot window bounds, min_len, dead tags, and kind/layer boundaries" {
    var log: UndoLog = .empty;
    defer log.deinit(testing.allocator);
    const addr: [20]u8 = @splat(0x42);

    // Empty log returns false.
    try testing.expect(!log.isTopLiveSlot(0, .storage, .base, SlotKey.init(addr, 1)));

    // Push 5 distinct storage slots on .base: slots 2..5 are within the 4-entry window, slot 1 is outside.
    for (1..6) |k| {
        try log.reserve(testing.allocator, .storage);
        log.pushSlot(.storage, .base, SlotKey.init(addr, k), k * 10);
    }
    try testing.expect(!log.isTopLiveSlot(0, .storage, .base, SlotKey.init(addr, 1)));
    try testing.expect(log.isTopLiveSlot(0, .storage, .base, SlotKey.init(addr, 2)));
    try testing.expect(log.isTopLiveSlot(0, .storage, .base, SlotKey.init(addr, 5)));

    // Respects min_len snapshot fence: slot 2 (index 1) is below min_len=3.
    try testing.expect(!log.isTopLiveSlot(3, .storage, .base, SlotKey.init(addr, 2)));
    try testing.expect(log.isTopLiveSlot(3, .storage, .base, SlotKey.init(addr, 4)));

    // Mismatched layer or kind must return false.
    try testing.expect(!log.isTopLiveSlot(0, .storage, .overlay, SlotKey.init(addr, 5)));
    try testing.expect(!log.isTopLiveSlot(0, .transient, .base, SlotKey.init(addr, 5)));

    // Interleaved non-matching kind stops the backwards walk cleanly.
    try log.reserve(testing.allocator, .account);
    log.pushAccount(.base, addr, .absent);
    try testing.expect(!log.isTopLiveSlot(0, .storage, .base, SlotKey.init(addr, 5)));

    // Dead (discarded) records must never match.
    try log.reserve(testing.allocator, .transient);
    log.pushSlot(.transient, .overlay, SlotKey.init(addr, 99), null);
    try testing.expect(log.isTopLiveSlot(0, .transient, .overlay, SlotKey.init(addr, 99)));
    log.discardTransient(.overlay, 0);
    try testing.expect(!log.isTopLiveSlot(0, .transient, .overlay, SlotKey.init(addr, 99)));
}
