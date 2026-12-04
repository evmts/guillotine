/-
  GuillotineEthLib.StepStackCtrl

  Verified `MemoryCallMachine.Steps` contracts (under `ResourcePolicy.reuse`)
  for functions 14, 15, and 16 in `GuillotineZean.EvmStep.Generated.functions`:
    - `FunctionId.fn_loadBeWord` (id 14): big-endian zero-padded word loader
      matching `EthLib.Execution.Evm.loadWord` and `pushData`
    - `FunctionId.fn_stepStack` (id 15): `POP` (`0x50`), `PUSH0..PUSH32` (`0x5f..0x7f`),
      `DUP1..DUP16` (`0x80..0x8f`), `SWAP1..SWAP16` (`0x90..0x9f`)
    - `FunctionId.fn_stepControlFlow` (id 16): `JUMP` (`0x56`), `JUMPI` (`0x57`),
      `PC` (`0x58`), `MSIZE` (`0x59`), `GAS` (`0x5a`), `JUMPDEST` (`0x5b`)

  Zero `sorry`, zero custom axioms.
-/
import GuillotineEthLib.StepArithCmp

namespace GuillotineEthLib.StepStackCtrl

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.EvmStep
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepPureOpsA
open GuillotineEthLib.StepArithCmp
open EthLib.Base (U256 byteAt bytesToNat)
open EthLib.Execution.Evm

set_option maxHeartbeats 3200000

/-! ## Shared ByteArray.Region, allocation, and EthLib bridge helpers -/

theorem region_elementPointer {st : State} {view : ByteArray.View} {write mutable : Bool} {index : Nat}
    (hvalid : st.valid = true) (hcap : ByteArray.Region st view write)
    (hinside : index < view.length) :
    Memory.elementPointer st (view.pointer mutable true) index = .ok (view.pointer mutable false index) := by
  obtain ⟨cell0, hacc0⟩ := ByteArray.Region.range_access hvalid hcap (Nat.zero_le _)
  obtain ⟨cell2, hacc2, _⟩ := ByteArray.Region.range hvalid (ByteArray.Region.readable hcap)
    (by omega : index + 0 ≤ view.length) (.inl (by omega))
  obtain ⟨cell1, _, _, _, hacc1⟩ := ByteArray.Region.access hvalid (ByteArray.Region.readable hcap) hinside
  obtain ⟨layout, cell, found, shaped, _, start, bound, _⟩ := hcap
  obtain ⟨_, basePos, actual, actualShape, _, bounded, limit⟩ := Memory.valid_lookup st _ cell hvalid found
  cases Option.some.inj (actualShape.symm.trans shaped)
  have hcell0 : cell0 = cell := by
    simp [Memory.access, found, shaped] at hacc0
    split at hacc0
    · cases hacc0
    · cases hacc0; rfl
  subst cell0
  have hraw : ¬((cell.base : Int) + (view.address.offset : Int) + (index * 1 : Nat) < 0 ∨
      (cell.base : Int) + (view.address.offset : Int) + (index * 1 : Nat) ≥ Memory.addressLimit) := by omega
  have hlow : ¬((cell.base : Int) + (view.address.offset : Int) + (index * 1 : Nat) < (cell.base : Int)) := by omega
  have hoff : ((cell.base : Int) + (view.address.offset : Int) + (index * 1 : Nat)).toNat - cell.base =
      view.address.offset + index := by omega
  have hshift : Memory.offsetPointer st false (view.pointer mutable true) index =
      .ok (view.pointer mutable true index) := by
    simp only [ByteArray.View.at] at hacc2
    simp only [ByteArray.View.pointer, ByteArray.View.at, Nat.add_zero, Memory.offsetPointer,
      ByteArray.byte, Ty.layout, Ty.leafLayout, Nat.reduceEqDiff, Bool.false_eq_true, ↓reduceIte,
      hacc0, bind, Except.bind, ite_eq_right hraw, ite_eq_right hlow, hoff, hacc2]
  have hcompat : Memory.pointerCompatible ByteArray.byte ByteArray.byte = true := by decide
  have hperm_b : (mutable && !mutable) = false := by cases mutable <;> rfl
  have hcast : Memory.pointerCast st (.pointer mutable false ByteArray.byte) (view.pointer mutable true index) =
      .ok (view.pointer mutable false index) := by
    simp only [ByteArray.View.pointer, Memory.pointerCast, hperm_b, hcompat, Bool.not_true,
      Bool.or_self, Bool.false_eq_true, ↓reduceIte, ByteArray.byte, Ty.layout, Ty.leafLayout,
      Nat.reduceEqDiff, hacc1, bind, Except.bind]
  simp only [Memory.elementPointer, ByteArray.View.pointer, ByteArray.View.at, Nat.add_zero] at hshift hcast ⊢
  rw [hshift]
  simpa [bind, Except.bind] using hcast

theorem alloc_ty_ok (st : State) (ty : Ty) (sz al : Nat)
    (hlayout : ty.layout = some ⟨sz, al⟩) (hsz : 0 < sz) (hal : 0 < al)
    (hvalid : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + (al + sz) < Memory.addressLimit) :
    ∃ after, Memory.allocate st ty = .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, after) ∧
      after.valid = true ∧
      after.nextId = st.nextId + 1 ∧
      after.nextAddress ≤ st.nextAddress + (al + sz) ∧
      0 < after.nextAddress ∧
      (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) ∧
      ∃ cell, after.heap.lookup st.nextId = some cell ∧ cell.type = ty ∧ cell.writable = true := by
  let base := st.nextAddress + (al - st.nextAddress % al) % al
  have hmod_lt : st.nextAddress % al < al := Nat.mod_lt st.nextAddress hal
  have hbase_le : base ≤ st.nextAddress + al := by
    dsimp only [base]
    have : (al - st.nextAddress % al) % al ≤ al := Nat.le_of_lt (Nat.mod_lt _ hal)
    omega
  have hbase_pos : 0 < base := by dsimp only [base]; omega
  have hlimit : ¬(base = 0 ∨ base + sz ≥ Memory.addressLimit) := by omega
  let cell : Allocation := ⟨base, ty, [], true, true⟩
  let after : State := ⟨(st.nextId, cell) :: st.heap, st.nextId + 1, base + sz⟩
  have halloc : Memory.allocate st ty =
      .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, after) := by
    simp only [Memory.allocate, hvalid, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hlayout]
    change (if base = 0 ∨ base + sz ≥ Memory.addressLimit then
      (Except.error Fault.outOfMemory : Except Fault (Value × State))
      else .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, after)) = _
    rw [ite_eq_right hlimit]
  refine ⟨after, halloc, Memory.allocate_preserves_valid st ty _ after halloc, rfl,
    by dsimp only [after]; omega, by dsimp only [after]; omega, ?_,
    ⟨cell, by simp [after, Heap.lookup_cons], rfl, rfl⟩⟩
  intro id hid
  simp [after, Heap.lookup_cons, show st.nextId ≠ id by omega]

