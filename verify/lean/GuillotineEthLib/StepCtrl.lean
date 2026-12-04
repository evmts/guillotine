/-
  GuillotineEthLib.StepCtrl

  Verified `MemoryCallMachine.Steps` contract (under `ResourcePolicy.reuse`)
  for `FunctionId.fn_stepControlFlow` (id 16) in `GuillotineZean.EvmStep.Generated.functions`:
    - `0x56` (`JUMP`)
    - `0x57` (`JUMPI`)
    - `0x58` (`PC`)
    - `0x59` (`MSIZE`)
    - `0x5a` (`GAS`)
    - `0x5b` (`JUMPDEST`)
-/
import GuillotineEthLib.StepStack

namespace GuillotineEthLib.StepCtrl

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryCallMachine
open Compiler.ZigAir.Memory.ByteArray
open GuillotineZean.EvmStep
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepArithCmp
open GuillotineEthLib.StepStackCtrl
open GuillotineEthLib.StepStack
open EthLib.Base (U256 byteAt)
open EthLib.Execution.Evm

set_option maxHeartbeats 3200000
set_option maxRecDepth 4000

/-! ## Pure EthLib characterizations for JUMP / JUMPI / JUMPDEST / readFrame -/

private theorem byteAt_eq_ofNat {e : Evm .fusaka Nat} {op : Nat}
    (h : (byteAt e.code e.pc).toNat = op) : byteAt e.code e.pc = UInt8.ofNat op := by
  apply UInt8.toNat_inj.mp
  have hlt : op < 256 := by rw [← h]; exact (byteAt e.code e.pc).toNat_lt
  simp [h, Nat.mod_eq_of_lt hlt]

private theorem ethlib_jumpStep_lt1 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 1) :
    jumpStep e = .error .stackUnderflow := by
  unfold jumpStep popWord
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ _ => simp at hsp

private theorem ethlib_jumpStep_ge1 (e : Evm .fusaka Nat) (hsp : 1 ≤ e.stack.val.length) :
    let dest := e.stack.val[0]'(by omega)
    let newStack : Stack := ⟨e.stack.val.tail, by
      have hp := e.stack.property
      cases h : e.stack.val with
      | nil => simp [h] at hsp
      | cons _ tl => simp [h] at hp ⊢; omega⟩
    jumpStep e =
      if 8 ≤ e.gas then
        if isValidJumpDest e.validJumpDestinations dest.toNat then
          .ok { e with stack := newStack, gas := e.gas - 8, pc := dest.toNat }
        else .error (.invalidJumpDest dest.toNat)
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons dest rest =>
    dsimp only
    unfold jumpStep popWord
    have hc : GasCosts.OPCODE_JUMP = 8 := rfl
    have hpop : Stack.pop ⟨dest :: rest, hlen⟩ = .ok (dest, ⟨rest, Nat.le_of_succ_le hlen⟩) := rfl
    simp only [hpop, hc, bind, Except.bind, pure, Except.pure, ethlib_chargeGas_nat]
    by_cases hgas : 8 ≤ gas
    · simp only [hgas, ↓reduceIte]
      by_cases hjd : isValidJumpDest jd dest.toNat <;> simp [hjd, throw, throwThe, MonadExceptOf.throw]
    · simp [hgas]

private theorem ethlib_jumpiStep_lt2 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 2) :
    jumpiStep e = .error .stackUnderflow := by
  unfold jumpiStep popWord
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ r1 =>
    cases r1 with
    | nil => rfl
    | cons _ _ => simp at hsp; omega

private theorem ethlib_jumpiStep_ge2 (e : Evm .fusaka Nat) (hsp : 2 ≤ e.stack.val.length) :
    let dest := e.stack.val[0]'(by omega)
    let cond := e.stack.val[1]'(by omega)
    let newStack : Stack := ⟨e.stack.val.drop 2, by
      have hp := e.stack.property
      simp only [List.length_drop]; omega⟩
    jumpiStep e =
      if 10 ≤ e.gas then
        if cond = 0 then
          .ok { e with stack := newStack, gas := e.gas - 10, pc := e.pc + 1 }
        else if isValidJumpDest e.validJumpDestinations dest.toNat then
          .ok { e with stack := newStack, gas := e.gas - 10, pc := dest.toNat }
        else .error (.invalidJumpDest dest.toNat)
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons dest r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons cond rest =>
      dsimp only
      unfold jumpiStep popWord EthLib.Execution.Evm.advance
      have hc : GasCosts.OPCODE_JUMPI = 10 := rfl
      simp only [Stack.pop, hc, bind, Except.bind, pure, Except.pure, ethlib_chargeGas_nat]
      by_cases hgas : 10 ≤ gas
      · simp only [hgas, ↓reduceIte]
        have h0eq : (0 : U256) = 0#256 := rfl
        by_cases hc0 : cond = 0#256
        · simp [h0eq, hc0, List.drop]
        · simp only [h0eq, hc0, ↓reduceIte]
          by_cases hjd : isValidJumpDest jd dest.toNat <;> simp [hc0, hjd, throw, throwThe, MonadExceptOf.throw, List.drop]
      · simp [hgas]

private theorem ethlib_jumpdestStep_eq (e : Evm .fusaka Nat) :
    jumpdestStep e =
      if 1 ≤ e.gas then .ok { e with gas := e.gas - 1, pc := e.pc + 1 }
      else .error .outOfGas := by
  unfold jumpdestStep EthLib.Execution.Evm.advance
  have hc : GasCosts.OPCODE_JUMPDEST = 1 := rfl
  simp only [hc, ethlib_chargeGas_nat]
  by_cases hgas : 1 ≤ e.gas <;> simp [hgas, bind, Except.bind, pure, Except.pure]

theorem ethlib_readFrame_eq (cost : Nat) (f : Evm .fusaka Nat → U256) (e : Evm .fusaka Nat) :
    readFrame cost f e =
      if cost ≤ e.gas then
        if hsp : e.stack.val.length < 1024 then
          let e' := { e with gas := e.gas - cost }
          .ok { e' with stack := ⟨f e' :: e.stack.val, by simp [STACK_LIMIT]; omega⟩, pc := e.pc + 1 }
        else .error .stackOverflow
      else .error .outOfGas := by
  unfold readFrame pushWord EthLib.Execution.Evm.advance
  simp only [ethlib_chargeGas_nat]
  by_cases hgas : cost ≤ e.gas
  · simp only [hgas, ↓reduceIte, bind, Except.bind, Stack.push]
    by_cases hsp : e.stack.val.length < 1024
    · have hne : e.stack.val.length ≠ STACK_LIMIT := by unfold STACK_LIMIT; omega
      simp [hsp, hne, pure, Except.pure]
    · have heq : e.stack.val.length = STACK_LIMIT := by
        have hp := e.stack.property; unfold STACK_LIMIT at hp ⊢; omega
      rw [dite_eq_right hsp, dite_eq_left heq]
  · simp only [hgas, ↓reduceIte, bind, Except.bind]

/-! ## `fn_stepControlFlow` AIR code slices & 4-pointer prologue -/

private def stepCtrl_afterPrologue : Code :=
  match Generated.fn_stepControlFlow.body with
  | .bind _ _ _ (.bind _ _ _ (.bind _ _ _ (.bind _ _ _
    (.bind _ _ _ (.bind _ _ _ (.bind _ _ _ (.bind _ _ _
    (.bind _ _ _ (.bind _ _ _ (.bind _ _ _ (.bind _ _ _
    (.bind _ _ _ (.bind _ _ _ (.bind _ _ _ (.bind _ _ _ rest))))))))))))))) => rest
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepCtrl_blk16_body : Code :=
  match stepCtrl_afterPrologue with
  | .block 16 _ body _ => body
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepCtrl_after16 : Code :=
  match stepCtrl_afterPrologue with
  | .block 16 _ _ k => k
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepCtrl_blk65_body : Code :=
  match stepCtrl_after16 with
  | .block 65 _ body _ => body
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepCtrl_after65 : Code :=
  match stepCtrl_after16 with
  | .block 65 _ _ k => k
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepCtrl_blk129_body : Code :=
  match stepCtrl_after65 with
  | .block 129 _ body _ => body
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepCtrl_after129 : Code :=
  match stepCtrl_after65 with
  | .block 129 _ _ k => k
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private theorem fn_stepCtrl_body_split :
    Generated.fn_stepControlFlow.body =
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
      .bind 10 (.pointer true false (bytePtrTy false)) (.memory (.alloc (bytePtrTy false))) (
      .bind 11 (.scalar .unit) (.memory (.store (.local 10) (.local 3))) (
      .bind 12 (.pointer false false (bytePtrTy false)) (.memory (.pointerCast (.pointer false false (bytePtrTy false)) (.local 10))) (
      .bind 13 regsPtrTy (.memory (.load (.local 6))) (
      .bind 14 (.pointer true false u64Ty) (.memory (.elementPointer (.local 13) (.constant (.scalar (.int false 64 1))))) (
      .bind 15 u64Ty (.memory (.load (.local 14)))
      stepCtrl_afterPrologue))))))))))))))) := rfl

private theorem stepCtrl_afterPrologue_eq :
    stepCtrl_afterPrologue = .block 16 (.scalar .unit) stepCtrl_blk16_body stepCtrl_after16 := rfl

private theorem stepCtrl_after16_eq :
    stepCtrl_after16 = .block 65 (.scalar .unit) stepCtrl_blk65_body stepCtrl_after65 := rfl

private theorem stepCtrl_after65_eq :
    stepCtrl_after65 = .block 129 (.scalar .unit) stepCtrl_blk129_body stepCtrl_after129 := rfl

private structure CtrlCtx (st stP : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (env : MemoryAir.Env) (op : Nat) : Prop where
  opEq : (byteAt e.code e.pc).toNat = op
  opLt : op < 256
  pcLt : e.pc < e.code.size
  hrel : FrameRel st b e 3072
  hvP : stP.valid = true
  hposP : 0 < stP.nextAddress
  hnaP : stP.nextAddress ≤ st.nextAddress + 48
  hnidP : stP.nextId = st.nextId + 3
  hbP : HeapBoundedBy stP.heap st.nextId st.nextAddress
  hpresP : ∀ id < st.nextId, stP.heap.lookup id = st.heap.lookup id
  hlrR : Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr)
  hlrS : Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr)
  hlrJ : Memory.load stP (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩) = .ok (.pointer (bytePtrTy false) b.validJdAddr)
  he0 : env 0 = some (u8Val op)
  he1 : env 1 = some (.pointer regsPtrTy b.regsAddr)
  he6 : env 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
  he9 : env 9 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩)
  he12 : env 12 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩)
  he15 : env 15 = some (u64Val e.stack.val.length)

