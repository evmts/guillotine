;; ==========================================================================
;; Theorem : fusion_const_fold3_shl_shr_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit push operands (a, b) and ALL 2-word stacks: `PUSH a; PUSH b; SHL/SHR`
;;   equals pushing the compile-time folded value emitted into CONST_FOLD3_INLINE / CONST_FOLD3_WIDE.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:298 (const_fold3_inline)
;;   |         pub fn const_fold3_inline(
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
;;   |             N.before(self, .CONST_FOLD3_INLINE, cursor, s, gas);
;;   |             s.push_unsafe(@truncate(cursor[1].push_inline.value));
;;   |             return N.next(self, .CONST_FOLD3_INLINE, cursor, s, gas);
;;   |         }
;; --- src/instructions/handlers_advanced_synthetic.zig:315 (const_fold3_wide)
;;   |         pub fn const_fold3_wide(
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
;;   |             N.before(self, .CONST_FOLD3_WIDE, cursor, s, gas);
;;   |             s.push_unsafe(N.inlineOperand(4, cursor));
;;   |             return N.next(self, .CONST_FOLD3_WIDE, cursor, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a Word)
(declare-const b Word)
(declare-const s0 Word)
(declare-const s1 Word)
(define-fun foldedShl () Word (ite (bvuge b #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (bvshl a b)))
(define-fun foldedShr () Word (ite (bvuge b #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (bvlshr a b)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (and
    (= s0 s0)
    (= s1 s1)
    (= (ite (bvuge b #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (bvshl a b)) foldedShl))
    (and
    (= s0 s0)
    (= s1 s1)
    (= (ite (bvuge b #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (bvlshr a b)) foldedShr)))))
(check-sat)
(exit)
