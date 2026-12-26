//! The pre-state of a generated case: block, users, contracts and init codes.
const std = @import("std");
const types = @import("types.zig");
const assembler = @import("fuzz_asm.zig");
const actor = @import("fuzz_actor.zig");
const words = @import("fuzz_words.zig");
const program = @import("fuzz_program.zig");
const script = @import("fuzz_script.zig");
const case = @import("fuzz_case.zig");

const Allocator = std.mem.Allocator;
const Random = std.Random;
const chance = words.chance;
const pick = words.pick;

/// How many of each thing a case holds. With `miner` the coinbase is the first user.
pub const Shape = struct { users: u32, actors: u32, programs: u32, miner: bool = false };

/// An account without code that sends transactions.
pub const User = struct {
    address: types.Address,
    balance: u256,
    /// Nonce of the next transaction.
    nonce: u64,
    first_nonce: u64,
};

pub const World = struct {
    fork: types.Fork,
    block: types.Block,
    users: []User,
    contracts: []const case.Contract,
    scene: script.Scene,
    programs: []const types.Address,
};

/// Generates a pre-state.
pub fn generate(arena: Allocator, r: Random, fork: types.Fork, shape: Shape) !World {
    var block = try makeBlock(arena, r);
    const users = try makeUsers(arena, r, block.base_fee, shape.users);
    if (shape.miner) block.coinbase = users[0].address;
    const actors = try addresses(arena, r, @max(shape.actors, 1));
    const programs = try addresses(arena, r, shape.programs);
    const scene: script.Scene = .{
        .actors = actors,
        .others = try makeOthers(arena, r, users, block.coinbase),
        .keys = &.{ 0, 1, 2, 3 },
        .inits = undefined,
    };
    var world: program.World = .{
        .fork = fork,
        .targets = try std.mem.concat(arena, types.Address, &.{ actors, programs }),
        .others = scene.others,
        .keys = try makeKeys(arena, r),
    };
    world.inits = try makeInits(arena, r, &world);
    const contracts = try arena.alloc(case.Contract, actors.len + programs.len);
    const body = try actor.program(arena);
    for (contracts, 0..) |*contract, i| {
        const is_actor = i < actors.len;
        contract.* = .{
            .address = if (is_actor) actors[i] else programs[i - actors.len],
            .nonce = if (chance(r, 12)) pick(r, u64, &.{ 0, 5, std.math.maxInt(u64) - 1, std.math.maxInt(u64) }) else 1,
            .balance = if (r.boolean()) r.uintLessThan(u32, 100_000) else 0,
            .insts = if (is_actor) body else try program.generate(arena, r, &world, 4 + r.uintLessThan(u32, 40)),
            .storage = try makeStorage(arena, r, if (is_actor) scene.keys else world.keys),
        };
    }
    var out: World = .{
        .fork = fork,
        .block = block,
        .users = users,
        .contracts = contracts,
        .scene = scene,
        .programs = programs,
    };
    out.scene.inits = world.inits;
    return out;
}

fn addresses(arena: Allocator, r: Random, count: u32) ![]types.Address {
    const out = try arena.alloc(types.Address, count);
    for (out) |*address| address.* = words.address(r);
    return out;
}

fn makeBlock(arena: Allocator, r: Random) !types.Block {
    const number: u64 = switch (r.uintLessThan(u8, 4)) {
        0 => 1,
        1 => 100 + r.uintLessThan(u64, 1000),
        else => r.int(u64) >> r.uintLessThan(u6, 40),
    };
    const hashes = try arena.alloc(types.Hash, @intCast(@min(number, pick(r, u64, &.{ 0, 1, 5, 256 }))));
    for (hashes) |*hash| r.bytes(hash);
    return .{
        .coinbase = words.address(r),
        .number = number,
        .timestamp = r.int(u64) >> r.uintLessThan(u6, 40),
        .gas_limit = pick(r, u64, &.{ 30_000_000, 60_000_000, 60_000_000, 200_000_000, 1_500_000 }),
        .base_fee = pick(r, u64, &.{ 0, 1, 7, 1_000_000_000, r.int(u64) }),
        .blob_base_fee = if (r.boolean()) 1 else r.int(u64),
        .prevrandao = words.word(r),
        .chain_id = pick(r, u64, &.{ 1, 1, r.int(u32), r.int(u64) }),
        .hashes = hashes,
    };
}

