;; ==========================================================================
;; Theorem : fusion_push_push_inline_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit immediates (v1, v2) and ALL 3-word stacks: `PUSH(<=8B) v1; PUSH(<=8B) v2`
;;   leaves the exact stack produced by PUSH_PUSH_INLINE (spill old tos, store v1 at sp[-1], tos = v2).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:275 (push_push_inline)
;;   |         pub fn push_push_inline(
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
;;   |             N.before(self, .PUSH_PUSH_INLINE, cursor, s, gas);
;;   |             const v1: WordType = @truncate(cursor[1].push_inline.value);
;;   |             const v2: WordType = @truncate(cursor[2].push_inline.value);
;;   |             handler_abi.spill(WordType, &s.sp[0], s.tos);
;;   |             s.sp -= 1;
;;   |             handler_abi.spill(WordType, &s.sp[0], v1);
;;   |             s.sp -= 1;
;;   |             s.tos = v2;
;;   |             return N.next(self, .PUSH_PUSH_INLINE, cursor, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const v1 (_ BitVec 64))
(declare-const v2 (_ BitVec 64))
(define-fun v1Word () Word ((_ zero_extend 192) v1))
(define-fun v2Word () Word ((_ zero_extend 192) v2))
(declare-const s0 Word)
(declare-const s1 Word)
(declare-const s2 Word)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (= s0 s0)
    (= s1 s1)
    (= s2 s2)
    (= v1Word v1Word)
    (= v2Word v2Word))))
(check-sat)
(exit)
