//! Multi-config ReleaseFast benchmark suite for OP Mainnet (`10`, Jovian).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`)
//! across OP Stack workloads and enforces 0-tolerance parity of gas, the four fee
//! vaults, the sender balance, the DA footprint, and post-state across every profile.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const op = chains.op_mainnet;
const host_mod = chains.hosts.op_mainnet;
const fees = host_mod.fees;
const l1_attributes = host_mod.l1_attributes;
const OpMainnetHost = chains.OpMainnetHost;
const EvmProfile = chains.EvmProfile;
const Address = voltaire.Address;
const Database = evm.Database;

const ETHER: u256 = 1_000_000_000_000_000_000;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);

/// OP Mainnet block 147,200,612 and its L1 attributes (L1 origin 24,366,242).
const BLOCK = host_mod.Block{ .number = 147_200_612, .timestamp = 1_770_000_001, .base_fee = 20_141 };
const MAX_FEE: u64 = 60_000_000;
const PRIORITY_FEE: u64 = 100_000;

/// 200-iteration arithmetic loop storing a checksum into slot 0.
const COMPUTE_CODE = [_]u8{
    0x60, 0x00, // PUSH1 0 (acc)
    0x60, 0xc8, // PUSH1 200 (i)
    0x5b, // JUMPDEST (pc=4)
    0x80, // DUP1 (i) -> [i, i, acc]
    0x15, // ISZERO -> [z, i, acc]
    0x81, // DUP2 (i) -> [i, z, i, acc]
    0x01, // ADD -> [term, i, acc]
    0x90, // SWAP1 -> [i, term, acc]
    0x91, // SWAP2 -> [acc, term, i]
    0x01, // ADD -> [acc+term, i]
    0x90, // SWAP1 -> [i, acc+term]
    0x60, 0x01, // PUSH1 1
    0x90, // SWAP1
    0x03, // SUB -> [i-1, acc]
    0x80, // DUP1
    0x60, 0x04, // PUSH1 4
    0x57, // JUMPI
    0x50, // POP i
    0x60, 0x00, // PUSH1 0
    0x55, // SSTORE(0, acc)
    0x00, // STOP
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

/// The `L1Block.sol` Jovian setter's storage writes: slots 3, 0, 1, 7, 2, 4, 8.
const L1_BLOCK_WRITER_CODE = [_]u8{
    0x60, 0x04, 0x35, 0x60, 0x80, 0x1c, 0x60, 0x03, 0x55, // sstore(3, shr(128, calldataload(4)))
    0x60, 0x14, 0x35, 0x60, 0x80, 0x1c, 0x60, 0x00, 0x55, // sstore(0, shr(128, calldataload(20)))
    0x60, 0x24, 0x35, 0x60, 0x01, 0x55, // sstore(1, calldataload(36))
    0x60, 0x44, 0x35, 0x60, 0x07, 0x55, // sstore(7, calldataload(68))
    0x60, 0x64, 0x35, 0x60, 0x02, 0x55, // sstore(2, calldataload(100))
    0x60, 0x84, 0x35, 0x60, 0x04, 0x55, // sstore(4, calldataload(132))
    0x60, 0xa4, 0x35, 0x60, 0xa0, 0x1c, 0x60, 0x08, 0x55, // sstore(8, shr(160, calldataload(164)))
    0x00,
};

const P256_VECTOR_HEX =
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
    "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
    "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
    "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
    "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e";

const Workload = enum {
    eth_transfer,
    deposit_mint,
    l1_attributes_deposit,
    compute_loop,
    keccak_mapping,
    amm_quote,
    p256_verify,
    fastlz_4kb,

    pub const ALL = [_]Workload{
        .eth_transfer,   .deposit_mint, .l1_attributes_deposit, .compute_loop,
        .keccak_mapping, .amm_quote,    .p256_verify,           .fastlz_4kb,
    };

    pub fn name(self: Workload) []const u8 {
        return switch (self) {
            .eth_transfer => "eth_transfer_fee_vaults",
            .deposit_mint => "deposit_0x7e_mint_transfer",
            .l1_attributes_deposit => "l1_attributes_deposit_jovian",
            .compute_loop => "compute_loop_200",
            .keccak_mapping => "keccak_mapping_slot_64",
            .amm_quote => "amm_constant_product_64",
            .p256_verify => "p256_verify_rip7212",
            .fastlz_4kb => "fastlz_4kb_calldata_l1_fee",
        };
    }

    fn isDeposit(self: Workload) bool {
        return self == .deposit_mint or self == .l1_attributes_deposit;
    }
};

const ParityDigest = struct {
    success: bool,
    gas_used: u64,
    settlement: fees.Settlement,
    sender_balance: u256,
    slot0: u256,
    slot1: u256,
};

const SampleStats = struct {
    median_ns: f64,
    p95_ns: f64,
    mgas_per_sec: f64,
    digest: ParityDigest,
};

/// Calldata and envelope bytes shared by every profile.
const Inputs = struct {
    p256: [160]u8,
    payload: [4096]u8,
    envelope_small: [121]u8,
    envelope_4kb: [4200]u8,
    l1_calldata: [l1_attributes.JOVIAN_LEN]u8,

    fn init() !Inputs {
        var self: Inputs = undefined;
        _ = try std.fmt.hexToBytes(&self.p256, P256_VECTOR_HEX);
        // Zero runs, counters, and high-entropy bytes, as ABI calldata has.
        for (&self.payload, 0..) |*byte, i| {
            byte.* = if (i % 32 < 12) 0 else if (i % 64 < 28) @truncate(i / 4) else @truncate(i *% 131 +% 17);
        }
        self.envelope_small = [_]u8{0x02} ++ @as([120]u8, @splat(0xa7));
        self.envelope_4kb[0] = 0x02;
        @memcpy(self.envelope_4kb[1..104], self.payload[0..103]);
        @memcpy(self.envelope_4kb[104..], &self.payload);
        var out: [l1_attributes.MAX_LEN]u8 = undefined;
        const calldata = l1_attributes.encode(.jovian, .{
            .number = 24_366_242,
            .timestamp = 0x69800e2b,
            .base_fee = 110_879_470,
            .hash = @splat(0xfa),
            .sequence_number = 2,
            .batcher_hash = @splat(0x68),
            .blob_base_fee = 5_843_556,
            .base_fee_scalar = 5_227,
            .blob_base_fee_scalar = 1_014_213,
            .da_footprint_gas_scalar = 400,
        }, &out);
        @memcpy(&self.l1_calldata, calldata);
        return self;
    }
};

fn transaction(workload: Workload, inputs: *const Inputs) host_mod.Transaction {
    const user = host_mod.Transaction{
        .sender = SENDER,
        .envelope = &inputs.envelope_small,
        .gas_limit = 1_000_000,
        .fee = .{ .dynamic = .{ .max_fee_per_gas = MAX_FEE, .max_priority_fee_per_gas = PRIORITY_FEE } },
        .base_fee = BLOCK.base_fee,
        .to = CONTRACT,
    };
    var tx = user;
    switch (workload) {
        .eth_transfer => {
            tx.to = RECIPIENT;
            tx.value = 1_000_000_000;
        },
        .deposit_mint => return .{
            .sender = SENDER,
            .envelope = &l1_attributes.DEPOSIT_ENVELOPE,
            .gas_limit = 100_000,
            .base_fee = BLOCK.base_fee,
            .value = ETHER / 2,
            .to = RECIPIENT,
            .deposit = host_mod.DepositTransactionParts.deposit(@splat(0x11), ETHER, false),
        },
        .l1_attributes_deposit => {
            return l1_attributes.depositTransaction(.JOVIAN, &inputs.l1_calldata, @splat(0x22), BLOCK.base_fee);
        },
        .compute_loop, .keccak_mapping, .amm_quote => {},
        .p256_verify => {
            tx.to = host_mod.precompiles.P256_VERIFY_ADDRESS;
            tx.input = &inputs.p256;
        },
        .fastlz_4kb => {
            tx.to = RECIPIENT;
            tx.input = &inputs.payload;
            tx.envelope = &inputs.envelope_4kb;
        },
    }
    return tx;
}

fn seedState(db: *Database, workload: Workload) !void {
    try db.set_account(SENDER.bytes, .{
        .balance = 10_000 * ETHER,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    const code: ?[]const u8 = switch (workload) {
        .compute_loop => &COMPUTE_CODE,
        .keccak_mapping => &KECCAK_MAPPING_CODE,
        .amm_quote => &AMM_QUOTE_CODE,
        .l1_attributes_deposit => &L1_BLOCK_WRITER_CODE,
        else => null,
    };
    const target = if (workload == .l1_attributes_deposit) op.system_contracts.L1_BLOCK else CONTRACT;
    if (code) |bytes| {
        try db.set_account(target.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = try db.set_code(bytes),
            .storage_root = @splat(0),
        });
    }
}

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

fn benchWorkloadForProfile(
    io: std.Io,
    allocator: std.mem.Allocator,
    comptime profile: EvmProfile,
    workload: Workload,
    inputs: *const Inputs,
) !SampleStats {
    var db = Database.init(allocator);
    defer db.deinit();
    try seedState(&db, workload);
    var host = try OpMainnetHost(.mainnet, .JOVIAN, profile).init(allocator, &db, BLOCK);
    defer host.deinit();

    const info = fees.realJovianInfo();
    const tx = transaction(workload, inputs);
    const slot_address = if (workload == .l1_attributes_deposit) op.system_contracts.L1_BLOCK else CONTRACT;
    // Warmup >= 20 calls so balanced JIT (threshold 16) compiles before measurement.
    const warmup: usize = 24;
    const iters: usize = 80;
    var samples: [iters]u64 = undefined;
    var digest: ParityDigest = undefined;

    var i: usize = 0;
    while (i < warmup + iters) : (i += 1) {
        try host.setBlock(BLOCK);
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        const receipt = if (workload.isDeposit()) try host.executeFromState(tx) else try host.execute(info, tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        if (!receipt.success) return error.BenchmarkTxFailed;
        digest = .{
            .success = receipt.success,
            .gas_used = receipt.gas_used,
            .settlement = receipt.settlement,
            .sender_balance = (try db.get_account(SENDER.bytes)).?.balance,
            .slot0 = try db.get_storage(slot_address.bytes, 0),
            .slot1 = try db.get_storage(slot_address.bytes, 1),
        };
        try db.revert_to_snapshot(snap);
        if (i >= warmup) samples[i - warmup] = dt;
    }
    return computeStats(&samples, digest);
}

/// Median nanoseconds of one L1 data fee plus operator fee plus DA footprint computation.
fn benchMicroL1Fee(io: std.Io, envelope: []const u8) f64 {
    const info = fees.realJovianInfo();
    const batches: usize = 60;
    const inner: usize = 500;
    var samples: [batches]u64 = undefined;
    for (0..batches) |b| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u256 = 0;
        for (0..inner) |_| {
            acc +%= fees.l1DataFee(info, .JOVIAN, envelope);
            acc +%= fees.daFootprint(info, .JOVIAN, envelope);
        }
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
        samples[b] = dt;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[batches / 2])) / @as(f64, @floatFromInt(inner));
}

/// Median nanoseconds of one Jovian `nextBaseFee` over header 147,200,612.
fn benchMicroEip1559(io: std.Io) !f64 {
    const extra = [_]u8{ 0x01, 0, 0, 0, 0xfa, 0, 0, 0, 0x02, 0, 0, 0, 0, 0, 0, 0, 0 };
    const parent = host_mod.eip1559.ParentHeader{
        .gas_limit = 40_000_000,
        .gas_used = 13_431_042,
        .blob_gas_used = 1_909_200,
        .base_fee = 20_141,
        .extra_data = &extra,
    };
    if (try host_mod.eip1559.nextBaseFee(.mainnet, .JOVIAN, .JOVIAN, parent) != 20_115) return error.BaseFeeMismatch;
    const batches: usize = 60;
    const inner: usize = 2_000;
    var samples: [batches]u64 = undefined;
    for (0..batches) |b| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u256 = 0;
        for (0..inner) |k| {
            // Vary the parent so the call cannot be folded to a constant.
            var header = parent;
            header.gas_used += k * 1_000 + b;
            std.mem.doNotOptimizeAway(&header);
            acc +%= try host_mod.eip1559.nextBaseFee(.mainnet, .JOVIAN, .JOVIAN, header);
        }
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
        samples[b] = dt;
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[batches / 2])) / @as(f64, @floatFromInt(inner));
}

