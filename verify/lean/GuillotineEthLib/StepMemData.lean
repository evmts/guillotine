import GuillotineEthLib.StepMemHelpers
import GuillotineEthLib.StepCtrl

/-!
# Memory & Data Opcode Refinement (`fn_stepMcopy`, `fn_stepMemory`, `fn_stepDataOps`)

Proves that the Zean-lifted Zig 0.17.1 memory and buffer-copy dispatchers in
`GuillotineZean.EvmStep.Generated`:

- `FunctionId.fn_stepMcopy` (id 20): `MCOPY` (`0x5e`)
- `FunctionId.fn_stepMemory` (id 21): `MLOAD` (`0x51`), `MSTORE` (`0x52`),
  `MSTORE8` (`0x53`), `MCOPY` (`0x5e`), `RETURN` (`0xf3`), `REVERT` (`0xfd`)
- `FunctionId.fn_stepDataOps` (id 23): `CALLDATALOAD` (`0x35`), `CALLDATASIZE` (`0x36`),
  `CALLDATACOPY` (`0x37`), `CODESIZE` (`0x38`), `CODECOPY` (`0x39`),
  `RETURNDATASIZE` (`0x3d`), `RETURNDATACOPY` (`0x3e`)

directly refine `EthLib.Execution.Evm.step .fusaka` via `StepOutcomeRel`.
Zero `sorry`, zero custom axioms.
-/

namespace GuillotineEthLib.StepMemData

open Compiler.ZigAir
open Compiler.ZigAir.Memory
open Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.EvmStep
open GuillotineZean.EvmStep.Generated
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.WordOpsClz
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepPureOpsA
open GuillotineEthLib.StepArithCmp
open GuillotineEthLib.StepStackCtrl
open GuillotineEthLib.StepStack
open GuillotineEthLib.StepCtrl
open GuillotineEthLib.StepMemHelpers
open EthLib.Base (U256 bytesToNat byteAt)
open EthLib.Execution.Evm

/-! ## Pure EthLib & `FrameRel` helpers for memory/data instructions -/

