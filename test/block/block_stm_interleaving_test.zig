//! Deterministic interleavings of Block-STM incarnations.
//!
//! Each seed builds a small block of data-dependent transactions and advances
//! them one database operation at a time in a pseudo-random order, on one
//! thread, with the publish / validate / estimate protocol of
//! `src/block/scheduler.zig`. Every race a thread schedule could produce at
//! operation granularity is therefore replayable from its seed. The oracle is a
//! plain `Database` that runs the same transactions one after another.
//!
//! Two properties are checked:
//! - Wakeups: after every step, an executed row that no validation is queued for
//!   is not `.invalid`. A violation is a stale result nobody would look at again.
//! - Serializability: once no work is left, every transaction observed exactly
//!   what serial execution observes, and installing the rows gives the same state.

const std = @import("std");
const evm = @import("evm");

const testing = std.testing;
const Account = evm.Account;
const Database = evm.Database;
const MVMemory = evm.block.MVMemory;
const SpeculativeDb = evm.block.SpeculativeDb;

const max_rows = 6;
const max_ops = 9;
const slots = 3;
/// The last address is the block's beneficiary.
const addrs = [_][20]u8{ @splat(0x11), @splat(0x22), @splat(0xc0) };
const coinbase = addrs[2];

const Kind = enum {
    read_account,
    read_slot,
    read_code,
    has_storage,
    state_root,
    set_balance,
    set_slot,
    rewrite_slot,
    wipe,
    delete,
    deploy,
    adopt,
    snapshot,
    revert,
    commit,
};

const Op = struct {
    kind: Kind,
    addr: u8,
    slot: u8,
    value: u8,
    /// Run only when the values read so far have this parity.
    guard: ?u1,
    /// Add the values read so far to the value written.
    mixes: bool,
};

const Program = struct {
    ops: [max_ops]Op,
    len: usize,
    tip: u8,

    /// Small domains make equal values, withdrawn writes and wipes collide often.
    fn random(rnd: std.Random) Program {
        var program: Program = .{
            .ops = undefined,
            .len = rnd.intRangeAtMost(usize, 2, max_ops),
            .tip = rnd.uintLessThan(u8, 3),
        };
        const weights = [_]u8{ 6, 9, 2, 3, 1, 5, 9, 4, 2, 2, 2, 2, 3, 2, 1 };
        comptime if (weights.len != std.enums.values(Kind).len) @compileError("one weight per kind");
        for (program.ops[0..program.len]) |*op| op.* = .{
            .kind = @fromBackingInt(@intCast(rnd.weightedIndex(u8, &weights))),
            .addr = rnd.uintLessThan(u8, addrs.len),
            .slot = rnd.uintLessThan(u8, slots),
            .value = rnd.uintLessThan(u8, 3),
            .guard = if (rnd.uintLessThan(u8, 3) == 0) rnd.int(u1) else null,
            .mixes = rnd.boolean(),
        };
        return program;
    }
};

/// Bytecode 0 is plain code, 1 and 2 are EIP-7702 designators.
fn bytecode(index: u8, buffer: *[23]u8) []const u8 {
    if (index == 0) {
        buffer[0..3].* = .{ 0x60, 0x01, 0x00 };
        return buffer[0..3];
    }
    buffer[0..3].* = .{ 0xef, 0x01, 0x00 };
    buffer[3..].* = @splat(0x70 + index);
    return buffer;
}

/// Zero when no visible transaction stored code with this hash.
fn codeLength(db: anytype, hash: [32]u8) !u256 {
    const code = db.get_code(hash) catch |err| switch (err) {
        error.CodeNotFound => return 0,
        else => return err,
    };
    return code.len;
}