private theorem mc_ctrl_prologue {st : State} {b : FrameBuffers} {e : Evm .fusaka Nat} {op : Nat}
    (hrel : FrameRel st b e 3072) (hop_lt : op < 256) :
    let args : List Value :=
      [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr,
       .pointer (bytePtrTy false) b.validJdAddr]
    ∃ env15 stP,
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_stepControlFlow args st .reuse)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_afterPrologue, env15, stP, []⟩⟩, [], .reuse⟩) ∧
      stP.valid = true ∧ 0 < stP.nextAddress ∧ stP.nextAddress ≤ st.nextAddress + 48 ∧
      stP.nextId = st.nextId + 3 ∧
      HeapBoundedBy stP.heap st.nextId st.nextAddress ∧
      (∀ id < st.nextId, stP.heap.lookup id = st.heap.lookup id) ∧
      Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) ∧
      Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) ∧
      Memory.load stP (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩) = .ok (.pointer (bytePtrTy false) b.validJdAddr) ∧
      env15 0 = some (u8Val op) ∧ env15 1 = some (.pointer regsPtrTy b.regsAddr) ∧
      env15 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
      env15 9 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
      env15 12 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩) ∧
      env15 15 = some (u64Val e.stack.val.length) := by
  intro args
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hacc : Generated.fn_stepControlFlow.accepts args st = true := by
    simp [Function.accepts, Generated.fn_stepControlFlow, args, hrel.stateValid, u8_val_hasType hop_lt]
  obtain ⟨st1, halloc1, hv1, hnid1, hna1, hpos1, hlu1, hcell1, _⟩ :=
    alloc_word8_ok st regsPtrTy (by decide) hrel.stateValid hrel.addrPos (by have := hrel.addrHeadroom; omega)
  obtain ⟨st2, hstore1, hv2, hnid2, hna2, _, hload1, hoth1, hcell1', _⟩ :=
    store_word8_root_ok st1 st.nextId regsPtrTy (.pointer regsPtrTy b.regsAddr) (by decide) hv1
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) (by decide) hcell1
  have hcast1 := pointerCast_root_const (ty := regsPtrTy) (by decide) hv2 (by obtain ⟨c, hc, ht, _⟩ := hcell1'; exact ⟨c, hc, ht⟩)
  obtain ⟨st3, halloc2, hv3, hnid3, hna3, hpos3, hlu3, hcell2, _⟩ :=
    alloc_word8_ok st2 stackPtrTy (by decide) hv2 (by omega) (by have := hrel.addrHeadroom; omega)
  rw [hnid2, hnid1] at halloc2 hnid3 hlu3 hcell2
  obtain ⟨st4, hstore2, hv4, hnid4, hna4, _, hload2, hoth2, hcell2', _⟩ :=
    store_word8_root_ok st3 (st.nextId + 1) stackPtrTy (.pointer stackPtrTy b.stackAddr) (by decide) hv3
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) (by decide) hcell2
  have hcast2 := pointerCast_root_const (ty := stackPtrTy) (by decide) hv4 (by obtain ⟨c, hc, ht, _⟩ := hcell2'; exact ⟨c, hc, ht⟩)
  obtain ⟨st5, halloc3, hv5, hnid5, hna5, hpos5, hlu5, hcell3, _⟩ :=
    alloc_word8_ok st4 (bytePtrTy false) (by decide) hv4 (by omega) (by have := hrel.addrHeadroom; omega)
  rw [hnid4, hnid3] at halloc3 hnid5 hlu5 hcell3
  obtain ⟨stP, hstore3, hvP, hnidP, hnaP, _, hload3, hoth3, hcell3', _⟩ :=
    store_word8_root_ok st5 (st.nextId + 2) (bytePtrTy false) (.pointer (bytePtrTy false) b.validJdAddr) (by decide) hv5
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) (by decide) hcell3
  have hcast3 := pointerCast_root_const (ty := bytePtrTy false) (by decide) hvP (by obtain ⟨c, hc, ht, _⟩ := hcell3'; exact ⟨c, hc, ht⟩)
  have hpresP : ∀ id < st.nextId, stP.heap.lookup id = st.heap.lookup id := fun id hid => by
    rw [hoth3 id (by omega), hlu5 id (by omega), hoth2 id (by omega), hlu3 id (by omega), hoth1 id (by omega), hlu1 id (by omega)]
  have hbP : HeapBoundedBy stP.heap st.nextId st.nextAddress :=
    heapBoundedBy_of_store
      (heapBoundedBy_of_alloc
        (heapBoundedBy_of_store
          (heapBoundedBy_of_alloc
            (heapBoundedBy_of_store
              (heapBoundedBy_of_alloc (heapBoundedBy_of_valid st hrel.stateValid) (by omega) halloc1)
              hstore1)
            (by omega) halloc2)
          hstore2)
        (by omega) halloc3)
      hstore3
  have hlrR : Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
    (Memory.load_eq_of_lookup st2 stP false false regsPtrTy ⟨st.nextId, 0⟩
      (by rw [hoth3 st.nextId (by omega), hlu5 st.nextId (by omega), hoth2 st.nextId (by omega), hlu3 st.nextId (by omega)])).trans hload1
  have hlrS : Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) :=
    (Memory.load_eq_of_lookup st4 stP false false stackPtrTy ⟨st.nextId + 1, 0⟩
      (by rw [hoth3 (st.nextId + 1) (by omega), hlu5 (st.nextId + 1) (by omega)])).trans hload2
  have hlrJ : Memory.load stP (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩) =
      .ok (.pointer (bytePtrTy false) b.validJdAddr) := hload3
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpresP _ hregs_lt)
  have helpSp : Memory.elementPointer stP (.pointer regsPtrTy b.regsAddr) 1 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
    regs_elementPointer hvP hregsP (by decide)
  have hloadSp : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) =
      .ok (u64Val e.stack.val.length) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 1⟩ (hpresP _ hregs_lt)]
    simpa [regPtr, regSp, hoff, u64Ty, u64Val] using hrel.spEq
  let e0 : MemoryAir.Env := Control.Env.set (fun _ => none) 0 (u8Val op)
  let e1 := e0.set 1 (.pointer regsPtrTy b.regsAddr)
  let e2 := e1.set 2 (.pointer stackPtrTy b.stackAddr)
  let e3 := e2.set 3 (.pointer (bytePtrTy false) b.validJdAddr)
  let e4 := e3.set 4 (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩)
  let e5 := e4.set 5 (.scalar .unit)
  let e6 := e5.set 6 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
  let e7 := e6.set 7 (.pointer (.pointer true false stackPtrTy) ⟨st.nextId + 1, 0⟩)
  let e8 := e7.set 8 (.scalar .unit)
  let e9 := e8.set 9 (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩)
  let e10 := e9.set 10 (.pointer (.pointer true false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩)
  let e11 := e10.set 11 (.scalar .unit)
  let e12 := e11.set 12 (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩)
  let e13 := e12.set 13 (.pointer regsPtrTy b.regsAddr)
  let e14 := e13.set 14 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)
  let e15 := e14.set 15 (u64Val e.stack.val.length)
  refine ⟨e15, stP, ?_, hvP, by omega, by omega, by omega, hbP, hpresP, hlrR, hlrS, hlrJ,
    by simp [e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, e0, env_set_ne, env_set_self],
    by simp [e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, env_set_self],
    by simp [e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, env_set_ne, env_set_self],
    by simp [e15, e14, e13, e12, e11, e10, e9, env_set_ne, env_set_self],
    by simp [e15, e14, e13, e12, env_set_ne, env_set_self],
    env_set_self e14 15 _⟩
  apply mc_start (fn := Generated.fn_stepControlFlow) rfl hacc
  rw [fn_stepCtrl_body_split]
  apply mc_bind (prim_arg_eval (v := u8Val op) (by simp [args])) (u8_val_hasType hop_lt)
  apply mc_bind (prim_arg_eval (v := .pointer regsPtrTy b.regsAddr) (by simp [args])) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (v := .pointer stackPtrTy b.stackAddr) (by simp [args])) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (v := .pointer (bytePtrTy false) b.validJdAddr) (by simp [args])) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e3 4 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [e3, e2, e1, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore1) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [e5, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval halloc2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e6 7 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [e6, e5, e4, e3, e2, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore2) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [e8, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval halloc3) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e9 10 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [e9, e8, e7, e6, e5, e4, e3, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore3) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [e11, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast3) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (by simp [e12, e11, e10, e9, e8, e7, e6, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlrR) (ptr_val_hasType _ _ _ _)
  apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self e12 13 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) helpSp) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self e13 14 _) (ptr_val_valid _ _ _ _)) hloadSp) (u64_val_hasType hsp_lt)
  exact Steps.refl _

/-! ## Shared JUMPDEST validation block helper for `JUMP` (block 39) & `JUMPI` (block 103) -/

private theorem u256_scalar_valid_of_lt64 {x : Nat} (hx : x < 2 ^ 64) :
    (Scalar.Value.int false 256 x).valid = true := by
  have hlt : x < 2 ^ 256 := by
    have : 2 ^ 64 ≤ 2 ^ 256 := Nat.pow_le_pow_right (by decide) (by decide); omega
  have h := u256_scalar_valid (BitVec.ofNat 256 x)
  rwa [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt] at h

private theorem u256_val_hasType_of_lt64 {x : Nat} (hx : x < 2 ^ 64) :
    (Value.scalar (.int false 256 x)).hasType u256Ty = true :=
  mem_scalar_hasType (by simp [Scalar.Value.hasType, Scalar.Value.type, u256_scalar_valid_of_lt64 hx])

private theorem u256_cast_from_u64_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {x : Nat}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 64 x)) (hx : x < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 256) ref)).eval args env st =
      (.ok (.scalar (.int false 256 (x : Nat))), st) :=
  prim_cast_nat_eval hr (by have : 2 ^ 64 ≤ 2 ^ 256 := Nat.pow_le_pow_right (by decide) (by decide); omega)

private theorem u256_cast_from_u64_bv_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {x : Nat} {w : U256}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 64 x))
    (hx : x < 2 ^ 64) (hw : w.toNat = x) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 256) ref)).eval args env st =
      (.ok (u256Val w), st) := by
  unfold u256Val; rw [hw]; exact u256_cast_from_u64_eval hr hx

private theorem u64_cast_from_u256_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {w : U256}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 w.toNat)) (hw : w.toNat < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) ref)).eval args env st =
      (.ok (.scalar (.int false 64 (w.toNat : Nat))), st) :=
  prim_cast_nat_eval hr hw

/-! ## Branch 1: `JUMP` (`op = 0x56 = 86`) -/

