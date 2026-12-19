;; ==========================================================================
;; Theorem : bn254_cios_carry_free
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For BN254 prime p = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47 < 2^254:
;;   1) In every 4-limb CIOS step with accumulator t < 2p, multiplier limb a_i < 2^64,
;;      multiplicand b < p, and Montgomery factor m = ((t + a_i*b) * (-p^-1)) mod 2^64 < 2^64:
;;      t_next = (t + a_i * b + m * p) / 2^64 is exact (divisible by 2^64) and satisfies
;;      t_next < 2p < 2^255 (strictly zero 5th-limb carry overflow in t4!);
;;   2) After the final conditional subtraction `if t >= p then t - p else t`, the result
;;      lies in [0, p).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- lib/voltaire/src/crypto/bn254/FpMont.zig:1143 (mul)
;;   | pub inline fn mul(self: *const FpMont, other: *const FpMont) FpMont {
;;   |     if (!@inComptime() and builtin.mode == .small) {
;;   |         return mulSmall(self, other);
;;   |     }
;;   |     return mulBody(self, other);
;;   | }
;; --- lib/voltaire/src/crypto/bn254/FpMont.zig:1252 (redcWide)
;;   | pub inline fn redcWide(wide: u512) u256 {
;;   |     if (!@inComptime() and builtin.mode == .small) {
;;   |         return redcWideSmall(wide);
;;   |     }
;;   |     return redcWideBody(wide);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_NIA)

(declare-const t Int)
(declare-const a_i Int)
(declare-const b Int)
(declare-const m Int)
(define-fun B64 () Int 18446744073709551616)
(define-fun B255 () Int 57896044618658097711785492504343953926634992332820282019728792003956564819968)
(define-fun BN_P () Int 21888242871839275222246405745257275088696311157297823662689037894645226208583)
(define-fun step_sum () Int (+ (+ t (* a_i b)) (* m BN_P)))
(define-fun t_next () Int (div step_sum B64))
(define-fun final_red () Int (ite (>= t_next BN_P) (- t_next BN_P) t_next))

;; ---- Hypotheses
; input accumulator t < 2p, limb a_i < 2^64, b < p, m < 2^64
(assert (and (<= 0 t) (< t (* 2 BN_P)) (<= 0 a_i) (< a_i B64) (<= 0 b) (< b BN_P) (<= 0 m) (< m B64)))
; Montgomery reduction cancels low 64 bits
(assert (= (mod step_sum B64) 0))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (< t_next (* 2 BN_P))
     (< t_next B255)
     (<= 0 final_red)
     (< final_red BN_P))))
(check-sat)
(exit)
