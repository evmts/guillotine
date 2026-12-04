/-
  GuillotineEthLib.StepMemHelpers

  Verified `MemoryCallMachine.Steps` contracts (under `ResourcePolicy.reuse`)
  for the four memory-manipulation helpers in `GuillotineZean.EvmStep.Generated.functions`:
    - `FunctionId.fn_chargeGasAndGrowMem` (id 17)
    - `FunctionId.fn_storeBeWord`         (id 18)
    - `FunctionId.fn_memmoveBytes`        (id 19)
    - `FunctionId.fn_copyFromBufZeroPadded` (id 22)

  Also exports pure EthLib memory-gas & byte-array lemmas (`extendMemory_single`,
  `extendMemory_pair_max`, `byteAt_memoryExtend`, `byteAt_memoryWrite`,
  `byteAt_memoryReadBytes`, `byteAt_bufferRead`, `byteAt_wordBytes`) and
  reusable `MemoryCallMachine` scalar/argument helpers for `StepMemData` and `StepRefinement`.
-/
import GuillotineEthLib.StepStack
import GuillotineEthLib.StepCtrl
import GuillotineEthLib.StepPureOpsA

namespace GuillotineEthLib.StepMemHelpers

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryCallMachine
open Compiler.ZigAir.Memory.ByteArray
open GuillotineZean.EvmStep
open GuillotineZean.EvmStep.Generated
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepArithCmp
open GuillotineEthLib.StepPureOpsA
open GuillotineEthLib.StepStackCtrl
open GuillotineEthLib.StepStack
open GuillotineEthLib.StepCtrl
open EthLib.Base (U256 byteAt natToBytes)
open EthLib.Execution.Evm

set_option maxHeartbeats 3200000
set_option maxRecDepth 4000

abbrev memPtrTy : Ty := .pointer true true u8Ty
abbrev roBytePtrTy : Ty := .pointer false true u8Ty

theorem prim_argument_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {idx : Nat} {v : Value} (hget : args[idx]? = some v) (_hv : v.valid = true) :
    (MemoryAir.Prim.argument idx).eval args env st = (.ok v, st) :=
  prim_arg_eval hget

theorem load_eq_of_lookup' {st1 st2 : State} {w m : Bool} {ty : Ty} {alloc off : Nat}
    (h : st2.heap.lookup alloc = st1.heap.lookup alloc) :
    Memory.load st2 (.pointer (.pointer w m ty) ⟨alloc, off⟩) =
    Memory.load st1 (.pointer (.pointer w m ty) ⟨alloc, off⟩) :=
  Memory.load_eq_of_lookup st1 st2 w m ty ⟨alloc, off⟩ h

/-! ## Additional `MemoryCallMachine` scalar & argument helpers -/

theorem prim_mul_nat_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {w a b : Nat}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false w a))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false w b))
    (hlt : a * b < 2 ^ w) :
    (MemoryAir.Prim.scalar (.arithmetic .mul .unchecked l r)).eval args env st =
      (.ok (.scalar (.int false w (a * b : Nat))), st) :=
  prim_arith_unchecked_eval hl hr (by simp [Scalar.Arithmetic.eval]) (by omega) (by exact_mod_cast hlt)

theorem prim_bitAnd_nat_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {w a b c : Nat}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false w a))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false w b))
    (hc : a &&& b = c) :
    (MemoryAir.Prim.scalar (.bitAnd l r)).eval args env st =
      (.ok (.scalar (.int false w (c : Nat))), st) := by
  apply prim_scalar_eval
  simp [Scalar.Prim.eval, hl, hr, hc, bind, Except.bind]

theorem u256_cast_from_u64_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {op : Scalar.Ref} {x : Nat}
    (hop : op.eval (MemoryAir.scalarEnv env) = .ok (.int false 64 x))
    (hlt : x < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 256) op)).eval args env st =
      (.ok (.scalar (.int false 256 (x : Nat))), st) :=
  prim_cast_nat_eval hop (by
    have : (2 : Nat) ^ 64 ≤ 2 ^ 256 := Nat.pow_le_pow_right (by decide) (by decide)
    omega)

theorem u64_cast_from_u256_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {op : Scalar.Ref} {x : Nat}
    (hop : op.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 x))
    (hlt : x < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) op)).eval args env st =
      (.ok (.scalar (.int false 64 (x : Nat))), st) :=
  prim_cast_nat_eval hop hlt

theorem prim_shr_nat_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {w sw a k c : Nat}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false w a))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false sw k))
    (hw : w ≠ 0) (hsw : sw = Scalar.shiftCountWidth w) (hk : k < w) (ha : a < 2 ^ w)
    (hc : a / 2 ^ k = c) :
    (MemoryAir.Prim.scalar (.shiftRight l r)).eval args env st =
      (.ok (.scalar (.int false w (c : Nat))), st) := by
  subst hc
  apply prim_scalar_eval
  have hshr : (a : Int) >>> k = ((a / 2 ^ k : Nat) : Int) := by
    rw [Int.shiftRight_eq_div_pow, ← Int.natCast_ediv]
  simp [Scalar.Prim.eval, hl, hr, hw, hsw, hk, bind, Except.bind, Int.toNat_natCast, hshr]

theorem prim_bitcast_u64_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {op : Scalar.Ref} {x : Nat}
    (hop : op.eval (MemoryAir.scalarEnv env) = .ok (.int false 64 x))
    (hx : x < 2 ^ 64) :
    (MemoryAir.Prim.scalar (.cast .bitcast (.int false 64) op)).eval args env st =
      (.ok (u64Val x), st) := by
  apply prim_scalar_eval
  have hnorm : Scalar.normalize false 64 (x : Int) = (x : Int) := by
    unfold Scalar.normalize
    have hpow : ((2 ^ 64 : Nat) : Int) = (2 : Int) ^ 64 := by simp
    exact Int.emod_eq_of_lt (Int.natCast_nonneg _) (by rw [← hpow]; exact_mod_cast hx)
  simp [Scalar.Prim.eval, hop, bind, Except.bind, Scalar.integer, hnorm, u64Val]

theorem u6_scalar_valid {n : Nat} (hn : n < 64) :
    (Scalar.Value.int false 6 n).valid = true :=
  scalar_valid_of_nat (w := 6) hn

theorem u256_scalar_valid_of_lt64 {n : Nat} (hn : n < 2 ^ 64) :
    (Scalar.Value.int false 256 n).valid = true :=
  scalar_valid_of_nat (w := 256) (by
    have : (2 : Nat) ^ 64 ≤ 2 ^ 256 := Nat.pow_le_pow_right (by decide) (by decide)
    omega)

theorem u256_val_hasType_of_lt64 {n : Nat} (hn : n < 2 ^ 64) :
    (Value.scalar (.int false 256 n)).hasType u256Ty = true := by
  simp [Value.hasType, Value.type, Scalar.Value.type, u256Ty, u256_scalar_valid_of_lt64 hn]

theorem mapM_eval3 {env : MemoryAir.Env} {r1 r2 r3 : MemoryAir.Ref} {v1 v2 v3 : Value}
    (h1 : r1.eval env = .ok v1) (h2 : r2.eval env = .ok v2) (h3 : r3.eval env = .ok v3) :
    [r1, r2, r3].mapM (fun r => r.eval env) = .ok [v1, v2, v3] := by
  simp [List.mapM_cons, List.mapM_nil, h1, h2, h3, bind, Except.bind, pure, Except.pure]

theorem mapM_eval5 {env : MemoryAir.Env} {r1 r2 r3 r4 r5 : MemoryAir.Ref} {v1 v2 v3 v4 v5 : Value}
    (h1 : r1.eval env = .ok v1) (h2 : r2.eval env = .ok v2) (h3 : r3.eval env = .ok v3)
    (h4 : r4.eval env = .ok v4) (h5 : r5.eval env = .ok v5) :
    [r1, r2, r3, r4, r5].mapM (fun r => r.eval env) = .ok [v1, v2, v3, v4, v5] := by
  simp [List.mapM_cons, List.mapM_nil, h1, h2, h3, h4, h5, bind, Except.bind, pure, Except.pure]

theorem mapM_eval6 {env : MemoryAir.Env} {r1 r2 r3 r4 r5 r6 : MemoryAir.Ref}
    {v1 v2 v3 v4 v5 v6 : Value}
    (h1 : r1.eval env = .ok v1) (h2 : r2.eval env = .ok v2) (h3 : r3.eval env = .ok v3)
    (h4 : r4.eval env = .ok v4) (h5 : r5.eval env = .ok v5) (h6 : r6.eval env = .ok v6) :
    [r1, r2, r3, r4, r5, r6].mapM (fun r => r.eval env) = .ok [v1, v2, v3, v4, v5, v6] := by
  simp [List.mapM_cons, List.mapM_nil, h1, h2, h3, h4, h5, h6, bind, Except.bind, pure, Except.pure]

theorem mapM_eval7 {env : MemoryAir.Env} {r1 r2 r3 r4 r5 r6 r7 : MemoryAir.Ref}
    {v1 v2 v3 v4 v5 v6 v7 : Value}
    (h1 : r1.eval env = .ok v1) (h2 : r2.eval env = .ok v2) (h3 : r3.eval env = .ok v3)
    (h4 : r4.eval env = .ok v4) (h5 : r5.eval env = .ok v5) (h6 : r6.eval env = .ok v6)
    (h7 : r7.eval env = .ok v7) :
    [r1, r2, r3, r4, r5, r6, r7].mapM (fun r => r.eval env) = .ok [v1, v2, v3, v4, v5, v6, v7] := by
  simp [List.mapM_cons, List.mapM_nil, h1, h2, h3, h4, h5, h6, h7, bind, Except.bind, pure, Except.pure]

/-! ## Pure EthLib memory-gas, rounding, and byte-array lemmas -/

theorem ceil32_eq_add31_div32_mul32 (n : Nat) :
    ceil32 n = ((n + 31) / 32) * 32 := by
  unfold ceil32 WORD_BYTES; split <;> omega

theorem ceil32_eq_bitand (n : Nat) (hn : n ≤ 0xFFFFFF) :
    (n + 31) &&& 4294967264 = ceil32 n := by
  rw [ceil32_eq_add31_div32_mul32]
  have hm : n + 31 < 2 ^ 32 := by omega
  apply Nat.eq_of_testBit_eq; intro i
  rw [Nat.testBit_and]
  have h32 : ((n + 31) / 32) * 32 = ((n + 31) / 32) <<< 5 := by
    rw [Nat.shiftLeft_eq]
  by_cases hi5 : i < 5
  · have hmask : (4294967264 : Nat).testBit i = false := by
      have : i = 0 ∨ i = 1 ∨ i = 2 ∨ i = 3 ∨ i = 4 := by omega
      rcases this with rfl | rfl | rfl | rfl | rfl <;> decide
    have hmul : (((n + 31) / 32) * 32).testBit i = false := by
      rw [h32, Nat.testBit_shiftLeft]
      have hnge : ¬ 5 ≤ i := by omega
      simp [hnge]
    rw [hmask, hmul, Bool.and_false]
  · by_cases hi32 : i < 32
    · have hmask : (4294967264 : Nat).testBit i = true := by
        have hpow : 4294967264 = (2 ^ 27 - 1) <<< 5 := by decide
        rw [hpow, Nat.testBit_shiftLeft]
        have hlt27 : i - 5 < 27 := by omega
        have hge5 : 5 ≤ i := by omega
        simp only [hge5, decide_true, Bool.true_and]
        rw [Nat.testBit_two_pow_sub_one]
        exact decide_eq_true hlt27
      have hmul : (((n + 31) / 32) * 32).testBit i = (n + 31).testBit i := by
        rw [h32, Nat.testBit_shiftLeft]
        have hge5 : 5 ≤ i := by omega
        simp only [hge5, decide_true, Bool.true_and]
        rw [show (n + 31) / 32 = (n + 31) >>> 5 by rw [Nat.shiftRight_eq_div_pow],
          Nat.testBit_shiftRight]
        congr 1; omega
      rw [hmask, Bool.and_true, hmul]
    · have hlt1 : n + 31 < 2 ^ i :=
        Nat.lt_of_lt_of_le hm (Nat.pow_le_pow_right (by decide) (by omega))
      have hlt2 : ((n + 31) / 32) * 32 < 2 ^ i :=
        Nat.lt_of_le_of_lt (Nat.div_mul_le_self _ _) hlt1
      rw [Nat.testBit_lt_two_pow hlt1, Nat.testBit_lt_two_pow hlt2, Bool.false_and]

theorem ceil32_mod32 (n : Nat) : ceil32 n % 32 = 0 := by
  rw [ceil32_eq_add31_div32_mul32]; omega

theorem ceil32_le_of_le_aligned {n cap : Nat} (hle : n ≤ cap) (hcap : cap % 32 = 0) :
    ceil32 n ≤ cap := by
  rw [ceil32_eq_add31_div32_mul32]; omega

theorem ceil32_of_aligned {n : Nat} (hn : n % 32 = 0) : ceil32 n = n := by
  unfold ceil32 WORD_BYTES; simp [hn]

theorem wordCount_eq_add31_div32 (n : Nat) : wordCount n = (n + 31) / 32 := by
  unfold wordCount WORD_BYTES
  rw [ceil32_eq_add31_div32_mul32]; omega

theorem memoryGasCost_eq_formula (n : Nat) :
    memoryGasCost n = ((n + 31) / 32) * 3 + (((n + 31) / 32) * ((n + 31) / 32)) / 512 := by
  dsimp only [memoryGasCost, GasCosts.MEMORY_PER_WORD]
  rw [wordCount_eq_add31_div32, Nat.pow_two]

theorem memoryGasCost_mono {a b : Nat} (h : a ≤ b) : memoryGasCost a ≤ memoryGasCost b := by
  rw [memoryGasCost_eq_formula, memoryGasCost_eq_formula]
  have hw : (a + 31) / 32 ≤ (b + 31) / 32 := Nat.div_le_div_right (by omega)
  have hmul : (a + 31) / 32 * ((a + 31) / 32) ≤ (b + 31) / 32 * ((b + 31) / 32) :=
    Nat.mul_le_mul hw hw
  have hdiv := Nat.div_le_div_right (c := 512) hmul
  omega

theorem memoryGasCost_lt64 {n : Nat} (hn : n ≤ 0xFFFFFF) :
    memoryGasCost n < 2 ^ 64 := by
  rw [memoryGasCost_eq_formula]
  have hw : (n + 31) / 32 ≤ 524288 := by omega
  have hsq : (n + 31) / 32 * ((n + 31) / 32) ≤ 524288 * 524288 := Nat.mul_le_mul hw hw
  have hdiv : (n + 31) / 32 * ((n + 31) / 32) / 512 ≤ 524288 * 524288 / 512 :=
    Nat.div_le_div_right hsq
  omega

theorem extendMemory_single {oldLen : Nat} (halign : oldLen % 32 = 0) (off sz : U256) :
    extendMemory oldLen [(off, sz)] =
      if sz = 0 then ⟨0, 0⟩
      else
        let newLen := ceil32 (off.toNat + sz.toNat)
        if newLen ≤ oldLen then ⟨0, 0⟩
        else ⟨memoryGasCost newLen - memoryGasCost oldLen, newLen - oldLen⟩ := by
  unfold extendMemory
  by_cases hsz : sz = 0
  · simp [hsz, extendMemory]
  · simp only [hsz, ↓reduceIte, ceil32_of_aligned halign]
    by_cases hle : ceil32 (off.toNat + sz.toNat) ≤ oldLen
    · simp [hle, extendMemory]
    · simp [hle, extendMemory]

theorem extendMemory_pair_max {oldLen : Nat} (halign : oldLen % 32 = 0)
    (dst src len : U256) (hlen : len ≠ 0) :
    extendMemory oldLen [(src, len), (dst, len)] =
      extendMemory oldLen [(if dst.toNat > src.toNat then dst else src, len)] := by
  rw [extendMemory_single halign]
  simp only [hlen, ↓reduceIte]
  change (if len = 0 then extendMemory oldLen [(dst, len)]
    else
      let beforeSize := ceil32 oldLen
      let afterSize := ceil32 (src.toNat + len.toNat)
      if afterSize ≤ beforeSize then extendMemory oldLen [(dst, len)]
      else
        let rest := extendMemory afterSize [(dst, len)]
        ⟨memoryGasCost afterSize - memoryGasCost beforeSize + rest.cost,
          afterSize - beforeSize + rest.expandBy⟩) = _
  simp only [hlen, ↓reduceIte, ceil32_of_aligned halign]
  let a := ceil32 (src.toNat + len.toNat)
  let b := ceil32 (dst.toNat + len.toNat)
  have hm_eq : ceil32 ((if dst.toNat > src.toNat then dst else src).toNat + len.toNat) = max a b := by
    by_cases hgt : dst.toNat > src.toNat
    · simp only [hgt, ↓reduceIte]
      have hle : a ≤ b := by
        simp only [a, b, ceil32_eq_add31_div32_mul32]
        exact Nat.mul_le_mul_right 32 (Nat.div_le_div_right (by omega))
      exact (Nat.max_eq_right hle).symm
    · simp only [hgt, ↓reduceIte]
      have hle : b ≤ a := by
        simp only [a, b, ceil32_eq_add31_div32_mul32]
        exact Nat.mul_le_mul_right 32 (Nat.div_le_div_right (by omega))
      exact (Nat.max_eq_left hle).symm
  rw [hm_eq]
  change (if a ≤ oldLen then extendMemory oldLen [(dst, len)]
    else
      let rest := extendMemory a [(dst, len)]
      ⟨memoryGasCost a - memoryGasCost oldLen + rest.cost, a - oldLen + rest.expandBy⟩) = _
  by_cases ha : a ≤ oldLen
  · simp only [ha, ↓reduceIte]
    rw [extendMemory_single halign]; simp only [hlen, ↓reduceIte]
    change (if b ≤ oldLen then ExtendMemory.mk 0 0 else ExtendMemory.mk (memoryGasCost b - memoryGasCost oldLen) (b - oldLen)) = _
    by_cases hb : b ≤ oldLen
    · have hm : max a b ≤ oldLen := Nat.max_le.mpr ⟨ha, hb⟩
      simp [hb, hm]
    · have hm : ¬ max a b ≤ oldLen := by omega
      have hmax : max a b = b := by omega
      simp [hb, hm, hmax]
  · simp only [ha, ↓reduceIte]
    have ha_align : a % 32 = 0 := ceil32_mod32 _
    rw [extendMemory_single ha_align]; simp only [hlen, ↓reduceIte]
    change (let rest := if b ≤ a then ExtendMemory.mk 0 0 else ExtendMemory.mk (memoryGasCost b - memoryGasCost a) (b - a)
      ExtendMemory.mk (memoryGasCost a - memoryGasCost oldLen + rest.cost) (a - oldLen + rest.expandBy)) = _
    by_cases hba : b ≤ a
    · have hmax : max a b = a := Nat.max_eq_left hba
      simp only [hba, ↓reduceIte, ha, hmax, Nat.add_zero]
    · have hnb : ¬ b ≤ oldLen := by omega
      have hmax : max a b = b := Nat.max_eq_right (by omega)
      have hc1 : memoryGasCost oldLen ≤ memoryGasCost a := memoryGasCost_mono (by omega)
      have hc2 : memoryGasCost a ≤ memoryGasCost b := memoryGasCost_mono (by omega)
      simp only [hba, ↓reduceIte, hnb, hmax]
      congr 1 <;> omega

theorem memoryExtend_size (mem : ByteArray) (n : Nat) :
    (memoryExtend mem n).size = mem.size + n := by
  unfold memoryExtend
  rw [ByteArray.size_append]
  change mem.size + (Array.replicate n (0 : UInt8)).size = mem.size + n
  simp

