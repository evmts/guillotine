;; ==========================================================================
;; Theorem : eip3529_refund_cap_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 gas_used and refund: EIP-3529 effective refund `min(refund, gas_used / 5)`
;;   never exceeds gas_used, never underflows `gas_used - effective`, and leaves strictly positive
;;   net gas whenever `gas_used > 0`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const gas_used (_ BitVec 64))
(declare-const refund (_ BitVec 64))
(define-fun cap () (_ BitVec 64) (bvudiv gas_used #x0000000000000005))
(define-fun eff () (_ BitVec 64) (ite (bvult refund cap) refund cap))
(define-fun net () (_ BitVec 64) (bvsub gas_used eff))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule eff refund)
     (bvule eff cap)
     (bvule eff gas_used)
     (=> (bvugt gas_used #x0000000000000000) (bvugt net #x0000000000000000)))))
(check-sat)
(exit)
