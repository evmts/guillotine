//! Multi-config ReleaseFast benchmark suite for Ink (`57073`, OP Stack Jovian).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`)
//! across Ink workloads (four-vault fee settlement, FastLZ L1 data fee, operator
//! fee, minting deposits, RIP-7212 `P256VERIFY`) and enforces 0-tolerance gas,
//! fee-vault, sender-balance and post-state parity across every configuration.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const ink = chains.ink;
const sys = ink.system_contracts;
const InkHost = chains.InkHost;
const EvmProfile = chains.EvmProfile;
const Address = voltaire.Address;
const Database = evm.Database;
const executor = evm.layer2.executor;
const DepositParts = evm.layer2.optimism.DepositTransactionParts;

const ETHER: u256 = 1_000_000_000_000_000_000;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const BASE_FEE: u64 = 1_000_000;
const MAX_FEE: u64 = 2_000_000;
const PRIORITY_FEE: u64 = 500_000;
const TIMESTAMP: u64 = ink.hardforks.MAINNET.jovian + 86_400;

/// Ink genesis fee scalars with a 30 gwei L1 base fee and a nonzero operator fee.
const ATTRS = ink.L1Attributes{
    .l1_base_fee = 30_000_000_000,
    .base_fee_scalar = 1_368,
    .blob_base_fee = 2_000_000_000,
    .blob_base_fee_scalar = 810_949,
    .operator_fee_scalar = 3,
    .operator_fee_constant = 1_000,
};

