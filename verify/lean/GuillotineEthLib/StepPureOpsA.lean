/-
  GuillotineEthLib.StepPureOpsA

  Verified `MemoryCallMachine.Steps` contracts (under `ResourcePolicy.reuse`)
  for the 5 allocation-free pure 256-bit helper functions in
  `GuillotineZean.EvmStep.Generated.functions`:
    - `FunctionId.fn_opSdiv`       (id 2)  <-> `EthLib.Execution.Evm.sdiv`
    - `FunctionId.fn_opSmod`       (id 3)  <-> `EthLib.Execution.Evm.smod`
    - `FunctionId.fn_opAddmod`     (id 5)  <-> `EthLib.Execution.Evm.addmod`
    - `FunctionId.fn_opSignextend` (id 9)  <-> `EthLib.Execution.Evm.signextend`
    - `FunctionId.fn_opSar`        (id 12) <-> `EthLib.Execution.Evm.bitwiseSar`

  Every function makes zero allocations and zero writes, so caller heaps are
  identically preserved (`cleanupReusing st.nextId st` retains every cell `< st.nextId`).
-/
import GuillotineEthLib.StepBase
import GuillotineEthLib.WordOpsExt

namespace GuillotineEthLib.StepPureOpsA

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.EvmStep
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.StepBase
open GuillotineEthLib.WordOpsExt
open EthLib.Base (U256)

/-! ## Compact pure-256-bit `MemoryAir.Prim.eval` helpers -/

theorem prim_u256_shr_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {w : U256} {k : Nat} (hk : k < 256)
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 w.toNat))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 8 k)) :
    (MemoryAir.Prim.scalar (.shiftRight l r)).eval args env st = (.ok (u256Val (w >>> k)), st) := by
  apply prim_scalar_eval
  have hsw : Scalar.shiftCountWidth 256 = 8 := by decide
  have hlt : w.toNat / 2 ^ k < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) w.isLt
  have hnorm : Scalar.normalize false 256 ((w.toNat : Int) >>> k) = ((w >>> k).toNat : Int) := by
    have hshr : (w.toNat : Int) >>> k = ((w.toNat / 2 ^ k : Nat) : Int) := by
      rw [Int.shiftRight_eq_div_pow, ← Int.natCast_ediv]
    rw [hshr, BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
    unfold Scalar.normalize
    have hpow256 : ((2 ^ 256 : Nat) : Int) = (2 : Int) ^ 256 := by simp
    simp only [Bool.false_eq_true, ↓reduceIte]
    exact Int.emod_eq_of_lt (Int.natCast_nonneg _) (by rw [← hpow256]; exact_mod_cast hlt)
  simp [Scalar.Prim.eval, hl, hr, hsw, hk, bind, Except.bind, Int.toNat_natCast,
    Scalar.integer, hnorm]

theorem prim_u256_shl_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {w : U256} {k : Nat} (hk : k < 256)
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 w.toNat))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 8 k)) :
    (MemoryAir.Prim.scalar (.shiftLeft l r)).eval args env st = (.ok (u256Val (w <<< k)), st) :=
  prim_scalar_eval (GuillotineEthLib.WordOps.scalar_shl256_eval hk hl hr)

theorem prim_u256_sub_wrap_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {a b : U256}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 a.toNat))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 b.toNat)) :
    (MemoryAir.Prim.scalar (.arithmetic .sub .wrapping l r)).eval args env st = (.ok (u256Val (a - b)), st) :=
  prim_scalar_eval (scalar_arith_eval (op := .sub) (mode := .wrapping) hl hr
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod]))

theorem prim_u256_mul_wrap_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {a b : U256}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 a.toNat))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 b.toNat)) :
    (MemoryAir.Prim.scalar (.arithmetic .mul .wrapping l r)).eval args env st = (.ok (u256Val (a * b)), st) :=
  prim_scalar_eval (scalar_arith_eval (op := .mul) (mode := .wrapping) hl hr
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_mul_int_mod]))

theorem prim_u256_udiv_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {a b : U256} (hb : b.toNat ≠ 0)
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 a.toNat))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 b.toNat)) :
    (MemoryAir.Prim.scalar (.divideUnsigned l r)).eval args env st =
      (.ok (u256Val (BitVec.ofNat 256 (a.toNat / b.toNat))), st) :=
  prim_scalar_eval (GuillotineEthLib.WordOps.scalar_divU256_eval hb hl hr)

theorem prim_u256_xor_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {a b : U256}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 a.toNat))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 b.toNat)) :
    (MemoryAir.Prim.scalar (.bitXor l r)).eval args env st = (.ok (u256Val (a ^^^ b)), st) := by
  apply prim_scalar_eval
  simp [Scalar.Prim.eval, hl, hr, u256Val, BitVec.toNat_xor, bind, Except.bind]

theorem prim_u256_or_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {a b : U256}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 a.toNat))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 b.toNat)) :
    (MemoryAir.Prim.scalar (.bitOr l r)).eval args env st = (.ok (u256Val (a ||| b)), st) := by
  apply prim_scalar_eval
  simp [Scalar.Prim.eval, hl, hr, u256Val, BitVec.toNat_or, bind, Except.bind]

theorem prim_u256_and_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {a b : U256}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 a.toNat))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 256 b.toNat)) :
    (MemoryAir.Prim.scalar (.bitAnd l r)).eval args env st = (.ok (u256Val (a &&& b)), st) := by
  apply prim_scalar_eval
  simp [Scalar.Prim.eval, hl, hr, u256Val, BitVec.toNat_and, bind, Except.bind]

private theorem sdiv_formula_eq (x y : U256) :
    let ax := (x ^^^ ((0 : U256) - (x >>> 255))) - ((0 : U256) - (x >>> 255))
    let ay := (y ^^^ ((0 : U256) - (y >>> 255))) - ((0 : U256) - (y >>> 255))
    let q : U256 := if ay = 0 then 0 else BitVec.ofNat 256 (ax.toNat / ay.toNat)
    let negMask := (0 : U256) - ((x >>> 255) ^^^ (y >>> 255))
    (q ^^^ negMask) - negMask = EthLib.Execution.Evm.sdiv x y :=
  GuillotineEthLib.CoreOps.sdivFromUnsignedQuotient_eq_ethlib_sdiv x y

private theorem smod_formula_eq (x y : U256) :
    let ax := (x ^^^ ((0 : U256) - (x >>> 255))) - ((0 : U256) - (x >>> 255))
    let ay := (y ^^^ ((0 : U256) - (y >>> 255))) - ((0 : U256) - (y >>> 255))
    let r : U256 := if ay = 0 then 0 else ax - BitVec.ofNat 256 (ax.toNat / ay.toNat) * ay
    let negMask := (0 : U256) - (x >>> 255)
    (r ^^^ negMask) - negMask = EthLib.Execution.Evm.smod x y := by
  intro ax ay r negMask
  have hr : r = EthLib.Execution.Evm.mod ax ay := by
    unfold EthLib.Execution.Evm.mod
    by_cases hay0 : ay = 0
    · simp [r, hay0]
    · simp only [r, hay0, ↓reduceIte]
      apply BitVec.eq_of_toNat_eq
      have hdiv_le : ax.toNat / ay.toNat * ay.toNat ≤ ax.toNat := Nat.div_mul_le_self _ _
      have hq_lt : ax.toNat / ay.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) ax.isLt
      have hprod_lt : ax.toNat / ay.toNat * ay.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt hdiv_le ax.isLt
      have hrem_eq : ax.toNat - ax.toNat / ay.toNat * ay.toNat = ax.toNat % ay.toNat := by
        have := Nat.div_add_mod ax.toNat ay.toNat; rw [Nat.mul_comm] at this; omega
      have hrem_lt : ax.toNat % ay.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.mod_le _ _) ax.isLt
      rw [BitVec.toNat_sub, BitVec.toNat_mul, BitVec.toNat_ofNat, BitVec.toNat_ofNat,
        Nat.mod_eq_of_lt hq_lt, Nat.mod_eq_of_lt hprod_lt,
        show 2 ^ 256 - ax.toNat / ay.toNat * ay.toNat + ax.toNat =
          (ax.toNat - ax.toNat / ay.toNat * ay.toNat) + 2 ^ 256 by omega,
        Nat.add_mod_right, hrem_eq, Nat.mod_eq_of_lt hrem_lt]
  rw [hr]
  exact GuillotineEthLib.CoreOps.smodFromUnsignedRem_eq_ethlib_smod x y

/-! ## 1. `fn_opSdiv` (id 2) <-> `EthLib.Execution.Evm.sdiv` -/

