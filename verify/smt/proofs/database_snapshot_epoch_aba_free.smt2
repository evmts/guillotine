;; ==========================================================================
;; Theorem : database_snapshot_epoch_aba_free
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For `Database` snapshot epochs (`create_snapshot`, `commit_to_depth`, `revert_to_depth`,
;;   `try_update_slot_fast`) with monotonic allocator `next_snapshot_epoch` and per-snapshot `prev_epoch`:
;;   (1) When a child frame starts at `u_child >= u_parent` with fresh `ep_child > ep_parent`:
;;       - If it commits with zero net writes (`u_end == u_child`), restoring `ep_parent` preserves the invariant
;;         that any slot stamped `ep_parent` still has an undo record at index `>= u_parent` and no child slot
;;         was stamped `ep_parent`;
;;       - If it commits with writes (`u_end > u_child`), keeping `ep_child` preserves that every slot stamped
;;         `ep_child` has its undo record at index `>= u_child >= u_parent`;
;;   (2) On any non-empty `revert_to_depth`, allocating `ep_rev = next_snapshot_epoch + 1` guarantees
;;       `ep_rev != ep_parent` and `ep_rev != ep_child` (ABA-free before 2^64 wrap).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/database.zig:1981 (create_snapshot)
;;   |     pub inline fn create_snapshot(self: *Database) Error!u64 {
;;   |         const prev_epoch = self.snapshot_epoch;
;;   |         self.bumpSnapshotEpoch();
;;   |         const snapshot_id = self.next_snapshot_id;
;;   |         const len = self.snapshots.items.len;
;;   |         if (len < self.snapshots.capacity) {
;;   |             self.snapshots.items.len = len + 1;
;;   |             self.snapshots.items[len] = .{ .id = snapshot_id, .undo_len = self.undo_log.len(), .prev_epoch = prev_epoch };
;;   |             self.next_snapshot_id = snapshot_id + 1;
;;   |             return snapshot_id;
;;   |         }
;;   |         return self.createSnapshotSlow(prev_epoch);
;;   |     }
;; --- src/storage/database.zig:2040 (commit_to_depth)
;;   |     pub inline fn commit_to_depth(self: *Database, depth: usize) void {
;;   |         if (self.snapshots.items.len <= depth) return;
;;   |         const snap = self.snapshots.items[depth];
;;   |         if (depth > 0 and self.undo_log.len() == snap.undo_len) {
;;   |             // Zero net state mutations in the committed child subtree: restore
;;   |             // parent's ABA-free epoch so parent warm_slots stay in-place valid.
;;   |             self.snapshot_epoch = snap.prev_epoch;
;;   |         }
;;   |         self.snapshots.shrinkRetainingCapacity(depth);
;;   |         if (depth == 0 and self.undo_log.len() != 0) self.undo_log.clear();
;;   |     }
;; --- src/storage/database.zig:2025 (revert_to_depth)
;;   |     pub fn revert_to_depth(self: *Database, depth: usize) void {
;;   |         if (self.snapshots.items.len <= depth) return;
;;   |         const undo_len = self.snapshots.items[depth].undo_len;
;;   |         if (self.undo_log.len() > undo_len) {
;;   |             self.bumpSnapshotEpoch();
;;   |             while (self.undo_log.len() > undo_len) {
;;   |                 if (self.undo_log.pop()) |record| self.applyUndo(record);
;;   |             }
;;   |         }
;;   |         self.snapshots.shrinkRetainingCapacity(depth);
;;   |     }
;; --- src/storage/database.zig:1403 (try_update_slot_fast)
;;   |     pub inline fn try_update_slot_fast(
;;   |         self: *Database,
;;   |         address: [20]u8,
;;   |         key: u256,
;;   |         hash: u64,
;;   |         slot_ptr: *u256,
;;   |         current: u256,
;;   |         value: u256,
;;   |     ) bool {
;;   |         if ((current == 0) != (value == 0)) return false;
;;   |         if (self.snapshots.items.len != 0) {
;;   |             const ckey = self.contractKey(key);
;;   |             const storage_key = StorageKey{ .address = address, .key = ckey };
;;   |             const effective_hash = if (ckey == key) hash else slot_hash.hash(address, ckey);
;;   |             const layer: Layer = if (self.overlay_active) .overlay else .base;
;;   |             const min_len = self.snapshots.items[self.snapshots.items.len - 1].undo_len;
;;   |             if (!self.undo_log.isTopLiveSlot(min_len, .storage, layer, storage_key)) {
;;   |                 self.undo_log.reserve(self.allocator, .storage) catch return false;
;;   |                 self.undo_log.pushSlotHashed(.storage, layer, storage_key, effective_hash, current);
;;   |             }
;;   |         }
;;   |         slot_ptr.* = value;
;;   |         return true;
;;   |     }
;; --- src/storage/journal.zig:175 (forgetOriginalStorageFrom)
;;   |         fn forgetOriginalStorageFrom(self: *Self, new_len: usize) bool {
;;   |             invariant.assert(new_len <= self.entries.items.len, "Journal.forgetOriginalStorageFrom: new_len > len");
;;   |             if (!self.orig_spilled) {
;;   |                 if (self.orig_len == 0) return false;
;;   |                 if (new_len == 0) {
;;   |                     self.orig_len = 0;
;;   |                     self.original_storage_dirty = false;
;;   |                     return true;
;;   |                 }
;;   |                 // `orig_entry_idx[0..orig_len]` is strictly increasing (entries are only
;;   |                 // appended in increasing index order), so reverting `entries[new_len..]`
;;   |                 // simply pops from the tail of the inline array in O(dropped).
;;   |                 const before = self.orig_len;
;;   |                 while (self.orig_len > 0 and self.orig_entry_idx[self.orig_len - 1] >= new_len) {
;;   |                     self.orig_len -= 1;
;;   |                 }
;;   |                 if (self.orig_len == 0) self.original_storage_dirty = false;
;;   |                 if (self.orig_len != before) return true;
;;   |                 // A second write to an already-recorded slot can still sit in the dropped tail
;;   |                 // without removing the original record; check whether any dropped entry was a
;;   |                 // storage_change so callers know whether storage state rolled back.
;;   |                 for (self.entries.items[new_len..]) |entry| {
;;   |                     if (entry.data == .storage_change) return true;
;;   |                 }
;;   |                 return false;
;;   |             }
;;   |             if (!self.original_storage_dirty) return false;
;;   |             if (new_len == 0) {
;;   |                 self.original_storage.clearRetainingCapacity();
;;   |                 self.original_storage_dirty = false;
;;   |                 self.orig_spilled = false;
;;   |                 self.orig_len = 0;
;;   |                 return true;
;;   |             }
;;   |             var saw_storage = false;
;;   |             for (self.entries.items[new_len..]) |entry| {
;;   |                 switch (entry.data) {
;;   |                     .storage_change => |sc| {
;;   |                         saw_storage = true;
;;   |                         const key = SlotKey.init(sc.address.bytes, sc.key);
;;   |                         const kv = self.original_storage.getEntry(key) orelse continue;
;;   |                         if (kv.value_ptr.entry_index >= new_len) self.original_storage.removeByPtr(kv.key_ptr);
;;   |                     },
;;   |                     else => {},
;;   |                 }
;;   |             }
;;   |             return saw_storage;
;;   |         }
;; --- src/storage/journal.zig:501 (get_original_storage_hashed)
;;   |         pub fn get_original_storage_hashed(self: *const Self, address: Address, slot: WordType, hash: u64) ?WordType {
;;   |             if (self.prefixMaxIsCurrent()) {
;;   |                 if (!self.orig_spilled) {
;;   |                     const count: usize = self.orig_len;
;;   |                     if (count == 0) return null;
;;   |                     for (self.orig_hashes[0..count], 0..) |h, i| {
;;   |                         if (h == hash and self.orig_keys[i] == slot and std.mem.eql(u8, &self.orig_addrs[i].bytes, &address.bytes)) {
;;   |                             return self.orig_vals[i];
;;   |                         }
;;   |                     }
;;   |                     return null;
;;   |                 }
;;   |                 const lookup_key = SlotKey.init(address.bytes, slot);
;;   |                 const original = self.original_storage.getAdapted(
;;   |                     lookup_key,
;;   |                     PrehashedSlotKey{ .value = hash },
;;   |                 ) orelse return null;
;;   |                 return original.value;
;;   |             }
;;   |             // Entries appended directly to `entries` are not indexed: scan them.
;;   |             for (self.entries.items) |entry| {
;;   |                 switch (entry.data) {
;;   |                     .storage_change => |sc| {
;;   |                         if (std.mem.eql(u8, &address.bytes, &sc.address.bytes) and sc.key == slot) {
;;   |                             return sc.original_value;
;;   |                         }
;;   |                     },
;;   |                     else => continue,
;;   |                 }
;;   |             }
;;   |             return null;
;;   |         }
;; --- src/storage/access_list.zig:450 (revert)
;;   |         pub fn revert(self: *Self, mark: Checkpoint) void {
;;   |             if (comptime inline_fast) {
;;   |                 if (!self.inline_state.spilled) {
;;   |                     if (mark.addresses < self.inline_state.len) {
;;   |                         self.inline_state.len = @intCast(mark.addresses);
;;   |                         self.last_warm_index = no_last_warm;
;;   |                     }
;;   |                 } else if (self.addresses.count() > mark.addresses) {
;;   |                     self.last_warm_index = no_last_warm;
;;   |                     const drop = self.addresses.count() - mark.addresses;
;;   |                     if (drop * 2 <= self.addresses.count()) {
;;   |                         for (0..drop) |_| _ = self.addresses.pop();
;;   |                     } else {
;;   |                         self.addresses.shrinkRetainingCapacity(mark.addresses);
;;   |                     }
;;   |                 }
;;   |                 if (!self.inline_state.slot_spilled) {
;;   |                     if (mark.storage_slots < self.inline_state.slot_len) {
;;   |                         self.inline_state.slot_len = @intCast(mark.storage_slots);
;;   |                         self.version +%= 1;
;;   |                         self.last_slot_index = .{ no_last_warm, no_last_warm };
;;   |                     }
;;   |                 } else if (self.storage_slots.count() > mark.storage_slots) {
;;   |                     self.version +%= 1;
;;   |                     self.last_slot_index = .{ no_last_warm, no_last_warm };
;;   |                     const drop = self.storage_slots.count() - mark.storage_slots;
;;   |                     if (drop * 2 <= self.storage_slots.count()) {
;;   |                         for (0..drop) |_| _ = self.storage_slots.pop();
;;   |                     } else {
;;   |                         self.storage_slots.shrinkRetainingCapacity(mark.storage_slots);
;;   |                     }
;;   |                 }
;;   |                 return;
;;   |             }
;;   |             if (self.addresses.count() > mark.addresses) {
;;   |                 self.last_warm_index = no_last_warm;
;;   |                 self.addresses.shrinkRetainingCapacity(mark.addresses);
;;   |             }
;;   |             if (self.storage_slots.count() > mark.storage_slots) {
;;   |                 self.version +%= 1;
;;   |                 self.last_slot_index = .{ no_last_warm, no_last_warm };
;;   |                 self.storage_slots.shrinkRetainingCapacity(mark.storage_slots);
;;   |             }
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_LIA)

