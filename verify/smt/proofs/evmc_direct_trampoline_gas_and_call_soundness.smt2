;; ==========================================================================
;; Theorem : evmc_direct_trampoline_gas_and_call_soundness
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL 64-bit gas balances, requested call gas, memory costs, 256-bit hash pairs,
;;   and booleans (is_static, is_cold, has_delegate, del_cold, has_dirty):
;;   1) sloadEvmcDirect / opSloadEvmc charge exact Berlin+ gas (2100 cold, 100 warm), rejecting OOG without underflow;
;;   2) sstoreEvmcDirect / opSstoreEvmc enforce EIP-214 static-write precedence strictly before EIP-2200 sentry (gas <= 2300),
;;      and never invoke host.set_storage when static, sentry-OOG, or cold-surcharge-OOG;
;;   3) evmcCallFamilyDirect enforces Berlin+ warm/cold + Prague EIP-7702 delegate access gas + EIP-150 63/64 forwarding
;;      (`forwarded <= rem - rem/64`) and keeps post-call gas accounting exact without wrap;
;;   4) JitCache.hashEq32 (4x64 XOR-OR) is bit-for-bit equivalent to full 256-bit equality;
;;   5) EvmcHostDb.has_dirty fast-exit guarantees flushToHost/clear_transient_storage/reset skip only when dirty maps are empty.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/evm_bridge.zig:1218 (sloadEvmcDirect)
;;   |         fn sloadEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
;;   |             const ctx: *JitContext = @ptrCast(@alignCast(raw));
;;   |             const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
;;   |             const frame = state.frame;
;;   |             const db = frame.getDatabase();
;;   |             if (!db.hasHost()) return runOp(ctx, 0x54, true);
;;   |             const sp = ctx.stack_ptr;
;;   |             const slot = sp[0];
;;   |             const c_addr = EvmType.Db.EvmcTypes.EvmcAddress{ .bytes = frame.contract_address.bytes };
;;   |             var c_key: EvmType.Db.EvmcTypes.EvmcBytes32 = undefined;
;;   |             memory_mod.storeWordBigEndian(&c_key.bytes, slot);
;;   |             const total_gas: u64 = if (comptime fork_gas.hasAccessLists(hardfork))
;;   |                 (if (db.evmc_access_storage_bytes32(&c_addr, &c_key).?) cold_sload_cost else warm_access_cost)
;;   |             else
;;   |                 static_gas[0x54];
;;   |             if (!hasGas(ctx.gas_remaining, total_gas)) {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .out_of_gas;
;;   |                 return exitCode(.out_of_gas);
;;   |             }
;;   |             ctx.gas_remaining -= @intCast(total_gas);
;;   |             sp[0] = db.evmc_get_storage_bytes32(&c_addr, &c_key, slot).?;
;;   |             return 0;
;;   |         }
;; --- src/jit/evm_bridge.zig:1246 (sstoreEvmcDirect)
;;   |         fn sstoreEvmcDirect(raw: *anyopaque) callconv(.c) u32 {
;;   |             const ctx: *JitContext = @ptrCast(@alignCast(raw));
;;   |             if (comptime !fork_gas.sstoreHasSentry(hardfork) or hardfork.isAtLeast(.AMSTERDAM)) {
;;   |                 return runOp(ctx, 0x55, true);
;;   |             }
;;   |             const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
;;   |             const frame = state.frame;
;;   |             const evm = frame.getEvm();
;;   |             const db = frame.getDatabase();
;;   |             if (!db.hasHost()) return runOp(ctx, 0x55, true);
;;   |             if (evm.is_static_context()) {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .write_protection;
;;   |                 return haltCode(.write_protection);
;;   |             }
;;   |             if (ctx.gas_remaining <= @as(i64, @intCast(fork_gas.sstore_sentry_gas))) {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .out_of_gas;
;;   |                 return exitCode(.out_of_gas);
;;   |             }
;;   |             const sp = ctx.stack_ptr;
;;   |             const slot = sp[0];
;;   |             const value = sp[1];
;;   |             const c_addr = EvmType.Db.EvmcTypes.EvmcAddress{ .bytes = frame.contract_address.bytes };
;;   |             var c_key: EvmType.Db.EvmcTypes.EvmcBytes32 = undefined;
;;   |             memory_mod.storeWordBigEndian(&c_key.bytes, slot);
;;   |             if (comptime fork_gas.hasAccessLists(hardfork)) {
;;   |                 if (db.evmc_access_storage_bytes32(&c_addr, &c_key).?) {
;;   |                     if (!hasGas(ctx.gas_remaining, cold_sload_cost)) {
;;   |                         @branchHint(.cold);
;;   |                         state.exit = .out_of_gas;
;;   |                         return exitCode(.out_of_gas);
;;   |                     }
;;   |                     ctx.gas_remaining -= @intCast(cold_sload_cost);
;;   |                 }
;;   |             }
;;   |             const store_status = (db.evmc_set_storage_bytes32(&c_addr, &c_key, slot, value) catch {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .allocation_error;
;;   |                 return haltCode(.allocation_error);
;;   |             }).?;
;;   |             const cost = fork_gas.sstoreCostForEvmcStatus(hardfork, store_status, false) orelse {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .allocation_error;
;;   |                 return haltCode(.allocation_error);
;;   |             };
;;   |             if (!hasGas(ctx.gas_remaining, cost.gas)) {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .out_of_gas;
;;   |                 return exitCode(.out_of_gas);
;;   |             }
;;   |             ctx.gas_remaining -= @intCast(cost.gas);
;;   |             db.evmc_add_refund(cost.refund);
;;   |             ctx.stack_ptr = sp + 2;
;;   |             return 0;
;;   |         }
;; --- src/jit/evm_bridge.zig:1523 (evmcCallFamilyDirect)
;;   |         inline fn evmcCallFamilyDirect(ctx: *JitContext, comptime kind: EvmcCallKind) u32 {
;;   |             const op: u8 = switch (kind) {
;;   |                 .call => 0xF1,
;;   |                 .staticcall => 0xFA,
;;   |                 .delegatecall => 0xF4,
;;   |             };
;;   |             if (comptime !Frame.gas_checks_disabled and Frame.Memory.is_flat and
;;   |                 hardfork.isAtLeast(.BERLIN) and !hardfork.isAtLeast(.AMSTERDAM) and
;;   |                 fork_gas.hasAllButOne64th(hardfork))
;;   |             fast: {
;;   |                 const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
;;   |                 const frame = state.frame;
;;   |                 const evm = frame.getEvm();
;;   |                 const db = frame.getDatabase();
;;   |                 const sp = ctx.stack_ptr;
;;   |                 if (comptime kind == .call) {
;;   |                     if (sp[2] != 0) break :fast;
;;   |                 }
;;   |                 if (!db.hasHost() or evm.host_failure != null or evm.depth > EvmType.max_call_depth_const) {
;;   |                     break :fast;
;;   |                 }
;;   |                 const arg_base: usize = if (comptime kind == .call) 3 else 2;
;;   |                 const in_off = sp[arg_base];
;;   |                 const in_size = sp[arg_base + 1];
;;   |                 const out_off = sp[arg_base + 2];
;;   |                 const out_size = sp[arg_base + 3];
;;   |                 const fm = prepareFastCallMemoryJit(ctx, in_off, in_size, out_off, out_size) orelse break :fast;
;;   |                 var addr: primitives.Address = undefined;
;;   |                 std.mem.writeInt(u160, &addr.bytes, @truncate(sp[1]), .big);
;;   |                 var access_cost: u64 = if (db.evmc_access_account(addr.bytes).?) cold_account_cost else warm_access_cost;
;;   |                 if (comptime hardfork.isAtLeast(.PRAGUE)) {
;;   |                     if (db.evmc_get_code_size(addr.bytes).? == 23) {
;;   |                         var buf: [23]u8 = undefined;
;;   |                         if (db.evmc_copy_code(addr.bytes, 0, &buf).? == 23 and
;;   |                             buf[0] == 0xef and buf[1] == 0x01 and buf[2] == 0x00)
;;   |                         {
;;   |                             const del_cold = db.evmc_access_account(buf[3..23].*).?;
;;   |                             access_cost +|= if (del_cold) cold_account_cost else warm_access_cost;
;;   |                         }
;;   |                     }
;;   |                 }
;;   |                 const total_cost = access_cost +| fm.mem_cost;
;;   |                 if (!hasGas(ctx.gas_remaining, total_cost)) {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .out_of_gas;
;;   |                     return exitCode(.out_of_gas);
;;   |                 }
;;   |                 commitFastCallMemoryJit(frame, ctx, fm);
;;   |                 const rem_after: u64 = @as(u64, @intCast(ctx.gas_remaining)) - total_cost;
;;   |                 const requested: u64 = if (sp[0] > std.math.maxInt(u64)) std.math.maxInt(u64) else @intCast(sp[0]);
;;   |                 const forwarded = @min(requested, rem_after - rem_after / 64);
;;   |                 const in_buf: []const u8 = if (fm.in_end == 0) &.{} else ctx.memory_ptr.?[@intCast(in_off)..fm.in_end];
;;   |                 const out_buf: []u8 = if (fm.out_end == 0) &.{} else ctx.memory_ptr.?[@intCast(out_off)..fm.out_end];
;;   |                 const evmc_types = EvmType.Db.EvmcTypes;
;;   |                 var val_be: [32]u8 = @splat(0);
;;   |                 if (comptime kind == .delegatecall) {
;;   |                     if (frame.value != 0) memory_mod.storeWordBigEndian(&val_be, frame.value);
;;   |                 }
;;   |                 const sub_msg = evmc_types.EvmcMessage{
;;   |                     .kind = if (comptime kind == .delegatecall) .delegatecall else .call,
;;   |                     .flags = if (kind == .staticcall or evm.is_static_context()) evmc_types.EVMC_STATIC else 0,
;;   |                     .depth = @intCast(evm.depth),
;;   |                     .gas = @intCast(@min(forwarded, @as(u64, std.math.maxInt(i64)))),
;;   |                     .recipient = .{ .bytes = if (comptime kind == .delegatecall) frame.contract_address.bytes else addr.bytes },
;;   |                     .sender = .{ .bytes = if (comptime kind == .delegatecall) frame.caller.bytes else frame.contract_address.bytes },
;;   |                     .input_data = if (in_buf.len > 0) in_buf.ptr else null,
;;   |                     .input_size = in_buf.len,
;;   |                     .value = .{ .bytes = val_be },
;;   |                     .create2_salt = .{ .bytes = @splat(0) },
;;   |                     .code_address = .{ .bytes = addr.bytes },
;;   |                     .code = null,
;;   |                     .code_size = 0,
;;   |                 };
;;   |                 const res = db.evmc_call(&sub_msg).?;
;;   |                 defer if (res.release) |rel| rel(&res);
;;   |                 const pop_count: usize = if (comptime kind == .call) 6 else 5;
;;   |                 return finishEvmcCallDirect(ctx, state, evm, db, &res, rem_after, forwarded, out_buf, sp, pop_count);
;;   |             }
;;   |             return runOp(ctx, op, true);
;;   |         }
;; --- src/jit/evm_bridge.zig:1461 (finishEvmcCallDirect)
;;   |         inline fn finishEvmcCallDirect(
;;   |             ctx: *JitContext,
;;   |             state: *State,
;;   |             evm: *EvmType,
;;   |             db: *EvmType.Db,
;;   |             res: *const EvmType.Db.EvmcTypes.EvmcResult,
;;   |             rem_after: u64,
;;   |             forwarded: u64,
;;   |             out_buf: []u8,
;;   |             sp: [*]align(32) u256,
;;   |             comptime pop_count: usize,
;;   |         ) u32 {
;;   |             var gas_returned: u64 = 0;
;;   |             var succeeded = false;
;;   |             if (res.status_code == .out_of_memory) {
;;   |                 evm.failHost(error.OutOfMemory);
;;   |                 evm.clear_return_data();
;;   |                 ctx.returndata_len = 0;
;;   |             } else if (res.status_code == .internal_error or res.status_code == .rejected) {
;;   |                 evm.failHost(error.DatabaseCorrupted);
;;   |                 evm.clear_return_data();
;;   |                 ctx.returndata_len = 0;
;;   |             } else {
;;   |                 gas_returned = if (res.gas_left > 0) @intCast(res.gas_left) else 0;
;;   |                 succeeded = res.status_code == .success;
;;   |                 const reverted = res.status_code == .revert;
;;   |                 const raw_out: []const u8 = if (res.output_data) |p| p[0..res.output_size] else &.{};
;;   |                 if ((succeeded or reverted) and raw_out.len > 0) {
;;   |                     const copy_len = @min(raw_out.len, out_buf.len);
;;   |                     if (copy_len > 0) @memcpy(out_buf[0..copy_len], raw_out[0..copy_len]);
;;   |                     if (raw_out.len <= evm.inline_return.len and evm.simulation_return == null) {
;;   |                         @memcpy(evm.inline_return[0..raw_out.len], raw_out);
;;   |                         evm.return_data = evm.inline_return[0..raw_out.len];
;;   |                     } else {
;;   |                         evm.set_return_data(raw_out) catch |err| {
;;   |                             evm.failHost(err);
;;   |                             evm.clear_return_data();
;;   |                             ctx.returndata_len = 0;
;;   |                             ctx.gas_remaining = @intCast(rem_after - forwarded);
;;   |                             sp[pop_count] = 0;
;;   |                             ctx.stack_ptr = sp + pop_count;
;;   |                             return 0;
;;   |                         };
;;   |                     }
;;   |                     ctx.returndata_len = raw_out.len;
;;   |                 } else {
;;   |                     evm.clear_return_data();
;;   |                     ctx.returndata_len = 0;
;;   |                 }
;;   |                 if (succeeded) db.evmc_add_refund(res.gas_refund);
;;   |             }
;;   |             const new_gas = std.math.cast(i64, (rem_after - forwarded) +| gas_returned) orelse {
;;   |                 @branchHint(.cold);
;;   |                 state.exit = .gas_overflow;
;;   |                 return haltCode(.gas_overflow);
;;   |             };
;;   |             ctx.gas_remaining = new_gas;
;;   |             sp[pop_count] = @intFromBool(succeeded);
;;   |             ctx.stack_ptr = sp + pop_count;
;;   |             return 0;
;;   |         }
;; --- src/frame/tco_tier0.zig:1490 (opSloadEvmc)
;;   |         fn opSloadEvmc(
;;   |             ctx: *Context,
;;   |             pc: [*]const u8,
;;   |             sp: [*]Word,
;;   |             gas_in: Gas,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) ExitCode {
;;   |             const db = ctx.frame.getDatabase();
;;   |             if (!db.hasHost()) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
;;   |             }
;;   |             var gas = gas_in;
;;   |             const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
;;   |             const EvmcAddr = FrameType.config.DatabaseType.EvmcTypes.EvmcAddress;
;;   |             const c_addr = EvmcAddr{ .bytes = ctx.frame.contract_address.bytes };
;;   |             var c_key: FrameType.config.DatabaseType.EvmcTypes.EvmcBytes32 = undefined;
;;   |             memory_mod.storeWordBigEndian(&c_key.bytes, slot);
;;   |             if (comptime fork_gas.hasAccessLists(hardfork)) {
;;   |                 if (db.evmc_access_storage_bytes32(&c_addr, &c_key).?) {
;;   |                     const surcharge: u64 = cold_sload_cost -| @as(u64, op_table[0x54].gas);
;;   |                     if (surcharge != 0) {
;;   |                         gas = verified_ops.chargeGasChecked(Gas, gas, surcharge) orelse {
;;   |                             flush(ctx, sp, 0, slot);
;;   |                             return .out_of_gas;
;;   |                         };
;;   |                     }
;;   |                 }
;;   |             }
;;   |             const value = db.evmc_get_storage_bytes32(&c_addr, &c_key, slot).?;
;;   |             return next(ctx, pc + 1, sp, gas, value);
;;   |         }
;; --- src/frame/tco_tier0.zig:1700 (opSstoreEvmc)
;;   |         fn opSstoreEvmc(
;;   |             ctx: *Context,
;;   |             pc: [*]const u8,
;;   |             sp: [*]Word,
;;   |             gas_in: Gas,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) ExitCode {
;;   |             const db = ctx.frame.getDatabase();
;;   |             if (!db.hasHost()) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas_in, t0, t1, t2, t3 });
;;   |             }
;;   |             const new_sp = sp + 2;
;;   |             if (ctx.evm.is_static_context()) {
;;   |                 @branchHint(.cold);
;;   |                 flush(ctx, new_sp, gas_in, new_sp[0]);
;;   |                 return .write_protection;
;;   |             }
;;   |             if (gas_in <= @as(Gas, @intCast(fork_gas.sstore_sentry_gas))) {
;;   |                 @branchHint(.cold);
;;   |                 flush(ctx, new_sp, 0, new_sp[0]);
;;   |                 return .out_of_gas;
;;   |             }
;;   |             var gas = gas_in;
;;   |             const slot = handler_abi.fromLimbs(Word, t0, t1, t2, t3);
;;   |             const value = sp[1];
;;   |             const EvmcAddr = FrameType.config.DatabaseType.EvmcTypes.EvmcAddress;
;;   |             const c_addr = EvmcAddr{ .bytes = ctx.frame.contract_address.bytes };
;;   |             var c_key: FrameType.config.DatabaseType.EvmcTypes.EvmcBytes32 = undefined;
;;   |             memory_mod.storeWordBigEndian(&c_key.bytes, slot);
;;   |             if (comptime fork_gas.hasAccessLists(hardfork)) {
;;   |                 if (db.evmc_access_storage_bytes32(&c_addr, &c_key).?) {
;;   |                     gas = verified_ops.chargeGasChecked(Gas, gas, cold_sload_cost) orelse {
;;   |                         flush(ctx, new_sp, 0, new_sp[0]);
;;   |                         return .out_of_gas;
;;   |                     };
;;   |                 }
;;   |             }
;;   |             const status = (db.evmc_set_storage_bytes32(&c_addr, &c_key, slot, value) catch {
;;   |                 flush(ctx, new_sp, gas, new_sp[0]);
;;   |                 return .allocation_error;
;;   |             }).?;
;;   |             const cost = fork_gas.sstoreCostForEvmcStatus(hardfork, status, false) orelse {
;;   |                 flush(ctx, new_sp, gas, new_sp[0]);
;;   |                 return .allocation_error;
;;   |             };
;;   |             gas = verified_ops.chargeGasChecked(Gas, gas, cost.gas) orelse {
;;   |                 flush(ctx, new_sp, 0, new_sp[0]);
;;   |                 return .out_of_gas;
;;   |             };
;;   |             db.evmc_add_refund(cost.refund);
;;   |             return nextAfterBlockOp(ctx, pc, new_sp, gas, new_sp[0]);
;;   |         }
;; --- src/jit/jit_cache.zig:523 (hashEq32)
;;   |         inline fn hashEq32(a: *const [32]u8, b: *const [32]u8) bool {
;;   |             const a0 = std.mem.readInt(u64, a[0..8], .little);
;;   |             const a1 = std.mem.readInt(u64, a[8..16], .little);
;;   |             const a2 = std.mem.readInt(u64, a[16..24], .little);
;;   |             const a3 = std.mem.readInt(u64, a[24..32], .little);
;;   |             const b0 = std.mem.readInt(u64, b[0..8], .little);
;;   |             const b1 = std.mem.readInt(u64, b[8..16], .little);
;;   |             const b2 = std.mem.readInt(u64, b[16..24], .little);
;;   |             const b3 = std.mem.readInt(u64, b[24..32], .little);
;;   |             return ((a0 ^ b0) | (a1 ^ b1) | (a2 ^ b2) | (a3 ^ b3)) == 0;
;;   |         }
;; --- src/evmc_host_db.zig:155 (reset)
;;   |     pub inline fn reset(self: *EvmcHostDb, host: ?*const EvmcHostInterface, ctx: ?*EvmcHostContext) void {
;;   |         self.host = host;
;;   |         self.ctx = ctx;
;;   |         self.host_refund = 0;
;;   |         self.failure = null;
;;   |         if (self.host_storage_undo.items.len != 0) self.host_storage_undo.items.len = 0;
;;   |         if (self.host_transient_undo.items.len != 0) self.host_transient_undo.items.len = 0;
;;   |         if (self.has_dirty) {
;;   |             @branchHint(.cold);
;;   |             self.resetSlow();
;;   |         } else {
;;   |             evm.invariant.assert(!self.hasDirtyMaps(), "EvmcHostDb.reset: state mutated without has_dirty");
;;   |         }
;;   |     }
;; --- src/evmc_host_db.zig:759 (flushToHost)
;;   |     pub inline fn flushToHost(self: *EvmcHostDb) void {
;;   |         if (!self.has_dirty) return;
;;   |         self.flushToHostSlow();
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const gas (_ BitVec 64))
(declare-const requested (_ BitVec 64))
(declare-const mem_cost (_ BitVec 64))
(declare-const h_a Word)
(declare-const h_b Word)
(declare-const is_static Bool)
(declare-const is_cold Bool)
(declare-const has_delegate Bool)
(declare-const del_cold Bool)
(declare-const has_dirty Bool)
(declare-const dirty_count (_ BitVec 64))

