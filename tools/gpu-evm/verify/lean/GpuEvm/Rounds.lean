import GpuEvm.Schedule

/-!
# Rounds: kept records, bound, refusal

The host merges the groups of every reported pair and runs only the merged groups again. The
records of the other groups are kept.

* `kept_records_clean`: a check over kept and new records is a check of the current grouping,
  because a lane depends only on the members of its group.
* `failing_rounds_le`: every failing round merges at least two groups, so a batch of `n`
  transactions has fewer than `n` failing rounds.
* `refusal_true`: a group stops at an unsupported transaction and emits records up to that
  point. When no records conflict, the smallest unsupported position is unsupported in
  sequential execution as well.
-/

namespace GpuEvm

variable {Rcpt : Type}

/-- Id `k` has the same members among the first `n` transactions under both assignments. -/
def SameMembers (g g' : Nat → Nat) (k n : Nat) : Prop :=
  ∀ j, j < n → (g j = k ↔ g' j = k)

theorem SameMembers.symm {g g' : Nat → Nat} {k n : Nat} (h : SameMembers g g' k n) :
    SameMembers g' g k n :=
  fun j hj => (h j hj).symm

/-- A lane at a position up to `n` is the same under both assignments. -/
theorem SameMembers.laneState {b : Batch Rcpt} {g g' : Nat → Nat} {k n i : Nat}
    (h : SameMembers g g' k n) (hi : i ≤ n) : laneState b g k i = GpuEvm.laneState b g' k i :=
  laneState_congr fun j hj => h j (Nat.lt_of_lt_of_le hj hi)


theorem SameMembers.recorded {b : Batch Rcpt} {g g' : Nat → Nat} {k n : Nat}
    (h : SameMembers g g' k n) (r : Tx Rcpt → State → Prop) :
    Recorded b g k n r = Recorded b g' k n r := by
  apply propext
  constructor
  · rintro ⟨j, hj, hg, hr⟩
    exact ⟨j, hj, (h j hj).mp hg, h.laneState (Nat.le_of_lt hj) ▸ hr⟩
  · rintro ⟨j, hj, hg, hr⟩
    exact ⟨j, hj, (h j hj).mpr hg, h.symm.laneState (Nat.le_of_lt hj) ▸ hr⟩

/-- The record of a group depends only on its members. -/
theorem SameMembers.laneRec {b : Batch Rcpt} {g g' : Nat → Nat} {k n : Nat}
    (h : SameMembers g g' k n) (l : Loc) : laneRec b g k n l = GpuEvm.laneRec b g' k n l := by
  simp only [GpuEvm.laneRec, laneObs, laneWr, laneMv, laneOwn, lanePay, h.recorded]

/-- The stored payer need is valid for the new assignment too. -/
theorem SameMembers.need {b : Batch Rcpt} {g g' : Nat → Nat} {k n : Nat}
    (h : SameMembers g g' k n) (l : Loc) : laneNeed b g k n l = laneNeed b g' k n l := by
  induction n with
  | zero => rfl
  | succ i ih =>
    have hp : SameMembers g g' k i := fun j hj => h j (Nat.lt_succ_of_lt hj)
    simp only [laneNeed, ih hp, h.laneState (b := b) (Nat.le_succ i), h i (Nat.lt_succ_self i)]

/-- Ids without members, including those of replaced groups, contribute no flags or budget. -/
def Live (g : Nat → Nat) (n k : Nat) : Prop := ∃ i, i < n ∧ g i = k

private theorem inactive {b : Batch Rcpt} {g : Nat → Nat} {n k : Nat}
    (h : ¬ Live g n k) (l : Loc) :
    laneRec b g k n l = ⟨False, False, False, False, False⟩ ∧ laneNeed b g k n l = 0 := by
  have hz : ∀ r, ¬ Recorded b g k n r := by
    rintro _ ⟨j, hj, hg, _⟩
    exact h ⟨j, hj, hg⟩
  constructor
  · simp [laneRec, laneObs, laneWr, laneMv, laneOwn, lanePay, hz]
  · apply laneNeed_eq_zero
    exact hz _

/-- **Kept records.** Validate both pairwise flags and the sum of live payer needs using
each group's last assignment. Stale groups do not contribute to either check. -/
theorem kept_records_clean {b : Batch Rcpt} {g : Nat → Nat} {h : Nat → Nat → Nat} {n m : Nat}
    (hkeep : ∀ k, Live g n k → SameMembers (h k) g k n)
    (hcheck : ∀ k k' l, k ≠ k' → Live g n k → Live g n k' →
      ¬ (laneRec b (h k) k n l).Conflict (laneRec b (h k') k' n l))
    (hbudget : ∀ k k' l, k ≠ k' → Live g n k → Live g n k' →
      (laneRec b (h k) k n l).pay → (laneRec b (h k') k' n l).pay →
      total (fun j => if ∃ i, i < n ∧ g i = j then laneNeed b (h j) j n l else 0) m ≤
        (b.base l).bal) :
    Clean b g (fun _ => n) m := by
  constructor
  · intro k k' l hk
    by_cases hl : Live g n k
    · by_cases hl' : Live g n k'
      · have hx := hcheck k k' l hk hl hl'
        rw [(hkeep k hl).laneRec, (hkeep k' hl').laneRec] at hx
        exact hx
      · simp [(inactive (b := b) hl' l).1, Flags.Conflict, Flags.Hits]
    · simp [(inactive (b := b) hl l).1, Flags.Conflict, Flags.Hits]
  · intro k k' l hk hp hp'
    have hl : Live g n k := by
      obtain ⟨⟨j, hj, hg, _⟩, _⟩ := hp
      exact ⟨j, hj, hg⟩
    have hl' : Live g n k' := by
      obtain ⟨⟨j, hj, hg, _⟩, _⟩ := hp'
      exact ⟨j, hj, hg⟩
    have bound := hbudget k k' l hk hl hl'
    rw [(hkeep k hl).laneRec, (hkeep k' hl').laneRec] at bound
    refine Int.le_trans (Int.le_of_eq (total_congr ?_)) (bound hp hp')
    intro j _
    split
    · exact ((hkeep j (by assumption)).need l).symm
    · exact (inactive (by assumption) l).2

/-- The stored receipt of a kept group is the receipt of the current assignment. -/
theorem kept_receipts {b : Batch Rcpt} {g : Nat → Nat} {h : Nat → Nat → Nat} {n i : Nat}
    (hkeep : ∀ k, Live g n k → SameMembers (h k) g k n) (hi : i < n) :
    (b.tx i).rcpt (laneState b (h (g i)) (g i) i) = laneRcpt b g i := by
  rw [(hkeep (g i) ⟨i, hi, rfl⟩).laneState (Nat.le_of_lt hi)]
  rfl

/-- Number of groups among the first `n` transactions: the positions that are the first of their
group. -/
def groupCount (g : Nat → Nat) : Nat → Nat
  | 0 => 0
  | n + 1 => groupCount g n + if ∀ j, j < n → g j ≠ g n then 1 else 0

theorem groupCount_le (g : Nat → Nat) : ∀ n, groupCount g n ≤ n
  | 0 => Nat.le_refl 0
  | n + 1 => by
    have h := groupCount_le g n
    simp only [groupCount]
    split <;> omega

theorem groupCount_pos (g : Nat → Nat) : ∀ {n : Nat}, 0 < n → 0 < groupCount g n
  | 1, _ => by simp [groupCount]
  | n + 2, _ => by
    have h := groupCount_pos g (Nat.succ_pos n)
    simp only [groupCount] at h ⊢
    omega

/-- `g'` puts together what `g` put together. -/
def Coarser (g g' : Nat → Nat) (n : Nat) : Prop :=
  ∀ i j, i < n → j < n → g i = g j → g' i = g' j

/-- `g'` puts two transactions together that `g` kept apart. -/
def Merges (g g' : Nat → Nat) (n : Nat) : Prop :=
  ∃ i j, i < n ∧ j < n ∧ g i ≠ g j ∧ g' i = g' j

theorem Coarser.anti {g g' : Nat → Nat} {m n : Nat} (h : Coarser g g' n) (hmn : m ≤ n) :
    Coarser g g' m :=
  fun i j hi hj => h i j (Nat.lt_of_lt_of_le hi hmn) (Nat.lt_of_lt_of_le hj hmn)

theorem groupCount_le_of_coarser {g g' : Nat → Nat} :
    ∀ {n : Nat}, Coarser g g' n → groupCount g' n ≤ groupCount g n
  | 0, _ => Nat.le_refl 0
  | n + 1, h => by
    have ih := groupCount_le_of_coarser (h.anti (Nat.le_succ n))
    simp only [groupCount]
    by_cases h' : ∀ j, j < n → g' j ≠ g' n
    · have hg : ∀ j, j < n → g j ≠ g n := fun j hj he =>
        h' j hj (h j n (Nat.lt_succ_of_lt hj) (Nat.lt_succ_self n) he)
      rw [ite_eq_left h', ite_eq_left hg]
      omega
    · rw [ite_eq_right h']
      omega

/-- Merging two groups lowers the number of groups. -/
theorem groupCount_lt_of_merges {g g' : Nat → Nat} :
    ∀ {n : Nat}, Coarser g g' n → Merges g g' n → groupCount g' n < groupCount g n
  | 0, _, ⟨_, _, hi, _⟩ => absurd hi (Nat.not_lt_zero _)
  | n + 1, h, ⟨a, c, ha, hc, hne, he⟩ => by
    have hs := h.anti (Nat.le_succ n)
    by_cases hin : Merges g g' n
    · have ih := groupCount_lt_of_merges hs hin
      have hle : (if ∀ j, j < n → g' j ≠ g' n then 1 else 0) ≤
          if ∀ j, j < n → g j ≠ g n then 1 else 0 := by
        by_cases h' : ∀ j, j < n → g' j ≠ g' n
        · have hg : ∀ j, j < n → g j ≠ g n := fun j hj he =>
            h' j hj (h j n (Nat.lt_succ_of_lt hj) (Nat.lt_succ_self n) he)
          rw [ite_eq_left h', ite_eq_left hg]
          exact Nat.le_refl 1
        · rw [ite_eq_right h']
          exact Nat.zero_le _
      simp only [groupCount]
      omega
    · -- One of the two is the last position; name the other one `x`.
      obtain ⟨x, hx, hxn, hxe⟩ : ∃ x, x < n ∧ g x ≠ g n ∧ g' x = g' n := by
        by_cases ha' : a = n
        · subst ha'
          have hc' : c ≠ a := fun e => hne (e ▸ rfl)
          exact ⟨c, by omega, Ne.symm hne, he.symm⟩
        · by_cases hc' : c = n
          · subst hc'
            exact ⟨a, by omega, hne, he⟩
          · exact absurd ⟨a, c, by omega, by omega, hne, he⟩ hin
      have hfirst : ∀ j, j < n → g j ≠ g n := fun j hj hjn =>
        hin ⟨x, j, hx, hj, fun e => hxn (e.trans hjn),
          hxe.trans (h j n (Nat.lt_succ_of_lt hj) (Nat.lt_succ_self n) hjn).symm⟩
      have hmerged : ¬ ∀ j, j < n → g' j ≠ g' n := fun h' => h' x hx hxe
      have ih := groupCount_le_of_coarser hs
      simp only [groupCount]
      rw [ite_eq_left hfirst, ite_eq_right hmerged]
      omega

/-- After `m` failing rounds at least `m` groups are gone. -/
theorem failing_rounds_count {g : Nat → Nat → Nat} {n : Nat} :
    ∀ m, (∀ r, r < m → Coarser (g r) (g (r + 1)) n ∧ Merges (g r) (g (r + 1)) n) →
      groupCount (g m) n + m ≤ groupCount (g 0) n
  | 0, _ => Nat.le_refl _
  | m + 1, h => by
    have ih := failing_rounds_count m fun r hr => h r (Nat.lt_succ_of_lt hr)
    have hm := h m (Nat.lt_succ_self m)
    have := groupCount_lt_of_merges hm.1 hm.2
    omega

/-- **Bound on the rounds.** `g r` is the grouping of round `r`. When each of the rounds
`0 .. m - 1` failed and merged two groups, `m` is smaller than the number of groups at the start,
and so smaller than the number of transactions. -/
theorem failing_rounds_le {g : Nat → Nat → Nat} {n m : Nat} (hn : 0 < n)
    (h : ∀ r, r < m → Coarser (g r) (g (r + 1)) n ∧ Merges (g r) (g (r + 1)) n) :
    m < groupCount (g 0) n ∧ m < n := by
  have h1 := failing_rounds_count m h
  have h2 := groupCount_pos (g m) hn
  have h3 := groupCount_le (g 0) n
  omega

/-- **Refusal.** Group `k` has records for the first `c k` positions, and `i` is covered by the
records of every group. That is the case when `i` is the smallest position where a group
stopped. If no records conflict, transaction `i` behaves as in sequential execution, so an
unsupported transaction in the lane is unsupported in block order. -/
theorem refusal_true {b : Batch Rcpt} (hb : b.Frame) {g c : Nat → Nat} {i m : Nat}
    (hc : Clean b g c m) (hi : i < b.size) (hcover : ∀ k, i < c k)
    (hn : ∀ k, c k ≤ b.size) (hm : ∀ j, j ≤ i → g j < m) :
    laneRcpt b g i = seqRcpt b i := by
  have hs := (hc.separate hb hn).anti (c' := fun _ => i + 1) hcover
  have hu : Unseen b g (fun _ _ => 0) (i + 1) := fun _ _ _ _ _ => rfl
  rw [laneRcpt_eq_paidRcpt hb hi (fun j hj => hm j (Nat.le_of_lt_succ hj)) hs hu
    (Nat.lt_succ_self i), paidState_zero]
  rfl

end GpuEvm
