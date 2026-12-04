/-
  GuillotineEthLib.WordOpsClz

  Direct Zean-lifted Zig AIR equivalence proofs against `ethereum/EthLib` for the
  remaining 2 kernels in `EvmWordOps` (bringing `EvmWordOps` to 26/26 — 100%):
    - `fn_evm_clz`          <-> `EthLib.Execution.Evm.countLeadingZeros` (EIP-7939)
    - `fn_evm_exp_byte_len` <-> `EthLib.Execution.Evm.exponentBytes`
-/
import GuillotineZean.EvmWordOps.Generated
import GuillotineZean.MemoryHelpers
import GuillotineEthLib.WordOps
import Compiler.ZigAir.MemoryAllocationLaws
import Compiler.ZigAir.MemoryAirLaws
import EthLib.Execution.Evm.Instructions.Bitwise
import EthLib.Execution.Evm.Instructions.StackOnly

namespace GuillotineEthLib.WordOpsClz

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryAir
open GuillotineZean.EvmWordOps
open GuillotineZean.MemoryHelpers
open EthLib.Base (U256)

/-! ## Pure arithmetic correctness of the 8-step binary-search CLZ -/

def clzStep (shift k : Nat) (v n : U256) : U256 × U256 :=
  if v >>> shift = 0 then (v <<< k, BitVec.ofNat 256 (n.toNat + k)) else (v, n)

def clzLastStep (v n : U256) : U256 :=
  if v >>> 255 = 0 then BitVec.ofNat 256 (n.toNat + 1) else n

def clzAlgo (x : U256) : U256 :=
  if x = 0 then BitVec.ofNat 256 256
  else
    let (v1, n1) := clzStep 128 128 x 0
    let (v2, n2) := clzStep 192 64 v1 n1
    let (v3, n3) := clzStep 224 32 v2 n2
    let (v4, n4) := clzStep 240 16 v3 n3
    let (v5, n5) := clzStep 248 8 v4 n4
    let (v6, n6) := clzStep 252 4 v5 n5
    let (v7, n7) := clzStep 254 2 v6 n6
    clzLastStep v7 n7

private theorem nat_log2_bounds {m : Nat} (hm : 0 < m) :
    2 ^ m.log2 ≤ m ∧ m < 2 ^ (m.log2 + 1) := by
  have hne : m ≠ 0 := by omega
  exact ⟨Nat.log2_self_le hne, (Nat.log2_lt hne).mp (Nat.lt_succ_self _)⟩

private theorem clzStep_invariant {x v n : U256} {k c : Nat}
    (hk : 0 < k) (hk256 : 2 * k ≤ 256) (hc : c < 256)
    (hx_lo : 2 ^ (255 - c) ≤ x.toNat) (hx_hi : x.toNat < 2 ^ (256 - c))
    (hlo : n.toNat ≤ c) (hhi : c < n.toNat + 2 * k)
    (hv : v.toNat = x.toNat * 2 ^ n.toNat) :
    let (v', n') := clzStep (256 - k) k v n
    n'.toNat ≤ c ∧ c < n'.toNat + k ∧ v'.toNat = x.toNat * 2 ^ n'.toNat := by
  dsimp only [clzStep]
  have hv_lo : 2 ^ (255 - c + n.toNat) ≤ v.toNat := by
    rw [hv, Nat.pow_add]
    exact Nat.mul_le_mul_right _ hx_lo
  have hv_hi : v.toNat < 2 ^ (256 - c + n.toNat) := by
    rw [hv, Nat.pow_add]
    exact Nat.mul_lt_mul_of_pos_right hx_hi (Nat.pow_pos (by omega))
  have hshr_iff : v >>> (256 - k) = 0 ↔ n.toNat + k ≤ c := by
    constructor
    · intro hz
      have hdiv0 : v.toNat / 2 ^ (256 - k) = 0 := by
        have := congrArg BitVec.toNat hz
        simpa [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow] using this
      have hlt_pow : v.toNat < 2 ^ (256 - k) := by
        by_cases h : v.toNat < 2 ^ (256 - k)
        · exact h
        · have hge1 : 1 ≤ v.toNat / 2 ^ (256 - k) := Nat.div_pos (by omega) (Nat.pow_pos (by omega))
          omega
      by_cases hle : n.toNat + k ≤ c
      · exact hle
      · have hexp : 256 - k ≤ 255 - c + n.toNat := by omega
        have hpow_le : 2 ^ (256 - k) ≤ 2 ^ (255 - c + n.toNat) :=
          Nat.pow_le_pow_right (by omega) hexp
        omega
    · intro hle
      have hexp : 256 - c + n.toNat ≤ 256 - k := by omega
      have hpow_le : 2 ^ (256 - c + n.toNat) ≤ 2 ^ (256 - k) :=
        Nat.pow_le_pow_right (by omega) hexp
      have hlt_pow : v.toNat < 2 ^ (256 - k) := Nat.lt_of_lt_of_le hv_hi hpow_le
      apply BitVec.eq_of_toNat_eq
      simp [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow, Nat.div_eq_of_lt hlt_pow]
  by_cases hcond : v >>> (256 - k) = 0
  · simp only [hcond, ↓reduceIte]
    have hle : n.toNat + k ≤ c := hshr_iff.mp hcond
    have hn' : (BitVec.ofNat 256 (n.toNat + k)).toNat = n.toNat + k := by
      simp [BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show n.toNat + k < 2 ^ 256 by omega)]
    rw [hn']
    refine ⟨hle, by omega, ?_⟩
    rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq, hv, Nat.mul_assoc, ← Nat.pow_add]
    have hprod_lt : x.toNat * 2 ^ (n.toNat + k) < 2 ^ 256 := by
      have h1 : x.toNat * 2 ^ (n.toNat + k) < 2 ^ (256 - c) * 2 ^ (n.toNat + k) :=
        Nat.mul_lt_mul_of_pos_right hx_hi (Nat.pow_pos (by omega))
      rw [← Nat.pow_add] at h1
      have h2 : 2 ^ (256 - c + (n.toNat + k)) ≤ 2 ^ 256 :=
        Nat.pow_le_pow_right (by omega) (by omega)
      exact Nat.lt_of_lt_of_le h1 h2
    exact Nat.mod_eq_of_lt hprod_lt
  · simp only [hcond, ↓reduceIte]
    have hgt : ¬(n.toNat + k ≤ c) := fun h => hcond (hshr_iff.mpr h)
    exact ⟨hlo, by omega, hv⟩

private theorem clzLastStep_invariant {x v n : U256} {c : Nat}
    (hc : c < 256)
    (hx_lo : 2 ^ (255 - c) ≤ x.toNat) (hx_hi : x.toNat < 2 ^ (256 - c))
    (hlo : n.toNat ≤ c) (hhi : c < n.toNat + 2)
    (hv : v.toNat = x.toNat * 2 ^ n.toNat) :
    (clzLastStep v n).toNat = c := by
  have h := clzStep_invariant (x := x) (v := v) (n := n) (k := 1) (c := c)
    (by omega) (by omega) hc hx_lo hx_hi hlo hhi hv
  dsimp only [clzStep] at h
  dsimp only [clzLastStep]
  by_cases hcond : v >>> 255 = 0
  · simp only [hcond, ↓reduceIte] at h ⊢; omega
  · simp only [hcond, ↓reduceIte] at h ⊢; omega

theorem clzAlgo_eq_ethlib (x : U256) :
    clzAlgo x = EthLib.Execution.Evm.countLeadingZeros x := by
  unfold clzAlgo EthLib.Execution.Evm.countLeadingZeros EthLib.Execution.Evm.bitLength
  by_cases hx : x = 0
  · subst hx; simp
  · have hx_pos : 0 < x.toNat := by
      cases Nat.eq_zero_or_pos x.toNat with
      | inl h0 => exact absurd (BitVec.eq_of_toNat_eq h0) hx
      | inr hp => exact hp
    have hx_ne : x.toNat ≠ 0 := by omega
    simp only [hx, hx_ne, ↓reduceIte]
    have hlog_lt : x.toNat.log2 < 256 := (Nat.log2_lt hx_ne).mpr x.isLt
    have ⟨hx_lo0, hx_hi0⟩ := nat_log2_bounds hx_pos
    let c : Nat := 255 - x.toNat.log2
    have hc : c < 256 := by omega
    have hx_lo : 2 ^ (255 - c) ≤ x.toNat := by
      have : 255 - c = x.toNat.log2 := by omega
      rw [this]; exact hx_lo0
    have hx_hi : x.toNat < 2 ^ (256 - c) := by
      have : 256 - c = x.toNat.log2 + 1 := by omega
      rw [this]; exact hx_hi0
    let p1 := clzStep 128 128 x 0
    have h1 : p1.2.toNat ≤ c ∧ c < p1.2.toNat + 128 ∧ p1.1.toNat = x.toNat * 2 ^ p1.2.toNat :=
      clzStep_invariant (x := x) (v := x) (n := 0) (k := 128) (c := c)
        (by omega) (by omega) hc hx_lo hx_hi (by simp) (by simp; omega) (by simp)
    let p2 := clzStep 192 64 p1.1 p1.2
    have h2 : p2.2.toNat ≤ c ∧ c < p2.2.toNat + 64 ∧ p2.1.toNat = x.toNat * 2 ^ p2.2.toNat :=
      clzStep_invariant (k := 64) (c := c)
        (by omega) (by omega) hc hx_lo hx_hi h1.1 h1.2.1 h1.2.2
    let p3 := clzStep 224 32 p2.1 p2.2
    have h3 : p3.2.toNat ≤ c ∧ c < p3.2.toNat + 32 ∧ p3.1.toNat = x.toNat * 2 ^ p3.2.toNat :=
      clzStep_invariant (k := 32) (c := c)
        (by omega) (by omega) hc hx_lo hx_hi h2.1 h2.2.1 h2.2.2
    let p4 := clzStep 240 16 p3.1 p3.2
    have h4 : p4.2.toNat ≤ c ∧ c < p4.2.toNat + 16 ∧ p4.1.toNat = x.toNat * 2 ^ p4.2.toNat :=
      clzStep_invariant (k := 16) (c := c)
        (by omega) (by omega) hc hx_lo hx_hi h3.1 h3.2.1 h3.2.2
    let p5 := clzStep 248 8 p4.1 p4.2
    have h5 : p5.2.toNat ≤ c ∧ c < p5.2.toNat + 8 ∧ p5.1.toNat = x.toNat * 2 ^ p5.2.toNat :=
      clzStep_invariant (k := 8) (c := c)
        (by omega) (by omega) hc hx_lo hx_hi h4.1 h4.2.1 h4.2.2
    let p6 := clzStep 252 4 p5.1 p5.2
    have h6 : p6.2.toNat ≤ c ∧ c < p6.2.toNat + 4 ∧ p6.1.toNat = x.toNat * 2 ^ p6.2.toNat :=
      clzStep_invariant (k := 4) (c := c)
        (by omega) (by omega) hc hx_lo hx_hi h5.1 h5.2.1 h5.2.2
    let p7 := clzStep 254 2 p6.1 p6.2
    have h7 : p7.2.toNat ≤ c ∧ c < p7.2.toNat + 2 ∧ p7.1.toNat = x.toNat * 2 ^ p7.2.toNat :=
      clzStep_invariant (k := 2) (c := c)
        (by omega) (by omega) hc hx_lo hx_hi h6.1 h6.2.1 h6.2.2
    have h8 : (clzLastStep p7.1 p7.2).toNat = c :=
      clzLastStep_invariant hc hx_lo hx_hi h7.1 h7.2.1 h7.2.2
    apply BitVec.eq_of_toNat_eq
    change (clzLastStep p7.1 p7.2).toNat = _
    rw [h8, BitVec.toNat_ofNat]
    have heq : 256 - (x.toNat.log2 + 1) = c := by omega
    rw [heq, Nat.mod_eq_of_lt (by omega)]

