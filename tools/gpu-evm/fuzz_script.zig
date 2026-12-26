//! Scripts for the actor contract: random commands on a few slots, and patterns of several
//! transactions that conflict in a known way.
const std = @import("std");
const types = @import("types.zig");
const assembler = @import("fuzz_asm.zig");
const actor = @import("fuzz_actor.zig");
const words = @import("fuzz_words.zig");

const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Command = actor.Command;
const chance = words.chance;
const pick = words.pick;

/// What scripts refer to.
pub const Scene = struct {
    actors: []const types.Address,
    /// Users and accounts that do not exist.
    others: []const types.Address,
    /// Few keys with small values, so that `chase` and `gate` meet other transactions.
    keys: []const u256,
    inits: []const []const u8,
};

/// One transaction of a pattern. `role` 0..3 stands for one of four different senders.
pub const Action = struct {
    role: u8,
    to: To = .{ .actor = 0 },
    value: u256 = 0,
    script: []const Command = &.{},

    pub const To = union(enum) { actor: u8, role: u8, address: types.Address };
};

const Tag = std.meta.Tag(Command);
const weights = std.enums.directEnumArray(Tag, u8, 0, .{
    .store = 20,
    .add = 20,
    .show = 14,
    .need = 4,
    .gate = 6,
    .copy = 8,
    .chase = 6,
    .map = 6,
    .tstore = 4,
    .tshow = 4,
    .send = 8,
    .balance = 4,
    .self = 2,
    .size = 1,
    .hash = 2,
    .peek = 1,
    .call = 10,
    .delegate = 4,
    .static = 3,
    .create = 2,
    .create2 = 3,
    .fail = 3,
    .give = 2,
    .stop = 1,
    .invalid = 1,
    .destroy = 1,
    .burn = 2,
});

fn small(r: std.Random) u256 {
    return if (chance(r, 16)) words.word(r) else r.uintLessThan(u8, 4);
}

fn anyone(r: std.Random, scene: *const Scene) types.Address {
    return pick(r, types.Address, if (r.boolean()) scene.actors else scene.others);
}

/// One random command. `depth` limits nested scripts.
pub fn command(arena: Allocator, r: std.Random, scene: *const Scene, depth: u8) Error!Command {
    const tag: Tag = @fromBackingInt(@intCast(r.weightedIndex(u8, &weights)));
    const key = pick(r, u256, scene.keys);
    switch (tag) {
        inline .store, .need, .gate, .tstore => |t| {
            return @unionInit(Command, @tagName(t), .{ .a = key, .b = small(r) });
        },
        inline .add, .chase, .map => |t| {
            return @unionInit(Command, @tagName(t), .{ .a = key, .b = 1 + r.uintLessThan(u8, 3) });
        },
        .copy => return .{ .copy = .{ .a = key, .b = pick(r, u256, scene.keys) } },
        inline .show, .tshow, .give => |t| return @unionInit(Command, @tagName(t), key),
        .fail => return .{ .fail = words.word(r) },
        .burn => return .{ .burn = r.uintLessThan(u16, 300) },
        .send => return .{ .send = .{ .to = anyone(r, scene), .value = r.uintLessThan(u16, 200) } },
        inline .balance, .size, .hash, .peek, .destroy => |t| {
            return @unionInit(Command, @tagName(t), anyone(r, scene));
        },
        inline .self, .stop, .invalid => |t| return @unionInit(Command, @tagName(t), {}),
        inline .call, .delegate, .static => |t| {
            const inner = if (depth > 0) try script(arena, r, scene, depth - 1) else //
                try dupe(arena, &.{.{ .show = key }});
            return @unionInit(Command, @tagName(t), .{ .to = pick(r, types.Address, scene.actors), .script = inner });
        },
        inline .create, .create2 => |t| {
            const init = pick(r, []const u8, scene.inits);
            return @unionInit(Command, @tagName(t), .{ .word = r.uintLessThan(u8, 3), .init = init });
        },
    }
}

/// A script of one to six commands.
pub fn script(arena: Allocator, r: std.Random, scene: *const Scene, depth: u8) Error![]const Command {
    const out = try arena.alloc(Command, 1 + r.uintLessThan(usize, 6));
    for (out) |*item| item.* = try command(arena, r, scene, depth);
    return out;
}