/// 200-iteration arithmetic loop storing the checksum (20100) into slot 0.
const COMPUTE_LOOP_CODE = [_]u8{
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x91, 0x01,
    0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 keccak256 mapping-slot derivations XORed into slot 0.
const KECCAK_MAPPING_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60,
    0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57,
    0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 constant-product AMM quotes: out = (dx * 997 * y) / (x * 1000 + dx * 997).
const AMM_QUOTE_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61,
    0x03, 0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01,
    0x90, 0x04, 0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// CALLDATALOAD(0) PUSH1 0 SSTORE STOP.
const STORE_WORD_CODE = [_]u8{ 0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00 };
/// CALLVALUE PUSH1 0 SSTORE STOP.
const STORE_VALUE_CODE = [_]u8{ 0x34, 0x60, 0x00, 0x55, 0x00 };
/// PUSH2 1024 PUSH1 0 RETURN: deploys 1 KiB of zero bytes.
const INIT_1K = [_]u8{ 0x61, 0x04, 0x00, 0x60, 0x00, 0xf3 };

const P256_VECTOR_HEX =
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
    "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
    "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
    "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
    "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e";

const Workload = enum {
    eth_transfer,
    compute_loop,
    keccak_mapping,
    amm_quote,
    p256_verify,
    calldata_1k,
    deposit_mint,
    create_1k,

    pub const ALL = [_]Workload{
        .eth_transfer,
        .compute_loop,
        .keccak_mapping,
        .amm_quote,
        .p256_verify,
        .calldata_1k,
        .deposit_mint,
        .create_1k,
    };

    pub fn name(self: Workload) []const u8 {
        return switch (self) {
            .eth_transfer => "eth_transfer_four_vaults",
            .compute_loop => "compute_loop_200",
            .keccak_mapping => "keccak_mapping_slot_64",
            .amm_quote => "amm_constant_product_64",
            .p256_verify => "p256_verify_rip7212",
            .calldata_1k => "calldata_1k_fastlz_l1_fee",
            .deposit_mint => "deposit_mint_call_0x7e",
            .create_1k => "create_deploy_1kib",
        };
    }

    fn code(self: Workload) ?[]const u8 {
        return switch (self) {
            .compute_loop => &COMPUTE_LOOP_CODE,
            .keccak_mapping => &KECCAK_MAPPING_CODE,
            .amm_quote => &AMM_QUOTE_CODE,
            .calldata_1k => &STORE_WORD_CODE,
            .deposit_mint => &STORE_VALUE_CODE,
            else => null,
        };
    }
};

/// Calldata mixing zero runs, counters and high-entropy bytes (FastLZ matches and literals).
fn fillPayload(out: []u8) void {
    for (out, 0..) |*byte, i| {
        byte.* = if (i % 32 < 12)
            0
        else if (i % 64 < 28)
            @truncate(i / 4)
        else
            @truncate(i *% 131 +% 17);
    }
    out[0] = 0x2a;
}

const ParityDigest = struct {
    success: bool,
    gas_used: u64,
    base_fee_paid: u256,
    priority_fee_paid: u256,
    l1_fee_paid: u256,
    operator_fee_paid: u256,
    sender_balance: u256,
    vault_total: u256,
    slot0: u256,
    output_len: usize,
};

const SampleStats = struct {
    median_ns: f64,
    p95_ns: f64,
    mgas_per_sec: f64,
    digest: ParityDigest,
};

fn computeStats(samples: []u64, digest: ParityDigest) SampleStats {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const n = samples.len;
    const median: f64 = if (n % 2 == 1)
        @floatFromInt(samples[n / 2])
    else
        @as(f64, @floatFromInt(samples[n / 2 - 1] + samples[n / 2])) / 2.0;
    const p95: f64 = @floatFromInt(samples[@min(n - 1, (n * 95 + 99) / 100 - 1)]);
    const mgas = if (median > 0) (@as(f64, @floatFromInt(digest.gas_used)) * 1_000.0) / median else 0;
    return .{ .median_ns = median, .p95_ns = p95, .mgas_per_sec = mgas, .digest = digest };
}

const Inputs = struct {
    p256: [160]u8,
    payload: [1024]u8,
    /// EIP-2718 envelope stand-ins: type byte followed by the transaction body.
    plain: [121]u8,
    p256_envelope: [161]u8,
    payload_envelope: [1025]u8,
    deposit_envelope: [65]u8,

    fn init(self: *Inputs) !void {
        _ = try std.fmt.hexToBytes(&self.p256, P256_VECTOR_HEX);
        fillPayload(&self.payload);
        self.plain = [_]u8{0x02} ++ @as([120]u8, @splat(0xAB));
        self.p256_envelope[0] = 0x02;
        @memcpy(self.p256_envelope[1..], &self.p256);
        self.payload_envelope[0] = 0x02;
        @memcpy(self.payload_envelope[1..], &self.payload);
        self.deposit_envelope = [_]u8{0x7E} ++ @as([64]u8, @splat(0x11));
    }

    fn transaction(self: *const Inputs, workload: Workload) executor.Transaction {
        const is_deposit = workload == .deposit_mint;
        return .{
            .sender = SENDER,
            .envelope = switch (workload) {
                .p256_verify => &self.p256_envelope,
                .calldata_1k => &self.payload_envelope,
                .deposit_mint => &self.deposit_envelope,
                else => &self.plain,
            },
            .gas_limit = 1_000_000,
            .fee = if (is_deposit)
                .{ .legacy = 0 }
            else
                .{ .dynamic = .{ .max_fee_per_gas = MAX_FEE, .max_priority_fee_per_gas = PRIORITY_FEE } },
            .base_fee = BASE_FEE,
            .value = switch (workload) {
                .eth_transfer => 1_000_000_000,
                .deposit_mint => ETHER,
                else => 0,
            },
            .nonce = 0,
            .to = switch (workload) {
                .eth_transfer => RECIPIENT,
                .p256_verify => ink.precompiles.P256_VERIFY_ADDRESS,
                .create_1k => null,
                else => CONTRACT,
            },
            .input = switch (workload) {
                .p256_verify => &self.p256,
                .calldata_1k => &self.payload,
                .create_1k => &INIT_1K,
                else => &.{},
            },
            .is_call = workload != .create_1k,
            .deposit = if (is_deposit) DepositParts.deposit(@splat(0x11), 5 * @as(u128, @intCast(ETHER)), false) else null,
        };
    }
};

fn benchWorkloadForProfile(
    io: std.Io,
    allocator: std.mem.Allocator,
    comptime profile: EvmProfile,
    workload: Workload,
    inputs: *const Inputs,
) !SampleStats {
    var db = Database.init(allocator);
    defer db.deinit();
    try db.set_account(SENDER.bytes, .{
        .balance = 10_000 * ETHER,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    if (workload.code()) |code| {
        try db.set_account(CONTRACT.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = try db.set_code(code),
            .storage_root = @splat(0),
        });
    }

    var host = try InkHost(.mainnet, .JOVIAN, profile).init(allocator, &db, .{
        .chain_id = 57_073,
        .number = TIMESTAMP - ink.hardforks.MAINNET.genesis_time,
        .timestamp = TIMESTAMP,
        .gas_limit = 30_000_000,
        .coinbase = sys.SEQUENCER_FEE_VAULT,
        .base_fee = BASE_FEE,
    });
    defer host.deinit();
    try host.applyL1Attributes(ATTRS);

    // Warmup >= 20 calls so balanced JIT (threshold 16) compiles before measurement.
    const warmup: usize = 24;
    const iters: usize = 80;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);
    const tx = inputs.transaction(workload);

    var digest: ParityDigest = undefined;
    var i: usize = 0;
    while (i < warmup + iters) : (i += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        var res = try host.execute(tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer res.deinit(allocator);
        if (!res.success) return error.BenchmarkTxFailed;

        var vault_total: u256 = 0;
        for (sys.FEE_VAULTS) |vault| {
            if (try db.get_account(vault.bytes)) |account| vault_total += account.balance;
        }
        digest = .{
            .success = res.success,
            .gas_used = res.gas_used,
            .base_fee_paid = res.base_fee_paid,
            .priority_fee_paid = res.priority_fee_paid,
            .l1_fee_paid = res.l1_fee_paid,
            .operator_fee_paid = res.operator_fee_paid,
            .sender_balance = (try db.get_account(SENDER.bytes)).?.balance,
            .vault_total = vault_total,
            .slot0 = try db.get_storage(CONTRACT.bytes, 0),
            .output_len = res.output.len,
        };
        const fees = res.base_fee_paid + res.priority_fee_paid + res.l1_fee_paid + res.operator_fee_paid;
        if (vault_total != fees) return error.VaultConservationBroken;
        try db.revert_to_snapshot(snap);
        if (i >= warmup) samples[i - warmup] = dt;
    }
    return computeStats(samples, digest);
}

fn benchMicroEip1559(io: std.Io) !f64 {
    var extra: [ink.eip1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    var parent = ink.eip1559.ParentHeader{
        .timestamp = TIMESTAMP,
        .gas_limit = 30_000_000,
        .gas_used = 12_000_000,
        .blob_gas_used = 9_000_000,
        .base_fee = 1_000_000,
        .extra_data = ink.eip1559.encodeExtraData(&extra, .{
            .denominator = 250,
            .elasticity = 6,
            .min_base_fee = 100_000,
        }),
    };
    const batches: usize = 60;
    const inner: usize = 2_000;
    var samples: [batches]u64 = undefined;
    for (0..batches) |b| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u256 = 0;
        for (0..inner) |i| {
            // Vary the parent and hide it from the optimizer so every call computes.
            parent.gas_used = 12_000_000 + i;
            std.mem.doNotOptimizeAway(&parent);
            acc +%= try ink.eip1559.nextBaseFee(.mainnet, parent, TIMESTAMP + 1);
        }
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
        samples[b] = dt;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[batches / 2])) / @as(f64, @floatFromInt(inner));
}

const Matrix = [Workload.ALL.len][EvmProfile.ALL.len]SampleStats;

fn writeJson(w: *std.Io.Writer, matrix: *const Matrix, eip1559_ns: f64) !void {
    try w.writeAll("{\"chain\":\"ink\",\"chain_id\":57073,\"spec\":\"jovian\",\"parity_ok\":true,");
    try w.print("\"eip1559_next_base_fee_ns\":{d:.2},\"workloads\":[\n", .{eip1559_ns});
    for (Workload.ALL, 0..) |wl, w_idx| {
        const d = matrix[w_idx][0].digest;
        try w.print(
            "  {{\"name\":\"{s}\",\"gas_used\":{d},\"l1_fee_wei\":\"{d}\",\"operator_fee_wei\":\"{d}\",\"profiles\":{{",
            .{ wl.name(), d.gas_used, d.l1_fee_paid, d.operator_fee_paid },
        );
        for (EvmProfile.ALL, 0..) |prof, p_idx| {
            const st = matrix[w_idx][p_idx];
            try w.print("{s}\"{s}\":{{\"median_ns\":{d:.1},\"p95_ns\":{d:.1},\"mgas_s\":{d:.1}}}", .{
                if (p_idx == 0) "" else ",",
                prof.slug(),
                st.median_ns,
                st.p95_ns,
                st.mgas_per_sec,
            });
        }
        try w.print("}}}}{s}\n", .{if (w_idx + 1 < Workload.ALL.len) "," else ""});
    }
    try w.writeAll("]}\n");
}

fn writeMarkdown(w: *std.Io.Writer, matrix: *const Matrix, eip1559_ns: f64) !void {
    try w.writeAll("# Ink (`57073`, OP Stack `jovian`) Multi-Config Guillotine Benchmark\n\n");
    try w.print(
        "- **0-tolerance parity:** `{d}/{d}` workloads × `7/7` profiles exact match " ++
            "(gas, four fee vaults, sender balance, storage, output)\n",
        .{ Workload.ALL.len, Workload.ALL.len },
    );
    try w.print("- **Superchain EIP-1559 `nextBaseFee` (Jovian extraData):** `{d:.2} ns/op`\n\n", .{eip1559_ns});
    try w.writeAll("| Workload | Gas | portable (ns) | optimized (ns) | keccak (ns) | jit-bal (ns) | " ++
        "jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
    try w.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (Workload.ALL, 0..) |wl, w_idx| {
        const row = matrix[w_idx];
        var best_ns = row[0].median_ns;
        for (row) |st| best_ns = @min(best_ns, st.median_ns);
        try w.print(
            "| `{s}` | {d} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | {d:.0} | **{d:.2}x** |\n",
            .{
                wl.name(),        row[0].digest.gas_used,                               row[0].median_ns, row[1].median_ns,
                row[2].median_ns, row[3].median_ns,                                     row[4].median_ns, row[5].median_ns,
                row[6].median_ns, if (best_ns > 0) row[0].median_ns / best_ns else 1.0,
            },
        );
    }
    try w.writeAll("\n| Workload | Base fee vault (wei) | Sequencer vault (wei) | L1 fee vault (wei) | " ++
        "Operator vault (wei) |\n| :--- | ---: | ---: | ---: | ---: |\n");
    for (Workload.ALL, 0..) |wl, w_idx| {
        const d = matrix[w_idx][0].digest;
        try w.print("| `{s}` | {d} | {d} | {d} | {d} |\n", .{
            wl.name(), d.base_fee_paid, d.priority_fee_paid, d.l1_fee_paid, d.operator_fee_paid,
        });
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

    var inputs: Inputs = undefined;
    try inputs.init();
    var matrix: Matrix = undefined;
    for (Workload.ALL, 0..) |wl, w_idx| {
        inline for (EvmProfile.ALL, 0..) |profile, p_idx| {
            const st = try benchWorkloadForProfile(io, allocator, profile, wl, &inputs);
            matrix[w_idx][p_idx] = st;
            // 0-tolerance parity gate against the portable baseline.
            if (p_idx > 0 and !std.meta.eql(matrix[w_idx][0].digest, st.digest)) {
                std.log.err("PARITY MISMATCH on {s} profile {s}", .{ wl.name(), profile.slug() });
                return error.ParityMismatch;
            }
        }
    }
    const eip1559_ns = try benchMicroEip1559(io);

    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;
    if (json_mode) try writeJson(w, &matrix, eip1559_ns) else try writeMarkdown(w, &matrix, eip1559_ns);
    try w.flush();
}
