/-
  GuillotineEthLib.StepStack

  Verified `MemoryCallMachine.Steps` contract (under `ResourcePolicy.reuse`)
  for `FunctionId.fn_stepStack` (id 15) in `GuillotineZean.EvmStep.Generated.functions`:
    - `0x50` (`POP`)
    - `0x5f..0x7f` (`PUSH0..PUSH32`, calling `fn_loadBeWord`)
    - `0x80..0x8f` (`DUP1..DUP16`)
    - `0x90..0x9f` (`SWAP1..SWAP16`)
-/
import GuillotineEthLib.StepStackCtrl

namespace GuillotineEthLib.StepStack

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryCallMachine
open Compiler.ZigAir.Memory.ByteArray
open GuillotineZean.EvmStep
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepArithCmp
open GuillotineEthLib.StepStackCtrl
open EthLib.Base (U256 byteAt)
open EthLib.Execution.Evm

set_option maxHeartbeats 3200000
set_option maxRecDepth 4000

theorem prim_add_nat_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {w a b : Nat}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false w a))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false w b))
    (hlt : a + b < 2 ^ w) :
    (MemoryAir.Prim.scalar (.arithmetic .add .unchecked l r)).eval args env st =
      (.ok (.scalar (.int false w (a + b : Nat))), st) :=
  prim_arith_unchecked_eval hl hr (by simp [Scalar.Arithmetic.eval]) (by omega) (by exact_mod_cast hlt)

theorem prim_sub_nat_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {w a b : Nat}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false w a))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false w b))
    (hle : b ≤ a) (hlt : a - b < 2 ^ w) :
    (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked l r)).eval args env st =
      (.ok (.scalar (.int false w (a - b : Nat))), st) :=
  prim_arith_unchecked_eval hl hr (by simp [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hlt)

theorem prim_cast_nat_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {w m x : Nat} {op : Scalar.Ref}
    (hop : op.eval (MemoryAir.scalarEnv env) = .ok (.int false w x))
    (hhi : x < 2 ^ m) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false m) op)).eval args env st =
      (.ok (.scalar (.int false m (x : Nat))), st) :=
  prim_cast_unchecked_eval hop (by omega) (by exact_mod_cast hhi)

/-! ## Pure EthLib `stackOnlyStep` characterizations for POP / PUSH / DUP / SWAP -/

private theorem ethlib_popStep_lt1 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 1) :
    popStep e = .error .stackUnderflow := by
  unfold popStep popWord
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ _ => simp at hsp

