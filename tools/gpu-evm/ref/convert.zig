//! Converts batches of the C ABI to Guillotine's types and Guillotine's results back.

const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const tx_runner = evm.tx_runner;
const Address = primitives.Address;

pub const Transaction = tx_runner.Transaction;

/// One transaction of a batch. `supported` is false when types.Transaction has no fields for what the kind
/// needs (blob hashes, authorizations).
pub const Item = struct {
    tx: Transaction,
    supported: bool,
};

/// What the executor found out about one transaction.
pub const Ending = struct {
    status: api.Status,
    gas_used: u64 = 0,
    gas_refund: u64 = 0,
    output: []const u8 = &.{},
    logs: @FieldType(tx_runner.TxResult, "logs") = &.{},
    created: ?[20]u8 = null,
};

pub fn items(arena: Allocator, batch: *const api.Batch) ![]Item {
    const source = api.slice(api.Transaction, batch.transactions, batch.count);
    const out = try arena.alloc(Item, source.len);
    for (out, source) |*item, *tx| {
        const kind = std.enums.fromInt(api.TransactionKind, tx.kind) orelse return error.UnknownTransactionKind;
        const capped = switch (kind) {
            .legacy, .access_list => false,
            .dynamic_fee, .blob, .set_code => true,
        };
        item.* = .{
            .supported = kind != .blob and kind != .set_code,
            .tx = .{
                .tx_type = @intCast(tx.kind),
                .from = .{ .bytes = tx.from },
                .to = if (tx.creates != 0) null else .{ .bytes = tx.to },
                .nonce = tx.nonce,
                .gas_limit = tx.gas_limit,
                .gas_price = if (capped) 0 else api.int(tx.max_fee),
                .max_fee_per_gas = if (capped) api.int(tx.max_fee) else null,
                .max_priority_fee_per_gas = if (capped) api.int(tx.priority_fee) else 0,
                .value = api.int(tx.value),
                .input = tx.data.get(),
                .access_list = try accessList(arena, tx),
            },
        };
    }
    return out;
}

fn accessList(arena: Allocator, tx: *const api.Transaction) ![]const tx_runner.AccessListEntry {
    const source = api.slice(api.Access, tx.accesses, tx.access_count);
    if (source.len == 0) return &.{};
    const out = try arena.alloc(tx_runner.AccessListEntry, source.len);
    for (out, source) |*entry, access| {
        const words = api.slice(api.Word, access.keys, access.key_count);
        const keys = try arena.alloc(u256, words.len);
        for (keys, words) |*key, value| key.* = api.int(value);
        entry.* = .{ .address = .{ .bytes = access.address }, .storage_keys = keys };
    }
    return out;
}

/// The block as Guillotine sees it. The hashes are copied into `arena`.
pub fn blockInfo(arena: Allocator, block: *const api.Block) !evm.BlockInfo {
    const BaseFee = @FieldType(evm.BlockInfo, "base_fee");
    const base_fee = std.math.cast(BaseFee, api.int(block.base_fee)) orelse return error.BaseFeeTooLarge;
    const blob_fee = std.math.cast(BaseFee, api.int(block.blob_base_fee)) orelse return error.BaseFeeTooLarge;
    var info = evm.BlockInfo{
        .chain_id = block.chain_id,
        .number = block.number,
        .timestamp = block.timestamp,
        .difficulty = 0,
        .gas_limit = block.gas_limit,
        .coinbase = .{ .bytes = block.coinbase },
        .base_fee = base_fee,
        .prev_randao = undefined,
        .blob_base_fee = blob_fee,
        .block_hashes = try arena.dupe([32]u8, api.slice([32]u8, block.hashes, block.hash_count)),
    };
    std.mem.writeInt(u256, &info.prev_randao, api.int(block.prevrandao), .big);
    return info;
}

/// The transaction-independent part of the transaction context.
pub fn blockContext(info: *const evm.BlockInfo) evm.TransactionContext {
    return .{
        .gas_limit = info.gas_limit,
        .coinbase = info.coinbase,
        .chain_id = info.chain_id,
        .blob_base_fee = info.blob_base_fee,
    };
}

/// The status of a transaction that validation refuses. Null for errors of the host, which are no property of
/// the transaction.
pub fn rejection(err: tx_runner.TxError) ?api.Status {
    return switch (err) {
        error.GasLimitExceedsCap => .bad_gas_cap,
        error.InitcodeTooLarge => .bad_initcode,
        error.GasLimitExceedsBlock => .bad_block_gas,
        error.MaxFeeBelowBaseFee => .bad_fee,
        error.PriorityFeeExceedsMaxFee => .bad_tip,
        error.GasBelowIntrinsic => .bad_intrinsic,
        error.SenderHasCode => .bad_sender,
        error.NonceMismatch => .bad_nonce,
        error.NonceOverflow => .bad_nonce_max,
        error.InsufficientBalance => .bad_balance,
        error.InvalidTransactionType,
        error.AccessListNotAllowed,
        error.InvalidBlobTransaction,
        error.InvalidAuthorizationTransaction,
        error.InvalidFrameTransaction,
        error.MaxFeePerBlobGasBelowBlobBaseFee,
        => .bad_type,
        else => null,
    };
}

/// The status of a message that ended without success. Guillotine charges gas for whole basic blocks, so its
/// out-of-gas and stack reasons can differ from an interpreter that charges every instruction. Only the
/// reasons that do not depend on this are passed on.
pub fn failure(result: anytype) api.Status {
    if (result.reverted) return .revert;
    return switch (result.halt_reason) {
        .bad_jump_destination => .invalid_jump,
        .invalid_instruction, .undefined_instruction => .invalid_opcode,
        else => .halt,
    };
}

/// Receipts of the C ABI. Slices of the endings are referenced, not copied.
pub fn receipts(arena: Allocator, endings: []const Ending) ![]api.Receipt {
    const out = try arena.alloc(api.Receipt, endings.len);
    for (out, endings) |*receipt, *ending| {
        const logs = try arena.alloc(api.Log, ending.logs.len);
        for (logs, ending.logs) |*log, source| {
            log.* = .{
                .topics = @splat(@splat(0)),
                .data = .from(source.data),
                .address = source.address.bytes,
                .topic_count = @intCast(source.topics.len),
            };
            if (source.topics.len > log.topics.len) return error.TooManyTopics;
            for (log.topics[0..source.topics.len], source.topics) |*topic, value| topic.* = api.word(value);
        }
        receipt.* = .{
            .gas_used = ending.gas_used,
            .gas_refund = ending.gas_refund,
            .output = .from(ending.output),
            .logs = logs.ptr,
            .log_count = logs.len,
            .status = @backingInt(ending.status),
            .has_created = @intFromBool(ending.created != null),
            .created = ending.created orelse @splat(0),
        };
    }
    return out;
}

/// Sum of the gas used.
pub fn totalGas(endings: []const Ending) u64 {
    var total: u64 = 0;
    for (endings) |ending| total += ending.gas_used;
    return total;
}

pub const zero_address: Address = .{ .bytes = @splat(0) };