const Matrix = [Workload.ALL.len][EvmProfile.ALL.len]SampleStats;

fn writeJson(w: *std.Io.Writer, matrix: *const Matrix, l1_fee_ns: f64, eip1559_ns: f64) !void {
    try w.writeAll("{\"chain\":\"op_mainnet\",\"chain_id\":10,\"spec\":\"jovian\",\"parity_ok\":true,");
    try w.print("\"l1_fee_4kb_ns\":{d:.2},\"eip1559_next_base_fee_ns\":{d:.2},\"workloads\":[\n", .{ l1_fee_ns, eip1559_ns });
    for (Workload.ALL, 0..) |wl, w_idx| {
        const digest = matrix[w_idx][0].digest;
        try w.print("  {{\"name\":\"{s}\",\"gas_used\":{d},\"l1_fee_wei\":\"{d}\",\"profiles\":{{", .{
            wl.name(),
            digest.gas_used,
            digest.settlement.l1_fee_vault,
        });
        for (EvmProfile.ALL, 0..) |prof, p_idx| {
            const st = matrix[w_idx][p_idx];
            const sep = if (p_idx == 0) "" else ",";
            try w.print("{s}\"{s}\":{{\"median_ns\":{d:.1},\"p95_ns\":{d:.1},\"mgas_s\":{d:.1}}}", .{
                sep, prof.slug(), st.median_ns, st.p95_ns, st.mgas_per_sec,
            });
        }
        const comma = if (w_idx + 1 < Workload.ALL.len) "," else "";
        try w.print("}}}}{s}\n", .{comma});
    }
    try w.writeAll("]}\n");
}

