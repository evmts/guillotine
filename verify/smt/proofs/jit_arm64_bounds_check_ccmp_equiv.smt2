;; ==========================================================================
;; Theorem : jit_arm64_bounds_check_ccmp_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit offsets `offset = (l0, l1, l2, l3)`, 64-bit buffer lengths `len`,
;;   and access widths `1 <= width <= 4095`, the single-branch ARM64 `ccmp` chain in
;;   `src/jit/fast_paths.zig:emitLimbBoundsBranch` takes the slow path iff `offset + width > len`
;;   in exact unbounded 257-bit arithmetic (for both `width == 1` and `width > 1`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/fast_paths.zig:140 (emitLimbBoundsBranch)
;;   | fn emitLimbBoundsBranch(cg: *Codegen, limbs: [4]Reg, width: u32, slow: Label) Error!void {
;;   |     const e = &cg.e;
;;   |     // Collect distinct non-zero upper limbs to verify `limbs[1..3] == 0`.
;;   |     var highs: [3]Reg = undefined;
;;   |     var n_high: usize = 0;
;;   |     for ([3]Reg{ limbs[1], limbs[2], limbs[3] }) |r| {
;;   |         if (r == zr) continue;
;;   |         var dup = false;
;;   |         for (highs[0..n_high]) |prev| {
;;   |             if (prev == r) {
;;   |                 dup = true;
;;   |                 break;
;;   |             }
;;   |         }
;;   |         if (!dup) {
;;   |             highs[n_high] = r;
;;   |             n_high += 1;
;;   |         }
;;   |     }
;;   |     if (width == 1) {
;;   |         try e.cmp(limbs[0], T.a);
;;   |         if (n_high == 0) return cg.bcond(.hs, slow);
;;   |         try e.ccmp(highs[0], zr, 0b0000, .lo);
;;   |         for (highs[1..n_high]) |r| try e.ccmp(r, zr, 0b0000, .eq);
;;   |         return cg.bcond(.ne, slow);
;;   |     }
;;   |     // offset <= length - width, checking both `length >= width` (.hs) and
;;   |     // `limbs[0] <= length - width` (.ls) via one `ccmp` (nzcv = 0b0010 sets
;;   |     // C=1, Z=0 so .hi is true / .ls is false whenever `length < width`).
;;   |     try e.subsImm(T.a, T.a, width);
;;   |     try e.ccmp(limbs[0], T.a, 0b0010, .hs);
;;   |     if (n_high == 0) return cg.bcond(.hi, slow);
;;   |     try e.ccmp(highs[0], zr, 0b0000, .ls);
;;   |     for (highs[1..n_high]) |r| try e.ccmp(r, zr, 0b0000, .eq);
;;   |     try cg.bcond(.ne, slow);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const l0 (_ BitVec 64))
(declare-const l1 (_ BitVec 64))
(declare-const l2 (_ BitVec 64))
(declare-const l3 (_ BitVec 64))
(declare-const len (_ BitVec 64))
(declare-const width (_ BitVec 64))
(define-fun offset257 () (_ BitVec 257) (concat #b0 l3 l2 l1 l0))
(define-fun len257 () (_ BitVec 257) ((_ zero_extend 193) len))
(define-fun width257 () (_ BitVec 257) ((_ zero_extend 193) width))
(define-fun ref_ok () Bool (bvule (bvadd offset257 width257) len257))
; width > 1 path: subs len, width; ccmp l0, len-width, #0b0010, hs; ccmp l1..l3, 0, #0, ls/eq
(define-fun hs_subs () Bool (bvuge len width))
(define-fun rem_len () (_ BitVec 64) (bvsub len width))
(define-fun ccmp_c () Bool (ite hs_subs (bvuge l0 rem_len) true))
(define-fun ccmp_z () Bool (ite hs_subs (= l0 rem_len) false))
(define-fun ls_after () Bool (or (not ccmp_c) ccmp_z))
(define-fun z_l1 () Bool (and ls_after (= l1 #x0000000000000000)))
(define-fun z_l2 () Bool (and z_l1 (= l2 #x0000000000000000)))
(define-fun z_l3 () Bool (and z_l2 (= l3 #x0000000000000000)))
; width == 1 path: cmp l0, len; ccmp l1, 0, #0, lo; ccmp l2..l3, 0, #0, eq
(define-fun w1_ok () Bool
  (and (bvult l0 len) (= l1 #x0000000000000000) (= l2 #x0000000000000000) (= l3 #x0000000000000000)))

;; ---- Hypotheses
; 1 <= width <= 4095
(assert (and (bvuge width #x0000000000000001) (bvule width #x0000000000000fff)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= z_l3 ref_ok)
     (=> (= width #x0000000000000001) (= w1_ok ref_ok)))))
(check-sat)
(exit)
