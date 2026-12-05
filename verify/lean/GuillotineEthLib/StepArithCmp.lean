/-
  GuillotineEthLib.StepArithCmp

  Verified `MemoryCallMachine.Steps` contracts (under `ResourcePolicy.reuse`)
  for the 3 pure arithmetic, comparison, and bitwise instruction dispatchers
  in `GuillotineZean.EvmStep.Generated.functions`:
    - `FunctionId.fn_stepArithBasic` (id 4)  : `0x01..0x07` (ADD, MUL, SUB, DIV, SDIV, MOD, SMOD)
    - `FunctionId.fn_stepArithExt`   (id 10) : `0x08..0x0b` (ADDMOD, MULMOD, EXP, SIGNEXTEND)
    - `FunctionId.fn_stepCmpBitwise` (id 13) : `0x10..0x1e` (LT..SAR, CLZ)

  Also exports reusable dispatcher combinators (`mc_twoPtr_prologue_seg`,
  `frameRel_of_regs_stack_update`, `stepOutcomeRel_error`, `ethlib_step_of_instruction`)
  shared with `StepStackCtrl` and `StepMemData`.
-/
import GuillotineEthLib.StepBase
import GuillotineEthLib.StepPureOpsA
import GuillotineEthLib.StepPureOpsB
import GuillotineEthLib.WordOps

namespace GuillotineEthLib.StepArithCmp

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryCallMachine
open Compiler.ZigAir.Memory.ByteArray
open GuillotineZean.EvmStep
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepPureOpsA
open GuillotineEthLib.StepPureOpsB
open EthLib.Base (U256 byteAt)
open EthLib.Execution.Evm

set_option maxHeartbeats 2400000

/-! ## Additional scalar `MemoryAir.Prim.eval` helpers -/

theorem prim_inRanges_u8_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {op lo hi : Nat}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 8 op)) :
    (MemoryAir.Prim.scalar (.inRanges ref [(lo, hi)])).eval args env st =
      (.ok (.scalar (.bool (decide (lo ≤ op ∧ op ≤ hi)))), st) := by
  apply prim_scalar_eval
  simp [Scalar.Prim.eval, hr, bind, Except.bind]

theorem prim_u256_add_wrap_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {a b : U256}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 a.toNat))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 b.toNat)) :
    (MemoryAir.Prim.scalar (.arithmetic .add .wrapping l r)).eval args env st = (.ok (u256Val (a + b)), st) :=
  prim_scalar_eval (scalar_arith_eval (op := .add) (mode := .wrapping) hl hr
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_add_int_mod]))

theorem s256_scalar_valid (x : U256) :
    (Scalar.Value.int true 256 (U256.toSigned x)).valid = true := by
  have hx := x.isLt
  unfold Scalar.Value.valid Scalar.Ty.contains Scalar.Ty.lower Scalar.Ty.upper U256.toSigned
  simp only [decide_eq_true_eq]
  split
  · constructor <;> omega
  · constructor <;> omega

theorem s256_val_hasType (x : U256) :
    (Value.scalar (.int true 256 (U256.toSigned x))).hasType (.scalar (.int true 256)) = true :=
  mem_scalar_hasType (by simp [Scalar.Value.hasType, Scalar.Value.type, s256_scalar_valid x])

theorem prim_bitcast_s256_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {x : U256}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 x.toNat)) :
    (MemoryAir.Prim.scalar (.cast .bitcast (.int true 256) ref)).eval args env st =
      (.ok (.scalar (.int true 256 (U256.toSigned x))), st) := by
  apply prim_scalar_eval
  have hlt := x.isLt
  have hnorm : Scalar.normalize true 256 (x.toNat : Int) = U256.toSigned x := by
    unfold Scalar.normalize U256.toSigned
    dsimp only
    rw [Int.emod_eq_of_lt (by omega) (by omega)]
    by_cases hneg : x.toNat < 2 ^ 255
    · simp only [hneg, ↓reduceIte, Bool.true_and, decide_eq_true_eq]
      split
      · omega
      · rfl
    · simp only [hneg, ↓reduceIte, Bool.true_and, decide_eq_true_eq]
      split
      · rfl
      · omega
  simp [Scalar.Prim.eval, hr, bind, Except.bind, Scalar.integer, hnorm]

theorem prim_cmp_s256_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {op : Scalar.Comparison} {l r : Scalar.Ref} {a b : Int} {res : Bool}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int true 256 a))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int true 256 b))
    (hres : op.eval a b = res) :
    (MemoryAir.Prim.scalar (.comparison op l r)).eval args env st = (.ok (.scalar (.bool res)), st) := by
  apply prim_scalar_eval
  exact scalar_cmp_eval hl hr hres

/-! ## `EthLib.Execution.Evm.step .fusaka` unfolding & pure-op characterization -/

theorem ethlib_step_of_instruction {e : Evm .fusaka Nat} {op : Op}
    {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (hpc : e.pc < e.code.size)
    (hop : Op.ofByte .fusaka (byteAt e.code e.pc) = some op)
    (hinst : instruction .fusaka op = some run) :
    EthLib.Execution.Evm.step .fusaka e = .next <$> run e := by
  unfold EthLib.Execution.Evm.step
  have hbyte : e.code[e.pc] = byteAt e.code e.pc := by
    simp [EthLib.Base.byteAt, hpc]
  simp only [hpc, ↓reduceDIte, hbyte, hop, hinst]

theorem ethlib_step_of_stackOnly {e : Evm .fusaka Nat} {op : Op}
    {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (hpc : e.pc < e.code.size)
    (hop : Op.ofByte .fusaka (byteAt e.code e.pc) = some op)
    (hso : stackOnlyStep .fusaka op = some run) :
    EthLib.Execution.Evm.step .fusaka e = .next <$> run e :=
  ethlib_step_of_instruction hpc hop (by simp [instruction, hso, HOrElse.hOrElse, OrElse.orElse, Option.orElse])

theorem ethlib_chargeGas_nat (e : Evm .fusaka Nat) (cost : Nat) :
    EthLib.Execution.Evm.chargeGas e cost =
      if cost ≤ e.gas then .ok { e with gas := e.gas - cost } else .error .outOfGas := by
  unfold EthLib.Execution.Evm.chargeGas
  change (do let g ← (if e.gas < cost then Except.error EvmError.outOfGas else Except.ok (e.gas - cost)); return { e with gas := g }) = _
  by_cases hle : cost ≤ e.gas
  · have hnotlt : ¬ e.gas < cost := by omega
    simp [hle, hnotlt, bind, Except.bind, pure, Except.pure]
  · have hlt : e.gas < cost := by omega
    simp [hle, hlt, bind, Except.bind, pure, Except.pure]

theorem ethlib_unaryOp_lt1 (cost : Nat) (f : U256 → U256) (e : Evm .fusaka Nat)
    (hsp : e.stack.val.length < 1) :
    unaryOp cost f e = .error .stackUnderflow := by
  unfold unaryOp popWord
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ _ => simp at hsp

theorem ethlib_unaryOp_ge1 (cost : Nat) (f : U256 → U256) (e : Evm .fusaka Nat)
    (hsp : 1 ≤ e.stack.val.length) :
    let x := e.stack.val[0]'(by omega)
    let rest := e.stack.val.tail
    let newStack : Stack := ⟨f x :: rest, by
      have hp := e.stack.property
      dsimp only [rest]
      cases h : e.stack.val with
      | nil => simp [h] at hsp
      | cons a tl => simp [h] at hp ⊢; exact hp⟩
    unaryOp cost f e =
      if cost ≤ e.gas then .ok { e with stack := newStack, gas := e.gas - cost, pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons x rest =>
    dsimp only
    unfold unaryOp popWord pushWord EthLib.Execution.Evm.advance
    have hpop : Stack.pop ⟨x :: rest, hlen⟩ = .ok (x, ⟨rest, Nat.le_of_succ_le hlen⟩) := rfl
    simp only [hpop, bind, Except.bind, pure, Except.pure, ethlib_chargeGas_nat]
    by_cases hle : cost ≤ gas
    · simp only [hle, ↓reduceIte, Stack.push]
      have hlt : ¬ (rest.length ≥ STACK_LIMIT) := by
        simp [List.length_cons, STACK_LIMIT] at hlen ⊢; omega
      have hne : rest.length ≠ STACK_LIMIT := by
        simp [List.length_cons, STACK_LIMIT] at hlen ⊢; omega
      simp [hlt, hne, bind, Except.bind, pure, Except.pure]
    · simp [hle]

theorem ethlib_binaryOp_lt2 (cost : Nat) (f : U256 → U256 → U256) (e : Evm .fusaka Nat)
    (hsp : e.stack.val.length < 2) :
    binaryOp cost f e = .error .stackUnderflow := by
  unfold binaryOp popWord
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons x rest =>
    cases rest with
    | nil => rfl
    | cons _ _ => simp at hsp; omega

theorem ethlib_binaryOp_ge2 (cost : Nat) (f : U256 → U256 → U256) (e : Evm .fusaka Nat)
    (hsp : 2 ≤ e.stack.val.length) :
    let x := e.stack.val[0]'(by omega)
    let y := e.stack.val[1]'(by omega)
    let rest := e.stack.val.drop 2
    let newStack : Stack := ⟨f x y :: rest, by
      have hp := e.stack.property
      simp only [rest, List.length_cons, List.length_drop]; omega⟩
    binaryOp cost f e =
      if cost ≤ e.gas then .ok { e with stack := newStack, gas := e.gas - cost, pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons x r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons y rest =>
      dsimp only
      unfold binaryOp popWord pushWord EthLib.Execution.Evm.advance
      simp only [Stack.pop, bind, Except.bind, pure, Except.pure, ethlib_chargeGas_nat]
      by_cases hle : cost ≤ gas
      · simp only [hle, ↓reduceIte, Stack.push]
        have hlt : ¬ (rest.length ≥ STACK_LIMIT) := by
          simp [List.length_cons, STACK_LIMIT] at hlen ⊢; omega
        have hne : rest.length ≠ STACK_LIMIT := by
          simp [List.length_cons, STACK_LIMIT] at hlen ⊢; omega
        simp [hlt, hne, bind, Except.bind, pure, Except.pure]
      · simp [hle]

theorem ethlib_expStep_lt2 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 2) :
    expStep .fusaka e = .error .stackUnderflow := by
  unfold expStep popWord
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons x rest =>
    cases rest with
    | nil => rfl
    | cons _ _ => simp at hsp; omega

theorem ethlib_expStep_ge2 (e : Evm .fusaka Nat) (hsp : 2 ≤ e.stack.val.length) :
    let base := e.stack.val[0]'(by omega)
    let exp := e.stack.val[1]'(by omega)
    let cost := 10 + 50 * exponentBytes exp
    let rest := e.stack.val.drop 2
    let newStack : Stack := ⟨EthLib.Execution.Evm.exp base exp :: rest, by
      have hp := e.stack.property
      simp only [rest, List.length_cons, List.length_drop]; omega⟩
    expStep .fusaka e =
      if cost ≤ e.gas then .ok { e with stack := newStack, gas := e.gas - cost, pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons base r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons exp rest =>
      dsimp only
      unfold expStep popWord pushWord EthLib.Execution.Evm.advance
      have hcost_def : GasCosts.OPCODE_EXP_BASE + (gasSchedule .fusaka).OPCODE_EXP_PER_BYTE * exponentBytes exp =
          10 + 50 * exponentBytes exp := rfl
      simp only [Stack.pop, bind, Except.bind, pure, Except.pure, ethlib_chargeGas_nat, hcost_def]
      by_cases hle : 10 + 50 * exponentBytes exp ≤ gas
      · simp only [hle, ↓reduceIte, Stack.push]
        have hlt : ¬ (rest.length ≥ STACK_LIMIT) := by
          simp [List.length_cons, STACK_LIMIT] at hlen ⊢; omega
        have hne : rest.length ≠ STACK_LIMIT := by
          simp [List.length_cons, STACK_LIMIT] at hlen ⊢; omega
        simp [hle, hlt, hne, bind, Except.bind, pure, Except.pure]
      · simp [hle]

theorem ethlib_ternaryOp_lt3 (cost : Nat) (f : U256 → U256 → U256 → U256) (e : Evm .fusaka Nat)
    (hsp : e.stack.val.length < 3) :
    ternaryOp cost f e = .error .stackUnderflow := by
  unfold ternaryOp popWord
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons x r1 =>
    cases r1 with
    | nil => rfl
    | cons y r2 =>
      cases r2 with
      | nil => rfl
      | cons _ _ => simp at hsp; omega

theorem ethlib_ternaryOp_ge3 (cost : Nat) (f : U256 → U256 → U256 → U256) (e : Evm .fusaka Nat)
    (hsp : 3 ≤ e.stack.val.length) :
    let x := e.stack.val[0]'(by omega)
    let y := e.stack.val[1]'(by omega)
    let z := e.stack.val[2]'(by omega)
    let rest := e.stack.val.drop 3
    let newStack : Stack := ⟨f x y z :: rest, by
      have hp := e.stack.property
      simp only [rest, List.length_cons, List.length_drop]; omega⟩
    ternaryOp cost f e =
      if cost ≤ e.gas then .ok { e with stack := newStack, gas := e.gas - cost, pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons x r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons y r2 =>
      cases r2 with
      | nil => simp at hsp
      | cons z rest =>
        dsimp only
        unfold ternaryOp popWord pushWord EthLib.Execution.Evm.advance
        simp only [Stack.pop, bind, Except.bind, pure, Except.pure, ethlib_chargeGas_nat]
        by_cases hle : cost ≤ gas
        · simp only [hle, ↓reduceIte, Stack.push]
          have hlt : ¬ (rest.length ≥ STACK_LIMIT) := by
            simp [List.length_cons, STACK_LIMIT] at hlen ⊢; omega
          have hne : rest.length ≠ STACK_LIMIT := by
            simp [List.length_cons, STACK_LIMIT] at hlen ⊢; omega
          simp [hlt, hne, bind, Except.bind, pure, Except.pure]
        · simp [hle]

/-! ## `StepOutcomeRel` & `FrameRel` builders -/

theorem stepOutcomeRel_error {st after : State} {b : FrameBuffers} {status H : Nat}
    {e : Evm .fusaka Nat} {err : EvmError}
    (h0 : status ≠ statusRunning) (h1 : status ≠ statusStop) (h2 : status ≠ statusRet)
    (h3 : status ≠ statusRevert) (h10 : status ≠ statusHostOp) (h11 : status ≠ statusMemCapExceeded)
    (hstep : EthLib.Execution.Evm.step .fusaka e = .error err)
    (hnoabort : ¬ err.aborts)
    (hgas0 : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)))
    (hmatch : ExceptionalStatusMatches status err := by rfl) :
    StepOutcomeRel st after b status e H := by
  unfold StepOutcomeRel
  simp only [h0, h1, h2, h3, h10, h11, ↓reduceIte]
  exact ⟨⟨err, hstep, hnoabort, hmatch⟩, hgas0⟩

theorem frameRel_of_regs_stack_update {st stEnd : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {newStack : Stack} {newGas newPc H : Nat}
    (hrel : FrameRel st b e H)
    (hvalEnd : stEnd.valid = true)
    (hbEnd : HeapBoundedBy stEnd.heap st.nextId st.nextAddress)
    (hregsEnd : RegsRegion stEnd b.regsAddr)
    (hstackEnd : StackRegion stEnd b.stackAddr)
    (hpcBound : newPc < 2 ^ 32) (hgasBound : newGas < 2 ^ 64)
    (hotherAlloc : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → id ≠ b.stackAddr.allocation →
      stEnd.heap.lookup id = st.heap.lookup id)
    (hpcEq : Memory.load stEnd (regPtr b regPc) = .ok (u64Val newPc))
    (hspEq : Memory.load stEnd (regPtr b regSp) = .ok (u64Val newStack.val.length))
    (hgasEq : Memory.load stEnd (regPtr b regGas) = .ok (u64Val newGas))
    (hmemLenEq : Memory.load stEnd (regPtr b regMemLen) = .ok (u64Val e.memory.size))
    (hmemCapEq : Memory.load stEnd (regPtr b regMemCap) = .ok (u64Val b.memCap))
    (hcodeLenEq : Memory.load stEnd (regPtr b regCodeLen) = .ok (u64Val e.code.size))
    (hcdLenEq : Memory.load stEnd (regPtr b regCalldataLen) = .ok (u64Val e.message.data.size))
    (hrdLenEq : Memory.load stEnd (regPtr b regReturndataLen) = .ok (u64Val e.returnData.size))
    (hstackEq : ∀ i (hi : i < newStack.val.length),
      Memory.load stEnd (stackPtr b (newStack.val.length - 1 - i)) = .ok (u256Val (newStack.val[i])))
    (hH : H ≤ 4096 := by decide) :
    FrameRel (Memory.cleanupReusing st.nextId stEnd) b
      { e with stack := newStack, gas := newGas, pc := newPc } H := by
  let after := Memory.cleanupReusing st.nextId stEnd
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hcode_lt : b.codeAddr.allocation < st.nextId := byteRegion_alloc_lt hrel.stateValid hrel.codeReg
  have hjd_lt : b.validJdAddr.allocation < st.nextId := byteRegion_alloc_lt hrel.stateValid hrel.jdReg
  have hcd_lt : b.calldataAddr.allocation < st.nextId := byteRegion_alloc_lt hrel.stateValid hrel.calldataReg
  have hrd_lt : b.returndataAddr.allocation < st.nextId := byteRegion_alloc_lt hrel.stateValid hrel.returndataReg
  have hlu_regs : after.heap.lookup b.regsAddr.allocation = stEnd.heap.lookup b.regsAddr.allocation :=
    cleanupReusing_lookup_lt stEnd st.nextId _ hregs_lt
  have hlu_stack : after.heap.lookup b.stackAddr.allocation = stEnd.heap.lookup b.stackAddr.allocation :=
    cleanupReusing_lookup_lt stEnd st.nextId _ hstack_lt
  have hlu_mem : after.heap.lookup b.memAddr.allocation = st.heap.lookup b.memAddr.allocation :=
    (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt).trans
      (hotherAlloc _ hmem_lt (Ne.symm hrel.regsMemDisj) (Ne.symm hrel.stackMemDisj))
  have hlu_code : after.heap.lookup b.codeAddr.allocation = st.heap.lookup b.codeAddr.allocation :=
    (cleanupReusing_lookup_lt stEnd st.nextId _ hcode_lt).trans
      (hotherAlloc _ hcode_lt (Ne.symm hrel.regsReadonlyDisj.1) (Ne.symm hrel.stackReadonlyDisj.1))
  have hlu_jd : after.heap.lookup b.validJdAddr.allocation = st.heap.lookup b.validJdAddr.allocation :=
    (cleanupReusing_lookup_lt stEnd st.nextId _ hjd_lt).trans
      (hotherAlloc _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1) (Ne.symm hrel.stackReadonlyDisj.2.1))
  have hlu_cd : after.heap.lookup b.calldataAddr.allocation = st.heap.lookup b.calldataAddr.allocation :=
    (cleanupReusing_lookup_lt stEnd st.nextId _ hcd_lt).trans
      (hotherAlloc _ hcd_lt (Ne.symm hrel.regsReadonlyDisj.2.2.1) (Ne.symm hrel.stackReadonlyDisj.2.2.1))
  have hlu_rd : after.heap.lookup b.returndataAddr.allocation = st.heap.lookup b.returndataAddr.allocation :=
    (cleanupReusing_lookup_lt stEnd st.nextId _ hrd_lt).trans
      (hotherAlloc _ hrd_lt (Ne.symm hrel.regsReadonlyDisj.2.2.2) (Ne.symm hrel.stackReadonlyDisj.2.2.2))
  have hna_le : after.nextAddress ≤ max 8 st.nextAddress := cleanupReusing_nextAddress_le hbEnd
  have hlimit_gt : 8 + H < Memory.addressLimit := by
    have hlim : Memory.addressLimit = 2 ^ 64 := rfl; omega
  have hreg_load : ∀ i, Memory.load after (regPtr b i) = Memory.load stEnd (regPtr b i) := fun i =>
    Memory.load_eq_of_lookup stEnd after true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * i⟩ hlu_regs
  exact
    { stateValid := Memory.cleanupReusing_valid stEnd st.nextId hvalEnd
    , addrPos := cleanupReusing_nextAddress_pos st.nextId stEnd
    , addrHeadroom := by
        have hr := hrel.addrHeadroom
        dsimp only [after] at hna_le
        rcases Nat.le_total 8 st.nextAddress with h | h
        · rw [Nat.max_eq_right h] at hna_le; omega
        · rw [Nat.max_eq_left h] at hna_le; omega
    , running := hrel.running
    , noError := hrel.noError
    , noOutput := hrel.noOutput
    , pcBound := hpcBound
    , gasBound := hgasBound
    , memAligned := hrel.memAligned
    , memLeCap := hrel.memLeCap
    , memCapAligned := hrel.memCapAligned
    , memCapLimit := hrel.memCapLimit
    , codeBound := hrel.codeBound
    , calldataBound := hrel.calldataBound
    , returndataBound := hrel.returndataBound
    , regsReg := regsRegion_of_lookup_eq hregsEnd hlu_regs
    , stackReg := stackRegion_of_lookup_eq hstackEnd hlu_stack
    , memReg := byteRegion_of_lookup_eq hrel.memReg hlu_mem
    , codeReg := byteRegion_of_lookup_eq hrel.codeReg hlu_code
    , jdReg := byteRegion_of_lookup_eq hrel.jdReg hlu_jd
    , calldataReg := byteRegion_of_lookup_eq hrel.calldataReg hlu_cd
    , returndataReg := byteRegion_of_lookup_eq hrel.returndataReg hlu_rd
    , regsStackDisj := hrel.regsStackDisj
    , regsMemDisj := hrel.regsMemDisj
    , stackMemDisj := hrel.stackMemDisj
    , regsReadonlyDisj := hrel.regsReadonlyDisj
    , stackReadonlyDisj := hrel.stackReadonlyDisj
    , memReadonlyDisj := hrel.memReadonlyDisj
    , pcEq := by rw [hreg_load]; exact hpcEq
    , spEq := by rw [hreg_load]; exact hspEq
    , gasEq := by rw [hreg_load]; exact hgasEq
    , memLenEq := by rw [hreg_load]; exact hmemLenEq
    , memCapEq := by rw [hreg_load]; exact hmemCapEq
    , codeLenEq := by rw [hreg_load]; exact hcodeLenEq
    , calldataLenEq := by rw [hreg_load]; exact hcdLenEq
    , returndataLenEq := by rw [hreg_load]; exact hrdLenEq
    , stackEq := fun i hi => by
        dsimp only [stackPtr]
        rw [Memory.load_eq_of_lookup stEnd after true false u256Ty
          ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * (newStack.val.length - 1 - i)⟩ hlu_stack]
        exact hstackEq i hi
    , memEq := fun i hi => by
        dsimp only [memBytePtr]
        rw [Memory.load_eq_of_lookup st after true false u8Ty ⟨b.memAddr.allocation, b.memAddr.offset + i⟩ hlu_mem]
        exact hrel.memEq i hi
    , jdConsistent := hrel.jdConsistent
    , codeEq := fun i hi => by
        dsimp only [codeBytePtr]
        rw [Memory.load_eq_of_lookup st after false false u8Ty ⟨b.codeAddr.allocation, b.codeAddr.offset + i⟩ hlu_code]
        exact hrel.codeEq i hi
    , jdEq := fun i hi => by
        dsimp only [jdBytePtr]
        rw [Memory.load_eq_of_lookup st after false false u8Ty ⟨b.validJdAddr.allocation, b.validJdAddr.offset + i⟩ hlu_jd]
        exact hrel.jdEq i hi
    , calldataEq := fun i hi => by
        dsimp only [calldataBytePtr]
        rw [Memory.load_eq_of_lookup st after false false u8Ty ⟨b.calldataAddr.allocation, b.calldataAddr.offset + i⟩ hlu_cd]
        exact hrel.calldataEq i hi
    , returndataEq := fun i hi => by
        dsimp only [returndataBytePtr]
        rw [Memory.load_eq_of_lookup st after false false u8Ty ⟨b.returndataAddr.allocation, b.returndataAddr.offset + i⟩ hlu_rd]
        exact hrel.returndataEq i hi }

/-! ## Shared 2-pointer-slot dispatcher prologue (binds 0..11) -/

/-- Executes the identical 12-bind prologue of `fn_stepArithBasic`, `fn_stepArithExt`,
    and `fn_stepCmpBitwise` (allocating local pointer slots for `regs` and `stack` and
    loading `sp = regs[1]`). -/
theorem mc_twoPtr_prologue_seg {prog : Program} {retTy : Ty} {st : State} {b : FrameBuffers}
    {e : Evm .fusaka Nat} {op : Nat} {rest : Code}
    (hrel : FrameRel st b e 3072) (hop : op < 256) :
    let args : List Value := [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr]
    ∃ env11 stP,
      Steps prog
        (.suspended ⟨⟨retTy, st.nextId, args, ⟨
          .bind 0 u8Ty (.memory (.argument 0)) <|
          .bind 1 regsPtrTy (.memory (.argument 1)) <|
          .bind 2 stackPtrTy (.memory (.argument 2)) <|
          .bind 3 (.pointer true false regsPtrTy) (.memory (.alloc regsPtrTy)) <|
          .bind 4 (.scalar .unit) (.memory (.store (.local 3) (.local 1))) <|
          .bind 5 (.pointer false false regsPtrTy) (.memory (.pointerCast (.pointer false false regsPtrTy) (.local 3))) <|
          .bind 6 (.pointer true false stackPtrTy) (.memory (.alloc stackPtrTy)) <|
          .bind 7 (.scalar .unit) (.memory (.store (.local 6) (.local 2))) <|
          .bind 8 (.pointer false false stackPtrTy) (.memory (.pointerCast (.pointer false false stackPtrTy) (.local 6))) <|
          .bind 9 regsPtrTy (.memory (.load (.local 5))) <|
          .bind 10 (.pointer true false u64Ty) (.memory (.elementPointer (.local 9) (.constant (.scalar (.int false 64 1))))) <|
          .bind 11 u64Ty (.memory (.load (.local 10))) <|
          rest, fun _ => none, st, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨retTy, st.nextId, args, ⟨rest, env11, stP, []⟩⟩, [], .reuse⟩) ∧
      stP.valid = true ∧
      0 < stP.nextAddress ∧
      stP.nextAddress ≤ st.nextAddress + 32 ∧
      stP.nextId = st.nextId + 2 ∧
      HeapBoundedBy stP.heap st.nextId st.nextAddress ∧
      (∀ id < st.nextId, stP.heap.lookup id = st.heap.lookup id) ∧
      Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) ∧
      Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) ∧
      env11 0 = some (u8Val op) ∧
      env11 1 = some (.pointer regsPtrTy b.regsAddr) ∧
      env11 2 = some (.pointer stackPtrTy b.stackAddr) ∧
      env11 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
      env11 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
      env11 11 = some (u64Val e.stack.val.length) := by
  intro args
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by
    have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hb0 := heapBoundedBy_of_valid st hrel.stateValid
  obtain ⟨stA1, ha1, hvA1, hnidA1, hnaA1, hposA1, hluA1, hcA1, _⟩ :=
    alloc_word8_ok st regsPtrTy rfl hrel.stateValid hrel.addrPos (by have := hrel.addrHeadroom; omega)
  have hbA1 := heapBoundedBy_of_alloc hb0 (Nat.le_refl _) ha1
  obtain ⟨stS1, hs1, hvS1, hnidS1, hnaS1, _, hlr1, hluS1, hcS1, _⟩ :=
    store_word8_root_ok stA1 st.nextId regsPtrTy (.pointer regsPtrTy b.regsAddr) rfl hvA1
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) rfl hcA1
  have hbS1 := heapBoundedBy_of_store hbA1 hs1
  have hcast1 : Memory.pointerCast stS1 (.pointer false false regsPtrTy)
      (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩) =
      .ok (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) :=
    pointerCast_root_const rfl hvS1 (let ⟨c, h1, h2, _⟩ := hcS1; ⟨c, h1, h2⟩)
  have hnid1 : stS1.nextId = st.nextId + 1 := by omega
  obtain ⟨stA2, ha2, hvA2, hnidA2, hnaA2, hposA2, hluA2, hcA2, _⟩ :=
    alloc_word8_ok stS1 stackPtrTy rfl hvS1 (by omega) (by have := hrel.addrHeadroom; omega)
  have hbA2 := heapBoundedBy_of_alloc hbS1 (by omega) ha2
  rw [hnid1] at ha2 hnidA2 hluA2 hcA2
  obtain ⟨stS2, hs2, hvS2, hnidS2, hnaS2, _, hlr2, hluS2, hcS2, _⟩ :=
    store_word8_root_ok stA2 (st.nextId + 1) stackPtrTy (.pointer stackPtrTy b.stackAddr) rfl hvA2
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) rfl hcA2
  have hbS2 := heapBoundedBy_of_store hbA2 hs2
  have hcast2 : Memory.pointerCast stS2 (.pointer false false stackPtrTy)
      (.pointer (.pointer true false stackPtrTy) ⟨st.nextId + 1, 0⟩) =
      .ok (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) :=
    pointerCast_root_const rfl hvS2 (let ⟨c, h1, h2, _⟩ := hcS2; ⟨c, h1, h2⟩)
  have hpres_id1 : stS2.heap.lookup st.nextId = stS1.heap.lookup st.nextId :=
    (hluS2 st.nextId (by omega)).trans (hluA2 st.nextId (by omega))
  have hlr1_S2 : Memory.load stS2 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
      .ok (.pointer regsPtrTy b.regsAddr) :=
    (Memory.load_eq_of_lookup stS1 stS2 false false regsPtrTy ⟨st.nextId, 0⟩ hpres_id1).trans hlr1
  have hpres_all : ∀ id < st.nextId, stS2.heap.lookup id = st.heap.lookup id := fun id hid => by
    rw [hluS2 id (by omega), hluA2 id (by omega), hluS1 id (by omega), hluA1 id (by omega)]
  have hregs_S2 : RegsRegion stS2 b.regsAddr :=
    regsRegion_of_lookup_eq hrel.regsReg (hpres_all b.regsAddr.allocation hregs_lt)
  have help_sp : Memory.elementPointer stS2 (.pointer regsPtrTy b.regsAddr) 1 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
    regs_elementPointer hvS2 hregs_S2 (by decide)
  have hsp_S2 : Memory.load stS2 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) =
      .ok (u64Val e.stack.val.length) := by
    have h1 := Memory.load_eq_of_lookup st stS2 true false u64Ty ⟨b.regsAddr.allocation, 8 * 1⟩
      (hpres_all b.regsAddr.allocation hregs_lt)
    have hoff := hrel.regsReg.1
    have hsp := hrel.spEq
    simp only [regPtr, regSp, hoff, Nat.zero_add] at hsp
    exact h1.trans hsp
  let pSlotR : Value := .pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩
  let pSlotRc : Value := .pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩
  let pSlotS : Value := .pointer (.pointer true false stackPtrTy) ⟨st.nextId + 1, 0⟩
  let pSlotSc : Value := .pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (u8Val op)
  let env1 := env0.set 1 (.pointer regsPtrTy b.regsAddr)
  let env2 := env1.set 2 (.pointer stackPtrTy b.stackAddr)
  let env3 := env2.set 3 pSlotR
  let env4 := env3.set 4 (.scalar .unit)
  let env5 := env4.set 5 pSlotRc
  let env6 := env5.set 6 pSlotS
  let env7 := env6.set 7 (.scalar .unit)
  let env8 := env7.set 8 pSlotSc
  let env9 := env8.set 9 (.pointer regsPtrTy b.regsAddr)
  let env10 := env9.set 10 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)
  let env11 := env10.set 11 (u64Val e.stack.val.length)
  refine ⟨env11, stS2, ?_, hvS2, by omega, by omega, by omega, hbS2, hpres_all, hlr1_S2, hlr2,
    by simp [env11, env10, env9, env8, env7, env6, env5, env4, env3, env2, env1, env0, env_set_ne, env_set_self],
    by simp [env11, env10, env9, env8, env7, env6, env5, env4, env3, env2, env1, env_set_ne, env_set_self],
    by simp [env11, env10, env9, env8, env7, env6, env5, env4, env3, env2, env_set_ne, env_set_self],
    by simp [env11, env10, env9, env8, env7, env6, env5, pSlotRc, env_set_ne, env_set_self],
    by simp [env11, env10, env9, env8, pSlotSc, env_set_ne, env_set_self],
    env_set_self env10 11 _⟩
  apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u8_val_hasType hop)
  apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 2) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval ha1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env2 3 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env3, env2, env1, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hs1) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env4, env3, pSlotR, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval ha2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env5 6 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env6, env5, env4, env3, env2, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hs2) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env7, env6, pSlotS, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (by simp [env8, env7, env6, env5, pSlotRc, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlr1_S2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env8 9 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by decide : 1 < 2 ^ 64))) help_sp) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self env9 10 _) (ptr_val_valid _ _ _ _)) hsp_S2) (u64_val_hasType hsp_lt)
  exact Steps.refl _

