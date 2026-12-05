import Std.Tactic.BVDecide

namespace GuillotineVerify.Gas

/-- EIP-150 63/64ths gas forwarding rule: `allButOne64th(g) = g - (g / 64)`. -/
def allButOne64th (g : Nat) : Nat := g - g / 64

/-- Bit-vector form used in EVM handlers: `g - (g >>> 6)`. -/
def allButOne64thU64 (g : BitVec 64) : BitVec 64 := g - (g >>> 6)

theorem allButOne64thU64_eq_nat (g : BitVec 64) :
    (allButOne64thU64 g).toNat = allButOne64th g.toNat := by
  have hg := g.isLt
  have hshift : (g >>> 6).toNat = g.toNat / 64 := by
    simp [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
  have hle : g >>> 6 ≤ g := show (g >>> 6).toNat ≤ g.toNat by omega
  rw [allButOne64thU64, allButOne64th, BitVec.toNat_sub_of_le hle, hshift]

theorem allButOne64th_le (g : Nat) : allButOne64th g ≤ g := by
  unfold allButOne64th; omega

theorem allButOne64th_mono (a b : Nat) (h : a ≤ b) :
    allButOne64th a ≤ allButOne64th b := by
  unfold allButOne64th; omega

theorem allButOne64th_strict_lt_of_ge_64 (g : Nat) (h : 64 ≤ g) :
    allButOne64th g < g := by
  unfold allButOne64th; omega

theorem allButOne64th_zero : allButOne64th 0 = 0 := rfl

theorem allButOne64th_call_cap (stipend_req g : Nat) :
    min stipend_req (allButOne64th g) ≤ g := by
  have := allButOne64th_le g
  omega

/-- EIP-3529 gas refund cap: effective refund is `min(refund, gasUsed / 5)`. -/
def effectiveRefund (gasUsed refund : Nat) : Nat := min refund (gasUsed / 5)

theorem effectiveRefund_le_refund (gasUsed refund : Nat) :
    effectiveRefund gasUsed refund ≤ refund := by
  unfold effectiveRefund; omega

theorem effectiveRefund_le_fifth (gasUsed refund : Nat) :
    effectiveRefund gasUsed refund ≤ gasUsed / 5 := by
  unfold effectiveRefund; omega

theorem effectiveRefund_le_gasUsed (gasUsed refund : Nat) :
    effectiveRefund gasUsed refund ≤ gasUsed := by
  unfold effectiveRefund; omega

theorem effectiveRefund_mono_gasUsed (g1 g2 refund : Nat) (h : g1 ≤ g2) :
    effectiveRefund g1 refund ≤ effectiveRefund g2 refund := by
  unfold effectiveRefund; omega

theorem effectiveRefund_mono_refund (gasUsed r1 r2 : Nat) (h : r1 ≤ r2) :
    effectiveRefund gasUsed r1 ≤ effectiveRefund gasUsed r2 := by
  unfold effectiveRefund; omega

theorem netGasUsed_pos_of_pos (gasUsed refund : Nat) (h : 0 < gasUsed) :
    0 < gasUsed - effectiveRefund gasUsed refund := by
  unfold effectiveRefund; omega

/-- EIP-7623 (Prague/Osaka) calldata token count and floor gas cost.
    `tokens = zeroBytes + 4 * nonZeroBytes`, `floor = 21000 + 10 * tokens`. -/
def calldataTokens (zeroBytes nonZeroBytes : Nat) : Nat :=
  zeroBytes + 4 * nonZeroBytes

def calldataStandardCost (zeroBytes nonZeroBytes : Nat) : Nat :=
  4 * zeroBytes + 16 * nonZeroBytes

def calldataFloorGas (zeroBytes nonZeroBytes : Nat) : Nat :=
  21000 + 10 * calldataTokens zeroBytes nonZeroBytes

theorem calldataStandardCost_eq_four_tokens (z nz : Nat) :
    calldataStandardCost z nz = 4 * calldataTokens z nz := by
  unfold calldataStandardCost calldataTokens; omega

theorem calldataFloorGas_ge_base (z nz : Nat) :
    21000 ≤ calldataFloorGas z nz := by
  unfold calldataFloorGas calldataTokens; omega

theorem calldataFloorGas_mono (z1 z2 nz1 nz2 : Nat) (hz : z1 ≤ z2) (hnz : nz1 ≤ nz2) :
    calldataFloorGas z1 nz1 ≤ calldataFloorGas z2 nz2 := by
  unfold calldataFloorGas calldataTokens; omega

theorem calldataFloorGas_ge_standard_plus_base (z nz : Nat) :
    21000 + calldataStandardCost z nz ≤ calldataFloorGas z nz := by
  unfold calldataFloorGas calldataStandardCost calldataTokens; omega

theorem calldataFloorGas_no_overflow_u64 (z nz : Nat) (h : z + nz ≤ 0x10000000) :
    calldataFloorGas z nz < 2^64 := by
  unfold calldataFloorGas calldataTokens; omega

/-- Saturating u64 gas sum (`verified_ops.saturatingGasSum`). -/
def saturatingGasSum (a b : Nat) : Nat := min (a + b) (2^64 - 1)

theorem saturatingGasSum_comm (a b : Nat) :
    saturatingGasSum a b = saturatingGasSum b a := by
  unfold saturatingGasSum; omega

theorem saturatingGasSum_assoc (a b c : Nat) :
    saturatingGasSum (saturatingGasSum a b) c = saturatingGasSum a (saturatingGasSum b c) := by
  unfold saturatingGasSum; omega

theorem saturatingGasSum_mono (a1 a2 b1 b2 : Nat) (ha : a1 ≤ a2) (hb : b1 ≤ b2) :
    saturatingGasSum a1 b1 ≤ saturatingGasSum a2 b2 := by
  unfold saturatingGasSum; omega

theorem saturatingGasSum_le_max (a b : Nat) :
    saturatingGasSum a b ≤ 2^64 - 1 := by
  unfold saturatingGasSum; omega

theorem saturatingGasSum_exact (a b : Nat) (h : a + b < 2^64) :
    saturatingGasSum a b = a + b := by
  unfold saturatingGasSum; omega

/-- Checked gas deduction (`verified_ops.chargeGasChecked`). -/
def chargeGasChecked (remaining cost : Nat) : Option Nat :=
  if cost ≤ remaining then some (remaining - cost) else none

theorem chargeGasChecked_some_iff (remaining cost : Nat) :
    (chargeGasChecked remaining cost).isSome = true ↔ cost ≤ remaining := by
  unfold chargeGasChecked
  split <;> simp_all

theorem chargeGasChecked_conserves (remaining cost left : Nat)
    (h : chargeGasChecked remaining cost = some left) :
    left + cost = remaining := by
  unfold chargeGasChecked at h
  split at h
  · injection h with h; omega
  · cases h

theorem chargeGasChecked_seq (rem c1 c2 : Nat) :
    (chargeGasChecked rem c1).bind (fun r => chargeGasChecked r c2) =
      chargeGasChecked rem (c1 + c2) := by
  unfold chargeGasChecked
  by_cases h1 : c1 ≤ rem
  · by_cases h2 : c2 ≤ rem - c1
    · have h12 : c1 + c2 ≤ rem := by omega
      simp [h1, h2, h12]; omega
    · have h12 : ¬ (c1 + c2 ≤ rem) := by omega
      simp [h1, h2, h12]
  · have h12 : ¬ (c1 + c2 ≤ rem) := by omega
    simp [h1, h12]

/-- Memory expansion delta is additive across monotonically non-decreasing word sizes. -/
def memGas (w : Nat) : Nat := w * 3 + (w * w) / 512

def memExpansionDelta (oldW newW : Nat) : Nat :=
  if newW ≤ oldW then 0 else memGas newW - memGas oldW

theorem memGas_mono (w1 w2 : Nat) (h : w1 ≤ w2) : memGas w1 ≤ memGas w2 := by
  unfold memGas
  have hsq : w1 * w1 ≤ w2 * w2 := Nat.mul_le_mul h h
  have hdiv : (w1 * w1) / 512 ≤ (w2 * w2) / 512 := Nat.div_le_div_right hsq
  omega

theorem memExpansionDelta_additive (w1 w2 w3 : Nat) (h12 : w1 ≤ w2) (h23 : w2 ≤ w3) :
    memExpansionDelta w1 w2 + memExpansionDelta w2 w3 = memExpansionDelta w1 w3 := by
  unfold memExpansionDelta
  have hg12 := memGas_mono w1 w2 h12
  have hg23 := memGas_mono w2 w3 h23
  by_cases h21 : w2 ≤ w1
  · have heq : w2 = w1 := by omega
    subst heq; simp
  · by_cases h32 : w3 ≤ w2
    · have heq : w3 = w2 := by omega
      subst heq; simp [h21]
    · have h31 : ¬ w3 ≤ w1 := by omega
      simp [h21, h32, h31]; omega

theorem memExpansionDelta_zero_of_le (oldW newW : Nat) (h : newW ≤ oldW) :
    memExpansionDelta oldW newW = 0 := by
  unfold memExpansionDelta
  simp [h]

/-- EIP-3860 initcode word cost: `2 * ceil(len / 32)` never overflows u64 for any u32 length. -/
def initcodeWordCost (byteLen : Nat) : Nat := 2 * ((byteLen + 31) / 32)

theorem initcodeWordCost_mono (a b : Nat) (h : a ≤ b) :
    initcodeWordCost a ≤ initcodeWordCost b := by
  unfold initcodeWordCost; omega

theorem initcodeWordCost_bound_48k (byteLen : Nat) (h : byteLen ≤ 49152) :
    initcodeWordCost byteLen ≤ 3072 := by
  unfold initcodeWordCost; omega

/-- EIP-4844 blob gas cost multiplication overflow check (`verified_ops.checkedBlobGasCost`). -/
def checkedBlobGasCost (blobGas fee : Nat) : Option Nat :=
  if blobGas * fee < 2^256 then some (blobGas * fee) else none

theorem checkedBlobGasCost_zero_fee (blobGas : Nat) :
    checkedBlobGasCost blobGas 0 = some 0 := by
  unfold checkedBlobGasCost; simp

theorem checkedBlobGasCost_zero_gas (fee : Nat) :
    checkedBlobGasCost 0 fee = some 0 := by
  unfold checkedBlobGasCost; simp

theorem checkedBlobGasCost_mono (g1 g2 f1 f2 c1 c2 : Nat)
    (hg : g1 ≤ g2) (hf : f1 ≤ f2)
    (h1 : checkedBlobGasCost g1 f1 = some c1)
    (h2 : checkedBlobGasCost g2 f2 = some c2) :
    c1 ≤ c2 := by
  unfold checkedBlobGasCost at h1 h2
  by_cases b1 : g1 * f1 < 2^256
  · simp [b1] at h1
    by_cases b2 : g2 * f2 < 2^256
    · simp [b2] at h2
      rw [← h1, ← h2]
      exact Nat.mul_le_mul hg hf
    · simp [b2] at h2
  · simp [b1] at h1

/-- EIP-2929 warm/cold storage access cost invariant. -/
def sloadCost (isWarm : Bool) : Nat := if isWarm then 100 else 2100

theorem sloadCost_warm_le_cold (w : Bool) : sloadCost true ≤ sloadCost w := by
  cases w <;> decide

theorem sloadCost_le_cold (w : Bool) : sloadCost w ≤ sloadCost false := by
  cases w <;> decide

/-- EIP-1559 effective gas price: `min(maxFeePerGas, baseFee + maxPriorityFeePerGas)`. -/
def eip1559EffectiveGasPrice (baseFee maxFee maxPriorityFee : Nat) : Nat :=
  min maxFee (baseFee + maxPriorityFee)

/-- For every valid EIP-1559 transaction (`baseFee ≤ maxFee`), the effective gas price lies
    in `[baseFee, maxFee]`, the coinbase priority tip never exceeds `maxPriorityFee`, and
    `baseFee + priorityTip = effectiveGasPrice` (exact wei conservation per unit of gas). -/
theorem eip1559_effectiveGasPrice_invariants (baseFee maxFee maxPriorityFee : Nat)
    (hvalid : baseFee ≤ maxFee) :
    let eff := eip1559EffectiveGasPrice baseFee maxFee maxPriorityFee
    let tip := eff - baseFee
    baseFee ≤ eff ∧ eff ≤ maxFee ∧ tip ≤ maxPriorityFee ∧ baseFee + tip = eff := by
  unfold eip1559EffectiveGasPrice
  omega

/-- EIP-1559 effective gas price is monotone in `baseFee`, `maxFee`, and `maxPriorityFee`. -/
theorem eip1559_effectiveGasPrice_mono (b1 b2 m1 m2 p1 p2 : Nat)
    (hb : b1 ≤ b2) (hm : m1 ≤ m2) (hp : p1 ≤ p2) :
    eip1559EffectiveGasPrice b1 m1 p1 ≤ eip1559EffectiveGasPrice b2 m2 p2 := by
  unfold eip1559EffectiveGasPrice
  omega

end GuillotineVerify.Gas
