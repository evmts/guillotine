import GpuEvm.Rounds

/-!
# Coinbase rule

In sequential execution every transaction credits its fee to the coinbase account. The engine
adds the sum of the fees after the commit. Both give the same state when no transaction observed
or wrote the balance of the coinbase, which `GE_CT_COINBASE` reports. Blind credits to the
coinbase are allowed, they commute with the fees.
-/

namespace GpuEvm

variable {Loc Val Rcpt : Type} [Credit Val] [DecidableEq Loc]

/-- Transaction `x` followed by a credit of its fee to the location `c`. The fee depends on the
receipt only: gas used times the priority fee per gas, 0 for an invalid transaction. -/
def Tx.withFee (x : Tx Loc Val Rcpt) (c : Loc) (fee : Rcpt → Nat) : Tx Loc Val Rcpt where
  post s l := if l = c then Credit.add (x.post s c) (fee (x.rcpt s)) else x.post s l
  rcpt := x.rcpt
  obs := x.obs
  wr := x.wr
  cr s l := if l = c then x.cr s c + fee (x.rcpt s) else x.cr s l

/-- The batch in which every transaction pays its fee to `c` at once. `GE_PF_SERIAL` runs it as
one group, see `single_group_eq_sequential`. -/
def Batch.withFees (b : Batch Loc Val Rcpt) (c : Loc) (fee : Rcpt → Nat) : Batch Loc Val Rcpt where
  base := b.base
  tx i := (b.tx i).withFee c fee
  size := b.size

/-- Paying the fee at once keeps the frame properties: the fee is one more blind credit. -/
theorem Tx.Frame.withFee {x : Tx Loc Val Rcpt} (h : x.Frame) (c : Loc) (fee : Rcpt → Nat) :
    (x.withFee c fee).Frame where
  rcpt_congr := h.rcpt_congr
  obs_congr := h.obs_congr
  wr_congr := h.wr_congr
  cr_congr s t ha l := by
    simp only [Tx.withFee]
    rw [h.cr_congr s t ha c, h.cr_congr s t ha l, h.rcpt_congr s t ha]
  post_congr s t ha l hw := by
    simp only [Tx.withFee]
    by_cases hl : l = c
    · subst hl
      rw [ite_eq_left rfl, ite_eq_left rfl, h.post_congr s t ha l hw, h.rcpt_congr s t ha]
    · rw [ite_eq_right hl, ite_eq_right hl, h.post_congr s t ha l hw]
  unwritten s l hw := by
    simp only [Tx.withFee]
    by_cases hl : l = c
    · subst hl
      rw [ite_eq_left rfl, ite_eq_left rfl, h.unwritten s l hw, Credit.add_add]
    · rw [ite_eq_right hl, ite_eq_right hl, h.unwritten s l hw]

/-- Fees of the first `i` transactions in sequential execution without fee credits. -/
def fees (b : Batch Loc Val Rcpt) (fee : Rcpt → Nat) (i : Nat) : Nat :=
  sumTo (fun j => fee (seqRcpt b j)) i

