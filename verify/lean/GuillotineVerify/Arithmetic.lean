import Std

namespace GuillotineVerify.Arithmetic

abbrev Word := BitVec 256

/-- The reference's repeated shift, using natural division by 256 for each shift. -/
def expByteLoop (x : Nat) : Nat :=
  if x = 0 then 0 else 1 + expByteLoop (x / 256)
termination_by x
decreasing_by exact Nat.div_lt_self (Nat.pos_of_ne_zero ‹x ≠ 0›) (by decide)

private theorem expByteLoop_le_iff (x n : Nat) : expByteLoop x ≤ n ↔ x < 256^n := by
  induction n generalizing x with
  | zero =>
    rw [expByteLoop]
    split <;> simp_all
  | succ n ih =>
    rw [expByteLoop]
    split
    · subst x
      simp [Nat.pow_pos]
    · rw [show 1 + expByteLoop (x / 256) ≤ n + 1 ↔ expByteLoop (x / 256) ≤ n by omega,
          ih, Nat.div_lt_iff_lt_mul (by decide), Nat.pow_succ]

def expGasByteLenRef (x : Word) : BitVec 32 := BitVec.ofNat 32 (expByteLoop x.toNat)
def expGasByteLenFast (x : Word) : BitVec 32 :=
  ((263 : BitVec 32) - x.clz.setWidth 32) >>> 3

theorem expGasByteLenFast_eq_ref (x : Word) :
    expGasByteLenFast x = expGasByteLenRef x := by
  have hc : x.clz.toNat ≤ 256 := BitVec.clz_le (x := x)
  have castClz : (x.clz.setWidth 32).toNat = x.clz.toNat := by
    rw [BitVec.toNat_setWidth, Nat.mod_eq_of_lt (by omega)]
  let n := (263 - x.clz.toNat) / 8
  have nBound : n ≤ 32 := by dsimp [n]; omega
  have bytePower (k : Nat) : (256 : Nat)^k = 2^(8*k) := (Nat.pow_mul 2 8 k).symm
  have upper : x.toNat < 256^n := by
    rw [bytePower]
    exact Nat.lt_of_lt_of_le BitVec.toNat_lt_two_pow_sub_clz
      (Nat.pow_le_pow_right (by decide) (by dsimp [n]; omega))
  have exactLen : expByteLoop x.toNat = n := by
    have le := (expByteLoop_le_iff _ _).2 upper
    by_cases hz : x = 0
    · subst x
      have z : (0 : Word).clz.toNat = 256 :=
        congrArg BitVec.toNat (BitVec.clz_eq_iff_eq_zero.mpr rfl)
      have unfolded : n = (263 - (0 : Word).clz.toNat) / 8 := rfl
      have : n = 0 := by omega
      omega
    · have lower := BitVec.two_pow_sub_clz_le_toNat_of_ne_zero (by decide : 0 < 256) hz
      have np : n ≤ expByteLoop x.toNat := by
        apply Nat.le_of_not_gt
        intro short
        have tooSmall := (expByteLoop_le_iff x.toNat (n - 1)).1 (by omega)
        rw [bytePower] at tooSmall
        have bound : 2^(8 * (n - 1)) ≤ 2^(255 - x.clz.toNat) :=
          Nat.pow_le_pow_right (by decide) (by dsimp [n]; omega)
        rw [show 256 - 1 - x.clz.toNat = 255 - x.clz.toNat by omega] at lower
        omega
      omega
  apply BitVec.eq_of_toNat_eq
  unfold expGasByteLenFast expGasByteLenRef
  have valid : x.clz.setWidth 32 ≤ (263 : BitVec 32) := by
    change (x.clz.setWidth 32).toNat ≤ 263
    rw [castClz]
    omega
  rw [BitVec.toNat_ushiftRight, BitVec.toNat_sub_of_le valid, castClz,
    Nat.shiftRight_eq_div_pow, BitVec.toNat_ofNat, exactLen]
  change n = n % 2^32
  exact (Nat.mod_eq_of_lt (by omega)).symm

def signextendRef (ext value : Word) : Word :=
  if ext.toNat ≥ 31 then value
  else
    let bit := (ext.toNat * 8 + 7)
    let sign := (1 : Word) <<< bit
    let mask := sign - 1
    if value &&& sign ≠ 0 then value ||| ~~~mask else value &&& mask

def signextendFast (ext value : Word) : Word :=
  if ext.toNat ≥ 31 then value
  else
    let shift := (248 : BitVec 8) - (ext.setWidth 8 <<< 3)
    (value <<< shift.toNat).sshiftRight shift.toNat

