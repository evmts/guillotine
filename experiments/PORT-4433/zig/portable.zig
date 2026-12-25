//! Root of `guillotine.wasm`: the engine's own C ABI plus the calls whose C structs hold
//! pointers, re-expressed for a 32-bit linear memory.
//!
//! The TypeScript SDK encodes its records in the 64-bit layout of `guillotine.h`. Here a
//! pointer field of such a record holds a linear-memory offset in a u64. Results come back
//! as one flat little-endian reply, so the host reads linear memory once per call:
//!
//!   call reply:  u8 success, u8 has_created, [20]created, u64 gas_left,
//!                bytes output, bytes error,
//!                u32 n, n * log, u32 n, n * [40] selfdestruct, u32 n, n * [20] address,
//!                u32 n, n * [52] storage access, bytes trace
//!   block reply: u64 gas_used, u32 threads, u64 executions, u64 reexecutions,
//!                u64 validations, u32 n, n * { u8 success, u8 has_created, [20]created,
//!                u64 gas_used, u64 gas_left, bytes output, u32 n, n * log }
//!   log:         [20] address, u32 n, n * [32] topic, bytes data
//!   bytes:       u32 length, length bytes
const std = @import("std");
const api = @import("c_api");

const gpa = std.heap.c_allocator;

comptime {
    _ = api;
}

extern fn guillotine_call(?*api.EvmHandle, ?*const api.CallParams) ?*api.EvmResult;
extern fn guillotine_simulate(?*api.EvmHandle, ?*const api.CallParams) ?*api.EvmResult;
extern fn guillotine_execute_tx(?*api.EvmHandle, ?*const api.TxParamsFFI) ?*api.EvmResult;
extern fn guillotine_execute_chain_tx(?*api.EvmHandle, ?*const api.TxParamsFFI, ?*const ChainMeta) ?*api.EvmResult;
extern fn guillotine_free_result(?*api.EvmResult) void;
extern fn guillotine_execute_block_parallel(?*api.EvmHandle, ?[*]const BlockTx, usize, u32) ?*BlockResult;
extern fn guillotine_free_block_result(?*BlockResult) void;
extern fn guillotine_chain_info(u64, ?*ChainInfo) bool;
extern fn guillotine_chain_info_at(usize, ?*ChainInfo) bool;

// Structs of guillotine.h that `evm_c_api.zig` keeps private to its helper files. Zig checks
// only the names, not the layout, so test/parity.test.mjs compares the results through the SDK.
const ChainMeta = extern struct {
    tx_envelope: ?[*]const u8,
    tx_envelope_len: usize,
    is_deposit: bool,
    is_system_transaction: bool,
    has_l1_context: bool,
    source_hash: [32]u8,
    mint: [32]u8,
    l1_base_fee: [32]u8,
    l1_blob_base_fee: [32]u8,
    l1_fee_overhead: [32]u8,
    l1_base_fee_scalar: u32,
    l1_blob_base_fee_scalar: u32,
    operator_fee_scalar: u32,
    operator_fee_constant: u64,
    da_footprint_gas_scalar: u16,
    l1_block_number: u64,
    deposit_eth_mint: [32]u8,
    deposit_eth_value: [32]u8,
};
const BlockTx = extern struct {
    params: api.TxParamsFFI,
    access_list: ?*const anyopaque = null,
    access_list_len: usize = 0,
    blob_hashes: ?*const anyopaque = null,
    blob_hashes_len: usize = 0,
    max_fee_per_blob_gas: ?*const anyopaque = null,
    authorizations: ?*const anyopaque = null,
    authorizations_len: usize = 0,
};
const BlockTxResult = extern struct {
    success: bool,
    gas_used: u64,
    gas_left: u64,
    output: [*]const u8,
    output_len: usize,
    logs: [*]const api.LogEntry,
    logs_len: usize,
    created_address: [20]u8,
    has_created_address: bool,
};
const BlockResult = extern struct {
    results: [*]const BlockTxResult,
    results_len: usize,
    gas_used: u64,
    threads: u32,
    executions: u64,
    reexecutions: u64,
    validations: u64,
};
const ChainInfo = extern struct {
    chain_id: u64,
    name: [32]u8,
    name_len: usize,
    max_bytecode_size: u32,
    max_initcode_size: u32,
    block_gas_limit: u64,
    base_fee_collector: [20]u8,
    family: u8,
    base_fee_sink: u8,
    gas_accounting_model: u8,
    default_hardfork: u8,
    is_supported: bool,
};

