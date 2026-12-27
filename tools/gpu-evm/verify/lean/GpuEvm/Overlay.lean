import GpuEvm.Model

/-!
# The overlay of a transaction and the state interface

This file models `shaders/state.h`: the overlay, the marks that the accessors leave, and the
checkpoints of call frames. `Program.lean` proves that every program over it has the frame
properties.

A rollback restores values, never marks. The block environment, the fields of the transaction,
warm sets, refunds and transient storage are part of the program, because no other transaction can
change them.
-/

namespace GpuEvm

/-- One call of the state interface. The answer is a cell. -/
inductive Op where
  /-- `slot_warm`, `acct_balance`, `acct_code`: the exact content of a location. A credit outside the
  blind-credit bounds in `Carry.lean` is a `read` of the balance as well. -/
  | read (l : Loc)
  /-- `slot_write`. -/
  | store (a key v : Nat)
  /-- `acct_nonce`, `acct_set_nonce`: returns the nonce and raises it by `up`. -/
  | nonce (a up : Nat)
  /-- `acct_covers`, `acct_debit`: is the balance at least `amount`? If so, `debit` is taken. -/
  | take (a amount debit : Nat) (h : debit ≤ amount)
  /-- `acct_credit`. -/
  | give (a amount : Nat)
  /-- `acct_empty`: the word of the answer is 1 when the account is not empty. -/
  | alive (a : Nat)
  /-- `acct_set_code`. The nonce of the account changes in the same transaction. -/
  | setCode (a code : Nat)
  /-- `acct_destroy`, carried out at the end of the transaction. -/
  | delete (a : Nat)
  /-- `state_mark` at the start of a call frame. -/
  | mark
  /-- The call frame succeeded: its checkpoint is dropped. -/
  | keep
  /-- `state_revert`. -/
  | undo

/-- What a rollback restores. -/
structure View where
  /-- Current values. -/
  cur : State
  /-- Credits minus debits of this transaction. -/
  sum : Loc → Int

/-- The overlay of a transaction. The marks only grow. -/
structure Overlay where
  /-- What the program sees now. -/
  top : View
  /-- One saved view per open call frame, innermost first. -/
  marks : List View
  /-- Exact observations. -/
  seen : Loc → Prop
  /-- Accounts whose nonce was read or changed. -/
  owned : Loc → Prop
  /-- Least margin of the balance questions. -/
  low : Loc → Option Int
  /-- What the questions about the group's own money need. -/
  floor : Loc → Int
  /-- Accounts that were found not empty. -/
  asked : Nat → Prop

/-- The overlay at the start of a transaction. -/
def Overlay.start (s : State) : Overlay :=
  ⟨⟨s, fun _ => 0⟩, [], fun _ => False, fun _ => False, fun _ => none, fun _ => 0, fun _ => False⟩

/-- The location was observed, or the account is owned. -/
def Overlay.Fixed (o : Overlay) (l : Loc) : Prop := o.seen l ∨ o.owned l