private theorem signextendShift (value : Word) (b : Nat) (hb : b < 256) :
    (value <<< (255 - b)).sshiftRight (255 - b) =
      let sign := (1 : Word) <<< b
      let mask := sign - 1
      if value &&& sign ≠ 0 then value ||| ~~~mask else value &&& mask := by
  have signNat : ((1 : Word) <<< b).toNat = 2^b := by
    rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq]
    change (1 * 2^b) % 2^256 = 2^b
    rw [Nat.one_mul, Nat.mod_eq_of_lt (Nat.pow_lt_pow_right (by decide) hb)]
  have maskNat : (((1 : Word) <<< b) - 1).toNat = 2^b - 1 := by
    rw [BitVec.toNat_sub_of_le, signNat]
    · rfl
    · change 1 ≤ ((1 : Word) <<< b).toNat
      rw [signNat]
      exact Nat.two_pow_pos b
  have signBit (i : Nat) : ((1 : Word) <<< b).getLsbD i = decide (b = i) := by
    rw [← BitVec.testBit_toNat, signNat, Nat.testBit_two_pow]
  have maskBit (i : Nat) : (((1 : Word) <<< b) - 1).getLsbD i = decide (i < b) := by
    rw [← BitVec.testBit_toNat, maskNat, Nat.testBit_two_pow_sub_one]
  have signTest : (value &&& ((1 : Word) <<< b) ≠ 0) ↔ value.getLsbD b = true := by
    constructor
    · intro hn
      cases hs : value.getLsbD b with
      | true => rfl
      | false =>
        exfalso
        apply hn
        apply BitVec.eq_of_getLsbD_eq
        intro i _
        by_cases hi : b = i
        · rw [BitVec.getLsbD_and, signBit, ← hi, hs]
          simp
        · rw [BitVec.getLsbD_and, signBit]
          simp [hi]
    · intro hs hz
      have atBit : (value &&& ((1 : Word) <<< b)).getLsbD b = (0 : Word).getLsbD b := by rw [hz]
      rw [BitVec.getLsbD_and, signBit, hs] at atBit
      simp at atBit
  have shiftedSign : (value <<< (255 - b)).msb = value.getLsbD b := by
    rw [BitVec.msb_eq_getLsbD_last, BitVec.getLsbD_shiftLeft]
    change (decide (255 < 256) && !decide (255 < 255 - b) &&
      value.getLsbD (255 - (255 - b))) = _
    simp only [show ¬ 255 < 255 - b by omega, decide_false, Bool.not_false,
      show 255 - (255 - b) = b by omega]
    rfl
  simp only [signTest]
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  have out : ¬ 256 ≤ i := by omega
  rw [BitVec.getLsbD_sshiftRight, shiftedSign]
  simp only [out, decide_false, Bool.not_false, Bool.true_and]
  have shifted (low : i ≤ b) :
      (value <<< (255 - b)).getLsbD (255 - b + i) = value.getLsbD i := by
    rw [BitVec.getLsbD_shiftLeft]
    simp only [show 255 - b + i < 256 by omega, show ¬ 255 - b + i < 255 - b by omega,
      decide_true, decide_false, Bool.not_false, Bool.true_and, Nat.add_sub_cancel_left]
  by_cases low : i ≤ b
  · rw [ite_eq_left (show 255 - b + i < 256 by omega), shifted low]
    by_cases eq : i = b
    · rw [eq]
      cases hv : value.getLsbD b
      · simp only [hv, Bool.false_eq_true, ite_false, BitVec.getLsbD_and, maskBit,
          Nat.lt_irrefl, decide_false, Bool.false_and]
      · simp only [hv, ite_true, BitVec.getLsbD_or, BitVec.getLsbD_not, maskBit,
          hb, decide_true, Nat.lt_irrefl, decide_false, Bool.not_false, Bool.true_or]
    · have below : i < b := by omega
      cases hv : value.getLsbD b
      · simp only [Bool.false_eq_true, ite_false, BitVec.getLsbD_and, maskBit,
          below, decide_true, Bool.and_true]
      · simp only [ite_true, BitVec.getLsbD_or, BitVec.getLsbD_not, maskBit,
          hi, below, decide_true, Bool.not_true, Bool.and_false, Bool.or_false]
  · rw [ite_eq_right (show ¬ 255 - b + i < 256 by omega)]
    have above : ¬ i < b := by omega
    cases hv : value.getLsbD b
    · simp only [Bool.false_eq_true, ite_false, BitVec.getLsbD_and, maskBit,
        above, decide_false, Bool.and_false]
    · simp only [ite_true, BitVec.getLsbD_or, BitVec.getLsbD_not, maskBit,
        hi, above, decide_true, decide_false, Bool.not_false, Bool.and_true, Bool.or_true]

