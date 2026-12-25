import GpuEvm.Schedule

/-!
# The mark and check passes

`settle.metal` decides with one word per cell which groups conflict. This file models the two
passes at one location, for every order in which the device executes the atomic operations.

* mark: a writer exchanges the writer cell (`GE_CELL_BAL`, `GE_CELL_CODE`, or the cell of a slot)
  and learns the previous writer. Observers, writers included, store their group in
  `GE_CELL_SEEN`, blind creditors store theirs in `GE_CELL_ADD`.
* check, after a barrier: an observer that did not write compares the writer cell with its own
  group. Every observer, writers included, compares `GE_CELL_ADD`, and a creditor compares
  `GE_CELL_SEEN`. Every mismatch is a reported pair.

A slot and the code of an account have only a writer cell. They are the case without creditors.
The encoding of the cells (epoch and group in one word) is checked in `../smt`.
-/

namespace GpuEvm

/-- What the mark pass leaves at one location. `f k` is the record of group `k`. `none` means that
the cell holds no word of the current epoch. -/
structure Marks (f : Nat → Flags) where
  /-- The writers in the order in which their exchanges took effect. -/
  chain : List Nat
  chain_iff : ∀ k, k ∈ chain ↔ (f k).write
  /-- Content of `GE_CELL_SEEN`: one of the observers, whichever store came last. -/
  seen : Option Nat
  seen_obs : ∀ k, seen = some k → (f k).obs
  seen_some : ∀ k, (f k).obs → ∃ o, seen = some o
  /-- Content of `GE_CELL_ADD`: one of the blind creditors. -/
  credit : Option Nat
  credit_add : ∀ k, credit = some k → (f k).add
  credit_some : ∀ k, (f k).add → ∃ a, credit = some a

/-- `b` exchanged the writer cell directly after `a`. -/
inductive Adjacent : List Nat → Nat → Nat → Prop where
  | head (a b : Nat) (l : List Nat) : Adjacent (a :: b :: l) a b
  | tail {l : List Nat} {a b : Nat} (x : Nat) (h : Adjacent l a b) : Adjacent (x :: l) a b

/-- The pairs that the two passes report. -/
inductive Reported {f : Nat → Flags} (m : Marks f) : Nat → Nat → Prop where
  /-- mark: the exchange returned another writer of this epoch. -/
  | exchange {a b : Nat} (h : Adjacent m.chain a b) (hne : b ≠ a) : Reported m b a
  /-- check: an observer that is no writer finds another group in the writer cell. -/
  | writer {o w : Nat} (ho : (f o).obs) (hn : ¬ (f o).write) (hw : m.chain.getLast? = some w)
      (hne : o ≠ w) : Reported m o w
  /-- check: an observer finds another group in `GE_CELL_ADD`. -/
  | creditor {o a : Nat} (ho : (f o).obs) (ha : m.credit = some a) (hne : o ≠ a) :
      Reported m o a
  /-- check: a creditor finds another group in `GE_CELL_SEEN`. -/
  | observer {a o : Nat} (ha : (f a).add) (ho : m.seen = some o) (hne : a ≠ o) :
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

theorem Marks.last_write {w : Nat} (h : m.chain.getLast? = some w) : (f w).write :=
  (m.chain_iff w).mp (List.mem_of_getLast? h)

theorem Marks.writer_joined {w z : Nat} (hw : (f w).write) (hz : m.chain.getLast? = some z) :
    Joined (Reported m) w z :=
  joined_last (fun _ _ h hne => .exchange h hne) ((m.chain_iff w).mpr hw) hz

theorem Marks.last_of_write {w : Nat} (hw : (f w).write) : ∃ z, m.chain.getLast? = some z := by
  have hm := (m.chain_iff w).mpr hw
  cases hc : m.chain.getLast? with
  | some z => exact ⟨z, rfl⟩
  | none =>
    rw [List.getLast?_eq_none_iff.mp hc] at hm
    exact absurd hm List.not_mem_nil

/-- An observer is joined with the last writer. -/
theorem Marks.observer_writer {o z : Nat} (ho : (f o).obs) (hz : m.chain.getLast? = some z) :
    Joined (Reported m) o z := by
  by_cases hw : (f o).write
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
theorem Marks.creditor_observer {a o : Nat} (ha : (f a).add) (ho : m.seen = some o) :
    Joined (Reported m) a o := by
  by_cases h : a = o
  · exact h ▸ .refl a
  · exact .pair (.observer ha ho h)

