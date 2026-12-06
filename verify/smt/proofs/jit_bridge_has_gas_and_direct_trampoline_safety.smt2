;; ==========================================================================
;; Theorem : jit_bridge_has_gas_and_direct_trampoline_safety
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For ALL signed 64-bit `gas_remaining` and unsigned 64-bit `cost`:
;;   1) evm_bridge.hasGas(gas, cost) is true iff gas >= 0 and unsigned(gas) >= cost;
;;   2) Whenever hasGas(gas, cost) holds, `gas - cost` fits non-negatively in i64 (`0 <= gas - cost <= gas`)
;;      with zero signed overflow or negative `@intCast(u64)` panic;
;;   3) For CALL/STATICCALL/DELEGATECALL EIP-150 forwarding: `forwarded = min(req, rem - rem/64)`
;;      satisfies `forwarded <= rem`, so `(rem - forwarded) + gas_left` never underflows or mints gas
;;      when `gas_left <= forwarded`.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the whole input space.
;; Modeled Zig source:
;; --- src/jit/evm_bridge.zig:229 (hasGas)
;;   |         inline fn hasGas(gas: i64, cost: u64) bool {
;;   |             return gas >= 0 and @as(u64, @intCast(gas)) >= cost;
;;   |         }
;; --- src/jit/evm_bridge.zig:1265 (extcodesizeDirect)
;;   |         fn extcodesizeDirect(raw: *anyopaque) callconv(.c) u32 {
;;   |             const ctx: *JitContext = @ptrCast(@alignCast(raw));
;;   |             if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.BERLIN)) {
;;   |                 const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
;;   |                 const frame = state.frame;
;;   |                 const evm = frame.getEvm();
;;   |                 const sp = ctx.stack_ptr;
;;   |                 const addr_int: u160 = @truncate(sp[0]);
;;   |                 var addr: primitives.Address = undefined;
;;   |                 std.mem.writeInt(u160, &addr.bytes, addr_int, .big);
;;   |                 const access_cost = evm.access_address(addr) catch {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .allocation_error;
;;   |                     return haltCode(.allocation_error);
;;   |                 };
;;   |                 if (!hasGas(ctx.gas_remaining, access_cost)) {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .out_of_gas;
;;   |                     return exitCode(.out_of_gas);
;;   |                 }
;;   |                 ctx.gas_remaining -= @intCast(access_cost);
;;   |                 const code = evm.get_code(addr) catch {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .allocation_error;
;;   |                     return haltCode(.allocation_error);
;;   |                 };
;;   |                 sp[0] = code.len;
;;   |                 return 0;
;;   |             }
;;   |             return runOp(ctx, 0x3B, true);
;;   |         }
;; --- src/jit/evm_bridge.zig:1297 (extcodehashDirect)
;;   |         fn extcodehashDirect(raw: *anyopaque) callconv(.c) u32 {
;;   |             const ctx: *JitContext = @ptrCast(@alignCast(raw));
;;   |             if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.BERLIN)) {
;;   |                 const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
;;   |                 const frame = state.frame;
;;   |                 const evm = frame.getEvm();
;;   |                 const sp = ctx.stack_ptr;
;;   |                 const addr_int: u160 = @truncate(sp[0]);
;;   |                 var addr: primitives.Address = undefined;
;;   |                 std.mem.writeInt(u160, &addr.bytes, addr_int, .big);
;;   |                 const acc = frame.getDatabase().get_account(addr.bytes) catch {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .allocation_error;
;;   |                     return haltCode(.allocation_error);
;;   |                 };
;;   |                 if (acc) |a| {
;;   |                     if (a.get_effective_code_address() != null) {
;;   |                         return runOp(ctx, 0x3F, true);
;;   |                     }
;;   |                 }
;;   |                 const access_cost = evm.access_address(addr) catch {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .allocation_error;
;;   |                     return haltCode(.allocation_error);
;;   |                 };
;;   |                 if (!hasGas(ctx.gas_remaining, access_cost)) {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .out_of_gas;
;;   |                     return exitCode(.out_of_gas);
;;   |                 }
;;   |                 ctx.gas_remaining -= @intCast(access_cost);
;;   |                 if (acc) |a| {
;;   |                     const has_code = !std.mem.eql(u8, &a.code_hash, &@as([32]u8, @splat(0))) and
;;   |                         !std.mem.eql(u8, &a.code_hash, &primitives.EMPTY_CODE_HASH);
;;   |                     if (!has_code) {
;;   |                         sp[0] = if (a.nonce == 0 and a.balance == 0) 0 else std.mem.readInt(u256, &primitives.EMPTY_CODE_HASH, .big);
;;   |                     } else {
;;   |                         sp[0] = std.mem.readInt(u256, &a.code_hash, .big);
;;   |                     }
;;   |                 } else {
;;   |                     sp[0] = 0;
;;   |                 }
;;   |                 return 0;
;;   |             }
;;   |             return runOp(ctx, 0x3F, true);
;;   |         }
;; --- src/jit/evm_bridge.zig:1344 (balanceDirect)
;;   |         fn balanceDirect(raw: *anyopaque) callconv(.c) u32 {
;;   |             const ctx: *JitContext = @ptrCast(@alignCast(raw));
;;   |             if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.BERLIN)) {
;;   |                 const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
;;   |                 const frame = state.frame;
;;   |                 const evm = frame.getEvm();
;;   |                 const sp = ctx.stack_ptr;
;;   |                 const addr_int: u160 = @truncate(sp[0]);
;;   |                 var addr: primitives.Address = undefined;
;;   |                 std.mem.writeInt(u160, &addr.bytes, addr_int, .big);
;;   |                 const access_cost = evm.access_address(addr) catch {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .allocation_error;
;;   |                     return haltCode(.allocation_error);
;;   |                 };
;;   |                 if (!hasGas(ctx.gas_remaining, access_cost)) {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .out_of_gas;
;;   |                     return exitCode(.out_of_gas);
;;   |                 }
;;   |                 ctx.gas_remaining -= @intCast(access_cost);
;;   |                 const acc = frame.getDatabase().get_account(addr.bytes) catch {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .allocation_error;
;;   |                     return haltCode(.allocation_error);
;;   |                 };
;;   |                 sp[0] = if (acc) |a| a.balance else 0;
;;   |                 return 0;
;;   |             }
;;   |             return runOp(ctx, 0x31, true);
;;   |         }
;; --- src/jit/evm_bridge.zig:1376 (selfbalanceDirect)
;;   |         fn selfbalanceDirect(raw: *anyopaque) callconv(.c) u32 {
;;   |             const ctx: *JitContext = @ptrCast(@alignCast(raw));
;;   |             if (comptime !Frame.gas_checks_disabled and hardfork.isAtLeast(.ISTANBUL)) {
;;   |                 const state: *State = @ptrCast(@alignCast(ctx.host_ctx orelse return exitCode(.fallback)));
;;   |                 const frame = state.frame;
;;   |                 if (!hasGas(ctx.gas_remaining, 5)) {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .out_of_gas;
;;   |                     return exitCode(.out_of_gas);
;;   |                 }
;;   |                 ctx.gas_remaining -= 5;
;;   |                 const acc = frame.getDatabase().get_account(frame.contract_address.bytes) catch {
;;   |                     @branchHint(.cold);
;;   |                     state.exit = .allocation_error;
;;   |                     return haltCode(.allocation_error);
;;   |                 };
;;   |                 const new_sp = ctx.stack_ptr - 1;
;;   |                 new_sp[0] = if (acc) |a| a.balance else 0;
;;   |                 ctx.stack_ptr = new_sp;
;;   |                 return 0;
;;   |             }
;;   |             return runOp(ctx, 0x47, true);
;;   |         }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))

(declare-const gas (_ BitVec 64))
(declare-const cost (_ BitVec 64))
(declare-const req (_ BitVec 64))
(declare-const child_left (_ BitVec 64))
(define-fun z64 () (_ BitVec 64) #x0000000000000000)
(define-fun has_gas () Bool (and (bvsge gas z64) (bvuge gas cost)))
(define-fun rem () (_ BitVec 64) (bvsub gas cost))
(define-fun max_fwd () (_ BitVec 64) (bvsub rem (bvlshr rem #x0000000000000006)))
(define-fun fwd () (_ BitVec 64) (ite (bvule req max_fwd) req max_fwd))
(define-fun after_call () (_ BitVec 64) (bvadd (bvsub rem fwd) child_left))

;; ---- Hypotheses
; child cannot return more gas than forwarded
(assert (bvule child_left fwd))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (=> (bvslt gas z64) (not has_gas))
     (=> has_gas (and (bvsge rem z64) (bvsle rem gas)))
     (=> has_gas (and (bvule fwd rem) (bvule after_call rem) (bvsge after_call z64) (bvsle after_call gas))))))
(check-sat)
(exit)