/// The address that CREATE2 gives to a contract.
pub fn create2Address(from: types.Address, salt: u256, init: []const u8) types.Address {
    const Keccak256 = std.crypto.hash.sha3.Keccak256;
    var data: [85]u8 = undefined;
    data[0] = 0xff;
    data[1..21].* = from;
    std.mem.writeInt(u256, data[21..53], salt, .big);
    Keccak256.hash(init, data[53..85], .{});
    var digest: types.Hash = undefined;
    Keccak256.hash(&data, &digest, .{});
    return digest[12..32].*;
}

/// Init code that sends its balance to `heir` and disappears.
pub fn destroyer(arena: Allocator, heir: types.Address) ![]const u8 {
    var b: assembler.Builder = .{ .arena = arena };
    try b.push(words.addressWord(heir));
    try b.op(.selfdestruct);
    return b.code();
}

fn dupe(arena: Allocator, items: []const Command) Error![]const Command {
    return arena.dupe(Command, items);
}

/// A slot that no random command uses, to save a value over several transactions.
const saved: u256 = 0x7361766564;

/// Several transactions that conflict in a known way.
pub fn pattern(arena: Allocator, r: std.Random, scene: *const Scene) ![]const Action {
    const k = pick(r, u256, scene.keys);
    const x = 1 + r.uintLessThan(u8, 3);
    const save: Command = .{ .copy = .{ .a = k, .b = saved } };
    const restore: Command = .{ .copy = .{ .a = saved, .b = k } };
    const change: Command = .{ .add = .{ .a = k, .b = x } };
    const look: Command = .{ .show = k };
    var out: std.ArrayList(Action) = .empty;
    const Add = struct {
        fn one(a: Allocator, list: *std.ArrayList(Action), role: u8, items: []const Command) !void {
            try list.append(a, .{ .role = role, .script = try dupe(a, items) });
        }
    };
    switch (r.uintLessThan(u8, 10)) {
        // Write, read by somebody else, restore.
        0 => {
            try Add.one(arena, &out, 0, &.{ save, change });
            try Add.one(arena, &out, 1, &.{look});
            try Add.one(arena, &out, 0, &.{restore});
            try Add.one(arena, &out, 2, &.{look});
        },
        // The second write rolls back in a call frame.
        1 => {
            const inner = try dupe(arena, &.{ change, .{ .fail = 1 } });
            try Add.one(arena, &out, 0, &.{change});
            try Add.one(arena, &out, 1, &.{look});
            try Add.one(arena, &out, 0, &.{.{ .call = .{ .to = scene.actors[0], .script = inner } }});
        },
        // A write that rolls back with its transaction.
        2 => {
            try Add.one(arena, &out, 0, &.{ change, .{ .fail = 2 } });
            try Add.one(arena, &out, 1, &.{look});
            try Add.one(arena, &out, 0, &.{look});
        },
        // A value that changes and returns inside one transaction.
        3 => {
            const clear: Command = .{ .store = .{ .a = saved, .b = 0 } };
            try Add.one(arena, &out, 0, &.{ save, change, restore, clear });
            try Add.one(arena, &out, 1, &.{look});
            try Add.one(arena, &out, 2, &.{ save, change, restore, clear });
        },
        // The second transaction touches a new slot only after it saw the write of the first.
        4 => {
            const other = pick(r, u256, scene.keys);
            const gate: Command = .{ .gate = .{ .a = k, .b = x } };
            try Add.one(arena, &out, 0, &.{.{ .store = .{ .a = k, .b = x } }});
            try Add.one(arena, &out, 1, &.{ gate, .{ .add = .{ .a = other, .b = 1 } } });
            try Add.one(arena, &out, 2, &.{.{ .show = other }});
            try Add.one(arena, &out, 3, &.{ .{ .chase = .{ .a = k, .b = 1 } }, .{ .show = other } });
        },
        5 => try payments(arena, r, &out),
        6 => try pot(arena, scene, &out),
        7 => try birth(arena, r, scene, &out),
        8 => try ghost(arena, r, scene, &out),
        // Many increments of one slot.
        else => for (0..4) |role| try Add.one(arena, &out, @intCast(role), &.{ change, look }),
    }
    return out.items;
}

/// Money that is spent by the account that has just received it.
fn payments(arena: Allocator, r: std.Random, out: *std.ArrayList(Action)) !void {
    const value = @as(u256, 1) << (40 + r.uintLessThan(u8, 30));
    try out.append(arena, .{ .role = 0, .to = .{ .role = 1 }, .value = value });
    try out.append(arena, .{ .role = 1, .to = .{ .role = 2 }, .value = value / 2 });
    try out.append(arena, .{ .role = 2, .to = .{ .role = 0 }, .value = value / 4 });
    try out.append(arena, .{ .role = 3, .to = .{ .role = 1 }, .value = 1 });
}

