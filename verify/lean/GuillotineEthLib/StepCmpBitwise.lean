/-
  GuillotineEthLib.StepCmpBitwise

  Verified `MemoryCallMachine.Steps` contract (under `ResourcePolicy.reuse`)
  for `FunctionId.fn_stepCmpBitwise` (id 13) in
  `GuillotineZean.EvmStep.Generated.functions`:
    - Unary (`0x15` ISZERO, `0x19` NOT, `0x1e` CLZ)
    - Binary (`0x10` LT, `0x11` GT, `0x12` SLT, `0x13` SGT, `0x14` EQ,
      `0x16` AND, `0x17` OR, `0x18` XOR, `0x1a` BYTE, `0x1b` SHL,
      `0x1c` SHR, `0x1d` SAR)

  Directly refines `EthLib.Execution.Evm.step .fusaka` on every opcode in
  `0x10..0x1e` (including stack underflow, out-of-gas, gas accounting, and
  full `FrameRel` preservation).
-/
import GuillotineEthLib.StepArithCmp

namespace GuillotineEthLib.StepCmpBitwise

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.EvmStep
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepPureOpsA
open GuillotineEthLib.StepPureOpsB
open GuillotineEthLib.StepArithCmp
open EthLib.Base (U256 byteAt)
open EthLib.Execution.Evm

set_option maxHeartbeats 3200000
set_option maxRecDepth 4000

/-! ## Pure word-level bridge lemmas for comparison & bitwise ops -/

private theorem u256_allOnes_toNat :
    (BitVec.allOnes 256).toNat =
      115792089237316195423570985008687907853269984665640564039457584007913129639935 := by
  decide

private theorem u256_32_toNat : (BitVec.ofNat 256 32).toNat = 32 := by decide

private theorem u256_256_toNat : (BitVec.ofNat 256 256).toNat = 256 := by decide

private theorem ethlib_isZero_eq (x : U256) :
    isZero x = if x = 0 then (1 : U256) else 0 := by
  unfold isZero; rfl

private theorem ethlib_bitwiseNot_eq (x : U256) :
    bitwiseNot x = x ^^^ BitVec.allOnes 256 := by
  unfold bitwiseNot
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  rw [BitVec.getLsbD_not, BitVec.getLsbD_xor, BitVec.getLsbD_allOnes]
  simp [hi]

private theorem ethlib_lessThan_eq (x y : U256) :
    lessThan x y = if x.toNat < y.toNat then (1 : U256) else 0 := by
  unfold lessThan; rfl

private theorem ethlib_greaterThan_eq (x y : U256) :
    greaterThan x y = if y.toNat < x.toNat then (1 : U256) else 0 := by
  unfold greaterThan
  by_cases h : x.toNat > y.toNat <;> simp [h, gt_iff_lt]

private theorem ethlib_signedLessThan_eq (x y : U256) :
    signedLessThan x y = if x.toSigned < y.toSigned then (1 : U256) else 0 := by
  unfold signedLessThan; rfl

private theorem ethlib_signedGreaterThan_eq (x y : U256) :
    signedGreaterThan x y = if y.toSigned < x.toSigned then (1 : U256) else 0 := by
  unfold signedGreaterThan
  by_cases h : x.toSigned > y.toSigned <;> simp [h, gt_iff_lt]

private theorem ethlib_equal_eq (x y : U256) :
    equal x y = if x.toNat = y.toNat then (1 : U256) else 0 := by
  unfold equal
  by_cases h : x = y
  · subst h; simp
  · have hne : x.toNat ≠ y.toNat := fun he => h (BitVec.eq_of_toNat_eq he)
    simp [h, hne]

private theorem ethlib_getByte_eq (idx val : U256) :
    getByte idx val =
      if 32 ≤ idx.toNat then (0 : U256)
      else (val >>> ((31 - idx.toNat) * 8)) &&& (BitVec.ofNat 256 255) := by
  unfold getByte
  by_cases hge : 32 ≤ idx.toNat
  · have hnotlt : ¬ idx.toNat < 32 := by omega
    simp [hge, hnotlt]
  · have hlt : idx.toNat < 32 := by omega
    simp only [hge, hlt, ↓reduceIte]
    have hshift : 8 * (31 - idx.toNat) = (31 - idx.toNat) * 8 := Nat.mul_comm 8 _
    apply BitVec.eq_of_toNat_eq
    have h255 : (BitVec.ofNat 256 255).toNat = 255 := by decide
    simp only [BitVec.toNat_and, BitVec.toNat_ushiftRight, h255, hshift]
    rw [show (255 : U256).toNat = 255 from by decide]

private theorem ethlib_bitwiseShl_eq (shift val : U256) :
    bitwiseShl shift val = if 256 ≤ shift.toNat then (0 : U256) else val <<< shift.toNat := by
  unfold bitwiseShl
  by_cases hge : 256 ≤ shift.toNat
  · have hnotlt : ¬ shift.toNat < 256 := by omega
    simp [hge, hnotlt]
  · have hlt : shift.toNat < 256 := by omega
    simp [hge, hlt]

private theorem ethlib_bitwiseShr_eq (shift val : U256) :
    bitwiseShr shift val = if 256 ≤ shift.toNat then (0 : U256) else val >>> shift.toNat := by
  unfold bitwiseShr
  by_cases hge : 256 ≤ shift.toNat
  · have hnotlt : ¬ shift.toNat < 256 := by omega
    simp [hge, hnotlt]
  · have hlt : shift.toNat < 256 := by omega
    simp [hge, hlt]

/-! ## Binary-switch spec & step combinators -/

private def cmpBitBinSpec (op : Nat) (x y : U256) : U256 :=
  if op = 16 then lessThan x y
  else if op = 17 then greaterThan x y
  else if op = 18 then signedLessThan x y
  else if op = 19 then signedGreaterThan x y
  else if op = 20 then equal x y
  else if op = 22 then bitwiseAnd x y
  else if op = 23 then bitwiseOr x y
  else if op = 24 then bitwiseXor x y
  else if op = 26 then getByte x y
  else if op = 27 then bitwiseShl x y
  else if op = 28 then bitwiseShr x y
  else bitwiseSar x y

private theorem ethlib_step_cmpBitBin {e : Evm .fusaka Nat} {op : Nat}
    (hpc : e.pc < e.code.size) (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hbin : op = 16 ∨ op = 17 ∨ op = 18 ∨ op = 19 ∨ op = 20 ∨ op = 22 ∨ op = 23 ∨ op = 24 ∨ op = 26 ∨ op = 27 ∨ op = 28 ∨ op = 29) :
    EthLib.Execution.Evm.step .fusaka e = .next <$> binaryOp 3 (cmpBitBinSpec op) e := by
  have hop_lt : op < 256 := by rcases hbin with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> decide
  have hbyte : byteAt e.code e.pc = UInt8.ofNat op := by
    apply UInt8.eq_of_toBitVec_eq; apply BitVec.eq_of_toNat_eq
    rw [show (UInt8.ofNat op).toBitVec.toNat = op by simp [UInt8.ofNat, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hop_lt]]
    exact hop_eq
  rcases hbin with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl

/-- Helper: skips one false `inRanges` branch in a switch chain. -/
private theorem mc_inRanges_skip {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {bid op k : Nat} {tCode fCode : Code} {last : Execution}
    (hop : op < 256) (hne : op ≠ k) (h0 : env 0 = some (u8Val op))
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨fCode, env.set bid (.scalar (.bool false)), st, frames⟩⟩, [], .reuse⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨
      .bind bid (.scalar .bool) (.memory (.scalar (.inRanges (.local 0) [(k, k)]))) <|
      .branch (.local bid) tCode fCode, env, st, frames⟩⟩, [], .reuse⟩) last := by
  have hinR : (MemoryAir.Prim.scalar (.inRanges (Scalar.Ref.local 0) [(k, k)])).eval args env st =
      (.ok (.scalar (.bool false)), st) := by
    have := prim_inRanges_u8_eval (args := args) (env := env) (st := st) (ref := .local 0) (op := op) (lo := k) (hi := k)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h0)) (u8_scalar_valid hop))
    simpa [show decide (k ≤ op ∧ op ≤ k) = false by exact decide_eq_false (by omega)] using this
  apply mc_bind hinR (bool_val_hasType false)
  apply mc_branch_false (ref_local_eval (env_set_self env bid _) (bool_val_valid false))
  exact htail

/-- Helper: takes the true `inRanges` branch in a switch chain. -/
private theorem mc_inRanges_take {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {bid op : Nat} {tCode fCode : Code} {last : Execution}
    (hop : op < 256) (h0 : env 0 = some (u8Val op))
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨tCode, env.set bid (.scalar (.bool true)), st, frames⟩⟩, [], .reuse⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨
      .bind bid (.scalar .bool) (.memory (.scalar (.inRanges (.local 0) [(op, op)]))) <|
      .branch (.local bid) tCode fCode, env, st, frames⟩⟩, [], .reuse⟩) last := by
  have hinR : (MemoryAir.Prim.scalar (.inRanges (Scalar.Ref.local 0) [(op, op)])).eval args env st =
      (.ok (.scalar (.bool true)), st) := by
    have := prim_inRanges_u8_eval (args := args) (env := env) (st := st) (ref := .local 0) (op := op) (lo := op) (hi := op)
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h0)) (u8_scalar_valid hop))
    simpa using this
  apply mc_bind hinR (bool_val_hasType true)
  apply mc_branch_true (ref_local_eval (env_set_self env bid _) (bool_val_valid true))
  exact htail

private def cmpBitRestBody : Code :=
  match Generated.fn_stepCmpBitwise.body with
  | .bind 0 _ _ (.bind 1 _ _ (.bind 2 _ _ (.bind 3 _ _ (.bind 4 _ _ (.bind 5 _ _
    (.bind 6 _ _ (.bind 7 _ _ (.bind 8 _ _ (.bind 9 _ _ (.bind 10 _ _ (.bind 11 _ _ r))))))))))) => r
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def cmpBitAfter12 : Code :=
  match cmpBitRestBody with
  | .block 12 _ _ r => r
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def cmpBitUnBody : Code :=
  match cmpBitRestBody with
  | .block 12 _ (.bind 13 _ _ (.block 14 _ _ (.block 19 _ _ (.branch _ ub _)))) _ => ub
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def cmpBitAfter30 : Code :=
  match cmpBitUnBody with
  | .block 24 _ _ (.block 30 _ _ r) => r
  | _ => .ret (.constant (.scalar (.int false 8 0)))

private def cmpBitCommitUn : Code :=
  .bind 67 (.scalar .unit) (.memory (.store (.local 49) (.local 50))) <|
  .bind 68 regsPtrTy (.memory (.load (.local 5))) <|
  .bind 69 (.pointer true false u64Ty) (.memory (.elementPointer (.local 68) (.constant (.scalar (.int false 64 0))))) <|
  .bind 70 u64Ty (.memory (.load (.local 69))) <|
  .bind 71 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 70) (.constant (.int false 64 1))))) <|
  .bind 72 (.scalar .unit) (.memory (.store (.local 69) (.local 71))) <|
  .ret (.constant (.scalar (.int false 8 0)))

private def cmpBitBlk50Code : Code :=
  match cmpBitAfter30 with
  | .block 35 _ _ (.bind 41 _ _ (.bind 42 _ _ (.bind 43 _ _ (.bind 44 _ _ (.bind 45 _ _
    (.bind 46 _ _ (.bind 47 _ _ (.bind 48 _ _ (.bind 49 _ _ r))))))))) => r
  | _ => cmpBitCommitUn

private theorem cmpBitUnBody_eq :
    cmpBitUnBody =
      .block 24 (.scalar .unit) (
        .bind 25 (.scalar .bool) (.memory (.scalar (.comparison .lt (.local 11) (.constant (.int false 64 1))))) <|
        .branch (.local 25)
          (.bind 26 u8Ty (.call Generated.FunctionId.fn_haltError [(.local 1), (.constant (.scalar (.int false 8 5)))]) <|
           .ret (.local 26))
          (.jump 24 (.constant (.scalar .unit)))
      ) (
        .block 30 u64Ty (
          .bind 31 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 0) (.constant (.int false 8 30))))) <|
          .branch (.local 31)
            (.jump 30 (.constant (.scalar (.int false 64 5))))
            (.jump 30 (.constant (.scalar (.int false 64 3))))
        ) cmpBitAfter30
      ) := rfl

