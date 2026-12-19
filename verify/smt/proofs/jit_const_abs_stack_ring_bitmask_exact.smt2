;; ==========================================================================
;; Theorem : jit_const_abs_stack_ring_bitmask_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL `top in [0..16]`, `d_slot in [0..16]`, `limit in [0..20]`, and `known_mask` (bits 0..16):
;;   1) `ConstAbsStack.joinInto`'s inverse depth formula `depth = (d_slot >= top) ? (d_slot - top) : (d_slot + 17 - top)`
;;      satisfies `depth < 17` and `index(top, depth) == d_slot` (exact bijection with `(top + depth) % 17`).
;;   2) `ConstAbsStack.hasAnyIn`'s O(1) bitmask `lo_mask | hi_mask` has bit `slot` set iff `slot == index(top, d)`
;;      for some `0 <= d < min(limit, 17)`, so `(known_mask & (lo_mask | hi_mask)) != 0` iff some depth in
;;      `0..min(limit, 17)` is known.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/analysis.zig:720 (joinInto)
;;   |     fn joinInto(dst: *AbsStack, src: AbsStack) bool {
;;   |         var changed = false;
;;   |         for (&dst.vals, src.vals) |*d, s| {
;;   |             if (d.* != null and d.* != s) {
;;   |                 d.* = null;
;;   |                 changed = true;
;;   |             }
;;   |         }
;;   |         return changed;
;;   |     }
;; --- src/jit/analysis.zig:1318 (hasAnyIn)
;;   |     fn hasAnyIn(self: *const ConstAbsStack, limit: usize) bool {
;;   |         if (self.known_mask == 0 or limit == 0) return false;
;;   |         const n = @min(limit, const_depth);
;;   |         if (n == const_depth) return true;
;;   |         const lo_count: usize = @min(n, const_depth - self.top);
;;   |         const lo_mask: u32 = ((@as(u32, 1) << @intCast(lo_count)) - 1) << @intCast(self.top);
;;   |         const hi_count: usize = n - lo_count;
;;   |         const hi_mask: u32 = if (hi_count > 0) (@as(u32, 1) << @intCast(hi_count)) - 1 else 0;
;;   |         return (self.known_mask & (lo_mask | hi_mask)) != 0;
;;   |     }
;; --- src/jit/analysis.zig:1332 (enqueueConstBlock)
;;   | fn enqueueConstBlock(
;;   |     allocator: std.mem.Allocator,
;;   |     states: []ConstAbsStack,
;;   |     worklist: *std.ArrayList(u32),
;;   |     in_worklist: *[max_const_prop_blocks / 64]u64,
;;   |     idx: u32,
;;   |     incoming: *const ConstAbsStack,
;;   | ) error{OutOfMemory}
;; --- src/jit/analysis.zig:1358 (propagateBlockConstants)
;;   | fn propagateBlockConstants(
;;   |     allocator: std.mem.Allocator,
;;   |     code: []const u8,
;;   |     kinds: *const KindTable,
;;   |     out: *Analysis,
;;   |     param_pushes: ?*const template.ParamMask,
;;   | ) error{OutOfMemory}
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const top (_ BitVec 32))
(declare-const d_slot (_ BitVec 32))
(declare-const limit (_ BitVec 32))
(declare-const known_mask (_ BitVec 32))
(define-fun depth () (_ BitVec 32)
  (ite (bvuge d_slot top) (bvsub d_slot top) (bvsub (bvadd d_slot #x00000011) top)))
(define-fun idx ((t (_ BitVec 32)) (d (_ BitVec 32))) (_ BitVec 32)
  (ite (bvuge (bvadd t d) #x00000011) (bvsub (bvadd t d) #x00000011) (bvadd t d)))
(define-fun n () (_ BitVec 32) (ite (bvult limit #x00000011) limit #x00000011))
(define-fun rem_lo () (_ BitVec 32) (bvsub #x00000011 top))
(define-fun lo_count () (_ BitVec 32) (ite (bvult n rem_lo) n rem_lo))
(define-fun hi_count () (_ BitVec 32) (bvsub n lo_count))
(define-fun lo_mask () (_ BitVec 32) (bvshl (bvsub (bvshl #x00000001 lo_count) #x00000001) top))
(define-fun hi_mask () (_ BitVec 32) (bvsub (bvshl #x00000001 hi_count) #x00000001))
(define-fun fast_mask () (_ BitVec 32) (bvor lo_mask hi_mask))
(define-fun bit_at ((s (_ BitVec 32))) (_ BitVec 32) (bvshl #x00000001 s))
(define-fun slot_in_range () Bool (bvult depth n))
(define-fun mask_has_slot () Bool (not (= (bvand fast_mask (bit_at d_slot)) #x00000000)))
(define-fun fast_any () Bool
  (ite (or (= known_mask #x00000000) (= limit #x00000000))
       false
       (ite (= n #x00000011) true (not (= (bvand known_mask fast_mask) #x00000000)))))

;; ---- Hypotheses
; top in 0..16
(assert (bvult top #x00000011))
; d_slot in 0..16
(assert (bvult d_slot #x00000011))
; limit in 0..20
(assert (bvule limit #x00000014))
; known_mask only uses bits 0..16
(assert (= (bvand known_mask #xFFFE0000) #x00000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (bvult depth #x00000011)
     (= (idx top depth) d_slot)
     (= mask_has_slot slot_in_range)
     (=> (and (= n #x00000011) (not (= known_mask #x00000000))) fast_any))))
(check-sat)
(exit)
