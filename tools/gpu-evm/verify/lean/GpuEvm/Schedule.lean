import GpuEvm.Records

/-!
# The schedule theorem

Every group runs alone from the base state. If the records of the groups do not conflict, then
every receipt and the committed state equal those of sequential execution in block order.

The proof goes through the block one transaction at a time. `Follows` says that block order holds
the value of a lane plus what the others added to it, `Lives` says that an account that is not
empty in a lane is not empty in block order. Both together make every transaction see its lane
state up to changes that it cannot notice (`Tx.Near`).

The theorem holds for block order with credits from outside (`paidState`), which is the coinbase
rule 5; `Coinbase.lean` spells that out.
-/

namespace GpuEvm

variable {Rcpt : Type}

/-- On every location that no other group wrote, block order holds the value of lane `k` plus
everything that the lane did not see. -/
def Follows (b : Batch Rcpt) (g : Nat → Nat) (e : Nat → Loc → Nat) (n i : Nat) : Prop :=
  ∀ k l, (∀ k', k' ≠ k → ¬ laneWr b g k' n l) →
    paidState b e i l = (laneState b g k i l).move (foreign b g k i l + outside e i l)

/-- **Rule 12.** An account that is not empty in a lane that read its code is not empty in block
order. -/
def Lives (b : Batch Rcpt) (g : Nat → Nat) (e : Nat → Loc → Nat) (n i : Nat) : Prop :=
  ∀ k a, laneObs b g k n (.code a) → Alive (laneState b g k i) a → Alive (paidState b e i) a

/-- Nobody observed a balance that receives credits from outside. -/
def Unseen (b : Batch Rcpt) (g : Nat → Nat) (e : Nat → Loc → Nat) (n : Nat) : Prop :=
  ∀ k l, laneObs b g k n l → ∀ j, j < n → e j l = 0

section Induction
variable {b : Batch Rcpt} {g : Nat → Nat} {e : Nat → Loc → Nat} {n i m : Nat}

/-- In block order the other groups leave at least the money that group `k` has added itself, so
its questions about its own money need no mark. -/
theorem Follows.floor (hb : b.Frame) (hn : n ≤ b.size) (hm : ∀ j, j < n → g j < m)
    (hs : Separate b g (fun _ => n) m) (h : Follows b g e n i) (hi : i < n) (l : Loc) :
    max 0 ((laneState b g (g i) i l).bal - (b.base l).bal) ≤ (paidState b e i l).bal := by
  have hin := Nat.le_of_lt hi
  have hib := Nat.le_trans hin hn
  have hm' : ∀ j, j < i → g j < m := fun j hj => hm j (by omega)
  have hT := paidState_funded hb (e := e) hib l
  have hB := hb.base l
  by_cases hfix : laneObs b g (g i) n l ∨ laneOwn b g (g i) n l
  · -- The group knows the balance or owns the account: the others only add.
    have hothers := fun k' hk => hs.written (g i) k' l (Ne.symm hk) (hfix.imp id Or.inl)
    have hf : 0 ≤ foreign b g (g i) i l := by
      refine foreign_nonneg hb hib hm' (fun k' hk h' => hothers k' hk (h'.mono hin))
        fun k' hk h' => ?_
      rcases hfix with ho | ho
      · exact hs.obs _ k' l (Ne.symm hk) ho (h'.2.mono hin)
      · exact hs.own _ k' l (Ne.symm hk) ho ⟨h'.1.mono hin, h'.2.mono hin⟩
    have hS := laneState_funded hb (g := g) (k := g i) hib l
    rw [h (g i) l hothers]
    simp only [Cell.move]
    omega
  · have hwk : ¬ laneWr b g (g i) n l := fun h' => hfix (laneWr_fixed hb hn h')
    have hS : (laneState b g (g i) i l).bal = (b.base l).bal + laneSum b g (g i) i l := by
      rw [laneState_moves hb hib fun h' => hwk (h'.mono hin)]
      rfl
    by_cases hpos : 0 < laneSum b g (g i) i l
    case neg => omega
    have hv : laneMv b g (g i) n l := Classical.byContradiction fun hv => by
      rw [laneSum_eq_zero fun h' => hv (h'.mono hin)] at hpos
      omega
    by_cases hw : ∃ w, w ≠ g i ∧ laneWr b g w n l
    · -- Another group owns the account. It never spends more than there was in its lane.
      obtain ⟨w, hwk', hw⟩ := hw
      have how := (laneWr_fixed hb hn hw).resolve_left fun ho => hs.obs w _ l hwk' ho hv
      have hothers := fun k' hk => hs.written w k' l (Ne.symm hk) (Or.inr (Or.inl how))
      have h1 := foreign_ge_one (k := w) (p := g i) hb hib hm' (hm i hi) (Ne.symm hwk')
        (fun k' hk _ h' => hothers k' hk (h'.mono hin))
        fun k' hk _ h' => hs.own w k' l (Ne.symm hk) how ⟨h'.1.mono hin, h'.2.mono hin⟩
      have h2 := laneState_funded hb (g := g) (k := w) hib l
      rw [h w l hothers]
      simp only [Cell.move]
      omega
    · -- Nobody owns the account: the others take at most the base balance.
      have hothers := fun k' hk h' => hw ⟨k', hk, h'⟩
      have hf : -(b.base l).bal ≤ foreign b g (g i) i l := by
        by_cases hbud : ∃ p p', p ≠ p' ∧ lanePay b g p n l ∧ lanePay b g p' n l ∧ laneMv b g p' n l
        · obtain ⟨p, p', hpp, hp, hp', hv'⟩ := hbud
          have h1 := foreign_ge_of_budget hb hn hm hin (hm i hi) hothers
            (hs.budget p p' l hpp hp hp' hv')
          have h2 : 0 ≤ laneNeed b g (g i) n l := laneNeed_nonneg
          omega
        · by_cases hp : ∃ p, p ≠ g i ∧ lanePay b g p n l ∧ laneMv b g p n l
          · obtain ⟨p, hpk, hp, hv'⟩ := hp
            have hpm : p < m := by
              obtain ⟨j, hj, hg, _⟩ := hp
              exact hg ▸ hm j hj
            have h1 := foreign_ge_one (k := g i) hb hib hm' hpm hpk
              (fun k' hk _ h' => hothers k' hk (h'.mono hin)) fun k' _ hkp h' =>
                hbud ⟨p, k', Ne.symm hkp, hp, h'.1.mono hin, h'.2.mono hin⟩
            have h2 := outflow_le_need hb hib fun h' => hothers p hpk (h'.mono hin)
            have h3 : laneNeed b g p i l ≤ (b.base l).bal := laneNeed_le_base hb hib
            omega
          · have h1 := foreign_nonneg hb hib hm' (fun k' hk h' => hothers k' hk (h'.mono hin))
              fun k' hk h' => hp ⟨k', hk, h'.1.mono hin, h'.2.mono hin⟩
            omega
      rw [h (g i) l hothers, laneState_moves hb hib fun h' => hwk (h'.mono hin)]
      simp only [Cell.move]
      omega

