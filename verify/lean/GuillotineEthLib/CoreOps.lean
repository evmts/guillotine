/-
  GuillotineEthLib.CoreOps

  Direct machine-checked equivalence proofs linking Guillotine's Zean-lifted
  Zig 0.17.1 AIR (`GuillotineZean.*`, each backed by a kernel-checked
  `Captured*.decode` correspondence certificate) directly to the canonical
  Ethereum Foundation Lean 4 EVM specification (`ethereum/EthLib`,
  `EthLib.Execution.Evm.*`).

  Every theorem here states its conclusion directly in terms of:
    - The Zean-lifted Zig AIR program (`Generated.fn_*`), and
    - The upstream `EthLib.Execution.Evm` specification function.
  Zero `sorry`, zero custom axioms (audited via `#audit_proof` in `GuillotineEthLib.lean`).
-/
import GuillotineZean.ScalarOps.Proofs
import GuillotineZean.Word256Ops.Proofs
import GuillotineZean.StackOps.Proofs
import GuillotineZean.BytecodeJumpdest.Proofs
import EthLib.Execution.Evm.Words
import EthLib.Execution.Evm.Gas.Memory
import EthLib.Execution.Evm.Instructions.Arithmetic
import EthLib.Execution.Evm.Instructions.Bitwise
import EthLib.Execution.Evm.Instructions.StackOnly
import EthLib.Execution.Evm.Machine.JumpDest

namespace GuillotineEthLib.CoreOps

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryAir
open GuillotineZean.MemoryHelpers
open EthLib.Base (U256 byteAt)
open EthLib.Execution.Evm

/-! ## 1. Memory Alignment, Word Count, and Quadratic Memory Gas vs `EthLib.Execution.Evm` -/

private theorem ceilWords_eq_ethlib_wordCount (n : Nat) :
    GuillotineVerify.Memory.ceilWords n = EthLib.Execution.Evm.wordCount n := by
  unfold GuillotineVerify.Memory.ceilWords EthLib.Execution.Evm.wordCount
    EthLib.Execution.Evm.ceil32 EthLib.Execution.Evm.WORD_BYTES
  split <;> split <;> omega

private theorem ceilWords_mul32_eq_ethlib_ceil32 (n : Nat) :
    GuillotineVerify.Memory.ceilWords n * 32 = EthLib.Execution.Evm.ceil32 n := by
  unfold GuillotineVerify.Memory.ceilWords EthLib.Execution.Evm.ceil32
    EthLib.Execution.Evm.WORD_BYTES
  split <;> split <;> omega

private theorem memoryGasCost_eq_ethlib (size : Nat) :
    GuillotineVerify.Memory.memoryGasCost (EthLib.Execution.Evm.wordCount size) =
      EthLib.Execution.Evm.memoryGasCost size := by
  unfold GuillotineVerify.Memory.memoryGasCost EthLib.Execution.Evm.memoryGasCost
    EthLib.Execution.Evm.GasCosts.MEMORY_PER_WORD
  have hsq : EthLib.Execution.Evm.wordCount size * EthLib.Execution.Evm.wordCount size =
      EthLib.Execution.Evm.wordCount size ^ 2 := by
    rw [Nat.pow_two]
  rw [hsq]

/-- Zean-lifted `verified_ops.alignUp32` equals `EthLib.Execution.Evm.ceil32`
    for all `n ≤ 0xFFFFFF`. -/
theorem align_up_32_eq_ethlib_ceil32 (n : BitVec 32) (hn : n.toNat ≤ 0xFFFFFF) :
    GuillotineZean.ScalarOps.Generated.fn_align_up_32.run [.int false 32 n.toNat] =
      .ok (.int false 32 (EthLib.Execution.Evm.ceil32 n.toNat)) := by
  rw [← ceilWords_mul32_eq_ethlib_ceil32]
  exact GuillotineZean.ScalarOps.align_up_32_correct n hn

/-- Zean-lifted `verified_ops.memoryWordCountFast` equals `EthLib.Execution.Evm.wordCount`
    across all `2^32` `u32` inputs. -/
theorem memory_word_count_fast_eq_ethlib_wordCount (n : BitVec 32) :
    GuillotineZean.ScalarOps.Generated.fn_memory_word_count_fast.run [.int false 32 n.toNat] =
      .ok (.int false 64 (EthLib.Execution.Evm.wordCount n.toNat)) := by
  rw [← ceilWords_eq_ethlib_wordCount]
  exact GuillotineZean.ScalarOps.memory_word_count_fast_correct n

/-- Zean-lifted `verified_ops.memoryGasCost` evaluated on `EthLib.Execution.Evm.wordCount size`
    equals `EthLib.Execution.Evm.memoryGasCost size` for all `size ≤ 0xFFFFFF` (16 MiB cap). -/
theorem memory_gas_cost_eq_ethlib (size : BitVec 32) (hsize : size.toNat ≤ 0xFFFFFF) :
    GuillotineZean.ScalarOps.Generated.fn_memory_gas_cost.run
        [.int false 64 (EthLib.Execution.Evm.wordCount size.toNat)] =
      .ok (.int false 64 (EthLib.Execution.Evm.memoryGasCost size.toNat)) := by
  have hw_bound : EthLib.Execution.Evm.wordCount size.toNat ≤ 524288 := by
    unfold EthLib.Execution.Evm.wordCount EthLib.Execution.Evm.ceil32 EthLib.Execution.Evm.WORD_BYTES
    split <;> omega
  have hmem := GuillotineZean.ScalarOps.memory_gas_cost_correct
    (EthLib.Execution.Evm.wordCount size.toNat) hw_bound
  rw [memoryGasCost_eq_ethlib] at hmem
  exact hmem

/-! ## 2. 256-bit Word Operations (`BYTE`, `ABS`, `SDIV`, `SMOD`) vs `EthLib.Execution.Evm` -/

private theorem byteRef_eq_ethlib_getByte (index val : U256) :
    GuillotineVerify.Arithmetic.byteRef index val = EthLib.Execution.Evm.getByte index val := by
  unfold GuillotineVerify.Arithmetic.byteRef EthLib.Execution.Evm.getByte
  rfl

/-- Zean-lifted `verified_ops.byteRef` computes `EthLib.Execution.Evm.getByte`
    across ALL `2^512` `(index, val)` input pairs. -/
theorem byte_ref_eq_ethlib_getByte (state after : State) (idxPtr valPtr outPtr : Value)
    (index val : U256)
    (hvalid : state.valid = true)
    (ht_idx : idxPtr.hasType (.pointer false false u256Ty) = true)
    (ht_val : valPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hload_idx : Memory.load state idxPtr = .ok (u256Val index))
    (hload_val : Memory.load state valPtr = .ok (u256Val val))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.getByte index val)) = .ok after) :
    GuillotineZean.Word256Ops.Generated.fn_byte_ref.run [idxPtr, valPtr, outPtr] state =
      (.ok (.scalar .unit), after) ∧
    after.valid = true ∧
    Memory.load after outPtr = .ok (u256Val (EthLib.Execution.Evm.getByte index val)) := by
  rw [← byteRef_eq_ethlib_getByte] at hstore ⊢
  exact GuillotineZean.Word256Ops.byte_ref_correct state after idxPtr valPtr outPtr index val
    hvalid ht_idx ht_val ht_out hload_idx hload_val hstore

