import GpuEvm.Model
import GpuEvm.Sum

/-!
# Concurrent 256-bit additions with 32-bit atomics

The commit kernel adds the blind credits of many groups to one balance at the same time. Each
creditor walks over the limbs from the least significant one. At a limb it adds its own limb and
its carry with one atomic operation, and the overflow of that operation is its next carry.

`Steps` allows every interleaving of the creditors. `number_add_rest` is the invariant: the
number in memory plus what the creditors still have to add never changes. `adders_exact` follows:
after all creditors finished, memory holds the exact sum modulo `B ^ n`.

One atomic operation is exact here. That the 32-bit code computes the same limb and the same carry,
also when the limb plus the carry is 2^32, is checked in `../smt`.
-/

namespace GpuEvm

/-- The number with the limbs `m 0 .. m (n - 1)` in base `B`, least significant first. -/
def number (B : Nat) (m : Nat → Nat) (n : Nat) : Nat := sumTo (fun i => m i * B ^ i) n

theorem number_lt {B : Nat} {m : Nat → Nat} (hm : ∀ i, m i < B) : ∀ n, number B m n < B ^ n
  | 0 => by simp [number, sumTo]
  | n + 1 => by
    have ih := number_lt hm n
    have hn : (m n + 1) * B ^ n ≤ B * B ^ n := Nat.mul_le_mul_right _ (hm n)
    rw [Nat.add_mul, Nat.one_mul] at hn
    change number B m n + m n * B ^ n < B ^ (n + 1)
    rw [Nat.pow_succ, Nat.mul_comm (B ^ n) B]
    omega

/-- A creditor: the limbs of its sum, the limb it adds next, the carry into that limb. -/
structure Adder where
  /-- Limbs of the sum. -/
  limb : Nat → Nat
  /-- Next limb. -/
  next : Nat
  /-- Carry into the next limb. -/
  carry : Nat

/-- A creditor that has not started. -/
def Adder.start (limb : Nat → Nat) : Adder := ⟨limb, 0, 0⟩

/-- What the creditor still has to add. -/
def Adder.rest (B n : Nat) (a : Adder) : Nat :=
  a.carry * B ^ a.next + sumTo (fun i => if a.next ≤ i then a.limb i * B ^ i else 0) n

/-- What one atomic addition sees: the memory limb, the creditor's limb and its carry. -/
def Adder.total (m : Nat → Nat) (a : Adder) : Nat := m a.next + a.limb a.next + a.carry

/-- Memory after the atomic addition. -/
def Adder.store (B : Nat) (m : Nat → Nat) (a : Adder) : Nat → Nat :=
  fun i => if a.next = i then a.total m % B else m i

/-- The creditor after the atomic addition. -/
def Adder.step (B : Nat) (m : Nat → Nat) (a : Adder) : Adder :=
  { a with next := a.next + 1, carry := a.total m / B }