theorem clz_le_256 (x : U256) :
    (EthLib.Execution.Evm.countLeadingZeros x).toNat ≤ 256 := by
  unfold EthLib.Execution.Evm.countLeadingZeros EthLib.Execution.Evm.bitLength
  by_cases hx : x.toNat = 0
  · simp [hx]
  · simp only [hx, ↓reduceIte, BitVec.toNat_ofNat]
    have hlt : 256 - (x.toNat.log2 + 1) < 2 ^ 256 := by omega
    rw [Nat.mod_eq_of_lt hlt]; omega

theorem clz_to_expBytes (x : U256) :
    (263 - (EthLib.Execution.Evm.countLeadingZeros x).toNat) / 8 =
      EthLib.Execution.Evm.exponentBytes x := by
  unfold EthLib.Execution.Evm.countLeadingZeros EthLib.Execution.Evm.exponentBytes
    EthLib.Execution.Evm.bitLength
  by_cases hx : x.toNat = 0
  · simp [hx]
  · have hlog_lt : x.toNat.log2 < 256 := (Nat.log2_lt hx).mpr x.isLt
    simp only [hx, ↓reduceIte, BitVec.toNat_ofNat]
    have hlt : 256 - (x.toNat.log2 + 1) < 2 ^ 256 := by omega
    rw [Nat.mod_eq_of_lt hlt]
    omega

/-! ## Local stack-slot allocation & mutation helpers for Zean MemoryAir -/

theorem u256Ty_layout : u256Ty.layout = some ⟨32, 16⟩ := rfl

theorem heap_lookup_replace_other (heap : Heap) (id other : Nat) (cell : Allocation)
    (hne : id ≠ other) :
    (heap.replace id cell).lookup other = heap.lookup other := by
  induction heap with
  | nil => rfl
  | cons entry tail ih =>
    rcases entry with ⟨key, old⟩
    by_cases hkid : key = id
    · subst hkid
      simp only [Heap.replace_cons, ↓reduceIte, Heap.lookup_cons, ite_eq_right hne]
      exact ih
    · simp only [Heap.replace_cons, ite_eq_right hkid, Heap.lookup_cons]
      by_cases hko : key = other
      · subst hko; simp
      · simp only [ite_eq_right hko]; exact ih

theorem cleanup_lookup_lt (heap : Heap) (mark id : Nat) (hlt : id < mark) :
    Heap.lookup (heap.filter (fun (k, a) => !a.stack || k < mark)) id = Heap.lookup heap id := by
  induction heap with
  | nil => rfl
  | cons entry tail ih =>
    rcases entry with ⟨key, cell⟩
    by_cases hk : key = id
    · subst hk
      have hcond : (!cell.stack || decide (key < mark)) = true := by simp [hlt]
      simp [List.filter, hcond, Heap.lookup_cons]
    · cases hkeep : (!cell.stack || decide (key < mark))
      · unfold List.filter
        simp only [hkeep, Bool.false_eq_true, ↓reduceIte, Heap.lookup_cons, ite_eq_right hk]
        exact ih
      · unfold List.filter
        simp only [hkeep, ↓reduceIte, Heap.lookup_cons, ite_eq_right hk]
        exact ih

theorem cleanup_state_lookup_lt (st : State) (mark id : Nat) (hlt : id < mark) :
    (Memory.cleanup mark st).heap.lookup id = st.heap.lookup id :=
  cleanup_lookup_lt st.heap mark id hlt

