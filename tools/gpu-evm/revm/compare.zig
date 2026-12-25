//! Compares revm with the executors of this repository on batch files (format: revm/src/format.rs).
//!
//!   export GE_CACHE=.scratch/cache-oracle GE_LINK=.scratch/ref/libguillotine_ref.dylib
//!   tools/gpu-evm/dev.sh run revm/compare.zig -- random osaka 7 case.txt   # writes the random case of seed 7
//!   .scratch/ref/gpu-evm-revm case.txt result.txt
//!   tools/gpu-evm/dev.sh run revm/compare.zig -- compare case.txt result.txt [KIND]
//!
//! KIND is an executor of ref.zig, default `serial`. Exit code 1 means that the results differ.
const std = @import("std");
const gpu = @import("gpu");

const types = gpu.types;
const file = gpu.ref.file;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const usage =
    \\compare random FORK SEED CASE            write a random case to the batch file CASE
    \\compare compare CASE RESULT [KIND]       run CASE on an executor of ref.zig and compare it with RESULT
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    const out = &stdout.interface;
    const args = try init.minimal.args.toSlice(arena);
    const code: u8 = code: {
        if (args.len == 5 and std.mem.eql(u8, args[1], "random")) {
            const fork = std.meta.stringToEnum(types.Fork, args[2]) orelse break :code 2;
            const seed = std.fmt.parseInt(u64, args[3], 0) catch break :code 2;
            try random(arena, init.io, fork, seed, args[4]);
            break :code 0;
        }
        if (args.len >= 4 and args.len <= 5 and std.mem.eql(u8, args[1], "compare")) {
            const name = if (args.len == 5) args[4] else "serial";
            const kind = std.meta.stringToEnum(gpu.ref.Kind, name) orelse break :code 2;
            break :code try compare(arena, init.io, out, args[2], args[3], kind);
        }
        break :code 2;
    };
    if (code == 2) try out.writeAll(usage);
    try out.flush();
    return code;
}

fn random(arena: Allocator, io: std.Io, fork: types.Fork, seed: u64, path: []const u8) !void {
    const case = try gpu.fuzz.batch.generate(arena, seed, .{ .fork = fork });
    const plan = try case.plan(arena);
    const target = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer target.close(io);
    var buffer: [65536]u8 = undefined;
    var writer = target.writer(io, &buffer);
    try file.write(&writer.interface, .{
        .fork = plan.fork,
        .block = plan.block,
        .accounts = plan.accounts,
        .batches = plan.batches,
    });
    try writer.interface.flush();
}

fn compare(
    arena: Allocator,
    io: std.Io,
    out: *Writer,
    case_path: []const u8,
    result_path: []const u8,
    kind: gpu.ref.Kind,
) !u8 {
    const cwd = std.Io.Dir.cwd();
    const input = try file.parseInput(arena, try cwd.readFileAlloc(io, case_path, arena, .unlimited));
    const result = try file.parseOutput(arena, try cwd.readFileAlloc(io, result_path, arena, .unlimited));
    var executor: gpu.ref.Reference = try .open(std.heap.smp_allocator, input.fork, .{ .kind = kind, .threads = 4 });
    defer executor.deinit();
    try executor.load(input.accounts);
    var receipts: std.ArrayList(types.Receipt) = .empty;
    var ns: u64 = 0;
    for (input.batches) |txs| {
        try receipts.appendSlice(arena, try executor.execute(arena, txs, input.block));
        ns += executor.last_ns;
    }
    const report = gpu.diff.compare(
        .{ .receipts = try reasons(arena, receipts.items), .state = try executor.dump(arena) },
        .{ .receipts = try reasons(arena, result.receipts), .state = result.state },
    );
    var other: u64 = 0;
    for (result.ns) |time| other += time;
    try out.print("{d} batches, {d} transactions, {t} {d} ns, {s} {d} ns: {s}\n{f}", .{
        input.batches.len, receipts.items.len, kind,                                         ns,
        result_path,       other,              if (report.equal()) "equal" else "DIFFERENT", &report,
    });
    return @intFromBool(!report.equal());
}

/// revm checks a transaction in another order, so the reasons of refused transactions are left out.
fn reasons(arena: Allocator, receipts: []const types.Receipt) ![]types.Receipt {
    const out = try arena.dupe(types.Receipt, receipts);
    for (out) |*receipt| {
        if (receipt.status.class() == .invalid) receipt.status = .invalid;
    }
    return out;
}
