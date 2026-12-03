;; ==========================================================================
;; Theorem : jit_narrow_add_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For zero-extended 64-bit inputs, the low 64-bit sum and its carry form the exact 256-bit sum. The carry flag equals the carry-out bit of the 65-bit sum. A runtime-zero input leaves the other operand unchanged on this arithmetic path.
;;   Assumes the ordinary AArch64 instruction semantics, the lowerer’s narrow-operand register representation, and the caller’s mapping from EVM operators to comparisons or arithmetic.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/lower.zig:36 (add)
;;   | pub fn add(vs: *VStack, a: Limbs, b: Limbs) Error!Limbs {
;;   |     return addWith(vs, a, b, 0);
;;   | }
;; --- src/jit/lower.zig:54 (addWith)
;;   | fn addWith(vs: *VStack, a: Limbs, b: Limbs, small: u32) Error!Limbs {
;;   |     var out: Limbs = vstack.zero_limbs;
;;   |     errdefer vs.release(out);
;;   |     var carry = false;
;;   |     for (0..4) |k| {
;;   |         const x = a[k];
;;   |         const y = b[k];
;;   |         if (k == 0 and small != 0) {
;;   |             out[0] = try vs.allocOver(x, zr);
;;   |             try vs.e.addsImm(out[0], x, small);
;;   |             carry = true;
;;   |             continue;
;;   |         }
;;   |         if (!carry) {
;;   |             if (x == zr or y == zr) {
;;   |                 // Adding zero without a carry in: the limb passes through.
;;   |                 out[k] = vs.retain(if (x == zr) y else x);
;;   |                 continue;
;;   |             }
;;   |             out[k] = try vs.allocOver(x, y);
;;   |             try vs.e.adds(out[k], x, y);
;;   |             carry = true;
;;   |             continue;
;;   |         }
;;   |         out[k] = try vs.allocOver(x, y);
;;   |         if (x == zr and y == zr) {
;;   |             // 0 + 0 + carry cannot carry out.
;;   |             try vs.e.adc(out[k], zr, zr);
;;   |             carry = false;
;;   |             continue;
;;   |         }
;;   |         try vs.e.adcs(out[k], x, y);
;;   |     }
;;   |     return out;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const a0 (_ BitVec 64))
(declare-const b0 (_ BitVec 64))
(define-fun a256 () Word ((_ zero_extend 192) a0))
(define-fun b256 () Word ((_ zero_extend 192) b0))
; lower.zig addWith, small == 0, on narrow operands: adds out0, a0, b0 ; adc out1, xzr, xzr
(define-fun out0 () (_ BitVec 64) (bvadd a0 b0))
(define-fun carry () Bool (bvult out0 a0))
(define-fun out1 () (_ BitVec 64) (ite carry #x0000000000000001 #x0000000000000000))
(define-fun jitResult () Word (concat #x0000000000000000 #x0000000000000000 out1 out0))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= jitResult (bvadd a256 b256))
     (= carry (= ((_ extract 64 64) (bvadd ((_ zero_extend 1) a0) ((_ zero_extend 1) b0))) #b1))
     (=> (= b0 #x0000000000000000) (= jitResult a256))
     (=> (= a0 #x0000000000000000) (= jitResult b256)))))
(check-sat)
(exit)
