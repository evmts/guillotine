//! Runs one state-test case on an engine and judges the result against the fixture: outcome, reason
//! of a rejection, gas, logs hash, the whole post-state and the state root.
const std = @import("std");
const types = @import("types.zig");
const diff = @import("diff.zig");
const root = @import("eest_root.zig");
const case = @import("eest_case.zig");
const check = @import("fuzz_check.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Verdict = union(enum) {
    /// Everything that the fixture states is true.
    passed: types.Status,
    /// The engine said that it cannot run the transaction, and the state is unchanged.
    refused: check.Refusal,
    /// The property under test is not part of the engine's input. The engine did not run.
    outside: case.Outside,
    /// What differs, one line each.
    failed: []const u8,
};

/// Loads the pre-state of `item`, runs its transaction as a batch of one and compares.
pub fn judge(arena: Allocator, item: *const case.Case, subject: check.Subject) !Verdict {
    if (item.outside) |why| return .{ .outside = why };
    try subject.load(subject.context, item.accounts);
    const answer = try subject.execute(subject.context, arena, (&item.tx)[0..1], item.block);
    const state = try subject.dump(subject.context, arena);
    var text: Writer.Allocating = .init(arena);
    const w = &text.writer;
    const verdict: Verdict = switch (answer) {
        .refused => |refusal| .{ .refused = refusal },
        .receipts => |receipts| if (receipts.len == 1)
            .{ .passed = receipts[0].status }
        else
            .{ .failed = "the number of receipts is not 1\n" },
    };
    switch (verdict) {
        .refused => |refusal| {
            try refused(w, refusal);
            try states(w, item.accounts, state);
        },
        .passed => {
            const receipt = &answer.receipts[0];
            try outcome(w, item, receipt.status);
            try amounts(arena, w, &item.expect, receipt);
            try states(w, if (item.expect.invalid == null) item.expect.state else item.accounts, state);
            const hash = try root.state(arena, state);
            if (!std.mem.eql(u8, &hash, &item.expect.root)) {
                try w.print("state root: expected 0x{x}, actual 0x{x}\n", .{ &item.expect.root, &hash });
            }
        },
        else => {},
    }
    return if (text.written().len == 0) verdict else .{ .failed = text.written() };
}

fn refused(w: *Writer, refusal: check.Refusal) !void {
    if (refusal.tx != 0) try w.print("refused transaction {d} of a batch of one\n", .{refusal.tx});
    if (refusal.status.class() == .unsupported) return;
    try w.writeAll("refused with a status that is no refusal: ");
    try diff.writeStatus(w, refusal.status);
    try w.writeAll("\n");
}

fn outcome(w: *Writer, item: *const case.Case, status: types.Status) !void {
    if (item.mustRefuse()) try w.print("a {t} transaction ran, it must be refused\n", .{item.tx.kind});
    const class = status.class();
    if (item.expect.invalid) |reasons| {
        const known = status == .invalid or std.mem.indexOfScalar(types.Status, reasons, status) != null;
        if (class == .invalid and known) return;
        try w.writeAll("status: expected");
        for (reasons) |reason| try w.print(" {t}", .{reason});
    } else {
        const same = if (item.expect.succeeded) |ok| ok == (class == .success) else true;
        if (class != .invalid and same) return;
        try w.print("status: expected {s}", .{if (item.expect.succeeded orelse true) "success" else "revert or halt"});
    }
    try w.writeAll(", actual ");
    try diff.writeStatus(w, status);
    try w.writeAll("\n");
}

fn amounts(arena: Allocator, w: *Writer, expect: *const case.Expect, receipt: *const types.Receipt) !void {
    if (expect.gas_used) |gas| {
        if (gas != receipt.gas_used) try w.print("gas used: expected {d}, actual {d}\n", .{ gas, receipt.gas_used });
    }
    const hash = try root.logs(arena, receipt.logs);
    if (std.mem.eql(u8, &hash, &expect.logs)) return;
    try w.print("logs hash: expected 0x{x}, actual 0x{x} ({d} logs)\n", .{ &expect.logs, &hash, receipt.logs.len });
}

fn states(w: *Writer, expected: ?[]const types.Account, actual: []const types.Account) !void {
    var report: diff.Report = .{};
    diff.compareStates(&report, expected orelse return, actual);
    if (!report.equal()) try report.format(w);
}

