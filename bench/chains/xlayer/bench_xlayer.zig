//! Multi-config ReleaseFast benchmark suite for X Layer (`196`, OP Stack Jovian).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`)
//! across X Layer workloads and enforces 0-tolerance gas, sender, four-vault
//! (`SequencerFeeVault`, `BaseFeeVault`, `L1FeeVault`, `OperatorFeeVault`) and
//! post-state parity across every configuration.
//!
//! Block context is Mainnet block `77_787_731`: Jovian, 210M gas, base fee at the
//! 20,000,000 wei minimum. `observed` workloads use the `L1Block` storage of that
//! block (all fee scalars zero); `da_priced` workloads set non-zero scalars so the
//! Fjord FastLZ L1 data fee and the Jovian operator fee are charged.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const xl = chains.xlayer;
const sc = xl.system_contracts;
const host_mod = chains.hosts.xlayer;
const XLayerHost = chains.XLayerHost;
const EvmProfile = chains.EvmProfile;
const Address = voltaire.Address;
const Database = evm.Database;

const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const BASE_FEE: u64 = 20_000_000;
const MAX_FEE: u64 = 30_000_000;
const PRIO_FEE: u64 = 5_000_000;

/// Non-zero `L1Block` scalars: X Layer's observed L1 fees with OP Mainnet-scale scalars.
const DA_PRICED = xl.L1FeeParams{
    .l1_base_fee = 176_631_838,
    .l1_blob_base_fee = 8_281_083,
    .base_fee_scalar = 5_227,
    .blob_base_fee_scalar = 1_014_213,
    .operator_fee_scalar = 3,
    .operator_fee_constant = 1_000,
};