private theorem stepCtrl_jump {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value}
    (ctx : CtrlCtx st stP b e env 86) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_afterPrologue, env, stP, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hrel := ctx.hrel
  have hnidP := ctx.hnidP
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hjd_lt : b.validJdAddr.allocation < st.nextId := byteRegion_alloc_lt hrel.stateValid hrel.jdReg
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hcode_lt64 : e.code.size < 2 ^ 64 := by have := hrel.codeBound; omega
  have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some .jump := by
    rw [byteAt_eq_ofNat ctx.opEq]; decide
  have hstep_jump : EthLib.Execution.Evm.step .fusaka e = .next <$> jumpStep e :=
    ethlib_step_of_controlFlow ctx.pcLt hop_eth rfl rfl
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (ctx.hpresP _ hregs_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (ctx.hpresP _ hregs_lt)]
    simpa [regPtr, hoff, u64Ty, u64Val] using hrel.gasEq
  have hheadP : stP.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  by_cases hsp : e.stack.val.length < 1
  · -- Stack underflow
    obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
      call_haltError stP b.regsAddr 5 ctx.hvP ctx.hposP hheadP hregsP (by decide)
    let after := Memory.cleanupReusing st.nextId stH
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
      rw [hstep_jump, ethlib_jumpStep_lt1 e hsp]; rfl
    have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
        (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
    refine ⟨5, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by decide) hgas0_after⟩
    rw [stepCtrl_afterPrologue_eq]
    apply mc_block
    dsimp only [stepCtrl_blk16_body, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 86 < 256))) rfl) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self env 17 _) (bool_val_valid true))
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 19 _) (bool_val_valid true))
    apply mc_call (mapM_eval2
      (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
      (ref_const_eval (v := .scalar (.int false 8 5)) (by decide))) hstepsH (u8_val_hasType (by decide))
    exact mc_ret_top (ref_local_eval (env_set_self _ 20 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
  · have hsp_ge : 1 ≤ e.stack.val.length := by omega
    obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpresG, hregsG, hgasG, hothRegG, hluG⟩ :=
      call_chargeGas stP b.regsAddr e.gas 8 ctx.hvP ctx.hposP hheadP hregsP hrel.gasBound (by omega) hgasP
    have hpresPG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id :=
      fun id hid hne => (hluG id (by omega) hne).trans (ctx.hpresP id hid)
    have hstep_jump' := ethlib_jumpStep_ge1 e hsp_ge
    by_cases hgas : 8 ≤ e.gas
    · have hok_t : decide (8 ≤ e.gas) = true := decide_eq_true hgas
      rw [hok_t] at hstepsG
      let dest : U256 := e.stack.val[0]'(by omega)
      have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hluG st.nextId (by omega) (by omega))]; exact ctx.hlrR
      have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hluG (st.nextId + 1) (by omega) (by omega))]; exact ctx.hlrS
      have hlrJ_G : Memory.load stG (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩) = .ok (.pointer (bytePtrTy false) b.validJdAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false (bytePtrTy false) ⟨st.nextId + 2, 0⟩ (hluG (st.nextId + 2) (by omega) (by omega))]; exact ctx.hlrJ
      have hstackG : StackRegion stG b.stackAddr :=
        stackRegion_of_lookup_eq hrel.stackReg (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))
      have helpDest : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) (e.stack.val.length - 1) =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1)⟩) :=
        stack_elementPointer hvG hstackG (by have := e.stack.property; unfold STACK_LIMIT at this; omega)
      have hloadDest : Memory.load stG (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1)⟩) =
          .ok (u256Val dest) := by
        have hoff := hrel.stackReg.1
        exact (Memory.load_eq_of_lookup st stG true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1)⟩
          (hpresPG b.stackAddr.allocation hstack_lt (Ne.symm hrel.regsStackDisj))).trans
          (by simpa [stackPtr, hoff, u256Ty, u256Val, dest] using hrel.stackEq 0 (by omega))
      have helpSpG : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 1 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
        regs_elementPointer hvG hregsG (by decide)
      obtain ⟨st1, hstoreSp, hv1, _, _, hregs1, hloadSp1, hoth1, hlu1⟩ :=
        regs_store_ok hvG hregsG (i := 1) (v := e.stack.val.length - 1) (by decide) (by omega)
      have hlrR_1 : Memory.load st1 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stG st1 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu1 st.nextId (by omega))]; exact hlrR_G
      have hlrJ_1 : Memory.load st1 (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩) = .ok (.pointer (bytePtrTy false) b.validJdAddr) := by
        rw [Memory.load_eq_of_lookup stG st1 false false (bytePtrTy false) ⟨st.nextId + 2, 0⟩ (hlu1 (st.nextId + 2) (by omega))]; exact hlrJ_G
      have helpCL1 : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 5 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 5⟩) :=
        regs_elementPointer hv1 hregs1 (by decide)
      have hloadCL1 : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 5⟩) =
          .ok (u64Val e.code.size) := by
        have hoff := hrel.regsReg.1
        rw [hoth1 5 (by decide), hothRegG 5 (by decide),
          Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 5⟩ (ctx.hpresP _ hregs_lt)]
        simpa [regPtr, regCodeLen, hoff, u64Ty, u64Val] using hrel.codeLenEq
      have hhead1 : st1.nextAddress + 32 < Memory.addressLimit := by
        have := hrel.addrHeadroom; have := ctx.hnaP; omega
      have hpos1 : 0 < st1.nextAddress := by omega
      -- Common prefix up to block 39 (code_len comparison)
      by_cases hvalid_jd : isValidJumpDest e.validJumpDestinations dest.toNat = true
      · -- Valid jump destination! First show dest.toNat < e.code.size
        have hdest_lt_code : dest.toNat < e.code.size := by
          by_cases hlt : dest.toNat < e.code.size
          · exact hlt
          · exfalso
            have hf := isValidJumpDest_ge_code_size e.code dest.toNat (by omega)
            rw [hrel.jdConsistent, hf] at hvalid_jd; cases hvalid_jd
        have hdest_lt32 : dest.toNat < 2 ^ 32 := by have := hrel.codeBound; omega
        have hdest_lt64 : dest.toNat < 2 ^ 64 := by omega
        have hjdReg1 : ByteArray.Region st1 ⟨b.validJdAddr, e.code.size⟩ false :=
          byteRegion_of_lookup_eq hrel.jdReg
            ((hlu1 _ (Ne.symm hrel.regsReadonlyDisj.2.1)).trans (hpresPG _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1)))
        have helpJd1 : Memory.elementPointer st1 (.pointer (bytePtrTy false) b.validJdAddr) dest.toNat =
            .ok (.pointer (.pointer false false u8Ty) ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩) :=
          region_elementPointer hv1 hjdReg1 hdest_lt_code
        have hloadJd1 : Memory.load st1 (.pointer (.pointer false false u8Ty) ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩) =
            .ok (u8Val 1) := by
          rw [Memory.load_eq_of_lookup st st1 false false u8Ty ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩
            ((hlu1 _ (Ne.symm hrel.regsReadonlyDisj.2.1)).trans (hpresPG _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1)))]
          simpa [jdBytePtr, hvalid_jd, u8Val] using hrel.jdEq dest.toNat hdest_lt_code
        have helpPc1 : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 0 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
          regs_elementPointer hv1 hregs1 (by decide)
        obtain ⟨st2, hstorePc, hv2, _, _, hregs2, hloadPc2, hoth2, hlu2⟩ :=
          regs_store_ok hv1 hregs1 (i := 0) (v := dest.toNat) (by decide) hdest_lt64
        have hb2 : HeapBoundedBy st2.heap st.nextId st.nextAddress :=
          heapBoundedBy_of_store (heapBoundedBy_of_store (hpresG.2 st.nextId (by omega) st.nextAddress ctx.hbP) hstoreSp) hstorePc
        have hother2 : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → id ≠ b.stackAddr.allocation →
            st2.heap.lookup id = st.heap.lookup id := fun id hid hnr _ =>
          (hlu2 id hnr).trans ((hlu1 id hnr).trans (hpresPG id hid hnr))
        have hstack2 : StackRegion st2 b.stackAddr :=
          stackRegion_of_lookup_eq hstackG ((hlu2 _ (Ne.symm hrel.regsStackDisj)).trans (hlu1 _ (Ne.symm hrel.regsStackDisj)))
        have hreg_other : ∀ r, r ≠ 0 → r ≠ 1 → r ≠ 2 →
            Memory.load st2 (regPtr b r) = Memory.load st (regPtr b r) := fun r h0 h1 h2 => by
          have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
          rw [hoth2 r h0, hoth1 r h1, hothRegG r h2,
            Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (ctx.hpresP _ hregs_lt)]
        let newStack : Stack := ⟨e.stack.val.tail, by
          have hp := e.stack.property
          cases h : e.stack.val with
          | nil => simp [h] at hsp_ge
          | cons _ tl => simp [h] at hp ⊢; omega⟩
        have hnewLen : newStack.val.length = e.stack.val.length - 1 := by simp [newStack, List.length_tail]
        have hgas2 : Memory.load st2 (regPtr b regGas) = .ok (u64Val (e.gas - 8)) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
          rw [hoth2 2 (by decide), hoth1 2 (by decide)]; simpa [hgas, regGas] using hgasG
        have hsp2 : Memory.load st2 (regPtr b regSp) = .ok (u64Val newStack.val.length) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regSp, hoff, Nat.zero_add]
          rw [hoth2 1 (by decide), hnewLen]; exact hloadSp1
        have hpc2 : Memory.load st2 (regPtr b regPc) = .ok (u64Val dest.toNat) := by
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
          have hval : newStack.val[i] = e.stack.val[i + 1]'hi' := by simp [newStack, List.getElem_tail]
          rw [hidx, hval]; simpa [stackPtr, hoff, u256Ty, u256Val] using hrel.stackEq (i + 1) hi'
        have hrelAfter := frameRel_of_regs_stack_update hrel hv2 hb2 hregs2 hstack2 hdest_lt32
          (by have := hrel.gasBound; omega) hother2 hpc2 hsp2 hgas2
          ((hreg_other 3 (by decide) (by decide) (by decide)).trans hrel.memLenEq)
          ((hreg_other 4 (by decide) (by decide) (by decide)).trans hrel.memCapEq)
          ((hreg_other 5 (by decide) (by decide) (by decide)).trans hrel.codeLenEq)
          ((hreg_other 6 (by decide) (by decide) (by decide)).trans hrel.calldataLenEq)
          ((hreg_other 7 (by decide) (by decide) (by decide)).trans hrel.returndataLenEq)
          hstackEq2
        have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
            .ok (.next { e with stack := newStack, gas := e.gas - 8, pc := dest.toNat }) := by
          rw [hstep_jump, hstep_jump']; simp [hgas, hvalid_jd, newStack, dest, Functor.map, Except.map]
        refine ⟨0, Memory.cleanupReusing st.nextId st2, by decide, ?_, ?_⟩
        · rw [stepCtrl_afterPrologue_eq]
          apply mc_block
          dsimp only [stepCtrl_blk16_body, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 86 < 256))) rfl) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self env 17 _) (bool_val_valid true))
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 19 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          apply mc_call (mapM_eval2
            (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
            (ref_const_eval (v := .scalar (.int false 64 8)) (by decide))) hstepsG (bool_val_hasType true)
          apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 25 _) (bool_val_valid true))) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 26 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) (by omega))
            (u64_val_hasType (by omega))
          apply mc_bind (prim_cast_nat_eval (op := .local 30)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid (n := e.stack.val.length - 1) (by omega)))
            (by omega)) (u64_val_hasType (by omega))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 32 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid (n := e.stack.val.length - 1) (by omega))) helpDest) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 33 _) (ptr_val_valid _ _ _ _)) hloadDest) (u256_val_hasType dest)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_G) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 35 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) helpSpG) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) (by omega))
            (u64_val_hasType (by omega))
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 37 _) (u64_val_valid (by omega))) hstoreSp) unit_val_hasType
          apply mc_block
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 40 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 5 < 2 ^ 64))) helpCL1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 41 _) (ptr_val_valid _ _ _ _)) hloadCL1) (u64_val_hasType hcode_lt64)
          apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hcode_lt64)) hcode_lt64)
            (u256_val_hasType_of_lt64 hcode_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .ge)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid dest))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcode_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_block
          apply mc_branch_false (ref_local_eval (env_set_self _ 44 _) (bool_val_valid false))
          apply mc_bind (u64_cast_from_u256_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid dest)) hdest_lt64)
            (u64_val_hasType hdest_lt64)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he12]) (ptr_val_valid _ _ _ _)) hlrJ_1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 48 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hdest_lt64)) helpJd1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 49 _) (ptr_val_valid _ _ _ _)) hloadJd1) (u8_val_hasType (by decide))
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 1 < 256)))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) rfl) (bool_val_hasType false)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 51 _) (bool_val_valid false)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 45 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 58 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPc1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (u64_cast_from_u256_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid dest)) hdest_lt64)
            (u64_val_hasType hdest_lt64)
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 60 _) (u64_val_valid hdest_lt64)) hstorePc) unit_val_hasType
          exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
        · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
          exact ⟨_, hstep_ok, hrelAfter⟩
      · -- Invalid jump destination (`isValidJumpDest = false`)
        have hjd_f : isValidJumpDest e.validJumpDestinations dest.toNat = false := Bool.eq_false_iff.mpr hvalid_jd
        obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
          call_haltError st1 b.regsAddr 7 hv1 hpos1 hhead1 hregs1 (by decide)
        let after := Memory.cleanupReusing st.nextId stH
        have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error (.invalidJumpDest dest.toNat) := by
          rw [hstep_jump, hstep_jump']; simp [hgas, hjd_f, dest, Functor.map, Except.map]
        have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
          rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
            (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
        refine ⟨7, after, by decide, ?_,
          stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
            hstep_err (by simp [EvmError.aborts]) hgas0_after⟩
        rw [stepCtrl_afterPrologue_eq]
        apply mc_block
        dsimp only [stepCtrl_blk16_body, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 86 < 256))) rfl) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env 17 _) (bool_val_valid true))
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 19 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_call (mapM_eval2
          (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
          (ref_const_eval (v := .scalar (.int false 64 8)) (by decide))) hstepsG (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 25 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 26 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_cast_nat_eval (op := .local 30)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid (n := e.stack.val.length - 1) (by omega)))
          (by omega)) (u64_val_hasType (by omega))
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 32 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid (n := e.stack.val.length - 1) (by omega))) helpDest) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 33 _) (ptr_val_valid _ _ _ _)) hloadDest) (u256_val_hasType dest)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 35 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) helpSpG) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 37 _) (u64_val_valid (by omega))) hstoreSp) unit_val_hasType
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_1) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 40 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 5 < 2 ^ 64))) helpCL1) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 41 _) (ptr_val_valid _ _ _ _)) hloadCL1) (u64_val_hasType hcode_lt64)
        apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hcode_lt64)) hcode_lt64)
          (u256_val_hasType_of_lt64 hcode_lt64)
        by_cases hge_code : e.code.size ≤ dest.toNat
        · apply mc_bind (prim_cmp_u_eval (op := .ge)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid dest))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcode_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_block
          apply mc_branch_true (ref_local_eval (env_set_self _ 44 _) (bool_val_valid true))
          apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 45 _) (bool_val_valid true))
          apply mc_call (mapM_eval2
            (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
            (ref_const_eval (v := .scalar (.int false 8 7)) (by decide))) hstepsH (u8_val_hasType (by decide))
          exact mc_ret_top (ref_local_eval (env_set_self _ 54 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
        · have hdest_lt_code : dest.toNat < e.code.size := by omega
          have hdest_lt64 : dest.toNat < 2 ^ 64 := by have := hrel.codeBound; omega
          have hjdReg1 : ByteArray.Region st1 ⟨b.validJdAddr, e.code.size⟩ false :=
            byteRegion_of_lookup_eq hrel.jdReg
              ((hlu1 _ (Ne.symm hrel.regsReadonlyDisj.2.1)).trans (hpresPG _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1)))
          have helpJd1 : Memory.elementPointer st1 (.pointer (bytePtrTy false) b.validJdAddr) dest.toNat =
              .ok (.pointer (.pointer false false u8Ty) ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩) :=
            region_elementPointer hv1 hjdReg1 hdest_lt_code
          have hloadJd1 : Memory.load st1 (.pointer (.pointer false false u8Ty) ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩) =
              .ok (u8Val 0) := by
            rw [Memory.load_eq_of_lookup st st1 false false u8Ty ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩
              ((hlu1 _ (Ne.symm hrel.regsReadonlyDisj.2.1)).trans (hpresPG _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1)))]
            simpa [jdBytePtr, hjd_f, u8Val] using hrel.jdEq dest.toNat hdest_lt_code
          apply mc_bind (prim_cmp_u_eval (op := .ge)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid dest))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcode_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_block
          apply mc_branch_false (ref_local_eval (env_set_self _ 44 _) (bool_val_valid false))
          apply mc_bind (u64_cast_from_u256_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid dest)) hdest_lt64)
            (u64_val_hasType hdest_lt64)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he12]) (ptr_val_valid _ _ _ _)) hlrJ_1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 48 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hdest_lt64)) helpJd1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 49 _) (ptr_val_valid _ _ _ _)) hloadJd1) (u8_val_hasType (by decide))
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 0 < 256)))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) rfl) (bool_val_hasType true)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 51 _) (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 45 _) (bool_val_valid true))
          apply mc_call (mapM_eval2
            (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
            (ref_const_eval (v := .scalar (.int false 8 7)) (by decide))) hstepsH (u8_val_hasType (by decide))
          exact mc_ret_top (ref_local_eval (env_set_self _ 54 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · -- Out of gas
      have hok_f : decide (8 ≤ e.gas) = false := decide_eq_false hgas
      rw [hok_f] at hstepsG
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
        rw [hstep_jump, hstep_jump']; simp [hgas, Functor.map, Except.map]
      let after := Memory.cleanupReusing st.nextId stG
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
          (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; simpa [hgas, regGas] using hgasG
      refine ⟨4, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          hstep_err (by decide) hgas0_after⟩
      rw [stepCtrl_afterPrologue_eq]
      apply mc_block
      dsimp only [stepCtrl_blk16_body, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 86 < 256))) rfl) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self env 17 _) (bool_val_valid true))
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 19 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_call (mapM_eval2
        (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
        (ref_const_eval (v := .scalar (.int false 64 8)) (by decide))) hstepsG (bool_val_hasType false)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false))) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 26 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Branch 2: `JUMPI` (`op = 0x57 = 87`) -/

