//! Generates a test case from a seed: a pre-state and batches of transactions.
const std = @import("std");
const types = @import("types.zig");
const actor = @import("fuzz_actor.zig");
const words = @import("fuzz_words.zig");
const script = @import("fuzz_script.zig");
const worlds = @import("fuzz_world.zig");
const case = @import("fuzz_case.zig");

const Allocator = std.mem.Allocator;
const chance = words.chance;
const pick = words.pick;

/// What most transactions of a case do.
pub const Profile = enum { mixed, conflict, program, transfer, money, create };

pub const Options = struct {
    fork: types.Fork = .osaka,
    /// Null picks one from the seed.
    profile: ?Profile = null,
};

const Action = enum { transfer, script, pattern, program, create };

/// Weights of the actions and sizes, by profile. `tight` and `miner` are chances out of 256: a user has
/// about as much money as it needs, and the coinbase is a user that sends.
const Plan = struct {
    weights: [5]u8,
    users: u32,
    actors: u32,
    programs: u32,
    txs: u32,
    tight: u16 = 24,
    miner: u16 = 24,
};

fn plan(profile: Profile) Plan {
    return switch (profile) {
        .mixed => .{ .weights = .{ 4, 5, 2, 8, 1 }, .users = 20, .actors = 3, .programs = 8, .txs = 60 },
        .conflict => .{ .weights = .{ 2, 8, 5, 0, 0 }, .users = 16, .actors = 3, .programs = 0, .txs = 80 },
        .program => .{ .weights = .{ 1, 0, 0, 14, 1 }, .users = 60, .actors = 1, .programs = 30, .txs = 120 },
        .transfer => .{ .weights = .{ 14, 1, 1, 0, 0 }, .users = 120, .actors = 1, .programs = 0, .txs = 400 },
        .money => .{
            .weights = .{ 12, 2, 3, 0, 0 },
            .users = 40,
            .actors = 2,
            .programs = 0,
            .txs = 200,
            .tight = 180,
            .miner = 100,
        },
        .create => .{ .weights = .{ 1, 1, 1, 2, 10 }, .users = 10, .actors = 2, .programs = 3, .txs = 24 },
    };
}

/// Generates a case. The same seed and options always give the same case.
pub fn generate(arena: Allocator, seed: u64, options: Options) !case.Case {
    const prng = try arena.create(std.Random.DefaultPrng);
    prng.* = .init(seed);
    const r = prng.random();
    const common = [_]Profile{ .mixed, .conflict, .program };
    const drawn = pick(r, Profile, &(common ++ common ++ common ++ [_]Profile{ .transfer, .money, .money, .create }));
    const chosen = plan(options.profile orelse drawn);
    const shape: worlds.Shape = .{
        .users = 1 + r.uintLessThan(u32, chosen.users),
        .actors = 1 + r.uintLessThan(u32, chosen.actors),
        .programs = if (chosen.programs == 0) 0 else 1 + r.uintLessThan(u32, chosen.programs),
        .miner = chance(r, chosen.miner),
    };
    const world = try worlds.generate(arena, r, options.fork, shape);
    var g: Gen = .{
        .arena = arena,
        .r = r,
        .world = world,
        .weights = chosen.weights,
        .spoil_rate = if (chance(r, 40)) 100 else 8,
    };
    const txs = 1 + r.uintLessThan(u32, chosen.txs);
    while (g.steps.items.len < txs) try g.action();
    for (world.users) |*user| {
        if (chance(r, chosen.tight)) g.tighten(user);
    }
    const users = try arena.alloc(types.Account, world.users.len);
    for (world.users, users) |user, *account| account.* = .{
        .address = user.address,
        .nonce = user.first_nonce,
        .balance = user.balance,
    };
    return .{
        .seed = seed,
        .fork = options.fork,
        .block = world.block,
        .users = users,
        .contracts = world.contracts,
        .steps = g.steps.items,
    };
}