private theorem cmpBitAfter30_eq :
    cmpBitAfter30 =
      .block 35 (.scalar .unit) (
        .bind 36 (.scalar .bool) (.call Generated.FunctionId.fn_chargeGas [(.local 1), (.local 30)]) <|
        .bind 37 (.scalar .bool) (.memory (.booleanNot (.local 36))) <|
        .branch (.local 37)
          (.ret (.constant (.scalar (.int false 8 4))))
          (.jump 35 (.constant (.scalar .unit)))
      ) (
        .bind 41 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 1))))) <|
        .bind 42 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 41)))) <|
        .bind 43 stackPtrTy (.memory (.load (.local 8))) <|
        .bind 44 (.pointer true false u256Ty) (.memory (.elementPointer (.local 43) (.local 42))) <|
        .bind 45 u256Ty (.memory (.load (.local 44))) <|
        .bind 46 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 1))))) <|
        .bind 47 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 46)))) <|
        .bind 48 stackPtrTy (.memory (.load (.local 8))) <|
        .bind 49 (.pointer true false u256Ty) (.memory (.elementPointer (.local 48) (.local 47))) <|
        cmpBitBlk50Code
      ) := rfl

private def cmpBitUnFn (op : Nat) (x : U256) : U256 :=
  if op = 21 then isZero x else if op = 25 then bitwiseNot x else countLeadingZeros x

private theorem stepCmpBitwise_blk50 {mark op spLen : Nat} {args : List Value}
    {env49 : MemoryAir.Env} {stG : State} {b : FrameBuffers} {x : U256}
    (hop_lt : op < 256) (hvG : stG.valid = true) (hposG : 0 < stG.nextAddress)
    (hroomG : stG.nextAddress + 112 < Memory.addressLimit)
    (hunary : op = 21 ∨ op = 25 ∨ op = 30)
    (h49_0 : env49 0 = some (u8Val op))
    (h49_5 : env49 5 = some (.pointer (.pointer false false regsPtrTy) ⟨mark, 0⟩))
    (h49_p : env49 49 = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (spLen - 1)⟩))
    (h49_45 : env49 45 = some (u256Val x)) :
    ∃ env50 st50,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, mark, args, ⟨cmpBitBlk50Code, env49, stG, [.block 12 (.scalar .unit) cmpBitAfter12]⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, mark, args, ⟨cmpBitCommitUn, env50, st50, [.block 12 (.scalar .unit) cmpBitAfter12]⟩⟩, [], .reuse⟩) ∧
      st50.valid = true ∧
      PreservesHeapBounds stG st50 ∧
      (∀ id < stG.nextId, st50.heap.lookup id = stG.heap.lookup id) ∧
      env50 5 = some (.pointer (.pointer false false regsPtrTy) ⟨mark, 0⟩) ∧
      env50 49 = some (.pointer (.pointer true false u256Ty) ⟨b.stackAddr.allocation, 32 * (spLen - 1)⟩) ∧
      env50 50 = some (u256Val (cmpBitUnFn op x)) := by
  rcases hunary with rfl | rfl | rfl
  · -- ISZERO (21)
    let e1 := env49.set 17520 (.scalar (.bool true))
    by_cases hx0 : x = 0
    · let e2 := e1.set 53 (.scalar (.bool true))
      let e3 := e2.set 52 (u256Val 1)
      refine ⟨e3.set 50 (u256Val 1), stG, ?_, hvG, preservesHeapBounds_refl stG, fun _ _ => rfl,
        by simp [e3, e2, e1, env_set_ne, h49_5], by simp [e3, e2, e1, env_set_ne, h49_p],
        by simpa [cmpBitUnFn, ethlib_isZero_eq, hx0] using env_set_self e3 50 (u256Val 1)⟩
      dsimp only [cmpBitBlk50Code, cmpBitAfter30, cmpBitUnBody, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitUn]
      apply mc_block; apply mc_inRanges_take hop_lt h49_0; apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by
          have h : e1 45 = some (u256Val 0) := by rw [← hx0]; simp [e1, env_set_ne, h49_45]
          simpa [u256Val] using h)) (u256_scalar_valid 0))
        (scalar_ref_const_eval (u256_scalar_valid 0)) (by decide)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self e1 53 _) (bool_val_valid true))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 1)) (u256_val_hasType 1)
      apply mc_jump_hit (ref_local_eval (env_set_self e2 52 _) (u256_val_valid 1)) (u256_val_hasType 1)
      exact Steps.refl _
    · have hx_nz : x.toNat ≠ 0 := fun h => hx0 (BitVec.eq_of_toNat_eq h)
      let e2 := e1.set 53 (.scalar (.bool false))
      let e3 := e2.set 52 (u256Val 0)
      refine ⟨e3.set 50 (u256Val 0), stG, ?_, hvG, preservesHeapBounds_refl stG, fun _ _ => rfl,
        by simp [e3, e2, e1, env_set_ne, h49_5], by simp [e3, e2, e1, env_set_ne, h49_p],
        by have hfn : cmpBitUnFn 21 x = 0 := by show isZero x = 0; rw [ethlib_isZero_eq]; exact ite_eq_right hx0
           rw [hfn]; exact env_set_self e3 50 (u256Val 0)⟩
      dsimp only [cmpBitBlk50Code, cmpBitAfter30, cmpBitUnBody, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitUn]
      apply mc_block; apply mc_inRanges_take hop_lt h49_0; apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h49_45])) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by exact_mod_cast hx_nz))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self e1 53 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 0)) (u256_val_hasType 0)
      apply mc_jump_hit (ref_local_eval (env_set_self e2 52 _) (u256_val_valid 0)) (u256_val_hasType 0)
      exact Steps.refl _
  · -- NOT (25)
    let e1 := env49.set 17520 (.scalar (.bool false))
    let e2 := e1.set 17521 (.scalar (.bool true))
    let res := x ^^^ BitVec.allOnes 256
    let e3 := e2.set 61 (u256Val res)
    refine ⟨e3.set 50 (u256Val res), stG, ?_, hvG, preservesHeapBounds_refl stG, fun _ _ => rfl,
      by simp [e3, e2, e1, env_set_ne, h49_5], by simp [e3, e2, e1, env_set_ne, h49_p],
      by have hfn : cmpBitUnFn 25 x = res := by show bitwiseNot x = res; exact ethlib_bitwiseNot_eq x
         rw [hfn]; exact env_set_self e3 50 (u256Val res)⟩
    dsimp only [cmpBitBlk50Code, cmpBitAfter30, cmpBitUnBody, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitUn]
    apply mc_block
    apply mc_inRanges_skip hop_lt (by decide) h49_0
    apply mc_inRanges_take hop_lt (by simp [env_set_ne, h49_0])
    apply mc_bind (by
      rw [show (115792089237316195423570985008687907853269984665640564039457584007913129639935 : Int) =
        ((BitVec.allOnes 256).toNat : Int) from by decide]
      exact prim_u256_xor_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env_set_ne, h49_45])) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid (BitVec.allOnes 256)))) (u256_val_hasType res)
    apply mc_jump_hit (ref_local_eval (env_set_self e2 61 _) (u256_val_valid res)) (u256_val_hasType res)
    exact Steps.refl _
  · -- CLZ (30)
    obtain ⟨stC, hclz, hvC, _, _, hpbC, hluC⟩ := call_opClz stG x hvG hposG hroomG
    let e1 := env49.set 17520 (.scalar (.bool false))
    let e2 := e1.set 17521 (.scalar (.bool false))
    let res := countLeadingZeros x
    let e3 := e2.set 64 (u256Val res)
    refine ⟨e3.set 50 (u256Val res), stC, ?_, hvC, hpbC, hluC,
      by simp [e3, e2, e1, env_set_ne, h49_5], by simp [e3, e2, e1, env_set_ne, h49_p],
      by simpa [cmpBitUnFn, res] using env_set_self e3 50 (u256Val res)⟩
    dsimp only [cmpBitBlk50Code, cmpBitAfter30, cmpBitUnBody, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitUn]
    apply mc_block
    apply mc_inRanges_skip hop_lt (by decide) h49_0
    apply mc_inRanges_skip hop_lt (by decide) (by simp [env_set_ne, h49_0])
    apply mc_call (cargs := [u256Val x])
      (by
        have hx' : (e1.set 17521 (.scalar (.bool false))) 45 = some (u256Val x) := by simp [e1, env_set_ne, h49_45]
        dsimp only [e1] at hx'
        simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure, ref_local_eval hx' (u256_val_valid x)])
      hclz (u256_val_hasType res)
    apply mc_jump_hit (ref_local_eval (env_set_self e2 64 _) (u256_val_valid res)) (u256_val_hasType res)
    exact Steps.refl _

private def cmpBitCommitBin : Code :=
  .bind 193 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) <|
  .bind 194 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 193)))) <|
  .bind 195 stackPtrTy (.memory (.load (.local 8))) <|
  .bind 196 (.pointer true false u256Ty) (.memory (.elementPointer (.local 195) (.local 194))) <|
  .bind 197 (.scalar .unit) (.memory (.store (.local 196) (.local 98))) <|
  .bind 198 regsPtrTy (.memory (.load (.local 5))) <|
  .bind 199 (.pointer true false u64Ty) (.memory (.elementPointer (.local 198) (.constant (.scalar (.int false 64 1))))) <|
  .bind 200 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 1))))) <|
  .bind 201 (.scalar .unit) (.memory (.store (.local 199) (.local 200))) <|
  .bind 202 regsPtrTy (.memory (.load (.local 5))) <|
  .bind 203 (.pointer true false u64Ty) (.memory (.elementPointer (.local 202) (.constant (.scalar (.int false 64 0))))) <|
  .bind 204 u64Ty (.memory (.load (.local 203))) <|
  .bind 205 u64Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 204) (.constant (.int false 64 1))))) <|
  .bind 206 (.scalar .unit) (.memory (.store (.local 203) (.local 205))) <|
  .ret (.constant (.scalar (.int false 8 0)))

private def cmpBitBlk98Code : Code :=
  match cmpBitAfter12 with
  | .block 76 _ _ (.block 82 _ _ (.bind 88 _ _ (.bind 89 _ _ (.bind 90 _ _ (.bind 91 _ _ (.bind 92 _ _
    (.bind 93 _ _ (.bind 94 _ _ (.bind 95 _ _ (.bind 96 _ _ (.bind 97 _ _ r))))))))))) => r
  | _ => cmpBitCommitBin

