//! Multi-config ReleaseFast benchmark suite for BNB Smart Chain (`56`).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`)
//! across BSC-specific workloads and enforces 0-tolerance gas, `SystemAddress` fee,
//! BEP-95 burn, post-state, and output parity across every configuration.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const bsc = chains.bsc;
const host_common = chains.host_common;
const BscHost = chains.BscHost;
const EvmProfile = chains.EvmProfile;
const Address = voltaire.Address;
const Database = evm.Database;
const bls = bsc.precompiles.bls_signature.backend;

const ETHER: u256 = 1_000_000_000_000_000_000;
const GWEI: u256 = 1_000_000_000;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const VALIDATOR = Address.fromU256(0x7A11D);
const BLS_SIGNERS = 3;

/// 200-iteration arithmetic + Osaka CLZ (Mendel+) compute loop storing checksum into slot 0.
const COMPUTE_CLZ_CODE = [_]u8{
    0x60, 0x00, // PUSH1 0 (acc)
    0x60, 0xc8, // PUSH1 200 (i)
    0x5b, // JUMPDEST (pc=4)
    0x80, // DUP1 (i) -> [i, i, acc]
    0x1e, // CLZ(i) -> [clz, i, acc]
    0x81, // DUP2 (i) -> [i, clz, i, acc]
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

/// Test double of `BSCValidatorSet.deposit`: 625/10000 to SystemReward, 1000/10000 to
/// `0x...dEaD` (BEP-95), validator income in slot 0, validator address in slot 1.
const VALIDATOR_SET_DOUBLE = [_]u8{
    0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00,
    0x61, 0x27, 0x10, 0x61, 0x02, 0x71, 0x34, 0x02,
    0x04, 0x61, 0x10, 0x02, 0x5a, 0xf1, 0x50, 0x60,
    0x00, 0x60, 0x00, 0x60, 0x00, 0x60, 0x00, 0x61,
    0x27, 0x10, 0x61, 0x03, 0xe8, 0x34, 0x02, 0x04,
    0x61, 0xde, 0xad, 0x5a, 0xf1, 0x50, 0x61, 0x27,
    0x10, 0x61, 0x03, 0xe8, 0x34, 0x02, 0x04, 0x61,
    0x27, 0x10, 0x61, 0x02, 0x71, 0x34, 0x02, 0x04,
    0x01, 0x34, 0x03, 0x60, 0x00, 0x55, 0x60, 0x04,
    0x35, 0x60, 0x01, 0x55, 0x00,
};

const P256_VECTOR_HEX =
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
    "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
    "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
    "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
    "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e";

const Workload = enum {
    bnb_transfer,
    compute_clz,
    keccak_mapping_64,
    amm_quote_64,
    p256_verify,
    bls_signature_verify,
    cometbft_light_block,
    parlia_distribute_incoming,

    pub const ALL = [_]Workload{
        .bnb_transfer,
        .compute_clz,
        .keccak_mapping_64,
        .amm_quote_64,
        .p256_verify,
        .bls_signature_verify,
        .cometbft_light_block,
        .parlia_distribute_incoming,
    };

    pub fn name(self: Workload) []const u8 {
        return switch (self) {
            .bnb_transfer => "bnb_transfer_system_address",
            .compute_clz => "compute_clz_loop_200",
            .keccak_mapping_64 => "keccak_mapping_slot_64",
            .amm_quote_64 => "amm_constant_product_64",
            .p256_verify => "p256_verify_eip7951_mendel",
            .bls_signature_verify => "bls_signature_verify_0x66_3keys",
            .cometbft_light_block => "cometbft_light_block_0x67_pasteur",
            .parlia_distribute_incoming => "parlia_deposit_bep95_burn",
        };
    }
};

const ParityDigest = struct {
    gas_used: u64,
    fee_paid: u256,
    system_balance: u256,
    burn_balance: u256,
    slot0: u256,
    output_len: usize,
    output_checksum: u64,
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
    p256: [160]u8,
    bls: [128 + BLS_SIGNERS * 48]u8,
    cometbft: []const u8,
};

fn balanceOf(db: *Database, addr: Address) !u256 {
    return if (try db.get_account(addr.bytes)) |acc| acc.balance else 0;
}

fn seedCode(db: *Database, addr: Address, code: []const u8) !void {
    const hash = try db.set_code(code);
    try db.set_account(addr.bytes, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = hash,
        .storage_root = @splat(0),
    });
}