private theorem absTwoComp_toNat_eq_natAbs (x : U256) :
    (GuillotineVerify.Arithmetic.absTwoComp x).toNat = (U256.toSigned x).natAbs := by
  rw [GuillotineVerify.Arithmetic.absTwoComp_eq_abs]
  unfold GuillotineVerify.Arithmetic.signedAbs U256.toSigned
  have hlt := x.isLt
  have hmsb : x.msb = decide (2 ^ 255 ≤ x.toNat) := BitVec.msb_eq_decide x
  rw [hmsb]
  by_cases hneg : x.toNat < 2 ^ 255
  · have hge : ¬ (2 ^ 255 ≤ x.toNat) := by omega
    simp only [hge, decide_false, Bool.false_eq_true, ↓reduceIte, hneg]
    omega
  · have hge : 2 ^ 255 ≤ x.toNat := by omega
    simp only [hge, decide_true, ↓reduceIte, hneg]
    rw [BitVec.toNat_neg]
    have hpos : 0 < x.toNat := by omega
    rw [Nat.mod_eq_of_lt (by omega)]
    omega

private theorem sign_mask_apply (flag u : U256) (hbit : flag = 0 ∨ flag = 1) :
    (u ^^^ (0 - flag)) - (0 - flag) = if flag = 0 then u else 0 - u := by
  rcases hbit with rfl | rfl
  · simp
  · simp only [show (1 : U256) ≠ 0 by decide, ↓reduceIte]
    have hneg1 : (0 : U256) - 1 = BitVec.allOnes 256 := by decide
    rw [hneg1, BitVec.xor_allOnes]
    apply BitVec.eq_of_toNat_eq
    have hu := u.isLt
    have hnot : (~~~u).toNat = 2 ^ 256 - 1 - u.toNat := BitVec.toNat_not
    rw [BitVec.toNat_sub, BitVec.toNat_sub, hnot]
    have hall : (BitVec.allOnes 256).toNat = 2 ^ 256 - 1 := by decide
    have h0 : (0 : U256).toNat = 0 := rfl
    rw [hall, h0, Nat.add_zero]
    by_cases hu0 : u.toNat = 0
    · rw [hu0]
    · have h1 : (2 ^ 256 - (2 ^ 256 - 1) + (2 ^ 256 - 1 - u.toNat)) % 2 ^ 256 = 2 ^ 256 - u.toNat := by
        have : 2 ^ 256 - (2 ^ 256 - 1) + (2 ^ 256 - 1 - u.toNat) = 2 ^ 256 - u.toNat := by omega
        rw [this]
        exact Nat.mod_eq_of_lt (by omega)
      rw [h1, Nat.mod_eq_of_lt (by omega)]

private theorem msb_bit_cases (w : U256) : w >>> 255 = 0 ∨ w >>> 255 = 1 := by
  have hlt := w.isLt
  have hto : (w >>> 255).toNat = w.toNat / 2 ^ 255 := by
    rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
  by_cases h : w.toNat < 2 ^ 255
  · left; apply BitVec.eq_of_toNat_eq; rw [hto]; simp [Nat.div_eq_of_lt h]
  · right; apply BitVec.eq_of_toNat_eq; rw [hto]
    have : w.toNat / 2 ^ 255 = 1 := by omega
    simp [this]

private theorem xor_bit_cases (a b : U256) (ha : a = 0 ∨ a = 1) (hb : b = 0 ∨ b = 1) :
    a ^^^ b = 0 ∨ a ^^^ b = 1 := by
  rcases ha with rfl | rfl <;> rcases hb with rfl | rfl <;> decide

/-- Zean-lifted `verified_ops.absTwoComp` computes `BitVec.ofNat 256 (U256.toSigned x).natAbs`
    across ALL `2^256` inputs (including `-2^255`, whose magnitude is `2^255`). -/
theorem abs_two_comp_eq_ethlib_natAbs (state after : State) (xPtr outPtr : Value) (x : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hload_x : Memory.load state xPtr = .ok (u256Val x))
    (hstore : Memory.store state outPtr (u256Val (BitVec.ofNat 256 (U256.toSigned x).natAbs)) = .ok after) :
    GuillotineZean.Word256Ops.Generated.fn_abs_two_comp.run [xPtr, outPtr] state =
      (.ok (.scalar .unit), after) ∧
    after.valid = true ∧
    Memory.load after outPtr = .ok (u256Val (BitVec.ofNat 256 (U256.toSigned x).natAbs)) := by
  have heq : GuillotineVerify.Arithmetic.signedAbs x = BitVec.ofNat 256 (U256.toSigned x).natAbs := by
    rw [← GuillotineVerify.Arithmetic.absTwoComp_eq_abs]
    apply BitVec.eq_of_toNat_eq
    rw [absTwoComp_toNat_eq_natAbs, BitVec.toNat_ofNat]
    have hlt := x.isLt
    unfold U256.toSigned
    split <;> exact (Nat.mod_eq_of_lt (by omega)).symm
  rw [← heq] at hstore ⊢
  exact GuillotineZean.Word256Ops.abs_two_comp_correct state after xPtr outPtr x
    hvalid ht_x ht_out hload_x hstore