theorem call_opSdiv (st : State) (x y : U256)
    (hvalid : st.valid = true) :
    let after := Memory.cleanupReusing st.nextId st
    Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opSdiv [u256Val x, u256Val y] st .reuse)
      (.finished (.ok (u256Val (EthLib.Execution.Evm.sdiv x y))) after) ∧
    after.valid = true ∧
    0 < after.nextAddress ∧
    after.nextAddress ≤ max 8 st.nextAddress ∧
    (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  intro after
  let args : List Value := [u256Val x, u256Val y]
  have hacc : Generated.fn_opSdiv.accepts args st = true := by
    simp [Function.accepts, Generated.fn_opSdiv, args, hvalid, u256_val_hasType]
  let sx := x >>> 255
  let mx := (0 : U256) - sx
  let xx := x ^^^ mx
  let ax := xx - mx
  let sy := y >>> 255
  let my := (0 : U256) - sy
  let yy := y ^^^ my
  let ay := yy - my
  let q : U256 := if ay = 0 then 0 else BitVec.ofNat 256 (ax.toNat / ay.toNat)
  let ns := sx ^^^ sy
  let nm := (0 : U256) - ns
  let res := (q ^^^ nm) - nm
  have hres_eq : res = EthLib.Execution.Evm.sdiv x y := sdiv_formula_eq x y
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (u256Val x)
  let env1 := env0.set 1 (u256Val y)
  let env4 := env1.set 4 (u256Val sx)
  let env5 := env4.set 5 (u256Val mx)
  let env6 := env5.set 6 (u256Val xx)
  let env7 := env6.set 7 (u256Val ax)
  let env10 := env7.set 10 (u256Val sy)
  let env11 := env10.set 11 (u256Val my)
  let env12 := env11.set 12 (u256Val yy)
  let env13 := env12.set 13 (u256Val ay)
  have htail_after15 : ∀ env15,
      env15 0 = some (u256Val x) → env15 1 = some (u256Val y) → env15 15 = some (u256Val q) →
      Steps Generated.functions
        (.suspended ⟨⟨u256Ty, st.nextId, args, ⟨
          .bind 24 u256Ty (.memory (.scalar (.shiftRight (.local 0) (.constant (.int false 8 255))))) <|
          .bind 25 u256Ty (.memory (.scalar (.shiftRight (.local 1) (.constant (.int false 8 255))))) <|
          .bind 26 u256Ty (.memory (.scalar (.bitXor (.local 24) (.local 25)))) <|
          .bind 27 u256Ty (.memory (.scalar (.arithmetic .sub .wrapping (.constant (.int false 256 0)) (.local 26)))) <|
          .bind 28 u256Ty (.memory (.scalar (.bitXor (.local 15) (.local 27)))) <|
          .bind 29 u256Ty (.memory (.scalar (.arithmetic .sub .wrapping (.local 28) (.local 27)))) <|
          .ret (.local 29), env15, st, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u256Val res)) after) := by
    intro env15 he0 he1 he15
    let env24 := env15.set 24 (u256Val sx)
    let env25 := env24.set 25 (u256Val sy)
    let env26 := env25.set 26 (u256Val ns)
    let env27 := env26.set 27 (u256Val nm)
    let env28 := env27.set 28 (u256Val (q ^^^ nm))
    let env29 := env28.set 29 (u256Val res)
    apply mc_bind (prim_u256_shr_eval (by omega)
      (scalar_ref_local_eval (scalarEnv_of_env he0) (u256_scalar_valid x))
      (scalar_ref_const_eval (u8_scalar_valid (by omega)))) (u256_val_hasType sx)
    apply mc_bind (prim_u256_shr_eval (by omega)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env24, env_set_ne, he1])) (u256_scalar_valid y))
      (scalar_ref_const_eval (u8_scalar_valid (by omega)))) (u256_val_hasType sy)
    apply mc_bind (prim_u256_xor_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env25, env24, env_set_ne, env_set_self])) (u256_scalar_valid sx))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env24 25 _)) (u256_scalar_valid sy))) (u256_val_hasType ns)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_const_eval (u256_scalar_valid 0))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env25 26 _)) (u256_scalar_valid ns))) (u256_val_hasType nm)
    apply mc_bind (prim_u256_xor_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env27, env26, env25, env24, env_set_ne, he15])) (u256_scalar_valid q))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env26 27 _)) (u256_scalar_valid nm))) (u256_val_hasType _)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env27 28 _)) (u256_scalar_valid _))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env28, env27, env_set_ne, env_set_self])) (u256_scalar_valid nm))) (u256_val_hasType res)
    exact mc_ret_top (ref_local_eval (env_set_self env28 29 _) (u256_val_valid res)) (u256_val_hasType res)
  have hsteps : Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opSdiv args st .reuse)
      (.finished (.ok (u256Val res)) after) := by
    apply mc_start (fn := Generated.fn_opSdiv) rfl hacc
    dsimp only [Generated.fn_opSdiv]
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType x)
    apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u256_val_hasType y)
    apply mc_bind (prim_u256_shr_eval (by omega)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid x))
      (scalar_ref_const_eval (u8_scalar_valid (by omega)))) (u256_val_hasType sx)
    apply mc_bind (prim_u256_sub_wrap_eval (scalar_ref_const_eval (u256_scalar_valid 0))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 4 _)) (u256_scalar_valid sx))) (u256_val_hasType mx)
    apply mc_bind (prim_u256_xor_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env5, env4, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env4 5 _)) (u256_scalar_valid mx))) (u256_val_hasType xx)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env5 6 _)) (u256_scalar_valid xx))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env6, env5, env_set_ne, env_set_self])) (u256_scalar_valid mx))) (u256_val_hasType ax)
    apply mc_bind (prim_u256_shr_eval (by omega)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env7, env6, env5, env4, env1, env_set_ne, env_set_self])) (u256_scalar_valid y))
      (scalar_ref_const_eval (u8_scalar_valid (by omega)))) (u256_val_hasType sy)
    apply mc_bind (prim_u256_sub_wrap_eval (scalar_ref_const_eval (u256_scalar_valid 0))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env7 10 _)) (u256_scalar_valid sy))) (u256_val_hasType my)
    apply mc_bind (prim_u256_xor_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env11, env10, env7, env6, env5, env4, env1, env_set_ne, env_set_self])) (u256_scalar_valid y))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env10 11 _)) (u256_scalar_valid my))) (u256_val_hasType yy)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env11 12 _)) (u256_scalar_valid yy))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env12, env11, env_set_ne, env_set_self])) (u256_scalar_valid my))) (u256_val_hasType ay)
    apply mc_block
    apply mc_block
    by_cases hay0 : ay = 0
    · have hq0 : q = 0 := by simp [q, hay0]
      have hcmp17 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 13) (.constant (.int false 256 0)))).eval args env13 st =
          (.ok (.scalar (.bool true)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env12 13 _)) (u256_scalar_valid ay))
          (scalar_ref_const_eval (u256_scalar_valid 0))
          (by simp only [Scalar.Comparison.eval, hay0]; decide)
      let env17 := env13.set 17 (.scalar (.bool true))
      apply mc_bind hcmp17 (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self env13 17 _) (bool_val_valid true))
      apply mc_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
      exact htail_after15 _
        (by simp [env17, env13, env12, env11, env10, env7, env6, env5, env4, env1, env0, env_set_ne, env_set_self])
        (by simp [env17, env13, env12, env11, env10, env7, env6, env5, env4, env1, env_set_ne, env_set_self])
        (by rw [hq0]; exact env_set_self env17 15 _)
    · have hay_nz : ay.toNat ≠ 0 := fun h => hay0 (BitVec.eq_of_toNat_eq h)
      have hq_nz : q = BitVec.ofNat 256 (ax.toNat / ay.toNat) := by simp only [q, hay0, ↓reduceIte]
      have hcmp17 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 13) (.constant (.int false 256 0)))).eval args env13 st =
          (.ok (.scalar (.bool false)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env12 13 _)) (u256_scalar_valid ay))
          (scalar_ref_const_eval (u256_scalar_valid 0))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env17 := env13.set 17 (.scalar (.bool false))
      let env16 := env17.set 16 (.scalar .unit)
      apply mc_bind hcmp17 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env13 17 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_u256_udiv_eval hay_nz
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env16, env17, env13, env12, env11, env10, env7, env_set_ne, env_set_self])) (u256_scalar_valid ax))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env16, env17, env13, env_set_ne, env_set_self])) (u256_scalar_valid ay))) (u256_val_hasType _)
      let env21 := env16.set 21 (u256Val (BitVec.ofNat 256 (ax.toNat / ay.toNat)))
      apply mc_jump_hit (ref_local_eval (env_set_self env16 21 _) (u256_val_valid _)) (u256_val_hasType _)
      exact htail_after15 _
        (by simp [env21, env16, env17, env13, env12, env11, env10, env7, env6, env5, env4, env1, env0, env_set_ne, env_set_self])
        (by simp [env21, env16, env17, env13, env12, env11, env10, env7, env6, env5, env4, env1, env_set_ne, env_set_self])
        (by rw [hq_nz]; exact env_set_self env21 15 _)
  exact ⟨by rw [← hres_eq]; exact hsteps,
    Memory.cleanupReusing_valid st st.nextId hvalid,
    cleanupReusing_nextAddress_pos st.nextId st,
    cleanupReusing_nextAddress_le (heapBoundedBy_of_valid st hvalid),
    fun id hid => cleanupReusing_lookup_lt st st.nextId id hid⟩