/-! ## Helper: stack-word read & stack-pop+push commit segments -/

/-- Loads `stack[sp - d]` (which is `e.stack.val[d - 1]` in EthLib LIFO order) through
    the local stack-pointer slot (`local 8`). -/
theorem mc_read_stack_top_seg' {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {bSub bCast bLoadPtr bElp bLoadVal d : Nat} {slotSId : Nat}
    {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)} {next : Code}
    (hvalid : st.valid = true) (hstack : StackRegion st b.stackAddr)
    (hd_pos : 1 ≤ d) (hd_le : d ≤ e.stack.val.length)
    (hslotS : Memory.load st (.pointer (.pointer false false stackPtrTy) ⟨slotSId, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr))
    (hval_eq : Memory.load st (stackPtr b (e.stack.val.length - d)) = .ok (u256Val (e.stack.val[d - 1]'(by omega))))
    (hsp_env : env 11 = some (u64Val e.stack.val.length))
    (h8_env : env 8 = some (.pointer (.pointer false false stackPtrTy) ⟨slotSId, 0⟩))
    (hne8_sub : 8 ≠ bSub) (hne8_cast : 8 ≠ bCast) (hne_cl : bCast ≠ bLoadPtr) :
    ∃ env',
      Steps prog
        (.suspended ⟨⟨retTy, mark, args, ⟨
          .bind bSub u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 d))))) <|
          .bind bCast u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local bSub)))) <|
          .bind bLoadPtr stackPtrTy (.memory (.load (.local 8))) <|
          .bind bElp (.pointer true false u256Ty) (.memory (.elementPointer (.local bLoadPtr) (.local bCast))) <|
          .bind bLoadVal u256Ty (.memory (.load (.local bElp))) <|
          next, env, st, frames⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨retTy, mark, args, ⟨next, env', st, frames⟩⟩, [], .reuse⟩) ∧
      env' bLoadVal = some (u256Val (e.stack.val[d - 1]'(by omega))) ∧
      (∀ id, id ≠ bSub → id ≠ bCast → id ≠ bLoadPtr → id ≠ bElp → id ≠ bLoadVal → env' id = env id) := by
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hd_lt : d < 2 ^ 64 := by omega
  have hidx_lt : e.stack.val.length - d < 1024 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hidx_64 : e.stack.val.length - d < 2 ^ 64 := by omega
  have hsub : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 11) (.constant (.int false 64 d)))).eval args env st =
      (.ok (u64Val (e.stack.val.length - d)), st) :=
    prim_arith_unchecked_eval (op := .sub) (w := 64) (a := (e.stack.val.length : Nat)) (b := (d : Nat))
      (c := ((e.stack.val.length - d : Nat) : Int))
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using hsp_env)) (u64_scalar_valid hsp_lt))
      (scalar_ref_const_eval (u64_scalar_valid hd_lt))
      (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hidx_64)
  let e1 := env.set bSub (u64Val (e.stack.val.length - d))
  have hcast : (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local bSub))).eval args e1 st =
      (.ok (u64Val (e.stack.val.length - d)), st) :=
    prim_cast_unchecked_eval (m := 64) (x := (e.stack.val.length - d : Nat))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e1, u64Val, env_set_self])) (u64_scalar_valid hidx_64))
      (by omega) (by exact_mod_cast hidx_64)
  let e2 := e1.set bCast (u64Val (e.stack.val.length - d))
  have h8_e2 : e2 8 = some (.pointer (.pointer false false stackPtrTy) ⟨slotSId, 0⟩) := by
    dsimp only [e2, e1]; rw [env_set_ne _ _ _ _ hne8_cast, env_set_ne _ _ _ _ hne8_sub]; exact h8_env
  let e3 := e2.set bLoadPtr (.pointer stackPtrTy b.stackAddr)
  have help : Memory.elementPointer st (.pointer stackPtrTy b.stackAddr) (e.stack.val.length - d) =
      .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - d)⟩) :=
    stack_elementPointer hvalid hstack hidx_lt
  have hval_load : Memory.load st (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - d)⟩) =
      .ok (u256Val (e.stack.val[d - 1]'(by omega))) := by
    have hoff := hstack.1
    simpa [stackPtr, hoff] using hval_eq
  let e4 := e3.set bElp (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - d)⟩)
  let e5 := e4.set bLoadVal (u256Val (e.stack.val[d - 1]'(by omega)))
  refine ⟨e5, ?_, env_set_self e4 bLoadVal _,
    fun id h1 h2 h3 h4 h5 => by
      dsimp only [e5, e4, e3, e2, e1]
      rw [env_set_ne _ _ _ _ h5, env_set_ne _ _ _ _ h4, env_set_ne _ _ _ _ h3,
          env_set_ne _ _ _ _ h2, env_set_ne _ _ _ _ h1]⟩
  apply mc_bind hsub (u64_val_hasType hidx_64)
  apply mc_bind hcast (u64_val_hasType hidx_64)
  apply mc_bind (prim_load_eval (ref_local_eval h8_e2 (ptr_val_valid _ _ _ _)) hslotS) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self e2 bLoadPtr _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by rw [env_set_ne _ _ _ _ hne_cl]; exact env_set_self e1 bCast _) (u64_val_valid hidx_64)) help) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self e3 bElp _) (ptr_val_valid _ _ _ _)) hval_load) (u256_val_hasType _)
  exact Steps.refl _

/-- Commits a binary op's result (`stack[sp - 2] := res`, `regs[regSp] := sp - 1`,
    `regs[regPc] := pc + 1`, `return 0`) and returns `StepOutcomeRel`. -/
theorem mc_commit_bin_ret0 {st stCur : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {args : List Value} {env : MemoryAir.Env} {res : U256} {cost : Nat}
    {iSub1 iCast iLoadS iElpS iStoreS iLoadR1 iElpSp iSubSp iStoreSp iLoadR2 iElpPc iLoadPc iAddPc iStorePc resId : Nat}
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hsp : 2 ≤ e.stack.val.length) (hcost : cost ≤ e.gas)
    (hvalidCur : stCur.valid = true)
    (hbCur : HeapBoundedBy stCur.heap st.nextId st.nextAddress)
    (hregsCur : RegsRegion stCur b.regsAddr) (hstackCur : StackRegion stCur b.stackAddr)
    (hslotR : Memory.load stCur (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr))
    (hslotS : Memory.load stCur (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr))
    (hotherCur : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stCur.heap.lookup id = st.heap.lookup id)
    (hgasCur : Memory.load stCur (regPtr b regGas) = .ok (u64Val (e.gas - cost)))
    (hregOther : ∀ j, j ≠ regGas → Memory.load stCur (regPtr b j) = Memory.load st (regPtr b j))
    (henv5 : env 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩))
    (henv8 : env 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩))
    (henv11 : env 11 = some (u64Val e.stack.val.length))
    (henvRes : env resId = some (u256Val res))
    (hdisj :
      8 ≠ iSub1 ∧ 8 ≠ iCast ∧ iCast ≠ iLoadS ∧
      resId ≠ iSub1 ∧ resId ≠ iCast ∧ resId ≠ iLoadS ∧ resId ≠ iElpS ∧
      5 ≠ iSub1 ∧ 5 ≠ iCast ∧ 5 ≠ iLoadS ∧ 5 ≠ iElpS ∧ 5 ≠ iStoreS ∧
      11 ≠ iSub1 ∧ 11 ≠ iCast ∧ 11 ≠ iLoadS ∧ 11 ≠ iElpS ∧ 11 ≠ iStoreS ∧
      11 ≠ iLoadR1 ∧ 11 ≠ iElpSp ∧ iElpSp ≠ iSubSp ∧
      5 ≠ iLoadR1 ∧ 5 ≠ iElpSp ∧ 5 ≠ iSubSp ∧ 5 ≠ iStoreSp ∧
      iElpPc ≠ iLoadPc ∧ iElpPc ≠ iAddPc)
    (hstep : EthLib.Execution.Evm.step .fusaka e =
      .ok (.next { e with
        stack := ⟨res :: e.stack.val.drop 2, by have := e.stack.property; simp [List.length_drop] at this ⊢; omega⟩,
        gas := e.gas - cost, pc := e.pc + 1 })) :
    ∃ after,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨
          .bind iSub1 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) <|
          .bind iCast u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local iSub1)))) <|
          .bind iLoadS stackPtrTy (.memory (.load (.local 8))) <|
          .bind iElpS (.pointer true false u256Ty) (.memory (.elementPointer (.local iLoadS) (.local iCast))) <|
          .bind iStoreS (.scalar .unit) (.memory (.store (.local iElpS) (.local resId))) <|
          .bind iLoadR1 regsPtrTy (.memory (.load (.local 5))) <|
          .bind iElpSp (.pointer true false u64Ty) (.memory (.elementPointer (.local iLoadR1) (.constant (.scalar (.int false 64 1))))) <|
          .bind iSubSp u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 1))))) <|
          .bind iStoreSp (.scalar .unit) (.memory (.store (.local iElpSp) (.local iSubSp))) <|
          .bind iLoadR2 regsPtrTy (.memory (.load (.local 5))) <|
          .bind iElpPc (.pointer true false u64Ty) (.memory (.elementPointer (.local iLoadR2) (.constant (.scalar (.int false 64 0))))) <|
          .bind iLoadPc u64Ty (.memory (.load (.local iElpPc))) <|
          .bind iAddPc u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local iLoadPc) (.constant (.int false 64 1))))) <|
          .bind iStorePc (.scalar .unit) (.memory (.store (.local iElpPc) (.local iAddPc))) <|
          .ret (.constant (.scalar (.int false 8 0))), env, stCur, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val statusRunning)) after) ∧
      StepOutcomeRel st after b statusRunning e 3072 := by
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hsp_m2_lt : e.stack.val.length - 2 < 1024 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hsp_m2_64 : e.stack.val.length - 2 < 2 ^ 64 := by omega
  have hsp_m1_64 : e.stack.val.length - 1 < 2 ^ 64 := by omega
  have hpc_64 : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc1_32 : e.pc + 1 < 2 ^ 32 := by have := hrel.codeBound; omega
  have hpc1_64 : e.pc + 1 < 2 ^ 64 := by omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  -- 1. Store `res` at `stack[sp - 2]`
  have helpS : Memory.elementPointer stCur (.pointer stackPtrTy b.stackAddr) (e.stack.val.length - 2) =
      .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 2)⟩) :=
    stack_elementPointer hvalidCur hstackCur hsp_m2_lt
  obtain ⟨st1, hst1, hv1, _, _, hstack1, hst1_val, hst1_othS, hst1_othA⟩ :=
    stack_store_ok (w := res) hvalidCur hstackCur hsp_m2_lt
  have hb1 := heapBoundedBy_of_store hbCur hst1
  have hregs1 : RegsRegion st1 b.regsAddr :=
    regsRegion_of_lookup_eq hregsCur (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)
  have hslotR1 : Memory.load st1 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
    (Memory.load_eq_of_lookup stCur st1 false false regsPtrTy ⟨st.nextId, 0⟩ (hst1_othA st.nextId (by omega))).trans hslotR
  -- 2. Store `sp - 1` at `regs[1]`
  have helpSp : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 1 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
    regs_elementPointer hv1 hregs1 (by decide)
  obtain ⟨st2, hst2, hv2, _, _, hregs2, hsp2_val, hsp2_othR, hsp2_othA⟩ :=
    regs_store_ok hv1 hregs1 (i := regSp) (v := e.stack.val.length - 1) (by decide) hsp_m1_64
  have hb2 := heapBoundedBy_of_store hb1 hst2
  have hslotR2 : Memory.load st2 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
    (Memory.load_eq_of_lookup st1 st2 false false regsPtrTy ⟨st.nextId, 0⟩ (hsp2_othA st.nextId (by omega))).trans hslotR1
  -- 3. Load & store `pc + 1` at `regs[0]`
  have helpPc : Memory.elementPointer st2 (.pointer regsPtrTy b.regsAddr) 0 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
    regs_elementPointer hv2 hregs2 (by decide)
  have hpc_st2 : Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) = .ok (u64Val e.pc) := by
    have h1 := hsp2_othR regPc (by decide)
    have h2 := Memory.load_eq_of_lookup stCur st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩
      (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)
    have h3 := hregOther regPc (by decide)
    have hoff := hrel.regsReg.1
    have hpc0 := hrel.pcEq
    simp only [regPtr, regPc, hoff, Nat.zero_add] at h3 hpc0
    exact h1.trans (h2.trans (h3.trans hpc0))
  obtain ⟨st3, hst3, hv3, _, _, hregs3, hpc3_val, hpc3_othR, hpc3_othA⟩ :=
    regs_store_ok hv2 hregs2 (i := regPc) (v := e.pc + 1) (by decide) hpc1_64
  have hb3 := heapBoundedBy_of_store hb2 hst3
  -- Build `FrameRel` on `after := cleanupReusing st.nextId st3`
  let newStack : Stack := ⟨res :: e.stack.val.drop 2, by have := e.stack.property; simp [List.length_drop] at this ⊢; omega⟩
  have hnewLen : newStack.val.length = e.stack.val.length - 1 := by simp [newStack, List.length_drop]; omega
  have hstack3 : StackRegion st3 b.stackAddr :=
    stackRegion_of_lookup_eq hstack1
      ((hpc3_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj)).trans
       (hsp2_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj)))
  have hoffR := hrel.regsReg.1
  have hoffS := hrel.stackReg.1
  have hreg3_other : ∀ j, j ≠ regPc → j ≠ regSp → j ≠ regGas → Memory.load st3 (regPtr b j) = Memory.load st (regPtr b j) := by
    intro j hjp hjs hjg
    simp only [regPtr, hoffR, Nat.zero_add]
    rw [hpc3_othR j hjp, hsp2_othR j hjs,
      Memory.load_eq_of_lookup stCur st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * j⟩ (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)]
    simpa [regPtr, hoffR] using hregOther j hjg
  have hframe : FrameRel (Memory.cleanupReusing st.nextId st3) b { e with stack := newStack, gas := e.gas - cost, pc := e.pc + 1 } 3072 :=
    frameRel_of_regs_stack_update hrel hv3 hb3 hregs3 hstack3 hpc1_32 (by have := hrel.gasBound; omega)
      (fun id hid hneR hneS => by
        rw [hpc3_othA id hneR, hsp2_othA id hneR, hst1_othA id hneS, hotherCur id hid hneR])
      (by simpa [regPtr, regPc, hoffR] using hpc3_val)
      (by rw [hnewLen]; simp only [regPtr, regSp, hoffR, Nat.zero_add]; rw [hpc3_othR regSp (by decide)]; exact hsp2_val)
      (by simp only [regPtr, regGas, hoffR, Nat.zero_add]; rw [hpc3_othR regGas (by decide), hsp2_othR regGas (by decide),
            Memory.load_eq_of_lookup stCur st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)]
          simpa [regPtr, regGas, hoffR] using hgasCur)
      (by rw [hreg3_other regMemLen (by decide) (by decide) (by decide)]; exact hrel.memLenEq)
      (by rw [hreg3_other regMemCap (by decide) (by decide) (by decide)]; exact hrel.memCapEq)
      (by rw [hreg3_other regCodeLen (by decide) (by decide) (by decide)]; exact hrel.codeLenEq)
      (by rw [hreg3_other regCalldataLen (by decide) (by decide) (by decide)]; exact hrel.calldataLenEq)
      (by rw [hreg3_other regReturndataLen (by decide) (by decide) (by decide)]; exact hrel.returndataLenEq)
      (by
        intro i hi
        have hluS : st3.heap.lookup b.stackAddr.allocation = st1.heap.lookup b.stackAddr.allocation :=
          (hpc3_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj)).trans
            (hsp2_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj))
        simp only [stackPtr, hoffS, Nat.zero_add]
        rw [Memory.load_eq_of_lookup st1 st3 true false u256Ty ⟨b.stackAddr.allocation, 32 * (newStack.val.length - 1 - i)⟩ hluS]
        cases i with
        | zero =>
          have hidx : newStack.val.length - 1 - 0 = e.stack.val.length - 2 := by omega
          rw [hidx]; exact hst1_val
        | succ k =>
          have hidx : newStack.val.length - 1 - (k + 1) = e.stack.val.length - 1 - (k + 2) := by omega
          have hne : e.stack.val.length - 1 - (k + 2) ≠ e.stack.val.length - 2 := by omega
          rw [hidx, hst1_othS _ hne,
            Memory.load_eq_of_lookup st stCur true false u256Ty
              ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - (k + 2))⟩
              (hotherCur b.stackAddr.allocation hstack_lt (Ne.symm hrel.regsStackDisj))]
          have heq_elem : newStack.val[k + 1] = e.stack.val[k + 2]'(by omega) := by
            have h2k : 2 + k = k + 2 := by omega
            simp only [newStack, List.getElem_cons_succ, List.getElem_drop, h2k]
          rw [heq_elem]
          simpa [stackPtr, hoffS] using hrel.stackEq (k + 2) (by omega))
  refine ⟨Memory.cleanupReusing st.nextId st3, ?_, by unfold StepOutcomeRel; simp only [↓reduceIte]; exact ⟨_, hstep, hframe⟩⟩
  -- Execute the 14 binds + ret 0
  have hsub1 : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 11) (.constant (.int false 64 2)))).eval args env stCur =
      (.ok (u64Val (e.stack.val.length - 2)), stCur) :=
    prim_arith_unchecked_eval (op := .sub) (w := 64) (a := (e.stack.val.length : Nat)) (b := (2 : Nat))
      (c := ((e.stack.val.length - 2 : Nat) : Int))
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using henv11)) (u64_scalar_valid hsp_lt))
      (scalar_ref_const_eval (u64_scalar_valid (by decide)))
      (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hsp_m2_64)
  let e1 := env.set iSub1 (u64Val (e.stack.val.length - 2))
  have hcast1 : (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local iSub1))).eval args e1 stCur =
      (.ok (u64Val (e.stack.val.length - 2)), stCur) :=
    prim_cast_unchecked_eval (m := 64) (x := (e.stack.val.length - 2 : Nat))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e1, u64Val, env_set_self])) (u64_scalar_valid hsp_m2_64))
      (by omega) (by exact_mod_cast hsp_m2_64)
  let e2 := e1.set iCast (u64Val (e.stack.val.length - 2))
  let e3 := e2.set iLoadS (.pointer stackPtrTy b.stackAddr)
  let e4 := e3.set iElpS (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 2)⟩)
  let e5 := e4.set iStoreS (.scalar .unit)
  let e6 := e5.set iLoadR1 (.pointer regsPtrTy b.regsAddr)
  let e7 := e6.set iElpSp (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)
  have hsubSp : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 11) (.constant (.int false 64 1)))).eval args e7 st1 =
      (.ok (u64Val (e.stack.val.length - 1)), st1) :=
    prim_arith_unchecked_eval (op := .sub) (w := 64) (a := (e.stack.val.length : Nat)) (b := (1 : Nat))
      (c := ((e.stack.val.length - 1 : Nat) : Int))
      (scalar_ref_local_eval (scalarEnv_of_env (by
        dsimp only [e7, e6, e5, e4, e3, e2, e1]
        rw [env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
            env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
            env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
            env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
            env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
            env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
            env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.1]
        simpa [u64Val] using henv11)) (u64_scalar_valid hsp_lt))
      (scalar_ref_const_eval (u64_scalar_valid (by decide)))
      (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hsp_m1_64)
  let e8 := e7.set iSubSp (u64Val (e.stack.val.length - 1))
  let e9 := e8.set iStoreSp (.scalar .unit)
  let e10 := e9.set iLoadR2 (.pointer regsPtrTy b.regsAddr)
  let e11 := e10.set iElpPc (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩)
  let e12 := e11.set iLoadPc (u64Val e.pc)
  have haddPc : (MemoryAir.Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local iLoadPc) (.constant (.int false 64 1)))).eval args e12 st2 =
      (.ok (u64Val (e.pc + 1)), st2) :=
    prim_arith_unchecked_eval (op := .add) (w := 64) (a := (e.pc : Nat)) (b := (1 : Nat))
      (c := ((e.pc + 1 : Nat) : Int))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e12, u64Val, env_set_self])) (u64_scalar_valid hpc_64))
      (scalar_ref_const_eval (u64_scalar_valid (by decide)))
      (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hpc1_64)
  let e13 := e12.set iAddPc (u64Val (e.pc + 1))
  apply mc_bind hsub1 (u64_val_hasType hsp_m2_64)
  apply mc_bind hcast1 (u64_val_hasType hsp_m2_64)
  apply mc_bind (prim_load_eval (ref_local_eval
    (by dsimp only [e2, e1]; rw [env_set_ne _ _ _ _ hdisj.2.1, env_set_ne _ _ _ _ hdisj.1]; exact henv8)
    (ptr_val_valid _ _ _ _)) hslotS) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self e2 iLoadS _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by rw [env_set_ne _ _ _ _ hdisj.2.2.1]; exact env_set_self e1 iCast _) (u64_val_valid hsp_m2_64)) helpS) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e3 iElpS _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by
      dsimp only [e4, e3, e2, e1]
      rw [env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.1, env_set_ne _ _ _ _ hdisj.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.1, env_set_ne _ _ _ _ hdisj.2.2.2.1]; exact henvRes)
      (u256_val_valid res)) hst1) unit_val_hasType
  apply mc_bind (prim_load_eval (ref_local_eval (by
      dsimp only [e5, e4, e3, e2, e1]
      rw [env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.1]; exact henv5)
    (ptr_val_valid _ _ _ _)) hslotR1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self e5 iLoadR1 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by decide : 1 < 2 ^ 64))) helpSp) (ptr_val_hasType _ _ _ _)
  apply mc_bind hsubSp (u64_val_hasType hsp_m1_64)
  apply mc_bind (prim_store_eval
    (ref_local_eval (by rw [env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1]; exact env_set_self e6 iElpSp _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (env_set_self e7 iSubSp _) (u64_val_valid hsp_m1_64)) hst2) unit_val_hasType
  apply mc_bind (prim_load_eval (ref_local_eval (by
      dsimp only [e9, e8, e7, e6, e5, e4, e3, e2, e1]
      rw [env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.1,
          env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.1]; exact henv5)
    (ptr_val_valid _ _ _ _)) hslotR2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self e9 iLoadR2 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by decide : 0 < 2 ^ 64))) helpPc) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self e10 iElpPc _) (ptr_val_valid _ _ _ _)) hpc_st2) (u64_val_hasType hpc_64)
  apply mc_bind haddPc (u64_val_hasType hpc1_64)
  apply mc_bind (prim_store_eval
    (ref_local_eval (by dsimp only [e13, e12]; rw [env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2,
      env_set_ne _ _ _ _ hdisj.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1]; exact env_set_self e10 iElpPc _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (env_set_self e12 iAddPc _) (u64_val_valid hpc1_64)) hst3) unit_val_hasType
  exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide : 0 < 256))

