//! Exhaustive finite-state check of the EIP-2929 `AccessList`.
//!
//! Every operation runs from every reachable state until no new state appears.
//! Each step is compared with plain sets whose checkpoints save full copies;
//! production saves lengths, spills inline buffers to maps and uses caches.
//! Bounds: 17 addresses, 17 slots, two open checkpoints. Fifteen entries enter
//! as a block, so two single ones meet the 16-entry spill in every order.
//! Assumptions: checkpoints close in LIFO order and die with the transaction,
//! allocation succeeds, and map capacity does not affect results.
const std = @import("std");
const evm = @import("evm");
const Address = @import("voltaire").Address;

const block = 15;
const total = block + 2;
const unset = std.math.maxInt(u32);
const Kind = enum { address, slot, mark, fill_addresses, fill_slots, open, commit, revert, clear, keep, unmark, revert_closed };
const Op = struct { Kind, u5 };
const common = [_]Op{ .{ .open, 0 }, .{ .commit, 0 }, .{ .revert, 0 }, .{ .clear, 0 }, .{ .slot, 15 } };
const address_ops = common ++ [_]Op{ .{ .address, 15 }, .{ .address, 16 }, .{ .fill_addresses, 0 }, .{ .keep, block } };
const slot_ops = common ++ [_]Op{ .{ .slot, 16 }, .{ .mark, 15 }, .{ .unmark, 0 }, .{ .fill_slots, 0 }, .{ .keep, 0 } };
/// `revert_closed` is invalid: its checkpoint was already closed.
const invalid_ops = [_]Op{ .{ .open, 0 }, .{ .commit, 0 }, .{ .revert, 0 }, .{ .address, 15 }, .{ .revert_closed, 0 } };

/// Lengths returned by production, and the warm sets the specification saves.
const Saved = struct { lens: [2]u32 = @splat(0), warm: [2]u32 = @splat(0) };
/// `warm` holds one bit per address, then one bit per slot.
const Model = struct {
    warm: [2]u32 = @splat(0),
    marks: u32 = 0,
    open: [2]Saved = @splat(Saved{}),
    depth: u32 = 0,
    closed: Saved = .{},
    has_closed: u32 = 0,
};
/// Everything a later operation can observe.
const Key = struct { model: Model, order: [2][total]u8, cache: [4]u32, spilled: [2]u8 };
const KeyContext = struct {
    pub fn hash(_: @This(), key: Key) u32 {
        return @truncate(std.hash.Wyhash.hash(0, std.mem.asBytes(&key)));
    }
    pub fn eql(_: @This(), a: Key, b: Key, _: usize) bool {
        return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    }
};
comptime {
    if (!std.meta.hasUniqueRepresentation(Key)) @compileError("state key has padding");
}

fn addressOf(id: u8) Address {
    var bytes: [20]u8 = @splat(0);
    bytes[19] = id;
    return .{ .bytes = bytes };
}

/// Warm ids in insertion order. Slot `id` is number `id / 2` of address `id % 2`.
fn order(list: anytype) [2][total]u8 {
    const fast = @TypeOf(list.inline_state) != void;
    const sizes = list.checkpoint();
    var out: [2][total]u8 = @splat(@splat(0xff));
    for (out[0][0..sizes.addresses], 0..) |*id, at| {
        id.* = if (fast and !list.inline_state.spilled) list.inline_state.addrs[at].bytes[19] else list.addresses.keys()[at].bytes[19];
    }
    for (out[1][0..sizes.storage_slots], 0..) |*id, at| {
        if (fast and !list.inline_state.slot_spilled) {
            id.* = @intCast(list.inline_state.slot_keys[at] * 2 + list.inline_state.slot_addrs[at].bytes[19]);
        } else id.* = @intCast(list.storage_slots.keys()[at].slot * 2 + list.storage_slots.keys()[at].address.bytes[19]);
    }
    return out;
}

fn setOf(ids: []const u8) u32 {
    var set: u32 = 0;
    for (ids) |id| if (id != 0xff) {
        set |= @as(u32, 1) << @intCast(id);
    };
    return set;
}

fn restore(list: anytype, model: *Model, saved: Saved) void {
    list.revert(.{ .addresses = saved.lens[0], .storage_slots = saved.lens[1] });
    model.warm = saved.warm;
    model.marks &= saved.warm[1];
}

