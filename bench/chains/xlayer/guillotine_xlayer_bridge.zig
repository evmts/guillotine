//! C-ABI bridge exposing Guillotine's X Layer (`196`) hosts across multiple
//! `EvmProfile` configurations for in-process head-to-head benchmarking and
//! 0-tolerance wei/gas/storage parity verification against `op-revm`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = voltaire.Address;
const Database = evm.Database;
const xl = chains.xlayer;
const sc = xl.system_contracts;
const host_mod = chains.hosts.xlayer;
const XLayerHost = chains.XLayerHost;

pub const XLayerTxInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    spec_id: u8, // 0=isthmus (optimized profile only), 1=jovian
    is_create: u8,
    is_deposit: u8,
    block_number: u64,
    timestamp: u64,
    block_gas_limit: u64,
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

/// Every amount is a 32-byte big-endian word of wei.
pub const XLayerBenchOutcome = extern struct {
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
    return word(if (try db.get_account(addr.bytes)) |acc| acc.balance else 0);
}

fn seed(db: *Database, req: *const XLayerTxInput) !void {
    try db.set_account(req.sender, .{
        .balance = 1_000 * sc.OKB,
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    if (req.code_len > 0 and req.is_create == 0) {
        const hash = try db.set_code(req.code_ptr.?[0..req.code_len]);
        try db.set_account(req.to, .{ .balance = 0, .nonce = 1, .code_hash = hash, .storage_root = @splat(0) });
    }
}

fn buildTx(req: *const XLayerTxInput) host_mod.Transaction {
    const to_addr = Address{ .bytes = req.to };
    var tx = host_mod.Transaction{
        .sender = .{ .bytes = req.sender },
        .envelope = req.envelope_ptr.?[0..req.envelope_len],
        .gas_limit = req.gas_limit,
        .base_fee = req.base_fee,
        .value = req.value_lo,
        .nonce = 0,
        .to = if (req.is_create != 0) null else to_addr,
        .input = if (req.input_len > 0) req.input_ptr.?[0..req.input_len] else &.{},
        .is_call = req.is_create == 0,
    };
    if (req.is_deposit != 0) {
        tx.deposit = host_mod.DepositParts.deposit(@splat(0x11), req.mint_lo, false);
    } else {
        tx.fee = .{ .dynamic = .{
            .max_fee_per_gas = req.max_fee_per_gas,
            .max_priority_fee_per_gas = req.max_priority_fee_per_gas,
        } };
    }
    return tx;
}

fn runProfileBench(
    comptime spec: xl.OpSpecId,
    comptime profile: chains.EvmProfile,
    req: *const XLayerTxInput,
    out: *XLayerBenchOutcome,
) !void {
    if (req.envelope_len == 0) return error.MissingEnvelope;
    var db = Database.init(allocator);
    defer db.deinit();
    try seed(&db, req);

    var host = try XLayerHost(.mainnet, spec, profile).init(allocator, &db, .{
        .chain_id = 196,
        .number = req.block_number,
        .timestamp = req.timestamp,
        .gas_limit = req.block_gas_limit,
        .coinbase = sc.SEQUENCER_FEE_VAULT,
        .base_fee = req.base_fee,
    });
    defer host.deinit();
    try host.applyL1Attributes(.{
        .l1_base_fee = req.l1_base_fee,
        .l1_blob_base_fee = req.l1_blob_base_fee,
        .base_fee_scalar = req.base_fee_scalar,
        .blob_base_fee_scalar = req.blob_base_fee_scalar,
        .operator_fee_scalar = req.operator_fee_scalar,
        .operator_fee_constant = req.operator_fee_constant,
        .da_footprint_gas_scalar = std.math.cast(u16, req.da_footprint_gas_scalar) orelse return error.ScalarOutOfRange,
    });

    const tx = buildTx(req);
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

        out.* = .{
            .success = if (res.success) 1 else 0,
            .gas_used = res.gas_used,
            .sender_balance = try balanceWord(&db, tx.sender),
            .sequencer_vault = try balanceWord(&db, sc.SEQUENCER_FEE_VAULT),
            .base_fee_vault = try balanceWord(&db, sc.BASE_FEE_VAULT),
            .l1_fee_vault = try balanceWord(&db, sc.L1_FEE_VAULT),
            .operator_fee_vault = try balanceWord(&db, sc.OPERATOR_FEE_VAULT),
            .slot0 = word(try db.get_storage(req.to, 0)),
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

/// Returns 0 on success, -1 for an unknown `(spec_id, profile_id)`, -2 when execution failed.
export fn gxlayer_bench_tx(req: *const XLayerTxInput, out: *XLayerBenchOutcome) i32 {
    const res = switch (req.spec_id) {
        0 => switch (req.profile_id) {
            1 => runProfileBench(.ISTHMUS, .optimized, req, out),
            else => return -1,
        },
        1 => switch (req.profile_id) {
            0 => runProfileBench(.JOVIAN, .portable, req, out),
            1 => runProfileBench(.JOVIAN, .optimized, req, out),
            2 => runProfileBench(.JOVIAN, .keccak_cached, req, out),
            3 => runProfileBench(.JOVIAN, .jit_aggressive, req, out),
            else => return -1,
        },
        else => return -1,
    };
    res catch |err| {
        std.log.err("xlayer bridge: {s}", .{@errorName(err)});
        return -2;
    };
    return 0;
}