/-- Transaction `i` finds in block order what it found in its lane, up to changes that it cannot
notice. -/
theorem Follows.near (hb : b.Frame) (hn : n ≤ b.size) (hm : ∀ j, j < n → g j < m)
    (hs : Separate b g (fun _ => n) m) (hu : Unseen b g e n) (h : Follows b g e n i)
    (hl : Lives b g e n i) (hi : i < n) :
    (b.tx i).Near (laneState b g (g i) i)
      (fun l => foreign b g (g i) i l + outside e i l) (paidState b e i) where
  obs l ho := by
    have ho' : laneObs b g (g i) n l := ⟨i, hi, rfl, ho⟩
    have h1 : foreign b g (g i) i l = 0 := foreign_zero fun k' hk hv =>
      hs.obs _ k' l (Ne.symm hk) ho' (hv.mono (Nat.le_of_lt hi))
    have h2 : outside e i l = 0 := sumTo_zero fun j hj => hu _ l ho' j (Nat.lt_trans hj hi)
    simp only [h1, h2]
    rfl
  own l ho := by
    have ho' : laneOwn b g (g i) n l := ⟨i, hi, rfl, ho⟩
    have hin := Nat.le_of_lt hi
    have h1 : 0 ≤ foreign b g (g i) i l := foreign_nonneg hb (by omega) (fun j hj => hm j (by omega))
      (fun k' hk h' => hs.written _ k' l (Ne.symm hk) (Or.inr (Or.inl ho')) (h'.mono hin))
      fun k' hk h' => hs.own _ k' l (Ne.symm hk) ho' ⟨h'.1.mono hin, h'.2.mono hin⟩
    omega
  low l y hy := by
    have hp : lanePay b g (g i) n l := ⟨i, hi, rfl, y, hy⟩
    have hy0 := (hb.tx i (by omega)).low_nonneg hy
    have hin := Nat.le_of_lt hi
    have hothers := fun k' hk => hs.written (g i) k' l (Ne.symm hk) (Or.inr (Or.inr hp))
    by_cases hex : ∃ k', k' ≠ g i ∧ lanePay b g k' n l ∧ laneMv b g k' n l
    · obtain ⟨k', hk, hp', hv'⟩ := hex
      have h1 := foreign_ge_of_budget hb hn hm hin (hm i hi) hothers
        (hs.budget _ k' l (Ne.symm hk) hp hp' hv')
      have h2 := laneNeed_covers hi rfl hy
      omega
    · have h1 : 0 ≤ foreign b g (g i) i l := foreign_nonneg hb (by omega)
        (fun j hj => hm j (by omega)) (fun k' hk h' => hothers k' hk (h'.mono hin))
        fun k' hk h' => hex ⟨k', hk, h'.1.mono hin, h'.2.mono hin⟩
      omega
  moved l hl' := h (g i) l fun k' hk => hs.written _ k' l (Ne.symm hk) <|
    hl'.imp (fun h => ⟨i, hi, rfl, h⟩) (·.imp (fun h => ⟨i, hi, rfl, h⟩) fun h => ⟨i, hi, rfl, h⟩)
  floor l := Int.le_trans ((hb.tx i (by omega)).floor_le _ l) (h.floor hb hn hm hs hi l)
  alive a ha := hl (g i) a ⟨i, hi, rfl, (hb.tx i (by omega)).asked_code ha⟩
  funded := paidState_funded hb (by omega)

theorem marked_of_fixed {x : Tx Rcpt} {s : State} {l : Loc} (h : x.obs s l ∨ x.own s l) :
    x.Marked s l :=
  h.imp id Or.inl

theorem Follows.step (hb : b.Frame) (hn : n ≤ b.size) (h : Follows b g e n i)
    (hnear : (b.tx i).Near (laneState b g (g i) i)
      (fun l => foreign b g (g i) i l + outside e i l) (paidState b e i)) (hi : i < n) :
    Follows b g e n (i + 1) := by
  intro k l hl
  have hx := hb.tx i (by omega)
  have ht := h k l hl
  have ho : outside e (i + 1) l = outside e i l + e i l := rfl
  change ((b.tx i).post (paidState b e i) l).move (e i l) = _
  by_cases hk : g i = k
  · subst hk
    have hf : foreign b g (g i) (i + 1) l = foreign b g (g i) i l := by simp [foreign, total]
    rw [laneState_succ_of_eq rfl, hf, ho]
    by_cases hmk : (b.tx i).Marked (laneState b g (g i) i) l
    · rw [hx.marked hnear l hmk, Cell.move_move]
      congr 1
      omega
    · have hnf := fun h' => hmk (marked_of_fixed h')
      rw [hx.free hnear l hnf, hx.free_self hb.base (laneState_funded hb (by omega)) hnf, ht,
        Cell.move_move, Cell.move_move, Cell.move_move]
      congr 1
      omega
  · have hf : foreign b g k (i + 1) l =
        foreign b g k i l + (b.tx i).mv (laneState b g (g i) i) l := by
      simp [foreign, total, hk]
    have hw : ¬ (b.tx i).wr (laneState b g (g i) i) l := fun h' => hl (g i) hk ⟨i, hi, rfl, h'⟩
    have hp : (b.tx i).post (paidState b e i) l =
        (paidState b e i l).move ((b.tx i).mv (laneState b g (g i) i) l) := by
      by_cases hfix : (b.tx i).obs (laneState b g (g i) i) l ∨ (b.tx i).own (laneState b g (g i) i) l
      · have hmk := marked_of_fixed hfix
        rw [hx.marked hnear l hmk, hx.unwritten hfix hw, hx.mv_fixed hfix, Cell.move_zero,
          hnear.moved l hmk]
      · exact hx.free hnear l hfix
    rw [laneState_succ_of_ne hk, hp, ht, hf, ho, Cell.move_move, Cell.move_move]
    congr 1
    omega