private theorem stepCmpBitwise_blk98_lo {mark op spLen : Nat} {args : List Value}
    {env97 : MemoryAir.Env} {stG : State} {x y : U256}
    (hop_lt : op < 256)
    (hlo : op = 16 ∨ op = 17 ∨ op = 18 ∨ op = 19 ∨ op = 20 ∨ op = 22 ∨ op = 23 ∨ op = 24)
    (h97_0 : env97 0 = some (u8Val op))
    (h97_5 : env97 5 = some (.pointer (.pointer false false regsPtrTy) ⟨mark, 0⟩))
    (h97_8 : env97 8 = some (.pointer (.pointer false false stackPtrTy) ⟨mark + 1, 0⟩))
    (h97_11 : env97 11 = some (u64Val spLen))
    (h97_92 : env97 92 = some (u256Val x))
    (h97_97 : env97 97 = some (u256Val y)) :
    ∃ env98,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, mark, args, ⟨cmpBitBlk98Code, env97, stG, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, mark, args, ⟨cmpBitCommitBin, env98, stG, []⟩⟩, [], .reuse⟩) ∧
      env98 5 = some (.pointer (.pointer false false regsPtrTy) ⟨mark, 0⟩) ∧
      env98 8 = some (.pointer (.pointer false false stackPtrTy) ⟨mark + 1, 0⟩) ∧
      env98 11 = some (u64Val spLen) ∧
      env98 98 = some (u256Val (cmpBitBinSpec op x y)) := by
  rcases hlo with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl
  · -- LT (16)
    let e1 := env97.set 49776 (.scalar (.bool true))
    let bRes := decide (x.toNat < y.toNat)
    let wRes : U256 := if x.toNat < y.toNat then 1 else 0
    let e2 := e1.set 101 (.scalar (.bool bRes))
    let e3 := e2.set 100 (u256Val wRes)
    refine ⟨e3.set 98 (u256Val wRes), ?_,
      by simp [e3, e2, e1, env_set_ne, h97_5], by simp [e3, e2, e1, env_set_ne, h97_8], by simp [e3, e2, e1, env_set_ne, h97_11],
      by simpa [cmpBitBinSpec, ethlib_lessThan_eq, wRes] using env_set_self e3 98 (u256Val wRes)⟩
    dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
    apply mc_block; apply mc_inRanges_take hop_lt h97_0; apply mc_block
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e1, env_set_ne, h97_92])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e1, env_set_ne, h97_97])) (u256_scalar_valid y))
      (by simp only [Scalar.Comparison.eval, bRes]; by_cases h : x.toNat < y.toNat <;> simp [h])) (bool_val_hasType bRes)
    by_cases hlt : x.toNat < y.toNat
    · have hb : bRes = true := decide_eq_true hlt; have hw : wRes = 1 := ite_eq_left hlt
      dsimp only [e3, e2]; rw [hb, hw]
      apply mc_branch_true (ref_local_eval (env_set_self e1 101 _) (bool_val_valid true))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 1)) (u256_val_hasType 1)
      apply mc_jump_hit (ref_local_eval (env_set_self (e1.set 101 (.scalar (.bool true))) 100 _) (u256_val_valid 1)) (u256_val_hasType 1)
      exact Steps.refl _
    · have hb : bRes = false := decide_eq_false hlt; have hw : wRes = 0 := ite_eq_right hlt
      dsimp only [e3, e2]; rw [hb, hw]
      apply mc_branch_false (ref_local_eval (env_set_self e1 101 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 0)) (u256_val_hasType 0)
      apply mc_jump_hit (ref_local_eval (env_set_self (e1.set 101 (.scalar (.bool false))) 100 _) (u256_val_valid 0)) (u256_val_hasType 0)
      exact Steps.refl _
  · -- GT (17)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool true))
    let bRes := decide (y.toNat < x.toNat)
    let wRes : U256 := if y.toNat < x.toNat then 1 else 0
    let e3 := e2.set 109 (.scalar (.bool bRes))
    let e4 := e3.set 108 (u256Val wRes)
    refine ⟨e4.set 98 (u256Val wRes), ?_,
      by simp [e4, e3, e2, e1, env_set_ne, h97_5], by simp [e4, e3, e2, e1, env_set_ne, h97_8], by simp [e4, e3, e2, e1, env_set_ne, h97_11],
      by simpa [cmpBitBinSpec, ethlib_greaterThan_eq, wRes] using env_set_self e4 98 (u256Val wRes)⟩
    dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
    apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
    apply mc_inRanges_take hop_lt (by simp [e1, env_set_ne, h97_0]); apply mc_block
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))
      (by simp only [Scalar.Comparison.eval, bRes]; by_cases h : y.toNat < x.toNat <;> simp [h, gt_iff_lt])) (bool_val_hasType bRes)
    by_cases hgt : y.toNat < x.toNat
    · have hb : bRes = true := decide_eq_true hgt; have hw : wRes = 1 := ite_eq_left hgt
      dsimp only [e4, e3]; rw [hb, hw]
      apply mc_branch_true (ref_local_eval (env_set_self e2 109 _) (bool_val_valid true))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 1)) (u256_val_hasType 1)
      apply mc_jump_hit (ref_local_eval (env_set_self (e2.set 109 (.scalar (.bool true))) 108 _) (u256_val_valid 1)) (u256_val_hasType 1)
      exact Steps.refl _
    · have hb : bRes = false := decide_eq_false hgt; have hw : wRes = 0 := ite_eq_right hgt
      dsimp only [e4, e3]; rw [hb, hw]
      apply mc_branch_false (ref_local_eval (env_set_self e2 109 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 0)) (u256_val_hasType 0)
      apply mc_jump_hit (ref_local_eval (env_set_self (e2.set 109 (.scalar (.bool false))) 108 _) (u256_val_valid 0)) (u256_val_hasType 0)
      exact Steps.refl _
  · -- SLT (18)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool true))
    let e4 := e3.set 117 (.scalar (.int true 256 x.toSigned))
    let e5 := e4.set 118 (.scalar (.int true 256 y.toSigned))
    let bRes := decide (x.toSigned < y.toSigned)
    let wRes : U256 := if x.toSigned < y.toSigned then 1 else 0
    let e6 := e5.set 119 (.scalar (.bool bRes))
    let e7 := e6.set 116 (u256Val wRes)
    refine ⟨e7.set 98 (u256Val wRes), ?_,
      by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
      by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
      by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
      by simpa [cmpBitBinSpec, ethlib_signedLessThan_eq, wRes] using env_set_self e7 98 (u256Val wRes)⟩
    dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
    apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
    apply mc_inRanges_take hop_lt (by simp [e2, e1, env_set_ne, h97_0]); apply mc_block
    apply mc_bind (prim_bitcast_s256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))) (s256_val_hasType x)
    apply mc_bind (prim_bitcast_s256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e4, e3, e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))) (s256_val_hasType y)
    apply mc_bind (prim_cmp_s256_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e5, e4, env_set_ne, env_set_self])) (s256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self e4 118 _)) (s256_scalar_valid y))
      (by simp only [Scalar.Comparison.eval, bRes])) (bool_val_hasType bRes)
    by_cases hslt : x.toSigned < y.toSigned
    · have hb : bRes = true := decide_eq_true hslt; have hw : wRes = 1 := ite_eq_left hslt
      dsimp only [e7, e6]; rw [hb, hw]
      apply mc_branch_true (ref_local_eval (env_set_self e5 119 _) (bool_val_valid true))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 1)) (u256_val_hasType 1)
      apply mc_jump_hit (ref_local_eval (env_set_self (e5.set 119 (.scalar (.bool true))) 116 _) (u256_val_valid 1)) (u256_val_hasType 1)
      exact Steps.refl _
    · have hb : bRes = false := decide_eq_false hslt; have hw : wRes = 0 := ite_eq_right hslt
      dsimp only [e7, e6]; rw [hb, hw]
      apply mc_branch_false (ref_local_eval (env_set_self e5 119 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 0)) (u256_val_hasType 0)
      apply mc_jump_hit (ref_local_eval (env_set_self (e5.set 119 (.scalar (.bool false))) 116 _) (u256_val_valid 0)) (u256_val_hasType 0)
      exact Steps.refl _
  · -- SGT (19)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool false))
    let e4 := e3.set 49779 (.scalar (.bool true))
    let e5 := e4.set 127 (.scalar (.int true 256 x.toSigned))
    let e6 := e5.set 128 (.scalar (.int true 256 y.toSigned))
    let bRes := decide (y.toSigned < x.toSigned)
    let wRes : U256 := if y.toSigned < x.toSigned then 1 else 0
    let e7 := e6.set 129 (.scalar (.bool bRes))
    let e8 := e7.set 126 (u256Val wRes)
    refine ⟨e8.set 98 (u256Val wRes), ?_,
      by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
      by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
      by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
      by simpa [cmpBitBinSpec, ethlib_signedGreaterThan_eq, wRes] using env_set_self e8 98 (u256Val wRes)⟩
    dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
    apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_take hop_lt (by simp [e3, e2, e1, env_set_ne, h97_0]); apply mc_block
    apply mc_bind (prim_bitcast_s256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))) (s256_val_hasType x)
    apply mc_bind (prim_bitcast_s256_eval (scalar_ref_local_eval (scalarEnv_of_env (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))) (s256_val_hasType y)
    apply mc_bind (prim_cmp_s256_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e6, e5, env_set_ne, env_set_self])) (s256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self e5 128 _)) (s256_scalar_valid y))
      (by simp only [Scalar.Comparison.eval, bRes, gt_iff_lt])) (bool_val_hasType bRes)
    by_cases hsgt : y.toSigned < x.toSigned
    · have hb : bRes = true := decide_eq_true hsgt; have hw : wRes = 1 := ite_eq_left hsgt
      dsimp only [e8, e7]; rw [hb, hw]
      apply mc_branch_true (ref_local_eval (env_set_self e6 129 _) (bool_val_valid true))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 1)) (u256_val_hasType 1)
      apply mc_jump_hit (ref_local_eval (env_set_self (e6.set 129 (.scalar (.bool true))) 126 _) (u256_val_valid 1)) (u256_val_hasType 1)
      exact Steps.refl _
    · have hb : bRes = false := decide_eq_false hsgt; have hw : wRes = 0 := ite_eq_right hsgt
      dsimp only [e8, e7]; rw [hb, hw]
      apply mc_branch_false (ref_local_eval (env_set_self e6 129 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 0)) (u256_val_hasType 0)
      apply mc_jump_hit (ref_local_eval (env_set_self (e6.set 129 (.scalar (.bool false))) 126 _) (u256_val_valid 0)) (u256_val_hasType 0)
      exact Steps.refl _
  · -- EQ (20)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool false))
    let e4 := e3.set 49779 (.scalar (.bool false))
    let e5 := e4.set 49780 (.scalar (.bool true))
    let bRes := decide (x.toNat = y.toNat)
    let wRes : U256 := if x.toNat = y.toNat then 1 else 0
    let e6 := e5.set 137 (.scalar (.bool bRes))
    let e7 := e6.set 136 (u256Val wRes)
    refine ⟨e7.set 98 (u256Val wRes), ?_,
      by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
      by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
      by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
      by simpa [cmpBitBinSpec, ethlib_equal_eq, wRes] using env_set_self e7 98 (u256Val wRes)⟩
    dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
    apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_take hop_lt (by simp [e4, e3, e2, e1, env_set_ne, h97_0]); apply mc_block
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))
      (by simp only [Scalar.Comparison.eval, bRes, Int.natCast_inj])) (bool_val_hasType bRes)
    by_cases heq : x.toNat = y.toNat
    · have hb : bRes = true := decide_eq_true heq; have hw : wRes = 1 := ite_eq_left heq
      dsimp only [e7, e6]; rw [hb, hw]
      apply mc_branch_true (ref_local_eval (env_set_self e5 137 _) (bool_val_valid true))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 1)) (u256_val_hasType 1)
      apply mc_jump_hit (ref_local_eval (env_set_self (e5.set 137 (.scalar (.bool true))) 136 _) (u256_val_valid 1)) (u256_val_hasType 1)
      exact Steps.refl _
    · have hb : bRes = false := decide_eq_false heq; have hw : wRes = 0 := ite_eq_right heq
      dsimp only [e7, e6]; rw [hb, hw]
      apply mc_branch_false (ref_local_eval (env_set_self e5 137 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval (u256_val_valid 0)) (u256_val_hasType 0)
      apply mc_jump_hit (ref_local_eval (env_set_self (e5.set 137 (.scalar (.bool false))) 136 _) (u256_val_valid 0)) (u256_val_hasType 0)
      exact Steps.refl _
  · -- AND (22)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool false))
    let e4 := e3.set 49779 (.scalar (.bool false))
    let e5 := e4.set 49780 (.scalar (.bool false))
    let e6 := e5.set 49781 (.scalar (.bool true))
    let e7 := e6.set 144 (u256Val (x &&& y))
    refine ⟨e7.set 98 (u256Val (x &&& y)), ?_,
      by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
      by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
      by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
      by simpa [cmpBitBinSpec, bitwiseAnd] using env_set_self e7 98 (u256Val (x &&& y))⟩
    dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
    apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_take hop_lt (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_bind (prim_u256_and_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))) (u256_val_hasType _)
    apply mc_jump_hit (ref_local_eval (env_set_self e6 144 _) (u256_val_valid _)) (u256_val_hasType _)
    exact Steps.refl _
  · -- OR (23)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool false))
    let e4 := e3.set 49779 (.scalar (.bool false))
    let e5 := e4.set 49780 (.scalar (.bool false))
    let e6 := e5.set 49781 (.scalar (.bool false))
    let e7 := e6.set 49782 (.scalar (.bool true))
    let e8 := e7.set 148 (u256Val (x ||| y))
    refine ⟨e8.set 98 (u256Val (x ||| y)), ?_,
      by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
      by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
      by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
      by simpa [cmpBitBinSpec, bitwiseOr] using env_set_self e8 98 (u256Val (x ||| y))⟩
    dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
    apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_take hop_lt (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_bind (prim_u256_or_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))) (u256_val_hasType _)
    apply mc_jump_hit (ref_local_eval (env_set_self e7 148 _) (u256_val_valid _)) (u256_val_hasType _)
    exact Steps.refl _
  · -- XOR (24)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool false))
    let e4 := e3.set 49779 (.scalar (.bool false))
    let e5 := e4.set 49780 (.scalar (.bool false))
    let e6 := e5.set 49781 (.scalar (.bool false))
    let e7 := e6.set 49782 (.scalar (.bool false))
    let e8 := e7.set 49783 (.scalar (.bool true))
    let e9 := e8.set 152 (u256Val (x ^^^ y))
    refine ⟨e9.set 98 (u256Val (x ^^^ y)), ?_,
      by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
      by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
      by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
      by simpa [cmpBitBinSpec, bitwiseXor] using env_set_self e9 98 (u256Val (x ^^^ y))⟩
    dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
    apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_take hop_lt (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_bind (prim_u256_xor_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))) (u256_val_hasType _)
    apply mc_jump_hit (ref_local_eval (env_set_self e8 152 _) (u256_val_valid _)) (u256_val_hasType _)
    exact Steps.refl _