/-- A creditor and an observer meet through the two groups that the cells hold. -/
theorem Marks.credit_obs {a o : Nat} (ha : (f a).add) (ho : (f o).obs) :
    Joined (Reported m) a o := by
  obtain ⟨o', ho'⟩ := m.seen_some o ho
  obtain ⟨a', ha'⟩ := m.credit_some a ha
  have h1 := m.creditor_observer ha ho'
  have h2 := m.observer_creditor (m.seen_obs o' ho') ha'
  have h3 := m.observer_creditor ho ha'
  exact .trans (.trans h1 h2) (.symm h3)

/-- **The pairs are complete.** Any two groups that conflict at the location end in the same set
of the union-find. In particular every group that touches a written location is merged with all
of its writers. -/
theorem Marks.conflict_joined (hwo : ∀ k, (f k).write → (f k).obs) {x y : Nat}
    (h : (f x).Conflict (f y)) : Joined (Reported m) x y := by
  have write_obs : ∀ {a b : Nat}, (f a).write → (f b).obs → Joined (Reported m) a b := by
    intro a b ha hb
    obtain ⟨z, hz⟩ := m.last_of_write ha
    exact .trans (m.writer_joined ha hz) (.symm (m.observer_writer hb hz))
  rcases h with ⟨hw, ho | ha⟩ | ⟨hw, ho | ha⟩ | ⟨ha, ho⟩ | ⟨ha, ho⟩
  · exact write_obs hw ho
  · exact .symm (m.credit_obs ha (hwo x hw))
  · exact .symm (write_obs hw ho)
  · exact m.credit_obs ha (hwo y hw)
  · exact m.credit_obs ha ho
  · exact .symm (m.credit_obs ha ho)

/-- **The pairs are real.** Every reported pair names two different groups that conflict, so the
host never merges groups without need and every failing round makes progress. -/
theorem Reported.conflict (hwo : ∀ k, (f k).write → (f k).obs) {x y : Nat} (h : Reported m x y) :
    x ≠ y ∧ (f x).Conflict (f y) := by
  cases h with
  | exchange h hne =>
    obtain ⟨ha, hb⟩ := h.mem
    exact ⟨hne, Or.inl ⟨(m.chain_iff x).mp hb, Or.inl (hwo y ((m.chain_iff y).mp ha))⟩⟩
  | writer ho _ hw hne => exact ⟨hne, Or.inr (Or.inl ⟨m.last_write hw, Or.inl ho⟩)⟩
  | creditor ho ha hne => exact ⟨hne, Or.inr (Or.inr (Or.inr ⟨m.credit_add y ha, ho⟩))⟩
  | observer ha ho hne => exact ⟨hne, Or.inr (Or.inr (Or.inl ⟨ha, m.seen_obs y ho⟩))⟩

/-- A location without a reported pair has no conflict. -/
theorem Marks.silent (hwo : ∀ k, (f k).write → (f k).obs) (hs : ∀ x y, ¬ Reported m x y)
    {x y : Nat} (hne : x ≠ y) : ¬ (f x).Conflict (f y) :=
  fun h => hne ((m.conflict_joined hwo h).eq_of_silent hs)

end Location

variable {Loc Val Rcpt : Type}

theorem laneRec_obs_of_write {b : Batch Loc Val Rcpt} {g : Nat → Nat} {k n : Nat} {l : Loc}
    (h : (laneRec b g k n l).write) : (laneRec b g k n l).obs := by
  rcases h with hw | ⟨ho, _⟩
  · exact Or.inr hw
  · exact Or.inl ho

/-- **A silent check is a clean round.** When the two passes report no pair at any location, the
schedule theorem applies. -/
theorem clean_of_silent {b : Batch Loc Val Rcpt} {g c : Nat → Nat}
    (m : ∀ l, Marks fun k => laneRec b g k (c k) l) (hs : ∀ l x y, ¬ Reported (m l) x y) :
    Clean b g c :=
  fun _ _ l hne => (m l).silent (fun _ => laneRec_obs_of_write) (hs l) hne

end GpuEvm
