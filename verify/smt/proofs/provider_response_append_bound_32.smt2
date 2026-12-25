;; ==========================================================================
;; Theorem : provider_response_append_bound_32
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   The appendBounded subtraction check admits exactly the byte counts whose
;;   mathematical sum with the current body length fits the ceiling, including equality.
;; Notes   :
;;   The response buffer starts empty. Each append either satisfies this check or
;;   returns without changing the length. The extra sum bit models the mathematical
;;   length even when the requested append would overflow usize. Assumes ArrayList
;;   appends exactly the requested bytes on success and preserves length on failure.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/provider/transport/http_simple.zig:54 (appendBounded)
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
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const cap (_ BitVec 32))
(declare-const used (_ BitVec 32))
(declare-const incoming (_ BitVec 32))
(define-fun allowed () Bool (bvule incoming (bvsub cap used)))
(define-fun sum () (_ BitVec 33)
    (bvadd ((_ zero_extend 1) used) ((_ zero_extend 1) incoming)))

;; ---- Hypotheses
; Current body fits the configured limit
(assert (bvule used cap))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= allowed (bvule sum ((_ zero_extend 1) cap)))))
(check-sat)
(exit)