theorem sdivFromUnsignedQuotient_eq_ethlib_sdiv (x y : U256) :
    GuillotineVerify.Arithmetic.sdivFromUnsignedQuotient x y
      (EthLib.Execution.Evm.div
        (GuillotineVerify.Arithmetic.absTwoComp x)
        (GuillotineVerify.Arithmetic.absTwoComp y)) =
      EthLib.Execution.Evm.sdiv x y := by
  have hx := x.isLt
  have hy := y.isLt
  have hax := absTwoComp_toNat_eq_natAbs x
  have hay := absTwoComp_toNat_eq_natAbs y
  have hneg_apply : ∀ (u : U256),
      GuillotineVerify.Arithmetic.sdivFromUnsignedQuotient x y u =
        if ((x >>> 255) ^^^ (y >>> 255) = 0) then u else 0 - u := by
    intro u
    unfold GuillotineVerify.Arithmetic.sdivFromUnsignedQuotient
    exact sign_mask_apply ((x >>> 255) ^^^ (y >>> 255)) u
      (xor_bit_cases _ _ (msb_bit_cases x) (msb_bit_cases y))
  unfold EthLib.Execution.Evm.sdiv EthLib.Execution.Evm.div
  dsimp only
  let sx := U256.toSigned x
  let sy := U256.toSigned y
  change GuillotineVerify.Arithmetic.sdivFromUnsignedQuotient x y
      (if GuillotineVerify.Arithmetic.absTwoComp y = 0 then 0
       else BitVec.ofNat 256 ((GuillotineVerify.Arithmetic.absTwoComp x).toNat / (GuillotineVerify.Arithmetic.absTwoComp y).toNat)) =
    if sy = 0 then 0
    else if sx = -2 ^ 255 ∧ sy = -1 then U256.fromSigned (-2 ^ 255)
    else U256.fromSigned ((sx * sy).sign * (sx.natAbs / sy.natAbs : Nat))
  have hsx_def : sx = if x.toNat < 2 ^ 255 then (x.toNat : Int) else (x.toNat : Int) - 2 ^ 256 := rfl
  have hsy_def : sy = if y.toNat < 2 ^ 255 then (y.toNat : Int) else (y.toNat : Int) - 2 ^ 256 := rfl
  by_cases hy0 : y = 0
  · subst hy0
    have hsy0 : sy = 0 := by simp [hsy_def]
    have hay0 : GuillotineVerify.Arithmetic.absTwoComp 0 = 0 := by decide
    simp only [hsy0, hay0, ↓reduceIte]
    rw [hneg_apply 0]
    split <;> rfl
  · have hy_ne : y.toNat ≠ 0 := by intro h; exact hy0 (BitVec.eq_of_toNat_eq h)
    have hsy_ne : sy ≠ 0 := by
      rw [hsy_def]; split <;> omega
    have hay_ne : GuillotineVerify.Arithmetic.absTwoComp y ≠ 0 := by
      intro h
      have h0 : (GuillotineVerify.Arithmetic.absTwoComp y).toNat = 0 := by rw [h]; rfl
      rw [hay] at h0
      omega
    simp only [hsy_ne, hay_ne, ↓reduceIte]
    let q : U256 := BitVec.ofNat 256
      ((GuillotineVerify.Arithmetic.absTwoComp x).toNat / (GuillotineVerify.Arithmetic.absTwoComp y).toNat)
    change GuillotineVerify.Arithmetic.sdivFromUnsignedQuotient x y q = _
    have hq_nat : q.toNat = sx.natAbs / sy.natAbs := by
      simp only [q, BitVec.toNat_ofNat, hax, hay]
      have hq_lt : sx.natAbs / sy.natAbs < 2 ^ 256 := by
        have hle : sx.natAbs / sy.natAbs ≤ sx.natAbs := Nat.div_le_self _ _
        have hax_lt : sx.natAbs ≤ 2 ^ 255 := by rw [hsx_def]; split <;> omega
        omega
      exact Nat.mod_eq_of_lt hq_lt
    have hq_le : q.toNat ≤ 2 ^ 255 := by
      rw [hq_nat]
      have hle : sx.natAbs / sy.natAbs ≤ sx.natAbs := Nat.div_le_self _ _
      have hax_lt : sx.natAbs ≤ 2 ^ 255 := by rw [hsx_def]; split <;> omega
      omega
    rw [hneg_apply q]
    have hsign_iff : ((x >>> 255) ^^^ (y >>> 255) = 0) ↔
        ((x.toNat < 2 ^ 255 ∧ y.toNat < 2 ^ 255) ∨ (x.toNat ≥ 2 ^ 255 ∧ y.toNat ≥ 2 ^ 255)) := by
      have hbit : ∀ w : U256, (w >>> 255).toNat = if w.toNat < 2 ^ 255 then 0 else 1 := by
        intro w
        rw [BitVec.toNat_ushiftRight]
        have := w.isLt
        split <;> omega
      constructor
      · intro h
        have h0 : ((x >>> 255) ^^^ (y >>> 255)).toNat = 0 := by rw [h]; rfl
        rw [BitVec.toNat_xor, hbit x, hbit y] at h0
        by_cases h1 : x.toNat < 2 ^ 255 <;> by_cases h2 : y.toNat < 2 ^ 255 <;> simp_all
      · intro h
        apply BitVec.eq_of_toNat_eq
        rw [BitVec.toNat_xor, hbit x, hbit y]
        rcases h with ⟨h1, h2⟩ | ⟨h1, h2⟩
        · simp [h1, h2]
        · have h1' : ¬ x.toNat < 2 ^ 255 := by omega
          have h2' : ¬ y.toNat < 2 ^ 255 := by omega
          simp [h1', h2']
    by_cases hmin : sx = -2 ^ 255 ∧ sy = -1
    · rcases hmin with ⟨hsx_min, hsy_m1⟩
      simp only [hsx_min, hsy_m1, and_self, ↓reduceIte]
      have hx_ge : x.toNat ≥ 2 ^ 255 := by rw [hsx_def] at hsx_min; split at hsx_min <;> omega
      have hy_ge : y.toNat ≥ 2 ^ 255 := by rw [hsy_def] at hsy_m1; split at hsy_m1 <;> omega
      have hsame : (x >>> 255) ^^^ (y >>> 255) = 0 := hsign_iff.mpr (.inr ⟨hx_ge, hy_ge⟩)
      simp only [hsame, ↓reduceIte]
      apply BitVec.eq_of_toNat_eq
      rw [hq_nat, hsx_min, hsy_m1]
      decide
    · simp only [hmin, ↓reduceIte]
      apply BitVec.eq_of_toNat_eq
      unfold U256.fromSigned
      rw [BitVec.toNat_ofInt]
      by_cases hq0 : sx.natAbs / sy.natAbs = 0
      · have hq_zero : q = 0 := BitVec.eq_of_toNat_eq (by rw [hq_nat, hq0]; rfl)
        rw [hq_zero]
        split
        · simp [hq0]
        · simp [hq0]
      · have hsx_ne : sx ≠ 0 := by
          intro h; rw [h] at hq0; simp at hq0
        by_cases hsame_pos : (x.toNat < 2 ^ 255 ∧ y.toNat < 2 ^ 255) ∨
            (x.toNat ≥ 2 ^ 255 ∧ y.toNat ≥ 2 ^ 255)
        · have hsame : (x >>> 255) ^^^ (y >>> 255) = 0 := hsign_iff.mpr hsame_pos
          simp only [hsame, ↓reduceIte]
          have hprod_pos : sx * sy > 0 := by
            rcases hsame_pos with ⟨h1, h2⟩ | ⟨h1, h2⟩
            · have hsx_pos : sx > 0 := by rw [hsx_def] at *; simp [h1] at *; omega
              have hsy_pos : sy > 0 := by rw [hsy_def] at *; simp [h2] at *; omega
              exact Int.mul_pos hsx_pos hsy_pos
            · have hsx_neg : sx < 0 := by rw [hsx_def]; simp [show ¬ x.toNat < 2 ^ 255 by omega]; omega
              have hsy_neg : sy < 0 := by rw [hsy_def]; simp [show ¬ y.toNat < 2 ^ 255 by omega]; omega
              exact Int.mul_pos_of_neg_of_neg hsx_neg hsy_neg
          have hsign1 : (sx * sy).sign = 1 := Int.sign_eq_one_of_pos hprod_pos
          rw [hsign1, Int.one_mul, hq_nat]
          have hlt256 : sx.natAbs / sy.natAbs < 2 ^ 256 := by omega
          have hmod : ((sx.natAbs / sy.natAbs : Nat) : Int) % ((2 ^ 256 : Nat) : Int) =
              ((sx.natAbs / sy.natAbs : Nat) : Int) := Int.emod_eq_of_lt (by omega) (by omega)
          rw [hmod]
          omega
        · have hdiff : ¬ ((x >>> 255) ^^^ (y >>> 255) = 0) := by
            intro h; exact hsame_pos (hsign_iff.mp h)
          simp only [hdiff, ↓reduceIte]
          have hprod_neg : sx * sy < 0 := by
            by_cases h1 : x.toNat < 2 ^ 255
            · have h2 : ¬ y.toNat < 2 ^ 255 := by omega
              have hsx_pos : sx > 0 := by rw [hsx_def] at *; simp [h1] at *; omega
              have hsy_neg : sy < 0 := by rw [hsy_def]; simp [h2]; omega
              exact Int.mul_neg_of_pos_of_neg hsx_pos hsy_neg
            · have h2 : y.toNat < 2 ^ 255 := by omega
              have hsx_neg : sx < 0 := by rw [hsx_def]; simp [h1]; omega
              have hsy_pos : sy > 0 := by rw [hsy_def] at *; simp [h2] at *; omega
              exact Int.mul_neg_of_neg_of_pos hsx_neg hsy_pos
          have hsign_m1 : (sx * sy).sign = -1 := Int.sign_eq_neg_one_of_neg hprod_neg
          rw [hsign_m1, BitVec.toNat_sub]
          have hq_pos : 0 < q.toNat := by omega
          have hq_lt256 : q.toNat < 2 ^ 256 := q.isLt
          have h0 : (0 : U256).toNat = 0 := rfl
          have hsub_nat : (2 ^ 256 - q.toNat + (0 : U256).toNat) % 2 ^ 256 = 2 ^ 256 - q.toNat := by
            rw [h0, Nat.add_zero]
            exact Nat.mod_eq_of_lt (by omega)
          rw [hsub_nat, hq_nat]
          have hneg_mod : ((-1 : Int) * ((sx.natAbs / sy.natAbs : Nat) : Int)) % ((2 ^ 256 : Nat) : Int) =
              ((2 ^ 256 : Nat) : Int) - ((sx.natAbs / sy.natAbs : Nat) : Int) := by
            have h1 : (-1 : Int) * ↑(sx.natAbs / sy.natAbs) =
                (((2 ^ 256 : Nat) : Int) - ↑(sx.natAbs / sy.natAbs)) + (-1) * ((2 ^ 256 : Nat) : Int) := by omega
            rw [h1, Int.add_mul_emod_self_right]
            exact Int.emod_eq_of_lt (by omega) (by omega)
          rw [hneg_mod]
          omega

