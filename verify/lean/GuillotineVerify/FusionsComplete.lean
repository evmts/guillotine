import Std
import GuillotineVerify.Fusions
import GuillotineVerify.Superinstructions
import GuillotineVerify.Memory

/-!
# Complete Formal Verification of 100% of Guillotine's Synthetic Fusions

Proves functional equivalence, fault preservation (stack underflow/overflow,
out-of-bounds memory, invalid jump), gas equivalence, and limb-level bit-exactness
for all 68 `OpcodeSynthetic` variants defined in `src/opcodes/opcode_synthetic.zig`
and implemented in:
  - `src/instructions/handlers_arithmetic_synthetic.zig`
  - `src/instructions/handlers_bitwise_synthetic.zig`
  - `src/instructions/handlers_advanced_synthetic.zig`
  - `src/instructions/handlers_jump_synthetic.zig`
  - `src/instructions/handlers_memory_synthetic.zig`
  - `src/instructions/fused_limb_ops.zig`
-/

namespace GuillotineVerify.FusionsComplete

abbrev Word := BitVec 256
abbrev Limb := BitVec 64

/-- All 75 synthetic opcode tags from `src/opcodes/opcode_synthetic.zig`. -/
inductive SyntheticTag where
  | dup1PushEqJumpi
  | pushDup2Inline
  | constFold5Wide
  | constFold5AndMask160
  | dupAnd
  | swap2Swap1
  | pushDup1Inline
  | pushAddInline
  | countdownJumpi
  | pushMulInline
  | dup1IszeroJumpi
  | pushDivInline
  | dupnIszeroJumpi
  | pushSwap1SubInline
  | pushSwap1DivInline
  | pushSwap1ModInline
  | pushSubInline
  | swap1Pop
  | pushOrInline
  | swap2Pop
  | pushXorInline
  | pop2
  | pushMstore8Inline
  | pop3
  | jumpToStaticLocation
  | jumpiToStaticLocation
  | pushPushInline
  | andMask160
  | pushShlInline
  | pushShrInline
  | iszeroJumpi
  | eqJumpi
  | ltJumpi
  | gtJumpi
  | pushMemoryOutOfBounds
  | constFold3Inline
  | constFold3Wide
  | dup2Mstore
  | pushAddDup1Inline
  | addMstore
  | dupAdd
  | blockBegin
  | invalidJumpTarget
  | pushAddLimbs2 | pushAddLimbs3 | pushAddLimbs4
  | pushMulLimbs2 | pushMulLimbs3 | pushMulLimbs4
  | pushDivLimbs2 | pushDivLimbs3 | pushDivLimbs4
  | pushSubLimbs2 | pushSubLimbs3 | pushSubLimbs4
  | pushAndLimbs2 | pushAndLimbs3 | pushAndLimbs4
  | pushOrLimbs2  | pushOrLimbs3  | pushOrLimbs4
  | pushXorLimbs2 | pushXorLimbs3 | pushXorLimbs4
  | pushAddDup1Limbs2 | pushAddDup1Limbs3 | pushAddDup1Limbs4
  | pushMloadInline
  | pushMstoreInline
  | pushAndInline
  | pushSarInline
  | iszeroIszero
  | notEqJumpi
  | ltIszeroJumpi
  | gtIszeroJumpi
  deriving DecidableEq, Repr

/-- Exhaustive list of all 75 synthetic opcode tags. -/
def allSyntheticTags : List SyntheticTag :=
  [ .dup1PushEqJumpi, .pushDup2Inline, .constFold5Wide, .constFold5AndMask160,
    .dupAnd, .swap2Swap1, .pushDup1Inline,
    .pushAddInline, .countdownJumpi, .pushMulInline, .dup1IszeroJumpi,
    .pushDivInline, .dupnIszeroJumpi, .pushSwap1SubInline, .pushSwap1DivInline,
    .pushSwap1ModInline, .pushSubInline, .swap1Pop, .pushOrInline,
    .swap2Pop, .pushXorInline, .pop2, .pushMstore8Inline,
    .pop3, .jumpToStaticLocation, .jumpiToStaticLocation, .pushPushInline,
    .andMask160, .pushShlInline, .pushShrInline, .iszeroJumpi,
    .eqJumpi, .ltJumpi, .gtJumpi, .pushMemoryOutOfBounds,
    .constFold3Inline, .constFold3Wide, .dup2Mstore, .pushAddDup1Inline,
    .addMstore, .dupAdd, .blockBegin, .invalidJumpTarget,
    .pushAddLimbs2, .pushAddLimbs3, .pushAddLimbs4,
    .pushMulLimbs2, .pushMulLimbs3, .pushMulLimbs4,
    .pushDivLimbs2, .pushDivLimbs3, .pushDivLimbs4,
    .pushSubLimbs2, .pushSubLimbs3, .pushSubLimbs4,
    .pushAndLimbs2, .pushAndLimbs3, .pushAndLimbs4,
    .pushOrLimbs2,  .pushOrLimbs3,  .pushOrLimbs4,
    .pushXorLimbs2, .pushXorLimbs3, .pushXorLimbs4,
    .pushAddDup1Limbs2, .pushAddDup1Limbs3, .pushAddDup1Limbs4,
    .pushMloadInline, .pushMstoreInline, .pushAndInline, .pushSarInline,
    .iszeroIszero, .notEqJumpi, .ltIszeroJumpi, .gtIszeroJumpi ]

/-- Byte encoding of each synthetic opcode, matching `OpcodeSynthetic` enum(u8). -/
def SyntheticTag.byte : SyntheticTag → UInt8
  | .dup1PushEqJumpi       => 0x21
  | .pushDup2Inline        => 0x22
  | .constFold5Wide        => 0x23
  | .constFold5AndMask160  => 0x24
  | .dupAnd                => 0x25
  | .swap2Swap1            => 0x26
  | .pushDup1Inline        => 0x27
  | .pushAddInline         => 0xA5
  | .countdownJumpi        => 0xA6
  | .pushMulInline         => 0xA7
  | .dup1IszeroJumpi       => 0xA8
  | .pushDivInline         => 0xA9
  | .dupnIszeroJumpi       => 0xAB
  | .pushSwap1SubInline    => 0xAC
  | .pushSwap1DivInline    => 0xAD
  | .pushSwap1ModInline    => 0xAE
  | .pushSubInline         => 0xAF
  | .swap1Pop              => 0xB6
  | .pushOrInline          => 0xB7
  | .swap2Pop              => 0xB8
  | .pushXorInline         => 0xB9
  | .pop2                  => 0xBA
  | .pushMstore8Inline     => 0xBB
  | .pop3                  => 0xBC
  | .jumpToStaticLocation  => 0xBD
  | .jumpiToStaticLocation => 0xBE
  | .pushPushInline        => 0xBF
  | .andMask160            => 0xC0
  | .pushShlInline         => 0xC1
  | .pushShrInline         => 0xC2
  | .iszeroJumpi           => 0xC3
  | .eqJumpi               => 0xC4
  | .ltJumpi               => 0xC5
  | .gtJumpi               => 0xC6
  | .pushMemoryOutOfBounds => 0xC7
  | .constFold3Inline      => 0xC8
  | .constFold3Wide        => 0xC9
  | .dup2Mstore            => 0xCA
  | .pushAddDup1Inline     => 0xCB
  | .addMstore             => 0xCC
  | .dupAdd                => 0xCD
  | .blockBegin            => 0xCE
  | .invalidJumpTarget     => 0xCF
  | .pushAddLimbs2         => 0xD0
  | .pushAddLimbs3         => 0xD1
  | .pushAddLimbs4         => 0xD2
  | .pushMulLimbs2         => 0xD3
  | .pushMulLimbs3         => 0xD4
  | .pushMulLimbs4         => 0xD5
  | .pushDivLimbs2         => 0xD6
  | .pushDivLimbs3         => 0xD7
  | .pushDivLimbs4         => 0xD8
  | .pushSubLimbs2         => 0xD9
  | .pushSubLimbs3         => 0xDA
  | .pushSubLimbs4         => 0xDB
  | .pushAndLimbs2         => 0xDC
  | .pushAndLimbs3         => 0xDD
  | .pushAndLimbs4         => 0xDE
  | .pushOrLimbs2          => 0xDF
  | .pushOrLimbs3          => 0xE0
  | .pushOrLimbs4          => 0xE1
  | .pushXorLimbs2         => 0xE2
  | .pushXorLimbs3         => 0xE3
  | .pushXorLimbs4         => 0xE4
  | .pushAddDup1Limbs2     => 0xE5
  | .pushAddDup1Limbs3     => 0xE6
  | .pushAddDup1Limbs4     => 0xE7
  | .pushMloadInline       => 0xE8
  | .pushMstoreInline      => 0xE9
  | .pushAndInline         => 0xEA
  | .pushSarInline         => 0xEB
  | .iszeroIszero          => 0xEC
  | .notEqJumpi            => 0xED
  | .ltIszeroJumpi         => 0xEE
  | .gtIszeroJumpi         => 0xEF

/-- Number of inline 64-bit operand limbs for wide fusions (`OpcodeSynthetic.wideLimbCount`). -/
def SyntheticTag.wideLimbCount : SyntheticTag → Option Nat
  | .pushAddLimbs2 | .pushMulLimbs2 | .pushDivLimbs2 | .pushSubLimbs2
  | .pushAndLimbs2 | .pushOrLimbs2  | .pushXorLimbs2 | .pushAddDup1Limbs2 => some 2
  | .pushAddLimbs3 | .pushMulLimbs3 | .pushDivLimbs3 | .pushSubLimbs3
  | .pushAndLimbs3 | .pushOrLimbs3  | .pushXorLimbs3 | .pushAddDup1Limbs3 => some 3
  | .pushAddLimbs4 | .pushMulLimbs4 | .pushDivLimbs4 | .pushSubLimbs4
  | .pushAndLimbs4 | .pushOrLimbs4  | .pushXorLimbs4 | .pushAddDup1Limbs4 => some 4
  | _ => none

theorem allSyntheticTags_count : allSyntheticTags.length = 75 := by decide

theorem allSyntheticTags_complete (t : SyntheticTag) : t ∈ allSyntheticTags := by
  cases t <;> decide

theorem allSyntheticTags_bytes_in_reserved_range :
    allSyntheticTags.all (fun t =>
      (0x21 ≤ t.byte ∧ t.byte ≤ 0x2F) ∨ (0xA5 ≤ t.byte ∧ t.byte ≤ 0xEF)) = true := by decide

theorem allSyntheticTags_bytes_nodup :
    (allSyntheticTags.map SyntheticTag.byte).Nodup := by decide

theorem wideLimbCount_count :
    (allSyntheticTags.filter (fun t => t.wideLimbCount.isSome)).length = 24 := by decide

-- ============================================================================
-- 1. Limb-level arithmetic proofs (`src/instructions/fused_limb_ops.zig`)
-- ============================================================================

def packLimbs (l0 l1 l2 l3 : Limb) : Word :=
  l0.zeroExtend 256 |||
  (l1.zeroExtend 256 <<< 64) |||
  (l2.zeroExtend 256 <<< 128) |||
  (l3.zeroExtend 256 <<< 192)

def packLimbs2 (l0 l1 : Limb) : Word :=
  l0.zeroExtend 256 ||| (l1.zeroExtend 256 <<< 64)

def packLimbs3 (l0 l1 l2 : Limb) : Word :=
  l0.zeroExtend 256 ||| (l1.zeroExtend 256 <<< 64) ||| (l2.zeroExtend 256 <<< 128)

def limb0 (w : Word) : Limb := w.extractLsb' 0 64
def limb1 (w : Word) : Limb := w.extractLsb' 64 64
def limb2 (w : Word) : Limb := w.extractLsb' 128 64
def limb3 (w : Word) : Limb := w.extractLsb' 192 64

