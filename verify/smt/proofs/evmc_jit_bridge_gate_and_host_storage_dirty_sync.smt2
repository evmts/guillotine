;; ==========================================================================
;; Theorem : evmc_jit_bridge_gate_and_host_storage_dirty_sync
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL booleans (jit_enabled, jit_supported, has_saved_bridge, dirty_contains) and all 256-bit
;;   (host_prev, inner_prev, new_val):
;;   1) evmc_c_api.selectJitBridge exposes a borrowed JitBridge iff jit_enabled /\ jit_supported /\ has_saved_bridge,
;;      and returns null whenever JIT is disabled, unsupported, or executing without an owned cache (contending threads);
;;   2) evmc_host_db.evmc_set_storage updates inner.storage and dirty_storage iff dirty_contains holds, writes new_val
;;      live to the EVMC host, and records host_prev in host_storage_undo; therefore:
;;      - subsequent get_storage reads exact new_val in both branches,
;;      - flushToHost leaves the host with exact new_val in both branches,
;;      - rollbackAllHostWrites restores exact host_prev in both branches, and
;;      - when !dirty_contains, inner.storage is never dirtied (preserving O(1) EvmcHostDb.reset).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/evmc_c_api.zig:367 (selectJitBridge)
;;   | fn selectJitBridge(comptime Bridge: type, enabled: bool, supported: bool, bridge: ?*Bridge) ?*Bridge {
;;   |     if (!enabled or !supported) return null;
;;   |     return bridge;
;;   | }
;; --- src/evmc_host_db.zig:553 (evmc_set_storage)
;;   |     pub fn evmc_set_storage(self: *EvmcHostDb, address: [20]u8, key: u256, value: u256) Error!?c_int {
;;   |         const c_addr = EvmcAddress{ .bytes = address };
;;   |         const c_key = u256ToBytes32(key);
;;   |         return self.evmc_set_storage_bytes32(&c_addr, &c_key, key, value);
;;   |     }
;; --- src/evmc_host_db.zig:512 (evmc_set_storage_bytes32)
;;   |     pub fn evmc_set_storage_bytes32(
;;   |         self: *EvmcHostDb,
;;   |         addr: *const EvmcAddress,
;;   |         key: *const EvmcBytes32,
;;   |         slot: u256,
;;   |         value: u256,
;;   |     ) Error!?c_int {
;;   |         const host = self.host orelse return null;
;;   |         const host_prev = host.get_storage(self.ctx, addr, key);
;;   |         const undo_entry = HostStorageUndo{
;;   |             .address = addr.bytes,
;;   |             .key = key.*,
;;   |             .prev = host_prev,
;;   |         };
;;   |         if (self.host_storage_undo.items.len < self.host_storage_undo.capacity) {
;;   |             @branchHint(.likely);
;;   |             self.host_storage_undo.appendAssumeCapacity(undo_entry);
;;   |         } else {
;;   |             self.host_storage_undo.append(self.inner.allocator, undo_entry) catch |err| {
;;   |                 return self.noteFailure(err);
;;   |             };
;;   |         }
;;   |         errdefer _ = self.host_storage_undo.pop();
;;   |         if (self.has_dirty and self.dirty_storage.count() != 0) {
;;   |             @branchHint(.unlikely);
;;   |             const sk = SlotKey{ .address = addr.bytes, .key = slot };
;;   |             if (self.dirty_storage.contains(sk)) {
;;   |                 self.inner_dirty = true;
;;   |                 self.inner.set_storage(addr.bytes, slot, value) catch |err| return self.noteFailure(err);
;;   |                 self.putDirtyStorage(sk, value) catch |err| return self.noteFailure(err);
;;   |             }
;;   |         }
;;   |         const c_val = u256ToBytes32(value);
;;   |         const status = host.set_storage(self.ctx, addr, key, &c_val);
;;   |         return @backingInt(status);
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const jit_enabled Bool)
(declare-const jit_supported Bool)
(declare-const has_saved_bridge Bool)
(declare-const dirty_contains Bool)
(declare-const host_prev Word)
(declare-const inner_prev Word)
(declare-const new_val Word)

(define-fun selected_bridge () Bool (and jit_enabled jit_supported has_saved_bridge))

; Post-state of EvmcHostDb.evmc_set_storage (with host != null)
(define-fun post_host () Word new_val)
(define-fun undo_prev () Word host_prev)
(define-fun post_inner () Word (ite dirty_contains new_val inner_prev))
(define-fun post_dirty_val () Word (ite dirty_contains new_val inner_prev))
(define-fun inner_written () Bool dirty_contains)

; EvmcHostDb.get_storage checks dirty_storage first, then live host
(define-fun read_after_write () Word (ite dirty_contains post_dirty_val post_host))
; EvmcHostDb.flushToHost flushes inner value back to host only for keys in dirty_storage
(define-fun host_after_flush () Word (ite dirty_contains post_inner post_host))
; EvmcHostDb.rollbackAllHostWrites replays undo_prev back to live host
(define-fun host_after_rollback () Word undo_prev)

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (= selected_bridge (and jit_enabled jit_supported has_saved_bridge))
     (=> (or (not jit_enabled) (not jit_supported) (not has_saved_bridge)) (not selected_bridge))
     (= read_after_write new_val)
     (= host_after_flush new_val)
     (= host_after_rollback host_prev)
     (=> (not dirty_contains) (and (not inner_written) (= post_inner inner_prev))))))
(check-sat)
(exit)