theorem ethlib_step_of_returnOp {e : Evm .fusaka Nat} {op : Op}
    {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (hpc : e.pc < e.code.size)
    (hop : Op.ofByte .fusaka (byteAt e.code e.pc) = some op)
    (hso : stackOnlyStep (Meter := Nat) .fusaka op = none)
    (hcf : controlFlowStep (fork := .fusaka) (Meter := Nat) op = none)
    (hmd : memoryDataStep (fork := .fusaka) (Meter := Nat) op = none)
    (hret : returnOpStep .fusaka (Meter := Nat) op = some run) :
    EthLib.Execution.Evm.step .fusaka e = .next <$> run e :=
  ethlib_step_of_instruction hpc hop (by
    unfold instruction
    simp [hso, hcf, hmd, hret, HOrElse.hOrElse, OrElse.orElse, Option.orElse])

theorem ethlib_chargeGasAndMemory_nat (e : Evm .fusaka Nat) (baseCost : Nat) (ranges : List (U256 × U256)) :
    chargeGasAndMemory e baseCost ranges =
      let growth := extendMemory e.memory.size ranges
      if baseCost + growth.cost ≤ e.gas then
        .ok { e with gas := e.gas - (baseCost + growth.cost), memory := memoryExtend e.memory growth.expandBy }
      else .error .outOfGas := by
  unfold chargeGasAndMemory
  dsimp only
  rw [ethlib_chargeGas_nat]
  by_cases h : baseCost + (extendMemory e.memory.size ranges).cost ≤ e.gas <;>
    simp [h, bind, Except.bind, pure, Except.pure]

theorem loadWord_memoryReadBytes_eq (mem : ByteArray) (start n : Nat) (hfit : start + n ≤ mem.size) :
    loadWord (memoryReadBytes mem start n) 0 n = loadWord mem start n := by
  unfold loadWord
  congr 2
  unfold bufferRead
  apply List.map_congr_left
  intro i hi
  simp only [List.mem_range] at hi
  rw [Nat.zero_add, byteAt_memoryReadBytes mem start n i hfit hi]

theorem bytesToNat_replicate_zero (n : Nat) :
    bytesToNat (List.replicate n (0 : UInt8)) = 0 := by
  induction n with
  | zero => rfl
  | succ k ih =>
    simpa [bytesToNat, List.replicate_succ] using ih

theorem loadWord_ge_size_eq_zero (data : ByteArray) (start n : Nat) (hge : data.size ≤ start) :
    loadWord data start n = 0 := by
  unfold loadWord
  have hbuf : bufferRead data start n = List.replicate n (0 : UInt8) := by
    apply List.ext_getElem
    · simp [bufferRead]
    · intro i h1 h2
      simp only [bufferRead, List.getElem_map, List.getElem_range, List.getElem_replicate]
      have hnotlt : ¬ start + i < data.size := by omega
      simp [byteAt, hnotlt]
  rw [hbuf, bytesToNat_replicate_zero]
  rfl

theorem byteRegion_shrink_ro {st : State} {addr : Address} {cap len : Nat}
    (hreg : ByteArray.Region st ⟨addr, cap⟩ true) (hle : len ≤ cap) :
    ByteArray.Region st ⟨addr, len⟩ false := by
  obtain ⟨layout, cell, hlu, hlay, _, hoff, hfit, hdec⟩ := hreg
  refine ⟨layout, cell, hlu, hlay, by simp, hoff, ?_, ?_⟩
  · dsimp only at hfit ⊢; omega
  · intro i hi; dsimp only at hi hdec ⊢; exact hdec i (by omega)

theorem pointerCast_ro_mem {st : State} {addr : Address} {cap : Nat}
    (hv : st.valid = true) (hreg : ByteArray.Region st ⟨addr, cap⟩ true) :
    Memory.pointerCast st roBytePtrTy (.pointer memPtrTy addr) = .ok (.pointer roBytePtrTy addr) := by
  obtain ⟨layout, cell, hlu, hlay, _, hoff, _, _⟩ := hreg
  dsimp only at hlu hoff
  obtain ⟨_, hbasePos, lay2, hlay2, _, hbaseLe, hlim⟩ := Memory.valid_lookup st addr.allocation cell hv hlu
  have hlayEq : lay2 = layout := Option.some.inj (hlay2.symm.trans hlay)
  subst hlayEq
  have hacc : Memory.access st addr ⟨0, 1⟩ false = .ok cell := by
    unfold Memory.access
    simp [hlu, hlay, Nat.mod_one, show ¬ lay2.bytes < addr.offset by omega,
      show cell.base ≠ 0 by omega, show cell.base + lay2.bytes ≤ Memory.addressLimit by omega,
      show cell.base + addr.offset < Memory.addressLimit by omega]
  unfold Memory.pointerCast
  simp [roBytePtrTy, u8Ty, pointerCompatible, Ty.layout, hacc, bind, Except.bind]

theorem frameRel_of_unchanged {st after : State} {b : FrameBuffers} {e : Evm .fusaka Nat} {H : Nat}
    (hrel : FrameRel st b e H)
    (hv : after.valid = true) (hpos : 0 < after.nextAddress)
    (hna : after.nextAddress ≤ max 8 st.nextAddress)
    (hunch : CallerHeapUnchanged st after)
    (hH : H ≤ 4096 := by decide) :
    FrameRel after b e H := by
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := by
    simpa using byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hcode_lt := byteRegion_alloc_lt hrel.stateValid hrel.codeReg
  have hjd_lt := byteRegion_alloc_lt hrel.stateValid hrel.jdReg
  have hcd_lt := byteRegion_alloc_lt hrel.stateValid hrel.calldataReg
  have hrd_lt := byteRegion_alloc_lt hrel.stateValid hrel.returndataReg
  have hhead : after.nextAddress + H < Memory.addressLimit := by
    have := hrel.addrHeadroom
    have hlim : Memory.addressLimit = 2 ^ 64 := rfl
    omega
  refine {
    stateValid := hv
    addrPos := hpos
    addrHeadroom := hhead
    running := hrel.running
    noError := hrel.noError
    noOutput := hrel.noOutput
    pcBound := hrel.pcBound
    gasBound := hrel.gasBound
    memAligned := hrel.memAligned
    memLeCap := hrel.memLeCap
    memCapAligned := hrel.memCapAligned
    memCapLimit := hrel.memCapLimit
    codeBound := hrel.codeBound
    calldataBound := hrel.calldataBound
    returndataBound := hrel.returndataBound
    regsReg := regsRegion_of_lookup_eq hrel.regsReg (hunch _ hregs_lt)
    stackReg := stackRegion_of_lookup_eq hrel.stackReg (hunch _ hstack_lt)
    memReg := byteRegion_of_lookup_eq hrel.memReg (hunch _ hmem_lt)
    codeReg := byteRegion_of_lookup_eq hrel.codeReg (hunch _ hcode_lt)
    jdReg := byteRegion_of_lookup_eq hrel.jdReg (hunch _ hjd_lt)
    calldataReg := byteRegion_of_lookup_eq hrel.calldataReg (hunch _ hcd_lt)
    returndataReg := byteRegion_of_lookup_eq hrel.returndataReg (hunch _ hrd_lt)
    regsStackDisj := hrel.regsStackDisj
    regsMemDisj := hrel.regsMemDisj
    stackMemDisj := hrel.stackMemDisj
    regsReadonlyDisj := hrel.regsReadonlyDisj
    stackReadonlyDisj := hrel.stackReadonlyDisj
    memReadonlyDisj := hrel.memReadonlyDisj
    pcEq := by rw [regPtr, load_eq_of_lookup' (hunch _ hregs_lt)]; exact hrel.pcEq
    spEq := by rw [regPtr, load_eq_of_lookup' (hunch _ hregs_lt)]; exact hrel.spEq
    gasEq := by rw [regPtr, load_eq_of_lookup' (hunch _ hregs_lt)]; exact hrel.gasEq
    memLenEq := by rw [regPtr, load_eq_of_lookup' (hunch _ hregs_lt)]; exact hrel.memLenEq
    memCapEq := by rw [regPtr, load_eq_of_lookup' (hunch _ hregs_lt)]; exact hrel.memCapEq
    codeLenEq := by rw [regPtr, load_eq_of_lookup' (hunch _ hregs_lt)]; exact hrel.codeLenEq
    calldataLenEq := by rw [regPtr, load_eq_of_lookup' (hunch _ hregs_lt)]; exact hrel.calldataLenEq
    returndataLenEq := by rw [regPtr, load_eq_of_lookup' (hunch _ hregs_lt)]; exact hrel.returndataLenEq
    stackEq := fun i hi => by rw [stackPtr, load_eq_of_lookup' (hunch _ hstack_lt)]; exact hrel.stackEq i hi
    memEq := fun i hi => by rw [memBytePtr, load_eq_of_lookup' (hunch _ hmem_lt)]; exact hrel.memEq i hi
    codeEq := fun i hi => by rw [codeBytePtr, load_eq_of_lookup' (hunch _ hcode_lt)]; exact hrel.codeEq i hi
    jdEq := fun i hi => by rw [jdBytePtr, load_eq_of_lookup' (hunch _ hjd_lt)]; exact hrel.jdEq i hi
    jdConsistent := hrel.jdConsistent
    calldataEq := fun i hi => by rw [calldataBytePtr, load_eq_of_lookup' (hunch _ hcd_lt)]; exact hrel.calldataEq i hi
    returndataEq := fun i hi => by rw [returndataBytePtr, load_eq_of_lookup' (hunch _ hrd_lt)]; exact hrel.returndataEq i hi
  }

theorem frameRel_of_regs_stack_mem_update {st stEnd : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {newStack : Stack} {newMem : ByteArray} {newGas newPc H : Nat}
    (hrel : FrameRel st b e H)
    (hvalEnd : stEnd.valid = true)
    (hbEnd : HeapBoundedBy stEnd.heap st.nextId st.nextAddress)
    (hregsEnd : RegsRegion stEnd b.regsAddr)
    (hstackEnd : StackRegion stEnd b.stackAddr)
    (hmemEnd : ByteArray.Region stEnd ⟨b.memAddr, b.memCap⟩ true)
    (hmemLeCap : newMem.size ≤ b.memCap)
    (hmemAlign : newMem.size % 32 = 0)
    (hpcBound : newPc < 2 ^ 32) (hgasBound : newGas < 2 ^ 64)
    (hotherAlloc : ∀ id < st.nextId, id ≠ b.regsAddr.allocation →
      id ≠ b.stackAddr.allocation → id ≠ b.memAddr.allocation →
      stEnd.heap.lookup id = st.heap.lookup id)
    (hpcEq : Memory.load stEnd (regPtr b regPc) = .ok (u64Val newPc))
    (hspEq : Memory.load stEnd (regPtr b regSp) = .ok (u64Val newStack.val.length))
    (hgasEq : Memory.load stEnd (regPtr b regGas) = .ok (u64Val newGas))
    (hmemLenEq : Memory.load stEnd (regPtr b regMemLen) = .ok (u64Val newMem.size))
    (hmemCapEq : Memory.load stEnd (regPtr b regMemCap) = .ok (u64Val b.memCap))
    (hcodeLenEq : Memory.load stEnd (regPtr b regCodeLen) = .ok (u64Val e.code.size))
    (hcdLenEq : Memory.load stEnd (regPtr b regCalldataLen) = .ok (u64Val e.message.data.size))
    (hrdLenEq : Memory.load stEnd (regPtr b regReturndataLen) = .ok (u64Val e.returnData.size))
    (hstackEq : ∀ i (hi : i < newStack.val.length),
      Memory.load stEnd (stackPtr b (newStack.val.length - 1 - i)) = .ok (u256Val (newStack.val[i]'hi)))
    (hmemEq : ∀ i, i < newMem.size →
      Memory.load stEnd (memBytePtr b i) = .ok (u8Val (byteAt newMem i).toNat))
    (hH : H ≤ 4096 := by decide) :
    FrameRel (Memory.cleanupReusing st.nextId stEnd) b
      { e with stack := newStack, memory := newMem, gas := newGas, pc := newPc } H := by
  let after := Memory.cleanupReusing st.nextId stEnd
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := by
    simpa using byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hcode_lt := byteRegion_alloc_lt hrel.stateValid hrel.codeReg
  have hjd_lt := byteRegion_alloc_lt hrel.stateValid hrel.jdReg
  have hcd_lt := byteRegion_alloc_lt hrel.stateValid hrel.calldataReg
  have hrd_lt := byteRegion_alloc_lt hrel.stateValid hrel.returndataReg
  have hlu_regs : after.heap.lookup b.regsAddr.allocation = stEnd.heap.lookup b.regsAddr.allocation :=
    cleanupReusing_lookup_lt stEnd st.nextId _ hregs_lt
  have hlu_stack : after.heap.lookup b.stackAddr.allocation = stEnd.heap.lookup b.stackAddr.allocation :=
    cleanupReusing_lookup_lt stEnd st.nextId _ hstack_lt
  have hlu_mem : after.heap.lookup b.memAddr.allocation = stEnd.heap.lookup b.memAddr.allocation :=
    cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt
  have hlu_code : after.heap.lookup b.codeAddr.allocation = st.heap.lookup b.codeAddr.allocation :=
    (cleanupReusing_lookup_lt stEnd st.nextId _ hcode_lt).trans
      (hotherAlloc _ hcode_lt (Ne.symm hrel.regsReadonlyDisj.1) (Ne.symm hrel.stackReadonlyDisj.1)
        (Ne.symm hrel.memReadonlyDisj.1))
  have hlu_jd : after.heap.lookup b.validJdAddr.allocation = st.heap.lookup b.validJdAddr.allocation :=
    (cleanupReusing_lookup_lt stEnd st.nextId _ hjd_lt).trans
      (hotherAlloc _ hjd_lt (Ne.symm hrel.regsReadonlyDisj.2.1) (Ne.symm hrel.stackReadonlyDisj.2.1)
        (Ne.symm hrel.memReadonlyDisj.2.1))
  have hlu_cd : after.heap.lookup b.calldataAddr.allocation = st.heap.lookup b.calldataAddr.allocation :=
    (cleanupReusing_lookup_lt stEnd st.nextId _ hcd_lt).trans
      (hotherAlloc _ hcd_lt (Ne.symm hrel.regsReadonlyDisj.2.2.1) (Ne.symm hrel.stackReadonlyDisj.2.2.1)
        (Ne.symm hrel.memReadonlyDisj.2.2.1))
  have hlu_rd : after.heap.lookup b.returndataAddr.allocation = st.heap.lookup b.returndataAddr.allocation :=
    (cleanupReusing_lookup_lt stEnd st.nextId _ hrd_lt).trans
      (hotherAlloc _ hrd_lt (Ne.symm hrel.regsReadonlyDisj.2.2.2) (Ne.symm hrel.stackReadonlyDisj.2.2.2)
        (Ne.symm hrel.memReadonlyDisj.2.2.2))
  have hna_le : after.nextAddress ≤ max 8 st.nextAddress := cleanupReusing_nextAddress_le hbEnd
  have hhead : after.nextAddress + H < Memory.addressLimit := by
    have := hrel.addrHeadroom
    have hlim : Memory.addressLimit = 2 ^ 64 := rfl
    omega
  refine {
    stateValid := cleanupReusing_valid stEnd st.nextId hvalEnd
    addrPos := cleanupReusing_nextAddress_pos st.nextId stEnd
    addrHeadroom := hhead
    running := hrel.running
    noError := hrel.noError
    noOutput := hrel.noOutput
    pcBound := hpcBound
    gasBound := hgasBound
    memAligned := hmemAlign
    memLeCap := hmemLeCap
    memCapAligned := hrel.memCapAligned
    memCapLimit := hrel.memCapLimit
    codeBound := hrel.codeBound
    calldataBound := hrel.calldataBound
    returndataBound := hrel.returndataBound
    regsReg := regsRegion_of_lookup_eq hregsEnd hlu_regs
    stackReg := stackRegion_of_lookup_eq hstackEnd hlu_stack
    memReg := byteRegion_of_lookup_eq hmemEnd hlu_mem
    codeReg := byteRegion_of_lookup_eq hrel.codeReg hlu_code
    jdReg := byteRegion_of_lookup_eq hrel.jdReg hlu_jd
    calldataReg := byteRegion_of_lookup_eq hrel.calldataReg hlu_cd
    returndataReg := byteRegion_of_lookup_eq hrel.returndataReg hlu_rd
    regsStackDisj := hrel.regsStackDisj
    regsMemDisj := hrel.regsMemDisj
    stackMemDisj := hrel.stackMemDisj
    regsReadonlyDisj := hrel.regsReadonlyDisj
    stackReadonlyDisj := hrel.stackReadonlyDisj
    memReadonlyDisj := hrel.memReadonlyDisj
    pcEq := by rw [regPtr, load_eq_of_lookup' hlu_regs]; exact hpcEq
    spEq := by rw [regPtr, load_eq_of_lookup' hlu_regs]; exact hspEq
    gasEq := by rw [regPtr, load_eq_of_lookup' hlu_regs]; exact hgasEq
    memLenEq := by rw [regPtr, load_eq_of_lookup' hlu_regs]; exact hmemLenEq
    memCapEq := by rw [regPtr, load_eq_of_lookup' hlu_regs]; exact hmemCapEq
    codeLenEq := by rw [regPtr, load_eq_of_lookup' hlu_regs]; exact hcodeLenEq
    calldataLenEq := by rw [regPtr, load_eq_of_lookup' hlu_regs]; exact hcdLenEq
    returndataLenEq := by rw [regPtr, load_eq_of_lookup' hlu_regs]; exact hrdLenEq
    stackEq := fun i hi => by rw [stackPtr, load_eq_of_lookup' hlu_stack]; exact hstackEq i hi
    memEq := fun i hi => by rw [memBytePtr, load_eq_of_lookup' hlu_mem]; exact hmemEq i hi
    codeEq := fun i hi => by rw [codeBytePtr, load_eq_of_lookup' hlu_code]; exact hrel.codeEq i hi
    jdEq := fun i hi => by rw [jdBytePtr, load_eq_of_lookup' hlu_jd]; exact hrel.jdEq i hi
    jdConsistent := hrel.jdConsistent
    calldataEq := fun i hi => by rw [calldataBytePtr, load_eq_of_lookup' hlu_cd]; exact hrel.calldataEq i hi
    returndataEq := fun i hi => by rw [returndataBytePtr, load_eq_of_lookup' hlu_rd]; exact hrel.returndataEq i hi
  }

theorem ceil32_ge_self (n : Nat) : n ≤ ceil32 n := by
  unfold ceil32 WORD_BYTES
  split <;> omega

theorem ceil32_of_mod_zero {n : Nat} (h : n % 32 = 0) : ceil32 n = n := by
  unfold ceil32 WORD_BYTES
  simp [h]

theorem extendMemory_single_gt_cap {cur cap : Nat} {off sz : U256}
    (hmod : cur % 32 = 0) (hle : cur ≤ cap) (hsz : sz ≠ 0) (hgt : cap < off.toNat + sz.toNat) :
    cap < cur + (extendMemory cur [(off, sz)]).expandBy := by
  have hcb : ceil32 cur = cur := ceil32_of_mod_zero hmod
  have hca : off.toNat + sz.toNat ≤ ceil32 (off.toNat + sz.toNat) := ceil32_ge_self _
  have hlt : ¬ ceil32 (off.toNat + sz.toNat) ≤ cur := by omega
  simp only [extendMemory, hsz, ↓reduceIte, hcb, hlt]
  omega

theorem extendMemory_pair_gt_cap {cur cap : Nat} {src dst len : U256}
    (hmod : cur % 32 = 0) (hle : cur ≤ cap) (hlen : len ≠ 0)
    (hgt : cap < max dst.toNat src.toNat + len.toNat) :
    cap < cur + (extendMemory cur [(src, len), (dst, len)]).expandBy := by
  have hcb : ceil32 cur = cur := ceil32_of_mod_zero hmod
  have hcs : src.toNat + len.toNat ≤ ceil32 (src.toNat + len.toNat) := ceil32_ge_self _
  have hcd : dst.toNat + len.toNat ≤ ceil32 (dst.toNat + len.toNat) := ceil32_ge_self _
  have hceils_mod : ceil32 (src.toNat + len.toNat) % 32 = 0 := by
    unfold ceil32 WORD_BYTES; split <;> omega
  simp only [extendMemory, hlen, ↓reduceIte, hcb]
  by_cases hs : ceil32 (src.toNat + len.toNat) ≤ cur
  · simp only [hs, ↓reduceIte, hcb]
    have hgt_d : ¬ ceil32 (dst.toNat + len.toNat) ≤ cur := by omega
    simp only [hgt_d, ↓reduceIte]
    omega
  · simp only [hs, ↓reduceIte, ceil32_of_mod_zero hceils_mod]
    by_cases hd : ceil32 (dst.toNat + len.toNat) ≤ ceil32 (src.toNat + len.toNat)
    · simp only [hd, ↓reduceIte]
      omega
    · simp only [hd, ↓reduceIte]
      omega

theorem memNeedsGrowth_mcopy {e : Evm .fusaka Nat} {cap : Nat}
    (hpc : e.pc < e.code.size) (hop : (byteAt e.code e.pc).toNat = 94)
    (hmod : e.memory.size % 32 = 0) (hle : e.memory.size ≤ cap)
    (hsp : 3 ≤ e.stack.val.length)
    (hlen : e.stack.val[2]'(by omega) ≠ 0)
    (hgt : cap < max (e.stack.val[0]'(by omega)).toNat (e.stack.val[1]'(by omega)).toNat +
      (e.stack.val[2]'(by omega)).toNat) :
    MemNeedsGrowth e cap := by
  cases hs : e.stack.val with
  | nil => simp [hs] at hsp
  | cons a r1 =>
    cases r1 with
    | nil => simp [hs] at hsp
    | cons b r2 =>
      cases r2 with
      | nil => simp [hs] at hsp
      | cons c rest =>
        simp only [hs, List.getElem_cons_zero, List.getElem_cons_succ] at hlen hgt
        exact ⟨[(b, c), (a, c)], by simp [inKernelMemRanges, hpc, hop, hs],
          extendMemory_pair_gt_cap hmod hle hlen hgt⟩

theorem memNeedsGrowth_mload {e : Evm .fusaka Nat} {cap : Nat}
    (hpc : e.pc < e.code.size) (hop : (byteAt e.code e.pc).toNat = 81)
    (hmod : e.memory.size % 32 = 0) (hle : e.memory.size ≤ cap)
    (hsp : 1 ≤ e.stack.val.length)
    (hgt : cap < (e.stack.val[0]'(by omega)).toNat + (32 : U256).toNat) :
    MemNeedsGrowth e cap := by
  cases hs : e.stack.val with
  | nil => simp [hs] at hsp
  | cons a rest =>
    simp only [hs, List.getElem_cons_zero] at hgt
    exact ⟨[(a, 32)], by simp [inKernelMemRanges, hpc, hop, hs],
      extendMemory_single_gt_cap hmod hle (by decide) hgt⟩

theorem memNeedsGrowth_mstore {e : Evm .fusaka Nat} {cap : Nat}
    (hpc : e.pc < e.code.size) (hop : (byteAt e.code e.pc).toNat = 82)
    (hmod : e.memory.size % 32 = 0) (hle : e.memory.size ≤ cap)
    (hsp : 2 ≤ e.stack.val.length)
    (hgt : cap < (e.stack.val[0]'(by omega)).toNat + (32 : U256).toNat) :
    MemNeedsGrowth e cap := by
  cases hs : e.stack.val with
  | nil => simp [hs] at hsp
  | cons a r1 =>
    cases r1 with
    | nil => simp [hs] at hsp
    | cons b rest =>
      simp only [hs, List.getElem_cons_zero] at hgt
      exact ⟨[(a, 32)], by simp [inKernelMemRanges, hpc, hop, hs],
        extendMemory_single_gt_cap hmod hle (by decide) hgt⟩

theorem memNeedsGrowth_mstore8 {e : Evm .fusaka Nat} {cap : Nat}
    (hpc : e.pc < e.code.size) (hop : (byteAt e.code e.pc).toNat = 83)
    (hmod : e.memory.size % 32 = 0) (hle : e.memory.size ≤ cap)
    (hsp : 2 ≤ e.stack.val.length)
    (hgt : cap < (e.stack.val[0]'(by omega)).toNat + (1 : U256).toNat) :
    MemNeedsGrowth e cap := by
  cases hs : e.stack.val with
  | nil => simp [hs] at hsp
  | cons a r1 =>
    cases r1 with
    | nil => simp [hs] at hsp
    | cons b rest =>
      simp only [hs, List.getElem_cons_zero] at hgt
      exact ⟨[(a, 1)], by simp [inKernelMemRanges, hpc, hop, hs],
        extendMemory_single_gt_cap hmod hle (by decide) hgt⟩

theorem memNeedsGrowth_retrev {e : Evm .fusaka Nat} {cap : Nat}
    (hpc : e.pc < e.code.size)
    (hop : (byteAt e.code e.pc).toNat = 243 ∨ (byteAt e.code e.pc).toNat = 253)
    (hmod : e.memory.size % 32 = 0) (hle : e.memory.size ≤ cap)
    (hsp : 2 ≤ e.stack.val.length)
    (hsz : e.stack.val[1]'(by omega) ≠ 0)
    (hgt : cap < (e.stack.val[0]'(by omega)).toNat + (e.stack.val[1]'(by omega)).toNat) :
    MemNeedsGrowth e cap := by
  cases hs : e.stack.val with
  | nil => simp [hs] at hsp
  | cons a r1 =>
    cases r1 with
    | nil => simp [hs] at hsp
    | cons b rest =>
      simp only [hs, List.getElem_cons_zero, List.getElem_cons_succ] at hsz hgt
      rcases hop with h | h <;>
        exact ⟨[(a, b)], by simp [inKernelMemRanges, hpc, h, hs],
          extendMemory_single_gt_cap hmod hle hsz hgt⟩

theorem memNeedsGrowth_datacopy {e : Evm .fusaka Nat} {cap : Nat}
    (hpc : e.pc < e.code.size)
    (hop : (byteAt e.code e.pc).toNat = 55 ∨ (byteAt e.code e.pc).toNat = 57 ∨ (byteAt e.code e.pc).toNat = 62)
    (hmod : e.memory.size % 32 = 0) (hle : e.memory.size ≤ cap)
    (hsp : 3 ≤ e.stack.val.length)
    (hsz : e.stack.val[2]'(by omega) ≠ 0)
    (hgt : cap < (e.stack.val[0]'(by omega)).toNat + (e.stack.val[2]'(by omega)).toNat) :
    MemNeedsGrowth e cap := by
  cases hs : e.stack.val with
  | nil => simp [hs] at hsp
  | cons a r1 =>
    cases r1 with
    | nil => simp [hs] at hsp
    | cons b r2 =>
      cases r2 with
      | nil => simp [hs] at hsp
      | cons c rest =>
        simp only [hs, List.getElem_cons_zero, List.getElem_cons_succ] at hsz hgt
        rcases hop with h | h | h <;>
          exact ⟨[(a, c)], by simp [inKernelMemRanges, hpc, h, hs],
            extendMemory_single_gt_cap hmod hle hsz hgt⟩

theorem stepOutcomeRel_memCap {st after : State} {b : FrameBuffers} {e : Evm .fusaka Nat} {H : Nat}
    (hgrow : MemNeedsGrowth e b.memCap)
    (hrel : FrameRel after b e H) (hunch : CallerHeapUnchanged st after) :
    StepOutcomeRel st after b statusMemCapExceeded e H := by
  unfold StepOutcomeRel
  simp only [statusMemCapExceeded, statusRunning, statusStop, statusRet, statusRevert, statusHostOp]
  exact ⟨hgrow, hrel, hunch⟩

theorem stepOutcomeRel_return {st after : State} {b : FrameBuffers} {e e' : Evm .fusaka Nat}
    {off sz H : Nat}
    (hstep : EthLib.Execution.Evm.step .fusaka e = .ok (.next e'))
    (hrun : e'.running = false) (herr : e'.error = none)
    (hgas : Memory.load after (regPtr b regGas) = .ok (u64Val e'.gas))
    (hoff : Memory.load after (regPtr b regOutOffset) = .ok (u64Val off))
    (hsz : Memory.load after (regPtr b regOutSize) = .ok (u64Val sz))
    (hslice : MemSliceEq after b off sz e'.output) :
    StepOutcomeRel st after b statusRet e H := by
  unfold StepOutcomeRel
  simp only [statusRet, statusRunning, statusStop]
  exact ⟨e', off, sz, hstep, hrun, herr, hgas, hoff, hsz, hslice⟩

theorem stepOutcomeRel_revert {st after : State} {b : FrameBuffers} {e e' : Evm .fusaka Nat}
    {off sz H : Nat}
    (hstep : EthLib.Execution.Evm.step .fusaka e = .ok (.next e'))
    (hrun : e'.running = false) (herr : e'.error = some .revert)
    (hgas : Memory.load after (regPtr b regGas) = .ok (u64Val e'.gas))
    (hoff : Memory.load after (regPtr b regOutOffset) = .ok (u64Val off))
    (hsz : Memory.load after (regPtr b regOutSize) = .ok (u64Val sz))
    (hslice : MemSliceEq after b off sz e'.output) :
    StepOutcomeRel st after b statusRevert e H := by
  unfold StepOutcomeRel
  simp only [statusRevert, statusRunning, statusStop, statusRet]
  exact ⟨e', off, sz, hstep, hrun, herr, hgas, hoff, hsz, hslice⟩

theorem memoryExtend_zero (mem : ByteArray) : memoryExtend mem 0 = mem := by
  unfold memoryExtend
  apply ByteArray.ext
  have h0 : ByteArray.mk (Array.replicate 0 (0 : UInt8)) = ByteArray.mk #[] := rfl
  rw [h0]
  simp [ByteArray.append, ByteArray.copySlice]

theorem memoryWrite_empty (mem : ByteArray) (off : Nat) : memoryWrite mem off ByteArray.empty = mem := rfl

theorem stack_pop1_eq {e : Evm .fusaka Nat} (hsp : 1 ≤ e.stack.val.length) :
    popWord e = .ok (e.stack.val[0]'(by omega),
      { e with stack := ⟨e.stack.val.drop 1, by have := e.stack.property; simp; omega⟩ }) := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons x rest => rfl

theorem stack_pop2_eq {e : Evm .fusaka Nat} (hsp : 2 ≤ e.stack.val.length) :
    (do let (a, e1) ← popWord e; let (b, e2) ← popWord e1; pure (a, b, e2)) =
    .ok (e.stack.val[0]'(by omega), e.stack.val[1]'(by omega),
      { e with stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩ }) := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons a r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons b rest => rfl

theorem stack_pop3_eq {e : Evm .fusaka Nat} (hsp : 3 ≤ e.stack.val.length) :
    (do let (a, e1) ← popWord e; let (b, e2) ← popWord e1; let (c, e3) ← popWord e2; pure (a, b, c, e3)) =
    .ok (e.stack.val[0]'(by omega), e.stack.val[1]'(by omega), e.stack.val[2]'(by omega),
      { e with stack := ⟨e.stack.val.drop 3, by have := e.stack.property; simp; omega⟩ }) := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons a r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons b r2 =>
      cases r2 with
      | nil => simp at hsp
      | cons c rest => rfl

/-! ## Function 20: `fn_stepMcopy` (`MCOPY`, `0x5e` = 94) -/

private theorem fn_stepMcopy_lookup :
    Generated.functions[FunctionId.fn_stepMcopy]? = some fn_stepMcopy := rfl

private theorem ethlib_mcopyStep_lt3 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 3) :
    mcopyStep e = .error .stackUnderflow := by
  unfold mcopyStep popWord
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ r1 =>
    cases r1 with
    | nil => rfl
    | cons _ r2 =>
      cases r2 with
      | nil => rfl
      | cons _ _ => simp at hsp; omega

private theorem ethlib_mcopyStep_ge3 (e : Evm .fusaka Nat) (hsp : 3 ≤ e.stack.val.length) :
    let dst := e.stack.val[0]'(by omega)
    let src := e.stack.val[1]'(by omega)
    let len := e.stack.val[2]'(by omega)
    let newStack : Stack := ⟨e.stack.val.drop 3, by have := e.stack.property; simp; omega⟩
    let baseCost := 3 + 3 * wordCount len.toNat
    let growth := extendMemory e.memory.size [(src, len), (dst, len)]
    mcopyStep e =
      if baseCost + growth.cost ≤ e.gas then
        let extMem := memoryExtend e.memory growth.expandBy
        let slice := memoryReadBytes extMem src.toNat len.toNat
        .ok { e with
          stack := newStack
          gas := e.gas - (baseCost + growth.cost)
          memory := memoryWrite extMem dst.toNat slice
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
      | cons len rest =>
        dsimp only
        unfold mcopyStep popWord EthLib.Execution.Evm.advance
        have hb : GasCosts.OPCODE_MCOPY_BASE = 3 := rfl
        have hp : GasCosts.OPCODE_COPY_PER_WORD = 3 := rfl
        simp only [Stack.pop, hb, hp, bind, Except.bind, pure, Except.pure, ethlib_chargeGasAndMemory_nat]
        by_cases h : 3 + 3 * wordCount len.toNat + (extendMemory mem.size [(src, len), (dst, len)]).cost ≤ gas <;>
          simp [h, List.drop]

/-- Contract for `FunctionId.fn_stepMcopy` (id 20) under `ResourcePolicy.reuse`. -/
theorem call_stepMcopy (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hop_eq : (byteAt e.code e.pc).toNat = 94)
    (hpc : e.pc < e.code.size)
    (hrel : FrameRel st b e 2048) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_stepMcopy
          [.pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr, .pointer memPtrTy b.memAddr] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 2048 := by
  have hbyte : byteAt e.code e.pc = UInt8.ofNat 94 :=
    UInt8.toNat_inj.mp (by rw [hop_eq]; rfl)
  have hop_eth : Op.ofByte .fusaka (byteAt e.code e.pc) = some .mcopy := by rw [hbyte]; decide
  have hstep_mcopy : EthLib.Execution.Evm.step .fusaka e = .next <$> mcopyStep e :=
    ethlib_step_of_memoryData hpc hop_eth rfl rfl rfl
  have hb0 := heapBoundedBy_of_valid st hrel.stateValid
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := by
    simpa using byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hsp_lt64 : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hpc_lt64 : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hpc1_lt32 : e.pc + 1 < 2 ^ 32 := by have := hrel.codeBound; omega
  have hpc1_lt64 : e.pc + 1 < 2 ^ 64 := by omega
  have hcap_lt64 : b.memCap < 2 ^ 64 := by have := hrel.memCapLimit; omega
  let args : List Value := [.pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr, .pointer memPtrTy b.memAddr]
  have hacc : fn_stepMcopy.accepts args st = true := by
    simp [Function.accepts, fn_stepMcopy, args, hrel.stateValid, regsPtrTy, stackPtrTy, memPtrTy]
  have hstart : start Generated.functions FunctionId.fn_stepMcopy args st .reuse =
      .suspended ⟨⟨u8Ty, st.nextId, args, ⟨fn_stepMcopy.body, fun _ => none, st, []⟩⟩, [], .reuse⟩ := by
    simp only [start, fn_stepMcopy_lookup, hacc, ↓reduceIte]; rfl
  -- Prologue: alloc regs ptr (st.nextId) and stack ptr (st.nextId + 1), load sp
  obtain ⟨st1, st2, halloc1, hst2, hcast2, hv2, hnid2, hna2, hpos2, hloadR2, hoth2, hpb2⟩ :=
    alloc_store_ptr_const regsPtrTy (.pointer regsPtrTy b.regsAddr) rfl hrel.stateValid hrel.addrPos
      (by have := hrel.addrHeadroom; omega) (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  obtain ⟨st3, stP, halloc3, hstP, hcastP, hvP, hnidP, hnaP, hposP, hloadSP, hothP, hpbP⟩ :=
    alloc_store_ptr_const stackPtrTy (.pointer stackPtrTy b.stackAddr) rfl hv2 hpos2
      (by have := hrel.addrHeadroom; omega) (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  rw [hnid2] at halloc3 hstP hcastP hloadSP
  have hnidP_eq : stP.nextId = st.nextId + 2 := by omega
  have hnaP_le : stP.nextAddress ≤ st.nextAddress + 32 := by omega
  have hpb_0_P : PreservesHeapBounds st stP := preservesHeapBounds_trans hpb2 hpbP
  have hoth_0_P : ∀ id, id < st.nextId → stP.heap.lookup id = st.heap.lookup id := fun id hid => by
    rw [hothP id (by omega), hoth2 id hid]
  have hloadRP : Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
      .ok (.pointer regsPtrTy b.regsAddr) := by
    rw [load_eq_of_lookup' (hothP st.nextId (by omega))]; exact hloadR2
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hoth_0_P _ hregs_lt)
  have hstackP : StackRegion stP b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hoth_0_P _ hstack_lt)
  have hmemP : ByteArray.Region stP ⟨b.memAddr, b.memCap⟩ true := byteRegion_of_lookup_eq hrel.memReg (hoth_0_P _ hmem_lt)
  have hepSpP : Memory.elementPointer stP (.pointer regsPtrTy b.regsAddr) 1 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
    regs_elementPointer hvP hregsP (by decide)
  have hloadSpP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) =
      .ok (u64Val e.stack.val.length) := by
    have hoff := hrel.regsReg.1
    rw [load_eq_of_lookup' (hoth_0_P _ hregs_lt)]
    simpa [regPtr, regSp, hoff, u64Val] using hrel.spEq
  let eP : MemoryAir.Env := (Control.Env.set (fun _ => none) 0 (.pointer regsPtrTy b.regsAddr))
    |>.set 1 (.pointer stackPtrTy b.stackAddr) |>.set 2 (.pointer memPtrTy b.memAddr)
    |>.set 3 (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩) |>.set 4 (.scalar .unit)
    |>.set 5 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
    |>.set 6 (.pointer (.pointer true false stackPtrTy) ⟨st.nextId + 1, 0⟩) |>.set 7 (.scalar .unit)
    |>.set 8 (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩)
    |>.set 9 (.pointer regsPtrTy b.regsAddr)
    |>.set 10 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)
    |>.set 11 (u64Val e.stack.val.length)
  have hprol : ∀ tail last,
      (fn_stepMcopy.body =
        .bind 0 regsPtrTy (.memory (.argument 0)) (
        .bind 1 stackPtrTy (.memory (.argument 1)) (
        .bind 2 memPtrTy (.memory (.argument 2)) (
        .bind 3 (.pointer true false regsPtrTy) (.memory (.alloc regsPtrTy)) (
        .bind 4 (.scalar .unit) (.memory (.store (.local 3) (.local 0))) (
        .bind 5 (.pointer false false regsPtrTy) (.memory (.pointerCast (.pointer false false regsPtrTy) (.local 3))) (
        .bind 6 (.pointer true false stackPtrTy) (.memory (.alloc stackPtrTy)) (
        .bind 7 (.scalar .unit) (.memory (.store (.local 6) (.local 1))) (
        .bind 8 (.pointer false false stackPtrTy) (.memory (.pointerCast (.pointer false false stackPtrTy) (.local 6))) (
        .bind 9 regsPtrTy (.memory (.load (.local 5))) (
        .bind 10 (.pointer true false u64Ty) (.memory (.elementPointer (.local 9) (.constant (.scalar (.int false 64 1))))) (
        .bind 11 u64Ty (.memory (.load (.local 10))) tail)))))))))))) →
      Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨tail, eP, stP, []⟩⟩, [], .reuse⟩) last →
      Steps Generated.functions (start Generated.functions FunctionId.fn_stepMcopy args st .reuse) last := by
    intro tail last hbody htail
    rw [hstart, hbody]
    apply mc_bind (prim_argument_eval (args := args) (idx := 0) (v := .pointer regsPtrTy b.regsAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 1) (v := .pointer stackPtrTy b.stackAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 2) (v := .pointer memPtrTy b.memAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 3 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hst2) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval halloc3) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 6 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstP) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcastP) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hloadRP) (ptr_val_hasType _ _ _ _)
    apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 9 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSpP) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 10 _) (ptr_val_valid _ _ _ _)) hloadSpP) (u64_val_hasType hsp_lt64)
    exact htail
  -- Branch 1: sp < 3 → stack underflow (status 5)
  by_cases hsp : e.stack.val.length < 3
  · obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
      call_haltError stP b.regsAddr 5 hvP hposP (by have := hrel.addrHeadroom; omega) hregsP (by decide)
    let after := Memory.cleanupReusing st.nextId stH
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
      rw [hstep_mcopy, ethlib_mcopyStep_lt3 e hsp]; rfl
    have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
    refine ⟨5, after, by decide, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by simp [EvmError.aborts]) hgas0⟩
    apply hprol _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [eP, env_set_self, u64Val])) (u64_scalar_valid hsp_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 13 _) (bool_val_valid true))
    apply mc_call (mapM_eval2 (ref_local_eval (by simp [eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u8_val_valid (by decide : 5 < 256)))) hstepsH (u8_val_hasType (by decide))
    exact mc_ret_top (ref_local_eval (env_set_self _ 14 _) (u8_val_valid (by decide : 5 < 256))) (u8_val_hasType (by decide))
  · -- sp ≥ 3: read dst, src, len from stack
    have hsp_ge3 : 3 ≤ e.stack.val.length := by omega
    have hsp_le1024 : e.stack.val.length ≤ 1024 := e.stack.property
    let sp := e.stack.val.length
    let dst := e.stack.val[0]'(by omega)
    let src := e.stack.val[1]'(by omega)
    let len := e.stack.val[2]'(by omega)
    let newStack : Stack := ⟨e.stack.val.drop 3, by have := e.stack.property; simp; omega⟩
    have hsp1_lt64 : sp - 1 < 2 ^ 64 := by omega
    have hsp2_lt64 : sp - 2 < 2 ^ 64 := by omega
    have hsp3_lt64 : sp - 3 < 2 ^ 64 := by omega
    have hepS1 : Memory.elementPointer stP (.pointer stackPtrTy b.stackAddr) (sp - 1) =
        .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) :=
      stack_elementPointer hvP hstackP (by omega)
    have hepS2 : Memory.elementPointer stP (.pointer stackPtrTy b.stackAddr) (sp - 2) =
        .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) :=
      stack_elementPointer hvP hstackP (by omega)
    have hepS3 : Memory.elementPointer stP (.pointer stackPtrTy b.stackAddr) (sp - 3) =
        .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 3)⟩) :=
      stack_elementPointer hvP hstackP (by omega)
    have hloadDst : Memory.load stP (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) = .ok (u256Val dst) := by
      have hoff := hrel.stackReg.1
      rw [load_eq_of_lookup' (hoth_0_P _ hstack_lt)]
      simpa [stackPtr, hoff, sp, dst, u256Val] using hrel.stackEq 0 (by omega)
    have hloadSrc : Memory.load stP (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) = .ok (u256Val src) := by
      have hoff := hrel.stackReg.1
      rw [load_eq_of_lookup' (hoth_0_P _ hstack_lt)]
      simpa [stackPtr, hoff, sp, src, u256Val, show sp - 1 - 1 = sp - 2 by omega] using hrel.stackEq 1 (by omega)
    have hloadLen : Memory.load stP (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 3)⟩) = .ok (u256Val len) := by
      have hoff := hrel.stackReg.1
      rw [load_eq_of_lookup' (hoth_0_P _ hstack_lt)]
      simpa [stackPtr, hoff, sp, len, u256Val, show sp - 1 - 2 = sp - 3 by omega] using hrel.stackEq 2 (by omega)
    let e32 := eP |>.set 13 (.scalar (.bool false)) |>.set 12 (.scalar .unit)
      |>.set 18 (u64Val (sp - 1)) |>.set 19 (u64Val (sp - 1)) |>.set 20 (.pointer stackPtrTy b.stackAddr)
      |>.set 21 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) |>.set 22 (u256Val dst)
      |>.set 23 (u64Val (sp - 2)) |>.set 24 (u64Val (sp - 2)) |>.set 25 (.pointer stackPtrTy b.stackAddr)
      |>.set 26 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) |>.set 27 (u256Val src)
      |>.set 28 (u64Val (sp - 3)) |>.set 29 (u64Val (sp - 3)) |>.set 30 (.pointer stackPtrTy b.stackAddr)
      |>.set 31 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 3)⟩) |>.set 32 (u256Val len)
    have hto32 : ∀ tail last,
        (fn_stepMcopy.body =
          .bind 0 regsPtrTy (.memory (.argument 0)) (
          .bind 1 stackPtrTy (.memory (.argument 1)) (
          .bind 2 memPtrTy (.memory (.argument 2)) (
          .bind 3 (.pointer true false regsPtrTy) (.memory (.alloc regsPtrTy)) (
          .bind 4 (.scalar .unit) (.memory (.store (.local 3) (.local 0))) (
          .bind 5 (.pointer false false regsPtrTy) (.memory (.pointerCast (.pointer false false regsPtrTy) (.local 3))) (
          .bind 6 (.pointer true false stackPtrTy) (.memory (.alloc stackPtrTy)) (
          .bind 7 (.scalar .unit) (.memory (.store (.local 6) (.local 1))) (
          .bind 8 (.pointer false false stackPtrTy) (.memory (.pointerCast (.pointer false false stackPtrTy) (.local 6))) (
          .bind 9 regsPtrTy (.memory (.load (.local 5))) (
          .bind 10 (.pointer true false u64Ty) (.memory (.elementPointer (.local 9) (.constant (.scalar (.int false 64 1))))) (
          .bind 11 u64Ty (.memory (.load (.local 10))) (
          .block 12 (.scalar .unit) (
            .bind 13 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 11) (.constant (.int false 64 3))))) (
            .branch (.local 13)
              (.bind 14 u8Ty (.call FunctionId.fn_haltError [(.local 0), (.constant (.scalar (.int false 8 5)))]) (.ret (.local 14)))
              (.jump 12 (.constant (.scalar .unit))))) (
          .bind 18 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 1))))) (
          .bind 19 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 18)))) (
          .bind 20 stackPtrTy (.memory (.load (.local 8))) (
          .bind 21 (.pointer true false u256Ty) (.memory (.elementPointer (.local 20) (.local 19))) (
          .bind 22 u256Ty (.memory (.load (.local 21))) (
          .bind 23 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) (
          .bind 24 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 23)))) (
          .bind 25 stackPtrTy (.memory (.load (.local 8))) (
          .bind 26 (.pointer true false u256Ty) (.memory (.elementPointer (.local 25) (.local 24))) (
          .bind 27 u256Ty (.memory (.load (.local 26))) (
          .bind 28 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 3))))) (
          .bind 29 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 28)))) (
          .bind 30 stackPtrTy (.memory (.load (.local 8))) (
          .bind 31 (.pointer true false u256Ty) (.memory (.elementPointer (.local 30) (.local 29))) (
          .bind 32 u256Ty (.memory (.load (.local 31))) tail)))))))))))))))))))))))))))) →
        Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨tail, e32, stP, []⟩⟩, [], .reuse⟩) last →
        Steps Generated.functions (start Generated.functions FunctionId.fn_stepMcopy args st .reuse) last := by
      intro tail last hbody htail
      apply hprol _ _ hbody
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [eP, env_set_self, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 13 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [eP, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64) (u64_val_hasType hsp1_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hloadSP) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 20 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepS1) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 21 _) (ptr_val_valid _ _ _ _)) hloadDst) (u256_val_hasType dst)
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [eP, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp2_lt64)) hsp2_lt64) (u64_val_hasType hsp2_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hloadSP) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 25 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp2_lt64)) hepS2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 26 _) (ptr_val_valid _ _ _ _)) hloadSrc) (u256_val_hasType src)
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [eP, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64))) (by omega) hsp3_lt64) (u64_val_hasType hsp3_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp3_lt64)) hsp3_lt64) (u64_val_hasType hsp3_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hloadSP) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 30 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hsp3_lt64)) hepS3) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 31 _) (ptr_val_valid _ _ _ _)) hloadLen) (u256_val_hasType len)
      exact htail
    have h0sc256 : (Scalar.Value.int false 256 0).valid = true := u256_scalar_valid_of_lt64 (by decide)
    have hgasLoadP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
      have hoff := hrel.regsReg.1; rw [load_eq_of_lookup' (hoth_0_P _ hregs_lt)]
      simpa [regPtr, regGas, hoff, u64Val] using hrel.gasEq
    -- Branch 2: len == 0
    by_cases hlen0 : len = 0
    · have hlen0_nat : len.toNat = 0 := by rw [hlen0]; rfl
      have hwc0 : wordCount len.toNat = 0 := by rw [hlen0_nat]; rfl
      have hgrow0 : extendMemory e.memory.size [(src, len), (dst, len)] = ⟨0, 0⟩ := by
        rw [hlen0]; unfold extendMemory; simp [extendMemory_single hrel.memAligned]
      have hstep_mc0 : mcopyStep e =
          if 3 ≤ e.gas then .ok { e with stack := newStack, gas := e.gas - 3, pc := e.pc + 1 }
          else .error .outOfGas := by
        rw [ethlib_mcopyStep_ge3 e hsp_ge3]
        change (if 3 + 3 * wordCount len.toNat + (extendMemory e.memory.size [(src, len), (dst, len)]).cost ≤ e.gas then _ else _) = _
        rw [hwc0, hgrow0]
        simp only [Nat.mul_zero, Nat.add_zero, memoryExtend_zero]
        have hmr0 : memoryReadBytes e.memory src.toNat len.toNat = ByteArray.empty := by
          rw [hlen0_nat]; rfl
        rw [hmr0, memoryWrite_empty]
      obtain ⟨stG, hstepsG, hvG, hposG, hnaG, hpbG, hregsG, hgasG, hothRegG, hothG⟩ :=
        call_chargeGas stP b.regsAddr e.gas 3 hvP hposP (by have := hrel.addrHeadroom; omega) hregsP
          hrel.gasBound (by omega) hgasLoadP
      by_cases hgas : 3 ≤ e.gas
      · simp only [hgas, decide_true, ↓reduceIte] at hstepsG hgasG
        have hregsG_eq : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
          rw [load_eq_of_lookup' (hothG st.nextId (by omega) (by omega))]; exact hloadRP
        have hepSpG : Memory.elementPointer stG (.pointer regsPtrTy b.regsAddr) 1 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
          regs_elementPointer hvG hregsG (by decide)
        obtain ⟨stS, hstS, hvS, hnidS, hnaS, hregsS, hspS, hothRegS, hothAS⟩ :=
          regs_store_ok hvG hregsG (by decide : 1 < regCount) hsp3_lt64
        have hloadRS : Memory.load stS (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
          rw [load_eq_of_lookup' (hothAS st.nextId (by omega))]; exact hregsG_eq
        have hepPcS : Memory.elementPointer stS (.pointer regsPtrTy b.regsAddr) 0 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
          regs_elementPointer hvS hregsS (by decide)
        have hloadPcS : Memory.load stS (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) = .ok (u64Val e.pc) := by
          have hoff := hrel.regsReg.1
          rw [hothRegS 0 (by decide), hothRegG 0 (by decide), load_eq_of_lookup' (hoth_0_P _ hregs_lt)]
          simpa [regPtr, regPc, hoff, u64Val] using hrel.pcEq
        obtain ⟨stF, hstF, hvF, hnidF, hnaF, hregsF, hpcF, hothRegF, hothAF⟩ :=
          regs_store_ok hvS hregsS (by decide : 0 < regCount) hpc1_lt64
        have hpb_0_F : PreservesHeapBounds st stF :=
          preservesHeapBounds_trans hpb_0_P
            (preservesHeapBounds_trans hpbG
              (preservesHeapBounds_trans (preservesHeapBounds_of_store hstS) (preservesHeapBounds_of_store hstF)))
        have hoth_0_F : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stF.heap.lookup id = st.heap.lookup id := by
          intro id hid hne
          rw [hothAF id hne, hothAS id hne, hothG id (by omega) hne, hoth_0_P id hid]
        have hstackF : StackRegion stF b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hoth_0_F _ hstack_lt (Ne.symm hrel.regsStackDisj))
        have hmemF : ByteArray.Region stF ⟨b.memAddr, b.memCap⟩ true :=
          byteRegion_of_lookup_eq hrel.memReg (hoth_0_F _ hmem_lt (Ne.symm hrel.regsMemDisj))
        have hrelAfter : FrameRel (Memory.cleanupReusing st.nextId stF) b
            { e with stack := newStack, gas := e.gas - 3, pc := e.pc + 1 } 2048 := by
          have hoff := hrel.regsReg.1
          have hreg_eq : ∀ r, r ≠ 0 → r ≠ 1 → r ≠ 2 →
              Memory.load stF (regPtr b r) = Memory.load st (regPtr b r) := by
            intro r h0 h1 h2
            simp only [regPtr, hoff, Nat.zero_add]
            rw [hothRegF r h0, hothRegS r h1, hothRegG r h2, load_eq_of_lookup' (hoth_0_P _ hregs_lt)]
          exact frameRel_of_regs_stack_update hrel hvF (hpb_0_F.2 st.nextId (Nat.le_refl _) st.nextAddress hb0)
            hregsF hstackF hpc1_lt32 (by have := hrel.gasBound; omega)
            (fun id hid hnr _ => hoth_0_F id hid hnr)
            (by simpa [regPtr, regPc, hoff, u64Val] using hpcF)
            (by have hlen_eq : newStack.val.length = sp - 3 := by simp [newStack, sp]
                simp only [regPtr, regSp, hoff, Nat.zero_add, hlen_eq]; rw [hothRegF 1 (by decide)]; exact hspS)
            (by simp only [regPtr, regGas, hoff, Nat.zero_add]; rw [hothRegF 2 (by decide), hothRegS 2 (by decide)]; exact hgasG)
            (by rw [hreg_eq regMemLen (by decide) (by decide) (by decide)]; exact hrel.memLenEq)
            (by rw [hreg_eq regMemCap (by decide) (by decide) (by decide)]; exact hrel.memCapEq)
            (by rw [hreg_eq regCodeLen (by decide) (by decide) (by decide)]; exact hrel.codeLenEq)
            (by rw [hreg_eq regCalldataLen (by decide) (by decide) (by decide)]; exact hrel.calldataLenEq)
            (by rw [hreg_eq regReturndataLen (by decide) (by decide) (by decide)]; exact hrel.returndataLenEq)
            (fun i hi => by
              have hlen_eq : newStack.val.length = sp - 3 := by simp [newStack, sp]
              dsimp only [stackPtr]
              rw [load_eq_of_lookup' (hoth_0_F _ hstack_lt (Ne.symm hrel.regsStackDisj))]
              have hitem : newStack.val[i]'hi = e.stack.val[3 + i]'(by omega) := by
                simp only [newStack, List.getElem_drop]
              rw [hitem, show newStack.val.length - 1 - i = e.stack.val.length - 1 - (3 + i) by omega]
              exact hrel.stackEq (3 + i) (by omega))
        refine ⟨0, Memory.cleanupReusing st.nextId stF, by decide, ?_, ?_⟩
        · apply hto32 _ _ rfl
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e32, env_set_self, u256Val])) (u256_scalar_valid len))
            (scalar_ref_const_eval h0sc256)
            (by simp only [Scalar.Comparison.eval, hlen0_nat]; decide)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 34 _) (bool_val_valid true))
          apply mc_block
          apply mc_call (mapM_eval2 (ref_local_eval (by simp [e32, eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))) hstepsG (bool_val_hasType true)
          apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 36 _) (bool_val_valid true))) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 37 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [e32, eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hregsG_eq) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 41 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSpG) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e32, eP, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hsp_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64))) (by omega) hsp3_lt64) (u64_val_hasType hsp3_lt64)
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 43 _) (u64_val_valid hsp3_lt64)) hstS) unit_val_hasType
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [e32, eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hloadRS) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 45 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hepPcS) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 46 _) (ptr_val_valid _ _ _ _)) hloadPcS) (u64_val_hasType hpc_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hpc1_lt64) (u64_val_hasType hpc1_lt64)
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 48 _) (u64_val_valid hpc1_lt64)) hstF) unit_val_hasType
          exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
        · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
          exact ⟨_, by rw [hstep_mcopy, hstep_mc0, ite_eq_left hgas]; rfl, hrelAfter⟩
      · simp only [hgas, decide_false, ↓reduceIte] at hstepsG hgasG
        let after := Memory.cleanupReusing st.nextId stG
        have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
          rw [hstep_mcopy, hstep_mc0, ite_eq_right hgas]; rfl
        have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
          rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; exact hgasG
        refine ⟨4, after, by decide, ?_,
          stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
            hstep_err (by simp [EvmError.aborts]) hgas0⟩
        apply hto32 _ _ rfl
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e32, env_set_self, u256Val])) (u256_scalar_valid len))
          (scalar_ref_const_eval h0sc256)
          (by simp only [Scalar.Comparison.eval, hlen0_nat]; decide)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 34 _) (bool_val_valid true))
        apply mc_block
        apply mc_call (mapM_eval2 (ref_local_eval (by simp [e32, eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))) hstepsG (bool_val_hasType false)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self _ 36 _) (bool_val_valid false))) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 37 _) (bool_val_valid true))
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))
    · -- Branch 3: len ≠ 0
      have hlen_ne0 : len.toNat ≠ 0 := fun h => hlen0 (BitVec.eq_of_toNat_eq (by rw [h]; rfl))
      let maxOff : U256 := if dst.toNat > src.toNat then dst else src
      have hhepCap : Memory.elementPointer stP (.pointer regsPtrTy b.regsAddr) 4 =
          .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 4⟩) :=
        regs_elementPointer hvP hregsP (by decide)
      have hloadCapP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 4⟩) = .ok (u64Val b.memCap) := by
        have hoff := hrel.regsReg.1; rw [load_eq_of_lookup' (hoth_0_P _ hregs_lt)]
        simpa [regPtr, regMemCap, hoff, u64Val] using hrel.memCapEq
      have hto60 : ∃ env60,
          env60 0 = some (.pointer regsPtrTy b.regsAddr) ∧
          env60 2 = some (.pointer memPtrTy b.memAddr) ∧
          env60 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
          env60 11 = some (u64Val sp) ∧
          env60 22 = some (u256Val dst) ∧
          env60 27 = some (u256Val src) ∧
          env60 32 = some (u256Val len) ∧
          env60 53 = some (u256Val maxOff) ∧
          env60 60 = some (u64Val b.memCap) ∧
          (∀ tail last,
            (fn_stepMcopy.body =
              .bind 0 regsPtrTy (.memory (.argument 0)) (
              .bind 1 stackPtrTy (.memory (.argument 1)) (
              .bind 2 memPtrTy (.memory (.argument 2)) (
              .bind 3 (.pointer true false regsPtrTy) (.memory (.alloc regsPtrTy)) (
              .bind 4 (.scalar .unit) (.memory (.store (.local 3) (.local 0))) (
              .bind 5 (.pointer false false regsPtrTy) (.memory (.pointerCast (.pointer false false regsPtrTy) (.local 3))) (
              .bind 6 (.pointer true false stackPtrTy) (.memory (.alloc stackPtrTy)) (
              .bind 7 (.scalar .unit) (.memory (.store (.local 6) (.local 1))) (
              .bind 8 (.pointer false false stackPtrTy) (.memory (.pointerCast (.pointer false false stackPtrTy) (.local 6))) (
              .bind 9 regsPtrTy (.memory (.load (.local 5))) (
              .bind 10 (.pointer true false u64Ty) (.memory (.elementPointer (.local 9) (.constant (.scalar (.int false 64 1))))) (
              .bind 11 u64Ty (.memory (.load (.local 10))) (
              .block 12 (.scalar .unit) (
                .bind 13 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 11) (.constant (.int false 64 3))))) (
                .branch (.local 13)
                  (.bind 14 u8Ty (.call FunctionId.fn_haltError [(.local 0), (.constant (.scalar (.int false 8 5)))]) (.ret (.local 14)))
                  (.jump 12 (.constant (.scalar .unit))))) (
              .bind 18 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 1))))) (
              .bind 19 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 18)))) (
              .bind 20 stackPtrTy (.memory (.load (.local 8))) (
              .bind 21 (.pointer true false u256Ty) (.memory (.elementPointer (.local 20) (.local 19))) (
              .bind 22 u256Ty (.memory (.load (.local 21))) (
              .bind 23 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) (
              .bind 24 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 23)))) (
              .bind 25 stackPtrTy (.memory (.load (.local 8))) (
              .bind 26 (.pointer true false u256Ty) (.memory (.elementPointer (.local 25) (.local 24))) (
              .bind 27 u256Ty (.memory (.load (.local 26))) (
              .bind 28 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 3))))) (
              .bind 29 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 28)))) (
              .bind 30 stackPtrTy (.memory (.load (.local 8))) (
              .bind 31 (.pointer true false u256Ty) (.memory (.elementPointer (.local 30) (.local 29))) (
              .bind 32 u256Ty (.memory (.load (.local 31))) (
              .block 33 (.scalar .unit) (
                .bind 34 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 32) (.constant (.int false 256 0))))) (
                .branch (.local 34)
                  (.block 35 (.scalar .unit) (
                     .bind 36 (.scalar .bool) (.call FunctionId.fn_chargeGas [(.local 0), (.constant (.scalar (.int false 64 3)))]) (
                     .bind 37 (.scalar .bool) (.memory (.booleanNot (.local 36))) (
                     .branch (.local 37) (.ret (.constant (.scalar (.int false 8 4)))) (.jump 35 (.constant (.scalar .unit)))))) (
                   .bind 41 regsPtrTy (.memory (.load (.local 5))) (
                   .bind 42 (.pointer true false u64Ty) (.memory (.elementPointer (.local 41) (.constant (.scalar (.int false 64 1))))) (
                   .bind 43 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 3))))) (
                   .bind 44 (.scalar .unit) (.memory (.store (.local 42) (.local 43))) (
                   .bind 45 regsPtrTy (.memory (.load (.local 5))) (
                   .bind 46 (.pointer true false u64Ty) (.memory (.elementPointer (.local 45) (.constant (.scalar (.int false 64 0))))) (
                   .bind 47 u64Ty (.memory (.load (.local 46))) (
                   .bind 48 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 47) (.constant (.int false 64 1))))) (
                   .bind 49 (.scalar .unit) (.memory (.store (.local 46) (.local 48))) (
                   .ret (.constant (.scalar (.int false 8 0))))))))))))))
                  (.jump 33 (.constant (.scalar .unit))))) (
              .block 53 u256Ty (
                .bind 54 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 22) (.local 27)))) (
                .branch (.local 54) (.jump 53 (.local 22)) (.jump 53 (.local 27)))) (
              .bind 58 regsPtrTy (.memory (.load (.local 5))) (
              .bind 59 (.pointer true false u64Ty) (.memory (.elementPointer (.local 58) (.constant (.scalar (.int false 64 4))))) (
              .bind 60 u64Ty (.memory (.load (.local 59))) tail))))))))))))))))))))))))))))))))) →
            Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨tail, env60, stP, []⟩⟩, [], .reuse⟩) last →
            Steps Generated.functions (start Generated.functions FunctionId.fn_stepMcopy args st .reuse) last) := by
        by_cases hgt : dst.toNat > src.toNat
        · have hm : maxOff = dst := by simp [maxOff, hgt]
          let e60 := e32 |>.set 34 (.scalar (.bool false)) |>.set 33 (.scalar .unit)
            |>.set 54 (.scalar (.bool true)) |>.set 53 (u256Val dst)
            |>.set 58 (.pointer regsPtrTy b.regsAddr)
            |>.set 59 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 4⟩)
            |>.set 60 (u64Val b.memCap)
          refine ⟨e60, by simp [e60, e32, eP, env_set_ne, env_set_self], by simp [e60, e32, eP, env_set_ne, env_set_self],
            by simp [e60, e32, eP, env_set_ne, env_set_self], by simp [e60, e32, eP, env_set_ne, env_set_self, sp],
            by simp [e60, e32, env_set_ne, env_set_self], by simp [e60, e32, env_set_ne, env_set_self],
            by simp [e60, e32, env_set_ne, env_set_self], by simp [e60, hm, env_set_ne, env_set_self],
            by simp [e60, env_set_self], ?_⟩
          intro tail last hbody htail
          apply hto32 _ _ hbody
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e32, env_set_self, u256Val])) (u256_scalar_valid len))
            (scalar_ref_const_eval h0sc256)
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 34 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e32, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid dst))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e32, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid src))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 54 _) (bool_val_valid true))
          apply mc_jump_hit (ref_local_eval (by simp [e32, env_set_ne, env_set_self]) (u256_val_valid dst)) (u256_val_hasType dst)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [e32, eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hloadRP) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 58 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 4 < 2 ^ 64))) hhepCap) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 59 _) (ptr_val_valid _ _ _ _)) hloadCapP) (u64_val_hasType hcap_lt64)
          exact htail
        · have hm : maxOff = src := by simp [maxOff, hgt]
          let e60 := e32 |>.set 34 (.scalar (.bool false)) |>.set 33 (.scalar .unit)
            |>.set 54 (.scalar (.bool false)) |>.set 53 (u256Val src)
            |>.set 58 (.pointer regsPtrTy b.regsAddr)
            |>.set 59 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 4⟩)
            |>.set 60 (u64Val b.memCap)
          refine ⟨e60, by simp [e60, e32, eP, env_set_ne, env_set_self], by simp [e60, e32, eP, env_set_ne, env_set_self],
            by simp [e60, e32, eP, env_set_ne, env_set_self], by simp [e60, e32, eP, env_set_ne, env_set_self, sp],
            by simp [e60, e32, env_set_ne, env_set_self], by simp [e60, e32, env_set_ne, env_set_self],
            by simp [e60, e32, env_set_ne, env_set_self], by simp [e60, hm, env_set_ne, env_set_self],
            by simp [e60, env_set_self], ?_⟩
          intro tail last hbody htail
          apply hto32 _ _ hbody
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e32, env_set_self, u256Val])) (u256_scalar_valid len))
            (scalar_ref_const_eval h0sc256)
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 34 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e32, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid dst))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e32, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid src))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 54 _) (bool_val_valid false))
          apply mc_jump_hit (ref_local_eval (by simp [e32, env_set_ne, env_set_self]) (u256_val_valid src)) (u256_val_hasType src)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [e32, eP, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hloadRP) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 58 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 4 < 2 ^ 64))) hhepCap) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 59 _) (ptr_val_valid _ _ _ _)) hloadCapP) (u64_val_hasType hcap_lt64)
          exact htail
      obtain ⟨e60, he60_0, he60_2, he60_5, he60_11, he60_22, he60_27, he60_32, he60_53, he60_60, hto60⟩ := hto60
      -- Check len > memCap
      by_cases hlen_gt : b.memCap < len.toNat
      · let after := Memory.cleanupReusing st.nextId stP
        have hunch : CallerHeapUnchanged st after := fun id hid => by
          rw [cleanupReusing_lookup_lt stP st.nextId id hid]; exact hoth_0_P id hid
        have hrelA : FrameRel after b e 2048 :=
          frameRel_of_unchanged hrel (cleanupReusing_valid stP st.nextId hvP)
            (cleanupReusing_nextAddress_pos st.nextId stP)
            (cleanupReusing_nextAddress_le (hpb_0_P.2 st.nextId (Nat.le_refl _) st.nextAddress hb0)) hunch
        refine ⟨11, after, by decide, ?_,
          stepOutcomeRel_memCap
            (memNeedsGrowth_mcopy hpc hop_eq hrel.memAligned hrel.memLeCap (by omega)
              (by intro h0; change len = 0 at h0; rw [h0] at hlen_gt; simp at hlen_gt)
              (by change b.memCap < max dst.toNat src.toNat + len.toNat; omega))
            hrelA hunch⟩
        apply hto60 _ _ rfl
        apply mc_block
        apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [he60_60, u64Val])) (u64_scalar_valid hcap_lt64)) hcap_lt64)
          (u256_val_hasType_of_lt64 hcap_lt64)
        apply mc_bind (prim_cmp_u_eval (op := .gt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he60_32, u256Val])) (u256_scalar_valid len))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcap_lt64))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 63 _) (bool_val_valid true))
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 11 < 256))) (u8_val_hasType (by decide))
      · have hlen_le_cap : len.toNat ≤ b.memCap := by omega
        have hlen_lt32 : len.toNat < 2 ^ 32 := by have := hrel.memCapLimit; omega
        have hlen_lt64 : len.toNat < 2 ^ 64 := by omega
        have hlen31_lt64 : len.toNat + 31 < 2 ^ 64 := by omega
        let words := wordCount len.toNat
        have hwc_eq : (len.toNat + 31) / 2 ^ 5 = words := (wordCount_eq_add31_div32 len.toNat).symm
        have hwords_lt64 : words < 2 ^ 64 := by rw [← hwc_eq]; have := Nat.div_le_self (len.toNat + 31) 32; omega
        have h3w_lt64 : 3 * words < 2 ^ 64 := by
          have : words ≤ b.memCap := by rw [← hwc_eq]; omega
          have := hrel.memCapLimit; omega
        let baseCost := 3 + 3 * words
        have hbase_lt64 : baseCost < 2 ^ 64 := by have := hrel.memCapLimit; omega
        have hmemLenP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemLen⟩) = .ok (u64Val e.memory.size) := by
          have hoff := hrel.regsReg.1; rw [load_eq_of_lookup' (hoth_0_P _ hregs_lt)]
          simpa [regPtr, regMemLen, hoff, u64Val] using hrel.memLenEq
        have hmemCapP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemCap⟩) = .ok (u64Val b.memCap) := by
          have hoff := hrel.regsReg.1; rw [load_eq_of_lookup' (hoth_0_P _ hregs_lt)]
          simpa [regPtr, regMemCap, hoff, u64Val] using hrel.memCapEq
        have hcg := call_chargeGasAndGrowMem stP b.regsAddr b.memAddr baseCost e.memory.size b.memCap e.gas maxOff len
          hvP hposP (by have := hrel.addrHeadroom; omega) hregsP hmemP hrel.regsMemDisj
          (by omega) (by omega) hmemLenP hmemCapP hgasLoadP
          hrel.memAligned hrel.memLeCap hrel.memCapAligned hrel.memCapLimit hrel.gasBound hbase_lt64
        have hpair : extendMemory e.memory.size [(src, len), (dst, len)] = extendMemory e.memory.size [(maxOff, len)] :=
          extendMemory_pair_max hrel.memAligned dst src len hlen0
        have hstep_mc_eq : mcopyStep e =
            if baseCost + (extendMemory e.memory.size [(maxOff, len)]).cost ≤ e.gas then
              let extMem := memoryExtend e.memory (extendMemory e.memory.size [(maxOff, len)]).expandBy
              .ok { e with
                stack := newStack
                gas := e.gas - (baseCost + (extendMemory e.memory.size [(maxOff, len)]).cost)
                memory := memoryWrite extMem dst.toNat (memoryReadBytes extMem src.toNat len.toNat)
                pc := e.pc + 1 }
            else .error .outOfGas := by
          rw [ethlib_mcopyStep_ge3 e hsp_ge3, hpair]
        -- Helper to reach line 75 (call to chargeGasAndGrowMem)
        have hto75 : ∀ {statusCG : Nat} {stCG : State} (hs_lt : statusCG < 256)
            (hstepsCG : Steps Generated.functions
              (start Generated.functions FunctionId.fn_chargeGasAndGrowMem
                [.pointer regsPtrTy b.regsAddr, .pointer memPtrTy b.memAddr, u64Val baseCost, u256Val maxOff, u256Val len] stP .reuse)
              (.finished (.ok (u8Val statusCG)) stCG))
            (last : Execution),
            let e75 := e60 |>.set 62 (.scalar (.int false 256 b.memCap)) |>.set 63 (.scalar (.bool false))
              |>.set 61 (.scalar .unit) |>.set 67 (u32Val len.toNat) |>.set 69 (u64Val len.toNat)
              |>.set 70 (u64Val (len.toNat + 31)) |>.set 71 (u64Val words)
              |>.set 73 (u64Val (3 * words)) |>.set 74 (u64Val baseCost) |>.set 75 (u8Val statusCG)
            Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args,
              ⟨.block 76 (.scalar .unit) (
                  .bind 77 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 75) (.constant (.int false 8 0))))) (
                  .branch (.local 77) (.ret (.local 75)) (.jump 76 (.constant (.scalar .unit))))) (
                .bind 81 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 22)))) (
                .bind 82 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 27)))) (
                .bind 83 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 32)))) (
                .bind 84 (.scalar .unit) (.call FunctionId.fn_memmoveBytes [(.local 2), (.local 81), (.local 82), (.local 83)]) (
                .bind 85 regsPtrTy (.memory (.load (.local 5))) (
                .bind 86 (.pointer true false u64Ty) (.memory (.elementPointer (.local 85) (.constant (.scalar (.int false 64 1))))) (
                .bind 87 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 3))))) (
                .bind 88 (.scalar .unit) (.memory (.store (.local 86) (.local 87))) (
                .bind 89 regsPtrTy (.memory (.load (.local 5))) (
                .bind 90 (.pointer true false u64Ty) (.memory (.elementPointer (.local 89) (.constant (.scalar (.int false 64 0))))) (
                .bind 91 u64Ty (.memory (.load (.local 90))) (
                .bind 92 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 91) (.constant (.int false 64 1))))) (
                .bind 93 (.scalar .unit) (.memory (.store (.local 90) (.local 92))) (
                .ret (.constant (.scalar (.int false 8 0))))))))))))))))), e75, stCG, []⟩⟩, [], .reuse⟩) last →
            Steps Generated.functions (start Generated.functions FunctionId.fn_stepMcopy args st .reuse) last := by
          intro statusCG stCG hs_lt hstepsCG last
          dsimp only
          intro htail
          apply hto60 _ _ rfl
          apply mc_block
          apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [he60_60, u64Val])) (u64_scalar_valid hcap_lt64)) hcap_lt64)
            (u256_val_hasType_of_lt64 hcap_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he60_32, u256Val])) (u256_scalar_valid len))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcap_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 63 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (prim_cast_nat_eval (m := 32)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he60_32, u256Val])) (u256_scalar_valid len)) hlen_lt32)
            (u32_val_hasType hlen_lt32)
          apply mc_bind (prim_cast_nat_eval (m := 64)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u32Val])) (u32_scalar_valid hlen_lt32)) hlen_lt64)
            (u64_val_hasType hlen_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hlen_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 31 < 2 ^ 64))) hlen31_lt64)
            (u64_val_hasType hlen31_lt64)
          apply mc_bind (prim_shr_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hlen31_lt64))
            (scalar_ref_const_eval (u6_scalar_valid (by decide : 5 < 64))) (by decide) rfl (by decide) hlen31_lt64 hwc_eq)
            (u64_val_hasType hwords_lt64)
          apply mc_bind (prim_mul_nat_eval
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hwords_lt64))
            h3w_lt64) (u64_val_hasType h3w_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64)))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid h3w_lt64))
            hbase_lt64) (u64_val_hasType hbase_lt64)
          apply mc_call (mapM_eval5
            (ref_local_eval (by simp [env_set_ne, he60_0]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, he60_2]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 74 _) (u64_val_valid hbase_lt64))
            (ref_local_eval (by simp [env_set_ne, he60_53]) (u256_val_valid maxOff))
            (ref_local_eval (by simp [env_set_ne, he60_32]) (u256_val_valid len)))
            hstepsCG (u8_val_hasType hs_lt)
          exact htail
        by_cases hcapExc : len ≠ 0 ∧ b.memCap < maxOff.toNat + len.toNat
        · rw [ite_eq_left hcapExc] at hcg
          obtain ⟨stCG, hstepsCG, hvCG, hpbCG, hposCG, hnaCG, hunchCG⟩ := hcg
          let after := Memory.cleanupReusing st.nextId stCG
          have hunch : CallerHeapUnchanged st after := fun id hid => by
            rw [cleanupReusing_lookup_lt stCG st.nextId id hid, hunchCG id (by omega), hoth_0_P id hid]
          have hpb_0_CG := preservesHeapBounds_trans hpb_0_P hpbCG
          have hrelA : FrameRel after b e 2048 :=
            frameRel_of_unchanged hrel (cleanupReusing_valid stCG st.nextId hvCG)
              (cleanupReusing_nextAddress_pos st.nextId stCG)
              (cleanupReusing_nextAddress_le (hpb_0_CG.2 st.nextId (Nat.le_refl _) st.nextAddress hb0)) hunch
          refine ⟨11, after, by decide, ?_,
            stepOutcomeRel_memCap
              (memNeedsGrowth_mcopy hpc hop_eq hrel.memAligned hrel.memLeCap (by omega)
                hcapExc.1 (by
                  have hmo : maxOff.toNat = max dst.toNat src.toNat := by
                    dsimp only [maxOff]; split <;> omega
                  have := hcapExc.2; rw [hmo] at this; exact this))
              hrelA hunch⟩
          apply hto75 (by decide) hstepsCG
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .ne)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 11 < 256)))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 77 _) (bool_val_valid true))
          exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 11 < 256))) (u8_val_hasType (by decide))
        · rw [ite_eq_right hcapExc] at hcg
          have hfitMax : maxOff.toNat + len.toNat ≤ b.memCap := by
            by_cases h : b.memCap < maxOff.toNat + len.toNat
            · exact absurd ⟨hlen0, h⟩ hcapExc
            · omega
          have hdst_le_max : dst.toNat ≤ maxOff.toNat := by dsimp only [maxOff]; split <;> omega
          have hsrc_le_max : src.toNat ≤ maxOff.toNat := by dsimp only [maxOff]; split <;> omega
          let growth := extendMemory e.memory.size [(maxOff, len)]
          let totalCost := baseCost + growth.cost
          by_cases hoog : e.gas < totalCost
          · rw [ite_eq_left hoog] at hcg
            obtain ⟨stCG, hstepsCG, _, _, hgas0CG, _, _⟩ := hcg
            let after := Memory.cleanupReusing st.nextId stCG
            have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
              rw [hstep_mcopy, hstep_mc_eq, ite_eq_right (by omega : ¬ totalCost ≤ e.gas)]; rfl
            have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
              have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
              rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stCG st.nextId _ hregs_lt)]; exact hgas0CG
            refine ⟨4, after, by decide, ?_,
              stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
                hstep_err (by simp [EvmError.aborts]) hgas0⟩
            apply hto75 (by decide) hstepsCG
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .ne)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 4 < 256)))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 77 _) (bool_val_valid true))
            exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))
          · -- Success: memmoveBytes + update sp and pc
            rw [ite_eq_right hoog] at hcg
            obtain ⟨stCG, hstepsCG, hvCG, hpbCG, hposCG, hnaCG, hregsCG, hmemCG, hgasCG, hmemLenCG,
              hothRegCG, hzeroCG, hltCG, hgeCG, hothACG⟩ := hcg
            let extMem := memoryExtend e.memory growth.expandBy
            have hext_sz : extMem.size = e.memory.size + growth.expandBy := memoryExtend_size e.memory growth.expandBy
            have hnewLen_le_cap : extMem.size ≤ b.memCap := by
              rw [hext_sz]; dsimp only [growth]; rw [extendMemory_single hrel.memAligned]
              simp only [hlen0, ↓reduceIte]
              have hc := ceil32_le_of_le_aligned hfitMax hrel.memCapAligned
              have hle := hrel.memLeCap
              split <;> dsimp only <;> omega
            have hnewLen_align : extMem.size % 32 = 0 := by
              rw [hext_sz]; dsimp only [growth]; rw [extendMemory_single hrel.memAligned]
              simp only [hlen0, ↓reduceIte]
              have hca := ceil32_mod32 (maxOff.toNat + len.toNat)
              have hma := hrel.memAligned
              split <;> dsimp only <;> omega
            have hceil_ge : maxOff.toNat + len.toNat ≤ ceil32 (maxOff.toNat + len.toNat) := by
              unfold ceil32 WORD_BYTES; split <;> omega
            have hfitD : dst.toNat + len.toNat ≤ extMem.size := by
              rw [hext_sz]; dsimp only [growth]; rw [extendMemory_single hrel.memAligned]
              simp only [hlen0, ↓reduceIte]
              split <;> dsimp only <;> omega
            have hfitS : src.toNat + len.toNat ≤ extMem.size := by
              rw [hext_sz]; dsimp only [growth]; rw [extendMemory_single hrel.memAligned]
              simp only [hlen0, ↓reduceIte]
              split <;> dsimp only <;> omega
            have hextEq : ∀ j, j < extMem.size →
                Memory.load stCG (.pointer (.pointer true false u8Ty) ⟨b.memAddr.allocation, b.memAddr.offset + j⟩) =
                  .ok (u8Val (byteAt extMem j).toNat) := by
              intro j hj
              rw [byteAt_memoryExtend]
              by_cases hlt : j < e.memory.size
              · rw [hltCG j hlt, load_eq_of_lookup' (hoth_0_P _ hmem_lt)]
                simpa [memBytePtr, hlt, u8Val] using hrel.memEq j hlt
              · have hge : e.memory.size ≤ j := by omega
                have hltN : j < e.memory.size + growth.expandBy := by omega
                simpa [hlt] using hzeroCG j hge hltN
            have hdst_lt64 : dst.toNat < 2 ^ 64 := by have := hrel.memCapLimit; omega
            have hsrc_lt64 : src.toNat < 2 ^ 64 := by have := hrel.memCapLimit; omega
            have hnaCG_lt : stCG.nextAddress + 64 < Memory.addressLimit := by
              have := hrel.addrHeadroom; have hlim : Memory.addressLimit = 2 ^ 64 := rfl; omega
            have hmem_lt_CG : b.memAddr.allocation < stCG.nextId := by have := hpbCG.1; omega
            have hregs_lt_CG : b.regsAddr.allocation < stCG.nextId := by have := hpbCG.1; omega
            have hnid_lt_CG : st.nextId < stCG.nextId := by have := hpbCG.1; omega
            obtain ⟨stM, hstepsM, hvM, hpbM, hposM, hnaM, hmemM, hbytesM, hothMM, hothAM⟩ :=
              call_memmoveBytes stCG b.memAddr b.memCap dst.toNat src.toNat len.toNat (byteAt extMem)
                hvCG hposCG hnaCG_lt hmemCG hmem_lt_CG
                (by omega) (by omega) hrel.memCapLimit (fun i hi => hextEq (src.toNat + i) (by omega))
            have hregsM : RegsRegion stM b.regsAddr :=
              regsRegion_of_lookup_eq hregsCG (hothAM b.regsAddr.allocation hregs_lt_CG hrel.regsMemDisj)
            have hloadRM : Memory.load stM (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
                .ok (.pointer regsPtrTy b.regsAddr) := by
              rw [load_eq_of_lookup' (show stM.heap.lookup st.nextId = stP.heap.lookup st.nextId by
                rw [hothAM st.nextId hnid_lt_CG (by omega),
                  hothACG st.nextId (by omega) (by omega) (by omega)])]
              exact hloadRP
            have hepSpM : Memory.elementPointer stM (.pointer regsPtrTy b.regsAddr) 1 =
                .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
              regs_elementPointer hvM hregsM (by decide)
            obtain ⟨stS, hstS, hvS, hnidS, hnaS, hregsS, hspS, hothRegS, hothAS⟩ :=
              regs_store_ok hvM hregsM (by decide : 1 < regCount) hsp3_lt64
            have hloadRS : Memory.load stS (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) := by
              rw [load_eq_of_lookup' (hothAS st.nextId (by omega))]; exact hloadRM
            have hepPcS : Memory.elementPointer stS (.pointer regsPtrTy b.regsAddr) 0 =
                .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) :=
              regs_elementPointer hvS hregsS (by decide)
            have hloadPcS : Memory.load stS (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 0⟩) = .ok (u64Val e.pc) := by
              have hoff := hrel.regsReg.1
              rw [hothRegS 0 (by decide),
                load_eq_of_lookup' (hothAM b.regsAddr.allocation (by have := hpbCG.1; omega) hrel.regsMemDisj),
                hothRegCG 0 (by decide) (by decide) (by decide),
                load_eq_of_lookup' (hoth_0_P _ hregs_lt)]
              simpa [regPtr, regPc, hoff, u64Val] using hrel.pcEq
            obtain ⟨stF, hstF, hvF, hnidF, hnaF, hregsF, hpcF, hothRegF, hothAF⟩ :=
              regs_store_ok hvS hregsS (by decide : 0 < regCount) hpc1_lt64
            have hpb_0_F : PreservesHeapBounds st stF :=
              preservesHeapBounds_trans hpb_0_P
                (preservesHeapBounds_trans hpbCG
                  (preservesHeapBounds_trans hpbM
                    (preservesHeapBounds_trans (preservesHeapBounds_of_store hstS) (preservesHeapBounds_of_store hstF))))
            have hoth_0_F : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → id ≠ b.memAddr.allocation →
                stF.heap.lookup id = st.heap.lookup id := by
              intro id hid hnr hnm
              rw [hothAF id hnr, hothAS id hnr, hothAM id (by have := hpbCG.1; omega) hnm,
                hothACG id (by omega) hnr hnm, hoth_0_P id hid]
            let finalMem := memoryWrite extMem dst.toNat (memoryReadBytes extMem src.toNat len.toNat)
            have hfinal_sz : finalMem.size = extMem.size := by
              dsimp only [finalMem]
              have hms : (memoryReadBytes extMem src.toNat len.toNat).size = len.toNat :=
                memoryReadBytes_size extMem src.toNat len.toNat hfitS
              rw [memoryWrite_size extMem dst.toNat _ (by rw [hms]; exact hfitD)]
            have hstackF : StackRegion stF b.stackAddr :=
              stackRegion_of_lookup_eq hrel.stackReg (hoth_0_F _ hstack_lt (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj)
            have hmemF : ByteArray.Region stF ⟨b.memAddr, b.memCap⟩ true :=
              byteRegion_of_lookup_eq hmemM (by rw [hothAF _ (Ne.symm hrel.regsMemDisj), hothAS _ (Ne.symm hrel.regsMemDisj)])
            have hrelAfter : FrameRel (Memory.cleanupReusing st.nextId stF) b
                { e with stack := newStack, memory := finalMem, gas := e.gas - totalCost, pc := e.pc + 1 } 2048 := by
              have hoff := hrel.regsReg.1
              have hreg_eq : ∀ r, r < 10 → r ≠ 0 → r ≠ 1 → r ≠ 2 → r ≠ 3 →
                  Memory.load stF (regPtr b r) = Memory.load st (regPtr b r) := by
                intro r hr h0 h1 h2 h3
                simp only [regPtr, hoff, Nat.zero_add]
                rw [hothRegF r h0, hothRegS r h1,
                  load_eq_of_lookup' (hothAM b.regsAddr.allocation hregs_lt_CG hrel.regsMemDisj),
                  hothRegCG r hr h2 h3, load_eq_of_lookup' (hoth_0_P _ hregs_lt)]
              exact frameRel_of_regs_stack_mem_update hrel hvF
                (hpb_0_F.2 st.nextId (Nat.le_refl _) st.nextAddress hb0)
                hregsF hstackF hmemF (by rw [hfinal_sz]; exact hnewLen_le_cap)
                (by rw [hfinal_sz]; exact hnewLen_align) hpc1_lt32 (by have := hrel.gasBound; omega)
                (fun id hid hnr _ hnm => hoth_0_F id hid hnr hnm)
                (by simpa [regPtr, regPc, hoff, u64Val] using hpcF)
                (by have hlen_eq : newStack.val.length = sp - 3 := by simp [newStack, sp]
                    simp only [regPtr, regSp, hoff, Nat.zero_add, hlen_eq]; rw [hothRegF 1 (by decide)]; exact hspS)
                (by simp only [regPtr, regGas, hoff, Nat.zero_add]
                    rw [hothRegF 2 (by decide), hothRegS 2 (by decide),
                      load_eq_of_lookup' (hothAM b.regsAddr.allocation hregs_lt_CG hrel.regsMemDisj)]
                    exact hgasCG)
                (by simp only [regPtr, regMemLen, hoff, Nat.zero_add, hfinal_sz, hext_sz]
                    rw [hothRegF 3 (by decide), hothRegS 3 (by decide),
                      load_eq_of_lookup' (hothAM b.regsAddr.allocation hregs_lt_CG hrel.regsMemDisj)]
                    exact hmemLenCG)
                (by rw [hreg_eq regMemCap (by decide) (by decide) (by decide) (by decide) (by decide)]; exact hrel.memCapEq)
                (by rw [hreg_eq regCodeLen (by decide) (by decide) (by decide) (by decide) (by decide)]; exact hrel.codeLenEq)
                (by rw [hreg_eq regCalldataLen (by decide) (by decide) (by decide) (by decide) (by decide)]; exact hrel.calldataLenEq)
                (by rw [hreg_eq regReturndataLen (by decide) (by decide) (by decide) (by decide) (by decide)]; exact hrel.returndataLenEq)
                (fun i hi => by
                  have hlen_eq : newStack.val.length = sp - 3 := by simp [newStack, sp]
                  dsimp only [stackPtr]
                  rw [load_eq_of_lookup' (hoth_0_F _ hstack_lt (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj)]
                  have hitem : newStack.val[i]'hi = e.stack.val[3 + i]'(by omega) := by
                    simp only [newStack, List.getElem_drop]
                  rw [hitem, show newStack.val.length - 1 - i = e.stack.val.length - 1 - (3 + i) by omega]
                  exact hrel.stackEq (3 + i) (by omega))
                (fun i hi => by
                  rw [hfinal_sz] at hi
                  simp only [memBytePtr]
                  rw [load_eq_of_lookup' (show stF.heap.lookup b.memAddr.allocation = stM.heap.lookup b.memAddr.allocation by
                    rw [hothAF _ (Ne.symm hrel.regsMemDisj), hothAS _ (Ne.symm hrel.regsMemDisj)])]
                  dsimp only [finalMem]
                  have hms : (memoryReadBytes extMem src.toNat len.toNat).size = len.toNat :=
                    memoryReadBytes_size extMem src.toNat len.toNat hfitS
                  rw [byteAt_memoryWrite extMem dst.toNat _ (by rw [hms]; exact hfitD) i hi, hms]
                  by_cases hin : dst.toNat ≤ i ∧ i < dst.toNat + len.toNat
                  · simp only [hin, ↓reduceIte]
                    rw [byteAt_memoryReadBytes extMem src.toNat len.toNat (i - dst.toNat) hfitS (by omega)]
                    have h := hbytesM (i - dst.toNat) (by omega)
                    rwa [show dst.toNat + (i - dst.toNat) = i by omega] at h
                  · simp only [hin, ↓reduceIte]
                    rw [hothMM i hin]
                    exact hextEq i hi)
            refine ⟨0, Memory.cleanupReusing st.nextId stF, by decide, ?_, ?_⟩
            · apply hto75 (by decide) hstepsCG
              apply mc_block
              apply mc_bind (prim_cmp_u_eval (op := .ne)
                (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 0 < 256)))
                (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType false)
              apply mc_branch_false (ref_local_eval (env_set_self _ 77 _) (bool_val_valid false))
              apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
              apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he60_22, u256Val])) (u256_scalar_valid dst)) hdst_lt64)
                (u64_val_hasType hdst_lt64)
              apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he60_27, u256Val])) (u256_scalar_valid src)) hsrc_lt64)
                (u64_val_hasType hsrc_lt64)
              apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he60_32, u256Val])) (u256_scalar_valid len)) hlen_lt64)
                (u64_val_hasType hlen_lt64)
              apply mc_call (mapM_eval4
                (ref_local_eval (by simp [env_set_ne, he60_2]) (ptr_val_valid _ _ _ _))
                (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hdst_lt64))
                (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hsrc_lt64))
                (ref_local_eval (by simp [env_set_self, u64Val]) (u64_val_valid hlen_lt64)))
                hstepsM unit_val_hasType
              apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he60_5]) (ptr_val_valid _ _ _ _)) hloadRM) (ptr_val_hasType _ _ _ _)
              apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 85 _) (ptr_val_valid _ _ _ _))
                (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSpM) (ptr_val_hasType _ _ _ _)
              apply mc_bind (prim_sub_nat_eval
                (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he60_11, u64Val, sp])) (u64_scalar_valid hsp_lt64))
                (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64))) (by omega) hsp3_lt64) (u64_val_hasType hsp3_lt64)
              apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
                (ref_local_eval (env_set_self _ 87 _) (u64_val_valid hsp3_lt64)) hstS) unit_val_hasType
              apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he60_5]) (ptr_val_valid _ _ _ _)) hloadRS) (ptr_val_hasType _ _ _ _)
              apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 89 _) (ptr_val_valid _ _ _ _))
                (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hepPcS) (ptr_val_hasType _ _ _ _)
              apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 90 _) (ptr_val_valid _ _ _ _)) hloadPcS) (u64_val_hasType hpc_lt64)
              apply mc_bind (prim_add_nat_eval
                (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt64))
                (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hpc1_lt64) (u64_val_hasType hpc1_lt64)
              apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
                (ref_local_eval (env_set_self _ 92 _) (u64_val_valid hpc1_lt64)) hstF) unit_val_hasType
              exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
            · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
              exact ⟨_, by rw [hstep_mcopy, hstep_mc_eq, ite_eq_left (by omega : totalCost ≤ e.gas)]; rfl, hrelAfter⟩

