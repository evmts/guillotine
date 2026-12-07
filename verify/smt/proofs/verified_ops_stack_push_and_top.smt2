;; ==========================================================================
;; Theorem : verified_ops_stack_push_and_top
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (top, imm): verified_ops.stackPushAndTop is commutative,
;;   idempotent when applied twice with the same mask, and absorbs 0 and all-ones.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:396 (stackPushAndTop)
;;   | pub inline fn stackPushAndTop(top: *u256, imm: u256) void {
;;   |     top.* = imm & top.*;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const top Word)
(declare-const imm Word)
(define-fun andTop ((t Word) (c Word)) Word (bvand c t))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (andTop top imm) (bvand top imm))
     (= (andTop (andTop top imm) imm) (andTop top imm))
     (= (andTop top #x0000000000000000000000000000000000000000000000000000000000000000) #x0000000000000000000000000000000000000000000000000000000000000000)
     (= (andTop top #xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff) top))))
(check-sat)
(exit)
