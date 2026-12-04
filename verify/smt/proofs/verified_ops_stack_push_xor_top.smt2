;; ==========================================================================
;; Theorem : verified_ops_stack_push_xor_top
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (top, imm): verified_ops.stackPushXorTop is commutative,
;;   self-inverse (applying twice restores `top`), and cancels `top ^ top == 0`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:393 (stackPushXorTop)
;;   | pub inline fn stackPushXorTop(top: *u256, imm: u256) void {
;;   |     top.* = imm ^ top.*;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const top Word)
(declare-const imm Word)
(define-fun xorTop ((t Word) (c Word)) Word (bvxor c t))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (xorTop top imm) (bvxor top imm))
     (= (xorTop (xorTop top imm) imm) top)
     (= (xorTop top top) #x0000000000000000000000000000000000000000000000000000000000000000))))
(check-sat)
(exit)
