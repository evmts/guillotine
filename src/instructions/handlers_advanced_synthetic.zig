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
                        .NOT_EQ_JUMPI => !fused_limb_ops.eqLimbs(top, second),
                        .LT_ISZERO_JUMPI => !fused_limb_ops.ltLimbs(top, second),
                        .GT_ISZERO_JUMPI => !fused_limb_ops.ltLimbs(second, top),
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

        /// COUNTDOWN_JUMPI - Fused `PUSH(<=8B) k; SWAP1; SUB; DUP1; PUSH target; JUMPI`.
        /// Subtracts `k` from `tos` in place (stack pointer unchanged) and branches to `target`
        /// when the decremented value is non-zero.
        /// Schedule layout: `[handler, push_inline(k), jump_static, target_meta, fallthrough_meta]`.
        pub fn countdown_jumpi(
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
            N.before(self, .COUNTDOWN_JUMPI, cursor, s, gas);
            const dec: WordType = @truncate(cursor[1].push_inline.value);
            const next_val = s.tos -% dec;
            s.tos = next_val;
            if (next_val == 0) return Jump.fallThroughStaticJump(self, .COUNTDOWN_JUMPI, cursor, cursor[4].jump_dest, s, gas);
            const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[2].jump_static.dispatch));
            return Jump.takeStaticJump(self, .COUNTDOWN_JUMPI, target, cursor[3].jump_dest, s, gas);
        }

        /// DUP1_ISZERO_JUMPI - Fused `DUP1; ISZERO; PUSH target; JUMPI`.
        /// Branches when `tos == 0` without modifying the stack.
        pub fn dup1_iszero_jumpi(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUP1_ISZERO_JUMPI, cursor, s, gas);
            if ((t0 | t1 | t2 | t3) != 0) return Jump.fallThroughStaticJump(self, .DUP1_ISZERO_JUMPI, cursor, cursor[3].jump_dest, s, gas);
            const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[1].jump_static.dispatch));
            return Jump.takeStaticJump(self, .DUP1_ISZERO_JUMPI, target, cursor[2].jump_dest, s, gas);
        }

        /// DUPN_ISZERO_JUMPI - Fused `DUPn (2..16); ISZERO; PUSH target; JUMPI`.
        /// Branches when `sp[n - 1] == 0` without modifying the stack.
        /// Schedule layout: `[handler, push_inline(n), jump_static, target_meta, fallthrough_meta]`.
        pub fn dupn_iszero_jumpi(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUPN_ISZERO_JUMPI, cursor, s, gas);
            const n: usize = @intCast(cursor[1].push_inline.value);
            if (sp[n - 1] != 0) return Jump.fallThroughStaticJump(self, .DUPN_ISZERO_JUMPI, cursor, cursor[4].jump_dest, s, gas);
            const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[2].jump_static.dispatch));
            return Jump.takeStaticJump(self, .DUPN_ISZERO_JUMPI, target, cursor[3].jump_dest, s, gas);
        }

        /// SWAP1_POP - Fused `SWAP1; POP`: drops `sp[1]` while keeping `tos` in registers.
        pub fn swap1_pop(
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
            N.before(self, .SWAP1_POP, cursor, s, gas);
            s.sp += 1;
            return N.next(self, .SWAP1_POP, cursor, s, gas);
        }

        /// SWAP2_POP - Fused `SWAP2; POP`: `[A, B, C, ...]` -> `[B, A, ...]`.
        pub fn swap2_pop(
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
            N.before(self, .SWAP2_POP, cursor, s, gas);
            const next_top = s.sp[1];
            handler_abi.spill(WordType, &s.sp[2], s.tos);
            s.sp += 1;
            s.tos = next_top;
            return N.next(self, .SWAP2_POP, cursor, s, gas);
        }

        /// POP2 - Fused `POP; POP`.
        pub fn pop2(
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
            N.before(self, .POP2, cursor, s, gas);
            s.drop_unsafe(2);
            return N.next(self, .POP2, cursor, s, gas);
        }

        /// POP3 - Fused `POP; POP; POP`.
        pub fn pop3(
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
            N.before(self, .POP3, cursor, s, gas);
            s.drop_unsafe(3);
            return N.next(self, .POP3, cursor, s, gas);
        }

        /// PUSH_PUSH_INLINE - Fused `PUSH(<=8B) v1; PUSH(<=8B) v2`.
        /// Spills old `tos`, writes `v1` directly to `sp[-1]`, and puts `v2` in `tos`.
        pub fn push_push_inline(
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
            N.before(self, .PUSH_PUSH_INLINE, cursor, s, gas);
            const v1: WordType = @truncate(cursor[1].push_inline.value);
            const v2: WordType = @truncate(cursor[2].push_inline.value);
            handler_abi.spill(WordType, &s.sp[0], s.tos);
            s.sp -= 1;
            handler_abi.spill(WordType, &s.sp[0], v1);
            s.sp -= 1;
            s.tos = v2;
            return N.next(self, .PUSH_PUSH_INLINE, cursor, s, gas);
        }

        /// CONST_FOLD3_INLINE - Fused `PUSH a; PUSH b; OP` folded to a <=64-bit constant.
        pub fn const_fold3_inline(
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
            N.before(self, .CONST_FOLD3_INLINE, cursor, s, gas);
            s.push_unsafe(@truncate(cursor[1].push_inline.value));
            return N.next(self, .CONST_FOLD3_INLINE, cursor, s, gas);
        }

        /// CONST_FOLD3_WIDE - Fused `PUSH a; PUSH b; OP` folded to a 256-bit constant (4 inline limbs).
        pub fn const_fold3_wide(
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
            N.before(self, .CONST_FOLD3_WIDE, cursor, s, gas);
            s.push_unsafe(N.inlineOperand(4, cursor));
            return N.next(self, .CONST_FOLD3_WIDE, cursor, s, gas);
        }

        /// DUP_ADD - Fused `DUPn (1..16); ADD`: replaces `tos` with `tos +% item(n)`.
        pub fn dup_add(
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
            N.before(self, .DUP_ADD, cursor, s, gas);
            const n: usize = @intCast(cursor[1].push_inline.value);
            const operand = if (n == 1) s.tos else s.sp[n - 1];
            s.tos = s.tos +% operand;
            return N.next(self, .DUP_ADD, cursor, s, gas);
        }

        /// ISZERO_ISZERO - Fused `ISZERO; ISZERO`: branchless boolean cast (`tos != 0 ? 1 : 0`).
        pub fn iszero_iszero(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            N.before(self, .ISZERO_ISZERO, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
            const nonzero: u64 = @intFromBool((t0 | t1 | t2 | t3) != 0);
            return N.next(self, .ISZERO_ISZERO, cursor, N.StackView.init(sp, nonzero, 0, 0, 0), gas);
        }

        /// DUP1_PUSH_EQ_JUMPI - Fused `DUP1; PUSH(<=8B) val; EQ; PUSH target; JUMPI`.
        /// Branches when `tos == val` without modifying the stack (Solidity selector dispatch).
        /// Schedule layout: `[handler, push_inline(val), jump_static, target_meta, fallthrough_meta]`.
        pub fn dup1_push_eq_jumpi(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .DUP1_PUSH_EQ_JUMPI, cursor, s, gas);
            const imm = cursor[1].push_inline.value;
            const eq = if (comptime WordType == u256)
                (t1 | t2 | t3) == 0 and t0 == imm
            else
                s.tos == @as(WordType, @truncate(imm));
            if (!eq) return Jump.fallThroughStaticJump(self, .DUP1_PUSH_EQ_JUMPI, cursor, cursor[4].jump_dest, s, gas);
            const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[2].jump_static.dispatch));
            return Jump.takeStaticJump(self, .DUP1_PUSH_EQ_JUMPI, target, cursor[3].jump_dest, s, gas);
        }

        /// PUSH_DUP2_INLINE - Fused `PUSH(<=8B) val; DUP2`: `[X, ...] -> [X, val, X, ...]`.
        /// Keeps `X` in the TOS registers without reloading.
        pub fn push_dup2_inline(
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
            N.before(self, .PUSH_DUP2_INLINE, cursor, s, gas);
            const imm: WordType = @truncate(cursor[1].push_inline.value);
            handler_abi.spill(WordType, &s.sp[0], s.tos);
            s.sp -= 1;
            handler_abi.spill(WordType, &s.sp[0], imm);
            s.sp -= 1;
            return N.next(self, .PUSH_DUP2_INLINE, cursor, s, gas);
        }

        /// PUSH_DUP1_INLINE - Fused `PUSH(<=8B) val; DUP1`: `[X, ...] -> [val, val, X, ...]`.
        pub fn push_dup1_inline(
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
            N.before(self, .PUSH_DUP1_INLINE, cursor, s, gas);
            const imm: WordType = @truncate(cursor[1].push_inline.value);
            handler_abi.spill(WordType, &s.sp[0], s.tos);
            s.sp -= 1;
            handler_abi.spill(WordType, &s.sp[0], imm);
            s.sp -= 1;
            s.tos = imm;
            return N.next(self, .PUSH_DUP1_INLINE, cursor, s, gas);
        }

        /// CONST_FOLD5_WIDE - Fused `PUSH c1; PUSH c2; PUSH c3; SHL/SHR; SUB` folded to a 256-bit constant.
        pub fn const_fold5_wide(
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
            N.before(self, .CONST_FOLD5_WIDE, cursor, s, gas);
            s.push_unsafe(N.inlineOperand(4, cursor));
            return N.next(self, .CONST_FOLD5_WIDE, cursor, s, gas);
        }

        /// CONST_FOLD5_AND_MASK160 - Fused `PUSH c1; PUSH c2; PUSH c3; SHL/SHR; SUB; AND` where mask == 2^160 - 1.
        pub fn const_fold5_and_mask160(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            N.before(self, .CONST_FOLD5_AND_MASK160, cursor, N.StackView.init(sp, t0, t1, t2, t3), gas);
            const masked = fused_limb_ops.maskAddressLimbs(.{ t0, t1, t2, t3 });
            const s = N.StackView.init(sp, masked[0], masked[1], masked[2], masked[3]);
            return N.next(self, .CONST_FOLD5_AND_MASK160, cursor, s, gas);
        }

        /// DUP_AND - Fused `DUPn (1..16); AND`: replaces `tos` with `tos & item(n)`.
        pub fn dup_and(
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
            N.before(self, .DUP_AND, cursor, s, gas);
            const n: usize = @intCast(cursor[1].push_inline.value);
            const operand = if (n == 1) s.tos else s.sp[n - 1];
            s.tos = s.tos & operand;
            return N.next(self, .DUP_AND, cursor, s, gas);
        }

        /// SWAP2_SWAP1 - Fused `SWAP2; SWAP1`: `[A, B, C, ...]` -> `[B, C, A, ...]`.
        pub fn swap2_swap1(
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
            N.before(self, .SWAP2_SWAP1, cursor, s, gas);
            const a = s.tos;
            const b = s.sp[1];
            const c = s.sp[2];
            handler_abi.spill(WordType, &s.sp[2], a);
            handler_abi.spill(WordType, &s.sp[1], c);
            s.tos = b;
            return N.next(self, .SWAP2_SWAP1, cursor, s, gas);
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
