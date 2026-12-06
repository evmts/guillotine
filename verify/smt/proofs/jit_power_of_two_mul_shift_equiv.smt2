;; ==========================================================================
;; Theorem : jit_power_of_two_mul_shift_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit `x` and shift `k < 256`: `ops.powerOfTwo` recognizes
;;   `value != 0 and (value & (value - 1)) == 0`, which holds for `1 << k`, and multiplying
;;   `x * (1 << k)` equals shifting `x << k`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/ops.zig:49 (powerOfTwo)
;;   | pub fn powerOfTwo(value: u256) ?u8 {
;;   |     if (value == 0 or value & (value - 1) != 0) return null;
;;   |     return @intCast(@ctz(value));
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const x Word)
(declare-const k (_ BitVec 8))
(define-fun kw () Word ((_ zero_extend 248) k))
(define-fun p2 () Word (bvshl #x0000000000000000000000000000000000000000000000000000000000000001 kw))
(define-fun isPow2 ((v Word)) Bool (and (not (= v #x0000000000000000000000000000000000000000000000000000000000000000)) (= (bvand v (bvsub v #x0000000000000000000000000000000000000000000000000000000000000001)) #x0000000000000000000000000000000000000000000000000000000000000000)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (isPow2 p2)
     (= (bvmul x p2) (bvshl x kw)))))
(check-sat)
(exit)
