//! C-ABI bridge exposing Guillotine's real `src/layer2/` OP Stack & Base engine
//! (`optimism/fast_lz.zig`, `optimism/l1_block_info.zig`, `optimism/eip1559.zig`,
//! `base/fees.zig`, `executor.zig`, `evm_host.zig`) for head-to-head in-process
//! benchmarking and 0-tolerance wei/gas/output parity verification vs `op-revm`.
const std = @import("std");
const evm = @import("evm");
const voltaire = @import("voltaire");
const evm_host = @import("layer2_host");

pub const std_options: std.Options = .{ .log_level = .err };

const allocator = std.heap.smp_allocator;
const Address = voltaire.Address;
const layer2 = evm.layer2;
const optimism = layer2.optimism;
const constants = optimism.constants;
const fast_lz = optimism.fast_lz;
const l1_block_info = optimism.l1_block_info;
const eip1559 = optimism.eip1559;
const executor = layer2.executor;
const deposits = optimism.deposit;
const OpSpecId = layer2.OpSpecId;
const Host = evm_host.Host;

fn readU256BE(bytes: [32]u8) u256 {
    return std.mem.readInt(u256, &bytes, .big);
}

fn writeU256BE(val: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, val, .big);
    return out;
}

fn parseSpec(spec_id: u8) ?OpSpecId {
    return switch (spec_id) {
        0 => .FJORD,
        1 => .GRANITE,
        2 => .HOLOCENE,
        3 => .ISTHMUS,
        4 => .JOVIAN,
        else => null,
    };
}

/// Fjord FastLZ compressed byte length (`optimism/fast_lz.zig`).
export fn gl2_flz_compress_len(ptr: ?[*]const u8, len: usize) u32 {
    const slice = if (len > 0) ptr.?[0..len] else &[_]u8{};
    return fast_lz.flzCompressLen(slice);
}

/// Fjord/Isthmus L1 DA fee + Base operator fee (`optimism/l1_block_info.zig`).
export fn gl2_calc_fees(
    spec_id: u8,
    l1_base_fee: u64,
    l1_base_fee_scalar: u64,
    l1_blob_base_fee: u64,
    l1_blob_base_fee_scalar: u64,
    op_scalar: u64,
    op_constant: u64,
    env_ptr: ?[*]const u8,
    env_len: usize,
    gas_limit: u64,
    out_l1_fee_be: *[32]u8,
    out_op_fee_be: *[32]u8,
) i32 {
    const spec = parseSpec(spec_id) orelse return -1;
    var info = l1_block_info.L1BlockInfo.empty();
    info.l1_base_fee = l1_base_fee;
    info.l1_base_fee_scalar = l1_base_fee_scalar;
    info.l1_blob_base_fee = l1_blob_base_fee;
    info.l1_blob_base_fee_scalar = l1_blob_base_fee_scalar;
    info.operator_fee_scalar = op_scalar;
    info.operator_fee_constant = op_constant;
    const env_slice = if (env_len > 0) env_ptr.?[0..env_len] else &[_]u8{};
    const l1_fee = info.calculateTxL1Cost(env_slice, spec);
    const op_fee = info.operatorFee(env_slice, gas_limit, spec) catch return -2;
    out_l1_fee_be.* = writeU256BE(l1_fee);
    out_op_fee_be.* = writeU256BE(op_fee);
    return 0;
}

/// Holocene/Jovian EIP-1559 nextBaseFee microbenchmark (`optimism/eip1559.zig`).
export fn gl2_eip1559_next_base_fee(
    parent_gas_used: u64,
    parent_gas_limit: u64,
    parent_base_fee: u64,
    denom: u32,
    elasticity: u32,
) u64 {
    var extra_buf: [eip1559.JOVIAN_EXTRA_DATA_LEN]u8 = undefined;
    const extra = eip1559.encodeExtraData(&extra_buf, .{ .denominator = denom, .elasticity = elasticity, .min_base_fee = null });
    const res = eip1559.nextBaseFee(
        .{ .elasticity = 6, .denominator = 50, .denominator_canyon = 250 },
        .ISTHMUS,
        .ISTHMUS,
        .{
            .gas_used = parent_gas_used,
            .gas_limit = parent_gas_limit,
            .base_fee = parent_base_fee,
            .extra_data = extra,
        },
    ) catch return 0;
    return @intCast(res);
}

pub const L2StorageSlot = extern struct {
    slot: [32]u8,
    value: [32]u8,
};

pub const L2Account = extern struct {
    address: [20]u8,
    balance: [32]u8,
    nonce: u64,
    code_ptr: ?[*]const u8,
    code_len: usize,
    slots_ptr: ?[*]const L2StorageSlot,
    slots_len: usize,
};

