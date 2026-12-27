import GpuEvm.Schedule

/-!
# The mark and check passes

`settle.metal` decides with one word per cell which groups conflict. This file models the two
passes at one location, for every order of the atomic operations.

* A writer or spender exchanges the writer cell. Observers touch SEEN and
  creditors (including payers) touch ADD. A payer without a budget entry
  is promoted to SPEND for these passes.
* After a barrier, non-writing observers and payers check the last writer.
  Observers check ADD and creditors check SEEN. Any mismatch reports a pair.

This models the pairwise checks. The aggregate payer budget is an independent
premise of `clean_of_silent`. A promotion can cause a conservative extra merge.
-/

namespace GpuEvm

def Flags.writer (a : Flags) : Prop := a.write ∨ a.spend
def Flags.creditor (a : Flags) : Prop := a.add ∨ a.pay

/-- A payer without a budget entry marks the writer cell instead of ADD. -/
def Flags.promote (a : Flags) (fallback : Prop) : Flags :=
  { a with spend := a.spend ∨ (a.pay ∧ fallback), pay := a.pay ∧ ¬ fallback }

theorem Flags.promote_conflict {a b : Flags} {x y : Prop} (h : a.Conflict b) :
    (a.promote x).Conflict (b.promote y) := by
  simp only [Conflict, Hits, promote] at *
  grind

/-- What the mark pass leaves at one location. `f k` is the record of group `k`. `none` means that
the cell holds no word of the current epoch. -/
structure Marks (f : Nat → Flags) where
  /-- The writers in the order in which their exchanges took effect. -/
  chain : List Nat
  chain_iff : ∀ k, k ∈ chain ↔ (f k).writer
  /-- Content of `GE_CELL_SEEN`: one of the observers, whichever store came last. -/
  seen : Option Nat
  seen_obs : ∀ k, seen = some k → (f k).obs
  seen_some : ∀ k, (f k).obs → ∃ o, seen = some o
  /-- Content of `GE_CELL_ADD`: one of the blind creditors. -/
  credit : Option Nat
  credit_add : ∀ k, credit = some k → (f k).creditor
  credit_some : ∀ k, (f k).creditor → ∃ a, credit = some a

/-- `b` exchanged the writer cell directly after `a`. -/
inductive Adjacent : List Nat → Nat → Nat → Prop where
  | head (a b : Nat) (l : List Nat) : Adjacent (a :: b :: l) a b
  | tail {l : List Nat} {a b : Nat} (x : Nat) (h : Adjacent l a b) : Adjacent (x :: l) a b

/-- The pairs that the two passes report. -/
inductive Reported {f : Nat → Flags} (m : Marks f) : Nat → Nat → Prop where
  /-- mark: the exchange returned another writer of this epoch. -/
  | exchange {a b : Nat} (h : Adjacent m.chain a b) (hne : b ≠ a) : Reported m b a
  /-- check: an observer that is no writer finds another group in the writer cell. -/
  | writer {o w : Nat} (ho : (f o).obs) (hn : ¬ (f o).writer) (hw : m.chain.getLast? = some w)
      (hne : o ≠ w) : Reported m o w
  /-- check_payer compares the writer with a payer that has a budget entry. -/
  | payer {p w : Nat} (hp : (f p).pay) (hw : m.chain.getLast? = some w) (hne : p ≠ w) :
      Reported m p w
  /-- check: an observer finds another group in `GE_CELL_ADD`. -/
  | creditor {o a : Nat} (ho : (f o).obs) (ha : m.credit = some a) (hne : o ≠ a) :
      Reported m o a
  /-- check: a creditor finds another group in `GE_CELL_SEEN`. -/
  | observer {a o : Nat} (ha : (f a).creditor) (ho : m.seen = some o) (hne : a ≠ o) :
      Reported m a o

