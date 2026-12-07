/// Synchronization logic for MinimalEvm execution with Frame operations
/// Handles execution of MinimalEvm steps to match Frame's synthetic opcodes
const std = @import("std");
const MinimalEvm = @import("minimal_evm.zig").MinimalEvm;
const UnifiedOpcode = @import("../opcodes/opcode.zig").UnifiedOpcode;

/// Number of bytecode instructions the Frame handler for `opcode` executes, which is
/// the number of steps the sidecar takes to stay level with it.
pub fn instructionsCovered(comptime opcode: UnifiedOpcode) u8 {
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

/// Advance the sidecar by the bytecode instructions the Frame handler for `opcode` is
/// about to execute.
///
/// A step error halts the sidecar: the error is handed to the tracer
/// (`recordSidecarStepError`) and no later step runs. That alone is not a divergence,
/// because Frame may halt on the same instruction. The tracer compares the two at
/// frame exit (`Tracer.onInterpretExit`), and a Frame that executes another
/// instruction past a halted sidecar is reported here (`reportSidecarOverrun`).
pub fn executeMinimalEvmForOpcode(tracer: anytype, evm: *MinimalEvm, comptime opcode: UnifiedOpcode) void {
    const steps = comptime instructionsCovered(opcode);
    if (steps == 0) return;
    if (tracer.sidecar_error != null) {
        tracer.reportSidecarOverrun(@tagName(opcode));
        return;
    }
    var taken: u8 = 0;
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