/-! ## 1. `fn_stepArithBasic` (id 4): `0x01..0x07` (ADD, MUL, SUB, DIV, SDIV, MOD, SMOD) -/

private def arithBasicSpec (op : Nat) (x y : U256) : U256 :=
  if op = 1 then EthLib.Execution.Evm.add x y
  else if op = 2 then EthLib.Execution.Evm.mul x y
  else if op = 3 then EthLib.Execution.Evm.sub x y
  else if op = 4 then EthLib.Execution.Evm.div x y
  else if op = 5 then EthLib.Execution.Evm.sdiv x y
  else if op = 6 then EthLib.Execution.Evm.mod x y
  else EthLib.Execution.Evm.smod x y

private def arithBasicGas (op : Nat) : Nat :=
  if op = 1 ∨ op = 3 then 3 else 5

private theorem ethlib_step_arithBasic {e : Evm .fusaka Nat} {op : Nat}
    (hpc : e.pc < e.code.size) (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hrange : 0x01 ≤ op ∧ op ≤ 0x07) :
    EthLib.Execution.Evm.step .fusaka e =
      .next <$> binaryOp (arithBasicGas op) (arithBasicSpec op) e := by
  have hbyte : byteAt e.code e.pc = UInt8.ofNat op := by
    apply UInt8.eq_of_toBitVec_eq; apply BitVec.eq_of_toNat_eq
    have hop_lt : op < 256 := by omega
    rw [show (UInt8.ofNat op).toBitVec.toNat = op by simp [UInt8.ofNat, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hop_lt]]
    exact hop_eq
  have hcases : op = 1 ∨ op = 2 ∨ op = 3 ∨ op = 4 ∨ op = 5 ∨ op = 6 ∨ op = 7 := by omega
  rcases hcases with rfl | rfl | rfl | rfl | rfl | rfl | rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl

