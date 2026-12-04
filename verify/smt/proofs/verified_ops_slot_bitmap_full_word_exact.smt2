;; ==========================================================================
;; Theorem : verified_ops_slot_bitmap_full_word_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 slot_count <= 2^58, word_index <= 2^50, and bit index b in [0..63]:
;;   bit b of `slotBitmapFullWord(slot_count, word_index)` is 1 iff `word_index * 64 + b < slot_count`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:520 (slotBitmapFullWord)
;;   | pub inline fn slotBitmapFullWord(slot_count: usize, word_index: usize) u64 {
;;   |     const first = word_index * 64;
;;   |     if (slot_count <= first) return 0;
;;   |     const in_word = slot_count - first;
;;   |     if (in_word >= 64) return ~@as(u64, 0);
;;   |     return (@as(u64, 1) << @as(u6, @intCast(in_word))) - 1;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const slot_count (_ BitVec 64))
(declare-const word_index (_ BitVec 64))
(declare-const b (_ BitVec 6))
(define-fun b64 () (_ BitVec 64) ((_ zero_extend 58) b))
(define-fun first () (_ BitVec 64) (bvmul word_index #x0000000000000040))
(define-fun in_word () (_ BitVec 64) (bvsub slot_count first))
(define-fun fullWord () (_ BitVec 64)
  (ite (bvule slot_count first) #x0000000000000000
  (ite (bvuge in_word #x0000000000000040) #xffffffffffffffff
    (bvsub (bvshl #x0000000000000001 in_word) #x0000000000000001))))
(define-fun bitSet () Bool (not (= (bvand fullWord (bvshl #x0000000000000001 b64)) #x0000000000000000)))

;; ---- Hypotheses
; word_index * 64 does not overflow
(assert (bvule word_index #x0003ffffffffffff))
; slot_count fits without overflow
(assert (bvule slot_count #x03ffffffffffffff))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= bitSet (bvult (bvadd first b64) slot_count))))
(check-sat)
(exit)
