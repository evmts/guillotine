;; ==========================================================================
;; Theorem : sstore_warm_inplace_equiv
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 256-bit `(original, current, new)` satisfying the warm in-place guard
;;   `(current == new) \/ ((current == 0) == (new == 0))` and ALL hardfork regimes
;;   (`legacy`, `istanbul`, `berlin_to_osaka`, `amsterdam`):
;;   `fork_gas.sstoreCostWarmInplace(hardfork, original, current, new)` equals
;;   `fork_gas.sstoreCostCold(hardfork, original, current, new, is_cold = false, cold_cost)`
;;   across `(gas, refund, state_gas, state_gas_refund)`, AND always satisfies
;;   `refund >= 0`, `state_gas == 0`, `state_gas_refund == 0`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/frame/fork_gas.zig:96 (sstoreCostWarmInplace)
;;   | pub inline fn sstoreCostWarmInplace(
;;   |     comptime hardfork: Hardfork,
;;   |     original: u256,
;;   |     current: u256,
;;   |     new: u256,
;;   | ) SstoreCost {
;;   |     if (comptime sstoreScheme(hardfork) == .legacy) {
;;   |         return .{ .gas = sstore_reset_gas, .refund = 0 };
;;   |     }
;;   |     const noop_gas = comptime sstoreNoopGas(hardfork);
;;   |     const reset_gas: u64 = comptime if (hardfork.isAtLeast(.BERLIN)) sstore_reset_gas - cold_sload_cost else sstore_reset_gas;
;;   |     if (current == new) return .{ .gas = noop_gas, .refund = 0 };
;;   |     if (original == current) return .{ .gas = reset_gas, .refund = 0 };
;;   |     const refund: i64 = if (original == new) @as(i64, @intCast(reset_gas - noop_gas)) else 0;
;;   |     return .{ .gas = noop_gas, .refund = refund };
;;   | }
;; --- src/instructions/handlers_storage.zig:188 (sstore)
;;   |         pub fn sstore(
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
;;   |             if (comptime hashed and fork_gas.sstoreHasSentry(hardfork)) {
;;   |                 if (comptime !FrameType.gas_checks_disabled) {
;;   |                     if (gas <= @as(FrameType.GasType, @intCast(fork_gas.sstore_sentry_gas))) {
;;   |                         @branchHint(.cold);
;;   |                         return @call(
;;   |                             handler_abi.tail_mod,
;;   |                             N.outlined(sstore_general_handler),
;;   |                             .{ self, cursor, sp, gas, t0, t1, t2, t3 },
;;   |                         );
;;   |                     }
;;   |                 }
;;   |                 var s = N.StackView.init(sp, t0, t1, t2, t3);
;;   |                 N.before(self, .SSTORE, cursor, s, gas);
;;   |                 if (comptime has_fast_slot_update and @hasField(FrameType.config.DatabaseType, "storage_epoch")) {
;;   |                     const evm = self.getEvm();
;;   |                     if (evm.warm_slots) |ws| {
;;   |                         const database = self.getDatabase();
;;   |                         if (evm.warm_slots_db_ptr == @intFromPtr(database)) {
;;   |                             const slot = s.peek_unsafe();
;;   |                             const value = s.sp[1];
;;   |                             const contract_addr = self.contract_address;
;;   |                             const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
;;   |                             if (entry.has_original and
;;   |                                 entry.journal_ver == evm.journal.version and
;;   |                                 entry.access_ver == evm.access_list.version and
;;   |                                 entry.db_epoch == database.storage_epoch and entry.slotU256() == slot and
;;   |                                 slot_key.bytesEqual(20, &entry.address, &contract_addr.bytes) and !evm.is_static_context())
;;   |                             {
;;   |                                 const slot_ptr = entry.slotPtr();
;;   |                                 const current_value: u256 = if (slot_ptr) |p| p.* else 0;
;;   |                                 const can_inplace = (value == current_value) or
;;   |                                     (entry.writable and entry.original_recorded and slot_ptr != null and
;;   |                                         entry.undo_snapshot_ver == database.snapshot_epoch and
;;   |                                         (current_value == 0) == (value == 0));
;;   |                                 if (can_inplace) {
;;   |                                     @branchHint(.likely);
;;   |                                     s.drop_unsafe(2);
;;   |                                     const cost = fork_gas.sstoreCostWarmInplace(
;;   |                                         hardfork,
;;   |                                         entry.originalU256(),
;;   |                                         current_value,
;;   |                                         value,
;;   |                                     );
;;   |                                     const gas_after = if (comptime FrameType.gas_checks_disabled)
;;   |                                         gas
;;   |                                     else
;;   |                                         verified_ops.chargeGasChecked(FrameType.GasType, gas, cost.gas) orelse {
;;   |                                             @branchHint(.cold);
;;   |                                             return N.exit(self, .SSTORE, s, gas, .out_of_gas);
;;   |                                         };
;;   |                                     if (value != current_value) {
;;   |                                         slot_ptr.?.* = value;
;;   |                                     }
;;   |                                     if (cost.refund > 0) {
;;   |                                         evm.gas_refund_counter += @intCast(cost.refund);
;;   |                                     }
;;   |                                     return N.next(self, .SSTORE, cursor, s, gas_after);
;;   |                                 }
;;   |                             }
;;   |                         }
;;   |                     }
;;   |                     return @call(
;;   |                         handler_abi.tail_mod,
;;   |                         N.outlined(sstore_miss),
;;   |                         .{ self, cursor, sp, gas, t0, t1, t2, t3 },
;;   |                     );
;;   |                 }
;;   |                 return @call(handler_abi.tail_mod, N.outlined(sstore_miss), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             return @call(
;;   |                 handler_abi.tail_mod,
;;   |                 N.outlined(sstore_general_handler),
;;   |                 .{ self, cursor, sp, gas, t0, t1, t2, t3 },
;;   |             );
;;   |         }
;; --- src/frame/tco_tier0.zig:2007 (opSstore)
;;   |         fn opSstore(
;;   |             ctx: *Context,
;;   |             pc: [*]const u8,
;;   |             sp: [*]Word,
;;   |             gas_in: Gas,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) ExitCode {
;;   |             if (underflows(0x55, ctx, sp)) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitUnderflow), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
;;   |             }
;;   |             if (comptime has_evmc_storage and fork_gas.sstoreHasSentry(hardfork) and !hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                 return @call(handler_abi.tail_mod, outlined(&opSstoreEvmc), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
;;   |             }
;;   |             if (comptime hashed_sstore and fork_gas.sstoreHasSentry(hardfork)) {
;;   |                 if (gas_in <= @as(Gas, @intCast(fork_gas.sstore_sentry_gas))) {
;;   |                     @branchHint(.cold);
;;   |                     return @call(
;;   |                         handler_abi.tail_mod,
;;   |                         outlined(&delegateCharged),
;;   |                         .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 },
;;   |                     );
;;   |                 }
;;   |                 if (comptime has_warm_slots) {
;;   |                     const evm = ctx.evm;
;;   |                     if (evm.warm_slots) |ws| {
;;   |                         const database = ctx.frame.getDatabase();
;;   |                         if (evm.warm_slots_db_ptr == @intFromPtr(database)) {
;;   |                             const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
;;   |                             const value = sp[1];
;;   |                             const contract_addr = ctx.frame.contract_address;
;;   |                             const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
;;   |                             if (entry.has_original and
;;   |                                 entry.journal_ver == evm.journal.version and entry.access_ver == evm.access_list.version and
;;   |                                 entry.db_epoch == database.storage_epoch and entry.slotU256() == slot and
;;   |                                 slot_key.bytesEqual(20, &entry.address, &contract_addr.bytes) and !evm.is_static_context())
;;   |                             {
;;   |                                 const slot_ptr = entry.slotPtr();
;;   |                                 const current_value: u256 = if (slot_ptr) |p| p.* else 0;
;;   |                                 const can_inplace = (value == current_value) or
;;   |                                     (entry.writable and entry.original_recorded and slot_ptr != null and
;;   |                                         entry.undo_snapshot_ver == database.snapshot_epoch and
;;   |                                         (current_value == 0) == (value == 0));
;;   |                                 if (can_inplace) {
;;   |                                     @branchHint(.likely);
;;   |                                     const new_sp = sp + 2;
;;   |                                     const cost = fork_gas.sstoreCostWarmInplace(
;;   |                                         hardfork,
;;   |                                         entry.originalU256(),
;;   |                                         current_value,
;;   |                                         value,
;;   |                                     );
;;   |                                     const gas_after = verified_ops.chargeGasChecked(Gas, gas_in, cost.gas) orelse {
;;   |                                         @branchHint(.cold);
;;   |                                         flush(ctx, new_sp, 0, new_sp[0]);
;;   |                                         return .out_of_gas;
;;   |                                     };
;;   |                                     if (value != current_value) {
;;   |                                         slot_ptr.?.* = value;
;;   |                                     }
;;   |                                     if (cost.refund > 0) {
;;   |                                         evm.gas_refund_counter += @intCast(cost.refund);
;;   |                                     }
;;   |                                     return nextAfterBlockOp(ctx, pc, new_sp, gas_after, new_sp[0]);
;;   |                                 }
;;   |                             }
;;   |                         }
;;   |                     }
;;   |                 }
;;   |                 return @call(handler_abi.tail_mod, outlined(&opSstoreMiss), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
;;   |             }
;;   |             return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
;;   |         }
;; --- src/jit/evm_bridge.zig:805 (sstoreDirect)
;;   |         fn sstoreDirect(raw: *anyopaque) callconv(.c) u32 {
;;   |             const ctx: *JitContext = @ptrCast(@alignCast(raw));
;;   |             if (comptime !(hashed_storage and fork_gas.sstoreHasSentry(hardfork))) return runOp(ctx, 0x55, true);
;;   |             const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
;;   |             const frame = state.frame;
;;   |             const evm = frame.getEvm();
;;   |             if (ctx.gas_remaining <= @as(i64, @intCast(fork_gas.sstore_sentry_gas))) {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .out_of_gas;
;;   |                 return exitCode(.out_of_gas);
;;   |             }
;;   |             if (evm.is_static_context()) {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .write_protection;
;;   |                 return haltCode(.write_protection);
;;   |             }
;;   |             const sp = ctx.stack_ptr;
;;   |             const slot = sp[0];
;;   |             const value = sp[1];
;;   |             const addr = frame.contract_address;
;;   |             var warm_hit: ?*EvmType.WarmSlotEntry = null;
;;   |             if (comptime has_warm_slots) {
;;   |                 if (evm.warm_slots) |ws| {
;;   |                     const db = frame.getDatabase();
;;   |                     if (evm.warm_slots_db_ptr == @intFromPtr(db)) {
;;   |                         const entry = &ws[EvmType.warmSlotIndex(addr.bytes, slot)];
;;   |                         if (entry.has_original and
;;   |                             entry.journal_ver == evm.journal.version and
;;   |                             entry.access_ver == evm.access_list.version and
;;   |                             entry.db_epoch == db.storage_epoch and entry.slotU256() == slot and
;;   |                             slot_key.bytesEqual(20, &entry.address, &addr.bytes))
;;   |                         {
;;   |                             const slot_ptr = entry.slotPtr();
;;   |                             const current: u256 = if (slot_ptr) |p| p.* else 0;
;;   |                             const can_inplace = (value == current) or
;;   |                                 (entry.writable and entry.original_recorded and slot_ptr != null and
;;   |                                     entry.undo_snapshot_ver == db.snapshot_epoch and
;;   |                                     (current == 0) == (value == 0));
;;   |                             if (can_inplace) {
;;   |                                 @branchHint(.likely);
;;   |                                 const cost = fork_gas.sstoreCostWarmInplace(
;;   |                                     hardfork,
;;   |                                     entry.originalU256(),
;;   |                                     current,
;;   |                                     value,
;;   |                                 );
;;   |                                 if (!hasGas(ctx.gas_remaining, cost.gas)) {
;;   |                                     @branchHint(.cold);
;;   |                                     state.exit = .out_of_gas;
;;   |                                     return exitCode(.out_of_gas);
;;   |                                 }
;;   |                                 ctx.gas_remaining -= @intCast(cost.gas);
;;   |                                 if (value != current) slot_ptr.?.* = value;
;;   |                                 if (cost.refund > 0) evm.gas_refund_counter += @intCast(cost.refund);
;;   |                                 ctx.stack_ptr = sp + 2;
;;   |                                 return 0;
;;   |                             }
;;   |                             warm_hit = entry;
;;   |                         }
;;   |                     }
;;   |                 }
;;   |             }
;;   |             return sstoreMiss(ctx, state, addr, slot, value, warm_hit);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const original Word)
(declare-const current Word)
(declare-const new_val Word)
(declare-const regime (_ BitVec 2))
(define-fun Z () Word #x0000000000000000000000000000000000000000000000000000000000000000)
(define-fun is_legacy () Bool (= regime #b00))
(define-fun is_istanbul () Bool (= regime #b01))
(define-fun is_berlin () Bool (or (= regime #b10) (= regime #b11)))
(define-fun is_amsterdam () Bool (= regime #b11))
(define-fun noop_gas () (_ BitVec 64) (ite is_berlin #x0000000000000064 #x0000000000000320))
(define-fun reset_gas () (_ BitVec 64) (ite is_berlin #x0000000000000b54 #x0000000000001388))
(define-fun set_gas () (_ BitVec 64) #x0000000000004e20)
(define-fun clear_ref () (_ BitVec 64) (ite is_berlin #x00000000000012c0 #x0000000000003a98))
(define-fun ams_state () (_ BitVec 64) #x0000000000003a98)
; Full reference sstoreCostCold(..., is_cold = false):
(define-fun ref_gas () (_ BitVec 64)
  (ite is_legacy
    (ite (and (= current Z) (not (= new_val Z))) set_gas #x0000000000001388)
    (ite (= current new_val) noop_gas
      (ite (= original current)
        (ite (= original Z) (ite is_amsterdam reset_gas set_gas) reset_gas)
        noop_gas))))
(define-fun ref_dirty_clr () (_ BitVec 64)
  (ite (not (= original Z))
    (ite (= current Z) (bvneg clear_ref)
      (ite (= new_val Z) clear_ref #x0000000000000000))
    #x0000000000000000))
(define-fun ref_dirty_rest () (_ BitVec 64)
  (ite (= original new_val)
    (ite (= original Z)
      (ite is_amsterdam (bvsub reset_gas noop_gas) (bvsub set_gas noop_gas))
      (bvsub reset_gas noop_gas))
    #x0000000000000000))
(define-fun ref_refund () (_ BitVec 64)
  (ite is_legacy
    (ite (and (not (= current Z)) (= new_val Z)) #x0000000000003a98 #x0000000000000000)
    (ite (= current new_val) #x0000000000000000
      (ite (= original current)
        (ite (and (not (= original Z)) (= new_val Z)) clear_ref #x0000000000000000)
        (bvadd ref_dirty_clr ref_dirty_rest)))))
(define-fun ref_state_gas () (_ BitVec 64)
  (ite (and (not is_legacy) (not (= current new_val)) (= original current) (= original Z) is_amsterdam)
    ams_state #x0000000000000000))
(define-fun ref_state_ref () (_ BitVec 64)
  (ite (and (not is_legacy) (not (= current new_val)) (not (= original current)) (= original new_val) (= original Z) is_amsterdam)
    ams_state #x0000000000000000))
; Optimized inline sstoreCostWarmInplace:
(define-fun opt_gas () (_ BitVec 64)
  (ite is_legacy #x0000000000001388
    (ite (= current new_val) noop_gas
      (ite (= original current) reset_gas noop_gas))))
(define-fun opt_refund () (_ BitVec 64)
  (ite is_legacy #x0000000000000000
    (ite (= current new_val) #x0000000000000000
      (ite (= original current) #x0000000000000000
        (ite (= original new_val) (bvsub reset_gas noop_gas) #x0000000000000000)))))

;; ---- Hypotheses
; warm in-place precondition: noop or same non-zero-ness
(assert (or (= current new_val) (= (= current Z) (= new_val Z))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (= opt_gas ref_gas)
     (= opt_refund ref_refund)
     (= ref_state_gas #x0000000000000000)
     (= ref_state_ref #x0000000000000000)
     (bvsge opt_refund #x0000000000000000))))
(check-sat)
(exit)
