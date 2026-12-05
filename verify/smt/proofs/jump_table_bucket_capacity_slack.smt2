;; ==========================================================================
;; Theorem : jump_table_bucket_capacity_slack
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL jumpdest_count n in [1..2^29] and bucket capacity cap = next_pow2(max(n + n/2 + 1, 4)):
;;   cap is a power of two >= 4, cap > n + 1, and 3*n <= 2*cap (leaving at least one third of buckets
;;   unused so linear probing always terminates).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/preprocessor/dispatch_jump_table.zig:49 (bucketCapacityChecked)
;;   |         pub fn bucketCapacityChecked(jumpdest_count: usize) std.mem.Allocator.Error!usize {
;;   |             if (jumpdest_count == 0) return 0;
;;   |             const with_slack = std.math.add(usize, jumpdest_count, jumpdest_count / 2) catch return error.OutOfMemory;
;;   |             const needed = @max(std.math.add(usize, with_slack, 1) catch return error.OutOfMemory, 4);
;;   |             const cap = std.math.ceilPowerOfTwo(usize, needed) catch return error.OutOfMemory;
;;   |             // Shift is `u5` (`32 - log2(cap)`), so capacity must fit strictly under 2^32.
;;   |             if (cap > (@as(usize, 1) << 31)) return error.OutOfMemory;
;;   |             return cap;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const n (_ BitVec 64))
(declare-const cap (_ BitVec 64))
(define-fun with_slack () (_ BitVec 64) (bvadd n (bvlshr n #x0000000000000001)))
(define-fun needed0 () (_ BitVec 64) (bvadd with_slack #x0000000000000001))
(define-fun needed () (_ BitVec 64) (ite (bvugt needed0 #x0000000000000004) needed0 #x0000000000000004))

;; ---- Hypotheses
; n >= 1
(assert (bvuge n #x0000000000000001))
; n <= 2^29
(assert (bvule n #x0000000020000000))
; cap is a power of two
(assert (= (bvand cap (bvsub cap #x0000000000000001)) #x0000000000000000))
; cap >= needed
(assert (bvuge cap needed))
; cap < 2 * needed (smallest power of two >= needed)
(assert (bvult cap (bvshl needed #x0000000000000001)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvuge cap #x0000000000000004)
     (bvugt cap (bvadd n #x0000000000000001))
     (bvule (bvmul n #x0000000000000003) (bvmul cap #x0000000000000002)))))
(check-sat)
(exit)
