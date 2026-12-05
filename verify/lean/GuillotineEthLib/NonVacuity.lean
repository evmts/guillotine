/-
  GuillotineEthLib.NonVacuity

  Constructive non-vacuity and end-to-end executability witnesses for the entire
  `GuillotineEthLib` formal verification stack.

  Why this file exists for external auditors:
    A refinement theorem `P → Q` is only trustworthy if `P` is constructively
    inhabited on real inputs and every assumption is realizable without hidden
    contradictions. This module proves:
      1. `frameRel_mkFrameState`: `FrameRel` is constructively inhabited for
         EVERY valid `EthLib.Execution.Evm.Evm .fusaka Nat` frame and aligned
         `memCap`, via explicit 7-allocation Zean `Memory.State` construction
         (`mkFrameState` / `mkFrameBuffers`).
      2. `frameRel_init_via_markJumpDests`: starting from raw bytecode and an
         **uninitialized** writable `validJd` buffer (`cells := []`), executing
         Guillotine's actual Zean-lifted Zig `fn_mark_jump_dests` establishes
         `FrameRel` for `EthLib.Execution.Evm.startFrame`.
      3. `memGrowRefinesEthLib_mainnet_inhabited`: constructive witness for
         `MemGrowRefinesEthLib` across all mainnet frames (`fixedCapOogMemGrower`
         at `maxAlignedMemCap`, plus dynamic growth `refMemGrower` for caps below
         `maxAlignedMemCap`).
      4. `hostRefinesEthLibFixedCap_inhabited`: constructive, choice-free concrete
         host handler `refHostStep` (via `reconstructEvm` + `mkFrameState`) proven
         to satisfy `WorldRelLocal RefWorldRel` AND
         `HostRefinesEthLibFixedCap maxAlignedMemCap mainnetMaxGas` across ALL 37
         Fusaka host opcodes (for any `runChild` whose child outputs are `< 2^32`).
      5. `e2e_mixed_host_and_zig_program`: concrete end-to-end execution witness on
         `[0x34, 0x60, 0x2a, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3]`
         (`CALLVALUE; PUSH1 42; ADD; PUSH0; MSTORE; PUSH1 32; PUSH0; RETURN`)
         starting from raw uninitialized `validJd` → Zean-lifted Zig
         `fn_mark_jump_dests` → Host `CALLVALUE(100)` → Zean-lifted Zig
         `fn_evm_run` → exact output `142` (`0x00..008e`, 32 bytes) and exact
         EthLib gas `979`.
-/
import GuillotineEthLib.JumpDestLoop
import GuillotineEthLib.MessageRefinement

namespace GuillotineEthLib.NonVacuity

open Compiler.ZigAir
open Compiler.ZigAir.Memory
open Compiler.ZigAir.Memory.ByteArray
open Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.MemCapAnalysis
open GuillotineEthLib.HostComposition
open GuillotineEthLib.MessageRefinement
open EthLib.Base (Bytes32 Fork Hash32 U256 byteAt)
open EthLib.Execution.State (TransactionState)
open EthLib.Execution.Evm

/-! ## 1. `List.range` Cell Construction & Lookup Lemmas -/

private theorem pairwise_map_range {α : Type} {f : Nat → Nat} {g : Nat → α}
    (hinj : ∀ i j, i < j → f i ≠ f j) (n : Nat) :
    ((List.range n).map (fun k => (f k, g k))).Pairwise (fun a b => a.1 ≠ b.1) := by
  induction n with
  | zero => simp
  | succ n ih =>
    rw [List.range_succ, List.map_append, List.map_singleton, List.pairwise_append]
    refine ⟨ih, by simp, ?_⟩
    intro a ha b hb
    simp only [List.mem_map, List.mem_range] at ha
    simp only [List.mem_singleton] at hb
    obtain ⟨i, hi, rfl⟩ := ha
    subst hb
    exact hinj i n hi

private theorem find?_map_range_none {α : Type} {f : Nat → Nat} {g : Nat → α}
    {n target : Nat} (hmiss : ∀ i < n, f i ≠ target) :
    ((List.range n).map (fun i => (f i, g i))).find? (fun p => p.1 == target) = none := by
  rw [List.find?_eq_none]
  intro x hx
  simp only [List.mem_map, List.mem_range] at hx
  obtain ⟨i, hi, rfl⟩ := hx
  simp [hmiss i hi]

private theorem find?_map_range_some {α : Type} {f : Nat → Nat} {g : Nat → α}
    (hinj : ∀ i j, f i = f j → i = j) {n k : Nat} (hk : k < n) :
    ((List.range n).map (fun i => (f i, g i))).find? (fun p => p.1 == f k) = some (f k, g k) := by
  induction n with
  | zero => omega
  | succ n ih =>
    rw [List.range_succ, List.map_append, List.map_singleton, List.find?_append]
    by_cases hlt : k < n
    · rw [ih hlt]; rfl
    · have hkn : k = n := by omega
      subst hkn
      rw [find?_map_range_none (fun i hi hEq => by have := hinj i k hEq; omega)]
      simp

/-- Byte-array cell list for `n` initialized `u8` entries at offsets `0 .. n - 1`. -/
def mkByteCells (n : Nat) (f : Nat → Nat) : Cells :=
  (List.range n).map (fun k => (k, u8Val (f k)))

private theorem mkByteCells_valid {n extent : Nat} {f : Nat → Nat}
    (hle : n ≤ extent) (hbound : ∀ k < n, f k < 256) :
    (mkByteCells n f).valid (.array extent ByteArray.byte) = true := by
  unfold Cells.valid mkByteCells
  rw [Bool.and_eq_true, List.all_eq_true, decide_eq_true_eq]
  constructor
  · intro entry hmem
    simp only [List.mem_map, List.mem_range] at hmem
    obtain ⟨k, hk, rfl⟩ := hmem
    have hk_ext : k < extent := by omega
    have hval : (Scalar.Value.int false 8 (f k)).valid = true := u8_scalar_valid (hbound k hk)
    have hleaf : Memory.leafType (.scalar (.int false 8)) 0 = some (.scalar (.int false 8)) := by decide
    simp [Memory.leafFits, ByteArray.byte, Ty.layout, u8Val, Value.type, Scalar.Value.type,
      hk_ext, Nat.mod_one, hleaf, hval]
  · exact pairwise_map_range (fun _ _ hlt => by omega) n

private theorem mkByteCells_lookup {n k : Nat} {f : Nat → Nat} (hk : k < n) :
    Cells.lookup (mkByteCells n f) k = some (u8Val (f k)) := by
  unfold Cells.lookup mkByteCells
  rw [find?_map_range_some (fun _ _ h => h) hk]
  rfl

/-- Stack cell list storing `xs : List U256` in LIFO order: Zig `stack[len - 1 - i] = xs[i]`. -/
def mkStackCells (xs : List U256) : Cells :=
  (List.range xs.length).map (fun k =>
    (32 * k, .scalar (.int false 256 (xs.getD (xs.length - 1 - k) 0).toNat)))

private theorem mkStackCells_valid (xs : List U256) (hlen : xs.length ≤ 1024) :
    (mkStackCells xs).valid (.array 1024 (.scalar (.int false 256))) = true := by
  unfold Cells.valid mkStackCells
  rw [Bool.and_eq_true, List.all_eq_true, decide_eq_true_eq]
  constructor
  · intro entry hmem
    simp only [List.mem_map, List.mem_range] at hmem
    obtain ⟨k, hk, rfl⟩ := hmem
    have hdiv : (32 * k) / 32 = k := by omega
    have hmod : (32 * k) % 32 = 0 := by omega
    have hk1024 : k < 1024 := by omega
    have hv : (Scalar.Value.int false 256 (xs.getD (xs.length - 1 - k) 0).toNat).valid = true :=
      scalar_valid_of_nat (w := 256) (xs.getD (xs.length - 1 - k) 0).isLt
    simp only [List.getD_eq_getElem?_getD] at hv
    have hv' : (Scalar.Value.int false 256 (xs[xs.length - 1 - k]?.getD (0#256)).toNat).valid = true := hv
    simp [Memory.leafFits, Ty.layout, hdiv, hmod, hk1024, Value.type, Scalar.Value.type, hv',
      Memory.leafType, Ty.project]
  · exact pairwise_map_range (fun _ _ hlt => by omega) xs.length

private theorem mkStackCells_lookup (xs : List U256) {i : Nat} (hi : i < xs.length) :
    Cells.lookup (mkStackCells xs) (32 * (xs.length - 1 - i)) =
      some (.scalar (.int false 256 (xs[i]'hi).toNat)) := by
  unfold Cells.lookup mkStackCells
  have hk : xs.length - 1 - i < xs.length := by omega
  rw [find?_map_range_some (fun _ _ h => by omega) hk]
  have hidx : xs.length - 1 - (xs.length - 1 - i) = i := by omega
  simp [hidx, List.getD_eq_getElem?_getD, hi]

/-- Concrete 8-register cell list for `regs[0..7]` (`pc, sp, gas, memLen, memCap, codeLen, cdLen, rdLen`). -/
def mkRegsCells (pc sp gas memLen memCap codeLen cdLen rdLen : Nat) : Cells :=
  [ (0,  u64Val pc)
  , (8,  u64Val sp)
  , (16, u64Val gas)
  , (24, u64Val memLen)
  , (32, u64Val memCap)
  , (40, u64Val codeLen)
  , (48, u64Val cdLen)
  , (56, u64Val rdLen)
  ]

private theorem regCell_fits {off v : Nat} (hoff : off / 8 < regCount) (hmod : off % 8 = 0)
    (hv : v < 2 ^ 64) :
    Memory.leafFits (.array regCount (.scalar (.int false 64))) (off, u64Val v) = true := by
  have hs : (Scalar.Value.int false 64 v).valid = true := u64_scalar_valid hv
  have hleaf : Memory.leafType (.scalar (.int false 64)) 0 = some (.scalar (.int false 64)) := by decide
  have hlt : off / 8 < 10 := hoff
  simp [Memory.leafFits, regCount, Ty.layout, u64Val, Value.type, Scalar.Value.type,
    hlt, hmod, hleaf, hs]

private theorem mkRegsCells_valid {pc sp gas memLen memCap codeLen cdLen rdLen : Nat}
    (hpc : pc < 2 ^ 64) (hsp : sp < 2 ^ 64) (hgas : gas < 2 ^ 64) (hml : memLen < 2 ^ 64)
    (hmc : memCap < 2 ^ 64) (hcl : codeLen < 2 ^ 64) (hcd : cdLen < 2 ^ 64) (hrd : rdLen < 2 ^ 64) :
    (mkRegsCells pc sp gas memLen memCap codeLen cdLen rdLen).valid
      (.array regCount (.scalar (.int false 64))) = true := by
  unfold Cells.valid mkRegsCells
  rw [Bool.and_eq_true, decide_eq_true_eq]
  refine ⟨?_, ?_⟩
  · simp only [List.all_cons, List.all_nil, Bool.and_true,
      regCell_fits (off := 0)  (by decide) (by decide) hpc,
      regCell_fits (off := 8)  (by decide) (by decide) hsp,
      regCell_fits (off := 16) (by decide) (by decide) hgas,
      regCell_fits (off := 24) (by decide) (by decide) hml,
      regCell_fits (off := 32) (by decide) (by decide) hmc,
      regCell_fits (off := 40) (by decide) (by decide) hcl,
      regCell_fits (off := 48) (by decide) (by decide) hcd,
      regCell_fits (off := 56) (by decide) (by decide) hrd]
  · simp [List.pairwise_cons]

/-! ## 2. Concrete Zean `Memory.State` Construction & Constructive `FrameRel` -/

/-- Canonical 7-allocation `FrameBuffers` layout (`id = 0..6`, all at offset 0). -/
def mkFrameBuffers (memCap : Nat) : FrameBuffers where
  regsAddr := ⟨0, 0⟩
  stackAddr := ⟨1, 0⟩
  memAddr := ⟨2, 0⟩
  codeAddr := ⟨3, 0⟩
  validJdAddr := ⟨4, 0⟩
  calldataAddr := ⟨5, 0⟩
  returndataAddr := ⟨6, 0⟩
  memCap := memCap

/-- Explicit 7-allocation Zean `Memory.State` matching `e` with custom `validJd` cells.
    All 7 allocations occupy contiguous, aligned, pairwise-disjoint address intervals. -/
def mkFrameStateWithJd (e : Evm .fusaka Nat) (memCap : Nat) (jdCells : Cells) : State :=
  let memExtent := max memCap 1
  let codeExtent := max e.code.size 1
  let cdExtent := max e.message.data.size 1
  let rdExtent := max e.returnData.size 1
  let baseRegs := 16
  let baseStack := 96
  let baseMem := 32864
  let baseCode := baseMem + memExtent
  let baseJd := baseCode + codeExtent
  let baseCd := baseJd + codeExtent
  let baseRd := baseCd + cdExtent
  let endAddr := baseRd + rdExtent
  let allocRegs : Allocation :=
    ⟨baseRegs, .array regCount (.scalar (.int false 64)),
      mkRegsCells e.pc e.stack.val.length e.gas e.memory.size memCap
        e.code.size e.message.data.size e.returnData.size, true, false⟩
  let allocStack : Allocation :=
    ⟨baseStack, .array 1024 (.scalar (.int false 256)),
      mkStackCells e.stack.val, true, false⟩
  let allocMem : Allocation :=
    ⟨baseMem, .array memExtent ByteArray.byte,
      mkByteCells e.memory.size (fun k => (byteAt e.memory k).toNat), true, false⟩
  let allocCode : Allocation :=
    ⟨baseCode, .array codeExtent ByteArray.byte,
      mkByteCells e.code.size (fun k => (byteAt e.code k).toNat), false, false⟩
  let allocJd : Allocation :=
    ⟨baseJd, .array codeExtent ByteArray.byte, jdCells, true, false⟩
  let allocCd : Allocation :=
    ⟨baseCd, .array cdExtent ByteArray.byte,
      mkByteCells e.message.data.size (fun k => (byteAt e.message.data k).toNat), false, false⟩
  let allocRd : Allocation :=
    ⟨baseRd, .array rdExtent ByteArray.byte,
      mkByteCells e.returnData.size (fun k => (byteAt e.returnData k).toNat), false, false⟩
  { heap := [(0, allocRegs), (1, allocStack), (2, allocMem), (3, allocCode),
             (4, allocJd), (5, allocCd), (6, allocRd)]
    nextId := 7
    nextAddress := endAddr }

/-- Concrete Zean `Memory.State` with `validJd` pre-populated from `e.validJumpDestinations`. -/
def mkFrameState (e : Evm .fusaka Nat) (memCap : Nat) : State :=
  mkFrameStateWithJd e memCap
    (mkByteCells e.code.size (fun k => if isValidJumpDest e.validJumpDestinations k then 1 else 0))

/-- Concrete raw initial Zean `Memory.State` for a fresh message frame: `validJd` is
    **uninitialized** (`cells := []`) so `fn_mark_jump_dests` can compute it directly. -/
def mkRawInitFrameState (m : Message .fusaka) (state : TransactionState) (substate : Substate)
    (memCap : Nat) : State :=
  mkFrameStateWithJd (startFrame m state substate m.gas) memCap []

private theorem layout_regs :
    (Ty.array regCount (.scalar (.int false 64))).layout = some ⟨80, 8⟩ := by
  decide

private theorem layout_stack :
    (Ty.array 1024 (.scalar (.int false 256))).layout = some ⟨32768, 16⟩ := by
  decide

private theorem layout_bytes (extent : Nat) :
    (Ty.array extent ByteArray.byte).layout = some ⟨extent, 1⟩ := by
  simp [Ty.layout, ByteArray.byte]

private theorem separated_lt (base1 base2 : Nat) {id1 id2 bytes1 align1 : Nat} {a1 a2 : Allocation} {l2 : Layout}
    (hid : id1 ≠ id2) (hb1 : a1.base = base1) (hb2 : a2.base = base2)
    (hl1 : a1.type.layout = some ⟨bytes1, align1⟩) (hl2 : a2.type.layout = some l2)
    (hle : base1 + bytes1 ≤ base2) :
    Memory.separated (id1, a1) (id2, a2) = true := by
  unfold Memory.separated
  rw [hl1, hl2, hb1, hb2]
  simp [hid, hle]

private theorem heapEntry_valid (base : Nat) {nextId nextAddr id bytes align : Nat} {a : Allocation}
    (hid : id < nextId) (hb : a.base = base) (hpos : 0 < base)
    (hl : a.type.layout = some ⟨bytes, align⟩)
    (halign : base % align = 0) (hbound : base + bytes ≤ nextAddr)
    (hcells : a.cells.valid a.type = true) :
    decide (id < nextId ∧ 0 < a.base) = true ∧
      (match a.type.layout with
       | none => false
       | some layout => decide (a.base % layout.alignment = 0 ∧ a.base + layout.bytes ≤ nextAddr) &&
         a.cells.valid a.type) = true := by
  rw [hl, hb]; simp [hid, hpos, halign, hbound, hcells]

private theorem state_valid_of (h : Memory.Heap) (nid naddr : Nat)
    (hlim : naddr ≤ Memory.addressLimit)
    (hall : h.all (fun (id, allocation) =>
      decide (id < nid ∧ 0 < allocation.base) &&
      match allocation.type.layout with
      | none => false
      | some layout => decide (allocation.base % layout.alignment = 0 ∧
          allocation.base + layout.bytes ≤ naddr) &&
        allocation.cells.valid allocation.type) = true)
    (hpw : h.Pairwise fun a b => Memory.separated a b = true) :
    State.valid { heap := h, nextId := nid, nextAddress := naddr } = true := by
  unfold State.valid
  simp only [Bool.and_eq_true, decide_eq_true_eq]
  exact ⟨⟨hlim, hall⟩, hpw⟩

private theorem valid_seven_allocs (t0 t1 : Ty) (memExtent codeExtent cdExtent rdExtent : Nat)
    (c0 c1 c2 c3 c4 c5 c6 : Cells)
    (ht0 : t0.layout = some ⟨80, 8⟩) (ht1 : t1.layout = some ⟨32768, 16⟩)
    (hm : 1 ≤ memExtent) (hc : 1 ≤ codeExtent) (hcd : 1 ≤ cdExtent) (hrd : 1 ≤ rdExtent)
    (hend : 32864 + memExtent + codeExtent + codeExtent + cdExtent + rdExtent ≤ Memory.addressLimit)
    (hv0 : c0.valid t0 = true)
    (hv1 : c1.valid t1 = true)
    (hv2 : c2.valid (.array memExtent ByteArray.byte) = true)
    (hv3 : c3.valid (.array codeExtent ByteArray.byte) = true)
    (hv4 : c4.valid (.array codeExtent ByteArray.byte) = true)
    (hv5 : c5.valid (.array cdExtent ByteArray.byte) = true)
    (hv6 : c6.valid (.array rdExtent ByteArray.byte) = true) :
    State.valid {
      heap := [
        (0, ⟨16, t0, c0, true, false⟩),
        (1, ⟨96, t1, c1, true, false⟩),
        (2, ⟨32864, .array memExtent ByteArray.byte, c2, true, false⟩),
        (3, ⟨32864 + memExtent, .array codeExtent ByteArray.byte, c3, false, false⟩),
        (4, ⟨32864 + memExtent + codeExtent, .array codeExtent ByteArray.byte, c4, true, false⟩),
        (5, ⟨32864 + memExtent + codeExtent + codeExtent, .array cdExtent ByteArray.byte, c5, false, false⟩),
        (6, ⟨32864 + memExtent + codeExtent + codeExtent + cdExtent, .array rdExtent ByteArray.byte, c6, false, false⟩)]
      nextId := 7
      nextAddress := 32864 + memExtent + codeExtent + codeExtent + cdExtent + rdExtent
    } = true := by
  let b2 := 32864
  let b3 := b2 + memExtent
  let b4 := b3 + codeExtent
  let b5 := b4 + codeExtent
  let b6 := b5 + cdExtent
  refine state_valid_of _ 7 _ hend ?_ ?_
  · simp only [List.all_cons, List.all_nil, Bool.and_true, Bool.and_eq_true]
    refine ⟨heapEntry_valid 16 (by omega) rfl (by omega) ht0 (by omega) (by omega) hv0,
      heapEntry_valid 96 (by omega) rfl (by omega) ht1 (by omega) (by omega) hv1,
      heapEntry_valid b2 (by omega) rfl (by omega) (layout_bytes _) (Nat.mod_one _) (by omega) hv2,
      heapEntry_valid b3 (by omega) rfl (by omega) (layout_bytes _) (Nat.mod_one _) (by omega) hv3,
      heapEntry_valid b4 (by omega) rfl (by omega) (layout_bytes _) (Nat.mod_one _) (by omega) hv4,
      heapEntry_valid b5 (by omega) rfl (by omega) (layout_bytes _) (Nat.mod_one _) (by omega) hv5,
      heapEntry_valid b6 (by omega) rfl (by omega) (layout_bytes _) (Nat.mod_one _) (by omega) hv6⟩
  · simp only [List.pairwise_cons, List.mem_cons, List.not_mem_nil,
      or_false, forall_eq_or_imp, forall_eq]
    refine ⟨⟨separated_lt 16 96 (by decide) rfl rfl ht0 ht1 (by omega),
        separated_lt 16 b2 (by decide) rfl rfl ht0 (layout_bytes _) (by omega),
        separated_lt 16 b3 (by decide) rfl rfl ht0 (layout_bytes _) (by omega),
        separated_lt 16 b4 (by decide) rfl rfl ht0 (layout_bytes _) (by omega),
        separated_lt 16 b5 (by decide) rfl rfl ht0 (layout_bytes _) (by omega),
        separated_lt 16 b6 (by decide) rfl rfl ht0 (layout_bytes _) (by omega)⟩,
      ⟨separated_lt 96 b2 (by decide) rfl rfl ht1 (layout_bytes _) (by omega),
        separated_lt 96 b3 (by decide) rfl rfl ht1 (layout_bytes _) (by omega),
        separated_lt 96 b4 (by decide) rfl rfl ht1 (layout_bytes _) (by omega),
        separated_lt 96 b5 (by decide) rfl rfl ht1 (layout_bytes _) (by omega),
        separated_lt 96 b6 (by decide) rfl rfl ht1 (layout_bytes _) (by omega)⟩,
      ⟨separated_lt b2 b3 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega),
        separated_lt b2 b4 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega),
        separated_lt b2 b5 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega),
        separated_lt b2 b6 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega)⟩,
      ⟨separated_lt b3 b4 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega),
        separated_lt b3 b5 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega),
        separated_lt b3 b6 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega)⟩,
      ⟨separated_lt b4 b5 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega),
        separated_lt b4 b6 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega)⟩,
      ⟨separated_lt b5 b6 (by decide) rfl rfl (layout_bytes _) (layout_bytes _) (by omega),
        by simp, List.Pairwise.nil⟩⟩