private theorem ethlib_popStep_ge1 (e : Evm .fusaka Nat) (hsp : 1 ≤ e.stack.val.length) :
    let newStack : Stack := ⟨e.stack.val.tail, by
      have hp := e.stack.property
      cases h : e.stack.val with
      | nil => simp [h] at hsp
      | cons _ tl => simp [h] at hp ⊢; omega⟩
    popStep e =
      if 2 ≤ e.gas then .ok { e with stack := newStack, gas := e.gas - 2, pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons x rest =>
    dsimp only
    unfold popStep popWord EthLib.Execution.Evm.advance
    have hcost : GasCosts.OPCODE_POP = 2 := rfl
    have hpop : Stack.pop ⟨x :: rest, hlen⟩ = .ok (x, ⟨rest, Nat.le_of_succ_le hlen⟩) := rfl
    simp only [hpop, hcost, bind, Except.bind, pure, Except.pure, ethlib_chargeGas_nat]
    by_cases hgas : 2 ≤ gas <;> simp [hgas, bind, Except.bind, pure, Except.pure]

private theorem ethlib_pushData_zero (code : ByteArray) (pc : Nat) :
    pushData code pc 0 = 0 := by
  simp [pushData, bufferRead, EthLib.Base.bytesToNat]

private theorem ethlib_pushN_eq (n : Fin 33) (e : Evm .fusaka Nat) :
    let cost := if n.val = 0 then 2 else 3
    let val := pushData e.code e.pc n.val
    pushN n e =
      if cost ≤ e.gas then
        if hsp : e.stack.val.length < 1024 then
          .ok { e with
            stack := ⟨val :: e.stack.val, by simp [STACK_LIMIT]; omega⟩
            gas := e.gas - cost
            pc := e.pc + (1 + n.val) }
        else .error .stackOverflow
      else .error .outOfGas := by
  dsimp only
  unfold pushN pushWord EthLib.Execution.Evm.advance
  have hc0 : GasCosts.OPCODE_PUSH0 = 2 := rfl
  have hc1 : GasCosts.OPCODE_PUSH = 3 := rfl
  simp only [hc0, hc1, ethlib_chargeGas_nat]
  by_cases hgas : (if n.val = 0 then 2 else 3) ≤ e.gas
  · simp only [hgas, ↓reduceIte, bind, Except.bind, Stack.push]
    by_cases hsp : e.stack.val.length < 1024
    · have hne : e.stack.val.length ≠ STACK_LIMIT := by unfold STACK_LIMIT; omega
      simp [hsp, hne, pure, Except.pure]
    · have heq : e.stack.val.length = STACK_LIMIT := by
        have hp := e.stack.property; unfold STACK_LIMIT at hp ⊢; omega
      rw [dif_neg hsp, dif_pos heq]
  · simp only [hgas, ↓reduceIte, bind, Except.bind]

private theorem ethlib_dupN_eq (n : Fin 16) (e : Evm .fusaka Nat) :
    dupN n e =
      if 3 ≤ e.gas then
        if hsp : n.val + 1 ≤ e.stack.val.length then
          if hlt : e.stack.val.length < 1024 then
            .ok { e with
              stack := ⟨e.stack.val[n.val]'(by omega) :: e.stack.val, by simp [STACK_LIMIT]; omega⟩
              gas := e.gas - 3
              pc := e.pc + 1 }
          else .error .stackOverflow
        else .error .stackUnderflow
      else .error .outOfGas := by
  unfold dupN pushWord EthLib.Execution.Evm.advance
  have hc : GasCosts.OPCODE_DUP = 3 := rfl
  simp only [hc, ethlib_chargeGas_nat]
  by_cases hgas : 3 ≤ e.gas
  · simp only [hgas, ↓reduceIte, bind, Except.bind]
    by_cases hsp : n.val + 1 ≤ e.stack.val.length
    · have hget : e.stack.val[n.val]? = some (e.stack.val[n.val]'(by omega)) :=
        List.getElem?_eq_getElem (by omega)
      simp only [hsp, ↓reduceDIte, hget, Stack.push]
      by_cases hlt : e.stack.val.length < 1024
      · have hne : e.stack.val.length ≠ STACK_LIMIT := by unfold STACK_LIMIT; omega
        simp [hlt, hne, pure, Except.pure]
      · have heq : e.stack.val.length = STACK_LIMIT := by
          have hp := e.stack.property; unfold STACK_LIMIT at hp ⊢; omega
        rw [dif_neg hlt, dif_pos heq]
    · have hget : e.stack.val[n.val]? = none := List.getElem?_eq_none (by omega)
      simp [hsp, hget]
  · simp only [hgas, ↓reduceIte, bind, Except.bind]

private theorem ethlib_swapN_eq (n : Fin 16) (e : Evm .fusaka Nat) :
    swapN n e =
      if 3 ≤ e.gas then
        if hsp : n.val + 2 ≤ e.stack.val.length then
          let top := e.stack.val[0]'(by omega)
          let x := e.stack.val[n.val + 1]'(by omega)
          let rest := e.stack.val.tail
          .ok { e with
            stack := ⟨x :: rest.set n.val top, by
              have hp := e.stack.property
              cases h : e.stack.val with
              | nil => simp [h] at hsp
              | cons _ tl => simp [rest, h] at hp ⊢; exact hp⟩
            gas := e.gas - 3
            pc := e.pc + 1 }
        else .error .stackUnderflow
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  unfold swapN EthLib.Execution.Evm.advance
  have hc : GasCosts.OPCODE_SWAP = 3 := rfl
  simp only [hc, ethlib_chargeGas_nat]
  by_cases hgas : 3 ≤ gas
  · simp only [hgas, ↓reduceIte, bind, Except.bind]
    cases items with
    | nil => simp
    | cons top rest =>
      by_cases hsp : n.val + 2 ≤ (top :: rest).length
      · have hn_lt : n.val < rest.length := by simp at hsp; omega
        have hget : rest[n.val]? = some (rest[n.val]'hn_lt) := List.getElem?_eq_getElem hn_lt
        simp only [hsp, ↓reduceDIte, hget, pure, Except.pure]
        rfl
      · have hn_ge : rest.length ≤ n.val := by simp at hsp; omega
        have hget : rest[n.val]? = none := List.getElem?_eq_none hn_ge
        simp only [hsp, ↓reduceDIte, hget]
  · simp only [hgas, ↓reduceIte, bind, Except.bind]

private theorem byteAt_eq_ofNat {e : Evm .fusaka Nat} {op : Nat}
    (h : (byteAt e.code e.pc).toNat = op) : byteAt e.code e.pc = UInt8.ofNat op := by
  apply UInt8.toNat_inj.mp
  have hlt : op < 256 := by rw [← h]; exact (byteAt e.code e.pc).toNat_lt
  simp [h, UInt8.toNat_ofNat, Nat.mod_eq_of_lt hlt]

theorem nextId_gt_of_load_root {st : State} {w m : Bool} {ty : Ty} {id : Nat} {v : Value}
    (hv : st.valid = true) (hload : Memory.load st (.pointer (.pointer w m ty) ⟨id, 0⟩) = .ok v) :
    id < st.nextId := by
  cases hlu : st.heap.lookup id with
  | none =>
    simp [Memory.load, Memory.access, hlu, bind, Except.bind] at hload
    split at hload <;> simp_all [Memory.access, hlu]
  | some c => exact (Memory.valid_lookup st id c hv hlu).1

/-! ## `fn_stepStack` AIR code slices -/

private def stepStack_afterPrologue : Code :=
  match Generated.fn_stepStack.body with
  | .bind _ _ _ (.bind _ _ _ (.bind _ _ _ (.bind _ _ _
    (.bind _ _ _ (.bind _ _ _ (.bind _ _ _ (.bind _ _ _
    (.bind _ _ _ (.bind _ _ _ (.bind _ _ _ (.bind _ _ _
    (.bind _ _ _ rest)))))))))))) => rest
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepStack_blk13_body : Code :=
  match stepStack_afterPrologue with
  | .block 13 _ body _ => body
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepStack_after13 : Code :=
  match stepStack_afterPrologue with
  | .block 13 _ _ k => k
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepStack_blk39_body : Code :=
  match stepStack_after13 with
  | .block 39 _ body _ => body
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepStack_after39 : Code :=
  match stepStack_after13 with
  | .block 39 _ _ k => k
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepStack_blk94_body : Code :=
  match stepStack_after39 with
  | .block 94 _ body _ => body
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepStack_after94 : Code :=
  match stepStack_after39 with
  | .block 94 _ _ k => k
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private theorem fn_stepStack_body_split :
    Generated.fn_stepStack.body =
      .bind 0 u8Ty (.memory (.argument 0)) (
      .bind 1 regsPtrTy (.memory (.argument 1)) (
      .bind 2 stackPtrTy (.memory (.argument 2)) (
      .bind 3 (bytePtrTy false) (.memory (.argument 3)) (
      .bind 4 (.pointer true false regsPtrTy) (.memory (.alloc regsPtrTy)) (
      .bind 5 (.scalar .unit) (.memory (.store (.local 4) (.local 1))) (
      .bind 6 (.pointer false false regsPtrTy) (.memory (.pointerCast (.pointer false false regsPtrTy) (.local 4))) (
      .bind 7 (.pointer true false stackPtrTy) (.memory (.alloc stackPtrTy)) (
      .bind 8 (.scalar .unit) (.memory (.store (.local 7) (.local 2))) (
      .bind 9 (.pointer false false stackPtrTy) (.memory (.pointerCast (.pointer false false stackPtrTy) (.local 7))) (
      .bind 10 regsPtrTy (.memory (.load (.local 6))) (
      .bind 11 (.pointer true false u64Ty) (.memory (.elementPointer (.local 10) (.constant (.scalar (.int false 64 1))))) (
      .bind 12 u64Ty (.memory (.load (.local 11)))
      stepStack_afterPrologue)))))))))))) := rfl

private theorem stepStack_afterPrologue_eq :
    stepStack_afterPrologue = .block 13 (.scalar .unit) stepStack_blk13_body stepStack_after13 := rfl

private theorem stepStack_after13_eq :
    stepStack_after13 = .block 39 (.scalar .unit) stepStack_blk39_body stepStack_after39 := rfl

private theorem stepStack_after39_eq :
    stepStack_after39 = .block 94 (.scalar .unit) stepStack_blk94_body stepStack_after94 := rfl

/-! ## Common context for `fn_stepStack` branch proofs -/

private structure StackCtx (st stP : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (env : MemoryAir.Env) (op : Nat) : Prop where
  opEq : (byteAt e.code e.pc).toNat = op
  opLt : op < 256
  pcLt : e.pc < e.code.size
  hrel : FrameRel st b e 3072
  hvP : stP.valid = true
  hposP : 0 < stP.nextAddress
  hnaP : stP.nextAddress ≤ st.nextAddress + 32
  hnidP : stP.nextId = st.nextId + 2
  hbP : HeapBoundedBy stP.heap st.nextId st.nextAddress
  hpresP : ∀ id < st.nextId, stP.heap.lookup id = st.heap.lookup id
  hlrR : Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr)
  hlrS : Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr)
  he0 : env 0 = some (u8Val op)
  he1 : env 1 = some (.pointer regsPtrTy b.regsAddr)
  he2 : env 2 = some (.pointer stackPtrTy b.stackAddr)
  he3 : env 3 = some (.pointer (bytePtrTy false) b.codeAddr)
  he6 : env 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
  he9 : env 9 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩)
  he12 : env 12 = some (u64Val e.stack.val.length)

/-! ## Branch 1: `POP` (`op = 0x50 = 80`) -/

private theorem stepStack_pop {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value}
    (ctx : StackCtx st stP b e env 80) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_afterPrologue, env, stP, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hrel := ctx.hrel
  have hnidP := ctx.hnidP
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hpc_lt : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc_next : e.pc + 1 < 2 ^ 32 := by have := ctx.pcLt; have := hrel.codeBound; omega
  have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some .pop := by
    rw [byteAt_eq_ofNat ctx.opEq]; decide
  have hstep_pop : EthLib.Execution.Evm.step .fusaka e = .next <$> popStep e :=
    ethlib_step_of_stackOnly ctx.pcLt hop_eth rfl
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (ctx.hpresP _ hregs_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (ctx.hpresP _ hregs_lt)]
    simpa [regPtr, hoff, u64Ty, u64Val] using hrel.gasEq
  have hheadP : stP.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  by_cases hsp : e.stack.val.length < 1
  · -- Stack underflow
    obtain ⟨stH, hstepsH, hvH, _, _, _, hgas0H, _, _⟩ :=
      call_haltError stP b.regsAddr 5 ctx.hvP ctx.hposP hheadP hregsP (by decide)
    let after := Memory.cleanupReusing st.nextId stH
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
      rw [hstep_pop, ethlib_popStep_lt1 e hsp]; rfl
    have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]
      exact hgas0H
    refine ⟨5, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by decide) hgas0_after⟩
    rw [stepStack_afterPrologue_eq]
    apply mc_block
    dsimp only [stepStack_blk13_body, stepStack_afterPrologue, Generated.fn_stepStack]
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 80 < 256))) rfl) (bool_val_hasType _)
    apply mc_branch_true (ref_local_eval (env_set_self env 14 _) (bool_val_valid _))
    apply mc_block
    have hlt1 : decide (e.stack.val.length < 1) = true := decide_eq_true hsp
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
      (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 16 _) (bool_val_valid true))
    have hargsH : [MemoryAir.Ref.local 1, .constant (.scalar (.int false 8 5))].mapM (fun r => r.eval ((env.set 14 (.scalar (.bool true))).set 16 (.scalar (.bool true)))) =
        .ok [.pointer regsPtrTy b.regsAddr, u8Val 5] := by
      rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
        ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr),
        ref_const_eval (v := .scalar (.int false 8 5)) (by decide)]; rfl
    apply mc_call hargsH hstepsH (u8_val_hasType (by decide))
    exact mc_ret_top (ref_local_eval (env_set_self _ 17 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
  · -- sp ≥ 1: chargeGas(2)
    have hsp_ge : 1 ≤ e.stack.val.length := by omega
    obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpresG, hregsG, hgasG, hothRegG, hluG⟩ :=
      call_chargeGas stP b.regsAddr e.gas 2 ctx.hvP ctx.hposP hheadP hregsP hrel.gasBound (by decide) hgasP
    have hpresPG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id :=
      fun id hid hne => (hluG id (by omega) hne).trans (ctx.hpresP id hid)
    have hstep_pop' := ethlib_popStep_ge1 e hsp_ge
    by_cases hgas : 2 ≤ e.gas
    · -- Success: sp -= 1, pc += 1
      have hok_t : decide (2 ≤ e.gas) = true := decide_eq_true hgas
      rw [hok_t] at hstepsG
      have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hluG st.nextId (by omega) (by omega))]
        exact ctx.hlrR
      have helpSp : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 1 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
        regs_elementPointer hvG hregsG (by decide)
      obtain ⟨st1, hstoreSp, hv1, _, _, hregs1, hloadSp1, hoth1, hlu1⟩ :=
        regs_store_ok hvG hregsG (i := 1) (v := e.stack.val.length - 1) (by decide) (by omega)
      have hlrR_1 : Memory.load st1 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stG st1 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu1 st.nextId (by omega))]
        exact hlrR_G
      have helpPc : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 0 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
        regs_elementPointer hv1 hregs1 (by decide)
      have hloadPc : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) =
          .ok (u64Val e.pc) := by
        have hoff := hrel.regsReg.1
        rw [hoth1 0 (by decide), hothRegG 0 (by decide),
          Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩ (ctx.hpresP _ hregs_lt)]
        simpa [regPtr, regPc, hoff, u64Ty, u64Val] using hrel.pcEq
      obtain ⟨st2, hstorePc, hv2, _, _, hregs2, hloadPc2, hoth2, hlu2⟩ :=
        regs_store_ok hv1 hregs1 (i := 0) (v := e.pc + 1) (by decide) (by omega)
      have hb2 : HeapBoundedBy st2.heap st.nextId st.nextAddress :=
        heapBoundedBy_of_store (heapBoundedBy_of_store (hpresG.2 st.nextId (by omega) st.nextAddress ctx.hbP) hstoreSp) hstorePc
      have hother2 : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → id ≠ b.stackAddr.allocation →
          st2.heap.lookup id = st.heap.lookup id := fun id hid hnr _ =>
        (hlu2 id hnr).trans ((hlu1 id hnr).trans (hpresPG id hid hnr))
      have hstack2 : StackRegion st2 b.stackAddr :=
        stackRegion_of_lookup_eq hrel.stackReg
          ((hlu2 _ (Ne.symm hrel.regsStackDisj)).trans ((hlu1 _ (Ne.symm hrel.regsStackDisj)).trans
            (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))))
      have hreg_other : ∀ r, r ≠ 0 → r ≠ 1 → r ≠ 2 →
          Memory.load st2 (regPtr b r) = Memory.load st (regPtr b r) := fun r h0 h1 h2 => by
        have hoff := hrel.regsReg.1
        simp only [regPtr, hoff, Nat.zero_add]
        rw [hoth2 r h0, hoth1 r h1, hothRegG r h2,
          Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (ctx.hpresP _ hregs_lt)]
      let newStack : Stack := ⟨e.stack.val.tail, by
        have hp := e.stack.property
        cases h : e.stack.val with
        | nil => simp [h] at hsp_ge
        | cons _ tl => simp [h] at hp ⊢; omega⟩
      have hnewLen : newStack.val.length = e.stack.val.length - 1 := by
        simp [newStack, List.length_tail]
      have hgas2 : Memory.load st2 (regPtr b regGas) = .ok (u64Val (e.gas - 2)) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [hoth2 2 (by decide), hoth1 2 (by decide)]; simpa [hgas, regGas] using hgasG
      have hsp2 : Memory.load st2 (regPtr b regSp) = .ok (u64Val newStack.val.length) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regSp, hoff, Nat.zero_add]
        rw [hoth2 1 (by decide), hnewLen]; exact hloadSp1
      have hpc2 : Memory.load st2 (regPtr b regPc) = .ok (u64Val (e.pc + 1)) := by
        have hoff := hrel.regsReg.1; simpa [regPtr, regPc, hoff] using hloadPc2
      have hstackEq2 : ∀ i (hi : i < newStack.val.length),
          Memory.load st2 (stackPtr b (newStack.val.length - 1 - i)) = .ok (u256Val (newStack.val[i])) := by
        intro i hi
        have hoff := hrel.stackReg.1; simp only [stackPtr, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup st st2 true false u256Ty ⟨b.stackAddr.allocation, 32 * (newStack.val.length - 1 - i)⟩
          ((hlu2 _ (Ne.symm hrel.regsStackDisj)).trans ((hlu1 _ (Ne.symm hrel.regsStackDisj)).trans
            (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))))]
        have hi' : i + 1 < e.stack.val.length := by rw [hnewLen] at hi; omega
        have hidx : newStack.val.length - 1 - i = e.stack.val.length - 1 - (i + 1) := by rw [hnewLen]; omega
        have hval : newStack.val[i] = e.stack.val[i + 1]'hi' := by
          simp [newStack, List.getElem_tail]
        rw [hidx, hval]; simpa [stackPtr, hoff, u256Ty, u256Val, newStack] using hrel.stackEq (i + 1) hi'
      have hrelAfter := frameRel_of_regs_stack_update hrel hv2 hb2 hregs2 hstack2 hpc_next (by have := hrel.gasBound; omega)
        hother2 hpc2 hsp2 hgas2
        ((hreg_other 3 (by decide) (by decide) (by decide)).trans hrel.memLenEq)
        ((hreg_other 4 (by decide) (by decide) (by decide)).trans hrel.memCapEq)
        ((hreg_other 5 (by decide) (by decide) (by decide)).trans hrel.codeLenEq)
        ((hreg_other 6 (by decide) (by decide) (by decide)).trans hrel.calldataLenEq)
        ((hreg_other 7 (by decide) (by decide) (by decide)).trans hrel.returndataLenEq)
        hstackEq2
      have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
          .ok (.next { e with stack := newStack, gas := e.gas - 2, pc := e.pc + 1 }) := by
        rw [hstep_pop, hstep_pop']; simp [hgas, newStack, Functor.map, Except.map]
      refine ⟨0, Memory.cleanupReusing st.nextId st2, by decide, ?_, ?_⟩
      · rw [stepStack_afterPrologue_eq]
        apply mc_block
        dsimp only [stepStack_blk13_body, stepStack_afterPrologue, Generated.fn_stepStack]
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 80 < 256))) rfl) (bool_val_hasType _)
        apply mc_branch_true (ref_local_eval (env_set_self env 14 _) (bool_val_valid _))
        apply mc_block
        have hlt1 : decide (e.stack.val.length < 1) = false := decide_eq_false hsp
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega))
          (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 16 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        have hargsG : [MemoryAir.Ref.local 1, .constant (.scalar (.int false 64 2))].mapM (fun r => r.eval (((env.set 14 (.scalar (.bool true))).set 16 (.scalar (.bool false))).set 15 (.scalar .unit))) =
            .ok [.pointer regsPtrTy b.regsAddr, u64Val 2] := by
          rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
            ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr),
            ref_const_eval (v := .scalar (.int false 64 2)) (by decide)]; rfl
        apply mc_call hargsG hstepsG (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 22 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 23 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 27 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) helpSp) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by omega) (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 29 _) (u64_val_valid (by omega))) hstoreSp) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_1) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 31 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPc) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 32 _) (ptr_val_valid _ _ _ _)) hloadPc) (u64_val_hasType hpc_lt)
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 34 _) (u64_val_valid (by omega))) hstorePc) unit_val_hasType
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
      · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
        exact ⟨_, hstep_ok, hrelAfter⟩
    · -- Out of gas
      have hok_f : decide (2 ≤ e.gas) = false := decide_eq_false hgas
      rw [hok_f] at hstepsG
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
        rw [hstep_pop, hstep_pop']; simp [hgas, Functor.map, Except.map]
      let after := Memory.cleanupReusing st.nextId stG
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]
        simpa [hgas, regGas] using hgasG
      refine ⟨4, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          hstep_err (by decide) hgas0_after⟩
      rw [stepStack_afterPrologue_eq]
      apply mc_block
      dsimp only [stepStack_blk13_body, stepStack_afterPrologue, Generated.fn_stepStack]
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 80 < 256))) rfl) (bool_val_hasType _)
      apply mc_branch_true (ref_local_eval (env_set_self env 14 _) (bool_val_valid _))
      apply mc_block
      have hlt1 : decide (e.stack.val.length < 1) = false := decide_eq_false hsp
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega))
        (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 16 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      have hargsG : [MemoryAir.Ref.local 1, .constant (.scalar (.int false 64 2))].mapM (fun r => r.eval (((env.set 14 (.scalar (.bool true))).set 16 (.scalar (.bool false))).set 15 (.scalar .unit))) =
          .ok [.pointer regsPtrTy b.regsAddr, u64Val 2] := by
        rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
          ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr),
          ref_const_eval (v := .scalar (.int false 64 2)) (by decide)]; rfl
      apply mc_call hargsG hstepsG (bool_val_hasType false)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 22 _) (bool_val_valid false))) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 23 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Branch 2: `PUSH0..PUSH32` (`95 ≤ op ≤ 127`) -/

private def stepStack_push_after48 : Code :=
  match stepStack_blk39_body with
  | .bind 40 _ _ (.block 41 _ _ (.branch _ (.bind 46 _ _ (.bind 47 _ _ (.block 48 _ _ rest))) _)) => rest
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepStack_push_blk68 : Code :=
  match stepStack_push_after48 with
  | .block 53 _ _ (.block 59 _ _ (.bind 65 _ _ (.bind 66 _ _ (.bind 67 _ _ rest)))) => rest
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepStack_push_tailK : Code :=
  match stepStack_push_blk68 with
  | .block 68 _ _ k => k
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private theorem stepStack_blk39_body_eq :
    stepStack_blk39_body =
      .bind 40 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 0) (.constant (.int false 8 95))))) (
      .block 41 (.scalar .bool)
        (.branch (.local 40)
          (.bind 43 (.scalar .bool) (.memory (.scalar (.comparison .le (.local 0) (.constant (.int false 8 127))))) (.jump 41 (.local 43)))
          (.jump 41 (.constant (.scalar (.bool false))))) (
      .branch (.local 41)
        (.bind 46 u8Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 0) (.constant (.int false 8 95))))) (
         .bind 47 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 46)))) (
         .block 48 u64Ty
           (.bind 49 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 47) (.constant (.int false 64 0)))))
             (.branch (.local 49) (.jump 48 (.constant (.scalar (.int false 64 2)))) (.jump 48 (.constant (.scalar (.int false 64 3))))))
           stepStack_push_after48)))
        (.jump 39 (.constant (.scalar .unit))))) := rfl