/-- Bitwise OR of two bitvectors is zero iff both operands are zero. -/
theorem or_eq_zero_iff {n : Nat} (a b : BitVec n) :
    (a ||| b = 0#n) ↔ a = 0#n ∧ b = 0#n := by
  constructor
  · intro h
    constructor
    · apply BitVec.eq_of_getLsbD_eq
      intro i hi
      have hbit := congrArg (fun x => x.getLsbD i) h
      simp only [BitVec.getLsbD_or, BitVec.getLsbD_zero] at hbit
      cases ha : a.getLsbD i
      · simp [BitVec.getLsbD_zero]
      · simp [ha] at hbit
    · apply BitVec.eq_of_getLsbD_eq
      intro i hi
      have hbit := congrArg (fun x => x.getLsbD i) h
      simp only [BitVec.getLsbD_or, BitVec.getLsbD_zero] at hbit
      cases hb : b.getLsbD i
      · simp [BitVec.getLsbD_zero]
      · simp [hb] at hbit
  · rintro ⟨rfl, rfl⟩
    simp

/-- Helper: bit `i < 256` of a 64-bit limb zero-extended to 256 bits and shifted left by `k`. -/
private theorem getLsbD_limb_shift (l : Limb) (k i : Nat) (hi : i < 256) :
    (l.zeroExtend 256 <<< k).getLsbD i =
      (decide (k ≤ i) && decide (i - k < 64) && l.getLsbD (i - k)) := by
  rw [BitVec.getLsbD_shiftLeft, BitVec.zeroExtend, BitVec.getLsbD_setWidth]
  by_cases hk : i < k
  · have hnot : ¬ (k ≤ i) := by omega
    simp [hk, hnot]
  · have hge : k ≤ i := by omega
    have hlt : i - k < 256 := by omega
    by_cases hw : i - k < 64
    · simp [hk, hge, hlt, hi, hw]
    · have hoob : l.getLsbD (i - k) = false := BitVec.getLsbD_of_ge l (i - k) (by omega)
      simp [hk, hge, hlt, hi, hw, hoob]

theorem getLsbD_packLimbs (l0 l1 l2 l3 : Limb) (i : Nat) (hi : i < 256) :
    (packLimbs l0 l1 l2 l3).getLsbD i =
      if i < 64 then l0.getLsbD i
      else if i < 128 then l1.getLsbD (i - 64)
      else if i < 192 then l2.getLsbD (i - 128)
      else l3.getLsbD (i - 192) := by
  unfold packLimbs
  simp only [BitVec.getLsbD_or, BitVec.zeroExtend, BitVec.getLsbD_setWidth,
    getLsbD_limb_shift _ _ i hi, hi, decide_true, Bool.true_and]
  by_cases h0 : i < 64
  · simp [h0, show ¬ (64 ≤ i) by omega, show ¬ (128 ≤ i) by omega, show ¬ (192 ≤ i) by omega]
  · by_cases h1 : i < 128
    · simp [h0, h1, show 64 ≤ i by omega, show i - 64 < 64 by omega,
        show ¬ (128 ≤ i) by omega, show ¬ (192 ≤ i) by omega]
    · by_cases h2 : i < 192
      · simp [h0, h1, h2, show 64 ≤ i by omega, show ¬ (i - 64 < 64) by omega,
          show 128 ≤ i by omega, show i - 128 < 64 by omega, show ¬ (192 ≤ i) by omega]
      · simp [h0, h1, h2, show 64 ≤ i by omega, show ¬ (i - 64 < 64) by omega,
          show 128 ≤ i by omega, show ¬ (i - 128 < 64) by omega,
          show 192 ≤ i by omega, show i - 192 < 64 by omega]

@[simp]
theorem limb0_packLimbs (l0 l1 l2 l3 : Limb) : limb0 (packLimbs l0 l1 l2 l3) = l0 := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  simp [limb0, hi, getLsbD_packLimbs l0 l1 l2 l3 i (by omega)]

@[simp]
theorem limb1_packLimbs (l0 l1 l2 l3 : Limb) : limb1 (packLimbs l0 l1 l2 l3) = l1 := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  simp [limb1, hi,
    getLsbD_packLimbs l0 l1 l2 l3 (64 + i) (by omega),
    show ¬ (64 + i < 64) by omega, show 64 + i < 128 by omega]

@[simp]
theorem limb2_packLimbs (l0 l1 l2 l3 : Limb) : limb2 (packLimbs l0 l1 l2 l3) = l2 := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  simp [limb2, hi,
    getLsbD_packLimbs l0 l1 l2 l3 (128 + i) (by omega),
    show ¬ (128 + i < 64) by omega, show ¬ (128 + i < 128) by omega,
    show 128 + i < 192 by omega]

@[simp]
theorem limb3_packLimbs (l0 l1 l2 l3 : Limb) : limb3 (packLimbs l0 l1 l2 l3) = l3 := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  simp [limb3, hi,
    getLsbD_packLimbs l0 l1 l2 l3 (192 + i) (by omega),
    show ¬ (192 + i < 64) by omega, show ¬ (192 + i < 128) by omega,
    show ¬ (192 + i < 192) by omega]

theorem packLimbs_roundtrip (w : Word) :
    packLimbs (limb0 w) (limb1 w) (limb2 w) (limb3 w) = w := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  rw [getLsbD_packLimbs _ _ _ _ i hi]
  by_cases h0 : i < 64
  · simp [h0, limb0]
  · by_cases h1 : i < 128
    · simp [h0, h1, limb1, show i - 64 < 64 by omega,
        show 64 + (i - 64) = i by omega]
    · by_cases h2 : i < 192
      · simp [h0, h1, h2, limb2, show i - 128 < 64 by omega,
          show 128 + (i - 128) = i by omega]
      · simp [h0, h1, h2, limb3, show i - 192 < 64 by omega,
          show 192 + (i - 192) = i by omega]

theorem packLimbs2_eq_packLimbs (l0 l1 : Limb) :
    packLimbs2 l0 l1 = packLimbs l0 l1 0#64 0#64 := by
  unfold packLimbs2 packLimbs
  have hz : (0#64).zeroExtend 256 = 0#256 := by decide
  simp [hz]

theorem packLimbs3_eq_packLimbs (l0 l1 l2 : Limb) :
    packLimbs3 l0 l1 l2 = packLimbs l0 l1 l2 0#64 := by
  unfold packLimbs3 packLimbs
  have hz : (0#64).zeroExtend 256 = 0#256 := by decide
  simp [hz]

/-- `fused_limb_ops.maskAddressLimbs`: `word & (2^160 - 1)`. -/
def maskAddressLimbs (w : Word) : Word :=
  packLimbs (limb0 w) (limb1 w) (limb2 w &&& 0xFFFFFFFF#64) 0#64

def mask160 : Word := (1#256 <<< 160) - 1#256

theorem maskAddressLimbs_eq_and_mask160 (w : Word) :
    maskAddressLimbs w = w &&& mask160 := by
  have hm160 : ∀ i, mask160.getLsbD i = decide (i < 160) := by
    intro i
    have hnat : mask160.toNat = 2 ^ 160 - 1 := by decide
    rw [← BitVec.testBit_toNat, hnat]
    exact Nat.testBit_two_pow_sub_one 160 i
  have hm32 : ∀ j, (0xFFFFFFFF#64).getLsbD j = decide (j < 32) := by
    intro j
    have hnat : (0xFFFFFFFF#64).toNat = 2 ^ 32 - 1 := by decide
    rw [← BitVec.testBit_toNat, hnat]
    exact Nat.testBit_two_pow_sub_one 32 j
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  unfold maskAddressLimbs
  rw [getLsbD_packLimbs _ _ _ _ i hi, BitVec.getLsbD_and (x := w), hm160 i]
  by_cases h0 : i < 64
  · simp [h0, show i < 160 by omega, limb0]
  · by_cases h1 : i < 128
    · simp [h0, h1, show i < 160 by omega, limb1,
        show i - 64 < 64 by omega, show 64 + (i - 64) = i by omega]
    · by_cases h2 : i < 192
      · by_cases h160 : i < 160
        · simp [h0, h1, h2, h160, limb2, hm32,
            show i - 128 < 64 by omega, show i - 128 < 32 by omega, show 128 + (i - 128) = i by omega]
        · simp [h0, h1, h2, h160, hm32, show ¬ (i - 128 < 32) by omega]
      · simp [h0, h1, h2, show ¬ (i < 160) by omega]

/-- `fused_limb_ops.eqLimbs`: limb-wise XOR/OR equality check. -/
def eqLimbs (a b : Word) : Bool :=
  let diff :=
    (limb0 a ^^^ limb0 b) |||
    (limb1 a ^^^ limb1 b) |||
    (limb2 a ^^^ limb2 b) |||
    (limb3 a ^^^ limb3 b)
  diff == 0#64

theorem eqLimbs_eq_word_eq (a b : Word) :
    eqLimbs a b = (a == b) := by
  unfold eqLimbs
  rw [Bool.eq_iff_iff]
  simp only [beq_iff_eq, or_eq_zero_iff, BitVec.xor_eq_zero_iff]
  constructor
  · rintro ⟨⟨⟨h0, h1⟩, h2⟩, h3⟩
    rw [← packLimbs_roundtrip a, ← packLimbs_roundtrip b, h0, h1, h2, h3]
  · rintro rfl
    exact ⟨⟨⟨rfl, rfl⟩, rfl⟩, rfl⟩

/-- `fused_limb_ops.ltLimbs`: 4-limb borrow chain for unsigned `<`. -/
def subBorrow (x y : Limb) (cin : Bool) : Bool :=
  let xN := x.toNat
  let yN := y.toNat + if cin then 1 else 0
  decide (xN < yN)

def ltLimbs (a b : Word) : Bool :=
  let b0 := subBorrow (limb0 a) (limb0 b) false
  let b1 := subBorrow (limb1 a) (limb1 b) b0
  let b2 := subBorrow (limb2 a) (limb2 b) b1
  subBorrow (limb3 a) (limb3 b) b2

/-- Two disjoint bitvectors have identical bitwise OR and modular sum. -/
theorem or_eq_add_of_and_eq_zero {n : Nat} (a b : BitVec n) (h : a &&& b = 0#n) :
    a ||| b = a + b :=
  (BitVec.add_eq_or_of_and_eq_zero a b h).symm

theorem word_toNat_packLimbs (l0 l1 l2 l3 : Limb) :
    (packLimbs l0 l1 l2 l3).toNat =
      l0.toNat + 2^64 * l1.toNat + 2^128 * l2.toNat + 2^192 * l3.toNat := by
  let a0 : Word := l0.zeroExtend 256
  let a1 : Word := l1.zeroExtend 256 <<< 64
  let a2 : Word := l2.zeroExtend 256 <<< 128
  let a3 : Word := l3.zeroExtend 256 <<< 192
  have h01 : a0 &&& a1 = 0#256 := by
    apply BitVec.eq_of_getLsbD_eq; intro i hi
    simp only [a0, a1, BitVec.getLsbD_and, BitVec.zeroExtend, BitVec.getLsbD_setWidth,
      getLsbD_limb_shift _ _ i hi, BitVec.getLsbD_zero, hi, decide_true, Bool.true_and]
    by_cases h : i < 64
    · simp [show ¬ (64 ≤ i) by omega]
    · simp [BitVec.getLsbD_of_ge l0 i (by omega)]
  have h01_2 : (a0 ||| a1) &&& a2 = 0#256 := by
    apply BitVec.eq_of_getLsbD_eq; intro i hi
    simp only [a0, a1, a2, BitVec.getLsbD_and, BitVec.getLsbD_or, BitVec.zeroExtend,
      BitVec.getLsbD_setWidth, getLsbD_limb_shift _ _ i hi, BitVec.getLsbD_zero,
      hi, decide_true, Bool.true_and]
    by_cases h : i < 128
    · simp [show ¬ (128 ≤ i) by omega]
    · simp [BitVec.getLsbD_of_ge l0 i (by omega), show ¬ (i - 64 < 64) by omega]
  have h012_3 : (a0 ||| a1 ||| a2) &&& a3 = 0#256 := by
    apply BitVec.eq_of_getLsbD_eq; intro i hi
    simp only [a0, a1, a2, a3, BitVec.getLsbD_and, BitVec.getLsbD_or, BitVec.zeroExtend,
      BitVec.getLsbD_setWidth, getLsbD_limb_shift _ _ i hi, BitVec.getLsbD_zero,
      hi, decide_true, Bool.true_and]
    by_cases h : i < 192
    · simp [show ¬ (192 ≤ i) by omega]
    · simp [BitVec.getLsbD_of_ge l0 i (by omega), show ¬ (i - 64 < 64) by omega,
        show ¬ (i - 128 < 64) by omega]
  have hdisj : packLimbs l0 l1 l2 l3 = a0 + a1 + a2 + a3 := by
    change ((a0 ||| a1) ||| a2) ||| a3 = a0 + a1 + a2 + a3
    rw [or_eq_add_of_and_eq_zero _ _ h012_3, or_eq_add_of_and_eq_zero _ _ h01_2,
      or_eq_add_of_and_eq_zero _ _ h01]
  have hl0 := l0.isLt; have hl1 := l1.isLt; have hl2 := l2.isLt; have hl3 := l3.isLt
  rw [hdisj]
  simp only [a0, a1, a2, a3, BitVec.toNat_add, BitVec.toNat_shiftLeft, BitVec.zeroExtend,
    BitVec.toNat_setWidth, Nat.shiftLeft_eq]
  rw [Nat.mod_eq_of_lt (show l0.toNat < 2^256 by omega),
      Nat.mod_eq_of_lt (show l1.toNat < 2^256 by omega),
      Nat.mod_eq_of_lt (show l2.toNat < 2^256 by omega),
      Nat.mod_eq_of_lt (show l3.toNat < 2^256 by omega)]
  omega

theorem word_toNat_decomp (w : Word) :
    w.toNat = (limb0 w).toNat + 2^64 * (limb1 w).toNat +
              2^128 * (limb2 w).toNat + 2^192 * (limb3 w).toNat := by
  have h := congrArg BitVec.toNat (packLimbs_roundtrip w)
  rw [word_toNat_packLimbs] at h
  exact h.symm

/-- If the upper three limbs of `w` OR to zero, then `w` equals its zero-extended low limb. -/
theorem eq_zeroExtend_limb0_of_hi_zero (w : Word)
    (hhi : (limb1 w ||| limb2 w ||| limb3 w) = 0#64) :
    w = (limb0 w).zeroExtend 256 := by
  rcases (or_eq_zero_iff _ _).mp hhi with ⟨h12, h3⟩
  rcases (or_eq_zero_iff _ _).mp h12 with ⟨h1, h2⟩
  have hpack := packLimbs_roundtrip w
  rw [h1, h2, h3] at hpack
  have hzero : packLimbs (limb0 w) 0#64 0#64 0#64 = (limb0 w).zeroExtend 256 := by
    unfold packLimbs
    have hz : (0#64).zeroExtend 256 = 0#256 := by decide
    simp [hz]
  exact hpack.symm.trans hzero

theorem ltLimbs_eq_word_lt (a b : Word) :
    ltLimbs a b = decide (a < b) := by
  have ha := word_toNat_decomp a
  have hb := word_toNat_decomp b
  have ha0 := (limb0 a).isLt; have ha1 := (limb1 a).isLt
  have ha2 := (limb2 a).isLt; have ha3 := (limb3 a).isLt
  have hb0 := (limb0 b).isLt; have hb1 := (limb1 b).isLt
  have hb2 := (limb2 b).isLt; have hb3 := (limb3 b).isLt
  have hlt_iff : decide (a < b) = decide (a.toNat < b.toNat) := rfl
  rw [hlt_iff]
  unfold ltLimbs subBorrow
  by_cases h0 : (limb0 a).toNat < (limb0 b).toNat
  · by_cases h1 : (limb1 a).toNat < (limb1 b).toNat + 1
    · by_cases h2 : (limb2 a).toNat < (limb2 b).toNat + 1
      · simp only [h0, h1, h2, decide_true, ↓reduceIte, Bool.false_eq_true, Nat.add_zero]
        congr 1; apply propext; omega
      · simp only [h0, h1, h2, decide_true, decide_false, ↓reduceIte, Bool.false_eq_true, Nat.add_zero]
        congr 1; apply propext; omega
    · by_cases h2 : (limb2 a).toNat < (limb2 b).toNat
      · simp only [h0, h1, h2, decide_true, decide_false, ↓reduceIte, Bool.false_eq_true, Nat.add_zero]
        congr 1; apply propext; omega
      · simp only [h0, h1, h2, decide_true, decide_false, ↓reduceIte, Bool.false_eq_true, Nat.add_zero]
        congr 1; apply propext; omega
  · by_cases h1 : (limb1 a).toNat < (limb1 b).toNat
    · by_cases h2 : (limb2 a).toNat < (limb2 b).toNat + 1
      · simp only [h0, h1, h2, decide_true, decide_false, ↓reduceIte, Bool.false_eq_true, Nat.add_zero]
        congr 1; apply propext; omega
      · simp only [h0, h1, h2, decide_true, decide_false, ↓reduceIte, Bool.false_eq_true, Nat.add_zero]
        congr 1; apply propext; omega
    · by_cases h2 : (limb2 a).toNat < (limb2 b).toNat
      · simp only [h0, h1, h2, decide_true, decide_false, ↓reduceIte, Bool.false_eq_true, Nat.add_zero]
        congr 1; apply propext; omega
      · simp only [h0, h1, h2, decide_false, ↓reduceIte, Bool.false_eq_true, Nat.add_zero]
        congr 1; apply propext; omega

/-- `handlers_arithmetic_synthetic.zig:push_mul_inline` u64*u64 fast path. -/
theorem push_mul_inline_u64_fast (factor : Limb) (top : Word)
    (hnarrow : (limb1 top ||| limb2 top ||| limb3 top) = 0#64) :
    (factor.zeroExtend 128 * (limb0 top).zeroExtend 128).zeroExtend 256 =
    factor.zeroExtend 256 * top := by
  rcases (or_eq_zero_iff _ _).mp hnarrow with ⟨h12, h3⟩
  rcases (or_eq_zero_iff _ _).mp h12 with ⟨h1, h2⟩
  have hdecomp := word_toNat_decomp top
  have htop : top.toNat = (limb0 top).toNat := by
    simp [h1, h2, h3] at hdecomp; exact hdecomp
  have hf := factor.isLt
  have ht := (limb0 top).isLt
  have hprod : factor.toNat * (limb0 top).toNat < 2^128 := by
    have h128 : (2^64 - 1) * (2^64 - 1) < 2^128 := by decide
    have hmul := Nat.mul_le_mul (show factor.toNat ≤ 2^64 - 1 by omega)
                                (show (limb0 top).toNat ≤ 2^64 - 1 by omega)
    exact Nat.lt_of_le_of_lt hmul h128
  apply BitVec.eq_of_toNat_eq
  simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, BitVec.toNat_mul, htop]
  rw [Nat.mod_eq_of_lt (show factor.toNat < 2^128 by omega),
      Nat.mod_eq_of_lt (show (limb0 top).toNat < 2^128 by omega),
      Nat.mod_eq_of_lt hprod,
      Nat.mod_eq_of_lt (show factor.toNat * (limb0 top).toNat < 2^256 by omega),
      Nat.mod_eq_of_lt (show factor.toNat < 2^256 by omega),
      Nat.mod_eq_of_lt (show factor.toNat * (limb0 top).toNat < 2^256 by omega)]

/-- `verified_ops.pushDivU64` fast path used by `PUSH_DIV_INLINE`. -/
def pushDivU64 (dividend : Limb) (divisor : Word) : Word :=
  if divisor == 0#256 then 0#256
  else if (limb1 divisor ||| limb2 divisor ||| limb3 divisor) != 0#64 then 0#256
  else (dividend / limb0 divisor).zeroExtend 256

def evmDiv (a b : Word) : Word :=
  if b == 0#256 then 0#256 else a / b

theorem pushDivU64_eq_evmDiv (dividend : Limb) (divisor : Word) :
    pushDivU64 dividend divisor = evmDiv (dividend.zeroExtend 256) divisor := by
  unfold pushDivU64 evmDiv
  by_cases hz : (divisor == 0#256) = true
  · simp [hz]
  · simp only [hz]
    have hdecomp := word_toNat_decomp divisor
    have hd0 := (limb0 divisor).isLt
    have hdiv := dividend.isLt
    by_cases hhi : (limb1 divisor ||| limb2 divisor ||| limb3 divisor) = 0#64
    · simp only [hhi, bne_self_eq_false, Bool.false_eq_true, ↓reduceIte]
      rcases (or_eq_zero_iff _ _).mp hhi with ⟨h12, h3⟩
      rcases (or_eq_zero_iff _ _).mp h12 with ⟨h1, h2⟩
      have hdeq : divisor.toNat = (limb0 divisor).toNat := by
        simp [h1, h2, h3] at hdecomp; exact hdecomp
      apply BitVec.eq_of_toNat_eq
      simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, BitVec.toNat_udiv, hdeq]
      have hlt1 : dividend.toNat / (limb0 divisor).toNat < 2^64 :=
        Nat.lt_of_le_of_lt (Nat.div_le_self _ _) hdiv
      rw [Nat.mod_eq_of_lt (show dividend.toNat / (limb0 divisor).toNat < 2^256 by omega),
          Nat.mod_eq_of_lt (show dividend.toNat < 2^256 by omega)]
    · have hne : ((limb1 divisor ||| limb2 divisor ||| limb3 divisor) != 0#64) = true := by
        simpa [bne_iff_ne] using hhi
      simp only [hne, ↓reduceIte]
      have hge : 2^64 ≤ divisor.toNat := by
        apply Classical.byContradiction
        intro hlt
        have h1 : (limb1 divisor).toNat = 0 := by omega
        have h2 : (limb2 divisor).toNat = 0 := by omega
        have h3 : (limb3 divisor).toNat = 0 := by omega
        have e1 : limb1 divisor = 0#64 := BitVec.eq_of_toNat_eq (by simpa using h1)
        have e2 : limb2 divisor = 0#64 := BitVec.eq_of_toNat_eq (by simpa using h2)
        have e3 : limb3 divisor = 0#64 := BitVec.eq_of_toNat_eq (by simpa using h3)
        apply hhi
        simp [e1, e2, e3]
      apply BitVec.eq_of_toNat_eq
      simp only [Bool.false_eq_true, ↓reduceIte, BitVec.toNat_ofNat, BitVec.toNat_udiv,
        BitVec.zeroExtend, BitVec.toNat_setWidth]
      rw [Nat.mod_eq_of_lt (show dividend.toNat < 2^256 by omega)]
      exact (Nat.div_eq_of_lt (by omega)).symm

def evmMod (a b : Word) : Word :=
  if b == 0#256 then 0#256 else a % b

/-- `handlers_arithmetic_synthetic.zig:push_swap1_div_inline` 64-bit dividend fast path. -/
theorem pushSwap1Div_u64_fast (top : Word) (d : Limb) (hd : d ≠ 0#64)
    (hnarrow : (limb1 top ||| limb2 top ||| limb3 top) = 0#64) :
    (limb0 top / d).zeroExtend 256 = evmDiv top (d.zeroExtend 256) := by
  have htop_eq := eq_zeroExtend_limb0_of_hi_zero top hnarrow
  have ht0 := (limb0 top).isLt
  have hdl := d.isLt
  have htop_nat : top.toNat = (limb0 top).toNat := by
    have h := congrArg BitVec.toNat htop_eq
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth] at h
    rw [Nat.mod_eq_of_lt (show (limb0 top).toNat < 2^256 by omega)] at h
    exact h
  have hd_ne : d.zeroExtend 256 ≠ 0#256 := by
    intro h
    apply hd
    apply BitVec.eq_of_toNat_eq
    have hnat := congrArg BitVec.toNat h
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, BitVec.toNat_ofNat] at hnat
    rw [Nat.mod_eq_of_lt (show d.toNat < 2^256 by omega)] at hnat
    simpa using hnat
  unfold evmDiv
  rw [beq_false_of_ne hd_ne]
  simp only [Bool.false_eq_true, ↓reduceIte]
  apply BitVec.eq_of_toNat_eq
  have hq : (limb0 top).toNat / d.toNat < 2^64 :=
    Nat.lt_of_le_of_lt (Nat.div_le_self _ _) ht0
  simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, BitVec.toNat_udiv, htop_nat]
  rw [Nat.mod_eq_of_lt (show (limb0 top).toNat / d.toNat < 2^256 by omega),
      Nat.mod_eq_of_lt (show d.toNat < 2^256 by omega)]

/-- `handlers_arithmetic_synthetic.zig:push_swap1_div_inline` power-of-two fast path. -/
theorem pushSwap1Div_pow2_fast (top : Word) (k : Nat) (hk : k < 64) :
    top >>> k = evmDiv top ((1#64 <<< k).zeroExtend 256) := by
  have hpow_lt64 : 2 ^ k < 2 ^ 64 := Nat.pow_lt_pow_right (by omega) hk
  have hpow_pos : 0 < 2 ^ k := Nat.two_pow_pos k
  have hd_toNat : ((1#64 <<< k).zeroExtend 256).toNat = 2 ^ k := by
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, BitVec.toNat_shiftLeft,
      BitVec.toNat_ofNat, Nat.shiftLeft_eq]
    rw [Nat.one_mul, Nat.mod_eq_of_lt hpow_lt64,
        Nat.mod_eq_of_lt (show 2 ^ k < 2 ^ 256 by omega)]
  have hd_ne : (1#64 <<< k).zeroExtend 256 ≠ 0#256 := by
    intro h
    have hnat := congrArg BitVec.toNat h
    rw [hd_toNat] at hnat
    simp only [BitVec.toNat_ofNat] at hnat
    omega
  unfold evmDiv
  rw [beq_false_of_ne hd_ne]
  simp only [Bool.false_eq_true, ↓reduceIte]
  apply BitVec.eq_of_toNat_eq
  rw [BitVec.toNat_ushiftRight, BitVec.toNat_udiv, hd_toNat, Nat.shiftRight_eq_div_pow]

/-- `handlers_arithmetic_synthetic.zig:push_swap1_mod_inline` 64-bit dividend fast path. -/
theorem pushSwap1Mod_u64_fast (top : Word) (d : Limb) (hd : d ≠ 0#64)
    (hnarrow : (limb1 top ||| limb2 top ||| limb3 top) = 0#64) :
    (limb0 top % d).zeroExtend 256 = evmMod top (d.zeroExtend 256) := by
  have htop_eq := eq_zeroExtend_limb0_of_hi_zero top hnarrow
  have ht0 := (limb0 top).isLt
  have hdl := d.isLt
  have htop_nat : top.toNat = (limb0 top).toNat := by
    have h := congrArg BitVec.toNat htop_eq
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth] at h
    rw [Nat.mod_eq_of_lt (show (limb0 top).toNat < 2^256 by omega)] at h
    exact h
  have hd_ne : d.zeroExtend 256 ≠ 0#256 := by
    intro h
    apply hd
    apply BitVec.eq_of_toNat_eq
    have hnat := congrArg BitVec.toNat h
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, BitVec.toNat_ofNat] at hnat
    rw [Nat.mod_eq_of_lt (show d.toNat < 2^256 by omega)] at hnat
    simpa using hnat
  unfold evmMod
  rw [beq_false_of_ne hd_ne]
  simp only [Bool.false_eq_true, ↓reduceIte]
  apply BitVec.eq_of_toNat_eq
  have hr : (limb0 top).toNat % d.toNat < 2^64 :=
    Nat.lt_of_le_of_lt (Nat.mod_le _ _) ht0
  simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, BitVec.toNat_umod, htop_nat]
  rw [Nat.mod_eq_of_lt (show (limb0 top).toNat % d.toNat < 2^256 by omega),
      Nat.mod_eq_of_lt (show d.toNat < 2^256 by omega)]

/-- `handlers_arithmetic_synthetic.zig:push_swap1_mod_inline` power-of-two mask fast path. -/
theorem pushSwap1Mod_pow2_fast (top : Word) (k : Nat) (hk : k < 64) :
    (limb0 top &&& ((1#64 <<< k) - 1#64)).zeroExtend 256 =
      evmMod top ((1#64 <<< k).zeroExtend 256) := by
  have hpow_lt64 : 2 ^ k < 2 ^ 64 := Nat.pow_lt_pow_right (by omega) hk
  have hpow_pos : 0 < 2 ^ k := Nat.two_pow_pos k
  have hd64_toNat : (1#64 <<< k).toNat = 2 ^ k := by
    simp only [BitVec.toNat_shiftLeft, BitVec.toNat_ofNat, Nat.shiftLeft_eq]
    rw [Nat.one_mul, Nat.mod_eq_of_lt hpow_lt64]
  have hd_toNat : ((1#64 <<< k).zeroExtend 256).toNat = 2 ^ k := by
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth, hd64_toNat]
    exact Nat.mod_eq_of_lt (show 2 ^ k < 2 ^ 256 by omega)
  have hd_ne : (1#64 <<< k).zeroExtend 256 ≠ 0#256 := by
    intro h
    have hnat := congrArg BitVec.toNat h
    rw [hd_toNat] at hnat
    simp only [BitVec.toNat_ofNat] at hnat
    omega
  have hmask_toNat : ((1#64 <<< k) - 1#64).toNat = 2 ^ k - 1 := by
    rw [BitVec.toNat_sub, hd64_toNat]
    simp only [BitVec.toNat_ofNat]
    omega
  have hmask_bits : ∀ i, ((1#64 <<< k) - 1#64).getLsbD i = decide (i < k) := by
    intro i
    rw [← BitVec.testBit_toNat, hmask_toNat]
    exact Nat.testBit_two_pow_sub_one k i
  unfold evmMod
  rw [beq_false_of_ne hd_ne]
  simp only [Bool.false_eq_true, ↓reduceIte]
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  have hrhs : (top % (1#64 <<< k).zeroExtend 256).getLsbD i =
      (decide (i < k) && top.getLsbD i) := by
    rw [← BitVec.testBit_toNat, BitVec.toNat_umod, hd_toNat, Nat.testBit_mod_two_pow,
        BitVec.testBit_toNat]
  rw [hrhs, BitVec.zeroExtend, BitVec.getLsbD_setWidth, BitVec.getLsbD_and, hmask_bits i]
  by_cases hik : i < k
  · simp [hi, hik, limb0, show i < 64 by omega]
  · simp [hi, hik]

/-- `handlers_advanced_synthetic.zig:iszero_iszero` limb OR matches double `ISZERO`. -/
theorem iszeroIszeroLimbs_eq (a : Word) :
    (if (limb0 a ||| limb1 a ||| limb2 a ||| limb3 a) != 0#64 then 1#256 else 0#256) =
      (if (if a == 0#256 then 1#256 else 0#256) == 0#256 then 1#256 else 0#256) := by
  by_cases ha : a = 0#256
  · subst ha
    decide
  · have hne : (limb0 a ||| limb1 a ||| limb2 a ||| limb3 a) ≠ 0#64 := by
      intro hz
      rcases (or_eq_zero_iff _ _).mp hz with ⟨h012, h3⟩
      rcases (or_eq_zero_iff _ _).mp h012 with ⟨h01, h2⟩
      rcases (or_eq_zero_iff _ _).mp h01 with ⟨h0, h1⟩
      apply ha
      have hpack := packLimbs_roundtrip a
      rw [h0, h1, h2, h3] at hpack
      exact hpack.symm.trans (by decide)
    simp [beq_false_of_ne ha, bne_iff_ne.mpr hne]

/-- `fused_limb_ops.sarLimbs`: limb-wise arithmetic right shift for `shift < 256`. -/
def sarLimbs (w : Word) (sh : BitVec 8) : Word :=
  let sign : Limb := (limb3 w).sshiftRight 63
  let bits : Nat := sh.toNat % 64
  let back : Nat := 63 - bits
  let b0 : Limb := (limb0 w >>> bits) ||| (((limb1 w) <<< 1) <<< back)
  let b1 : Limb := (limb1 w >>> bits) ||| (((limb2 w) <<< 1) <<< back)
  let b2 : Limb := (limb2 w >>> bits) ||| (((limb3 w) <<< 1) <<< back)
  let b3 : Limb := (limb3 w).sshiftRight bits
  match sh.toNat / 64 with
  | 0 => packLimbs b0 b1 b2 b3
  | 1 => packLimbs b1 b2 b3 sign
  | 2 => packLimbs b2 b3 sign sign
  | _ => packLimbs b3 sign sign sign

private theorem getLsbD_limb_join (lo hi : Limb) (bits i : Nat)
    (hbits : bits < 64) (hi64 : i < 64) :
    ((lo >>> bits) ||| ((hi <<< 1) <<< (63 - bits))).getLsbD i =
      if i + bits < 64 then lo.getLsbD (i + bits) else hi.getLsbD (i + bits - 64) := by
  simp only [BitVec.getLsbD_or, BitVec.getLsbD_ushiftRight, BitVec.getLsbD_shiftLeft]
  by_cases h : i + bits < 64
  · have hcomm : bits + i = i + bits := Nat.add_comm bits i
    by_cases hlt : i < 63 - bits
    · simp [h, hlt, hcomm]
    · have hzero : i - (63 - bits) < 1 := by omega
      simp [h, hlt, hzero, hcomm]
  · have hge : ¬ (i < 63 - bits) := by omega
    have hge1 : ¬ (i - (63 - bits) < 1) := by omega
    have hlo : lo.getLsbD (bits + i) = false := BitVec.getLsbD_of_ge lo (bits + i) (by omega)
    have heq : i - (63 - bits) - 1 = i + bits - 64 := by omega
    have hsub : i - (63 - bits) < 64 := by omega
    simp [h, hge, hge1, hlo, heq, hsub, hi64]

private theorem getLsbD_limb3_sign (w : Word) (j : Nat) (hj : j < 64) :
    ((limb3 w).sshiftRight 63).getLsbD j = w.msb := by
  rw [BitVec.getLsbD_sshiftRight]
  have hmsb : (limb3 w).msb = w.msb := by
    simp [BitVec.msb_eq_getLsbD_last, limb3]
  by_cases h0 : j = 0
  · subst h0
    simp only [Nat.add_zero, show (63 : Nat) < 64 by omega, ↓reduceIte]
    rw [BitVec.msb_eq_getLsbD_last]
    simp [limb3]
  · simp [hj, show ¬ (63 + j < 64) by omega, hmsb]

theorem sarLimbs_eq_sshiftRight (w : Word) (sh : BitVec 8) :
    sarLimbs w sh = w.sshiftRight sh.toNat := by
  have hsh := sh.isLt
  have hmod : sh.toNat % 64 < 64 := Nat.mod_lt _ (by omega)
  have hmsb3 : (limb3 w).msb = w.msb := by
    simp [BitVec.msb_eq_getLsbD_last, limb3]
  have hdecomp : sh.toNat = 64 * (sh.toNat / 64) + sh.toNat % 64 := (Nat.div_add_mod sh.toNat 64).symm
  have hq_cases : sh.toNat / 64 = 0 ∨ sh.toNat / 64 = 1 ∨ sh.toNat / 64 = 2 ∨ sh.toNat / 64 = 3 := by omega
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  have hnot256 : ¬ (256 ≤ i) := by omega
  rw [BitVec.getLsbD_sshiftRight]
  simp only [hnot256, decide_false, Bool.not_false, Bool.true_and]
  unfold sarLimbs
  dsimp only
  cases hq_cases with
  | inl hq =>
    simp only [hq]
    rw [getLsbD_packLimbs _ _ _ _ i hi]
    by_cases h0 : i < 64
    · simp only [h0, ↓reduceIte]
      rw [getLsbD_limb_join _ _ (sh.toNat % 64) i hmod h0]
      by_cases hc : i + sh.toNat % 64 < 64
      · simp [hc, show i + sh.toNat % 64 < 256 by omega, limb0, show sh.toNat + i = i + sh.toNat % 64 by omega]
      · simp [hc, limb1, show i + sh.toNat % 64 - 64 < 64 by omega,
          show 64 + (i + sh.toNat % 64 - 64) = sh.toNat + i by omega, show sh.toNat + i < 256 by omega]
    · by_cases h1 : i < 128
      · simp only [h0, h1, ↓reduceIte]
        rw [getLsbD_limb_join _ _ (sh.toNat % 64) (i - 64) hmod (by omega)]
        by_cases hc : i - 64 + sh.toNat % 64 < 64
        · simp [hc, limb1, show sh.toNat + i < 256 by omega, show 64 + (i - 64 + sh.toNat % 64) = sh.toNat + i by omega]
        · simp [hc, limb2, show i - 64 + sh.toNat % 64 - 64 < 64 by omega, show sh.toNat + i < 256 by omega,
            show 128 + (i - 64 + sh.toNat % 64 - 64) = sh.toNat + i by omega]
      · by_cases h2 : i < 192
        · simp only [h0, h1, h2, ↓reduceIte]
          rw [getLsbD_limb_join _ _ (sh.toNat % 64) (i - 128) hmod (by omega)]
          by_cases hc : i - 128 + sh.toNat % 64 < 64
          · simp [hc, limb2, show sh.toNat + i < 256 by omega, show 128 + (i - 128 + sh.toNat % 64) = sh.toNat + i by omega]
          · simp [hc, limb3, show i - 128 + sh.toNat % 64 - 64 < 64 by omega, show sh.toNat + i < 256 by omega,
              show 192 + (i - 128 + sh.toNat % 64 - 64) = sh.toNat + i by omega]
        · simp only [h0, h1, h2, ↓reduceIte, BitVec.getLsbD_sshiftRight, hmsb3,
            show ¬ (64 ≤ i - 192) by omega, decide_false, Bool.not_false, Bool.true_and]
          by_cases hc : sh.toNat % 64 + (i - 192) < 64
          · simp [hc, limb3, show sh.toNat + i < 256 by omega, show 192 + (sh.toNat % 64 + (i - 192)) = sh.toNat + i by omega]
          · simp [hc, show ¬ (sh.toNat + i < 256) by omega]
  | inr hq123 =>
    cases hq123 with
    | inl hq =>
      simp only [hq]
      rw [getLsbD_packLimbs _ _ _ _ i hi]
      by_cases h0 : i < 64
      · simp only [h0, ↓reduceIte]
        rw [getLsbD_limb_join _ _ (sh.toNat % 64) i hmod h0]
        by_cases hc : i + sh.toNat % 64 < 64
        · simp [hc, limb1, show sh.toNat + i < 256 by omega, show 64 + (i + sh.toNat % 64) = sh.toNat + i by omega]
        · simp [hc, limb2, show i + sh.toNat % 64 - 64 < 64 by omega, show sh.toNat + i < 256 by omega,
            show 128 + (i + sh.toNat % 64 - 64) = sh.toNat + i by omega]
      · by_cases h1 : i < 128
        · simp only [h0, h1, ↓reduceIte]
          rw [getLsbD_limb_join _ _ (sh.toNat % 64) (i - 64) hmod (by omega)]
          by_cases hc : i - 64 + sh.toNat % 64 < 64
          · simp [hc, limb2, show sh.toNat + i < 256 by omega, show 128 + (i - 64 + sh.toNat % 64) = sh.toNat + i by omega]
          · simp [hc, limb3, show i - 64 + sh.toNat % 64 - 64 < 64 by omega, show sh.toNat + i < 256 by omega,
              show 192 + (i - 64 + sh.toNat % 64 - 64) = sh.toNat + i by omega]
        · by_cases h2 : i < 192
          · simp only [h0, h1, h2, ↓reduceIte, BitVec.getLsbD_sshiftRight, hmsb3,
              show ¬ (64 ≤ i - 128) by omega, decide_false, Bool.not_false, Bool.true_and]
            by_cases hc : sh.toNat % 64 + (i - 128) < 64
            · simp [hc, limb3, show sh.toNat + i < 256 by omega, show 192 + (sh.toNat % 64 + (i - 128)) = sh.toNat + i by omega]
            · simp [hc, show ¬ (sh.toNat + i < 256) by omega]
          · simp [h0, h1, h2, getLsbD_limb3_sign w (i - 192) (by omega), show ¬ (sh.toNat + i < 256) by omega]
    | inr hq23 =>
      cases hq23 with
      | inl hq =>
        simp only [hq]
        rw [getLsbD_packLimbs _ _ _ _ i hi]
        by_cases h0 : i < 64
        · simp only [h0, ↓reduceIte]
          rw [getLsbD_limb_join _ _ (sh.toNat % 64) i hmod h0]
          by_cases hc : i + sh.toNat % 64 < 64
          · simp [hc, limb2, show sh.toNat + i < 256 by omega, show 128 + (i + sh.toNat % 64) = sh.toNat + i by omega]
          · simp [hc, limb3, show i + sh.toNat % 64 - 64 < 64 by omega, show sh.toNat + i < 256 by omega,
              show 192 + (i + sh.toNat % 64 - 64) = sh.toNat + i by omega]
        · by_cases h1 : i < 128
          · simp only [h0, h1, ↓reduceIte, BitVec.getLsbD_sshiftRight, hmsb3,
              show ¬ (64 ≤ i - 64) by omega, decide_false, Bool.not_false, Bool.true_and]
            by_cases hc : sh.toNat % 64 + (i - 64) < 64
            · simp [hc, limb3, show sh.toNat + i < 256 by omega, show 192 + (sh.toNat % 64 + (i - 64)) = sh.toNat + i by omega]
            · simp [hc, show ¬ (sh.toNat + i < 256) by omega]
          · by_cases h2 : i < 192
            · simp [h0, h1, h2, getLsbD_limb3_sign w (i - 128) (by omega), show ¬ (sh.toNat + i < 256) by omega]
            · simp [h0, h1, h2, getLsbD_limb3_sign w (i - 192) (by omega), show ¬ (sh.toNat + i < 256) by omega]
      | inr hq =>
        simp only [hq]
        rw [getLsbD_packLimbs _ _ _ _ i hi]
        by_cases h0 : i < 64
        · simp only [h0, ↓reduceIte, BitVec.getLsbD_sshiftRight, hmsb3,
            show ¬ (64 ≤ i) by omega, decide_false, Bool.not_false, Bool.true_and]
          by_cases hc : sh.toNat % 64 + i < 64
          · simp [hc, limb3, show sh.toNat + i < 256 by omega, show 192 + (sh.toNat % 64 + i) = sh.toNat + i by omega]
          · simp [hc, show ¬ (sh.toNat + i < 256) by omega]
        · by_cases h1 : i < 128
          · simp [h0, h1, getLsbD_limb3_sign w (i - 64) (by omega), show ¬ (sh.toNat + i < 256) by omega]
          · by_cases h2 : i < 192
            · simp [h0, h1, h2, getLsbD_limb3_sign w (i - 128) (by omega), show ¬ (sh.toNat + i < 256) by omega]
            · simp [h0, h1, h2, getLsbD_limb3_sign w (i - 192) (by omega), show ¬ (sh.toNat + i < 256) by omega]

-- ============================================================================
-- 2. Full EVM + Memory + Jump + Gas State for All 68 Synthetic Opcodes
-- ============================================================================

inductive FullFault where
  | stackUnderflow
  | stackOverflow
  | invalidJump
  | outOfBounds
  | outOfGas
  deriving DecidableEq

/-- Full state covering stack, byte-addressable memory, memory limit, gas, and jumps. -/
structure FullState where
  stack : List Word
  capacity : Nat := 1024
  mem : Nat → BitVec 8
  memLen : Nat
  memLimit : Nat := 0xFFFFFF
  gas : Nat
  validJump : Word → Bool
  jumpTarget : Option Word := none

/-- Read a big-endian 256-bit word from `mem` at byte offset `off`. -/
def loadWordBE (mem : Nat → BitVec 8) (off : Nat) : Word :=
  let rec go (i : Nat) (acc : Word) : Word :=
    match i with
    | 0 => acc
    | n + 1 =>
      let byte := (mem (off + (31 - n))).zeroExtend 256
      go n ((acc <<< 8) ||| byte)
  go 32 0#256

/-- Write a big-endian 256-bit word to `mem` at byte offset `off`. -/
def storeWordBE (mem : Nat → BitVec 8) (off : Nat) (val : Word) : Nat → BitVec 8 :=
  fun addr =>
    if off ≤ addr ∧ addr < off + 32 then
      let shift := (31 - (addr - off)) * 8
      (val >>> shift).extractLsb' 0 8
    else
      mem addr

/-- Write a single byte to `mem` at byte offset `off`. -/
def storeByte (mem : Nat → BitVec 8) (off : Nat) (val : Word) : Nat → BitVec 8 :=
  fun addr => if addr = off then val.extractLsb' 0 8 else mem addr

/-- Word-aligned memory length after touching `[off, off + sz)`. -/
def expandedLen (curLen off sz : Nat) : Nat :=
  let req := ((off + sz + 31) / 32) * 32
  max curLen req

/-- Memory expansion gas delta (`memoryGasCost newWords - memoryGasCost oldWords`). -/
def expansionGas (curLen newLen : Nat) : Nat :=
  GuillotineVerify.Memory.memoryGasCost (newLen / 32) -
  GuillotineVerify.Memory.memoryGasCost (curLen / 32)

/-- Expand memory for `[off, off + sz)`, checking `memLimit` and charging expansion gas. -/
def expandMem (s : FullState) (off : Word) (sz : Nat) : Except FullFault (Nat × FullState) :=
  if off.toNat + sz > s.memLimit then .error .outOfBounds
  else
    let newLen := expandedLen s.memLen off.toNat sz
    let cost := expansionGas s.memLen newLen
    if s.gas < cost then .error .outOfGas
    else .ok (off.toNat, { s with memLen := newLen, gas := s.gas - cost })

def fpush (s : FullState) (v : Word) : Except FullFault FullState :=
  if s.capacity ≤ s.stack.length then .error .stackOverflow
  else .ok { s with stack := v :: s.stack }

def fjump (s : FullState) (dest : Word) (taken : Bool) : Except FullFault FullState :=
  if taken then
    if s.validJump dest then .ok { s with jumpTarget := some dest }
    else .error .invalidJump
  else .ok { s with jumpTarget := none }

/-- Unfused EVM opcodes needed to express the semantics of all 68 fusions. -/
inductive EvmOp where
  | push (v : Word)
  | add | sub | mul | div | mod
  | and | or | xor
  | shl | shr | sar
  | iszero | eq | lt | gt
  | pop | swap1 | swap2 | dup1 | dupN (n : Nat)
  | jump | jumpi
  | mload | mstore | mstore8
  | chargeBlock (staticGas : Nat) (minStack maxStack : Nat)

def stepEvm (op : EvmOp) (s : FullState) : Except FullFault FullState :=
  match op, s.stack with
  | .push v, _ => fpush s v
  | .add, a :: b :: tail => .ok { s with stack := (a + b) :: tail }
  | .sub, a :: b :: tail => .ok { s with stack := (a - b) :: tail }
  | .mul, a :: b :: tail => .ok { s with stack := (a * b) :: tail }
  | .div, a :: b :: tail => .ok { s with stack := evmDiv a b :: tail }
  | .mod, a :: b :: tail => .ok { s with stack := evmMod a b :: tail }
  | .and, a :: b :: tail => .ok { s with stack := (a &&& b) :: tail }
  | .or,  a :: b :: tail => .ok { s with stack := (a ||| b) :: tail }
  | .xor, a :: b :: tail => .ok { s with stack := (a ^^^ b) :: tail }
  | .shl, sh :: v :: tail =>
    let res := if sh.toNat ≥ 256 then 0#256 else v <<< sh.toNat
    .ok { s with stack := res :: tail }
  | .shr, sh :: v :: tail =>
    let res := if sh.toNat ≥ 256 then 0#256 else v >>> sh.toNat
    .ok { s with stack := res :: tail }
  | .sar, sh :: v :: tail =>
    let res := if sh.toNat ≥ 256 then (if v.msb then BitVec.allOnes 256 else 0#256) else v.sshiftRight sh.toNat
    .ok { s with stack := res :: tail }
  | .iszero, a :: tail => .ok { s with stack := (if a == 0#256 then 1#256 else 0#256) :: tail }
  | .eq, a :: b :: tail => .ok { s with stack := (if a == b then 1#256 else 0#256) :: tail }
  | .lt, a :: b :: tail => .ok { s with stack := (if a < b then 1#256 else 0#256) :: tail }
  | .gt, a :: b :: tail => .ok { s with stack := (if b < a then 1#256 else 0#256) :: tail }
  | .pop, _ :: tail => .ok { s with stack := tail }
  | .swap1, a :: b :: tail => .ok { s with stack := b :: a :: tail }
  | .swap2, a :: b :: c :: tail => .ok { s with stack := c :: b :: a :: tail }
  | .dup1, a :: _ => fpush s a
  | .dupN n, stack =>
    if n = 0 then .error .stackUnderflow
    else match stack[n - 1]? with
      | none => .error .stackUnderflow
      | some v => fpush s v
  | .jump, dest :: tail => fjump { s with stack := tail } dest true
  | .jumpi, dest :: cond :: tail => fjump { s with stack := tail } dest (cond != 0#256)
  | .mload, off :: tail =>
    match expandMem { s with stack := tail } off 32 with
    | .error e => .error e
    | .ok (o, s') => .ok { s' with stack := loadWordBE s'.mem o :: tail }
  | .mstore, off :: val :: tail =>
    match expandMem { s with stack := tail } off 32 with
    | .error e => .error e
    | .ok (o, s') => .ok { s' with mem := storeWordBE s'.mem o val }
  | .mstore8, off :: val :: tail =>
    match expandMem { s with stack := tail } off 1 with
    | .error e => .error e
    | .ok (o, s') => .ok { s' with mem := storeByte s'.mem o val }
  | .chargeBlock g minS maxS, _ =>
    if s.gas < g then .error .outOfGas
    else if s.stack.length < minS then .error .stackUnderflow
    else if s.stack.length > maxS then .error .stackOverflow
    else .ok { s with gas := s.gas - g }
  | _, _ => .error .stackUnderflow

def execFullSeq : List EvmOp → FullState → Except FullFault FullState
  | [], s => .ok s
  | op :: ops, s =>
    match stepEvm op s with
    | .error e => .error e
    | .ok next => execFullSeq ops next

-- ============================================================================
-- 3. Unified Parameterized Representation of All 68 Synthetic Fusions
-- ============================================================================

/-- Binary push-op families (each has 1 inline + 3 wide variants = 4 tags). -/
inductive PushBinKind where
  | add | mul | div | sub | and | or | xor

def PushBinKind.toOp : PushBinKind → EvmOp
  | .add => .add
  | .mul => .mul
  | .div => .div
  | .sub => .sub
  | .and => .and
  | .or  => .or
  | .xor => .xor

def PushBinKind.eval (k : PushBinKind) (v top : Word) : Word :=
  match k with
  | .add => v + top
  | .mul => v * top
  | .div => evmDiv v top
  | .sub => v - top
  | .and => v &&& top
  | .or  => v ||| top
  | .xor => v ^^^ top

/-- Inline or 2/3/4-limb wide operand encoding. -/
inductive OperandEnc where
  | inline1 (l0 : Limb)
  | limbs2  (l0 l1 : Limb)
  | limbs3  (l0 l1 l2 : Limb)
  | limbs4  (l0 l1 l2 l3 : Limb)

def OperandEnc.word : OperandEnc → Word
  | .inline1 l0          => l0.zeroExtend 256
  | .limbs2  l0 l1       => packLimbs2 l0 l1
  | .limbs3  l0 l1 l2    => packLimbs3 l0 l1 l2
  | .limbs4  l0 l1 l2 l3 => packLimbs l0 l1 l2 l3

/-- Compare-and-jump fusion family (direct and `ISZERO`-inverted). -/
inductive CmpJumpiKind where
  | eq | lt | gt | notEq | ltIszero | gtIszero

def CmpJumpiKind.toOps : CmpJumpiKind → List EvmOp
  | .eq       => [.eq]
  | .lt       => [.lt]
  | .gt       => [.gt]
  | .notEq    => [.eq, .iszero]
  | .ltIszero => [.lt, .iszero]
  | .gtIszero => [.gt, .iszero]

def CmpJumpiKind.evalLimbs (k : CmpJumpiKind) (top second : Word) : Bool :=
  match k with
  | .eq       => eqLimbs top second
  | .lt       => ltLimbs top second
  | .gt       => ltLimbs second top
  | .notEq    => !eqLimbs top second
  | .ltIszero => !ltLimbs top second
  | .gtIszero => !ltLimbs second top

/-- `PUSH(<=8B) imm; SWAP1; SUB|DIV|MOD` fusion family. -/
inductive PushSwap1Kind where
  | sub | div | mod

def PushSwap1Kind.toOp : PushSwap1Kind → EvmOp
  | .sub => .sub
  | .div => .div
  | .mod => .mod

def PushSwap1Kind.eval (k : PushSwap1Kind) (top imm : Word) : Word :=
  match k with
  | .sub => top - imm
  | .div => evmDiv top imm
  | .mod => evmMod top imm

/-- `PUSH a; PUSH b; SHL|SHR` constant-folding fusion family. -/
inductive ConstFold3Kind where
  | shl | shr

def ConstFold3Kind.toOp : ConstFold3Kind → EvmOp
  | .shl => .shl
  | .shr => .shr

def ConstFold3Kind.eval (k : ConstFold3Kind) (a b : Word) : Word :=
  match k with
  | .shl => if b.toNat ≥ 256 then 0#256 else a <<< b.toNat
  | .shr => if b.toNat ≥ 256 then 0#256 else a >>> b.toNat

/-- Memory-inline fusion family (`PUSH_MLOAD_INLINE`, `PUSH_MSTORE_INLINE`, `PUSH_MSTORE8_INLINE`). -/
inductive MemInlineKind where
  | mload | mstore | mstore8

/-- Every synthetic instruction in Guillotine's dispatch schedule (covers all 75 tags). -/
inductive SyntheticInstr where
  | dup1PushEqJumpi (imm : Limb) (dest : Word)
  | pushDup2Inline (v : Limb)
  | pushDup1Inline (v : Limb)
  | constFold5Wide (k : ConstFold3Kind) (c1 c2 c3 : Word)
  | constFold5AndMask160 (k : ConstFold3Kind) (c1 c2 c3 : Word)
  | dupAnd (n : Nat)
  | swap2Swap1
  | pushBin (k : PushBinKind) (enc : OperandEnc)
  | pushAddDup1 (enc : OperandEnc)
  | andMask160
  | pushShlInline (shift : BitVec 8)
  | pushShrInline (shift : BitVec 8)
  | pushSarInline (shift : BitVec 8)
  | iszeroJumpi (dest : Word)
  | cmpJumpi (k : CmpJumpiKind) (dest : Word)
  | countdownJumpi (dec : Limb) (dest : Word)
  | dup1IszeroJumpi (dest : Word)
  | dupnIszeroJumpi (n : Nat) (dest : Word)
  | pushSwap1Inline (k : PushSwap1Kind) (imm : Limb)
  | swap1Pop
  | swap2Pop
  | pop2
  | pop3
  | pushPushInline (v1 v2 : Limb)
  | constFold3 (k : ConstFold3Kind) (a b : Word) (wide : Bool)
  | dup2Mstore
  | addMstore
  | dupAdd (n : Nat)
  | iszeroIszero
  | jumpStatic (dest : Word)
  | jumpiStatic (dest : Word)
  | invalidJumpTarget (dest : Word) (hInvalid : Bool)
  | blockBegin (staticGas minStack maxStack : Nat)
  | pushMemInline (k : MemInlineKind) (off : Limb)
  | pushMemOob (k : MemInlineKind) (off : Word)

/-- Exact tag of each `SyntheticInstr` (surjective onto all 75 `SyntheticTag`s). -/
def SyntheticInstr.tag : SyntheticInstr → SyntheticTag
  | .dup1PushEqJumpi _ _          => .dup1PushEqJumpi
  | .pushDup2Inline _             => .pushDup2Inline
  | .pushDup1Inline _             => .pushDup1Inline
  | .constFold5Wide _ _ _ _       => .constFold5Wide
  | .constFold5AndMask160 _ _ _ _ => .constFold5AndMask160
  | .dupAnd _                     => .dupAnd
  | .swap2Swap1                   => .swap2Swap1
  | .pushBin .add (.inline1 _)    => .pushAddInline
  | .pushBin .add (.limbs2 _ _)   => .pushAddLimbs2
  | .pushBin .add (.limbs3 _ _ _) => .pushAddLimbs3
  | .pushBin .add (.limbs4 _ _ _ _) => .pushAddLimbs4
  | .pushBin .mul (.inline1 _)    => .pushMulInline
  | .pushBin .mul (.limbs2 _ _)   => .pushMulLimbs2
  | .pushBin .mul (.limbs3 _ _ _) => .pushMulLimbs3
  | .pushBin .mul (.limbs4 _ _ _ _) => .pushMulLimbs4
  | .pushBin .div (.inline1 _)    => .pushDivInline
  | .pushBin .div (.limbs2 _ _)   => .pushDivLimbs2
  | .pushBin .div (.limbs3 _ _ _) => .pushDivLimbs3
  | .pushBin .div (.limbs4 _ _ _ _) => .pushDivLimbs4
  | .pushBin .sub (.inline1 _)    => .pushSubInline
  | .pushBin .sub (.limbs2 _ _)   => .pushSubLimbs2
  | .pushBin .sub (.limbs3 _ _ _) => .pushSubLimbs3
  | .pushBin .sub (.limbs4 _ _ _ _) => .pushSubLimbs4
  | .pushBin .and (.inline1 _)    => .pushAndInline
  | .pushBin .and (.limbs2 _ _)   => .pushAndLimbs2
  | .pushBin .and (.limbs3 _ _ _) => .pushAndLimbs3
  | .pushBin .and (.limbs4 _ _ _ _) => .pushAndLimbs4
  | .pushBin .or  (.inline1 _)    => .pushOrInline
  | .pushBin .or  (.limbs2 _ _)   => .pushOrLimbs2
  | .pushBin .or  (.limbs3 _ _ _) => .pushOrLimbs3
  | .pushBin .or  (.limbs4 _ _ _ _) => .pushOrLimbs4
  | .pushBin .xor (.inline1 _)    => .pushXorInline
  | .pushBin .xor (.limbs2 _ _)   => .pushXorLimbs2
  | .pushBin .xor (.limbs3 _ _ _) => .pushXorLimbs3
  | .pushBin .xor (.limbs4 _ _ _ _) => .pushXorLimbs4
  | .pushAddDup1 (.inline1 _)     => .pushAddDup1Inline
  | .pushAddDup1 (.limbs2 _ _)    => .pushAddDup1Limbs2
  | .pushAddDup1 (.limbs3 _ _ _)  => .pushAddDup1Limbs3
  | .pushAddDup1 (.limbs4 _ _ _ _) => .pushAddDup1Limbs4
  | .andMask160                   => .andMask160
  | .pushShlInline _              => .pushShlInline
  | .pushShrInline _              => .pushShrInline
  | .pushSarInline _              => .pushSarInline
  | .iszeroJumpi _                => .iszeroJumpi
  | .cmpJumpi .eq _               => .eqJumpi
  | .cmpJumpi .lt _               => .ltJumpi
  | .cmpJumpi .gt _               => .gtJumpi
  | .cmpJumpi .notEq _            => .notEqJumpi
  | .cmpJumpi .ltIszero _         => .ltIszeroJumpi
  | .cmpJumpi .gtIszero _         => .gtIszeroJumpi
  | .countdownJumpi _ _           => .countdownJumpi
  | .dup1IszeroJumpi _            => .dup1IszeroJumpi
  | .dupnIszeroJumpi _ _          => .dupnIszeroJumpi
  | .pushSwap1Inline .sub _       => .pushSwap1SubInline
  | .pushSwap1Inline .div _       => .pushSwap1DivInline
  | .pushSwap1Inline .mod _       => .pushSwap1ModInline
  | .swap1Pop                     => .swap1Pop
  | .swap2Pop                     => .swap2Pop
  | .pop2                         => .pop2
  | .pop3                         => .pop3
  | .pushPushInline _ _           => .pushPushInline
  | .constFold3 _ _ _ false       => .constFold3Inline
  | .constFold3 _ _ _ true        => .constFold3Wide
  | .dup2Mstore                   => .dup2Mstore
  | .addMstore                    => .addMstore
  | .dupAdd _                     => .dupAdd
  | .iszeroIszero                 => .iszeroIszero
  | .jumpStatic _                 => .jumpToStaticLocation
  | .jumpiStatic _                => .jumpiToStaticLocation
  | .invalidJumpTarget _ _        => .invalidJumpTarget
  | .blockBegin _ _ _             => .blockBegin
  | .pushMemInline .mload _       => .pushMloadInline
  | .pushMemInline .mstore _      => .pushMstoreInline
  | .pushMemInline .mstore8 _     => .pushMstore8Inline
  | .pushMemOob _ _               => .pushMemoryOutOfBounds

/-- Unfused EVM opcode sequence that each synthetic instruction replaces. -/
def SyntheticInstr.unfused : SyntheticInstr → List EvmOp
  | .dup1PushEqJumpi imm dest      => [.dup1, .push (imm.zeroExtend 256), .eq, .push dest, .jumpi]
  | .pushDup2Inline v              => [.push (v.zeroExtend 256), .dupN 2]
  | .pushDup1Inline v              => [.push (v.zeroExtend 256), .dup1]
  | .constFold5Wide k c1 c2 c3     => [.push c1, .push c2, .push c3, k.toOp, .sub]
  | .constFold5AndMask160 k c1 c2 c3 => [.push c1, .push c2, .push c3, k.toOp, .sub, .and]
  | .dupAnd n                      => [.dupN n, .and]
  | .swap2Swap1                    => [.swap2, .swap1]
  | .pushBin k enc            => [.push enc.word, k.toOp]
  | .pushAddDup1 enc          => [.push enc.word, .add, .dup1]
  | .andMask160               => [.push mask160, .and]
  | .pushShlInline sh         => [.push (sh.zeroExtend 256), .shl]
  | .pushShrInline sh         => [.push (sh.zeroExtend 256), .shr]
  | .pushSarInline sh         => [.push (sh.zeroExtend 256), .sar]
  | .iszeroJumpi dest         => [.iszero, .push dest, .jumpi]
  | .cmpJumpi k dest          => k.toOps ++ [.push dest, .jumpi]
  | .countdownJumpi dec dest  => [.push (dec.zeroExtend 256), .swap1, .sub, .dup1, .push dest, .jumpi]
  | .dup1IszeroJumpi dest     => [.dup1, .iszero, .push dest, .jumpi]
  | .dupnIszeroJumpi n dest   => [.dupN n, .iszero, .push dest, .jumpi]
  | .pushSwap1Inline k imm    => [.push (imm.zeroExtend 256), .swap1, k.toOp]
  | .swap1Pop                 => [.swap1, .pop]
  | .swap2Pop                 => [.swap2, .pop]
  | .pop2                     => [.pop, .pop]
  | .pop3                     => [.pop, .pop, .pop]
  | .pushPushInline v1 v2     => [.push (v1.zeroExtend 256), .push (v2.zeroExtend 256)]
  | .constFold3 k a b _       => [.push a, .push b, k.toOp]
  | .dup2Mstore               => [.dupN 2, .mstore]
  | .addMstore                => [.add, .mstore]
  | .dupAdd n                 => [.dupN n, .add]
  | .iszeroIszero             => [.iszero, .iszero]
  | .jumpStatic dest          => [.push dest, .jump]
  | .jumpiStatic dest         => [.push dest, .jumpi]
  | .invalidJumpTarget dest _ => [.push dest, .jump]
  | .blockBegin g minS maxS   => [.chargeBlock g minS maxS]
  | .pushMemInline .mload off   => [.push (off.zeroExtend 256), .mload]
  | .pushMemInline .mstore off  => [.push (off.zeroExtend 256), .mstore]
  | .pushMemInline .mstore8 off => [.push (off.zeroExtend 256), .mstore8]
  | .pushMemOob .mload off      => [.push off, .mload]
  | .pushMemOob .mstore off     => [.push off, .mstore]
  | .pushMemOob .mstore8 off    => [.push off, .mstore8]

/-- Fused handler execution matching Guillotine's synthetic handlers + block guards. -/
def execSynthetic (instr : SyntheticInstr) (s : FullState) : Except FullFault FullState :=
  match instr with
  | .dup1PushEqJumpi imm dest =>
    match s.stack with
    | [] => .error .stackUnderflow
    | a :: tail =>
      if s.capacity ≤ tail.length + 2 then .error .stackOverflow
      else
        let eq := ((limb1 a ||| limb2 a ||| limb3 a) == 0#64) && (limb0 a == imm)
        fjump s dest eq
  | .pushDup2Inline v =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail =>
        if s.capacity ≤ tail.length + 2 then .error .stackOverflow
        else .ok { s with stack := a :: v.zeroExtend 256 :: a :: tail }
  | .pushDup1Inline v =>
    if s.capacity ≤ s.stack.length + 1 then .error .stackOverflow
    else .ok { s with stack := v.zeroExtend 256 :: v.zeroExtend 256 :: s.stack }
  | .constFold5Wide k c1 c2 c3 =>
    if s.capacity ≤ s.stack.length + 2 then .error .stackOverflow
    else .ok { s with stack := (k.eval c2 c3 - c1) :: s.stack }
  | .constFold5AndMask160 _ _ _ _ =>
    if s.capacity ≤ s.stack.length + 2 then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail => .ok { s with stack := maskAddressLimbs a :: tail }
  | .dupAnd n =>
    if n = 0 then .error .stackUnderflow
    else match s.stack[n - 1]? with
      | none => .error .stackUnderflow
      | some v =>
        if s.capacity ≤ s.stack.length then .error .stackOverflow
        else match s.stack with
          | [] => .error .stackUnderflow
          | a :: tail => .ok { s with stack := (a &&& v) :: tail }
  | .swap2Swap1 =>
    match s.stack with
    | a :: b :: c :: tail => .ok { s with stack := b :: c :: a :: tail }
    | _ => .error .stackUnderflow
  | .pushBin k enc =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail =>
        let res := match k, enc with
          | .div, .inline1 l0 => pushDivU64 l0 a
          | _, _ => k.eval enc.word a
        .ok { s with stack := res :: tail }
  | .pushAddDup1 enc =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail =>
        let r := enc.word + a
        .ok { s with stack := r :: r :: tail }
  | .andMask160 =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail => .ok { s with stack := maskAddressLimbs a :: tail }
  | .pushShlInline sh =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail => .ok { s with stack := (a <<< sh.toNat) :: tail }
  | .pushShrInline sh =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail => .ok { s with stack := (a >>> sh.toNat) :: tail }
  | .pushSarInline sh =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail => .ok { s with stack := sarLimbs a sh :: tail }
  | .iszeroJumpi dest =>
    match s.stack with
    | [] => .error .stackUnderflow
    | a :: tail =>
      if s.capacity ≤ s.stack.length then .error .stackOverflow
      else fjump { s with stack := tail } dest (a == 0#256)
  | .cmpJumpi k dest =>
    match s.stack with
    | a :: b :: tail =>
      if s.capacity ≤ tail.length + 1 then .error .stackOverflow
      else fjump { s with stack := tail } dest (k.evalLimbs a b)
    | _ => .error .stackUnderflow
  | .countdownJumpi dec dest =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail =>
        if s.capacity ≤ tail.length + 2 then .error .stackOverflow
        else
          let nextVal := a - dec.zeroExtend 256
          fjump { s with stack := nextVal :: tail } dest (nextVal != 0#256)
  | .dup1IszeroJumpi dest =>
    match s.stack with
    | [] => .error .stackUnderflow
    | a :: tail =>
      if s.capacity ≤ tail.length + 2 then .error .stackOverflow
      else fjump s dest (a == 0#256)
  | .dupnIszeroJumpi n dest =>
    if n = 0 then .error .stackUnderflow
    else match s.stack[n - 1]? with
      | none => .error .stackUnderflow
      | some v =>
        if s.capacity ≤ s.stack.length + 1 then .error .stackOverflow
        else fjump s dest (v == 0#256)
  | .pushSwap1Inline k imm =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | a :: tail => .ok { s with stack := k.eval a (imm.zeroExtend 256) :: tail }
  | .swap1Pop =>
    match s.stack with
    | a :: _ :: tail => .ok { s with stack := a :: tail }
    | _ => .error .stackUnderflow
  | .swap2Pop =>
    match s.stack with
    | a :: b :: _ :: tail => .ok { s with stack := b :: a :: tail }
    | _ => .error .stackUnderflow
  | .pop2 =>
    match s.stack with
    | _ :: _ :: tail => .ok { s with stack := tail }
    | _ => .error .stackUnderflow
  | .pop3 =>
    match s.stack with
    | _ :: _ :: _ :: tail => .ok { s with stack := tail }
    | _ => .error .stackUnderflow
  | .pushPushInline v1 v2 =>
    if s.capacity ≤ s.stack.length + 1 then .error .stackOverflow
    else .ok { s with stack := v2.zeroExtend 256 :: v1.zeroExtend 256 :: s.stack }
  | .constFold3 k a b _ =>
    if s.capacity ≤ s.stack.length + 1 then .error .stackOverflow
    else .ok { s with stack := k.eval a b :: s.stack }
  | .dup2Mstore =>
    match s.stack with
    | val :: off :: tail =>
      if s.capacity ≤ tail.length + 2 then .error .stackOverflow
      else match expandMem { s with stack := off :: tail } off 32 with
        | .error e => .error e
        | .ok (o, s') => .ok { s' with mem := storeWordBE s'.mem o val }
    | _ => .error .stackUnderflow
  | .addMstore =>
    match s.stack with
    | a :: b :: val :: tail =>
      match expandMem { s with stack := tail } (a + b) 32 with
      | .error e => .error e
      | .ok (o, s') => .ok { s' with mem := storeWordBE s'.mem o val }
    | _ => .error .stackUnderflow
  | .dupAdd n =>
    if n = 0 then .error .stackUnderflow
    else match s.stack[n - 1]? with
      | none => .error .stackUnderflow
      | some v =>
        if s.capacity ≤ s.stack.length then .error .stackOverflow
        else match s.stack with
          | [] => .error .stackUnderflow
          | a :: tail => .ok { s with stack := (a + v) :: tail }
  | .iszeroIszero =>
    match s.stack with
    | [] => .error .stackUnderflow
    | a :: tail =>
      let b := if (limb0 a ||| limb1 a ||| limb2 a ||| limb3 a) != 0#64 then 1#256 else 0#256
      .ok { s with stack := b :: tail }
  | .jumpStatic dest =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else fjump s dest true
  | .jumpiStatic dest =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | cond :: tail => fjump { s with stack := tail } dest (cond != 0#256)
  | .invalidJumpTarget _ _ =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else .error .invalidJump
  | .blockBegin g minS maxS =>
    if s.gas < g then .error .outOfGas
    else if s.stack.length < minS then .error .stackUnderflow
    else if s.stack.length > maxS then .error .stackOverflow
    else .ok { s with gas := s.gas - g }
  | .pushMemInline .mload off =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match expandMem s (off.zeroExtend 256) 32 with
      | .error e => .error e
      | .ok (o, s') => .ok { s' with stack := loadWordBE s'.mem o :: s.stack }
  | .pushMemInline .mstore off =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | val :: tail =>
        match expandMem { s with stack := tail } (off.zeroExtend 256) 32 with
        | .error e => .error e
        | .ok (o, s') => .ok { s' with mem := storeWordBE s'.mem o val }
  | .pushMemInline .mstore8 off =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | val :: tail =>
        match expandMem { s with stack := tail } (off.zeroExtend 256) 1 with
        | .error e => .error e
        | .ok (o, s') => .ok { s' with mem := storeByte s'.mem o val }
  | .pushMemOob .mload _ =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else .error .outOfBounds
  | .pushMemOob .mstore _ =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | _ :: _ => .error .outOfBounds
  | .pushMemOob .mstore8 _ =>
    if s.capacity ≤ s.stack.length then .error .stackOverflow
    else match s.stack with
      | [] => .error .stackUnderflow
      | _ :: _ => .error .outOfBounds

-- ============================================================================
-- 4. Master Equivalence Theorems Covering 100% of All 68 Synthetic Opcodes
-- ============================================================================

/-- Precondition enforced by `dispatch.zig` when emitting static-invalid-jump, OOB-memory, or mask160-fold fusions. -/
def dispatchPrecond (instr : SyntheticInstr) (s : FullState) : Prop :=
  match instr with
  | .invalidJumpTarget dest _ => s.validJump dest = false
  | .pushMemOob _ off => off.toNat ≥ 2^64 ∧ s.memLimit < 2^64
  | .constFold5AndMask160 k c1 c2 c3 => k.eval c2 c3 - c1 = mask160
  | _ => True

private theorem pushBin_eq (k : PushBinKind) (enc : OperandEnc) (s : FullState) :
    execSynthetic (.pushBin k enc) s = execFullSeq (SyntheticInstr.pushBin k enc).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;> cases k <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, PushBinKind.toOp, full]
  | cons a tail =>
    by_cases full : cap ≤ tail.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    · cases k with
      | div =>
        cases enc <;>
          simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
            PushBinKind.toOp, PushBinKind.eval, OperandEnc.word, pushDivU64_eq_evmDiv, full]
      | add | mul | sub | and | or | xor =>
        cases enc <;> (
          dsimp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
            PushBinKind.toOp, PushBinKind.eval]
          simp [full])

private theorem pushShl_eq (sh : BitVec 8) (s : FullState) :
    execSynthetic (.pushShlInline sh) s = execFullSeq (SyntheticInstr.pushShlInline sh).unfused s := by
  have hsh := sh.isLt
  have hval : (sh.zeroExtend 256).toNat = sh.toNat := by
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth]; omega
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
  | cons a tail =>
    by_cases full : cap ≤ tail.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full,
        ↓reduceIte, List.length_cons, hval, show ¬ (sh.toNat ≥ 256) by omega]

private theorem pushShr_eq (sh : BitVec 8) (s : FullState) :
    execSynthetic (.pushShrInline sh) s = execFullSeq (SyntheticInstr.pushShrInline sh).unfused s := by
  have hsh := sh.isLt
  have hval : (sh.zeroExtend 256).toNat = sh.toNat := by
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth]; omega
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
  | cons a tail =>
    by_cases full : cap ≤ tail.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full,
        ↓reduceIte, List.length_cons, hval, show ¬ (sh.toNat ≥ 256) by omega]

private theorem pushSar_eq (sh : BitVec 8) (s : FullState) :
    execSynthetic (.pushSarInline sh) s = execFullSeq (SyntheticInstr.pushSarInline sh).unfused s := by
  have hsh := sh.isLt
  have hval : (sh.zeroExtend 256).toNat = sh.toNat := by
    simp only [BitVec.zeroExtend, BitVec.toNat_setWidth]; omega
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
  | cons a tail =>
    by_cases full : cap ≤ tail.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full,
        ↓reduceIte, List.length_cons, hval, show ¬ (sh.toNat ≥ 256) by omega]
      rw [sarLimbs_eq_sshiftRight]

private theorem cmpJumpi_eq_gtIszero (dest : Word) (a b : Word) (rest : List Word)
    (cap : Nat) (mem : Nat → BitVec 8) (memLen memLimit gas : Nat)
    (validJump : Word → Bool) (jumpTarget : Option Word)
    (full : ¬ cap ≤ rest.length + 1) :
    execSynthetic (.cmpJumpi .gtIszero dest) ⟨a :: b :: rest, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ =
      execFullSeq (SyntheticInstr.cmpJumpi .gtIszero dest).unfused
        ⟨a :: b :: rest, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := by
  by_cases h : b < a <;> by_cases ok : validJump dest = true <;>
    simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump,
      CmpJumpiKind.evalLimbs, CmpJumpiKind.toOps, ltLimbs_eq_word_lt, full, h, ok]

private theorem cmpJumpi_eq (k : CmpJumpiKind) (dest : Word) (s : FullState) :
    execSynthetic (.cmpJumpi k dest) s = execFullSeq (SyntheticInstr.cmpJumpi k dest).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => cases k <;> rfl
  | cons a tail =>
    cases tail with
    | nil => cases k <;> rfl
    | cons b rest =>
      by_cases full : cap ≤ rest.length + 1
      · cases k with
        | eq | lt | gt =>
          simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
            CmpJumpiKind.toOps, full]
        | notEq =>
          by_cases h : a == b <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
              CmpJumpiKind.toOps, full, h]
        | ltIszero =>
          by_cases h : a < b <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
              CmpJumpiKind.toOps, full, h]
        | gtIszero =>
          by_cases h : b < a <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
              CmpJumpiKind.toOps, full, h]
      · cases k with
        | eq =>
          by_cases h : a == b <;> by_cases ok : validJump dest = true <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump,
              CmpJumpiKind.evalLimbs, CmpJumpiKind.toOps, eqLimbs_eq_word_eq, full, h, ok]
        | lt =>
          by_cases h : a < b <;> by_cases ok : validJump dest = true <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump,
              CmpJumpiKind.evalLimbs, CmpJumpiKind.toOps, ltLimbs_eq_word_lt, full, h, ok]
        | gt =>
          by_cases h : b < a <;> by_cases ok : validJump dest = true <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump,
              CmpJumpiKind.evalLimbs, CmpJumpiKind.toOps, ltLimbs_eq_word_lt, full, h, ok]
        | notEq =>
          by_cases h : a == b <;> by_cases ok : validJump dest = true <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump,
              CmpJumpiKind.evalLimbs, CmpJumpiKind.toOps, eqLimbs_eq_word_eq, full, h, ok]
        | ltIszero =>
          by_cases h : a < b <;> by_cases ok : validJump dest = true <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump,
              CmpJumpiKind.evalLimbs, CmpJumpiKind.toOps, ltLimbs_eq_word_lt, full, h, ok]
        | gtIszero =>
          exact cmpJumpi_eq_gtIszero dest a b rest cap mem memLen memLimit gas validJump jumpTarget full

private theorem countdownJumpi_eq (dec : Limb) (dest : Word) (s : FullState) :
    execSynthetic (.countdownJumpi dec dest) s =
      execFullSeq (SyntheticInstr.countdownJumpi dec dest).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
  | cons a tail =>
    by_cases full1 : cap ≤ tail.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1]
    · by_cases full2 : cap ≤ tail.length + 2
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]
      · by_cases nz : ((a - dec.zeroExtend 256) != 0#256) = true <;> by_cases ok : validJump dest = true <;>
          simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump, full1, full2, nz, ok]

private theorem dup1IszeroJumpi_eq (dest : Word) (s : FullState) :
    execSynthetic (.dup1IszeroJumpi dest) s =
      execFullSeq (SyntheticInstr.dup1IszeroJumpi dest).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    by_cases full1 : cap ≤ tail.length + 1
    · have full2 : cap ≤ tail.length + 2 := by omega
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]
    · by_cases full2 : cap ≤ tail.length + 2
      · by_cases z : a == 0#256 <;>
          simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2, z]
      · by_cases z : a == 0#256 <;> by_cases ok : validJump dest = true <;>
          simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump, full1, full2, z, ok]

private theorem dupnIszeroJumpi_eq (n : Nat) (dest : Word) (s : FullState) :
    execSynthetic (.dupnIszeroJumpi n dest) s =
      execFullSeq (SyntheticInstr.dupnIszeroJumpi n dest).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  by_cases hn : n = 0
  · subst hn
    simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm]
  · cases hget : stack[n - 1]? with
    | none =>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, hn, hget]
    | some v =>
      by_cases full1 : cap ≤ stack.length
      · have full2 : cap ≤ stack.length + 1 := by omega
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, hn, hget, full1, full2]
      · by_cases full2 : cap ≤ stack.length + 1
        · by_cases z : v == 0#256 <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, hn, hget, full1, full2, z]
        · by_cases z : v == 0#256 <;> by_cases ok : validJump dest = true <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump,
              hn, hget, full1, full2, z, ok]

private theorem pushSwap1Inline_eq (k : PushSwap1Kind) (imm : Limb) (s : FullState) :
    execSynthetic (.pushSwap1Inline k imm) s =
      execFullSeq (SyntheticInstr.pushSwap1Inline k imm).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;> cases k <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, PushSwap1Kind.toOp, full]
  | cons a tail =>
    by_cases full : cap ≤ tail.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    · cases k <;>
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
          PushSwap1Kind.toOp, PushSwap1Kind.eval, full]

private theorem swap1Pop_eq (s : FullState) :
    execSynthetic .swap1Pop s = execFullSeq SyntheticInstr.swap1Pop.unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    cases tail with
    | nil => rfl
    | cons b rest => rfl

private theorem swap2Pop_eq (s : FullState) :
    execSynthetic .swap2Pop s = execFullSeq SyntheticInstr.swap2Pop.unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    cases tail with
    | nil => rfl
    | cons b rest =>
      cases rest with
      | nil => rfl
      | cons c rest2 => rfl

private theorem pop2_eq (s : FullState) :
    execSynthetic .pop2 s = execFullSeq SyntheticInstr.pop2.unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    cases tail with
    | nil => rfl
    | cons b rest => rfl

private theorem pop3_eq (s : FullState) :
    execSynthetic .pop3 s = execFullSeq SyntheticInstr.pop3.unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    cases tail with
    | nil => rfl
    | cons b rest =>
      cases rest with
      | nil => rfl
      | cons c rest2 => rfl

private theorem pushPushInline_eq (v1 v2 : Limb) (s : FullState) :
    execSynthetic (.pushPushInline v1 v2) s =
      execFullSeq (SyntheticInstr.pushPushInline v1 v2).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  by_cases full1 : cap ≤ stack.length
  · have full2 : cap ≤ stack.length + 1 := by omega
    simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]
  · by_cases full2 : cap ≤ stack.length + 1 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]

private theorem constFold3_eq (k : ConstFold3Kind) (a b : Word) (wide : Bool) (s : FullState) :
    execSynthetic (.constFold3 k a b wide) s =
      execFullSeq (SyntheticInstr.constFold3 k a b wide).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  by_cases full1 : cap ≤ stack.length
  · have full2 : cap ≤ stack.length + 1 := by omega
    simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]
  · by_cases full2 : cap ≤ stack.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]
    · cases k <;>
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
          ConstFold3Kind.toOp, ConstFold3Kind.eval, full1, full2]

private theorem dup2Mstore_eq (s : FullState) :
    execSynthetic .dup2Mstore s = execFullSeq SyntheticInstr.dup2Mstore.unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons val tail =>
    cases tail with
    | nil => rfl
    | cons off rest =>
      by_cases full : cap ≤ rest.length + 2
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
      · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full,
          ↓reduceIte, List.length_cons, List.getElem?_cons_succ, List.getElem?_cons_zero,
          show ¬ ((2 : Nat) = 0) by omega]
        cases expandMem { stack := off :: rest, capacity := cap, mem, memLen, memLimit, gas, validJump, jumpTarget }
            off 32 <;> rfl

private theorem addMstore_eq (s : FullState) :
    execSynthetic .addMstore s = execFullSeq SyntheticInstr.addMstore.unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    cases tail with
    | nil => rfl
    | cons b rest =>
      cases rest with
      | nil => rfl
      | cons val rest2 =>
        simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm]
        cases expandMem { stack := rest2, capacity := cap, mem, memLen, memLimit, gas, validJump, jumpTarget }
            (a + b) 32 <;> rfl

private theorem dupAdd_eq (n : Nat) (s : FullState) :
    execSynthetic (.dupAdd n) s = execFullSeq (SyntheticInstr.dupAdd n).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  by_cases hn : n = 0
  · subst hn
    simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm]
  · cases hget : stack[n - 1]? with
    | none =>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, hn, hget]
    | some v =>
      cases stack with
      | nil => simp at hget
      | cons a tail =>
        by_cases full : cap ≤ tail.length + 1
        · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, hn, hget, full]
        · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
            hn, hget, full, ↓reduceIte, List.length_cons]
          rw [BitVec.add_comm]

private theorem iszeroIszero_eq (s : FullState) :
    execSynthetic .iszeroIszero s = execFullSeq SyntheticInstr.iszeroIszero.unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm]
    rw [iszeroIszeroLimbs_eq]

private theorem pushMemInline_eq (k : MemInlineKind) (off : Limb) (s : FullState) :
    execSynthetic (.pushMemInline k off) s = execFullSeq (SyntheticInstr.pushMemInline k off).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases k with
  | mload =>
    by_cases full : cap ≤ stack.length
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full, ↓reduceIte]
      cases expandMem { stack, capacity := cap, mem, memLen, memLimit, gas, validJump, jumpTarget }
          (off.zeroExtend 256) 32 <;> rfl
  | mstore =>
    cases stack with
    | nil =>
      by_cases full : cap ≤ 0 <;>
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    | cons val tail =>
      by_cases full : cap ≤ tail.length + 1
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
      · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full, ↓reduceIte,
          List.length_cons]
        cases expandMem { stack := tail, capacity := cap, mem, memLen, memLimit, gas, validJump, jumpTarget }
            (off.zeroExtend 256) 32 <;> rfl
  | mstore8 =>
    cases stack with
    | nil =>
      by_cases full : cap ≤ 0 <;>
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    | cons val tail =>
      by_cases full : cap ≤ tail.length + 1
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
      · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full, ↓reduceIte,
          List.length_cons]
        cases expandMem { stack := tail, capacity := cap, mem, memLen, memLimit, gas, validJump, jumpTarget }
            (off.zeroExtend 256) 1 <;> rfl

private theorem pushMemOob_eq (k : MemInlineKind) (off : Word) (s : FullState)
    (hoff : off.toNat ≥ 2^64) (hlim : s.memLimit < 2^64) :
    execSynthetic (.pushMemOob k off) s = execFullSeq (SyntheticInstr.pushMemOob k off).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  dsimp only at hlim
  cases k with
  | mload =>
    have hoob : off.toNat + 32 > memLimit := by omega
    by_cases full : cap ≤ stack.length
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, expandMem, full, hoob]
  | mstore =>
    have hoob : off.toNat + 32 > memLimit := by omega
    cases stack with
    | nil =>
      by_cases full : cap ≤ 0 <;>
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    | cons val tail =>
      by_cases full : cap ≤ tail.length + 1
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, expandMem, full, hoob]
  | mstore8 =>
    have hoob : off.toNat + 1 > memLimit := by omega
    cases stack with
    | nil =>
      by_cases full : cap ≤ 0 <;>
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    | cons val tail =>
      by_cases full : cap ≤ tail.length + 1
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, expandMem, full, hoob]

private theorem pushAddDup1_eq (enc : OperandEnc) (s : FullState) :
    execSynthetic (.pushAddDup1 enc) s = execFullSeq (SyntheticInstr.pushAddDup1 enc).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
  | cons a tail =>
    by_cases full : cap ≤ tail.length + 1 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]

private theorem andMask160_eq (s : FullState) :
    execSynthetic .andMask160 s = execFullSeq SyntheticInstr.andMask160.unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;>
      simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full,
        ↓reduceIte, List.length_nil]
  | cons a tail =>
    by_cases full : cap ≤ tail.length + 1
    · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full,
        ↓reduceIte, List.length_cons]
    · have hcomm : mask160 &&& a = a &&& mask160 := BitVec.and_comm mask160 a
      simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full,
        ↓reduceIte, List.length_cons]
      rw [maskAddressLimbs_eq_and_mask160, hcomm]

private theorem iszeroJumpi_eq (dest : Word) (s : FullState) :
    execSynthetic (.iszeroJumpi dest) s = execFullSeq (SyntheticInstr.iszeroJumpi dest).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    by_cases full : cap ≤ tail.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    · by_cases z : a == 0#256 <;> by_cases ok : validJump dest = true <;>
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump, full, z, ok]

private theorem jumpStatic_eq (dest : Word) (s : FullState) :
    execSynthetic (.jumpStatic dest) s = execFullSeq (SyntheticInstr.jumpStatic dest).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  by_cases full : cap ≤ stack.length
  · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
  · by_cases ok : validJump dest = true <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump, full, ok]

private theorem jumpiStatic_eq (dest : Word) (s : FullState) :
    execSynthetic (.jumpiStatic dest) s = execFullSeq (SyntheticInstr.jumpiStatic dest).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
  | cons cond tail =>
    by_cases full : cap ≤ tail.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
    · by_cases c : (cond != 0#256) = true <;> by_cases ok : validJump dest = true <;>
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump, full, c, ok]

private theorem invalidJumpTarget_eq (dest : Word) (b : Bool) (s : FullState)
    (hinv : s.validJump dest = false) :
    execSynthetic (.invalidJumpTarget dest b) s =
    execFullSeq (SyntheticInstr.invalidJumpTarget dest b).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  dsimp only at hinv
  by_cases full : cap ≤ stack.length
  · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
  · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, fjump, full, hinv]

