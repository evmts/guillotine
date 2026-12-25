/// Synchronization logic for MinimalEvm execution with Frame operations
/// Handles execution of MinimalEvm steps to match Frame's synthetic opcodes
const std = @import("std");
const MinimalEvm = @import("minimal_evm.zig").MinimalEvm;
const UnifiedOpcode = @import("../opcodes/opcode.zig").UnifiedOpcode;
const repeat_synthetic = @import("../instructions/handlers_repeat_synthetic.zig");

/// True when `opcode` covers a runtime-encoded number of bytecode instructions
/// stored in `cursor[1].push_inline.value`.
pub fn isVariableLength(comptime opcode: UnifiedOpcode) bool {
    return switch (opcode) {
        .DUP_ADD_REPEAT,
        .DUP_MUL_REPEAT,
        .DUP_SUB_REPEAT,
        .DUP_AND_REPEAT,
        .DUP_OR_REPEAT,
        .DUP_XOR_REPEAT,
        .DUP_SWAP1_SUB_REPEAT,
        => true,
        else => false,
    };
}

/// Fixed instruction count for a handler. Repeated fusions require cursor metadata.
pub fn instructionsCovered(comptime opcode: UnifiedOpcode) u8 {
    if (comptime isVariableLength(opcode)) @compileError("use instructionsCoveredAt for repeated fusions");
    if (opcode.isSynthetic()) {
        // Wide PUSH + op fusions cover the same instructions as their inline forms.
        if (opcode.toSynthetic().wideLimbCount() != null) {
            return switch (opcode) {
                .PUSH_ADD_DUP1_LIMBS2, .PUSH_ADD_DUP1_LIMBS3, .PUSH_ADD_DUP1_LIMBS4 => 3,
                else => 2,
            };
        }
    }
    return switch (opcode) {
        .PUSH_ADD_INLINE, .PUSH_SUB_INLINE, .PUSH_MUL_INLINE, .PUSH_DIV_INLINE => 2,
        .PUSH_AND_INLINE, .PUSH_OR_INLINE, .PUSH_XOR_INLINE, .AND_MASK160 => 2,
        .PUSH_SHL_INLINE, .PUSH_SHR_INLINE, .PUSH_SAR_INLINE => 2,
        .PUSH_MLOAD_INLINE, .PUSH_MSTORE_INLINE, .PUSH_MSTORE8_INLINE => 2,
        .DUP2_MSTORE, .ADD_MSTORE, .DUP_ADD, .DUP_AND, .PUSH_DUP2_INLINE, .PUSH_DUP1_INLINE => 2,
        .SWAP1_POP, .SWAP2_POP, .SWAP2_SWAP1, .POP2, .PUSH_PUSH_INLINE, .ISZERO_ISZERO => 2,
        // PUSH offset, then the MLOAD, MSTORE or MSTORE8 that halts on it.
        .PUSH_MEMORY_OUT_OF_BOUNDS => 2,
        .JUMP_TO_STATIC_LOCATION, .JUMPI_TO_STATIC_LOCATION => 2,
        .ISZERO_JUMPI, .EQ_JUMPI, .LT_JUMPI, .GT_JUMPI, .PUSH_ADD_DUP1_INLINE => 3,
        .PUSH_SWAP1_SUB_INLINE, .PUSH_SWAP1_DIV_INLINE, .PUSH_SWAP1_MOD_INLINE => 3,
        .POP3, .CONST_FOLD3_INLINE, .CONST_FOLD3_WIDE => 3,
        .DUP1_ISZERO_JUMPI, .DUPN_ISZERO_JUMPI, .NOT_EQ_JUMPI, .LT_ISZERO_JUMPI, .GT_ISZERO_JUMPI => 4,
        .DUP1_PUSH_EQ_JUMPI, .CONST_FOLD5_WIDE => 5,
        .COUNTDOWN_JUMPI, .CONST_FOLD5_AND_MASK160 => 6,
        // Block entry and the invalid-jump trap are not bytecode instructions.
        .BLOCK_BEGIN, .INVALID_JUMP_TARGET => 0,
        else => if (@backingInt(opcode) <= 0xFF)
            1
        else
            @compileError("minimal_evm_sync: unmapped synthetic opcode " ++ @tagName(opcode)),
    };
}

/// Runtime instruction count covered by `opcode` at `cursor`.
pub fn instructionsCoveredAt(comptime opcode: UnifiedOpcode, cursor: anytype) u32 {
    if (comptime isVariableLength(opcode)) {
        const per_iter: u64 = if (opcode == .DUP_SWAP1_SUB_REPEAT) 3 else 2;
        return @intCast(repeat_synthetic.unpackCount(cursor[1].push_inline.value) * per_iter);
    }
    return comptime instructionsCovered(opcode);
}