/-- Takes one term out of a sum. -/
theorem sumTo_replace {f f' : Nat → Nat} {k n : Nat} (hk : k < n) (h : ∀ i, k ≠ i → f i = f' i) :
    sumTo f n + f' k = sumTo f' n + f k := by
  have h1 : sumTo (fun i => f i + if k = i then f' k else 0) n =
      sumTo (fun i => f' i + if k = i then f k else 0) n := by
    refine sumTo_congr fun i _ => ?_
    by_cases hi : k = i
    · subst hi
      rw [ite_eq_left rfl, ite_eq_left rfl, Nat.add_comm]
    · rw [ite_eq_right hi, ite_eq_right hi, h i hi]
  rwa [sumTo_add, sumTo_add, sumTo_single hk, sumTo_single hk] at h1

/-- The store replaces one limb of the number. -/
theorem number_store {B n : Nat} {m : Nat → Nat} {a : Adder} (ha : a.next < n) :
    number B (a.store B m) n + m a.next * B ^ a.next =
      number B m n + a.total m % B * B ^ a.next := by
  have h := sumTo_replace (f := fun i => a.store B m i * B ^ i) (f' := fun i => m i * B ^ i) ha
    fun i hi => by simp only [Adder.store, ite_eq_right hi]
  simpa only [number, Adder.store, ite_eq_left] using h

/-- The step takes one limb out of the rest. -/
theorem rest_split {B n : Nat} {a : Adder} (ha : a.next < n) :
    a.rest B n = a.carry * B ^ a.next + (a.limb a.next * B ^ a.next +
      sumTo (fun i => if a.next + 1 ≤ i then a.limb i * B ^ i else 0) n) := by
  rw [Adder.rest]
  congr 1
  rw [← sumTo_single (k := a.next) (c := a.limb a.next * B ^ a.next) ha, ← sumTo_add]
  refine sumTo_congr fun i _ => ?_
  by_cases h1 : a.next = i
  · subst h1
    rw [ite_eq_left (Nat.le_refl _), ite_eq_left rfl, ite_eq_right (Nat.not_succ_le_self _)]
    rfl
  · by_cases h2 : a.next ≤ i
    · rw [ite_eq_left h2, ite_eq_right h1, ite_eq_left (by omega), Nat.zero_add]
    · rw [ite_eq_right h2, ite_eq_right h1, ite_eq_right (by omega)]

/-- **One atomic addition is linear.** The number in memory plus the rest of the creditor stays
the same. -/
theorem number_add_rest {B n : Nat} {m : Nat → Nat} {a : Adder} (ha : a.next < n) :
    number B (a.store B m) n + (a.step B m).rest B n = number B m n + a.rest B n := by
  have h1 := number_store (B := B) (m := m) ha
  have h2 := rest_split (B := B) ha
  have h3 : a.total m % B * B ^ a.next + a.total m / B * B ^ (a.next + 1) =
      m a.next * B ^ a.next + a.limb a.next * B ^ a.next + a.carry * B ^ a.next := by
    calc a.total m % B * B ^ a.next + a.total m / B * B ^ (a.next + 1)
        = (a.total m % B + B * (a.total m / B)) * B ^ a.next := by
          rw [Nat.add_mul, Nat.pow_succ, Nat.mul_comm B (a.total m / B), Nat.mul_assoc,
            Nat.mul_comm (B ^ a.next) B]
      _ = a.total m * B ^ a.next := by rw [Nat.mod_add_div]
      _ = _ := by rw [Adder.total, Nat.add_mul, Nat.add_mul]
  have h4 : (a.step B m).rest B n = a.total m / B * B ^ (a.next + 1) +
      sumTo (fun i => if a.next + 1 ≤ i then a.limb i * B ^ i else 0) n := rfl
  omega

/-- One atomic addition by any of the creditors. -/
inductive Step (B n : Nat) : (Nat → Nat) × List Adder → (Nat → Nat) × List Adder → Prop where
  | add (m : Nat → Nat) (before after : List Adder) (a : Adder) (h : a.next < n) :
      Step B n (m, before ++ a :: after) (a.store B m, before ++ a.step B m :: after)

/-- Any number of atomic additions, in any order. -/
inductive Steps (B n : Nat) : (Nat → Nat) × List Adder → (Nat → Nat) × List Adder → Prop where
  | refl (s : (Nat → Nat) × List Adder) : Steps B n s s
  | tail {s t u : (Nat → Nat) × List Adder} (h : Steps B n s t) (h' : Step B n t u) : Steps B n s u

/-- The number in memory plus everything that is still to be added. -/
def account (B n : Nat) (s : (Nat → Nat) × List Adder) : Nat :=
  number B s.1 n + (s.2.map (Adder.rest B n)).sum

theorem Steps.account_eq {B n : Nat} {s t : (Nat → Nat) × List Adder} (h : Steps B n s t) :
    account B n t = account B n s := by
  induction h with
  | refl => rfl
  | tail _ h' ih =>
    cases h' with
    | add m before after a ha =>
      rw [← ih]
      have h := number_add_rest (B := B) (m := m) ha
      simp only [account, List.map_append, List.map_cons, List.sum_append, List.sum_cons]
      omega

theorem Steps.limbs_lt {B n : Nat} (hB : 0 < B) {s t : (Nat → Nat) × List Adder}
    (h : Steps B n s t) (hs : ∀ i, s.1 i < B) : ∀ i, t.1 i < B := by
  induction h with
  | refl => exact hs
  | tail _ h' ih =>
    cases h' with
    | add m before after a ha =>
      intro i
      simp only [Adder.store]
      split
      · exact Nat.mod_lt _ hB
      · exact ih i

/-- What finished creditors leave over is a multiple of `B ^ n`: their last carries. -/
theorem rest_of_done {B n : Nat} :
    ∀ {l : List Adder}, (∀ a, a ∈ l → a.next = n) → ∃ c, (l.map (Adder.rest B n)).sum = c * B ^ n
  | [], _ => ⟨0, by simp⟩
  | a :: l, h => by
    obtain ⟨c, hc⟩ := rest_of_done fun a' ha' => h a' (List.mem_cons_of_mem a ha')
    have ha : a.next = n := h a List.mem_cons_self
    refine ⟨a.carry + c, ?_⟩
    have hz : sumTo (fun i => if a.next ≤ i then a.limb i * B ^ i else 0) n = 0 :=
      sumTo_zero fun i hi => ite_eq_right (by omega)
    rw [List.map_cons, List.sum_cons, hc, Adder.rest, hz, ha, Nat.add_zero, Nat.add_mul]

/-- What creditors have to add at the start is the sum of their numbers. -/
theorem rest_of_start (B n : Nat) :
    ∀ l : List (Nat → Nat), ((l.map Adder.start).map (Adder.rest B n)).sum =
      (l.map fun d => number B d n).sum
  | [] => rfl
  | d :: l => by
    have hd : (Adder.start d).rest B n = number B d n := by
      simp only [Adder.rest, Adder.start, Nat.zero_mul, Nat.zero_add]
      exact sumTo_congr fun i _ => ite_eq_left (Nat.zero_le i)
    simp only [List.map_cons, List.sum_cons, hd, rest_of_start B n l]

/-- **Concurrent additions are exact.** Creditors with the sums `ds` add to the limbs `m` in any
interleaving. When all are done, memory holds the old number plus all sums, modulo `B ^ n`. -/
theorem adders_exact {B n : Nat} (hB : 0 < B) {m m' : Nat → Nat} {ds : List (Nat → Nat)}
    {l : List Adder} (hm : ∀ i, m i < B) (h : Steps B n (m, ds.map Adder.start) (m', l))
    (hl : ∀ a, a ∈ l → a.next = n) :
    number B m' n = (number B m n + (ds.map fun d => number B d n).sum) % B ^ n := by
  have h1 := h.account_eq
  have h2 := number_lt (h.limbs_lt hB hm) n
  obtain ⟨c, hc⟩ := rest_of_done (B := B) hl
  simp only [account, rest_of_start, hc] at h1
  rw [← h1, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt h2]

theorem sum_le_length_mul {c : Nat} : ∀ {l : List Nat}, (∀ x, x ∈ l → x ≤ c) → l.sum ≤ l.length * c
  | [], _ => by simp
  | x :: l, h => by
    have h1 := h x List.mem_cons_self
    have h2 := sum_le_length_mul fun y hy => h y (List.mem_cons_of_mem x hy)
    rw [List.sum_cons, List.length_cons, Nat.add_mul, Nat.one_mul]
    omega

/-- **Blind credits cannot overflow.** A base balance below 2^255 plus the sums of up to 2^20
groups, each below 2^224, stays below 2^256. So the sum modulo 2^256 is the exact sum. -/
theorem blind_credits_no_overflow {base : Nat} {sums : List Nat} (hb : base < 2 ^ 255)
    (hs : ∀ x, x ∈ sums → x < 2 ^ 224) (hn : sums.length ≤ 2 ^ 20) :
    (base + sums.sum) % 2 ^ 256 = base + sums.sum := by
  have h1 := sum_le_length_mul fun x hx => Nat.le_of_lt (hs x hx)
  have h2 : sums.length * 2 ^ 224 ≤ 2 ^ 20 * 2 ^ 224 := Nat.mul_le_mul_right _ hn
  refine Nat.mod_eq_of_lt ?_
  omega

/-- A concrete balance can combine blind credits even at wraparound. -/
theorem wordCredit (v : BitVec 256) (a b : Nat) :
    v + BitVec.ofNat 256 a + BitVec.ofNat 256 b = v + BitVec.ofNat 256 (a + b) := by
  rw [BitVec.ofNat_add, BitVec.add_assoc]

end GpuEvm
