;; ==========================================================================
;; Theorem : tier0_dup_combined_range_check_exact
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL `n in [1..16]` (`need = n * 32`), `cap = 1024 * 32`, and stack usage `used in [0..cap]`
;;   (multiple of 32 bytes):
;;   `tco_tier0.{makeDup,opDupN}`'s single unsigned wrap check `(used -% need) >= (cap - need)`
;;   triggers if and only if `(used < need) or (used >= cap)`, and on trigger `(used < need)`
;;   distinguishes underflow from overflow identically to separate `underflows` + `overflows` checks.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/frame/tco_tier0.zig:2806 (makeDup)
;;   |         fn makeDup(comptime n: u8) Handler {
;;   |             const op: u8 = 0x7F + n;
;;   |             const need_bytes: usize = @as(usize, n) * @sizeOf(Word);
;;   |             const cap_bytes: usize = @as(usize, FrameType.Stack.stack_capacity) * @sizeOf(Word);
;;   |             return &struct {
;;   |                 fn run(
;;   |                     ctx: *Context,
;;   |                     pc: [*]const u8,
;;   |                     sp: [*]Word,
;;   |                     gas_in: Gas,
;;   |                     t0: u64,
;;   |                     t1: u64,
;;   |                     t2: u64,
;;   |                     t3: u64,
;;   |                 ) callconv(handler_abi.handler_cc) ExitCode {
;;   |                     const gas = checkGas(op, gas_in);
;;   |                     if (gas < 0) {
;;   |                         @branchHint(.cold);
;;   |                         return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |                     }
;;   |                     const used = @intFromPtr(ctx.stack_base) - @intFromPtr(sp);
;;   |                     if (used -% need_bytes >= cap_bytes - need_bytes) {
;;   |                         @branchHint(.cold);
;;   |                         const exit_fn = if (used < need_bytes) outlined(exitUnderflow) else outlined(exitOverflow);
;;   |                         return @call(handler_abi.tail_mod, exit_fn, .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |                     }
;;   |                     handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
;;   |                     if (comptime n == 1) {
;;   |                         return nextLimbs(ctx, pc + 1, sp - 1, gas, t0, t1, t2, t3);
;;   |                     }
;;   |                     return next(ctx, pc + 1, sp - 1, gas, sp[n - 1]);
;;   |                 }
;;   |             }.run;
;;   |         }
;; --- src/frame/tco_tier0.zig:2842 (opDupN)
;;   |         fn opDupN(
;;   |             ctx: *Context,
;;   |             pc: [*]const u8,
;;   |             sp: [*]Word,
;;   |             gas_in: Gas,
;;   |             t0: u64,
;;   |             t1: u64,
;;   |             t2: u64,
;;   |             t3: u64,
;;   |         ) callconv(handler_abi.handler_cc) ExitCode {
;;   |             const gas = checkGas(0x84, gas_in);
;;   |             if (gas < 0) {
;;   |                 @branchHint(.cold);
;;   |                 return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             const n: usize = pc[0] - 0x7F;
;;   |             const need_bytes = n * @sizeOf(Word);
;;   |             const cap_bytes: usize = @as(usize, FrameType.Stack.stack_capacity) * @sizeOf(Word);
;;   |             const used = @intFromPtr(ctx.stack_base) - @intFromPtr(sp);
;;   |             if (used -% need_bytes >= cap_bytes - need_bytes) {
;;   |                 @branchHint(.cold);
;;   |                 const exit_fn = if (used < need_bytes) outlined(exitUnderflow) else outlined(exitOverflow);
;;   |                 return @call(handler_abi.tail_mod, exit_fn, .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |             }
;;   |             handler_abi.spill(Word, &sp[0], handler_abi.fromLimbs(Word, t0, t1, t2, t3));
;;   |             return next(ctx, pc + 1, sp - 1, gas, sp[n - 1]);
;;   |         }
;; --- src/frame/tco_tier0.zig:3061 (makeCallFast)
;;   |         fn makeCallFast(comptime op: u8, comptime kind: FastCallKind) Handler {
;;   |             const pop_count: usize = if (kind == .call) 6 else 5;
;;   |             const arg_base: usize = if (kind == .call) 3 else 2;
;;   |             return &struct {
;;   |                 fn run(
;;   |                     ctx: *Context,
;;   |                     pc: [*]const u8,
;;   |                     sp: [*]Word,
;;   |                     gas_in: Gas,
;;   |                     t0: u64,
;;   |                     t1: u64,
;;   |                     t2: u64,
;;   |                     t3: u64,
;;   |                 ) callconv(handler_abi.handler_cc) ExitCode {
;;   |                     const gas = checkGas(op, gas_in);
;;   |                     if (gas < 0) {
;;   |                         @branchHint(.cold);
;;   |                         return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |                     }
;;   |                     if (underflows(op, ctx, sp)) {
;;   |                         @branchHint(.cold);
;;   |                         return @call(
;;   |                             handler_abi.tail_mod,
;;   |                             outlined(exitUnderflow),
;;   |                             .{ ctx, pc, sp, gas, t0, t1, t2, t3 },
;;   |                         );
;;   |                     }
;;   |                     if (comptime !FrameType.gas_checks_disabled and FrameType.Memory.is_flat and
;;   |                         hardfork.isAtLeast(.BERLIN) and fork_gas.hasAllButOne64th(hardfork) and
;;   |                         @hasDecl(FrameType.config.DatabaseType, "cachedCode") and
;;   |                         @hasDecl(FrameType.Evm, "executeNestedCallCode") and
;;   |                         @hasDecl(FrameType.Evm, "executeNestedDelegateCode") and
;;   |                         @hasDecl(FrameType.Evm, "executeNestedStaticCode"))
;;   |                     fast: {
;;   |                         if (comptime kind == .call) {
;;   |                             if (sp[2] != 0) break :fast;
;;   |                         }
;;   |                         const evm = ctx.evm;
;;   |                         if (!evm.canSkipStaticSnapshot() or evm.host_failure != null or
;;   |                             evm.depth > FrameType.Evm.max_call_depth_const) break :fast;
;;   |                         const frame = ctx.frame;
;;   |                         const in_off = sp[arg_base];
;;   |                         const in_size = sp[arg_base + 1];
;;   |                         const out_off = sp[arg_base + 2];
;;   |                         const out_size = sp[arg_base + 3];
;;   |                         const fm = prepareFastCallMemory(frame, in_off, in_size, out_off, out_size) orelse break :fast;
;;   |                         const addr = address_utils.fromWord(Word, sp[1]);
;;   |                         if (isZeroHighAddressBytes(addr)) {
;;   |                             if (comptime @hasDecl(FrameType.Evm, "isFastBuiltinPrecompile")) {
;;   |                                 if (evm.depth < FrameType.Evm.max_call_depth_const and evm.isFastBuiltinPrecompile(addr)) {
;;   |                                     var rem_gas = gas;
;;   |                                     if (fm.mem_cost > 0) {
;;   |                                         rem_gas = verified_ops.chargeGasChecked(Gas, rem_gas, fm.mem_cost) orelse {
;;   |                                             @branchHint(.cold);
;;   |                                             return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |                                         };
;;   |                                         _ = frame.memory.growWithinCapacityZeroed(fm.max_end);
;;   |                                     }
;;   |                                     const available: u64 = @intCast(rem_gas);
;;   |                                     const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
;;   |                                     const forwarded = @min(requested, available - available / 64);
;;   |                                     const in_buf: []const u8 = if (fm.in_end == 0) &.{} else frame.memory.flat.data[@intCast(in_off)..fm.in_end];
;;   |                                     const out_buf: []u8 = if (fm.out_end == 0) &.{} else frame.memory.flat.data[@intCast(out_off)..fm.out_end];
;;   |                                     const outcome = evm.executeFastBuiltinPrecompile(addr, in_buf, forwarded, out_buf);
;;   |                                     rem_gas = rem_gas - @as(Gas, @intCast(forwarded)) + @as(Gas, @intCast(outcome.gas_left));
;;   |                                     const res_u64: u64 = @intFromBool(outcome.success);
;;   |                                     if (comptime single_block and op_table[op].ends_block) {
;;   |                                         return nextAfterBlockOp(ctx, pc, sp + pop_count, rem_gas, res_u64);
;;   |                                     }
;;   |                                     return nextLimbs(ctx, pc + 1, sp + pop_count, rem_gas, res_u64, 0, 0, 0);
;;   |                                 }
;;   |                             }
;;   |                             if (isActiveBuiltinPrecompile(addr)) break :fast;
;;   |                         }
;;   |                         const hit = evm.database.cachedCode(addr.bytes) orelse break :fast;
;;   |                         const access_cost = evm.accessNonPrecompileAddress(addr) catch {
;;   |                             @branchHint(.cold);
;;   |                             flush(ctx, sp, gas, handler_abi.fromLimbs(Word, t0, t1, t2, t3));
;;   |                             return .allocation_error;
;;   |                         };
;;   |                         const extra_gas = verified_ops.saturatingGasSum(access_cost -| fork_gas.warm_access_cost, fm.mem_cost);
;;   |                         var rem_gas = gas;
;;   |                         if (extra_gas > 0) {
;;   |                             rem_gas = verified_ops.chargeGasChecked(Gas, rem_gas, extra_gas) orelse {
;;   |                                 @branchHint(.cold);
;;   |                                 return @call(handler_abi.tail_mod, outlined(exitOog), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |                             };
;;   |                         }
;;   |                         if (fm.max_end > frame.memory.flat.len) {
;;   |                             _ = frame.memory.growWithinCapacityZeroed(fm.max_end);
;;   |                         }
;;   |                         const available: u64 = @intCast(rem_gas);
;;   |                         const requested: u64 = if ((t1 | t2 | t3) != 0) std.math.maxInt(u64) else t0;
;;   |                         const forwarded = @min(requested, available - available / 64);
;;   |                         rem_gas -= @intCast(forwarded);
;;   |                         const in_buf: []const u8 = if (fm.in_end == 0) &.{} else frame.memory.flat.data[@intCast(in_off)..fm.in_end];
;;   |                         const out_buf: []u8 = if (fm.out_end == 0) &.{} else frame.memory.flat.data[@intCast(out_off)..fm.out_end];
;;   |                         const outcome = switch (kind) {
;;   |                             .call => evm.executeNestedCallCode(
;;   |                                 frame.contract_address,
;;   |                                 addr,
;;   |                                 hit.hash,
;;   |                                 hit.bytes,
;;   |                                 in_buf,
;;   |                                 forwarded,
;;   |                                 out_buf,
;;   |                             ),
;;   |                             .delegatecall => evm.executeNestedDelegateCode(
;;   |                                 frame.caller,
;;   |                                 frame.contract_address,
;;   |                                 addr,
;;   |                                 frame.value,
;;   |                                 hit.hash,
;;   |                                 hit.bytes,
;;   |                                 in_buf,
;;   |                                 forwarded,
;;   |                                 out_buf,
;;   |                             ),
;;   |                             .staticcall => evm.executeNestedStaticCode(
;;   |                                 frame.contract_address,
;;   |                                 addr,
;;   |                                 hit.hash,
;;   |                                 hit.bytes,
;;   |                                 in_buf,
;;   |                                 forwarded,
;;   |                                 out_buf,
;;   |                             ),
;;   |                         };
;;   |                         rem_gas += @intCast(outcome.gas_left);
;;   |                         const res_u64: u64 = @intFromBool(outcome.success);
;;   |                         if (comptime single_block and op_table[op].ends_block) {
;;   |                             return nextAfterBlockOp(ctx, pc, sp + pop_count, rem_gas, res_u64);
;;   |                         }
;;   |                         return nextLimbs(ctx, pc + 1, sp + pop_count, rem_gas, res_u64, 0, 0, 0);
;;   |                     }
;;   |                     return @call(handler_abi.tail_mod, outlined(&delegateCharged), .{ ctx, pc, sp, gas, t0, t1, t2, t3 });
;;   |                 }
;;   |             }.run;
;;   |         }
;; --- src/storage/access_list.zig:151 (clear)
;;   |         pub fn clear(self: *Self) void {
;;   |             self.version +%= 1;
;;   |             self.last_warm_index = no_last_warm;
;;   |             self.last_slot_index = .{ no_last_warm, no_last_warm };
;;   |             if (comptime inline_fast) {
;;   |                 self.inline_state.len = 0;
;;   |                 if (self.inline_state.spilled) {
;;   |                     self.clearMapBounded(&self.addresses);
;;   |                     self.inline_state.spilled = false;
;;   |                 }
;;   |                 self.inline_state.slot_len = 0;
;;   |                 if (self.inline_state.slot_spilled) {
;;   |                     self.clearMapBounded(&self.storage_slots);
;;   |                     self.inline_state.slot_spilled = false;
;;   |                 }
;;   |                 return;
;;   |             }
;;   |             self.clearMapBounded(&self.addresses);
;;   |             if (self.storage_slots.count() != 0) self.clearMapBounded(&self.storage_slots);
;;   |         }
;; --- src/storage/access_list.zig:183 (clearKeepingAddresses)
;;   |         pub fn clearKeepingAddresses(self: *Self, keep: usize) void {
;;   |             self.version +%= 1;
;;   |             self.last_warm_index = no_last_warm;
;;   |             self.last_slot_index = .{ no_last_warm, no_last_warm };
;;   |             if (comptime inline_fast) {
;;   |                 self.inline_state.slot_len = 0;
;;   |                 if (self.inline_state.slot_spilled) {
;;   |                     self.clearMapBounded(&self.storage_slots);
;;   |                     self.inline_state.slot_spilled = false;
;;   |                 }
;;   |                 if (keep == 0) {
;;   |                     self.inline_state.len = 0;
;;   |                     if (self.inline_state.spilled) {
;;   |                         self.clearMapBounded(&self.addresses);
;;   |                         self.inline_state.spilled = false;
;;   |                     }
;;   |                     return;
;;   |                 }
;;   |                 if (!self.inline_state.spilled) {
;;   |                     if (keep > self.inline_state.len) self.inline_state.len = 0 else self.inline_state.len = @intCast(keep);
;;   |                     return;
;;   |                 }
;;   |             } else {
;;   |                 if (self.storage_slots.count() != 0) self.clearMapBounded(&self.storage_slots);
;;   |             }
;;   |             const count = self.addresses.count();
;;   |             if (keep == 0 or keep > count or count - keep > max_incremental_clear) {
;;   |                 self.clearMapBounded(&self.addresses);
;;   |                 if (comptime inline_fast) {
;;   |                     self.inline_state.len = 0;
;;   |                     self.inline_state.spilled = false;
;;   |                 }
;;   |                 return;
;;   |             }
;;   |             self.addresses.shrinkRetainingCapacity(keep);
;;   |             @memset(self.addresses.values(), false);
;;   |         }
;; --- src/storage/access_list.zig:243 (accessAddressEntry)
;;   |         pub fn accessAddressEntry(self: *Self, address: Address) !Access {
;;   |             if (comptime inline_fast) {
;;   |                 if (!self.inline_state.spilled) {
;;   |                     if (self.last_warm_index != no_last_warm and slot_key.bytesEqual(20, &self.last_warm_addr.bytes, &address.bytes)) {
;;   |                         return .{ .cost = WARM_ACCOUNT_ACCESS_COST, .recorded = &self.inline_state.dummy_recorded };
;;   |                     }
;;   |                     const count: usize = self.inline_state.len;
;;   |                     for (self.inline_state.addrs[0..count]) |existing| {
;;   |                         if (slot_key.bytesEqual(20, &existing.bytes, &address.bytes)) {
;;   |                             self.last_warm_addr = address;
;;   |                             self.last_warm_index = 0;
;;   |                             return .{ .cost = WARM_ACCOUNT_ACCESS_COST, .recorded = &self.inline_state.dummy_recorded };
;;   |                         }
;;   |                     }
;;   |                     if (count < inline_capacity) {
;;   |                         self.inline_state.addrs[count] = address;
;;   |                         self.inline_state.len = @intCast(count + 1);
;;   |                         self.last_warm_addr = address;
;;   |                         self.last_warm_index = 0;
;;   |                         return .{ .cost = COLD_ACCOUNT_ACCESS_COST, .recorded = &self.inline_state.dummy_recorded };
;;   |                     }
;;   |                     try self.spillInline(1);
;;   |                 }
;;   |             }
;;   |             if (self.last_warm_index != no_last_warm and slot_key.bytesEqual(20, &self.last_warm_addr.bytes, &address.bytes)) {
;;   |                 return .{
;;   |                     .cost = WARM_ACCOUNT_ACCESS_COST,
;;   |                     .recorded = &self.addresses.values()[self.last_warm_index],
;;   |                 };
;;   |             }
;;   |             const result = try self.addresses.getOrPut(self.allocator, address);
;;   |             self.last_warm_addr = address;
;;   |             self.last_warm_index = @intCast(result.index);
;;   |             if (result.found_existing) {
;;   |                 return .{ .cost = WARM_ACCOUNT_ACCESS_COST, .recorded = result.value_ptr };
;;   |             }
;;   |             result.value_ptr.* = false;
;;   |             return .{ .cost = COLD_ACCOUNT_ACCESS_COST, .recorded = result.value_ptr };
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const n (_ BitVec 64))
(declare-const used (_ BitVec 64))
(define-fun need () (_ BitVec 64) (bvshl n #x0000000000000005))
(define-fun cap () (_ BitVec 64) #x0000000000008000)
(define-fun fast_fail () Bool (bvuge (bvsub used need) (bvsub cap need)))
(define-fun ref_under () Bool (bvult used need))
(define-fun ref_over () Bool (bvuge used cap))

;; ---- Hypotheses
; DUP index in 1..16
(assert (and (bvuge n #x0000000000000001) (bvule n #x0000000000000010)))
; stack usage within [0..cap]
(assert (bvule used cap))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and
     (= fast_fail (or ref_under ref_over))
     (=> fast_fail (= ref_under (not ref_over))))))
(check-sat)
(exit)
