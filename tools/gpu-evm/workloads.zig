//! Generated transaction workloads: pre-state, blocks and batches of any size from a seed.
//!
//!     var g = try workloads.Generator.init(gpa, workloads.find("swap").?, .{ .txs = 4096 });
//!     defer g.deinit();
//!     const pre = try g.accounts(arena);     // before the first batch
//!     const batch = try g.next(arena);       // transactions, block and expected receipt classes
//!     const wrong = try g.check(post);       // compares a dump with the model, null when equal
//!
//! State advances from batch to batch. The generator predicts every storage slot of every contract
//! without running bytecode, so a check catches an engine and a reference that share a mistake.
const std = @import("std");
const types = @import("types.zig");
const payments = @import("workloads/payments.zig");
const swaps = @import("workloads/swaps.zig");
const compute = @import("workloads/compute.zig");

pub const code = @import("workloads/code.zig");
pub const calldata = @import("workloads/calldata.zig");
pub const post = @import("workloads/post.zig");
pub const world = @import("workloads/world.zig");
pub const shape = @import("workloads/shape.zig");
pub const Batch = @import("workloads/batch.zig").Batch;
pub const Options = world.Options;

const Emit = *const fn (*anyopaque, *Batch) anyerror!void;

pub const Workload = struct {
    name: []const u8,
    /// What a transaction does.
    about: []const u8,
    /// Which transactions of a batch depend on each other.
    conflicts: []const u8,
    /// True when `Options.conflict` changes the workload.
    tunable: bool = false,
    init: *const fn (*world.World) anyerror!*anyopaque,
    emit: Emit,
};

/// Binds a model type and one of its constructors.
fn bind(comptime Model: type, comptime make: anytype) struct { *const fn (*world.World) anyerror!*anyopaque, Emit } {
    const Erased = struct {
        fn init(w: *world.World) anyerror!*anyopaque {
            return try make(w);
        }
        fn emit(context: *anyopaque, b: *Batch) anyerror!void {
            const self: *Model = @ptrCast(@alignCast(context));
            return self.emit(b);
        }
    };
    return .{ Erased.init, Erased.emit };
}

fn entry(
    comptime name: []const u8,
    comptime about: []const u8,
    comptime conflicts: []const u8,
    comptime tunable: bool,
    comptime Model: type,
    comptime make: anytype,
) Workload {
    const init, const emit = comptime bind(Model, make);
    return .{ .name = name, .about = about, .conflicts = conflicts, .tunable = tunable, .init = init, .emit = emit };
}

const Orders = @import("workloads/orders.zig").Orders;
const Staking = @import("workloads/staking.zig").Staking;
const Creation = @import("workloads/deploy.zig").Creation;
const Permit = @import("workloads/permit.zig").Permit;
const Payouts = @import("workloads/payouts.zig").Payouts;
const Failing = @import("workloads/failing.zig").Failing;
const Mainnet = @import("workloads/mainnet.zig").Mainnet;

const Ether = payments.Ether;
const Erc20 = payments.Erc20;
const Swaps = swaps.Swaps;

pub const all = [_]Workload{
    entry("ether", "ether transfer between two accounts", "none; payments to one account commute (--conflict)", //
        true, Ether, Ether.init),
    entry("ether-chain", "ether transfers, 8 in a row per sender", "chains of 8", true, Ether, Ether.initChain),
    entry("erc20", "ERC-20 transfer", "none; --conflict sends a share to one holder", true, Erc20, Erc20.init),
    entry("erc20-mix", "ERC-20 transfer, approve, transferFrom, mint, burn", //
        "mints and burns (2 %) share the total supply", false, payments.Erc20Mix, payments.Erc20Mix.init),
    entry("weth", "deposit to and withdraw from mainnet WETH9", //
        "withdrawals: each takes ether out of WETH9; deposits commute", false, payments.Weth, payments.Weth.init),
    entry("swap", "Uniswap V2 swap through the router, mainnet bytecode", //
        "none: one pool per transaction; --pools or --conflict", true, Swaps, Swaps.init),
    entry("swap-hot", "the same swap, one pool", "all: one chain", false, Swaps, Swaps.initHot),
    entry("swap-solidity", "the same swap on Router.sol and Pair.sol (solc 0.8.30)", //
        "none: one pool per transaction; --pools or --conflict", true, Swaps, Swaps.initSolidity),
    entry("liquidity", "add and remove Uniswap V2 liquidity, mainnet bytecode", //
        "none: one pool per transaction; --pools", false, swaps.Liquidity, swaps.Liquidity.init),
    entry("math", "fixed-point mulDiv, pow, sqrt, exp and ln", "none", false, compute.Math, compute.Math.init),
    entry("keccak", "256 keccak256 calls: chains and trees", "none", false, compute.Keccak, compute.Keccak.init),
    entry("memory", "quicksort, sieve, string building", "none", false, compute.Memory, compute.Memory.init),
    entry("merkle", "Merkle airdrop claim", "claims that share a word of the claimed bitmap", //
        false, compute.Merkle, compute.Merkle.init),
    entry("orders", "order book: place, take, cancel", "groups of about 4 per market; --pools or --conflict", //
        true, Orders, Orders.init),
    entry("staking", "reward pool: stake, withdraw, claim", "groups of about 8 per pool; --pools or --conflict", //
        true, Staking, Staking.init),
    entry("create", "creation transactions, CREATE, CREATE2, clones", //
        "groups of about 2 per factory; --pools or --conflict", true, Creation, Creation.init),
    entry("permit", "ERC-2612 permit with ecrecover", "none", false, Permit, Permit.init),
    entry("payout", "one transaction pays 20 receivers", "none", false, Payouts, Payouts.init),
    entry("failing", "reverts, halts, caught failures, invalid transactions", "none", false, Failing, Failing.init),
    entry("mainnet", "mix after mainnet blocks 26,497,900 to 26,498,099", //
        "exchange wallets, Zipf pools, withdrawals from WETH9", false, Mainnet, Mainnet.init),
};

