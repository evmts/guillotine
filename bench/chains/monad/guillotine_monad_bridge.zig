//! C-ABI bridge exposing Guillotine's Monad (`143`, MONAD_EIGHT) hosts across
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
const host_common = chains.host_common;
const MonadHost = chains.MonadHost;

const COINBASE = Address.fromU256(0xC01B);

pub const MonadTxInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    is_create: u8,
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

pub const MonadBenchOutcome = extern struct {
    success: u8,
    gas_used: u64,
    gas_billed: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    sender_balance_lo: u64,
    sender_balance_hi: u64,
    coinbase_balance_lo: u64,
    slot0_lo: u64,
    deployed_code_len: u64,
    median_ns: f64,
};

/// 1000 MON, the sender balance both engines start from.
const INITIAL_BALANCE: u256 = 1_000_000_000_000_000_000_000;

fn runProfileBench(
    comptime profile: chains.EvmProfile,
    req: *const MonadTxInput,
    out: *MonadBenchOutcome,
) !void {
    var db = Database.init(allocator);
    defer db.deinit();

    const sender = Address{ .bytes = req.sender };
    const to_addr = Address{ .bytes = req.to };
    try db.set_account(sender.bytes, .{
        .balance = INITIAL_BALANCE,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    if (req.code_len > 0 and req.is_create == 0) {
        const code = (req.code_ptr orelse return error.MissingCode)[0..req.code_len];
        const hash = try db.set_code(code);
        try db.set_account(to_addr.bytes, .{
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
        .base_fee = req.base_fee,
    };

    var host = try MonadHost(.mainnet, .MONAD_EIGHT, profile).init(allocator, &db, blk);
    defer host.deinit();

    const input_slice: []const u8 = if (req.input_len > 0)
        (req.input_ptr orelse return error.MissingInput)[0..req.input_len]
    else
        &.{};
    const iters: usize = @max(@as(usize, 1), req.iters);
    const warmup: usize = req.warmup;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);

    var io_inst = std.Io.Threaded.init_single_threaded;
    const io = io_inst.io();
    var last = std.mem.zeroes(MonadBenchOutcome);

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

        const sender_balance = if (try db.get_account(sender.bytes)) |a| a.balance else 0;
        var code_len: u64 = 0;
        if (res.created_address) |created| {
            if (try db.get_account(created.bytes)) |account| {
                code_len = (try db.get_code(account.code_hash)).len;
            }
        }
        last = .{
            .success = if (res.success) 1 else 0,
            .gas_used = res.gas_used,
            .gas_billed = res.gas_billed,
            .base_fee_paid_lo = @truncate(res.base_fee_paid),
            .priority_fee_paid_lo = @truncate(res.priority_fee_paid),
            .sender_balance_lo = @truncate(sender_balance),
            .sender_balance_hi = @truncate(sender_balance >> 64),
            .coinbase_balance_lo = if (try db.get_account(COINBASE.bytes)) |a| @truncate(a.balance) else 0,
            .slot0_lo = @truncate(try db.get_storage(to_addr.bytes, 0)),
            .deployed_code_len = code_len,
            .median_ns = 0,
        };
        try db.revert_to_snapshot(snap);
        if (idx >= warmup) samples[idx - warmup] = dt;
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    last.median_ns = if (iters % 2 == 1)
        @floatFromInt(samples[iters / 2])
    else
        @as(f64, @floatFromInt(samples[iters / 2 - 1] + samples[iters / 2])) / 2.0;
    out.* = last;
}

export fn gmonad_bench_tx(req: *const MonadTxInput, out: *MonadBenchOutcome) i32 {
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
