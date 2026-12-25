import GpuEvm.Model

/-!
# Records and conflicts

Conflicts follow rules 3, 10, 11 and 13 of DESIGN.md. BAL stands for every exact observation, of a
balance, of code or of a slot, and WRITE for the written flag of such a record:

|       | BAL | WRITE | SPEND | PAY | ADD |
| ----- | --- | ----- | ----- | --- | --- |
| BAL   |     | x     | x     | x   | x   |
| WRITE | x   | x     | x     | x   | x   |
| SPEND | x   | x     | x     | x   |     |
| PAY   | x   | x     | x     | (1) |     |
| ADD   | x   | x     |       |     |     |

(1) Several groups may pay out from one account while what they need together is at most its base
balance (`Clean.budget`).

Rule 12 has no row of its own. A question whether an account is empty is an exact observation of
its code, a deletion is a write of its code. `Lives` in `Schedule.lean` is the argument that nothing
else can make an account empty.

`c k` is the number of block positions that the records of group `k` cover. After a complete round
it is the batch size for every group. A group that stops at an unsupported transaction covers the
positions up to that transaction.
-/

namespace GpuEvm

variable {Rcpt : Type}

/-- The kind of the record that one group emits for one location. -/
structure Flags where
  /-- Exact observation (`GE_ACC_BAL`, `GE_ACC_CODE`, or a slot record). -/
  obs : Prop
  /-- The sticky written flag of an observed location (`GE_ACC_WRITE`, `GE_ACC_CODE_WRITE`). -/
  write : Prop
  /-- The group owns the account and compared its balance at most (`GE_ACC_SPEND`). -/
  spend : Prop
  /-- The group compared the balance and moved it, the nonce is untouched (`GE_ACC_PAY`). -/
  pay : Prop
  /-- Blind credit (`GE_ACC_ADD`). -/
  add : Prop

/-- What `a` did disturbs `b`. -/
def Flags.Hits (a b : Flags) : Prop :=
  (a.write ∧ (b.obs ∨ b.spend ∨ b.pay ∨ b.add)) ∨ (a.spend ∧ (b.obs ∨ b.spend ∨ b.pay)) ∨
    ((a.pay ∨ a.add) ∧ b.obs)

/-- The table above. -/
def Flags.Conflict (a b : Flags) : Prop := a.Hits b ∨ b.Hits a

/-- The record of group `k` for location `l` over the first `n` positions. A group has one kind of
record per location: an exact observation makes it ordinary, with the written flag when any
transaction changed the location in any way; otherwise a touched nonce makes it SPEND, a question
makes it PAY, and only credits make it ADD. -/
def laneRec (b : Batch Rcpt) (g : Nat → Nat) (k n : Nat) (l : Loc) : Flags where
  obs := laneObs b g k n l
  write := laneObs b g k n l ∧ (laneWr b g k n l ∨ laneMv b g k n l)
  spend := laneOwn b g k n l ∧ ¬ laneObs b g k n l
  pay := lanePay b g k n l ∧ ¬ laneObs b g k n l ∧ ¬ laneOwn b g k n l
  add := laneMv b g k n l ∧ ¬ laneObs b g k n l ∧ ¬ laneOwn b g k n l ∧ ¬ lanePay b g k n l

/-- What the groups with ids below `m` need of the base balance of `l` together. -/
def needs (b : Batch Rcpt) (g c : Nat → Nat) (m : Nat) (l : Loc) : Int :=
  total (fun k => laneNeed b g k (c k) l) m

/-- A clean round of groups with ids below `m`. -/
structure Clean (b : Batch Rcpt) (g c : Nat → Nat) (m : Nat) : Prop where
  /-- No records of two groups conflict. -/
  pairs : ∀ k k' l, k ≠ k' → ¬ (laneRec b g k (c k) l).Conflict (laneRec b g k' (c k') l)
  /-- An account from which several groups pay out has enough for all of them. -/
  budget : ∀ k k' l, k ≠ k' → (laneRec b g k (c k) l).pay → (laneRec b g k' (c k') l).pay →
    needs b g c m l ≤ (b.base l).bal