theorem call_stepArithBasic (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hrange : 0x01 ≤ op ∧ op ≤ 0x07) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_stepArithBasic
          [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt : op < 256 := by omega
  let args : List Value := [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr]
  have hacc : Generated.fn_stepArithBasic.accepts args st = true := by
    simp [Function.accepts, Generated.fn_stepArithBasic, args, hrel.stateValid, u8_val_hasType hop_lt]
  have hstep_eth : EthLib.Execution.Evm.step .fusaka e =
      .next <$> binaryOp (arithBasicGas op) (arithBasicSpec op) e :=
    ethlib_step_arithBasic hpc hop_eq hrange
  let restBody : Code :=
    match Generated.fn_stepArithBasic.body with
    | .bind 0 _ _ (.bind 1 _ _ (.bind 2 _ _ (.bind 3 _ _ (.bind 4 _ _ (.bind 5 _ _
      (.bind 6 _ _ (.bind 7 _ _ (.bind 8 _ _ (.bind 9 _ _ (.bind 10 _ _ (.bind 11 _ _ r))))))))))) => r
    | _ => .ret (.constant (.scalar (.int false 8 0)))
  obtain ⟨env11, stP, hprol, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS,
      he0, he1, _, he5, he8, he11⟩ :=
    mc_twoPtr_prologue_seg (prog := Generated.functions) (retTy := u8Ty) (rest := restBody) hrel hop_lt
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpresP _ hregs_lt)
  have hstackP : StackRegion stP b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpresP _ hstack_lt)
  by_cases hsp : e.stack.val.length < 2
  · -- Stack underflow: call `haltError(regs, 5)` and return 5
    have hcmp13 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 2)))).eval args env11 stP =
        (.ok (.scalar (.bool true)), stP) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using he11)) (u64_scalar_valid hsp_lt))
        (scalar_ref_const_eval (u64_scalar_valid (by decide)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
    obtain ⟨stH, hhalt, hvH, _, _, _, hgas0H, _, hothH⟩ :=
      call_haltError stP b.regsAddr statusStackUnderflow hvP hposP (by have := hrel.addrHeadroom; omega) hregsP (by decide)
    let after := Memory.cleanupReusing st.nextId stH
    have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
      have hoff := hrel.regsReg.1
      simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
        (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]
      exact hgas0H
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
      rw [hstep_eth, ethlib_binaryOp_lt2 _ _ _ hsp]; rfl
    refine ⟨statusStackUnderflow, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by decide) hgas0_after⟩
    apply mc_start (fn := Generated.fn_stepArithBasic) rfl hacc
    refine mc_trans hprol ?_
    dsimp only [restBody, Generated.fn_stepArithBasic]
    apply mc_block
    apply mc_bind hcmp13 (bool_val_hasType true)
    let env13 := env11.set 13 (.scalar (.bool true))
    have he1_13 : (env11.set 13 (.scalar (.bool true))) 1 = some (.pointer regsPtrTy b.regsAddr) := by
      rw [env_set_ne _ _ _ _ (by decide)]; exact he1
    apply mc_branch_true (ref_local_eval (env_set_self env11 13 _) (bool_val_valid true))
    apply mc_call (cargs := [.pointer regsPtrTy b.regsAddr, u8Val statusStackUnderflow])
      (by simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
        ref_local_eval he1_13 (ptr_val_valid _ _ _ _),
        ref_const_eval (u8_val_valid (by decide : 5 < 256))]; rfl)
      hhalt (u8_val_hasType (by decide))
    exact mc_ret_top (ref_local_eval (env_set_self env13 14 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
  · -- `sp ≥ 2`: read top two words `x`, `y`, compute gas cost, charge gas, compute result, commit
    have hsp_ge2 : 2 ≤ e.stack.val.length := by omega
    have hcmp13 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 2)))).eval args env11 stP =
        (.ok (.scalar (.bool false)), stP) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using he11)) (u64_scalar_valid hsp_lt))
        (scalar_ref_const_eval (u64_scalar_valid (by decide)))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
    let env13 := env11.set 13 (.scalar (.bool false))
    let env12 := env13.set 12 (.scalar .unit)
    let x : U256 := e.stack.val[0]'(by omega)
    let y : U256 := e.stack.val[1]'(by omega)
    have hx_load : Memory.load stP (stackPtr b (e.stack.val.length - 1)) = .ok (u256Val x) := by
      have h1 := Memory.load_eq_of_lookup st stP true false u256Ty
        ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * (e.stack.val.length - 1)⟩ (hpresP _ hstack_lt)
      exact h1.trans (by simpa [stackPtr, x, u256Val] using hrel.stackEq 0 (by omega))
    have hy_load : Memory.load stP (stackPtr b (e.stack.val.length - 2)) = .ok (u256Val y) := by
      have h1 := Memory.load_eq_of_lookup st stP true false u256Ty
        ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * (e.stack.val.length - 2)⟩ (hpresP _ hstack_lt)
      have hidx : e.stack.val.length - 2 = e.stack.val.length - 1 - 1 := by omega
      exact h1.trans (by rw [hidx]; simpa [stackPtr, y, u256Val] using hrel.stackEq 1 (by omega))
    -- Tail code after reading x (binds 18..22) and y (binds 23..27)
    let afterReads : Code :=
      match restBody with
      | .block 12 _ _ (.bind 18 _ _ (.bind 19 _ _ (.bind 20 _ _ (.bind 21 _ _ (.bind 22 _ _
        (.bind 23 _ _ (.bind 24 _ _ (.bind 25 _ _ (.bind 26 _ _ (.bind 27 _ _ r)))))))))) => r
      | _ => .ret (.constant (.scalar (.int false 8 0)))
    let readYAndRest : Code :=
      .bind 23 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) <|
      .bind 24 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 23)))) <|
      .bind 25 stackPtrTy (.memory (.load (.local 8))) <|
      .bind 26 (.pointer true false u256Ty) (.memory (.elementPointer (.local 25) (.local 24))) <|
      .bind 27 u256Ty (.memory (.load (.local 26))) <|
      afterReads
    obtain ⟨env22, hreadX, h22_x, h22_oth⟩ :=
      mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
        (args := args) (env := env12) (st := stP) (b := b) (e := e) (frames := [])
        (bSub := 18) (bCast := 19) (bLoadPtr := 20) (bElp := 21) (bLoadVal := 22) (d := 1)
        (slotSId := st.nextId + 1) (next := readYAndRest) hvP hstackP (by omega) (by omega) hlrS hx_load
        (by dsimp only [env12, env13]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he11)
        (by dsimp only [env12, env13]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he8)
        (by decide) (by decide) (by decide)
    obtain ⟨env27, hreadY, h27_y, h27_oth⟩ :=
      mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
        (args := args) (env := env22) (st := stP) (b := b) (e := e) (frames := [])
        (bSub := 23) (bCast := 24) (bLoadPtr := 25) (bElp := 26) (bLoadVal := 27) (d := 2)
        (slotSId := st.nextId + 1) (next := afterReads) hvP hstackP (by omega) (by omega) hlrS hy_load
        (by rw [h22_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]
            dsimp only [env12, env13]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he11)
        (by rw [h22_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]
            dsimp only [env12, env13]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he8)
        (by decide) (by decide) (by decide)
    have h27_0 : env27 0 = some (u8Val op) := by
      rw [h27_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide),
          h22_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide)]
      dsimp only [env12, env13]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he0
    have h27_1 : env27 1 = some (.pointer regsPtrTy b.regsAddr) := by
      rw [h27_oth 1 (by decide) (by decide) (by decide) (by decide) (by decide),
          h22_oth 1 (by decide) (by decide) (by decide) (by decide) (by decide)]
      dsimp only [env12, env13]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he1
    have h27_5 : env27 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by
      rw [h27_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide),
          h22_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide)]
      dsimp only [env12, env13]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he5
    have h27_8 : env27 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) := by
      rw [h27_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide),
          h22_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]
      dsimp only [env12, env13]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he8
    have h27_11 : env27 11 = some (u64Val e.stack.val.length) := by
      rw [h27_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide),
          h22_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]
      dsimp only [env12, env13]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he11
    have h27_22 : env27 22 = some (u256Val x) := by
      rw [h27_oth 22 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h22_x
    -- Block 28: gas cost = `arithBasicGas op`
    let afterGasCalc : Code :=
      match afterReads with
      | .block 28 _ _ r => r
      | _ => .ret (.constant (.scalar (.int false 8 0)))
    have hgas_blk : ∃ env28,
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨afterReads, env27, stP, []⟩⟩, [], .reuse⟩)
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨afterGasCalc, env28, stP, []⟩⟩, [], .reuse⟩) ∧
        env28 28 = some (u64Val (arithBasicGas op)) ∧
        (∀ id, id ≠ 29 → id ≠ 32 → id ≠ 30 → id ≠ 28 → env28 id = env27 id) := by
      by_cases h1 : op = 1
      · subst h1
        let e29 := env27.set 29 (.scalar (.bool true))
        let e30 := e29.set 30 (.scalar (.bool true))
        refine ⟨e30.set 28 (u64Val 3), ?_, env_set_self e30 28 _,
          fun id h1' _ h3' h4' => by dsimp only [e30, e29]; rw [env_set_ne _ _ _ _ h4', env_set_ne _ _ _ _ h3', env_set_ne _ _ _ _ h1']⟩
        dsimp only [afterReads, afterGasCalc, restBody, Generated.fn_stepArithBasic]
        apply mc_block
        apply mc_bind (prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h27_0)) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self env27 29 _) (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self e29 30 _) (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (u64_val_valid (by decide))) (u64_val_hasType (by decide))
        exact Steps.refl _
      · have hcmp29 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 0) (.constant (.int false 8 1)))).eval args env27 stP =
            (.ok (.scalar (.bool false)), stP) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h27_0)) (u8_scalar_valid hop_lt))
            (scalar_ref_const_eval (u8_scalar_valid (by decide)))
            (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
        let e29 := env27.set 29 (.scalar (.bool false))
        by_cases h3 : op = 3
        · subst h3
          let e32 := e29.set 32 (.scalar (.bool true))
          let e30 := e32.set 30 (.scalar (.bool true))
          refine ⟨e30.set 28 (u64Val 3), ?_, env_set_self e30 28 _,
            fun id h1' h2' h3' h4' => by dsimp only [e30, e32, e29]; rw [env_set_ne _ _ _ _ h4', env_set_ne _ _ _ _ h3', env_set_ne _ _ _ _ h2', env_set_ne _ _ _ _ h1']⟩
          dsimp only [afterReads, afterGasCalc, restBody, Generated.fn_stepArithBasic]
          apply mc_block
          apply mc_bind hcmp29 (bool_val_hasType false)
          apply mc_block
          apply mc_branch_false (ref_local_eval (env_set_self env27 29 _) (bool_val_valid false))
          apply mc_bind (prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simpa [u8Val] using h27_0)) (u8_scalar_valid hop_lt))
            (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
          apply mc_jump_hit (ref_local_eval (env_set_self e29 32 _) (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self e32 30 _) (bool_val_valid true))
          apply mc_jump_hit (ref_const_eval (u64_val_valid (by decide))) (u64_val_hasType (by decide))
          exact Steps.refl _
        · have hgas5 : arithBasicGas op = 5 := by simp [arithBasicGas, h1, h3]
          have hcmp32 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 0) (.constant (.int false 8 3)))).eval args e29 stP =
              (.ok (.scalar (.bool false)), stP) :=
            prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by dsimp only [e29]; rw [env_set_ne _ _ _ _ (by decide)]; simpa [u8Val] using h27_0)) (u8_scalar_valid hop_lt))
              (scalar_ref_const_eval (u8_scalar_valid (by decide)))
              (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
          let e32 := e29.set 32 (.scalar (.bool false))
          let e30 := e32.set 30 (.scalar (.bool false))
          refine ⟨e30.set 28 (u64Val 5), ?_, by rw [hgas5]; exact env_set_self e30 28 _,
            fun id h1' h2' h3' h4' => by dsimp only [e30, e32, e29]; rw [env_set_ne _ _ _ _ h4', env_set_ne _ _ _ _ h3', env_set_ne _ _ _ _ h2', env_set_ne _ _ _ _ h1']⟩
          dsimp only [afterReads, afterGasCalc, restBody, Generated.fn_stepArithBasic]
          apply mc_block
          apply mc_bind hcmp29 (bool_val_hasType false)
          apply mc_block
          apply mc_branch_false (ref_local_eval (env_set_self env27 29 _) (bool_val_valid false))
          apply mc_bind hcmp32 (bool_val_hasType false)
          apply mc_jump_hit (ref_local_eval (env_set_self e29 32 _) (bool_val_valid false)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e32 30 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval (u64_val_valid (by decide))) (u64_val_hasType (by decide))
          exact Steps.refl _
    obtain ⟨env28, hseg28, h28_gas, h28_oth⟩ := hgas_blk
    -- Call `chargeGas(regs, gasCost)`
    have hcost_lt : arithBasicGas op < 2 ^ 64 := by unfold arithBasicGas; split <;> decide
    have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
      have hoff := hrel.regsReg.1
      rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (hpresP _ hregs_lt)]
      simpa [regPtr, regGas, hoff, u64Val] using hrel.gasEq
    obtain ⟨stG, hcg, hvG, hposG, hnaG, hpbG, hregsG, hgasG, hothRegG, hothAllocG⟩ :=
      call_chargeGas stP b.regsAddr e.gas (arithBasicGas op) hvP hposP (by have := hrel.addrHeadroom; omega)
        hregsP hrel.gasBound hcost_lt hgasP
    have h28_1 : env28 1 = some (.pointer regsPtrTy b.regsAddr) := by
      rw [h28_oth 1 (by decide) (by decide) (by decide) (by decide)]; exact h27_1
    have hcg_args : [MemoryAir.Ref.local 1, MemoryAir.Ref.local 28].mapM (fun ref => ref.eval env28) =
        .ok [.pointer regsPtrTy b.regsAddr, u64Val (arithBasicGas op)] := by
      simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
        ref_local_eval h28_1 (ptr_val_valid _ _ _ _),
        ref_local_eval h28_gas (u64_val_valid hcost_lt)]
    by_cases hle : arithBasicGas op ≤ e.gas
    · -- Gas sufficient!
      have hok_t : decide (arithBasicGas op ≤ e.gas) = true := decide_eq_true hle
      have hng : (if arithBasicGas op ≤ e.gas then e.gas - arithBasicGas op else 0) = e.gas - arithBasicGas op := ite_eq_left hle
      rw [hok_t] at hcg
      rw [hng] at hgasG
      have hpres_stG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id := by
        intro id hid hne
        rw [hothAllocG id (by omega) hne, hpresP id hid]
      have hstackG : StackRegion stG b.stackAddr :=
        stackRegion_of_lookup_eq hrel.stackReg (hpres_stG _ hstack_lt (Ne.symm hrel.regsStackDisj))
      have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
        (Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hothAllocG st.nextId (by omega) (by omega))).trans hlrR
      have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) :=
        (Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hothAllocG (st.nextId + 1) (by omega) (by omega))).trans hlrS
      have hbG : HeapBoundedBy stG.heap st.nextId st.nextAddress :=
        hpbG.2 st.nextId (by omega) st.nextAddress hbP
      have hregOtherG : ∀ j, j ≠ regGas → Memory.load stG (regPtr b j) = Memory.load st (regPtr b j) := by
        intro j hne
        have hoff := hrel.regsReg.1
        simp only [regPtr, hoff, Nat.zero_add]
        rw [hothRegG j hne, Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * j⟩ (hpresP _ hregs_lt)]
      have hgasG' : Memory.load stG (regPtr b regGas) = .ok (u64Val (e.gas - arithBasicGas op)) := by
        have hoff := hrel.regsReg.1; simpa [regPtr, regGas, hoff] using hgasG
      -- After block 38 (chargeGas), execute block 44 (switch on `op ∈ 1..7`) and commit
      let env39 := env28.set 39 (.scalar (.bool true))
      let env40 := env39.set 40 (.scalar (.bool false))
      let env38 := env40.set 38 (.scalar .unit)
      have h38_eq : ∀ id, id ≠ 29 → id ≠ 32 → id ≠ 30 → id ≠ 28 → id ≠ 39 → id ≠ 40 → id ≠ 38 → env38 id = env27 id := by
        intro id h1 h2 h3 h4 h5 h6 h7
        dsimp only [env38, env40, env39]
        rw [env_set_ne _ _ _ _ h7, env_set_ne _ _ _ _ h6, env_set_ne _ _ _ _ h5]
        exact h28_oth id h1 h2 h3 h4
      have h38_0 : env38 0 = some (u8Val op) := by rw [h38_eq 0 (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h27_0
      have h38_5 : env38 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by rw [h38_eq 5 (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h27_5
      have h38_8 : env38 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) := by rw [h38_eq 8 (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h27_8
      have h38_11 : env38 11 = some (u64Val e.stack.val.length) := by rw [h38_eq 11 (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h27_11
      have h38_22 : env38 22 = some (u256Val x) := by rw [h38_eq 22 (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h27_22
      have h38_27 : env38 27 = some (u256Val y) := by rw [h38_eq 27 (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h27_y
      let commitCode : Code :=
        .bind 82 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) <|
        .bind 83 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 82)))) <|
        .bind 84 stackPtrTy (.memory (.load (.local 8))) <|
        .bind 85 (.pointer true false u256Ty) (.memory (.elementPointer (.local 84) (.local 83))) <|
        .bind 86 (.scalar .unit) (.memory (.store (.local 85) (.local 44))) <|
        .bind 87 regsPtrTy (.memory (.load (.local 5))) <|
        .bind 88 (.pointer true false u64Ty) (.memory (.elementPointer (.local 87) (.constant (.scalar (.int false 64 1))))) <|
        .bind 89 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 1))))) <|
        .bind 90 (.scalar .unit) (.memory (.store (.local 88) (.local 89))) <|
        .bind 91 regsPtrTy (.memory (.load (.local 5))) <|
        .bind 92 (.pointer true false u64Ty) (.memory (.elementPointer (.local 91) (.constant (.scalar (.int false 64 0))))) <|
        .bind 93 u64Ty (.memory (.load (.local 92))) <|
        .bind 94 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 93) (.constant (.int false 64 1))))) <|
        .bind 95 (.scalar .unit) (.memory (.store (.local 92) (.local 94))) <|
        .ret (.constant (.scalar (.int false 8 0)))
      let blk44Code : Code :=
        match afterGasCalc with
        | .block 38 _ _ r => r
        | _ => commitCode
      -- Helper to lift `stG` properties across `Memory.cleanupReusing stG.nextId stG` (for pure calls `opSdiv`/`opSmod`)
      let stGc := Memory.cleanupReusing stG.nextId stG
      have hlu_stGc : ∀ id < stG.nextId, stGc.heap.lookup id = stG.heap.lookup id :=
        fun id hid => cleanupReusing_lookup_lt stG stG.nextId id hid
      have hstG_nid_ge : st.nextId + 2 ≤ stG.nextId := by have := hpbG.1; omega
      have hvGc : stGc.valid = true := Memory.cleanupReusing_valid stG stG.nextId hvG
      have hbGc : HeapBoundedBy stGc.heap st.nextId st.nextAddress := heapBoundedBy_of_cleanupReusing hbG
      have hregsGc : RegsRegion stGc b.regsAddr := regsRegion_of_lookup_eq hregsG (hlu_stGc _ (by omega))
      have hstackGc : StackRegion stGc b.stackAddr := stackRegion_of_lookup_eq hstackG (hlu_stGc _ (by omega))
      have hlrR_Gc : Memory.load stGc (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
        (Memory.load_eq_of_lookup stG stGc false false regsPtrTy ⟨st.nextId, 0⟩ (hlu_stGc st.nextId (by omega))).trans hlrR_G
      have hlrS_Gc : Memory.load stGc (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) :=
        (Memory.load_eq_of_lookup stG stGc false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hlu_stGc (st.nextId + 1) (by omega))).trans hlrS_G
      have hotherGc : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stGc.heap.lookup id = st.heap.lookup id := fun id hid hne => by
        rw [hlu_stGc id (by omega), hpres_stG id hid hne]
      have hgasGc : Memory.load stGc (regPtr b regGas) = .ok (u64Val (e.gas - arithBasicGas op)) :=
        (Memory.load_eq_of_lookup stG stGc true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ (hlu_stGc b.regsAddr.allocation (by omega))).trans hgasG'
      have hregOtherGc : ∀ j, j ≠ regGas → Memory.load stGc (regPtr b j) = Memory.load st (regPtr b j) := fun j hne =>
        (Memory.load_eq_of_lookup stG stGc true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * j⟩ (hlu_stGc b.regsAddr.allocation (by omega))).trans (hregOtherG j hne)
      -- Switch segment for block 44: produces `(env44, st44)` with `env44 44 = arithBasicSpec op x y`
      have hblk44 : ∃ env44 st44,
          Steps Generated.functions
            (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨blk44Code, env38, stG, []⟩⟩, [], .reuse⟩)
            (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨commitCode, env44, st44, []⟩⟩, [], .reuse⟩) ∧
          st44.valid = true ∧
          HeapBoundedBy st44.heap st.nextId st.nextAddress ∧
          RegsRegion st44 b.regsAddr ∧ StackRegion st44 b.stackAddr ∧
          Memory.load st44 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) ∧
          Memory.load st44 (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) ∧
          (∀ id < st.nextId, id ≠ b.regsAddr.allocation → st44.heap.lookup id = st.heap.lookup id) ∧
          Memory.load st44 (regPtr b regGas) = .ok (u64Val (e.gas - arithBasicGas op)) ∧
          (∀ j, j ≠ regGas → Memory.load st44 (regPtr b j) = Memory.load st (regPtr b j)) ∧
          env44 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
          env44 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
          env44 11 = some (u64Val e.stack.val.length) ∧
          env44 44 = some (u256Val (arithBasicSpec op x y)) := by
        have hinR : ∀ (env : MemoryAir.Env) (k : Nat), env 0 = some (u8Val op) →
            (MemoryAir.Prim.scalar (.inRanges (Scalar.Ref.local 0) [(k, k)])).eval args env stG =
              (.ok (.scalar (.bool (decide (op = k)))), stG) := fun env k h0 => by
          have := prim_inRanges_u8_eval (args := args) (env := env) (st := stG) (ref := .local 0) (op := op) (lo := k) (hi := k)
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h0)) (u8_scalar_valid hop_lt))
          simpa [show (decide (k ≤ op ∧ op ≤ k)) = decide (op = k) by by_cases h : op = k <;> simp [h] <;> omega] using this
        have hcases : op = 1 ∨ op = 2 ∨ op = 3 ∨ op = 4 ∨ op = 5 ∨ op = 6 ∨ op = 7 := by omega
        rcases hcases with rfl | rfl | rfl | rfl | rfl | rfl | rfl
        · -- ADD (1)
          let e1 := env38.set 21027 (.scalar (.bool true))
          let e2 := e1.set 46 (u256Val (x + y))
          refine ⟨e2.set 44 (u256Val (x + y)), stG, ?_, hvG, hbG, hregsG, hstackG, hlrR_G, hlrS_G,
            hpres_stG, hgasG', hregOtherG,
            by dsimp only [e2, e1]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact h38_5,
            by dsimp only [e2, e1]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact h38_8,
            by dsimp only [e2, e1]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact h38_11,
            by simpa [arithBasicSpec, EthLib.Execution.Evm.add] using env_set_self e2 44 (u256Val (x + y))⟩
          dsimp only [blk44Code, afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic, commitCode]
          apply mc_block
          apply mc_bind (by simpa using hinR env38 1 h38_0) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self env38 21027 _) (bool_val_valid true))
          apply mc_bind (prim_u256_add_wrap_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; exact h38_22)) (u256_scalar_valid x))
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; exact h38_27)) (u256_scalar_valid y))) (u256_val_hasType _)
          apply mc_jump_hit (ref_local_eval (env_set_self e1 46 _) (u256_val_valid _)) (u256_val_hasType _)
          exact Steps.refl _
        · -- MUL (2)
          let e1 := env38.set 21027 (.scalar (.bool false))
          let e2 := e1.set 21028 (.scalar (.bool true))
          let e3 := e2.set 50 (u256Val (x * y))
          refine ⟨e3.set 44 (u256Val (x * y)), stG, ?_, hvG, hbG, hregsG, hstackG, hlrR_G, hlrS_G,
            hpres_stG, hgasG', hregOtherG,
            by simp [e3, e2, e1, env_set_ne, h38_5], by simp [e3, e2, e1, env_set_ne, h38_8],
            by simp [e3, e2, e1, env_set_ne, h38_11],
            by simpa [arithBasicSpec, EthLib.Execution.Evm.mul] using env_set_self e3 44 (u256Val (x * y))⟩
          dsimp only [blk44Code, afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic, commitCode]
          apply mc_block
          apply mc_bind (by simpa using hinR env38 1 h38_0) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self env38 21027 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e1 2 (by simp [e1, env_set_ne, h38_0])) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self e1 21028 _) (bool_val_valid true))
          apply mc_bind (prim_u256_mul_wrap_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e2, e1, env_set_ne, h38_22])) (u256_scalar_valid x))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e2, e1, env_set_ne, h38_27])) (u256_scalar_valid y))) (u256_val_hasType _)
          apply mc_jump_hit (ref_local_eval (env_set_self e2 50 _) (u256_val_valid _)) (u256_val_hasType _)
          exact Steps.refl _
        · -- SUB (3)
          let e1 := env38.set 21027 (.scalar (.bool false))
          let e2 := e1.set 21028 (.scalar (.bool false))
          let e3 := e2.set 21029 (.scalar (.bool true))
          let e4 := e3.set 54 (u256Val (x - y))
          refine ⟨e4.set 44 (u256Val (x - y)), stG, ?_, hvG, hbG, hregsG, hstackG, hlrR_G, hlrS_G,
            hpres_stG, hgasG', hregOtherG,
            by simp [e4, e3, e2, e1, env_set_ne, h38_5], by simp [e4, e3, e2, e1, env_set_ne, h38_8],
            by simp [e4, e3, e2, e1, env_set_ne, h38_11],
            by simpa [arithBasicSpec, EthLib.Execution.Evm.sub] using env_set_self e4 44 (u256Val (x - y))⟩
          dsimp only [blk44Code, afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic, commitCode]
          apply mc_block
          apply mc_bind (by simpa using hinR env38 1 h38_0) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self env38 21027 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e1 2 (by simp [e1, env_set_ne, h38_0])) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e1 21028 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e2 3 (by simp [e2, e1, env_set_ne, h38_0])) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self e2 21029 _) (bool_val_valid true))
          apply mc_bind (prim_u256_sub_wrap_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e3, e2, e1, env_set_ne, h38_22])) (u256_scalar_valid x))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e3, e2, e1, env_set_ne, h38_27])) (u256_scalar_valid y))) (u256_val_hasType _)
          apply mc_jump_hit (ref_local_eval (env_set_self e3 54 _) (u256_val_valid _)) (u256_val_hasType _)
          exact Steps.refl _
        · -- DIV (4)
          let e1 := env38.set 21027 (.scalar (.bool false))
          let e2 := e1.set 21028 (.scalar (.bool false))
          let e3 := e2.set 21029 (.scalar (.bool false))
          let e4 := e3.set 21030 (.scalar (.bool true))
          by_cases hy0 : y = 0
          · let e5 := e4.set 59 (.scalar (.bool true))
            let e6 := e5.set 57 (u256Val 0)
            refine ⟨e6.set 44 (u256Val 0), stG, ?_, hvG, hbG, hregsG, hstackG, hlrR_G, hlrS_G,
              hpres_stG, hgasG', hregOtherG,
              by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_5],
              by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_8],
              by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_11],
              by simpa [arithBasicSpec, EthLib.Execution.Evm.div, hy0] using env_set_self e6 44 (u256Val 0)⟩
            dsimp only [blk44Code, afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic, commitCode]
            apply mc_block
            apply mc_bind (by simpa using hinR env38 1 h38_0) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self env38 21027 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e1 2 (by simp [e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e1 21028 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e2 3 (by simp [e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e2 21029 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e3 4 (by simp [e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self e3 21030 _) (bool_val_valid true))
            apply mc_block; apply mc_block
            apply mc_bind (prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by
                have h : e4 27 = some (u256Val 0) := by simp [e4, e3, e2, e1, env_set_ne, h38_27, hy0]
                exact h)) (u256_scalar_valid 0))
              (scalar_ref_const_eval (u256_scalar_valid 0)) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self e4 59 _) (bool_val_valid true))
            apply mc_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
            apply mc_jump_hit (ref_local_eval (env_set_self e5 57 _) (u256_val_valid 0)) (u256_val_hasType 0)
            exact Steps.refl _
          · have hy_nz : y.toNat ≠ 0 := fun h => hy0 (BitVec.eq_of_toNat_eq h)
            let q := BitVec.ofNat 256 (x.toNat / y.toNat)
            have hq_eq : q = EthLib.Execution.Evm.div x y := by
              unfold EthLib.Execution.Evm.div; simp only [hy0, ↓reduceIte]
              apply BitVec.eq_of_toNat_eq
              have hlt : x.toNat / y.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) x.isLt
              simp [q, BitVec.toNat_udiv, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt]
            let e5 := e4.set 59 (.scalar (.bool false))
            let e6 := e5.set 58 (.scalar .unit)
            let e7 := e6.set 63 (u256Val q)
            let e8 := e7.set 57 (u256Val q)
            refine ⟨e8.set 44 (u256Val q), stG, ?_, hvG, hbG, hregsG, hstackG, hlrR_G, hlrS_G,
              hpres_stG, hgasG', hregOtherG,
              by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_5],
              by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_8],
              by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_11],
              by rw [show arithBasicSpec 4 x y = q from hq_eq.symm]; exact env_set_self e8 44 _⟩
            dsimp only [blk44Code, afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic, commitCode]
            apply mc_block
            apply mc_bind (by simpa using hinR env38 1 h38_0) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self env38 21027 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e1 2 (by simp [e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e1 21028 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e2 3 (by simp [e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e2 21029 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e3 4 (by simp [e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self e3 21030 _) (bool_val_valid true))
            apply mc_block; apply mc_block
            apply mc_bind (prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [e4, e3, e2, e1, env_set_ne, h38_27])) (u256_scalar_valid y))
              (scalar_ref_const_eval (u256_scalar_valid 0))
              (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by exact_mod_cast hy_nz))) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e4 59 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_bind (prim_u256_udiv_eval hy_nz
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_22])) (u256_scalar_valid x))
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_27])) (u256_scalar_valid y))) (u256_val_hasType q)
            apply mc_jump_hit (ref_local_eval (env_set_self e6 63 _) (u256_val_valid q)) (u256_val_hasType q)
            apply mc_jump_hit (ref_local_eval (env_set_self e7 57 _) (u256_val_valid q)) (u256_val_hasType q)
            exact Steps.refl _
        · -- SDIV (5)
          let e1 := env38.set 21027 (.scalar (.bool false))
          let e2 := e1.set 21028 (.scalar (.bool false))
          let e3 := e2.set 21029 (.scalar (.bool false))
          let e4 := e3.set 21030 (.scalar (.bool false))
          let e5 := e4.set 21031 (.scalar (.bool true))
          let res := EthLib.Execution.Evm.sdiv x y
          let e6 := e5.set 66 (u256Val res)
          refine ⟨e6.set 44 (u256Val res), stGc, ?_, hvGc, hbGc, hregsGc, hstackGc, hlrR_Gc, hlrS_Gc,
            hotherGc, hgasGc, hregOtherGc,
            by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_5],
            by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_8],
            by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_11],
            by simpa [arithBasicSpec, res] using env_set_self e6 44 (u256Val res)⟩
          dsimp only [blk44Code, afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic, commitCode]
          apply mc_block
          apply mc_bind (by simpa using hinR env38 1 h38_0) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self env38 21027 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e1 2 (by simp [e1, env_set_ne, h38_0])) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e1 21028 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e2 3 (by simp [e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e2 21029 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e3 4 (by simp [e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e3 21030 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e4 5 (by simp [e4, e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self e4 21031 _) (bool_val_valid true))
          apply mc_call (cargs := [u256Val x, u256Val y])
            (by
              have hx5 : (e4.set 21031 (.scalar (.bool true))) 22 = some (u256Val x) := by simp [e4, e3, e2, e1, env_set_ne, h38_22]
              have hy5 : (e4.set 21031 (.scalar (.bool true))) 27 = some (u256Val y) := by simp [e4, e3, e2, e1, env_set_ne, h38_27]
              simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
                ref_local_eval hx5 (u256_val_valid x), ref_local_eval hy5 (u256_val_valid y)])
            (call_opSdiv stG x y hvG).1 (u256_val_hasType res)
          apply mc_jump_hit (ref_local_eval (env_set_self e5 66 _) (u256_val_valid res)) (u256_val_hasType res)
          exact Steps.refl _
        · -- MOD (6)
          let e1 := env38.set 21027 (.scalar (.bool false))
          let e2 := e1.set 21028 (.scalar (.bool false))
          let e3 := e2.set 21029 (.scalar (.bool false))
          let e4 := e3.set 21030 (.scalar (.bool false))
          let e5 := e4.set 21031 (.scalar (.bool false))
          let e6 := e5.set 21032 (.scalar (.bool true))
          by_cases hy0 : y = 0
          · let e7 := e6.set 70 (.scalar (.bool true))
            let e8 := e7.set 68 (u256Val 0)
            refine ⟨e8.set 44 (u256Val 0), stG, ?_, hvG, hbG, hregsG, hstackG, hlrR_G, hlrS_G,
              hpres_stG, hgasG', hregOtherG,
              by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_5],
              by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_8],
              by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_11],
              by simpa [arithBasicSpec, EthLib.Execution.Evm.mod, hy0] using env_set_self e8 44 (u256Val 0)⟩
            dsimp only [blk44Code, afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic, commitCode]
            apply mc_block
            apply mc_bind (by simpa using hinR env38 1 h38_0) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self env38 21027 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e1 2 (by simp [e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e1 21028 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e2 3 (by simp [e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e2 21029 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e3 4 (by simp [e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e3 21030 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e4 5 (by simp [e4, e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e4 21031 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e5 6 (by simp [e5, e4, e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self e5 21032 _) (bool_val_valid true))
            apply mc_block; apply mc_block
            apply mc_bind (prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by
                have h : e6 27 = some (u256Val 0) := by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_27, hy0]
                exact h)) (u256_scalar_valid 0))
              (scalar_ref_const_eval (u256_scalar_valid 0)) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self e6 70 _) (bool_val_valid true))
            apply mc_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
            apply mc_jump_hit (ref_local_eval (env_set_self e7 68 _) (u256_val_valid 0)) (u256_val_hasType 0)
            exact Steps.refl _
          · have hy_nz : y.toNat ≠ 0 := fun h => hy0 (BitVec.eq_of_toNat_eq h)
            let q := BitVec.ofNat 256 (x.toNat / y.toNat)
            let rem := x - q * y
            have hrem_eq : rem = EthLib.Execution.Evm.mod x y := by
              unfold EthLib.Execution.Evm.mod; simp only [hy0, ↓reduceIte]
              apply BitVec.eq_of_toNat_eq
              have hdiv_le : x.toNat / y.toNat * y.toNat ≤ x.toNat := Nat.div_mul_le_self _ _
              have hq_lt : x.toNat / y.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) x.isLt
              have hprod_lt : x.toNat / y.toNat * y.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt hdiv_le x.isLt
              have hrem_nat : x.toNat - x.toNat / y.toNat * y.toNat = x.toNat % y.toNat := by
                have := Nat.div_add_mod x.toNat y.toNat; rw [Nat.mul_comm] at this; omega
              have hrem_lt : x.toNat % y.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.mod_le _ _) x.isLt
              simp only [rem, q, BitVec.toNat_sub, BitVec.toNat_mul, BitVec.toNat_ofNat, BitVec.toNat_umod,
                Nat.mod_eq_of_lt hq_lt, Nat.mod_eq_of_lt hprod_lt]
              rw [show 2 ^ 256 - x.toNat / y.toNat * y.toNat + x.toNat =
                (x.toNat - x.toNat / y.toNat * y.toNat) + 2 ^ 256 by omega,
                Nat.add_mod_right, hrem_nat, Nat.mod_eq_of_lt hrem_lt]
            let e7 := e6.set 70 (.scalar (.bool false))
            let e8 := e7.set 69 (.scalar .unit)
            let e9 := e8.set 74 (u256Val q)
            let e10 := e9.set 75 (u256Val (q * y))
            let e11 := e10.set 76 (u256Val rem)
            let e12 := e11.set 68 (u256Val rem)
            refine ⟨e12.set 44 (u256Val rem), stG, ?_, hvG, hbG, hregsG, hstackG, hlrR_G, hlrS_G,
              hpres_stG, hgasG', hregOtherG,
              by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_5],
              by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_8],
              by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_11],
              by rw [show arithBasicSpec 6 x y = rem from hrem_eq.symm]; exact env_set_self e12 44 _⟩
            dsimp only [blk44Code, afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic, commitCode]
            apply mc_block
            apply mc_bind (by simpa using hinR env38 1 h38_0) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self env38 21027 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e1 2 (by simp [e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e1 21028 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e2 3 (by simp [e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e2 21029 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e3 4 (by simp [e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e3 21030 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e4 5 (by simp [e4, e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e4 21031 _) (bool_val_valid false))
            apply mc_bind (by simpa using hinR e5 6 (by simp [e5, e4, e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self e5 21032 _) (bool_val_valid true))
            apply mc_block; apply mc_block
            apply mc_bind (prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h38_27])) (u256_scalar_valid y))
              (scalar_ref_const_eval (u256_scalar_valid 0))
              (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by exact_mod_cast hy_nz))) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self e6 70 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_bind (prim_u256_udiv_eval hy_nz
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_22])) (u256_scalar_valid x))
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_27])) (u256_scalar_valid y))) (u256_val_hasType q)
            apply mc_bind (prim_u256_mul_wrap_eval
              (scalar_ref_local_eval (scalarEnv_of_env (env_set_self e8 74 _)) (u256_scalar_valid q))
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_27])) (u256_scalar_valid y))) (u256_val_hasType _)
            apply mc_bind (prim_u256_sub_wrap_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_22])) (u256_scalar_valid x))
              (scalar_ref_local_eval (scalarEnv_of_env (env_set_self e9 75 _)) (u256_scalar_valid _))) (u256_val_hasType rem)
            apply mc_jump_hit (ref_local_eval (env_set_self e10 76 _) (u256_val_valid rem)) (u256_val_hasType rem)
            apply mc_jump_hit (ref_local_eval (env_set_self e11 68 _) (u256_val_valid rem)) (u256_val_hasType rem)
            exact Steps.refl _
        · -- SMOD (7)
          let e1 := env38.set 21027 (.scalar (.bool false))
          let e2 := e1.set 21028 (.scalar (.bool false))
          let e3 := e2.set 21029 (.scalar (.bool false))
          let e4 := e3.set 21030 (.scalar (.bool false))
          let e5 := e4.set 21031 (.scalar (.bool false))
          let e6 := e5.set 21032 (.scalar (.bool false))
          let res := EthLib.Execution.Evm.smod x y
          let e7 := e6.set 79 (u256Val res)
          refine ⟨e7.set 44 (u256Val res), stGc, ?_, hvGc, hbGc, hregsGc, hstackGc, hlrR_Gc, hlrS_Gc,
            hotherGc, hgasGc, hregOtherGc,
            by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_5],
            by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_8],
            by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h38_11],
            by simpa [arithBasicSpec, res] using env_set_self e7 44 (u256Val res)⟩
          dsimp only [blk44Code, afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic, commitCode]
          apply mc_block
          apply mc_bind (by simpa using hinR env38 1 h38_0) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self env38 21027 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e1 2 (by simp [e1, env_set_ne, h38_0])) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e1 21028 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e2 3 (by simp [e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e2 21029 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e3 4 (by simp [e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e3 21030 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e4 5 (by simp [e4, e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e4 21031 _) (bool_val_valid false))
          apply mc_bind (by simpa using hinR e5 6 (by simp [e5, e4, e3, e2, e1, env_set_ne, h38_0])) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self e5 21032 _) (bool_val_valid false))
          apply mc_call (cargs := [u256Val x, u256Val y])
            (by
              have hx6 : (e5.set 21032 (.scalar (.bool false))) 22 = some (u256Val x) := by simp [e5, e4, e3, e2, e1, env_set_ne, h38_22]
              have hy6 : (e5.set 21032 (.scalar (.bool false))) 27 = some (u256Val y) := by simp [e5, e4, e3, e2, e1, env_set_ne, h38_27]
              simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
                ref_local_eval hx6 (u256_val_valid x), ref_local_eval hy6 (u256_val_valid y)])
            (call_opSmod stG x y hvG).1 (u256_val_hasType res)
          apply mc_jump_hit (ref_local_eval (env_set_self e6 79 _) (u256_val_valid res)) (u256_val_hasType res)
          exact Steps.refl _
      obtain ⟨env44, st44, hseg44, hv44, hb44, hregs44, hstack44, hlrR44, hlrS44,
          hother44, hgas44, hregOther44, h44_5, h44_8, h44_11, h44_res⟩ := hblk44
      have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
          .ok (.next { e with
            stack := ⟨arithBasicSpec op x y :: e.stack.val.drop 2,
              by have := e.stack.property; simp only [List.length_cons, List.length_drop]; omega⟩,
            gas := e.gas - arithBasicGas op, pc := e.pc + 1 }) := by
        rw [hstep_eth, ethlib_binaryOp_ge2 _ _ _ hsp_ge2]
        simp [hle, x, y, Functor.map, Except.map]
      obtain ⟨after, hcommit, hout⟩ :=
        mc_commit_bin_ret0 (iSub1 := 82) (iCast := 83) (iLoadS := 84) (iElpS := 85) (iStoreS := 86)
          (iLoadR1 := 87) (iElpSp := 88) (iSubSp := 89) (iStoreSp := 90) (iLoadR2 := 91)
          (iElpPc := 92) (iLoadPc := 93) (iAddPc := 94) (iStorePc := 95) (resId := 44)
          hrel hpc hsp_ge2 hle hv44 hb44 hregs44 hstack44 hlrR44 hlrS44 hother44 hgas44 hregOther44
          h44_5 h44_8 h44_11 h44_res (by decide) hstep_ok
      refine ⟨statusRunning, after, by decide, ?_, hout⟩
      apply mc_start (fn := Generated.fn_stepArithBasic) rfl hacc
      refine mc_trans hprol ?_
      dsimp only [restBody, Generated.fn_stepArithBasic]
      apply mc_block
      apply mc_bind hcmp13 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env11 13 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      refine mc_trans hreadX (mc_trans hreadY (mc_trans hseg28 ?_))
      dsimp only [afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic]
      apply mc_block
      apply mc_call hcg_args hcg (bool_val_hasType true)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env28 39 _) (bool_val_valid true))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env39 40 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      exact mc_trans hseg44 hcommit
    · -- Out of gas: return `statusOutOfGas = 4`
      have hok_f : decide (arithBasicGas op ≤ e.gas) = false := decide_eq_false hle
      have hng : (if arithBasicGas op ≤ e.gas then e.gas - arithBasicGas op else 0) = 0 := ite_eq_right hle
      rw [hok_f] at hcg
      rw [hng] at hgasG
      let after := Memory.cleanupReusing st.nextId stG
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
        have hoff := hrel.regsReg.1
        simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
          (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]
        exact hgasG
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
        rw [hstep_eth, ethlib_binaryOp_ge2 _ _ _ hsp_ge2]
        simp [hle, Functor.map, Except.map]
      refine ⟨statusOutOfGas, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          hstep_err (by decide) hgas0_after⟩
      apply mc_start (fn := Generated.fn_stepArithBasic) rfl hacc
      refine mc_trans hprol ?_
      dsimp only [restBody, Generated.fn_stepArithBasic]
      apply mc_block
      apply mc_bind hcmp13 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env11 13 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      refine mc_trans hreadX (mc_trans hreadY (mc_trans hseg28 ?_))
      dsimp only [afterGasCalc, afterReads, restBody, Generated.fn_stepArithBasic]
      apply mc_block
      apply mc_call hcg_args hcg (bool_val_hasType false)
      let e39 := env28.set 39 (.scalar (.bool false))
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env28 39 _) (bool_val_valid false))) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self e39 40 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide : 4 < 256))