fn checksum(bytes: []const u8) u64 {
    var sum: u64 = 0;
    for (bytes, 0..) |byte, i| sum +%= @as(u64, byte) *% (@as(u64, @intCast(i)) + 1);
    return sum;
}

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
    const code: ?[]const u8 = switch (workload) {
        .compute_clz => &COMPUTE_CLZ_CODE,
        .keccak_mapping_64 => &KECCAK_MAPPING_CODE,
        .amm_quote_64 => &AMM_QUOTE_CODE,
        else => null,
    };
    if (code) |c| try seedCode(&db, CONTRACT, c);
    try seedCode(&db, bsc.system_contracts.VALIDATOR_SET, &VALIDATOR_SET_DOUBLE);

    const blk = host_common.Block{
        .chain_id = 56,
        .number = 60_000_000,
        .timestamp = bsc.hardforks.MAINNET.pasteur_time,
        .gas_limit = 55_000_000,
        .coinbase = VALIDATOR,
        .base_fee = 0,
    };
    var host = try BscHost(.mainnet, .PASTEUR, profile).init(allocator, &db, blk);
    defer host.deinit();

    // Warmup >= 20 calls so balanced JIT (threshold 16) compiles before measurement.
    const warmup: usize = 24;
    const iters: usize = 80;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);

    var digest: ParityDigest = undefined;
    var i: usize = 0;
    while (i < warmup + iters) : (i += 1) {
        const snap = try db.create_snapshot();
        var gas_used: u64 = 0;
        var fee_paid: u256 = 0;
        var output_len: usize = 0;
        var output_checksum: u64 = 0;
        var dt: u64 = 0;
        if (workload == .parlia_distribute_incoming) {
            // One block worth of collected fees waiting in SystemAddress.
            try db.set_account(bsc.system_contracts.SYSTEM_ADDRESS.bytes, .{
                .balance = ETHER,
                .nonce = 0,
                .code_hash = voltaire.EMPTY_CODE_HASH,
                .storage_root = @splat(0),
            });
            const t0 = std.Io.Clock.awake.now(io);
            const distribution = try host.distributeIncoming(VALIDATOR);
            dt = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
            if (distribution.amount != ETHER) return error.BenchmarkTxFailed;
            gas_used = distribution.gas_used;
        } else {
            const t0 = std.Io.Clock.awake.now(io);
            var res = try host.execute(.{
                .kind = .eip1559,
                .sender = SENDER,
                .to = switch (workload) {
                    .bnb_transfer => RECIPIENT,
                    .p256_verify => bsc.precompiles.P256_VERIFY_ADDRESS,
                    .bls_signature_verify => bsc.precompiles.BLS_SIGNATURE_VERIFY_ADDRESS,
                    .cometbft_light_block => bsc.precompiles.COMETBFT_LIGHT_BLOCK_ADDRESS,
                    else => CONTRACT,
                },
                .nonce = 0,
                .gas_limit = 1_000_000,
                .fee = .{ .dynamic = .{ .max_fee_per_gas = 3 * GWEI, .max_priority_fee_per_gas = GWEI } },
                .value = if (workload == .bnb_transfer) 1_000_000_000 else 0,
                .input = switch (workload) {
                    .p256_verify => &inputs.p256,
                    .bls_signature_verify => &inputs.bls,
                    .cometbft_light_block => inputs.cometbft,
                    else => &.{},
                },
            });
            dt = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
            defer res.deinit(allocator);
            if (!res.success) return error.BenchmarkTxFailed;
            gas_used = res.gas_used;
            fee_paid = res.priority_fee_paid;
            output_len = res.output.len;
            output_checksum = checksum(res.output);
        }

        const slot_addr = if (workload == .parlia_distribute_incoming) bsc.system_contracts.VALIDATOR_SET else CONTRACT;
        digest = .{
            .gas_used = gas_used,
            .fee_paid = fee_paid,
            .system_balance = try balanceOf(&db, bsc.system_contracts.SYSTEM_ADDRESS),
            .burn_balance = try balanceOf(&db, bsc.system_contracts.BURN_ADDRESS),
            .slot0 = try db.get_storage(slot_addr.bytes, 0),
            .output_len = output_len,
            .output_checksum = output_checksum,
        };
        try db.revert_to_snapshot(snap);
        if (i >= warmup) samples[i - warmup] = dt;
    }

    return computeStats(samples, digest.gas_used, digest);
}