theorem byteAt_memoryExtend (mem : ByteArray) (n i : Nat) :
    byteAt (memoryExtend mem n) i = if i < mem.size then byteAt mem i else 0 := by
  have hsz : (memoryExtend mem n).size = mem.size + n := memoryExtend_size mem n
  unfold byteAt memoryExtend at hsz ⊢
  by_cases hi : i < mem.size
  · have hi' : i < (mem ++ ByteArray.mk (Array.replicate n 0)).size := by omega
    simp only [hi, hi', ↓reduceDIte, ↓reduceIte]
    exact ByteArray.getElem_append_left hi
  · by_cases hi' : i < (mem ++ ByteArray.mk (Array.replicate n 0)).size
    · simp only [hi, hi', ↓reduceDIte, ↓reduceIte]
      rw [ByteArray.getElem_append_right (by omega)]
      have hidx : i - mem.size < (Array.replicate n (0 : UInt8)).size := by simp; omega
      change (Array.replicate n (0 : UInt8))[i - mem.size]'hidx = 0
      simp
    · simp only [hi, hi', ↓reduceDIte, ↓reduceIte]

theorem memoryWrite_size (mem : ByteArray) (start : Nat) (val : ByteArray)
    (hfit : start + val.size ≤ mem.size) :
    (memoryWrite mem start val).size = mem.size := by
  unfold memoryWrite
  by_cases h0 : val.size = 0
  · simp [h0]
  · simp only [h0, ↓reduceIte, ByteArray.size_append, ByteArray.size_extract]
    omega

theorem byteAt_memoryWrite (mem : ByteArray) (start : Nat) (val : ByteArray)
    (hfit : start + val.size ≤ mem.size) (i : Nat) (hi : i < mem.size) :
    byteAt (memoryWrite mem start val) i =
      if start ≤ i ∧ i < start + val.size then byteAt val (i - start) else byteAt mem i := by
  unfold memoryWrite
  by_cases h0 : val.size = 0
  · simp only [h0, ↓reduceIte]
    split
    · omega
    · rfl
  · simp only [h0, ↓reduceIte]
    let p1 := mem.extract 0 start
    let p2 := mem.extract (start + val.size) mem.size
    have hp1 : p1.size = start := by simp [p1, ByteArray.size_extract]; omega
    have hp2 : p2.size = mem.size - (start + val.size) := by simp [p2, ByteArray.size_extract]
    have htot : ((p1 ++ val) ++ p2).size = mem.size := by
      simp [ByteArray.size_append, hp1, hp2]; omega
    unfold byteAt
    have hi_tot : i < ((p1 ++ val) ++ p2).size := by omega
    change (if h : i < ((p1 ++ val) ++ p2).size then ((p1 ++ val) ++ p2)[i] else 0) = _
    simp only [hi_tot, ↓reduceDIte]
    by_cases hmid : start ≤ i ∧ i < start + val.size
    · simp only [hmid, and_self, ↓reduceIte]
      have hi12 : i < (p1 ++ val).size := by simp [ByteArray.size_append, hp1]; omega
      rw [ByteArray.getElem_append_left hi12, ByteArray.getElem_append_right (by omega)]
      have his : i - start < val.size := by omega
      simp [hp1, his]
    · simp only [hmid, ↓reduceIte, hi, ↓reduceDIte]
      by_cases hlt : i < start
      · have hi12 : i < (p1 ++ val).size := by simp [ByteArray.size_append, hp1]; omega
        rw [ByteArray.getElem_append_left hi12, ByteArray.getElem_append_left (by omega)]
        simp [p1, ByteArray.getElem_extract]
      · have hge : start + val.size ≤ i := by omega
        have hp12 : (p1 ++ val).size = start + val.size := by simp [ByteArray.size_append, hp1]
        rw [ByteArray.getElem_append_right (by omega)]
        simp only [hp12, p2, ByteArray.getElem_extract]
        congr 1; omega

theorem memoryReadBytes_size (mem : ByteArray) (start len : Nat) (hfit : start + len ≤ mem.size) :
    (memoryReadBytes mem start len).size = len := by
  unfold memoryReadBytes
  by_cases h0 : len = 0
  · simp [h0]
  · simp [h0, ByteArray.size_extract]; omega

theorem byteAt_memoryReadBytes (mem : ByteArray) (start len i : Nat)
    (hfit : start + len ≤ mem.size) (hi : i < len) :
    byteAt (memoryReadBytes mem start len) i = byteAt mem (start + i) := by
  have hne : len ≠ 0 := by omega
  unfold memoryReadBytes byteAt
  have hsz : (mem.extract start (start + len)).size = len := by simp [ByteArray.size_extract]; omega
  simp only [hne, ↓reduceIte, hsz, hi, ↓reduceDIte, show start + i < mem.size by omega]
  exact ByteArray.getElem_extract (by omega)

theorem bufferRead_byteArray_size (src : ByteArray) (off len : Nat) :
    (ByteArray.mk (bufferRead src off len).toArray).size = len := by
  simp [ByteArray.size, bufferRead]

theorem byteAt_bufferRead (src : ByteArray) (off len i : Nat) (hi : i < len) :
    byteAt (ByteArray.mk (bufferRead src off len).toArray) i = byteAt src (off + i) := by
  have hsz : (ByteArray.mk (bufferRead src off len).toArray).size = len :=
    bufferRead_byteArray_size src off len
  have h1 : byteAt (ByteArray.mk (bufferRead src off len).toArray) i =
      (ByteArray.mk (bufferRead src off len).toArray)[i]'(by omega) := by
    unfold byteAt; simp only [hsz, hi, ↓reduceDIte]
  rw [h1]
  change ((bufferRead src off len).toArray)[i]'(by simp [bufferRead, hi]) = _
  simp [bufferRead]

private theorem natToBytes_getElem_aux (len n i : Nat) (hi : i < len) :
    (natToBytes len n)[i]'(by rw [EthLib.Base.natToBytes_length]; exact hi) =
      UInt8.ofNat ((n / 2 ^ ((len - 1 - i) * 8)) % 256) := by
  induction len generalizing n i with
  | zero => omega
  | succ k ih =>
    have hsucc := EthLib.Base.natToBytes_succ k n
    have hlen_k : (natToBytes k (n / 256)).length = k := EthLib.Base.natToBytes_length k (n / 256)
    by_cases hik : i < k
    · have h1 : (natToBytes (k + 1) n)[i]'(by rw [EthLib.Base.natToBytes_length]; exact hi) =
          (natToBytes k (n / 256))[i]'(by omega) := by
        simp only [hsucc]; rw [List.getElem_append_left (by omega)]
      rw [h1, ih (n / 256) i hik]
      have hpow : 2 ^ ((k + 1 - 1 - i) * 8) = 256 * 2 ^ ((k - 1 - i) * 8) := by
        have hadd : (k + 1 - 1 - i) * 8 = 8 + (k - 1 - i) * 8 := by omega
        rw [hadd, Nat.pow_add]
      rw [hpow, Nat.div_div_eq_div_mul]
    · have heq : i = k := by omega
      subst heq
      have h1 : (natToBytes (i + 1) n)[i]'(by rw [EthLib.Base.natToBytes_length]; exact hi) =
          UInt8.ofNat (n % 256) := by
        simp only [hsucc]; rw [List.getElem_append_right (by omega)]; simp [hlen_k]
      rw [h1]; simp

theorem wordBytes_size (w : U256) : (wordBytes w).size = 32 := by
  simp [wordBytes, ByteArray.size, U256.toBeBytes, EthLib.Base.natToBytes_length]

theorem byteAt_wordBytes (w : U256) (i : Nat) (hi : i < 32) :
    (byteAt (wordBytes w) i).toNat = (w.toNat / 2 ^ ((31 - i) * 8)) % 256 := by
  unfold byteAt
  have hsz : (wordBytes w).size = 32 := wordBytes_size w
  simp only [hsz, hi, ↓reduceDIte]
  change ((natToBytes 32 w.toNat).toArray[i]'(by simp [EthLib.Base.natToBytes_length, hi])).toNat = _
  rw [List.getElem_toArray, natToBytes_getElem_aux 32 w.toNat i hi]
  simp [UInt8.toNat_ofNat]

/-! ## Mutable byte-buffer store step helper -/

private theorem heap_lookup_replace_other' (h : Heap) (id id' : Nat) (c : Allocation) (hne : id ≠ id') :
    (h.replace id c).lookup id' = h.lookup id' := by
  induction h with
  | nil => rfl
  | cons hd tl ih =>
    rcases hd with ⟨k, old⟩
    by_cases hk : k = id
    · subst hk; simp [Heap.replace_cons, Heap.lookup_cons, hne, ih]
    · by_cases hk' : k = id'
      · subst hk'; simp [Heap.replace_cons, Heap.lookup_cons, hk]
      · simp [Heap.replace_cons, Heap.lookup_cons, hk, hk', ih]

theorem mem_byte_store_step {st : State} {memAddr : Address} {memCap idx v : Nat}
    (hv : st.valid = true)
    (hmem : ByteArray.Region st ⟨memAddr, memCap⟩ true)
    (hidx : idx < memCap) (hv8 : v < 256) :
    ∃ st',
      Memory.store st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + idx⟩) (u8Val v) = .ok st' ∧
      st'.valid = true ∧
      st'.nextId = st.nextId ∧
      st'.nextAddress = st.nextAddress ∧
      (∀ mark cursor, HeapBoundedBy st.heap mark cursor → HeapBoundedBy st'.heap mark cursor) ∧
      ByteArray.Region st' ⟨memAddr, memCap⟩ true ∧
      Memory.load st' (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + idx⟩) = .ok (u8Val v) ∧
      (∀ j, j ≠ idx →
        Memory.load st' (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
        Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
      (∀ id, id ≠ memAddr.allocation → st'.heap.lookup id = st.heap.lookup id) := by
  have hbv : ByteArray.number (BitVec.ofNat 8 v) = u8Val v := by
    simp [ByteArray.number, u8Val, Nat.mod_eq_of_lt hv8]
  obtain ⟨st', hst'⟩ := ByteArray.Region.write (view := ⟨memAddr, memCap⟩) hv hmem hidx (BitVec.ofNat 8 v)
  simp only [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, hbv] at hst'
  have hv' := Memory.store_preserves_valid st _ _ st' hv hst'
  have hnid' : st'.nextId = st.nextId := nextId_of_store' hst'
  have hna' : st'.nextAddress = st.nextAddress := by
    unfold Memory.store at hst'
    simp only [bind, Except.bind] at hst'
    split at hst' <;> try cases hst'
    split at hst' <;> try cases hst'
    split at hst' <;> try cases hst'
    split at hst' <;> try cases hst'
    split at hst' <;> try cases hst'
    rfl
  have hhb' : ∀ mark cursor, HeapBoundedBy st.heap mark cursor → HeapBoundedBy st'.heap mark cursor :=
    fun mark cursor hb => heapBoundedBy_of_store hb hst'
  have hmem' : ByteArray.Region st' ⟨memAddr, memCap⟩ true := ByteArray.Region.stored hmem hst'
  have hload_self := Memory.load_after_store st _ _ st' hst'
  have hload_other : ∀ j, j ≠ idx →
      Memory.load st' (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
      Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) := by
    intro j hj
    exact Memory.load_disjoint_after_store st true false u8Ty ⟨memAddr.allocation, memAddr.offset + idx⟩ (u8Val v) st'
      true false u8Ty (memAddr.offset + j) hst' (by
        intro pos hread entry hmem'
        simp only [u8Ty, Ty.readOffsets, List.mem_singleton] at hread
        simp only [u8Val, Value.leaves, List.mem_singleton] at hmem'
        subst pos; subst entry; omega)
  have hoth_id : ∀ id, id ≠ memAddr.allocation → st'.heap.lookup id = st.heap.lookup id := by
    intro id hid
    unfold Memory.store at hst'
    simp only [bind, Except.bind] at hst'
    split at hst' <;> try cases hst'
    split at hst' <;> try cases hst'
    split at hst' <;> try cases hst'
    split at hst' <;> try cases hst'
    split at hst' <;> try cases hst'
    exact heap_lookup_replace_other' st.heap memAddr.allocation id _ (Ne.symm hid)
  exact ⟨st', hst', hv', hnid', hna', hhb', hmem', hload_self, hload_other, hoth_id⟩

/-! ## Local root-cell convenience wrappers (8-byte pointer/u64 and 1-byte u8) -/

theorem alloc_store_ptr_const {st : State} (ty : Ty) (v : Value)
    (hlayout : ty.layout = some ⟨8, 8⟩)
    (hv : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 16 < Memory.addressLimit)
    (hvv : v.valid = true) (hvty : v.type = ty) (hvl : v.leaves = [(0, v)])
    (haccv : Memory.acceptsView ty 0 ty = true) (hleaf : Memory.leafType ty 0 = some ty) :
    ∃ st1 st2,
      Memory.allocate st ty = .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, st1) ∧
      Memory.store st1 (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩) v = .ok st2 ∧
      Memory.pointerCast st2 (.pointer false false ty) (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩) =
        .ok (.pointer (.pointer false false ty) ⟨st.nextId, 0⟩) ∧
      st2.valid = true ∧
      st2.nextId = st.nextId + 1 ∧
      st2.nextAddress ≤ st.nextAddress + 16 ∧
      0 < st2.nextAddress ∧
      Memory.load st2 (.pointer (.pointer false false ty) ⟨st.nextId, 0⟩) = .ok v ∧
      (∀ id < st.nextId, st2.heap.lookup id = st.heap.lookup id) ∧
      PreservesHeapBounds st st2 := by
  obtain ⟨st1, halloc, hv1, hnid1, hna1, hpos1, hoth1, hcell1, _⟩ :=
    alloc_word8_ok st ty hlayout hv hpos hroom
  obtain ⟨st2, hstore, hv2, hnid2, hna2, _, hload_ro, hoth2, hcell2, _⟩ :=
    store_word8_root_ok st1 st.nextId ty v hlayout hv1 hvv hvty hvl haccv hleaf hcell1
  have hcast : Memory.pointerCast st2 (.pointer false false ty) (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩) =
      .ok (.pointer (.pointer false false ty) ⟨st.nextId, 0⟩) :=
    pointerCast_root_const (ty := ty) hlayout hv2 (by obtain ⟨c, hc, ht, _⟩ := hcell2; exact ⟨c, hc, ht⟩)
  refine ⟨st1, st2, halloc, hstore, hcast, hv2, by omega, by omega, by omega, hload_ro,
    fun id hid => by rw [hoth2 id (by omega), hoth1 id (by omega)],
    preservesHeapBounds_trans (preservesHeapBounds_of_alloc halloc) (preservesHeapBounds_of_store hstore)⟩

theorem alloc_store_u64 {st : State} (v : Nat)
    (hv : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 16 < Memory.addressLimit) (hv64 : v < 2 ^ 64) :
    ∃ st1 st2,
      Memory.allocate st u64Ty = .ok (.pointer (.pointer true false u64Ty) ⟨st.nextId, 0⟩, st1) ∧
      Memory.store st1 (.pointer (.pointer true false u64Ty) ⟨st.nextId, 0⟩) (u64Val v) = .ok st2 ∧
      st2.valid = true ∧
      st2.nextId = st.nextId + 1 ∧
      st2.nextAddress ≤ st.nextAddress + 16 ∧
      0 < st2.nextAddress ∧
      Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨st.nextId, 0⟩) = .ok (u64Val v) ∧
      (∃ cell, st2.heap.lookup st.nextId = some cell ∧ cell.type = u64Ty ∧ cell.writable = true) ∧
      (∀ id < st.nextId, st2.heap.lookup id = st.heap.lookup id) ∧
      PreservesHeapBounds st st2 := by
  obtain ⟨st1, halloc, hv1, hnid1, hna1, hpos1, hoth1, hcell1, _⟩ :=
    alloc_word8_ok st u64Ty rfl hv hpos hroom
  obtain ⟨st2, hstore, hv2, hnid2, hna2, hload2, _, hoth2, hcell2, _⟩ :=
    store_word8_root_ok st1 st.nextId u64Ty (u64Val v) rfl hv1 (u64_val_valid hv64) rfl rfl rfl rfl hcell1
  exact ⟨st1, st2, halloc, hstore, hv2, by omega, by omega, by omega, hload2, hcell2,
    fun id hid => by rw [hoth2 id (by omega), hoth1 id (by omega)],
    preservesHeapBounds_trans (preservesHeapBounds_of_alloc halloc) (preservesHeapBounds_of_store hstore)⟩

theorem alloc_store_u8 {st : State} (v : Nat)
    (hv : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 2 < Memory.addressLimit) (hv8 : v < 256) :
    ∃ st1 st2,
      Memory.allocate st u8Ty = .ok (.pointer (.pointer true false u8Ty) ⟨st.nextId, 0⟩, st1) ∧
      Memory.store st1 (.pointer (.pointer true false u8Ty) ⟨st.nextId, 0⟩) (u8Val v) = .ok st2 ∧
      st2.valid = true ∧
      st2.nextId = st.nextId + 1 ∧
      st2.nextAddress ≤ st.nextAddress + 2 ∧
      0 < st2.nextAddress ∧
      Memory.load st2 (.pointer (.pointer true false u8Ty) ⟨st.nextId, 0⟩) = .ok (u8Val v) ∧
      (∃ cell, st2.heap.lookup st.nextId = some cell ∧ cell.type = u8Ty ∧ cell.writable = true) ∧
      (∀ id < st.nextId, st2.heap.lookup id = st.heap.lookup id) ∧
      PreservesHeapBounds st st2 := by
  obtain ⟨st1, halloc, hv1, hnid1, hna1, hpos1, hoth1, hcell1⟩ :=
    alloc_ty_ok st u8Ty 1 1 rfl (by decide) (by decide) hv hpos hroom
  obtain ⟨st2, hstore, hv2, hnid2, hna2, hload2, hoth2, hcell2⟩ :=
    store_root_ok st1 st.nextId u8Ty (u8Val v) 1 1 rfl (by decide) hv1 (u8_val_valid hv8) rfl rfl rfl rfl hcell1
  exact ⟨st1, st2, halloc, hstore, hv2, by omega, by omega, by omega, hload2, hcell2,
    fun id hid => by rw [hoth2 id (by omega), hoth1 id hid],
    preservesHeapBounds_trans (preservesHeapBounds_of_alloc halloc) (preservesHeapBounds_of_store hstore)⟩

/-! ## Function 17: `fn_chargeGasAndGrowMem` -/

private theorem fn_chargeGasAndGrowMem_lookup :
    Generated.functions[FunctionId.fn_chargeGasAndGrowMem]? = some fn_chargeGasAndGrowMem := rfl

private theorem fn_haltError_lookup' :
    Generated.functions[FunctionId.fn_haltError]? = some fn_haltError := rfl

private abbrev cgZeroLoopBody : Code :=
  .block 126 (.scalar .unit) (
    .bind 127 (.scalar (.int false 64)) (.memory (.load (.local 119))) <|
    .bind 128 (.scalar (.int false 64)) (.memory (.scalar (.cast .bitcast (.int false 64) (.local 127)))) <|
    .bind 129 (.scalar (.int false 64)) (.memory (.scalar (.cast .bitcast (.int false 64) (.local 123)))) <|
    .bind 130 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 128) (.local 129)))) <|
    .branch (.local 130)
      (
        .bind 132 (.scalar (.int false 64)) (.memory (.load (.local 119))) <|
        .bind 133 (.pointer true true (.scalar (.int false 8))) (.memory (.load (.local 10))) <|
        .bind 134 (.pointer true false (.scalar (.int false 8))) (.memory (.elementPointer (.local 133) (.local 132))) <|
        .bind 135 (.scalar .unit) (.memory (.store (.local 134) (.constant (.scalar (.int false 8 (0)))))) <|
        .bind 137 (.scalar (.int false 64)) (.memory (.load (.local 119))) <|
        .bind 138 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 137) (.constant (.int false 64 (1)))))) <|
        .bind 139 (.scalar .unit) (.memory (.store (.local 119) (.local 138))) <|
        (.jump 126 (.constant (.scalar .unit)))
      )
      (
        (.jump 124 (.constant (.scalar .unit)))
      )
  ) (.repeat rfl 125)

private abbrev cgAfterLoop : Code :=
  .bind 144 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 7))) <|
  .bind 145 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 144) (.constant (.scalar (.int false 64 (3)))))) <|
  .bind 146 (.scalar (.int false 64)) (.memory (.load (.local 17))) <|
  .bind 147 (.scalar .unit) (.memory (.store (.local 145) (.local 146))) <|
  (.ret (.constant (.scalar (.int false 8 (0)))))

private theorem cg_zero_loop
    (retTy : Ty) (mark : Nat) (args : List Value)
    (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)) (callers : List Caller)
    (idR idM idNL idI : Nat) (memAddr : Address) (memCap newLen : Nat)
    (hnewLen_le : newLen ≤ memCap) (hmemCap : memCap ≤ 0xFFFFFF)
    (hdisj_MR : idM ≠ memAddr.allocation)
    (hdisj_IR : idI ≠ memAddr.allocation)
    (hdisj_IM : idI ≠ idM) :
    ∀ (rem : Nat) (env : MemoryAir.Env) (st : State),
      let idx := newLen - rem
      rem ≤ newLen →
      env 7 = some (.pointer (.pointer false false regsPtrTy) ⟨idR, 0⟩) →
      env 10 = some (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) →
      env 17 = some (.pointer (.pointer true false u64Ty) ⟨idNL, 0⟩) →
      env 119 = some (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) →
      env 123 = some (u64Val newLen) →
      st.valid = true →
      ByteArray.Region st ⟨memAddr, memCap⟩ true →
      Memory.load st (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) = .ok (.pointer memPtrTy memAddr) →
      (∃ cell, st.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true) →
      Memory.load st (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val idx) →
      ∃ envEnd stEnd,
        envEnd 7 = some (.pointer (.pointer false false regsPtrTy) ⟨idR, 0⟩) ∧
        envEnd 17 = some (.pointer (.pointer true false u64Ty) ⟨idNL, 0⟩) ∧
        Steps Generated.functions
          (.suspended ⟨⟨retTy, mark, args, ⟨cgZeroLoopBody, env, st,
            .loop 125 cgZeroLoopBody :: .block 124 (.scalar .unit) cgAfterLoop :: frames⟩⟩, callers, .reuse⟩)
          (.suspended ⟨⟨retTy, mark, args, ⟨cgAfterLoop, envEnd, stEnd, frames⟩⟩, callers, .reuse⟩) ∧
        stEnd.valid = true ∧
        stEnd.nextId = st.nextId ∧
        stEnd.nextAddress = st.nextAddress ∧
        (∀ m c, HeapBoundedBy st.heap m c → HeapBoundedBy stEnd.heap m c) ∧
        ByteArray.Region stEnd ⟨memAddr, memCap⟩ true ∧
        (∀ j, idx ≤ j → j < newLen →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) = .ok (u8Val 0)) ∧
        (∀ j, j < idx →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
          Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
        (∀ j, newLen ≤ j →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
          Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
        (∀ id, id ≠ memAddr.allocation → id ≠ idI → stEnd.heap.lookup id = st.heap.lookup id) := by
  intro rem
  induction rem with
  | zero =>
    intro env st; dsimp only; intro _ he7 _ he17 he119 he123 hv hmem _ _ hloadI
    have hidx : newLen - 0 = newLen := Nat.sub_zero _
    rw [hidx] at hloadI
    have hnew_lt : newLen < 2 ^ 64 := by omega
    let eEnd := env |>.set 127 (u64Val newLen) |>.set 128 (u64Val newLen)
      |>.set 129 (u64Val newLen) |>.set 130 (.scalar (.bool false)) |>.set 124 (.scalar .unit)
    refine ⟨eEnd, st, by simp [eEnd, env_set_ne, he7], by simp [eEnd, env_set_ne, he17], ?_,
      hv, rfl, rfl, fun _ _ h => h, hmem, fun _ h1 h2 => by omega,
      fun _ _ => rfl, fun _ _ => rfl, fun _ _ _ => rfl⟩
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval he119 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hnew_lt)
    apply mc_bind (prim_bitcast_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hnew_lt)) hnew_lt)
      (u64_val_hasType hnew_lt)
    apply mc_bind (prim_bitcast_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he123, u64Val])) (u64_scalar_valid hnew_lt)) hnew_lt)
      (u64_val_hasType hnew_lt)
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hnew_lt))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hnew_lt))
      (by simp [Scalar.Comparison.eval])) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 130 _) (bool_val_valid false))
    apply mc_jump_miss2_loop (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType
    exact Steps.refl _
  | succ rem' ih =>
    intro env st; dsimp only; intro hrem he7 he10 he17 he119 he123 hv hmem hloadM hcellI hloadI
    let idx := newLen - (rem' + 1)
    have hloadI : Memory.load st (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val idx) := hloadI
    have hidx_lt : idx < newLen := by omega
    have hidx_lt_cap : idx < memCap := by omega
    have hidx_lt64 : idx < 2 ^ 64 := by omega
    have hidx1_lt64 : idx + 1 < 2 ^ 64 := by omega
    have hnew_lt64 : newLen < 2 ^ 64 := by omega
    have hepM : Memory.elementPointer st (.pointer memPtrTy memAddr) idx =
        .ok (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + idx⟩) := by
      have h := region_elementPointer (view := ⟨memAddr, memCap⟩) (mutable := true) hv hmem hidx_lt_cap
      simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, u8Ty, memPtrTy] using h
    obtain ⟨st1, hst1, hv1, hnid1, hna1, hhb1, hmem1, hidx0, hothM1, hothA1⟩ :=
      mem_byte_store_step hv hmem hidx_lt_cap (by decide : 0 < 256)
    have hloadI1 : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val idx) := by
      rw [Memory.load_eq_of_lookup st st1 true false u64Ty ⟨idI, 0⟩ (hothA1 idI hdisj_IR)]; exact hloadI
    have hcellI1 : ∃ cell, st1.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true := by
      obtain ⟨c, hlu, hty, hwr⟩ := hcellI
      exact ⟨c, by rw [hothA1 idI hdisj_IR]; exact hlu, hty, hwr⟩
    obtain ⟨st2, hst2, hv2, hnid2, hna2, hloadI2, _, hothA2, hcellI2, _⟩ :=
      store_word8_root_ok st1 idI u64Ty (u64Val (idx + 1)) rfl hv1 (u64_val_valid hidx1_lt64) rfl rfl rfl rfl hcellI1
    have hmem2 : ByteArray.Region st2 ⟨memAddr, memCap⟩ true :=
      byteRegion_of_lookup_eq hmem1 (hothA2 memAddr.allocation hdisj_IR.symm)
    have hloadM2 : Memory.load st2 (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
      rw [Memory.load_eq_of_lookup st1 st2 false false memPtrTy ⟨idM, 0⟩ (hothA2 idM hdisj_IM.symm),
        Memory.load_eq_of_lookup st st1 false false memPtrTy ⟨idM, 0⟩ (hothA1 idM hdisj_MR)]
      exact hloadM
    have hloadI2' : Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val (newLen - rem')) := by
      rw [show newLen - rem' = idx + 1 by omega]; exact hloadI2
    let eNext := env |>.set 127 (u64Val idx) |>.set 128 (u64Val idx) |>.set 129 (u64Val newLen)
      |>.set 130 (.scalar (.bool true)) |>.set 132 (u64Val idx) |>.set 133 (.pointer memPtrTy memAddr)
      |>.set 134 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + idx⟩)
      |>.set 135 (.scalar .unit) |>.set 137 (u64Val idx) |>.set 138 (u64Val (idx + 1))
      |>.set 139 (.scalar .unit) |>.set 126 (.scalar .unit)
    obtain ⟨envEnd, stEnd, heEnd7, heEnd17, htail, hvEnd, hnidEnd, hnaEnd, hhbEnd, hmemEnd,
        hzeroEnd, hltEnd, hgeEnd, hothEnd⟩ :=
      ih eNext st2 (by omega)
        (by simp [eNext, env_set_ne, he7]) (by simp [eNext, env_set_ne, he10]) (by simp [eNext, env_set_ne, he17])
        (by simp [eNext, env_set_ne, he119]) (by simp [eNext, env_set_ne, he123])
        hv2 hmem2 hloadM2 hcellI2 hloadI2'
    refine ⟨envEnd, stEnd, heEnd7, heEnd17, ?_, hvEnd, by omega, by omega,
      fun m c hb => hhbEnd m c (heapBoundedBy_of_store (hhb1 m c hb) hst2), hmemEnd, ?_, ?_, ?_, ?_⟩
    · apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval he119 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hidx_lt64)
      apply mc_bind (prim_bitcast_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hidx_lt64)) hidx_lt64)
        (u64_val_hasType hidx_lt64)
      apply mc_bind (prim_bitcast_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he123, u64Val])) (u64_scalar_valid hnew_lt64)) hnew_lt64)
        (u64_val_hasType hnew_lt64)
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hidx_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hnew_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 130 _) (bool_val_valid true))
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he119]) (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hidx_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he10]) (ptr_val_valid _ _ _ _)) hloadM) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 133 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self]) (u64_val_valid hidx_lt64)) hepM) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 134 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u8_val_valid (by decide : 0 < 256))) hst1) unit_val_hasType
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he119]) (ptr_val_valid _ _ _ _)) hloadI1) (u64_val_hasType hidx_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hidx_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hidx1_lt64)
        (u64_val_hasType hidx1_lt64)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, he119]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 138 _) (u64_val_valid hidx1_lt64)) hst2) unit_val_hasType
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_repeat_hit
      exact htail
    · intro j hj1 hj2
      by_cases hjeq : j = idx
      · subst hjeq
        rw [hltEnd idx (by omega),
          Memory.load_eq_of_lookup st1 st2 true false u8Ty ⟨memAddr.allocation, memAddr.offset + idx⟩ (hothA2 memAddr.allocation hdisj_IR.symm)]
        exact hidx0
      · exact hzeroEnd j (by omega) hj2
    · intro j hj
      rw [hltEnd j (by omega),
        Memory.load_eq_of_lookup st1 st2 true false u8Ty ⟨memAddr.allocation, memAddr.offset + j⟩ (hothA2 memAddr.allocation hdisj_IR.symm),
        hothM1 j (by omega)]
    · intro j hj
      rw [hgeEnd j hj,
        Memory.load_eq_of_lookup st1 st2 true false u8Ty ⟨memAddr.allocation, memAddr.offset + j⟩ (hothA2 memAddr.allocation hdisj_IR.symm),
        hothM1 j (by omega)]
    · intro id h1 h2
      rw [hothEnd id h1 h2, hothA2 id h2, hothA1 id h1]

private abbrev cgBlock93 : Code :=
  .block 93 (.scalar .unit) (
    .bind 94 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 7))) <|
    .bind 95 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 94) (.constant (.scalar (.int false 64 (2)))))) <|
    .bind 96 (.scalar (.int false 64)) (.memory (.load (.local 95))) <|
    .bind 97 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 2) (.local 96)))) <|
    .block 98 (.scalar .bool) (
      .branch (.local 97)
        (
          (.jump 98 (.constant (.scalar (.bool true))))
        )
        (
          .bind 100 (.scalar (.int false 64)) (.memory (.load (.local 19))) <|
          .bind 101 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 7))) <|
          .bind 102 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 101) (.constant (.scalar (.int false 64 (2)))))) <|
          .bind 103 (.scalar (.int false 64)) (.memory (.load (.local 102))) <|
          .bind 104 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 103) (.local 2)))) <|
          .bind 105 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 100) (.local 104)))) <|
          (.jump 98 (.local 105))
        )
    ) <|
    .branch (.local 98)
      (
        .bind 108 (.scalar (.int false 8)) (.call FunctionId.fn_haltError [(.local 0), (.constant (.scalar (.int false 8 (4))))]) <|
        (.ret (.local 108))
      )
      (
        (.jump 93 (.constant (.scalar .unit)))
      )
  ) <|
  .bind 112 (.pointer true true (.scalar (.int false 64))) (.memory (.load (.local 7))) <|
  .bind 113 (.pointer true false (.scalar (.int false 64))) (.memory (.elementPointer (.local 112) (.constant (.scalar (.int false 64 (2)))))) <|
  .bind 114 (.scalar (.int false 64)) (.memory (.load (.local 113))) <|
  .bind 115 (.scalar (.int false 64)) (.memory (.load (.local 19))) <|
  .bind 116 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 2) (.local 115)))) <|
  .bind 117 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 114) (.local 116)))) <|
  .bind 118 (.scalar .unit) (.memory (.store (.local 113) (.local 117))) <|
  .bind 119 (.pointer true false (.scalar (.int false 64))) (.memory (.alloc (.scalar (.int false 64)))) <|
  .bind 120 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 13)))) <|
  .bind 121 (.scalar .unit) (.memory (.store (.local 119) (.local 120))) <|
  .bind 122 (.scalar (.int false 64)) (.memory (.load (.local 17))) <|
  .bind 123 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 122)))) <|
  .block 124 (.scalar .unit) (.loop rfl 125 cgZeroLoopBody) cgAfterLoop

