import Std

/-!
# Reusing an account index

A probe sees a bounded sequence of empty entries or tagged record positions.
An address is represented by its exact identity. The payload represents all
other account fields. If every address at every position matches, any such
probe gives the same answer after replacing all payloads. This is independent
of the hash function, collisions, probing order and the particular old state.

The valid-index hypothesis is essential. Recovery after a failed submission
or load must rebuild. A change of seed, table layout or index requires a new
validity argument. Slots and code are rebuilt independently.
-/

namespace GpuEvm.Reload

structure Row where
  address : Nat
  payload : Nat

abbrev Entry := Option (Nat × Nat)

/-- Short-circuit comparison in record order, including equal lengths. -/
def matchesAll : List Row → List Row → Bool
  | [], [] => true
  | a :: as, b :: bs => a.address == b.address && matchesAll as bs
  | _, _ => false

theorem matches_iff (old next : List Row) :
    matchesAll old next = true ↔ old.map Row.address = next.map Row.address := by
  induction old generalizing next with
  | nil => cases next <;> simp [matchesAll]
  | cons a as ih => cases next <;> simp [matchesAll, ih]

/-- The caller supplies at most the probe limit in circular index order. -/
def probe (keys : List Nat) (address tag : Nat) : List Entry → Option Nat
  | [] => none
  | none :: _ => none
  | some (storedTag, pos) :: rest =>
    if storedTag == tag && keys[pos]? == some address then some pos
    else probe keys address tag rest

structure Index where
  tag : Nat → Nat
  entries : Nat → List Entry

def lookup (index : Index) (rows : List Row) (address : Nat) : Option Nat :=
  probe (rows.map Row.address) address (index.tag address) (index.entries address)

/-- Every occupied position is reachable, and no positive hit is spurious. -/
def Valid (index : Index) (rows : List Row) : Prop :=
  ∀ address pos, lookup index rows address = some pos ↔
    (rows.map Row.address)[pos]? = some address

theorem unchanged_probe (index : Index) (old next : List Row) (address : Nat)
    (same : matchesAll old next = true) :
    lookup index next address = lookup index old address := by
  simp only [lookup, (matches_iff old next).mp same]

theorem preserves_validity (index : Index) (old next : List Row)
    (valid : Valid index old) (same : matchesAll old next = true) : Valid index next := by
  intro address pos
  rw [unchanged_probe index old next address same, valid address pos,
      (matches_iff old next).mp same]

theorem no_duplicate (index : Index) (rows : List Row) (valid : Valid index rows)
    (i j address : Nat) (hi : (rows.map Row.address)[i]? = some address)
    (hj : (rows.map Row.address)[j]? = some address) : i = j := by
  exact Option.some.inj (((valid address i).mpr hi).symm.trans ((valid address j).mpr hj))

/-- The old index now returns the new payload for every account. -/
theorem fresh_read (index : Index) (old next : List Row)
    (valid : Valid index old) (same : matchesAll old next = true)
    (pos : Nat) (rec' : Row) (atPos : next[pos]? = some rec') :
    ((lookup index next rec'.address).bind fun i => next[i]?.map Row.payload) =
      some rec'.payload := by
  have hit := (preserves_validity index old next valid same rec'.address pos).mpr
    (by simp [atPos])
  simp [hit, atPos]

/-- A count and the endpoint addresses alone would miss an interior swap. -/
theorem interior_swap :
    matchesAll [⟨1, 0⟩, ⟨2, 0⟩, ⟨3, 0⟩, ⟨4, 0⟩]
      [⟨1, 0⟩, ⟨3, 0⟩, ⟨2, 0⟩, ⟨4, 0⟩] = false := by
  rfl

/-- The first pass updates only payloads of plain accounts. It never
changes an address, including when a late mismatch forces a rebuild. -/
theorem prefix_preserves_keys (rows : List Row) (update : Row → Nat) :
    (rows.map (fun row => { row with payload := update row })).map Row.address =
      rows.map Row.address := by
  simp [List.map_map, Function.comp_def]

/-- Half-open span maintained by the first pass. -/
def span (complex : Nat → Bool) (limit : Nat) : Nat → Nat × Nat
  | 0 => (limit, 0)
  | n + 1 =>
    let prev := span complex limit n
    if complex n then (min prev.1 n, n + 1) else prev

theorem span_covers (complex : Nat → Bool) (limit n : Nat) (hn : n ≤ limit) :
    (span complex limit n).2 ≤ n ∧
    ∀ i, i < n → complex i = true →
      (span complex limit n).1 ≤ i ∧ i < (span complex limit n).2 := by
  induction n with
  | zero => simp [span]
  | succ n ih =>
    obtain ⟨bound, covers⟩ := ih (by omega)
    simp only [span]
    split
    · refine ⟨Nat.le_refl _, ?_⟩
      intro i hi hc
      by_cases last : i = n
      · subst i
        exact ⟨Nat.min_le_right _ _, hi⟩
      · exact ⟨Nat.le_trans (Nat.min_le_left _ _) (covers i (by omega) hc).1, hi⟩
    · rename_i plain
      refine ⟨by omega, ?_⟩
      intro i hi hc
      have ne : i ≠ n := by
        intro h
        exact plain (h ▸ hc)
      exact covers i (by omega) hc

/-- A complex record is handled in the bounded second pass exactly when
it was skipped by the plain-record update. The second pass is empty if
all records are plain. -/
theorem second_pass (complex : Nat → Bool) (limit i : Nat) (hi : i < limit) :
    ((span complex limit limit).1 ≤ i ∧ i < (span complex limit limit).2 ∧
      complex i = true) ↔ complex i = true := by
  refine ⟨fun h => h.2.2, fun h => ?_⟩
  obtain ⟨lower, upper⟩ := (span_covers complex limit limit (Nat.le_refl limit)).2 i hi h
  exact ⟨lower, upper, h⟩

end GpuEvm.Reload