fn writeMarkdown(w: *std.Io.Writer, matrix: *const Matrix, l1_fee_ns: f64, eip1559_ns: f64) !void {
    try w.writeAll("# OP Mainnet (`10`, `jovian`) Multi-Config Guillotine Benchmark\n\n");
    try w.print("- **0-tolerance parity:** `{d}/{d}` workloads x `7/7` profiles exact match " ++
        "(gas, four fee vaults, sender balance, DA footprint, storage)\n", .{ Workload.ALL.len, Workload.ALL.len });
    try w.print("- **Fjord L1 data fee + Jovian DA footprint, 4 KiB envelope:** `{d:.2} ns/op`\n", .{l1_fee_ns});
    try w.print("- **Jovian `nextBaseFee` (header 147,200,612):** `{d:.2} ns/op`\n\n", .{eip1559_ns});
    try w.writeAll("| Workload | Gas | L1 fee (wei) | portable (ns) | optimized (ns) | keccak (ns) | jit-bal (ns) " ++
        "| jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
    try w.writeAll("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (Workload.ALL, 0..) |wl, w_idx| {
        const row = matrix[w_idx];
        var best_ns = row[0].median_ns;
        for (row) |st| best_ns = @min(best_ns, st.median_ns);
        const speedup = if (best_ns > 0) row[0].median_ns / best_ns else 1.0;
        try w.print("| `{s}` | {d} | {d} |", .{ wl.name(), row[0].digest.gas_used, row[0].digest.settlement.l1_fee_vault });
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

    const inputs = try Inputs.init();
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
    // The L1 attributes deposit must leave the real L1Block base fee in slot 1.
    if (matrix[2][0].digest.slot1 != 110_879_470) return error.L1BlockSlotMismatch;

    const l1_fee_ns = benchMicroL1Fee(io, &inputs.envelope_4kb);
    const eip1559_ns = try benchMicroEip1559(io);

    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;
    if (json_mode) {
        try writeJson(w, &matrix, l1_fee_ns, eip1559_ns);
    } else {
        try writeMarkdown(w, &matrix, l1_fee_ns, eip1559_ns);
    }
    try stdout.interface.flush();
}
