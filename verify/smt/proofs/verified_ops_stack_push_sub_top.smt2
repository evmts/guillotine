;; ==========================================================================
;; Theorem : verified_ops_stack_push_sub_top
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (top, imm): verified_ops.stackPushSubTop computes `imm -% top`
;;   (matching EVM stack order where PUSH puts `imm` on top) and is an involution for fixed `imm`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:378 (stackPushSubTop)
;;   | pub inline fn stackPushSubTop(top: *u256, imm: u256) void {
;;   |     top.* = imm -% top.*;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const top Word)
(declare-const imm Word)
(define-fun subTop ((t Word) (c Word)) Word (bvsub c t))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (subTop (subTop top imm) imm) top)
     (= (subTop top top) #x0000000000000000000000000000000000000000000000000000000000000000))))
(check-sat)
(exit)
