;; ==========================================================================
;; Theorem : provider_bounded_writer_ceiling_safety
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit (current_len <= max_bytes, slice_len) and backoff (retry_delay, retry_num):
;;   1) `slice_len <= max_bytes - current_len` never underflows and guarantees `current_len + slice_len <= max_bytes`;
;;   2) `computeBackoffMs` shift is clamped to [0..31], eliminating shift-count UB/panic.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/provider/transport/http_simple.zig:49 (appendBounded)
;;   |     fn appendBounded(self: *BoundedAllocatingWriter, slice: []const u8) std.Io.Writer.Error!void {
;;   |         if (slice.len > self.max_bytes - self.buf.items.len) {
;;   |             self.exceeded = true;
;;   |             return error.WriteFailed;
;;   |         }
;;   |         self.buf.appendSlice(self.allocator, slice) catch {
;;   |             self.oom = true;
;;   |             return error.WriteFailed;
;;   |         };
;;   |     }
;; --- src/provider/transport/http_simple.zig:80 (computeBackoffMs)
;;   | pub fn computeBackoffMs(retry_delay_ms: u32, retry_num: u8) u64 {
;;   |     const shift: u5 = @intCast(@min(retry_num -| 1, 31));
;;   |     return @as(u64, retry_delay_ms) *| (@as(u64, 1) << shift);
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const current_len (_ BitVec 64))
(declare-const max_bytes (_ BitVec 64))
(declare-const slice_len (_ BitVec 64))
(declare-const retry_num (_ BitVec 8))
(define-fun rem () (_ BitVec 64) (bvsub max_bytes current_len))
(define-fun allowed () Bool (bvule slice_len rem))
(define-fun sat_sub () (_ BitVec 8) (ite (bvugt retry_num #x00) (bvsub retry_num #x01) #x00))
(define-fun shift () (_ BitVec 8) (ite (bvule sat_sub #x1f) sat_sub #x1f))

;; ---- Hypotheses
; invariant current_len <= max_bytes
(assert (bvule current_len max_bytes))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> allowed
         (and (bvuge (bvadd current_len slice_len) current_len)
              (bvule (bvadd current_len slice_len) max_bytes)))
     (bvule shift #x1f))))
(check-sat)
(exit)