theorem signextendFast_eq_ref (ext value : Word) : signextendFast ext value = signextendRef ext value := by
  unfold signextendFast signextendRef
  split
  · rfl
  · rename_i h
    have width : (ext.setWidth 8).toNat = ext.toNat := by
      rw [BitVec.toNat_setWidth, Nat.mod_eq_of_lt (by omega)]
    have times : (ext.setWidth 8 <<< 3).toNat = ext.toNat * 8 := by
      rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq, width]
      exact Nat.mod_eq_of_lt (by omega)
    have shift : ((248 : BitVec 8) - (ext.setWidth 8 <<< 3)).toNat =
        255 - (ext.toNat * 8 + 7) := by
      rw [BitVec.toNat_sub_of_le, times]
      · change 248 - ext.toNat * 8 = _
        omega
      · exact show (ext.setWidth 8 <<< 3).toNat ≤ (248 : BitVec 8).toNat by change (ext.setWidth 8 <<< 3).toNat ≤ 248; rw [times]; omega
    dsimp only
    rw [shift]
    exact signextendShift value _ (by omega)

def sarRef (shift value : Word) : Word :=
  if shift.toNat ≥ 256 then if value.msb then BitVec.allOnes 256 else 0
  else value.sshiftRight shift.toNat

def sarFast (shift value : Word) : Word :=
  value.sshiftRight ((if shift.toNat ≥ 255 then 255 else shift.setWidth 8 : BitVec 8).toNat)

private theorem sar_at_sign (v : BitVec 256) :
    v.sshiftRight 255 = if v.msb then BitVec.allOnes 256 else 0 := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  rw [BitVec.getLsbD_sshiftRight]
  have hout : ¬ (256 ≤ i) := by omega
  simp only [hout, decide_false, Bool.not_false, Bool.true_and]
  by_cases h0 : i = 0
  · subst h0
    have hmsb : v.getLsbD 255 = v.msb := (BitVec.msb_eq_getLsbD_last (x := v)).symm
    cases hv : v.msb
    · simp only [hv, Bool.false_eq_true, ite_false, hmsb]
      simp
    · simp only [hv, ite_true, hmsb, BitVec.getLsbD_allOnes, hi, decide_true]
      simp
  · have hge : ¬ (255 + i < 256) := by omega
    cases hv : v.msb
    · simp only [hge, ite_false, Bool.false_eq_true]
      simp
    · simp only [hge, ite_false, ite_true, BitVec.getLsbD_allOnes, hi, decide_true]

theorem sarFast_eq_ref (shift value : Word) : sarFast shift value = sarRef shift value := by
  unfold sarFast sarRef
  by_cases big : 256 ≤ shift.toNat
  · rw [ite_eq_left big, ite_eq_left (show 255 ≤ shift.toNat by omega)]
    exact sar_at_sign value
  · rw [ite_eq_right big]
    by_cases last : 255 ≤ shift.toNat
    · rw [ite_eq_left last, show shift.toNat = 255 by omega]
      rfl
    · rw [ite_eq_right last, BitVec.toNat_setWidth, Nat.mod_eq_of_lt (by omega)]

def byteRef (index value : Word) : Word :=
  if index.toNat ≥ 32 then 0 else (value >>> ((31 - index.toNat) * 8)) &&& 0xFF

def byteFast (index value : Word) : Word :=
  if index.toNat ≥ 32 then 0
  else (value >>> (((31 : BitVec 8) - index.setWidth 8) <<< 3).toNat) &&& 0xFF

theorem byteFast_eq_ref (index value : Word) : byteFast index value = byteRef index value := by
  unfold byteFast byteRef
  split
  · rfl
  · rename_i h
    have width : (index.setWidth 8).toNat = index.toNat := by
      rw [BitVec.toNat_setWidth, Nat.mod_eq_of_lt (by omega)]
    have shift : ((((31 : BitVec 8) - index.setWidth 8) <<< 3)).toNat =
        (31 - index.toNat) * 8 := by
      rw [BitVec.toNat_shiftLeft, Nat.shiftLeft_eq, BitVec.toNat_sub_of_le, width]
      · exact Nat.mod_eq_of_lt (by change (31 - index.toNat) * 8 < 256; omega)
      · exact show (index.setWidth 8).toNat ≤ (31 : BitVec 8).toNat by change (index.setWidth 8).toNat ≤ 31; rw [width]; omega
    rw [shift]

def clzRef (value : Word) : Word := if value = 0 then 256 else value.clz
def clzFast (value : Word) : Word := value.clz

theorem clzFast_eq_ref (value : Word) : clzFast value = clzRef value := by
  unfold clzFast clzRef
  split
  · rename_i h
    exact BitVec.clz_eq_iff_eq_zero.mpr h
  · rfl

def absTwoComp (x : Word) : Word :=
  let mask := 0 - (x >>> 255)
  (x ^^^ mask) - mask