/// Progress of one transaction and everything it observed.
const Run = struct {
    pc: usize = 0,
    seen: u64 = 0,
    base_depth: usize = 0,
    trace: [max_ops]u256 = @splat(0),

    fn step(self: *Run, db: anytype, program: *const Program) !void {
        const op = program.ops[self.pc];
        const at = self.pc;
        self.pc += 1;
        if (op.guard) |parity| if (self.seen & 1 != parity) return;
        const addr = addrs[op.addr];
        const value: u256 = if (op.mixes) (op.value + self.seen) % 3 else op.value;
        var buffer: [23]u8 = undefined;
        const code = bytecode(op.value, &buffer);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(code, &hash, .{});
        const observed: u256 = switch (op.kind) {
            .read_account => observed: {
                const account = (try db.get_account(addr)) orelse break :observed 1;
                const target: u256 = if (account.delegated_address) |delegate| delegate.bytes[0] else 0;
                break :observed 2 + (account.balance << 1) + (@as(u256, account.code_hash[0]) << 64) + (target << 80);
            },
            .read_slot => try db.get_storage(addr, op.slot),
            .read_code => try codeLength(db, hash),
            .has_storage => @intFromBool(try db.has_storage(addr)),
            .state_root => std.mem.readInt(u256, &try db.get_state_root(), .big),
            .set_balance => {
                try db.set_balance(addr, value);
                return;
            },
            .set_slot => {
                try db.set_storage(addr, op.slot, value);
                return;
            },
            // A reentrancy lock: the slot ends where it started.
            .rewrite_slot => observed: {
                const old = try db.get_storage(addr, op.slot);
                try db.set_storage(addr, op.slot, old + 1);
                try db.set_storage(addr, op.slot, old);
                break :observed old;
            },
            .wipe => return db.clear_account_storage(addr),
            .delete => return db.delete_account(addr),
            .deploy => {
                _ = try db.set_code(code);
                return;
            },
            // Install code by hash, once some transaction has stored it. A
            // designator resolves to its delegate, also when a lower row stored it.
            .adopt => observed: {
                const length = try codeLength(db, hash);
                if (length == 0) break :observed 0;
                var account = (try db.get_account(addr)) orelse Account.zero();
                account.code_hash = hash;
                try db.set_account(addr, account);
                break :observed length;
            },
            .snapshot => {
                _ = try db.create_snapshot();
                return;
            },
            .revert => {
                if (db.snapshot_depth() > self.base_depth) db.revert_to_depth(db.snapshot_depth() - 1);
                return;
            },
            .commit => {
                if (db.snapshot_depth() > self.base_depth) db.commit_to_depth(db.snapshot_depth() - 1);
                return;
            },
        };
        self.trace[at] = observed;
        self.seen +%= @truncate(observed % 251);
    }
};

const Row = struct {
    status: enum { ready, running, publishing, executed } = .ready,
    incarnation: u32 = 0,
    published: bool = false,
    dirty: bool = false,
    run: Run = .{},
    /// Transactions that the last publication may have invalidated.
    affected: [2]u64 = @splat(0),
    /// The published incarnation, and the one that is executing.
    db: SpeculativeDb,
    next: SpeculativeDb,
};

const Coverage = struct { reexecuted: usize = 0, blocked: usize = 0, stale: usize = 0, pending: usize = 0 };

fn seedState(db: *Database) !void {
    try db.set_balance(addrs[0], 1);
    try db.set_balance(coinbase, 2);
    try db.set_storage(addrs[0], 0, 1);
    try db.set_storage(addrs[1], 1, 2);
}

/// Queue the validation of a published row and of every reader it affected.
fn wake(rows: []Row, alarms: *[2]std.atomic.Value(u64), first: u32, position: usize) void {
    const row = &rows[position];
    row.status = .executed;
    row.dirty = true;
    for (rows[position + 1 ..], first + position + 1..) |*reader, at| {
        const bit = @as(u64, 1) << @intCast(at % 64);
        if (row.affected[at / 64] & bit == 0) continue;
        _ = alarms[at / 64].fetchOr(bit, .seq_cst);
        if (reader.status == .executed or reader.status == .publishing) reader.dirty = true;
    }
}

