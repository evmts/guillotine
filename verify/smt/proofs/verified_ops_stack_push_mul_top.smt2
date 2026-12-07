;; ==========================================================================
;; Theorem : verified_ops_stack_push_mul_top
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (top, imm): verified_ops.stackPushMulTop computes `imm *% top`
;;   with identity 1 and annihilator 0.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:391 (stackPushMulTop)
;;   | pub inline fn stackPushMulTop(top: *u256, imm: u256) void {
;;   |     top.* = imm *% top.*;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const top Word)
(declare-const imm Word)
(define-fun mulTop ((t Word) (c Word)) Word (bvmul c t))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (mulTop top imm) (bvmul top imm))
     (= (mulTop top #x0000000000000000000000000000000000000000000000000000000000000001) top)
     (= (mulTop top #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000000))))
(check-sat)
(exit)
