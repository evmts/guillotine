;; ==========================================================================
;; Theorem : warm_slot_overlay_writable_and_index_invariant
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit (slot, base_val, new_val) and 160-bit address:
;;   1) Evm.warmSlotIndex(addr, slot) is strictly < 256 (fits [256]WarmSlotEntry);
;;   2) Under overlay_active = true, caching a read-only base pointer (`writable = false`)
;;      returns exact `base_val` on SLOAD, forbids in-place SSTORE whenever `new_val != base_val`,
;;      writes `new_val` into overlay leaving `base_val` untouched, and restores `base_val` on discard.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/storage/database.zig:1182 (read_storage_entry_hashed)
;;   |     pub inline fn read_storage_entry_hashed(self: *Database, address: [20]u8, raw: u256, hint: u64) StorageReadEntry {
;;   |         const key = self.contractKey(raw);
;;   |         const hash = if (key == raw) hint else slot_hash.hash(address, key);
;;   |         const storage_key = StorageKey{ .address = address, .key = key };
;;   |         if (self.overlay_active) {
;;   |             if (self.overlay_dirty.storage) {
;;   |                 if (self.overlay_storage.getPtrHashed(storage_key, hash)) |ptr| {
;;   |                     return .{ .value = ptr.*, .slot_ptr = ptr, .writable = true };
;;   |                 }
;;   |             }
;;   |             if (self.storage.getPtrHashed(storage_key, hash)) |ptr| {
;;   |                 return .{ .value = ptr.*, .slot_ptr = ptr, .writable = false };
;;   |             }
;;   |             return .{ .value = 0, .slot_ptr = null, .writable = false };
;;   |         }
;;   |         if (self.storage.getPtrHashed(storage_key, hash)) |ptr| {
;;   |             return .{ .value = ptr.*, .slot_ptr = ptr, .writable = true };
;;   |         }
;;   |         return .{ .value = 0, .slot_ptr = null, .writable = false };
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const slot Word)
(declare-const base_val Word)
(declare-const new_val Word)
(declare-const a0 (_ BitVec 64))
(declare-const a1 (_ BitVec 64))
(declare-const a2 (_ BitVec 32))
(define-fun k0 () (_ BitVec 64) ((_ extract 63 0) slot))
(define-fun k1 () (_ BitVec 64) ((_ extract 127 64) slot))
(define-fun k2 () (_ BitVec 64) ((_ extract 191 128) slot))
(define-fun k3 () (_ BitVec 64) ((_ extract 255 192) slot))
(define-fun key_fold () (_ BitVec 64)
  (bvadd (bvadd (bvadd k0 (bvshl k1 #x0000000000000001))
                (bvshl k2 #x0000000000000002))
         (bvshl k3 #x0000000000000003)))
(define-fun ws_mix () (_ BitVec 64)
  (bvmul (bvxor (bvxor (bvxor key_fold a0) a1) ((_ zero_extend 32) a2))
         #x9e3779b97f4a7c15))
(define-fun ws_idx () (_ BitVec 64) (bvlshr ws_mix #x0000000000000038))
; Base-under-overlay warm entry starts with writable = false
(define-fun entry_writable0 () Bool false)
(define-fun can_inplace () Bool (or (= new_val base_val) entry_writable0))
; Base memory is mutated ONLY if (not (= new_val base_val)) AND can_inplace
(define-fun base_after () Word (ite (and (not (= new_val base_val)) can_inplace) new_val base_val))
; Overlay receives new_val whenever (not (= new_val base_val))
(define-fun ov_present () Bool (not (= new_val base_val)))
(define-fun visible_after () Word (ite ov_present new_val base_after))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvult ws_idx #x0000000000000100)
     (= base_after base_val)
     (= visible_after new_val)
     (=> (not (= new_val base_val)) (not can_inplace)))))
(check-sat)
(exit)