/-- Zean-lifted `verified_ops.sdivFromUnsignedQuotient` composed with unsigned
    quotient `EthLib.Execution.Evm.div |x| |y|` equals `EthLib.Execution.Evm.sdiv x y`
    across ALL `2^512` `(x, y)` pairs (including `y = 0` and `-2^255 / -1`). -/
theorem sdiv_sign_apply_eq_ethlib_sdiv (state after : State) (aPtr bPtr qPtr outPtr : Value)
    (x y : U256)
    (hvalid : state.valid = true)
    (ht_a : aPtr.hasType (.pointer false false u256Ty) = true)
    (ht_b : bPtr.hasType (.pointer false false u256Ty) = true)
    (ht_q : qPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hload_a : Memory.load state aPtr = .ok (u256Val x))
    (hload_b : Memory.load state bPtr = .ok (u256Val y))
    (hload_q : Memory.load state qPtr = .ok (u256Val
      (EthLib.Execution.Evm.div
        (GuillotineVerify.Arithmetic.absTwoComp x)
        (GuillotineVerify.Arithmetic.absTwoComp y))))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.sdiv x y)) = .ok after) :
    GuillotineZean.Word256Ops.Generated.fn_sdiv_sign_apply.run [aPtr, bPtr, qPtr, outPtr] state =
      (.ok (.scalar .unit), after) ∧
    after.valid = true ∧
    Memory.load after outPtr = .ok (u256Val (EthLib.Execution.Evm.sdiv x y)) := by
  rw [← sdivFromUnsignedQuotient_eq_ethlib_sdiv x y] at hstore ⊢
  exact GuillotineZean.Word256Ops.sdiv_sign_apply_correct state after aPtr bPtr qPtr outPtr x y _
    hvalid ht_a ht_b ht_q ht_out hload_a hload_b hload_q hstore

