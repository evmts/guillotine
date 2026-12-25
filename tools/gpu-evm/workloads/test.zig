//! Runs every workload on the CPU reference and compares the outcome with the model of the
//! generator: receipt classes, ether conservation, nonces, balances and code of all contracts and
//! every storage slot.
//!
//!     tools/gpu-evm/ref/build.sh
//!     GE_LINK=.scratch/ref/libguillotine_ref.dylib tools/gpu-evm/dev.sh test workloads/test.zig
const std = @import("std");
const gpu = @import("gpu");
const workloads = gpu.workloads;
const types = gpu.types;

const Totals = struct { gas: u64 = 0, logs: usize = 0, at_50k: usize = 0, at_200k: usize = 0, count: usize = 0 };

fn explain(name: []const u8, batch: usize, found: workloads.post.Mismatch, label: []const u8) error{WrongOutcome} {
    std.debug.print("{s}, batch {d} ({s}): {f}\n", .{ name, batch, label, found });
    return error.WrongOutcome;
}

fn run(
    gpa: std.mem.Allocator,
    workload: *const workloads.Workload,
    options: workloads.Options,
    fork: types.Fork,
) !Totals {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var generator: workloads.Generator = try .init(gpa, workload, options);
    defer generator.deinit();
    var cpu: gpu.ref.Reference = try .init(gpa, fork);
    defer cpu.deinit();
    const before = try generator.accounts(a);
    try cpu.load(before);
    var ether = workloads.post.etherTotal(before);
    var totals: Totals = .{};
    for (0..options.batches) |index| {
        const batch = try generator.next(a);
        const receipts = try cpu.execute(a, batch.txs.items, batch.block);
        if (workloads.post.classes(batch.expect.items, receipts)) |found| {
            return explain(workload.name, index, found, batch.labels.items[@intCast(found.key)]);
        }
        ether -= workloads.post.burned(batch.block, receipts);
        for (receipts) |receipt| {
            totals.gas += receipt.gas_used;
            totals.logs += receipt.logs.len;
            totals.at_50k += @intFromBool(receipt.gas_used <= 50_000);
            totals.at_200k += @intFromBool(receipt.gas_used <= 200_000);
        }
        totals.count += receipts.len;
    }
    const after = try cpu.dump(a);
    try std.testing.expectEqual(ether, workloads.post.etherTotal(after));
    if (try generator.check(after)) |found| return explain(workload.name, options.batches, found, "post-state");
    return totals;
}

test "every workload does what its model says" {
    for (&workloads.all) |*workload| {
        const options: workloads.Options = .{ .txs = 256, .batches = 6, .seed = 11 };
        const totals = try run(std.testing.allocator, workload, options, .osaka);
        const count = totals.count;
        std.debug.print("{s:14} {d:8} gas/tx {d:5.2} logs/tx {d:4}% <= 50k {d:4}% <= 200k\n", .{
            workload.name,
            totals.gas / count,
            @as(f64, @floatFromInt(totals.logs)) / @as(f64, @floatFromInt(count)),
            totals.at_50k * 100 / count,
            totals.at_200k * 100 / count,
        });
    }
}

test "conflict rates and hot spots keep the model exact" {
    for (&workloads.all) |*workload| {
        if (!workload.tunable) continue;
        for ([_]u32{ 10, 50, 100 }) |conflict| {
            const options: workloads.Options = .{ .txs = 128, .batches = 3, .seed = 12, .conflict = conflict };
            _ = try run(std.testing.allocator, workload, options, .osaka);
        }
    }
}

test "the workloads run on every fork" {
    for ([_]types.Fork{ .cancun, .prague }) |fork| {
        for (&workloads.all) |*workload| {
            _ = try run(std.testing.allocator, workload, .{ .txs = 64, .batches = 2, .seed = 13 }, fork);
        }
    }
}
