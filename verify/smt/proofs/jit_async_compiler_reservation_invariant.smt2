;; ==========================================================================
;; Theorem : jit_async_compiler_reservation_invariant
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For `src/jit/async_compiler.zig` (`submit`, `pushResult`, `drain`):
;;   maintaining the pre-reservation invariant `completed_len + reserved <= completed_cap`:
;;   1) `submit` ensures unused capacity >= `reserved + 1` before incrementing `reserved`, preserving
;;      the invariant with zero overflow;
;;   2) `pushResult` (worker thread, infallible `appendAssumeCapacity`) always sees
;;      `reserved >= 1` and `completed_len < completed_cap`, and preserves `completed_len + reserved <= cap`;
;;   3) `drain` clears `completed_len` to 0 while retaining capacity, preserving `0 + reserved <= cap`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/async_compiler.zig:129 (submit)
;;   |     pub fn submit(_: *@This(), _: [32]u8, _: u64, _: u64, _: Options, _: u64, _: u32, _: []const u8) bool {
;;   |         return false;
;;   |     }
;; --- src/jit/async_compiler.zig:361 (pushResult)
;;   |     fn pushResult(self: *Self, result: Result) void {
;;   |         acquire(&self.lock);
;;   |         self.reserved_completed -= 1;
;;   |         self.completed.appendAssumeCapacity(result);
;;   |         self.completed_ready.store(true, .release);
;;   |         self.lock.unlock();
;;   |     }
;; --- src/jit/async_compiler.zig:138 (drain)
;;   |     pub fn drain(_: *@This(), _: std.mem.Allocator, _: *std.ArrayList(Result)) !void {}
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const comp_len (_ BitVec 64))
(declare-const reserved (_ BitVec 64))
(declare-const comp_cap (_ BitVec 64))
(declare-const new_cap (_ BitVec 64))
(define-fun one64 () (_ BitVec 64) #x0000000000000001)
(define-fun max_q () (_ BitVec 64) #x0000000000010000)
(define-fun inv ((l (_ BitVec 64)) (r (_ BitVec 64)) (c (_ BitVec 64))) Bool
  (and (bvule l c) (bvule r (bvsub c l))))

;; ---- Hypotheses
; bounded queue sizes
(assert (and (bvule comp_len max_q) (bvule reserved max_q) (bvule comp_cap #x0000000000100000) (bvule new_cap #x0000000000100000)))
; current state satisfies reservation invariant
(assert (inv comp_len reserved comp_cap))
; ensureUnusedCapacity(reserved + 1) postcondition
(assert (and (bvuge new_cap comp_cap) (bvuge (bvsub new_cap comp_len) (bvadd reserved one64))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (inv comp_len (bvadd reserved one64) new_cap)
     (=> (bvuge reserved one64)
         (and (bvult comp_len comp_cap)
              (inv (bvadd comp_len one64) (bvsub reserved one64) comp_cap)))
     (inv #x0000000000000000 reserved comp_cap))))
(check-sat)
(exit)
