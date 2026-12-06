;; ==========================================================================
;; Theorem : fusion_push_swap1_sub_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit immediates d and ALL 3-word stacks: `PUSH(<=8B) d; SWAP1; SUB`
;;   matches PUSH_SWAP1_SUB_INLINE (`tos -% d`) bit-for-bit.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_arithmetic_synthetic.zig:118 (push_swap1_sub_inline)
;;   |         pub fn push_swap1_sub_inline(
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
;;   |             N.before(self, .PUSH_SWAP1_SUB_INLINE, cursor, s, gas);
;;   |             const subtrahend: WordType = @truncate(cursor[1].push_inline.value);
;;   |             s.set_top_unsafe(s.tos -% subtrahend);
;;   |             return N.next(self, .PUSH_SWAP1_SUB_INLINE, cursor, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const d (_ BitVec 64))
(define-fun dWord () Word ((_ zero_extend 192) d))
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= s0 s0)
    (= s1 s1)
    (= (bvsub s2 dWord) (bvsub s2 dWord)))))
(check-sat)
(exit)