/-- Marks `l` as observed. -/
def Overlay.see (o : Overlay) (l : Loc) : Overlay := { o with seen := fun l' => l' = l ∨ o.seen l' }

/-- Marks `l` as owned. -/
def Overlay.hold (o : Overlay) (l : Loc) : Overlay :=
  { o with owned := fun l' => l' = l ∨ o.owned l' }

/-- Notes a question about `l` with the margin `y`. -/
def Overlay.ask (o : Overlay) (l : Loc) (y : Int) : Overlay :=
  { o with low := fun l' => if l' = l then some (min ((o.low l').getD y) y) else o.low l' }

/-- Notes that the group's own money must be worth `y` at the start of the transaction. -/
def Overlay.lift (o : Overlay) (l : Loc) (y : Int) : Overlay :=
  { o with floor := fun l' => if l' = l then max (o.floor l') y else o.floor l' }

/-- Notes that account `a` is not empty. -/
def Overlay.note (o : Overlay) (a : Nat) : Overlay :=
  { o with asked := fun a' => a' = a ∨ o.asked a' }

/-- Replaces one cell. -/
def View.set (v : View) (l : Loc) (c : Cell) : View :=
  { v with cur := fun l' => if l' = l then c else v.cur l' }

/-- Moves one balance. -/
def View.pay (v : View) (l : Loc) (n : Int) : View where
  cur l' := if l' = l then (v.cur l').move n else v.cur l'
  sum l' := if l' = l then v.sum l' + n else v.sum l'

/-- Replaces one cell of the current view. -/
def Overlay.set (o : Overlay) (l : Loc) (c : Cell) : Overlay := { o with top := o.top.set l c }

/-- Moves one balance of the current view. -/
def Overlay.pay (o : Overlay) (l : Loc) (n : Int) : Overlay := { o with top := o.top.pay l n }

open Classical in
/-- The mark of a question that was answered with "enough" (`acct_covers`): none when the money
that the group has added to the base balance covers the amount and the account is neither
observed nor owned, otherwise the margin. -/
noncomputable def Overlay.question (o : Overlay) (base : State) (a amount : Nat) : Overlay :=
  if ¬ o.Fixed (.acct a) ∧ (amount : Int) ≤ (o.top.cur (.acct a)).bal - (base (.acct a)).bal then
    o.lift (.acct a) (amount - o.top.sum (.acct a))
  else o.ask (.acct a) ((o.top.cur (.acct a)).bal - amount)

/-- An account without code pays only as the sender or while it is created. Both change its nonce,
so it is owned at the end of the transaction. -/
def Overlay.payer (o : Overlay) (a debit : Nat) : Overlay :=
  if debit ≠ 0 ∧ (o.top.cur (.code a)).word = 0 then o.hold (.acct a) else o

/-- Runs one call. `base` is the base state of the batch. -/
noncomputable def Op.run (base : State) : Op → Overlay → Overlay × Cell
  | .read l, o => (o.see l, o.top.cur l)
  | .store a key v, o =>
    ((o.see (.slot a key)).set (.slot a key) ⟨v, (o.top.cur (.slot a key)).bal⟩, ⟨0, 0⟩)
  | .nonce a up, o =>
    ((o.hold (.acct a)).set (.acct a) ⟨(o.top.cur (.acct a)).word + up, (o.top.cur (.acct a)).bal⟩,
      ⟨(o.top.cur (.acct a)).word, 0⟩)
  | .take a amount debit _, o =>
    if (amount : Int) ≤ (o.top.cur (.acct a)).bal then
      ((((o.see (.code a)).question base a amount).payer a debit).pay (.acct a) (-debit), ⟨1, 0⟩)
    else ((o.see (.code a)).see (.acct a), ⟨0, 0⟩)
  | .give a amount, o => (o.pay (.acct a) amount, ⟨0, 0⟩)
  | .alive a, o =>
    if Alive o.top.cur a then ((o.see (.code a)).note a, ⟨1, 0⟩)
    else ((o.see (.code a)).see (.acct a), ⟨0, 0⟩)
  | .setCode a code, o =>
    (((o.see (.code a)).hold (.acct a)).set (.code a) ⟨code, (o.top.cur (.code a)).bal⟩, ⟨0, 0⟩)
  | .delete a, o =>
    ((((o.see (.code a)).see (.acct a)).set (.acct a) ⟨0, 0⟩).set (.code a)
      ⟨0, (o.top.cur (.code a)).bal⟩, ⟨0, 0⟩)
  | .mark, o => ({ o with marks := o.top :: o.marks }, ⟨0, 0⟩)
  | .keep, o => ({ o with marks := o.marks.tail }, ⟨0, 0⟩)
  | .undo, o => ({ o with top := o.marks.headD o.top, marks := o.marks.tail }, ⟨0, 0⟩)

/-! ## Marks only grow -/

/-- `o'` has all marks of `o`. -/
structure Overlay.Le (o o' : Overlay) : Prop where
  seen : ∀ l, o.seen l → o'.seen l
  owned : ∀ l, o.owned l → o'.owned l
  low : ∀ l y, o.low l = some y → ∃ y', y' ≤ y ∧ o'.low l = some y'
  floor : ∀ l, o.floor l ≤ o'.floor l
  asked : ∀ a, o.asked a → o'.asked a

theorem Overlay.Le.refl (o : Overlay) : o.Le o :=
  ⟨fun _ => id, fun _ => id, fun _ y h => ⟨y, Int.le_refl y, h⟩, fun _ => Int.le_refl _, fun _ => id⟩

theorem Overlay.Le.trans {o o' o'' : Overlay} (h : o.Le o') (h' : o'.Le o'') : o.Le o'' where
  seen l hl := h'.seen l (h.seen l hl)
  owned l hl := h'.owned l (h.owned l hl)
  low l y hl := by
    obtain ⟨y', hy, hl⟩ := h.low l y hl
    obtain ⟨y'', hy', hl⟩ := h'.low l y' hl
    exact ⟨y'', Int.le_trans hy' hy, hl⟩
  floor l := Int.le_trans (h.floor l) (h'.floor l)
  asked a ha := h'.asked a (h.asked a ha)

theorem Overlay.Le.fixed {o o' : Overlay} (h : o.Le o') {l : Loc} (hl : o.Fixed l) : o'.Fixed l :=
  hl.imp (h.seen l) (h.owned l)

section Helpers
variable (o : Overlay)

theorem Overlay.le_see (l : Loc) : o.Le (o.see l) :=
  { Overlay.Le.refl o with seen := fun _ => Or.inr }

theorem Overlay.le_hold (l : Loc) : o.Le (o.hold l) :=
  { Overlay.Le.refl o with owned := fun _ => Or.inr }

theorem Overlay.le_note (a : Nat) : o.Le (o.note a) :=
  { Overlay.Le.refl o with asked := fun _ => Or.inr }

theorem Overlay.le_lift (l : Loc) (y : Int) : o.Le (o.lift l y) :=
  { Overlay.Le.refl o with
    floor := fun l' => by
      simp only [Overlay.lift]
      split
      · exact Int.le_max_left _ _
      · exact Int.le_refl _ }

theorem Overlay.le_ask (l : Loc) (y : Int) : o.Le (o.ask l y) :=
  { Overlay.Le.refl o with
    low := fun l' z hz => by
      simp only [Overlay.ask]
      by_cases h : l' = l
      · refine ⟨min z y, Int.min_le_left _ _, ?_⟩
        rw [ite_eq_left h, hz]
        rfl
      · exact ⟨z, Int.le_refl z, by rw [ite_eq_right h, hz]⟩ }

theorem Overlay.le_question (base : State) (a amount : Nat) : o.Le (o.question base a amount) := by
  unfold Overlay.question
  split
  · exact o.le_lift _ _
  · exact o.le_ask _ _

theorem Overlay.le_payer (a debit : Nat) : o.Le (o.payer a debit) := by
  unfold Overlay.payer
  split
  · exact o.le_hold _
  · exact Overlay.Le.refl o

end Helpers

theorem Op.run_le (base : State) (c : Op) (o : Overlay) : o.Le (c.run base o).1 := by
  cases c with
  | read l => exact o.le_see l
  | store a key v => exact { o.le_see (.slot a key) with }
  | nonce a up => exact { o.le_hold (.acct a) with }
  | take a amount debit h =>
    simp only [Op.run]
    split
    · have h1 := (o.le_see (.code a)).trans ((o.see (.code a)).le_question base a amount)
      exact { h1.trans (Overlay.le_payer _ a debit) with }
    · exact (o.le_see _).trans (Overlay.le_see _ _)
  | give a amount => exact { Overlay.Le.refl o with }
  | alive a =>
    simp only [Op.run]
    split
    · exact (o.le_see _).trans (Overlay.le_note _ _)
    · exact (o.le_see _).trans (Overlay.le_see _ _)
  | setCode a code => exact { (o.le_see (.code a)).trans (Overlay.le_hold _ (.acct a)) with }
  | delete a => exact { (o.le_see (.code a)).trans (Overlay.le_see _ (.acct a)) with }
  | mark => exact { Overlay.Le.refl o with }
  | keep => exact { Overlay.Le.refl o with }
  | undo => exact { Overlay.Le.refl o with }

/-! ## What the values are without a mark -/

/-- A view of a transaction that started from `s`, against the marks of `o`. -/
structure View.Ok (base s : State) (o : Overlay) (v : View) : Prop where
  /-- Without a mark the cell holds the start value plus credits and minus debits. -/
  drift : ∀ l, ¬ o.Fixed l → v.cur l = (s l).move (v.sum l)
  /-- Debits asked first. -/
  spent : ∀ l, ¬ o.Fixed l → 0 ≤ v.sum l ∨ (base l).bal ≤ (v.cur l).bal ∨
    ∃ y, o.low l = some y ∧ y ≤ (v.cur l).bal
  funded : Funded s → Funded v.cur
  code : ∀ a, ¬ o.Fixed (.acct a) → v.cur (.code a) = s (.code a)
  payer : ∀ a, ¬ o.Fixed (.acct a) → v.sum (.acct a) < 0 →
    o.seen (.code a) ∧ (s (.code a)).word ≠ 0
  drained : ∀ a, (s (.acct a)).Used → ¬ (v.cur (.acct a)).Used → o.seen (.code a)

theorem View.Ok.mono {base s : State} {o o' : Overlay} {v : View} (h : v.Ok base s o)
    (hle : o.Le o') : v.Ok base s o' where
  drift l hl := h.drift l fun hf => hl (hle.fixed hf)
  spent l hl := (h.spent l fun hf => hl (hle.fixed hf)).imp id <| Or.imp id fun ⟨y, hy, hb⟩ => by
    obtain ⟨y', hle', hy'⟩ := hle.low l y hy
    exact ⟨y', hy', Int.le_trans hle' hb⟩
  funded := h.funded
  code a ha := h.code a fun hf => ha (hle.fixed hf)
  payer a ha hv := (h.payer a (fun hf => ha (hle.fixed hf)) hv).imp (hle.seen _) id
  drained a ha hd := hle.seen _ (h.drained a ha hd)

/-- A new cell at a marked location. -/
theorem View.Ok.set {base s : State} {o : Overlay} {v : View} (h : v.Ok base s o) {l : Loc}
    {c : Cell} (hl : o.Fixed l) (hc : Funded s → 0 ≤ c.bal)
    (hcode : ∀ a, l = .code a → o.Fixed (.acct a))
    (hd : ∀ a, l = .acct a → (s l).Used → ¬ c.Used → o.seen (.code a)) :
    (v.set l c).Ok base s o where
  drift l' hl' := by
    have hne : l' ≠ l := fun e => hl' (e ▸ hl)
    simp only [View.set, ite_eq_right hne]
    exact h.drift l' hl'
  spent l' hl' := by
    have hne : l' ≠ l := fun e => hl' (e ▸ hl)
    simp only [View.set, ite_eq_right hne]
    exact h.spent l' hl'
  funded hs l' := by
    simp only [View.set]
    split
    · exact hc hs
    · exact h.funded hs l'
  code a ha := by
    have hne : Loc.code a ≠ l := fun e => ha (hcode a e.symm)
    simp only [View.set, ite_eq_right hne]
    exact h.code a ha
  payer := h.payer
  drained a ha hd' := by
    by_cases he : Loc.acct a = l
    · simp only [View.set, ite_eq_left he] at hd'
      exact hd a he.symm (he ▸ ha) hd'
    · simp only [View.set, ite_eq_right he] at hd'
      exact h.drained a ha hd'

/-- A credit or a debit of account `a`. -/
theorem View.Ok.pay {base s : State} {o : Overlay} {v : View} (h : v.Ok base s o) {a : Nat} {n : Int}
    (hf : Funded s → 0 ≤ (v.cur (.acct a)).bal + n)
    (hsp : ¬ o.Fixed (.acct a) → 0 ≤ v.sum (.acct a) + n ∨
      (base (.acct a)).bal ≤ (v.cur (.acct a)).bal + n ∨
      ∃ y, o.low (.acct a) = some y ∧ y ≤ (v.cur (.acct a)).bal + n)
    (hp : ¬ o.Fixed (.acct a) → v.sum (.acct a) + n < 0 →
      o.seen (.code a) ∧ (s (.code a)).word ≠ 0)
    (hd : (s (.acct a)).Used → ¬ ((v.cur (.acct a)).move n).Used → o.seen (.code a)) :
    (v.pay (.acct a) n).Ok base s o where
  drift l hl := by
    simp only [View.pay]
    split
    · rw [h.drift l hl, Cell.move_move]
    · exact h.drift l hl
  spent l hl := by
    simp only [View.pay]
    by_cases he : l = .acct a
    · subst he
      simp only [ite_eq_left]
      exact hsp hl
    · simp only [ite_eq_right he]
      exact h.spent l hl
  funded hs l := by
    simp only [View.pay]
    by_cases he : l = .acct a
    · subst he
      rw [ite_eq_left rfl]
      exact hf hs
    · rw [ite_eq_right he]
      exact h.funded hs l
  code a' ha := by
    have hne : Loc.code a' ≠ .acct a := fun e => Loc.noConfusion e
    simp only [View.pay, ite_eq_right hne]
    exact h.code a' ha
  payer a' ha hv := by
    by_cases he : Loc.acct a' = .acct a
    · cases he
      simp only [View.pay, ite_eq_left] at hv
      exact hp ha hv
    · simp only [View.pay, ite_eq_right he] at hv
      exact h.payer a' ha hv
  drained a' ha hd' := by
    by_cases he : Loc.acct a' = .acct a
    · cases he
      simp only [View.pay, ite_eq_left] at hd'
      exact hd ha hd'
    · simp only [View.pay, ite_eq_right he] at hd'
      exact h.drained a' ha hd'

/-- Every view, the saved ones included, agrees with the marks. -/
structure Overlay.Ok (base s : State) (o : Overlay) : Prop where
  top : o.top.Ok base s o
  marks : ∀ v, v ∈ o.marks → v.Ok base s o
  low_nonneg : ∀ l y, o.low l = some y → 0 ≤ y
  floor_le : ∀ l, o.floor l ≤ max 0 ((s l).bal - (base l).bal)
  asked : ∀ a, o.asked a → o.seen (.code a)

theorem Overlay.start_ok (base s : State) : (Overlay.start s).Ok base s where
  top :=
    { drift := fun _ _ => (Cell.move_zero _).symm
      spent := fun _ _ => Or.inl (Int.le_refl 0)
      funded := id
      code := fun _ _ => rfl
      payer := fun _ _ h => absurd h (Int.lt_irrefl 0)
      drained := fun _ h h' => absurd h h' }
  marks _ hv := absurd hv List.not_mem_nil
  low_nonneg _ _ h := by cases h
  floor_le _ := Int.le_max_left _ _
  asked _ h := h.elim

end GpuEvm