/// Apply `op` to production and model, comparing gas and marks.
fn step(list: anytype, model: *Model, op: Op, invalid: bool) anyerror!void {
    const bit = @as(u32, 1) << op[1];
    switch (op[0]) {
        .address => {
            const cost: u64 = if (model.warm[0] & bit != 0) 100 else 2600;
            if (try list.access_address(addressOf(op[1])) != cost) return error.AddressCost;
            model.warm[0] |= bit;
        },
        .slot, .mark => {
            const address = addressOf(op[1] % 2);
            const access = try list.accessStorageSlotEntry(address, op[1] / 2, evm.slot_hash.hash(address.bytes, op[1] / 2));
            const cost: u64 = if (model.warm[1] & bit != 0) 100 else 2100;
            if (access.cost != cost) return error.SlotCost;
            if (access.recorded.* != (model.marks & bit != 0)) return error.SlotMark;
            model.warm[1] |= bit;
            if (op[0] == .slot) return;
            access.recorded.* = true;
            model.marks |= bit;
        },
        .fill_addresses => {
            var addresses: [block]Address = undefined;
            for (&addresses, 0..) |*address, id| address.* = addressOf(@intCast(id));
            try list.pre_warm_addresses(&addresses);
            model.warm[0] |= (1 << block) - 1;
        },
        .fill_slots => for (0..block) |id| try step(list, model, .{ .slot, @intCast(id) }, invalid),
        .open => {
            const sizes = list.checkpoint();
            model.open[model.depth] = .{ .lens = .{ @intCast(sizes.addresses), @intCast(sizes.storage_slots) }, .warm = model.warm };
            model.depth += 1;
        },
        .commit, .revert => {
            model.depth -= 1;
            const saved = model.open[model.depth];
            model.open[model.depth] = .{};
            if (invalid and model.has_closed == 0) {
                model.closed = saved;
                model.has_closed = 1;
            }
            if (op[0] == .revert) restore(list, model, saved);
        },
        .revert_closed => restore(list, model, model.closed),
        .clear => {
            list.clear();
            model.* = .{};
        },
        .keep => {
            const held = order(list)[0];
            const kept = if (op[1] <= list.checkpoint().addresses) setOf(held[0..op[1]]) else 0;
            list.clearKeepingAddresses(op[1]);
            model.* = .{ .warm = .{ kept, 0 } };
        },
        .unmark => {
            list.clearRecorded();
            model.marks = 0;
        },
    }
}

/// The relation between production and model, required after every step.
fn relate(list: anytype, model: *const Model, before: *const Model, version: u64) !void {
    const fast = @TypeOf(list.inline_state) != void;
    const now = order(list);
    const sizes = list.checkpoint();
    if (setOf(&now[0]) != model.warm[0] or sizes.addresses != @popCount(model.warm[0])) return error.Addresses;
    if (setOf(&now[1]) != model.warm[1] or sizes.storage_slots != @popCount(model.warm[1])) return error.Slots;
    for (now[1][0..sizes.storage_slots], 0..) |id, at| {
        const mark = if (fast and !list.inline_state.slot_spilled) list.inline_state.slot_recorded[at] else list.storage_slots.values()[at];
        if (mark != (setOf(&.{id}) & model.marks != 0)) return error.StoredMark;
    }
    for (0..total) |at| {
        const id: u8 = @intCast(at);
        const bit = setOf(&.{id});
        if (list.is_address_warm(addressOf(id)) != (model.warm[0] & bit != 0)) return error.AddressWarmth;
        if (list.is_storage_slot_warm(addressOf(id % 2), id / 2) != (model.warm[1] & bit != 0)) return error.SlotWarmth;
    }
    // The EVM caches warm slots under `version`, so forgetting one must change it.
    const lost = (before.warm[1] & ~model.warm[1]) | (before.marks & ~model.marks);
    if (lost != 0 and list.version == version) return error.VersionKept;
    for (list.last_slot_index, list.last_slot_hash) |index, hash| {
        if (index == unset) continue;
        if (index >= sizes.storage_slots) return error.SlotCacheBounds;
        const held = list.storage_slots.keys()[index];
        if (evm.slot_hash.hash(held.address.bytes, held.slot) != hash) return error.SlotCacheEntry;
    }
}

fn check(list: anytype, model: *Model, op: Op, invalid: bool, before: *const Model, version: u64) !void {
    try step(list, model, op, invalid);
    try relate(list, model, before, version);
}

const Report = struct { states: usize = 0, crossed: usize = 0, failure: ?anyerror = null, trace: [32]Op = undefined, len: usize = 0 };