/// Gas that a transaction must buy: the intrinsic gas or the calldata floor (EIP-7623).
pub fn intrinsic(tx: *const types.Transaction, fork: types.Fork) u64 {
    var tokens: u64 = 0;
    for (tx.data) |byte| tokens += if (byte == 0) 1 else 4;
    var gas: u64 = 21_000 + 4 * tokens;
    if (tx.to == null) gas += 32_000 + 2 * ((tx.data.len + 31) / 32);
    for (tx.access_list) |entry| gas += 2400 + 1900 * entry.keys.len;
    const floor: u64 = if (fork == .cancun) 0 else 21_000 + 10 * tokens;
    return @max(gas, floor);
}

/// What a sender must own before the transaction.
fn cost(tx: *const types.Transaction) u256 {
    return (tx.max_fee *| tx.gas_limit) +| tx.value;
}

/// What a sender owns less after the transaction. Exact for a plain transfer to an account without code.
fn spent(tx: *const types.Transaction, fork: types.Fork, base_fee: u256) u256 {
    const gas = if (tx.data.len == 0 and tx.to != null) intrinsic(tx, fork) else tx.gas_limit;
    const price = if (tx.kind == .dynamic_fee) @min(tx.max_fee, base_fee +| tx.priority_fee) else tx.max_fee;
    return (price *| gas) +| tx.value;
}