/-! ## Additional stack-pointer & commit combinators (shared with `StepCmpBitwise`) -/

/-- Computes `&stack[sp - d]` into local `bElp`. -/
theorem mc_calc_stack_ptr_seg {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {bSub bCast bLoadPtr bElp d slotSId : Nat} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {next : Code}
    (hvalid : st.valid = true) (hstack : StackRegion st b.stackAddr)
    (hd_pos : 1 ≤ d) (hd_le : d ≤ e.stack.val.length)
    (hslotS : Memory.load st (.pointer (.pointer false false stackPtrTy) ⟨slotSId, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr))
    (hsp_env : env 11 = some (u64Val e.stack.val.length))
    (h8_env : env 8 = some (.pointer (.pointer false false stackPtrTy) ⟨slotSId, 0⟩))
    (hne8_sub : 8 ≠ bSub) (hne8_cast : 8 ≠ bCast) (hne_cl : bCast ≠ bLoadPtr) :
    ∃ env',
      Steps prog
        (.suspended ⟨⟨retTy, mark, args, ⟨
          .bind bSub u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 d))))) <|
          .bind bCast u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local bSub)))) <|
          .bind bLoadPtr stackPtrTy (.memory (.load (.local 8))) <|
          .bind bElp (.pointer true false u256Ty) (.memory (.elementPointer (.local bLoadPtr) (.local bCast))) <|
          next, env, st, frames⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨retTy, mark, args, ⟨next, env', st, frames⟩⟩, [], .reuse⟩) ∧
      env' bElp = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - d)⟩) ∧
      (∀ id, id ≠ bSub → id ≠ bCast → id ≠ bLoadPtr → id ≠ bElp → env' id = env id) := by
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hd_lt : d < 2 ^ 64 := by omega
  have hidx_lt : e.stack.val.length - d < 1024 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hidx_64 : e.stack.val.length - d < 2 ^ 64 := by omega
  have hsub : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 11) (.constant (.int false 64 d)))).eval args env st =
      (.ok (u64Val (e.stack.val.length - d)), st) :=
    prim_arith_unchecked_eval (op := .sub) (w := 64) (a := (e.stack.val.length : Nat)) (b := (d : Nat))
      (c := ((e.stack.val.length - d : Nat) : Int))
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using hsp_env)) (u64_scalar_valid hsp_lt))
      (scalar_ref_const_eval (u64_scalar_valid hd_lt))
      (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hidx_64)
  let e1 := env.set bSub (u64Val (e.stack.val.length - d))
  have hcast : (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local bSub))).eval args e1 st =
      (.ok (u64Val (e.stack.val.length - d)), st) :=
    prim_cast_unchecked_eval (m := 64) (x := (e.stack.val.length - d : Nat))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e1, u64Val, env_set_self])) (u64_scalar_valid hidx_64))
      (by omega) (by exact_mod_cast hidx_64)
  let e2 := e1.set bCast (u64Val (e.stack.val.length - d))
  have h8_e2 : e2 8 = some (.pointer (.pointer false false stackPtrTy) ⟨slotSId, 0⟩) := by
    dsimp only [e2, e1]; rw [env_set_ne _ _ _ _ hne8_cast, env_set_ne _ _ _ _ hne8_sub]; exact h8_env
  let e3 := e2.set bLoadPtr (.pointer stackPtrTy b.stackAddr)
  have help : Memory.elementPointer st (.pointer stackPtrTy b.stackAddr) (e.stack.val.length - d) =
      .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - d)⟩) :=
    stack_elementPointer hvalid hstack hidx_lt
  let e4 := e3.set bElp (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - d)⟩)
  refine ⟨e4, ?_, env_set_self e3 bElp _,
    fun id h1 h2 h3 h4 => by
      dsimp only [e4, e3, e2, e1]
      rw [env_set_ne _ _ _ _ h4, env_set_ne _ _ _ _ h3, env_set_ne _ _ _ _ h2, env_set_ne _ _ _ _ h1]⟩
  apply mc_bind hsub (u64_val_hasType hidx_64)
  apply mc_bind hcast (u64_val_hasType hidx_64)
  apply mc_bind (prim_load_eval (ref_local_eval h8_e2 (ptr_val_valid _ _ _ _)) hslotS) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self e2 bLoadPtr _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by rw [env_set_ne _ _ _ _ hne_cl]; exact env_set_self e1 bCast _) (u64_val_valid hidx_64)) help) (ptr_val_hasType _ _ _ _)
  exact Steps.refl _

/-- Commits a `d`-ary op (`d ≥ 2`, e.g. binary `d = 2` or ternary `d = 3`) whose destination
    stack pointer `&stack[sp - d]` is already in `ptrId` and result in `resId`. -/
theorem mc_commit_storePtr_drop_ret0 {st stCur : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {args : List Value} {env : MemoryAir.Env} {res : U256} {cost d : Nat}
    {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {ptrId resId iStoreS iLoadR1 iElpSp iSubSp iStoreSp iLoadR2 iElpPc iLoadPc iAddPc iStorePc : Nat}
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hd : 2 ≤ d) (hsp : d ≤ e.stack.val.length) (hcost : cost ≤ e.gas)
    (hvalidCur : stCur.valid = true)
    (hbCur : HeapBoundedBy stCur.heap st.nextId st.nextAddress)
    (hregsCur : RegsRegion stCur b.regsAddr) (hstackCur : StackRegion stCur b.stackAddr)
    (hslotR : Memory.load stCur (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr))
    (hotherCur : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stCur.heap.lookup id = st.heap.lookup id)
    (hgasCur : Memory.load stCur (regPtr b regGas) = .ok (u64Val (e.gas - cost)))
    (hregOther : ∀ j, j ≠ regGas → Memory.load stCur (regPtr b j) = Memory.load st (regPtr b j))
    (henv5 : env 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩))
    (henv11 : env 11 = some (u64Val e.stack.val.length))
    (henvPtr : env ptrId = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - d)⟩))
    (henvRes : env resId = some (u256Val res))
    (hdisj :
      5 ≠ iStoreS ∧ 11 ≠ iStoreS ∧ 11 ≠ iLoadR1 ∧ 11 ≠ iElpSp ∧ iElpSp ≠ iSubSp ∧
      5 ≠ iLoadR1 ∧ 5 ≠ iElpSp ∧ 5 ≠ iSubSp ∧ 5 ≠ iStoreSp ∧ iElpPc ≠ iLoadPc ∧ iElpPc ≠ iAddPc)
    (hstep : EthLib.Execution.Evm.step .fusaka e =
      .ok (.next { e with
        stack := ⟨res :: e.stack.val.drop d, by have := e.stack.property; simp only [List.length_cons, List.length_drop]; omega⟩,
        gas := e.gas - cost, pc := e.pc + 1 })) :
    ∃ after,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨
          .bind iStoreS (.scalar .unit) (.memory (.store (.local ptrId) (.local resId))) <|
          .bind iLoadR1 regsPtrTy (.memory (.load (.local 5))) <|
          .bind iElpSp (.pointer true false u64Ty) (.memory (.elementPointer (.local iLoadR1) (.constant (.scalar (.int false 64 1))))) <|
          .bind iSubSp u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 ((d - 1 : Nat) : Int)))))) <|
          .bind iStoreSp (.scalar .unit) (.memory (.store (.local iElpSp) (.local iSubSp))) <|
          .bind iLoadR2 regsPtrTy (.memory (.load (.local 5))) <|
          .bind iElpPc (.pointer true false u64Ty) (.memory (.elementPointer (.local iLoadR2) (.constant (.scalar (.int false 64 0))))) <|
          .bind iLoadPc u64Ty (.memory (.load (.local iElpPc))) <|
          .bind iAddPc u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local iLoadPc) (.constant (.int false 64 1))))) <|
          .bind iStorePc (.scalar .unit) (.memory (.store (.local iElpPc) (.local iAddPc))) <|
          .ret (.constant (.scalar (.int false 8 0))), env, stCur, frames⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val statusRunning)) after) ∧
      StepOutcomeRel st after b statusRunning e 3072 := by
  rcases hdisj with ⟨hd5_s, hd11_s, hd11_r1, hd11_esp, hdesp_sub, hd5_r1, hd5_esp, hd5_sub, hd5_ssp, hdpc_l, hdpc_a⟩
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hdm1_lt : d - 1 < 2 ^ 64 := by omega
  have hsp_md_lt : e.stack.val.length - d < 1024 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hsp_new_64 : e.stack.val.length - (d - 1) < 2 ^ 64 := by omega
  have hpc_64 : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc1_32 : e.pc + 1 < 2 ^ 32 := by have := hrel.codeBound; omega
  have hpc1_64 : e.pc + 1 < 2 ^ 64 := by omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  obtain ⟨st1, hst1, hv1, _, _, hstack1, hst1_val, hst1_othS, hst1_othA⟩ :=
    stack_store_ok (w := res) hvalidCur hstackCur hsp_md_lt
  have hb1 := heapBoundedBy_of_store hbCur hst1
  have hregs1 : RegsRegion st1 b.regsAddr :=
    regsRegion_of_lookup_eq hregsCur (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)
  have hslotR1 : Memory.load st1 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
    (Memory.load_eq_of_lookup stCur st1 false false regsPtrTy ⟨st.nextId, 0⟩ (hst1_othA st.nextId (by omega))).trans hslotR
  have helpSp : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 1 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
    regs_elementPointer hv1 hregs1 (by decide)
  obtain ⟨st2, hst2, hv2, _, _, hregs2, hsp2_val, hsp2_othR, hsp2_othA⟩ :=
    regs_store_ok hv1 hregs1 (i := regSp) (v := e.stack.val.length - (d - 1)) (by decide) hsp_new_64
  have hb2 := heapBoundedBy_of_store hb1 hst2
  have hslotR2 : Memory.load st2 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
    (Memory.load_eq_of_lookup st1 st2 false false regsPtrTy ⟨st.nextId, 0⟩ (hsp2_othA st.nextId (by omega))).trans hslotR1
  have helpPc : Memory.elementPointer st2 (.pointer regsPtrTy b.regsAddr) 0 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
    regs_elementPointer hv2 hregs2 (by decide)
  have hpc_st2 : Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) = .ok (u64Val e.pc) := by
    have h1 := hsp2_othR regPc (by decide)
    have h2 := Memory.load_eq_of_lookup stCur st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩
      (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)
    have h3 := hregOther regPc (by decide)
    have hoff := hrel.regsReg.1
    have hpc0 := hrel.pcEq
    simp only [regPtr, regPc, hoff, Nat.zero_add] at h3 hpc0
    exact h1.trans (h2.trans (h3.trans hpc0))
  obtain ⟨st3, hst3, hv3, _, _, hregs3, hpc3_val, hpc3_othR, hpc3_othA⟩ :=
    regs_store_ok hv2 hregs2 (i := regPc) (v := e.pc + 1) (by decide) hpc1_64
  have hb3 := heapBoundedBy_of_store hb2 hst3
  let newStack : Stack := ⟨res :: e.stack.val.drop d, by have := e.stack.property; simp only [List.length_cons, List.length_drop]; omega⟩
  have hnewLen : newStack.val.length = e.stack.val.length - (d - 1) := by simp [newStack, List.length_drop]; omega
  have hstack3 : StackRegion st3 b.stackAddr :=
    stackRegion_of_lookup_eq hstack1
      ((hpc3_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj)).trans
       (hsp2_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj)))
  have hoffR := hrel.regsReg.1
  have hoffS := hrel.stackReg.1
  have hreg3_other : ∀ j, j ≠ regPc → j ≠ regSp → j ≠ regGas → Memory.load st3 (regPtr b j) = Memory.load st (regPtr b j) := by
    intro j hjp hjs hjg
    simp only [regPtr, hoffR, Nat.zero_add]
    rw [hpc3_othR j hjp, hsp2_othR j hjs,
      Memory.load_eq_of_lookup stCur st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * j⟩ (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)]
    simpa [regPtr, hoffR] using hregOther j hjg
  have hframe : FrameRel (Memory.cleanupReusing st.nextId st3) b { e with stack := newStack, gas := e.gas - cost, pc := e.pc + 1 } 3072 :=
    frameRel_of_regs_stack_update hrel hv3 hb3 hregs3 hstack3 hpc1_32 (by have := hrel.gasBound; omega)
      (fun id hid hneR hneS => by
        rw [hpc3_othA id hneR, hsp2_othA id hneR, hst1_othA id hneS, hotherCur id hid hneR])
      (by simpa [regPtr, regPc, hoffR] using hpc3_val)
      (by rw [hnewLen]; simp only [regPtr, regSp, hoffR, Nat.zero_add]; rw [hpc3_othR regSp (by decide)]; exact hsp2_val)
      (by simp only [regPtr, regGas, hoffR, Nat.zero_add]; rw [hpc3_othR regGas (by decide), hsp2_othR regGas (by decide),
            Memory.load_eq_of_lookup stCur st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)]
          simpa [regPtr, regGas, hoffR] using hgasCur)
      (by rw [hreg3_other regMemLen (by decide) (by decide) (by decide)]; exact hrel.memLenEq)
      (by rw [hreg3_other regMemCap (by decide) (by decide) (by decide)]; exact hrel.memCapEq)
      (by rw [hreg3_other regCodeLen (by decide) (by decide) (by decide)]; exact hrel.codeLenEq)
      (by rw [hreg3_other regCalldataLen (by decide) (by decide) (by decide)]; exact hrel.calldataLenEq)
      (by rw [hreg3_other regReturndataLen (by decide) (by decide) (by decide)]; exact hrel.returndataLenEq)
      (by
        intro i hi
        have hluS : st3.heap.lookup b.stackAddr.allocation = st1.heap.lookup b.stackAddr.allocation :=
          (hpc3_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj)).trans
            (hsp2_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj))
        simp only [stackPtr, hoffS, Nat.zero_add]
        rw [Memory.load_eq_of_lookup st1 st3 true false u256Ty ⟨b.stackAddr.allocation, 32 * (newStack.val.length - 1 - i)⟩ hluS]
        cases i with
        | zero =>
          have hidx : newStack.val.length - 1 - 0 = e.stack.val.length - d := by omega
          rw [hidx]; exact hst1_val
        | succ k =>
          have hidx : newStack.val.length - 1 - (k + 1) = e.stack.val.length - 1 - (k + d) := by omega
          have hne : e.stack.val.length - 1 - (k + d) ≠ e.stack.val.length - d := by omega
          rw [hidx, hst1_othS _ hne,
            Memory.load_eq_of_lookup st stCur true false u256Ty
              ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - (k + d))⟩
              (hotherCur b.stackAddr.allocation hstack_lt (Ne.symm hrel.regsStackDisj))]
          have heq_elem : newStack.val[k + 1] = e.stack.val[k + d]'(by omega) := by
            have hdk : d + k = k + d := by omega
            simp only [newStack, List.getElem_cons_succ, List.getElem_drop, hdk]
          rw [heq_elem]
          simpa [stackPtr, hoffS] using hrel.stackEq (k + d) (by omega))
  refine ⟨Memory.cleanupReusing st.nextId st3, ?_, by unfold StepOutcomeRel; simp only [↓reduceIte]; exact ⟨_, hstep, hframe⟩⟩
  let e1 := env.set iStoreS (.scalar .unit)
  let e2 := e1.set iLoadR1 (.pointer regsPtrTy b.regsAddr)
  let e3 := e2.set iElpSp (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)
  have hsubSp : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 11) (.constant (.int false 64 ((d - 1 : Nat) : Int))))).eval args e3 st1 =
      (.ok (u64Val (e.stack.val.length - (d - 1))), st1) :=
    prim_arith_unchecked_eval (op := .sub) (w := 64) (a := (e.stack.val.length : Nat)) (b := ((d - 1 : Nat) : Int))
      (c := ((e.stack.val.length - (d - 1) : Nat) : Int))
      (scalar_ref_local_eval (scalarEnv_of_env (by
        dsimp only [e3, e2, e1]
        rw [env_set_ne _ _ _ _ hd11_esp, env_set_ne _ _ _ _ hd11_r1, env_set_ne _ _ _ _ hd11_s]
        simpa [u64Val] using henv11)) (u64_scalar_valid hsp_lt))
      (scalar_ref_const_eval (u64_scalar_valid hdm1_lt))
      (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hsp_new_64)
  let e4 := e3.set iSubSp (u64Val (e.stack.val.length - (d - 1)))
  let e5 := e4.set iStoreSp (.scalar .unit)
  let e6 := e5.set iLoadR2 (.pointer regsPtrTy b.regsAddr)
  let e7 := e6.set iElpPc (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩)
  let e8 := e7.set iLoadPc (u64Val e.pc)
  have haddPc : (MemoryAir.Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local iLoadPc) (.constant (.int false 64 1)))).eval args e8 st2 =
      (.ok (u64Val (e.pc + 1)), st2) :=
    prim_arith_unchecked_eval (op := .add) (w := 64) (a := (e.pc : Nat)) (b := (1 : Nat))
      (c := ((e.pc + 1 : Nat) : Int))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, u64Val, env_set_self])) (u64_scalar_valid hpc_64))
      (scalar_ref_const_eval (u64_scalar_valid (by decide)))
      (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hpc1_64)
  let e9 := e8.set iAddPc (u64Val (e.pc + 1))
  have h5_e1 : e1 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by
    dsimp only [e1]; rw [env_set_ne _ _ _ _ hd5_s]; exact henv5
  have h5_e5 : e5 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by
    dsimp only [e5, e4, e3, e2]
    rw [env_set_ne _ _ _ _ hd5_ssp, env_set_ne _ _ _ _ hd5_sub, env_set_ne _ _ _ _ hd5_esp, env_set_ne _ _ _ _ hd5_r1]; exact h5_e1
  have hsp_e4 : e4 iElpSp = some (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) := by
    dsimp only [e4]; rw [env_set_ne _ _ _ _ hdesp_sub]; exact env_set_self e2 iElpSp _
  have hpc_e9 : e9 iElpPc = some (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) := by
    dsimp only [e9, e8]; rw [env_set_ne _ _ _ _ hdpc_a, env_set_ne _ _ _ _ hdpc_l]; exact env_set_self e6 iElpPc _
  apply mc_bind (prim_store_eval (ref_local_eval henvPtr (ptr_val_valid _ _ _ _))
    (ref_local_eval henvRes (u256_val_valid res)) hst1) unit_val_hasType
  apply mc_bind (prim_load_eval (ref_local_eval h5_e1 (ptr_val_valid _ _ _ _)) hslotR1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self e1 iLoadR1 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by decide : 1 < 2 ^ 64))) helpSp) (ptr_val_hasType _ _ _ _)
  apply mc_bind hsubSp (u64_val_hasType hsp_new_64)
  apply mc_bind (prim_store_eval (ref_local_eval hsp_e4 (ptr_val_valid _ _ _ _))
    (ref_local_eval (env_set_self e3 iSubSp _) (u64_val_valid hsp_new_64)) hst2) unit_val_hasType
  apply mc_bind (prim_load_eval (ref_local_eval h5_e5 (ptr_val_valid _ _ _ _)) hslotR2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self e5 iLoadR2 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by decide : 0 < 2 ^ 64))) helpPc) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self e6 iElpPc _) (ptr_val_valid _ _ _ _)) hpc_st2) (u64_val_hasType hpc_64)
  apply mc_bind haddPc (u64_val_hasType hpc1_64)
  apply mc_bind (prim_store_eval (ref_local_eval hpc_e9 (ptr_val_valid _ _ _ _))
    (ref_local_eval (env_set_self e8 iAddPc _) (u64_val_valid hpc1_64)) hst3) unit_val_hasType
  exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide : 0 < 256))