theorem smodFromUnsignedRem_eq_ethlib_smod (x y : U256) :
    GuillotineVerify.Arithmetic.smodFromUnsignedRem x
      (EthLib.Execution.Evm.mod
        (GuillotineVerify.Arithmetic.absTwoComp x)
        (GuillotineVerify.Arithmetic.absTwoComp y)) =
      EthLib.Execution.Evm.smod x y := by
  have hx := x.isLt
  have hy := y.isLt
  have hax := absTwoComp_toNat_eq_natAbs x
  have hay := absTwoComp_toNat_eq_natAbs y
  have hneg_apply : ∀ (u : U256),
      GuillotineVerify.Arithmetic.smodFromUnsignedRem x u =
        if (x >>> 255 = 0) then u else 0 - u := by
    intro u
    unfold GuillotineVerify.Arithmetic.smodFromUnsignedRem
    exact sign_mask_apply (x >>> 255) u (msb_bit_cases x)
  unfold EthLib.Execution.Evm.smod EthLib.Execution.Evm.mod
  dsimp only
  let sx := U256.toSigned x
  let sy := U256.toSigned y
  change GuillotineVerify.Arithmetic.smodFromUnsignedRem x
      (if GuillotineVerify.Arithmetic.absTwoComp y = 0 then 0
       else BitVec.ofNat 256 ((GuillotineVerify.Arithmetic.absTwoComp x).toNat % (GuillotineVerify.Arithmetic.absTwoComp y).toNat)) =
    if sy = 0 then 0
    else U256.fromSigned (sx.sign * (sx.natAbs % sy.natAbs : Nat))
  have hsx_def : sx = if x.toNat < 2 ^ 255 then (x.toNat : Int) else (x.toNat : Int) - 2 ^ 256 := rfl
  have hsy_def : sy = if y.toNat < 2 ^ 255 then (y.toNat : Int) else (y.toNat : Int) - 2 ^ 256 := rfl
  by_cases hy0 : y = 0
  · subst hy0
    have hsy0 : sy = 0 := by simp [hsy_def]
    have hay0 : GuillotineVerify.Arithmetic.absTwoComp 0 = 0 := by decide
    simp only [hsy0, hay0, ↓reduceIte]
    rw [hneg_apply 0]
    split <;> rfl
  · have hy_ne : y.toNat ≠ 0 := by intro h; exact hy0 (BitVec.eq_of_toNat_eq h)
    have hsy_ne : sy ≠ 0 := by rw [hsy_def]; split <;> omega
    have hay_ne : GuillotineVerify.Arithmetic.absTwoComp y ≠ 0 := by
      intro h
      have h0 : (GuillotineVerify.Arithmetic.absTwoComp y).toNat = 0 := by rw [h]; rfl
      rw [hay] at h0
      omega
    simp only [hsy_ne, hay_ne, ↓reduceIte]
    let r : U256 := BitVec.ofNat 256
      ((GuillotineVerify.Arithmetic.absTwoComp x).toNat % (GuillotineVerify.Arithmetic.absTwoComp y).toNat)
    change GuillotineVerify.Arithmetic.smodFromUnsignedRem x r = _
    have hr_nat : r.toNat = sx.natAbs % sy.natAbs := by
      simp only [r, BitVec.toNat_ofNat, hax, hay]
      have hr_lt : sx.natAbs % sy.natAbs < 2 ^ 256 := by
        have hle : sx.natAbs % sy.natAbs ≤ sx.natAbs := Nat.mod_le _ _
        have hax_lt : sx.natAbs ≤ 2 ^ 255 := by rw [hsx_def]; split <;> omega
        omega
      exact Nat.mod_eq_of_lt hr_lt
    have hr_le : r.toNat ≤ 2 ^ 255 := by
      rw [hr_nat]
      have hle : sx.natAbs % sy.natAbs ≤ sx.natAbs := Nat.mod_le _ _
      have hax_lt : sx.natAbs ≤ 2 ^ 255 := by rw [hsx_def]; split <;> omega
      omega
    rw [hneg_apply r]
    have hx_bit : (x >>> 255 = 0) ↔ x.toNat < 2 ^ 255 := by
      have hbit : (x >>> 255).toNat = if x.toNat < 2 ^ 255 then 0 else 1 := by
        rw [BitVec.toNat_ushiftRight]; split <;> omega
      constructor
      · intro h
        have h0 : (x >>> 255).toNat = 0 := by rw [h]; rfl
        rw [hbit] at h0; split at h0 <;> omega
      · intro h
        apply BitVec.eq_of_toNat_eq
        rw [hbit]; simp [h]
    apply BitVec.eq_of_toNat_eq
    unfold U256.fromSigned
    rw [BitVec.toNat_ofInt]
    by_cases hr0 : sx.natAbs % sy.natAbs = 0
    · have hr_zero : r = 0 := BitVec.eq_of_toNat_eq (by rw [hr_nat, hr0]; rfl)
      rw [hr_zero]; split <;> simp [hr0]
    · have hsx_ne : sx ≠ 0 := by intro h; rw [h] at hr0; simp at hr0
      by_cases hx_pos : x.toNat < 2 ^ 255
      · have h0 : x >>> 255 = 0 := hx_bit.mpr hx_pos
        simp only [h0, ↓reduceIte]
        have hsx_gt : sx > 0 := by rw [hsx_def] at *; simp [hx_pos] at *; omega
        rw [Int.sign_eq_one_of_pos hsx_gt, Int.one_mul, hr_nat]
        have hmod : ((sx.natAbs % sy.natAbs : Nat) : Int) % ((2 ^ 256 : Nat) : Int) =
            ((sx.natAbs % sy.natAbs : Nat) : Int) := Int.emod_eq_of_lt (by omega) (by omega)
        rw [hmod]; omega
      · have h1 : ¬ (x >>> 255 = 0) := by intro h; exact hx_pos (hx_bit.mp h)
        simp only [h1, ↓reduceIte]
        have hsx_neg : sx < 0 := by rw [hsx_def]; simp [hx_pos]; omega
        rw [Int.sign_eq_neg_one_of_neg hsx_neg, BitVec.toNat_sub]
        have hr_pos : 0 < r.toNat := by omega
        have hr_lt256 : r.toNat < 2 ^ 256 := r.isLt
        have h0 : (0 : U256).toNat = 0 := rfl
        have hsub_nat : (2 ^ 256 - r.toNat + (0 : U256).toNat) % 2 ^ 256 = 2 ^ 256 - r.toNat := by
          rw [h0, Nat.add_zero]
          exact Nat.mod_eq_of_lt (by omega)
        rw [hsub_nat, hr_nat]
        have hneg_mod : ((-1 : Int) * ((sx.natAbs % sy.natAbs : Nat) : Int)) % ((2 ^ 256 : Nat) : Int) =
            ((2 ^ 256 : Nat) : Int) - ((sx.natAbs % sy.natAbs : Nat) : Int) := by
          have h1' : (-1 : Int) * ↑(sx.natAbs % sy.natAbs) =
              (((2 ^ 256 : Nat) : Int) - ↑(sx.natAbs % sy.natAbs)) + (-1) * ((2 ^ 256 : Nat) : Int) := by omega
          rw [h1', Int.add_mul_emod_self_right]
          exact Int.emod_eq_of_lt (by omega) (by omega)
        rw [hneg_mod]; omega

/-- Zean-lifted `verified_ops.smodFromUnsignedRem` composed with unsigned
    remainder `EthLib.Execution.Evm.mod |x| |y|` equals `EthLib.Execution.Evm.smod x y`
    across ALL `2^512` `(x, y)` pairs. -/
theorem smod_sign_apply_eq_ethlib_smod (state after : State) (aPtr rPtr outPtr : Value)
    (x y : U256)
    (hvalid : state.valid = true)
    (ht_a : aPtr.hasType (.pointer false false u256Ty) = true)
    (ht_r : rPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hload_a : Memory.load state aPtr = .ok (u256Val x))
    (hload_r : Memory.load state rPtr = .ok (u256Val
      (EthLib.Execution.Evm.mod
        (GuillotineVerify.Arithmetic.absTwoComp x)
        (GuillotineVerify.Arithmetic.absTwoComp y))))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.smod x y)) = .ok after) :
    GuillotineZean.Word256Ops.Generated.fn_smod_sign_apply.run [aPtr, rPtr, outPtr] state =
      (.ok (.scalar .unit), after) ∧
    after.valid = true ∧
    Memory.load after outPtr = .ok (u256Val (EthLib.Execution.Evm.smod x y)) := by
  rw [← smodFromUnsignedRem_eq_ethlib_smod x y] at hstore ⊢
  exact GuillotineZean.Word256Ops.smod_sign_apply_correct state after aPtr rPtr outPtr x _
    hvalid ht_a ht_r ht_out hload_a hload_r hstore