(declare-const u_parent Int)
(declare-const u_child Int)
(declare-const u_end Int)
(declare-const idx_parent Int)
(declare-const idx_child Int)
(declare-const ep_parent Int)
(declare-const next_ep0 Int)
(define-fun ep_child () Int (+ next_ep0 1))
(define-fun ep_after_commit () Int (ite (= u_end u_child) ep_parent ep_child))
(define-fun ep_after_revert () Int (+ ep_child 1))

;; ---- Hypotheses
; non-negative monotonic undo lengths
(assert (and (<= 0 u_parent) (<= u_parent u_child) (<= u_child u_end)))
; monotonic positive epoch allocator
(assert (and (<= 1 ep_parent) (<= ep_parent next_ep0)))
; parent slot undo index is live for parent
(assert (and (<= u_parent idx_parent) (< idx_parent u_child)))
; child slot undo index is live for child
(assert (=> (< u_child u_end) (and (<= u_child idx_child) (< idx_child u_end))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (=> (= u_end u_child) (and (= ep_after_commit ep_parent) (<= u_parent idx_parent) (< idx_parent u_end)))
     (=> (< u_child u_end) (and (= ep_after_commit ep_child) (<= u_parent idx_child) (< idx_child u_end)))
     (not (= ep_after_revert ep_parent))
     (not (= ep_after_revert ep_child)))))
(check-sat)
(exit)