/// 200-iteration arithmetic loop storing the sum into slot 0.
const COMPUTE_LOOP_CODE = [_]u8{
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// Repeated keccak256 mapping slot derivation (64 iterations) + SSTORE(0, acc).
const KECCAK_MAPPING_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60,
    0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57,
    0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 constant-product AMM swap quotes: out = (dx * 997 * y) / (x * 1000 + dx * 997).
const AMM_QUOTE_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61,
    0x03, 0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01,
    0x90, 0x04, 0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// SSTORE(0, CALLDATALOAD(0)); STOP.
const STORE_WORD_CODE = [_]u8{ 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00 };
/// SSTORE(0, CALLVALUE); STOP.
const STORE_VALUE_CODE = [_]u8{ 0x34, 0x60, 0x00, 0x55, 0x00 };
/// RETURN(0, 1024): deploys 1 KiB of zero bytes.
const INIT_1K = [_]u8{ 0x61, 0x04, 0x00, 0x60, 0x00, 0xf3 };

const P256_VECTOR_HEX =
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
    "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
    "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
    "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
    "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e";

const Workload = enum {
    okb_transfer,
    compute_loop,
    keccak_mapping_64,
    amm_quote_64,
    p256_verify_rip7212,
    okb_deposit_mint,
    da_priced_calldata_2k,
    da_priced_create_1k,

    pub const ALL = [_]Workload{
        .okb_transfer,
        .compute_loop,
        .keccak_mapping_64,
        .amm_quote_64,
        .p256_verify_rip7212,
        .okb_deposit_mint,
        .da_priced_calldata_2k,
        .da_priced_create_1k,
    };

    pub fn name(self: Workload) []const u8 {
        return switch (self) {
            .okb_transfer => "okb_transfer_fee_vaults",
            .compute_loop => "compute_loop_200",
            .keccak_mapping_64 => "keccak_mapping_slot_64",
            .amm_quote_64 => "amm_constant_product_64",
            .p256_verify_rip7212 => "p256_verify_rip7212",
            .okb_deposit_mint => "okb_deposit_mint_0x7e",
            .da_priced_calldata_2k => "da_priced_calldata_2k_fastlz",
            .da_priced_create_1k => "da_priced_create_1k_operator_fee",
        };
    }

    fn code(self: Workload) ?[]const u8 {
        return switch (self) {
            .compute_loop => &COMPUTE_LOOP_CODE,
            .keccak_mapping_64 => &KECCAK_MAPPING_CODE,
            .amm_quote_64 => &AMM_QUOTE_CODE,
            .okb_deposit_mint => &STORE_VALUE_CODE,
            .da_priced_calldata_2k => &STORE_WORD_CODE,
            else => null,
        };
    }

    fn l1Params(self: Workload) xl.L1FeeParams {
        return switch (self) {
            .da_priced_calldata_2k, .da_priced_create_1k => DA_PRICED,
            else => xl.L1FeeParams.OBSERVED,
        };
    }
};

/// Calldata mixing zero runs, counters and high-entropy bytes, like ABI-encoded
/// arguments. Mirrored by `make_payload` in compare/src/main.rs.
fn fillPayload(out: []u8) void {
    for (out, 0..) |*byte, i| {
        byte.* = if (i % 32 < 12)
            0
        else if (i % 64 < 28)
            @as(u8, @truncate(i / 4))
        else
            @as(u8, @truncate(i *% 131 +% 17));
    }
    out[0] = 0x2a;
}

const ParityDigest = struct {
    gas_used: u64,
    sender_bal: u256,
    vault_bals: [4]u256,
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

const Inputs = struct {
    p256_vec: [160]u8,
    payload: [2048]u8,
    /// Type byte, 100 bytes standing in for the signed header fields, then the calldata.
    envelope: [1 + 100 + 2048]u8,
    envelope_len: usize,
};

fn buildInputs(workload: Workload) !Inputs {
    var in: Inputs = undefined;
    _ = try std.fmt.hexToBytes(&in.p256_vec, P256_VECTOR_HEX);
    fillPayload(&in.payload);
    const data = txInput(workload, &in);
    in.envelope[0] = if (workload == .okb_deposit_mint) 0x7e else 0x02;
    @memset(in.envelope[1..101], 0xab);
    @memcpy(in.envelope[101 .. 101 + data.len], data);
    in.envelope_len = 101 + data.len;
    return in;
}

fn txInput(workload: Workload, in: *const Inputs) []const u8 {
    return switch (workload) {
        .p256_verify_rip7212 => &in.p256_vec,
        .da_priced_calldata_2k => &in.payload,
        .da_priced_create_1k => &INIT_1K,
        else => &.{},
    };
}

fn buildTx(workload: Workload, in: *const Inputs) host_mod.Transaction {
    var tx = host_mod.Transaction{
        .sender = SENDER,
        .envelope = in.envelope[0..in.envelope_len],
        .gas_limit = 1_000_000,
        .base_fee = BASE_FEE,
        .nonce = 0,
        .to = switch (workload) {
            .okb_transfer => RECIPIENT,
            .p256_verify_rip7212 => xl.precompiles.P256_VERIFY_ADDRESS,
            .da_priced_create_1k => null,
            else => CONTRACT,
        },
        .input = txInput(workload, in),
        .is_call = workload != .da_priced_create_1k,
    };
    switch (workload) {
        .okb_deposit_mint => {
            tx.value = sc.OKB;
            tx.deposit = host_mod.DepositParts.deposit(@splat(0x11), 3 * sc.OKB, false);
        },
        else => {
            if (workload == .okb_transfer) tx.value = 1_000_000_000;
            tx.fee = .{ .dynamic = .{ .max_fee_per_gas = MAX_FEE, .max_priority_fee_per_gas = PRIO_FEE } };
        },
    }
    return tx;
}

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

fn benchWorkloadForProfile(
    io: std.Io,
    allocator: std.mem.Allocator,
    comptime profile: EvmProfile,
    workload: Workload,
) !SampleStats {
    var db = Database.init(allocator);
    defer db.deinit();
    try db.set_account(SENDER.bytes, .{
        .balance = 10_000 * sc.OKB,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    if (workload.code()) |c| {
        const hash = try db.set_code(c);
        try db.set_account(CONTRACT.bytes, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    }

    var host = try XLayerHost(.mainnet, .JOVIAN, profile).init(allocator, &db, .{
        .chain_id = 196,
        .number = 77_787_731,
        .timestamp = 1_796_556_767,
        .gas_limit = 210_000_000,
        .coinbase = sc.SEQUENCER_FEE_VAULT,
        .base_fee = BASE_FEE,
    });
    defer host.deinit();
    try host.applyL1Attributes(workload.l1Params());

    const in = try buildInputs(workload);
    const tx = buildTx(workload, &in);
    // Warmup >= 20 calls so balanced JIT (thr=16) compiles before measurement.
    const warmup: usize = 24;
    const iters: usize = 80;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);

    var digest: ParityDigest = undefined;
    var i: usize = 0;
    while (i < warmup + iters) : (i += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        var res = try host.execute(tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer res.deinit(allocator);
        if (!res.success) return error.BenchmarkTxFailed;

        digest = .{
            .gas_used = res.gas_used,
            .sender_bal = try balanceOf(&db, SENDER),
            .vault_bals = undefined,
            .slot0 = try db.get_storage(CONTRACT.bytes, 0),
            .output_len = res.output.len,
        };
        for (sc.FEE_VAULTS, 0..) |vault, v| digest.vault_bals[v] = try balanceOf(&db, vault);
        try db.revert_to_snapshot(snap);
        if (i >= warmup) samples[i - warmup] = dt;
    }
    return computeStats(samples, digest.gas_used, digest);
}

fn medianNsPerOp(samples: []u64, inner: usize) f64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[samples.len / 2])) / @as(f64, @floatFromInt(inner));
}

/// `nextBaseFee + verifyBaseFee` on headers shaped like Mainnet block 77,787,730.
/// Gas used, DA footprint and base fee vary per call from a clock-derived seed, so the
/// optimizer cannot fold the formula.
fn benchMicroEip1559(io: std.Io) !f64 {
    const ts: u64 = 1_796_556_766;
    const inner: usize = 2_000;
    var samples: [60]u64 = undefined;
    for (&samples) |*sample| {
        const t0 = std.Io.Clock.awake.now(io);
        const seed: u64 = @truncate(@as(u96, @bitCast(t0.nanoseconds)));
        var acc: u256 = 0;
        for (0..inner) |n| {
            const step: u64 = (seed +% n *% 2_654_435_761) % 150_000_000;
            const parent = xl.eip1559.Parent{
                .gas_limit = 210_000_000,
                .gas_used = 2_597_778 + step,
                .blob_gas_used = 2_638_800 + step / 3,
                .base_fee = 20_000_000 + (step % 977) * 1_000_000,
                .extra_data = &xl.eip1559.OBSERVED_JOVIAN_EXTRA_DATA,
            };
            const next = try xl.eip1559.nextBaseFee(.mainnet, ts, ts + 1, parent);
            try xl.eip1559.verifyBaseFee(.mainnet, ts, ts + 1, parent, next);
            acc +%= next;
        }
        sample.* = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
    }
    return medianNsPerOp(&samples, inner);
}

/// Full OKB settlement (FastLZ L1 data fee + Jovian operator fee) of a 2 KiB transaction.
fn benchMicroSettle(io: std.Io) !f64 {
    const in = try buildInputs(.da_priced_calldata_2k);
    const info = DA_PRICED.toL1BlockInfo(.JOVIAN, 77_787_731);
    const inner: usize = 200;
    var samples: [60]u64 = undefined;
    for (&samples) |*sample| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u256 = 0;
        for (0..inner) |n| {
            const used: u64 = 60_000 + @as(u64, @intCast(n));
            const s = try xl.fees.settle(info, .JOVIAN, in.envelope[0..in.envelope_len], 1_000_000, used, BASE_FEE, MAX_FEE);
            acc +%= s.l1_fee_vault +% s.operator_fee_vault;
        }
        sample.* = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
    }
    return medianNsPerOp(&samples, inner);
}

fn writeJson(w: *std.Io.Writer, matrix: *const Matrix, eip1559_ns: f64, settle_ns: f64) !void {
    try w.writeAll("{\"chain\":\"xlayer\",\"chain_id\":196,\"spec\":\"jovian\",\"parity_ok\":true,");
    try w.print("\"eip1559_next_verify_ns\":{d:.2},\"okb_settle_2k_ns\":{d:.2},\"workloads\":[\n", .{
        eip1559_ns,
        settle_ns,
    });
    for (Workload.ALL, 0..) |wl, w_idx| {
        try w.print("  {{\"name\":\"{s}\",\"gas_used\":{d},\"profiles\":{{", .{ wl.name(), matrix[w_idx][0].gas_used });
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
}

fn writeMarkdown(w: *std.Io.Writer, matrix: *const Matrix, eip1559_ns: f64, settle_ns: f64) !void {
    try w.writeAll("# X Layer (`196`, OP Stack `jovian`, OKB gas) Multi-Config Guillotine Benchmark\n\n");
    try w.print(
        "- **0-tolerance parity:** `{d}/{d}` workloads x `7/7` profiles exact match " ++
            "(gas, sender, SequencerFeeVault, BaseFeeVault, L1FeeVault, OperatorFeeVault, storage)\n",
        .{ Workload.ALL.len, Workload.ALL.len },
    );
    try w.print("- **OP Stack EIP-1559 `nextBaseFee + verifyBaseFee`:** `{d:.2} ns/op`\n", .{eip1559_ns});
    try w.print("- **OKB settlement, 2 KiB tx (FastLZ L1 fee + operator fee):** `{d:.2} ns/op`\n\n", .{settle_ns});
    try w.writeAll("| Workload | Gas | portable (ns) | optimized (ns) | keccak (ns) | jit-bal (ns) | " ++
        "jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
    try w.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (Workload.ALL, 0..) |wl, w_idx| {
        const row = matrix[w_idx];
        var best_ns = row[0].median_ns;
        for (row) |st| best_ns = @min(best_ns, st.median_ns);
        const speedup = if (best_ns > 0) row[0].median_ns / best_ns else 1.0;
        try w.print("| `{s}` | {d} |", .{ wl.name(), row[0].gas_used });
        for (row) |st| try w.print(" {d:.0} |", .{st.median_ns});
        try w.print(" **{d:.2}x** |\n", .{speedup});
    }
}

const Matrix = [Workload.ALL.len][EvmProfile.ALL.len]SampleStats;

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

    var matrix: Matrix = undefined;
    for (Workload.ALL, 0..) |wl, w_idx| {
        inline for (EvmProfile.ALL, 0..) |profile, p_idx| {
            const st = try benchWorkloadForProfile(io, allocator, profile, wl);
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

    const eip1559_ns = try benchMicroEip1559(io);
    const settle_ns = try benchMicroSettle(io);

    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;
    if (json_mode) {
        try writeJson(w, &matrix, eip1559_ns, settle_ns);
    } else {
        try writeMarkdown(w, &matrix, eip1559_ns, settle_ns);
    }
    try stdout.interface.flush();
}
