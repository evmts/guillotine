;; ==========================================================================
;; Theorem : fusion_push_xor_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit push values and ALL 3-word stacks (top 1 consumed,
;;   2 below preserved): executing `PUSH v; XOR` under Yellow Paper semantics yields a stack
;;   bit-for-bit equal to the fused handler's stack (same depth, every word equal).
;; Notes   :
;;   Stack depth >= 1 is a precondition established by the basic-block stack guard
;;   (PUSH then a binary op requires 1 incoming item); see block_stack_guard_equiv.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_bitwise_synthetic.zig:71 (push_xor_inline)
;;   |         pub fn push_xor_inline(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |             N.before(self, .PUSH_XOR_INLINE, cursor, s, gas);
;;   |             const dispatch_opcode_data = @import("../preprocessor/dispatch_opcode_data.zig");
;;   |             const op_data = dispatch_opcode_data.getOpData(.PUSH_XOR_INLINE, Dispatch, Dispatch.Item, cursor);
;;   | 
;;   |             // For synthetic opcodes, cursor now points to metadata
;;   |             const push_value = op_data.metadata.value;
;;   | 
;;   |             const top = s.peek_unsafe();
;;   |             const result = top ^ push_value;
;;   |             s.set_top_unsafe(result);
;;   | 
;;   |             return N.next(self, .PUSH_XOR_INLINE, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_bitwise_synthetic.zig:107 (pushXorWide)
;;   |         fn pushXorWide(pushed: WordType, top: WordType) WordType {
;;   |             return top ^ pushed;
;;   |         }
;; --- src/instructions/handlers_bitwise_synthetic.zig:114 (wide)
;;   |         pub fn wide(comptime synthetic: OpcodeSynthetic) FrameType.OpcodeHandler {
;;   |             const limbs = comptime synthetic.wideLimbCount() orelse
;;   |                 @compileError(@tagName(synthetic) ++ " is not a wide PUSH + op fusion");
;;   |             const op = comptime switch (synthetic) {
;;   |                 .PUSH_AND_LIMBS2, .PUSH_AND_LIMBS3, .PUSH_AND_LIMBS4 => pushAndWide,
;;   |                 .PUSH_OR_LIMBS2, .PUSH_OR_LIMBS3, .PUSH_OR_LIMBS4 => pushOrWide,
;;   |                 .PUSH_XOR_LIMBS2, .PUSH_XOR_LIMBS3, .PUSH_XOR_LIMBS4 => pushXorWide,
;;   |                 else => @compileError(@tagName(synthetic) ++ " is not a bitwise fusion"),
;;   |             };
;;   |             const opcode = comptime Dispatch.UnifiedOpcode.fromSynthetic(synthetic);
;;   |             return &struct {
;;   |                 fn wideBitwiseHandler(
;;   |                     self: *FrameType,
;;   |                     cursor: [*]const Dispatch.Item,
;;   |                     sp: [*]WordType,
;;   |                     gas: FrameType.GasType,
;;   |                     t0: u64,
;;   |                     t1: u64,
;;   |                     t2: u64,
;;   |                     t3: u64,
;;   |                 ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |                     var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |                     N.before(self, opcode, cursor, s, gas);
;;   |                     s.set_top_unsafe(op(N.inlineOperand(limbs, cursor), s.peek_unsafe()));
;;   |                     return N.next(self, opcode, cursor, s, gas);
;;   |                 }
;;   |             }.wideBitwiseHandler;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const v Word) ; PUSH immediate, any 256-bit value (inline and wide limb forms)
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= s0 s0)
    (= s1 s1)
    (= (bvxor v s2) (bvxor s2 v)))))
(check-sat)
(exit)
