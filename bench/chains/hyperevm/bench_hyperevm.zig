//! Multi-config ReleaseFast benchmark suite for HyperEVM (`999`, Hyperliquid).
//!
//! Benchmarks all 7 Guillotine `EvmProfile` configurations (`portable`, `optimized`,
//! `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`) across
//! HyperEVM-specific workloads and enforces 0-tolerance gas, burned base fee, zero-address
//! priority fee, storage, output and `RawAction` parity across every configuration.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const hyper = chains.hyperevm;
const host_common = chains.host_common;
const HyperEvmHost = chains.HyperEvmHost;
const EvmProfile = chains.EvmProfile;
const DualBlockKind = hyper.DualBlockKind;
const Address = voltaire.Address;
const Database = evm.Database;

const ETHER: u256 = 1_000_000_000_000_000_000;
const SENDER = Address.fromU256(0xA11CE);
const RECIPIENT = Address.fromU256(0xB0B);
const CONTRACT = Address.fromU256(0xC0DE);
const BLOCK_NUMBER: u64 = hyper.hardforks.MAINNET.mrb;
const BASE_FEE: u64 = 250_000_000;
const MAX_FEE: u64 = 1_000_000_000;
const PRIORITY_FEE: u64 = 50_000_000;

/// 200-iteration `acc += i * i + i` loop storing the checksum into slot 0.
const COMPUTE_CODE = [_]u8{
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x80, 0x02, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90,
    0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 keccak256 mapping slot derivations XOR-folded into slot 0.
const KECCAK_MAPPING_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60,
    0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01,
    0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 64 constant-product AMM quotes: out = (dx * 997 * y) / (x * 1000 + dx * 997).
const AMM_QUOTE_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84,
    0x80, 0x61, 0x03, 0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61,
    0x03, 0xe8, 0x02, 0x01, 0x90, 0x04, 0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60,
    0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
};

/// 16 STATICCALLs to oraclePx(0) at 0x807, summing the prices into slot 0.
const READ_ORACLE_LOOP_CODE = [_]u8{
    0x60, 0x00, 0x60, 0x10, 0x5b, // acc = 0; i = 16; JUMPDEST (pc=4)
    0x60, 0x00, 0x60, 0x00, 0x52, // MSTORE(0, 0) -> perp 0
    0x60, 0x20, 0x60, 0x00, 0x60, 0x20, 0x60, 0x00, 0x61, 0x08, 0x07, 0x5a, 0xfa, 0x50, // STATICCALL; POP
    0x60, 0x00, 0x51, // MLOAD(0) -> [px, i, acc]
    0x90, 0x91, 0x01, 0x90, // SWAP1 SWAP2 ADD SWAP1 -> [i, acc + px]
    0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, // i -= 1; loop
    0x50, 0x60, 0x00, 0x55, 0x00, // SSTORE(0, acc)
};

/// Linked ERC-20 stand-in for system calls: SSTORE(0, CALLDATALOAD(0) + BASEFEE); STOP.
const SYSTEM_TARGET_CODE = [_]u8{ 0x60, 0x00, 0x35, 0x48, 0x01, 0x60, 0x00, 0x55, 0x00 };

/// Deploys 24,576 zero bytes: PUSH2 0x6000; PUSH1 0; RETURN.
const INIT_24K = [_]u8{ 0x61, 0x60, 0x00, 0x60, 0x00, 0xf3 };

/// ECRECOVER vector from nanoreth's MRB tests.
const ECRECOVER_HEX =
    "456e9aea5e197a1f1af7a3e85a3212fa4049a3ba34c2289b4c860fc0b0c64ef3" ++
    "000000000000000000000000000000000000000000000000000000000000001c" ++
    "9242685bf161793cc25603c231bc2f568eb630ea16aa137d2664ac8038825608" ++
    "4f8ae3bd7535248d0bd448298cc2e2071e56992d0774dc340c368ae950852ada";

const CORE = hyper.CoreState{
    .l1_block_number = 1_247_320_174,
    .perps = &.{.{
        .info = .{ .coin = "BTC", .margin_table_id = 56, .sz_decimals = 5, .max_leverage = 40, .only_isolated = false },
        .mark_px = 440_944,
        .oracle_px = 440_900,
        .bbo = .{ .bid = 439_300, .ask = 439_390 },
        .default_leverage = 20,
    }},
};

