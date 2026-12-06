;; ==========================================================================
;; Theorem : jit_cache_home_slot_in_range
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit tags and every slot count 2^k the cache can allocate (k from 2 to 31:
;;   at least 4 slots, at most 2 * max_capacity), the first probe slot
;;   (tag *% 0xD6E8FEB86659FD93) >> (64 - k) is below the slot count, and the shift 64 - k
;;   fits the u6 the cache stores. Every index into `slots` and `tags` starts in range.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/jit_cache.zig:308 (home)
;;   |         fn home(self: *const Self, tag: u64) usize {
;;   |             return @intCast((tag *% 0xD6E8_FEB8_6659_FD93) >> self.home_shift);
;;   |         }
;; --- src/jit/jit_cache.zig:225 (init)
;;   |         pub fn init(allocator: std.mem.Allocator, config: Config) error{ InvalidConfig, OutOfMemory }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const tag (_ BitVec 64))
(declare-const k (_ BitVec 64))
(define-fun slotCount () (_ BitVec 64) (bvshl #x0000000000000001 k))
; jit_cache.zig init: home_shift = 64 - log2(slot_count)
(define-fun homeShift () (_ BitVec 64) (bvsub #x0000000000000040 k))
; jit_cache.zig home: (tag *% 0xD6E8_FEB8_6659_FD93) >> self.home_shift
(define-fun home () (_ BitVec 64) (bvlshr (bvmul tag #xd6e8feb86659fd93) homeShift))

;; ---- Hypotheses
; init allocates at least 4 slots
(assert (bvuge k #x0000000000000002))
; init refuses capacities above 2^30, so at most 2^31 slots
(assert (bvule k #x000000000000001f))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult home slotCount)
     (bvule homeShift #x000000000000003f))))
(check-sat)
(exit)
