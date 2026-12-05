import GuillotineEthLib.StepMemData

/-!
# Data & Buffer-Copy Opcode Refinement (`fn_stepDataOps`)

Proves that the Zean-lifted Zig 0.17.1 data-opcode dispatcher in
`GuillotineZean.EvmStep.Generated`:

- `FunctionId.fn_stepDataOps` (id 23):
  `CALLDATALOAD` (`0x35`), `CALLDATASIZE` (`0x36`), `CALLDATACOPY` (`0x37`),
  `CODESIZE` (`0x38`), `CODECOPY` (`0x39`),
  `RETURNDATASIZE` (`0x3d`), `RETURNDATACOPY` (`0x3e`)

directly refines `EthLib.Execution.Evm.step .fusaka` via `StepOutcomeRel`.
Zero `sorry`, zero custom axioms.
-/

namespace GuillotineEthLib.StepDataOps

open Compiler.ZigAir
open Compiler.ZigAir.Memory
open Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.EvmStep
open GuillotineZean.EvmStep.Generated
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepPureOpsA
open GuillotineEthLib.StepArithCmp
open GuillotineEthLib.StepStackCtrl
open GuillotineEthLib.StepStack
open GuillotineEthLib.StepCtrl
open GuillotineEthLib.StepMemHelpers
open GuillotineEthLib.StepMemData
open EthLib.Base (U256 byteAt)
open EthLib.Execution.Evm

private theorem fn_stepDataOps_lookup :
    Generated.functions[FunctionId.fn_stepDataOps]? = some fn_stepDataOps := rfl

private theorem mapM_eval6 {env : MemoryAir.Env} {r1 r2 r3 r4 r5 r6 : MemoryAir.Ref}
    {v1 v2 v3 v4 v5 v6 : Value}
    (h1 : r1.eval env = .ok v1) (h2 : r2.eval env = .ok v2) (h3 : r3.eval env = .ok v3)
    (h4 : r4.eval env = .ok v4) (h5 : r5.eval env = .ok v5) (h6 : r6.eval env = .ok v6) :
    [r1, r2, r3, r4, r5, r6].mapM (fun r => r.eval env) = .ok [v1, v2, v3, v4, v5, v6] := by
  simp [List.mapM, List.mapM.loop, h1, h2, h3, h4, h5, h6, bind, Except.bind, pure, Except.pure]

private theorem prim_cast_u64_id_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {n : Nat}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 64 n)) (hn : n < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) ref)).eval args env st = (.ok (u64Val n), st) :=
  prim_cast_unchecked_eval hr (by omega) (by exact_mod_cast hn)

private theorem prim_cast_u64_u256_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {n : Nat}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 64 n)) (hn : n < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 256) ref)).eval args env st =
      (.ok (u256Val (BitVec.ofNat 256 n)), st) := by
  have hlt : n < 2 ^ 256 := by omega
  have hto : (BitVec.ofNat 256 n).toNat = n := by
    rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt hlt
  have h := prim_cast_unchecked_eval (args := args) (st := st) (m := 256) hr (by omega) (by exact_mod_cast hlt)
  simpa [u256Val, hto] using h

private theorem prim_cast_u256_u64_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {w : U256}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 w.toNat)) (hw : w.toNat < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) ref)).eval args env st = (.ok (u64Val w.toNat), st) :=
  prim_cast_unchecked_eval hr (by omega) (by exact_mod_cast hw)

private theorem prim_cast_u256_u32_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {w : U256}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 w.toNat)) (hw : w.toNat < 2 ^ 32) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 32) ref)).eval args env st = (.ok (u32Val w.toNat), st) :=
  prim_cast_unchecked_eval hr (by omega) (by exact_mod_cast hw)

private theorem prim_cast_u32_u64_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {n : Nat}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 32 n)) (hn : n < 2 ^ 32) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) ref)).eval args env st = (.ok (u64Val n), st) :=
  prim_cast_unchecked_eval hr (by omega) (by exact_mod_cast (by omega : n < 2 ^ 64))

/-! ## Pure EthLib characterization lemmas for data opcodes -/

private theorem ethlib_readFrame_data (cost : Nat) (f : Evm .fusaka Nat → U256) (e : Evm .fusaka Nat)
    (hf : f { e with gas := e.gas - cost } = f e) :
    readFrame cost f e =
      if cost ≤ e.gas then
        if h : e.stack.val.length < 1024 then
          .ok { e with
            stack := ⟨f e :: e.stack.val, by unfold STACK_LIMIT; simp; omega⟩
            gas := e.gas - cost
            pc := e.pc + 1 }
        else .error .stackOverflow
      else .error .outOfGas := by
  rw [ethlib_readFrame_eq]
  by_cases hgas : cost ≤ e.gas
  · by_cases hlt : e.stack.val.length < 1024
    · simp only [hgas, hlt, ↓reduceIte, ↓reduceDIte, hf]
    · simp only [hgas, hlt, ↓reduceIte, ↓reduceDIte]
  · simp only [hgas, ↓reduceIte]

private theorem ethlib_calldataloadStep_lt1 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 1) :
    calldataloadStep e = .error .stackUnderflow := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ _ => simp at hsp

private theorem ethlib_calldataloadStep_ge1 (e : Evm .fusaka Nat) (hsp : 1 ≤ e.stack.val.length) :
    let off := e.stack.val[0]'(by omega)
    calldataloadStep e =
      if 3 ≤ e.gas then
        let w := loadWord e.message.data off.toNat 32
        .ok { e with
          stack := ⟨w :: e.stack.val.drop 1, by have := e.stack.property; simp; omega⟩
          gas := e.gas - 3
          pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons off rest =>
    dsimp only
    unfold calldataloadStep popWord pushWord EthLib.Execution.Evm.advance
    have hb : GasCosts.OPCODE_CALLDATALOAD = 3 := rfl
    have hne : rest.length ≠ STACK_LIMIT := by simp only [List.length_cons] at hlen; omega
    simp only [Stack.pop, Stack.push, hb, bind, Except.bind, pure, Except.pure, ethlib_chargeGas_nat,
      List.getElem_cons_zero]
    by_cases h : 3 ≤ gas
    · simp only [h, hne, ↓reduceDIte, ↓reduceIte, List.drop]
    · simp only [h, ↓reduceIte]

private theorem ethlib_copyToMemory_lt3 (base : Nat) (src : ByteArray) (e : Evm .fusaka Nat)
    (hsp : e.stack.val.length < 3) :
    copyToMemory base src e = .error .stackUnderflow := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ r1 => cases r1 with | nil => rfl | cons _ r2 => cases r2 with | nil => rfl | cons _ _ => simp only [List.length_cons] at hsp; omega

private theorem ethlib_returndatacopyStep_lt3 (e : Evm .fusaka Nat)
    (hsp : e.stack.val.length < 3) :
    returndatacopyStep e = .error .stackUnderflow := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ r1 => cases r1 with | nil => rfl | cons _ r2 => cases r2 with | nil => rfl | cons _ _ => simp only [List.length_cons] at hsp; omega

private theorem ethlib_copyToMemory_ge3 (base : Nat) (srcBuf : ByteArray) (e : Evm .fusaka Nat)
    (hsp : 3 ≤ e.stack.val.length) :
    let dst := e.stack.val[0]'(by omega)
    let src := e.stack.val[1]'(by omega)
    let sz := e.stack.val[2]'(by omega)
    let baseCost := base + 3 * wordCount sz.toNat
    let growth := extendMemory e.memory.size [(dst, sz)]
    copyToMemory base srcBuf e =
      if baseCost + growth.cost ≤ e.gas then
        let extMem := memoryExtend e.memory growth.expandBy
        let slice : ByteArray := ⟨(bufferRead srcBuf src.toNat sz.toNat).toArray⟩
        .ok { e with
          stack := ⟨e.stack.val.drop 3, by have := e.stack.property; simp; omega⟩
          memory := memoryWrite extMem dst.toNat slice
          gas := e.gas - (baseCost + growth.cost)
          pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons dst r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons src r2 =>
      cases r2 with
      | nil => simp at hsp
      | cons sz rest =>
        dsimp only
        unfold copyToMemory popWord EthLib.Execution.Evm.advance
        have hp : GasCosts.OPCODE_COPY_PER_WORD = 3 := rfl
        simp only [Stack.pop, hp, bind, Except.bind, pure, Except.pure, ethlib_chargeGasAndMemory_nat,
          List.getElem_cons_zero, List.getElem_cons_succ]
        by_cases h : base + 3 * wordCount sz.toNat + (extendMemory mem.size [(dst, sz)]).cost ≤ gas
        · simp only [h, ↓reduceIte]; rfl
        · simp only [h, ↓reduceIte]

private theorem ethlib_returndatacopyStep_ge3 (e : Evm .fusaka Nat)
    (hsp : 3 ≤ e.stack.val.length) :
    let dst := e.stack.val[0]'(by omega)
    let src := e.stack.val[1]'(by omega)
    let sz := e.stack.val[2]'(by omega)
    let baseCost := 3 + 3 * wordCount sz.toNat
    let growth := extendMemory e.memory.size [(dst, sz)]
    returndatacopyStep e =
      if baseCost + growth.cost ≤ e.gas then
        if e.returnData.size < src.toNat + sz.toNat then
          .error (.outOfBoundsRead src.toNat sz.toNat e.returnData.size)
        else
          let extMem := memoryExtend e.memory growth.expandBy
          let slice := memoryReadBytes e.returnData src.toNat sz.toNat
          .ok { e with
            stack := ⟨e.stack.val.drop 3, by have := e.stack.property; simp; omega⟩
            memory := memoryWrite extMem dst.toNat slice
            gas := e.gas - (baseCost + growth.cost)
            pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons dst r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons src r2 =>
      cases r2 with
      | nil => simp at hsp
      | cons sz rest =>
        dsimp only
        unfold returndatacopyStep popWord EthLib.Execution.Evm.advance
        have hb : GasCosts.OPCODE_RETURNDATACOPY_BASE = 3 := rfl
        have hp : GasCosts.OPCODE_RETURNDATACOPY_PER_WORD = 3 := rfl
        simp only [Stack.pop, hb, hp, bind, Except.bind, pure, Except.pure, ethlib_chargeGas_nat,
          List.getElem_cons_zero, List.getElem_cons_succ]
        by_cases h : 3 + 3 * wordCount sz.toNat + (extendMemory mem.size [(dst, sz)]).cost ≤ gas
        · simp only [h, ↓reduceIte]
          by_cases hoob : rd.size < src.toNat + sz.toNat
          · simp only [hoob, ↓reduceIte]; rfl
          · simp only [hoob, ↓reduceIte]; rfl
        · simp only [h, ↓reduceIte]

/-! ## Subcase 1: `CALLDATASIZE` (54), `CODESIZE` (56), `RETURNDATASIZE` (61) -/

private theorem stepDataOps_size_core (st stP : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (args : List Value) (env : MemoryAir.Env) (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)) (alloc1 alloc2 : Nat)
    (hrel : FrameRel st b e 3072)
    (hpc : e.pc < e.code.size)
    (hop : op = (byteAt e.code e.pc).toNat)
    (hszOp : op = 54 ∨ op = 56 ∨ op = 61)
    (hvP : stP.valid = true) (hposP : 0 < stP.nextAddress)
    (hnidP : stP.nextId = st.nextId + 2) (hnaP : stP.nextAddress ≤ st.nextAddress + 32)
    (halloc1 : alloc1 = st.nextId) (halloc2 : alloc2 = st.nextId + 1)
    (hpb0P : PreservesHeapBounds st stP) (hpres0P : CallerHeapUnchanged st stP)
    (hload1_P : Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr))
    (hload2_P : Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr))
    (he0 : env 0 = some (u8Val op))
    (he1 : env 1 = some (.pointer regsPtrTy b.regsAddr))
    (he9 : env 9 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩))
    (he12 : env 12 = some (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩))
    (he15 : env 15 = some (u64Val e.stack.val.length)) :
    ∃ status after,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
          .block 28 (.scalar .unit) (
            .bind 29 (.scalar .bool) (.call FunctionId.fn_chargeGas [(.local 1), (.constant (.scalar (.int false 64 (2))))]) <|
            .bind 30 (.scalar .bool) (.memory (.booleanNot (.local 29))) <|
            .branch (.local 30)
              ((.ret (.constant (.scalar (.int false 8 (4))))))
              ((.jump 28 (.constant (.scalar .unit))))
          ) <|
          .block 34 (.scalar .unit) (
            .bind 35 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 15) (.constant (.int false 64 (1024)))))) <|
            .branch (.local 35)
              (
                .bind 36 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (6))))]) <|
                (.ret (.local 36))
              )
              ((.jump 34 (.constant (.scalar .unit))))
          ) <|
          .bind 40 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 15)))) <|
          .bind 41 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
          .bind 42 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 41) (.local 40))) <|
          .block 43 (.scalar (.int false 256)) (
            .bind 15800 (.scalar .bool) (.memory (.scalar (.inRanges (.local 0) [((54), (54))]))) <|
            .branch (.local 15800)
              (
                .bind 44 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                .bind 45 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 44) (.constant (.scalar (.int false 64 (6)))))) <|
                .bind 46 (.scalar (.int false 64)) (.memory (.load (.local 45))) <|
                .bind 47 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 46)))) <|
                (.jump 43 (.local 47))
              )
              (
                .bind 15801 (.scalar .bool) (.memory (.scalar (.inRanges (.local 0) [((56), (56))]))) <|
                .branch (.local 15801)
                  (
                    .bind 49 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                    .bind 50 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 49) (.constant (.scalar (.int false 64 (5)))))) <|
                    .bind 51 (.scalar (.int false 64)) (.memory (.load (.local 50))) <|
                    .bind 52 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 51)))) <|
                    (.jump 43 (.local 52))
                  )
                  (
                    .bind 54 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                    .bind 55 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 54) (.constant (.scalar (.int false 64 (7)))))) <|
                    .bind 56 (.scalar (.int false 64)) (.memory (.load (.local 55))) <|
                    .bind 57 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 56)))) <|
                    (.jump 43 (.local 57))
                  )
              )
          ) <|
          .bind 60 (.scalar .unit) (.memory (.store (.local 42) (.local 43))) <|
          .bind 61 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
          .bind 62 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 61) (.constant (.scalar (.int false 64 (1)))))) <|
          .bind 63 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 15) (.constant (.int false 64 (1)))))) <|
          .bind 64 (.scalar .unit) (.memory (.store (.local 62) (.local 63))) <|
          .bind 65 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
          .bind 66 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 65) (.constant (.scalar (.int false 64 (0)))))) <|
          .bind 67 (.scalar (.int false 64)) (.memory (.load (.local 66))) <|
          .bind 68 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 67) (.constant (.int false 64 (1)))))) <|
          .bind 69 (.scalar .unit) (.memory (.store (.local 66) (.local 68))) <|
          (.ret (.constant (.scalar (.int false 8 (0)))))), env, stP, frames⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt256 : op < 256 := by omega
  have hsp_le : e.stack.val.length ≤ 1024 := e.stack.property
  have hsp_lt64 : e.stack.val.length < 2 ^ 64 := by omega
  have hpc_lt64 : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc1_bound : e.pc + 1 < 2 ^ 32 := by have := hrel.codeBound; omega
  have hpc1_lt64 : e.pc + 1 < 2 ^ 64 := by omega
  have hgas_lt64 : e.gas < 2 ^ 64 := hrel.gasBound
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := by
    simpa using byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hroff := hrel.regsReg.1
  have hsoff := hrel.stackReg.1
  have hhead : st.nextAddress + 3072 < Memory.addressLimit := hrel.addrHeadroom
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpres0P _ hregs_lt)
  have hstackP : StackRegion stP b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpres0P _ hstack_lt)
  have hmemP : ByteArray.Region stP ⟨b.memAddr, b.memCap⟩ true := byteRegion_of_lookup_eq hrel.memReg (hpres0P _ hmem_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    rw [load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.gasEq
  let szVal : Nat := if op = 54 then e.message.data.size else if op = 56 then e.code.size else e.returnData.size
  have hszVal_lt64 : szVal < 2 ^ 64 := by
    dsimp only [szVal]; split
    · have := hrel.calldataBound; omega
    · split
      · have := hrel.codeBound; omega
      · have := hrel.returndataBound; omega
  let szFn : Evm .fusaka Nat → U256 := fun evm =>
    if op = 54 then BitVec.ofNat 256 evm.message.data.size
    else if op = 56 then BitVec.ofNat 256 evm.code.size
    else BitVec.ofNat 256 evm.returnData.size
  have hszFn_e : szFn e = BitVec.ofNat 256 szVal := by
    dsimp only [szFn, szVal]; split
    · rfl
    · split <;> rfl
  have hszFn_gas : szFn { e with gas := e.gas - 2 } = szFn e := rfl
  have hstep_sz : EthLib.Execution.Evm.step .fusaka e = .next <$> readFrame 2 szFn e := by
    rcases hszOp with rfl | rfl | rfl
    · have hbyte : byteAt e.code e.pc = 0x36 := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
      have h2 : GasCosts.OPCODE_CALLDATASIZE = 2 := rfl
      simpa [szFn, h2] using ethlib_step_of_memoryData (op := .calldatasize) hpc (by rw [hbyte]; decide) rfl rfl rfl
    · have hbyte : byteAt e.code e.pc = 0x38 := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
      have h2 : GasCosts.OPCODE_CODESIZE = 2 := rfl
      simpa [szFn, h2] using ethlib_step_of_memoryData (op := .codesize) hpc (by rw [hbyte]; decide) rfl rfl rfl
    · have hbyte : byteAt e.code e.pc = 0x3d := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
      have h2 : GasCosts.OPCODE_RETURNDATASIZE = 2 := rfl
      simpa [szFn, h2] using ethlib_step_of_memoryData (op := .returndatasize) hpc (by rw [hbyte]; decide) rfl rfl rfl
  obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpbG, hregsG, hgasG, hothRegG, hothIdG⟩ :=
    call_chargeGas stP b.regsAddr e.gas 2 hvP hposP (by omega) hregsP hgas_lt64 (by omega) hgasP
  have hargs_cg : List.mapM (fun r : MemoryAir.Ref => r.eval env)
      [(.local 1), (.constant (.scalar (.int false 64 2)))] =
      .ok [.pointer regsPtrTy b.regsAddr, u64Val 2] :=
    mapM_eval2 (ref_local_eval he1 (ptr_val_valid _ _ _ _)) (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64)))
  by_cases hgas : 2 ≤ e.gas
  · -- Gas OK
    have hokG : decide (2 ≤ e.gas) = true := decide_eq_true hgas
    rw [hokG] at hstepsG
    have hgasG' : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) =
        .ok (u64Val (e.gas - 2)) := by simpa [hgas] using hgasG
    let sp := e.stack.val.length
    by_cases hsp : 1024 ≤ sp
    · -- Stack overflow (status 6)
      obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
        call_haltError stG b.regsAddr 6 hvG hposG (by have hlim : Memory.addressLimit = 2 ^ 64 := rfl; omega) hregsG (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        simp only [regPtr, regGas, hroff, Nat.zero_add]
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackOverflow := by
        rw [hstep_sz, ethlib_readFrame_data 2 szFn e hszFn_gas, hszFn_e]
        simp only [hgas, show ¬ e.stack.val.length < 1024 by omega, ↓reduceIte, ↓reduceDIte]; rfl
      refine ⟨6, after, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          hstep_err (by simp [EvmError.aborts]) hgas0⟩
      apply mc_block
      apply mc_call hargs_cg hstepsG (bool_val_hasType true)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 29 _) (bool_val_valid true))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 30 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .ge)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1024 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 35 _) (bool_val_valid true))
      apply mc_call (mapM_eval2
        (ref_local_eval (by simp [env_set_ne, he1]) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u8_val_valid (by decide : 6 < 256)))) hstepsH (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self _ 36 _) (u8_val_valid (by decide : 6 < 256))) (u8_val_hasType (by decide))
    · -- Success: push BitVec.ofNat 256 szVal, sp := sp + 1, pc := pc + 1
      have hsp_lt1024 : sp < 1024 := by omega
      have hsp1_lt64 : sp + 1 < 2 ^ 64 := by omega
      have hstackG : StackRegion stG b.stackAddr :=
        stackRegion_of_lookup_eq hstackP (hothIdG _ (by omega) (Ne.symm hrel.regsStackDisj))
      have hmemG : ByteArray.Region stG ⟨b.memAddr, b.memCap⟩ true :=
        byteRegion_of_lookup_eq hmemP (hothIdG b.memAddr.allocation (by omega) (Ne.symm hrel.regsMemDisj))
      have hload1_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [load_eq_of_lookup' (hothIdG alloc1 (by omega) (by omega))]; exact hload1_P
      have hload2_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩) =
          .ok (.pointer stackPtrTy b.stackAddr) := by
        rw [load_eq_of_lookup' (hothIdG alloc2 (by omega) (by omega))]; exact hload2_P
      have hepSlotG : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) sp =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * sp⟩) :=
        stack_elementPointer hvG hstackG hsp_lt1024
      let w : U256 := BitVec.ofNat 256 szVal
      obtain ⟨stS, hstS, hvS, hnidS, hnaS, hstackS, hloadTopS, hothSlotS, hothIdS⟩ :=
        stack_store_ok (w := w) hvG hstackG hsp_lt1024
      have hregsS : RegsRegion stS b.regsAddr := regsRegion_of_lookup_eq hregsG (hothIdS _ hrel.regsStackDisj)
      have hload1_S : Memory.load stS (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [load_eq_of_lookup' (hothIdS alloc1 (by omega))]; exact hload1_G
      have hepSpS : Memory.elementPointer stS (.pointer regsPtrTy b.regsAddr) 1 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regSp⟩) :=
        regs_elementPointer hvS hregsS (by decide)
      obtain ⟨stR1, hstR1, hvR1, _, _, hregsR1, hspR1, hothRegR1, hothIdR1⟩ :=
        regs_store_ok hvS hregsS (by decide : regSp < regCount) hsp1_lt64
      have hload1_R1 : Memory.load stR1 (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [load_eq_of_lookup' (hothIdR1 alloc1 (by omega))]; exact hload1_S
      have hepPcR1 : Memory.elementPointer stR1 (.pointer regsPtrTy b.regsAddr) 0 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) :=
        regs_elementPointer hvR1 hregsR1 (by decide)
      have hloadPcR1 : Memory.load stR1 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) =
          .ok (u64Val e.pc) := by
        rw [hothRegR1 regPc (by decide), load_eq_of_lookup' (hothIdS _ hrel.regsStackDisj),
            hothRegG regPc (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]
        simpa [regPtr, hroff, u64Val] using hrel.pcEq
      obtain ⟨stF, hstF, hvF, _, _, hregsF, hpcF, hothRegF, hothIdF⟩ :=
        regs_store_ok hvR1 hregsR1 (by decide : regPc < regCount) hpc1_lt64
      have hpb0F : PreservesHeapBounds st stF :=
        preservesHeapBounds_trans hpb0P (preservesHeapBounds_trans hpbG
          (preservesHeapBounds_trans (preservesHeapBounds_of_store hstS)
            (preservesHeapBounds_trans (preservesHeapBounds_of_store hstR1) (preservesHeapBounds_of_store hstF))))
      have hbF : HeapBoundedBy stF.heap st.nextId st.nextAddress :=
        hpb0F.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
      let newStack : Stack := ⟨w :: e.stack.val, by unfold STACK_LIMIT; simp; omega⟩
      have hregs_unch_G : ∀ r, r ≠ regPc → r ≠ regSp →
          Memory.load stF (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) =
          Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) := fun r hnpc hnsp => by
        rw [hothRegF r hnpc, hothRegR1 r hnsp, load_eq_of_lookup' (hothIdS _ hrel.regsStackDisj)]
      have hrelAfter : FrameRel (Memory.cleanupReusing st.nextId stF) b
          { e with stack := newStack, memory := e.memory, gas := e.gas - 2, pc := e.pc + 1 } 3072 := by
        apply frameRel_of_regs_stack_mem_update hrel hvF hbF hregsF
          (stackRegion_of_lookup_eq hstackS (by
            rw [hothIdF _ (Ne.symm hrel.regsStackDisj), hothIdR1 _ (Ne.symm hrel.regsStackDisj)]))
          (byteRegion_of_lookup_eq hmemG (by
            rw [hothIdF _ (Ne.symm hrel.regsMemDisj), hothIdR1 _ (Ne.symm hrel.regsMemDisj),
                hothIdS _ (Ne.symm hrel.stackMemDisj)]))
          hrel.memLeCap hrel.memAligned hpc1_bound (by omega)
        · intro id hid hnr hns hnm
          rw [hothIdF id hnr, hothIdR1 id hnr, hothIdS id hns, hothIdG id (by omega) hnr, hpres0P id hid]
        · simpa [regPtr, hroff, u64Val] using hpcF
        · simp only [regPtr, hroff, Nat.zero_add]
          rw [hothRegF regSp (by decide)]
          have hlen : newStack.val.length = sp + 1 := by simp [newStack, sp]
          rw [hlen]; exact hspR1
        · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regGas (by decide) (by decide)]; exact hgasG'
        · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regMemLen (by decide) (by decide), hothRegG regMemLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memLenEq
        · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regMemCap (by decide) (by decide), hothRegG regMemCap (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memCapEq
        · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regCodeLen (by decide) (by decide), hothRegG regCodeLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.codeLenEq
        · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regCalldataLen (by decide) (by decide), hothRegG regCalldataLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.calldataLenEq
        · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regReturndataLen (by decide) (by decide), hothRegG regReturndataLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.returndataLenEq
        · intro i hi
          have hlen : newStack.val.length = sp + 1 := by simp [newStack, sp]
          have hluS_F : stF.heap.lookup b.stackAddr.allocation = stS.heap.lookup b.stackAddr.allocation := by
            rw [hothIdF _ (Ne.symm hrel.regsStackDisj), hothIdR1 _ (Ne.symm hrel.regsStackDisj)]
          simp only [stackPtr, hsoff, Nat.zero_add]
          rw [load_eq_of_lookup' hluS_F]
          cases i with
          | zero =>
            have hidx : newStack.val.length - 1 - 0 = sp := by omega
            rw [hidx]; exact hloadTopS
          | succ k =>
            have hk : k < sp := by omega
            have hidx : newStack.val.length - 1 - (k + 1) = sp - 1 - k := by omega
            have hluS_0 : stG.heap.lookup b.stackAddr.allocation = st.heap.lookup b.stackAddr.allocation := by
              rw [hothIdG _ (by omega) (Ne.symm hrel.regsStackDisj), hpres0P _ hstack_lt]
            rw [hidx, hothSlotS _ (by omega), load_eq_of_lookup' hluS_0]
            simpa [newStack, stackPtr, hsoff, sp] using hrel.stackEq k hk
        · intro i hi
          have hluM_F : stF.heap.lookup b.memAddr.allocation = st.heap.lookup b.memAddr.allocation := by
            rw [hothIdF _ (Ne.symm hrel.regsMemDisj), hothIdR1 _ (Ne.symm hrel.regsMemDisj),
                hothIdS _ (Ne.symm hrel.stackMemDisj), hothIdG _ (by omega) (Ne.symm hrel.regsMemDisj),
                hpres0P _ hmem_lt]
          unfold memBytePtr; rw [load_eq_of_lookup' hluM_F]; exact hrel.memEq i hi
      -- Helper to finish binds 60..69 + ret 0 after block 43 produces `u256Val w`
      have finish_tail : ∀ {e43 : MemoryAir.Env},
          e43 9 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) →
          e43 15 = some (u64Val sp) →
          e43 42 = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * sp⟩) →
          e43 43 = some (u256Val w) →
          Steps Generated.functions
            (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
              .bind 60 (.scalar .unit) (.memory (.store (.local 42) (.local 43))) <|
              .bind 61 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
              .bind 62 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 61) (.constant (.scalar (.int false 64 (1)))))) <|
              .bind 63 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 15) (.constant (.int false 64 (1)))))) <|
              .bind 64 (.scalar .unit) (.memory (.store (.local 62) (.local 63))) <|
              .bind 65 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
              .bind 66 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 65) (.constant (.scalar (.int false 64 (0)))))) <|
              .bind 67 (.scalar (.int false 64)) (.memory (.load (.local 66))) <|
              .bind 68 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 67) (.constant (.int false 64 (1)))))) <|
              .bind 69 (.scalar .unit) (.memory (.store (.local 66) (.local 68))) <|
              (.ret (.constant (.scalar (.int false 8 (0)))))), e43, stG, frames⟩⟩, [], .reuse⟩)
            (.finished (.ok (u8Val 0)) (Memory.cleanupReusing st.nextId stF)) := by
        intro e43 h9 h15 h42 h43
        apply mc_bind (prim_store_eval (ref_local_eval h42 (ptr_val_valid _ _ _ _))
          (ref_local_eval h43 (u256_val_valid w)) hstS) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h9]) (ptr_val_valid _ _ _ _)) hload1_S) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 61 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSpS) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 63 _) (u64_val_valid hsp1_lt64)) hstR1) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h9]) (ptr_val_valid _ _ _ _)) hload1_R1) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 65 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hepPcR1) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 66 _) (ptr_val_valid _ _ _ _)) hloadPcR1) (u64_val_hasType hpc_lt64)
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hpc1_lt64) (u64_val_hasType hpc1_lt64)
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 68 _) (u64_val_valid hpc1_lt64)) hstF) unit_val_hasType
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
      refine ⟨0, Memory.cleanupReusing st.nextId stF, ?_, ?_⟩
      · apply mc_block
        apply mc_call hargs_cg hstepsG (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 29 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 30 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1024 < 2 ^ 64)))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 35 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_cast_u64_id_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64)) hsp_lt64)
          (u64_val_hasType hsp_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hload2_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 41 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self]) (u64_val_valid hsp_lt64)) hepSlotG) (ptr_val_hasType _ _ _ _)
        apply mc_block
        rcases hszOp with rfl | rfl | rfl
        · -- CALLDATASIZE (54) -> regCalldataLen (6)
          have hsz_eq : szVal = e.message.data.size := rfl
          have hep6 : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 6 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCalldataLen⟩) :=
            regs_elementPointer hvG hregsG (by decide)
          have hload6 : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCalldataLen⟩) =
              .ok (u64Val szVal) := by
            rw [hothRegG regCalldataLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt), hsz_eq]
            simpa [regPtr, hroff, u64Val] using hrel.calldataLenEq
          apply mc_bind (prim_inRanges_u8_eval (lo := 54) (hi := 54)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt256))) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 15800 _) (bool_val_valid true))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hload1_G) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 44 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 6 < 2 ^ 64))) hep6) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 45 _) (ptr_val_valid _ _ _ _)) hload6) (u64_val_hasType hszVal_lt64)
          apply mc_bind (prim_cast_u64_u256_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hszVal_lt64)) hszVal_lt64) (u256_val_hasType w)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 47 _) (u256_val_valid w)) (u256_val_hasType w)
          exact finish_tail (by simp [env_set_ne, he9]) (by simp [env_set_ne, he15, sp]) (by simp [env_set_ne, env_set_self]) (by simp [env_set_self])
        · -- CODESIZE (56) -> regCodeLen (5)
          have hsz_eq : szVal = e.code.size := rfl
          have hep5 : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 5 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCodeLen⟩) :=
            regs_elementPointer hvG hregsG (by decide)
          have hload5 : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCodeLen⟩) =
              .ok (u64Val szVal) := by
            rw [hothRegG regCodeLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt), hsz_eq]
            simpa [regPtr, hroff, u64Val] using hrel.codeLenEq
          apply mc_bind (prim_inRanges_u8_eval (lo := 54) (hi := 54)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt256))) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 15800 _) (bool_val_valid false))
          apply mc_bind (prim_inRanges_u8_eval (lo := 56) (hi := 56)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt256))) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 15801 _) (bool_val_valid true))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hload1_G) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 49 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 5 < 2 ^ 64))) hep5) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 50 _) (ptr_val_valid _ _ _ _)) hload5) (u64_val_hasType hszVal_lt64)
          apply mc_bind (prim_cast_u64_u256_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hszVal_lt64)) hszVal_lt64) (u256_val_hasType w)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 52 _) (u256_val_valid w)) (u256_val_hasType w)
          exact finish_tail (by simp [env_set_ne, he9]) (by simp [env_set_ne, he15, sp]) (by simp [env_set_ne, env_set_self]) (by simp [env_set_self])
        · -- RETURNDATASIZE (61) -> regReturndataLen (7)
          have hsz_eq : szVal = e.returnData.size := rfl
          have hep7 : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 7 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regReturndataLen⟩) :=
            regs_elementPointer hvG hregsG (by decide)
          have hload7 : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regReturndataLen⟩) =
              .ok (u64Val szVal) := by
            rw [hothRegG regReturndataLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt), hsz_eq]
            simpa [regPtr, hroff, u64Val] using hrel.returndataLenEq
          apply mc_bind (prim_inRanges_u8_eval (lo := 54) (hi := 54)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt256))) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 15800 _) (bool_val_valid false))
          apply mc_bind (prim_inRanges_u8_eval (lo := 56) (hi := 56)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt256))) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 15801 _) (bool_val_valid false))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hload1_G) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 54 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 7 < 2 ^ 64))) hep7) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 55 _) (ptr_val_valid _ _ _ _)) hload7) (u64_val_hasType hszVal_lt64)
          apply mc_bind (prim_cast_u64_u256_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hszVal_lt64)) hszVal_lt64) (u256_val_hasType w)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 57 _) (u256_val_valid w)) (u256_val_hasType w)
          exact finish_tail (by simp [env_set_ne, he9]) (by simp [env_set_ne, he15, sp]) (by simp [env_set_ne, env_set_self]) (by simp [env_set_self])
      · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
        refine ⟨_, ?_, hrelAfter⟩
        rw [hstep_sz, ethlib_readFrame_data 2 szFn e hszFn_gas, hszFn_e]
        simp only [hgas, show e.stack.val.length < 1024 by omega, ↓reduceIte, ↓reduceDIte]; rfl
  · -- Out of gas (status 4)
    have hokG : decide (2 ≤ e.gas) = false := decide_eq_false hgas
    rw [hokG] at hstepsG
    have hgas0G : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) =
        .ok (u64Val 0) := by simpa [hgas] using hgasG
    let after := Memory.cleanupReusing st.nextId stG
    have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      simp only [regPtr, regGas, hroff, Nat.zero_add]
      rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; exact hgas0G
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
      rw [hstep_sz, ethlib_readFrame_data 2 szFn e hszFn_gas, hszFn_e]; simp only [hgas, ↓reduceIte]; rfl
    refine ⟨4, after, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by simp [EvmError.aborts]) hgas0⟩
    apply mc_block
    apply mc_call hargs_cg hstepsG (bool_val_hasType false)
    apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 29 _) (bool_val_valid false))) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 30 _) (bool_val_valid true))
    exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Subcase 2: `CALLDATALOAD` (53) -/

