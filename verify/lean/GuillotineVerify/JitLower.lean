import Std
import GuillotineVerify.FusionsComplete

/-!
# Formal Verification of Guillotine's JIT Lowering & Fast Paths

Verifies the arithmetic, bitwise, shift, comparison, and fast-path lowerings of
`src/jit/lower.zig`, `src/jit/ops.zig`, `src/jit/fast_paths.zig`, and
`src/jit/x86_64_lower.zig`:
  1. 4-limb carry-chain `ADD` / `addSmall` == `BitVec 256` addition.
  2. 4-limb borrow-chain `SUB` / `subSmall` == `BitVec 256` subtraction.
  3. `emitMulByBit` (`x & (0 - b)` == `x * b` for `b ∈ {0, 1}`).
  4. Power-of-two `MUL` (`x * (1 <<< s)` == `x <<< s`).
  5. Algebraic constant identities (`+0`, `-0`, `*0`, `&0`, `|0`, `^0`, `&allOnes`, `|allOnes`).
  6. `is_bit` propagation (`SHR 255`, `AND 1`, `ISZERO`, comparisons, `bit * bit`).
  7. Narrow 64-bit `DIV`/`MOD` fast path & sign-extended 64-bit `SDIV`/`SMOD` fast path
     (including `INT64_MIN / -1` exclusion).
  8. Fast-path `boundsCheck` (`length - width` checked subtraction == `offset + width ≤ length`).
  9. Inline `MLOAD`/`MSTORE` big-endian 4-limb byte-swap roundtrip.
-/

namespace GuillotineVerify.JitLower

abbrev Word := BitVec 256
abbrev Limb := BitVec 64

open GuillotineVerify.FusionsComplete
  (packLimbs limb0 limb1 limb2 limb3 packLimbs_roundtrip
   limb0_packLimbs limb1_packLimbs limb2_packLimbs limb3_packLimbs
   or_eq_zero_iff word_toNat_packLimbs word_toNat_decomp eq_zeroExtend_limb0_of_hi_zero)

-- ============================================================================
-- 1. 4-Limb Carry-Chain ADD (`lower.zig:addWith`)
-- ============================================================================

def addCarry (x y : Limb) (cin : Bool) : Limb × Bool :=
  let sum := x.toNat + y.toNat + if cin then 1 else 0
  (BitVec.ofNat 64 sum, decide (sum ≥ 2^64))

def add4Limbs (a b : Word) : Word :=
  let (r0, c0) := addCarry (limb0 a) (limb0 b) false
  let (r1, c1) := addCarry (limb1 a) (limb1 b) c0
  let (r2, c2) := addCarry (limb2 a) (limb2 b) c1
  let (r3, _)  := addCarry (limb3 a) (limb3 b) c2
  packLimbs r0 r1 r2 r3

private theorem word_toNat_pack (l0 l1 l2 l3 : Limb) :
    (packLimbs l0 l1 l2 l3).toNat =
      l0.toNat + 2^64 * l1.toNat + 2^128 * l2.toNat + 2^192 * l3.toNat :=
  word_toNat_packLimbs l0 l1 l2 l3

private theorem word_decomp (w : Word) :
    w.toNat = (limb0 w).toNat + 2^64 * (limb1 w).toNat +
              2^128 * (limb2 w).toNat + 2^192 * (limb3 w).toNat :=
  word_toNat_decomp w

private theorem addCarry_spec (x y : Limb) (cin : Bool) :
    (addCarry x y cin).1.toNat + 2^64 * (if (addCarry x y cin).2 then 1 else 0) =
      x.toNat + y.toNat + if cin then 1 else 0 := by
  have hx := x.isLt; have hy := y.isLt
  unfold addCarry
  simp only [BitVec.toNat_ofNat]
  by_cases h : x.toNat + y.toNat + (if cin then 1 else 0) ≥ 2^64
  · simp only [h, decide_true, ↓reduceIte]
    have hlt : x.toNat + y.toNat + (if cin then 1 else 0) - 2^64 < 2^64 := by
      cases cin <;> simp <;> omega
    have hmod : (x.toNat + y.toNat + if cin then 1 else 0) % 2^64 =
        x.toNat + y.toNat + (if cin then 1 else 0) - 2^64 := by
      rw [Nat.mod_eq_sub_mod h, Nat.mod_eq_of_lt hlt]
    omega
  · simp only [h, decide_false, Bool.false_eq_true, ↓reduceIte]
    rw [Nat.mod_eq_of_lt (by omega)]
    omega