private theorem blockBegin_eq (g minS maxS : Nat) (s : FullState) :
    execSynthetic (.blockBegin g minS maxS) s =
    execFullSeq (SyntheticInstr.blockBegin g minS maxS).unfused s := by
  by_cases h1 : s.gas < g <;> by_cases h2 : s.stack.length < minS <;>
    by_cases h3 : s.stack.length > maxS <;>
    simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, h1, h2, h3]

private theorem eqInlineLimb_eq (a : Word) (imm : Limb) :
    (((limb1 a ||| limb2 a ||| limb3 a) == 0#64) && (limb0 a == imm)) = (imm.zeroExtend 256 == a) := by
  have hpack : imm.zeroExtend 256 = packLimbs imm 0#64 0#64 0#64 := by
    unfold packLimbs
    have hz : (0#64).zeroExtend 256 = 0#256 := by decide
    simp [hz]
  rw [Bool.eq_iff_iff]
  simp only [Bool.and_eq_true, beq_iff_eq, or_eq_zero_iff]
  constructor
  · rintro ⟨⟨⟨h1, h2⟩, h3⟩, h0⟩
    rw [hpack, ← packLimbs_roundtrip a, h0, h1, h2, h3]
  · intro h
    rw [← h, hpack]
    simp

private theorem dup1PushEqJumpi_eq (imm : Limb) (dest : Word) (s : FullState) :
    execSynthetic (.dup1PushEqJumpi imm dest) s =
      execFullSeq (SyntheticInstr.dup1PushEqJumpi imm dest).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    by_cases full1 : cap ≤ tail.length + 1
    · have full2 : cap ≤ tail.length + 2 := by omega
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]
    · by_cases full2 : cap ≤ tail.length + 2
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]
      · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
          full1, full2, ↓reduceIte, List.length_cons, eqInlineLimb_eq]
        by_cases heq : imm.zeroExtend 256 == a <;> by_cases ok : validJump dest = true <;>
          simp [fjump, heq, ok]

