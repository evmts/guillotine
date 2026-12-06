//! C-ABI bridge exposing Guillotine's BNB Smart Chain (`56`) hosts across multiple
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
const bsc = chains.bsc;
const host_common = chains.host_common;
const BscHost = chains.BscHost;

pub const BscTxInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    is_create: u8,
    block_number: u64,
    block_timestamp: u64,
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

pub const BscBenchOutcome = extern struct {
    success: u8,
    gas_used: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    system_balance_lo: u64,
    sender_balance_lo: u64,
    slot0_lo: u64,
    median_ns: f64,
};

fn runProfileBench(
    comptime profile: chains.EvmProfile,
    req: *const BscTxInput,
    out: *BscBenchOutcome,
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

    const validator = Address.fromU256(0x7A11D);
    const blk = host_common.Block{
        .chain_id = 56,
        .number = req.block_number,
        .timestamp = req.block_timestamp,
        .gas_limit = 55_000_000,
        .coinbase = validator,
        .base_fee = 0,
    };

    var host = try BscHost(.mainnet, .PASTEUR, profile).init(allocator, &db, blk);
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
    var last_system: u64 = 0;
    var last_sender: u64 = 0;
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
        const system_addr = bsc.system_contracts.SYSTEM_ADDRESS;
        last_system = if (try db.get_account(system_addr.bytes)) |a| @truncate(a.balance) else 0;
        last_sender = if (try db.get_account(sender.bytes)) |a| @truncate(a.balance) else 0;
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
        .system_balance_lo = last_system,
        .sender_balance_lo = last_sender,
        .slot0_lo = last_slot0,
        .median_ns = med,
    };
}

export fn gbsc_bench_tx(req: *const BscTxInput, out: *BscBenchOutcome) i32 {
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
