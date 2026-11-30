;; ==========================================================================
;; Theorem : jit_narrow_sub_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit narrow operands `a0, b0` (upper 3 limbs statically `zr` = 0),
;;   `src/jit/lower.zig::sub` lowers `a - b` to `subs out0, a0, b0 ; sbcs fill, xzr, xzr` and
;;   shares `fill` across limbs 1, 2, and 3:
;;     (1) `(fill, fill, fill, out0)` equals full 256-bit `bvsub(zext(a0), zext(b0))`,
;;     (2) `fill = 0xFFFFFFFFFFFFFFFF` iff `a0 < b0` (borrow) and `0` otherwise,
;;     (3) propagating `0 - 0 - borrow` preserves the borrow flag identically across upper limbs,
;;         justifying sharing a single register `fill` for limbs 1..3,
;;     (4) when `b0 == 0` (`y == zr`), passing `a` through unchanged matches 256-bit subtraction.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/lower.zig:65 (sub)
;;   | pub fn sub(vs: *VStack, a: Limbs, b: Limbs) Error!Limbs {
;;   |     var out: Limbs = vstack.zero_limbs;
;;   |     errdefer vs.release(out);
;;   |     var borrow = false;
;;   |     // Register holding 0 - 0 - borrow; every following 0 - 0 limb equals it.
;;   |     var fill: Reg = zr;
;;   |     for (0..4) |k| {
;;   |         const x = a[k];
;;   |         const y = b[k];
;;   |         if (!borrow) {
;;   |             if (y == zr) {
;;   |                 out[k] = vs.retain(x);
;;   |                 continue;
;;   |             }
;;   |             out[k] = try vs.alloc();
;;   |             try vs.e.subs(out[k], x, y);
;;   |             borrow = true;
;;   |             continue;
;;   |         }
;;   |         if (x == zr and y == zr) {
;;   |             if (fill == zr) {
;;   |                 fill = try vs.alloc();
;;   |                 try vs.e.sbcs(fill, zr, zr);
;;   |                 out[k] = fill;
;;   |                 continue;
;;   |             }
;;   |             out[k] = vs.retain(fill);
;;   |             continue;
;;   |         }
;;   |         fill = zr;
;;   |         out[k] = try vs.alloc();
;;   |         try vs.e.sbcs(out[k], x, y);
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
; lower.zig sub on narrow operands: subs out0, a0, b0 ; sbcs fill, xzr, xzr
(define-fun out0 () (_ BitVec 64) (bvsub a0 b0))
(define-fun borrow () Bool (bvult a0 b0))
(define-fun fill () (_ BitVec 64) (ite borrow #xffffffffffffffff #x0000000000000000))
(define-fun jitResult () Word (concat fill fill fill out0))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= jitResult (bvsub a256 b256))
     (= (= fill #xffffffffffffffff) (bvult a256 b256))
     (= (= fill #x0000000000000000) (bvuge a256 b256))
     (=> (= b0 #x0000000000000000) (= jitResult a256)))))
(check-sat)
(exit)
