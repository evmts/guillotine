;; ==========================================================================
;; Theorem : block_schedule_bucket_rehash_and_load_factor
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL power-of-2 bucket capacities `cap = 2^k` (`k in 4..31`) and `ready` count:
;;   1) When `(ready + 1) * 2 <= cap`, inserting one more entry leaves at least half the buckets empty
;;      (`ready + 1 <= cap / 2 < cap`), guaranteeing linear-probe termination in `insertAssumeCapacity`;
;;   2) The Fibonacci hash shift `shift = 32 - k` maps any 32-bit `pc` to `((pc * 0x9E3779B1) >> shift) < cap`,
;;      and `(index + 1) & (cap - 1) < cap` never goes out of bounds.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/frame/block_schedule.zig:279 (reserveBucket)
;;   |         fn reserveBucket(self: *Self) Error!void {
;;   |             if ((@as(usize, self.ready) + 1) * 2 <= self.buckets.len) return;
;;   |             const initial: usize = if (self.code_len >= 4096) 64 else if (self.code_len >= 1024) 32 else 16;
;;   |             const doubled = std.math.mul(usize, self.buckets.len, 2) catch return error.AllocationError;
;;   |             const capacity = @max(initial, doubled);
;;   |             if (capacity > (@as(usize, 1) << 31)) return error.AllocationError;
;;   |             const grown = self.allocator.alloc(Bucket, capacity) catch return error.AllocationError;
;;   |             @memset(grown, .{ .pc = empty_pc, .jump_pc = empty_pc, .cursor = null });
;;   |             const shift: u5 = @intCast(32 - @as(u6, @intCast(@ctz(capacity))));
;;   |             // Insert JUMPDEST blocks first so they claim their home slots cleanly.
;;   |             for (self.buckets) |bucket| {
;;   |                 if (bucket.pc != empty_pc and bucket.jump_pc != empty_pc) insertAssumeCapacity(grown, shift, bucket);
;;   |             }
;;   |             for (self.buckets) |bucket| {
;;   |                 if (bucket.pc != empty_pc and bucket.jump_pc == empty_pc) insertAssumeCapacity(grown, shift, bucket);
;;   |             }
;;   |             self.retained += std.mem.sliceAsBytes(grown).len - std.mem.sliceAsBytes(self.buckets).len;
;;   |             self.allocator.free(self.buckets);
;;   |             self.buckets = grown;
;;   |             self.shift = shift;
;;   |         }
;; --- src/frame/block_schedule.zig:262 (insertAssumeCapacity)
;;   |         fn insertAssumeCapacity(buckets: []Bucket, shift: u5, entry: Bucket) void {
;;   |             const mask = buckets.len - 1;
;;   |             var index: usize = @intCast((entry.pc *% hash_mult) >> shift);
;;   |             var placing = entry;
;;   |             // Prioritize JUMPDEST blocks for their home slot by pushing any
;;   |             // non-JUMPDEST block occupying it forward along the probe chain.
;;   |             if (placing.jump_pc != empty_pc and buckets[index].pc != empty_pc and buckets[index].jump_pc == empty_pc) {
;;   |                 const displaced = buckets[index];
;;   |                 buckets[index] = placing;
;;   |                 placing = displaced;
;;   |                 index = (index + 1) & mask;
;;   |             }
;;   |             while (buckets[index].pc != empty_pc) index = (index + 1) & mask;
;;   |             buckets[index] = placing;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const pc (_ BitVec 32))
(declare-const k (_ BitVec 32))
(declare-const ready (_ BitVec 64))
(define-fun cap32 () (_ BitVec 32) (bvshl #x00000001 k))
(define-fun cap64 () (_ BitVec 64) ((_ zero_extend 32) cap32))
(define-fun shift () (_ BitVec 32) (bvsub #x00000020 k))
(define-fun idx () (_ BitVec 32) (bvlshr (bvmul pc #x9e3779b1) shift))
(define-fun mask () (_ BitVec 32) (bvsub cap32 #x00000001))
(define-fun next_idx () (_ BitVec 32) (bvand (bvadd idx #x00000001) mask))

;; ---- Hypotheses
; power-of-2 exponent k in 4..31
(assert (and (bvuge k #x00000004) (bvule k #x0000001f)))
; load factor <= 50%
(assert (and (bvult ready #x0000000080000000) (bvule (bvmul (bvadd ready #x0000000000000001) #x0000000000000002) cap64)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult (bvadd ready #x0000000000000001) cap64)
     (bvult idx cap32)
     (bvult next_idx cap32))))
(check-sat)
(exit)
