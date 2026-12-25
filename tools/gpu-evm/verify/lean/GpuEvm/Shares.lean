import Std

/-!
# Shares of a base balance

`Clean.budget` compares needs in wei. The kernels compare 32-bit words: `pay_share` of
`shaders/state.h` rounds a need up to units of `2 ^ k` wei, `pay_budget` rounds the base balance down,
and `mark_payer` of `shaders/settle.metal` compares the sum of the shares with the budget. The theorem
holds for every `k`, so the choice of `pay_shift` is a question of precision only.
-/

namespace GpuEvm

/-- `pay_share`: `need` wei in units of `2 ^ k`, rounded up. -/
def share (k need : Nat) : Nat := need / 2 ^ k + if need / 2 ^ k * 2 ^ k = need then 0 else 1

/-- `pay_budget`: the whole units of the base balance. -/
def budget (k base : Nat) : Nat := base / 2 ^ k

theorem need_le_share (k need : Nat) : need ≤ share k need * 2 ^ k := by
  have hsum := Nat.div_add_mod need (2 ^ k)
  have hlt := Nat.mod_lt need (Nat.two_pow_pos k)
  rw [Nat.mul_comm] at hsum
  unfold share
  split
  · rw [Nat.add_zero]
    omega
  · rw [Nat.add_mul, Nat.one_mul]
    omega

theorem needs_le_shares (k : Nat) :
    ∀ needs : List Nat, needs.sum ≤ (needs.map (share k)).sum * 2 ^ k
  | [] => Nat.zero_le _
  | need :: needs => by
    rw [List.map_cons, List.sum_cons, List.sum_cons, Nat.add_mul]
    exact Nat.add_le_add (need_le_share k need) (needs_le_shares k needs)

/-- Shares that fit into the budget stand for needs that fit into the base balance. -/
theorem needs_le_base {k base : Nat} {needs : List Nat}
    (h : (needs.map (share k)).sum ≤ budget k base) : needs.sum ≤ base :=
  Nat.le_trans (needs_le_shares k needs)
    (Nat.le_trans (Nat.mul_le_mul_right _ h) (Nat.div_mul_le_self base _))

/-- The largest share of a group is the share of its largest need, so one word per account is enough. -/
theorem share_mono {k need need' : Nat} (h : need ≤ need') : share k need ≤ share k need' := by
  have hq := Nat.div_le_div_right (c := 2 ^ k) h
  unfold share
  split <;> split
  · omega
  · omega
  · rename_i h1 h2
    have hle := Nat.div_mul_le_self need (2 ^ k)
    by_cases he : need / 2 ^ k = need' / 2 ^ k
    · rw [he] at h1 hle
      omega
    · omega
  · omega

end GpuEvm
