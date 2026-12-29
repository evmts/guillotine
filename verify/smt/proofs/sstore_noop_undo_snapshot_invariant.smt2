;; ==========================================================================
;; Theorem : sstore_noop_undo_snapshot_invariant
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For a 2-write SSTORE sequence inside a child snapshot epoch > 0:
;;   `SSTORE(slot, v1); SSTORE(slot, v2); REVERT` starting from initial value `orig`:
;;   when a no-op write (`v1 == orig`) sets `warm_slots.undo_snapshot_ver = 0` (instead of `epoch`),
;;   any subsequent mutating write (`v2 != orig`) sees `undo_snapshot_ver != epoch`, logs `orig`
;;   into the undo log, and guarantees `REVERT` restores `slot == orig` for ALL 256-bit (orig, v1, v2).
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/instructions/handlers_storage.zig:275 (sstore_miss)
;;   |         fn sstore_miss(
;;   |             self: *FrameType,
;;   |             cursor: [*]const Dispatch.Item,
;;   |             sp: [*]WordType,
;;   |             gas: FrameType.GasType,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
;;   |             const hardfork = comptime FrameType.config.hardfork;
;;   |             var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |             const slot = s.pop_unsafe();
;;   |             const value = s.pop_unsafe();
;;   |             const contract_addr = self.contract_address;
;;   |             const evm = self.getEvm();
;;   |             const database = self.getDatabase();
;;   |             const hash = slot_hash.hash(contract_addr.bytes, slot);
;;   |             if (comptime has_fast_slot_update and @hasField(FrameType.config.DatabaseType, "storage_epoch")) {
;;   |                 const ws = evm.getWarmSlotsFor(@intFromPtr(database)) catch {
;;   |                     @branchHint(.cold);
;;   |                     return N.exit(self, .SSTORE, s, gas, .allocation_error);
;;   |                 };
;;   |                 const jv = evm.journal.version;
;;   |                 const av = evm.access_list.version;
;;   |                 const de = database.storage_epoch;
;;   |                 const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
;;   |                 if (entry.has_original and
;;   |                     entry.journal_ver == jv and entry.access_ver == av and
;;   |                     entry.db_epoch == de and entry.slotU256() == slot and
;;   |                     slot_key.bytesEqual(20, &entry.address, &contract_addr.bytes) and !evm.is_static_context())
;;   |                 {
;;   |                     const current_value: u256 = if (entry.slotPtr()) |p| p.* else 0;
;;   |                     const cost = fork_gas.sstoreCostFor(hardfork, .{
;;   |                         .original = entry.originalU256(),
;;   |                         .current = current_value,
;;   |                         .new = value,
;;   |                         .is_cold = false,
;;   |                     });
;;   |                     var gas_after = if (comptime FrameType.gas_checks_disabled)
;;   |                         gas
;;   |                     else
;;   |                         verified_ops.chargeGasChecked(FrameType.GasType, gas, cost.gas) orelse {
;;   |                             @branchHint(.cold);
;;   |                             return N.exit(self, .SSTORE, s, gas, .out_of_gas);
;;   |                         };
;;   |                     if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                         if (cost.state_gas > 0 and !evm.chargeStateGasSigned(FrameType.GasType, cost.state_gas, &gas_after)) {
;;   |                             @branchHint(.cold);
;;   |                             return N.exit(self, .SSTORE, s, gas, .out_of_gas);
;;   |                         }
;;   |                     }
;;   |                     if (value != current_value) {
;;   |                         if (!entry.original_recorded) {
;;   |                             evm.record_storage_change_hashed(contract_addr, slot, hash, entry.originalU256()) catch {
;;   |                                 @branchHint(.cold);
;;   |                                 return N.exit(self, .SSTORE, s, gas_after, .allocation_error);
;;   |                             };
;;   |                             entry.original_recorded = true;
;;   |                         }
;;   |                         const snap_ep = database.snapshot_epoch;
;;   |                         if (entry.writable) {
;;   |                             if (entry.slotPtr()) |slot_ptr| {
;;   |                                 const fast_ok = if (entry.undo_snapshot_ver == snap_ep and (current_value == 0) == (value == 0)) blk: {
;;   |                                     @branchHint(.likely);
;;   |                                     slot_ptr.* = value;
;;   |                                     break :blk true;
;;   |                                 } else blk: {
;;   |                                     const ok = database.try_update_slot_fast(contract_addr.bytes, slot, hash, slot_ptr, current_value, value);
;;   |                                     if (ok) entry.undo_snapshot_ver = snap_ep;
;;   |                                     break :blk ok;
;;   |                                 };
;;   |                                 if (fast_ok) {
;;   |                                     @branchHint(.likely);
;;   |                                     if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                                         if (cost.state_gas_refund > 0) evm.refundStateGasSigned(FrameType.GasType, cost.state_gas_refund, &gas_after);
;;   |                                     }
;;   |                                     if (cost.refund > 0) {
;;   |                                         evm.add_gas_refund(@intCast(cost.refund));
;;   |                                     } else if (cost.refund < 0) {
;;   |                                         const taken_back: u64 = @intCast(-cost.refund);
;;   |                                         if (taken_back > evm.gas_refund_counter) {
;;   |                                             @branchHint(.cold);
;;   |                                             return N.exit(self, .SSTORE, s, gas_after, .gas_overflow);
;;   |                                         }
;;   |                                         evm.gas_refund_counter -= taken_back;
;;   |                                     }
;;   |                                     return N.next(self, .SSTORE, cursor, s, gas_after);
;;   |                                 }
;;   |                             }
;;   |                         }
;;   |                         const new_ptr = database.set_storage_hashed_ptr(contract_addr.bytes, slot, hash, value) catch |err| {
;;   |                             @branchHint(.cold);
;;   |                             return N.exit(self, .SSTORE, s, gas_after, if (err == error.WriteProtection) .write_protection else .allocation_error);
;;   |                         };
;;   |                         entry.db_epoch = database.storage_epoch;
;;   |                         entry.undo_snapshot_ver = snap_ep;
;;   |                         entry.setSlotPtr(new_ptr);
;;   |                         entry.writable = true;
;;   |                     }
;;   |                     if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                         if (cost.state_gas_refund > 0) evm.refundStateGasSigned(FrameType.GasType, cost.state_gas_refund, &gas_after);
;;   |                     }
;;   |                     if (cost.refund > 0) {
;;   |                         evm.add_gas_refund(@intCast(cost.refund));
;;   |                     } else if (cost.refund < 0) {
;;   |                         const taken_back: u64 = @intCast(-cost.refund);
;;   |                         if (taken_back > evm.gas_refund_counter) {
;;   |                             @branchHint(.cold);
;;   |                             return N.exit(self, .SSTORE, s, gas_after, .gas_overflow);
;;   |                         }
;;   |                         evm.gas_refund_counter -= taken_back;
;;   |                     }
;;   |                     return N.next(self, .SSTORE, cursor, s, gas_after);
;;   |                 }
;;   |             }
;;   |             const read_entry = if (comptime has_fast_slot_update)
;;   |                 database.read_storage_entry_hashed(contract_addr.bytes, slot, hash)
;;   |             else if (comptime read_can_fail)
;;   |                 .{
;;   |                     .value = database.read_storage_hashed(contract_addr.bytes, slot, hash) catch {
;;   |                         @branchHint(.cold);
;;   |                         return N.exit(self, .SSTORE, s, gas, .allocation_error);
;;   |                     },
;;   |                     .slot_ptr = @as(?*u256, null),
;;   |                     .writable = false,
;;   |                 }
;;   |             else
;;   |                 .{ .value = database.read_storage_hashed(contract_addr.bytes, slot, hash), .slot_ptr = @as(?*u256, null), .writable = false };
;;   |             const current_value = read_entry.value;
;;   |             const access_cost = evm.access_storage_slot_hashed(contract_addr, slot, hash) catch {
;;   |                 @branchHint(.cold);
;;   |                 return N.exit(self, .SSTORE, s, gas, .allocation_error);
;;   |             };
;;   |             const is_cold = access_cost == cold_sload_cost;
;;   |             const original_opt = evm.get_original_storage_hashed(contract_addr, slot, hash);
;;   |             const original_value: WordType = original_opt orelse current_value;
;;   |             const cost = fork_gas.sstoreCostFor(hardfork, .{
;;   |                 .original = original_value,
;;   |                 .current = current_value,
;;   |                 .new = value,
;;   |                 .is_cold = is_cold,
;;   |                 .cold_cost = cold_sload_cost,
;;   |             });
;;   |             var gas_after = if (comptime FrameType.gas_checks_disabled)
;;   |                 gas
;;   |             else
;;   |                 verified_ops.chargeGasChecked(FrameType.GasType, gas, cost.gas) orelse {
;;   |                     @branchHint(.cold);
;;   |                     return N.exit(self, .SSTORE, s, gas, .out_of_gas);
;;   |                 };
;;   |             if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                 if (cost.state_gas > 0 and !evm.chargeStateGasSigned(FrameType.GasType, cost.state_gas, &gas_after)) {
;;   |                     @branchHint(.cold);
;;   |                     return N.exit(self, .SSTORE, s, gas, .out_of_gas);
;;   |                 }
;;   |             }
;;   |             if (evm.is_static_context()) {
;;   |                 @branchHint(.cold);
;;   |                 return N.exit(self, .SSTORE, s, gas_after, .write_protection);
;;   |             }
;;   |             var final_slot_ptr: ?*u256 = read_entry.slot_ptr;
;;   |             var final_writable: bool = read_entry.writable;
;;   |             if (value != current_value) {
;;   |                 if (original_opt == null) {
;;   |                     evm.record_storage_change_hashed(contract_addr, slot, hash, original_value) catch {
;;   |                         @branchHint(.cold);
;;   |                         return N.exit(self, .SSTORE, s, gas_after, .allocation_error);
;;   |                     };
;;   |                 }
;;   |                 const updated_fast = if (comptime has_fast_slot_update) blk: {
;;   |                     if (read_entry.writable) {
;;   |                         if (read_entry.slot_ptr) |slot_ptr| {
;;   |                             break :blk database.try_update_slot_fast(contract_addr.bytes, slot, hash, slot_ptr, current_value, value);
;;   |                         }
;;   |                     }
;;   |                     break :blk false;
;;   |                 } else false;
;;   |                 if (!updated_fast) {
;;   |                     if (comptime has_fast_slot_update and @hasDecl(FrameType.config.DatabaseType, "set_storage_hashed_ptr")) {
;;   |                         final_slot_ptr = (if (!read_entry.writable and comptime @hasDecl(FrameType.config.DatabaseType, "set_absent_storage_hashed_ptr"))
;;   |                             database.set_absent_storage_hashed_ptr(contract_addr.bytes, slot, hash, value)
;;   |                         else
;;   |                             database.set_storage_hashed_ptr(contract_addr.bytes, slot, hash, value)) catch |err| {
;;   |                             @branchHint(.cold);
;;   |                             return N.exit(self, .SSTORE, s, gas_after, if (err == error.WriteProtection) .write_protection else .allocation_error);
;;   |                         };
;;   |                         final_writable = true;
;;   |                     } else {
;;   |                         database.set_storage_hashed(contract_addr.bytes, slot, hash, value) catch |err| {
;;   |                             @branchHint(.cold);
;;   |                             return N.exit(self, .SSTORE, s, gas_after, if (err == error.WriteProtection) .write_protection else .allocation_error);
;;   |                         };
;;   |                         final_slot_ptr = null;
;;   |                         final_writable = false;
;;   |                     }
;;   |                 }
;;   |             }
;;   |             if (comptime has_fast_slot_update and @hasField(FrameType.config.DatabaseType, "storage_epoch")) {
;;   |                 if (final_slot_ptr != null or value == 0) {
;;   |                     const ws = evm.getWarmSlotsFor(@intFromPtr(database)) catch {
;;   |                         @branchHint(.cold);
;;   |                         return N.exit(self, .SSTORE, s, gas_after, .allocation_error);
;;   |                     };
;;   |                     const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
;;   |                     entry.* = FrameType.Evm.WarmSlotEntry.make(
;;   |                         slot,
;;   |                         original_value,
;;   |                         evm.journal.version,
;;   |                         evm.access_list.version,
;;   |                         database.storage_epoch,
;;   |                         if (value != current_value) database.snapshot_epoch else 0,
;;   |                         final_slot_ptr,
;;   |                         contract_addr.bytes,
;;   |                         true,
;;   |                         original_opt != null or value != current_value,
;;   |                         final_writable,
;;   |                     );
;;   |                 }
;;   |             }
;;   |             if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                 if (cost.state_gas_refund > 0) evm.refundStateGasSigned(FrameType.GasType, cost.state_gas_refund, &gas_after);
;;   |             }
;;   |             if (cost.refund > 0) {
;;   |                 evm.add_gas_refund(@intCast(cost.refund));
;;   |             } else if (cost.refund < 0) {
;;   |                 const taken_back: u64 = @intCast(-cost.refund);
;;   |                 if (taken_back > evm.gas_refund_counter) {
;;   |                     @branchHint(.cold);
;;   |                     return N.exit(self, .SSTORE, s, gas_after, .gas_overflow);
;;   |                 }
;;   |                 evm.gas_refund_counter -= taken_back;
;;   |             }
;;   |             return N.next(self, .SSTORE, cursor, s, gas_after);
;;   |         }
;; --- src/jit/evm_bridge.zig:872 (sstoreMiss)
;;   |         noinline fn sstoreMiss(
;;   |             ctx: *JitContext,
;;   |             state: *State,
;;   |             addr: primitives.Address,
;;   |             slot: u256,
;;   |             value: u256,
;;   |             warm_hit: ?*EvmType.WarmSlotEntry,
;;   |         ) u32 {
;;   |             const frame = state.frame;
;;   |             const evm = frame.getEvm();
;;   |             const db = frame.getDatabase();
;;   |             const hash = slot_hash.hash(addr.bytes, slot);
;;   |             if (comptime has_warm_slots) {
;;   |                 if (warm_hit) |entry| {
;;   |                     const current: u256 = if (entry.slotPtr()) |p| p.* else 0;
;;   |                     const cost = fork_gas.sstoreCostFor(hardfork, .{
;;   |                         .original = entry.originalU256(),
;;   |                         .current = current,
;;   |                         .new = value,
;;   |                         .is_cold = false,
;;   |                     });
;;   |                     if (!hasGas(ctx.gas_remaining, cost.gas)) {
;;   |                         @branchHint(.cold);
;;   |                         state.exit = .out_of_gas;
;;   |                         return exitCode(.out_of_gas);
;;   |                     }
;;   |                     ctx.gas_remaining -= @intCast(cost.gas);
;;   |                     if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                         if (cost.state_gas > 0 and !evm.chargeStateGasSigned(i64, cost.state_gas, &ctx.gas_remaining)) {
;;   |                             @branchHint(.cold);
;;   |                             state.exit = .out_of_gas;
;;   |                             return exitCode(.out_of_gas);
;;   |                         }
;;   |                     }
;;   |                     if (value != current) {
;;   |                         if (!entry.original_recorded) {
;;   |                             evm.record_storage_change_hashed(addr, slot, hash, entry.originalU256()) catch {
;;   |                                 @branchHint(.cold);
;;   |                                 state.exit = .allocation_error;
;;   |                                 return haltCode(.allocation_error);
;;   |                             };
;;   |                             entry.original_recorded = true;
;;   |                         }
;;   |                         const snap_ep = db.snapshot_epoch;
;;   |                         const fast_ok = if (entry.writable) blk: {
;;   |                             if (entry.slotPtr()) |slot_ptr| {
;;   |                                 if (entry.undo_snapshot_ver == snap_ep and (current == 0) == (value == 0)) {
;;   |                                     @branchHint(.likely);
;;   |                                     slot_ptr.* = value;
;;   |                                     break :blk true;
;;   |                                 }
;;   |                                 const ok = db.try_update_slot_fast(addr.bytes, slot, hash, slot_ptr, current, value);
;;   |                                 if (ok) entry.undo_snapshot_ver = snap_ep;
;;   |                                 break :blk ok;
;;   |                             }
;;   |                             break :blk false;
;;   |                         } else false;
;;   |                         if (!fast_ok) {
;;   |                             const new_ptr = db.set_storage_hashed_ptr(addr.bytes, slot, hash, value) catch |err| {
;;   |                                 @branchHint(.cold);
;;   |                                 state.exit = if (err == error.WriteProtection) .write_protection else .allocation_error;
;;   |                                 return haltCode(state.exit.?);
;;   |                             };
;;   |                             entry.db_epoch = db.storage_epoch;
;;   |                             entry.undo_snapshot_ver = snap_ep;
;;   |                             entry.setSlotPtr(new_ptr);
;;   |                             entry.writable = true;
;;   |                         }
;;   |                     }
;;   |                     if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                         if (cost.state_gas_refund > 0) evm.refundStateGasSigned(i64, cost.state_gas_refund, &ctx.gas_remaining);
;;   |                     }
;;   |                     if (!applySstoreRefund(evm, state, cost.refund)) return exitCode(.out_of_gas);
;;   |                     ctx.stack_ptr = ctx.stack_ptr + 2;
;;   |                     return 0;
;;   |                 }
;;   |             }
;;   |             const read_entry = if (comptime has_fast_slot_update)
;;   |                 db.read_storage_entry_hashed(addr.bytes, slot, hash)
;;   |             else if (comptime read_can_fail)
;;   |                 .{
;;   |                     .value = db.read_storage_hashed(addr.bytes, slot, hash) catch {
;;   |                         @branchHint(.cold);
;;   |                         state.exit = .allocation_error;
;;   |                         return haltCode(.allocation_error);
;;   |                     },
;;   |                     .slot_ptr = @as(?*u256, null),
;;   |                     .writable = false,
;;   |                 }
;;   |             else
;;   |                 .{ .value = db.read_storage_hashed(addr.bytes, slot, hash), .slot_ptr = @as(?*u256, null), .writable = false };
;;   |             const current = read_entry.value;
;;   |             const access_cost = evm.access_storage_slot_hashed(addr, slot, hash) catch {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .allocation_error;
;;   |                 return haltCode(.allocation_error);
;;   |             };
;;   |             const original_opt = evm.get_original_storage_hashed(addr, slot, hash);
;;   |             const original = original_opt orelse current;
;;   |             const cost = fork_gas.sstoreCostFor(hardfork, .{
;;   |                 .original = original,
;;   |                 .current = current,
;;   |                 .new = value,
;;   |                 .is_cold = access_cost == cold_sload_cost,
;;   |                 .cold_cost = cold_sload_cost,
;;   |             });
;;   |             if (!hasGas(ctx.gas_remaining, cost.gas)) {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .out_of_gas;
;;   |                 return exitCode(.out_of_gas);
;;   |             }
;;   |             ctx.gas_remaining -= @intCast(cost.gas);
;;   |             if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                 if (cost.state_gas > 0 and !evm.chargeStateGasSigned(i64, cost.state_gas, &ctx.gas_remaining)) {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .out_of_gas;
;;   |                     return exitCode(.out_of_gas);
;;   |                 }
;;   |             }
;;   |             var final_slot_ptr: ?*u256 = read_entry.slot_ptr;
;;   |             var final_writable: bool = read_entry.writable;
;;   |             if (value != current) {
;;   |                 if (original_opt == null) {
;;   |                     evm.record_storage_change_hashed(addr, slot, hash, original) catch {
;;   |                         @branchHint(.cold);
;;   |                         state.exit = .allocation_error;
;;   |                         return haltCode(.allocation_error);
;;   |                     };
;;   |                 }
;;   |                 const updated_fast = if (comptime has_fast_slot_update) blk: {
;;   |                     if (read_entry.writable) {
;;   |                         if (read_entry.slot_ptr) |slot_ptr| {
;;   |                             break :blk db.try_update_slot_fast(addr.bytes, slot, hash, slot_ptr, current, value);
;;   |                         }
;;   |                     }
;;   |                     break :blk false;
;;   |                 } else false;
;;   |                 if (!updated_fast) {
;;   |                     if (comptime has_fast_slot_update and @hasDecl(EvmType.Db, "set_storage_hashed_ptr")) {
;;   |                         final_slot_ptr = (if (!read_entry.writable and comptime @hasDecl(EvmType.Db, "set_absent_storage_hashed_ptr"))
;;   |                             db.set_absent_storage_hashed_ptr(addr.bytes, slot, hash, value)
;;   |                         else
;;   |                             db.set_storage_hashed_ptr(addr.bytes, slot, hash, value)) catch |err| {
;;   |                             @branchHint(.cold);
;;   |                             state.exit = if (err == error.WriteProtection) .write_protection else .allocation_error;
;;   |                             return haltCode(state.exit.?);
;;   |                         };
;;   |                         final_writable = true;
;;   |                     } else {
;;   |                         db.set_storage_hashed(addr.bytes, slot, hash, value) catch |err| {
;;   |                             @branchHint(.cold);
;;   |                             state.exit = if (err == error.WriteProtection) .write_protection else .allocation_error;
;;   |                             return haltCode(state.exit.?);
;;   |                         };
;;   |                         final_slot_ptr = null;
;;   |                         final_writable = false;
;;   |                     }
;;   |                 }
;;   |             }
;;   |             if (comptime has_warm_slots) {
;;   |                 if (final_slot_ptr != null or value == 0) {
;;   |                     if (!populateWarmSlot(
;;   |                         ctx,
;;   |                         evm,
;;   |                         db,
;;   |                         state,
;;   |                         addr,
;;   |                         slot,
;;   |                         true,
;;   |                         original_opt != null or value != current,
;;   |                         final_writable,
;;   |                         if (value != current) db.snapshot_epoch else 0,
;;   |                         original,
;;   |                         final_slot_ptr,
;;   |                     )) return haltCode(.allocation_error);
;;   |                 }
;;   |             }
;;   |             if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                 if (cost.state_gas_refund > 0) evm.refundStateGasSigned(i64, cost.state_gas_refund, &ctx.gas_remaining);
;;   |             }
;;   |             if (!applySstoreRefund(evm, state, cost.refund)) return exitCode(.out_of_gas);
;;   |             ctx.stack_ptr = ctx.stack_ptr + 2;
;;   |             return 0;
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const orig Word)
(declare-const v1 Word)
(declare-const v2 Word)
(declare-const epoch (_ BitVec 32))
; Step 1: SSTORE(slot, v1) with snapshot_epoch = epoch
(define-fun mut1 () Bool (not (= v1 orig)))
(define-fun undo_logged1 () Bool mut1)
(define-fun undo_val1 () Word orig)
(define-fun undo_ver1 () (_ BitVec 32) (ite mut1 epoch #x00000000))
(define-fun cur1 () Word (ite mut1 v1 orig))
; Step 2: SSTORE(slot, v2) checking warm_slots.undo_snapshot_ver == epoch
(define-fun mut2 () Bool (not (= v2 cur1)))
(define-fun need_log2 () Bool (and mut2 (not (= undo_ver1 epoch))))
(define-fun undo_logged2 () Bool (or undo_logged1 need_log2))
(define-fun undo_val2 () Word (ite undo_logged1 undo_val1 cur1))
(define-fun cur2 () Word (ite mut2 v2 cur1))
; Step 3: REVERT restores undo_val2 iff undo_logged2, else keeps cur2
(define-fun after_revert () Word (ite undo_logged2 undo_val2 cur2))

;; ---- Hypotheses
; active child snapshot epoch > 0
(assert (bvugt epoch #x00000000))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (= after_revert orig)))
(check-sat)
(exit)