fn checkSeed(seed: u64, coverage: *Coverage) !void {
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const count = rnd.intRangeAtMost(u32, 2, max_rows);
    // Odd seeds straddle the 64-row word boundary of the reader and tip bit sets.
    const first: u32 = if (seed % 2 == 1) 61 else 0;
    var programs: [max_rows]Program = undefined;
    for (programs[0..count]) |*program| program.* = .random(rnd);
    // Publishing values and waking their readers are separate steps in the
    // scheduler. Split seeds let other rows run in between. They carry no tips:
    // `SpeculativeDb.get_account` does not freeze the tips a beneficiary read
    // summed, so a second read inside that window can see a tip the first missed.
    const split = seed % 4 >= 2;
    if (split) for (programs[0..count]) |*program| {
        program.tip = 0;
    };

    var serial = Database.init(allocator);
    defer serial.deinit();
    try seedState(&serial);
    var expected: [max_rows]Run = @splat(.{});
    for (programs[0..count], expected[0..count]) |*program, *run| {
        while (run.pc < program.len) try run.step(&serial, program);
        serial.commit_to_depth(0);
        if (program.tip != 0) try serial.set_balance(coinbase, try serial.get_balance(coinbase) + program.tip);
    }

    var base = Database.init(allocator);
    defer base.deinit();
    try seedState(&base);
    var memory = MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(first + count);
    var storage: [max_rows]Row = undefined;
    const rows = storage[0..count];
    for (rows) |*row| row.* = .{
        .db = .start(allocator, &memory, &base, 0, coinbase),
        .next = .start(allocator, &memory, &base, 0, coinbase),
    };
    defer for (rows) |*row| {
        row.db.deinit();
        row.next.deinit();
    };
    var alarms: [2]std.atomic.Value(u64) = @splat(.init(0));

    var steps: usize = 0;
    while (true) : (steps += 1) {
        if (steps == 20_000) return error.ScheduleDidNotTerminate;
        var open: [max_rows]usize = undefined;
        var opened: usize = 0;
        for (rows, 0..) |*row, i| if (row.status != .executed or row.dirty) {
            open[opened] = i;
            opened += 1;
        };
        if (opened == 0) break;
        const i = open[rnd.uintLessThan(usize, opened)];
        const row = &rows[i];
        const index: u32 = first + @as(u32, @intCast(i));
        const bit = @as(u64, 1) << @intCast(index % 64);
        switch (row.status) {
            .ready => {
                row.next.reset(&memory, &base, index, coinbase);
                _ = alarms[index / 64].fetchAnd(~bit, .seq_cst);
                row.next.alarm = &alarms[index / 64];
                row.run = .{};
                row.status = .running;
            },
            .running => if (row.run.pc < programs[i].len) {
                row.run.step(&row.next, &programs[i]) catch |err| {
                    // The scheduler restarts or parks such an incarnation unpublished.
                    switch (row.next.failure orelse return err) {
                        error.Dependency => {
                            coverage.blocked += 1;
                            try testing.expect(row.next.dependency.? < index);
                        },
                        error.Stale => coverage.stale += 1,
                        else => return err,
                    }
                    row.status = .ready;
                };
            } else {
                row.next.commit_to_depth(0);
                if (programs[i].tip != 0) try row.next.deferReward(programs[i].tip);
                row.affected = @splat(0);
                try row.next.publish(index, row.incarnation, if (row.published) &row.db else null, &row.affected);
                std.mem.swap(SpeculativeDb, &row.next, &row.db);
                row.published = true;
                if (split) row.status = .publishing else wake(rows, &alarms, first, i);
            },
            .publishing => wake(rows, &alarms, first, i),
            .executed => {
                row.dirty = false;
                switch (try row.db.validate()) {
                    .valid => {},
                    .pending => coverage.pending += 1,
                    .invalid => {
                        row.db.markEstimate();
                        row.incarnation += 1;
                        row.status = .ready;
                        coverage.reexecuted += 1;
                    },
                }
            },
        }
        // A publication that has not woken its readers yet still owes them one.
        for (rows) |*other| {
            if (other.status == .publishing) break;
        } else for (rows) |*settled| if (settled.status == .executed and !settled.dirty) {
            if (try settled.db.validate() == .invalid) return error.LostWakeup;
        };
    }

    for (rows, expected[0..count]) |*row, run| {
        try testing.expectEqual(SpeculativeDb.Verdict.valid, try row.db.validate());
        try testing.expectEqualSlices(u256, &run.trace, &row.run.trace);
    }
    for (rows) |*row| try row.db.commit(&base);
    for (addrs) |addr| {
        try testing.expectEqualDeep(try serial.get_account(addr), try base.get_account(addr));
        for (0..slots) |slot| {
            try testing.expectEqual(try serial.get_storage(addr, slot), try base.get_storage(addr, slot));
        }
    }
    try testing.expectEqual(try serial.get_state_root(), try base.get_state_root());
}

