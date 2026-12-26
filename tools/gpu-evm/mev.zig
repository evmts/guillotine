//! Offline two-venue arbitrage search. Every quote executes both swaps then reverts.
const std = @import("std");
const gpu = @import("gpu");
const model = @import("mev_model.zig");
const host = @import("bench_host.zig");
const stats = @import("bench_stats.zig");
const assemble = @import("tests/opcodes_asm.zig").assemble;
const Allocator = std.mem.Allocator;
const types = gpu.types;

const usage =
    \\guillotine-gpu-mev [--markets 64] [--sizes 32] [--seed 901] [--gas-gwei 20] [--warmup 3] [--rounds 12] [--reuse-input 0] [--blocking-wait 0]
    \\  Set --reuse-input 1 to encode the fixed grid once per measured series and reuse its GPU buffers.
    \\  Search both directions and size increments of 0.25 native units. Emits two verified JSON lines.
    \\  Limit 65,536 candidates, 1–1,024 markets, 1–512 sizes, 0–10,000 gwei, 0–20 warmups, 1–100 rounds.
    \\
;

const exchange: types.Address = @splat(0xd1);
// Memory at 0 holds the input then the output. 32 and 64 hold reserve keys.
// 96 holds fee-adjusted input, 128 and 160 the reserves, 192 the floored output.
const swap =
    "0 MLOAD 997 MUL 96 MSTORE " ++
    "32 MLOAD SLOAD 128 MSTORE 64 MLOAD SLOAD 160 MSTORE " ++
    "128 MLOAD 1000 MUL 96 MLOAD ADD 160 MLOAD 96 MLOAD MUL DIV 192 MSTORE " ++
    "0 MLOAD 128 MLOAD ADD 32 MLOAD SSTORE " ++
    "192 MLOAD 160 MLOAD SUB 64 MLOAD SSTORE " ++
    "192 MLOAD 0 MSTORE ";
const program =
    "0 CALLDATALOAD 0 MSTORE " ++
    "32 CALLDATALOAD DUP1 32 MSTORE 1 ADD 64 MSTORE " ++ swap ++
    "1 64 CALLDATALOAD DUP1 32 MSTORE SUB 64 MSTORE " ++ swap ++
    "32 0 REVERT";

const Book = struct {
    accounts: []types.Account,
    reserves: []u256,
    slots: []types.Slot,
    txs: []types.Transaction,
    block: types.Block,

    fn init(arena: Allocator, cfg: model.Config) !Book {
        const count = cfg.count();
        const accounts = try arena.alloc(types.Account, count + 1);
        const slots = try arena.alloc(types.Slot, cfg.markets * 4);
        const reserves = try arena.alloc(u256, slots.len);
        const txs = try arena.alloc(types.Transaction, count);
        const words = try arena.alloc([96]u8, count);
        const price = @as(u128, cfg.gas_gwei) * 1_000_000_000;
        accounts[count] = .{ .address = exchange, .nonce = 1, .code = try assemble(arena, program), .storage = slots };
        for (txs, words, 0..) |*tx, *word, i| {
            var sender: types.Address = @splat(0x41);
            std.mem.writeInt(u32, sender[16..20], @intCast(i), .big);
            accounts[i] = .{ .address = sender, .balance = 10 * model.ether };
            const c = cfg.candidate(i);
            const a, const b = c.keys();
            std.mem.writeInt(u256, word[0..32], c.input(), .big);
            std.mem.writeInt(u256, word[32..64], a, .big);
            std.mem.writeInt(u256, word[64..96], b, .big);
            tx.* = .{ .from = sender, .to = exchange, .gas_limit = 100_000, .max_fee = price, .data = word };
        }
        return .{ .accounts = accounts, .slots = slots, .reserves = reserves, .txs = txs, .block = .{ .base_fee = price, .coinbase = @splat(0xee) } };
    }

    fn reset(self: Book, scenario: model.Scenario, seed: u64) void {
        model.fill(self.reserves, scenario, seed);
        for (self.slots, self.reserves, 0..) |*slot, value, key| slot.* = .{ .key = key, .value = value };
    }

    fn checkRollback(self: Book, state: []const types.Account) !void {
        for (state) |account| {
            if (!std.mem.eql(u8, &account.address, &exchange)) continue;
            if (account.storage.len != self.slots.len) return error.ReservesChanged;
            for (account.storage, self.slots) |a, b| if (!std.meta.eql(a, b)) return error.ReservesChanged;
            return;
        }
        return error.MissingExchange;
    }
};

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds());
}