/// Advance the sidecar by the bytecode instructions the Frame handler for `opcode` is
/// about to execute.
///
/// A step error halts the sidecar: the error is handed to the tracer
/// (`recordSidecarStepError`) and no later step runs. That alone is not a divergence,
/// because Frame may halt on the same instruction. The tracer compares the two at
/// frame exit (`Tracer.onInterpretExit`), and a Frame that executes another
/// instruction past a halted sidecar is reported here (`reportSidecarOverrun`).
pub fn executeMinimalEvmForOpcode(tracer: anytype, evm: *MinimalEvm, comptime opcode: UnifiedOpcode, cursor: anytype) void {
    const steps: u32 = instructionsCoveredAt(opcode, cursor);
    if (steps == 0) return;
    if (tracer.sidecar_error != null) {
        tracer.reportSidecarOverrun(@tagName(opcode));
        return;
    }
    var taken: u32 = 0;
    while (taken < steps) : (taken += 1) {
        const pc = evm.getPC();
        evm.step() catch |err| {
            tracer.recordSidecarStepError(@tagName(opcode), pc, err);
            return;
        };
    }
}

test "instructionsCovered maps every handler to the instructions it covers" {
    try std.testing.expectEqual(@as(u8, 1), comptime instructionsCovered(.ADD));
    try std.testing.expectEqual(@as(u8, 2), comptime instructionsCovered(.PUSH_MSTORE_INLINE));
    try std.testing.expectEqual(@as(u8, 3), comptime instructionsCovered(.ISZERO_JUMPI));
    try std.testing.expectEqual(@as(u8, 3), comptime instructionsCovered(.EQ_JUMPI));
    try std.testing.expectEqual(@as(u8, 3), comptime instructionsCovered(.LT_JUMPI));
    try std.testing.expectEqual(@as(u8, 3), comptime instructionsCovered(.GT_JUMPI));
    try std.testing.expectEqual(@as(u8, 2), comptime instructionsCovered(.AND_MASK160));
    try std.testing.expectEqual(@as(u8, 2), comptime instructionsCovered(.PUSH_SHL_INLINE));
    try std.testing.expectEqual(@as(u8, 2), comptime instructionsCovered(.PUSH_SHR_INLINE));
    try std.testing.expectEqual(@as(u8, 2), comptime instructionsCovered(.PUSH_MEMORY_OUT_OF_BOUNDS));
    try std.testing.expectEqual(@as(u8, 2), comptime instructionsCovered(.PUSH_XOR_LIMBS2));
    try std.testing.expectEqual(@as(u8, 2), comptime instructionsCovered(.PUSH_DIV_LIMBS4));
    try std.testing.expectEqual(@as(u8, 3), comptime instructionsCovered(.PUSH_ADD_DUP1_LIMBS3));
    try std.testing.expectEqual(@as(u8, 0), comptime instructionsCovered(.BLOCK_BEGIN));
    try std.testing.expectEqual(@as(u8, 0), comptime instructionsCovered(.INVALID_JUMP_TARGET));
}

test "isVariableLength and instructionsCoveredAt scale repeated DUP fusions from packed cursor metadata" {
    const FakeItem = struct { push_inline: struct { value: u64 } };
    const pair_ops = [_]UnifiedOpcode{
        .DUP_ADD_REPEAT,
        .DUP_MUL_REPEAT,
        .DUP_SUB_REPEAT,
        .DUP_AND_REPEAT,
        .DUP_OR_REPEAT,
        .DUP_XOR_REPEAT,
    };
    inline for (pair_ops) |op| {
        try std.testing.expect(comptime isVariableLength(op));
        const cursor = [_]FakeItem{
            .{ .push_inline = .{ .value = 0 } },
            .{ .push_inline = .{ .value = repeat_synthetic.packMeta(2, 12_280) } },
        };
        try std.testing.expectEqual(@as(u32, 24_560), instructionsCoveredAt(op, &cursor));
    }
    try std.testing.expect(comptime isVariableLength(.DUP_SWAP1_SUB_REPEAT));
    const triple_cursor = [_]FakeItem{
        .{ .push_inline = .{ .value = 0 } },
        .{ .push_inline = .{ .value = repeat_synthetic.packMeta(16, 8_185) } },
    };
    try std.testing.expectEqual(@as(u32, 24_555), instructionsCoveredAt(.DUP_SWAP1_SUB_REPEAT, &triple_cursor));
    try std.testing.expect(!(comptime isVariableLength(.DUP_ADD)));
    try std.testing.expectEqual(@as(u32, 2), instructionsCoveredAt(.DUP_ADD, &triple_cursor));
}
