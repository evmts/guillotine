;; ==========================================================================
;; Theorem : undo_log_is_top_live_slot_window_bounds  [VACUITY CHECK]
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL valid undo log lengths (min_len <= tags_len, slots_len <= tags_len) where
;;   the last `c = min(4, tags_len - min_len)` entries in `tags` match `kind` (storage or transient):
;;   undo_log.isTopLiveSlot walks at most 4 entries backwards with `tag_idx >= min_len` and
;;   `slot_idx >= slots_len - c`, never underflowing either array index.
;; This file asserts ONLY the hypotheses. Expected `sat`: the hypotheses
;; are consistent, so the companion `unsat` proof is not vacuous.
;; Modeled Zig source:
;; --- src/storage/undo_log.zig:148 (isTopLiveSlot)
;;   |     pub inline fn isTopLiveSlot(self: *const UndoLog, min_len: usize, comptime kind: Kind, layer: Layer, key: SlotKey) bool {
;;   |         var tag_idx = self.tags.items.len;
;;   |         var slot_idx = self.slots.items.len;
;;   |         var checked: usize = 0;
;;   |         while (tag_idx > min_len and checked < 4) : (checked += 1) {
;;   |             tag_idx -= 1;
;;   |             const tag = self.tags.items[tag_idx];
;;   |             if (tag.kind != kind) return false;
;;   |             slot_idx -= 1;
;;   |             if (tag.live and tag.kind == kind and tag.layer == layer and self.slots.items[slot_idx].key.eql(key)) {
;;   |                 return true;
;;   |             }
;;   |         }
;;   |         return false;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status sat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const tags_len (_ BitVec 64))
(declare-const slots_len (_ BitVec 64))
(declare-const min_len (_ BitVec 64))
(declare-const step (_ BitVec 64))
(define-fun avail () (_ BitVec 64) (bvsub tags_len min_len))
(define-fun window () (_ BitVec 64) (ite (bvule avail #x0000000000000004) avail #x0000000000000004))

;; ---- Hypotheses
; min_len <= tags_len
(assert (bvule min_len tags_len))
; at least `window` trailing slot entries exist
(assert (bvule window slots_len))
; iteration step in 1..window
(assert (and (bvuge step #x0000000000000001) (bvule step window)))

(check-sat)
(exit)