private theorem stepCmpBitwise_blk98_hi {mark op spLen : Nat} {args : List Value}
    {env97 : MemoryAir.Env} {stG : State} {x y : U256}
    (hop_lt : op < 256) (hvG : stG.valid = true)
    (hhi : op = 26 ∨ op = 27 ∨ op = 28 ∨ op = 29)
    (h97_0 : env97 0 = some (u8Val op))
    (h97_5 : env97 5 = some (.pointer (.pointer false false regsPtrTy) ⟨mark, 0⟩))
    (h97_8 : env97 8 = some (.pointer (.pointer false false stackPtrTy) ⟨mark + 1, 0⟩))
    (h97_11 : env97 11 = some (u64Val spLen))
    (h97_92 : env97 92 = some (u256Val x))
    (h97_97 : env97 97 = some (u256Val y)) :
    ∃ env98 st98,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, mark, args, ⟨cmpBitBlk98Code, env97, stG, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, mark, args, ⟨cmpBitCommitBin, env98, st98, []⟩⟩, [], .reuse⟩) ∧
      st98.valid = true ∧
      (∀ mark0 cursor, HeapBoundedBy stG.heap mark0 cursor → HeapBoundedBy st98.heap mark0 cursor) ∧
      (∀ id < stG.nextId, st98.heap.lookup id = stG.heap.lookup id) ∧
      env98 5 = some (.pointer (.pointer false false regsPtrTy) ⟨mark, 0⟩) ∧
      env98 8 = some (.pointer (.pointer false false stackPtrTy) ⟨mark + 1, 0⟩) ∧
      env98 11 = some (u64Val spLen) ∧
      env98 98 = some (u256Val (cmpBitBinSpec op x y)) := by
  rcases hhi with rfl | rfl | rfl | rfl
  · -- BYTE (26)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool false))
    let e4 := e3.set 49779 (.scalar (.bool false))
    let e5 := e4.set 49780 (.scalar (.bool false))
    let e6 := e5.set 49781 (.scalar (.bool false))
    let e7 := e6.set 49782 (.scalar (.bool false))
    let e8 := e7.set 49783 (.scalar (.bool false))
    let e9 := e8.set 49784 (.scalar (.bool true))
    by_cases hge : 32 ≤ x.toNat
    · let e10 := e9.set 158 (.scalar (.bool true))
      let e11 := e10.set 156 (u256Val 0)
      refine ⟨e11.set 98 (u256Val 0), stG, ?_, hvG, fun _ _ h => h, fun _ _ => rfl,
        by simp [e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
        by simp [e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
        by simp [e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
        by simpa [cmpBitBinSpec, ethlib_getByte_eq, hge] using env_set_self e11 98 (u256Val 0)⟩
      dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
      apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_take hop_lt (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_block; apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid (BitVec.ofNat 256 32)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq, u256_32_toNat]; exact_mod_cast hge)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self e9 158 _) (bool_val_valid true))
      apply mc_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
      apply mc_jump_hit (ref_local_eval (env_set_self e10 156 _) (u256_val_valid 0)) (u256_val_hasType 0)
      exact Steps.refl _
    · have hlt32 : x.toNat < 32 := by omega
      have hrem31 : 31 - x.toNat < 256 := by omega
      have hsh : (31 - x.toNat) * 8 < 256 := by omega
      let res := (y >>> ((31 - x.toNat) * 8)) &&& BitVec.ofNat 256 255
      let e10 := e9.set 158 (.scalar (.bool false))
      let e11 := e10.set 157 (.scalar .unit)
      let e12 := e11.set 162 (u8Val x.toNat)
      let e13 := e12.set 163 (u8Val (31 - x.toNat))
      let e14 := e13.set 164 (u8Val ((31 - x.toNat) * 8))
      let e15 := e14.set 165 (u256Val (y >>> ((31 - x.toNat) * 8)))
      let e16 := e15.set 166 (u256Val res)
      let e17 := e16.set 156 (u256Val res)
      refine ⟨e17.set 98 (u256Val res), stG, ?_, hvG, fun _ _ h => h, fun _ _ => rfl,
        by simp [e17, e16, e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
        by simp [e17, e16, e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
        by simp [e17, e16, e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
        by simpa [cmpBitBinSpec, ethlib_getByte_eq, hge, res] using env_set_self e17 98 (u256Val res)⟩
      dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
      apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_take hop_lt (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_block; apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid (BitVec.ofNat 256 32)))
        (by simp only [Scalar.Comparison.eval, u256_32_toNat]; exact decide_eq_false (by omega))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self e9 158 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_cast_unchecked_eval (m := 8) (x := (x.toNat : Nat))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
        (by omega) (by omega)) (u8_val_hasType (by omega))
      apply mc_bind (prim_arith_unchecked_eval (op := .sub) (w := 8) (a := (31 : Nat)) (b := (x.toNat : Nat)) (c := ((31 - x.toNat : Nat) : Int))
        (scalar_ref_const_eval (u8_scalar_valid (by decide)))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e12, u8Val, env_set_self])) (u8_scalar_valid (by omega)))
        (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hrem31)) (u8_val_hasType hrem31)
      apply mc_bind (prim_arith_unchecked_eval (op := .mul) (w := 8) (a := ((31 - x.toNat : Nat) : Int)) (b := (8 : Nat)) (c := (((31 - x.toNat) * 8 : Nat) : Int))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e13, u8Val, env_set_self])) (u8_scalar_valid hrem31))
        (scalar_ref_const_eval (u8_scalar_valid (by decide)))
        (by simp only [Scalar.Arithmetic.eval]; push_cast; rfl) (by omega) (by exact_mod_cast hsh)) (u8_val_hasType hsh)
      apply mc_bind (prim_u256_shr_eval hsh
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e14, u8Val, env_set_self])) (u8_scalar_valid hsh))) (u256_val_hasType _)
      apply mc_bind (prim_u256_and_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self e14 165 _)) (u256_scalar_valid _))
        (scalar_ref_const_eval (u256_scalar_valid (BitVec.ofNat 256 255)))) (u256_val_hasType res)
      apply mc_jump_hit (ref_local_eval (env_set_self e15 166 _) (u256_val_valid res)) (u256_val_hasType res)
      apply mc_jump_hit (ref_local_eval (env_set_self e16 156 _) (u256_val_valid res)) (u256_val_hasType res)
      exact Steps.refl _
  · -- SHL (27)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool false))
    let e4 := e3.set 49779 (.scalar (.bool false))
    let e5 := e4.set 49780 (.scalar (.bool false))
    let e6 := e5.set 49781 (.scalar (.bool false))
    let e7 := e6.set 49782 (.scalar (.bool false))
    let e8 := e7.set 49783 (.scalar (.bool false))
    let e9 := e8.set 49784 (.scalar (.bool false))
    let e10 := e9.set 49785 (.scalar (.bool true))
    by_cases hge : 256 ≤ x.toNat
    · let e11 := e10.set 172 (.scalar (.bool true))
      let e12 := e11.set 170 (u256Val 0)
      refine ⟨e12.set 98 (u256Val 0), stG, ?_, hvG, fun _ _ h => h, fun _ _ => rfl,
        by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
        by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
        by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
        by simpa [cmpBitBinSpec, ethlib_bitwiseShl_eq, hge] using env_set_self e12 98 (u256Val 0)⟩
      dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
      apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_take hop_lt (by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_block; apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid (BitVec.ofNat 256 256)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq, u256_256_toNat]; exact_mod_cast hge)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self e10 172 _) (bool_val_valid true))
      apply mc_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
      apply mc_jump_hit (ref_local_eval (env_set_self e11 170 _) (u256_val_valid 0)) (u256_val_hasType 0)
      exact Steps.refl _
    · have hlt256 : x.toNat < 256 := by omega
      let res := y <<< x.toNat
      let e11 := e10.set 172 (.scalar (.bool false))
      let e12 := e11.set 171 (.scalar .unit)
      let e13 := e12.set 176 (u8Val x.toNat)
      let e14 := e13.set 177 (u256Val res)
      let e15 := e14.set 170 (u256Val res)
      refine ⟨e15.set 98 (u256Val res), stG, ?_, hvG, fun _ _ h => h, fun _ _ => rfl,
        by simp [e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
        by simp [e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
        by simp [e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
        by simpa [cmpBitBinSpec, ethlib_bitwiseShl_eq, hge, res] using env_set_self e15 98 (u256Val res)⟩
      dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
      apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_take hop_lt (by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_block; apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid (BitVec.ofNat 256 256)))
        (by simp only [Scalar.Comparison.eval, u256_256_toNat]; exact decide_eq_false (by omega))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self e10 172 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_cast_unchecked_eval (m := 8) (x := (x.toNat : Nat))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
        (by omega) (by exact_mod_cast hlt256)) (u8_val_hasType hlt256)
      apply mc_bind (prim_u256_shl_eval hlt256
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e13, u8Val, env_set_self])) (u8_scalar_valid hlt256))) (u256_val_hasType res)
      apply mc_jump_hit (ref_local_eval (env_set_self e13 177 _) (u256_val_valid res)) (u256_val_hasType res)
      apply mc_jump_hit (ref_local_eval (env_set_self e14 170 _) (u256_val_valid res)) (u256_val_hasType res)
      exact Steps.refl _
  · -- SHR (28)
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool false))
    let e4 := e3.set 49779 (.scalar (.bool false))
    let e5 := e4.set 49780 (.scalar (.bool false))
    let e6 := e5.set 49781 (.scalar (.bool false))
    let e7 := e6.set 49782 (.scalar (.bool false))
    let e8 := e7.set 49783 (.scalar (.bool false))
    let e9 := e8.set 49784 (.scalar (.bool false))
    let e10 := e9.set 49785 (.scalar (.bool false))
    let e11 := e10.set 49786 (.scalar (.bool true))
    by_cases hge : 256 ≤ x.toNat
    · let e12 := e11.set 182 (.scalar (.bool true))
      let e13 := e12.set 180 (u256Val 0)
      refine ⟨e13.set 98 (u256Val 0), stG, ?_, hvG, fun _ _ h => h, fun _ _ => rfl,
        by simp [e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
        by simp [e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
        by simp [e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
        by simpa [cmpBitBinSpec, ethlib_bitwiseShr_eq, hge] using env_set_self e13 98 (u256Val 0)⟩
      dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
      apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_take hop_lt (by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_block; apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid (BitVec.ofNat 256 256)))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq, u256_256_toNat]; exact_mod_cast hge)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self e11 182 _) (bool_val_valid true))
      apply mc_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
      apply mc_jump_hit (ref_local_eval (env_set_self e12 180 _) (u256_val_valid 0)) (u256_val_hasType 0)
      exact Steps.refl _
    · have hlt256 : x.toNat < 256 := by omega
      let res := y >>> x.toNat
      let e12 := e11.set 182 (.scalar (.bool false))
      let e13 := e12.set 181 (.scalar .unit)
      let e14 := e13.set 186 (u8Val x.toNat)
      let e15 := e14.set 187 (u256Val res)
      let e16 := e15.set 180 (u256Val res)
      refine ⟨e16.set 98 (u256Val res), stG, ?_, hvG, fun _ _ h => h, fun _ _ => rfl,
        by simp [e16, e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
        by simp [e16, e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
        by simp [e16, e15, e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
        by simpa [cmpBitBinSpec, ethlib_bitwiseShr_eq, hge, res] using env_set_self e16 98 (u256Val res)⟩
      dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
      apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_skip hop_lt (by decide) (by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_inRanges_take hop_lt (by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
      apply mc_block; apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid (BitVec.ofNat 256 256)))
        (by simp only [Scalar.Comparison.eval, u256_256_toNat]; exact decide_eq_false (by omega))) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self e11 182 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_cast_unchecked_eval (m := 8) (x := (x.toNat : Nat))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92])) (u256_scalar_valid x))
        (by omega) (by exact_mod_cast hlt256)) (u8_val_hasType hlt256)
      apply mc_bind (prim_u256_shr_eval hlt256
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e14, e13, e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_97])) (u256_scalar_valid y))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e14, u8Val, env_set_self])) (u8_scalar_valid hlt256))) (u256_val_hasType res)
      apply mc_jump_hit (ref_local_eval (env_set_self e14 187 _) (u256_val_valid res)) (u256_val_hasType res)
      apply mc_jump_hit (ref_local_eval (env_set_self e15 180 _) (u256_val_valid res)) (u256_val_hasType res)
      exact Steps.refl _
  · -- SAR (29)
    let stGc := Memory.cleanupReusing stG.nextId stG
    let e1 := env97.set 49776 (.scalar (.bool false))
    let e2 := e1.set 49777 (.scalar (.bool false))
    let e3 := e2.set 49778 (.scalar (.bool false))
    let e4 := e3.set 49779 (.scalar (.bool false))
    let e5 := e4.set 49780 (.scalar (.bool false))
    let e6 := e5.set 49781 (.scalar (.bool false))
    let e7 := e6.set 49782 (.scalar (.bool false))
    let e8 := e7.set 49783 (.scalar (.bool false))
    let e9 := e8.set 49784 (.scalar (.bool false))
    let e10 := e9.set 49785 (.scalar (.bool false))
    let e11 := e10.set 49786 (.scalar (.bool false))
    let res := bitwiseSar x y
    let e12 := e11.set 190 (u256Val res)
    refine ⟨e12.set 98 (u256Val res), stGc, ?_,
      Memory.cleanupReusing_valid stG stG.nextId hvG,
      fun _ _ h => heapBoundedBy_of_cleanupReusing h,
      fun id hid => cleanupReusing_lookup_lt stG stG.nextId id hid,
      by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_5],
      by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_8],
      by simp [e12, e11, e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_11],
      by simpa [cmpBitBinSpec, res] using env_set_self e12 98 (u256Val res)⟩
    dsimp only [cmpBitBlk98Code, cmpBitAfter12, cmpBitRestBody, Generated.fn_stepCmpBitwise, cmpBitCommitBin]
    apply mc_block; apply mc_inRanges_skip hop_lt (by decide) h97_0
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_inRanges_skip hop_lt (by decide) (by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_0])
    apply mc_call (cargs := [u256Val x, u256Val y])
      (by
        have hx' : (e10.set 49786 (.scalar (.bool false))) 92 = some (u256Val x) := by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_92]
        have hy' : (e10.set 49786 (.scalar (.bool false))) 97 = some (u256Val y) := by simp [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1, env_set_ne, h97_97]
        dsimp only [e10, e9, e8, e7, e6, e5, e4, e3, e2, e1] at hx' hy'
        simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
          ref_local_eval hx' (u256_val_valid x), ref_local_eval hy' (u256_val_valid y)])
      (call_opSar stG x y hvG).1 (u256_val_hasType res)
    apply mc_jump_hit (ref_local_eval (env_set_self e11 190 _) (u256_val_valid res)) (u256_val_hasType res)
    exact Steps.refl _

