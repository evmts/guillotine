//! Multi-config ReleaseFast benchmark suite for Monad (`143`, MONAD_EIGHT).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`)
//! across Monad-specific workloads and enforces 0-tolerance parity of gas used, gas
//! billed, burned base fee, beneficiary tip, sender balance and post-state storage
//! across every configuration.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const monad = chains.monad;
const host_common = chains.host_common;
const MonadHost = chains.MonadHost;
const EvmProfile = chains.EvmProfile;
const Address = voltaire.Address;
const Database = evm.Database;

const MON: u256 = 1_000_000_000_000_000_000;
const GWEI: u64 = 1_000_000_000;
const BASE_FEE: u64 = 100 * GWEI;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const COINBASE = Address.fromU256(0xC01B);

/// 200-iteration arithmetic compute loop storing a checksum into slot 0.
const COMPUTE_CODE = [_]u8{
    0x60, 0x00, // PUSH1 0 (acc)
    0x60, 0xc8, // PUSH1 200 (i)
    0x5b, // JUMPDEST (pc=4)
    0x80, // DUP1 (i) -> [i, i, acc]
    0x19, // NOT(i) -> [~i, i, acc]
    0x81, // DUP2 (i) -> [i, ~i, i, acc]
    0x01, // ADD -> [term, i, acc]
    0x90, // SWAP1 -> [i, term, acc]
    0x91, // SWAP2 -> [acc, term, i]
    0x01, // ADD -> [acc+term, i]
    0x90, // SWAP1 -> [i, acc+term]
    0x60, 0x01, // PUSH1 1 -> [1, i, acc]
    0x90, // SWAP1 -> [i, 1, acc]
    0x03, // SUB -> [i-1, acc]
    0x80, // DUP1
    0x60, 0x04, // PUSH1 4
    0x57, // JUMPI
    0x50, // POP i
    0x60, 0x00, // PUSH1 0
    0x55, // SSTORE(0, acc)
    0x00, // STOP
};

/// Repeated keccak256 mapping slot derivation (64 iterations) + SSTORE(0, acc).
/// Exercises Solidity mapping lookups and highlights `enable_keccak_cache`.
const KECCAK_MAPPING_CODE = [_]u8{
    0x60, 0x00, // acc = 0
    0x60, 0x40, // i = 64
    0x5b, // JUMPDEST (pc=4)
    0x60, 0x01, // key = 1 (repeated hot mapping key)
    0x60, 0x00,
    0x52, // MSTORE(0, 1)
    0x60, 0x02, // slot = 2
    0x60, 0x20,
    0x52, // MSTORE(32, 2)
    0x60,
    0x40,
    0x60,
    0x00,
    0x20, // KECCAK256(0, 64) -> [hash, i, acc]
    0x90, // SWAP1 -> [i, hash, acc]
    0x91, // SWAP2 -> [acc, hash, i]
    0x18, // XOR -> [acc^hash, i]
    0x90, // SWAP1 -> [i, acc^hash]
    0x60,
    0x01,
    0x90,
    0x03, // i -= 1
    0x80,
    0x60,
    0x04,
    0x57, // JUMPI
    0x50,
    0x60,
    0x00,
    0x55, // SSTORE(0, acc)
    0x00,
};

/// 64 constant-product AMM swap quotes: out = (dx * 997 * y) / (x * 1000 + dx * 997).
const AMM_QUOTE_CODE = [_]u8{
    0x60, 0x00, // acc = 0
    0x60, 0x40, // i = 64
    0x5b, // JUMPDEST (pc=4)
    0x63, 0x00, 0x0f, 0x42, 0x40, // PUSH4 1_000_000 (x)
    0x63, 0x00, 0x1e, 0x84, 0x80, // PUSH4 2_000_000 (y)
    0x61, 0x03, 0xe8, // PUSH2 1000 (dx)
    0x61, 0x03, 0xe5, // PUSH2 997
    0x02, // [dx997, y, x, i, acc]
    0x80, // [dx997, dx997, y, x, i, acc]
    0x82, // [y, dx997, dx997, y, x, i, acc]
    0x02, // [num, dx997, y, x, i, acc]
    0x90, // [dx997, num, y, x, i, acc]
    0x83, // [x, dx997, num, y, x, i, acc]
    0x61, 0x03, 0xe8, // [1000, x, dx997, num, y, x, i, acc]
    0x02, // [x1000, dx997, num, y, x, i, acc]
    0x01, // [denom, num, y, x, i, acc]
    0x90, // [num, denom, y, x, i, acc]
    0x04, // [out, y, x, i, acc]
    0x91, // SWAP2 -> [x, y, out, i, acc]
    0x50, // POP x
    0x50, // POP y -> [out, i, acc]
    0x90, // SWAP1 -> [i, out, acc]
    0x91, // SWAP2 -> [acc, out, i]
    0x01, // ADD -> [acc+out, i]
    0x90, // SWAP1 -> [i, acc+out]
    0x60,
    0x01,
    0x90,
    0x03, // i -= 1
    0x80,
    0x60,
    0x04,
    0x57, // JUMPI
    0x50,
    0x60,
    0x00,
    0x55, // SSTORE(0, acc)
    0x00,
};

