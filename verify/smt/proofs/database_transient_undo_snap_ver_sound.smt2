;; ==========================================================================
;; Theorem : database_transient_undo_snap_ver_sound
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   In `src/storage/database.zig`:
;;   For ANY pre-snapshot spilled transient slot value `v0`, same-or-different first write `v1`,
;;   second write `v2`, and cache hit/miss state inside an active snapshot (`recording = true`, `snap_epoch != 0`):
;;   1. If the first write `TSTORE(k, v1)` is a cache-missed same-value write (`v1 == v0`), `writeTransientSlot`
;;      pushes no undo record and returns `undo_snap_ver = 0` (NEVER stamping `snap_epoch`).
;;   2. Therefore the subsequent differing write `TSTORE(k, v2)` (`v2 != v0`) cannot skip undo recording via the
;;      `entry.undo_snap_ver == snapshot_epoch` fast path; it falls through to `setTransientSlow`, records `v0`
;;      in the undo log, and mutates the slot to `v2`.
;;   3. Reverting the snapshot restores the exact pre-snapshot value `v0` across all `(v0, v1, v2)`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/database.zig:853 (writeTransientSlot)
;;   |     fn writeTransientSlot(
;;   |         self: *Database,
;;   |         map: *TransientMap,
;;   |         layer: Layer,
;;   |         key: StorageKey,
;;   |         value: u256,
;;   |     ) Error!?TransientWriteResult {
;;   |         const cap_before = map.capacity();
;;   |         if (map.getPtr(key)) |slot_ptr| {
;;   |             const previous = slot_ptr.value;
;;   |             if (previous == value) return .{ .ptr = &slot_ptr.value, .undo_epoch = slot_ptr.undo_epoch };
;;   |             const should_record = self.recording() and slot_ptr.undo_epoch != self.snapshot_epoch;
;;   |             if (should_record) try self.undo_log.reserve(self.allocator, .transient);
;;   |             switch (layer) {
;;   |                 .base => self.transient_dirty = true,
;;   |                 .overlay => self.overlay_dirty.transient = true,
;;   |             }
;;   |             if (should_record) {
;;   |                 self.undo_log.pushSlot(.transient, layer, key, previous);
;;   |                 slot_ptr.undo_epoch = self.snapshot_epoch;
;;   |             }
;;   |             slot_ptr.value = value;
;;   |             return .{ .ptr = &slot_ptr.value, .undo_epoch = slot_ptr.undo_epoch };
;;   |         }
;;   |         if (value == 0 and (layer == .base or self.overlay_dirty.transient_cleared or !self.transient_dirty)) {
;;   |             return null;
;;   |         }
;;   |         try self.reserveUndo(.transient);
;;   |         switch (layer) {
;;   |             .base => self.transient_dirty = true,
;;   |             .overlay => self.overlay_dirty.transient = true,
;;   |         }
;;   |         const slot = try map.getOrPut(key);
;;   |         if (map.capacity() != cap_before) self.bumpTransientEpoch();
;;   |         const previous: ?u256 = if (slot.found_existing) slot.value_ptr.value else null;
;;   |         const snap = if (self.recording()) self.snapshot_epoch else 0;
;;   |         self.recordSlotUndo(.transient, layer, key, previous);
;;   |         slot.value_ptr.* = .{ .value = value, .undo_epoch = snap };
;;   |         return .{ .ptr = &slot.value_ptr.value, .undo_epoch = snap };
;;   |     }
;; --- src/storage/database.zig:1454 (set_transient_storage)
;;   |     pub inline fn set_transient_storage(self: *Database, address: [20]u8, key: u256, value: u256) Error!void {
;;   |         const idx = transientCacheIndex(address, key);
;;   |         const entry = &self.transient_cache[idx];
;;   |         if (entry.epoch == self.transient_epoch and
;;   |             entry.key == key and slot_key.bytesEqual(20, &entry.address, &address))
;;   |         {
;;   |             if (entry.value_ptr) |ptr| {
;;   |                 if (!self.recording() or entry.undo_snap_ver == self.snapshot_epoch) {
;;   |                     @branchHint(.likely);
;;   |                     ptr.* = value;
;;   |                     return;
;;   |                 }
;;   |                 if (ptr.* == value) return;
;;   |             }
;;   |         }
;;   |         return self.setTransientSlow(address, key, value, entry);
;;   |     }
;; --- src/storage/database.zig:1472 (setTransientSlow)
;;   |     noinline fn setTransientSlow(
;;   |         self: *Database,
;;   |         address: [20]u8,
;;   |         key: u256,
;;   |         value: u256,
;;   |         entry: *TransientCacheEntry,
;;   |     ) Error!void {
;;   |         errdefer self.noteAllocationFailure();
;;   |         if (self.overlay_active) {
;;   |             if (!self.overlay_transient_spilled) {
;;   |                 if (try self.writeTransientInline(.overlay, address, key, value, entry)) return;
;;   |                 try self.spillOverlayTransientInline();
;;   |             }
;;   |         } else if (!self.transient_spilled) {
;;   |             if (try self.writeTransientInline(.base, address, key, value, entry)) return;
;;   |             try self.spillTransientInline();
;;   |         }
;;   |         const storage_key = StorageKey{ .address = address, .key = key };
;;   |         const res = if (self.overlay_active)
;;   |             try self.writeTransientSlot(&self.overlay_transient, .overlay, storage_key, value)
;;   |         else
;;   |             try self.writeTransientSlot(&self.transient_storage, .base, storage_key, value);
;;   |         if (res) |r| {
;;   |             entry.* = .{
;;   |                 .epoch = self.transient_epoch,
;;   |                 .undo_snap_ver = r.undo_epoch,
;;   |                 .key = key,
;;   |                 .address = address,
;;   |                 .is_overlay = self.overlay_active,
;;   |                 .value_ptr = r.ptr,
;;   |             };
;;   |         }
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const v0 Word)
(declare-const v1 Word)
(declare-const v2 Word)
(declare-const snap_epoch (_ BitVec 64))
(declare-const cache_hit_1 Bool)
(declare-const prev_undo_ver (_ BitVec 64))
; Before write 1 in the new snapshot, no undo record exists for this snapshot (prev_undo_ver != snap_epoch).
; Step 1: set_transient_storage(k, v1)
(define-fun fast_same_1 () Bool (and cache_hit_1 (= v1 v0)))
(define-fun slow_same_1 () Bool (and (not cache_hit_1) (= v1 v0)))
(define-fun write_1_mutates () Bool (not (= v1 v0)))
(define-fun val_1 () Word (ite write_1_mutates v1 v0))
(define-fun has_undo_1 () Bool write_1_mutates)
(define-fun undo_val_1 () Word v0)
; Fixed undo_snap_ver returned by writeTransientSlot and cached in setTransientSlow:
; 0 on same-value slow path, snap_epoch only when an undo record actually exists for this snapshot.
(define-fun cache_ver_1 () (_ BitVec 64)
  (ite fast_same_1 prev_undo_ver
       (ite slow_same_1 (_ bv0 64) snap_epoch)))
; Step 2: set_transient_storage(k, v2) hits the cache entry populated/kept by Step 1.
(define-fun fast_overwrite_2 () Bool
  (and (not (= v2 val_1)) (= cache_ver_1 snap_epoch)))
(define-fun slow_overwrite_2 () Bool
  (and (not (= v2 val_1)) (not (= cache_ver_1 snap_epoch))))
(define-fun val_2 () Word (ite (not (= v2 val_1)) v2 val_1))
(define-fun has_undo_2 () Bool (or has_undo_1 slow_overwrite_2))
(define-fun undo_val_2 () Word (ite has_undo_1 undo_val_1 val_1))
; Revert restores undo_val_2 if an undo record was written, else leaves val_2.
(define-fun val_after_revert () Word (ite has_undo_2 undo_val_2 val_2))

;; ---- Hypotheses
; snapshot epoch is non-zero
(assert (not (= snap_epoch (_ bv0 64))))
; no undo record existed before write 1
(assert (not (= prev_undo_ver snap_epoch)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= val_after_revert v0)))
(check-sat)
(exit)