omit [DecidableEq Loc] in
/-- One transaction leaves two states that differ in a credit at `c` only with the same
difference, when it neither observes nor writes `c`. -/
theorem Tx.Frame.post_of_credit {x : Tx Loc Val Rcpt} (hx : x.Frame) {c : Loc}
    {s t : State Loc Val} {f : Nat} (ho : ¬ x.obs s c) (hw : ¬ x.wr s c)
    (hc : t c = Credit.add (s c) f) (hne : ∀ l, l ≠ c → t l = s l) :
    x.post t c = Credit.add (x.post s c) f ∧ ∀ l, l ≠ c → x.post t l = x.post s l := by
  have ha : Agree (x.obs s) s t := fun l hl => (hne l fun e => ho (e ▸ hl)).symm
  have hw' : ∀ l, ¬ x.wr s l → ¬ x.wr t l := fun l h h' => h ((hx.wr_congr s t ha l).mp h')
  constructor
  · rw [hx.unwritten t c (hw' c hw), hx.unwritten s c hw, hx.cr_congr s t ha c, hc,
      Credit.add_add, Credit.add_add, Nat.add_comm]
  · intro l hl
    by_cases h : x.wr s l
    · exact hx.post_congr s t ha l h
    · rw [hx.unwritten t l (hw' l h), hx.unwritten s l h, hx.cr_congr s t ha l, hne l hl]

/-- Sequential execution with and without fee credits differ only in the balance of `c`. -/
theorem seqState_withFees {b : Batch Loc Val Rcpt} (hb : b.Frame) {c : Loc} {fee : Rcpt → Nat}
    (hc : ∀ i, i < b.size →
      ¬ (b.tx i).obs (seqState b i) c ∧ ¬ (b.tx i).wr (seqState b i) c) :
    ∀ i, i ≤ b.size →
      seqState (b.withFees c fee) i c = Credit.add (seqState b i c) (fees b fee i) ∧
      ∀ l, l ≠ c → seqState (b.withFees c fee) i l = seqState b i l
  | 0, _ => ⟨(Credit.add_zero _).symm, fun _ _ => rfl⟩
  | i + 1, hi => by
    obtain ⟨h1, h2⟩ := seqState_withFees hb hc i (Nat.le_of_succ_le hi)
    have hx := hb i hi
    have hn := hc i hi
    have hp := hx.post_of_credit hn.1 hn.2 h1 h2
    have ha : Agree ((b.tx i).obs (seqState b i)) (seqState b i) (seqState (b.withFees c fee) i) :=
      fun l hl => (h2 l fun e => hn.1 (e ▸ hl)).symm
    have hr := hx.rcpt_congr _ _ ha
    constructor
    · change (if c = c then _ else _) = _
      rw [ite_eq_left rfl, hp.1, Credit.add_add, hr]
      rfl
    · intro l hl
      change (if l = c then _ else _) = _
      rw [ite_eq_right hl]
      exact hp.2 l hl

/-- **Coinbase rule.** The groups ran without fee credits, no records conflict, and no group
observed or wrote `c`. Then every receipt equals the one of sequential execution with a fee
credit after every transaction, and adding the sum of the fees of all receipts to `c` after the
commit gives the final state of that execution. -/
theorem deferred_fees_eq_sequential {b : Batch Loc Val Rcpt} (hb : b.Frame) {g : Nat → Nat} {m : Nat}
    (hm : ∀ i, i < b.size → g i < m) (hc : Clean b g fun _ => b.size) {c : Loc}
    (hcb : ∀ k, ¬ (laneRec b g k b.size c).obs) {fee : Rcpt → Nat} {fin : State Loc Val}
    (hf : IsCommit b g m fin) :
    (∀ i, i < b.size → laneRcpt b g i = seqRcpt (b.withFees c fee) i) ∧
    seqState (b.withFees c fee) b.size c =
      Credit.add (fin c) (sumTo (fun i => fee (laneRcpt b g i)) b.size) ∧
    ∀ l, l ≠ c → seqState (b.withFees c fee) b.size l = fin l := by
  obtain ⟨hr, hs⟩ := grouped_eq_sequential hb hm hc
  have hsep := hc.separate
  have hn := Nat.le_refl b.size
  have hquiet : ∀ i, i < b.size →
      ¬ (b.tx i).obs (seqState b i) c ∧ ¬ (b.tx i).wr (seqState b i) c := by
    intro i hi
    have ha := (follows_all hb hn hsep i (Nat.le_of_lt hi)).agree hsep hi
    have h := hcb (g i)
    refine ⟨fun ho => h (Or.inl ⟨i, hi, rfl, ?_⟩), fun hw => h (Or.inr ⟨i, hi, rfl, ?_⟩)⟩
    · exact ((hb i hi).obs_congr _ _ ha c).mp ho
    · exact ((hb i hi).wr_congr _ _ ha c).mp hw
  have hw := seqState_withFees (fee := fee) hb hquiet
  refine ⟨fun i hi => ?_, ?_, fun l hl => ?_⟩
  · obtain ⟨_, h2⟩ := hw i (Nat.le_of_lt hi)
    have ha : Agree ((b.tx i).obs (seqState b i)) (seqState b i) (seqState (b.withFees c fee) i) :=
      fun l hl => (h2 l fun e => (hquiet i hi).1 (e ▸ hl)).symm
    rw [hr i hi]
    exact ((hb i hi).rcpt_congr _ _ ha).symm
  · rw [(hw b.size hn).1, hs fin hf c]
    exact congrArg _ (sumTo_congr fun i hi => congrArg fee (hr i hi).symm)
  · rw [(hw b.size hn).2 l hl, hs fin hf l]

end GpuEvm