/-! ## Universal `Steps` heap-bound preservation & `StepOutcomeRel` lifting -/

private theorem preservesHeapBounds_of_resourceCleanup (policy : ResourcePolicy) (m : Nat) (st : State) :
    PreservesHeapBounds st (policy.cleanup m st) := by
  cases policy
  · exact ⟨by simp [ResourcePolicy.cleanup, Memory.cleanup], fun _ _ _ hb => heapBoundedBy_of_cleanupReusing hb⟩
  · exact preservesHeapBounds_of_cleanupReusing st m

private theorem preservesHeapBounds_of_invalidate {st st' : State} {w : Bool} {child : Ty}
    {addr : Address} (hinv : Memory.invalidate st w child addr = .ok st') :
    PreservesHeapBounds st st' := by
  unfold Memory.invalidate at hinv
  split at hinv
  · cases hinv
  · cases hlay : child.layout with
    | none => simp only [hlay] at hinv; cases hinv
    | some lay =>
      simp only [hlay] at hinv
      cases hacc : Memory.access st addr lay true <;> rw [hacc] at hinv <;> dsimp only [bind, Except.bind] at hinv
      · cases hinv
      · split at hinv
        · cases hinv
        · cases hinv
          rename_i cell _
          have hlu : st.heap.lookup addr.allocation = some cell := by
            unfold Memory.access at hacc
            cases hlu' : st.heap.lookup addr.allocation with
            | none => simp [hlu'] at hacc
            | some c0 =>
              simp only [hlu'] at hacc
              cases hl0 : c0.type.layout with
              | none => simp [hl0] at hacc
              | some s0 =>
                simp only [hl0] at hacc
                split at hacc; · cases hacc
                split at hacc; · cases hacc
                cases hacc; rfl
          have hc_mem : (addr.allocation, cell) ∈ st.heap := Heap.lookup_mem st.heap addr.allocation cell hlu
          refine ⟨Nat.le_refl _, fun bound _ addrBound hb => ?_⟩
          intro entry hmem hkeep
          rcases List.mem_map.mp hmem with ⟨item, hitem, heq⟩
          by_cases h1 : item.1 = addr.allocation
          · rw [ite_eq_left h1] at heq; subst heq
            exact hb (addr.allocation, cell) hc_mem hkeep
          · rw [ite_eq_right h1] at heq; subst heq
            exact hb item hitem hkeep

private theorem prim_eval_preservesHeapBounds (prim : MemoryAir.Prim) (args : List Value)
    (env : MemoryAir.Env) (st : State) :
    PreservesHeapBounds st (prim.eval args env st).2 := by
  have hcopyByte : ∀ {before after : State} {src tgt : Address} {idx : Nat},
      PreservesHeapBounds st before →
      Memory.ByteRange.copyByte before src tgt idx = .ok after →
      PreservesHeapBounds st after := by
    intro before after src tgt idx hpre hcb
    rcases Memory.ByteRange.copyByte_success hcb with ⟨bits, _, hst⟩ | ⟨_, hinv⟩
    · exact preservesHeapBounds_trans hpre (preservesHeapBounds_of_store hst)
    · exact preservesHeapBounds_trans hpre (preservesHeapBounds_of_invalidate hinv)
  cases prim with
  | copyBytes target source =>
    unfold MemoryAir.Prim.eval MemoryAir.evalByteTransfer
    dsimp only
    split
    · exact Memory.ByteRange.copy_preserves (PreservesHeapBounds st) hcopyByte st _ _ (preservesHeapBounds_refl st)
    · exact preservesHeapBounds_refl st
    · exact preservesHeapBounds_refl st
  | moveBytes target source =>
    unfold MemoryAir.Prim.eval MemoryAir.evalByteTransfer
    dsimp only
    split
    · exact Memory.ByteRange.move_preserves (PreservesHeapBounds st) hcopyByte st _ _ (preservesHeapBounds_refl st)
    · exact preservesHeapBounds_refl st
    · exact preservesHeapBounds_refl st
  | invalidateSlice target =>
    unfold MemoryAir.Prim.eval MemoryAir.evalSliceInvalidation
    dsimp only
    split
    · exact Memory.SliceInvalidation.preserves (PreservesHeapBounds st)
        (fun hpre hinv => preservesHeapBounds_trans hpre (preservesHeapBounds_of_invalidate hinv))
        st _ (preservesHeapBounds_refl st)
    · exact preservesHeapBounds_refl st
  | alloc child =>
    unfold MemoryAir.Prim.eval
    cases htr : (MemoryAir.Prim.alloc child).transition args env st with
    | error _ => exact preservesHeapBounds_refl st
    | ok pair => exact preservesHeapBounds_of_alloc htr
  | store ptr valRef =>
    unfold MemoryAir.Prim.eval
    cases htr : (MemoryAir.Prim.store ptr valRef).transition args env st with
    | error _ => exact preservesHeapBounds_refl st
    | ok pair =>
      dsimp only
      unfold MemoryAir.Prim.transition at htr
      dsimp only [bind, Except.bind] at htr
      cases hp : ptr.eval env <;> rw [hp] at htr <;> dsimp only at htr
      · cases htr
      · cases hv : valRef.eval env <;> rw [hv] at htr <;> dsimp only at htr
        · cases htr
        · cases hst : Memory.store st _ _ <;> rw [hst] at htr <;> dsimp only at htr
          · cases htr
          · cases htr; exact preservesHeapBounds_of_store hst
  | wordByteStore ord ptr valRef =>
    unfold MemoryAir.Prim.eval
    cases htr : (MemoryAir.Prim.wordByteStore ord ptr valRef).transition args env st with
    | error _ => exact preservesHeapBounds_refl st
    | ok pair =>
      dsimp only
      unfold MemoryAir.Prim.transition at htr
      dsimp only [bind, Except.bind] at htr
      cases hp : ptr.eval env <;> rw [hp] at htr <;> dsimp only at htr
      · cases htr
      · cases hv : valRef.eval env <;> rw [hv] at htr <;> dsimp only at htr
        · cases htr
        · cases hwr : Memory.ByteAccess.write ord st _ _ <;> rw [hwr] at htr <;> dsimp only at htr
          · cases htr
          · cases htr
            obtain ⟨wp, wv, hst⟩ := Memory.ByteAccess.write_store ord st _ _ _ hwr
            exact preservesHeapBounds_of_store hst
  | _ =>
    unfold MemoryAir.Prim.eval
    cases htr : MemoryAir.Prim.transition _ args env st with
    | error _ => exact preservesHeapBounds_refl st
    | ok pair =>
      dsimp only
      unfold MemoryAir.Prim.transition at htr
      dsimp only [bind, Except.bind] at htr
      repeat' first | split at htr | cases htr
      all_goals try exact preservesHeapBounds_refl st

private theorem control_jump_state (sem : Control.Semantics Ty Prim MemoryAir.Ref Value Fault State)
    (target : Nat) (v : Value) (env : Control.Env Value) (st : State)
    (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)) :
    (Control.Machine.jump sem target v env st frames).state = st := by
  induction frames with
  | nil => rfl
  | cons f rest ih =>
    cases f with
    | block id ty next =>
      unfold Control.Machine.jump
      by_cases h1 : target = id
      · simp only [h1, ↓reduceIte]
        by_cases h2 : sem.hasType v ty <;> simp [h2, Control.Machine.Execution.state, Control.Outcome.state]
      · simp only [h1, ↓reduceIte]; exact ih
    | loop id body =>
      unfold Control.Machine.jump
      by_cases h1 : target = id
      · simp [h1, Control.Machine.Execution.state, Control.Outcome.state]
      · simp only [h1, ↓reduceIte]; exact ih

private theorem control_backedge_state (sem : Control.Semantics Ty Prim MemoryAir.Ref Value Fault State)
    (target : Nat) (env : Control.Env Value) (st : State)
    (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)) :
    (Control.Machine.backedge sem target env st frames).state = st := by
  induction frames with
  | nil => rfl
  | cons f rest ih =>
    cases f with
    | block id ty next =>
      unfold Control.Machine.backedge
      by_cases h1 : target = id
      · simp [h1, Control.Machine.Execution.state, Control.Outcome.state]
      · simp only [h1, ↓reduceIte]; exact ih
    | loop id body =>
      unfold Control.Machine.backedge
      by_cases h1 : target = id
      · simp [h1, Control.Machine.Execution.state]
      · simp only [h1, ↓reduceIte]; exact ih

private theorem local_step_preservesHeapBounds (args : List Value) (cursor : Local) :
    PreservesHeapBounds cursor.state (Control.Machine.step localSemantics args cursor).state := by
  rcases cursor with ⟨code, env, st, frames⟩
  unfold Control.Machine.step
  cases code with
  | bind id ty prim next =>
    cases prim with
    | memory op =>
      dsimp only [localSemantics]
      have hpb := prim_eval_preservesHeapBounds op args env st
      cases h : op.eval args env st with
      | mk res after =>
        rw [h] at hpb
        cases res with
        | error _ => exact hpb
        | ok v =>
          by_cases ht : MemoryAir.semantics.hasType v ty <;>
            simp [ht, hpb, Control.Machine.Execution.state, Control.Outcome.state]
    | call _ _ =>
      dsimp only [localSemantics, Control.Machine.Execution.state, Control.Outcome.state]
      exact preservesHeapBounds_refl st
  | branch cond yes no =>
    dsimp only [localSemantics]
    cases MemoryAir.semantics.evalRef cond env with
    | error _ => exact preservesHeapBounds_refl st
    | ok v =>
      dsimp only
      cases MemoryAir.semantics.truth v with
      | none => exact preservesHeapBounds_refl st
      | some b => cases b <;> exact preservesHeapBounds_refl st
  | block id ty body after =>
    exact preservesHeapBounds_refl st
  | jump target val =>
    dsimp only [localSemantics]
    cases MemoryAir.semantics.evalRef val env with
    | error _ => exact preservesHeapBounds_refl st
    | ok v =>
      rw [control_jump_state]
      exact preservesHeapBounds_refl st
  | loop _ id body =>
    exact preservesHeapBounds_refl st
  | «repeat» _ target =>
    rw [control_backedge_state]
    exact preservesHeapBounds_refl st
  | ret val =>
    dsimp only [localSemantics]
    cases MemoryAir.semantics.evalRef val env <;> exact preservesHeapBounds_refl st

private theorem unwind_preservesHeapBounds (fault : Fault) (st : State) (callers : List Caller)
    (policy : ResourcePolicy) :
    PreservesHeapBounds st (unwind fault st callers policy).state := by
  induction callers generalizing st with
  | nil => exact preservesHeapBounds_refl st
  | cons c rest ih =>
    exact preservesHeapBounds_trans (preservesHeapBounds_of_resourceCleanup policy c.activation.mark st) (ih _)

private theorem step_preservesHeapBounds (program : Program) (config : Config) :
    PreservesHeapBounds config.active.control.state (MemoryCallMachine.step program config).state := by
  unfold MemoryCallMachine.step
  dsimp only
  split
  · split
    · exact preservesHeapBounds_trans
        (preservesHeapBounds_of_resourceCleanup config.resources config.active.mark _)
        (unwind_preservesHeapBounds _ _ config.callers config.resources)
    · split
      · exact preservesHeapBounds_trans
          (preservesHeapBounds_of_resourceCleanup config.resources config.active.mark _)
          (unwind_preservesHeapBounds _ _ config.callers config.resources)
      · split
        · exact preservesHeapBounds_refl _
        · exact preservesHeapBounds_trans
            (preservesHeapBounds_of_resourceCleanup config.resources config.active.mark _)
            (unwind_preservesHeapBounds _ _ config.callers config.resources)
  · have hloc := local_step_preservesHeapBounds config.active.arguments config.active.control
    cases h : Control.Machine.step localSemantics config.active.arguments config.active.control with
    | suspended next =>
      rw [h] at hloc; exact hloc
    | finished fin =>
      rw [h] at hloc
      cases fin with
      | returned v after =>
        dsimp only [Control.Machine.Execution.state, Control.Outcome.state] at hloc
        unfold returned
        have hcl := preservesHeapBounds_of_resourceCleanup config.resources config.active.mark after
        by_cases ht : (!v.hasType config.active.returnType) = true
        · simp only [ht]
          exact preservesHeapBounds_trans hloc (preservesHeapBounds_trans hcl (unwind_preservesHeapBounds _ _ _ _))
        · simp only [ht]
          cases config.callers with
          | nil => exact preservesHeapBounds_trans hloc hcl
          | cons c rest =>
            by_cases hct : v.hasType c.resultType = true
            · simp only [hct]; exact preservesHeapBounds_trans hloc hcl
            · simp only [hct]
              exact preservesHeapBounds_trans hloc
                (preservesHeapBounds_trans hcl
                  (preservesHeapBounds_trans (preservesHeapBounds_of_resourceCleanup config.resources c.activation.mark _)
                    (unwind_preservesHeapBounds _ _ _ _)))
      | fault f after =>
        dsimp only [Control.Machine.Execution.state, Control.Outcome.state] at hloc
        exact preservesHeapBounds_trans hloc
          (preservesHeapBounds_trans (preservesHeapBounds_of_resourceCleanup config.resources config.active.mark after)
            (unwind_preservesHeapBounds _ _ _ _))
      | jumped _ _ _ after =>
        dsimp only [Control.Machine.Execution.state, Control.Outcome.state] at hloc
        exact preservesHeapBounds_trans hloc
          (preservesHeapBounds_trans (preservesHeapBounds_of_resourceCleanup config.resources config.active.mark after)
            (unwind_preservesHeapBounds _ _ _ _))

/-- Every `MemoryCallMachine.Steps` execution preserves `PreservesHeapBounds` from its starting state
    to its ending state (allocations only get newer IDs, stores preserve shape, cleanup only drops newer IDs). -/
theorem steps_preservesHeapBounds {program : Program} {first last : Execution}
    (hsteps : Steps program first last) :
    PreservesHeapBounds first.state last.state := by
  induction hsteps with
  | refl e => exact preservesHeapBounds_refl e.state
  | step cfg _ ih => exact preservesHeapBounds_trans (step_preservesHeapBounds program cfg) ih

/-- Lift a callee's `StepOutcomeRel stP stC b status e H` back to the caller's
    `StepOutcomeRel st (cleanupReusing st.nextId stC) b status e H'` after reclaiming
    the caller's temporary prologue allocations. -/
theorem stepOutcomeRel_lift_cleanup {st stP stC : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {status H H' : Nat} {fnId : Nat} {args : List Value}
    (hrel : FrameRel st b e H')
    (hH' : H' ≤ 4096)
    (hpbP : PreservesHeapBounds st stP)
    (hpresP : CallerHeapUnchanged st stP)
    (hsteps : Steps Generated.functions (start Generated.functions fnId args stP .reuse)
      (.finished (.ok (u8Val status)) stC))
    (hout : StepOutcomeRel stP stC b status e H) :
    StepOutcomeRel st (Memory.cleanupReusing st.nextId stC) b status e H' := by
  have hstartState : (start Generated.functions fnId args stP .reuse).state = stP := by
    unfold start
    cases Generated.functions[fnId]? with
    | none => rfl
    | some fn => by_cases h : fn.accepts args stP <;> simp [h, Execution.state]
  have hpbC : PreservesHeapBounds stP stC := by
    have := steps_preservesHeapBounds hsteps
    rwa [hstartState] at this
  have hpb_0_C : PreservesHeapBounds st stC := preservesHeapBounds_trans hpbP hpbC
  have hb0 := heapBoundedBy_of_valid st hrel.stateValid
  have hbC : HeapBoundedBy stC.heap st.nextId st.nextAddress :=
    hpb_0_C.2 st.nextId (Nat.le_refl _) st.nextAddress hb0
  let after := Memory.cleanupReusing st.nextId stC
  have hnaAfter : after.nextAddress ≤ max 8 st.nextAddress := cleanupReusing_nextAddress_le hbC
  have hheadAfter : after.nextAddress + H' < Memory.addressLimit := by
    have := hrel.addrHeadroom; have hlim : Memory.addressLimit = 2 ^ 64 := rfl; omega
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hcode_lt : b.codeAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.codeReg
  have hjd_lt : b.validJdAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.jdReg
  have hcd_lt : b.calldataAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.calldataReg
  have hrd_lt : b.returndataAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.returndataReg
  have liftFrame : ∀ {e' : Evm .fusaka Nat}, FrameRel stC b e' H → FrameRel after b e' H' := by
    intro e' hr
    have hluR := cleanupReusing_lookup_lt stC st.nextId _ hregs_lt
    have hluS := cleanupReusing_lookup_lt stC st.nextId _ hstack_lt
    have hluM := cleanupReusing_lookup_lt stC st.nextId _ hmem_lt
    have hluC := cleanupReusing_lookup_lt stC st.nextId _ hcode_lt
    have hluJ := cleanupReusing_lookup_lt stC st.nextId _ hjd_lt
    have hluCD := cleanupReusing_lookup_lt stC st.nextId _ hcd_lt
    have hluRD := cleanupReusing_lookup_lt stC st.nextId _ hrd_lt
    exact {
      stateValid := cleanupReusing_valid stC st.nextId hr.stateValid
      addrPos := cleanupReusing_nextAddress_pos st.nextId stC
      addrHeadroom := hheadAfter
      running := hr.running
      noError := hr.noError
      noOutput := hr.noOutput
      pcBound := hr.pcBound
      gasBound := hr.gasBound
      memAligned := hr.memAligned
      memLeCap := hr.memLeCap
      memCapAligned := hr.memCapAligned
      memCapLimit := hr.memCapLimit
      codeBound := hr.codeBound
      calldataBound := hr.calldataBound
      returndataBound := hr.returndataBound
      regsReg := regsRegion_of_lookup_eq hr.regsReg hluR
      stackReg := stackRegion_of_lookup_eq hr.stackReg hluS
      memReg := byteRegion_of_lookup_eq hr.memReg hluM
      codeReg := byteRegion_of_lookup_eq hr.codeReg hluC
      jdReg := byteRegion_of_lookup_eq hr.jdReg hluJ
      calldataReg := byteRegion_of_lookup_eq hr.calldataReg hluCD
      returndataReg := byteRegion_of_lookup_eq hr.returndataReg hluRD
      regsStackDisj := hr.regsStackDisj
      regsMemDisj := hr.regsMemDisj
      stackMemDisj := hr.stackMemDisj
      regsReadonlyDisj := hr.regsReadonlyDisj
      stackReadonlyDisj := hr.stackReadonlyDisj
      memReadonlyDisj := hr.memReadonlyDisj
      pcEq := by rw [regPtr, load_eq_of_lookup' hluR]; exact hr.pcEq
      spEq := by rw [regPtr, load_eq_of_lookup' hluR]; exact hr.spEq
      gasEq := by rw [regPtr, load_eq_of_lookup' hluR]; exact hr.gasEq
      memLenEq := by rw [regPtr, load_eq_of_lookup' hluR]; exact hr.memLenEq
      memCapEq := by rw [regPtr, load_eq_of_lookup' hluR]; exact hr.memCapEq
      codeLenEq := by rw [regPtr, load_eq_of_lookup' hluR]; exact hr.codeLenEq
      calldataLenEq := by rw [regPtr, load_eq_of_lookup' hluR]; exact hr.calldataLenEq
      returndataLenEq := by rw [regPtr, load_eq_of_lookup' hluR]; exact hr.returndataLenEq
      stackEq := fun i hi => by rw [stackPtr, load_eq_of_lookup' hluS]; exact hr.stackEq i hi
      memEq := fun i hi => by rw [memBytePtr, load_eq_of_lookup' hluM]; exact hr.memEq i hi
      codeEq := fun i hi => by rw [codeBytePtr, load_eq_of_lookup' hluC]; exact hr.codeEq i hi
      jdEq := fun i hi => by rw [jdBytePtr, load_eq_of_lookup' hluJ]; exact hr.jdEq i hi
      jdConsistent := hr.jdConsistent
      calldataEq := fun i hi => by rw [calldataBytePtr, load_eq_of_lookup' hluCD]; exact hr.calldataEq i hi
      returndataEq := fun i hi => by rw [returndataBytePtr, load_eq_of_lookup' hluRD]; exact hr.returndataEq i hi
    }
  have hluR := cleanupReusing_lookup_lt stC st.nextId _ hregs_lt
  have hluM := cleanupReusing_lookup_lt stC st.nextId _ hmem_lt
  unfold StepOutcomeRel at hout ⊢
  by_cases h0 : status = statusRunning
  · simp only [h0, ↓reduceIte] at hout ⊢
    obtain ⟨e', hstep, hfr⟩ := hout
    exact ⟨e', hstep, liftFrame hfr⟩
  · simp only [h0, ↓reduceIte] at hout ⊢
    by_cases h1 : status = statusStop
    · simp only [h1, ↓reduceIte] at hout ⊢
      obtain ⟨e', hstep, hrun, herr, hout0, hgas⟩ := hout
      exact ⟨e', hstep, hrun, herr, hout0, by rw [regPtr, load_eq_of_lookup' hluR]; exact hgas⟩
    · simp only [h1, ↓reduceIte] at hout ⊢
      by_cases h2 : status = statusRet
      · simp only [h2, ↓reduceIte] at hout ⊢
        obtain ⟨e', off, sz, hstep, hrun, herr, hgas, hoff, hsz, ⟨hszEq, hslice⟩⟩ := hout
        exact ⟨e', off, sz, hstep, hrun, herr,
          by rw [regPtr, load_eq_of_lookup' hluR]; exact hgas,
          by rw [regPtr, load_eq_of_lookup' hluR]; exact hoff,
          by rw [regPtr, load_eq_of_lookup' hluR]; exact hsz,
          hszEq, fun i hi => by rw [memBytePtr, load_eq_of_lookup' hluM]; exact hslice i hi⟩
      · simp only [h2, ↓reduceIte] at hout ⊢
        by_cases h3 : status = statusRevert
        · simp only [h3, ↓reduceIte] at hout ⊢
          obtain ⟨e', off, sz, hstep, hrun, herr, hgas, hoff, hsz, ⟨hszEq, hslice⟩⟩ := hout
          exact ⟨e', off, sz, hstep, hrun, herr,
            by rw [regPtr, load_eq_of_lookup' hluR]; exact hgas,
            by rw [regPtr, load_eq_of_lookup' hluR]; exact hoff,
            by rw [regPtr, load_eq_of_lookup' hluR]; exact hsz,
            hszEq, fun i hi => by rw [memBytePtr, load_eq_of_lookup' hluM]; exact hslice i hi⟩
        · simp only [h3, ↓reduceIte] at hout ⊢
          by_cases h10 : status = statusHostOp
          · simp only [h10, ↓reduceIte] at hout ⊢
            obtain ⟨hpc, hhb, hfr, hunchC⟩ := hout
            exact ⟨hpc, hhb, liftFrame hfr, fun id hid => by
              rw [cleanupReusing_lookup_lt stC st.nextId id hid, hunchC id (by have := hpbP.1; omega), hpresP id hid]⟩
          · simp only [h10, ↓reduceIte] at hout ⊢
            by_cases h11 : status = statusMemCapExceeded
            · simp only [h11, ↓reduceIte] at hout ⊢
              obtain ⟨hmg, hfr, hunchC⟩ := hout
              exact ⟨hmg, liftFrame hfr, fun id hid => by
                rw [cleanupReusing_lookup_lt stC st.nextId id hid, hunchC id (by have := hpbP.1; omega), hpresP id hid]⟩
            · simp only [h11, ↓reduceIte] at hout ⊢
              obtain ⟨herr, hgas0⟩ := hout
              exact ⟨herr, by rw [regPtr, load_eq_of_lookup' hluR]; exact hgas0⟩

/-- Downgrade `FrameRel st b e H'` across a caller prologue that only allocates temporary locals
    and preserves all existing caller allocations. -/
theorem frameRel_prologue_downgrade {st stP : State} {b : FrameBuffers} {e : Evm .fusaka Nat}
    {H H' delta : Nat}
    (hrel : FrameRel st b e H')
    (hvP : stP.valid = true) (hposP : 0 < stP.nextAddress)
    (hnaP : stP.nextAddress ≤ st.nextAddress + delta)
    (hH : H + delta ≤ H')
    (hpresP : CallerHeapUnchanged st stP) :
    FrameRel stP b e H := by
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hcode_lt : b.codeAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.codeReg
  have hjd_lt : b.validJdAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.jdReg
  have hcd_lt : b.calldataAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.calldataReg
  have hrd_lt : b.returndataAddr.allocation < st.nextId := by simpa using byteRegion_alloc_lt hrel.stateValid hrel.returndataReg
  exact {
    stateValid := hvP
    addrPos := hposP
    addrHeadroom := by have := hrel.addrHeadroom; omega
    running := hrel.running
    noError := hrel.noError
    noOutput := hrel.noOutput
    pcBound := hrel.pcBound
    gasBound := hrel.gasBound
    memAligned := hrel.memAligned
    memLeCap := hrel.memLeCap
    memCapAligned := hrel.memCapAligned
    memCapLimit := hrel.memCapLimit
    codeBound := hrel.codeBound
    calldataBound := hrel.calldataBound
    returndataBound := hrel.returndataBound
    regsReg := regsRegion_of_lookup_eq hrel.regsReg (hpresP _ hregs_lt)
    stackReg := stackRegion_of_lookup_eq hrel.stackReg (hpresP _ hstack_lt)
    memReg := byteRegion_of_lookup_eq hrel.memReg (hpresP _ hmem_lt)
    codeReg := byteRegion_of_lookup_eq hrel.codeReg (hpresP _ hcode_lt)
    jdReg := byteRegion_of_lookup_eq hrel.jdReg (hpresP _ hjd_lt)
    calldataReg := byteRegion_of_lookup_eq hrel.calldataReg (hpresP _ hcd_lt)
    returndataReg := byteRegion_of_lookup_eq hrel.returndataReg (hpresP _ hrd_lt)
    regsStackDisj := hrel.regsStackDisj
    regsMemDisj := hrel.regsMemDisj
    stackMemDisj := hrel.stackMemDisj
    regsReadonlyDisj := hrel.regsReadonlyDisj
    stackReadonlyDisj := hrel.stackReadonlyDisj
    memReadonlyDisj := hrel.memReadonlyDisj
    pcEq := by rw [regPtr, load_eq_of_lookup' (hpresP _ hregs_lt)]; exact hrel.pcEq
    spEq := by rw [regPtr, load_eq_of_lookup' (hpresP _ hregs_lt)]; exact hrel.spEq
    gasEq := by rw [regPtr, load_eq_of_lookup' (hpresP _ hregs_lt)]; exact hrel.gasEq
    memLenEq := by rw [regPtr, load_eq_of_lookup' (hpresP _ hregs_lt)]; exact hrel.memLenEq
    memCapEq := by rw [regPtr, load_eq_of_lookup' (hpresP _ hregs_lt)]; exact hrel.memCapEq
    codeLenEq := by rw [regPtr, load_eq_of_lookup' (hpresP _ hregs_lt)]; exact hrel.codeLenEq
    calldataLenEq := by rw [regPtr, load_eq_of_lookup' (hpresP _ hregs_lt)]; exact hrel.calldataLenEq
    returndataLenEq := by rw [regPtr, load_eq_of_lookup' (hpresP _ hregs_lt)]; exact hrel.returndataLenEq
    stackEq := fun i hi => by rw [stackPtr, load_eq_of_lookup' (hpresP _ hstack_lt)]; exact hrel.stackEq i hi
    memEq := fun i hi => by rw [memBytePtr, load_eq_of_lookup' (hpresP _ hmem_lt)]; exact hrel.memEq i hi
    codeEq := fun i hi => by rw [codeBytePtr, load_eq_of_lookup' (hpresP _ hcode_lt)]; exact hrel.codeEq i hi
    jdEq := fun i hi => by rw [jdBytePtr, load_eq_of_lookup' (hpresP _ hjd_lt)]; exact hrel.jdEq i hi
    jdConsistent := hrel.jdConsistent
    calldataEq := fun i hi => by rw [calldataBytePtr, load_eq_of_lookup' (hpresP _ hcd_lt)]; exact hrel.calldataEq i hi
    returndataEq := fun i hi => by rw [returndataBytePtr, load_eq_of_lookup' (hpresP _ hrd_lt)]; exact hrel.returndataEq i hi
  }

/-! ## Function 21: `fn_stepMemory` (`MLOAD`, `MSTORE`, `MSTORE8`, `MCOPY`, `RETURN`, `REVERT`) -/

private theorem fn_stepMemory_lookup :
    Generated.functions[FunctionId.fn_stepMemory]? = some fn_stepMemory := rfl

private theorem nat_and_255_eq_mod (n : Nat) : n &&& 255 = n % 256 := by
  have h : 255 = 2 ^ 8 - 1 := rfl
  rw [h, Nat.and_two_pow_sub_one_eq_mod]

private theorem ethlib_mloadStep_lt1 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 1) :
    mloadStep e = .error .stackUnderflow := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ _ => simp at hsp

private theorem ethlib_mstoreStep_lt2 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 2) :
    mstoreStep e = .error .stackUnderflow := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ r1 => cases r1 with | nil => rfl | cons _ _ => simp only [List.length_cons] at hsp; omega

private theorem ethlib_mstore8Step_lt2 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 2) :
    mstore8Step e = .error .stackUnderflow := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ r1 => cases r1 with | nil => rfl | cons _ _ => simp only [List.length_cons] at hsp; omega

private theorem ethlib_returnStep_lt2 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 2) :
    returnStep e = .error .stackUnderflow := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ r1 => cases r1 with | nil => rfl | cons _ _ => simp only [List.length_cons] at hsp; omega

private theorem ethlib_revertStep_lt2 (e : Evm .fusaka Nat) (hsp : e.stack.val.length < 2) :
    revertStep e = .error .stackUnderflow := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => rfl
  | cons _ r1 => cases r1 with | nil => rfl | cons _ _ => simp only [List.length_cons] at hsp; omega



private theorem ethlib_mloadStep_ge1 (e : Evm .fusaka Nat) (hsp : 1 ≤ e.stack.val.length) :
    let off := e.stack.val[0]'(by omega)
    let growth := extendMemory e.memory.size [(off, (32 : U256))]
    let totalCost := 3 + growth.cost
    mloadStep e =
      if totalCost ≤ e.gas then
        let newMem := memoryExtend e.memory growth.expandBy
        let w := loadWord (memoryReadBytes newMem off.toNat 32) 0 32
        .ok { e with
          stack := ⟨w :: e.stack.val.drop 1, by have := e.stack.property; simp; omega⟩
          memory := newMem
          gas := e.gas - totalCost
          pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons off rest =>
    dsimp only
    unfold mloadStep popWord pushWord EthLib.Execution.Evm.advance
    have hb : GasCosts.OPCODE_MLOAD_BASE = 3 := rfl
    have hne : rest.length ≠ STACK_LIMIT := by simp only [List.length_cons] at hlen; omega
    simp only [Stack.pop, Stack.push, hb, bind, Except.bind, pure, Except.pure, ethlib_chargeGasAndMemory_nat, List.getElem_cons_zero, List.getElem_cons_succ]
    by_cases h : 3 + (extendMemory mem.size [(off, 32)]).cost ≤ gas
    · simp only [h, hne, ↓reduceDIte, ↓reduceIte, List.drop]
    · simp only [h, ↓reduceIte]

private theorem ethlib_mstoreStep_ge2 (e : Evm .fusaka Nat) (hsp : 2 ≤ e.stack.val.length) :
    let off := e.stack.val[0]'(by omega)
    let val := e.stack.val[1]'(by omega)
    let growth := extendMemory e.memory.size [(off, (32 : U256))]
    let totalCost := 3 + growth.cost
    mstoreStep e =
      if totalCost ≤ e.gas then
        let newMem := memoryExtend e.memory growth.expandBy
        .ok { e with
          stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
          memory := memoryWrite newMem off.toNat (wordBytes val)
          gas := e.gas - totalCost
          pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons off r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons val rest =>
      dsimp only
      unfold mstoreStep popWord EthLib.Execution.Evm.advance
      have hb : GasCosts.OPCODE_MSTORE_BASE = 3 := rfl
      simp only [Stack.pop, hb, bind, Except.bind, pure, Except.pure, ethlib_chargeGasAndMemory_nat, List.getElem_cons_zero, List.getElem_cons_succ]
      by_cases h : 3 + (extendMemory mem.size [(off, 32)]).cost ≤ gas
      · simp only [h, ↓reduceIte]; rfl
      · simp only [h, ↓reduceIte]

private theorem ethlib_mstore8Step_ge2 (e : Evm .fusaka Nat) (hsp : 2 ≤ e.stack.val.length) :
    let off := e.stack.val[0]'(by omega)
    let val := e.stack.val[1]'(by omega)
    let growth := extendMemory e.memory.size [(off, (1 : U256))]
    let totalCost := 3 + growth.cost
    mstore8Step e =
      if totalCost ≤ e.gas then
        let newMem := memoryExtend e.memory growth.expandBy
        .ok { e with
          stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
          memory := memoryWrite newMem off.toNat ⟨#[UInt8.ofNat val.toNat]⟩
          gas := e.gas - totalCost
          pc := e.pc + 1 }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons off r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons val rest =>
      dsimp only
      unfold mstore8Step popWord EthLib.Execution.Evm.advance
      have hb : GasCosts.OPCODE_MSTORE8_BASE = 3 := rfl
      simp only [Stack.pop, hb, bind, Except.bind, pure, Except.pure, ethlib_chargeGasAndMemory_nat, List.getElem_cons_zero, List.getElem_cons_succ]
      by_cases h : 3 + (extendMemory mem.size [(off, 1)]).cost ≤ gas
      · simp only [h, ↓reduceIte]; rfl
      · simp only [h, ↓reduceIte]

private theorem ethlib_returnStep_ge2 (e : Evm .fusaka Nat) (hsp : 2 ≤ e.stack.val.length) :
    let off := e.stack.val[0]'(by omega)
    let sz := e.stack.val[1]'(by omega)
    let growth := extendMemory e.memory.size [(off, sz)]
    let totalCost := 0 + growth.cost
    returnStep e =
      if totalCost ≤ e.gas then
        let newMem := memoryExtend e.memory growth.expandBy
        .ok { e with
          stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
          memory := newMem
          gas := e.gas - totalCost
          output := memoryReadBytes newMem off.toNat sz.toNat
          running := false }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons off r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons sz rest =>
      dsimp only
      unfold returnStep haltWithOutput popWord
      simp only [Stack.pop, bind, Except.bind, pure, Except.pure, ethlib_chargeGasAndMemory_nat, List.getElem_cons_zero, List.getElem_cons_succ]
      by_cases h : 0 + (extendMemory mem.size [(off, sz)]).cost ≤ gas
      · simp only [h, ↓reduceIte]; rfl
      · simp only [h, ↓reduceIte]

private theorem ethlib_revertStep_ge2 (e : Evm .fusaka Nat) (hsp : 2 ≤ e.stack.val.length) :
    let off := e.stack.val[0]'(by omega)
    let sz := e.stack.val[1]'(by omega)
    let growth := extendMemory e.memory.size [(off, sz)]
    let totalCost := 0 + growth.cost
    revertStep e =
      if totalCost ≤ e.gas then
        let newMem := memoryExtend e.memory growth.expandBy
        .ok { e with
          stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
          memory := newMem
          gas := e.gas - totalCost
          output := memoryReadBytes newMem off.toNat sz.toNat
          running := false
          error := some .revert }
      else .error .outOfGas := by
  rcases e with ⟨pc, ⟨items, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  cases items with
  | nil => simp at hsp
  | cons off r1 =>
    cases r1 with
    | nil => simp at hsp
    | cons sz rest =>
      dsimp only
      unfold revertStep haltWithOutput popWord
      simp only [Stack.pop, bind, Except.bind, pure, Except.pure, ethlib_chargeGasAndMemory_nat, List.getElem_cons_zero, List.getElem_cons_succ]
      by_cases h : 0 + (extendMemory mem.size [(off, sz)]).cost ≤ gas
      · simp only [h, ↓reduceIte]; rfl
      · simp only [h, ↓reduceIte]

private theorem unwind_is_error (fault : Fault) (st : State) (callers : List Caller) (policy : ResourcePolicy) :
    ∃ f s, unwind fault st callers policy = .finished (.error f) s := by
  induction callers generalizing st with
  | nil => exact ⟨fault, st, rfl⟩
  | cons c rest ih => exact ih _

theorem steps_finished_u8_lt {fnId : Nat} {args : List Value} {st after : State} {status : Nat}
    {fn : Function}
    (hfn : Generated.functions[fnId]? = some fn)
    (hret : fn.returnType = u8Ty)
    (hsteps : Steps Generated.functions (start Generated.functions fnId args st .reuse)
      (.finished (.ok (u8Val status)) after)) :
    status < 256 := by
  let P : Execution → Prop := fun ex =>
    match ex with
    | .suspended cfg => (cfg.callers.getLast?.map (·.activation.returnType)).getD cfg.active.returnType = u8Ty
    | .finished (.ok v) _ => v.hasType u8Ty = true
    | .finished (.error _) _ => True
  have hunw : ∀ f s cs pol, P (unwind f s cs pol) := fun f s cs pol => by
    obtain ⟨f', s', heq⟩ := unwind_is_error f s cs pol
    rw [heq]; trivial
  have hroot : ∀ {first last : Execution}, Steps Generated.functions first last → P first → P last := by
    intro first last hs
    induction hs with
    | refl _ => intro h; exact h
    | step cfg _ ih =>
      intro hinv
      apply ih
      unfold MemoryCallMachine.step
      dsimp only
      split
      · split
        · exact hunw _ _ _ _
        · split
          · exact hunw _ _ _ _
          · split
            · dsimp only [P] at hinv ⊢
              cases hcs : cfg.callers with
              | nil => simp [hcs] at hinv ⊢; exact hinv
              | cons c rest =>
                simp only [hcs] at hinv ⊢
                cases hgl : (c :: rest).getLast? with
                | none => simp at hgl
                | some lastC =>
                  simp only [List.getLast?_cons_cons, hgl, Option.map_some, Option.getD_some] at hinv ⊢
                  exact hinv
            · exact hunw _ _ _ _
      · cases Control.Machine.step localSemantics cfg.active.arguments cfg.active.control with
        | suspended next => simpa [P] using hinv
        | finished fin =>
          cases fin with
          | returned v after =>
            unfold returned
            by_cases ht : (!v.hasType cfg.active.returnType) = true
            · simp only [ht, ↓reduceIte]; exact hunw _ _ _ _
            · simp only [ht, ↓reduceIte]
              cases hcs : cfg.callers with
              | nil =>
                dsimp only [P] at hinv ⊢
                simp [hcs] at hinv
                rw [← hinv]
                cases hvh : v.hasType cfg.active.returnType <;> simp [hvh] at ht ⊢
              | cons c rest =>
                by_cases hct : v.hasType c.resultType = true
                · simp only [hct, ↓reduceIte]
                  dsimp only [P] at hinv ⊢
                  cases rest with
                  | nil => simp [hcs] at hinv ⊢; exact hinv
                  | cons _ _ => simp [hcs, List.getLast?_cons_cons] at hinv ⊢; exact hinv
                · simp only [hct, ↓reduceIte]; exact hunw _ _ _ _
          | fault _ _ => exact hunw _ _ _ _
          | jumped _ _ _ _ => exact hunw _ _ _ _
  have hinit : P (start Generated.functions fnId args st .reuse) := by
    unfold start
    rw [hfn]
    dsimp only
    by_cases ha : fn.accepts args st = true
    · simp only [ha, ↓reduceIte, P, List.getLast?_nil, Option.map_none, Option.getD_none]; exact hret
    · simp only [ha, ↓reduceIte, P]; trivial
  have hfin := hroot hsteps hinit
  have hfin2 : (u8Val status).hasType u8Ty = true := hfin
  have hpow : (2 : Int) ^ 8 = 256 := by decide
  simp [u8Val, u8Ty, Value.hasType, Value.valid, Value.type, Scalar.Value.valid, Scalar.Value.type,
    Scalar.Ty.contains, Scalar.Ty.lower, Scalar.Ty.upper, hpow] at hfin2
  omega

theorem extendMemory_single_le_cap (oldLen memCap : Nat) (off sz : U256)
    (halign : oldLen % 32 = 0) (hle : oldLen ≤ memCap) (hcapAlign : memCap % 32 = 0)
    (hfit : sz ≠ 0 → off.toNat + sz.toNat ≤ memCap) :
    oldLen + (extendMemory oldLen [(off, sz)]).expandBy ≤ memCap := by
  rw [extendMemory_single halign]
  by_cases h0 : sz = 0
  · simp [h0]; omega
  · simp only [h0, ↓reduceIte]
    have hc := ceil32_le_of_le_aligned (hfit h0) hcapAlign
    split <;> dsimp only <;> omega

theorem extendMemory_single_aligned (oldLen : Nat) (off sz : U256) (halign : oldLen % 32 = 0) :
    (oldLen + (extendMemory oldLen [(off, sz)]).expandBy) % 32 = 0 := by
  rw [extendMemory_single halign]
  by_cases h0 : sz = 0
  · simp [h0, halign]
  · simp only [h0, ↓reduceIte]
    have hca := ceil32_mod32 (off.toNat + sz.toNat)
    split <;> dsimp only <;> omega

theorem extendMemory_single_covers (oldLen : Nat) (off sz : U256) (halign : oldLen % 32 = 0) (hnz : sz ≠ 0) :
    off.toNat + sz.toNat ≤ oldLen + (extendMemory oldLen [(off, sz)]).expandBy := by
  rw [extendMemory_single halign]
  simp only [hnz, ↓reduceIte]
  have hceil : off.toNat + sz.toNat ≤ ceil32 (off.toNat + sz.toNat) := by
    unfold ceil32 WORD_BYTES; split <;> omega
  split <;> dsimp only <;> omega

private theorem prim_cast_u64_id_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {n : Nat}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 64 n)) (hn : n < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) ref)).eval args env st = (.ok (u64Val n), st) :=
  prim_cast_unchecked_eval hr (by omega) (by exact_mod_cast hn)

private theorem prim_cast_u256_u64_nat_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {w : U256}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 w.toNat)) (hw : w.toNat < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) ref)).eval args env st = (.ok (u64Val w.toNat), st) :=
  prim_cast_unchecked_eval hr (by omega) (by exact_mod_cast hw)

private theorem prim_cast_u256_u8_nat_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {n : Nat}
    (hr : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 n)) (hn : n < 256) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 8) ref)).eval args env st = (.ok (u8Val n), st) :=
  prim_cast_unchecked_eval hr (by omega) (by exact_mod_cast hn)

private theorem stepMemory_retrev_core (st st3 : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (args : List Value) (env15 : MemoryAir.Env) (alloc1 alloc2 : Nat)
    (hrel : FrameRel st b e 3072)
    (hpc : e.pc < e.code.size)
    (hop : op = (byteAt e.code e.pc).toNat)
    (hrr : op = 243 ∨ op = 253)
    (hv3 : st3.valid = true) (hpos3 : 0 < st3.nextAddress)
    (hnid3 : st3.nextId = st.nextId + 3) (hna3 : st3.nextAddress ≤ st.nextAddress + 48)
    (halloc1 : alloc1 = st.nextId) (halloc2 : alloc2 = st.nextId + 1)
    (hpb03 : PreservesHeapBounds st st3) (hpres03 : CallerHeapUnchanged st st3)
    (hload1_3 : Memory.load st3 (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr))
    (hload2_3 : Memory.load st3 (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr))
    (he15_0 : env15 0 = some (u8Val op))
    (he15_1 : env15 1 = some (.pointer regsPtrTy b.regsAddr))
    (he15_3 : env15 3 = some (.pointer memPtrTy b.memAddr))
    (he15_6 : env15 6 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩))
    (he15_9 : env15 9 = some (.pointer (.pointer false false stackPtrTy) ⟨alloc2, 0⟩))
    (he15_15 : env15 15 = some (u64Val e.stack.val.length)) :
    ∃ status after,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
          .block 119 (.scalar .unit) (
            .bind 120 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 15) (.constant (.int false 64 (2)))))) <|
            .branch (.local 120)
              (
                .bind 121 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (5))))]) <|
                (.ret (.local 121))
              )
              (
                (.jump 119 (.constant (.scalar .unit)))
              )
          ) <|
          .bind 125 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (1)))))) <|
          .bind 126 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 125)))) <|
          .bind 127 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 9))) <|
          .bind 128 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 127) (.local 126))) <|
          .bind 129 (.scalar (.int false 256)) (.memory (.load (.local 128))) <|
          .bind 130 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (2)))))) <|
          .bind 131 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 130)))) <|
          .bind 132 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 9))) <|
          .bind 133 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 132) (.local 131))) <|
          .bind 134 (.scalar (.int false 256)) (.memory (.load (.local 133))) <|
          .bind 135 (.scalar (.int false 8)) (.call FunctionId.fn_chargeGasAndGrowMem [(.local 1), (.local 3), (.constant (.scalar (.int false 64 (0)))), (.local 129), (.local 134)]) <|
          .block 136 (.scalar .unit) (
            .bind 137 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 135) (.constant (.int false 8 (0)))))) <|
            .branch (.local 137)
              (
                (.ret (.local 135))
              )
              (
                (.jump 136 (.constant (.scalar .unit)))
              )
          ) <|
          .bind 141 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 6))) <|
          .bind 142 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 141) (.constant (.scalar (.int false 64 (1)))))) <|
          .bind 143 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (2)))))) <|
          .bind 144 (.scalar .unit) (.memory (.store (.local 142) (.local 143))) <|
          .bind 145 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 6))) <|
          .bind 146 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 145) (.constant (.scalar (.int false 64 (8)))))) <|
          .block 147 (.scalar (.int false 64)) (
            .bind 148 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 134) (.constant (.int false 256 (0)))))) <|
            .branch (.local 148)
              (
                (.jump 147 (.constant (.scalar (.int false 64 (0)))))
              )
              (
                .bind 150 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 129)))) <|
                (.jump 147 (.local 150))
              )
          ) <|
          .bind 153 (.scalar .unit) (.memory (.store (.local 146) (.local 147))) <|
          .bind 154 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 6))) <|
          .bind 155 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 154) (.constant (.scalar (.int false 64 (9)))))) <|
          .bind 156 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 134)))) <|
          .bind 157 (.scalar .unit) (.memory (.store (.local 155) (.local 156))) <|
          .block 158 (.scalar (.int false 8)) (
            .bind 159 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (243)))))) <|
            .branch (.local 159)
              (
                (.jump 158 (.constant (.scalar (.int false 8 (2)))))
              )
              (
                (.jump 158 (.constant (.scalar (.int false 8 (3)))))
              )
          ) <|
          (.ret (.local 158))), env15, st3, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt256 : op < 256 := by omega
  have hsp_le : e.stack.val.length ≤ 1024 := e.stack.property
  have hsp_lt64 : e.stack.val.length < 2 ^ 64 := by omega
  have hgas_lt64 : e.gas < 2 ^ 64 := hrel.gasBound
  have hregs_lt := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hmem_lt : b.memAddr.allocation < st.nextId := by
    simpa using byteRegion_alloc_lt hrel.stateValid hrel.memReg
  have hregs3 : RegsRegion st3 b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpres03 _ hregs_lt)
  have hstack3 : StackRegion st3 b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpres03 _ hstack_lt)
  have hmem3 : ByteArray.Region st3 ⟨b.memAddr, b.memCap⟩ true :=
    byteRegion_of_lookup_eq hrel.memReg (hpres03 _ hmem_lt)
  have hhead : st.nextAddress + 3072 < Memory.addressLimit := hrel.addrHeadroom
  have hstep_rr : EthLib.Execution.Evm.step .fusaka e =
      .next <$> (if op = 243 then returnStep e else revertStep e) := by
    rcases hrr with rfl | rfl
    · have hbyte : byteAt e.code e.pc = 0xf3 := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
      simpa using ethlib_step_of_returnOp (op := .«return») hpc (by rw [hbyte]; decide) rfl rfl rfl rfl
    · have hbyte : byteAt e.code e.pc = 0xfd := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
      simpa using ethlib_step_of_returnOp (op := .revert) hpc (by rw [hbyte]; decide) rfl rfl rfl rfl
  let sp := e.stack.val.length
  by_cases hsp2 : sp < 2
  · obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
      call_haltError st3 b.regsAddr 5 hv3 hpos3 (by omega) hregs3 (by decide)
    let after := Memory.cleanupReusing st.nextId stH
    have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
      rw [hstep_rr]
      rcases hrr with rfl | rfl
      · simp only [↓reduceIte, ethlib_returnStep_lt2 e hsp2]; rfl
      · simp only [show ¬(253 = 243) by decide, ↓reduceIte, ethlib_revertStep_lt2 e hsp2]; rfl
    have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
      have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
      rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
    refine ⟨5, after, ?_,
      stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        hstep_err (by simp [EvmError.aborts]) hgas0⟩
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [sp, u64Val] using he15_15)) (u64_scalar_valid hsp_lt64))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 120 _) (bool_val_valid true))
    apply mc_call (mapM_eval2
      (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u8_val_valid (by decide : 5 < 256)))) hstepsH (u8_val_hasType (by decide))
    exact mc_ret_top (ref_local_eval (env_set_self _ 121 _) (u8_val_valid (by decide : 5 < 256))) (u8_val_hasType (by decide))
  · have hsp2' : 2 ≤ sp := by omega
    let off : U256 := e.stack.val[0]'(by omega)
    let sz : U256 := e.stack.val[1]'(by omega)
    have hsp1_lt64 : sp - 1 < 2 ^ 64 := by omega
    have hsp2_lt64 : sp - 2 < 2 ^ 64 := by omega
    have hsoff := hrel.stackReg.1
    have hroff := hrel.regsReg.1
    have hepOff : Memory.elementPointer st3 (.pointer stackPtrTy b.stackAddr) (sp - 1) =
        .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) :=
      stack_elementPointer hv3 hstack3 (by omega)
    have hloadOff : Memory.load st3 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) =
        .ok (u256Val off) := by
      rw [load_eq_of_lookup' (hpres03 _ hstack_lt)]
      simpa [stackPtr, hsoff, off, sp, Nat.sub_zero] using hrel.stackEq 0 (by omega)
    have hepSz : Memory.elementPointer st3 (.pointer stackPtrTy b.stackAddr) (sp - 2) =
        .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) :=
      stack_elementPointer hv3 hstack3 (by omega)
    have hloadSz : Memory.load st3 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) =
        .ok (u256Val sz) := by
      rw [load_eq_of_lookup' (hpres03 _ hstack_lt)]
      simpa [stackPtr, hsoff, sz, sp, show sp - 1 - 1 = sp - 2 by omega] using hrel.stackEq 1 (by omega)
    have hgas3 : Memory.load st3 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
      rw [load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.gasEq
    have hmemLen3 : Memory.load st3 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemLen⟩) = .ok (u64Val e.memory.size) := by
      rw [load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memLenEq
    have hmemCap3 : Memory.load st3 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemCap⟩) = .ok (u64Val b.memCap) := by
      rw [load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memCapEq
    have hcg := call_chargeGasAndGrowMem st3 b.regsAddr b.memAddr 0 e.memory.size b.memCap e.gas off sz
      hv3 hpos3 (by omega) hregs3 hmem3 hrel.regsMemDisj (by omega) (by omega)
      hmemLen3 hmemCap3 hgas3 hrel.memAligned hrel.memLeCap hrel.memCapAligned hrel.memCapLimit hgas_lt64 (by omega)
    dsimp only at hcg
    let growth := extendMemory e.memory.size [(off, sz)]
    let newLen := e.memory.size + growth.expandBy
    let totalCost := 0 + growth.cost
    have hrr_eq : (if op = 243 then returnStep e else revertStep e) =
        if totalCost ≤ e.gas then
          let newMem := memoryExtend e.memory growth.expandBy
          .ok { e with
            stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
            memory := newMem
            gas := e.gas - totalCost
            output := memoryReadBytes newMem off.toNat sz.toNat
            running := false
            error := if op = 243 then e.error else some .revert }
        else .error .outOfGas := by
      rcases hrr with rfl | rfl
      · simp only [↓reduceIte]; exact ethlib_returnStep_ge2 e hsp2'
      · simp only [show ¬(253 = 243) by decide, ↓reduceIte]; exact ethlib_revertStep_ge2 e hsp2'
    let env134 :=
      ((((((((((env15.set 120 (.scalar (.bool false))).set 119 (.scalar .unit)).set
        125 (u64Val (sp - 1))).set 126 (u64Val (sp - 1))).set
        127 (.pointer stackPtrTy b.stackAddr)).set
        128 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩)).set
        129 (u256Val off)).set
        130 (u64Val (sp - 2))).set 131 (u64Val (sp - 2))).set
        132 (.pointer stackPtrTy b.stackAddr)).set
        133 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) |>.set 134 (u256Val sz)
    have run_to_134 : ∀ {last : Execution} {tail},
        Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨tail, env134, st3, []⟩⟩, [], .reuse⟩) last →
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
            .block 119 (.scalar .unit) (
              .bind 120 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 15) (.constant (.int false 64 (2)))))) <|
              .branch (.local 120)
                (.bind 121 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 (5))))]) <| (.ret (.local 121)))
                (.jump 119 (.constant (.scalar .unit)))) <|
            .bind 125 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (1)))))) <|
            .bind 126 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 125)))) <|
            .bind 127 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 9))) <|
            .bind 128 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 127) (.local 126))) <|
            .bind 129 (.scalar (.int false 256)) (.memory (.load (.local 128))) <|
            .bind 130 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 15) (.constant (.int false 64 (2)))))) <|
            .bind 131 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 130)))) <|
            .bind 132 (.pointer true true (.scalar (.int false 256))) (.memory (.load (.local 9))) <|
            .bind 133 (.pointer true false (.scalar (.int false 256))) (.memory (.elementPointer (.local 132) (.local 131))) <|
            .bind 134 (.scalar (.int false 256)) (.memory (.load (.local 133))) tail), env15, st3, []⟩⟩, [], .reuse⟩) last := by
      intro last tail htail
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [sp, u64Val] using he15_15)) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 120 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
      apply mc_bind (prim_cast_u64_id_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
        (u64_val_hasType hsp1_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 127 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 128 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
      apply mc_bind (prim_cast_u64_id_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp2_lt64)) hsp2_lt64)
        (u64_val_hasType hsp2_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 132 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp2_lt64)) hepSz) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 133 _) (ptr_val_valid _ _ _ _)) hloadSz) (u256_val_hasType sz)
      exact htail
    have hargs_cg : List.mapM (fun r : MemoryAir.Ref => r.eval env134)
        [(.local 1), (.local 3), (.constant (.scalar (.int false 64 0))), (.local 129), (.local 134)] =
        .ok [.pointer regsPtrTy b.regsAddr, .pointer memPtrTy b.memAddr, u64Val 0, u256Val off, u256Val sz] :=
      mapM_eval5
        (ref_local_eval (by simp [env134, env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env134, env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64)))
        (ref_local_eval (by simp [env134, env_set_ne, env_set_self, u256Val]) (u256_val_valid off))
        (ref_local_eval (by simp [env134, env_set_self, u256Val]) (u256_val_valid sz))
    by_cases hcap : sz ≠ 0 ∧ b.memCap < off.toNat + sz.toNat
    · rw [ite_eq_left hcap] at hcg
      obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hunchC⟩ := hcg
      have hpb0C : PreservesHeapBounds st stC := preservesHeapBounds_trans hpb03 hpbC
      have hbC : HeapBoundedBy stC.heap st.nextId st.nextAddress :=
        hpb0C.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
      have hunch0C : CallerHeapUnchanged st (Memory.cleanupReusing st.nextId stC) := fun id hid => by
        rw [cleanupReusing_lookup_lt stC st.nextId id hid, hunchC id (by omega), hpres03 id hid]
      refine ⟨11, Memory.cleanupReusing st.nextId stC, ?_,
        stepOutcomeRel_memCap
          (memNeedsGrowth_retrev hpc (by rw [← hop]; exact hrr) hrel.memAligned hrel.memLeCap hsp2'
            hcap.1 hcap.2)
          (frameRel_of_unchanged hrel (cleanupReusing_valid stC st.nextId hvC)
            (cleanupReusing_nextAddress_pos st.nextId stC) (cleanupReusing_nextAddress_le hbC) hunch0C) hunch0C⟩
      apply run_to_134
      apply mc_call hargs_cg hstepsC (u8_val_hasType (by decide))
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .ne)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 11 < 256)))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 137 _) (bool_val_valid true))
      exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 11 < 256)))
        (u8_val_hasType (by decide))
    · rw [ite_eq_right hcap] at hcg
      by_cases hoog : e.gas < totalCost
      · rw [ite_eq_left hoog] at hcg
        obtain ⟨stC, hstepsC, hvC, hregsC, hgas0C, _, _⟩ := hcg
        let after := Memory.cleanupReusing st.nextId stC
        have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
          rw [hstep_rr, hrr_eq, ite_eq_right (by omega : ¬ totalCost ≤ e.gas)]; rfl
        have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
          simp only [regPtr, regGas, hroff, Nat.zero_add]
          rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stC st.nextId _ hregs_lt)]; exact hgas0C
        refine ⟨4, after, ?_,
          stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
            hstep_err (by simp [EvmError.aborts]) hgas0⟩
        apply run_to_134
        apply mc_call hargs_cg hstepsC (u8_val_hasType (by decide))
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ne)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 4 < 256)))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 137 _) (bool_val_valid true))
        exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 4 < 256)))
          (u8_val_hasType (by decide))
      · -- Success path for RETURN / REVERT
        rw [ite_eq_right hoog] at hcg
        obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hregsC, hmemC,
          hgasC, hmemLenC, hotherRegC, hzeroMemC, holdMemC, _, hotherIdC⟩ := hcg
        let newMem := memoryExtend e.memory growth.expandBy
        have hnewMem_sz : newMem.size = newLen := memoryExtend_size e.memory growth.expandBy
        have hmemEqC : ∀ i, i < newMem.size →
            Memory.load stC (memBytePtr b i) = .ok (u8Val (byteAt newMem i).toNat) := by
          intro i hi
          rw [hnewMem_sz] at hi
          rw [byteAt_memoryExtend]
          by_cases hold : i < e.memory.size
          · simp only [hold, ↓reduceIte]
            unfold memBytePtr; rw [holdMemC i hold, load_eq_of_lookup' (hpres03 _ hmem_lt)]
            exact hrel.memEq i hold
          · simp only [hold, ↓reduceIte]
            exact hzeroMemC i (by omega) hi
        have hsz_lt64 : sz.toNat < 2 ^ 64 := by
          by_cases h0 : sz = 0
          · rw [h0]; decide
          · have hle : off.toNat + sz.toNat ≤ b.memCap := by
              by_cases hle : off.toNat + sz.toNat ≤ b.memCap
              · exact hle
              · exact absurd ⟨h0, by omega⟩ hcap
            have := hrel.memCapLimit; omega
        let outOff : Nat := if sz = 0 then 0 else off.toNat
        have houtOff_lt64 : outOff < 2 ^ 64 := by
          dsimp only [outOff]
          split
          · decide
          · rename_i hnz
            have hle : off.toNat + sz.toNat ≤ b.memCap := by
              by_cases hle : off.toNat + sz.toNat ≤ b.memCap
              · exact hle
              · exact absurd ⟨hnz, by omega⟩ hcap
            have := hrel.memCapLimit; omega
        have hload1_C : Memory.load stC (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
            .ok (.pointer regsPtrTy b.regsAddr) := by
          rw [load_eq_of_lookup' (hotherIdC alloc1 (by omega) (by omega) (by omega))]; exact hload1_3
        have hepSpC : Memory.elementPointer stC (.pointer regsPtrTy b.regsAddr) 1 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regSp⟩) :=
          regs_elementPointer hvC hregsC (by decide)
        obtain ⟨stS1, hstS1, hvS1, _, _, hregsS1, hspS1, hotherRegS1, hotherIdS1⟩ :=
          regs_store_ok hvC hregsC (by decide : regSp < regCount) hsp2_lt64
        have hload1_S1 : Memory.load stS1 (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
            .ok (.pointer regsPtrTy b.regsAddr) := by
          rw [load_eq_of_lookup' (hotherIdS1 alloc1 (by omega))]; exact hload1_C
        have hepOutOff : Memory.elementPointer stS1 (.pointer regsPtrTy b.regsAddr) 8 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regOutOffset⟩) :=
          regs_elementPointer hvS1 hregsS1 (by decide)
        obtain ⟨stS2, hstS2, hvS2, _, _, hregsS2, houtOffS2, hotherRegS2, hotherIdS2⟩ :=
          regs_store_ok hvS1 hregsS1 (by decide : regOutOffset < regCount) houtOff_lt64
        have hload1_S2 : Memory.load stS2 (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) =
            .ok (.pointer regsPtrTy b.regsAddr) := by
          rw [load_eq_of_lookup' (hotherIdS2 alloc1 (by omega))]; exact hload1_S1
        have hepOutSz : Memory.elementPointer stS2 (.pointer regsPtrTy b.regsAddr) 9 =
            .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regOutSize⟩) :=
          regs_elementPointer hvS2 hregsS2 (by decide)
        obtain ⟨stF, hstF, hvF, _, _, hregsF, houtSzF, hotherRegF, hotherIdF⟩ :=
          regs_store_ok hvS2 hregsS2 (by decide : regOutSize < regCount) hsz_lt64
        let after := Memory.cleanupReusing st.nextId stF
        have hluR_F : after.heap.lookup b.regsAddr.allocation = stF.heap.lookup b.regsAddr.allocation :=
          cleanupReusing_lookup_lt stF st.nextId _ hregs_lt
        have hluM_F : after.heap.lookup b.memAddr.allocation = stC.heap.lookup b.memAddr.allocation := by
          rw [cleanupReusing_lookup_lt stF st.nextId _ hmem_lt,
              hotherIdF _ (Ne.symm hrel.regsMemDisj),
              hotherIdS2 _ (Ne.symm hrel.regsMemDisj),
              hotherIdS1 _ (Ne.symm hrel.regsMemDisj)]
        let e' : Evm .fusaka Nat := { e with
          stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
          memory := newMem
          gas := e.gas - totalCost
          output := memoryReadBytes newMem off.toNat sz.toNat
          running := false
          error := if op = 243 then e.error else some .revert }
        have hslice : MemSliceEq after b outOff sz.toNat e'.output := by
          refine ⟨?_, ?_⟩
          · dsimp only [e']
            by_cases h0 : sz = 0
            · rw [h0]; rfl
            · have hcov : off.toNat + sz.toNat ≤ newMem.size := by
                rw [hnewMem_sz]; exact extendMemory_single_covers e.memory.size off sz hrel.memAligned h0
              exact (memoryReadBytes_size newMem off.toNat sz.toNat hcov).symm
          · intro i hi
            have hnz : sz ≠ 0 := by intro h0; dsimp only [e'] at hi; rw [h0] at hi; simp [memoryReadBytes] at hi
            have houtOff_eq : outOff = off.toNat := by dsimp only [outOff]; rw [ite_eq_right hnz]
            have hcov : off.toNat + sz.toNat ≤ newMem.size := by
              rw [hnewMem_sz]; exact extendMemory_single_covers e.memory.size off sz hrel.memAligned hnz
            rw [houtOff_eq]; unfold memBytePtr; rw [load_eq_of_lookup' hluM_F]
            dsimp only [e']
            have hi' : i < sz.toNat := by dsimp only [e'] at hi; rwa [memoryReadBytes_size newMem off.toNat sz.toNat hcov] at hi
            rw [byteAt_memoryReadBytes newMem off.toNat sz.toNat i hcov hi']
            exact hmemEqC (off.toNat + i) (by omega)
        have hgasF : Memory.load after (regPtr b regGas) = .ok (u64Val e'.gas) := by
          simp only [regPtr, hroff, Nat.zero_add, e']
          rw [load_eq_of_lookup' hluR_F, hotherRegF regGas (by decide),
              hotherRegS2 regGas (by decide), hotherRegS1 regGas (by decide)]
          exact hgasC
        have hoffF : Memory.load after (regPtr b regOutOffset) = .ok (u64Val outOff) := by
          simp only [regPtr, hroff, Nat.zero_add]
          rw [load_eq_of_lookup' hluR_F, hotherRegF regOutOffset (by decide)]
          exact houtOffS2
        have hszF : Memory.load after (regPtr b regOutSize) = .ok (u64Val sz.toNat) := by
          simp only [regPtr, hroff, Nat.zero_add]
          rw [load_eq_of_lookup' hluR_F]; exact houtSzF
        let retStat : Nat := if op = 243 then 2 else 3
        have hretStat_lt : retStat < 256 := by dsimp only [retStat]; split <;> decide
        have hout_rr : StepOutcomeRel st after b retStat e 3072 := by
          rcases hrr with rfl | rfl
          · exact stepOutcomeRel_return
              (by rw [hstep_rr, hrr_eq, ite_eq_left (by omega : totalCost ≤ e.gas)]; rfl)
              rfl (by simpa [e'] using hrel.noError) hgasF hoffF hszF hslice
          · exact stepOutcomeRel_revert
              (by rw [hstep_rr, hrr_eq, ite_eq_left (by omega : totalCost ≤ e.gas)]; rfl)
              rfl (by simp [e']) hgasF hoffF hszF hslice
        refine ⟨retStat, after, ?_, hout_rr⟩
        apply run_to_134
        apply mc_call hargs_cg hstepsC (u8_val_hasType (by decide))
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ne)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 0 < 256)))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 137 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env134, env_set_ne, he15_6]) (ptr_val_valid _ _ _ _)) hload1_C) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 141 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSpC) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env134, env_set_ne, he15_15, sp, u64Val])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 143 _) (u64_val_valid hsp2_lt64)) hstS1) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env134, env_set_ne, he15_6]) (ptr_val_valid _ _ _ _)) hload1_S1) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 145 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 8 < 2 ^ 64))) hepOutOff) (ptr_val_hasType _ _ _ _)
        -- Helper for tail after block 147 finishes with `u64Val outOff`
        have finish_tail : ∀ {e147 : MemoryAir.Env},
            e147 0 = some (u8Val op) →
            e147 6 = some (.pointer (.pointer false false regsPtrTy) ⟨alloc1, 0⟩) →
            e147 134 = some (u256Val sz) →
            e147 146 = some (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regOutOffset⟩) →
            e147 147 = some (u64Val outOff) →
            Steps Generated.functions
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨(
                .bind 153 (.scalar .unit) (.memory (.store (.local 146) (.local 147))) <|
                .bind 154 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 6))) <|
                .bind 155 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 154) (.constant (.scalar (.int false 64 (9)))))) <|
                .bind 156 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 134)))) <|
                .bind 157 (.scalar .unit) (.memory (.store (.local 155) (.local 156))) <|
                .block 158 (.scalar (.int false 8)) (
                  .bind 159 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 (243)))))) <|
                  .branch (.local 159)
                    (.jump 158 (.constant (.scalar (.int false 8 (2)))))
                    (.jump 158 (.constant (.scalar (.int false 8 (3)))))) <|
                (.ret (.local 158))), e147, stS1, []⟩⟩, [], .reuse⟩)
              (.finished (.ok (u8Val retStat)) after) := by
          intro e147 h0 h6 h134 h146 h147
          apply mc_bind (prim_store_eval (ref_local_eval h146 (ptr_val_valid _ _ _ _))
            (ref_local_eval h147 (u64_val_valid houtOff_lt64)) hstS2) unit_val_hasType
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, h6]) (ptr_val_valid _ _ _ _)) hload1_S2) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 154 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 9 < 2 ^ 64))) hepOutSz) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_cast_u256_u64_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h134, u256Val])) (u256_scalar_valid sz)) hsz_lt64)
            (u64_val_hasType hsz_lt64)
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 156 _) (u64_val_valid hsz_lt64)) hstF) unit_val_hasType
          apply mc_block
          rcases hrr with rfl | rfl
          · apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h0, u8Val])) (u8_scalar_valid (by decide : 243 < 256)))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 243 < 256))) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 159 _) (bool_val_valid true))
            apply mc_jump_hit (ref_const_eval (u8_val_valid (by decide : 2 < 256))) (u8_val_hasType (by decide))
            exact mc_ret_top (ref_local_eval (env_set_self _ 158 _) (u8_val_valid (by decide : 2 < 256))) (u8_val_hasType (by decide))
          · apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h0, u8Val])) (u8_scalar_valid (by decide : 253 < 256)))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 243 < 256))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 159 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval (u8_val_valid (by decide : 3 < 256))) (u8_val_hasType (by decide))
            exact mc_ret_top (ref_local_eval (env_set_self _ 158 _) (u8_val_valid (by decide : 3 < 256))) (u8_val_hasType (by decide))
        apply mc_block
        by_cases hsz0 : sz = 0
        · have houtOff0 : outOff = 0 := by dsimp only [outOff]; rw [ite_eq_left hsz0]
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env134, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
            (scalar_ref_const_eval (u256_scalar_valid 0))
            (by rw [hsz0]; rfl)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 148 _) (bool_val_valid true))
          apply mc_jump_hit (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) (u64_val_hasType (by omega))
          exact finish_tail (by simp [env134, env_set_ne, he15_0]) (by simp [env134, env_set_ne, he15_6])
            (by simp [env134, env_set_ne, env_set_self]) (by simp [env_set_ne, env_set_self])
            (by rw [houtOff0]; simp [env_set_self, u64Val])
        · have houtOffN : outOff = off.toNat := by dsimp only [outOff]; rw [ite_eq_right hsz0]
          have hoff_lt64 : off.toNat < 2 ^ 64 := by rw [← houtOffN]; exact houtOff_lt64
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env134, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
            (scalar_ref_const_eval (u256_scalar_valid 0))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; intro heq; exact hsz0 (BitVec.eq_of_toNat_eq (by exact_mod_cast heq))))
            (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 148 _) (bool_val_valid false))
          apply mc_bind (prim_cast_u256_u64_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env134, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64)
            (u64_val_hasType hoff_lt64)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 150 _) (u64_val_valid hoff_lt64)) (u64_val_hasType hoff_lt64)
          exact finish_tail (by simp [env134, env_set_ne, he15_0]) (by simp [env134, env_set_ne, he15_6])
            (by simp [env134, env_set_ne, env_set_self]) (by simp [env_set_ne, env_set_self])
            (by rw [houtOffN]; simp [env_set_self, u64Val])