const Workload = enum {
    hype_transfer,
    compute_loop,
    keccak_mapping_64,
    amm_quote_64,
    core_writer_raw_action,
    read_oracle_px_x16,
    read_perp_asset_info,
    mrb_ecrecover,
    hype_bridge_deposit,
    big_block_24kb_deploy,
    core_system_call,

    pub const ALL = [_]Workload{
        .hype_transfer,          .compute_loop,          .keccak_mapping_64,    .amm_quote_64,
        .core_writer_raw_action, .read_oracle_px_x16,    .read_perp_asset_info, .mrb_ecrecover,
        .hype_bridge_deposit,    .big_block_24kb_deploy, .core_system_call,
    };

    pub fn name(self: Workload) []const u8 {
        return switch (self) {
            .hype_transfer => "hype_transfer_fee_burn",
            .compute_loop => "compute_mul_add_loop_200",
            .keccak_mapping_64 => "keccak_mapping_slot_64",
            .amm_quote_64 => "amm_constant_product_64",
            .core_writer_raw_action => "core_writer_send_raw_action",
            .read_oracle_px_x16 => "read_oracle_px_staticcall_x16",
            .read_perp_asset_info => "read_perp_asset_info_direct",
            .mrb_ecrecover => "mrb_ecrecover_x5",
            .hype_bridge_deposit => "hype_bridge_deposit_0x2222",
            .big_block_24kb_deploy => "big_block_24kb_deploy",
            .core_system_call => "core_system_call_zero_fee",
        };
    }

    fn kind(self: Workload) DualBlockKind {
        return if (self == .big_block_24kb_deploy) .big else .small;
    }

    fn code(self: Workload) ?[]const u8 {
        return switch (self) {
            .compute_loop => &COMPUTE_CODE,
            .keccak_mapping_64 => &KECCAK_MAPPING_CODE,
            .amm_quote_64 => &AMM_QUOTE_CODE,
            .read_oracle_px_x16 => &READ_ORACLE_LOOP_CODE,
            .core_system_call => &SYSTEM_TARGET_CODE,
            else => null,
        };
    }

    fn target(self: Workload) ?Address {
        return switch (self) {
            .hype_transfer => RECIPIENT,
            .core_writer_raw_action => hyper.core_writer.ADDRESS,
            .read_perp_asset_info => hyper.read_precompiles.ReadPrecompile.perp_asset_info.address(),
            .mrb_ecrecover => Address.fromU256(0x01),
            .hype_bridge_deposit => hyper.system_contracts.HYPE_SYSTEM_ADDRESS,
            .big_block_24kb_deploy => null,
            else => CONTRACT,
        };
    }
};

const ParityDigest = struct {
    success: bool,
    gas_used: u64,
    base_fee_paid: u256,
    priority_fee_paid: u256,
    zero_balance: u256,
    slot0: u256,
    output_len: usize,
    output_hash: u64,
    raw_actions: u64,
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
    ecrecover: [128]u8,
    raw_action_calldata: []const u8,
    system_word: [32]u8,
};

fn txInput(workload: Workload, inputs: *const Inputs) []const u8 {
    return switch (workload) {
        .core_writer_raw_action => inputs.raw_action_calldata,
        .read_perp_asset_info => inputs.system_word[0..32],
        .mrb_ecrecover => &inputs.ecrecover,
        .big_block_24kb_deploy => &INIT_24K,
        else => &.{},
    };
}