/-! ## 3. In-Place Fused Stack Kernels vs `EthLib.Execution.Evm` -/

/-- Zean-lifted `verified_ops.stackPushAddTop` writes `EthLib.Execution.Evm.add imm top`. -/
theorem stack_push_add_eq_ethlib (state after : State) (topPtr immPtr : Value) (top imm : U256)
    (hvalid : state.valid = true)
    (ht_top : topPtr.hasType (.pointer true false u256Ty) = true)
    (ht_imm : immPtr.hasType (.pointer false false u256Ty) = true)
    (hload_imm : Memory.load state immPtr = .ok (u256Val imm))
    (hload_top : Memory.load state topPtr = .ok (u256Val top))
    (hstore : Memory.store state topPtr (u256Val (EthLib.Execution.Evm.add imm top)) = .ok after) :
    GuillotineZean.StackOps.Generated.fn_stack_push_add_top.run [topPtr, immPtr] state =
      (.ok (.scalar .unit), after) ∧
    after.valid = true ∧
    Memory.load after topPtr = .ok (u256Val (EthLib.Execution.Evm.add imm top)) :=
  GuillotineZean.StackOps.stack_push_add_top_correct state after topPtr immPtr top imm
    hvalid ht_top ht_imm hload_imm hload_top hstore

/-- Zean-lifted `verified_ops.stackPushSubTop` writes `EthLib.Execution.Evm.sub imm top`. -/
theorem stack_push_sub_eq_ethlib (state after : State) (topPtr immPtr : Value) (top imm : U256)
    (hvalid : state.valid = true)
    (ht_top : topPtr.hasType (.pointer true false u256Ty) = true)
    (ht_imm : immPtr.hasType (.pointer false false u256Ty) = true)
    (hload_imm : Memory.load state immPtr = .ok (u256Val imm))
    (hload_top : Memory.load state topPtr = .ok (u256Val top))
    (hstore : Memory.store state topPtr (u256Val (EthLib.Execution.Evm.sub imm top)) = .ok after) :
    GuillotineZean.StackOps.Generated.fn_stack_push_sub_top.run [topPtr, immPtr] state =
      (.ok (.scalar .unit), after) ∧
    after.valid = true ∧
    Memory.load after topPtr = .ok (u256Val (EthLib.Execution.Evm.sub imm top)) :=
  GuillotineZean.StackOps.stack_push_sub_top_correct state after topPtr immPtr top imm
    hvalid ht_top ht_imm hload_imm hload_top hstore

/-- Zean-lifted `verified_ops.stackPushMulTop` writes `EthLib.Execution.Evm.mul imm top`. -/
theorem stack_push_mul_eq_ethlib (state after : State) (topPtr immPtr : Value) (top imm : U256)
    (hvalid : state.valid = true)
    (ht_top : topPtr.hasType (.pointer true false u256Ty) = true)
    (ht_imm : immPtr.hasType (.pointer false false u256Ty) = true)
    (hload_imm : Memory.load state immPtr = .ok (u256Val imm))
    (hload_top : Memory.load state topPtr = .ok (u256Val top))
    (hstore : Memory.store state topPtr (u256Val (EthLib.Execution.Evm.mul imm top)) = .ok after) :
    GuillotineZean.StackOps.Generated.fn_stack_push_mul_top.run [topPtr, immPtr] state =
      (.ok (.scalar .unit), after) ∧
    after.valid = true ∧
    Memory.load after topPtr = .ok (u256Val (EthLib.Execution.Evm.mul imm top)) :=
  GuillotineZean.StackOps.stack_push_mul_top_correct state after topPtr immPtr top imm
    hvalid ht_top ht_imm hload_imm hload_top hstore

/-- Zean-lifted `verified_ops.stackPushAndTop` writes `EthLib.Execution.Evm.bitwiseAnd imm top`. -/
theorem stack_push_and_eq_ethlib (state after : State) (topPtr immPtr : Value) (top imm : U256)
    (hvalid : state.valid = true)
    (ht_top : topPtr.hasType (.pointer true false u256Ty) = true)
    (ht_imm : immPtr.hasType (.pointer false false u256Ty) = true)
    (hload_imm : Memory.load state immPtr = .ok (u256Val imm))
    (hload_top : Memory.load state topPtr = .ok (u256Val top))
    (hstore : Memory.store state topPtr (u256Val (EthLib.Execution.Evm.bitwiseAnd imm top)) = .ok after) :
    GuillotineZean.StackOps.Generated.fn_stack_push_and_top.run [topPtr, immPtr] state =
      (.ok (.scalar .unit), after) ∧
    after.valid = true ∧
    Memory.load after topPtr = .ok (u256Val (EthLib.Execution.Evm.bitwiseAnd imm top)) :=
  GuillotineZean.StackOps.stack_push_and_top_correct state after topPtr immPtr top imm
    hvalid ht_top ht_imm hload_imm hload_top hstore

/-- Zean-lifted `verified_ops.stackPushXorTop` writes `EthLib.Execution.Evm.bitwiseXor imm top`. -/
theorem stack_push_xor_eq_ethlib (state after : State) (topPtr immPtr : Value) (top imm : U256)
    (hvalid : state.valid = true)
    (ht_top : topPtr.hasType (.pointer true false u256Ty) = true)
    (ht_imm : immPtr.hasType (.pointer false false u256Ty) = true)
    (hload_imm : Memory.load state immPtr = .ok (u256Val imm))
    (hload_top : Memory.load state topPtr = .ok (u256Val top))
    (hstore : Memory.store state topPtr (u256Val (EthLib.Execution.Evm.bitwiseXor imm top)) = .ok after) :
    GuillotineZean.StackOps.Generated.fn_stack_push_xor_top.run [topPtr, immPtr] state =
      (.ok (.scalar .unit), after) ∧
    after.valid = true ∧
    Memory.load after topPtr = .ok (u256Val (EthLib.Execution.Evm.bitwiseXor imm top)) :=
  GuillotineZean.StackOps.stack_push_xor_top_correct state after topPtr immPtr top imm
    hvalid ht_top ht_imm hload_imm hload_top hstore

/-! ## 4. Bytecode JUMPDEST Scanner Loop vs `EthLib.Execution.Evm.validJumpDestinations` -/

set_option maxRecDepth 8192 in
private theorem decode_step_all_bytes :
    (List.range 256).all (fun v =>
      (match EthLib.Execution.Evm.Op.decode (UInt8.ofNat v) with
        | some (.push n) => n.val + 1
        | _ => 1) ==
      (if 96 ≤ v ∧ v ≤ 127 then (v - 96) + 2 else 1)) = true := by
  decide +kernel

