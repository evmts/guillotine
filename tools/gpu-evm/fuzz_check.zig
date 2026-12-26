//! Runs a plan on the engine under test and on a sequential reference and compares receipts and the
//! full state after every batch.
//!
//! The engine may refuse a batch. Then the state must be unchanged, the transactions before the
//! refused one must run without it, and the refused transaction must be refused again on the
//! state that they leave. The rest of the batch continues after it.
const std = @import("std");
const types = @import("types.zig");
const diff = @import("diff.zig");
const case = @import("fuzz_case.zig");

const Allocator = std.mem.Allocator;

/// Why the engine did not apply a batch.
pub const Refusal = struct { tx: u32, status: types.Status, detail: u32 = 0 };

/// What the engine under test says about one batch.
pub const Answer = union(enum) { receipts: []const types.Receipt, refused: Refusal };

/// The engine under test. `execute` applies the batch or refuses it as a whole.
pub const Subject = struct {
    context: *anyopaque,
    load: *const fn (*anyopaque, []const types.Account) anyerror!void,
    execute: *const fn (*anyopaque, Allocator, []const types.Transaction, types.Block) anyerror!Answer,
    dump: *const fn (*anyopaque, Allocator) anyerror![]const types.Account,
};

/// What went wrong.
pub const Kind = enum {
    /// Receipts or the state differ after a batch.
    result,
    /// A refused batch changed the state.
    refusal_changed_state,
    /// The refused index is outside the batch.
    refusal_index,
    /// A transaction was refused inside a batch, but runs on the state it should have seen.
    refusal_not_needed,
    /// A transaction before the refused one is refused too.
    refusal_not_first,
};

pub const Failure = struct {
    kind: Kind,
    batch: usize,
    refusal: ?Refusal = null,
    report: diff.Report = .{},
    /// The transactions that ran when the difference appeared.
    txs: []const types.Transaction = &.{},

    /// Writes the reason and the differences.
    pub fn format(self: *const Failure, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("batch {d} ({d} transactions): {t}\n", .{ self.batch, self.txs.len, self.kind });
        if (self.refusal) |refusal| {
            try w.print("  refused tx {d}: ", .{refusal.tx});
            try diff.writeStatus(w, refusal.status);
            try w.print(" detail {d}\n", .{refusal.detail});
        }
        try self.report.format(w);
    }
};

/// Counts over many plans.
pub const Stats = struct {
    batches: u64 = 0,
    txs: u64 = 0,
    gas: u64 = 0,
    logs: u64 = 0,
    /// Receipts by status.
    statuses: [128]u64 = @splat(0),
    /// Refused transactions by status.
    refused: [128]u64 = @splat(0),

    /// Adds the counts of another run.
    pub fn add(self: *Stats, other: *const Stats) void {
        self.batches += other.batches;
        self.txs += other.txs;
        self.gas += other.gas;
        self.logs += other.logs;
        for (&self.statuses, other.statuses) |*sum, n| sum.* += n;
        for (&self.refused, other.refused) |*sum, n| sum.* += n;
    }

    fn count(self: *Stats, receipts: []const types.Receipt) void {
        self.batches += 1;
        self.txs += receipts.len;
        for (receipts) |*receipt| {
            self.gas += receipt.gas_used;
            self.logs += receipt.logs.len;
            self.statuses[@min(@backingInt(receipt.status), self.statuses.len - 1)] += 1;
        }
    }
};

/// Runs `plan` and returns the first failure, or null. `reference` has the shape of
/// `gpu.ref.Reference`. All results live in `arena`.
pub fn check(arena: Allocator, plan: case.Plan, subject: Subject, reference: anytype, stats: *Stats) !?Failure {
    try subject.load(subject.context, plan.accounts);
    try reference.load(plan.accounts);
    var run: Run(@TypeOf(reference)) = .{
        .arena = arena,
        .block = plan.block,
        .subject = subject,
        .reference = reference,
        .stats = stats,
        .state = try diff.normalize(arena, plan.accounts),
    };
    for (plan.batches, 0..) |batch, n| {
        run.batch = n;
        if (try run.all(batch, false)) |failure| return failure;
    }
    return null;
}