private theorem stepStack_push_after48_eq :
    stepStack_push_after48 =
      .block 53 (.scalar .unit)
        (.bind 54 (.scalar .bool) (.call Generated.FunctionId.fn_chargeGas [.local 1, .local 48]) (
         .bind 55 (.scalar .bool) (.memory (.booleanNot (.local 54))) (
         .branch (.local 55) (.ret (.constant (.scalar (.int false 8 4)))) (.jump 53 (.constant (.scalar .unit)))))) (
      .block 59 (.scalar .unit)
        (.bind 60 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 12) (.constant (.int false 64 1024))))) (
         .branch (.local 60)
           (.bind 61 u8Ty (.call Generated.FunctionId.fn_haltError [.local 1, .constant (.scalar (.int false 8 6))]) (.ret (.local 61)))
           (.jump 59 (.constant (.scalar .unit))))) (
      .bind 65 regsPtrTy (.memory (.load (.local 6))) (
      .bind 66 (.pointer true false u64Ty) (.memory (.elementPointer (.local 65) (.constant (.scalar (.int false 64 0))))) (
      .bind 67 u64Ty (.memory (.load (.local 66)))
      stepStack_push_blk68)))) := rfl

private theorem stepStack_push_blk68_eq :
    stepStack_push_blk68 =
      .block 68 u256Ty
        (.bind 69 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 47) (.constant (.int false 64 0)))))
          (.branch (.local 69)
            (.jump 68 (.constant (.scalar (.int false 256 0))))
            (.bind 71 regsPtrTy (.memory (.load (.local 6))) (
             .bind 72 (.pointer true false u64Ty) (.memory (.elementPointer (.local 71) (.constant (.scalar (.int false 64 5))))) (
             .bind 73 u64Ty (.memory (.load (.local 72))) (
             .bind 74 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 67) (.constant (.int false 64 1))))) (
             .bind 75 u256Ty (.call Generated.FunctionId.fn_loadBeWord [.local 3, .local 73, .local 74, .local 47]) (
             .jump 68 (.local 75)))))))))
        stepStack_push_tailK := rfl

private theorem stepStack_push_tailK_eq :
    stepStack_push_tailK =
      .bind 78 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 12)))) (
      .bind 79 stackPtrTy (.memory (.load (.local 9))) (
      .bind 80 (.pointer true false u256Ty) (.memory (.elementPointer (.local 79) (.local 78))) (
      .bind 81 (.scalar .unit) (.memory (.store (.local 80) (.local 68))) (
      .bind 82 regsPtrTy (.memory (.load (.local 6))) (
      .bind 83 (.pointer true false u64Ty) (.memory (.elementPointer (.local 82) (.constant (.scalar (.int false 64 1))))) (
      .bind 84 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 12) (.constant (.int false 64 1))))) (
      .bind 85 (.scalar .unit) (.memory (.store (.local 83) (.local 84))) (
      .bind 86 regsPtrTy (.memory (.load (.local 6))) (
      .bind 87 (.pointer true false u64Ty) (.memory (.elementPointer (.local 86) (.constant (.scalar (.int false 64 0))))) (
      .bind 88 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 67) (.constant (.int false 64 1))))) (
      .bind 89 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 88) (.local 47)))) (
      .bind 90 (.scalar .unit) (.memory (.store (.local 87) (.local 89))) (
      .ret (.constant (.scalar (.int false 8 0)))))))))))))))) := rfl

private theorem stepStack_push_to48 {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value} {op : Nat}
    (ctx : StackCtx st stP b e env op) (hlo : 95 ≤ op) (hhi : op ≤ 127) :
    let n := op - 95
    let cost := if n = 0 then 2 else 3
    ∃ env48,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_after13, env, stP, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_push_after48, env48, stP,
          [Control.Machine.Frame.block 39 (.scalar .unit) stepStack_after39]⟩⟩, [], .reuse⟩) ∧
      env48 1 = some (.pointer regsPtrTy b.regsAddr) ∧
      env48 3 = some (.pointer (bytePtrTy false) b.codeAddr) ∧
      env48 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
      env48 9 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
      env48 12 = some (u64Val e.stack.val.length) ∧
      env48 47 = some (u64Val n) ∧
      env48 48 = some (u64Val cost) := by
  intro n cost
  have hn_lt256 : n < 256 := by omega
  have hn_lt64 : n < 2 ^ 64 := by omega
  have hcost_lt : cost < 2 ^ 64 := by dsimp only [cost]; split <;> omega
  let e40 := env.set 40 (.scalar (.bool true))
  let e41 := (e40.set 43 (.scalar (.bool true))).set 41 (.scalar (.bool true))
  let e46 := e41.set 46 (u8Val n)
  let e47 := e46.set 47 (u64Val n)
  let e48 := (e47.set 49 (.scalar (.bool (decide (n = 0))))).set 48 (u64Val cost)
  refine ⟨e48, ?_,
    by simp [e48, e47, e46, e41, e40, env_set_ne, ctx.he1],
    by simp [e48, e47, e46, e41, e40, env_set_ne, ctx.he3],
    by simp [e48, e47, e46, e41, e40, env_set_ne, ctx.he6],
    by simp [e48, e47, e46, e41, e40, env_set_ne, ctx.he9],
    by simp [e48, e47, e46, e41, e40, env_set_ne, ctx.he12],
    by simp [e48, e47, env_set_ne, env_set_self],
    env_set_self _ 48 _⟩
  rw [stepStack_after13_eq]
  apply mc_block
  rw [stepStack_blk39_body_eq]
  apply mc_bind (prim_cmp_u_eval (op := .ge)
    (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
    (scalar_ref_const_eval (u8_scalar_valid (by decide : 95 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
    (bool_val_hasType true)
  apply mc_block
  apply mc_branch_true (ref_local_eval (env_set_self env 40 _) (bool_val_valid true))
  apply mc_bind (prim_cmp_u_eval (op := .le)
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
    (scalar_ref_const_eval (u8_scalar_valid (by decide : 127 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
    (bool_val_hasType true)
  apply mc_jump_hit (ref_local_eval (env_set_self _ 43 _) (bool_val_valid true)) (bool_val_hasType true)
  apply mc_branch_true (ref_local_eval (env_set_self (e40.set 43 _) 41 _) (bool_val_valid true))
  apply mc_bind (prim_sub_nat_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [e41, e40, env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
    (scalar_ref_const_eval (u8_scalar_valid (by decide : 95 < 256)))
    (by omega) (by omega))
    (u8_val_hasType hn_lt256)
  apply mc_bind (prim_cast_nat_eval (op := .local 46)
    (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using env_set_self e41 46 (u8Val n))) (u8_scalar_valid hn_lt256))
    (by omega))
    (u64_val_hasType hn_lt64)
  apply mc_block
  by_cases hn0 : n = 0
  · have hcond : decide (n = 0) = true := decide_eq_true hn0
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e47, env_set_self, u64Val])) (u64_scalar_valid hn_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 0 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
      (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self e47 49 _) (bool_val_valid true))
    have hc2 : u64Val cost = .scalar (.int false 64 2) := by simp [cost, hn0, u64Val]
    have he48_eq : (e47.set 49 (.scalar (.bool true))).set 48 (u64Val cost) = e48 := by simp [e48, hcond]
    apply mc_jump_hit (by rw [hc2]; exact ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) (u64_val_hasType hcost_lt)
    rw [he48_eq]; exact Steps.refl _
  · have hcond : decide (n = 0) = false := decide_eq_false hn0
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e47, env_set_self, u64Val])) (u64_scalar_valid hn_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 0 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega))
      (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self e47 49 _) (bool_val_valid false))
    have hc3 : u64Val cost = .scalar (.int false 64 3) := by simp [cost, hn0, u64Val]
    have he48_eq : (e47.set 49 (.scalar (.bool false))).set 48 (u64Val cost) = e48 := by simp [e48, hcond]
    apply mc_jump_hit (by rw [hc3]; exact ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64))) (u64_val_hasType hcost_lt)
    rw [he48_eq]; exact Steps.refl _

theorem mapM_eval2 {env : MemoryAir.Env} {r1 r2 : MemoryAir.Ref} {v1 v2 : Value}
    (h1 : r1.eval env = .ok v1) (h2 : r2.eval env = .ok v2) :
    [r1, r2].mapM (fun r => r.eval env) = .ok [v1, v2] := by
  simp [List.mapM_cons, List.mapM_nil, h1, h2, bind, Except.bind, pure, Except.pure]

theorem mapM_eval4 {env : MemoryAir.Env} {r1 r2 r3 r4 : MemoryAir.Ref} {v1 v2 v3 v4 : Value}
    (h1 : r1.eval env = .ok v1) (h2 : r2.eval env = .ok v2)
    (h3 : r3.eval env = .ok v3) (h4 : r4.eval env = .ok v4) :
    [r1, r2, r3, r4].mapM (fun r => r.eval env) = .ok [v1, v2, v3, v4] := by
  simp [List.mapM_cons, List.mapM_nil, h1, h2, h3, h4, bind, Except.bind, pure, Except.pure]

private theorem stepStack_push_blk68_eval {st stP stG : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env67 : MemoryAir.Env} {args : List Value} {n : Nat}
    {fs : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    (hrel : FrameRel st b e 3072) (hn_lt33 : n < 33) (hpc_lt : e.pc < e.code.size)
    (hvG : stG.valid = true) (hposG : 0 < stG.nextAddress)
    (hheadG : stG.nextAddress + 256 < Memory.addressLimit)
    (hstG_nid : st.nextId + 2 ≤ stG.nextId)
    (hregsG : RegsRegion stG b.regsAddr)
    (hcodeCL : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 5⟩) = .ok (u64Val e.code.size))
    (hcodeRegG : ByteArray.Region stG ⟨b.codeAddr, e.code.size⟩ false)
    (hcodeBytesG : ∀ idx < e.code.size,
      Memory.load stG (.pointer (.pointer false false u8Ty) ⟨b.codeAddr.allocation, b.codeAddr.offset + idx⟩) =
        .ok (u8Val (byteAt e.code idx).toNat))
    (hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr))
    (he3 : env67 3 = some (.pointer (bytePtrTy false) b.codeAddr))
    (he6 : env67 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩))
    (he47 : env67 47 = some (u64Val n))
    (he67 : env67 67 = some (u64Val e.pc)) :
    let val : U256 := pushData e.code e.pc n
    ∃ env68 stW,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_push_blk68, env67, stG, fs⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_push_tailK, env68, stW, fs⟩⟩, [], .reuse⟩) ∧
      stW.valid = true ∧
      (∀ id < st.nextId + 2, stW.heap.lookup id = stG.heap.lookup id) ∧
      PreservesHeapBounds stG stW ∧
      env68 68 = some (u256Val val) ∧
      (∀ k < 68, env68 k = env67 k) := by
  intro val
  have hn_lt64 : n < 2 ^ 64 := by omega
  have hpc_lt64 : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hcode_lt64 : e.code.size < 2 ^ 64 := by have := hrel.codeBound; omega
  by_cases hn0 : n = 0
  · refine ⟨(env67.set 69 (.scalar (.bool true))).set 68 (u256Val val), stG, ?_, hvG, fun _ _ => rfl,
      preservesHeapBounds_refl stG, env_set_self _ 68 _,
      fun k hk => by simp [env_set_ne, show k ≠ 68 by omega, show k ≠ 69 by omega]⟩
    rw [stepStack_push_blk68_eq]
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using he47)) (u64_scalar_valid hn_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 0 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
      (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self env67 69 _) (bool_val_valid true))
    have hv0 : val = 0 := by simp [val, hn0, ethlib_pushData_zero]
    have h0toNat : (0 : U256).toNat = 0 := BitVec.toNat_zero
    have h0valid : (Value.scalar (.int false 256 0)).valid = true := by
      have h := u256_val_valid (0 : U256)
      unfold u256Val at h
      rw [h0toNat] at h
      exact h
    have h0eq : u256Val val = Value.scalar (.int false 256 0) := by
      rw [hv0]; unfold u256Val; rw [h0toNat]; rfl
    apply mc_jump_hit (by rw [h0eq]; exact ref_const_eval h0valid) (u256_val_hasType val)
    exact Steps.refl _
  · have helpCL : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 5 =
        .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 5⟩) :=
      regs_elementPointer hvG hregsG (by decide)
    obtain ⟨stW, hstepsW, hvW, _, _, hpresW, hluW⟩ :=
      call_loadBeWord stG b.codeAddr e.code (e.pc + 1) n hvG hposG hheadG hcode_lt64 (by omega) (by omega)
        hcodeRegG hcodeBytesG
    let e75 := ((((((env67.set 69 (.scalar (.bool false))).set 71 (.pointer regsPtrTy b.regsAddr)).set 72
      (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 5⟩)).set 73 (u64Val e.code.size)).set 74
      (u64Val (e.pc + 1))).set 75 (u256Val val))
    refine ⟨e75.set 68 (u256Val val), stW, ?_, hvW, fun id hid => hluW id (by omega), hpresW,
      env_set_self e75 68 _,
      fun k hk => by simp [e75, env_set_ne, show k ≠ 68 by omega, show k ≠ 69 by omega, show k ≠ 71 by omega,
        show k ≠ 72 by omega, show k ≠ 73 by omega, show k ≠ 74 by omega, show k ≠ 75 by omega]⟩
    rw [stepStack_push_blk68_eq]
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using he47)) (u64_scalar_valid hn_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 0 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega))
      (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self env67 69 _) (bool_val_valid false))
    apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hlrR_G)
      (ptr_val_hasType _ _ _ _)
    apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 71 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 5 < 2 ^ 64))) helpCL) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 72 _) (ptr_val_valid _ _ _ _)) hcodeCL)
      (u64_val_hasType hcode_lt64)
    apply mc_bind (prim_add_nat_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he67, u64Val])) (u64_scalar_valid hpc_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
      (by omega))
      (u64_val_hasType (by omega))
    have hargsW : [MemoryAir.Ref.local 3, .local 73, .local 74, .local 47].mapM (fun r => r.eval
        (((((env67.set 69 (.scalar (.bool false))).set 71 (.pointer regsPtrTy b.regsAddr)).set 72
          (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 5⟩)).set 73 (u64Val e.code.size)).set 74
          (u64Val (e.pc + 1)))) =
        .ok [.pointer (bytePtrTy false) b.codeAddr, u64Val e.code.size, u64Val (e.pc + 1), u64Val n] :=
      mapM_eval4
        (ref_local_eval (by simp [env_set_ne, he3]) (ptr_val_valid false true u8Ty b.codeAddr))
        (ref_local_eval (by simp [env_set_ne, env_set_self]) (u64_val_valid hcode_lt64))
        (ref_local_eval (env_set_self _ 74 (u64Val (e.pc + 1))) (u64_val_valid (n := e.pc + 1) (by omega)))
        (ref_local_eval (by simp [env_set_ne, he47]) (u64_val_valid hn_lt64))
    have hval_eq : loadWord e.code (e.pc + 1) n = val := rfl
    rw [hval_eq] at hstepsW
    apply mc_call hargsW hstepsW (u256_val_hasType val)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 75 (u256Val val)) (u256_val_valid val)) (u256_val_hasType val)
    exact Steps.refl _