private theorem nextOpcode_eq (code : ByteArray) (pc : Nat) :
    EthLib.Execution.Evm.nextOpcode code pc =
      if 96 ≤ (byteAt code pc).toNat ∧ (byteAt code pc).toNat ≤ 127 then
        pc + (((byteAt code pc).toNat - 96) + 2)
      else pc + 1 := by
  have hmem : (byteAt code pc).toNat ∈ List.range 256 :=
    List.mem_range.mpr (byteAt code pc).toBitVec.isLt
  have hbeq := List.all_eq_true.mp decode_step_all_bytes (byteAt code pc).toNat hmem
  have hstep := beq_iff_eq.mp hbeq
  have hb_eq : UInt8.ofNat (byteAt code pc).toNat = byteAt code pc := by
    apply UInt8.eq_of_toBitVec_eq
    apply BitVec.eq_of_toNat_eq
    simp
  rw [hb_eq] at hstep
  unfold EthLib.Execution.Evm.nextOpcode
  cases hdec : EthLib.Execution.Evm.Op.decode (byteAt code pc) with
  | none =>
    rw [hdec] at hstep
    dsimp only at hstep ⊢
    by_cases h60 : 96 ≤ (byteAt code pc).toNat ∧ (byteAt code pc).toNat ≤ 127
    · simp only [h60, and_self, ↓reduceIte] at hstep ⊢; omega
    · simp only [h60, ↓reduceIte] at hstep ⊢
  | some op =>
    rw [hdec] at hstep
    cases op with
    | push n =>
      dsimp only at hstep ⊢
      rw [Nat.add_assoc, hstep]
      split <;> rfl
    | _ =>
      dsimp only at hstep ⊢
      by_cases h60 : 96 ≤ (byteAt code pc).toNat ∧ (byteAt code pc).toNat ≤ 127
      · simp only [h60, and_self, ↓reduceIte] at hstep ⊢; omega
      · simp only [h60, ↓reduceIte] at hstep ⊢

private theorem markJumpDestsFrom_get_lt (code : ByteArray) (fuel pc target : Nat)
    (flags : Vector Bool code.size) (ht : target < code.size) (hlt : target < pc) :
    (EthLib.Execution.Evm.markJumpDestsFrom code fuel pc flags)[target] = flags[target] := by
  induction fuel generalizing pc flags with
  | zero => rfl
  | succ f ih =>
    unfold EthLib.Execution.Evm.markJumpDestsFrom
    split
    · next hpc =>
      have hnext : pc < EthLib.Execution.Evm.nextOpcode code pc := by
        rw [nextOpcode_eq]; split <;> omega
      rw [ih (EthLib.Execution.Evm.nextOpcode code pc) _ (by omega)]
      split
      · rw [Vector.getElem_set_ne hpc ht (by omega)]
      · rfl
    · rfl

