;; ==========================================================================
;; Theorem : jit_mapped_len_page_rounding  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL usize code lengths and every power-of-two page size from 4 KiB to 64 KiB,
;;   mappedLen(code_len, page):
;;     (1) reports OutOfMemory exactly when code_len + page - 1 exceeds maxInt(usize), so the
;;         rounding can neither wrap (ReleaseFast) nor trap (Debug/ReleaseSafe),
;;     (2) otherwise returns a multiple of the page size,
;;     (3) that is at least code_len, and less than one page above it.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/jit/jit_mem.zig:47 (mappedLen)
;;   | fn mappedLen(code_len: usize, page: usize) error{OutOfMemory}
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const len (_ BitVec 64))
(declare-const page (_ BitVec 64))
; jit_mem.zig mappedLen: std.math.add(usize, code_len, page - 1) catch return error.OutOfMemory
(define-fun sum65 () (_ BitVec 65)
  (bvadd ((_ zero_extend 1) len) ((_ zero_extend 1) (bvsub page #x0000000000000001))))
(define-fun refused () Bool (= ((_ extract 64 64) sum65) #b1))
(define-fun padded () (_ BitVec 64) ((_ extract 63 0) sum65))
; jit_mem.zig mappedLen: padded - padded % page
(define-fun mapped () (_ BitVec 64) (bvsub padded (bvurem padded page)))

;; ---- Hypotheses
; the page size is a power of two
(assert (= (bvand page (bvsub page #x0000000000000001)) #x0000000000000000))
; from 4 KiB (x86_64, AArch64 Linux)
(assert (bvuge page #x0000000000001000))
; to 64 KiB (AArch64 with large pages; macOS uses 16 KiB)
(assert (bvule page #x0000000000010000))

(check-sat)
(exit)