def signedAbs (x : Word) : Word := if x.msb then -x else x

private theorem signWord (x : BitVec 256) :
    x >>> 255 = if x.msb then 1 else 0 := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  rw [BitVec.getLsbD_ushiftRight]
  by_cases h0 : i = 0
  · subst h0
    have hmsb : x.getLsbD 255 = x.msb := (BitVec.msb_eq_getLsbD_last (x := x)).symm
    cases hx : x.msb
    · simp only [Nat.add_zero, hmsb, hx, Bool.false_eq_true, ite_false]
      simp
    · simp only [Nat.add_zero, hmsb, hx, ite_true]
      rfl
  · have hoob : x.getLsbD (255 + i) = false := BitVec.getLsbD_of_ge x (255 + i) (by omega)
    have h1 : (1 : BitVec 256).getLsbD i = false := by
      rw [← BitVec.testBit_toNat]
      change Nat.testBit 1 i = false
      exact Nat.testBit_lt_two_pow (Nat.lt_of_lt_of_le (by decide : 1 < 2 ^ 1)
        (Nat.pow_le_pow_right (by decide) (by omega)))
    cases hx : x.msb
    · simp only [hoob, Bool.false_eq_true, ite_false]
      simp
    · simp only [hoob, ite_true, h1]

private theorem applyNegativeMask (x : BitVec 256) :
    (x ^^^ BitVec.allOnes 256) - BitVec.allOnes 256 = -x := by
  have hall : -(BitVec.allOnes 256) = 1#256 := by decide
  rw [BitVec.xor_allOnes, BitVec.sub_eq_add_neg, hall, BitVec.neg_eq_not_add]

theorem absTwoComp_eq_abs (x : Word) : absTwoComp x = signedAbs x := by
  unfold absTwoComp signedAbs
  rw [signWord]
  cases x.msb
  · simp
  · exact applyNegativeMask x

def sdivFromUnsignedQuotient (top second q : Word) : Word :=
  let mask := 0 - ((top >>> 255) ^^^ (second >>> 255))
  (q ^^^ mask) - mask

def smodFromUnsignedRem (top r : Word) : Word :=
  let mask := 0 - (top >>> 255)
  (r ^^^ mask) - mask

/-- Zig's unsigned wrapping remainder uses zero for a zero divisor. -/
def wrappingRem (x y : Word) : Word := if y = 0 then 0 else x % y

def sdivFast (top second : Word) : Word :=
  sdivFromUnsignedQuotient top second (absTwoComp top / absTwoComp second)

def smodFast (top second : Word) : Word :=
  smodFromUnsignedRem top (wrappingRem (absTwoComp top) (absTwoComp second))

def smodRef (top second : Word) : Word := if second = 0 then 0 else top.srem second

theorem sdivFast_eq_ref (top second : Word) : sdivFast top second = top.sdiv second := by
  rw [sdivFast, sdivFromUnsignedQuotient, signWord top, signWord second,
    absTwoComp_eq_abs, absTwoComp_eq_abs, BitVec.sdiv_eq]
  unfold signedAbs
  cases top.msb <;> cases second.msb <;> first | rfl | apply applyNegativeMask | simp

theorem smodFast_zero (top : Word) : smodFast top 0 = 0 := by
  rw [smodFast, smodFromUnsignedRem, signWord]
  have zeroAbs : absTwoComp (0 : Word) = 0 := by decide
  rw [zeroAbs]
  cases top.msb <;> simp [wrappingRem]

theorem smodFast_eq_ref (top second : Word) : smodFast top second = smodRef top second := by
  by_cases hz : second = 0
  · subst second
    simpa [smodRef] using smodFast_zero top
  · have absNonzero : absTwoComp second ≠ 0 := by
      rw [absTwoComp_eq_abs]
      unfold signedAbs
      cases second.msb
      · exact hz
      · exact fun hn => hz (BitVec.neg_eq_zero_iff.mp hn)
    rw [smodFast, smodFromUnsignedRem, wrappingRem, ite_eq_right absNonzero, signWord,
      absTwoComp_eq_abs, absTwoComp_eq_abs, smodRef, ite_eq_right hz, BitVec.srem_eq]
    unfold signedAbs
    cases top.msb <;> cases second.msb <;> first | rfl | apply applyNegativeMask | simp

theorem sdivFast_zero (top : Word) : sdivFast top 0 = 0 := by
  rw [sdivFast_eq_ref]
  exact BitVec.sdiv_zero

theorem sdivFast_min_neg_one : sdivFast (BitVec.intMin 256) (-1) = BitVec.intMin 256 := by
  decide

theorem smodFast_min_neg_one : smodFast (BitVec.intMin 256) (-1) = 0 := by
  decide