private theorem mkFrameStateWithJd_valid (e : Evm .fusaka Nat) (memCap : Nat) (jdCells : Cells)
    (hpc : e.pc < 2 ^ 32) (hgas : e.gas < 2 ^ 64)
    (hmemLe : e.memory.size ≤ memCap) (hcapLim : memCap ≤ 0xFFFFFF)
    (hcodeLim : e.code.size ≤ 0xFFFFFF) (hcdLim : e.message.data.size < 2 ^ 32)
    (hrdLim : e.returnData.size < 2 ^ 32)
    (hjdValid : jdCells.valid (.array (max e.code.size 1) ByteArray.byte) = true) :
    (mkFrameStateWithJd e memCap jdCells).valid = true := by
  have hsp : e.stack.val.length ≤ 1024 := e.stack.property
  have hregsV := mkRegsCells_valid (pc := e.pc) (sp := e.stack.val.length) (gas := e.gas)
    (memLen := e.memory.size) (memCap := memCap) (codeLen := e.code.size)
    (cdLen := e.message.data.size) (rdLen := e.returnData.size)
    (by omega) (by omega) hgas (by omega) (by omega) (by omega) (by omega) (by omega)
  have hstackV := mkStackCells_valid e.stack.val hsp
  have hmemV := mkByteCells_valid (n := e.memory.size) (extent := max memCap 1)
    (f := fun k => (byteAt e.memory k).toNat) (by omega) (fun k _ => (byteAt e.memory k).toBitVec.isLt)
  have hcodeV := mkByteCells_valid (n := e.code.size) (extent := max e.code.size 1)
    (f := fun k => (byteAt e.code k).toNat) (by omega) (fun k _ => (byteAt e.code k).toBitVec.isLt)
  have hcdV := mkByteCells_valid (n := e.message.data.size) (extent := max e.message.data.size 1)
    (f := fun k => (byteAt e.message.data k).toNat) (by omega) (fun k _ => (byteAt e.message.data k).toBitVec.isLt)
  have hrdV := mkByteCells_valid (n := e.returnData.size) (extent := max e.returnData.size 1)
    (f := fun k => (byteAt e.returnData k).toNat) (by omega) (fun k _ => (byteAt e.returnData k).toBitVec.isLt)
  unfold mkFrameStateWithJd
  exact valid_seven_allocs (.array regCount (.scalar (.int false 64))) (.array 1024 (.scalar (.int false 256)))
    (max memCap 1) (max e.code.size 1)
    (max e.message.data.size 1) (max e.returnData.size 1)
    _ _ _ _ _ _ _
    layout_regs layout_stack
    (by omega) (by omega) (by omega) (by omega)
    (by unfold Memory.addressLimit; omega)
    hregsV hstackV hmemV hcodeV hjdValid hcdV hrdV

private theorem load_array_byte_of_lookup {s : State} {id extent i v : Nat} {cell : Allocation}
    {w : Bool}
    (hvalid : s.valid = true)
    (hlu : s.heap.lookup id = some cell)
    (hty : cell.type = .array extent ByteArray.byte)
    (hi : i < extent)
    (hcell : Cells.lookup cell.cells i = some (u8Val v))
    (hv : v < 256) :
    Memory.load s (.pointer (.pointer w false ByteArray.byte) ⟨id, i⟩) = .ok (u8Val v) := by
  have hreg : ByteArray.Region s ⟨⟨id, 0⟩, extent⟩ false :=
    ByteArray.Region.array hlu hty (by simp) (by dsimp; omega) (by dsimp; omega)
  obtain ⟨cell', haccV, hleaf, _, hacc⟩ := ByteArray.Region.access hvalid hreg hi
  have hceq : cell' = cell := by
    have hacc2 := hacc
    unfold Memory.access at hacc2
    simp only [ByteArray.View.at, Nat.zero_add, hlu, hty, layout_bytes, Bool.false_and,
      Bool.false_eq_true, ↓reduceIte] at hacc2
    split at hacc2
    · cases hacc2
    · cases hacc2; rfl
  subst hceq
  have hhas : (u8Val v).hasType ByteArray.byte = true := u8_val_hasType hv
  simp only [Memory.load, ByteArray.byte, Ty.layout, Ty.leafLayout, ByteArray.View.at, Nat.zero_add,
    bind, Except.bind] at hacc haccV hleaf ⊢
  rw [hacc]
  simp only [Memory.readCell, Cells.read, haccV, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
    Cells.readLeaf, hleaf, ne_eq, not_true_eq_false, hcell, hhas]

private theorem load_reg_of_lookup {s : State} {id idx v : Nat} {cell : Allocation}
    (hvalid : s.valid = true)
    (hlu : s.heap.lookup id = some cell)
    (hty : cell.type = .array regCount (.scalar (.int false 64)))
    (hidx : idx < regCount)
    (hcell : Cells.lookup cell.cells (8 * idx) = some (u64Val v))
    (hv : v < 2 ^ 64) :
    Memory.load s (.pointer (.pointer true false (.scalar (.int false 64))) ⟨id, 8 * idx⟩) =
      .ok (u64Val v) := by
  obtain ⟨_, hbasePos, layout, hlay, hbaseAlign, hbound, hlim⟩ := Memory.valid_lookup s id cell hvalid hlu
  have hlayEq : layout = ⟨80, 8⟩ := by
    rw [hty, layout_regs] at hlay; cases hlay; rfl
  subst hlayEq
  dsimp only at hbaseAlign hbound
  have hchk : ¬(cell.base = 0 ∨ cell.base + 80 > Memory.addressLimit ∨
      cell.base + 8 * idx ≥ Memory.addressLimit ∨ 8 * idx + 8 > 80 ∨
      (cell.base + 8 * idx) % 8 ≠ 0) := by
    unfold regCount at hidx; omega
  have hacc : Memory.access s ⟨id, 8 * idx⟩ ⟨8, 8⟩ false = .ok cell := by
    simp only [Memory.access, hlu, hty, layout_regs, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
    exact ite_eq_right hchk
  have hmod : (8 * idx) % 8 = 0 := by omega
  have haccV : Memory.acceptsView cell.type (8 * idx) (.scalar (.int false 64)) = true := by
    rw [hty]; simp [acceptsView_array, Ty.layout, Ty.leafLayout, hmod, hidx]
  have hleaf : Memory.leafType cell.type (8 * idx) = some (.scalar (.int false 64)) := by
    rw [hty]; simp [Memory.leafType, Ty.layout, Ty.leafLayout, hmod, hidx, Ty.project]
  have hhas : (u64Val v).hasType (.scalar (.int false 64)) = true := u64_val_hasType hv
  simp only [Memory.load, Ty.layout, Ty.leafLayout, hacc, bind, Except.bind,
    Memory.readCell, Cells.read, haccV, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
    Cells.readLeaf, hleaf, ne_eq, not_true_eq_false, hcell, hhas]

private theorem load_stack_of_lookup {s : State} {id idx v : Nat} {cell : Allocation}
    (hvalid : s.valid = true)
    (hlu : s.heap.lookup id = some cell)
    (hty : cell.type = .array 1024 (.scalar (.int false 256)))
    (hidx : idx < 1024)
    (hcell : Cells.lookup cell.cells (32 * idx) = some (.scalar (.int false 256 v)))
    (hv : v < 2 ^ 256) :
    Memory.load s (.pointer (.pointer true false (.scalar (.int false 256))) ⟨id, 32 * idx⟩) =
      .ok (.scalar (.int false 256 v)) := by
  obtain ⟨_, hbasePos, layout, hlay, hbaseAlign, hbound, hlim⟩ := Memory.valid_lookup s id cell hvalid hlu
  have hlayEq : layout = ⟨32768, 16⟩ := by
    rw [hty, layout_stack] at hlay; cases hlay; rfl
  subst hlayEq
  dsimp only at hbaseAlign hbound
  have hchk : ¬(cell.base = 0 ∨ cell.base + 32768 > Memory.addressLimit ∨
      cell.base + 32 * idx ≥ Memory.addressLimit ∨ 32 * idx + 32 > 32768 ∨
      (cell.base + 32 * idx) % 16 ≠ 0) := by omega
  have hacc : Memory.access s ⟨id, 32 * idx⟩ ⟨32, 16⟩ false = .ok cell := by
    simp only [Memory.access, hlu, hty, layout_stack, Bool.false_and, Bool.false_eq_true, ↓reduceIte]
    exact ite_eq_right hchk
  have hmod : (32 * idx) % 32 = 0 := by omega
  have haccV : Memory.acceptsView cell.type (32 * idx) (.scalar (.int false 256)) = true := by
    rw [hty]; simp [acceptsView_array, Ty.layout, Ty.leafLayout, hmod, hidx]
  have hleaf : Memory.leafType cell.type (32 * idx) = some (.scalar (.int false 256)) := by
    rw [hty]; simp [Memory.leafType, Ty.layout, Ty.leafLayout, hmod, hidx, Ty.project]
  have hhas : (Value.scalar (.int false 256 v)).hasType (.scalar (.int false 256)) = true := by
    simpa [Value.hasType, Value.type, Scalar.Value.type, Value.valid] using scalar_valid_of_nat (w := 256) hv
  simp only [Memory.load, Ty.layout, Ty.leafLayout, hacc, bind, Except.bind,
    Memory.readCell, Cells.read, haccV, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
    Cells.readLeaf, hleaf, ne_eq, not_true_eq_false, hcell, hhas]

/-- **Constructive `FrameRel` Inhabitation**:
    For EVERY valid EthLib frame `e : Evm .fusaka Nat` and aligned `memCap` within the
    explicit machine-word bounds, `mkFrameState e memCap` and `mkFrameBuffers memCap`
    satisfy `FrameRel` with headroom `4096`. -/
theorem frameRel_mkFrameState (e : Evm .fusaka Nat) (memCap : Nat)
    (hrun : e.running = true) (herr : e.error = none) (hout : e.output = .empty)
    (hpc : e.pc < 2 ^ 32) (hgas : e.gas < 2 ^ 64)
    (hmemAligned : e.memory.size % 32 = 0) (hmemLe : e.memory.size ≤ memCap)
    (hcapAligned : memCap % 32 = 0) (hcapLim : memCap ≤ 0xFFFFFF)
    (hcodeLim : e.code.size ≤ 0xFFFFFF) (hcdLim : e.message.data.size < 2 ^ 32)
    (hrdLim : e.returnData.size < 2 ^ 32)
    (hjd : e.validJumpDestinations = validJumpDestinations e.code) :
    FrameRel (mkFrameState e memCap) (mkFrameBuffers memCap) e 4096 := by
  have hjdValid : (mkByteCells e.code.size (fun k =>
      if isValidJumpDest e.validJumpDestinations k then 1 else 0)).valid
      (.array (max e.code.size 1) ByteArray.byte) = true :=
    mkByteCells_valid (by omega) (fun k _ => by split <;> omega)
  have hvalid : (mkFrameState e memCap).valid = true :=
    mkFrameStateWithJd_valid e memCap _ hpc hgas hmemLe hcapLim hcodeLim hcdLim hrdLim hjdValid
  have hsp : e.stack.val.length ≤ 1024 := e.stack.property
  let st := mkFrameState e memCap
  let b := mkFrameBuffers memCap
  have hlu0 : st.heap.lookup 0 = some ⟨16, .array regCount (.scalar (.int false 64)),
      mkRegsCells e.pc e.stack.val.length e.gas e.memory.size memCap e.code.size
        e.message.data.size e.returnData.size, true, false⟩ := by
    simp [st, mkFrameState, mkFrameStateWithJd, Heap.lookup]
  have hlu1 : st.heap.lookup 1 = some ⟨96, .array 1024 (.scalar (.int false 256)),
      mkStackCells e.stack.val, true, false⟩ := by
    simp [st, mkFrameState, mkFrameStateWithJd, Heap.lookup]
  have hlu2 : st.heap.lookup 2 = some ⟨32864, .array (max memCap 1) ByteArray.byte,
      mkByteCells e.memory.size (fun k => (byteAt e.memory k).toNat), true, false⟩ := by
    simp [st, mkFrameState, mkFrameStateWithJd, Heap.lookup]
  have hlu3 : st.heap.lookup 3 = some ⟨32864 + max memCap 1, .array (max e.code.size 1) ByteArray.byte,
      mkByteCells e.code.size (fun k => (byteAt e.code k).toNat), false, false⟩ := by
    simp [st, mkFrameState, mkFrameStateWithJd, Heap.lookup]
  have hlu4 : st.heap.lookup 4 = some ⟨32864 + max memCap 1 + max e.code.size 1,
      .array (max e.code.size 1) ByteArray.byte,
      mkByteCells e.code.size (fun k => if isValidJumpDest e.validJumpDestinations k then 1 else 0),
      true, false⟩ := by
    simp [st, mkFrameState, mkFrameStateWithJd, Heap.lookup]
  have hlu5 : st.heap.lookup 5 = some ⟨32864 + max memCap 1 + max e.code.size 1 + max e.code.size 1,
      .array (max e.message.data.size 1) ByteArray.byte,
      mkByteCells e.message.data.size (fun k => (byteAt e.message.data k).toNat), false, false⟩ := by
    simp [st, mkFrameState, mkFrameStateWithJd, Heap.lookup]
  have hlu6 : st.heap.lookup 6 = some ⟨32864 + max memCap 1 + max e.code.size 1 + max e.code.size 1 +
      max e.message.data.size 1, .array (max e.returnData.size 1) ByteArray.byte,
      mkByteCells e.returnData.size (fun k => (byteAt e.returnData k).toNat), false, false⟩ := by
    simp [st, mkFrameState, mkFrameStateWithJd, Heap.lookup]
  have hregsLoad : ∀ idx v, idx < regCount → v < 2 ^ 64 →
      Cells.lookup (mkRegsCells e.pc e.stack.val.length e.gas e.memory.size memCap
        e.code.size e.message.data.size e.returnData.size) (8 * idx) = some (u64Val v) →
      Memory.load st (regPtr b idx) = .ok (u64Val v) := fun idx v hidx hv hcell => by
    simpa [regPtr, b, mkFrameBuffers] using load_reg_of_lookup hvalid hlu0 rfl hidx hcell hv
  refine {
    stateValid := hvalid
    addrPos := by unfold mkFrameState mkFrameStateWithJd; dsimp only; omega
    addrHeadroom := by unfold mkFrameState mkFrameStateWithJd Memory.addressLimit; dsimp only; omega
    running := hrun
    noError := herr
    noOutput := hout
    pcBound := hpc
    gasBound := hgas
    memAligned := hmemAligned
    memLeCap := hmemLe
    memCapAligned := hcapAligned
    memCapLimit := hcapLim
    codeBound := hcodeLim
    calldataBound := hcdLim
    returndataBound := hrdLim
    regsReg := ⟨rfl, _, hlu0, rfl, rfl⟩
    stackReg := ⟨rfl, _, hlu1, rfl, rfl⟩
    memReg := ByteArray.Region.array hlu2 rfl (fun _ => rfl) (by dsimp [mkFrameBuffers]; omega) (by dsimp [mkFrameBuffers]; omega)
    codeReg := ByteArray.Region.array hlu3 rfl (by simp) (by dsimp [mkFrameBuffers]; omega) (by dsimp [mkFrameBuffers]; omega)
    jdReg := ByteArray.Region.array hlu4 rfl (by simp) (by dsimp [mkFrameBuffers]; omega) (by dsimp [mkFrameBuffers]; omega)
    calldataReg := ByteArray.Region.array hlu5 rfl (by simp) (by dsimp [mkFrameBuffers]; omega) (by dsimp [mkFrameBuffers]; omega)
    returndataReg := ByteArray.Region.array hlu6 rfl (by simp) (by dsimp [mkFrameBuffers]; omega) (by dsimp [mkFrameBuffers]; omega)
    regsStackDisj := by simp [mkFrameBuffers]
    regsMemDisj := by simp [mkFrameBuffers]
    stackMemDisj := by simp [mkFrameBuffers]
    regsReadonlyDisj := by simp [mkFrameBuffers]
    stackReadonlyDisj := by simp [mkFrameBuffers]
    memReadonlyDisj := by simp [mkFrameBuffers]
    pcEq := hregsLoad regPc e.pc (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regPc])
    spEq := hregsLoad regSp e.stack.val.length (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regSp])
    gasEq := hregsLoad regGas e.gas (by decide) hgas (by simp [mkRegsCells, Cells.lookup, regGas])
    memLenEq := hregsLoad regMemLen e.memory.size (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regMemLen])
    memCapEq := hregsLoad regMemCap memCap (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regMemCap])
    codeLenEq := hregsLoad regCodeLen e.code.size (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regCodeLen])
    calldataLenEq := hregsLoad regCalldataLen e.message.data.size (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regCalldataLen])
    returndataLenEq := hregsLoad regReturndataLen e.returnData.size (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regReturndataLen])
    stackEq := fun i hi => by
      simpa [stackPtr, mkFrameBuffers] using
        load_stack_of_lookup hvalid hlu1 rfl (by omega) (mkStackCells_lookup e.stack.val hi) (e.stack.val[i]'hi).isLt
    memEq := fun i hi => by
      simpa [memBytePtr, mkFrameBuffers, u8Val] using
        load_array_byte_of_lookup (w := true) hvalid hlu2 rfl (by omega) (mkByteCells_lookup hi) (byteAt e.memory i).toBitVec.isLt
    jdConsistent := hjd
    codeEq := fun i hi => by
      simpa [codeBytePtr, mkFrameBuffers, u8Val] using
        load_array_byte_of_lookup (w := false) hvalid hlu3 rfl (by omega) (mkByteCells_lookup hi) (byteAt e.code i).toBitVec.isLt
    jdEq := fun i hi => by
      have h := load_array_byte_of_lookup (w := false) hvalid hlu4 rfl (by omega)
        (mkByteCells_lookup hi) (by split <;> omega)
      by_cases hj : isValidJumpDest e.validJumpDestinations i = true
      · simp only [hj, ↓reduceIte] at h ⊢
        simpa [jdBytePtr, mkFrameBuffers, u8Val, ByteArray.byte] using h
      · simp only [hj] at h ⊢
        simpa [jdBytePtr, mkFrameBuffers, u8Val, ByteArray.byte] using h
    calldataEq := fun i hi => by
      simpa [calldataBytePtr, mkFrameBuffers, u8Val] using
        load_array_byte_of_lookup (w := false) hvalid hlu5 rfl (by omega) (mkByteCells_lookup hi) (byteAt e.message.data i).toBitVec.isLt
    returndataEq := fun i hi => by
      simpa [returndataBytePtr, mkFrameBuffers, u8Val] using
        load_array_byte_of_lookup (w := false) hvalid hlu6 rfl (by omega) (mkByteCells_lookup hi) (byteAt e.returnData i).toBitVec.isLt
  }

