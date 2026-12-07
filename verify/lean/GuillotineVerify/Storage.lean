import Std

namespace GuillotineVerify.Storage

/-- Fibonacci hash bucket slot calculation from `src/preprocessor/dispatch_jump_table.zig`:
    `slot(key, shift) = (key *% 0x9E3779B1) >>> shift` where `shift = 32 - log2(cap)`. -/
def jumpTableSlot (key : BitVec 32) (log2Cap : Nat) : BitVec 32 :=
  (key * 0x9E3779B1#32) >>> (32 - log2Cap)

theorem jumpTableSlot_lt_cap (key : BitVec 32) (log2Cap : Nat)
    (hlo : 1 ≤ log2Cap) (hhi : log2Cap ≤ 31) :
    (jumpTableSlot key log2Cap).toNat < 2 ^ log2Cap := by
  unfold jumpTableSlot
  rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
  have hlt : (key * 0x9E3779B1#32).toNat < 2 ^ 32 := (key * 0x9E3779B1#32).isLt
  have hpow : 2 ^ 32 = 2 ^ log2Cap * 2 ^ (32 - log2Cap) := by
    rw [← Nat.pow_add, Nat.add_sub_cancel' (by omega)]
  rw [hpow] at hlt
  exact Nat.div_lt_of_lt_mul (by rwa [Nat.mul_comm])

/-- Abstract model of `SlotStore` zero/non-zero counter update (`adjustNonZero`). -/
def adjustNonZero (count : Nat) (before after : BitVec 256) : Nat :=
  if (before == 0#256) == (after == 0#256) then count
  else if after != 0#256 then count + 1
  else count - 1

theorem adjustNonZero_same_zero (count : Nat) (a b : BitVec 256)
    (h : (a == 0#256) = (b == 0#256)) :
    adjustNonZero count a b = count := by
  unfold adjustNonZero
  simp [h]

theorem adjustNonZero_zero_to_nonzero (count : Nat) (after : BitVec 256) (h : after ≠ 0#256) :
    adjustNonZero count 0#256 after = count + 1 := by
  unfold adjustNonZero
  have h1 : (after == 0#256) = false := beq_false_of_ne h
  have h2 : (after != 0#256) = true := by simp [bne, h1]
  simp [h1, h2]

theorem adjustNonZero_nonzero_to_zero (count : Nat) (before : BitVec 256) (h : before ≠ 0#256) :
    adjustNonZero count before 0#256 = count - 1 := by
  unfold adjustNonZero
  have h1 : (before == 0#256) = false := beq_false_of_ne h
  simp [h1]

/-- Undoing a `put` restores the exact `non_zero` counter. -/
theorem adjustNonZero_restore_inverse (count : Nat) (before after : BitVec 256)
    (hpos : before ≠ 0#256 → 1 ≤ count) :
    adjustNonZero (adjustNonZero count before after) after before = count := by
  by_cases hb : before = 0#256
  · subst hb
    by_cases ha : after = 0#256
    · subst ha; simp [adjustNonZero]
    · rw [adjustNonZero_zero_to_nonzero count after ha,
          adjustNonZero_nonzero_to_zero (count + 1) after ha]
      omega
  · have hc : 1 ≤ count := hpos hb
    by_cases ha : after = 0#256
    · subst ha
      rw [adjustNonZero_nonzero_to_zero count before hb,
          adjustNonZero_zero_to_nonzero (count - 1) before hb]
      omega
    · have h1 : (before == 0#256) = false := beq_false_of_ne hb
      have h2 : (after == 0#256) = false := beq_false_of_ne ha
      rw [adjustNonZero_same_zero count before after (by simp [h1, h2]),
          adjustNonZero_same_zero count after before (by simp [h1, h2])]

/-- Abstract model of `AccessList` append-only warm set and checkpoint/revert. -/
def warmSetRevert (entries : List α) (mark : Nat) : List α :=
  entries.take mark

theorem warmSetRevert_after_append (base extra : List α) :
    warmSetRevert (base ++ extra) base.length = base := by
  unfold warmSetRevert
  simp

theorem warmSetRevert_idempotent (entries : List α) (mark : Nat) :
    warmSetRevert (warmSetRevert entries mark) mark = warmSetRevert entries mark := by
  unfold warmSetRevert
  rw [List.take_take, Nat.min_self]

theorem warmSetRevert_nested (base extra1 extra2 : List α) :
    warmSetRevert (warmSetRevert (base ++ extra1 ++ extra2) (base.length + extra1.length)) base.length = base := by
  unfold warmSetRevert
  have hlen : (base ++ extra1).length = base.length + extra1.length := List.length_append
  rw [← hlen, List.take_left, List.take_left]

/-- Abstract model of `UndoLog` snapshot rewind: truncating back to `mark` leaves the prefix intact. -/
theorem undoLog_rewind_length (log extra : List α) :
    (warmSetRevert (log ++ extra) log.length).length = log.length := by
  rw [warmSetRevert_after_append]

-- ============================================================================
-- Inline Transient Storage SoA (`database.zig:TransientInlineStore`)
-- ============================================================================

/-- For any deterministic tag hash `tag : α → UInt64`, pre-filtering an inline SoA
    slot scan by `tag k == tag s` before checking `k == s` is exact: equal keys
    never miss, and hash collisions can never produce false hits. -/
theorem transientInline_tagFilter_iff (tag : α → UInt64) (k s : α) :
    (tag k = tag s ∧ k = s) ↔ k = s := by
  constructor
  · intro ⟨_, hks⟩; exact hks
  · intro hks; subst hks; exact ⟨rfl, rfl⟩

/-- Swap-remove model for `restoreTransientInline`: deleting index `i < len` by
    overwriting it with `last = len - 1` keeps every other live index `j ≠ i`
    reachable in `0 .. len - 2` with its identical value. -/
theorem transientInline_swapRemove_preserves (a : Nat → α) (len i j : Nat)
    (hi : i < len) (hj : j < len) (hne : j ≠ i) :
    let last := len - 1
    let a' : Nat → α := fun idx => if idx = i then a last else a idx
    ∃ j' < last, a' j' = a j := by
  intro last a'
  by_cases hlast : j = last
  · refine ⟨i, by omega, ?_⟩
    simp [a', hlast]
  · refine ⟨j, by omega, ?_⟩
    simp [a', hne]

end GuillotineVerify.Storage
