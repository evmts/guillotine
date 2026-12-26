//! Compares two executions of one batch: receipts in transaction order, then the full post-state.
//!
//! Statuses compare by class. The exact reason is compared as well when both sides report one;
//! `.halt` and `.invalid` mean that an engine does not expose the reason.
const std = @import("std");
const types = @import("types.zig");

const Writer = std.Io.Writer;

/// What one engine reports for a batch. `state` is sorted by address and every storage list by
/// key. `normalize` establishes that order for data from other sources.
pub const Execution = struct {
    receipts: []const types.Receipt = &.{},
    state: []const types.Account = &.{},
};

/// The part of a receipt or an account that differs.
pub const Field = enum {
    receipt_count,
    status,
    gas_used,
    gas_refund,
    output,
    created,
    log_count,
    log_address,
    log_topics,
    log_data,
    state_order,
    account_missing,
    account_extra,
    nonce,
    balance,
    code,
    storage,
};

/// One side of a difference.
pub const Value = union(enum) {
    none,
    count: u64,
    word: u256,
    status: types.Status,
    address: types.Address,
    bytes: []const u8,
    words: []const u256,
};

/// One difference between the expected and the actual execution.
pub const Difference = struct {
    field: Field,
    /// Transaction index. Null for a difference of the post-state.
    tx: ?u32 = null,
    /// Index of the log inside the receipt.
    log: ?u32 = null,
    /// Account of a post-state difference.
    address: ?types.Address = null,
    /// Storage key of a post-state difference.
    key: ?u256 = null,
    expected: Value = .none,
    actual: Value = .none,

    /// Writes one line without a line break.
    pub fn format(self: Difference, w: *Writer) Writer.Error!void {
        if (self.tx) |tx| try w.print("tx {d}", .{tx}) else try w.writeAll("state");
        if (self.log) |log| try w.print(" log {d}", .{log});
        if (self.address) |address| try w.print(" 0x{x}", .{&address});
        try w.print(" {t}", .{self.field});
        if (self.key) |key| try w.print(" 0x{x}", .{key});
        if (self.expected == .bytes and self.actual == .bytes) {
            return writeBytes(w, self.expected.bytes, self.actual.bytes);
        }
        try w.writeAll(": expected ");
        try writeValue(w, self.expected);
        try w.writeAll(", actual ");
        try writeValue(w, self.actual);
    }
};

fn writeValue(w: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .none => try w.writeAll("nothing"),
        .count => |n| try w.print("{d}", .{n}),
        .word => |n| try w.print("0x{x}", .{n}),
        .status => |status| try writeStatus(w, status),
        .address => |address| try w.print("0x{x}", .{&address}),
        .bytes => |bytes| try writeWindow(w, bytes, 0),
        .words => |words| {
            try w.writeAll("[");
            for (words, 0..) |word, i| try w.print("{s}0x{x}", .{ if (i == 0) "" else ", ", word });
            try w.writeAll("]");
        },
    }
}

/// Writes the name of a status, or its number when it has no name.
pub fn writeStatus(w: *Writer, status: types.Status) Writer.Error!void {
    if (std.enums.tagName(types.Status, status)) |name| return w.writeAll(name);
    try w.print("status {d}", .{@backingInt(status)});
}

const window = 32;

fn writeWindow(w: *Writer, bytes: []const u8, from: usize) Writer.Error!void {
    const start = @min(from, bytes.len);
    const end = @min(start + window, bytes.len);
    try w.print("0x{x}{s} ({d} bytes)", .{ bytes[start..end], if (end < bytes.len) ".." else "", bytes.len });
}

fn writeBytes(w: *Writer, expected: []const u8, actual: []const u8) Writer.Error!void {
    const at = std.mem.indexOfDiff(u8, expected, actual) orelse return w.writeAll(": equal");
    try w.print(" at byte {d}: expected ", .{at});
    try writeWindow(w, expected, at);
    try w.writeAll(", actual ");
    try writeWindow(w, actual, at);
}

/// The differences of one comparison. The first `items.len` are kept, all of them are counted.
/// The values point into the two executions.
pub const Report = struct {
    items: [12]Difference = undefined,
    total: usize = 0,

    /// The kept differences, receipts first.
    pub fn kept(self: *const Report) []const Difference {
        return self.items[0..@min(self.total, self.items.len)];
    }

    /// True when nothing differs.
    pub fn equal(self: *const Report) bool {
        return self.total == 0;
    }

    /// The first difference, or null.
    pub fn first(self: *const Report) ?Difference {
        return if (self.total == 0) null else self.items[0];
    }

    fn add(self: *Report, difference: Difference) void {
        if (self.total < self.items.len) self.items[self.total] = difference;
        self.total += 1;
    }

    /// Writes one line per kept difference.
    pub fn format(self: *const Report, w: *Writer) Writer.Error!void {
        for (self.kept()) |difference| try w.print("  {f}\n", .{difference});
        const hidden = self.total - self.kept().len;
        if (hidden > 0) try w.print("  and {d} more differences\n", .{hidden});
    }
};