/-! ## What the lanes do to one balance -/

section Lane
variable {b : Batch Rcpt} {g : Nat → Nat} {k i n : Nat} {l : Loc}

theorem laneNeed_nonneg : 0 ≤ laneNeed b g k i l := by
  induction i with
  | zero => exact Int.le_refl 0
  | succ i ih =>
    simp only [laneNeed]
    split <;> omega

theorem laneNeed_le_succ : laneNeed b g k i l ≤ laneNeed b g k (i + 1) l := by
  simp only [laneNeed]
  split <;> omega

theorem laneNeed_mono (h : i ≤ n) : laneNeed b g k i l ≤ laneNeed b g k n l := by
  induction h with
  | refl => exact Int.le_refl _
  | step _ ih => exact Int.le_trans ih laneNeed_le_succ

/-- `R` covers every question of the group. -/
theorem laneNeed_covers (hi : i < n) (hg : g i = k) {y : Int}
    (hy : (b.tx i).low (laneState b g k i) l = some y) :
    (b.base l).bal - y ≤ laneNeed b g k n l := by
  refine Int.le_trans ?_ (laneNeed_mono hi)
  simp only [laneNeed, hg, ite_eq_left, hy]
  omega

/-- One group never needs more than the base balance: its answers were true in its own lane. -/
theorem laneNeed_le_base (hb : b.Frame) (hi : i ≤ b.size) :
    laneNeed b g k i l ≤ (b.base l).bal := by
  induction i with
  | zero => exact hb.base l
  | succ i ih =>
    have ih := ih (by omega)
    simp only [laneNeed]
    split
    · exact ih
    · rename_i y hy
      split at hy
      · have := (hb.tx i (by omega)).low_nonneg hy
        omega
      · cases hy

/-- A group without a marked question needs nothing. -/
theorem laneNeed_eq_zero (h : ¬ lanePay b g k i l) : laneNeed b g k i l = 0 := by
  induction i with
  | zero => rfl
  | succ i ih =>
    have ih := ih fun h' => h (h'.mono (Nat.le_succ i))
    simp only [laneNeed]
    split
    · exact ih
    · rename_i y hy
      split at hy
      · rename_i hg
        exact absurd ⟨i, Nat.lt_succ_self i, hg, y, hy⟩ h
      · cases hy

theorem laneSum_succ_of_eq (h : g i = k) :
    laneSum b g k (i + 1) l = laneSum b g k i l + (b.tx i).mv (laneState b g k i) l := by
  simp [laneSum, total, h]

theorem laneSum_succ_of_ne (h : g i ≠ k) : laneSum b g k (i + 1) l = laneSum b g k i l := by
  simp [laneSum, total, h]

/-- A group that did not write a location left the base value plus its credits and debits. This is
the `value` of an ADD or PAY record: final minus base. -/
theorem laneState_moves (hb : b.Frame) (hi : i ≤ b.size) (h : ¬ laneWr b g k i l) :
    laneState b g k i l = (b.base l).move (laneSum b g k i l) := by
  induction i with
  | zero => exact (Cell.move_zero _).symm
  | succ i ih =>
    have ih := ih (by omega) fun hw => h (hw.mono (Nat.le_succ i))
    have hx := hb.tx i (by omega)
    by_cases hg : g i = k
    · rw [laneState_succ_of_eq hg, laneSum_succ_of_eq hg]
      by_cases hf : (b.tx i).obs (laneState b g k i) l ∨ (b.tx i).own (laneState b g k i) l
      · rw [hx.unwritten hf fun hw => h ⟨i, Nat.lt_succ_self i, hg, hw⟩, hx.mv_fixed hf,
          Int.add_zero, ih]
      · rw [hx.free_self hb.base (laneState_funded hb (by omega)) hf, ih, Cell.move_move]
    · rw [laneState_succ_of_ne hg, laneSum_succ_of_ne hg, ih]