export fn portable_alloc(len: usize) ?[*]align(16) u8 {
    const bytes = gpa.alignedAlloc(u8, .@"16", @max(len, 1)) catch return null;
    return bytes.ptr;
}

export fn portable_free(ptr: ?[*]align(16) u8, len: usize) void {
    if (ptr) |p| gpa.free(p[0..@max(len, 1)]);
}

/// Length-prefixed reply in memory owned by this module, valid until the next call.
var reply: std.ArrayList(u8) = .empty;

const Writer = struct {
    fn raw(bytes: []const u8) !void {
        try reply.appendSlice(gpa, bytes);
    }
    fn int(comptime T: type, value: T) !void {
        var le: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &le, value, .little);
        try raw(&le);
    }
    fn count(len: usize) !void {
        try int(u32, @intCast(len));
    }
    fn blob(bytes: []const u8) !void {
        try count(bytes.len);
        try raw(bytes);
    }
    fn logs(entries: []const api.LogEntry) !void {
        try count(entries.len);
        for (entries) |entry| {
            try raw(&entry.address);
            try count(entry.topics_len);
            try raw(std.mem.sliceAsBytes(entry.topics[0..entry.topics_len]));
            try blob(entry.data[0..entry.data_len]);
        }
    }
};

/// Start a reply with room for its own u32 length.
fn begin() !void {
    reply.clearRetainingCapacity();
    try Writer.int(u32, 0);
}

fn finish() [*]const u8 {
    std.mem.writeInt(u32, reply.items[0..4], @intCast(reply.items.len - 4), .little);
    return reply.items.ptr;
}

fn callReply(result: *const api.EvmResult) ![*]const u8 {
    try begin();
    try Writer.int(u8, @intFromBool(result.success));
    try Writer.int(u8, @intFromBool(result.has_created_address));
    try Writer.raw(&result.created_address);
    try Writer.int(u64, result.gas_left);
    try Writer.blob(result.output[0..result.output_len]);
    try Writer.blob(std.mem.span(result.error_message));
    try Writer.logs(result.logs[0..result.logs_len]);
    try Writer.count(result.selfdestructs_len);
    try Writer.raw(std.mem.sliceAsBytes(result.selfdestructs[0..result.selfdestructs_len]));
    try Writer.count(result.accessed_addresses_len);
    try Writer.raw(std.mem.sliceAsBytes(result.accessed_addresses[0..result.accessed_addresses_len]));
    try Writer.count(result.accessed_storage_len);
    try Writer.raw(std.mem.sliceAsBytes(result.accessed_storage[0..result.accessed_storage_len]));
    try Writer.blob(result.trace_json[0..result.trace_json_len]);
    return finish();
}

/// Null means the engine reported an error (`guillotine_get_last_error`). A reply that does
/// not fit in memory traps: the call already committed, so it must not look like a failure.
fn takeCall(result: ?*api.EvmResult) ?[*]const u8 {
    const value = result orelse return null;
    defer guillotine_free_result(value);
    return callReply(value) catch @panic("out of memory while copying an execution result");
}

fn offset(comptime T: type, value: u64) ?T {
    return if (value == 0) null else @ptrFromInt(@as(usize, @intCast(value)));
}

fn field(comptime T: type, record: [*]const u8, at: usize) T {
    return std.mem.readInt(T, record[at..][0..@sizeOf(T)], .little);
}

/// `CallParams`, 136 bytes.
export fn portable_call(handle: ?*api.EvmHandle, record: [*]const u8, simulate: bool) ?[*]const u8 {
    const params: api.CallParams = .{
        .caller = record[0..20].*,
        .to = record[20..40].*,
        .value = record[40..72].*,
        .input = offset([*]const u8, field(u64, record, 72)),
        .input_len = @intCast(field(u64, record, 80)),
        .gas = field(u64, record, 88),
        .call_type = record[96],
        .salt = record[97..129].*,
    };
    return takeCall(if (simulate) guillotine_simulate(handle, &params) else guillotine_call(handle, &params));
}

fn txParams(record: [*]const u8) api.TxParamsFFI {
    return .{
        .tx_type = record[0],
        .from = record[1..21].*,
        .to = record[21..41].*,
        .has_to = record[41] != 0,
        .nonce = field(u64, record, 48),
        .has_nonce = record[56] != 0,
        .gas_limit = field(u64, record, 64),
        .value = record[72..104].*,
        .gas_price = record[104..136].*,
        .max_fee_per_gas = record[136..168].*,
        .has_max_fee = record[168] != 0,
        .max_priority_fee_per_gas = record[169..201].*,
        .input = offset([*]const u8, field(u64, record, 208)),
        .input_len = @intCast(field(u64, record, 216)),
        .disable_balance_check = record[224] != 0,
    };
}