/-- **End-to-End Frame Initialization via Actual Zean-Lifted Zig `fn_mark_jump_dests`**:
    Starts from raw bytecode in `mkRawInitFrameState` (where `validJd` is completely
    uninitialized `cells := []`), runs Guillotine's actual Zean-lifted Zig 0.17.1
    `fn_mark_jump_dests`, and establishes `FrameRel` for `EthLib.Execution.Evm.startFrame`. -/
theorem frameRel_init_via_markJumpDests (m : Message .fusaka) (state : TransactionState)
    (substate : Substate) (memCap : Nat)
    (hgas : m.gas < 2 ^ 64) (hcapAligned : memCap % 32 = 0) (hcapLim : memCap ≤ 0xFFFFFF)
    (hcodeLim : m.code.size ≤ 0xFFFFFF) (hcdLim : m.data.size < 2 ^ 32) :
    let rawSt := mkRawInitFrameState m state substate memCap
    let b := mkFrameBuffers memCap
    let codeView : ByteArray.View := ⟨b.codeAddr, m.code.size⟩
    let destsView : ByteArray.View := ⟨b.validJdAddr, m.code.size⟩
    ∃ fuel after,
      GuillotineZean.EvmLoopOps.Generated.fn_mark_jump_dests.runFuel fuel
        [codeView.pointer false true, u64Val m.code.size, destsView.pointer true true] rawSt =
        .finished (.ok (.scalar .unit)) after ∧
      FrameRel after b (startFrame m state substate m.gas) 4096 := by
  intro rawSt b codeView destsView
  let e0 := startFrame m state substate m.gas
  have hjdNil : Cells.valid [] (.array (max e0.code.size 1) ByteArray.byte) = true := by
    simp [Cells.valid]
  have hrawValid : rawSt.valid = true :=
    mkFrameStateWithJd_valid e0 memCap [] (by simp [e0, startFrame]) hgas
      (by simp [e0, startFrame]) hcapLim (by simpa [e0, startFrame] using hcodeLim)
      (by simpa [e0, startFrame] using hcdLim) (by simp [e0, startFrame]) hjdNil
  have hrawPos : 0 < rawSt.nextAddress := by
    unfold rawSt mkRawInitFrameState mkFrameStateWithJd; dsimp only; omega
  have hrawRoom : rawSt.nextAddress + 64 < Memory.addressLimit := by
    unfold rawSt mkRawInitFrameState mkFrameStateWithJd Memory.addressLimit; dsimp only
    simp only [startFrame, ByteArray.size_empty]; omega
  have hrawLu3 : rawSt.heap.lookup 3 = some ⟨32864 + max memCap 1, .array (max m.code.size 1) ByteArray.byte,
      mkByteCells m.code.size (fun k => (byteAt m.code k).toNat), false, false⟩ := by
    simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd, Heap.lookup, startFrame]
  have hrawLu4 : rawSt.heap.lookup 4 = some ⟨32864 + max memCap 1 + max m.code.size 1,
      .array (max m.code.size 1) ByteArray.byte, [], true, false⟩ := by
    simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd, Heap.lookup, startFrame]
  have hcodeReg : ByteArray.Region rawSt codeView false :=
    ByteArray.Region.array hrawLu3 rfl (by simp) (by dsimp [codeView, b, mkFrameBuffers]; omega)
      (by dsimp [codeView, b, mkFrameBuffers]; omega)
  have hdestsReg : ByteArray.Region rawSt destsView true :=
    ByteArray.Region.array hrawLu4 rfl (fun _ => rfl) (by dsimp [destsView, b, mkFrameBuffers]; omega)
      (by dsimp [destsView, b, mkFrameBuffers]; omega)
  have hcodeRep : ByteArray.Represents rawSt codeView (fun k => (byteAt m.code k).toBitVec) := by
    intro k hk
    have hk' : k < m.code.size := hk
    have hload := load_array_byte_of_lookup (w := false) hrawValid hrawLu3 rfl (by omega)
      (mkByteCells_lookup (n := m.code.size) (f := fun j => (byteAt m.code j).toNat) hk')
      (byteAt m.code k).toBitVec.isLt
    simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.number, u8Val, codeView, b, mkFrameBuffers] using hload
  obtain ⟨fuel, after, hrun, hvalA, hnaA, hdestsRegA, _, hdestsRepA, hpresA⟩ :=
    GuillotineEthLib.JumpDestLoop.mark_jump_dests_eq_ethlib rawSt codeView destsView m.code
      hrawValid hrawPos hrawRoom hcodeReg hdestsReg rfl rfl (by omega)
      (.inl (by simp [codeView, destsView, b, mkFrameBuffers])) hcodeRep
  have hlu0 : after.heap.lookup 0 = some ⟨16, .array regCount (.scalar (.int false 64)),
      mkRegsCells 0 0 m.gas 0 memCap m.code.size m.data.size 0, true, false⟩ := by
    rw [hpresA 0 (by simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd])
      (by simp [destsView, b, mkFrameBuffers])]
    simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd, Heap.lookup, startFrame, Stack.empty]
  have hlu1 : after.heap.lookup 1 = some ⟨96, .array 1024 (.scalar (.int false 256)),
      mkStackCells [], true, false⟩ := by
    rw [hpresA 1 (by simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd])
      (by simp [destsView, b, mkFrameBuffers])]
    simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd, Heap.lookup, startFrame, Stack.empty]
  have hlu2 : after.heap.lookup 2 = some ⟨32864, .array (max memCap 1) ByteArray.byte,
      mkByteCells 0 (fun k => (byteAt ByteArray.empty k).toNat), true, false⟩ := by
    rw [hpresA 2 (by simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd])
      (by simp [destsView, b, mkFrameBuffers])]
    simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd, Heap.lookup, startFrame]
  have hlu3 : after.heap.lookup 3 = some ⟨32864 + max memCap 1, .array (max m.code.size 1) ByteArray.byte,
      mkByteCells m.code.size (fun k => (byteAt m.code k).toNat), false, false⟩ := by
    rw [hpresA 3 (by simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd])
      (by simp [destsView, b, mkFrameBuffers])]; exact hrawLu3
  have hlu5 : after.heap.lookup 5 = some ⟨32864 + max memCap 1 + max m.code.size 1 + max m.code.size 1,
      .array (max m.data.size 1) ByteArray.byte,
      mkByteCells m.data.size (fun k => (byteAt m.data k).toNat), false, false⟩ := by
    rw [hpresA 5 (by simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd])
      (by simp [destsView, b, mkFrameBuffers])]
    simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd, Heap.lookup, startFrame]
  have hlu6 : after.heap.lookup 6 = some ⟨32864 + max memCap 1 + max m.code.size 1 + max m.code.size 1 +
      max m.data.size 1, .array 1 ByteArray.byte,
      mkByteCells 0 (fun k => (byteAt ByteArray.empty k).toNat), false, false⟩ := by
    rw [hpresA 6 (by simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd])
      (by simp [destsView, b, mkFrameBuffers])]
    simp [rawSt, mkRawInitFrameState, mkFrameStateWithJd, Heap.lookup, startFrame]
  have hafterPos : 0 < after.nextAddress := by
    obtain ⟨_, _, _, _, _, hbound, _⟩ := Memory.valid_lookup after 0 _ hvalA hlu0
    omega
  have hafterHeadroom : after.nextAddress + 4096 < Memory.addressLimit := by
    dsimp only [rawSt, mkRawInitFrameState, mkFrameStateWithJd] at hnaA
    simp only [startFrame, ByteArray.size_empty] at hnaA
    unfold Memory.addressLimit
    omega
  have hregsLoad : ∀ idx v, idx < regCount → v < 2 ^ 64 →
      Cells.lookup (mkRegsCells 0 0 m.gas 0 memCap m.code.size m.data.size 0) (8 * idx) = some (u64Val v) →
      Memory.load after (regPtr b idx) = .ok (u64Val v) := fun idx v hidx hv hcell => by
    simpa [regPtr, b, mkFrameBuffers] using load_reg_of_lookup hvalA hlu0 rfl hidx hcell hv
  refine ⟨fuel, after, hrun, {
    stateValid := hvalA
    addrPos := hafterPos
    addrHeadroom := hafterHeadroom
    running := rfl
    noError := rfl
    noOutput := rfl
    pcBound := by simp [startFrame]
    gasBound := hgas
    memAligned := by simp [startFrame]
    memLeCap := by simp [startFrame]
    memCapAligned := hcapAligned
    memCapLimit := hcapLim
    codeBound := hcodeLim
    calldataBound := hcdLim
    returndataBound := by simp [startFrame]
    regsReg := ⟨rfl, _, hlu0, rfl, rfl⟩
    stackReg := ⟨rfl, _, hlu1, rfl, rfl⟩
    memReg := ByteArray.Region.array hlu2 rfl (fun _ => rfl) (by dsimp [b, mkFrameBuffers]; omega)
      (by dsimp [b, mkFrameBuffers]; omega)
    codeReg := ByteArray.Region.array hlu3 rfl (by simp) (by dsimp [b, mkFrameBuffers]; omega)
      (by dsimp [b, mkFrameBuffers, startFrame]; omega)
    jdReg := ByteArray.Region.readable hdestsRegA
    calldataReg := ByteArray.Region.array hlu5 rfl (by simp) (by dsimp [b, mkFrameBuffers]; omega)
      (by dsimp [b, mkFrameBuffers, startFrame]; omega)
    returndataReg := ByteArray.Region.array hlu6 rfl (by simp) (by dsimp [b, mkFrameBuffers]; omega)
      (by simp [b, mkFrameBuffers, startFrame])
    regsStackDisj := by simp [b, mkFrameBuffers]
    regsMemDisj := by simp [b, mkFrameBuffers]
    stackMemDisj := by simp [b, mkFrameBuffers]
    regsReadonlyDisj := by simp [b, mkFrameBuffers]
    stackReadonlyDisj := by simp [b, mkFrameBuffers]
    memReadonlyDisj := by simp [b, mkFrameBuffers]
    pcEq := hregsLoad regPc 0 (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regPc])
    spEq := hregsLoad regSp 0 (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regSp])
    gasEq := hregsLoad regGas m.gas (by decide) hgas (by simp [mkRegsCells, Cells.lookup, regGas])
    memLenEq := hregsLoad regMemLen 0 (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regMemLen])
    memCapEq := hregsLoad regMemCap memCap (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regMemCap])
    codeLenEq := hregsLoad regCodeLen m.code.size (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regCodeLen])
    calldataLenEq := hregsLoad regCalldataLen m.data.size (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regCalldataLen])
    returndataLenEq := hregsLoad regReturndataLen 0 (by decide) (by omega) (by simp [mkRegsCells, Cells.lookup, regReturndataLen])
    stackEq := fun i hi => by simp [startFrame, Stack.empty] at hi
    memEq := fun i hi => by simp [startFrame] at hi
    jdConsistent := rfl
    codeEq := fun i hi => by
      simpa [codeBytePtr, b, mkFrameBuffers, u8Val, startFrame] using
        load_array_byte_of_lookup (w := false) hvalA hlu3 rfl (by simp [startFrame] at hi; omega)
          (mkByteCells_lookup (by simpa [startFrame] using hi)) (byteAt m.code i).toBitVec.isLt
    jdEq := fun i hi => by
      have h := hdestsRepA i hi
      simp only [ByteArray.View.pointer, ByteArray.View.at, ByteArray.number, destsView, b, mkFrameBuffers,
        Nat.zero_add, startFrame] at h ⊢
      by_cases hj : isValidJumpDest (validJumpDestinations m.code) i = true
      · simp only [hj, ↓reduceIte] at h ⊢
        simpa [jdBytePtr, mkFrameBuffers, ByteArray.byte] using h
      · simp only [hj] at h ⊢
        simpa [jdBytePtr, mkFrameBuffers, ByteArray.byte] using h
    calldataEq := fun i hi => by
      simpa [calldataBytePtr, b, mkFrameBuffers, u8Val, startFrame] using
        load_array_byte_of_lookup (w := false) hvalA hlu5 rfl (by simp [startFrame] at hi; omega)
          (mkByteCells_lookup (by simpa [startFrame] using hi)) (byteAt m.data i).toBitVec.isLt
    returndataEq := fun i hi => by simp [startFrame] at hi
  }⟩

/-! ## 3. Constructive Frame Reconstruction (`reconstructEvm`) & Reference Host (`refHostStep`) -/

/-- Minimal concrete host state carrying only the 3 host-owned EVM fields
    `(message, state, substate)`. -/
abbrev RefHostState := Message .fusaka × TransactionState × Substate

/-- Local world relation matching `RefHostState` to the 3 host-owned fields of `Evm`. -/
def RefWorldRel (h : RefHostState) (e : Evm .fusaka Nat) : Prop :=
  h.1 = e.message ∧ h.2.1 = e.state ∧ h.2.2 = e.substate

theorem refWorldRel_local : WorldRelLocal RefWorldRel := by
  intro h e1 e2 hw hhf
  exact ⟨hw.1.trans hhf.messageEq, hw.2.1.trans hhf.stateEq, hw.2.2.trans hhf.substateEq⟩

private def readU64 (st : State) (p : Value) : Nat :=
  match Memory.load st p with
  | .ok (.scalar (.int false 64 n)) => n.toNat
  | _ => 0

private def readU256 (st : State) (p : Value) : U256 :=
  match Memory.load st p with
  | .ok (.scalar (.int false 256 n)) => BitVec.ofNat 256 n.toNat
  | _ => 0

private def readU8 (st : State) (p : Value) : UInt8 :=
  match Memory.load st p with
  | .ok (.scalar (.int false 8 n)) => UInt8.ofNat n.toNat
  | _ => 0

private def readByteArray (st : State) (mkPtr : Nat → Value) (len : Nat) : ByteArray :=
  ByteArray.mk (Array.ofFn (fun i : Fin len => readU8 st (mkPtr i.val)))

private def readStack (st : State) (b : FrameBuffers) (sp : Nat) : Stack :=
  let n := min sp STACK_LIMIT
  ⟨(List.range n).map (fun i => readU256 st (stackPtr b (n - 1 - i))),
   by simp [n, Nat.min_le_right]⟩

/-- Constructively reconstruct an `EthLib.Execution.Evm.Evm .fusaka Nat` directly from
    concrete Zean memory `(st, b)` and host state `h` (ZERO choice operators). -/
def reconstructEvm (st : State) (b : FrameBuffers) (h : RefHostState) : Evm .fusaka Nat :=
  let pc := readU64 st (regPtr b regPc)
  let sp := readU64 st (regPtr b regSp)
  let gas := readU64 st (regPtr b regGas)
  let memLen := readU64 st (regPtr b regMemLen)
  let codeLen := readU64 st (regPtr b regCodeLen)
  let rdLen := readU64 st (regPtr b regReturndataLen)
  let code := readByteArray st (codeBytePtr b) codeLen
  { pc := pc
    stack := readStack st b sp
    memory := readByteArray st (memBytePtr b) memLen
    code := code
    validJumpDestinations := validJumpDestinations code
    gas := gas
    running := true
    message := h.1
    output := .empty
    returnData := readByteArray st (returndataBytePtr b) rdLen
    state := h.2.1
    substate := h.2.2
    error := none }

private theorem readByteArray_eq {st : State} {mkPtr : Nat → Value} {arr : ByteArray}
    (hload : ∀ i (_hi : i < arr.size),
      Memory.load st (mkPtr i) = .ok (.scalar (.int false 8 (byteAt arr i).toNat))) :
    readByteArray st mkPtr arr.size = arr := by
  apply ByteArray.ext
  apply Array.ext
  · change (Array.ofFn (fun i : Fin arr.size => readU8 st (mkPtr i.val))).size = arr.data.size
    rw [Array.size_ofFn]; rfl
  · intro i hi1 hi2
    have hi : i < arr.size := hi2
    simp only [readByteArray, Array.getElem_ofFn, readU8, hload i hi, Int.toNat_natCast]
    have hba : byteAt arr i = arr.data[i]'hi2 := by
      simp only [byteAt, ByteArray.size, hi2, ↓reduceDIte]; rfl
    rw [hba]
    apply UInt8.eq_of_toBitVec_eq
    simp

