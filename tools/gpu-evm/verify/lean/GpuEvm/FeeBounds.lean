import GpuEvm.Carry

/-!
# Bounding deferred credits

A replenished queue can process unboundedly many flights before becoming idle.
Bound the debt plus a reservation for each launch. Draining converts reservations
to exact fees. Paying on an idle device resets the debt. These results require
the host to enforce the launch limits and the GPU to return bounded fees.
-/

namespace GpuEvm.Fees

/-- The maximum number of transactions per flight is half the scheduler limit. -/
theorem flight_bound {charges : List (Nat × Nat)} (hn : charges.length ≤ 2 ^ 19)
    (caps : ∀ x, x ∈ charges → x.1 < 2 ^ 32 ∧ x.2 < 2 ^ 128) :
    (charges.map fun x => x.1 * x.2).sum ≤ 2 ^ 179 := by
  have h : ∀ v, v ∈ charges.map (fun x => x.1 * x.2) → v ≤ 2 ^ 32 * 2 ^ 128 := by
    intro v hv
    obtain ⟨x, hx, rfl⟩ := List.mem_map.mp hv
    exact Nat.mul_le_mul (Nat.le_of_lt (caps x hx).1) (Nat.le_of_lt (caps x hx).2)
  have hsum := sum_le_length_mul h
  rw [List.length_map] at hsum
  exact Nat.le_trans hsum (Nat.mul_le_mul_right _ hn)

/-- Histories of the host's queue. Only launched flights reserve capacity.
Refused work can release its reservation with a zero fee. -/
inductive Reachable : Nat → Nat → Prop where
  | empty : Reachable 0 0
  | launch {owed pending} : Reachable owed pending → pending < 4 → owed < 2 ^ 192 →
      Reachable owed (pending + 1)
  | report {owed pending fee} : Reachable owed (pending + 1) → fee ≤ 2 ^ 179 →
      Reachable (owed + fee) pending
  | pay {owed} : Reachable owed 0 → Reachable 0 0

/-- Every finite prefix is safe, including a queue that never drains fully. -/
theorem reserved_bound {owed pending : Nat} (h : Reachable owed pending) :
    pending ≤ 4 ∧ owed + pending * 2 ^ 179 < 2 ^ 192 + 4 * 2 ^ 179 := by
  induction h with
  | empty => decide
  | launch _ _ _ _ => omega
  | report _ _ _ => omega
  | pay _ _ => decide

theorem debt_bound {owed pending : Nat} (h : Reachable owed pending) : owed < 2 ^ 193 := by
  have hr := reserved_bound h
  omega

/-- Low beneficiary, bounded blind credits, and all outstanding fee debt.
The credit bound is a premise about metering and the number of credits,
independent of the debt bound for an unbounded stream of flights. -/
theorem low_credit_exact {base credits owed pending : Nat}
    (hb : base < 2 ^ 255) (hc : credits ≤ 2 ^ 246) (h : Reachable owed pending) :
    (base + credits + owed) % 2 ^ 256 = base + credits + owed := by
  have hd := debt_bound h
  exact Nat.mod_eq_of_lt (by omega)

end GpuEvm.Fees