/// Compares receipts and post-state.
pub fn compare(expected: Execution, actual: Execution) Report {
    var report: Report = .{};
    compareReceipts(&report, expected.receipts, actual.receipts);
    compareStates(&report, expected.state, actual.state);
    return report;
}

/// Adds the differences of two receipt lists to `report`.
pub fn compareReceipts(report: *Report, expected: []const types.Receipt, actual: []const types.Receipt) void {
    if (expected.len != actual.len) {
        report.add(.{
            .field = .receipt_count,
            .expected = .{ .count = expected.len },
            .actual = .{ .count = actual.len },
        });
    }
    const n = @min(expected.len, actual.len);
    for (expected[0..n], actual[0..n], 0..) |*want, *got, i| compareReceipt(report, @intCast(i), want, got);
}

/// True when two statuses agree: the same class, and the same reason when both sides name one.
pub fn sameStatus(expected: types.Status, actual: types.Status) bool {
    if (expected.class() != actual.class()) return false;
    if (vague(expected) or vague(actual)) return true;
    return expected == actual;
}

fn vague(status: types.Status) bool {
    return status == .halt or status == .invalid;
}

fn compareReceipt(report: *Report, tx: u32, want: *const types.Receipt, got: *const types.Receipt) void {
    if (!sameStatus(want.status, got.status)) report.add(.{
        .field = .status,
        .tx = tx,
        .expected = .{ .status = want.status },
        .actual = .{ .status = got.status },
    });
    compareCount(report, tx, .gas_used, want.gas_used, got.gas_used);
    compareCount(report, tx, .gas_refund, want.gas_refund, got.gas_refund);
    if (!std.mem.eql(u8, want.output, got.output)) report.add(.{
        .field = .output,
        .tx = tx,
        .expected = .{ .bytes = want.output },
        .actual = .{ .bytes = got.output },
    });
    if (!sameAddress(want.created, got.created)) report.add(.{
        .field = .created,
        .tx = tx,
        .expected = if (want.created) |a| .{ .address = a } else .none,
        .actual = if (got.created) |a| .{ .address = a } else .none,
    });
    compareLogs(report, tx, want.logs, got.logs);
}

fn sameAddress(want: ?types.Address, got: ?types.Address) bool {
    const a = want orelse return got == null;
    const b = got orelse return false;
    return std.mem.eql(u8, &a, &b);
}

fn compareCount(report: *Report, tx: u32, field: Field, want: u64, got: u64) void {
    if (want == got) return;
    report.add(.{ .field = field, .tx = tx, .expected = .{ .count = want }, .actual = .{ .count = got } });
}

fn compareLogs(report: *Report, tx: u32, want: []const types.Log, got: []const types.Log) void {
    compareCount(report, tx, .log_count, want.len, got.len);
    const n = @min(want.len, got.len);
    for (want[0..n], got[0..n], 0..) |a, b, i| {
        const log: u32 = @intCast(i);
        if (!std.mem.eql(u8, &a.address, &b.address)) report.add(.{
            .field = .log_address,
            .tx = tx,
            .log = log,
            .expected = .{ .address = a.address },
            .actual = .{ .address = b.address },
        });
        if (!std.mem.eql(u256, a.topics, b.topics)) report.add(.{
            .field = .log_topics,
            .tx = tx,
            .log = log,
            .expected = .{ .words = a.topics },
            .actual = .{ .words = b.topics },
        });
        if (!std.mem.eql(u8, a.data, b.data)) report.add(.{
            .field = .log_data,
            .tx = tx,
            .log = log,
            .expected = .{ .bytes = a.data },
            .actual = .{ .bytes = b.data },
        });
    }
}

/// Adds the differences of two sorted states to `report`.
pub fn compareStates(report: *Report, expected: []const types.Account, actual: []const types.Account) void {
    checkOrder(report, expected);
    checkOrder(report, actual);
    var i: usize = 0;
    var j: usize = 0;
    while (i < expected.len or j < actual.len) {
        const order: std.math.Order = if (i == expected.len) .gt else if (j == actual.len) .lt else //
            std.mem.order(u8, &expected[i].address, &actual[j].address);
        switch (order) {
            .lt => {
                report.add(.{ .field = .account_missing, .address = expected[i].address });
                i += 1;
            },
            .gt => {
                report.add(.{ .field = .account_extra, .address = actual[j].address });
                j += 1;
            },
            .eq => {
                compareAccount(report, &expected[i], &actual[j]);
                i += 1;
                j += 1;
            },
        }
    }
}

