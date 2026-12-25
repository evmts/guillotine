import GpuEvm.Schedule

/-!
# Two rules that look right and are wrong

`final_value_rule_unsound`: comparing only the final value of a group with the base state misses
a write that a later transaction of the same group restores. The records must be sticky.

`refusal_needs_clean_round`: a group without conflicts of its own can still have run on stale
state when two other groups conflict. The engine may refuse a batch for an unsupported
transaction only after a round without any conflict.
-/

namespace GpuEvm.Counterexample

/-- Unbounded numbers accept credits. -/
instance natCredit : Credit Nat where
  add v a := v + a
  add_zero := Nat.add_zero
  add_add := Nat.add_assoc

/-- The unsound rule: a group counts as a writer of `l` only when its final value differs from
the base state. -/
def FinalClean (b : Batch Unit Nat Nat) (g : Nat → Nat) : Prop :=
  ∀ k k' l, k ≠ k' → laneState b g k b.size l ≠ b.base l →
    ¬ laneObs b g k' b.size l ∧ laneState b g k' b.size l = b.base l

/-- Sets the only slot to `v` and returns the old value. -/
def store (v : Nat) : Tx Unit Nat Nat where
  post _ _ := v
  rcpt s := s ()
  obs _ _ := True
  wr s _ := s () ≠ v
  cr _ _ := 0

/-- Returns the value of the only slot. -/
def load : Tx Unit Nat Nat where
  post s := s
  rcpt s := s ()
  obs _ _ := True
  wr _ _ := False
  cr _ _ := 0

theorem store_frame (v : Nat) : (store v).Frame where
  rcpt_congr _ _ h := (h () trivial).symm
  obs_congr _ _ _ _ := Iff.rfl
  wr_congr s t h _ := by
    change t () ≠ v ↔ s () ≠ v
    rw [h () trivial]
  cr_congr _ _ _ _ := rfl
  post_congr _ _ _ _ _ := rfl
  unwritten s _ h := (Classical.byContradiction fun h' => h fun he => h' (he ▸ rfl))

theorem load_frame : load.Frame where
  rcpt_congr _ _ h := (h () trivial).symm
  obs_congr _ _ _ _ := Iff.rfl
  wr_congr _ _ _ _ := Iff.rfl
  cr_congr _ _ _ _ := rfl
  post_congr _ _ _ _ h := h.elim
  unwritten _ _ _ := rfl

/-- `tx0` writes the slot 0 to 1, `tx1` reads it, `tx2` restores 0. -/
def netZero : Batch Unit Nat Nat where
  base _ := 0
  tx
    | 0 => store 1
    | 1 => load
    | _ => store 0
  size := 3

/-- `A = [tx0, tx2]` is group 0, `B = [tx1]` is group 1. -/
def interleaved (i : Nat) : Nat := if i = 1 then 1 else 0

theorem netZero_frame : netZero.Frame
  | 0, _ => store_frame 1
  | 1, _ => load_frame
  | _ + 2, _ => store_frame 0

/-- No group of the example ends with a value that differs from the base state. -/
theorem netZero_final (k : Nat) (l : Unit) :
    laneState netZero interleaved k netZero.size l = netZero.base l := by
  match k with
  | 0 => rfl
  | 1 => rfl
  | _ + 2 => rfl

/-- **The final-value rule is unsound.** It accepts the example, and `tx1` reports 0 where
sequential execution reports 1. -/
theorem final_value_rule_unsound :
    ¬ ∀ (b : Batch Unit Nat Nat) (g : Nat → Nat), b.Frame → FinalClean b g →
      ∀ i, i < b.size → laneRcpt b g i = seqRcpt b i := by
  intro h
  have hc : FinalClean netZero interleaved := fun k _ l _ hw => absurd (netZero_final k l) hw
  have h1 : (0 : Nat) = 1 := h netZero interleaved netZero_frame hc 1 (by decide)
  exact absurd h1 (by decide)

/-- The sticky rule reports the conflict of the same example. -/
theorem sticky_rule_finds_it : Conflict netZero interleaved (fun _ => netZero.size) 0 1 () :=
  Or.inl ⟨Or.inl ⟨0, by decide, rfl, Nat.zero_ne_one⟩, Or.inl (Or.inl ⟨1, by decide, rfl, trivial⟩)⟩

/-- `a := 1`. The receipt says whether the transaction is unsupported. `false` is the location
`a`, `true` is the location `b`. -/
def writeA : Tx Bool Nat Bool where
  post s l := if l = false then 1 else s l
  rcpt _ := false
  obs _ l := l = false
  wr s l := l = false ∧ s false ≠ 1
  cr _ _ := 0

/-- `if a = 1 then b := 1`. -/
def copyAtoB : Tx Bool Nat Bool where
  post s l := if l = true ∧ s false = 1 then 1 else s l
  rcpt _ := false
  obs _ _ := True
  wr s l := l = true ∧ s false = 1 ∧ s true ≠ 1
  cr _ _ := 0

