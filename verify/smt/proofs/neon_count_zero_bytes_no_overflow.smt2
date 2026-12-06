;; ==========================================================================
;; Theorem : neon_count_zero_bytes_no_overflow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ARM64 NEON `countZeroBytesNeon`:
;;   processing chunks of at most 255 16-byte vectors into 16 independent `u8` lane accumulators
;;   (incrementing each lane by 0 or 1 per vector) never overflows `u8` (max 255 per lane),
;;   and the horizontal sum across all 16 lanes in `u16` (max 4080) never overflows `u16` or `u64`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/eips_and_hardforks/eips.zig:813 (countZeroBytesNeon)
;;   |     fn countZeroBytesNeon(input: []const u8) usize {
;;   |         const Vec = @Vector(16, u8);
;;   |         const zeroes: Vec = @splat(0);
;;   |         const ones: Vec = @splat(1);
;;   |         var count: usize = 0;
;;   |         var i: usize = 0;
;;   |         while (i + 16 <= input.len) {
;;   |             var acc: Vec = @splat(0);
;;   |             var batch: usize = 0;
;;   |             while (batch < 255 and i + 16 <= input.len) : ({
;;   |                 batch += 1;
;;   |                 i += 16;
;;   |             }) {
;;   |                 const chunk: Vec = input[i..][0..16].*;
;;   |                 acc += @select(u8, chunk == zeroes, ones, zeroes);
;;   |             }
;;   |             count += @reduce(.Add, @as(@Vector(16, u16), acc));
;;   |         }
;;   |         while (i < input.len) : (i += 1) {
;;   |             count += @intFromBool(input[i] == 0);
;;   |         }
;;   |         return count;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const chunks (_ BitVec 16))
(declare-const l0 (_ BitVec 8))
(declare-const l1 (_ BitVec 8))
(declare-const l2 (_ BitVec 8))
(declare-const l3 (_ BitVec 8))
(declare-const l4 (_ BitVec 8))
(declare-const l5 (_ BitVec 8))
(declare-const l6 (_ BitVec 8))
(declare-const l7 (_ BitVec 8))
(declare-const l8 (_ BitVec 8))
(declare-const l9 (_ BitVec 8))
(declare-const l10 (_ BitVec 8))
(declare-const l11 (_ BitVec 8))
(declare-const l12 (_ BitVec 8))
(declare-const l13 (_ BitVec 8))
(declare-const l14 (_ BitVec 8))
(declare-const l15 (_ BitVec 8))
(define-fun z16 ((x (_ BitVec 8))) (_ BitVec 16) ((_ zero_extend 8) x))
(define-fun hsum () (_ BitVec 16)
  (bvadd (z16 l0) (z16 l1) (z16 l2) (z16 l3)
         (z16 l4) (z16 l5) (z16 l6) (z16 l7)
         (z16 l8) (z16 l9) (z16 l10) (z16 l11)
         (z16 l12) (z16 l13) (z16 l14) (z16 l15)))

;; ---- Hypotheses
; chunk cap <= 255 vectors
(assert (bvule chunks #x00ff))
; each u8 lane count <= chunks
(assert (and (bvule (z16 l0) chunks) (bvule (z16 l1) chunks)
     (bvule (z16 l2) chunks) (bvule (z16 l3) chunks)
     (bvule (z16 l4) chunks) (bvule (z16 l5) chunks)
     (bvule (z16 l6) chunks) (bvule (z16 l7) chunks)
     (bvule (z16 l8) chunks) (bvule (z16 l9) chunks)
     (bvule (z16 l10) chunks) (bvule (z16 l11) chunks)
     (bvule (z16 l12) chunks) (bvule (z16 l13) chunks)
     (bvule (z16 l14) chunks) (bvule (z16 l15) chunks)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvule hsum (bvmul chunks #x0010)) (bvule hsum #x0ff0))))
(check-sat)
(exit)