theorem Lives.step (hb : b.Frame) (hn : n ≤ b.size) (hs : Separate b g (fun _ => n) m)
    (h : Follows b g e n i) (h' : Follows b g e n (i + 1)) (hl : Lives b g e n i)
    (hnear : (b.tx i).Near (laneState b g (g i) i)
      (fun l => foreign b g (g i) i l + outside e i l) (paidState b e i)) (hi : i < n) :
    Lives b g e n (i + 1) := by
  intro k a hobs halive
  have hx := hb.tx i (by omega)
  have hcode : ∀ k', k' ≠ k → ¬ laneWr b g k' n (.code a) := fun k' hk =>
    hs.written k k' _ (Ne.symm hk) (Or.inl hobs)
  -- The code is the same in the lane and in block order.
  have hw : (paidState b e i (.code a)).word = (laneState b g k i (.code a)).word := by
    rw [h k _ hcode]
    rfl
  have hw' : (paidState b e (i + 1) (.code a)).word = (laneState b g k (i + 1) (.code a)).word := by
    rw [h' k _ hcode]
    rfl
  by_cases h0 : (laneState b g k (i + 1) (.code a)).word = 0
  case neg => exact Or.inr (by rwa [hw'])
  have hused := halive.resolve_right (fun hne => hne h0)
  refine Or.inl ?_
  change (((b.tx i).post (paidState b e i) (.acct a)).move (e i (.acct a))).Used
  refine Cell.Used.move ?_ (Int.natCast_nonneg _)
  by_cases hk : g i = k
  · -- The transaction belongs to the lane.
    subst hk
    rw [laneState_succ_of_eq rfl] at hused h0
    by_cases hfix : (b.tx i).obs (laneState b g (g i) i) (.acct a) ∨
        (b.tx i).own (laneState b g (g i) i) (.acct a)
    · rw [hx.marked hnear _ (marked_of_fixed hfix)]
      exact hused.move (hfix.elim (fun ho => Int.le_of_eq (hnear.obs _ ho).symm) (hnear.own _))
    · rw [hx.free hnear _ hfix]
      rw [hx.free_self hb.base (laneState_funded hb (by omega)) hfix] at hused
      by_cases hneg : (b.tx i).mv (laneState b g (g i) i) (.acct a) < 0
      · obtain ⟨hc, hne⟩ := hx.payer_code hfix hneg
        rw [hx.unwritten (Or.inl hc) fun hw => hfix (hx.code_fixed hw)] at h0
        exact absurd h0 hne
      · by_cases hz : (b.tx i).mv (laneState b g (g i) i) (.acct a) = 0
        · rw [hz, Cell.move_zero] at hused ⊢
          refine (hl (g i) a hobs (Or.inl hused)).resolve_right fun h1 => ?_
          rw [hw] at h1
          refine hfix (hx.code_fixed (Classical.byContradiction fun hnw => ?_))
          by_cases hc : (b.tx i).obs (laneState b g (g i) i) (.code a) ∨
              (b.tx i).own (laneState b g (g i) i) (.code a)
          · rw [hx.unwritten hc hnw] at h0
            exact h1 h0
          · rw [hx.free_self hb.base (laneState_funded hb (by omega)) hc] at h0
            exact h1 h0
        · exact Cell.used_of_pos (hnear.funded _) (by omega)
  · -- The transaction belongs to another group.
    rw [laneState_succ_of_ne hk] at hused h0
    have hwc : ¬ (b.tx i).wr (laneState b g (g i) i) (.code a) := fun h1 =>
      hcode (g i) hk ⟨i, hi, rfl, h1⟩
    have h1 := (hl k a hobs (Or.inl hused)).resolve_right fun h1 => h1 (hw.trans h0)
    by_cases hfix : (b.tx i).obs (laneState b g (g i) i) (.acct a) ∨
        (b.tx i).own (laneState b g (g i) i) (.acct a)
    · have hmk := marked_of_fixed hfix
      have hf0 := hfix.elim (fun ho => Int.le_of_eq (hnear.obs _ ho).symm) (hnear.own _)
      rw [hx.marked hnear _ hmk]
      refine Classical.byContradiction fun hd => ?_
      have hd' : ¬ ((b.tx i).post (laneState b g (g i) i) (.acct a)).Used := fun h2 =>
        hd (h2.move hf0)
      have hfz := Int.le_antisymm (Int.not_lt.mp fun hpos =>
        hd (Cell.used_of_pos (hx.funded (laneState_funded hb (by omega)) _) hpos)) hf0
      rw [hnear.moved _ hmk] at h1
      rw [hfz, Cell.move_zero] at h1
      have hc := hx.drained h1 hd'
      have hcw : (laneState b g (g i) i (.code a)).word = 0 := by
        have h2 := hw.trans h0
        rwa [hnear.moved _ (Or.inl hc)] at h2
      have hpc := hx.unwritten (Or.inl hc) hwc
      refine hwc (hx.dead (Or.inl h1) ?_)
      rintro (h2 | h2)
      · exact hd' h2
      · rw [hpc] at h2
        exact h2 hcw
    · rw [hx.free hnear _ hfix]
      by_cases hneg : (b.tx i).mv (laneState b g (g i) i) (.acct a) < 0
      · obtain ⟨hc, hne⟩ := hx.payer_code hfix hneg
        have h2 := hw.trans h0
        rw [hnear.moved _ (Or.inl hc)] at h2
        exact absurd h2 hne
      · exact h1.move (Int.not_lt.mp hneg)

theorem follows_all (hb : b.Frame) (hn : n ≤ b.size) (hm : ∀ j, j < n → g j < m)
    (hs : Separate b g (fun _ => n) m) (hu : Unseen b g e n) :
    ∀ i, i ≤ n → Follows b g e n i ∧ Lives b g e n i
  | 0, _ => ⟨fun _ _ _ => (Cell.move_zero _).symm, fun _ _ _ h => h⟩
  | i + 1, hi => by
    obtain ⟨h1, h2⟩ := follows_all hb hn hm hs hu i (Nat.le_of_succ_le hi)
    have hnear := h1.near hb hn hm hs hu h2 hi
    have h3 := h1.step hb hn hnear hi
    exact ⟨h3, h2.step hb hn hs h1 h3 hnear hi⟩

/-- The receipt of transaction `i` is the receipt of block order when the records that cover the
first `n > i` positions are separated. -/
theorem laneRcpt_eq_paidRcpt (hb : b.Frame) (hn : n ≤ b.size) (hm : ∀ j, j < n → g j < m)
    (hs : Separate b g (fun _ => n) m) (hu : Unseen b g e n) (hi : i < n) :
    laneRcpt b g i = (b.tx i).rcpt (paidState b e i) := by
  obtain ⟨h1, h2⟩ := follows_all hb hn hm hs hu i (Nat.le_of_lt hi)
  exact ((hb.tx i (by omega)).rcpt_near (h1.near hb hn hm hs hu h2 hi)).symm

end Induction

/-! ## The committed state -/

section Commit
variable {b : Batch Rcpt} {g : Nat → Nat} {m : Nat}

open Classical in
/-- The sum of all ADD and PAY records for `l`, for group ids below `m`. -/
noncomputable def changes (b : Batch Rcpt) (g : Nat → Nat) (m : Nat) (l : Loc) : Int :=
  total (fun k => if (laneRec b g k b.size l).add ∨ (laneRec b g k b.size l).pay then
    laneSum b g k b.size l else 0) m

/-- What lane `k` did not see is the sum of the ADD and PAY records, when every other group that
moved the balance has such a record. -/
theorem foreign_eq_changes {k : Nat} {l : Loc} (hm : ∀ i, i < b.size → g i < m)
    (hk : ¬ ((laneRec b g k b.size l).add ∨ (laneRec b g k b.size l).pay))
    (ho : ∀ k', k' ≠ k → laneMv b g k' b.size l →
      (laneRec b g k' b.size l).add ∨ (laneRec b g k' b.size l).pay) :
    foreign b g k b.size l = changes b g m l := by
  rw [foreign_eq_sums hm, changes]
  refine total_congr fun k' _ => ?_
  by_cases hkk : k' = k
  · subst hkk
    rw [ite_eq_left rfl, ite_eq_right hk]
  · rw [ite_eq_right hkk]
    by_cases ha : (laneRec b g k' b.size l).add ∨ (laneRec b g k' b.size l).pay
    · rw [ite_eq_left ha]
    · rw [ite_eq_right ha]
      exact laneSum_eq_zero fun hc => ha (ho k' hkk hc)

/-- What the commit kernel leaves behind for groups with ids below `m`. -/
structure IsCommit (b : Batch Rcpt) (g : Nat → Nat) (m : Nat) (fin : State) : Prop where
  /-- WRITE stores the final value of its group. -/
  written : ∀ k l, (laneRec b g k b.size l).write → fin l = laneState b g k b.size l
  /-- SPEND stores the nonce and adds the change of its group, ADD and PAY add theirs. -/
  spent : ∀ k l, (laneRec b g k b.size l).spend →
    fin l = (laneState b g k b.size l).move (changes b g m l)
  /-- Every other location receives the changes. -/
  other : ∀ l, (∀ k, ¬ (laneRec b g k b.size l).write ∧ ¬ (laneRec b g k b.size l).spend) →
    fin l = (b.base l).move (changes b g m l)

/-- The committed state plus the credits from outside is the state of block order. -/
theorem commit_eq_paidState (hb : b.Frame) (hm : ∀ i, i < b.size → g i < m)
    (hc : Clean b g (fun _ => b.size) m) {e : Nat → Loc → Nat} (hu : Unseen b g e b.size)
    {fin : State} (hf : IsCommit b g m fin) (l : Loc) :
    (fin l).move (outside e b.size l) = paidState b e b.size l := by
  have hn := Nat.le_refl b.size
  have hs := hc.separate hb fun _ => hn
  have hall := (follows_all hb hn hm hs hu b.size hn).1
  have hrec : ∀ k, laneMv b g k b.size l →
      ((laneRec b g k b.size l).add ∨ (laneRec b g k b.size l).pay) ∨
      (laneRec b g k b.size l).write ∨ (laneRec b g k b.size l).spend := by
    intro k hv
    simp only [laneRec]
    grind
  by_cases hw : ∃ k, (laneRec b g k b.size l).write
  · obtain ⟨k, hk⟩ := hw
    rw [hall k l fun k' hk' => hs.written k k' l (Ne.symm hk') (Or.inl hk.1), hf.written k l hk,
      foreign_zero fun k' hk' => hs.obs k k' l (Ne.symm hk') hk.1, Int.zero_add]
  · by_cases hsp : ∃ k, (laneRec b g k b.size l).spend
    · obtain ⟨k, hk⟩ := hsp
      have hx : ∀ k', k' ≠ k → laneMv b g k' b.size l →
          (laneRec b g k' b.size l).add ∨ (laneRec b g k' b.size l).pay := by
        intro k' hne hv
        refine (hrec k' hv).resolve_right fun h => ?_
        rcases h with h | h
        · exact hw ⟨k', h⟩
        · exact hc.pairs k' k l hne (Or.inl (Or.inr (Or.inl ⟨h, Or.inr (Or.inl hk)⟩)))
      rw [hall k l fun k' hk' => hs.written k k' l (Ne.symm hk') (Or.inr (Or.inl hk.1)),
        hf.spent k l hk, ← foreign_eq_changes hm (fun h => h.elim (·.2.2.1 hk.1) (·.2.2 hk.1)) hx,
        Cell.move_move]
    · have hq : ∀ k, ¬ (laneRec b g k b.size l).write ∧ ¬ (laneRec b g k b.size l).spend :=
        fun k => ⟨fun h => hw ⟨k, h⟩, fun h => hsp ⟨k, h⟩⟩
      -- Nobody owns the location. The lane of an id without members shows what happened.
      have hne : ∀ j, j < b.size → g j ≠ m := fun j hj => Nat.ne_of_lt (hm j hj)
      have hwr : ∀ k', k' ≠ m → ¬ laneWr b g k' b.size l := by
        intro k' _ h
        by_cases ho : laneObs b g k' b.size l
        · exact (hq k').1 ⟨ho, Or.inl h⟩
        · exact (hq k').2 ⟨(laneWr_fixed hb hn h).resolve_left ho, ho⟩
      have hma : ¬ ((laneRec b g m b.size l).add ∨ (laneRec b g m b.size l).pay) := by
        rintro (⟨⟨j, hj, hg, _⟩, _⟩ | ⟨⟨j, hj, hg, _⟩, _⟩) <;> exact hne j hj hg
      have hx : ∀ k', k' ≠ m → laneMv b g k' b.size l →
          (laneRec b g k' b.size l).add ∨ (laneRec b g k' b.size l).pay :=
        fun k' _ hv => (hrec k' hv).resolve_right fun h => h.elim (hq k').1 (hq k').2
      rw [hall m l hwr, hf.other l hq, laneState_empty hne, ← foreign_eq_changes hm hma hx,
        Cell.move_move]

/-- **Schedule theorem.** If no records conflict and every account with several payers has enough
for all of them, every receipt and the committed state equal those of sequential execution in
block order. -/
theorem grouped_eq_sequential (hb : b.Frame) (hm : ∀ i, i < b.size → g i < m)
    (hc : Clean b g (fun _ => b.size) m) :
    (∀ i, i < b.size → laneRcpt b g i = seqRcpt b i) ∧
    (∀ fin, IsCommit b g m fin → ∀ l, fin l = seqState b b.size l) := by
  have hn := Nat.le_refl b.size
  have hs := hc.separate hb fun _ => hn
  have hu : Unseen b g (fun _ _ => 0) b.size := fun _ _ _ _ _ => rfl
  refine ⟨fun i hi => ?_, fun fin hf l => ?_⟩
  · rw [laneRcpt_eq_paidRcpt hb hn hm hs hu hi, paidState_zero]
    rfl
  · have h := commit_eq_paidState hb hm hc hu hf l
    have h0 : outside (fun _ _ => 0) b.size l = 0 := sumTo_zero fun _ _ => rfl
    rw [h0, paidState_zero] at h
    rw [← h]
    exact (Cell.move_zero _).symm

/-- The serial mode needs no check: one group is sequential execution. -/
theorem single_group_eq_sequential {k : Nat} (h : ∀ i, i < b.size → g i = k) :
    (∀ i, i < b.size → laneRcpt b g i = seqRcpt b i) ∧
    laneState b g k b.size = seqState b b.size := by
  refine ⟨fun i hi => ?_, laneState_single h⟩
  unfold laneRcpt seqRcpt
  rw [h i hi, laneState_single fun j hj => h j (Nat.lt_trans hj hi)]

/-- **Schedule theorem for observed and written sets only** (rules 2 to 4). If no group's written
set, recorded while each group ran alone from the base state, meets another group's observed set,
then every receipt and the committed state equal those of sequential execution. -/
theorem grouped_eq_sequential_of_disjoint (hb : b.Frame) (hm : ∀ i, i < b.size → g i < m)
    (hz : ∀ i s l, i < b.size →
      ¬ (b.tx i).own s l ∧ (b.tx i).low s l = none ∧ (b.tx i).mv s l = 0)
    (hd : ∀ k k' l, k ≠ k' → laneWr b g k b.size l → ¬ laneObs b g k' b.size l) :
    (∀ i, i < b.size → laneRcpt b g i = seqRcpt b i) ∧
    (∀ fin : State,
      (∀ k l, laneWr b g k b.size l → fin l = laneState b g k b.size l) →
      (∀ l, (∀ k, ¬ laneWr b g k b.size l) → fin l = b.base l) →
      ∀ l, fin l = seqState b b.size l) := by
  have hv : ∀ k l, ¬ laneMv b g k b.size l := fun _ _ ⟨j, hj, _, h⟩ => h (hz j _ _ hj).2.2
  have hw : ∀ k l, ¬ laneOwn b g k b.size l := fun _ _ ⟨j, hj, _, h⟩ => (hz j _ _ hj).1 h
  have hp : ∀ k l, ¬ lanePay b g k b.size l := fun _ _ ⟨j, hj, _, y, h⟩ => by
    rw [(hz j _ _ hj).2.1] at h
    cases h
  have hc : Clean b g (fun _ => b.size) m := by
    refine ⟨fun k k' l hk h => ?_, fun k _ l _ h => absurd h.1 (hp k l)⟩
    have h1 := hd k k' l hk
    have h2 := hd k' k l (Ne.symm hk)
    have h3 := hv k l
    have h4 := hv k' l
    have h5 := hw k l
    have h6 := hw k' l
    have h7 := hp k l
    have h8 := hp k' l
    simp only [Flags.Conflict, Flags.Hits, laneRec] at h
    grind
  obtain ⟨h1, h2⟩ := grouped_eq_sequential hb hm hc
  refine ⟨h1, fun fin hf hb' => h2 fin ⟨fun k l h => ?_, fun k l h => absurd h.1 (hw k l), ?_⟩⟩
  · exact hf k l (h.2.resolve_right (hv k l))
  · intro l h
    have h0 : changes b g m l = 0 := total_zero fun k _ => ite_eq_right <| by
      rintro (h | h)
      · exact hv k l h.1
      · exact hp k l h.1
    rw [h0, Cell.move_zero]
    refine hb' l fun k hk => (h k).1 ⟨?_, Or.inl hk⟩
    exact (laneWr_fixed hb (Nat.le_refl _) hk).resolve_right (hw k l)

end Commit

end GpuEvm