/// `TxParamsFFI`, 232 bytes, and an optional `ChainTxMeta`, 280 bytes.
export fn portable_execute_tx(handle: ?*api.EvmHandle, record: [*]const u8, extra: ?[*]const u8) ?[*]const u8 {
    const params = txParams(record);
    const m = extra orelse return takeCall(guillotine_execute_tx(handle, &params));
    const meta: ChainMeta = .{
        .tx_envelope = offset([*]const u8, field(u64, m, 0)),
        .tx_envelope_len = @intCast(field(u64, m, 8)),
        .is_deposit = m[16] != 0,
        .is_system_transaction = m[17] != 0,
        .has_l1_context = m[18] != 0,
        .source_hash = m[19..51].*,
        .mint = m[51..83].*,
        .l1_base_fee = m[83..115].*,
        .l1_blob_base_fee = m[115..147].*,
        .l1_fee_overhead = m[147..179].*,
        .l1_base_fee_scalar = field(u32, m, 180),
        .l1_blob_base_fee_scalar = field(u32, m, 184),
        .operator_fee_scalar = field(u32, m, 188),
        .operator_fee_constant = field(u64, m, 192),
        .da_footprint_gas_scalar = field(u16, m, 200),
        .l1_block_number = field(u64, m, 208),
        .deposit_eth_mint = m[216..248].*,
        .deposit_eth_value = m[248..280].*,
    };
    return takeCall(guillotine_execute_chain_tx(handle, &params, &meta));
}

/// `count` records of `GuillotineBlockTx`, 288 bytes each, without list fields.
/// This build has no threads, so the block runs on one worker.
export fn portable_execute_block(handle: ?*api.EvmHandle, records: [*]const u8, count: usize) ?[*]const u8 {
    const txs = gpa.alloc(BlockTx, count) catch @panic("out of memory before a block started");
    defer gpa.free(txs);
    for (txs, 0..) |*tx, i| tx.* = .{ .params = txParams(records + i * 288) };
    const result = guillotine_execute_block_parallel(handle, if (count == 0) null else txs.ptr, count, 1) orelse return null;
    defer guillotine_free_block_result(result);
    return blockReply(result) catch @panic("out of memory while copying a block result");
}

fn blockReply(result: *const BlockResult) ![*]const u8 {
    try begin();
    try Writer.int(u64, result.gas_used);
    try Writer.int(u32, result.threads);
    try Writer.int(u64, result.executions);
    try Writer.int(u64, result.reexecutions);
    try Writer.int(u64, result.validations);
    try Writer.count(result.results_len);
    for (result.results[0..result.results_len]) |tx| {
        try Writer.int(u8, @intFromBool(tx.success));
        try Writer.int(u8, @intFromBool(tx.has_created_address));
        try Writer.raw(&tx.created_address);
        try Writer.int(u64, tx.gas_used);
        try Writer.int(u64, tx.gas_left);
        try Writer.blob(tx.output[0..tx.output_len]);
        try Writer.logs(tx.logs[0..tx.logs_len]);
    }
    return finish();
}

/// `GuillotineChainInfo` in its 96-byte 64-bit layout.
fn writeChainInfo(info: *const ChainInfo, out: *[96]u8) void {
    @memset(out, 0);
    std.mem.writeInt(u64, out[0..8], info.chain_id, .little);
    out[8..40].* = info.name;
    std.mem.writeInt(u64, out[40..48], info.name_len, .little);
    std.mem.writeInt(u32, out[48..52], info.max_bytecode_size, .little);
    std.mem.writeInt(u32, out[52..56], info.max_initcode_size, .little);
    std.mem.writeInt(u64, out[56..64], info.block_gas_limit, .little);
    out[64..84].* = info.base_fee_collector;
    out[84] = info.family;
    out[85] = info.base_fee_sink;
    out[86] = info.gas_accounting_model;
    out[87] = info.default_hardfork;
    out[88] = @intFromBool(info.is_supported);
}

export fn portable_chain_info(chain_id: u64, out: *[96]u8) bool {
    var info: ChainInfo = undefined;
    if (!guillotine_chain_info(chain_id, &info)) return false;
    writeChainInfo(&info, out);
    return true;
}

export fn portable_chain_info_at(index: usize, out: *[96]u8) bool {
    var info: ChainInfo = undefined;
    if (!guillotine_chain_info_at(index, &info)) return false;
    writeChainInfo(&info, out);
    return true;
}