/// Credits to one contract that nobody reads, then a reader, then a payment out of it.
fn pot(arena: Allocator, scene: *const Scene, out: *std.ArrayList(Action)) !void {
    for (0..3) |role| try out.append(arena, .{ .role = @intCast(role), .value = 100 + role });
    try out.append(arena, .{ .role = 3, .script = try dupe(arena, &.{.self}) });
    const send: Command = .{ .send = .{ .to = scene.others[0], .value = 150 } };
    try out.append(arena, .{ .role = 0, .script = try dupe(arena, &.{send}) });
    try out.append(arena, .{ .role = 1, .value = 7 });
}

/// A contract that several transactions look for, create, use and create again.
fn birth(arena: Allocator, r: std.Random, scene: *const Scene, out: *std.ArrayList(Action)) !void {
    const init = pick(r, []const u8, scene.inits);
    const salt = 1000 + r.uintLessThan(u16, 4);
    const child = create2Address(scene.actors[0], salt, init);
    const create: Command = .{ .create2 = .{ .word = salt, .init = init } };
    const inspect = [_]Command{ .{ .size = child }, .{ .peek = child }, .{ .hash = child } };
    const use: Command = .{ .call = .{ .to = child, .script = try script(arena, r, scene, 0) } };
    try out.append(arena, .{ .role = 1, .script = try dupe(arena, inspect[r.uintLessThan(usize, 3)..]) });
    try out.append(arena, .{ .role = 0, .script = try dupe(arena, &.{create}) });
    try out.append(arena, .{ .role = 2, .script = try dupe(arena, &.{ inspect[0], use }) });
    try out.append(arena, .{ .role = 3, .script = try dupe(arena, &.{ create, use }) });
}

/// An account that starts absent, holds money for a while and ends absent (EIP-6780).
fn ghost(arena: Allocator, r: std.Random, scene: *const Scene, out: *std.ArrayList(Action)) !void {
    const init = try destroyer(arena, pick(r, types.Address, scene.others));
    const salt = 2000 + r.uintLessThan(u16, 4);
    const place = create2Address(scene.actors[0], salt, init);
    const look = [_]Command{ .{ .balance = place }, .{ .hash = place } };
    try out.append(arena, .{ .role = 0, .to = .{ .address = place }, .value = 5 });
    try out.append(arena, .{ .role = 1, .script = try dupe(arena, look[r.uintLessThan(usize, 2)..]) });
    const vanish: Command = .{ .create2 = .{ .word = salt, .init = init } };
    try out.append(arena, .{ .role = 0, .script = try dupe(arena, &.{vanish}) });
    try out.append(arena, .{ .role = 2, .script = try dupe(arena, &look) });
}

const testing = std.testing;

test "CREATE2 addresses follow EIP-1014" {
    // Examples 1 and 5 of the EIP.
    var want: types.Address = undefined;
    _ = try std.fmt.hexToBytes(&want, "4D1A2e2bB4F88F0250f26Ffff098B0b30B26BF38");
    try testing.expectEqualSlices(u8, &want, &create2Address(@splat(0), 0, &.{0}));
    _ = try std.fmt.hexToBytes(&want, "E33C0C7F7df4809055C3ebA6c09CFe4BaF1BD9e0");
    try testing.expectEqualSlices(u8, &want, &create2Address(@splat(0), 0, &.{}));
}

test "scripts and patterns encode" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scene: Scene = .{
        .actors = &.{ @splat(1), @splat(2) },
        .others = &.{@splat(3)},
        .keys = &.{ 0, 1, 2 },
        .inits = &.{&.{0}},
    };
    var prng: std.Random.DefaultPrng = .init(1);
    var seen: std.EnumSet(Tag) = .initMany(&.{});
    for (0..500) |_| {
        const items = try script(arena, prng.random(), &scene, 2);
        for (items) |item| seen.insert(item);
        const data = try actor.encode(arena, items);
        try testing.expect(data.len >= 96 * items.len);
        for (try pattern(arena, prng.random(), &scene)) |action| try testing.expect(action.role < 4);
    }
    try testing.expectEqual(std.enums.values(Tag).len, seen.count());
}