private theorem stepCmpBitwise_to_un {mark op spLen : Nat} {args : List Value}
    {env11 : MemoryAir.Env} {stP : State} {b : FrameBuffers}
    (hop_lt : op < 256) (hunary : op = 21 ∨ op = 25 ∨ op = 30)
    (he0 : env11 0 = some (u8Val op))
    (he1 : env11 1 = some (.pointer regsPtrTy b.regsAddr))
    (he5 : env11 5 = some (.pointer (.pointer false false regsPtrTy) ⟨mark, 0⟩))
    (he8 : env11 8 = some (.pointer (.pointer false false stackPtrTy) ⟨mark + 1, 0⟩))
    (he11 : env11 11 = some (u64Val spLen)) :
    ∃ envU,
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, mark, args, ⟨cmpBitRestBody, env11, stP, []⟩⟩, [], .reuse⟩)
        (.suspended ⟨⟨u8Ty, mark, args, ⟨cmpBitUnBody, envU, stP, [.block 12 (.scalar .unit) cmpBitAfter12]⟩⟩, [], .reuse⟩) ∧
      envU 0 = some (u8Val op) ∧ envU 1 = some (.pointer regsPtrTy b.regsAddr) ∧
      envU 5 = some (.pointer (.pointer false false regsPtrTy) ⟨mark, 0⟩) ∧
      envU 8 = some (.pointer (.pointer false false stackPtrTy) ⟨mark + 1, 0⟩) ∧
      envU 11 = some (u64Val spLen) := by
  rcases hunary with rfl | rfl | rfl
  · let e13 := env11.set 13 (.scalar (.bool true))
    let e14 := e13.set 14 (.scalar (.bool true))
    let e19 := e14.set 19 (.scalar (.bool true))
    refine ⟨e19, ?_, by simp [e19, e14, e13, env_set_ne, he0], by simp [e19, e14, e13, env_set_ne, he1],
      by simp [e19, e14, e13, env_set_ne, he5], by simp [e19, e14, e13, env_set_ne, he8], by simp [e19, e14, e13, env_set_ne, he11]⟩
    dsimp only [cmpBitRestBody, cmpBitUnBody, cmpBitAfter12, Generated.fn_stepCmpBitwise]
    apply mc_block
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
    apply mc_block
    apply mc_branch_true (ref_local_eval (env_set_self env11 13 _) (bool_val_valid true))
    apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
    apply mc_block
    apply mc_branch_true (ref_local_eval (env_set_self e13 14 _) (bool_val_valid true))
    apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self e14 19 _) (bool_val_valid true))
    exact Steps.refl _
  · let e13 := env11.set 13 (.scalar (.bool false))
    let e16 := e13.set 16 (.scalar (.bool true))
    let e14 := e16.set 14 (.scalar (.bool true))
    let e19 := e14.set 19 (.scalar (.bool true))
    refine ⟨e19, ?_, by simp [e19, e14, e16, e13, env_set_ne, he0], by simp [e19, e14, e16, e13, env_set_ne, he1],
      by simp [e19, e14, e16, e13, env_set_ne, he5], by simp [e19, e14, e16, e13, env_set_ne, he8], by simp [e19, e14, e16, e13, env_set_ne, he11]⟩
    dsimp only [cmpBitRestBody, cmpBitUnBody, cmpBitAfter12, Generated.fn_stepCmpBitwise]
    apply mc_block
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType false)
    apply mc_block
    apply mc_branch_false (ref_local_eval (env_set_self env11 13 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
    apply mc_jump_hit (ref_local_eval (env_set_self e13 16 _) (bool_val_valid true)) (bool_val_hasType true)
    apply mc_block
    apply mc_branch_true (ref_local_eval (env_set_self e16 14 _) (bool_val_valid true))
    apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self e14 19 _) (bool_val_valid true))
    exact Steps.refl _
  · let e13 := env11.set 13 (.scalar (.bool false))
    let e16 := e13.set 16 (.scalar (.bool false))
    let e14 := e16.set 14 (.scalar (.bool false))
    let e21 := e14.set 21 (.scalar (.bool true))
    let e19 := e21.set 19 (.scalar (.bool true))
    refine ⟨e19, ?_, by simp [e19, e21, e14, e16, e13, env_set_ne, he0], by simp [e19, e21, e14, e16, e13, env_set_ne, he1],
      by simp [e19, e21, e14, e16, e13, env_set_ne, he5], by simp [e19, e21, e14, e16, e13, env_set_ne, he8], by simp [e19, e21, e14, e16, e13, env_set_ne, he11]⟩
    dsimp only [cmpBitRestBody, cmpBitUnBody, cmpBitAfter12, Generated.fn_stepCmpBitwise]
    apply mc_block
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType false)
    apply mc_block
    apply mc_branch_false (ref_local_eval (env_set_self env11 13 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType false)
    apply mc_jump_hit (ref_local_eval (env_set_self e13 16 _) (bool_val_valid false)) (bool_val_hasType false)
    apply mc_block
    apply mc_branch_false (ref_local_eval (env_set_self e16 14 _) (bool_val_valid false))
    apply mc_bind (prim_cmp_u_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by dsimp only [e14, e16, e13]; simp [env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt))
      (scalar_ref_const_eval (u8_scalar_valid (by decide))) (by decide)) (bool_val_hasType true)
    apply mc_jump_hit (ref_local_eval (env_set_self e14 21 _) (bool_val_valid true)) (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self e21 19 _) (bool_val_valid true))
    exact Steps.refl _

/-! ## Main Theorem: `call_stepCmpBitwise` (id 13, `0x10..0x1e`) -/

private def cmpBitUnCost (op : Nat) : Nat :=
  if op = 30 then 5 else 3

private theorem ethlib_step_cmpBitUn {e : Evm .fusaka Nat} {op : Nat}
    (hpc : e.pc < e.code.size) (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hunary : op = 21 ∨ op = 25 ∨ op = 30) :
    EthLib.Execution.Evm.step .fusaka e = .next <$> unaryOp (cmpBitUnCost op) (cmpBitUnFn op) e := by
  have hop_lt : op < 256 := by rcases hunary with rfl | rfl | rfl <;> decide
  have hbyte : byteAt e.code e.pc = UInt8.ofNat op := by
    apply UInt8.eq_of_toBitVec_eq; apply BitVec.eq_of_toNat_eq
    rw [show (UInt8.ofNat op).toBitVec.toNat = op by simp [UInt8.ofNat, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hop_lt]]
    exact hop_eq
  rcases hunary with rfl | rfl | rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl
  · exact ethlib_step_of_stackOnly hpc (by rw [hbyte]; rfl) rfl