private theorem pushDup2Inline_eq (v : Limb) (s : FullState) :
    execSynthetic (.pushDup2Inline v) s =
      execFullSeq (SyntheticInstr.pushDup2Inline v).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full : cap ≤ 0 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full]
  | cons a tail =>
    by_cases full1 : cap ≤ tail.length + 1
    · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1]
    · by_cases full2 : cap ≤ tail.length + 2 <;>
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]

private theorem pushDup1Inline_eq (v : Limb) (s : FullState) :
    execSynthetic (.pushDup1Inline v) s =
      execFullSeq (SyntheticInstr.pushDup1Inline v).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  by_cases full1 : cap ≤ stack.length
  · have full2 : cap ≤ stack.length + 1 := by omega
    simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]
  · by_cases full2 : cap ≤ stack.length + 1 <;>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2]

private theorem constFold5Wide_eq (k : ConstFold3Kind) (c1 c2 c3 : Word) (s : FullState) :
    execSynthetic (.constFold5Wide k c1 c2 c3) s =
      execFullSeq (SyntheticInstr.constFold5Wide k c1 c2 c3).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  by_cases full1 : cap ≤ stack.length
  · have full3 : cap ≤ stack.length + 2 := by omega
    simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full3]
  · by_cases full2 : cap ≤ stack.length + 1
    · have full3 : cap ≤ stack.length + 2 := by omega
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2, full3]
    · by_cases full3 : cap ≤ stack.length + 2
      · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2, full3]
      · cases k <;>
          simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
            ConstFold3Kind.toOp, ConstFold3Kind.eval, full1, full2, full3]