fn benchMicroFees(io: std.Io) f64 {
    const batches: usize = 60;
    const inner: usize = 2_000;
    var samples: [batches]u64 = undefined;
    for (0..batches) |b| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u256 = 0;
        for (0..inner) |n| {
            const settled = bsc.fees.settle(1_000_000, 21_000 + n, 0, GWEI, 0, 0) catch return 0;
            const split = bsc.fees.splitBlockFees(settled.system_address_credit, n, bsc.fees.BlockFeeRatios.INIT) catch {
                return 0;
            };
            acc +%= split.to_burn +% split.to_validator;
        }
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
        samples[b] = dt;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[batches / 2])) / @as(f64, @floatFromInt(inner));
}

fn buildInputs(allocator: std.mem.Allocator) !Inputs {
    var inputs: Inputs = undefined;
    _ = try std.fmt.hexToBytes(&inputs.p256, P256_VECTOR_HEX);

    const msg: [32]u8 = @splat(0x42);
    var signatures: [BLS_SIGNERS][96]u8 = undefined;
    @memcpy(inputs.bls[0..32], &msg);
    for (0..BLS_SIGNERS) |i| {
        const seed: [32]u8 = @splat(@intCast(i + 1));
        const secret = bls.SecretKey.fromSeed(&seed);
        signatures[i] = secret.sign(&msg);
        @memcpy(inputs.bls[128 + i * 48 ..][0..48], &secret.publicKeyBytes());
    }
    @memcpy(inputs.bls[32..128], &try bls.aggregateSignatures(&signatures));

    const cometbft = bsc.precompiles.cometbft;
    inputs.cometbft = try cometbft.frameReferenceInput(
        allocator,
        cometbft.reference_vectors.apply_adjacent_cs,
        cometbft.reference_vectors.apply_adjacent_block,
    );
    return inputs;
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

    const inputs = try buildInputs(allocator);
    var matrix: [Workload.ALL.len][EvmProfile.ALL.len]SampleStats = undefined;

    for (Workload.ALL, 0..) |wl, w_idx| {
        inline for (EvmProfile.ALL, 0..) |profile, p_idx| {
            const st = try benchWorkloadForProfile(io, allocator, profile, wl, &inputs);
            matrix[w_idx][p_idx] = st;
            // 0-tolerance parity gate against the portable baseline.
            if (p_idx > 0) {
                const base = matrix[w_idx][0].digest;
                if (!std.meta.eql(base, st.digest)) {
                    std.log.err("PARITY MISMATCH on {s} profile {s}", .{ wl.name(), profile.slug() });
                    return error.ParityMismatch;
                }
            }
        }
    }

    const fees_ns = benchMicroFees(io);

    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;

    if (json_mode) {
        try w.writeAll("{\"chain\":\"bsc\",\"chain_id\":56,\"spec\":\"pasteur\",\"parity_ok\":true,");
        try w.print("\"fee_settle_bep95_split_ns\":{d:.2},\"workloads\":[\n", .{fees_ns});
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
        try w.writeAll("# BNB Smart Chain (`56`, `pasteur`) Multi-Config Guillotine Benchmark\n\n");
        try w.print("- **0-tolerance parity:** `{d}/{d}` workloads x `7/7` profiles exact match " ++
            "(gas, SystemAddress fee, BEP-95 burn, storage, output)\n", .{ Workload.ALL.len, Workload.ALL.len });
        try w.print("- **Fee settlement + BEP-95 split:** `{d:.2} ns/op`\n\n", .{fees_ns});
        try w.writeAll("| Workload | Gas | portable (ns) | optimized (ns) | keccak (ns) | jit-bal (ns) | " ++
            "jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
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
