;; ==========================================================================
;; Theorem : verified_ops_slot_bitmap_take_release
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL u64 words and slot indices s1, s2: slotBitmapTake clears only bit `s1 % 64`,
;;   slotBitmapRelease sets only bit `s1 % 64`, distinct bits mod 64 do not interfere, and take/release
;;   are idempotent.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/core/verified_ops.zig:496 (slotBitmapMask)
;;   | pub inline fn slotBitmapMask(slot: usize) u64 {
;;   |     return @as(u64, 1) << @as(u6, @truncate(slot));
;;   | }
;; --- src/core/verified_ops.zig:508 (slotBitmapTake)
;;   | pub inline fn slotBitmapTake(word: u64, slot: usize) u64 {
;;   |     return word & ~slotBitmapMask(slot);
;;   | }
;; --- src/core/verified_ops.zig:513 (slotBitmapRelease)
;;   | pub inline fn slotBitmapRelease(word: u64, slot: usize) u64 {
;;   |     return word | slotBitmapMask(slot);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const word (_ BitVec 64))
(declare-const s1 (_ BitVec 6))
(declare-const s2 (_ BitVec 6))
(define-fun mask ((s (_ BitVec 6))) (_ BitVec 64) (bvshl #x0000000000000001 ((_ zero_extend 58) s)))
(define-fun take ((w (_ BitVec 64)) (s (_ BitVec 6))) (_ BitVec 64) (bvand w (bvnot (mask s))))
(define-fun release ((w (_ BitVec 64)) (s (_ BitVec 6))) (_ BitVec 64) (bvor w (mask s)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (bvand (take word s1) (mask s1)) #x0000000000000000)
     (= (bvand (release word s1) (mask s1)) (mask s1))
     (= (take (take word s1) s1) (take word s1))
     (= (release (release word s1) s1) (release word s1))
     (=> (not (= s1 s2))
         (and (= (bvand (take word s1) (mask s2)) (bvand word (mask s2)))
              (= (bvand (release word s1) (mask s2)) (bvand word (mask s2))))))))
(check-sat)
(exit)
