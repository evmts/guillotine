//! Multi-config ReleaseFast benchmark suite for World Chain (`480`, Jovian).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`)
//! across World Chain workloads (fee vaults, PBH bundle calldata, nullifier spending,
//! deposits) and enforces 0-tolerance gas, sender, fee-vault and post-state parity
//! across every configuration. PBH validation itself (decode, quota, Semaphore proofs)
//! is profile-independent and reported as microbenchmarks.

const std = @import("std");
const chains = @import("chains");
const workloads = @import("workloads.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const wc = chains.worldchain;
const EvmProfile = chains.EvmProfile;
const Stats = workloads.Stats;

const MicroRoots = struct {
    pub fn contains(_: *const MicroRoots, root: u256) bool {
        return root == wc.semaphore.test_vectors.ROOT;
    }
};

const Micro = struct {
    eip1559_ns: f64,
    decode_ns: f64,
    classify_ns: f64,
};

fn medianPerOp(samples: []u64, inner: usize) f64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[samples.len / 2])) / @as(f64, @floatFromInt(inner));
}

fn elapsedNs(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(@max(0, start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
}

/// `nextBaseFee` + `verifyBaseFee` over a Jovian parent with World Chain's live extraData.
fn benchEip1559(io: std.Io) !f64 {
    const live = [_]u8{ 0x01, 0, 0, 0, 0x64, 0, 0, 0, 0x16, 0, 0, 0, 0, 0, 0x07, 0xa1, 0x20 };
    var parent = wc.eip1559.Parent{
        .gas_limit = workloads.BLOCK_GAS_LIMIT,
        .gas_used = 40_000_000,
        .blob_gas_used = 1_000_000,
        .base_fee = 750_000,
        .extra_data = &live,
    };
    const inner: usize = 2_000;
    var samples: [60]u64 = undefined;
    for (&samples) |*sample| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u256 = 0;
        for (0..inner) |k| {
            // Vary the header and hide it from the optimizer so each call is computed.
            parent.gas_used = 1_000_000 + @as(u64, @intCast(k)) * 25_000;
            parent.base_fee = 750_000 + k;
            std.mem.doNotOptimizeAway(&parent);
            const next = try wc.eip1559.nextBaseFee(.mainnet, workloads.TIMESTAMP, parent);
            try wc.eip1559.verifyBaseFee(.mainnet, workloads.TIMESTAMP, parent, next);
            acc +%= next;
        }
        sample.* = elapsedNs(io, t0);
        std.mem.doNotOptimizeAway(acc);
    }
    return medianPerOp(&samples, inner);
}

/// Strict ABI decode of the two-UserOp bundle, and full PBH classification of it
/// (decode, quota, root, two Groth16 verifications).
fn benchPbh(io: std.Io) !struct { decode_ns: f64, classify_ns: f64 } {
    const roots = MicroRoots{};
    const ctx = wc.pbh.Context(MicroRoots){
        .entry_point = wc.system_contracts.PBH_ENTRY_POINT,
        .signature_aggregator = wc.system_contracts.MAINNET_PBH_SIGNATURE_AGGREGATOR,
        .limits = wc.pbh.Limits.MAINNET,
        .timestamp = workloads.TIMESTAMP,
        .roots = &roots,
    };
    const bundle: []const u8 = &workloads.PBH_BUNDLE;
    const inner: usize = 500;
    var decode_samples: [40]u64 = undefined;
    for (&decode_samples) |*sample| {
        const t0 = std.Io.Clock.awake.now(io);
        var ops: usize = 0;
        for (0..inner) |_| ops += try (try wc.pbh_abi.decodeBundle(bundle)).opCount();
        sample.* = elapsedNs(io, t0);
        std.mem.doNotOptimizeAway(ops);
    }
    var classify_samples: [20]u64 = undefined;
    for (&classify_samples) |*sample| {
        const t0 = std.Io.Clock.awake.now(io);
        const verdict = try wc.pbh.classify(ctx.entry_point, 1_000_000, bundle, ctx);
        sample.* = elapsedNs(io, t0);
        if (verdict != .pbh or verdict.pbh.payload_count != 2) return error.PbhBundleRejected;
    }
    return .{
        .decode_ns = medianPerOp(&decode_samples, inner),
        .classify_ns = medianPerOp(&classify_samples, 1),
    };
}

fn printJson(w: *std.Io.Writer, matrix: []const [EvmProfile.ALL.len]Stats, micro: Micro) !void {
    try w.writeAll("{\"chain\":\"worldchain\",\"chain_id\":480,\"spec\":\"jovian\",\"parity_ok\":true,");
    try w.print("\"eip1559_next_verify_ns\":{d:.2},\"pbh_decode_bundle_ns\":{d:.1},", .{
        micro.eip1559_ns,
        micro.decode_ns,
    });
    try w.print("\"pbh_classify_2_proofs_ns\":{d:.0},\"workloads\":[\n", .{micro.classify_ns});
    for (workloads.ALL, 0..) |spec, w_idx| {
        try w.print("  {{\"name\":\"{s}\",\"gas_used\":{d},\"profiles\":{{", .{
            spec.name,
            matrix[w_idx][0].digest.gas_used,
        });
        for (EvmProfile.ALL, 0..) |profile, p_idx| {
            const st = matrix[w_idx][p_idx];
            const sep = if (p_idx == 0) "" else ",";
            try w.print("{s}\"{s}\":{{\"median_ns\":{d:.1},\"p95_ns\":{d:.1},\"mgas_s\":{d:.1}}}", .{
                sep,
                profile.slug(),
                st.median_ns,
                st.p95_ns,
                st.mgas_per_sec,
            });
        }
        const comma = if (w_idx + 1 < workloads.ALL.len) "," else "";
        try w.print("}}}}{s}\n", .{comma});
    }
    try w.writeAll("]}\n");
}

fn printMarkdown(w: *std.Io.Writer, matrix: []const [EvmProfile.ALL.len]Stats, micro: Micro) !void {
    try w.writeAll("# World Chain (`480`, OP Stack `jovian`) Multi-Config Guillotine Benchmark\n\n");
    try w.print("- **0-tolerance parity:** `{d}/{d}` workloads x `7/7` profiles exact match " ++
        "(success, gas, sender, four fee vaults, storage)\n", .{ workloads.ALL.len, workloads.ALL.len });
    try w.print("- **EIP-1559 `nextBaseFee + verifyBaseFee` (Jovian extraData):** `{d:.2} ns/op`\n", .{
        micro.eip1559_ns,
    });
    try w.print("- **PBH `handleAggregatedOps` strict decode (2 UserOps):** `{d:.1} ns/op`\n", .{micro.decode_ns});
    try w.print("- **PBH classify (decode + quota + root + 2 Semaphore proofs):** `{d:.0} ns/op`\n\n", .{
        micro.classify_ns,
    });
    try w.writeAll("| Workload | Gas | portable (ns) | optimized (ns) | keccak (ns) | jit-bal (ns) | " ++
        "jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
    try w.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (workloads.ALL, 0..) |spec, w_idx| {
        const row = matrix[w_idx];
        var best_ns = row[0].median_ns;
        for (row) |st| best_ns = @min(best_ns, st.median_ns);
        const speedup = if (best_ns > 0) row[0].median_ns / best_ns else 1.0;
        try w.print("| `{s}` | {d} |", .{ spec.name, row[0].digest.gas_used });
        for (row) |st| try w.print(" {d:.0} |", .{st.median_ns});
        try w.print(" **{d:.2}x** |\n", .{speedup});
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    var json_mode = false;
    var args_it = try init.minimal.args.iterateAllocator(allocator);
    defer args_it.deinit();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) json_mode = true;
    }

    var matrix: [workloads.ALL.len][EvmProfile.ALL.len]Stats = undefined;
    for (workloads.ALL, 0..) |spec, w_idx| {
        inline for (EvmProfile.ALL, 0..) |profile, p_idx| {
            const st = try workloads.run(profile, io, allocator, spec, spec.warmup, spec.iters);
            if (!st.digest.success) return error.BenchmarkTxFailed;
            matrix[w_idx][p_idx] = st;
            // 0-tolerance parity gate against the portable baseline.
            if (p_idx > 0 and !std.meta.eql(matrix[w_idx][0].digest, st.digest)) {
                std.log.err("PARITY MISMATCH on {s} profile {s}", .{ spec.name, profile.slug() });
                return error.ParityMismatch;
            }
        }
    }
    const pbh_micro = try benchPbh(io);
    const micro = Micro{
        .eip1559_ns = try benchEip1559(io),
        .decode_ns = pbh_micro.decode_ns,
        .classify_ns = pbh_micro.classify_ns,
    };

    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;
    if (json_mode) try printJson(w, &matrix, micro) else try printMarkdown(w, &matrix, micro);
    try stdout.interface.flush();
}
