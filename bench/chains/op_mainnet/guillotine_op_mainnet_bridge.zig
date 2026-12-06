//! C-ABI bridge exposing Guillotine's OP Mainnet (`10`, Jovian) host across multiple
//! `EvmProfile` configurations for in-process head-to-head benchmarking and
//! 0-tolerance wei/gas/fee-vault/storage parity verification against `op-revm`.

const std = @import("std");
const evm = @import("evm");
const chains = @import("chains");
const voltaire = @import("voltaire");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = voltaire.Address;
const Database = evm.Database;
const op = chains.op_mainnet;
const host_mod = chains.hosts.op_mainnet;
const OpMainnetHost = chains.OpMainnetHost;

pub const OpTxInput = extern struct {
    profile_id: u8, // 0=portable, 1=optimized, 2=keccak_cached, 3=jit_aggressive
    is_deposit: u8,
    has_mint: u8,
    reserved: u8 = 0,
    warmup: u32,
    iters: u32,
    block_number: u64,
    timestamp: u64,
    block_gas_limit: u64,
    base_fee: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    gas_limit: u64,
    l1_base_fee: u64,
    l1_base_fee_scalar: u64,
    l1_blob_base_fee: u64,
    l1_blob_base_fee_scalar: u64,
    operator_fee_scalar: u64,
    operator_fee_constant: u64,
    da_footprint_gas_scalar: u64,
    value: [32]u8,
    mint: [32]u8,
    sender_balance: [32]u8,
    sender: [20]u8,
    to: [20]u8,
    code_address: [20]u8,
    code_ptr: ?[*]const u8,
    code_len: usize,
    input_ptr: ?[*]const u8,
    input_len: usize,
    envelope_ptr: ?[*]const u8,
    envelope_len: usize,
};

pub const OpBenchOutcome = extern struct {
    success: u8,
    gas_used: u64,
    da_footprint: u64,
    sender_balance: [32]u8,
    sequencer_vault: [32]u8,
    base_fee_vault: [32]u8,
    l1_fee_vault: [32]u8,
    operator_fee_vault: [32]u8,
    slot0: [32]u8,
    slot1: [32]u8,
    median_ns: f64,
};