private theorem heap_lookup_replace_other' (h : Heap) (id id' : Nat) (c : Allocation) (hne : id ≠ id') :
    (h.replace id c).lookup id' = h.lookup id' := by
  induction h with
  | nil => rfl
  | cons hd tl ih =>
    rcases hd with ⟨k, old⟩
    by_cases hk : k = id
    · subst hk; simp [Heap.replace_cons, Heap.lookup_cons, hne, ih]
    · by_cases hk' : k = id'
      · subst hk'; simp [Heap.replace_cons, Heap.lookup_cons, hk]
      · simp [Heap.replace_cons, Heap.lookup_cons, hk, hk', ih]

theorem store_root_ok (st : State) (id : Nat) (ty : Ty) (v : Value) (sz al : Nat)
    (hlayout : ty.layout = some ⟨sz, al⟩)
    (hsz : 0 < sz) (hvalid : st.valid = true)
    (hv_valid : v.valid = true) (hv_ty : v.type = ty)
    (hv_leaves : v.leaves = [(0, v)])
    (hacc_view : Memory.acceptsView ty 0 ty = true)
    (hleaf : Memory.leafType ty 0 = some ty)
    (hcell : ∃ c, st.heap.lookup id = some c ∧ c.type = ty ∧ c.writable = true) :
    ∃ after, Memory.store st (.pointer (.pointer true false ty) ⟨id, 0⟩) v = .ok after ∧
      after.valid = true ∧ after.nextId = st.nextId ∧ after.nextAddress = st.nextAddress ∧
      Memory.load after (.pointer (.pointer true false ty) ⟨id, 0⟩) = .ok v ∧
      (∀ q, q ≠ id → after.heap.lookup q = st.heap.lookup q) ∧
      (∃ cell, after.heap.lookup id = some cell ∧ cell.type = ty ∧ cell.writable = true) := by
  obtain ⟨c, hlu, hcty, hcw⟩ := hcell
  have hacc_w : Memory.access st ⟨id, 0⟩ ⟨sz, al⟩ true = .ok c :=
    Memory.root_access st id c ⟨sz, al⟩ true hvalid hlu (by rw [hcty]; exact hlayout)
      hsz (fun _ => hcw)
  have hhas : v.hasType ty = true := by simp [Value.hasType, hv_ty, hv_valid]
  have hwrite : c.cells.write c.type 0 v = .ok (c.cells.set 0 v) := by
    rw [hcty]
    simp [Cells.write, hv_leaves, hv_ty, hv_valid, hacc_view, Memory.leafFits, hleaf]
  let c' : Allocation := { c with cells := c.cells.set 0 v }
  let after : State := { st with heap := st.heap.replace id c' }
  have hst : Memory.store st (.pointer (.pointer true false ty) ⟨id, 0⟩) v = .ok after :=
    Memory.store_of_access st ty ⟨id, 0⟩ ⟨sz, al⟩ c _ v hhas hlayout hacc_w hwrite
  have hval_after := Memory.store_preserves_valid st _ _ after hvalid hst
  have hload_w := Memory.load_after_store st _ _ after hst
  have hlu' : after.heap.lookup id = some c' := Memory.Heap.lookup_replace st.heap id c c' hlu
  refine ⟨after, hst, hval_after, rfl, rfl, hload_w,
    fun q hne => heap_lookup_replace_other' st.heap id q c' (Ne.symm hne),
    ⟨c', hlu', hcty, hcw⟩⟩

/-! ## Pure word & EthLib specification lemmas -/

theorem bufferRead_succ (data : ByteArray) (start n : Nat) :
    bufferRead data start (n + 1) = bufferRead data start n ++ [byteAt data (start + n)] := by
  simp [bufferRead, List.range_succ]

theorem bytesToNat_append_singleton (bs : List UInt8) (b : UInt8) :
    bytesToNat (bs ++ [b]) = bytesToNat bs * 256 + b.toNat := by
  simp [bytesToNat, List.foldl_append]

theorem u256_shl8_or_byte (a : Nat) (b : UInt8) :
    (BitVec.ofNat 256 a <<< 8) ||| BitVec.ofNat 256 b.toNat =
      BitVec.ofNat 256 (a * 256 + b.toNat) := by
  have hb : b.toNat < 256 := b.toNat_lt
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  simp only [BitVec.getLsbD_or, BitVec.getLsbD_shiftLeft, BitVec.getLsbD_ofNat, hi,
    Bool.true_and, decide_eq_true_eq]
  have hpow : 256 = 2 ^ 8 := by decide
  rw [hpow, Nat.mul_comm a (2 ^ 8), Nat.add_comm]
  by_cases h8 : i < 8
  · have hge : ¬ 8 ≤ i := by omega
    have hpow_split : 2 ^ 8 = 2 ^ i * 2 ^ (8 - i) := by rw [← Nat.pow_add]; congr 1; omega
    have hdiv : (b.toNat + 2 ^ 8 * a) / 2 ^ i = b.toNat / 2 ^ i + 2 ^ (8 - i) * a := by
      have hpos : 0 < 2 ^ i := Nat.pow_pos (by decide)
      rw [hpow_split, Nat.mul_assoc, Nat.add_mul_div_left _ _ hpos]
    have heven : ∃ m, 2 ^ (8 - i) = 2 * m := by
      have : 8 - i = (7 - i) + 1 := by omega
      rw [this, Nat.pow_succ]; exact ⟨2 ^ (7 - i), Nat.mul_comm _ 2⟩
    obtain ⟨m, hm⟩ := heven
    have hmod2 : (b.toNat / 2 ^ i + 2 ^ (8 - i) * a) % 2 = (b.toNat / 2 ^ i) % 2 := by
      rw [hm, Nat.mul_assoc, Nat.add_mul_mod_self_left]
    have htest : (b.toNat + 2 ^ 8 * a).testBit i = b.toNat.testBit i := by
      simp only [Nat.testBit, Nat.shiftRight_eq_div_pow, hdiv, Nat.one_and_eq_mod_two, hmod2]
    simp [h8, htest]
  · have hge : 8 ≤ i := by omega
    have hi8 : i - 8 < 256 := by omega
    have hb_lt_pow : b.toNat < 2 ^ i :=
      Nat.lt_of_lt_of_le (by omega : b.toNat < 2 ^ 8) (Nat.pow_le_pow_right (by decide) hge)
    have hb0 : b.toNat.testBit i = false := by
      simp only [Nat.testBit, Nat.shiftRight_eq_div_pow, Nat.div_eq_of_lt hb_lt_pow]; rfl
    have hdiv : (b.toNat + 2 ^ 8 * a) / 2 ^ i = a / 2 ^ (i - 8) := by
      have hpow_split : 2 ^ i = 2 ^ 8 * 2 ^ (i - 8) := by rw [← Nat.pow_add]; congr 1; omega
      rw [hpow_split, ← Nat.div_div_eq_div_mul, Nat.add_mul_div_left _ _ (by decide : 0 < 2 ^ 8),
        Nat.div_eq_of_lt (by omega : b.toNat < 2 ^ 8), Nat.zero_add]
    have htest : (b.toNat + 2 ^ 8 * a).testBit i = a.testBit (i - 8) := by
      simp only [Nat.testBit, Nat.shiftRight_eq_div_pow, hdiv]
    simp [h8, hi8, hb0, htest]

theorem isValidJumpDest_ge_code_size (code : ByteArray) (dest : Nat) (hge : code.size ≤ dest) :
    isValidJumpDest (validJumpDestinations code) dest = false := by
  unfold isValidJumpDest validJumpDestinations Array.getD
  have hsz : (markJumpDestsFrom code code.size 0 (Vector.replicate code.size false)).toArray.size = code.size := by
    simp
  have hnotlt : ¬ dest < (markJumpDestsFrom code code.size 0 (Vector.replicate code.size false)).toArray.size := by omega
  simp only [hnotlt, ↓reduceDIte]

theorem ethlib_step_of_controlFlow {e : Evm .fusaka Nat} {op : Op}
    {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (hpc : e.pc < e.code.size)
    (hop : Op.ofByte .fusaka (byteAt e.code e.pc) = some op)
    (hso : stackOnlyStep (Meter := Nat) .fusaka op = none)
    (hcf : controlFlowStep (fork := .fusaka) (Meter := Nat) op = some run) :
    EthLib.Execution.Evm.step .fusaka e = .next <$> run e :=
  ethlib_step_of_instruction hpc hop (by unfold instruction; simp [hso, hcf, HOrElse.hOrElse, OrElse.orElse, Option.orElse])

theorem ethlib_step_of_memoryData {e : Evm .fusaka Nat} {op : Op}
    {run : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (hpc : e.pc < e.code.size)
    (hop : Op.ofByte .fusaka (byteAt e.code e.pc) = some op)
    (hso : stackOnlyStep (Meter := Nat) .fusaka op = none)
    (hcf : controlFlowStep (fork := .fusaka) (Meter := Nat) op = none)
    (hmd : memoryDataStep (fork := .fusaka) (Meter := Nat) op = some run) :
    EthLib.Execution.Evm.step .fusaka e = .next <$> run e :=
  ethlib_step_of_instruction hpc hop (by unfold instruction; simp [hso, hcf, hmd, HOrElse.hOrElse, OrElse.orElse, Option.orElse])

theorem ethlib_op_ofByte_push {op : Nat} (hlo : 0x5f ≤ op) (hhi : op ≤ 0x7f) :
    Op.ofByte .fusaka (UInt8.ofNat op) = some (.push ⟨op - 0x5f, by omega⟩) := by
  have hnat : (UInt8.ofNat op).toNat = op := by
    simp [UInt8.toNat, UInt8.ofNat, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (by omega : op < 256)]
  have hdec : Op.decode (UInt8.ofNat op) = some (.push ⟨op - 0x5f, by omega⟩) := by
    unfold Op.decode
    simp only [hnat, hlo, hhi, and_self, ↓reduceDIte]
  unfold Op.ofByte
  rw [hdec]
  dsimp only [Option.filter, Op.since]
  split <;> rfl

theorem ethlib_op_ofByte_dup {op : Nat} (hlo : 0x80 ≤ op) (hhi : op ≤ 0x8f) :
    Op.ofByte .fusaka (UInt8.ofNat op) = some (.dup ⟨op - 0x80, by omega⟩) := by
  have hnat : (UInt8.ofNat op).toNat = op := by
    simp [UInt8.toNat, UInt8.ofNat, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (by omega : op < 256)]
  have hdec : Op.decode (UInt8.ofNat op) = some (.dup ⟨op - 0x80, by omega⟩) := by
    unfold Op.decode
    have hnotp : ¬ (0x5f ≤ op ∧ op ≤ 0x7f) := by omega
    simp only [hnat, hnotp, ↓reduceDIte, hlo, hhi, and_self]
  unfold Op.ofByte; rw [hdec]; rfl

theorem ethlib_op_ofByte_swap {op : Nat} (hlo : 0x90 ≤ op) (hhi : op ≤ 0x9f) :
    Op.ofByte .fusaka (UInt8.ofNat op) = some (.swap ⟨op - 0x90, by omega⟩) := by
  have hnat : (UInt8.ofNat op).toNat = op := by
    simp [UInt8.toNat, UInt8.ofNat, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (by omega : op < 256)]
  have hdec : Op.decode (UInt8.ofNat op) = some (.swap ⟨op - 0x90, by omega⟩) := by
    unfold Op.decode
    have hnotp : ¬ (0x5f ≤ op ∧ op ≤ 0x7f) := by omega
    have hnotd : ¬ (0x80 ≤ op ∧ op ≤ 0x8f) := by omega
    simp only [hnat, hnotp, hnotd, ↓reduceDIte, hlo, hhi, and_self]
  unfold Op.ofByte; rw [hdec]; rfl

/-! ## Theorem 1: `call_loadBeWord` (id 14) -/

private def loadBeLoopBody : Code :=
  match Generated.fn_loadBeWord.body with
  | .bind 0 _ _ (.bind 1 _ _ (.bind 2 _ _ (.bind 3 _ _ (.bind 4 _ _ (.bind 5 _ _
    (.bind 6 _ _ (.bind 7 _ _ (.bind 8 _ _ (.bind 9 _ _ (.bind 10 _ _
    (.block 11 _ (.loop _ 12 body) _))))))))))) => body
  | _ => .ret (.constant (.scalar (.int false 256 0)))

private def loadBeAfter11 : Code :=
  .bind 52 u256Ty (.memory (.load (.local 7))) <|
  .ret (.local 52)

private theorem loadBeWord_body_eq :
    Generated.fn_loadBeWord.body =
      .bind 0 (bytePtrTy false) (.memory (.argument 0)) (
      .bind 1 u64Ty (.memory (.argument 1)) (
      .bind 2 u64Ty (.memory (.argument 2)) (
      .bind 3 u64Ty (.memory (.argument 3)) (
      .bind 4 (.pointer true false (bytePtrTy false)) (.memory (.alloc (bytePtrTy false))) (
      .bind 5 (.scalar .unit) (.memory (.store (.local 4) (.local 0))) (
      .bind 6 (.pointer false false (bytePtrTy false)) (.memory (.pointerCast (.pointer false false (bytePtrTy false)) (.local 4))) (
      .bind 7 (.pointer true false u256Ty) (.memory (.alloc u256Ty)) (
      .bind 8 (.scalar .unit) (.memory (.store (.local 7) (.constant (.scalar (.int false 256 0))))) (
      .bind 9 (.pointer true false u64Ty) (.memory (.alloc u64Ty)) (
      .bind 10 (.scalar .unit) (.memory (.store (.local 9) (.constant (.scalar (.int false 64 0))))) (
      .block 11 (.scalar .unit) (.loop rfl 12 loadBeLoopBody) loadBeAfter11))))))))))) := rfl

private theorem loadBeWord_loop_step {mark : Nat} {args : List Value}
    {env0 : MemoryAir.Env} {stCur : State}
    {bufAddr : Address} {data : ByteArray} {offset n i : Nat}
    {acc : U256}
    (hv : stCur.valid = true) (hpos : 0 < stCur.nextAddress)
    (hroom : stCur.nextAddress + 16 < Memory.addressLimit)
    (hbufLen_lt : data.size < 2 ^ 64) (hoff_lt : offset < 2 ^ 64)
    (hn_le : n ≤ 32) (hi_lt : i < n)
    (hreg : ByteArray.Region stCur ⟨bufAddr, data.size⟩ false)
    (hdata : ∀ idx < data.size,
      Memory.load stCur (.pointer (.pointer false false u8Ty) ⟨bufAddr.allocation, bufAddr.offset + idx⟩) =
        .ok (u8Val (byteAt data idx).toNat))
    (hptrCell : Memory.load stCur (.pointer (.pointer false false (bytePtrTy false)) ⟨mark, 0⟩) =
      .ok (.pointer (bytePtrTy false) bufAddr))
    (haccCell : ∃ c, stCur.heap.lookup (mark + 1) = some c ∧ c.type = u256Ty ∧ c.writable = true)
    (haccVal : Memory.load stCur (.pointer (.pointer true false u256Ty) ⟨mark + 1, 0⟩) = .ok (u256Val acc))
    (hiCell : ∃ c, stCur.heap.lookup (mark + 2) = some c ∧ c.type = u64Ty ∧ c.writable = true)
    (hiVal : Memory.load stCur (.pointer (.pointer true false u64Ty) ⟨mark + 2, 0⟩) = .ok (u64Val i))
    (hmark_lt : mark + 2 < stCur.nextId)
    (hbuf_lt : bufAddr.allocation < mark)
    (he1 : env0 1 = some (u64Val data.size))
    (he2 : env0 2 = some (u64Val offset))
    (he3 : env0 3 = some (u64Val n))
    (he6 : env0 6 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨mark, 0⟩))
    (he7 : env0 7 = some (.pointer (.pointer true false u256Ty) ⟨mark + 1, 0⟩))
    (he9 : env0 9 = some (.pointer (.pointer true false u64Ty) ⟨mark + 2, 0⟩)) :
    let nextAcc : U256 := (acc <<< 8) ||| BitVec.ofNat 256 (byteAt data (offset + i)).toNat
    ∃ envNext stNext,
      Steps Generated.functions
        (.suspended ⟨⟨u256Ty, mark, args, ⟨loadBeLoopBody, env0, stCur,
          [.loop 12 loadBeLoopBody, .block 11 (.scalar .unit) loadBeAfter11]⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u256Ty, mark, args, ⟨loadBeLoopBody, envNext, stNext,
          [.loop 12 loadBeLoopBody, .block 11 (.scalar .unit) loadBeAfter11]⟩⟩, [], .reuse⟩) ∧
      stNext.valid = true ∧ 0 < stNext.nextAddress ∧ stNext.nextAddress ≤ stCur.nextAddress + 4 ∧
      stNext.nextId = stCur.nextId + 1 ∧
      PreservesHeapBounds stCur stNext ∧
      (∀ id < mark, stNext.heap.lookup id = stCur.heap.lookup id) ∧
      ByteArray.Region stNext ⟨bufAddr, data.size⟩ false ∧
      (∀ idx < data.size,
        Memory.load stNext (.pointer (.pointer false false u8Ty) ⟨bufAddr.allocation, bufAddr.offset + idx⟩) =
          .ok (u8Val (byteAt data idx).toNat)) ∧
      Memory.load stNext (.pointer (.pointer false false (bytePtrTy false)) ⟨mark, 0⟩) =
        .ok (.pointer (bytePtrTy false) bufAddr) ∧
      (∃ c, stNext.heap.lookup (mark + 1) = some c ∧ c.type = u256Ty ∧ c.writable = true) ∧
      Memory.load stNext (.pointer (.pointer true false u256Ty) ⟨mark + 1, 0⟩) = .ok (u256Val nextAcc) ∧
      (∃ c, stNext.heap.lookup (mark + 2) = some c ∧ c.type = u64Ty ∧ c.writable = true) ∧
      Memory.load stNext (.pointer (.pointer true false u64Ty) ⟨mark + 2, 0⟩) = .ok (u64Val (i + 1)) ∧
      envNext 1 = some (u64Val data.size) ∧ envNext 2 = some (u64Val offset) ∧
      envNext 3 = some (u64Val n) ∧
      envNext 6 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨mark, 0⟩) ∧
      envNext 7 = some (.pointer (.pointer true false u256Ty) ⟨mark + 1, 0⟩) ∧
      envNext 9 = some (.pointer (.pointer true false u64Ty) ⟨mark + 2, 0⟩) := by
  intro nextAcc
  have hi_lt64 : i < 2 ^ 64 := by omega
  have hn_lt64 : n < 2 ^ 64 := by omega
  have hi1_lt64 : i + 1 < 2 ^ 64 := by omega
  -- Allocate byte slot 17 (`id = stCur.nextId`) and store 0
  obtain ⟨stA, hallocA, hvA, hnidA, hnaA, hposA, hluA, hcellA⟩ :=
    alloc_ty_ok stCur u8Ty 1 1 (by decide) (by decide) (by decide) hv hpos (by omega)
  obtain ⟨stB0, hstoreB0, hvB0, hnidB0, hnaB0, hloadB0, hothB0, hcellB0⟩ :=
    store_root_ok stA stCur.nextId u8Ty (u8Val 0) 1 1 (by decide) (by decide) hvA
      (u8_val_valid (by decide : 0 < 256)) rfl rfl (by decide) (by decide) hcellA
  have hpb_B0 : PreservesHeapBounds stCur stB0 :=
    preservesHeapBounds_trans (preservesHeapBounds_of_alloc hallocA) (preservesHeapBounds_of_store hstoreB0)
  have hlu_cur_B0 : ∀ id < stCur.nextId, stB0.heap.lookup id = stCur.heap.lookup id := fun id hid => by
    rw [hothB0 id (by omega), hluA id hid]
  have hregB0 : ByteArray.Region stB0 ⟨bufAddr, data.size⟩ false :=
    byteRegion_of_lookup_eq hreg (hlu_cur_B0 bufAddr.allocation (by omega))
  have hptrB0 : Memory.load stB0 (.pointer (.pointer false false (bytePtrTy false)) ⟨mark, 0⟩) =
      .ok (.pointer (bytePtrTy false) bufAddr) :=
    (Memory.load_eq_of_lookup stCur stB0 false false (bytePtrTy false) ⟨mark, 0⟩ (hlu_cur_B0 mark (by omega))).trans hptrCell
  have haccValB0 : Memory.load stB0 (.pointer (.pointer true false u256Ty) ⟨mark + 1, 0⟩) = .ok (u256Val acc) :=
    (Memory.load_eq_of_lookup stCur stB0 true false u256Ty ⟨mark + 1, 0⟩ (hlu_cur_B0 (mark + 1) (by omega))).trans haccVal
  have hiValB0 : Memory.load stB0 (.pointer (.pointer true false u64Ty) ⟨mark + 2, 0⟩) = .ok (u64Val i) :=
    (Memory.load_eq_of_lookup stCur stB0 true false u64Ty ⟨mark + 2, 0⟩ (hlu_cur_B0 (mark + 2) (by omega))).trans hiVal
  -- Evaluate block 19 (`if (offset < buf_len and i < buf_len - offset) b = buf[offset + i]`)
  let byteVal : UInt8 := byteAt data (offset + i)
  have hbv_lt : byteVal.toNat < 256 := byteVal.toNat_lt
  let e14 := env0.set 14 (u64Val i)
  let e15 := e14.set 15 (.scalar (.bool true))
  let e17 := e15.set 17 (.pointer (.pointer true false u8Ty) ⟨stCur.nextId, 0⟩)
  let e18 := e17.set 18 (.scalar .unit)
  let after19 : Code :=
    .bind 38 u256Ty (.memory (.load (.local 7))) (
    .bind 39 u256Ty (.memory (.scalar (.shiftLeft (.local 38) (.constant (.int false 8 8))))) (
    .bind 40 u8Ty (.memory (.load (.local 17))) (
    .bind 41 u256Ty (.memory (.scalar (.cast .unchecked (.int false 256) (.local 40)))) (
    .bind 42 u256Ty (.memory (.scalar (.bitOr (.local 39) (.local 41)))) (
    .bind 43 (.scalar .unit) (.memory (.store (.local 7) (.local 42))) (
    .bind 45 u64Ty (.memory (.load (.local 9))) (
    .bind 46 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 45) (.constant (.int false 64 1))))) (
    .bind 47 (.scalar .unit) (.memory (.store (.local 9) (.local 46))) (
    .jump 13 (.constant (.scalar .unit)))))))))))
  let fr13 : List (Control.Machine.Frame Ty Prim MemoryAir.Ref) :=
    [.block 13 (.scalar .unit) (.repeat rfl 12), .loop 12 loadBeLoopBody, .block 11 (.scalar .unit) loadBeAfter11]
  have hblk19 : ∃ e19 stB,
      Steps Generated.functions
        (.suspended ⟨⟨u256Ty, mark, args, ⟨
          .block 19 (.scalar .unit) (
            .bind 20 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 2) (.local 1)))) (
            .block 21 (.scalar .bool) (
              .branch (.local 20) (
                .bind 23 u64Ty (.memory (.load (.local 9))) (
                .bind 24 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 1) (.local 2)))) (
                .bind 25 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 23) (.local 24)))) (
                .jump 21 (.local 25))))
              ) (
                .jump 21 (.constant (.scalar (.bool false)))
              )
            ) (
            .branch (.local 21) (
              .bind 28 u64Ty (.memory (.load (.local 9))) (
              .bind 29 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 2) (.local 28)))) (
              .bind 30 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 29)))) (
              .bind 31 (bytePtrTy false) (.memory (.load (.local 6))) (
              .bind 32 (.pointer false false u8Ty) (.memory (.elementPointer (.local 31) (.local 30))) (
              .bind 33 u8Ty (.memory (.load (.local 32))) (
              .bind 34 (.scalar .unit) (.memory (.store (.local 17) (.local 33))) (
              .jump 19 (.constant (.scalar .unit)))))))))
            ) (
              .jump 19 (.constant (.scalar .unit))
            )))) after19, e18, stB0, fr13⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u256Ty, mark, args, ⟨after19, e19, stB, fr13⟩⟩, [], .reuse⟩) ∧
      stB.valid = true ∧ stB.nextId = stB0.nextId ∧ stB.nextAddress = stB0.nextAddress ∧
      PreservesHeapBounds stB0 stB ∧
      (∀ id < stCur.nextId, stB.heap.lookup id = stCur.heap.lookup id) ∧
      Memory.load stB (.pointer (.pointer true false u8Ty) ⟨stCur.nextId, 0⟩) = .ok (u8Val byteVal.toNat) ∧
      e19 1 = some (u64Val data.size) ∧ e19 2 = some (u64Val offset) ∧ e19 3 = some (u64Val n) ∧
      e19 6 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨mark, 0⟩) ∧
      e19 7 = some (.pointer (.pointer true false u256Ty) ⟨mark + 1, 0⟩) ∧
      e19 9 = some (.pointer (.pointer true false u64Ty) ⟨mark + 2, 0⟩) ∧
      e19 17 = some (.pointer (.pointer true false u8Ty) ⟨stCur.nextId, 0⟩) := by
    by_cases hlt1 : offset < data.size
    · have hrem_lt64 : data.size - offset < 2 ^ 64 := by omega
      let e20 := e18.set 20 (.scalar (.bool true))
      let e23 := e20.set 23 (u64Val i)
      let e24 := e23.set 24 (u64Val (data.size - offset))
      by_cases hlt2 : i < data.size - offset
      · have hidx_lt : offset + i < data.size := by omega
        have hidx_lt64 : offset + i < 2 ^ 64 := by omega
        have help_byte : Memory.elementPointer stB0 (.pointer (bytePtrTy false) bufAddr) (offset + i) =
            .ok (.pointer (.pointer false false u8Ty) ⟨bufAddr.allocation, bufAddr.offset + (offset + i)⟩) := by
          simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, bytePtrTy, u8Ty] using
            region_elementPointer (view := ⟨bufAddr, data.size⟩) (write := false) (mutable := false) hvB0 hregB0 hidx_lt
        have hload_byte : Memory.load stB0 (.pointer (.pointer false false u8Ty) ⟨bufAddr.allocation, bufAddr.offset + (offset + i)⟩) =
            .ok (u8Val byteVal.toNat) :=
          (Memory.load_eq_of_lookup stCur stB0 false false u8Ty ⟨bufAddr.allocation, bufAddr.offset + (offset + i)⟩ (hlu_cur_B0 bufAddr.allocation (by omega))).trans (hdata (offset + i) hidx_lt)
        obtain ⟨stB, hstoreB, hvB, hnidB, hnaB, hloadB, hothB, _⟩ :=
          store_root_ok stB0 stCur.nextId u8Ty (u8Val byteVal.toNat) 1 1 (by decide) (by decide) hvB0
            (u8_val_valid hbv_lt) rfl rfl (by decide) (by decide) hcellB0
        let e25 := e24.set 25 (.scalar (.bool true))
        let e21 := e25.set 21 (.scalar (.bool true))
        let e28 := e21.set 28 (u64Val i)
        let e29 := e28.set 29 (u64Val (offset + i))
        let e30 := e29.set 30 (u64Val (offset + i))
        let e31 := e30.set 31 (.pointer (bytePtrTy false) bufAddr)
        let e32 := e31.set 32 (.pointer (.pointer false false u8Ty) ⟨bufAddr.allocation, bufAddr.offset + (offset + i)⟩)
        let e33 := e32.set 33 (u8Val byteVal.toNat)
        let e34 := e33.set 34 (.scalar .unit)
        let e19 := e34.set 19 (.scalar .unit)
        refine ⟨e19, stB, ?_, hvB, hnidB, hnaB, preservesHeapBounds_of_store hstoreB,
          fun id hid => by rw [hothB id (by omega), hlu_cur_B0 id hid], hloadB,
          by simp [e19, e34, e33, e32, e31, e30, e29, e28, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he1],
          by simp [e19, e34, e33, e32, e31, e30, e29, e28, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he2],
          by simp [e19, e34, e33, e32, e31, e30, e29, e28, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he3],
          by simp [e19, e34, e33, e32, e31, e30, e29, e28, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he6],
          by simp [e19, e34, e33, e32, e31, e30, e29, e28, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he7],
          by simp [e19, e34, e33, e32, e31, e30, e29, e28, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he9],
          by simp [e19, e34, e33, e32, e31, e30, e29, e28, e21, e25, e24, e23, e20, e18, e17, env_set_ne, env_set_self]⟩
        apply mc_block
        apply mc_bind (prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e18, e17, e15, e14, env_set_ne, he2, u64Val])) (u64_scalar_valid hoff_lt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e18, e17, e15, e14, env_set_ne, he1, u64Val])) (u64_scalar_valid hbufLen_lt))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self e18 20 _) (bool_val_valid true))
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [e20, e18, e17, e15, e14, env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hiValB0) (u64_val_hasType hi_lt64)
        apply mc_bind (prim_arith_unchecked_eval (op := .sub) (w := 64) (a := (data.size : Nat)) (b := (offset : Nat)) (c := ((data.size - offset : Nat) : Int))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e23, e20, e18, e17, e15, e14, env_set_ne, he1, u64Val])) (u64_scalar_valid hbufLen_lt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e23, e20, e18, e17, e15, e14, env_set_ne, he2, u64Val])) (u64_scalar_valid hoff_lt))
          (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hrem_lt64)) (u64_val_hasType hrem_lt64)
        apply mc_bind (prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e24, e23, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hi_lt64))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e24, env_set_self, u64Val])) (u64_scalar_valid hrem_lt64))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
        apply mc_jump_hit (ref_local_eval (env_set_self e24 25 _) (bool_val_valid true)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self e25 21 _) (bool_val_valid true))
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hiValB0) (u64_val_hasType hi_lt64)
        apply mc_bind (prim_arith_unchecked_eval (op := .add) (w := 64) (a := (offset : Nat)) (b := (i : Nat)) (c := ((offset + i : Nat) : Int))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e28, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he2, u64Val])) (u64_scalar_valid hoff_lt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e28, env_set_self, u64Val])) (u64_scalar_valid hi_lt64))
          (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hidx_lt64)) (u64_val_hasType hidx_lt64)
        apply mc_bind (prim_cast_unchecked_eval (m := 64) (x := ((offset + i : Nat) : Int))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e29, env_set_self, u64Val])) (u64_scalar_valid hidx_lt64))
          (by omega) (by exact_mod_cast hidx_lt64)) (u64_val_hasType hidx_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [e30, e29, e28, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hptrB0) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self e30 31 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [e31, e30, env_set_ne, env_set_self]) (u64_val_valid hidx_lt64)) help_byte) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self e31 32 _) (ptr_val_valid _ _ _ _)) hload_byte) (u8_val_hasType hbv_lt)
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [e33, e32, e31, e30, e29, e28, e21, e25, e24, e23, e20, e18, e17, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self e32 33 _) (u8_val_valid hbv_lt)) hstoreB) unit_val_hasType
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact Steps.refl _
      · have hbv0 : byteVal.toNat = 0 := by
          have hge : ¬ offset + i < data.size := by omega
          simp [byteVal, EthLib.Base.byteAt, hge]
        let e25 := e24.set 25 (.scalar (.bool false))
        let e21 := e25.set 21 (.scalar (.bool false))
        let e19 := e21.set 19 (.scalar .unit)
        refine ⟨e19, stB0, ?_, hvB0, rfl, rfl, preservesHeapBounds_refl stB0, hlu_cur_B0, by rw [hbv0]; exact hloadB0,
          by simp [e19, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he1],
          by simp [e19, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he2],
          by simp [e19, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he3],
          by simp [e19, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he6],
          by simp [e19, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he7],
          by simp [e19, e21, e25, e24, e23, e20, e18, e17, e15, e14, env_set_ne, he9],
          by simp [e19, e21, e25, e24, e23, e20, e18, e17, env_set_ne, env_set_self]⟩
        apply mc_block
        apply mc_bind (prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e18, e17, e15, e14, env_set_ne, he2, u64Val])) (u64_scalar_valid hoff_lt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e18, e17, e15, e14, env_set_ne, he1, u64Val])) (u64_scalar_valid hbufLen_lt))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self e18 20 _) (bool_val_valid true))
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [e20, e18, e17, e15, e14, env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hiValB0) (u64_val_hasType hi_lt64)
        apply mc_bind (prim_arith_unchecked_eval (op := .sub) (w := 64) (a := (data.size : Nat)) (b := (offset : Nat)) (c := ((data.size - offset : Nat) : Int))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e23, e20, e18, e17, e15, e14, env_set_ne, he1, u64Val])) (u64_scalar_valid hbufLen_lt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e23, e20, e18, e17, e15, e14, env_set_ne, he2, u64Val])) (u64_scalar_valid hoff_lt))
          (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hrem_lt64)) (u64_val_hasType hrem_lt64)
        apply mc_bind (prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e24, e23, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hi_lt64))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e24, env_set_self, u64Val])) (u64_scalar_valid hrem_lt64))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))) (bool_val_hasType false)
        apply mc_jump_hit (ref_local_eval (env_set_self e24 25 _) (bool_val_valid false)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self e25 21 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact Steps.refl _
    · have hbv0 : byteVal.toNat = 0 := by
        have hge : ¬ offset + i < data.size := by omega
        simp [byteVal, EthLib.Base.byteAt, hge]
      let e20 := e18.set 20 (.scalar (.bool false))
      let e21 := e20.set 21 (.scalar (.bool false))
      let e19 := e21.set 19 (.scalar .unit)
      refine ⟨e19, stB0, ?_, hvB0, rfl, rfl, preservesHeapBounds_refl stB0, hlu_cur_B0, by rw [hbv0]; exact hloadB0,
        by simp [e19, e21, e20, e18, e17, e15, e14, env_set_ne, he1],
        by simp [e19, e21, e20, e18, e17, e15, e14, env_set_ne, he2],
        by simp [e19, e21, e20, e18, e17, e15, e14, env_set_ne, he3],
        by simp [e19, e21, e20, e18, e17, e15, e14, env_set_ne, he6],
        by simp [e19, e21, e20, e18, e17, e15, e14, env_set_ne, he7],
        by simp [e19, e21, e20, e18, e17, e15, e14, env_set_ne, he9],
        by simp [e19, e21, e20, e18, e17, env_set_ne, env_set_self]⟩
      apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e18, e17, e15, e14, env_set_ne, he2, u64Val])) (u64_scalar_valid hoff_lt))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e18, e17, e15, e14, env_set_ne, he1, u64Val])) (u64_scalar_valid hbufLen_lt))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))) (bool_val_hasType false)
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self e18 20 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval (bool_val_valid false)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self e20 21 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      exact Steps.refl _
  obtain ⟨e19, stB, hseg19, hvB, hnidB, hnaB, hpbB, hluB, hloadB,
    h19_1, h19_2, h19_3, h19_6, h19_7, h19_9, h19_17⟩ := hblk19
  have haccValB : Memory.load stB (.pointer (.pointer true false u256Ty) ⟨mark + 1, 0⟩) = .ok (u256Val acc) :=
    (Memory.load_eq_of_lookup stCur stB true false u256Ty ⟨mark + 1, 0⟩ (hluB (mark + 1) (by omega))).trans haccVal
  have haccCellB : ∃ c, stB.heap.lookup (mark + 1) = some c ∧ c.type = u256Ty ∧ c.writable = true := by
    obtain ⟨c, hc, ht, hw⟩ := haccCell; exact ⟨c, by rw [hluB (mark + 1) (by omega), hc], ht, hw⟩
  obtain ⟨stC, hstoreAcc, hvC, hnidC, hnaC, hloadAccC, hothC, hcellAccC⟩ :=
    store_root_ok stB (mark + 1) u256Ty (u256Val nextAcc) 32 16 (by decide) (by decide) hvB
      (u256_val_valid nextAcc) rfl rfl (by decide) (by decide) haccCellB
  have hiValC : Memory.load stC (.pointer (.pointer true false u64Ty) ⟨mark + 2, 0⟩) = .ok (u64Val i) :=
    (Memory.load_eq_of_lookup stCur stC true false u64Ty ⟨mark + 2, 0⟩
      (by rw [hothC (mark + 2) (by omega), hluB (mark + 2) (by omega)])).trans hiVal
  have hiCellC : ∃ c, stC.heap.lookup (mark + 2) = some c ∧ c.type = u64Ty ∧ c.writable = true := by
    obtain ⟨c, hc, ht, hw⟩ := hiCell
    exact ⟨c, by rw [hothC (mark + 2) (by omega), hluB (mark + 2) (by omega), hc], ht, hw⟩
  obtain ⟨stNext, hstoreI, hvNext, hnidNext, hnaNext, hloadINext, hothNext, hcellINext⟩ :=
    store_root_ok stC (mark + 2) u64Ty (u64Val (i + 1)) 8 8 (by decide) (by decide) hvC
      (u64_val_valid hi1_lt64) rfl rfl (by decide) (by decide) hiCellC
  have hlu_lt_mark : ∀ id < mark, stNext.heap.lookup id = stCur.heap.lookup id := fun id hid => by
    rw [hothNext id (by omega), hothC id (by omega), hluB id (by omega)]
  have hpb_all : PreservesHeapBounds stCur stNext :=
    preservesHeapBounds_trans hpb_B0
      (preservesHeapBounds_trans hpbB
        (preservesHeapBounds_trans (preservesHeapBounds_of_store hstoreAcc) (preservesHeapBounds_of_store hstoreI)))
  let e38 := e19.set 38 (u256Val acc)
  let e39 := e38.set 39 (u256Val (acc <<< 8))
  let e40 := e39.set 40 (u8Val byteVal.toNat)
  let e41 := e40.set 41 (u256Val (BitVec.ofNat 256 byteVal.toNat))
  let e42 := e41.set 42 (u256Val nextAcc)
  let e43 := e42.set 43 (.scalar .unit)
  let e45 := e43.set 45 (u64Val i)
  let e46 := e45.set 46 (u64Val (i + 1))
  let e47 := e46.set 47 (.scalar .unit)
  let envNext := e47.set 13 (.scalar .unit)
  have hbv_u256 : (BitVec.ofNat 256 byteVal.toNat).toNat = byteVal.toNat := by
    rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt (by omega)]
  refine ⟨envNext, stNext, ?_, hvNext, by omega, by omega, by omega, hpb_all, hlu_lt_mark,
    byteRegion_of_lookup_eq hreg (hlu_lt_mark bufAddr.allocation hbuf_lt),
    fun idx hidx => (Memory.load_eq_of_lookup stCur stNext false false u8Ty ⟨bufAddr.allocation, bufAddr.offset + idx⟩ (hlu_lt_mark bufAddr.allocation hbuf_lt)).trans (hdata idx hidx),
    (Memory.load_eq_of_lookup stCur stNext false false (bytePtrTy false) ⟨mark, 0⟩
      (by rw [hothNext mark (by omega), hothC mark (by omega), hluB mark (by omega)])).trans hptrCell,
    by obtain ⟨c, hc, ht, hw⟩ := hcellAccC; exact ⟨c, by rw [hothNext (mark + 1) (by omega), hc], ht, hw⟩,
    (Memory.load_eq_of_lookup stC stNext true false u256Ty ⟨mark + 1, 0⟩ (hothNext (mark + 1) (by omega))).trans hloadAccC,
    hcellINext, hloadINext,
    by simp [envNext, e47, e46, e45, e43, e42, e41, e40, e39, e38, env_set_ne, h19_1],
    by simp [envNext, e47, e46, e45, e43, e42, e41, e40, e39, e38, env_set_ne, h19_2],
    by simp [envNext, e47, e46, e45, e43, e42, e41, e40, e39, e38, env_set_ne, h19_3],
    by simp [envNext, e47, e46, e45, e43, e42, e41, e40, e39, e38, env_set_ne, h19_6],
    by simp [envNext, e47, e46, e45, e43, e42, e41, e40, e39, e38, env_set_ne, h19_7],
    by simp [envNext, e47, e46, e45, e43, e42, e41, e40, e39, e38, env_set_ne, h19_9]⟩
  dsimp only [loadBeLoopBody, Generated.fn_loadBeWord]
  apply mc_block
  apply mc_bind (prim_load_eval (ref_local_eval he9 (ptr_val_valid _ _ _ _)) hiVal) (u64_val_hasType hi_lt64)
  apply mc_bind (prim_cmp_u_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [e14, env_set_self, u64Val])) (u64_scalar_valid hi_lt64))
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [e14, env_set_ne, he3, u64Val])) (u64_scalar_valid hn_lt64))
    (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
  apply mc_branch_true (ref_local_eval (env_set_self e14 15 _) (bool_val_valid true))
  apply mc_bind (prim_alloc_eval hallocA) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e15 17 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u8_val_valid (by decide : 0 < 256))) hstoreB0) unit_val_hasType
  refine mc_trans hseg19 ?_
  dsimp only [after19]
  apply mc_bind (prim_load_eval (ref_local_eval h19_7 (ptr_val_valid _ _ _ _)) haccValB) (u256_val_hasType acc)
  apply mc_bind (prim_u256_shl_eval (by decide : 8 < 256)
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self e19 38 _)) (u256_scalar_valid acc))
    (scalar_ref_const_eval (u8_scalar_valid (by decide : 8 < 256)))) (u256_val_hasType (acc <<< 8))
  apply mc_bind (prim_load_eval (ref_local_eval (by simp [e39, e38, env_set_ne, h19_17]) (ptr_val_valid _ _ _ _)) hloadB) (u8_val_hasType hbv_lt)
  apply mc_bind (by
    have hc := prim_cast_unchecked_eval (args := args) (env := e40) (st := stB) (m := 256) (x := (byteVal.toNat : Int))
      (op := .local 40)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e40, env_set_self, u8Val])) (u8_scalar_valid hbv_lt))
      (by omega) (by omega)
    dsimp only [u256Val]; rw [hbv_u256]; exact hc) (u256_val_hasType (BitVec.ofNat 256 byteVal.toNat))
  apply mc_bind (prim_u256_or_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [e41, e40, e39, env_set_ne, env_set_self])) (u256_scalar_valid (acc <<< 8)))
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self e40 41 _)) (u256_scalar_valid (BitVec.ofNat 256 byteVal.toNat)))) (u256_val_hasType nextAcc)
  apply mc_bind (prim_store_eval (ref_local_eval (by simp [e42, e41, e40, e39, e38, env_set_ne, h19_7]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (env_set_self e41 42 _) (u256_val_valid nextAcc)) hstoreAcc) unit_val_hasType
  apply mc_bind (prim_load_eval (ref_local_eval (by simp [e43, e42, e41, e40, e39, e38, env_set_ne, h19_9]) (ptr_val_valid _ _ _ _)) hiValC) (u64_val_hasType hi_lt64)
  apply mc_bind (prim_arith_unchecked_eval (op := .add) (w := 64) (a := (i : Nat)) (b := (1 : Nat)) (c := ((i + 1 : Nat) : Int))
    (scalar_ref_local_eval (scalarEnv_of_env (by simp [e45, env_set_self, u64Val])) (u64_scalar_valid hi_lt64))
    (scalar_ref_const_eval (u64_scalar_valid (by decide : 1 < 2 ^ 64)))
    (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hi1_lt64)) (u64_val_hasType hi1_lt64)
  apply mc_bind (prim_store_eval (ref_local_eval (by simp [e46, e45, e43, e42, e41, e40, e39, e38, env_set_ne, h19_9]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (env_set_self e45 46 _) (u64_val_valid hi1_lt64)) hstoreI) unit_val_hasType
  apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
  apply mc_repeat_hit
  exact Steps.refl _

private theorem loadBeWord_loop_ind (k : Nat) :
    ∀ {mark : Nat} {args : List Value} {env0 : MemoryAir.Env} {stCur : State}
      {bufAddr : Address} {data : ByteArray} {offset n i : Nat},
      i + k = n → n ≤ 32 →
      stCur.valid = true → 0 < stCur.nextAddress →
      stCur.nextAddress + (4 * k + 16) < Memory.addressLimit →
      data.size < 2 ^ 64 → offset < 2 ^ 64 →
      ByteArray.Region stCur ⟨bufAddr, data.size⟩ false →
      (∀ idx < data.size,
        Memory.load stCur (.pointer (.pointer false false u8Ty) ⟨bufAddr.allocation, bufAddr.offset + idx⟩) =
          .ok (u8Val (byteAt data idx).toNat)) →
      Memory.load stCur (.pointer (.pointer false false (bytePtrTy false)) ⟨mark, 0⟩) =
        .ok (.pointer (bytePtrTy false) bufAddr) →
      (∃ c, stCur.heap.lookup (mark + 1) = some c ∧ c.type = u256Ty ∧ c.writable = true) →
      Memory.load stCur (.pointer (.pointer true false u256Ty) ⟨mark + 1, 0⟩) =
        .ok (u256Val (loadWord data offset i)) →
      (∃ c, stCur.heap.lookup (mark + 2) = some c ∧ c.type = u64Ty ∧ c.writable = true) →
      Memory.load stCur (.pointer (.pointer true false u64Ty) ⟨mark + 2, 0⟩) = .ok (u64Val i) →
      mark + 2 < stCur.nextId → bufAddr.allocation < mark →
      env0 1 = some (u64Val data.size) → env0 2 = some (u64Val offset) → env0 3 = some (u64Val n) →
      env0 6 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨mark, 0⟩) →
      env0 7 = some (.pointer (.pointer true false u256Ty) ⟨mark + 1, 0⟩) →
      env0 9 = some (.pointer (.pointer true false u64Ty) ⟨mark + 2, 0⟩) →
      ∃ stFin,
        Steps Generated.functions
          (.suspended ⟨⟨u256Ty, mark, args, ⟨loadBeLoopBody, env0, stCur,
            [.loop 12 loadBeLoopBody, .block 11 (.scalar .unit) loadBeAfter11]⟩⟩, [], .reuse⟩)
          (.finished (.ok (u256Val (loadWord data offset n))) (Memory.cleanupReusing mark stFin)) ∧
        stFin.valid = true ∧ PreservesHeapBounds stCur stFin ∧
        (∀ id < mark, stFin.heap.lookup id = stCur.heap.lookup id) := by
  induction k with
  | zero =>
    intro mark args env0 stCur bufAddr data offset n i hik hn_le hv _ _ _ _ _ _ _ _ haccVal _ hiVal _ _ _ _ he3 _ he7 he9
    have hin : i = n := by omega
    subst hin
    have hi_lt64 : i < 2 ^ 64 := by omega
    refine ⟨stCur, ?_, hv, preservesHeapBounds_refl stCur, fun _ _ => rfl⟩
    dsimp only [loadBeLoopBody, Generated.fn_loadBeWord]
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval he9 (ptr_val_valid _ _ _ _)) hiVal) (u64_val_hasType hi_lt64)
    let e14 := env0.set 14 (u64Val i)
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e14, env_set_self, u64Val])) (u64_scalar_valid hi_lt64))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e14, env_set_ne, he3, u64Val])) (u64_scalar_valid hi_lt64))
      (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))) (bool_val_hasType false)
    let e15 := e14.set 15 (.scalar (.bool false))
    apply mc_branch_false (ref_local_eval (env_set_self e14 15 _) (bool_val_valid false))
    apply mc_jump_miss2_loop (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType
    let e11 := e15.set 11 (.scalar .unit)
    dsimp only [loadBeAfter11]
    apply mc_bind (prim_load_eval (ref_local_eval (by simp [e11, e15, e14, env_set_ne, he7]) (ptr_val_valid _ _ _ _)) haccVal)
      (u256_val_hasType (loadWord data offset i))
    exact mc_ret_top (ref_local_eval (env_set_self e11 52 _) (u256_val_valid _)) (u256_val_hasType _)
  | succ k ih =>
    intro mark args env0 stCur bufAddr data offset n i hik hn_le hv hpos hroom hbuf_lt64 hoff_lt64
      hreg hdata hptr haccC haccV hiC hiV hmark_lt hbuf_lt he1 he2 he3 he6 he7 he9
    obtain ⟨envNext, stNext, hstep, hvN, hposN, hnaN, hnidN, hpbN, hluN, hregN, hdataN, hptrN,
      haccCN, haccVN, hiCN, hiVN, hN1, hN2, hN3, hN6, hN7, hN9⟩ :=
      loadBeWord_loop_step hv hpos (by omega) hbuf_lt64 hoff_lt64 hn_le (by omega) hreg hdata hptr
        haccC haccV hiC hiV hmark_lt hbuf_lt he1 he2 he3 he6 he7 he9
    have hacc_eq : ((loadWord data offset i <<< 8) ||| BitVec.ofNat 256 (byteAt data (offset + i)).toNat) =
        loadWord data offset (i + 1) := by
      unfold loadWord
      rw [bufferRead_succ, bytesToNat_append_singleton, u256_shl8_or_byte]
    rw [hacc_eq] at haccVN
    obtain ⟨stFin, hrest, hvFin, hpbFin, hluFin⟩ :=
      ih (by omega) hn_le hvN hposN (by omega) hbuf_lt64 hoff_lt64 hregN hdataN hptrN
        haccCN haccVN hiCN hiVN (by omega) hbuf_lt hN1 hN2 hN3 hN6 hN7 hN9
    exact ⟨stFin, mc_trans hstep hrest, hvFin, preservesHeapBounds_trans hpbN hpbFin,
      fun id hid => (hluFin id hid).trans (hluN id hid)⟩

theorem call_loadBeWord (st : State) (bufAddr : Address) (data : ByteArray) (offset n : Nat)
    (hv : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 256 < Memory.addressLimit)
    (hbuf_lt64 : data.size < 2 ^ 64) (hoff_lt64 : offset < 2 ^ 64) (hn_le : n ≤ 32)
    (hreg : ByteArray.Region st ⟨bufAddr, data.size⟩ false)
    (hdata : ∀ idx < data.size,
      Memory.load st (.pointer (.pointer false false u8Ty) ⟨bufAddr.allocation, bufAddr.offset + idx⟩) =
        .ok (u8Val (byteAt data idx).toNat)) :
    ∃ after,
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_loadBeWord
          [.pointer (bytePtrTy false) bufAddr, u64Val data.size, u64Val offset, u64Val n] st .reuse)
        (.finished (.ok (u256Val (loadWord data offset n))) after) ∧
      after.valid = true ∧ 0 < after.nextAddress ∧ after.nextAddress ≤ max 8 st.nextAddress ∧
      PreservesHeapBounds st after ∧
      (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  have hn_lt64 : n < 2 ^ 64 := by omega
  have hbuf_lt : bufAddr.allocation < st.nextId := byteRegion_alloc_lt hv hreg
  let args : List Value := [.pointer (bytePtrTy false) bufAddr, u64Val data.size, u64Val offset, u64Val n]
  have hacc : Generated.fn_loadBeWord.accepts args st = true := by
    simp [Function.accepts, Generated.fn_loadBeWord, args, hv,
      u64_val_hasType hbuf_lt64, u64_val_hasType hoff_lt64, u64_val_hasType hn_lt64]
  -- Allocate & store slot 4 (`buf` ptr, id = st.nextId)
  obtain ⟨st1, halloc1, hv1, hnid1, hna1, hpos1, hlu1, hcell1⟩ :=
    alloc_ty_ok st (bytePtrTy false) 8 8 (by decide) (by decide) (by decide) hv hpos (by omega)
  obtain ⟨st2, hstore1, hv2, hnid2, hna2, hload1, hoth1, hcell1'⟩ :=
    store_root_ok st1 st.nextId (bytePtrTy false) (.pointer (bytePtrTy false) bufAddr) 8 8 (by decide) (by decide) hv1
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) (by decide) hcell1
  have hcast1 : Memory.pointerCast st2 (.pointer false false (bytePtrTy false))
      (.pointer (.pointer true false (bytePtrTy false)) ⟨st.nextId, 0⟩) =
      .ok (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId, 0⟩) :=
    pointerCast_root_const (ty := bytePtrTy false) (by decide) hv2 (by obtain ⟨c, hc, ht, _⟩ := hcell1'; exact ⟨c, hc, ht⟩)
  -- Allocate & store slot 7 (`acc = 0`, id = st.nextId + 1)
  obtain ⟨st3, halloc2, hv3, hnid3, hna3, hpos3, hlu3, hcell2⟩ :=
    alloc_ty_ok st2 u256Ty 32 16 (by decide) (by decide) (by decide) hv2 (by omega) (by omega)
  rw [hnid2, hnid1] at halloc2 hnid3 hlu3 hcell2
  obtain ⟨st4, hstore2, hv4, hnid4, hna4, hload2, hoth2, hcell2'⟩ :=
    store_root_ok st3 (st.nextId + 1) u256Ty (u256Val 0) 32 16 (by decide) (by decide) hv3
      (u256_val_valid 0) rfl rfl (by decide) (by decide) hcell2
  -- Allocate & store slot 9 (`i = 0`, id = st.nextId + 2)
  obtain ⟨st5, halloc3, hv5, hnid5, hna5, hpos5, hlu5, hcell3⟩ :=
    alloc_ty_ok st4 u64Ty 8 8 (by decide) (by decide) (by decide) hv4 (by omega) (by omega)
  have hnid4_eq : st4.nextId = st.nextId + 2 := by omega
  rw [hnid4_eq] at halloc3 hnid5 hlu5 hcell3
  obtain ⟨st6, hstore3, hv6, hnid6, hna6, hload3, hoth3, hcell3'⟩ :=
    store_root_ok st5 (st.nextId + 2) u64Ty (u64Val 0) 8 8 (by decide) (by decide) hv5
      (u64_val_valid (by decide : 0 < 2 ^ 64)) rfl rfl (by decide) (by decide) hcell3
  have hlu_st6 : ∀ id < st.nextId, st6.heap.lookup id = st.heap.lookup id := fun id hid => by
    rw [hoth3 id (by omega), hlu5 id (by omega), hoth2 id (by omega), hlu3 id (by omega), hoth1 id (by omega), hlu1 id hid]
  have hptr6 : Memory.load st6 (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId, 0⟩) =
      .ok (.pointer (bytePtrTy false) bufAddr) := by
    have h1 := Memory.load_eq_of_lookup st2 st6 false false (bytePtrTy false) ⟨st.nextId, 0⟩
      (by rw [hoth3 st.nextId (by omega), hlu5 st.nextId (by omega), hoth2 st.nextId (by omega), hlu3 st.nextId (by omega)])
    have h2 : Memory.load st2 (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId, 0⟩) =
        .ok (.pointer (bytePtrTy false) bufAddr) := by
      simpa [Memory.load, Memory.access] using hload1
    exact h1.trans h2
  have hacc6 : Memory.load st6 (.pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩) = .ok (u256Val (loadWord data offset 0)) := by
    have hlw0 : loadWord data offset 0 = 0 := by simp [loadWord, bufferRead, bytesToNat]
    rw [hlw0]
    exact (Memory.load_eq_of_lookup st4 st6 true false u256Ty ⟨st.nextId + 1, 0⟩
      (by rw [hoth3 (st.nextId + 1) (by omega), hlu5 (st.nextId + 1) (by omega)])).trans hload2
  have hcell2_6 : ∃ c, st6.heap.lookup (st.nextId + 1) = some c ∧ c.type = u256Ty ∧ c.writable = true := by
    obtain ⟨c, hc, ht, hw⟩ := hcell2'
    exact ⟨c, by rw [hoth3 (st.nextId + 1) (by omega), hlu5 (st.nextId + 1) (by omega), hc], ht, hw⟩
  have hpb_6 : PreservesHeapBounds st st6 :=
    preservesHeapBounds_trans (preservesHeapBounds_of_alloc halloc1)
      (preservesHeapBounds_trans (preservesHeapBounds_of_store hstore1)
        (preservesHeapBounds_trans (preservesHeapBounds_of_alloc halloc2)
          (preservesHeapBounds_trans (preservesHeapBounds_of_store hstore2)
            (preservesHeapBounds_trans (preservesHeapBounds_of_alloc halloc3) (preservesHeapBounds_of_store hstore3)))))
  let e0 : MemoryAir.Env := Control.Env.set (fun _ => none) 0 (.pointer (bytePtrTy false) bufAddr)
  let e1 := e0.set 1 (u64Val data.size)
  let e2 := e1.set 2 (u64Val offset)
  let e3 := e2.set 3 (u64Val n)
  let e4 := e3.set 4 (.pointer (.pointer true false (bytePtrTy false)) ⟨st.nextId, 0⟩)
  let e5 := e4.set 5 (.scalar .unit)
  let e6 := e5.set 6 (.pointer (.pointer false false (bytePtrTy false)) ⟨st.nextId, 0⟩)
  let e7 := e6.set 7 (.pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩)
  let e8 := e7.set 8 (.scalar .unit)
  let e9 := e8.set 9 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩)
  let e10 := e9.set 10 (.scalar .unit)
  obtain ⟨stFin, hloop, hvFin, hpbFin, hluFin⟩ :=
    loadBeWord_loop_ind n (mark := st.nextId) (args := args) (env0 := e10) (stCur := st6)
      (bufAddr := bufAddr) (data := data) (offset := offset) (n := n) (i := 0)
      (by omega) hn_le hv6 (by omega) (by omega) hbuf_lt64 hoff_lt64
      (byteRegion_of_lookup_eq hreg (hlu_st6 bufAddr.allocation hbuf_lt))
      (fun idx hidx => (Memory.load_eq_of_lookup st st6 false false u8Ty ⟨bufAddr.allocation, bufAddr.offset + idx⟩ (hlu_st6 bufAddr.allocation hbuf_lt)).trans (hdata idx hidx))
      hptr6 hcell2_6 hacc6 hcell3' hload3 (by omega) hbuf_lt
      (by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, env_set_self])
      (by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, env_set_ne, env_set_self])
      (by simp [e10, e9, e8, e7, e6, e5, e4, e3, env_set_ne, env_set_self])
      (by simp [e10, e9, e8, e7, e6, env_set_ne, env_set_self])
      (by simp [e10, e9, e8, e7, env_set_ne, env_set_self])
      (by simp [e10, e9, env_set_ne, env_set_self])
  let after := Memory.cleanupReusing st.nextId stFin
  have hpb_fin : PreservesHeapBounds st stFin := preservesHeapBounds_trans hpb_6 hpbFin
  have hb_fin : HeapBoundedBy stFin.heap st.nextId st.nextAddress :=
    hpb_fin.2 st.nextId (Nat.le_refl _) st.nextAddress (heapBoundedBy_of_valid st hv)
  refine ⟨after, ?_, Memory.cleanupReusing_valid stFin st.nextId hvFin,
    cleanupReusing_nextAddress_pos st.nextId stFin, cleanupReusing_nextAddress_le hb_fin,
    preservesHeapBounds_trans hpb_fin (preservesHeapBounds_of_cleanupReusing stFin st.nextId),
    fun id hid => by rw [cleanupReusing_lookup_lt stFin st.nextId id hid, hluFin id hid, hlu_st6 id hid]⟩
  apply mc_start (fn := Generated.fn_loadBeWord) rfl hacc
  rw [loadBeWord_body_eq]
  apply mc_bind (prim_arg_eval (v := .pointer (bytePtrTy false) bufAddr) (by simp [args])) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (by simp [args])) (u64_val_hasType hbuf_lt64)
  apply mc_bind (prim_arg_eval (by simp [args])) (u64_val_hasType hoff_lt64)
  apply mc_bind (prim_arg_eval (by simp [args])) (u64_val_hasType hn_lt64)
  apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
  have he4_0 : e4 0 = some (.pointer (bytePtrTy false) bufAddr) := by
    simp [e4, e3, e2, e1, e0, env_set_ne, env_set_self]
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e3 4 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval he4_0 (ptr_val_valid _ _ _ _)) hstore1) unit_val_hasType
  have he5_4 : e5 4 = some (.pointer (.pointer true false (bytePtrTy false)) ⟨st.nextId, 0⟩) := by
    simp [e5, e4, env_set_ne, env_set_self]
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval he5_4 (ptr_val_valid _ _ _ _)) hcast1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval halloc2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e6 7 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u256_val_valid 0)) hstore2) unit_val_hasType
  apply mc_bind (prim_alloc_eval halloc3) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e8 9 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by decide : 0 < 2 ^ 64))) hstore3) unit_val_hasType
  apply mc_block; apply mc_loop
  exact hloop