private def stepCtrl_jumpi_after92 : Code :=
  match stepCtrl_blk65_body with
  | .bind 66 _ _ (.branch _ (.block 67 _ _ (.block 73 _ _
    (.bind 79 _ _ (.bind 80 _ _ (.bind 81 _ _ (.bind 82 _ _ (.bind 83 _ _
    (.bind 84 _ _ (.bind 85 _ _ (.bind 86 _ _ (.bind 87 _ _ (.bind 88 _ _
    (.bind 89 _ _ (.bind 90 _ _ (.bind 91 _ _ (.bind 92 _ _ rest)))))))))))))))) _) => rest
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private theorem stepCtrl_jumpi_after92_eq :
    stepCtrl_jumpi_after92 =
      .block 93 (.scalar .unit)
        (.bind 94 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 88) (.constant (.int false 256 0))))) (
         .branch (.local 94)
           (.bind 95 regsPtrTy (.memory (.load (.local 6))) (
            .bind 96 (.pointer true false u64Ty) (.memory (.elementPointer (.local 95) (.constant (.scalar (.int false 64 0))))) (
            .bind 97 u64Ty (.memory (.load (.local 96))) (
            .bind 98 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 97) (.constant (.int false 64 1))))) (
            .bind 99 (.scalar .unit) (.memory (.store (.local 96) (.local 98))) (
            .ret (.constant (.scalar (.int false 8 0)))))))))
           (.jump 93 (.constant (.scalar .unit))))) (
      .block 103 (.scalar .unit)
        (.bind 104 regsPtrTy (.memory (.load (.local 6))) (
         .bind 105 (.pointer true false u64Ty) (.memory (.elementPointer (.local 104) (.constant (.scalar (.int false 64 5))))) (
         .bind 106 u64Ty (.memory (.load (.local 105))) (
         .bind 107 u256Ty (.memory (.scalar (.cast .unchecked (.int false 256) (.local 106)))) (
         .bind 108 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 83) (.local 107)))) (
         .block 109 (.scalar .bool)
           (.branch (.local 108) (.jump 109 (.constant (.scalar (.bool true))))
             (.bind 111 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 83)))) (
              .bind 112 (bytePtrTy false) (.memory (.load (.local 12))) (
              .bind 113 (.pointer false false u8Ty) (.memory (.elementPointer (.local 112) (.local 111))) (
              .bind 114 u8Ty (.memory (.load (.local 113))) (
              .bind 115 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 114) (.constant (.int false 8 0))))) (
              .jump 109 (.local 115)))))))) (
         .branch (.local 109)
           (.bind 118 u8Ty (.call Generated.FunctionId.fn_haltError [.local 1, .constant (.scalar (.int false 8 7))]) (.ret (.local 118)))
           (.jump 103 (.constant (.scalar .unit)))))))))) (
      .bind 122 regsPtrTy (.memory (.load (.local 6))) (
      .bind 123 (.pointer true false u64Ty) (.memory (.elementPointer (.local 122) (.constant (.scalar (.int false 64 0))))) (
      .bind 124 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 83)))) (
      .bind 125 (.scalar .unit) (.memory (.store (.local 123) (.local 124))) (
      .ret (.constant (.scalar (.int false 8 0))))))))) := rfl

private theorem stepCtrl_jumpi_to92 {st stP stG st1 : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value}
    (ctx : CtrlCtx st stP b e env 87) (hsp_ge : 2 ≤ e.stack.val.length) (hgas : 10 ≤ e.gas)
    (hstepsG : Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_chargeGas [.pointer regsPtrTy b.regsAddr, u64Val 10] stP .reuse)
      (.finished (.ok (.scalar (.bool true))) stG))
    (hvG : stG.valid = true) (hregsG : RegsRegion stG b.regsAddr)
    (hpresPG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id)
    (hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr))
    (hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr))
    (hstoreSp : Memory.store stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)
      (u64Val (e.stack.val.length - 2)) = .ok st1) :
    let dest : U256 := e.stack.val[0]'(by omega)
    let cond : U256 := e.stack.val[1]'(by omega)
    ∃ env92,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after16, env, stP, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_jumpi_after92, env92, st1,
          [Control.Machine.Frame.block 65 (.scalar .unit) stepCtrl_after65]⟩⟩, [], .reuse⟩) ∧
      env92 1 = some (.pointer regsPtrTy b.regsAddr) ∧
      env92 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
      env92 12 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩) ∧
      env92 83 = some (u256Val dest) ∧
      env92 88 = some (u256Val cond) := by
  intro dest cond
  have hrel := ctx.hrel
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hsp_le1024 : e.stack.val.length ≤ 1024 := by have := e.stack.property; simpa [STACK_LIMIT] using this
  have hstackG : StackRegion stG b.stackAddr :=
    stackRegion_of_lookup_eq hrel.stackReg (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))
  have helpDest : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) (e.stack.val.length - 1) =
      .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1)⟩) :=
    stack_elementPointer hvG hstackG (by omega)
  have helpCond : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) (e.stack.val.length - 2) =
      .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 2)⟩) :=
    stack_elementPointer hvG hstackG (by omega)
  have hloadDest : Memory.load stG (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1)⟩) =
      .ok (u256Val dest) := by
    have hoff := hrel.stackReg.1
    exact (Memory.load_eq_of_lookup st stG true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1)⟩
      (hpresPG b.stackAddr.allocation hstack_lt (Ne.symm hrel.regsStackDisj))).trans
      (by simpa [stackPtr, hoff, u256Ty, u256Val, dest] using hrel.stackEq 0 (by omega))
  have hloadCond : Memory.load stG (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 2)⟩) =
      .ok (u256Val cond) := by
    have hoff := hrel.stackReg.1
    have hidx : e.stack.val.length - 2 = e.stack.val.length - 1 - 1 := by omega
    rw [hidx]
    exact (Memory.load_eq_of_lookup st stG true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - 1)⟩
      (hpresPG b.stackAddr.allocation hstack_lt (Ne.symm hrel.regsStackDisj))).trans
      (by simpa [stackPtr, hoff, u256Ty, u256Val, cond] using hrel.stackEq 1 (by omega))
  have helpSpG : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 1 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
    regs_elementPointer hvG hregsG (by decide)
  let e73 := ((((((env.set 66 (.scalar (.bool true))).set 68 (.scalar (.bool false))).set 67 (.scalar .unit)).set 74
    (.scalar (.bool true))).set 75 (.scalar (.bool false))).set 73 (.scalar .unit))
  let e83 := ((((e73.set 79 (u64Val (e.stack.val.length - 1))).set 80 (u64Val (e.stack.val.length - 1))).set 81
    (.pointer stackPtrTy b.stackAddr)).set 82 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1)⟩)).set 83 (u256Val dest)
  let e88 := ((((e83.set 84 (u64Val (e.stack.val.length - 2))).set 85 (u64Val (e.stack.val.length - 2))).set 86
    (.pointer stackPtrTy b.stackAddr)).set 87 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 2)⟩)).set 88 (u256Val cond)
  let e92 := (((e88.set 89 (.pointer regsPtrTy b.regsAddr)).set 90 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)).set 91
    (u64Val (e.stack.val.length - 2))).set 92 (.scalar .unit)
  refine ⟨e92, ?_,
    by simp [e92, e88, e83, e73, env_set_ne, ctx.he1],
    by simp [e92, e88, e83, e73, env_set_ne, ctx.he6],
    by simp [e92, e88, e83, e73, env_set_ne, ctx.he12],
    by simp [e92, e88, e83, env_set_ne, env_set_self],
    by simp [e92, e88, env_set_ne, env_set_self]⟩
  rw [stepCtrl_after16_eq]
  apply mc_block
  dsimp only [stepCtrl_blk65_body, stepCtrl_after16, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
  apply mc_bind (prim_cmp_u_eval (op := .eq)
    (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
    (scalar_ref_const_eval (u8_scalar_valid (by decide : 87 < 256))) rfl) (bool_val_hasType true)
  apply mc_branch_true (ref_local_eval (env_set_self env 66 _) (bool_val_valid true))
  apply mc_block
  apply mc_bind (prim_cmp_u_eval (op := .lt)
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
    (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
    (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
  apply mc_branch_false (ref_local_eval (env_set_self _ 68 _) (bool_val_valid false))
  apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
  apply mc_block
  apply mc_call (mapM_eval2
    (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
    (ref_const_eval (v := .scalar (.int false 64 10)) (by decide))) hstepsG (bool_val_hasType true)
  apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 74 _) (bool_val_valid true))) (bool_val_hasType false)
  apply mc_branch_false (ref_local_eval (env_set_self _ 75 _) (bool_val_valid false))
  apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
  apply mc_bind (prim_sub_nat_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
    (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) (by omega))
    (u64_val_hasType (by omega))
  apply mc_bind (prim_cast_nat_eval (op := .local 79)
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid (n := e.stack.val.length - 1) (by omega)))
    (by omega)) (u64_val_hasType (by omega))
  apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G) (ptr_val_hasType _ _ _ _)
  apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 81 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid (n := e.stack.val.length - 1) (by omega))) helpDest) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 82 _) (ptr_val_valid _ _ _ _)) hloadDest) (u256_val_hasType dest)
  apply mc_bind (prim_sub_nat_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
    (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) (by omega))
    (u64_val_hasType (by omega))
  apply mc_bind (prim_cast_nat_eval (op := .local 84)
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u64_scalar_valid (n := e.stack.val.length - 2) (by omega)))
    (by omega)) (u64_val_hasType (by omega))
  apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G) (ptr_val_hasType _ _ _ _)
  apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 86 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid (n := e.stack.val.length - 2) (by omega))) helpCond) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 87 _) (ptr_val_valid _ _ _ _)) hloadCond) (u256_val_hasType cond)
  apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_G) (ptr_val_hasType _ _ _ _)
  apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 89 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) helpSpG) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_sub_nat_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
    (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) (by omega))
    (u64_val_hasType (by omega))
  apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (env_set_self _ 91 _) (u64_val_valid (by omega))) hstoreSp) unit_val_hasType
  exact Steps.refl _