/-! ## 2. `fn_opSmod` (id 3) <-> `EthLib.Execution.Evm.smod` -/

theorem call_opSmod (st : State) (x y : U256)
    (hvalid : st.valid = true) :
    let after := Memory.cleanupReusing st.nextId st
    Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opSmod [u256Val x, u256Val y] st .reuse)
      (.finished (.ok (u256Val (EthLib.Execution.Evm.smod x y))) after) ∧
    after.valid = true ∧
    0 < after.nextAddress ∧
    after.nextAddress ≤ max 8 st.nextAddress ∧
    (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  intro after
  let args : List Value := [u256Val x, u256Val y]
  have hacc : Generated.fn_opSmod.accepts args st = true := by
    simp [Function.accepts, Generated.fn_opSmod, args, hvalid, u256_val_hasType]
  let sx := x >>> 255
  let mx := (0 : U256) - sx
  let xx := x ^^^ mx
  let ax := xx - mx
  let sy := y >>> 255
  let my := (0 : U256) - sy
  let yy := y ^^^ my
  let ay := yy - my
  let r : U256 := if ay = 0 then 0 else ax - BitVec.ofNat 256 (ax.toNat / ay.toNat) * ay
  let res := (r ^^^ mx) - mx
  have hres_eq : res = EthLib.Execution.Evm.smod x y := smod_formula_eq x y
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (u256Val x)
  let env1 := env0.set 1 (u256Val y)
  let env4 := env1.set 4 (u256Val sx)
  let env5 := env4.set 5 (u256Val mx)
  let env6 := env5.set 6 (u256Val xx)
  let env7 := env6.set 7 (u256Val ax)
  let env10 := env7.set 10 (u256Val sy)
  let env11 := env10.set 11 (u256Val my)
  let env12 := env11.set 12 (u256Val yy)
  let env13 := env12.set 13 (u256Val ay)
  have htail_after15 : ∀ env15,
      env15 0 = some (u256Val x) → env15 15 = some (u256Val r) →
      Steps Generated.functions
        (.suspended ⟨⟨u256Ty, st.nextId, args, ⟨
          .bind 26 u256Ty (.memory (.scalar (.shiftRight (.local 0) (.constant (.int false 8 255))))) <|
          .bind 27 u256Ty (.memory (.scalar (.arithmetic .sub .wrapping (.constant (.int false 256 0)) (.local 26)))) <|
          .bind 28 u256Ty (.memory (.scalar (.bitXor (.local 15) (.local 27)))) <|
          .bind 29 u256Ty (.memory (.scalar (.arithmetic .sub .wrapping (.local 28) (.local 27)))) <|
          .ret (.local 29), env15, st, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u256Val res)) after) := by
    intro env15 he0 he15
    let env26 := env15.set 26 (u256Val sx)
    let env27 := env26.set 27 (u256Val mx)
    let env28 := env27.set 28 (u256Val (r ^^^ mx))
    let env29 := env28.set 29 (u256Val res)
    apply mc_bind (prim_u256_shr_eval (by omega)
      (scalar_ref_local_eval (scalarEnv_of_env he0) (u256_scalar_valid x))
      (scalar_ref_const_eval (u8_scalar_valid (by omega)))) (u256_val_hasType sx)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_const_eval (u256_scalar_valid 0))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env15 26 _)) (u256_scalar_valid sx))) (u256_val_hasType mx)
    apply mc_bind (prim_u256_xor_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env27, env26, env_set_ne, he15])) (u256_scalar_valid r))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env26 27 _)) (u256_scalar_valid mx))) (u256_val_hasType _)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env27 28 _)) (u256_scalar_valid _))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env28, env27, env_set_ne, env_set_self])) (u256_scalar_valid mx))) (u256_val_hasType res)
    exact mc_ret_top (ref_local_eval (env_set_self env28 29 _) (u256_val_valid res)) (u256_val_hasType res)
  have hsteps : Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opSmod args st .reuse)
      (.finished (.ok (u256Val res)) after) := by
    apply mc_start (fn := Generated.fn_opSmod) rfl hacc
    dsimp only [Generated.fn_opSmod]
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType x)
    apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u256_val_hasType y)
    apply mc_bind (prim_u256_shr_eval (by omega)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid x))
      (scalar_ref_const_eval (u8_scalar_valid (by omega)))) (u256_val_hasType sx)
    apply mc_bind (prim_u256_sub_wrap_eval (scalar_ref_const_eval (u256_scalar_valid 0))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 4 _)) (u256_scalar_valid sx))) (u256_val_hasType mx)
    apply mc_bind (prim_u256_xor_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env5, env4, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env4 5 _)) (u256_scalar_valid mx))) (u256_val_hasType xx)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env5 6 _)) (u256_scalar_valid xx))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env6, env5, env_set_ne, env_set_self])) (u256_scalar_valid mx))) (u256_val_hasType ax)
    apply mc_bind (prim_u256_shr_eval (by omega)
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env7, env6, env5, env4, env1, env_set_ne, env_set_self])) (u256_scalar_valid y))
      (scalar_ref_const_eval (u8_scalar_valid (by omega)))) (u256_val_hasType sy)
    apply mc_bind (prim_u256_sub_wrap_eval (scalar_ref_const_eval (u256_scalar_valid 0))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env7 10 _)) (u256_scalar_valid sy))) (u256_val_hasType my)
    apply mc_bind (prim_u256_xor_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env11, env10, env7, env6, env5, env4, env1, env_set_ne, env_set_self])) (u256_scalar_valid y))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env10 11 _)) (u256_scalar_valid my))) (u256_val_hasType yy)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env11 12 _)) (u256_scalar_valid yy))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env12, env11, env_set_ne, env_set_self])) (u256_scalar_valid my))) (u256_val_hasType ay)
    apply mc_block
    apply mc_block
    by_cases hay0 : ay = 0
    · have hr0 : r = 0 := by simp [r, hay0]
      have hcmp17 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 13) (.constant (.int false 256 0)))).eval args env13 st =
          (.ok (.scalar (.bool true)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env12 13 _)) (u256_scalar_valid ay))
          (scalar_ref_const_eval (u256_scalar_valid 0))
          (by simp only [Scalar.Comparison.eval, hay0]; decide)
      let env17 := env13.set 17 (.scalar (.bool true))
      apply mc_bind hcmp17 (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self env13 17 _) (bool_val_valid true))
      apply mc_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
      exact htail_after15 _
        (by simp [env17, env13, env12, env11, env10, env7, env6, env5, env4, env1, env0, env_set_ne, env_set_self])
        (by rw [hr0]; exact env_set_self env17 15 _)
    · have hay_nz : ay.toNat ≠ 0 := fun h => hay0 (BitVec.eq_of_toNat_eq h)
      have hr_nz : r = ax - BitVec.ofNat 256 (ax.toNat / ay.toNat) * ay := by simp only [r, hay0, ↓reduceIte]
      have hcmp17 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 13) (.constant (.int false 256 0)))).eval args env13 st =
          (.ok (.scalar (.bool false)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env12 13 _)) (u256_scalar_valid ay))
          (scalar_ref_const_eval (u256_scalar_valid 0))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env17 := env13.set 17 (.scalar (.bool false))
      let env16 := env17.set 16 (.scalar .unit)
      let qv := BitVec.ofNat 256 (ax.toNat / ay.toNat)
      let env21 := env16.set 21 (u256Val qv)
      let env22 := env21.set 22 (u256Val (qv * ay))
      let env23 := env22.set 23 (u256Val (ax - qv * ay))
      apply mc_bind hcmp17 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env13 17 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_u256_udiv_eval hay_nz
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env16, env17, env13, env12, env11, env10, env7, env_set_ne, env_set_self])) (u256_scalar_valid ax))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env16, env17, env13, env_set_ne, env_set_self])) (u256_scalar_valid ay))) (u256_val_hasType qv)
      apply mc_bind (prim_u256_mul_wrap_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env16 21 _)) (u256_scalar_valid qv))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env21, env16, env17, env13, env_set_ne, env_set_self])) (u256_scalar_valid ay))) (u256_val_hasType _)
      apply mc_bind (prim_u256_sub_wrap_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env22, env21, env16, env17, env13, env12, env11, env10, env7, env_set_ne, env_set_self])) (u256_scalar_valid ax))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env21 22 _)) (u256_scalar_valid _))) (u256_val_hasType _)
      apply mc_jump_hit (ref_local_eval (env_set_self env22 23 _) (u256_val_valid _)) (u256_val_hasType _)
      exact htail_after15 _
        (by simp [env23, env22, env21, env16, env17, env13, env12, env11, env10, env7, env6, env5, env4, env1, env0, env_set_ne, env_set_self])
        (by rw [hr_nz]; exact env_set_self env23 15 _)
  exact ⟨by rw [← hres_eq]; exact hsteps,
    Memory.cleanupReusing_valid st st.nextId hvalid,
    cleanupReusing_nextAddress_pos st.nextId st,
    cleanupReusing_nextAddress_le (heapBoundedBy_of_valid st hvalid),
    fun id hid => cleanupReusing_lookup_lt st st.nextId id hid⟩

