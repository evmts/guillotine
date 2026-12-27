import GpuEvm.Rounds

/-!
# Reuse of sender partitions

An initial CPU plan has one group per sender. Here `g` labels senders by natural
numbers, preserving exact address equality. Count first occurrences, without
assuming a particular order of allocation of group IDs. Optimistic transfer
plans and conflict regroupings do not satisfy that model.

The second theorem concerns an immutable input. It gives the same members for
each selected group after replacing the partition with singleton groups named
by position. This does not justify reusing any receipt or any world-dependent
program classification.
-/

namespace GpuEvm

/-- The full first-occurrence count certifies that no sender repeats. -/
theorem groupCount_full_iff (g : Nat → Nat) (n : Nat) :
    groupCount g n = n ↔ ∀ i j, i < j → j < n → g i ≠ g j := by
  induction n with
  | zero => simp [groupCount]
  | succ n ih =>
    have bound := groupCount_le g n
    constructor
    · intro h i j hij hj
      rw [groupCount] at h
      split at h
      · rename_i fresh
        by_cases he : j = n
        · subst j
          exact fresh i hij
        · exact ih.mp (by omega) i j hij (by omega)
      · omega
    · intro h
      have fresh : ∀ i, i < n → g i ≠ g n := fun i hi => h i n hi (Nat.lt_succ_self n)
      have prev := ih.mpr fun i j hij hj => h i j hij (Nat.lt_succ_of_lt hj)
      rw [groupCount, ite_eq_left fresh, prev]

/-- The group containing any selected transaction is exactly its singleton,
even in a subrange of a previously certified whole batch. -/
theorem singleton_of_full {g : Nat → Nat} {n i : Nat} (h : groupCount g n = n) (hi : i < n) :
    ∀ j, j < n → (g j = g i ↔ j = i) := by
  have hd := (groupCount_full_iff g n).mp h
  intro j hj
  constructor
  · intro he
    rcases Nat.lt_trichotomy j i with hji | hji | hji
    · exact absurd he (hd j i hji hi)
    · exact hji
    · exact absurd he.symm (hd i j hji hj)
  · exact congrArg g

/-- A fresh serial lane is a valid initial state for a certified singleton.
Speculative execution still has to run the normal conflict checks. -/
theorem singleton_starts_at_base {Rcpt : Type} (b : Batch Rcpt) {g : Nat → Nat} {n i : Nat}
    (h : groupCount g n = n) (hi : i < n) : laneState b g (g i) i = b.base := by
  apply laneState_empty
  intro j hj he
  exact (Nat.ne_of_lt hj) ((singleton_of_full h hi j (Nat.lt_trans hj hi)).mp he)

end GpuEvm