fn seedDatabase(db: *Database, workload: Workload) !void {
    try db.set_account(SENDER.bytes, .{
        .balance = 10_000 * ETHER,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    if (workload.code()) |bytes| {
        const hash = try db.set_code(bytes);
        try db.set_account(CONTRACT.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = hash,
            .storage_root = @splat(0),
        });
    }
    try chains.hosts.hyperevm.installCoreWriter(db);
    try chains.hosts.hyperevm.installHypeSystemContract(db);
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
    try seedDatabase(&db, workload);

    const blk = host_common.Block{
        .chain_id = 999,
        .number = BLOCK_NUMBER,
        .timestamp = 1_796_536_860,
        .gas_limit = workload.kind().gasLimit(.mainnet, BLOCK_NUMBER),
        .coinbase = hyper.system_contracts.COINBASE,
        .base_fee = BASE_FEE,
    };
    var host = try HyperEvmHost(.mainnet, .V2, profile).init(allocator, &db, blk);
    defer host.deinit();
    host.setCoreState(&CORE);

    // Warmup >= 20 calls so balanced JIT (threshold 16) compiles before measurement.
    const heavy = workload == .big_block_24kb_deploy;
    const warmup: usize = if (heavy) 4 else 24;
    const iters: usize = if (heavy) 20 else 80;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);
    const system = hyper.system_contracts.tokenSystemAddress(200);

    var digest: ParityDigest = undefined;
    var i: usize = 0;
    while (i < warmup + iters) : (i += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        var res = if (workload == .core_system_call)
            try host.executeSystemCall(system, CONTRACT, &inputs.system_word, 500_000)
        else
            try host.execute(.{
                .kind = .eip1559,
                .sender = SENDER,
                .to = workload.target(),
                .nonce = 0,
                .gas_limit = if (heavy) 6_000_000 else 1_000_000,
                .fee = .{ .dynamic = .{ .max_fee_per_gas = MAX_FEE, .max_priority_fee_per_gas = PRIORITY_FEE } },
                .value = switch (workload) {
                    .hype_transfer, .hype_bridge_deposit => 1_000_000_000,
                    else => 0,
                },
                .input = txInput(workload, inputs),
            });
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer res.deinit(allocator);

        var raw_actions: u64 = 0;
        var actions = host.rawActions();
        while (actions.next()) |_| raw_actions += 1;
        digest = .{
            .success = res.success,
            .gas_used = res.gas_used,
            .base_fee_paid = res.base_fee_paid,
            .priority_fee_paid = res.priority_fee_paid,
            .zero_balance = if (try db.get_account(voltaire.ZERO_ADDRESS.bytes)) |acc| acc.balance else 0,
            .slot0 = try db.get_storage(CONTRACT.bytes, 0),
            .output_len = res.output.len,
            .output_hash = std.hash.Wyhash.hash(0, res.output),
            .raw_actions = raw_actions,
        };
        try db.revert_to_snapshot(snap);
        if (!res.success) {
            std.log.err("benchmark tx failed on {s} profile {s}", .{ workload.name(), profile.slug() });
            return error.BenchmarkTxFailed;
        }
        if (i >= warmup) samples[i - warmup] = dt;
    }
    return computeStats(samples, digest);
}

fn medianNsPerOp(samples: []u64, inner: usize) f64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(samples[samples.len / 2])) / @as(f64, @floatFromInt(inner));
}

fn benchMicroEip1559(io: std.Io) !f64 {
    var parent = hyper.eip1559.ParentHeader{ .gas_limit = 3_000_000, .gas_used = 2_018_490, .base_fee = 186_596_805 };
    const inner: usize = 2_000;
    var samples: [60]u64 = undefined;
    for (&samples) |*sample| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u256 = 0;
        for (0..inner) |_| {
            // Feed each result back in so the optimizer cannot fold the loop.
            std.mem.doNotOptimizeAway(&parent);
            const next = try hyper.eip1559.calcBaseFee(parent);
            try hyper.eip1559.verifyBaseFee(parent, next);
            parent.base_fee = next;
            parent.gas_used = 1_000_000 + @as(u64, @truncate(next % 1_000_000));
            acc +%= next;
        }
        sample.* = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
    }
    return medianNsPerOp(&samples, inner);
}

fn benchMicroActionDecode(io: std.Io, calldata: []const u8) !f64 {
    const data = calldata[68..][0..228];
    const inner: usize = 2_000;
    var samples: [60]u64 = undefined;
    for (&samples) |*sample| {
        const t0 = std.Io.Clock.awake.now(io);
        var acc: u64 = 0;
        for (0..inner) |_| {
            const action = try hyper.core_writer.decodeAction(data);
            acc +%= action.limit_order.sz;
        }
        sample.* = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        std.mem.doNotOptimizeAway(acc);
    }
    return medianNsPerOp(&samples, inner);
}