private theorem stepCtrl_jumpi {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value}
    (ctx : CtrlCtx st stP b e env 87) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after16, env, stP, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hrel := ctx.hrel
  have hnidP := ctx.hnidP
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hjd_lt : b.validJdAddr.allocation < st.nextId := byteRegion_alloc_lt hrel.stateValid hrel.jdReg
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hpc_lt : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc_next : e.pc + 1 < 2 ^ 32 := by have := ctx.pcLt; have := hrel.codeBound; omega
  have hcode_lt64 : e.code.size < 2 ^ 64 := by have := hrel.codeBound; omega
  have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some .jumpi := by
    rw [byteAt_eq_ofNat ctx.opEq]; decide
  have hstep_jumpi : EthLib.Execution.Evm.step .fusaka e = .next <$> jumpiStep e :=
    ethlib_step_of_controlFlow ctx.pcLt hop_eth rfl rfl
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (ctx.hpresP _ hregs_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (ctx.hpresP _ hregs_lt)]
    simpa [regPtr, hoff, u64Ty, u64Val] using hrel.gasEq
  have hheadP : stP.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  by_cases hsp : e.stack.val.length < 2
  · obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
      call_haltError stP b.regsAddr 5 ctx.hvP ctx.hposP hheadP hregsP (by decide)
    let after := Memory.cleanupReusing st.nextId stH
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
      rw [hstep_jumpi, ethlib_jumpiStep_lt2 e hsp]; rfl
    have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
        (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
    refine ⟨5, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by decide) hgas0_after⟩
    rw [stepCtrl_after16_eq]
    apply mc_block
    dsimp only [stepCtrl_blk65_body, stepCtrl_after16, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 87 < 256))) rfl) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self env 66 _) (bool_val_valid true))
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 68 _) (bool_val_valid true))
    apply mc_call (mapM_eval2
      (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
      (ref_const_eval (v := .scalar (.int false 8 5)) (by decide))) hstepsH (u8_val_hasType (by decide))
    exact mc_ret_top (ref_local_eval (env_set_self _ 69 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
  · have hsp_ge : 2 ≤ e.stack.val.length := by omega
    obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpresG, hregsG, hgasG, hothRegG, hluG⟩ :=
      call_chargeGas stP b.regsAddr e.gas 10 ctx.hvP ctx.hposP hheadP hregsP hrel.gasBound (by omega) hgasP
    have hpresPG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id :=
      fun id hid hne => (hluG id (by omega) hne).trans (ctx.hpresP id hid)
    have hstep_jumpi' := ethlib_jumpiStep_ge2 e hsp_ge
    by_cases hgas : 10 ≤ e.gas
    · have hok_t : decide (10 ≤ e.gas) = true := decide_eq_true hgas
      rw [hok_t] at hstepsG
      let dest : U256 := e.stack.val[0]'(by omega)
      let cond : U256 := e.stack.val[1]'(by omega)
      have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hluG st.nextId (by omega) (by omega))]; exact ctx.hlrR
      have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hluG (st.nextId + 1) (by omega) (by omega))]; exact ctx.hlrS
      have hlrJ_G : Memory.load stG (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩) = .ok (.pointer (bytePtrTy false) b.validJdAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false (bytePtrTy false) ⟨st.nextId + 2, 0⟩ (hluG (st.nextId + 2) (by omega) (by omega))]; exact ctx.hlrJ
      obtain ⟨st1, hstoreSp, hv1, _, _, hregs1, hloadSp1, hoth1, hlu1⟩ :=
        regs_store_ok hvG hregsG (i := 1) (v := e.stack.val.length - 2) (by decide) (by omega)
      obtain ⟨env92, hto92, h92_1, h92_6, h92_12, h92_83, h92_88⟩ :=
        stepCtrl_jumpi_to92 (args := args) ctx hsp_ge hgas hstepsG hvG hregsG hpresPG hlrR_G hlrS_G hstoreSp
      have hlrR_1 : Memory.load st1 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stG st1 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu1 st.nextId (by omega))]; exact hlrR_G
      have hlrJ_1 : Memory.load st1 (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId + 2, 0⟩) = .ok (.pointer (bytePtrTy false) b.validJdAddr) := by
        rw [Memory.load_eq_of_lookup stG st1 false false (bytePtrTy false) ⟨st.nextId + 2, 0⟩ (hlu1 (st.nextId + 2) (by omega))]; exact hlrJ_G
      let newStack : Stack := ⟨e.stack.val.drop 2, by have hp := e.stack.property; simp only [List.length_drop]; omega⟩
      have hnewLen : newStack.val.length = e.stack.val.length - 2 := by simp [newStack, List.length_drop]
      have h0toNat : (0 : U256).toNat = 0 := BitVec.toNat_zero
      have h0scValid : (Scalar.Value.int false 256 0).valid = true := by
        have h := u256_scalar_valid (0 : U256); rwa [h0toNat] at h
      by_cases hcond0 : cond = 0
      · -- cond == 0: pc += 1
        have hcond_toNat : cond.toNat = 0 := by rw [hcond0]; exact h0toNat
        have helpPc1 : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 0 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
          regs_elementPointer hv1 hregs1 (by decide)
        have hloadPc1 : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) =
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
          have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
          rw [hoth2 r h0, hoth1 r h1, hothRegG r h2,
            Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (ctx.hpresP _ hregs_lt)]
        have hgas2 : Memory.load st2 (regPtr b regGas) = .ok (u64Val (e.gas - 10)) := by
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
          have hi' : i + 2 < e.stack.val.length := by rw [hnewLen] at hi; omega
          have hidx : newStack.val.length - 1 - i = e.stack.val.length - 1 - (i + 2) := by rw [hnewLen]; omega
          have hval : newStack.val[i] = e.stack.val[i + 2]'hi' := by
            have hadd : 2 + i = i + 2 := by omega
            simp [newStack, List.getElem_drop, hadd]
          rw [hidx, hval]; simpa [stackPtr, hoff, u256Ty, u256Val] using hrel.stackEq (i + 2) hi'
        have hrelAfter := frameRel_of_regs_stack_update hrel hv2 hb2 hregs2 hstack2 hpc_next
          (by have := hrel.gasBound; omega) hother2 hpc2 hsp2 hgas2
          ((hreg_other 3 (by decide) (by decide) (by decide)).trans hrel.memLenEq)
          ((hreg_other 4 (by decide) (by decide) (by decide)).trans hrel.memCapEq)
          ((hreg_other 5 (by decide) (by decide) (by decide)).trans hrel.codeLenEq)
          ((hreg_other 6 (by decide) (by decide) (by decide)).trans hrel.calldataLenEq)
          ((hreg_other 7 (by decide) (by decide) (by decide)).trans hrel.returndataLenEq)
          hstackEq2
        have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
            .ok (.next { e with stack := newStack, gas := e.gas - 10, pc := e.pc + 1 }) := by
          rw [hstep_jumpi, hstep_jumpi']; simp [hgas, hcond0, newStack, cond, Functor.map, Except.map]
        refine ⟨0, Memory.cleanupReusing st.nextId st2, by decide, ?_, ?_⟩
        · apply mc_trans hto92
          rw [stepCtrl_jumpi_after92_eq]
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u256Val, cond] using h92_88)) (u256_scalar_valid cond))
            (scalar_ref_const_eval h0scValid)
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 94 _) (bool_val_valid true))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h92_6]) (ptr_val_valid _ _ _ _)) hlrR_1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 95 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPc1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 96 _) (ptr_val_valid _ _ _ _)) hloadPc1) (u64_val_hasType hpc_lt)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega))
            (u64_val_hasType (by omega))
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 98 _) (u64_val_valid (by omega))) hstorePc) unit_val_hasType
          exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
        · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
          exact ⟨_, hstep_ok, hrelAfter⟩
      · -- cond ≠ 0: check jumpdest
        have hcond_ne0 : cond.toNat ≠ 0 := fun h => hcond0 (BitVec.eq_of_toNat_eq (by rw [h, h0toNat]))
        have helpCL1 : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 5 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 5⟩) :=
          regs_elementPointer hv1 hregs1 (by decide)
        have hloadCL1 : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 5⟩) =
            .ok (u64Val e.code.size) := by
          have hoff := hrel.regsReg.1
          rw [hoth1 5 (by decide), hothRegG 5 (by decide),
            Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 5⟩ (ctx.hpresP _ hregs_lt)]
          simpa [regPtr, regCodeLen, hoff, u64Ty, u64Val] using hrel.codeLenEq
        have hhead1 : st1.nextAddress + 32 < Memory.addressLimit := by
          have := hrel.addrHeadroom; have := ctx.hnaP; omega
        have hpos1 : 0 < st1.nextAddress := by omega
        by_cases hvalid_jd : isValidJumpDest e.validJumpDestinations dest.toNat = true
        · have hdest_lt_code : dest.toNat < e.code.size := by
            by_cases hlt : dest.toNat < e.code.size
            · exact hlt
            · exfalso
              have hf := isValidJumpDest_ge_code_size e.code dest.toNat (by omega)
              rw [hrel.jdConsistent, hf] at hvalid_jd; cases hvalid_jd
          have hdest_lt32 : dest.toNat < 2 ^ 32 := by have := hrel.codeBound; omega
          have hdest_lt64 : dest.toNat < 2 ^ 64 := by omega
          have hjdReg1 : ByteArray.Region st1 ⟨b.validJdAddr, e.code.size⟩ false :=
            byteRegion_of_lookup_eq hrel.jdReg
              ((hlu1 _ (Ne.symm hrel.regsReadonlyDisj.2.1)).trans (hpresPG _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1)))
          have helpJd1 : Memory.elementPointer st1 (.pointer (bytePtrTy false) b.validJdAddr) dest.toNat =
              .ok (.pointer (.pointer false false u8Ty) ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩) :=
            region_elementPointer hv1 hjdReg1 hdest_lt_code
          have hloadJd1 : Memory.load st1 (.pointer (.pointer false false u8Ty) ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩) =
              .ok (u8Val 1) := by
            rw [Memory.load_eq_of_lookup st st1 false false u8Ty ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩
              ((hlu1 _ (Ne.symm hrel.regsReadonlyDisj.2.1)).trans (hpresPG _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1)))]
            simpa [jdBytePtr, hvalid_jd, u8Val] using hrel.jdEq dest.toNat hdest_lt_code
          have helpPc1 : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 0 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
            regs_elementPointer hv1 hregs1 (by decide)
          obtain ⟨st2, hstorePc, hv2, _, _, hregs2, hloadPc2, hoth2, hlu2⟩ :=
            regs_store_ok hv1 hregs1 (i := 0) (v := dest.toNat) (by decide) hdest_lt64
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
            have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
            rw [hoth2 r h0, hoth1 r h1, hothRegG r h2,
              Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (ctx.hpresP _ hregs_lt)]
          have hgas2 : Memory.load st2 (regPtr b regGas) = .ok (u64Val (e.gas - 10)) := by
            have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
            rw [hoth2 2 (by decide), hoth1 2 (by decide)]; simpa [hgas, regGas] using hgasG
          have hsp2 : Memory.load st2 (regPtr b regSp) = .ok (u64Val newStack.val.length) := by
            have hoff := hrel.regsReg.1; simp only [regPtr, regSp, hoff, Nat.zero_add]
            rw [hoth2 1 (by decide), hnewLen]; exact hloadSp1
          have hpc2 : Memory.load st2 (regPtr b regPc) = .ok (u64Val dest.toNat) := by
            have hoff := hrel.regsReg.1; simpa [regPtr, regPc, hoff] using hloadPc2
          have hstackEq2 : ∀ i (hi : i < newStack.val.length),
              Memory.load st2 (stackPtr b (newStack.val.length - 1 - i)) = .ok (u256Val (newStack.val[i])) := by
            intro i hi
            have hoff := hrel.stackReg.1; simp only [stackPtr, hoff, Nat.zero_add]
            rw [Memory.load_eq_of_lookup st st2 true false u256Ty ⟨b.stackAddr.allocation, 32 * (newStack.val.length - 1 - i)⟩
              ((hlu2 _ (Ne.symm hrel.regsStackDisj)).trans ((hlu1 _ (Ne.symm hrel.regsStackDisj)).trans
                (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))))]
            have hi' : i + 2 < e.stack.val.length := by rw [hnewLen] at hi; omega
            have hidx : newStack.val.length - 1 - i = e.stack.val.length - 1 - (i + 2) := by rw [hnewLen]; omega
            have hval : newStack.val[i] = e.stack.val[i + 2]'hi' := by
              have hadd : 2 + i = i + 2 := by omega
              simp [newStack, List.getElem_drop, hadd]
            rw [hidx, hval]; simpa [stackPtr, hoff, u256Ty, u256Val] using hrel.stackEq (i + 2) hi'
          have hrelAfter := frameRel_of_regs_stack_update hrel hv2 hb2 hregs2 hstack2 hdest_lt32
            (by have := hrel.gasBound; omega) hother2 hpc2 hsp2 hgas2
            ((hreg_other 3 (by decide) (by decide) (by decide)).trans hrel.memLenEq)
            ((hreg_other 4 (by decide) (by decide) (by decide)).trans hrel.memCapEq)
            ((hreg_other 5 (by decide) (by decide) (by decide)).trans hrel.codeLenEq)
            ((hreg_other 6 (by decide) (by decide) (by decide)).trans hrel.calldataLenEq)
            ((hreg_other 7 (by decide) (by decide) (by decide)).trans hrel.returndataLenEq)
            hstackEq2
          have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
              .ok (.next { e with stack := newStack, gas := e.gas - 10, pc := dest.toNat }) := by
            have hcond_ne : ¬ e.stack.val[1] = 0#256 := hcond0
            rw [hstep_jumpi, hstep_jumpi']; simp [hgas, hcond_ne, hvalid_jd, newStack, dest, Functor.map, Except.map]
          refine ⟨0, Memory.cleanupReusing st.nextId st2, by decide, ?_, ?_⟩
          · apply mc_trans hto92
            rw [stepCtrl_jumpi_after92_eq]
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u256Val, cond] using h92_88)) (u256_scalar_valid cond))
              (scalar_ref_const_eval h0scValid)
              (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 94 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_block
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h92_6]) (ptr_val_valid _ _ _ _)) hlrR_1) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 104 _) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 5 < 2 ^ 64))) helpCL1) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 105 _) (ptr_val_valid _ _ _ _)) hloadCL1) (u64_val_hasType hcode_lt64)
            apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hcode_lt64)) hcode_lt64)
              (u256_val_hasType_of_lt64 hcode_lt64)
            apply mc_bind (prim_cmp_u_eval (op := .ge)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h92_83, u256Val, dest])) (u256_scalar_valid dest))
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcode_lt64))
              (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
            apply mc_block
            apply mc_branch_false (ref_local_eval (env_set_self _ 108 _) (bool_val_valid false))
            apply mc_bind (u64_cast_from_u256_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h92_83, u256Val, dest])) (u256_scalar_valid dest)) hdest_lt64)
              (u64_val_hasType hdest_lt64)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h92_12]) (ptr_val_valid _ _ _ _)) hlrJ_1) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 112 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hdest_lt64)) helpJd1) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 113 _) (ptr_val_valid _ _ _ _)) hloadJd1) (u8_val_hasType (by decide))
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 1 < 256)))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) rfl) (bool_val_hasType false)
            apply mc_jump_hit (ref_local_eval (env_set_self _ 115 _) (bool_val_valid false)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 109 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h92_6]) (ptr_val_valid _ _ _ _)) hlrR_1) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 122 _) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPc1) (ptr_val_hasType _ _ _ _)
            apply mc_bind (u64_cast_from_u256_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h92_83, u256Val, dest])) (u256_scalar_valid dest)) hdest_lt64)
              (u64_val_hasType hdest_lt64)
            apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (env_set_self _ 124 _) (u64_val_valid hdest_lt64)) hstorePc) unit_val_hasType
            exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
          · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
            exact ⟨_, hstep_ok, hrelAfter⟩
        · -- Invalid jumpdest
          have hjd_f : isValidJumpDest e.validJumpDestinations dest.toNat = false := Bool.eq_false_iff.mpr hvalid_jd
          obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
            call_haltError st1 b.regsAddr 7 hv1 hpos1 hhead1 hregs1 (by decide)
          let after := Memory.cleanupReusing st.nextId stH
          have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error (.invalidJumpDest dest.toNat) := by
            have hcond_ne : ¬ e.stack.val[1] = 0#256 := hcond0
            rw [hstep_jumpi, hstep_jumpi']; simp [hgas, hcond_ne, hjd_f, dest, Functor.map, Except.map]
          have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
            have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
            rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
              (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
          refine ⟨7, after, by decide, ?_,
            stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
              hstep_err (by simp [EvmError.aborts]) hgas0_after⟩
          apply mc_trans hto92
          rw [stepCtrl_jumpi_after92_eq]
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u256Val, cond] using h92_88)) (u256_scalar_valid cond))
            (scalar_ref_const_eval h0scValid)
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 94 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h92_6]) (ptr_val_valid _ _ _ _)) hlrR_1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 104 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 5 < 2 ^ 64))) helpCL1) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 105 _) (ptr_val_valid _ _ _ _)) hloadCL1) (u64_val_hasType hcode_lt64)
          apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hcode_lt64)) hcode_lt64)
            (u256_val_hasType_of_lt64 hcode_lt64)
          by_cases hge_code : e.code.size ≤ dest.toNat
          · apply mc_bind (prim_cmp_u_eval (op := .ge)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h92_83, u256Val, dest])) (u256_scalar_valid dest))
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcode_lt64))
              (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
            apply mc_block
            apply mc_branch_true (ref_local_eval (env_set_self _ 108 _) (bool_val_valid true))
            apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 109 _) (bool_val_valid true))
            apply mc_call (mapM_eval2
              (ref_local_eval (by simp [env_set_ne, h92_1]) (ptr_val_valid true true u64Ty b.regsAddr))
              (ref_const_eval (v := .scalar (.int false 8 7)) (by decide))) hstepsH (u8_val_hasType (by decide))
            exact mc_ret_top (ref_local_eval (env_set_self _ 118 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
          · have hdest_lt_code : dest.toNat < e.code.size := by omega
            have hdest_lt64 : dest.toNat < 2 ^ 64 := by have := hrel.codeBound; omega
            have hjdReg1 : ByteArray.Region st1 ⟨b.validJdAddr, e.code.size⟩ false :=
              byteRegion_of_lookup_eq hrel.jdReg
                ((hlu1 _ (Ne.symm hrel.regsReadonlyDisj.2.1)).trans (hpresPG _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1)))
            have helpJd1 : Memory.elementPointer st1 (.pointer (bytePtrTy false) b.validJdAddr) dest.toNat =
                .ok (.pointer (.pointer false false u8Ty) ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩) :=
              region_elementPointer hv1 hjdReg1 hdest_lt_code
            have hloadJd1 : Memory.load st1 (.pointer (.pointer false false u8Ty) ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩) =
                .ok (u8Val 0) := by
              rw [Memory.load_eq_of_lookup st st1 false false u8Ty ⟨b.validJdAddr.allocation, b.validJdAddr.offset + dest.toNat⟩
                ((hlu1 _ (Ne.symm hrel.regsReadonlyDisj.2.1)).trans (hpresPG _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1)))]
              simpa [jdBytePtr, hjd_f, u8Val] using hrel.jdEq dest.toNat hdest_lt_code
            apply mc_bind (prim_cmp_u_eval (op := .ge)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h92_83, u256Val, dest])) (u256_scalar_valid dest))
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcode_lt64))
              (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
            apply mc_block
            apply mc_branch_false (ref_local_eval (env_set_self _ 108 _) (bool_val_valid false))
            apply mc_bind (u64_cast_from_u256_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h92_83, u256Val, dest])) (u256_scalar_valid dest)) hdest_lt64)
              (u64_val_hasType hdest_lt64)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h92_12]) (ptr_val_valid _ _ _ _)) hlrJ_1) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 112 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hdest_lt64)) helpJd1) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 113 _) (ptr_val_valid _ _ _ _)) hloadJd1) (u8_val_hasType (by decide))
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 0 < 256)))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) rfl) (bool_val_hasType true)
            apply mc_jump_hit (ref_local_eval (env_set_self _ 115 _) (bool_val_valid true)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 109 _) (bool_val_valid true))
            apply mc_call (mapM_eval2
              (ref_local_eval (by simp [env_set_ne, h92_1]) (ptr_val_valid true true u64Ty b.regsAddr))
              (ref_const_eval (v := .scalar (.int false 8 7)) (by decide))) hstepsH (u8_val_hasType (by decide))
            exact mc_ret_top (ref_local_eval (env_set_self _ 118 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · -- Out of gas
      have hok_f : decide (10 ≤ e.gas) = false := decide_eq_false hgas
      rw [hok_f] at hstepsG
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
        rw [hstep_jumpi, hstep_jumpi']; simp [hgas, Functor.map, Except.map]
      let after := Memory.cleanupReusing st.nextId stG
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
          (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; simpa [hgas, regGas] using hgasG
      refine ⟨4, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          hstep_err (by decide) hgas0_after⟩
      rw [stepCtrl_after16_eq]
      apply mc_block
      dsimp only [stepCtrl_blk65_body, stepCtrl_after16, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 87 < 256))) rfl) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self env 66 _) (bool_val_valid true))
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 68 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_call (mapM_eval2
        (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
        (ref_const_eval (v := .scalar (.int false 64 10)) (by decide))) hstepsG (bool_val_hasType false)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 74 _) (bool_val_valid false))) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 75 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Branch 3: `JUMPDEST` (`op = 0x5b = 91`) -/