const testing = std.testing;

/// Answers with fixed data.
const Script = struct {
    answer: check.Answer,
    state: []const types.Account,

    fn subject(self: *Script) check.Subject {
        return .{ .context = self, .load = &load, .execute = &execute, .dump = &dump };
    }
    fn load(_: *anyopaque, _: []const types.Account) anyerror!void {}
    fn execute(
        context: *anyopaque,
        _: Allocator,
        _: []const types.Transaction,
        _: types.Block,
    ) anyerror!check.Answer {
        return @as(*Script, @ptrCast(@alignCast(context))).answer;
    }
    fn dump(context: *anyopaque, _: Allocator) anyerror![]const types.Account {
        return @as(*Script, @ptrCast(@alignCast(context))).state;
    }
};

fn expectFailure(arena: Allocator, item: *const case.Case, script: Script, text: []const u8) !void {
    var copy = script;
    const verdict = try judge(arena, item, copy.subject());
    if (verdict != .failed) return error.TestNoFailure;
    try testing.expect(std.mem.indexOf(u8, verdict.failed, text) != null);
}

test "every property of the fixture is checked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = [_]types.Account{.{ .address = @splat(1), .balance = 5 }};
    const after = [_]types.Account{.{ .address = @splat(1), .balance = 4 }};
    var item: case.Case = .{
        .fork = .osaka,
        .block = .{},
        .accounts = &before,
        .tx = .{ .from = @splat(1), .to = @splat(2), .gas_limit = 1 },
        .expect = .{
            .succeeded = true,
            .gas_used = 7,
            .logs = try root.logs(arena, &.{}),
            .root = try root.state(arena, &after),
            .state = &after,
        },
    };
    const good: types.Receipt = .{ .status = .success, .gas_used = 7 };
    var script: Script = .{ .answer = .{ .receipts = &.{good} }, .state = &after };
    try testing.expectEqual(Verdict{ .passed = .success }, try judge(arena, &item, script.subject()));
    const log: types.Log = .{ .address = @splat(1), .topics = &.{}, .data = &.{} };
    const wrong = [_]struct { receipt: types.Receipt, text: []const u8 }{
        .{ .receipt = .{ .status = .halt, .gas_used = 7 }, .text = "expected success, actual halt" },
        .{ .receipt = .{ .status = .bad_nonce, .gas_used = 7 }, .text = "actual bad_nonce" },
        .{ .receipt = .{ .status = .success, .gas_used = 8 }, .text = "expected 7, actual 8" },
        .{ .receipt = .{ .status = .success, .gas_used = 7, .logs = &.{log} }, .text = "logs hash" },
    };
    for (wrong) |w| {
        const answer: check.Answer = .{ .receipts = &.{w.receipt} };
        try expectFailure(arena, &item, .{ .answer = answer, .state = &after }, w.text);
    }
    try expectFailure(arena, &item, .{ .answer = script.answer, .state = &before }, "balance");
    try expectFailure(arena, &item, .{ .answer = script.answer, .state = &before }, "state root");
    const refusal: check.Answer = .{ .refused = .{ .tx = 0, .status = .unsupported_tx } };
    script = .{ .answer = refusal, .state = &before };
    try testing.expectEqual(refusal.refused, (try judge(arena, &item, script.subject())).refused);
    try expectFailure(arena, &item, .{ .answer = refusal, .state = &after }, "balance");
    item.tx.kind = .blob;
    script = .{ .answer = .{ .receipts = &.{good} }, .state = &after };
    try expectFailure(arena, &item, script, "must be refused");
    item.tx.kind = .legacy;
    item.expect.invalid = &.{ .bad_balance, .bad_intrinsic };
    item.expect.root = try root.state(arena, &before);
    item.expect.gas_used = null;
    script = .{ .answer = .{ .receipts = &.{.{ .status = .bad_intrinsic }} }, .state = &before };
    try testing.expectEqual(Verdict{ .passed = .bad_intrinsic }, try judge(arena, &item, script.subject()));
    script = .{ .answer = .{ .receipts = &.{.{ .status = .bad_nonce }} }, .state = &before };
    try expectFailure(arena, &item, script, "expected bad_balance bad_intrinsic, actual bad_nonce");
}