/-- The groups that the union-find of the host puts together: the equivalence closure of the
reported pairs. -/
inductive Joined (r : Nat → Nat → Prop) : Nat → Nat → Prop where
  | refl (a : Nat) : Joined r a a
  | pair {a b : Nat} (h : r a b) : Joined r a b
  | symm {a b : Nat} (h : Joined r a b) : Joined r b a
  | trans {a b c : Nat} (h : Joined r a b) (h' : Joined r b c) : Joined r a c

theorem Joined.mono {r r' : Nat → Nat → Prop} (hr : ∀ a b, r a b → r' a b) {a b : Nat}
    (h : Joined r a b) : Joined r' a b := by
  induction h with
  | refl a => exact .refl a
  | pair h => exact .pair (hr _ _ h)
  | symm _ ih => exact .symm ih
  | trans _ _ ih ih' => exact .trans ih ih'

/-- Without pairs, the union-find joins nothing. -/
theorem Joined.eq_of_silent {r : Nat → Nat → Prop} (hr : ∀ a b, ¬ r a b) {a b : Nat}
    (h : Joined r a b) : a = b := by
  induction h with
  | refl a => rfl
  | pair h => exact absurd h (hr _ _)
  | symm _ ih => exact ih.symm
  | trans _ _ ih ih' => exact ih.trans ih'

theorem Adjacent.mem {l : List Nat} {a b : Nat} (h : Adjacent l a b) : a ∈ l ∧ b ∈ l := by
  induction h with
  | head a b l => simp
  | tail x _ ih => exact ⟨List.mem_cons_of_mem x ih.1, List.mem_cons_of_mem x ih.2⟩

/-- Every writer is joined with the last one through the chain of exchanges. -/
theorem joined_last {r : Nat → Nat → Prop} :
    ∀ {l : List Nat}, (∀ a b, Adjacent l a b → b ≠ a → r b a) →
      ∀ {w z : Nat}, w ∈ l → l.getLast? = some z → Joined r w z
  | [], _, _, _, hw, _ => absurd hw List.not_mem_nil
  | [x], _, w, z, hw, hz => by
    have h1 : w = x := List.mem_singleton.mp hw
    have h2 : x = z := by simpa using hz
    exact (h1.trans h2) ▸ .refl _
  | x :: y :: l, hr, w, z, hw, hz => by
    have hr' : ∀ a b, Adjacent (y :: l) a b → b ≠ a → r b a := fun a b h => hr a b (.tail x h)
    have hz' : (y :: l).getLast? = some z := by simpa using hz
    have hy : Joined r y z := joined_last hr' List.mem_cons_self hz'
    rcases List.mem_cons.mp hw with rfl | hw
    · by_cases he : y = w
      · exact he ▸ hy
      · exact .trans (.symm (.pair (hr w y (.head w y l) he))) hy
    · exact joined_last hr' hw hz'

section Location
variable {f : Nat → Flags} (m : Marks f)

theorem Marks.last_write {w : Nat} (h : m.chain.getLast? = some w) : (f w).writer :=
  (m.chain_iff w).mp (List.mem_of_getLast? h)

theorem Marks.writer_joined {w z : Nat} (hw : (f w).writer) (hz : m.chain.getLast? = some z) :
    Joined (Reported m) w z :=
  joined_last (fun _ _ h hne => .exchange h hne) ((m.chain_iff w).mpr hw) hz

theorem Marks.last_of_write {w : Nat} (hw : (f w).writer) : ∃ z, m.chain.getLast? = some z := by
  have hm := (m.chain_iff w).mpr hw
  cases hc : m.chain.getLast? with
  | some z => exact ⟨z, rfl⟩
  | none =>
    rw [List.getLast?_eq_none_iff.mp hc] at hm
    exact absurd hm List.not_mem_nil

/-- An observer is joined with the last writer. -/
theorem Marks.observer_writer {o z : Nat} (ho : (f o).obs) (hz : m.chain.getLast? = some z) :
    Joined (Reported m) o z := by
  by_cases hw : (f o).writer
  · exact m.writer_joined hw hz
  · by_cases h : o = z
    · exact h ▸ .refl o
    · exact .pair (.writer ho hw hz h)

/-- An observer is joined with the creditor that `GE_CELL_ADD` holds. -/
theorem Marks.observer_creditor {o a : Nat} (ho : (f o).obs) (ha : m.credit = some a) :
    Joined (Reported m) o a := by
  by_cases h : o = a
  · exact h ▸ .refl o
  · exact .pair (.creditor ho ha h)

/-- A creditor is joined with the observer that `GE_CELL_SEEN` holds. -/
theorem Marks.creditor_observer {a o : Nat} (ha : (f a).creditor) (ho : m.seen = some o) :
    Joined (Reported m) a o := by
  by_cases h : a = o
  · exact h ▸ .refl a
  · exact .pair (.observer ha ho h)

/-- A creditor and an observer meet through the two groups that the cells hold. -/
theorem Marks.credit_obs {a o : Nat} (ha : (f a).creditor) (ho : (f o).obs) :
    Joined (Reported m) a o := by
  obtain ⟨o', ho'⟩ := m.seen_some o ho
  obtain ⟨a', ha'⟩ := m.credit_some a ha
  have h1 := m.creditor_observer ha ho'
  have h2 := m.observer_creditor (m.seen_obs o' ho') ha'
  have h3 := m.observer_creditor ho ha'
  exact .trans (.trans h1 h2) (.symm h3)


theorem Marks.writer_obs {x y : Nat} (hx : (f x).writer) (hy : (f y).obs) :
    Joined (Reported m) x y := by
  obtain ⟨z, hz⟩ := m.last_of_write hx
  exact .trans (m.writer_joined hx hz) (.symm (m.observer_writer hy hz))

theorem Marks.writers {x y : Nat} (hx : (f x).writer) (hy : (f y).writer) :
    Joined (Reported m) x y := by
  obtain ⟨z, hz⟩ := m.last_of_write hx
  exact .trans (m.writer_joined hx hz) (.symm (m.writer_joined hy hz))

theorem Marks.writer_pay {x y : Nat} (hx : (f x).writer) (hy : (f y).pay) :
    Joined (Reported m) x y := by
  obtain ⟨z, hz⟩ := m.last_of_write hx
  refine .trans (m.writer_joined hx hz) ?_
  by_cases he : y = z
  · exact he ▸ .refl y
  · exact .symm (.pair (.payer hy hz he))

theorem Marks.hits_joined (hwo : ∀ k, (f k).write → (f k).obs) {x y : Nat}
    (h : (f x).Hits (f y)) : Joined (Reported m) x y := by
  rcases h with ⟨hw, ho | hs | hp | ha⟩ | ⟨hs, ho | hs' | hp⟩ | ⟨hp | ha, ho⟩
  · exact m.writer_obs (Or.inl hw) ho
  · exact m.writers (Or.inl hw) (Or.inr hs)
  · exact m.writer_pay (Or.inl hw) hp
  · exact .symm (m.credit_obs (Or.inl ha) (hwo x hw))
  · exact m.writer_obs (Or.inr hs) ho
  · exact m.writers (Or.inr hs) (Or.inr hs')
  · exact m.writer_pay (Or.inr hs) hp
  · exact m.credit_obs (Or.inr hp) ho
  · exact m.credit_obs (Or.inl ha) ho

/-- Every pairwise conflict lies in one connected component of the reported edges. -/
theorem Marks.conflict_joined (hwo : ∀ k, (f k).write → (f k).obs) {x y : Nat}
    (h : (f x).Conflict (f y)) : Joined (Reported m) x y := by
  rcases h with h | h
  · exact m.hits_joined hwo h
  · exact .symm (m.hits_joined hwo h)

/-- Every edge names distinct groups that conflict under the effective flags. -/
theorem Reported.conflict (hwo : ∀ k, (f k).write → (f k).obs) {x y : Nat} (h : Reported m x y) :
    x ≠ y ∧ (f x).Conflict (f y) := by
  have hx := hwo x
  have hy := hwo y
  cases h with
  | exchange h hne =>
    obtain ⟨ha, hb⟩ := h.mem
    have hw := (m.chain_iff x).mp hb
    have hw' := (m.chain_iff y).mp ha
    simp only [Flags.Conflict, Flags.Hits, Flags.writer] at *
    grind
  | writer ho _ hw hne =>
    have hw' := m.last_write hw
    simp only [Flags.Conflict, Flags.Hits, Flags.writer] at *
    grind
  | payer hp hw hne =>
    have hw' := m.last_write hw
    simp only [Flags.Conflict, Flags.Hits, Flags.writer] at *
    grind
  | creditor ho ha hne =>
    have ha' := m.credit_add y ha
    simp only [Flags.Conflict, Flags.Hits, Flags.creditor] at *
    grind
  | observer ha ho hne =>
    have ho' := m.seen_obs y ho
    simp only [Flags.Conflict, Flags.Hits, Flags.creditor] at *
    grind

theorem Marks.silent (hwo : ∀ k, (f k).write → (f k).obs) (hs : ∀ x y, ¬ Reported m x y)
    {x y : Nat} (hne : x ≠ y) : ¬ (f x).Conflict (f y) :=
  fun h => hne ((m.conflict_joined hwo h).eq_of_silent hs)

end Location

/-- Silence plus a successful aggregate budget check gives both fields of Clean. -/
theorem clean_of_silent {Rcpt : Type} {b : Batch Rcpt} {g c : Nat → Nat} {n : Nat}
    (fallback : Nat → Loc → Prop)
    (m : ∀ l, Marks fun k => (laneRec b g k (c k) l).promote (fallback k l))
    (hs : ∀ l x y, ¬ Reported (m l) x y)
    (budget : ∀ k k' l, k ≠ k' → (laneRec b g k (c k) l).pay → (laneRec b g k' (c k') l).pay →
      needs b g c n l ≤ (b.base l).bal) : Clean b g c n :=
  ⟨fun _ _ l hne h => (m l).silent (fun _ hw => hw.1) (hs l) hne (Flags.promote_conflict h),
    budget⟩

end GpuEvm