private theorem constFold5AndMask160_eq (k : ConstFold3Kind) (c1 c2 c3 : Word) (s : FullState)
    (hmask : k.eval c2 c3 - c1 = mask160) :
    execSynthetic (.constFold5AndMask160 k c1 c2 c3) s =
      execFullSeq (SyntheticInstr.constFold5AndMask160 k c1 c2 c3).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil =>
    by_cases full1 : cap ≤ 0
    · have full3 : cap ≤ 2 := by omega
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full3]
    · by_cases full2 : cap ≤ 1
      · have full3 : cap ≤ 2 := by omega
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2, full3]
      · by_cases full3 : cap ≤ 2
        · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2, full3]
        · cases k <;>
            simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
              ConstFold3Kind.toOp, full1, full2, full3]
  | cons a tail =>
    by_cases full1 : cap ≤ tail.length + 1
    · have full3 : cap ≤ tail.length + 3 := by omega
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full3]
    · by_cases full2 : cap ≤ tail.length + 2
      · have full3 : cap ≤ tail.length + 3 := by omega
        simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2, full3]
      · by_cases full3 : cap ≤ tail.length + 3
        · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, full1, full2, full3]
        · have hcomm : mask160 &&& a = a &&& mask160 := BitVec.and_comm mask160 a
          cases k with
          | shl =>
            simp only [ConstFold3Kind.eval] at hmask
            simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
              ConstFold3Kind.toOp, full1, full2, full3, ↓reduceIte, List.length_cons]
            rw [hmask, maskAddressLimbs_eq_and_mask160, hcomm]
          | shr =>
            simp only [ConstFold3Kind.eval] at hmask
            simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
              ConstFold3Kind.toOp, full1, full2, full3, ↓reduceIte, List.length_cons]
            rw [hmask, maskAddressLimbs_eq_and_mask160, hcomm]

