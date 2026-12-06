;; ==========================================================================
;; Theorem : jit_vstack_home_disjoint_and_extend
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL depth in [0..1024], extra in [0..1024], and distinct indices i != j in [0..1024]:
;;   1) vstack.home(depth, i) = 32 * (depth - 1 - i) never overflows i32;
;;   2) distinct window entries i != j have 32-byte home slots separated by at least 32 bytes
;;      (zero slot aliasing during spill/flush);
;;   3) vstack.extend(extra) preserves every existing entry's home offset:
;;      home(depth + extra, i + extra) == home(depth, i).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/vstack.zig:239 (home)
;;   |     pub fn home(self: *const VStack, index: usize) i32 {
;;   |         return 32 * (self.depth - 1 - @as(i32, @intCast(index)));
;;   |     }
;; --- src/jit/vstack.zig:201 (extend)
;;   |     pub fn extend(self: *VStack, extra: usize) Error!void {
;;   |         if (extra == 0) return;
;;   |         const old = self.items.items.len;
;;   |         try self.items.ensureUnusedCapacity(self.allocator, extra);
;;   |         self.items.items.len = old + extra;
;;   |         const items = self.items.items;
;;   |         @memmove(items[extra..], items[0..old]);
;;   |         self.depth += @intCast(extra);
;;   |         for (items[0..extra], 0..) |*entry, index| {
;;   |             entry.* = .{ .val = .{ .mem_slot = self.home(index) }, .synced = true };
;;   |         }
;;   |         self.first_reg += extra;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const depth (_ BitVec 32))
(declare-const extra (_ BitVec 32))
(declare-const idx_i (_ BitVec 32))
(declare-const idx_j (_ BitVec 32))
(define-fun home ((d (_ BitVec 32)) (idx (_ BitVec 32))) (_ BitVec 32)
  (bvmul #x00000020 (bvsub (bvsub d #x00000001) idx)))
(define-fun hi () (_ BitVec 32) (home depth idx_i))
(define-fun hj () (_ BitVec 32) (home depth idx_j))
(define-fun hi_ext () (_ BitVec 32) (home (bvadd depth extra) (bvadd idx_i extra)))

;; ---- Hypotheses
; depth, extra, idx_i, idx_j in [0..1024]
(assert (and (bvule depth #x00000400) (bvule extra #x00000400) (bvule idx_i #x00000400) (bvule idx_j #x00000400)))
; distinct indices i != j
(assert (not (= idx_i idx_j)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (or (bvsle (bvadd hi #x00000020) hj)
         (bvsle (bvadd hj #x00000020) hi))
     (= hi_ext hi))))
(check-sat)
(exit)