fn makeUsers(arena: Allocator, r: Random, base_fee: u256, count: u32) ![]User {
    const users = try arena.alloc(User, @max(count, 1));
    for (users) |*user| {
        const rich = (base_fee + (1 << 34)) << 36;
        const poor = base_fee * r.uintLessThan(u32, 200_000) + r.uintLessThan(u32, 1000);
        const nonce: u64 = switch (r.uintLessThan(u8, 64)) {
            0 => std.math.maxInt(u64) - r.uintLessThan(u64, 3),
            1...16 => r.uintLessThan(u64, 300),
            else => 0,
        };
        user.* = .{
            .address = words.address(r),
            .balance = if (chance(r, 24)) poor else rich,
            .nonce = nonce,
            .first_nonce = nonce,
        };
    }
    return users;
}

/// Accounts that programs look at and pay. The coinbase makes a batch serial, so it is rare.
fn makeOthers(arena: Allocator, r: Random, users: []const User, coinbase: types.Address) ![]types.Address {
    var out: std.ArrayList(types.Address) = .empty;
    try out.appendSlice(arena, try addresses(arena, r, 2));
    for (0..3) |_| try out.append(arena, users[r.uintLessThan(usize, users.len)].address);
    if (chance(r, 24)) try out.append(arena, coinbase);
    if (chance(r, 40)) try out.append(arena, words.numbered(1 + r.uintLessThan(u16, 20)));
    return out.items;
}

fn makeKeys(arena: Allocator, r: Random) ![]u256 {
    const keys = try arena.alloc(u256, 2 + r.uintLessThan(usize, 5));
    for (keys, 0..) |*key, i| key.* = if (r.boolean()) i else words.word(r);
    return keys;
}

fn makeStorage(arena: Allocator, r: Random, keys: []const u256) ![]types.Slot {
    var out: std.ArrayList(types.Slot) = .empty;
    for (keys, 0..) |key, i| {
        if (std.mem.indexOfScalar(u256, keys[0..i], key) != null) continue;
        const value = if (r.boolean()) r.uintLessThan(u8, 4) else words.word(r);
        if (r.boolean() and value != 0) try out.append(arena, .{ .key = key, .value = value });
    }
    return out.items;
}

/// Init codes that deploy, fail or do something else first.
fn makeInits(arena: Allocator, r: Random, world: *const program.World) ![]const []const u8 {
    const small = struct {
        fn code(a: Allocator, random: Random, w: *const program.World) ![]const u8 {
            return assembler.assemble(a, try program.generate(a, random, w, 3 + random.uintLessThan(u32, 12)));
        }
    }.code;
    const fixed = [_][]const u8{
        &.{},
        // Returns one byte 0xef (EIP-3541).
        &.{ 0x60, 0xef, 0x5f, 0x53, 0x60, 1, 0x5f, 0xf3 },
        // Returns 24577 zero bytes, one more than EIP-170 allows.
        &.{ 0x61, 0x60, 0x01, 0x5f, 0xf3 },
        // Reverts with 32 bytes.
        &.{ 0x60, 42, 0x5f, 0x52, 0x60, 32, 0x5f, 0xfd },
        // Writes two slots, then deploys "00".
        &.{ 0x60, 5, 0x5f, 0x55, 0x60, 7, 0x60, 1, 0x55, 0x60, 1, 0x5f, 0xf3 },
        // Deploys no code.
        &.{ 0x5f, 0x5f, 0xf3 },
    };
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, &fixed);
    try out.append(arena, try script.destroyer(arena, pick(r, types.Address, world.others)));
    const runtime = try actor.code(arena);
    for (0..2) |_| try out.append(arena, try actor.deployer(arena, runtime));
    for (0..3) |_| try out.append(arena, try actor.deployer(arena, try small(arena, r, world)));
    for (0..3) |_| try out.append(arena, try small(arena, r, world));
    return out.items;
}