const Gen = struct {
    arena: Allocator,
    r: std.Random,
    world: worlds.World,
    weights: [5]u8,
    spoil_rate: u16,
    steps: std.ArrayList(case.Step) = .empty,
    sender: usize = 0,

    fn less(g: *Gen, n: u32) u32 {
        return g.r.uintLessThan(u32, n);
    }

    fn action(g: *Gen) !void {
        if (!chance(g.r, 80)) g.sender = g.r.uintLessThan(usize, g.world.users.len);
        const kind: Action = @fromBackingInt(@intCast(g.r.weightedIndex(u8, &g.weights)));
        switch (kind) {
            .transfer => try g.transfer(),
            .script => {
                const items = try script.script(g.arena, g.r, &g.world.scene, 2);
                const to = pick(g.r, types.Address, g.world.scene.actors);
                try g.emit(to, g.small(), try actor.encode(g.arena, items), g.scriptGas());
            },
            .pattern => try g.pattern(),
            .program => {
                const to = pick(g.r, types.Address, g.world.programs);
                const data = try words.bytes(g.r, g.arena, words.length(g.r));
                try g.emit(to, g.small(), data, g.programGas());
            },
            .create => {
                const init = pick(g.r, []const u8, g.world.scene.inits);
                try g.emit(null, g.small(), init, g.programGas());
            },
        }
    }

    /// Gives a user the money that one of its transactions needs, minus what the user receives before it.
    fn tighten(g: *Gen, user: *worlds.User) void {
        var own: u32 = 0;
        for (g.steps.items) |*step| own += @intFromBool(std.mem.eql(u8, &step.tx.from, &user.address));
        if (own == 0) return;
        const target = g.less(own);
        var seen: u32 = 0;
        var out: u256 = 0;
        var in: u256 = 0;
        for (g.steps.items) |*step| {
            const tx = &step.tx;
            if (std.mem.eql(u8, &tx.from, &user.address)) {
                if (seen == target) {
                    out +|= cost(tx);
                    break;
                }
                seen += 1;
                out +|= spent(tx, g.world.fork, g.world.block.base_fee);
            }
            const to = tx.to orelse continue;
            if (std.mem.eql(u8, &to, &user.address)) in +|= tx.value;
        }
        const need = out -| in;
        user.balance = switch (g.less(5)) {
            0, 1 => need,
            2 => need -| 1,
            3 => need +| 1,
            else => need +| g.less(1000),
        };
    }

    fn small(g: *Gen) u256 {
        return if (chance(g.r, 60)) g.less(1000) else 0;
    }

    fn scriptGas(g: *Gen) u64 {
        return if (chance(g.r, 16)) g.less(60_000) else 150_000 + g.less(400_000);
    }

    fn programGas(g: *Gen) u64 {
        return switch (g.less(16)) {
            0 => g.less(100),
            1, 2 => g.less(5000),
            3, 4 => g.less(60_000),
            5, 6 => g.less(1_500_000),
            else => 100_000 + g.less(300_000),
        };
    }

    fn transfer(g: *Gen) !void {
        const users = g.world.users;
        const scene = &g.world.scene;
        const to = switch (g.less(16)) {
            0...6 => users[g.r.uintLessThan(usize, users.len)].address,
            7...9 => users[0].address,
            10, 11 => words.address(g.r),
            12 => pick(g.r, types.Address, scene.others),
            13 => if (g.less(12) == 0) g.world.block.coinbase else pick(g.r, types.Address, scene.others),
            else => pick(g.r, types.Address, scene.actors),
        };
        const value = switch (g.less(6)) {
            0 => 0,
            1 => 1,
            2 => users[g.sender].balance >> @intCast(g.less(200)),
            else => g.less(1_000_000),
        };
        const extra = if (g.r.boolean()) 0 else g.less(30_000);
        try g.emit(to, value, &.{}, extra);
    }

    /// The transactions of a pattern stay in order. Others may come between them.
    fn pattern(g: *Gen) !void {
        const first = g.r.uintLessThan(usize, g.world.users.len);
        const scene = &g.world.scene;
        for (try script.pattern(g.arena, g.r, scene)) |item| {
            if (chance(g.r, 60)) try g.transfer();
            g.sender = (first + item.role) % g.world.users.len;
            const to = switch (item.to) {
                .actor => |n| scene.actors[n % scene.actors.len],
                .role => |role| g.world.users[(first + role) % g.world.users.len].address,
                .address => |address| address,
            };
            const gas = if (item.script.len == 0 and item.to != .actor) 0 else g.scriptGas();
            try g.emit(to, item.value, try actor.encode(g.arena, item.script), gas);
        }
    }

    fn emit(g: *Gen, to: ?types.Address, value: u256, data: []const u8, extra: u64) !void {
        const user = &g.world.users[g.sender];
        var tx: types.Transaction = .{
            .from = user.address,
            .to = to,
            .nonce = user.nonce,
            .gas_limit = 0,
            .value = value,
            .data = data,
        };
        g.fees(&tx);
        if (chance(g.r, 24)) {
            tx.access_list = try g.accessList();
            if (tx.kind == .legacy) tx.kind = .access_list;
        }
        tx.gas_limit = intrinsic(&tx, g.world.fork) + extra;
        const valid = if (chance(g.r, g.spoil_rate)) try g.spoil(&tx) else true;
        if (valid) user.nonce +|= 1;
        const cut = g.less(50) == 0;
        try g.steps.append(g.arena, .{ .tx = tx, .cut = cut });
    }

    fn fees(g: *Gen, tx: *types.Transaction) void {
        const base: u256 = g.world.block.base_fee;
        tx.kind = pick(g.r, types.Kind, &.{ .legacy, .access_list, .dynamic_fee, .dynamic_fee });
        tx.max_fee = base + switch (g.less(4)) {
            0 => 0,
            1 => 1,
            2 => g.less(1000),
            else => base / 2 + g.less(1 << 30),
        };
        if (tx.kind != .dynamic_fee) return;
        const tip: u256 = g.r.int(u64) >> g.r.int(u6);
        tx.priority_fee = if (chance(g.r, 40)) tx.max_fee else @min(tip, tx.max_fee);
    }

    fn accessList(g: *Gen) ![]types.Access {
        const list = try g.arena.alloc(types.Access, 1 + g.less(4));
        const scene = &g.world.scene;
        for (list) |*entry| {
            const keys = try g.arena.alloc(u256, g.less(4));
            for (keys) |*key| key.* = if (chance(g.r, 200)) pick(g.r, u256, scene.keys) else words.word(g.r);
            const from = switch (g.less(4)) {
                0 => scene.others,
                1 => if (g.world.programs.len > 0) g.world.programs else scene.actors,
                else => scene.actors,
            };
            entry.* = .{ .address = pick(g.r, types.Address, from), .keys = keys };
        }
        return list;
    }

    /// Breaks one validation rule. Returns true when the transaction is valid all the same.
    fn spoil(g: *Gen, tx: *types.Transaction) !bool {
        const block = &g.world.block;
        const least = intrinsic(tx, g.world.fork);
        switch (g.less(28)) {
            0, 1 => tx.nonce +|= 1 + g.less(3),
            2, 3 => tx.nonce = if (tx.nonce > 0) tx.nonce - 1 else 1,
            4 => tx.value = @as(u256, std.math.maxInt(u256)) - g.less(2),
            5, 6 => tx.value = g.world.users[g.sender].balance,
            7, 8 => {
                if (block.base_fee == 0) return true;
                tx.max_fee = block.base_fee - 1;
                tx.priority_fee = 0;
            },
            9, 10 => {
                tx.kind = .dynamic_fee;
                tx.priority_fee = tx.max_fee + 1;
            },
            11, 12, 13 => tx.gas_limit = least - 1 - g.less(100),
            14, 15 => tx.gas_limit = block.gas_limit + 1,
            16 => {
                tx.gas_limit = (1 << 24) + 1;
                return g.world.fork != .osaka and tx.gas_limit <= block.gas_limit;
            },
            17, 18, 19 => {
                const contract = g.world.contracts[g.r.uintLessThan(usize, g.world.contracts.len)];
                tx.from = contract.address;
                tx.nonce = contract.nonce;
            },
            20 => tx.nonce = std.math.maxInt(u64),
            21 => {
                if (g.less(4) > 0) return true;
                const data = try g.arena.alloc(u8, 49_153);
                @memset(data, 0);
                tx.to = null;
                tx.data = data;
                tx.gas_limit = intrinsic(tx, g.world.fork) + 100_000;
            },
            22 => {
                if (g.less(8) > 0) return true;
                tx.kind = if (g.r.boolean()) .blob else .set_code;
            },
            else => tx.gas_limit = g.less(21_000),
        }
        return false;
    }
};

