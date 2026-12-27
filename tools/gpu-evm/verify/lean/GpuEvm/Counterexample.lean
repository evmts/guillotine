import GpuEvm.Program

/-!
# Two rules that look right and are wrong

`final_value_rule_unsound`: comparing only the final value of a group with the base state misses
a write that a later transaction of the same group restores. The records must be sticky.

`refusal_needs_clean_round`: a group without conflicts of its own can still have run on stale
state when two other groups conflict. The engine may refuse a batch for an unsupported
transaction only after a round without any conflict.
-/

namespace GpuEvm.Counterexample

noncomputable section

def empty : State := fun _ => ⟨0, 0⟩

theorem funded : Funded empty := fun _ => Int.le_refl 0

/-- Compare only a group's final state to the base, forgetting intermediate writes. -/
def FinalClean (b : Batch Nat) (g : Nat → Nat) : Prop :=
  ∀ k k' l, k ≠ k' → laneState b g k b.size l ≠ b.base l →
    ¬ laneObs b g k' b.size l ∧ laneState b g k' b.size l = b.base l

def writes : Nat → Prog Nat
  | 0 => .op (.store 0 0 1) fun _ => .done 0
  | 1 => .op (.read (.slot 0 0)) fun v => .done v.word
  | _ => .op (.store 0 0 0) fun _ => .done 0

def netZero : Batch Nat := ⟨empty, fun i => (writes i).tx empty, 3⟩

def interleaved (i : Nat) : Nat := if i = 1 then 1 else 0

theorem netZero_frame : netZero.Frame := ⟨funded, fun i _ => (writes i).tx_frame⟩

theorem netZero_final (k : Nat) (l : Loc) :
    laneState netZero interleaved k 3 l = empty l := by
  by_cases hk : k = 0
  · subst k
    by_cases hl : l = .slot 0 0
    · subst l
      rfl
    · change (if l = .slot 0 0 then _ else (if l = .slot 0 0 then _ else empty l)) = empty l
      rw [ite_eq_right hl, ite_eq_right hl]
  · rw [laneState_succ_of_ne (show interleaved 2 ≠ k from Ne.symm hk)]
    by_cases he : interleaved 1 = k
    · rw [laneState_succ_of_eq he, laneState_succ_of_ne (show interleaved 0 ≠ k from Ne.symm hk)]
      rfl
    · rw [laneState_succ_of_ne he, laneState_succ_of_ne (show interleaved 0 ≠ k from Ne.symm hk)]
      rfl

theorem final_value_rule_unsound :
    netZero.Frame ∧ FinalClean netZero interleaved ∧
      laneRcpt netZero interleaved 1 = 0 ∧ seqRcpt netZero 1 = 1 :=
  ⟨netZero_frame, fun k _ l _ h => absurd (netZero_final k l) h, rfl, rfl⟩

theorem sticky_rule_finds_it :
    (laneRec netZero interleaved 0 3 (.slot 0 0)).Conflict
      (laneRec netZero interleaved 1 3 (.slot 0 0)) := by
  have ho : laneObs netZero interleaved 0 3 (.slot 0 0) :=
    ⟨0, by decide, rfl, Or.inl rfl⟩
  have hw : laneWr netZero interleaved 0 3 (.slot 0 0) :=
    ⟨0, by decide, rfl, Or.inl ⟨Or.inl (Or.inl rfl), fun h => Nat.one_ne_zero (congrArg Cell.word h)⟩⟩
  have hr : laneObs netZero interleaved 1 3 (.slot 0 0) :=
    ⟨1, by decide, rfl, Or.inl rfl⟩
  exact Or.inl (Or.inl ⟨⟨ho, Or.inl hw⟩, Or.inl hr⟩)