/-- At no transaction boundary has the group taken away more than `R`. -/
theorem outflow_le_need (hb : b.Frame) (hi : i ≤ b.size) (h : ¬ laneWr b g k i l) :
    -laneSum b g k i l ≤ laneNeed b g k i l := by
  induction i with
  | zero => exact Int.le_refl 0
  | succ i ih =>
    have hw : ¬ laneWr b g k i l := fun hw => h (hw.mono (Nat.le_succ i))
    have ih := ih (by omega) hw
    have hx := hb.tx i (by omega)
    have hs : laneNeed b g k i l ≤ laneNeed b g k (i + 1) l := laneNeed_le_succ
    by_cases hg : g i = k
    · rw [laneSum_succ_of_eq hg]
      by_cases hf : (b.tx i).obs (laneState b g k i) l ∨ (b.tx i).own (laneState b g k i) l
      · rw [hx.mv_fixed hf]
        omega
      · have hm : (laneState b g k i l).bal = (b.base l).bal + laneSum b g k i l := by
          rw [laneState_moves hb (by omega) hw]
          rfl
        have h0 : 0 ≤ laneNeed b g k (i + 1) l := laneNeed_nonneg
        rcases hx.spent hf with h2 | h2 | ⟨y, hl, h2⟩
        · omega
        · omega
        · have h1 := laneNeed_covers (n := i + 1) (Nat.lt_succ_self i) hg hl
          omega
    · rw [laneSum_succ_of_ne hg]
      omega

/-- A group that moved nothing has the sum 0. -/
theorem laneSum_eq_zero (h : ¬ laneMv b g k n l) : laneSum b g k n l = 0 :=
  total_zero fun j hj => by
    by_cases hg : g j = k
    · rw [ite_eq_left hg]
      exact Classical.byContradiction fun h' => h ⟨j, hj, hg, h'⟩
    · exact ite_eq_right hg

/-- What a group adds without a marked question never falls below 0: money that it takes away is its
own. -/
theorem laneSum_nonneg (hb : b.Frame) (hi : i ≤ b.size) (hw : ¬ laneWr b g k i l)
    (h : ¬ (lanePay b g k i l ∧ laneMv b g k i l)) : 0 ≤ laneSum b g k i l := by
  by_cases hv : laneMv b g k i l
  · have h1 := outflow_le_need hb hi hw
    rw [laneNeed_eq_zero fun hp => h ⟨hp, hv⟩] at h1
    omega
  · exact Int.le_of_eq (laneSum_eq_zero hv).symm

/-- A written location is observed or owned, also over a whole group. -/
theorem laneWr_fixed (hb : b.Frame) (hn : n ≤ b.size) (h : laneWr b g k n l) :
    laneObs b g k n l ∨ laneOwn b g k n l := by
  obtain ⟨j, hj, hg, hw⟩ := h
  exact ((hb.tx j (by omega)).wr_fixed hw).imp (fun h => ⟨j, hj, hg, h⟩) fun h => ⟨j, hj, hg, h⟩

end Lane

/-! ## What the other groups do to the balance that a lane sees -/

/-- What the transactions of other groups before position `i` add to the balance of `l`. -/
def foreign (b : Batch Rcpt) (g : Nat → Nat) (k i : Nat) (l : Loc) : Int :=
  total (fun j => if g j = k then 0 else (b.tx j).mv (laneState b g (g j) j) l) i

/-- Credits from outside before position `i`. -/
def outside (e : Nat → Loc → Nat) (i : Nat) (l : Loc) : Nat := sumTo (fun j => e j l) i

section Foreign
variable {b : Batch Rcpt} {g : Nat → Nat} {k i n m : Nat} {l : Loc}

