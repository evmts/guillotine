//! A test case: a pre-state, a block and transactions cut into batches. Contracts keep their
//! program so that the shrinker can remove instructions and assemble again.
const std = @import("std");
const types = @import("types.zig");
const assembler = @import("fuzz_asm.zig");
const diff = @import("diff.zig");

const Allocator = std.mem.Allocator;

/// A contract of the pre-state.
pub const Contract = struct {
    address: types.Address,
    nonce: u64 = 1,
    balance: u256 = 0,
    insts: []const assembler.Inst,
    storage: []const types.Slot = &.{},
};

/// One transaction. `cut` starts a new batch before it.
pub const Step = struct { tx: types.Transaction, cut: bool = false };

/// A case in the form that executors take.
pub const Plan = struct {
    fork: types.Fork = .osaka,
    block: types.Block = .{},
    accounts: []const types.Account = &.{},
    batches: []const []const types.Transaction = &.{},
};

pub const Case = struct {
    seed: u64 = 0,
    fork: types.Fork = .osaka,
    block: types.Block = .{},
    users: []const types.Account = &.{},
    contracts: []const Contract = &.{},
    steps: []const Step = &.{},

    /// Assembles the contracts and splits the transactions into batches.
    pub fn plan(self: Case, arena: Allocator) !Plan {
        return .{
            .fork = self.fork,
            .block = self.block,
            .accounts = try self.accounts(arena),
            .batches = try self.batches(arena),
        };
    }

    /// The pre-state in the order that `diff.compare` needs.
    pub fn accounts(self: Case, arena: Allocator) ![]types.Account {
        const all = try arena.alloc(types.Account, self.users.len + self.contracts.len);
        @memcpy(all[0..self.users.len], self.users);
        for (self.contracts, all[self.users.len..]) |contract, *account| account.* = .{
            .address = contract.address,
            .nonce = contract.nonce,
            .balance = contract.balance,
            .code = try assembler.assemble(arena, contract.insts),
            .storage = contract.storage,
        };
        return diff.normalize(arena, all);
    }

    /// The transactions of every batch, in order.
    pub fn batches(self: Case, arena: Allocator) ![]const []const types.Transaction {
        const txs = try arena.alloc(types.Transaction, self.steps.len);
        var out: std.ArrayList([]const types.Transaction) = .empty;
        var first: usize = 0;
        for (self.steps, txs, 0..) |step, *tx, i| {
            tx.* = step.tx;
            if (step.cut and i > first) {
                try out.append(arena, txs[first..i]);
                first = i;
            }
        }
        if (txs.len > first) try out.append(arena, txs[first..]);
        return out.items;
    }
};

/// Makes steps of one batch.
pub fn steps(arena: Allocator, txs: []const types.Transaction) ![]Step {
    const out = try arena.alloc(Step, txs.len);
    for (txs, out) |tx, *step| step.* = .{ .tx = tx };
    return out;
}

/// Bytes written as hex digits in test data.
pub fn hex(comptime text: []const u8) *const [text.len / 2]u8 {
    const fixed = comptime decode: {
        @setEvalBranchQuota(text.len * 100 + 1000);
        var out: [text.len / 2]u8 = undefined;
        if (text.len % 2 != 0) @compileError("odd number of hex digits");
        _ = std.fmt.hexToBytes(&out, text) catch @compileError("not hex digits");
        break :decode out;
    };
    return &fixed;
}

test "batches follow the cuts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tx: types.Transaction = .{ .from = @splat(1), .to = null, .gas_limit = 0 };
    const case: Case = .{ .steps = &.{
        .{ .tx = tx, .cut = true }, .{ .tx = tx }, .{ .tx = tx, .cut = true }, .{ .tx = tx, .cut = true },
    } };
    const list = try case.batches(arena);
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqual(@as(usize, 2), list[0].len);
    try std.testing.expectEqual(@as(usize, 1), list[2].len);
    const empty: Case = .{};
    try std.testing.expectEqual(@as(usize, 0), (try empty.batches(arena)).len);
}

test "contracts and users form one sorted state" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const case: Case = .{
        .users = &.{ .{ .address = @splat(9), .balance = 1 }, .{ .address = @splat(3), .nonce = 1 } },
        .contracts = &.{.{ .address = @splat(5), .insts = &.{.{ .op = .stop }} }},
    };
    const state = try case.accounts(arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 3), state.len);
    try std.testing.expectEqual(@as(u8, 5), state[1].address[0]);
    try std.testing.expectEqualSlices(u8, &.{0}, state[1].code);
}

test "hex text becomes bytes" {
    try std.testing.expectEqualSlices(u8, &.{ 0x60, 0xff }, hex("60ff"));
    try std.testing.expectEqual(@as(usize, 0), hex("").len);
}