private theorem stepStack_push {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value} {op : Nat}
    (ctx : StackCtx st stP b e env op) (hlo : 95 ≤ op) (hhi : op ≤ 127) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_after13, env, stP, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hrel := ctx.hrel
  have hnidP := ctx.hnidP
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hcode_lt : b.codeAddr.allocation < st.nextId := byteRegion_alloc_lt hrel.stateValid hrel.codeReg
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hpc_lt : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  let n : Nat := op - 95
  have hn_lt33 : n < 33 := by omega
  have hn_lt64 : n < 2 ^ 64 := by omega
  have hpc_next : e.pc + (1 + n) < 2 ^ 32 := by have := ctx.pcLt; have := hrel.codeBound; omega
  have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some (.push ⟨n, hn_lt33⟩) := by
    rw [byteAt_eq_ofNat ctx.opEq]; exact ethlib_op_ofByte_push hlo hhi
  have hstep_push : EthLib.Execution.Evm.step .fusaka e = .next <$> pushN ⟨n, hn_lt33⟩ e :=
    ethlib_step_of_stackOnly ctx.pcLt hop_eth rfl
  let cost : Nat := if n = 0 then 2 else 3
  have hcost_lt : cost < 2 ^ 64 := by dsimp only [cost]; split <;> omega
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (ctx.hpresP _ hregs_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (ctx.hpresP _ hregs_lt)]
    simpa [regPtr, hoff, u64Ty, u64Val] using hrel.gasEq
  have hheadP : stP.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpresG, hregsG, hgasG, hothRegG, hluG⟩ :=
    call_chargeGas stP b.regsAddr e.gas cost ctx.hvP ctx.hposP hheadP hregsP hrel.gasBound hcost_lt hgasP
  have hpresPG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id :=
    fun id hid hne => (hluG id (by omega) hne).trans (ctx.hpresP id hid)
  have hstep_push' := ethlib_pushN_eq ⟨n, hn_lt33⟩ e
  obtain ⟨env48, hto48, h48_1, h48_3, h48_6, h48_9, h48_12, h48_47, h48_48⟩ :=
    stepStack_push_to48 (args := args) ctx hlo hhi
  have hargsG : [MemoryAir.Ref.local 1, .local 48].mapM (fun r => r.eval env48) =
      .ok [.pointer regsPtrTy b.regsAddr, u64Val cost] := by
    rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
      ref_local_eval h48_1 (ptr_val_valid true true u64Ty b.regsAddr),
      ref_local_eval h48_48 (u64_val_valid hcost_lt)]
  by_cases hgas : cost ≤ e.gas
  · have hok_t : decide (cost ≤ e.gas) = true := decide_eq_true hgas
    rw [hok_t] at hstepsG
    let env53 := ((env48.set 54 (.scalar (.bool true))).set 55 (.scalar (.bool false))).set 53 (.scalar .unit)
    by_cases hsp_ov : e.stack.val.length ≥ 1024
    · have hheadG : stG.nextAddress + 32 < Memory.addressLimit := by
        have := hrel.addrHeadroom; have := ctx.hnaP; omega
      obtain ⟨stH, hstepsH, hvH, _, _, _, hgas0H, _, _⟩ :=
        call_haltError stG b.regsAddr 6 hvG hposG hheadG hregsG (by decide)
      have hnotlt : ¬ e.stack.val.length < 1024 := by omega
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackOverflow := by
        rw [hstep_push, hstep_push']; simp [cost, hgas, hnotlt, Functor.map, Except.map]
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]
        exact hgas0H
      refine ⟨6, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          hstep_err (by decide) hgas0_after⟩
      apply mc_trans hto48
      rw [stepStack_push_after48_eq]
      apply mc_block
      apply mc_call hargsG hstepsG (bool_val_hasType true)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 54 _) (bool_val_valid true))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 55 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .ge)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h48_12, u64Val])) (u64_scalar_valid hsp_lt))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1024 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
        (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 60 _) (bool_val_valid true))
      have hargsH : [MemoryAir.Ref.local 1, .constant (.scalar (.int false 8 6))].mapM (fun r => r.eval
          (env53.set 60 (.scalar (.bool true)))) = .ok [.pointer regsPtrTy b.regsAddr, u8Val 6] := by
        rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
          ref_local_eval (by simp [env53, env_set_ne, h48_1]) (ptr_val_valid true true u64Ty b.regsAddr),
          ref_const_eval (v := .scalar (.int false 8 6)) (by decide)]; rfl
      apply mc_call hargsH hstepsH (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self _ 61 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · have hsp_lt1024 : e.stack.val.length < 1024 := by omega
      have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hluG st.nextId (by omega) (by omega))]
        exact ctx.hlrR
      have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) =
          .ok (.pointer stackPtrTy b.stackAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hluG (st.nextId + 1) (by omega) (by omega))]
        exact ctx.hlrS
      have hstG_nid : st.nextId + 2 ≤ stG.nextId := by have := hpresG.1; omega
      have helpPcG : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 0 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
        regs_elementPointer hvG hregsG (by decide)
      have hloadPcG : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) =
          .ok (u64Val e.pc) := by
        have hoff := hrel.regsReg.1
        rw [hothRegG 0 (by decide),
          Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩ (ctx.hpresP _ hregs_lt)]
        simpa [regPtr, regPc, hoff, u64Ty, u64Val] using hrel.pcEq
      have hloadCL : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 5⟩) =
          .ok (u64Val e.code.size) := by
        have hoff := hrel.regsReg.1
        rw [hothRegG 5 (by decide),
          Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 5⟩ (ctx.hpresP _ hregs_lt)]
        simpa [regPtr, regCodeLen, hoff, u64Ty, u64Val] using hrel.codeLenEq
      have hcodeRegG : ByteArray.Region stG ⟨b.codeAddr, e.code.size⟩ false :=
        byteRegion_of_lookup_eq hrel.codeReg (hpresPG _ hcode_lt (Ne.symm hrel.regsReadonlyDisj.1))
      have hcodeBytesG : ∀ idx < e.code.size,
          Memory.load stG (.pointer (.pointer false false u8Ty) ⟨b.codeAddr.allocation, b.codeAddr.offset + idx⟩) =
            .ok (u8Val (byteAt e.code idx).toNat) := fun idx hi => by
        rw [Memory.load_eq_of_lookup st stG false false u8Ty ⟨b.codeAddr.allocation, b.codeAddr.offset + idx⟩ (hpresPG _ hcode_lt (Ne.symm hrel.regsReadonlyDisj.1))]
        exact hrel.codeEq idx hi
      have hheadG : stG.nextAddress + 256 < Memory.addressLimit := by
        have := hrel.addrHeadroom; have := ctx.hnaP; omega
      let env67 := (((((env53.set 60 (.scalar (.bool false))).set 59 (.scalar .unit)).set 65 (.pointer regsPtrTy b.regsAddr)).set 66
        (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩)).set 67 (u64Val e.pc))
      let val : U256 := pushData e.code e.pc n
      obtain ⟨env68, stW, hsteps68, hvW, hluW, hpresW, he68_68, he68_lt⟩ :=
        stepStack_push_blk68_eval (stP := stP) (env67 := env67) (args := args)
          (fs := [Control.Machine.Frame.block 39 (.scalar .unit) stepStack_after39])
          hrel hn_lt33 ctx.pcLt hvG hposG hheadG hstG_nid hregsG hloadCL hcodeRegG hcodeBytesG hlrR_G
          (by simp [env67, env53, env_set_ne, h48_3])
          (by simp [env67, env53, env_set_ne, h48_6])
          (by simp [env67, env53, env_set_ne, h48_47, n])
          (env_set_self _ 67 _)
      have hlrR_W : Memory.load stW (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stG stW false false regsPtrTy ⟨st.nextId, 0⟩ (hluW st.nextId (by omega))]
        exact hlrR_G
      have hlrS_W : Memory.load stW (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) =
          .ok (.pointer stackPtrTy b.stackAddr) := by
        rw [Memory.load_eq_of_lookup stG stW false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hluW (st.nextId + 1) (by omega))]
        exact hlrS_G
      have hregsW : RegsRegion stW b.regsAddr :=
        regsRegion_of_lookup_eq hregsG (hluW _ (by omega))
      have hstackW : StackRegion stW b.stackAddr :=
        stackRegion_of_lookup_eq hrel.stackReg
          ((hluW b.stackAddr.allocation (by omega)).trans (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj)))
      have helpSt : Memory.elementPointer stW (.pointer stackPtrTy b.stackAddr) e.stack.val.length =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * e.stack.val.length⟩) :=
        stack_elementPointer hvW hstackW hsp_lt1024
      obtain ⟨st1, hstoreVal, hv1, _, _, hstack1, hloadVal1, hothStack1, hlu1⟩ :=
        stack_store_ok hvW hstackW (w := val) hsp_lt1024
      have hlrR_1 : Memory.load st1 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stW st1 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu1 st.nextId (by omega))]
        exact hlrR_W
      have hregs1 : RegsRegion st1 b.regsAddr :=
        regsRegion_of_lookup_eq hregsW (hlu1 _ hrel.regsStackDisj)
      have helpSp1 : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 1 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
        regs_elementPointer hv1 hregs1 (by decide)
      obtain ⟨st2, hstoreSp, hv2, _, _, hregs2, hloadSp2, hothReg2, hlu2⟩ :=
        regs_store_ok hv1 hregs1 (i := 1) (v := e.stack.val.length + 1) (by decide) (by omega)
      have hlrR_2 : Memory.load st2 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup st1 st2 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu2 st.nextId (by omega))]
        exact hlrR_1
      have helpPc2 : Memory.elementPointer st2 (.pointer regsPtrTy b.regsAddr) 0 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
        regs_elementPointer hv2 hregs2 (by decide)
      obtain ⟨st3, hstorePc, hv3, _, _, hregs3, hloadPc3, hothReg3, hlu3⟩ :=
        regs_store_ok hv2 hregs2 (i := 0) (v := e.pc + 1 + n) (by decide) (by omega)
      have hb3 : HeapBoundedBy st3.heap st.nextId st.nextAddress :=
        heapBoundedBy_of_store
          (heapBoundedBy_of_store
            (heapBoundedBy_of_store (hpresW.2 st.nextId (by have := hpresG.1; omega) st.nextAddress (hpresG.2 st.nextId (by omega) st.nextAddress ctx.hbP)) hstoreVal)
            hstoreSp)
          hstorePc
      have hother3 : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → id ≠ b.stackAddr.allocation →
          st3.heap.lookup id = st.heap.lookup id := fun id hid hnr hns =>
        (hlu3 id hnr).trans ((hlu2 id hnr).trans ((hlu1 id hns).trans ((hluW id (by omega)).trans (hpresPG id hid hnr))))
      have hstack3 : StackRegion st3 b.stackAddr :=
        stackRegion_of_lookup_eq hstack1
          ((hlu3 _ (Ne.symm hrel.regsStackDisj)).trans (hlu2 _ (Ne.symm hrel.regsStackDisj)))
      have hreg_other : ∀ r, r ≠ 0 → r ≠ 1 → r ≠ 2 →
          Memory.load st3 (regPtr b r) = Memory.load st (regPtr b r) := fun r h0 h1 h2 => by
        have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
        rw [hothReg3 r h0, hothReg2 r h1,
          Memory.load_eq_of_lookup stG st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ ((hlu1 _ hrel.regsStackDisj).trans (hluW _ (by omega))),
          hothRegG r h2, Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (ctx.hpresP _ hregs_lt)]
      let newStack : Stack := ⟨val :: e.stack.val, by simp [STACK_LIMIT]; omega⟩
      have hgas3 : Memory.load st3 (regPtr b regGas) = .ok (u64Val (e.gas - cost)) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [hothReg3 2 (by decide), hothReg2 2 (by decide),
          Memory.load_eq_of_lookup stG st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * 2⟩ ((hlu1 _ hrel.regsStackDisj).trans (hluW _ (by omega)))]
        simpa [hgas, regGas] using hgasG
      have hsp3 : Memory.load st3 (regPtr b regSp) = .ok (u64Val newStack.val.length) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regSp, hoff, Nat.zero_add]
        rw [hothReg3 1 (by decide)]; simpa [newStack] using hloadSp2
      have hpc3 : Memory.load st3 (regPtr b regPc) = .ok (u64Val (e.pc + (1 + n))) := by
        have hoff := hrel.regsReg.1
        have hadd : e.pc + (1 + n) = e.pc + 1 + n := by omega
        rw [hadd]; simpa [regPtr, regPc, hoff] using hloadPc3
      have hstackEq3 : ∀ i (hi : i < newStack.val.length),
          Memory.load st3 (stackPtr b (newStack.val.length - 1 - i)) = .ok (u256Val (newStack.val[i])) := by
        intro i hi
        have hoff := hrel.stackReg.1; simp only [stackPtr, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup st1 st3 true false u256Ty ⟨b.stackAddr.allocation, 32 * (newStack.val.length - 1 - i)⟩
          ((hlu3 _ (Ne.symm hrel.regsStackDisj)).trans (hlu2 _ (Ne.symm hrel.regsStackDisj)))]
        cases i with
        | zero =>
          have hslot : newStack.val.length - 1 - 0 = e.stack.val.length := by simp [newStack]
          rw [hslot]; simpa [newStack] using hloadVal1
        | succ j =>
          have hj : j < e.stack.val.length := by simp [newStack] at hi; omega
          have hslot : newStack.val.length - 1 - (j + 1) = e.stack.val.length - 1 - j := by simp [newStack]; omega
          rw [hslot, hothStack1 (e.stack.val.length - 1 - j) (by omega),
            Memory.load_eq_of_lookup st stW true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - j)⟩
              ((hluW b.stackAddr.allocation (by omega)).trans (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj)))]
          simpa [stackPtr, hoff, u256Ty, u256Val, newStack] using hrel.stackEq j hj
      have hrelAfter := frameRel_of_regs_stack_update hrel hv3 hb3 hregs3 hstack3 hpc_next
        (by have := hrel.gasBound; omega) hother3 hpc3 hsp3 hgas3
        ((hreg_other 3 (by decide) (by decide) (by decide)).trans hrel.memLenEq)
        ((hreg_other 4 (by decide) (by decide) (by decide)).trans hrel.memCapEq)
        ((hreg_other 5 (by decide) (by decide) (by decide)).trans hrel.codeLenEq)
        ((hreg_other 6 (by decide) (by decide) (by decide)).trans hrel.calldataLenEq)
        ((hreg_other 7 (by decide) (by decide) (by decide)).trans hrel.returndataLenEq)
        hstackEq3
      have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
          .ok (.next { e with stack := newStack, gas := e.gas - cost, pc := e.pc + (1 + n) }) := by
        rw [hstep_push, hstep_push']; simp [cost, hgas, hsp_lt1024, newStack, val, Functor.map, Except.map]
      refine ⟨0, Memory.cleanupReusing st.nextId st3, by decide, ?_, ?_⟩
      · apply mc_trans hto48
        rw [stepStack_push_after48_eq]
        apply mc_block
        apply mc_call hargsG hstepsG (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 54 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 55 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h48_12, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1024 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega))
          (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 60 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h48_6]) (ptr_val_valid _ _ _ _)) hlrR_G)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 65 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPcG) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 66 _) (ptr_val_valid _ _ _ _)) hloadPcG)
          (u64_val_hasType hpc_lt)
        apply mc_trans hsteps68
        rw [stepStack_push_tailK_eq]
        apply mc_bind (prim_cast_nat_eval (op := .local 12)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [he68_lt 12 (by decide), env67, env53, env_set_ne, h48_12, u64Val])) (u64_scalar_valid hsp_lt))
          (by omega))
          (u64_val_hasType hsp_lt)
        apply mc_bind (prim_load_eval
          (ref_local_eval (by simp [env_set_ne, he68_lt 9 (by decide), env67, env53, h48_9]) (ptr_val_valid _ _ _ _)) hlrS_W)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 79 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hsp_lt)) helpSt) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 80 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, he68_68, val, n]) (u256_val_valid val)) hstoreVal) unit_val_hasType
        apply mc_bind (prim_load_eval
          (ref_local_eval (by simp [env_set_ne, he68_lt 6 (by decide), env67, env53, h48_6]) (ptr_val_valid _ _ _ _)) hlrR_1)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 82 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) helpSp1) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he68_lt 12 (by decide), env67, env53, h48_12, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 84 _) (u64_val_valid (by omega))) hstoreSp) unit_val_hasType
        apply mc_bind (prim_load_eval
          (ref_local_eval (by simp [env_set_ne, he68_lt 6 (by decide), env67, env53, h48_6]) (ptr_val_valid _ _ _ _)) hlrR_2)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 86 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPc2) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he68_lt 67 (by decide), env67, env_set_self, u64Val])) (u64_scalar_valid hpc_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid (n := e.pc + 1) (by omega)))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he68_lt 47 (by decide), env67, env53, h48_47, u64Val, n])) (u64_scalar_valid hn_lt64))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 89 _) (u64_val_valid (by omega))) hstorePc) unit_val_hasType
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
      · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
        exact ⟨_, hstep_ok, hrelAfter⟩
  · have hok_f : decide (cost ≤ e.gas) = false := decide_eq_false hgas
    rw [hok_f] at hstepsG
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
      rw [hstep_push, hstep_push']; simp [cost, hgas, Functor.map, Except.map]
    let after := Memory.cleanupReusing st.nextId stG
    have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]
      simpa [hgas, regGas] using hgasG
    refine ⟨4, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by decide) hgas0_after⟩
    apply mc_trans hto48
    rw [stepStack_push_after48_eq]
    apply mc_block
    apply mc_call hargsG hstepsG (bool_val_hasType false)
    apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 54 _) (bool_val_valid false))) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 55 _) (bool_val_valid true))
    exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Branch 3: `DUP1..DUP16` (`128 ≤ op ≤ 143`) -/

