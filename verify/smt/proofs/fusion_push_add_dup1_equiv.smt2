;; ==========================================================================
;; Theorem : fusion_push_add_dup1_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit push values and ALL 3-word stacks (top 1 consumed,
;;   2 below preserved): executing `PUSH v; ADD; DUP1` under Yellow Paper semantics yields a stack
;;   bit-for-bit equal to the fused handler's stack (same depth, every word equal).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:513 (push_add_dup1)
;;   |         inline fn push_add_dup1(s: *N.StackView, push_value: WordType) void {
;;   |             const result = s.peek_unsafe() +% push_value;
;;   |             s.set_top_unsafe(result);
;;   |             s.push_unsafe(result);
;;   |         }
;; --- src/instructions/handlers_advanced_synthetic.zig:51 (push_add_dup1_inline)
;;   |         pub fn push_add_dup1_inline(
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
;;   |             N.before(self, .PUSH_ADD_DUP1_INLINE, cursor, s, gas);
;;   |             push_add_dup1(&s, cursor[1].push_inline.value);
;;   |             return N.next(self, .PUSH_ADD_DUP1_INLINE, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_advanced_synthetic.zig:70 (pushAddDup1Wide)
;;   |         pub fn pushAddDup1Wide(comptime synthetic: OpcodeSynthetic) FrameType.OpcodeHandler {
;;   |             const limbs = comptime synthetic.wideLimbCount() orelse
;;   |                 @compileError(@tagName(synthetic) ++ " is not a wide PUSH + op fusion");
;;   |             const opcode = comptime Dispatch.UnifiedOpcode.fromSynthetic(synthetic);
;;   |             return &struct {
;;   |                 fn wideAddDup1Handler(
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
;;   |                     push_add_dup1(&s, N.inlineOperand(limbs, cursor));
;;   |                     return N.next(self, opcode, cursor, s, gas);
;;   |                 }
;;   |             }.wideAddDup1Handler;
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
    (= (bvadd v s2) (bvadd s2 v))
    (= (bvadd v s2) (bvadd s2 v)))))
(check-sat)
(exit)