private theorem readStack_eq {st : State} {b : FrameBuffers} {stk : Stack}
    (hload : ∀ i (hi : i < stk.val.length),
      Memory.load st (stackPtr b (stk.val.length - 1 - i)) =
        .ok (.scalar (.int false 256 (stk.val[i]'hi).toNat))) :
    readStack st b stk.val.length = stk := by
  apply Subtype.ext
  have hmin : min stk.val.length STACK_LIMIT = stk.val.length := Nat.min_eq_left stk.property
  dsimp only [readStack]
  rw [hmin]
  apply List.ext_getElem
  · simp
  · intro i hi1 hi2
    simp only [List.getElem_map, List.getElem_range, readU256, hload i hi2, Int.toNat_natCast]
    simp [BitVec.ofNat_toNat]

theorem reconstructEvm_eq {st : State} {b : FrameBuffers} {h : RefHostState}
    {e : Evm .fusaka Nat} (hrel : FrameRel st b e 4096) (hworld : RefWorldRel h e) :
    reconstructEvm st b h = e := by
  have hpc : readU64 st (regPtr b regPc) = e.pc := by simp [readU64, hrel.pcEq]
  have hsp : readU64 st (regPtr b regSp) = e.stack.val.length := by simp [readU64, hrel.spEq]
  have hgas : readU64 st (regPtr b regGas) = e.gas := by simp [readU64, hrel.gasEq]
  have hml : readU64 st (regPtr b regMemLen) = e.memory.size := by simp [readU64, hrel.memLenEq]
  have hcl : readU64 st (regPtr b regCodeLen) = e.code.size := by simp [readU64, hrel.codeLenEq]
  have hrd : readU64 st (regPtr b regReturndataLen) = e.returnData.size := by
    simp [readU64, hrel.returndataLenEq]
  have hcode : readByteArray st (codeBytePtr b) e.code.size = e.code := readByteArray_eq hrel.codeEq
  have hmem : readByteArray st (memBytePtr b) e.memory.size = e.memory := readByteArray_eq hrel.memEq
  have hrdArr : readByteArray st (returndataBytePtr b) e.returnData.size = e.returnData :=
    readByteArray_eq hrel.returndataEq
  have hstk : readStack st b e.stack.val.length = e.stack := readStack_eq hrel.stackEq
  rcases e with ⟨pc, stk, mem, code, vjd, gas, run, msg, out, rd, stx, sub, err⟩
  rcases hworld with ⟨hm, hstx, hsub⟩
  have hrun := hrel.running
  have herr := hrel.noError
  have hout := hrel.noOutput
  have hjd := hrel.jdConsistent
  dsimp only at hpc hsp hgas hml hcl hrd hcode hmem hrdArr hstk hm hstx hsub hrun herr hout hjd
  unfold reconstructEvm
  simp only [hpc, hsp, hgas, hml, hcl, hrd, hcode, hmem, hrdArr, hstk, hm, hstx, hsub,
    hrun, herr, hout, hjd]

/-- Constructive concrete reference host handler parameterized by `runChild`. -/
def refHostStep {bound : Nat} (runChild : MessageRunner .fusaka Nat bound) :
    ConcreteHostStep RefHostState :=
  fun st b h =>
    let e := reconstructEvm st b h
    if hwithin : GasMeter.gasHeld e.gas ≤ bound then
      match EthLibHostSingleStep runChild e hwithin with
      | .error _ => .halted .aborted
      | .ok e' =>
        let h' : RefHostState := (e'.message, e'.state, e'.substate)
        if e'.running then
          .cont (mkFrameState e' b.memCap) (mkFrameBuffers b.memCap) h'
        else
          match e'.error with
          | none => .halted (.returned e'.gas e'.output h')
          | some .revert => .halted (.reverted e'.gas e'.output h')
          | some _ => .halted (.exceptional h')
    else .halted .aborted

/-! ## 4. Universal Host Frame-Bound Preservation & Constructive Inhabitation (All 37 Host Opcodes) -/

private theorem except_map_ok_iff {α β : Type} {f : α → β} {x : Except EvmError α} {b : β} :
    (f <$> x) = .ok b ↔ ∃ a, x = .ok a ∧ f a = b := by
  cases x <;> simp [Functor.map, Except.map]

private theorem except_map_error_iff {α β : Type} {f : α → β} {x : Except EvmError α} {err : EvmError} :
    (f <$> x) = .error err ↔ x = .error err := by
  cases x <;> simp [Functor.map, Except.map]

private theorem except_bind_error_iff {α β : Type} {x : Except EvmError α}
    {f : α → Except EvmError β} {err : EvmError} :
    (x >>= f) = .error err ↔ x = .error err ∨ ∃ a, x = .ok a ∧ f a = .error err := by
  cases x <;> simp [bind, Except.bind]

private theorem except_mapError_ne_revert {ε α : Type} {f : ε → EvmError} {x : Except ε α}
    {err : EvmError} (hf : ∀ e, f e ≠ .revert) (h : x.mapError f = .error err) : err ≠ .revert := by
  cases x <;> simp [Except.mapError] at h; subst h; exact hf _

/-- Structural invariants preserved across any continuing or halting host opcode step. -/
private structure HostStepBounds (e e' : Evm .fusaka Nat) : Prop where
  contInv : e'.running = true →
    e'.error = none ∧ e'.output = .empty ∧ e'.pc = e.pc + 1 ∧
    e'.code = e.code ∧ e'.validJumpDestinations = e.validJumpDestinations ∧
    e'.message = e.message ∧ e'.returnData.size < 2 ^ 32
  haltInv : e'.running = false →
    e'.error = none ∨ e'.error = some .revert ∨
      (∃ err, e'.error = some err ∧ err ≠ .revert ∧ e'.gas = 0 ∧ e'.output = .empty)

private theorem hostStepBounds_exceptionalHalt (e e1 : Evm .fusaka Nat) {err : EvmError}
    (hne : err ≠ .revert) : HostStepBounds e (exceptionalHalt e1 err) := by
  refine ⟨fun h => by simp [exceptionalHalt] at h, fun _ => .inr (.inr ⟨err, rfl, hne, rfl, rfl⟩)⟩

/-- Helper invariant for intermediate EthLib state updates before `EthLib.Execution.Evm.advance`. -/
private structure PreAdvanceInv (e e' : Evm .fusaka Nat) : Prop where
  running : e'.running = true
  error : e'.error = none
  output : e'.output = .empty
  pc : e'.pc = e.pc
  code : e'.code = e.code
  vjd : e'.validJumpDestinations = e.validJumpDestinations
  msg : e'.message = e.message
  rd : e'.returnData.size < 2 ^ 32

private theorem PreAdvanceInv.toAdvance {e e' : Evm .fusaka Nat} (h : PreAdvanceInv e e') :
    HostStepBounds e (EthLib.Execution.Evm.advance e') := by
  refine ⟨fun _ => ⟨h.error, h.output, by simp [EthLib.Execution.Evm.advance, h.pc], h.code, h.vjd, h.msg, h.rd⟩,
    fun hr => by simp [EthLib.Execution.Evm.advance, h.running] at hr⟩

private theorem PreAdvanceInv.of_popWord {e e1 e2 : Evm .fusaka Nat} {w : U256}
    (h : PreAdvanceInv e e1) (hpop : popWord e1 = .ok (w, e2)) : PreAdvanceInv e e2 := by
  unfold popWord at hpop
  obtain ⟨⟨_, _⟩, -, hEq⟩ := except_map_ok_iff.mp hpop
  cases hEq
  exact ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_popTopics {e : Evm .fusaka Nat} :
    ∀ {n : Nat} {e1 e2 : Evm .fusaka Nat} {ts : List Hash32},
      PreAdvanceInv e e1 → popTopics e1 n = .ok (ts, e2) → PreAdvanceInv e e2
  | 0, _, _, _, h, hp => by cases hp; exact h
  | k + 1, _, _, _, h, hp => by
    unfold popTopics at hp
    obtain ⟨⟨_, eMid⟩, h1, h2⟩ := EthLib.Base.bind_ok_iff.mp hp
    obtain ⟨⟨_, eMid2⟩, h3, h4⟩ := except_map_ok_iff.mp h2
    cases h4
    exact PreAdvanceInv.of_popTopics (h.of_popWord h1) h3

private theorem PreAdvanceInv.of_pushWord {e e1 e2 : Evm .fusaka Nat} {w : U256}
    (h : PreAdvanceInv e e1) (hpush : pushWord e1 w = .ok e2) : PreAdvanceInv e e2 := by
  unfold pushWord at hpush
  obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp hpush
  cases hEq
  exact ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_chargeGas {e e1 e2 : Evm .fusaka Nat} {c : Nat}
    (h : PreAdvanceInv e e1) (hc : chargeGas e1 c = .ok e2) : PreAdvanceInv e e2 := by
  unfold chargeGas at hc
  obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp hc
  cases hEq
  exact ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_chargeStateGas {e e1 e2 : Evm .fusaka Nat} {c : Nat}
    (h : PreAdvanceInv e e1) (hc : chargeStateGas e1 c = .ok e2) : PreAdvanceInv e e2 := by
  unfold chargeStateGas at hc
  obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp hc
  cases hEq
  exact ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_chargeGasAndMemory {e e1 e2 : Evm .fusaka Nat} {c : Nat}
    {rs : List (U256 × U256)} (h : PreAdvanceInv e e1)
    (hc : chargeGasAndMemory e1 c rs = .ok e2) : PreAdvanceInv e e2 := by
  unfold chargeGasAndMemory at hc
  obtain ⟨eMid, h1, hEq⟩ := except_map_ok_iff.mp hc
  cases hEq
  have hm := h.of_chargeGas h1
  exact ⟨hm.running, hm.error, hm.output, hm.pc, hm.code, hm.vjd, hm.msg, hm.rd⟩

private theorem PreAdvanceInv.of_accessAddress {e e1 : Evm .fusaka Nat} {a : EthLib.Base.Address}
    (h : PreAdvanceInv e e1) : PreAdvanceInv e (accessAddress e1 a).2 := by
  unfold accessAddress
  split <;> exact ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_accessStorageKey {e e1 : Evm .fusaka Nat} {a : EthLib.Base.Address}
    {k : Bytes32} (h : PreAdvanceInv e e1) : PreAdvanceInv e (accessStorageKey e1 a k).2 := by
  unfold accessStorageKey
  split <;> exact ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_recordAccountRead {e e1 : Evm .fusaka Nat} {a : EthLib.Base.Address}
    (h : PreAdvanceInv e e1) : PreAdvanceInv e (recordAccountRead e1 a) :=
  ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_recordStorageRead {e e1 : Evm .fusaka Nat} {a : EthLib.Base.Address}
    {k : Bytes32} (h : PreAdvanceInv e e1) : PreAdvanceInv e (recordStorageRead e1 a k) :=
  ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_refillStateGas {e e1 : Evm .fusaka Nat} {c : Nat}
    (h : PreAdvanceInv e e1) : PreAdvanceInv e (refillStateGas e1 c) :=
  ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_readFrame {e e1 e2 : Evm .fusaka Nat} {c : Nat}
    {f : Evm .fusaka Nat → U256} (h : PreAdvanceInv e e1)
    (hr : readFrame c f e1 = .ok e2) : HostStepBounds e e2 := by
  unfold readFrame at hr
  obtain ⟨eM1, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
  obtain ⟨eM2, h2, hEq⟩ := except_map_ok_iff.mp hr
  cases hEq
  exact ((h.of_chargeGas h1).of_pushWord h2).toAdvance

private theorem PreAdvanceInv.of_skipCall {e e1 e2 : Evm .fusaka Nat} {g r : Nat}
    (h : PreAdvanceInv e e1) (hs : skipCall e1 g r = .ok e2) : HostStepBounds e e2 := by
  unfold skipCall at hs
  obtain ⟨eM, h1, hEq⟩ := except_map_ok_iff.mp hs
  cases hEq
  have h0 : PreAdvanceInv e { e1 with gas := GasMeter.credit e1.gas g r, returnData := .empty } :=
    ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, by simp⟩
  exact (h0.of_pushWord h1).toAdvance

private theorem PreAdvanceInv.of_incorporateChild {e caller child : Evm .fusaka Nat}
    (h : PreAdvanceInv e caller) : PreAdvanceInv e (incorporateChild .fusaka caller child) := by
  unfold incorporateChild
  split <;> exact ⟨h.running, h.error, h.output, h.pc, h.code, h.vjd, h.msg, h.rd⟩

private theorem PreAdvanceInv.of_popCallOperands {e e1 e2 : Evm .fusaka Nat} {kind : CallKind}
    {ops : CallOperands} (h : PreAdvanceInv e e1)
    (hp : popCallOperands kind e1 = .ok (ops, e2)) : PreAdvanceInv e e2 := by
  unfold popCallOperands at hp
  obtain ⟨⟨_, eA⟩, h1, hp⟩ := EthLib.Base.bind_ok_iff.mp hp
  obtain ⟨⟨_, eB⟩, h2, hp⟩ := EthLib.Base.bind_ok_iff.mp hp
  obtain ⟨⟨_, eC⟩, h3, hp⟩ := EthLib.Base.bind_ok_iff.mp hp
  obtain ⟨⟨_, eD⟩, h4, hp⟩ := EthLib.Base.bind_ok_iff.mp hp
  obtain ⟨⟨_, eE⟩, h5, hp⟩ := EthLib.Base.bind_ok_iff.mp hp
  obtain ⟨⟨_, eF⟩, h6, hp⟩ := EthLib.Base.bind_ok_iff.mp hp
  obtain ⟨⟨_, eG⟩, h7, hEq⟩ := except_map_ok_iff.mp hp
  cases hEq
  have hC : PreAdvanceInv e eC := by
    unfold popCallValue at h3
    split at h3
    · exact ((h.of_popWord h1).of_popWord h2).of_popWord h3
    · cases h3; exact (h.of_popWord h1).of_popWord h2
  exact (((hC.of_popWord h4).of_popWord h5).of_popWord h6).of_popWord h7

private theorem PreAdvanceInv.of_accessDelegation {e e1 e2 : Evm .fusaka Nat} {a : EthLib.Base.Address}
    {known : Nat} {callee : Callee} (h : PreAdvanceInv e e1)
    (hd : accessDelegation e1 a known = .ok (callee, e2)) : PreAdvanceInv e e2 := by
  unfold accessDelegation at hd
  obtain ⟨_, -, hd⟩ := EthLib.Base.bind_ok_iff.mp hd
  dsimp only at hd
  split at hd
  · obtain ⟨_, -, hd⟩ := EthLib.Base.bind_ok_iff.mp hd
    obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp hd
    cases hEq
    exact h.of_accessAddress.of_recordAccountRead
  · cases hd; exact h

/-- No error returned directly by `EthLib.Execution.Evm.step .fusaka` is `.revert`
    (since `REVERT` returns `.ok (.next { ..., error := some .revert })`, never `.error .revert`). -/
private theorem except_ne_revert_of_chargeGas {e : Evm .fusaka Nat} {c : Nat} {err : EvmError}
    (h : chargeGas e c = .error err) : err ≠ .revert := by
  unfold chargeGas at h
  have := LawfulGasMeter.charge_error (except_map_error_iff.mp h)
  subst this; decide

private theorem except_ne_revert_of_chargeStateGas {e : Evm .fusaka Nat} {c : Nat} {err : EvmError}
    (h : chargeStateGas e c = .error err) : err ≠ .revert := by
  unfold chargeStateGas at h
  have := LawfulGasMeter.chargeState_error (except_map_error_iff.mp h)
  subst this; decide

private theorem except_ne_revert_of_popWord {e : Evm .fusaka Nat} {err : EvmError}
    (h : popWord e = .error err) : err ≠ .revert := by
  unfold popWord at h
  have hp := except_map_error_iff.mp h
  rcases e with ⟨_, ⟨xs, hx⟩, _, _, _, _, _, _, _, _, _, _, _⟩
  cases xs <;> simp [Stack.pop] at hp
  subst hp; decide

private theorem except_ne_revert_of_pushWord {e : Evm .fusaka Nat} {w : U256} {err : EvmError}
    (h : pushWord e w = .error err) : err ≠ .revert := by
  unfold pushWord at h
  have hp := except_map_error_iff.mp h
  unfold Stack.push at hp
  split at hp <;> cases hp; decide

private theorem except_ne_revert_of_checkGas {e : Evm .fusaka Nat} {c : Nat} {err : EvmError}
    (h : checkGas e c = .error err) : err ≠ .revert := by
  unfold checkGas at h
  split at h <;> cases h; decide

private theorem except_ne_revert_of_chargeGasAndMemory {e : Evm .fusaka Nat} {c : Nat}
    {rs : List (U256 × U256)} {err : EvmError}
    (h : chargeGasAndMemory e c rs = .error err) : err ≠ .revert := by
  unfold chargeGasAndMemory at h
  exact except_ne_revert_of_chargeGas (except_map_error_iff.mp h)

private theorem except_ne_revert_of_accountCode {e : Evm .fusaka Nat} {a : EthLib.Base.Address}
    {err : EvmError} (h : accountCode e a = .error err) : err ≠ .revert := by
  unfold accountCode at h
  cases hc : e.state.getCode (e.state.getAccount a).codeHash with
  | ok _ => simp [hc, Except.mapError] at h
  | error _ => simp [hc, Except.mapError] at h; subst h; intro hc2; cases hc2

private theorem except_ne_revert_of_popTopics {e : Evm .fusaka Nat} :
    ∀ {n : Nat} {err : EvmError}, popTopics e n = .error err → err ≠ .revert
  | 0, _, h => by cases h
  | k + 1, _, h => by
    unfold popTopics at h
    rcases except_bind_error_iff.mp h with h1 | ⟨p, -, h2⟩
    · exact except_ne_revert_of_popWord h1
    · exact except_ne_revert_of_popTopics (except_map_error_iff.mp h2)

private theorem except_ne_revert_of_readFrame {e : Evm .fusaka Nat} {c : Nat}
    {f : Evm .fusaka Nat → U256} {err : EvmError}
    (h : readFrame c f e = .error err) : err ≠ .revert := by
  unfold readFrame at h
  rcases except_bind_error_iff.mp h with h1 | ⟨e1, -, h2⟩
  · exact except_ne_revert_of_chargeGas h1
  · exact except_ne_revert_of_pushWord (except_map_error_iff.mp h2)

private theorem except_ne_revert_of_skipCall {e : Evm .fusaka Nat} {g r : Nat} {err : EvmError}
    (h : skipCall e g r = .error err) : err ≠ .revert := by
  unfold skipCall at h
  exact except_ne_revert_of_pushWord (except_map_error_iff.mp h)

private theorem except_ne_revert_of_popCallOperands {e : Evm .fusaka Nat} {kind : CallKind}
    {err : EvmError} (h : popCallOperands kind e = .error err) : err ≠ .revert := by
  unfold popCallOperands at h
  rcases except_bind_error_iff.mp h with h1 | ⟨p1, -, h⟩
  · exact except_ne_revert_of_popWord h1
  rcases except_bind_error_iff.mp h with h2 | ⟨p2, -, h⟩
  · exact except_ne_revert_of_popWord h2
  rcases except_bind_error_iff.mp h with h3 | ⟨p3, -, h⟩
  · unfold popCallValue at h3; split at h3
    · exact except_ne_revert_of_popWord h3
    · cases h3
  rcases except_bind_error_iff.mp h with h4 | ⟨p4, -, h⟩
  · exact except_ne_revert_of_popWord h4
  rcases except_bind_error_iff.mp h with h5 | ⟨p5, -, h⟩
  · exact except_ne_revert_of_popWord h5
  rcases except_bind_error_iff.mp h with h6 | ⟨p6, -, h⟩
  · exact except_ne_revert_of_popWord h6
  exact except_ne_revert_of_popWord (except_map_error_iff.mp h)

private theorem except_ne_revert_of_accessDelegation {e : Evm .fusaka Nat} {a : EthLib.Base.Address}
    {known : Nat} {err : EvmError} (h : accessDelegation e a known = .error err) : err ≠ .revert := by
  unfold accessDelegation at h
  rcases except_bind_error_iff.mp h with h1 | ⟨code, -, h⟩
  · exact except_ne_revert_of_accountCode h1
  dsimp only at h
  split at h
  · rcases except_bind_error_iff.mp h with h2 | ⟨_, -, h⟩
    · exact except_ne_revert_of_checkGas h2
    exact except_ne_revert_of_accountCode (except_map_error_iff.mp h)
  · cases h

private theorem PreAdvanceInv.of_payCall {e e1 e2 : Evm .fusaka Nat} {kind : CallKind}
    {call : CallOperands} {mc eg na subCall : Nat} (h : PreAdvanceInv e e1)
    (hp : payCall kind call mc eg na e1 = .ok (subCall, e2)) : PreAdvanceInv e e2 := by
  unfold payCall at hp
  simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hp
  obtain ⟨e3, h1, hEq⟩ := except_map_ok_iff.mp hp
  cases hEq
  exact h.of_chargeGas h1

private theorem except_ne_revert_of_payCall {e : Evm .fusaka Nat} {kind : CallKind}
    {call : CallOperands} {mc eg na : Nat} {err : EvmError}
    (h : payCall kind call mc eg na e = .error err) : err ≠ .revert := by
  unfold payCall at h
  simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at h
  exact except_ne_revert_of_chargeGas (except_map_error_iff.mp h)

private theorem keepReads_eq_ok_ne_revert {α : Type} {evm : Evm .fusaka Nat}
    {halted : Evm .fusaka Nat → α} {rest : Except EvmError α} {result : α}
    (h : keepReads evm halted rest = .ok result)
    (hne : ∀ err, rest = .error err → err ≠ .revert) :
    rest = .ok result ∨ ∃ err, result = halted (exceptionalHalt evm err) ∧ err ≠ .revert := by
  unfold keepReads at h
  cases hr : rest with
  | error err =>
    rw [hr] at h
    by_cases hab : err.aborts
    · simp [hab] at h
    · simp [hab] at h
      exact .inr ⟨err, h.symm, hne err hr⟩
  | ok res =>
    rw [hr] at h; cases h; exact .inl rfl

private theorem keepReads_eq_error_ne_revert {α : Type} {evm : Evm .fusaka Nat}
    {halted : Evm .fusaka Nat → α} {rest : Except EvmError α} {err : EvmError}
    (h : keepReads evm halted rest = .error err)
    (hne : ∀ e, rest = .error e → e ≠ .revert) : err ≠ .revert := by
  unfold keepReads at h
  cases hr : rest with
  | error e1 =>
    rw [hr] at h
    by_cases hab : e1.aborts
    · simp [hab] at h; subst h; exact hne e1 hr
    · simp [hab] at h
  | ok _ => rw [hr] at h; cases h

/-- Unified non-revert-error + frame-bound soundness contract for a single-step host opcode. -/
private def SingleOpGood (run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)) : Prop :=
  ∀ e, PreAdvanceInv e e →
    (∀ err, run e = .error err → err ≠ .revert) ∧
    (∀ e', run e = .ok e' → HostStepBounds e e')

/-- Unified non-revert-error + frame-bound + child-resume soundness contract for `CALL*`/`CREATE*`. -/
private def MsgOpGood (run : Evm .fusaka Nat → Except EvmError (StepResult .fusaka Nat)) : Prop :=
  ∀ e, PreAdvanceInv e e →
    (∀ err, run e = .error err → err ≠ .revert) ∧
    (∀ e', run e = .ok (.next e') → HostStepBounds e e') ∧
    (∀ caller msg resume, run e = .ok (.child caller msg resume) →
      (∀ child e', child.output.size < 2 ^ 32 → resume child = .ok e' → HostStepBounds e e') ∧
      (∀ child err, resume child = .error err → err ≠ .revert))

private theorem readFrame_good (c : Nat) (f : Evm .fusaka Nat → U256) :
    SingleOpGood (readFrame c f) :=
  fun _ hpre => ⟨fun _ h => except_ne_revert_of_readFrame h, fun _ h => hpre.of_readFrame h⟩

private theorem keccak256Step_good : SingleOpGood (keccak256Step (fork := .fusaka) (Meter := Nat)) := by
  intro e hpre; constructor
  · intro err hr
    unfold keccak256Step at hr
    rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
    · exact except_ne_revert_of_popWord h1
    rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
    · exact except_ne_revert_of_popWord h2
    rcases except_bind_error_iff.mp hr with h3 | ⟨_, -, hr⟩
    · exact except_ne_revert_of_chargeGasAndMemory h3
    exact except_ne_revert_of_pushWord (except_map_error_iff.mp hr)
  · intro e' hr
    unfold keccak256Step at hr
    obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
    obtain ⟨⟨_, e2⟩, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
    obtain ⟨e3, h3, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
    obtain ⟨e4, h4, hEq⟩ := except_map_ok_iff.mp hr
    cases hEq
    exact ((((hpre.of_popWord h1).of_popWord h2).of_chargeGasAndMemory h3).of_pushWord h4).toAdvance

private theorem blockhashStep_good : SingleOpGood (blockhashStep (fork := .fusaka) (Meter := Nat)) := by
  intro e hpre; constructor
  · intro err hr; unfold blockhashStep at hr
    rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
    · exact except_ne_revert_of_popWord h1
    rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
    · exact except_ne_revert_of_chargeGas h2
    exact except_ne_revert_of_pushWord (except_map_error_iff.mp hr)
  · intro e' hr; unfold blockhashStep at hr
    obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
    obtain ⟨e2, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
    obtain ⟨e3, h3, hEq⟩ := except_map_ok_iff.mp hr
    cases hEq
    exact (((hpre.of_popWord h1).of_chargeGas h2).of_pushWord h3).toAdvance

private theorem blobhashStep_good (hd : .dencun ≤ Fork.fusaka) :
    SingleOpGood (blobhashStep (fork := .fusaka) (Meter := Nat) hd) := by
  intro e hpre; constructor
  · intro err hr; unfold blobhashStep at hr
    rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
    · exact except_ne_revert_of_popWord h1
    rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
    · exact except_ne_revert_of_chargeGas h2
    exact except_ne_revert_of_pushWord (except_map_error_iff.mp hr)
  · intro e' hr; unfold blobhashStep at hr
    obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
    obtain ⟨e2, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
    obtain ⟨e3, h3, hEq⟩ := except_map_ok_iff.mp hr
    cases hEq
    exact (((hpre.of_popWord h1).of_chargeGas h2).of_pushWord h3).toAdvance

private theorem environmentStep_good {op : Op} {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (h : environmentStep (Meter := Nat) .fusaka op = some run) : SingleOpGood run := by
  unfold environmentStep at h
  split at h
  all_goals first
    | (cases h; exact readFrame_good _ _)
    | (cases h; exact blockhashStep_good)
    | (cases h; exact blobhashStep_good _)
    | (simp only [show Fork.fusaka ≥ .london by decide,
        show Fork.fusaka ≥ .dencun by decide, show Fork.fusaka ≥ .istanbul by decide,
        show Fork.fusaka ≥ .paris by decide, show ¬(Fork.fusaka ≥ .amsterdam) by decide,
        show .london ≤ Fork.fusaka by decide, show .dencun ≤ Fork.fusaka by decide,
        show .istanbul ≤ Fork.fusaka by decide, show .paris ≤ Fork.fusaka by decide,
        show ¬(.amsterdam ≤ Fork.fusaka) by decide, ↓reduceIte] at h
       first
         | (cases h; exact readFrame_good _ _)
         | (cases h; exact blobhashStep_good _)
         | cases h)
    | cases h

private theorem accountStep_good {op : Op} {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (h : accountStep (Meter := Nat) .fusaka op = some run) : SingleOpGood run := by
  unfold accountStep at h
  split at h
  · cases h; intro e hpre; constructor
    · intro err hr; unfold balanceStep at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_chargeGas h2
      exact except_ne_revert_of_pushWord (except_map_error_iff.mp hr)
    · intro e' hr; unfold balanceStep at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e2, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e3, h3, hEq⟩ := except_map_ok_iff.mp hr
      cases hEq
      exact (((((hpre.of_popWord h1).of_accessAddress).of_chargeGas h2).of_recordAccountRead).of_pushWord h3).toAdvance
  · simp only [show .istanbul ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at h; subst h
    intro e hpre; exact ⟨fun _ hr => except_ne_revert_of_readFrame hr, fun _ hr => hpre.of_recordAccountRead.of_readFrame hr⟩
  · cases h; intro e hpre; constructor
    · intro err hr; unfold extcodesizeStep at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_chargeGas h2
      rcases except_bind_error_iff.mp hr with h3 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_accountCode h3
      exact except_ne_revert_of_pushWord (except_map_error_iff.mp hr)
    · intro e' hr; unfold extcodesizeStep at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e2, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨_, -, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e3, h3, hEq⟩ := except_map_ok_iff.mp hr
      cases hEq
      exact (((((hpre.of_popWord h1).of_accessAddress).of_chargeGas h2).of_recordAccountRead).of_pushWord h3).toAdvance
  · cases h; intro e hpre; constructor
    · intro err hr; unfold extcodecopyStep at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h2
      rcases except_bind_error_iff.mp hr with h3 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h3
      rcases except_bind_error_iff.mp hr with h4 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h4
      rcases except_bind_error_iff.mp hr with h5 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_chargeGasAndMemory h5
      exact except_ne_revert_of_accountCode (except_map_error_iff.mp hr)
    · intro e' hr; unfold extcodecopyStep at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨⟨_, e2⟩, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨⟨_, e3⟩, h3, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨⟨_, e4⟩, h4, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e5, h5, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp hr
      cases hEq
      have h6 := (((((hpre.of_popWord h1).of_popWord h2).of_popWord h3).of_popWord h4).of_accessAddress).of_chargeGasAndMemory h5
      apply PreAdvanceInv.toAdvance
      exact ⟨h6.running, h6.error, h6.output, h6.pc, h6.code, h6.vjd, h6.msg, h6.rd⟩
  · simp only [show .constantinople ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at h; subst h
    intro e hpre; constructor
    · intro err hr; unfold extcodehashStep at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_chargeGas h2
      exact except_ne_revert_of_pushWord (except_map_error_iff.mp hr)
    · intro e' hr; unfold extcodehashStep at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e2, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e3, h3, hEq⟩ := except_map_ok_iff.mp hr
      cases hEq
      exact (((((hpre.of_popWord h1).of_accessAddress).of_chargeGas h2).of_recordAccountRead).of_pushWord h3).toAdvance
  · cases h

private theorem storageStep_good {op : Op} {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (h : storageStep (fork := .fusaka) (Meter := Nat) op = some run) : SingleOpGood run := by
  unfold storageStep at h
  split at h
  · cases h; intro e hpre; constructor
    · intro err hr; unfold sloadStep at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_chargeGas h2
      exact except_ne_revert_of_pushWord (except_map_error_iff.mp hr)
    · intro e' hr; unfold sloadStep at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e2, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e3, h3, hEq⟩ := except_map_ok_iff.mp hr
      cases hEq
      exact (((((hpre.of_popWord h1).of_accessStorageKey).of_chargeGas h2).of_recordStorageRead).of_pushWord h3).toAdvance
  · cases h; intro e hpre
    have hsstoreErr : ∀ (evmX : Evm .fusaka Nat) (orig curr nv : U256) (cold : Bool) (addr : EthLib.Base.Address)
        (key : Bytes32) (err : EvmError),
        (do let evm := refillStateGas evmX (sstoreStateRefill .fusaka orig curr nv)
            let evm ← chargeGas evm (sstoreCost .fusaka orig curr nv cold)
            let evm ← chargeStateGas evm (sstoreStateGas .fusaka orig curr nv)
            if evm.message.isStatic then throw EvmError.writeInStaticContext
            else do
              let state ← (evm.state.setStorage addr key nv).mapError .state
              let refundCounter := evm.substate.refundCounter + sstoreRefund .fusaka orig curr nv
              return EthLib.Execution.Evm.advance { evm with state, substate := { evm.substate with refundCounter } }) =
          .error err → err ≠ .revert := by
      intro _ _ _ _ _ _ _ _ hrest
      rcases except_bind_error_iff.mp hrest with h3 | ⟨_, -, hrest⟩
      · exact except_ne_revert_of_chargeGas h3
      rcases except_bind_error_iff.mp hrest with h4 | ⟨_, -, hrest⟩
      · exact except_ne_revert_of_chargeStateGas h4
      split at hrest
      · cases hrest; decide
      · exact except_mapError_ne_revert (fun _ hc => by cases hc) (except_map_error_iff.mp hrest)
    constructor
    · intro err hr; unfold sstoreStep at hr
      simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h2
      split at hr
      · cases hr; decide
      · exact keepReads_eq_error_ne_revert hr (fun _ hrest => hsstoreErr _ _ _ _ _ _ _ _ hrest)
    · intro e' hr; unfold sstoreStep at hr
      simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨⟨_, e2⟩, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      split at hr
      · cases hr
      · rcases keepReads_eq_ok_ne_revert hr (fun _ hrest => hsstoreErr _ _ _ _ _ _ _ _ hrest) with hok | ⟨err, rfl, hne⟩
        · obtain ⟨e3, h3, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
          obtain ⟨e4, h4, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
          split at hok
          · cases hok
          · obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp hok
            cases hEq
            have h6 := ((((((hpre.of_popWord h1).of_popWord h2).of_accessStorageKey).of_recordStorageRead).of_refillStateGas).of_chargeGas h3).of_chargeStateGas h4
            apply PreAdvanceInv.toAdvance
            exact ⟨h6.running, h6.error, h6.output, h6.pc, h6.code, h6.vjd, h6.msg, h6.rd⟩
        · exact hostStepBounds_exceptionalHalt e _ hne
  · cases h

private theorem transientStorageStep_good {op : Op} {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (h : transientStorageStep (Meter := Nat) .fusaka op = some run) : SingleOpGood run := by
  unfold transientStorageStep at h
  split at h
  · simp only [show .dencun ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at h; subst h
    intro e hpre; constructor
    · intro err hr; unfold tloadStep at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_chargeGas h2
      exact except_ne_revert_of_pushWord (except_map_error_iff.mp hr)
    · intro e' hr; unfold tloadStep at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e2, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e3, h3, hEq⟩ := except_map_ok_iff.mp hr
      cases hEq
      exact (((hpre.of_popWord h1).of_chargeGas h2).of_pushWord h3).toAdvance
  · simp only [show .dencun ≤ Fork.fusaka by decide, ↓reduceIte, Option.some.injEq] at h; subst h
    intro e hpre; constructor
    · intro err hr; unfold tstoreStep at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h2
      rcases except_bind_error_iff.mp hr with h3 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_chargeGas h3
      split at hr <;> cases hr; decide
    · intro e' hr; unfold tstoreStep at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨⟨_, e2⟩, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e3, h3, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      split at hr
      · cases hr
      · cases hr
        have h4 := ((hpre.of_popWord h1).of_popWord h2).of_chargeGas h3
        apply PreAdvanceInv.toAdvance
        exact ⟨h4.running, h4.error, h4.output, h4.pc, h4.code, h4.vjd, h4.msg, h4.rd⟩
  · cases h

private theorem logOpStep_good {op : Op} {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (h : logOpStep (fork := .fusaka) (Meter := Nat) op = some run) : SingleOpGood run := by
  unfold logOpStep at h
  split at h
  · cases h; intro e hpre; constructor
    · intro err hr; unfold logStep at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h2
      rcases except_bind_error_iff.mp hr with h3 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popTopics h3
      rcases except_bind_error_iff.mp hr with h4 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_chargeGasAndMemory h4
      split at hr <;> cases hr; decide
    · intro e' hr; unfold logStep at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨⟨_, e2⟩, h2, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨⟨_, e3⟩, h3, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨e4, h4, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      split at hr
      · cases hr
      · cases hr
        have h5 := (((hpre.of_popWord h1).of_popWord h2).of_popTopics h3).of_chargeGasAndMemory h4
        apply PreAdvanceInv.toAdvance
        exact ⟨h5.running, h5.error, h5.output, h5.pc, h5.code, h5.vjd, h5.msg, h5.rd⟩
  · cases h

private theorem selfdestructOpStep_good {op : Op} {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (h : selfdestructOpStep (Meter := Nat) .fusaka op = some run) : SingleOpGood run := by
  unfold selfdestructOpStep at h
  split at h
  · cases h; intro e hpre
    have hsdErr : ∀ (evmX : Evm .fusaka Nat) (c1 c2 ref : Nat) (ben : EthLib.Base.Address) (err : EvmError),
        (do let evm ← chargeGas evmX c1
            let evm ← chargeStateGas evm c2
            finishSelfdestruct .fusaka ben ref evm) = .error err → err ≠ .revert := by
      intro _ _ _ _ _ _ hrest
      rcases except_bind_error_iff.mp hrest with h3 | ⟨_, -, hrest⟩
      · exact except_ne_revert_of_chargeGas h3
      rcases except_bind_error_iff.mp hrest with h4 | ⟨_, -, hrest⟩
      · exact except_ne_revert_of_chargeStateGas h4
      unfold finishSelfdestruct at hrest
      split at hrest
      · cases hrest; decide
      · exact except_mapError_ne_revert (fun _ hc => by cases hc) (except_map_error_iff.mp hrest)
    constructor
    · intro err hr; unfold selfdestructStep at hr
      simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hr
      rcases except_bind_error_iff.mp hr with h1 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_popWord h1
      rcases except_bind_error_iff.mp hr with h2 | ⟨_, -, hr⟩
      · exact except_ne_revert_of_checkGas h2
      exact keepReads_eq_error_ne_revert hr (fun _ hrest => hsdErr _ _ _ _ _ _ hrest)
    · intro e' hr; unfold selfdestructStep at hr
      simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hr
      obtain ⟨⟨_, e1⟩, h1, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      obtain ⟨_, -, hr⟩ := EthLib.Base.bind_ok_iff.mp hr
      rcases keepReads_eq_ok_ne_revert hr (fun _ hrest => hsdErr _ _ _ _ _ _ hrest) with hok | ⟨err, rfl, hne⟩
      · obtain ⟨e2, h2, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
        obtain ⟨e3, h3, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
        unfold finishSelfdestruct at hok
        split at hok
        · cases hok
        · obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp hok
          cases hEq
          have h4 := ((((hpre.of_popWord h1).of_accessAddress).of_recordAccountRead).of_chargeGas h2).of_chargeStateGas h3
          exact ⟨(fun hf => by cases hf), (fun _ => .inl h4.error)⟩
      · exact hostStepBounds_exceptionalHalt e _ hne
  · cases h

private theorem resumeCall_good {e caller : Evm .fusaka Nat} {newAccount : Nat}
    {outputStart outputSize : U256} (hcaller : PreAdvanceInv e caller) :
    (∀ child e', child.output.size < 2 ^ 32 →
      resumeCall .fusaka caller newAccount outputStart outputSize child = .ok e' → HostStepBounds e e') ∧
    (∀ child err, resumeCall .fusaka caller newAccount outputStart outputSize child = .error err → err ≠ .revert) := by
  constructor
  · intro child e' hchOut hres
    unfold resumeCall at hres
    have hb := hcaller.of_incorporateChild (child := child)
    cases hce : child.error.isNone <;> simp only [hce, Bool.false_eq_true, ↓reduceIte] at hres
    · obtain ⟨eR, hpush, hEq⟩ := except_map_ok_iff.mp hres; cases hEq
      have hbr := hb.of_refillStateGas (c := newAccount)
      have hinc : PreAdvanceInv e { refillStateGas (incorporateChild .fusaka caller child) newAccount with
          returnData := child.output } :=
        ⟨hbr.running, hbr.error, hbr.output, hbr.pc, hbr.code, hbr.vjd, hbr.msg, hchOut⟩
      have h2 := hinc.of_pushWord hpush
      exact (⟨h2.running, h2.error, h2.output, h2.pc, h2.code, h2.vjd, h2.msg, h2.rd⟩ :
        PreAdvanceInv e { eR with
          memory := memoryWrite eR.memory outputStart.toNat
            (child.output.extract 0 (min outputSize.toNat child.output.size)) }).toAdvance
    · obtain ⟨eR, hpush, hEq⟩ := except_map_ok_iff.mp hres; cases hEq
      have hinc : PreAdvanceInv e { incorporateChild .fusaka caller child with
          returnData := child.output } :=
        ⟨hb.running, hb.error, hb.output, hb.pc, hb.code, hb.vjd, hb.msg, hchOut⟩
      have h2 := hinc.of_pushWord hpush
      exact (⟨h2.running, h2.error, h2.output, h2.pc, h2.code, h2.vjd, h2.msg, h2.rd⟩ :
        PreAdvanceInv e { eR with
          memory := memoryWrite eR.memory outputStart.toNat
            (child.output.extract 0 (min outputSize.toNat child.output.size)) }).toAdvance
  · intro child err hres
    unfold resumeCall at hres
    exact except_ne_revert_of_pushWord (except_map_error_iff.mp hres)

private theorem genericCall_good {e evm : Evm .fusaka Nat} (hpre : PreAdvanceInv e evm)
    (message : Message .fusaka) (newAccount : Nat) (outputStart outputSize : U256) :
    (∀ err, genericCall evm message newAccount outputStart outputSize = .error err → err ≠ .revert) ∧
    (∀ e', genericCall evm message newAccount outputStart outputSize = .ok (.next e') → HostStepBounds e e') ∧
    (∀ caller msg resume, genericCall evm message newAccount outputStart outputSize = .ok (.child caller msg resume) →
      (∀ child e', child.output.size < 2 ^ 32 → resume child = .ok e' → HostStepBounds e e') ∧
      (∀ child err, resume child = .error err → err ≠ .revert)) := by
  unfold genericCall
  by_cases hdep : evm.message.depth + 1 > STACK_DEPTH_LIMIT
  · simp only [hdep, ↓reduceIte]
    refine ⟨fun err h => except_ne_revert_of_skipCall (except_map_error_iff.mp h),
      fun e' h => ?_, fun _ _ _ h => by obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp h; cases hEq⟩
    obtain ⟨_, hs, hEq⟩ := except_map_ok_iff.mp h; cases hEq
    have h0 : PreAdvanceInv e (refillStateGas { evm with returnData := .empty } newAccount) :=
      ⟨hpre.running, hpre.error, hpre.output, hpre.pc, hpre.code, hpre.vjd, hpre.msg, by simp [refillStateGas]⟩
    exact h0.of_skipCall hs
  · simp only [hdep, ↓reduceIte]
    refine ⟨(fun _ h => by cases h), (fun _ h => by cases h), fun caller msg resume h => ?_⟩
    cases h
    exact resumeCall_good (caller := { evm with returnData := .empty })
      ⟨hpre.running, hpre.error, hpre.output, hpre.pc, hpre.code, hpre.vjd, hpre.msg, by simp⟩

private theorem finishCall_good {e evm : Evm .fusaka Nat} (hpre : PreAdvanceInv e evm)
    (kind : CallKind) (call : CallOperands) (callee : Callee) (subCall newAccount expandBy : Nat) :
    (∀ err, finishCall kind call callee subCall newAccount expandBy evm = .error err → err ≠ .revert) ∧
    (∀ e', finishCall kind call callee subCall newAccount expandBy evm = .ok (.next e') → HostStepBounds e e') ∧
    (∀ caller msg resume, finishCall kind call callee subCall newAccount expandBy evm = .ok (.child caller msg resume) →
      (∀ child e', child.output.size < 2 ^ 32 → resume child = .ok e' → HostStepBounds e e') ∧
      (∀ child err, resume child = .error err → err ≠ .revert)) := by
  unfold finishCall
  by_cases hst : kind = .call ∧ evm.message.isStatic = true ∧ call.value ≠ 0
  · rw [ite_eq_left hst]
    exact ⟨(fun _ h => by cases h; decide), (fun _ h => by cases h), (fun _ _ _ h => by cases h)⟩
  · rw [ite_eq_right hst]
    dsimp only
    let evm1 := recordAccountRead { evm with memory := memoryExtend evm.memory expandBy, gas := GasMeter.drain evm.gas } evm.message.currentTarget
    have hpre1 : PreAdvanceInv e evm1 :=
      ⟨hpre.running, hpre.error, hpre.output, hpre.pc, hpre.code, hpre.vjd, hpre.msg, hpre.rd⟩
    by_cases hbal : (evm1.state.getAccount evm.message.currentTarget).balance < call.value
    · rw [ite_eq_left hbal]
      refine ⟨fun err h => except_ne_revert_of_skipCall (except_map_error_iff.mp h),
        fun e' h => ?_, fun _ _ _ h => by obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp h; cases hEq⟩
      obtain ⟨_, hs, hEq⟩ := except_map_ok_iff.mp h; cases hEq
      exact hpre1.of_refillStateGas.of_skipCall hs
    · rw [ite_eq_right hbal]
      exact genericCall_good hpre1 _ newAccount call.outputStart call.outputSize

private theorem callStep_good (kind : CallKind) :
    MsgOpGood (callStep (fork := .fusaka) (Meter := Nat) kind) := by
  intro e hpre
  have hCallRest : ∀ (evmX : Evm .fusaka Nat) (call : CallOperands) (callee : Callee)
      (mc eg na eb : Nat) (err : EvmError),
      (do let (subCall, evm) ← payCall kind call mc eg na evmX
          finishCall kind call callee subCall na eb evm) = .error err → err ≠ .revert := by
    intro evmX call callee mc eg na eb err hrest2
    rcases except_bind_error_iff.mp hrest2 with h4 | ⟨⟨subCall, evm⟩, -, hrest2⟩
    · exact except_ne_revert_of_payCall h4
    dsimp only at hrest2
    unfold finishCall at hrest2
    by_cases hst : kind = .call ∧ evm.message.isStatic = true ∧ call.value ≠ 0
    · rw [ite_eq_left hst] at hrest2; cases hrest2; decide
    · rw [ite_eq_right hst] at hrest2; dsimp only at hrest2
      split at hrest2
      · exact except_ne_revert_of_skipCall (except_map_error_iff.mp hrest2)
      · unfold genericCall at hrest2; dsimp only at hrest2
        split at hrest2
        · exact except_ne_revert_of_skipCall (except_map_error_iff.mp hrest2)
        · cases hrest2
  refine ⟨?_, ?_, ?_⟩
  · intro err hstep; unfold callStep at hstep
    rcases except_bind_error_iff.mp hstep with h1 | ⟨_, -, hstep⟩
    · exact except_ne_revert_of_popCallOperands h1
    simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hstep
    rcases except_bind_error_iff.mp hstep with h2 | ⟨_, -, hstep⟩
    · exact except_ne_revert_of_checkGas h2
    refine keepReads_eq_error_ne_revert hstep ?_
    intro _ hrest
    rcases except_bind_error_iff.mp hrest with h3 | ⟨_, -, hrest⟩
    · exact except_ne_revert_of_accessDelegation h3
    exact keepReads_eq_error_ne_revert hrest (fun _ hr2 => hCallRest _ _ _ _ _ _ _ _ hr2)
  · intro e' hstep; unfold callStep at hstep
    obtain ⟨⟨call, e1⟩, h1, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hstep
    obtain ⟨_, -, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    rcases keepReads_eq_ok_ne_revert hstep (by
      intro _ hrest
      rcases except_bind_error_iff.mp hrest with h3 | ⟨_, -, hrest⟩
      · exact except_ne_revert_of_accessDelegation h3
      exact keepReads_eq_error_ne_revert hrest (fun _ hr2 => hCallRest _ _ _ _ _ _ _ _ hr2)) with hok | ⟨err, hEq, hne⟩
    · obtain ⟨⟨callee, e3⟩, h3, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
      rcases keepReads_eq_ok_ne_revert hok (fun _ hr2 => hCallRest _ _ _ _ _ _ _ _ hr2) with hok2 | ⟨err, hEq, hne⟩
      · obtain ⟨⟨subCall, e4⟩, h4, hok2⟩ := EthLib.Base.bind_ok_iff.mp hok2
        have h4pre := ((((hpre.of_popCallOperands h1).of_accessAddress).of_recordAccountRead).of_accessDelegation h3).of_payCall h4
        exact (finishCall_good h4pre kind call callee subCall _ _).2.1 e' hok2
      · cases hEq; exact hostStepBounds_exceptionalHalt e _ hne
    · cases hEq; exact hostStepBounds_exceptionalHalt e _ hne
  · intro caller msg resume hstep; unfold callStep at hstep
    obtain ⟨⟨call, e1⟩, h1, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hstep
    obtain ⟨_, -, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    rcases keepReads_eq_ok hstep with hok | ⟨_, hEq⟩
    · obtain ⟨⟨callee, e3⟩, h3, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
      rcases keepReads_eq_ok hok with hok2 | ⟨_, hEq⟩
      · obtain ⟨⟨subCall, e4⟩, h4, hok2⟩ := EthLib.Base.bind_ok_iff.mp hok2
        have h4pre := ((((hpre.of_popCallOperands h1).of_accessAddress).of_recordAccountRead).of_accessDelegation h3).of_payCall h4
        exact (finishCall_good h4pre kind call callee subCall _ _).2.2 caller msg resume hok2
      · cases hEq
    · cases hEq

private theorem resumeCreate_good {e caller : Evm .fusaka Nat} {newAccount : Nat}
    {address : EthLib.Base.Address} (hcaller : PreAdvanceInv e caller) :
    (∀ child e', child.output.size < 2 ^ 32 →
      resumeCreate .fusaka caller newAccount address child = .ok e' → HostStepBounds e e') ∧
    (∀ child err, resumeCreate .fusaka caller newAccount address child = .error err → err ≠ .revert) := by
  constructor
  · intro child e' hchOut hres
    unfold resumeCreate at hres
    have hb := hcaller.of_incorporateChild (child := child)
    cases hce : child.error.isNone <;> simp only [hce, Bool.false_eq_true, ↓reduceIte] at hres
    · obtain ⟨eR, hpush, hEq⟩ := except_map_ok_iff.mp hres; cases hEq
      have hbr := hb.of_refillStateGas (c := newAccount)
      have hinc : PreAdvanceInv e { refillStateGas (incorporateChild .fusaka caller child) newAccount with
          returnData := child.output } :=
        ⟨hbr.running, hbr.error, hbr.output, hbr.pc, hbr.code, hbr.vjd, hbr.msg, hchOut⟩
      exact (hinc.of_pushWord hpush).toAdvance
    · obtain ⟨eR, hpush, hEq⟩ := except_map_ok_iff.mp hres; cases hEq
      have hinc : PreAdvanceInv e { incorporateChild .fusaka caller child with
          returnData := ByteArray.empty } :=
        ⟨hb.running, hb.error, hb.output, hb.pc, hb.code, hb.vjd, hb.msg, by simp⟩
      exact (hinc.of_pushWord hpush).toAdvance
  · intro child err hres
    unfold resumeCreate at hres
    exact except_ne_revert_of_pushWord (except_map_error_iff.mp hres)

private theorem createStep_good (isCreate2 : Bool) :
    MsgOpGood (createStep (fork := .fusaka) (Meter := Nat) isCreate2) := by
  intro e hpre
  have hCreateRest : ∀ (evmX : Evm .fusaka Nat) (current addr : EthLib.Base.Address)
      (value : U256) (initCode : ByteArray) (err : EvmError),
      (do let newAccount := createNewAccountStateGas .fusaka evmX.state addr
          let evm ← chargeStateGas evmX newAccount
          let gas := createMessageGas .fusaka (GasMeter.gasLeft evm.gas)
          let evm ← chargeGas evm gas
          let deployable := evm.state.accountDeployable addr
          let state ← (evm.state.incrementNonce .fusaka current).mapError .state
          let evm := { evm with state }
          if deployable then
            let reservoir := GasMeter.reservoir evm.gas
            let evm := { evm with gas := GasMeter.drain evm.gas }
            let message : Message .fusaka :=
              { blockEnv := evm.message.blockEnv, txEnv := evm.message.txEnv, caller := current,
                target := none, currentTarget := addr, gas, reservoir, value, data := .empty,
                codeAddress := none, code := initCode, depth := evm.message.depth + 1,
                shouldTransferValue := true, isStatic := false, disablePrecompiles := false }
            .ok (StepResult.child evm message (resumeCreate .fusaka evm newAccount addr))
          else do
            let evm ← pushWord (refillStateGas evm newAccount) 0
            return StepResult.next (EthLib.Execution.Evm.advance evm)) = .error err → err ≠ .revert := by
    intro _ _ _ _ _ _ hrest
    rcases except_bind_error_iff.mp hrest with h7 | ⟨_, -, hrest⟩
    · exact except_ne_revert_of_chargeStateGas h7
    rcases except_bind_error_iff.mp hrest with h8 | ⟨_, -, hrest⟩
    · exact except_ne_revert_of_chargeGas h8
    rcases except_bind_error_iff.mp hrest with h9 | ⟨_, -, hrest⟩
    · exact except_mapError_ne_revert (fun _ hc => by cases hc) h9
    · split at hrest
      · cases hrest
      · exact except_ne_revert_of_pushWord (except_map_error_iff.mp hrest)
  refine ⟨?_, ?_, ?_⟩
  · intro err hstep; unfold createStep at hstep
    simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hstep
    rcases except_bind_error_iff.mp hstep with h1 | ⟨_, -, hstep⟩
    · exact except_ne_revert_of_popWord h1
    rcases except_bind_error_iff.mp hstep with h2 | ⟨_, -, hstep⟩
    · exact except_ne_revert_of_popWord h2
    rcases except_bind_error_iff.mp hstep with h3 | ⟨_, -, hstep⟩
    · exact except_ne_revert_of_popWord h3
    rcases except_bind_error_iff.mp hstep with h4 | ⟨_, -, hstep⟩
    · unfold popSalt at h4; split at h4
      · exact except_ne_revert_of_popWord (except_map_error_iff.mp h4)
      · cases h4
    rcases except_bind_error_iff.mp hstep with h5 | ⟨_, -, hstep⟩
    · exact except_ne_revert_of_chargeGasAndMemory h5
    unfold genericCreate at hstep
    split at hstep
    · cases hstep; decide
    · split at hstep
      · cases hstep; decide
      · unfold launchCreate at hstep
        dsimp only at hstep
        split at hstep
        · exact except_ne_revert_of_skipCall (except_map_error_iff.mp hstep)
        · rcases except_bind_error_iff.mp hstep with h6 | ⟨_, -, hstep⟩
          · unfold creationAddress at h6
            split at h6
            · cases h6
            · exact except_mapError_ne_revert (fun _ hc => by cases hc) h6
          · exact keepReads_eq_error_ne_revert hstep (fun _ hr => hCreateRest _ _ _ _ _ _ hr)
  · intro e' hstep; unfold createStep at hstep
    simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hstep
    obtain ⟨⟨_, e1⟩, h1, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    obtain ⟨⟨_, e2⟩, h2, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    obtain ⟨⟨_, e3⟩, h3, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    obtain ⟨⟨_, e4⟩, h4, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    obtain ⟨e5, h5, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    have h4pre : PreAdvanceInv e e4 := by
      unfold popSalt at h4; split at h4
      · obtain ⟨⟨_, _⟩, hp, hEq⟩ := except_map_ok_iff.mp h4; cases hEq
        exact (((hpre.of_popWord h1).of_popWord h2).of_popWord h3).of_popWord hp
      · cases h4; exact ((hpre.of_popWord h1).of_popWord h2).of_popWord h3
    have h5pre := h4pre.of_chargeGasAndMemory h5
    unfold genericCreate at hstep
    split at hstep
    · cases hstep
    · split at hstep
      · cases hstep
      · unfold launchCreate at hstep
        dsimp only at hstep
        have h5rd : PreAdvanceInv e (recordAccountRead { e5 with returnData := .empty } e5.message.currentTarget) :=
          ⟨h5pre.running, h5pre.error, h5pre.output, h5pre.pc, h5pre.code, h5pre.vjd, h5pre.msg, by simp [recordAccountRead]⟩
        split at hstep
        · obtain ⟨_, hs, hEq2⟩ := except_map_ok_iff.mp hstep
          cases hEq2
          exact h5rd.of_skipCall hs
        · obtain ⟨_, -, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
          rcases keepReads_eq_ok_ne_revert hstep (fun _ hr => hCreateRest _ _ _ _ _ _ hr) with hok | ⟨err, hEq, hne⟩
          · obtain ⟨e7, h7, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
            obtain ⟨e8, h8, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
            obtain ⟨_, -, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
            split at hok
            · cases hok
            · obtain ⟨e9, h9, hEq2⟩ := except_map_ok_iff.mp hok
              cases hEq2
              have h8p := (((h5rd.of_accessAddress).of_recordAccountRead).of_chargeStateGas h7).of_chargeGas h8
              have h8s : ∀ st' c', PreAdvanceInv e (refillStateGas { e8 with state := st' } c') :=
                fun _ _ => ⟨h8p.running, h8p.error, h8p.output, h8p.pc, h8p.code, h8p.vjd, h8p.msg, h8p.rd⟩
              exact ((h8s _ _).of_pushWord h9).toAdvance
          · cases hEq; exact hostStepBounds_exceptionalHalt e _ hne
  · intro caller msg resume hstep; unfold createStep at hstep
    simp only [show ¬(Fork.fusaka ≥ .glamsterdam) by decide, false_and, ↓reduceIte] at hstep
    obtain ⟨⟨_, e1⟩, h1, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    obtain ⟨⟨_, e2⟩, h2, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    obtain ⟨⟨_, e3⟩, h3, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    obtain ⟨⟨_, e4⟩, h4, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    obtain ⟨e5, h5, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
    have h4pre : PreAdvanceInv e e4 := by
      unfold popSalt at h4; split at h4
      · obtain ⟨⟨_, _⟩, hp, hEq⟩ := except_map_ok_iff.mp h4; cases hEq
        exact (((hpre.of_popWord h1).of_popWord h2).of_popWord h3).of_popWord hp
      · cases h4; exact ((hpre.of_popWord h1).of_popWord h2).of_popWord h3
    have h5pre := h4pre.of_chargeGasAndMemory h5
    unfold genericCreate at hstep
    split at hstep
    · cases hstep
    · split at hstep
      · cases hstep
      · unfold launchCreate at hstep
        dsimp only at hstep
        have h5rd : PreAdvanceInv e (recordAccountRead { e5 with returnData := .empty } e5.message.currentTarget) :=
          ⟨h5pre.running, h5pre.error, h5pre.output, h5pre.pc, h5pre.code, h5pre.vjd, h5pre.msg, by simp [recordAccountRead]⟩
        split at hstep
        · obtain ⟨_, -, hEq2⟩ := except_map_ok_iff.mp hstep; cases hEq2
        · obtain ⟨_, -, hstep⟩ := EthLib.Base.bind_ok_iff.mp hstep
          rcases keepReads_eq_ok hstep with hok | ⟨_, hEq⟩
          · obtain ⟨e7, h7, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
            obtain ⟨e8, h8, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
            obtain ⟨st8, -, hok⟩ := EthLib.Base.bind_ok_iff.mp hok
            split at hok
            · cases hok
              have h8pre := (((h5rd.of_accessAddress).of_recordAccountRead).of_chargeStateGas h7).of_chargeGas h8
              have hcaller : PreAdvanceInv e { e8 with gas := GasMeter.drain e8.gas, state := st8 } :=
                ⟨h8pre.running, h8pre.error, h8pre.output, h8pre.pc, h8pre.code, h8pre.vjd, h8pre.msg, h8pre.rd⟩
              exact resumeCreate_good hcaller
            · obtain ⟨_, -, hEq2⟩ := except_map_ok_iff.mp hok; cases hEq2
          · cases hEq

private theorem messageInstruction_good {op : Op} {run : Evm .fusaka Nat → Except EvmError (StepResult .fusaka Nat)}
    (h : messageInstruction (Meter := Nat) .fusaka op = some run) : MsgOpGood run := by
  unfold messageInstruction at h
  rcases EthLib.Execution.Evm.orElse_eq_some h with hc | hcr
  · unfold callInstruction at hc
    split at hc
    all_goals first
      | cases hc; exact callStep_good _
      | cases hc
      | (simp only [show .homestead ≤ Fork.fusaka by decide, show .byzantium ≤ Fork.fusaka by decide,
          ↓reduceIte] at hc; cases hc; exact callStep_good _)
  · unfold createInstruction at hcr
    split at hcr
    all_goals first
      | cases hcr; exact createStep_good _
      | cases hcr
      | (simp only [show .constantinople ≤ Fork.fusaka by decide, ↓reduceIte] at hcr;
          cases hcr; exact createStep_good _)

private theorem host_byte_dispatch_cert :
    (List.finRange 256).all (fun i =>
      let b := UInt8.ofNat i.val
      if isHostByte b then
        match Op.ofByte .fusaka b with
        | none => false
        | some op =>
          ((op == .keccak256) || (stackOnlyStep (Meter := Nat) .fusaka op).isNone) &&
          (controlFlowStep (fork := .fusaka) (Meter := Nat) op).isNone &&
          (memoryDataStep (fork := .fusaka) (Meter := Nat) op).isNone &&
          (returnOpStep (Meter := Nat) .fusaka op).isNone &&
          ((instruction (Meter := Nat) .fusaka op).isSome ||
           (messageInstruction (Meter := Nat) .fusaka op).isSome)
      else true) = true := by
  decide +kernel

private theorem host_step_good {e : Evm .fusaka Nat}
    (hpre : PreAdvanceInv e e) (hpc : e.pc < e.code.size)
    (hhost : isHostByte (byteAt e.code e.pc) = true) :
    (∀ err, EthLib.Execution.Evm.step .fusaka e = .error err → err ≠ .revert) ∧
    (∀ e', EthLib.Execution.Evm.step .fusaka e = .ok (.next e') → HostStepBounds e e') ∧
    (∀ caller msg resume, EthLib.Execution.Evm.step .fusaka e = .ok (.child caller msg resume) →
      (∀ child e', child.output.size < 2 ^ 32 → resume child = .ok e' → HostStepBounds e e') ∧
      (∀ child err, resume child = .error err → err ≠ .revert)) := by
  have hbyte : byteAt e.code e.pc = e.code[e.pc] := by simp [byteAt, hpc]
  have hcert := List.all_eq_true.mp host_byte_dispatch_cert
    ⟨(byteAt e.code e.pc).toNat, (byteAt e.code e.pc).toBitVec.isLt⟩ (List.mem_finRange _)
  have hof : UInt8.ofNat (byteAt e.code e.pc).toNat = byteAt e.code e.pc := UInt8.ofNat_toNat
  simp only [hof, hhost, ↓reduceIte] at hcert
  cases hop : Op.ofByte .fusaka (byteAt e.code e.pc) with
  | none => simp [hop] at hcert
  | some op =>
    simp only [hop, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq, Option.isNone_iff_eq_none,
      Option.isSome_iff_exists] at hcert
    obtain ⟨⟨⟨⟨hstk, hcf⟩, hmem⟩, hret⟩, hsome⟩ := hcert
    cases hins : instruction (Meter := Nat) .fusaka op with
    | some run =>
      have hstepEq : EthLib.Execution.Evm.step .fusaka e = .next <$> run e := by
        unfold EthLib.Execution.Evm.step
        simp only [hpc, ↓reduceDIte, ← hbyte, hop, hins]
      have hgood : SingleOpGood run := by
        unfold instruction at hins
        rcases EthLib.Execution.Evm.orElse_eq_some hins with h1 | hins
        · rcases hstk with rfl | hnone
          · simp [stackOnlyStep] at h1; subst h1; exact keccak256Step_good
          · rw [hnone] at h1; cases h1
        rcases EthLib.Execution.Evm.orElse_eq_some hins with h2 | hins
        · rw [hcf] at h2; cases h2
        rcases EthLib.Execution.Evm.orElse_eq_some hins with h3 | hins
        · rw [hmem] at h3; cases h3
        rcases EthLib.Execution.Evm.orElse_eq_some hins with h4 | hins
        · rw [hret] at h4; cases h4
        rcases EthLib.Execution.Evm.orElse_eq_some hins with h5 | hins
        · exact environmentStep_good h5
        rcases EthLib.Execution.Evm.orElse_eq_some hins with h6 | hins
        · exact accountStep_good h6
        rcases EthLib.Execution.Evm.orElse_eq_some hins with h7 | hins
        · exact storageStep_good h7
        rcases EthLib.Execution.Evm.orElse_eq_some hins with h8 | hins
        · exact transientStorageStep_good h8
        rcases EthLib.Execution.Evm.orElse_eq_some hins with h9 | h10
        · exact logOpStep_good h9
        · exact selfdestructOpStep_good h10
      obtain ⟨herrG, hokG⟩ := hgood e hpre
      refine ⟨?_, ?_, ?_⟩
      · intro err hs; rw [hstepEq] at hs; exact herrG err (except_map_error_iff.mp hs)
      · intro e' hs; rw [hstepEq] at hs
        obtain ⟨res, hr, hEq⟩ := except_map_ok_iff.mp hs; cases hEq; exact hokG e' hr
      · intro _ _ _ hs; rw [hstepEq] at hs
        obtain ⟨_, -, hEq⟩ := except_map_ok_iff.mp hs; cases hEq
    | none =>
      rw [hins] at hsome
      rcases hsome with ⟨_, hcontra⟩ | ⟨run, hmsg⟩
      · cases hcontra
      · have hstepEq : EthLib.Execution.Evm.step .fusaka e = run e := by
          unfold EthLib.Execution.Evm.step
          simp only [hpc, ↓reduceDIte, ← hbyte, hop, hins, hmsg]
        simpa [hstepEq] using messageInstruction_good hmsg e hpre

private theorem host_step_error_ne_revert {e : Evm .fusaka Nat} {err : EvmError}
    (hpre : PreAdvanceInv e e) (hpc : e.pc < e.code.size)
    (hhost : isHostByte (byteAt e.code e.pc) = true)
    (hstep : EthLib.Execution.Evm.step .fusaka e = .error err) : err ≠ .revert :=
  (host_step_good hpre hpc hhost).1 err hstep

private theorem host_step_next_bounds {e e' : Evm .fusaka Nat}
    (hpre : PreAdvanceInv e e)
    (hpc : e.pc < e.code.size) (hhost : isHostByte (byteAt e.code e.pc) = true)
    (hstep : EthLib.Execution.Evm.step .fusaka e = .ok (.next e')) :
    HostStepBounds e e' :=
  (host_step_good hpre hpc hhost).2.1 e' hstep

private theorem host_step_child_resume_bounds {e caller : Evm .fusaka Nat} {msg : Message .fusaka}
    {resume : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (hpre : PreAdvanceInv e e)
    (hpc : e.pc < e.code.size) (hhost : isHostByte (byteAt e.code e.pc) = true)
    (hstep : EthLib.Execution.Evm.step .fusaka e = .ok (.child caller msg resume)) :
    (∀ child e', child.output.size < 2 ^ 32 → resume child = .ok e' → HostStepBounds e e') ∧
    (∀ child err, resume child = .error err → err ≠ .revert) :=
  (host_step_good hpre hpc hhost).2.2 caller msg resume hstep

/-- **Constructive 37-Opcode Host Contract Inhabitation**:
    For ANY child runner `runChild` whose child outputs are `< 2^32`, our concrete
    choice-free `refHostStep runChild` satisfies `WorldRelLocal RefWorldRel` AND
    `HostRefinesEthLibFixedCap maxAlignedMemCap mainnetMaxGas RefWorldRel runChild (refHostStep runChild)`
    across ALL 37 Fusaka host opcodes. -/
theorem hostRefinesEthLibFixedCap_inhabited {bound : Nat}
    (runChild : MessageRunner .fusaka Nat bound)
    (hchildOut : ∀ caller msg hlt child hused,
      runChild caller msg hlt = .ok ⟨child, hused⟩ → child.output.size < 2 ^ 32) :
    WorldRelLocal RefWorldRel ∧
    HostRefinesEthLibFixedCap maxAlignedMemCap mainnetMaxGas RefWorldRel runChild (refHostStep runChild) := by
  refine ⟨refWorldRel_local, ?_⟩
  intro st b h e hrel hcap hbudget hworld hwithin hpc hhost
  have hrec : reconstructEvm st b h = e := reconstructEvm_eq hrel hworld
  have hpre : PreAdvanceInv e e := {
    running := hrel.running
    error := hrel.noError
    output := hrel.noOutput
    pc := rfl
    code := rfl
    vjd := rfl
    msg := rfl
    rd := hrel.returndataBound
  }
  have hmemLeCap : ∀ (e' : Evm .fusaka Nat),
      e'.memory.size % 32 = 0 →
      e'.gas + memoryGasCost e'.memory.size ≤ mainnetMaxGas →
      e'.memory.size ≤ maxAlignedMemCap := by
    intro e' hmod' hbud'
    exact Nat.le_of_not_lt fun hgt => by
      have hge : maxAlignedMemCap + 32 ≤ e'.memory.size := by
        unfold maxAlignedMemCap at hgt ⊢; omega
      have hmono := memoryGasCost_mono hge
      have hpast := memoryGasCost_past_maxAlignedMemCap
      unfold mainnetMaxGas at hbud'
      omega
  have finishOk : ∀ (e' : Evm .fusaka Nat),
      EthLibHostSingleStep runChild e hwithin = .ok e' →
      BudgetLe e e' →
      HostStepBounds e e' →
      if e'.running = true then
        ∃ st' b' h',
          refHostStep runChild st b h = .cont st' b' h' ∧
          b'.memCap = maxAlignedMemCap ∧
          FrameRel st' b' e' 4096 ∧
          RefWorldRel h' e'
      else
        ∃ out,
          refHostStep runChild st b h = .halted out ∧
          OutcomeRefinesEthLib RefWorldRel out (.ok e') := by
    intro e' hhs hbud hbnds
    have hstepEval : refHostStep runChild st b h =
        if e'.running then
          .cont (mkFrameState e' b.memCap) (mkFrameBuffers b.memCap) (e'.message, e'.state, e'.substate)
        else
          match e'.error with
          | none => .halted (.returned e'.gas e'.output (e'.message, e'.state, e'.substate))
          | some .revert => .halted (.reverted e'.gas e'.output (e'.message, e'.state, e'.substate))
          | some _ => .halted (.exceptional (e'.message, e'.state, e'.substate)) := by
      unfold refHostStep
      simp only [hrec, hwithin, ↓reduceDIte, hhs]
    by_cases hr' : e'.running = true
    · simp only [hr', ↓reduceIte] at hstepEval ⊢
      obtain ⟨herr', hout', hpc', hcode', hvjd', hmsg', hrd'⟩ := hbnds.contInv hr'
      have hbud' : e'.gas + memoryGasCost e'.memory.size ≤ mainnetMaxGas :=
        Nat.le_trans hbud.budgetLe hbudget
      have hmemLe' : e'.memory.size ≤ maxAlignedMemCap := hmemLeCap e' hbud.memAligned hbud'
      refine ⟨mkFrameState e' b.memCap, mkFrameBuffers b.memCap,
        (e'.message, e'.state, e'.substate), hstepEval, hcap, ?_, ⟨rfl, rfl, rfl⟩⟩
      rw [hcap]
      exact frameRel_mkFrameState e' maxAlignedMemCap hr' herr' hout'
        (by have := hrel.codeBound; omega) (by unfold mainnetMaxGas at hbud'; omega)
        hbud.memAligned hmemLe' (by unfold maxAlignedMemCap; decide)
        (by unfold maxAlignedMemCap; decide)
        (by rw [hcode']; exact hrel.codeBound)
        (by rw [hmsg']; exact hrel.calldataBound) hrd'
        (by rw [hvjd', hcode']; exact hrel.jdConsistent)
    · have hrf0 : e'.running = false := Bool.eq_false_iff.mpr hr'
      simp only [hrf0, Bool.false_eq_true, ↓reduceIte] at hstepEval ⊢
      rcases hbnds.haltInv hrf0 with herrNone | herrRev | ⟨err, herrSome, hneRev, hgas0, houtEmpty⟩
      · rw [herrNone] at hstepEval
        exact ⟨_, hstepEval, hrf0, herrNone, rfl, rfl, ⟨rfl, rfl, rfl⟩⟩
      · rw [herrRev] at hstepEval
        exact ⟨_, hstepEval, hrf0, herrRev, rfl, rfl, ⟨rfl, rfl, rfl⟩⟩
      · rw [herrSome] at hstepEval
        cases herrCase : err with
        | revert => exact absurd herrCase hneRev
        | _ =>
          rw [herrCase] at hstepEval
          exact ⟨_, hstepEval, hrf0, ⟨err, herrSome, hneRev⟩, hgas0, houtEmpty, ⟨rfl, rfl, rfl⟩⟩
  cases hstep : EthLib.Execution.Evm.step .fusaka e with
  | error err =>
    have hhs := ethLibHostSingleStep_error runChild hwithin hstep
    rw [hhs]
    by_cases hab : err.aborts
    · simp only [hab, ↓reduceIte] at hhs ⊢
      unfold refHostStep
      simp only [hrec, hwithin, ↓reduceDIte, hhs]
    · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
      simp only [habf, Bool.false_eq_true, ↓reduceIte] at hhs ⊢
      have hne := host_step_error_ne_revert hpre hpc hhost hstep
      have hbud0 : BudgetLe e (exceptionalHalt e err) :=
        ⟨hrel.memAligned, by simp [exceptionalHalt, GasMeter.exhaust]⟩
      exact finishOk (exceptionalHalt e err) hhs hbud0 (hostStepBounds_exceptionalHalt e e hne)
  | ok res =>
    cases res with
    | next e' =>
      have hhs := ethLibHostSingleStep_next runChild hwithin hstep
      rw [hhs]
      have hbud' : BudgetLe e e' := ethlib_step_preserves_gas_plus_memCost hrel.memAligned hstep
      have hbnds := host_step_next_bounds hpre hpc hhost hstep
      exact finishOk e' hhs hbud' hbnds
    | child caller msg resume =>
      have hhs := ethLibHostSingleStep_child runChild hwithin hrel.running hstep
      rw [hhs]
      have hbud_call := ethlib_step_preserves_gas_plus_memCost hrel.memAligned hstep
      dsimp only [StepBudgetProp] at hbud_call
      have ⟨hresOk, hresErr⟩ := host_step_child_resume_bounds hpre hpc hhost hstep
      have hlt : msg.gas < bound :=
        Nat.lt_of_lt_of_le (EthLib.Execution.Evm.step_decreases .fusaka hrel.running hstep).1 hwithin
      cases hrc : runChild caller msg hlt with
      | error err =>
        rw [hrc] at hhs
        unfold refHostStep
        simp only [hrec, hwithin, ↓reduceDIte, hhs]
      | ok ch =>
        rcases ch with ⟨child, hused⟩
        rw [hrc] at hhs
        dsimp only at hhs ⊢
        cases hres : resume child with
        | error err =>
          rw [hres] at hhs
          by_cases hab : err.aborts
          · simp only [hab, ↓reduceIte] at hhs ⊢
            unfold refHostStep
            simp only [hrec, hwithin, ↓reduceDIte, hhs]
          · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
            simp only [habf, Bool.false_eq_true, ↓reduceIte] at hhs ⊢
            have hne := hresErr child err hres
            have hbud0 : BudgetLe e (exceptionalHalt e err) :=
              ⟨hrel.memAligned, by simp [exceptionalHalt, GasMeter.exhaust]⟩
            exact finishOk (exceptionalHalt e err) hhs hbud0 (hostStepBounds_exceptionalHalt e e hne)
        | ok e' =>
          rw [hres] at hhs
          have hbud' : BudgetLe e e' :=
            hbud_call child e' (by simpa [GasMeter.gasHeld] using hused) hres
          have hbnds := hresOk child e' (hchildOut caller msg hlt child hused hrc) hres
          exact finishOk e' hhs hbud' hbnds

/-- **Constructive Memory-Grow Contract Inhabitation (Mainnet)**:
    1. At `b.memCap = maxAlignedMemCap`, `fixedCapOogMemGrower` satisfies the exact
       `MemGrowRefinesEthLib` obligation for every mainnet frame.
    2. For ANY `b.memCap < maxAlignedMemCap`, a concrete grower that resizes to
       `maxAlignedMemCap` satisfies `MemGrowRefinesEthLib` on every mainnet frame. -/
theorem memGrowRefinesEthLib_mainnet_inhabited :
    (∀ (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat),
      FrameRel st b e 4096 →
      b.memCap = maxAlignedMemCap →
      e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas →
      MemNeedsGrowth e b.memCap →
      EthLib.Execution.Evm.step .fusaka e = .error .outOfGas) ∧
    (∃ (memGrow : ConcreteMemGrower),
      ∀ (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat),
        FrameRel st b e 4096 →
        e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas →
        MemNeedsGrowth e b.memCap →
        match memGrow st b with
        | .grown st' b' => b.memCap < b'.memCap ∧ FrameRel st' b' e 4096
        | .outOfGas => EthLib.Execution.Evm.step .fusaka e = .error .outOfGas) := by
  constructor
  · intro _ b e hrel hcap hbud hmg
    rw [hcap] at hmg
    exact mainnet_memNeedsGrowth_is_outOfGas hrel.memAligned hbud hmg
  · let growExact : ConcreteMemGrower := fun st b =>
      if b.memCap < maxAlignedMemCap then
        let pc := readU64 st (regPtr b regPc)
        let sp := readU64 st (regPtr b regSp)
        let gas := readU64 st (regPtr b regGas)
        let memLen := readU64 st (regPtr b regMemLen)
        let codeLen := readU64 st (regPtr b regCodeLen)
        let cdLen := readU64 st (regPtr b regCalldataLen)
        let rdLen := readU64 st (regPtr b regReturndataLen)
        let memExtent := max maxAlignedMemCap 1
        let codeExtent := max codeLen 1
        let cdExtent := max cdLen 1
        let rdExtent := max rdLen 1
        let baseMem := 32864
        let baseCode := baseMem + memExtent
        let baseJd := baseCode + codeExtent
        let baseCd := baseJd + codeExtent
        let baseRd := baseCd + cdExtent
        let st' : State := {
          heap := [
            (0, ⟨16, .array regCount (.scalar (.int false 64)),
              mkRegsCells pc sp gas memLen maxAlignedMemCap codeLen cdLen rdLen, true, false⟩),
            (1, ⟨96, .array 1024 (.scalar (.int false 256)),
              mkStackCells (readStack st b sp).val, true, false⟩),
            (2, ⟨baseMem, .array memExtent ByteArray.byte,
              mkByteCells memLen (fun k => (readU8 st (memBytePtr b k)).toNat), true, false⟩),
            (3, ⟨baseCode, .array codeExtent ByteArray.byte,
              mkByteCells codeLen (fun k => (readU8 st (codeBytePtr b k)).toNat), false, false⟩),
            (4, ⟨baseJd, .array codeExtent ByteArray.byte,
              mkByteCells codeLen (fun k => (readU8 st (jdBytePtr b k)).toNat), true, false⟩),
            (5, ⟨baseCd, .array cdExtent ByteArray.byte,
              mkByteCells cdLen (fun k => (readU8 st (calldataBytePtr b k)).toNat), false, false⟩),
            (6, ⟨baseRd, .array rdExtent ByteArray.byte,
              mkByteCells rdLen (fun k => (readU8 st (returndataBytePtr b k)).toNat), false, false⟩)
          ]
          nextId := 7
          nextAddress := baseRd + rdExtent
        }
        .grown st' (mkFrameBuffers maxAlignedMemCap)
      else .outOfGas
    refine ⟨growExact, ?_⟩
    intro st b e hrel hbud hmg
    dsimp only [growExact]
    by_cases hlt : b.memCap < maxAlignedMemCap
    · simp only [hlt, ↓reduceIte]
      have hpc : readU64 st (regPtr b regPc) = e.pc := by simp [readU64, hrel.pcEq]
      have hsp : readU64 st (regPtr b regSp) = e.stack.val.length := by simp [readU64, hrel.spEq]
      have hgas : readU64 st (regPtr b regGas) = e.gas := by simp [readU64, hrel.gasEq]
      have hml : readU64 st (regPtr b regMemLen) = e.memory.size := by simp [readU64, hrel.memLenEq]
      have hcl : readU64 st (regPtr b regCodeLen) = e.code.size := by simp [readU64, hrel.codeLenEq]
      have hcdl : readU64 st (regPtr b regCalldataLen) = e.message.data.size := by
        simp [readU64, hrel.calldataLenEq]
      have hrdl : readU64 st (regPtr b regReturndataLen) = e.returnData.size := by
        simp [readU64, hrel.returndataLenEq]
      have hstk : (readStack st b e.stack.val.length).val = e.stack.val :=
        congrArg Subtype.val (readStack_eq hrel.stackEq)
      have hmemB : mkByteCells e.memory.size (fun k => (readU8 st (memBytePtr b k)).toNat) =
          mkByteCells e.memory.size (fun k => (byteAt e.memory k).toNat) := by
        unfold mkByteCells
        refine List.map_congr_left ?_
        intro k hk
        simp only [List.mem_range] at hk
        simp only [readU8, hrel.memEq k hk, Int.toNat_natCast, UInt8.ofNat_toNat]
      have hcodeB : mkByteCells e.code.size (fun k => (readU8 st (codeBytePtr b k)).toNat) =
          mkByteCells e.code.size (fun k => (byteAt e.code k).toNat) := by
        unfold mkByteCells
        refine List.map_congr_left ?_
        intro k hk
        simp only [List.mem_range] at hk
        simp only [readU8, hrel.codeEq k hk, Int.toNat_natCast, UInt8.ofNat_toNat]
      have hjdB : mkByteCells e.code.size (fun k => (readU8 st (jdBytePtr b k)).toNat) =
          mkByteCells e.code.size (fun k => if isValidJumpDest e.validJumpDestinations k then 1 else 0) := by
        unfold mkByteCells
        refine List.map_congr_left ?_
        intro k hk
        simp only [List.mem_range] at hk
        simp only [readU8, hrel.jdEq k hk]
        split <;> rfl
      have hcdB : mkByteCells e.message.data.size (fun k => (readU8 st (calldataBytePtr b k)).toNat) =
          mkByteCells e.message.data.size (fun k => (byteAt e.message.data k).toNat) := by
        unfold mkByteCells
        refine List.map_congr_left ?_
        intro k hk
        simp only [List.mem_range] at hk
        simp only [readU8, hrel.calldataEq k hk, Int.toNat_natCast, UInt8.ofNat_toNat]
      have hrdB : mkByteCells e.returnData.size (fun k => (readU8 st (returndataBytePtr b k)).toNat) =
          mkByteCells e.returnData.size (fun k => (byteAt e.returnData k).toNat) := by
        unfold mkByteCells
        refine List.map_congr_left ?_
        intro k hk
        simp only [List.mem_range] at hk
        simp only [readU8, hrel.returndataEq k hk, Int.toNat_natCast, UInt8.ofNat_toNat]
      refine ⟨hlt, ?_⟩
      have hstEq : ({
          heap := [
            (0, ⟨16, .array regCount (.scalar (.int false 64)),
              mkRegsCells (readU64 st (regPtr b regPc)) (readU64 st (regPtr b regSp))
                (readU64 st (regPtr b regGas)) (readU64 st (regPtr b regMemLen))
                maxAlignedMemCap (readU64 st (regPtr b regCodeLen))
                (readU64 st (regPtr b regCalldataLen)) (readU64 st (regPtr b regReturndataLen)), true, false⟩),
            (1, ⟨96, .array 1024 (.scalar (.int false 256)),
              mkStackCells (readStack st b (readU64 st (regPtr b regSp))).val, true, false⟩),
            (2, ⟨32864, .array (max maxAlignedMemCap 1) ByteArray.byte,
              mkByteCells (readU64 st (regPtr b regMemLen)) (fun k => (readU8 st (memBytePtr b k)).toNat), true, false⟩),
            (3, ⟨32864 + max maxAlignedMemCap 1, .array (max (readU64 st (regPtr b regCodeLen)) 1) ByteArray.byte,
              mkByteCells (readU64 st (regPtr b regCodeLen)) (fun k => (readU8 st (codeBytePtr b k)).toNat), false, false⟩),
            (4, ⟨32864 + max maxAlignedMemCap 1 + max (readU64 st (regPtr b regCodeLen)) 1,
              .array (max (readU64 st (regPtr b regCodeLen)) 1) ByteArray.byte,
              mkByteCells (readU64 st (regPtr b regCodeLen)) (fun k => (readU8 st (jdBytePtr b k)).toNat), true, false⟩),
            (5, ⟨32864 + max maxAlignedMemCap 1 + max (readU64 st (regPtr b regCodeLen)) 1 +
              max (readU64 st (regPtr b regCodeLen)) 1,
              .array (max (readU64 st (regPtr b regCalldataLen)) 1) ByteArray.byte,
              mkByteCells (readU64 st (regPtr b regCalldataLen)) (fun k => (readU8 st (calldataBytePtr b k)).toNat), false, false⟩),
            (6, ⟨32864 + max maxAlignedMemCap 1 + max (readU64 st (regPtr b regCodeLen)) 1 +
              max (readU64 st (regPtr b regCodeLen)) 1 + max (readU64 st (regPtr b regCalldataLen)) 1,
              .array (max (readU64 st (regPtr b regReturndataLen)) 1) ByteArray.byte,
              mkByteCells (readU64 st (regPtr b regReturndataLen)) (fun k => (readU8 st (returndataBytePtr b k)).toNat), false, false⟩)
          ]
          nextId := 7
          nextAddress := 32864 + max maxAlignedMemCap 1 + max (readU64 st (regPtr b regCodeLen)) 1 +
            max (readU64 st (regPtr b regCodeLen)) 1 + max (readU64 st (regPtr b regCalldataLen)) 1 +
            max (readU64 st (regPtr b regReturndataLen)) 1
        } : State) = mkFrameState e maxAlignedMemCap := by
        simp only [hpc, hsp, hgas, hml, hcl, hcdl, hrdl, hstk, hmemB, hcodeB, hjdB, hcdB, hrdB,
          mkFrameState, mkFrameStateWithJd]
      rw [hstEq]
      exact frameRel_mkFrameState e maxAlignedMemCap hrel.running hrel.noError hrel.noOutput
        hrel.pcBound hrel.gasBound hrel.memAligned (by have := hrel.memLeCap; omega)
        (by unfold maxAlignedMemCap; decide) (by unfold maxAlignedMemCap; decide)
        hrel.codeBound hrel.calldataBound hrel.returndataBound hrel.jdConsistent
    · simp only [hlt, ↓reduceIte]
      have hcapEq : b.memCap = maxAlignedMemCap := by
        have h1 := hrel.memCapAligned
        have h2 := hrel.memCapLimit
        unfold maxAlignedMemCap at hlt ⊢; omega
      rw [hcapEq] at hmg
      exact mainnet_memNeedsGrowth_is_outOfGas hrel.memAligned hbud hmg

/-! ## 5. Concrete End-to-End Witness Crossing Host ↔ Zig Boundary -/

/-- Concrete mixed Host + Zig EVM program:
    `CALLVALUE (0x34) [HOST]; PUSH1 42; ADD; PUSH0; MSTORE; PUSH1 32; PUSH0; RETURN [ZIG]`. -/
def demoCode : ByteArray :=
  ByteArray.mk #[0x34, 0x60, 0x2a, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3]

/-- Expected 32-byte big-endian return buffer encoding `100 + 42 = 142 = 0x8e`. -/
def demoExpectedOutput : ByteArray :=
  ByteArray.mk ((Array.replicate 31 (0 : UInt8)).push 0x8e)

/-- Concrete Fusaka block environment for the end-to-end witness. -/
def demoBlockEnv : BlockEnvironment .fusaka where
  chainId := 1
  coinbase := Vector.replicate 20 0
  number := 1
  gasLimit := 36_000_000
  timestamp := 1_700_000_000
  difficulty := 0
  blockHashes := []
  baseFeePerGas := fun _ => 1
  prevRandao := fun _ => Vector.replicate 32 0
  excessBlobGas := fun _ => 0
  parentBeaconBlockRoot := fun _ => Vector.replicate 32 0
  slotNumber := fun h => absurd h (by decide)

/-- Concrete Fusaka transaction environment for the end-to-end witness. -/
def demoTxEnv : TransactionEnvironment .fusaka where
  origin := Vector.replicate 20 0
  gasPrice := 1
  blobVersionedHashes := fun _ => []

/-- Concrete Fusaka message with `callvalue = 100`, `gas = 1000`, `code = demoCode`. -/
def demoMessage : Message .fusaka where
  blockEnv := demoBlockEnv
  txEnv := demoTxEnv
  caller := Vector.replicate 20 0
  target := some (Vector.replicate 20 1)
  currentTarget := Vector.replicate 20 1
  gas := 1000
  value := 100
  data := .empty
  codeAddress := some (Vector.replicate 20 1)
  code := demoCode
  depth := 0
  shouldTransferValue := false
  isStatic := false
  disablePrecompiles := false

/-- Concrete empty `TransactionState` for the end-to-end witness. -/
def demoState : TransactionState :=
  TransactionState.ofBlock ⟨⟨∅, ∅, ∅⟩, ∅, ∅, ∅, ∅⟩

/-- Concrete initial `EthLib.Execution.Evm.Evm .fusaka Nat` frame for `demoMessage`. -/
def demoEvm0 : Evm .fusaka Nat :=
  startFrame demoMessage demoState .empty 1000

/-- Concrete initial host state `(demoMessage, demoState, .empty)`. -/
def demoHost0 : RefHostState := (demoMessage, demoState, .empty)

/-- Trivial child runner returning an error (never reached by `demoCode`, which has no `CALL`/`CREATE`). -/
def noChildRunner : MessageRunner .fusaka Nat 1000 :=
  fun _ _ _ => .error (.unspecifiedOpcode 0xff)

private theorem demoEvm_runFrame_exact :
    ∃ eFinal,
      EthLib.Execution.Evm.runFrame (EthLib.Execution.Evm.step .fusaka)
        (EthLib.Execution.Evm.step_decreases .fusaka) 1000 noChildRunner demoEvm0 (Nat.le_refl 1000) =
        .ok eFinal ∧
      eFinal.running = false ∧
      eFinal.error = none ∧
      eFinal.gas = 979 ∧
      eFinal.output = demoExpectedOutput ∧
      eFinal.message = demoMessage ∧
      eFinal.state = demoState ∧
      eFinal.substate = .empty := by
  let e1 : Evm .fusaka Nat := { demoEvm0 with pc := 1, stack := ⟨[100], by decide⟩, gas := 998 }
  let e2 : Evm .fusaka Nat := { e1 with pc := 3, stack := ⟨[42, 100], by decide⟩, gas := 995 }
  let e3 : Evm .fusaka Nat := { e2 with pc := 4, stack := ⟨[142], by decide⟩, gas := 992 }
  let e4 : Evm .fusaka Nat := { e3 with pc := 5, stack := ⟨[0, 142], by decide⟩, gas := 990 }
  let e5 : Evm .fusaka Nat := { e4 with pc := 6, stack := ⟨[], by decide⟩, memory := demoExpectedOutput, gas := 984 }
  let e6 : Evm .fusaka Nat := { e5 with pc := 8, stack := ⟨[32], by decide⟩, gas := 981 }
  let e7 : Evm .fusaka Nat := { e6 with pc := 9, stack := ⟨[0, 32], by decide⟩, gas := 979 }
  let e8 : Evm .fusaka Nat := { e7 with stack := ⟨[], by decide⟩, output := demoExpectedOutput, running := false }
  have hs0 : EthLib.Execution.Evm.step .fusaka demoEvm0 = .ok (.next e1) := rfl
  have hs1 : EthLib.Execution.Evm.step .fusaka e1 = .ok (.next e2) := rfl
  have hs2 : EthLib.Execution.Evm.step .fusaka e2 = .ok (.next e3) := rfl
  have hs3 : EthLib.Execution.Evm.step .fusaka e3 = .ok (.next e4) := rfl
  have hs4 : EthLib.Execution.Evm.step .fusaka e4 = .ok (.next e5) := by
    have hmemEq : memoryWrite (memoryExtend ByteArray.empty 32) 0 (wordBytes (142 : U256)) =
        demoExpectedOutput := by decide
    have hstep4 : EthLib.Execution.Evm.step .fusaka e4 = .ok (.next { e4 with
        pc := 6
        stack := ⟨[], by decide⟩
        memory := memoryWrite (memoryExtend ByteArray.empty 32) 0 (wordBytes (142 : U256))
        gas := 984 }) := by
      unfold EthLib.Execution.Evm.step
      simp only [e4, e3, e2, e1, demoEvm0, startFrame, demoMessage, demoCode,
        instruction, stackOnlyStep, controlFlowStep, memoryDataStep, Op.ofByte,
        show (5 : Nat) < (⟨#[0x34, 0x60, 0x2a, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3]⟩ : ByteArray).size by decide,
        ↓reduceDIte]
      rfl
    rw [hstep4, hmemEq]
  have hs5 : EthLib.Execution.Evm.step .fusaka e5 = .ok (.next e6) := rfl
  have hs6 : EthLib.Execution.Evm.step .fusaka e6 = .ok (.next e7) := rfl
  have hs7 : EthLib.Execution.Evm.step .fusaka e7 = .ok (.next e8) := by
    have hmemExt0 : memoryExtend demoExpectedOutput 0 = demoExpectedOutput := by decide
    have hmemRd : memoryReadBytes demoExpectedOutput 0 32 = demoExpectedOutput := by decide
    have hstep7 : EthLib.Execution.Evm.step .fusaka e7 = .ok (.next { e7 with
        stack := ⟨[], by decide⟩
        memory := memoryExtend demoExpectedOutput 0
        output := memoryReadBytes (memoryExtend demoExpectedOutput 0) 0 32
        running := false }) := by
      unfold EthLib.Execution.Evm.step
      simp only [e7, e6, e5, e4, e3, e2, e1, demoEvm0, startFrame, demoMessage, demoCode,
        instruction, stackOnlyStep, controlFlowStep, memoryDataStep, returnOpStep, Op.ofByte,
        show (9 : Nat) < (⟨#[0x34, 0x60, 0x2a, 0x01, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3]⟩ : ByteArray).size by decide,
        ↓reduceDIte]
      rfl
    rw [hstep7, hmemExt0, hmemRd]
  obtain ⟨hw1, _, hr0⟩ := runFrame_step_next noChildRunner (Nat.le_refl 1000) rfl hs0
  obtain ⟨hw2, _, hr1⟩ := runFrame_step_next noChildRunner hw1 rfl hs1
  obtain ⟨hw3, _, hr2⟩ := runFrame_step_next noChildRunner hw2 rfl hs2
  obtain ⟨hw4, _, hr3⟩ := runFrame_step_next noChildRunner hw3 rfl hs3
  obtain ⟨hw5, _, hr4⟩ := runFrame_step_next noChildRunner hw4 rfl hs4
  obtain ⟨hw6, _, hr5⟩ := runFrame_step_next noChildRunner hw5 rfl hs5
  obtain ⟨hw7, _, hr6⟩ := runFrame_step_next noChildRunner hw6 rfl hs6
  obtain ⟨hw8, _, hr7⟩ := runFrame_step_next noChildRunner hw7 rfl hs7
  have hr8 := runFrame_not_running noChildRunner hw8 rfl
  refine ⟨e8, ?_, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  exact hr0.trans (hr1.trans (hr2.trans (hr3.trans (hr4.trans (hr5.trans (hr6.trans (hr7.trans hr8)))))))

/-- **End-to-End Concrete Witness Crossing Host ↔ Zean-Lifted Zig Boundary**:
    1. Executes actual Zean-lifted Zig `fn_mark_jump_dests` on an uninitialized `validJd` buffer
       for `demoCode = CALLVALUE; PUSH1 42; ADD; PUSH0; MSTORE; PUSH1 32; PUSH0; RETURN`.
    2. Executes `GuillotineFrameExec (refHostStep noChildRunner) fixedCapOogMemGrower`
       (actual Zean-lifted Zig `fn_evm_run` interleaved with Host `CALLVALUE(100)`).
    3. Produces the exact concrete outcome `.returned 979 demoExpectedOutput demoHost0`,
       where `demoExpectedOutput.size = 32` and `byteAt demoExpectedOutput 31 = 0x8e` (`142`). -/
theorem e2e_mixed_host_and_zig_program :
    let rawSt := mkRawInitFrameState demoMessage demoState .empty maxAlignedMemCap
    let b := mkFrameBuffers maxAlignedMemCap
    let codeView : ByteArray.View := ⟨b.codeAddr, demoCode.size⟩
    let destsView : ByteArray.View := ⟨b.validJdAddr, demoCode.size⟩
    ∃ fuel st0,
      GuillotineZean.EvmLoopOps.Generated.fn_mark_jump_dests.runFuel fuel
        [codeView.pointer false true, u64Val demoCode.size, destsView.pointer true true] rawSt =
        .finished (.ok (.scalar .unit)) st0 ∧
      GuillotineFrameExec (refHostStep noChildRunner) fixedCapOogMemGrower st0 b demoHost0
        (.returned 979 demoExpectedOutput demoHost0) ∧
      demoExpectedOutput.size = 32 ∧
      byteAt demoExpectedOutput 31 = 0x8e := by
  intro rawSt b codeView destsView
  obtain ⟨fuel, st0, hjdRun, hrel0⟩ :=
    frameRel_init_via_markJumpDests demoMessage demoState .empty maxAlignedMemCap
      (by decide) (by unfold maxAlignedMemCap; decide) (by unfold maxAlignedMemCap; decide)
      (by decide) (by decide)
  obtain ⟨hlocal, hhost⟩ := hostRefinesEthLibFixedCap_inhabited noChildRunner
    (fun _ _ _ _ _ h => by simp [noChildRunner] at h)
  have hbud0 : demoEvm0.gas + memoryGasCost demoEvm0.memory.size ≤ mainnetMaxGas := by
    unfold demoEvm0 mainnetMaxGas; decide
  obtain ⟨out, hexec, href⟩ :=
    guillotine_runFrame_mainnet_refines_ethlib RefWorldRel noChildRunner (refHostStep noChildRunner)
      hlocal hhost st0 b demoHost0 demoEvm0 hrel0 rfl hbud0 ⟨rfl, rfl, rfl⟩ (Nat.le_refl 1000)
  obtain ⟨eFinal, hrfEq, hrunF, herrF, hgasF, houtF, hmsgF, hstF, hsubF⟩ := demoEvm_runFrame_exact
  rw [hrfEq] at href
  cases out with
  | returned gas output hFinal =>
    obtain ⟨_, _, hgasEq, houtEq, hwEq⟩ := href
    have hgas979 : gas = 979 := hgasEq.trans hgasF
    have houtExp : output = demoExpectedOutput := houtEq.trans houtF
    have hhEq : hFinal = demoHost0 := by
      rcases hFinal with ⟨mF, sF, subF⟩
      rcases hwEq with ⟨hmF, hsF, hsubF2⟩
      exact Prod.ext (hmF.trans hmsgF) (Prod.ext (hsF.trans hstF) (hsubF2.trans hsubF))
    subst hgas979; subst houtExp; subst hhEq
    exact ⟨fuel, st0, hjdRun, hexec, by decide, by decide⟩
  | reverted _ _ _ =>
    obtain ⟨_, hrev, _, _, _⟩ := href
    rw [herrF] at hrev; cases hrev
  | exceptional _ =>
    obtain ⟨_, ⟨err, herrS, _⟩, _, _, _⟩ := href
    rw [herrF] at herrS; cases herrS
  | aborted => exact False.elim href

end GuillotineEthLib.NonVacuity