private theorem stepStack_dup {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value} {op : Nat}
    (ctx : StackCtx st stP b e env op) (hlo : 128 ≤ op) (hhi : op ≤ 143) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_after39, env, stP, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hrel := ctx.hrel
  have hnidP := ctx.hnidP
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hpc_lt : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc_next : e.pc + 1 < 2 ^ 32 := by have := ctx.pcLt; have := hrel.codeBound; omega
  let n : Nat := op - 128
  let d : Nat := n + 1
  have hn_lt16 : n < 16 := by omega
  have hn_lt256 : n < 256 := by omega
  have hn_lt64 : n < 2 ^ 64 := by omega
  have hd_lt64 : d < 2 ^ 64 := by omega
  have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some (.dup ⟨n, hn_lt16⟩) := by
    rw [byteAt_eq_ofNat ctx.opEq]; exact ethlib_op_ofByte_dup hlo hhi
  have hstep_dup : EthLib.Execution.Evm.step .fusaka e = .next <$> dupN ⟨n, hn_lt16⟩ e :=
    ethlib_step_of_stackOnly ctx.pcLt hop_eth rfl
  have hstep_dup' := ethlib_dupN_eq ⟨n, hn_lt16⟩ e
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (ctx.hpresP _ hregs_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (ctx.hpresP _ hregs_lt)]
    simpa [regPtr, hoff, u64Ty, u64Val] using hrel.gasEq
  have hheadP : stP.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpresG, hregsG, hgasG, hothRegG, hluG⟩ :=
    call_chargeGas stP b.regsAddr e.gas 3 ctx.hvP ctx.hposP hheadP hregsP hrel.gasBound (by decide) hgasP
  have hpresPG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id :=
    fun id hid hne => (hluG id (by omega) hne).trans (ctx.hpresP id hid)
  have hge128 : decide (128 ≤ op) = true := decide_eq_true hlo
  have hle143 : decide (op ≤ 143) = true := decide_eq_true hhi
  let e103 := (((((env.set 95 (.scalar (.bool true))).set 98 (.scalar (.bool true))).set 96 (.scalar (.bool true))).set 101 (u8Val n)).set 102 (u64Val n)).set 103 (u64Val d)
  have hargsG : [MemoryAir.Ref.local 1, .constant (.scalar (.int false 64 3))].mapM (fun r => r.eval e103) =
      .ok [.pointer regsPtrTy b.regsAddr, u64Val 3] := by
    rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
      ref_local_eval (by simp [e103, env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr),
      ref_const_eval (v := .scalar (.int false 64 3)) (by decide)]; rfl
  have hheadG : stG.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  by_cases hgas : 3 ≤ e.gas
  · have hok_t : decide (3 ≤ e.gas) = true := decide_eq_true hgas
    rw [hok_t] at hstepsG
    by_cases hsp_u : e.stack.val.length < d
    · -- Stack underflow
      obtain ⟨stH, hstepsH, hvH, _, _, _, hgas0H, _, _⟩ :=
        call_haltError stG b.regsAddr 5 hvG hposG hheadG hregsG (by decide)
      have hnot_ge_sp : ¬ (n + 1 ≤ e.stack.val.length) := by omega
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
        rw [hstep_dup, hstep_dup']; simp [hgas, hnot_ge_sp, Functor.map, Except.map]
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]
        exact hgas0H
      refine ⟨5, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          hstep_err (by decide) hgas0_after⟩
      rw [stepStack_after39_eq]
      apply mc_block
      dsimp only [stepStack_blk94_body, stepStack_after39, stepStack_after13, stepStack_afterPrologue, Generated.fn_stepStack]
      apply mc_bind (prim_cmp_u_eval (op := .ge)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 128 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
        (bool_val_hasType true)
      apply mc_block
      apply mc_branch_true (ref_local_eval (env_set_self env 95 _) (bool_val_valid true))
      apply mc_bind (prim_cmp_u_eval (op := .le)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 143 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
        (bool_val_hasType true)
      apply mc_jump_hit (ref_local_eval (env_set_self _ 98 _) (bool_val_valid true)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 96 _) (bool_val_valid true))
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 128 < 256)))
        (by omega) (by omega))
        (u8_val_hasType (by omega))
      apply mc_bind (prim_cast_nat_eval (op := .local 101)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, n])) (u8_scalar_valid hn_lt256))
        (by omega))
        (u64_val_hasType (by omega))
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid hn_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
        (by omega))
        (u64_val_hasType (by omega))
      apply mc_block
      apply mc_call hargsG hstepsG (bool_val_hasType true)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 105 _) (bool_val_valid true))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 106 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      have hlt_t : decide (e.stack.val.length < d) = true := decide_eq_true hsp_u
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hd_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 111 _) (bool_val_valid true))
      have hargsH : [MemoryAir.Ref.local 1, .constant (.scalar (.int false 8 5))].mapM (fun r => r.eval ((((e103.set 105 (.scalar (.bool true))).set 106 (.scalar (.bool false))).set 104 (.scalar .unit)).set 111 (.scalar (.bool true)))) =
          .ok [.pointer regsPtrTy b.regsAddr, u8Val 5] := by
        rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
          ref_local_eval (by simp [e103, env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr),
          ref_const_eval (v := .scalar (.int false 8 5)) (by decide)]; rfl
      apply mc_call hargsH hstepsH (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self _ 112 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · have hsp_ge : n + 1 ≤ e.stack.val.length := by omega
      by_cases hsp_ov : e.stack.val.length ≥ 1024
      · -- Stack overflow
        obtain ⟨stH, hstepsH, hvH, _, _, _, hgas0H, _, _⟩ :=
          call_haltError stG b.regsAddr 6 hvG hposG hheadG hregsG (by decide)
        have hnotlt : ¬ e.stack.val.length < 1024 := by omega
        have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackOverflow := by
          rw [hstep_dup, hstep_dup']; simp [hgas, hsp_ge, hnotlt, Functor.map, Except.map]
        let after := Memory.cleanupReusing st.nextId stH
        have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
          rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]
          exact hgas0H
        refine ⟨6, after, by decide, ?_,
          stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
            hstep_err (by decide) hgas0_after⟩
        rw [stepStack_after39_eq]
        apply mc_block
        dsimp only [stepStack_blk94_body, stepStack_after39, stepStack_after13, stepStack_afterPrologue, Generated.fn_stepStack]
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 128 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
          (bool_val_hasType true)
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self env 95 _) (bool_val_valid true))
        apply mc_bind (prim_cmp_u_eval (op := .le)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 143 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
          (bool_val_hasType true)
        apply mc_jump_hit (ref_local_eval (env_set_self _ 98 _) (bool_val_valid true)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 96 _) (bool_val_valid true))
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 128 < 256)))
          (by omega) (by omega))
          (u8_val_hasType (by omega))
        apply mc_bind (prim_cast_nat_eval (op := .local 101)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, n])) (u8_scalar_valid hn_lt256))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid hn_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_block
        apply mc_call hargsG hstepsG (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 105 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 106 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        have hlt_f : decide (e.stack.val.length < d) = false := decide_eq_false hsp_u
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hd_lt64))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 111 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        have hov_t : decide (1024 ≤ e.stack.val.length) = true := decide_eq_true hsp_ov
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1024 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
          (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 117 _) (bool_val_valid true))
        have hargsH : [MemoryAir.Ref.local 1, .constant (.scalar (.int false 8 6))].mapM (fun r => r.eval ((((((e103.set 105 (.scalar (.bool true))).set 106 (.scalar (.bool false))).set 104 (.scalar .unit)).set 111 (.scalar (.bool false))).set 110 (.scalar .unit)).set 117 (.scalar (.bool true)))) =
            .ok [.pointer regsPtrTy b.regsAddr, u8Val 6] := by
          rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
            ref_local_eval (by simp [e103, env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr),
            ref_const_eval (v := .scalar (.int false 8 6)) (by decide)]; rfl
        apply mc_call hargsH hstepsH (u8_val_hasType (by decide))
        exact mc_ret_top (ref_local_eval (env_set_self _ 118 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
      · -- Success: stack[sp] = stack[sp - d], sp += 1, pc += 1
        have hsp_lt1024 : e.stack.val.length < 1024 := by omega
        have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
            .ok (.pointer regsPtrTy b.regsAddr) := by
          rw [Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hluG st.nextId (by omega) (by omega))]
          exact ctx.hlrR
        have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) =
            .ok (.pointer stackPtrTy b.stackAddr) := by
          rw [Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hluG (st.nextId + 1) (by omega) (by omega))]
          exact ctx.hlrS
        have hstackG : StackRegion stG b.stackAddr :=
          stackRegion_of_lookup_eq hrel.stackReg (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))
        have helpDst : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) e.stack.val.length =
            .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * e.stack.val.length⟩) :=
          stack_elementPointer hvG hstackG hsp_lt1024
        have helpSrc : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) (e.stack.val.length - d) =
            .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - d)⟩) :=
          stack_elementPointer hvG hstackG (by omega)
        let dupVal : U256 := e.stack.val[n]'(by omega)
        have hloadSrc : Memory.load stG (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - d)⟩) =
            .ok (u256Val dupVal) := by
          have hoff := hrel.stackReg.1
          have hslot : e.stack.val.length - d = e.stack.val.length - 1 - n := by omega
          rw [hslot]
          exact (Memory.load_eq_of_lookup st stG true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - n)⟩
            (hpresPG b.stackAddr.allocation hstack_lt (Ne.symm hrel.regsStackDisj))).trans
            (by simpa [stackPtr, hoff, u256Ty, u256Val, dupVal] using hrel.stackEq n (by omega))
        obtain ⟨st1, hstoreVal, hv1, _, _, hstack1, hloadVal1, hothStack1, hlu1⟩ :=
          stack_store_ok hvG hstackG (w := dupVal) hsp_lt1024
        have hlrR_1 : Memory.load st1 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
            .ok (.pointer regsPtrTy b.regsAddr) := by
          rw [Memory.load_eq_of_lookup stG st1 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu1 st.nextId (by omega))]
          exact hlrR_G
        have hregs1 : RegsRegion st1 b.regsAddr :=
          regsRegion_of_lookup_eq hregsG (hlu1 _ hrel.regsStackDisj)
        have helpSp1 : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 1 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
          regs_elementPointer hv1 hregs1 (by decide)
        obtain ⟨st2, hstoreSp, hv2, _, _, hregs2, hloadSp2, hothReg2, hlu2⟩ :=
          regs_store_ok hv1 hregs1 (i := 1) (v := e.stack.val.length + 1) (by decide) (by omega)
        have hlrR_2 : Memory.load st2 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
            .ok (.pointer regsPtrTy b.regsAddr) := by
          rw [Memory.load_eq_of_lookup st1 st2 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu2 st.nextId (by omega))]
          exact hlrR_1
        have helpPc2 : Memory.elementPointer st2 (.pointer regsPtrTy b.regsAddr) 0 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
          regs_elementPointer hv2 hregs2 (by decide)
        have hloadPc2 : Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) =
            .ok (u64Val e.pc) := by
          have hoff := hrel.regsReg.1
          rw [hothReg2 0 (by decide),
            Memory.load_eq_of_lookup stG st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩ (hlu1 _ hrel.regsStackDisj),
            hothRegG 0 (by decide),
            Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * _⟩ (ctx.hpresP _ hregs_lt)]
          simpa [regPtr, regPc, hoff, u64Ty, u64Val] using hrel.pcEq
        obtain ⟨st3, hstorePc, hv3, _, _, hregs3, hloadPc3, hothReg3, hlu3⟩ :=
          regs_store_ok hv2 hregs2 (i := 0) (v := e.pc + 1) (by decide) (by omega)
        have hb3 : HeapBoundedBy st3.heap st.nextId st.nextAddress :=
          heapBoundedBy_of_store
            (heapBoundedBy_of_store
              (heapBoundedBy_of_store (hpresG.2 st.nextId (by omega) st.nextAddress ctx.hbP) hstoreVal)
              hstoreSp)
            hstorePc
        have hother3 : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → id ≠ b.stackAddr.allocation →
            st3.heap.lookup id = st.heap.lookup id := fun id hid hnr hns =>
          (hlu3 id hnr).trans ((hlu2 id hnr).trans ((hlu1 id hns).trans (hpresPG id hid hnr)))
        have hstack3 : StackRegion st3 b.stackAddr :=
          stackRegion_of_lookup_eq hstack1
            ((hlu3 _ (Ne.symm hrel.regsStackDisj)).trans (hlu2 _ (Ne.symm hrel.regsStackDisj)))
        have hreg_other : ∀ r, r ≠ 0 → r ≠ 1 → r ≠ 2 →
            Memory.load st3 (regPtr b r) = Memory.load st (regPtr b r) := fun r h0 h1 h2 => by
          have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
          rw [hothReg3 r h0, hothReg2 r h1,
            Memory.load_eq_of_lookup stG st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (hlu1 _ hrel.regsStackDisj),
            hothRegG r h2, Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (ctx.hpresP _ hregs_lt)]
        let newStack : Stack := ⟨dupVal :: e.stack.val, by simp [STACK_LIMIT]; omega⟩
        have hgas3 : Memory.load st3 (regPtr b regGas) = .ok (u64Val (e.gas - 3)) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
          rw [hothReg3 2 (by decide), hothReg2 2 (by decide),
            Memory.load_eq_of_lookup stG st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * 2⟩ (hlu1 _ hrel.regsStackDisj)]
          simpa [hgas, regGas] using hgasG
        have hsp3 : Memory.load st3 (regPtr b regSp) = .ok (u64Val newStack.val.length) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regSp, hoff, Nat.zero_add]
          rw [hothReg3 1 (by decide)]; simpa [newStack] using hloadSp2
        have hpc3 : Memory.load st3 (regPtr b regPc) = .ok (u64Val (e.pc + 1)) := by
          have hoff := hrel.regsReg.1; simpa [regPtr, regPc, hoff] using hloadPc3
        have hstackEq3 : ∀ i (hi : i < newStack.val.length),
            Memory.load st3 (stackPtr b (newStack.val.length - 1 - i)) = .ok (u256Val (newStack.val[i])) := by
          intro i hi
          have hoff := hrel.stackReg.1; simp only [stackPtr, hoff, Nat.zero_add]
          rw [Memory.load_eq_of_lookup st1 st3 true false u256Ty ⟨b.stackAddr.allocation, 32 * (newStack.val.length - 1 - i)⟩
            ((hlu3 _ (Ne.symm hrel.regsStackDisj)).trans (hlu2 _ (Ne.symm hrel.regsStackDisj)))]
          cases i with
          | zero =>
            have hslot : newStack.val.length - 1 - 0 = e.stack.val.length := by simp [newStack]
            rw [hslot]; simpa [newStack] using hloadVal1
          | succ j =>
            have hj : j < e.stack.val.length := by simp [newStack] at hi; omega
            have hslot : newStack.val.length - 1 - (j + 1) = e.stack.val.length - 1 - j := by simp [newStack]; omega
            rw [hslot, hothStack1 (e.stack.val.length - 1 - j) (by omega),
              Memory.load_eq_of_lookup st stG true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - j)⟩ (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))]
            simpa [stackPtr, hoff, u256Ty, u256Val, newStack] using hrel.stackEq j hj
        have hrelAfter := frameRel_of_regs_stack_update hrel hv3 hb3 hregs3 hstack3 hpc_next
          (by have := hrel.gasBound; omega) hother3 hpc3 hsp3 hgas3
          ((hreg_other 3 (by decide) (by decide) (by decide)).trans hrel.memLenEq)
          ((hreg_other 4 (by decide) (by decide) (by decide)).trans hrel.memCapEq)
          ((hreg_other 5 (by decide) (by decide) (by decide)).trans hrel.codeLenEq)
          ((hreg_other 6 (by decide) (by decide) (by decide)).trans hrel.calldataLenEq)
          ((hreg_other 7 (by decide) (by decide) (by decide)).trans hrel.returndataLenEq)
          hstackEq3
        have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
            .ok (.next { e with stack := newStack, gas := e.gas - 3, pc := e.pc + 1 }) := by
          rw [hstep_dup, hstep_dup']; simp [hgas, hsp_ge, hsp_lt1024, newStack, dupVal, Functor.map, Except.map]
        refine ⟨0, Memory.cleanupReusing st.nextId st3, by decide, ?_, ?_⟩
        · rw [stepStack_after39_eq]
          apply mc_block
          dsimp only [stepStack_blk94_body, stepStack_after39, stepStack_after13, stepStack_afterPrologue, Generated.fn_stepStack]
          apply mc_bind (prim_cmp_u_eval (op := .ge)
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 128 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
            (bool_val_hasType true)
          apply mc_block
          apply mc_branch_true (ref_local_eval (env_set_self env 95 _) (bool_val_valid true))
          apply mc_bind (prim_cmp_u_eval (op := .le)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 143 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
            (bool_val_hasType true)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 98 _) (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 96 _) (bool_val_valid true))
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 128 < 256)))
            (by omega) (by omega))
            (u8_val_hasType (by omega))
          apply mc_bind (prim_cast_nat_eval (op := .local 101)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, n])) (u8_scalar_valid hn_lt256))
            (by omega))
            (u64_val_hasType (by omega))
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid hn_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
            (by omega))
            (u64_val_hasType (by omega))
          apply mc_block
          apply mc_call hargsG hstepsG (bool_val_hasType true)
          apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 105 _) (bool_val_valid true))) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 106 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          have hlt_f : decide (e.stack.val.length < d) = false := decide_eq_false hsp_u
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hd_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 111 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          have hov_f : decide (1024 ≤ e.stack.val.length) = false := decide_eq_false hsp_ov
          apply mc_bind (prim_cmp_u_eval (op := .ge)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1024 < 2 ^ 64))) (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega))
            (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 117 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (prim_cast_nat_eval (op := .local 12)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
            (by omega))
            (u64_val_hasType hsp_lt)
          apply mc_bind (prim_load_eval
            (ref_local_eval (by simp [e103, env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G)
            (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 123 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hsp_lt)) helpDst)
            (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hd_lt64))
            (by omega) (by omega))
            (u64_val_hasType (by omega))
          apply mc_bind (prim_cast_nat_eval (op := .local 125)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid (n := e.stack.val.length - d) (by omega)))
            (by omega))
            (u64_val_hasType (by omega))
          apply mc_bind (prim_load_eval
            (ref_local_eval (by simp [e103, env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G)
            (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 127 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid (n := e.stack.val.length - d) (by omega))) helpSrc)
            (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 128 _) (ptr_val_valid _ _ _ _)) hloadSrc)
            (u256_val_hasType dupVal)
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 129 _) (u256_val_valid dupVal)) hstoreVal) unit_val_hasType
          apply mc_bind (prim_load_eval
            (ref_local_eval (by simp [e103, env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_1)
            (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 131 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) helpSp1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e103, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
            (by omega))
            (u64_val_hasType (by omega))
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 133 _) (u64_val_valid (by omega))) hstoreSp) unit_val_hasType
          apply mc_bind (prim_load_eval
            (ref_local_eval (by simp [e103, env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_2)
            (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 135 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPc2) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 136 _) (ptr_val_valid _ _ _ _)) hloadPc2)
            (u64_val_hasType hpc_lt)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
            (by omega))
            (u64_val_hasType (by omega))
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 138 _) (u64_val_valid (by omega))) hstorePc) unit_val_hasType
          exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
        · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
          exact ⟨_, hstep_ok, hrelAfter⟩
  · -- Out of gas
    have hok_f : decide (3 ≤ e.gas) = false := decide_eq_false hgas
    rw [hok_f] at hstepsG
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
      rw [hstep_dup, hstep_dup']; simp [hgas, Functor.map, Except.map]
    let after := Memory.cleanupReusing st.nextId stG
    have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]
      simpa [hgas, regGas] using hgasG
    refine ⟨4, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by decide) hgas0_after⟩
    rw [stepStack_after39_eq]
    apply mc_block
    dsimp only [stepStack_blk94_body, stepStack_after39, stepStack_after13, stepStack_afterPrologue, Generated.fn_stepStack]
    apply mc_bind (prim_cmp_u_eval (op := .ge)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 128 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
      (bool_val_hasType true)
    apply mc_block
    apply mc_branch_true (ref_local_eval (env_set_self env 95 _) (bool_val_valid true))
    apply mc_bind (prim_cmp_u_eval (op := .le)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 143 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
      (bool_val_hasType true)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 98 _) (bool_val_valid true)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 96 _) (bool_val_valid true))
    apply mc_bind (prim_sub_nat_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he0, u8Val])) (u8_scalar_valid ctx.opLt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 128 < 256)))
      (by omega) (by omega))
      (u8_val_hasType (by omega))
    apply mc_bind (prim_cast_nat_eval (op := .local 101)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, n])) (u8_scalar_valid hn_lt256))
      (by omega))
      (u64_val_hasType (by omega))
    apply mc_bind (prim_add_nat_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid hn_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
      (by omega))
      (u64_val_hasType (by omega))
    apply mc_block
    apply mc_call hargsG hstepsG (bool_val_hasType false)
    apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 105 _) (bool_val_valid false))) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 106 _) (bool_val_valid true))
    exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Branch 4: `SWAP1..SWAP16` (`144 ≤ op ≤ 159`) -/

