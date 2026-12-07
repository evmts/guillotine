;; ==========================================================================
;; Theorem : jit_exec_slab_bump_and_refcount_safety  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL slab bump states (used <= slab_size = 2 MiB, used aligned to slot_align in {64, 4096}),
;;   code_len in [1..512 KiB], and live refcount:
;;   1) aligned bump allocation `used' = used + alignUp(code_len, slot_align)` when `<= slab_size`
;;      preserves alignment, stays in [0..slab_size], and never overlaps [0..used);
;;   2) ExecSlab.release/retire never destroys a slab while live > 0 (zero use-after-free).
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/jit/jit_mem.zig:121 (release)
;;   |     fn release(self: *ExecSlab) void {
;;   |         self.live -= 1;
;;   |         if (self.live == 0 and self.retired) self.destroy();
;;   |     }
;; --- src/jit/jit_mem.zig:126 (retire)
;;   |     fn retire(self: *ExecSlab) void {
;;   |         if (self.write_bytes) |rw| {
;;   |             std.posix.munmap(rw);
;;   |             self.write_bytes = null;
;;   |         }
;;   |         self.retired = true;
;;   |         if (self.live == 0) self.destroy();
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const used (_ BitVec 64))
(declare-const code_len (_ BitVec 64))
(declare-const slot_align (_ BitVec 64))
(declare-const live (_ BitVec 64))
(declare-const retired Bool)
(define-fun slab_size () (_ BitVec 64) #x0000000000200000)
(define-fun align_mask () (_ BitVec 64) (bvsub slot_align #x0000000000000001))
(define-fun aligned_len () (_ BitVec 64)
  (bvand (bvadd code_len align_mask) (bvnot align_mask)))
(define-fun next_used () (_ BitVec 64) (bvadd used aligned_len))
(define-fun fits () Bool (bvule next_used slab_size))
(define-fun live_after_release () (_ BitVec 64) (bvsub live #x0000000000000001))
(define-fun release_destroys () Bool (and (= live_after_release #x0000000000000000) retired))

;; ---- Hypotheses
; slot_align is 64 (x86_64 and aarch64) or 4096
(assert (or (= slot_align #x0000000000000040) (= slot_align #x0000000000001000)))
; used <= slab_size and aligned
(assert (and (bvule used slab_size) (= (bvand used align_mask) #x0000000000000000)))
; 1 <= code_len <= 512 KiB
(assert (and (bvuge code_len #x0000000000000001) (bvule code_len #x0000000000080000)))
; live >= 1 for release
(assert (bvuge live #x0000000000000001))

(check-sat)
(exit)