/-- Contract for `FunctionId.fn_chargeGasAndGrowMem` (id 17) under `ResourcePolicy.reuse`. -/
theorem call_chargeGasAndGrowMem (st : State) (regsAddr memAddr : Address)
    (baseCost oldLen memCap gas : Nat) (off sz : U256)
    (hv : st.valid = true) (hpos : 0 < st.nextAddress)
    (hhead : st.nextAddress + 160 < Memory.addressLimit)
    (hregs : RegsRegion st regsAddr)
    (hmem : ByteArray.Region st ⟨memAddr, memCap⟩ true)
    (hdisj : regsAddr.allocation ≠ memAddr.allocation)
    (hregs_lt : regsAddr.allocation < st.nextId)
    (hmem_lt : memAddr.allocation < st.nextId)
    (hmemLen : Memory.load st (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regMemLen⟩) = .ok (u64Val oldLen))
    (hmemCap : Memory.load st (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regMemCap⟩) = .ok (u64Val memCap))
    (hgasLoad : Memory.load st (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val gas))
    (halign : oldLen % 32 = 0) (hleCap : oldLen ≤ memCap)
    (hcapAlign : memCap % 32 = 0) (hcapLim : memCap ≤ 0xFFFFFF)
    (hgasLt : gas < 2 ^ 64) (hbaseLt : baseCost < 2 ^ 64) :
    let growth := extendMemory oldLen [(off, sz)]
    let newLen := oldLen + growth.expandBy
    let totalCost := baseCost + growth.cost
    if sz ≠ 0 ∧ memCap < off.toNat + sz.toNat then
      ∃ after,
        Steps Generated.functions
          (start Generated.functions FunctionId.fn_chargeGasAndGrowMem
            [.pointer regsPtrTy regsAddr, .pointer memPtrTy memAddr, u64Val baseCost, u256Val off, u256Val sz] st .reuse)
          (.finished (.ok (u8Val 11)) after) ∧
        after.valid = true ∧
        PreservesHeapBounds st after ∧
        0 < after.nextAddress ∧
        after.nextAddress ≤ max 8 st.nextAddress ∧
        CallerHeapUnchanged st after
    else if gas < totalCost then
      ∃ after,
        Steps Generated.functions
          (start Generated.functions FunctionId.fn_chargeGasAndGrowMem
            [.pointer regsPtrTy regsAddr, .pointer memPtrTy memAddr, u64Val baseCost, u256Val off, u256Val sz] st .reuse)
          (.finished (.ok (u8Val 4)) after) ∧
        after.valid = true ∧
        RegsRegion after regsAddr ∧
        Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val 0) ∧
        (∀ r, r < 10 → r ≠ regGas →
          Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * r⟩) =
          Memory.load st (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * r⟩)) ∧
        (∀ id, id < st.nextId → id ≠ regsAddr.allocation → after.heap.lookup id = st.heap.lookup id)
    else
      ∃ after,
        Steps Generated.functions
          (start Generated.functions FunctionId.fn_chargeGasAndGrowMem
            [.pointer regsPtrTy regsAddr, .pointer memPtrTy memAddr, u64Val baseCost, u256Val off, u256Val sz] st .reuse)
          (.finished (.ok (u8Val 0)) after) ∧
        after.valid = true ∧
        PreservesHeapBounds st after ∧
        0 < after.nextAddress ∧
        after.nextAddress ≤ max 8 st.nextAddress ∧
        RegsRegion after regsAddr ∧
        ByteArray.Region after ⟨memAddr, memCap⟩ true ∧
        Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val (gas - totalCost)) ∧
        Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regMemLen⟩) = .ok (u64Val newLen) ∧
        (∀ r, r < 10 → r ≠ regGas → r ≠ regMemLen →
          Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * r⟩) =
          Memory.load st (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * r⟩)) ∧
        (∀ j, oldLen ≤ j → j < newLen →
          Memory.load after (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) = .ok (u8Val 0)) ∧
        (∀ j, j < oldLen →
          Memory.load after (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
          Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
        (∀ j, newLen ≤ j →
          Memory.load after (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
          Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
        (∀ id, id < st.nextId → id ≠ regsAddr.allocation → id ≠ memAddr.allocation →
          after.heap.lookup id = st.heap.lookup id) := by
  dsimp only
  have hb0 := heapBoundedBy_of_valid st hv
  have hold_lt64 : oldLen < 2 ^ 64 := by omega
  have hcap_lt64 : memCap < 2 ^ 64 := by omega
  have h0_lt64 : 0 < 2 ^ 64 := by omega
  have h0sc256 : (Scalar.Value.int false 256 0).valid = true := u256_scalar_valid_of_lt64 (by omega)
  let args : List Value :=
    [.pointer regsPtrTy regsAddr, .pointer memPtrTy memAddr, u64Val baseCost, u256Val off, u256Val sz]
  have hacc : fn_chargeGasAndGrowMem.accepts args st = true := by
    simp [Function.accepts, fn_chargeGasAndGrowMem, args, hv,
      u64_val_hasType hbaseLt, u256_val_hasType, ptr_val_hasType, regsPtrTy, memPtrTy]
  have hstart : start Generated.functions FunctionId.fn_chargeGasAndGrowMem args st .reuse =
      .suspended ⟨⟨u8Ty, st.nextId, args, ⟨fn_chargeGasAndGrowMem.body, fun _ => none, st, []⟩⟩, [], .reuse⟩ := by
    simp only [start, fn_chargeGasAndGrowMem_lookup, hacc, ↓reduceIte]; rfl
  -- 4 prologue allocations: idR = st.nextId, idM = st.nextId+1, idNL = st.nextId+2, idEC = st.nextId+3
  obtain ⟨st1, st2, halloc1, hst2, hcast2, hv2, hnid2, hna2, hpos2, hloadR2, hoth2, hpb2⟩ :=
    alloc_store_ptr_const regsPtrTy (.pointer regsPtrTy regsAddr) rfl hv hpos (by omega)
      (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  obtain ⟨st3, st4, halloc3, hst4, hcast4, hv4, hnid4, hna4, hpos4, hloadM4, hoth4, hpb4⟩ :=
    alloc_store_ptr_const memPtrTy (.pointer memPtrTy memAddr) rfl hv2 hpos2 (by omega)
      (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  have hloadR4 : Memory.load st4 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
      .ok (.pointer regsPtrTy regsAddr) := by
    rw [Memory.load_eq_of_lookup st2 st4 false false regsPtrTy ⟨st.nextId, 0⟩ (hoth4 st.nextId (by omega))]
    exact hloadR2
  have hregs4 : RegsRegion st4 regsAddr :=
    regsRegion_of_lookup_eq hregs (by rw [hoth4 regsAddr.allocation (by omega), hoth2 regsAddr.allocation hregs_lt])
  have hep3_4 : Memory.elementPointer st4 (.pointer regsPtrTy regsAddr) 3 =
      .ok (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 3⟩) :=
    regs_elementPointer hv4 hregs4 (by decide)
  have hload3_4 : Memory.load st4 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 3⟩) =
      .ok (u64Val oldLen) := by
    rw [Memory.load_eq_of_lookup st st4 true false u64Ty ⟨regsAddr.allocation, 8 * 3⟩ (by rw [hoth4 regsAddr.allocation (by omega), hoth2 regsAddr.allocation hregs_lt])]
    exact hmemLen
  have hep4_4 : Memory.elementPointer st4 (.pointer regsPtrTy regsAddr) 4 =
      .ok (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 4⟩) :=
    regs_elementPointer hv4 hregs4 (by decide)
  have hload4_4 : Memory.load st4 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 4⟩) =
      .ok (u64Val memCap) := by
    rw [Memory.load_eq_of_lookup st st4 true false u64Ty ⟨regsAddr.allocation, 8 * 4⟩ (by rw [hoth4 regsAddr.allocation (by omega), hoth2 regsAddr.allocation hregs_lt])]
    exact hmemCap
  obtain ⟨st5, st6, halloc5, hst6, hv6, hnid6, hna6, hpos6, hloadNL6, hcellNL6, hoth6, hpb6⟩ :=
    alloc_store_u64 oldLen hv4 hpos4 (by omega) hold_lt64
  obtain ⟨st7, st8, halloc7, hst8, hv8, hnid8, hna8, hpos8, hloadEC8, hcellEC8, hoth8, hpb8⟩ :=
    alloc_store_u64 0 hv6 hpos6 (by omega) h0_lt64
  have hpb_0_8 : PreservesHeapBounds st st8 :=
    preservesHeapBounds_trans hpb2 (preservesHeapBounds_trans hpb4 (preservesHeapBounds_trans hpb6 hpb8))
  have hoth_0_8 : ∀ id, id < st.nextId → st8.heap.lookup id = st.heap.lookup id := by
    intro id hid
    rw [hoth8 id (by omega), hoth6 id (by omega), hoth4 id (by omega), hoth2 id hid]
  have hloadR8 : Memory.load st8 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy regsAddr) := by
    rw [Memory.load_eq_of_lookup st4 st8 false false regsPtrTy ⟨st.nextId, 0⟩ (by rw [hoth8 st.nextId (by omega), hoth6 st.nextId (by omega)])]
    exact hloadR4
  have hloadM8 : Memory.load st8 (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
    rw [Memory.load_eq_of_lookup st4 st8 false false memPtrTy ⟨st.nextId + 1, 0⟩ (by rw [hoth8 (st.nextId + 1) (by omega), hoth6 (st.nextId + 1) (by omega)]),
      ← hnid2]
    exact hloadM4
  have hloadNL8 : Memory.load st8 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩) = .ok (u64Val oldLen) := by
    rw [Memory.load_eq_of_lookup st6 st8 true false u64Ty ⟨st.nextId + 2, 0⟩ (hoth8 (st.nextId + 2) (by omega)),
      show st.nextId + 2 = st4.nextId by omega]
    exact hloadNL6
  have hcellNL8 : ∃ cell, st8.heap.lookup (st.nextId + 2) = some cell ∧ cell.type = u64Ty ∧ cell.writable = true := by
    obtain ⟨c, hlu, hty, hwr⟩ := hcellNL6
    exact ⟨c, by rw [hoth8 (st.nextId + 2) (by omega), show st.nextId + 2 = st4.nextId by omega]; exact hlu, hty, hwr⟩
  have hloadEC8' : Memory.load st8 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 3, 0⟩) = .ok (u64Val 0) := by
    rw [show st.nextId + 3 = st6.nextId by omega]; exact hloadEC8
  have hcellEC8' : ∃ cell, st8.heap.lookup (st.nextId + 3) = some cell ∧ cell.type = u64Ty ∧ cell.writable = true := by
    rw [show st.nextId + 3 = st6.nextId by omega]; exact hcellEC8
  let e8 : MemoryAir.Env :=
    (Control.Env.set (fun _ => none) 0 (.pointer regsPtrTy regsAddr))
      |>.set 1 (.pointer memPtrTy memAddr)
      |>.set 2 (u64Val baseCost)
      |>.set 3 (u256Val off)
      |>.set 4 (u256Val sz)
      |>.set 5 (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩)
      |>.set 6 (.scalar .unit)
      |>.set 7 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
      |>.set 8 (.pointer (.pointer true false memPtrTy) ⟨st.nextId + 1, 0⟩)
      |>.set 9 (.scalar .unit)
      |>.set 10 (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 1, 0⟩)
      |>.set 11 (.pointer regsPtrTy regsAddr)
      |>.set 12 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 3⟩)
      |>.set 13 (u64Val oldLen)
      |>.set 14 (.pointer regsPtrTy regsAddr)
      |>.set 15 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 4⟩)
      |>.set 16 (u64Val memCap)
      |>.set 17 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩)
      |>.set 18 (.scalar .unit)
      |>.set 19 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 3, 0⟩)
      |>.set 20 (.scalar .unit)
  have hprol : ∀ last,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨
          .block 21 (.scalar .unit) (
            .bind 22 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 4) (.constant (.int false 256 (0)))))) <|
            .branch (.local 22)
              (
                .block 23 (.scalar .unit) (
                  .bind 24 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 16)))) <|
                  .bind 25 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 3) (.local 24)))) <|
                  .block 26 (.scalar .bool) (
                    .branch (.local 25)
                      ((.jump 26 (.constant (.scalar (.bool true)))))
                      (
                        .bind 28 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 3)))) <|
                        .bind 29 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 16) (.local 28)))) <|
                        .bind 30 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 29)))) <|
                        .bind 31 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 4) (.local 30)))) <|
                        (.jump 26 (.local 31))
                      )
                  ) <|
                  .branch (.local 26)
                    ((.ret (.constant (.scalar (.int false 8 (11))))))
                    ((.jump 23 (.constant (.scalar .unit))))
                ) <|
                .bind 37 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 3)))) <|
                .bind 38 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 4)))) <|
                .bind 39 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 37) (.local 38)))) <|
                .bind 40 (.scalar (.int false 32)) (.memory (.scalar (.cast .unchecked (.int false 32) (.local 39)))) <|
                .bind 42 (.scalar (.int false 32)) (.memory (.scalar (.arithmetic .add .unchecked (.local 40) (.constant (.int false 32 (31)))))) <|
                .bind 43 (.scalar (.int false 32)) (.memory (.scalar (.bitAnd (.local 42) (.constant (.int false 32 (4294967264)))))) <|
                .bind 45 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 43)))) <|
                .block 46 (.scalar .unit) (
                  .bind 47 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 45) (.local 16)))) <|
                  .branch (.local 47)
                    ((.ret (.constant (.scalar (.int false 8 (11))))))
                    ((.jump 46 (.constant (.scalar .unit))))
                ) <|
                .block 51 (.scalar .unit) (
                  .bind 52 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 45) (.local 13)))) <|
                  .branch (.local 52)
                    (
                      .bind 53 (.scalar (.int false 32)) (.memory (.scalar (.cast .unchecked (.int false 32) (.local 13)))) <|
                      .bind 54 (.scalar (.int false 32)) (.memory (.scalar (.cast .unchecked (.int false 32) (.local 45)))) <|
                      .block 55 (.scalar (.int false 64)) (
                        .block 56 (.scalar .unit) (
                          .bind 57 (.scalar .bool) (.memory (.scalar (.comparison .le (.local 54) (.local 53)))) <|
                          .branch (.local 57)
                            ((.jump 55 (.constant (.scalar (.int false 64 (0))))))
                            ((.jump 56 (.constant (.scalar .unit))))
                        ) <|
                        .bind 62 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 53)))) <|
                        .bind 63 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 62) (.constant (.int false 64 (31)))))) <|
                        .bind 64 (.scalar (.int false 64)) (.memory (.scalar (.shiftRight (.local 63) (.constant (.int false 6 (5)))))) <|
                        .bind 67 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .mul .unchecked (.local 64) (.constant (.int false 64 (3)))))) <|
                        .bind 68 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .mul .unchecked (.local 64) (.local 64)))) <|
                        .bind 69 (.scalar (.int false 64)) (.memory (.scalar (.shiftRight (.local 68) (.constant (.int false 6 (9)))))) <|
                        .bind 70 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 67) (.local 69)))) <|
                        .bind 73 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 54)))) <|
                        .bind 74 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 73) (.constant (.int false 64 (31)))))) <|
                        .bind 75 (.scalar (.int false 64)) (.memory (.scalar (.shiftRight (.local 74) (.constant (.int false 6 (5)))))) <|
                        .bind 78 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .mul .unchecked (.local 75) (.constant (.int false 64 (3)))))) <|
                        .bind 79 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .mul .unchecked (.local 75) (.local 75)))) <|
                        .bind 80 (.scalar (.int false 64)) (.memory (.scalar (.shiftRight (.local 79) (.constant (.int false 6 (9)))))) <|
                        .bind 81 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 78) (.local 80)))) <|
                        .bind 83 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 81) (.local 70)))) <|
                        (.jump 55 (.local 83))
                      ) <|
                      .bind 85 (.scalar .unit) (.memory (.store (.local 19) (.local 55))) <|
                      .bind 86 (.scalar .unit) (.memory (.store (.local 17) (.local 45))) <|
                      (.jump 51 (.constant (.scalar .unit)))
                    )
                    ((.jump 51 (.constant (.scalar .unit))))
                ) <|
                (.jump 21 (.constant (.scalar .unit)))
              )
              ((.jump 21 (.constant (.scalar .unit))))
          ) cgBlock93, e8, st8, []⟩⟩, [], .reuse⟩) last →
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_chargeGasAndGrowMem args st .reuse) last := by
    intro last htail
    rw [hstart]; dsimp only [fn_chargeGasAndGrowMem]
    have hnid2' : st2.nextId = st.nextId + 1 := hnid2
    have hnid4' : st4.nextId = st.nextId + 2 := by omega
    have hnid6' : st6.nextId = st.nextId + 3 := by omega
    rw [hnid2'] at halloc3 hst4 hcast4
    rw [hnid4'] at halloc5 hst6
    rw [hnid6'] at halloc7 hst8
    apply mc_bind (prim_argument_eval (args := args) (idx := 0) (v := .pointer regsPtrTy regsAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 1) (v := .pointer memPtrTy memAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 2) (v := u64Val baseCost) rfl (u64_val_valid hbaseLt)) (u64_val_hasType hbaseLt)
    apply mc_bind (prim_argument_eval (args := args) (idx := 3) (v := u256Val off) rfl (u256_val_valid off)) (u256_val_hasType off)
    apply mc_bind (prim_argument_eval (args := args) (idx := 4) (v := u256Val sz) rfl (u256_val_valid sz)) (u256_val_hasType sz)
    apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 5 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hst2) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval halloc3) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 8 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hst4) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast4) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hloadR4) (ptr_val_hasType _ _ _ _)
    apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 11 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64))) hep3_4) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 12 _) (ptr_val_valid _ _ _ _)) hload3_4) (u64_val_hasType hold_lt64)
    apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hloadR4) (ptr_val_hasType _ _ _ _)
    apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 14 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 4 < 2 ^ 64))) hep4_4) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 15 _) (ptr_val_valid _ _ _ _)) hload4_4) (u64_val_hasType hcap_lt64)
    apply mc_bind (prim_alloc_eval halloc5) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 17 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (u64_val_valid hold_lt64)) hst6) unit_val_hasType
    apply mc_bind (prim_alloc_eval halloc7) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 19 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid h0_lt64)) hst8) unit_val_hasType
    exact htail
  -- Split Case A (memCap exceeded) vs Case B (fits)
  by_cases hcapExc : sz ≠ 0 ∧ memCap < off.toNat + sz.toNat
  · rw [ite_eq_left hcapExc]
    have hsz_ne0 : sz.toNat ≠ 0 := fun h => hcapExc.1 (BitVec.eq_of_toNat_eq (by rw [h]; rfl))
    let after := Memory.cleanupReusing st.nextId st8
    refine ⟨after, ?_, cleanupReusing_valid st8 st.nextId hv8,
      preservesHeapBounds_trans hpb_0_8 (preservesHeapBounds_of_cleanupReusing st8 st.nextId),
      cleanupReusing_nextAddress_pos st.nextId st8,
      cleanupReusing_nextAddress_le (hpb_0_8.2 st.nextId (Nat.le_refl _) st.nextAddress hb0),
      fun id hid => by rw [cleanupReusing_lookup_lt st8 st.nextId id hid]; exact hoth_0_8 id hid⟩
    apply hprol
    apply mc_block
    apply mc_bind (prim_cmp_u_eval (op := .ne)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
      (scalar_ref_const_eval h0sc256)
      (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self _ 22 _) (bool_val_valid true))
    apply mc_block
    apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcap_lt64)) hcap_lt64)
      (u256_val_hasType_of_lt64 hcap_lt64)
    by_cases hoff_gt : memCap < off.toNat
    · apply mc_bind (prim_cmp_u_eval (op := .gt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcap_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_block
      apply mc_branch_true (ref_local_eval (env_set_self _ 25 _) (bool_val_valid true))
      apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 26 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 11 < 256))) (u8_val_hasType (by decide))
    · have hoff_le : off.toNat ≤ memCap := by omega
      have hoff_lt64 : off.toNat < 2 ^ 64 := by omega
      have hrem_lt64 : memCap - off.toNat < 2 ^ 64 := by omega
      apply mc_bind (prim_cmp_u_eval (op := .gt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcap_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false))
      apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64)
        (u64_val_hasType hoff_lt64)
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcap_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hoff_lt64))
        hoff_le hrem_lt64) (u64_val_hasType hrem_lt64)
      apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hrem_lt64)) hrem_lt64)
        (u256_val_hasType_of_lt64 hrem_lt64)
      apply mc_bind (prim_cmp_u_eval (op := .gt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hrem_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_jump_hit (ref_local_eval (env_set_self _ 31 _) (bool_val_valid true)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 26 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 11 < 256))) (u8_val_hasType (by decide))
  · -- Case B: fits within memCap
    rw [ite_eq_right hcapExc]
    let growth := extendMemory oldLen [(off, sz)]
    let newLen := oldLen + growth.expandBy
    let totalCost := baseCost + growth.cost
    have hgrowth_eq := extendMemory_single halign off sz
    have hnewLen_le_cap : newLen ≤ memCap := by
      simp only [newLen, growth, hgrowth_eq]
      by_cases hsz0 : sz = 0
      · simp [hsz0]; exact hleCap
      · simp only [hsz0, ↓reduceIte]
        have hfit : off.toNat + sz.toNat ≤ memCap := by
          by_cases h : memCap < off.toNat + sz.toNat
          · exact absurd ⟨hsz0, h⟩ hcapExc
          · omega
        have hceil := ceil32_le_of_le_aligned hfit hcapAlign
        by_cases hle : ceil32 (off.toNat + sz.toNat) ≤ oldLen
        · simp [hle]; exact hleCap
        · simp [hle]; omega
    have hgrowth_cost_lt64 : growth.cost < 2 ^ 64 := by
      simp only [growth, hgrowth_eq]
      by_cases hsz0 : sz = 0
      · simp [hsz0]
      · simp only [hsz0, ↓reduceIte]
        have hfit : off.toNat + sz.toNat ≤ memCap := by
          by_cases h : memCap < off.toNat + sz.toNat
          · exact absurd ⟨hsz0, h⟩ hcapExc
          · omega
        have hceil : ceil32 (off.toNat + sz.toNat) ≤ 0xFFFFFF :=
          Nat.le_trans (ceil32_le_of_le_aligned hfit hcapAlign) hcapLim
        by_cases hle : ceil32 (off.toNat + sz.toNat) ≤ oldLen
        · simp [hle]
        · simp only [hle, ↓reduceIte]
          have hc := memoryGasCost_lt64 hceil; omega
    have hnewLen_lt64 : newLen < 2 ^ 64 := by omega
    have hblk21 : ∃ envB stB,
        envB 0 = some (.pointer regsPtrTy regsAddr) ∧
        envB 2 = some (u64Val baseCost) ∧
        envB 7 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
        envB 10 = some (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 1, 0⟩) ∧
        envB 13 = some (u64Val oldLen) ∧
        envB 17 = some (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩) ∧
        envB 19 = some (.pointer (.pointer true false u64Ty) ⟨st.nextId + 3, 0⟩) ∧
        stB.valid = true ∧ stB.nextId = st8.nextId ∧ stB.nextAddress = st8.nextAddress ∧
        PreservesHeapBounds st stB ∧
        Memory.load stB (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy regsAddr) ∧
        Memory.load stB (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer memPtrTy memAddr) ∧
        Memory.load stB (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩) = .ok (u64Val newLen) ∧
        Memory.load stB (.pointer (.pointer true false u64Ty) ⟨st.nextId + 3, 0⟩) = .ok (u64Val growth.cost) ∧
        (∀ id, id < st.nextId → stB.heap.lookup id = st.heap.lookup id) ∧
        (∀ last,
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨cgBlock93, envB, stB, []⟩⟩, [], .reuse⟩) last →
          Steps Generated.functions (start Generated.functions FunctionId.fn_chargeGasAndGrowMem args st .reuse) last) := by
      by_cases hsz0 : sz = 0
      · have hgrow0 : growth = ⟨0, 0⟩ := by simp [growth, hgrowth_eq, hsz0]
        have hnl : newLen = oldLen := by simp [newLen, hgrow0]
        have hgc : growth.cost = 0 := by simp [hgrow0]
        let eOut := e8 |>.set 22 (.scalar (.bool false)) |>.set 21 (.scalar .unit)
        refine ⟨eOut, st8, by simp [eOut, e8, env_set_ne, env_set_self], by simp [eOut, e8, env_set_ne, env_set_self],
          by simp [eOut, e8, env_set_ne, env_set_self], by simp [eOut, e8, env_set_ne, env_set_self],
          by simp [eOut, e8, env_set_ne, env_set_self], by simp [eOut, e8, env_set_ne, env_set_self],
          by simp [eOut, e8, env_set_ne, env_set_self], hv8, rfl, rfl, hpb_0_8,
          hloadR8, hloadM8, by rw [hnl]; exact hloadNL8, by rw [hgc]; exact hloadEC8', hoth_0_8, ?_⟩
        intro last htail; apply hprol
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ne)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
          (scalar_ref_const_eval h0sc256)
          (by rw [hsz0]; decide)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 22 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact htail
      · have hsz_ne0 : sz.toNat ≠ 0 := fun h => hsz0 (BitVec.eq_of_toNat_eq (by rw [h]; rfl))
        have hfit : off.toNat + sz.toNat ≤ memCap := by
          by_cases h : memCap < off.toNat + sz.toNat
          · exact absurd ⟨hsz0, h⟩ hcapExc
          · omega
        have hoff_le : off.toNat ≤ memCap := by omega
        have hoff_lt64 : off.toNat < 2 ^ 64 := by omega
        have hsz_lt64 : sz.toNat < 2 ^ 64 := by omega
        have hrem_lt64 : memCap - off.toNat < 2 ^ 64 := by omega
        have hend_lt64 : off.toNat + sz.toNat < 2 ^ 64 := by omega
        have hend_lt32 : off.toNat + sz.toNat < 2 ^ 32 := by omega
        have hend31_lt32 : off.toNat + sz.toNat + 31 < 2 ^ 32 := by omega
        have hceil_eq : (off.toNat + sz.toNat + 31) &&& 4294967264 = ceil32 (off.toNat + sz.toNat) :=
          ceil32_eq_bitand (off.toNat + sz.toNat) (by omega)
        let aligned := ceil32 (off.toNat + sz.toNat)
        have haligned_le_cap : aligned ≤ memCap := ceil32_le_of_le_aligned hfit hcapAlign
        have haligned_lt32 : aligned < 2 ^ 32 := by omega
        have haligned_lt64 : aligned < 2 ^ 64 := by omega
        by_cases hgrow : oldLen < aligned
        · have hnotle : ¬ aligned ≤ oldLen := by omega
          have hnl : newLen = aligned := by
            have h1 : growth.expandBy = aligned - oldLen := by simp only [growth, hgrowth_eq, ite_eq_right hsz0, aligned, ite_eq_right hnotle]
            simp only [newLen, h1]; omega
          have hgc : growth.cost = memoryGasCost aligned - memoryGasCost oldLen := by
            simp only [growth, hgrowth_eq, ite_eq_right hsz0, aligned, ite_eq_right hnotle]
          have hold_lt32 : oldLen < 2 ^ 32 := by omega
          have hold31_lt64 : oldLen + 31 < 2 ^ 64 := by omega
          have hnew31_lt64 : aligned + 31 < 2 ^ 64 := by omega
          let ow := (oldLen + 31) / 32
          let nw := (aligned + 31) / 32
          have how_le : ow ≤ 524288 := by omega
          have hnw_le : nw ≤ 524288 := by omega
          have how_lt64 : ow < 2 ^ 64 := by omega
          have hnw_lt64 : nw < 2 ^ 64 := by omega
          have how3_lt64 : ow * 3 < 2 ^ 64 := by omega
          have hnw3_lt64 : nw * 3 < 2 ^ 64 := by omega
          have how2_lt64 : ow * ow < 2 ^ 64 := by
            have := Nat.mul_le_mul how_le how_le; omega
          have hnw2_lt64 : nw * nw < 2 ^ 64 := by
            have := Nat.mul_le_mul hnw_le hnw_le; omega
          have how2d_lt64 : ow * ow / 512 < 2 ^ 64 := by
            have := Nat.div_le_self (ow * ow) 512; omega
          have hnw2d_lt64 : nw * nw / 512 < 2 ^ 64 := by
            have := Nat.div_le_self (nw * nw) 512; omega
          have hoc_eq : ow * 3 + ow * ow / 512 = memoryGasCost oldLen :=
            (memoryGasCost_eq_formula oldLen).symm
          have hnc_eq : nw * 3 + nw * nw / 512 = memoryGasCost aligned :=
            (memoryGasCost_eq_formula aligned).symm
          have hoc_lt64 : ow * 3 + ow * ow / 512 < 2 ^ 64 := by
            rw [hoc_eq]; exact memoryGasCost_lt64 (by omega)
          have hnc_lt64 : nw * 3 + nw * nw / 512 < 2 ^ 64 := by
            rw [hnc_eq]; exact memoryGasCost_lt64 (by omega)
          have hoc_le_nc : ow * 3 + ow * ow / 512 ≤ nw * 3 + nw * nw / 512 := by
            rw [hoc_eq, hnc_eq]; exact memoryGasCost_mono (by omega)
          have hdiff_eq : (nw * 3 + nw * nw / 512) - (ow * 3 + ow * ow / 512) = growth.cost := by
            rw [hoc_eq, hnc_eq, hgc]
          have hdiff_lt64 : (nw * 3 + nw * nw / 512) - (ow * 3 + ow * ow / 512) < 2 ^ 64 := by omega
          obtain ⟨st9, hst9, hv9, hnid9, hna9, hload9, _, hoth9, _, _⟩ :=
            store_word8_root_ok st8 (st.nextId + 3) u64Ty (u64Val ((nw * 3 + nw * nw / 512) - (ow * 3 + ow * ow / 512)))
              rfl hv8 (u64_val_valid hdiff_lt64) rfl rfl rfl rfl hcellEC8'
          have hcellNL9 : ∃ cell, st9.heap.lookup (st.nextId + 2) = some cell ∧ cell.type = u64Ty ∧ cell.writable = true := by
            obtain ⟨c, hlu, hty, hwr⟩ := hcellNL8
            exact ⟨c, by rw [hoth9 (st.nextId + 2) (by omega)]; exact hlu, hty, hwr⟩
          obtain ⟨st10, hst10, hv10, hnid10, hna10, hload10, _, hoth10, _, _⟩ :=
            store_word8_root_ok st9 (st.nextId + 2) u64Ty (u64Val aligned)
              rfl hv9 (u64_val_valid haligned_lt64) rfl rfl rfl rfl hcellNL9
          have hpb_0_10 : PreservesHeapBounds st st10 :=
            preservesHeapBounds_trans hpb_0_8
              (preservesHeapBounds_trans (preservesHeapBounds_of_store hst9) (preservesHeapBounds_of_store hst10))
          have hoth_0_10 : ∀ id, id < st.nextId → st10.heap.lookup id = st.heap.lookup id := by
            intro id hid; rw [hoth10 id (by omega), hoth9 id (by omega)]; exact hoth_0_8 id hid
          have hloadR10 : Memory.load st10 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy regsAddr) := by
            rw [Memory.load_eq_of_lookup st8 st10 false false regsPtrTy ⟨st.nextId, 0⟩ (by rw [hoth10 st.nextId (by omega), hoth9 st.nextId (by omega)])]; exact hloadR8
          have hloadM10 : Memory.load st10 (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
            rw [Memory.load_eq_of_lookup st8 st10 false false memPtrTy ⟨st.nextId + 1, 0⟩ (by rw [hoth10 (st.nextId + 1) (by omega), hoth9 (st.nextId + 1) (by omega)])]; exact hloadM8
          have hloadEC10 : Memory.load st10 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 3, 0⟩) = .ok (u64Val growth.cost) := by
            rw [Memory.load_eq_of_lookup st9 st10 true false u64Ty ⟨st.nextId + 3, 0⟩ (hoth10 (st.nextId + 3) (by omega)), ← hdiff_eq]; exact hload9
          have hloadNL10 : Memory.load st10 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩) = .ok (u64Val newLen) := by
            rw [hnl]; exact hload10
          let eOut := e8 |>.set 22 (.scalar (.bool true)) |>.set 24 (.scalar (.int false 256 memCap))
            |>.set 25 (.scalar (.bool false)) |>.set 28 (u64Val off.toNat)
            |>.set 29 (u64Val (memCap - off.toNat)) |>.set 30 (.scalar (.int false 256 ((memCap - off.toNat : Nat) : Int)))
            |>.set 31 (.scalar (.bool false)) |>.set 26 (.scalar (.bool false)) |>.set 23 (.scalar .unit)
            |>.set 37 (u64Val off.toNat) |>.set 38 (u64Val sz.toNat) |>.set 39 (u64Val (off.toNat + sz.toNat))
            |>.set 40 (u32Val (off.toNat + sz.toNat)) |>.set 42 (u32Val (off.toNat + sz.toNat + 31))
            |>.set 43 (u32Val aligned) |>.set 45 (u64Val aligned)
            |>.set 47 (.scalar (.bool false)) |>.set 46 (.scalar .unit) |>.set 52 (.scalar (.bool true))
            |>.set 53 (u32Val oldLen) |>.set 54 (u32Val aligned) |>.set 57 (.scalar (.bool false))
            |>.set 56 (.scalar .unit) |>.set 62 (u64Val oldLen) |>.set 63 (u64Val (oldLen + 31))
            |>.set 64 (u64Val ow) |>.set 67 (u64Val (ow * 3)) |>.set 68 (u64Val (ow * ow))
            |>.set 69 (u64Val (ow * ow / 512)) |>.set 70 (u64Val (ow * 3 + ow * ow / 512))
            |>.set 73 (u64Val aligned) |>.set 74 (u64Val (aligned + 31)) |>.set 75 (u64Val nw)
            |>.set 78 (u64Val (nw * 3)) |>.set 79 (u64Val (nw * nw)) |>.set 80 (u64Val (nw * nw / 512))
            |>.set 81 (u64Val (nw * 3 + nw * nw / 512))
            |>.set 83 (u64Val ((nw * 3 + nw * nw / 512) - (ow * 3 + ow * ow / 512)))
            |>.set 55 (u64Val ((nw * 3 + nw * nw / 512) - (ow * 3 + ow * ow / 512)))
            |>.set 85 (.scalar .unit) |>.set 86 (.scalar .unit) |>.set 51 (.scalar .unit) |>.set 21 (.scalar .unit)
          refine ⟨eOut, st10, by simp [eOut, e8, env_set_ne, env_set_self], by simp [eOut, e8, env_set_ne, env_set_self],
            by simp [eOut, e8, env_set_ne, env_set_self], by simp [eOut, e8, env_set_ne, env_set_self],
            by simp [eOut, e8, env_set_ne, env_set_self], by simp [eOut, e8, env_set_ne, env_set_self],
            by simp [eOut, e8, env_set_ne, env_set_self], hv10, by omega, by omega, hpb_0_10,
            hloadR10, hloadM10, hloadNL10, hloadEC10, hoth_0_10, ?_⟩
          intro last htail; apply hprol
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .ne)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
            (scalar_ref_const_eval h0sc256)
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 22 _) (bool_val_valid true))
          apply mc_block
          apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcap_lt64)) hcap_lt64)
            (u256_val_hasType_of_lt64 hcap_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcap_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_block
          apply mc_branch_false (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false))
          apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64)
            (u64_val_hasType hoff_lt64)
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcap_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hoff_lt64))
            hoff_le hrem_lt64) (u64_val_hasType hrem_lt64)
          apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hrem_lt64)) hrem_lt64)
            (u256_val_hasType_of_lt64 hrem_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hrem_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 31 _) (bool_val_valid false)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 26 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64)
            (u64_val_hasType hoff_lt64)
          apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz)) hsz_lt64)
            (u64_val_hasType hsz_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hoff_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hsz_lt64))
            hend_lt64) (u64_val_hasType hend_lt64)
          apply mc_bind (prim_cast_nat_eval (m := 32)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hend_lt64)) hend_lt32)
            (u32_val_hasType hend_lt32)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u32Val])) (u32_scalar_valid hend_lt32))
            (scalar_ref_const_eval (u32_scalar_valid (by omega : 31 < 2 ^ 32))) hend31_lt32)
            (u32_val_hasType hend31_lt32)
          apply mc_bind (prim_bitAnd_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u32Val])) (u32_scalar_valid hend31_lt32))
            (scalar_ref_const_eval (u32_scalar_valid (by omega : 4294967264 < 2 ^ 32))) hceil_eq) (u32_val_hasType haligned_lt32)
          apply mc_bind (prim_cast_nat_eval (m := 64)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u32Val, aligned])) (u32_scalar_valid haligned_lt32)) haligned_lt64)
            (u64_val_hasType haligned_lt64)
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid haligned_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcap_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 47 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid haligned_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hold_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 52 _) (bool_val_valid true))
          apply mc_bind (prim_cast_nat_eval (m := 32)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hold_lt64)) hold_lt32)
            (u32_val_hasType hold_lt32)
          apply mc_bind (prim_cast_nat_eval (m := 32)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid haligned_lt64)) haligned_lt32)
            (u32_val_hasType haligned_lt32)
          apply mc_block
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .le)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u32Val])) (u32_scalar_valid haligned_lt32))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u32Val])) (u32_scalar_valid hold_lt32))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 57 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          -- old cost
          apply mc_bind (prim_cast_nat_eval (m := 64)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u32Val])) (u32_scalar_valid hold_lt32)) hold_lt64)
            (u64_val_hasType hold_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hold_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 31 < 2 ^ 64))) hold31_lt64)
            (u64_val_hasType hold31_lt64)
          apply mc_bind (prim_shr_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hold31_lt64))
            (scalar_ref_const_eval (u6_scalar_valid (by decide : 5 < 64))) (by decide) rfl (by decide) hold31_lt64
            (show (oldLen + 31) / 2 ^ 5 = ow from rfl))
            (u64_val_hasType how_lt64)
          apply mc_bind (prim_mul_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid how_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64))) how3_lt64)
            (u64_val_hasType how3_lt64)
          apply mc_bind (prim_mul_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid how_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid how_lt64))
            how2_lt64) (u64_val_hasType how2_lt64)
          apply mc_bind (prim_shr_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid how2_lt64))
            (scalar_ref_const_eval (u6_scalar_valid (by decide : 9 < 64))) (by decide) rfl (by decide) how2_lt64
            (show ow * ow / 2 ^ 9 = ow * ow / 512 from rfl))
            (u64_val_hasType how2d_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid how3_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid how2d_lt64))
            hoc_lt64) (u64_val_hasType hoc_lt64)
          -- new cost
          apply mc_bind (prim_cast_nat_eval (m := 64)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u32Val])) (u32_scalar_valid haligned_lt32)) haligned_lt64)
            (u64_val_hasType haligned_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid haligned_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 31 < 2 ^ 64))) hnew31_lt64)
            (u64_val_hasType hnew31_lt64)
          apply mc_bind (prim_shr_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hnew31_lt64))
            (scalar_ref_const_eval (u6_scalar_valid (by decide : 5 < 64))) (by decide) rfl (by decide) hnew31_lt64
            (show (aligned + 31) / 2 ^ 5 = nw from rfl))
            (u64_val_hasType hnw_lt64)
          apply mc_bind (prim_mul_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hnw_lt64))
            (scalar_ref_const_eval (u64_scalar_valid (by omega : 3 < 2 ^ 64))) hnw3_lt64)
            (u64_val_hasType hnw3_lt64)
          apply mc_bind (prim_mul_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hnw_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hnw_lt64))
            hnw2_lt64) (u64_val_hasType hnw2_lt64)
          apply mc_bind (prim_shr_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hnw2_lt64))
            (scalar_ref_const_eval (u6_scalar_valid (by decide : 9 < 64))) (by decide) rfl (by decide) hnw2_lt64
            (show nw * nw / 2 ^ 9 = nw * nw / 512 from rfl))
            (u64_val_hasType hnw2d_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hnw3_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hnw2d_lt64))
            hnc_lt64) (u64_val_hasType hnc_lt64)
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hnc_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hoc_lt64))
            hoc_le_nc hdiff_lt64) (u64_val_hasType hdiff_lt64)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 83 _) (u64_val_valid hdiff_lt64)) (u64_val_hasType hdiff_lt64)
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [e8, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 55 _) (u64_val_valid hdiff_lt64)) hst9) unit_val_hasType
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [e8, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid haligned_lt64)) hst10) unit_val_hasType
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          exact htail
        · have hle_old : aligned ≤ oldLen := by omega
          have hgrow0 : growth = ⟨0, 0⟩ := by simp only [growth, hgrowth_eq, ite_eq_right hsz0, aligned, ite_eq_left hle_old]
          have hnl : newLen = oldLen := by simp [newLen, hgrow0]
          have hgc : growth.cost = 0 := by simp [hgrow0]
          let eOut := e8 |>.set 22 (.scalar (.bool true)) |>.set 24 (.scalar (.int false 256 memCap))
            |>.set 25 (.scalar (.bool false)) |>.set 28 (u64Val off.toNat)
            |>.set 29 (u64Val (memCap - off.toNat)) |>.set 30 (.scalar (.int false 256 ((memCap - off.toNat : Nat) : Int)))
            |>.set 31 (.scalar (.bool false)) |>.set 26 (.scalar (.bool false)) |>.set 23 (.scalar .unit)
            |>.set 37 (u64Val off.toNat) |>.set 38 (u64Val sz.toNat) |>.set 39 (u64Val (off.toNat + sz.toNat))
            |>.set 40 (u32Val (off.toNat + sz.toNat)) |>.set 42 (u32Val (off.toNat + sz.toNat + 31))
            |>.set 43 (u32Val aligned) |>.set 45 (u64Val aligned)
            |>.set 47 (.scalar (.bool false)) |>.set 46 (.scalar .unit) |>.set 52 (.scalar (.bool false))
            |>.set 51 (.scalar .unit) |>.set 21 (.scalar .unit)
          refine ⟨eOut, st8, by simp [eOut, e8, env_set_ne, env_set_self], by simp [eOut, e8, env_set_ne, env_set_self],
            by simp [eOut, e8, env_set_ne, env_set_self], by simp [eOut, e8, env_set_ne, env_set_self],
            by simp [eOut, e8, env_set_ne, env_set_self], by simp [eOut, e8, env_set_ne, env_set_self],
            by simp [eOut, e8, env_set_ne, env_set_self], hv8, rfl, rfl, hpb_0_8,
            hloadR8, hloadM8, by rw [hnl]; exact hloadNL8, by rw [hgc]; exact hloadEC8', hoth_0_8, ?_⟩
          intro last htail; apply hprol
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .ne)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
            (scalar_ref_const_eval h0sc256)
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 22 _) (bool_val_valid true))
          apply mc_block
          apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcap_lt64)) hcap_lt64)
            (u256_val_hasType_of_lt64 hcap_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hcap_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_block
          apply mc_branch_false (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false))
          apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64)
            (u64_val_hasType hoff_lt64)
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcap_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hoff_lt64))
            hoff_le hrem_lt64) (u64_val_hasType hrem_lt64)
          apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hrem_lt64)) hrem_lt64)
            (u256_val_hasType_of_lt64 hrem_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hrem_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 31 _) (bool_val_valid false)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 26 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid off)) hoff_lt64)
            (u64_val_hasType hoff_lt64)
          apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u256Val])) (u256_scalar_valid sz)) hsz_lt64)
            (u64_val_hasType hsz_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hoff_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hsz_lt64))
            hend_lt64) (u64_val_hasType hend_lt64)
          apply mc_bind (prim_cast_nat_eval (m := 32)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hend_lt64)) hend_lt32)
            (u32_val_hasType hend_lt32)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u32Val])) (u32_scalar_valid hend_lt32))
            (scalar_ref_const_eval (u32_scalar_valid (by omega : 31 < 2 ^ 32))) hend31_lt32)
            (u32_val_hasType hend31_lt32)
          apply mc_bind (prim_bitAnd_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u32Val])) (u32_scalar_valid hend31_lt32))
            (scalar_ref_const_eval (u32_scalar_valid (by omega : 4294967264 < 2 ^ 32))) hceil_eq) (u32_val_hasType haligned_lt32)
          apply mc_bind (prim_cast_nat_eval (m := 64)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u32Val, aligned])) (u32_scalar_valid haligned_lt32)) haligned_lt64)
            (u64_val_hasType haligned_lt64)
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid haligned_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hcap_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 47 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_block
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid haligned_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hold_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 52 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          exact htail
    -- Block 93
    obtain ⟨envB, stB, heB0, heB2, heB7, heB10, heB13, heB17, heB19,
      hvB, hnidB, hnaB, hpbB, hloadRB, hloadMB, hloadNLB, hloadECB, hothB, htoB⟩ := hblk21
    have hregsB : RegsRegion stB regsAddr := regsRegion_of_lookup_eq hregs (hothB _ hregs_lt)
    have hmemB : ByteArray.Region stB ⟨memAddr, memCap⟩ true := byteRegion_of_lookup_eq hmem (hothB _ hmem_lt)
    have hepGasB : Memory.elementPointer stB (.pointer regsPtrTy regsAddr) 2 =
        .ok (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩) :=
      regs_elementPointer hvB hregsB (by decide)
    have hloadGasB : Memory.load stB (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩) =
        .ok (u64Val gas) := by
      rw [load_eq_of_lookup' (hothB regsAddr.allocation hregs_lt)]; exact hgasLoad
    by_cases hoog : gas < totalCost
    · rw [ite_eq_left hoog]
      have hheadB : stB.nextAddress + 32 < Memory.addressLimit := by omega
      obtain ⟨stH, hstepsH, hvH, _, _, hregsH, hgas0H, hothRegH, hothH⟩ :=
        call_haltError stB regsAddr 4 hvB (by omega) hheadB hregsB (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hvAfter : after.valid = true := cleanupReusing_valid stH st.nextId hvH
      have hregsAfter : RegsRegion after regsAddr :=
        regsRegion_of_lookup_eq hregsH (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)
      have hgas0After : Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val 0) := by
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      refine ⟨after, ?_, hvAfter, hregsAfter, hgas0After, ?_, ?_⟩
      · apply htoB; dsimp only [cgBlock93]
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval heB7 (ptr_val_valid _ _ _ _)) hloadRB) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 94 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) hepGasB) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 95 _) (ptr_val_valid _ _ _ _)) hloadGasB) (u64_val_hasType hgasLt)
        by_cases hbaseGt : gas < baseCost
        · apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, heB2, u64Val])) (u64_scalar_valid hbaseLt))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hgasLt))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_block
          apply mc_branch_true (ref_local_eval (env_set_self _ 97 _) (bool_val_valid true))
          apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 98 _) (bool_val_valid true))
          apply mc_call (mapM_eval2 (ref_local_eval (by simp [env_set_ne, heB0]) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u8_val_valid (by decide : 4 < 256))))
            hstepsH (u8_val_hasType (by decide))
          exact mc_ret_top (ref_local_eval (env_set_self _ 108 _) (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))
        · have hbaseLe : baseCost ≤ gas := by omega
          have hremG_lt : gas - baseCost < 2 ^ 64 := by omega
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, heB2, u64Val])) (u64_scalar_valid hbaseLt))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hgasLt))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_block
          apply mc_branch_false (ref_local_eval (env_set_self _ 97 _) (bool_val_valid false))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, heB19]) (ptr_val_valid _ _ _ _)) hloadECB) (u64_val_hasType hgrowth_cost_lt64)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, heB7]) (ptr_val_valid _ _ _ _)) hloadRB) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 101 _) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) hepGasB) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 102 _) (ptr_val_valid _ _ _ _)) hloadGasB) (u64_val_hasType hgasLt)
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hgasLt))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, heB2, u64Val])) (u64_scalar_valid hbaseLt))
            hbaseLe hremG_lt) (u64_val_hasType hremG_lt)
          apply mc_bind (prim_cmp_u_eval (op := .gt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hgrowth_cost_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hremG_lt))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_jump_hit (ref_local_eval (env_set_self _ 105 _) (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 98 _) (bool_val_valid true))
          apply mc_call (mapM_eval2 (ref_local_eval (by simp [env_set_ne, heB0]) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u8_val_valid (by decide : 4 < 256))))
            hstepsH (u8_val_hasType (by decide))
          exact mc_ret_top (ref_local_eval (env_set_self _ 108 _) (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide))
      · intro r _ hne
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt),
          hothRegH r hne,
          load_eq_of_lookup' (hothB _ hregs_lt)]
      · intro id hid hne
        rw [cleanupReusing_lookup_lt stH st.nextId id hid, hothH id (by omega) hne, hothB id hid]
    · -- Success: `totalCost ≤ gas`
      rw [ite_eq_right hoog]
      have htotLe : totalCost ≤ gas := by omega
      have htotLt : totalCost < 2 ^ 64 := by omega
      have hremG_lt : gas - baseCost < 2 ^ 64 := by omega
      have hnewGas_lt : gas - totalCost < 2 ^ 64 := by omega
      obtain ⟨stG, hstG, hvG, hnidG, hnaG, hregsG, hgasG, hothRegG, hothAG⟩ :=
        regs_store_ok hvB hregsB (by decide : 2 < regCount) hnewGas_lt
      obtain ⟨stI0, stI, hallocI, hstI, hvI, hnidI, hnaI, hposI, hloadI, hcellI, hothI, hpbI⟩ :=
        alloc_store_u64 oldLen hvG (by omega) (by omega) hold_lt64
      have hnidG_eq : stG.nextId = st.nextId + 4 := by omega
      rw [hnidG_eq] at hallocI hstI hloadI hcellI
      have hmemI : ByteArray.Region stI ⟨memAddr, memCap⟩ true :=
        byteRegion_of_lookup_eq hmemB (by rw [hothI memAddr.allocation (by omega), hothAG memAddr.allocation hdisj.symm])
      have hloadMI : Memory.load stI (.pointer (.pointer false false memPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
        rw [Memory.load_eq_of_lookup stB stI false false memPtrTy ⟨st.nextId + 1, 0⟩
          (by rw [hothI (st.nextId + 1) (by omega), hothAG (st.nextId + 1) (by omega)])]; exact hloadMB
      have hloadNLI : Memory.load stI (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩) = .ok (u64Val newLen) := by
        rw [Memory.load_eq_of_lookup stB stI true false u64Ty ⟨st.nextId + 2, 0⟩
          (by rw [hothI (st.nextId + 2) (by omega), hothAG (st.nextId + 2) (by omega)])]; exact hloadNLB
      have hloadI' : Memory.load stI (.pointer (.pointer true false u64Ty) ⟨st.nextId + 4, 0⟩) = .ok (u64Val (newLen - (newLen - oldLen))) := by
        rw [show newLen - (newLen - oldLen) = oldLen by omega]; exact hloadI
      let ePreLoop := envB
        |>.set 94 (.pointer regsPtrTy regsAddr)
        |>.set 95 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩)
        |>.set 96 (u64Val gas) |>.set 97 (.scalar (.bool false))
        |>.set 100 (u64Val growth.cost) |>.set 101 (.pointer regsPtrTy regsAddr)
        |>.set 102 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩)
        |>.set 103 (u64Val gas) |>.set 104 (u64Val (gas - baseCost))
        |>.set 105 (.scalar (.bool false)) |>.set 98 (.scalar (.bool false))
        |>.set 93 (.scalar .unit) |>.set 112 (.pointer regsPtrTy regsAddr)
        |>.set 113 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩)
        |>.set 114 (u64Val gas) |>.set 115 (u64Val growth.cost)
        |>.set 116 (u64Val totalCost) |>.set 117 (u64Val (gas - totalCost))
        |>.set 118 (.scalar .unit)
        |>.set 119 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 4, 0⟩)
        |>.set 120 (u64Val oldLen) |>.set 121 (.scalar .unit)
        |>.set 122 (u64Val newLen) |>.set 123 (u64Val newLen)
      obtain ⟨envEnd, stL, heEnd7, heEnd17, hloop, hvL, hnidL, hnaL, hhbL, hmemL,
        hzeroL, hltL, hgeL, hothL⟩ :=
        cg_zero_loop u8Ty st.nextId args [] [] st.nextId (st.nextId + 1) (st.nextId + 2) (st.nextId + 4)
          memAddr memCap newLen hnewLen_le_cap hcapLim (by omega) (by omega) (by omega)
          (newLen - oldLen) ePreLoop stI (by omega)
          (by simp [ePreLoop, env_set_ne, heB7]) (by simp [ePreLoop, env_set_ne, heB10]) (by simp [ePreLoop, env_set_ne, heB17])
          (by simp [ePreLoop, env_set_ne, env_set_self]) (by simp [ePreLoop, env_set_self])
          hvI hmemI hloadMI hcellI hloadI'
      have hregsL : RegsRegion stL regsAddr :=
        regsRegion_of_lookup_eq hregsG (by rw [hothL regsAddr.allocation hdisj (by omega), hothI regsAddr.allocation (by omega)])
      have hloadRL : Memory.load stL (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy regsAddr) := by
        rw [Memory.load_eq_of_lookup stB stL false false regsPtrTy ⟨st.nextId, 0⟩
          (by rw [hothL st.nextId (by omega) (by omega), hothI st.nextId (by omega), hothAG st.nextId (by omega)])]
        exact hloadRB
      have hloadNLL : Memory.load stL (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩) = .ok (u64Val newLen) := by
        rw [Memory.load_eq_of_lookup stI stL true false u64Ty ⟨st.nextId + 2, 0⟩ (hothL (st.nextId + 2) (by omega) (by omega))]; exact hloadNLI
      have hep3L : Memory.elementPointer stL (.pointer regsPtrTy regsAddr) 3 =
          .ok (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 3⟩) :=
        regs_elementPointer hvL hregsL (by decide)
      obtain ⟨stF, hstF, hvF, hnidF, hnaF, hregsF, hmemLenF, hothRegF, hothAF⟩ :=
        regs_store_ok hvL hregsL (by decide : 3 < regCount) hnewLen_lt64
      have hpb_0_F : PreservesHeapBounds st stF :=
        preservesHeapBounds_trans hpbB
          (preservesHeapBounds_trans (preservesHeapBounds_of_store hstG)
            (preservesHeapBounds_trans hpbI
              (preservesHeapBounds_trans ⟨by omega, fun m _ c hb => hhbL m c hb⟩
                (preservesHeapBounds_of_store hstF))))
      let after := Memory.cleanupReusing st.nextId stF
      have hvAfter : after.valid = true := cleanupReusing_valid stF st.nextId hvF
      have hpbAfter : PreservesHeapBounds st after :=
        preservesHeapBounds_trans hpb_0_F (preservesHeapBounds_of_cleanupReusing stF st.nextId)
      have hregsAfter : RegsRegion after regsAddr :=
        regsRegion_of_lookup_eq hregsF (cleanupReusing_lookup_lt stF st.nextId _ hregs_lt)
      have hmemAfter : ByteArray.Region after ⟨memAddr, memCap⟩ true :=
        byteRegion_of_lookup_eq hmemL (by rw [cleanupReusing_lookup_lt stF st.nextId _ hmem_lt, hothAF memAddr.allocation hdisj.symm])
      refine ⟨after, ?_, hvAfter, hpbAfter,
        cleanupReusing_nextAddress_pos st.nextId stF,
        cleanupReusing_nextAddress_le (hpb_0_F.2 st.nextId (Nat.le_refl _) st.nextAddress hb0),
        hregsAfter, hmemAfter, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · apply htoB; dsimp only [cgBlock93]
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval heB7 (ptr_val_valid _ _ _ _)) hloadRB) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 94 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) hepGasB) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 95 _) (ptr_val_valid _ _ _ _)) hloadGasB) (u64_val_hasType hgasLt)
        apply mc_bind (prim_cmp_u_eval (op := .gt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, heB2, u64Val])) (u64_scalar_valid hbaseLt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hgasLt))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_block
        apply mc_branch_false (ref_local_eval (env_set_self _ 97 _) (bool_val_valid false))
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, heB19]) (ptr_val_valid _ _ _ _)) hloadECB) (u64_val_hasType hgrowth_cost_lt64)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, heB7]) (ptr_val_valid _ _ _ _)) hloadRB) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 101 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) hepGasB) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 102 _) (ptr_val_valid _ _ _ _)) hloadGasB) (u64_val_hasType hgasLt)
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hgasLt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, heB2, u64Val])) (u64_scalar_valid hbaseLt))
          (by omega) hremG_lt) (u64_val_hasType hremG_lt)
        apply mc_bind (prim_cmp_u_eval (op := .gt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hgrowth_cost_lt64))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hremG_lt))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_jump_hit (ref_local_eval (env_set_self _ 105 _) (bool_val_valid false)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 98 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, heB7]) (ptr_val_valid _ _ _ _)) hloadRB) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 112 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) hepGasB) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 113 _) (ptr_val_valid _ _ _ _)) hloadGasB) (u64_val_hasType hgasLt)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, heB19]) (ptr_val_valid _ _ _ _)) hloadECB) (u64_val_hasType hgrowth_cost_lt64)
        apply mc_bind (prim_add_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, heB2, u64Val])) (u64_scalar_valid hbaseLt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hgrowth_cost_lt64))
          htotLt) (u64_val_hasType htotLt)
        apply mc_bind (prim_sub_nat_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hgasLt))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, totalCost])) (u64_scalar_valid htotLt))
          htotLe hnewGas_lt) (u64_val_hasType hnewGas_lt)
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 117 _) (u64_val_valid hnewGas_lt)) hstG) unit_val_hasType
        apply mc_bind (prim_alloc_eval hallocI) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_cast_nat_eval (m := 64)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, heB13, u64Val])) (u64_scalar_valid hold_lt64)) hold_lt64)
          (u64_val_hasType hold_lt64)
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 120 _) (u64_val_valid hold_lt64)) hstI) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, heB17]) (ptr_val_valid _ _ _ _)) hloadNLI) (u64_val_hasType hnewLen_lt64)
        apply mc_bind (prim_cast_nat_eval (m := 64)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hnewLen_lt64)) hnewLen_lt64)
          (u64_val_hasType hnewLen_lt64)
        apply mc_block
        apply mc_loop
        apply mc_trans hloop
        dsimp only [cgAfterLoop]
        apply mc_bind (prim_load_eval (ref_local_eval heEnd7 (ptr_val_valid _ _ _ _)) hloadRL) (ptr_val_hasType _ _ _ _)
        apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 144 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by omega : 3 < 2 ^ 64))) hep3L) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, heEnd17]) (ptr_val_valid _ _ _ _)) hloadNLL) (u64_val_hasType hnewLen_lt64)
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self _ 146 _) (u64_val_valid hnewLen_lt64)) hstF) unit_val_hasType
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 0 < 256))) (u8_val_hasType (by decide))
      · rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stF st.nextId _ hregs_lt),
          hothRegF 2 (by decide),
          load_eq_of_lookup' (show stL.heap.lookup regsAddr.allocation = stG.heap.lookup regsAddr.allocation by
            rw [hothL regsAddr.allocation hdisj (by omega), hothI regsAddr.allocation (by omega)])]
        exact hgasG
      · rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stF st.nextId _ hregs_lt)]
        exact hmemLenF
      · intro r _ hne2 hne3
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stF st.nextId _ hregs_lt),
          hothRegF r hne3,
          load_eq_of_lookup' (show stL.heap.lookup regsAddr.allocation = stG.heap.lookup regsAddr.allocation by
            rw [hothL regsAddr.allocation hdisj (by omega), hothI regsAddr.allocation (by omega)]),
          hothRegG r hne2,
          load_eq_of_lookup' (hothB _ hregs_lt)]
      · intro j hj1 hj2
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stF st.nextId _ hmem_lt),
          load_eq_of_lookup' (hothAF memAddr.allocation hdisj.symm)]
        exact hzeroL j (by omega) hj2
      · intro j hj
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stF st.nextId _ hmem_lt),
          load_eq_of_lookup' (hothAF memAddr.allocation hdisj.symm),
          hltL j (by omega),
          load_eq_of_lookup' (show stI.heap.lookup memAddr.allocation = st.heap.lookup memAddr.allocation by
            rw [hothI memAddr.allocation (by omega), hothAG memAddr.allocation hdisj.symm, hothB _ hmem_lt])]
      · intro j hj
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stF st.nextId _ hmem_lt),
          load_eq_of_lookup' (hothAF memAddr.allocation hdisj.symm),
          hgeL j hj,
          load_eq_of_lookup' (show stI.heap.lookup memAddr.allocation = st.heap.lookup memAddr.allocation by
            rw [hothI memAddr.allocation (by omega), hothAG memAddr.allocation hdisj.symm, hothB _ hmem_lt])]
      · intro id hid hneR hneM
        rw [cleanupReusing_lookup_lt stF st.nextId id hid, hothAF id hneR,
          hothL id hneM (by omega), hothI id (by omega), hothAG id hneR, hothB id hid]