private theorem call_stepCmpBitwise_unary (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hunary : op = 21 ∨ op = 25 ∨ op = 30) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_stepCmpBitwise
          [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt : op < 256 := by rcases hunary with rfl | rfl | rfl <;> decide
  let args : List Value := [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr]
  have hacc : Generated.fn_stepCmpBitwise.accepts args st = true := by
    simp [Function.accepts, Generated.fn_stepCmpBitwise, args, hrel.stateValid, u8_val_hasType hop_lt]
  let restBody : Code := cmpBitRestBody
  obtain ⟨env11, stP, hprol, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS,
      he0, he1, _, he5, he8, he11⟩ :=
    mc_twoPtr_prologue_seg (prog := Generated.functions) (retTy := u8Ty) (rest := restBody) hrel hop_lt
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpresP _ hregs_lt)
  have hstackP : StackRegion stP b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpresP _ hstack_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (hpresP _ hregs_lt)]
    simpa [regPtr, regGas, hoff, u64Val] using hrel.gasEq
  -- Branch 1: Unary (`ISZERO = 21`, `NOT = 25`, `CLZ = 30`)
  ·
    let unCost : Nat := cmpBitUnCost op
    have hunCost_lt : unCost < 2 ^ 64 := by dsimp only [unCost, cmpBitUnCost]; split <;> omega
    have hstep_eth : EthLib.Execution.Evm.step .fusaka e = .next <$> unaryOp unCost (cmpBitUnFn op) e :=
      ethlib_step_cmpBitUn hpc hop_eq hunary
    let unBody : Code := cmpBitUnBody
    let after12 : Code := cmpBitAfter12
    let fr12 : List (Control.Machine.Frame Ty Prim MemoryAir.Ref) := [.block 12 (.scalar .unit) after12]
    obtain ⟨envU, hsegU, hU0, hU1, hU5, hU8, hU11⟩ :=
      stepCmpBitwise_to_un hop_lt hunary he0 he1 he5 he8 he11
    by_cases hsp1 : e.stack.val.length < 1
    · -- Stack underflow (`sp < 1`)
      have hcmp25 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 1)))).eval args envU stP =
          (.ok (.scalar (.bool true)), stP) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using hU11)) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by decide)))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
      obtain ⟨stH, hhalt, _, _, _, _, hgas0H, _, _⟩ :=
        call_haltError stP b.regsAddr statusStackUnderflow hvP hposP (by have := hrel.addrHeadroom; omega) hregsP (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
          (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
        rw [hstep_eth, ethlib_unaryOp_lt1 _ _ _ hsp1]; rfl
      refine ⟨statusStackUnderflow, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) hstep_err (by decide) hgas0_after⟩
      apply mc_start (fn := Generated.fn_stepCmpBitwise) rfl hacc
      refine mc_trans hprol (mc_trans hsegU ?_)
      rw [cmpBitUnBody_eq]
      apply mc_block
      apply mc_bind hcmp25 (bool_val_hasType true)
      have h1_25 : (envU.set 25 (.scalar (.bool true))) 1 = some (.pointer regsPtrTy b.regsAddr) := by
        rw [env_set_ne _ _ _ _ (by decide)]; exact hU1
      apply mc_branch_true (ref_local_eval (env_set_self envU 25 _) (bool_val_valid true))
      apply mc_call (cargs := [.pointer regsPtrTy b.regsAddr, u8Val statusStackUnderflow])
        (by simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
          ref_local_eval h1_25 (ptr_val_valid _ _ _ _)]; rfl)
        hhalt (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self (envU.set 25 (.scalar (.bool true))) 26 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · -- `sp ≥ 1`: compute gas cost (block 30), chargeGas (block 35), read x, ptr, compute ISZERO/NOT/CLZ, commit
      have hsp_ge1 : 1 ≤ e.stack.val.length := by omega
      have hcmp25 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 1)))).eval args envU stP =
          (.ok (.scalar (.bool false)), stP) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using hU11)) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by decide)))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env24 := (envU.set 25 (.scalar (.bool false))).set 24 (.scalar .unit)
      have h24_0 : env24 0 = some (u8Val op) := by simp [env24, env_set_ne, hU0]
      let isClz := decide (op = 30)
      have hcmp31 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 0) (.constant (.int false 8 30)))).eval args env24 stP =
          (.ok (.scalar (.bool isClz)), stP) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using h24_0)) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide)))
          (by simp only [Scalar.Comparison.eval, isClz]; exact decide_eq_decide.mpr (by omega))
      let env30 := (env24.set 31 (.scalar (.bool isClz))).set 30 (u64Val unCost)
      have h30_1 : env30 1 = some (.pointer regsPtrTy b.regsAddr) := by simp [env30, env24, env_set_ne, hU1]
      have h30_cost : env30 30 = some (u64Val unCost) := env_set_self _ 30 _
      let after30 : Code := cmpBitAfter30
      have hseg30 : Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨unBody, envU, stP, fr12⟩⟩, [], .reuse⟩)
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨after30, env30, stP, fr12⟩⟩, [], .reuse⟩) := by
        dsimp only [unBody, after30]; rw [cmpBitUnBody_eq]
        apply mc_block
        apply mc_bind hcmp25 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self envU 25 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_bind hcmp31 (bool_val_hasType isClz)
        by_cases h30 : op = 30
        · have hc : isClz = true := decide_eq_true h30
          have hu : unCost = 5 := by simp [unCost, cmpBitUnCost, h30]
          dsimp only [env30]; rw [hc, hu]
          apply mc_branch_true (ref_local_eval (env_set_self env24 31 _) (bool_val_valid true))
          apply mc_jump_hit (ref_const_eval (u64_val_valid (by decide : 5 < 2 ^ 64))) (u64_val_hasType (by decide : 5 < 2 ^ 64))
          exact Steps.refl _
        · have hc : isClz = false := decide_eq_false h30
          have hu : unCost = 3 := by simp [unCost, cmpBitUnCost, h30]
          dsimp only [env30]; rw [hc, hu]
          apply mc_branch_false (ref_local_eval (env_set_self env24 31 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval (u64_val_valid (by decide : 3 < 2 ^ 64))) (u64_val_hasType (by decide : 3 < 2 ^ 64))
          exact Steps.refl _
      obtain ⟨stG, hcg, hvG, hposG, hnaG, hpbG, hregsG, hgasG, hothRegG, hothAllocG⟩ :=
        call_chargeGas stP b.regsAddr e.gas unCost hvP hposP (by have := hrel.addrHeadroom; omega)
          hregsP hrel.gasBound hunCost_lt hgasP
      have hcg_args : [MemoryAir.Ref.local 1, MemoryAir.Ref.local 30].mapM (fun ref => ref.eval env30) =
          .ok [.pointer regsPtrTy b.regsAddr, u64Val unCost] := by
        rw [List.mapM_cons, List.mapM_cons, List.mapM_nil]
        rw [ref_local_eval h30_1 (ptr_val_valid _ _ _ _)]
        rw [ref_local_eval h30_cost (u64_val_valid hunCost_lt)]
        rfl
      by_cases hle : unCost ≤ e.gas
      · have hok_t : decide (unCost ≤ e.gas) = true := decide_eq_true hle
        have hng : (if unCost ≤ e.gas then e.gas - unCost else 0) = e.gas - unCost := ite_eq_left hle
        rw [hok_t] at hcg; rw [hng] at hgasG
        have hpres_stG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id := fun id hid hne => by
          rw [hothAllocG id (by omega) hne, hpresP id hid]
        have hstackG : StackRegion stG b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpres_stG _ hstack_lt (Ne.symm hrel.regsStackDisj))
        have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
          (Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hothAllocG st.nextId (by omega) (by omega))).trans hlrR
        have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) :=
          (Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hothAllocG (st.nextId + 1) (by omega) (by omega))).trans hlrS
        have hbG : HeapBoundedBy stG.heap st.nextId st.nextAddress := hpbG.2 st.nextId (by omega) st.nextAddress hbP
        have hregOtherG : ∀ j, j ≠ regGas → Memory.load stG (regPtr b j) = Memory.load st (regPtr b j) := by
          intro j hne; have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
          rw [hothRegG j hne, Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * j⟩ (hpresP _ hregs_lt)]
        have hgasG' : Memory.load stG (regPtr b regGas) = .ok (u64Val (e.gas - unCost)) := by
          have hoff := hrel.regsReg.1; simpa [regPtr, regGas, hoff] using hgasG
        let env35 := ((env30.set 36 (.scalar (.bool true))).set 37 (.scalar (.bool false))).set 35 (.scalar .unit)
        let x : U256 := e.stack.val[0]'(by omega)
        have hx_load : Memory.load stG (stackPtr b (e.stack.val.length - 1)) = .ok (u256Val x) := by
          have h1 := Memory.load_eq_of_lookup st stG true false u256Ty
            ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * (e.stack.val.length - 1)⟩
            (hpres_stG _ hstack_lt (Ne.symm hrel.regsStackDisj))
          exact h1.trans (by simpa [stackPtr, x, u256Val] using hrel.stackEq 0 (by omega))
        let commitUn : Code := cmpBitCommitUn
        let blk50Code : Code := cmpBitBlk50Code
        let ptrAndBlk50 : Code :=
          .bind 46 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 1))))) <|
          .bind 47 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 46)))) <|
          .bind 48 stackPtrTy (.memory (.load (.local 8))) <|
          .bind 49 (.pointer true false u256Ty) (.memory (.elementPointer (.local 48) (.local 47))) <|
          blk50Code
        obtain ⟨env45, hreadX, h45_x, h45_oth⟩ :=
          mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
            (args := args) (env := env35) (st := stG) (b := b) (e := e) (frames := fr12)
            (bSub := 41) (bCast := 42) (bLoadPtr := 43) (bElp := 44) (bLoadVal := 45) (d := 1)
            (slotSId := st.nextId + 1) (next := ptrAndBlk50) hvG hstackG (by omega) (by omega) hlrS_G hx_load
            (by simp [env35, env30, env24, env_set_ne, hU11]) (by simp [env35, env30, env24, env_set_ne, hU8])
            (by decide) (by decide) (by decide)
        obtain ⟨env49, hcalcP, h49_p, h49_oth⟩ :=
          mc_calc_stack_ptr_seg (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
            (args := args) (env := env45) (st := stG) (b := b) (e := e) (frames := fr12)
            (bSub := 46) (bCast := 47) (bLoadPtr := 48) (bElp := 49) (d := 1)
            (slotSId := st.nextId + 1) (next := blk50Code) hvG hstackG (by omega) (by omega) hlrS_G
            (by rw [h45_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env35, env30, env24, env_set_ne, hU11])
            (by rw [h45_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env35, env30, env24, env_set_ne, hU8])
            (by decide) (by decide) (by decide)
        have h49_0 : env49 0 = some (u8Val op) := by
          rw [h49_oth 0 (by decide) (by decide) (by decide) (by decide),
              h45_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env35, env30, env24, env_set_ne, hU0]
        have h49_5 : env49 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by
          rw [h49_oth 5 (by decide) (by decide) (by decide) (by decide),
              h45_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env35, env30, env24, env_set_ne, hU5]
        have h49_45 : env49 45 = some (u256Val x) := by
          rw [h49_oth 45 (by decide) (by decide) (by decide) (by decide)]; exact h45_x
        have hstG_nid_ge : st.nextId + 2 ≤ stG.nextId := by have := hpbG.1; omega
        have hroomG : stG.nextAddress + 112 < Memory.addressLimit := by
          have hr := hrel.addrHeadroom; have hlim : 8 + 112 < Memory.addressLimit := by decide
          rcases Nat.le_total 8 stP.nextAddress with h | h
          · rw [Nat.max_eq_right h] at hnaG; omega
          · rw [Nat.max_eq_left h] at hnaG; omega
        obtain ⟨env50, st50, hseg50, hv50, hpb50, hlu50, h50_5, h50_p, h50_res⟩ :=
          stepCmpBitwise_blk50 (b := b) (spLen := e.stack.val.length) hop_lt hvG hposG hroomG hunary h49_0 h49_5 h49_p h49_45
        have hb50 : HeapBoundedBy st50.heap st.nextId st.nextAddress := hpb50.2 st.nextId (by omega) st.nextAddress hbG
        have hregs50 : RegsRegion st50 b.regsAddr := regsRegion_of_lookup_eq hregsG (hlu50 _ (by omega))
        have hstack50 : StackRegion st50 b.stackAddr := stackRegion_of_lookup_eq hstackG (hlu50 _ (by omega))
        have hlrR50 : Memory.load st50 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
          (Memory.load_eq_of_lookup stG st50 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu50 st.nextId (by omega))).trans hlrR_G
        have hother50 : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → st50.heap.lookup id = st.heap.lookup id :=
          fun id hid hne => by rw [hlu50 id (by omega), hpres_stG id hid hne]
        have hgas50 : Memory.load st50 (regPtr b regGas) = .ok (u64Val (e.gas - unCost)) :=
          (Memory.load_eq_of_lookup stG st50 true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ (hlu50 b.regsAddr.allocation (by omega))).trans hgasG'
        have hregOther50 : ∀ j, j ≠ regGas → Memory.load st50 (regPtr b j) = Memory.load st (regPtr b j) :=
          fun j hne => (Memory.load_eq_of_lookup stG st50 true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * j⟩ (hlu50 b.regsAddr.allocation (by omega))).trans (hregOtherG j hne)
        have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
            .ok (.next { e with
              stack := ⟨cmpBitUnFn op x :: e.stack.val.tail, by
                have hp := e.stack.property
                cases h : e.stack.val with
                | nil => simp [h] at hsp1
                | cons _ _ => simp [h] at hp ⊢; exact hp⟩,
              gas := e.gas - unCost, pc := e.pc + 1 }) := by
          rw [hstep_eth, ethlib_unaryOp_ge1 _ _ _ hsp_ge1]; simp [hle, x, Functor.map, Except.map]
        obtain ⟨after, hcommit, hout⟩ :=
          mc_commit_storePtr_unary_ret0 (frames := fr12)
            (ptrId := 49) (resId := 50) (iStoreS := 67) (iLoadR := 68) (iElpPc := 69) (iLoadPc := 70) (iAddPc := 71) (iStorePc := 72)
            hrel hpc hsp_ge1 hle hv50 hb50 hregs50 hstack50 hlrR50 hother50 hgas50 hregOther50
            h50_5 h50_p h50_res (by decide) hstep_ok
        refine ⟨statusRunning, after, by decide, ?_, hout⟩
        apply mc_start (fn := Generated.fn_stepCmpBitwise) rfl hacc
        refine mc_trans hprol (mc_trans hsegU (mc_trans hseg30 ?_))
        dsimp only [after30]; rw [cmpBitAfter30_eq]
        apply mc_block
        apply mc_call hcg_args hcg (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env30 36 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self (env30.set 36 (.scalar (.bool true))) 37 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact mc_trans hreadX (mc_trans hcalcP (mc_trans hseg50 hcommit))
      · -- Out of gas (`e.gas < unCost`)
        have hok_f : decide (unCost ≤ e.gas) = false := decide_eq_false hle
        have hng : (if unCost ≤ e.gas then e.gas - unCost else 0) = 0 := ite_eq_right hle
        rw [hok_f] at hcg; rw [hng] at hgasG
        let after := Memory.cleanupReusing st.nextId stG
        have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
          rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
            (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; exact hgasG
        have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
          rw [hstep_eth, ethlib_unaryOp_ge1 _ _ _ hsp_ge1]; simp [hle, Functor.map, Except.map]
        refine ⟨statusOutOfGas, after, by decide, ?_,
          stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) hstep_err (by decide) hgas0_after⟩
        apply mc_start (fn := Generated.fn_stepCmpBitwise) rfl hacc
        refine mc_trans hprol (mc_trans hsegU (mc_trans hseg30 ?_))
        dsimp only [after30]; rw [cmpBitAfter30_eq]
        apply mc_block
        apply mc_call hcg_args hcg (bool_val_hasType false)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env30 36 _) (bool_val_valid false))) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self (env30.set 36 (.scalar (.bool false))) 37 _) (bool_val_valid true))
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide : 4 < 256))

