import Std

/-!
# Carry propagation for quote costs

The quote reducer multiplies 32-bit digits by a single 32-bit factor and
adds two 256-bit costs. Both operations normalize a list of coefficients
in increasing digit order. The same proof covers any number of digits,
including the eight words used on the device. The bounds below explain
when the temporary and carry each fit the implementation's machine word.
-/

namespace GpuEvm.Costs

def base : Nat := 2 ^ 32

def value : List Nat → Nat
  | [] => 0
  | d :: ds => d + base * value ds

/-- Low words packed together, and the carry leaving the last word. -/
def propagate : List Nat → Nat → Nat × Nat
  | [], c => (0, c)
  | d :: ds, c =>
    let wide := d + c
    let next := propagate ds (wide / base)
    (wide % base + base * next.1, next.2)

theorem exact_value (ds : List Nat) (c : Nat) :
    (propagate ds c).1 + base ^ ds.length * (propagate ds c).2 = value ds + c := by
  induction ds generalizing c with
  | nil => simp [propagate, value]
  | cons d ds ih =>
    simp only [propagate, List.length_cons, value, Nat.pow_succ']
    rw [Nat.mul_assoc, Nat.add_assoc, ← Nat.mul_add, ih]
    have h := Nat.mod_add_div (d + c) base
    rw [Nat.mul_add]
    omega

theorem low_fits (ds : List Nat) (c : Nat) :
    (propagate ds c).1 < base ^ ds.length := by
  induction ds generalizing c with
  | nil => simp [propagate]
  | cons d ds ih =>
    simp only [propagate, List.length_cons, Nat.pow_succ']
    have low := Nat.mod_lt (d + c) (show 0 < base by decide)
    have upper := Nat.mul_le_mul_left base (ih ((d + c) / base))
    rw [Nat.mul_succ] at upper
    omega

theorem overflow_flag (ds : List Nat) :
    (propagate ds 0).2 = 0 ↔ value ds < base ^ ds.length := by
  have eq := exact_value ds 0
  constructor
  · intro h
    rw [h, Nat.mul_zero, Nat.add_zero, Nat.add_zero] at eq
    rw [← eq]
    exact low_fits ds 0
  · intro h
    by_cases bad : (propagate ds 0).2 = 0
    · exact bad
    have lo := Nat.mul_le_mul_left (base ^ ds.length) (show 1 ≤ (propagate ds 0).2 by omega)
    rw [Nat.mul_one] at lo
    omega

theorem mul_step {digit factor carry : Nat} (hd : digit < base)
    (hf : factor < base) (hc : carry < base) :
    digit * factor + carry < 2 ^ 64 ∧ (digit * factor + carry) / base < base := by
  have upper := Nat.mul_le_mul (show digit ≤ base - 1 by omega) (show factor ≤ base - 1 by omega)
  simp only [base] at *
  omega

theorem add_step {x y c : Nat} (hx : x < base) (hy : y < base) (hc : c ≤ 1) :
    x + y + c < 2 ^ 64 ∧ (x + y + c) / base ≤ 1 := by
  simp only [base] at *
  omega

theorem product_coeffs (ds : List Nat) (factor : Nat) :
    value (ds.map fun d => d * factor) = value ds * factor := by
  induction ds with
  | nil => simp [value]
  | cons d ds ih => simp only [List.map_cons, value, ih, Nat.add_mul, Nat.mul_assoc]

theorem sum_coeffs (xs ys : List Nat) (h : xs.length = ys.length) :
    value (List.zipWith (· + ·) xs ys) = value xs + value ys := by
  induction xs generalizing ys with
  | nil =>
    have hempty : ys = [] := List.length_eq_zero_iff.mp h.symm
    subst ys
    rfl
  | cons x xs ih =>
    cases ys with
    | nil => simp at h
    | cons y ys =>
      simp only [List.length_cons, Nat.succ.injEq] at h
      simp only [List.zipWith, value, ih ys h, Nat.mul_add]
      omega

/-- Each first pass returns its low words. The second pass combines them in
pairs. If no carry escapes any pass, the resulting cost is exact. -/
theorem quote_cost (inputs prices a b : List Nat) (steps gas : Nat)
    (same : a.length = b.length)
    (stepOK : (propagate (inputs.map (· * steps)) 0).2 = 0)
    (gasOK : (propagate (prices.map (· * gas)) 0).2 = 0)
    (ha : value a = (propagate (inputs.map (· * steps)) 0).1)
    (hb : value b = (propagate (prices.map (· * gas)) 0).1)
    (sumOK : (propagate (List.zipWith (· + ·) a b) 0).2 = 0) :
    (propagate (List.zipWith (· + ·) a b) 0).1 =
      value inputs * steps + value prices * gas := by
  have amount := exact_value (inputs.map (· * steps)) 0
  have fee := exact_value (prices.map (· * gas)) 0
  have cost := exact_value (List.zipWith (· + ·) a b) 0
  simp only [gasOK, Nat.mul_zero, Nat.add_zero, product_coeffs] at fee
  simp only [stepOK, Nat.mul_zero, Nat.add_zero, product_coeffs] at amount
  simp only [sumOK, Nat.mul_zero, Nat.add_zero] at cost
  rw [cost, sum_coeffs a b same, ha, hb, amount, fee]

end GpuEvm.Costs