/-! ## 3. `fn_opAddmod` (id 5) <-> `EthLib.Execution.Evm.addmod` -/

theorem call_opAddmod (st : State) (x y m : U256)
    (hvalid : st.valid = true) :
    let after := Memory.cleanupReusing st.nextId st
    Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opAddmod [u256Val x, u256Val y, u256Val m] st .reuse)
      (.finished (.ok (u256Val (EthLib.Execution.Evm.addmod x y m))) after) ∧
    after.valid = true ∧
    0 < after.nextAddress ∧
    after.nextAddress ≤ max 8 st.nextAddress ∧
    (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  intro after
  let args : List Value := [u256Val x, u256Val y, u256Val m]
  have hacc : Generated.fn_opAddmod.accepts args st = true := by
    simp [Function.accepts, Generated.fn_opAddmod, args, hvalid, u256_val_hasType]
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (u256Val x)
  let env1 := env0.set 1 (u256Val y)
  let env2 := env1.set 2 (u256Val m)
  have hsteps : Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opAddmod args st .reuse)
      (.finished (.ok (u256Val (EthLib.Execution.Evm.addmod x y m))) after) := by
    apply mc_start (fn := Generated.fn_opAddmod) rfl hacc
    dsimp only [Generated.fn_opAddmod]
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType x)
    apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u256_val_hasType y)
    apply mc_bind (prim_arg_eval (i := 2) (args := args) rfl) (u256_val_hasType m)
    apply mc_block
    apply mc_block
    by_cases hm0 : m = 0
    · have hres0 : EthLib.Execution.Evm.addmod x y m = 0 := by simp [EthLib.Execution.Evm.addmod, hm0]
      have hcmp5 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 2) (.constant (.int false 256 0)))).eval args env2 st =
          (.ok (.scalar (.bool true)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 2 _)) (u256_scalar_valid m))
          (scalar_ref_const_eval (u256_scalar_valid 0))
          (by simp only [Scalar.Comparison.eval, hm0]; decide)
      let env5 := env2.set 5 (.scalar (.bool true))
      apply mc_bind hcmp5 (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self env2 5 _) (bool_val_valid true))
      apply mc_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
      rw [hres0]
      exact mc_ret_top (ref_local_eval (env_set_self env5 3 _) (u256_val_valid 0)) (u256_val_hasType 0)
    · have hm_nz : m.toNat ≠ 0 := fun h => hm0 (BitVec.eq_of_toNat_eq h)
      have hcmp_f : ∀ e : MemoryAir.Env, e 2 = some (u256Val m) →
          (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 2) (.constant (.int false 256 0)))).eval args e st =
            (.ok (.scalar (.bool false)), st) := by
        intro e he2
        exact prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env he2) (u256_scalar_valid m))
          (scalar_ref_const_eval (u256_scalar_valid 0))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env5 := env2.set 5 (.scalar (.bool false))
      let env4 := env5.set 4 (.scalar .unit)
      let env11 := env4.set 11 (.scalar (.bool false))
      let env10 := env11.set 10 (.scalar .unit)
      let qx := BitVec.ofNat 256 (x.toNat / m.toNat)
      let ax := x - qx * m
      have hax_nat : ax.toNat = x.toNat % m.toNat := by
        have h1 : x.toNat / m.toNat * m.toNat ≤ x.toNat := Nat.div_mul_le_self _ _
        have h2 : x.toNat / m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) x.isLt
        have h3 : x.toNat / m.toNat * m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt h1 x.isLt
        have h4 : x.toNat - x.toNat / m.toNat * m.toNat = x.toNat % m.toNat := by
          have := Nat.div_add_mod x.toNat m.toNat; rw [Nat.mul_comm] at this; omega
        simp only [ax, qx, BitVec.toNat_sub, BitVec.toNat_mul, BitVec.toNat_ofNat,
          Nat.mod_eq_of_lt h2, Nat.mod_eq_of_lt h3]
        rw [show 2 ^ 256 - x.toNat / m.toNat * m.toNat + x.toNat = (x.toNat - x.toNat / m.toNat * m.toNat) + 2 ^ 256 by omega,
          Nat.add_mod_right, h4, Nat.mod_eq_of_lt (Nat.lt_of_le_of_lt (Nat.mod_le _ _) x.isLt)]
      let env15 := env10.set 15 (u256Val qx)
      let env16 := env15.set 16 (u256Val (qx * m))
      let env17 := env16.set 17 (u256Val ax)
      let env9 := env17.set 9 (u256Val ax)
      let env21 := env9.set 21 (.scalar (.bool false))
      let env20 := env21.set 20 (.scalar .unit)
      let qy := BitVec.ofNat 256 (y.toNat / m.toNat)
      let ay := y - qy * m
      have hay_nat : ay.toNat = y.toNat % m.toNat := by
        have h1 : y.toNat / m.toNat * m.toNat ≤ y.toNat := Nat.div_mul_le_self _ _
        have h2 : y.toNat / m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) y.isLt
        have h3 : y.toNat / m.toNat * m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt h1 y.isLt
        have h4 : y.toNat - y.toNat / m.toNat * m.toNat = y.toNat % m.toNat := by
          have := Nat.div_add_mod y.toNat m.toNat; rw [Nat.mul_comm] at this; omega
        simp only [ay, qy, BitVec.toNat_sub, BitVec.toNat_mul, BitVec.toNat_ofNat,
          Nat.mod_eq_of_lt h2, Nat.mod_eq_of_lt h3]
        rw [show 2 ^ 256 - y.toNat / m.toNat * m.toNat + y.toNat = (y.toNat - y.toNat / m.toNat * m.toNat) + 2 ^ 256 by omega,
          Nat.add_mod_right, h4, Nat.mod_eq_of_lt (Nat.lt_of_le_of_lt (Nat.mod_le _ _) y.isLt)]
      have hax_lt : ax.toNat < m.toNat := by rw [hax_nat]; exact Nat.mod_lt _ (by omega)
      have hay_lt : ay.toNat < m.toNat := by rw [hay_nat]; exact Nat.mod_lt _ (by omega)
      let env25 := env20.set 25 (u256Val qy)
      let env26 := env25.set 26 (u256Val (qy * m))
      let env27 := env26.set 27 (u256Val ay)
      let env19 := env27.set 19 (u256Val ay)
      let diff := BitVec.ofNat 256 (m.toNat - ay.toNat)
      have hdiff_nat : diff.toNat = m.toNat - ay.toNat := by
        simp [diff, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show m.toNat - ay.toNat < 2 ^ 256 by have := m.isLt; omega)]
      let env30 := env19.set 30 (u256Val diff)
      apply mc_bind (hcmp_f env2 (env_set_self env1 2 _)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env2 5 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_block
      apply mc_block
      apply mc_bind (hcmp_f env4 (by simp [env4, env5, env2, env_set_ne, env_set_self])) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env4 11 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_u256_udiv_eval hm_nz
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env10, env11, env4, env5, env2, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid x))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env10, env11, env4, env5, env2, env_set_ne, env_set_self])) (u256_scalar_valid m))) (u256_val_hasType qx)
      apply mc_bind (prim_u256_mul_wrap_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env10 15 _)) (u256_scalar_valid qx))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env15, env10, env11, env4, env5, env2, env_set_ne, env_set_self])) (u256_scalar_valid m))) (u256_val_hasType _)
      apply mc_bind (prim_u256_sub_wrap_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env16, env15, env10, env11, env4, env5, env2, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid x))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env15 16 _)) (u256_scalar_valid _))) (u256_val_hasType ax)
      apply mc_jump_hit (ref_local_eval (env_set_self env16 17 _) (u256_val_valid ax)) (u256_val_hasType ax)
      apply mc_block
      apply mc_block
      apply mc_bind (hcmp_f env9 (by simp [env9, env17, env16, env15, env10, env11, env4, env5, env2, env_set_ne, env_set_self])) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env9 21 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_u256_udiv_eval hm_nz
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env20, env21, env9, env17, env16, env15, env10, env11, env4, env5, env2, env1, env_set_ne, env_set_self])) (u256_scalar_valid y))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env20, env21, env9, env17, env16, env15, env10, env11, env4, env5, env2, env_set_ne, env_set_self])) (u256_scalar_valid m))) (u256_val_hasType qy)
      apply mc_bind (prim_u256_mul_wrap_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env20 25 _)) (u256_scalar_valid qy))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env25, env20, env21, env9, env17, env16, env15, env10, env11, env4, env5, env2, env_set_ne, env_set_self])) (u256_scalar_valid m))) (u256_val_hasType _)
      apply mc_bind (prim_u256_sub_wrap_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env26, env25, env20, env21, env9, env17, env16, env15, env10, env11, env4, env5, env2, env1, env_set_ne, env_set_self])) (u256_scalar_valid y))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env25 26 _)) (u256_scalar_valid _))) (u256_val_hasType ay)
      apply mc_jump_hit (ref_local_eval (env_set_self env26 27 _) (u256_val_valid ay)) (u256_val_hasType ay)
      have hsub30 : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 2) (Scalar.Ref.local 19))).eval args env19 st =
          (.ok (u256Val diff), st) :=
        prim_arith_unchecked_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env19, env27, env26, env25, env20, env21, env9, env17, env16, env15, env10, env11, env4, env5, env2, env_set_ne, env_set_self])) (u256_scalar_valid m))
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env27 19 _)) (u256_scalar_valid ay))
          (by simp only [Scalar.Arithmetic.eval, hdiff_nat]; omega) (by omega) (by have := diff.isLt; omega)
      apply mc_bind hsub30 (u256_val_hasType diff)
      apply mc_block
      have haddmod_spec : ∀ res : U256, res.toNat = (ax.toNat + ay.toNat) % m.toNat → res = EthLib.Execution.Evm.addmod x y m := by
        intro res hres
        apply BitVec.eq_of_toNat_eq
        simp only [EthLib.Execution.Evm.addmod, hm0, ↓reduceIte, BitVec.toNat_ofNat]
        have hlt_m : (x.toNat + y.toNat) % m.toNat < 2 ^ 256 :=
          Nat.lt_trans (Nat.mod_lt _ (Nat.pos_of_ne_zero hm_nz)) m.isLt
        rw [hres, hax_nat, hay_nat, ← Nat.add_mod, Nat.mod_eq_of_lt hlt_m]
      by_cases hge : ax.toNat ≥ diff.toNat
      · have hcmp32 : (MemoryAir.Prim.scalar (.comparison .ge (Scalar.Ref.local 9) (Scalar.Ref.local 30))).eval args env30 st =
            (.ok (.scalar (.bool true)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env30, env19, env27, env26, env25, env20, env21, env9, env_set_ne, env_set_self])) (u256_scalar_valid ax))
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env19 30 _)) (u256_scalar_valid diff))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
        let env32 := env30.set 32 (.scalar (.bool true))
        let res := BitVec.ofNat 256 (ax.toNat - diff.toNat)
        have hres_nat : res.toNat = ax.toNat - diff.toNat := by
          simp [res, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show ax.toNat - diff.toNat < 2 ^ 256 by have := ax.isLt; omega)]
        have hres_eq : res = EthLib.Execution.Evm.addmod x y m := haddmod_spec res (by
          rw [hres_nat, hdiff_nat]
          rw [show ax.toNat + ay.toNat = (ax.toNat - (m.toNat - ay.toNat)) + m.toNat by omega,
            Nat.add_mod_right, Nat.mod_eq_of_lt (by omega)])
        have hsub33 : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 9) (Scalar.Ref.local 30))).eval args env32 st =
            (.ok (u256Val res), st) :=
          prim_arith_unchecked_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env32, env30, env19, env27, env26, env25, env20, env21, env9, env_set_ne, env_set_self])) (u256_scalar_valid ax))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env32, env30, env_set_ne, env_set_self])) (u256_scalar_valid diff))
            (by simp only [Scalar.Arithmetic.eval, hres_nat]; omega) (by omega) (by have := res.isLt; omega)
        let env33 := env32.set 33 (u256Val res)
        let env31 := env33.set 31 (u256Val res)
        apply mc_bind hcmp32 (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env30 32 _) (bool_val_valid true))
        apply mc_bind hsub33 (u256_val_hasType res)
        apply mc_jump_hit (ref_local_eval (env_set_self env32 33 _) (u256_val_valid res)) (u256_val_hasType res)
        apply mc_jump_hit (ref_local_eval (env_set_self env33 31 _) (u256_val_valid res)) (u256_val_hasType res)
        rw [← hres_eq]
        exact mc_ret_top (ref_local_eval (env_set_self env31 3 _) (u256_val_valid res)) (u256_val_hasType res)
      · have hcmp32 : (MemoryAir.Prim.scalar (.comparison .ge (Scalar.Ref.local 9) (Scalar.Ref.local 30))).eval args env30 st =
            (.ok (.scalar (.bool false)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env30, env19, env27, env26, env25, env20, env21, env9, env_set_ne, env_set_self])) (u256_scalar_valid ax))
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env19 30 _)) (u256_scalar_valid diff))
            (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
        let env32 := env30.set 32 (.scalar (.bool false))
        let res := BitVec.ofNat 256 (ax.toNat + ay.toNat)
        have hsum_lt : ax.toNat + ay.toNat < m.toNat := by omega
        have hres_nat : res.toNat = ax.toNat + ay.toNat := by
          simp [res, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show ax.toNat + ay.toNat < 2 ^ 256 by have := m.isLt; omega)]
        have hres_eq : res = EthLib.Execution.Evm.addmod x y m :=
          haddmod_spec res (by rw [hres_nat, Nat.mod_eq_of_lt hsum_lt])
        have hadd35 : (MemoryAir.Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 9) (Scalar.Ref.local 19))).eval args env32 st =
            (.ok (u256Val res), st) :=
          prim_arith_unchecked_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env32, env30, env19, env27, env26, env25, env20, env21, env9, env_set_ne, env_set_self])) (u256_scalar_valid ax))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env32, env30, env19, env_set_ne, env_set_self])) (u256_scalar_valid ay))
            (by simp only [Scalar.Arithmetic.eval, hres_nat]; omega) (by omega) (by have := res.isLt; omega)
        let env35 := env32.set 35 (u256Val res)
        let env31 := env35.set 31 (u256Val res)
        apply mc_bind hcmp32 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self env30 32 _) (bool_val_valid false))
        apply mc_bind hadd35 (u256_val_hasType res)
        apply mc_jump_hit (ref_local_eval (env_set_self env32 35 _) (u256_val_valid res)) (u256_val_hasType res)
        apply mc_jump_hit (ref_local_eval (env_set_self env35 31 _) (u256_val_valid res)) (u256_val_hasType res)
        rw [← hres_eq]
        exact mc_ret_top (ref_local_eval (env_set_self env31 3 _) (u256_val_valid res)) (u256_val_hasType res)
  exact ⟨hsteps,
    Memory.cleanupReusing_valid st st.nextId hvalid,
    cleanupReusing_nextAddress_pos st.nextId st,
    cleanupReusing_nextAddress_le (heapBoundedBy_of_valid st hvalid),
    fun id hid => cleanupReusing_lookup_lt st st.nextId id hid⟩

