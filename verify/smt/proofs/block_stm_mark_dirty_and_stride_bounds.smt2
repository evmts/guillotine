;; ==========================================================================
;; Theorem : block_stm_mark_dirty_and_stride_bounds
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   1) In block/scheduler.zig markDirty: `~(own | (own - 1))` where `own = 1 << (index % 64)`
;;      has bit j set iff j > index % 64.
;;   2) In block/mv_memory.zig reset: `stride = (rows + 63) / 64` guarantees
;;      `tx_idx / 64 < stride` for all `tx_idx < rows` (and `rows <= stride * 64 < rows + 64`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/block/scheduler.zig:331 (markDirty)
;;   |         fn markDirty(self: *Self, index: u32, mask: []const u64) void {
;;   |             const first = index / 64;
;;   |             const own = @as(u64, 1) << @intCast(index % 64);
;;   |             for (self.dirty[first..], self.alarms[first..], mask[first..], first..) |*word, *alarm, readers, at| {
;;   |                 // Rows below `index` never read what it publishes.
;;   |                 const above = if (at == first) readers & ~(own | (own - 1)) else readers;
;;   |                 if (above != 0) _ = alarm.fetchOr(above, .seq_cst);
;;   |                 const bits = if (at == first) above | own else above;
;;   |                 if (bits != 0) _ = word.fetchOr(bits, .seq_cst);
;;   |             }
;;   |             _ = self.decreases.fetchAdd(1, .seq_cst);
;;   |             self.notify();
;;   |         }
;; --- src/block/mv_memory.zig:287 (reset)
;;   |     pub fn reset(self: *MVMemory, rows: usize) !void {
;;   |         const padded = std.math.add(usize, rows, 63) catch return error.OutOfMemory;
;;   |         const stride = padded / 64;
;;   |         const needed = std.math.mul(usize, stride, reader_columns) catch return error.OutOfMemory;
;;   |         if (self.readers.len < needed) {
;;   |             const grown = try self.allocator.alloc(std.atomic.Value(u64), needed);
;;   |             self.allocator.free(self.readers);
;;   |             self.readers = grown;
;;   |         }
;;   |         if (self.reward_writers.len < stride) {
;;   |             const grown = try self.allocator.alloc(std.atomic.Value(u64), stride);
;;   |             self.allocator.free(self.reward_writers);
;;   |             self.reward_writers = grown;
;;   |         }
;;   |         if (self.storage_key_writers.len < stride) {
;;   |             const grown = try self.allocator.alloc(std.atomic.Value(u64), stride);
;;   |             self.allocator.free(self.storage_key_writers);
;;   |             self.storage_key_writers = grown;
;;   |         }
;;   |         self.stride = stride;
;;   |         @memset(self.readers[0..needed], .init(0));
;;   |         @memset(self.reward_writers[0..stride], .init(0));
;;   |         @memset(self.storage_key_writers[0..stride], .init(0));
;;   |         for (&self.shards) |*part| {
;;   |             if (part.histories.count() != 0) part.histories.clearRetainingCapacity();
;;   |             if (part.arena.state.used_list != null) _ = part.arena.reset(.retain_capacity);
;;   |         }
;;   |         for (&self.filter) |*word| word.store(0, .monotonic);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const index (_ BitVec 32))
(declare-const j (_ BitVec 6))
(define-fun idx_mod () (_ BitVec 6) ((_ extract 5 0) index))
(define-fun own () (_ BitVec 64) (bvshl #x0000000000000001 ((_ zero_extend 58) idx_mod)))
(define-fun above_mask () (_ BitVec 64) (bvnot (bvor own (bvsub own #x0000000000000001))))
(define-fun j_bit () (_ BitVec 64) (bvshl #x0000000000000001 ((_ zero_extend 58) j)))
(define-fun bit_set () Bool (not (= (bvand above_mask j_bit) #x0000000000000000)))

(declare-const rows (_ BitVec 64))
(declare-const tx_idx (_ BitVec 64))
(define-fun stride () (_ BitVec 64) (bvlshr (bvadd rows #x000000000000003f) #x0000000000000006))
(define-fun cap_rows () (_ BitVec 64) (bvshl stride #x0000000000000006))

;; ---- Hypotheses
; rows + 63 does not overflow u64
(assert (bvule rows #xffffffffffffffc0))
; tx_idx < rows
(assert (bvult tx_idx rows))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= bit_set (bvugt j idx_mod))
     (bvult (bvlshr tx_idx #x0000000000000006) stride)
     (bvule rows cap_rows)
     (bvult (bvsub cap_rows rows) #x0000000000000040))))
(check-sat)
(exit)