/-! ## Function 18: `fn_storeBeWord` -/

private theorem fn_storeBeWord_lookup :
    Generated.functions[FunctionId.fn_storeBeWord]? = some fn_storeBeWord := rfl

private abbrev sbwLoopBody : Code :=
  .block 10 (.scalar .unit) (
    .bind 11 (.scalar (.int false 64)) (.memory (.load (.local 6))) <|
    .bind 12 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 11) (.constant (.int false 64 (32)))))) <|
    .branch (.local 12)
      (
        .bind 14 (.scalar (.int false 64)) (.memory (.load (.local 6))) <|
        .bind 15 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.constant (.int false 64 (31))) (.local 14)))) <|
        .bind 16 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .mul .unchecked (.local 15) (.constant (.int false 64 (8)))))) <|
        .bind 17 (.scalar (.int false 8)) (.memory (.scalar (.cast .unchecked (.int false 8) (.local 16)))) <|
        .bind 18 (.scalar (.int false 256)) (.memory (.scalar (.shiftRight (.local 2) (.local 17)))) <|
        .bind 19 (.scalar (.int false 256)) (.memory (.scalar (.bitAnd (.local 18) (.constant (.int false 256 (255)))))) <|
        .bind 20 (.scalar (.int false 64)) (.memory (.load (.local 6))) <|
        .bind 21 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 1) (.local 20)))) <|
        .bind 22 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 21)))) <|
        .bind 23 (.pointer true true (.scalar (.int false 8))) (.memory (.load (.local 5))) <|
        .bind 24 (.pointer true false (.scalar (.int false 8))) (.memory (.elementPointer (.local 23) (.local 22))) <|
        .bind 25 (.scalar (.int false 8)) (.memory (.scalar (.cast .unchecked (.int false 8) (.local 19)))) <|
        .bind 26 (.scalar .unit) (.memory (.store (.local 24) (.local 25))) <|
        .bind 28 (.scalar (.int false 64)) (.memory (.load (.local 6))) <|
        .bind 29 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 28) (.constant (.int false 64 (1)))))) <|
        .bind 30 (.scalar .unit) (.memory (.store (.local 6) (.local 29))) <|
        (.jump 10 (.constant (.scalar .unit)))
      )
      (
        (.jump 8 (.constant (.scalar .unit)))
      )
  ) (.repeat rfl 9)

