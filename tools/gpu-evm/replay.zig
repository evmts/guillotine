//! Replay complete ZEVM Cancun blocks with their original block context.
//! Validate the signed envelopes with replay/envelopes.mjs before timing.
const std = @import("std");
const gpu = @import("gpu");
const Input = gpu.ref.file.Input;
const Execution = gpu.diff.Execution;
const Allocator = std.mem.Allocator;
const Hash = gpu.types.Hash;

const gas = [_]u64{ 0x5208, 0xaaed, 0xa865, 0x6821, 0xa8c4, 0x5208 };
const samples = 10;

test "the complete receipt sequence is required, including one revert" {
    var receipts: [gas.len]gpu.types.Receipt = @splat(.{ .status = .success });
    for (&receipts, gas) |*r, used| r.gas_used = used;
    receipts[2].status = .revert;
    try checkGas(&receipts);
    try std.testing.expectError(error.PartialBlock, checkGas(receipts[1..]));
    receipts[2].status = .success;
    try std.testing.expectError(error.ReceiptMismatch, checkGas(&receipts));
    receipts[2].status = .revert;
    // Every single-bit perturbation of each gas counter must be detected.
    for (&receipts) |*r| for (0..64) |bit| {
        const mask = @as(u64, 1) << @intCast(bit);
        r.gas_used ^= mask;
        try std.testing.expectError(error.ReceiptMismatch, checkGas(&receipts));
        r.gas_used ^= mask;
    };
}

test "closed fixture matches ZEVM parent state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try fixture(arena.allocator(), .small);
    const mixed = try fixture(arena.allocator(), .mixed);
    try std.testing.expectError(error.PartialBlock, checkMixed(mixed.batches[0], &.{}));
}

fn checkGas(receipts: []const gpu.types.Receipt) !void {
    if (receipts.len != gas.len) return error.PartialBlock;
    var total: u64 = 0;
    for (receipts, gas, 0..) |r, used, i| {
        const want: gpu.types.Status = if (i == 2) .revert else .success;
        if (r.status != want or r.gas_used != used) return error.ReceiptMismatch;
        total += used;
    }
    if (total != 0x30847) return error.BlockGasMismatch;
}

fn hash(comptime text: []const u8) Hash {
    var result: Hash = undefined;
    _ = std.fmt.hexToBytes(&result, text) catch unreachable;
    return result;
}

const Case = enum { small, mixed };

fn fixture(arena: Allocator, case: Case) !Input {
    const bytes: []const u8 = if (case == .mixed) @embedFile("replay/mixed.batch") else @embedFile("replay/cancun.batch");
    var digest: Hash = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const pin = if (case == .mixed) hash("ffa0319744667e592944e105afb97abf2581aae3074a3443d9816426ff89ea4e") else hash("6df0049d4dc4c4314990d187259d680c385ef0a3c5281f9ddd047c519811e4ad");
    if (!std.mem.eql(u8, &digest, &pin)) return error.UnrecognizedFixture;
    const input = try gpu.ref.file.parseInput(arena, bytes);
    if (input.fork != .cancun or input.batches.len != 1 or input.batches[0].len != @as(usize, if (case == .mixed) 200 else gas.len)) return error.PartialBlock;
    const root = try gpu.eest.root.state(arena, input.accounts);
    const before = if (case == .mixed) hash("d5c07d3d33addfd61da3964934f4b3a7c444fe664e7fe2673f91daa6fe37f7e9") else hash("2eaacb4400c6d1f1f4e5c47260f01cf540a0da1fe0dca847377469a510828e50");
    if (!std.mem.eql(u8, &root, &before)) return error.WrongPrestate;
    return input;
}

// This contract and pre-state always take the same execution path. The
// calldata fee still changes when a recipient or amount byte is zero.
fn checkMixed(txs: []const gpu.types.Transaction, receipts: []const gpu.types.Receipt) !void {
    if (txs.len != 200 or receipts.len != txs.len) return error.PartialBlock;
    var total: u64 = 0;
    var events: usize = 0;
    for (txs, receipts) |tx, r| {
        if (r.status != .success or r.created != null or r.gas_refund != 0) return error.ReceiptMismatch;
        total += r.gas_used;
        if (tx.data.len == 0) {
            if (r.gas_used != 21000 or r.logs.len != 0 or r.output.len != 0) return error.UnexpectedResult;
            continue;
        }
        if (tx.data.len != 68 or r.logs.len != 1 or r.output.len != 32 or std.mem.readInt(u256, r.output[0..32], .big) != 1) return error.UnexpectedResult;
        var expected: u64 = 32898;
        for (tx.data) |byte| expected += @as(u64, if (byte == 0) 4 else 16);
        if (r.gas_used != expected) return error.ReceiptMismatch;
        const log = r.logs[0];
        if (tx.to == null or !std.mem.eql(u8, &log.address, &tx.to.?) or log.topics.len != 3 or
            log.topics[0] != 0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef or
            log.topics[1] != std.mem.readInt(u160, &tx.from, .big) or
            log.topics[2] != std.mem.readInt(u256, tx.data[4..36], .big) or
            !std.mem.eql(u8, log.data, tx.data[36..68])) return error.LogMismatch;
        events += 1;
    }
    if (events != 100 or total != 0x5321c0) return error.BlockGasMismatch;
}