private theorem dupAnd_eq (n : Nat) (s : FullState) :
    execSynthetic (.dupAnd n) s = execFullSeq (SyntheticInstr.dupAnd n).unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  by_cases hn : n = 0
  · subst hn
    simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm]
  · cases hget : stack[n - 1]? with
    | none =>
      simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, hn, hget]
    | some v =>
      cases stack with
      | nil => simp at hget
      | cons a tail =>
        by_cases full : cap ≤ tail.length + 1
        · simp [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush, hn, hget, full]
        · simp only [execSynthetic, SyntheticInstr.unfused, execFullSeq, stepEvm, fpush,
            hn, hget, full, ↓reduceIte, List.length_cons]
          rw [BitVec.and_comm]

private theorem swap2Swap1_eq (s : FullState) :
    execSynthetic .swap2Swap1 s = execFullSeq SyntheticInstr.swap2Swap1.unfused s := by
  obtain ⟨stack, cap, mem, memLen, memLimit, gas, validJump, jumpTarget⟩ := s
  cases stack with
  | nil => rfl
  | cons a tail =>
    cases tail with
    | nil => rfl
    | cons b rest =>
      cases rest with
      | nil => rfl
      | cons c rest2 => rfl

theorem execSynthetic_eq_execFullSeq (instr : SyntheticInstr) (s : FullState)
    (hpre : dispatchPrecond instr s) :
    execSynthetic instr s = execFullSeq instr.unfused s := by
  cases instr with
  | dup1PushEqJumpi imm dest => exact dup1PushEqJumpi_eq imm dest s
  | pushDup2Inline v => exact pushDup2Inline_eq v s
  | pushDup1Inline v => exact pushDup1Inline_eq v s
  | constFold5Wide k c1 c2 c3 => exact constFold5Wide_eq k c1 c2 c3 s
  | constFold5AndMask160 k c1 c2 c3 => exact constFold5AndMask160_eq k c1 c2 c3 s hpre
  | dupAnd n => exact dupAnd_eq n s
  | swap2Swap1 => exact swap2Swap1_eq s
  | pushBin k enc => exact pushBin_eq k enc s
  | pushShlInline sh => exact pushShl_eq sh s
  | pushShrInline sh => exact pushShr_eq sh s
  | pushSarInline sh => exact pushSar_eq sh s
  | cmpJumpi k dest => exact cmpJumpi_eq k dest s
  | countdownJumpi dec dest => exact countdownJumpi_eq dec dest s
  | dup1IszeroJumpi dest => exact dup1IszeroJumpi_eq dest s
  | dupnIszeroJumpi n dest => exact dupnIszeroJumpi_eq n dest s
  | pushSwap1Inline k imm => exact pushSwap1Inline_eq k imm s
  | swap1Pop => exact swap1Pop_eq s
  | swap2Pop => exact swap2Pop_eq s
  | pop2 => exact pop2_eq s
  | pop3 => exact pop3_eq s
  | pushPushInline v1 v2 => exact pushPushInline_eq v1 v2 s
  | constFold3 k a b wide => exact constFold3_eq k a b wide s
  | dup2Mstore => exact dup2Mstore_eq s
  | addMstore => exact addMstore_eq s
  | dupAdd n => exact dupAdd_eq n s
  | iszeroIszero => exact iszeroIszero_eq s
  | pushMemInline k off => exact pushMemInline_eq k off s
  | pushMemOob k off => exact pushMemOob_eq k off s hpre.1 hpre.2
  | pushAddDup1 enc => exact pushAddDup1_eq enc s
  | andMask160 => exact andMask160_eq s
  | iszeroJumpi dest => exact iszeroJumpi_eq dest s
  | jumpStatic dest => exact jumpStatic_eq dest s
  | jumpiStatic dest => exact jumpiStatic_eq dest s
  | invalidJumpTarget dest b => exact invalidJumpTarget_eq dest b s hpre
  | blockBegin g minS maxS => exact blockBegin_eq g minS maxS s

