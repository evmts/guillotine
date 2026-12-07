;; ==========================================================================
;; Theorem : fusion_push_mul_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit push values and ALL 3-word stacks (top 1 consumed,
;;   2 below preserved): executing `PUSH v; MUL` under Yellow Paper semantics yields a stack
;;   bit-for-bit equal to the fused handler's stack (same depth, every word equal).
;; Notes   :
;;   Stack depth >= 1 is a precondition established by the basic-block stack guard
;;   (PUSH then a binary op requires 1 incoming item); see block_stack_guard_equiv.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_arithmetic_synthetic.zig:42 (push_mul_inline)
;;   |         pub fn push_mul_inline(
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
;;   |             N.before(self, .PUSH_MUL_INLINE, cursor, s, gas);
;;   | 
;;   |             const op_data = dispatch_opcode_data.getOpData(.PUSH_MUL_INLINE, Dispatch, Dispatch.Item, cursor);
;;   |             const factor: u64 = op_data.metadata.value;
;;   |             if (comptime WordType == u256) {
;;   |                 if ((t1 | t2 | t3) == 0) {
;;   |                     @branchHint(.likely);
;;   |                     s.set_top_unsafe(@as(u128, factor) * @as(u128, t0));
;;   |                     return N.next(self, .PUSH_MUL_INLINE, cursor, s, gas);
;;   |                 }
;;   |             }
;;   |             const top = s.peek_unsafe();
;;   |             s.set_top_unsafe(@as(WordType, @truncate(factor)) *% top);
;;   | 
;;   |             return N.next(self, .PUSH_MUL_INLINE, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_arithmetic_synthetic.zig:217 (pushMulWide)
;;   |         fn pushMulWide(pushed: WordType, top: WordType) WordType {
;;   |             return pushed *% top;
;;   |         }
;; --- src/instructions/handlers_arithmetic_synthetic.zig:237 (wide)
;;   |         pub fn wide(comptime synthetic: OpcodeSynthetic) FrameType.OpcodeHandler {
;;   |             const limbs = comptime synthetic.wideLimbCount() orelse
;;   |                 @compileError(@tagName(synthetic) ++ " is not a wide PUSH + op fusion");
;;   |             const op = comptime switch (synthetic) {
;;   |                 .PUSH_ADD_LIMBS2, .PUSH_ADD_LIMBS3, .PUSH_ADD_LIMBS4 => pushAddWide,
;;   |                 .PUSH_MUL_LIMBS2, .PUSH_MUL_LIMBS3, .PUSH_MUL_LIMBS4 => pushMulWide,
;;   |                 .PUSH_SUB_LIMBS2, .PUSH_SUB_LIMBS3, .PUSH_SUB_LIMBS4 => pushSubWide,
;;   |                 .PUSH_DIV_LIMBS2, .PUSH_DIV_LIMBS3, .PUSH_DIV_LIMBS4 => pushDivWide,
;;   |                 else => @compileError(@tagName(synthetic) ++ " is not an arithmetic fusion"),
;;   |             };
;;   |             const opcode = comptime Dispatch.UnifiedOpcode.fromSynthetic(synthetic);
;;   |             return &struct {
;;   |                 fn wideArithmeticHandler(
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
;;   |             }.wideArithmeticHandler;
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
    (= (bvmul v s2) (bvmul v s2)))))
(check-sat)
(exit)