private theorem stepCtrl_jumpdest {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value}
    (ctx : CtrlCtx st stP b e env 91) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after65, env, stP, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hrel := ctx.hrel
  have hnidP := ctx.hnidP
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hpc_lt : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc_next : e.pc + 1 < 2 ^ 32 := by have := ctx.pcLt; have := hrel.codeBound; omega
  have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some .jumpdest := by
    rw [byteAt_eq_ofNat ctx.opEq]; decide
  have hstep_jd : EthLib.Execution.Evm.step .fusaka e = .next <$> jumpdestStep e :=
    ethlib_step_of_controlFlow ctx.pcLt hop_eth rfl rfl
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (ctx.hpresP _ hregs_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (ctx.hpresP _ hregs_lt)]
    simpa [regPtr, hoff, u64Ty, u64Val] using hrel.gasEq
  have hheadP : stP.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  obtain ⟨stG, hstepsG, hvG, _, _, hpresG, hregsG, hgasG, hothRegG, hluG⟩ :=
    call_chargeGas stP b.regsAddr e.gas 1 ctx.hvP ctx.hposP hheadP hregsP hrel.gasBound (by omega) hgasP
  have hpresPG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id :=
    fun id hid hne => (hluG id (by omega) hne).trans (ctx.hpresP id hid)
  by_cases hgas : 1 ≤ e.gas
  · have hok_t : decide (1 ≤ e.gas) = true := decide_eq_true hgas
    rw [hok_t] at hstepsG
    have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
      rw [Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hluG st.nextId (by omega) (by omega))]; exact ctx.hlrR
    have helpPcG : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 0 =
        .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
      regs_elementPointer hvG hregsG (by decide)
    have hloadPcG : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) =
        .ok (u64Val e.pc) := by
      have hoff := hrel.regsReg.1
      rw [hothRegG 0 (by decide),
        Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩ (ctx.hpresP _ hregs_lt)]
      simpa [regPtr, regPc, hoff, u64Ty, u64Val] using hrel.pcEq
    obtain ⟨st1, hstorePc, hv1, _, _, hregs1, hloadPc1, hoth1, hlu1⟩ :=
      regs_store_ok hvG hregsG (i := 0) (v := e.pc + 1) (by decide) (by omega)
    have hb1 : HeapBoundedBy st1.heap st.nextId st.nextAddress :=
      heapBoundedBy_of_store (hpresG.2 st.nextId (by omega) st.nextAddress ctx.hbP) hstorePc
    have hother1 : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → id ≠ b.stackAddr.allocation →
        st1.heap.lookup id = st.heap.lookup id := fun id hid hnr _ =>
      (hlu1 id hnr).trans (hpresPG id hid hnr)
    have hstack1 : StackRegion st1 b.stackAddr :=
      stackRegion_of_lookup_eq hrel.stackReg ((hlu1 _ (Ne.symm hrel.regsStackDisj)).trans (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj)))
    have hreg_other : ∀ r, r ≠ 0 → r ≠ 2 → Memory.load st1 (regPtr b r) = Memory.load st (regPtr b r) := fun r h0 h2 => by
      have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
      rw [hoth1 r h0, hothRegG r h2, Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (ctx.hpresP _ hregs_lt)]
    have hgas1 : Memory.load st1 (regPtr b regGas) = .ok (u64Val (e.gas - 1)) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [hoth1 2 (by decide)]; simpa [hgas, regGas] using hgasG
    have hpc1 : Memory.load st1 (regPtr b regPc) = .ok (u64Val (e.pc + 1)) := by
      have hoff := hrel.regsReg.1; simpa [regPtr, regPc, hoff] using hloadPc1
    have hstackEq1 : ∀ i (hi : i < e.stack.val.length),
        Memory.load st1 (stackPtr b (e.stack.val.length - 1 - i)) = .ok (u256Val (e.stack.val[i])) := by
      intro i hi
      have hoff := hrel.stackReg.1; simp only [stackPtr, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup st st1 true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - i)⟩
        ((hlu1 _ (Ne.symm hrel.regsStackDisj)).trans (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj)))]
      simpa [stackPtr, hoff, u256Ty, u256Val] using hrel.stackEq i hi
    have hrelAfter := frameRel_of_regs_stack_update hrel hv1 hb1 hregs1 hstack1 hpc_next
      (by have := hrel.gasBound; omega) hother1 hpc1
      ((hreg_other 1 (by decide) (by decide)).trans hrel.spEq) hgas1
      ((hreg_other 3 (by decide) (by decide)).trans hrel.memLenEq)
      ((hreg_other 4 (by decide) (by decide)).trans hrel.memCapEq)
      ((hreg_other 5 (by decide) (by decide)).trans hrel.codeLenEq)
      ((hreg_other 6 (by decide) (by decide)).trans hrel.calldataLenEq)
      ((hreg_other 7 (by decide) (by decide)).trans hrel.returndataLenEq)
      hstackEq1
    have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
        .ok (.next { e with gas := e.gas - 1, pc := e.pc + 1 }) := by
      rw [hstep_jd, ethlib_jumpdestStep_eq]; simp [hgas, Functor.map, Except.map]
    refine ⟨0, Memory.cleanupReusing st.nextId st1, by decide, ?_, ?_⟩
    · rw [stepCtrl_after65_eq]
      apply mc_block
      dsimp only [stepCtrl_blk129_body, stepCtrl_after65, stepCtrl_after16, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 91 < 256))) rfl) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self env 130 _) (bool_val_valid true))
      apply mc_block
      apply mc_call (mapM_eval2
        (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
        (ref_const_eval (v := .scalar (.int false 64 1)) (by decide))) hstepsG (bool_val_hasType true)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 132 _) (bool_val_valid true))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 133 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he6]) (ptr_val_valid _ _ _ _)) hlrR_G) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 137 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPcG) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 138 _) (ptr_val_valid _ _ _ _)) hloadPcG) (u64_val_hasType hpc_lt)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega))
        (u64_val_hasType (by omega))
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 140 _) (u64_val_valid (by omega))) hstorePc) unit_val_hasType
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
    · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
      exact ⟨_, hstep_ok, hrelAfter⟩
  · have hok_f : decide (1 ≤ e.gas) = false := decide_eq_false hgas
    rw [hok_f] at hstepsG
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
      rw [hstep_jd, ethlib_jumpdestStep_eq]; simp [hgas, Functor.map, Except.map]
    let after := Memory.cleanupReusing st.nextId stG
    have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
        (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; simpa [hgas, regGas] using hgasG
    refine ⟨4, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by decide) hgas0_after⟩
    rw [stepCtrl_after65_eq]
    apply mc_block
    dsimp only [stepCtrl_blk129_body, stepCtrl_after65, stepCtrl_after16, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using ctx.he0)) (u8_scalar_valid ctx.opLt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 91 < 256))) rfl) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self env 130 _) (bool_val_valid true))
    apply mc_block
    apply mc_call (mapM_eval2
      (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
      (ref_const_eval (v := .scalar (.int false 64 1)) (by decide))) hstepsG (bool_val_hasType false)
    apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 132 _) (bool_val_valid false))) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 133 _) (bool_val_valid true))
    exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Branch 4: `PC` (88), `MSIZE` (89), `GAS` (90) -/

private def stepCtrl_blk160_code : Code :=
  match stepCtrl_after129 with
  | .block 145 _ _ (.block 151 _ _ (.bind 157 _ _ (.bind 158 _ _ (.bind 159 _ _ rest)))) => rest
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def stepCtrl_after160 : Code :=
  match stepCtrl_blk160_code with
  | .block 160 _ _ k => k
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private theorem stepCtrl_after129_eq :
    stepCtrl_after129 =
      .block 145 (.scalar .unit)
        (.bind 146 (.scalar .bool) (.call Generated.FunctionId.fn_chargeGas [.local 1, .constant (.scalar (.int false 64 2))]) (
         .bind 147 (.scalar .bool) (.memory (.booleanNot (.local 146))) (
         .branch (.local 147) (.ret (.constant (.scalar (.int false 8 4)))) (.jump 145 (.constant (.scalar .unit)))))) (
      .block 151 (.scalar .unit)
        (.bind 152 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 15) (.constant (.int false 64 1024))))) (
         .branch (.local 152)
           (.bind 153 u8Ty (.call Generated.FunctionId.fn_haltError [.local 1, .constant (.scalar (.int false 8 6))]) (.ret (.local 153)))
           (.jump 151 (.constant (.scalar .unit))))) (
      .bind 157 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 15)))) (
      .bind 158 stackPtrTy (.memory (.load (.local 9))) (
      .bind 159 (.pointer true false u256Ty) (.memory (.elementPointer (.local 158) (.local 157)))
      stepCtrl_blk160_code)))) := rfl

