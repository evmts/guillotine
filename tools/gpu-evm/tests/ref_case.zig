//! Runs a case on every executor of ref.zig and requires the same receipts and the same state from all.
//!
//! GE_REF_KINDS restricts the executors, for example `serial,revm`. The first one is the judge whose result
//! the tests look at.
const std = @import("std");
const gpu = @import("gpu");

const types = gpu.types;
const ref = gpu.ref;
const diff = gpu.diff;
const Op = gpu.fuzz.ops.Op;
const Allocator = std.mem.Allocator;

pub const Case = struct {
    fork: types.Fork = .osaka,
    block: types.Block = block,
    accounts: []const types.Account,
    txs: []const types.Transaction,
    /// Executors with a known deviation in this case. The test says which.
    except: []const ref.Kind = &.{},
};

pub const sender: types.Address = @splat(0x11);
pub const other: types.Address = @splat(0x22);
pub const target: types.Address = @splat(0x33);
pub const coinbase: types.Address = @splat(0xcc);
pub const rich: u256 = 1_000_000_000_000_000_000;

pub const block: types.Block = .{
    .coinbase = coinbase,
    .number = 1000,
    .timestamp = 1_700_000_000,
    .gas_limit = 60_000_000,
    .base_fee = 7,
    .blob_base_fee = 3,
    .prevrandao = 0x1234,
    .chain_id = 1,
    .hashes = &.{ @splat(0xaa), @splat(0xbb) },
};

/// A transfer or call with a gas price of 10, 3 above the base fee.
pub fn call(nonce: u64, to: ?types.Address, gas_limit: u64) types.Transaction {
    return .{ .from = sender, .to = to, .nonce = nonce, .gas_limit = gas_limit, .max_fee = 10 };
}

/// Code from opcode names and numbers. A number becomes the shortest PUSH, a string is copied.
pub fn code(comptime items: anytype) []const u8 {
    comptime var out: []const u8 = "";
    inline for (items) |item| out = out ++ comptime encode(item);
    const fixed = out;
    return fixed;
}

fn encode(comptime item: anytype) []const u8 {
    switch (@typeInfo(@TypeOf(item))) {
        .enum_literal => return &.{@field(Op, @tagName(item)).code()},
        .comptime_int => {
            const width = (256 - @as(u16, @clz(@as(u256, item))) + 7) / 8;
            var bytes: [32]u8 = undefined;
            std.mem.writeInt(u256, &bytes, item, .big);
            const fixed = [1]u8{0x5f + width} ++ bytes[32 - width ..][0..width].*;
            return &fixed;
        },
        else => return item,
    }
}

pub const all = [_]ref.Kind{ .serial, .serial_jit, .parallel, .parallel_jit, .shards, .shards_jit, .minimal, .revm };

pub const Kinds = std.EnumSet(ref.Kind);

fn parseKinds(text: []const u8) !Kinds {
    var selected: Kinds = .initMany(&.{});
    var names = std.mem.splitScalar(u8, text, ',');
    while (names.next()) |name| {
        const kind = std.meta.stringToEnum(ref.Kind, name) orelse return error.UnknownExecutor;
        if (selected.contains(kind)) return error.DuplicateExecutor;
        selected.insert(kind);
    }
    return selected;
}

pub fn selection() !Kinds {
    const text = std.c.getenv("GE_REF_KINDS") orelse return .initMany(&all);
    return parseKinds(std.mem.span(text));
}

test "reference selection rejects typos and empty or repeated fields" {
    for ([_][]const u8{ "", "serial,", ",revm", "serial,revmm", "serial, revm" }) |bad| {
        try std.testing.expectError(error.UnknownExecutor, parseKinds(bad));
    }
    try std.testing.expectError(error.DuplicateExecutor, parseKinds("serial,revm,serial"));
    const kinds = try parseKinds("revm,serial");
    try std.testing.expect(kinds.count() == 2 and kinds.contains(.serial) and kinds.contains(.revm));
}