set_option maxHeartbeats 2400000 in
/-- Direct refinement of Zean-lifted `fn_stepMemory` (id 21) against
    `EthLib.Execution.Evm.step .fusaka` for `MLOAD`, `MSTORE`, `MSTORE8`,
    `MCOPY`, `RETURN`, and `REVERT`. -/
theorem call_stepMemory (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (hrel : FrameRel st b e 3072)
    (hpc : e.pc < e.code.size)
    (hop : op = (byteAt e.code e.pc).toNat)
    (hrange : op = 81 ∨ op = 82 ∨ op = 83 ∨ op = 94 ∨ op = 243 ∨ op = 253) :
    ∃ status after,
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_stepMemory
          [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr,
           .pointer memPtrTy b.memAddr] st .reuse)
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
  have hhead : st.nextAddress + 3072 < Memory.addressLimit := hrel.addrHeadroom
  have hroff := hrel.regsReg.1
  have hsoff := hrel.stackReg.1
  let args : List Value :=
    [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr,
     .pointer memPtrTy b.memAddr]
  have hacc : fn_stepMemory.accepts args st = true := by
    simp [Function.accepts, fn_stepMemory, args, hrel.stateValid, u8_val_hasType hop_lt256,
      regsPtrTy, stackPtrTy, memPtrTy]
  have hstart : start Generated.functions FunctionId.fn_stepMemory args st .reuse =
      .suspended ⟨⟨u8Ty, st.nextId, args, ⟨fn_stepMemory.body, fun _ => none, st, []⟩⟩, [], .reuse⟩ := by
    simp only [start, fn_stepMemory_lookup, hacc, ↓reduceIte]; rfl
  obtain ⟨st1a, st1, halloc1, hstore1, hcast1, hv1, hnid1, hna1, hpos1, hload1, hpres1, hpb1⟩ :=
    alloc_store_ptr_const regsPtrTy (.pointer regsPtrTy b.regsAddr) rfl hrel.stateValid hrel.addrPos
      (by omega) (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  obtain ⟨st2a, st2, halloc2, hstore2, hcast2, hv2, hnid2, hna2, hpos2, hload2, hpres2, hpb2⟩ :=
    alloc_store_ptr_const stackPtrTy (.pointer stackPtrTy b.stackAddr) rfl hv1 hpos1
      (by omega) (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  obtain ⟨st3a, st3, halloc3, hstore3, hcast3, hv3, hnid3, hna3, hpos3, hload3, hpres3, hpb3⟩ :=
    alloc_store_ptr_const memPtrTy (.pointer memPtrTy b.memAddr) rfl hv2 hpos2
      (by omega) (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  rw [hnid1] at halloc2 hstore2 hcast2 hload2
  have hnid2_eq : st2.nextId = st.nextId + 2 := by omega
  rw [hnid2_eq] at halloc3 hstore3 hcast3 hload3
  have hnid3_eq : st3.nextId = st.nextId + 3 := by omega
  have hna3_le : st3.nextAddress ≤ st.nextAddress + 48 := by omega
  have hpb03 : PreservesHeapBounds st st3 :=
    preservesHeapBounds_trans hpb1 (preservesHeapBounds_trans hpb2 hpb3)
  have hpres03 : CallerHeapUnchanged st st3 := fun id hid => by
    rw [hpres3 id (by omega), hpres2 id (by omega), hpres1 id hid]
  have hregs3 : RegsRegion st3 b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpres03 _ hregs_lt)
  have hstack3 : StackRegion st3 b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpres03 _ hstack_lt)
  have hmem3 : ByteArray.Region st3 ⟨b.memAddr, b.memCap⟩ true :=
    byteRegion_of_lookup_eq hrel.memReg (hpres03 _ hmem_lt)
  have hload1_3 : Memory.load st3 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
      .ok (.pointer regsPtrTy b.regsAddr) := by
    rw [load_eq_of_lookup' (hpres3 st.nextId (by omega)), load_eq_of_lookup' (hpres2 st.nextId (by omega))]
    exact hload1
  have hload2_3 : Memory.load st3 (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) =
      .ok (.pointer stackPtrTy b.stackAddr) := by
    rw [load_eq_of_lookup' (hpres3 (st.nextId + 1) (by omega))]
    exact hload2
  have hload3_3 : Memory.load st3 (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 2, 0⟩) =
      .ok (.pointer memPtrTy b.memAddr) := hload3
  have hepSp3 : Memory.elementPointer st3 (.pointer regsPtrTy b.regsAddr) 1 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
    regs_elementPointer hv3 hregs3 (by decide)
  have hloadSp3 : Memory.load st3 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) =
      .ok (u64Val e.stack.val.length) := by
    rw [load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, regSp, hroff, u64Val] using hrel.spEq
  let sp := e.stack.val.length
  let env15 : MemoryAir.Env := (Control.Env.set (fun _ => none) 0 (u8Val op))
    |>.set 1 (.pointer regsPtrTy b.regsAddr) |>.set 2 (.pointer stackPtrTy b.stackAddr)
    |>.set 3 (.pointer memPtrTy b.memAddr)
    |>.set 4 (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩) |>.set 5 (.scalar .unit)
    |>.set 6 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
    |>.set 7 (.pointer (.pointer true false stackPtrTy) ⟨st.nextId + 1, 0⟩) |>.set 8 (.scalar .unit)
    |>.set 9 (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩)
    |>.set 10 (.pointer (.pointer true false memPtrTy) ⟨st.nextId + 2, 0⟩) |>.set 11 (.scalar .unit)
    |>.set 12 (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 2, 0⟩)
    |>.set 13 (.pointer regsPtrTy b.regsAddr)
    |>.set 14 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)
    |>.set 15 (u64Val sp)
  have he15_0 : env15 0 = some (u8Val op) := by simp [env15, env_set_ne, env_set_self]
  have he15_1 : env15 1 = some (.pointer regsPtrTy b.regsAddr) := by simp [env15, env_set_ne, env_set_self]
  have he15_2 : env15 2 = some (.pointer stackPtrTy b.stackAddr) := by simp [env15, env_set_ne, env_set_self]
  have he15_3 : env15 3 = some (.pointer memPtrTy b.memAddr) := by simp [env15, env_set_ne, env_set_self]
  have he15_6 : env15 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by
    simp [env15, env_set_ne, env_set_self]
  have he15_9 : env15 9 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) := by
    simp [env15, env_set_ne, env_set_self]
  have he15_12 : env15 12 = some (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 2, 0⟩) := by
    simp [env15, env_set_ne, env_set_self]
  have he15_15 : env15 15 = some (u64Val sp) := by simp [env15, env_set_self]
  have run_prologue : ∀ (tail) (last : Execution),
      fn_stepMemory.body =
        (.bind 0 u8Ty (.memory (.argument 0)) <|
         .bind 1 regsPtrTy (.memory (.argument 1)) <|
         .bind 2 stackPtrTy (.memory (.argument 2)) <|
         .bind 3 memPtrTy (.memory (.argument 3)) <|
         .bind 4 (.pointer true false regsPtrTy) (.memory (.alloc regsPtrTy)) <|
         .bind 5 (.scalar .unit) (.memory (.store (.local 4) (.local 1))) <|
         .bind 6 (.pointer false false regsPtrTy) (.memory (.pointerCast (.pointer false false regsPtrTy) (.local 4))) <|
         .bind 7 (.pointer true false stackPtrTy) (.memory (.alloc stackPtrTy)) <|
         .bind 8 (.scalar .unit) (.memory (.store (.local 7) (.local 2))) <|
         .bind 9 (.pointer false false stackPtrTy) (.memory (.pointerCast (.pointer false false stackPtrTy) (.local 7))) <|
         .bind 10 (.pointer true false memPtrTy) (.memory (.alloc memPtrTy)) <|
         .bind 11 (.scalar .unit) (.memory (.store (.local 10) (.local 3))) <|
         .bind 12 (.pointer false false memPtrTy) (.memory (.pointerCast (.pointer false false memPtrTy) (.local 10))) <|
         .bind 13 regsPtrTy (.memory (.load (.local 6))) <|
         .bind 14 (.pointer true false u64Ty) (.memory (.elementPointer (.local 13) (.constant (.scalar (.int false 64 1))))) <|
         .bind 15 u64Ty (.memory (.load (.local 14))) tail) →
      Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨tail, env15, st3, []⟩⟩, [], .reuse⟩) last →
      Steps Generated.functions (start Generated.functions FunctionId.fn_stepMemory args st .reuse) last := by
    intro tail last hbody htail
    rw [hstart, hbody]
    apply mc_bind (prim_argument_eval (args := args) (idx := 0) (v := u8Val op) rfl (u8_val_valid hop_lt256)) (u8_val_hasType hop_lt256)
    apply mc_bind (prim_argument_eval (args := args) (idx := 1) (v := .pointer regsPtrTy b.regsAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 2) (v := .pointer stackPtrTy b.stackAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 3) (v := .pointer memPtrTy b.memAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 4 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore1) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast1)
      (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval halloc2) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 7 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore2) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2)
      (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval halloc3) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 10 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore3) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast3)
      (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hload1_3)
      (ptr_val_hasType _ _ _ _)
    apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 13 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSp3) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 14 _) (ptr_val_valid _ _ _ _)) hloadSp3)
      (u64_val_hasType hsp_lt64)
    exact htail
  have hgas3 : Memory.load st3 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    rw [load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.gasEq
  have hmemLen3 : Memory.load st3 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemLen⟩) = .ok (u64Val e.memory.size) := by
    rw [load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memLenEq
  have hmemCap3 : Memory.load st3 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemCap⟩) = .ok (u64Val b.memCap) := by
    rw [load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memCapEq
  have hhead3_160 : st3.nextAddress + 160 < Memory.addressLimit := by omega
  rcases hrange with rfl | rfl | rfl | rfl | rfl | rfl
  · -- Case 1: op = 81 (`MLOAD`, 0x51)
    have hbyte_eq : byteAt e.code e.pc = 0x51 := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
    have hstep_mload : EthLib.Execution.Evm.step .fusaka e = .next <$> mloadStep e :=
      ethlib_step_of_memoryData (op := .mload) hpc (by rw [hbyte_eq]; decide) rfl rfl rfl
    by_cases hsp1 : sp < 1
    · obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
        call_haltError st3 b.regsAddr 5 hv3 hpos3 (by omega) hregs3 (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        simp only [regPtr, regGas, hroff, Nat.zero_add]
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      refine ⟨5, after, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          (by rw [hstep_mload, ethlib_mloadStep_lt1 e hsp1]; rfl) (by simp [EvmError.aborts]) hgas0⟩
      apply run_prologue _ _ rfl
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 17 _) (bool_val_valid true))
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 19 _) (bool_val_valid true))
      apply mc_call (mapM_eval2
        (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u8_val_valid (by decide : 5 < 256)))) hstepsH (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self _ 20 _) (u8_val_valid (by decide : 5 < 256))) (u8_val_hasType (by decide))
    · have hsp1' : 1 ≤ sp := by omega
      let off : U256 := e.stack.val[0]'(by omega)
      have hsp1_lt64 : sp - 1 < 2 ^ 64 := by omega
      have hepOff : Memory.elementPointer st3 (.pointer stackPtrTy b.stackAddr) (sp - 1) =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) :=
        stack_elementPointer hv3 hstack3 (by omega)
      have hloadOff : Memory.load st3 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) =
          .ok (u256Val off) := by
        rw [load_eq_of_lookup' (hpres03 _ hstack_lt)]
        simpa [stackPtr, hsoff, off, sp, Nat.sub_zero] using hrel.stackEq 0 (by omega)
      have hcg := call_chargeGasAndGrowMem st3 b.regsAddr b.memAddr 3 e.memory.size b.memCap e.gas off 32
        hv3 hpos3 hhead3_160 hregs3 hmem3 hrel.regsMemDisj (by omega) (by omega)
        hmemLen3 hmemCap3 hgas3 hrel.memAligned hrel.memLeCap hrel.memCapAligned hrel.memCapLimit hgas_lt64 (by omega)
      dsimp only at hcg
      let growth := extendMemory e.memory.size [(off, (32 : U256))]
      let newLen := e.memory.size + growth.expandBy
      let totalCost := 3 + growth.cost
      have hmload_eq : mloadStep e =
          if totalCost ≤ e.gas then
            let newMem := memoryExtend e.memory growth.expandBy
            let w := loadWord (memoryReadBytes newMem off.toNat 32) 0 32
            .ok { e with
              stack := ⟨w :: e.stack.val.drop 1, by have := e.stack.property; simp; omega⟩
              memory := newMem
              gas := e.gas - totalCost
              pc := e.pc + 1 }
          else .error .outOfGas := by
        exact ethlib_mloadStep_ge1 e hsp1'
      by_cases hcap : (32 : U256) ≠ 0 ∧ b.memCap < off.toNat + (32 : U256).toNat
      · rw [ite_eq_left hcap] at hcg
        obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hunchC⟩ := hcg
        have hpb0C : PreservesHeapBounds st stC := preservesHeapBounds_trans hpb03 hpbC
        have hbC : HeapBoundedBy stC.heap st.nextId st.nextAddress :=
          hpb0C.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
        have hunch0C : CallerHeapUnchanged st (Memory.cleanupReusing st.nextId stC) := fun id hid => by
          rw [cleanupReusing_lookup_lt stC st.nextId id hid, hunchC id (by omega), hpres03 id hid]
        refine ⟨11, Memory.cleanupReusing st.nextId stC, ?_,
          stepOutcomeRel_memCap
            (memNeedsGrowth_mload hpc hop.symm hrel.memAligned hrel.memLeCap hsp1' hcap.2)
            (frameRel_of_unchanged hrel (cleanupReusing_valid stC st.nextId hvC)
              (cleanupReusing_nextAddress_pos st.nextId stC) (cleanupReusing_nextAddress_le hbC) hunch0C) hunch0C⟩
        apply run_prologue _ _ rfl
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 17 _) (bool_val_valid true))
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 19 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_cast_u64_id_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
          (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 26 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 27 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
        apply mc_call (mapM_eval5
          (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))
          (ref_local_eval (by simp [env_set_self, u256Val]) (u256_val_valid off))
          (ref_const_eval (u256_val_valid 32))) hstepsC (u8_val_hasType (by decide))
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ne)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 11 < 256)))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 31 _) (bool_val_valid true))
        exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 11 < 256)))
          (u8_val_hasType (by decide))
      · rw [ite_eq_right hcap] at hcg
        by_cases hoog : e.gas < totalCost
        · rw [ite_eq_left hoog] at hcg
          obtain ⟨stC, hstepsC, hvC, hregsC, hgas0C, _, _⟩ := hcg
          let after := Memory.cleanupReusing st.nextId stC
          have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
            simp only [regPtr, regGas, hroff, Nat.zero_add]
            rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stC st.nextId _ hregs_lt)]; exact hgas0C
          refine ⟨4, after, ?_,
            stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
              (by rw [hstep_mload, hmload_eq, ite_eq_right (by omega : ¬ totalCost ≤ e.gas)]; rfl)
              (by simp [EvmError.aborts]) hgas0⟩
          apply run_prologue _ _ rfl
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 17 _) (bool_val_valid true))
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 19 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
          apply mc_bind (prim_cast_u64_id_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
            (u64_val_hasType hsp1_lt64)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 26 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 27 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
          apply mc_call (mapM_eval5
            (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))
            (ref_local_eval (by simp [env_set_self, u256Val]) (u256_val_valid off))
            (ref_const_eval (u256_val_valid 32))) hstepsC (u8_val_hasType (by decide))
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .ne)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 4 < 256)))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 31 _) (bool_val_valid true))
          exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 4 < 256)))
            (u8_val_hasType (by decide))
        · -- Success path for MLOAD
          rw [ite_eq_right hoog] at hcg
          obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hregsC, hmemC,
            hgasC, hmemLenC, hotherRegC, hzeroMemC, holdMemC, _, hotherIdC⟩ := hcg
          have hoff32_le : off.toNat + 32 ≤ b.memCap := by
            have h32 : (32 : U256) ≠ 0 := by decide
            have h32n : (32 : U256).toNat = 32 := by decide
            by_cases hle : off.toNat + 32 ≤ b.memCap
            · exact hle
            · exact absurd ⟨h32, by rw [h32n]; omega⟩ hcap
          have hnewLeCap : newLen ≤ b.memCap :=
            extendMemory_single_le_cap e.memory.size b.memCap off 32 hrel.memAligned hrel.memLeCap hrel.memCapAligned (fun _ => by simpa using hoff32_le)
          have hnewAlign : newLen % 32 = 0 :=
            extendMemory_single_aligned e.memory.size off 32 hrel.memAligned
          have hoff_lt64 : off.toNat < 2 ^ 64 := by have := hrel.memCapLimit; omega
          have hnewLen_lt64 : newLen < 2 ^ 64 := by have := hrel.memCapLimit; omega
          let newMem := memoryExtend e.memory growth.expandBy
          have hnewMem_sz : newMem.size = newLen := memoryExtend_size e.memory growth.expandBy
          have hoff32_le_new : off.toNat + 32 ≤ newMem.size := by
            rw [hnewMem_sz]
            have := extendMemory_single_covers e.memory.size off 32 hrel.memAligned (by decide)
            have h32n : (32 : U256).toNat = 32 := by decide
            rw [h32n] at this; exact this
          have hmemEqC : ∀ i, i < newMem.size →
              Memory.load stC (memBytePtr b i) = .ok (u8Val (byteAt newMem i).toNat) := by
            intro i hi
            rw [hnewMem_sz] at hi
            rw [byteAt_memoryExtend]
            by_cases hold : i < e.memory.size
            · simp only [hold, ↓reduceIte]
              unfold memBytePtr; rw [holdMemC i hold, load_eq_of_lookup' (hpres03 _ hmem_lt)]
              exact hrel.memEq i hold
            · simp only [hold, ↓reduceIte]
              exact hzeroMemC i (by omega) hi
          have hstackC : StackRegion stC b.stackAddr :=
            stackRegion_of_lookup_eq hstack3 (hotherIdC _ (by omega) (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj)
          have hload1_C : Memory.load stC (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
              .ok (.pointer regsPtrTy b.regsAddr) := by
            rw [load_eq_of_lookup' (hotherIdC st.nextId (by omega) (by omega) (by omega))]; exact hload1_3
          have hload2_C : Memory.load stC (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) =
              .ok (.pointer stackPtrTy b.stackAddr) := by
            rw [load_eq_of_lookup' (hotherIdC (st.nextId + 1) (by omega) (by omega) (by omega))]; exact hload2_3
          have hepStackC : Memory.elementPointer stC (.pointer stackPtrTy b.stackAddr) (sp - 1) =
              .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) :=
            stack_elementPointer hvC hstackC (by omega)
          have hcastRoC : Memory.pointerCast stC roBytePtrTy (.pointer memPtrTy b.memAddr) =
              .ok (.pointer roBytePtrTy b.memAddr) := pointerCast_ro_mem hvC hmemC
          have hepMLenC : Memory.elementPointer stC (.pointer regsPtrTy b.regsAddr) 3 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regMemLen⟩) :=
            regs_elementPointer hvC hregsC (by decide)
          have hmemRoC : ByteArray.Region stC ⟨b.memAddr, newMem.size⟩ false :=
            byteRegion_shrink_ro hmemC (by omega)
          have hmemEqRoC : ∀ i < newMem.size,
              Memory.load stC (.pointer (.pointer false false u8Ty) ⟨b.memAddr.allocation, b.memAddr.offset + i⟩) =
              .ok (u8Val (byteAt newMem i).toNat) := fun i hi => hmemEqC i hi
          have hroomC : stC.nextAddress + 256 < Memory.addressLimit := by
            have hlim : Memory.addressLimit = 2 ^ 64 := rfl; omega
          obtain ⟨stL, hstepsL, hvL, hposL, hnaL, hpbL, hunchL⟩ :=
            call_loadBeWord stC b.memAddr newMem off.toNat 32 hvC hposC hroomC
              (by rw [hnewMem_sz]; exact hnewLen_lt64) hoff_lt64 (by decide) hmemRoC hmemEqRoC
          let w : U256 := loadWord newMem off.toNat 32
          have hregsL : RegsRegion stL b.regsAddr :=
            regsRegion_of_lookup_eq hregsC (hunchL _ (by have := hpbC.1; omega))
          have hstackL : StackRegion stL b.stackAddr :=
            stackRegion_of_lookup_eq hstackC (hunchL _ (by have := hpbC.1; omega))
          have hmemL : ByteArray.Region stL ⟨b.memAddr, b.memCap⟩ true :=
            byteRegion_of_lookup_eq hmemC (hunchL b.memAddr.allocation (by have := hpbC.1; omega))
          obtain ⟨stS, hstS, hvS, hnidS, hnaS, hstackS, hloadTopS, hotherSlotS, hotherIdS⟩ :=
            stack_store_ok (w := w) hvL hstackL (by omega : sp - 1 < 1024)
          have hregsS : RegsRegion stS b.regsAddr :=
            regsRegion_of_lookup_eq hregsL (hotherIdS _ hrel.regsStackDisj)
          have hmemS : ByteArray.Region stS ⟨b.memAddr, b.memCap⟩ true :=
            byteRegion_of_lookup_eq hmemL (hotherIdS _ (Ne.symm hrel.stackMemDisj))
          have hload1_S : Memory.load stS (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
              .ok (.pointer regsPtrTy b.regsAddr) := by
            rw [load_eq_of_lookup' (hotherIdS st.nextId (by omega)),
                load_eq_of_lookup' (hunchL st.nextId (by have := hpbC.1; omega))]
            exact hload1_C
          have hepPcS : Memory.elementPointer stS (.pointer regsPtrTy b.regsAddr) 0 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) :=
            regs_elementPointer hvS hregsS (by decide)
          have hloadPcS : Memory.load stS (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) =
              .ok (u64Val e.pc) := by
            rw [load_eq_of_lookup' (hotherIdS _ hrel.regsStackDisj),
                load_eq_of_lookup' (hunchL _ (by have := hpbC.1; omega)),
                hotherRegC regPc (by decide) (by decide) (by decide),
                load_eq_of_lookup' (hpres03 _ hregs_lt)]
            simpa [regPtr, hroff, u64Val] using hrel.pcEq
          obtain ⟨stF, hstF, hvF, hnidF, hnaF, hregsF, hpcF, hotherRegF, hotherIdF⟩ :=
            regs_store_ok hvS hregsS (by decide : regPc < regCount) hpc1_lt64
          have hpb0F : PreservesHeapBounds st stF :=
            preservesHeapBounds_trans hpb03 (preservesHeapBounds_trans hpbC
              (preservesHeapBounds_trans hpbL (preservesHeapBounds_trans
                (preservesHeapBounds_of_store hstS) (preservesHeapBounds_of_store hstF))))
          have hbF : HeapBoundedBy stF.heap st.nextId st.nextAddress :=
            hpb0F.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
          have hregs_unch_S : ∀ r < 10, r ≠ regPc →
              Memory.load stF (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) =
              Memory.load stC (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) := fun r hr hne => by
            rw [hotherRegF r hne, load_eq_of_lookup' (hotherIdS _ hrel.regsStackDisj),
                load_eq_of_lookup' (hunchL _ (by have := hpbC.1; omega))]
          let newStack : Stack := ⟨w :: e.stack.val.drop 1, by have := e.stack.property; simp; omega⟩
          have hrelAfter : FrameRel (Memory.cleanupReusing st.nextId stF) b
              { e with stack := newStack, memory := newMem, gas := e.gas - totalCost, pc := e.pc + 1 } 3072 := by
            apply frameRel_of_regs_stack_mem_update hrel hvF hbF hregsF
              (stackRegion_of_lookup_eq hstackS (hotherIdF _ (Ne.symm hrel.regsStackDisj)))
              (byteRegion_of_lookup_eq hmemS (hotherIdF _ (Ne.symm hrel.regsMemDisj)))
              (by omega) (by omega) hpc1_bound (by omega)
            · intro id hid hnr hns hnm
              rw [hotherIdF id hnr, hotherIdS id hns, hunchL id (by have := hpbC.1; omega),
                  hotherIdC id (by omega) hnr hnm, hpres03 id hid]
            · simpa [regPtr, hroff, u64Val] using hpcF
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_S regSp (by decide) (by decide),
                  hotherRegC regSp (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]
              have hlen : newStack.val.length = sp := by simp [newStack, sp]; omega
              rw [hlen]; simpa [regPtr, hroff, u64Val] using hrel.spEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_S regGas (by decide) (by decide)]; exact hgasC
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_S regMemLen (by decide) (by decide), hnewMem_sz]; exact hmemLenC
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_S regMemCap (by decide) (by decide),
                  hotherRegC regMemCap (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memCapEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_S regCodeLen (by decide) (by decide),
                  hotherRegC regCodeLen (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.codeLenEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_S regCalldataLen (by decide) (by decide),
                  hotherRegC regCalldataLen (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.calldataLenEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_S regReturndataLen (by decide) (by decide),
                  hotherRegC regReturndataLen (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.returndataLenEq
            · intro i hi
              have hlen : newStack.val.length = sp := by simp [newStack, sp]; omega
              simp only [stackPtr, hsoff, Nat.zero_add]
              rw [load_eq_of_lookup' (hotherIdF _ (Ne.symm hrel.regsStackDisj))]
              cases i with
              | zero =>
                have hidx : newStack.val.length - 1 - 0 = sp - 1 := by omega
                rw [hidx]; exact hloadTopS
              | succ k =>
                have hidx : newStack.val.length - 1 - (k + 1) = sp - 1 - (k + 1) := by omega
                rw [hidx, hotherSlotS _ (by omega),
                    load_eq_of_lookup' (hunchL _ (by have := hpbC.1; omega)),
                    load_eq_of_lookup' (hotherIdC _ (by omega) (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj),
                    load_eq_of_lookup' (hpres03 _ hstack_lt)]
                have hk1 : k + 1 < sp := by omega
                have hget : newStack.val[k + 1]'hi = e.stack.val[k + 1]'hk1 := by
                  simp [newStack, List.getElem_drop, Nat.add_comm]
                rw [hget]; simpa [stackPtr, hsoff] using hrel.stackEq (k + 1) hk1
            · intro i hi
              rw [memBytePtr, load_eq_of_lookup' (hotherIdF _ (Ne.symm hrel.regsMemDisj)),
                  load_eq_of_lookup' (hotherIdS _ (Ne.symm hrel.stackMemDisj)),
                  load_eq_of_lookup' (hunchL _ (by have := hpbC.1; omega))]
              exact hmemEqC i hi
          refine ⟨0, Memory.cleanupReusing st.nextId stF, ?_, ?_⟩
          · apply run_prologue _ _ rfl
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 17 _) (bool_val_valid true))
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .lt)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
              (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 19 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_bind (prim_sub_nat_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
            apply mc_bind (prim_cast_u64_id_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
              (u64_val_hasType hsp1_lt64)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 26 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 27 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
            apply mc_call (mapM_eval5
              (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))
              (ref_local_eval (by simp [env_set_self, u256Val]) (u256_val_valid off))
              (ref_const_eval (u256_val_valid 32))) hstepsC (u8_val_hasType (by decide))
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .ne)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 0 < 256)))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 31 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_bind (prim_sub_nat_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
            apply mc_bind (prim_cast_u64_id_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
              (u64_val_hasType hsp1_lt64)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_C) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 37 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepStackC) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _)) hcastRoC)
              (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_6]) (ptr_val_valid _ _ _ _)) hload1_C) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 40 _) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64))) hepMLenC) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 41 _) (ptr_val_valid _ _ _ _)) hmemLenC) (u64_val_hasType hnewLen_lt64)
            apply mc_bind (prim_cast_u256_u64_nat_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64)
              (u64_val_hasType hoff_lt64)
            have hstepsL' : Steps Generated.functions
                (start Generated.functions FunctionId.fn_loadBeWord
                  [.pointer roBytePtrTy b.memAddr, u64Val newLen, u64Val off.toNat, u64Val 32] stC .reuse)
                (.finished (.ok (u256Val w)) stL) := by
              simpa [roBytePtrTy, bytePtrTy, hnewMem_sz, w] using hstepsL
            apply mc_call (mapM_eval4
              (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, newLen, growth]) (u64_val_valid hnewLen_lt64))
              (ref_local_eval (by simp [env_set_self]) (u64_val_valid hoff_lt64))
              (ref_const_eval (u64_val_valid (by omega : 32 < 2 ^ 64)))) hstepsL' (u256_val_hasType w)
            apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (env_set_self _ 44 _) (u256_val_valid w)) hstS) unit_val_hasType
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_6]) (ptr_val_valid _ _ _ _)) hload1_S) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 46 _) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hepPcS) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 47 _) (ptr_val_valid _ _ _ _)) hloadPcS) (u64_val_hasType hpc_lt64)
            apply mc_bind (prim_add_nat_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hpc1_lt64) (u64_val_hasType hpc1_lt64)
            apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (env_set_self _ 49 _) (u64_val_valid hpc1_lt64)) hstF) unit_val_hasType
            exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
          · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
            refine ⟨_, ?_, hrelAfter⟩
            rw [hstep_mload, hmload_eq, ite_eq_left (by omega : totalCost ≤ e.gas)]
            dsimp only
            rw [loadWord_memoryReadBytes_eq newMem off.toNat 32 hoff32_le_new]
            rfl
  · -- Case 2: op = 82 (`MSTORE`, 0x52)
    have hbyte_eq : byteAt e.code e.pc = 0x52 := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
    have hstep_mstore : EthLib.Execution.Evm.step .fusaka e = .next <$> mstoreStep e :=
      ethlib_step_of_memoryData (op := .mstore) hpc (by rw [hbyte_eq]; decide) rfl rfl rfl
    by_cases hsp2 : sp < 2
    · obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
        call_haltError st3 b.regsAddr 5 hv3 hpos3 (by omega) hregs3 (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        simp only [regPtr, regGas, hroff, Nat.zero_add]
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      refine ⟨5, after, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          (by rw [hstep_mstore, ethlib_mstoreStep_lt2 e hsp2]; rfl) (by simp [EvmError.aborts]) hgas0⟩
      apply run_prologue _ _ rfl
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType true)
      apply mc_block
      apply mc_branch_true (ref_local_eval (env_set_self _ 55 _) (bool_val_valid true))
      apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 56 _) (bool_val_valid true))
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 62 _) (bool_val_valid true))
      apply mc_call (mapM_eval2
        (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u8_val_valid (by decide : 5 < 256)))) hstepsH (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self _ 63 _) (u8_val_valid (by decide : 5 < 256))) (u8_val_hasType (by decide))
    · have hsp2' : 2 ≤ sp := by omega
      let off : U256 := e.stack.val[0]'(by omega)
      let val : U256 := e.stack.val[1]'(by omega)
      have hsp1_lt64 : sp - 1 < 2 ^ 64 := by omega
      have hsp2_lt64 : sp - 2 < 2 ^ 64 := by omega
      have hepOff : Memory.elementPointer st3 (.pointer stackPtrTy b.stackAddr) (sp - 1) =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) :=
        stack_elementPointer hv3 hstack3 (by omega)
      have hloadOff : Memory.load st3 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) =
          .ok (u256Val off) := by
        rw [load_eq_of_lookup' (hpres03 _ hstack_lt)]
        simpa [stackPtr, hsoff, off, sp, Nat.sub_zero] using hrel.stackEq 0 (by omega)
      have hepVal : Memory.elementPointer st3 (.pointer stackPtrTy b.stackAddr) (sp - 2) =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) :=
        stack_elementPointer hv3 hstack3 (by omega)
      have hloadVal : Memory.load st3 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) =
          .ok (u256Val val) := by
        rw [load_eq_of_lookup' (hpres03 _ hstack_lt)]
        simpa [stackPtr, hsoff, val, sp, show sp - 1 - 1 = sp - 2 by omega] using hrel.stackEq 1 (by omega)
      have hcg := call_chargeGasAndGrowMem st3 b.regsAddr b.memAddr 3 e.memory.size b.memCap e.gas off 32
        hv3 hpos3 hhead3_160 hregs3 hmem3 hrel.regsMemDisj (by omega) (by omega)
        hmemLen3 hmemCap3 hgas3 hrel.memAligned hrel.memLeCap hrel.memCapAligned hrel.memCapLimit hgas_lt64 (by omega)
      dsimp only at hcg
      let growth := extendMemory e.memory.size [(off, (32 : U256))]
      let newLen := e.memory.size + growth.expandBy
      let totalCost := 3 + growth.cost
      have hmstore_eq : mstoreStep e =
          if totalCost ≤ e.gas then
            let newMem := memoryExtend e.memory growth.expandBy
            .ok { e with
              stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
              memory := memoryWrite newMem off.toNat (wordBytes val)
              gas := e.gas - totalCost
              pc := e.pc + 1 }
          else .error .outOfGas := by
        exact ethlib_mstoreStep_ge2 e hsp2'
      by_cases hcap : (32 : U256) ≠ 0 ∧ b.memCap < off.toNat + (32 : U256).toNat
      · rw [ite_eq_left hcap] at hcg
        obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hunchC⟩ := hcg
        have hpb0C : PreservesHeapBounds st stC := preservesHeapBounds_trans hpb03 hpbC
        have hbC : HeapBoundedBy stC.heap st.nextId st.nextAddress :=
          hpb0C.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
        have hunch0C : CallerHeapUnchanged st (Memory.cleanupReusing st.nextId stC) := fun id hid => by
          rw [cleanupReusing_lookup_lt stC st.nextId id hid, hunchC id (by omega), hpres03 id hid]
        refine ⟨11, Memory.cleanupReusing st.nextId stC, ?_,
          stepOutcomeRel_memCap
            (memNeedsGrowth_mstore hpc hop.symm hrel.memAligned hrel.memLeCap hsp2' hcap.2)
            (frameRel_of_unchanged hrel (cleanupReusing_valid stC st.nextId hvC)
              (cleanupReusing_nextAddress_pos st.nextId stC) (cleanupReusing_nextAddress_le hbC) hunch0C) hunch0C⟩
        apply run_prologue _ _ rfl
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType true)
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self _ 55 _) (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 56 _) (bool_val_valid true))
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 62 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
          (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 69 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 70 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
        apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
        apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp2_lt64)) hsp2_lt64)
          (u64_val_hasType hsp2_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 74 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp2_lt64)) hepVal) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 75 _) (ptr_val_valid _ _ _ _)) hloadVal) (u256_val_hasType val)
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 78 _) (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (u256_val_valid 32)) (u256_val_hasType 32)
        apply mc_call (mapM_eval5
          (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u256Val]) (u256_val_valid off))
          (ref_local_eval (by simp [env_set_self, u256Val]) (u256_val_valid 32))) hstepsC (u8_val_hasType (by decide))
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ne)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 11 < 256)))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 84 _) (bool_val_valid true))
        exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 11 < 256)))
          (u8_val_hasType (by decide))
      · rw [ite_eq_right hcap] at hcg
        by_cases hoog : e.gas < totalCost
        · rw [ite_eq_left hoog] at hcg
          obtain ⟨stC, hstepsC, hvC, hregsC, hgas0C, _, _⟩ := hcg
          let after := Memory.cleanupReusing st.nextId stC
          have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
            simp only [regPtr, regGas, hroff, Nat.zero_add]
            rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stC st.nextId _ hregs_lt)]; exact hgas0C
          refine ⟨4, after, ?_,
            stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
              (by rw [hstep_mstore, hmstore_eq, ite_eq_right (by omega : ¬ totalCost ≤ e.gas)]; rfl)
              (by simp [EvmError.aborts]) hgas0⟩
          apply run_prologue _ _ rfl
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType true)
          apply mc_block
          apply mc_branch_true (ref_local_eval (env_set_self _ 55 _) (bool_val_valid true))
          apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 56 _) (bool_val_valid true))
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 62 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
          apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
            (u64_val_hasType hsp1_lt64)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 69 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 70 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
          apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
          apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp2_lt64)) hsp2_lt64)
            (u64_val_hasType hsp2_lt64)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 74 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp2_lt64)) hepVal) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 75 _) (ptr_val_valid _ _ _ _)) hloadVal) (u256_val_hasType val)
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 78 _) (bool_val_valid true))
          apply mc_jump_hit (ref_const_eval (u256_val_valid 32)) (u256_val_hasType 32)
          apply mc_call (mapM_eval5
            (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u256Val]) (u256_val_valid off))
            (ref_local_eval (by simp [env_set_self, u256Val]) (u256_val_valid 32))) hstepsC (u8_val_hasType (by decide))
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .ne)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 4 < 256)))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 84 _) (bool_val_valid true))
          exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 4 < 256)))
            (u8_val_hasType (by decide))
        · -- Success path for MSTORE
          rw [ite_eq_right hoog] at hcg
          obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hregsC, hmemC,
            hgasC, hmemLenC, hotherRegC, hzeroMemC, holdMemC, _, hotherIdC⟩ := hcg
          have hoff32_le : off.toNat + 32 ≤ b.memCap := by
            have h32 : (32 : U256) ≠ 0 := by decide
            have h32n : (32 : U256).toNat = 32 := by decide
            by_cases hle : off.toNat + 32 ≤ b.memCap
            · exact hle
            · exact absurd ⟨h32, by rw [h32n]; omega⟩ hcap
          have hnewLeCap : newLen ≤ b.memCap :=
            extendMemory_single_le_cap e.memory.size b.memCap off 32 hrel.memAligned hrel.memLeCap hrel.memCapAligned (fun _ => by simpa using hoff32_le)
          have hnewAlign : newLen % 32 = 0 :=
            extendMemory_single_aligned e.memory.size off 32 hrel.memAligned
          have hoff_lt64 : off.toNat < 2 ^ 64 := by have := hrel.memCapLimit; omega
          let newMem := memoryExtend e.memory growth.expandBy
          have hnewMem_sz : newMem.size = newLen := memoryExtend_size e.memory growth.expandBy
          have hoff32_le_new : off.toNat + 32 ≤ newMem.size := by
            rw [hnewMem_sz]
            have := extendMemory_single_covers e.memory.size off 32 hrel.memAligned (by decide)
            have h32n : (32 : U256).toNat = 32 := by decide
            rw [h32n] at this; exact this
          have hmemEqC : ∀ i, i < newMem.size →
              Memory.load stC (memBytePtr b i) = .ok (u8Val (byteAt newMem i).toNat) := by
            intro i hi
            rw [hnewMem_sz] at hi
            rw [byteAt_memoryExtend]
            by_cases hold : i < e.memory.size
            · simp only [hold, ↓reduceIte]
              unfold memBytePtr; rw [holdMemC i hold, load_eq_of_lookup' (hpres03 _ hmem_lt)]
              exact hrel.memEq i hold
            · simp only [hold, ↓reduceIte]
              exact hzeroMemC i (by omega) hi
          obtain ⟨stW, hstepsW, hvW, hpbW, hposW, hnaW, hmemW, hwrittenW, hotherByteW, hotherIdW⟩ :=
            call_storeBeWord stC b.memAddr b.memCap off.toNat val hvC hposC (by omega) hmemC
              (by have := hpbC.1; omega) hoff32_le hrel.memCapLimit
          have hregsW : RegsRegion stW b.regsAddr :=
            regsRegion_of_lookup_eq hregsC (hotherIdW _ (by have := hpbC.1; omega) hrel.regsMemDisj)
          have hload1_W : Memory.load stW (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
              .ok (.pointer regsPtrTy b.regsAddr) := by
            rw [load_eq_of_lookup' (hotherIdW st.nextId (by have := hpbC.1; omega) (by omega)),
                load_eq_of_lookup' (hotherIdC st.nextId (by omega) (by omega) (by omega))]
            exact hload1_3
          have hepSpW : Memory.elementPointer stW (.pointer regsPtrTy b.regsAddr) 1 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regSp⟩) :=
            regs_elementPointer hvW hregsW (by decide)
          obtain ⟨stS, hstS, hvS, hnidS, hnaS, hregsS, hspS, hotherRegS, hotherIdS⟩ :=
            regs_store_ok hvW hregsW (by decide : regSp < regCount) hsp2_lt64
          have hload1_S : Memory.load stS (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
              .ok (.pointer regsPtrTy b.regsAddr) := by
            rw [load_eq_of_lookup' (hotherIdS st.nextId (by omega))]; exact hload1_W
          have hepPcS : Memory.elementPointer stS (.pointer regsPtrTy b.regsAddr) 0 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) :=
            regs_elementPointer hvS hregsS (by decide)
          have hloadPcS : Memory.load stS (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) =
              .ok (u64Val e.pc) := by
            rw [hotherRegS regPc (by decide),
                load_eq_of_lookup' (hotherIdW _ (by have := hpbC.1; omega) hrel.regsMemDisj),
                hotherRegC regPc (by decide) (by decide) (by decide),
                load_eq_of_lookup' (hpres03 _ hregs_lt)]
            simpa [regPtr, hroff, u64Val] using hrel.pcEq
          obtain ⟨stF, hstF, hvF, hnidF, hnaF, hregsF, hpcF, hotherRegF, hotherIdF⟩ :=
            regs_store_ok hvS hregsS (by decide : regPc < regCount) hpc1_lt64
          have hpb0F : PreservesHeapBounds st stF :=
            preservesHeapBounds_trans hpb03 (preservesHeapBounds_trans hpbC
              (preservesHeapBounds_trans hpbW (preservesHeapBounds_trans
                (preservesHeapBounds_of_store hstS) (preservesHeapBounds_of_store hstF))))
          have hbF : HeapBoundedBy stF.heap st.nextId st.nextAddress :=
            hpb0F.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
          let finalMem := memoryWrite newMem off.toNat (wordBytes val)
          have hfinalMem_sz : finalMem.size = newLen := by
            rw [memoryWrite_size newMem off.toNat (wordBytes val) (by rw [wordBytes_size]; exact hoff32_le_new), hnewMem_sz]
          have hregs_unch_W : ∀ r < 10, r ≠ regPc → r ≠ regSp →
              Memory.load stF (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) =
              Memory.load stC (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) := fun r hr hnpc hnsp => by
            rw [hotherRegF r hnpc, hotherRegS r hnsp,
                load_eq_of_lookup' (hotherIdW _ (by have := hpbC.1; omega) hrel.regsMemDisj)]
          let newStack : Stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
          have hrelAfter : FrameRel (Memory.cleanupReusing st.nextId stF) b
              { e with stack := newStack, memory := finalMem, gas := e.gas - totalCost, pc := e.pc + 1 } 3072 := by
            apply frameRel_of_regs_stack_mem_update hrel hvF hbF hregsF
              (stackRegion_of_lookup_eq hstack3 (by
                rw [hotherIdF _ (Ne.symm hrel.regsStackDisj), hotherIdS _ (Ne.symm hrel.regsStackDisj),
                    hotherIdW _ (by have := hpbC.1; omega) hrel.stackMemDisj,
                    hotherIdC _ (by omega) (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj]))
              (byteRegion_of_lookup_eq hmemW (by
                rw [hotherIdF _ (Ne.symm hrel.regsMemDisj), hotherIdS _ (Ne.symm hrel.regsMemDisj)]))
              (by omega) (by omega) hpc1_bound (by omega)
            · intro id hid hnr hns hnm
              rw [hotherIdF id hnr, hotherIdS id hnr, hotherIdW id (by have := hpbC.1; omega) hnm,
                  hotherIdC id (by omega) hnr hnm, hpres03 id hid]
            · simpa [regPtr, hroff, u64Val] using hpcF
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hotherRegF regSp (by decide)]
              have hlen : newStack.val.length = sp - 2 := by simp [newStack, sp]
              rw [hlen]; exact hspS
            · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_W regGas (by decide) (by decide) (by decide)]; exact hgasC
            · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_W regMemLen (by decide) (by decide) (by decide), hfinalMem_sz]; exact hmemLenC
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_W regMemCap (by decide) (by decide) (by decide),
                  hotherRegC regMemCap (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memCapEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_W regCodeLen (by decide) (by decide) (by decide),
                  hotherRegC regCodeLen (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.codeLenEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_W regCalldataLen (by decide) (by decide) (by decide),
                  hotherRegC regCalldataLen (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.calldataLenEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_W regReturndataLen (by decide) (by decide) (by decide),
                  hotherRegC regReturndataLen (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.returndataLenEq
            · intro i hi
              have hlen : newStack.val.length = sp - 2 := by simp [newStack, sp]
              have hluS_F : stF.heap.lookup b.stackAddr.allocation = st.heap.lookup b.stackAddr.allocation := by
                rw [hotherIdF _ (Ne.symm hrel.regsStackDisj), hotherIdS _ (Ne.symm hrel.regsStackDisj),
                    hotherIdW _ (by have := hpbC.1; omega) hrel.stackMemDisj,
                    hotherIdC _ (by omega) (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj,
                    hpres03 _ hstack_lt]
              unfold stackPtr; rw [load_eq_of_lookup' hluS_F]
              have hi2 : 2 + i < sp := by omega
              have hidx : newStack.val.length - 1 - i = sp - 1 - (2 + i) := by omega
              have hget : newStack.val[i]'hi = e.stack.val[2 + i]'hi2 := by simp [newStack, List.getElem_drop]
              rw [hidx, hget]; exact hrel.stackEq (2 + i) hi2
            · intro i hi
              have hluM_F : stF.heap.lookup b.memAddr.allocation = stW.heap.lookup b.memAddr.allocation := by
                rw [hotherIdF _ (Ne.symm hrel.regsMemDisj), hotherIdS _ (Ne.symm hrel.regsMemDisj)]
              unfold memBytePtr; rw [load_eq_of_lookup' hluM_F]
              rw [byteAt_memoryWrite newMem off.toNat (wordBytes val) (by rw [wordBytes_size]; exact hoff32_le_new) i (by omega)]
              by_cases hin : off.toNat ≤ i ∧ i < off.toNat + (wordBytes val).size
              · rw [ite_eq_left hin]
                have hlt32 : i - off.toNat < 32 := by rw [wordBytes_size] at hin; omega
                have heqi : off.toNat + (i - off.toNat) = i := by omega
                simpa [heqi] using hwrittenW (i - off.toNat) hlt32
              · rw [ite_eq_right hin]
                rw [hotherByteW i (by rw [wordBytes_size] at hin; omega)]
                exact hmemEqC i (by omega)
          refine ⟨0, Memory.cleanupReusing st.nextId stF, ?_, ?_⟩
          · apply run_prologue _ _ rfl
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType true)
            apply mc_block
            apply mc_branch_true (ref_local_eval (env_set_self _ 55 _) (bool_val_valid true))
            apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 56 _) (bool_val_valid true))
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .lt)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
              (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 62 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
            apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
              (u64_val_hasType hsp1_lt64)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 69 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 70 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
            apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
            apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp2_lt64)) hsp2_lt64)
              (u64_val_hasType hsp2_lt64)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 74 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp2_lt64)) hepVal) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 75 _) (ptr_val_valid _ _ _ _)) hloadVal) (u256_val_hasType val)
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 78 _) (bool_val_valid true))
            apply mc_jump_hit (ref_const_eval (u256_val_valid 32)) (u256_val_hasType 32)
            apply mc_call (mapM_eval5
              (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u256Val]) (u256_val_valid off))
              (ref_local_eval (by simp [env_set_self, u256Val]) (u256_val_valid 32))) hstepsC (u8_val_hasType (by decide))
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .ne)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 0 < 256)))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 84 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 89 _) (bool_val_valid true))
            apply mc_bind (prim_cast_u256_u64_nat_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64)
              (u64_val_hasType hoff_lt64)
            apply mc_call (mapM_eval3
              (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_self]) (u64_val_valid hoff_lt64))
              (ref_local_eval (by simp [env_set_ne, env_set_self]) (u256_val_valid val))) hstepsW unit_val_hasType
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_6]) (ptr_val_valid _ _ _ _)) hload1_W) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 101 _) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSpW) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
            apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (env_set_self _ 103 _) (u64_val_valid hsp2_lt64)) hstS) unit_val_hasType
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_6]) (ptr_val_valid _ _ _ _)) hload1_S) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 105 _) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hepPcS) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 106 _) (ptr_val_valid _ _ _ _)) hloadPcS) (u64_val_hasType hpc_lt64)
            apply mc_bind (prim_add_nat_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hpc1_lt64) (u64_val_hasType hpc1_lt64)
            apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (env_set_self _ 108 _) (u64_val_valid hpc1_lt64)) hstF) unit_val_hasType
            exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
          · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
            exact ⟨_, by rw [hstep_mstore, hmstore_eq, ite_eq_left (by omega : totalCost ≤ e.gas)]; rfl, hrelAfter⟩
  · -- Case 3: op = 83 (`MSTORE8`, 0x53)
    have hbyte_eq : byteAt e.code e.pc = 0x53 := UInt8.toNat_inj.mp (by rw [← hop]; rfl)
    have hstep_mstore8 : EthLib.Execution.Evm.step .fusaka e = .next <$> mstore8Step e :=
      ethlib_step_of_memoryData (op := .mstore8) hpc (by rw [hbyte_eq]; decide) rfl rfl rfl
    by_cases hsp2 : sp < 2
    · obtain ⟨stH, hstepsH, _, _, _, _, hgas0H, _, _⟩ :=
        call_haltError st3 b.regsAddr 5 hv3 hpos3 (by omega) hregs3 (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        simp only [regPtr, regGas, hroff, Nat.zero_add]
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      refine ⟨5, after, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
          (by rw [hstep_mstore8, ethlib_mstore8Step_lt2 e hsp2]; rfl) (by simp [EvmError.aborts]) hgas0⟩
      apply run_prologue _ _ rfl
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self _ 55 _) (bool_val_valid false))
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 83 < 256))) (by decide)) (bool_val_hasType true)
      apply mc_jump_hit (ref_local_eval (env_set_self _ 58 _) (bool_val_valid true)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 56 _) (bool_val_valid true))
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 62 _) (bool_val_valid true))
      apply mc_call (mapM_eval2
        (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u8_val_valid (by decide : 5 < 256)))) hstepsH (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self _ 63 _) (u8_val_valid (by decide : 5 < 256))) (u8_val_hasType (by decide))
    · have hsp2' : 2 ≤ sp := by omega
      let off : U256 := e.stack.val[0]'(by omega)
      let val : U256 := e.stack.val[1]'(by omega)
      have hsp1_lt64 : sp - 1 < 2 ^ 64 := by omega
      have hsp2_lt64 : sp - 2 < 2 ^ 64 := by omega
      have hepOff : Memory.elementPointer st3 (.pointer stackPtrTy b.stackAddr) (sp - 1) =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) :=
        stack_elementPointer hv3 hstack3 (by omega)
      have hloadOff : Memory.load st3 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 1)⟩) =
          .ok (u256Val off) := by
        rw [load_eq_of_lookup' (hpres03 _ hstack_lt)]
        simpa [stackPtr, hsoff, off, sp, Nat.sub_zero] using hrel.stackEq 0 (by omega)
      have hepVal : Memory.elementPointer st3 (.pointer stackPtrTy b.stackAddr) (sp - 2) =
          .ok (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) :=
        stack_elementPointer hv3 hstack3 (by omega)
      have hloadVal : Memory.load st3 (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (sp - 2)⟩) =
          .ok (u256Val val) := by
        rw [load_eq_of_lookup' (hpres03 _ hstack_lt)]
        simpa [stackPtr, hsoff, val, sp, show sp - 1 - 1 = sp - 2 by omega] using hrel.stackEq 1 (by omega)
      have hcg := call_chargeGasAndGrowMem st3 b.regsAddr b.memAddr 3 e.memory.size b.memCap e.gas off 1
        hv3 hpos3 hhead3_160 hregs3 hmem3 hrel.regsMemDisj (by omega) (by omega)
        hmemLen3 hmemCap3 hgas3 hrel.memAligned hrel.memLeCap hrel.memCapAligned hrel.memCapLimit hgas_lt64 (by omega)
      dsimp only at hcg
      let growth := extendMemory e.memory.size [(off, (1 : U256))]
      let newLen := e.memory.size + growth.expandBy
      let totalCost := 3 + growth.cost
      let bArr : ByteArray := ⟨#[UInt8.ofNat val.toNat]⟩
      have hmstore8_eq : mstore8Step e =
          if totalCost ≤ e.gas then
            let newMem := memoryExtend e.memory growth.expandBy
            .ok { e with
              stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
              memory := memoryWrite newMem off.toNat bArr
              gas := e.gas - totalCost
              pc := e.pc + 1 }
          else .error .outOfGas := by
        exact ethlib_mstore8Step_ge2 e hsp2'
      by_cases hcap : (1 : U256) ≠ 0 ∧ b.memCap < off.toNat + (1 : U256).toNat
      · rw [ite_eq_left hcap] at hcg
        obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hunchC⟩ := hcg
        have hpb0C : PreservesHeapBounds st stC := preservesHeapBounds_trans hpb03 hpbC
        have hbC : HeapBoundedBy stC.heap st.nextId st.nextAddress :=
          hpb0C.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
        have hunch0C : CallerHeapUnchanged st (Memory.cleanupReusing st.nextId stC) := fun id hid => by
          rw [cleanupReusing_lookup_lt stC st.nextId id hid, hunchC id (by omega), hpres03 id hid]
        refine ⟨11, Memory.cleanupReusing st.nextId stC, ?_,
          stepOutcomeRel_memCap
            (memNeedsGrowth_mstore8 hpc hop.symm hrel.memAligned hrel.memLeCap hsp2' hcap.2)
            (frameRel_of_unchanged hrel (cleanupReusing_valid stC st.nextId hvC)
              (cleanupReusing_nextAddress_pos st.nextId stC) (cleanupReusing_nextAddress_le hbC) hunch0C) hunch0C⟩
        apply run_prologue _ _ rfl
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
        apply mc_block
        apply mc_branch_false (ref_local_eval (env_set_self _ 55 _) (bool_val_valid false))
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 83 < 256))) (by decide)) (bool_val_hasType true)
        apply mc_jump_hit (ref_local_eval (env_set_self _ 58 _) (bool_val_valid true)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 56 _) (bool_val_valid true))
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 62 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
          (u64_val_hasType hsp1_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 69 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 70 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
        apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
          (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
        apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp2_lt64)) hsp2_lt64)
          (u64_val_hasType hsp2_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 74 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp2_lt64)) hepVal) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 75 _) (ptr_val_valid _ _ _ _)) hloadVal) (u256_val_hasType val)
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 78 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval (u256_val_valid 1)) (u256_val_hasType 1)
        apply mc_call (mapM_eval5
          (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))
          (ref_local_eval (by simp [env_set_ne, env_set_self, u256Val]) (u256_val_valid off))
          (ref_local_eval (by simp [env_set_self, u256Val]) (u256_val_valid 1))) hstepsC (u8_val_hasType (by decide))
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ne)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 11 < 256)))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 84 _) (bool_val_valid true))
        exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 11 < 256)))
          (u8_val_hasType (by decide))
      · rw [ite_eq_right hcap] at hcg
        by_cases hoog : e.gas < totalCost
        · rw [ite_eq_left hoog] at hcg
          obtain ⟨stC, hstepsC, hvC, hregsC, hgas0C, _, _⟩ := hcg
          let after := Memory.cleanupReusing st.nextId stC
          have hgas0 : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
            simp only [regPtr, regGas, hroff, Nat.zero_add]
            rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stC st.nextId _ hregs_lt)]; exact hgas0C
          refine ⟨4, after, ?_,
            stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
              (by rw [hstep_mstore8, hmstore8_eq, ite_eq_right (by omega : ¬ totalCost ≤ e.gas)]; rfl)
              (by simp [EvmError.aborts]) hgas0⟩
          apply run_prologue _ _ rfl
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
          apply mc_block
          apply mc_branch_false (ref_local_eval (env_set_self _ 55 _) (bool_val_valid false))
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 83 < 256))) (by decide)) (bool_val_hasType true)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 58 _) (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 56 _) (bool_val_valid true))
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 62 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
          apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
            (u64_val_hasType hsp1_lt64)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 69 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 70 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
          apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
          apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp2_lt64)) hsp2_lt64)
            (u64_val_hasType hsp2_lt64)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 74 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp2_lt64)) hepVal) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 75 _) (ptr_val_valid _ _ _ _)) hloadVal) (u256_val_hasType val)
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .eq)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 78 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval (u256_val_valid 1)) (u256_val_hasType 1)
          apply mc_call (mapM_eval5
            (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u256Val]) (u256_val_valid off))
            (ref_local_eval (by simp [env_set_self, u256Val]) (u256_val_valid 1))) hstepsC (u8_val_hasType (by decide))
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .ne)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 4 < 256)))
            (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 84 _) (bool_val_valid true))
          exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]) (u8_val_valid (by decide : 4 < 256)))
            (u8_val_hasType (by decide))
        · -- Success path for MSTORE8
          rw [ite_eq_right hoog] at hcg
          obtain ⟨stC, hstepsC, hvC, hpbC, hposC, hnaC, hregsC, hmemC,
            hgasC, hmemLenC, hotherRegC, hzeroMemC, holdMemC, _, hotherIdC⟩ := hcg
          have hoff1_le : off.toNat + 1 ≤ b.memCap := by
            have h1 : (1 : U256) ≠ 0 := by decide
            have h1n : (1 : U256).toNat = 1 := by decide
            by_cases hle : off.toNat + 1 ≤ b.memCap
            · exact hle
            · exact absurd ⟨h1, by rw [h1n]; omega⟩ hcap
          have hnewLeCap : newLen ≤ b.memCap :=
            extendMemory_single_le_cap e.memory.size b.memCap off 1 hrel.memAligned hrel.memLeCap hrel.memCapAligned (fun _ => by simpa using hoff1_le)
          have hnewAlign : newLen % 32 = 0 :=
            extendMemory_single_aligned e.memory.size off 1 hrel.memAligned
          have hoff_lt64 : off.toNat < 2 ^ 64 := by have := hrel.memCapLimit; omega
          let newMem := memoryExtend e.memory growth.expandBy
          have hnewMem_sz : newMem.size = newLen := memoryExtend_size e.memory growth.expandBy
          have hoff1_le_new : off.toNat + 1 ≤ newMem.size := by
            rw [hnewMem_sz]
            have := extendMemory_single_covers e.memory.size off 1 hrel.memAligned (by decide)
            have h1n : (1 : U256).toNat = 1 := by decide
            rw [h1n] at this; exact this
          have hmemEqC : ∀ i, i < newMem.size →
              Memory.load stC (memBytePtr b i) = .ok (u8Val (byteAt newMem i).toNat) := by
            intro i hi
            rw [hnewMem_sz] at hi
            rw [byteAt_memoryExtend]
            by_cases hold : i < e.memory.size
            · simp only [hold, ↓reduceIte]
              unfold memBytePtr; rw [holdMemC i hold, load_eq_of_lookup' (hpres03 _ hmem_lt)]
              exact hrel.memEq i hold
            · simp only [hold, ↓reduceIte]
              exact hzeroMemC i (by omega) hi
          have hload3_C : Memory.load stC (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 2, 0⟩) =
              .ok (.pointer memPtrTy b.memAddr) := by
            rw [load_eq_of_lookup' (hotherIdC (st.nextId + 2) (by omega) (by omega) (by omega))]; exact hload3_3
          have hepByteC : Memory.elementPointer stC (.pointer memPtrTy b.memAddr) off.toNat =
              .ok (memBytePtr b off.toNat) :=
            region_elementPointer (view := ⟨b.memAddr, b.memCap⟩) (write := true) (mutable := true) hvC hmemC (by dsimp only; omega)
          let byteVal : Nat := val.toNat &&& 255
          have hbyte_eq_mod : byteVal = (UInt8.ofNat val.toNat).toNat := by
            simp only [byteVal, nat_and_255_eq_mod, UInt8.toNat_ofNat]; rfl
          have hbyte_lt256 : byteVal < 256 := by rw [hbyte_eq_mod]; exact (UInt8.ofNat val.toNat).toNat_lt
          have hbyte_lt256w : byteVal < 2 ^ 256 := by omega
          obtain ⟨stW, hstW, hvW, hnidW, hnaW, hhbW, hmemW, hwrittenW, hotherByteW, hotherIdW⟩ :=
            mem_byte_store_step hvC hmemC (by omega : off.toNat < b.memCap) hbyte_lt256
          have hregsW : RegsRegion stW b.regsAddr :=
            regsRegion_of_lookup_eq hregsC (hotherIdW _ hrel.regsMemDisj)
          have hload1_W : Memory.load stW (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
              .ok (.pointer regsPtrTy b.regsAddr) := by
            rw [load_eq_of_lookup' (hotherIdW st.nextId (by omega)),
                load_eq_of_lookup' (hotherIdC st.nextId (by omega) (by omega) (by omega))]
            exact hload1_3
          have hepSpW : Memory.elementPointer stW (.pointer regsPtrTy b.regsAddr) 1 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regSp⟩) :=
            regs_elementPointer hvW hregsW (by decide)
          obtain ⟨stS, hstS, hvS, hnidS, hnaS, hregsS, hspS, hotherRegS, hotherIdS⟩ :=
            regs_store_ok hvW hregsW (by decide : regSp < regCount) hsp2_lt64
          have hload1_S : Memory.load stS (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
              .ok (.pointer regsPtrTy b.regsAddr) := by
            rw [load_eq_of_lookup' (hotherIdS st.nextId (by omega))]; exact hload1_W
          have hepPcS : Memory.elementPointer stS (.pointer regsPtrTy b.regsAddr) 0 =
              .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) :=
            regs_elementPointer hvS hregsS (by decide)
          have hloadPcS : Memory.load stS (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regPc⟩) =
              .ok (u64Val e.pc) := by
            rw [hotherRegS regPc (by decide),
                load_eq_of_lookup' (hotherIdW _ hrel.regsMemDisj),
                hotherRegC regPc (by decide) (by decide) (by decide),
                load_eq_of_lookup' (hpres03 _ hregs_lt)]
            simpa [regPtr, hroff, u64Val] using hrel.pcEq
          obtain ⟨stF, hstF, hvF, hnidF, hnaF, hregsF, hpcF, hotherRegF, hotherIdF⟩ :=
            regs_store_ok hvS hregsS (by decide : regPc < regCount) hpc1_lt64
          have hpb0F : PreservesHeapBounds st stF :=
            preservesHeapBounds_trans hpb03 (preservesHeapBounds_trans hpbC
              (preservesHeapBounds_trans (preservesHeapBounds_of_store hstW) (preservesHeapBounds_trans
                (preservesHeapBounds_of_store hstS) (preservesHeapBounds_of_store hstF))))
          have hbF : HeapBoundedBy stF.heap st.nextId st.nextAddress :=
            hpb0F.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hrel.stateValid)
          let finalMem := memoryWrite newMem off.toNat bArr
          have hbArr_sz : bArr.size = 1 := rfl
          have hfinalMem_sz : finalMem.size = newLen := by
            rw [memoryWrite_size newMem off.toNat bArr (by rw [hbArr_sz]; exact hoff1_le_new), hnewMem_sz]
          have hregs_unch_W : ∀ r < 10, r ≠ regPc → r ≠ regSp →
              Memory.load stF (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) =
              Memory.load stC (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * r⟩) := fun r hr hnpc hnsp => by
            rw [hotherRegF r hnpc, hotherRegS r hnsp,
                load_eq_of_lookup' (hotherIdW _ hrel.regsMemDisj)]
          let newStack : Stack := ⟨e.stack.val.drop 2, by have := e.stack.property; simp; omega⟩
          have hrelAfter : FrameRel (Memory.cleanupReusing st.nextId stF) b
              { e with stack := newStack, memory := finalMem, gas := e.gas - totalCost, pc := e.pc + 1 } 3072 := by
            apply frameRel_of_regs_stack_mem_update hrel hvF hbF hregsF
              (stackRegion_of_lookup_eq hstack3 (by
                rw [hotherIdF _ (Ne.symm hrel.regsStackDisj), hotherIdS _ (Ne.symm hrel.regsStackDisj),
                    hotherIdW _ hrel.stackMemDisj,
                    hotherIdC _ (by omega) (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj]))
              (byteRegion_of_lookup_eq hmemW (by
                rw [hotherIdF _ (Ne.symm hrel.regsMemDisj), hotherIdS _ (Ne.symm hrel.regsMemDisj)]))
              (by omega) (by omega) hpc1_bound (by omega)
            · intro id hid hnr hns hnm
              rw [hotherIdF id hnr, hotherIdS id hnr, hotherIdW id hnm,
                  hotherIdC id (by omega) hnr hnm, hpres03 id hid]
            · simpa [regPtr, hroff, u64Val] using hpcF
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hotherRegF regSp (by decide)]
              have hlen : newStack.val.length = sp - 2 := by simp [newStack, sp]
              rw [hlen]; exact hspS
            · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_W regGas (by decide) (by decide) (by decide)]; exact hgasC
            · simp only [regPtr, hroff, Nat.zero_add]; rw [hregs_unch_W regMemLen (by decide) (by decide) (by decide), hfinalMem_sz]; exact hmemLenC
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_W regMemCap (by decide) (by decide) (by decide),
                  hotherRegC regMemCap (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.memCapEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_W regCodeLen (by decide) (by decide) (by decide),
                  hotherRegC regCodeLen (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.codeLenEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_W regCalldataLen (by decide) (by decide) (by decide),
                  hotherRegC regCalldataLen (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.calldataLenEq
            · simp only [regPtr, hroff, Nat.zero_add]
              rw [hregs_unch_W regReturndataLen (by decide) (by decide) (by decide),
                  hotherRegC regReturndataLen (by decide) (by decide) (by decide),
                  load_eq_of_lookup' (hpres03 _ hregs_lt)]; simpa [regPtr, hroff, u64Val] using hrel.returndataLenEq
            · intro i hi
              have hlen : newStack.val.length = sp - 2 := by simp [newStack, sp]
              have hluS_F : stF.heap.lookup b.stackAddr.allocation = st.heap.lookup b.stackAddr.allocation := by
                rw [hotherIdF _ (Ne.symm hrel.regsStackDisj), hotherIdS _ (Ne.symm hrel.regsStackDisj),
                    hotherIdW _ hrel.stackMemDisj,
                    hotherIdC _ (by omega) (Ne.symm hrel.regsStackDisj) hrel.stackMemDisj,
                    hpres03 _ hstack_lt]
              unfold stackPtr; rw [load_eq_of_lookup' hluS_F]
              have hi2 : 2 + i < sp := by omega
              have hidx : newStack.val.length - 1 - i = sp - 1 - (2 + i) := by omega
              have hget : newStack.val[i]'hi = e.stack.val[2 + i]'hi2 := by simp [newStack, List.getElem_drop]
              rw [hidx, hget]; exact hrel.stackEq (2 + i) hi2
            · intro i hi
              have hluM_F : stF.heap.lookup b.memAddr.allocation = stW.heap.lookup b.memAddr.allocation := by
                rw [hotherIdF _ (Ne.symm hrel.regsMemDisj), hotherIdS _ (Ne.symm hrel.regsMemDisj)]
              unfold memBytePtr; rw [load_eq_of_lookup' hluM_F]
              rw [byteAt_memoryWrite newMem off.toNat bArr (by rw [hbArr_sz]; exact hoff1_le_new) i (by omega)]
              by_cases hin : off.toNat ≤ i ∧ i < off.toNat + bArr.size
              · rw [ite_eq_left hin]
                have heq : i = off.toNat := by rw [hbArr_sz] at hin; omega
                subst heq
                have hb0 : (byteAt bArr (off.toNat - off.toNat)).toNat = byteVal := by
                  rw [Nat.sub_self, hbyte_eq_mod]; rfl
                rw [hb0]; exact hwrittenW
              · rw [ite_eq_right hin]
                have hne : i ≠ off.toNat := by rw [hbArr_sz] at hin; omega
                rw [hotherByteW i hne]
                exact hmemEqC i (by omega)
          refine ⟨0, Memory.cleanupReusing st.nextId stF, ?_, ?_⟩
          · apply run_prologue _ _ rfl
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
            apply mc_block
            apply mc_branch_false (ref_local_eval (env_set_self _ 55 _) (bool_val_valid false))
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 83 < 256))) (by decide)) (bool_val_hasType true)
            apply mc_jump_hit (ref_local_eval (env_set_self _ 58 _) (bool_val_valid true)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 56 _) (bool_val_valid true))
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .lt)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
              (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 62 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) (by omega) hsp1_lt64) (u64_val_hasType hsp1_lt64)
            apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp1_lt64)) hsp1_lt64)
              (u64_val_hasType hsp1_lt64)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 69 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp1_lt64)) hepOff) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 70 _) (ptr_val_valid _ _ _ _)) hloadOff) (u256_val_hasType off)
            apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
            apply mc_bind (prim_cast_u64_id_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sp])) (u64_scalar_valid hsp2_lt64)) hsp2_lt64)
              (u64_val_hasType hsp2_lt64)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_9]) (ptr_val_valid _ _ _ _)) hload2_3) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 74 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val, sp]) (u64_val_valid hsp2_lt64)) hepVal) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 75 _) (ptr_val_valid _ _ _ _)) hloadVal) (u256_val_hasType val)
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 78 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval (u256_val_valid 1)) (u256_val_hasType 1)
            apply mc_call (mapM_eval5
              (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64)))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u256Val]) (u256_val_valid off))
              (ref_local_eval (by simp [env_set_self, u256Val]) (u256_val_valid 1))) hstepsC (u8_val_hasType (by decide))
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .ne)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u8Val])) (u8_scalar_valid (by decide : 0 < 256)))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 84 _) (bool_val_valid false))
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_block
            apply mc_bind (prim_cmp_u_eval (op := .eq)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
              (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
            apply mc_branch_false (ref_local_eval (env_set_self _ 89 _) (bool_val_valid false))
            apply mc_bind (prim_cast_u256_u64_nat_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64)
              (u64_val_hasType hoff_lt64)
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_12]) (ptr_val_valid _ _ _ _)) hload3_C) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 94 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hoff_lt64)) hepByteC) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_bitAnd_nat_eval (c := byteVal)
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u256Val])) (u256_scalar_valid val))
              (scalar_ref_const_eval (u256_scalar_valid 255)) rfl)
              (by
                have hpow : (2 : Int) ^ 256 = (2 ^ 256 : Nat) := by simp
                simp [Value.hasType, Value.valid, Value.type, Scalar.Value.valid, Scalar.Value.type, Scalar.Ty.contains, Scalar.Ty.lower, Scalar.Ty.upper, hpow]; omega)
            apply mc_bind (prim_cast_u256_u8_nat_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self]))
                (by
                  have hpow : (2 : Int) ^ 256 = (2 ^ 256 : Nat) := by simp
                  simp [Scalar.Value.valid, Scalar.Ty.contains, Scalar.Ty.lower, Scalar.Ty.upper, hpow]; omega)) hbyte_lt256)
              (u8_val_hasType hbyte_lt256)
            apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self, memBytePtr]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env_set_self, u8Val]) (u8_val_valid hbyte_lt256)) hstW) unit_val_hasType
            apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_6]) (ptr_val_valid _ _ _ _)) hload1_W) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 101 _) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 1 < 2 ^ 64))) hepSpW) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_sub_nat_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_15, u64Val, sp])) (u64_scalar_valid hsp_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 2 < 2 ^ 64))) (by omega) hsp2_lt64) (u64_val_hasType hsp2_lt64)
            apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (env_set_self _ 103 _) (u64_val_valid hsp2_lt64)) hstS) unit_val_hasType
            apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he15_6]) (ptr_val_valid _ _ _ _)) hload1_S) (ptr_val_hasType _ _ _ _)
            apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 105 _) (ptr_val_valid _ _ _ _))
              (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hepPcS) (ptr_val_hasType _ _ _ _)
            apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 106 _) (ptr_val_valid _ _ _ _)) hloadPcS) (u64_val_hasType hpc_lt64)
            apply mc_bind (prim_add_nat_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpc_lt64))
              (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hpc1_lt64) (u64_val_hasType hpc1_lt64)
            apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (env_set_self _ 108 _) (u64_val_valid hpc1_lt64)) hstF) unit_val_hasType
            exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
          · unfold StepOutcomeRel; simp only [statusRunning, ↓reduceIte]
            exact ⟨_, by rw [hstep_mstore8, hmstore8_eq, ite_eq_left (by omega : totalCost ≤ e.gas)]; rfl, hrelAfter⟩
  · -- Case 4: op = 94 (`MCOPY`, 0x5e) — direct delegation to `call_stepMcopy`!
    have hrel3 : FrameRel st3 b e 2048 :=
      frameRel_prologue_downgrade hrel hv3 hpos3 (by omega : st3.nextAddress ≤ st.nextAddress + 48) (by omega) hpres03
    obtain ⟨statusM, stM, hstat_lt256, hstepsM, houtM⟩ := call_stepMcopy st3 b e hop.symm hpc hrel3
    refine ⟨statusM, Memory.cleanupReusing st.nextId stM, ?_,
      stepOutcomeRel_lift_cleanup hrel (by decide) hpb03 hpres03 hstepsM houtM⟩
    apply run_prologue _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_block
    apply mc_branch_false (ref_local_eval (env_set_self _ 55 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 83 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 58 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 56 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 94 < 256))) (by decide)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 114 _) (bool_val_valid true))
    apply mc_call (mapM_eval3
      (ref_local_eval (by simp [env_set_ne, he15_1]) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, he15_2]) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, he15_3]) (ptr_val_valid _ _ _ _))) hstepsM (u8_val_hasType hstat_lt256)
    exact mc_ret_top (ref_local_eval (env_set_self _ 115 _) (u8_val_valid hstat_lt256)) (u8_val_hasType hstat_lt256)
  · -- Case 5: op = 243 (`RETURN`, 0xf3) — delegates to `stepMemory_retrev_core`
    let envRR := (((((((env15.set 17 (.scalar (.bool false))).set 16 (.scalar .unit)).set
      55 (.scalar (.bool false))).set 58 (.scalar (.bool false))).set 56 (.scalar (.bool false))).set
      54 (.scalar .unit)).set 114 (.scalar (.bool false))) |>.set 113 (.scalar .unit)
    obtain ⟨statusR, afterR, hstepsR, houtR⟩ :=
      stepMemory_retrev_core st st3 b e 243 args envRR st.nextId (st.nextId + 1)
        hrel hpc hop (.inl rfl) hv3 hpos3 hnid3_eq hna3_le rfl rfl hpb03 hpres03 hload1_3 hload2_3
        (by simp [envRR, env_set_ne, he15_0]) (by simp [envRR, env_set_ne, he15_1])
        (by simp [envRR, env_set_ne, he15_3]) (by simp [envRR, env_set_ne, he15_6])
        (by simp [envRR, env_set_ne, he15_9]) (by simpa [sp] using (by simp [envRR, env_set_ne, he15_15] : envRR 15 = some (u64Val sp)))
    refine ⟨statusR, afterR, ?_, houtR⟩
    apply run_prologue _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_block
    apply mc_branch_false (ref_local_eval (env_set_self _ 55 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 83 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 58 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 56 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 94 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 114 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact hstepsR
  · -- Case 6: op = 253 (`REVERT`, 0xfd) — delegates to `stepMemory_retrev_core`
    let envRR := (((((((env15.set 17 (.scalar (.bool false))).set 16 (.scalar .unit)).set
      55 (.scalar (.bool false))).set 58 (.scalar (.bool false))).set 56 (.scalar (.bool false))).set
      54 (.scalar .unit)).set 114 (.scalar (.bool false))) |>.set 113 (.scalar .unit)
    obtain ⟨statusR, afterR, hstepsR, houtR⟩ :=
      stepMemory_retrev_core st st3 b e 253 args envRR st.nextId (st.nextId + 1)
        hrel hpc hop (.inr rfl) hv3 hpos3 hnid3_eq hna3_le rfl rfl hpb03 hpres03 hload1_3 hload2_3
        (by simp [envRR, env_set_ne, he15_0]) (by simp [envRR, env_set_ne, he15_1])
        (by simp [envRR, env_set_ne, he15_3]) (by simp [envRR, env_set_ne, he15_6])
        (by simp [envRR, env_set_ne, he15_9]) (by simpa [sp] using (by simp [envRR, env_set_ne, he15_15] : envRR 15 = some (u64Val sp)))
    refine ⟨statusR, afterR, ?_, houtR⟩
    apply run_prologue _ _ rfl
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he15_0)) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 17 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 82 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_block
    apply mc_branch_false (ref_local_eval (env_set_self _ 55 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 83 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self _ 58 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 56 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .eq)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he15_0, u8Val])) (u8_scalar_valid hop_lt256))
      (scalar_ref_const_eval (u8_scalar_valid (by decide : 94 < 256))) (by decide)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 114 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact hstepsR

end GuillotineEthLib.StepMemData
