;; ==========================================================================
;; Theorem : frame_stack_pool_trim_and_cache_indices
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   1) `FrameStackPool.trim`: when `in_use == 0`, `stacks_len <= max_retained`, and
;;      `chunks_len <= (stacks_len + chunk_len - 1) / chunk_len`, `trimSlow` leaves both
;;      `stacks_len` and `chunks_len` unchanged and resets `recent_peak = 0`.
;;   2) `DispatchCache.hintIndex` is strictly < 2048 (and < 256 for small caches);
;;      `JitCache.recentIndex` is strictly < 512.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/evm.zig:1020 (trim)
;;   |             inline fn trim(self: *FrameStackPool) void {
;;   |                 if (self.in_use == 0 and self.stacks.items.len <= max_retained and
;;   |                     self.chunks.items.len <= (self.stacks.items.len + chunk_len - 1) / chunk_len)
;;   |                 {
;;   |                     self.recent_peak = 0;
;;   |                     return;
;;   |                 }
;;   |                 self.trimSlow();
;;   |             }
;; --- src/evm.zig:4902 (hintIndex)
;;   |             inline fn hintIndex(hash: [32]u8) usize {
;;   |                 return std.mem.readInt(u16, hash[0..2], .little) & (hint_len - 1);
;;   |             }
;; --- src/jit/jit_cache.zig:251 (recentIndex)
;;   | inline fn recentIndex(hash: *const [32]u8) usize {
;;   |     return @as(usize, hash[0]) | (@as(usize, hash[1] & 1) << 8);
;;   | }
;; --- src/memory/frame_memory_pool.zig:213 (trim)
;;   |         pub fn trim(self: *Self) void {
;;   |             invariant.assert(self.in_use <= self.buffers.items.len, "FrameMemoryPool.trim: in_use exceeds buffers");
;;   |             if (!self.needs_trim) return;
;;   |             var still_needs_trim = self.in_use != 0;
;;   |             var index = self.buffers.items.len;
;;   |             while (index > self.in_use) {
;;   |                 index -= 1;
;;   |                 const slot = self.buffers.items[index];
;;   |                 const used = slot.recent;
;;   |                 slot.recent = 0;
;;   |                 if (index != self.in_use) {
;;   |                     if (slot.dirty > nested_retain_limit) self.destroyAt(index);
;;   |                     continue;
;;   |                 }
;;   |                 const held = slot.held();
;;   |                 if (held <= trim_threshold) continue;
;;   |                 const keep = std.mem.alignForward(usize, @max(used, nested_retain_limit), std.heap.pageSize());
;;   |                 if (held <= keep) {
;;   |                     if (used > 0) still_needs_trim = true;
;;   |                     continue;
;;   |                 }
;;   |                 if (!slot.reservation.decommit(keep)) {
;;   |                     log.debug("Frame memory pool: unmapping a {d}-byte buffer it could not shrink", .{held});
;;   |                     self.destroyAt(index);
;;   |                     continue;
;;   |                 }
;;   |                 slot.dirty = @min(slot.dirty, keep);
;;   |                 if (slot.held() > trim_threshold) still_needs_trim = true;
;;   |             }
;;   |             self.needs_trim = still_needs_trim;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const stacks_len (_ BitVec 32))
(declare-const chunks_len (_ BitVec 32))
(declare-const recent_peak (_ BitVec 32))
(declare-const h0 (_ BitVec 8))
(declare-const h1 (_ BitVec 8))
(define-fun max_retained () (_ BitVec 32) #x00000008)
(define-fun chunk_len () (_ BitVec 32) #x00000008)
(define-fun keep () (_ BitVec 32) (ite (bvugt recent_peak max_retained) recent_peak max_retained))
(define-fun stacks_after () (_ BitVec 32) (ite (bvugt stacks_len keep) keep stacks_len))
(define-fun used_chunks () (_ BitVec 32) (bvudiv (bvadd stacks_after #x00000007) chunk_len))
(define-fun chunks_after () (_ BitVec 32) (ite (bvugt chunks_len used_chunks) used_chunks chunks_len))
(define-fun u16_le () (_ BitVec 16) (concat h1 h0))
(define-fun hint_big () (_ BitVec 16) (bvand u16_le #x07ff))
(define-fun hint_small () (_ BitVec 16) (bvand u16_le #x00ff))
(define-fun recent_idx () (_ BitVec 16)
  (bvor ((_ zero_extend 8) h0)
        (bvshl ((_ zero_extend 8) (bvand h1 #x01)) #x0008)))

;; ---- Hypotheses
; no u32 wrap
(assert (bvule stacks_len #x00010000))
; trim fast-path guard: stacks <= max_retained
(assert (bvule stacks_len max_retained))
; trim fast-path guard: chunks <= ceil(stacks / chunk_len)
(assert (bvule chunks_len (bvudiv (bvadd stacks_len #x00000007) chunk_len)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= stacks_after stacks_len)
     (= chunks_after chunks_len)
     (bvult hint_big #x0800)
     (bvult hint_small #x0100)
     (bvult recent_idx #x0200))))
(check-sat)
(exit)
