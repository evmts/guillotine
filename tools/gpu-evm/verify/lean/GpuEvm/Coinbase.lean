import GpuEvm.Rounds

/-!
# Coinbase rule

Compare a serial execution paying the beneficiary after each receipt with a
parallel execution paying the total after commit. The latter is allowed when
nobody observes the beneficiary's balance exactly. The schedule proof covers
blind credits, ownership and comparisons under its frame and budget hypotheses.
This theorem is over integer balances. Word bounds require separate checks.
-/

namespace GpuEvm

variable {Rcpt : Type}

/-- Immediate settlement uses the receipt produced from the state *with* earlier fees. -/
def serialFees (b : Batch Rcpt) (c : Loc) (fee : Rcpt → Nat) : Nat → State
  | 0 => b.base
  | i + 1 =>
    let s := serialFees b c fee i
    fun l => ((b.tx i).post s l).move (if l = c then (fee ((b.tx i).rcpt s) : Int) else 0)

/-- Credits computed from the speculative lane receipts, independent of the serial run. -/
def laneFees (b : Batch Rcpt) (g : Nat → Nat) (c : Loc) (fee : Rcpt → Nat) (i : Nat) (l : Loc) : Nat :=
  if l = c then fee (laneRcpt b g i) else 0

theorem deferred_fees_eq_sequential {b : Batch Rcpt} (hb : b.Frame) {g : Nat → Nat} {m : Nat}
    (hm : ∀ i, i < b.size → g i < m) (hc : Clean b g (fun _ => b.size) m) {c : Loc}
    (hcb : ∀ k, ¬ (laneRec b g k b.size c).obs) {fee : Rcpt → Nat} {fin : State}
    (hf : IsCommit b g m fin) :
    (∀ i, i < b.size → laneRcpt b g i = (b.tx i).rcpt (serialFees b c fee i)) ∧
    serialFees b c fee b.size c =
      (fin c).move (sumTo (fun i => fee (laneRcpt b g i)) b.size) ∧
    ∀ l, l ≠ c → serialFees b c fee b.size l = fin l := by
  have hn := Nat.le_refl b.size
  have hs := hc.separate hb fun _ => hn
  have hu : Unseen b g (laneFees b g c fee) b.size := by
    intro k l ho _ _
    exact ite_eq_right (show l ≠ c from fun e => hcb k (e ▸ ho))
  have hr := fun i hi => laneRcpt_eq_paidRcpt (i := i) hb hn hm hs hu hi
  have he : ∀ i, i ≤ b.size → serialFees b c fee i = paidState b (laneFees b g c fee) i := by
    intro i hi
    induction i with
    | zero => rfl
    | succ i ih =>
      funext l
      simp only [serialFees, paidState, ih (Nat.le_of_succ_le hi), laneFees, hr i hi]
      split <;> rfl
  refine ⟨fun i hi => ?_, ?_, fun l hl => ?_⟩
  · rw [he i (Nat.le_of_lt hi), hr i hi]
  · rw [he b.size hn, ← commit_eq_paidState hb hm hc hu hf]
    simp [outside, laneFees]
  · rw [he b.size hn, ← commit_eq_paidState hb hm hc hu hf]
    have hz : outside (laneFees b g c fee) b.size l = 0 :=
      sumTo_zero fun _ _ => ite_eq_right hl
    rw [hz, Int.natCast_zero, Cell.move_zero]

end GpuEvm
