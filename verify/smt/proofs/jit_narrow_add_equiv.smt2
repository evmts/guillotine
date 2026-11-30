;; ==========================================================================
;; Theorem : jit_narrow_add_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit narrow operands `a0, b0` (upper 3 limbs statically `zr` = 0),
;;   `src/jit/lower.zig::add` lowers `a + b` to `adds out0, a0, b0 ; adc out1, xzr, xzr` with
;;   limbs 2 and 3 left as `zr`:
;;     (1) the resulting 256-bit word `(0, 0, out1, out0)` equals full 256-bit `bvadd(zext(a0), zext(b0))`,
;;     (2) the carry into limb 1 is exact (`out1 = 1` iff `a0 + b0 >= 2^64`, else `0`), and limb 1
;;         can never carry into limb 2,
;;     (3) when either operand is statically zero (`zr`), passing the other operand through unchanged
;;         matches 256-bit addition.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/lower.zig:34 (add)
;;   | pub fn add(vs: *VStack, a: Limbs, b: Limbs) Error!Limbs {
;;   |     var out: Limbs = vstack.zero_limbs;
;;   |     errdefer vs.release(out);
;;   |     var carry = false;
;;   |     for (0..4) |k| {
;;   |         const x = a[k];
;;   |         const y = b[k];
;;   |         if (!carry) {
;;   |             if (x == zr or y == zr) {
;;   |                 // Adding zero without a carry in: the limb passes through.
;;   |                 out[k] = vs.retain(if (x == zr) y else x);
;;   |                 continue;
;;   |             }
;;   |             out[k] = try vs.alloc();
;;   |             try vs.e.adds(out[k], x, y);
;;   |             carry = true;
;;   |             continue;
;;   |         }
;;   |         out[k] = try vs.alloc();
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
; lower.zig add on narrow operands: adds out0, a0, b0 ; adc out1, xzr, xzr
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
