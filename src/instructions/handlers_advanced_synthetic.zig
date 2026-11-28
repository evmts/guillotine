/// Fusion handlers for three-opcode patterns.
///
/// Every handler here is emitted by the schedule builder (`dispatch.zig`):
/// - ISZERO_JUMPI: `ISZERO; PUSH target; JUMPI` with the target resolved at build time.
/// - EQ_JUMPI / LT_JUMPI / GT_JUMPI: `EQ|LT|GT; PUSH target; JUMPI`, likewise.
/// - PUSH_ADD_DUP1_INLINE / PUSH_ADD_DUP1_LIMBS2..4: `PUSH v; ADD; DUP1`.
///
/// None of them touches memory. The block entry already charged the static gas of
/// the fused instructions and validated the stack bounds; the fused conditional jumps
/// then enter their successor block themselves, like the other static jumps.
const std = @import("std");
const OpcodeSynthetic = @import("../opcodes/opcode_synthetic.zig").OpcodeSynthetic;
const fused_limb_ops = @import("fused_limb_ops.zig");

/// Advanced synthetic opcode handlers for complex fusion patterns
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const handler_abi = @import("../preprocessor/handler_abi.zig");
        const N = handler_abi.Native(FrameType);
        const Jump = @import("handlers_jump.zig").Handlers(FrameType);

        /// ISZERO_JUMPI - Combined zero check and conditional jump
        /// Replaces ISZERO, PUSH target, JUMPI with a single operation
        pub fn iszero_jumpi(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .ISZERO_JUMPI, cursor, s, gas);
            const value = s.pop_unsafe();
            // Either way the successor block is entered here, from the metadata stored
            // with the jump: cursor[3] for the fall-through block, cursor[2] for the
            // target block. cursor[1] is the statically resolved target: the first
            // instruction after the JUMPDEST, or the invalid-jump item when the target
            // is not a JUMPDEST.
            if (value != 0) return Jump.fallThroughStaticJump(self, .ISZERO_JUMPI, cursor, cursor[3].jump_dest, s, gas);
            const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[1].jump_static.dispatch));
            return Jump.takeStaticJump(self, .ISZERO_JUMPI, target, cursor[2].jump_dest, s, gas);
        }

        /// PUSH_ADD_DUP1_INLINE - `PUSH v; ADD; DUP1` with `v` stored inline (fits 64 bits).
        pub fn push_add_dup1_inline(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .PUSH_ADD_DUP1_INLINE, cursor, s, gas);
            push_add_dup1(&s, cursor[1].push_inline.value);
            return N.next(self, .PUSH_ADD_DUP1_INLINE, cursor, s, gas);
        }

        /// The handler of `PUSH v; ADD; DUP1` with `v` wider than 64 bits
        /// (`PUSH_ADD_DUP1_LIMBS2` .. `PUSH_ADD_DUP1_LIMBS4`): `v` is read from the 2, 3
        /// or 4 inline limbs that follow the handler in the schedule.
        pub fn pushAddDup1Wide(comptime synthetic: OpcodeSynthetic) FrameType.OpcodeHandler {
            const limbs = comptime synthetic.wideLimbCount() orelse
                @compileError(@tagName(synthetic) ++ " is not a wide PUSH + op fusion");
            const opcode = comptime Dispatch.UnifiedOpcode.fromSynthetic(synthetic);
            return &struct {
                fn wideAddDup1Handler(
                    self: *FrameType,
                    cursor: [*]const Dispatch.Item,
                    sp: [*]WordType,
                    gas: FrameType.GasType,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
                    var s = N.StackView.init(sp, t0, t1, t2, t3);
                    N.before(self, opcode, cursor, s, gas);
                    push_add_dup1(&s, N.inlineOperand(limbs, cursor));
                    return N.next(self, opcode, cursor, s, gas);
                }
            }.wideAddDup1Handler;
        }

        /// The handler of `EQ; PUSH target; JUMPI`, `LT; PUSH target; JUMPI` or
        /// `GT; PUSH target; JUMPI` (`EQ_JUMPI`, `LT_JUMPI`, `GT_JUMPI`).
        ///
        /// The comparison pops two items and JUMPI pops its result, so the fused
        /// handler drops two items and never materializes the 0/1 word. The jump is
        /// taken exactly when the comparison holds, which is when the unfused JUMPI
        /// sees a non-zero condition. As for ISZERO_JUMPI the successor block is
        /// entered here, from the metadata stored with the jump: cursor[1] is the
        /// resolved target (the invalid-jump item when the target is not a
        /// JUMPDEST), cursor[2] the target block and cursor[3] the fall-through block.
        pub fn compareJumpi(comptime synthetic: OpcodeSynthetic) FrameType.OpcodeHandler {
            const opcode = comptime Dispatch.UnifiedOpcode.fromSynthetic(synthetic);
            return &struct {
                fn compareJumpiHandler(
                    self: *FrameType,
                    cursor: [*]const Dispatch.Item,
                    sp: [*]WordType,
                    gas: FrameType.GasType,
                    t0: u64,
                    t1: u64,
                    t2: u64,
                    t3: u64,
                ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
                    N.before(self, opcode, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
                    const top: fused_limb_ops.Limbs = .{ t0, t1, t2, t3 };
                    const second: fused_limb_ops.Limbs = handler_abi.toLimbs(WordType, sp[1]);
                    const taken = switch (synthetic) {
                        .EQ_JUMPI => fused_limb_ops.eqLimbs(top, second),
                        .LT_JUMPI => fused_limb_ops.ltLimbs(top, second),
                        .GT_JUMPI => fused_limb_ops.ltLimbs(second, top),
                        else => @compileError(@tagName(synthetic) ++ " is not a compare-and-branch fusion"),
                    };
                    // Both operands are consumed: the third item becomes the top.
                    const rest = sp + 2;
                    const s = N.StackView{ .sp = rest, .tos = rest[0] };
                    if (!taken) return Jump.fallThroughStaticJump(self, opcode, cursor, cursor[3].jump_dest, s, gas);
                    const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[1].jump_static.dispatch));
                    return Jump.takeStaticJump(self, opcode, target, cursor[2].jump_dest, s, gas);
                }
            }.compareJumpiHandler;
        }

        /// The stack effect of `PUSH v; ADD; DUP1`: replace the top item with `top + v`
        /// (wrapping), then push a copy of the sum. Shared by the inline and the wide
        /// handlers above, which differ only in how many limbs of `v` are stored.
        inline fn push_add_dup1(s: *N.StackView, push_value: WordType) void {
            const result = s.peek_unsafe() +% push_value;
            s.set_top_unsafe(result);
            s.push_unsafe(result);
        }
    };
}

test "Handlers type constructor is generic over FrameType" {
    try std.testing.expect(@typeInfo(@TypeOf(Handlers)) == .@"fn");
}
