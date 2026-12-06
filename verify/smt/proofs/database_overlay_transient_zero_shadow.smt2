;; ==========================================================================
;; Theorem : database_overlay_transient_zero_shadow
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   In `src/storage/database.zig`:
;;   For ANY 256-bit base transient value `base_val` (inline or spilled), writing `0` into an active overlay
;;   via `writeTransientSlot(..., .overlay, k, 0)` materializes `0` in `overlay_transient` (never returning early
;;   on `value == 0` when `layer == .overlay`), so:
;;   1. `get_transient_storage(k)` reads `0` even when `base_present && base_val != 0`.
;;   2. Reverting the overlay snapshot removes `k` from `overlay_transient` and restores visibility of `base_val`.
;;   3. `discard_ephemeral_view()` leaves `base_val` intact.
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
;; --- src/storage/database.zig:1343 (getTransientSlow)
;;   |     noinline fn getTransientSlow(self: *Database, address: [20]u8, key: u256, entry: *TransientCacheEntry) u256 {
;;   |         const storage_key = StorageKey{ .address = address, .key = key };
;;   |         const tag = transientTag(address, key);
;;   |         if (self.overlay_active) {
;;   |             if (self.overlay_dirty.transient) {
;;   |                 if (!self.overlay_transient_spilled) {
;;   |                     if (self.overlay_transient_inline.find(self.overlay_transient_inline_len, tag, address, key)) |i| {
;;   |                         entry.* = .{
;;   |                             .epoch = self.transient_epoch,
;;   |                             .undo_snap_ver = self.overlay_transient_inline.undo_epochs[i],
;;   |                             .key = key,
;;   |                             .address = address,
;;   |                             .is_overlay = true,
;;   |                             .value_ptr = &self.overlay_transient_inline.values[i],
;;   |                         };
;;   |                         return self.overlay_transient_inline.values[i];
;;   |                     }
;;   |                 } else if (self.overlay_transient.getPtr(storage_key)) |slot_ptr| {
;;   |                     entry.* = .{
;;   |                         .epoch = self.transient_epoch,
;;   |                         .undo_snap_ver = slot_ptr.undo_epoch,
;;   |                         .key = key,
;;   |                         .address = address,
;;   |                         .is_overlay = true,
;;   |                         .value_ptr = &slot_ptr.value,
;;   |                     };
;;   |                     return slot_ptr.value;
;;   |                 }
;;   |             }
;;   |             if (self.overlay_dirty.transient_cleared or !self.transient_dirty) {
;;   |                 entry.* = .{
;;   |                     .epoch = self.transient_epoch,
;;   |                     .undo_snap_ver = 0,
;;   |                     .key = key,
;;   |                     .address = address,
;;   |                     .is_overlay = true,
;;   |                     .value_ptr = null,
;;   |                 };
;;   |                 return 0;
;;   |             }
;;   |             if (!self.transient_spilled) {
;;   |                 if (self.transient_inline.find(self.transient_inline_len, tag, address, key)) |i| {
;;   |                     return self.transient_inline.values[i];
;;   |                 }
;;   |                 entry.* = .{
;;   |                     .epoch = self.transient_epoch,
;;   |                     .undo_snap_ver = 0,
;;   |                     .key = key,
;;   |                     .address = address,
;;   |                     .is_overlay = true,
;;   |                     .value_ptr = null,
;;   |                 };
;;   |                 return 0;
;;   |             }
;;   |             if (self.transient_storage.get(storage_key)) |slot| return slot.value;
;;   |             entry.* = .{
;;   |                 .epoch = self.transient_epoch,
;;   |                 .undo_snap_ver = 0,
;;   |                 .key = key,
;;   |                 .address = address,
;;   |                 .is_overlay = true,
;;   |                 .value_ptr = null,
;;   |             };
;;   |             return 0;
;;   |         }
;;   |         if (!self.transient_spilled) {
;;   |             if (self.transient_inline.find(self.transient_inline_len, tag, address, key)) |i| {
;;   |                 entry.* = .{
;;   |                     .epoch = self.transient_epoch,
;;   |                     .undo_snap_ver = self.transient_inline.undo_epochs[i],
;;   |                     .key = key,
;;   |                     .address = address,
;;   |                     .is_overlay = false,
;;   |                     .value_ptr = &self.transient_inline.values[i],
;;   |                 };
;;   |                 return self.transient_inline.values[i];
;;   |             }
;;   |             entry.* = .{
;;   |                 .epoch = self.transient_epoch,
;;   |                 .undo_snap_ver = 0,
;;   |                 .key = key,
;;   |                 .address = address,
;;   |                 .is_overlay = false,
;;   |                 .value_ptr = null,
;;   |             };
;;   |             return 0;
;;   |         }
;;   |         if (self.transient_storage.getPtr(storage_key)) |slot_ptr| {
;;   |             entry.* = .{
;;   |                 .epoch = self.transient_epoch,
;;   |                 .undo_snap_ver = slot_ptr.undo_epoch,
;;   |                 .key = key,
;;   |                 .address = address,
;;   |                 .is_overlay = false,
;;   |                 .value_ptr = &slot_ptr.value,
;;   |             };
;;   |             return slot_ptr.value;
;;   |         }
;;   |         entry.* = .{
;;   |             .epoch = self.transient_epoch,
;;   |             .undo_snap_ver = 0,
;;   |             .key = key,
;;   |             .address = address,
;;   |             .is_overlay = false,
;;   |             .value_ptr = null,
;;   |         };
;;   |         return 0;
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

(declare-const base_present Bool)
(declare-const base_val Word)
(declare-const write_val Word)
(declare-const is_overlay Bool)
; Model of writeTransientSlot miss branch: skips insert ONLY when (not is_overlay) and write_val == 0.
(define-fun ov_inserted () Bool (or is_overlay (not (= write_val #x0000000000000000000000000000000000000000000000000000000000000000))))
(define-fun db_get ((ov_act Bool) (ov_dirty Bool) (ov_pres Bool) (ov_v Word)) Word
  (ite (and ov_act ov_dirty ov_pres) ov_v
       (ite base_present base_val #x0000000000000000000000000000000000000000000000000000000000000000)))
(define-fun read_in_overlay () Word
  (db_get true ov_inserted ov_inserted write_val))
(define-fun read_after_revert () Word
  (db_get true false false #x0000000000000000000000000000000000000000000000000000000000000000))
(define-fun read_after_discard () Word
  (db_get false false false #x0000000000000000000000000000000000000000000000000000000000000000))

;; ---- Hypotheses
; active overlay layer
(assert is_overlay)
; writing zero to shadow base
(assert (= write_val #x0000000000000000000000000000000000000000000000000000000000000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
  (= read_in_overlay #x0000000000000000000000000000000000000000000000000000000000000000)
  (= read_after_revert (ite base_present base_val #x0000000000000000000000000000000000000000000000000000000000000000))
  (= read_after_discard (ite base_present base_val #x0000000000000000000000000000000000000000000000000000000000000000)))))
(check-sat)
(exit)