theorem foreign_eq_sums (hm : ∀ j, j < i → g j < m) :
    foreign b g k i l = total (fun k' => if k' = k then 0 else laneSum b g k' i l) m := by
  rw [foreign, ← total_groups g _ hm]
  refine total_congr fun k' _ => ?_
  by_cases hkk : k' = k
  · subst hkk
    rw [ite_eq_left rfl]
    exact total_zero fun j _ => by split <;> simp_all
  · rw [ite_eq_right hkk]
    refine total_congr fun j _ => ?_
    by_cases hg : g j = k'
    · rw [ite_eq_left hg, ite_eq_left hg, hg, ite_eq_right hkk]
    · rw [ite_eq_right hg, ite_eq_right hg]

theorem foreign_zero (h : ∀ k', k' ≠ k → ¬ laneMv b g k' i l) : foreign b g k i l = 0 :=
  total_zero fun j hj => by
    by_cases hg : g j = k
    · exact ite_eq_left hg
    · rw [ite_eq_right hg]
      exact Classical.byContradiction fun hc => h (g j) hg ⟨j, hj, rfl, hc⟩

/-- Other groups only add when none of them pays out of the base balance. -/
theorem foreign_nonneg (hb : b.Frame) (hi : i ≤ b.size) (hm : ∀ j, j < i → g j < m)
    (hw : ∀ k', k' ≠ k → ¬ laneWr b g k' i l)
    (h : ∀ k', k' ≠ k → ¬ (lanePay b g k' i l ∧ laneMv b g k' i l)) : 0 ≤ foreign b g k i l := by
  rw [foreign_eq_sums hm]
  refine total_nonneg fun k' _ => ?_
  by_cases hkk : k' = k
  · exact Int.le_of_eq (ite_eq_left hkk).symm
  · rw [ite_eq_right hkk]
    exact laneSum_nonneg hb hi (hw k' hkk) (h k' hkk)

/-- One of the other groups, `p`, may move the balance in any way. -/
theorem foreign_ge_one {p : Nat} (hb : b.Frame) (hi : i ≤ b.size) (hm : ∀ j, j < i → g j < m)
    (hp : p < m) (hpk : p ≠ k) (hw : ∀ k', k' ≠ k → k' ≠ p → ¬ laneWr b g k' i l)
    (h : ∀ k', k' ≠ k → k' ≠ p → ¬ (lanePay b g k' i l ∧ laneMv b g k' i l)) :
    laneSum b g p i l ≤ foreign b g k i l := by
  rw [foreign_eq_sums hm, total_split hp, ite_eq_right hpk]
  have h0 : 0 ≤ total (fun i' => if i' = p then 0 else if i' = k then 0 else laneSum b g i' i l) m := by
    refine total_nonneg fun k' _ => ?_
    by_cases h1 : k' = p
    · exact Int.le_of_eq (ite_eq_left h1).symm
    · rw [ite_eq_right h1]
      by_cases h2 : k' = k
      · exact Int.le_of_eq (ite_eq_left h2).symm
      · rw [ite_eq_right h2]
        exact laneSum_nonneg hb hi (hw k' h2 h1) (h k' h2 h1)
  omega

/-- **Rule 13.** When the base balance covers what all groups need, the other groups leave group `k`
what it needs, at every moment. -/
theorem foreign_ge_of_budget (hb : b.Frame) (hn : n ≤ b.size) (hm : ∀ j, j < n → g j < m)
    (hi : i ≤ n) (hk : k < m) (hw : ∀ k', k' ≠ k → ¬ laneWr b g k' n l)
    (h : needs b g (fun _ => n) m l ≤ (b.base l).bal) :
    laneNeed b g k n l - (b.base l).bal ≤ foreign b g k i l := by
  rw [foreign_eq_sums fun j hj => hm j (by omega)]
  rw [needs, total_split hk] at h
  have hsum : 0 ≤ total (fun k' => (if k' = k then 0 else laneSum b g k' i l) +
      if k' = k then 0 else laneNeed b g k' n l) m := by
    refine total_nonneg fun k' _ => ?_
    by_cases hkk : k' = k
    · rw [ite_eq_left hkk, ite_eq_left hkk]
      exact Int.le_refl 0
    · rw [ite_eq_right hkk, ite_eq_right hkk]
      have h1 := outflow_le_need hb (g := g) (k := k') (l := l) (by omega : i ≤ b.size)
        fun h => hw k' hkk (h.mono hi)
      have h2 : laneNeed b g k' i l ≤ laneNeed b g k' n l := laneNeed_mono hi
      omega
  rw [total_add] at hsum
  omega

end Foreign

/-! ## Clean records separate the groups -/

/-- What the induction needs from a clean round. Unlike `Clean` it also holds for shorter prefixes
(`Separate.anti`): the kind of a record can change when it covers less. -/
structure Separate (b : Batch Rcpt) (g c : Nat → Nat) (m : Nat) : Prop where
  /-- Nobody else wrote what a group observed, owns or compared. -/
  written : ∀ k k' l, k ≠ k' →
    laneObs b g k (c k) l ∨ laneOwn b g k (c k) l ∨ lanePay b g k (c k) l → ¬ laneWr b g k' (c k') l
  /-- Nobody else moved an observed balance. -/
  obs : ∀ k k' l, k ≠ k' → laneObs b g k (c k) l → ¬ laneMv b g k' (c k') l
  /-- Nobody else paid out from an owned account. -/
  own : ∀ k k' l, k ≠ k' → laneOwn b g k (c k) l →
    ¬ (lanePay b g k' (c k') l ∧ laneMv b g k' (c k') l)
  /-- Several payers share the base balance. -/
  budget : ∀ k k' l, k ≠ k' → lanePay b g k (c k) l → lanePay b g k' (c k') l →
    laneMv b g k' (c k') l → needs b g c m l ≤ (b.base l).bal

