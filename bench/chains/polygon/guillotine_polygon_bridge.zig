//! C-ABI bridge exposing Guillotine's Polygon PoS (`137`) hosts across multiple
//! `EvmProfile` configurations for in-process head-to-head benchmarking and
//! 0-tolerance wei/gas/storage parity verification against `revm`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = voltaire.Address;
const Database = evm.Database;
const poly = chains.polygon;
const host_common = chains.host_common;
const PolygonHost = chains.PolygonHost;

pub const PolygonTxInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    is_create: u8,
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

pub const PolygonBenchOutcome = extern struct {
    success: u8,
    gas_used: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    burnt_balance_lo: u64,
    coinbase_balance_lo: u64,
    slot0_lo: u64,
    median_ns: f64,
};

fn runProfileBench(
    comptime profile: chains.EvmProfile,
    req: *const PolygonTxInput,
    out: *PolygonBenchOutcome,
) !void {
    var db = Database.init(allocator);
    defer db.deinit();

    const sender = Address{ .bytes = req.sender };
    const to_addr = Address{ .bytes = req.to };
    const init_bal: u256 = 1_000_000_000_000_000_000_000;
    try db.set_account(sender.bytes, .{
        .balance = init_bal,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    if (req.code_len > 0 and req.is_create == 0) {
        const code = req.code_ptr.?[0..req.code_len];
        const hash = try db.set_code(code);
        try db.set_account(to_addr.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = hash,
            .storage_root = @splat(0),
        });
    }

    const blk = host_common.Block{
        .chain_id = 137,
        .number = req.block_number,
        .timestamp = 1_765_000_000,
        .gas_limit = 60_000_000,
        .coinbase = poly.system_contracts.RIO_COINBASE,
        .base_fee = req.base_fee,
    };

    var host = try PolygonHost(.mainnet, .LISOVO_PRO, profile).init(allocator, &db, blk);
    defer host.deinit();

    const input_slice: []const u8 = if (req.input_len > 0) req.input_ptr.?[0..req.input_len] else &.{};
    const iters: usize = @max(@as(usize, 1), req.iters);
    const warmup: usize = req.warmup;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);

    var io_inst = std.Io.Threaded.init_single_threaded;
    const io = io_inst.io();

    var last_success: u8 = 0;
    var last_gas: u64 = 0;
    var last_base: u64 = 0;
    var last_prio: u64 = 0;
    var last_burnt: u64 = 0;
    var last_cb: u64 = 0;
    var last_slot0: u64 = 0;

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

        last_success = if (res.success) 1 else 0;
        last_gas = res.gas_used;
        last_base = @truncate(res.base_fee_paid);
        last_prio = @truncate(res.priority_fee_paid);
        const burnt_addr = poly.system_contracts.burntContractAt(.mainnet, req.block_number) orelse
            poly.system_contracts.MAINNET_BURNT_LISOVO;
        last_burnt = if (try db.get_account(burnt_addr.bytes)) |a| @truncate(a.balance) else 0;
        last_cb = if (try db.get_account(poly.system_contracts.RIO_COINBASE.bytes)) |a| @truncate(a.balance) else 0;
        last_slot0 = @truncate(try db.get_storage(to_addr.bytes, 0));

        try db.revert_to_snapshot(snap);
        if (idx >= warmup) samples[idx - warmup] = dt;
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const med: f64 = if (iters % 2 == 1)
        @floatFromInt(samples[iters / 2])
    else
        @as(f64, @floatFromInt(samples[iters / 2 - 1] + samples[iters / 2])) / 2.0;

    out.* = .{
        .success = last_success,
        .gas_used = last_gas,
        .base_fee_paid_lo = last_base,
        .priority_fee_paid_lo = last_prio,
        .burnt_balance_lo = last_burnt,
        .coinbase_balance_lo = last_cb,
        .slot0_lo = last_slot0,
        .median_ns = med,
    };
}

export fn gpoly_bench_tx(req: *const PolygonTxInput, out: *PolygonBenchOutcome) i32 {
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