/// Executors live as long as the test program: `load` has to replace everything of the case before.
var open: [all.len][3]?ref.Reference = @splat(@splat(null));

pub fn executor(kind: ref.Kind, fork: types.Fork) !*ref.Reference {
    const place = &open[std.mem.findScalar(ref.Kind, &all, kind).?][@backingInt(fork)];
    if (place.* == null) place.* = try .open(std.heap.smp_allocator, fork, .{ .kind = kind, .threads = 4 });
    return &place.*.?;
}

/// Runs the case on every executor and returns the result of the judge.
pub fn run(arena: Allocator, case: Case) !diff.Execution {
    const kinds = try selection();
    var judge: ?diff.Execution = null;
    for (all) |kind| {
        if (!kinds.contains(kind) or std.mem.findScalar(ref.Kind, case.except, kind) != null) continue;
        const result = (try runOn(arena, kind, case)) orelse continue;
        const want = judge orelse {
            judge = result;
            continue;
        };
        try agree(kind, try comparable(arena, kind, want), try comparable(arena, kind, result));
    }
    return judge orelse error.NoExecutor;
}

/// Null when the executor refused a batch with dependent transactions or a state that it does not support.
pub fn runOn(arena: Allocator, kind: ref.Kind, case: Case) !?diff.Execution {
    const reference = try executor(kind, case.fork);
    reference.load(case.accounts) catch |err| return if (unsupported(kind, reference)) null else err;
    const receipts = reference.execute(arena, case.txs, case.block) catch |err| switch (err) {
        error.NotIndependent => {
            try agreeState(kind, case.accounts, try reference.dump(arena), arena);
            return null;
        },
        error.ReferenceFailed => {
            std.debug.print("{t}: {s}\n", .{ kind, reference.failure });
            return err;
        },
        else => return err,
    };
    return .{ .receipts = receipts, .state = try reference.dump(arena) };
}

/// Whether `load` failed for a documented reason: MinimalEvm knows no delegations and no overflow of balances.
pub fn unsupported(kind: ref.Kind, reference: *const ref.Reference) bool {
    if (kind != .minimal) return false;
    return std.mem.eql(u8, reference.failure, "DelegationUnsupported") or
        std.mem.eql(u8, reference.failure, "BalanceUnsupported");
}

/// An execution without what a kind does not report: MinimalEvm has no logs, and revm checks transactions in
/// another order, so its reason differs when a transaction has several faults.
pub fn comparable(arena: Allocator, kind: ref.Kind, execution: diff.Execution) !diff.Execution {
    if (kind != .minimal and kind != .revm) return execution;
    const receipts = try arena.dupe(types.Receipt, execution.receipts);
    for (receipts) |*receipt| {
        if (kind == .minimal) receipt.logs = &.{};
        if (kind == .revm and receipt.status.class() == .invalid) receipt.status = .invalid;
    }
    return .{ .receipts = receipts, .state = execution.state };
}

/// Fails when a state is not the expected one.
pub fn agreeState(
    kind: ref.Kind,
    want: []const types.Account,
    got: []const types.Account,
    arena: Allocator,
) !void {
    return agree(kind, .{ .state = try diff.normalize(arena, want) }, .{ .state = got });
}

/// Fails with the differences.
pub fn agree(kind: ref.Kind, want: diff.Execution, got: diff.Execution) !void {
    const report = diff.compare(want, got);
    if (report.equal()) return;
    std.debug.print("{t} differs:\n{f}", .{ kind, &report });
    return error.TestExecutorsDiffer;
}

pub fn account(state: []const types.Account, address: types.Address) ?types.Account {
    for (state) |item| {
        if (std.mem.eql(u8, &item.address, &address)) return item;
    }
    return null;
}

pub fn balance(state: []const types.Account, address: types.Address) u256 {
    return (account(state, address) orelse return 0).balance;
}

pub fn slot(state: []const types.Account, address: types.Address, key: u256) u256 {
    const item = account(state, address) orelse return 0;
    for (item.storage) |entry| {
        if (entry.key == key) return entry.value;
    }
    return 0;
}
