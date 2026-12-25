//! Random programs on the compiled tier and on the sequential CPU reference: receipts and the whole
//! state must be equal. All programs of a scene share one unit, so a scene costs one run of the
//! Metal compiler.
//!
//!     GE_LINK=.scratch/ref/libguillotine_ref.dylib tools/gpu-evm/dev.sh test tests/jit_fuzz.zig \
//!         shaders/exec_interp.metal shaders/settle.metal
//!
//! GE_JIT_SEED and GE_JIT_COUNT choose other scenes, GE_JIT_PROGRAMS their size.
const std = @import("std");
const gpu = @import("gpu");

const Allocator = std.mem.Allocator;
const types = gpu.types;
const fuzz = gpu.fuzz;

fn setting(name: [*:0]const u8, default: u32) u32 {
    const text = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(u32, std.mem.span(text), 0) catch default;
}

const Scene = struct { plan: fuzz.case.Plan, programs: []const types.Address };

const forks = [_]types.Fork{ .osaka, .prague, .osaka, .cancun };
const sizes = [_]usize{ 0, 0, 3, 4, 31, 32, 36, 64, 68, 100, 200, 300 };
const limits = [_]u64{ 22_000, 30_000, 60_000, 100_000, 300_000, 1_000_000 };

/// A state with random programs, and batches of calls to them.
fn build(arena: Allocator, seed: u64, count: u32) !Scene {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const programs = try arena.alloc(types.Address, count);
    for (programs) |*address| address.* = fuzz.words.address(r);
    const users = try arena.alloc(types.Address, 64);
    for (users) |*address| address.* = fuzz.words.address(r);
    const keys = try arena.alloc(u256, 6);
    for (keys, 0..) |*key, i| key.* = if (i < 4) i else fuzz.words.word(r);
    const world: fuzz.program.World = .{
        .fork = forks[seed % forks.len],
        .targets = programs,
        .others = &.{ fuzz.words.address(r), users[0], users[1], fuzz.words.numbered(4) },
        .keys = keys,
        .inits = &.{ &.{}, &.{ 0x60, 1, 0x5f, 0xf3 }, &.{ 0x60, 42, 0x5f, 0x52, 0x60, 32, 0x5f, 0xfd } },
    };
    var accounts: std.ArrayList(types.Account) = .empty;
    for (users) |address| try accounts.append(arena, .{ .address = address, .balance = 1 << 100 });
    for (programs) |address| {
        const insts = try fuzz.program.generate(arena, r, &world, 3 + r.uintLessThan(u32, 30));
        var storage: std.ArrayList(types.Slot) = .empty;
        // Boundary-biased random words can repeat fixed keys. Preserve all PRNG
        // draws for seed replay, but enter only the first value for each slot.
        for (keys) |key| {
            if (!r.boolean()) continue;
            const value = if (r.boolean()) 1 + @as(u256, r.int(u8)) else fuzz.words.word(r) | 1;
            for (storage.items) |slot| {
                if (slot.key == key) break;
            } else try storage.append(arena, .{ .key = key, .value = value });
        }
        try accounts.append(arena, .{
            .address = address,
            .nonce = 1,
            .balance = if (r.boolean()) r.int(u16) else 0,
            .code = try fuzz.assembler.assemble(arena, insts),
            .storage = storage.items,
        });
    }
    var batches: [3][]const types.Transaction = undefined;
    for (&batches, 0..) |*batch, nonce| batch.* = try calls(arena, r, users, programs, nonce);
    return .{ .programs = programs, .plan = .{
        .fork = world.fork,
        .block = .{
            .coinbase = fuzz.words.address(r),
            .number = 1000,
            .timestamp = 1_700_000_000,
            .base_fee = 7,
            .prevrandao = fuzz.words.word(r),
        },
        .accounts = try gpu.diff.normalize(arena, accounts.items),
        .batches = try arena.dupe([]const types.Transaction, &batches),
    } };
}

/// Two transactions per user.
fn calls(
    arena: Allocator,
    r: std.Random,
    users: []const types.Address,
    programs: []const types.Address,
    batch: usize,
) ![]const types.Transaction {
    const txs = try arena.alloc(types.Transaction, 2 * users.len);
    for (txs, 0..) |*tx, i| {
        const data = try arena.alloc(u8, sizes[r.uintLessThan(usize, sizes.len)]);
        r.bytes(data);
        if (r.boolean()) for (0..data.len / 32) |k| {
            std.mem.writeInt(u256, data[data.len % 32 + 32 * k ..][0..32], fuzz.words.word(r), .big);
        };
        tx.* = .{
            .from = users[i % users.len],
            .to = programs[r.uintLessThan(usize, programs.len)],
            .nonce = 2 * batch + i / users.len,
            .gas_limit = limits[r.uintLessThan(usize, limits.len)],
            .max_fee = 10,
            .value = if (r.uintLessThan(u8, 4) == 0) r.int(u16) else 0,
            .data = data,
        };
    }
    return txs;
}

/// Runs a scene. False when the results differ; the difference and the programs are printed.
fn agrees(gpa: Allocator, seed: u64, count: u32, totals: *fuzz.subject.Totals) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scene = try build(arena, seed, count);
    var engine: fuzz.subject.Gpu = try .init(gpa, .{ .engine = .compiled, .fork = scene.plan.fork });
    defer engine.deinit();
    var reference: gpu.ref.Reference = try .init(gpa, scene.plan.fork);
    defer reference.deinit();
    var stats: fuzz.check.Stats = .{};
    const failure = try fuzz.check.check(arena, scene.plan, engine.subject(), &reference, &stats);
    totals.add(engine.totals);
    const bad = failure orelse return true;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("seed {d}, {d} programs, {t}\n", .{ seed, count, scene.plan.fork });
    try bad.format(w);
    if (bad.report.first()) |first| if (first.tx) |index| {
        const tx = bad.txs[index];
        try w.print("transaction {d} calls {x}, gas {d}, value {d}, data {x}\n", .{
            index, tx.to.?, tx.gas_limit, tx.value, tx.data,
        });
        for (scene.plan.accounts) |account| {
            if (!std.mem.eql(u8, &account.address, &tx.to.?)) continue;
            try fuzz.assembler.disassemble(w, account.code);
        }
    };
    std.debug.print("{s}\n", .{out.written()});
    return false;
}

test "random programs" {
    const gpa = std.testing.allocator;
    const first = setting("GE_JIT_SEED", 1);
    const count = setting("GE_JIT_COUNT", 4);
    const programs = setting("GE_JIT_PROGRAMS", 24);
    var totals: fuzz.subject.Totals = .{};
    var failures: u32 = 0;
    for (first..first + count) |seed| {
        if (!try agrees(gpa, seed, programs, &totals)) failures += 1;
    }
    std.debug.print("seeds {d}..{d}: {d} failures, {d} compiled, {d} interpreted, {d} retries, {d} rounds\n", .{
        first, first + count - 1, failures, totals.compiled, totals.interpreted, totals.retries, totals.rounds,
    });
    try std.testing.expectEqual(@as(u32, 0), failures);
    try totals.requireCoverage(.compiled);
}

test "compiled scenes seed each storage key at most once" {
    for (1..33) |seed| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const scene = try build(arena.allocator(), seed, 24);
        for (scene.plan.accounts) |account| {
            for (account.storage, 0..) |slot, i| {
                for (account.storage[0..i]) |prior| {
                    errdefer std.debug.print("duplicate slot in seed {d}\n", .{seed});
                    try std.testing.expect(prior.key != slot.key);
                }
            }
        }
    }
}