/// 32 cold `SLOAD`s (8100 gas each under Monad pricing version 1) + SSTORE(0, 1).
const COLD_SWEEP_CODE = [_]u8{
    0x60, 0x20, // i = 32
    0x5b, // JUMPDEST (pc=2)
    0x80, 0x54, 0x50, // DUP1; SLOAD; POP
    0x60, 0x01, 0x90, 0x03, // i -= 1
    0x80, 0x60, 0x02, 0x57, // DUP1; PUSH1 2; JUMPI
    0x50, 0x60, 0x01, 0x60, 0x00, 0x55, // POP; SSTORE(0, 1)
    0x00,
};

/// `PUSH3 98304; PUSH1 0; RETURN`: deploys a 96 KiB contract.
const INIT_96K = [_]u8{ 0x62, 0x01, 0x80, 0x00, 0x60, 0x00, 0xf3 };

/// `getEpoch()` on the staking contract.
const GET_EPOCH = [_]u8{ 0x75, 0x79, 0x91, 0xa8 };

const P256_VECTOR_HEX =
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
    "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
    "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
    "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
    "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e";

const Workload = enum {
    mon_transfer,
    compute_loop,
    keccak_mapping_64,
    amm_quote_64,
    cold_sload_sweep_32,
    ecrecover_repriced,
    p256_verify,
    staking_get_epoch,
    deploy_96kb,
    staking_epoch_syscall,

    pub const ALL = [_]Workload{
        .mon_transfer,
        .compute_loop,
        .keccak_mapping_64,
        .amm_quote_64,
        .cold_sload_sweep_32,
        .ecrecover_repriced,
        .p256_verify,
        .staking_get_epoch,
        .deploy_96kb,
        .staking_epoch_syscall,
    };

    pub fn name(self: Workload) []const u8 {
        return switch (self) {
            .mon_transfer => "mon_transfer_gas_limit_charged",
            .compute_loop => "compute_loop_200",
            .keccak_mapping_64 => "keccak_mapping_slot_64",
            .amm_quote_64 => "amm_constant_product_64",
            .cold_sload_sweep_32 => "cold_sload_8100_sweep_32",
            .ecrecover_repriced => "ecrecover_6000_repriced",
            .p256_verify => "p256_verify_6900",
            .staking_get_epoch => "staking_precompile_get_epoch",
            .deploy_96kb => "deploy_96kib_contract",
            .staking_epoch_syscall => "staking_epoch_change_system_tx",
        };
    }

    fn gasLimit(self: Workload) u64 {
        return if (self == .deploy_96kb) 25_000_000 else 1_000_000;
    }
};

const ParityDigest = struct {
    gas_used: u64,
    gas_billed: u64,
    base_fee_paid: u256,
    priority_fee_paid: u256,
    sender_balance: u256,
    coinbase_balance: u256,
    slot0: u256,
    output_len: usize,
};

const SampleStats = struct {
    median_ns: f64,
    mean_ns: f64,
    p95_ns: f64,
    gas_used: u64,
    mgas_per_sec: f64,
    digest: ParityDigest,
};

fn computeStats(samples: []u64, gas_used: u64, digest: ParityDigest) SampleStats {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const n = samples.len;
    const median: f64 = if (n % 2 == 1)
        @floatFromInt(samples[n / 2])
    else
        @as(f64, @floatFromInt(samples[n / 2 - 1] + samples[n / 2])) / 2.0;
    var sum: u128 = 0;
    for (samples) |s| sum += s;
    const mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n));
    const p95_idx = @min(n - 1, (n * 95 + 99) / 100 - 1);
    const p95: f64 = @floatFromInt(samples[p95_idx]);
    const mgas = if (median > 0) (@as(f64, @floatFromInt(gas_used)) * 1_000.0) / median else 0;
    return .{
        .median_ns = median,
        .mean_ns = mean,
        .p95_ns = p95,
        .gas_used = gas_used,
        .mgas_per_sec = mgas,
        .digest = digest,
    };
}

