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

variable {Loc Val Rcpt : Type}

/-- Id `k` has the same members among the first `n` transactions under both assignments. -/
def SameMembers (g g' : Nat → Nat) (k n : Nat) : Prop :=
  ∀ j, j < n → (g j = k ↔ g' j = k)

theorem SameMembers.symm {g g' : Nat → Nat} {k n : Nat} (h : SameMembers g g' k n) :
    SameMembers g' g k n :=
  fun j hj => (h j hj).symm

/-- A lane at a position up to `n` is the same under both assignments. -/
theorem SameMembers.laneState {b : Batch Loc Val Rcpt} {g g' : Nat → Nat} {k n i : Nat}
    (h : SameMembers g g' k n) (hi : i ≤ n) : laneState b g k i = GpuEvm.laneState b g' k i :=
  laneState_congr fun j hj => h j (Nat.lt_of_lt_of_le hj hi)

private theorem laneObs_of_same {b : Batch Loc Val Rcpt} {g g' : Nat → Nat} {k n : Nat} {l : Loc}
    (h : SameMembers g g' k n) (ho : laneObs b g k n l) : laneObs b g' k n l := by
  obtain ⟨j, hj, hg, ho⟩ := ho
  exact ⟨j, hj, (h j hj).mp hg, h.laneState (Nat.le_of_lt hj) ▸ ho⟩

private theorem laneWr_of_same {b : Batch Loc Val Rcpt} {g g' : Nat → Nat} {k n : Nat} {l : Loc}
    (h : SameMembers g g' k n) (hw : laneWr b g k n l) : laneWr b g' k n l := by
  obtain ⟨j, hj, hg, hw⟩ := hw
  exact ⟨j, hj, (h j hj).mp hg, h.laneState (Nat.le_of_lt hj) ▸ hw⟩

private theorem laneCr_of_same {b : Batch Loc Val Rcpt} {g g' : Nat → Nat} {k n : Nat} {l : Loc}
    (h : SameMembers g g' k n) (hc : laneCr b g k n l) : laneCr b g' k n l := by
  obtain ⟨j, hj, hg, hc⟩ := hc
  exact ⟨j, hj, (h j hj).mp hg, h.laneState (Nat.le_of_lt hj) ▸ hc⟩

/-- The record of a group depends only on its members. -/
theorem SameMembers.laneRec {b : Batch Loc Val Rcpt} {g g' : Nat → Nat} {k n : Nat}
    (h : SameMembers g g' k n) (l : Loc) : laneRec b g k n l = GpuEvm.laneRec b g' k n l := by
  have ho : laneObs b g k n l = laneObs b g' k n l :=
    propext ⟨laneObs_of_same h, laneObs_of_same h.symm⟩
  have hw : laneWr b g k n l = laneWr b g' k n l :=
    propext ⟨laneWr_of_same h, laneWr_of_same h.symm⟩
  have hc : laneCr b g k n l = laneCr b g' k n l :=
    propext ⟨laneCr_of_same h, laneCr_of_same h.symm⟩
  simp only [GpuEvm.laneRec, ho, hw, hc]

/-- Id `k` has a member. Ids of replaced groups are dead: no transaction carries them. -/
def Live (g : Nat → Nat) (n k : Nat) : Prop := ∃ i, i < n ∧ g i = k

theorem Conflict.live {b : Batch Loc Val Rcpt} {g c : Nat → Nat} {k k' : Nat} {l : Loc} {n : Nat}
    (hc : ∀ k, c k ≤ n) (h : Conflict b g c k k' l) : Live g n k ∧ Live g n k' := by
  have live : ∀ {k : Nat}, (laneRec b g k (c k) l).obs ∨ (laneRec b g k (c k) l).add ∨
      (laneRec b g k (c k) l).write → Live g n k := by
    rintro k ((⟨j, hj, hg, _⟩ | ⟨j, hj, hg, _⟩) | ⟨⟨j, hj, hg, _⟩, _⟩ |
      (⟨j, hj, hg, _⟩ | ⟨⟨j, hj, hg, _⟩, _⟩)) <;>
    exact ⟨j, Nat.lt_of_lt_of_le hj (hc k), hg⟩
  rcases h with ⟨hw, ho | ha⟩ | ⟨hw, ho | ha⟩ | ⟨ha, ho⟩ | ⟨ha, ho⟩
  · exact ⟨live (Or.inr (Or.inr hw)), live (Or.inl ho)⟩
  · exact ⟨live (Or.inr (Or.inr hw)), live (Or.inr (Or.inl ha))⟩
  · exact ⟨live (Or.inl ho), live (Or.inr (Or.inr hw))⟩
  · exact ⟨live (Or.inr (Or.inl ha)), live (Or.inr (Or.inr hw))⟩
  · exact ⟨live (Or.inr (Or.inl ha)), live (Or.inl ho)⟩
  · exact ⟨live (Or.inl ho), live (Or.inr (Or.inl ha))⟩

/-- **Kept records.** `h k` is the assignment under which group `k` ran last. If its members did
not change since then and the check over the stored records of the live groups finds nothing,
the current assignment `g` is clean, and `grouped_eq_sequential` applies. -/
theorem kept_records_clean {b : Batch Loc Val Rcpt} {g : Nat → Nat} {h : Nat → Nat → Nat} {n : Nat}
    (hkeep : ∀ k, Live g n k → SameMembers (h k) g k n)
    (hcheck : ∀ k k' l, k ≠ k' → Live g n k → Live g n k' →
      ¬ (laneRec b (h k) k n l).Conflict (laneRec b (h k') k' n l)) :
    Clean b g fun _ => n := by
  intro k k' l hk hc
  obtain ⟨hl, hl'⟩ := hc.live fun _ => Nat.le_refl n
  have hx := hcheck k k' l hk hl hl'
  rw [(hkeep k hl).laneRec, (hkeep k' hl').laneRec] at hx
  exact hx hc

/-- The stored receipt of a kept group is the receipt of the current assignment. -/
theorem kept_receipts {b : Batch Loc Val Rcpt} {g : Nat → Nat} {h : Nat → Nat → Nat} {n i : Nat}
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
theorem refusal_true [Credit Val] {b : Batch Loc Val Rcpt} (hb : b.Frame) {g c : Nat → Nat} {i : Nat}
    (hc : Clean b g c) (hi : i < b.size) (hcover : ∀ k, i < c k) :
    laneRcpt b g i = seqRcpt b i :=
  laneRcpt_eq_seqRcpt hb hi (hc.separate.anti (c' := fun _ => i + 1) hcover) (Nat.lt_succ_self i)

end GpuEvm