private theorem sbw_loop
    (retTy : Ty) (mark : Nat) (args : List Value)
    (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)) (callers : List Caller)
    (idM idI : Nat) (memAddr : Address) (memCap off : Nat) (w : U256)
    (hfit : off + 32 ≤ memCap) (hmemCap : memCap ≤ 0xFFFFFF)
    (hdisj_MR : idM ≠ memAddr.allocation)
    (hdisj_IR : idI ≠ memAddr.allocation)
    (hdisj_IM : idI ≠ idM) :
    ∀ (rem : Nat) (env : MemoryAir.Env) (st : State),
      let idx := 32 - rem
      rem ≤ 32 →
      env 1 = some (u64Val off) →
      env 2 = some (u256Val w) →
      env 5 = some (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) →
      env 6 = some (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) →
      st.valid = true →
      ByteArray.Region st ⟨memAddr, memCap⟩ true →
      Memory.load st (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) = .ok (.pointer memPtrTy memAddr) →
      (∃ cell, st.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true) →
      Memory.load st (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val idx) →
      ∃ envEnd stEnd,
        Steps Generated.functions
          (.suspended ⟨⟨retTy, mark, args, ⟨sbwLoopBody, env, st,
            .loop 9 sbwLoopBody :: .block 8 (.scalar .unit) (.ret (.constant (.scalar .unit))) :: frames⟩⟩, callers, .reuse⟩)
          (.suspended ⟨⟨retTy, mark, args, ⟨.ret (.constant (.scalar .unit)), envEnd, stEnd, frames⟩⟩, callers, .reuse⟩) ∧
        stEnd.valid = true ∧
        stEnd.nextId = st.nextId ∧
        stEnd.nextAddress = st.nextAddress ∧
        (∀ m c, HeapBoundedBy st.heap m c → HeapBoundedBy stEnd.heap m c) ∧
        ByteArray.Region stEnd ⟨memAddr, memCap⟩ true ∧
        (∀ i, idx ≤ i → i < 32 →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (off + i)⟩) =
            .ok (u8Val (byteAt (wordBytes w) i).toNat)) ∧
        (∀ j, ¬ (off + idx ≤ j ∧ j < off + 32) →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
          Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
        (∀ id, id ≠ memAddr.allocation → id ≠ idI → stEnd.heap.lookup id = st.heap.lookup id) := by
  intro rem
  induction rem with
  | zero =>
    intro env st; dsimp only; intro _ _ _ _ he6 hv hmem _ _ hloadI
    let eEnd := env |>.set 11 (u64Val 32) |>.set 12 (.scalar (.bool false)) |>.set 8 (.scalar .unit)
    refine ⟨eEnd, st, ?_, hv, rfl, rfl, fun _ _ h => h, hmem, fun _ h1 h2 => by omega,
      fun _ _ => rfl, fun _ _ _ => rfl⟩
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval he6 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType (by omega : 32 < 2 ^ 64))
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid (by omega : 32 < 2 ^ 64)))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 32 < 2 ^ 64)))
      (by simp [Scalar.Comparison.eval])) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 12 _) (bool_val_valid false))
    apply mc_jump_miss2_loop (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType
    exact Steps.refl _
  | succ rem' ih =>
    intro env st; dsimp only; intro hrem he1 he2 he5 he6 hv hmem hloadM hcellI hloadI
    let idx := 32 - (rem' + 1)
    have hloadI : Memory.load st (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val idx) := hloadI
    have hidx_lt : idx < 32 := by omega
    have hidx_lt64 : idx < 2 ^ 64 := by omega
    have hidx1_lt64 : idx + 1 < 2 ^ 64 := by omega
    have hoff_lt64 : off < 2 ^ 64 := by omega
    have hpos_lt : off + idx < memCap := by omega
    have hpos_lt64 : off + idx < 2 ^ 64 := by omega
    let sh := (31 - idx) * 8
    have hsh_lt256 : sh < 256 := by omega
    have hsh_lt64 : sh < 2 ^ 64 := by omega
    have h31_lt64 : 31 - idx < 2 ^ 64 := by omega
    let bNat := (w.toNat / 2 ^ sh) % 256
    have hb_eq : (byteAt (wordBytes w) idx).toNat = bNat := byteAt_wordBytes w idx hidx_lt
    have hb_lt256 : bNat < 256 := Nat.mod_lt _ (by decide)
    have hband_eq : (w.toNat / 2 ^ sh) &&& 255 = bNat := by
      have h255 : (255 : Nat) = 2 ^ 8 - 1 := rfl
      rw [h255, Nat.and_two_pow_sub_one_eq_mod]
    have hshr_lt256 : w.toNat / 2 ^ sh < 2 ^ 256 :=
      Nat.lt_of_le_of_lt (Nat.div_le_self _ _) w.isLt
    have hepM : Memory.elementPointer st (.pointer memPtrTy memAddr) (off + idx) =
        .ok (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (off + idx)⟩) := by
      have h := region_elementPointer (view := ⟨memAddr, memCap⟩) (mutable := true) hv hmem hpos_lt
      simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, u8Ty, memPtrTy] using h
    obtain ⟨st1, hst1, hv1, hnid1, hna1, hhb1, hmem1, hwritten, hothM1, hothA1⟩ :=
      mem_byte_store_step hv hmem hpos_lt hb_lt256
    have hloadI1 : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val idx) := by
      rw [Memory.load_eq_of_lookup st st1 true false u64Ty ⟨idI, 0⟩ (hothA1 idI hdisj_IR)]; exact hloadI
    have hcellI1 : ∃ cell, st1.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true := by
      obtain ⟨c, hlu, hty, hwr⟩ := hcellI
      exact ⟨c, by rw [hothA1 idI hdisj_IR]; exact hlu, hty, hwr⟩
    obtain ⟨st2, hst2, hv2, hnid2, hna2, hloadI2, _, hothA2, hcellI2, _⟩ :=
      store_word8_root_ok st1 idI u64Ty (u64Val (idx + 1)) rfl hv1 (u64_val_valid hidx1_lt64) rfl rfl rfl rfl hcellI1
    have hmem2 : ByteArray.Region st2 ⟨memAddr, memCap⟩ true :=
      byteRegion_of_lookup_eq hmem1 (hothA2 memAddr.allocation hdisj_IR.symm)
    have hloadM2 : Memory.load st2 (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
      rw [Memory.load_eq_of_lookup st1 st2 false false memPtrTy ⟨idM, 0⟩ (hothA2 idM hdisj_IM.symm),
        Memory.load_eq_of_lookup st st1 false false memPtrTy ⟨idM, 0⟩ (hothA1 idM hdisj_MR)]
      exact hloadM
    have hloadI2' : Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val (32 - rem')) := by
      rw [show 32 - rem' = idx + 1 by omega]; exact hloadI2
    let eNext := env |>.set 11 (u64Val idx) |>.set 12 (.scalar (.bool true))
      |>.set 14 (u64Val idx) |>.set 15 (u64Val (31 - idx)) |>.set 16 (u64Val sh)
      |>.set 17 (u8Val sh) |>.set 18 (.scalar (.int false 256 (w.toNat / 2 ^ sh : Nat)))
      |>.set 19 (.scalar (.int false 256 bNat)) |>.set 20 (u64Val idx)
      |>.set 21 (u64Val (off + idx)) |>.set 22 (u64Val (off + idx))
      |>.set 23 (.pointer memPtrTy memAddr)
      |>.set 24 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (off + idx)⟩)
      |>.set 25 (u8Val bNat) |>.set 26 (.scalar .unit)
      |>.set 28 (u64Val idx) |>.set 29 (u64Val (idx + 1)) |>.set 30 (.scalar .unit)
      |>.set 10 (.scalar .unit)
    obtain ⟨envEnd, stEnd, htail, hvEnd, hnidEnd, hnaEnd, hhbEnd, hmemEnd, hbytesEnd, hothMEnd, hothEnd⟩ :=
      ih eNext st2 (by omega)
        (by simp [eNext, env_set_ne, he1]) (by simp [eNext, env_set_ne, he2])
        (by simp [eNext, env_set_ne, he5]) (by simp [eNext, env_set_ne, he6])
        hv2 hmem2 hloadM2 hcellI2 hloadI2'
    refine ⟨envEnd, stEnd, ?_, hvEnd, by omega, by omega,
      fun m c hb => hhbEnd m c (heapBoundedBy_of_store (hhb1 m c hb) hst2), hmemEnd, ?_, ?_, ?_⟩
    · apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval he6 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hidx_lt64)
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hidx_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 32 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 12 _) (bool_val_valid true))
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hidx_lt64)
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 31 < 2 ^ 64)))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hidx_lt64))
        (by omega) h31_lt64) (u64_val_hasType h31_lt64)
      apply mc_bind (prim_mul_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid h31_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 8 < 2 ^ 64))) hsh_lt64) (u64_val_hasType hsh_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 8)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val, sh])) (u64_scalar_valid hsh_lt64)) hsh_lt256)
        (u8_val_hasType hsh_lt256)
      apply mc_bind (prim_shr_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he2, u256Val])) (u256_scalar_valid w))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u8_scalar_valid hsh_lt256))
        (by decide) rfl hsh_lt256 w.isLt rfl)
        (by simpa [Value.hasType, Value.type, Scalar.Value.type] using scalar_valid_of_nat (w := 256) hshr_lt256)
      apply mc_bind (prim_bitAnd_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (scalar_valid_of_nat (w := 256) hshr_lt256))
        (scalar_ref_const_eval (u256_scalar_valid_of_lt64 (by omega : 255 < 2 ^ 64))) hband_eq)
        (u256_val_hasType_of_lt64 (by omega : bNat < 2 ^ 64))
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hidx_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he1, u64Val])) (u64_scalar_valid hoff_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hidx_lt64))
        hpos_lt64) (u64_val_hasType hpos_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hpos_lt64)) hpos_lt64)
        (u64_val_hasType hpos_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he5]) (ptr_val_valid _ _ _ _)) hloadM) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 23 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hpos_lt64)) hepM) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_cast_nat_eval (m := 8)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self])) (u256_scalar_valid_of_lt64 (by omega : bNat < 2 ^ 64))) hb_lt256)
        (u8_val_hasType hb_lt256)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 25 _) (u8_val_valid hb_lt256)) hst1) unit_val_hasType
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hloadI1) (u64_val_hasType hidx_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hidx_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hidx1_lt64) (u64_val_hasType hidx1_lt64)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, he6]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 29 _) (u64_val_valid hidx1_lt64)) hst2) unit_val_hasType
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_repeat_hit
      exact htail
    · intro i hi1 hi2
      by_cases hieq : i = idx
      · subst hieq
        rw [hothMEnd (off + idx) (by omega),
          load_eq_of_lookup' (hothA2 memAddr.allocation hdisj_IR.symm),
          hb_eq]
        exact hwritten
      · exact hbytesEnd i (by omega) hi2
    · intro j hj
      rw [hothMEnd j (by omega),
        load_eq_of_lookup' (hothA2 memAddr.allocation hdisj_IR.symm),
        hothM1 j (by omega)]
    · intro id h1 h2
      rw [hothEnd id h1 h2, hothA2 id h2, hothA1 id h1]

/-- Contract for `FunctionId.fn_storeBeWord` (id 18) under `ResourcePolicy.reuse`. -/
theorem call_storeBeWord (st : State) (memAddr : Address) (memCap off : Nat) (w : U256)
    (hv : st.valid = true) (hpos : 0 < st.nextAddress)
    (hhead : st.nextAddress + 64 < Memory.addressLimit)
    (hmem : ByteArray.Region st ⟨memAddr, memCap⟩ true)
    (hmem_lt : memAddr.allocation < st.nextId)
    (hfit : off + 32 ≤ memCap) (hmemCap : memCap ≤ 0xFFFFFF) :
    ∃ after,
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_storeBeWord
          [.pointer memPtrTy memAddr, u64Val off, u256Val w] st .reuse)
        (.finished (.ok (.scalar .unit)) after) ∧
      after.valid = true ∧
      PreservesHeapBounds st after ∧
      0 < after.nextAddress ∧
      after.nextAddress ≤ max 8 st.nextAddress ∧
      ByteArray.Region after ⟨memAddr, memCap⟩ true ∧
      (∀ i, i < 32 →
        Memory.load after (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (off + i)⟩) =
          .ok (u8Val (byteAt (wordBytes w) i).toNat)) ∧
      (∀ j, ¬ (off ≤ j ∧ j < off + 32) →
        Memory.load after (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
        Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
      (∀ id, id < st.nextId → id ≠ memAddr.allocation → after.heap.lookup id = st.heap.lookup id) := by
  have hb0 := heapBoundedBy_of_valid st hv
  have hoff_lt64 : off < 2 ^ 64 := by omega
  have h0_lt64 : 0 < 2 ^ 64 := by omega
  let args : List Value := [.pointer memPtrTy memAddr, u64Val off, u256Val w]
  have hacc : fn_storeBeWord.accepts args st = true := by
    simp [Function.accepts, fn_storeBeWord, args, hv,
      u64_val_hasType hoff_lt64, u256_val_hasType, ptr_val_hasType, memPtrTy]
  have hstart : start Generated.functions FunctionId.fn_storeBeWord args st .reuse =
      .suspended ⟨⟨.scalar .unit, st.nextId, args, ⟨fn_storeBeWord.body, fun _ => none, st, []⟩⟩, [], .reuse⟩ := by
    simp only [start, fn_storeBeWord_lookup, hacc, ↓reduceIte]; rfl
  obtain ⟨st1, st2, halloc1, hst2, hcast2, hv2, hnid2, hna2, hpos2, hloadM2, hoth2, hpb2⟩ :=
    alloc_store_ptr_const memPtrTy (.pointer memPtrTy memAddr) rfl hv hpos (by omega)
      (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  obtain ⟨st3, st4, halloc3, hst4, hv4, hnid4, hna4, hpos4, hloadI4, hcellI4, hoth4, hpb4⟩ :=
    alloc_store_u64 0 hv2 hpos2 (by omega) h0_lt64
  rw [hnid2] at halloc3 hst4 hloadI4 hcellI4
  have hmem4 : ByteArray.Region st4 ⟨memAddr, memCap⟩ true :=
    byteRegion_of_lookup_eq hmem (by rw [hoth4 memAddr.allocation (by omega), hoth2 memAddr.allocation hmem_lt])
  have hloadM4 : Memory.load st4 (.pointer (.pointer false false memPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
    rw [Memory.load_eq_of_lookup st2 st4 false false memPtrTy ⟨st.nextId, 0⟩ (hoth4 st.nextId (by omega))]; exact hloadM2
  let eSbw := (Control.Env.set (fun _ => none) 0 (.pointer memPtrTy memAddr))
    |>.set 1 (u64Val off) |>.set 2 (u256Val w)
    |>.set 3 (.pointer (.pointer true false memPtrTy) ⟨st.nextId, 0⟩) |>.set 4 (.scalar .unit)
    |>.set 5 (.pointer (.pointer false false memPtrTy) ⟨st.nextId, 0⟩)
    |>.set 6 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 1, 0⟩) |>.set 7 (.scalar .unit)
  obtain ⟨envEnd, stEnd, hloop, hvEnd, hnidEnd, hnaEnd, hhbEnd, hmemEnd, hbytesEnd, hothMEnd, hothEnd⟩ :=
    sbw_loop (.scalar .unit) st.nextId args [] [] st.nextId (st.nextId + 1) memAddr memCap off w hfit hmemCap
      (by omega) (by omega) (by omega)
      32 eSbw st4 (by decide)
      (by simp [eSbw, env_set_ne, env_set_self]) (by simp [eSbw, env_set_ne, env_set_self])
      (by simp [eSbw, env_set_ne, env_set_self]) (by simp [eSbw, env_set_ne, env_set_self])
      hv4 hmem4 hloadM4 hcellI4 hloadI4
  have hpb_0_End : PreservesHeapBounds st stEnd :=
    preservesHeapBounds_trans hpb2
      (preservesHeapBounds_trans hpb4 ⟨by omega, fun m _ c hb => hhbEnd m c hb⟩)
  let after := Memory.cleanupReusing st.nextId stEnd
  refine ⟨after, ?_, cleanupReusing_valid stEnd st.nextId hvEnd,
    preservesHeapBounds_trans hpb_0_End (preservesHeapBounds_of_cleanupReusing stEnd st.nextId),
    cleanupReusing_nextAddress_pos st.nextId stEnd,
    cleanupReusing_nextAddress_le (hpb_0_End.2 st.nextId (Nat.le_refl _) st.nextAddress hb0),
    byteRegion_of_lookup_eq hmemEnd (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt),
    fun i hi => by
      rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt)]
      exact hbytesEnd i (by omega) hi,
    fun j hj => by
      rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt),
        hothMEnd j (by omega),
        load_eq_of_lookup' (show st4.heap.lookup memAddr.allocation = st.heap.lookup memAddr.allocation by
          rw [hoth4 memAddr.allocation (by omega), hoth2 memAddr.allocation hmem_lt])],
    fun id hid hne => by
      rw [cleanupReusing_lookup_lt stEnd st.nextId id hid, hothEnd id hne (by omega), hoth4 _ (by omega), hoth2 _ hid]⟩
  rw [hstart]; dsimp only [fn_storeBeWord]
  apply mc_bind (prim_argument_eval (args := args) (idx := 0) (v := .pointer memPtrTy memAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_argument_eval (args := args) (idx := 1) (v := u64Val off) rfl (u64_val_valid hoff_lt64)) (u64_val_hasType hoff_lt64)
  apply mc_bind (prim_argument_eval (args := args) (idx := 2) (v := u256Val w) rfl (u256_val_valid w)) (u256_val_hasType w)
  apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 3 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hst2) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval halloc3) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 6 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid h0_lt64)) hst4) unit_val_hasType
  apply mc_block
  apply mc_loop
  apply mc_trans hloop
  exact mc_ret_top (ref_const_eval unit_val_valid) unit_val_hasType

/-! ## Function 19: `fn_memmoveBytes` -/

private theorem fn_memmoveBytes_lookup :
    Generated.functions[FunctionId.fn_memmoveBytes]? = some fn_memmoveBytes := rfl

private abbrev mmFwdBody : Code :=
  .block 23 (.scalar .unit) (
    .bind 24 (.scalar (.int false 64)) (.memory (.load (.local 19))) <|
    .bind 25 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 24) (.local 3)))) <|
    .branch (.local 25)
      (
        .bind 27 (.scalar (.int false 64)) (.memory (.load (.local 19))) <|
        .bind 28 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 1) (.local 27)))) <|
        .bind 29 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 28)))) <|
        .bind 30 (.pointer true true (.scalar (.int false 8))) (.memory (.load (.local 6))) <|
        .bind 31 (.pointer true false (.scalar (.int false 8))) (.memory (.elementPointer (.local 30) (.local 29))) <|
        .bind 32 (.scalar (.int false 64)) (.memory (.load (.local 19))) <|
        .bind 33 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 2) (.local 32)))) <|
        .bind 34 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 33)))) <|
        .bind 35 (.pointer true true (.scalar (.int false 8))) (.memory (.load (.local 6))) <|
        .bind 36 (.pointer true false (.scalar (.int false 8))) (.memory (.elementPointer (.local 35) (.local 34))) <|
        .bind 37 (.scalar (.int false 8)) (.memory (.load (.local 36))) <|
        .bind 38 (.scalar .unit) (.memory (.store (.local 31) (.local 37))) <|
        .bind 40 (.scalar (.int false 64)) (.memory (.load (.local 19))) <|
        .bind 41 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 40) (.constant (.int false 64 (1)))))) <|
        .bind 42 (.scalar .unit) (.memory (.store (.local 19) (.local 41))) <|
        (.jump 23 (.constant (.scalar .unit)))
      )
      (
        (.jump 21 (.constant (.scalar .unit)))
      )
  ) (.repeat rfl 22)

private abbrev mmBwdBody : Code :=
  .block 52 (.scalar .unit) (
    .bind 53 (.scalar (.int false 64)) (.memory (.load (.local 48))) <|
    .bind 54 (.scalar .bool) (.memory (.scalar (.comparison .gt (.local 53) (.constant (.int false 64 (0)))))) <|
    .branch (.local 54)
      (
        .bind 56 (.scalar (.int false 64)) (.memory (.load (.local 48))) <|
        .bind 57 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 56) (.constant (.int false 64 (1)))))) <|
        .bind 58 (.scalar .unit) (.memory (.store (.local 48) (.local 57))) <|
        .bind 59 (.scalar (.int false 64)) (.memory (.load (.local 48))) <|
        .bind 60 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 1) (.local 59)))) <|
        .bind 61 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 60)))) <|
        .bind 62 (.pointer true true (.scalar (.int false 8))) (.memory (.load (.local 6))) <|
        .bind 63 (.pointer true false (.scalar (.int false 8))) (.memory (.elementPointer (.local 62) (.local 61))) <|
        .bind 64 (.scalar (.int false 64)) (.memory (.load (.local 48))) <|
        .bind 65 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 2) (.local 64)))) <|
        .bind 66 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 65)))) <|
        .bind 67 (.pointer true true (.scalar (.int false 8))) (.memory (.load (.local 6))) <|
        .bind 68 (.pointer true false (.scalar (.int false 8))) (.memory (.elementPointer (.local 67) (.local 66))) <|
        .bind 69 (.scalar (.int false 8)) (.memory (.load (.local 68))) <|
        .bind 70 (.scalar .unit) (.memory (.store (.local 63) (.local 69))) <|
        (.jump 52 (.constant (.scalar .unit)))
      )
      (
        (.jump 50 (.constant (.scalar .unit)))
      )
  ) (.repeat rfl 51)