fn rank(cfg: model.Config, receipts: []const types.Receipt) !model.Ranking {
    if (receipts.len != cfg.count()) return error.MissingQuote;
    var result: model.Ranking = .{};
    for (receipts, 0..) |r, i| {
        if (r.status != .revert or r.output.len != 32 or r.logs.len != 0) return error.InvalidQuote;
        const output = std.mem.readInt(u256, r.output[0..32], .big);
        result.offer(i, cfg.candidate(i).input(), output, @as(u256, r.gas_used) * cfg.gas_gwei * 1_000_000_000);
    }
    return result;
}

const Sample = struct {
    seed: u64,
    reused_input: bool = false,
    encode_ns: u64 = 0,
    execute_ns: u64 = 0,
    execute_thread_ns: u64 = 0,
    submit_ns: u64 = 0,
    submit_thread_ns: u64 = 0,
    wait_ns: u64 = 0,
    decode_ns: u64 = 0,
    rank_ns: u64 = 0,
    gpu_ns: u64,
    device_ns: u64,
    serial_ns: u64,
    compiled: u32 = 0,
    interpreted: u32 = 0,
    profitable: usize,
    winner: ?struct {
        market: usize,
        direction: []const u8,
        input_wei: u256,
        output_wei: u256,
        gas_wei: u256,
        net_wei: u256,
    } = null,
};

fn measure(
    io: std.Io,
    arena: Allocator,
    cfg: model.Config,
    book: Book,
    device: *gpu.engine.Engine,
    cpu: *gpu.ref.Reference,
    scenario: model.Scenario,
    seed: u64,
    gpu_first: bool,
    resident: *?gpu.engine.Batch,
) !Sample {
    book.reset(scenario, seed);
    try cpu.load(book.accounts);
    try device.load(book.accounts);
    var actual: []const types.Receipt = undefined;
    var expected: []const types.Receipt = undefined;
    var gpu_rank: model.Ranking = undefined;
    var cpu_rank: model.Ranking = undefined;
    var sample: Sample = .{ .seed = seed, .gpu_ns = 0, .serial_ns = 0, .device_ns = 0, .profitable = 0 };
    for ([_]bool{ gpu_first, !gpu_first }) |metal| {
        const start = now(io);
        if (metal) {
            const batch = if (resident.*) |old| try device.reuse(old) else try device.encode(book.txs);
            const encoded = now(io);
            const before_cpu = host.threadTime();
            try device.submit(batch, book.block);
            const submitted_cpu = host.threadTime();
            const submitted = now(io);
            const outcome = try device.finish();
            const after_cpu = host.threadTime();
            const executed = now(io);
            if (outcome != .committed) return error.Refused;
            actual = try device.receipts(arena, outcome);
            const decoded = now(io);
            gpu_rank = try rank(cfg, actual);
            const end = now(io);
            sample.gpu_ns = end - start;
            sample.encode_ns = encoded - start;
            sample.execute_ns = executed - encoded;
            sample.submit_ns = submitted - encoded;
            if (before_cpu != 0) {
                sample.submit_thread_ns = submitted_cpu -| before_cpu;
                sample.execute_thread_ns = after_cpu -| before_cpu;
            }
            sample.wait_ns = outcome.committed.wait_ns;
            sample.decode_ns = decoded - executed;
            sample.rank_ns = end - decoded;
            sample.reused_input = resident.* != null;
            if (cfg.reuse_input) resident.* = batch;
            sample.device_ns = outcome.committed.gpu_ns;
            sample.compiled = outcome.committed.compiled;
            sample.interpreted = outcome.committed.interpreted;
            if (sample.compiled + sample.interpreted != cfg.count()) return error.MissingExecution;
        } else {
            expected = try cpu.execute(arena, book.txs, book.block);
            cpu_rank = try rank(cfg, expected);
            sample.serial_ns = now(io) - start;
        }
    }
    if (sample.device_ns == 0 or sample.gpu_ns == 0 or sample.serial_ns == 0) return error.InvalidTiming;
    const state = try device.dump(arena);
    const report = gpu.diff.compare(
        .{ .receipts = expected, .state = try cpu.dump(arena) },
        .{ .receipts = actual, .state = state },
    );
    if (!report.equal() or !std.meta.eql(gpu_rank, cpu_rank)) return error.ResultsDiffer;
    try book.checkRollback(state);
    for (actual, 0..) |r, i| {
        const output = std.mem.readInt(u256, r.output[0..32], .big);
        if (cfg.candidate(i).output(book.reserves) != output) return error.QuoteMismatch;
    }
    // At zero gas the smallest trade clears even the minimum 80 bp gap after
    // both 30 bp fees and price impact at the minimum reserve depth.
    if (scenario == .dislocated and cfg.gas_gwei == 0 and gpu_rank.best == null) return error.MissingProfit;
    sample.profitable = gpu_rank.profitable;
    if (gpu_rank.best) |best| {
        if (scenario == .balanced) return error.SpuriousProfit;
        const trade = cfg.candidate(best.index);
        sample.winner = .{
            .market = trade.market,
            .direction = if (trade.reverse) "B-A" else "A-B",
            .input_wei = trade.input(),
            .output_wei = best.output,
            .gas_wei = best.gas_cost,
            .net_wei = best.net,
        };
    }
    return sample;
}