/-- Mathematical normalized Barrett quotient bound underlying `src/core/barrett_mulmod.zig`:
for any modulus `M > 0`, normalization factor `pow2s ≥ 1` with `2^255 < M * pow2s < 2^256`,
exact mathematical reciprocal `mu = 2^512 / (M * pow2s)`, and product `X < M * M`,
the estimated quotient `q_hat = ((X * pow2s / 2^256) * mu) / 2^256` satisfies
`X / M - 3 ≤ q_hat ≤ X / M` and `0 ≤ X - q_hat * M < 4 * M` (at most 3 subtractions).
(Equivalence of `computeMuLo`, the `q_hi + hi(q_hi * mu_lo)` split, and `u320` truncation
with the Zig implementation is tested across all 64 shifts and random moduli in
`barrett_mulmod.zig`.) -/
theorem barrett_normalized_quotient_bound (M pow2s X : Nat)
    (hM : 0 < M) (hpow : 1 ≤ pow2s)
    (hMn_lo : 2^255 < M * pow2s) (hMn_hi : M * pow2s < 2^256)
    (hX : X < M * M) :
    let B := 2^256
    let Mn := M * pow2s
    let mu := (B * B) / Mn
    let q_hi := (X * pow2s) / B
    let q_hat := (q_hi * mu) / B
    X / M - 3 ≤ q_hat ∧ q_hat ≤ X / M ∧ X - q_hat * M < 4 * M := by
  intro B Mn mu q_hi q_hat
  have hB : 0 < B := by decide
  have hMn_pos : 0 < Mn := Nat.mul_pos hM (by omega)
  have hXn_div : (X * pow2s) / Mn = X / M := Nat.mul_div_mul_right X M (by omega)
  -- Upper bound: q_hi * B ≤ X * pow2s and mu * Mn ≤ B * B ⇒ q_hat * B * Mn ≤ (X * pow2s) * B ⇒ q_hat ≤ X / M.
  have hqhi_le : q_hi * B ≤ X * pow2s := Nat.div_mul_le_self (X * pow2s) B
  have hmu_le : mu * Mn ≤ B * B := Nat.div_mul_le_self (B * B) Mn
  have hqhat_le_mul : q_hat * B ≤ q_hi * mu := Nat.div_mul_le_self (q_hi * mu) B
  have hqhat_Mn_le : q_hat * Mn ≤ X * pow2s := by
    have h1 : (q_hat * Mn) * B ≤ (X * pow2s) * B := by
      calc (q_hat * Mn) * B
          = (q_hat * B) * Mn := by ac_rfl
        _ ≤ (q_hi * mu) * Mn := Nat.mul_le_mul_right Mn hqhat_le_mul
        _ = q_hi * (mu * Mn) := by ac_rfl
        _ ≤ q_hi * (B * B) := Nat.mul_le_mul_left q_hi hmu_le
        _ = (q_hi * B) * B := by ac_rfl
        _ ≤ (X * pow2s) * B := Nat.mul_le_mul_right B hqhi_le
    exact Nat.le_of_mul_le_mul_right h1 hB
  have hqhat_le : q_hat ≤ X / M := by
    rw [← hXn_div]
    exact (Nat.le_div_iff_mul_le hMn_pos).mpr hqhat_Mn_le
  -- Lower bound: (q_hat + 3) * Mn ≥ X * pow2s (in fact > X * pow2s - Mn), so X / M ≤ q_hat + 3.
  have hqhi_hi : X * pow2s < (q_hi + 1) * B := by
    have hmod := Nat.div_add_mod (X * pow2s) B
    have hlt := Nat.mod_lt (X * pow2s) hB
    rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm B q_hi] at *; omega
  have hmu_hi : B * B < (mu + 1) * Mn := by
    have hmod := Nat.div_add_mod (B * B) Mn
    have hlt := Nat.mod_lt (B * B) hMn_pos
    rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm Mn mu] at *; omega
  have hqhat_hi : q_hi * mu < (q_hat + 1) * B := by
    have hmod := Nat.div_add_mod (q_hi * mu) B
    have hlt := Nat.mod_lt (q_hi * mu) hB
    rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm B q_hat] at *; omega
  have hqhi_lt_B : q_hi < B := by
    rw [Nat.div_lt_iff_lt_mul hB]
    have hM_lt : M < B := by
      have : M * 1 ≤ M * pow2s := Nat.mul_le_mul_left M hpow
      omega
    calc X * pow2s < (M * M) * pow2s := Nat.mul_lt_mul_of_pos_right hX (by omega)
      _ = M * Mn := by ac_rfl
      _ < B * B := Nat.mul_lt_mul_of_lt_of_lt hM_lt hMn_hi
  have hmu_le_2B : mu < 2 * B := by
    rw [Nat.div_lt_iff_lt_mul hMn_pos]
    have h1 : B * B < (2 * B) * Mn := by
      have : B < 2 * Mn := by dsimp [B]; omega
      calc B * B = B * B := rfl
        _ < B * (2 * Mn) := Nat.mul_lt_mul_of_pos_left this hB
        _ = (2 * B) * Mn := by ac_rfl
    exact h1
  have hstrict : X * pow2s < (q_hat + 4) * Mn := by
    have hprod : (X * pow2s) * (B * B) < ((q_hat + 4) * Mn) * (B * B) := by
      have step1 : (X * pow2s) * (B * B) < ((q_hi + 1) * B) * ((mu + 1) * Mn) :=
        Nat.mul_lt_mul_of_lt_of_lt hqhi_hi hmu_hi
      have step2 : (q_hi + 1) * (mu + 1) < (q_hat + 4) * B := by
        have expand : (q_hi + 1) * (mu + 1) = q_hi * mu + q_hi + mu + 1 := by
          rw [Nat.mul_add, Nat.add_mul, Nat.add_mul]; omega
        omega
      have step3 : ((q_hi + 1) * B) * ((mu + 1) * Mn) < ((q_hat + 4) * Mn) * (B * B) := by
        have hpos : 0 < B * Mn := Nat.mul_pos hB hMn_pos
        calc ((q_hi + 1) * B) * ((mu + 1) * Mn)
            = ((q_hi + 1) * (mu + 1)) * (B * Mn) := by ac_rfl
          _ < ((q_hat + 4) * B) * (B * Mn) := Nat.mul_lt_mul_of_pos_right step2 hpos
          _ = ((q_hat + 4) * Mn) * (B * B) := by ac_rfl
      exact Nat.lt_trans step1 step3
    exact Nat.lt_of_mul_lt_mul_right hprod
  have hX_lt : X < (q_hat + 4) * M := by
    have : X * pow2s < ((q_hat + 4) * M) * pow2s := by
      simpa [Mn, Nat.mul_assoc] using hstrict
    exact Nat.lt_of_mul_lt_mul_right this
  have hq_le : X / M ≤ q_hat + 3 := by
    have hlt : X / M < q_hat + 4 := (Nat.div_lt_iff_lt_mul hM).mpr hX_lt
    omega
  have hqhat_M_le : q_hat * M ≤ X := by
    have : q_hat * M * pow2s ≤ X * pow2s := by simpa [Mn, Nat.mul_assoc] using hqhat_Mn_le
    exact Nat.le_of_mul_le_mul_right this (by omega)
  refine ⟨by omega, hqhat_le, ?_⟩
  rw [Nat.add_mul] at hX_lt
  omega