const testing = std.testing;

test "a case depends only on the seed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (0..60) |seed| {
        for (std.enums.values(Profile)) |profile| {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            const options: Options = .{ .fork = @fromBackingInt(@intCast(seed % 3)), .profile = profile };
            const one = try generate(arena, seed, options);
            const two = try generate(arena, seed, options);
            try testing.expectEqualDeep(try one.accounts(arena), try two.accounts(arena));
            try testing.expectEqualDeep(one.steps, two.steps);
            try testing.expect(one.steps.len > 0);
            try testing.expect((try one.accounts(arena)).len >= one.contracts.len + 1);
        }
    }
}

test "tight users can pay exactly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var exact: u32 = 0;
    for (0..40) |seed| {
        const item = try generate(arena, seed, .{ .profile = .money });
        for (item.users) |*user| {
            for (item.steps) |*step| {
                if (!std.mem.eql(u8, &step.tx.from, &user.address)) continue;
                exact += @intFromBool(cost(&step.tx) == user.balance);
                break;
            }
        }
    }
    try testing.expect(exact > 20);
}

test "intrinsic gas" {
    var tx: types.Transaction = .{ .from = @splat(1), .to = @splat(2), .gas_limit = 0 };
    try testing.expectEqual(@as(u64, 21_000), intrinsic(&tx, .osaka));
    tx.data = &.{ 0, 1 };
    try testing.expectEqual(@as(u64, 21_020), intrinsic(&tx, .cancun));
    try testing.expectEqual(@as(u64, 21_050), intrinsic(&tx, .prague));
    tx.to = null;
    tx.access_list = &.{.{ .address = @splat(3), .keys = &.{ 1, 2 } }};
    try testing.expectEqual(@as(u64, 21_020 + 32_000 + 2 + 2400 + 3800), intrinsic(&tx, .osaka));
}