private theorem call_stepCmpBitwise_bin (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hbin : op = 16 ∨ op = 17 ∨ op = 18 ∨ op = 19 ∨ op = 20 ∨ op = 22 ∨ op = 23 ∨ op = 24 ∨ op = 26 ∨ op = 27 ∨ op = 28 ∨ op = 29) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_stepCmpBitwise
          [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hop_lt : op < 256 := by rcases hbin with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> decide
  let args : List Value := [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr]
  have hacc : Generated.fn_stepCmpBitwise.accepts args st = true := by
    simp [Function.accepts, Generated.fn_stepCmpBitwise, args, hrel.stateValid, u8_val_hasType hop_lt]
  let restBody : Code := cmpBitRestBody
  obtain ⟨env11, stP, hprol, hvP, hposP, hnaP, hnidP, hbP, hpresP, hlrR, hlrS,
      he0, he1, _, he5, he8, he11⟩ :=
    mc_twoPtr_prologue_seg (prog := Generated.functions) (retTy := u8Ty) (rest := restBody) hrel hop_lt
  have hsp_lt : e.stack.val.length < 2 ^ 64 := by have := e.stack.property; unfold STACK_LIMIT at this; omega
  have hregs_lt : b.regsAddr.allocation < st.nextId := regs_alloc_lt hrel.stateValid hrel.regsReg
  have hstack_lt : b.stackAddr.allocation < st.nextId := stack_alloc_lt hrel.stateValid hrel.stackReg
  have hregsP : RegsRegion stP b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg (hpresP _ hregs_lt)
  have hstackP : StackRegion stP b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpresP _ hstack_lt)
  have hgasP : Memory.load stP (.pointer (.pointer true false u64Ty) ⟨b.regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val e.gas) := by
    have hoff := hrel.regsReg.1
    rw [Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩ (hpresP _ hregs_lt)]
    simpa [regPtr, regGas, hoff, u64Val] using hrel.gasEq
  -- Branch 2: Binary (`0x10..0x14`, `0x16..0x18`, `0x1a..0x1d`)
  ·
    have hstep_eth : EthLib.Execution.Evm.step .fusaka e = .next <$> binaryOp 3 (cmpBitBinSpec op) e :=
      ethlib_step_cmpBitBin hpc hop_eq hbin
    have hne21 : op ≠ 21 := by rcases hbin with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> decide
    have hne25 : op ≠ 25 := by rcases hbin with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> decide
    have hne30 : op ≠ 30 := by rcases hbin with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> decide
    let after12 : Code :=
      match restBody with
      | .block 12 _ _ r => r
      | _ => .ret (.constant (.scalar (.int false 8 0)))
    have hskip12 : ∃ env12,
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨restBody, env11, stP, []⟩⟩, [], .reuse⟩)
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨after12, env12, stP, []⟩⟩, [], .reuse⟩) ∧
        env12 0 = some (u8Val op) ∧ env12 1 = some (.pointer regsPtrTy b.regsAddr) ∧
        env12 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
        env12 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
        env12 11 = some (u64Val e.stack.val.length) := by
      let e13 := env11.set 13 (.scalar (.bool false))
      let e16 := e13.set 16 (.scalar (.bool false))
      let e14 := e16.set 14 (.scalar (.bool false))
      let e21 := e14.set 21 (.scalar (.bool false))
      let e19 := e21.set 19 (.scalar (.bool false))
      let e12 := e19.set 12 (.scalar .unit)
      refine ⟨e12, ?_,
        by simp [e12, e19, e21, e14, e16, e13, env_set_ne, he0],
        by simp [e12, e19, e21, e14, e16, e13, env_set_ne, he1],
        by simp [e12, e19, e21, e14, e16, e13, env_set_ne, he5],
        by simp [e12, e19, e21, e14, e16, e13, env_set_ne, he8],
        by simp [e12, e19, e21, e14, e16, e13, env_set_ne, he11]⟩
      dsimp only [restBody, after12, Generated.fn_stepCmpBitwise]
      apply mc_block
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide)))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))) (bool_val_hasType false)
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self env11 13 _) (bool_val_valid false))
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simpa [u8Val] using he0)) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide)))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))) (bool_val_hasType false)
      apply mc_jump_hit (ref_local_eval (env_set_self e13 16 _) (bool_val_valid false)) (bool_val_hasType false)
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self e16 14 _) (bool_val_valid false))
      apply mc_bind (prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by dsimp only [e14, e16, e13]; simp [env_set_ne, he0, u8Val])) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide)))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))) (bool_val_hasType false)
      apply mc_jump_hit (ref_local_eval (env_set_self e14 21 _) (bool_val_valid false)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self e21 19 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      exact Steps.refl _
    obtain ⟨env12, hseg12, h12_0, h12_1, h12_5, h12_8, h12_11⟩ := hskip12
    by_cases hsp2 : e.stack.val.length < 2
    · -- Stack underflow (`sp < 2`)
      have hcmp77 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 2)))).eval args env12 stP =
          (.ok (.scalar (.bool true)), stP) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using h12_11)) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by decide)))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
      obtain ⟨stH, hhalt, _, _, _, _, hgas0H, _, _⟩ :=
        call_haltError stP b.regsAddr statusStackUnderflow hvP hposP (by have := hrel.addrHeadroom; omega) hregsP (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
        have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
        rw [Memory.load_eq_of_lookup stH after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
          (cleanupReusing_lookup_lt stH st.nextId _ hregs_lt)]; exact hgas0H
      have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .stackUnderflow := by
        rw [hstep_eth, ethlib_binaryOp_lt2 _ _ _ hsp2]; rfl
      refine ⟨statusStackUnderflow, after, by decide, ?_,
        stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) hstep_err (by decide) hgas0_after⟩
      apply mc_start (fn := Generated.fn_stepCmpBitwise) rfl hacc
      refine mc_trans hprol (mc_trans hseg12 ?_)
      dsimp only [after12, restBody, Generated.fn_stepCmpBitwise]
      apply mc_block
      apply mc_bind hcmp77 (bool_val_hasType true)
      have h1_77 : (env12.set 77 (.scalar (.bool true))) 1 = some (.pointer regsPtrTy b.regsAddr) := by
        rw [env_set_ne _ _ _ _ (by decide)]; exact h12_1
      apply mc_branch_true (ref_local_eval (env_set_self env12 77 _) (bool_val_valid true))
      apply mc_call (cargs := [.pointer regsPtrTy b.regsAddr, u8Val statusStackUnderflow])
        (by simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
          ref_local_eval h1_77 (ptr_val_valid _ _ _ _)]; rfl)
        hhalt (u8_val_hasType (by decide))
      exact mc_ret_top (ref_local_eval (env_set_self (env12.set 77 (.scalar (.bool true))) 78 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
    · -- `sp ≥ 2`: chargeGas(3), read x, y, 12-way switch (block 98), commit
      have hsp_ge2 : 2 ≤ e.stack.val.length := by omega
      have hcmp77 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 11) (.constant (.int false 64 2)))).eval args env12 stP =
          (.ok (.scalar (.bool false)), stP) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using h12_11)) (u64_scalar_valid hsp_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by decide)))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env76 := (env12.set 77 (.scalar (.bool false))).set 76 (.scalar .unit)
      have h76_1 : env76 1 = some (.pointer regsPtrTy b.regsAddr) := by simp [env76, env_set_ne, h12_1]
      obtain ⟨stG, hcg, hvG, hposG, hnaG, hpbG, hregsG, hgasG, hothRegG, hothAllocG⟩ :=
        call_chargeGas stP b.regsAddr e.gas 3 hvP hposP (by have := hrel.addrHeadroom; omega)
          hregsP hrel.gasBound (by decide) hgasP
      have hcg_args : [MemoryAir.Ref.local 1, MemoryAir.Ref.constant (u64Val 3)].mapM (fun ref => ref.eval env76) =
          .ok [.pointer regsPtrTy b.regsAddr, u64Val 3] := by
        simp only [List.mapM_cons, List.mapM_nil, bind, Except.bind, pure, Except.pure,
          ref_local_eval h76_1 (ptr_val_valid _ _ _ _), ref_const_eval (u64_val_valid (by decide : 3 < 2 ^ 64))]
      by_cases hle : 3 ≤ e.gas
      · have hok_t : decide (3 ≤ e.gas) = true := decide_eq_true hle
        have hng : (if 3 ≤ e.gas then e.gas - 3 else 0) = e.gas - 3 := ite_eq_left hle
        rw [hok_t] at hcg; rw [hng] at hgasG
        have hpres_stG : ∀ id < st.nextId, id ≠ b.regsAddr.allocation → stG.heap.lookup id = st.heap.lookup id := fun id hid hne => by
          rw [hothAllocG id (by omega) hne, hpresP id hid]
        have hstackG : StackRegion stG b.stackAddr := stackRegion_of_lookup_eq hrel.stackReg (hpres_stG _ hstack_lt (Ne.symm hrel.regsStackDisj))
        have hlrR_G : Memory.load stG (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) :=
          (Memory.load_eq_of_lookup stP stG false false regsPtrTy ⟨st.nextId, 0⟩ (hothAllocG st.nextId (by omega) (by omega))).trans hlrR
        have hlrS_G : Memory.load stG (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) :=
          (Memory.load_eq_of_lookup stP stG false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hothAllocG (st.nextId + 1) (by omega) (by omega))).trans hlrS
        have hbG : HeapBoundedBy stG.heap st.nextId st.nextAddress := hpbG.2 st.nextId (by omega) st.nextAddress hbP
        have hregOtherG : ∀ j, j ≠ regGas → Memory.load stG (regPtr b j) = Memory.load st (regPtr b j) := by
          intro j hne; have hoff := hrel.regsReg.1; simp only [regPtr, hoff, Nat.zero_add]
          rw [hothRegG j hne, Memory.load_eq_of_lookup st stP true false u64Ty ⟨b.regsAddr.allocation, 8 * j⟩ (hpresP _ hregs_lt)]
        have hgasG' : Memory.load stG (regPtr b regGas) = .ok (u64Val (e.gas - 3)) := by
          have hoff := hrel.regsReg.1; simpa [regPtr, regGas, hoff] using hgasG
        let env82 := ((env76.set 83 (.scalar (.bool true))).set 84 (.scalar (.bool false))).set 82 (.scalar .unit)
        let x : U256 := e.stack.val[0]'(by omega)
        let y : U256 := e.stack.val[1]'(by omega)
        have hx_load : Memory.load stG (stackPtr b (e.stack.val.length - 1)) = .ok (u256Val x) := by
          have h1 := Memory.load_eq_of_lookup st stG true false u256Ty
            ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * (e.stack.val.length - 1)⟩
            (hpres_stG _ hstack_lt (Ne.symm hrel.regsStackDisj))
          exact h1.trans (by simpa [stackPtr, x, u256Val] using hrel.stackEq 0 (by omega))
        have hy_load : Memory.load stG (stackPtr b (e.stack.val.length - 2)) = .ok (u256Val y) := by
          have h1 := Memory.load_eq_of_lookup st stG true false u256Ty
            ⟨b.stackAddr.allocation, b.stackAddr.offset + 32 * (e.stack.val.length - 2)⟩
            (hpres_stG _ hstack_lt (Ne.symm hrel.regsStackDisj))
          have hidx : e.stack.val.length - 2 = e.stack.val.length - 1 - 1 := by omega
          exact h1.trans (by rw [hidx]; simpa [stackPtr, y, u256Val] using hrel.stackEq 1 (by omega))
        let commitBin : Code := cmpBitCommitBin
        let blk98Code : Code := cmpBitBlk98Code
        let readY93 : Code :=
          .bind 93 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 11) (.constant (.int false 64 2))))) <|
          .bind 94 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 93)))) <|
          .bind 95 stackPtrTy (.memory (.load (.local 8))) <|
          .bind 96 (.pointer true false u256Ty) (.memory (.elementPointer (.local 95) (.local 94))) <|
          .bind 97 u256Ty (.memory (.load (.local 96))) <|
          blk98Code
        obtain ⟨env92, hreadX, h92_x, h92_oth⟩ :=
          mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
            (args := args) (env := env82) (st := stG) (b := b) (e := e) (frames := [])
            (bSub := 88) (bCast := 89) (bLoadPtr := 90) (bElp := 91) (bLoadVal := 92) (d := 1)
            (slotSId := st.nextId + 1) (next := readY93) hvG hstackG (by omega) (by omega) hlrS_G hx_load
            (by simp [env82, env76, env_set_ne, h12_11]) (by simp [env82, env76, env_set_ne, h12_8])
            (by decide) (by decide) (by decide)
        obtain ⟨env97, hreadY, h97_y, h97_oth⟩ :=
          mc_read_stack_top_seg' (prog := Generated.functions) (retTy := u8Ty) (mark := st.nextId)
            (args := args) (env := env92) (st := stG) (b := b) (e := e) (frames := [])
            (bSub := 93) (bCast := 94) (bLoadPtr := 95) (bElp := 96) (bLoadVal := 97) (d := 2)
            (slotSId := st.nextId + 1) (next := blk98Code) hvG hstackG (by omega) (by omega) hlrS_G hy_load
            (by rw [h92_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env82, env76, env_set_ne, h12_11])
            (by rw [h92_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env82, env76, env_set_ne, h12_8])
            (by decide) (by decide) (by decide)
        have h97_0 : env97 0 = some (u8Val op) := by
          rw [h97_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide),
              h92_oth 0 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env82, env76, env_set_ne, h12_0]
        have h97_5 : env97 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) := by
          rw [h97_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide),
              h92_oth 5 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env82, env76, env_set_ne, h12_5]
        have h97_8 : env97 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) := by
          rw [h97_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide),
              h92_oth 8 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env82, env76, env_set_ne, h12_8]
        have h97_11 : env97 11 = some (u64Val e.stack.val.length) := by
          rw [h97_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide),
              h92_oth 11 (by decide) (by decide) (by decide) (by decide) (by decide)]; simp [env82, env76, env_set_ne, h12_11]
        have h97_92 : env97 92 = some (u256Val x) := by
          rw [h97_oth 92 (by decide) (by decide) (by decide) (by decide) (by decide)]; exact h92_x
        have h97_97 : env97 97 = some (u256Val y) := h97_y
        have hstG_nid_ge : st.nextId + 2 ≤ stG.nextId := by have := hpbG.1; omega
        have hblk98 : ∃ env98 st98,
            Steps Generated.functions
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨blk98Code, env97, stG, []⟩⟩, [], .reuse⟩)
              (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨commitBin, env98, st98, []⟩⟩, [], .reuse⟩) ∧
            st98.valid = true ∧ HeapBoundedBy st98.heap st.nextId st.nextAddress ∧
            RegsRegion st98 b.regsAddr ∧ StackRegion st98 b.stackAddr ∧
            Memory.load st98 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) = .ok (.pointer regsPtrTy b.regsAddr) ∧
            Memory.load st98 (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) = .ok (.pointer stackPtrTy b.stackAddr) ∧
            (∀ id < st.nextId, id ≠ b.regsAddr.allocation → st98.heap.lookup id = st.heap.lookup id) ∧
            Memory.load st98 (regPtr b regGas) = .ok (u64Val (e.gas - 3)) ∧
            (∀ j, j ≠ regGas → Memory.load st98 (regPtr b j) = Memory.load st (regPtr b j)) ∧
            env98 5 = some (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) ∧
            env98 8 = some (.pointer (.pointer false false stackPtrTy) ⟨st.nextId + 1, 0⟩) ∧
            env98 11 = some (u64Val e.stack.val.length) ∧
            env98 98 = some (u256Val (cmpBitBinSpec op x y)) := by
          have hbinSplit : (op = 16 ∨ op = 17 ∨ op = 18 ∨ op = 19 ∨ op = 20 ∨ op = 22 ∨ op = 23 ∨ op = 24) ∨
              (op = 26 ∨ op = 27 ∨ op = 28 ∨ op = 29) := by
            rcases hbin with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;> simp
          rcases hbinSplit with hlo | hhi
          · obtain ⟨env98, hseg98, h5, h8, h11, hres⟩ :=
              stepCmpBitwise_blk98_lo hop_lt hlo h97_0 h97_5 h97_8 h97_11 h97_92 h97_97
            exact ⟨env98, stG, hseg98, hvG, hbG, hregsG, hstackG, hlrR_G, hlrS_G, hpres_stG, hgasG', hregOtherG, h5, h8, h11, hres⟩
          · obtain ⟨env98, st98, hseg98, hv98, hhb98, hlu98, h5, h8, h11, hres⟩ :=
              stepCmpBitwise_blk98_hi hop_lt hvG hhi h97_0 h97_5 h97_8 h97_11 h97_92 h97_97
            exact ⟨env98, st98, hseg98, hv98, hhb98 _ _ hbG,
              regsRegion_of_lookup_eq hregsG (hlu98 _ (by omega)),
              stackRegion_of_lookup_eq hstackG (hlu98 _ (by omega)),
              (Memory.load_eq_of_lookup stG st98 false false regsPtrTy ⟨st.nextId, 0⟩ (hlu98 st.nextId (by omega))).trans hlrR_G,
              (Memory.load_eq_of_lookup stG st98 false false stackPtrTy ⟨st.nextId + 1, 0⟩ (hlu98 (st.nextId + 1) (by omega))).trans hlrS_G,
              fun id hid hne => by rw [hlu98 id (by omega), hpres_stG id hid hne],
              (Memory.load_eq_of_lookup stG st98 true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ (hlu98 b.regsAddr.allocation (by omega))).trans hgasG',
              fun j hne => (Memory.load_eq_of_lookup stG st98 true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * j⟩ (hlu98 b.regsAddr.allocation (by omega))).trans (hregOtherG j hne),
              h5, h8, h11, hres⟩
        obtain ⟨env98, st98, hseg98, hv98, hb98, hregs98, hstack98, hlrR98, hlrS98,
            hother98, hgas98, hregOther98, h98_5, h98_8, h98_11, h98_res⟩ := hblk98
        have hstep_ok : EthLib.Execution.Evm.step .fusaka e =
            .ok (.next { e with
              stack := ⟨cmpBitBinSpec op x y :: e.stack.val.drop 2,
                by have := e.stack.property; simp only [List.length_cons, List.length_drop]; omega⟩,
              gas := e.gas - 3, pc := e.pc + 1 }) := by
          rw [hstep_eth, ethlib_binaryOp_ge2 _ _ _ hsp_ge2]; simp [hle, x, y, Functor.map, Except.map]
        obtain ⟨after, hcommit, hout⟩ :=
          mc_commit_bin_ret0 (iSub1 := 193) (iCast := 194) (iLoadS := 195) (iElpS := 196) (iStoreS := 197)
            (iLoadR1 := 198) (iElpSp := 199) (iSubSp := 200) (iStoreSp := 201) (iLoadR2 := 202)
            (iElpPc := 203) (iLoadPc := 204) (iAddPc := 205) (iStorePc := 206) (resId := 98)
            hrel hpc hsp_ge2 hle hv98 hb98 hregs98 hstack98 hlrR98 hlrS98 hother98 hgas98 hregOther98
            h98_5 h98_8 h98_11 h98_res (by decide) hstep_ok
        refine ⟨statusRunning, after, by decide, ?_, hout⟩
        apply mc_start (fn := Generated.fn_stepCmpBitwise) rfl hacc
        refine mc_trans hprol (mc_trans hseg12 ?_)
        dsimp only [after12, restBody, Generated.fn_stepCmpBitwise]
        apply mc_block
        apply mc_bind hcmp77 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self env12 77 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_call hcg_args hcg (bool_val_hasType true)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env76 83 _) (bool_val_valid true))) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self (env76.set 83 (.scalar (.bool true))) 84 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact mc_trans hreadX (mc_trans hreadY (mc_trans hseg98 hcommit))
      · -- Out of gas (`e.gas < 3`)
        have hok_f : decide (3 ≤ e.gas) = false := decide_eq_false hle
        have hng : (if 3 ≤ e.gas then e.gas - 3 else 0) = 0 := ite_eq_right hle
        rw [hok_f] at hcg; rw [hng] at hgasG
        let after := Memory.cleanupReusing st.nextId stG
        have hgas0_after : Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) := by
          have hoff := hrel.regsReg.1; simp only [regPtr, regGas, hoff, Nat.zero_add]
          rw [Memory.load_eq_of_lookup stG after true false u64Ty ⟨b.regsAddr.allocation, 8 * regGas⟩
            (cleanupReusing_lookup_lt stG st.nextId _ hregs_lt)]; exact hgasG
        have hstep_err : EthLib.Execution.Evm.step .fusaka e = .error .outOfGas := by
          rw [hstep_eth, ethlib_binaryOp_ge2 _ _ _ hsp_ge2]; simp [hle, Functor.map, Except.map]
        refine ⟨statusOutOfGas, after, by decide, ?_,
          stepOutcomeRel_error (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) hstep_err (by decide) hgas0_after⟩
        apply mc_start (fn := Generated.fn_stepCmpBitwise) rfl hacc
        refine mc_trans hprol (mc_trans hseg12 ?_)
        dsimp only [after12, restBody, Generated.fn_stepCmpBitwise]
        apply mc_block
        apply mc_bind hcmp77 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self env12 77 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_block
        apply mc_call hcg_args hcg (bool_val_hasType false)
        apply mc_bind (prim_booleanNot_eval (ref_local_eval (env_set_self env76 83 _) (bool_val_valid false))) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self (env76.set 83 (.scalar (.bool false))) 84 _) (bool_val_valid true))
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 4 < 256))) (u8_val_hasType (by decide : 4 < 256))

theorem call_stepCmpBitwise (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat) (op : Nat)
    (hrel : FrameRel st b e 3072) (hpc : e.pc < e.code.size)
    (hop_eq : (byteAt e.code e.pc).toNat = op)
    (hrange : 0x10 ≤ op ∧ op ≤ 0x1e) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_stepCmpBitwise
          [u8Val op, .pointer regsPtrTy b.regsAddr, .pointer stackPtrTy b.stackAddr] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 3072 := by
  have hsplit : (op = 21 ∨ op = 25 ∨ op = 30) ∨
      (op = 16 ∨ op = 17 ∨ op = 18 ∨ op = 19 ∨ op = 20 ∨ op = 22 ∨ op = 23 ∨ op = 24 ∨ op = 26 ∨ op = 27 ∨ op = 28 ∨ op = 29) := by
    omega
  rcases hsplit with hunary | hbin
  · exact call_stepCmpBitwise_unary st b e op hrel hpc hop_eq hunary
  · exact call_stepCmpBitwise_bin st b e op hrel hpc hop_eq hbin

end GuillotineEthLib.StepCmpBitwise