test "Block-STM deterministic interleavings never strand a stale row and match serial execution" {
    var coverage: Coverage = .{};
    for (0..4000) |seed| {
        checkSeed(seed, &coverage) catch |err| {
            std.debug.print("Block-STM interleaving seed {d} failed\n", .{seed});
            return err;
        };
    }
    // The corpus is worth nothing if the rows never race.
    try testing.expect(coverage.reexecuted > 2000);
    try testing.expect(coverage.blocked > 2000);
    try testing.expect(coverage.stale > 500);
    try testing.expect(coverage.pending > 200);
}

test "Block-STM publishes a slot restored to its pre-block value across a storage wipe" {
    const allocator = testing.allocator;
    const addr = addrs[0];
    // The wipe is the writer's own, or that of a lower transaction.
    for ([_]bool{ true, false }) |own| {
        var base = Database.init(allocator);
        defer base.deinit();
        try base.set_storage(addr, 1, 5);
        var memory = MVMemory.init(allocator);
        defer memory.deinit();
        try memory.reset(3);
        var affected = [_]u64{0};

        var lower = SpeculativeDb.start(allocator, &memory, &base, 0, coinbase);
        defer lower.deinit();
        if (!own) try lower.clear_account_storage(addr);
        try lower.publish(0, 0, null, &affected);

        var writer = SpeculativeDb.start(allocator, &memory, &base, 1, coinbase);
        defer writer.deinit();
        try testing.expectEqual(@as(u256, if (own) 5 else 0), try writer.get_storage(addr, 1));
        if (own) try writer.clear_account_storage(addr);
        try writer.set_storage(addr, 1, 5);
        try writer.publish(1, 0, null, &affected);

        // Hiding the write as a no-op would leave only the wipe visible.
        var reader = SpeculativeDb.start(allocator, &memory, &base, 2, coinbase);
        defer reader.deinit();
        try testing.expectEqual(5, try reader.get_storage(addr, 1));
    }
}

test "Block-STM publishes a beneficiary that spends exactly the tips below it" {
    const allocator = testing.allocator;
    var base = Database.init(allocator);
    defer base.deinit();
    try base.set_balance(coinbase, 5);
    var memory = MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(3);
    var affected = [_]u64{0};

    var tipper = SpeculativeDb.start(allocator, &memory, &base, 0, coinbase);
    defer tipper.deinit();
    try tipper.deferReward(3);
    try tipper.publish(0, 0, null, &affected);

    // 5 + 3 - 3 equals the pre-block account, but the write absorbs the tip.
    var spender = SpeculativeDb.start(allocator, &memory, &base, 1, coinbase);
    defer spender.deinit();
    const held = try spender.get_balance(coinbase);
    try testing.expectEqual(8, held);
    try spender.set_balance(coinbase, held - 3);
    try spender.publish(1, 0, null, &affected);

    var reader = SpeculativeDb.start(allocator, &memory, &base, 2, coinbase);
    defer reader.deinit();
    try testing.expectEqual(5, try reader.get_balance(coinbase));
    try tipper.commit(&base);
    try spender.commit(&base);
    try testing.expectEqual(5, try base.get_balance(coinbase));
}

test "Block-STM withdraws the estimate of a write that became a no-op" {
    const allocator = testing.allocator;
    const addr = addrs[0];
    var base = Database.init(allocator);
    defer base.deinit();
    try base.set_storage(addr, 1, 5);
    var memory = MVMemory.init(allocator);
    defer memory.deinit();
    try memory.reset(2);
    var affected = [_]u64{0};

    var first = SpeculativeDb.start(allocator, &memory, &base, 0, coinbase);
    defer first.deinit();
    _ = try first.get_storage(addr, 1);
    try first.set_storage(addr, 1, 6);
    try first.publish(0, 0, null, &affected);
    first.markEstimate();

    var second = SpeculativeDb.start(allocator, &memory, &base, 0, coinbase);
    defer second.deinit();
    _ = try second.get_storage(addr, 1);
    try second.set_storage(addr, 1, 5);
    try second.publish(0, 1, &first, &affected);

    // A left-over estimate would park every later reader for the whole block.
    var reader = SpeculativeDb.start(allocator, &memory, &base, 1, coinbase);
    defer reader.deinit();
    try testing.expectEqual(5, try reader.get_storage(addr, 1));
    try testing.expectEqual(null, reader.dependency);
    try testing.expectEqual(SpeculativeDb.Verdict.valid, try reader.validate());
}