fn checkReceipts(case: Case, txs: []const gpu.types.Transaction, receipts: []const gpu.types.Receipt) !void {
    if (case == .mixed) return checkMixed(txs, receipts);
    try checkGas(receipts);
    for (receipts, 0..) |receipt, i| {
        if (receipt.output.len != 0 or receipt.created != null or receipt.gas_refund != 0) return error.UnexpectedResult;
        const value: u256 = switch (i) {
            1 => 1,
            3 => 2,
            else => 0,
        };
        if (receipt.logs.len != @intFromBool(value != 0)) return error.LogCountMismatch;
        if (value == 0) continue;
        const log = receipt.logs[0];
        if (!std.mem.allEqual(u8, &log.address, 0xaa) or log.topics.len != 0 or
            log.data.len != 32 or std.mem.readInt(u256, log.data[0..32], .big) != value) return error.LogMismatch;
    }
}

const Run = struct { result: Execution, root: Hash, ns: i96 };

fn run(io: std.Io, arena: Allocator, input: Input, engine: anytype) !Run {
    const start = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    try engine.load(input.accounts);
    const txs = input.batches[0];
    const receipts = if (@TypeOf(engine) == *gpu.engine.Engine) blk: {
        const outcome = try engine.execute(try engine.encode(txs), input.block);
        if (outcome == .refused) return error.Refused;
        break :blk try engine.receipts(arena, outcome);
    } else try engine.execute(arena, txs, input.block);
    const state = try engine.dump(arena);
    const root = try gpu.eest.root.state(arena, state);
    const end = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    if (end <= start) return error.BadClock;
    return .{ .result = .{ .receipts = receipts, .state = state }, .root = root, .ns = @intCast(end - start) };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const case: Case = if (args.len == 1) .small else if (args.len == 2 and std.mem.eql(u8, args[1], "--mixed")) .mixed else return error.BadArguments;
    const input = try fixture(init.arena.allocator(), case);
    const allocator = std.heap.c_allocator;
    var cpu: gpu.ref.Reference = try .init(allocator, input.fork);
    defer cpu.deinit();
    var metal: gpu.engine.Engine = try .init(allocator, .{
        .fork = input.fork,
        .accounts = if (case == .mixed) 128 else 32,
        .slots = if (case == .mixed) 128 else 32,
        .max_txs = if (case == .mixed) 256 else 8,
        .data_bytes = if (case == .mixed) 8192 else 256,
    });
    defer metal.deinit();

    var buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    const out = &stdout.interface;
    var pairs: [samples][2]i96 = undefined;
    for (0..samples + 2) |i| {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var a: Run = undefined;
        if (i % 2 == 0) a = try run(init.io, arena, input, &cpu);
        const b = try run(init.io, arena, input, &metal);
        if (i % 2 != 0) a = try run(init.io, arena, input, &cpu);
        const diff = gpu.diff.compare(a.result, b.result);
        if (!diff.equal()) {
            try out.print("CPU/GPU mismatch: {f}\n", .{diff});
            try out.flush();
            return error.Mismatch;
        }
        try checkReceipts(case, input.batches[0], a.result.receipts);
        try checkReceipts(case, input.batches[0], b.result.receipts);
        const expected = if (case == .mixed) hash("8406a8e522ffb340d900f199d330161eb2c783d21f2051a182c743983eba0ead") else hash("8c9e5e0be86508ab373e3dd4e6cc204e4d63bc2a498a703b50aa3277799c68c5");
        if (!std.mem.eql(u8, &a.root, &expected) or !std.mem.eql(u8, &b.root, &expected)) {
            try out.print("CPU root {x}, GPU root {x}, ZEVM root {x}\n", .{ &a.root, &b.root, &expected });
            try out.flush();
            return error.WrongPoststate;
        }
        if (i >= 2) pairs[i - 2] = .{ a.ns, b.ns };
    }
    try out.writeAll("cpu_ns,gpu_ns\n");
    for (pairs) |pair| try out.print("{d},{d}\n", .{ pair[0], pair[1] });
    try out.flush();
}