private theorem stepCtrl_blk160_eq :
    stepCtrl_blk160_code =
      .block 160 u256Ty
        (.bind 45879 (.scalar .bool) (.memory (.scalar (.inRanges (.local 0) [(88, 88)]))) (
         .branch (.local 45879)
           (.bind 161 regsPtrTy (.memory (.load (.local 6))) (
            .bind 162 (.pointer true false u64Ty) (.memory (.elementPointer (.local 161) (.constant (.scalar (.int false 64 0))))) (
            .bind 163 u64Ty (.memory (.load (.local 162))) (
            .bind 164 u256Ty (.memory (.scalar (.cast .unchecked (.int false 256) (.local 163)))) (
            .jump 160 (.local 164))))))
           (.bind 45880 (.scalar .bool) (.memory (.scalar (.inRanges (.local 0) [(89, 89)]))) (
            .branch (.local 45880)
              (.bind 166 regsPtrTy (.memory (.load (.local 6))) (
               .bind 167 (.pointer true false u64Ty) (.memory (.elementPointer (.local 166) (.constant (.scalar (.int false 64 3))))) (
               .bind 168 u64Ty (.memory (.load (.local 167))) (
               .bind 169 u256Ty (.memory (.scalar (.cast .unchecked (.int false 256) (.local 168)))) (
               .jump 160 (.local 169))))))
              (.bind 45881 (.scalar .bool) (.memory (.scalar (.inRanges (.local 0) [(90, 90)]))) (
               .branch (.local 45881)
                 (.bind 171 regsPtrTy (.memory (.load (.local 6))) (
                  .bind 172 (.pointer true false u64Ty) (.memory (.elementPointer (.local 171) (.constant (.scalar (.int false 64 2))))) (
                  .bind 173 u64Ty (.memory (.load (.local 172))) (
                  .bind 174 u256Ty (.memory (.scalar (.cast .unchecked (.int false 256) (.local 173)))) (
                  .jump 160 (.local 174))))))
                 (.jump 160 (.constant (.scalar (.int false 256 0))))))))))
        stepCtrl_after160 := rfl

private theorem stepCtrl_after160_eq :
    stepCtrl_after160 =
      .bind 178 (.scalar .unit) (.memory (.store (.local 159) (.local 160))) (
      .bind 179 regsPtrTy (.memory (.load (.local 6))) (
      .bind 180 (.pointer true false u64Ty) (.memory (.elementPointer (.local 179) (.constant (.scalar (.int false 64 1))))) (
      .bind 181 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 15) (.constant (.int false 64 1))))) (
      .bind 182 (.scalar .unit) (.memory (.store (.local 180) (.local 181))) (
      .bind 183 regsPtrTy (.memory (.load (.local 6))) (
      .bind 184 (.pointer true false u64Ty) (.memory (.elementPointer (.local 183) (.constant (.scalar (.int false 64 0))))) (
      .bind 185 u64Ty (.memory (.load (.local 184))) (
      .bind 186 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 185) (.constant (.int false 64 1))))) (
      .bind 187 (.scalar .unit) (.memory (.store (.local 184) (.local 186))) (
      .ret (.constant (.scalar (.int false 8 0))))))))))))) := rfl

private theorem stepCtrl_pcMsizeGas {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {env : MemoryAir.Env} {args : List Value} {op : Nat}
    (ctx : CtrlCtx st stP b e env op) (hop_case : op = 88 ∨ op = 89 ∨ op = 90) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after129, env, stP, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hrel := ctx.hrel
  have hnidP := ctx.hnidP
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hpc_lt : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc_next : e.pc + 1 < 2 ^ 32 := by have := ctx.pcLt; have := hrel.codeBound; omega
  have hmem_lt64 : e.memory.size < 2 ^ 64 := by have := hrel.memLeCap; have := hrel.memCapLimit; omega
  let fnVal : Evm .fusaka Nat → U256 :=
    if op = 88 then fun evm => BitVec.ofNat 256 evm.pc
    else if op = 89 then fun evm => BitVec.ofNat 256 evm.memory.size
    else fun evm => BitVec.ofNat 256 (GasMeter.gasLeft evm.gas)
  have hstep_rf : EthLib.Execution.Evm.step .fusaka e = .next <$> readFrame 2 fnVal e := by
    rcases hop_case with rfl | rfl | rfl
    · have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some .pc := by rw [byteAt_eq_ofNat ctx.opEq]; decide
      exact ethlib_step_of_controlFlow ctx.pcLt hop_eth rfl rfl
    · have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some .msize := by rw [byteAt_eq_ofNat ctx.opEq]; decide
      exact ethlib_step_of_memoryData ctx.pcLt hop_eth rfl rfl rfl
    · have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some .gas := by rw [byteAt_eq_ofNat ctx.opEq]; decide
      exact ethlib_step_of_controlFlow ctx.pcLt hop_eth rfl rfl
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (ctx.hpresP _ hregs_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (ctx.hpresP _ hregs_lt)]
    simpa [regPtr, hoff, u64Ty, u64Val] using hrel.gasEq
  have hheadP : stP.nextAddress + 32 < Memory.addressLimit := by
    have := hrel.addrHeadroom; have := ctx.hnaP; omega
  obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpresG, hregsG, hgasG, hothRegG, hluG⟩ :=
    call_chargeGas stP b.regsAddr e.gas 2 ctx.hvP ctx.hposP hheadP hregsP hrel.gasBound (by omega) hgasP
  have hpresPG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id :=
    fun id hid hne => (hluG id (by omega) hne).trans (ctx.hpresP id hid)
  by_cases hgas : 2 ≤ e.gas
  · have hok_t : decide (2 ≤ e.gas) = true := decide_eq_true hgas
    rw [hok_t] at hstepsG
    by_cases hsp_ov : e.stack.val.length ≥ 1024
    · have hheadG : stG.nextAddress + 32 < Memory.addressLimit := by
        have := hrel.addrHeadroom; have := ctx.hnaP; omega
      obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
        call_haltError stG b.regsAddr 6 hvG hposG hheadG hregsG (by decide)
      have hnotlt : ¬ e.stack.val.length < 1024 := by omega
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackOverflow := by
        rw [hstep_rf, ethlib_readFrame_eq]; simp [hgas, hnotlt, Functor.map, Except.map]
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
          (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      refine ⟨6, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          hstep_err (by decide) hgas0_after⟩
      rw [stepCtrl_after129_eq]
      apply mc_block
      apply mc_call (mapM_eval2
        (ref_local_eval ctx.he1 (ptr_val_valid true true u64Ty b.regsAddr))
        (ref_const_eval (v := .scalar (.int false 64 2)) (by decide))) hstepsG (bool_val_hasType true)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 146 _) (bool_val_valid true))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 147 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .ge)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1024 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 152 _) (bool_val_valid true))
      apply mc_call (mapM_eval2
        (ref_local_eval (by simp [env_set_ne, ctx.he1]) (ptr_val_valid true true u64Ty b.regsAddr))
        (ref_const_eval (v := .scalar (.int false 8 6)) (by decide))) hstepsH (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self _ 153 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · have hsp_lt1024 : e.stack.val.length < 1024 := by omega
      have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hluG st.nextId (by omega) (by omega))]; exact ctx.hlrR
      have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) := by
        rw [Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hluG (st.nextId + 1) (by omega) (by omega))]; exact ctx.hlrS
      have hstackG : StackRegion stG b.stackAddr :=
        stackRegion_of_lookup_eq hrel.stackReg (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))
      have helpSt : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) e.stack.val.length =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * e.stack.val.length⟩) :=
        stack_elementPointer hvG hstackG hsp_lt1024
      let pushValNat : Nat := if op = 88 then e.pc else if op = 89 then e.memory.size else e.gas - 2
      have hpushVal_lt64 : pushValNat < 2 ^ 64 := by
        dsimp only [pushValNat]; split; · omega
        · split; · omega
          · have := hrel.gasBound; omega
      let pushVal : U256 := BitVec.ofNat 256 pushValNat
      have hpushVal_toNat : pushVal.toNat = pushValNat := by
        simp only [pushVal, BitVec.toNat_ofNat]
        exact Nat.mod_eq_of_lt (by have : 2 ^ 64 ≤ 2 ^ 256 := Nat.pow_le_pow_right (by decide) (by decide); omega)
      have hpushVal_eq : pushVal = fnVal { e with gas := e.gas - 2 } := by
        rcases hop_case with rfl | rfl | rfl <;> rfl
      -- Evaluate block 160 cleanly into `env160` with local 160 = u256Val pushVal
      let env159 := ((((((((env.set 146 (.scalar (.bool true))).set 147 (.scalar (.bool false))).set 145 (.scalar .unit)).set 152
        (.scalar (.bool false))).set 151 (.scalar .unit)).set 157 (u64Val e.stack.val.length)).set 158
        (.pointer stackPtrTy b.stackAddr)).set 159 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * e.stack.val.length⟩))
      have hblk160 :
          ∃ env160,
            Steps Generated.functions
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_blk160_code, env159, stG, []⟩⟩, [], .reuse⟩)
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after160, env160, stG, []⟩⟩, [], .reuse⟩) ∧
            env160 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
            env160 15 = some (u64Val e.stack.val.length) ∧
            env160 159 = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * e.stack.val.length⟩) ∧
            env160 160 = some (u256Val pushVal) := by
        have h159_0 : env159 0 = some (u8Val op) := by simp [env159, env_set_ne, ctx.he0]
        have h159_6 : env159 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by simp [env159, env_set_ne, ctx.he6]
        have h159_15 : env159 15 = some (u64Val e.stack.val.length) := by simp [env159, env_set_ne, ctx.he15]
        have h159_159 : env159 159 = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * e.stack.val.length⟩) :=
          env_set_self _ 159 _
        rcases hop_case with rfl | rfl | rfl
        · -- op = 88 (PC): reg 0
          have helpR := regs_elementPointer hvG hregsG (i := 0) (by decide)
          have hloadR : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) = .ok (u64Val e.pc) := by
            have hoff := hrel.regsReg.1
            rw [hothRegG 0 (by decide), Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩ (ctx.hpresP _ hregs_lt)]
            simpa [regPtr, regPc, hoff, u64Ty, u64Val] using hrel.pcEq
          let eOut := (((((env159.set 45879 (.scalar (.bool true))).set 161 (.pointer regsPtrTy b.regsAddr)).set 162
            (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩)).set 163 (u64Val e.pc)).set 164 (u256Val pushVal)).set 160 (u256Val pushVal)
          refine ⟨eOut, ?_, by simp [eOut, env_set_ne, h159_6], by simp [eOut, env_set_ne, h159_15],
            by simp [eOut, env_set_ne, h159_159], env_set_self _ 160 _⟩
          rw [stepCtrl_blk160_eq]; apply mc_block
          apply mc_bind (prim_inRanges_u8_eval (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h159_0)) (u8_scalar_valid ctx.opLt))) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 45879 _) (bool_val_valid true))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h159_6]) (ptr_val_valid _ _ _ _)) hlrR_G) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 161 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpR) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 162 _) (ptr_val_valid _ _ _ _)) hloadR) (u64_val_hasType hpc_lt)
          apply mc_bind (u256_cast_from_u64_bv_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt))
            hpc_lt (by rw [hpushVal_toNat]; rfl))
            (u256_val_hasType pushVal)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 164 (u256Val pushVal)) (u256_val_valid pushVal)) (u256_val_hasType pushVal)
          exact Steps.refl _
        · -- op = 89 (MSIZE): reg 3
          have helpR := regs_elementPointer hvG hregsG (i := 3) (by decide)
          have hloadR : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 3⟩) = .ok (u64Val e.memory.size) := by
            have hoff := hrel.regsReg.1
            rw [hothRegG 3 (by decide), Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 3⟩ (ctx.hpresP _ hregs_lt)]
            simpa [regPtr, regMemLen, hoff, u64Ty, u64Val] using hrel.memLenEq
          let eOut := ((((((env159.set 45879 (.scalar (.bool false))).set 45880 (.scalar (.bool true))).set 166 (.pointer regsPtrTy b.regsAddr)).set 167
            (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 3⟩)).set 168 (u64Val e.memory.size)).set 169 (u256Val pushVal)).set 160 (u256Val pushVal)
          refine ⟨eOut, ?_, by simp [eOut, env_set_ne, h159_6], by simp [eOut, env_set_ne, h159_15],
            by simp [eOut, env_set_ne, h159_159], env_set_self _ 160 _⟩
          rw [stepCtrl_blk160_eq]; apply mc_block
          apply mc_bind (prim_inRanges_u8_eval (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h159_0)) (u8_scalar_valid ctx.opLt))) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 45879 _) (bool_val_valid false))
          apply mc_bind (prim_inRanges_u8_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h159_0, u8Val])) (u8_scalar_valid ctx.opLt))) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 45880 _) (bool_val_valid true))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h159_6]) (ptr_val_valid _ _ _ _)) hlrR_G) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 166 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64))) helpR) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 167 _) (ptr_val_valid _ _ _ _)) hloadR) (u64_val_hasType hmem_lt64)
          apply mc_bind (u256_cast_from_u64_bv_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hmem_lt64))
            hmem_lt64 (by rw [hpushVal_toNat]; rfl))
            (u256_val_hasType pushVal)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 169 (u256Val pushVal)) (u256_val_valid pushVal)) (u256_val_hasType pushVal)
          exact Steps.refl _
        · -- op = 90 (GAS): reg 2 (AFTER chargeGas 2!)
          have helpR := regs_elementPointer hvG hregsG (i := 2) (by decide)
          have hloadR : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 2⟩) = .ok (u64Val (e.gas - 2)) := by
            simpa [hgas, regGas] using hgasG
          have hgas_sub_lt : e.gas - 2 < 2 ^ 64 := by have := hrel.gasBound; omega
          let eOut := (((((((env159.set 45879 (.scalar (.bool false))).set 45880 (.scalar (.bool false))).set 45881 (.scalar (.bool true))).set 171
            (.pointer regsPtrTy b.regsAddr)).set 172 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 2⟩)).set 173
            (u64Val (e.gas - 2))).set 174 (u256Val pushVal)).set 160 (u256Val pushVal)
          refine ⟨eOut, ?_, by simp [eOut, env_set_ne, h159_6], by simp [eOut, env_set_ne, h159_15],
            by simp [eOut, env_set_ne, h159_159], env_set_self _ 160 _⟩
          rw [stepCtrl_blk160_eq]; apply mc_block
          apply mc_bind (prim_inRanges_u8_eval (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h159_0)) (u8_scalar_valid ctx.opLt))) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 45879 _) (bool_val_valid false))
          apply mc_bind (prim_inRanges_u8_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h159_0, u8Val])) (u8_scalar_valid ctx.opLt))) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 45880 _) (bool_val_valid false))
          apply mc_bind (prim_inRanges_u8_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h159_0, u8Val])) (u8_scalar_valid ctx.opLt))) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 45881 _) (bool_val_valid true))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h159_6]) (ptr_val_valid _ _ _ _)) hlrR_G) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 171 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) helpR) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 172 _) (ptr_val_valid _ _ _ _)) hloadR) (u64_val_hasType hgas_sub_lt)
          apply mc_bind (u256_cast_from_u64_bv_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hgas_sub_lt))
            hgas_sub_lt (by rw [hpushVal_toNat]; rfl))
            (u256_val_hasType pushVal)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 174 (u256Val pushVal)) (u256_val_valid pushVal)) (u256_val_hasType pushVal)
          exact Steps.refl _
      obtain ⟨env160, hsteps160, h160_6, h160_15, h160_159, h160_160⟩ := hblk160
      obtain ⟨st1, hstoreVal, hv1, _, _, hstack1, hloadVal1, hothStack1, hlu1⟩ :=
        stack_store_ok hvG hstackG (w := pushVal) hsp_lt1024
      have hlrR_1 : Memory.load st1 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup stG st1 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu1 st.nextId (by omega))]; exact hlrR_G
      have hregs1 : RegsRegion st1 b.regsAddr := regsRegion_of_lookup_eq hregsG (hlu1 _ hrel.regsStackDisj)
      have helpSp1 : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 1 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
        regs_elementPointer hv1 hregs1 (by decide)
      obtain ⟨st2, hstoreSp, hv2, _, _, hregs2, hloadSp2, hothReg2, hlu2⟩ :=
        regs_store_ok hv1 hregs1 (i := 1) (v := e.stack.val.length + 1) (by decide) (by omega)
      have hlrR_2 : Memory.load st2 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [Memory.load_eq_of_lookup st1 st2 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu2 st.nextId (by omega))]; exact hlrR_1
      have helpPc2 : Memory.elementPointer st2 (.pointer regsPtrTy b.regsAddr) 0 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
        regs_elementPointer hv2 hregs2 (by decide)
      have hloadPc2 : Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) = .ok (u64Val e.pc) := by
        have hoff := hrel.regsReg.1
        rw [hothReg2 0 (by decide), Memory.load_eq_of_lookup stG st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩ (hlu1 _ hrel.regsStackDisj),
          hothRegG 0 (by decide), Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩ (ctx.hpresP _ hregs_lt)]
        simpa [regPtr, regPc, hoff, u64Ty, u64Val] using hrel.pcEq
      obtain ⟨st3, hstorePc, hv3, _, _, hregs3, hloadPc3, hothReg3, hlu3⟩ :=
        regs_store_ok hv2 hregs2 (i := 0) (v := e.pc + 1) (by decide) (by omega)
      have hb3 : HeapBoundedBy st3.heap st.nextId st.nextAddress :=
        heapBoundedBy_of_store (heapBoundedBy_of_store (heapBoundedBy_of_store (hpresG.2 st.nextId (by omega) st.nextAddress ctx.hbP) hstoreVal) hstoreSp) hstorePc
      have hother3 : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → id ≠ b.stackAddr.allocation →
          st3.heap.lookup id = st.heap.lookup id := fun id hid hnr hns =>
        (hlu3 id hnr).trans ((hlu2 id hnr).trans ((hlu1 id hns).trans (hpresPG id hid hnr)))
      have hstack3 : StackRegion st3 b.stackAddr :=
        stackRegion_of_lookup_eq hstack1 ((hlu3 _ (Ne.symm hrel.regsStackDisj)).trans (hlu2 _ (Ne.symm hrel.regsStackDisj)))
      have hreg_other : ∀ r, r ≠ 0 → r ≠ 1 → r ≠ 2 →
          Memory.load st3 (regPtr b r) = Memory.load st (regPtr b r) := fun r h0 h1 h2 => by
        have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
        rw [hothReg3 r h0, hothReg2 r h1,
          Memory.load_eq_of_lookup stG st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (hlu1 _ hrel.regsStackDisj),
          hothRegG r h2, Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * r⟩ (ctx.hpresP _ hregs_lt)]
      let newStack : Stack := ⟨pushVal :: e.stack.val, by simp [STACK_LIMIT]; omega⟩
      have hgas3 : Memory.load st3 (regPtr b regGas) = .ok (u64Val (e.gas - 2)) := by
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
            Memory.load_eq_of_lookup st stG true false u256Ty ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - j)⟩
              (hpresPG _ hstack_lt (Ne.symm hrel.regsStackDisj))]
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
          .ok (.next { e with stack := newStack, gas := e.gas - 2, pc := e.pc + 1 }) := by
        rw [hstep_rf, ethlib_readFrame_eq]; simp [hgas, hsp_lt1024, newStack, hpushVal_eq, Functor.map, Except.map]
      refine ⟨0, Memory.cleanupReusing st.nextId st3, by decide, ?_, ?_⟩
      · rw [stepCtrl_after129_eq]
        apply mc_block
        apply mc_call (mapM_eval2
          (ref_local_eval ctx.he1 (ptr_val_valid true true u64Ty b.regsAddr))
          (ref_const_eval (v := .scalar (.int false 64 2)) (by decide))) hstepsG (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 146 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 147 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1024 < 2 ^ 64)))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 152 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_cast_nat_eval (op := .local 15)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, ctx.he15, u64Val])) (u64_scalar_valid hsp_lt))
          (by omega)) (u64_val_hasType hsp_lt)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, ctx.he9]) (ptr_val_valid _ _ _ _)) hlrS_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 158 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hsp_lt)) helpSt) (ptr_val_hasType _ _ _ _)
        apply mc_trans hsteps160
        rw [stepCtrl_after160_eq]
        apply mc_bind (prim_store_eval (ref_local_eval h160_159 (ptr_val_valid _ _ _ _))
          (ref_local_eval h160_160 (u256_val_valid pushVal)) hstoreVal) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h160_6]) (ptr_val_valid _ _ _ _)) hlrR_1) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 179 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) helpSp1) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h160_15, u64Val])) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 181 _) (u64_val_valid (by omega))) hstoreSp) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h160_6]) (ptr_val_valid _ _ _ _)) hlrR_2) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 183 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) helpPc2) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 184 _) (ptr_val_valid _ _ _ _)) hloadPc2) (u64_val_hasType hpc_lt)
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega))
          (u64_val_hasType (by omega))
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 186 _) (u64_val_valid (by omega))) hstorePc) unit_val_hasType
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
      · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
        exact ⟨_, hstep_ok, hrelAfter⟩
  · -- Out of gas
    have hok_f : decide (2 ≤ e.gas) = false := decide_eq_false hgas
    rw [hok_f] at hstepsG
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
      rw [hstep_rf, ethlib_readFrame_eq]; simp [hgas, Functor.map, Except.map]
    let after := Memory.cleanupReusing st.nextId stG
    have hgas0_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
        (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; simpa [hgas, regGas] using hgasG
    refine ⟨4, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by decide) hgas0_after⟩
    rw [stepCtrl_after129_eq]
    apply mc_block
    apply mc_call (mapM_eval2
      (ref_local_eval ctx.he1 (ptr_val_valid true true u64Ty b.regsAddr))
      (ref_const_eval (v := .scalar (.int false 64 2)) (by decide))) hstepsG (bool_val_hasType false)
    apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 146 _) (bool_val_valid false))) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 147 _) (bool_val_valid true))
    exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Top-level contract for `FunctionId.fn_stepControlFlow` (id 16) -/