/-! ## 4. `fn_opSignextend` (id 9) <-> `EthLib.Execution.Evm.signextend` -/

theorem call_opSignextend (st : State) (b v : U256)
    (hvalid : st.valid = true) :
    let after := Memory.cleanupReusing st.nextId st
    Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opSignextend [u256Val b, u256Val v] st .reuse)
      (.finished (.ok (u256Val (EthLib.Execution.Evm.signextend b v))) after) ∧
    after.valid = true ∧
    0 < after.nextAddress ∧
    after.nextAddress ≤ max 8 st.nextAddress ∧
    (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  intro after
  let args : List Value := [u256Val b, u256Val v]
  have hacc : Generated.fn_opSignextend.accepts args st = true := by
    simp [Function.accepts, Generated.fn_opSignextend, args, hvalid, u256_val_hasType]
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (u256Val b)
  let env1 := env0.set 1 (u256Val v)
  have hsteps : Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opSignextend args st .reuse)
      (.finished (.ok (u256Val (EthLib.Execution.Evm.signextend b v))) after) := by
    apply mc_start (fn := Generated.fn_opSignextend) rfl hacc
    dsimp only [Generated.fn_opSignextend]
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType b)
    apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u256_val_hasType v)
    apply mc_block
    apply mc_block
    by_cases hge : b.toNat ≥ 31
    · have hres := signextend_ge31 b v hge
      have hcmp4 : (MemoryAir.Prim.scalar (.comparison .ge (Scalar.Ref.local 0) (.constant (.int false 256 31)))).eval args env1 st =
          (.ok (.scalar (.bool true)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid b))
          (scalar_ref_const_eval (u256_scalar_valid 31))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
      let env4 := env1.set 4 (.scalar (.bool true))
      apply mc_bind hcmp4 (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self env1 4 _) (bool_val_valid true))
      apply mc_jump_miss1 (ref_local_eval (by simp [env4, env1, env_set_ne, env_set_self]) (u256_val_valid v)) (by decide) (u256_val_hasType v)
      rw [hres]
      exact mc_ret_top (ref_local_eval (env_set_self env4 2 _) (u256_val_valid v)) (u256_val_hasType v)
    · have hlt : b.toNat < 31 := by omega
      have hspec := signextend_lt31 b v hlt
      dsimp only at hspec
      have hcmp4 : (MemoryAir.Prim.scalar (.comparison .ge (Scalar.Ref.local 0) (.constant (.int false 256 31)))).eval args env1 st =
          (.ok (.scalar (.bool false)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid b))
          (scalar_ref_const_eval (u256_scalar_valid 31))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env4 := env1.set 4 (.scalar (.bool false))
      let env3 := env4.set 3 (.scalar .unit)
      let env8 := env3.set 8 (u8Val b.toNat)
      let env9 := env8.set 9 (u8Val (b.toNat * 8))
      let k := b.toNat * 8 + 7
      let env10 := env9.set 10 (u8Val k)
      let signBit : U256 := (1 : U256) <<< k
      have hsb_pos : 1 ≤ signBit.toNat := by
        have hk256 : k < 256 := by omega
        have : signBit.toNat = (1 * 2 ^ k) % 2 ^ 256 := by simp [signBit, BitVec.toNat_shiftLeft, Nat.shiftLeft_eq]
        rw [this, Nat.one_mul, Nat.mod_eq_of_lt (Nat.pow_lt_pow_right (by omega) hk256)]
        exact Nat.pow_pos (by omega)
      let mask : U256 := signBit - 1
      have hmask_nat : mask.toNat = signBit.toNat - 1 := by
        have hsb := signBit.isLt
        have h1 : (1 : U256).toNat = 1 := rfl
        simp only [mask, BitVec.toNat_sub, h1]
        rw [show 2 ^ 256 - 1 + signBit.toNat = (signBit.toNat - 1) + 2 ^ 256 by omega,
          Nat.add_mod_right, Nat.mod_eq_of_lt (by omega)]
      let env11 := env10.set 11 (u256Val signBit)
      let env12 := env11.set 12 (u256Val mask)
      let env14 := env12.set 14 (u256Val (v &&& signBit))
      apply mc_bind hcmp4 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env1 4 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      have hcast8 : (MemoryAir.Prim.scalar (.cast .unchecked (.int false 8) (Scalar.Ref.local 0))).eval args env3 st =
          (.ok (u8Val b.toNat), st) :=
        prim_cast_unchecked_eval (m := 8) (x := b.toNat)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env3, env4, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid b))
          (by omega) (by omega)
      have hmul9 : (MemoryAir.Prim.scalar (.arithmetic .mul .unchecked (Scalar.Ref.local 8) (.constant (.int false 8 8)))).eval args env8 st =
          (.ok (u8Val (b.toNat * 8)), st) :=
        prim_arith_unchecked_eval (op := .mul) (w := 8) (a := (b.toNat : Nat)) (b := (8 : Nat)) (c := ((b.toNat * 8 : Nat) : Int))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env8, u8Val, env_set_self])) (u8_scalar_valid (by omega)))
          (scalar_ref_const_eval (u8_scalar_valid (by decide)))
          (by simp [Scalar.Arithmetic.eval]) (by omega) (by omega)
      have hadd10 : (MemoryAir.Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 9) (.constant (.int false 8 7)))).eval args env9 st =
          (.ok (u8Val k), st) :=
        prim_arith_unchecked_eval (op := .add) (w := 8) (a := ((b.toNat * 8 : Nat) : Int)) (b := (7 : Nat)) (c := (k : Nat))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env9, u8Val, env_set_self])) (u8_scalar_valid (by omega)))
          (scalar_ref_const_eval (u8_scalar_valid (by decide)))
          (by simp [Scalar.Arithmetic.eval, k]) (by omega) (by omega)
      apply mc_bind hcast8 (u8_val_hasType (by omega))
      apply mc_bind hmul9 (u8_val_hasType (by omega))
      apply mc_bind hadd10 (u8_val_hasType (by omega))
      apply mc_bind (prim_u256_shl_eval (by omega)
        (scalar_ref_const_eval (u256_scalar_valid 1))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env10, u8Val, env_set_self])) (u8_scalar_valid (by omega)))) (u256_val_hasType signBit)
      have hsub12 : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 11) (.constant (.int false 256 1)))).eval args env11 st =
          (.ok (u256Val mask), st) :=
        prim_arith_unchecked_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env10 11 _)) (u256_scalar_valid signBit))
          (scalar_ref_const_eval (u256_scalar_valid 1))
          (by simp only [Scalar.Arithmetic.eval, hmask_nat]; omega) (by omega) (by have := mask.isLt; omega)
      apply mc_bind hsub12 (u256_val_hasType mask)
      apply mc_block
      apply mc_bind (prim_u256_and_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env12, env11, env10, env9, env8, env3, env4, env1, env_set_ne, env_set_self])) (u256_scalar_valid v))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env12, env11, env_set_ne, env_set_self])) (u256_scalar_valid signBit))) (u256_val_hasType _)
      by_cases hneg : (v &&& signBit) ≠ 0
      · have hnz : (v &&& signBit).toNat ≠ 0 := fun h => hneg (BitVec.eq_of_toNat_eq h)
        have hres : v ||| (mask ^^^ BitVec.allOnes 256) = EthLib.Execution.Evm.signextend b v := by
          split at hspec
          · exact hspec
          · exact absurd hneg ‹_›
        have hcmp15 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 14) (.constant (.int false 256 0)))).eval args env14 st =
            (.ok (.scalar (.bool true)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env12 14 _)) (u256_scalar_valid _))
            (scalar_ref_const_eval (u256_scalar_valid 0))
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
        let env15 := env14.set 15 (.scalar (.bool true))
        let env16 := env15.set 16 (u256Val (mask ^^^ BitVec.allOnes 256))
        let env17 := env16.set 17 (u256Val (v ||| (mask ^^^ BitVec.allOnes 256)))
        apply mc_bind hcmp15 (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env14 15 _) (bool_val_valid true))
        apply mc_bind (prim_u256_xor_eval (a := mask) (b := BitVec.allOnes 256)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env15, env14, env12, env_set_ne, env_set_self])) (u256_scalar_valid mask))
          (by rw [← GuillotineEthLib.WordOps.u256_allOnes_eq]; exact scalar_ref_const_eval u256_allOnes_valid)) (u256_val_hasType _)
        apply mc_bind (prim_u256_or_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env16, env15, env14, env12, env11, env10, env9, env8, env3, env4, env1, env_set_ne, env_set_self])) (u256_scalar_valid v))
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env15 16 _)) (u256_scalar_valid _))) (u256_val_hasType _)
        apply mc_jump_miss1 (ref_local_eval (env_set_self env16 17 _) (u256_val_valid _)) (by decide) (u256_val_hasType _)
        rw [← hres]
        exact mc_ret_top (ref_local_eval (env_set_self env17 2 _) (u256_val_valid _)) (u256_val_hasType _)
      · have hz : v &&& signBit = 0 := Classical.not_not.mp hneg
        have hres : v &&& mask = EthLib.Execution.Evm.signextend b v := by
          have h1 : ¬ (v &&& (1 : U256) <<< (b.toNat * 8 + 7) ≠ 0) := by simp [signBit, k] at hz; simp [hz]
          simp only [h1, ↓reduceIte] at hspec
          exact hspec
        have hcmp15 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 14) (.constant (.int false 256 0)))).eval args env14 st =
            (.ok (.scalar (.bool false)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env12 14 _)) (u256_scalar_valid _))
            (scalar_ref_const_eval (u256_scalar_valid 0))
            (by simp only [Scalar.Comparison.eval, hz]; decide)
        let env15 := env14.set 15 (.scalar (.bool false))
        let env13 := env15.set 13 (.scalar .unit)
        let env21 := env13.set 21 (u256Val (v &&& mask))
        apply mc_bind hcmp15 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self env14 15 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_bind (prim_u256_and_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env13, env15, env14, env12, env11, env10, env9, env8, env3, env4, env1, env_set_ne, env_set_self])) (u256_scalar_valid v))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env13, env15, env14, env12, env_set_ne, env_set_self])) (u256_scalar_valid mask))) (u256_val_hasType _)
        apply mc_jump_hit (ref_local_eval (env_set_self env13 21 _) (u256_val_valid _)) (u256_val_hasType _)
        rw [← hres]
        exact mc_ret_top (ref_local_eval (env_set_self env21 2 _) (u256_val_valid _)) (u256_val_hasType _)
  exact ⟨hsteps,
    Memory.cleanupReusing_valid st st.nextId hvalid,
    cleanupReusing_nextAddress_pos st.nextId st,
    cleanupReusing_nextAddress_le (heapBoundedBy_of_valid st hvalid),
    fun id hid => cleanupReusing_lookup_lt st st.nextId id hid⟩