fn word(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

fn balanceOf(db: *Database, address: Address) !u256 {
    const account = (try db.get_account(address.bytes)) orelse return 0;
    return account.balance;
}

fn l1Info(req: *const OpTxInput) !host_mod.L1BlockInfo {
    var info = host_mod.L1BlockInfo.empty();
    info.l2_block = req.block_number;
    info.l1_base_fee = req.l1_base_fee;
    info.l1_base_fee_scalar = req.l1_base_fee_scalar;
    info.l1_blob_base_fee = req.l1_blob_base_fee;
    info.l1_blob_base_fee_scalar = req.l1_blob_base_fee_scalar;
    info.operator_fee_scalar = req.operator_fee_scalar;
    info.operator_fee_constant = req.operator_fee_constant;
    info.da_footprint_gas_scalar = std.math.cast(u16, req.da_footprint_gas_scalar) orelse return error.ScalarOutOfRange;
    return info;
}

fn seedState(db: *Database, req: *const OpTxInput) !void {
    try db.set_account(req.sender, .{
        .balance = std.mem.readInt(u256, &req.sender_balance, .big),
        .nonce = 0,
        .code_hash = voltaire.EMPTY_CODE_HASH,
        .storage_root = @splat(0),
    });
    if (req.code_len == 0) return;
    const code = (req.code_ptr orelse return error.MissingCode)[0..req.code_len];
    try db.set_account(req.code_address, .{
        .balance = 0,
        .nonce = 1,
        .code_hash = try db.set_code(code),
        .storage_root = @splat(0),
    });
}

fn buildTransaction(req: *const OpTxInput) !host_mod.Transaction {
    const input: []const u8 = if (req.input_len > 0) (req.input_ptr orelse return error.MissingInput)[0..req.input_len] else &.{};
    const envelope = (req.envelope_ptr orelse return error.MissingEnvelope)[0..req.envelope_len];
    var tx = host_mod.Transaction{
        .sender = Address{ .bytes = req.sender },
        .envelope = envelope,
        .gas_limit = req.gas_limit,
        .base_fee = req.base_fee,
        .value = std.mem.readInt(u256, &req.value, .big),
        .to = Address{ .bytes = req.to },
        .input = input,
    };
    if (req.is_deposit != 0) {
        const mint: ?u128 = if (req.has_mint != 0)
            std.math.cast(u128, std.mem.readInt(u256, &req.mint, .big)) orelse return error.MintOutOfRange
        else
            null;
        tx.deposit = host_mod.DepositTransactionParts.deposit(@splat(0x11), mint, false);
    } else {
        tx.fee = .{ .dynamic = .{
            .max_fee_per_gas = req.max_fee_per_gas,
            .max_priority_fee_per_gas = req.max_priority_fee_per_gas,
        } };
    }
    return tx;
}

fn runProfileBench(comptime profile: chains.EvmProfile, req: *const OpTxInput, out: *OpBenchOutcome) !void {
    var db = Database.init(allocator);
    defer db.deinit();
    try seedState(&db, req);

    const block = host_mod.Block{
        .number = req.block_number,
        .timestamp = req.timestamp,
        .gas_limit = req.block_gas_limit,
        .base_fee = req.base_fee,
    };
    var host = try OpMainnetHost(.mainnet, .JOVIAN, profile).init(allocator, &db, block);
    defer host.deinit();
    const info = try l1Info(req);
    const tx = try buildTransaction(req);
    const slot_address = Address{ .bytes = req.code_address };

    const iters: usize = @max(@as(usize, 1), req.iters);
    const warmup: usize = req.warmup;
    const samples = try allocator.alloc(u64, iters);
    defer allocator.free(samples);
    var io_inst = std.Io.Threaded.init_single_threaded;
    const io = io_inst.io();

    var idx: usize = 0;
    while (idx < warmup + iters) : (idx += 1) {
        try host.setBlock(block);
        const snap = try db.create_snapshot();
        const t0 = std.Io.Clock.awake.now(io);
        const receipt = try host.execute(info, tx);
        const dt: u64 = @intCast(@max(0, t0.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds()));
        out.* = .{
            .success = @intFromBool(receipt.success),
            .gas_used = receipt.gas_used,
            .da_footprint = host.usage.da_footprint,
            .sender_balance = word(try balanceOf(&db, tx.sender)),
            .sequencer_vault = word(try balanceOf(&db, op.system_contracts.SEQUENCER_FEE_VAULT)),
            .base_fee_vault = word(try balanceOf(&db, op.system_contracts.BASE_FEE_VAULT)),
            .l1_fee_vault = word(try balanceOf(&db, op.system_contracts.L1_FEE_VAULT)),
            .operator_fee_vault = word(try balanceOf(&db, op.system_contracts.OPERATOR_FEE_VAULT)),
            .slot0 = word(try db.get_storage(slot_address.bytes, 0)),
            .slot1 = word(try db.get_storage(slot_address.bytes, 1)),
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

/// Returns 0 on success, -1 for an unknown profile, -2 when execution failed.
export fn gopm_bench_tx(req: *const OpTxInput, out: *OpBenchOutcome) i32 {
    const result = switch (req.profile_id) {
        0 => runProfileBench(.portable, req, out),
        1 => runProfileBench(.optimized, req, out),
        2 => runProfileBench(.keccak_cached, req, out),
        3 => runProfileBench(.jit_aggressive, req, out),
        else => return -1,
    };
    result catch |err| {
        std.log.err("gopm_bench_tx failed: {s}", .{@errorName(err)});
        return -2;
    };
    return 0;
}

/// FastLZ compressed length used by the Fjord L1 data fee.
export fn gopm_flz_compress_len(data: ?[*]const u8, len: usize) u32 {
    const bytes: []const u8 = if (data) |ptr| ptr[0..len] else &.{};
    return evm.layer2.optimism.fast_lz.flzCompressLen(bytes);
}