/// Breadth first, so a failure comes with a shortest trace.
fn explore(comptime inline_fast: bool, ops: []const Op, invalid: bool) !Report {
    const List = evm.access_list.createAccessList(.{ .inline_fast_addresses = inline_fast });
    const State = struct { list: List, model: Model = .{}, parent: usize = 0, op: Op = .{ .open, 0 } };
    const allocator = std.testing.allocator;
    var report: Report = .{};
    var seen: std.array_hash_map.Custom(Key, void, KeyContext, true) = .empty;
    defer seen.deinit(allocator);
    var queue: std.ArrayList(State) = .empty;
    defer queue.deinit(allocator);
    var head: usize = 0;
    defer for (queue.items[head..]) |*state| state.list.deinit();
    try queue.append(allocator, .{ .list = List.init(allocator) });
    while (head < queue.items.len) : (head += 1) {
        for (ops) |op| {
            const state = &queue.items[head];
            const allowed = switch (op[0]) {
                .open => state.model.depth < 2,
                .commit, .revert => state.model.depth > 0,
                .revert_closed => state.model.has_closed == 1,
                else => true,
            };
            if (!allowed) continue;
            var next: State = .{ .list = try state.list.clone(), .model = state.model, .parent = head, .op = op };
            var owned = true;
            defer if (owned) next.list.deinit();
            // `clone` starts with empty caches, so copy those as well.
            inline for (.{ "version", "last_warm_addr", "last_warm_index", "last_slot_hash", "last_slot_index" }) |name| {
                @field(next.list, name) = @field(state.list, name);
            }
            check(&next.list, &next.model, op, invalid, &state.model, state.list.version) catch |err| {
                report.failure = err;
                report.trace[0] = op;
                report.len = 1;
                var at = head;
                while (at != 0) : (at = queue.items[at].parent) {
                    if (report.len == report.trace.len) return error.TraceTooLong;
                    report.trace[report.len] = queue.items[at].op;
                    report.len += 1;
                }
                std.mem.reverse(Op, report.trace[0..report.len]);
                return report;
            };
            const maps: [2]bool = if (inline_fast) .{ next.list.inline_state.spilled, next.list.inline_state.slot_spilled } else @splat(false);
            if (op[0] == .revert) {
                const lens = state.model.open[state.model.depth - 1].lens;
                if ((maps[0] and lens[0] < 16) or (maps[1] and lens[1] < 16)) report.crossed += 1;
            }
            const last: u32 = if (next.list.last_warm_index == unset) unset else next.list.last_warm_addr.bytes[19];
            const recent = next.list.last_slot_index;
            const entry = try seen.getOrPut(allocator, .{
                .model = next.model,
                .order = order(&next.list),
                .cache = .{ last, next.list.last_warm_index, recent[0], recent[1] },
                .spilled = .{ @intFromBool(maps[0]), @intFromBool(maps[1]) },
            });
            if (entry.found_existing) continue;
            if (seen.count() > 200_000) return error.StateSpaceNotClosed;
            try queue.append(allocator, next);
            owned = false;
        }
        queue.items[head].list.deinit();
    }
    report.states = seen.count();
    return report;
}

fn expectRefines(report: Report) !void {
    const failure = report.failure orelse return std.testing.expect(report.states > 500);
    std.debug.print("{t} after", .{failure});
    for (report.trace[0..report.len]) |op| std.debug.print(" {t}({d})", .{ op[0], op[1] });
    std.debug.print("\n", .{});
    return failure;
}

test "access list model check: hash maps refine the EIP-2929 sets in every reachable state" {
    try expectRefines(try explore(false, &address_ops, false));
    try expectRefines(try explore(false, &slot_ops, false));
}

test "access list model check: inline buffers refine the EIP-2929 sets across spills" {
    inline for (.{ &address_ops, &slot_ops }) |ops| {
        const report = try explore(true, ops, false);
        try expectRefines(report);
        try std.testing.expect(report.crossed > 0);
    }
}

test "access list model check: reverting to a closed checkpoint breaks refinement" {
    inline for (.{ false, true }) |inline_fast| {
        const report = try explore(inline_fast, &invalid_ops, true);
        try std.testing.expectEqual(@as(?anyerror, error.Addresses), report.failure);
        // Reusing the closed, empty checkpoint erases address 15. The next
        // legal revert exposes the loss because its saved length cannot grow
        // the truncated list back to the one-address snapshot.
        const witness = [_]Op{
            .{ .open, 0 }, .{ .commit, 0 },        .{ .address, 15 },
            .{ .open, 0 }, .{ .revert_closed, 0 }, .{ .revert, 0 },
        };
        try std.testing.expectEqualSlices(Op, &witness, report.trace[0..report.len]);
    }
}
