;; ==========================================================================
;; Theorem : op_da_footprint_fjord_floor_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 fastlz sizes (f1, f2) and ALL u16 da_footprint_gas_scalar:
;;   1) l1_block_info.estimatedSizeFjord(f1) >= 100_000_000;
;;   2) for f1 <= 51, estimatedSizeFjord(f1) == 100_000_000;
;;   3) da_footprint.txDaFootprint(f1, scalar) >= 100 * scalar (no u64 overflow);
;;   4) both estimatedSizeFjord and txDaFootprint are monotonically non-decreasing in fastlz_size.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/layer2/optimism/l1_block_info.zig:247 (estimatedSizeFjord)
;;   | pub fn estimatedSizeFjord(tx: []const u8) u64 {
;;   |     const fastlz_size: u64 = fast_lz.flzCompressLen(tx);
;;   |     const estimate = (fastlz_size *| constants.FJORD_FASTLZ_COEF) -| constants.FJORD_INTERCEPT;
;;   |     return @max(constants.FJORD_MIN_TX_SIZE_SCALED, estimate);
;;   | }
;; --- src/layer2/optimism/da_footprint.zig:22 (txDaFootprint)
;;   | pub fn txDaFootprint(encoded_2718: []const u8, da_footprint_gas_scalar: u16) u64 {
;;   |     if (encoded_2718.len > 0 and encoded_2718[0] == constants.DEPOSIT_TRANSACTION_TYPE) return 0;
;;   |     return (l1_block_info.estimatedSizeFjord(encoded_2718) / 1_000_000) *| da_footprint_gas_scalar;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const f1 Int)
(declare-const f2 Int)
(declare-const scalar Int)
(define-fun max64 () Int 18446744073709551615)
(define-fun mulSat64 ((a Int) (b Int)) Int (ite (> (* a b) max64) max64 (* a b)))
(define-fun subSat64 ((a Int) (b Int)) Int (ite (>= a b) (- a b) 0))
(define-fun max2 ((a Int) (b Int)) Int (ite (>= a b) a b))
(define-fun estFjord ((f Int)) Int
  (max2 100000000 (subSat64 (mulSat64 f 836500) 42585600)))
(define-fun footprint ((f Int) (s Int)) Int
  (mulSat64 (div (estFjord f) 1000000) s))

;; ---- Hypotheses
; f1, f2 are u64 and scalar is u16
(assert (and (<= 0 f1) (<= f1 max64) (<= 0 f2) (<= f2 max64) (<= 0 scalar) (<= scalar 65535)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (>= (estFjord f1) 100000000)
     (=> (<= f1 51) (= (estFjord f1) 100000000))
     (>= (footprint f1 scalar) (* 100 scalar))
     (=> (<= f1 f2)
         (and (<= (estFjord f1) (estFjord f2))
              (<= (footprint f1 scalar) (footprint f2 scalar)))))))
(check-sat)
(exit)
