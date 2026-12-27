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
    \\guillotine-gpu-mev [--markets 64] [--sizes 32] [--seed 901] [--gas-gwei 20] [--warmup 3] [--rounds 12] [--reuse-input 0] [--blocking-wait 0] [--gpu-reduce 0] [--fuse-reduce 0] [--compact-lanes 0] [--profile 0]
    \\  Set --profile 1 for separate execution and settlement device timers. Incompatible with fusion.
    \\  Set --reuse-input 1 to encode the fixed grid once per measured series and reuse its GPU buffers.
    \\  Set --gpu-reduce 1 for standalone reduction; add --fuse-reduce 1 to try the first EVM command.
    \\  Fusion requires one full-range launch; retries fall back to standalone. Full verification stays on.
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

const Sample = struct {
    seed: u64,
    reused_input: bool = false,
    state_load_ns: u64 = 0,
    device_exec_ns: u64 = 0,
    device_settle_ns: u64 = 0,
    encode_ns: u64 = 0,
    execute_ns: u64 = 0,
    execute_thread_ns: u64 = 0,
    submit_ns: u64 = 0,
    submit_thread_ns: u64 = 0,
    wait_ns: u64 = 0,
    decode_ns: u64 = 0,
    rank_ns: u64 = 0,
    reduction_ns: u64 = 0,
    reduction_device_ns: u64 = 0,
    reduced_search_ns: u64 = 0,
    reduction_groups: u32 = 0,
    reduction_fused: bool = false,
    reduction_appended: bool = false,
    launches: u32 = 0,
    parts: u32 = 0,
    rounds: u32 = 0,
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
    reducer: ?*gpu.mev_reduce.Reducer,
) !Sample {
    book.reset(scenario, seed);
    try cpu.load(book.accounts);
    const loading = now(io);
    try device.load(book.accounts);
    const state_load_ns = now(io) - loading;
    var actual: []const types.Receipt = undefined;
    var expected: []const types.Receipt = undefined;
    var gpu_rank: model.Ranking = undefined;
    var cpu_rank: model.Ranking = undefined;
    var compact: ?model.Ranking = null;
    var sample: Sample = .{ .seed = seed, .gpu_ns = 0, .serial_ns = 0, .device_ns = 0, .profitable = 0 };
    sample.state_load_ns = state_load_ns;
    for ([_]bool{ gpu_first, !gpu_first }) |metal| {
        const start = now(io);
        if (metal) {
            const batch = if (resident.*) |old| try device.reuse(old) else try device.encode(book.txs);
            const encoded = now(io);
            const before_cpu = host.threadTime();
            const settings: gpu.mev_reduce.Settings = .{
                .count = @intCast(cfg.count()),
                .sizes = @intCast(cfg.sizes),
                .step = model.ether / 4,
                .price = @as(u256, cfg.gas_gwei) * 1_000_000_000,
            };
            var request: ?gpu.mev_reduce.Request = if (cfg.fuse_reduce and reducer != null)
                .{ .reducer = reducer.?, .settings = settings, .io = io, .thread_time = host.threadTime }
            else
                null;
            var submitted: u64 = undefined;
            var submitted_cpu: u64 = undefined;
            const outcome = if (request) |*attached| blk: {
                const result = try device.executeQuote(batch, book.block, attached);
                submitted_cpu = attached.submitted_cpu;
                submitted = attached.submitted_ns;
                break :blk result;
            } else blk: {
                try device.submit(batch, book.block);
                submitted_cpu = host.threadTime();
                submitted = now(io);
                break :blk try device.finish();
            };
            const after_cpu = host.threadTime();
            const executed = now(io);
            if (outcome != .committed) return error.Refused;
            var decode_start = executed;
            if (reducer) |processor| {
                const reduced = if (request) |*attached|
                    try attached.take(device, outcome)
                else
                    try processor.runCommitted(device, outcome, settings);
                compact = .{
                    .profitable = reduced.ranking.profitable,
                    .best = if (reduced.ranking.best) |best| .{
                        .index = best.index,
                        .net = best.net,
                        .output = best.output,
                        .gas_cost = best.gas_cost,
                    } else null,
                };
                decode_start = now(io);
                sample.reduced_search_ns = decode_start - start;
                sample.reduction_ns = decode_start - executed;
                sample.reduction_device_ns = reduced.device_ns;
                sample.reduction_groups = reduced.groups;
                sample.reduction_fused = reduced.fused;
                sample.reduction_appended = if (request) |attached| attached.appended else false;
            }
            actual = try device.receipts(arena, outcome);
            const decoded = now(io);
            gpu_rank = try model.rank(cfg, actual);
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
            sample.decode_ns = decoded - decode_start;
            sample.rank_ns = end - decoded;
            sample.reused_input = resident.* != null;
            if (cfg.reuse_input) resident.* = batch;
            sample.device_ns = outcome.committed.gpu_ns;
            if (cfg.profile) {
                // Engine.wait accumulates both command durations in gpu_ns.
                // Stats.settle_ns is host time and must never enter this sum.
                const exec_ns = outcome.committed.exec_ns;
                if (exec_ns == 0 or exec_ns >= sample.device_ns) return error.InvalidTiming;
                sample.device_exec_ns = exec_ns;
                sample.device_settle_ns = sample.device_ns - exec_ns;
            }
            sample.launches = outcome.committed.launches;
            sample.parts = outcome.committed.parts;
            sample.rounds = outcome.committed.rounds;
            sample.compiled = outcome.committed.compiled;
            sample.interpreted = outcome.committed.interpreted;
            if (sample.compiled + sample.interpreted != cfg.count()) return error.MissingExecution;
        } else {
            expected = try cpu.execute(arena, book.txs, book.block);
            cpu_rank = try model.rank(cfg, expected);
            sample.serial_ns = now(io) - start;
        }
    }
    if (sample.device_ns == 0 or sample.gpu_ns == 0 or sample.serial_ns == 0) return error.InvalidTiming;
    if (sample.gpu_ns != sample.encode_ns + sample.execute_ns + sample.reduction_ns +
        sample.decode_ns + sample.rank_ns) return error.InvalidTiming;
    if (compact != null and sample.reduced_search_ns !=
        sample.encode_ns + sample.execute_ns + sample.reduction_ns) return error.InvalidTiming;
    const state = try device.dump(arena);
    const report = gpu.diff.compare(
        .{ .receipts = expected, .state = try cpu.dump(arena) },
        .{ .receipts = actual, .state = state },
    );
    if (!report.equal() or !std.meta.eql(gpu_rank, cpu_rank)) return error.ResultsDiffer;
    // Independent indexed, full-width oracle, outside both timed regions.
    const oracle = try model.rankWide(cfg, expected);
    if (!std.meta.eql(cpu_rank, oracle)) return error.RankingDiffers;
    if (compact) |ranking| {
        if (!std.meta.eql(ranking, cpu_rank)) return error.ReductionDiffers;
        if ((!sample.reduction_fused and sample.reduction_device_ns == 0) or sample.reduced_search_ns == 0) return error.InvalidTiming;
    }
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
        .classes = cfg.classes(),
        .profile = cfg.profile,
    });
    defer device.deinit();
    var reducer: ?gpu.mev_reduce.Reducer = null;
    defer if (reducer) |*processor| processor.deinit();
    if (cfg.gpu_reduce) {
        reducer = gpu.mev_reduce.Reducer.init(device.core.dev, @intCast(cfg.count())) catch |err| switch (err) {
            error.UnsupportedReduction => null,
            else => return err,
        };
    }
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
            const s = try measure(
                init.io,
                scratch.allocator(),
                cfg,
                book,
                &device,
                &cpu,
                scenario,
                seed,
                i % 2 == 0,
                &resident,
                if (reducer) |*processor| processor else null,
            );
            if (i >= cfg.warmup) samples[i - cfg.warmup] = s;
        }
        var fused: usize = 0;
        var appended: usize = 0;
        for (samples) |sample| {
            fused += @intFromBool(sample.reduction_fused);
            appended += @intFromBool(sample.reduction_appended);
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
            .gpu_state_load_ns = summary(samples, "state_load_ns"),
            .gpu_device_exec_ns = if (cfg.profile) summary(samples, "device_exec_ns") else null,
            .gpu_device_settle_ns = if (cfg.profile) summary(samples, "device_settle_ns") else null,
            .reduction_mode = if (reducer == null)
                (if (cfg.gpu_reduce) "cpu_unsupported_group" else "cpu")
            else if (!cfg.fuse_reduce) "standalone" else if (fused == samples.len) "fused" else if (fused == 0) "standalone_fallback" else "mixed",
            .first_class = cfg.classes()[0],
            .scratch_bytes = device.core.launcher.lanes.bytes(),
            .fused_samples = fused,
            .appended_samples = appended,
            .gpu_reduced_search_ns = if (reducer != null) summary(samples, "reduced_search_ns") else null,
            .gpu_reduction_device_ns = if (reducer != null and fused == 0) summary(samples, "reduction_device_ns") else null,
            .gpu_reduced_candidates_per_s = if (reducer != null)
                stats.rate(cfg.count(), summary(samples, "reduced_search_ns").median)
            else
                null,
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