/-- `if b = 0 then unsupported`. -/
def needB : Tx Bool Nat Bool where
  post s := s
  rcpt s := s true == 0
  obs _ l := l = true
  wr _ _ := False
  cr _ _ := 0

theorem writeA_frame : writeA.Frame where
  rcpt_congr _ _ _ := rfl
  obs_congr _ _ _ _ := Iff.rfl
  wr_congr s t h l := by
    change (l = false ∧ t false ≠ 1) ↔ (l = false ∧ s false ≠ 1)
    rw [h false rfl]
  cr_congr _ _ _ _ := rfl
  post_congr s t _ l hw := by simp [writeA, hw.1]
  unwritten s l hn := by
    simp only [writeA, Credit.add] at hn ⊢
    by_cases hl : l = false
    · subst hl
      simp at hn
      simp [hn]
    · simp [hl]

theorem copyAtoB_frame : copyAtoB.Frame where
  rcpt_congr _ _ _ := rfl
  obs_congr _ _ _ _ := Iff.rfl
  wr_congr s t h l := by
    change (l = true ∧ t false = 1 ∧ t true ≠ 1) ↔ (l = true ∧ s false = 1 ∧ s true ≠ 1)
    rw [h false trivial, h true trivial]
  cr_congr _ _ _ _ := rfl
  post_congr s t h l _ := by
    simp only [copyAtoB]
    rw [h false trivial, h l trivial]
  unwritten s l hn := by
    simp only [copyAtoB, Credit.add] at hn ⊢
    by_cases hl : l = true ∧ s false = 1
    · obtain ⟨hl, ha⟩ := hl
      subst hl
      have hb : s true = 1 := Classical.byContradiction fun hb => hn ⟨rfl, ha, hb⟩
      simp [ha, hb]
    · simp [hl]

theorem needB_frame : needB.Frame where
  rcpt_congr s t h := by
    change (t true == 0) = (s true == 0)
    rw [h true rfl]
  obs_congr _ _ _ _ := Iff.rfl
  wr_congr _ _ _ _ := Iff.rfl
  cr_congr _ _ _ _ := rfl
  post_congr _ _ _ _ h := h.elim
  unwritten _ _ _ := rfl

/-- Three transactions in three groups. Group 0 and group 1 conflict on `a`. -/
def hidden : Batch Bool Nat Bool where
  base _ := 0
  tx
    | 0 => writeA
    | 1 => copyAtoB
    | _ => needB
  size := 3

theorem hidden_frame : hidden.Frame
  | 0, _ => writeA_frame
  | 1, _ => copyAtoB_frame
  | _ + 2, _ => needB_frame

theorem hidden_credits (k : Nat) (l : Bool) : ¬ laneCr hidden id k 3 l
  | ⟨0, _, _, h⟩ => h rfl
  | ⟨1, _, _, h⟩ => h rfl
  | ⟨_ + 2, _, _, h⟩ => h rfl

theorem hidden_writes_b (k : Nat) : ¬ laneWr hidden id k 3 true
  | ⟨0, _, _, h⟩ => absurd h.1 (by decide)
  | ⟨1, _, hk, h⟩ => by
    subst hk
    exact absurd h.2.1 (by decide)
  | ⟨_ + 2, _, _, h⟩ => h

theorem hidden_observes (l : Bool) (h : laneObs hidden id 2 3 l) : l = true := by
  obtain ⟨j, _, hk, ho⟩ := h
  have hj : j = 2 := hk
  subst hj
  exact ho

theorem hidden_writes (l : Bool) : ¬ laneWr hidden id 2 3 l := by
  rintro ⟨j, _, hk, hw⟩
  have hj : j = 2 := hk
  subst hj
  exact hw

/-- **A clean group is not enough to refuse a batch.** Group 2 conflicts with no other group and
reports an unsupported transaction, but sequential execution runs that transaction. -/
theorem refusal_needs_clean_round :
    hidden.Frame ∧ (∀ k l, k ≠ 2 → ¬ Conflict hidden id (fun _ => 3) 2 k l) ∧
      laneRcpt hidden id 2 = true ∧ seqRcpt hidden 2 = false := by
  refine ⟨hidden_frame, fun k l _ hc => ?_, rfl, rfl⟩
  simp only [Conflict, Flags.Conflict, laneRec] at hc
  have h1 := hidden_credits 2 l
  have h2 := hidden_credits k l
  have h3 := hidden_writes l
  rcases hc with ⟨hw | hw, _⟩ | ⟨hw | hw, hx⟩ | ⟨ha, _⟩ | ⟨ha, _⟩
  · exact h3 hw
  · exact h1 hw.2
  · rcases hx with (ho | hw') | ha
    · rw [hidden_observes l ho] at hw
      exact hidden_writes_b k hw
    · exact h3 hw'
    · exact h1 ha.1
  · exact h2 hw.2
  · exact h1 ha.1
  · exact h2 ha.1

end GpuEvm.Counterexample