/-- Set A, copy A to B, report refusal if B still reads zero. -/
def chain : Nat → Prog Bool
  | 0 => .op (.store 0 0 1) fun _ => .done false
  | 1 => .op (.read (.slot 0 0)) fun v => .op (.store 0 1 v.word) fun _ => .done false
  | _ => .op (.read (.slot 0 1)) fun v => .done (v.word == 0)

def hidden : Batch Bool := ⟨empty, fun i => (chain i).tx empty, 3⟩

theorem hidden_frame : hidden.Frame := ⟨funded, fun i _ => (chain i).tx_frame⟩

private theorem at_base {k : Nat} : laneState hidden id k k = empty :=
  laneState_empty fun _ hj => Nat.ne_of_lt hj

private theorem hidden_quiet (k : Nat) (l : Loc) :
    ¬ laneOwn hidden id k 3 l ∧ ¬ lanePay hidden id k 3 l ∧ ¬ laneMv hidden id k 3 l := by
  have h : ∀ j, j < 3 →
      ¬ (hidden.tx j).own empty l ∧ (hidden.tx j).low empty l = none ∧
        (hidden.tx j).mv empty l = 0 := by
    intro j hj
    obtain rfl | rfl | rfl : j = 0 ∨ j = 1 ∨ j = 2 := by omega
    all_goals simp [hidden, chain, Prog.tx, Prog.last, Prog.run, Op.run, Overlay.start, Overlay.see,
      Overlay.set, View.set] <;> exact ite_self _
  refine ⟨?_, ?_, ?_⟩
  · rintro ⟨j, hj, rfl, ho⟩
    rw [show laneState hidden id (id j) j = empty from at_base] at ho
    exact (h j hj).1 ho
  · rintro ⟨j, hj, rfl, y, hy⟩
    rw [show laneState hidden id (id j) j = empty from at_base, (h j hj).2.1] at hy
    contradiction
  · rintro ⟨j, hj, rfl, hv⟩
    rw [show laneState hidden id (id j) j = empty from at_base] at hv
    exact hv (h j hj).2.2

private theorem hidden_writes {k : Nat} {l : Loc} (h : laneWr hidden id k 3 l) :
    k = 0 ∧ l = .slot 0 0 := by
  obtain ⟨j, hj, rfl, hw⟩ := h
  rw [show laneState hidden id (id j) j = empty from at_base] at hw
  obtain rfl | rfl | rfl : j = 0 ∨ j = 1 ∨ j = 2 := by omega
  all_goals
    simp [hidden, chain, Prog.tx, Prog.last, Prog.run, Op.run, Overlay.start, Overlay.see,
      Overlay.set, View.set, Overlay.Fixed, empty, Alive, Cell.Used] at hw
    all_goals grind

/-- Group 2 alone looks clean, but the preceding two groups must be replayed first. -/
theorem refusal_needs_clean_round :
    hidden.Frame ∧ (∀ k l, k ≠ 2 → ¬ (laneRec hidden id 2 3 l).Conflict (laneRec hidden id k 3 l)) ∧
      laneRcpt hidden id 2 = true ∧ seqRcpt hidden 2 = false := by
  refine ⟨hidden_frame, fun k l _ hc => ?_, rfl, rfl⟩
  have ho : laneObs hidden id 2 3 l → l = .slot 0 1 := by
    rintro ⟨j, _, hj, h⟩
    have he : j = 2 := hj
    subst j
    exact Or.resolve_right h id
  have hw : ¬ laneWr hidden id 2 3 l := fun h => absurd (hidden_writes h).1 (by decide)
  have hk : laneWr hidden id k 3 l → l = .slot 0 0 := fun h => (hidden_writes h).2
  obtain ⟨ha, hb, hd⟩ := hidden_quiet k l
  obtain ⟨ha', hb', hd'⟩ := hidden_quiet 2 l
  simp [Flags.Conflict, Flags.Hits, laneRec, hw, ha, hb, hd, ha', hb', hd'] at hc
  grind

end
end GpuEvm.Counterexample