private theorem mm_fwd_loop
    (retTy : Ty) (mark : Nat) (args : List Value)
    (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)) (callers : List Caller)
    (idM idI : Nat) (memAddr : Address) (memCap dst src len : Nat) (orig : Nat → UInt8)
    (hlt_ds : dst < src) (hfitD : dst + len ≤ memCap) (hfitS : src + len ≤ memCap)
    (hmemCap : memCap ≤ 0xFFFFFF)
    (hdisj_MR : idM ≠ memAddr.allocation)
    (hdisj_IR : idI ≠ memAddr.allocation)
    (hdisj_IM : idI ≠ idM) :
    ∀ (rem : Nat) (env : MemoryAir.Env) (st : State),
      let k := len - rem
      rem ≤ len →
      env 1 = some (u64Val dst) →
      env 2 = some (u64Val src) →
      env 3 = some (u64Val len) →
      env 6 = some (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) →
      env 19 = some (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) →
      st.valid = true →
      ByteArray.Region st ⟨memAddr, memCap⟩ true →
      Memory.load st (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) = .ok (.pointer memPtrTy memAddr) →
      (∃ cell, st.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true) →
      Memory.load st (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val k) →
      (∀ i, k ≤ i → i < len →
        Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + i)⟩) =
          .ok (u8Val (orig (src + i)).toNat)) →
      ∃ envEnd stEnd,
        Steps Generated.functions
          (.suspended ⟨⟨retTy, mark, args, ⟨mmFwdBody, env, st,
            .loop 22 mmFwdBody :: .block 21 (.scalar .unit) (.jump 17 (.constant (.scalar .unit))) ::
            .block 17 (.scalar .unit) (.ret (.constant (.scalar .unit))) :: frames⟩⟩, callers, .reuse⟩)
          (.suspended ⟨⟨retTy, mark, args, ⟨.jump 17 (.constant (.scalar .unit)), envEnd, stEnd,
            .block 17 (.scalar .unit) (.ret (.constant (.scalar .unit))) :: frames⟩⟩, callers, .reuse⟩) ∧
        stEnd.valid = true ∧
        stEnd.nextId = st.nextId ∧
        stEnd.nextAddress = st.nextAddress ∧
        (∀ m c, HeapBoundedBy st.heap m c → HeapBoundedBy stEnd.heap m c) ∧
        ByteArray.Region stEnd ⟨memAddr, memCap⟩ true ∧
        (∀ i, k ≤ i → i < len →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dst + i)⟩) =
            .ok (u8Val (orig (src + i)).toNat)) ∧
        (∀ j, ¬ (dst + k ≤ j ∧ j < dst + len) →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
          Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
        (∀ id, id ≠ memAddr.allocation → id ≠ idI → stEnd.heap.lookup id = st.heap.lookup id) := by
  intro rem
  induction rem with
  | zero =>
    intro env st; dsimp only; intro _ _ _ he3 _ he19 hv hmem _ _ hloadI _
    have hk : len - 0 = len := Nat.sub_zero _
    rw [hk] at hloadI
    have hlen_lt64 : len < 2 ^ 64 := by omega
    let eEnd := env |>.set 24 (u64Val len) |>.set 25 (.scalar (.bool false)) |>.set 21 (.scalar .unit)
    refine ⟨eEnd, st, ?_, hv, rfl, rfl, fun _ _ h => h, hmem, fun _ h1 h2 => by omega,
      fun _ _ => rfl, fun _ _ _ => rfl⟩
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval he19 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hlen_lt64)
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hlen_lt64))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he3, u64Val])) (u64_scalar_valid hlen_lt64))
      (by simp [Scalar.Comparison.eval])) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false))
    apply mc_jump_miss2_loop (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType
    exact Steps.refl _
  | succ rem' ih =>
    intro env st; dsimp only; intro hrem he1 he2 he3 he6 he19 hv hmem hloadM hcellI hloadI hsrcOk
    let k := len - (rem' + 1)
    have hloadI : Memory.load st (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val k) := hloadI
    have hk_lt : k < len := by omega
    have hk_lt64 : k < 2 ^ 64 := by omega
    have hk1_lt64 : k + 1 < 2 ^ 64 := by omega
    have hlen_lt64 : len < 2 ^ 64 := by omega
    have hdst_lt64 : dst < 2 ^ 64 := by omega
    have hsrc_lt64 : src < 2 ^ 64 := by omega
    have hdk_lt : dst + k < memCap := by omega
    have hsk_lt : src + k < memCap := by omega
    have hdk_lt64 : dst + k < 2 ^ 64 := by omega
    have hsk_lt64 : src + k < 2 ^ 64 := by omega
    have hepD : Memory.elementPointer st (.pointer memPtrTy memAddr) (dst + k) =
        .ok (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dst + k)⟩) := by
      simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, u8Ty, memPtrTy] using
        region_elementPointer (view := ⟨memAddr, memCap⟩) (mutable := true) hv hmem hdk_lt
    have hepS : Memory.elementPointer st (.pointer memPtrTy memAddr) (src + k) =
        .ok (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + k)⟩) := by
      simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, u8Ty, memPtrTy] using
        region_elementPointer (view := ⟨memAddr, memCap⟩) (mutable := true) hv hmem hsk_lt
    have hloadByte : Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + k)⟩) =
        .ok (u8Val (orig (src + k)).toNat) := hsrcOk k (by omega) hk_lt
    have hbv_lt : (orig (src + k)).toNat < 256 := (orig (src + k)).toNat_lt
    obtain ⟨st1, hst1, hv1, hnid1, hna1, hhb1, hmem1, hwritten, hothM1, hothA1⟩ :=
      mem_byte_store_step hv hmem hdk_lt hbv_lt
    have hloadI1 : Memory.load st1 (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val k) := by
      rw [Memory.load_eq_of_lookup st st1 true false u64Ty ⟨idI, 0⟩ (hothA1 idI hdisj_IR)]; exact hloadI
    have hcellI1 : ∃ cell, st1.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true := by
      obtain ⟨c, hlu, hty, hwr⟩ := hcellI
      exact ⟨c, by rw [hothA1 idI hdisj_IR]; exact hlu, hty, hwr⟩
    obtain ⟨st2, hst2, hv2, hnid2, hna2, hloadI2, _, hothA2, hcellI2, _⟩ :=
      store_word8_root_ok st1 idI u64Ty (u64Val (k + 1)) rfl hv1 (u64_val_valid hk1_lt64) rfl rfl rfl rfl hcellI1
    have hmem2 : ByteArray.Region st2 ⟨memAddr, memCap⟩ true :=
      byteRegion_of_lookup_eq hmem1 (hothA2 memAddr.allocation hdisj_IR.symm)
    have hloadM2 : Memory.load st2 (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
      rw [Memory.load_eq_of_lookup st1 st2 false false memPtrTy ⟨idM, 0⟩ (hothA2 idM hdisj_IM.symm),
        Memory.load_eq_of_lookup st st1 false false memPtrTy ⟨idM, 0⟩ (hothA1 idM hdisj_MR)]
      exact hloadM
    have hloadI2' : Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val (len - rem')) := by
      rw [show len - rem' = k + 1 by omega]; exact hloadI2
    have hsrcOk2 : ∀ i, len - rem' ≤ i → i < len →
        Memory.load st2 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + i)⟩) =
          .ok (u8Val (orig (src + i)).toNat) := by
      intro i hi1 hi2
      rw [load_eq_of_lookup' (hothA2 memAddr.allocation hdisj_IR.symm),
        hothM1 (src + i) (by omega)]
      exact hsrcOk i (by omega) hi2
    let eNext := env |>.set 24 (u64Val k) |>.set 25 (.scalar (.bool true))
      |>.set 27 (u64Val k) |>.set 28 (u64Val (dst + k)) |>.set 29 (u64Val (dst + k))
      |>.set 30 (.pointer memPtrTy memAddr)
      |>.set 31 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dst + k)⟩)
      |>.set 32 (u64Val k) |>.set 33 (u64Val (src + k)) |>.set 34 (u64Val (src + k))
      |>.set 35 (.pointer memPtrTy memAddr)
      |>.set 36 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + k)⟩)
      |>.set 37 (u8Val (orig (src + k)).toNat) |>.set 38 (.scalar .unit)
      |>.set 40 (u64Val k) |>.set 41 (u64Val (k + 1)) |>.set 42 (.scalar .unit)
      |>.set 23 (.scalar .unit)
    obtain ⟨envEnd, stEnd, htail, hvEnd, hnidEnd, hnaEnd, hhbEnd, hmemEnd, hbytesEnd, hothMEnd, hothEnd⟩ :=
      ih eNext st2 (by omega)
        (by simp [eNext, env_set_ne, he1]) (by simp [eNext, env_set_ne, he2]) (by simp [eNext, env_set_ne, he3])
        (by simp [eNext, env_set_ne, he6]) (by simp [eNext, env_set_ne, he19])
        hv2 hmem2 hloadM2 hcellI2 hloadI2' hsrcOk2
    refine ⟨envEnd, stEnd, ?_, hvEnd, by omega, by omega,
      fun m c hb => hhbEnd m c (heapBoundedBy_of_store (hhb1 m c hb) hst2), hmemEnd, ?_, ?_, ?_⟩
    · apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval he19 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hk_lt64)
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he3, u64Val])) (u64_scalar_valid hlen_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 25 _) (bool_val_valid true))
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he19]) (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hk_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he1, u64Val])) (u64_scalar_valid hdst_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
        hdk_lt64) (u64_val_hasType hdk_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hdk_lt64)) hdk_lt64)
        (u64_val_hasType hdk_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hloadM) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 30 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hdk_lt64)) hepD) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he19]) (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hk_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he2, u64Val])) (u64_scalar_valid hsrc_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
        hsk_lt64) (u64_val_hasType hsk_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hsk_lt64)) hsk_lt64)
        (u64_val_hasType hsk_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hloadM) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 35 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hsk_lt64)) hepS) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 36 _) (ptr_val_valid _ _ _ _)) hloadByte) (u8_val_hasType hbv_lt)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 37 _) (u8_val_valid hbv_lt)) hst1) unit_val_hasType
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he19]) (ptr_val_valid _ _ _ _)) hloadI1) (u64_val_hasType hk_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hk1_lt64) (u64_val_hasType hk1_lt64)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, he19]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 41 _) (u64_val_valid hk1_lt64)) hst2) unit_val_hasType
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_repeat_hit
      exact htail
    · intro i hi1 hi2
      by_cases hieq : i = k
      · subst hieq
        rw [hothMEnd (dst + k) (by omega),
          load_eq_of_lookup' (hothA2 memAddr.allocation hdisj_IR.symm)]
        exact hwritten
      · exact hbytesEnd i (by omega) hi2
    · intro j hj
      rw [hothMEnd j (by omega),
        load_eq_of_lookup' (hothA2 memAddr.allocation hdisj_IR.symm),
        hothM1 j (by omega)]
    · intro id h1 h2
      rw [hothEnd id h1 h2, hothA2 id h2, hothA1 id h1]

private theorem mm_bwd_loop
    (retTy : Ty) (mark : Nat) (args : List Value)
    (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)) (callers : List Caller)
    (idM idI : Nat) (memAddr : Address) (memCap dst src len : Nat) (orig : Nat → UInt8)
    (hgt_ds : src < dst) (hfitD : dst + len ≤ memCap) (hfitS : src + len ≤ memCap)
    (hmemCap : memCap ≤ 0xFFFFFF)
    (hdisj_MR : idM ≠ memAddr.allocation)
    (hdisj_IR : idI ≠ memAddr.allocation)
    (hdisj_IM : idI ≠ idM) :
    ∀ (rem : Nat) (env : MemoryAir.Env) (st : State),
      rem ≤ len →
      env 1 = some (u64Val dst) →
      env 2 = some (u64Val src) →
      env 6 = some (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) →
      env 48 = some (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) →
      st.valid = true →
      ByteArray.Region st ⟨memAddr, memCap⟩ true →
      Memory.load st (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) = .ok (.pointer memPtrTy memAddr) →
      (∃ cell, st.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true) →
      Memory.load st (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val rem) →
      (∀ i, i < rem →
        Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + i)⟩) =
          .ok (u8Val (orig (src + i)).toNat)) →
      ∃ envEnd stEnd,
        Steps Generated.functions
          (.suspended ⟨⟨retTy, mark, args, ⟨mmBwdBody, env, st,
            .loop 51 mmBwdBody :: .block 50 (.scalar .unit) (.jump 17 (.constant (.scalar .unit))) ::
            .block 17 (.scalar .unit) (.ret (.constant (.scalar .unit))) :: frames⟩⟩, callers, .reuse⟩)
          (.suspended ⟨⟨retTy, mark, args, ⟨.jump 17 (.constant (.scalar .unit)), envEnd, stEnd,
            .block 17 (.scalar .unit) (.ret (.constant (.scalar .unit))) :: frames⟩⟩, callers, .reuse⟩) ∧
        stEnd.valid = true ∧
        stEnd.nextId = st.nextId ∧
        stEnd.nextAddress = st.nextAddress ∧
        (∀ m c, HeapBoundedBy st.heap m c → HeapBoundedBy stEnd.heap m c) ∧
        ByteArray.Region stEnd ⟨memAddr, memCap⟩ true ∧
        (∀ i, i < rem →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dst + i)⟩) =
            .ok (u8Val (orig (src + i)).toNat)) ∧
        (∀ j, ¬ (dst ≤ j ∧ j < dst + rem) →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
          Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
        (∀ id, id ≠ memAddr.allocation → id ≠ idI → stEnd.heap.lookup id = st.heap.lookup id) := by
  intro rem
  induction rem with
  | zero =>
    intro env st _ _ _ _ he48 hv hmem _ _ hloadI _
    let eEnd := env |>.set 53 (u64Val 0) |>.set 54 (.scalar (.bool false)) |>.set 50 (.scalar .unit)
    refine ⟨eEnd, st, ?_, hv, rfl, rfl, fun _ _ h => h, hmem, fun _ hi => by omega,
      fun _ _ => rfl, fun _ _ _ => rfl⟩
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval he48 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType (by omega : 0 < 2 ^ 64))
    apply mc_bind (prim_cmp_u_eval (op := .gt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid (by omega : 0 < 2 ^ 64)))
      (scalar_ref_const_eval (u64_scalar_valid (by omega : 0 < 2 ^ 64)))
      (by simp [Scalar.Comparison.eval])) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 54 _) (bool_val_valid false))
    apply mc_jump_miss2_loop (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType
    exact Steps.refl _
  | succ r ih =>
    intro env st hrem he1 he2 he6 he48 hv hmem hloadM hcellI hloadI hsrcOk
    have hr1_lt64 : r + 1 < 2 ^ 64 := by omega
    have hr_lt64 : r < 2 ^ 64 := by omega
    have hdst_lt64 : dst < 2 ^ 64 := by omega
    have hsrc_lt64 : src < 2 ^ 64 := by omega
    have hdr_lt : dst + r < memCap := by omega
    have hsr_lt : src + r < memCap := by omega
    have hdr_lt64 : dst + r < 2 ^ 64 := by omega
    have hsr_lt64 : src + r < 2 ^ 64 := by omega
    obtain ⟨st1, hst1, hv1, hnid1, hna1, hloadI1, _, hothA1, hcellI1, _⟩ :=
      store_word8_root_ok st idI u64Ty (u64Val r) rfl hv (u64_val_valid hr_lt64) rfl rfl rfl rfl hcellI
    have hmem1 : ByteArray.Region st1 ⟨memAddr, memCap⟩ true :=
      byteRegion_of_lookup_eq hmem (hothA1 memAddr.allocation hdisj_IR.symm)
    have hloadM1 : Memory.load st1 (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
      rw [Memory.load_eq_of_lookup st st1 false false memPtrTy ⟨idM, 0⟩ (hothA1 idM hdisj_IM.symm)]; exact hloadM
    have hepD1 : Memory.elementPointer st1 (.pointer memPtrTy memAddr) (dst + r) =
        .ok (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dst + r)⟩) := by
      simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, u8Ty, memPtrTy] using
        region_elementPointer (view := ⟨memAddr, memCap⟩) (mutable := true) hv1 hmem1 hdr_lt
    have hepS1 : Memory.elementPointer st1 (.pointer memPtrTy memAddr) (src + r) =
        .ok (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + r)⟩) := by
      simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, u8Ty, memPtrTy] using
        region_elementPointer (view := ⟨memAddr, memCap⟩) (mutable := true) hv1 hmem1 hsr_lt
    have hloadByte1 : Memory.load st1 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + r)⟩) =
        .ok (u8Val (orig (src + r)).toNat) := by
      rw [load_eq_of_lookup' (hothA1 memAddr.allocation hdisj_IR.symm)]
      exact hsrcOk r (by omega)
    have hbv_lt : (orig (src + r)).toNat < 256 := (orig (src + r)).toNat_lt
    obtain ⟨st2, hst2, hv2, hnid2, hna2, hhb2, hmem2, hwritten, hothM2, hothA2⟩ :=
      mem_byte_store_step hv1 hmem1 hdr_lt hbv_lt
    have hcellI2 : ∃ cell, st2.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true := by
      obtain ⟨c, hlu, hty, hwr⟩ := hcellI1
      exact ⟨c, by rw [hothA2 idI hdisj_IR]; exact hlu, hty, hwr⟩
    have hloadI2 : Memory.load st2 (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val r) := by
      rw [Memory.load_eq_of_lookup st1 st2 true false u64Ty ⟨idI, 0⟩ (hothA2 idI hdisj_IR)]; exact hloadI1
    have hloadM2 : Memory.load st2 (.pointer (.pointer false false memPtrTy) ⟨idM, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
      rw [Memory.load_eq_of_lookup st1 st2 false false memPtrTy ⟨idM, 0⟩ (hothA2 idM hdisj_MR)]; exact hloadM1
    have hsrcOk2 : ∀ i, i < r →
        Memory.load st2 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + i)⟩) =
          .ok (u8Val (orig (src + i)).toNat) := by
      intro i hi
      rw [hothM2 (src + i) (by omega),
        load_eq_of_lookup' (hothA1 memAddr.allocation hdisj_IR.symm)]
      exact hsrcOk i (by omega)
    let eNext := env |>.set 53 (u64Val (r + 1)) |>.set 54 (.scalar (.bool true))
      |>.set 56 (u64Val (r + 1)) |>.set 57 (u64Val r) |>.set 58 (.scalar .unit)
      |>.set 59 (u64Val r) |>.set 60 (u64Val (dst + r)) |>.set 61 (u64Val (dst + r))
      |>.set 62 (.pointer memPtrTy memAddr)
      |>.set 63 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dst + r)⟩)
      |>.set 64 (u64Val r) |>.set 65 (u64Val (src + r)) |>.set 66 (u64Val (src + r))
      |>.set 67 (.pointer memPtrTy memAddr)
      |>.set 68 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + r)⟩)
      |>.set 69 (u8Val (orig (src + r)).toNat) |>.set 70 (.scalar .unit)
      |>.set 52 (.scalar .unit)
    obtain ⟨envEnd, stEnd, htail, hvEnd, hnidEnd, hnaEnd, hhbEnd, hmemEnd, hbytesEnd, hothMEnd, hothEnd⟩ :=
      ih eNext st2 (by omega)
        (by simp [eNext, env_set_ne, he1]) (by simp [eNext, env_set_ne, he2])
        (by simp [eNext, env_set_ne, he6]) (by simp [eNext, env_set_ne, he48])
        hv2 hmem2 hloadM2 hcellI2 hloadI2 hsrcOk2
    refine ⟨envEnd, stEnd, ?_, hvEnd, by omega, by omega,
      fun m c hb => hhbEnd m c (hhb2 m c (heapBoundedBy_of_store hb hst1)), hmemEnd, ?_, ?_, ?_⟩
    · apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval he48 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hr1_lt64)
      apply mc_bind (prim_cmp_u_eval (op := .gt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hr1_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 0 < 2 ^ 64)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 54 _) (bool_val_valid true))
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he48]) (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hr1_lt64)
      apply mc_bind (prim_sub_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hr1_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64)))
        (by omega) hr_lt64) (u64_val_hasType hr_lt64)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, he48]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 57 _) (u64_val_valid hr_lt64)) hst1) unit_val_hasType
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he48]) (ptr_val_valid _ _ _ _)) hloadI1) (u64_val_hasType hr_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he1, u64Val])) (u64_scalar_valid hdst_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hr_lt64))
        hdr_lt64) (u64_val_hasType hdr_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hdr_lt64)) hdr_lt64)
        (u64_val_hasType hdr_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hloadM1) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 62 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hdr_lt64)) hepD1) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he48]) (ptr_val_valid _ _ _ _)) hloadI1) (u64_val_hasType hr_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he2, u64Val])) (u64_scalar_valid hsrc_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hr_lt64))
        hsr_lt64) (u64_val_hasType hsr_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hsr_lt64)) hsr_lt64)
        (u64_val_hasType hsr_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he6]) (ptr_val_valid _ _ _ _)) hloadM1) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 67 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hsr_lt64)) hepS1) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 68 _) (ptr_val_valid _ _ _ _)) hloadByte1) (u8_val_hasType hbv_lt)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 69 _) (u8_val_valid hbv_lt)) hst2) unit_val_hasType
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_repeat_hit
      exact htail
    · intro i hi
      by_cases hieq : i = r
      · subst hieq
        rw [hothMEnd (dst + i) (by omega)]
        exact hwritten
      · exact hbytesEnd i (by omega)
    · intro j hj
      rw [hothMEnd j (by omega), hothM2 j (by omega),
        load_eq_of_lookup' (hothA1 memAddr.allocation hdisj_IR.symm)]
    · intro id h1 h2
      rw [hothEnd id h1 h2, hothA2 id h1, hothA1 id h2]

/-- Contract for `FunctionId.fn_memmoveBytes` (id 19) under `ResourcePolicy.reuse`. -/
theorem call_memmoveBytes (st : State) (memAddr : Address) (memCap dst src len : Nat) (orig : Nat → UInt8)
    (hv : st.valid = true) (hpos : 0 < st.nextAddress)
    (hhead : st.nextAddress + 64 < Memory.addressLimit)
    (hmem : ByteArray.Region st ⟨memAddr, memCap⟩ true)
    (hmem_lt : memAddr.allocation < st.nextId)
    (hfitD : dst + len ≤ memCap) (hfitS : src + len ≤ memCap) (hmemCap : memCap ≤ 0xFFFFFF)
    (horig : ∀ i, i < len →
      Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + i)⟩) =
        .ok (u8Val (orig (src + i)).toNat)) :
    ∃ after,
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_memmoveBytes
          [.pointer memPtrTy memAddr, u64Val dst, u64Val src, u64Val len] st .reuse)
        (.finished (.ok (.scalar .unit)) after) ∧
      after.valid = true ∧
      PreservesHeapBounds st after ∧
      0 < after.nextAddress ∧
      after.nextAddress ≤ max 8 st.nextAddress ∧
      ByteArray.Region after ⟨memAddr, memCap⟩ true ∧
      (∀ i, i < len →
        Memory.load after (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dst + i)⟩) =
          .ok (u8Val (orig (src + i)).toNat)) ∧
      (∀ j, ¬ (dst ≤ j ∧ j < dst + len) →
        Memory.load after (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
        Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
      (∀ id, id < st.nextId → id ≠ memAddr.allocation → after.heap.lookup id = st.heap.lookup id) := by
  have hb0 := heapBoundedBy_of_valid st hv
  have hdst_lt64 : dst < 2 ^ 64 := by omega
  have hsrc_lt64 : src < 2 ^ 64 := by omega
  have hlen_lt64 : len < 2 ^ 64 := by omega
  have h0_lt64 : 0 < 2 ^ 64 := by omega
  let args : List Value := [.pointer memPtrTy memAddr, u64Val dst, u64Val src, u64Val len]
  have hacc : fn_memmoveBytes.accepts args st = true := by
    simp [Function.accepts, fn_memmoveBytes, args, hv,
      u64_val_hasType hdst_lt64, u64_val_hasType hsrc_lt64, u64_val_hasType hlen_lt64,
      ptr_val_hasType, memPtrTy]
  have hstart : start Generated.functions FunctionId.fn_memmoveBytes args st .reuse =
      .suspended ⟨⟨.scalar .unit, st.nextId, args, ⟨fn_memmoveBytes.body, fun _ => none, st, []⟩⟩, [], .reuse⟩ := by
    simp only [start, fn_memmoveBytes_lookup, hacc, ↓reduceIte]; rfl
  obtain ⟨st1, st2, halloc1, hst2, hcast2, hv2, hnid2, hna2, hpos2, hloadM2, hoth2, hpb2⟩ :=
    alloc_store_ptr_const memPtrTy (.pointer memPtrTy memAddr) rfl hv hpos (by omega)
      (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  have hmem2 : ByteArray.Region st2 ⟨memAddr, memCap⟩ true :=
    byteRegion_of_lookup_eq hmem (hoth2 _ hmem_lt)
  by_cases hnoop : len = 0 ∨ dst = src
  · let after := Memory.cleanupReusing st.nextId st2
    refine ⟨after, ?_, cleanupReusing_valid st2 st.nextId hv2,
      preservesHeapBounds_trans hpb2 (preservesHeapBounds_of_cleanupReusing st2 st.nextId),
      cleanupReusing_nextAddress_pos st.nextId st2,
      cleanupReusing_nextAddress_le (hpb2.2 st.nextId (Nat.le_refl _) st.nextAddress hb0),
      byteRegion_of_lookup_eq hmem2 (cleanupReusing_lookup_lt st2 st.nextId _ hmem_lt),
      fun i hi => by
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt st2 st.nextId _ hmem_lt),
          load_eq_of_lookup' (hoth2 _ hmem_lt)]
        rcases hnoop with rfl | rfl
        · omega
        · exact horig i hi,
      fun j _ => by
        rw [load_eq_of_lookup' (cleanupReusing_lookup_lt st2 st.nextId _ hmem_lt),
          load_eq_of_lookup' (hoth2 _ hmem_lt)],
      fun id hid _ => by
        rw [cleanupReusing_lookup_lt st2 st.nextId id hid, hoth2 _ hid]⟩
    rw [hstart]; dsimp only [fn_memmoveBytes]
    apply mc_bind (prim_argument_eval (args := args) (idx := 0) (v := .pointer memPtrTy memAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_argument_eval (args := args) (idx := 1) (v := u64Val dst) rfl (u64_val_valid hdst_lt64)) (u64_val_hasType hdst_lt64)
    apply mc_bind (prim_argument_eval (args := args) (idx := 2) (v := u64Val src) rfl (u64_val_valid hsrc_lt64)) (u64_val_hasType hsrc_lt64)
    apply mc_bind (prim_argument_eval (args := args) (idx := 3) (v := u64Val len) rfl (u64_val_valid hlen_lt64)) (u64_val_hasType hlen_lt64)
    apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 4 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hst2) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
    apply mc_block
    by_cases hlen0 : len = 0
    · apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hlen_lt64))
        (scalar_ref_const_eval (u64_scalar_valid h0_lt64))
        (by simp [Scalar.Comparison.eval, hlen0])) (bool_val_hasType true)
      apply mc_block
      apply mc_branch_true (ref_local_eval (env_set_self _ 8 _) (bool_val_valid true))
      apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 9 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval unit_val_valid) unit_val_hasType
    · have hdeq : dst = src := by omega
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hlen_lt64))
        (scalar_ref_const_eval (u64_scalar_valid h0_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self _ 8 _) (bool_val_valid false))
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hdst_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hsrc_lt64))
        (by simp [Scalar.Comparison.eval, hdeq])) (bool_val_hasType true)
      apply mc_jump_hit (ref_local_eval (env_set_self _ 11 _) (bool_val_valid true)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 9 _) (bool_val_valid true))
      exact mc_ret_top (ref_const_eval unit_val_valid) unit_val_hasType
  · have hlen_ne0 : len ≠ 0 := fun h => hnoop (.inl h)
    have hds_ne : dst ≠ src := fun h => hnoop (.inr h)
    by_cases hlt : dst < src
    · obtain ⟨st3, st4, halloc3, hst4, hv4, hnid4, hna4, hpos4, hloadI4, hcellI4, hoth4, hpb4⟩ :=
        alloc_store_u64 0 hv2 hpos2 (by omega) h0_lt64
      rw [hnid2] at halloc3 hst4 hloadI4 hcellI4
      have hmem4 : ByteArray.Region st4 ⟨memAddr, memCap⟩ true :=
        byteRegion_of_lookup_eq hmem2 (hoth4 memAddr.allocation (by omega))
      have hloadM4 : Memory.load st4 (.pointer (.pointer false false memPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
        rw [Memory.load_eq_of_lookup st2 st4 false false memPtrTy ⟨st.nextId, 0⟩ (hoth4 st.nextId (by omega))]; exact hloadM2
      have hload4' : Memory.load st4 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 1, 0⟩) = .ok (u64Val (len - len)) := by
        rw [Nat.sub_self]; exact hloadI4
      have hsrc4 : ∀ i, len - len ≤ i → i < len →
          Memory.load st4 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + i)⟩) =
            .ok (u8Val (orig (src + i)).toNat) := by
        intro i _ hi
        rw [load_eq_of_lookup' (show st4.heap.lookup memAddr.allocation = st.heap.lookup memAddr.allocation by
          rw [hoth4 memAddr.allocation (by omega), hoth2 memAddr.allocation hmem_lt])]
        exact horig i hi
      let eMmFwd := (Control.Env.set (fun _ => none) 0 (.pointer memPtrTy memAddr))
        |>.set 1 (u64Val dst) |>.set 2 (u64Val src) |>.set 3 (u64Val len)
        |>.set 4 (.pointer (.pointer true false memPtrTy) ⟨st.nextId, 0⟩) |>.set 5 (.scalar .unit)
        |>.set 6 (.pointer (.pointer false false memPtrTy) ⟨st.nextId, 0⟩)
        |>.set 8 (.scalar (.bool false)) |>.set 11 (.scalar (.bool false))
        |>.set 9 (.scalar (.bool false)) |>.set 7 (.scalar .unit)
        |>.set 18 (.scalar (.bool true))
        |>.set 19 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 1, 0⟩) |>.set 20 (.scalar .unit)
      obtain ⟨envEnd, stEnd, hloop, hvEnd, hnidEnd, hnaEnd, hhbEnd, hmemEnd, hbytesEnd, hothMEnd, hothEnd⟩ :=
        mm_fwd_loop (.scalar .unit) st.nextId args [] [] st.nextId (st.nextId + 1) memAddr memCap dst src len orig
          hlt hfitD hfitS hmemCap (by omega) (by omega) (by omega)
          len eMmFwd st4 (by omega)
          (by simp [eMmFwd, env_set_ne, env_set_self]) (by simp [eMmFwd, env_set_ne, env_set_self])
          (by simp [eMmFwd, env_set_ne, env_set_self]) (by simp [eMmFwd, env_set_ne, env_set_self])
          (by simp [eMmFwd, env_set_ne, env_set_self])
          hv4 hmem4 hloadM4 hcellI4 hload4' hsrc4
      have hpb_0_End : PreservesHeapBounds st stEnd :=
        preservesHeapBounds_trans hpb2
          (preservesHeapBounds_trans hpb4 ⟨by omega, fun m _ c hb => hhbEnd m c hb⟩)
      let after := Memory.cleanupReusing st.nextId stEnd
      refine ⟨after, ?_, cleanupReusing_valid stEnd st.nextId hvEnd,
        preservesHeapBounds_trans hpb_0_End (preservesHeapBounds_of_cleanupReusing stEnd st.nextId),
        cleanupReusing_nextAddress_pos st.nextId stEnd,
        cleanupReusing_nextAddress_le (hpb_0_End.2 st.nextId (Nat.le_refl _) st.nextAddress hb0),
        byteRegion_of_lookup_eq hmemEnd (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt),
        fun i hi => by
          rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt)]
          exact hbytesEnd i (by omega) hi,
        fun j hj => by
          rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt),
            hothMEnd j (by omega),
            load_eq_of_lookup' (show st4.heap.lookup memAddr.allocation = st.heap.lookup memAddr.allocation by
              rw [hoth4 memAddr.allocation (by omega), hoth2 memAddr.allocation hmem_lt])],
        fun id hid hne => by
          rw [cleanupReusing_lookup_lt stEnd st.nextId id hid, hothEnd id hne (by omega), hoth4 _ (by omega), hoth2 _ hid]⟩
      rw [hstart]; dsimp only [fn_memmoveBytes]
      apply mc_bind (prim_argument_eval (args := args) (idx := 0) (v := .pointer memPtrTy memAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_argument_eval (args := args) (idx := 1) (v := u64Val dst) rfl (u64_val_valid hdst_lt64)) (u64_val_hasType hdst_lt64)
      apply mc_bind (prim_argument_eval (args := args) (idx := 2) (v := u64Val src) rfl (u64_val_valid hsrc_lt64)) (u64_val_hasType hsrc_lt64)
      apply mc_bind (prim_argument_eval (args := args) (idx := 3) (v := u64Val len) rfl (u64_val_valid hlen_lt64)) (u64_val_hasType hlen_lt64)
      apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 4 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hst2) unit_val_hasType
      apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hlen_lt64))
        (scalar_ref_const_eval (u64_scalar_valid h0_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self _ 8 _) (bool_val_valid false))
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hdst_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hsrc_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_jump_hit (ref_local_eval (env_set_self _ 11 _) (bool_val_valid false)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 9 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hdst_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hsrc_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 18 _) (bool_val_valid true))
      apply mc_bind (prim_alloc_eval halloc3) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 19 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid h0_lt64)) hst4) unit_val_hasType
      apply mc_block
      apply mc_loop
      apply mc_trans hloop
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      exact mc_ret_top (ref_const_eval unit_val_valid) unit_val_hasType
    · have hgt : src < dst := by omega
      obtain ⟨st3, st4, halloc3, hst4, hv4, hnid4, hna4, hpos4, hloadI4, hcellI4, hoth4, hpb4⟩ :=
        alloc_store_u64 len hv2 hpos2 (by omega) hlen_lt64
      rw [hnid2] at halloc3 hst4 hloadI4 hcellI4
      have hmem4 : ByteArray.Region st4 ⟨memAddr, memCap⟩ true :=
        byteRegion_of_lookup_eq hmem2 (hoth4 memAddr.allocation (by omega))
      have hloadM4 : Memory.load st4 (.pointer (.pointer false false memPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
        rw [Memory.load_eq_of_lookup st2 st4 false false memPtrTy ⟨st.nextId, 0⟩ (hoth4 st.nextId (by omega))]; exact hloadM2
      have hsrc4 : ∀ i, i < len →
          Memory.load st4 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (src + i)⟩) =
            .ok (u8Val (orig (src + i)).toNat) := by
        intro i hi
        rw [load_eq_of_lookup' (show st4.heap.lookup memAddr.allocation = st.heap.lookup memAddr.allocation by
          rw [hoth4 memAddr.allocation (by omega), hoth2 memAddr.allocation hmem_lt])]
        exact horig i hi
      let eMmBwd := (Control.Env.set (fun _ => none) 0 (.pointer memPtrTy memAddr))
        |>.set 1 (u64Val dst) |>.set 2 (u64Val src) |>.set 3 (u64Val len)
        |>.set 4 (.pointer (.pointer true false memPtrTy) ⟨st.nextId, 0⟩) |>.set 5 (.scalar .unit)
        |>.set 6 (.pointer (.pointer false false memPtrTy) ⟨st.nextId, 0⟩)
        |>.set 8 (.scalar (.bool false)) |>.set 11 (.scalar (.bool false))
        |>.set 9 (.scalar (.bool false)) |>.set 7 (.scalar .unit)
        |>.set 18 (.scalar (.bool false))
        |>.set 48 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 1, 0⟩) |>.set 49 (.scalar .unit)
      obtain ⟨envEnd, stEnd, hloop, hvEnd, hnidEnd, hnaEnd, hhbEnd, hmemEnd, hbytesEnd, hothMEnd, hothEnd⟩ :=
        mm_bwd_loop (.scalar .unit) st.nextId args [] [] st.nextId (st.nextId + 1) memAddr memCap dst src len orig
          hgt hfitD hfitS hmemCap (by omega) (by omega) (by omega)
          len eMmBwd st4 (by omega)
          (by simp [eMmBwd, env_set_ne, env_set_self]) (by simp [eMmBwd, env_set_ne, env_set_self])
          (by simp [eMmBwd, env_set_ne, env_set_self]) (by simp [eMmBwd, env_set_ne, env_set_self])
          hv4 hmem4 hloadM4 hcellI4 hloadI4 hsrc4
      have hpb_0_End : PreservesHeapBounds st stEnd :=
        preservesHeapBounds_trans hpb2
          (preservesHeapBounds_trans hpb4 ⟨by omega, fun m _ c hb => hhbEnd m c hb⟩)
      let after := Memory.cleanupReusing st.nextId stEnd
      refine ⟨after, ?_, cleanupReusing_valid stEnd st.nextId hvEnd,
        preservesHeapBounds_trans hpb_0_End (preservesHeapBounds_of_cleanupReusing stEnd st.nextId),
        cleanupReusing_nextAddress_pos st.nextId stEnd,
        cleanupReusing_nextAddress_le (hpb_0_End.2 st.nextId (Nat.le_refl _) st.nextAddress hb0),
        byteRegion_of_lookup_eq hmemEnd (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt),
        fun i hi => by
          rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt)]
          exact hbytesEnd i hi,
        fun j hj => by
          rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt),
            hothMEnd j hj,
            load_eq_of_lookup' (show st4.heap.lookup memAddr.allocation = st.heap.lookup memAddr.allocation by
              rw [hoth4 memAddr.allocation (by omega), hoth2 memAddr.allocation hmem_lt])],
        fun id hid hne => by
          rw [cleanupReusing_lookup_lt stEnd st.nextId id hid, hothEnd id hne (by omega), hoth4 _ (by omega), hoth2 _ hid]⟩
      rw [hstart]; dsimp only [fn_memmoveBytes]
      apply mc_bind (prim_argument_eval (args := args) (idx := 0) (v := .pointer memPtrTy memAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_argument_eval (args := args) (idx := 1) (v := u64Val dst) rfl (u64_val_valid hdst_lt64)) (u64_val_hasType hdst_lt64)
      apply mc_bind (prim_argument_eval (args := args) (idx := 2) (v := u64Val src) rfl (u64_val_valid hsrc_lt64)) (u64_val_hasType hsrc_lt64)
      apply mc_bind (prim_argument_eval (args := args) (idx := 3) (v := u64Val len) rfl (u64_val_valid hlen_lt64)) (u64_val_hasType hlen_lt64)
      apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 4 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hst2) unit_val_hasType
      apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hlen_lt64))
        (scalar_ref_const_eval (u64_scalar_valid h0_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self _ 8 _) (bool_val_valid false))
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hdst_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hsrc_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_jump_hit (ref_local_eval (env_set_self _ 11 _) (bool_val_valid false)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 9 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .lt)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hdst_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hsrc_lt64))
        (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 18 _) (bool_val_valid false))
      apply mc_bind (prim_alloc_eval halloc3) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 48 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self]) (u64_val_valid hlen_lt64)) hst4) unit_val_hasType
      apply mc_block
      apply mc_loop
      apply mc_trans hloop
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      exact mc_ret_top (ref_const_eval unit_val_valid) unit_val_hasType

