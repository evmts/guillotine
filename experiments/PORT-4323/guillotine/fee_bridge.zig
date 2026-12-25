//! C ABI over Guillotine's own Base settlement code (`src/layer2/base/fees.zig`).
//! Contains no fee arithmetic: it only unpacks a fee state and calls `txCost` and `settle`.
const std = @import("std");
const layer2 = @import("layer2");
const fees = layer2.base.fees;

/// Mirrors `FeeState` in src/surface.rs.
pub const State = extern struct {
    base_fee: u64,
    l1_base_fee: u64,
    blob_base_fee: u64,
    operator_constant: u64,
    l1_base_fee_scalar: u32,
    blob_base_fee_scalar: u32,
    operator_scalar: u32,
};

pub const Split = extern struct {
    upfront: [32]u8,
    priority: [32]u8,
    base: [32]u8,
    l1: [32]u8,
    operator: [32]u8,
};

fn word(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

fn settle(state: State, envelope: []const u8, limit: u64, used: u64, max_fee: u64, tip: u64) !Split {
    var info = fees.L1BlockInfo.empty();
    info.l1_base_fee = state.l1_base_fee;
    info.l1_base_fee_scalar = state.l1_base_fee_scalar;
    info.l1_blob_base_fee = state.blob_base_fee;
    info.l1_blob_base_fee_scalar = state.blob_base_fee_scalar;
    info.operator_fee_scalar = state.operator_scalar;
    info.operator_fee_constant = state.operator_constant;
    const price = @min(@as(u256, max_fee), @as(u256, state.base_fee) + tip);
    const upfront = try info.txCost(envelope, limit, .DENIM);
    const paid = try fees.settle(&info, .DENIM, envelope, limit, used, state.base_fee, price);
    return .{
        .upfront = word(upfront),
        .priority = word(paid.sequencer_fee_vault),
        .base = word(paid.base_fee_vault),
        .l1 = word(paid.l1_fee_vault),
        .operator = word(paid.operator_fee_vault),
    };
}

/// Returns 0 on success, 1 when Guillotine rejects the state.
export fn gfee_settle(
    state: *const State,
    envelope: [*]const u8,
    envelope_len: usize,
    limit: u64,
    used: u64,
    max_fee: u64,
    tip: u64,
    out: *Split,
) c_int {
    out.* = settle(state.*, envelope[0..envelope_len], limit, used, max_fee, tip) catch return 1;
    return 0;
}