fn summary(samples: []const Sample, comptime field: []const u8) stats.Summary {
    var values: [100]u64 = undefined;
    for (samples, 0..) |s, i| values[i] = @field(s, field);
    return .of(values[0..samples.len]);
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (@import("cli.zig").help(args)) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }
    const cfg = model.parse(args[1..]) catch {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        return 2;
    };
    const book = try Book.init(arena, cfg);
    var device = try gpu.engine.Engine.init(std.heap.c_allocator, .{
        .accounts = @intCast(cfg.count() + 16),
        .slots = @intCast(book.slots.len + 16),
        .max_txs = @intCast(cfg.count()),
        .data_bytes = @intCast(96 * cfg.count()),
        .blocking_wait = cfg.blocking_wait,
    });
    defer device.deinit();
    var cpu = try gpu.ref.Reference.init(std.heap.c_allocator, .osaka);
    defer cpu.deinit();
    const info = try host.describe(arena, init.io);
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.Writer.initStreaming(.stdout(), init.io, &buf);
    const out = &stdout.interface;
    var scratch: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer scratch.deinit();
    const samples = try arena.alloc(Sample, cfg.rounds);
    for ([_]model.Scenario{ .dislocated, .balanced }) |scenario| {
        const load = try host.load(arena, init.io);
        var resident: ?gpu.engine.Batch = null;
        for (0..cfg.warmup + cfg.rounds) |i| {
            defer _ = scratch.reset(.retain_capacity);
            const seed = cfg.seed +% i -% cfg.warmup;
            // Charge the initial encode to the measured series even after warmup.
            if (i == cfg.warmup) resident = null;
            const s = try measure(init.io, scratch.allocator(), cfg, book, &device, &cpu, scenario, seed, i % 2 == 0, &resident);
            if (i >= cfg.warmup) samples[i - cfg.warmup] = s;
        }
        const metal = summary(samples, "gpu_ns");
        const serial = summary(samples, "serial_ns");
        try std.json.Stringify.value(.{
            .scenario = @tagName(scenario),
            .config = cfg,
            .candidates = cfg.count(),
            .verified = true,
            .host = info,
            .busy = load.busy(),
            .load = load,
            .fork = "osaka",
            .gpu_search_ns = metal,
            .gpu_device_ns = summary(samples, "device_ns"),
            .serial_search_ns = serial,
            .gpu_candidates_per_s = stats.rate(cfg.count(), metal.median),
            .serial_candidates_per_s = stats.rate(cfg.count(), serial.median),
            .samples = samples,
        }, .{ .emit_nonportable_numbers_as_strings = true }, out);
        try out.writeByte('\n');
        try out.flush();
    }
    return 0;
}
