import GpuEvm.Overlay
import GpuEvm.Schedule

/-!
# Every program over the state interface has the frame properties

`Tx.Frame` is the only thing the schedule theorem assumes about a transaction. This file proves
it for every deterministic program that reaches the state through `Op`. What is left to trust is
that the kernel reaches the state only through these calls, and that they do what `Op.run` says.

The core is `Op.run_twin`: the same program runs once from the state of its lane and once from
the state of block order. As long as the changes of the others respect the marks, both runs get
the same answers.
-/

namespace GpuEvm

variable {Rcpt : Type} {base s t : State} {f : Loc → Int}

/-! ## The marks describe the values -/

theorem Overlay.question_top (o : Overlay) (base : State) (a amount : Nat) :
    (o.question base a amount).top = o.top ∧ (o.question base a amount).marks = o.marks ∧
      (o.question base a amount).seen = o.seen ∧ (o.question base a amount).owned = o.owned ∧
      (o.question base a amount).asked = o.asked := by
  unfold Overlay.question
  split <;> exact ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem Overlay.payer_top (o : Overlay) (a debit : Nat) :
    (o.payer a debit).top = o.top ∧ (o.payer a debit).marks = o.marks ∧
      (o.payer a debit).seen = o.seen ∧ (o.payer a debit).low = o.low ∧
      (o.payer a debit).floor = o.floor ∧ (o.payer a debit).asked = o.asked := by
  unfold Overlay.payer
  split <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩

theorem Overlay.payer_owned (o : Overlay) (a debit : Nat) :
    (o.payer a debit).owned = if debit ≠ 0 ∧ (o.top.cur (.code a)).word = 0 then
      fun l => l = .acct a ∨ o.owned l else o.owned := by
  unfold Overlay.payer
  split <;> rfl

/-- The overlay after a question that was answered with "enough", before the debit. -/
theorem Overlay.Ok.question {o : Overlay} (h : o.Ok base s) {a amount : Nat}
    (ha : (amount : Int) ≤ (o.top.cur (.acct a)).bal) :
    (o.question base a amount).Ok base s := by
  have hle := o.le_question base a amount
  obtain ⟨h1, h2, h3, _, h5⟩ := o.question_top base a amount
  constructor
  case top => rw [h1]; exact h.top.mono hle
  case marks => rw [h2]; exact fun v hv => (h.marks v hv).mono hle
  case asked => rw [h5, h3]; exact h.asked
  case low_nonneg =>
    intro l y hy
    unfold Overlay.question at hy
    split at hy
    · exact h.low_nonneg l y hy
    · simp only [Overlay.ask] at hy
      by_cases he : l = .acct a
      · rw [ite_eq_left he] at hy
        have hy := Option.some.inj hy
        cases hl : o.low l with
        | none =>
          rw [hl] at hy
          simp only [Option.getD] at hy
          omega
        | some z =>
          have := h.low_nonneg l z hl
          rw [hl] at hy
          simp only [Option.getD] at hy
          omega
      · rw [ite_eq_right he] at hy
        exact h.low_nonneg l y hy
  case floor_le =>
    intro l
    unfold Overlay.question
    split
    · rename_i hq
      simp only [Overlay.lift]
      by_cases he : l = .acct a
      · subst he
        rw [ite_eq_left rfl]
        have h6 := h.floor_le (.acct a)
        have h7 := h.top.drift _ hq.1
        have h8 := hq.2
        rw [h7] at h8
        simp only [Cell.move] at h8
        omega
      · rw [ite_eq_right he]
        exact h.floor_le l
    · exact h.floor_le l

theorem Overlay.Ok.payer {o : Overlay} (h : o.Ok base s) (a debit : Nat) :
    (o.payer a debit).Ok base s := by
  have hle := o.le_payer a debit
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := o.payer_top a debit
  constructor
  case top => rw [h1]; exact h.top.mono hle
  case marks => rw [h2]; exact fun v hv => (h.marks v hv).mono hle
  case low_nonneg => rw [h4]; exact h.low_nonneg
  case floor_le => rw [h5]; exact h.floor_le
  case asked => rw [h6, h3]; exact h.asked

theorem Overlay.Ok.see {o : Overlay} (h : o.Ok base s) (l : Loc) : (o.see l).Ok base s where
  top := h.top.mono (o.le_see l)
  marks v hv := (h.marks v hv).mono (o.le_see l)
  low_nonneg := h.low_nonneg
  floor_le := h.floor_le
  asked a ha := Or.inr (h.asked a ha)