pub const L2OpBlock = extern struct {
    spec_id: u8,
    chain_id: u64,
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    base_fee: u64,
    coinbase: [20]u8,
    l1_base_fee: u64,
    l1_base_fee_scalar: u64,
    l1_blob_base_fee: u64,
    l1_blob_base_fee_scalar: u64,
    operator_fee_scalar: u64,
    operator_fee_constant: u64,
};

pub const L2OpTx = extern struct {
    is_deposit: u8,
    is_system_tx: u8,
    source_hash: [32]u8,
    mint: [32]u8,
    has_mint: u8,
    sender: [20]u8,
    to: [20]u8,
    has_to: u8,
    nonce: u64,
    gas_limit: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    value: [32]u8,
    input_ptr: ?[*]const u8,
    input_len: usize,
    envelope_ptr: ?[*]const u8,
    envelope_len: usize,
};

pub const L2OpOutcome = extern struct {
    success: u8,
    gas_used: u64,
    caller_balance_after: [32]u8,
    coinbase_balance_after: [32]u8,
    l1_vault_balance_after: [32]u8,
    base_vault_balance_after: [32]u8,
    operator_vault_balance_after: [32]u8,
    target_slot0_after: [32]u8,
};

const OwnedSlot = struct { slot: u256, value: u256 };
const OwnedAcc = struct {
    address: [20]u8,
    balance: u256,
    nonce: u64,
    code: []const u8,
    slots: []const OwnedSlot,
};

const OpHandle = struct {
    spec: OpSpecId,
    block: evm_host.Block,
    coinbase: Address,
    info: l1_block_info.L1BlockInfo,
    tx: executor.Transaction,
    tx_input: []const u8,
    tx_envelope: []const u8,
    accounts: []OwnedAcc,
    db: *evm.Database,
    host: *Host,

    fn seed(self: *OpHandle) !void {
        self.host.deinit();
        self.db.deinit();
        self.db.* = evm.Database.init(allocator);
        const zero: [32]u8 = @splat(0);
        for (self.accounts) |acc| {
            const code_hash = if (acc.code.len > 0) try self.db.set_code(acc.code) else zero;
            try self.db.set_account(acc.address, .{
                .balance = acc.balance,
                .nonce = acc.nonce,
                .code_hash = code_hash,
                .storage_root = zero,
            });
            for (acc.slots) |kv| {
                try self.db.set_storage(acc.address, kv.slot, kv.value);
            }
        }
        self.host.* = Host.init(allocator, self.db, self.block);
    }

    fn deinit(self: *OpHandle) void {
        self.host.deinit();
        allocator.destroy(self.host);
        self.db.deinit();
        allocator.destroy(self.db);
        if (self.tx_input.len > 0) allocator.free(self.tx_input);
        if (self.tx_envelope.len > 0) allocator.free(self.tx_envelope);
        for (self.accounts) |a| {
            if (a.code.len > 0) allocator.free(a.code);
            if (a.slots.len > 0) allocator.free(a.slots);
        }
        allocator.free(self.accounts);
        allocator.destroy(self);
    }
};

