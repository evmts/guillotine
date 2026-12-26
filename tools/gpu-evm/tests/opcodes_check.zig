//! Expectation tables: programs with the status, the gas and the output that the specification asks
//! for. Every case runs on the device next to the other cases with its own gas limit, with exactly
//! enough gas and with one gas less. Then it runs alone, and receipts and state are compared with the
//! CPU executor.
const std = @import("std");
const gpu = @import("gpu");
const types = gpu.types;
const assemble = @import("opcodes_asm.zig").assemble;
const hosts = @import("opcodes_host.zig");
const Serial = @import("opcodes_serial.zig").Serial;

const lasting = std.heap.smp_allocator;

/// The kernels: the file that GE_METALLIB names, or the library this test was built with.
pub fn kernels() ![]const u8 {
    const path = std.c.getenv("GE_METALLIB") orelse return @embedFile("metallib");
    const file = std.c.fopen(path, "rb") orelse return error.FileNotFound;
    defer _ = std.c.fclose(file);
    var bytes: std.ArrayList(u8) = .empty;
    while (true) {
        try bytes.ensureUnusedCapacity(lasting, 1 << 20);
        const room = bytes.unusedCapacitySlice();
        const n = std.c.fread(room.ptr, 1, room.len, file);
        if (n == 0) return bytes.items;
        bytes.items.len += n;
    }
}

pub const sender_base: u160 = 0x5e4de4_0000_0000;
pub const target_base: u160 = 0xc0de_0000_0000;
pub const all_forks = [_]types.Fork{ .cancun, .prague, .osaka };

/// Gas of `RET` with nothing in memory: PUSH0 MSTORE PUSH1 PUSH0 RETURN and one word of memory.
pub const ret: u64 = 13;

pub fn address(value: u160) types.Address {
    var out: types.Address = undefined;
    std.mem.writeInt(u160, &out, value, .big);
    return out;
}

const hashes: [256]types.Hash = make: {
    @setEvalBranchQuota(100_000);
    var out: [256]types.Hash = undefined;
    for (&out, 0..) |*h, i| std.mem.writeInt(u256, h, blockHash(999 - i), .big);
    break :make out;
};
/// The hash of a block as `block` declares it.
pub fn blockHash(number: u256) u256 {
    return 0xb10c << 240 | number;
}
pub const block: types.Block = .{
    .coinbase = address(0xc01ba5e),
    .number = 1000,
    .timestamp = 1_700_000_000,
    .gas_limit = 60_000_000,
    .base_fee = 7,
    .blob_base_fee = 3,
    .prevrandao = 0xa11ce << 200 | 0xb0b,
    .chain_id = 1,
    .hashes = &hashes,
};
/// Price of every transaction: base fee 7 and a tip of 3.
pub const price: u256 = 10;

/// An account that all cases of a table share. No case may change it for another one.
pub const Contract = struct {
    at: u160,
    code: []const u8 = "",
    nonce: u64 = 1,
    balance: u256 = 0,
    storage: []const types.Slot = &.{},
};

pub const Want = struct {
    /// Program of the recipient, or init code of a creation transaction. See opcodes_asm.zig.
    code: []const u8 = "",
    create: bool = false,
    /// Another recipient than the account with `code`.
    to: ?u160 = null,
    data: []const u8 = &.{},
    /// Calldata as a program, instead of `data`.
    payload: ?[]const u8 = null,
    value: u256 = 0,
    /// Of the recipient before the transaction.
    balance: u256 = 0,
    nonce: u64 = 1,
    storage: []const types.Slot = &.{},
    access: []const types.Access = &.{},
    /// Gas limit without the intrinsic gas.
    limit: u64 = 1_000_000,

    status: types.Status = .success,
    /// Gas without the intrinsic gas and before the refund. Null: only the CPU knows.
    gas: ?u64 = null,
    /// Refund counter before the cap of EIP-3529.
    refund: u64 = 0,
    /// The output is this word.
    word: ?u256 = null,
    out: ?[]const u8 = null,
    logs: ?usize = null,
    /// Also run with exactly enough gas and with one gas less.
    edge: bool = true,
};

pub const Options = struct {
    caps: hosts.Caps = .{},
    /// Compare with the CPU executor.
    reference: bool = true,
    block: types.Block = block,
};

var open_hosts: [3]?*hosts.Host = @splat(null);
var open_references: [3]?gpu.ref.Reference = @splat(null);

