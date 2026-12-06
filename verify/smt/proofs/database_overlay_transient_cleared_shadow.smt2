;; ==========================================================================
;; Theorem : database_overlay_transient_cleared_shadow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   In `src/storage/database.zig`:
;;   For ANY key `k`, written key `k_w`, and 256-bit values `(base_val, overlay_val_pre, write_val)`:
;;   1. After `clear_transient_storage()` in an active overlay (taking either the slow path or the `!dirty` fast path),
;;      `get_transient_storage(k)` reads `0` regardless of `base.transient_storage[k]`.
;;   2. After a subsequent overlay write `set_transient_storage(k_w, write_val)`, `get_transient_storage(k_w)` reads
;;      `write_val`, while any other key `k != k_w` STILL reads `0` regardless of `base.transient_storage[k]`.
;;   3. After `discard_ephemeral_view()` (outermost view), `base.transient_storage` is untouched and
;;      `get_transient_storage(k)` returns `base.transient_storage[k]` (or `0` if absent).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/database.zig:1192 (clear_transient_storage)
;;   |     pub inline fn clear_transient_storage(self: *Database) void {
;;   |         const dirty = if (self.overlay_active)
;;   |             self.overlay_dirty.transient or self.overlay_transient.count() != 0 or
;;   |                 (!self.overlay_dirty.transient_cleared and (self.transient_dirty or self.transient_storage.count() != 0))
;;   |         else
;;   |             self.transient_dirty or self.transient_storage.count() != 0;
;;   |         if (!dirty) return;
;;   |         self.clearTransientStorageSlow();
;;   |     }
;; --- src/storage/database.zig:1025 (get_transient_storage)
;;   |     pub fn get_transient_storage(self: *Database, address: [20]u8, key: u256) Error!u256 {
;;   |         const idx = transientCacheIndex(address, key);
;;   |         const entry = &self.transient_cache[idx];
;;   |         if (entry.epoch == self.transient_epoch and entry.key == key and std.mem.eql(u8, &entry.address, &address)) {
;;   |             @branchHint(.likely);
;;   |             return if (entry.value_ptr) |p| p.* else 0;
;;   |         }
;;   |         const storage_key = StorageKey{ .address = address, .key = key };
;;   |         if (self.overlay_active and self.overlay_dirty.transient) {
;;   |             if (self.overlay_transient.getPtr(storage_key)) |ptr| {
;;   |                 entry.* = .{
;;   |                     .epoch = self.transient_epoch,
;;   |                     .undo_snap_ver = 0,
;;   |                     .key = key,
;;   |                     .address = address,
;;   |                     .is_overlay = true,
;;   |                     .value_ptr = ptr,
;;   |                 };
;;   |                 return ptr.*;
;;   |             }
;;   |         }
;;   |         if (self.overlay_active and self.overlay_dirty.transient_cleared) return 0;
;;   |         if (self.transient_storage.getPtr(storage_key)) |ptr| {
;;   |             entry.* = .{
;;   |                 .epoch = self.transient_epoch,
;;   |                 .undo_snap_ver = 0,
;;   |                 .key = key,
;;   |                 .address = address,
;;   |                 .is_overlay = false,
;;   |                 .value_ptr = ptr,
;;   |             };
;;   |             return ptr.*;
;;   |         }
;;   |         return 0;
;;   |     }
;; --- src/storage/database.zig:435 (discard_ephemeral_view)
;;   |     pub inline fn discard_ephemeral_view(self: *Database) void {
;;   |         self.bumpSnapshotEpoch();
;;   |         if (!self.overlay_active) return;
;;   |         if (self.nested_views.items.len == 0) {
;;   |             self.overlay_active = false;
;;   |             self.storage_epoch +%= 1;
;;   |             self.bumpTransientEpoch();
;;   |             self.clearOverlay();
;;   |             return;
;;   |         }
;;   |         self.discardNestedEphemeralView();
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const k Word)
(declare-const k_w Word)
(declare-const base_present Bool)
(declare-const base_val Word)
(declare-const base_dirty Bool)
(declare-const base_count_nz Bool)
(declare-const ov_present_pre Bool)
(declare-const ov_val_pre Word)
(declare-const ov_dirty_pre Bool)
(declare-const ov_count_nz_pre Bool)
(declare-const ov_cleared_pre Bool)
(declare-const write_val Word)
; clear_transient_storage dirty check in active overlay:
(define-fun clear_dirty () Bool
  (or ov_dirty_pre ov_count_nz_pre
      (and (not ov_cleared_pre) (or base_dirty base_count_nz))))
; State immediately after clear_transient_storage (overlay_active = true):
(define-fun ov_present_clr () Bool (ite clear_dirty false ov_present_pre))
(define-fun ov_dirty_clr () Bool (ite clear_dirty false ov_dirty_pre))
(define-fun ov_cleared_clr () Bool (ite clear_dirty true ov_cleared_pre))
; get_transient_storage model parameterized by overlay flags:
(define-fun db_get ((ov_act Bool) (ov_dirty Bool) (ov_pres Bool) (ov_v Word) (ov_clr Bool)) Word
  (ite (and ov_act ov_dirty ov_pres) ov_v
       (ite (and ov_act ov_clr) #x0000000000000000000000000000000000000000000000000000000000000000
            (ite base_present base_val #x0000000000000000000000000000000000000000000000000000000000000000))))
(define-fun read_after_clear () Word
  (db_get true ov_dirty_clr ov_present_clr ov_val_pre ov_cleared_clr))
; After writing (k_w, write_val) in overlay:
(define-fun read_after_write () Word
  (db_get true true (= k k_w) write_val ov_cleared_clr))
; After discard_ephemeral_view (outermost):
(define-fun read_after_discard () Word
  (db_get false false false #x0000000000000000000000000000000000000000000000000000000000000000 false))

;; ---- Hypotheses
; base_present implies base_count_nz
(assert (=> base_present base_count_nz))
; ov_present_pre implies ov_count_nz_pre
(assert (=> ov_present_pre ov_count_nz_pre))
; ov_present_pre implies ov_dirty_pre
(assert (=> ov_present_pre ov_dirty_pre))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (= read_after_clear #x0000000000000000000000000000000000000000000000000000000000000000)
  (=> (= k k_w) (= read_after_write write_val))
  (=> (not (= k k_w)) (= read_after_write #x0000000000000000000000000000000000000000000000000000000000000000))
  (= read_after_discard (ite base_present base_val #x0000000000000000000000000000000000000000000000000000000000000000)))))
(check-sat)
(exit)
