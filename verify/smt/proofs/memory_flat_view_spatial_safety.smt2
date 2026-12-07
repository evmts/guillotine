;; ==========================================================================
;; Theorem : memory_flat_view_spatial_safety
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit items_len, capacity, checkpoint, and 256-bit offset:
;;   given items_len <= capacity and flat_len == (items_len <= checkpoint ? 0 : items_len - checkpoint)
;;   (memory.zig `sync`), passing `word_in_bounds(offset)` guarantees
;;   `checkpoint + offset + 32 <= items_len <= capacity` with zero integer wrap,
;;   and passing `byte_in_bounds(offset)` guarantees `checkpoint + offset < items_len <= capacity`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/memory/memory.zig:124 (sync)
;;   |         inline fn sync(self: *Self) void {
;;   |             if (comptime !is_flat) return;
;;   |             const items = self.buffer_ptr.items;
;;   |             const checkpoint_usize = @as(usize, self.checkpoint);
;;   |             if (items.len <= checkpoint_usize) {
;;   |                 // No byte is addressable, so `data` is never dereferenced.
;;   |                 self.flat = .{ .data = items.ptr, .len = 0 };
;;   |                 return;
;;   |             }
;;   |             self.flat = .{ .data = items.ptr + checkpoint_usize, .len = items.len - checkpoint_usize };
;;   |         }
;; --- src/memory/memory.zig:576 (word_in_bounds)
;;   |         pub inline fn word_in_bounds(self: *const Self, offset: u256) bool {
;;   |             if (comptime is_flat) return offset < self.flat.len -| (WORD_SIZE - 1);
;;   |             const items = self.buffer_ptr.*.items;
;;   |             const checkpoint_usize = @as(usize, self.checkpoint);
;;   |             if (items.len < checkpoint_usize + WORD_SIZE) return false;
;;   |             return offset <= items.len - checkpoint_usize - WORD_SIZE;
;;   |         }
;; --- src/memory/memory.zig:595 (byte_in_bounds)
;;   |         pub inline fn byte_in_bounds(self: *const Self, offset: u256) bool {
;;   |             if (comptime is_flat) return offset < self.flat.len;
;;   |             const items = self.buffer_ptr.*.items;
;;   |             const checkpoint_usize = @as(usize, self.checkpoint);
;;   |             if (items.len <= checkpoint_usize) return false;
;;   |             return offset < items.len - checkpoint_usize;
;;   |         }
;; --- src/memory/memory.zig:295 (growWithinCapacityForWordWrite)
;;   |         pub inline fn growWithinCapacityForWordWrite(self: *Self, offset: usize) bool {
;;   |             if (comptime !is_flat) return false;
;;   |             if (self.checkpoint != 0) return false;
;;   |             const end, const overflow = @addWithOverflow(offset, WORD_SIZE);
;;   |             if (overflow != 0 or end > MEMORY_LIMIT) return false;
;;   |             const rounded, const round_ov = @addWithOverflow(end, WORD_MASK);
;;   |             if (round_ov != 0) return false;
;;   |             const new_len = rounded & ~@as(usize, WORD_MASK);
;;   |             if (new_len > MEMORY_LIMIT or new_len > self.buffer_ptr.capacity) return false;
;;   |             const old_len = self.flat.len;
;;   |             if (new_len > old_len) {
;;   |                 const data = self.flat.data;
;;   |                 const hz = self.zeroHorizon(new_len);
;;   |                 const gap_end = @min(offset, hz);
;;   |                 if (gap_end > old_len) {
;;   |                     const gap = gap_end - old_len;
;;   |                     if (gap == 32) {
;;   |                         @memset(data[old_len..][0..32], 0);
;;   |                     } else if (gap == 64) {
;;   |                         @memset(data[old_len..][0..64], 0);
;;   |                     } else {
;;   |                         @memset(data[old_len..gap_end], 0);
;;   |                     }
;;   |                 }
;;   |                 if (end < hz) @memset(data[end..hz], 0);
;;   |                 self.buffer_ptr.items.len = new_len;
;;   |                 self.flat.len = new_len;
;;   |             }
;;   |             return true;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const items_len (_ BitVec 64))
(declare-const capacity (_ BitVec 64))
(declare-const checkpoint (_ BitVec 32))
(declare-const offset Word)
(define-fun cp64 () (_ BitVec 64) ((_ zero_extend 32) checkpoint))
(define-fun flat_len () (_ BitVec 64)
  (ite (bvule items_len cp64) #x0000000000000000 (bvsub items_len cp64)))
(define-fun off_fits64 () Bool (= ((_ extract 255 64) offset) #x000000000000000000000000000000000000000000000000))
(define-fun off64 () (_ BitVec 64) ((_ extract 63 0) offset))
(define-fun word_in_bounds () Bool
  (and off_fits64 (bvuge flat_len #x0000000000000020) (bvule off64 (bvsub flat_len #x0000000000000020))))
(define-fun byte_in_bounds () Bool
  (and off_fits64 (bvult off64 flat_len)))

;; ---- Hypotheses
; items_len <= capacity
(assert (bvule items_len capacity))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> word_in_bounds
         (and (bvule (bvadd ((_ zero_extend 1) cp64) (bvadd ((_ zero_extend 1) off64) #b00000000000000000000000000000000000000000000000000000000000100000))
                     ((_ zero_extend 1) items_len))
              (bvule (bvadd cp64 (bvadd off64 #x0000000000000020)) capacity)))
     (=> byte_in_bounds
         (and (bvult (bvadd ((_ zero_extend 1) cp64) ((_ zero_extend 1) off64))
                     ((_ zero_extend 1) items_len))
              (bvult (bvadd cp64 off64) capacity))))))
(check-sat)
(exit)
