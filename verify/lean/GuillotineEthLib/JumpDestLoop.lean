/-
  GuillotineEthLib.JumpDestLoop

  Direct Zean-lifted Zig AIR (loops profile, `Program true`) equivalence proof
  against `ethereum/EthLib` for JUMPDEST bytecode analysis:
    - `fn_mark_jump_dests` <-> `EthLib.Execution.Evm.validJumpDestinations`

  Proves that executing the actual compiled Zig 0.17.1 AIR of `mark_jump_dests`
  on any valid readable bytecode region `codeView` and disjoint writable output
  region `destsView` (of length `code.size`) terminates cleanly without fault,
  preserves `codeView` and every other caller allocation, and fills `destsView`
  with exact 0/1 bytes matching `EthLib.Execution.Evm.validJumpDestinations code`.
-/
import GuillotineZean.EvmLoopOps.Generated
import GuillotineZean.MemoryHelpers
import GuillotineEthLib.LoopOps
import Compiler.ZigAir.MemoryByteArrayGeometry
import EthLib.Execution.Evm.Machine.JumpDest

namespace GuillotineEthLib.JumpDestLoop

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryAir
open Compiler.ZigAir.Memory.ByteArray
open Compiler.ZigAir.Control.Machine
open GuillotineZean.EvmLoopOps
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.WordOpsClz
open GuillotineEthLib.LoopOps

/-! ## EthLib `validJumpDestinations` pure lemmas -/

private theorem op_decode_step_fin : ∀ (i : Fin 256),
    (match EthLib.Execution.Evm.Op.decode (UInt8.ofNat i.val) with
     | some (.push n) => n.val + 1
     | _ => 1) =
    (if 96 ≤ i.val ∧ i.val ≤ 127 then (i.val - 96) + 2 else 1) := by
  decide +kernel

private theorem nextOpcode_eq_zig (code : ByteArray) (pc : Nat) :
    let b := EthLib.Base.byteAt code pc
    EthLib.Execution.Evm.nextOpcode code pc =
      if 96 ≤ b.toNat ∧ b.toNat ≤ 127 then pc + ((b.toNat - 96) + 2) else pc + 1 := by
  intro b
  unfold EthLib.Execution.Evm.nextOpcode
  have hb : b = UInt8.ofNat b.toNat := by
    apply UInt8.eq_of_toBitVec_eq
    simp [BitVec.ofNat_toNat]
  have hspec := op_decode_step_fin ⟨b.toNat, b.toBitVec.isLt⟩
  rw [← hb] at hspec
  cases heq : EthLib.Execution.Evm.Op.decode b with
  | none =>
    by_cases hp : 96 ≤ b.toNat ∧ b.toNat ≤ 127 <;> simp [heq, hp] at hspec ⊢ <;> omega
  | some op =>
    cases op with
    | push n =>
      by_cases hp : 96 ≤ b.toNat ∧ b.toNat ≤ 127 <;> simp [heq, hp] at hspec ⊢ <;> omega
    | _ =>
      by_cases hp : 96 ≤ b.toNat ∧ b.toNat ≤ 127 <;> simp [heq, hp] at hspec ⊢ <;> omega

private theorem nextOpcode_gt (code : ByteArray) (pc : Nat) :
    pc < EthLib.Execution.Evm.nextOpcode code pc := by
  have h := nextOpcode_eq_zig code pc
  dsimp only at h
  rw [h]
  split <;> omega

private theorem markJumpDestsFrom_oob (code : ByteArray) (fuel pc : Nat)
    (flags : Vector Bool code.size) (hoob : ¬ pc < code.size) :
    EthLib.Execution.Evm.markJumpDestsFrom code fuel pc flags = flags := by
  cases fuel with
  | zero => rfl
  | succ f => simp [EthLib.Execution.Evm.markJumpDestsFrom, hoob]

private theorem markJumpDestsFrom_fuel_irrel (code : ByteArray) :
    ∀ (f1 f2 pc : Nat) (flags : Vector Bool code.size),
      code.size - pc ≤ f1 → code.size - pc ≤ f2 →
      EthLib.Execution.Evm.markJumpDestsFrom code f1 pc flags =
      EthLib.Execution.Evm.markJumpDestsFrom code f2 pc flags
  | 0, f2, pc, flags, h1, _ => by
    have hoob : ¬ pc < code.size := by omega
    rw [markJumpDestsFrom_oob _ 0 _ _ hoob, markJumpDestsFrom_oob _ f2 _ _ hoob]
  | f1 + 1, 0, pc, flags, _, h2 => by
    have hoob : ¬ pc < code.size := by omega
    rw [markJumpDestsFrom_oob _ (f1 + 1) _ _ hoob, markJumpDestsFrom_oob _ 0 _ _ hoob]
  | f1 + 1, f2 + 1, pc, flags, h1, h2 => by
    by_cases hlt : pc < code.size
    · simp only [EthLib.Execution.Evm.markJumpDestsFrom, hlt, ↓reduceDIte]
      have hgt := nextOpcode_gt code pc
      exact markJumpDestsFrom_fuel_irrel code f1 f2 (EthLib.Execution.Evm.nextOpcode code pc) _
        (by omega) (by omega)
    · rw [markJumpDestsFrom_oob _ (f1 + 1) _ _ hlt, markJumpDestsFrom_oob _ (f2 + 1) _ _ hlt]

/-! ## Scalar, pointer, and `ByteArray.Region` AIR evaluation helpers -/

private abbrev u64Ty : Ty := .scalar (.int false 64)
private abbrev bytePtrTy (w : Bool) : Ty := .pointer w true ByteArray.byte

private def u64Val (n : Nat) : Value := .scalar (.int false 64 n)
private def u8Val (n : Nat) : Value := .scalar (.int false 8 n)

private theorem u64_scalar_valid {n : Nat} (hn : n < 2 ^ 64) :
    (Scalar.Value.int false 64 n).valid = true :=
  scalar_valid_of_nat hn

private theorem u64_val_valid {n : Nat} (hn : n < 2 ^ 64) :
    (u64Val n).valid = true := by
  simpa [u64Val, Value.valid] using u64_scalar_valid hn

private theorem u64_val_hasType {n : Nat} (hn : n < 2 ^ 64) :
    (u64Val n).hasType u64Ty = true := by
  simpa [u64Val, u64Ty, Value.hasType, Value.type, Scalar.Value.type] using u64_val_valid hn

private theorem u8_scalar_valid {n : Nat} (hn : n < 2 ^ 8) :
    (Scalar.Value.int false 8 n).valid = true :=
  scalar_valid_of_nat hn

private theorem u8_val_valid {n : Nat} (hn : n < 2 ^ 8) :
    (u8Val n).valid = true := by
  simpa [u8Val, Value.valid] using u8_scalar_valid hn

private theorem u8_val_hasType {n : Nat} (hn : n < 2 ^ 8) :
    (u8Val n).hasType ByteArray.byte = true := by
  simpa [u8Val, ByteArray.byte, Value.hasType, Value.type, Scalar.Value.type] using u8_val_valid hn

private theorem ptr_val_valid (w m : Bool) (child : Ty) (addr : Address) :
    (Value.pointer (.pointer w m child) addr).valid = true := rfl

private theorem ptr_val_hasType (w m : Bool) (child : Ty) (addr : Address) :
    (Value.pointer (.pointer w m child) addr).hasType (.pointer w m child) = true := by
  simp [Value.hasType, Value.type, Value.valid]

private theorem scalar_cast_unchecked_eval {s : Bool} {w m : Nat} {x : Int}
    {env : Scalar.Env} {op : Scalar.Ref}
    (hop : op.eval env = .ok (.int s w x))
    (hrange : (Scalar.Ty.int false m).contains x = true) :
    (Scalar.Prim.cast .unchecked (.int false m) op).eval [] env = .ok (.int false m x) := by
  simp [Scalar.Prim.eval, hop, Scalar.integer, hrange, bind, Except.bind]

private theorem prim_cmp_u_eval {args : List Value} {env : Env} {st : State}
    {op : Scalar.Comparison} {l r : Scalar.Ref} {w : Nat} {a b : Int} {res : Bool}
    (hl : l.eval (scalarEnv env) = .ok (.int false w a))
    (hr : r.eval (scalarEnv env) = .ok (.int false w b))
    (hres : op.eval a b = res) :
    (Prim.scalar (.comparison op l r)).eval args env st = (.ok (.scalar (.bool res)), st) := by
  apply prim_scalar_eval
  exact scalar_cmp_eval hl hr hres

private theorem prim_arith_unchecked_eval {args : List Value} {env : Env} {st : State}
    {op : Scalar.Arithmetic} {l r : Scalar.Ref} {w : Nat} {a b c : Int}
    (hl : l.eval (scalarEnv env) = .ok (.int false w a))
    (hr : r.eval (scalarEnv env) = .ok (.int false w b))
    (hval : op.eval a b = c)
    (hlo : 0 ≤ c) (hhi : c < (2 ^ w : Nat)) :
    (Prim.scalar (.arithmetic op .unchecked l r)).eval args env st =
      (.ok (.scalar (.int false w c)), st) := by
  apply prim_scalar_eval
  have hcontains : (Scalar.Ty.int false w).contains c = true := by
    have hpow : ((2 ^ w : Nat) : Int) = (2 : Int) ^ w := by simp
    unfold Scalar.Ty.contains Scalar.Ty.lower Scalar.Ty.upper
    simp only [Bool.false_eq_true, ↓reduceIte, decide_eq_true_eq]
    exact ⟨hlo, by rw [← hpow]; exact hhi⟩
  have hint : Scalar.integer false w (op.eval a b) .unchecked = .ok (.int false w c) := by
    rw [hval]
    simp [Scalar.integer, hcontains]
  exact scalar_arith_eval (op := op) (mode := .unchecked) hl hr hint

private theorem prim_pointerCast_eval {args : List Value} {env : Env} {st : State}
    {target : Ty} {ref : Ref} {ptr res : Value}
    (hr : ref.eval env = .ok ptr)
    (hc : Memory.pointerCast st target ptr = .ok res) :
    (Prim.pointerCast target ref).eval args env st = (.ok res, st) := by
  simp [Prim.eval, Prim.transition, hr, hc, bind, Except.bind]

private theorem prim_elementPointer_eval {args : List Value} {env : Env} {st : State}
    {pRef iRef : Ref} {ptr res : Value} {idx : Nat}
    (hp : pRef.eval env = .ok ptr)
    (hi : iRef.eval env = .ok (u64Val idx))
    (he : Memory.elementPointer st ptr idx = .ok res) :
    (Prim.elementPointer pRef iRef).eval args env st = (.ok res, st) := by
  have hnat : iRef.natural env = .ok idx := by
    simp [Ref.natural, hi, u64Val, bind, Except.bind]
  simp [Prim.eval, Prim.transition, hp, hnat, he, bind, Except.bind]

private theorem region_elementPointer {st : State} {view : ByteArray.View} {write mutable : Bool} {index : Nat}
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

private theorem alloc_word8_ok (st : State) (ty : Ty) (hlayout : ty.layout = some ⟨8, 8⟩)
    (hvalid : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 16 < Memory.addressLimit) :
    ∃ after, Memory.allocate st ty = .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, after) ∧
      after.valid = true ∧
      after.nextId = st.nextId + 1 ∧
      after.nextAddress ≤ st.nextAddress + 16 ∧
      0 < after.nextAddress ∧
      (∀ id, id ≠ st.nextId → after.heap.lookup id = st.heap.lookup id) ∧
      (∃ c, after.heap.lookup st.nextId = some c ∧ c.type = ty ∧ c.writable = true) := by
  let base := st.nextAddress + (8 - st.nextAddress % 8) % 8
  have hbase_le : base ≤ st.nextAddress + 8 := by dsimp [base]; omega
  have hbase_pos : 0 < base := by dsimp [base]; omega
  have hlimit : ¬(base = 0 ∨ base + 8 ≥ Memory.addressLimit) := by omega
  let cell : Allocation := ⟨base, ty, [], true, true⟩
  let after : State := ⟨(st.nextId, cell) :: st.heap, st.nextId + 1, base + 8⟩
  have halloc : Memory.allocate st ty =
      .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, after) := by
    simp only [Memory.allocate, hvalid, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hlayout]
    change (if base = 0 ∨ base + 8 ≥ Memory.addressLimit then
      (Except.error Fault.outOfMemory : Except Fault (Value × State))
      else .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, after)) = _
    rw [ite_eq_right hlimit]
  refine ⟨after, halloc, Memory.allocate_preserves_valid st ty _ after halloc, rfl,
    by dsimp [after]; omega, by dsimp [after]; omega, ?_,
    ⟨cell, by simp [after, Heap.lookup_cons], rfl, rfl⟩⟩
  intro id hne
  simp [after, Heap.lookup_cons, Ne.symm hne]

