;; ==========================================================================
;; Theorem : speculative_db_ephemeral_transient_parity
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   In `src/block/speculative_db.zig` vs `src/storage/database.zig`:
;;   For ANY key `k`, pre-view transient slot `(k_base, v_base)`, and in-view written slot `(k_w, v_w)`:
;;   1. On `begin_ephemeral_view`, `SpeculativeDb` inherits existing transient slots identically to `Database`.
;;   2. After `clear_transient_storage` inside the view, `SpeculativeDb` sets `transient_start = len` (leaving the
;;      view's own saved snapshot untouched), so `get_transient_storage(k)` reads `0` for all `k` (matching `Database`).
;;   3. After a subsequent `set_transient_storage(k_w, v_w)` in the cleared view, `SpeculativeDb` returns `v_w` for `k == k_w`
;;      and `0` for `k != k_w` (matching `Database`).
;;   4. After `discard_ephemeral_view`, `SpeculativeDb` reverts to the view's snapshot (`len0, start0`), restoring the
;;      exact pre-view transient visibility (matching `Database`).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/block/speculative_db.zig:416 (begin_ephemeral_view)
;;   |     pub fn begin_ephemeral_view(self: *Self) Error!void {
;;   |         errdefer self.note(error.OutOfMemory);
;;   |         try self.views.ensureUnusedCapacity(self.allocator, 1);
;;   |         const depth = self.snapshot_depth();
;;   |         _ = try self.create_snapshot();
;;   |         self.views.appendAssumeCapacity(depth);
;;   |     }
;; --- src/block/speculative_db.zig:423 (discard_ephemeral_view)
;;   |     pub fn discard_ephemeral_view(self: *Self) void {
;;   |         if (self.views.pop()) |depth| self.revert_to_depth(depth);
;;   |     }
;; --- src/block/speculative_db.zig:366 (clear_transient_storage)
;;   |     pub fn clear_transient_storage(self: *Self) void {
;;   |         const depth = if (self.views.getLastOrNull()) |view| view + 1 else 0;
;;   |         for (self.snapshots.items[@min(depth, self.snapshot_depth())..]) |*snap| {
;;   |             snap.start = self.transient.items.len;
;;   |             snap.transient = self.transient.items.len;
;;   |         }
;;   |         self.transient_start = self.transient.items.len;
;;   |     }
;; --- src/block/speculative_db.zig:357 (get_transient_storage)
;;   |     pub fn get_transient_storage(self: *Self, addr: Addr, slot: u256) Error!u256 {
;;   |         var i = self.transient.items.len;
;;   |         while (i > self.transient_start) {
;;   |             i -= 1;
;;   |             const item = self.transient.items[i];
;;   |             if (item.key.slot == slot and std.mem.eql(u8, &item.key.addr, &addr)) return item.value;
;;   |         }
;;   |         return 0;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const k Word)
(declare-const k_base Word)
(declare-const v_base Word)
(declare-const has_base Bool)
(declare-const k_w Word)
(declare-const v_w Word)
(declare-const start0 (_ BitVec 64))
(declare-const idx_base (_ BitVec 64))
(declare-const len0 (_ BitVec 64))
; SpeculativeDb log-scan read for a single pre-view entry at idx_base (if has_base)
; and an optional in-view post-clear entry at len0 (if has_w):
(define-fun spec_read ((cur_start (_ BitVec 64)) (cur_len (_ BitVec 64)) (has_w Bool)) Word
  (ite (and has_w (bvult len0 cur_len) (bvuge len0 cur_start) (= k k_w)) v_w
       (ite (and has_base (bvult idx_base cur_len) (bvuge idx_base cur_start) (= k k_base)) v_base
            #x0000000000000000000000000000000000000000000000000000000000000000)))
; Database reference visibility across the 4 lifecycle phases:
(define-fun db_pre () Word (ite (and has_base (= k k_base)) v_base #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun db_enter () Word db_pre)
(define-fun db_clear () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun db_write () Word (ite (= k k_w) v_w #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun db_discard () Word db_pre)
; SpeculativeDb transitions:
; 1. begin_ephemeral_view saves (snap_start = start0, snap_len = len0), keeps cur = (start0, len0)
(define-fun spec_enter () Word (spec_read start0 len0 false))
; 2. clear_transient_storage sets cur_start = len0, snap remains (start0, len0)
(define-fun spec_clear () Word (spec_read len0 len0 false))
; 3. set_transient_storage appends (k_w, v_w) at index len0 => cur_len = len0 + 1, cur_start = len0
(define-fun len1 () (_ BitVec 64) (bvadd len0 #x0000000000000001))
(define-fun spec_write () Word (spec_read len0 len1 true))
; 4. discard_ephemeral_view restores (snap_start = start0, snap_len = len0)
(define-fun spec_discard () Word (spec_read start0 len0 false))

;; ---- Hypotheses
; log indices valid before view
(assert (and (bvule start0 len0) (bvult len0 #xffffffffffffffff)))
; pre-view base slot lies in [start0, len0)
(assert (=> has_base (and (bvuge idx_base start0) (bvult idx_base len0))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (= spec_enter db_enter)
  (= spec_clear #x0000000000000000000000000000000000000000000000000000000000000000)
  (= spec_clear db_clear)
  (= spec_write db_write)
  (= spec_discard db_discard)
  (= spec_discard db_pre))))
(check-sat)
(exit)