private theorem stepStack_swap {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value} {op : Nat}
    (ctx : StackCtx st stP b e env op) (hlo : 144 ≤ op) (hhi : op ≤ 159) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_after94, env, stP, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hrel := ctx.hrel
  have hnidP := ctx.hnidP
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hsp_le1024 : e.stack.val.length ≤ 1024 := by have := e.stack.property; simpa [STACK_LIMIT] using this
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by omega
  have hpc_lt : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc_next : e.pc + 1 < 2 ^ 32 := by have := ctx.pcLt; have := hrel.codeBound; omega
  let n : Nat := op - 144
  let d : Nat := n + 2
  have hn_lt16 : n < 16 := by omega
  have hn_lt256 : n < 256 := by omega
  have hn_lt64 : n < 2 ^ 64 := by omega
  have hd_lt64 : d < 2 ^ 64 := by omega
  have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some (.swap ⟨n, hn_lt16⟩) := by
    rw [byteAt_eq_ofNat ctx.opEq]; exact ethlib_op_ofByte_swap hlo hhi
  have hstep_swap : EthLib.Execution.Evm.step .fusaka e = .next <$> swapN ⟨n, hn_lt16⟩ e :=
    ethlib_step_of_stackOnly ctx.pcLt hop_eth rfl
  have hstep_swap' := ethlib_swapN_eq ⟨n, hn_lt16⟩ e
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (ctx.hpresP _ hregs_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (ctx.hpresP _ hregs_lt)]
    simpa [regPtr, hoff, u64Ty, u64Val] using hrel.gasEq
  have hheadP : stP.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpresG, hregsG, hgasG, hothRegG, hluG⟩ :=
    call_chargeGas stP b.regsAddr e.gas 3 ctx.hvP ctx.hposP hheadP hregsP hrel.gasBound (by decide) hgasP
  have hpresPG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id :=
    fun id hid hne => (hluG id (by omega) hne).trans (ctx.hpresP id hid)
  let e145 := ((env.set 143 (u8Val n)).set 144 (u64Val n)).set 145 (u64Val d)
  have hargsG : [MemoryAir.Ref.local 1, .constant (.scalar (.int false 64 3))].mapM (fun r => r.eval e145) =
      .ok [.pointer regsPtrTy b.regsAddr, u64Val 3] := by
    rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
      ref_local_eval (by simp [e145, env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr),
      ref_const_eval (v := .scalar (.int false 64 3)) (by decide)]; rfl
  have hheadG : stG.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  by_cases hgas : 3 ≤ e.gas
  · have hok_t : decide (3 ≤ e.gas) = true := decide_eq_true hgas
    rw [hok_t] at hstepsG
    by_cases hsp_u : e.stack.val.length < d
    · -- Stack underflow
      obtain ⟨stH, hstepsH, hvH, _, _, _, hgas0H, _, _⟩ :=
        call_haltError stG b.regsAddr 5 hvG hposG hheadG hregsG (by decide)
      have hnot_ge_sp : ¬ (n + 2 ≤ e.stack.val.length) := by omega
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
        rw [hstep_swap, hstep_swap']; simp [hgas, hnot_ge_sp, Functor.map, Except.map]
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]
        exact hgas0H
      refine ⟨5, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          hstep_err (by decide) hgas0_after⟩
      dsimp only [stepStack_after94, stepStack_after39, stepStack_after13, stepStack_afterPrologue, Generated.fn_stepStack]
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 144 < 256)))
        (by omega) (by omega))
        (u8_val_hasType (by omega))
      apply mc_bind (prim_cast_nat_eval (op := .local 143)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, n])) (u8_scalar_valid hn_lt256))
        (by omega))
        (u64_val_hasType (by omega))
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid hn_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
        (by omega))
        (u64_val_hasType (by omega))
      apply mc_block
      apply mc_call hargsG hstepsG (bool_val_hasType true)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 147 _) (bool_val_valid true))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 148 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      have hlt_t : decide (e.stack.val.length < d) = true := decide_eq_true hsp_u
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e145, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e145, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hd_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 153 _) (bool_val_valid true))
      have hargsH : [MemoryAir.Ref.local 1, .constant (.scalar (.int false 8 5))].mapM (fun r => r.eval ((((e145.set 147 (.scalar (.bool true))).set 148 (.scalar (.bool false))).set 146 (.scalar .unit)).set 153 (.scalar (.bool true)))) =
          .ok [.pointer regsPtrTy b.regsAddr, u8Val 5] := by
        rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]; dsimp only [bind, Except.bind, pure, Except.pure]; rw [
          ref_local_eval (by simp [e145, env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr),
          ref_const_eval (v := .scalar (.int false 8 5)) (by decide)]; rfl
      apply mc_call hargsH hstepsH (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self _ 154 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · -- Success: swap stack[sp - 1] and stack[sp - d], pc += 1
      have hsp_ge : n + 2 ≤ e.stack.val.length := by omega
      let iTop : Nat := e.stack.val.length - 1
      let iBot : Nat := e.stack.val.length - d
      have hiTop_lt : iTop < 1024 := by omega
      have hiBot_lt : iBot < 1024 := by omega
      have htop_ne_bot : iTop ≠ iBot := by omega
      let wTop : U256 := e.stack.val[0]'(by omega)
      let wBot : U256 := e.stack.val[n + 1]'(by omega)
      have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hluG st.nextId (by omega) (by omega))]
        exact ctx.hlrR
      have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) =
          .ok (.pointer stackPtrTy b.stackAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hluG (st.nextId + 1) (by omega) (by omega))]
        exact ctx.hlrS
      have hstackG : StackRegion stG b.stackAddr :=
        stackRegion_of_lookup_eq hrel.stackReg (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))
      have helpTop : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) iTop =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * iTop⟩) :=
        stack_elementPointer hvG hstackG hiTop_lt
      have helpBot : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) iBot =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * iBot⟩) :=
        stack_elementPointer hvG hstackG hiBot_lt
      have hloadTop : Memory.load stG (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * iTop⟩) =
          .ok (u256Val wTop) := by
        have hoff := hrel.stackReg.1
        rw [Memory.load_eq_of_lookup st stG true false u256Ty ⟨b.stackAddr.allocation, 32 * iTop⟩ (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))]
        simpa [iTop, stackPtr, hoff, u256Ty, u256Val] using hrel.stackEq 0 (by omega)
      have hloadBot : Memory.load stG (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * iBot⟩) =
          .ok (u256Val wBot) := by
        have hoff := hrel.stackReg.1
        have hslot : iBot = e.stack.val.length - 1 - (n + 1) := by omega
        rw [hslot]
        exact (Memory.load_eq_of_lookup st stG true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - (n + 1))⟩
          (hpresPG b.stackAddr.allocation hstack_lt (Ne.symm hrel.regsStackDisj))).trans
          (by simpa [stackPtr, hoff, u256Ty, u256Val, wBot] using hrel.stackEq (n + 1) (by omega))
      obtain ⟨st1, hstoreTop, hv1, _, _, hstack1, hloadTop1, hothStack1, hlu1⟩ :=
        stack_store_ok hvG hstackG (w := wBot) hiTop_lt
      have hlrS_1 : Memory.load st1 (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) =
          .ok (.pointer stackPtrTy b.stackAddr) := by
        rw [Memory.load_eq_of_lookup stG st1 false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hlu1 (st.nextId + 1) (by omega))]
        exact hlrS_G
      have helpBot1 : Memory.elementPointer st1 (.pointer stackPtrTy b.stackAddr) iBot =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * iBot⟩) :=
        stack_elementPointer hv1 hstack1 hiBot_lt
      obtain ⟨st2, hstoreBot, hv2, _, _, hstack2, hloadBot2, hothStack2, hlu2⟩ :=
        stack_store_ok hv1 hstack1 (w := wTop) hiBot_lt
      have hlrR_2 : Memory.load st2 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stG st2 false false regsPtrTy ⟨st.nextId, 0⟩
          ((hlu2 st.nextId (by omega)).trans (hlu1 st.nextId (by omega)))]
        exact hlrR_G
      have hregs2 : RegsRegion st2 b.regsAddr :=
        regsRegion_of_lookup_eq hregsG ((hlu2 _ hrel.regsStackDisj).trans (hlu1 _ hrel.regsStackDisj))
      have helpPc2 : Memory.elementPointer st2 (.pointer regsPtrTy b.regsAddr) 0 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
        regs_elementPointer hv2 hregs2 (by decide)
      have hloadPc2 : Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) =
          .ok (u64Val e.pc) := by
        have hoff := hrel.regsReg.1
        rw [Memory.load_eq_of_lookup stG st2 true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩
            ((hlu2 _ hrel.regsStackDisj).trans (hlu1 _ hrel.regsStackDisj)),
          hothRegG 0 (by decide),
          Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * _⟩ (ctx.hpresP _ hregs_lt)]
        simpa [regPtr, regPc, hoff, u64Ty, u64Val] using hrel.pcEq
      obtain ⟨st3, hstorePc, hv3, _, _, hregs3, hloadPc3, hothReg3, hlu3⟩ :=
        regs_store_ok hv2 hregs2 (i := 0) (v := e.pc + 1) (by decide) (by omega)
      have hb3 : HeapBoundedBy st3.heap st.nextId st.nextAddress :=
        heapBoundedBy_of_store
          (heapBoundedBy_of_store
            (heapBoundedBy_of_store (hpresG.2 st.nextId (by omega) st.nextAddress ctx.hbP) hstoreTop)
            hstoreBot)
          hstorePc
      have hother3 : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → id ≠ b.stackAddr.allocation →
          st3.heap.lookup id = st.heap.lookup id := fun id hid hnr hns =>
        (hlu3 id hnr).trans ((hlu2 id hns).trans ((hlu1 id hns).trans (hpresPG id hid hnr)))
      have hstack3 : StackRegion st3 b.stackAddr :=
        stackRegion_of_lookup_eq hstack2 (hlu3 _ (Ne.symm hrel.regsStackDisj))
      have hreg_other : ∀ r, r ≠ 0 → r ≠ 2 →
          Memory.load st3 (regPtr b r) = Memory.load st (regPtr b r) := fun r h0 h2 => by
        have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
        rw [hothReg3 r h0,
          Memory.load_eq_of_lookup stG st2 true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ ((hlu2 _ hrel.regsStackDisj).trans (hlu1 _ hrel.regsStackDisj)),
          hothRegG r h2, Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (ctx.hpresP _ hregs_lt)]
      let newStack : Stack := ⟨wBot :: e.stack.val.tail.set n wTop, by
        have hp := e.stack.property
        cases h : e.stack.val with
        | nil => simp [h] at hsp_ge
        | cons _ tl => simp [h] at hp ⊢; exact hp⟩
      have hnewLen : newStack.val.length = e.stack.val.length := by
        cases h : e.stack.val with
        | nil => simp [h] at hsp_ge
        | cons _ tl => simp [newStack, h]
      have hgas3 : Memory.load st3 (regPtr b regGas) = .ok (u64Val (e.gas - 3)) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [hothReg3 2 (by decide),
          Memory.load_eq_of_lookup stG st2 true false u64Ty ⟨b.regsAddr.allocation, 8 * 2⟩ ((hlu2 _ hrel.regsStackDisj).trans (hlu1 _ hrel.regsStackDisj))]
        simpa [hgas, regGas] using hgasG
      have hsp3 : Memory.load st3 (regPtr b regSp) = .ok (u64Val newStack.val.length) := by
        rw [hnewLen]; exact (hreg_other 1 (by decide) (by decide)).trans hrel.spEq
      have hpc3 : Memory.load st3 (regPtr b regPc) = .ok (u64Val (e.pc + 1)) := by
        have hoff := hrel.regsReg.1; simpa [regPtr, regPc, hoff] using hloadPc3
      have hstackEq3 : ∀ i (hi : i < newStack.val.length),
          Memory.load st3 (stackPtr b (newStack.val.length - 1 - i)) = .ok (u256Val (newStack.val[i])) := by
        intro i hi
        have hoff := hrel.stackReg.1; simp only [stackPtr, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup st2 st3 true false u256Ty ⟨b.stackAddr.allocation, 32 * (newStack.val.length - 1 - i)⟩ (hlu3 _ (Ne.symm hrel.regsStackDisj)), hnewLen]
        cases i with
        | zero =>
          have hslot : e.stack.val.length - 1 - 0 = iTop := by omega
          rw [hslot, hothStack2 iTop htop_ne_bot]; simpa [newStack] using hloadTop1
        | succ j =>
          have hj_lt : j < e.stack.val.tail.length := by rw [List.length_tail]; rw [hnewLen] at hi; omega
          have hj_set : j < (e.stack.val.tail.set n wTop).length := by rw [List.length_set]; exact hj_lt
          by_cases hjn : j = n
          · have hslot : e.stack.val.length - 1 - (j + 1) = iBot := by omega
            have hval : newStack.val[j + 1]'hi = wTop := by
              have h1 : newStack.val[j + 1]'hi = (e.stack.val.tail.set n wTop)[j]'hj_set := rfl
              rw [h1, List.getElem_set]
              simp [hjn.symm]
            rw [hslot, hval]; exact hloadBot2
          · have hslot_ne_top : e.stack.val.length - 1 - (j + 1) ≠ iTop := by omega
            have hslot_ne_bot : e.stack.val.length - 1 - (j + 1) ≠ iBot := by omega
            have hval : newStack.val[j + 1]'hi = e.stack.val[j + 1]'(by rw [hnewLen] at hi; exact hi) := by
              have h1 : newStack.val[j + 1]'hi = (e.stack.val.tail.set n wTop)[j]'hj_set := rfl
              rw [h1, List.getElem_set_ne (Ne.symm hjn), List.getElem_tail]
            rw [hothStack2 (e.stack.val.length - 1 - (j + 1)) hslot_ne_bot,
              hothStack1 (e.stack.val.length - 1 - (j + 1)) hslot_ne_top, hval,
              Memory.load_eq_of_lookup st stG true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - (j + 1))⟩ (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))]
            simpa [stackPtr, hoff, u256Ty, u256Val, newStack] using hrel.stackEq (j + 1) (by rw [hnewLen] at hi; exact hi)
      have hrelAfter := frameRel_of_regs_stack_update hrel hv3 hb3 hregs3 hstack3 hpc_next
        (by have := hrel.gasBound; omega) hother3 hpc3 hsp3 hgas3
        ((hreg_other 3 (by decide) (by decide)).trans hrel.memLenEq)
        ((hreg_other 4 (by decide) (by decide)).trans hrel.memCapEq)
        ((hreg_other 5 (by decide) (by decide)).trans hrel.codeLenEq)
        ((hreg_other 6 (by decide) (by decide)).trans hrel.calldataLenEq)
        ((hreg_other 7 (by decide) (by decide)).trans hrel.returndataLenEq)
        hstackEq3
      have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
          .ok (.next { e with stack := newStack, gas := e.gas - 3, pc := e.pc + 1 }) := by
        rw [hstep_swap, hstep_swap']; simp [hgas, hsp_ge, newStack, wTop, wBot, Functor.map, Except.map]
      refine ⟨0, Memory.cleanupReusing st.nextId st3, by decide, ?_, ?_⟩
      · dsimp only [stepStack_after94, stepStack_after39, stepStack_after13, stepStack_afterPrologue, Generated.fn_stepStack]
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 144 < 256)))
          (by omega) (by omega))
          (u8_val_hasType (by omega))
        apply mc_bind (prim_cast_nat_eval (op := .local 143)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, n])) (u8_scalar_valid hn_lt256))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid hn_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_block
        apply mc_call hargsG hstepsG (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 147 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 148 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        have hlt_f : decide (e.stack.val.length < d) = false := decide_eq_false hsp_u
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e145, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e145, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hd_lt64))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 153 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e145, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by omega) (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_cast_nat_eval (op := .local 158)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid (n := e.stack.val.length - 1) (by omega)))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e145, env_set_ne, ctx.he12, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e145, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hd_lt64))
          (by omega) (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_cast_nat_eval (op := .local 160)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid (n := e.stack.val.length - d) (by omega)))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_load_eval
          (ref_local_eval (by simp [e145, env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 162 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, iTop]) (u64_val_valid (n := iTop) (by omega))) helpTop)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 163 _) (ptr_val_valid _ _ _ _)) hloadTop)
          (u256_val_hasType wTop)
        apply mc_bind (prim_load_eval
          (ref_local_eval (by simp [e145, env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 165 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, iTop]) (u64_val_valid (n := iTop) (by omega))) helpTop)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval
          (ref_local_eval (by simp [e145, env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 167 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, iBot]) (u64_val_valid (n := iBot) (by omega))) helpBot)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 168 _) (ptr_val_valid _ _ _ _)) hloadBot)
          (u256_val_hasType wBot)
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 169 _) (u256_val_valid wBot)) hstoreTop) unit_val_hasType
        apply mc_bind (prim_load_eval
          (ref_local_eval (by simp [e145, env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_1)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 171 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, iBot]) (u64_val_valid (n := iBot) (by omega))) helpBot1)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 172 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self]) (u256_val_valid wTop)) hstoreBot) unit_val_hasType
        apply mc_bind (prim_load_eval
          (ref_local_eval (by simp [e145, env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_2)
          (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 174 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPc2) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 175 _) (ptr_val_valid _ _ _ _)) hloadPc2)
          (u64_val_hasType hpc_lt)
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 177 _) (u64_val_valid (by omega))) hstorePc) unit_val_hasType
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
      · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
        exact ⟨_, hstep_ok, hrelAfter⟩
  · -- Out of gas
    have hok_f : decide (3 ≤ e.gas) = false := decide_eq_false hgas
    rw [hok_f] at hstepsG
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
      rw [hstep_swap, hstep_swap']; simp [hgas, Functor.map, Except.map]
    let after := Memory.cleanupReusing st.nextId stG
    have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]
      simpa [hgas, regGas] using hgasG
    refine ⟨4, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by decide) hgas0_after⟩
    dsimp only [stepStack_after94, stepStack_after39, stepStack_after13, stepStack_afterPrologue, Generated.fn_stepStack]
    apply mc_bind (prim_sub_nat_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 144 < 256)))
      (by omega) (by omega))
      (u8_val_hasType (by omega))
    apply mc_bind (prim_cast_nat_eval (op := .local 143)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, n])) (u8_scalar_valid hn_lt256))
      (by omega))
      (u64_val_hasType (by omega))
    apply mc_bind (prim_add_nat_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid hn_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
      (by omega))
      (u64_val_hasType (by omega))
    apply mc_block
    apply mc_call hargsG hstepsG (bool_val_hasType false)
    apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 147 _) (bool_val_valid false))) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 148 _) (bool_val_valid true))
    exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Top-level contract for `FunctionId.fn_stepStack` (id 15) -/