private theorem store_word8_root_ok (st : State) (id : Nat) (ty : Ty) (v : Value)
    (hlayout : ty.layout = some ⟨8, 8⟩)
    (hvalid : st.valid = true)
    (hv_valid : v.valid = true) (hv_ty : v.type = ty)
    (hv_leaves : v.leaves = [(0, v)])
    (hacc_view : Memory.acceptsView ty 0 ty = true)
    (hleaf : Memory.leafType ty 0 = some ty)
    (hcell : ∃ c, st.heap.lookup id = some c ∧ c.type = ty ∧ c.writable = true) :
    ∃ after, Memory.store st (.pointer (.pointer true false ty) ⟨id, 0⟩) v = .ok after ∧
      after.valid = true ∧
      after.nextId = st.nextId ∧
      after.nextAddress = st.nextAddress ∧
      Memory.load after (.pointer (.pointer true false ty) ⟨id, 0⟩) = .ok v ∧
      Memory.load after (.pointer (.pointer false false ty) ⟨id, 0⟩) = .ok v ∧
      (∀ id', id' ≠ id → after.heap.lookup id' = st.heap.lookup id') ∧
      (∃ c', after.heap.lookup id = some c' ∧ c'.type = ty ∧ c'.writable = true) := by
  obtain ⟨c, hlu, hcty, hcw⟩ := hcell
  have hacc_w : Memory.access st ⟨id, 0⟩ ⟨8, 8⟩ true = .ok c :=
    Memory.root_access st id c ⟨8, 8⟩ true hvalid hlu (by rw [hcty]; exact hlayout) (by decide) (fun _ => hcw)
  have hhas : v.hasType ty = true := by
    simp [Value.hasType, hv_ty, hv_valid]
  have hwrite : c.cells.write c.type 0 v = .ok (c.cells.set 0 v) := by
    rw [hcty]
    simp [Cells.write, hv_leaves, hv_ty, hv_valid, hacc_view, Memory.leafFits, hleaf]
  let c' : Allocation := { c with cells := c.cells.set 0 v }
  let after : State := { st with heap := st.heap.replace id c' }
  have hst : Memory.store st (.pointer (.pointer true false ty) ⟨id, 0⟩) v = .ok after :=
    Memory.store_of_access st ty ⟨id, 0⟩ ⟨8, 8⟩ c _ v hhas hlayout hacc_w hwrite
  have hval_after := Memory.store_preserves_valid st _ _ after hvalid hst
  have hload_w := Memory.load_after_store st _ _ after hst
  have hlu' : after.heap.lookup id = some c' := Memory.Heap.lookup_replace st.heap id c c' hlu
  have hacc_after_w : Memory.access after ⟨id, 0⟩ ⟨8, 8⟩ true = .ok c' :=
    Memory.root_access after id c' ⟨8, 8⟩ true hval_after hlu' (by dsimp [c']; rw [hcty]; exact hlayout) (by decide) (fun _ => hcw)
  have hacc_after_r : Memory.access after ⟨id, 0⟩ ⟨8, 8⟩ false = .ok c' :=
    Memory.root_access after id c' ⟨8, 8⟩ false hval_after hlu' (by dsimp [c']; rw [hcty]; exact hlayout) (by decide) (by simp)
  have hload_r : Memory.load after (.pointer (.pointer false false ty) ⟨id, 0⟩) = .ok v := by
    simpa [Memory.load, hlayout, hacc_after_w, hacc_after_r] using hload_w
  exact ⟨after, hst, hval_after, rfl, rfl, hload_w, hload_r,
    fun id' hne => heap_lookup_replace_other st.heap id id' c' (Ne.symm hne),
    ⟨c', hlu', hcty, hcw⟩⟩

private theorem pointerCast_root_const {st : State} {id : Nat} {ty : Ty}
    (hlayout : ty.layout = some ⟨8, 8⟩) (hvalid : st.valid = true)
    (hcell : ∃ c, st.heap.lookup id = some c ∧ c.type = ty) :
    Memory.pointerCast st (.pointer false false ty) (.pointer (.pointer true false ty) ⟨id, 0⟩) =
      .ok (.pointer (.pointer false false ty) ⟨id, 0⟩) := by
  obtain ⟨c, hlu, hcty⟩ := hcell
  have hacc : Memory.access st ⟨id, 0⟩ ⟨8, 8⟩ false = .ok c :=
    Memory.root_access st id c ⟨8, 8⟩ false hvalid hlu (by rw [hcty]; exact hlayout) (by decide) (by simp)
  have hcompat : Memory.pointerCompatible ty ty = true := by
    cases ty <;> simp [Memory.pointerCompatible]
  simp [Memory.pointerCast, hcompat, hlayout, hacc, bind, Except.bind]

private theorem store_byte_meta {st st1 : State} {addr : Address} {v : Value}
    (hst : Memory.store st (.pointer (.pointer true false ByteArray.byte) addr) v = .ok st1) :
    st1.nextId = st.nextId ∧ st1.nextAddress = st.nextAddress ∧
    (∀ id', id' ≠ addr.allocation → st1.heap.lookup id' = st.heap.lookup id') := by
  unfold Memory.store at hst
  simp only [ByteArray.byte, Ty.layout, Ty.leafLayout, bind, Except.bind] at hst
  cases hv : v.hasType (.scalar (.int false 8)) with
  | false => simp [hv] at hst
  | true =>
    simp only [hv, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hst
    cases ha : Memory.access st addr ⟨1, 1⟩ true with
    | error e => rw [ha] at hst; cases hst
    | ok c =>
      rw [ha] at hst
      dsimp only at hst
      cases hw : Memory.writeCell c addr.offset v with
      | error e => rw [hw] at hst; cases hst
      | ok c' =>
        rw [hw] at hst
        cases hst
        exact ⟨rfl, rfl, fun id' hne => heap_lookup_replace_other st.heap addr.allocation id' c' (Ne.symm hne)⟩

private theorem load_byte_ro_of_store {st st1 : State} {view : ByteArray.View} {k : Nat} {b : BitVec 8}
    (hvalid : st.valid = true) (hcap : ByteArray.Region st view true) (hk : k < view.length)
    (hst : Memory.store st (view.pointer true false k) (ByteArray.number b) = .ok st1) :
    Memory.load st1 (view.pointer false false k) = .ok (ByteArray.number b) := by
  have hst1_val := Memory.store_preserves_valid st _ _ st1 hvalid hst
  have hlw := Memory.load_after_store st _ _ st1 hst
  have hcap1 := ByteArray.Region.stored hcap hst
  obtain ⟨c, _, _, _, hcr⟩ := ByteArray.Region.access hst1_val (ByteArray.Region.readable hcap1) hk
  obtain ⟨c', _, _, _, hcw⟩ := ByteArray.Region.access hst1_val hcap1 hk
  obtain ⟨layout, cell, hlu, hsh, hperm, hstart, hbound, _⟩ := hcap1
  obtain ⟨_, hbasePos, actual, hactual, _, hbounded, hlimit⟩ := Memory.valid_lookup st1 _ cell hst1_val hlu
  cases Option.some.inj (hactual.symm.trans hsh)
  have hnot_bad : ¬(cell.base = 0 ∨ cell.base + layout.bytes > Memory.addressLimit ∨
      cell.base + (view.address.offset + k) ≥ Memory.addressLimit ∨
      view.address.offset + k + 1 > layout.bytes ∨ (cell.base + (view.address.offset + k)) % 1 ≠ 0) := by
    simp only [Nat.mod_one]; omega
  have hcc1 : c = cell := by
    unfold Memory.access at hcr
    simp only [ByteArray.View.at, hlu, hsh, Bool.false_and, Bool.false_eq_true, ↓reduceIte, hnot_bad] at hcr
    exact (Except.ok.inj hcr).symm
  have hcc2 : c' = cell := by
    have hcw_true : cell.writable = true := hperm rfl
    unfold Memory.access at hcw
    simp only [ByteArray.View.at, hlu, hsh, hcw_true, Bool.not_true, Bool.true_and,
      Bool.false_eq_true, ↓reduceIte, hnot_bad] at hcw
    exact (Except.ok.inj hcw).symm
  subst hcc1; subst hcc2
  simpa [ByteArray.View.pointer, Memory.load, ByteArray.byte, Ty.layout, Ty.leafLayout, hcw, hcr] using hlw

private theorem region_of_lookup_eq {st1 st2 : State} {view : ByteArray.View} {write : Bool}
    (hcap : ByteArray.Region st1 view write)
    (hlu : st2.heap.lookup view.address.allocation = st1.heap.lookup view.address.allocation) :
    ByteArray.Region st2 view write := by
  obtain ⟨layout, cell, found, rest⟩ := hcap
  exact ⟨layout, cell, hlu.trans found, rest⟩

private theorem represents_of_lookup_eq {st1 st2 : State} {view : ByteArray.View} {contents : Nat → BitVec 8}
    (hrep : ByteArray.Represents st1 view contents)
    (hlu : st2.heap.lookup view.address.allocation = st1.heap.lookup view.address.allocation) :
    ByteArray.Represents st2 view contents := by
  intro i hi
  exact (Memory.load_eq_of_lookup st1 st2 false false ByteArray.byte (view.at i) hlu).trans (hrep i hi)

private theorem region_alloc_lt {st : State} {view : ByteArray.View} {write : Bool}
    (hvalid : st.valid = true) (hcap : ByteArray.Region st view write) :
    view.address.allocation < st.nextId := by
  obtain ⟨_, cell, found, _⟩ := hcap
  exact (Memory.valid_lookup st _ cell hvalid found).1

private theorem steps_jump_miss5 {args : List Value} {target id1 id2 id3 id4 id5 : Nat}
    {ty1 ty2 ty3 ty4 ty6 : Ty} {ref : Ref}
    {next1 next2 next3 next4 body5 next6 : Control.Code Ty Prim Ref true}
    {env : Env} {st : State} {frames : List (Frame Ty Prim Ref)} {v : Value} {last}
    (hr : ref.eval env = .ok v)
    (hne1 : target ≠ id1) (hne2 : target ≠ id2) (hne3 : target ≠ id3)
    (hne4 : target ≠ id4) (hne5 : target ≠ id5)
    (ht : v.hasType ty6 = true)
    (h : Steps semantics args (.suspended ⟨next6, env.set target v, st, frames⟩) last) :
    Steps semantics args (.suspended ⟨.jump target ref, env, st,
      .block id1 ty1 next1 :: .block id2 ty2 next2 :: .block id3 ty3 next3 ::
      .block id4 ty4 next4 :: .loop id5 body5 :: .block target ty6 next6 :: frames⟩) last := by
  apply Steps.step
  simpa [Control.Machine.step, Control.Machine.jump, semantics, hr,
    ite_eq_right hne1, ite_eq_right hne2, ite_eq_right hne3,
    ite_eq_right hne4, ite_eq_right hne5, ht] using h

/-! ## Loop 1 & Loop 2 code fragments and invariants -/

private def loop1Body : Control.Code Ty Prim Ref true :=
  .block 14 (.scalar .unit)
  (.bind 15 (.scalar (.int false 64))
  (.load (.local 10))
  (.bind 16 (.scalar .bool)
  (.scalar (.comparison .lt (.local 15) (.local 1)))
  (.branch (.local 16)
  (.bind 18 (.scalar (.int false 64))
  (.load (.local 10))
  (.bind 19 (.scalar (.int false 64))
  (.scalar (.cast .unchecked (.int false 64) (.local 18)))
  (.bind 20 (.pointer true true (.scalar (.int false 8)))
  (.load (.local 9))
  (.bind 21 (.pointer true false (.scalar (.int false 8)))
  (.elementPointer (.local 20) (.local 19))
  (.bind 22 (.scalar .unit)
  (.store (.local 21) (.constant (.scalar (.int false 8 (0)))))
  (.bind 24 (.scalar (.int false 64))
  (.load (.local 10))
  (.bind 25 (.scalar (.int false 64))
  (.scalar (.arithmetic .add .unchecked (.local 24) (.constant (.int false 64 (1)))))
  (.bind 26 (.scalar .unit)
  (.store (.local 10) (.local 25))
  (.jump 14 (.constant (.scalar .unit)))))))))))
  (.jump 12 (.constant (.scalar .unit))))))
  (.repeat rfl 13)

private def loop2Body : Control.Code Ty Prim Ref true :=
  .block 35 (.scalar .unit)
  (.bind 36 (.scalar (.int false 64))
  (.load (.local 31))
  (.bind 37 (.scalar .bool)
  (.scalar (.comparison .lt (.local 36) (.local 1)))
  (.branch (.local 37)
  (.bind 39 (.scalar (.int false 64))
  (.load (.local 31))
  (.bind 40 (.scalar (.int false 64))
  (.scalar (.cast .unchecked (.int false 64) (.local 39)))
  (.bind 41 (.pointer false true (.scalar (.int false 8)))
  (.load (.local 6))
  (.bind 42 (.pointer false false (.scalar (.int false 8)))
  (.elementPointer (.local 41) (.local 40))
  (.bind 43 (.scalar (.int false 8))
  (.load (.local 42))
  (.block 44 (.scalar .unit)
  (.bind 45 (.scalar .bool)
  (.scalar (.comparison .eq (.local 43) (.constant (.int false 8 (91)))))
  (.branch (.local 45)
  (.bind 46 (.scalar (.int false 64))
  (.load (.local 31))
  (.bind 47 (.scalar (.int false 64))
  (.scalar (.cast .unchecked (.int false 64) (.local 46)))
  (.bind 48 (.pointer true true (.scalar (.int false 8)))
  (.load (.local 9))
  (.bind 49 (.pointer true false (.scalar (.int false 8)))
  (.elementPointer (.local 48) (.local 47))
  (.bind 50 (.scalar .unit)
  (.store (.local 49) (.constant (.scalar (.int false 8 (1)))))
  (.bind 51 (.scalar (.int false 64))
  (.load (.local 31))
  (.bind 52 (.scalar (.int false 64))
  (.scalar (.arithmetic .add .unchecked (.local 51) (.constant (.int false 64 (1)))))
  (.bind 53 (.scalar .unit)
  (.store (.local 31) (.local 52))
  (.jump 44 (.constant (.scalar .unit)))))))))))
  (.block 55 (.scalar .unit)
  (.bind 56 (.scalar .bool)
  (.scalar (.comparison .ge (.local 43) (.constant (.int false 8 (96)))))
  (.block 57 (.scalar .bool)
  (.branch (.local 56)
  (.bind 59 (.scalar .bool)
  (.scalar (.comparison .le (.local 43) (.constant (.int false 8 (127)))))
  (.jump 57 (.local 59)))
  (.jump 57 (.constant (.scalar (.bool false)))))
  (.branch (.local 57)
  (.bind 62 (.scalar (.int false 8))
  (.scalar (.arithmetic .sub .unchecked (.local 43) (.constant (.int false 8 (96)))))
  (.bind 63 (.scalar (.int false 64))
  (.scalar (.cast .unchecked (.int false 64) (.local 62)))
  (.bind 64 (.scalar (.int false 64))
  (.scalar (.arithmetic .add .unchecked (.local 63) (.constant (.int false 64 (2)))))
  (.block 65 (.scalar .unit)
  (.bind 66 (.scalar (.int false 64))
  (.load (.local 31))
  (.bind 67 (.scalar (.int false 64))
  (.scalar (.arithmetic .sub .unchecked (.local 1) (.local 66)))
  (.bind 68 (.scalar .bool)
  (.scalar (.comparison .gt (.local 64) (.local 67)))
  (.branch (.local 68)
  (.jump 33 (.constant (.scalar .unit)))
  (.jump 65 (.constant (.scalar .unit)))))))
  (.bind 72 (.scalar (.int false 64))
  (.load (.local 31))
  (.bind 73 (.scalar (.int false 64))
  (.scalar (.arithmetic .add .unchecked (.local 72) (.local 64)))
  (.bind 74 (.scalar .unit)
  (.store (.local 31) (.local 73))
  (.jump 55 (.constant (.scalar .unit))))))))))
  (.bind 76 (.scalar (.int false 64))
  (.load (.local 31))
  (.bind 77 (.scalar (.int false 64))
  (.scalar (.arithmetic .add .unchecked (.local 76) (.constant (.int false 64 (1)))))
  (.bind 78 (.scalar .unit)
  (.store (.local 31) (.local 77))
  (.jump 55 (.constant (.scalar .unit)))))))))
  (.jump 44 (.constant (.scalar .unit))))))
  (.jump 35 (.constant (.scalar .unit)))))))))
  (.jump 33 (.constant (.scalar .unit))))))
  (.repeat rfl 34)

private structure Loop1Inv (st0 st : State) (codeView destsView : ByteArray.View)
    (code : ByteArray) (i : Nat) : Prop where
  valid : st.valid = true
  nextId_eq : st.nextId = st0.nextId + 3
  nextAddr_le : st.nextAddress ≤ st0.nextAddress + 48
  nextAddr_pos : 0 < st.nextAddress
  code_reg : ByteArray.Region st codeView false
  dests_reg : ByteArray.Region st destsView true
  code_rep : ByteArray.Represents st codeView (fun k => (EthLib.Base.byteAt code k).toBitVec)
  zeroed : ∀ k < i, Memory.load st (destsView.pointer false false k) = .ok (ByteArray.number 0)
  slot_code : Memory.load st (.pointer (.pointer false false (bytePtrTy false)) ⟨st0.nextId, 0⟩) =
    .ok (codeView.pointer false true)
  slot_dests : Memory.load st (.pointer (.pointer false false (bytePtrTy true)) ⟨st0.nextId + 1, 0⟩) =
    .ok (destsView.pointer true true)
  slot_i : Memory.load st (.pointer (.pointer true false u64Ty) ⟨st0.nextId + 2, 0⟩) = .ok (u64Val i)
  cell_i : ∃ c, st.heap.lookup (st0.nextId + 2) = some c ∧ c.type = u64Ty ∧ c.writable = true
  pres : ∀ id < st0.nextId, id ≠ destsView.address.allocation → st.heap.lookup id = st0.heap.lookup id

private theorem loop1_exec (st0 : State) (codeView destsView : ByteArray.View) (code : ByteArray)
    (args : List Value) (next12 : Control.Code Ty Prim Ref true) (frames : List (Frame Ty Prim Ref))
    (hcode_len : codeView.length = code.size)
    (hdests_len : destsView.length = code.size)
    (hlen_lt : code.size < 2 ^ 64)
    (hdisj : ByteArray.Disjoint codeView destsView)
    (hcode_lt : codeView.address.allocation < st0.nextId)
    (hdests_lt : destsView.address.allocation < st0.nextId)
    (rem : Nat) :
    ∀ (i : Nat) (st : State) (env : Env),
      i ≤ code.size →
      code.size - i = rem →
      env 1 = some (u64Val code.size) →
      env 6 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨st0.nextId, 0⟩) →
      env 9 = some (.pointer (.pointer false false (bytePtrTy true)) ⟨st0.nextId + 1, 0⟩) →
      env 10 = some (.pointer (.pointer true false u64Ty) ⟨st0.nextId + 2, 0⟩) →
      Loop1Inv st0 st codeView destsView code i →
      ∃ stF envF,
        envF 1 = some (u64Val code.size) ∧
        envF 6 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨st0.nextId, 0⟩) ∧
        envF 9 = some (.pointer (.pointer false false (bytePtrTy true)) ⟨st0.nextId + 1, 0⟩) ∧
        Loop1Inv st0 stF codeView destsView code code.size ∧
        Steps semantics args
          (.suspended ⟨loop1Body, env, st, .loop 13 loop1Body :: .block 12 (.scalar .unit) next12 :: frames⟩)
          (.suspended ⟨next12, envF, stF, frames⟩) := by
  induction rem with
  | zero =>
    intro i st env hi hrem he1 he6 he9 he10 hinv
    have hi_eq : i = code.size := by omega
    subst hi_eq
    have hi_lt : code.size < 2 ^ 64 := hlen_lt
    let env15 := env.set 15 (u64Val code.size)
    have he15_1 : env15 1 = some (u64Val code.size) := by simp [env15, env_set_ne, he1]
    have hcmp : (Prim.scalar (.comparison .lt (Scalar.Ref.local 15) (Scalar.Ref.local 1))).eval args env15 st =
        (.ok (.scalar (.bool false)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 15 _)) (u64_scalar_valid hi_lt))
        (scalar_ref_local_eval (scalarEnv_of_env he15_1) (u64_scalar_valid hi_lt))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
    let env16 := env15.set 16 (.scalar (.bool false))
    let env12 := env16.set 12 (.scalar .unit)
    refine ⟨st, env12,
      by simp [env12, env16, env15, env_set_ne, he1],
      by simp [env12, env16, env15, env_set_ne, he6],
      by simp [env12, env16, env15, env_set_ne, he9],
      hinv, ?_⟩
    unfold loop1Body
    apply steps_block
    apply steps_bind (prim_load_eval (ref_local_eval he10 (ptr_val_valid _ _ _ _)) hinv.slot_i) (u64_val_hasType hi_lt)
    apply steps_bind hcmp (bool_val_hasType false)
    apply steps_branch_false (ref_local_eval (env_set_self env15 16 _) (bool_val_valid false))
    exact steps_jump_miss2 (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType (Steps.refl _)
  | succ rem ih =>
    intro i st env hi hrem he1 he6 he9 he10 hinv
    have hi_lt_size : i < code.size := by omega
    have hi_lt64 : i < 2 ^ 64 := by omega
    have hi1_lt64 : i + 1 < 2 ^ 64 := by omega
    let env15 := env.set 15 (u64Val i)
    have he15_1 : env15 1 = some (u64Val code.size) := by simp [env15, env_set_ne, he1]
    have hcmp : (Prim.scalar (.comparison .lt (Scalar.Ref.local 15) (Scalar.Ref.local 1))).eval args env15 st =
        (.ok (.scalar (.bool true)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 15 _)) (u64_scalar_valid hi_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env he15_1) (u64_scalar_valid hlen_lt))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
    let env16 := env15.set 16 (.scalar (.bool true))
    let env18 := env16.set 18 (u64Val i)
    have hcast : (Prim.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local 18))).eval args env18 st =
        (.ok (u64Val i), st) := by
      apply prim_scalar_eval
      have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env16 18 _)) (u64_scalar_valid hi_lt64)
      exact scalar_cast_unchecked_eval hl (by simp [Scalar.Ty.contains, Scalar.Ty.lower, Scalar.Ty.upper]; omega)
    let env19 := env18.set 19 (u64Val i)
    let env20 := env19.set 20 (destsView.pointer true true)
    have help : Memory.elementPointer st (destsView.pointer true true) i = .ok (destsView.pointer true false i) :=
      region_elementPointer hinv.valid hinv.dests_reg (by rw [hdests_len]; exact hi_lt_size)
    let env21 := env20.set 21 (destsView.pointer true false i)
    obtain ⟨st1, hst1⟩ := ByteArray.Region.write hinv.valid hinv.dests_reg (by rw [hdests_len]; exact hi_lt_size) 0
    have hst1_val : st1.valid = true := Memory.store_preserves_valid st _ _ st1 hinv.valid hst1
    obtain ⟨hst1_nid, hst1_na, hst1_other⟩ := store_byte_meta hst1
    have hst1_slot_i : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨st0.nextId + 2, 0⟩) = .ok (u64Val i) :=
      (Memory.load_eq_of_lookup st st1 true false u64Ty ⟨st0.nextId + 2, 0⟩
        (hst1_other _ (by dsimp [ByteArray.View.at]; omega))).trans hinv.slot_i
    have hst1_cell_i : ∃ c, st1.heap.lookup (st0.nextId + 2) = some c ∧ c.type = u64Ty ∧ c.writable = true := by
      rw [hst1_other _ (by dsimp [ByteArray.View.at]; omega)]; exact hinv.cell_i
    obtain ⟨st2, hst2, hst2_val, hst2_nid, hst2_na, hst2_li, _, hst2_other, hst2_ci⟩ :=
      store_word8_root_ok st1 (st0.nextId + 2) u64Ty (u64Val (i + 1)) rfl hst1_val
        (u64_val_valid hi1_lt64) rfl rfl (by decide) rfl hst1_cell_i
    let env22 := env21.set 22 (.scalar .unit)
    let env24 := env22.set 24 (u64Val i)
    have hadd : (Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 24) (.constant (.int false 64 1)))).eval
        args env24 st1 = (.ok (u64Val (i + 1)), st1) :=
      prim_arith_unchecked_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env22 24 _)) (u64_scalar_valid hi_lt64))
        (scalar_ref_const_eval (env := scalarEnv env24) (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
        (by simp [Scalar.Arithmetic.eval]) (by omega) (by omega)
    let env25 := env24.set 25 (u64Val (i + 1))
    let env26 := env25.set 26 (.scalar .unit)
    let env14 := env26.set 14 (.scalar .unit)
    have hinv2 : Loop1Inv st0 st2 codeView destsView code (i + 1) := {
      valid := hst2_val
      nextId_eq := by have := hinv.nextId_eq; omega
      nextAddr_le := by have := hinv.nextAddr_le; omega
      nextAddr_pos := by have := hinv.nextAddr_pos; omega
      code_reg := (hinv.code_reg.stored hst1).stored hst2
      dests_reg := (hinv.dests_reg.stored hst1).stored hst2
      code_rep := represents_of_lookup_eq (hinv.code_rep.stored hdisj (by rw [hdests_len]; exact hi_lt_size) hst1)
        (hst2_other _ (by omega))
      zeroed := by
        intro k hk
        have hlu_d := hst2_other destsView.address.allocation (by omega)
        have hlm : Memory.load st2 (destsView.pointer false false k) = Memory.load st1 (destsView.pointer false false k) :=
          Memory.load_eq_of_lookup st1 st2 false false ByteArray.byte (destsView.at k) hlu_d
        rw [hlm]
        by_cases hki : k = i
        · subst hki
          exact load_byte_ro_of_store hinv.valid hinv.dests_reg (by rw [hdests_len]; exact hi_lt_size) hst1
        · rw [ByteArray.load_byte_after_store_distinct hst1 (.inr (by omega))]
          exact hinv.zeroed k (by omega)
      slot_code :=
        (Memory.load_eq_of_lookup st1 st2 false false (bytePtrTy false) ⟨st0.nextId, 0⟩ (hst2_other st0.nextId (by omega))).trans
          ((Memory.load_eq_of_lookup st st1 false false (bytePtrTy false) ⟨st0.nextId, 0⟩ (hst1_other st0.nextId (by dsimp [ByteArray.View.at]; omega))).trans hinv.slot_code)
      slot_dests :=
        (Memory.load_eq_of_lookup st1 st2 false false (bytePtrTy true) ⟨st0.nextId + 1, 0⟩ (hst2_other (st0.nextId + 1) (by omega))).trans
          ((Memory.load_eq_of_lookup st st1 false false (bytePtrTy true) ⟨st0.nextId + 1, 0⟩ (hst1_other (st0.nextId + 1) (by dsimp [ByteArray.View.at]; omega))).trans hinv.slot_dests)
      slot_i := hst2_li
      cell_i := hst2_ci
      pres := fun id hid hne =>
        (hst2_other id (by omega)).trans ((hst1_other id (by dsimp [ByteArray.View.at]; exact hne)).trans (hinv.pres id hid hne))
    }
    obtain ⟨stF, envF, hf1, hf6, hf9, hinvF, htail⟩ := ih (i + 1) st2 env14 (by omega) (by omega)
      (by simp [env14, env26, env25, env24, env22, env21, env20, env19, env18, env16, env15, env_set_ne, he1])
      (by simp [env14, env26, env25, env24, env22, env21, env20, env19, env18, env16, env15, env_set_ne, he6])
      (by simp [env14, env26, env25, env24, env22, env21, env20, env19, env18, env16, env15, env_set_ne, he9])
      (by simp [env14, env26, env25, env24, env22, env21, env20, env19, env18, env16, env15, env_set_ne, he10])
      hinv2
    refine ⟨stF, envF, hf1, hf6, hf9, hinvF, ?_⟩
    unfold loop1Body
    apply steps_block
    apply steps_bind (prim_load_eval (ref_local_eval he10 (ptr_val_valid _ _ _ _)) hinv.slot_i) (u64_val_hasType hi_lt64)
    apply steps_bind hcmp (bool_val_hasType true)
    apply steps_branch_true (ref_local_eval (env_set_self env15 16 _) (bool_val_valid true))
    apply steps_bind (prim_load_eval (ref_local_eval (by simp [env16, env15, env_set_ne, he10]) (ptr_val_valid _ _ _ _)) hinv.slot_i) (u64_val_hasType hi_lt64)
    apply steps_bind hcast (u64_val_hasType hi_lt64)
    apply steps_bind (prim_load_eval (ref_local_eval (by simp [env19, env18, env16, env15, env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hinv.slot_dests) (ptr_val_hasType _ _ _ _)
    apply steps_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env19 20 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env20, env19, env_set_ne, env_set_self]) (u64_val_valid hi_lt64)) help) (ptr_val_hasType _ _ _ _)
    have hst1' : (Prim.store (Ref.local 21) (.constant (.scalar (.int false 8 0)))).eval args env21 st =
        (.ok (.scalar .unit), st1) :=
      prim_store_eval (ref_local_eval (env_set_self env20 21 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u8_val_valid (by omega : 0 < 256))) hst1
    apply steps_bind hst1' unit_val_hasType
    apply steps_bind (prim_load_eval (ref_local_eval (by simp [env22, env21, env20, env19, env18, env16, env15, env_set_ne, he10]) (ptr_val_valid _ _ _ _)) hst1_slot_i) (u64_val_hasType hi_lt64)
    apply steps_bind hadd (u64_val_hasType hi1_lt64)
    have hst2' : (Prim.store (Ref.local 10) (Ref.local 25)).eval args env25 st1 = (.ok (.scalar .unit), st2) :=
      prim_store_eval (ref_local_eval (by simp [env25, env24, env22, env21, env20, env19, env18, env16, env15, env_set_ne, he10]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self env24 25 _) (u64_val_valid hi1_lt64)) hst2
    apply steps_bind hst2' unit_val_hasType
    apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact steps_repeat_hit htail

private structure Loop2Inv (st0 st : State) (codeView destsView : ByteArray.View)
    (code : ByteArray) (pc : Nat) (flags : Vector Bool code.size) : Prop where
  valid : st.valid = true
  nextId_eq : st.nextId = st0.nextId + 4
  nextAddr_le : st.nextAddress ≤ st0.nextAddress + 64
  code_reg : ByteArray.Region st codeView false
  dests_reg : ByteArray.Region st destsView true
  code_rep : ByteArray.Represents st codeView (fun k => (EthLib.Base.byteAt code k).toBitVec)
  dests_rep : ByteArray.Represents st destsView
    (fun k => if h : k < code.size then (if flags[k] then 1 else 0) else 0)
  slot_code : Memory.load st (.pointer (.pointer false false (bytePtrTy false)) ⟨st0.nextId, 0⟩) =
    .ok (codeView.pointer false true)
  slot_dests : Memory.load st (.pointer (.pointer false false (bytePtrTy true)) ⟨st0.nextId + 1, 0⟩) =
    .ok (destsView.pointer true true)
  slot_pc : Memory.load st (.pointer (.pointer true false u64Ty) ⟨st0.nextId + 3, 0⟩) = .ok (u64Val pc)
  cell_pc : ∃ c, st.heap.lookup (st0.nextId + 3) = some c ∧ c.type = u64Ty ∧ c.writable = true
  pres : ∀ id < st0.nextId, id ≠ destsView.address.allocation → st.heap.lookup id = st0.heap.lookup id

private theorem loop2_exec (st0 : State) (codeView destsView : ByteArray.View) (code : ByteArray)
    (args : List Value) (next33 : Control.Code Ty Prim Ref true) (frames : List (Frame Ty Prim Ref))
    (hcode_len : codeView.length = code.size)
    (hdests_len : destsView.length = code.size)
    (hlen_lt : code.size < 2 ^ 64)
    (hdisj : ByteArray.Disjoint codeView destsView)
    (hcode_lt : codeView.address.allocation < st0.nextId)
    (hdests_lt : destsView.address.allocation < st0.nextId)
    (bound : Nat) :
    ∀ (pc : Nat) (flags : Vector Bool code.size) (st : State) (env : Env),
      pc ≤ code.size →
      code.size - pc ≤ bound →
      env 1 = some (u64Val code.size) →
      env 6 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨st0.nextId, 0⟩) →
      env 9 = some (.pointer (.pointer false false (bytePtrTy true)) ⟨st0.nextId + 1, 0⟩) →
      env 31 = some (.pointer (.pointer true false u64Ty) ⟨st0.nextId + 3, 0⟩) →
      Loop2Inv st0 st codeView destsView code pc flags →
      let finalFlags := EthLib.Execution.Evm.markJumpDestsFrom code (code.size - pc) pc flags
      ∃ stF envF,
        stF.valid = true ∧
        stF.nextId = st0.nextId + 4 ∧
        stF.nextAddress ≤ st0.nextAddress + 64 ∧
        ByteArray.Region stF codeView false ∧
        ByteArray.Region stF destsView true ∧
        ByteArray.Represents stF codeView (fun k => (EthLib.Base.byteAt code k).toBitVec) ∧
        ByteArray.Represents stF destsView
          (fun k => if h : k < code.size then (if finalFlags[k] then 1 else 0) else 0) ∧
        (∀ id < st0.nextId, id ≠ destsView.address.allocation → stF.heap.lookup id = st0.heap.lookup id) ∧
        Steps semantics args
          (.suspended ⟨loop2Body, env, st, .loop 34 loop2Body :: .block 33 (.scalar .unit) next33 :: frames⟩)
          (.suspended ⟨next33, envF, stF, frames⟩) := by
  induction bound with
  | zero =>
    intro pc flags st env hpc hrem he1 he6 he9 he31 hinv
    have hpc_eq : pc = code.size := by omega
    subst hpc_eq
    have hfin : EthLib.Execution.Evm.markJumpDestsFrom code (code.size - code.size) code.size flags = flags := by
      simp [EthLib.Execution.Evm.markJumpDestsFrom]
    let env36 := env.set 36 (u64Val code.size)
    have he36_1 : env36 1 = some (u64Val code.size) := by simp [env36, env_set_ne, he1]
    have hcmp : (Prim.scalar (.comparison .lt (Scalar.Ref.local 36) (Scalar.Ref.local 1))).eval args env36 st =
        (.ok (.scalar (.bool false)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 36 _)) (u64_scalar_valid hlen_lt))
        (scalar_ref_local_eval (scalarEnv_of_env he36_1) (u64_scalar_valid hlen_lt))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
    let env37 := env36.set 37 (.scalar (.bool false))
    let env33 := env37.set 33 (.scalar .unit)
    refine ⟨st, env33, hinv.valid, hinv.nextId_eq, hinv.nextAddr_le, hinv.code_reg, hinv.dests_reg, hinv.code_rep, ?_, hinv.pres, ?_⟩
    · simpa only [hfin] using hinv.dests_rep
    · unfold loop2Body
      apply steps_block
      apply steps_bind (prim_load_eval (ref_local_eval he31 (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hlen_lt)
      apply steps_bind hcmp (bool_val_hasType false)
      apply steps_branch_false (ref_local_eval (env_set_self env36 37 _) (bool_val_valid false))
      exact steps_jump_miss2 (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType (Steps.refl _)
  | succ bound ih =>
    intro pc flags st env hpc hrem he1 he6 he9 he31 hinv
    by_cases hpc_lt : pc < code.size
    · have hpc_lt64 : pc < 2 ^ 64 := by omega
      have hpc1_lt64 : pc + 1 < 2 ^ 64 := by omega
      let op : UInt8 := EthLib.Base.byteAt code pc
      have hop_lt : op.toNat < 256 := op.toBitVec.isLt
      have hop_val : ByteArray.number op.toBitVec = u8Val op.toNat := by
        simp [ByteArray.number, u8Val]
      let env36 := env.set 36 (u64Val pc)
      have he36_1 : env36 1 = some (u64Val code.size) := by simp [env36, env_set_ne, he1]
      have hcmp37 : (Prim.scalar (.comparison .lt (Scalar.Ref.local 36) (Scalar.Ref.local 1))).eval args env36 st =
          (.ok (.scalar (.bool true)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 36 _)) (u64_scalar_valid hpc_lt64))
          (scalar_ref_local_eval (scalarEnv_of_env he36_1) (u64_scalar_valid hlen_lt))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
      let env37 := env36.set 37 (.scalar (.bool true))
      let env39 := env37.set 39 (u64Val pc)
      have hcast40 : (Prim.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local 39))).eval args env39 st =
          (.ok (u64Val pc), st) := by
        apply prim_scalar_eval
        have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env37 39 _)) (u64_scalar_valid hpc_lt64)
        exact scalar_cast_unchecked_eval hl (by simp [Scalar.Ty.contains, Scalar.Ty.lower, Scalar.Ty.upper]; omega)
      let env40 := env39.set 40 (u64Val pc)
      let env41 := env40.set 41 (codeView.pointer false true)
      have help42 : Memory.elementPointer st (codeView.pointer false true) pc = .ok (codeView.pointer false false pc) :=
        region_elementPointer hinv.valid hinv.code_reg (by rw [hcode_len]; exact hpc_lt)
      let env42 := env41.set 42 (codeView.pointer false false pc)
      have hload43 : Memory.load st (codeView.pointer false false pc) = .ok (u8Val op.toNat) := by
        rw [← hop_val]; exact hinv.code_rep pc (by rw [hcode_len]; exact hpc_lt)
      let env43 := env42.set 43 (u8Val op.toNat)
      have hnextOp := nextOpcode_eq_zig code pc
      dsimp only at hnextOp
      have hrem_pos : code.size - pc = (code.size - pc - 1) + 1 := by omega
      -- Branch on op == 91 (JUMPDEST)
      by_cases hjd : op.toNat = 91
      · have hop_jd : EthLib.Base.byteAt code pc = EthLib.Execution.Evm.JUMPDEST := by
          apply UInt8.eq_of_toBitVec_eq; apply BitVec.eq_of_toNat_eq; simpa [EthLib.Execution.Evm.JUMPDEST] using hjd
        have hnop : EthLib.Execution.Evm.nextOpcode code pc = pc + 1 := by
          rw [hnextOp]; simp [op, hjd]
        have hfin_eq : EthLib.Execution.Evm.markJumpDestsFrom code (code.size - pc) pc flags =
            EthLib.Execution.Evm.markJumpDestsFrom code (code.size - (pc + 1)) (pc + 1) (flags.set pc true hpc_lt) := by
          rw [hrem_pos]
          simp only [EthLib.Execution.Evm.markJumpDestsFrom, hpc_lt, ↓reduceDIte, hnop, hop_jd, ↓reduceIte]
          exact markJumpDestsFrom_fuel_irrel code _ _ (pc + 1) _ (by omega) (by omega)
        have hcmp45 : (Prim.scalar (.comparison .eq (Scalar.Ref.local 43) (.constant (.int false 8 91)))).eval args env43 st =
            (.ok (.scalar (.bool true)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env42 43 _)) (u8_scalar_valid hop_lt))
            (scalar_ref_const_eval (env := scalarEnv env43) (u8_scalar_valid (by omega : 91 < 256)))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
        let env45 := env43.set 45 (.scalar (.bool true))
        let env46 := env45.set 46 (u64Val pc)
        have hcast47 : (Prim.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local 46))).eval args env46 st =
            (.ok (u64Val pc), st) := by
          apply prim_scalar_eval
          have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env45 46 _)) (u64_scalar_valid hpc_lt64)
          exact scalar_cast_unchecked_eval hl (by simp [Scalar.Ty.contains, Scalar.Ty.lower, Scalar.Ty.upper]; omega)
        let env47 := env46.set 47 (u64Val pc)
        let env48 := env47.set 48 (destsView.pointer true true)
        have help49 : Memory.elementPointer st (destsView.pointer true true) pc = .ok (destsView.pointer true false pc) :=
          region_elementPointer hinv.valid hinv.dests_reg (by rw [hdests_len]; exact hpc_lt)
        let env49 := env48.set 49 (destsView.pointer true false pc)
        obtain ⟨st1, hst1⟩ := ByteArray.Region.write hinv.valid hinv.dests_reg (by rw [hdests_len]; exact hpc_lt) 1
        have hst1_val := Memory.store_preserves_valid st _ _ st1 hinv.valid hst1
        obtain ⟨hst1_nid, hst1_na, hst1_other⟩ := store_byte_meta hst1
        have hst1_slot_pc : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨st0.nextId + 3, 0⟩) = .ok (u64Val pc) :=
          (Memory.load_eq_of_lookup st st1 true false u64Ty ⟨st0.nextId + 3, 0⟩ (hst1_other _ (by dsimp [ByteArray.View.at]; omega))).trans hinv.slot_pc
        have hst1_cell_pc : ∃ c, st1.heap.lookup (st0.nextId + 3) = some c ∧ c.type = u64Ty ∧ c.writable = true := by
          rw [hst1_other _ (by dsimp [ByteArray.View.at]; omega)]; exact hinv.cell_pc
        obtain ⟨st2, hst2, hst2_val, hst2_nid, hst2_na, hst2_lpc, _, hst2_other, hst2_cpc⟩ :=
          store_word8_root_ok st1 (st0.nextId + 3) u64Ty (u64Val (pc + 1)) rfl hst1_val
            (u64_val_valid hpc1_lt64) rfl rfl (by decide) rfl hst1_cell_pc
        let env50 := env49.set 50 (.scalar .unit)
        let env51 := env50.set 51 (u64Val pc)
        have hadd52 : (Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 51) (.constant (.int false 64 1)))).eval
            args env51 st1 = (.ok (u64Val (pc + 1)), st1) :=
          prim_arith_unchecked_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env50 51 _)) (u64_scalar_valid hpc_lt64))
            (scalar_ref_const_eval (env := scalarEnv env51) (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
            (by simp [Scalar.Arithmetic.eval]) (by omega) (by omega)
        let env52 := env51.set 52 (u64Val (pc + 1))
        let env53 := env52.set 53 (.scalar .unit)
        let env44 := env53.set 44 (.scalar .unit)
        let env35 := env44.set 35 (.scalar .unit)
        have hinv2 : Loop2Inv st0 st2 codeView destsView code (pc + 1) (flags.set pc true hpc_lt) := {
          valid := hst2_val
          nextId_eq := by have := hinv.nextId_eq; omega
          nextAddr_le := by have := hinv.nextAddr_le; omega
          code_reg := (hinv.code_reg.stored hst1).stored hst2
          dests_reg := (hinv.dests_reg.stored hst1).stored hst2
          code_rep := represents_of_lookup_eq (hinv.code_rep.stored hdisj (by rw [hdests_len]; exact hpc_lt) hst1)
            (hst2_other _ (by omega))
          dests_rep := by
            intro k hk
            have hk_lt : k < code.size := by rw [← hdests_len]; exact hk
            have hlu_d := hst2_other destsView.address.allocation (by omega)
            have hlm : Memory.load st2 (destsView.pointer false false k) = Memory.load st1 (destsView.pointer false false k) :=
              Memory.load_eq_of_lookup st1 st2 false false ByteArray.byte (destsView.at k) hlu_d
            rw [hlm]
            by_cases hkp : k = pc
            · subst hkp
              have hlr := load_byte_ro_of_store hinv.valid hinv.dests_reg (by rw [hdests_len]; exact hpc_lt) hst1
              have hget : (flags.set k true hpc_lt)[k]'hk_lt = true := by simp [Vector.getElem_set]
              simpa [hk_lt, hget] using hlr
            · rw [ByteArray.load_byte_after_store_distinct hst1 (.inr (by omega))]
              have hget : (flags.set pc true hpc_lt)[k]'hk_lt = flags[k]'hk_lt := by
                simp [Vector.getElem_set, Ne.symm hkp]
              have hprev := hinv.dests_rep k hk
              simpa [hk_lt, hget] using hprev
          slot_code :=
            (Memory.load_eq_of_lookup st1 st2 false false (bytePtrTy false) ⟨st0.nextId, 0⟩ (hst2_other st0.nextId (by omega))).trans
              ((Memory.load_eq_of_lookup st st1 false false (bytePtrTy false) ⟨st0.nextId, 0⟩ (hst1_other st0.nextId (by dsimp [ByteArray.View.at]; omega))).trans hinv.slot_code)
          slot_dests :=
            (Memory.load_eq_of_lookup st1 st2 false false (bytePtrTy true) ⟨st0.nextId + 1, 0⟩ (hst2_other (st0.nextId + 1) (by omega))).trans
              ((Memory.load_eq_of_lookup st st1 false false (bytePtrTy true) ⟨st0.nextId + 1, 0⟩ (hst1_other (st0.nextId + 1) (by dsimp [ByteArray.View.at]; omega))).trans hinv.slot_dests)
          slot_pc := hst2_lpc
          cell_pc := hst2_cpc
          pres := fun id hid hne =>
            (hst2_other id (by omega)).trans ((hst1_other id (by dsimp [ByteArray.View.at]; exact hne)).trans (hinv.pres id hid hne))
        }
        obtain ⟨stF, envF, hvF, hnidF, hnaF, hcrF, hdrF, hcrepF, hdrepF, hpresF, htail⟩ :=
          ih (pc + 1) (flags.set pc true hpc_lt) st2 env35 (by omega) (by omega)
            (by simp [env35, env44, env53, env52, env51, env50, env49, env48, env47, env46, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he1])
            (by simp [env35, env44, env53, env52, env51, env50, env49, env48, env47, env46, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he6])
            (by simp [env35, env44, env53, env52, env51, env50, env49, env48, env47, env46, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he9])
            (by simp [env35, env44, env53, env52, env51, env50, env49, env48, env47, env46, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31])
            hinv2
        refine ⟨stF, envF, hvF, hnidF, hnaF, hcrF, hdrF, hcrepF, by simpa only [hfin_eq] using hdrepF, hpresF, ?_⟩
        unfold loop2Body
        apply steps_block
        apply steps_bind (prim_load_eval (ref_local_eval he31 (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
        apply steps_bind hcmp37 (bool_val_hasType true)
        apply steps_branch_true (ref_local_eval (env_set_self env36 37 _) (bool_val_valid true))
        apply steps_bind (prim_load_eval (ref_local_eval (by simp [env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
        apply steps_bind hcast40 (u64_val_hasType hpc_lt64)
        apply steps_bind (prim_load_eval (ref_local_eval (by simp [env40, env39, env37, env36, env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hinv.slot_code) (ptr_val_hasType _ _ _ _)
        apply steps_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env40 41 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env41, env40, env_set_ne, env_set_self]) (u64_val_valid hpc_lt64)) help42) (ptr_val_hasType _ _ _ _)
        apply steps_bind (prim_load_eval (ref_local_eval (env_set_self env41 42 _) (ptr_val_valid _ _ _ _)) hload43) (u8_val_hasType hop_lt)
        apply steps_block
        apply steps_bind hcmp45 (bool_val_hasType true)
        apply steps_branch_true (ref_local_eval (env_set_self env43 45 _) (bool_val_valid true))
        apply steps_bind (prim_load_eval (ref_local_eval (by simp [env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
        apply steps_bind hcast47 (u64_val_hasType hpc_lt64)
        apply steps_bind (prim_load_eval (ref_local_eval (by simp [env47, env46, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he9]) (ptr_val_valid _ _ _ _)) hinv.slot_dests) (ptr_val_hasType _ _ _ _)
        apply steps_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env47 48 _) (ptr_val_valid _ _ _ _))
          (ref_local_eval (by simp [env48, env47, env_set_ne, env_set_self]) (u64_val_valid hpc_lt64)) help49) (ptr_val_hasType _ _ _ _)
        have hst1' : (Prim.store (Ref.local 49) (.constant (.scalar (.int false 8 1)))).eval args env49 st =
            (.ok (.scalar .unit), st1) :=
          prim_store_eval (ref_local_eval (env_set_self env48 49 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u8_val_valid (by omega : 1 < 256))) hst1
        apply steps_bind hst1' unit_val_hasType
        apply steps_bind (prim_load_eval (ref_local_eval (by simp [env50, env49, env48, env47, env46, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _)) hst1_slot_pc) (u64_val_hasType hpc_lt64)
        apply steps_bind hadd52 (u64_val_hasType hpc1_lt64)
        have hst2' : (Prim.store (Ref.local 31) (Ref.local 52)).eval args env52 st1 = (.ok (.scalar .unit), st2) :=
          prim_store_eval (ref_local_eval (by simp [env52, env51, env50, env49, env48, env47, env46, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self env51 52 _) (u64_val_valid hpc1_lt64)) hst2
        apply steps_bind hst2' unit_val_hasType
        apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact steps_repeat_hit htail
      · -- op != 91
        have hop_njd : EthLib.Base.byteAt code pc ≠ EthLib.Execution.Evm.JUMPDEST := by
          intro h; apply hjd; change (EthLib.Base.byteAt code pc).toNat = 91; rw [h]; rfl
        have hcmp45 : (Prim.scalar (.comparison .eq (Scalar.Ref.local 43) (.constant (.int false 8 91)))).eval args env43 st =
            (.ok (.scalar (.bool false)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env42 43 _)) (u8_scalar_valid hop_lt))
            (scalar_ref_const_eval (env := scalarEnv env43) (u8_scalar_valid (by omega : 91 < 256)))
            (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
        let env45 := env43.set 45 (.scalar (.bool false))
        have he45_43 : env45 43 = some (u8Val op.toNat) := by simp [env45, env43, env_set_ne, env_set_self]
        have hcmp56 : (Prim.scalar (.comparison .ge (Scalar.Ref.local 43) (.constant (.int false 8 96)))).eval args env45 st =
            (.ok (.scalar (.bool (decide ((op.toNat : Int) ≥ 96)))), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env he45_43) (u8_scalar_valid hop_lt))
            (scalar_ref_const_eval (env := scalarEnv env45) (u8_scalar_valid (by omega : 96 < 256)))
            rfl
        let env56 := env45.set 56 (.scalar (.bool (decide ((op.toNat : Int) ≥ 96))))
        have he56_43 : env56 43 = some (u8Val op.toNat) := by simp [env56, env_set_ne, he45_43]
        -- Branch on PUSH1..PUSH32: 96 ≤ op.toNat ∧ op.toNat ≤ 127
        by_cases hpush : 96 ≤ op.toNat ∧ op.toNat ≤ 127
        · have hge_t : decide ((op.toNat : Int) ≥ 96) = true := by simp only [decide_eq_true_eq]; omega
          have hcmp59 : (Prim.scalar (.comparison .le (Scalar.Ref.local 43) (.constant (.int false 8 127)))).eval args env56 st =
              (.ok (.scalar (.bool true)), st) :=
            prim_cmp_u_eval
              (scalar_ref_local_eval (scalarEnv_of_env he56_43) (u8_scalar_valid hop_lt))
              (scalar_ref_const_eval (env := scalarEnv env56) (u8_scalar_valid (by omega : 127 < 256)))
              (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
          let env59 := env56.set 59 (.scalar (.bool true))
          let env57 := env59.set 57 (.scalar (.bool true))
          have he57_43 : env57 43 = some (u8Val op.toNat) := by simp [env57, env59, env_set_ne, he56_43]
          let diff : Nat := op.toNat - 96
          let step : Nat := diff + 2
          have hdiff_lt : diff < 256 := by omega
          have hstep_lt64 : step < 2 ^ 64 := by omega
          have hsub62 : (Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 43) (.constant (.int false 8 96)))).eval
              args env57 st = (.ok (u8Val diff), st) :=
            prim_arith_unchecked_eval
              (scalar_ref_local_eval (scalarEnv_of_env he57_43) (u8_scalar_valid hop_lt))
              (scalar_ref_const_eval (env := scalarEnv env57) (u8_scalar_valid (by omega : 96 < 256)))
              (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by omega)
          let env62 := env57.set 62 (u8Val diff)
          have hcast63 : (Prim.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local 62))).eval args env62 st =
              (.ok (u64Val diff), st) := by
            apply prim_scalar_eval
            have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env57 62 _)) (u8_scalar_valid hdiff_lt)
            exact scalar_cast_unchecked_eval hl (by simp [Scalar.Ty.contains, Scalar.Ty.lower, Scalar.Ty.upper]; omega)
          let env63 := env62.set 63 (u64Val diff)
          have hadd64 : (Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 63) (.constant (.int false 64 2)))).eval
              args env63 st = (.ok (u64Val step), st) :=
            prim_arith_unchecked_eval
              (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env62 63 _)) (u64_scalar_valid (by omega)))
              (scalar_ref_const_eval (env := scalarEnv env63) (u64_scalar_valid (by omega : 2 < 2 ^ 64)))
              (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by omega)
          let env64 := env63.set 64 (u64Val step)
          let env66 := env64.set 66 (u64Val pc)
          have he66_1 : env66 1 = some (u64Val code.size) := by
            simp [env66, env64, env63, env62, env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he1]
          have hsub67 : (Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 1) (Scalar.Ref.local 66))).eval
              args env66 st = (.ok (u64Val (code.size - pc)), st) :=
            prim_arith_unchecked_eval
              (scalar_ref_local_eval (scalarEnv_of_env he66_1) (u64_scalar_valid hlen_lt))
              (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env64 66 _)) (u64_scalar_valid hpc_lt64))
              (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by omega)
          let env67 := env66.set 67 (u64Val (code.size - pc))
          have he67_64 : env67 64 = some (u64Val step) := by simp [env67, env66, env64, env_set_ne, env_set_self]
          have hnop : EthLib.Execution.Evm.nextOpcode code pc = pc + step := by
            rw [hnextOp]; simp [op, hpush, step, diff]
          by_cases hgt : step > code.size - pc
          · -- Early break out of block 33!
            have hfin_eq : EthLib.Execution.Evm.markJumpDestsFrom code (code.size - pc) pc flags = flags := by
              rw [hrem_pos]
              simp only [EthLib.Execution.Evm.markJumpDestsFrom, hpc_lt, ↓reduceDIte, hnop, hop_njd, ↓reduceIte]
              exact markJumpDestsFrom_oob code _ (pc + step) flags (by omega)
            have hcmp68 : (Prim.scalar (.comparison .gt (Scalar.Ref.local 64) (Scalar.Ref.local 67))).eval args env67 st =
                (.ok (.scalar (.bool true)), st) :=
              prim_cmp_u_eval
                (scalar_ref_local_eval (scalarEnv_of_env he67_64) (u64_scalar_valid hstep_lt64))
                (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env66 67 _)) (u64_scalar_valid (by omega)))
                (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
            let env68 := env67.set 68 (.scalar (.bool true))
            let env33 := env68.set 33 (.scalar .unit)
            refine ⟨st, env33, hinv.valid, hinv.nextId_eq, hinv.nextAddr_le, hinv.code_reg, hinv.dests_reg, hinv.code_rep,
              by simpa only [hfin_eq] using hinv.dests_rep, hinv.pres, ?_⟩
            unfold loop2Body
            apply steps_block
            apply steps_bind (prim_load_eval (ref_local_eval he31 (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
            apply steps_bind hcmp37 (bool_val_hasType true)
            apply steps_branch_true (ref_local_eval (env_set_self env36 37 _) (bool_val_valid true))
            apply steps_bind (prim_load_eval (ref_local_eval (by simp [env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
            apply steps_bind hcast40 (u64_val_hasType hpc_lt64)
            apply steps_bind (prim_load_eval (ref_local_eval (by simp [env40, env39, env37, env36, env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hinv.slot_code) (ptr_val_hasType _ _ _ _)
            apply steps_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env40 41 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env41, env40, env_set_ne, env_set_self]) (u64_val_valid hpc_lt64)) help42) (ptr_val_hasType _ _ _ _)
            apply steps_bind (prim_load_eval (ref_local_eval (env_set_self env41 42 _) (ptr_val_valid _ _ _ _)) hload43) (u8_val_hasType hop_lt)
            apply steps_block
            apply steps_bind hcmp45 (bool_val_hasType false)
            apply steps_branch_false (ref_local_eval (env_set_self env43 45 _) (bool_val_valid false))
            apply steps_block
            apply steps_bind hcmp56 (bool_val_hasType _)
            apply steps_block
            have hbr56 : (Ref.local 56).eval env56 = .ok (.scalar (.bool true)) := by
              rw [ref_local_eval (env_set_self env45 56 _) (bool_val_valid _), hge_t]
            apply steps_branch_true hbr56
            apply steps_bind hcmp59 (bool_val_hasType true)
            apply steps_jump_hit (ref_local_eval (env_set_self env56 59 _) (bool_val_valid true)) (bool_val_hasType true)
            apply steps_branch_true (ref_local_eval (env_set_self env59 57 _) (bool_val_valid true))
            apply steps_bind hsub62 (u8_val_hasType hdiff_lt)
            apply steps_bind hcast63 (u64_val_hasType (by omega))
            apply steps_bind hadd64 (u64_val_hasType hstep_lt64)
            apply steps_block
            apply steps_bind (prim_load_eval (ref_local_eval (by simp [env64, env63, env62, env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
            apply steps_bind hsub67 (u64_val_hasType (by omega))
            apply steps_bind hcmp68 (bool_val_hasType true)
            apply steps_branch_true (ref_local_eval (env_set_self env67 68 _) (bool_val_valid true))
            exact steps_jump_miss5 (ref_const_eval unit_val_valid)
              (by decide) (by decide) (by decide) (by decide) (by decide) unit_val_hasType (Steps.refl _)
          · -- step ≤ code.size - pc: advance pc := pc + step
            have hpc_next_le : pc + step ≤ code.size := by omega
            have hpc_next_lt64 : pc + step < 2 ^ 64 := by omega
            have hfin_eq : EthLib.Execution.Evm.markJumpDestsFrom code (code.size - pc) pc flags =
                EthLib.Execution.Evm.markJumpDestsFrom code (code.size - (pc + step)) (pc + step) flags := by
              rw [hrem_pos]
              simp only [EthLib.Execution.Evm.markJumpDestsFrom, hpc_lt, ↓reduceDIte, hnop, hop_njd, ↓reduceIte]
              exact markJumpDestsFrom_fuel_irrel code _ _ (pc + step) flags (by omega) (by omega)
            have hcmp68 : (Prim.scalar (.comparison .gt (Scalar.Ref.local 64) (Scalar.Ref.local 67))).eval args env67 st =
                (.ok (.scalar (.bool false)), st) :=
              prim_cmp_u_eval
                (scalar_ref_local_eval (scalarEnv_of_env he67_64) (u64_scalar_valid hstep_lt64))
                (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env66 67 _)) (u64_scalar_valid (by omega)))
                (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
            let env68 := env67.set 68 (.scalar (.bool false))
            let env65 := env68.set 65 (.scalar .unit)
            let env72 := env65.set 72 (u64Val pc)
            have he72_64 : env72 64 = some (u64Val step) := by simp [env72, env65, env68, env_set_ne, he67_64]
            have hadd73 : (Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 72) (Scalar.Ref.local 64))).eval
                args env72 st = (.ok (u64Val (pc + step)), st) :=
              prim_arith_unchecked_eval
                (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env65 72 _)) (u64_scalar_valid hpc_lt64))
                (scalar_ref_local_eval (scalarEnv_of_env he72_64) (u64_scalar_valid hstep_lt64))
                (by simp [Scalar.Arithmetic.eval]) (by omega) (by omega)
            obtain ⟨st2, hst2, hst2_val, hst2_nid, hst2_na, hst2_lpc, _, hst2_other, hst2_cpc⟩ :=
              store_word8_root_ok st (st0.nextId + 3) u64Ty (u64Val (pc + step)) rfl hinv.valid
                (u64_val_valid hpc_next_lt64) rfl rfl (by decide) rfl hinv.cell_pc
            let env73 := env72.set 73 (u64Val (pc + step))
            let env74 := env73.set 74 (.scalar .unit)
            let env55 := env74.set 55 (.scalar .unit)
            let env44 := env55.set 44 (.scalar .unit)
            let env35 := env44.set 35 (.scalar .unit)
            have hinv2 : Loop2Inv st0 st2 codeView destsView code (pc + step) flags := {
              valid := hst2_val
              nextId_eq := by have := hinv.nextId_eq; omega
              nextAddr_le := by have := hinv.nextAddr_le; omega
              code_reg := hinv.code_reg.stored hst2
              dests_reg := hinv.dests_reg.stored hst2
              code_rep := represents_of_lookup_eq hinv.code_rep (hst2_other _ (by omega))
              dests_rep := represents_of_lookup_eq hinv.dests_rep (hst2_other _ (by omega))
              slot_code := (Memory.load_eq_of_lookup st st2 false false (bytePtrTy false) ⟨st0.nextId, 0⟩ (hst2_other st0.nextId (by omega))).trans hinv.slot_code
              slot_dests := (Memory.load_eq_of_lookup st st2 false false (bytePtrTy true) ⟨st0.nextId + 1, 0⟩ (hst2_other (st0.nextId + 1) (by omega))).trans hinv.slot_dests
              slot_pc := hst2_lpc
              cell_pc := hst2_cpc
              pres := fun id hid hne => (hst2_other id (by omega)).trans (hinv.pres id hid hne)
            }
            obtain ⟨stF, envF, hvF, hnidF, hnaF, hcrF, hdrF, hcrepF, hdrepF, hpresF, htail⟩ :=
              ih (pc + step) flags st2 env35 hpc_next_le (by omega)
                (by simp [env35, env44, env55, env74, env73, env72, env65, env68, env67, env66, env64, env63, env62, env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he1])
                (by simp [env35, env44, env55, env74, env73, env72, env65, env68, env67, env66, env64, env63, env62, env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he6])
                (by simp [env35, env44, env55, env74, env73, env72, env65, env68, env67, env66, env64, env63, env62, env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he9])
                (by simp [env35, env44, env55, env74, env73, env72, env65, env68, env67, env66, env64, env63, env62, env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31])
                hinv2
            refine ⟨stF, envF, hvF, hnidF, hnaF, hcrF, hdrF, hcrepF, by simpa only [hfin_eq] using hdrepF, hpresF, ?_⟩
            unfold loop2Body
            apply steps_block
            apply steps_bind (prim_load_eval (ref_local_eval he31 (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
            apply steps_bind hcmp37 (bool_val_hasType true)
            apply steps_branch_true (ref_local_eval (env_set_self env36 37 _) (bool_val_valid true))
            apply steps_bind (prim_load_eval (ref_local_eval (by simp [env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
            apply steps_bind hcast40 (u64_val_hasType hpc_lt64)
            apply steps_bind (prim_load_eval (ref_local_eval (by simp [env40, env39, env37, env36, env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hinv.slot_code) (ptr_val_hasType _ _ _ _)
            apply steps_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env40 41 _) (ptr_val_valid _ _ _ _))
              (ref_local_eval (by simp [env41, env40, env_set_ne, env_set_self]) (u64_val_valid hpc_lt64)) help42) (ptr_val_hasType _ _ _ _)
            apply steps_bind (prim_load_eval (ref_local_eval (env_set_self env41 42 _) (ptr_val_valid _ _ _ _)) hload43) (u8_val_hasType hop_lt)
            apply steps_block
            apply steps_bind hcmp45 (bool_val_hasType false)
            apply steps_branch_false (ref_local_eval (env_set_self env43 45 _) (bool_val_valid false))
            apply steps_block
            apply steps_bind hcmp56 (bool_val_hasType _)
            apply steps_block
            have hbr56 : (Ref.local 56).eval env56 = .ok (.scalar (.bool true)) := by
              rw [ref_local_eval (env_set_self env45 56 _) (bool_val_valid _), hge_t]
            apply steps_branch_true hbr56
            apply steps_bind hcmp59 (bool_val_hasType true)
            apply steps_jump_hit (ref_local_eval (env_set_self env56 59 _) (bool_val_valid true)) (bool_val_hasType true)
            apply steps_branch_true (ref_local_eval (env_set_self env59 57 _) (bool_val_valid true))
            apply steps_bind hsub62 (u8_val_hasType hdiff_lt)
            apply steps_bind hcast63 (u64_val_hasType (by omega))
            apply steps_bind hadd64 (u64_val_hasType hstep_lt64)
            apply steps_block
            apply steps_bind (prim_load_eval (ref_local_eval (by simp [env64, env63, env62, env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
            apply steps_bind hsub67 (u64_val_hasType (by omega))
            apply steps_bind hcmp68 (bool_val_hasType false)
            apply steps_branch_false (ref_local_eval (env_set_self env67 68 _) (bool_val_valid false))
            apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply steps_bind (prim_load_eval (ref_local_eval (by simp [env65, env68, env67, env66, env64, env63, env62, env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
            apply steps_bind hadd73 (u64_val_hasType hpc_next_lt64)
            have hst2' : (Prim.store (Ref.local 31) (Ref.local 73)).eval args env73 st = (.ok (.scalar .unit), st2) :=
              prim_store_eval (ref_local_eval (by simp [env73, env72, env65, env68, env67, env66, env64, env63, env62, env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _))
                (ref_local_eval (env_set_self env72 73 _) (u64_val_valid hpc_next_lt64)) hst2
            apply steps_bind hst2' unit_val_hasType
            apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
            exact steps_repeat_hit htail
        · -- Neither JUMPDEST nor PUSH1..PUSH32: pc := pc + 1
          have hnop : EthLib.Execution.Evm.nextOpcode code pc = pc + 1 := by
            rw [hnextOp]; simp [op, hpush]
          have hfin_eq : EthLib.Execution.Evm.markJumpDestsFrom code (code.size - pc) pc flags =
              EthLib.Execution.Evm.markJumpDestsFrom code (code.size - (pc + 1)) (pc + 1) flags := by
            rw [hrem_pos]
            simp only [EthLib.Execution.Evm.markJumpDestsFrom, hpc_lt, ↓reduceDIte, hnop, hop_njd, ↓reduceIte]
            exact markJumpDestsFrom_fuel_irrel code _ _ (pc + 1) flags (by omega) (by omega)
          obtain ⟨st2, hst2, hst2_val, hst2_nid, hst2_na, hst2_lpc, _, hst2_other, hst2_cpc⟩ :=
            store_word8_root_ok st (st0.nextId + 3) u64Ty (u64Val (pc + 1)) rfl hinv.valid
              (u64_val_valid hpc1_lt64) rfl rfl (by decide) rfl hinv.cell_pc
          have hshort : ∃ env57,
              env57 1 = some (u64Val code.size) ∧
              env57 6 = some (.pointer (.pointer false false (bytePtrTy false)) ⟨st0.nextId, 0⟩) ∧
              env57 9 = some (.pointer (.pointer false false (bytePtrTy true)) ⟨st0.nextId + 1, 0⟩) ∧
              env57 31 = some (.pointer (.pointer true false u64Ty) ⟨st0.nextId + 3, 0⟩) ∧
              env57 57 = some (.scalar (.bool false)) ∧
              ∀ (next57 : Control.Code Ty Prim Ref true) (fs : List (Frame Ty Prim Ref)),
                Steps semantics args
                  (.suspended ⟨.block 57 (.scalar .bool)
                    (.branch (.local 56)
                      (.bind 59 (.scalar .bool) (.scalar (.comparison .le (.local 43) (.constant (.int false 8 127))))
                        (.jump 57 (.local 59)))
                      (.jump 57 (.constant (.scalar (.bool false)))))
                    next57, env56, st, fs⟩)
                  (.suspended ⟨next57, env57, st, fs⟩) := by
            by_cases hge : 96 ≤ op.toNat
            · have hge_t : decide ((op.toNat : Int) ≥ 96) = true := by simp only [decide_eq_true_eq]; omega
              have hcmp59 : (Prim.scalar (.comparison .le (Scalar.Ref.local 43) (.constant (.int false 8 127)))).eval args env56 st =
                  (.ok (.scalar (.bool false)), st) :=
                prim_cmp_u_eval
                  (scalar_ref_local_eval (scalarEnv_of_env he56_43) (u8_scalar_valid hop_lt))
                  (scalar_ref_const_eval (env := scalarEnv env56) (u8_scalar_valid (by omega : 127 < 256)))
                  (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
              let env59 := env56.set 59 (.scalar (.bool false))
              let env57 := env59.set 57 (.scalar (.bool false))
              refine ⟨env57,
                by simp [env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he1],
                by simp [env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he6],
                by simp [env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he9],
                by simp [env57, env59, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31],
                env_set_self env59 57 _, fun next57 fs => ?_⟩
              apply steps_block
              have hbr56 : (Ref.local 56).eval env56 = .ok (.scalar (.bool true)) := by
                rw [ref_local_eval (env_set_self env45 56 _) (bool_val_valid _), hge_t]
              apply steps_branch_true hbr56
              apply steps_bind hcmp59 (bool_val_hasType false)
              exact steps_jump_hit (ref_local_eval (env_set_self env56 59 _) (bool_val_valid false)) (bool_val_hasType false) (Steps.refl _)
            · have hge_f : decide ((op.toNat : Int) ≥ 96) = false := decide_eq_false (by omega)
              let env57 := env56.set 57 (.scalar (.bool false))
              refine ⟨env57,
                by simp [env57, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he1],
                by simp [env57, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he6],
                by simp [env57, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he9],
                by simp [env57, env56, env45, env43, env42, env41, env40, env39, env37, env36, env_set_ne, he31],
                env_set_self env56 57 _, fun next57 fs => ?_⟩
              apply steps_block
              have hbr56 : (Ref.local 56).eval env56 = .ok (.scalar (.bool false)) := by
                rw [ref_local_eval (env_set_self env45 56 _) (bool_val_valid _), hge_f]
              apply steps_branch_false hbr56
              exact steps_jump_hit (ref_const_eval (bool_val_valid false)) (bool_val_hasType false) (Steps.refl _)
          obtain ⟨env57, he57_1, he57_6, he57_9, he57_31, he57_57, hsteps57⟩ := hshort
          let env76 := env57.set 76 (u64Val pc)
          have hadd77 : (Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 76) (.constant (.int false 64 1)))).eval
              args env76 st = (.ok (u64Val (pc + 1)), st) :=
            prim_arith_unchecked_eval
              (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env57 76 _)) (u64_scalar_valid hpc_lt64))
              (scalar_ref_const_eval (env := scalarEnv env76) (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
              (by simp [Scalar.Arithmetic.eval]) (by omega) (by omega)
          let env77 := env76.set 77 (u64Val (pc + 1))
          let env78 := env77.set 78 (.scalar .unit)
          let env55 := env78.set 55 (.scalar .unit)
          let env44 := env55.set 44 (.scalar .unit)
          let env35 := env44.set 35 (.scalar .unit)
          have hinv2 : Loop2Inv st0 st2 codeView destsView code (pc + 1) flags := {
            valid := hst2_val
            nextId_eq := by have := hinv.nextId_eq; omega
            nextAddr_le := by have := hinv.nextAddr_le; omega
            code_reg := hinv.code_reg.stored hst2
            dests_reg := hinv.dests_reg.stored hst2
            code_rep := represents_of_lookup_eq hinv.code_rep (hst2_other _ (by omega))
            dests_rep := represents_of_lookup_eq hinv.dests_rep (hst2_other _ (by omega))
            slot_code := (Memory.load_eq_of_lookup st st2 false false (bytePtrTy false) ⟨st0.nextId, 0⟩ (hst2_other st0.nextId (by omega))).trans hinv.slot_code
            slot_dests := (Memory.load_eq_of_lookup st st2 false false (bytePtrTy true) ⟨st0.nextId + 1, 0⟩ (hst2_other (st0.nextId + 1) (by omega))).trans hinv.slot_dests
            slot_pc := hst2_lpc
            cell_pc := hst2_cpc
            pres := fun id hid hne => (hst2_other id (by omega)).trans (hinv.pres id hid hne)
          }
          obtain ⟨stF, envF, hvF, hnidF, hnaF, hcrF, hdrF, hcrepF, hdrepF, hpresF, htail⟩ :=
            ih (pc + 1) flags st2 env35 (by omega) (by omega)
              (by simp [env35, env44, env55, env78, env77, env76, env_set_ne, he57_1])
              (by simp [env35, env44, env55, env78, env77, env76, env_set_ne, he57_6])
              (by simp [env35, env44, env55, env78, env77, env76, env_set_ne, he57_9])
              (by simp [env35, env44, env55, env78, env77, env76, env_set_ne, he57_31])
              hinv2
          refine ⟨stF, envF, hvF, hnidF, hnaF, hcrF, hdrF, hcrepF, by simpa only [hfin_eq] using hdrepF, hpresF, ?_⟩
          unfold loop2Body
          apply steps_block
          apply steps_bind (prim_load_eval (ref_local_eval he31 (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
          apply steps_bind hcmp37 (bool_val_hasType true)
          apply steps_branch_true (ref_local_eval (env_set_self env36 37 _) (bool_val_valid true))
          apply steps_bind (prim_load_eval (ref_local_eval (by simp [env37, env36, env_set_ne, he31]) (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
          apply steps_bind hcast40 (u64_val_hasType hpc_lt64)
          apply steps_bind (prim_load_eval (ref_local_eval (by simp [env40, env39, env37, env36, env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hinv.slot_code) (ptr_val_hasType _ _ _ _)
          apply steps_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env40 41 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env41, env40, env_set_ne, env_set_self]) (u64_val_valid hpc_lt64)) help42) (ptr_val_hasType _ _ _ _)
          apply steps_bind (prim_load_eval (ref_local_eval (env_set_self env41 42 _) (ptr_val_valid _ _ _ _)) hload43) (u8_val_hasType hop_lt)
          apply steps_block
          apply steps_bind hcmp45 (bool_val_hasType false)
          apply steps_branch_false (ref_local_eval (env_set_self env43 45 _) (bool_val_valid false))
          apply steps_block
          apply steps_bind hcmp56 (bool_val_hasType _)
          apply steps_trans (hsteps57 _ _)
          apply steps_branch_false (ref_local_eval he57_57 (bool_val_valid false))
          apply steps_bind (prim_load_eval (ref_local_eval he57_31 (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hpc_lt64)
          apply steps_bind hadd77 (u64_val_hasType hpc1_lt64)
          have hst2' : (Prim.store (Ref.local 31) (Ref.local 77)).eval args env77 st = (.ok (.scalar .unit), st2) :=
            prim_store_eval (ref_local_eval (by simp [env77, env76, env_set_ne, he57_31]) (ptr_val_valid _ _ _ _))
              (ref_local_eval (env_set_self env76 77 _) (u64_val_valid hpc1_lt64)) hst2
          apply steps_bind hst2' unit_val_hasType
          apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          exact steps_repeat_hit htail
    · -- pc = code.size
      have hpc_eq : pc = code.size := by omega
      subst hpc_eq
      have hfin : EthLib.Execution.Evm.markJumpDestsFrom code (code.size - code.size) code.size flags = flags := by
        simp [EthLib.Execution.Evm.markJumpDestsFrom]
      let env36 := env.set 36 (u64Val code.size)
      have he36_1 : env36 1 = some (u64Val code.size) := by simp [env36, env_set_ne, he1]
      have hcmp : (Prim.scalar (.comparison .lt (Scalar.Ref.local 36) (Scalar.Ref.local 1))).eval args env36 st =
          (.ok (.scalar (.bool false)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 36 _)) (u64_scalar_valid hlen_lt))
          (scalar_ref_local_eval (scalarEnv_of_env he36_1) (u64_scalar_valid hlen_lt))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env37 := env36.set 37 (.scalar (.bool false))
      let env33 := env37.set 33 (.scalar .unit)
      refine ⟨st, env33, hinv.valid, hinv.nextId_eq, hinv.nextAddr_le, hinv.code_reg, hinv.dests_reg, hinv.code_rep,
        by simpa only [hfin] using hinv.dests_rep, hinv.pres, ?_⟩
      unfold loop2Body
      apply steps_block
      apply steps_bind (prim_load_eval (ref_local_eval he31 (ptr_val_valid _ _ _ _)) hinv.slot_pc) (u64_val_hasType hlen_lt)
      apply steps_bind hcmp (bool_val_hasType false)
      apply steps_branch_false (ref_local_eval (env_set_self env36 37 _) (bool_val_valid false))
      exact steps_jump_miss2 (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType (Steps.refl _)

/-! ## Top-level Zean AIR ↔ `EthLib.Execution.Evm.validJumpDestinations` theorem -/

theorem mark_jump_dests_eq_ethlib (state : State) (codeView destsView : ByteArray.View) (code : ByteArray)
    (hvalid : state.valid = true)
    (hpos : 0 < state.nextAddress)
    (hroom : state.nextAddress + 64 < Memory.addressLimit)
    (hcode_reg : ByteArray.Region state codeView false)
    (hdests_reg : ByteArray.Region state destsView true)
    (hcode_len : codeView.length = code.size)
    (hdests_len : destsView.length = code.size)
    (hlen_lt : code.size < 2 ^ 64)
    (hdisj : ByteArray.Disjoint codeView destsView)
    (hcode_rep : ByteArray.Represents state codeView (fun k => (EthLib.Base.byteAt code k).toBitVec)) :
    let args := [codeView.pointer false true, u64Val code.size, destsView.pointer true true]
    ∃ fuel after,
      Generated.fn_mark_jump_dests.runFuel fuel args state = .finished (.ok (.scalar .unit)) after ∧
      after.valid = true ∧
      after.nextAddress ≤ state.nextAddress + 64 ∧
      ByteArray.Region after destsView true ∧
      ByteArray.Represents after codeView (fun k => (EthLib.Base.byteAt code k).toBitVec) ∧
      ByteArray.Represents after destsView
        (fun k => if EthLib.Execution.Evm.isValidJumpDest (EthLib.Execution.Evm.validJumpDestinations code) k
                  then 1 else 0) ∧
      (∀ id < state.nextId, id ≠ destsView.address.allocation → after.heap.lookup id = state.heap.lookup id) := by
  intro args
  have hcode_lt : codeView.address.allocation < state.nextId := region_alloc_lt hvalid hcode_reg
  have hdests_lt : destsView.address.allocation < state.nextId := region_alloc_lt hvalid hdests_reg
  have hacc : Generated.fn_mark_jump_dests.accepts args state = true := by
    simp [Program.accepts, Generated.fn_mark_jump_dests, args, hvalid,
      u64_val_hasType hlen_lt, ByteArray.View.pointer, ByteArray.byte]
  -- Allocate & initialize slots 4 (code_ptr), 7 (dests_ptr), 10 (i = 0)
  obtain ⟨stA1, ha1, hvA1, hnidA1, hnaA1, hposA1, hluA1, hcA1⟩ :=
    alloc_word8_ok state (bytePtrTy false) rfl hvalid hpos (by omega)
  obtain ⟨stS1, hs1, hvS1, hnidS1, hnaS1, _, hlrS1, hluS1, hcS1⟩ :=
    store_word8_root_ok stA1 state.nextId (bytePtrTy false) (codeView.pointer false true) rfl hvA1
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) rfl hcA1
  have hcast6 : Memory.pointerCast stS1 (.pointer false false (bytePtrTy false))
      (.pointer (.pointer true false (bytePtrTy false)) ⟨state.nextId, 0⟩) =
      .ok (.pointer (.pointer false false (bytePtrTy false)) ⟨state.nextId, 0⟩) :=
    pointerCast_root_const rfl hvS1 (let ⟨c, h1, h2, _⟩ := hcS1; ⟨c, h1, h2⟩)
  obtain ⟨stA2, ha2, hvA2, hnidA2, hnaA2, hposA2, hluA2, hcA2⟩ :=
    alloc_word8_ok stS1 (bytePtrTy true) rfl hvS1 (by omega) (by omega)
  have hstS1_nid : stS1.nextId = state.nextId + 1 := by omega
  obtain ⟨stS2, hs2, hvS2, hnidS2, hnaS2, _, hlrS2, hluS2, hcS2⟩ :=
    store_word8_root_ok stA2 (state.nextId + 1) (bytePtrTy true) (destsView.pointer true true) rfl hvA2
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) rfl (by rw [← hstS1_nid]; exact hcA2)
  have hcast9 : Memory.pointerCast stS2 (.pointer false false (bytePtrTy true))
      (.pointer (.pointer true false (bytePtrTy true)) ⟨state.nextId + 1, 0⟩) =
      .ok (.pointer (.pointer false false (bytePtrTy true)) ⟨state.nextId + 1, 0⟩) :=
    pointerCast_root_const rfl hvS2 (let ⟨c, h1, h2, _⟩ := hcS2; ⟨c, h1, h2⟩)
  obtain ⟨stA3, ha3, hvA3, hnidA3, hnaA3, hposA3, hluA3, hcA3⟩ :=
    alloc_word8_ok stS2 u64Ty rfl hvS2 (by omega) (by omega)
  have hstS2_nid : stS2.nextId = state.nextId + 2 := by omega
  obtain ⟨stS3, hs3, hvS3, hnidS3, hnaS3, hlwS3, _, hluS3, hcS3⟩ :=
    store_word8_root_ok stA3 (state.nextId + 2) u64Ty (u64Val 0) rfl hvA3
      (u64_val_valid (by omega : 0 < 2 ^ 64)) rfl rfl (by decide) rfl
      (by rw [← hstS2_nid]; exact hcA3)
  have hpres_S3 : ∀ id < state.nextId, stS3.heap.lookup id = state.heap.lookup id := by
    intro id hid
    rw [hluS3 id (by omega), hluA3 id (by omega), hluS2 id (by omega), hluA2 id (by omega),
      hluS1 id (by omega), hluA1 id (by omega)]
  have hslot_code_S3 : Memory.load stS3 (.pointer (.pointer false false (bytePtrTy false)) ⟨state.nextId, 0⟩) =
      .ok (codeView.pointer false true) := by
    have hlu : stS3.heap.lookup state.nextId = stS1.heap.lookup state.nextId := by
      rw [hluS3 _ (by omega), hluA3 _ (by omega), hluS2 _ (by omega), hluA2 _ (by omega)]
    exact (Memory.load_eq_of_lookup stS1 stS3 false false (bytePtrTy false) ⟨state.nextId, 0⟩ hlu).trans hlrS1
  have hslot_dests_S3 : Memory.load stS3 (.pointer (.pointer false false (bytePtrTy true)) ⟨state.nextId + 1, 0⟩) =
      .ok (destsView.pointer true true) := by
    have hlu : stS3.heap.lookup (state.nextId + 1) = stS2.heap.lookup (state.nextId + 1) := by
      rw [hluS3 _ (by omega), hluA3 _ (by omega)]
    exact (Memory.load_eq_of_lookup stS2 stS3 false false (bytePtrTy true) ⟨state.nextId + 1, 0⟩ hlu).trans hlrS2
  have hinv1_0 : Loop1Inv state stS3 codeView destsView code 0 := {
    valid := hvS3
    nextId_eq := by omega
    nextAddr_le := by omega
    nextAddr_pos := by omega
    code_reg := region_of_lookup_eq hcode_reg (hpres_S3 _ hcode_lt)
    dests_reg := region_of_lookup_eq hdests_reg (hpres_S3 _ hdests_lt)
    code_rep := represents_of_lookup_eq hcode_rep (hpres_S3 _ hcode_lt)
    zeroed := fun k hk => by omega
    slot_code := hslot_code_S3
    slot_dests := hslot_dests_S3
    slot_i := hlwS3
    cell_i := hcS3
    pres := fun id hid _ => hpres_S3 id hid
  }
  -- Build initial environment before loop 1
  let envInit : Env := fun _ => none
  let env0 : Env := envInit.set 0 (codeView.pointer false true)
  let env1 := env0.set 1 (u64Val code.size)
  let env2 := env1.set 2 (destsView.pointer true true)
  let env4 := env2.set 4 (.pointer (.pointer true false (bytePtrTy false)) ⟨state.nextId, 0⟩)
  let env5 := env4.set 5 (.scalar .unit)
  let env6 := env5.set 6 (.pointer (.pointer false false (bytePtrTy false)) ⟨state.nextId, 0⟩)
  let env7 := env6.set 7 (.pointer (.pointer true false (bytePtrTy true)) ⟨state.nextId + 1, 0⟩)
  let env8 := env7.set 8 (.scalar .unit)
  let env9 := env8.set 9 (.pointer (.pointer false false (bytePtrTy true)) ⟨state.nextId + 1, 0⟩)
  let env10 := env9.set 10 (.pointer (.pointer true false u64Ty) ⟨state.nextId + 2, 0⟩)
  let env11 := env10.set 11 (.scalar .unit)
  -- Execute Loop 1 to completion (all dests bytes zeroed)
  let afterLoop1Code : Control.Code Ty Prim Ref true :=
    .bind 31 (.pointer true false u64Ty) (.alloc u64Ty)
    (.bind 32 (.scalar .unit) (.store (.local 31) (.constant (.scalar (.int false 64 0))))
    (.block 33 (.scalar .unit) (.loop rfl 34 loop2Body) (.ret (.constant (.scalar .unit)))))
  obtain ⟨stL1, envL1, heL1_1, heL1_6, heL1_9, hinvL1, hstepsL1⟩ :=
    loop1_exec state codeView destsView code args afterLoop1Code [] hcode_len hdests_len hlen_lt hdisj
      hcode_lt hdests_lt code.size 0 stS3 env11 (Nat.zero_le _) (by omega)
      (by simp [env11, env10, env9, env8, env7, env6, env5, env4, env2, env1, env_set_ne, env_set_self])
      (by simp [env11, env10, env9, env8, env7, env6, env_set_ne, env_set_self])
      (by simp [env11, env10, env9, env_set_ne, env_set_self])
      (by simp [env11, env10, env_set_ne, env_set_self])
      hinv1_0
  -- Allocate & initialize slot 31 (pc = 0)
  obtain ⟨stA4, ha4, hvA4, hnidA4, hnaA4, _, hluA4, hcA4⟩ :=
    alloc_word8_ok stL1 u64Ty rfl hinvL1.valid hinvL1.nextAddr_pos (by have := hinvL1.nextAddr_le; omega)
  obtain ⟨stS4, hs4, hvS4, hnidS4, hnaS4, hlwS4, _, hluS4, hcS4⟩ :=
    store_word8_root_ok stA4 (state.nextId + 3) u64Ty (u64Val 0) rfl hvA4
      (u64_val_valid (by omega : 0 < 2 ^ 64)) rfl rfl (by decide) rfl
      (by rw [hinvL1.nextId_eq] at hcA4; exact hcA4)
  have hpres_S4_L1 : ∀ id < state.nextId + 3, stS4.heap.lookup id = stL1.heap.lookup id := by
    intro id hid
    rw [hluS4 id (by omega), hluA4 id (by rw [hinvL1.nextId_eq]; omega)]
  have hinv2_0 : Loop2Inv state stS4 codeView destsView code 0 (Vector.replicate code.size false) := {
    valid := hvS4
    nextId_eq := by have := hinvL1.nextId_eq; omega
    nextAddr_le := by have := hinvL1.nextAddr_le; omega
    code_reg := region_of_lookup_eq hinvL1.code_reg (hpres_S4_L1 _ (by omega))
    dests_reg := region_of_lookup_eq hinvL1.dests_reg (hpres_S4_L1 _ (by omega))
    code_rep := represents_of_lookup_eq hinvL1.code_rep (hpres_S4_L1 _ (by omega))
    dests_rep := by
      intro k hk
      have hk_lt : k < code.size := by rw [← hdests_len]; exact hk
      have hlm : Memory.load stS4 (destsView.pointer false false k) = Memory.load stL1 (destsView.pointer false false k) :=
        Memory.load_eq_of_lookup stL1 stS4 false false ByteArray.byte (destsView.at k) (hpres_S4_L1 destsView.address.allocation (by omega))
      rw [hlm]
      simpa [hk_lt] using hinvL1.zeroed k hk_lt
    slot_code := (Memory.load_eq_of_lookup stL1 stS4 false false (bytePtrTy false) ⟨state.nextId, 0⟩ (hpres_S4_L1 state.nextId (by omega))).trans hinvL1.slot_code
    slot_dests := (Memory.load_eq_of_lookup stL1 stS4 false false (bytePtrTy true) ⟨state.nextId + 1, 0⟩ (hpres_S4_L1 (state.nextId + 1) (by omega))).trans hinvL1.slot_dests
    slot_pc := hlwS4
    cell_pc := hcS4
    pres := fun id hid hne => (hpres_S4_L1 id (by omega)).trans (hinvL1.pres id hid hne)
  }
  let env31 := envL1.set 31 (.pointer (.pointer true false u64Ty) ⟨state.nextId + 3, 0⟩)
  let env32 := env31.set 32 (.scalar .unit)
  -- Execute Loop 2 to completion
  obtain ⟨stF, envF, hvF, hnidF, hnaF, hcrF, hdrF, hcrepF, hdrepF, hpresF, hstepsL2⟩ :=
    loop2_exec state codeView destsView code args (.ret (.constant (.scalar .unit))) []
      hcode_len hdests_len hlen_lt hdisj hcode_lt hdests_lt code.size 0 (Vector.replicate code.size false)
      stS4 env32 (Nat.zero_le _) (by omega)
      (by simp [env32, env31, env_set_ne, heL1_1])
      (by simp [env32, env31, env_set_ne, heL1_6])
      (by simp [env32, env31, env_set_ne, heL1_9])
      (by simp [env32, env31, env_set_ne, env_set_self])
      hinv2_0
  -- Stitch full execution trace
  have hsteps_full : Steps semantics args (.suspended ⟨Generated.fn_mark_jump_dests.body, envInit, state, []⟩)
      (.finished (.returned (.scalar .unit) stF)) := by
    dsimp only [Generated.fn_mark_jump_dests]
    apply steps_bind (prim_arg_eval (i := 0) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply steps_bind (prim_arg_eval (i := 1) (args := args) rfl) (u64_val_hasType hlen_lt)
    apply steps_bind (prim_arg_eval (i := 2) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply steps_bind (prim_alloc_eval ha1) (ptr_val_hasType _ _ _ _)
    apply steps_bind (prim_store_eval (ref_local_eval (env_set_self env2 4 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env4, env2, env1, env0, env_set_ne, env_set_self, ByteArray.View.pointer]) (ptr_val_valid _ _ _ _)) hs1) unit_val_hasType
    apply steps_bind (prim_pointerCast_eval (ref_local_eval (by simp [env5, env4, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast6) (ptr_val_hasType _ _ _ _)
    apply steps_bind (prim_alloc_eval (by rw [hstS1_nid] at ha2; exact ha2)) (ptr_val_hasType _ _ _ _)
    apply steps_bind (prim_store_eval (ref_local_eval (env_set_self env6 7 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env7, env6, env5, env4, env2, env_set_ne, env_set_self, ByteArray.View.pointer]) (ptr_val_valid _ _ _ _)) hs2) unit_val_hasType
    apply steps_bind (prim_pointerCast_eval (ref_local_eval (by simp [env8, env7, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast9) (ptr_val_hasType _ _ _ _)
    apply steps_bind (prim_alloc_eval (by rw [hstS2_nid] at ha3; exact ha3)) (ptr_val_hasType _ _ _ _)
    apply steps_bind (prim_store_eval (ref_local_eval (env_set_self env9 10 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hs3) unit_val_hasType
    apply steps_block
    apply steps_loop
    apply steps_trans hstepsL1
    apply steps_bind (prim_alloc_eval (by rw [hinvL1.nextId_eq] at ha4; exact ha4)) (ptr_val_hasType _ _ _ _)
    apply steps_bind (prim_store_eval (ref_local_eval (env_set_self envL1 31 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hs4) unit_val_hasType
    apply steps_block
    apply steps_loop
    apply steps_trans hstepsL2
    exact steps_ret_ok (ref_const_eval unit_val_valid)
  obtain ⟨fuel, hrun⟩ := runFuel_of_steps Generated.fn_mark_jump_dests args state stF (.scalar .unit)
    hacc unit_val_hasType hsteps_full
  let after := Memory.cleanup state.nextId stF
  have hafter_val : after.valid = true := Memory.cleanup_preserves_valid state.nextId stF hvF
  have hafter_code : ByteArray.Represents after codeView (fun k => (EthLib.Base.byteAt code k).toBitVec) :=
    represents_of_lookup_eq hcrepF (cleanup_state_lookup_lt stF state.nextId _ hcode_lt)
  have hafter_dests : ByteArray.Represents after destsView
      (fun k => if EthLib.Execution.Evm.isValidJumpDest (EthLib.Execution.Evm.validJumpDestinations code) k
                then 1 else 0) := by
    intro k hk
    have hk_lt : k < code.size := by rw [← hdests_len]; exact hk
    have hlm : Memory.load after (destsView.pointer false false k) = Memory.load stF (destsView.pointer false false k) :=
      Memory.load_eq_of_lookup stF after false false ByteArray.byte (destsView.at k)
        (cleanup_state_lookup_lt stF state.nextId destsView.address.allocation hdests_lt)
    rw [hlm]
    have hd := hdrepF k hk
    have his : EthLib.Execution.Evm.isValidJumpDest (EthLib.Execution.Evm.validJumpDestinations code) k =
        (EthLib.Execution.Evm.markJumpDestsFrom code (code.size - 0) 0 (Vector.replicate code.size false))[k]'hk_lt := by
      simp [EthLib.Execution.Evm.isValidJumpDest, EthLib.Execution.Evm.validJumpDestinations,
        Array.getD, hk_lt]
    simpa only [hk_lt, ↓reduceDIte, his] using hd
  have hafter_na : after.nextAddress ≤ state.nextAddress + 64 := hnaF
  have hafter_dests_reg : ByteArray.Region after destsView true :=
    region_of_lookup_eq hdrF (cleanup_state_lookup_lt stF state.nextId _ hdests_lt)
  have hafter_pres : ∀ id < state.nextId, id ≠ destsView.address.allocation → after.heap.lookup id = state.heap.lookup id :=
    fun id hid hne => (cleanup_state_lookup_lt stF state.nextId id hid).trans (hpresF id hid hne)
  exact ⟨fuel, after, hrun, hafter_val, hafter_na, hafter_dests_reg, hafter_code, hafter_dests, hafter_pres⟩

end GuillotineEthLib.JumpDestLoop
