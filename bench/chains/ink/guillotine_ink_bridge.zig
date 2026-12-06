//! C-ABI bridge exposing Guillotine's Ink (`57073`) hosts across multiple
//! `EvmProfile` configurations for in-process head-to-head benchmarking and
//! 0-tolerance wei/gas/storage parity verification against `op-revm`.
//!
//! The caller supplies the L1 attributes; the bridge writes them into `L1Block`
//! storage and `InkHost` reads them back per transaction, exactly as on chain.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = voltaire.Address;
const Database = evm.Database;
const ink = chains.ink;
const sys = ink.system_contracts;
const InkHost = chains.InkHost;
const OpSpecId = ink.OpSpecId;
const DepositParts = evm.layer2.optimism.DepositTransactionParts;

pub const InkTxInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    spec_id: u8, // 0=isthmus, 1=jovian
    is_create: u8,
    is_deposit: u8,
    base_fee: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    gas_limit: u64,
    value_lo: u64,
    mint_lo: u64,
    l1_base_fee: u64,
    l1_blob_base_fee: u64,
    operator_fee_constant: u64,
    base_fee_scalar: u32,
    blob_base_fee_scalar: u32,
    operator_fee_scalar: u32,
    da_footprint_gas_scalar: u32,
    sender: [20]u8,
    to: [20]u8,
    code_ptr: ?[*]const u8,
    code_len: usize,
    input_ptr: ?[*]const u8,
    input_len: usize,
    envelope_ptr: ?[*]const u8,
    envelope_len: usize,
    warmup: u32,
    iters: u32,
};

pub const InkBenchOutcome = extern struct {
    success: u8,
    gas_used: u64,
    sender_balance: [32]u8,
    sequencer_vault: [32]u8,
    base_fee_vault: [32]u8,
    l1_fee_vault: [32]u8,
    operator_fee_vault: [32]u8,
    slot0: [32]u8,
    median_ns: f64,
};

fn word(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

fn balanceWord(db: *Database, addr: Address) ![32]u8 {
    return word(if (try db.get_account(addr.bytes)) |account| account.balance else 0);
}

fn seed(db: *Database, req: *const InkTxInput) !void {
    try db.set_account(req.sender, .{
        .balance = 1_000_000_000_000_000_000_000,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    if (req.code_len > 0 and req.is_create == 0) {
        try db.set_account(req.to, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = try db.set_code(req.code_ptr.?[0..req.code_len]),
            .storage_root = @splat(0),
        });
    }
}

fn runProfileBench(
    comptime spec: OpSpecId,
    comptime profile: chains.EvmProfile,
    req: *const InkTxInput,
    out: *InkBenchOutcome,
) !void {
    var db = Database.init(allocator);
    defer db.deinit();
    try seed(&db, req);

    const schedule = ink.hardforks.MAINNET;
    const timestamp = comptime schedule.activation(spec).? + 86_400;
    var host = try InkHost(.mainnet, spec, profile).init(allocator, &db, .{
        .chain_id = 57_073,
        .number = timestamp - schedule.genesis_time,
        .timestamp = timestamp,
        .gas_limit = 30_000_000,
        .coinbase = sys.SEQUENCER_FEE_VAULT,
        .base_fee = req.base_fee,
    });
    defer host.deinit();
    try host.applyL1Attributes(.{
        .l1_base_fee = req.l1_base_fee,
        .base_fee_scalar = req.base_fee_scalar,
        .blob_base_fee = req.l1_blob_base_fee,
        .blob_base_fee_scalar = req.blob_base_fee_scalar,
        .operator_fee_scalar = req.operator_fee_scalar,
        .operator_fee_constant = req.operator_fee_constant,
        .da_footprint_gas_scalar = std.math.cast(u16, req.da_footprint_gas_scalar) orelse return error.ScalarOutOfRange,
    });

    const sender = Address{ .bytes = req.sender };
    const to_addr = Address{ .bytes = req.to };
    const is_deposit = req.is_deposit != 0;
    const tx = evm.layer2.executor.Transaction{
        .sender = sender,
        .envelope = if (req.envelope_len > 0) req.envelope_ptr.?[0..req.envelope_len] else &.{},
        .gas_limit = req.gas_limit,
        .fee = if (is_deposit) .{ .legacy = 0 } else .{ .dynamic = .{
            .max_fee_per_gas = req.max_fee_per_gas,
            .max_priority_fee_per_gas = req.max_priority_fee_per_gas,
        } },
        .base_fee = req.base_fee,
        .value = req.value_lo,
        .nonce = 0,
        .to = if (req.is_create != 0) null else to_addr,
        .input = if (req.input_len > 0) req.input_ptr.?[0..req.input_len] else &.{},
        .is_call = req.is_create == 0,
        .deposit = if (is_deposit) DepositParts.deposit(@splat(0x11), req.mint_lo, false) else null,
    };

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
        var res = try host.execute(tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        defer res.deinit(allocator);

        out.success = @intFromBool(res.success);
        out.gas_used = res.gas_used;
        out.sender_balance = try balanceWord(&db, sender);
        out.sequencer_vault = try balanceWord(&db, sys.SEQUENCER_FEE_VAULT);
        out.base_fee_vault = try balanceWord(&db, sys.BASE_FEE_VAULT);
        out.l1_fee_vault = try balanceWord(&db, sys.L1_FEE_VAULT);
        out.operator_fee_vault = try balanceWord(&db, sys.OPERATOR_FEE_VAULT);
        out.slot0 = word(try db.get_storage(to_addr.bytes, 0));
        try db.revert_to_snapshot(snap);
        if (idx >= warmup) samples[idx - warmup] = dt;
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    out.median_ns = if (iters % 2 == 1)
        @floatFromInt(samples[iters / 2])
    else
        @as(f64, @floatFromInt(samples[iters / 2 - 1] + samples[iters / 2])) / 2.0;
}

fn runSpec(comptime spec: OpSpecId, req: *const InkTxInput, out: *InkBenchOutcome) !void {
    return switch (req.profile_id) {
        0 => runProfileBench(spec, .portable, req, out),
        1 => runProfileBench(spec, .optimized, req, out),
        2 => runProfileBench(spec, .keccak_cached, req, out),
        3 => runProfileBench(spec, .jit_aggressive, req, out),
        else => error.UnknownProfile,
    };
}

/// Returns 0 on success, -1 for an unknown spec or profile, -2 when execution failed.
export fn gink_bench_tx(req: *const InkTxInput, out: *InkBenchOutcome) i32 {
    const res = switch (req.spec_id) {
        0 => runSpec(.ISTHMUS, req, out),
        1 => runSpec(.JOVIAN, req, out),
        else => return -1,
    };
    res catch |err| {
        std.log.err("gink_bench_tx failed: {s}", .{@errorName(err)});
        return if (err == error.UnknownProfile) -1 else -2;
    };
    return 0;
}