/-! ## Function 22: `fn_copyFromBufZeroPadded` -/

private theorem fn_copyFromBufZeroPadded_lookup :
    Generated.functions[FunctionId.fn_copyFromBufZeroPadded]? = some fn_copyFromBufZeroPadded := rfl

private abbrev cfbLoopBody : Code :=
  .block 18 (.scalar .unit) (
    .bind 19 (.scalar (.int false 64)) (.memory (.load (.local 12))) <|
    .bind 20 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 19) (.local 5)))) <|
    .branch (.local 20)
      (
        .bind 22 (.scalar .unit) (.memory (.store (.local 14) (.constant (.scalar (.int false 8 (0)))))) <|
        .block 23 (.scalar .unit) (
          .bind 24 (.scalar (.int false 256)) (.memory (.scalar (.cast .unchecked (.int false 256) (.local 3)))) <|
          .bind 25 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 4) (.local 24)))) <|
          .branch (.local 25)
            (
              .bind 26 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 4)))) <|
              .block 27 (.scalar .unit) (
                .bind 28 (.scalar (.int false 64)) (.memory (.load (.local 12))) <|
                .bind 29 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .sub .unchecked (.local 3) (.local 26)))) <|
                .bind 30 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 28) (.local 29)))) <|
                .branch (.local 30)
                  (
                    .bind 31 (.scalar (.int false 64)) (.memory (.load (.local 12))) <|
                    .bind 32 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 26) (.local 31)))) <|
                    .bind 33 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 32)))) <|
                    .bind 34 (.pointer false true (.scalar (.int false 8))) (.memory (.load (.local 11))) <|
                    .bind 35 (.pointer false false (.scalar (.int false 8))) (.memory (.elementPointer (.local 34) (.local 33))) <|
                    .bind 36 (.scalar (.int false 8)) (.memory (.load (.local 35))) <|
                    .bind 37 (.scalar .unit) (.memory (.store (.local 14) (.local 36))) <|
                    (.jump 27 (.constant (.scalar .unit)))
                  )
                  (
                    (.jump 27 (.constant (.scalar .unit)))
                  )
              ) <|
              (.jump 23 (.constant (.scalar .unit)))
            )
            (
              (.jump 23 (.constant (.scalar .unit)))
            )
        ) <|
        .bind 44 (.scalar (.int false 64)) (.memory (.load (.local 12))) <|
        .bind 45 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 1) (.local 44)))) <|
        .bind 46 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 45)))) <|
        .bind 47 (.pointer true true (.scalar (.int false 8))) (.memory (.load (.local 8))) <|
        .bind 48 (.pointer true false (.scalar (.int false 8))) (.memory (.elementPointer (.local 47) (.local 46))) <|
        .bind 49 (.scalar (.int false 8)) (.memory (.load (.local 14))) <|
        .bind 50 (.scalar .unit) (.memory (.store (.local 48) (.local 49))) <|
        .bind 52 (.scalar (.int false 64)) (.memory (.load (.local 12))) <|
        .bind 53 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 52) (.constant (.int false 64 (1)))))) <|
        .bind 54 (.scalar .unit) (.memory (.store (.local 12) (.local 53))) <|
        (.jump 18 (.constant (.scalar .unit)))
      )
      (
        (.jump 16 (.constant (.scalar .unit)))
      )
  ) (.repeat rfl 17)