/-- Commits a unary op (`stack[sp - 1] := res`, `regs[regPc] := pc + 1`, `return 0`) whose
    destination stack pointer `&stack[sp - 1]` is in `ptrId` and result in `resId`. -/
theorem mc_commit_storePtr_unary_ret0 {st stCur : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {args : List Value} {env : MemoryAir.Env} {res : U256} {cost : Nat}
    {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {ptrId resId iStoreS iLoadR iElpPc iLoadPc iAddPc iStorePc : Nat}
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hsp : 1 ≤ e.stack.val.length) (hcost : cost ≤ e.gas)
    (hvalidCur : stCur.valid = true)
    (hbCur : HeapBoundedBy stCur.heap st.nextId st.nextAddress)
    (hregsCur : RegsRegion stCur b.regsAddr) (hstackCur : StackRegion stCur b.stackAddr)
    (hslotR : Memory.load stCur (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr))
    (hotherCur : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stCur.heap.lookup id = st.heap.lookup id)
    (hgasCur : Memory.load stCur (regPtr b regGas) = .ok (u64Val (e.gas - cost)))
    (hregOther : ∀ j, j ≠ regGas → Memory.load stCur (regPtr b j) = Memory.load st (regPtr b j))
    (henv5 : env 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩))
    (henvPtr : env ptrId = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1)⟩))
    (henvRes : env resId = some (u256Val res))
    (hdisj : 5 ≠ iStoreS ∧ iElpPc ≠ iLoadPc ∧ iElpPc ≠ iAddPc)
    (hstep : EthLib.Execution.Evm.step .fusaka e =
      .ok (.next { e with
        stack := ⟨res :: e.stack.val.tail, by
          have hp := e.stack.property
          cases h : e.stack.val with
          | nil => simp [h] at hsp
          | cons _ _ => simp [h] at hp ⊢; exact hp⟩,
        gas := e.gas - cost, pc := e.pc + 1 })) :
    ∃ after,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨
          .bind iStoreS (.scalar .unit) (.memory (.store (.local ptrId) (.local resId))) <|
          .bind iLoadR regsPtrTy (.memory (.load (.local 5))) <|
          .bind iElpPc (.pointer true false u64Ty) (.memory (.elementPointer (.local iLoadR) (.constant (.scalar (.int false 64 0))))) <|
          .bind iLoadPc u64Ty (.memory (.load (.local iElpPc))) <|
          .bind iAddPc u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local iLoadPc) (.constant (.int false 64 1))))) <|
          .bind iStorePc (.scalar .unit) (.memory (.store (.local iElpPc) (.local iAddPc))) <|
          .ret (.constant (.scalar (.int false 8 0))), env, stCur, frames⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val statusRunning)) after) ∧
      StepOutcomeRel st after b statusRunning e 3072 := by
  rcases hdisj with ⟨hd5_s, hdpc_l, hdpc_a⟩
  have hsp_m1_lt : e.stack.val.length - 1 < 1024 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hpc_64 : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc1_32 : e.pc + 1 < 2 ^ 32 := by have := hrel.codeBound; omega
  have hpc1_64 : e.pc + 1 < 2 ^ 64 := by omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  obtain ⟨st1, hst1, hv1, _, _, hstack1, hst1_val, hst1_othS, hst1_othA⟩ :=
    stack_store_ok (w := res) hvalidCur hstackCur hsp_m1_lt
  have hb1 := heapBoundedBy_of_store hbCur hst1
  have hregs1 : RegsRegion st1 b.regsAddr :=
    regsRegion_of_lookup_eq hregsCur (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)
  have hslotR1 : Memory.load st1 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
    (Memory.load_eq_of_lookup stCur st1 false false regsPtrTy ⟨st.nextId, 0⟩ (hst1_othA st.nextId (by omega))).trans hslotR
  have helpPc : Memory.elementPointer st1 (.pointer regsPtrTy b.regsAddr) 0 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
    regs_elementPointer hv1 hregs1 (by decide)
  have hpc_st1 : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) = .ok (u64Val e.pc) := by
    have h2 := Memory.load_eq_of_lookup stCur st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * 0⟩
      (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)
    have h3 := hregOther regPc (by decide)
    have hoff := hrel.regsReg.1
    have hpc0 := hrel.pcEq
    simp only [regPtr, regPc, hoff, Nat.zero_add] at h3 hpc0
    exact h2.trans (h3.trans hpc0)
  obtain ⟨st2, hst2, hv2, _, _, hregs2, hpc2_val, hpc2_othR, hpc2_othA⟩ :=
    regs_store_ok hv1 hregs1 (i := regPc) (v := e.pc + 1) (by decide) hpc1_64
  have hb2 := heapBoundedBy_of_store hb1 hst2
  let newStack : Stack := ⟨res :: e.stack.val.tail, by
    have hp := e.stack.property
    cases h : e.stack.val with
    | nil => simp [h] at hsp
    | cons _ _ => simp [h] at hp ⊢; exact hp⟩
  have hnewLen : newStack.val.length = e.stack.val.length := by
    cases h : e.stack.val with
    | nil => simp [h] at hsp
    | cons _ _ => simp [newStack, h]
  have hstack2 : StackRegion st2 b.stackAddr :=
    stackRegion_of_lookup_eq hstack1 (hpc2_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj))
  have hoffR := hrel.regsReg.1
  have hoffS := hrel.stackReg.1
  have hreg2_other : ∀ j, j ≠ regPc → j ≠ regGas → Memory.load st2 (regPtr b j) = Memory.load st (regPtr b j) := by
    intro j hjp hjg
    simp only [regPtr, hoffR, Nat.zero_add]
    rw [hpc2_othR j hjp,
      Memory.load_eq_of_lookup stCur st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * j⟩ (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)]
    simpa [regPtr, hoffR] using hregOther j hjg
  have hframe : FrameRel (Memory.cleanupReusing st.nextId st2) b { e with stack := newStack, gas := e.gas - cost, pc := e.pc + 1 } 3072 :=
    frameRel_of_regs_stack_update hrel hv2 hb2 hregs2 hstack2 hpc1_32 (by have := hrel.gasBound; omega)
      (fun id hid hneR hneS => by
        rw [hpc2_othA id hneR, hst1_othA id hneS, hotherCur id hid hneR])
      (by simpa [regPtr, regPc, hoffR] using hpc2_val)
      (by rw [hnewLen, hreg2_other regSp (by decide) (by decide)]; exact hrel.spEq)
      (by simp only [regPtr, regGas, hoffR, Nat.zero_add]; rw [hpc2_othR regGas (by decide),
            Memory.load_eq_of_lookup stCur st1 true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (hst1_othA b.regsAddr.allocation hrel.regsStackDisj)]
          simpa [regPtr, regGas, hoffR] using hgasCur)
      (by rw [hreg2_other regMemLen (by decide) (by decide)]; exact hrel.memLenEq)
      (by rw [hreg2_other regMemCap (by decide) (by decide)]; exact hrel.memCapEq)
      (by rw [hreg2_other regCodeLen (by decide) (by decide)]; exact hrel.codeLenEq)
      (by rw [hreg2_other regCalldataLen (by decide) (by decide)]; exact hrel.calldataLenEq)
      (by rw [hreg2_other regReturndataLen (by decide) (by decide)]; exact hrel.returndataLenEq)
      (by
        intro i hi
        have hluS : st2.heap.lookup b.stackAddr.allocation = st1.heap.lookup b.stackAddr.allocation :=
          hpc2_othA b.stackAddr.allocation (Ne.symm hrel.regsStackDisj)
        simp only [stackPtr, hoffS, Nat.zero_add]
        rw [Memory.load_eq_of_lookup st1 st2 true false u256Ty ⟨b.stackAddr.allocation, 32 * (newStack.val.length - 1 - i)⟩ hluS]
        cases i with
        | zero =>
          have hidx : newStack.val.length - 1 - 0 = e.stack.val.length - 1 := by omega
          rw [hidx]; exact hst1_val
        | succ k =>
          have hidx : newStack.val.length - 1 - (k + 1) = e.stack.val.length - 1 - (k + 1) := by omega
          have hne : e.stack.val.length - 1 - (k + 1) ≠ e.stack.val.length - 1 := by omega
          rw [hidx, hst1_othS _ hne,
            Memory.load_eq_of_lookup st stCur true false u256Ty
              ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 1 - (k + 1))⟩
              (hotherCur b.stackAddr.allocation hstack_lt (Ne.symm hrel.regsStackDisj))]
          have heq_elem : newStack.val[k + 1] = e.stack.val[k + 1]'(by omega) := by
            simp only [newStack, List.getElem_cons_succ, List.getElem_tail]
          rw [heq_elem]
          simpa [stackPtr, hoffS] using hrel.stackEq (k + 1) (by omega))
  refine ⟨Memory.cleanupReusing st.nextId st2, ?_, by unfold StepOutcomeRel; simp only [↓reduceIte]; exact ⟨_, hstep, hframe⟩⟩
  let e1 := env.set iStoreS (.scalar .unit)
  let e2 := e1.set iLoadR (.pointer regsPtrTy b.regsAddr)
  let e3 := e2.set iElpPc (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩)
  let e4 := e3.set iLoadPc (u64Val e.pc)
  have haddPc : (MemoryAir.Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local iLoadPc) (.constant (.int false 64 1)))).eval args e4 st1 =
      (.ok (u64Val (e.pc + 1)), st1) :=
    prim_arith_unchecked_eval (op := .add) (w := 64) (a := (e.pc : Nat)) (b := (1 : Nat))
      (c := ((e.pc + 1 : Nat) : Int))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e4, u64Val, env_set_self])) (u64_scalar_valid hpc_64))
      (scalar_ref_const_eval (u64_scalar_valid (by decide)))
      (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hpc1_64)
  let e5 := e4.set iAddPc (u64Val (e.pc + 1))
  have h5_e1 : e1 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by
    dsimp only [e1]; rw [env_set_ne _ _ _ _ hd5_s]; exact henv5
  have hpc_e5 : e5 iElpPc = some (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) := by
    dsimp only [e5, e4]; rw [env_set_ne _ _ _ _ hdpc_a, env_set_ne _ _ _ _ hdpc_l]; exact env_set_self e2 iElpPc _
  apply mc_bind (prim_store_eval (ref_local_eval henvPtr (ptr_val_valid _ _ _ _))
    (ref_local_eval henvRes (u256_val_valid res)) hst1) unit_val_hasType
  apply mc_bind (prim_load_eval (ref_local_eval h5_e1 (ptr_val_valid _ _ _ _)) hslotR1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self e1 iLoadR _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by decide : 0 < 2 ^ 64))) helpPc) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self e2 iElpPc _) (ptr_val_valid _ _ _ _)) hpc_st1) (u64_val_hasType hpc_64)
  apply mc_bind haddPc (u64_val_hasType hpc1_64)
  apply mc_bind (prim_store_eval (ref_local_eval hpc_e5 (ptr_val_valid _ _ _ _))
    (ref_local_eval (env_set_self e4 iAddPc _) (u64_val_valid hpc1_64)) hst2) unit_val_hasType
  exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide : 0 < 256))

/-! ## 2. `fn_stepArithExt` (id 10): `0x08..0x0b` (ADDMOD, MULMOD, EXP, SIGNEXTEND) -/

