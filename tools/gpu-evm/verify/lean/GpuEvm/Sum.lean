import Std

/-!
# Finite sums over `0 .. n - 1`

The changes of a balance are added per transaction, per group, and per limb. The lemmas here
reorder such sums. `sumTo` adds natural numbers, `total` adds integers.
-/

namespace GpuEvm

/-- `f 0 + ... + f (n - 1)`. -/
def sumTo (f : Nat → Nat) : Nat → Nat
  | 0 => 0
  | n + 1 => sumTo f n + f n

theorem sumTo_congr {f f' : Nat → Nat} :
    ∀ {n : Nat}, (∀ i, i < n → f i = f' i) → sumTo f n = sumTo f' n
  | 0, _ => rfl
  | n + 1, h => by
    simp only [sumTo]
    rw [sumTo_congr fun i hi => h i (Nat.lt_succ_of_lt hi), h n (Nat.lt_succ_self n)]

theorem sumTo_zero {f : Nat → Nat} : ∀ {n : Nat}, (∀ i, i < n → f i = 0) → sumTo f n = 0
  | 0, _ => rfl
  | n + 1, h => by
    simp only [sumTo]
    rw [sumTo_zero fun i hi => h i (Nat.lt_succ_of_lt hi), h n (Nat.lt_succ_self n)]

theorem sumTo_add (f f' : Nat → Nat) :
    ∀ n : Nat, sumTo (fun i => f i + f' i) n = sumTo f n + sumTo f' n
  | 0 => rfl
  | n + 1 => by
    simp only [sumTo]
    rw [sumTo_add f f' n]
    omega

theorem sumTo_le {f f' : Nat → Nat} :
    ∀ {n : Nat}, (∀ i, i < n → f i ≤ f' i) → sumTo f n ≤ sumTo f' n
  | 0, _ => Nat.le_refl 0
  | n + 1, h =>
    Nat.add_le_add (sumTo_le fun i hi => h i (Nat.lt_succ_of_lt hi)) (h n (Nat.lt_succ_self n))

theorem sumTo_mono {f : Nat → Nat} {m : Nat} : ∀ {n : Nat}, m ≤ n → sumTo f m ≤ sumTo f n
  | 0, h => by rw [Nat.le_zero.mp h]; exact Nat.le_refl _
  | n + 1, h => by
    rcases Nat.lt_or_eq_of_le h with h | h
    · exact Nat.le_trans (sumTo_mono (Nat.le_of_lt_succ h)) (Nat.le_add_right _ _)
    · rw [h]
      exact Nat.le_refl _

/-- A sum with one term that is not zero. -/
theorem sumTo_single {k c : Nat} : ∀ {m : Nat}, k < m → sumTo (fun i => if k = i then c else 0) m = c
  | 0, h => absurd h (Nat.not_lt_zero _)
  | m + 1, h => by
    simp only [sumTo]
    by_cases hk : k = m
    · have hz : sumTo (fun i => if k = i then c else 0) m = 0 :=
        sumTo_zero fun i hi => ite_eq_right (by omega)
      rw [hz, ite_eq_left hk, Nat.zero_add]
    · rw [sumTo_single (m := m) (by omega), ite_eq_right hk, Nat.add_zero]

/-- Adding per group and then over the groups gives the sum over all transactions. -/
theorem sumTo_groups (g c : Nat → Nat) {m : Nat} :
    ∀ {n : Nat}, (∀ j, j < n → g j < m) →
      sumTo (fun k => sumTo (fun j => if g j = k then c j else 0) n) m = sumTo c n
  | 0, _ => sumTo_zero fun _ _ => rfl
  | n + 1, h => by
    simp only [sumTo]
    rw [sumTo_add, sumTo_groups g c fun j hj => h j (Nat.lt_succ_of_lt hj),
      sumTo_single (h n (Nat.lt_succ_self n))]

/-- `f 0 + ... + f (n - 1)` over the integers. -/
def total (f : Nat → Int) : Nat → Int
  | 0 => 0
  | n + 1 => total f n + f n

theorem total_congr {f f' : Nat → Int} :
    ∀ {n : Nat}, (∀ i, i < n → f i = f' i) → total f n = total f' n
  | 0, _ => rfl
  | n + 1, h => by
    simp only [total]
    rw [total_congr fun i hi => h i (Nat.lt_succ_of_lt hi), h n (Nat.lt_succ_self n)]

theorem total_zero {f : Nat → Int} : ∀ {n : Nat}, (∀ i, i < n → f i = 0) → total f n = 0
  | 0, _ => rfl
  | n + 1, h => by
    simp only [total]
    rw [total_zero fun i hi => h i (Nat.lt_succ_of_lt hi), h n (Nat.lt_succ_self n)]
    rfl

theorem total_add (f f' : Nat → Int) :
    ∀ n : Nat, total (fun i => f i + f' i) n = total f n + total f' n
  | 0 => rfl
  | n + 1 => by
    simp only [total]
    rw [total_add f f' n]
    omega

theorem total_le {f f' : Nat → Int} :
    ∀ {n : Nat}, (∀ i, i < n → f i ≤ f' i) → total f n ≤ total f' n
  | 0, _ => Int.le_refl 0
  | n + 1, h => by
    have h1 := total_le fun i hi => h i (Nat.lt_succ_of_lt hi)
    have h2 := h n (Nat.lt_succ_self n)
    simp only [total]
    omega

theorem total_nonneg {f : Nat → Int} : ∀ {n : Nat}, (∀ i, i < n → 0 ≤ f i) → 0 ≤ total f n
  | 0, _ => Int.le_refl 0
  | n + 1, h => by
    have h1 := total_nonneg fun i hi => h i (Nat.lt_succ_of_lt hi)
    have h2 := h n (Nat.lt_succ_self n)
    simp only [total]
    omega

/-- One term taken out of a sum. -/
theorem total_split {f : Nat → Int} {k : Nat} :
    ∀ {m : Nat}, k < m → total f m = f k + total (fun i => if i = k then 0 else f i) m
  | 0, h => absurd h (Nat.not_lt_zero _)
  | m + 1, h => by
    simp only [total]
    by_cases hk : m = k
    · have hz : total (fun i => if i = k then 0 else f i) m = total f m := by
        refine total_congr fun i hi => ite_eq_right ?_
        omega
      rw [hz, ite_eq_left hk, hk]
      omega
    · rw [total_split (k := k) (m := m) (by omega), ite_eq_right hk]
      omega

/-- A sum with one term that is not zero. -/
theorem total_single {k : Nat} {c : Int} {m : Nat} (h : k < m) :
    total (fun i => if k = i then c else 0) m = c := by
  rw [total_split h, ite_eq_left rfl, total_zero, Int.add_zero]
  intro i _
  by_cases hi : i = k
  · exact ite_eq_left hi
  · rw [ite_eq_right hi, ite_eq_right (Ne.symm hi)]

/-- Adding per group and then over the groups gives the sum over all transactions. -/
theorem total_groups (g : Nat → Nat) (c : Nat → Int) {m : Nat} :
    ∀ {n : Nat}, (∀ j, j < n → g j < m) →
      total (fun k => total (fun j => if g j = k then c j else 0) n) m = total c n
  | 0, _ => total_zero fun _ _ => rfl
  | n + 1, h => by
    simp only [total]
    rw [total_add, total_groups g c fun j hj => h j (Nat.lt_succ_of_lt hj),
      total_single (h n (Nat.lt_succ_self n))]

end GpuEvm
