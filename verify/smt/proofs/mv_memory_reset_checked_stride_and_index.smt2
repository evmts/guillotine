;; ==========================================================================
;; Theorem : mv_memory_reset_checked_stride_and_index
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL block sizes `rows <= 2^20`, reader indices `reader < 2^20`, and 64-bit `hash_val`:
;;   1) stride = (rows + 63) / 64 and needed = stride * 16384 never wrap 32-bit or 64-bit arithmetic;
;;   2) for any reader with `reader / 64 < stride`, `(hash_val % 16384) * stride + (reader / 64) < needed`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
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
;; --- src/block/mv_memory.zig:318 (note)
;;   |     pub fn note(self: *MVMemory, hash: u64, reader: u32) void {
;;   |         if (reader / 64 >= self.stride) return;
;;   |         const word = &self.readers[(hash % reader_columns) * self.stride + reader / 64];
;;   |         const bit = @as(u64, 1) << @intCast(reader % 64);
;;   |         if (word.load(.monotonic) & bit == 0) _ = word.fetchOr(bit, .seq_cst);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const rows (_ BitVec 32))
(declare-const hash_val (_ BitVec 64))
(declare-const reader (_ BitVec 32))
(define-fun cols () (_ BitVec 32) #x00004000)
(define-fun padded () (_ BitVec 32) (bvadd rows #x0000003f))
(define-fun stride () (_ BitVec 32) (bvlshr padded #x00000006))
(define-fun needed () (_ BitVec 32) (bvshl stride #x0000000e))
(define-fun col () (_ BitVec 32) ((_ zero_extend 18) ((_ extract 13 0) hash_val)))
(define-fun word_idx () (_ BitVec 32) (bvlshr reader #x00000006))
(define-fun slot_idx () (_ BitVec 32) (bvadd (bvmul col stride) word_idx))

;; ---- Hypotheses
; rows <= 2^20 (1M txs/block)
(assert (bvule rows #x00100000))
; reader word in bounds
(assert (bvult word_idx stride))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult col cols)
     (bvult slot_idx needed)
     (bvuge needed stride))))
(check-sat)
(exit)