/-! ## 5. `fn_opSar` (id 12) <-> `EthLib.Execution.Evm.bitwiseSar` -/

theorem call_opSar (st : State) (shift val : U256)
    (hvalid : st.valid = true) :
    let after := Memory.cleanupReusing st.nextId st
    Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opSar [u256Val shift, u256Val val] st .reuse)
      (.finished (.ok (u256Val (EthLib.Execution.Evm.bitwiseSar shift val))) after) ∧
    after.valid = true ∧
    0 < after.nextAddress ∧
    after.nextAddress ≤ max 8 st.nextAddress ∧
    (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  intro after
  let args : List Value := [u256Val shift, u256Val val]
  have hacc : Generated.fn_opSar.accepts args st = true := by
    simp [Function.accepts, Generated.fn_opSar, args, hvalid, u256_val_hasType]
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (u256Val shift)
  let env1 := env0.set 1 (u256Val val)
  let signBit := val >>> 255
  let isNeg : Bool := decide (signBit.toNat ≠ 0)
  have hisNeg_iff : isNeg = true ↔ val.toSigned < 0 := by
    have hlt := val.isLt
    have hshr : signBit.toNat = val.toNat / 2 ^ 255 := by
      simp [signBit, BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
    have hts : val.toSigned = if val.toNat < 2 ^ 255 then (val.toNat : Int) else (val.toNat : Int) - 2 ^ 256 := rfl
    simp only [isNeg, decide_eq_true_eq, hshr, hts]
    split <;> omega
  let env3 := env1.set 3 (u256Val signBit)
  let env4 := env3.set 4 (.scalar (.bool isNeg))
  have hsteps : Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_opSar args st .reuse)
      (.finished (.ok (u256Val (EthLib.Execution.Evm.bitwiseSar shift val))) after) := by
    apply mc_start (fn := Generated.fn_opSar) rfl hacc
    dsimp only [Generated.fn_opSar]
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType shift)
    apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u256_val_hasType val)
    apply mc_block
    apply mc_bind (prim_u256_shr_eval (by omega)
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env0 1 _)) (u256_scalar_valid val))
      (scalar_ref_const_eval (u8_scalar_valid (by omega)))) (u256_val_hasType signBit)
    have hcmp4 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 3) (.constant (.int false 256 0)))).eval args env3 st =
        (.ok (.scalar (.bool isNeg)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 3 _)) (u256_scalar_valid signBit))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp [Scalar.Comparison.eval, isNeg])
    apply mc_bind hcmp4 (bool_val_hasType isNeg)
    apply mc_block
    by_cases hge256 : shift.toNat ≥ 256
    · have hcmp6 : (MemoryAir.Prim.scalar (.comparison .ge (Scalar.Ref.local 0) (.constant (.int false 256 256)))).eval args env4 st =
          (.ok (.scalar (.bool true)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env4, env3, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid shift))
          (scalar_ref_const_eval (u256_scalar_valid 256))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
      let env6 := env4.set 6 (.scalar (.bool true))
      apply mc_bind hcmp6 (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self env4 6 _) (bool_val_valid true))
      apply mc_block
      cases hn : isNeg
      · have hnonneg : 0 ≤ val.toSigned := by
          by_cases h : val.toSigned < 0
          · have := hisNeg_iff.mpr h; rw [hn] at this; cases this
          · omega
        have hres : EthLib.Execution.Evm.bitwiseSar shift val = 0 := by
          unfold EthLib.Execution.Evm.bitwiseSar
          have hgt : ¬ shift.toNat < 256 := by omega
          simp [hgt, show ¬ val.toSigned < 0 by omega]
        apply mc_branch_false (ref_local_eval (by simp [env6, env4, env_set_ne, env_set_self, hn]) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval (u256_val_valid 0)) (u256_val_hasType 0)
        let env7 := env6.set 7 (u256Val 0)
        apply mc_jump_miss1 (ref_local_eval (env_set_self env6 7 _) (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
        rw [hres]
        exact mc_ret_top (ref_local_eval (env_set_self env7 2 _) (u256_val_valid 0)) (u256_val_hasType 0)
      · have hneg : val.toSigned < 0 := hisNeg_iff.mp hn
        have hres : EthLib.Execution.Evm.bitwiseSar shift val = BitVec.allOnes 256 := by
          unfold EthLib.Execution.Evm.bitwiseSar
          have hgt : ¬ shift.toNat < 256 := by omega
          have hnotge : ¬ val.toSigned ≥ 0 := by omega
          simp only [hgt, hnotge, ↓reduceIte]
        apply mc_branch_true (ref_local_eval (by simp [env6, env4, env_set_ne, env_set_self, hn]) (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (u256_val_valid (BitVec.allOnes 256))) (u256_val_hasType (BitVec.allOnes 256))
        let env7 := env6.set 7 (u256Val (BitVec.allOnes 256))
        apply mc_jump_miss1 (ref_local_eval (env_set_self env6 7 _) (u256_val_valid _)) (by decide) (u256_val_hasType _)
        rw [hres]
        exact mc_ret_top (ref_local_eval (env_set_self env7 2 _) (u256_val_valid _)) (u256_val_hasType _)
    · have hlt256 : shift.toNat < 256 := by omega
      have hcmp6 : (MemoryAir.Prim.scalar (.comparison .ge (Scalar.Ref.local 0) (.constant (.int false 256 256)))).eval args env4 st =
          (.ok (.scalar (.bool false)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env4, env3, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid shift))
          (scalar_ref_const_eval (u256_scalar_valid 256))
          (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
      let env6 := env4.set 6 (.scalar (.bool false))
      let env5 := env6.set 5 (.scalar .unit)
      let k := shift.toNat
      let env14 := env5.set 14 (u8Val k)
      apply mc_bind hcmp6 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env4 6 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_cast_unchecked_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env5, env6, env4, env3, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid shift))
        (by omega) (by omega)) (u8_val_hasType hlt256)
      apply mc_block
      by_cases hk0 : k = 0
      · have hres : EthLib.Execution.Evm.bitwiseSar shift val = val >>> k := by
          unfold EthLib.Execution.Evm.bitwiseSar U256.fromSigned U256.toSigned
          have hsh0 : shift.toNat = 0 := hk0
          have h0lt : (0 : Nat) < 256 := by decide
          simp only [hsh0, h0lt, ↓reduceIte, k]
          apply BitVec.eq_of_toNat_eq
          have hv := val.isLt
          simp only [BitVec.toNat_ofInt, BitVec.toNat_ushiftRight, Nat.shiftRight_zero, Int.shiftRight_zero]
          split
          · rw [Int.emod_eq_of_lt (by omega) (by omega)]; omega
          · rw [show ((val.toNat : Int) - 2 ^ 256) % ((2 ^ 256 : Nat) : Int) = (val.toNat : Int) by
              have h1 : (val.toNat : Int) - 2 ^ 256 = (val.toNat : Int) + (-1) * ((2 ^ 256 : Nat) : Int) := by simp; omega
              rw [h1, Int.add_mul_emod_self_right, Int.emod_eq_of_lt (by omega) (by exact_mod_cast hv)]]
            omega
        have hcmp16 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 14) (.constant (.int false 8 0)))).eval args env14 st =
            (.ok (.scalar (.bool true)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env5 14 _)) (u8_scalar_valid hlt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide)))
            (by simp only [Scalar.Comparison.eval, hk0]; decide)
        let env16 := env14.set 16 (.scalar (.bool true))
        let env17 := env16.set 17 (.scalar (.bool true))
        let env22 := env17.set 22 (u256Val (val >>> k))
        apply mc_bind hcmp16 (bool_val_hasType true)
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self env14 16 _) (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env16 17 _) (bool_val_valid true))
        apply mc_bind (prim_u256_shr_eval hlt256
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env17, env16, env14, env5, env6, env4, env3, env1, env_set_ne, env_set_self])) (u256_scalar_valid val))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env17, env16, env14, u8Val, k, env_set_ne, env_set_self])) (u8_scalar_valid hlt256))) (u256_val_hasType _)
        apply mc_jump_miss1 (ref_local_eval (env_set_self env17 22 _) (u256_val_valid _)) (by decide) (u256_val_hasType _)
        rw [hres]
        exact mc_ret_top (ref_local_eval (env_set_self env22 2 _) (u256_val_valid _)) (u256_val_hasType _)
      · have hcmp16 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 14) (.constant (.int false 8 0)))).eval args env14 st =
            (.ok (.scalar (.bool false)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env5 14 _)) (u8_scalar_valid hlt256))
            (scalar_ref_const_eval (u8_scalar_valid (by decide)))
            (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
        let env16 := env14.set 16 (.scalar (.bool false))
        apply mc_bind hcmp16 (bool_val_hasType false)
        apply mc_block
        apply mc_branch_false (ref_local_eval (env_set_self env14 16 _) (bool_val_valid false))
        cases hn : isNeg
        · have hnonneg : 0 ≤ val.toSigned := by
            by_cases h : val.toSigned < 0
            · have := hisNeg_iff.mpr h; rw [hn] at this; cases this
            · omega
          have hres : EthLib.Execution.Evm.bitwiseSar shift val = val >>> k := by
            unfold EthLib.Execution.Evm.bitwiseSar U256.fromSigned
            simp only [hlt256, ↓reduceIte]
            apply BitVec.eq_of_toNat_eq
            have hi : val.toSigned = (val.toNat : Int) := by
              have := val.isLt; unfold U256.toSigned at hnonneg ⊢; split at hnonneg <;> simp_all <;> omega
            rw [hi, BitVec.toNat_ofInt, BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow, Int.shiftRight_eq_div_pow]
            rw [show shift.toNat = k from rfl, ← Int.natCast_ediv]
            have hlt' : val.toNat / 2 ^ k < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) val.isLt
            rw [Int.emod_eq_of_lt (Int.natCast_nonneg _) (by exact_mod_cast hlt')]
            exact Int.toNat_natCast _
          let env19 := env16.set 19 (.scalar (.bool true))
          let env17 := env19.set 17 (.scalar (.bool true))
          let env22 := env17.set 22 (u256Val (val >>> k))
          apply mc_bind (prim_booleanNot_eval (ref_local_eval (by simp [env16, env14, env5, env6, env4, env_set_ne, env_set_self, hn]) (bool_val_valid false))) (bool_val_hasType true)
          apply mc_jump_hit (ref_local_eval (env_set_self env16 19 _) (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self env19 17 _) (bool_val_valid true))
          apply mc_bind (prim_u256_shr_eval hlt256
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env17, env19, env16, env14, env5, env6, env4, env3, env1, env_set_ne, env_set_self])) (u256_scalar_valid val))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env17, env19, env16, env14, u8Val, k, env_set_ne, env_set_self])) (u8_scalar_valid hlt256))) (u256_val_hasType _)
          apply mc_jump_miss1 (ref_local_eval (env_set_self env17 22 _) (u256_val_valid _)) (by decide) (u256_val_hasType _)
          rw [hres]
          exact mc_ret_top (ref_local_eval (env_set_self env22 2 _) (u256_val_valid _)) (u256_val_hasType _)
        · have hneg : val.toSigned < 0 := hisNeg_iff.mp hn
          have hval_ge : 2 ^ 255 ≤ val.toNat := by
            have := val.isLt; unfold U256.toSigned at hneg; split at hneg <;> omega
          have hres := sar_neg_or_eq val k (by omega) hlt256 hval_ge
          have hres_ethlib : (val >>> k) ||| (BitVec.allOnes 256 <<< (256 - k)) = EthLib.Execution.Evm.bitwiseSar shift val := by
            rw [show BitVec.ofNat 256 k = shift by simp [k]] at hres
            exact hres
          let dk : Nat := 256 - k
          let env19 := env16.set 19 (.scalar (.bool false))
          let env17 := env19.set 17 (.scalar (.bool false))
          let env15 := env17.set 15 (.scalar .unit)
          let env26 := env15.set 26 (.scalar (.int false 16 (k : Nat)))
          let env27 := env26.set 27 (.scalar (.int false 16 (dk : Nat)))
          let env28 := env27.set 28 (u8Val dk)
          let env29 := env28.set 29 (u256Val (val >>> k))
          let env30 := env29.set 30 (u256Val (BitVec.allOnes 256 <<< dk))
          let env31 := env30.set 31 (u256Val ((val >>> k) ||| (BitVec.allOnes 256 <<< dk)))
          apply mc_bind (prim_booleanNot_eval (ref_local_eval (by simp [env16, env14, env5, env6, env4, env_set_ne, env_set_self, hn]) (bool_val_valid true))) (bool_val_hasType false)
          apply mc_jump_hit (ref_local_eval (env_set_self env16 19 _) (bool_val_valid false)) (bool_val_hasType false)
          apply mc_branch_false (ref_local_eval (env_set_self env19 17 _) (bool_val_valid false))
          apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
          have hk16 : k < 2 ^ 16 := by omega
          have hdk16 : dk < 2 ^ 16 := by omega
          have hu16_k : (Scalar.Value.int false 16 (k : Nat)).valid = true := scalar_valid_of_nat (w := 16) hk16
          have hu16_ht : (Value.scalar (.int false 16 (k : Nat))).hasType (.scalar (.int false 16)) = true := by
            simpa [Value.hasType, Value.type, Scalar.Value.type, Value.valid] using hu16_k
          have hu16_diff : (Scalar.Value.int false 16 (dk : Nat)).valid = true := scalar_valid_of_nat (w := 16) hdk16
          have hu16_diff_ht : (Value.scalar (.int false 16 (dk : Nat))).hasType (.scalar (.int false 16)) = true := by
            simpa [Value.hasType, Value.type, Scalar.Value.type, Value.valid] using hu16_diff
          apply mc_bind (prim_cast_unchecked_eval (m := 16) (x := (k : Nat))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env15, env17, env19, env16, env14, u8Val, k, env_set_ne, env_set_self])) (u8_scalar_valid hlt256))
            (by omega) (by exact_mod_cast hk16)) hu16_ht
          apply mc_bind (prim_arith_unchecked_eval (op := .sub) (w := 16) (a := (256 : Nat)) (b := (k : Nat)) (c := (dk : Nat))
            (scalar_ref_const_eval (scalar_valid_of_nat (w := 16) (by decide : 256 < 2 ^ 16)))
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env15 26 _)) hu16_k)
            (by simp only [Scalar.Arithmetic.eval, dk]; omega) (by omega) (by exact_mod_cast hdk16)) hu16_diff_ht
          apply mc_bind (prim_cast_unchecked_eval (m := 8) (x := (dk : Nat))
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env26 27 _)) hu16_diff)
            (by omega) (by omega)) (u8_val_hasType (by omega))
          apply mc_bind (prim_u256_shr_eval hlt256
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env28, env27, env26, env15, env17, env19, env16, env14, env5, env6, env4, env3, env1, env_set_ne, env_set_self])) (u256_scalar_valid val))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env28, env27, env26, env15, env17, env19, env16, env14, u8Val, k, env_set_ne, env_set_self])) (u8_scalar_valid hlt256))) (u256_val_hasType _)
          apply mc_bind (prim_u256_shl_eval (w := BitVec.allOnes 256) (k := dk) (by omega)
            (by rw [← GuillotineEthLib.WordOps.u256_allOnes_eq]; exact scalar_ref_const_eval u256_allOnes_valid)
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env29, env28, u8Val, env_set_ne, env_set_self])) (u8_scalar_valid (by omega)))) (u256_val_hasType _)
          apply mc_bind (prim_u256_or_eval (a := val >>> k) (b := BitVec.allOnes 256 <<< dk)
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; exact env_set_self env28 29 _)) (u256_scalar_valid _))
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env29 30 _)) (u256_scalar_valid _))) (u256_val_hasType _)
          apply mc_jump_hit (ref_local_eval (env_set_self env30 31 _) (u256_val_valid _)) (u256_val_hasType _)
          rw [← hres_ethlib]
          exact mc_ret_top (ref_local_eval (env_set_self env31 2 _) (u256_val_valid _)) (u256_val_hasType _)
  exact ⟨hsteps,
    Memory.cleanupReusing_valid st st.nextId hvalid,
    cleanupReusing_nextAddress_pos st.nextId st,
    cleanupReusing_nextAddress_le (heapBoundedBy_of_valid st hvalid),
    fun id hid => cleanupReusing_lookup_lt st st.nextId id hid⟩

end GuillotineEthLib.StepPureOpsA