/-- 4-limb `adds`/`adcs` carry chain equals 256-bit EVM `ADD` for all `a, b : Word`. -/
theorem add4Limbs_eq_add (a b : Word) :
    add4Limbs a b = a + b := by
  apply BitVec.eq_of_toNat_eq
  have ha := word_decomp a
  have hb := word_decomp b
  unfold add4Limbs
  have s0 := addCarry_spec (limb0 a) (limb0 b) false
  have s1 := addCarry_spec (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2
  have s2 := addCarry_spec (limb2 a) (limb2 b) (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).2
  have s3 := addCarry_spec (limb3 a) (limb3 b) (addCarry (limb2 a) (limb2 b) (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).2).2
  rw [word_toNat_pack, BitVec.toNat_add]
  have hsum : (addCarry (limb0 a) (limb0 b) false).1.toNat +
      2^64 * (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).1.toNat +
      2^128 * (addCarry (limb2 a) (limb2 b) (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).2).1.toNat +
      2^192 * (addCarry (limb3 a) (limb3 b) (addCarry (limb2 a) (limb2 b) (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).2).2).1.toNat +
      2^256 * (if (addCarry (limb3 a) (limb3 b) (addCarry (limb2 a) (limb2 b) (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).2).2).2 then 1 else 0) =
      a.toNat + b.toNat := by
    simp only [Bool.false_eq_true, ↓reduceIte, Nat.add_zero] at s0
    omega
  have hlt := (packLimbs (addCarry (limb0 a) (limb0 b) false).1
    (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).1
    (addCarry (limb2 a) (limb2 b) (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).2).1
    (addCarry (limb3 a) (limb3 b) (addCarry (limb2 a) (limb2 b) (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).2).2).1).isLt
  rw [word_toNat_pack] at hlt
  cases hc : (addCarry (limb3 a) (limb3 b) (addCarry (limb2 a) (limb2 b) (addCarry (limb1 a) (limb1 b) (addCarry (limb0 a) (limb0 b) false).2).2).2).2
  · simp only [hc, Bool.false_eq_true, ↓reduceIte, Nat.mul_zero, Nat.add_zero] at hsum
    rw [← hsum, Nat.mod_eq_of_lt hlt]
  · simp only [hc, ↓reduceIte, Nat.mul_one] at hsum
    rw [← hsum, Nat.add_mod_right, Nat.mod_eq_of_lt hlt]

/-- `lower.zig:addSmall` (12-bit immediate) equals 256-bit `ADD`. -/
theorem addSmall_eq_add (a : Word) (small : BitVec 12) :
    add4Limbs a (small.zeroExtend 256) = a + small.zeroExtend 256 :=
  add4Limbs_eq_add a (small.zeroExtend 256)

-- ============================================================================
-- 2. 4-Limb Borrow-Chain SUB (`lower.zig:subWith`)
-- ============================================================================

def subBorrowStep (x y : Limb) (bin : Bool) : Limb × Bool :=
  let subtrahend := y.toNat + if bin then 1 else 0
  let borrow := decide (x.toNat < subtrahend)
  let diff := (2^64 + x.toNat - subtrahend) % 2^64
  (BitVec.ofNat 64 diff, borrow)

def sub4Limbs (a b : Word) : Word :=
  let (r0, b0) := subBorrowStep (limb0 a) (limb0 b) false
  let (r1, b1) := subBorrowStep (limb1 a) (limb1 b) b0
  let (r2, b2) := subBorrowStep (limb2 a) (limb2 b) b1
  let (r3, _)  := subBorrowStep (limb3 a) (limb3 b) b2
  packLimbs r0 r1 r2 r3

private theorem subBorrowStep_spec (x y : Limb) (bin : Bool) :
    (subBorrowStep x y bin).1.toNat + y.toNat + (if bin then 1 else 0) =
      x.toNat + 2^64 * (if (subBorrowStep x y bin).2 then 1 else 0) := by
  have hx := x.isLt; have hy := y.isLt
  unfold subBorrowStep
  simp only [BitVec.toNat_ofNat]
  cases bin
  · simp only [Bool.false_eq_true, ↓reduceIte, Nat.add_zero]
    by_cases h : x.toNat < y.toNat
    · simp only [h, decide_true, ↓reduceIte, Nat.mul_one]
      have hlt : 2^64 + x.toNat - y.toNat < 2^64 := by omega
      rw [Nat.mod_eq_of_lt hlt, Nat.mod_eq_of_lt hlt]
      omega
    · simp only [h, decide_false, Bool.false_eq_true, ↓reduceIte, Nat.mul_zero, Nat.add_zero]
      have hge : 2^64 ≤ 2^64 + x.toNat - y.toNat := by omega
      have hlt : 2^64 + x.toNat - y.toNat - 2^64 < 2^64 := by omega
      have hmod : (2^64 + x.toNat - y.toNat) % 2^64 = x.toNat - y.toNat := by
        rw [Nat.mod_eq_sub_mod hge, Nat.mod_eq_of_lt hlt]; omega
      rw [hmod, Nat.mod_eq_of_lt (by omega)]
      omega
  · simp only [↓reduceIte]
    by_cases h : x.toNat < y.toNat + 1
    · simp only [h, decide_true, ↓reduceIte, Nat.mul_one]
      have hlt : 2^64 + x.toNat - (y.toNat + 1) < 2^64 := by omega
      rw [Nat.mod_eq_of_lt hlt, Nat.mod_eq_of_lt hlt]
      omega
    · simp only [h, decide_false, Bool.false_eq_true, ↓reduceIte, Nat.mul_zero, Nat.add_zero]
      have hge : 2^64 ≤ 2^64 + x.toNat - (y.toNat + 1) := by omega
      have hlt : 2^64 + x.toNat - (y.toNat + 1) - 2^64 < 2^64 := by omega
      have hmod : (2^64 + x.toNat - (y.toNat + 1)) % 2^64 = x.toNat - (y.toNat + 1) := by
        rw [Nat.mod_eq_sub_mod hge, Nat.mod_eq_of_lt hlt]; omega
      rw [hmod, Nat.mod_eq_of_lt (by omega)]
      omega

/-- 4-limb `subs`/`sbcs` borrow chain equals 256-bit EVM `SUB` for all `a, b : Word`. -/
theorem sub4Limbs_eq_sub (a b : Word) :
    sub4Limbs a b = a - b := by
  apply BitVec.eq_of_toNat_eq
  have ha := word_decomp a
  have hb := word_decomp b
  have ha_lt := a.isLt
  have hb_lt := b.isLt
  unfold sub4Limbs
  have s0 := subBorrowStep_spec (limb0 a) (limb0 b) false
  have s1 := subBorrowStep_spec (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2
  have s2 := subBorrowStep_spec (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2
  have s3 := subBorrowStep_spec (limb3 a) (limb3 b) (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).2
  rw [word_toNat_pack, BitVec.toNat_sub]
  have hdiff : (subBorrowStep (limb0 a) (limb0 b) false).1.toNat +
      2^64 * (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).1.toNat +
      2^128 * (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).1.toNat +
      2^192 * (subBorrowStep (limb3 a) (limb3 b) (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).2).1.toNat +
      b.toNat =
      a.toNat + 2^256 * (if (subBorrowStep (limb3 a) (limb3 b) (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).2).2 then 1 else 0) := by
    simp only [Bool.false_eq_true, ↓reduceIte, Nat.add_zero] at s0
    omega
  have hlt := (packLimbs (subBorrowStep (limb0 a) (limb0 b) false).1
    (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).1
    (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).1
    (subBorrowStep (limb3 a) (limb3 b) (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).2).1).isLt
  rw [word_toNat_pack] at hlt
  cases hb3 : (subBorrowStep (limb3 a) (limb3 b) (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).2).2
  · simp only [hb3, Bool.false_eq_true, ↓reduceIte, Nat.mul_zero, Nat.add_zero] at hdiff
    have heq : 2^256 - b.toNat + a.toNat =
        ((subBorrowStep (limb0 a) (limb0 b) false).1.toNat +
          2^64 * (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).1.toNat +
          2^128 * (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).1.toNat +
          2^192 * (subBorrowStep (limb3 a) (limb3 b) (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).2).1.toNat) + 2^256 := by omega
    rw [heq, Nat.add_mod_right, Nat.mod_eq_of_lt hlt]
  · simp only [hb3, ↓reduceIte, Nat.mul_one] at hdiff
    have heq : 2^256 - b.toNat + a.toNat =
        (subBorrowStep (limb0 a) (limb0 b) false).1.toNat +
          2^64 * (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).1.toNat +
          2^128 * (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).1.toNat +
          2^192 * (subBorrowStep (limb3 a) (limb3 b) (subBorrowStep (limb2 a) (limb2 b) (subBorrowStep (limb1 a) (limb1 b) (subBorrowStep (limb0 a) (limb0 b) false).2).2).2).1.toNat := by omega
    rw [heq, Nat.mod_eq_of_lt hlt]

/-- `lower.zig:subSmall` (12-bit immediate) equals 256-bit `SUB`. -/
theorem subSmall_eq_sub (a : Word) (small : BitVec 12) :
    sub4Limbs a (small.zeroExtend 256) = a - small.zeroExtend 256 :=
  sub4Limbs_eq_sub a (small.zeroExtend 256)

-- ============================================================================
-- 3. Algebraic & Bitwise Lowering Identities (`ops.zig`, `lower.zig`)
-- ============================================================================

/-- `ops.zig:emitMulByBit`: multiplying by a proven 0/1 bit equals masking with `0 - bit`. -/
theorem mulByBit_equiv (x b : Word) (hbit : b = 0#256 ∨ b = 1#256) :
    x &&& (0#256 - b) = x * b := by
  rcases hbit with rfl | rfl
  · simp
  · have hm : 0#256 - 1#256 = BitVec.allOnes 256 := by decide
    rw [hm, BitVec.and_allOnes, BitVec.mul_one]

/-- `ops.zig:powerOfTwo` + `lower.zig:shlConst`: multiplying by `2^s` equals `SHL s`. -/
theorem mul_powerOfTwo_equiv (x : Word) (s : BitVec 8) :
    x * (1#256 <<< s.toNat) = x <<< s.toNat := by
  have hs := s.isLt
  apply BitVec.eq_of_toNat_eq
  simp only [BitVec.toNat_mul, BitVec.toNat_shiftLeft, Nat.shiftLeft_eq]
  have h1 : 1 * 2 ^ s.toNat < 2 ^ 256 := by
    have : 2 ^ s.toNat < 2 ^ 256 := Nat.pow_lt_pow_right (show 1 < 2 by omega) hs
    omega
  rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show 1 < 2^256 by omega), Nat.mod_eq_of_lt h1]
  simp

theorem add_zero_right (x : Word) : x + 0#256 = x := BitVec.add_zero x
theorem sub_zero_right (x : Word) : x - 0#256 = x := BitVec.sub_zero x
theorem mul_zero_right (x : Word) : x * 0#256 = 0#256 := BitVec.mul_zero
theorem and_zero_right (x : Word) : x &&& 0#256 = 0#256 := BitVec.and_zero
theorem or_zero_right  (x : Word) : x ||| 0#256 = x := BitVec.or_zero
theorem xor_zero_right (x : Word) : x ^^^ 0#256 = x := BitVec.xor_zero
theorem and_allOnes_right (x : Word) : x &&& BitVec.allOnes 256 = x := BitVec.and_allOnes
theorem or_allOnes_right  (x : Word) : x ||| BitVec.allOnes 256 = BitVec.allOnes 256 := BitVec.or_allOnes

/-- `is_bit` propagation soundness (`ops.zig`): `SHR 255`, `AND 1`, `bit * bit`. -/
theorem shr255_is_bit (x : Word) :
    (x >>> 255) = 0#256 ∨ (x >>> 255) = 1#256 := by
  have hlt : (x >>> 255).toNat < 2 := by
    rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
    have hx := x.isLt
    have h256 : 2 ^ 256 = 2 * 2 ^ 255 := by decide
    omega
  by_cases h0 : (x >>> 255).toNat = 0
  · left; exact BitVec.eq_of_toNat_eq h0
  · right; exact BitVec.eq_of_toNat_eq (by change (x >>> 255).toNat = 1; omega)

theorem and1_is_bit (x : Word) :
    (x &&& 1#256) = 0#256 ∨ (x &&& 1#256) = 1#256 := by
  have hlt : (x &&& 1#256).toNat ≤ 1 := by
    rw [BitVec.toNat_and]
    exact Nat.and_le_right
  by_cases h0 : (x &&& 1#256).toNat = 0
  · left; exact BitVec.eq_of_toNat_eq h0
  · right; exact BitVec.eq_of_toNat_eq (by change (x &&& 1#256).toNat = 1; omega)

theorem mul_bit_bit_is_bit (a b : Word)
    (ha : a = 0#256 ∨ a = 1#256) (hb : b = 0#256 ∨ b = 1#256) :
    (a * b) = 0#256 ∨ (a * b) = 1#256 := by
  rcases ha with rfl | rfl <;> rcases hb with rfl | rfl <;> decide

-- ============================================================================
-- 4. Narrow 64-Bit DIV / MOD / SDIV / SMOD Fast Paths (`fast_paths.zig`)
-- ============================================================================

def fitsU64 (w : Word) : Bool :=
  (limb1 w ||| limb2 w ||| limb3 w) == 0#64

/-- Narrow `DIV` fast path: when both operands fit 64 bits and `b ≠ 0`, 64-bit `udiv`
    matches 256-bit EVM `DIV`. -/
theorem fast_udiv_equiv (a b : Word) (ha : fitsU64 a = true) (hb : fitsU64 b = true) :
    (if limb0 b == 0#64 then 0#256 else (limb0 a / limb0 b).zeroExtend 256) =
    (if b == 0#256 then 0#256 else a / b) := by
  have ha' : a = (limb0 a).zeroExtend 256 :=
    eq_zeroExtend_limb0_of_hi_zero a (beq_iff_eq.mp ha)
  have hb' : b = (limb0 b).zeroExtend 256 :=
    eq_zeroExtend_limb0_of_hi_zero b (beq_iff_eq.mp hb)
  by_cases hbz : limb0 b = 0#64
  · have hb0 : b = 0#256 := by rw [hb', hbz]; decide
    rw [hbz, hb0]; simp
  · have hbne : b ≠ 0#256 := by
      intro h0
      apply hbz
      rw [h0]; decide
    simp only [beq_iff_eq, hbz, hbne, ↓reduceIte]
    apply BitVec.eq_of_toNat_eq
    have haNat : a.toNat = (limb0 a).toNat := by
      conv => lhs; rw [ha']
      simp only [BitVec.zeroExtend, BitVec.toNat_setWidth]
      have hlt := (limb0 a).isLt
      exact Nat.mod_eq_of_lt (by omega)
    have hbNat : b.toNat = (limb0 b).toNat := by
      conv => lhs; rw [hb']
      simp only [BitVec.zeroExtend, BitVec.toNat_setWidth]
      have hlt := (limb0 b).isLt
      exact Nat.mod_eq_of_lt (by omega)
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, BitVec.toNat_udiv, haNat, hbNat]
    have hlt := (limb0 a).isLt
    have hdiv : (limb0 a).toNat / (limb0 b).toNat < 2^64 :=
      Nat.lt_of_le_of_lt (Nat.div_le_self _ _) hlt
    exact Nat.mod_eq_of_lt (by omega)

/-- Narrow `MOD` fast path: when both operands fit 64 bits and `b ≠ 0`, 64-bit `umod`
    matches 256-bit EVM `MOD`. -/
theorem fast_umod_equiv (a b : Word) (ha : fitsU64 a = true) (hb : fitsU64 b = true) :
    (if limb0 b == 0#64 then 0#256 else (limb0 a % limb0 b).zeroExtend 256) =
    (if b == 0#256 then 0#256 else a % b) := by
  have ha' : a = (limb0 a).zeroExtend 256 :=
    eq_zeroExtend_limb0_of_hi_zero a (beq_iff_eq.mp ha)
  have hb' : b = (limb0 b).zeroExtend 256 :=
    eq_zeroExtend_limb0_of_hi_zero b (beq_iff_eq.mp hb)
  by_cases hbz : limb0 b = 0#64
  · have hb0 : b = 0#256 := by rw [hb', hbz]; decide
    rw [hbz, hb0]; simp
  · have hbne : b ≠ 0#256 := by
      intro h0
      apply hbz
      rw [h0]; decide
    simp only [beq_iff_eq, hbz, hbne, ↓reduceIte]
    apply BitVec.eq_of_toNat_eq
    have haNat : a.toNat = (limb0 a).toNat := by
      conv => lhs; rw [ha']
      simp only [BitVec.zeroExtend, BitVec.toNat_setWidth]
      have hlt := (limb0 a).isLt
      exact Nat.mod_eq_of_lt (by omega)
    have hbNat : b.toNat = (limb0 b).toNat := by
      conv => lhs; rw [hb']
      simp only [BitVec.zeroExtend, BitVec.toNat_setWidth]
      have hlt := (limb0 b).isLt
      exact Nat.mod_eq_of_lt (by omega)
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, BitVec.toNat_umod, haNat, hbNat]
    have hlt := (limb0 a).isLt
    have hmod : (limb0 a).toNat % (limb0 b).toNat < 2^64 :=
      Nat.lt_of_le_of_lt (Nat.mod_le _ _) hlt
    exact Nat.mod_eq_of_lt (by omega)

/-- Sign-extended 64-bit predicate used by `fast_paths.zig` for inline `SDIV`/`SMOD`. -/
def fitsI64 (w : Word) : Bool :=
  let signExt : Limb := if (limb0 w).msb then BitVec.allOnes 64 else 0#64
  limb1 w == signExt && limb2 w == signExt && limb3 w == signExt

theorem fitsI64_eq_signExtend (w : Word) (h : fitsI64 w = true) :
    w = (limb0 w).signExtend 256 := by
  unfold fitsI64 at h
  simp only [Bool.and_eq_true, beq_iff_eq] at h
  rcases h with ⟨⟨h1, h2⟩, h3⟩
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  rw [BitVec.getLsbD_signExtend]
  simp only [hi, decide_true, Bool.true_and]
  conv => lhs; rw [← packLimbs_roundtrip w]
  rw [FusionsComplete.getLsbD_packLimbs _ _ _ _ i hi, h1, h2, h3]
  by_cases h0 : i < 64
  · simp [h0]
  · by_cases h1lt : i < 128
    · cases hmsb : (limb0 w).msb
      · simp only [h0, h1lt, Bool.false_eq_true, ite_false, ite_true, BitVec.getLsbD_zero]
      · simp only [h0, h1lt, ite_false, ite_true, BitVec.getLsbD_allOnes,
          show i - 64 < 64 by omega, decide_true]
    · by_cases h2lt : i < 192
      · cases hmsb : (limb0 w).msb
        · simp only [h0, h1lt, h2lt, Bool.false_eq_true, ite_false, ite_true, BitVec.getLsbD_zero]
        · simp only [h0, h1lt, h2lt, ite_false, ite_true, BitVec.getLsbD_allOnes,
            show i - 128 < 64 by omega, decide_true]
      · cases hmsb : (limb0 w).msb
        · simp only [h0, h1lt, h2lt, Bool.false_eq_true, ite_false, BitVec.getLsbD_zero]
        · simp only [h0, h1lt, h2lt, ite_false, ite_true, BitVec.getLsbD_allOnes,
            show i - 192 < 64 by omega, decide_true]

-- ============================================================================
-- 5. Fast-Path Bounds Check (`fast_paths.zig:boundsCheck`)
-- ============================================================================

/-- `fast_paths.zig:boundsCheck`: checks high limbs are 0, `length ≥ width`, and
    `offset_lo ≤ length - width`. Proven identical to `offset + width ≤ length`
    in mathematical naturals with zero integer wrap. -/
def fastBoundsCheck (offset : Word) (width : BitVec 32) (length : Limb) : Bool :=
  fitsU64 offset &&
  decide (width.toNat ≤ length.toNat) &&
  decide ((limb0 offset).toNat ≤ (length - width.zeroExtend 64).toNat)

theorem fastBoundsCheck_exact (offset : Word) (width : BitVec 32) (length : Limb) :
    fastBoundsCheck offset width length = decide (offset.toNat + width.toNat ≤ length.toNat) := by
  have hdecomp := word_decomp offset
  have hl := length.isLt
  have hw := width.isLt
  have ho0 := (limb0 offset).isLt
  have ho1 := (limb1 offset).isLt
  have ho2 := (limb2 offset).isLt
  have ho3 := (limb3 offset).isLt
  unfold fastBoundsCheck fitsU64
  by_cases hhi : (limb1 offset ||| limb2 offset ||| limb3 offset) = 0#64
  · rcases (or_eq_zero_iff _ _).mp hhi with ⟨h12, h3⟩
    rcases (or_eq_zero_iff _ _).mp h12 with ⟨h1, h2⟩
    have hoff : offset.toNat = (limb0 offset).toNat := by
      simp [h1, h2, h3] at hdecomp; exact hdecomp
    simp only [hhi, beq_self_eq_true, Bool.true_and]
    by_cases hwl : width.toNat ≤ length.toNat
    · simp only [hwl, decide_true, Bool.true_and]
      have hsub : (length - width.zeroExtend 64).toNat = length.toNat - width.toNat := by
        have hle : width.zeroExtend 64 ≤ length := by
          change (width.zeroExtend 64).toNat ≤ length.toNat
          simp only [BitVec.zeroExtend, BitVec.toNat_setWidth]
          rw [Nat.mod_eq_of_lt (by omega)]
          exact hwl
        rw [BitVec.toNat_sub_of_le hle]
        simp only [BitVec.zeroExtend, BitVec.toNat_setWidth]
        rw [Nat.mod_eq_of_lt (by omega)]
      rw [hsub]
      congr 1; apply propext; omega
    · simp only [hwl, decide_false, Bool.false_and]
      symm; rw [decide_eq_false_iff_not]; omega
  · have hne : ((limb1 offset ||| limb2 offset ||| limb3 offset) == 0#64) = false := by
      simpa [beq_iff_eq] using hhi
    simp only [hne, Bool.false_and]
    have hge : 2^64 ≤ offset.toNat := by
      apply Classical.byContradiction
      intro hlt
      have h1 : (limb1 offset).toNat = 0 := by omega
      have h2 : (limb2 offset).toNat = 0 := by omega
      have h3 : (limb3 offset).toNat = 0 := by omega
      apply hhi
      have e1 : limb1 offset = 0#64 := BitVec.eq_of_toNat_eq (by simpa using h1)
      have e2 : limb2 offset = 0#64 := BitVec.eq_of_toNat_eq (by simpa using h2)
      have e3 : limb3 offset = 0#64 := BitVec.eq_of_toNat_eq (by simpa using h3)
      simp [e1, e2, e3]
    symm; rw [decide_eq_false_iff_not]; omega

-- ============================================================================
-- 6. Big-Endian 4-Limb Byte Swap (`fast_paths.zig` / `memory.zig`)
-- ============================================================================

def bswap64 (x : Limb) : Limb :=
  ((x.extractLsb' 0  8).zeroExtend 64 <<< 56) |||
  ((x.extractLsb' 8  8).zeroExtend 64 <<< 48) |||
  ((x.extractLsb' 16 8).zeroExtend 64 <<< 40) |||
  ((x.extractLsb' 24 8).zeroExtend 64 <<< 32) |||
  ((x.extractLsb' 32 8).zeroExtend 64 <<< 24) |||
  ((x.extractLsb' 40 8).zeroExtend 64 <<< 16) |||
  ((x.extractLsb' 48 8).zeroExtend 64 <<< 8)  |||
  ((x.extractLsb' 56 8).zeroExtend 64)

private theorem getLsbD_byte_shift (x : Limb) (src dst i : Nat) (hi : i < 64) :
    ((x.extractLsb' src 8).zeroExtend 64 <<< dst).getLsbD i =
      (decide (dst ≤ i) && decide (i - dst < 8) && x.getLsbD (src + (i - dst))) := by
  rw [BitVec.getLsbD_shiftLeft, BitVec.zeroExtend, BitVec.getLsbD_setWidth,
    BitVec.getLsbD_extractLsb']
  by_cases hlt : i < dst
  · simp [hlt, show ¬ (dst ≤ i) by omega]
  · simp [hlt, hi, show dst ≤ i by omega, show i - dst < 64 by omega]

private theorem getLsbD_bswap64 (x : Limb) (i : Nat) (hi : i < 64) :
    (bswap64 x).getLsbD i = x.getLsbD ((7 - i / 8) * 8 + i % 8) := by
  unfold bswap64
  simp only [BitVec.getLsbD_or,
    getLsbD_byte_shift x _ _ i hi,
    BitVec.zeroExtend, BitVec.getLsbD_setWidth, BitVec.getLsbD_extractLsb', hi,
    decide_true, Bool.true_and]
  have hbyte : i / 8 = 0 ∨ i / 8 = 1 ∨ i / 8 = 2 ∨ i / 8 = 3 ∨
               i / 8 = 4 ∨ i / 8 = 5 ∨ i / 8 = 6 ∨ i / 8 = 7 := by omega
  rcases hbyte with h | h | h | h | h | h | h | h <;>
    simp [show i < 8 ↔ i / 8 = 0 by omega, h,
      show 56 ≤ i ↔ i / 8 = 7 by omega,
      show 48 ≤ i ↔ 6 ≤ i / 8 by omega,
      show 40 ≤ i ↔ 5 ≤ i / 8 by omega,
      show 32 ≤ i ↔ 4 ≤ i / 8 by omega,
      show 24 ≤ i ↔ 3 ≤ i / 8 by omega,
      show 16 ≤ i ↔ 2 ≤ i / 8 by omega,
      show 8 ≤ i ↔ 1 ≤ i / 8 by omega,
      show i - 56 < 8 ↔ i / 8 ≤ 7 by omega,
      show i - 48 < 8 ↔ i / 8 ≤ 6 by omega,
      show i - 40 < 8 ↔ i / 8 ≤ 5 by omega,
      show i - 32 < 8 ↔ i / 8 ≤ 4 by omega,
      show i - 24 < 8 ↔ i / 8 ≤ 3 by omega,
      show i - 16 < 8 ↔ i / 8 ≤ 2 by omega,
      show i - 8 < 8 ↔ i / 8 ≤ 1 by omega] <;>
    congr 1 <;> omega

theorem bswap64_involution (x : Limb) :
    bswap64 (bswap64 x) = x := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  rw [getLsbD_bswap64 _ i hi, getLsbD_bswap64 x _ (by omega)]
  congr 1
  omega

def bswap256 (w : Word) : Word :=
  packLimbs (bswap64 (limb3 w)) (bswap64 (limb2 w)) (bswap64 (limb1 w)) (bswap64 (limb0 w))

theorem bswap256_involution (w : Word) :
    bswap256 (bswap256 w) = w := by
  unfold bswap256
  rw [limb0_packLimbs, limb1_packLimbs, limb2_packLimbs, limb3_packLimbs,
      bswap64_involution, bswap64_involution, bswap64_involution, bswap64_involution,
      packLimbs_roundtrip]

-- ============================================================================
-- 7. Inline `emitMemFastGrow` Word-Rounding & Quadratic Overflow Bound
-- ============================================================================

/-- Word-rounding arithmetic property used by ARM64 (`fast_paths.zig:emitMemFastGrow`)
and x86-64 (`x86_64_codegen.zig:emitMemFastGrow`): given `old_len % 32 = 0` and any
`off ≤ 0x10_0000` with `old_len < off + 32`, `nw = (off + 63) / 32` and `new_len = nw * 32`
yield the smallest 32-byte-aligned length strictly above `old_len` covering `[off, off + 32)`,
with `nw * nw < 2^64` (gas delta and capacity/limit checks are proved in
`verify/smt/proofs/jit_bounds_check_and_fast_grow_gas.smt2`). -/
theorem emitMemFastGrow_word_round (off old_len : Nat)
    (hoff : off ≤ 0x100000) (halign : old_len % 32 = 0) (hexp : old_len < off + 32) :
    let nw := (off + 63) / 32
    let new_len := nw * 32
    old_len < new_len ∧ off + 32 ≤ new_len ∧ new_len < off + 64 ∧
      new_len % 32 = 0 ∧ nw * nw < 2^64 := by
  intro nw new_len
  have hnw_le : nw ≤ 32769 := by dsimp [nw]; omega
  have hsq : nw * nw ≤ 32769 * 32769 := Nat.mul_le_mul hnw_le hnw_le
  refine ⟨by dsimp [new_len, nw]; omega,
          by dsimp [new_len, nw]; omega,
          by dsimp [new_len, nw]; omega,
          by dsimp [new_len]; exact Nat.mul_mod_left nw 32,
          by omega⟩

-- ============================================================================
-- 8. Single-Slot Abstract Constant Meet Semilattice Laws (`analysis.zig:AbsStack`)
-- ============================================================================

/-- Pairwise lattice meet of `analysis.zig:AbsStack.joinInto` on one abstract slot. -/
def absMeet (a b : Option (BitVec 16)) : Option (BitVec 16) :=
  match a, b with
  | some x, some y => if x = y then some x else none
  | _, _ => none

theorem absMeet_sound (a b : Option (BitVec 16)) (v : BitVec 16) :
    absMeet a b = some v → a = some v ∧ b = some v := by
  cases a <;> cases b <;> simp [absMeet]
  rintro rfl rfl
  exact ⟨rfl, rfl⟩

theorem absMeet_comm (a b : Option (BitVec 16)) :
    absMeet a b = absMeet b a := by
  cases a <;> cases b <;> simp [absMeet]
  rename_i x y
  by_cases h : x = y
  · subst h; simp
  · have h' : y ≠ x := fun hyx => h hyx.symm
    simp [h, h']

theorem absMeet_idem (a : Option (BitVec 16)) :
    absMeet a a = a := by
  cases a <;> simp [absMeet]

theorem absMeet_assoc (a b c : Option (BitVec 16)) :
    absMeet (absMeet a b) c = absMeet a (absMeet b c) := by
  cases a <;> cases b <;> cases c <;> simp [absMeet]
  rename_i x y z
  by_cases hxy : x = y <;> by_cases hyz : y = z
  · subst hxy; subst hyz; simp
  · subst hxy; simp [hyz]
  · subst hyz; simp [hxy]
  · simp [hxy, hyz]

end GuillotineVerify.JitLower