/-- Records that cover less disturb less. -/
theorem Separate.anti {b : Batch Rcpt} {g c c' : Nat → Nat} {m : Nat} (h : Separate b g c m)
    (hc : ∀ k, c' k ≤ c k) : Separate b g c' m where
  written k k' l hk hm hw :=
    h.written k k' l hk (hm.imp (·.mono (hc k)) (·.imp (·.mono (hc k)) (·.mono (hc k))))
      (hw.mono (hc k'))
  obs k k' l hk ho hv := h.obs k k' l hk (ho.mono (hc k)) (hv.mono (hc k'))
  own k k' l hk ho hp := h.own k k' l hk (ho.mono (hc k)) ⟨hp.1.mono (hc k'), hp.2.mono (hc k')⟩
  budget k k' l hk hp hp' hv :=
    Int.le_trans (total_le fun k _ => laneNeed_mono (hc k))
      (h.budget k k' l hk (hp.mono (hc k)) (hp'.mono (hc k')) (hv.mono (hc k')))

/-- A clean round is a separated one. -/
theorem Clean.separate {b : Batch Rcpt} (hb : b.Frame) {g c : Nat → Nat} {m : Nat}
    (hn : ∀ k, c k ≤ b.size) (h : Clean b g c m) : Separate b g c m := by
  constructor
  case written =>
    intro k k' l hk hm hw
    have hc := h.pairs k k' l hk
    have hf := laneWr_fixed hb (hn k') hw
    simp only [Flags.Conflict, Flags.Hits, laneRec] at hc
    grind
  case obs =>
    intro k k' l hk ho hv
    have hc := h.pairs k k' l hk
    simp only [Flags.Conflict, Flags.Hits, laneRec] at hc
    grind
  case own =>
    intro k k' l hk ho hp
    have hc := h.pairs k k' l hk
    simp only [Flags.Conflict, Flags.Hits, laneRec] at hc
    grind
  case budget =>
    intro k k' l hk hp hp' hv
    have hc := h.pairs k k' l hk
    simp only [Flags.Conflict, Flags.Hits, laneRec] at hc
    refine h.budget k k' l hk ?_ ?_ <;> simp only [laneRec] <;> grind

end GpuEvm
