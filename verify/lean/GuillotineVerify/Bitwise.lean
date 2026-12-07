import Std

namespace GuillotineVerify.Bitwise

abbrev Word := BitVec 256

def mask160 : Word := (1#256 <<< 160) - 1#256

/-- EVM `SHL(shift, val)`: 0 if shift ≥ 256, else val <<< shift.toNat. -/
def evmShl (shift val : Word) : Word :=
  if shift.toNat ≥ 256 then 0 else val <<< shift.toNat

/-- EVM `SHR(shift, val)`: 0 if shift ≥ 256, else val >>> shift.toNat. -/
def evmShr (shift val : Word) : Word :=
  if shift.toNat ≥ 256 then 0 else val >>> shift.toNat

/-- EVM `ISZERO(x)`: 1 if x == 0 else 0. -/
def evmIsZero (x : Word) : Word := if x == 0#256 then 1#256 else 0#256

/-- EVM `EQ(a, b)`: 1 if a == b else 0. -/
def evmEq (a b : Word) : Word := if a == b then 1#256 else 0#256

/-- EVM `LT(a, b)`: 1 if a < b (unsigned) else 0. -/
def evmLt (a b : Word) : Word := if a < b then 1#256 else 0#256

/-- EVM `GT(a, b)`: 1 if a > b (unsigned) else 0. -/
def evmGt (a b : Word) : Word := if b < a then 1#256 else 0#256

/-- Narrow-limb address mask: zeroing upper 96 bits equals `x &&& mask160`. -/
def mask160Limbs (x : Word) : Word :=
  (x.extractLsb' 0 160).zeroExtend 256

@[simp]
theorem getLsbD_mask160 (i : Nat) : mask160.getLsbD i = decide (i < 160) := by
  have hnat : mask160.toNat = 2 ^ 160 - 1 := by decide
  rw [← BitVec.testBit_toNat, hnat]
  exact Nat.testBit_two_pow_sub_one 160 i

theorem mask160Limbs_eq_and (x : Word) :
    mask160Limbs x = x &&& mask160 := by
  unfold mask160Limbs
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  simp only [BitVec.zeroExtend, BitVec.getLsbD_setWidth, BitVec.getLsbD_extractLsb',
    BitVec.getLsbD_and, getLsbD_mask160, hi, decide_true, Bool.true_and, Nat.zero_add]
  by_cases h160 : i < 160 <;> simp [h160]

theorem and_mask160_idempotent (x : Word) :
    (x &&& mask160) &&& mask160 = x &&& mask160 := by
  rw [BitVec.and_assoc, BitVec.and_self]

theorem evmShl_zero_shift (val : Word) : evmShl 0#256 val = val := by
  unfold evmShl; simp

theorem evmShr_zero_shift (val : Word) : evmShr 0#256 val = val := by
  unfold evmShr; simp

theorem evmShl_ge_256 (shift val : Word) (h : shift.toNat ≥ 256) :
    evmShl shift val = 0#256 := by
  unfold evmShl; simp [h]

theorem evmShr_ge_256 (shift val : Word) (h : shift.toNat ≥ 256) :
    evmShr shift val = 0#256 := by
  unfold evmShr; simp [h]

/-- Fast `PUSH1_SHL` handler (`s : BitVec 8`): zero-extended shift < 256 always uses `val <<< s.toNat`. -/
theorem push1_shl_fast_eq_spec (s : BitVec 8) (val : Word) :
    evmShl (s.zeroExtend 256) val = val <<< s.toNat := by
  unfold evmShl
  have hs : s.toNat < 256 := s.isLt
  have hge : ¬ (256 ≤ s.toNat) := by omega
  simp [BitVec.zeroExtend, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show s.toNat < 2^256 by omega), hge]

/-- Fast `PUSH1_SHR` handler (`s : BitVec 8`): zero-extended shift < 256 always uses `val >>> s.toNat`. -/
theorem push1_shr_fast_eq_spec (s : BitVec 8) (val : Word) :
    evmShr (s.zeroExtend 256) val = val >>> s.toNat := by
  unfold evmShr
  have hs : s.toNat < 256 := s.isLt
  have hge : ¬ (256 ≤ s.toNat) := by omega
  simp [BitVec.zeroExtend, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (show s.toNat < 2^256 by omega), hge]

theorem xor_self_zero (x : Word) : x ^^^ x = 0#256 := BitVec.xor_self
theorem xor_involution (x y : Word) : (x ^^^ y) ^^^ y = x := by
  rw [BitVec.xor_assoc, BitVec.xor_self, BitVec.xor_zero]
theorem not_not_eq (x : Word) : ~~~(~~~x) = x := BitVec.not_not
theorem de_morgan_and (x y : Word) : ~~~(x &&& y) = ~~~x ||| ~~~y := BitVec.not_and
theorem de_morgan_or (x y : Word) : ~~~(x ||| y) = ~~~x &&& ~~~y := BitVec.not_or
theorem add_sub_cancel (x y : Word) : (x + y) - y = x := BitVec.add_sub_cancel x y
theorem sub_add_cancel (x y : Word) : (x - y) + y = x := BitVec.sub_add_cancel x y
theorem neg_eq_not_add_one (x : Word) : -x = ~~~x + 1#256 := BitVec.neg_eq_not_add x

theorem evmEq_symm (a b : Word) : evmEq a b = evmEq b a := by
  unfold evmEq
  by_cases h : a = b
  · subst h; simp
  · have hne : b ≠ a := Ne.symm h
    simp [h, hne]

theorem evmEq_refl (a : Word) : evmEq a a = 1#256 := by
  unfold evmEq; simp

theorem evmGt_eq_lt_swap (a b : Word) : evmGt a b = evmLt b a := rfl

theorem evmLt_irrefl (a : Word) : evmLt a a = 0#256 := by
  unfold evmLt
  have h : ¬ (a < a) := by
    change ¬ (a.toNat < a.toNat)
    omega
  simp [h]

theorem evmLt_gt_exclusive (a b : Word) :
    evmLt a b = 0#256 ∨ evmGt a b = 0#256 := by
  unfold evmLt evmGt
  by_cases h : a < b
  · right
    have hnot : ¬ (b < a) := by
      intro hba
      have h1 : a.toNat < b.toNat := h
      have h2 : b.toNat < a.toNat := hba
      omega
    simp [hnot]
  · left; simp [h]

/-- Fused `EQ; ISZERO` equivalence with `a != b`. -/
theorem evmIsZero_eq_iff_ne (a b : Word) :
    (evmIsZero (evmEq a b) != 0#256) = (a != b) := by
  unfold evmIsZero evmEq
  by_cases h : a = b <;> simp [h]

/-- Fused `ISZERO; ISZERO` normalizes any word to `{0, 1}`. -/
theorem evmIsZero_double (x : Word) :
    evmIsZero (evmIsZero x) = if x == 0#256 then 0#256 else 1#256 := by
  unfold evmIsZero
  by_cases h : x = 0#256 <;> simp [h]

/-- `ISZERO` on an `LT` result equals `b ≤ a` (unsigned). -/
theorem evmIsZero_lt_eq_ge (a b : Word) :
    (evmIsZero (evmLt a b) != 0#256) = (b ≤ a) := by
  unfold evmIsZero evmLt
  by_cases h : a < b
  · have hle : ¬ (b ≤ a) := by
      change ¬ (b.toNat ≤ a.toNat)
      have h1 : a.toNat < b.toNat := h
      omega
    simp [h, hle]
  · have hle : b ≤ a := by
      change b.toNat ≤ a.toNat
      have h1 : ¬ (a.toNat < b.toNat) := h
      omega
    simp [h, hle]

/-- `ISZERO` on a `GT` result equals `a ≤ b` (unsigned). -/
theorem evmIsZero_gt_eq_le (a b : Word) :
    (evmIsZero (evmGt a b) != 0#256) = (a ≤ b) :=
  evmIsZero_lt_eq_ge b a

/-- EVM `BYTE(idx, val)` specification: extract byte `idx` (MSB = 0) or 0 if `idx ≥ 32`. -/
def evmByteRef (idx val : Word) : Word :=
  if idx.toNat ≥ 32 then 0
  else (val >>> ((31 - idx.toNat) * 8)) &&& 0xFF#256

/-- Limb-direct `BYTE(idx, val)` matching `verified_ops.byteFast` and the little-endian
single-byte stack load `sp[1][31 - idx]` in `handlers_bitwise.zig` / `tco_tier0.zig`. -/
def byteLimbFast (idx val : Word) : Word :=
  if idx.toNat ≥ 32 then 0
  else
    let b := idx.toNat
    let limbIdx := 3 - (b / 8)
    let bitShift := (7 - (b % 8)) * 8
    let limb : BitVec 64 := val.extractLsb' (limbIdx * 64) 64
    ((limb >>> bitShift) &&& 0xFF#64).zeroExtend 256

/-- Limb-direct and little-endian byte extraction equal the EVM `BYTE` specification
for all 2^512 `(idx, val)` inputs. -/
theorem byteLimbFast_eq_evmByteRef (idx val : Word) :
    byteLimbFast idx val = evmByteRef idx val := by
  unfold byteLimbFast evmByteRef
  split
  · rfl
  · rename_i hlt
    have hb : idx.toNat < 32 := by omega
    have hshift : (3 - idx.toNat / 8) * 64 + (7 - idx.toNat % 8) * 8 = (31 - idx.toNat) * 8 := by
      omega
    apply BitVec.eq_of_getLsbD_eq
    intro i hi
    simp only [BitVec.zeroExtend, BitVec.getLsbD_setWidth, BitVec.getLsbD_and,
      BitVec.getLsbD_ushiftRight, BitVec.getLsbD_extractLsb', hi, decide_true, Bool.true_and]
    by_cases hi8 : i < 8
    · have hff64 : (0xFF#64 : BitVec 64).getLsbD i = true := by
        rw [← BitVec.testBit_toNat]
        have hnat : (0xFF#64 : BitVec 64).toNat = 2 ^ 8 - 1 := by decide
        rw [hnat, Nat.testBit_two_pow_sub_one]; exact decide_eq_true hi8
      have hff256 : (0xFF#256 : BitVec 256).getLsbD i = true := by
        rw [← BitVec.testBit_toNat]
        have hnat : (0xFF#256 : BitVec 256).toNat = 2 ^ 8 - 1 := by decide
        rw [hnat, Nat.testBit_two_pow_sub_one]; exact decide_eq_true hi8
      have hsum64 : (7 - idx.toNat % 8) * 8 + i < 64 := by omega
      simp only [hsum64, hff64, hff256, decide_true, Bool.true_and, Bool.and_true]
      congr 1
      omega
    · have hff256 : (0xFF#256 : BitVec 256).getLsbD i = false := by
        rw [← BitVec.testBit_toNat]
        have hnat : (0xFF#256 : BitVec 256).toNat = 2 ^ 8 - 1 := by decide
        rw [hnat, Nat.testBit_two_pow_sub_one]; exact decide_eq_false hi8
      have hff64 : (0xFF#64 : BitVec 64).getLsbD i = false := by
        rw [← BitVec.testBit_toNat]
        have hnat : (0xFF#64 : BitVec 64).toNat = 2 ^ 8 - 1 := by decide
        rw [hnat, Nat.testBit_two_pow_sub_one]; exact decide_eq_false hi8
      simp only [hff64, hff256, Bool.and_false]

end GuillotineVerify.Bitwise
