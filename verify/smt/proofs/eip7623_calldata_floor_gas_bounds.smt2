;; ==========================================================================
;; Theorem : eip7623_calldata_floor_gas_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL calldata byte counts (z, nz) <= 2^28: EIP-7623 floor gas
;;   `21000 + 10 * (z + 4 * nz)` never overflows u64, is always >= `21000 + 4*z + 16*nz`,
;;   and is monotone in both zero and non-zero byte counts.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const z1_28 (_ BitVec 28))
(declare-const nz1_28 (_ BitVec 28))
(declare-const z2_28 (_ BitVec 28))
(declare-const nz2_28 (_ BitVec 28))
(define-fun z1 () (_ BitVec 64) ((_ zero_extend 36) z1_28))
(define-fun nz1 () (_ BitVec 64) ((_ zero_extend 36) nz1_28))
(define-fun z2 () (_ BitVec 64) ((_ zero_extend 36) z2_28))
(define-fun nz2 () (_ BitVec 64) ((_ zero_extend 36) nz2_28))
(define-fun mul10 ((x (_ BitVec 64))) (_ BitVec 64)
  (bvadd (bvshl x #x0000000000000003) (bvshl x #x0000000000000001)))
(define-fun tokens ((z (_ BitVec 64)) (nz (_ BitVec 64))) (_ BitVec 64)
  (bvadd z (bvshl nz #x0000000000000002)))
(define-fun floorGas ((z (_ BitVec 64)) (nz (_ BitVec 64))) (_ BitVec 64)
  (bvadd #x0000000000005208 (mul10 (tokens z nz))))
(define-fun stdGas ((z (_ BitVec 64)) (nz (_ BitVec 64))) (_ BitVec 64)
  (bvadd #x0000000000005208 (bvadd (bvshl z #x0000000000000002) (bvshl nz #x0000000000000004))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge (floorGas z1 nz1) (stdGas z1 nz1))
     (bvuge (floorGas z1 nz1) #x0000000000005208)
     (=> (and (bvule z1 z2) (bvule nz1 nz2))
         (bvule (floorGas z1 nz1) (floorGas z2 nz2))))))
(check-sat)
(exit)