private theorem stepDataOps_calldataload_core (st stP : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (args : List Value) (env : MemoryAir.Env) (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)) (alloc1 alloc2 : Nat)
    (hrel : FrameRel st b e 3072)
    (hpc : e.pc < e.code.size)
    (hop : (byteAt e.code e.pc).toNat = 53)
    (hvP : stP.valid = true) (hposP : 0 < stP.nextAddress)
    (hnidP : stP.nextId = st.nextId + 2) (hnaP : stP.nextAddress ≤ st.nextAddress + 32)
    (halloc1 : alloc1 = st.nextId) (halloc2 : alloc2 = st.nextId + 1)
    (hpb0P : PreservesHeapBounds st stP) (hpres0P : CallerHeapUnchanged st stP)
    (hload1_P : Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr))
    (hload2_P : Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr))
    (he1 : env 1 = some (.pointer regsPtrTy b.regsAddr))
    (he5 : env 5 = some (.pointer roBytePtrTy b.calldataAddr))
    (he9 : env 9 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩))
    (he12 : env 12 = some (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩))
    (he15 : env 15 = some (u64Val e.stack.val.length)) :
    ∃ status after,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
          .block 75 (.scalar .unit) (
            .bind 76 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 15) (.constant (.int false 64 (1)))))) <|
            .branch (.local 76)
              (
                .bind 77 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (5))))]) <|
                (.ret (.local 77))
              )
              ((.jump 75 (.constant (.scalar .unit))))
          ) <|
          .block 81 (.scalar .unit) (
            .bind 82 (.scalar .bool) (.call FunctionId.fn_chargeGas [(.local 1), (.constant (.scalar (.int false 64 (3))))]) <|
            .bind 83 (.scalar .bool) (.memory (.booleanNot (.local 82))) <|
            .branch (.local 83)
              ((.ret (.constant (.scalar (.int false 8 (4))))))
              ((.jump 81 (.constant (.scalar .unit))))
          ) <|
          .bind 87 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (1)))))) <|
          .bind 88 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 87)))) <|
          .bind 89 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
          .bind 90 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 89) (.local 88))) <|
          .bind 91 (.scalar (.int false 256)) (.memory (.load (.local 90))) <|
          .bind 92 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
          .bind 93 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 92) (.constant (.scalar (.int false 64 (6)))))) <|
          .bind 94 (.scalar (.int false 64)) (.memory (.load (.local 93))) <|
          .bind 95 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (1)))))) <|
          .bind 96 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 95)))) <|
          .bind 97 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
          .bind 98 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 97) (.local 96))) <|
          .block 99 (.scalar (.int false 256)) (
            .bind 100 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 94)))) <|
            .bind 101 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 91) (.local 100)))) <|
            .branch (.local 101)
              ((.jump 99 (.constant (.scalar (.int false 256 (0))))))
              (
                .bind 103 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 91)))) <|
                .bind 104 (.scalar (.int false 256)) (.call FunctionId.fn_loadBeWord [(.local 5), (.local 94), (.local 103), (.constant (.scalar (.int false 64 (32))))]) <|
                (.jump 99 (.local 104))
              )
          ) <|
          .bind 107 (.scalar .unit) (.memory (.store (.local 98) (.local 99))) <|
          .bind 108 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
          .bind 109 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 108) (.constant (.scalar (.int false 64 (0)))))) <|
          .bind 110 (.scalar (.int false 64)) (.memory (.load (.local 109))) <|
          .bind 111 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 110) (.constant (.int false 64 (1)))))) <|
          .bind 112 (.scalar .unit) (.memory (.store (.local 109) (.local 111))) <|
          (.ret (.constant (.scalar (.int false 8 (0)))))), env, stP, frames⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hbyte : byteAt e.code e.pc = 0x35 := UInt8.toNat_inj.mp (by rw [hop]; rfl)
  have hstep_cdl : EthLib.Execution.Evm.step .fusaka e = .next <$> calldataloadStep e :=
    ethlib_step_of_memoryData (op := .calldataload) hpc (by rw [hbyte]; decide) rfl rfl rfl
  have hsp_le : e.stack.val.length ≤ 1024 := e.stack.property
  have hsp_lt64 : e.stack.val.length < 2 ^ 64 := by omega
  have hpc_lt64 : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc1_bound : e.pc + 1 < 2 ^ 32 := by have := hrel.codeBound; omega
  have hpc1_lt64 : e.pc + 1 < 2 ^ 64 := by omega
  have hgas_lt64 : e.gas < 2 ^ 64 := hrel.gasBound
  have hcd_lt64 : e.message.data.size < 2 ^ 64 := by have := hrel.calldataBound; omega
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := by
    simpa using byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hcd_lt : b.calldataAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.calldataReg
  have hroff := hrel.regsReg.1
  have hsoff := hrel.stackReg.1
  have hhead : st.nextAddress + 3072 < Memory.addressLimit := hrel.addrHeadroom
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpres0P _ hregs_lt)
  have hstackP : StackRegion stP b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpres0P _ hstack_lt)
  have hmemP : ByteArray.Region stP ⟨b.memAddr, b.memCap⟩ true := byteRegion_of_lookup_eq hrel.memReg (hpres0P _ hmem_lt)
  let sp := e.stack.val.length
  by_cases hsp1 : sp < 1
  · -- Stack underflow
    obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
      call_haltError stP b.regsAddr 5 hvP hposP (by omega) hregsP (by decide)
    let after := Memory.cleanupReusing st.nextId stH
    have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      simp only [regPtr, regGas, hroff, Nat.zero_add]
      rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
    refine ⟨5, after, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        (by rw [hstep_cdl, ethlib_calldataloadStep_lt1 e hsp1]; rfl) (by simp [EvmError.aborts]) hgas0⟩
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [sp, u64Val] using he15)) (u64_scalar_valid hsp_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 76 _) (bool_val_valid true))
    apply mc_call (mapM_eval2
      (ref_local_eval (by simp [env_set_ne, he1]) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u8_val_valid (by decide : 5 < 256)))) hstepsH (u8_val_hasType (by decide))
    exact mc_ret_top (ref_local_eval (env_set_self _ 77 _) (u8_val_valid (by decide : 5 < 256))) (u8_val_hasType (by decide))
  · -- sp ≥ 1
    have hsp1' : 1 ≤ sp := by omega
    have hsp1_lt64 : sp - 1 < 2 ^ 64 := by omega
    have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
      rw [load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.gasEq
    obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpbG, hregsG, hgasG, hothRegG, hothIdG⟩ :=
      call_chargeGas stP b.regsAddr e.gas 3 hvP hposP (by omega) hregsP hgas_lt64 (by omega) hgasP
    by_cases hgas : 3 ≤ e.gas
    · have hokG : decide (3 ≤ e.gas) = true := decide_eq_true hgas
      rw [hokG] at hstepsG
      have hgasG' : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) =
          .ok (u64Val (e.gas - 3)) := by simpa [hgas] using hgasG
      let off : U256 := e.stack.val[0]'(by omega)
      let w : U256 := loadWord e.message.data off.toNat 32
      have hstackG : StackRegion stG b.stackAddr :=
        stackRegion_of_lookup_eq hstackP (hothIdG _ (by omega) (Ne.symm hrel.regsStackDisj))
      have hmemG : ByteArray.Region stG ⟨b.memAddr, b.memCap⟩ true :=
        byteRegion_of_lookup_eq hmemP (hothIdG b.memAddr.allocation (by omega) (Ne.symm hrel.regsMemDisj))
      have hload1_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
          .ok (.pointer regsPtrTy b.regsAddr) := by
        rw [load_eq_of_lookup' (hothIdG alloc1 (by omega) (by omega))]; exact hload1_P
      have hload2_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩) =
          .ok (.pointer stackPtrTy b.stackAddr) := by
        rw [load_eq_of_lookup' (hothIdG alloc2 (by omega) (by omega))]; exact hload2_P
      have hepOffG : Memory.elementPointer stG (.pointer stackPtrTy b.stackAddr) (sp - 1) =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) :=
        stack_elementPointer hvG hstackG (by omega)
      have hloadOffG : Memory.load stG (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) =
          .ok (u256Val off) := by
        rw [load_eq_of_lookup' (hothIdG _ (by omega) (Ne.symm hrel.regsStackDisj)),
            load_eq_of_lookup' (hpres0P _ hstack_lt)]
        simpa [stackPtr, hsoff, off, sp, Nat.sub_zero] using hrel.stackEq 0 (by omega)
      have hepCdLenG : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 6 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCalldataLen⟩) :=
        regs_elementPointer hvG hregsG (by decide)
      have hloadCdLenG : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCalldataLen⟩) =
          .ok (u64Val e.message.data.size) := by
        rw [hothRegG regCalldataLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]
        simpa [regPtr, hroff, u64Val] using hrel.calldataLenEq
      -- Helper to finish binds 107..112 + ret 0 from any state `stL` with unchanged caller heap from `stG`
      have finish_from_stL : ∀ (stL : State) (e99 : MemoryAir.Env),
          stL.valid = true → PreservesHeapBounds stG stL →
          (∀ id < stG.nextId, stL.heap.lookup id = stG.heap.lookup id) →
          e99 9 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) →
          e99 98 = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) →
          e99 99 = some (u256Val w) →
          ∃ after,
            Steps Generated.functions
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
                .bind 107 (.scalar .unit) (.memory (.store (.local 98) (.local 99))) <|
                .bind 108 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                .bind 109 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 108) (.constant (.scalar (.int false 64 (0)))))) <|
                .bind 110 (.scalar (.int false 64)) (.memory (.load (.local 109))) <|
                .bind 111 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 110) (.constant (.int false 64 (1)))))) <|
                .bind 112 (.scalar .unit) (.memory (.store (.local 109) (.local 111))) <|
                (.ret (.constant (.scalar (.int false 8 (0)))))), e99, stL, frames⟩⟩, [], .reuse⟩)
              (.finished (.ok (u8Val 0)) after) ∧
            StepOutcomeRel st after b 0 e 3072 := by
        intro stL e99 hvL hpbL hunchL h9 h98 h99
        have hregsL : RegsRegion stL b.regsAddr := regsRegion_of_lookup_eq hregsG (hunchL _ (by have := hpbG.1; omega))
        have hstackL : StackRegion stL b.stackAddr := stackRegion_of_lookup_eq hstackG (hunchL _ (by have := hpbG.1; omega))
        have hmemL : ByteArray.Region stL ⟨b.memAddr, b.memCap⟩ true := byteRegion_of_lookup_eq hmemG (hunchL b.memAddr.allocation (by have := hpbG.1; omega))
        obtain ⟨stS, hstS, hvS, _, _, hstackS, hloadTopS, hothSlotS, hothIdS⟩ :=
          stack_store_ok (w := w) hvL hstackL (by omega : sp - 1 < 1024)
        have hregsS : RegsRegion stS b.regsAddr := regsRegion_of_lookup_eq hregsL (hothIdS _ hrel.regsStackDisj)
        have hmemS : ByteArray.Region stS ⟨b.memAddr, b.memCap⟩ true := byteRegion_of_lookup_eq hmemL (hothIdS _ (Ne.symm hrel.stackMemDisj))
        have hload1_S : Memory.load stS (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
            .ok (.pointer regsPtrTy b.regsAddr) := by
          rw [load_eq_of_lookup' (hothIdS alloc1 (by omega)), load_eq_of_lookup' (hunchL alloc1 (by have := hpbG.1; omega))]
          exact hload1_G
        have hepPcS : Memory.elementPointer stS (.pointer regsPtrTy b.regsAddr) 0 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) :=
          regs_elementPointer hvS hregsS (by decide)
        have hloadPcS : Memory.load stS (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) =
            .ok (u64Val e.pc) := by
          rw [load_eq_of_lookup' (hothIdS _ hrel.regsStackDisj),
              load_eq_of_lookup' (hunchL _ (by have := hpbG.1; omega)),
              hothRegG regPc (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]
          simpa [regPtr, hroff, u64Val] using hrel.pcEq
        obtain ⟨stF, hstF, hvF, _, _, hregsF, hpcF, hothRegF, hothIdF⟩ :=
          regs_store_ok hvS hregsS (by decide : regPc < regCount) hpc1_lt64
        have hpb0F : PreservesHeapBounds st stF :=
          preservesHeapBounds_trans hpb0P (preservesHeapBounds_trans hpbG
            (preservesHeapBounds_trans hpbL (preservesHeapBounds_trans
              (preservesHeapBounds_of_store hstS) (preservesHeapBounds_of_store hstF))))
        have hbF : HeapBoundedBy stF.heap st.nextId st.nextAddress :=
          hpb0F.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
        have hregs_unch_G : ∀ r, r ≠ regPc →
            Memory.load stF (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) =
            Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) := fun r hnpc => by
          rw [hothRegF r hnpc, load_eq_of_lookup' (hothIdS _ hrel.regsStackDisj),
              load_eq_of_lookup' (hunchL _ (by have := hpbG.1; omega))]
        let newStack : Stack := ⟨w :: e.stack.val.drop 1, by have := e.stack.property; simp; omega⟩
        have hrelAfter : FrameRel (Memory.cleanupReusing st.nextId stF) b
            { e with stack := newStack, memory := e.memory, gas := e.gas - 3, pc := e.pc + 1 } 3072 := by
          apply frameRel_of_regs_stack_mem_update hrel hvF hbF hregsF
            (stackRegion_of_lookup_eq hstackS (hothIdF _ (Ne.symm hrel.regsStackDisj)))
            (byteRegion_of_lookup_eq hmemS (hothIdF _ (Ne.symm hrel.regsMemDisj)))
            hrel.memLeCap hrel.memAligned hpc1_bound (by omega)
          · intro id hid hnr hns hnm
            rw [hothIdF id hnr, hothIdS id hns, hunchL id (by have := hpbG.1; omega),
                hothIdG id (by omega) hnr, hpres0P id hid]
          · simpa [regPtr, hroff, u64Val] using hpcF
          · simp only [regPtr, hroff, Nat.zero_add]
            rw [hregs_unch_G regSp (by decide), hothRegG regSp (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]
            have hlen : newStack.val.length = sp := by simp [newStack, sp]; omega
            rw [hlen]; simpa [regPtr, hroff, u64Val] using hrel.spEq
          · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regGas (by decide)]; exact hgasG'
          · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regMemLen (by decide), hothRegG regMemLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memLenEq
          · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regMemCap (by decide), hothRegG regMemCap (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memCapEq
          · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regCodeLen (by decide), hothRegG regCodeLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.codeLenEq
          · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regCalldataLen (by decide), hothRegG regCalldataLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.calldataLenEq
          · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_G regReturndataLen (by decide), hothRegG regReturndataLen (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.returndataLenEq
          · intro i hi
            have hlen : newStack.val.length = sp := by simp [newStack, sp]; omega
            simp only [stackPtr, hsoff, Nat.zero_add]
            rw [load_eq_of_lookup' (hothIdF _ (Ne.symm hrel.regsStackDisj))]
            cases i with
            | zero =>
              have hidx : newStack.val.length - 1 - 0 = sp - 1 := by omega
              rw [hidx]; exact hloadTopS
            | succ k =>
              have hk1 : k + 1 < sp := by omega
              have hidx : newStack.val.length - 1 - (k + 1) = sp - 1 - (k + 1) := by omega
              have hluS_0 : stL.heap.lookup b.stackAddr.allocation = st.heap.lookup b.stackAddr.allocation := by
                rw [hunchL _ (by have := hpbG.1; omega), hothIdG _ (by omega) (Ne.symm hrel.regsStackDisj), hpres0P _ hstack_lt]
              rw [hidx, hothSlotS _ (by omega), load_eq_of_lookup' hluS_0]
              have hget : newStack.val[k + 1]'hi = e.stack.val[k + 1]'hk1 := by
                simp [newStack, List.getElem_drop, Nat.add_comm]
              rw [hget]; simpa [stackPtr, hsoff, sp] using hrel.stackEq (k + 1) hk1
          · intro i hi
            have hluM_F : stF.heap.lookup b.memAddr.allocation = st.heap.lookup b.memAddr.allocation := by
              rw [hothIdF _ (Ne.symm hrel.regsMemDisj), hothIdS _ (Ne.symm hrel.stackMemDisj),
                  hunchL b.memAddr.allocation (by have := hpbG.1; omega),
                  hothIdG _ (by omega) (Ne.symm hrel.regsMemDisj), hpres0P _ hmem_lt]
            unfold memBytePtr; rw [load_eq_of_lookup' hluM_F]; exact hrel.memEq i hi
        refine ⟨Memory.cleanupReusing st.nextId stF, ?_, ?_⟩
        · apply mc_bind (prim_store_eval (ref_local_eval h98 (ptr_val_valid _ _ _ _))
            (ref_local_eval h99 (u256_val_valid w)) hstS) unit_val_hasType
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h9]) (ptr_val_valid _ _ _ _)) hload1_S) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 108 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hepPcS) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 109 _) (ptr_val_valid _ _ _ _)) hloadPcS) (u64_val_hasType hpc_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hpc1_lt64) (u64_val_hasType hpc1_lt64)
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 111 _) (u64_val_valid hpc1_lt64)) hstF) unit_val_hasType
          exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
        · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
          exact ⟨_, by rw [hstep_cdl, ethlib_calldataloadStep_ge1 e hsp1', ite_eq_left hgas]; rfl, hrelAfter⟩
      by_cases hge : e.message.data.size ≤ off.toNat
      · -- off ≥ calldataLen => word = 0
        have hw0 : w = 0 := loadWord_ge_size_eq_zero e.message.data off.toNat 32 hge
        let e98 : MemoryAir.Env :=
          (((((((((((((((((env.set 76 (.scalar (.bool false))).set 75 (.scalar .unit)).set
            82 (.scalar (.bool true))).set 83 (.scalar (.bool false))).set 81 (.scalar .unit)).set
            87 (u64Val (sp - 1))).set 88 (u64Val (sp - 1))).set
            89 (.pointer stackPtrTy b.stackAddr)).set
            90 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩)).set
            91 (u256Val off)).set 92 (.pointer regsPtrTy b.regsAddr)).set
            93 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCalldataLen⟩)).set
            94 (u64Val e.message.data.size)).set
            95 (u64Val (sp - 1))).set 96 (u64Val (sp - 1))).set
            97 (.pointer stackPtrTy b.stackAddr)).set
            98 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩))
        let e99 : MemoryAir.Env :=
          ((e98.set 100 (u256Val (BitVec.ofNat 256 e.message.data.size))).set 101 (.scalar (.bool true))).set 99 (u256Val 0)
        obtain ⟨after, htail, hout⟩ := finish_from_stL stG e99 hvG (preservesHeapBounds_refl stG)
          (fun _ _ => rfl) (by simp [e99, e98, env_set_ne, he9]) (by simp [e99, e98, env_set_ne, env_set_self])
          (by rw [hw0]; simp [e99, env_set_self])
        refine ⟨0, after, ?_, hout⟩
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [sp, u64Val] using he15)) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 76 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_call (mapM_eval2
          (ref_local_eval (by simp [env_set_ne, he1]) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))) hstepsG (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 82 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 83 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hload2_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 89 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOffG) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 90 _) (ptr_val_valid _ _ _ _)) hloadOffG) (u256_val_hasType off)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hload1_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 92 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 6 < 2 ^ 64))) hepCdLenG) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 93 _) (ptr_val_valid _ _ _ _)) hloadCdLenG) (u64_val_hasType hcd_lt64)
        apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hload2_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 97 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOffG) (ptr_val_hasType _ _ _ _)
        apply mc_block
        apply mc_bind (prim_cast_u64_u256_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcd_lt64)) hcd_lt64)
          (u256_val_hasType (BitVec.ofNat 256 e.message.data.size))
        have hcd_toNat : (BitVec.ofNat 256 e.message.data.size).toNat = e.message.data.size := by
          rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt (by omega)
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u256Val])) (u256_scalar_valid (BitVec.ofNat 256 e.message.data.size)))
          (by simp only [Scalar.Comparison.eval, hcd_toNat, decide_eq_true_eq]; omega)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 101 _) (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (u256_val_valid 0)) (u256_val_hasType 0)
        exact htail
      · -- off < calldataLen => call_loadBeWord
        have hoff_lt : off.toNat < e.message.data.size := by omega
        have hoff_lt64 : off.toNat < 2 ^ 64 := by omega
        have hluCdG : stG.heap.lookup b.calldataAddr.allocation = st.heap.lookup b.calldataAddr.allocation := by
          rw [hothIdG b.calldataAddr.allocation (by omega) (Ne.symm hrel.regsReadonlyDisj.2.2.1), hpres0P _ hcd_lt]
        have hcdRegG : ByteArray.Region stG ⟨b.calldataAddr, e.message.data.size⟩ false :=
          byteRegion_of_lookup_eq hrel.calldataReg hluCdG
        have hcdEqG : ∀ i < e.message.data.size,
            Memory.load stG (.pointer (.pointer false false u8Ty) ⟨b.calldataAddr.allocation, b.calldataAddr.offset + i⟩) =
            .ok (u8Val (byteAt e.message.data i).toNat) := fun i hi => by
          rw [load_eq_of_lookup' hluCdG]; exact hrel.calldataEq i hi
        have hroomG : stG.nextAddress + 256 < Memory.addressLimit := by
          have hlim : Memory.addressLimit = 2 ^ 64 := rfl; omega
        obtain ⟨stL, hstepsL, hvL, hposL, hnaL, hpbL, hunchL⟩ :=
          call_loadBeWord stG b.calldataAddr e.message.data off.toNat 32 hvG hposG hroomG
            hcd_lt64 hoff_lt64 (by decide) hcdRegG hcdEqG
        let e98 : MemoryAir.Env :=
          (((((((((((((((((env.set 76 (.scalar (.bool false))).set 75 (.scalar .unit)).set
            82 (.scalar (.bool true))).set 83 (.scalar (.bool false))).set 81 (.scalar .unit)).set
            87 (u64Val (sp - 1))).set 88 (u64Val (sp - 1))).set
            89 (.pointer stackPtrTy b.stackAddr)).set
            90 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩)).set
            91 (u256Val off)).set 92 (.pointer regsPtrTy b.regsAddr)).set
            93 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCalldataLen⟩)).set
            94 (u64Val e.message.data.size)).set
            95 (u64Val (sp - 1))).set 96 (u64Val (sp - 1))).set
            97 (.pointer stackPtrTy b.stackAddr)).set
            98 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩))
        let e99 : MemoryAir.Env :=
          ((((e98.set 100 (u256Val (BitVec.ofNat 256 e.message.data.size))).set 101 (.scalar (.bool false))).set
            103 (u64Val off.toNat)).set 104 (u256Val w)).set 99 (u256Val w)
        obtain ⟨after, htail, hout⟩ := finish_from_stL stL e99 hvL hpbL hunchL
          (by simp [e99, e98, env_set_ne, he9]) (by simp [e99, e98, env_set_ne, env_set_self])
          (by simp [e99, env_set_self])
        refine ⟨0, after, ?_, hout⟩
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [sp, u64Val] using he15)) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 76 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_call (mapM_eval2
          (ref_local_eval (by simp [env_set_ne, he1]) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))) hstepsG (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 82 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 83 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hload2_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 89 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOffG) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 90 _) (ptr_val_valid _ _ _ _)) hloadOffG) (u256_val_hasType off)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hload1_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 92 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 6 < 2 ^ 64))) hepCdLenG) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 93 _) (ptr_val_valid _ _ _ _)) hloadCdLenG) (u64_val_hasType hcd_lt64)
        apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hload2_G) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 97 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOffG) (ptr_val_hasType _ _ _ _)
        apply mc_block
        apply mc_bind (prim_cast_u64_u256_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcd_lt64)) hcd_lt64)
          (u256_val_hasType (BitVec.ofNat 256 e.message.data.size))
        have hcd_toNat : (BitVec.ofNat 256 e.message.data.size).toNat = e.message.data.size := by
          rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt (by omega)
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u256Val])) (u256_scalar_valid (BitVec.ofNat 256 e.message.data.size)))
          (by simp only [Scalar.Comparison.eval, hcd_toNat, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 101 _) (bool_val_valid false))
        apply mc_bind (prim_cast_u256_u64_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64) (u64_val_hasType hoff_lt64)
        have hstepsL' : Steps Generated.functions
            (start Generated.functions FunctionId.fn_loadBeWord
              [.pointer roBytePtrTy b.calldataAddr, u64Val e.message.data.size, u64Val off.toNat, u64Val 32] stG .reuse)
            (.finished (.ok (u256Val w)) stL) := by
          simpa [roBytePtrTy, bytePtrTy, w] using hstepsL
        apply mc_call (mapM_eval4
          (ref_local_eval (by simp [env_set_ne, he5]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self]) (u64_val_valid hcd_lt64))
          (ref_local_eval (by simp [env_set_self]) (u64_val_valid hoff_lt64))
          (ref_const_eval (u64_val_valid (by omega : 32 < 2 ^ 64)))) hstepsL' (u256_val_hasType w)
        apply mc_jump_hit (ref_local_eval (env_set_self _ 104 _) (u256_val_valid w)) (u256_val_hasType w)
        exact htail
    · -- Out of gas
      have hokG : decide (3 ≤ e.gas) = false := decide_eq_false hgas
      rw [hokG] at hstepsG
      have hgas0G : Memory.load stG (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) =
          .ok (u64Val 0) := by simpa [hgas] using hgasG
      let after := Memory.cleanupReusing st.nextId stG
      have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        simp only [regPtr, regGas, hroff, Nat.zero_add]
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; exact hgas0G
      refine ⟨4, after, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          (by rw [hstep_cdl, ethlib_calldataloadStep_ge1 e hsp1', ite_eq_right hgas]; rfl)
          (by simp [EvmError.aborts]) hgas0⟩
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [sp, u64Val] using he15)) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 76 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_call (mapM_eval2
        (ref_local_eval (by simp [env_set_ne, he1]) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))) hstepsG (bool_val_hasType false)
      apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 82 _) (bool_val_valid false))) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 83 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))