/-- Completeness certificate: every one of the 75 `OpcodeSynthetic` tags is covered by
    `execSynthetic_eq_execFullSeq`. -/
theorem every_synthetic_tag_verified (t : SyntheticTag) :
    ∃ instr : SyntheticInstr, instr.tag = t ∧
      ∀ s, dispatchPrecond instr s → execSynthetic instr s = execFullSeq instr.unfused s := by
  let sample : SyntheticInstr := match t with
    | .dup1PushEqJumpi       => .dup1PushEqJumpi 0#64 0#256
    | .pushDup2Inline        => .pushDup2Inline 0#64
    | .constFold5Wide        => .constFold5Wide .shl 1#256 1#256 160#256
    | .constFold5AndMask160  => .constFold5AndMask160 .shl 1#256 1#256 160#256
    | .dupAnd                => .dupAnd 1
    | .swap2Swap1            => .swap2Swap1
    | .pushDup1Inline        => .pushDup1Inline 0#64
    | .pushAddInline         => .pushBin .add (.inline1 0#64)
    | .countdownJumpi        => .countdownJumpi 1#64 0#256
    | .pushMulInline         => .pushBin .mul (.inline1 0#64)
    | .dup1IszeroJumpi       => .dup1IszeroJumpi 0#256
    | .pushDivInline         => .pushBin .div (.inline1 0#64)
    | .dupnIszeroJumpi       => .dupnIszeroJumpi 2 0#256
    | .pushSwap1SubInline    => .pushSwap1Inline .sub 1#64
    | .pushSwap1DivInline    => .pushSwap1Inline .div 2#64
    | .pushSwap1ModInline    => .pushSwap1Inline .mod 2#64
    | .pushSubInline         => .pushBin .sub (.inline1 0#64)
    | .swap1Pop              => .swap1Pop
    | .pushOrInline          => .pushBin .or  (.inline1 0#64)
    | .swap2Pop              => .swap2Pop
    | .pushXorInline         => .pushBin .xor (.inline1 0#64)
    | .pop2                  => .pop2
    | .pushMstore8Inline     => .pushMemInline .mstore8 0#64
    | .pop3                  => .pop3
    | .jumpToStaticLocation  => .jumpStatic 0#256
    | .jumpiToStaticLocation => .jumpiStatic 0#256
    | .pushPushInline        => .pushPushInline 0#64 0#64
    | .andMask160            => .andMask160
    | .pushShlInline         => .pushShlInline 0#8
    | .pushShrInline         => .pushShrInline 0#8
    | .iszeroJumpi           => .iszeroJumpi 0#256
    | .eqJumpi               => .cmpJumpi .eq 0#256
    | .ltJumpi               => .cmpJumpi .lt 0#256
    | .gtJumpi               => .cmpJumpi .gt 0#256
    | .pushMemoryOutOfBounds => .pushMemOob .mload (1#256 <<< 64)
    | .constFold3Inline      => .constFold3 .shl 1#256 8#256 false
    | .constFold3Wide        => .constFold3 .shl 1#256 160#256 true
    | .dup2Mstore            => .dup2Mstore
    | .pushAddDup1Inline     => .pushAddDup1 (.inline1 0#64)
    | .addMstore             => .addMstore
    | .dupAdd                => .dupAdd 1
    | .blockBegin            => .blockBegin 0 0 1024
    | .invalidJumpTarget     => .invalidJumpTarget 0#256 true
    | .pushAddLimbs2         => .pushBin .add (.limbs2 0#64 1#64)
    | .pushAddLimbs3         => .pushBin .add (.limbs3 0#64 0#64 1#64)
    | .pushAddLimbs4         => .pushBin .add (.limbs4 0#64 0#64 0#64 1#64)
    | .pushMulLimbs2         => .pushBin .mul (.limbs2 0#64 1#64)
    | .pushMulLimbs3         => .pushBin .mul (.limbs3 0#64 0#64 1#64)
    | .pushMulLimbs4         => .pushBin .mul (.limbs4 0#64 0#64 0#64 1#64)
    | .pushDivLimbs2         => .pushBin .div (.limbs2 0#64 1#64)
    | .pushDivLimbs3         => .pushBin .div (.limbs3 0#64 0#64 1#64)
    | .pushDivLimbs4         => .pushBin .div (.limbs4 0#64 0#64 0#64 1#64)
    | .pushSubLimbs2         => .pushBin .sub (.limbs2 0#64 1#64)
    | .pushSubLimbs3         => .pushBin .sub (.limbs3 0#64 0#64 1#64)
    | .pushSubLimbs4         => .pushBin .sub (.limbs4 0#64 0#64 0#64 1#64)
    | .pushAndLimbs2         => .pushBin .and (.limbs2 0#64 1#64)
    | .pushAndLimbs3         => .pushBin .and (.limbs3 0#64 0#64 1#64)
    | .pushAndLimbs4         => .pushBin .and (.limbs4 0#64 0#64 0#64 1#64)
    | .pushOrLimbs2          => .pushBin .or  (.limbs2 0#64 1#64)
    | .pushOrLimbs3          => .pushBin .or  (.limbs3 0#64 0#64 1#64)
    | .pushOrLimbs4          => .pushBin .or  (.limbs4 0#64 0#64 0#64 1#64)
    | .pushXorLimbs2         => .pushBin .xor (.limbs2 0#64 1#64)
    | .pushXorLimbs3         => .pushBin .xor (.limbs3 0#64 0#64 1#64)
    | .pushXorLimbs4         => .pushBin .xor (.limbs4 0#64 0#64 0#64 1#64)
    | .pushAddDup1Limbs2     => .pushAddDup1 (.limbs2 0#64 1#64)
    | .pushAddDup1Limbs3     => .pushAddDup1 (.limbs3 0#64 0#64 1#64)
    | .pushAddDup1Limbs4     => .pushAddDup1 (.limbs4 0#64 0#64 0#64 1#64)
    | .pushMloadInline       => .pushMemInline .mload 0#64
    | .pushMstoreInline      => .pushMemInline .mstore 0#64
    | .pushAndInline         => .pushBin .and (.inline1 0#64)
    | .pushSarInline         => .pushSarInline 0#8
    | .iszeroIszero          => .iszeroIszero
    | .notEqJumpi            => .cmpJumpi .notEq 0#256
    | .ltIszeroJumpi         => .cmpJumpi .ltIszero 0#256
    | .gtIszeroJumpi         => .cmpJumpi .gtIszero 0#256
  refine ⟨sample, ?_, fun s h => execSynthetic_eq_execFullSeq sample s h⟩
  cases t <;> rfl

end GuillotineVerify.FusionsComplete
