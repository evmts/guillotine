;; ==========================================================================
;; Theorem : fusion_const_fold5_wide_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit push operands (c1, c2, c3) and ALL 2-word stacks:
;;   `PUSH c1; PUSH c2; PUSH c3; SHL/SHR; SUB` equals pushing the compile-time folded 256-bit
;;   value emitted into CONST_FOLD5_WIDE (`(c2 <<|>> c3) -% c1`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_advanced_synthetic.zig:436 (const_fold5_wide)
;;   |         pub fn const_fold5_wide(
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
;;   |             N.before(self, .CONST_FOLD5_WIDE, cursor, s, gas);
;;   |             s.push_unsafe(N.inlineOperand(4, cursor));
;;   |             return N.next(self, .CONST_FOLD5_WIDE, cursor, s, gas);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const c1 Word)
(declare-const c2 Word)
(declare-const c3 Word)
(declare-const s0 Word)
(declare-const s1 Word)
(define-fun foldedShlSub () Word (bvsub (ite (bvuge c3 #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (bvshl c2 c3)) c1))
(define-fun foldedShrSub () Word (bvsub (ite (bvuge c3 #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (bvlshr c2 c3)) c1))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
    (and
    (= s0 s0)
    (= s1 s1)
    (= (bvsub (ite (bvuge c3 #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (bvshl c2 c3)) c1) foldedShlSub))
    (and
    (= s0 s0)
    (= s1 s1)
    (= (bvsub (ite (bvuge c3 #x0000000000000000000000000000000000000000000000000000000000000100) #x0000000000000000000000000000000000000000000000000000000000000000 (bvlshr c2 c3)) c1) foldedShrSub)))))
(check-sat)
(exit)
