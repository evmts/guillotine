;; ==========================================================================
;; Theorem : verified_ops_stack_swap1_involution
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (a, b): applying verified_ops.stackSwap1Top twice restores
;;   both stack slots `(a, b)` identically.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:398 (stackSwap1Top)
;;   | pub inline fn stackSwap1Top(top: [*]u256) void {
;;   |     const a = top[0];
;;   |     const b = top[1];
;;   |     top[0] = b;
;;   |     top[1] = a;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a Word)
(declare-const b Word)
(define-fun swap0 ((x Word) (y Word)) Word y)
(define-fun swap1 ((x Word) (y Word)) Word x)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (swap0 (swap0 a b) (swap1 a b)) a)
     (= (swap1 (swap0 a b) (swap1 a b)) b))))
(check-sat)
(exit)