const Matrix = [Workload.ALL.len][EvmProfile.ALL.len]SampleStats;

fn writeJson(w: *std.Io.Writer, matrix: *const Matrix, eip1559_ns: f64, decode_ns: f64) !void {
    try w.writeAll("{\"chain\":\"hyperevm\",\"chain_id\":999,\"spec\":\"v2-mrb\",\"parity_ok\":true,");
    try w.print("\"eip1559_calc_verify_ns\":{d:.2},\"core_writer_decode_ns\":{d:.2},\"workloads\":[\n", .{
        eip1559_ns,
        decode_ns,
    });
    for (Workload.ALL, 0..) |wl, w_idx| {
        try w.print("  {{\"name\":\"{s}\",\"block\":\"{s}\",\"gas_used\":{d},\"profiles\":{{", .{
            wl.name(),
            wl.kind().slug(),
            matrix[w_idx][0].digest.gas_used,
        });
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

fn writeMarkdown(w: *std.Io.Writer, matrix: *const Matrix, eip1559_ns: f64, decode_ns: f64) !void {
    try w.writeAll("# HyperEVM (`999`, HL spec `v2-mrb`) Multi-Config Guillotine Benchmark\n\n");
    try w.print(
        "- **0-tolerance parity:** `{d}/{d}` workloads x `7/7` profiles exact match " ++
            "(gas, burned base fee, zero-address priority fee, storage, output, RawAction logs)\n",
        .{ Workload.ALL.len, Workload.ALL.len },
    );
    try w.print("- **EIP-1559 `calcBaseFee + verifyBaseFee` (0.1 gwei floor):** `{d:.2} ns/op`\n", .{eip1559_ns});
    try w.print("- **CoreWriter `decodeAction` (limit order):** `{d:.2} ns/op`\n\n", .{decode_ns});
    try w.writeAll("| Workload | Block | Gas | portable (ns) | optimized (ns) | keccak (ns) | jit-bal (ns) | " ++
        "jit-agg (ns) | tier1 (ns) | no-fus (ns) | Best vs portable |\n");
    try w.writeAll("| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    for (Workload.ALL, 0..) |wl, w_idx| {
        const row = matrix[w_idx];
        var best_ns = row[0].median_ns;
        for (row) |st| best_ns = @min(best_ns, st.median_ns);
        try w.print("| `{s}` | {s} | {d} |", .{ wl.name(), wl.kind().slug(), row[0].digest.gas_used });
        for (row) |st| try w.print(" {d:.0} |", .{st.median_ns});
        try w.print(" **{d:.2}x** |\n", .{if (best_ns > 0) row[0].median_ns / best_ns else 1.0});
    }
}

fn buildInputs(calldata_buf: []u8) !Inputs {
    var inputs: Inputs = undefined;
    _ = try std.fmt.hexToBytes(&inputs.ecrecover, ECRECOVER_HEX);
    var action_buf: [256]u8 = undefined;
    const action = try hyper.core_writer.encodeAction(.{ .limit_order = .{
        .asset = 0,
        .is_buy = true,
        .limit_px = 4_409_000_000_000,
        .sz = 100_000_000,
        .reduce_only = false,
        .tif = .gtc,
        .cloid = 0,
    } }, &action_buf);
    inputs.raw_action_calldata = try hyper.core_writer.encodeSendRawAction(action, calldata_buf);
    inputs.system_word = @splat(0);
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

    var calldata_buf: [512]u8 = undefined;
    const inputs = try buildInputs(&calldata_buf);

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
    const decode_ns = try benchMicroActionDecode(io, inputs.raw_action_calldata);

    var wbuf: [32768]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &wbuf);
    const w = &stdout.interface;
    if (json_mode) {
        try writeJson(w, &matrix, eip1559_ns, decode_ns);
    } else {
        try writeMarkdown(w, &matrix, eip1559_ns, decode_ns);
    }
    try w.flush();
}