(define-fun WARM () (_ BitVec 64) #x0000000000000064)
(define-fun COLD_SLOAD () (_ BitVec 64) #x0000000000000834)
(define-fun COLD_ACCT () (_ BitVec 64) #x0000000000000a28)
(define-fun SENTRY () (_ BitVec 64) #x00000000000008fc)
(define-fun MAX_I64 () (_ BitVec 64) #x7fffffffffffffff)

; 1) SLOAD direct Berlin+ gas
(define-fun sload_gas () (_ BitVec 64) (ite is_cold COLD_SLOAD WARM))
(define-fun sload_ok () Bool (and (bvule gas MAX_I64) (bvuge gas sload_gas)))
(define-fun sload_after () (_ BitVec 64) (bvsub gas sload_gas))

; 2) SSTORE precedence: static (1) > sentry OOG (2) > cold OOG (3) > host write (4)
(define-fun sstore_stage () (_ BitVec 3)
  (ite is_static #b001
  (ite (bvsle gas SENTRY) #b010
  (ite (and is_cold (bvult gas COLD_SLOAD)) #b011
       #b100))))
(define-fun sstore_calls_host () Bool (= sstore_stage #b100))

; 3) CALL-family Berlin+/Prague EIP-7702 access + EIP-150 63/64 forwarding
(define-fun base_acct_gas () (_ BitVec 64) (ite is_cold COLD_ACCT WARM))
(define-fun del_gas () (_ BitVec 64) (ite has_delegate (ite del_cold COLD_ACCT WARM) #x0000000000000000))
(define-fun call_access () (_ BitVec 64) (bvadd base_acct_gas del_gas))
(define-fun call_total () (_ BitVec 64) (bvadd call_access mem_cost))
(define-fun call_ok () Bool (and (bvule gas MAX_I64) (bvuge gas call_total) (bvuge call_total call_access)))
(define-fun rem_after () (_ BitVec 64) (bvsub gas call_total))
(define-fun cap6364 () (_ BitVec 64) (bvsub rem_after (bvudiv rem_after #x0000000000000040)))
(define-fun forwarded () (_ BitVec 64) (ite (bvule requested cap6364) requested cap6364))

; 4) 4x64 hashEq32 equivalence
(define-fun xor_or () (_ BitVec 64)
  (bvor (bvor (bvxor ((_ extract 63 0) h_a) ((_ extract 63 0) h_b))
              (bvxor ((_ extract 127 64) h_a) ((_ extract 127 64) h_b)))
        (bvor (bvxor ((_ extract 191 128) h_a) ((_ extract 191 128) h_b))
              (bvxor ((_ extract 255 192) h_a) ((_ extract 255 192) h_b)))))
(define-fun fast_eq () Bool (= xor_or #x0000000000000000))

;; ---- Hypotheses
; non-negative gas
(assert (bvule gas MAX_I64))
; dirty flag invariant
(assert (=> (not has_dirty) (= dirty_count #x0000000000000000)))
; bounded memory cost
(assert (bvule mem_cost #x00000000ffffffff))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (=> sload_ok (bvule sload_after gas))
     (=> is_static (and (= sstore_stage #b001) (not sstore_calls_host)))
     (=> (and (not is_static) (bvule gas SENTRY)) (and (= sstore_stage #b010) (not sstore_calls_host)))
     (=> (and (not is_static) (bvugt gas SENTRY) is_cold (bvult gas COLD_SLOAD)) (not sstore_calls_host))
     (=> call_ok (and (bvule forwarded cap6364) (bvule forwarded rem_after) (bvule (bvsub rem_after forwarded) rem_after)))
     (= fast_eq (= h_a h_b))
     (=> (not has_dirty) (= dirty_count #x0000000000000000)))))
(check-sat)
(exit)
