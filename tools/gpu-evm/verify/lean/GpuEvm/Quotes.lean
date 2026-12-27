import Std

/-!
# Synthetic quote selection

A result consists of a count, the highest positive net with ties broken by
original position, and an error bit. An empty winner has score zero. The result
of any binary reduction tree agrees with sequential selection if it covers all
indexed inputs exactly once. Padding leaves do no work. Errors propagate even
from losing quotes. This proof uses mathematical naturals and assumes accurate
validation, original indices, gas costs and outputs.
-/

namespace GpuEvm.Quotes

structure Score where
  net : Nat
  index : Nat

def wins (a b : Score) : Prop :=
  a.net > b.net ∨ (a.net = b.net ∧ a.index ≤ b.index)

def pick (a b : Score) : Score :=
  if a.net > b.net ∨ (a.net = b.net ∧ a.index ≤ b.index) then a else b

theorem pick_comm (a b : Score) : pick a b = pick b a := by
  cases a
  cases b
  simp only [pick]
  split <;> split <;> simp only [Score.mk.injEq] <;> omega

theorem pick_assoc (a b c : Score) : pick (pick a b) c = pick a (pick b c) := by
  unfold pick
  repeat' split
  all_goals first | rfl | omega

theorem pick_wins (a b : Score) : wins (pick a b) a := by
  unfold pick wins
  split <;> omega

structure Summary where
  best : Score
  count : Nat
  bad : Bool

def empty : Summary := ⟨⟨0, 0⟩, 0, false⟩

def join (a b : Summary) : Summary :=
  ⟨pick a.best b.best, a.count + b.count, a.bad || b.bad⟩

theorem join_comm (a b : Summary) : join a b = join b a := by
  simp only [join, pick_comm a.best b.best, Nat.add_comm a.count b.count, Bool.or_comm a.bad b.bad]

theorem join_assoc (a b c : Summary) : join (join a b) c = join a (join b c) := by
  simp only [join, pick_assoc, Nat.add_assoc, Bool.or_assoc]

structure Quote where
  index : Nat
  output : Nat
  cost : Nat
  valid : Bool

def one (q : Quote) : Summary :=
  if q.valid then
    if q.output > q.cost then ⟨⟨q.output - q.cost, q.index⟩, 1, false⟩ else empty
  else ⟨⟨0, 0⟩, 0, true⟩

def scan : List Quote → Summary
  | [] => empty
  | q :: qs => join (one q) (scan qs)

private theorem empty_one (q : Quote) : join (one q) empty = one q := by
  unfold one
  split
  · split
    · rename_i h
      simp [join, empty, pick, Nat.sub_pos_of_lt h]
    · rfl
  · rfl

theorem empty_scan (qs : List Quote) : join (scan qs) empty = scan qs := by
  induction qs with
  | nil => rfl
  | cons q qs ih => rw [scan, join_assoc, ih]

theorem scan_append (xs ys : List Quote) :
    scan (xs ++ ys) = join (scan xs) (scan ys) := by
  induction xs with
  | nil => rw [List.nil_append, scan, join_comm, empty_scan]
  | cons x xs ih => rw [List.cons_append, scan, scan, ih, join_assoc]

theorem scan_perm {xs ys : List Quote} (h : xs.Perm ys) : scan xs = scan ys := by
  induction h with
  | nil => rfl
  | cons q _ ih => rw [scan, scan, ih]
  | swap a b qs => rw [scan, scan, scan, scan, ← join_assoc, join_comm (one b), join_assoc]
  | trans _ _ ih₁ ih₂ => exact ih₁.trans ih₂

inductive Tree where
  | pad
  | leaf (q : Quote)
  | node (left right : Tree)

def Tree.inputs : Tree → List Quote
  | .pad => []
  | .leaf q => [q]
  | .node l r => l.inputs ++ r.inputs

def Tree.reduce : Tree → Summary
  | .pad => empty
  | .leaf q => one q
  | .node l r => join l.reduce r.reduce

theorem tree_scan (t : Tree) : t.reduce = scan t.inputs := by
  induction t with
  | pad => rfl
  | leaf q => exact (empty_one q).symm
  | node l r ih₁ ih₂ => rw [Tree.reduce, Tree.inputs, scan_append, ih₁, ih₂]

theorem reduction_exact (t : Tree) {qs : List Quote} (h : t.inputs.Perm qs) :
    t.reduce = scan qs := (tree_scan t).trans (scan_perm h)

theorem invalid_visible {q : Quote} {qs : List Quote} (h : q ∈ qs) (bad : q.valid = false) :
    (scan qs).bad = true := by
  induction qs with
  | nil => simp at h
  | cons x xs ih =>
    rcases List.mem_cons.mp h with rfl | rest
    · simp [scan, join, one, bad]
    · simp [scan, join, ih rest]

theorem dominates {q : Quote} {qs : List Quote} (h : q ∈ qs) :
    wins (scan qs).best (one q).best := by
  induction qs with
  | nil => simp at h
  | cons x xs ih =>
    rw [scan]
    rcases List.mem_cons.mp h with rfl | rest
    · exact pick_wins _ _
    · have prev := ih rest
      have step := pick_wins (scan xs).best (one x).best
      rw [pick_comm] at step
      simp only [wins, join] at *
      omega

theorem selected {qs : List Quote} (positive : 0 < (scan qs).best.net) :
    ∃ q ∈ qs, (one q).best = (scan qs).best := by
  induction qs with
  | nil => simp [scan, empty] at positive
  | cons q qs ih =>
    simp only [scan, join, pick] at positive ⊢
    split
    · exact ⟨q, List.mem_cons_self, rfl⟩
    · rename_i h
      rw [ite_eq_right h] at positive
      obtain ⟨x, hx, same⟩ := ih positive
      exact ⟨x, List.mem_cons_of_mem _ hx, same⟩

theorem count_exact (qs : List Quote) :
    (scan qs).count = (qs.filter fun q => q.valid && decide (q.output > q.cost)).length := by
  induction qs with
  | nil => rfl
  | cons q qs ih =>
    cases hv : q.valid <;> by_cases h : q.output > q.cost <;>
      simp [scan, join, one, empty, ih, hv, h, Nat.add_comm]

theorem saturated_comparison (net best cap : Nat) (small : net ≤ cap) :
    net > min best cap ↔ net > best := by omega

end GpuEvm.Quotes