pub fn find(name: []const u8) ?*const Workload {
    for (&all) |*workload| {
        if (std.mem.eql(u8, workload.name, name)) return workload;
    }
    return null;
}

pub const Generator = struct {
    arena: *std.heap.ArenaAllocator,
    world: *world.World,
    workload: *const Workload,
    context: *anyopaque,
    batches: u64 = 0,
    /// Set it to get `Batch.trace` for the following batches.
    tracing: bool = false,

    pub fn init(gpa: std.mem.Allocator, workload: *const Workload, options: Options) !Generator {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena);
        arena.* = .init(gpa);
        errdefer arena.deinit();
        const w = try arena.allocator().create(world.World);
        w.* = try .init(arena.allocator(), options);
        return .{ .arena = arena, .world = w, .workload = workload, .context = try workload.init(w) };
    }

    pub fn deinit(self: *Generator) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self.arena);
        self.* = undefined;
    }

    /// The state before the next batch.
    pub fn accounts(self: *Generator, arena: std.mem.Allocator) ![]types.Account {
        return self.world.accounts(arena);
    }

    /// The next batch. Every batch is one block, 12 seconds after the one before.
    pub fn next(self: *Generator, arena: std.mem.Allocator) !Batch {
        var batch: Batch = .{ .arena = arena, .world = self.world, .block = self.world.block };
        batch.block.number += self.batches;
        batch.block.timestamp += 12 * self.batches;
        batch.block.prevrandao = world.keccakPair(self.world.options.seed, self.batches);
        self.world.recorder = .{ .arena = arena, .trace = if (self.tracing) &batch.trace else null };
        defer self.world.recorder.trace = null;
        while (batch.room() > 0) {
            const first = batch.trace.accesses.items.len;
            try self.workload.emit(self.context, &batch);
            const range: shape.Range = .{ .first = @intCast(first), .end = @intCast(batch.trace.accesses.items.len) };
            const count = batch.len() - batch.trace.ranges.items.len;
            if (self.tracing) try batch.trace.ranges.appendNTimes(arena, range, count);
        }
        if (self.world.recorder.failed) return error.OutOfMemory;
        self.batches += 1;
        return batch;
    }

    /// Compares a dump taken after all batches with the model.
    pub fn check(self: *Generator, state: []const types.Account) !?post.Mismatch {
        return post.state(self.arena.child_allocator, self.world, state);
    }
};

test {
    _ = calldata;
    _ = world;
    _ = @import("workloads/amm.zig");
    _ = @import("workloads/fixed.zig");
    _ = @import("workloads/permit.zig");
    _ = shape;
}

test "every workload fills its batches and is reproducible" {
    const gpa = std.testing.allocator;
    for (&all) |*workload| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var first: Generator = try .init(gpa, workload, .{ .txs = 96, .batches = 3, .seed = 5 });
        defer first.deinit();
        var second: Generator = try .init(gpa, workload, .{ .txs = 96, .batches = 3, .seed = 5 });
        defer second.deinit();
        const a = arena.allocator();
        try std.testing.expectEqualDeep(try first.accounts(a), try second.accounts(a));
        for (0..3) |_| {
            const batch = try first.next(a);
            try std.testing.expectEqual(@as(usize, 96), batch.txs.items.len);
            try std.testing.expectEqualDeep(batch.txs.items, (try second.next(a)).txs.items);
        }
    }
}