theorem alloc_u256_ok (st : State) (hvalid : st.valid = true)
    (hpos : 0 < st.nextAddress) (hroom : st.nextAddress + 48 < Memory.addressLimit) :
    ∃ st', Memory.allocate st u256Ty =
      .ok (.pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩, st') ∧
      st'.valid = true ∧
      st'.nextId = st.nextId + 1 ∧
      st'.nextAddress ≤ st.nextAddress + 48 ∧
      0 < st'.nextAddress ∧
      (∃ cell, st'.heap.lookup st.nextId = some cell ∧
        cell.type = u256Ty ∧ cell.writable = true ∧ cell.stack = true) ∧
      (∀ id, id ≠ st.nextId → st'.heap.lookup id = st.heap.lookup id) := by
  let base := st.nextAddress + (16 - st.nextAddress % 16) % 16
  have hbase_le : base ≤ st.nextAddress + 16 := by dsimp [base]; omega
  have hbase_pos : 0 < base := by dsimp [base]; omega
  have hlimit : ¬(base = 0 ∨ base + 32 ≥ Memory.addressLimit) := by omega
  let cell : Allocation := ⟨base, u256Ty, [], true, true⟩
  let st' : State := ⟨(st.nextId, cell) :: st.heap, st.nextId + 1, base + 32⟩
  have halloc : Memory.allocate st u256Ty =
      .ok (.pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩, st') := by
    simp only [Memory.allocate, hvalid, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
      u256Ty_layout]
    change (if base = 0 ∨ base + 32 ≥ Memory.addressLimit then
      (Except.error Fault.outOfMemory : Except Fault (Value × State))
      else .ok (.pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩, st')) = _
    rw [ite_eq_right hlimit]
  refine ⟨st', halloc, Memory.allocate_preserves_valid st u256Ty _ st' halloc,
    rfl, by dsimp [st']; omega, by dsimp [st']; omega,
    ⟨cell, by simp [st', Heap.lookup_cons], rfl, rfl, rfl⟩, ?_⟩
  intro id hne
  simp [st', Heap.lookup_cons, Ne.symm hne]

theorem store_u256_root_ok (st : State) (id : Nat) (cell : Allocation) (w : U256)
    (hvalid : st.valid = true)
    (hlook : st.heap.lookup id = some cell)
    (htype : cell.type = u256Ty) (hwr : cell.writable = true) :
    ∃ st' cell',
      Memory.store st (.pointer (.pointer true false u256Ty) ⟨id, 0⟩) (u256Val w) = .ok st' ∧
      st'.valid = true ∧
      st'.nextId = st.nextId ∧
      st'.nextAddress = st.nextAddress ∧
      st'.heap.lookup id = some cell' ∧
      cell'.type = u256Ty ∧ cell'.writable = true ∧ cell'.stack = cell.stack ∧
      Memory.load st' (.pointer (.pointer true false u256Ty) ⟨id, 0⟩) = .ok (u256Val w) ∧
      (∀ id2, id2 ≠ id → st'.heap.lookup id2 = st.heap.lookup id2) := by
  have hacc : Memory.access st ⟨id, 0⟩ ⟨32, 16⟩ true = .ok cell :=
    Memory.root_access st id cell ⟨32, 16⟩ true hvalid hlook (by rw [htype]; rfl) (by decide)
      (fun _ => hwr)
  have hwrite : cell.cells.write cell.type 0 (u256Val w) =
      .ok (cell.cells.set 0 (.scalar (.int false 256 w.toNat))) := by
    rw [htype]
    have hv := u256_val_valid w
    simp [Cells.write, Value.leaves, Value.type, Scalar.Value.type, Memory.acceptsView,
      Memory.leafFits, Memory.leafType, hv]
  let cell' : Allocation := { cell with cells := cell.cells.set 0 (.scalar (.int false 256 w.toNat)) }
  let st' : State := { st with heap := st.heap.replace id cell' }
  have hstore : Memory.store st (.pointer (.pointer true false u256Ty) ⟨id, 0⟩) (u256Val w) = .ok st' :=
    Memory.store_of_access st u256Ty ⟨id, 0⟩ ⟨32, 16⟩ cell _ (u256Val w)
      (u256_val_hasType w) u256Ty_layout hacc hwrite
  refine ⟨st', cell', hstore,
    Memory.store_preserves_valid st _ _ st' hvalid hstore, rfl, rfl,
    Memory.Heap.lookup_replace st.heap id cell cell' hlook,
    htype, hwr, rfl,
    Memory.load_after_store st _ _ st' hstore, ?_⟩
  intro id2 hne
  exact heap_lookup_replace_other st.heap id id2 cell' (Ne.symm hne)

/-- State invariant for the two local `u256` stack slots (`v` and `n`). -/
private structure ClzSlotState (st : State) (idV idN : Nat) (v n : U256) : Prop where
  hvalid : st.valid = true
  hne : idV ≠ idN
  hcellV : ∃ cV, st.heap.lookup idV = some cV ∧ cV.type = u256Ty ∧ cV.writable = true ∧ cV.stack = true
  hcellN : ∃ cN, st.heap.lookup idN = some cN ∧ cN.type = u256Ty ∧ cN.writable = true ∧ cN.stack = true
  hlV : Memory.load st (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) = .ok (u256Val v)
  hlN : Memory.load st (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) = .ok (u256Val n)

private theorem scalar_shiftRight_const8_eval {id : Nat} {shift : Nat} {v : U256}
    {args : List Scalar.Value} {env : Scalar.Env}
    (hshift : shift < 256)
    (hv : env id = some (.int false 256 v.toNat)) :
    (Scalar.Prim.shiftRight (Scalar.Ref.local id) (.constant (.int false 8 shift))).eval args env =
      .ok (.int false 256 (v >>> shift).toNat) :=
  scalar_shiftRight256_eval shift
    (scalar_ref_local_eval hv (u256_scalar_valid v))
    (scalar_ref_const_eval (scalar_valid_of_nat (w := 8) (show shift < 2 ^ 8 by omega)))
    hshift

private theorem scalar_shiftLeft_const8_eval {id : Nat} {k : Nat} {v : U256}
    {args : List Scalar.Value} {env : Scalar.Env}
    (hk : k < 256)
    (hv : env id = some (.int false 256 v.toNat)) :
    (Scalar.Prim.shiftLeft (Scalar.Ref.local id) (.constant (.int false 8 k))).eval args env =
      .ok (.int false 256 (v <<< k).toNat) :=
  WordOps.scalar_shl256_eval hk
    (scalar_ref_local_eval hv (u256_scalar_valid v))
    (scalar_ref_const_eval (scalar_valid_of_nat (w := 8) (show k < 2 ^ 8 by omega)))

private def clzStepCode (bId i1 i2 i3 i4 i5 i6 i7 i8 i9 : Nat) (shift k : Nat)
    (cont : Control.Code Ty Prim Ref false) : Control.Code Ty Prim Ref false :=
  .block bId (.scalar .unit)
  (.bind i1 u256Ty (.load (Ref.local 9))
  (.bind i2 u256Ty (.scalar (.shiftRight (Scalar.Ref.local i1) (.constant (.int false 8 shift))))
  (.bind i3 (.scalar .bool) (.scalar (.comparison .eq (Scalar.Ref.local i2) (.constant (.int false 256 0))))
  (.branch (Ref.local i3)
    (.bind i4 u256Ty (.load (Ref.local 12))
    (.bind i5 u256Ty (.scalar (.arithmetic .add .unchecked (Scalar.Ref.local i4) (.constant (.int false 256 k))))
    (.bind i6 (.scalar .unit) (.store (Ref.local 12) (Ref.local i5))
    (.bind i7 u256Ty (.load (Ref.local 9))
    (.bind i8 u256Ty (.scalar (.shiftLeft (Scalar.Ref.local i7) (.constant (.int false 8 k))))
    (.bind i9 (.scalar .unit) (.store (Ref.local 9) (Ref.local i8))
    (.jump bId (.constant (.scalar .unit)))))))))
    (.jump bId (.constant (.scalar .unit)))))))
  cont

private theorem eval_clzStepCode {args : List Value} {env : Env} {st : State}
    {idV idN : Nat} {v n : U256}
    {bId i1 i2 i3 i4 i5 i6 i7 i8 i9 shift k : Nat}
    {cont : Control.Code Ty Prim Ref false}
    (hshift : shift < 256) (hk : k < 256) (hn_add : n.toNat + k < 2 ^ 256)
    (hbId_gt : 12 < bId)
    (hi1_gt : 12 < i1) (hi2_gt : 12 < i2) (hi3_gt : 12 < i3)
    (hi4_gt : 12 < i4) (hi5_gt : 12 < i5) (hi6_gt : 12 < i6)
    (hi7_gt : 12 < i7) (hi8_gt : 12 < i8) (hi9_gt : 12 < i9)
    (hpV : env 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩))
    (hpN : env 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩))
    (hs : ClzSlotState st idV idN v n) :
    let (v', n') := clzStep shift k v n
    ∃ st' env',
      ClzSlotState st' idV idN v' n' ∧
      (∀ id, id ≠ idV → id ≠ idN → st'.heap.lookup id = st.heap.lookup id) ∧
      (∀ q, q ≤ 12 → env' q = env q) ∧
      (clzStepCode bId i1 i2 i3 i4 i5 i6 i7 i8 i9 shift k cont).eval semantics args env st =
        cont.eval semantics args env' st' := by
  have hpV_valid : (Value.pointer (.pointer true false u256Ty) ⟨idV, 0⟩).valid = true := rfl
  have hpN_valid : (Value.pointer (.pointer true false u256Ty) ⟨idN, 0⟩).valid = true := rfl
  have h1 : (Prim.load (Ref.local 9)).eval args env st = (.ok (u256Val v), st) :=
    prim_load_eval (ref_local_eval hpV hpV_valid) hs.hlV
  let env1 := Control.Env.set env i1 (u256Val v)
  have h2 : (Prim.scalar (.shiftRight (Scalar.Ref.local i1) (.constant (.int false 8 shift)))).eval args env1 st =
      (.ok (u256Val (v >>> shift)), st) :=
    prim_scalar_eval (scalar_shiftRight_const8_eval hshift (scalarEnv_of_env (env_set_self env i1 _)))
  let env2 := Control.Env.set env1 i2 (u256Val (v >>> shift))
  have h3 : (Prim.scalar (.comparison .eq (Scalar.Ref.local i2) (.constant (.int false 256 0)))).eval args env2 st =
      (.ok (.scalar (.bool (decide (((v >>> shift).toNat : Int) = 0)))), st) := by
    apply prim_scalar_eval
    have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 i2 _)) (u256_scalar_valid (v >>> shift))
    have hr := scalar_ref_const_eval (env := scalarEnv env2) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
    exact scalar_cmp_eval (op := .eq) hl hr rfl
  let env3 := Control.Env.set env2 i3 (.scalar (.bool (decide (((v >>> shift).toNat : Int) = 0))))
  have heq0 : (v >>> shift = 0) ↔ ((v >>> shift).toNat : Int) = 0 :=
    ⟨fun h => by rw [h]; rfl, fun h => BitVec.eq_of_toNat_eq (by have : (v >>> shift).toNat = 0 := Int.ofNat.inj h; simpa using this)⟩
  dsimp only [clzStep]
  by_cases hcond : v >>> shift = 0
  · simp only [hcond, ↓reduceIte]
    have hcond_nat : decide (((v >>> shift).toNat : Int) = 0) = true := by
      rw [heq0.mp hcond]; decide
    have hpN3 : env3 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by
      dsimp only [env3, env2, env1]
      rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
        env_set_ne _ _ _ _ (by omega), hpN]
    have hpV3 : env3 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by
      dsimp only [env3, env2, env1]
      rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
        env_set_ne _ _ _ _ (by omega), hpV]
    rcases hs.hcellN with ⟨cN, hl_cN, ht_cN, hw_cN, hst_cN⟩
    let n' : U256 := BitVec.ofNat 256 (n.toNat + k)
    have hn'_nat : n'.toNat = n.toNat + k := by simp [n', BitVec.toNat_ofNat, Nat.mod_eq_of_lt hn_add]
    obtain ⟨st1, cN1, hstoreN, hval1, hid1, hadr1, hl_cN1, ht_cN1, hw_cN1, hst_cN1, hloadN1, hother1⟩ :=
      store_u256_root_ok st idN cN n' hs.hvalid hl_cN ht_cN hw_cN
    rcases hs.hcellV with ⟨cV, hl_cV, ht_cV, hw_cV, hst_cV⟩
    have hl_cV1 : st1.heap.lookup idV = some cV := by rw [hother1 idV hs.hne, hl_cV]
    have hloadV1 : Memory.load st1 (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) = .ok (u256Val v) := by
      rw [Memory.load_eq_of_lookup st st1 true false u256Ty ⟨idV, 0⟩ (hother1 idV hs.hne)]
      exact hs.hlV
    let v' : U256 := v <<< k
    obtain ⟨st2, cV2, hstoreV, hval2, hid2, hadr2, hl_cV2, ht_cV2, hw_cV2, hst_cV2, hloadV2, hother2⟩ :=
      store_u256_root_ok st1 idV cV v' hval1 hl_cV1 ht_cV hw_cV
    have hl_cN2 : st2.heap.lookup idN = some cN1 := by rw [hother2 idN (Ne.symm hs.hne), hl_cN1]
    have hloadN2 : Memory.load st2 (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) = .ok (u256Val n') := by
      rw [Memory.load_eq_of_lookup st1 st2 true false u256Ty ⟨idN, 0⟩ (hother2 idN (Ne.symm hs.hne))]
      exact hloadN1
    have h4 : (Prim.load (Ref.local 12)).eval args env3 st = (.ok (u256Val n), st) :=
      prim_load_eval (ref_local_eval hpN3 hpN_valid) hs.hlN
    let env4 := Control.Env.set env3 i4 (u256Val n)
    have h5 : (Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local i4) (.constant (.int false 256 k)))).eval args env4 st =
        (.ok (u256Val n'), st) := by
      apply prim_scalar_eval
      have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env3 i4 _)) (u256_scalar_valid n)
      have hr := scalar_ref_const_eval (env := scalarEnv env4) (scalar_valid_of_nat (w := 256) (show k < 2 ^ 256 by omega))
      have hi : Scalar.integer false 256 (Scalar.Arithmetic.add.eval (n.toNat : Int) (k : Int)) .unchecked =
          .ok (.int false 256 n'.toNat) := by
        have hsum : (n.toNat : Int) + (k : Int) = (n'.toNat : Int) := by omega
        simpa [Scalar.Arithmetic.eval, hsum] using integer_unchecked_of_valid (u256_scalar_valid n')
      exact scalar_arith_eval hl hr hi
    let env5 := Control.Env.set env4 i5 (u256Val n')
    have hpN5 : env5 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by
      dsimp only [env5, env4]
      rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega), hpN3]
    have h6 : (Prim.store (Ref.local 12) (Ref.local i5)).eval args env5 st = (.ok (.scalar .unit), st1) :=
      prim_store_eval (ref_local_eval hpN5 hpN_valid) (ref_local_eval (env_set_self env4 i5 _) (u256_val_valid n')) hstoreN
    let env6 := Control.Env.set env5 i6 (.scalar .unit)
    have hpV6 : env6 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by
      dsimp only [env6, env5, env4]
      rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
        env_set_ne _ _ _ _ (by omega), hpV3]
    have h7 : (Prim.load (Ref.local 9)).eval args env6 st1 = (.ok (u256Val v), st1) :=
      prim_load_eval (ref_local_eval hpV6 hpV_valid) hloadV1
    let env7 := Control.Env.set env6 i7 (u256Val v)
    have h8 : (Prim.scalar (.shiftLeft (Scalar.Ref.local i7) (.constant (.int false 8 k)))).eval args env7 st1 =
        (.ok (u256Val v'), st1) :=
      prim_scalar_eval (scalar_shiftLeft_const8_eval hk (scalarEnv_of_env (env_set_self env6 i7 _)))
    let env8 := Control.Env.set env7 i8 (u256Val v')
    have hpV8 : env8 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by
      dsimp only [env8, env7]
      rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega), hpV6]
    have h9 : (Prim.store (Ref.local 9) (Ref.local i8)).eval args env8 st1 = (.ok (.scalar .unit), st2) :=
      prim_store_eval (ref_local_eval hpV8 hpV_valid) (ref_local_eval (env_set_self env7 i8 _) (u256_val_valid v')) hstoreV
    let env9 := Control.Env.set env8 i9 (.scalar .unit)
    let envOut := Control.Env.set env9 bId (.scalar .unit)
    refine ⟨st2, envOut, ⟨hval2, hs.hne,
      ⟨cV2, hl_cV2, ht_cV2, hw_cV2, by rw [hst_cV2, hst_cV]⟩,
      ⟨cN1, hl_cN2, ht_cN1, hw_cN1, by rw [hst_cN1, hst_cN]⟩,
      hloadV2, hloadN2⟩,
      fun id hneV hneN => by rw [hother2 id hneV, hother1 id hneN],
      fun q hq => by
        dsimp only [envOut, env9, env8, env7, env6, env5, env4, env3, env2, env1]
        rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
          env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
          env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
          env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
          env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega)],
      ?_⟩
    have hbody : (Control.Code.bind i1 u256Ty (.load (Ref.local 9))
        (.bind i2 u256Ty (.scalar (.shiftRight (Scalar.Ref.local i1) (.constant (.int false 8 shift))))
        (.bind i3 (.scalar .bool) (.scalar (.comparison .eq (Scalar.Ref.local i2) (.constant (.int false 256 0))))
        (.branch (Ref.local i3)
          (.bind i4 u256Ty (.load (Ref.local 12))
          (.bind i5 u256Ty (.scalar (.arithmetic .add .unchecked (Scalar.Ref.local i4) (.constant (.int false 256 k))))
          (.bind i6 (.scalar .unit) (.store (Ref.local 12) (Ref.local i5))
          (.bind i7 u256Ty (.load (Ref.local 9))
          (.bind i8 u256Ty (.scalar (.shiftLeft (Scalar.Ref.local i7) (.constant (.int false 8 k))))
          (.bind i9 (.scalar .unit) (.store (Ref.local 9) (Ref.local i8))
          (.jump bId (.constant (.scalar .unit)))))))))
          (.jump bId (.constant (.scalar .unit))))))).eval semantics args env st =
        .jumped bId (.scalar .unit) env9 st2 := by
      rw [eval_bind_ok h1 (u256_val_hasType v)]
      rw [eval_bind_ok h2 (u256_val_hasType (v >>> shift))]
      rw [eval_bind_ok h3 (bool_val_hasType _)]
      have hbr : (Ref.local i3).eval env3 = .ok (.scalar (.bool true)) := by
        rw [ref_local_eval (env := env3) (env_set_self env2 i3 _) (bool_val_valid _), hcond_nat]
      rw [eval_branch_true hbr]
      rw [eval_bind_ok h4 (u256_val_hasType n)]
      rw [eval_bind_ok h5 (u256_val_hasType n')]
      rw [eval_bind_ok h6 unit_val_hasType]
      rw [eval_bind_ok h7 (u256_val_hasType v)]
      rw [eval_bind_ok h8 (u256_val_hasType v')]
      rw [eval_bind_ok h9 unit_val_hasType]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    exact eval_block_jump_hit hbody unit_val_hasType
  · simp only [hcond, ↓reduceIte]
    have hcond_nat : decide (((v >>> shift).toNat : Int) = 0) = false :=
      decide_eq_false (fun h => hcond (heq0.mpr h))
    let envOut := Control.Env.set env3 bId (.scalar .unit)
    refine ⟨st, envOut, hs, fun _ _ _ => rfl,
      fun q hq => by
        dsimp only [envOut, env3, env2, env1]
        rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
          env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega)],
      ?_⟩
    have hbody : (Control.Code.bind i1 u256Ty (.load (Ref.local 9))
        (.bind i2 u256Ty (.scalar (.shiftRight (Scalar.Ref.local i1) (.constant (.int false 8 shift))))
        (.bind i3 (.scalar .bool) (.scalar (.comparison .eq (Scalar.Ref.local i2) (.constant (.int false 256 0))))
        (.branch (Ref.local i3)
          (.bind i4 u256Ty (.load (Ref.local 12))
          (.bind i5 u256Ty (.scalar (.arithmetic .add .unchecked (Scalar.Ref.local i4) (.constant (.int false 256 k))))
          (.bind i6 (.scalar .unit) (.store (Ref.local 12) (Ref.local i5))
          (.bind i7 u256Ty (.load (Ref.local 9))
          (.bind i8 u256Ty (.scalar (.shiftLeft (Scalar.Ref.local i7) (.constant (.int false 8 k))))
          (.bind i9 (.scalar .unit) (.store (Ref.local 9) (Ref.local i8))
          (.jump bId (.constant (.scalar .unit)))))))))
          (.jump bId (.constant (.scalar .unit))))))).eval semantics args env st =
        .jumped bId (.scalar .unit) env3 st := by
      rw [eval_bind_ok h1 (u256_val_hasType v)]
      rw [eval_bind_ok h2 (u256_val_hasType (v >>> shift))]
      rw [eval_bind_ok h3 (bool_val_hasType _)]
      have hbr : (Ref.local i3).eval env3 = .ok (.scalar (.bool false)) := by
        rw [ref_local_eval (env := env3) (env_set_self env2 i3 _) (bool_val_valid _), hcond_nat]
      rw [eval_branch_false hbr]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    exact eval_block_jump_hit hbody unit_val_hasType

/-- Shared evaluator for the CLZ `.block 3` body inside both `fn_evm_clz` and `fn_evm_exp_byte_len`. -/
private def clzCoreBlock (xLocal : Nat) : Control.Code Ty Prim Ref false :=
  (.block 4 (.scalar .unit)
  (.bind 5 (.scalar .bool)
  (.scalar (.comparison .eq (Scalar.Ref.local xLocal) (.constant (.int false 256 (0)))))
  (.branch (Ref.local 5)
  (.jump 3 (.constant (.scalar (.int false 256 (256)))))
  (.jump 4 (.constant (.scalar .unit)))))
  (.bind 9 (.pointer true false (.scalar (.int false 256)))
  (.alloc (.scalar (.int false 256)))
  (.bind 10 (.scalar .unit)
  (.store (Ref.local 9) (Ref.local xLocal))
  (.bind 12 (.pointer true false (.scalar (.int false 256)))
  (.alloc (.scalar (.int false 256)))
  (.bind 13 (.scalar .unit)
  (.store (Ref.local 12) (.constant (.scalar (.int false 256 (0)))))
  (clzStepCode 14 15 16 17 18 19 20 21 22 23 128 128
  (clzStepCode 27 28 29 30 31 32 33 34 35 36 192 64
  (clzStepCode 40 41 42 43 44 45 46 47 48 49 224 32
  (clzStepCode 53 54 55 56 57 58 59 60 61 62 240 16
  (clzStepCode 66 67 68 69 70 71 72 73 74 75 248 8
  (clzStepCode 79 80 81 82 83 84 85 86 87 88 252 4
  (clzStepCode 92 93 94 95 96 97 98 99 100 101 254 2
  (.block 105 (.scalar .unit)
  (.bind 106 (.scalar (.int false 256))
  (.load (Ref.local 9))
  (.bind 107 (.scalar (.int false 256))
  (.scalar (.shiftRight (Scalar.Ref.local 106) (.constant (.int false 8 (255)))))
  (.bind 108 (.scalar .bool)
  (.scalar (.comparison .eq (Scalar.Ref.local 107) (.constant (.int false 256 (0)))))
  (.branch (Ref.local 108)
  (.bind 109 (.scalar (.int false 256))
  (.load (Ref.local 12))
  (.bind 110 (.scalar (.int false 256))
  (.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 109) (.constant (.int false 256 (1)))))
  (.bind 111 (.scalar .unit)
  (.store (Ref.local 12) (Ref.local 110))
  (.jump 105 (.constant (.scalar .unit))))))
  (.jump 105 (.constant (.scalar .unit)))))))
  (.bind 115 (.scalar (.int false 256))
  (.load (Ref.local 12))
  (.jump 3 (Ref.local 115))))))))))))))))

private theorem eval_clzCoreBlock {args : List Value} {env : Env} {st : State}
    {xLocal : Nat} {x : U256}
    (hxLocal : xLocal < 3)
    (hx_env : env xLocal = some (u256Val x))
    (hvalid : st.valid = true)
    (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 96 < Memory.addressLimit) :
    ∃ st' env',
      st'.valid = true ∧
      (∀ id, id < st.nextId → st'.heap.lookup id = st.heap.lookup id) ∧
      (∀ q, q < 3 → env' q = env q) ∧
      (clzCoreBlock xLocal).eval semantics args env st =
        .jumped 3 (u256Val (EthLib.Execution.Evm.countLeadingZeros x)) env' st' := by
  rw [← clzAlgo_eq_ethlib x]
  have hcmp : (Prim.scalar (.comparison .eq (Scalar.Ref.local xLocal) (.constant (.int false 256 0)))).eval args env st =
      (.ok (.scalar (.bool (decide ((x.toNat : Int) = 0)))), st) := by
    apply prim_scalar_eval
    have hl := scalar_ref_local_eval (scalarEnv_of_env hx_env) (u256_scalar_valid x)
    have hr := scalar_ref_const_eval (env := scalarEnv env) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
    exact scalar_cmp_eval (op := .eq) hl hr rfl
  have hx0_iff : x = 0 ↔ (x.toNat : Int) = 0 :=
    ⟨fun h => by rw [h]; rfl, fun h => BitVec.eq_of_toNat_eq (by have : x.toNat = 0 := Int.ofNat.inj h; simpa using this)⟩
  let env5 := Control.Env.set env 5 (.scalar (.bool (decide ((x.toNat : Int) = 0))))
  by_cases hx : x = 0
  · refine ⟨st, env5, hvalid, fun _ _ => rfl, fun q hq => env_set_ne env 5 q _ (by omega), ?_⟩
    have hclz0 : clzAlgo x = BitVec.ofNat 256 256 := by simp [clzAlgo, hx]
    rw [hclz0]
    have hcond_t : decide ((x.toNat : Int) = 0) = true := by rw [hx0_iff.mp hx]; decide
    have hb4 : (Control.Code.bind 5 (.scalar .bool)
        (.scalar (.comparison .eq (Scalar.Ref.local xLocal) (.constant (.int false 256 0))))
        (.branch (Ref.local 5)
          (.jump 3 (.constant (.scalar (.int false 256 256))))
          (.jump 4 (.constant (.scalar .unit))))).eval semantics args env st =
        .jumped 3 (u256Val (BitVec.ofNat 256 256)) env5 st := by
      rw [eval_bind_ok hcmp (bool_val_hasType _)]
      have hbr : (Ref.local 5).eval env5 = .ok (.scalar (.bool true)) := by
        rw [ref_local_eval (env := env5) (env_set_self env 5 _) (bool_val_valid _), hcond_t]
      rw [eval_branch_true hbr]
      exact eval_jump_ok (ref_const_eval (u256_val_valid (BitVec.ofNat 256 256)))
    unfold clzCoreBlock
    exact eval_block_jump_miss hb4 (by decide)
  · have hcond_f : decide ((x.toNat : Int) = 0) = false :=
      decide_eq_false (fun h => hx (hx0_iff.mpr h))
    have hb4 : (Control.Code.bind 5 (.scalar .bool)
        (.scalar (.comparison .eq (Scalar.Ref.local xLocal) (.constant (.int false 256 0))))
        (.branch (Ref.local 5)
          (.jump 3 (.constant (.scalar (.int false 256 256))))
          (.jump 4 (.constant (.scalar .unit))))).eval semantics args env st =
        .jumped 4 (.scalar .unit) env5 st := by
      rw [eval_bind_ok hcmp (bool_val_hasType _)]
      have hbr : (Ref.local 5).eval env5 = .ok (.scalar (.bool false)) := by
        rw [ref_local_eval (env := env5) (env_set_self env 5 _) (bool_val_valid _), hcond_f]
      rw [eval_branch_false hbr]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    let env4 := Control.Env.set env5 4 (.scalar .unit)
    let idV := st.nextId
    obtain ⟨stA1, halloc1, hvalA1, hidA1, hadrA1, hposA1, ⟨cV0, hl_cV0, ht_cV0, hw_cV0, hst_cV0⟩, hothA1⟩ :=
      alloc_u256_ok st hvalid hpos (by omega)
    have hp9_ev : (Prim.alloc u256Ty).eval args env4 st =
        (.ok (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩), stA1) :=
      prim_alloc_eval halloc1
    let env9 := Control.Env.set env4 9 (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩)
    obtain ⟨stS1, cV1, hstore1, hvalS1, hidS1, hadrS1, hl_cV1, ht_cV1, hw_cV1, hst_cV1, hloadV1, hothS1⟩ :=
      store_u256_root_ok stA1 idV cV0 x hvalA1 hl_cV0 ht_cV0 hw_cV0
    have hst10_ev : (Prim.store (Ref.local 9) (Ref.local xLocal)).eval args env9 stA1 =
        (.ok (.scalar .unit), stS1) := by
      have hx9 : env9 xLocal = some (u256Val x) := by
        dsimp only [env9, env4, env5]
        rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
          env_set_ne _ _ _ _ (by omega), hx_env]
      exact prim_store_eval (ref_local_eval (env_set_self env4 9 _) rfl) (ref_local_eval hx9 (u256_val_valid x)) hstore1
    let env10 := Control.Env.set env9 10 (.scalar .unit)
    let idN := st.nextId + 1
    have hidS1_eq : stS1.nextId = idN := by omega
    obtain ⟨stA2, halloc2, hvalA2, hidA2, hadrA2, hposA2, ⟨cN0, hl_cN0, ht_cN0, hw_cN0, hst_cN0⟩, hothA2⟩ :=
      alloc_u256_ok stS1 hvalS1 (by omega) (by omega)
    rw [hidS1_eq] at halloc2 hl_cN0 hothA2
    have hp12_ev : (Prim.alloc u256Ty).eval args env10 stS1 =
        (.ok (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩), stA2) :=
      prim_alloc_eval halloc2
    let env12 := Control.Env.set env10 12 (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩)
    obtain ⟨stS2, cN1, hstore2, hvalS2, hidS2, hadrS2, hl_cN1, ht_cN1, hw_cN1, hst_cN1, hloadN1, hothS2⟩ :=
      store_u256_root_ok stA2 idN cN0 0 hvalA2 hl_cN0 ht_cN0 hw_cN0
    have hst13_ev : (Prim.store (Ref.local 12) (.constant (.scalar (.int false 256 0)))).eval args env12 stA2 =
        (.ok (.scalar .unit), stS2) :=
      prim_store_eval (ref_local_eval (env_set_self env10 12 _) rfl) (ref_const_eval (u256_val_valid 0)) hstore2
    let env13 := Control.Env.set env12 13 (.scalar .unit)
    have hne_VN : idV ≠ idN := by omega
    have hl_cV_S2 : stS2.heap.lookup idV = some cV1 := by
      rw [hothS2 idV hne_VN, hothA2 idV hne_VN, hl_cV1]
    have hloadV_S2 : Memory.load stS2 (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) = .ok (u256Val x) := by
      rw [Memory.load_eq_of_lookup stS1 stS2 true false u256Ty ⟨idV, 0⟩ (by rw [hothS2 idV hne_VN, hothA2 idV hne_VN])]
      exact hloadV1
    have hinit : ClzSlotState stS2 idV idN x 0 :=
      ⟨hvalS2, hne_VN,
        ⟨cV1, hl_cV_S2, ht_cV1, hw_cV1, by rw [hst_cV1, hst_cV0]⟩,
        ⟨cN1, hl_cN1, ht_cN1, hw_cN1, by rw [hst_cN1, hst_cN0]⟩,
        hloadV_S2, hloadN1⟩
    have hpres0 : ∀ id, id < st.nextId → stS2.heap.lookup id = st.heap.lookup id := by
      intro id hlt
      rw [hothS2 id (by omega), hothA2 id (by omega), hothS1 id (by omega), hothA1 id (by omega)]
    have hq13 : ∀ q, q < 3 → env13 q = env q := by
      intro q hq
      dsimp only [env13, env12, env10, env9, env4, env5]
      rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
        env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
        env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega)]
    have hstep_n_le : ∀ (sh k : Nat) (v n : U256), (clzStep sh k v n).2.toNat ≤ n.toNat + k := by
      intro sh k v n
      dsimp only [clzStep]
      split
      · simp [BitVec.toNat_ofNat]; exact Nat.mod_le _ _
      · simp only [Prod.snd]; omega
    have hpV13 : env13 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by
      simp [env13, env12, env10, env9, env_set_ne, env_set_self]
    have hpN13 : env13 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by
      simp [env13, env12, env_set_ne, env_set_self]
    -- 7 binary-search steps
    let p1 := clzStep 128 128 x 0
    have hn1_le : p1.2.toNat ≤ 128 := by
      have h := hstep_n_le 128 128 x 0
      have h0 : (0 : U256).toNat = 0 := rfl
      change p1.2.toNat ≤ (0 : U256).toNat + 128 at h
      omega
    obtain ⟨st1, env14, hs1, hoth1, hq14, hev1⟩ := eval_clzStepCode (args := args) (shift := 128) (k := 128)
      (bId := 14) (i1 := 15) (i2 := 16) (i3 := 17) (i4 := 18) (i5 := 19) (i6 := 20) (i7 := 21) (i8 := 22) (i9 := 23)
      (by omega) (by omega) (by show (0 : U256).toNat + 128 < 2 ^ 256; simp)
      (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
      hpV13 hpN13 hinit
    have hpV14 : env14 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by rw [hq14 9 (by omega), hpV13]
    have hpN14 : env14 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by rw [hq14 12 (by omega), hpN13]
    let p2 := clzStep 192 64 p1.1 p1.2
    have hn2_le : p2.2.toNat ≤ 192 := by
      have := hstep_n_le 192 64 p1.1 p1.2; change p2.2.toNat ≤ p1.2.toNat + 64 at this; omega
    obtain ⟨st2, env27, hs2, hoth2, hq27, hev2⟩ := eval_clzStepCode (args := args) (shift := 192) (k := 64)
      (bId := 27) (i1 := 28) (i2 := 29) (i3 := 30) (i4 := 31) (i5 := 32) (i6 := 33) (i7 := 34) (i8 := 35) (i9 := 36)
      (by omega) (by omega) (show p1.2.toNat + 64 < 2 ^ 256 by omega)
      (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
      hpV14 hpN14 hs1
    have hpV27 : env27 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by rw [hq27 9 (by omega), hpV14]
    have hpN27 : env27 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by rw [hq27 12 (by omega), hpN14]
    let p3 := clzStep 224 32 p2.1 p2.2
    have hn3_le : p3.2.toNat ≤ 224 := by
      have := hstep_n_le 224 32 p2.1 p2.2; change p3.2.toNat ≤ p2.2.toNat + 32 at this; omega
    obtain ⟨st3, env40, hs3, hoth3, hq40, hev3⟩ := eval_clzStepCode (args := args) (shift := 224) (k := 32)
      (bId := 40) (i1 := 41) (i2 := 42) (i3 := 43) (i4 := 44) (i5 := 45) (i6 := 46) (i7 := 47) (i8 := 48) (i9 := 49)
      (by omega) (by omega) (show p2.2.toNat + 32 < 2 ^ 256 by omega)
      (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
      hpV27 hpN27 hs2
    have hpV40 : env40 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by rw [hq40 9 (by omega), hpV27]
    have hpN40 : env40 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by rw [hq40 12 (by omega), hpN27]
    let p4 := clzStep 240 16 p3.1 p3.2
    have hn4_le : p4.2.toNat ≤ 240 := by
      have := hstep_n_le 240 16 p3.1 p3.2; change p4.2.toNat ≤ p3.2.toNat + 16 at this; omega
    obtain ⟨st4, env53, hs4, hoth4, hq53, hev4⟩ := eval_clzStepCode (args := args) (shift := 240) (k := 16)
      (bId := 53) (i1 := 54) (i2 := 55) (i3 := 56) (i4 := 57) (i5 := 58) (i6 := 59) (i7 := 60) (i8 := 61) (i9 := 62)
      (by omega) (by omega) (show p3.2.toNat + 16 < 2 ^ 256 by omega)
      (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
      hpV40 hpN40 hs3
    have hpV53 : env53 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by rw [hq53 9 (by omega), hpV40]
    have hpN53 : env53 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by rw [hq53 12 (by omega), hpN40]
    let p5 := clzStep 248 8 p4.1 p4.2
    have hn5_le : p5.2.toNat ≤ 248 := by
      have := hstep_n_le 248 8 p4.1 p4.2; change p5.2.toNat ≤ p4.2.toNat + 8 at this; omega
    obtain ⟨st5, env66, hs5, hoth5, hq66, hev5⟩ := eval_clzStepCode (args := args) (shift := 248) (k := 8)
      (bId := 66) (i1 := 67) (i2 := 68) (i3 := 69) (i4 := 70) (i5 := 71) (i6 := 72) (i7 := 73) (i8 := 74) (i9 := 75)
      (by omega) (by omega) (show p4.2.toNat + 8 < 2 ^ 256 by omega)
      (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
      hpV53 hpN53 hs4
    have hpV66 : env66 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by rw [hq66 9 (by omega), hpV53]
    have hpN66 : env66 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by rw [hq66 12 (by omega), hpN53]
    let p6 := clzStep 252 4 p5.1 p5.2
    have hn6_le : p6.2.toNat ≤ 252 := by
      have := hstep_n_le 252 4 p5.1 p5.2; change p6.2.toNat ≤ p5.2.toNat + 4 at this; omega
    obtain ⟨st6, env79, hs6, hoth6, hq79, hev6⟩ := eval_clzStepCode (args := args) (shift := 252) (k := 4)
      (bId := 79) (i1 := 80) (i2 := 81) (i3 := 82) (i4 := 83) (i5 := 84) (i6 := 85) (i7 := 86) (i8 := 87) (i9 := 88)
      (by omega) (by omega) (show p5.2.toNat + 4 < 2 ^ 256 by omega)
      (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
      hpV66 hpN66 hs5
    have hpV79 : env79 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by rw [hq79 9 (by omega), hpV66]
    have hpN79 : env79 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by rw [hq79 12 (by omega), hpN66]
    let p7 := clzStep 254 2 p6.1 p6.2
    have hn7_le : p7.2.toNat ≤ 254 := by
      have := hstep_n_le 254 2 p6.1 p6.2; change p7.2.toNat ≤ p6.2.toNat + 2 at this; omega
    obtain ⟨st7, env92, hs7, hoth7, hq92, hev7⟩ := eval_clzStepCode (args := args) (shift := 254) (k := 2)
      (bId := 92) (i1 := 93) (i2 := 94) (i3 := 95) (i4 := 96) (i5 := 97) (i6 := 98) (i7 := 99) (i8 := 100) (i9 := 101)
      (by omega) (by omega) (show p6.2.toNat + 2 < 2 ^ 256 by omega)
      (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
      hpV79 hpN79 hs6
    have hpV92 : env92 9 = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) := by rw [hq92 9 (by omega), hpV79]
    have hpN92 : env92 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by rw [hq92 12 (by omega), hpN79]
    have hq92_3 : ∀ q, q < 3 → env92 q = env q := by
      intro q hq
      rw [hq92 q (by omega), hq79 q (by omega), hq66 q (by omega), hq53 q (by omega),
        hq40 q (by omega), hq27 q (by omega), hq14 q (by omega), hq13 q hq]
    -- Final bit check (shift 255, +1)
    have h106 : (Prim.load (Ref.local 9)).eval args env92 st7 = (.ok (u256Val p7.1), st7) :=
      prim_load_eval (ref_local_eval hpV92 rfl) hs7.hlV
    let env106 := Control.Env.set env92 106 (u256Val p7.1)
    have h107 : (Prim.scalar (.shiftRight (Scalar.Ref.local 106) (.constant (.int false 8 255)))).eval args env106 st7 =
        (.ok (u256Val (p7.1 >>> 255)), st7) :=
      prim_scalar_eval (scalar_shiftRight_const8_eval (by decide) (scalarEnv_of_env (env_set_self env92 106 _)))
    let env107 := Control.Env.set env106 107 (u256Val (p7.1 >>> 255))
    have h108 : (Prim.scalar (.comparison .eq (Scalar.Ref.local 107) (.constant (.int false 256 0)))).eval args env107 st7 =
        (.ok (.scalar (.bool (decide (((p7.1 >>> 255).toNat : Int) = 0)))), st7) := by
      apply prim_scalar_eval
      have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env106 107 _)) (u256_scalar_valid (p7.1 >>> 255))
      have hr := scalar_ref_const_eval (env := scalarEnv env107) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
      exact scalar_cmp_eval (op := .eq) hl hr rfl
    let env108 := Control.Env.set env107 108 (.scalar (.bool (decide (((p7.1 >>> 255).toNat : Int) = 0))))
    have hpres7 : ∀ id, id < st.nextId → st7.heap.lookup id = st.heap.lookup id := by
      intro id hlt
      have hne1 : id ≠ idV := by omega
      have hne2 : id ≠ idN := by omega
      rw [hoth7 id hne1 hne2, hoth6 id hne1 hne2, hoth5 id hne1 hne2,
        hoth4 id hne1 hne2, hoth3 id hne1 hne2, hoth2 id hne1 hne2, hoth1 id hne1 hne2, hpres0 id hlt]
    have hclz_eq : clzAlgo x = clzLastStep p7.1 p7.2 := by
      unfold clzAlgo
      rw [ite_eq_right hx]
    rw [hclz_eq]
    have hsh255_iff : (p7.1 >>> 255 = 0) ↔ ((p7.1 >>> 255).toNat : Int) = 0 :=
      ⟨fun h => by rw [h]; rfl, fun h => BitVec.eq_of_toNat_eq (by have : (p7.1 >>> 255).toNat = 0 := Int.ofNat.inj h; simpa using this)⟩
    dsimp only [clzLastStep]
    by_cases hlast : p7.1 >>> 255 = 0
    · simp only [hlast, ↓reduceIte]
      have hlast_nat : decide (((p7.1 >>> 255).toNat : Int) = 0) = true := by
        rw [hsh255_iff.mp hlast]; decide
      let n8 : U256 := BitVec.ofNat 256 (p7.2.toNat + 1)
      have hn8_nat : n8.toNat = p7.2.toNat + 1 := by
        simp [n8, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show p7.2.toNat + 1 < 2 ^ 256 by omega)]
      rcases hs7.hcellN with ⟨cN7, hl_cN7, ht_cN7, hw_cN7, _⟩
      obtain ⟨st8, _, hstore8, hval8, _, _, _, _, _, _, hloadN8, hoth8⟩ :=
        store_u256_root_ok st7 idN cN7 n8 hs7.hvalid hl_cN7 ht_cN7 hw_cN7
      have hpN108 : env108 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by
        simp [env108, env107, env106, env_set_ne, hpN92]
      have h109 : (Prim.load (Ref.local 12)).eval args env108 st7 = (.ok (u256Val p7.2), st7) :=
        prim_load_eval (ref_local_eval hpN108 rfl) hs7.hlN
      let env109 := Control.Env.set env108 109 (u256Val p7.2)
      have h110 : (Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 109) (.constant (.int false 256 1)))).eval args env109 st7 =
          (.ok (u256Val n8), st7) := by
        apply prim_scalar_eval
        have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env108 109 _)) (u256_scalar_valid p7.2)
        have hr := scalar_ref_const_eval (env := scalarEnv env109) (scalar_valid_of_nat (w := 256) (show 1 < 2 ^ 256 by omega))
        have hi : Scalar.integer false 256 (Scalar.Arithmetic.add.eval (p7.2.toNat : Int) (1 : Int)) .unchecked =
            .ok (.int false 256 n8.toNat) := by
          have hsum : (p7.2.toNat : Int) + (1 : Int) = (n8.toNat : Int) := by omega
          simpa [Scalar.Arithmetic.eval, hsum] using integer_unchecked_of_valid (u256_scalar_valid n8)
        exact scalar_arith_eval hl hr hi
      let env110 := Control.Env.set env109 110 (u256Val n8)
      have hpN110 : env110 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by
        simp [env110, env109, env_set_ne, hpN108]
      have h111 : (Prim.store (Ref.local 12) (Ref.local 110)).eval args env110 st7 = (.ok (.scalar .unit), st8) :=
        prim_store_eval (ref_local_eval hpN110 rfl) (ref_local_eval (env_set_self env109 110 _) (u256_val_valid n8)) hstore8
      let env111 := Control.Env.set env110 111 (.scalar .unit)
      let env105 := Control.Env.set env111 105 (.scalar .unit)
      let env115 := Control.Env.set env105 115 (u256Val n8)
      refine ⟨st8, env115, hval8, fun id hlt => by rw [hoth8 id (by omega), hpres7 id hlt],
        fun q hq => by
          dsimp only [env115, env105, env111, env110, env109, env108, env107, env106]
          rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
            env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
            env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
            env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega), hq92_3 q hq],
        ?_⟩
      unfold clzCoreBlock
      rw [eval_block_jump_hit hb4 unit_val_hasType]
      rw [eval_bind_ok hp9_ev rfl, eval_bind_ok hst10_ev unit_val_hasType,
        eval_bind_ok hp12_ev rfl, eval_bind_ok hst13_ev unit_val_hasType]
      rw [hev1, hev2, hev3, hev4, hev5, hev6, hev7]
      have hb105 : (Control.Code.bind 106 u256Ty (.load (Ref.local 9))
          (.bind 107 u256Ty (.scalar (.shiftRight (Scalar.Ref.local 106) (.constant (.int false 8 255))))
          (.bind 108 (.scalar .bool) (.scalar (.comparison .eq (Scalar.Ref.local 107) (.constant (.int false 256 0))))
          (.branch (Ref.local 108)
            (.bind 109 u256Ty (.load (Ref.local 12))
            (.bind 110 u256Ty (.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 109) (.constant (.int false 256 1))))
            (.bind 111 (.scalar .unit) (.store (Ref.local 12) (Ref.local 110))
            (.jump 105 (.constant (.scalar .unit))))))
            (.jump 105 (.constant (.scalar .unit))))))).eval semantics args env92 st7 =
          .jumped 105 (.scalar .unit) env111 st8 := by
        rw [eval_bind_ok h106 (u256_val_hasType p7.1)]
        rw [eval_bind_ok h107 (u256_val_hasType (p7.1 >>> 255))]
        rw [eval_bind_ok h108 (bool_val_hasType _)]
        have hbr : (Ref.local 108).eval env108 = .ok (.scalar (.bool true)) := by
          rw [ref_local_eval (env := env108) (env_set_self env107 108 _) (bool_val_valid _), hlast_nat]
        rw [eval_branch_true hbr]
        rw [eval_bind_ok h109 (u256_val_hasType p7.2)]
        rw [eval_bind_ok h110 (u256_val_hasType n8)]
        rw [eval_bind_ok h111 unit_val_hasType]
        exact eval_jump_ok (ref_const_eval unit_val_valid)
      rw [eval_block_jump_hit hb105 unit_val_hasType]
      have hpN105 : env105 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by
        simp [env105, env111, env_set_ne, hpN110]
      have h115 : (Prim.load (Ref.local 12)).eval args env105 st8 = (.ok (u256Val n8), st8) :=
        prim_load_eval (ref_local_eval hpN105 rfl) hloadN8
      rw [eval_bind_ok h115 (u256_val_hasType n8)]
      exact eval_jump_ok (ref_local_eval (env_set_self env105 115 _) (u256_val_valid n8))
    · simp only [hlast, ↓reduceIte]
      have hlast_nat : decide (((p7.1 >>> 255).toNat : Int) = 0) = false :=
        decide_eq_false (fun h => hlast (hsh255_iff.mpr h))
      let env105 := Control.Env.set env108 105 (.scalar .unit)
      let env115 := Control.Env.set env105 115 (u256Val p7.2)
      refine ⟨st7, env115, hs7.hvalid, hpres7,
        fun q hq => by
          dsimp only [env115, env105, env108, env107, env106]
          rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
            env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
            env_set_ne _ _ _ _ (by omega), hq92_3 q hq],
        ?_⟩
      unfold clzCoreBlock
      rw [eval_block_jump_hit hb4 unit_val_hasType]
      rw [eval_bind_ok hp9_ev rfl, eval_bind_ok hst10_ev unit_val_hasType,
        eval_bind_ok hp12_ev rfl, eval_bind_ok hst13_ev unit_val_hasType]
      rw [hev1, hev2, hev3, hev4, hev5, hev6, hev7]
      have hb105 : (Control.Code.bind 106 u256Ty (.load (Ref.local 9))
          (.bind 107 u256Ty (.scalar (.shiftRight (Scalar.Ref.local 106) (.constant (.int false 8 255))))
          (.bind 108 (.scalar .bool) (.scalar (.comparison .eq (Scalar.Ref.local 107) (.constant (.int false 256 0))))
          (.branch (Ref.local 108)
            (.bind 109 u256Ty (.load (Ref.local 12))
            (.bind 110 u256Ty (.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 109) (.constant (.int false 256 1))))
            (.bind 111 (.scalar .unit) (.store (Ref.local 12) (Ref.local 110))
            (.jump 105 (.constant (.scalar .unit))))))
            (.jump 105 (.constant (.scalar .unit))))))).eval semantics args env92 st7 =
          .jumped 105 (.scalar .unit) env108 st7 := by
        rw [eval_bind_ok h106 (u256_val_hasType p7.1)]
        rw [eval_bind_ok h107 (u256_val_hasType (p7.1 >>> 255))]
        rw [eval_bind_ok h108 (bool_val_hasType _)]
        have hbr : (Ref.local 108).eval env108 = .ok (.scalar (.bool false)) := by
          rw [ref_local_eval (env := env108) (env_set_self env107 108 _) (bool_val_valid _), hlast_nat]
        rw [eval_branch_false hbr]
        exact eval_jump_ok (ref_const_eval unit_val_valid)
      rw [eval_block_jump_hit hb105 unit_val_hasType]
      have hpN105 : env105 12 = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) := by
        simp [env105, env108, env107, env106, env_set_ne, hpN92]
      have h115 : (Prim.load (Ref.local 12)).eval args env105 st7 = (.ok (u256Val p7.2), st7) :=
        prim_load_eval (ref_local_eval hpN105 rfl) hs7.hlN
      rw [eval_bind_ok h115 (u256_val_hasType p7.2)]
      exact eval_jump_ok (ref_local_eval (env_set_self env105 115 _) (u256_val_valid p7.2))

