/-
  GuillotineEthLib.MemCapAnalysis

  Quadratic memory-gas bounds, non-vacuity of `statusMemCapExceeded`, and
  universal frame-level conservation invariants directly over canonical
  `ethereum/EthLib` (`EthLib.Execution.Evm.step .fusaka`):

    1. `extendMemory_cost_and_aligned`: exact telescoping identity
         `(extendMemory cur ranges).cost = memoryGasCost (cur + expandBy) - memoryGasCost cur`
       for arbitrary range lists `ranges`.
    2. `memNeedsGrowth_implies_ethlib_outOfGas`: whenever the current frame's
       remaining gas plus sunk memory gas lies below `memoryGasCost (cap + 32)`,
       `MemNeedsGrowth e cap` provably implies `EthLib.Execution.Evm.step .fusaka e = .error .outOfGas`.
    3. `mainnet_memNeedsGrowth_is_outOfGas`: at `maxAlignedMemCap = 0xFFFFE0` (16 MiB)
       and `mainnetMaxGas = 538_443_775` (~15× Ethereum mainnet's 36M block gas limit),
       `statusMemCapExceeded` is mathematically equivalent to `OutOfGas` — dynamic
       reallocation past 16 MiB is unreachable.
    4. `inKernel_step_preserves_hostFields`: all 117 in-kernel opcodes leave
       `e.message`, `e.state`, and `e.substate` identically unchanged.
    5. `ethlib_step_preserves_gas_plus_memCost`: across ALL 154 Fusaka opcodes
       (including host ops and recursive child calls), `e.memory.size % 32 = 0` is
       preserved and `e.gas + memoryGasCost e.memory.size` is non-increasing.
-/
import GuillotineEthLib.RefinementSpec

namespace GuillotineEthLib.MemCapAnalysis

open EthLib.Base (Fork U256 byteAt toAddressMasked)
open EthLib.Execution.Evm
open GuillotineEthLib.RefinementSpec

/-! ## Concrete mainnet buffer & gas bounds -/

/-- Largest 32-byte-aligned buffer capacity within `FrameRel`'s `0xFFFFFF` cap (`16_777_184` B). -/
def maxAlignedMemCap : Nat := 0xFFFFE0

/-- Maximum frame gas budget (`538_443_775`, ~15× mainnet's 36M block gas limit) under which
    expanding EVM memory past `maxAlignedMemCap` (`0xFFFFE0`) is guaranteed `OutOfGas`. -/
def mainnetMaxGas : Nat := 538_443_775

theorem maxAlignedMemCap_le : maxAlignedMemCap ≤ 0xFFFFFF := by decide
theorem maxAlignedMemCap_aligned : maxAlignedMemCap % 32 = 0 := by decide

/-- Exact EthLib quadratic memory gas cost of the first 32-byte word past `maxAlignedMemCap`. -/
theorem memoryGasCost_past_maxAlignedMemCap :
    memoryGasCost (maxAlignedMemCap + 32) = 538_443_776 := by
  decide

/-! ## `ceil32`, `wordCount`, `memoryGasCost`, and `extendMemory` algebra -/

theorem ceil32_ge (n : Nat) : n ≤ ceil32 n := by
  unfold ceil32 WORD_BYTES; split <;> omega

theorem ceil32_mod32 (n : Nat) : ceil32 n % 32 = 0 := by
  unfold ceil32 WORD_BYTES; split <;> omega

theorem ceil32_of_mod32 {n : Nat} (h : n % 32 = 0) : ceil32 n = n := by
  unfold ceil32 WORD_BYTES; simp [h]

theorem ceil32_mono {a b : Nat} (h : a ≤ b) : ceil32 a ≤ ceil32 b := by
  unfold ceil32 WORD_BYTES; split <;> split <;> omega

theorem wordCount_mono {a b : Nat} (h : a ≤ b) : wordCount a ≤ wordCount b :=
  Nat.div_le_div_right (ceil32_mono h)

theorem memoryGasCost_mono {a b : Nat} (h : a ≤ b) : memoryGasCost a ≤ memoryGasCost b := by
  unfold memoryGasCost GasCosts.MEMORY_PER_WORD
  have hw := wordCount_mono h
  have hlin : wordCount a * 3 ≤ wordCount b * 3 := Nat.mul_le_mul_right 3 hw
  have hsq : wordCount a ^ 2 ≤ wordCount b ^ 2 := by
    simpa [Nat.pow_two] using Nat.mul_le_mul hw hw
  have hdiv : wordCount a ^ 2 / 512 ≤ wordCount b ^ 2 / 512 := Nat.div_le_div_right hsq
  exact Nat.add_le_add hlin hdiv

/-- Exact telescoping law for `EthLib.Execution.Evm.extendMemory` over any range list. -/
theorem extendMemory_cost_and_aligned :
    ∀ (ranges : List (U256 × U256)) (cur : Nat),
      cur % 32 = 0 →
      (cur + (extendMemory cur ranges).expandBy) % 32 = 0 ∧
      (extendMemory cur ranges).cost =
        memoryGasCost (cur + (extendMemory cur ranges).expandBy) - memoryGasCost cur := by
  intro ranges
  induction ranges with
  | nil =>
    intro cur hmod
    simp [extendMemory, hmod]
  | cons hd tl ih =>
    rcases hd with ⟨start, sz⟩
    intro cur hmod
    by_cases hsz : sz = 0
    · simp only [extendMemory, hsz, ↓reduceIte]
      exact ih cur hmod
    · simp only [extendMemory, hsz, ↓reduceIte, ceil32_of_mod32 hmod]
      by_cases hle : ceil32 (start.toNat + sz.toNat) ≤ cur
      · simp only [hle, ↓reduceIte]
        exact ih cur hmod
      · simp only [hle, ↓reduceIte]
        have ha_mod : ceil32 (start.toNat + sz.toNat) % 32 = 0 := ceil32_mod32 _
        obtain ⟨hrest_mod, hrest_cost⟩ := ih (ceil32 (start.toNat + sz.toNat)) ha_mod
        have hsum : cur + (ceil32 (start.toNat + sz.toNat) - cur +
            (extendMemory (ceil32 (start.toNat + sz.toNat)) tl).expandBy) =
            ceil32 (start.toNat + sz.toNat) +
            (extendMemory (ceil32 (start.toNat + sz.toNat)) tl).expandBy := by omega
        have hm1 : memoryGasCost cur ≤ memoryGasCost (ceil32 (start.toNat + sz.toNat)) :=
          memoryGasCost_mono (by omega)
        have hm2 : memoryGasCost (ceil32 (start.toNat + sz.toNat)) ≤
            memoryGasCost (ceil32 (start.toNat + sz.toNat) +
              (extendMemory (ceil32 (start.toNat + sz.toNat)) tl).expandBy) :=
          memoryGasCost_mono (Nat.le_add_right _ _)
        refine ⟨by rw [hsum]; exact hrest_mod, ?_⟩
        rw [hsum, hrest_cost]
        omega

/-- `extendMemory` expands memory to cover every nonzero range in `ranges`. -/
theorem extendMemory_covers :
    ∀ (ranges : List (U256 × U256)) (cur : Nat),
      cur % 32 = 0 →
      ∀ r ∈ ranges, r.2 ≠ 0 →
        r.1.toNat + r.2.toNat ≤ cur + (extendMemory cur ranges).expandBy := by
  intro ranges
  induction ranges with
  | nil => intro _ _ _ hmem; cases hmem
  | cons hd tl ih =>
    rcases hd with ⟨start, sz⟩
    intro cur hmod r hmem hr2
    by_cases hsz : sz = 0
    · simp only [extendMemory, hsz, ↓reduceIte]
      rcases List.mem_cons.mp hmem with rfl | htl
      · exact absurd hsz hr2
      · exact ih cur hmod r htl hr2
    · simp only [extendMemory, hsz, ↓reduceIte, ceil32_of_mod32 hmod]
      have ha_ge : start.toNat + sz.toNat ≤ ceil32 (start.toNat + sz.toNat) := ceil32_ge _
      by_cases hle : ceil32 (start.toNat + sz.toNat) ≤ cur
      · simp only [hle, ↓reduceIte]
        rcases List.mem_cons.mp hmem with rfl | htl
        · dsimp only; omega
        · exact ih cur hmod r htl hr2
      · simp only [hle, ↓reduceIte]
        have ha_mod : ceil32 (start.toNat + sz.toNat) % 32 = 0 := ceil32_mod32 _
        have hsum : cur + (ceil32 (start.toNat + sz.toNat) - cur +
            (extendMemory (ceil32 (start.toNat + sz.toNat)) tl).expandBy) =
            ceil32 (start.toNat + sz.toNat) +
            (extendMemory (ceil32 (start.toNat + sz.toNat)) tl).expandBy := by omega
        rw [hsum]
        rcases List.mem_cons.mp hmem with rfl | htl
        · dsimp only; omega
        · exact ih (ceil32 (start.toNat + sz.toNat)) ha_mod r htl hr2

theorem memoryExtend_size (mem : ByteArray) (n : Nat) :
    (memoryExtend mem n).size = mem.size + n := by
  unfold memoryExtend
  rw [ByteArray.size_append]
  change mem.size + (Array.replicate n 0).size = mem.size + n
  simp

theorem memoryWrite_size (mem : ByteArray) (start : Nat) (val : ByteArray)
    (hfit : val.size ≠ 0 → start + val.size ≤ mem.size) :
    (memoryWrite mem start val).size = mem.size := by
  unfold memoryWrite
  by_cases hv : val.size = 0
  · simp [hv]
  · simp only [hv, ↓reduceIte]
    have hle := hfit hv
    simp only [ByteArray.size_append, ByteArray.size_extract]
    omega

theorem memoryReadBytes_size_le (mem : ByteArray) (start size : Nat) :
    (memoryReadBytes mem start size).size ≤ size := by
  unfold memoryReadBytes
  split
  · simp
  · simp only [ByteArray.size_extract]; omega

/-! ## Exact gas lower bound and OutOfGas equivalence for `MemNeedsGrowth` -/

/-- Any instruction satisfying `MemNeedsGrowth e cap` incurs at least
    `memoryGasCost (cap + 32) - memoryGasCost e.memory.size` in memory expansion gas. -/
theorem memNeedsGrowth_gas_lower_bound {e : Evm .fusaka Nat} {cap : Nat}
    (hmod : e.memory.size % 32 = 0) (hcap_mod : cap % 32 = 0)
    (hgrow : MemNeedsGrowth e cap) :
    ∃ ranges, inKernelMemRanges e = some ranges ∧
      memoryGasCost (cap + 32) - memoryGasCost e.memory.size ≤
        (extendMemory e.memory.size ranges).cost := by
  obtain ⟨ranges, hr, hlt⟩ := hgrow
  obtain ⟨hnew_mod, hcost⟩ := extendMemory_cost_and_aligned ranges e.memory.size hmod
  have hge32 : cap + 32 ≤ e.memory.size + (extendMemory e.memory.size ranges).expandBy := by omega
  have hmono := memoryGasCost_mono hge32
  refine ⟨ranges, hr, ?_⟩
  rw [hcost]
  omega

private theorem chargeGas_nat_lt {e : Evm .fusaka Nat} {amt : Nat} (hlt : e.gas < amt) :
    chargeGas e amt = .error .outOfGas := by
  simp [chargeGas, GasMeter.charge, hlt, bind, Except.bind]

private theorem chargeGasAndMemory_lt {e : Evm .fusaka Nat} {base : Nat}
    {ranges : List (U256 × U256)}
    (hlt : e.gas < (extendMemory e.memory.size ranges).cost) :
    chargeGasAndMemory e base ranges = .error .outOfGas := by
  unfold chargeGasAndMemory
  dsimp only
  rw [chargeGas_nat_lt (by omega)]
  rfl

private theorem popWord_cons {e : Evm .fusaka Nat} {x : U256} {rest : List U256}
    (hs : e.stack.val = x :: rest) :
    popWord e = .ok (x, { e with stack := ⟨rest, by have := e.stack.property; rw [hs] at this; simp at this; omega⟩ }) := by
  rcases e with ⟨pc, ⟨val, hlen⟩, mem, code, jd, gas, run, msg, out, rd, st, sub, err⟩
  dsimp only at hs; subst hs
  rfl

private theorem step_of_mem_instruction {e : Evm .fusaka Nat} {b : UInt8} {op : Op}
    {f : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (hpc : e.pc < e.code.size) (hbyte : byteAt e.code e.pc = b)
    (hof : Op.ofByte .fusaka b = some op) (hinstr : instruction .fusaka op = some f) :
    EthLib.Execution.Evm.step .fusaka e = .next <$> f e := by
  have hba : e.code[e.pc] = b := by
    have : byteAt e.code e.pc = e.code[e.pc] := by simp [byteAt, hpc]
    exact this.symm.trans hbyte
  unfold EthLib.Execution.Evm.step
  simp [hpc, hba, hof, hinstr]

/-- Whenever `e.gas + memoryGasCost e.memory.size < memoryGasCost (cap + 32)`,
    `MemNeedsGrowth e cap` provably implies `EthLib.Execution.Evm.step .fusaka e = .error .outOfGas`.
    This closes any possible vacuity of `statusMemCapExceeded` on all 9 memory opcodes. -/
theorem memNeedsGrowth_implies_ethlib_outOfGas {e : Evm .fusaka Nat} {cap : Nat}
    (hmod : e.memory.size % 32 = 0) (hcap_mod : cap % 32 = 0)
    (hbudget : e.gas + memoryGasCost e.memory.size < memoryGasCost (cap + 32))
    (hgrow : MemNeedsGrowth e cap) :
    EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
  obtain ⟨ranges, hr, hcost_ge⟩ := memNeedsGrowth_gas_lower_bound hmod hcap_mod hgrow
  have hgas_lt : e.gas < (extendMemory e.memory.size ranges).cost := by omega
  unfold inKernelMemRanges at hr
  by_cases hpc : e.pc < e.code.size
  · simp only [hpc, ↓reduceIte] at hr
    split at hr <;> try cases hr
    · -- 0x51 MLOAD
      rename_i start rest hcode_op hstk
      have hb : byteAt e.code e.pc = 0x51 := UInt8.toNat_inj.mp hcode_op
      rw [step_of_mem_instruction hpc hb (by decide) (by rfl : instruction .fusaka .mload = some mloadStep)]
      unfold mloadStep
      rw [popWord_cons hstk]; dsimp only [bind, Except.bind]
      rw [chargeGasAndMemory_lt (by simpa using hgas_lt)]; rfl
    · -- 0x52 MSTORE
      rename_i start val rest hcode_op hstk
      have hb : byteAt e.code e.pc = 0x52 := UInt8.toNat_inj.mp hcode_op
      rw [step_of_mem_instruction hpc hb (by decide) (by rfl : instruction .fusaka .mstore = some mstoreStep)]
      unfold mstoreStep
      rw [popWord_cons hstk]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [chargeGasAndMemory_lt (by simpa using hgas_lt)]; rfl
    · -- 0x53 MSTORE8
      rename_i start val rest hcode_op hstk
      have hb : byteAt e.code e.pc = 0x53 := UInt8.toNat_inj.mp hcode_op
      rw [step_of_mem_instruction hpc hb (by decide) (by rfl : instruction .fusaka .mstore8 = some mstore8Step)]
      unfold mstore8Step
      rw [popWord_cons hstk]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [chargeGasAndMemory_lt (by simpa using hgas_lt)]; rfl
    · -- 0x5e MCOPY
      rename_i dst src len rest hcode_op hstk
      have hb : byteAt e.code e.pc = 0x5e := UInt8.toNat_inj.mp hcode_op
      rw [step_of_mem_instruction hpc hb (by decide) (by rfl : instruction .fusaka .mcopy = some mcopyStep)]
      unfold mcopyStep
      rw [popWord_cons hstk]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [chargeGasAndMemory_lt (by simpa using hgas_lt)]; rfl
    · -- 0xf3 RETURN
      rename_i start sz rest hcode_op hstk
      have hb : byteAt e.code e.pc = 0xf3 := UInt8.toNat_inj.mp hcode_op
      rw [step_of_mem_instruction hpc hb (by decide) (by rfl : instruction .fusaka .«return» = some returnStep)]
      unfold returnStep haltWithOutput
      rw [popWord_cons hstk]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [chargeGasAndMemory_lt (by simpa using hgas_lt)]; rfl
    · -- 0xfd REVERT
      rename_i start sz rest hcode_op hstk
      have hb : byteAt e.code e.pc = 0xfd := UInt8.toNat_inj.mp hcode_op
      rw [step_of_mem_instruction hpc hb (by decide) (by rfl : instruction .fusaka .revert = some revertStep)]
      unfold revertStep haltWithOutput
      rw [popWord_cons hstk]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [chargeGasAndMemory_lt (by simpa using hgas_lt)]; rfl
    · -- 0x37 CALLDATACOPY
      rename_i dst srcOff sz rest hcode_op hstk
      have hb : byteAt e.code e.pc = 0x37 := UInt8.toNat_inj.mp hcode_op
      rw [step_of_mem_instruction hpc hb (by decide)
        (by rfl : instruction .fusaka .calldatacopy = some (fun evm => copyToMemory GasCosts.OPCODE_CALLDATACOPY_BASE evm.message.data evm))]
      dsimp only [copyToMemory]
      rw [popWord_cons hstk]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [chargeGasAndMemory_lt (by simpa using hgas_lt)]; rfl
    · -- 0x39 CODECOPY
      rename_i dst srcOff sz rest hcode_op hstk
      have hb : byteAt e.code e.pc = 0x39 := UInt8.toNat_inj.mp hcode_op
      rw [step_of_mem_instruction hpc hb (by decide)
        (by rfl : instruction .fusaka .codecopy = some (fun evm => copyToMemory GasCosts.OPCODE_CODECOPY_BASE evm.code evm))]
      dsimp only [copyToMemory]
      rw [popWord_cons hstk]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [chargeGasAndMemory_lt (by simpa using hgas_lt)]; rfl
    · -- 0x3e RETURNDATACOPY
      rename_i dst srcOff sz rest hcode_op hstk
      have hb : byteAt e.code e.pc = 0x3e := UInt8.toNat_inj.mp hcode_op
      rw [step_of_mem_instruction hpc hb (by decide)
        (by rfl : instruction .fusaka .returndatacopy = some returndatacopyStep)]
      unfold returndatacopyStep
      rw [popWord_cons hstk]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [popWord_cons rfl]; dsimp only [bind, Except.bind]
      rw [chargeGas_nat_lt (by dsimp only; omega)]; rfl
  · simp [hpc] at hr

/-- Mainnet corollary: at `maxAlignedMemCap = 0xFFFFE0` (16 MiB) and gas budget `≤ 538_443_775`,
    `MemNeedsGrowth e maxAlignedMemCap` is mathematically equivalent to `OutOfGas`. -/
theorem mainnet_memNeedsGrowth_is_outOfGas {e : Evm .fusaka Nat}
    (hmod : e.memory.size % 32 = 0)
    (hbudget : e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas)
    (hgrow : MemNeedsGrowth e maxAlignedMemCap) :
    EthLib.Execution.Evm.step .fusaka e = .error .outOfGas :=
  memNeedsGrowth_implies_ethlib_outOfGas hmod maxAlignedMemCap_aligned
    (by rw [memoryGasCost_past_maxAlignedMemCap]; unfold mainnetMaxGas at hbudget; omega) hgrow

/-! ## Host-field locality for all 117 in-kernel opcodes -/

/-- The 3 host-owned frame fields unchanged by every non-host EVM opcode. -/
structure HostFieldsEq (e₁ e₂ : Evm .fusaka Nat) : Prop where
  messageEq : e₁.message = e₂.message
  stateEq : e₁.state = e₂.state
  substateEq : e₁.substate = e₂.substate

theorem HostFieldsEq.refl (e : Evm .fusaka Nat) : HostFieldsEq e e := ⟨rfl, rfl, rfl⟩

theorem HostFieldsEq.trans {a b c : Evm .fusaka Nat}
    (h1 : HostFieldsEq a b) (h2 : HostFieldsEq b c) : HostFieldsEq a c :=
  ⟨h1.messageEq.trans h2.messageEq, h1.stateEq.trans h2.stateEq, h1.substateEq.trans h2.substateEq⟩

theorem HostFieldsEq.of_proj {e₁ e₂ e₃ : Evm .fusaka Nat}
    (h : HostFieldsEq e₁ e₂)
    (hm : e₃.message = e₂.message := by rfl)
    (hs : e₃.state = e₂.state := by rfl)
    (hsub : e₃.substate = e₂.substate := by rfl) : HostFieldsEq e₁ e₃ :=
  ⟨h.messageEq.trans hm.symm, h.stateEq.trans hs.symm, h.substateEq.trans hsub.symm⟩

private theorem popWord_hostFields {e e' : Evm .fusaka Nat} {x : U256}
    (h : popWord e = .ok (x, e')) : HostFieldsEq e e' := by
  obtain ⟨⟨_, _⟩, -, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h; exact ⟨rfl, rfl, rfl⟩

private theorem pushWord_hostFields {e e' : Evm .fusaka Nat} {x : U256}
    (h : pushWord e x = .ok e') : HostFieldsEq e e' := by
  obtain ⟨_, -, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h; exact ⟨rfl, rfl, rfl⟩

private theorem chargeGas_hostFields {e e' : Evm .fusaka Nat} {amt : Nat}
    (h : chargeGas e amt = .ok e') : HostFieldsEq e e' := by
  obtain ⟨_, -, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h; exact ⟨rfl, rfl, rfl⟩

private theorem chargeGasAndMemory_hostFields {e e' : Evm .fusaka Nat} {c : Nat}
    {rs : List (U256 × U256)} (h : chargeGasAndMemory e c rs = .ok e') : HostFieldsEq e e' := by
  obtain ⟨_, hc, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
  exact (chargeGas_hostFields hc).of_proj

private theorem nonHost_is_inKernel (b : UInt8) (op : Op)
    (hnh : isHostByte b = false) (hof : Op.ofByte .fusaka b = some op) :
    op ≠ .keccak256 ∧
    environmentStep (Meter := Nat) .fusaka op = none ∧
    accountStep (Meter := Nat) .fusaka op = none ∧
    storageStep (Meter := Nat) (fork := .fusaka) op = none ∧
    transientStorageStep (Meter := Nat) .fusaka op = none ∧
    logOpStep (Meter := Nat) (fork := .fusaka) op = none ∧
    selfdestructOpStep (Meter := Nat) .fusaka op = none ∧
    messageInstruction (Meter := Nat) .fusaka op = none := by
  have hdec : (List.finRange 256).all (fun i =>
      isHostByte (UInt8.ofNat i.val) ||
      match Op.ofByte .fusaka (UInt8.ofNat i.val) with
      | none => true
      | some op =>
        (op != .keccak256) &&
        (environmentStep (Meter := Nat) .fusaka op).isNone &&
        (accountStep (Meter := Nat) .fusaka op).isNone &&
        (storageStep (Meter := Nat) (fork := .fusaka) op).isNone &&
        (transientStorageStep (Meter := Nat) .fusaka op).isNone &&
        (logOpStep (Meter := Nat) (fork := .fusaka) op).isNone &&
        (selfdestructOpStep (Meter := Nat) .fusaka op).isNone &&
        (messageInstruction (Meter := Nat) .fusaka op).isNone) = true := by
    decide +kernel
  have h1 := List.all_eq_true.mp hdec ⟨b.toNat, b.toNat_lt⟩ (List.mem_finRange _)
  simp only [UInt8.ofNat_toNat, hnh, Bool.false_or, hof, Bool.and_eq_true, bne_iff_ne,
    Option.isNone_iff_eq_none] at h1
  exact ⟨h1.1.1.1.1.1.1.1, h1.1.1.1.1.1.1.2, h1.1.1.1.1.1.2, h1.1.1.1.1.2,
    h1.1.1.1.2, h1.1.1.2, h1.1.2, h1.2⟩

private theorem unaryOp_hostFields {c : Nat} {op : U256 → U256} {e e' : Evm .fusaka Nat}
    (h : unaryOp c op e = .ok e') : HostFieldsEq e e' := by
  obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
  exact (((popWord_hostFields h1).trans (chargeGas_hostFields h2)).trans (pushWord_hostFields h3)).of_proj

private theorem binaryOp_hostFields {c : Nat} {op : U256 → U256 → U256} {e e' : Evm .fusaka Nat}
    (h : binaryOp c op e = .ok e') : HostFieldsEq e e' := by
  obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
  exact ((((popWord_hostFields h1).trans (popWord_hostFields h2)).trans
    (chargeGas_hostFields h3)).trans (pushWord_hostFields h4)).of_proj

private theorem ternaryOp_hostFields {c : Nat} {op : U256 → U256 → U256 → U256} {e e' : Evm .fusaka Nat}
    (h : ternaryOp c op e = .ok e') : HostFieldsEq e e' := by
  obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e5, h5, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
  exact (((((popWord_hostFields h1).trans (popWord_hostFields h2)).trans
    (popWord_hostFields h3)).trans (chargeGas_hostFields h4)).trans (pushWord_hostFields h5)).of_proj

/-- Every non-host `EthLib.Execution.Evm.step .fusaka` transition leaves `message`,
    `state`, and `substate` identically unchanged. -/
theorem inKernel_step_preserves_hostFields {e e' : Evm .fusaka Nat}
    (hnh : e.pc < e.code.size → isHostByte (byteAt e.code e.pc) = false)
    (hstep : EthLib.Execution.Evm.step .fusaka e = .ok (.next e')) :
    HostFieldsEq e e' := by
  unfold EthLib.Execution.Evm.step at hstep
  by_cases hpc : e.pc < e.code.size
  · simp only [hpc, ↓reduceDIte] at hstep
    cases hob : Op.ofByte .fusaka e.code[e.pc] with
    | none => simp [hob, throw, throwThe, MonadExceptOf.throw] at hstep
    | some op =>
      have hba : byteAt e.code e.pc = e.code[e.pc] := by simp [byteAt, hpc]
      have hnh' := hnh hpc
      rw [hba] at hnh'
      obtain ⟨hnk, henv, hacc, hsto, hts, hlog, hsd, hmsg⟩ := nonHost_is_inKernel _ op hnh' hob
      simp only [hob, instruction, henv, hacc, hsto, hts, hlog, hsd, hmsg,
        HOrElse.hOrElse, OrElse.orElse, Option.orElse] at hstep
      have hrun_in :
          ∀ {f : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)},
            (stackOnlyStep .fusaka op = some f ∨ controlFlowStep op = some f ∨
             memoryDataStep op = some f ∨ returnOpStep .fusaka op = some f) →
            f e = .ok e' → HostFieldsEq e e' := by
        intro f hf hfe
        rcases hf with hf | hf | hf | hf
        · -- stackOnlyStep (excluding keccak256)
          cases op <;> simp only [stackOnlyStep,
            show ¬(Fork.glamsterdam ≤ Fork.fusaka) by decide,
            ↓reduceIte, Option.some.injEq, reduceCtorEq] at hf
          all_goals try (subst hf; first
            | exact unaryOp_hostFields hfe
            | exact binaryOp_hostFields hfe
            | exact ternaryOp_hostFields hfe)
          · -- exp
            subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((((popWord_hostFields h1).trans (popWord_hostFields h2)).trans
              (chargeGas_hostFields h3)).trans (pushWord_hostFields h4)).of_proj
          · -- keccak256
            exact absurd rfl hnk
          · -- pop
            subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((popWord_hostFields h1).trans (chargeGas_hostFields h2)).of_proj
          · -- push
            subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((chargeGas_hostFields h1).trans (pushWord_hostFields h2)).of_proj
          · -- dup
            subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            split at h
            · cases h
            · obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
              exact ((chargeGas_hostFields h1).trans (pushWord_hostFields h2)).of_proj
          · -- swap
            subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            split at h
            · split at h
              · cases h
              · cases h; exact (chargeGas_hostFields h1).of_proj
            · cases h
        · -- controlFlowStep
          cases op <;> simp only [controlFlowStep, Option.some.injEq, reduceCtorEq] at hf
          · subst hf; cases hfe; exact ⟨rfl, rfl, rfl⟩
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            split at h
            · cases h; exact ((popWord_hostFields h1).trans (chargeGas_hostFields h2)).of_proj
            · cases h
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
            split at h
            · cases h; exact (((popWord_hostFields h1).trans (popWord_hostFields h2)).trans (chargeGas_hostFields h3)).of_proj
            · split at h
              · cases h; exact (((popWord_hostFields h1).trans (popWord_hostFields h2)).trans (chargeGas_hostFields h3)).of_proj
              · cases h
          · subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((chargeGas_hostFields h1).trans (pushWord_hostFields h2)).of_proj
          · subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((chargeGas_hostFields h1).trans (pushWord_hostFields h2)).of_proj
          · subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe; cases h
            exact (chargeGas_hostFields h1).of_proj
        · -- memoryDataStep
          cases op <;> simp only [memoryDataStep, Option.some.injEq, reduceCtorEq] at hf
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact (((popWord_hostFields h1).trans (chargeGas_hostFields h2)).trans (pushWord_hostFields h3)).of_proj
          · subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((chargeGas_hostFields h1).trans (pushWord_hostFields h2)).of_proj
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((((popWord_hostFields h1).trans (popWord_hostFields h2)).trans
              (popWord_hostFields h3)).trans (chargeGasAndMemory_hostFields h4)).of_proj
          · subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((chargeGas_hostFields h1).trans (pushWord_hostFields h2)).of_proj
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((((popWord_hostFields h1).trans (popWord_hostFields h2)).trans
              (popWord_hostFields h3)).trans (chargeGasAndMemory_hostFields h4)).of_proj
          · subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((chargeGas_hostFields h1).trans (pushWord_hostFields h2)).of_proj
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
            split at h
            · cases h
            · cases h
              exact ((((popWord_hostFields h1).trans (popWord_hostFields h2)).trans
                (popWord_hostFields h3)).trans (chargeGas_hostFields h4)).of_proj
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact (((popWord_hostFields h1).trans (chargeGasAndMemory_hostFields h2)).trans (pushWord_hostFields h3)).of_proj
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact (((popWord_hostFields h1).trans (popWord_hostFields h2)).trans (chargeGasAndMemory_hostFields h3)).of_proj
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact (((popWord_hostFields h1).trans (popWord_hostFields h2)).trans (chargeGasAndMemory_hostFields h3)).of_proj
          · subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((chargeGas_hostFields h1).trans (pushWord_hostFields h2)).of_proj
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact ((((popWord_hostFields h1).trans (popWord_hostFields h2)).trans
              (popWord_hostFields h3)).trans (chargeGasAndMemory_hostFields h4)).of_proj
        · -- returnOpStep
          cases op <;> simp only [returnOpStep, Option.some.injEq, reduceCtorEq] at hf
          · subst hf
            obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact (((popWord_hostFields h1).trans (popWord_hostFields h2)).trans (chargeGasAndMemory_hostFields h3)).of_proj
          · simp only [show Fork.byzantium ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at hf
            subst hf
            obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp hfe; cases h
            obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h1
            obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
            obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            exact (((popWord_hostFields h2).trans (popWord_hostFields h3)).trans (chargeGasAndMemory_hostFields h4)).of_proj
      cases hs : stackOnlyStep (Meter := Nat) .fusaka op with
      | some f =>
        rw [hs] at hstep; dsimp only at hstep
        cases hr : f e with
        | error _ => simp [hr, Functor.map, Except.map] at hstep
        | ok res => simp [hr, Functor.map, Except.map] at hstep; subst hstep; exact hrun_in (.inl hs) hr
      | none =>
        rw [hs] at hstep; dsimp only at hstep
        cases hc : controlFlowStep (Meter := Nat) op with
        | some f =>
          rw [hc] at hstep; dsimp only at hstep
          cases hr : f e with
          | error _ => simp [hr, Functor.map, Except.map] at hstep
          | ok res => simp [hr, Functor.map, Except.map] at hstep; subst hstep; exact hrun_in (.inr (.inl hc)) hr
        | none =>
          rw [hc] at hstep; dsimp only at hstep
          cases hm : memoryDataStep (Meter := Nat) op with
          | some f =>
            rw [hm] at hstep; dsimp only at hstep
            cases hr : f e with
            | error _ => simp [hr, Functor.map, Except.map] at hstep
            | ok res => simp [hr, Functor.map, Except.map] at hstep; subst hstep; exact hrun_in (.inr (.inr (.inl hm))) hr
          | none =>
            rw [hm] at hstep; dsimp only at hstep
            cases hret : returnOpStep (Meter := Nat) .fusaka op with
            | some f =>
              rw [hret] at hstep; dsimp only at hstep
              cases hr : f e with
              | error _ => simp [hr, Functor.map, Except.map] at hstep
              | ok res => simp [hr, Functor.map, Except.map] at hstep; subst hstep; exact hrun_in (.inr (.inr (.inr hret))) hr
            | none =>
              rw [hret] at hstep; simp [throw, throwThe, MonadExceptOf.throw] at hstep
  · simp only [hpc, ↓reduceDIte, stopStep, Functor.map, Except.map, Except.ok.injEq,
      StepResult.next.injEq] at hstep
    subst hstep
    exact ⟨rfl, rfl, rfl⟩

/-! ## Universal gas + memory-cost budget conservation across all 154 Fusaka opcodes -/

/-- Budget invariant: `e.memory.size` is 32-byte aligned and `e.gas + memoryGasCost e.memory.size`
    never increases across any instruction or child call. -/
structure BudgetLe (e₁ e₂ : Evm .fusaka Nat) : Prop where
  memAligned : e₂.memory.size % 32 = 0
  budgetLe : e₂.gas + memoryGasCost e₂.memory.size ≤ e₁.gas + memoryGasCost e₁.memory.size

theorem BudgetLe.refl {e : Evm .fusaka Nat} (hmod : e.memory.size % 32 = 0) :
    BudgetLe e e := ⟨hmod, Nat.le_refl _⟩

theorem BudgetLe.trans {a b c : Evm .fusaka Nat}
    (h1 : BudgetLe a b) (h2 : BudgetLe b c) : BudgetLe a c :=
  ⟨h2.1, Nat.le_trans h2.2 h1.2⟩

theorem BudgetLe.of_proj {e₁ e₂ e₃ : Evm .fusaka Nat}
    (h : BudgetLe e₁ e₂)
    (hmem : e₃.memory.size = e₂.memory.size := by rfl)
    (hgas : e₃.gas = e₂.gas := by rfl) : BudgetLe e₁ e₃ :=
  ⟨by rw [hmem]; exact h.memAligned, by rw [hmem, hgas]; exact h.budgetLe⟩

theorem BudgetLe.with_mem {e₁ e₂ e₃ : Evm .fusaka Nat}
    (h : BudgetLe e₁ e₂) (hmem : e₃.memory.size = e₂.memory.size)
    (hgas : e₃.gas = e₂.gas := by rfl) : BudgetLe e₁ e₃ :=
  ⟨by rw [hmem]; exact h.memAligned, by rw [hmem, hgas]; exact h.budgetLe⟩

private theorem accessAddress_mem_gas (e : Evm .fusaka Nat) (addr : EthLib.Base.Address) :
    (accessAddress e addr).2.memory.size = e.memory.size ∧
    (accessAddress e addr).2.gas = e.gas := by
  unfold accessAddress; split <;> exact ⟨rfl, rfl⟩

private theorem budgetLe_of_sameMem_gasLe {e e' : Evm .fusaka Nat}
    (hmod : e.memory.size % 32 = 0) (hmem : e'.memory.size = e.memory.size)
    (hgas : e'.gas ≤ e.gas) : BudgetLe e e' :=
  ⟨by rw [hmem]; exact hmod, by rw [hmem]; omega⟩

private theorem popWord_budget {e e' : Evm .fusaka Nat} {x : U256}
    (hmod : e.memory.size % 32 = 0) (h : popWord e = .ok (x, e')) : BudgetLe e e' := by
  obtain ⟨⟨_, _⟩, -, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h; exact ⟨hmod, Nat.le_refl _⟩

private theorem pushWord_budget {e e' : Evm .fusaka Nat} {x : U256}
    (hmod : e.memory.size % 32 = 0) (h : pushWord e x = .ok e') : BudgetLe e e' := by
  obtain ⟨_, -, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h; exact ⟨hmod, Nat.le_refl _⟩

private theorem chargeGas_budget {e e' : Evm .fusaka Nat} {amt : Nat}
    (hmod : e.memory.size % 32 = 0) (h : chargeGas e amt = .ok e') : BudgetLe e e' := by
  have hp := chargeGas_pays h
  obtain ⟨_, -, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
  exact budgetLe_of_sameMem_gasLe hmod rfl (by have := hp.gasHeld; dsimp only at this ⊢; simp [GasMeter.gasHeld] at this; omega)

private theorem accessAddress_budget {e : Evm .fusaka Nat} {addr : EthLib.Base.Address}
    (hmod : e.memory.size % 32 = 0) : BudgetLe e (accessAddress e addr).2 := by
  unfold accessAddress; split <;> exact ⟨hmod, Nat.le_refl _⟩

private theorem accessStorageKey_budget {e : Evm .fusaka Nat} {addr : EthLib.Base.Address}
    {key : EthLib.Base.Bytes32} (hmod : e.memory.size % 32 = 0) :
    BudgetLe e (accessStorageKey e addr key).2 := by
  unfold accessStorageKey; split <;> exact ⟨hmod, Nat.le_refl _⟩

private theorem recordAccountRead_budget {e : Evm .fusaka Nat} {addr : EthLib.Base.Address}
    (hmod : e.memory.size % 32 = 0) : BudgetLe e (recordAccountRead e addr) :=
  ⟨hmod, Nat.le_refl _⟩

private theorem unaryOp_budget {c : Nat} {op : U256 → U256} {e e' : Evm .fusaka Nat}
    (hmod : e.memory.size % 32 = 0) (h : unaryOp c op e = .ok e') : BudgetLe e e' := by
  obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
  have b1 := popWord_budget hmod h1
  have b2 := b1.trans (chargeGas_budget b1.1 h2)
  exact (b2.trans (pushWord_budget b2.1 h3)).of_proj

private theorem binaryOp_budget {c : Nat} {op : U256 → U256 → U256} {e e' : Evm .fusaka Nat}
    (hmod : e.memory.size % 32 = 0) (h : binaryOp c op e = .ok e') : BudgetLe e e' := by
  obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
  have b1 := popWord_budget hmod h1
  have b2 := b1.trans (popWord_budget b1.1 h2)
  have b3 := b2.trans (chargeGas_budget b2.1 h3)
  exact (b3.trans (pushWord_budget b3.1 h4)).of_proj

private theorem ternaryOp_budget {c : Nat} {op : U256 → U256 → U256 → U256} {e e' : Evm .fusaka Nat}
    (hmod : e.memory.size % 32 = 0) (h : ternaryOp c op e = .ok e') : BudgetLe e e' := by
  obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e5, h5, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
  have b1 := popWord_budget hmod h1
  have b2 := b1.trans (popWord_budget b1.1 h2)
  have b3 := b2.trans (popWord_budget b2.1 h3)
  have b4 := b3.trans (chargeGas_budget b3.1 h4)
  exact (b4.trans (pushWord_budget b4.1 h5)).of_proj

private theorem chargeGasAndMemory_budget {e e' : Evm .fusaka Nat} {c : Nat}
    {rs : List (U256 × U256)} (hmod : e.memory.size % 32 = 0)
    (h : chargeGasAndMemory e c rs = .ok e') :
    BudgetLe e e' ∧
    e'.memory.size = e.memory.size + (extendMemory e.memory.size rs).expandBy := by
  unfold chargeGasAndMemory at h
  obtain ⟨e1, hc, hret⟩ := EthLib.Base.bind_ok_iff.mp h
  cases hret
  obtain ⟨g, hcg, he1⟩ := EthLib.Base.bind_ok_iff.mp hc
  cases he1
  simp only [GasMeter.charge] at hcg
  split at hcg
  · cases hcg
  · cases hcg
    obtain ⟨hnew_mod, hcost⟩ := extendMemory_cost_and_aligned rs e.memory.size hmod
    have hsz : (memoryExtend e.memory (extendMemory e.memory.size rs).expandBy).size =
        e.memory.size + (extendMemory e.memory.size rs).expandBy := memoryExtend_size _ _
    have hmle : memoryGasCost e.memory.size ≤
        memoryGasCost (e.memory.size + (extendMemory e.memory.size rs).expandBy) :=
      memoryGasCost_mono (Nat.le_add_right _ _)
    refine ⟨⟨by rw [hsz]; exact hnew_mod, ?_⟩, hsz⟩
    rw [hsz]; dsimp only; omega

private theorem chargeGas_and_extend_budget {e e1 : Evm .fusaka Nat} {c : Nat}
    {rs : List (U256 × U256)} (hmod : e.memory.size % 32 = 0)
    (hc : chargeGas e (c + (extendMemory e.memory.size rs).cost) = .ok e1) :
    BudgetLe e { e1 with memory := memoryExtend e1.memory (extendMemory e.memory.size rs).expandBy } ∧
    (memoryExtend e1.memory (extendMemory e.memory.size rs).expandBy).size =
      e.memory.size + (extendMemory e.memory.size rs).expandBy := by
  obtain ⟨g, hcg, he1⟩ := EthLib.Base.bind_ok_iff.mp hc
  cases he1
  simp only [GasMeter.charge] at hcg
  split at hcg
  · cases hcg
  · cases hcg
    obtain ⟨hnew_mod, hcost⟩ := extendMemory_cost_and_aligned rs e.memory.size hmod
    have hsz : (memoryExtend e.memory (extendMemory e.memory.size rs).expandBy).size =
        e.memory.size + (extendMemory e.memory.size rs).expandBy := memoryExtend_size _ _
    have hmle : memoryGasCost e.memory.size ≤
        memoryGasCost (e.memory.size + (extendMemory e.memory.size rs).expandBy) :=
      memoryGasCost_mono (Nat.le_add_right _ _)
    refine ⟨⟨by rw [hsz]; exact hnew_mod, ?_⟩, hsz⟩
    rw [hsz]; dsimp only; omega

private theorem instruction_budget {op : Op}
    {f : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)} {e e' : Evm .fusaka Nat}
    (hmod : e.memory.size % 32 = 0) (hf : instruction .fusaka op = some f) (h : f e = .ok e') :
    BudgetLe e e' := by
  unfold instruction at hf
  rcases orElse_eq_some hf with hf | hf
  · -- stackOnlyStep (including keccak256)
    cases op <;> simp only [stackOnlyStep,
      show ¬(Fork.glamsterdam ≤ Fork.fusaka) by decide,
      ↓reduceIte, Option.some.injEq, reduceCtorEq] at hf
    all_goals try (subst hf; first
      | exact unaryOp_budget hmod h
      | exact binaryOp_budget hmod h
      | exact ternaryOp_budget hmod h)
    · -- exp
      subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      have b3 := b2.trans (chargeGas_budget b2.1 h3)
      exact (b3.trans (pushWord_budget b3.1 h4)).of_proj
    · -- keccak256
      subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      have b3 := b2.trans (chargeGasAndMemory_budget b2.1 h3).1
      exact (b3.trans (pushWord_budget b3.1 h4)).of_proj
    · -- pop
      subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      exact (b1.trans (chargeGas_budget b1.1 h2)).of_proj
    · -- push
      subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := chargeGas_budget hmod h1
      exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
    · -- dup
      subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      split at h
      · cases h
      · obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
        have b1 := chargeGas_budget hmod h1
        exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
    · -- swap
      subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      split at h
      · split at h
        · cases h
        · cases h; exact (chargeGas_budget hmod h1).of_proj
      · cases h
  rcases orElse_eq_some hf with hf | hf
  · -- controlFlowStep
    cases op <;> simp only [controlFlowStep, Option.some.injEq, reduceCtorEq] at hf
    · subst hf; cases h; exact ⟨hmod, Nat.le_refl _⟩
    · subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      split at h
      · cases h; have b1 := popWord_budget hmod h1; exact (b1.trans (chargeGas_budget b1.1 h2)).of_proj
      · cases h
    · subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      split at h
      · cases h; exact (b2.trans (chargeGas_budget b2.1 h3)).of_proj
      · split at h
        · cases h; exact (b2.trans (chargeGas_budget b2.1 h3)).of_proj
        · cases h
    · subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := chargeGas_budget hmod h1; exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
    · subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := chargeGas_budget hmod h1; exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
    · subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      exact (chargeGas_budget hmod h1).of_proj
  rcases orElse_eq_some hf with hf | hf
  · -- memoryDataStep
    cases op <;> simp only [memoryDataStep, Option.some.injEq, reduceCtorEq] at hf
    · subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (chargeGas_budget b1.1 h2)
      exact (b2.trans (pushWord_budget b2.1 h3)).of_proj
    · subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := chargeGas_budget hmod h1; exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
    · -- calldatacopy
      subst hf
      obtain ⟨⟨start, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨srcOff, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨sz, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      have b3 := b2.trans (popWord_budget b2.1 h3)
      obtain ⟨b4, hsz4⟩ := chargeGasAndMemory_budget b3.1 h4
      have hfit : (ByteArray.mk (bufferRead e.message.data srcOff.toNat sz.toNat).toArray).size ≠ 0 →
          start.toNat + (ByteArray.mk (bufferRead e.message.data srcOff.toNat sz.toNat).toArray).size ≤ e4.memory.size := by
        intro hne
        have hlen : (ByteArray.mk (bufferRead e.message.data srcOff.toNat sz.toNat).toArray).size = sz.toNat := by
          simp [ByteArray.size, bufferRead]
        rw [hlen, hsz4]
        have hsz_ne : sz ≠ 0 := by
          intro h0
          have h0n : sz.toNat = 0 := by simp [h0]
          exact hne (hlen.trans h0n)
        exact extendMemory_covers [(start, sz)] e3.memory.size b3.1 (start, sz) (List.mem_cons_self ..) hsz_ne
      exact (b3.trans b4).with_mem (memoryWrite_size _ _ _ hfit)
    · subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := chargeGas_budget hmod h1; exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
    · -- codecopy
      subst hf
      obtain ⟨⟨start, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨srcOff, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨sz, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      have b3 := b2.trans (popWord_budget b2.1 h3)
      obtain ⟨b4, hsz4⟩ := chargeGasAndMemory_budget b3.1 h4
      have hfit : (ByteArray.mk (bufferRead e.code srcOff.toNat sz.toNat).toArray).size ≠ 0 →
          start.toNat + (ByteArray.mk (bufferRead e.code srcOff.toNat sz.toNat).toArray).size ≤ e4.memory.size := by
        intro hne
        have hlen : (ByteArray.mk (bufferRead e.code srcOff.toNat sz.toNat).toArray).size = sz.toNat := by
          simp [ByteArray.size, bufferRead]
        rw [hlen, hsz4]
        have hsz_ne : sz ≠ 0 := by
          intro h0
          have h0n : sz.toNat = 0 := by simp [h0]
          exact hne (hlen.trans h0n)
        exact extendMemory_covers [(start, sz)] e3.memory.size b3.1 (start, sz) (List.mem_cons_self ..) hsz_ne
      exact (b3.trans b4).with_mem (memoryWrite_size _ _ _ hfit)
    · subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := chargeGas_budget hmod h1; exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
    · -- returndatacopy
      subst hf
      obtain ⟨⟨start, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨off, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨sz, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
      split at h
      · cases h
      · cases h
        have b1 := popWord_budget hmod h1
        have b2 := b1.trans (popWord_budget b1.1 h2)
        have b3 := b2.trans (popWord_budget b2.1 h3)
        obtain ⟨b4, hsz4⟩ := chargeGas_and_extend_budget b3.1 h4
        have hfit : (memoryReadBytes e4.returnData off.toNat sz.toNat).size ≠ 0 →
            start.toNat + (memoryReadBytes e4.returnData off.toNat sz.toNat).size ≤
              (memoryExtend e4.memory (extendMemory e3.memory.size [(start, sz)]).expandBy).size := by
          intro hne
          have hle_sz := memoryReadBytes_size_le e4.returnData off.toNat sz.toNat
          have hsz_ne : sz ≠ 0 := by
            intro h0
            have h0n : sz.toNat = 0 := by simp [h0]
            have : (memoryReadBytes e4.returnData off.toNat sz.toNat).size ≤ 0 := by omega
            exact hne (by omega)
          have hcov := extendMemory_covers [(start, sz)] e3.memory.size b3.1 (start, sz) (List.mem_cons_self ..) hsz_ne
          dsimp only at hcov
          rw [hsz4]; omega
        exact (b3.trans b4).with_mem (memoryWrite_size _ _ _ hfit)
    · -- mload
      subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (chargeGasAndMemory_budget b1.1 h2).1
      exact (b2.trans (pushWord_budget b2.1 h3)).of_proj
    · -- mstore
      subst hf
      obtain ⟨⟨start, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨val, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      obtain ⟨b3, hsz3⟩ := chargeGasAndMemory_budget b2.1 h3
      have hfit : (wordBytes val).size ≠ 0 → start.toNat + (wordBytes val).size ≤ e3.memory.size := by
        intro _
        have hwb : (wordBytes val).size = 32 := by simp [wordBytes, ByteArray.size]
        rw [hwb, hsz3]
        have hcov := extendMemory_covers [(start, 32)] e2.memory.size b2.1 (start, 32)
          (List.mem_cons_self ..) (show (32 : U256) ≠ 0 by decide)
        simpa using hcov
      exact (b2.trans b3).with_mem (memoryWrite_size _ _ _ hfit)
    · -- mstore8
      subst hf
      obtain ⟨⟨start, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨val, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      obtain ⟨b3, hsz3⟩ := chargeGasAndMemory_budget b2.1 h3
      have hfit : (ByteArray.mk #[UInt8.ofNat val.toNat]).size ≠ 0 →
          start.toNat + (ByteArray.mk #[UInt8.ofNat val.toNat]).size ≤ e3.memory.size := by
        intro _
        have hwb : (ByteArray.mk #[UInt8.ofNat val.toNat]).size = 1 := rfl
        rw [hwb, hsz3]
        have hcov := extendMemory_covers [(start, 1)] e2.memory.size b2.1 (start, 1)
          (List.mem_cons_self ..) (show (1 : U256) ≠ 0 by decide)
        simpa using hcov
      exact (b2.trans b3).with_mem (memoryWrite_size _ _ _ hfit)
    · subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := chargeGas_budget hmod h1; exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
    · -- mcopy
      subst hf
      obtain ⟨⟨dst, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨src, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨len, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      have b3 := b2.trans (popWord_budget b2.1 h3)
      obtain ⟨b4, hsz4⟩ := chargeGasAndMemory_budget b3.1 h4
      have hfit : (memoryReadBytes e4.memory src.toNat len.toNat).size ≠ 0 →
          dst.toNat + (memoryReadBytes e4.memory src.toNat len.toNat).size ≤ e4.memory.size := by
        intro hne
        have hle_sz := memoryReadBytes_size_le e4.memory src.toNat len.toNat
        have hlen_ne : len ≠ 0 := by
          intro h0
          have h0n : len.toNat = 0 := by simp [h0]
          have : (memoryReadBytes e4.memory src.toNat len.toNat).size ≤ 0 := by omega
          exact hne (by omega)
        have hcov := extendMemory_covers [(src, len), (dst, len)] e3.memory.size b3.1 (dst, len)
          (List.mem_cons_of_mem _ (List.mem_cons_self ..)) hlen_ne
        dsimp only at hcov
        rw [hsz4]; omega
      exact (b3.trans b4).with_mem (memoryWrite_size _ _ _ hfit)
  rcases orElse_eq_some hf with hf | hf
  · -- returnOpStep
    cases op <;> simp only [returnOpStep, Option.some.injEq, reduceCtorEq] at hf
    · subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      exact (b2.trans (chargeGasAndMemory_budget b2.1 h3).1).of_proj
    · simp only [show Fork.byzantium ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at hf
      subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h1
      obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h2
      have b2 := b1.trans (popWord_budget b1.1 h3)
      exact (b2.trans (chargeGasAndMemory_budget b2.1 h4).1).of_proj
  rcases orElse_eq_some hf with hf | hf
  · -- environmentStep
    have hread : ∀ {c : Nat} {val : Evm .fusaka Nat → U256},
        readFrame c val e = .ok e' → BudgetLe e e' := fun hr => by
      obtain ⟨e1, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e2, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr; cases hr
      have b1 := chargeGas_budget hmod h1; exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
    cases op <;> simp only [environmentStep, Option.some.injEq, reduceCtorEq] at hf
    all_goals first
      | (subst hf; exact hread h)
      | (subst hf
         obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
         obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
         obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
         have b1 := popWord_budget hmod h1
         have b2 := b1.trans (chargeGas_budget b1.1 h2)
         exact (b2.trans (pushWord_budget b2.1 h3)).of_proj)
      | (split at hf
         · simp only [Option.some.injEq] at hf; subst hf
           first
             | exact hread h
             | (obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
                obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
                obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
                have b1 := popWord_budget hmod h1
                have b2 := b1.trans (chargeGas_budget b1.1 h2)
                exact (b2.trans (pushWord_budget b2.1 h3)).of_proj)
         · first
             | (cases hf; done)
             | (simp only [Option.some.injEq] at hf; subst hf; exact hread h))
  rcases orElse_eq_some hf with hf | hf
  · -- accountStep
    cases op <;> simp only [accountStep, Option.some.injEq, reduceCtorEq] at hf
    · -- balance
      subst hf
      obtain ⟨⟨addrWord, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (accessAddress_budget (addr := toAddressMasked addrWord) b1.1)
      have b3 := b2.trans (chargeGas_budget b2.1 h2)
      exact (b3.of_proj.trans (pushWord_budget (by exact b3.1) h3)).of_proj
    · -- extcodesize
      subst hf
      obtain ⟨⟨addrWord, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨_, -, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (accessAddress_budget (addr := toAddressMasked addrWord) b1.1)
      have b3 := b2.trans (chargeGas_budget b2.1 h2)
      exact (b3.of_proj.trans (pushWord_budget (by exact b3.1) h3)).of_proj
    · -- extcodecopy
      subst hf
      obtain ⟨⟨addrWord, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨start, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨srcOff, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨sz, e4⟩, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e5, h5, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨code, -, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      have b3 := b2.trans (popWord_budget b2.1 h3)
      have b4 := b3.trans (popWord_budget b3.1 h4)
      have b4' := b4.trans (accessAddress_budget (addr := toAddressMasked addrWord) b4.1)
      obtain ⟨b5, hsz5⟩ := chargeGasAndMemory_budget b4'.1 h5
      have hfit : (ByteArray.mk (bufferRead code srcOff.toNat sz.toNat).toArray).size ≠ 0 →
          start.toNat + (ByteArray.mk (bufferRead code srcOff.toNat sz.toNat).toArray).size ≤ e5.memory.size := by
        intro hne
        have hlen : (ByteArray.mk (bufferRead code srcOff.toNat sz.toNat).toArray).size = sz.toNat := by
          simp [ByteArray.size, bufferRead]
        rw [hlen, hsz5]
        have hsz_ne : sz ≠ 0 := by
          intro h0
          have h0n : sz.toNat = 0 := by simp [h0]
          exact hne (hlen.trans h0n)
        exact extendMemory_covers [(start, sz)] (accessAddress e4 (toAddressMasked addrWord)).2.memory.size b4'.1 (start, sz)
          (List.mem_cons_self ..) hsz_ne
      exact (b4'.trans b5).with_mem (memoryWrite_size _ _ _ hfit)
    · -- extcodehash
      simp only [show Fork.constantinople ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at hf
      subst hf
      obtain ⟨⟨addrWord, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (accessAddress_budget (addr := toAddressMasked addrWord) b1.1)
      have b3 := b2.trans (chargeGas_budget b2.1 h2)
      exact (b3.of_proj.trans (pushWord_budget (by exact b3.1) h3)).of_proj
    · -- selfbalance
      simp only [show Fork.istanbul ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at hf
      subst hf
      obtain ⟨e1, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b0 := recordAccountRead_budget (e := e) (addr := e.message.currentTarget) hmod
      have b1 := b0.trans (chargeGas_budget b0.1 h1)
      exact (b1.trans (pushWord_budget b1.1 h2)).of_proj
  rcases orElse_eq_some hf with hf | hf
  · -- storageStep
    cases op <;> simp only [storageStep, Option.some.injEq, reduceCtorEq] at hf
    · -- sload
      subst hf
      obtain ⟨⟨keyWord, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (accessStorageKey_budget (addr := e1.message.currentTarget) (key := keyWord.toBeBytes) b1.1)
      have b3 := b2.trans (chargeGas_budget b2.1 h2)
      exact (b3.of_proj.trans (pushWord_budget (by exact b3.1) h3)).of_proj
    · -- sstore
      subst hf
      unfold sstoreStep at h
      simp only [show ¬(Fork.fusaka ≥ Fork.glamsterdam) by decide, false_and, ↓reduceIte] at h
      obtain ⟨⟨keyWord, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      split at h
      · cases h
      · have b1 := popWord_budget hmod h1
        have b2 := b1.trans (popWord_budget b1.1 h2)
        have b2' := b2.trans (accessStorageKey_budget (addr := e2.message.currentTarget) (key := keyWord.toBeBytes) b2.1)
        rcases keepReads_eq_ok h with h | ⟨_, rfl⟩
        · obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
          obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
          split at h
          · cases h
          · obtain ⟨_, -, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
            have b3 := b2'.of_proj.trans (chargeGas_budget (by exact b2'.1) h3)
            have b4 : BudgetLe e3 e4 := budgetLe_of_sameMem_gasLe b3.1 (by
              obtain ⟨_, -, h4⟩ := EthLib.Base.bind_ok_iff.mp h4; cases h4; rfl)
              (by have := (chargeStateGas_pays h4).gasHeld; simp [GasMeter.gasHeld] at this; omega)
            exact (b3.trans b4).of_proj
        · exact b2'.trans (budgetLe_of_sameMem_gasLe b2'.1 rfl (by simp [exceptionalHalt, GasMeter.exhaust]))
  rcases orElse_eq_some hf with hf | hf
  · -- transientStorageStep
    cases op <;> simp only [transientStorageStep, reduceCtorEq] at hf
    · simp only [show Fork.dencun ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at hf
      subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e2, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (chargeGas_budget b1.1 h2)
      exact (b2.trans (pushWord_budget b2.1 h3)).of_proj
    · simp only [show Fork.dencun ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at hf
      subst hf
      obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      split at h
      · cases h
      · cases h
        have b1 := popWord_budget hmod h1
        have b2 := b1.trans (popWord_budget b1.1 h2)
        exact (b2.trans (chargeGas_budget b2.1 h3)).of_proj
  rcases orElse_eq_some hf with hf | hf
  · -- logOpStep
    cases op <;> simp only [logOpStep, Option.some.injEq, reduceCtorEq] at hf
    subst hf
    obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
    obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
    have hpopTopics : ∀ (k : Nat) {a b : Evm .fusaka Nat} {ts : List EthLib.Base.Hash32},
        a.memory.size % 32 = 0 → popTopics a k = .ok (ts, b) → BudgetLe a b := by
      intro k; induction k with
      | zero => intro a b ts hm hp; cases hp; exact BudgetLe.refl hm
      | succ k ih =>
        intro a b ts hm hp
        obtain ⟨⟨_, a1⟩, h1, hp⟩ := EthLib.Base.bind_ok_iff.mp hp
        obtain ⟨⟨_, a2⟩, h2, hp⟩ := EthLib.Base.bind_ok_iff.mp hp; cases hp
        have ba := popWord_budget hm h1
        exact ba.trans (ih ba.1 h2)
    obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
    obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
    split at h
    · cases h
    · cases h
      have b1 := popWord_budget hmod h1
      have b2 := b1.trans (popWord_budget b1.1 h2)
      have b3 := b2.trans (hpopTopics _ b2.1 h3)
      exact (b3.trans (chargeGasAndMemory_budget b3.1 h4).1).of_proj
  · -- selfdestructOpStep
    cases op <;> simp only [selfdestructOpStep, Option.some.injEq, reduceCtorEq] at hf
    subst hf
    unfold selfdestructStep at h
    simp only [show ¬(Fork.fusaka ≥ Fork.glamsterdam) by decide, false_and, ↓reduceIte] at h
    obtain ⟨⟨benefWord, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
    obtain ⟨_, -, h⟩ := EthLib.Base.bind_ok_iff.mp h
    have b1 := popWord_budget hmod h1
    have b2 := b1.trans (accessAddress_budget (addr := toAddressMasked benefWord) b1.1)
    rcases keepReads_eq_ok h with h | ⟨_, rfl⟩
    · obtain ⟨e3, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e4, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
      unfold finishSelfdestruct at h
      split at h
      · cases h
      · obtain ⟨_, -, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
        have b3 := b2.of_proj.trans (chargeGas_budget (by exact b2.1) h3)
        have b4 : BudgetLe e3 e4 := budgetLe_of_sameMem_gasLe b3.1 (by
          obtain ⟨_, -, h4⟩ := EthLib.Base.bind_ok_iff.mp h4; cases h4; rfl)
          (by have := (chargeStateGas_pays h4).gasHeld; simp [GasMeter.gasHeld] at this; omega)
        exact (b3.trans b4).of_proj
    · exact b2.trans (budgetLe_of_sameMem_gasLe b2.1 rfl (by simp [exceptionalHalt, GasMeter.exhaust]))

/-- Non-dependent statement of `ethlib_step_preserves_gas_plus_memCost` on a `StepResult`. -/
def StepBudgetProp (e : Evm .fusaka Nat) : StepResult .fusaka Nat → Prop
  | .next e' => BudgetLe e e'
  | .child _ msg resume =>
    ∀ child e', child.gas ≤ msg.gas → resume child = .ok e' → BudgetLe e e'

private theorem callStep_budget {kind : CallKind} {e : Evm .fusaka Nat}
    {res : StepResult .fusaka Nat} (hmod : e.memory.size % 32 = 0)
    (h : callStep kind e = .ok res) :
    StepBudgetProp e res := by
  unfold callStep at h
  obtain ⟨⟨call, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
  simp only [show ¬(Fork.fusaka ≥ Fork.glamsterdam) by decide, false_and, ↓reduceIte] at h
  have b1 : e1.memory.size = e.memory.size ∧ e1.gas = e.gas := by
    unfold popCallOperands at h1
    obtain ⟨⟨_, a1⟩, ha1, h1⟩ := EthLib.Base.bind_ok_iff.mp h1
    obtain ⟨⟨_, a2⟩, ha2, h1⟩ := EthLib.Base.bind_ok_iff.mp h1
    obtain ⟨⟨_, a3⟩, ha3, h1⟩ := EthLib.Base.bind_ok_iff.mp h1
    obtain ⟨⟨_, a4⟩, ha4, h1⟩ := EthLib.Base.bind_ok_iff.mp h1
    obtain ⟨⟨_, a5⟩, ha5, h1⟩ := EthLib.Base.bind_ok_iff.mp h1
    obtain ⟨⟨_, a6⟩, ha6, h1⟩ := EthLib.Base.bind_ok_iff.mp h1
    obtain ⟨⟨_, a7⟩, ha7, h1⟩ := EthLib.Base.bind_ok_iff.mp h1; cases h1
    have hp : ∀ {x y : Evm .fusaka Nat} {w : U256}, popWord x = .ok (w, y) → y.memory.size = x.memory.size ∧ y.gas = x.gas := by
      intro x y w hp; obtain ⟨⟨_, _⟩, -, hp⟩ := EthLib.Base.bind_ok_iff.mp hp; cases hp; exact ⟨rfl, rfl⟩
    have p3 : a3.memory.size = a2.memory.size ∧ a3.gas = a2.gas := by
      unfold popCallValue at ha3
      split at ha3
      · exact hp ha3
      · cases ha3; exact ⟨rfl, rfl⟩
    have p1 := hp ha1; have p2 := hp ha2; have p4 := hp ha4; have p5 := hp ha5; have p6 := hp ha6; have p7 := hp ha7
    exact ⟨by omega, by omega⟩
  rcases hacc : accessAddress e1 call.address with ⟨cold, e2⟩
  have hm2 : e2.memory.size = e.memory.size ∧ e2.gas = e.gas := by
    unfold accessAddress at hacc; split at hacc <;> cases hacc <;> exact b1
  rw [hacc] at h; dsimp only at h
  obtain ⟨_, -, h⟩ := EthLib.Base.bind_ok_iff.mp h
  rcases keepReads_eq_ok h with h | ⟨_, rfl⟩
  · obtain ⟨⟨callee, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
    have hm3 : e3.memory.size = e.memory.size ∧ e3.gas = e.gas := by
      unfold accessDelegation at h3
      obtain ⟨_, -, h3⟩ := EthLib.Base.bind_ok_iff.mp h3
      dsimp only at h3; split at h3
      · rename_i target _
        obtain ⟨_, -, h3⟩ := EthLib.Base.bind_ok_iff.mp h3
        obtain ⟨_, -, h3⟩ := EthLib.Base.bind_ok_iff.mp h3; cases h3
        have ha := accessAddress_mem_gas (recordAccountRead e2 call.address) target
        exact ⟨by dsimp only [recordAccountRead] at ha ⊢; rw [ha.1, hm2.1],
               by dsimp only [recordAccountRead] at ha ⊢; rw [ha.2, hm2.2]⟩
      · cases h3; exact hm2
    rcases keepReads_eq_ok h with h | ⟨_, rfl⟩
    · obtain ⟨⟨subCall, e4⟩, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
      let ranges := [(call.inputStart, call.inputSize), (call.outputStart, call.outputSize)]
      let growth := extendMemory e1.memory.size ranges
      have hpay : e4.memory.size = e.memory.size ∧
          e4.gas + subCall + growth.cost ≤ e.gas := by
        unfold payCall at h4
        simp only [show ¬(Fork.fusaka ≥ Fork.glamsterdam) by decide, false_and, ↓reduceIte] at h4
        obtain ⟨e4', hc4, h4⟩ := EthLib.Base.bind_ok_iff.mp h4; cases h4
        obtain ⟨g, hcg, he4⟩ := EthLib.Base.bind_ok_iff.mp hc4; cases he4
        simp only [GasMeter.charge] at hcg
        split at hcg
        · cases hcg
        · cases hcg
          obtain ⟨pos, above⟩ := callExtraGas_bounds (fork := .fusaka) (kind := kind)
            (state := e3.state) (call := call) (cold := cold) (callee := callee)
          have hsub := subCall_lt_cost (fork := .fusaka) (gas := call.gas.toNat)
            (gasLeft := GasMeter.gasLeft e3.gas) (memoryCost := growth.cost)
            (stipend := GasCosts.CALL_STIPEND) pos above
          dsimp only [growth, ranges] at hsub ⊢
          exact ⟨hm3.1, by omega⟩
      obtain ⟨hnew_mod, hcost_eq⟩ := extendMemory_cost_and_aligned ranges e1.memory.size (by rw [b1.1]; exact hmod)
      have hnew_sz : (memoryExtend e4.memory growth.expandBy).size = e.memory.size + growth.expandBy := by
        rw [memoryExtend_size, hpay.1]
      have hmle : memoryGasCost e.memory.size ≤ memoryGasCost (e.memory.size + growth.expandBy) :=
        memoryGasCost_mono (Nat.le_add_right _ _)
      have hcost_e : growth.cost = memoryGasCost (e.memory.size + growth.expandBy) - memoryGasCost e.memory.size := by
        simpa [growth, b1.1] using hcost_eq
      unfold finishCall at h
      split at h
      · cases h
      · dsimp only at h
        split at h
        · -- skipCall (insufficient balance)
          simp only [Functor.map, Except.map] at h
          split at h
          · cases h
          · rename_i after hs
            cases h
            obtain ⟨_, hpw, hsc⟩ := EthLib.Base.bind_ok_iff.mp hs; cases hsc
            obtain ⟨_, -, hpw⟩ := EthLib.Base.bind_ok_iff.mp hpw; cases hpw
            refine ⟨by dsimp only [EthLib.Execution.Evm.advance, refillStateGas, recordAccountRead]; rw [hnew_sz, ← b1.1]; exact hnew_mod, by
              dsimp only [EthLib.Execution.Evm.advance, refillStateGas, recordAccountRead, GasMeter.credit, GasMeter.drain, GasMeter.refill]
              rw [hnew_sz]; omega⟩
        · -- genericCall
          unfold genericCall at h; dsimp only at h
          split at h
          · -- skipCall (depth limit)
            simp only [Functor.map, Except.map] at h
            split at h
            · cases h
            · rename_i after hs
              cases h
              obtain ⟨_, hpw, hsc⟩ := EthLib.Base.bind_ok_iff.mp hs; cases hsc
              obtain ⟨_, -, hpw⟩ := EthLib.Base.bind_ok_iff.mp hpw; cases hpw
              refine ⟨by dsimp only [EthLib.Execution.Evm.advance, refillStateGas, recordAccountRead]; rw [hnew_sz, ← b1.1]; exact hnew_mod, by
                dsimp only [EthLib.Execution.Evm.advance, refillStateGas, recordAccountRead, GasMeter.credit, GasMeter.drain, GasMeter.refill]
                rw [hnew_sz]; omega⟩
          · -- child call
            cases h
            intro child e' hcg hres
            unfold resumeCall at hres
            obtain ⟨e5, hpw, hres⟩ := EthLib.Base.bind_ok_iff.mp hres; cases hres
            obtain ⟨_, -, hpw⟩ := EthLib.Base.bind_ok_iff.mp hpw; cases hpw
            let eExt : Evm .fusaka Nat :=
              { e4 with memory := memoryExtend e4.memory growth.expandBy, gas := GasMeter.drain e4.gas }
            let ePre : Evm .fusaka Nat := recordAccountRead eExt e4.message.currentTarget
            let eCaller : Evm .fusaka Nat := { ePre with returnData := .empty }
            have hinc_mem : (incorporateChild .fusaka eCaller child).memory.size =
                e.memory.size + growth.expandBy := by
              unfold incorporateChild; split <;> simpa [eCaller, ePre, eExt, recordAccountRead] using hnew_sz
            have hinc_gas : (incorporateChild .fusaka eCaller child).gas =
                e4.gas + child.gas := by
              unfold incorporateChild; split <;> rfl
            have hfit : (child.output.extract 0 (min call.outputSize.toNat child.output.size)).size ≠ 0 →
                call.outputStart.toNat +
                  (child.output.extract 0 (min call.outputSize.toNat child.output.size)).size ≤
                e.memory.size + growth.expandBy := by
              intro hne
              have hex_le : (child.output.extract 0 (min call.outputSize.toNat child.output.size)).size ≤ call.outputSize.toNat := by
                simp only [ByteArray.size_extract]; omega
              have hsz_ne : call.outputSize ≠ 0 := by
                intro h0
                have h0n : call.outputSize.toNat = 0 := by simp [h0]
                have : (child.output.extract 0 (min call.outputSize.toNat child.output.size)).size ≤ 0 := by omega
                exact hne (by omega)
              have hcov := extendMemory_covers ranges e1.memory.size (by rw [b1.1]; exact hmod)
                (call.outputStart, call.outputSize) (List.mem_cons_of_mem _ (List.mem_cons_self ..)) hsz_ne
              dsimp only [growth, ranges] at hcov ⊢
              rw [b1.1] at hcov
              have hle_out : call.outputStart.toNat +
                  (child.output.extract 0 (min call.outputSize.toNat child.output.size)).size ≤
                  e.memory.size + (extendMemory e.memory.size [(call.inputStart, call.inputSize), (call.outputStart, call.outputSize)]).expandBy := by
                have := hcov; omega
              simpa [b1.1] using hle_out
            have hrf_mem : (if child.error.isNone = true then incorporateChild .fusaka eCaller child
                else refillStateGas (incorporateChild .fusaka eCaller child)
                  (callNewAccountStateGas .fusaka kind e3.state call)).memory.size =
                e.memory.size + growth.expandBy := by
              split <;> simpa [refillStateGas] using hinc_mem
            have hrf_gas : (if child.error.isNone = true then incorporateChild .fusaka eCaller child
                else refillStateGas (incorporateChild .fusaka eCaller child)
                  (callNewAccountStateGas .fusaka kind e3.state call)).gas =
                e4.gas + child.gas := by
              split <;> simpa [refillStateGas, GasMeter.refill] using hinc_gas
            have hws := memoryWrite_size _ call.outputStart.toNat
              (child.output.extract 0 (min call.outputSize.toNat child.output.size))
              (by rw [hrf_mem]; exact hfit)
            rw [hrf_mem] at hws
            refine ⟨by dsimp only [EthLib.Execution.Evm.advance]; rw [hws, ← b1.1]; exact hnew_mod, ?_⟩
            dsimp only [EthLib.Execution.Evm.advance]
            dsimp only at hcg
            rw [hws, hrf_gas]
            dsimp only [growth, ranges] at hpay hcost_e hmle ⊢
            omega
    · exact budgetLe_of_sameMem_gasLe hmod hm3.1 (by simp [exceptionalHalt, GasMeter.exhaust])
  · exact budgetLe_of_sameMem_gasLe hmod hm2.1 (by simp [exceptionalHalt, GasMeter.exhaust])

private theorem createStep_budget {create2 : Bool} {e : Evm .fusaka Nat}
    {res : StepResult .fusaka Nat} (hmod : e.memory.size % 32 = 0)
    (h : createStep create2 e = .ok res) :
    StepBudgetProp e res := by
  unfold createStep at h
  simp only [show ¬(Fork.fusaka ≥ Fork.glamsterdam) by decide, false_and, ↓reduceIte] at h
  obtain ⟨⟨_, e1⟩, h1, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨⟨_, e2⟩, h2, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨⟨_, e3⟩, h3, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨⟨_, e4⟩, h4, h⟩ := EthLib.Base.bind_ok_iff.mp h
  obtain ⟨e5, h5, h⟩ := EthLib.Base.bind_ok_iff.mp h
  have b1 := popWord_budget hmod h1
  have b2 := b1.trans (popWord_budget b1.1 h2)
  have b3 := b2.trans (popWord_budget b2.1 h3)
  have b4 : BudgetLe e e4 := by
    unfold popSalt at h4; split at h4
    · obtain ⟨⟨_, a⟩, ha, h4⟩ := EthLib.Base.bind_ok_iff.mp h4; cases h4
      exact b3.trans (popWord_budget b3.1 ha)
    · cases h4; exact b3
  have b5 := b4.trans (chargeGasAndMemory_budget b4.1 h5).1
  unfold genericCreate at h
  split at h; · cases h
  split at h; · cases h
  unfold launchCreate at h; dsimp only at h
  split at h
  · simp only [Functor.map, Except.map] at h
    split at h
    · cases h
    · rename_i after hs
      cases h
      obtain ⟨_, hpw, hsc⟩ := EthLib.Base.bind_ok_iff.mp hs; cases hsc
      obtain ⟨_, -, hpw⟩ := EthLib.Base.bind_ok_iff.mp hpw; cases hpw
      exact (b5.trans (budgetLe_of_sameMem_gasLe b5.1 rfl (by simp))).of_proj
  · obtain ⟨newAddr, -, h⟩ := EthLib.Base.bind_ok_iff.mp h
    have b5' : BudgetLe e (recordAccountRead (accessAddress (recordAccountRead { e5 with returnData := .empty } e5.message.currentTarget) newAddr).2 newAddr) :=
      b5.trans (budgetLe_of_sameMem_gasLe b5.1 (by unfold accessAddress; split <;> rfl) (by unfold accessAddress; split <;> exact Nat.le_refl _))
    rcases keepReads_eq_ok h with h | ⟨_, rfl⟩
    · obtain ⟨e6, h6, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨e7, h7, h⟩ := EthLib.Base.bind_ok_iff.mp h
      obtain ⟨stInc, -, h⟩ := EthLib.Base.bind_ok_iff.mp h
      have hmem6 : e6.memory.size = e5.memory.size ∧ e6.gas ≤ e5.gas := by
        obtain ⟨_, hcs, h6⟩ := EthLib.Base.bind_ok_iff.mp h6; cases h6
        have hg := LawfulGasMeter.gasHeld_chargeState hcs
        refine ⟨by unfold accessAddress; split <;> rfl, ?_⟩
        unfold accessAddress at hg; split at hg <;> simpa [GasMeter.gasHeld, recordAccountRead] using hg
      have hmem7 : e7.memory.size = e5.memory.size ∧ e7.gas + createMessageGas .fusaka (GasMeter.gasLeft e6.gas) ≤ e5.gas := by
        obtain ⟨_, hcg, h7⟩ := EthLib.Base.bind_ok_iff.mp h7; cases h7
        have hg := LawfulGasMeter.gasHeld_charge hcg
        simp [GasMeter.gasHeld] at hg
        exact ⟨hmem6.1, by dsimp only; omega⟩
      split at h
      · cases h
        intro child e' hcg hres
        unfold resumeCreate at hres
        obtain ⟨e8, hpw, hres⟩ := EthLib.Base.bind_ok_iff.mp hres; cases hres
        obtain ⟨_, -, hpw⟩ := EthLib.Base.bind_ok_iff.mp hpw; cases hpw
        have hinc_mem : (incorporateChild .fusaka { e7 with state := stInc, gas := GasMeter.drain e7.gas } child).memory.size = e5.memory.size := by
          unfold incorporateChild; split <;> exact hmem7.1
        have hinc_gas : (incorporateChild .fusaka { e7 with state := stInc, gas := GasMeter.drain e7.gas } child).gas = e7.gas + child.gas := by
          unfold incorporateChild; split <;> rfl
        refine b5.trans ⟨?_, ?_⟩
        · dsimp only [EthLib.Execution.Evm.advance]; split <;> simpa [refillStateGas, hinc_mem] using b5.1
        · dsimp only [EthLib.Execution.Evm.advance]
          dsimp only at hcg
          split <;> simp only [refillStateGas, GasMeter.refill, hinc_mem, hinc_gas] <;> omega
      · obtain ⟨e8, hpw, h⟩ := EthLib.Base.bind_ok_iff.mp h; cases h
        obtain ⟨_, -, hpw⟩ := EthLib.Base.bind_ok_iff.mp hpw; cases hpw
        exact (b5.trans (budgetLe_of_sameMem_gasLe b5.1 hmem7.1 (by omega))).of_proj
    · exact b5'.trans (budgetLe_of_sameMem_gasLe b5'.1 rfl (by simp [exceptionalHalt, GasMeter.exhaust]))

/-- Universal budget conservation across ALL 154 Fusaka opcodes (including host ops and child calls):
    `e.memory.size % 32 = 0` is invariant and `e.gas + memoryGasCost e.memory.size` never increases. -/
theorem ethlib_step_preserves_gas_plus_memCost {e : Evm .fusaka Nat}
    {res : StepResult .fusaka Nat} (hmod : e.memory.size % 32 = 0)
    (hstep : EthLib.Execution.Evm.step .fusaka e = .ok res) :
    StepBudgetProp e res := by
  unfold EthLib.Execution.Evm.step at hstep
  by_cases hpc : e.pc < e.code.size
  · simp only [hpc, ↓reduceDIte] at hstep
    cases hob : Op.ofByte .fusaka e.code[e.pc] with
    | none => simp [hob, throw, throwThe, MonadExceptOf.throw] at hstep
    | some op =>
      simp only [hob] at hstep
      cases hi : instruction (Meter := Nat) .fusaka op with
      | some run =>
        simp only [hi] at hstep
        cases hr : run e with
        | error _ => simp [hr, Functor.map, Except.map] at hstep
        | ok e' =>
          simp only [hr, Functor.map, Except.map, Except.ok.injEq] at hstep
          cases hstep
          exact instruction_budget hmod hi hr
      | none =>
        simp only [hi] at hstep
        cases hm : messageInstruction (Meter := Nat) .fusaka op with
        | none => simp [hm, throw, throwThe, MonadExceptOf.throw] at hstep
        | some run =>
          simp only [hm] at hstep
          unfold messageInstruction at hm
          rcases orElse_eq_some hm with hm | hm
          · cases op <;> simp only [callInstruction, Option.some.injEq, reduceCtorEq] at hm
            all_goals first
              | (subst hm; exact callStep_budget hmod hstep)
              | (split at hm
                 · simp only [Option.some.injEq] at hm; subst hm; exact callStep_budget hmod hstep
                 · cases hm)
          · cases op <;> simp only [createInstruction, Option.some.injEq, reduceCtorEq] at hm
            · subst hm; exact createStep_budget hmod hstep
            · split at hm
              · simp only [Option.some.injEq] at hm; subst hm; exact createStep_budget hmod hstep
              · cases hm
  · simp only [hpc, ↓reduceDIte, stopStep, Functor.map, Except.map, Except.ok.injEq] at hstep
    cases hstep
    exact (BudgetLe.refl hmod).of_proj

end GuillotineEthLib.MemCapAnalysis