/-- 64-bit reduced `ADDMOD` (`a < m` and `b < m`) matching `verified_ops.addmod64Reduced`:
one conditional subtraction handles `a + b ≥ 2^64` with zero hardware divisions. -/
def addmod64Reduced (a b m : BitVec 64) : BitVec 64 :=
  let sumCarry := a.toNat + b.toNat ≥ 2 ^ 64
  let sumLo := a + b
  let diff := sumLo - m
  if sumCarry || sumLo ≥ m then diff else sumLo

/-- Exact equivalence of `addmod64Reduced` with `((a + b) % m)` over `ℕ` for all
reduced 64-bit operands `a < m` and `b < m`. -/
theorem addmod64Reduced_eq_mod (a b m : BitVec 64)
    (ha : a < m) (hb : b < m) :
    (addmod64Reduced a b m).toNat = (a.toNat + b.toNat) % m.toNat := by
  unfold addmod64Reduced
  have ham : a.toNat < m.toNat := BitVec.lt_def.mp ha
  have hbm : b.toNat < m.toNat := BitVec.lt_def.mp hb
  have hm_lt : m.toNat < 2 ^ 64 := m.isLt
  by_cases hc : a.toNat + b.toNat ≥ 2 ^ 64
  · have hcond : (decide (a.toNat + b.toNat ≥ 2 ^ 64) || decide (a + b ≥ m)) = true := by
      simp [hc]
    simp only [hcond, ite_true]
    have hsum : (a + b).toNat = a.toNat + b.toNat - 2 ^ 64 := by
      rw [BitVec.toNat_add]
      have : a.toNat + b.toNat < 2 * 2 ^ 64 := by omega
      omega
    have hsub : ((a + b) - m).toNat = a.toNat + b.toNat - m.toNat := by
      rw [BitVec.toNat_sub, hsum]
      omega
    rw [hsub]
    have hlt2 : a.toNat + b.toNat - m.toNat < m.toNat := by omega
    have heq : (a.toNat + b.toNat - m.toNat) + m.toNat = a.toNat + b.toNat := by omega
    have hmod : ((a.toNat + b.toNat - m.toNat) + m.toNat) % m.toNat = a.toNat + b.toNat - m.toNat := by
      rw [Nat.add_mod_right, Nat.mod_eq_of_lt hlt2]
    rw [heq] at hmod
    exact hmod.symm
  · have hsum : (a + b).toNat = a.toNat + b.toNat := by
      rw [BitVec.toNat_add]
      exact Nat.mod_eq_of_lt (by omega)
    by_cases hge : a + b ≥ m
    · have hcond : (decide (a.toNat + b.toNat ≥ 2 ^ 64) || decide (a + b ≥ m)) = true := by
        simp [hge]
      simp only [hcond, ite_true]
      have hge_nat : m.toNat ≤ a.toNat + b.toNat := by
        have := BitVec.le_def.mp hge
        omega
      have hsub : ((a + b) - m).toNat = a.toNat + b.toNat - m.toNat := by
        rw [BitVec.toNat_sub, hsum]
        omega
      rw [hsub]
      have hlt2 : a.toNat + b.toNat - m.toNat < m.toNat := by omega
      have heq : (a.toNat + b.toNat - m.toNat) + m.toNat = a.toNat + b.toNat := by omega
      have hmod : ((a.toNat + b.toNat - m.toNat) + m.toNat) % m.toNat = a.toNat + b.toNat - m.toNat := by
        rw [Nat.add_mod_right, Nat.mod_eq_of_lt hlt2]
      rw [heq] at hmod
      exact hmod.symm
    · have hcond : (decide (a.toNat + b.toNat ≥ 2 ^ 64) || decide (a + b ≥ m)) = false := by
        simp [hc, hge]
      simp only [hcond, Bool.false_eq_true, ite_false]
      have hlt : a.toNat + b.toNat < m.toNat := by
        have hnot : ¬ (m.toNat ≤ (a + b).toNat) := fun h => hge (BitVec.le_def.mpr h)
        omega
      rw [hsum, Nat.mod_eq_of_lt hlt]