fn checkOrder(report: *Report, state: []const types.Account) void {
    for (state, 0..) |*account, i| {
        if (i > 0 and std.mem.order(u8, &state[i - 1].address, &account.address) != .lt) {
            return report.add(.{ .field = .state_order, .address = account.address });
        }
        for (account.storage, 0..) |slot, k| {
            if (k > 0 and account.storage[k - 1].key >= slot.key) {
                return report.add(.{ .field = .state_order, .address = account.address, .key = slot.key });
            }
        }
    }
}

fn compareAccount(report: *Report, want: *const types.Account, got: *const types.Account) void {
    const address = want.address;
    if (want.nonce != got.nonce) report.add(.{
        .field = .nonce,
        .address = address,
        .expected = .{ .count = want.nonce },
        .actual = .{ .count = got.nonce },
    });
    if (want.balance != got.balance) report.add(.{
        .field = .balance,
        .address = address,
        .expected = .{ .word = want.balance },
        .actual = .{ .word = got.balance },
    });
    if (!std.mem.eql(u8, want.code, got.code)) report.add(.{
        .field = .code,
        .address = address,
        .expected = .{ .bytes = want.code },
        .actual = .{ .bytes = got.code },
    });
    var i: usize = 0;
    var j: usize = 0;
    while (i < want.storage.len or j < got.storage.len) {
        const left = if (i < want.storage.len) want.storage[i] else null;
        const right = if (j < got.storage.len) got.storage[j] else null;
        const key = @min(if (left) |s| s.key else right.?.key, if (right) |s| s.key else left.?.key);
        const a = if (left != null and left.?.key == key) left.?.value else 0;
        const b = if (right != null and right.?.key == key) right.?.value else 0;
        if (a != b) report.add(.{
            .field = .storage,
            .address = address,
            .key = key,
            .expected = .{ .word = a },
            .actual = .{ .word = b },
        });
        if (left != null and left.?.key == key) i += 1;
        if (right != null and right.?.key == key) j += 1;
    }
}

/// True when an account is the same as a missing one. An account that only holds storage is kept,
/// because contract creation at its address fails (EIP-7610).
pub fn missing(account: *const types.Account) bool {
    return account.nonce == 0 and account.balance == 0 and account.code.len == 0 and account.storage.len == 0;
}

/// Copies a state in the order that `compare` needs, without zero slots and missing accounts.
/// Code and storage values are not duplicated beyond the slot lists.
pub fn normalize(arena: std.mem.Allocator, state: []const types.Account) ![]types.Account {
    var out: std.ArrayList(types.Account) = try .initCapacity(arena, state.len);
    for (state) |account| {
        var slots: std.ArrayList(types.Slot) = try .initCapacity(arena, account.storage.len);
        for (account.storage) |slot| {
            if (slot.value != 0) slots.appendAssumeCapacity(slot);
        }
        std.mem.sort(types.Slot, slots.items, {}, slotBefore);
        var copy = account;
        copy.storage = slots.items;
        if (!missing(&copy)) out.appendAssumeCapacity(copy);
    }
    std.mem.sort(types.Account, out.items, {}, accountBefore);
    return out.items;
}

fn slotBefore(_: void, a: types.Slot, b: types.Slot) bool {
    return a.key < b.key;
}

fn accountBefore(_: void, a: types.Account, b: types.Account) bool {
    return std.mem.order(u8, &a.address, &b.address) == .lt;
}

const testing = std.testing;

fn numbered(n: u8) types.Address {
    var out: types.Address = @splat(0);
    out[19] = n;
    return out;
}

const sample_state = [_]types.Account{
    .{ .address = numbered(1), .nonce = 3, .balance = 5, .code = "\x00", .storage = &.{
        .{ .key = 1, .value = 2 },
        .{ .key = 7, .value = 1 },
    } },
    .{ .address = numbered(2), .balance = 9 },
};

const sample_logs = [_]types.Log{.{ .address = numbered(1), .topics = &.{ 1, 2 }, .data = "abc" }};

const sample_receipt: types.Receipt = .{
    .status = .success,
    .gas_used = 21000,
    .gas_refund = 7,
    .output = "xyz",
    .logs = &sample_logs,
    .created = numbered(1),
};

fn expectOne(field: Field, report: Report) !void {
    try testing.expectEqual(@as(usize, 1), report.total);
    try testing.expectEqual(field, report.items[0].field);
}

test "equal executions have no differences" {
    const run: Execution = .{ .receipts = &.{sample_receipt}, .state = &sample_state };
    try testing.expect(compare(run, run).equal());
}