/-! ## Subcase 3: `CALLDATACOPY` (55), `CODECOPY` (57), `RETURNDATACOPY` (62) -/

set_option maxHeartbeats 2400000 in
private theorem stepDataOps_copy_core (st stP : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (args : List Value) (env : MemoryAir.Env) (alloc1 alloc2 : Nat)
    (hrel : FrameRel st b e 3072)
    (hpc : e.pc < e.code.size)
    (hop : op = (byteAt e.code e.pc).toNat)
    (hcopyOp : op = 55 ∨ op = 57 ∨ op = 62)
    (hvP : stP.valid = true) (hposP : 0 < stP.nextAddress)
    (hnidP : stP.nextId = st.nextId + 2) (hnaP : stP.nextAddress ≤ st.nextAddress + 32)
    (halloc1 : alloc1 = st.nextId) (halloc2 : alloc2 = st.nextId + 1)
    (hpb0P : PreservesHeapBounds st stP) (hpres0P : CallerHeapUnchanged st stP)
    (hload1_P : Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr))
    (hload2_P : Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr))
    (he0 : env 0 = some (u8Val op))
    (he1 : env 1 = some (.pointer regsPtrTy b.regsAddr))
    (he3 : env 3 = some (.pointer memPtrTy b.memAddr))
    (he4 : env 4 = some (.pointer roBytePtrTy b.codeAddr))
    (he5 : env 5 = some (.pointer roBytePtrTy b.calldataAddr))
    (he6 : env 6 = some (.pointer roBytePtrTy b.returndataAddr))
    (he9 : env 9 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩))
    (he12 : env 12 = some (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩))
    (he15 : env 15 = some (u64Val e.stack.val.length)) :
    ∃ status after,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
          .block 116 (.scalar .unit) (
            .bind 117 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 15) (.constant (.int false 64 (3)))))) <|
            .branch (.local 117)
              (
                .bind 118 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (5))))]) <|
                (.ret (.local 118))
              )
              ((.jump 116 (.constant (.scalar .unit))))
          ) <|
          .bind 122 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (1)))))) <|
          .bind 123 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 122)))) <|
          .bind 124 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
          .bind 125 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 124) (.local 123))) <|
          .bind 126 (.scalar (.int false 256)) (.memory (.load (.local 125))) <|
          .bind 127 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (2)))))) <|
          .bind 128 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 127)))) <|
          .bind 129 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
          .bind 130 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 129) (.local 128))) <|
          .bind 131 (.scalar (.int false 256)) (.memory (.load (.local 130))) <|
          .bind 132 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (3)))))) <|
          .bind 133 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 132)))) <|
          .bind 134 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
          .bind 135 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 134) (.local 133))) <|
          .bind 136 (.scalar (.int false 256)) (.memory (.load (.local 135))) <|
          .block 137 (.scalar (.int false 64)) (
            .bind 138 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 136) (.constant (.int false 256 (0)))))) <|
            .branch (.local 138)
              ((.jump 137 (.constant (.scalar (.int false 64 (0))))))
              (
                .block 140 (.scalar (.int false 64)) (
                  .bind 141 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                  .bind 142 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 141) (.constant (.scalar (.int false 64 (4)))))) <|
                  .bind 143 (.scalar (.int false 64)) (.memory (.load (.local 142))) <|
                  .bind 144 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 143)))) <|
                  .bind 145 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 136) (.local 144)))) <|
                  .branch (.local 145)
                    ((.ret (.constant (.scalar (.int false 8 (11))))))
                    (
                      .bind 147 (.scalar (.int false 32)) (.memory (.scalar (.cast .unchecked (.int false 32) (.local 136)))) <|
                      .bind 149 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 147)))) <|
                      .bind 150 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 149) (.constant (.int false 64 (31)))))) <|
                      .bind 151 (.scalar (.int false 64)) (.memory (.scalar (.shiftRight (.local 150) (.constant (.int false 6 (5)))))) <|
                      (.jump 140 (.local 151))
                    )
                ) <|
                (.jump 137 (.local 140))
              )
          ) <|
          .bind 157 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .mul .unchecked (.constant (.int false 64 (3))) (.local 137)))) <|
          .bind 158 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.constant (.int false 64 (3))) (.local 157)))) <|
          .bind 159 (.scalar (.int false 8)) (.call FunctionId.fn_chargeGasAndGrowMem [(.local 1), (.local 3), (.local 158), (.local 126), (.local 136)]) <|
          .block 160 (.scalar .unit) (
            .bind 161 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 159) (.constant (.int false 8 (0)))))) <|
            .branch (.local 161)
              ((.ret (.local 159)))
              ((.jump 160 (.constant (.scalar .unit))))
          ) <|
          .bind 165 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
          .bind 166 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 165) (.constant (.scalar (.int false 64 (7)))))) <|
          .bind 167 (.scalar (.int false 64)) (.memory (.load (.local 166))) <|
          .block 168 (.scalar .unit) (
            .bind 169 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (62)))))) <|
            .branch (.local 169)
              (
                .block 170 (.scalar .unit) (
                  .bind 171 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 167)))) <|
                  .bind 172 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 131) (.local 171)))) <|
                  .block 173 (.scalar .bool) (
                    .branch (.local 172)
                      ((.jump 173 (.constant (.scalar (.bool true)))))
                      (
                        .bind 175 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 131)))) <|
                        .bind 176 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 167) (.local 175)))) <|
                        .bind 177 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 176)))) <|
                        .bind 178 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 136) (.local 177)))) <|
                        (.jump 173 (.local 178))
                      )
                  ) <|
                  .branch (.local 173)
                    (
                      .bind 181 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (9))))]) <|
                      (.ret (.local 181))
                    )
                    ((.jump 170 (.constant (.scalar .unit))))
                ) <|
                (.jump 168 (.constant (.scalar .unit)))
              )
              ((.jump 168 (.constant (.scalar .unit))))
          ) <|
          .block 188 (.scalar .unit) (
            .bind 189 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 136) (.constant (.int false 256 (0)))))) <|
            .branch (.local 189)
              (
                .block 190 (.pointer false true (.scalar (.int false 8))) (
                  .bind 191 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (55)))))) <|
                  .branch (.local 191)
                    ((.jump 190 (.local 5)))
                    (
                      .block 193 (.pointer false true (.scalar (.int false 8))) (
                        .bind 194 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (57)))))) <|
                        .branch (.local 194)
                          ((.jump 193 (.local 4)))
                          ((.jump 193 (.local 6)))
                      ) <|
                      (.jump 190 (.local 193))
                    )
                ) <|
                .block 200 (.scalar (.int false 64)) (
                  .bind 201 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (55)))))) <|
                  .branch (.local 201)
                    (
                      .bind 202 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                      .bind 203 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 202) (.constant (.scalar (.int false 64 (6)))))) <|
                      .bind 204 (.scalar (.int false 64)) (.memory (.load (.local 203))) <|
                      (.jump 200 (.local 204))
                    )
                    (
                      .block 206 (.scalar (.int false 64)) (
                        .bind 207 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (57)))))) <|
                        .branch (.local 207)
                          (
                            .bind 208 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                            .bind 209 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 208) (.constant (.scalar (.int false 64 (5)))))) <|
                            .bind 210 (.scalar (.int false 64)) (.memory (.load (.local 209))) <|
                            (.jump 206 (.local 210))
                          )
                          ((.jump 206 (.local 167)))
                      ) <|
                      (.jump 200 (.local 206))
                    )
                ) <|
                .bind 216 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 126)))) <|
                .bind 217 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 136)))) <|
                .bind 218 (.scalar .unit) (.call FunctionId.fn_copyFromBufZeroPadded [(.local 3), (.local 216), (.local 190), (.local 200), (.local 131), (.local 217)]) <|
                (.jump 188 (.constant (.scalar .unit)))
              )
              ((.jump 188 (.constant (.scalar .unit))))
          ) <|
          .bind 222 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
          .bind 223 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 222) (.constant (.scalar (.int false 64 (1)))))) <|
          .bind 224 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (3)))))) <|
          .bind 225 (.scalar .unit) (.memory (.store (.local 223) (.local 224))) <|
          .bind 226 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
          .bind 227 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 226) (.constant (.scalar (.int false 64 (0)))))) <|
          .bind 228 (.scalar (.int false 64)) (.memory (.load (.local 227))) <|
          .bind 229 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 228) (.constant (.int false 64 (1)))))) <|
          .bind 230 (.scalar .unit) (.memory (.store (.local 227) (.local 229))) <|
          (.ret (.constant (.scalar (.int false 8 (0)))))), env, stP, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt256 : op < 256 := by omega
  have hsp_le : e.stack.val.length ≤ 1024 := e.stack.property
  have hsp_lt64 : e.stack.val.length < 2 ^ 64 := by omega
  have hpc_lt64 : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc1_bound : e.pc + 1 < 2 ^ 32 := by have := hrel.codeBound; omega
  have hpc1_lt64 : e.pc + 1 < 2 ^ 64 := by omega
  have hgas_lt64 : e.gas < 2 ^ 64 := hrel.gasBound
  have hcap_lt64 : b.memCap < 2 ^ 64 := by have := hrel.memCapLimit; omega
  have hrd_lt64 : e.returnData.size < 2 ^ 64 := by have := hrel.returndataBound; omega
  have hcd_lt64 : e.message.data.size < 2 ^ 64 := by have := hrel.calldataBound; omega
  have hcode_lt64 : e.code.size < 2 ^ 64 := by have := hrel.codeBound; omega
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := by
    simpa using byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hcode_lt : b.codeAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.codeReg
  have hcd_lt : b.calldataAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.calldataReg
  have hrd_lt : b.returndataAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.returndataReg
  have hroff := hrel.regsReg.1
  have hsoff := hrel.stackReg.1
  have hhead : st.nextAddress + 3072 < Memory.addressLimit := hrel.addrHeadroom
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpres0P _ hregs_lt)
  have hstackP : StackRegion stP b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpres0P _ hstack_lt)
  have hmemP : ByteArray.Region stP ⟨b.memAddr, b.memCap⟩ true := byteRegion_of_lookup_eq hrel.memReg (hpres0P _ hmem_lt)
  have hstep_copy : EthLib.Execution.Evm.step .fusaka e =
      .next <$> (if op = 55 then copyToMemory 3 e.message.data e
                 else if op = 57 then copyToMemory 3 e.code e
                 else returndatacopyStep e) := by
    rcases hcopyOp with rfl | rfl | rfl
    · have hbyte : byteAt e.code e.pc = 0x37 := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
      have hb : GasCosts.OPCODE_CALLDATACOPY_BASE = 3 := rfl
      simpa [hb] using ethlib_step_of_memoryData (op := .calldatacopy) hpc (by rw [hbyte]; decide) rfl rfl rfl
    · have hbyte : byteAt e.code e.pc = 0x39 := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
      have hb : GasCosts.OPCODE_CODECOPY_BASE = 3 := rfl
      simpa [hb] using ethlib_step_of_memoryData (op := .codecopy) hpc (by rw [hbyte]; decide) rfl rfl rfl
    · have hbyte : byteAt e.code e.pc = 0x3e := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
      simpa using ethlib_step_of_memoryData (op := .returndatacopy) hpc (by rw [hbyte]; decide) rfl rfl rfl
  let sp := e.stack.val.length
  by_cases hsp3 : sp < 3
  · -- Stack underflow (status 5)
    obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
      call_haltError stP b.regsAddr 5 hvP hposP (by omega) hregsP (by decide)
    let after := Memory.cleanupReusing st.nextId stH
    have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      simp only [regPtr, regGas, hroff, Nat.zero_add]
      rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
      rw [hstep_copy]
      rcases hcopyOp with rfl | rfl | rfl
      · simp only [↓reduceIte, ethlib_copyToMemory_lt3 3 e.message.data e hsp3]; rfl
      · simp only [show ¬(57 = 55) by decide, ↓reduceIte, ethlib_copyToMemory_lt3 3 e.code e hsp3]; rfl
      · simp only [show ¬(62 = 55) by decide, show ¬(62 = 57) by decide, ↓reduceIte, ethlib_returndatacopyStep_lt3 e hsp3]; rfl
    refine ⟨5, after, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by simp [EvmError.aborts]) hgas0⟩
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [sp, u64Val] using he15)) (u64_scalar_valid hsp_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 117 _) (bool_val_valid true))
    apply mc_call (mapM_eval2
      (ref_local_eval (by simp [env_set_ne, he1]) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u8_val_valid (by decide : 5 < 256)))) hstepsH (u8_val_hasType (by decide))
    exact mc_ret_top (ref_local_eval (env_set_self _ 118 _) (u8_val_valid (by decide : 5 < 256))) (u8_val_hasType (by decide))
  · -- sp ≥ 3
    have hsp3' : 3 ≤ sp := by omega
    let dst : U256 := e.stack.val[0]'(by omega)
    let src : U256 := e.stack.val[1]'(by omega)
    let sz : U256 := e.stack.val[2]'(by omega)
    have hsp1_lt64 : sp - 1 < 2 ^ 64 := by omega
    have hsp2_lt64 : sp - 2 < 2 ^ 64 := by omega
    have hsp3_lt64 : sp - 3 < 2 ^ 64 := by omega
    have hepS1 : Memory.elementPointer stP (.pointer stackPtrTy b.stackAddr) (sp - 1) =
        .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) :=
      stack_elementPointer hvP hstackP (by omega)
    have hloadDst : Memory.load stP (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) =
        .ok (u256Val dst) := by
      rw [load_eq_of_lookup' (hpres0P _ hstack_lt)]
      simpa [stackPtr, hsoff, dst, sp, Nat.sub_zero] using hrel.stackEq 0 (by omega)
    have hepS2 : Memory.elementPointer stP (.pointer stackPtrTy b.stackAddr) (sp - 2) =
        .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) :=
      stack_elementPointer hvP hstackP (by omega)
    have hloadSrc : Memory.load stP (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) =
        .ok (u256Val src) := by
      rw [load_eq_of_lookup' (hpres0P _ hstack_lt)]
      simpa [stackPtr, hsoff, src, sp, show sp - 1 - 1 = sp - 2 by omega] using hrel.stackEq 1 (by omega)
    have hepS3 : Memory.elementPointer stP (.pointer stackPtrTy b.stackAddr) (sp - 3) =
        .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 3)⟩) :=
      stack_elementPointer hvP hstackP (by omega)
    have hloadSz : Memory.load stP (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 3)⟩) =
        .ok (u256Val sz) := by
      rw [load_eq_of_lookup' (hpres0P _ hstack_lt)]
      simpa [stackPtr, hsoff, sz, sp, show sp - 1 - 2 = sp - 3 by omega] using hrel.stackEq 2 (by omega)
    have hepCapP : Memory.elementPointer stP (.pointer regsPtrTy b.regsAddr) 4 =
        .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemCap⟩) :=
      regs_elementPointer hvP hregsP (by decide)
    have hloadCapP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemCap⟩) =
        .ok (u64Val b.memCap) := by
      rw [load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memCapEq
    have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
      rw [load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.gasEq
    have hmemLenP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemLen⟩) = .ok (u64Val e.memory.size) := by
      rw [load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memLenEq
    let e136 : MemoryAir.Env := env
      |>.set 117 (.scalar (.bool false)) |>.set 116 (.scalar .unit)
      |>.set 122 (u64Val (sp - 1)) |>.set 123 (u64Val (sp - 1))
      |>.set 124 (.pointer stackPtrTy b.stackAddr)
      |>.set 125 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩)
      |>.set 126 (u256Val dst)
      |>.set 127 (u64Val (sp - 2)) |>.set 128 (u64Val (sp - 2))
      |>.set 129 (.pointer stackPtrTy b.stackAddr)
      |>.set 130 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩)
      |>.set 131 (u256Val src)
      |>.set 132 (u64Val (sp - 3)) |>.set 133 (u64Val (sp - 3))
      |>.set 134 (.pointer stackPtrTy b.stackAddr)
      |>.set 135 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 3)⟩)
      |>.set 136 (u256Val sz)
    have run_to_136 : ∀ {last : Execution} {tail},
        Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨tail, e136, stP, []⟩⟩, [], .reuse⟩) last →
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
            .block 116 (.scalar .unit) (
              .bind 117 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 15) (.constant (.int false 64 (3)))))) <|
              .branch (.local 117)
                (.bind 118 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (5))))]) <| (.ret (.local 118)))
                (.jump 116 (.constant (.scalar .unit)))) <|
            .bind 122 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (1)))))) <|
            .bind 123 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 122)))) <|
            .bind 124 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
            .bind 125 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 124) (.local 123))) <|
            .bind 126 (.scalar (.int false 256)) (.memory (.load (.local 125))) <|
            .bind 127 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (2)))))) <|
            .bind 128 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 127)))) <|
            .bind 129 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
            .bind 130 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 129) (.local 128))) <|
            .bind 131 (.scalar (.int false 256)) (.memory (.load (.local 130))) <|
            .bind 132 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (3)))))) <|
            .bind 133 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 132)))) <|
            .bind 134 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
            .bind 135 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 134) (.local 133))) <|
            .bind 136 (.scalar (.int false 256)) (.memory (.load (.local 135))) tail), env, stP, []⟩⟩, [], .reuse⟩) last := by
      intro last tail htail
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [sp, u64Val] using he15)) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 117 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
      apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64) (u64_val_hasType hsp1_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hload2_P) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 124 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepS1) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 125 _) (ptr_val_valid _ _ _ _)) hloadDst) (u256_val_hasType dst)
      apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
      apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp2_lt64)) hsp2_lt64) (u64_val_hasType hsp2_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hload2_P) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 129 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp2_lt64)) hepS2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 130 _) (ptr_val_valid _ _ _ _)) hloadSrc) (u256_val_hasType src)
      apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64))) (by omega) hsp3_lt64) (u64_val_hasType hsp3_lt64)
      apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp3_lt64)) hsp3_lt64) (u64_val_hasType hsp3_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hload2_P) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 134 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp3_lt64)) hepS3) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 135 _) (ptr_val_valid _ _ _ _)) hloadSz) (u256_val_hasType sz)
      exact htail
    -- Check if sz > memCap (when sz ≠ 0): returns 11 immediately!
    by_cases hszCap : sz ≠ 0 ∧ b.memCap < sz.toNat
    · have hbP : HeapBoundedBy stP.heap st.nextId st.nextAddress :=
        hpb0P.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
      let after := Memory.cleanupReusing st.nextId stP
      have hunch : CallerHeapUnchanged st after := fun id hid => by
        rw [cleanupReusing_lookup_lt stP st.nextId id hid, hpres0P id hid]
      refine ⟨11, after, ?_,
        stepOutcomeRel_memCap
          (memNeedsGrowth_datacopy hpc (by rw [← hop]; exact hcopyOp) hrel.memAligned hrel.memLeCap hsp3'
            hszCap.1 (by change b.memCap < dst.toNat + sz.toNat; omega))
          (frameRel_of_unchanged hrel (cleanupReusing_valid stP st.nextId hvP)
            (cleanupReusing_nextAddress_pos st.nextId stP) (cleanupReusing_nextAddress_le hbP) hunch) hunch⟩
      apply run_to_136
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e136, env_set_self, u256Val])) (u256_scalar_valid sz))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; intro heq; exact hszCap.1 (BitVec.eq_of_toNat_eq (by exact_mod_cast heq))))
        (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 138 _) (bool_val_valid false))
      apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [e136, env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hload1_P) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 141 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by omega : 4 < 2 ^ 64))) hepCapP) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 142 _) (ptr_val_valid _ _ _ _)) hloadCapP) (u64_val_hasType hcap_lt64)
      apply mc_bind (prim_cast_u64_u256_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hcap_lt64)) hcap_lt64)
        (u256_val_hasType (BitVec.ofNat 256 b.memCap))
      have hcap_toNat : (BitVec.ofNat 256 b.memCap).toNat = b.memCap := by
        rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt (by omega)
      apply mc_bind (prim_cmp_u_eval (op := .gt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e136, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u256Val])) (u256_scalar_valid (BitVec.ofNat 256 b.memCap)))
        (by simp only [Scalar.Comparison.eval, hcap_toNat, decide_eq_true_eq]; exact_mod_cast hszCap.2))
        (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 145 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 11 < 256))) (u8_val_hasType (by decide))
    · -- sz ≤ memCap (either sz = 0 or sz.toNat ≤ memCap)
      have hsz_le_cap : sz.toNat ≤ b.memCap := by
        by_cases h0 : sz = 0
        · rw [h0]; simp
        · by_cases hle : sz.toNat ≤ b.memCap
          · exact hle
          · exact absurd ⟨h0, by omega⟩ hszCap
      have hsz_lt32 : sz.toNat < 2 ^ 32 := by have := hrel.memCapLimit; omega
      have hsz_lt64 : sz.toNat < 2 ^ 64 := by omega
      let words := wordCount sz.toNat
      have hwords_eq : words = (sz.toNat + 31) / 32 := by
        dsimp only [words]; unfold wordCount ceil32 WORD_BYTES; split <;> omega
      have hwords_lt64 : words < 2 ^ 64 := by rw [hwords_eq]; omega
      have h3w_lt64 : 3 * words < 2 ^ 64 := by rw [hwords_eq]; omega
      have hbase_lt64 : 3 + 3 * words < 2 ^ 64 := by rw [hwords_eq]; omega
      -- Helper: run block 137 from e136 -> some e137 with `e137 137 = some (u64Val words)` and all prior bindings preserved
      have run_from_137 :
          (∀ (e137 : MemoryAir.Env),
            e137 0 = some (u8Val op) → e137 1 = some (.pointer regsPtrTy b.regsAddr) →
            e137 3 = some (.pointer memPtrTy b.memAddr) → e137 4 = some (.pointer roBytePtrTy b.codeAddr) →
            e137 5 = some (.pointer roBytePtrTy b.calldataAddr) → e137 6 = some (.pointer roBytePtrTy b.returndataAddr) →
            e137 9 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) →
            e137 15 = some (u64Val sp) →
            e137 126 = some (u256Val dst) → e137 131 = some (u256Val src) →
            e137 136 = some (u256Val sz) → e137 137 = some (u64Val words) →
            ∃ status after,
              Steps Generated.functions
                (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
                  .bind 157 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .mul .unchecked (.constant (.int false 64 (3))) (.local 137)))) <|
                  .bind 158 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.constant (.int false 64 (3))) (.local 157)))) <|
                  .bind 159 (.scalar (.int false 8)) (.call FunctionId.fn_chargeGasAndGrowMem [(.local 1), (.local 3), (.local 158), (.local 126), (.local 136)]) <|
                  .block 160 (.scalar .unit) (
                    .bind 161 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 159) (.constant (.int false 8 (0)))))) <|
                    .branch (.local 161) ((.ret (.local 159))) ((.jump 160 (.constant (.scalar .unit))))) <|
                  .bind 165 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                  .bind 166 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 165) (.constant (.scalar (.int false 64 (7)))))) <|
                  .bind 167 (.scalar (.int false 64)) (.memory (.load (.local 166))) <|
                  .block 168 (.scalar .unit) (
                    .bind 169 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (62)))))) <|
                    .branch (.local 169)
                      (.block 170 (.scalar .unit) (
                        .bind 171 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 167)))) <|
                        .bind 172 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 131) (.local 171)))) <|
                        .block 173 (.scalar .bool) (
                          .branch (.local 172) ((.jump 173 (.constant (.scalar (.bool true)))))
                            (.bind 175 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 131)))) <|
                             .bind 176 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 167) (.local 175)))) <|
                             .bind 177 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 176)))) <|
                             .bind 178 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 136) (.local 177)))) <|
                             (.jump 173 (.local 178)))) <|
                        .branch (.local 173)
                          (.bind 181 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (9))))]) <| (.ret (.local 181)))
                          ((.jump 170 (.constant (.scalar .unit))))) <|
                       (.jump 168 (.constant (.scalar .unit))))
                      ((.jump 168 (.constant (.scalar .unit))))) <|
                  .block 188 (.scalar .unit) (
                    .bind 189 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 136) (.constant (.int false 256 (0)))))) <|
                    .branch (.local 189)
                      (.block 190 (.pointer false true (.scalar (.int false 8))) (
                        .bind 191 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (55)))))) <|
                        .branch (.local 191) ((.jump 190 (.local 5)))
                          (.block 193 (.pointer false true (.scalar (.int false 8))) (
                            .bind 194 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (57)))))) <|
                            .branch (.local 194) ((.jump 193 (.local 4))) ((.jump 193 (.local 6)))) <|
                           (.jump 190 (.local 193)))) <|
                       .block 200 (.scalar (.int false 64)) (
                        .bind 201 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (55)))))) <|
                        .branch (.local 201)
                          (.bind 202 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                           .bind 203 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 202) (.constant (.scalar (.int false 64 (6)))))) <|
                           .bind 204 (.scalar (.int false 64)) (.memory (.load (.local 203))) <| (.jump 200 (.local 204)))
                          (.block 206 (.scalar (.int false 64)) (
                            .bind 207 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (57)))))) <|
                            .branch (.local 207)
                              (.bind 208 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                               .bind 209 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 208) (.constant (.scalar (.int false 64 (5)))))) <|
                               .bind 210 (.scalar (.int false 64)) (.memory (.load (.local 209))) <| (.jump 206 (.local 210)))
                              ((.jump 206 (.local 167)))) <|
                           (.jump 200 (.local 206)))) <|
                       .bind 216 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 126)))) <|
                       .bind 217 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 136)))) <|
                       .bind 218 (.scalar .unit) (.call FunctionId.fn_copyFromBufZeroPadded [(.local 3), (.local 216), (.local 190), (.local 200), (.local 131), (.local 217)]) <|
                       (.jump 188 (.constant (.scalar .unit))))
                      ((.jump 188 (.constant (.scalar .unit))))) <|
                  .bind 222 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                  .bind 223 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 222) (.constant (.scalar (.int false 64 (1)))))) <|
                  .bind 224 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (3)))))) <|
                  .bind 225 (.scalar .unit) (.memory (.store (.local 223) (.local 224))) <|
                  .bind 226 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                  .bind 227 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 226) (.constant (.scalar (.int false 64 (0)))))) <|
                  .bind 228 (.scalar (.int false 64)) (.memory (.load (.local 227))) <|
                  .bind 229 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 228) (.constant (.int false 64 (1)))))) <|
                  .bind 230 (.scalar .unit) (.memory (.store (.local 227) (.local 229))) <|
                  (.ret (.constant (.scalar (.int false 8 (0)))))), e137, stP, []⟩⟩, [], .reuse⟩)
                (.finished (.ok (u8Val status)) after) ∧
              StepOutcomeRel st after b status e 3072) →
          ∃ status after,
            Steps Generated.functions
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
                .block 137 (.scalar (.int false 64)) (
                  .bind 138 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 136) (.constant (.int false 256 (0)))))) <|
                  .branch (.local 138)
                    ((.jump 137 (.constant (.scalar (.int false 64 (0))))))
                    (.block 140 (.scalar (.int false 64)) (
                      .bind 141 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                      .bind 142 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 141) (.constant (.scalar (.int false 64 (4)))))) <|
                      .bind 143 (.scalar (.int false 64)) (.memory (.load (.local 142))) <|
                      .bind 144 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 143)))) <|
                      .bind 145 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 136) (.local 144)))) <|
                      .branch (.local 145)
                        ((.ret (.constant (.scalar (.int false 8 (11))))))
                        (.bind 147 (.scalar (.int false 32)) (.memory (.scalar (.cast .unchecked (.int false 32) (.local 136)))) <|
                         .bind 149 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 147)))) <|
                         .bind 150 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 149) (.constant (.int false 64 (31)))))) <|
                         .bind 151 (.scalar (.int false 64)) (.memory (.scalar (.shiftRight (.local 150) (.constant (.int false 6 (5)))))) <|
                         (.jump 140 (.local 151)))) <|
                     (.jump 137 (.local 140)))) <|
                .bind 157 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .mul .unchecked (.constant (.int false 64 (3))) (.local 137)))) <|
                .bind 158 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.constant (.int false 64 (3))) (.local 157)))) <|
                .bind 159 (.scalar (.int false 8)) (.call FunctionId.fn_chargeGasAndGrowMem [(.local 1), (.local 3), (.local 158), (.local 126), (.local 136)]) <|
                .block 160 (.scalar .unit) (
                  .bind 161 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 159) (.constant (.int false 8 (0)))))) <|
                  .branch (.local 161) ((.ret (.local 159))) ((.jump 160 (.constant (.scalar .unit))))) <|
                .bind 165 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                .bind 166 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 165) (.constant (.scalar (.int false 64 (7)))))) <|
                .bind 167 (.scalar (.int false 64)) (.memory (.load (.local 166))) <|
                .block 168 (.scalar .unit) (
                  .bind 169 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (62)))))) <|
                  .branch (.local 169)
                    (.block 170 (.scalar .unit) (
                      .bind 171 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 167)))) <|
                      .bind 172 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 131) (.local 171)))) <|
                      .block 173 (.scalar .bool) (
                        .branch (.local 172) ((.jump 173 (.constant (.scalar (.bool true)))))
                          (.bind 175 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 131)))) <|
                           .bind 176 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 167) (.local 175)))) <|
                           .bind 177 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 176)))) <|
                           .bind 178 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 136) (.local 177)))) <|
                           (.jump 173 (.local 178)))) <|
                      .branch (.local 173)
                        (.bind 181 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (9))))]) <| (.ret (.local 181)))
                        ((.jump 170 (.constant (.scalar .unit))))) <|
                     (.jump 168 (.constant (.scalar .unit))))
                    ((.jump 168 (.constant (.scalar .unit))))) <|
                .block 188 (.scalar .unit) (
                  .bind 189 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 136) (.constant (.int false 256 (0)))))) <|
                  .branch (.local 189)
                    (.block 190 (.pointer false true (.scalar (.int false 8))) (
                      .bind 191 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (55)))))) <|
                      .branch (.local 191) ((.jump 190 (.local 5)))
                        (.block 193 (.pointer false true (.scalar (.int false 8))) (
                          .bind 194 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (57)))))) <|
                          .branch (.local 194) ((.jump 193 (.local 4))) ((.jump 193 (.local 6)))) <|
                         (.jump 190 (.local 193)))) <|
                     .block 200 (.scalar (.int false 64)) (
                      .bind 201 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (55)))))) <|
                      .branch (.local 201)
                        (.bind 202 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                         .bind 203 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 202) (.constant (.scalar (.int false 64 (6)))))) <|
                         .bind 204 (.scalar (.int false 64)) (.memory (.load (.local 203))) <| (.jump 200 (.local 204)))
                        (.block 206 (.scalar (.int false 64)) (
                          .bind 207 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (57)))))) <|
                          .branch (.local 207)
                            (.bind 208 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                             .bind 209 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 208) (.constant (.scalar (.int false 64 (5)))))) <|
                             .bind 210 (.scalar (.int false 64)) (.memory (.load (.local 209))) <| (.jump 206 (.local 210)))
                            ((.jump 206 (.local 167)))) <|
                         (.jump 200 (.local 206)))) <|
                     .bind 216 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 126)))) <|
                     .bind 217 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 136)))) <|
                     .bind 218 (.scalar .unit) (.call FunctionId.fn_copyFromBufZeroPadded [(.local 3), (.local 216), (.local 190), (.local 200), (.local 131), (.local 217)]) <|
                     (.jump 188 (.constant (.scalar .unit))))
                    ((.jump 188 (.constant (.scalar .unit))))) <|
                .bind 222 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                .bind 223 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 222) (.constant (.scalar (.int false 64 (1)))))) <|
                .bind 224 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (3)))))) <|
                .bind 225 (.scalar .unit) (.memory (.store (.local 223) (.local 224))) <|
                .bind 226 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                .bind 227 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 226) (.constant (.scalar (.int false 64 (0)))))) <|
                .bind 228 (.scalar (.int false 64)) (.memory (.load (.local 227))) <|
                .bind 229 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 228) (.constant (.int false 64 (1)))))) <|
                .bind 230 (.scalar .unit) (.memory (.store (.local 227) (.local 229))) <|
                (.ret (.constant (.scalar (.int false 8 (0)))))), e136, stP, []⟩⟩, [], .reuse⟩)
              (.finished (.ok (u8Val status)) after) ∧
            StepOutcomeRel st after b status e 3072 := by
        intro hcont
        by_cases hsz0 : sz = 0
        · have hw0 : words = 0 := by dsimp only [words]; rw [hsz0]; rfl
          let e137 := (e136.set 138 (.scalar (.bool true))).set 137 (u64Val 0)
          obtain ⟨stat, aft, hst, hout⟩ := hcont e137
            (by simp [e137, e136, env_set_ne, he0]) (by simp [e137, e136, env_set_ne, he1])
            (by simp [e137, e136, env_set_ne, he3]) (by simp [e137, e136, env_set_ne, he4])
            (by simp [e137, e136, env_set_ne, he5]) (by simp [e137, e136, env_set_ne, he6])
            (by simp [e137, e136, env_set_ne, he9]) (by simp [e137, e136, env_set_ne, he15, sp])
            (by simp [e137, e136, env_set_ne, env_set_self]) (by simp [e137, e136, env_set_ne, env_set_self])
            (by simp [e137, e136, env_set_ne, env_set_self]) (by rw [hw0]; simp [e137, env_set_self])
          refine ⟨stat, aft, ?_, hout⟩
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e136, env_set_self, u256Val])) (u256_scalar_valid sz))
            (scalar_ref_const_eval (u256_scalar_valid 0)) (by rw [hsz0]; rfl)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 138 _) (bool_val_valid true))
          apply mc_jump_hit (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) (u64_val_hasType (by omega))
          exact hst
        · have hsz31_lt64 : sz.toNat + 31 < 2 ^ 64 := by omega
          have hcap_toNat : (BitVec.ofNat 256 b.memCap).toNat = b.memCap := by
            rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt (by omega)
          let e137 :=
            ((((((((((e136.set 138 (.scalar (.bool false))).set
              141 (.pointer regsPtrTy b.regsAddr)).set
              142 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemCap⟩)).set
              143 (u64Val b.memCap)).set
              144 (u256Val (BitVec.ofNat 256 b.memCap))).set
              145 (.scalar (.bool false))).set
              147 (u32Val sz.toNat)).set 149 (u64Val sz.toNat)).set
              150 (u64Val (sz.toNat + 31))).set 151 (u64Val words)).set 140 (u64Val words) |>.set 137 (u64Val words)
          obtain ⟨stat, aft, hst, hout⟩ := hcont e137
            (by simp [e137, e136, env_set_ne, he0]) (by simp [e137, e136, env_set_ne, he1])
            (by simp [e137, e136, env_set_ne, he3]) (by simp [e137, e136, env_set_ne, he4])
            (by simp [e137, e136, env_set_ne, he5]) (by simp [e137, e136, env_set_ne, he6])
            (by simp [e137, e136, env_set_ne, he9]) (by simp [e137, e136, env_set_ne, he15, sp])
            (by simp [e137, e136, env_set_ne, env_set_self]) (by simp [e137, e136, env_set_ne, env_set_self])
            (by simp [e137, e136, env_set_ne, env_set_self]) (by simp [e137, env_set_self])
          refine ⟨stat, aft, ?_, hout⟩
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e136, env_set_self, u256Val])) (u256_scalar_valid sz))
            (scalar_ref_const_eval (u256_scalar_valid 0))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; intro heq; exact hsz0 (BitVec.eq_of_toNat_eq (by exact_mod_cast heq))))
            (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 138 _) (bool_val_valid false))
          apply mc_block
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [e136, env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hload1_P) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 141 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 4 < 2 ^ 64))) hepCapP) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 142 _) (ptr_val_valid _ _ _ _)) hloadCapP) (u64_val_hasType hcap_lt64)
          apply mc_bind (prim_cast_u64_u256_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hcap_lt64)) hcap_lt64)
            (u256_val_hasType (BitVec.ofNat 256 b.memCap))
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e136, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u256Val])) (u256_scalar_valid (BitVec.ofNat 256 b.memCap)))
            (by simp only [Scalar.Comparison.eval, hcap_toNat, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 145 _) (bool_val_valid false))
          apply mc_bind (prim_cast_u256_u32_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e136, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz)) hsz_lt32) (u32_val_hasType hsz_lt32)
          apply mc_bind (prim_cast_u32_u64_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u32Val])) (u32_scalar_valid hsz_lt32)) hsz_lt32) (u64_val_hasType hsz_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hsz_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 31 < 2 ^ 64))) hsz31_lt64) (u64_val_hasType hsz31_lt64)
          apply mc_bind (prim_shr_nat_eval (c := words)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hsz31_lt64))
            (scalar_ref_const_eval (scalar_valid_of_nat (w := 6) (by decide : 5 < 2 ^ 6)))
            (by decide : 64 ≠ 0) (by decide : 6 = Scalar.shiftCountWidth 64) (by decide : 5 < 64) hsz31_lt64 (by rw [hwords_eq])) (u64_val_hasType hwords_lt64)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 151 _) (u64_val_valid hwords_lt64)) (u64_val_hasType hwords_lt64)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 140 _) (u64_val_valid hwords_lt64)) (u64_val_hasType hwords_lt64)
          exact hst
      -- Now chain `run_to_136` + `run_from_137` and prove the continuation after bind 137!
      obtain ⟨stat, aft, h137, hout⟩ := run_from_137 (by
        intro e137 h0 h1 h3 h4 h5 h6 h9 h15 h126 h131 h136 h137_val
        let baseCost := 3 + 3 * words
        let growth := extendMemory e.memory.size [(dst, sz)]
        let newLen := e.memory.size + growth.expandBy
        let totalCost := baseCost + growth.cost
        have hcg := call_chargeGasAndGrowMem stP b.regsAddr b.memAddr baseCost e.memory.size b.memCap e.gas dst sz
          hvP hposP (by omega) hregsP hmemP hrel.regsMemDisj (by omega) (by omega)
          hmemLenP hloadCapP hgasP hrel.memAligned hrel.memLeCap hrel.memCapAligned hrel.memCapLimit hgas_lt64 hbase_lt64
        dsimp only at hcg
        by_cases hcap : sz ≠ 0 ∧ b.memCap < dst.toNat + sz.toNat
        · rw [ite_eq_left hcap] at hcg
          obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hunchC⟩ := hcg
          have hpb0C : PreservesHeapBounds st stC := preservesHeapBounds_trans hpb0P hpbC
          have hbC : HeapBoundedBy stC.heap st.nextId st.nextAddress :=
            hpb0C.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
          have hunch0C : CallerHeapUnchanged st (Memory.cleanupReusing st.nextId stC) := fun id hid => by
            rw [cleanupReusing_lookup_lt stC st.nextId id hid, hunchC id (by omega), hpres0P id hid]
          refine ⟨11, Memory.cleanupReusing st.nextId stC, ?_,
            stepOutcomeRel_memCap
              (memNeedsGrowth_datacopy hpc (by rw [← hop]; exact hcopyOp) hrel.memAligned hrel.memLeCap hsp3'
                hcap.1 hcap.2)
              (frameRel_of_unchanged hrel (cleanupReusing_valid stC st.nextId hvC)
                (cleanupReusing_nextAddress_pos st.nextId stC) (cleanupReusing_nextAddress_le hbC) hunch0C) hunch0C⟩
          apply mc_bind (prim_mul_nat_eval (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [h137_val, u64Val])) (u64_scalar_valid hwords_lt64)) h3w_lt64) (u64_val_hasType h3w_lt64)
          apply mc_bind (prim_add_nat_eval (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid h3w_lt64)) hbase_lt64) (u64_val_hasType hbase_lt64)
          apply mc_call (mapM_eval5 (ref_local_eval (by simp [env_set_ne, h1]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, h3]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_self, u64Val, baseCost]) (u64_val_valid hbase_lt64))
            (ref_local_eval (by simp [env_set_ne, h126]) (u256_val_valid dst))
            (ref_local_eval (by simp [env_set_ne, h136]) (u256_val_valid sz))) hstepsC (u8_val_hasType (by decide))
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .ne)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 11 < 256)))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 161 _) (bool_val_valid true))
          exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 11 < 256))) (u8_val_hasType (by decide))
        · rw [ite_eq_right hcap] at hcg
          by_cases hoog : e.gas < totalCost
          · rw [ite_eq_left hoog] at hcg
            obtain ⟨stC, hstepsC, hvC, hregsC, hgas0C, _, _⟩ := hcg
            let after := Memory.cleanupReusing st.nextId stC
            have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
              simp only [regPtr, regGas, hroff, Nat.zero_add]
              rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stC st.nextId _ hregs_lt)]; exact hgas0C
            have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
              rw [hstep_copy]
              rcases hcopyOp with rfl | rfl | rfl
              · simp only [↓reduceIte, ethlib_copyToMemory_ge3 3 e.message.data e hsp3']
                rw [ite_eq_right (by omega : ¬ totalCost ≤ e.gas)]; rfl
              · simp only [show ¬(57 = 55) by decide, ↓reduceIte, ethlib_copyToMemory_ge3 3 e.code e hsp3']
                rw [ite_eq_right (by omega : ¬ totalCost ≤ e.gas)]; rfl
              · simp only [show ¬(62 = 55) by decide, show ¬(62 = 57) by decide, ↓reduceIte, ethlib_returndatacopyStep_ge3 e hsp3']
                rw [ite_eq_right (by omega : ¬ totalCost ≤ e.gas)]; rfl
            refine ⟨4, after, ?_,
              stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
                hstep_err (by simp [EvmError.aborts]) hgas0⟩
            apply mc_bind (prim_mul_nat_eval (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [h137_val, u64Val])) (u64_scalar_valid hwords_lt64)) h3w_lt64) (u64_val_hasType h3w_lt64)
            apply mc_bind (prim_add_nat_eval (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid h3w_lt64)) hbase_lt64) (u64_val_hasType hbase_lt64)
            apply mc_call (mapM_eval5 (ref_local_eval (by simp [env_set_ne, h1]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, h3]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_self, u64Val, baseCost]) (u64_val_valid hbase_lt64))
              (ref_local_eval (by simp [env_set_ne, h126]) (u256_val_valid dst))
              (ref_local_eval (by simp [env_set_ne, h136]) (u256_val_valid sz))) hstepsC (u8_val_hasType (by decide))
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .ne)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 4 < 256)))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 161 _) (bool_val_valid true))
            exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))
          · -- Gas & memCap OK!
            rw [ite_eq_right hoog] at hcg
            obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hregsC, hmemC,
              hgasC, hmemLenC, hothRegC, hzeroC, holdC, _, hothIdC⟩ := hcg
            have hfitDst : sz ≠ 0 → dst.toNat + sz.toNat ≤ b.memCap := fun hnz => by
              by_cases hle : dst.toNat + sz.toNat ≤ b.memCap
              · exact hle
              · exact absurd ⟨hnz, by omega⟩ hcap
            have hnewLeCap : newLen ≤ b.memCap :=
              extendMemory_single_le_cap e.memory.size b.memCap dst sz hrel.memAligned hrel.memLeCap hrel.memCapAligned hfitDst
            have hnewAlign : newLen % 32 = 0 :=
              extendMemory_single_aligned e.memory.size dst sz hrel.memAligned
            let extMem := memoryExtend e.memory growth.expandBy
            have hext_sz : extMem.size = newLen := memoryExtend_size e.memory growth.expandBy
            have hmemEqC : ∀ i, i < extMem.size →
                Memory.load stC (memBytePtr b i) = .ok (u8Val (byteAt extMem i).toNat) := by
              intro i hi
              rw [hext_sz] at hi; rw [byteAt_memoryExtend]
              by_cases hold : i < e.memory.size
              · simp only [hold, ↓reduceIte]
                unfold memBytePtr; rw [holdC i hold, load_eq_of_lookup' (hpres0P _ hmem_lt)]
                exact hrel.memEq i hold
              · simp only [hold, ↓reduceIte]; exact hzeroC i (by omega) hi
            have hload1_C : Memory.load stC (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
                .ok (.pointer regsPtrTy b.regsAddr) := by
              rw [load_eq_of_lookup' (hothIdC alloc1 (by omega) (by omega) (by omega))]; exact hload1_P
            have hepRdC : Memory.elementPointer stC (.pointer regsPtrTy b.regsAddr) 7 =
                .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regReturndataLen⟩) :=
              regs_elementPointer hvC hregsC (by decide)
            have hloadRdC : Memory.load stC (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regReturndataLen⟩) =
                .ok (u64Val e.returnData.size) := by
              rw [hothRegC regReturndataLen (by decide) (by decide) (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]
              simpa [regPtr, hroff, u64Val] using hrel.returndataLenEq
            let e167 : MemoryAir.Env :=
              ((((((((e137.set 157 (u64Val (3 * words))).set 158 (u64Val baseCost)).set
                159 (u8Val 0)).set 161 (.scalar (.bool false))).set 160 (.scalar .unit)).set
                165 (.pointer regsPtrTy b.regsAddr)).set
                166 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regReturndataLen⟩)).set
                167 (u64Val e.returnData.size))
            have run_to_167 : ∀ {last : Execution} {tail},
                Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨tail, e167, stC, []⟩⟩, [], .reuse⟩) last →
                Steps Generated.functions
                  (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
                    .bind 157 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .mul .unchecked (.constant (.int false 64 (3))) (.local 137)))) <|
                    .bind 158 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.constant (.int false 64 (3))) (.local 157)))) <|
                    .bind 159 (.scalar (.int false 8)) (.call FunctionId.fn_chargeGasAndGrowMem [(.local 1), (.local 3), (.local 158), (.local 126), (.local 136)]) <|
                    .block 160 (.scalar .unit) (
                      .bind 161 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 159) (.constant (.int false 8 (0)))))) <|
                      .branch (.local 161) ((.ret (.local 159))) ((.jump 160 (.constant (.scalar .unit))))) <|
                    .bind 165 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                    .bind 166 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 165) (.constant (.scalar (.int false 64 (7)))))) <|
                    .bind 167 (.scalar (.int false 64)) (.memory (.load (.local 166))) tail), e137, stP, []⟩⟩, [], .reuse⟩) last := by
              intro last tail htail
              apply mc_bind (prim_mul_nat_eval (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
                (scalar_ref_local_eval (scalarEnv_of_env (by simp [h137_val, u64Val])) (u64_scalar_valid hwords_lt64)) h3w_lt64) (u64_val_hasType h3w_lt64)
              apply mc_bind (prim_add_nat_eval (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
                (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid h3w_lt64)) hbase_lt64) (u64_val_hasType hbase_lt64)
              apply mc_call (mapM_eval5 (ref_local_eval (by simp [env_set_ne, h1]) (ptr_val_valid _ _ _ _))
                (ref_local_eval (by simp [env_set_ne, h3]) (ptr_val_valid _ _ _ _))
                (ref_local_eval (by simp [env_set_self, u64Val, baseCost]) (u64_val_valid hbase_lt64))
                (ref_local_eval (by simp [env_set_ne, h126]) (u256_val_valid dst))
                (ref_local_eval (by simp [env_set_ne, h136]) (u256_val_valid sz))) hstepsC (u8_val_hasType (by decide))
              apply mc_block
              apply mc_bind (prim_cmp_u_eval (op := .ne)
                (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 0 < 256)))
                (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType false)
              apply mc_branch_false (ref_local_eval (env_set_self _ 161 _) (bool_val_valid false))
              apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
              apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h9]) (ptr_val_valid _ _ _ _)) hload1_C) (ptr_val_hasType _ _ _ _)
              apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 165 _) (ptr_val_valid _ _ _ _))
                (ref_const_eval (u64_val_valid (by omega : 7 < 2 ^ 64))) hepRdC) (ptr_val_hasType _ _ _ _)
              apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 166 _) (ptr_val_valid _ _ _ _)) hloadRdC) (u64_val_hasType hrd_lt64)
              exact htail
            -- Check RETURNDATACOPY out-of-bounds read (op = 62 ∧ returnData.size < src + sz)
            by_cases hoob : op = 62 ∧ e.returnData.size < src.toNat + sz.toNat
            · obtain ⟨rfl, hoob_lt⟩ := hoob
              obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
                call_haltError stC b.regsAddr 9 hvC hposC (by have hlim : Memory.addressLimit = 2 ^ 64 := rfl; omega) hregsC (by decide)
              let after := Memory.cleanupReusing st.nextId stH
              have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
                simp only [regPtr, regGas, hroff, Nat.zero_add]
                rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
              have hstep_err : EthLib.Execution.Evm.step .fusaka e =
                  .error (.outOfBoundsRead src.toNat sz.toNat e.returnData.size) := by
                rw [hstep_copy]
                simp only [show ¬(62 = 55) by decide, show ¬(62 = 57) by decide, ↓reduceIte, ethlib_returndatacopyStep_ge3 e hsp3']
                rw [ite_eq_left (by omega : totalCost ≤ e.gas), ite_eq_left hoob_lt]; rfl
              refine ⟨9, after, ?_,
                stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
                  hstep_err (by simp [EvmError.aborts]) hgas0⟩
              apply run_to_167
              apply mc_block
              apply mc_bind (prim_cmp_u_eval (op := .eq)
                (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h0, u8Val])) (u8_scalar_valid hop_lt256))
                (scalar_ref_const_eval (u8_scalar_valid (by decide : 62 < 256))) (by decide)) (bool_val_hasType true)
              apply mc_branch_true (ref_local_eval (env_set_self _ 169 _) (bool_val_valid true))
              apply mc_block
              apply mc_bind (prim_cast_u64_u256_eval
                (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hrd_lt64)) hrd_lt64)
                (u256_val_hasType (BitVec.ofNat 256 e.returnData.size))
              have hrd_toNat : (BitVec.ofNat 256 e.returnData.size).toNat = e.returnData.size := by
                rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt (by omega)
              by_cases hgt1 : e.returnData.size < src.toNat
              · apply mc_bind (prim_cmp_u_eval (op := .gt)
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h131, u256Val])) (u256_scalar_valid src))
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u256Val])) (u256_scalar_valid (BitVec.ofNat 256 e.returnData.size)))
                  (by simp only [Scalar.Comparison.eval, hrd_toNat, decide_eq_true_eq]; exact_mod_cast hgt1)) (bool_val_hasType true)
                apply mc_block
                apply mc_branch_true (ref_local_eval (env_set_self _ 172 _) (bool_val_valid true))
                apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
                apply mc_branch_true (ref_local_eval (env_set_self _ 173 _) (bool_val_valid true))
                apply mc_call (mapM_eval2 (ref_local_eval (by simp [e167, env_set_ne, h1]) (ptr_val_valid _ _ _ _))
                  (ref_const_eval (u8_val_valid (by decide : 9 < 256)))) hstepsH (u8_val_hasType (by decide))
                exact mc_ret_top (ref_local_eval (env_set_self _ 181 _) (u8_val_valid (by decide : 9 < 256))) (u8_val_hasType (by decide))
              · have hsrc_le : src.toNat ≤ e.returnData.size := by omega
                have hsrc_lt64 : src.toNat < 2 ^ 64 := by omega
                have hdiff_lt64 : e.returnData.size - src.toNat < 2 ^ 64 := by omega
                have hdiff_toNat : (BitVec.ofNat 256 (e.returnData.size - src.toNat)).toNat = e.returnData.size - src.toNat := by
                  rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt (by omega)
                apply mc_bind (prim_cmp_u_eval (op := .gt)
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h131, u256Val])) (u256_scalar_valid src))
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u256Val])) (u256_scalar_valid (BitVec.ofNat 256 e.returnData.size)))
                  (by simp only [Scalar.Comparison.eval, hrd_toNat, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
                apply mc_block
                apply mc_branch_false (ref_local_eval (env_set_self _ 172 _) (bool_val_valid false))
                apply mc_bind (prim_cast_u256_u64_eval
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h131, u256Val])) (u256_scalar_valid src)) hsrc_lt64) (u64_val_hasType hsrc_lt64)
                apply mc_bind (prim_sub_nat_eval
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hrd_lt64))
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hsrc_lt64))
                  hsrc_le hdiff_lt64) (u64_val_hasType hdiff_lt64)
                apply mc_bind (prim_cast_u64_u256_eval
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hdiff_lt64)) hdiff_lt64)
                  (u256_val_hasType (BitVec.ofNat 256 (e.returnData.size - src.toNat)))
                apply mc_bind (prim_cmp_u_eval (op := .gt)
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h136, u256Val])) (u256_scalar_valid sz))
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u256Val])) (u256_scalar_valid (BitVec.ofNat 256 (e.returnData.size - src.toNat))))
                  (by simp only [Scalar.Comparison.eval, hdiff_toNat, decide_eq_true_eq]; omega)) (bool_val_hasType true)
                apply mc_jump_hit (ref_local_eval (env_set_self _ 178 _) (bool_val_valid true)) (bool_val_hasType true)
                apply mc_branch_true (ref_local_eval (env_set_self _ 173 _) (bool_val_valid true))
                apply mc_call (mapM_eval2 (ref_local_eval (by simp [e167, env_set_ne, h1]) (ptr_val_valid _ _ _ _))
                  (ref_const_eval (u8_val_valid (by decide : 9 < 256)))) hstepsH (u8_val_hasType (by decide))
                exact mc_ret_top (ref_local_eval (env_set_self _ 181 _) (u8_val_valid (by decide : 9 < 256))) (u8_val_hasType (by decide))
            · -- Not OOB: run block 168 (passes), block 188 (copy if sz ≠ 0), update sp := sp - 3 and pc := pc + 1, return 0!
              let srcBuf : ByteArray := if op = 55 then e.message.data else if op = 57 then e.code else e.returnData
              let srcAddr : Address := if op = 55 then b.calldataAddr else if op = 57 then b.codeAddr else b.returndataAddr
              let writtenSlice : ByteArray :=
                if op = 62 then memoryReadBytes e.returnData src.toNat sz.toNat
                else ⟨(bufferRead srcBuf src.toNat sz.toNat).toArray⟩
              let finalMem := memoryWrite extMem dst.toNat writtenSlice
              have hslice_sz : writtenSlice.size = sz.toNat := by
                dsimp only [writtenSlice]
                split
                · rename_i h62
                  have hcov : src.toNat + sz.toNat ≤ e.returnData.size := by
                    by_cases hle : src.toNat + sz.toNat ≤ e.returnData.size
                    · exact hle
                    · exact absurd ⟨h62, by omega⟩ hoob
                  exact memoryReadBytes_size e.returnData src.toNat sz.toNat hcov
                · exact bufferRead_byteArray_size srcBuf src.toNat sz.toNat
              have hslice_byte : ∀ i, i < sz.toNat → byteAt writtenSlice i = byteAt srcBuf (src.toNat + i) := by
                intro i hi
                dsimp only [writtenSlice, srcBuf]
                split
                · rename_i h62; subst h62
                  have hcov : src.toNat + sz.toNat ≤ e.returnData.size := by
                    by_cases hle : src.toNat + sz.toNat ≤ e.returnData.size
                    · exact hle
                    · exact absurd ⟨rfl, by omega⟩ hoob
                  simp only [show ¬(62 = 55) by decide, show ¬(62 = 57) by decide, ↓reduceIte]
                  exact byteAt_memoryReadBytes e.returnData src.toNat sz.toNat i hcov hi
                · exact byteAt_bufferRead _ src.toNat sz.toNat i hi
              have hfinal_sz : finalMem.size = newLen := by
                by_cases h0 : sz = 0
                · have hsz0' : writtenSlice.size = 0 := by rw [hslice_sz, h0]; rfl
                  have hemp : writtenSlice = ByteArray.empty := by
                    apply ByteArray.ext; exact Array.eq_empty_of_size_eq_zero hsz0'
                  simp only [finalMem, hemp, memoryWrite_empty, hext_sz]
                · have hcov : dst.toNat + writtenSlice.size ≤ extMem.size := by
                    rw [hslice_sz, hext_sz]; exact extendMemory_single_covers e.memory.size dst sz hrel.memAligned h0
                  rw [memoryWrite_size extMem dst.toNat writtenSlice hcov, hext_sz]
              have hfinal_byte : ∀ i, i < newLen →
                  byteAt finalMem i =
                    if dst.toNat ≤ i ∧ i < dst.toNat + sz.toNat then byteAt srcBuf (src.toNat + (i - dst.toNat))
                    else byteAt extMem i := by
                intro i hi
                by_cases h0 : sz = 0
                · have hsz0' : writtenSlice.size = 0 := by rw [hslice_sz, h0]; rfl
                  have hemp : writtenSlice = ByteArray.empty := by
                    apply ByteArray.ext; exact Array.eq_empty_of_size_eq_zero hsz0'
                  have hnot : ¬ (dst.toNat ≤ i ∧ i < dst.toNat + sz.toNat) := by rw [h0]; simp
                  simp only [finalMem, hemp, memoryWrite_empty, hnot, ↓reduceIte]
                · have hcov : dst.toNat + writtenSlice.size ≤ extMem.size := by
                    rw [hslice_sz, hext_sz]; exact extendMemory_single_covers e.memory.size dst sz hrel.memAligned h0
                  rw [byteAt_memoryWrite extMem dst.toNat writtenSlice hcov i (by rw [hext_sz]; exact hi), hslice_sz]
                  by_cases hin : dst.toNat ≤ i ∧ i < dst.toNat + sz.toNat
                  · simp only [hin, ↓reduceIte]; exact hslice_byte (i - dst.toNat) (by omega)
                  · simp only [hin, ↓reduceIte]
              -- Helper: finish binds 222..230 + ret 0 from any state `stM` matching `finalMem`
              have finish_from_stM : ∀ (stM : State) (e188 : MemoryAir.Env),
                  stM.valid = true → PreservesHeapBounds stC stM →
                  ByteArray.Region stM ⟨b.memAddr, b.memCap⟩ true →
                  (∀ i < newLen, Memory.load stM (memBytePtr b i) = .ok (u8Val (byteAt finalMem i).toNat)) →
                  (∀ id < stC.nextId, id ≠ b.memAddr.allocation → stM.heap.lookup id = stC.heap.lookup id) →
                  e188 9 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) →
                  e188 15 = some (u64Val sp) →
                  ∃ after,
                    Steps Generated.functions
                      (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
                        .bind 222 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                        .bind 223 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 222) (.constant (.scalar (.int false 64 (1)))))) <|
                        .bind 224 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (3)))))) <|
                        .bind 225 (.scalar .unit) (.memory (.store (.local 223) (.local 224))) <|
                        .bind 226 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                        .bind 227 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 226) (.constant (.scalar (.int false 64 (0)))))) <|
                        .bind 228 (.scalar (.int false 64)) (.memory (.load (.local 227))) <|
                        .bind 229 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 228) (.constant (.int false 64 (1)))))) <|
                        .bind 230 (.scalar .unit) (.memory (.store (.local 227) (.local 229))) <|
                        (.ret (.constant (.scalar (.int false 8 (0)))))), e188, stM, []⟩⟩, [], .reuse⟩)
                      (.finished (.ok (u8Val 0)) after) ∧
                    StepOutcomeRel st after b 0 e 3072 := by
                intro stM e188 hvM hpbM hmemM hmemEqM hothIdM h9_m h15_m
                have hregsM : RegsRegion stM b.regsAddr :=
                  regsRegion_of_lookup_eq hregsC (hothIdM _ (by have := hpbC.1; omega) hrel.regsMemDisj)
                have hload1_M : Memory.load stM (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
                    .ok (.pointer regsPtrTy b.regsAddr) := by
                  rw [load_eq_of_lookup' (hothIdM alloc1 (by have := hpbC.1; omega) (by omega))]; exact hload1_C
                have hepSpM : Memory.elementPointer stM (.pointer regsPtrTy b.regsAddr) 1 =
                    .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regSp⟩) :=
                  regs_elementPointer hvM hregsM (by decide)
                obtain ⟨stS, hstS, hvS, _, _, hregsS, hspS, hothRegS, hothIdS⟩ :=
                  regs_store_ok hvM hregsM (by decide : regSp < regCount) hsp3_lt64
                have hload1_S : Memory.load stS (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
                    .ok (.pointer regsPtrTy b.regsAddr) := by
                  rw [load_eq_of_lookup' (hothIdS alloc1 (by omega))]; exact hload1_M
                have hepPcS : Memory.elementPointer stS (.pointer regsPtrTy b.regsAddr) 0 =
                    .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) :=
                  regs_elementPointer hvS hregsS (by decide)
                have hloadPcS : Memory.load stS (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) =
                    .ok (u64Val e.pc) := by
                  rw [hothRegS regPc (by decide),
                      load_eq_of_lookup' (hothIdM _ (by have := hpbC.1; omega) hrel.regsMemDisj),
                      hothRegC regPc (by decide) (by decide) (by decide),
                      load_eq_of_lookup' (hpres0P _ hregs_lt)]
                  simpa [regPtr, hroff, u64Val] using hrel.pcEq
                obtain ⟨stF, hstF, hvF, _, _, hregsF, hpcF, hothRegF, hothIdF⟩ :=
                  regs_store_ok hvS hregsS (by decide : regPc < regCount) hpc1_lt64
                have hpb0F : PreservesHeapBounds st stF :=
                  preservesHeapBounds_trans hpb0P (preservesHeapBounds_trans hpbC
                    (preservesHeapBounds_trans hpbM (preservesHeapBounds_trans
                      (preservesHeapBounds_of_store hstS) (preservesHeapBounds_of_store hstF))))
                have hbF : HeapBoundedBy stF.heap st.nextId st.nextAddress :=
                  hpb0F.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
                have hregs_unch_C : ∀ r, r ≠ regPc → r ≠ regSp →
                    Memory.load stF (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) =
                    Memory.load stC (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) := fun r hnpc hnsp => by
                  rw [hothRegF r hnpc, hothRegS r hnsp, load_eq_of_lookup' (hothIdM _ (by have := hpbC.1; omega) hrel.regsMemDisj)]
                let newStack : Stack := ⟨e.stack.val.drop 3, by have := e.stack.property; simp; omega⟩
                have hrelAfter : FrameRel (Memory.cleanupReusing st.nextId stF) b
                    { e with stack := newStack, memory := finalMem, gas := e.gas - totalCost, pc := e.pc + 1 } 3072 := by
                  apply frameRel_of_regs_stack_mem_update hrel hvF hbF hregsF
                    (stackRegion_of_lookup_eq hstackP (by
                      rw [hothIdF _ (Ne.symm hrel.regsStackDisj), hothIdS _ (Ne.symm hrel.regsStackDisj),
                          hothIdM _ (by have := hpbC.1; omega) hrel.stackMemDisj,
                          hothIdC _ (by omega) (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj]))
                    (byteRegion_of_lookup_eq hmemM (by
                      rw [hothIdF _ (Ne.symm hrel.regsMemDisj), hothIdS _ (Ne.symm hrel.regsMemDisj)]))
                    (by rw [hfinal_sz]; exact hnewLeCap) (by rw [hfinal_sz]; exact hnewAlign) hpc1_bound (by omega)
                  · intro id hid hnr hns hnm
                    rw [hothIdF id hnr, hothIdS id hnr, hothIdM id (by have := hpbC.1; omega) hnm,
                        hothIdC id (by omega) hnr hnm, hpres0P id hid]
                  · simpa [regPtr, hroff, u64Val] using hpcF
                  · simp only [regPtr, hroff, Nat.zero_add]; rw [hothRegF regSp (by decide)]
                    have hlen : newStack.val.length = sp - 3 := by simp [newStack, sp]
                    rw [hlen]; exact hspS
                  · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_C regGas (by decide) (by decide)]; exact hgasC
                  · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_C regMemLen (by decide) (by decide), hfinal_sz]; exact hmemLenC
                  · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_C regMemCap (by decide) (by decide), hothRegC regMemCap (by decide) (by decide) (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memCapEq
                  · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_C regCodeLen (by decide) (by decide), hothRegC regCodeLen (by decide) (by decide) (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.codeLenEq
                  · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_C regCalldataLen (by decide) (by decide), hothRegC regCalldataLen (by decide) (by decide) (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.calldataLenEq
                  · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_C regReturndataLen (by decide) (by decide), hothRegC regReturndataLen (by decide) (by decide) (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.returndataLenEq
                  · intro i hi
                    have hlen : newStack.val.length = sp - 3 := by simp [newStack, sp]
                    have hluS_F : stF.heap.lookup b.stackAddr.allocation = st.heap.lookup b.stackAddr.allocation := by
                      rw [hothIdF _ (Ne.symm hrel.regsStackDisj), hothIdS _ (Ne.symm hrel.regsStackDisj),
                          hothIdM _ (by have := hpbC.1; omega) hrel.stackMemDisj,
                          hothIdC _ (by omega) (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj, hpres0P _ hstack_lt]
                    unfold stackPtr; rw [load_eq_of_lookup' hluS_F]
                    have hi3 : 3 + i < sp := by omega
                    have hidx : newStack.val.length - 1 - i = sp - 1 - (3 + i) := by omega
                    have hget : newStack.val[i]'hi = e.stack.val[3 + i]'hi3 := by simp [newStack, List.getElem_drop]
                    rw [hidx, hget]; exact hrel.stackEq (3 + i) hi3
                  · intro i hi
                    have hluM_F : stF.heap.lookup b.memAddr.allocation = stM.heap.lookup b.memAddr.allocation := by
                      rw [hothIdF _ (Ne.symm hrel.regsMemDisj), hothIdS _ (Ne.symm hrel.regsMemDisj)]
                    unfold memBytePtr; rw [load_eq_of_lookup' hluM_F]
                    exact hmemEqM i (by rw [← hfinal_sz]; exact hi)
                refine ⟨Memory.cleanupReusing st.nextId stF, ?_, ?_⟩
                · apply mc_bind (prim_load_eval (ref_local_eval h9_m (ptr_val_valid _ _ _ _)) hload1_M) (ptr_val_hasType _ _ _ _)
                  apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 222 _) (ptr_val_valid _ _ _ _))
                    (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSpM) (ptr_val_hasType _ _ _ _)
                  apply mc_bind (prim_sub_nat_eval
                    (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h15_m, u64Val, sp])) (u64_scalar_valid hsp_lt64))
                    (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64))) (by omega) hsp3_lt64) (u64_val_hasType hsp3_lt64)
                  apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
                    (ref_local_eval (env_set_self _ 224 _) (u64_val_valid hsp3_lt64)) hstS) unit_val_hasType
                  apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h9_m]) (ptr_val_valid _ _ _ _)) hload1_S) (ptr_val_hasType _ _ _ _)
                  apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 226 _) (ptr_val_valid _ _ _ _))
                    (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hepPcS) (ptr_val_hasType _ _ _ _)
                  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 227 _) (ptr_val_valid _ _ _ _)) hloadPcS) (u64_val_hasType hpc_lt64)
                  apply mc_bind (prim_add_nat_eval
                    (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt64))
                    (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hpc1_lt64) (u64_val_hasType hpc1_lt64)
                  apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
                    (ref_local_eval (env_set_self _ 229 _) (u64_val_valid hpc1_lt64)) hstF) unit_val_hasType
                  exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
                · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
                  refine ⟨_, ?_, hrelAfter⟩
                  rw [hstep_copy]
                  rcases hcopyOp with rfl | rfl | rfl
                  · simp only [↓reduceIte, ethlib_copyToMemory_ge3 3 e.message.data e hsp3']
                    rw [ite_eq_left (by omega : totalCost ≤ e.gas)]; rfl
                  · simp only [show ¬(57 = 55) by decide, ↓reduceIte, ethlib_copyToMemory_ge3 3 e.code e hsp3']
                    rw [ite_eq_left (by omega : totalCost ≤ e.gas)]; rfl
                  · simp only [show ¬(62 = 55) by decide, show ¬(62 = 57) by decide, ↓reduceIte, ethlib_returndatacopyStep_ge3 e hsp3']
                    have hnoob : ¬ e.returnData.size < src.toNat + sz.toNat := fun hlt => hoob ⟨rfl, hlt⟩
                    rw [ite_eq_left (by omega : totalCost ≤ e.gas), ite_eq_right hnoob]; rfl
              -- Helper: run block 188 + finish_from_stM from any env `e168` after block 168 passes
              have run_from_168 : ∀ (e168 : MemoryAir.Env),
                  e168 0 = some (u8Val op) → e168 3 = some (.pointer memPtrTy b.memAddr) →
                  e168 4 = some (.pointer roBytePtrTy b.codeAddr) → e168 5 = some (.pointer roBytePtrTy b.calldataAddr) →
                  e168 6 = some (.pointer roBytePtrTy b.returndataAddr) →
                  e168 9 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) →
                  e168 15 = some (u64Val sp) → e168 126 = some (u256Val dst) →
                  e168 131 = some (u256Val src) → e168 136 = some (u256Val sz) →
                  e168 167 = some (u64Val e.returnData.size) →
                  ∃ after,
                    Steps Generated.functions
                      (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
                        .block 188 (.scalar .unit) (
                          .bind 189 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 136) (.constant (.int false 256 (0)))))) <|
                          .branch (.local 189)
                            (.block 190 (.pointer false true (.scalar (.int false 8))) (
                              .bind 191 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (55)))))) <|
                              .branch (.local 191) ((.jump 190 (.local 5)))
                                (.block 193 (.pointer false true (.scalar (.int false 8))) (
                                  .bind 194 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (57)))))) <|
                                  .branch (.local 194) ((.jump 193 (.local 4))) ((.jump 193 (.local 6)))) <|
                                 (.jump 190 (.local 193)))) <|
                             .block 200 (.scalar (.int false 64)) (
                              .bind 201 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (55)))))) <|
                              .branch (.local 201)
                                (.bind 202 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                                 .bind 203 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 202) (.constant (.scalar (.int false 64 (6)))))) <|
                                 .bind 204 (.scalar (.int false 64)) (.memory (.load (.local 203))) <| (.jump 200 (.local 204)))
                                (.block 206 (.scalar (.int false 64)) (
                                  .bind 207 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (57)))))) <|
                                  .branch (.local 207)
                                    (.bind 208 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                                     .bind 209 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 208) (.constant (.scalar (.int false 64 (5)))))) <|
                                     .bind 210 (.scalar (.int false 64)) (.memory (.load (.local 209))) <| (.jump 206 (.local 210)))
                                    ((.jump 206 (.local 167)))) <|
                                 (.jump 200 (.local 206)))) <|
                             .bind 216 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 126)))) <|
                             .bind 217 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 136)))) <|
                             .bind 218 (.scalar .unit) (.call FunctionId.fn_copyFromBufZeroPadded [(.local 3), (.local 216), (.local 190), (.local 200), (.local 131), (.local 217)]) <|
                             (.jump 188 (.constant (.scalar .unit))))
                            ((.jump 188 (.constant (.scalar .unit))))) <|
                        .bind 222 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                        .bind 223 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 222) (.constant (.scalar (.int false 64 (1)))))) <|
                        .bind 224 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (3)))))) <|
                        .bind 225 (.scalar .unit) (.memory (.store (.local 223) (.local 224))) <|
                        .bind 226 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                        .bind 227 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 226) (.constant (.scalar (.int false 64 (0)))))) <|
                        .bind 228 (.scalar (.int false 64)) (.memory (.load (.local 227))) <|
                        .bind 229 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 228) (.constant (.int false 64 (1)))))) <|
                        .bind 230 (.scalar .unit) (.memory (.store (.local 227) (.local 229))) <|
                        (.ret (.constant (.scalar (.int false 8 (0)))))), e168, stC, []⟩⟩, [], .reuse⟩)
                      (.finished (.ok (u8Val 0)) after) ∧
                    StepOutcomeRel st after b 0 e 3072 := by
                intro e168 g0 g3 g4 g5 g6 g9 g15 g126 g131 g136 g167
                by_cases hsz0 : sz = 0
                · let e188 := (e168.set 189 (.scalar (.bool false))).set 188 (.scalar .unit)
                  have hmemEq_zero : ∀ i < newLen, Memory.load stC (memBytePtr b i) = .ok (u8Val (byteAt finalMem i).toNat) := by
                    intro i hi; rw [hfinal_byte i hi]
                    have hnot : ¬ (dst.toNat ≤ i ∧ i < dst.toNat + sz.toNat) := by rw [hsz0]; simp
                    simp only [hnot, ↓reduceIte]; exact hmemEqC i (by rw [hext_sz]; exact hi)
                  obtain ⟨after, htail, hout⟩ := finish_from_stM stC e188 hvC (preservesHeapBounds_refl stC) hmemC
                    hmemEq_zero (fun _ _ _ => rfl) (by simp [e188, env_set_ne, g9]) (by simp [e188, env_set_ne, g15])
                  refine ⟨after, ?_, hout⟩
                  apply mc_block
                  apply mc_bind (prim_cmp_u_eval (op := .ne)
                    (scalar_ref_local_eval (scalarEnv_of_env (by simp [g136, u256Val])) (u256_scalar_valid sz))
                    (scalar_ref_const_eval (u256_scalar_valid 0)) (by rw [hsz0]; rfl)) (bool_val_hasType false)
                  apply mc_branch_false (ref_local_eval (env_set_self _ 189 _) (bool_val_valid false))
                  apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
                  exact htail
                · -- sz ≠ 0: call_copyFromBufZeroPadded
                  have hdst_fit : dst.toNat + sz.toNat ≤ b.memCap := hfitDst hsz0
                  have hdst_lt64 : dst.toNat < 2 ^ 64 := by have := hrel.memCapLimit; omega
                  have hsrc_props : ByteArray.Region stC ⟨srcAddr, srcBuf.size⟩ false ∧
                      b.memAddr.allocation ≠ srcAddr.allocation ∧
                      srcAddr.allocation < stC.nextId ∧ srcBuf.size < 2 ^ 32 ∧
                      (∀ i < srcBuf.size, Memory.load stC (.pointer (.pointer false false u8Ty) ⟨srcAddr.allocation, srcAddr.offset + i⟩) =
                        .ok (u8Val (byteAt srcBuf i).toNat)) := by
                    rcases hcopyOp with rfl | rfl | rfl
                    · dsimp only [srcAddr, srcBuf]; simp only [↓reduceIte]
                      have hlu : stC.heap.lookup b.calldataAddr.allocation = st.heap.lookup b.calldataAddr.allocation := by
                        rw [hothIdC b.calldataAddr.allocation (by omega) (Ne.symm hrel.regsReadonlyDisj.2.2.1) (Ne.symm hrel.memReadonlyDisj.2.2.1), hpres0P _ hcd_lt]
                      exact ⟨byteRegion_of_lookup_eq hrel.calldataReg hlu, hrel.memReadonlyDisj.2.2.1,
                        by have := hpbC.1; omega, hrel.calldataBound,
                        fun i hi => by rw [load_eq_of_lookup' hlu]; simpa [calldataBytePtr, u8Val] using hrel.calldataEq i hi⟩
                    · dsimp only [srcAddr, srcBuf]; simp only [show ¬(57 = 55) by decide, ↓reduceIte]
                      have hlu : stC.heap.lookup b.codeAddr.allocation = st.heap.lookup b.codeAddr.allocation := by
                        rw [hothIdC b.codeAddr.allocation (by omega) (Ne.symm hrel.regsReadonlyDisj.1) (Ne.symm hrel.memReadonlyDisj.1), hpres0P _ hcode_lt]
                      exact ⟨byteRegion_of_lookup_eq hrel.codeReg hlu, hrel.memReadonlyDisj.1,
                        by have := hpbC.1; omega, by have := hrel.codeBound; omega,
                        fun i hi => by rw [load_eq_of_lookup' hlu]; simpa [codeBytePtr, u8Val] using hrel.codeEq i hi⟩
                    · dsimp only [srcAddr, srcBuf]; simp only [show ¬(62 = 55) by decide, show ¬(62 = 57) by decide, ↓reduceIte]
                      have hlu : stC.heap.lookup b.returndataAddr.allocation = st.heap.lookup b.returndataAddr.allocation := by
                        rw [hothIdC b.returndataAddr.allocation (by omega) (Ne.symm hrel.regsReadonlyDisj.2.2.2) (Ne.symm hrel.memReadonlyDisj.2.2.2), hpres0P _ hrd_lt]
                      exact ⟨byteRegion_of_lookup_eq hrel.returndataReg hlu, hrel.memReadonlyDisj.2.2.2,
                        by have := hpbC.1; omega, hrel.returndataBound,
                        fun i hi => by rw [load_eq_of_lookup' hlu]; simpa [returndataBytePtr, u8Val] using hrel.returndataEq i hi⟩
                  obtain ⟨hsrcRegC, hdisjMS, hsrc_ltC, hsrcBound, hsrcEqC⟩ := hsrc_props
                  have hsrc_lt64 : srcBuf.size < 2 ^ 64 := by omega
                  have hheadC64 : stC.nextAddress + 64 < Memory.addressLimit := by
                    have hlim : Memory.addressLimit = 2 ^ 64 := rfl; omega
                  obtain ⟨stM, hstepsM, hvM, hpbM, hposM, hnaM, hmemM, hwrM, hothByteM, hothIdM⟩ :=
                    call_copyFromBufZeroPadded stC b.memAddr srcAddr b.memCap dst.toNat sz.toNat srcBuf src
                      hvC hposC hheadC64 hmemC hsrcRegC hdisjMS (by have := hpbC.1; omega) hsrc_ltC
                      hdst_fit hrel.memCapLimit hsrcBound hsrcEqC
                  have hmemEqM : ∀ i < newLen, Memory.load stM (memBytePtr b i) = .ok (u8Val (byteAt finalMem i).toNat) := by
                    intro i hi; rw [hfinal_byte i hi]
                    by_cases hin : dst.toNat ≤ i ∧ i < dst.toNat + sz.toNat
                    · simp only [hin, ↓reduceIte]
                      have heqi : dst.toNat + (i - dst.toNat) = i := by omega
                      simpa [memBytePtr, heqi] using hwrM (i - dst.toNat) (by omega)
                    · simp only [hin, ↓reduceIte]
                      unfold memBytePtr; rw [hothByteM i hin]
                      exact hmemEqC i (by rw [hext_sz]; exact hi)
                  -- Helper: finish from block 200 output (e200) -> call_copyFromBufZeroPadded -> finish_from_stM
                  have finish_copy : ∀ (e200 : MemoryAir.Env),
                      e200 3 = some (.pointer memPtrTy b.memAddr) → e200 9 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) →
                      e200 15 = some (u64Val sp) → e200 126 = some (u256Val dst) → e200 131 = some (u256Val src) →
                      e200 136 = some (u256Val sz) → e200 190 = some (.pointer roBytePtrTy srcAddr) →
                      e200 200 = some (u64Val srcBuf.size) →
                      ∃ after,
                        Steps Generated.functions
                          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
                            .bind 216 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 126)))) <|
                            .bind 217 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 136)))) <|
                            .bind 218 (.scalar .unit) (.call FunctionId.fn_copyFromBufZeroPadded [(.local 3), (.local 216), (.local 190), (.local 200), (.local 131), (.local 217)]) <|
                            (.jump 188 (.constant (.scalar .unit)))), e200, stC,
                            [.block 188 (.scalar .unit) (
                              .bind 222 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                              .bind 223 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 222) (.constant (.scalar (.int false 64 (1)))))) <|
                              .bind 224 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (3)))))) <|
                              .bind 225 (.scalar .unit) (.memory (.store (.local 223) (.local 224))) <|
                              .bind 226 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                              .bind 227 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 226) (.constant (.scalar (.int false 64 (0)))))) <|
                              .bind 228 (.scalar (.int false 64)) (.memory (.load (.local 227))) <|
                              .bind 229 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 228) (.constant (.int false 64 (1)))))) <|
                              .bind 230 (.scalar .unit) (.memory (.store (.local 227) (.local 229))) <|
                              (.ret (.constant (.scalar (.int false 8 (0)))))) ]⟩⟩, [], .reuse⟩)
                          (.finished (.ok (u8Val 0)) after) ∧
                        StepOutcomeRel st after b 0 e 3072 := by
                    intro e200 f3 f9 f15 f126 f131 f136 f190 f200
                    let e188 := (((e200.set 216 (u64Val dst.toNat)).set 217 (u64Val sz.toNat)).set 218 (.scalar .unit)).set 188 (.scalar .unit)
                    obtain ⟨after, htail, hout⟩ := finish_from_stM stM e188 hvM hpbM hmemM hmemEqM hothIdM
                      (by simp [e188, env_set_ne, f9]) (by simp [e188, env_set_ne, f15])
                    refine ⟨after, ?_, hout⟩
                    apply mc_bind (prim_cast_u256_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [f126, u256Val])) (u256_scalar_valid dst)) hdst_lt64) (u64_val_hasType hdst_lt64)
                    apply mc_bind (prim_cast_u256_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, f136, u256Val])) (u256_scalar_valid sz)) hsz_lt64) (u64_val_hasType hsz_lt64)
                    apply mc_call (mapM_eval6
                      (ref_local_eval (by simp [env_set_ne, f3]) (ptr_val_valid _ _ _ _))
                      (ref_local_eval (by simp [env_set_ne, env_set_self]) (u64_val_valid hdst_lt64))
                      (ref_local_eval (by simp [env_set_ne, f190]) (ptr_val_valid _ _ _ _))
                      (ref_local_eval (by simp [env_set_ne, f200]) (u64_val_valid hsrc_lt64))
                      (ref_local_eval (by simp [env_set_ne, f131]) (u256_val_valid src))
                      (ref_local_eval (by simp [env_set_self]) (u64_val_valid hsz_lt64))) hstepsM unit_val_hasType
                    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
                    exact htail
                  -- Now dispatch on op = 55 / 57 / 62 to evaluate blocks 190 & 200
                  rcases hcopyOp with rfl | rfl | rfl
                  · -- op = 55 (CALLDATACOPY)
                    have hep6 : Memory.elementPointer stC (.pointer regsPtrTy b.regsAddr) 6 =
                        .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCalldataLen⟩) :=
                      regs_elementPointer hvC hregsC (by decide)
                    have hload6 : Memory.load stC (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCalldataLen⟩) =
                        .ok (u64Val e.message.data.size) := by
                      rw [hothRegC regCalldataLen (by decide) (by decide) (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]
                      simpa [regPtr, hroff, u64Val] using hrel.calldataLenEq
                    let e200 :=
                      (((((((e168.set 189 (.scalar (.bool true))).set 191 (.scalar (.bool true))).set
                        190 (.pointer roBytePtrTy b.calldataAddr)).set 201 (.scalar (.bool true))).set
                        202 (.pointer regsPtrTy b.regsAddr)).set
                        203 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCalldataLen⟩)).set
                        204 (u64Val e.message.data.size)).set 200 (u64Val e.message.data.size)
                    obtain ⟨after, hfc, hout⟩ := finish_copy e200
                      (by simp [e200, env_set_ne, g3]) (by simp [e200, env_set_ne, g9])
                      (by simp [e200, env_set_ne, g15]) (by simp [e200, env_set_ne, g126])
                      (by simp [e200, env_set_ne, g131]) (by simp [e200, env_set_ne, g136])
                      (by simp [e200, env_set_ne, env_set_self, srcAddr]) (by simp [e200, env_set_self, srcBuf])
                    refine ⟨after, ?_, hout⟩
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .ne)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [g136, u256Val])) (u256_scalar_valid sz))
                      (scalar_ref_const_eval (u256_scalar_valid 0))
                      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; intro heq; exact hsz0 (BitVec.eq_of_toNat_eq (by exact_mod_cast heq))))
                      (bool_val_hasType true)
                    apply mc_branch_true (ref_local_eval (env_set_self _ 189 _) (bool_val_valid true))
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 55 < 256))) (by decide)) (bool_val_hasType true)
                    apply mc_branch_true (ref_local_eval (env_set_self _ 191 _) (bool_val_valid true))
                    apply mc_jump_hit (v := .pointer roBytePtrTy b.calldataAddr) (ref_local_eval (by simp [env_set_ne, g5]) (ptr_val_valid _ _ _ _)) (ptr_val_hasType false true u8Ty b.calldataAddr)
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 55 < 256))) (by decide)) (bool_val_hasType true)
                    apply mc_branch_true (ref_local_eval (env_set_self _ 201 _) (bool_val_valid true))
                    apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, g9]) (ptr_val_valid _ _ _ _)) hload1_C) (ptr_val_hasType _ _ _ _)
                    apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 202 _) (ptr_val_valid _ _ _ _))
                      (ref_const_eval (u64_val_valid (by omega : 6 < 2 ^ 64))) hep6) (ptr_val_hasType _ _ _ _)
                    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 203 _) (ptr_val_valid _ _ _ _)) hload6) (u64_val_hasType hcd_lt64)
                    apply mc_jump_hit (ref_local_eval (env_set_self _ 204 _) (u64_val_valid hcd_lt64)) (u64_val_hasType hcd_lt64)
                    exact hfc
                  · -- op = 57 (CODECOPY)
                    have hep5 : Memory.elementPointer stC (.pointer regsPtrTy b.regsAddr) 5 =
                        .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCodeLen⟩) :=
                      regs_elementPointer hvC hregsC (by decide)
                    have hload5 : Memory.load stC (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCodeLen⟩) =
                        .ok (u64Val e.code.size) := by
                      rw [hothRegC regCodeLen (by decide) (by decide) (by decide), load_eq_of_lookup' (hpres0P _ hregs_lt)]
                      simpa [regPtr, hroff, u64Val] using hrel.codeLenEq
                    let e200 :=
                      (((((((((((e168.set 189 (.scalar (.bool true))).set 191 (.scalar (.bool false))).set
                        194 (.scalar (.bool true))).set 193 (.pointer roBytePtrTy b.codeAddr)).set
                        190 (.pointer roBytePtrTy b.codeAddr)).set 201 (.scalar (.bool false))).set
                        207 (.scalar (.bool true))).set 208 (.pointer regsPtrTy b.regsAddr)).set
                        209 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regCodeLen⟩)).set
                        210 (u64Val e.code.size)).set 206 (u64Val e.code.size)).set 200 (u64Val e.code.size)
                    obtain ⟨after, hfc, hout⟩ := finish_copy e200
                      (by simp [e200, env_set_ne, g3]) (by simp [e200, env_set_ne, g9])
                      (by simp [e200, env_set_ne, g15]) (by simp [e200, env_set_ne, g126])
                      (by simp [e200, env_set_ne, g131]) (by simp [e200, env_set_ne, g136])
                      (by simp [e200, env_set_ne, env_set_self, srcAddr]) (by simp [e200, env_set_self, srcBuf])
                    refine ⟨after, ?_, hout⟩
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .ne)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [g136, u256Val])) (u256_scalar_valid sz))
                      (scalar_ref_const_eval (u256_scalar_valid 0))
                      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; intro heq; exact hsz0 (BitVec.eq_of_toNat_eq (by exact_mod_cast heq))))
                      (bool_val_hasType true)
                    apply mc_branch_true (ref_local_eval (env_set_self _ 189 _) (bool_val_valid true))
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 55 < 256))) (by decide)) (bool_val_hasType false)
                    apply mc_branch_false (ref_local_eval (env_set_self _ 191 _) (bool_val_valid false))
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 57 < 256))) (by decide)) (bool_val_hasType true)
                    apply mc_branch_true (ref_local_eval (env_set_self _ 194 _) (bool_val_valid true))
                    apply mc_jump_hit (v := .pointer roBytePtrTy b.codeAddr) (ref_local_eval (by simp [env_set_ne, g4]) (ptr_val_valid _ _ _ _)) (ptr_val_hasType false true u8Ty b.codeAddr)
                    apply mc_jump_hit (ref_local_eval (env_set_self _ 193 _) (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 55 < 256))) (by decide)) (bool_val_hasType false)
                    apply mc_branch_false (ref_local_eval (env_set_self _ 201 _) (bool_val_valid false))
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 57 < 256))) (by decide)) (bool_val_hasType true)
                    apply mc_branch_true (ref_local_eval (env_set_self _ 207 _) (bool_val_valid true))
                    apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, g9]) (ptr_val_valid _ _ _ _)) hload1_C) (ptr_val_hasType _ _ _ _)
                    apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 208 _) (ptr_val_valid _ _ _ _))
                      (ref_const_eval (u64_val_valid (by omega : 5 < 2 ^ 64))) hep5) (ptr_val_hasType _ _ _ _)
                    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 209 _) (ptr_val_valid _ _ _ _)) hload5) (u64_val_hasType hcode_lt64)
                    apply mc_jump_hit (ref_local_eval (env_set_self _ 210 _) (u64_val_valid hcode_lt64)) (u64_val_hasType hcode_lt64)
                    apply mc_jump_hit (ref_local_eval (env_set_self _ 206 _) (u64_val_valid hcode_lt64)) (u64_val_hasType hcode_lt64)
                    exact hfc
                  · -- op = 62 (RETURNDATACOPY)
                    let e200 :=
                      ((((((((e168.set 189 (.scalar (.bool true))).set 191 (.scalar (.bool false))).set
                        194 (.scalar (.bool false))).set 193 (.pointer roBytePtrTy b.returndataAddr)).set
                        190 (.pointer roBytePtrTy b.returndataAddr)).set 201 (.scalar (.bool false))).set
                        207 (.scalar (.bool false))).set 206 (u64Val e.returnData.size)).set 200 (u64Val e.returnData.size)
                    obtain ⟨after, hfc, hout⟩ := finish_copy e200
                      (by simp [e200, env_set_ne, g3]) (by simp [e200, env_set_ne, g9])
                      (by simp [e200, env_set_ne, g15]) (by simp [e200, env_set_ne, g126])
                      (by simp [e200, env_set_ne, g131]) (by simp [e200, env_set_ne, g136])
                      (by simp [e200, env_set_ne, env_set_self, srcAddr]) (by simp [e200, env_set_self, srcBuf])
                    refine ⟨after, ?_, hout⟩
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .ne)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [g136, u256Val])) (u256_scalar_valid sz))
                      (scalar_ref_const_eval (u256_scalar_valid 0))
                      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; intro heq; exact hsz0 (BitVec.eq_of_toNat_eq (by exact_mod_cast heq))))
                      (bool_val_hasType true)
                    apply mc_branch_true (ref_local_eval (env_set_self _ 189 _) (bool_val_valid true))
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 55 < 256))) (by decide)) (bool_val_hasType false)
                    apply mc_branch_false (ref_local_eval (env_set_self _ 191 _) (bool_val_valid false))
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 57 < 256))) (by decide)) (bool_val_hasType false)
                    apply mc_branch_false (ref_local_eval (env_set_self _ 194 _) (bool_val_valid false))
                    apply mc_jump_hit (v := .pointer roBytePtrTy b.returndataAddr) (ref_local_eval (by simp [env_set_ne, g6]) (ptr_val_valid _ _ _ _)) (ptr_val_hasType false true u8Ty b.returndataAddr)
                    apply mc_jump_hit (ref_local_eval (env_set_self _ 193 _) (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 55 < 256))) (by decide)) (bool_val_hasType false)
                    apply mc_branch_false (ref_local_eval (env_set_self _ 201 _) (bool_val_valid false))
                    apply mc_block
                    apply mc_bind (prim_cmp_u_eval (op := .eq)
                      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, g0, u8Val])) (u8_scalar_valid hop_lt256))
                      (scalar_ref_const_eval (u8_scalar_valid (by decide : 57 < 256))) (by decide)) (bool_val_hasType false)
                    apply mc_branch_false (ref_local_eval (env_set_self _ 207 _) (bool_val_valid false))
                    apply mc_jump_hit (ref_local_eval (by simp [env_set_ne, g167]) (u64_val_valid hrd_lt64)) (u64_val_hasType hrd_lt64)
                    apply mc_jump_hit (ref_local_eval (env_set_self _ 206 _) (u64_val_valid hrd_lt64)) (u64_val_hasType hrd_lt64)
                    exact hfc
              -- Now evaluate block 168 (passes!) and invoke `run_from_168`
              by_cases h62 : op = 62
              · subst h62
                have hnoob : src.toNat + sz.toNat ≤ e.returnData.size := by
                  by_cases hle : src.toNat + sz.toNat ≤ e.returnData.size
                  · exact hle
                  · exact absurd ⟨rfl, by omega⟩ hoob
                have hsrc_lt64 : src.toNat < 2 ^ 64 := by omega
                have hdiff_lt64 : e.returnData.size - src.toNat < 2 ^ 64 := by omega
                have hrd_toNat : (BitVec.ofNat 256 e.returnData.size).toNat = e.returnData.size := by
                  rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt (by omega)
                have hdiff_toNat : (BitVec.ofNat 256 (e.returnData.size - src.toNat)).toNat = e.returnData.size - src.toNat := by
                  rw [BitVec.toNat_ofNat]; exact Nat.mod_eq_of_lt (by omega)
                let e168 :=
                  ((((((((((e167.set 169 (.scalar (.bool true))).set
                    171 (u256Val (BitVec.ofNat 256 e.returnData.size))).set 172 (.scalar (.bool false))).set
                    175 (u64Val src.toNat)).set 176 (u64Val (e.returnData.size - src.toNat))).set
                    177 (u256Val (BitVec.ofNat 256 (e.returnData.size - src.toNat)))).set
                    178 (.scalar (.bool false))).set 173 (.scalar (.bool false))).set
                    170 (.scalar .unit)).set 168 (.scalar .unit))
                obtain ⟨after, h188, hout⟩ := run_from_168 e168
                  (by simp [e168, e167, env_set_ne, h0]) (by simp [e168, e167, env_set_ne, h3])
                  (by simp [e168, e167, env_set_ne, h4]) (by simp [e168, e167, env_set_ne, h5])
                  (by simp [e168, e167, env_set_ne, h6]) (by simp [e168, e167, env_set_ne, h9])
                  (by simp [e168, e167, env_set_ne, h15]) (by simp [e168, e167, env_set_ne, h126])
                  (by simp [e168, e167, env_set_ne, h131]) (by simp [e168, e167, env_set_ne, h136])
                  (by simp [e168, e167, env_set_ne, env_set_self])
                refine ⟨0, after, ?_, hout⟩
                apply run_to_167
                apply mc_block
                apply mc_bind (prim_cmp_u_eval (op := .eq)
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h0, u8Val])) (u8_scalar_valid hop_lt256))
                  (scalar_ref_const_eval (u8_scalar_valid (by decide : 62 < 256))) (by decide)) (bool_val_hasType true)
                apply mc_branch_true (ref_local_eval (env_set_self _ 169 _) (bool_val_valid true))
                apply mc_block
                apply mc_bind (prim_cast_u64_u256_eval
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hrd_lt64)) hrd_lt64)
                  (u256_val_hasType (BitVec.ofNat 256 e.returnData.size))
                apply mc_bind (prim_cmp_u_eval (op := .gt)
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h131, u256Val])) (u256_scalar_valid src))
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u256Val])) (u256_scalar_valid (BitVec.ofNat 256 e.returnData.size)))
                  (by simp only [Scalar.Comparison.eval, hrd_toNat, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
                apply mc_block
                apply mc_branch_false (ref_local_eval (env_set_self _ 172 _) (bool_val_valid false))
                apply mc_bind (prim_cast_u256_u64_eval
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h131, u256Val])) (u256_scalar_valid src)) hsrc_lt64) (u64_val_hasType hsrc_lt64)
                apply mc_bind (prim_sub_nat_eval
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hrd_lt64))
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hsrc_lt64))
                  (by omega) hdiff_lt64) (u64_val_hasType hdiff_lt64)
                apply mc_bind (prim_cast_u64_u256_eval
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hdiff_lt64)) hdiff_lt64)
                  (u256_val_hasType (BitVec.ofNat 256 (e.returnData.size - src.toNat)))
                apply mc_bind (prim_cmp_u_eval (op := .gt)
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h136, u256Val])) (u256_scalar_valid sz))
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u256Val])) (u256_scalar_valid (BitVec.ofNat 256 (e.returnData.size - src.toNat))))
                  (by simp only [Scalar.Comparison.eval, hdiff_toNat, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
                apply mc_jump_hit (ref_local_eval (env_set_self _ 178 _) (bool_val_valid false)) (bool_val_hasType false)
                apply mc_branch_false (ref_local_eval (env_set_self _ 173 _) (bool_val_valid false))
                apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
                apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
                exact h188
              · -- op ≠ 62 (op = 55 or 57): skip block 168 immediately
                let e168 := (e167.set 169 (.scalar (.bool false))).set 168 (.scalar .unit)
                obtain ⟨after, h188, hout⟩ := run_from_168 e168
                  (by simp [e168, e167, env_set_ne, h0]) (by simp [e168, e167, env_set_ne, h3])
                  (by simp [e168, e167, env_set_ne, h4]) (by simp [e168, e167, env_set_ne, h5])
                  (by simp [e168, e167, env_set_ne, h6]) (by simp [e168, e167, env_set_ne, h9])
                  (by simp [e168, e167, env_set_ne, h15]) (by simp [e168, e167, env_set_ne, h126])
                  (by simp [e168, e167, env_set_ne, h131]) (by simp [e168, e167, env_set_ne, h136])
                  (by simp [e168, e167, env_set_ne, env_set_self])
                refine ⟨0, after, ?_, hout⟩
                apply run_to_167
                apply mc_block
                apply mc_bind (prim_cmp_u_eval (op := .eq)
                  (scalar_ref_local_eval (scalarEnv_of_env (by simp [e167, env_set_ne, h0, u8Val])) (u8_scalar_valid hop_lt256))
                  (scalar_ref_const_eval (u8_scalar_valid (by decide : 62 < 256)))
                  (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
                apply mc_branch_false (ref_local_eval (env_set_self _ 169 _) (bool_val_valid false))
                apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
                exact h188)
      exact ⟨stat, aft, run_to_136 h137, hout⟩

/-! ## Top-level contract for Function 23: `fn_stepDataOps` -/

/-- Direct refinement of Zean-lifted `fn_stepDataOps` (id 23) against
    `EthLib.Execution.Evm.step .fusaka` for `CALLDATALOAD`, `CALLDATASIZE`,
    `CALLDATACOPY`, `CODESIZE`, `CODECOPY`, `RETURNDATASIZE`, and `RETURNDATACOPY`. -/
theorem call_stepDataOps (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (hrel : FrameRel st b e 3072)
    (hpc : e.pc < e.code.size)
    (hop : op = (byteAt e.code e.pc).toNat)
    (hrange : op = 53 ∨ op = 54 ∨ op = 55 ∨ op = 56 ∨ op = 57 ∨ op = 61 ∨ op = 62) :
    ∃ status after,
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_stepDataOps
          [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr,
           .pointer memPtrTy b.memAddr, .pointer roBytePtrTy b.codeAddr,
           .pointer roBytePtrTy b.calldataAddr, .pointer roBytePtrTy b.returndataAddr] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt256 : op < 256 := by omega
  have hsp_lt64 : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hroff := hrel.regsReg.1
  have hhead : st.nextAddress + 3072 < Memory.addressLimit := hrel.addrHeadroom
  let args : List Value :=
    [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr,
     .pointer memPtrTy b.memAddr, .pointer roBytePtrTy b.codeAddr,
     .pointer roBytePtrTy b.calldataAddr, .pointer roBytePtrTy b.returndataAddr]
  have hacc : fn_stepDataOps.accepts args st = true := by
    simp [Function.accepts, fn_stepDataOps, args, hrel.stateValid, u8_val_hasType hop_lt256,
      regsPtrTy, stackPtrTy, memPtrTy, roBytePtrTy]
  have hstart : start Generated.functions FunctionId.fn_stepDataOps args st .reuse =
      .suspended ⟨⟨u8Ty, st.nextId, args, ⟨fn_stepDataOps.body, fun _ => none, st, []⟩⟩, [], .reuse⟩ := by
    simp only [start, fn_stepDataOps_lookup, hacc, ↓reduceIte]; rfl
  obtain ⟨st1a, st1, halloc1, hstore1, hcast1, hv1, hnid1, hna1, hpos1, hload1, hpres1, hpb1⟩ :=
    alloc_store_ptr_const regsPtrTy (.pointer regsPtrTy b.regsAddr) rfl hrel.stateValid hrel.addrPos
      (by omega) (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  obtain ⟨st2a, stP, halloc2, hstore2, hcast2, hvP, hnidP, hnaP, hposP, hload2, hpres2, hpb2⟩ :=
    alloc_store_ptr_const stackPtrTy (.pointer stackPtrTy b.stackAddr) rfl hv1 hpos1
      (by omega) (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  rw [hnid1] at halloc2 hstore2 hcast2 hload2
  have hnidP_eq : stP.nextId = st.nextId + 2 := by omega
  have hnaP_le : stP.nextAddress ≤ st.nextAddress + 32 := by omega
  have hpb0P : PreservesHeapBounds st stP := preservesHeapBounds_trans hpb1 hpb2
  have hpres0P : CallerHeapUnchanged st stP := fun id hid => by
    rw [hpres2 id (by omega), hpres1 id hid]
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpres0P _ hregs_lt)
  have hload1_P : Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
      .ok (.pointer regsPtrTy b.regsAddr) := by
    rw [load_eq_of_lookup' (hpres2 st.nextId (by omega))]; exact hload1
  have hepSpP : Memory.elementPointer stP (.pointer regsPtrTy b.regsAddr) 1 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
    regs_elementPointer hvP hregsP (by decide)
  have hloadSpP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) =
      .ok (u64Val e.stack.val.length) := by
    rw [load_eq_of_lookup' (hpres0P _ hregs_lt)]; simpa [regPtr, regSp, hroff, u64Val] using hrel.spEq
  let e15 : MemoryAir.Env := (Control.Env.set (fun _ => none) 0 (u8Val op))
    |>.set 1 (.pointer regsPtrTy b.regsAddr) |>.set 2 (.pointer stackPtrTy b.stackAddr)
    |>.set 3 (.pointer memPtrTy b.memAddr) |>.set 4 (.pointer roBytePtrTy b.codeAddr)
    |>.set 5 (.pointer roBytePtrTy b.calldataAddr) |>.set 6 (.pointer roBytePtrTy b.returndataAddr)
    |>.set 7 (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩) |>.set 8 (.scalar .unit)
    |>.set 9 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
    |>.set 10 (.pointer (.pointer true false stackPtrTy) ⟨st.nextId + 1, 0⟩) |>.set 11 (.scalar .unit)
    |>.set 12 (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩)
    |>.set 13 (.pointer regsPtrTy b.regsAddr)
    |>.set 14 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)
    |>.set 15 (u64Val e.stack.val.length)
  have run_prol : ∀ (tail) (last : Execution),
      fn_stepDataOps.body =
        (.bind 0 u8Ty (.memory (.argument 0)) <|
         .bind 1 regsPtrTy (.memory (.argument 1)) <|
         .bind 2 stackPtrTy (.memory (.argument 2)) <|
         .bind 3 memPtrTy (.memory (.argument 3)) <|
         .bind 4 roBytePtrTy (.memory (.argument 4)) <|
         .bind 5 roBytePtrTy (.memory (.argument 5)) <|
         .bind 6 roBytePtrTy (.memory (.argument 6)) <|
         .bind 7 (.pointer true false regsPtrTy) (.memory (.alloc regsPtrTy)) <|
         .bind 8 (.scalar .unit) (.memory (.store (.local 7) (.local 1))) <|
         .bind 9 (.pointer false false regsPtrTy) (.memory (.pointerCast (.pointer false false regsPtrTy) (.local 7))) <|
         .bind 10 (.pointer true false stackPtrTy) (.memory (.alloc stackPtrTy)) <|
         .bind 11 (.scalar .unit) (.memory (.store (.local 10) (.local 2))) <|
         .bind 12 (.pointer false false stackPtrTy) (.memory (.pointerCast (.pointer false false stackPtrTy) (.local 10))) <|
         .bind 13 regsPtrTy (.memory (.load (.local 9))) <|
         .bind 14 (.pointer true false u64Ty) (.memory (.elementPointer (.local 13) (.constant (.scalar (.int false 64 1))))) <|
         .bind 15 u64Ty (.memory (.load (.local 14))) tail) →
      Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨tail, e15, stP, []⟩⟩, [], .reuse⟩) last →
      Steps Generated.functions (start Generated.functions FunctionId.fn_stepDataOps args st .reuse) last := by
    intro tail last hbody htail
    rw [hstart, hbody]
    apply mc_bind (prim_argument_eval (args := args) (idx := 0) (v := u8Val op) rfl (u8_val_valid hop_lt256)) (u8_val_hasType hop_lt256)
    apply mc_bind (prim_argument_eval (args := args) (idx := 1) (v := .pointer regsPtrTy b.regsAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 2) (v := .pointer stackPtrTy b.stackAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 3) (v := .pointer memPtrTy b.memAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 4) (v := .pointer roBytePtrTy b.codeAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 5) (v := .pointer roBytePtrTy b.calldataAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 6) (v := .pointer roBytePtrTy b.returndataAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 7 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore1) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast1) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval halloc2) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 10 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore2) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hload1_P) (ptr_val_hasType _ _ _ _)
    apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 13 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSpP) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 14 _) (ptr_val_valid _ _ _ _)) hloadSpP) (u64_val_hasType hsp_lt64)
    exact htail
  -- Helper: finish when block 16 is taken (op ∈ {54, 56, 61})
  have take_size : ∀ (eB : MemoryAir.Env) (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)),
      op = 54 ∨ op = 56 ∨ op = 61 →
      eB 0 = some (u8Val op) → eB 1 = some (.pointer regsPtrTy b.regsAddr) →
      eB 9 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) →
      eB 12 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) →
      eB 15 = some (u64Val e.stack.val.length) →
      ∃ status after,
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
            .block 28 (.scalar .unit) (
              .bind 29 (.scalar .bool) (.call FunctionId.fn_chargeGas [(.local 1), (.constant (.scalar (.int false 64 (2))))]) <|
              .bind 30 (.scalar .bool) (.memory (.booleanNot (.local 29))) <|
              .branch (.local 30) ((.ret (.constant (.scalar (.int false 8 (4)))))) ((.jump 28 (.constant (.scalar .unit))))) <|
            .block 34 (.scalar .unit) (
              .bind 35 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 15) (.constant (.int false 64 (1024)))))) <|
              .branch (.local 35)
                (.bind 36 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (6))))]) <| (.ret (.local 36)))
                ((.jump 34 (.constant (.scalar .unit))))) <|
            .bind 40 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 15)))) <|
            .bind 41 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 12))) <|
            .bind 42 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 41) (.local 40))) <|
            .block 43 (.scalar (.int false 256)) (
              .bind 15800 (.scalar .bool) (.memory (.scalar (.inRanges (.local 0) [((54), (54))]))) <|
              .branch (.local 15800)
                (.bind 44 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                 .bind 45 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 44) (.constant (.scalar (.int false 64 (6)))))) <|
                 .bind 46 (.scalar (.int false 64)) (.memory (.load (.local 45))) <|
                 .bind 47 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 46)))) <| (.jump 43 (.local 47)))
                (.bind 15801 (.scalar .bool) (.memory (.scalar (.inRanges (.local 0) [((56), (56))]))) <|
                 .branch (.local 15801)
                   (.bind 49 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                    .bind 50 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 49) (.constant (.scalar (.int false 64 (5)))))) <|
                    .bind 51 (.scalar (.int false 64)) (.memory (.load (.local 50))) <|
                    .bind 52 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 51)))) <| (.jump 43 (.local 52)))
                   (.bind 54 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
                    .bind 55 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 54) (.constant (.scalar (.int false 64 (7)))))) <|
                    .bind 56 (.scalar (.int false 64)) (.memory (.load (.local 55))) <|
                    .bind 57 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 56)))) <| (.jump 43 (.local 57))))) <|
            .bind 60 (.scalar .unit) (.memory (.store (.local 42) (.local 43))) <|
            .bind 61 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
            .bind 62 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 61) (.constant (.scalar (.int false 64 (1)))))) <|
            .bind 63 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 15) (.constant (.int false 64 (1)))))) <|
            .bind 64 (.scalar .unit) (.memory (.store (.local 62) (.local 63))) <|
            .bind 65 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 9))) <|
            .bind 66 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 65) (.constant (.scalar (.int false 64 (0)))))) <|
            .bind 67 (.scalar (.int false 64)) (.memory (.load (.local 66))) <|
            .bind 68 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 67) (.constant (.int false 64 (1)))))) <|
            .bind 69 (.scalar .unit) (.memory (.store (.local 66) (.local 68))) <|
            (.ret (.constant (.scalar (.int false 8 (0)))))), eB, stP, frames⟩⟩, [], .reuse⟩)
          (.finished (.ok (u8Val status)) after) ∧
        StepOutcomeRel st after b status e 3072 := fun eB frames hsz h0 h1 h9 h12 h15 =>
    stepDataOps_size_core st stP b e op args eB frames st.nextId (st.nextId + 1)
      hrel hpc hop hsz hvP hposP hnidP_eq hnaP_le rfl rfl hpb0P hpres0P hload1_P hload2 h0 h1 h9 h12 h15
  rcases hrange with rfl | rfl | rfl | rfl | rfl | rfl | rfl
  · -- op = 53 (CALLDATALOAD)
    let e74 := ((((((e15.set 17 (.scalar (.bool false))).set 20 (.scalar (.bool false))).set
      18 (.scalar (.bool false))).set 25 (.scalar (.bool false))).set 23 (.scalar (.bool false))).set
      16 (.scalar .unit)).set 74 (.scalar (.bool true))
    obtain ⟨status, after, hst, hout⟩ :=
      stepDataOps_calldataload_core st stP b e args e74 _ st.nextId (st.nextId + 1)
        hrel hpc hop.symm hvP hposP hnidP_eq hnaP_le rfl rfl hpb0P hpres0P hload1_P hload2
        (by simp [e74, e15, env_set_ne, env_set_self]) (by simp [e74, e15, env_set_ne, env_set_self])
        (by simp [e74, e15, env_set_ne, env_set_self]) (by simp [e74, e15, env_set_ne, env_set_self])
        (by simp [e74, e15, env_set_ne, env_set_self])
    refine ⟨status, after, ?_, hout⟩
    apply run_prol _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 54 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 56 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 20 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 18 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 61 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 23 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 53 < 256))) (by decide)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 74 _) (bool_val_valid true))
    exact hst
  · -- op = 54 (CALLDATASIZE)
    let eB := ((e15.set 17 (.scalar (.bool true))).set 18 (.scalar (.bool true))).set 23 (.scalar (.bool true))
    obtain ⟨status, after, hst, hout⟩ := take_size eB _ (.inl rfl)
      (by simp [eB, e15, env_set_ne, env_set_self]) (by simp [eB, e15, env_set_ne, env_set_self])
      (by simp [eB, e15, env_set_ne, env_set_self]) (by simp [eB, e15, env_set_ne, env_set_self])
      (by simp [eB, e15, env_set_ne, env_set_self])
    refine ⟨status, after, ?_, hout⟩
    apply run_prol _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 54 < 256))) (by decide)) (bool_val_hasType true)
    apply mc_block; apply mc_branch_true (ref_local_eval (env_set_self _ 17 _) (bool_val_valid true))
    apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
    apply mc_block; apply mc_branch_true (ref_local_eval (env_set_self _ 18 _) (bool_val_valid true))
    apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 23 _) (bool_val_valid true))
    exact hst
  · -- op = 55 (CALLDATACOPY)
    let eC := (((((((e15.set 17 (.scalar (.bool false))).set 20 (.scalar (.bool false))).set
      18 (.scalar (.bool false))).set 25 (.scalar (.bool false))).set 23 (.scalar (.bool false))).set
      16 (.scalar .unit)).set 74 (.scalar (.bool false))).set 73 (.scalar .unit)
    obtain ⟨status, after, hst, hout⟩ :=
      stepDataOps_copy_core st stP b e 55 args eC st.nextId (st.nextId + 1)
        hrel hpc hop (.inl rfl) hvP hposP hnidP_eq hnaP_le rfl rfl hpb0P hpres0P hload1_P hload2
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self])
    refine ⟨status, after, ?_, hout⟩
    apply run_prol _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 54 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 56 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 20 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 18 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 61 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 23 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 53 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 74 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact hst
  · -- op = 56 (CODESIZE)
    let eB := (((e15.set 17 (.scalar (.bool false))).set 20 (.scalar (.bool true))).set 18 (.scalar (.bool true))).set 23 (.scalar (.bool true))
    obtain ⟨status, after, hst, hout⟩ := take_size eB _ (.inr (.inl rfl))
      (by simp [eB, e15, env_set_ne, env_set_self]) (by simp [eB, e15, env_set_ne, env_set_self])
      (by simp [eB, e15, env_set_ne, env_set_self]) (by simp [eB, e15, env_set_ne, env_set_self])
      (by simp [eB, e15, env_set_ne, env_set_self])
    refine ⟨status, after, ?_, hout⟩
    apply run_prol _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 54 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 56 < 256))) (by decide)) (bool_val_hasType true)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 20 _) (bool_val_valid true)) (bool_val_hasType true)
    apply mc_block; apply mc_branch_true (ref_local_eval (env_set_self _ 18 _) (bool_val_valid true))
    apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 23 _) (bool_val_valid true))
    exact hst
  · -- op = 57 (CODECOPY)
    let eC := (((((((e15.set 17 (.scalar (.bool false))).set 20 (.scalar (.bool false))).set
      18 (.scalar (.bool false))).set 25 (.scalar (.bool false))).set 23 (.scalar (.bool false))).set
      16 (.scalar .unit)).set 74 (.scalar (.bool false))).set 73 (.scalar .unit)
    obtain ⟨status, after, hst, hout⟩ :=
      stepDataOps_copy_core st stP b e 57 args eC st.nextId (st.nextId + 1)
        hrel hpc hop (.inr (.inl rfl)) hvP hposP hnidP_eq hnaP_le rfl rfl hpb0P hpres0P hload1_P hload2
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self])
    refine ⟨status, after, ?_, hout⟩
    apply run_prol _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 54 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 56 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 20 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 18 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 61 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 23 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 53 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 74 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact hst
  · -- op = 61 (RETURNDATASIZE)
    let eB := ((((e15.set 17 (.scalar (.bool false))).set 20 (.scalar (.bool false))).set 18 (.scalar (.bool false))).set 25 (.scalar (.bool true))).set 23 (.scalar (.bool true))
    obtain ⟨status, after, hst, hout⟩ := take_size eB _ (.inr (.inr rfl))
      (by simp [eB, e15, env_set_ne, env_set_self]) (by simp [eB, e15, env_set_ne, env_set_self])
      (by simp [eB, e15, env_set_ne, env_set_self]) (by simp [eB, e15, env_set_ne, env_set_self])
      (by simp [eB, e15, env_set_ne, env_set_self])
    refine ⟨status, after, ?_, hout⟩
    apply run_prol _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 54 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 56 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 20 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 18 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 61 < 256))) (by decide)) (bool_val_hasType true)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 25 _) (bool_val_valid true)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 23 _) (bool_val_valid true))
    exact hst
  · -- op = 62 (RETURNDATACOPY)
    let eC := (((((((e15.set 17 (.scalar (.bool false))).set 20 (.scalar (.bool false))).set
      18 (.scalar (.bool false))).set 25 (.scalar (.bool false))).set 23 (.scalar (.bool false))).set
      16 (.scalar .unit)).set 74 (.scalar (.bool false))).set 73 (.scalar .unit)
    obtain ⟨status, after, hst, hout⟩ :=
      stepDataOps_copy_core st stP b e 62 args eC st.nextId (st.nextId + 1)
        hrel hpc hop (.inr (.inr rfl)) hvP hposP hnidP_eq hnaP_le rfl rfl hpb0P hpres0P hload1_P hload2
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self]) (by simp [eC, e15, env_set_ne, env_set_self])
        (by simp [eC, e15, env_set_ne, env_set_self])
    refine ⟨status, after, ?_, hout⟩
    apply run_prol _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 54 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 56 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 20 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_block; apply mc_branch_false (ref_local_eval (env_set_self _ 18 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 61 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 23 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq) (scalar_ref_local_eval (scalarEnv_of_env (by simp [e15, env_set_ne, env_set_self, u8Val])) (u8_scalar_valid hop_lt256)) (scalar_ref_const_eval (u8_scalar_valid (by decide : 53 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 74 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact hst

end GuillotineEthLib.StepDataOps