/-- Quotient-1 fast path for `wide_arith.div` / `wide_arith.rem`:
whenever `d ≤ n` and `n - d < d`, `n / d = 1` and `n % d = n - d`. -/
theorem div_rem_quot1_exact (n d : Nat) (hge : d ≤ n) (hlt : n - d < d) :
    n / d = 1 ∧ n % d = n - d := by
  have hd : 0 < d := by omega
  have h1 : (n - d) + d = n := by omega
  have hdiv : ((n - d) + d) / d = 1 := by
    rw [Nat.add_div_right _ hd, Nat.div_eq_of_lt hlt]
  have hmod : ((n - d) + d) % d = n - d := by
    rw [Nat.add_mod_right, Nat.mod_eq_of_lt hlt]
  rw [h1] at hdiv hmod
  exact ⟨hdiv, hmod⟩

/-- Power-of-two divisor fast path for `wide_arith.div` / `wide_arith.rem`:
for any `k < 256` and `d = 1 <<< k`, `n / d = n >>> k` and `n % d = n &&& (d - 1)`. -/
theorem div_rem_pow2_exact (n : Word) (k : Nat) (hk : k < 256) :
    let d : Word := 1#256 <<< k
    n / d = n >>> k ∧ n % d = n &&& (d - 1#256) := by
  intro d
  have hd_nat : d.toNat = 2 ^ k := by
    dsimp only [d]
    rw [BitVec.toNat_shiftLeft]
    have h1 : (1#256 : Word).toNat = 1 := rfl
    have hlt : 2 ^ k < 2 ^ 256 := Nat.pow_lt_pow_right (by decide) hk
    rw [h1, Nat.shiftLeft_eq, Nat.one_mul, Nat.mod_eq_of_lt hlt]
  have hdiv : n / d = n >>> k := by
    apply BitVec.eq_of_toNat_eq
    rw [BitVec.toNat_udiv, BitVec.toNat_ushiftRight, hd_nat, Nat.shiftRight_eq_div_pow]
  have hrem : n % d = n &&& (d - 1#256) := by
    apply BitVec.eq_of_getLsbD_eq
    intro i hi
    have hmod_nat : (n % d).toNat = n.toNat % 2 ^ k := by
      rw [BitVec.toNat_umod, hd_nat]
    have hdsub_nat : (d - 1#256).toNat = 2 ^ k - 1 := by
      have hpos : 1 ≤ 2 ^ k := Nat.one_le_pow k 2 (by decide)
      have hlt : 2 ^ k < 2 ^ 256 := Nat.pow_lt_pow_right (by decide) hk
      rw [BitVec.toNat_sub, hd_nat]
      have h1 : (1#256 : Word).toNat = 1 := rfl
      rw [h1]
      omega
    rw [BitVec.getLsbD_and, ← BitVec.testBit_toNat, ← BitVec.testBit_toNat, ← BitVec.testBit_toNat,
      hmod_nat, hdsub_nat, Nat.testBit_mod_two_pow, Nat.testBit_two_pow_sub_one, Bool.and_comm]
  exact ⟨hdiv, hrem⟩

/-- Even-base exponentiation theorem for `verified_ops.expSpecialFast`:
any even base raised to `e ≥ 256` is congruent to `0` modulo `2^256`. -/
theorem expSpecial_even_ge_256 (m e : Nat) (he : 256 ≤ e) :
    (2 * m) ^ e % 2 ^ 256 = 0 := by
  rw [Nat.mul_pow]
  have hdiv : 2 ^ 256 ∣ 2 ^ e := Nat.pow_dvd_pow 2 he
  exact Nat.mod_eq_zero_of_dvd (Nat.dvd_trans hdiv (Nat.dvd_mul_right (2 ^ e) (m ^ e)))

/-- Power-of-two base exponentiation theorem for `verified_ops.expSpecialFast`:
`(2^k)^e mod 2^256 = if k * e ≥ 256 then 0 else 2^(k * e)`. -/
theorem expSpecial_pow2 (k e : Nat) :
    (2 ^ k) ^ e % 2 ^ 256 = if 256 ≤ k * e then 0 else 2 ^ (k * e) := by
  rw [← Nat.pow_mul]
  by_cases h : 256 ≤ k * e
  · simp only [h, ite_true]
    exact Nat.mod_eq_zero_of_dvd (Nat.pow_dvd_pow 2 h)
  · simp only [h, ite_false]
    exact Nat.mod_eq_of_lt (Nat.pow_lt_pow_right (by decide) (by omega))

/-- All-ones (`-1 mod 2^256`) exponentiation theorem for `verified_ops.expSpecialFast`:
`(2^256 - 1)^e mod 2^256 = if e % 2 = 0 then 1 else 2^256 - 1`. -/
theorem expSpecial_allOnes (e : Nat) :
    (2 ^ 256 - 1) ^ e % 2 ^ 256 = if e % 2 = 0 then 1 else 2 ^ 256 - 1 := by
  induction e with
  | zero => decide
  | succ n ih =>
    rw [Nat.pow_succ, Nat.mul_mod, ih]
    by_cases hn : n % 2 = 0
    · have hsucc : (n + 1) % 2 ≠ 0 := by omega
      simp only [hn, ite_true, hsucc, ite_false]
    · have hsucc : (n + 1) % 2 = 0 := by omega
      simp only [hn, ite_false, hsucc, ite_true]

/-- Branchless 5-limb Barrett final reduction (`barrett_mulmod.zig:sub5Cond`):
three iterations of `if r ≥ m then r - m else r` on any remainder `r < 4 * m`
yield exact `r % m < m` with zero divisions and zero branches. -/
theorem barrett_sub5Cond_three_steps_exact (r m : Nat) (hr : r < 4 * m) :
    let step := fun x => if m ≤ x then x - m else x
    let r3 := step (step (step r))
    r3 < m ∧ r3 = r % m := by
  intro step r3
  have hstep_dec : ∀ x k, x < (k + 2) * m → step x < (k + 1) * m := by
    intro x k hx
    have hmul : (k + 2) * m = (k + 1) * m + m := Nat.succ_mul (k + 1) m
    have hpos : m ≤ (k + 1) * m := by
      have : 1 * m ≤ (k + 1) * m := Nat.mul_le_mul_right m (by omega)
      omega
    dsimp [step]
    split <;> omega
  have h1 : r3 < m := by
    have ha : step r < 3 * m := hstep_dec r 2 (by omega)
    have hb : step (step r) < 2 * m := hstep_dec (step r) 1 ha
    have hc : step (step (step r)) < 1 * m := hstep_dec (step (step r)) 0 hb
    omega
  have h2 : r3 = r % m := by
    have hmod_sub : ∀ x, m ≤ x → (x - m) % m = x % m := by
      intro x hx
      have := Nat.add_mod_right (x - m) m
      rw [Nat.sub_add_cancel hx] at this
      exact this.symm
    have hstep_mod : ∀ x, step x % m = x % m := by
      intro x
      dsimp [step]
      split
      · exact hmod_sub x ‹_›
      · rfl
    have hmod_eq : r3 % m = r % m := by
      dsimp [r3]
      rw [hstep_mod, hstep_mod, hstep_mod]
    rw [← hmod_eq, Nat.mod_eq_of_lt h1]
  exact ⟨h1, h2⟩

end GuillotineVerify.Arithmetic