/// The host of a fork. It lives until the process ends, because pipelines take long to build.
pub fn hostOf(fork: types.Fork) !*hosts.Host {
    const entry = &open_hosts[@backingInt(fork)];
    if (entry.*) |host| return host;
    const host = try lasting.create(hosts.Host);
    errdefer lasting.destroy(host);
    host.* = try .init(lasting, try kernels(), fork, 0);
    entry.* = host;
    return host;
}

pub fn referenceOf(fork: types.Fork) !*gpu.ref.Reference {
    const entry = &open_references[@backingInt(fork)];
    if (entry.* == null) entry.* = try .init(lasting, fork);
    return &entry.*.?;
}

/// Gas that a transaction pays before it runs, without the calldata floor.
pub fn intrinsic(tx: *const types.Transaction) u64 {
    var gas: u64 = 21_000;
    for (tx.data) |byte| gas += if (byte == 0) 4 else 16;
    if (tx.to == null) gas += 32_000 + 2 * ((tx.data.len + 31) / 32);
    for (tx.access_list) |entry| gas += 2400 + 1900 * entry.keys.len;
    return gas;
}

const Table = struct {
    arena: std.mem.Allocator,
    fork: types.Fork,
    world: []const types.Account,
    /// Sender and recipient of every case.
    pairs: []const [2]types.Account,
    txs: []const types.Transaction,
    wants: []const Want,
    options: Options,
    failures: usize = 0,

    fn build(arena: std.mem.Allocator, fork: types.Fork, world: []const Contract, wants: []const Want) !Table {
        const shared = try arena.alloc(types.Account, world.len);
        for (shared, world) |*account, c| account.* = .{
            .address = address(c.at),
            .nonce = c.nonce,
            .balance = c.balance,
            .code = try assemble(arena, c.code),
            .storage = c.storage,
        };
        const pairs = try arena.alloc([2]types.Account, wants.len);
        const txs = try arena.alloc(types.Transaction, wants.len);
        for (wants, pairs, txs, 0..) |want, *pair, *tx, i| {
            const code = try assemble(arena, want.code);
            const from = address(sender_base + i);
            const at = address(target_base + i);
            pair[0] = .{ .address = from, .balance = 1 << 100 };
            pair[1] = .{ .address = at, .balance = want.balance, .nonce = want.nonce, .storage = want.storage };
            if (!want.create) pair[1].code = code;
            tx.* = .{
                .kind = .dynamic_fee,
                .from = from,
                .to = if (want.create) null else if (want.to) |to| address(to) else at,
                .gas_limit = 0,
                .max_fee = price,
                .priority_fee = price - block.base_fee,
                .value = want.value,
                .data = if (want.create) code else if (want.payload) |text| try assemble(arena, text) else want.data,
                .access_list = want.access,
            };
            tx.gas_limit = @max(intrinsic(tx) + want.limit, gpu.fuzz.batch.intrinsic(tx, fork));
        }
        return .{
            .arena = arena,
            .fork = fork,
            .world = shared,
            .pairs = pairs,
            .txs = txs,
            .wants = wants,
            .options = .{},
        };
    }

    fn fail(self: *Table, i: usize, comptime text: []const u8, args: anytype) void {
        self.failures += 1;
        const code = self.wants[i].code;
        const shown = code[0..@min(code.len, 600)];
        std.debug.print("\n{t} case {d} \"{s}\": " ++ text ++ "\n", .{ self.fork, i, shown } ++ args);
    }

    /// Runs every case as its own group in one dispatch, `gas[i]` is the gas limit of case i.
    fn together(self: *Table, host: *hosts.Host, limits: []const u64) !void {
        const txs = try self.arena.dupe(types.Transaction, self.txs);
        for (txs, limits) |*tx, limit| tx.gas_limit = limit;
        const groups = try self.arena.alloc(u32, txs.len);
        @memset(groups, 1);
        try host.run(.{ .txs = txs, .groups = groups, .block = self.options.block }, self.options.caps);
    }

    fn expectations(self: *Table, host: *hosts.Host) ![]?u64 {
        const limits = try self.arena.alloc(u64, self.txs.len);
        for (limits, self.txs) |*limit, tx| limit.* = tx.gas_limit;
        try self.together(host, limits);
        const exact = try self.arena.alloc(?u64, self.txs.len);
        for (exact, self.wants, self.txs, 0..) |*limit, want, *tx, i| {
            const r = host.raw(i);
            const spent = r.gas_used + r.gas_refund;
            limit.* = if (want.edge and r.status == 1) spent else null;
            if (r.status != @backingInt(want.status)) {
                self.fail(i, "status {d} detail {x}, not {t}", .{ r.status, r.detail, want.status });
                continue;
            }
            const before = intrinsic(tx);
            if (want.gas) |gas| if (spent != before + gas) {
                self.fail(i, "gas {d}, not {d}", .{ @as(i64, spent) - @as(i64, @intCast(before)), gas });
            };
            const refund = @min(want.refund, spent / 5);
            if (want.gas != null and r.gas_refund != refund) self.fail(i, "refund {d}, not {d}", .{ r.gas_refund, refund });
            if (want.logs) |logs| if (r.log_count != logs) self.fail(i, "{d} logs, not {d}", .{ r.log_count, logs });
            try self.outputs(host, i, want);
        }
        return exact;
    }

    fn outputs(self: *Table, host: *hosts.Host, i: usize, want: Want) !void {
        const got = host.output(i);
        var word: [32]u8 = undefined;
        if (want.word) |value| std.mem.writeInt(u256, &word, value, .big);
        const expected = want.out orelse if (want.word != null) &word else return;
        if (!std.mem.eql(u8, got, expected)) self.fail(i, "output {x}\n  not {x}", .{ got, expected });
    }

    /// Exactly enough gas gives the same output, one less runs out of gas.
    fn edges(self: *Table, host: *hosts.Host, exact: []const ?u64) !void {
        const before = try self.arena.alloc([]const u8, self.txs.len);
        for (before, 0..) |*out, i| out.* = try self.arena.dupe(u8, host.output(i));
        const limits = try self.arena.alloc(u64, self.txs.len);
        for (0..2) |less| {
            for (limits, exact, self.txs) |*limit, enough, *tx| {
                const floor = gpu.fuzz.batch.intrinsic(tx, self.fork);
                limit.* = @max(if (enough) |n| n - less else tx.gas_limit, floor);
            }
            try self.together(host, limits);
            for (exact, limits, before, 0..) |enough, limit, out, i| {
                if ((enough orelse continue) != limit + less) continue;
                const r = host.raw(i);
                if (less == 0 and (r.status != 1 or !std.mem.eql(u8, out, host.output(i)))) {
                    self.fail(i, "exactly enough gas ({d}): status {d}", .{ limit, r.status });
                }
                if (less == 1 and r.status != @backingInt(types.Status.out_of_gas)) {
                    self.fail(i, "one gas less ({d}): status {d}", .{ limit, r.status });
                }
            }
        }
    }

    /// Runs every case alone and compares everything with the CPU executor.
    fn alone(self: *Table, host: *hosts.Host) !void {
        var serial: Serial = .{ .host = host, .caps = self.options.caps };
        serial.caps.lanes = 32;
        const reference = try referenceOf(self.fork);
        var scratch = std.heap.ArenaAllocator.init(lasting);
        defer scratch.deinit();
        var stats: gpu.fuzz.check.Stats = .{};
        for (self.pairs, self.txs, 0..) |*pair, *tx, i| {
            _ = scratch.reset(.retain_capacity);
            const arena = scratch.allocator();
            const accounts = try std.mem.concat(arena, types.Account, &.{ pair, self.world });
            const plan: gpu.fuzz.case.Plan = .{
                .fork = self.fork,
                .block = self.options.block,
                .accounts = try gpu.diff.normalize(arena, accounts),
                .batches = &.{tx[0..1]},
            };
            const found = try gpu.fuzz.check.check(arena, plan, serial.subject(), reference, &stats);
            if (found) |*failure| self.fail(i, "differs from the CPU\n{f}", .{failure});
        }
    }
};

/// Checks a table on one fork.
pub fn check(fork: types.Fork, world: []const Contract, wants: []const Want) !void {
    return checkWith(fork, world, wants, .{});
}

pub fn checkWith(fork: types.Fork, world: []const Contract, wants: []const Want, options: Options) !void {
    var arena_state = std.heap.ArenaAllocator.init(lasting);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var table = try Table.build(arena, fork, world, wants);
    table.options = options;
    const host = try hostOf(fork);
    const accounts = try std.mem.concat(arena, types.Account, &.{
        table.world, @as([]const types.Account, @ptrCast(table.pairs)),
    });
    try host.state.load(accounts);
    const exact = try table.expectations(host);
    try table.edges(host, exact);
    if (options.reference) try table.alone(host);
    if (table.failures != 0) return error.TestFailed;
}

/// Checks a table on every fork.
pub fn checkAll(world: []const Contract, wants: []const Want) !void {
    for (all_forks) |fork| try check(fork, world, wants);
}