private theorem cfb_loop
    (retTy : Ty) (mark : Nat) (args : List Value)
    (frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)) (callers : List Caller)
    (idD idS idI idB : Nat) (memAddr srcAddr : Address)
    (memCap dstOff len : Nat) (srcData : ByteArray) (srcOff : U256)
    (hfit : dstOff + len ≤ memCap) (hmemCap : memCap ≤ 0xFFFFFF) (hsrcBound : srcData.size < 2 ^ 32)
    (hdisj_MS : memAddr.allocation ≠ srcAddr.allocation)
    (hdisj_DM : idD ≠ memAddr.allocation)
    (hdisj_SM : idS ≠ memAddr.allocation)
    (hdisj_IM : idI ≠ memAddr.allocation)
    (hdisj_BM : idB ≠ memAddr.allocation)
    (hdisj_IS : idI ≠ srcAddr.allocation)
    (hdisj_BS : idB ≠ srcAddr.allocation)
    (hdisj_ID : idI ≠ idD)
    (hdisj_IS' : idI ≠ idS)
    (hdisj_IB : idI ≠ idB)
    (hdisj_BD : idB ≠ idD)
    (hdisj_BS' : idB ≠ idS) :
    ∀ (rem : Nat) (env : MemoryAir.Env) (st : State),
      let k := len - rem
      rem ≤ len →
      env 1 = some (u64Val dstOff) →
      env 3 = some (u64Val srcData.size) →
      env 4 = some (u256Val srcOff) →
      env 5 = some (u64Val len) →
      env 8 = some (.pointer (.pointer false false memPtrTy) ⟨idD, 0⟩) →
      env 11 = some (.pointer (.pointer false false roBytePtrTy) ⟨idS, 0⟩) →
      env 12 = some (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) →
      env 14 = some (.pointer (.pointer true false u8Ty) ⟨idB, 0⟩) →
      st.valid = true →
      ByteArray.Region st ⟨memAddr, memCap⟩ true →
      ByteArray.Region st ⟨srcAddr, srcData.size⟩ false →
      (∀ i, i < srcData.size →
        Memory.load st (.pointer (.pointer false false u8Ty) ⟨srcAddr.allocation, srcAddr.offset + i⟩) =
          .ok (u8Val (byteAt srcData i).toNat)) →
      Memory.load st (.pointer (.pointer false false memPtrTy) ⟨idD, 0⟩) = .ok (.pointer memPtrTy memAddr) →
      Memory.load st (.pointer (.pointer false false roBytePtrTy) ⟨idS, 0⟩) = .ok (.pointer roBytePtrTy srcAddr) →
      (∃ cell, st.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true) →
      Memory.load st (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val k) →
      (∃ cell, st.heap.lookup idB = some cell ∧ cell.type = u8Ty ∧ cell.writable = true) →
      ∃ envEnd stEnd,
        Steps Generated.functions
          (.suspended ⟨⟨retTy, mark, args, ⟨cfbLoopBody, env, st,
            .loop 17 cfbLoopBody :: .block 16 (.scalar .unit) (.ret (.constant (.scalar .unit))) :: frames⟩⟩, callers, .reuse⟩)
          (.suspended ⟨⟨retTy, mark, args, ⟨.ret (.constant (.scalar .unit)), envEnd, stEnd, frames⟩⟩, callers, .reuse⟩) ∧
        stEnd.valid = true ∧
        stEnd.nextId = st.nextId ∧
        stEnd.nextAddress = st.nextAddress ∧
        (∀ m c, HeapBoundedBy st.heap m c → HeapBoundedBy stEnd.heap m c) ∧
        ByteArray.Region stEnd ⟨memAddr, memCap⟩ true ∧
        (∀ i, k ≤ i → i < len →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dstOff + i)⟩) =
            .ok (u8Val (byteAt srcData (srcOff.toNat + i)).toNat)) ∧
        (∀ j, ¬ (dstOff + k ≤ j ∧ j < dstOff + len) →
          Memory.load stEnd (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
          Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
        (∀ id, id ≠ memAddr.allocation → id ≠ idI → id ≠ idB →
          stEnd.heap.lookup id = st.heap.lookup id) := by
  intro rem
  induction rem with
  | zero =>
    intro env st; dsimp only; intro _ _ _ _ he5 _ _ he12 _ hv hmem _ _ _ _ _ hloadI _
    have hk : len - 0 = len := Nat.sub_zero _
    rw [hk] at hloadI
    have hlen_lt64 : len < 2 ^ 64 := by omega
    let eEnd := env |>.set 19 (u64Val len) |>.set 20 (.scalar (.bool false)) |>.set 16 (.scalar .unit)
    refine ⟨eEnd, st, ?_, hv, rfl, rfl, fun _ _ h => h, hmem, fun _ h1 h2 => by omega,
      fun _ _ => rfl, fun _ _ _ _ => rfl⟩
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval he12 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hlen_lt64)
    apply mc_bind (prim_cmp_u_eval (op := .lt)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hlen_lt64))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he5, u64Val])) (u64_scalar_valid hlen_lt64))
      (by simp [Scalar.Comparison.eval])) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self _ 20 _) (bool_val_valid false))
    apply mc_jump_miss2_loop (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType
    exact Steps.refl _
  | succ rem' ih =>
    intro env st; dsimp only; intro hrem he1 he3 he4 he5 he8 he11 he12 he14 hv hmem hsrc hsrcEq hloadD hloadS hcellI hloadI hcellB
    let k := len - (rem' + 1)
    have hloadI : Memory.load st (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val k) := hloadI
    have hk_lt : k < len := by omega
    have hk_lt64 : k < 2 ^ 64 := by omega
    have hk1_lt64 : k + 1 < 2 ^ 64 := by omega
    have hlen_lt64 : len < 2 ^ 64 := by omega
    have hdst_lt64 : dstOff < 2 ^ 64 := by omega
    have hdk_lt : dstOff + k < memCap := by omega
    have hdk_lt64 : dstOff + k < 2 ^ 64 := by omega
    have hsrcLen_lt64 : srcData.size < 2 ^ 64 := by omega
    obtain ⟨stB0, hstB0, hvB0, hnidB0, hnaB0, hloadB0, hothB0, hcellB0⟩ :=
      store_root_ok st idB u8Ty (u8Val 0) 1 1 rfl (by decide) hv (u8_val_valid (by decide)) rfl rfl rfl rfl hcellB
    let wantByte : UInt8 := byteAt srcData (srcOff.toNat + k)
    have hwant_lt : wantByte.toNat < 256 := wantByte.toNat_lt
    have hblk23 : ∃ env23 stB1,
        env23 1 = some (u64Val dstOff) ∧ env23 3 = some (u64Val srcData.size) ∧
        env23 4 = some (u256Val srcOff) ∧ env23 5 = some (u64Val len) ∧
        env23 8 = some (.pointer (.pointer false false memPtrTy) ⟨idD, 0⟩) ∧
        env23 11 = some (.pointer (.pointer false false roBytePtrTy) ⟨idS, 0⟩) ∧
        env23 12 = some (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) ∧
        env23 14 = some (.pointer (.pointer true false u8Ty) ⟨idB, 0⟩) ∧
        stB1.valid = true ∧ stB1.nextId = stB0.nextId ∧ stB1.nextAddress = stB0.nextAddress ∧
        (∀ m c, HeapBoundedBy stB0.heap m c → HeapBoundedBy stB1.heap m c) ∧
        (∃ cell, stB1.heap.lookup idB = some cell ∧ cell.type = u8Ty ∧ cell.writable = true) ∧
        Memory.load stB1 (.pointer (.pointer true false u8Ty) ⟨idB, 0⟩) = .ok (u8Val wantByte.toNat) ∧
        (∀ id, id ≠ idB → stB1.heap.lookup id = stB0.heap.lookup id) ∧
        (∀ last,
          Steps Generated.functions
            (.suspended ⟨⟨retTy, mark, args, ⟨
              .bind 44 (.scalar (.int false 64)) (.memory (.load (.local 12))) <|
              .bind 45 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 1) (.local 44)))) <|
              .bind 46 (.scalar (.int false 64)) (.memory (.scalar (.cast .unchecked (.int false 64) (.local 45)))) <|
              .bind 47 (.pointer true true (.scalar (.int false 8))) (.memory (.load (.local 8))) <|
              .bind 48 (.pointer true false (.scalar (.int false 8))) (.memory (.elementPointer (.local 47) (.local 46))) <|
              .bind 49 (.scalar (.int false 8)) (.memory (.load (.local 14))) <|
              .bind 50 (.scalar .unit) (.memory (.store (.local 48) (.local 49))) <|
              .bind 52 (.scalar (.int false 64)) (.memory (.load (.local 12))) <|
              .bind 53 (.scalar (.int false 64)) (.memory (.scalar (.arithmetic .add .unchecked (.local 52) (.constant (.int false 64 (1)))))) <|
              .bind 54 (.scalar .unit) (.memory (.store (.local 12) (.local 53))) <|
              (.jump 18 (.constant (.scalar .unit))), env23, stB1,
              .block 18 (.scalar .unit) (.repeat rfl 17) :: .loop 17 cfbLoopBody ::
              .block 16 (.scalar .unit) (.ret (.constant (.scalar .unit))) :: frames⟩⟩, callers, .reuse⟩) last →
          Steps Generated.functions
            (.suspended ⟨⟨retTy, mark, args, ⟨cfbLoopBody, env, st,
              .loop 17 cfbLoopBody :: .block 16 (.scalar .unit) (.ret (.constant (.scalar .unit))) :: frames⟩⟩, callers, .reuse⟩) last) := by
      by_cases hsoLt : srcOff.toNat < srcData.size
      · have hso_lt64 : srcOff.toNat < 2 ^ 64 := by omega
        have hremS_lt64 : srcData.size - srcOff.toNat < 2 ^ 64 := by omega
        have hloadI_B0 : Memory.load stB0 (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val k) := by
          rw [Memory.load_eq_of_lookup st stB0 true false u64Ty ⟨idI, 0⟩ (hothB0 _ hdisj_IB)]; exact hloadI
        by_cases hkIn : k < srcData.size - srcOff.toNat
        · have hidx_lt : srcOff.toNat + k < srcData.size := by omega
          have hidx_lt64 : srcOff.toNat + k < 2 ^ 64 := by omega
          have hsrcB0 : ByteArray.Region stB0 ⟨srcAddr, srcData.size⟩ false :=
            byteRegion_of_lookup_eq hsrc (hothB0 _ hdisj_BS.symm)
          have hloadS_B0 : Memory.load stB0 (.pointer (.pointer false false roBytePtrTy) ⟨idS, 0⟩) = .ok (.pointer roBytePtrTy srcAddr) := by
            rw [Memory.load_eq_of_lookup st stB0 false false roBytePtrTy ⟨idS, 0⟩ (hothB0 _ hdisj_BS'.symm)]; exact hloadS
          have hepS : Memory.elementPointer stB0 (.pointer roBytePtrTy srcAddr) (srcOff.toNat + k) =
              .ok (.pointer (.pointer false false u8Ty) ⟨srcAddr.allocation, srcAddr.offset + (srcOff.toNat + k)⟩) := by
            simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, u8Ty, roBytePtrTy] using
              region_elementPointer (view := ⟨srcAddr, srcData.size⟩) (mutable := false) hvB0 hsrcB0 hidx_lt
          have hloadByte : Memory.load stB0 (.pointer (.pointer false false u8Ty) ⟨srcAddr.allocation, srcAddr.offset + (srcOff.toNat + k)⟩) =
              .ok (u8Val wantByte.toNat) := by
            rw [load_eq_of_lookup' (hothB0 _ hdisj_BS.symm)]
            exact hsrcEq (srcOff.toNat + k) hidx_lt
          obtain ⟨stB1, hstB1, hvB1, hnidB1, hnaB1, hloadB1, hothB1, hcellB1⟩ :=
            store_root_ok stB0 idB u8Ty (u8Val wantByte.toNat) 1 1 rfl (by decide) hvB0 (u8_val_valid hwant_lt) rfl rfl rfl rfl hcellB0
          let eOut := env |>.set 19 (u64Val k) |>.set 20 (.scalar (.bool true)) |>.set 22 (.scalar .unit)
            |>.set 24 (.scalar (.int false 256 srcData.size)) |>.set 25 (.scalar (.bool true))
            |>.set 26 (u64Val srcOff.toNat) |>.set 28 (u64Val k)
            |>.set 29 (u64Val (srcData.size - srcOff.toNat)) |>.set 30 (.scalar (.bool true))
            |>.set 31 (u64Val k) |>.set 32 (u64Val (srcOff.toNat + k)) |>.set 33 (u64Val (srcOff.toNat + k))
            |>.set 34 (.pointer roBytePtrTy srcAddr)
            |>.set 35 (.pointer (.pointer false false u8Ty) ⟨srcAddr.allocation, srcAddr.offset + (srcOff.toNat + k)⟩)
            |>.set 36 (u8Val wantByte.toNat) |>.set 37 (.scalar .unit)
            |>.set 27 (.scalar .unit) |>.set 23 (.scalar .unit)
          refine ⟨eOut, stB1, by simp [eOut, env_set_ne, he1], by simp [eOut, env_set_ne, he3],
            by simp [eOut, env_set_ne, he4], by simp [eOut, env_set_ne, he5],
            by simp [eOut, env_set_ne, he8], by simp [eOut, env_set_ne, he11],
            by simp [eOut, env_set_ne, he12], by simp [eOut, env_set_ne, he14],
            hvB1, hnidB1, hnaB1, fun _ _ hb => heapBoundedBy_of_store hb hstB1, hcellB1, hloadB1, hothB1, ?_⟩
          intro last htail
          apply mc_block
          apply mc_bind (prim_load_eval (ref_local_eval he12 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hk_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he5, u64Val])) (u64_scalar_valid hlen_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 20 _) (bool_val_valid true))
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, he14]) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u8_val_valid (by decide : 0 < 256))) hstB0) unit_val_hasType
          apply mc_block
          apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he3, u64Val])) (u64_scalar_valid hsrcLen_lt64)) hsrcLen_lt64)
            (u256_val_hasType_of_lt64 hsrcLen_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he4, u256Val])) (u256_scalar_valid srcOff))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hsrcLen_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 25 _) (bool_val_valid true))
          apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he4, u256Val])) (u256_scalar_valid srcOff)) hso_lt64)
            (u64_val_hasType hso_lt64)
          apply mc_block
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hloadI_B0) (u64_val_hasType hk_lt64)
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he3, u64Val])) (u64_scalar_valid hsrcLen_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hso_lt64))
            (by omega) hremS_lt64) (u64_val_hasType hremS_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hremS_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 30 _) (bool_val_valid true))
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hloadI_B0) (u64_val_hasType hk_lt64)
          apply mc_bind (prim_add_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hso_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
            hidx_lt64) (u64_val_hasType hidx_lt64)
          apply mc_bind (prim_cast_nat_eval (m := 64)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hidx_lt64)) hidx_lt64)
            (u64_val_hasType hidx_lt64)
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he11]) (ptr_val_valid _ _ _ _)) hloadS_B0) (ptr_val_hasType _ _ _ _)
          apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 34 _) (ptr_val_valid _ _ _ _))
            (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hidx_lt64)) hepS) (ptr_val_hasType _ _ _ _)
          apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 35 _) (ptr_val_valid _ _ _ _)) hloadByte) (u8_val_hasType hwant_lt)
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, he14]) (ptr_val_valid _ _ _ _))
            (ref_local_eval (env_set_self _ 36 _) (u8_val_valid hwant_lt)) hstB1) unit_val_hasType
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          exact htail
        · have hwant0 : wantByte.toNat = 0 := by
            have hge : ¬ srcOff.toNat + k < srcData.size := by omega
            simp [wantByte, byteAt, hge]
          let eOut := env |>.set 19 (u64Val k) |>.set 20 (.scalar (.bool true)) |>.set 22 (.scalar .unit)
            |>.set 24 (.scalar (.int false 256 srcData.size)) |>.set 25 (.scalar (.bool true))
            |>.set 26 (u64Val srcOff.toNat) |>.set 28 (u64Val k)
            |>.set 29 (u64Val (srcData.size - srcOff.toNat)) |>.set 30 (.scalar (.bool false))
            |>.set 27 (.scalar .unit) |>.set 23 (.scalar .unit)
          refine ⟨eOut, stB0, by simp [eOut, env_set_ne, he1], by simp [eOut, env_set_ne, he3],
            by simp [eOut, env_set_ne, he4], by simp [eOut, env_set_ne, he5],
            by simp [eOut, env_set_ne, he8], by simp [eOut, env_set_ne, he11],
            by simp [eOut, env_set_ne, he12], by simp [eOut, env_set_ne, he14],
            hvB0, rfl, rfl, fun _ _ h => h, hcellB0, by rw [hwant0]; exact hloadB0, fun _ _ => rfl, ?_⟩
          intro last htail
          apply mc_block
          apply mc_bind (prim_load_eval (ref_local_eval he12 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hk_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he5, u64Val])) (u64_scalar_valid hlen_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 20 _) (bool_val_valid true))
          apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, he14]) (ptr_val_valid _ _ _ _))
            (ref_const_eval (u8_val_valid (by decide : 0 < 256))) hstB0) unit_val_hasType
          apply mc_block
          apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he3, u64Val])) (u64_scalar_valid hsrcLen_lt64)) hsrcLen_lt64)
            (u256_val_hasType_of_lt64 hsrcLen_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he4, u256Val])) (u256_scalar_valid srcOff))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hsrcLen_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 25 _) (bool_val_valid true))
          apply mc_bind (u64_cast_from_u256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he4, u256Val])) (u256_scalar_valid srcOff)) hso_lt64)
            (u64_val_hasType hso_lt64)
          apply mc_block
          apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he12]) (ptr_val_valid _ _ _ _)) hloadI_B0) (u64_val_hasType hk_lt64)
          apply mc_bind (prim_sub_nat_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he3, u64Val])) (u64_scalar_valid hsrcLen_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hso_lt64))
            (by omega) hremS_lt64) (u64_val_hasType hremS_lt64)
          apply mc_bind (prim_cmp_u_eval (op := .lt)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hremS_lt64))
            (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self _ 30 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          exact htail
      · have hwant0 : wantByte.toNat = 0 := by
          have hge : ¬ srcOff.toNat + k < srcData.size := by omega
          simp [wantByte, byteAt, hge]
        let eOut := env |>.set 19 (u64Val k) |>.set 20 (.scalar (.bool true)) |>.set 22 (.scalar .unit)
          |>.set 24 (.scalar (.int false 256 srcData.size)) |>.set 25 (.scalar (.bool false))
          |>.set 23 (.scalar .unit)
        refine ⟨eOut, stB0, by simp [eOut, env_set_ne, he1], by simp [eOut, env_set_ne, he3],
          by simp [eOut, env_set_ne, he4], by simp [eOut, env_set_ne, he5],
          by simp [eOut, env_set_ne, he8], by simp [eOut, env_set_ne, he11],
          by simp [eOut, env_set_ne, he12], by simp [eOut, env_set_ne, he14],
          hvB0, rfl, rfl, fun _ _ h => h, hcellB0, by rw [hwant0]; exact hloadB0, fun _ _ => rfl, ?_⟩
        intro last htail
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval he12 (ptr_val_valid _ _ _ _)) hloadI) (u64_val_hasType hk_lt64)
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he5, u64Val])) (u64_scalar_valid hlen_lt64))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 20 _) (bool_val_valid true))
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, he14]) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u8_val_valid (by decide : 0 < 256))) hstB0) unit_val_hasType
        apply mc_block
        apply mc_bind (u256_cast_from_u64_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he3, u64Val])) (u64_scalar_valid hsrcLen_lt64)) hsrcLen_lt64)
          (u256_val_hasType_of_lt64 hsrcLen_lt64)
        apply mc_bind (prim_cmp_u_eval (op := .lt)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he4, u256Val])) (u256_scalar_valid srcOff))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self])) (u256_scalar_valid_of_lt64 hsrcLen_lt64))
          (by simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; omega)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 25 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact htail
    obtain ⟨env23, stB1, he23_1, he23_3, he23_4, he23_5, he23_8, he23_11, he23_12, he23_14,
      hvB1, hnidB1, hnaB1, hhbB1, hcellB1, hloadB1, hothB1, hto23⟩ := hblk23
    have hmemB1 : ByteArray.Region stB1 ⟨memAddr, memCap⟩ true :=
      byteRegion_of_lookup_eq hmem (by rw [hothB1 _ hdisj_BM.symm, hothB0 _ hdisj_BM.symm])
    have hloadD_B1 : Memory.load stB1 (.pointer (.pointer false false memPtrTy) ⟨idD, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
      rw [Memory.load_eq_of_lookup st stB1 false false memPtrTy ⟨idD, 0⟩ (by rw [hothB1 _ hdisj_BD.symm, hothB0 _ hdisj_BD.symm])]; exact hloadD
    have hloadI_B1 : Memory.load stB1 (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val k) := by
      rw [Memory.load_eq_of_lookup st stB1 true false u64Ty ⟨idI, 0⟩ (by rw [hothB1 _ hdisj_IB, hothB0 _ hdisj_IB])]; exact hloadI
    have hepD : Memory.elementPointer stB1 (.pointer memPtrTy memAddr) (dstOff + k) =
        .ok (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dstOff + k)⟩) := by
      simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, u8Ty, memPtrTy] using
        region_elementPointer (view := ⟨memAddr, memCap⟩) (mutable := true) hvB1 hmemB1 hdk_lt
    obtain ⟨stM, hstM, hvM, hnidM, hnaM, hhbM, hmemM, hwritten, hothM_bytes, hothM_id⟩ :=
      mem_byte_store_step hvB1 hmemB1 hdk_lt hwant_lt
    have hloadI_M : Memory.load stM (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val k) := by
      rw [Memory.load_eq_of_lookup stB1 stM true false u64Ty ⟨idI, 0⟩ (hothM_id _ hdisj_IM)]; exact hloadI_B1
    have hcellI_M : ∃ cell, stM.heap.lookup idI = some cell ∧ cell.type = u64Ty ∧ cell.writable = true := by
      obtain ⟨c, hlu, hty, hwr⟩ := hcellI
      exact ⟨c, by rw [hothM_id _ hdisj_IM, hothB1 _ hdisj_IB, hothB0 _ hdisj_IB]; exact hlu, hty, hwr⟩
    obtain ⟨stI, hstI, hvI, hnidI, hnaI, hloadI_new, _, hothI_id, hcellI_new, _⟩ :=
      store_word8_root_ok stM idI u64Ty (u64Val (k + 1)) rfl hvM (u64_val_valid hk1_lt64) rfl rfl rfl rfl hcellI_M
    have hmemI : ByteArray.Region stI ⟨memAddr, memCap⟩ true :=
      byteRegion_of_lookup_eq hmemM (hothI_id _ hdisj_IM.symm)
    have hsrcI : ByteArray.Region stI ⟨srcAddr, srcData.size⟩ false :=
      byteRegion_of_lookup_eq hsrc (by rw [hothI_id _ hdisj_IS.symm, hothM_id _ hdisj_MS.symm, hothB1 _ hdisj_BS.symm, hothB0 _ hdisj_BS.symm])
    have hsrcEqI : ∀ i, i < srcData.size →
        Memory.load stI (.pointer (.pointer false false u8Ty) ⟨srcAddr.allocation, srcAddr.offset + i⟩) =
          .ok (u8Val (byteAt srcData i).toNat) := by
      intro i hi
      rw [load_eq_of_lookup' (show stI.heap.lookup srcAddr.allocation = st.heap.lookup srcAddr.allocation by
        rw [hothI_id _ hdisj_IS.symm, hothM_id _ hdisj_MS.symm, hothB1 _ hdisj_BS.symm, hothB0 _ hdisj_BS.symm])]
      exact hsrcEq i hi
    have hloadD_I : Memory.load stI (.pointer (.pointer false false memPtrTy) ⟨idD, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
      rw [Memory.load_eq_of_lookup stB1 stI false false memPtrTy ⟨idD, 0⟩ (by rw [hothI_id _ hdisj_ID.symm, hothM_id _ hdisj_DM])]; exact hloadD_B1
    have hloadS_I : Memory.load stI (.pointer (.pointer false false roBytePtrTy) ⟨idS, 0⟩) = .ok (.pointer roBytePtrTy srcAddr) := by
      rw [Memory.load_eq_of_lookup st stI false false roBytePtrTy ⟨idS, 0⟩
        (by rw [hothI_id _ hdisj_IS'.symm, hothM_id _ hdisj_SM, hothB1 _ hdisj_BS'.symm, hothB0 _ hdisj_BS'.symm])]; exact hloadS
    have hcellB_I : ∃ cell, stI.heap.lookup idB = some cell ∧ cell.type = u8Ty ∧ cell.writable = true := by
      obtain ⟨c, hlu, hty, hwr⟩ := hcellB1
      exact ⟨c, by rw [hothI_id _ hdisj_IB.symm, hothM_id _ hdisj_BM]; exact hlu, hty, hwr⟩
    have hloadI_new' : Memory.load stI (.pointer (.pointer true false u64Ty) ⟨idI, 0⟩) = .ok (u64Val (len - rem')) := by
      rw [show len - rem' = k + 1 by omega]; exact hloadI_new
    let eNext := env23 |>.set 44 (u64Val k) |>.set 45 (u64Val (dstOff + k)) |>.set 46 (u64Val (dstOff + k))
      |>.set 47 (.pointer memPtrTy memAddr)
      |>.set 48 (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dstOff + k)⟩)
      |>.set 49 (u8Val wantByte.toNat) |>.set 50 (.scalar .unit)
      |>.set 52 (u64Val k) |>.set 53 (u64Val (k + 1)) |>.set 54 (.scalar .unit)
      |>.set 18 (.scalar .unit)
    obtain ⟨envEnd, stEnd, htail, hvEnd, hnidEnd, hnaEnd, hhbEnd, hmemEnd, hbytesEnd, hothMEnd, hothEnd⟩ :=
      ih eNext stI (by omega)
        (by simp [eNext, env_set_ne, he23_1]) (by simp [eNext, env_set_ne, he23_3])
        (by simp [eNext, env_set_ne, he23_4]) (by simp [eNext, env_set_ne, he23_5])
        (by simp [eNext, env_set_ne, he23_8]) (by simp [eNext, env_set_ne, he23_11])
        (by simp [eNext, env_set_ne, he23_12]) (by simp [eNext, env_set_ne, he23_14])
        hvI hmemI hsrcI hsrcEqI hloadD_I hloadS_I hcellI_new hloadI_new' hcellB_I
    refine ⟨envEnd, stEnd, ?_, hvEnd, by omega, by omega,
      fun m c hb => hhbEnd m c (heapBoundedBy_of_store (hhbM m c (hhbB1 m c (heapBoundedBy_of_store hb hstB0))) hstI), hmemEnd, ?_, ?_, ?_⟩
    · apply hto23
      apply mc_bind (prim_load_eval (ref_local_eval he23_12 (ptr_val_valid _ _ _ _)) hloadI_B1) (u64_val_hasType hk_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, he23_1, u64Val])) (u64_scalar_valid hdst_lt64))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
        hdk_lt64) (u64_val_hasType hdk_lt64)
      apply mc_bind (prim_cast_nat_eval (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hdk_lt64)) hdk_lt64)
        (u64_val_hasType hdk_lt64)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he23_8]) (ptr_val_valid _ _ _ _)) hloadD_B1) (ptr_val_hasType _ _ _ _)
      apply mc_bind (StepBase.prim_elementPointer_eval (ref_local_eval (env_set_self _ 47 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env_set_ne, env_set_self, u64Val]) (u64_val_valid hdk_lt64)) hepD) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he23_14]) (ptr_val_valid _ _ _ _)) hloadB1) (u8_val_hasType hwant_lt)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 49 _) (u8_val_valid hwant_lt)) hstM) unit_val_hasType
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env_set_ne, he23_12]) (ptr_val_valid _ _ _ _)) hloadI_M) (u64_val_hasType hk_lt64)
      apply mc_bind (prim_add_nat_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_self, u64Val])) (u64_scalar_valid hk_lt64))
        (scalar_ref_const_eval (u64_scalar_valid (by omega : 1 < 2 ^ 64))) hk1_lt64) (u64_val_hasType hk1_lt64)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, he23_12]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self _ 53 _) (u64_val_valid hk1_lt64)) hstI) unit_val_hasType
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_repeat_hit
      exact htail
    · intro i hi1 hi2
      by_cases hieq : i = k
      · subst hieq
        rw [hothMEnd (dstOff + k) (by omega),
          load_eq_of_lookup' (hothI_id _ hdisj_IM.symm)]
        exact hwritten
      · exact hbytesEnd i (by omega) hi2
    · intro j hj
      rw [hothMEnd j (by omega),
        load_eq_of_lookup' (hothI_id _ hdisj_IM.symm),
        hothM_bytes j (by omega),
        load_eq_of_lookup' (show stB1.heap.lookup memAddr.allocation = st.heap.lookup memAddr.allocation by
          rw [hothB1 _ hdisj_BM.symm, hothB0 _ hdisj_BM.symm])]
    · intro id h1 h2 h3
      rw [hothEnd id h1 h2 h3, hothI_id id h2, hothM_id id h1, hothB1 id h3, hothB0 id h3]

/-- Contract for `FunctionId.fn_copyFromBufZeroPadded` (id 22) under `ResourcePolicy.reuse`. -/
theorem call_copyFromBufZeroPadded (st : State) (memAddr srcAddr : Address)
    (memCap dstOff len : Nat) (srcData : ByteArray) (srcOff : U256)
    (hv : st.valid = true) (hpos : 0 < st.nextAddress)
    (hhead : st.nextAddress + 64 < Memory.addressLimit)
    (hmem : ByteArray.Region st ⟨memAddr, memCap⟩ true)
    (hsrc : ByteArray.Region st ⟨srcAddr, srcData.size⟩ false)
    (hdisj : memAddr.allocation ≠ srcAddr.allocation)
    (hmem_lt : memAddr.allocation < st.nextId)
    (hsrc_lt : srcAddr.allocation < st.nextId)
    (hfit : dstOff + len ≤ memCap) (hmemCap : memCap ≤ 0xFFFFFF) (hsrcBound : srcData.size < 2 ^ 32)
    (hsrcEq : ∀ i, i < srcData.size →
      Memory.load st (.pointer (.pointer false false u8Ty) ⟨srcAddr.allocation, srcAddr.offset + i⟩) =
        .ok (u8Val (byteAt srcData i).toNat)) :
    ∃ after,
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_copyFromBufZeroPadded
          [.pointer memPtrTy memAddr, u64Val dstOff, .pointer roBytePtrTy srcAddr,
           u64Val srcData.size, u256Val srcOff, u64Val len] st .reuse)
        (.finished (.ok (.scalar .unit)) after) ∧
      after.valid = true ∧
      PreservesHeapBounds st after ∧
      0 < after.nextAddress ∧
      after.nextAddress ≤ max 8 st.nextAddress ∧
      ByteArray.Region after ⟨memAddr, memCap⟩ true ∧
      (∀ i, i < len →
        Memory.load after (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + (dstOff + i)⟩) =
          .ok (u8Val (byteAt srcData (srcOff.toNat + i)).toNat)) ∧
      (∀ j, ¬ (dstOff ≤ j ∧ j < dstOff + len) →
        Memory.load after (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩) =
        Memory.load st (.pointer (.pointer true false u8Ty) ⟨memAddr.allocation, memAddr.offset + j⟩)) ∧
      (∀ id, id < st.nextId → id ≠ memAddr.allocation → after.heap.lookup id = st.heap.lookup id) := by
  have hb0 := heapBoundedBy_of_valid st hv
  have hdst_lt64 : dstOff < 2 ^ 64 := by omega
  have hsrcLen_lt64 : srcData.size < 2 ^ 64 := by omega
  have hlen_lt64 : len < 2 ^ 64 := by omega
  have h0_lt64 : 0 < 2 ^ 64 := by omega
  let args : List Value :=
    [.pointer memPtrTy memAddr, u64Val dstOff, .pointer roBytePtrTy srcAddr,
     u64Val srcData.size, u256Val srcOff, u64Val len]
  have hacc : fn_copyFromBufZeroPadded.accepts args st = true := by
    simp [Function.accepts, fn_copyFromBufZeroPadded, args, hv,
      u64_val_hasType hdst_lt64, u64_val_hasType hsrcLen_lt64, u64_val_hasType hlen_lt64,
      u256_val_hasType, ptr_val_hasType, memPtrTy, roBytePtrTy]
  have hstart : start Generated.functions FunctionId.fn_copyFromBufZeroPadded args st .reuse =
      .suspended ⟨⟨.scalar .unit, st.nextId, args, ⟨fn_copyFromBufZeroPadded.body, fun _ => none, st, []⟩⟩, [], .reuse⟩ := by
    simp only [start, fn_copyFromBufZeroPadded_lookup, hacc, ↓reduceIte]; rfl
  obtain ⟨st1, st2, halloc1, hst2, hcast2, hv2, hnid2, hna2, hpos2, hloadD2, hoth2, hpb2⟩ :=
    alloc_store_ptr_const memPtrTy (.pointer memPtrTy memAddr) rfl hv hpos (by omega)
      (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  obtain ⟨st3, st4, halloc3, hst4, hcast4, hv4, hnid4, hna4, hpos4, hloadS4, hoth4, hpb4⟩ :=
    alloc_store_ptr_const roBytePtrTy (.pointer roBytePtrTy srcAddr) rfl hv2 hpos2 (by omega)
      (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  obtain ⟨st5, st6, halloc5, hst6, hv6, hnid6, hna6, hpos6, hloadI6, hcellI6, hoth6, hpb6⟩ :=
    alloc_store_u64 0 hv4 hpos4 (by omega) h0_lt64
  obtain ⟨st7, st8, halloc7, hst8, hv8, hnid8, hna8, hpos8, _, hcellB8, hoth8, hpb8⟩ :=
    alloc_store_u8 0 hv6 hpos6 (by omega) (by decide : 0 < 256)
  have hnid2' : st2.nextId = st.nextId + 1 := hnid2
  have hnid4' : st4.nextId = st.nextId + 2 := by omega
  have hnid6' : st6.nextId = st.nextId + 3 := by omega
  rw [hnid2'] at halloc3 hst4 hcast4 hloadS4
  rw [hnid4'] at halloc5 hst6 hloadI6 hcellI6
  rw [hnid6'] at halloc7 hst8 hcellB8
  have hoth_0_8 : ∀ id, id < st.nextId → st8.heap.lookup id = st.heap.lookup id := by
    intro id hid
    rw [hoth8 id (by omega), hoth6 id (by omega), hoth4 id (by omega), hoth2 id hid]
  have hmem8 : ByteArray.Region st8 ⟨memAddr, memCap⟩ true :=
    byteRegion_of_lookup_eq hmem (hoth_0_8 _ hmem_lt)
  have hsrc8 : ByteArray.Region st8 ⟨srcAddr, srcData.size⟩ false :=
    byteRegion_of_lookup_eq hsrc (hoth_0_8 _ hsrc_lt)
  have hsrcEq8 : ∀ i, i < srcData.size →
      Memory.load st8 (.pointer (.pointer false false u8Ty) ⟨srcAddr.allocation, srcAddr.offset + i⟩) =
        .ok (u8Val (byteAt srcData i).toNat) := by
    intro i hi
    rw [load_eq_of_lookup' (hoth_0_8 _ hsrc_lt)]; exact hsrcEq i hi
  have hloadD8 : Memory.load st8 (.pointer (.pointer false false memPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer memPtrTy memAddr) := by
    rw [Memory.load_eq_of_lookup st2 st8 false false memPtrTy ⟨st.nextId, 0⟩
      (by rw [hoth8 st.nextId (by omega), hoth6 st.nextId (by omega), hoth4 st.nextId (by omega)])]; exact hloadD2
  have hloadS8 : Memory.load st8 (.pointer (.pointer false false roBytePtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer roBytePtrTy srcAddr) := by
    rw [Memory.load_eq_of_lookup st4 st8 false false roBytePtrTy ⟨st.nextId + 1, 0⟩
      (by rw [hoth8 (st.nextId + 1) (by omega), hoth6 (st.nextId + 1) (by omega)])]; exact hloadS4
  have hcellI8 : ∃ cell, st8.heap.lookup (st.nextId + 2) = some cell ∧ cell.type = u64Ty ∧ cell.writable = true := by
    obtain ⟨c, hlu, hty, hwr⟩ := hcellI6
    exact ⟨c, by rw [hoth8 (st.nextId + 2) (by omega)]; exact hlu, hty, hwr⟩
  have hloadI8 : Memory.load st8 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩) = .ok (u64Val (len - len)) := by
    rw [Nat.sub_self, Memory.load_eq_of_lookup st6 st8 true false u64Ty ⟨st.nextId + 2, 0⟩ (hoth8 (st.nextId + 2) (by omega))]
    exact hloadI6
  let eCfb := (Control.Env.set (fun _ => none) 0 (.pointer memPtrTy memAddr))
    |>.set 1 (u64Val dstOff) |>.set 2 (.pointer roBytePtrTy srcAddr)
    |>.set 3 (u64Val srcData.size) |>.set 4 (u256Val srcOff) |>.set 5 (u64Val len)
    |>.set 6 (.pointer (.pointer true false memPtrTy) ⟨st.nextId, 0⟩) |>.set 7 (.scalar .unit)
    |>.set 8 (.pointer (.pointer false false memPtrTy) ⟨st.nextId, 0⟩)
    |>.set 9 (.pointer (.pointer true false roBytePtrTy) ⟨st.nextId + 1, 0⟩) |>.set 10 (.scalar .unit)
    |>.set 11 (.pointer (.pointer false false roBytePtrTy) ⟨st.nextId + 1, 0⟩)
    |>.set 12 (.pointer (.pointer true false u64Ty) ⟨st.nextId + 2, 0⟩) |>.set 13 (.scalar .unit)
    |>.set 14 (.pointer (.pointer true false u8Ty) ⟨st.nextId + 3, 0⟩) |>.set 15 (.scalar .unit)
  obtain ⟨envEnd, stEnd, hloop, hvEnd, hnidEnd, hnaEnd, hhbEnd, hmemEnd, hbytesEnd, hothMEnd, hothEnd⟩ :=
    cfb_loop (.scalar .unit) st.nextId args [] [] st.nextId (st.nextId + 1) (st.nextId + 2) (st.nextId + 3)
      memAddr srcAddr memCap dstOff len srcData srcOff hfit hmemCap hsrcBound hdisj
      (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
      (by omega) (by omega) (by omega) (by omega) (by omega)
      len eCfb st8 (by omega)
      (by simp [eCfb, env_set_ne, env_set_self]) (by simp [eCfb, env_set_ne, env_set_self])
      (by simp [eCfb, env_set_ne, env_set_self]) (by simp [eCfb, env_set_ne, env_set_self])
      (by simp [eCfb, env_set_ne, env_set_self]) (by simp [eCfb, env_set_ne, env_set_self])
      (by simp [eCfb, env_set_ne, env_set_self]) (by simp [eCfb, env_set_ne, env_set_self])
      hv8 hmem8 hsrc8 hsrcEq8 hloadD8 hloadS8 hcellI8 hloadI8 hcellB8
  have hpb_0_End : PreservesHeapBounds st stEnd :=
    preservesHeapBounds_trans hpb2
      (preservesHeapBounds_trans hpb4
        (preservesHeapBounds_trans hpb6
          (preservesHeapBounds_trans hpb8 ⟨by omega, fun m _ c hb => hhbEnd m c hb⟩)))
  let after := Memory.cleanupReusing st.nextId stEnd
  refine ⟨after, ?_, cleanupReusing_valid stEnd st.nextId hvEnd,
    preservesHeapBounds_trans hpb_0_End (preservesHeapBounds_of_cleanupReusing stEnd st.nextId),
    cleanupReusing_nextAddress_pos st.nextId stEnd,
    cleanupReusing_nextAddress_le (hpb_0_End.2 st.nextId (Nat.le_refl _) st.nextAddress hb0),
    byteRegion_of_lookup_eq hmemEnd (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt),
    fun i hi => by
      rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt)]
      exact hbytesEnd i (by omega) hi,
    fun j hj => by
      rw [load_eq_of_lookup' (cleanupReusing_lookup_lt stEnd st.nextId _ hmem_lt),
        hothMEnd j (by omega),
        load_eq_of_lookup' (hoth_0_8 _ hmem_lt)],
    fun id hid hne => by
      rw [cleanupReusing_lookup_lt stEnd st.nextId id hid, hothEnd id hne (by omega) (by omega), hoth_0_8 id hid]⟩
  rw [hstart]; dsimp only [fn_copyFromBufZeroPadded]
  apply mc_bind (prim_argument_eval (args := args) (idx := 0) (v := .pointer memPtrTy memAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_argument_eval (args := args) (idx := 1) (v := u64Val dstOff) rfl (u64_val_valid hdst_lt64)) (u64_val_hasType hdst_lt64)
  apply mc_bind (prim_argument_eval (args := args) (idx := 2) (v := .pointer roBytePtrTy srcAddr) rfl (ptr_val_valid _ _ _ _)) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_argument_eval (args := args) (idx := 3) (v := u64Val srcData.size) rfl (u64_val_valid hsrcLen_lt64)) (u64_val_hasType hsrcLen_lt64)
  apply mc_bind (prim_argument_eval (args := args) (idx := 4) (v := u256Val srcOff) rfl (u256_val_valid srcOff)) (u256_val_hasType srcOff)
  apply mc_bind (prim_argument_eval (args := args) (idx := 5) (v := u64Val len) rfl (u64_val_valid hlen_lt64)) (u64_val_hasType hlen_lt64)
  apply mc_bind (prim_alloc_eval halloc1) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 6 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hst2) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast2) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval halloc3) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 9 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hst4) unit_val_hasType
  apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast4) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_alloc_eval halloc5) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 12 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u64_val_valid h0_lt64)) hst6) unit_val_hasType
  apply mc_bind (prim_alloc_eval halloc7) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 14 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u8_val_valid (by decide : 0 < 256))) hst8) unit_val_hasType
  apply mc_block
  apply mc_loop
  apply mc_trans hloop
  exact mc_ret_top (ref_const_eval unit_val_valid) unit_val_hasType

end GuillotineEthLib.StepMemHelpers