fn Run(comptime Reference: type) type {
    return struct {
        arena: Allocator,
        block: types.Block,
        subject: Subject,
        reference: Reference,
        stats: *Stats,
        /// The state before the next batch.
        state: []const types.Account,
        batch: usize = 0,

        const Self = @This();

        /// Runs all transactions, in several batches when the engine refuses some of them.
        /// `clean` means that a refusal is a failure, because an earlier batch was refused only
        /// because of a later transaction.
        fn all(self: *Self, batch: []const types.Transaction, clean: bool) anyerror!?Failure {
            var txs = batch;
            while (txs.len > 0) {
                const answer = try self.subject.execute(self.subject.context, self.arena, txs, self.block);
                const refusal = switch (answer) {
                    .receipts => |receipts| return self.compare(txs, receipts),
                    .refused => |refusal| refusal,
                };
                if (try self.refused(txs, refusal)) |failure| return failure;
                if (clean and !isLimit(refusal)) return self.fail(.refusal_not_first, txs, refusal);
                if (try self.all(txs[0..refusal.tx], !isLimit(refusal))) |failure| return failure;
                if (try self.single(txs, refusal)) |failure| return failure;
                txs = txs[refusal.tx + 1 ..];
            }
            return null;
        }

        /// Runs the refused transaction alone, on the state it would have seen.
        fn single(self: *Self, txs: []const types.Transaction, refusal: Refusal) !?Failure {
            self.stats.refused[@min(@backingInt(refusal.status), self.stats.refused.len - 1)] += 1;
            if (txs.len == 1) return null;
            const alone = txs[refusal.tx..][0..1];
            switch (try self.subject.execute(self.subject.context, self.arena, alone, self.block)) {
                .receipts => |receipts| {
                    if (!isLimit(refusal)) return self.fail(.refusal_not_needed, txs, refusal);
                    return self.compare(alone, receipts);
                },
                .refused => |again| return self.refused(alone, again),
            }
        }

        fn refused(self: *Self, txs: []const types.Transaction, refusal: Refusal) !?Failure {
            if (refusal.tx >= txs.len) return self.fail(.refusal_index, txs, refusal);
            var failure = self.fail(.refusal_changed_state, txs, refusal);
            const state = try self.subject.dump(self.subject.context, self.arena);
            diff.compareStates(&failure.report, self.state, state);
            return if (failure.report.equal()) null else failure;
        }

        fn compare(self: *Self, txs: []const types.Transaction, receipts: []const types.Receipt) !?Failure {
            const want: diff.Execution = .{
                .receipts = try self.reference.execute(self.arena, txs, self.block),
                .state = try self.reference.dump(self.arena),
            };
            const state = try self.subject.dump(self.subject.context, self.arena);
            self.stats.count(want.receipts);
            self.state = want.state;
            var failure = self.fail(.result, txs, null);
            failure.report = diff.compare(want, .{ .receipts = receipts, .state = state });
            return if (failure.report.equal()) null else failure;
        }

        fn fail(self: *Self, kind: Kind, txs: []const types.Transaction, refusal: ?Refusal) Failure {
            return .{ .kind = kind, .batch = self.batch, .txs = txs, .refusal = refusal };
        }
    };
}

/// True when a lane limit is the reason. It depends on the other transactions of the group.
fn isLimit(refusal: Refusal) bool {
    return @backingInt(refusal.status) >= 96;
}

const testing = std.testing;