/-! ## Shared register & stack commit combinators for `stepStack` / `stepControlFlow` -/

theorem mc_threePtr_prologue_seg {prog : Program} {retTy : Ty} {st : State} {b : FrameBuffers}
    {e : Evm .fusaka Nat} {op : Nat} {extraPtr : Value} {rest : Code}
    (hrel : FrameRel st b e 3072) (hop_lt : op < 256)
    (hextra_has : extraPtr.hasType (bytePtrTy false) = true) :
    let args : List Value := [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr, extraPtr]
    ∃ env12 stP,
      Steps prog
        (.suspended ⟨⟨retTy, st.nextId, args, ⟨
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
          .bind 12 u64Ty (.memory (.load (.local 11))) rest)))))))))))), (fun _ => none), st, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨retTy, st.nextId, args, ⟨rest, env12, stP, []⟩⟩, [], .reuse⟩) ∧
      stP.valid = true ∧ 0 < stP.nextAddress ∧ stP.nextAddress ≤ st.nextAddress + 32 ∧
      stP.nextId = st.nextId + 2 ∧
      HeapBoundedBy stP.heap st.nextId st.nextAddress ∧
      (∀ id < st.nextId, stP.heap.lookup id = st.heap.lookup id) ∧
      Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) ∧
      Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) ∧
      env12 0 = some (u8Val op) ∧ env12 1 = some (.pointer regsPtrTy b.regsAddr) ∧
      env12 2 = some (.pointer stackPtrTy b.stackAddr) ∧ env12 3 = some extraPtr ∧
      env12 6 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
      env12 9 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
      env12 12 = some (u64Val e.stack.val.length) := by
  intro args
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  obtain ⟨st1, halloc1, hv1, hnid1, hna1, hpos1, hlu1, hcell1, _⟩ :=
    alloc_word8_ok st regsPtrTy (by decide) hrel.stateValid hrel.addrPos (by have := hrel.addrHeadroom; omega)
  obtain ⟨st2, hstore1, hv2, hnid2, hna2, _, hload1, hoth1, hcell1', _⟩ :=
    store_word8_root_ok st1 st.nextId regsPtrTy (.pointer regsPtrTy b.regsAddr) (by decide) hv1
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) (by decide) hcell1
  have hcast1 := pointerCast_root_const (ty := regsPtrTy) (by decide) hv2 (by obtain ⟨c, hc, ht, _⟩ := hcell1'; exact ⟨c, hc, ht⟩)
  obtain ⟨st3, halloc2, hv3, hnid3, hna3, hpos3, hlu3, hcell2, _⟩ :=
    alloc_word8_ok st2 stackPtrTy (by decide) hv2 (by omega) (by have := hrel.addrHeadroom; omega)
  rw [hnid2, hnid1] at halloc2 hnid3 hlu3 hcell2
  obtain ⟨stP, hstore2, hvP, hnidP, hnaP, _, hload2, hoth2, hcell2', _⟩ :=
    store_word8_root_ok st3 (st.nextId + 1) stackPtrTy (.pointer stackPtrTy b.stackAddr) (by decide) hv3
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) (by decide) hcell2
  have hpresP : ∀ id < st.nextId, stP.heap.lookup id = st.heap.lookup id := fun id hid => by
    rw [hoth2 id (by omega), hlu3 id (by omega), hoth1 id (by omega), hlu1 id (by omega)]
  have hbP : HeapBoundedBy stP.heap st.nextId st.nextAddress :=
    heapBoundedBy_of_store
      (heapBoundedBy_of_alloc
        (heapBoundedBy_of_store
          (heapBoundedBy_of_alloc (heapBoundedBy_of_valid st hrel.stateValid) (by omega) halloc1)
          hstore1)
        (by omega) halloc2)
      hstore2
  have hlrR : Memory.load stP (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
    (Memory.load_eq_of_lookup st2 stP false false regsPtrTy ⟨st.nextId, 0⟩ (by rw [hoth2 st.nextId (by omega), hlu3 st.nextId (by omega)])).trans hload1
  have hlrS : Memory.load stP (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) := hload2
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpresP _ hregs_lt)
  have helpSp : Memory.elementPointer stP (.pointer regsPtrTy b.regsAddr) 1 =
      .ok (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) :=
    regs_elementPointer hvP hregsP (by decide)
  have hloadSp : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩) =
      .ok (u64Val e.stack.val.length) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * 1⟩ (hpresP _ hregs_lt)]
    simpa [regPtr, regSp, hoff, u64Val] using hrel.spEq
  have hcast2 : Memory.pointerCast stP (.pointer false false stackPtrTy)
      (.pointer (.pointer true false stackPtrTy) ⟨st.nextId + 1, 0⟩) =
      .ok (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) :=
    pointerCast_root_const (ty := stackPtrTy) (by decide) hvP (by obtain ⟨c, hc, ht, _⟩ := hcell2'; exact ⟨c, hc, ht⟩)
  let e0 : MemoryAir.Env := Control.Env.set (fun _ => none) 0 (u8Val op)
  let e1 := e0.set 1 (.pointer regsPtrTy b.regsAddr)
  let e2 := e1.set 2 (.pointer stackPtrTy b.stackAddr)
  let e3 := e2.set 3 extraPtr
  let e4 := e3.set 4 (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩)
  let e5 := e4.set 5 (.scalar .unit)
  let e6 := e5.set 6 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
  let e7 := e6.set 7 (.pointer (.pointer true false stackPtrTy) ⟨st.nextId + 1, 0⟩)
  let e8 := e7.set 8 (.scalar .unit)
  let e9 := e8.set 9 (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩)
  let e10 := e9.set 10 (.pointer regsPtrTy b.regsAddr)
  let e11 := e10.set 11 (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * 1⟩)
  let e12 := e11.set 12 (u64Val e.stack.val.length)
  refine ⟨e12, stP, ?_, hvP, by omega, by omega, by omega, hbP, hpresP, hlrR, hlrS,
    by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, e0, env_set_ne, env_set_self],
    by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, env_set_self],
    by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, env_set_ne, env_set_self],
    by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, env_set_ne, env_set_self],
    by simp [e12, e11, e10, e9, e8, e7, e6, env_set_ne, env_set_self],
    by simp [e12, e11, e10, e9, env_set_ne, env_set_self],
    env_set_self e11 12 _⟩
  apply mc_bind (prim_arg_eval (v := u8Val op) (by simp [args])) (u8_val_hasType hop_lt)
  apply mc_bind (prim_arg_eval (v := .pointer regsPtrTy b.regsAddr) (by simp [args])) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (v := .pointer stackPtrTy b.stackAddr) (by simp [args])) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (v := extraPtr) (by simp [args])) hextra_has
  apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e3 4 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [e4, e3, e2, e1, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore1) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [e5, e4, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval halloc2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self e6 7 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [e7, e6, e5, e4, e3, e2, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hstore2) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [e8, e7, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (by simp [e9, e8, e7, e6, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlrR) (ptr_val_hasType _ _ _ _)
  apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self e9 10 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid (by decide : 1 < 2 ^ 64))) helpSp) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_load_eval (ref_local_eval (env_set_self e10 11 _) (ptr_val_valid _ _ _ _)) hloadSp) (u64_val_hasType hsp_lt)
  exact Steps.refl _

end GuillotineEthLib.StepStackCtrl