/-! ## Public Theorems (25 & 26 of 26 in `EvmWordOps`) -/

/-- Direct Zean AIR -> EthLib equivalence for `CLZ` (EIP-7939, Fusaka/Osaka).
    Shows `fn_evm_clz` stores `EthLib.Execution.Evm.countLeadingZeros x` into `outPtr`
    and preserves every other pre-existing heap allocation verbatim after stack cleanup. -/
theorem evm_clz_eq_ethlib (state after : State) (xPtr outPtr : Value) (x : U256)
    (hvalid : state.valid = true)
    (hpos : 0 < state.nextAddress)
    (hroom : state.nextAddress + 96 < Memory.addressLimit)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.countLeadingZeros x)) = .ok after) :
    ∃ after',
      Generated.fn_evm_clz.run [xPtr, outPtr] state = (.ok (.scalar .unit), after') ∧
      after'.valid = true ∧
      Memory.load after' outPtr = .ok (u256Val (EthLib.Execution.Evm.countLeadingZeros x)) ∧
      (∀ id, id < state.nextId → after'.heap.lookup id = after.heap.lookup id) := by
  let clzRes := EthLib.Execution.Evm.countLeadingZeros x
  obtain ⟨many, child, addr, layout, cell, contents, hp_eq, htyped, hshaped, hacc_s, hwrite, hafter_eq⟩ :=
    Memory.store_success state outPtr (u256Val clzRes) after hstore
  have hfound_s := (Memory.access_success_region state addr layout true cell hacc_s).1
  have haddr_lt : addr.allocation < state.nextId :=
    (Memory.valid_lookup state addr.allocation cell hvalid hfound_s).1
  have hmc : many = false ∧ child = u256Ty := by
    rw [hp_eq] at ht_out
    simpa [Value.hasType, Value.type] using ht_out
  rcases hmc with ⟨rfl, rfl⟩
  subst hp_eq
  let outPtr' : Value := .pointer (.pointer true false u256Ty) addr
  let env0 := Control.Env.set (fun _ => none) 0 xPtr
  let env1 := Control.Env.set env0 1 outPtr'
  let env2 := Control.Env.set env1 2 (u256Val x)
  obtain ⟨st1, envCore, hval1, hpres1, hqCore, hcore⟩ := eval_clzCoreBlock
    (args := [xPtr, outPtr']) (env := env2) (xLocal := 2) (x := x)
    (by omega) (env_set_self env1 2 _) hvalid hpos hroom
  have hsame_lookup : st1.heap.lookup addr.allocation = state.heap.lookup addr.allocation :=
    hpres1 addr.allocation haddr_lt
  have hacc_st1 : Memory.access st1 addr layout true = .ok cell := by
    simpa [Memory.access, hsame_lookup] using hacc_s
  let cell' : Allocation := { cell with cells := contents }
  let st2 : State := { st1 with heap := st1.heap.replace addr.allocation cell' }
  have hstore_st1 : Memory.store st1 outPtr' (u256Val clzRes) = .ok st2 :=
    Memory.store_of_access st1 u256Ty addr layout cell contents (u256Val clzRes)
      htyped hshaped hacc_st1 hwrite
  have hval2 : st2.valid = true :=
    Memory.store_preserves_valid st1 _ _ st2 hval1 hstore_st1
  let env3 := Control.Env.set envCore 3 (u256Val clzRes)
  have hacc : Generated.fn_evm_clz.accepts [xPtr, outPtr'] state = true := by
    simp [Program.accepts, Generated.fn_evm_clz, hvalid, ht_x, outPtr', ht_out]
  have ha0 : (Prim.argument 0).eval [xPtr, outPtr'] (fun _ => none) state = (.ok xPtr, state) :=
    prim_arg_eval (by rfl)
  have ha1 : (Prim.argument 1).eval [xPtr, outPtr'] env0 state = (.ok outPtr', state) :=
    prim_arg_eval (by rfl)
  have hloadx : (Prim.load (Ref.local 0)).eval [xPtr, outPtr'] env1 state = (.ok (u256Val x), state) :=
    prim_load_eval (ref_local_eval (by simp [env1, env0, env_set_ne, env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x
  have hp1_3 : env3 1 = some outPtr' := by
    dsimp only [env3]
    rw [env_set_ne _ _ _ _ (by decide), hqCore 1 (by omega)]
    simp [env2, env1, env_set_ne, env_set_self]
  have hst117 : (Prim.store (Ref.local 1) (Ref.local 3)).eval [xPtr, outPtr'] env3 st1 = (.ok (.scalar .unit), st2) :=
    prim_store_eval (ref_local_eval hp1_3 (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self envCore 3 _) (u256_val_valid clzRes)) hstore_st1
  have hcont : (Control.Code.bind 117 (.scalar .unit) (.store (Ref.local 1) (Ref.local 3))
      (.ret (.constant (.scalar .unit)))).eval semantics [xPtr, outPtr'] env3 st1 =
      .returned (.scalar .unit) st2 := by
    rw [eval_bind_ok hst117 unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)
  have heval : Generated.fn_evm_clz.body.eval semantics [xPtr, outPtr'] (fun _ => none) state =
      .returned (.scalar .unit) st2 := by
    dsimp only [Generated.fn_evm_clz]
    rw [eval_bind_ok ha0 ht_x, eval_bind_ok ha1 ht_out, eval_bind_ok hloadx (u256_val_hasType x)]
    change (Control.Code.block 3 u256Ty (clzCoreBlock 2) _).eval semantics [xPtr, outPtr'] env2 state = _
    rw [eval_block_jump_hit hcore (u256_val_hasType clzRes)]
    exact hcont
  let after' := Memory.cleanup state.nextId st2
  refine ⟨after', program_run_ok hacc heval unit_val_hasType,
    Memory.cleanup_preserves_valid state.nextId st2 hval2, ?_, ?_⟩
  · have hlook_after' : after'.heap.lookup addr.allocation = st2.heap.lookup addr.allocation :=
      cleanup_state_lookup_lt st2 state.nextId addr.allocation haddr_lt
    rw [Memory.load_eq_of_lookup st2 after' true false u256Ty addr hlook_after']
    exact Memory.load_after_store st1 _ _ st2 hstore_st1
  · intro id hlt
    rw [cleanup_state_lookup_lt st2 state.nextId id hlt]
    subst hafter_eq
    by_cases hid : id = addr.allocation
    · subst hid
      rw [Memory.Heap.lookup_replace st1.heap addr.allocation cell cell' (by rw [hsame_lookup, hfound_s])]
      rw [Memory.Heap.lookup_replace state.heap addr.allocation cell cell' hfound_s]
    · rw [heap_lookup_replace_other st1.heap addr.allocation id cell' (Ne.symm hid)]
      rw [heap_lookup_replace_other state.heap addr.allocation id cell' (Ne.symm hid)]
      exact hpres1 id hlt

/-- Direct Zean AIR -> EthLib equivalence for `EXP` exponent byte length (`EIP-160`). -/
theorem evm_exp_byte_len_eq_ethlib (state : State) (xPtr : Value) (x : U256)
    (hvalid : state.valid = true)
    (hpos : 0 < state.nextAddress)
    (hroom : state.nextAddress + 96 < Memory.addressLimit)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x)) :
    ∃ after',
      Generated.fn_evm_exp_byte_len.run [xPtr] state =
        (.ok (.scalar (.int false 64 (EthLib.Execution.Evm.exponentBytes x))), after') ∧
      after'.valid = true ∧
      (∀ id, id < state.nextId → after'.heap.lookup id = state.heap.lookup id) := by
  let env0 := Control.Env.set (fun _ => none) 0 xPtr
  let env1 := Control.Env.set env0 1 (u256Val x)
  let clzRes := EthLib.Execution.Evm.countLeadingZeros x
  have hclz_le : clzRes.toNat ≤ 256 := clz_le_256 x
  obtain ⟨st1, envCore, hval1, hpres1, _, hcore⟩ := eval_clzCoreBlock
    (args := [xPtr]) (env := env1) (xLocal := 1) (x := x)
    (by omega) (env_set_self env0 1 _) hvalid hpos hroom
  let env3 := Control.Env.set envCore 3 (u256Val clzRes)
  have hclz64_valid : (Scalar.Value.int false 64 clzRes.toNat).valid = true :=
    scalar_valid_of_nat (w := 64) (by omega)
  have h117 : (Prim.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local 3))).eval [xPtr] env3 st1 =
      (.ok (.scalar (.int false 64 clzRes.toNat)), st1) := by
    apply prim_scalar_eval
    have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self envCore 3 _)) (u256_scalar_valid clzRes)
    exact scalar_cast_unchecked_eval hl (integer_unchecked_of_valid hclz64_valid)
  let env117 := Control.Env.set env3 117 (.scalar (.int false 64 clzRes.toNat))
  have hsub_valid : (Scalar.Value.int false 64 ((263 - clzRes.toNat : Nat) : Int)).valid = true :=
    scalar_valid_of_nat (w := 64) (by omega)
  have h118 : (Prim.scalar (.arithmetic .sub .unchecked (.constant (.int false 64 263)) (Scalar.Ref.local 117))).eval [xPtr] env117 st1 =
      (.ok (.scalar (.int false 64 ((263 - clzRes.toNat : Nat) : Int))), st1) := by
    apply prim_scalar_eval
    have hl := scalar_ref_const_eval (env := scalarEnv env117) (scalar_valid_of_nat (w := 64) (show 263 < 2 ^ 64 by omega))
    have hr := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env3 117 _)) hclz64_valid
    have hi : Scalar.integer false 64 (Scalar.Arithmetic.sub.eval (263 : Int) (clzRes.toNat : Int)) .unchecked =
        .ok (.int false 64 ((263 - clzRes.toNat : Nat) : Int)) := by
      have hdiff : (263 : Int) - (clzRes.toNat : Int) = ((263 - clzRes.toNat : Nat) : Int) := by omega
      simpa [Scalar.Arithmetic.eval, hdiff] using integer_unchecked_of_valid hsub_valid
    exact scalar_arith_eval hl hr hi
  let env118 := Control.Env.set env117 118 (.scalar (.int false 64 ((263 - clzRes.toNat : Nat) : Int)))
  have hexp_valid : (Scalar.Value.int false 64 (EthLib.Execution.Evm.exponentBytes x)).valid = true :=
    scalar_valid_of_nat (w := 64) (by rw [← clz_to_expBytes x]; omega)
  have h119 : (Prim.scalar (.shiftRight (Scalar.Ref.local 118) (.constant (.int false 6 3)))).eval [xPtr] env118 st1 =
      (.ok (.scalar (.int false 64 (EthLib.Execution.Evm.exponentBytes x))), st1) := by
    apply prim_scalar_eval
    have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env117 118 _)) hsub_valid
    have hr := scalar_ref_const_eval (env := scalarEnv env118) (scalar_valid_of_nat (w := 6) (show 3 < 2 ^ 6 by omega))
    have hshr := Scalar.shiftRight_eval (Scalar.Ref.local 118) (.constant (.int false 6 3))
      [] (scalarEnv env118) (263 - clzRes.toNat) 3 64 hl hr (by omega)
    have heq : (263 - clzRes.toNat) >>> 3 = EthLib.Execution.Evm.exponentBytes x := by
      rw [Nat.shiftRight_eq_div_pow]
      exact clz_to_expBytes x
    simpa [heq] using hshr
  have hcont : (Control.Code.bind 117 (.scalar (.int false 64))
      (.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local 3)))
      (.bind 118 (.scalar (.int false 64))
      (.scalar (.arithmetic .sub .unchecked (.constant (.int false 64 263)) (Scalar.Ref.local 117)))
      (.bind 119 (.scalar (.int false 64))
      (.scalar (.shiftRight (Scalar.Ref.local 118) (.constant (.int false 6 3))))
      (.ret (Ref.local 119))))).eval semantics [xPtr] env3 st1 =
      .returned (.scalar (.int false 64 (EthLib.Execution.Evm.exponentBytes x))) st1 := by
    rw [eval_bind_ok h117 (mem_scalar_hasType (scalar_hasType_of_valid hclz64_valid))]
    rw [eval_bind_ok h118 (mem_scalar_hasType (scalar_hasType_of_valid hsub_valid))]
    rw [eval_bind_ok h119 (mem_scalar_hasType (scalar_hasType_of_valid hexp_valid))]
    exact eval_ret_ok (ref_local_eval (env_set_self env118 119 _) (mem_scalar_valid hexp_valid))
  have hacc : Generated.fn_evm_exp_byte_len.accepts [xPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_exp_byte_len, hvalid, ht_x]
  have ha0 : (Prim.argument 0).eval [xPtr] (fun _ => none) state = (.ok xPtr, state) :=
    prim_arg_eval (by rfl)
  have hloadx : (Prim.load (Ref.local 0)).eval [xPtr] env0 state = (.ok (u256Val x), state) :=
    prim_load_eval (ref_local_eval (env_set_self _ 0 _) (ptr_valid_of_hasType ht_x)) hl_x
  have heval : Generated.fn_evm_exp_byte_len.body.eval semantics [xPtr] (fun _ => none) state =
      .returned (.scalar (.int false 64 (EthLib.Execution.Evm.exponentBytes x))) st1 := by
    dsimp only [Generated.fn_evm_exp_byte_len]
    rw [eval_bind_ok ha0 ht_x, eval_bind_ok hloadx (u256_val_hasType x)]
    change (Control.Code.block 3 u256Ty (clzCoreBlock 1) _).eval semantics [xPtr] env1 state = _
    rw [eval_block_jump_hit hcore (u256_val_hasType clzRes)]
    exact hcont
  let after' := Memory.cleanup state.nextId st1
  refine ⟨after', program_run_ok hacc heval (mem_scalar_hasType (scalar_hasType_of_valid hexp_valid)),
    Memory.cleanup_preserves_valid state.nextId st1 hval1, ?_⟩
  intro id hlt
  rw [cleanup_state_lookup_lt st1 state.nextId id hlt, hpres1 id hlt]

end GuillotineEthLib.WordOpsClz