/// A small executor for tests: every transaction adds its value to the balance of the recipient.
/// It refuses blob transactions and can be told to do something wrong.
const Toy = struct {
    gpa: std.heap.ArenaAllocator,
    state: std.ArrayList(types.Account) = .empty,
    fault: enum { none, balance, refuse_early, change_on_refusal, refuse_large } = .none,

    fn load(self: *Toy, accounts: []const types.Account) !void {
        self.state.clearRetainingCapacity();
        try self.state.appendSlice(self.gpa.allocator(), accounts);
    }

    fn execute(self: *Toy, arena: Allocator, txs: []const types.Transaction, _: types.Block) ![]types.Receipt {
        const out = try arena.alloc(types.Receipt, txs.len);
        for (txs, out) |tx, *receipt| {
            receipt.* = .{ .status = .success, .gas_used = 21_000 };
            for (self.state.items) |*account| {
                if (std.mem.eql(u8, &account.address, &(tx.to orelse continue))) account.balance += tx.value;
            }
        }
        return out;
    }

    fn dump(self: *Toy, arena: Allocator) ![]types.Account {
        return diff.normalize(arena, self.state.items);
    }

    fn subject(self: *Toy) Subject {
        return .{ .context = self, .load = &loadAny, .execute = &executeAny, .dump = &dumpAny };
    }
    fn cast(context: *anyopaque) *Toy {
        return @ptrCast(@alignCast(context));
    }
    fn loadAny(context: *anyopaque, accounts: []const types.Account) anyerror!void {
        return cast(context).load(accounts);
    }
    fn dumpAny(context: *anyopaque, arena: Allocator) anyerror![]const types.Account {
        return cast(context).dump(arena);
    }
    fn executeAny(
        context: *anyopaque,
        arena: Allocator,
        txs: []const types.Transaction,
        block: types.Block,
    ) anyerror!Answer {
        const self = cast(context);
        if (self.fault == .refuse_large and txs.len > 2) return .{ .refused = .{ .tx = 1, .status = .unsupported_tx } };
        for (txs, 0..) |tx, i| {
            if (tx.kind != .blob) continue;
            if (self.fault == .change_on_refusal) self.state.items[0].balance += 1;
            const at: usize = if (self.fault == .refuse_early) i -| 1 else i;
            return .{ .refused = .{ .tx = @intCast(at), .status = .unsupported_tx } };
        }
        const receipts = try self.execute(arena, txs, block);
        if (self.fault == .balance) self.state.items[0].balance += 1;
        return .{ .receipts = receipts };
    }
};

test "refused transactions are removed and every kind of fault is found" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pay: types.Transaction = .{ .from = @splat(1), .to = @splat(2), .gas_limit = 21_000, .value = 5 };
    var blob = pay;
    blob.kind = .blob;
    const plan: case.Plan = .{
        .accounts = &.{ .{ .address = @splat(1), .balance = 9 }, .{ .address = @splat(2), .balance = 1 } },
        .batches = &.{ &.{ pay, pay, blob, pay, blob }, &.{pay}, &.{blob} },
    };
    var reference: Toy = .{ .gpa = .init(arena) };
    var toy: Toy = .{ .gpa = .init(arena) };
    var stats: Stats = .{};
    try testing.expectEqual(null, try check(arena, plan, toy.subject(), &reference, &stats));
    try testing.expectEqual(@as(u64, 4), stats.txs);
    try testing.expectEqual(@as(u64, 3), stats.refused[@backingInt(types.Status.unsupported_tx)]);
    try testing.expectEqual(@as(u256, 21), toy.state.items[1].balance);
    const Pair = struct { fault: @FieldType(Toy, "fault"), kind: Kind };
    for ([_]Pair{
        .{ .fault = .balance, .kind = .result },
        .{ .fault = .change_on_refusal, .kind = .refusal_changed_state },
        .{ .fault = .refuse_early, .kind = .refusal_not_needed },
        .{ .fault = .refuse_large, .kind = .refusal_not_needed },
    }) |pair| {
        toy.fault = pair.fault;
        const failure = (try check(arena, plan, toy.subject(), &reference, &stats)) orelse return error.TestNoFailure;
        try testing.expectEqual(pair.kind, failure.kind);
    }
}