fn benchWorkloadForProfile(
    io: std.Io,
    allocator: std.mem.Allocator,
    comptime profile: EvmProfile,
    workload: Workload,
    p256_vec: *const [160]u8,
) !SampleStats {
    var db = Database.init(allocator);
    defer db.deinit();

    try db.set_account(SENDER.bytes, .{
        .balance = 10_000 * MON,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });

    const code: ?[]const u8 = switch (workload) {
        .compute_loop => &COMPUTE_CODE,
        .keccak_mapping_64 => &KECCAK_MAPPING_CODE,
        .amm_quote_64 => &AMM_QUOTE_CODE,
        .cold_sload_sweep_32 => &COLD_SWEEP_CODE,
        else => null,
    };
    if (code) |c| {
        const hash = try db.set_code(c);
        try db.set_account(CONTRACT.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = hash,
            .storage_root = @splat(0),
        });
    }

    const blk = host_common.Block{
        .chain_id = 143,
        .number = 40_000_000,
        .timestamp = 1_763_649_000,
        .gas_limit = 200_000_000,
        .coinbase = COINBASE,
        .base_fee = BASE_FEE,
    };

    var host = try MonadHost(.mainnet, .MONAD_EIGHT, profile).init(allocator, &db, blk);
    defer host.deinit();

    // Warmup >= 20 calls so balanced JIT (thr=16) compiles before measurement.
    const warmup: usize = if (workload == .deploy_96kb) 4 else 24;
    const iters: usize = if (workload == .deploy_96kb) 20 else 80;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);

    var digest: ParityDigest = undefined;
    const ecrecover_input: [128]u8 = @splat(0);
    const epoch_call = monad.system.encodeOnEpochChange(7);

    var i: usize = 0;
    while (i < warmup + iters) : (i += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        var res = switch (workload) {
            .staking_epoch_syscall => try host.executeSystemTransaction(.{ .nonce = 0, .input = &epoch_call }),
            else => try host.execute(.{
                .kind = .eip1559,
                .sender = SENDER,
                .to = switch (workload) {
                    .mon_transfer => RECIPIENT,
                    .ecrecover_repriced => monad.precompiles.ECRECOVER_ADDRESS,
                    .p256_verify => monad.precompiles.P256_VERIFY_ADDRESS,
                    .staking_get_epoch => monad.precompiles.STAKING_ADDRESS,
                    .deploy_96kb => null,
                    else => CONTRACT,
                },
                .nonce = 0,
                .gas_limit = workload.gasLimit(),
                .fee = .{ .dynamic = .{
                    .max_fee_per_gas = 102 * GWEI,
                    .max_priority_fee_per_gas = 2 * GWEI,
                } },
                .value = if (workload == .mon_transfer) 1_000_000_000 else 0,
                .input = switch (workload) {
                    .ecrecover_repriced => &ecrecover_input,
                    .p256_verify => p256_vec,
                    .staking_get_epoch => &GET_EPOCH,
                    .deploy_96kb => &INIT_96K,
                    else => &.{},
                },
            }),
        };
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer res.deinit(allocator);
        if (!res.success) return error.BenchmarkTxFailed;
        if (workload == .deploy_96kb) {
            const deployed = res.created_address orelse return error.BenchmarkTxFailed;
            const account = (try db.get_account(deployed.bytes)) orelse return error.BenchmarkTxFailed;
            if ((try db.get_code(account.code_hash)).len != 98_304) return error.BenchmarkTxFailed;
        }

        const slot_addr = if (workload == .staking_epoch_syscall) monad.precompiles.STAKING_ADDRESS else CONTRACT;
        const slot_key: u256 = if (workload == .staking_epoch_syscall) 1 else 0;
        digest = .{
            .gas_used = res.gas_used,
            .gas_billed = res.gas_billed,
            .base_fee_paid = res.base_fee_paid,
            .priority_fee_paid = res.priority_fee_paid,
            .sender_balance = (try db.get_account(SENDER.bytes)).?.balance,
            .coinbase_balance = if (try db.get_account(COINBASE.bytes)) |a| a.balance else 0,
            .slot0 = try db.get_storage(slot_addr.bytes, slot_key),
            .output_len = res.output.len,
        };
        try db.revert_to_snapshot(snap);
        if (i >= warmup) samples[i - warmup] = dt;
    }

    return computeStats(samples, digest.gas_used, digest);
}

