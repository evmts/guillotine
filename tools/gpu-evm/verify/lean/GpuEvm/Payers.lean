import GpuEvm.Shares
import GpuEvm.Cells

/-!
# Silent payer checks

Model the atomic order of additions to one initialized Payee entry of
`settle.metal`. The list is most recent first. The guard uses the old *word*
returned by fetch-add, even though the proof will show it never wrapped in an
accepted history. A first positive share may exceed the rounded budget by one
because a single lane's need already fits in the base balance.
-/

namespace GpuEvm.Payers

/-- The guard under which mark_payer leaves the sticky over flag clear.
Zero shares never enter the atomic addition. -/
def Clear (k base : Nat) : List Nat → Prop
  | [] => True
  | v :: vs =>
    let old := (vs.map (share k)).sum % 2 ^ 32
    Clear k base vs ∧
      (share k v = 0 ∨ old = 0 ∨ (old ≤ budget k base ∧ share k v ≤ budget k base - old))

theorem budget_word {base k : Nat} (bits : base < 2 ^ (k + 24)) :
    budget k base < 2 ^ 24 := by
  unfold budget
  rw [Nat.div_lt_iff_lt_mul (Nat.two_pow_pos k), Nat.mul_comm, ← Nat.pow_add]
  exact bits

theorem share_word {v base k : Nat} (bits : base < 2 ^ (k + 24)) (hv : v ≤ base) :
    share k v < 2 ^ 32 := by
  have h := Nat.div_le_div_right (c := 2 ^ k) hv
  have hb := budget_word bits
  unfold budget at hb
  unfold share
  split <;> omega

/-- Every prefix fits one word and the exact sum of needs fits the unrounded
balance. No bound on the length of the list is needed. -/
theorem Clear.safe {base k : Nat} {vs : List Nat} (bits : base < 2 ^ (k + 24))
    (one : ∀ v, v ∈ vs → v ≤ base) (h : Clear k base vs) :
    (vs.map (share k)).sum < 2 ^ 32 ∧ vs.sum ≤ base := by
  induction vs with
  | nil => simp
  | cons v vs ih =>
    have hv := one v List.mem_cons_self
    obtain ⟨prev, guard⟩ := h
    obtain ⟨bound, safe⟩ := ih (fun x hx => one x (List.mem_cons_of_mem v hx)) prev
    rw [Nat.mod_eq_of_lt bound] at guard
    have fit := share_word bits hv
    have hb := budget_word bits
    rcases guard with zero | first | ⟨le, room⟩
    · have hx := need_le_share k v
      rw [zero, Nat.zero_mul] at hx
      rw [List.map_cons, List.sum_cons, List.sum_cons]
      omega
    · have hx := needs_le_shares k vs
      rw [first, Nat.zero_mul] at hx
      rw [List.map_cons, List.sum_cons, List.sum_cons]
      omega
    · have ok : ((v :: vs).map (share k)).sum ≤ budget k base := by
        rw [List.map_cons, List.sum_cons]
        omega
      exact ⟨by omega, needs_le_base ok⟩

/-- For each shared payer, supply the per-group needs in reverse atomic order.
The correspondence to the recorded total and the absence of an over flag
are hypotheses about the two device passes. -/
theorem clean_of_checks {Rcpt : Type} {b : Batch Rcpt} {g c : Nat → Nat} {n : Nat}
    (fallback : Nat → Loc → Prop)
    (m : ∀ l, Marks fun k => (laneRec b g k (c k) l).promote (fallback k l))
    (hs : ∀ l x y, ¬ Reported (m l) x y)
    (checked : ∀ x y l, x ≠ y → (laneRec b g x (c x) l).pay → (laneRec b g y (c y) l).pay →
      ∃ (vs : List Nat) (k base : Nat), (b.base l).bal = base ∧ needs b g c n l = vs.sum ∧
        base < 2 ^ (k + 24) ∧ (∀ v, v ∈ vs → v ≤ base) ∧ Clear k base vs) :
    Clean b g c n := by
  apply clean_of_silent fallback m hs
  intro x y l hxy hx hy
  obtain ⟨vs, k, base, hb, hsum, bits, one, h⟩ := checked x y l hxy hx hy
  rw [hb, hsum]
  exact Int.ofNat_le.mpr (h.safe bits one).2

/-- A lone payer can legitimately use a rounded-up share larger than the
rounded-down budget. A second positive share must still trip the guard. -/
theorem rounding_edge :
    Clear 1 3 [3] ∧ share 1 3 > budget 1 3 ∧ ¬ Clear 1 3 [1, 3] := by
  simp [Clear, share, budget]

end GpuEvm.Payers
