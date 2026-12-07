;; ==========================================================================
;; Theorem : verified_ops_stack_push_add_top
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (top, imm): verified_ops.stackPushAddTop computes `imm +% top`,
;;   which is commutative with `top +% imm` and cancels with `bvsub(_, imm)`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:381 (stackPushAddTop)
;;   | pub inline fn stackPushAddTop(top: *u256, imm: u256) void {
;;   |     top.* = imm +% top.*;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const top Word)
(declare-const imm Word)
(define-fun res () Word (bvadd imm top))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= res (bvadd top imm))
     (= (bvsub res imm) top))))
(check-sat)
(exit)
