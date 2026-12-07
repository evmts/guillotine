//! Additive frame-transaction ABI. All pointers are borrowed for one synchronous call.
const std = @import("std");
const evm = @import("evm");
const runner = evm.tx_runner;

pub const Frame = extern struct {
    mode: u8,
    target: [20]u8,
    gas_limit: u64,
    data: ?[*]const u8,
    data_len: usize,
};
pub const Claim = runner.Eip8288Claim;
pub const Verifier = *const fn (?*anyopaque, [*]const Claim, usize, [*]const u8, usize) callconv(.c) bool;
pub const Transaction = extern struct {
    from: [20]u8,
    nonce_key: [24]u8,
    nonce: u64,
    gas_limit: u64,
    max_fee_per_gas: [32]u8,
    max_priority_fee_per_gas: [32]u8,
    frames: ?[*]const Frame,
    frames_len: usize,
    claims: ?[*]const Claim,
    claims_len: usize,
    proof: ?[*]const u8,
    proof_len: usize,
    verifier: ?Verifier,
    verifier_context: ?*anyopaque,
};

pub fn decode(tx: *const Transaction, frames: *[runner.MAX_FRAMES]runner.TxFrame) !runner.Transaction {
    if (tx.frames_len == 0 or tx.frames_len > frames.len) return error.InvalidFrameTransaction;
    const input = tx.frames orelse return error.NullFrames;
    for (input[0..tx.frames_len], frames[0..tx.frames_len]) |frame, *out| {
        out.* = .{
            .mode = std.enums.fromInt(runner.FrameMode, frame.mode) orelse return error.InvalidFrameMode,
            .target = .{ .bytes = frame.target },
            .gas_limit = frame.gas_limit,
            .data = try bytes(frame.data, frame.data_len),
        };
    }
    const claims = if (tx.claims_len == 0) &.{} else (tx.claims orelse return error.NullClaims)[0..tx.claims_len];
    return .{
        .tx_type = 6,
        .from = .{ .bytes = tx.from },
        .nonce_key = std.mem.readInt(u192, &tx.nonce_key, .big),
        .nonce = tx.nonce,
        .gas_limit = tx.gas_limit,
        .max_fee_per_gas = std.mem.readInt(u256, &tx.max_fee_per_gas, .big),
        .max_priority_fee_per_gas = std.mem.readInt(u256, &tx.max_priority_fee_per_gas, .big),
        .frames = frames[0..tx.frames_len],
        .eip8288_claims = claims,
        .eip8288_proof = try bytes(tx.proof, tx.proof_len),
    };
}

fn bytes(ptr: ?[*]const u8, len: usize) ![]const u8 {
    if (len == 0) return &.{};
    return (ptr orelse return error.NullData)[0..len];
}

pub fn verify(context: ?*anyopaque, claims: []const Claim, proof: []const u8) bool {
    const tx: *const Transaction = @ptrCast(@alignCast(context orelse return false));
    const callback = tx.verifier orelse return false;
    return callback(tx.verifier_context, claims.ptr, claims.len, proof.ptr, proof.len);
}

test "frame ABI rejects missing frames and invalid modes before execution" {
    var tx = std.mem.zeroes(Transaction);
    var frames: [runner.MAX_FRAMES]runner.TxFrame = undefined;
    try std.testing.expectError(error.InvalidFrameTransaction, decode(&tx, &frames));
    tx.frames_len = 1;
    try std.testing.expectError(error.NullFrames, decode(&tx, &frames));
    var frame = std.mem.zeroes(Frame);
    frame.mode = 3;
    tx.frames = @ptrCast(&frame);
    try std.testing.expectError(error.InvalidFrameMode, decode(&tx, &frames));
}