test "every receipt field is compared" {
    const want: []const types.Receipt = &.{sample_receipt};
    const base: Execution = .{ .receipts = want };
    var got = [1]types.Receipt{sample_receipt};
    const run: Execution = .{ .receipts = &got };
    got[0].status = .revert;
    try expectOne(.status, compare(base, run));
    got[0] = sample_receipt;
    got[0].gas_used += 1;
    try expectOne(.gas_used, compare(base, run));
    got[0] = sample_receipt;
    got[0].gas_refund = 0;
    try expectOne(.gas_refund, compare(base, run));
    got[0] = sample_receipt;
    got[0].output = "xyy";
    try expectOne(.output, compare(base, run));
    got[0] = sample_receipt;
    got[0].created = null;
    try expectOne(.created, compare(base, run));
    got[0] = sample_receipt;
    got[0].logs = &.{};
    try expectOne(.log_count, compare(base, run));
    try expectOne(.receipt_count, compare(base, .{}));
}

test "every log field is compared" {
    var logs = sample_logs;
    var got = [1]types.Receipt{sample_receipt};
    got[0].logs = &logs;
    const base: Execution = .{ .receipts = &.{sample_receipt} };
    logs[0].address = numbered(9);
    try expectOne(.log_address, compare(base, .{ .receipts = &got }));
    logs = sample_logs;
    logs[0].topics = &.{ 2, 1 };
    try expectOne(.log_topics, compare(base, .{ .receipts = &got }));
    logs = sample_logs;
    logs[0].data = "abd";
    try expectOne(.log_data, compare(base, .{ .receipts = &got }));
}

test "every account field is compared" {
    const base: Execution = .{ .state = &sample_state };
    var state = sample_state;
    state[0].nonce = 0;
    try expectOne(.nonce, compare(base, .{ .state = &state }));
    state = sample_state;
    state[1].balance = 0;
    try expectOne(.balance, compare(base, .{ .state = &state }));
    state = sample_state;
    state[0].code = "\x01";
    try expectOne(.code, compare(base, .{ .state = &state }));
    state = sample_state;
    state[0].storage = &.{.{ .key = 1, .value = 2 }};
    try expectOne(.storage, compare(base, .{ .state = &state }));
    state[0].storage = &.{ .{ .key = 1, .value = 2 }, .{ .key = 7, .value = 3 } };
    try expectOne(.storage, compare(base, .{ .state = &state }));
    try expectOne(.account_missing, compare(base, .{ .state = sample_state[0..1] }));
    try expectOne(.account_extra, compare(.{ .state = sample_state[1..] }, base));
}

test "an unsorted state is a difference" {
    const state = [_]types.Account{ sample_state[1], sample_state[0] };
    const report = compare(.{ .state = &state }, .{ .state = &state });
    try testing.expect(!report.equal());
    try testing.expectEqual(Field.state_order, report.items[0].field);
}

test "statuses compare by class and by reason when both are known" {
    try testing.expect(sameStatus(.halt, .out_of_gas));
    try testing.expect(sameStatus(.invalid_jump, .halt));
    try testing.expect(sameStatus(.invalid, .bad_nonce));
    try testing.expect(!sameStatus(.out_of_gas, .invalid_jump));
    try testing.expect(!sameStatus(.halt, .revert));
    try testing.expect(!sameStatus(.invalid, .halt));
}

test "normalize sorts and drops what does not exist" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const slots = [_]types.Slot{ .{ .key = 7, .value = 1 }, .{ .key = 3, .value = 0 }, .{ .key = 1, .value = 2 } };
    const state = [_]types.Account{
        sample_state[1],
        .{ .address = numbered(4) },
        .{ .address = numbered(3), .storage = slots[1..2] },
        .{ .address = numbered(1), .nonce = 3, .balance = 5, .code = "\x00", .storage = &slots },
    };
    const sorted = try normalize(arena_state.allocator(), &state);
    try testing.expect(compare(.{ .state = &sample_state }, .{ .state = sorted }).equal());
}

test "the text names the transaction, the field and both values" {
    var buffer: [512]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    var got = [1]types.Receipt{sample_receipt};
    got[0].status = .out_of_gas;
    got[0].output = "xyy";
    const report = compare(.{ .receipts = &.{sample_receipt} }, .{ .receipts = &got });
    try w.print("{f}", .{&report});
    const want =
        "  tx 0 status: expected success, actual out_of_gas\n" ++
        "  tx 0 output at byte 2: expected 0x7a (3 bytes), actual 0x79 (3 bytes)\n";
    try testing.expectEqualStrings(want, w.buffered());
}