theorem call_stepStack (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hop_range : op = 80 ∨ (95 ≤ op ∧ op ≤ 127) ∨ (128 ≤ op ∧ op ≤ 143) ∨ (144 ≤ op ∧ op ≤ 159)) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_stepStack
          [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr,
           .pointer (bytePtrTy false) b.codeAddr] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt : op < 256 := by omega
  let args : List Value :=
    [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr,
     .pointer (bytePtrTy false) b.codeAddr]
  have hacc : Generated.fn_stepStack.accepts args st = true := by
    simp [Function.accepts, Generated.fn_stepStack, args, hrel.stateValid, u8_val_hasType hop_lt]
  obtain ⟨envP, stP, hprol, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS,
      he0, he1, he2, he3, he6, he9, he12⟩ :=
    mc_threePtr_prologue_seg (prog := Generated.functions) (retTy := u8Ty)
      (extraPtr := .pointer (bytePtrTy false) b.codeAddr) (rest := stepStack_afterPrologue)
      hrel hop_lt (ptr_val_hasType _ _ _ _)
  have hctx : StackCtx st stP b e envP op :=
    ⟨hop_eq, hop_lt, hpc, hrel, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS,
     he0, he1, he2, he3, he6, he9, he12⟩
  have hstart : Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_stepStack args st .reuse)
      (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_afterPrologue, envP, stP, []⟩⟩, [], .reuse⟩) := by
    apply mc_start (fn := Generated.fn_stepStack) rfl hacc
    rw [fn_stepStack_body_split]
    exact hprol
  let env13 := (envP.set 14 (.scalar (.bool false))).set 13 (.scalar .unit)
  let env39 := ((((env13.set 40 (.scalar (.bool true))).set 43 (.scalar (.bool false))).set 41 (.scalar (.bool false))).set 39 (.scalar .unit))
  let env94 := ((((env39.set 95 (.scalar (.bool true))).set 98 (.scalar (.bool false))).set 96 (.scalar (.bool false))).set 94 (.scalar .unit))
  have hskip13 : op ≠ 80 →
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_afterPrologue, envP, stP, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_after13, env13, stP, []⟩⟩, [], .reuse⟩) := by
    intro hne
    rw [stepStack_afterPrologue_eq]
    apply mc_block
    dsimp only [stepStack_blk13_body, stepStack_afterPrologue, Generated.fn_stepStack]
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 80 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega))
      (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self envP 14 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _
  have hskip39 : 128 ≤ op →
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_after13, env13, stP, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_after39, env39, stP, []⟩⟩, [], .reuse⟩) := by
    intro hge128
    rw [stepStack_after13_eq]
    apply mc_block
    dsimp only [stepStack_blk39_body, stepStack_after13, stepStack_afterPrologue, Generated.fn_stepStack]
    apply mc_bind (prim_cmp_u_eval (op := .ge)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env13, env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 95 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
      (bool_val_hasType true)
    apply mc_block
    apply mc_branch_true (ref_local_eval (env_set_self _ 40 _) (bool_val_valid true))
    apply mc_bind (prim_cmp_u_eval (op := .le)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env13, env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 127 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega))
      (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 43 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 41 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _
  have hskip94 : 144 ≤ op →
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_after39, env39, stP, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepStack_after94, env94, stP, []⟩⟩, [], .reuse⟩) := by
    intro hge144
    rw [stepStack_after39_eq]
    apply mc_block
    dsimp only [stepStack_blk94_body, stepStack_after39, stepStack_after13, stepStack_afterPrologue, Generated.fn_stepStack]
    apply mc_bind (prim_cmp_u_eval (op := .ge)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env39, env13, env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 128 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega))
      (bool_val_hasType true)
    apply mc_block
    apply mc_branch_true (ref_local_eval (env_set_self _ 95 _) (bool_val_valid true))
    apply mc_bind (prim_cmp_u_eval (op := .le)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env39, env13, env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 143 < 256))) (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega))
      (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 98 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 96 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _
  rcases hop_range with rfl | ⟨hlo, hhi⟩ | ⟨hlo, hhi⟩ | ⟨hlo, hhi⟩
  · obtain ⟨status, after, hlt, hsteps, hout⟩ := stepStack_pop (args := args) hctx
    exact ⟨status, after, hlt, mc_trans hstart hsteps, hout⟩
  · have hctx13 : StackCtx st stP b e env13 op :=
      ⟨hop_eq, hop_lt, hpc, hrel, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS,
       by simp [env13, env_set_ne, he0], by simp [env13, env_set_ne, he1], by simp [env13, env_set_ne, he2],
       by simp [env13, env_set_ne, he3], by simp [env13, env_set_ne, he6], by simp [env13, env_set_ne, he9],
       by simp [env13, env_set_ne, he12]⟩
    obtain ⟨status, after, hlt, hsteps, hout⟩ := stepStack_push (args := args) hctx13 hlo hhi
    exact ⟨status, after, hlt, mc_trans hstart (mc_trans (hskip13 (by omega)) hsteps), hout⟩
  · have hctx39 : StackCtx st stP b e env39 op :=
      ⟨hop_eq, hop_lt, hpc, hrel, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS,
       by simp [env39, env13, env_set_ne, he0], by simp [env39, env13, env_set_ne, he1], by simp [env39, env13, env_set_ne, he2],
       by simp [env39, env13, env_set_ne, he3], by simp [env39, env13, env_set_ne, he6], by simp [env39, env13, env_set_ne, he9],
       by simp [env39, env13, env_set_ne, he12]⟩
    obtain ⟨status, after, hlt, hsteps, hout⟩ := stepStack_dup (args := args) hctx39 hlo hhi
    exact ⟨status, after, hlt, mc_trans hstart (mc_trans (hskip13 (by omega)) (mc_trans (hskip39 hlo) hsteps)), hout⟩
  · have hctx94 : StackCtx st stP b e env94 op :=
      ⟨hop_eq, hop_lt, hpc, hrel, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS,
       by simp [env94, env39, env13, env_set_ne, he0], by simp [env94, env39, env13, env_set_ne, he1], by simp [env94, env39, env13, env_set_ne, he2],
       by simp [env94, env39, env13, env_set_ne, he3], by simp [env94, env39, env13, env_set_ne, he6], by simp [env94, env39, env13, env_set_ne, he9],
       by simp [env94, env39, env13, env_set_ne, he12]⟩
    obtain ⟨status, after, hlt, hsteps, hout⟩ := stepStack_swap (args := args) hctx94 hlo hhi
    exact ⟨status, after, hlt,
      mc_trans hstart (mc_trans (hskip13 (by omega)) (mc_trans (hskip39 (by omega)) (mc_trans (hskip94 hlo) hsteps))),
      hout⟩

end GuillotineEthLib.StepStack
