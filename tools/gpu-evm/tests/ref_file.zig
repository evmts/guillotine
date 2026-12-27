//! Batch files, and the program tools/gpu-evm/revm that runs them.
const std = @import("std");
const gpu = @import("gpu");
const c = @import("ref_case.zig");

const file = gpu.ref.file;
const testing = std.testing;

fn sample(arena: std.mem.Allocator, seed: u64) !file.Input {
    const case = try gpu.fuzz.batch.generate(arena, seed, .{ .fork = .osaka, .profile = .mixed });
    const plan = try case.plan(arena);
    return .{ .fork = plan.fork, .block = plan.block, .accounts = plan.accounts, .batches = plan.batches };
}

fn text(arena: std.mem.Allocator, input: file.Input) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try file.write(&out.writer, input);
    return out.written();
}

test "a batch file keeps everything" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..20) |seed| {
        const input = try sample(arena.allocator(), seed);
        const again = try file.parseInput(arena.allocator(), try text(arena.allocator(), input));
        try testing.expectEqualDeep(input, again);
    }
    for ([_][]const u8{ "", "fork x", "fork osaka\nslot 1 2", "fork osaka\nrun 1", "fork osaka\nkey 1" }) |bad| {
        try testing.expectError(error.BadBatchFile, file.parseInput(arena.allocator(), bad));
    }
}

test "the revm program agrees with the judge" {
    const kinds = try c.selection();
    if (!kinds.contains(.revm) or !kinds.contains(.serial)) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const program = if (std.c.getenv("GE_REF_REVM")) |path| std.mem.span(path) else ".scratch/ref/gpu-evm-revm";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..10) |seed| {
        const input = try sample(arena.allocator(), 1000 + seed);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "batch.txt", .data = try text(arena.allocator(), input) });
        const path = try tmp.dir.realPathFileAlloc(testing.io, "batch.txt", arena.allocator());
        const done = try std.process.run(arena.allocator(), testing.io, .{ .argv = &.{ program, path } });
        if (done.term != .exited or done.term.exited != 0) {
            std.debug.print("{s}\n", .{done.stderr});
            return error.TestProgramFailed;
        }
        const got = try file.parseOutput(arena.allocator(), done.stdout);
        const judge = try c.executor(.serial, input.fork);
        try judge.load(input.accounts);
        var receipts: std.ArrayList(gpu.types.Receipt) = .empty;
        for (input.batches) |txs| {
            try receipts.appendSlice(arena.allocator(), try judge.execute(arena.allocator(), txs, input.block));
        }
        try testing.expectEqual(input.batches.len, got.ns.len);
        const want: gpu.diff.Execution = .{ .receipts = receipts.items, .state = try judge.dump(arena.allocator()) };
        try c.agree(
            .revm,
            try c.comparable(arena.allocator(), .revm, want),
            try c.comparable(arena.allocator(), .revm, .{ .receipts = got.receipts, .state = got.state }),
        );
    }
}