private theorem markJumpDestsFrom_eq_validJumpdestFrom (code : ByteArray)
    (fuel pc target : Nat) (flags : Vector Bool code.size)
    (ht : target < code.size)
    (hfuel : code.size - pc ≤ fuel)
    (hinit : ∀ i (hi : i < code.size), pc ≤ i → flags[i] = false) :
    (EthLib.Execution.Evm.markJumpDestsFrom code fuel pc flags)[target] =
      if pc ≤ target then
        GuillotineZean.BytecodeJumpdest.validJumpdestFrom
          (fun i => BitVec.ofNat 8 (byteAt code i).toNat) code.size target pc
      else flags[target] := by
  induction fuel generalizing pc flags with
  | zero =>
    have hge : ¬ (pc < code.size) := by omega
    unfold EthLib.Execution.Evm.markJumpDestsFrom
    split
    · next hle => omega
    · rfl
  | succ f ih =>
    by_cases hle : pc ≤ target
    · simp only [hle, ↓reduceIte]
      have hpc : pc < code.size := by omega
      unfold EthLib.Execution.Evm.markJumpDestsFrom
      simp only [hpc, ↓reduceDIte]
      have hnext_eq := nextOpcode_eq code pc
      have hnext_gt : pc < EthLib.Execution.Evm.nextOpcode code pc := by
        rw [hnext_eq]; split <;> omega
      by_cases hhit : pc = target
      · subst hhit
        rw [GuillotineZean.BytecodeJumpdest.validJumpdestFrom]
        simp only [hpc, ↓reduceDIte, ↓reduceIte]
        rw [markJumpDestsFrom_get_lt code f _ pc _ ht hnext_gt]
        have hbv : (BitVec.ofNat 8 (byteAt code pc).toNat).toNat = (byteAt code pc).toNat := by
          rw [BitVec.toNat_ofNat]
          exact Nat.mod_eq_of_lt (byteAt code pc).toBitVec.isLt
        rw [hbv]
        by_cases hjd : byteAt code pc = EthLib.Execution.Evm.JUMPDEST
        · simp [hjd, EthLib.Execution.Evm.JUMPDEST]
        · have h91 : (byteAt code pc).toNat ≠ 91 := by
            intro h
            apply hjd
            apply UInt8.eq_of_toBitVec_eq
            apply BitVec.eq_of_toNat_eq
            exact h
          simp [hjd, h91, hinit pc ht (Nat.le_refl pc)]
      · -- pc < target
        rw [GuillotineZean.BytecodeJumpdest.validJumpdestFrom]
        simp only [hpc, ↓reduceDIte, hhit, ↓reduceIte]
        have hbv : (BitVec.ofNat 8 (byteAt code pc).toNat).toNat = (byteAt code pc).toNat := by
          rw [BitVec.toNat_ofNat]
          exact Nat.mod_eq_of_lt (byteAt code pc).toBitVec.isLt
        rw [hbv]
        let flags' := if byteAt code pc = EthLib.Execution.Evm.JUMPDEST then flags.set pc true hpc else flags
        have hinit' : ∀ i (hi : i < code.size), EthLib.Execution.Evm.nextOpcode code pc ≤ i → flags'[i] = false := by
          intro i hi hge_i
          have hne_i : pc ≠ i := by omega
          dsimp only [flags']
          split
          · rw [Vector.getElem_set_ne hpc hi hne_i]
            exact hinit i hi (by omega)
          · exact hinit i hi (by omega)
        have hrec := ih (EthLib.Execution.Evm.nextOpcode code pc) flags' (by omega) hinit'
        rw [hrec]
        by_cases hpush : 96 ≤ (byteAt code pc).toNat ∧ (byteAt code pc).toNat ≤ 127
        · simp only [hpush, and_self, ↓reduceIte] at hnext_eq ⊢
          rw [hnext_eq]
          by_cases htrunc : (byteAt code pc).toNat - 96 + 2 > code.size - pc
          · simp only [htrunc, ↓reduceIte]
            have hnot_le : ¬ (pc + ((byteAt code pc).toNat - 96 + 2) ≤ target) := by omega
            simp only [hnot_le, ↓reduceIte]
            dsimp only [flags']
            split
            · rw [Vector.getElem_set_ne hpc ht hhit]
              exact hinit target ht (by omega)
            · exact hinit target ht (by omega)
          · simp only [htrunc, ↓reduceIte]
            by_cases hskip : pc + ((byteAt code pc).toNat - 96 + 2) ≤ target
            · simp only [hskip, ↓reduceIte]
            · simp only [hskip, ↓reduceIte]
              -- `pc < target < nextOpcode`: `target` is inside PUSH immediate bytes!
              -- Both `flags'[target]` and `validJumpdestFrom ... (pc + step)` are `false`!
              have hflags_f : flags'[target] = false := by
                dsimp only [flags']
                split
                · rw [Vector.getElem_set_ne hpc ht hhit]; exact hinit target ht (by omega)
                · exact hinit target ht (by omega)
              have hspec_f : GuillotineZean.BytecodeJumpdest.validJumpdestFrom
                  (fun i => BitVec.ofNat 8 (byteAt code i).toNat) code.size target
                  (pc + ((byteAt code pc).toNat - 96 + 2)) = false := by
                -- Since `target < pc'`, the scanner only moves forward so it never hits `target`.
                suffices ∀ (p : Nat), target < p →
                    GuillotineZean.BytecodeJumpdest.validJumpdestFrom
                      (fun i => BitVec.ofNat 8 (byteAt code i).toNat) code.size target p = false from
                  this _ (by omega)
                intro p hp
                induction hrem : code.size - p using Nat.strongRecOn generalizing p with
                | ind n ih2 =>
                  rw [GuillotineZean.BytecodeJumpdest.validJumpdestFrom]
                  split
                  · next hplt =>
                    have hne : p ≠ target := by omega
                    simp only [hne, ↓reduceIte]
                    split
                    · split
                      · rfl
                      · exact ih2 (code.size - (p + (((BitVec.ofNat 8 (byteAt code p).toNat).toNat - 96) + 2)))
                          (by omega) _ (by omega) rfl
                    · exact ih2 (code.size - (p + 1)) (by omega) _ (by omega) rfl
                  · rfl
              rw [hflags_f, hspec_f]
        · simp only [hpush, ↓reduceIte] at hnext_eq ⊢
          rw [hnext_eq]
          have hstep_le : pc + 1 ≤ target := by omega
          simp only [hstep_le, ↓reduceIte]
    · simp only [hle, ↓reduceIte]
      exact markJumpDestsFrom_get_lt code (f + 1) pc target flags ht (by omega)

/-- Exact equivalence between Guillotine's JUMPDEST scan specification and
    `EthLib.Execution.Evm.isValidJumpDest (EthLib.Execution.Evm.validJumpDestinations code) target`
    across ALL EVM bytecodes `code : ByteArray` and ALL targets `target : Nat`. -/
theorem validJumpdestSpec_eq_ethlib (code : ByteArray) (target : Nat) :
    GuillotineZean.BytecodeJumpdest.validJumpdestSpec
      (fun i => BitVec.ofNat 8 (byteAt code i).toNat) code.size target =
      EthLib.Execution.Evm.isValidJumpDest (EthLib.Execution.Evm.validJumpDestinations code) target := by
  unfold GuillotineZean.BytecodeJumpdest.validJumpdestSpec
    EthLib.Execution.Evm.isValidJumpDest EthLib.Execution.Evm.validJumpDestinations
  by_cases hge : target ≥ code.size
  · simp only [hge, ↓reduceIte]
    have hget : (EthLib.Execution.Evm.markJumpDestsFrom code code.size 0
        (Vector.replicate code.size false)).toArray.getD target false = false := by
      simp [Array.getD]
      intro hlt
      omega
    exact hget.symm
  · have ht : target < code.size := by omega
    simp only [hge, ↓reduceIte]
    have hget : (EthLib.Execution.Evm.markJumpDestsFrom code code.size 0
        (Vector.replicate code.size false)).toArray.getD target false =
        (EthLib.Execution.Evm.markJumpDestsFrom code code.size 0
          (Vector.replicate code.size false))[target] := by
      simp [Array.getD, ht]
    rw [hget]
    have hmain := markJumpDestsFrom_eq_validJumpdestFrom code code.size 0 target
      (Vector.replicate code.size false) ht (by omega) (fun i hi _ => by simp)
    simp only [Nat.zero_le, ↓reduceIte] at hmain
    exact hmain.symm

/-- Direct Zean Zig AIR proof: `verified_ops.isValidJumpdestBytes` is memory-safe,
    read-only on the caller heap, and returns
    `EthLib.Execution.Evm.isValidJumpDest (EthLib.Execution.Evm.validJumpDestinations code) target`
    for ALL bytecodes `code : ByteArray`, ALL targets, and EVERY finite fuel budget. -/
theorem is_valid_jumpdest_bytes_eq_ethlib
    (initial : State) (address : Address) (code : ByteArray) (target : Nat)
    (valid : initial.valid = true)
    (cap : ReadView.Represents initial
      (GuillotineZean.BytecodeJumpdest.codeView address code.size)
      (fun i => GuillotineZean.BytecodeJumpdest.byteVal (BitVec.ofNat 8 (byteAt code i).toNat)))
    (hlen : code.size < Memory.addressLimit) (htarget : target < Memory.addressLimit)
    (fuel : Nat) :
    MemoryAir.Verify.Observes
      (fun result after =>
        result = .scalar (.bool (EthLib.Execution.Evm.isValidJumpDest
          (EthLib.Execution.Evm.validJumpDestinations code) target)) ∧
        after.valid = true ∧ after.heap = initial.heap)
      (GuillotineZean.BytecodeJumpdest.Exhausted initial)
      (GuillotineZean.BytecodeJumpdest.Generated.fn_is_valid_jumpdest_bytes.runFuel fuel
        (GuillotineZean.BytecodeJumpdest.arguments address code.size target) initial) := by
  have hsafe := GuillotineZean.BytecodeJumpdest.is_valid_jumpdest_bytes_safe
    initial address code.size target (fun i => BitVec.ofNat 8 (byteAt code i).toNat)
    valid cap hlen htarget fuel
  have hspec := validJumpdestSpec_eq_ethlib code target
  have hpred : GuillotineZean.BytecodeJumpdest.Completed initial
      (fun i => BitVec.ofNat 8 (byteAt code i).toNat) code.size target =
      (fun result after =>
        result = .scalar (.bool (EthLib.Execution.Evm.isValidJumpDest
          (EthLib.Execution.Evm.validJumpDestinations code) target)) ∧
        after.valid = true ∧ after.heap = initial.heap) := by
    funext result after
    dsimp only [GuillotineZean.BytecodeJumpdest.Completed]
    rw [hspec]
  rwa [hpred] at hsafe

end GuillotineEthLib.CoreOps
