//! C-ABI bridge exposing Guillotine's HyperEVM (`999`) hosts across multiple `EvmProfile`
//! configurations for in-process head-to-head benchmarking and 0-tolerance
//! wei/gas/storage/output parity verification against `revm`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = voltaire.Address;
const Database = evm.Database;
const hyper = chains.hyperevm;
const host_common = chains.host_common;
const HyperEvmHost = chains.HyperEvmHost;

pub const HyperEvmTxInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    is_create: u8,
    big_block: u8,
    block_number: u64,
    base_fee: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    gas_limit: u64,
    value_lo: u64,
    sender: [20]u8,
    to: [20]u8,
    code_ptr: ?[*]const u8,
    code_len: usize,
    input_ptr: ?[*]const u8,
    input_len: usize,
    warmup: u32,
    iters: u32,
};

pub const HyperEvmBenchOutcome = extern struct {
    success: u8,
    gas_used: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    zero_balance_lo: u64,
    sender_balance_lo: u64,
    slot0_lo: u64,
    output_len: u64,
    output_hash: u64,
    median_ns: f64,
};

/// HyperCore fixture shared with the comparator's `revm` read precompiles.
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

/// FNV-1a 64 over the returned bytes (mirrored by the Rust comparator).
fn fnv1a(bytes: []const u8) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (bytes) |byte| {
        hash ^= byte;
        hash *%= 0x100000001b3;
    }
    return hash;
}

fn lowBalance(db: *Database, address: Address) !u64 {
    return if (try db.get_account(address.bytes)) |acc| @truncate(acc.balance) else 0;
}

fn seedDatabase(db: *Database, req: *const HyperEvmTxInput) !void {
    try db.set_account(req.sender, .{
        .balance = 1_000_000_000_000_000_000_000,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    try chains.hosts.hyperevm.installCoreWriter(db);
    try chains.hosts.hyperevm.installHypeSystemContract(db);
    if (req.code_len == 0 or req.is_create != 0) return;
    const hash = try db.set_code(req.code_ptr.?[0..req.code_len]);
    try db.set_account(req.to, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
}

fn runProfileBench(
    comptime profile: chains.EvmProfile,
    req: *const HyperEvmTxInput,
    out: *HyperEvmBenchOutcome,
) !void {
    var db = Database.init(allocator);
    defer db.deinit();
    try seedDatabase(&db, req);

    const sender = Address{ .bytes = req.sender };
    const to_addr = Address{ .bytes = req.to };
    const kind: hyper.DualBlockKind = if (req.big_block != 0) .big else .small;
    var host = try HyperEvmHost(.mainnet, .V2, profile).init(allocator, &db, .{
        .chain_id = 999,
        .number = req.block_number,
        .timestamp = 1_796_536_860,
        .gas_limit = kind.gasLimit(.mainnet, req.block_number),
        .coinbase = hyper.system_contracts.COINBASE,
        .base_fee = req.base_fee,
    });
    defer host.deinit();
    host.setCoreState(&CORE);

    const input_slice: []const u8 = if (req.input_len > 0) req.input_ptr.?[0..req.input_len] else &.{};
    const iters: usize = @max(@as(usize, 1), req.iters);
    const warmup: usize = req.warmup;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);

    var io_inst = std.Io.Threaded.init_single_threaded;
    const io = io_inst.io();

    var idx: usize = 0;
    while (idx < warmup + iters) : (idx += 1) {
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        var res = try host.execute(.{
            .kind = .eip1559,
            .sender = sender,
            .to = if (req.is_create != 0) null else to_addr,
            .nonce = 0,
            .gas_limit = req.gas_limit,
            .fee = .{ .dynamic = .{
                .max_fee_per_gas = req.max_fee_per_gas,
                .max_priority_fee_per_gas = req.max_priority_fee_per_gas,
            } },
            .value = req.value_lo,
            .input = input_slice,
        });
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer res.deinit(allocator);

        out.* = .{
            .success = @intFromBool(res.success),
            .gas_used = res.gas_used,
            .base_fee_paid_lo = @truncate(res.base_fee_paid),
            .priority_fee_paid_lo = @truncate(res.priority_fee_paid),
            .zero_balance_lo = try lowBalance(&db, voltaire.ZERO_ADDRESS),
            .sender_balance_lo = try lowBalance(&db, sender),
            .slot0_lo = @truncate(try db.get_storage(to_addr.bytes, 0)),
            .output_len = if (req.is_create != 0) 0 else res.output.len,
            .output_hash = if (req.is_create != 0) fnv1a(&.{}) else fnv1a(res.output),
            .median_ns = 0,
        };
        try db.revert_to_snapshot(snap);
        if (idx >= warmup) samples[idx - warmup] = dt;
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    out.median_ns = if (iters % 2 == 1)
        @floatFromInt(samples[iters / 2])
    else
        @as(f64, @floatFromInt(samples[iters / 2 - 1] + samples[iters / 2])) / 2.0;
}

export fn ghyper_bench_tx(req: *const HyperEvmTxInput, out: *HyperEvmBenchOutcome) i32 {
    const res = switch (req.profile_id) {
        0 => runProfileBench(.portable, req, out),
        1 => runProfileBench(.optimized, req, out),
        2 => runProfileBench(.keccak_cached, req, out),
        3 => runProfileBench(.jit_aggressive, req, out),
        else => return -1,
    };
    res catch return -2;
    return 0;
}