export fn gl2_prepare_op(
    blk: *const L2OpBlock,
    accs_ptr: ?[*]const L2Account,
    accs_len: usize,
    raw_tx: *const L2OpTx,
) ?*OpHandle {
    const spec = parseSpec(blk.spec_id) orelse return null;
    const accounts = allocator.alloc(OwnedAcc, accs_len) catch return null;
    var built: usize = 0;
    errdefer {
        for (accounts[0..built]) |a| {
            if (a.code.len > 0) allocator.free(a.code);
            if (a.slots.len > 0) allocator.free(a.slots);
        }
        allocator.free(accounts);
    }
    if (accs_len > 0) {
        for (accs_ptr.?[0..accs_len], 0..) |a, i| {
            const code = if (a.code_len > 0) allocator.dupe(u8, a.code_ptr.?[0..a.code_len]) catch return null else &[_]u8{};
            const slots = allocator.alloc(OwnedSlot, a.slots_len) catch return null;
            if (a.slots_len > 0) {
                for (a.slots_ptr.?[0..a.slots_len], 0..) |kv, j| {
                    slots[j] = .{ .slot = readU256BE(kv.slot), .value = readU256BE(kv.value) };
                }
            }
            accounts[i] = .{
                .address = a.address,
                .balance = readU256BE(a.balance),
                .nonce = a.nonce,
                .code = code,
                .slots = slots,
            };
            built += 1;
        }
    }

    const tx_input = if (raw_tx.input_len > 0) allocator.dupe(u8, raw_tx.input_ptr.?[0..raw_tx.input_len]) catch return null else &[_]u8{};
    const tx_envelope = if (raw_tx.envelope_len > 0) allocator.dupe(u8, raw_tx.envelope_ptr.?[0..raw_tx.envelope_len]) catch return null else &[_]u8{};

    var info = l1_block_info.L1BlockInfo.empty();
    info.l1_base_fee = blk.l1_base_fee;
    info.l1_base_fee_scalar = blk.l1_base_fee_scalar;
    info.l1_blob_base_fee = blk.l1_blob_base_fee;
    info.l1_blob_base_fee_scalar = blk.l1_blob_base_fee_scalar;
    info.operator_fee_scalar = blk.operator_fee_scalar;
    info.operator_fee_constant = blk.operator_fee_constant;

    const coinbase = Address{ .bytes = blk.coinbase };
    const host_block = evm_host.Block{
        .chain_id = blk.chain_id,
        .number = blk.number,
        .timestamp = blk.timestamp,
        .gas_limit = blk.gas_limit,
        .coinbase = coinbase,
        .base_fee = blk.base_fee,
    };

    const dep_parts: ?optimism.transaction.DepositTransactionParts = if (raw_tx.is_deposit != 0) .{
        .source_hash = raw_tx.source_hash,
        .mint = if (raw_tx.has_mint != 0) @intCast(readU256BE(raw_tx.mint)) else null,
        .is_system_transaction = raw_tx.is_system_tx != 0,
    } else null;

    const tx = executor.Transaction{
        .sender = Address{ .bytes = raw_tx.sender },
        .envelope = tx_envelope,
        .gas_limit = raw_tx.gas_limit,
        .fee = if (raw_tx.is_deposit != 0)
            .{ .legacy = 0 }
        else
            .{ .dynamic = .{
                .max_fee_per_gas = raw_tx.max_fee_per_gas,
                .max_priority_fee_per_gas = raw_tx.max_priority_fee_per_gas,
            } },
        .base_fee = blk.base_fee,
        .value = readU256BE(raw_tx.value),
        .nonce = raw_tx.nonce,
        .to = if (raw_tx.has_to != 0) Address{ .bytes = raw_tx.to } else null,
        .input = tx_input,
        .is_call = raw_tx.has_to != 0,
        .deposit = dep_parts,
    };

    const db = allocator.create(evm.Database) catch return null;
    db.* = evm.Database.init(allocator);
    const host = allocator.create(Host) catch return null;
    host.* = Host.init(allocator, db, host_block);

    const h = allocator.create(OpHandle) catch return null;
    h.* = .{
        .spec = spec,
        .block = host_block,
        .coinbase = coinbase,
        .info = info,
        .tx = tx,
        .tx_input = tx_input,
        .tx_envelope = tx_envelope,
        .accounts = accounts,
        .db = db,
        .host = host,
    };
    return h;
}

export fn gl2_reset_op(h: *OpHandle) i32 {
    h.seed() catch return -1;
    return 0;
}

export fn gl2_exec_op(h: *OpHandle, out: *L2OpOutcome) i32 {
    const res = executor.execute(h.host, h.info, h.spec, h.tx, h.coinbase) catch return -1;
    out.success = if (res.outcome == .success) 1 else 0;
    out.gas_used = res.gas_used;
    const caller_bal = h.db.get_balance(h.tx.sender.bytes) catch 0;
    const cb_bal = h.db.get_balance(h.coinbase.bytes) catch 0;
    const l1_bal = h.db.get_balance(constants.L1_FEE_VAULT_ADDRESS.bytes) catch 0;
    const base_bal = h.db.get_balance(constants.BASE_FEE_VAULT_ADDRESS.bytes) catch 0;
    const op_bal = h.db.get_balance(constants.OPERATOR_FEE_VAULT_ADDRESS.bytes) catch 0;
    const slot0 = if (h.tx.to) |to_addr| (h.db.get_storage(to_addr.bytes, 0) catch 0) else 0;
    out.caller_balance_after = writeU256BE(caller_bal);
    out.coinbase_balance_after = writeU256BE(cb_bal);
    out.l1_vault_balance_after = writeU256BE(l1_bal);
    out.base_vault_balance_after = writeU256BE(base_bal);
    out.operator_vault_balance_after = writeU256BE(op_bal);
    out.target_slot0_after = writeU256BE(slot0);
    return 0;
}

export fn gl2_destroy_op(h: ?*OpHandle) void {
    const ptr = h orelse return;
    ptr.deinit();
}