fn benchMicroBaseFee(io: std.Io) f64 {
    const parent = monad.base_fee.State{ .base_fee = 250 * GWEI, .trend = 0, .moment = 400_000_000_000_000 };
    const batches: usize = 60;
    const inner: usize = 2_000;
    var samples: [batches]u64 = undefined;
    for (0..batches) |b| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u64 = 0;
        for (0..inner) |n| {
            const usage: u64 = 100_000_000 + @as(u64, @intCast(n)) * 40_000;
            const next = monad.base_fee.next(200_000_000, usage, parent) catch monad.base_fee.State.GENESIS;
            acc +%= next.base_fee;
        }
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
        samples[b] = dt;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[batches / 2])) / @as(f64, @floatFromInt(inner));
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

    var p256_vec: [160]u8 = undefined;
    _ = try std.fmt.hexToBytes(&p256_vec, P256_VECTOR_HEX);

    var matrix: [Workload.ALL.len][EvmProfile.ALL.len]SampleStats = undefined;

    for (Workload.ALL, 0..) |wl, w_idx| {
        inline for (EvmProfile.ALL, 0..) |profile, p_idx| {
            const st = try benchWorkloadForProfile(io, allocator, profile, wl, &p256_vec);
            matrix[w_idx][p_idx] = st;
            // 0-tolerance parity gate against portable baseline.
            if (p_idx > 0) {
                const base = matrix[w_idx][0].digest;
                if (!std.meta.eql(base, st.digest)) {
                    std.log.err("PARITY MISMATCH on {s} profile {s}", .{ wl.name(), profile.slug() });
                    return error.ParityMismatch;
                }
            }
        }
    }

    const base_fee_ns = benchMicroBaseFee(io);

    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;

    if (json_mode) {
        try w.writeAll("{\"chain\":\"monad\",\"chain_id\":143,\"spec\":\"monad-eight\",\"parity_ok\":true,");
        try w.print("\"base_fee_next_ns\":{d:.2},\"workloads\":[\n", .{base_fee_ns});
        for (Workload.ALL, 0..) |wl, w_idx| {
            try w.print("  {{\"name\":\"{s}\",\"gas_used\":{d},\"profiles\":{{", .{
                wl.name(),
                matrix[w_idx][0].gas_used,
            });
            for (EvmProfile.ALL, 0..) |prof, p_idx| {
                const st = matrix[w_idx][p_idx];
                const sep = if (p_idx == 0) "" else ",";
                try w.print("{s}\"{s}\":{{\"median_ns\":{d:.1},\"p95_ns\":{d:.1},\"mgas_s\":{d:.1}}}", .{
                    sep,
                    prof.slug(),
                    st.median_ns,
                    st.p95_ns,
                    st.mgas_per_sec,
                });
            }
            const comma = if (w_idx + 1 < Workload.ALL.len) "," else "";
            try w.print("}}}}{s}\n", .{comma});
        }
        try w.writeAll("]}\n");
    } else {
        try w.writeAll("# Monad (`143`, `MONAD_EIGHT`) Multi-Config Guillotine Benchmark\n\n");
        try w.print(
            "- **0-tolerance parity:** `{d}/{d}` workloads x `7/7` profiles exact match " ++
                "(gas used, gas billed, burned base fee, tip, sender, storage)\n",
            .{ Workload.ALL.len, Workload.ALL.len },
        );
        try w.print("- **Monad base fee controller `next`:** `{d:.2} ns/op`\n\n", .{base_fee_ns});
        try w.writeAll("| Workload | Gas | portable (ns) | optimized (ns) | keccak (ns) | jit-bal (ns) | jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
        try w.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
        for (Workload.ALL, 0..) |wl, w_idx| {
            const base_ns = matrix[w_idx][0].median_ns;
            var best_ns = base_ns;
            for (matrix[w_idx]) |st| best_ns = @min(best_ns, st.median_ns);
            const speedup = if (best_ns > 0) base_ns / best_ns else 1.0;
            try w.print(
                "| `{s}` | {d} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | **{d:.2}x** |\n",
                .{
                    wl.name(),
                    matrix[w_idx][0].gas_used,
                    matrix[w_idx][0].median_ns,
                    matrix[w_idx][1].median_ns,
                    matrix[w_idx][2].median_ns,
                    matrix[w_idx][3].median_ns,
                    matrix[w_idx][4].median_ns,
                    matrix[w_idx][5].median_ns,
                    matrix[w_idx][6].median_ns,
                    speedup,
                },
            );
        }
    }
    try stdout.interface.flush();
}