theorem call_stepControlFlow (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hop_range : 86 ≤ op ∧ op ≤ 91) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_stepControlFlow
          [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr,
           .pointer (bytePtrTy false) b.validJdAddr] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt : op < 256 := by omega
  let args : List Value :=
    [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr,
     .pointer (bytePtrTy false) b.validJdAddr]
  obtain ⟨envP, stP, hstart, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS, hlrJ,
      he0, he1, he6, he9, he12, he15⟩ := mc_ctrl_prologue hrel hop_lt
  let env16 := (envP.set 17 (.scalar (.bool false))).set 16 (.scalar .unit)
  let env65 := (env16.set 66 (.scalar (.bool false))).set 65 (.scalar .unit)
  let env129 := (env65.set 130 (.scalar (.bool false))).set 129 (.scalar .unit)
  have hskip16 : op ≠ 86 →
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_afterPrologue, envP, stP, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after16, env16, stP, []⟩⟩, [], .reuse⟩) := by
    intro hne
    rw [stepCtrl_afterPrologue_eq]; apply mc_block
    dsimp only [stepCtrl_blk16_body, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 86 < 256)))
      (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self envP 17 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _
  have hskip65 : op ≠ 87 →
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after16, env16, stP, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after65, env65, stP, []⟩⟩, [], .reuse⟩) := by
    intro hne
    rw [stepCtrl_after16_eq]; apply mc_block
    dsimp only [stepCtrl_blk65_body, stepCtrl_after16, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env16, env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 87 < 256)))
      (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self env16 66 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _
  have hskip129 : op ≠ 91 →
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after65, env65, stP, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨stepCtrl_after129, env129, stP, []⟩⟩, [], .reuse⟩) := by
    intro hne
    rw [stepCtrl_after65_eq]; apply mc_block
    dsimp only [stepCtrl_blk129_body, stepCtrl_after65, stepCtrl_after16, stepCtrl_afterPrologue, Generated.fn_stepControlFlow]
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env65, env16, env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 91 < 256)))
      (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self env65 130 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _
  have hcases : op = 86 ∨ op = 87 ∨ op = 91 ∨ (op = 88 ∨ op = 89 ∨ op = 90) := by omega
  rcases hcases with rfl | rfl | rfl | hpmg
  · have hctx : CtrlCtx st stP b e envP 86 :=
      ⟨hop_eq, hop_lt, hpc, hrel, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS, hlrJ,
       he0, he1, he6, he9, he12, he15⟩
    obtain ⟨status, after, hlt, hsteps, hout⟩ := stepCtrl_jump (args := args) hctx
    exact ⟨status, after, hlt, mc_trans hstart hsteps, hout⟩
  · have hctx : CtrlCtx st stP b e env16 87 :=
      ⟨hop_eq, hop_lt, hpc, hrel, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS, hlrJ,
       by simp [env16, env_set_ne, he0], by simp [env16, env_set_ne, he1],
       by simp [env16, env_set_ne, he6], by simp [env16, env_set_ne, he9],
       by simp [env16, env_set_ne, he12], by simp [env16, env_set_ne, he15]⟩
    obtain ⟨status, after, hlt, hsteps, hout⟩ := stepCtrl_jumpi (args := args) hctx
    exact ⟨status, after, hlt, mc_trans hstart (mc_trans (hskip16 (by decide)) hsteps), hout⟩
  · have hctx : CtrlCtx st stP b e env65 91 :=
      ⟨hop_eq, hop_lt, hpc, hrel, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS, hlrJ,
       by simp [env65, env16, env_set_ne, he0], by simp [env65, env16, env_set_ne, he1],
       by simp [env65, env16, env_set_ne, he6], by simp [env65, env16, env_set_ne, he9],
       by simp [env65, env16, env_set_ne, he12], by simp [env65, env16, env_set_ne, he15]⟩
    obtain ⟨status, after, hlt, hsteps, hout⟩ := stepCtrl_jumpdest (args := args) hctx
    exact ⟨status, after, hlt,
      mc_trans hstart (mc_trans (hskip16 (by decide)) (mc_trans (hskip65 (by decide)) hsteps)), hout⟩
  · have hctx : CtrlCtx st stP b e env129 op :=
      ⟨hop_eq, hop_lt, hpc, hrel, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS, hlrJ,
       by simp [env129, env65, env16, env_set_ne, he0], by simp [env129, env65, env16, env_set_ne, he1],
       by simp [env129, env65, env16, env_set_ne, he6], by simp [env129, env65, env16, env_set_ne, he9],
       by simp [env129, env65, env16, env_set_ne, he12], by simp [env129, env65, env16, env_set_ne, he15]⟩
    obtain ⟨status, after, hlt, hsteps, hout⟩ := stepCtrl_pcMsizeGas (args := args) hctx hpmg
    exact ⟨status, after, hlt,
      mc_trans hstart (mc_trans (hskip16 (by omega)) (mc_trans (hskip65 (by omega)) (mc_trans (hskip129 (by omega)) hsteps))),
      hout⟩

end GuillotineEthLib.StepCtrl