theorem call_stepArithExt (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hrange : 0x08 ≤ op ∧ op ≤ 0x0b) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_stepArithExt
          [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt : op < 256 := by omega
  have hbyte : byteAt e.code e.pc = UInt8.ofNat op := by
    apply UInt8.eq_of_toBitVec_eq; apply BitVec.eq_of_toNat_eq
    rw [show (UInt8.ofNat op).toBitVec.toNat = op by simp [UInt8.ofNat, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hop_lt]]
    exact hop_eq
  let args : List Value := [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr]
  have hacc : Generated.fn_stepArithExt.accepts args st = true := by
    simp [Function.accepts, Generated.fn_stepArithExt, args, hrel.stateValid, u8_val_hasType hop_lt]
  let restBody : Code :=
    match Generated.fn_stepArithExt.body with
    | .bind 0 _ _ (.bind 1 _ _ (.bind 2 _ _ (.bind 3 _ _ (.bind 4 _ _ (.bind 5 _ _
      (.bind 6 _ _ (.bind 7 _ _ (.bind 8 _ _ (.bind 9 _ _ (.bind 10 _ _ (.bind 11 _ _ r))))))))))) => r
    | _ => .ret (.constant (.scalar (.int false 8 0)))
  obtain ⟨env11, stP, hprol, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS,
      he0, he1, _, he5, he8, he11⟩ :=
    mc_twoPtr_prologue_seg (prog := Generated.functions) (retTy := u8Ty) (rest := restBody) hrel hop_lt
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpresP _ hregs_lt)
  have hstackP : StackRegion stP b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpresP _ hstack_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (hpresP _ hregs_lt)]
    simpa [regPtr, regGas, hoff, u64Val] using hrel.gasEq
  have hcases : (op = 8 ∨ op = 9) ∨ (op = 10 ∨ op = 11) := by omega
  rcases hcases with h89 | h1011
  · -- Branch 1: `ADDMOD (8)` or `MULMOD (9)`
    let ternFn : U256 → U256 → U256 → U256 := if op = 8 then EthLib.Execution.Evm.addmod else EthLib.Execution.Evm.mulmod
    have hstep_eth : EthLib.Execution.Evm.step .fusaka e = .next <$> ternaryOp 8 ternFn e := by
      rcases h89 with rfl | rfl
      · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
      · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
    let ternBody : Code :=
      match restBody with
      | .block 12 _ (.bind 13 _ _ (.block 14 _ _ (.branch _ tb _))) _ => tb
      | _ => .ret (.constant (.scalar (.int false 8 0)))
    let after12 : Code :=
      match restBody with
      | .block 12 _ _ r => r
      | _ => .ret (.constant (.scalar (.int false 8 0)))
    let fr12 : List (Control.Machine.Frame Ty Prim MemoryAir.Ref) := [.block 12 (.scalar .unit) after12]
    -- Reach `ternBody` inside block 12
    have hto_tern : ∃ envT,
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨restBody, env11, stP, []⟩⟩, [], .reuse⟩)
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨ternBody, envT, stP, fr12⟩⟩, [], .reuse⟩) ∧
        envT 0 = some (u8Val op) ∧ envT 1 = some (.pointer regsPtrTy b.regsAddr) ∧
        envT 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
        envT 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
        envT 11 = some (u64Val e.stack.val.length) := by
      rcases h89 with rfl | rfl
      · let e13 := env11.set 13 (.scalar (.bool true))
        let e14 := e13.set 14 (.scalar (.bool true))
        refine ⟨e14, ?_, by simp [e14, e13, env_set_ne, he0], by simp [e14, e13, env_set_ne, he1],
          by simp [e14, e13, env_set_ne, he5], by simp [e14, e13, env_set_ne, he8], by simp [e14, e13, env_set_ne, he11]⟩
        dsimp only [restBody, ternBody, after12, fr12, Generated.fn_stepArithExt]
        apply mc_block
        apply mc_bind (prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self env11 13 _) (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self e13 14 _) (bool_val_valid true))
        exact Steps.refl _
      · let e13 := env11.set 13 (.scalar (.bool false))
        let e16 := e13.set 16 (.scalar (.bool true))
        let e14 := e16.set 14 (.scalar (.bool true))
        refine ⟨e14, ?_, by simp [e14, e16, e13, env_set_ne, he0], by simp [e14, e16, e13, env_set_ne, he1],
          by simp [e14, e16, e13, env_set_ne, he5], by simp [e14, e16, e13, env_set_ne, he8], by simp [e14, e16, e13, env_set_ne, he11]⟩
        dsimp only [restBody, ternBody, after12, fr12, Generated.fn_stepArithExt]
        apply mc_block
        apply mc_bind (prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType false)
        apply mc_block
        apply mc_branch_false (ref_local_eval (env_set_self env11 13 _) (bool_val_valid false))
        apply mc_bind (prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
        apply mc_jump_hit (ref_local_eval (env_set_self e13 16 _) (bool_val_valid true)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self e16 14 _) (bool_val_valid true))
        exact Steps.refl _
    obtain ⟨envT, hsegT, hT0, hT1, hT5, hT8, hT11⟩ := hto_tern
    by_cases hsp3 : e.stack.val.length < 3
    · -- Stack underflow (`sp < 3`)
      have hcmp20 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 3)))).eval args envT stP =
          (.ok (.scalar (.bool true)), stP) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using hT11)) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by decide)))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
      obtain ⟨stH, hhalt, _, _, _, _, hgas0H, _, _⟩ :=
        call_haltError stP b.regsAddr statusStackUnderflow hvP hposP (by have := hrel.addrHeadroom; omega) hregsP (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
          (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
        rw [hstep_eth, ethlib_ternaryOp_lt3 _ _ _ hsp3]; rfl
      refine ⟨statusStackUnderflow, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) hstep_err (by decide) hgas0_after⟩
      apply mc_start (fn := Generated.fn_stepArithExt) rfl hacc
      refine mc_trans hprol (mc_trans hsegT ?_)
      dsimp only [ternBody, restBody, Generated.fn_stepArithExt]
      apply mc_block
      apply mc_bind hcmp20 (bool_val_hasType true)
      have h1_20 : (envT.set 20 (.scalar (.bool true))) 1 = some (.pointer regsPtrTy b.regsAddr) := by
        rw [env_set_ne _ _ _ _ (by decide)]; exact hT1
      apply mc_branch_true (ref_local_eval (env_set_self envT 20 _) (bool_val_valid true))
      apply mc_call (cargs := [.pointer regsPtrTy b.regsAddr, u8Val statusStackUnderflow])
        (by simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
          ref_local_eval h1_20 (ptr_val_valid _ _ _ _)]; rfl)
        hhalt (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self (envT.set 20 (.scalar (.bool true))) 21 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · -- `sp ≥ 3`: chargeGas(8), read x, y, z, compute &stack[sp - 3], call opAddmod/opMulmod, commit
      have hsp_ge3 : 3 ≤ e.stack.val.length := by omega
      have hcmp20 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 3)))).eval args envT stP =
          (.ok (.scalar (.bool false)), stP) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using hT11)) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by decide)))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env19 := (envT.set 20 (.scalar (.bool false))).set 19 (.scalar .unit)
      have h19_1 : env19 1 = some (.pointer regsPtrTy b.regsAddr) := by simp [env19, env_set_ne, hT1]
      obtain ⟨stG, hcg, hvG, hposG, hnaG, hpbG, hregsG, hgasG, hothRegG, hothAllocG⟩ :=
        call_chargeGas stP b.regsAddr e.gas 8 hvP hposP (by have := hrel.addrHeadroom; omega)
          hregsP hrel.gasBound (by decide) hgasP
      have hcg_args : [MemoryAir.Ref.local 1, MemoryAir.Ref.constant (u64Val 8)].mapM (fun ref => ref.eval env19) =
          .ok [.pointer regsPtrTy b.regsAddr, u64Val 8] := by
        simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
          ref_local_eval h19_1 (ptr_val_valid _ _ _ _), ref_const_eval (u64_val_valid (by decide : 8 < 2 ^ 64))]
      by_cases hle : 8 ≤ e.gas
      · have hok_t : decide (8 ≤ e.gas) = true := decide_eq_true hle
        have hng : (if 8 ≤ e.gas then e.gas - 8 else 0) = e.gas - 8 := ite_eq_left hle
        rw [hok_t] at hcg; rw [hng] at hgasG
        have hpres_stG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id := fun id hid hne => by
          rw [hothAllocG id (by omega) hne, hpresP id hid]
        have hstackG : StackRegion stG b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpres_stG _ hstack_lt (Ne.symm hrel.regsStackDisj))
        have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
          (Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hothAllocG st.nextId (by omega) (by omega))).trans hlrR
        have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) :=
          (Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hothAllocG (st.nextId + 1) (by omega) (by omega))).trans hlrS
        have hbG : HeapBoundedBy stG.heap st.nextId st.nextAddress := hpbG.2 st.nextId (by omega) st.nextAddress hbP
        have hregOtherG : ∀ j, j ≠ regGas → Memory.load stG (regPtr b j) = Memory.load st (regPtr b j) := by
          intro j hne; have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
          rw [hothRegG j hne, Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * j⟩ (hpresP _ hregs_lt)]
        have hgasG' : Memory.load stG (regPtr b regGas) = .ok (u64Val (e.gas - 8)) := by
          have hoff := hrel.regsReg.1; simpa [regPtr, regGas, hoff] using hgasG
        let env25 := ((env19.set 26 (.scalar (.bool true))).set 27 (.scalar (.bool false))).set 25 (.scalar .unit)
        let x : U256 := e.stack.val[0]'(by omega)
        let y : U256 := e.stack.val[1]'(by omega)
        let z : U256 := e.stack.val[2]'(by omega)
        have hloadS : ∀ k (hk : k < e.stack.val.length), Memory.load stG (stackPtr b (e.stack.val.length - 1 - k)) = .ok (u256Val (e.stack.val[k]'hk)) := by
          intro k hk
          have h1 := Memory.load_eq_of_lookup st stG true false u256Ty
            ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * (e.stack.val.length - 1 - k)⟩
            (hpres_stG _ hstack_lt (Ne.symm hrel.regsStackDisj))
          exact h1.trans (by simpa [stackPtr, u256Val] using hrel.stackEq k hk)
        -- Read x (31..35), y (36..40), z (41..45), compute &stack[sp - 3] (46..49), call opAddmod/opMulmod (blk 50), commit (57..66)
        let commitTern : Code :=
          .bind 57 (.scalar .unit) (.memory (.store (.local 49) (.local 50))) <|
          .bind 58 regsPtrTy (.memory (.load (.local 5))) <|
          .bind 59 (.pointer true false u64Ty) (.memory (.elementPointer (.local 58) (.constant (.scalar (.int false 64 1))))) <|
          .bind 60 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) <|
          .bind 61 (.scalar .unit) (.memory (.store (.local 59) (.local 60))) <|
          .bind 62 regsPtrTy (.memory (.load (.local 5))) <|
          .bind 63 (.pointer true false u64Ty) (.memory (.elementPointer (.local 62) (.constant (.scalar (.int false 64 0))))) <|
          .bind 64 u64Ty (.memory (.load (.local 63))) <|
          .bind 65 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 64) (.constant (.int false 64 1))))) <|
          .bind 66 (.scalar .unit) (.memory (.store (.local 63) (.local 65))) <|
          .ret (.constant (.scalar (.int false 8 0)))
        let blk50Code : Code :=
          .block 50 u256Ty (
            .bind 51 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 8))))) <|
            .branch (.local 51)
              (.bind 52 u256Ty (.call Generated.FunctionId.fn_opAddmod [.local 35, .local 40, .local 45]) <|
               .jump 50 (.local 52))
              (.bind 54 u256Ty (.call Generated.FunctionId.fn_opMulmod [.local 35, .local 40, .local 45]) <|
               .jump 50 (.local 54))
          ) commitTern
        let ptrAndBlk50 : Code :=
          .bind 46 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 3))))) <|
          .bind 47 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 46)))) <|
          .bind 48 stackPtrTy (.memory (.load (.local 8))) <|
          .bind 49 (.pointer true false u256Ty) (.memory (.elementPointer (.local 48) (.local 47))) <|
          blk50Code
        let readZAndRest : Code :=
          .bind 41 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 3))))) <|
          .bind 42 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 41)))) <|
          .bind 43 stackPtrTy (.memory (.load (.local 8))) <|
          .bind 44 (.pointer true false u256Ty) (.memory (.elementPointer (.local 43) (.local 42))) <|
          .bind 45 u256Ty (.memory (.load (.local 44))) <|
          ptrAndBlk50
        let readYAndRest : Code :=
          .bind 36 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) <|
          .bind 37 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 36)))) <|
          .bind 38 stackPtrTy (.memory (.load (.local 8))) <|
          .bind 39 (.pointer true false u256Ty) (.memory (.elementPointer (.local 38) (.local 37))) <|
          .bind 40 u256Ty (.memory (.load (.local 39))) <|
          readZAndRest
        have h25_0 : env25 0 = some (u8Val op) := by simp [env25, env19, env_set_ne, hT0]
        have h25_5 : env25 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by simp [env25, env19, env_set_ne, hT5]
        have h25_8 : env25 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) := by simp [env25, env19, env_set_ne, hT8]
        have h25_11 : env25 11 = some (u64Val e.stack.val.length) := by simp [env25, env19, env_set_ne, hT11]
        obtain ⟨env35, hreadX, h35_x, h35_oth⟩ :=
          mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
            (args := args) (env := env25) (st := stG) (b := b) (e := e) (frames := fr12)
            (bSub := 31) (bCast := 32) (bLoadPtr := 33) (bElp := 34) (bLoadVal := 35) (d := 1)
            (slotSId := st.nextId + 1) (next := readYAndRest) hvG hstackG (by omega) (by omega) hlrS_G
            (by simpa [x] using hloadS 0 (by omega)) h25_11 h25_8 (by decide) (by decide) (by decide)
        obtain ⟨env40, hreadY, h40_y, h40_oth⟩ :=
          mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
            (args := args) (env := env35) (st := stG) (b := b) (e := e) (frames := fr12)
            (bSub := 36) (bCast := 37) (bLoadPtr := 38) (bElp := 39) (bLoadVal := 40) (d := 2)
            (slotSId := st.nextId + 1) (next := readZAndRest) hvG hstackG (by omega) (by omega) hlrS_G
            (by have hidx : e.stack.val.length - 2 = e.stack.val.length - 1 - 1 := by omega
                rw [hidx]; simpa [y] using hloadS 1 (by omega))
            (by rw [h35_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h25_11)
            (by rw [h35_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h25_8)
            (by decide) (by decide) (by decide)
        obtain ⟨env45, hreadZ, h45_z, h45_oth⟩ :=
          mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
            (args := args) (env := env40) (st := stG) (b := b) (e := e) (frames := fr12)
            (bSub := 41) (bCast := 42) (bLoadPtr := 43) (bElp := 44) (bLoadVal := 45) (d := 3)
            (slotSId := st.nextId + 1) (next := ptrAndBlk50) hvG hstackG (by omega) (by omega) hlrS_G
            (by have hidx : e.stack.val.length - 3 = e.stack.val.length - 1 - 2 := by omega
                rw [hidx]; simpa [z] using hloadS 2 (by omega))
            (by rw [h40_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide),
                    h35_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h25_11)
            (by rw [h40_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide),
                    h35_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h25_8)
            (by decide) (by decide) (by decide)
        obtain ⟨env49, hcalcP, h49_p, h49_oth⟩ :=
          mc_calc_stack_ptr_seg (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
            (args := args) (env := env45) (st := stG) (b := b) (e := e) (frames := fr12)
            (bSub := 46) (bCast := 47) (bLoadPtr := 48) (bElp := 49) (d := 3)
            (slotSId := st.nextId + 1) (next := blk50Code) hvG hstackG (by omega) (by omega) hlrS_G
            (by rw [h45_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide),
                    h40_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide),
                    h35_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h25_11)
            (by rw [h45_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide),
                    h40_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide),
                    h35_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h25_8)
            (by decide) (by decide) (by decide)
        have h49_0 : env49 0 = some (u8Val op) := by
          rw [h49_oth 0 (by decide) (by decide) (by decide) (by decide),
              h45_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide),
              h40_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide),
              h35_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h25_0
        have h49_5 : env49 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by
          rw [h49_oth 5 (by decide) (by decide) (by decide) (by decide),
              h45_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide),
              h40_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide),
              h35_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h25_5
        have h49_11 : env49 11 = some (u64Val e.stack.val.length) := by
          rw [h49_oth 11 (by decide) (by decide) (by decide) (by decide),
              h45_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide),
              h40_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide),
              h35_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h25_11
        have h49_35 : env49 35 = some (u256Val x) := by
          rw [h49_oth 35 (by decide) (by decide) (by decide) (by decide),
              h45_oth 35 (by decide) (by decide) (by decide) (by decide) (by decide),
              h40_oth 35 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h35_x
        have h49_40 : env49 40 = some (u256Val y) := by
          rw [h49_oth 40 (by decide) (by decide) (by decide) (by decide),
              h45_oth 40 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h40_y
        have h49_45 : env49 45 = some (u256Val z) := by
          rw [h49_oth 45 (by decide) (by decide) (by decide) (by decide)]; exact h45_z
        have hstG_nid_ge : st.nextId + 2 ≤ stG.nextId := by have := hpbG.1; omega
        have hblk50 : ∃ env50 st50,
            Steps Generated.functions
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨blk50Code, env49, stG, fr12⟩⟩, [], .reuse⟩)
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨commitTern, env50, st50, fr12⟩⟩, [], .reuse⟩) ∧
            st50.valid = true ∧ HeapBoundedBy st50.heap st.nextId st.nextAddress ∧
            RegsRegion st50 b.regsAddr ∧ StackRegion st50 b.stackAddr ∧
            Memory.load st50 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) ∧
            (∀ id < st.nextId, id ≠ b.regsAddr.allocation → st50.heap.lookup id = st.heap.lookup id) ∧
            Memory.load st50 (regPtr b regGas) = .ok (u64Val (e.gas - 8)) ∧
            (∀ j, j ≠ regGas → Memory.load st50 (regPtr b j) = Memory.load st (regPtr b j)) ∧
            env50 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
            env50 11 = some (u64Val e.stack.val.length) ∧
            env50 49 = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 3)⟩) ∧
            env50 50 = some (u256Val (ternFn x y z)) := by
          rcases h89 with rfl | rfl
          · -- ADDMOD (8)
            let stGc := Memory.cleanupReusing stG.nextId stG
            have hlu := fun id hid => cleanupReusing_lookup_lt stG stG.nextId id hid
            let e51 := env49.set 51 (.scalar (.bool true))
            let res := EthLib.Execution.Evm.addmod x y z
            let e52 := e51.set 52 (u256Val res)
            refine ⟨e52.set 50 (u256Val res), stGc, ?_,
              Memory.cleanupReusing_valid stG stG.nextId hvG, heapBoundedBy_of_cleanupReusing hbG,
              regsRegion_of_lookup_eq hregsG (hlu _ (by omega)), stackRegion_of_lookup_eq hstackG (hlu _ (by omega)),
              (Memory.load_eq_of_lookup stG stGc false false regsPtrTy ⟨st.nextId, 0⟩ (hlu st.nextId (by omega))).trans hlrR_G,
              fun id hid hne => by rw [hlu id (by omega), hpres_stG id hid hne],
              (Memory.load_eq_of_lookup stG stGc true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ (hlu b.regsAddr.allocation (by omega))).trans hgasG',
              fun j hne => (Memory.load_eq_of_lookup stG stGc true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * j⟩ (hlu b.regsAddr.allocation (by omega))).trans (hregOtherG j hne),
              by simp [e52, e51, env_set_ne, h49_5], by simp [e52, e51, env_set_ne, h49_11],
              by simp [e52, e51, env_set_ne, h49_p], by simpa [ternFn, res] using env_set_self e52 50 (u256Val res)⟩
            dsimp only [blk50Code]
            apply mc_block
            apply mc_bind (prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h49_0)) (u8_scalar_valid hop_lt))
              (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self env49 51 _) (bool_val_valid true))
            apply mc_call (cargs := [u256Val x, u256Val y, u256Val z])
              (by
                have hx' : (env49.set 51 (.scalar (.bool true))) 35 = some (u256Val x) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h49_35
                have hy' : (env49.set 51 (.scalar (.bool true))) 40 = some (u256Val y) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h49_40
                have hz' : (env49.set 51 (.scalar (.bool true))) 45 = some (u256Val z) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h49_45
                simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
                  ref_local_eval hx' (u256_val_valid x), ref_local_eval hy' (u256_val_valid y), ref_local_eval hz' (u256_val_valid z)])
              (call_opAddmod stG x y z hvG).1 (u256_val_hasType res)
            apply mc_jump_hit (ref_local_eval (env_set_self e51 52 _) (u256_val_valid res)) (u256_val_hasType res)
            exact Steps.refl _
          · -- MULMOD (9)
            have hroomG : stG.nextAddress + 144 < Memory.addressLimit := by
              have hr := hrel.addrHeadroom
              have hlim : 8 + 144 < Memory.addressLimit := by decide
              rcases Nat.le_total 8 stP.nextAddress with h | h
              · rw [Nat.max_eq_right h] at hnaG; omega
              · rw [Nat.max_eq_left h] at hnaG; omega
            obtain ⟨stM, hmulm, hvM, _, _, hpbM, hluM⟩ := call_opMulmod stG x y z hvG hposG hroomG
            let e51 := env49.set 51 (.scalar (.bool false))
            let res := EthLib.Execution.Evm.mulmod x y z
            let e54 := e51.set 54 (u256Val res)
            refine ⟨e54.set 50 (u256Val res), stM, ?_,
              hvM, hpbM.2 st.nextId (by omega) st.nextAddress hbG,
              regsRegion_of_lookup_eq hregsG (hluM _ (by omega)), stackRegion_of_lookup_eq hstackG (hluM _ (by omega)),
              (Memory.load_eq_of_lookup stG stM false false regsPtrTy ⟨st.nextId, 0⟩ (hluM st.nextId (by omega))).trans hlrR_G,
              fun id hid hne => by rw [hluM id (by omega), hpres_stG id hid hne],
              (Memory.load_eq_of_lookup stG stM true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ (hluM b.regsAddr.allocation (by omega))).trans hgasG',
              fun j hne => (Memory.load_eq_of_lookup stG stM true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * j⟩ (hluM b.regsAddr.allocation (by omega))).trans (hregOtherG j hne),
              by simp [e54, e51, env_set_ne, h49_5], by simp [e54, e51, env_set_ne, h49_11],
              by simp [e54, e51, env_set_ne, h49_p], by simpa [ternFn, res] using env_set_self e54 50 (u256Val res)⟩
            dsimp only [blk50Code]
            apply mc_block
            apply mc_bind (prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h49_0)) (u8_scalar_valid hop_lt))
              (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self env49 51 _) (bool_val_valid false))
            apply mc_call (cargs := [u256Val x, u256Val y, u256Val z])
              (by
                have hx' : (env49.set 51 (.scalar (.bool false))) 35 = some (u256Val x) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h49_35
                have hy' : (env49.set 51 (.scalar (.bool false))) 40 = some (u256Val y) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h49_40
                have hz' : (env49.set 51 (.scalar (.bool false))) 45 = some (u256Val z) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h49_45
                simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
                  ref_local_eval hx' (u256_val_valid x), ref_local_eval hy' (u256_val_valid y), ref_local_eval hz' (u256_val_valid z)])
              hmulm (u256_val_hasType res)
            apply mc_jump_hit (ref_local_eval (env_set_self e51 54 _) (u256_val_valid res)) (u256_val_hasType res)
            exact Steps.refl _
        obtain ⟨env50, st50, hseg50, hv50, hb50, hregs50, hstack50, hlrR50, hother50, hgas50, hregOther50, h50_5, h50_11, h50_p, h50_res⟩ := hblk50
        have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
            .ok (.next { e with
              stack := ⟨ternFn x y z :: e.stack.val.drop 3, by have := e.stack.property; simp only [List.length_cons, List.length_drop]; omega⟩,
              gas := e.gas - 8, pc := e.pc + 1 }) := by
          rw [hstep_eth, ethlib_ternaryOp_ge3 _ _ _ hsp_ge3]; simp [hle, x, y, z, Functor.map, Except.map]
        obtain ⟨after, hcommit, hout⟩ :=
          mc_commit_storePtr_drop_ret0 (d := 3) (frames := fr12)
            (ptrId := 49) (resId := 50) (iStoreS := 57) (iLoadR1 := 58) (iElpSp := 59) (iSubSp := 60)
            (iStoreSp := 61) (iLoadR2 := 62) (iElpPc := 63) (iLoadPc := 64) (iAddPc := 65) (iStorePc := 66)
            hrel hpc (by decide) hsp_ge3 hle hv50 hb50 hregs50 hstack50 hlrR50 hother50 hgas50 hregOther50
            h50_5 h50_11 h50_p h50_res (by decide) hstep_ok
        refine ⟨statusRunning, after, by decide, ?_, hout⟩
        apply mc_start (fn := Generated.fn_stepArithExt) rfl hacc
        refine mc_trans hprol (mc_trans hsegT ?_)
        dsimp only [ternBody, restBody, Generated.fn_stepArithExt]
        apply mc_block
        apply mc_bind hcmp20 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self envT 20 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_call hcg_args hcg (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env19 26 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self (env19.set 26 (.scalar (.bool true))) 27 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact mc_trans hreadX (mc_trans hreadY (mc_trans hreadZ (mc_trans hcalcP (mc_trans hseg50 hcommit))))
      · -- Out of gas (`e.gas < 8`)
        have hok_f : decide (8 ≤ e.gas) = false := decide_eq_false hle
        have hng : (if 8 ≤ e.gas then e.gas - 8 else 0) = 0 := ite_eq_right hle
        rw [hok_f] at hcg; rw [hng] at hgasG
        let after := Memory.cleanupReusing st.nextId stG
        have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
          rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
            (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; exact hgasG
        have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
          rw [hstep_eth, ethlib_ternaryOp_ge3 _ _ _ hsp_ge3]; simp [hle, Functor.map, Except.map]
        refine ⟨statusOutOfGas, after, by decide, ?_,
          stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) hstep_err (by decide) hgas0_after⟩
        apply mc_start (fn := Generated.fn_stepArithExt) rfl hacc
        refine mc_trans hprol (mc_trans hsegT ?_)
        dsimp only [ternBody, restBody, Generated.fn_stepArithExt]
        apply mc_block
        apply mc_bind hcmp20 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self envT 20 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_call hcg_args hcg (bool_val_hasType false)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env19 26 _) (bool_val_valid false))) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self (env19.set 26 (.scalar (.bool false))) 27 _) (bool_val_valid true))
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide : 4 < 256))
  · -- Branch 2: `EXP (10)` or `SIGNEXTEND (11)`
    let after12 : Code :=
      match restBody with
      | .block 12 _ _ r => r
      | _ => .ret (.constant (.scalar (.int false 8 0)))
    have hne8 : op ≠ 8 := by rcases h1011 with rfl | rfl <;> decide
    have hne9 : op ≠ 9 := by rcases h1011 with rfl | rfl <;> decide
    have hskip12 : ∃ env12,
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨restBody, env11, stP, []⟩⟩, [], .reuse⟩)
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨after12, env12, stP, []⟩⟩, [], .reuse⟩) ∧
        env12 0 = some (u8Val op) ∧ env12 1 = some (.pointer regsPtrTy b.regsAddr) ∧
        env12 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
        env12 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
        env12 11 = some (u64Val e.stack.val.length) := by
      let e13 := env11.set 13 (.scalar (.bool false))
      let e16 := e13.set 16 (.scalar (.bool false))
      let e14 := e16.set 14 (.scalar (.bool false))
      let e12 := e14.set 12 (.scalar .unit)
      refine ⟨e12, ?_, by simp [e12, e14, e16, e13, env_set_ne, he0], by simp [e12, e14, e16, e13, env_set_ne, he1],
        by simp [e12, e14, e16, e13, env_set_ne, he5], by simp [e12, e14, e16, e13, env_set_ne, he8], by simp [e12, e14, e16, e13, env_set_ne, he11]⟩
      dsimp only [restBody, after12, Generated.fn_stepArithExt]
      apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide)))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))) (bool_val_hasType false)
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self env11 13 _) (bool_val_valid false))
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide)))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))) (bool_val_hasType false)
      apply mc_jump_hit (ref_local_eval (env_set_self e13 16 _) (bool_val_valid false)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self e16 14 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      exact Steps.refl _
    obtain ⟨env12, hseg12, h12_0, h12_1, h12_5, h12_8, h12_11⟩ := hskip12
    by_cases hsp2 : e.stack.val.length < 2
    · -- Stack underflow (`sp < 2`)
      have hcmp71 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 2)))).eval args env12 stP =
          (.ok (.scalar (.bool true)), stP) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using h12_11)) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by decide)))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
      obtain ⟨stH, hhalt, _, _, _, _, hgas0H, _, _⟩ :=
        call_haltError stP b.regsAddr statusStackUnderflow hvP hposP (by have := hrel.addrHeadroom; omega) hregsP (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
          (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
        rcases h1011 with rfl | rfl
        · rw [ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl, ethlib_expStep_lt2 _ hsp2]; rfl
        · rw [ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl, ethlib_binaryOp_lt2 _ _ _ hsp2]; rfl
      refine ⟨statusStackUnderflow, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) hstep_err (by decide) hgas0_after⟩
      apply mc_start (fn := Generated.fn_stepArithExt) rfl hacc
      refine mc_trans hprol (mc_trans hseg12 ?_)
      dsimp only [after12, restBody, Generated.fn_stepArithExt]
      apply mc_block
      apply mc_bind hcmp71 (bool_val_hasType true)
      have h1_71 : (env12.set 71 (.scalar (.bool true))) 1 = some (.pointer regsPtrTy b.regsAddr) := by
        rw [env_set_ne _ _ _ _ (by decide)]; exact h12_1
      apply mc_branch_true (ref_local_eval (env_set_self env12 71 _) (bool_val_valid true))
      apply mc_call (cargs := [.pointer regsPtrTy b.regsAddr, u8Val statusStackUnderflow])
        (by simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
          ref_local_eval h1_71 (ptr_val_valid _ _ _ _)]; rfl)
        hhalt (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self (env12.set 71 (.scalar (.bool true))) 72 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · -- `sp ≥ 2`: read x, y, compute gas cost (block 86), chargeGas (block 94), compute &stack[sp - 2], call opExp/opSignextend, commit
      have hsp_ge2 : 2 ≤ e.stack.val.length := by omega
      have hcmp71 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 2)))).eval args env12 stP =
          (.ok (.scalar (.bool false)), stP) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using h12_11)) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by decide)))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env70 := (env12.set 71 (.scalar (.bool false))).set 70 (.scalar .unit)
      let x : U256 := e.stack.val[0]'(by omega)
      let y : U256 := e.stack.val[1]'(by omega)
      have hx_load : Memory.load stP (stackPtr b (e.stack.val.length - 1)) = .ok (u256Val x) := by
        have h1 := Memory.load_eq_of_lookup st stP true false u256Ty
          ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * (e.stack.val.length - 1)⟩ (hpresP _ hstack_lt)
        exact h1.trans (by simpa [stackPtr, x, u256Val] using hrel.stackEq 0 (by omega))
      have hy_load : Memory.load stP (stackPtr b (e.stack.val.length - 2)) = .ok (u256Val y) := by
        have h1 := Memory.load_eq_of_lookup st stP true false u256Ty
          ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * (e.stack.val.length - 2)⟩ (hpresP _ hstack_lt)
        have hidx : e.stack.val.length - 2 = e.stack.val.length - 1 - 1 := by omega
        exact h1.trans (by rw [hidx]; simpa [stackPtr, y, u256Val] using hrel.stackEq 1 (by omega))
      let after85 : Code :=
        match after12 with
        | .block 70 _ _ (.bind 76 _ _ (.bind 77 _ _ (.bind 78 _ _ (.bind 79 _ _ (.bind 80 _ _
          (.bind 81 _ _ (.bind 82 _ _ (.bind 83 _ _ (.bind 84 _ _ (.bind 85 _ _ r)))))))))) => r
        | _ => .ret (.constant (.scalar (.int false 8 0)))
      let readY81 : Code :=
        .bind 81 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) <|
        .bind 82 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 81)))) <|
        .bind 83 stackPtrTy (.memory (.load (.local 8))) <|
        .bind 84 (.pointer true false u256Ty) (.memory (.elementPointer (.local 83) (.local 82))) <|
        .bind 85 u256Ty (.memory (.load (.local 84))) <|
        after85
      obtain ⟨env80, hreadX, h80_x, h80_oth⟩ :=
        mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
          (args := args) (env := env70) (st := stP) (b := b) (e := e) (frames := [])
          (bSub := 76) (bCast := 77) (bLoadPtr := 78) (bElp := 79) (bLoadVal := 80) (d := 1)
          (slotSId := st.nextId + 1) (next := readY81) hvP hstackP (by omega) (by omega) hlrS hx_load
          (by simp [env70, env_set_ne, h12_11]) (by simp [env70, env_set_ne, h12_8]) (by decide) (by decide) (by decide)
      obtain ⟨env85, hreadY, h85_y, h85_oth⟩ :=
        mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
          (args := args) (env := env80) (st := stP) (b := b) (e := e) (frames := [])
          (bSub := 81) (bCast := 82) (bLoadPtr := 83) (bElp := 84) (bLoadVal := 85) (d := 2)
          (slotSId := st.nextId + 1) (next := after85) hvP hstackP (by omega) (by omega) hlrS hy_load
          (by rw [h80_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env70, env_set_ne, h12_11])
          (by rw [h80_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env70, env_set_ne, h12_8])
          (by decide) (by decide) (by decide)
      have h85_0 : env85 0 = some (u8Val op) := by
        rw [h85_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide),
            h80_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env70, env_set_ne, h12_0]
      have h85_1 : env85 1 = some (.pointer regsPtrTy b.regsAddr) := by
        rw [h85_oth 1 (by decide) (by decide) (by decide) (by decide) (by decide),
            h80_oth 1 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env70, env_set_ne, h12_1]
      have h85_5 : env85 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by
        rw [h85_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide),
            h80_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env70, env_set_ne, h12_5]
      have h85_8 : env85 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) := by
        rw [h85_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide),
            h80_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env70, env_set_ne, h12_8]
      have h85_11 : env85 11 = some (u64Val e.stack.val.length) := by
        rw [h85_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide),
            h80_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env70, env_set_ne, h12_11]
      have h85_80 : env85 80 = some (u256Val x) := by
        rw [h85_oth 80 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h80_x
      -- Block 86: gas cost = `if op = 10 then 10 + 50 * exponentBytes y else 5`
      let extCost : Nat := if op = 10 then 10 + 50 * exponentBytes y else 5
      have hexpB_le : exponentBytes y ≤ 32 := by
        have h1 := WordOpsClz.clz_to_expBytes y
        have h2 := WordOpsClz.clz_le_256 y
        omega
      have hextCost_lt : extCost < 2 ^ 64 := by dsimp only [extCost]; split <;> omega
      let after86 : Code :=
        match after85 with
        | .block 86 _ _ r => r
        | _ => .ret (.constant (.scalar (.int false 8 0)))
      have hblk86 : ∃ env86 st86,
          Steps Generated.functions
            (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨after85, env85, stP, []⟩⟩, [], .reuse⟩)
            (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨after86, env86, st86, []⟩⟩, [], .reuse⟩) ∧
          st86.valid = true ∧ 0 < st86.nextAddress ∧ st86.nextAddress ≤ max 8 stP.nextAddress ∧
          PreservesHeapBounds stP st86 ∧
          (∀ id < stP.nextId, st86.heap.lookup id = stP.heap.lookup id) ∧
          env86 86 = some (u64Val extCost) ∧
          env86 0 = some (u8Val op) ∧ env86 1 = some (.pointer regsPtrTy b.regsAddr) ∧
          env86 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
          env86 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
          env86 11 = some (u64Val e.stack.val.length) ∧
          env86 80 = some (u256Val x) ∧ env86 85 = some (u256Val y) := by
        rcases h1011 with rfl | rfl
        · -- EXP (10): calls `fn_opExpByteLen(y)`
          obtain ⟨stEB, heb, hvEB, hposEB, hnaEB, hpbEB, hluEB⟩ :=
            call_opExpByteLen stP y hvP hposP (by have := hrel.addrHeadroom; omega)
          let eb := exponentBytes y
          have heb_lt : eb < 2 ^ 64 := by omega
          have h50_lt : 50 * eb < 2 ^ 64 := by omega
          have h10_lt : 10 + 50 * eb < 2 ^ 64 := by omega
          let e87 := env85.set 87 (.scalar (.bool true))
          let e88 := e87.set 88 (u64Val eb)
          let e89 := e88.set 89 (u64Val (50 * eb))
          let e90 := e89.set 90 (u64Val (10 + 50 * eb))
          let e86 := e90.set 86 (u64Val (10 + 50 * eb))
          refine ⟨e86, stEB, ?_, hvEB, hposEB, hnaEB, hpbEB, hluEB,
            by simpa [extCost, eb] using env_set_self e90 86 _,
            by simp [e86, e90, e89, e88, e87, env_set_ne, h85_0],
            by simp [e86, e90, e89, e88, e87, env_set_ne, h85_1],
            by simp [e86, e90, e89, e88, e87, env_set_ne, h85_5],
            by simp [e86, e90, e89, e88, e87, env_set_ne, h85_8],
            by simp [e86, e90, e89, e88, e87, env_set_ne, h85_11],
            by simp [e86, e90, e89, e88, e87, env_set_ne, h85_80],
            by simp [e86, e90, e89, e88, e87, env_set_ne]; exact h85_y⟩
          dsimp only [after85, after86, after12, restBody, Generated.fn_stepArithExt]
          apply mc_block
          apply mc_bind (prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h85_0)) (u8_scalar_valid hop_lt))
            (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self env85 87 _) (bool_val_valid true))
          apply mc_call (cargs := [u256Val y])
            (by
              have hy87 : (env85.set 87 (.scalar (.bool true))) 85 = some (u256Val y) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h85_y
              simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure, ref_local_eval hy87 (u256_val_valid y)])
            heb (u64_val_hasType heb_lt)
          apply mc_bind (prim_arith_unchecked_eval (op := .mul) (w := 64) (a := (50 : Nat)) (b := (eb : Nat)) (c := ((50 * eb : Nat) : Int))
            (scalar_ref_const_eval (u64_scalar_valid (by decide)))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e88, eb, u64Val, env_set_self])) (u64_scalar_valid heb_lt))
            (by simp only [Scalar.Arithmetic.eval]; push_cast; rfl) (by omega) (by exact_mod_cast h50_lt)) (u64_val_hasType h50_lt)
          apply mc_bind (prim_arith_unchecked_eval (op := .add) (w := 64) (a := (10 : Nat)) (b := (50 * eb : Nat)) (c := ((10 + 50 * eb : Nat) : Int))
            (scalar_ref_const_eval (u64_scalar_valid (by decide)))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e89, u64Val, env_set_self])) (u64_scalar_valid h50_lt))
            (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast h10_lt)) (u64_val_hasType h10_lt)
          apply mc_jump_hit (ref_local_eval (env_set_self e89 90 _) (u64_val_valid h10_lt)) (u64_val_hasType h10_lt)
          exact Steps.refl _
        · -- SIGNEXTEND (11): gas cost = 5
          let e87 := env85.set 87 (.scalar (.bool false))
          let e86 := e87.set 86 (u64Val 5)
          refine ⟨e86, stP, ?_, hvP, hposP, Nat.le_max_right 8 stP.nextAddress, preservesHeapBounds_refl stP,
            fun _ _ => rfl, by simpa [extCost] using env_set_self e87 86 _,
            by simp [e86, e87, env_set_ne, h85_0], by simp [e86, e87, env_set_ne, h85_1],
            by simp [e86, e87, env_set_ne, h85_5], by simp [e86, e87, env_set_ne, h85_8],
            by simp [e86, e87, env_set_ne, h85_11], by simp [e86, e87, env_set_ne, h85_80],
            by simp [e86, e87, env_set_ne]; exact h85_y⟩
          dsimp only [after85, after86, after12, restBody, Generated.fn_stepArithExt]
          apply mc_block
          apply mc_bind (prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h85_0)) (u8_scalar_valid hop_lt))
            (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self env85 87 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval (u64_val_valid (by decide : 5 < 2 ^ 64))) (u64_val_hasType (by decide : 5 < 2 ^ 64))
          exact Steps.refl _
      obtain ⟨env86, st86, hseg86, hv86, hpos86, hna86, hpb86, hlu86, h86_cost, h86_0, h86_1, h86_5, h86_8, h86_11, h86_80, h86_85⟩ := hblk86
      have hst86_nid : st.nextId + 2 ≤ st86.nextId := by have := hpb86.1; omega
      have hregs86 : RegsRegion st86 b.regsAddr := regsRegion_of_lookup_eq hregsP (hlu86 _ (by omega))
      have hgas86 : Memory.load st86 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) :=
        (Memory.load_eq_of_lookup stP st86 true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (hlu86 b.regsAddr.allocation (by omega))).trans hgasP
      have hroom86 : st86.nextAddress + 32 < Memory.addressLimit := by
        have hr := hrel.addrHeadroom; have hlim : 8 + 32 < Memory.addressLimit := by decide
        rcases Nat.le_total 8 stP.nextAddress with h | h
        · rw [Nat.max_eq_right h] at hna86; omega
        · rw [Nat.max_eq_left h] at hna86; omega
      obtain ⟨stG, hcg, hvG, hposG, hnaG, hpbG, hregsG, hgasG, hothRegG, hothAllocG⟩ :=
        call_chargeGas st86 b.regsAddr e.gas extCost hv86 hpos86 hroom86 hregs86 hrel.gasBound hextCost_lt hgas86
      have hcg_args : [MemoryAir.Ref.local 1, MemoryAir.Ref.local 86].mapM (fun ref => ref.eval env86) =
          .ok [.pointer regsPtrTy b.regsAddr, u64Val extCost] := by
        simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
          ref_local_eval h86_1 (ptr_val_valid _ _ _ _), ref_local_eval h86_cost (u64_val_valid hextCost_lt)]
      by_cases hle : extCost ≤ e.gas
      · have hok_t : decide (extCost ≤ e.gas) = true := decide_eq_true hle
        have hng : (if extCost ≤ e.gas then e.gas - extCost else 0) = e.gas - extCost := ite_eq_left hle
        rw [hok_t] at hcg; rw [hng] at hgasG
        have hpres_stG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id := fun id hid hne => by
          rw [hothAllocG id (by omega) hne, hlu86 id (by omega), hpresP id hid]
        have hstackG : StackRegion stG b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpres_stG _ hstack_lt (Ne.symm hrel.regsStackDisj))
        have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
          (Memory.load_eq_of_lookup st86 stG false false regsPtrTy ⟨st.nextId, 0⟩ (hothAllocG st.nextId (by omega) (by omega))).trans
            ((Memory.load_eq_of_lookup stP st86 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu86 st.nextId (by omega))).trans hlrR)
        have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) :=
          (Memory.load_eq_of_lookup st86 stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hothAllocG (st.nextId + 1) (by omega) (by omega))).trans
            ((Memory.load_eq_of_lookup stP st86 false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hlu86 (st.nextId + 1) (by omega))).trans hlrS)
        have hbG : HeapBoundedBy stG.heap st.nextId st.nextAddress :=
          hpbG.2 st.nextId (by omega) st.nextAddress (hpb86.2 st.nextId (by omega) st.nextAddress hbP)
        have hregOtherG : ∀ j, j ≠ regGas → Memory.load stG (regPtr b j) = Memory.load st (regPtr b j) := by
          intro j hne; have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
          rw [hothRegG j hne, Memory.load_eq_of_lookup stP st86 true false u64Ty ⟨b.regsAddr.allocation, 8 * j⟩ (hlu86 b.regsAddr.allocation (by omega)),
              Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * j⟩ (hpresP b.regsAddr.allocation hregs_lt)]
        have hgasG' : Memory.load stG (regPtr b regGas) = .ok (u64Val (e.gas - extCost)) := by
          have hoff := hrel.regsReg.1; simpa [regPtr, regGas, hoff] using hgasG
        let env94 := ((env86.set 95 (.scalar (.bool true))).set 96 (.scalar (.bool false))).set 94 (.scalar .unit)
        let commitBin : Code :=
          .bind 111 (.scalar .unit) (.memory (.store (.local 103) (.local 104))) <|
          .bind 112 regsPtrTy (.memory (.load (.local 5))) <|
          .bind 113 (.pointer true false u64Ty) (.memory (.elementPointer (.local 112) (.constant (.scalar (.int false 64 1))))) <|
          .bind 114 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 1))))) <|
          .bind 115 (.scalar .unit) (.memory (.store (.local 113) (.local 114))) <|
          .bind 116 regsPtrTy (.memory (.load (.local 5))) <|
          .bind 117 (.pointer true false u64Ty) (.memory (.elementPointer (.local 116) (.constant (.scalar (.int false 64 0))))) <|
          .bind 118 u64Ty (.memory (.load (.local 117))) <|
          .bind 119 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 118) (.constant (.int false 64 1))))) <|
          .bind 120 (.scalar .unit) (.memory (.store (.local 117) (.local 119))) <|
          .ret (.constant (.scalar (.int false 8 0)))
        let blk104Code : Code :=
          .block 104 u256Ty (
            .bind 105 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 10))))) <|
            .branch (.local 105)
              (.bind 106 u256Ty (.call Generated.FunctionId.fn_opExp [.local 80, .local 85]) <|
               .jump 104 (.local 106))
              (.bind 108 u256Ty (.call Generated.FunctionId.fn_opSignextend [.local 80, .local 85]) <|
               .jump 104 (.local 108))
          ) commitBin
        obtain ⟨env103, hcalcP, h103_p, h103_oth⟩ :=
          mc_calc_stack_ptr_seg (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
            (args := args) (env := env94) (st := stG) (b := b) (e := e) (frames := [])
            (bSub := 100) (bCast := 101) (bLoadPtr := 102) (bElp := 103) (d := 2)
            (slotSId := st.nextId + 1) (next := blk104Code) hvG hstackG (by omega) (by omega) hlrS_G
            (by simp [env94, env_set_ne, h86_11]) (by simp [env94, env_set_ne, h86_8]) (by decide) (by decide) (by decide)
        have h103_0 : env103 0 = some (u8Val op) := by rw [h103_oth 0 (by decide) (by decide) (by decide) (by decide)]; simp [env94, env_set_ne, h86_0]
        have h103_5 : env103 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by rw [h103_oth 5 (by decide) (by decide) (by decide) (by decide)]; simp [env94, env_set_ne, h86_5]
        have h103_11 : env103 11 = some (u64Val e.stack.val.length) := by rw [h103_oth 11 (by decide) (by decide) (by decide) (by decide)]; simp [env94, env_set_ne, h86_11]
        have h103_80 : env103 80 = some (u256Val x) := by rw [h103_oth 80 (by decide) (by decide) (by decide) (by decide)]; simp [env94, env_set_ne, h86_80]
        have h103_85 : env103 85 = some (u256Val y) := by rw [h103_oth 85 (by decide) (by decide) (by decide) (by decide)]; simp [env94, env_set_ne, h86_85]
        let binRes : U256 := if op = 10 then EthLib.Execution.Evm.exp x y else EthLib.Execution.Evm.signextend x y
        have hstG_nid_ge : st.nextId + 2 ≤ stG.nextId := by have := hpbG.1; omega
        have hblk104 : ∃ env104 st104,
            Steps Generated.functions
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨blk104Code, env103, stG, []⟩⟩, [], .reuse⟩)
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨commitBin, env104, st104, []⟩⟩, [], .reuse⟩) ∧
            st104.valid = true ∧ HeapBoundedBy st104.heap st.nextId st.nextAddress ∧
            RegsRegion st104 b.regsAddr ∧ StackRegion st104 b.stackAddr ∧
            Memory.load st104 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) ∧
            (∀ id < st.nextId, id ≠ b.regsAddr.allocation → st104.heap.lookup id = st.heap.lookup id) ∧
            Memory.load st104 (regPtr b regGas) = .ok (u64Val (e.gas - extCost)) ∧
            (∀ j, j ≠ regGas → Memory.load st104 (regPtr b j) = Memory.load st (regPtr b j)) ∧
            env104 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
            env104 11 = some (u64Val e.stack.val.length) ∧
            env104 103 = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (e.stack.val.length - 2)⟩) ∧
            env104 104 = some (u256Val binRes) := by
          rcases h1011 with rfl | rfl
          · -- EXP (10)
            have hroomG : stG.nextAddress + 144 < Memory.addressLimit := by
              have hr := hrel.addrHeadroom; have hlim : 8 + 144 < Memory.addressLimit := by decide
              have hna86' : st86.nextAddress ≤ max 8 (st.nextAddress + 32) := by
                rcases Nat.le_total 8 stP.nextAddress with h | h
                · rw [Nat.max_eq_right h] at hna86; omega
                · rw [Nat.max_eq_left h] at hna86; omega
              rcases Nat.le_total 8 st86.nextAddress with h | h
              · rw [Nat.max_eq_right h] at hnaG
                rcases Nat.le_total 8 (st.nextAddress + 32) with h2 | h2
                · rw [Nat.max_eq_right h2] at hna86'; omega
                · rw [Nat.max_eq_left h2] at hna86'; omega
              · rw [Nat.max_eq_left h] at hnaG; omega
            obtain ⟨stE, hexp, hvE, _, _, hpbE, hluE⟩ := call_opExp stG x y hvG hposG hroomG
            let e105 := env103.set 105 (.scalar (.bool true))
            let res := EthLib.Execution.Evm.exp x y
            let e106 := e105.set 106 (u256Val res)
            refine ⟨e106.set 104 (u256Val res), stE, ?_,
              hvE, hpbE.2 st.nextId (by omega) st.nextAddress hbG,
              regsRegion_of_lookup_eq hregsG (hluE _ (by omega)), stackRegion_of_lookup_eq hstackG (hluE _ (by omega)),
              (Memory.load_eq_of_lookup stG stE false false regsPtrTy ⟨st.nextId, 0⟩ (hluE st.nextId (by omega))).trans hlrR_G,
              fun id hid hne => by rw [hluE id (by omega), hpres_stG id hid hne],
              (Memory.load_eq_of_lookup stG stE true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ (hluE b.regsAddr.allocation (by omega))).trans hgasG',
              fun j hne => (Memory.load_eq_of_lookup stG stE true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * j⟩ (hluE b.regsAddr.allocation (by omega))).trans (hregOtherG j hne),
              by simp [e106, e105, env_set_ne, h103_5], by simp [e106, e105, env_set_ne, h103_11],
              by simp [e106, e105, env_set_ne, h103_p], by simpa [binRes, res] using env_set_self e106 104 (u256Val res)⟩
            dsimp only [blk104Code]
            apply mc_block
            apply mc_bind (prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h103_0)) (u8_scalar_valid hop_lt))
              (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self env103 105 _) (bool_val_valid true))
            apply mc_call (cargs := [u256Val x, u256Val y])
              (by
                have hx' : (env103.set 105 (.scalar (.bool true))) 80 = some (u256Val x) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h103_80
                have hy' : (env103.set 105 (.scalar (.bool true))) 85 = some (u256Val y) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h103_85
                simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
                  ref_local_eval hx' (u256_val_valid x), ref_local_eval hy' (u256_val_valid y)])
              hexp (u256_val_hasType res)
            apply mc_jump_hit (ref_local_eval (env_set_self e105 106 _) (u256_val_valid res)) (u256_val_hasType res)
            exact Steps.refl _
          · -- SIGNEXTEND (11)
            let stGc := Memory.cleanupReusing stG.nextId stG
            have hlu := fun id hid => cleanupReusing_lookup_lt stG stG.nextId id hid
            let e105 := env103.set 105 (.scalar (.bool false))
            let res := EthLib.Execution.Evm.signextend x y
            let e108 := e105.set 108 (u256Val res)
            refine ⟨e108.set 104 (u256Val res), stGc, ?_,
              Memory.cleanupReusing_valid stG stG.nextId hvG, heapBoundedBy_of_cleanupReusing hbG,
              regsRegion_of_lookup_eq hregsG (hlu _ (by omega)), stackRegion_of_lookup_eq hstackG (hlu _ (by omega)),
              (Memory.load_eq_of_lookup stG stGc false false regsPtrTy ⟨st.nextId, 0⟩ (hlu st.nextId (by omega))).trans hlrR_G,
              fun id hid hne => by rw [hlu id (by omega), hpres_stG id hid hne],
              (Memory.load_eq_of_lookup stG stGc true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ (hlu b.regsAddr.allocation (by omega))).trans hgasG',
              fun j hne => (Memory.load_eq_of_lookup stG stGc true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * j⟩ (hlu b.regsAddr.allocation (by omega))).trans (hregOtherG j hne),
              by simp [e108, e105, env_set_ne, h103_5], by simp [e108, e105, env_set_ne, h103_11],
              by simp [e108, e105, env_set_ne, h103_p], by simpa [binRes, res] using env_set_self e108 104 (u256Val res)⟩
            dsimp only [blk104Code]
            apply mc_block
            apply mc_bind (prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h103_0)) (u8_scalar_valid hop_lt))
              (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self env103 105 _) (bool_val_valid false))
            apply mc_call (cargs := [u256Val x, u256Val y])
              (by
                have hx' : (env103.set 105 (.scalar (.bool false))) 80 = some (u256Val x) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h103_80
                have hy' : (env103.set 105 (.scalar (.bool false))) 85 = some (u256Val y) := by rw [env_set_ne _ _ _ _ (by decide)]; exact h103_85
                simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
                  ref_local_eval hx' (u256_val_valid x), ref_local_eval hy' (u256_val_valid y)])
              (call_opSignextend stG x y hvG).1 (u256_val_hasType res)
            apply mc_jump_hit (ref_local_eval (env_set_self e105 108 _) (u256_val_valid res)) (u256_val_hasType res)
            exact Steps.refl _
        obtain ⟨env104, st104, hseg104, hv104, hb104, hregs104, hstack104, hlrR104, hother104, hgas104, hregOther104, h104_5, h104_11, h104_p, h104_res⟩ := hblk104
        have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
            .ok (.next { e with
              stack := ⟨binRes :: e.stack.val.drop 2, by have := e.stack.property; simp only [List.length_cons, List.length_drop]; omega⟩,
              gas := e.gas - extCost, pc := e.pc + 1 }) := by
          rcases h1011 with rfl | rfl
          · have hec : extCost = 10 + 50 * exponentBytes y := rfl
            have hbr : binRes = EthLib.Execution.Evm.exp x y := rfl
            rw [hec] at hle ⊢; rw [hbr]
            rw [ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl, ethlib_expStep_ge2 _ hsp_ge2]
            simp [hle, x, y, Functor.map, Except.map]
          · have hec : extCost = 5 := rfl
            have hbr : binRes = EthLib.Execution.Evm.signextend x y := rfl
            rw [hec] at hle ⊢; rw [hbr]
            rw [ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl, ethlib_binaryOp_ge2 _ _ _ hsp_ge2]
            rw [show GasCosts.OPCODE_SIGNEXTEND = 5 from rfl]
            simp [hle, x, y, Functor.map, Except.map]
        obtain ⟨after, hcommit, hout⟩ :=
          mc_commit_storePtr_drop_ret0 (d := 2) (frames := [])
            (ptrId := 103) (resId := 104) (iStoreS := 111) (iLoadR1 := 112) (iElpSp := 113) (iSubSp := 114)
            (iStoreSp := 115) (iLoadR2 := 116) (iElpPc := 117) (iLoadPc := 118) (iAddPc := 119) (iStorePc := 120)
            hrel hpc (by decide) hsp_ge2 hle hv104 hb104 hregs104 hstack104 hlrR104 hother104 hgas104 hregOther104
            h104_5 h104_11 h104_p h104_res (by decide) hstep_ok
        refine ⟨statusRunning, after, by decide, ?_, hout⟩
        apply mc_start (fn := Generated.fn_stepArithExt) rfl hacc
        refine mc_trans hprol (mc_trans hseg12 ?_)
        dsimp only [after12, restBody, Generated.fn_stepArithExt]
        apply mc_block
        apply mc_bind hcmp71 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self env12 71 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        refine mc_trans hreadX (mc_trans hreadY (mc_trans hseg86 ?_))
        dsimp only [after86, after85, after12, restBody, Generated.fn_stepArithExt]
        apply mc_block
        apply mc_call hcg_args hcg (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env86 95 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self (env86.set 95 (.scalar (.bool true))) 96 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact mc_trans hcalcP (mc_trans hseg104 hcommit)
      · -- Out of gas (`e.gas < extCost`)
        have hok_f : decide (extCost ≤ e.gas) = false := decide_eq_false hle
        have hng : (if extCost ≤ e.gas then e.gas - extCost else 0) = 0 := ite_eq_right hle
        rw [hok_f] at hcg; rw [hng] at hgasG
        let after := Memory.cleanupReusing st.nextId stG
        have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
          rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
            (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; exact hgasG
        have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
          rcases h1011 with rfl | rfl
          · have hec : extCost = 10 + 50 * exponentBytes y := rfl
            rw [hec] at hle
            rw [ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl, ethlib_expStep_ge2 _ hsp_ge2]
            simp [hle, y, Functor.map, Except.map]
          · have hec : extCost = 5 := rfl
            rw [hec] at hle
            rw [ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl, ethlib_binaryOp_ge2 _ _ _ hsp_ge2]
            rw [show GasCosts.OPCODE_SIGNEXTEND = 5 from rfl]
            simp [hle, Functor.map, Except.map]
        refine ⟨statusOutOfGas, after, by decide, ?_,
          stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) hstep_err (by decide) hgas0_after⟩
        apply mc_start (fn := Generated.fn_stepArithExt) rfl hacc
        refine mc_trans hprol (mc_trans hseg12 ?_)
        dsimp only [after12, restBody, Generated.fn_stepArithExt]
        apply mc_block
        apply mc_bind hcmp71 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self env12 71 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        refine mc_trans hreadX (mc_trans hreadY (mc_trans hseg86 ?_))
        dsimp only [after86, after85, after12, restBody, Generated.fn_stepArithExt]
        apply mc_block
        apply mc_call hcg_args hcg (bool_val_hasType false)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env86 95 _) (bool_val_valid false))) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self (env86.set 95 (.scalar (.bool false))) 96 _) (bool_val_valid true))
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide : 4 < 256))

end GuillotineEthLib.StepArithCmp