theorem Overlay.Ok.hold {o : Overlay} (h : o.Ok base s) (l : Loc) : (o.hold l).Ok base s where
  top := h.top.mono (o.le_hold l)
  marks v hv := (h.marks v hv).mono (o.le_hold l)
  low_nonneg := h.low_nonneg
  floor_le := h.floor_le
  asked := h.asked

/-- A new current view under the same marks. -/
theorem Overlay.Ok.with_top {o : Overlay} (h : o.Ok base s) {v : View} (hv : v.Ok base s o) :
    ({ o with top := v } : Overlay).Ok base s where
  top := { hv with }
  marks w hw := { h.marks w hw with }
  low_nonneg := h.low_nonneg
  floor_le := h.floor_le
  asked := h.asked

theorem Op.run_ok (c : Op) {o : Overlay} (h : o.Ok base s) : (c.run base o).1.Ok base s := by
  cases c with
  | read l => exact h.see l
  | store a key v =>
    refine (h.see (.slot a key)).with_top ((h.see _).top.set (Or.inl (Or.inl rfl)) ?_ ?_ ?_)
    · exact fun hs => h.top.funded hs _
    · exact fun _ e => Loc.noConfusion e
    · exact fun _ e => Loc.noConfusion e
  | nonce a up =>
    refine (h.hold (.acct a)).with_top ((h.hold _).top.set (Or.inr (Or.inl rfl)) ?_ ?_ ?_)
    · exact fun hs => h.top.funded hs _
    · exact fun _ e => Loc.noConfusion e
    · intro a' e hu hn
      cases e
      refine h.top.drained a hu fun hu' => hn ?_
      refine hu'.imp (fun hw => ?_) id
      simp only
      omega
  | take a amount debit hle =>
    simp only [Op.run]
    split
    · rename_i hen
      have h1 := (h.see (.code a)).question hen
      have h2 := h1.payer a debit
      obtain ⟨e1, _, e3, _, _⟩ := (o.see (.code a)).question_top base a amount
      obtain ⟨p1, _, p3, p4, _, _⟩ := ((o.see (.code a)).question base a amount).payer_top a debit
      have hseen : (((o.see (.code a)).question base a amount).payer a debit).seen (.code a) := by
        rw [p3, e3]
        exact Or.inl rfl
      have htop : (((o.see (.code a)).question base a amount).payer a debit).top = o.top := by
        rw [p1, e1]
        rfl
      refine h2.with_top (h2.top.pay ?_ ?_ ?_ fun _ _ => hseen) <;> rw [htop]
      · intro hs
        have := h.top.funded hs (.acct a)
        omega
      · intro hnf
        rw [p4]
        have hnf' : ¬ (o.see (.code a)).Fixed (.acct a) := fun h' =>
          hnf (((Overlay.le_question _ base a amount).trans (Overlay.le_payer _ a debit)).fixed h')
        by_cases hown : (amount : Int) ≤ (o.top.cur (.acct a)).bal - (base (.acct a)).bal
        · refine Or.inr (Or.inl ?_)
          omega
        · refine Or.inr (Or.inr ?_)
          have hq : (o.see (.code a)).question base a amount =
              (o.see (.code a)).ask (.acct a) ((o.top.cur (.acct a)).bal - amount) := by
            unfold Overlay.question
            exact ite_eq_right fun h' => hown h'.2
          refine ⟨min ((o.low (.acct a)).getD ((o.top.cur (.acct a)).bal - amount))
            ((o.top.cur (.acct a)).bal - amount), ?_, ?_⟩
          · rw [hq]
            simp only [Overlay.ask, ite_eq_left]
            rfl
          · omega
      · intro hnf hneg
        refine ⟨hseen, ?_⟩
        by_cases hd : debit = 0
        · subst hd
          have hnf' : ¬ o.Fixed (.acct a) := fun h' => hnf
            ((((o.le_see (.code a)).trans (Overlay.le_question _ base a amount)).trans
              (Overlay.le_payer _ a 0)).fixed h')
          exact (h.top.payer a hnf' (by simpa using hneg)).2
        · intro hw
          refine hnf (Or.inr ?_)
          have hnf' : ¬ o.Fixed (.acct a) := fun h' => hnf
            ((((o.le_see (.code a)).trans (Overlay.le_question _ base a amount)).trans
              (Overlay.le_payer _ a debit)).fixed h')
          unfold Overlay.payer
          rw [ite_eq_left ⟨hd, by rw [e1]; exact (congrArg Cell.word (h.top.code a hnf')).trans hw⟩]
          exact Or.inl rfl
    · exact (h.see _).see _
  | give a amount =>
    refine h.with_top (h.top.pay ?_ ?_ ?_ ?_)
    · intro hs
      have := h.top.funded hs (.acct a)
      omega
    · intro hnf
      rcases h.top.spent _ hnf with h1 | h1 | ⟨y, hy, h1⟩
      · exact Or.inl (by omega)
      · exact Or.inr (Or.inl (by omega))
      · exact Or.inr (Or.inr ⟨y, hy, by omega⟩)
    · exact fun hnf hneg => h.top.payer a hnf (by omega)
    · exact fun hu hn => h.top.drained a hu fun hu' => hn (hu'.move (by omega))
  | alive a =>
    simp only [Op.run]
    split
    · have h1 := h.see (.code a)
      exact
        { top := h1.top.mono (Overlay.le_note _ a)
          marks := fun v hv => (h1.marks v hv).mono (Overlay.le_note _ a)
          low_nonneg := h1.low_nonneg
          floor_le := h1.floor_le
          asked := fun a' ha' => ha'.elim (fun e => Or.inl (e ▸ rfl)) (h1.asked a') }
    · exact (h.see _).see _
  | setCode a code =>
    have h1 := (h.see (.code a)).hold (.acct a)
    refine h1.with_top (h1.top.set (Or.inl (Or.inl rfl)) ?_ ?_ ?_)
    · exact fun hs => h.top.funded hs _
    · intro a' e
      cases e
      exact Or.inr (Or.inl rfl)
    · exact fun _ e => Loc.noConfusion e
  | delete a =>
    have h1 := (h.see (.code a)).see (.acct a)
    have h2 := h1.with_top (h1.top.set (l := .acct a) (c := ⟨0, 0⟩) (Or.inl (Or.inl rfl))
      (fun _ => Int.le_refl 0) (fun _ e => Loc.noConfusion e) fun a' e _ _ => by
        cases e
        exact Or.inr (Or.inl rfl))
    refine h2.with_top (h2.top.set (Or.inl (Or.inr (Or.inl rfl))) ?_ ?_ ?_)
    · exact fun hs => h.top.funded hs _
    · intro a' e
      cases e
      exact Or.inl (Or.inl rfl)
    · exact fun _ e => Loc.noConfusion e
  | mark =>
    exact
      { top := { h.top with }
        marks := fun v hv => by
          rcases List.mem_cons.mp hv with rfl | hv
          · exact { h.top with }
          · exact { h.marks v hv with }
        low_nonneg := h.low_nonneg
        floor_le := h.floor_le
        asked := h.asked }
  | keep =>
    exact
      { top := { h.top with }
        marks := fun v hv => { h.marks v (List.mem_of_mem_tail hv) with }
        low_nonneg := h.low_nonneg
        floor_le := h.floor_le
        asked := h.asked }
  | undo =>
    refine
      { top := ?_
        marks := fun v hv => { h.marks v (List.mem_of_mem_tail hv) with }
        low_nonneg := h.low_nonneg
        floor_le := h.floor_le
        asked := h.asked }
    simp only [Op.run]
    cases hm : o.marks with
    | nil => exact { h.top with }
    | cons v vs => exact { h.marks v (hm ▸ List.mem_cons_self) with }

/-! ## Two runs of one program -/

/-- The conditions of `Tx.Near` for the marks of an overlay. -/
structure Overlay.Sure (o : Overlay) (s : State) (f : Loc → Int) (t : State) : Prop where
  obs : ∀ l, o.seen l → f l = 0
  own : ∀ l, o.owned l → 0 ≤ f l
  low : ∀ l y, o.low l = some y → 0 ≤ y + f l
  moved : ∀ l, o.seen l ∨ o.owned l ∨ (∃ y, o.low l = some y) → t l = (s l).move (f l)
  floor : ∀ l, o.floor l ≤ (t l).bal
  alive : ∀ a, o.asked a → Alive s a → Alive t a
  funded : Funded t

theorem Overlay.Sure.anti {o o' : Overlay} (h : o'.Sure s f t) (hle : o.Le o') : o.Sure s f t where
  obs l hl := h.obs l (hle.seen l hl)
  own l hl := h.own l (hle.owned l hl)
  low l y hy := by
    obtain ⟨y', hy', hl⟩ := hle.low l y hy
    have := h.low l y' hl
    omega
  moved l hl := h.moved l <| hl.imp (hle.seen l) <| Or.imp (hle.owned l) fun ⟨y, hy⟩ => by
    obtain ⟨y', _, hl⟩ := hle.low l y hy
    exact ⟨y', hl⟩
  floor l := Int.le_trans (hle.floor l) (h.floor l)
  alive a ha := h.alive a (hle.asked a ha)
  funded := h.funded

/-- Views of two runs that started from `s` and from `t`. Where `t` is `s` plus `f`, the current
values differ by `f` as well. -/
structure View.Twin (s : State) (f : Loc → Int) (t : State) (v v' : View) : Prop where
  cur : ∀ l, t l = (s l).move (f l) → v'.cur l = (v.cur l).move (f l)
  sum : v'.sum = v.sum

/-- `View.Twin` for every open call frame. -/
def MarksTwin (s : State) (f : Loc → Int) (t : State) : List View → List View → Prop
  | [], [] => True
  | v :: vs, v' :: vs' => v.Twin s f t v' ∧ MarksTwin s f t vs vs'
  | [], _ :: _ => False
  | _ :: _, [] => False

/-- Overlays of two runs of one program. -/
structure Overlay.Twin (s : State) (f : Loc → Int) (t : State) (o o' : Overlay) : Prop where
  seen : o'.seen = o.seen
  owned : o'.owned = o.owned
  top : o.top.Twin s f t o'.top
  marks : MarksTwin s f t o.marks o'.marks

theorem MarksTwin.tail :
    ∀ {vs vs' : List View}, MarksTwin s f t vs vs' → MarksTwin s f t vs.tail vs'.tail
  | [], [], _ => trivial
  | _ :: _, _ :: _, h => h.2

theorem MarksTwin.head {v v' : View} (hv : v.Twin s f t v') :
    ∀ {vs vs' : List View}, MarksTwin s f t vs vs' → (vs.headD v).Twin s f t (vs'.headD v')
  | [], [], _ => hv
  | _ :: _, _ :: _, h => h.1

theorem View.Twin.set {v v' : View} (h : v.Twin s f t v') {l : Loc} {c c' : Cell}
    (hc : t l = (s l).move (f l) → c' = c.move (f l)) : (v.set l c).Twin s f t (v'.set l c') where
  cur l' hl := by
    simp only [View.set]
    by_cases he : l' = l
    · subst he
      rw [ite_eq_left rfl, ite_eq_left rfl]
      exact hc hl
    · rw [ite_eq_right he, ite_eq_right he]
      exact h.cur l' hl
  sum := h.sum

theorem View.Twin.pay {v v' : View} (h : v.Twin s f t v') (l : Loc) (n : Int) :
    (v.pay l n).Twin s f t (v'.pay l n) where
  cur l' hl := by
    simp only [View.pay]
    by_cases he : l' = l
    · rw [ite_eq_left he, ite_eq_left he, h.cur l' hl, Cell.move_comm]
    · rw [ite_eq_right he, ite_eq_right he, h.cur l' hl]
  sum := by
    simp only [View.pay]
    rw [h.sum]

/-- An observed location holds the same cell in both runs. -/
theorem Overlay.Twin.same {o o' q : Overlay} (h : o.Twin s f t o') (hq : q.Sure s f t) {l : Loc}
    (hl : q.seen l) : o'.top.cur l = o.top.cur l := by
  rw [h.top.cur l (hq.moved l (Or.inl hl)), hq.obs l hl, Cell.move_zero]

/-- The answer "enough" holds in the other run. -/
theorem Overlay.Twin.enough {o o' q : Overlay} (h : o.Twin s f t o') (ho' : o'.Ok base t)
    {a amount : Nat} (hq : q.Sure s f t) (hle : (o.question base a amount).Le q) :
    (amount : Int) ≤ (o'.top.cur (.acct a)).bal := by
  unfold Overlay.question at hle
  split at hle
  · rename_i hown
    have hnf : ¬ o'.Fixed (.acct a) := by
      unfold Overlay.Fixed
      rw [h.seen, h.owned]
      exact hown.1
    have h1 := hle.floor (.acct a)
    have h2 := hq.floor (.acct a)
    simp only [Overlay.lift, ite_eq_left] at h1
    rw [ho'.top.drift _ hnf, h.top.sum]
    simp only [Cell.move]
    omega
  · have h1 : (o.ask (.acct a) ((o.top.cur (.acct a)).bal - amount)).low (.acct a) =
        some (min ((o.low (.acct a)).getD ((o.top.cur (.acct a)).bal - amount))
          ((o.top.cur (.acct a)).bal - amount)) := by
      simp only [Overlay.ask, ite_eq_left]
    obtain ⟨y, hy, hl⟩ := hle.low _ _ h1
    have h2 := hq.low _ y hl
    rw [h.top.cur _ (hq.moved _ (Or.inr (Or.inr ⟨y, hl⟩)))]
    simp only [Cell.move]
    omega

/-- The answer "not empty" holds in the other run. -/
theorem Overlay.Twin.alive {o o' q : Overlay} (h : o.Twin s f t o') (ho : o.Ok base s)
    (ho' : o'.Ok base t) {a : Nat} (hq : q.Sure s f t) (hle : o.Le q) (hc : q.seen (.code a))
    (hn : q.asked a) (ha : Alive o.top.cur a) : Alive o'.top.cur a := by
  have hcode := h.same hq hc
  have hcs : t (.code a) = s (.code a) := by
    rw [hq.moved _ (Or.inl hc), hq.obs _ hc, Cell.move_zero]
  rcases ha with ha | ha
  case inr => exact Or.inr (by rwa [hcode])
  by_cases hfix : o.Fixed (.acct a)
  · have hfix' := hle.fixed hfix
    have hm := hq.moved (.acct a) (hfix'.imp id Or.inl)
    refine Or.inl ?_
    rw [h.top.cur _ hm]
    exact ha.move (hfix'.elim (fun hs => Int.le_of_eq (hq.obs _ hs).symm) (hq.own _))
  · have hnf : ¬ o'.Fixed (.acct a) := by
      unfold Overlay.Fixed
      rwa [h.seen, h.owned]
    have hd := ho.top.drift _ hfix
    have hd' := ho'.top.drift _ hnf
    rw [h.top.sum] at hd'
    have hsame := ho.top.code a hfix
    rcases Int.lt_trichotomy (o.top.sum (.acct a)) 0 with hs | hs | hs
    · refine Or.inr ?_
      rw [hcode, hsame]
      exact (ho.top.payer a hfix hs).2
    · rw [hs, Cell.move_zero] at hd hd'
      rw [hd] at ha
      refine (hq.alive a hn (Or.inl ha)).imp (fun h1 => ?_) fun h1 => ?_
      · rwa [hd']
      · rwa [hcode, hsame, ← hcs]
    · refine Or.inl ?_
      rw [hd']
      exact Cell.used_of_pos (hq.funded _) hs

theorem Op.run_twin (c : Op) {o o' : Overlay} (h : o.Twin s f t o') (ho : o.Ok base s)
    (ho' : o'.Ok base t) (hq : (c.run base o).1.Sure s f t) :
    (c.run base o).1.Twin s f t (c.run base o').1 ∧ (c.run base o').2 = (c.run base o).2 := by
  have hsee : ∀ l, (o'.see l).seen = (o.see l).seen := fun l => by
    simp only [Overlay.see, h.seen]
  have hle := c.run_le base o
  cases c with
  | read l => exact ⟨⟨hsee l, h.owned, h.top, h.marks⟩, h.same hq (Or.inl rfl)⟩
  | store a key v =>
    refine ⟨⟨hsee _, h.owned, h.top.set fun _ => ?_, h.marks⟩, rfl⟩
    have hc : (Overlay.see o (.slot a key)).seen (.slot a key) := Or.inl rfl
    rw [hq.obs _ hc, Cell.move_zero, h.same hq hc]
  | nonce a up =>
    have hm := h.top.cur (.acct a) (hq.moved _ (Or.inr (Or.inl (Or.inl rfl))))
    refine ⟨⟨h.seen, ?_, h.top.set fun _ => ?_, h.marks⟩, ?_⟩
    · simp only [Op.run, Overlay.set, Overlay.hold, h.owned]
    · rw [hm]
      rfl
    · simp only [Op.run, hm]
      rfl
  | take a amount debit hle' =>
    simp only [Op.run] at hq hle ⊢
    by_cases hen : (amount : Int) ≤ (o.top.cur (.acct a)).bal
    · rw [ite_eq_left hen] at hq hle ⊢
      have hs : (o.see (.code a)).Twin s f t (o'.see (.code a)) :=
        ⟨hsee _, h.owned, h.top, h.marks⟩
      have hs' := ho'.see (.code a)
      have hlep := ((o.see (.code a)).question base a amount).le_payer a debit
      have hleq : ((o.see (.code a)).question base a amount).Le
          ((((o.see (.code a)).question base a amount).payer a debit).pay (.acct a) (-debit)) :=
        { hlep with }
      have hen' : (amount : Int) ≤ (o'.top.cur (.acct a)).bal := hs.enough hs' hq hleq
      rw [ite_eq_left hen']
      obtain ⟨e1, e2, e3, e4, _⟩ := (o.see (.code a)).question_top base a amount
      obtain ⟨e1', e2', e3', e4', _⟩ := (o'.see (.code a)).question_top base a amount
      obtain ⟨p1, p2, p3, _, _, _⟩ := ((o.see (.code a)).question base a amount).payer_top a debit
      obtain ⟨p1', p2', p3', _, _, _⟩ :=
        ((o'.see (.code a)).question base a amount).payer_top a debit
      have hcode : o'.top.cur (.code a) = o.top.cur (.code a) :=
        h.same hq (hleq.seen _ (by rw [e3]; exact Or.inl rfl))
      refine ⟨⟨?_, ?_, ?_, ?_⟩, rfl⟩
      · change (((o'.see (.code a)).question base a amount).payer a debit).seen =
          (((o.see (.code a)).question base a amount).payer a debit).seen
        rw [p3', p3, e3', e3, hsee]
      · change (((o'.see (.code a)).question base a amount).payer a debit).owned =
          (((o.see (.code a)).question base a amount).payer a debit).owned
        rw [Overlay.payer_owned, Overlay.payer_owned, e1, e1', e4, e4']
        change (if debit ≠ 0 ∧ (o'.top.cur (.code a)).word = 0 then
          fun l => l = .acct a ∨ o'.owned l else o'.owned) = _
        rw [hcode, h.owned]
        rfl
      · change ((((o.see (.code a)).question base a amount).payer a debit).top.pay _ _).Twin s f t
          ((((o'.see (.code a)).question base a amount).payer a debit).top.pay _ _)
        rw [p1, p1', e1, e1']
        exact h.top.pay _ _
      · change MarksTwin s f t (((o.see (.code a)).question base a amount).payer a debit).marks
          (((o'.see (.code a)).question base a amount).payer a debit).marks
        rw [p2, p2', e2, e2']
        exact h.marks
    · rw [ite_eq_right hen] at hq ⊢
      have hacct : o'.top.cur (.acct a) = o.top.cur (.acct a) := h.same hq (Or.inl rfl)
      rw [hacct, ite_eq_right hen]
      refine ⟨⟨?_, h.owned, h.top, h.marks⟩, rfl⟩
      simp only [Overlay.see, h.seen]
  | give a amount => exact ⟨⟨h.seen, h.owned, h.top.pay _ _, h.marks⟩, rfl⟩
  | alive a =>
    simp only [Op.run] at hq hle ⊢
    by_cases ha : Alive o.top.cur a
    · rw [ite_eq_left ha] at hq hle ⊢
      rw [ite_eq_left (h.alive ho ho' hq hle (Or.inl rfl) (Or.inl rfl) ha)]
      exact ⟨⟨hsee _, h.owned, h.top, h.marks⟩, rfl⟩
    · rw [ite_eq_right ha] at hq ⊢
      have h1 : o'.top.cur (.acct a) = o.top.cur (.acct a) := h.same hq (Or.inl rfl)
      have h2 : o'.top.cur (.code a) = o.top.cur (.code a) := h.same hq (Or.inr (Or.inl rfl))
      rw [ite_eq_right (by unfold Alive; rw [h1, h2]; exact ha)]
      refine ⟨⟨?_, h.owned, h.top, h.marks⟩, rfl⟩
      simp only [Overlay.see, h.seen]
  | setCode a code =>
    have hc : (Overlay.see o (.code a)).seen (.code a) := Or.inl rfl
    refine ⟨⟨hsee _, ?_, h.top.set fun _ => ?_, h.marks⟩, rfl⟩
    · simp only [Op.run, Overlay.set, Overlay.hold, Overlay.see, h.owned]
    · rw [hq.obs _ hc, Cell.move_zero, h.same hq hc]
  | delete a =>
    have hc : ((Overlay.see o (.code a)).see (.acct a)).seen (.code a) := Or.inr (Or.inl rfl)
    have hc' : ((Overlay.see o (.code a)).see (.acct a)).seen (.acct a) := Or.inl rfl
    refine ⟨⟨?_, h.owned, (h.top.set fun _ => ?_).set fun _ => ?_, h.marks⟩, rfl⟩
    · simp only [Op.run, Overlay.set, Overlay.see, h.seen]
    · rw [hq.obs _ hc', Cell.move_zero]
    · rw [hq.obs _ hc, Cell.move_zero, h.same hq hc]
  | mark => exact ⟨⟨h.seen, h.owned, h.top, h.top, h.marks⟩, rfl⟩
  | keep => exact ⟨⟨h.seen, h.owned, h.top, h.marks.tail⟩, rfl⟩
  | undo => exact ⟨⟨h.seen, h.owned, h.marks.head h.top, h.marks.tail⟩, rfl⟩

/-! ## Programs -/

/-- A deterministic program over the state interface. It always ends: gas bounds the depth. -/
inductive Prog (Rcpt : Type) where
  /-- End of the transaction with its receipt. -/
  | done (r : Rcpt)
  /-- One call and what follows its answer. -/
  | op (c : Op) (next : Cell → Prog Rcpt)

/-- Runs a program on an overlay. -/
noncomputable def Prog.run (base : State) : Prog Rcpt → Overlay → Overlay × Rcpt
  | .done r, o => (o, r)
  | .op c next, o => (next (c.run base o).2).run base (c.run base o).1

theorem Prog.run_le (p : Prog Rcpt) : ∀ o : Overlay, o.Le (p.run base o).1 := by
  induction p with
  | done r => exact Overlay.Le.refl
  | op c next ih => exact fun o => (c.run_le base o).trans (ih _ _)

theorem Prog.run_ok (p : Prog Rcpt) :
    ∀ {o : Overlay}, o.Ok base s → (p.run base o).1.Ok base s := by
  induction p with
  | done r => exact id
  | op c next ih => exact fun h => ih _ (c.run_ok h)

theorem Prog.run_twin (p : Prog Rcpt) :
    ∀ {o o' : Overlay}, o.Twin s f t o' → o.Ok base s → o'.Ok base t →
      (p.run base o).1.Sure s f t →
      (p.run base o).1.Twin s f t (p.run base o').1 ∧ (p.run base o').2 = (p.run base o).2 := by
  induction p with
  | done r => exact fun h _ _ _ => ⟨h, rfl⟩
  | op c next ih =>
    intro o o' h ho ho' hq
    obtain ⟨h1, h2⟩ := c.run_twin h ho ho' (hq.anti ((next (c.run base o).2).run_le _))
    simp only [Prog.run]
    rw [h2]
    exact ih _ h1 (c.run_ok ho) (c.run_ok ho') hq

/-- Overlay after a whole transaction that started from `s`. -/
noncomputable def Prog.last (base : State) (p : Prog Rcpt) (s : State) : Overlay :=
  (p.run base (Overlay.start s)).1

open Classical in
/-- The transaction of a program with the records of `state_records.h`. An observed or owned
location is written when its value at the end differs from the value at the start of the
transaction. The code of an account is written, too, when the transaction made the account empty
(`tx_delete`). -/
noncomputable def Prog.tx (base : State) (p : Prog Rcpt) : Tx Rcpt where
  post s := (p.last base s).top.cur
  rcpt s := (p.run base (Overlay.start s)).2
  obs s := (p.last base s).seen
  own s := (p.last base s).owned
  low s := (p.last base s).low
  floor s := (p.last base s).floor
  asked s := (p.last base s).asked
  wr s l := ((p.last base s).Fixed l ∧ (p.last base s).top.cur l ≠ s l) ∨
    ∃ a, l = .code a ∧ Alive s a ∧ ¬ Alive (p.last base s).top.cur a
  mv s l := if (p.last base s).Fixed l then 0 else (p.last base s).top.sum l

theorem Prog.last_ok (p : Prog Rcpt) (s : State) : (p.last base s).Ok base s :=
  p.run_ok (Overlay.start_ok base s)

theorem Prog.last_twin (p : Prog Rcpt) (h : (p.tx base).Near s f t) :
    (p.last base s).Twin s f t (p.last base t) ∧ (p.tx base).rcpt t = (p.tx base).rcpt s :=
  p.run_twin ⟨rfl, rfl, ⟨fun _ h => h, rfl⟩, trivial⟩ (Overlay.start_ok base s)
    (Overlay.start_ok base t) ⟨h.obs, h.own, h.low, h.moved, h.floor, h.alive, h.funded⟩

open Classical in
/-- **Every program over the state interface has the frame properties.** -/
theorem Prog.tx_frame (p : Prog Rcpt) : (p.tx base).Frame base := by
  have hmv : ∀ {s l}, ¬ (p.last base s).Fixed l →
      (p.tx base).mv s l = (p.last base s).top.sum l := fun h => ite_eq_right h
  constructor
  case rcpt_near => exact fun h => (p.last_twin h).2
  case marked => exact fun h l hl => (p.last_twin h).1.top.cur l (h.moved l hl)
  case free =>
    intro s f t h l hl
    have ht := (p.last_twin h).1
    have hl' : ¬ (p.last base t).Fixed l := by
      unfold Overlay.Fixed
      rw [ht.seen, ht.owned]
      exact hl
    change (p.last base t).top.cur l = _
    rw [(p.last_ok t).top.drift l hl', ht.top.sum, hmv hl]
  case unwritten =>
    intro s l hf hw
    exact Classical.byContradiction fun hne => hw (Or.inl ⟨hf, hne⟩)
  case mv_fixed => exact fun h => ite_eq_left h
  case wr_fixed =>
    rintro s l (⟨hf, _⟩ | ⟨a, rfl, ha, hd⟩)
    · exact hf
    · refine Classical.byContradiction fun hnf => ?_
      have h1 := (p.last_ok (base := base) s).top.drift _ hnf
      refine ha.elim (fun hu => hnf (Or.inl ?_)) fun hc => hd (Or.inr ?_)
      · exact (p.last_ok s).top.drained a hu fun h => hd (Or.inl h)
      · rw [h1]
        exact hc
  case spent =>
    intro s l hf
    have h1 := (p.last_ok (base := base) s).top.spent l hf
    have h2 := (p.last_ok (base := base) s).top.drift l hf
    rw [h2] at h1
    rw [hmv hf]
    exact h1
  case low_nonneg => exact fun h => (p.last_ok _).low_nonneg _ _ h
  case floor_le => exact fun s l => (p.last_ok s).floor_le l
  case funded => exact fun hs => (p.last_ok _).top.funded hs
  case asked_code => exact fun h => (p.last_ok _).asked _ h
  case payer_code =>
    intro s a hf hneg
    rw [hmv hf] at hneg
    exact (p.last_ok s).top.payer a hf hneg
  case code_fixed =>
    intro s a hw
    refine Classical.byContradiction fun hnf => ?_
    have hsame := (p.last_ok (base := base) s).top.code a hnf
    rcases hw with ⟨_, hne⟩ | ⟨a', he, ha, hd⟩
    · exact hne hsame
    · cases he
      refine ha.elim (fun hu => ?_) fun hc => hd (Or.inr (by rwa [hsame]))
      by_cases hneg : (p.last base s).top.sum (.acct a) < 0
      · exact hd (Or.inr (by rw [hsame]; exact ((p.last_ok s).top.payer a hnf hneg).2))
      · refine hd (Or.inl ?_)
        rw [(p.last_ok s).top.drift _ hnf]
        exact hu.move (Int.not_lt.mp hneg)
  case dead => exact fun ha hd => Or.inr ⟨_, rfl, ha, hd⟩
  case drained => exact fun hu hn => (p.last_ok _).top.drained _ hu hn

/-- **Schedule theorem for programs.** No assumption about the transactions is left. -/
theorem grouped_programs_eq_sequential (hbase : Funded base) (p : Nat → Prog Rcpt) (size : Nat)
    {g : Nat → Nat} {m : Nat} (hm : ∀ i, i < size → g i < m)
    (hc : Clean ⟨base, fun i => (p i).tx base, size⟩ g (fun _ => size) m) :
    let b : Batch Rcpt := ⟨base, fun i => (p i).tx base, size⟩
    (∀ i, i < size → laneRcpt b g i = seqRcpt b i) ∧
    (∀ fin, IsCommit b g m fin → ∀ l, fin l = seqState b size l) :=
  grouped_eq_sequential (b := ⟨base, fun i => (p i).tx base, size⟩)
    ⟨hbase, fun i _ => (p i).tx_frame⟩ hm hc

end GpuEvm
