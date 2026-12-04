/-
  GuillotineEthLib.WordOps

  Direct Zig 0.17.1 AIR -> `ethereum/EthLib` equivalence proofs for ALL 26 pure
  256-bit EVM opcode and gas kernels in `src/core/verified_evm_ops.zig`
  (`GuillotineZean.EvmWordOps.Generated`, each backed by a kernel-checked
  `Captured.decode` correspondence certificate).

  Zero `sorry`, zero custom axioms (checked via `#audit_proof` in `GuillotineEthLib.lean`).
-/
import GuillotineZean.EvmWordOps.Generated
import GuillotineZean.MemoryHelpers
import GuillotineEthLib.CoreOps
import EthLib.Execution.Evm.Instructions.Arithmetic
import EthLib.Execution.Evm.Instructions.Comparison
import EthLib.Execution.Evm.Instructions.Bitwise
import EthLib.Execution.Evm.Instructions.StackOnly
import EthLib.Execution.Evm.Gas.Memory

namespace GuillotineEthLib.WordOps

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryAir
open GuillotineZean.MemoryHelpers GuillotineZean.EvmWordOps
open EthLib.Base (U256)
open EthLib.Execution.Evm

set_option maxHeartbeats 800000

/-! ## Shared Fast Symbolic-Evaluation Helpers -/

theorem scalar_bitOr256_eval {left right : Scalar.Ref} {args : List Scalar.Value} {env : Scalar.Env}
    {x y : U256}
    (hx : left.eval env = .ok (.int false 256 x.toNat))
    (hy : right.eval env = .ok (.int false 256 y.toNat)) :
    (Scalar.Prim.bitOr left right).eval args env = .ok (.int false 256 (x ||| y).toNat) := by
  simp [Scalar.Prim.eval, hx, hy, bind, Except.bind, BitVec.toNat_or]

theorem scalar_bitAnd256_bv_eval {left right : Scalar.Ref} {args : List Scalar.Value} {env : Scalar.Env}
    {x y : U256}
    (hx : left.eval env = .ok (.int false 256 x.toNat))
    (hy : right.eval env = .ok (.int false 256 y.toNat)) :
    (Scalar.Prim.bitAnd left right).eval args env = .ok (.int false 256 (x &&& y).toNat) := by
  simp [Scalar.Prim.eval, hx, hy, bind, Except.bind, BitVec.toNat_and]

theorem scalar_divU256_eval {left right : Scalar.Ref} {args : List Scalar.Value} {env : Scalar.Env}
    {x y : U256} (hy0 : y.toNat ≠ 0)
    (hx : left.eval env = .ok (.int false 256 x.toNat))
    (hy : right.eval env = .ok (.int false 256 y.toNat)) :
    (Scalar.Prim.divideUnsigned left right).eval args env =
      .ok (.int false 256 (BitVec.ofNat 256 (x.toNat / y.toNat)).toNat) := by
  have hlt : x.toNat / y.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) x.isLt
  simp [Scalar.Prim.eval, hx, hy, hy0, bind, Except.bind, Int.toNat_natCast,
    BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt]

theorem scalar_shl256_eval {left right : Scalar.Ref} {args : List Scalar.Value} {env : Scalar.Env}
    {x : U256} {k : Nat} (hk_lt : k < 256)
    (hx : left.eval env = .ok (.int false 256 x.toNat))
    (hk : right.eval env = .ok (.int false 8 k)) :
    (Scalar.Prim.shiftLeft left right).eval args env = .ok (.int false 256 (x <<< k).toNat) := by
  have hsw : Scalar.shiftCountWidth 256 = 8 := by decide
  simp [Scalar.Prim.eval, hx, hk, hsw, hk_lt, bind, Except.bind, Int.toNat_natCast,
    Scalar.integer, Scalar.normalize, BitVec.toNat_shiftLeft]

private theorem scalar_bitcast_s256_eval {operand : Scalar.Ref} {args : List Scalar.Value} {env : Scalar.Env}
    {x : U256} (hx : operand.eval env = .ok (.int false 256 x.toNat)) :
    (Scalar.Prim.cast .bitcast (.int true 256) operand).eval args env =
      .ok (.int true 256 (U256.toSigned x)) := by
  have hlt := x.isLt
  have hnorm : Scalar.normalize true 256 (x.toNat : Int) = U256.toSigned x := by
    unfold Scalar.normalize U256.toSigned
    dsimp only
    rw [Int.emod_eq_of_lt (by omega) (by omega)]
    by_cases hneg : x.toNat < 2 ^ 255
    · simp only [hneg, ↓reduceIte, Bool.true_and, decide_eq_true_eq]
      split
      · omega
      · rfl
    · simp only [hneg, ↓reduceIte, Bool.true_and, decide_eq_true_eq]
      split
      · rfl
      · omega
  simp [Scalar.Prim.eval, hx, bind, Except.bind, Scalar.integer, hnorm]

private theorem s256_valid (x : U256) :
    (Scalar.Value.int true 256 (U256.toSigned x)).valid = true := by
  have hx := x.isLt
  unfold Scalar.Value.valid Scalar.Ty.contains Scalar.Ty.lower Scalar.Ty.upper U256.toSigned
  simp only [decide_eq_true_eq]
  split
  · constructor <;> omega
  · constructor <;> omega

private theorem s256_hasType (x : U256) :
    (Memory.Value.scalar (.int true 256 (U256.toSigned x))).hasType (.scalar (.int true 256)) = true :=
  mem_scalar_hasType (by simp [Scalar.Value.hasType, Scalar.Value.type, s256_valid x])

theorem u256_zero_valid : (Scalar.Value.int false 256 0).valid = true :=
  Scalar.unsigned_nat_valid 0 256 (by omega)

theorem u256_one_valid : (Scalar.Value.int false 256 1).valid = true :=
  Scalar.unsigned_nat_valid 1 256 (by omega)

theorem u256_allOnes_eq :
    (115792089237316195423570985008687907853269984665640564039457584007913129639935 : Int) =
      ((BitVec.allOnes 256).toNat : Int) := by
  rw [BitVec.toNat_allOnes]
  rfl

private def binProgram (prim : Scalar.Prim) : Program :=
  { parameters := [(.pointer false false u256Ty), (.pointer false false u256Ty), (.pointer true false u256Ty)],
    returnType := (.scalar .unit),
    body :=
      (.bind 0 (.pointer false false u256Ty) (.argument 0)
      (.bind 1 (.pointer false false u256Ty) (.argument 1)
      (.bind 2 (.pointer true false u256Ty) (.argument 2)
      (.bind 3 u256Ty (.load (.local 0))
      (.bind 4 u256Ty (.load (.local 1))
      (.bind 6 u256Ty (.scalar prim)
      (.bind 8 (.scalar .unit) (.store (.local 2) (.local 6))
      (.ret (.constant (.scalar .unit)))))))))) }

private def ucmpProgram (cmp : Scalar.Comparison) : Program :=
  { parameters := [(.pointer false false u256Ty), (.pointer false false u256Ty), (.pointer true false u256Ty)],
    returnType := (.scalar .unit),
    body :=
      (.bind 0 (.pointer false false u256Ty) (.argument 0)
      (.bind 1 (.pointer false false u256Ty) (.argument 1)
      (.bind 2 (.pointer true false u256Ty) (.argument 2)
      (.bind 3 u256Ty (.load (.local 0))
      (.bind 4 u256Ty (.load (.local 1))
      (.block 6 u256Ty
      (.bind 7 (.scalar .bool) (.scalar (.comparison cmp (.local 3) (.local 4)))
      (.branch (.local 7)
        (.jump 6 (.constant (.scalar (.int false 256 (1)))))
        (.jump 6 (.constant (.scalar (.int false 256 (0)))))))
      (.bind 12 (.scalar .unit) (.store (.local 2) (.local 6))
      (.ret (.constant (.scalar .unit)))))))))) }

private def scmpProgram (cmp : Scalar.Comparison) : Program :=
  { parameters := [(.pointer false false u256Ty), (.pointer false false u256Ty), (.pointer true false u256Ty)],
    returnType := (.scalar .unit),
    body :=
      (.bind 0 (.pointer false false u256Ty) (.argument 0)
      (.bind 1 (.pointer false false u256Ty) (.argument 1)
      (.bind 2 (.pointer true false u256Ty) (.argument 2)
      (.bind 3 u256Ty (.load (.local 0))
      (.bind 4 u256Ty (.load (.local 1))
      (.block 6 u256Ty
      (.bind 7 (.scalar (.int true 256)) (.scalar (.cast .bitcast (.int true 256) (.local 3)))
      (.bind 8 (.scalar (.int true 256)) (.scalar (.cast .bitcast (.int true 256) (.local 4)))
      (.bind 9 (.scalar .bool) (.scalar (.comparison cmp (.local 7) (.local 8)))
      (.branch (.local 9)
        (.jump 6 (.constant (.scalar (.int false 256 (1)))))
        (.jump 6 (.constant (.scalar (.int false 256 (0)))))))))
      (.bind 14 (.scalar .unit) (.store (.local 2) (.local 6))
      (.ret (.constant (.scalar .unit)))))))))) }

private theorem run_bin_u256_straight (prim : Scalar.Prim) (res : U256)
    (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val res) = .ok after)
    (hprim : ∀ env : Env,
      env 3 = some (u256Val x) → env 4 = some (u256Val y) →
      prim.eval [] (scalarEnv env) = .ok (.int false 256 res.toNat)) :
    (binProgram prim).run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : (binProgram prim).accepts [xPtr, yPtr, outPtr] state = true := by
    simp [Program.accepts, binProgram, hvalid, ht_x, ht_y, ht_out]
  rw [← cleanup_after_store state after outPtr (u256Val res) hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold binProgram; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_y]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)]
  rw [eval_bind_ok (prim_scalar_eval (hprim _ (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) (env_set_self ..))) (u256_val_hasType res)]
  rw [eval_bind_ok (prim_store_eval
    (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
    (ref_local_eval (env_set_self ..) (u256_val_valid res))
    hstore) unit_val_hasType]
  exact eval_ret_ok (ref_const_eval unit_val_valid)

private theorem run_ucmp_u256 (cmp : Scalar.Comparison) (res : U256)
    (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val res) = .ok after)
    (hres : res.toNat = if cmp.eval x.toNat y.toNat then 1 else 0) :
    (ucmpProgram cmp).run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : (ucmpProgram cmp).accepts [xPtr, yPtr, outPtr] state = true := by
    simp [Program.accepts, ucmpProgram, hvalid, ht_x, ht_y, ht_out]
  rw [← cleanup_after_store state after outPtr (u256Val res) hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold ucmpProgram; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_y]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)]
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 xPtr) 1 yPtr) 2 outPtr) 3 (u256Val x)) 4 (u256Val y)
  change Control.Code.eval MemoryAir.semantics _ [xPtr, yPtr, outPtr] env0 state = _
  have hblk : Control.Code.eval MemoryAir.semantics
      (.bind 7 (.scalar .bool) (.scalar (.comparison cmp (.local 3) (.local 4)))
      (.branch (.local 7)
        (.jump 6 (.constant (.scalar (.int false 256 1))))
        (.jump 6 (.constant (.scalar (.int false 256 0))))))
      [xPtr, yPtr, outPtr] env0 state =
      .jumped 6 (u256Val res) (Control.Env.set env0 7 (.scalar (.bool (cmp.eval x.toNat y.toNat)))) state := by
    rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid y))
      rfl)) (bool_val_hasType _)]
    cases hb : cmp.eval x.toNat y.toNat
    · rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      have hr0 : u256Val res = .scalar (.int false 256 0) := by simp [u256Val, hres, hb]
      rw [hr0]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
    · rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      have hr1 : u256Val res = .scalar (.int false 256 1) := by simp [u256Val, hres, hb]
      rw [hr1]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_one_valid))
  rw [eval_block_jump_hit hblk (u256_val_hasType res)]
  rw [eval_bind_ok (prim_store_eval
    (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
    (ref_local_eval (env_set_self ..) (u256_val_valid res))
    hstore) unit_val_hasType]
  exact eval_ret_ok (ref_const_eval unit_val_valid)

private theorem run_scmp_u256 (cmp : Scalar.Comparison) (res : U256)
    (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val res) = .ok after)
    (hres : res.toNat = if cmp.eval (U256.toSigned x) (U256.toSigned y) then 1 else 0) :
    (scmpProgram cmp).run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : (scmpProgram cmp).accepts [xPtr, yPtr, outPtr] state = true := by
    simp [Program.accepts, scmpProgram, hvalid, ht_x, ht_y, ht_out]
  rw [← cleanup_after_store state after outPtr (u256Val res) hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold scmpProgram; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_y]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)]
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 xPtr) 1 yPtr) 2 outPtr) 3 (u256Val x)) 4 (u256Val y)
  let env1 : Env := Control.Env.set (Control.Env.set (Control.Env.set env0 7 (.scalar (.int true 256 (U256.toSigned x)))) 8 (.scalar (.int true 256 (U256.toSigned y)))) 9 (.scalar (.bool (cmp.eval (U256.toSigned x) (U256.toSigned y))))
  change Control.Code.eval MemoryAir.semantics _ [xPtr, yPtr, outPtr] env0 state = _
  have hblk : Control.Code.eval MemoryAir.semantics
      (.bind 7 (.scalar (.int true 256)) (.scalar (.cast .bitcast (.int true 256) (.local 3)))
      (.bind 8 (.scalar (.int true 256)) (.scalar (.cast .bitcast (.int true 256) (.local 4)))
      (.bind 9 (.scalar .bool) (.scalar (.comparison cmp (.local 7) (.local 8)))
      (.branch (.local 9)
        (.jump 6 (.constant (.scalar (.int false 256 1))))
        (.jump 6 (.constant (.scalar (.int false 256 0))))))))
      [xPtr, yPtr, outPtr] env0 state =
      .jumped 6 (u256Val res) env1 state := by
    rw [eval_bind_ok (prim_scalar_eval (scalar_bitcast_s256_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid x)))) (s256_hasType x)]
    rw [eval_bind_ok (prim_scalar_eval (scalar_bitcast_s256_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid y)))) (s256_hasType y)]
    rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (s256_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (s256_valid y))
      rfl)) (bool_val_hasType _)]
    cases hb : cmp.eval (U256.toSigned x) (U256.toSigned y)
    · rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      have hr0 : u256Val res = .scalar (.int false 256 0) := by simp [u256Val, hres, hb]
      simp only [env1, hb, hr0]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
    · rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      have hr1 : u256Val res = .scalar (.int false 256 1) := by simp [u256Val, hres, hb]
      simp only [env1, hb, hr1]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_one_valid))
  rw [eval_block_jump_hit hblk (u256_val_hasType res)]
  rw [eval_bind_ok (prim_store_eval
    (ref_local_eval (by simp only [env1, env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
    (ref_local_eval (env_set_self ..) (u256_val_valid res))
    hstore) unit_val_hasType]
  exact eval_ret_ok (ref_const_eval unit_val_valid)

/-! ## 1. Straight-Line Binary Ops: ADD, MUL, SUB, AND, OR, XOR -/

theorem evm_add_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.add x y)) = .ok after) :
    Generated.fn_evm_add.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_bin_u256_straight _ _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    fun _ hx hy => scalar_arith_eval
      (scalar_ref_local_eval (scalarEnv_of_env hx) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env hy) (u256_scalar_valid y))
      (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_add_int_mod]; rfl)

theorem evm_mul_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.mul x y)) = .ok after) :
    Generated.fn_evm_mul.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_bin_u256_straight _ _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    fun _ hx hy => scalar_arith_eval
      (scalar_ref_local_eval (scalarEnv_of_env hx) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env hy) (u256_scalar_valid y))
      (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_mul_int_mod]; rfl)

theorem evm_sub_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.sub x y)) = .ok after) :
    Generated.fn_evm_sub.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_bin_u256_straight _ _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    fun _ hx hy => scalar_arith_eval
      (scalar_ref_local_eval (scalarEnv_of_env hx) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env hy) (u256_scalar_valid y))
      (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod]; rfl)

theorem evm_and_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.bitwiseAnd x y)) = .ok after) :
    Generated.fn_evm_and.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_bin_u256_straight _ _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    fun _ hx hy => scalar_bitAnd256_bv_eval
      (scalar_ref_local_eval (scalarEnv_of_env hx) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env hy) (u256_scalar_valid y))

theorem evm_or_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.bitwiseOr x y)) = .ok after) :
    Generated.fn_evm_or.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_bin_u256_straight _ _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    fun _ hx hy => scalar_bitOr256_eval
      (scalar_ref_local_eval (scalarEnv_of_env hx) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env hy) (u256_scalar_valid y))

theorem evm_xor_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.bitwiseXor x y)) = .ok after) :
    Generated.fn_evm_xor.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_bin_u256_straight _ _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    fun _ hx hy => scalar_bitXor256_eval
      (scalar_ref_local_eval (scalarEnv_of_env hx) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env hy) (u256_scalar_valid y))

/-! ## 2. Comparison & Unary Ops: LT, GT, SLT, SGT, EQ, ISZERO, NOT -/

theorem evm_lt_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.lessThan x y)) = .ok after) :
    Generated.fn_evm_lt.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_ucmp_u256 .lt _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    (by unfold EthLib.Execution.Evm.lessThan Scalar.Comparison.eval; split <;> simp_all)

theorem evm_gt_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.greaterThan x y)) = .ok after) :
    Generated.fn_evm_gt.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_ucmp_u256 .gt _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    (by unfold EthLib.Execution.Evm.greaterThan Scalar.Comparison.eval; split <;> simp_all)

theorem evm_eq_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.equal x y)) = .ok after) :
    Generated.fn_evm_eq.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_ucmp_u256 .eq _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    (by
      have heq : (x = y) ↔ (x.toNat : Int) = (y.toNat : Int) :=
        ⟨fun h => by subst h; rfl, fun h => BitVec.eq_of_toNat_eq (by omega)⟩
      unfold EthLib.Execution.Evm.equal Scalar.Comparison.eval
      split <;> simp_all)

theorem evm_slt_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.signedLessThan x y)) = .ok after) :
    Generated.fn_evm_slt.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_scmp_u256 .lt _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    (by unfold EthLib.Execution.Evm.signedLessThan Scalar.Comparison.eval; split <;> simp_all)

theorem evm_sgt_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.signedGreaterThan x y)) = .ok after) :
    Generated.fn_evm_sgt.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) :=
  run_scmp_u256 .gt _ state after xPtr yPtr outPtr x y hvalid ht_x ht_y ht_out hl_x hl_y hstore
    (by unfold EthLib.Execution.Evm.signedGreaterThan Scalar.Comparison.eval; split <;> simp_all)

theorem evm_iszero_eq_ethlib (state after : State) (xPtr outPtr : Value) (x : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.isZero x)) = .ok after) :
    Generated.fn_evm_iszero.run [xPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_iszero.accepts [xPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_iszero, hvalid, ht_x, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_iszero; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 xPtr) 1 outPtr) 2 (u256Val x)
  change Control.Code.eval MemoryAir.semantics _ [xPtr, outPtr] env0 state = _
  have hblk : Control.Code.eval MemoryAir.semantics
      (.bind 5 (.scalar .bool) (.scalar (.comparison .eq (.local 2) (.constant (.int false 256 0))))
      (.branch (.local 5)
        (.jump 4 (.constant (.scalar (.int false 256 1))))
        (.jump 4 (.constant (.scalar (.int false 256 0))))))
      [xPtr, outPtr] env0 state =
      .jumped 4 (u256Val (EthLib.Execution.Evm.isZero x))
        (Control.Env.set env0 5 (.scalar (.bool (Scalar.Comparison.eq.eval x.toNat 0)))) state := by
    rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid x))
      (scalar_ref_const_eval u256_zero_valid) rfl)) (bool_val_hasType _)]
    by_cases hx0 : x = 0
    · have hx0n : x.toNat = 0 := by rw [hx0]; rfl
      have htrue : Scalar.Comparison.eq.eval x.toNat 0 = true := by simp [Scalar.Comparison.eval, hx0n]
      rw [htrue, eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      have ho : u256Val (EthLib.Execution.Evm.isZero x) = .scalar (.int false 256 1) := by
        simp [EthLib.Execution.Evm.isZero, hx0, u256Val]
      rw [ho]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_one_valid))
    · have hne : (x.toNat : Int) ≠ 0 := fun h => hx0 (BitVec.eq_of_toNat_eq (Int.ofNat.inj h))
      have hfalse : Scalar.Comparison.eq.eval x.toNat 0 = false := by
        simp only [Scalar.Comparison.eval, decide_eq_false_iff_not]; exact hne
      rw [hfalse, eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      have hz : u256Val (EthLib.Execution.Evm.isZero x) = .scalar (.int false 256 0) := by
        rw [EthLib.Execution.Evm.isZero, if_neg hx0]; rfl
      rw [hz]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
  rw [eval_block_jump_hit hblk (u256_val_hasType _)]
  rw [eval_bind_ok (prim_store_eval
    (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
    (ref_local_eval (env_set_self ..) (u256_val_valid _))
    hstore) unit_val_hasType]
  exact eval_ret_ok (ref_const_eval unit_val_valid)

theorem evm_not_eq_ethlib (state after : State) (xPtr outPtr : Value) (x : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.bitwiseNot x)) = .ok after) :
    Generated.fn_evm_not.run [xPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_not.accepts [xPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_not, hvalid, ht_x, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_not; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  have hnot : (x ^^^ BitVec.allOnes 256) = EthLib.Execution.Evm.bitwiseNot x := by
    rw [BitVec.xor_allOnes]; rfl
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 xPtr) 1 outPtr) 2 (u256Val x)
  change Control.Code.eval MemoryAir.semantics _ [xPtr, outPtr] env0 state = _
  have hxor : (Scalar.Prim.bitXor (.local 2)
      (.constant (.int false 256 115792089237316195423570985008687907853269984665640564039457584007913129639935))).eval [] (scalarEnv env0) =
      .ok (.int false 256 (EthLib.Execution.Evm.bitwiseNot x).toNat) := by
    rw [u256_allOnes_eq]
    have h := scalar_bitXor256_eval (env := scalarEnv env0) (args := [])
      (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid x))
      (scalar_ref_const_eval (u256_scalar_valid (BitVec.allOnes 256)))
    rwa [hnot] at h
  rw [eval_bind_ok (prim_scalar_eval hxor) (u256_val_hasType _)]
  rw [eval_bind_ok (prim_store_eval
    (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
    (ref_local_eval (env_set_self ..) (u256_val_valid _))
    hstore) unit_val_hasType]
  exact eval_ret_ok (ref_const_eval unit_val_valid)

/-! ## 3. Division & Modulo: DIV, MOD -/

theorem evm_div_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.div x y)) = .ok after) :
    Generated.fn_evm_div.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_div.accepts [xPtr, yPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_div, hvalid, ht_x, ht_y, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_div; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_y]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)]
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 xPtr) 1 yPtr) 2 outPtr) 3 (u256Val x)) 4 (u256Val y)
  change Control.Code.eval MemoryAir.semantics _ [xPtr, yPtr, outPtr] env0 state = _
  by_cases hy0 : y = 0
  · have hy0n : y.toNat = 0 := by rw [hy0]; rfl
    have hres : u256Val (EthLib.Execution.Evm.div x y) = .scalar (.int false 256 0) := by
      simp [EthLib.Execution.Evm.div, hy0, u256Val]
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .eq (.local 4) (.constant (.int false 256 0))))
        (.branch (.local 7) (.jump 5 (.constant (.scalar (.int false 256 0)))) (.jump 6 (.constant (.scalar .unit)))))
        [xPtr, yPtr, outPtr] env0 state = .jumped 5 (u256Val (EthLib.Execution.Evm.div x y)) (Control.Env.set env0 7 (.scalar (.bool true))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid y))
        (scalar_ref_const_eval u256_zero_valid) (by simp [Scalar.Comparison.eval, hy0n]))) (bool_val_hasType true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      rw [hres]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
    rw [eval_block_jump_hit (eval_block_jump_miss hb6 (by decide)) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)
  · have hyne : y.toNat ≠ 0 := fun h => hy0 (BitVec.eq_of_toNat_eq h)
    have hdiv : EthLib.Execution.Evm.div x y = BitVec.ofNat 256 (x.toNat / y.toNat) := by
      rw [EthLib.Execution.Evm.div, if_neg hy0]
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .eq (.local 4) (.constant (.int false 256 0))))
        (.branch (.local 7) (.jump 5 (.constant (.scalar (.int false 256 0)))) (.jump 6 (.constant (.scalar .unit)))))
        [xPtr, yPtr, outPtr] env0 state = .jumped 6 (.scalar .unit) (Control.Env.set env0 7 (.scalar (.bool false))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid y))
        (scalar_ref_const_eval u256_zero_valid) (show Scalar.Comparison.eq.eval y.toNat 0 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    rw [eval_block_jump_hit (by
      rw [eval_block_jump_hit hb6 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_divU256_eval hyne
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid x))
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) (u256_scalar_valid y)))) (u256_val_hasType _)]
      rw [← hdiv]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)

theorem u256_mod_sub_eq (x y : U256) (hy : y ≠ 0) :
    x - BitVec.ofNat 256 (x.toNat / y.toNat) * y = EthLib.Execution.Evm.mod x y := by
  have hyne : y.toNat ≠ 0 := fun h => hy (BitVec.eq_of_toNat_eq h)
  have hdiv_lt : x.toNat / y.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) x.isLt
  have hmul_le : (x.toNat / y.toNat) * y.toNat ≤ x.toNat := Nat.div_mul_le_self x.toNat y.toNat
  have hmul_lt : (x.toNat / y.toNat) * y.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt hmul_le x.isLt
  have hmod_lt : x.toNat % y.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.mod_le _ _) x.isLt
  apply BitVec.eq_of_toNat_eq
  simp only [EthLib.Execution.Evm.mod, hy, ↓reduceIte, BitVec.toNat_sub, BitVec.toNat_mul,
    BitVec.toNat_ofNat, Nat.mod_eq_of_lt hdiv_lt, Nat.mod_eq_of_lt hmul_lt, Nat.mod_eq_of_lt hmod_lt]
  have hdm := Nat.div_add_mod x.toNat y.toNat
  have hcomm : y.toNat * (x.toNat / y.toNat) = (x.toNat / y.toNat) * y.toNat := Nat.mul_comm _ _
  omega

theorem evm_mod_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.mod x y)) = .ok after) :
    Generated.fn_evm_mod.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_mod.accepts [xPtr, yPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_mod, hvalid, ht_x, ht_y, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_mod; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_y]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)]
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 xPtr) 1 yPtr) 2 outPtr) 3 (u256Val x)) 4 (u256Val y)
  change Control.Code.eval MemoryAir.semantics _ [xPtr, yPtr, outPtr] env0 state = _
  by_cases hy0 : y = 0
  · have hy0n : y.toNat = 0 := by rw [hy0]; rfl
    have hres : u256Val (EthLib.Execution.Evm.mod x y) = .scalar (.int false 256 0) := by
      simp [EthLib.Execution.Evm.mod, hy0, u256Val]
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .eq (.local 4) (.constant (.int false 256 0))))
        (.branch (.local 7) (.jump 5 (.constant (.scalar (.int false 256 0)))) (.jump 6 (.constant (.scalar .unit)))))
        [xPtr, yPtr, outPtr] env0 state = .jumped 5 (u256Val (EthLib.Execution.Evm.mod x y)) (Control.Env.set env0 7 (.scalar (.bool true))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid y))
        (scalar_ref_const_eval u256_zero_valid) (by simp [Scalar.Comparison.eval, hy0n]))) (bool_val_hasType true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      rw [hres]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
    rw [eval_block_jump_hit (eval_block_jump_miss hb6 (by decide)) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)
  · have hyne : y.toNat ≠ 0 := fun h => hy0 (BitVec.eq_of_toNat_eq h)
    let q : U256 := BitVec.ofNat 256 (x.toNat / y.toNat)
    have hrem : x - q * y = EthLib.Execution.Evm.mod x y := u256_mod_sub_eq x y hy0
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .eq (.local 4) (.constant (.int false 256 0))))
        (.branch (.local 7) (.jump 5 (.constant (.scalar (.int false 256 0)))) (.jump 6 (.constant (.scalar .unit)))))
        [xPtr, yPtr, outPtr] env0 state = .jumped 6 (.scalar .unit) (Control.Env.set env0 7 (.scalar (.bool false))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid y))
        (scalar_ref_const_eval u256_zero_valid) (show Scalar.Comparison.eq.eval y.toNat 0 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    rw [eval_block_jump_hit (by
      rw [eval_block_jump_hit hb6 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_divU256_eval hyne
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid x))
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) (u256_scalar_valid y)))) (u256_val_hasType q)]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid q))
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) (u256_scalar_valid y))
        (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_mul_int_mod]))) (u256_val_hasType (q * y))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid x))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (q * y)))
        (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, hrem]))) (u256_val_hasType _)]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)

/-! ## 4. Bitwise Shifts & Byte Extraction: BYTE, SHL, SHR -/

theorem evm_byte_eq_ethlib (state after : State) (iPtr vPtr outPtr : Value) (idx val : U256)
    (hvalid : state.valid = true)
    (ht_i : iPtr.hasType (.pointer false false u256Ty) = true)
    (ht_v : vPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_i : Memory.load state iPtr = .ok (u256Val idx))
    (hl_v : Memory.load state vPtr = .ok (u256Val val))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.getByte idx val)) = .ok after) :
    Generated.fn_evm_byte.run [iPtr, vPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_byte.accepts [iPtr, vPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_byte, hvalid, ht_i, ht_v, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_byte; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_i]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_v]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_i)) hl_i) (u256_val_hasType idx)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_v)) hl_v) (u256_val_hasType val)]
  have hv32 : (Scalar.Value.int false 256 32).valid = true := Scalar.unsigned_nat_valid 32 256 (by omega)
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 iPtr) 1 vPtr) 2 outPtr) 3 (u256Val idx)) 4 (u256Val val)
  change Control.Code.eval MemoryAir.semantics _ [iPtr, vPtr, outPtr] env0 state = _
  by_cases hge : idx.toNat ≥ 32
  · have hres : EthLib.Execution.Evm.getByte idx val = 0 := by simp [EthLib.Execution.Evm.getByte, hge]
    have hb7 : Control.Code.eval MemoryAir.semantics
        (.bind 8 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 32))))
        (.branch (.local 8) (.jump 6 (.constant (.scalar (.int false 256 0)))) (.jump 7 (.constant (.scalar .unit)))))
        [iPtr, vPtr, outPtr] env0 state = .jumped 6 (u256Val (EthLib.Execution.Evm.getByte idx val)) (Control.Env.set env0 8 (.scalar (.bool true))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid idx))
        (scalar_ref_const_eval hv32) (show Scalar.Comparison.ge.eval idx.toNat 32 = true by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      rw [hres]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
    rw [eval_block_jump_hit (eval_block_jump_miss hb7 (by decide)) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)
  · have hlt32 : idx.toNat < 32 := by omega
    have hres : EthLib.Execution.Evm.getByte idx val = (val >>> ((31 - idx.toNat) * 8)) &&& 0xff := by
      simp [EthLib.Execution.Evm.getByte, show ¬(idx.toNat ≥ 32) by omega]
    have hv_idx8 : (Scalar.Value.int false 8 idx.toNat).valid = true := Scalar.unsigned_nat_valid idx.toNat 8 (by omega)
    have hv_31 : (Scalar.Value.int false 8 31).valid = true := Scalar.unsigned_nat_valid 31 8 (by omega)
    have hv_8 : (Scalar.Value.int false 8 8).valid = true := Scalar.unsigned_nat_valid 8 8 (by omega)
    have hv_sub : (Scalar.Value.int false 8 ↑(31 - idx.toNat)).valid = true := Scalar.unsigned_nat_valid (31 - idx.toNat) 8 (by omega)
    have hv_sh : (Scalar.Value.int false 8 ↑((31 - idx.toNat) * 8)).valid = true := Scalar.unsigned_nat_valid ((31 - idx.toNat) * 8) 8 (by omega)
    have hb7 : Control.Code.eval MemoryAir.semantics
        (.bind 8 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 32))))
        (.branch (.local 8) (.jump 6 (.constant (.scalar (.int false 256 0)))) (.jump 7 (.constant (.scalar .unit)))))
        [iPtr, vPtr, outPtr] env0 state = .jumped 7 (.scalar .unit) (Control.Env.set env0 8 (.scalar (.bool false))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid idx))
        (scalar_ref_const_eval hv32) (show Scalar.Comparison.ge.eval idx.toNat 32 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    rw [eval_block_jump_hit (by
      rw [eval_block_jump_hit hb7 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid idx))
        (integer_unchecked_of_valid hv_idx8))) (mem_scalar_hasType (scalar_hasType_of_valid hv_idx8))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_const_eval hv_31)
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_idx8)
        (by change Scalar.integer false 8 (31 - (idx.toNat : Int)) .unchecked = _
            rw [show (31 : Int) - idx.toNat = ↑(31 - idx.toNat) by omega]
            exact integer_unchecked_of_valid hv_sub))) (mem_scalar_hasType (scalar_hasType_of_valid hv_sub))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_sub)
        (scalar_ref_const_eval hv_8)
        (by change Scalar.integer false 8 (↑(31 - idx.toNat) * 8) .unchecked = _
            rw [show (↑(31 - idx.toNat) : Int) * 8 = ↑((31 - idx.toNat) * 8) by omega]
            exact integer_unchecked_of_valid hv_sh))) (mem_scalar_hasType (scalar_hasType_of_valid hv_sh))]
      let shifted : U256 := val >>> ((31 - idx.toNat) * 8)
      rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_eval ((31 - idx.toNat) * 8)
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) (u256_scalar_valid val))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_sh) (by omega))) (u256_val_hasType shifted)]
      rw [eval_bind_ok (prim_scalar_eval (scalar_bitAnd256_255_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid shifted)))) (u256_val_hasType _)]
      rw [← hres]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)

theorem evm_shl_eq_ethlib (state after : State) (sPtr vPtr outPtr : Value) (shift val : U256)
    (hvalid : state.valid = true)
    (ht_s : sPtr.hasType (.pointer false false u256Ty) = true)
    (ht_v : vPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_s : Memory.load state sPtr = .ok (u256Val shift))
    (hl_v : Memory.load state vPtr = .ok (u256Val val))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.bitwiseShl shift val)) = .ok after) :
    Generated.fn_evm_shl.run [sPtr, vPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_shl.accepts [sPtr, vPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_shl, hvalid, ht_s, ht_v, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_shl; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_s]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_v]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_s)) hl_s) (u256_val_hasType shift)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_v)) hl_v) (u256_val_hasType val)]
  have hv256 : (Scalar.Value.int false 256 256).valid = true := Scalar.unsigned_nat_valid 256 256 (by omega)
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 sPtr) 1 vPtr) 2 outPtr) 3 (u256Val shift)) 4 (u256Val val)
  change Control.Code.eval MemoryAir.semantics _ [sPtr, vPtr, outPtr] env0 state = _
  by_cases hge : shift.toNat ≥ 256
  · have hres : EthLib.Execution.Evm.bitwiseShl shift val = 0 := by
      simp [EthLib.Execution.Evm.bitwiseShl, show ¬(shift.toNat < 256) by omega]
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 256))))
        (.branch (.local 7) (.jump 5 (.constant (.scalar (.int false 256 0)))) (.jump 6 (.constant (.scalar .unit)))))
        [sPtr, vPtr, outPtr] env0 state = .jumped 5 (u256Val (EthLib.Execution.Evm.bitwiseShl shift val)) (Control.Env.set env0 7 (.scalar (.bool true))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid shift))
        (scalar_ref_const_eval hv256) (show Scalar.Comparison.ge.eval shift.toNat 256 = true by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      rw [hres]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
    rw [eval_block_jump_hit (eval_block_jump_miss hb6 (by decide)) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)
  · have hlt : shift.toNat < 256 := by omega
    have hres : EthLib.Execution.Evm.bitwiseShl shift val = val <<< shift.toNat := by
      simp [EthLib.Execution.Evm.bitwiseShl, hlt]
    have hv_sh : (Scalar.Value.int false 8 shift.toNat).valid = true := Scalar.unsigned_nat_valid shift.toNat 8 hlt
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 256))))
        (.branch (.local 7) (.jump 5 (.constant (.scalar (.int false 256 0)))) (.jump 6 (.constant (.scalar .unit)))))
        [sPtr, vPtr, outPtr] env0 state = .jumped 6 (.scalar .unit) (Control.Env.set env0 7 (.scalar (.bool false))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid shift))
        (scalar_ref_const_eval hv256) (show Scalar.Comparison.ge.eval shift.toNat 256 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    rw [eval_block_jump_hit (by
      rw [eval_block_jump_hit hb6 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid shift))
        (integer_unchecked_of_valid hv_sh))) (mem_scalar_hasType (scalar_hasType_of_valid hv_sh))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_shl256_eval hlt
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) (u256_scalar_valid val))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_sh))) (u256_val_hasType _)]
      rw [← hres]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)

theorem evm_shr_eq_ethlib (state after : State) (sPtr vPtr outPtr : Value) (shift val : U256)
    (hvalid : state.valid = true)
    (ht_s : sPtr.hasType (.pointer false false u256Ty) = true)
    (ht_v : vPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_s : Memory.load state sPtr = .ok (u256Val shift))
    (hl_v : Memory.load state vPtr = .ok (u256Val val))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.bitwiseShr shift val)) = .ok after) :
    Generated.fn_evm_shr.run [sPtr, vPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_shr.accepts [sPtr, vPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_shr, hvalid, ht_s, ht_v, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_shr; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_s]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_v]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_s)) hl_s) (u256_val_hasType shift)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_v)) hl_v) (u256_val_hasType val)]
  have hv256 : (Scalar.Value.int false 256 256).valid = true := Scalar.unsigned_nat_valid 256 256 (by omega)
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 sPtr) 1 vPtr) 2 outPtr) 3 (u256Val shift)) 4 (u256Val val)
  change Control.Code.eval MemoryAir.semantics _ [sPtr, vPtr, outPtr] env0 state = _
  by_cases hge : shift.toNat ≥ 256
  · have hres : EthLib.Execution.Evm.bitwiseShr shift val = 0 := by
      simp [EthLib.Execution.Evm.bitwiseShr, show ¬(shift.toNat < 256) by omega]
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 256))))
        (.branch (.local 7) (.jump 5 (.constant (.scalar (.int false 256 0)))) (.jump 6 (.constant (.scalar .unit)))))
        [sPtr, vPtr, outPtr] env0 state = .jumped 5 (u256Val (EthLib.Execution.Evm.bitwiseShr shift val)) (Control.Env.set env0 7 (.scalar (.bool true))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid shift))
        (scalar_ref_const_eval hv256) (show Scalar.Comparison.ge.eval shift.toNat 256 = true by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      rw [hres]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
    rw [eval_block_jump_hit (eval_block_jump_miss hb6 (by decide)) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)
  · have hlt : shift.toNat < 256 := by omega
    have hres : EthLib.Execution.Evm.bitwiseShr shift val = val >>> shift.toNat := by
      simp [EthLib.Execution.Evm.bitwiseShr, hlt]
    have hv_sh : (Scalar.Value.int false 8 shift.toNat).valid = true := Scalar.unsigned_nat_valid shift.toNat 8 hlt
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 256))))
        (.branch (.local 7) (.jump 5 (.constant (.scalar (.int false 256 0)))) (.jump 6 (.constant (.scalar .unit)))))
        [sPtr, vPtr, outPtr] env0 state = .jumped 6 (.scalar .unit) (Control.Env.set env0 7 (.scalar (.bool false))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid shift))
        (scalar_ref_const_eval hv256) (show Scalar.Comparison.ge.eval shift.toNat 256 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    rw [eval_block_jump_hit (by
      rw [eval_block_jump_hit hb6 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid shift))
        (integer_unchecked_of_valid hv_sh))) (mem_scalar_hasType (scalar_hasType_of_valid hv_sh))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_eval shift.toNat
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) (u256_scalar_valid val))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_sh) hlt)) (u256_val_hasType _)]
      rw [← hres]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)

/-! ## 5. Memory Expansion Gas vs `EthLib.Execution.Evm.memoryGasCost` -/

theorem evm_memory_expansion_cost_eq_ethlib (state : State) (cur next : BitVec 32)
    (hvalid : state.valid = true)
    (hcur : cur.toNat ≤ 0xFFFFFF) (hnext : next.toNat ≤ 0xFFFFFF) :
    Generated.fn_evm_memory_expansion_cost.run
        [.scalar (.int false 32 cur.toNat), .scalar (.int false 32 next.toNat)] state =
      (.ok (.scalar (.int false 64
        ((if next.toNat ≤ cur.toNat then 0
          else EthLib.Execution.Evm.memoryGasCost next.toNat - EthLib.Execution.Evm.memoryGasCost cur.toNat : Nat) : Int))), state) := by
  have hv_cur32 : (Scalar.Value.int false 32 cur.toNat).valid = true := Scalar.unsigned_nat_valid cur.toNat 32 cur.isLt
  have hv_next32 : (Scalar.Value.int false 32 next.toNat).valid = true := Scalar.unsigned_nat_valid next.toNat 32 next.isLt
  have ht_cur : (Memory.Value.scalar (.int false 32 cur.toNat)).hasType (.scalar (.int false 32)) = true :=
    mem_scalar_hasType (scalar_hasType_of_valid hv_cur32)
  have ht_next : (Memory.Value.scalar (.int false 32 next.toNat)).hasType (.scalar (.int false 32)) = true :=
    mem_scalar_hasType (scalar_hasType_of_valid hv_next32)
  have hacc : Generated.fn_evm_memory_expansion_cost.accepts
      [.scalar (.int false 32 cur.toNat), .scalar (.int false 32 next.toNat)] state = true := by
    simp [Program.accepts, Generated.fn_evm_memory_expansion_cost, hvalid, ht_cur, ht_next]
  suffices hrun : Generated.fn_evm_memory_expansion_cost.run
      [.scalar (.int false 32 cur.toNat), .scalar (.int false 32 next.toNat)] state =
      (.ok (.scalar (.int false 64
        ((if next.toNat ≤ cur.toNat then 0
          else EthLib.Execution.Evm.memoryGasCost next.toNat - EthLib.Execution.Evm.memoryGasCost cur.toNat : Nat) : Int))),
       Memory.cleanup state.nextId state) by
    rwa [cleanup_same_nextId state hvalid] at hrun
  have hwc : ∀ n : Nat, (n + 31) >>> 5 = EthLib.Execution.Evm.wordCount n := by
    intro n; rw [Nat.shiftRight_eq_div_pow]
    unfold EthLib.Execution.Evm.wordCount EthLib.Execution.Evm.ceil32 EthLib.Execution.Evm.WORD_BYTES
    split <;> omega
  have hcost_def : ∀ n : Nat,
      3 * EthLib.Execution.Evm.wordCount n + (EthLib.Execution.Evm.wordCount n * EthLib.Execution.Evm.wordCount n) >>> 9 =
        EthLib.Execution.Evm.memoryGasCost n := by
    intro n; rw [Nat.shiftRight_eq_div_pow]
    unfold EthLib.Execution.Evm.memoryGasCost EthLib.Execution.Evm.GasCosts.MEMORY_PER_WORD
    dsimp only; rw [Nat.pow_two]; omega
  have hwc_le : ∀ n : Nat, n ≤ 0xFFFFFF → EthLib.Execution.Evm.wordCount n ≤ 524288 := by
    intro n hn; unfold EthLib.Execution.Evm.wordCount EthLib.Execution.Evm.ceil32 EthLib.Execution.Evm.WORD_BYTES
    split <;> omega
  have hmg_le : ∀ n : Nat, n ≤ 0xFFFFFF → EthLib.Execution.Evm.memoryGasCost n < 2 ^ 64 := by
    intro n hn; rw [← hcost_def n]
    have hw := hwc_le n hn
    have hsq : EthLib.Execution.Evm.wordCount n * EthLib.Execution.Evm.wordCount n ≤ 524288 * 524288 := Nat.mul_le_mul hw hw
    have hdiv : (EthLib.Execution.Evm.wordCount n * EthLib.Execution.Evm.wordCount n) >>> 9 ≤ (524288 * 524288) / 512 := by
      rw [Nat.shiftRight_eq_div_pow]; exact Nat.div_le_div_right hsq
    omega
  have hres_valid : (Scalar.Value.int false 64
      ((if next.toNat ≤ cur.toNat then 0
        else EthLib.Execution.Evm.memoryGasCost next.toNat - EthLib.Execution.Evm.memoryGasCost cur.toNat : Nat) : Int)).valid = true := by
    split
    · exact Scalar.unsigned_nat_valid 0 64 (by omega)
    · have := hmg_le next.toNat hnext; exact Scalar.unsigned_nat_valid _ 64 (by omega)
  refine program_run_ok hacc ?_ (mem_scalar_hasType (scalar_hasType_of_valid hres_valid))
  unfold Generated.fn_evm_memory_expansion_cost; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_cur]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_next]
  let args := [Memory.Value.scalar (.int false 32 cur.toNat), Memory.Value.scalar (.int false 32 next.toNat)]
  let env0 : Env := Control.Env.set (Control.Env.set (fun _ => none) 0 (.scalar (.int false 32 cur.toNat))) 1 (.scalar (.int false 32 next.toNat))
  change Control.Code.eval MemoryAir.semantics _ args env0 state = _
  by_cases hle : next.toNat ≤ cur.toNat
  · have hb3 : Control.Code.eval MemoryAir.semantics
        (.bind 4 (.scalar .bool) (.scalar (.comparison .le (.local 1) (.local 0)))
        (.branch (.local 4) (.jump 2 (.constant (.scalar (.int false 64 0)))) (.jump 3 (.constant (.scalar .unit)))))
        args env0 state = .jumped 2 (.scalar (.int false 64 0)) (Control.Env.set env0 4 (.scalar (.bool true))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) hv_next32)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) hv_cur32)
        (show Scalar.Comparison.le.eval next.toNat cur.toNat = true by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      exact eval_jump_ok (ref_const_eval (mem_scalar_valid (Scalar.unsigned_nat_valid 0 64 (by omega))))
    rw [eval_block_jump_hit (eval_block_jump_miss hb3 (by decide)) (mem_scalar_hasType (scalar_hasType_of_valid (Scalar.unsigned_nat_valid 0 64 (by omega))))]
    simp only [hle, ↓reduceIte]
    exact eval_ret_ok (ref_local_eval (env_set_self ..) (mem_scalar_valid (Scalar.unsigned_nat_valid 0 64 (by omega))))
  · have hgt : cur.toNat < next.toNat := by omega
    have hw_cur := hwc_le cur.toNat hcur
    have hw_next := hwc_le next.toNat hnext
    have hwc_mono : EthLib.Execution.Evm.wordCount cur.toNat ≤ EthLib.Execution.Evm.wordCount next.toNat := by
      rw [← hwc, ← hwc, Nat.shiftRight_eq_div_pow, Nat.shiftRight_eq_div_pow]; omega
    have hmg_mono : EthLib.Execution.Evm.memoryGasCost cur.toNat ≤ EthLib.Execution.Evm.memoryGasCost next.toNat := by
      rw [← hcost_def cur.toNat, ← hcost_def next.toNat, Nat.shiftRight_eq_div_pow, Nat.shiftRight_eq_div_pow]
      have hsq : EthLib.Execution.Evm.wordCount cur.toNat * EthLib.Execution.Evm.wordCount cur.toNat ≤
                 EthLib.Execution.Evm.wordCount next.toNat * EthLib.Execution.Evm.wordCount next.toNat :=
        Nat.mul_le_mul hwc_mono hwc_mono
      have hdiv := Nat.div_le_div_right (c := 2 ^ 9) hsq
      omega
    have hv_c64 : (Scalar.Value.int false 64 cur.toNat).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hv_c31 : (Scalar.Value.int false 64 ↑(cur.toNat + 31)).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hv_wc : (Scalar.Value.int false 64 ↑(EthLib.Execution.Evm.wordCount cur.toNat)).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hv_3wc : (Scalar.Value.int false 64 ↑(EthLib.Execution.Evm.wordCount cur.toNat * 3)).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hsq_c_le : EthLib.Execution.Evm.wordCount cur.toNat * EthLib.Execution.Evm.wordCount cur.toNat ≤ 524288 * 524288 := Nat.mul_le_mul hw_cur hw_cur
    have hv_sqc : (Scalar.Value.int false 64 ↑(EthLib.Execution.Evm.wordCount cur.toNat * EthLib.Execution.Evm.wordCount cur.toNat)).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hv_qwc : (Scalar.Value.int false 64 ↑((EthLib.Execution.Evm.wordCount cur.toNat * EthLib.Execution.Evm.wordCount cur.toNat) >>> 9)).valid = true :=
      Scalar.unsigned_nat_valid _ 64 (by rw [Nat.shiftRight_eq_div_pow]; omega)
    have hv_mgc : (Scalar.Value.int false 64 ↑(EthLib.Execution.Evm.memoryGasCost cur.toNat)).valid = true :=
      Scalar.unsigned_nat_valid _ 64 (hmg_le cur.toNat hcur)
    have hv_n64 : (Scalar.Value.int false 64 next.toNat).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hv_n31 : (Scalar.Value.int false 64 ↑(next.toNat + 31)).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hv_wn : (Scalar.Value.int false 64 ↑(EthLib.Execution.Evm.wordCount next.toNat)).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hv_3wn : (Scalar.Value.int false 64 ↑(EthLib.Execution.Evm.wordCount next.toNat * 3)).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hsq_n_le : EthLib.Execution.Evm.wordCount next.toNat * EthLib.Execution.Evm.wordCount next.toNat ≤ 524288 * 524288 := Nat.mul_le_mul hw_next hw_next
    have hv_sqn : (Scalar.Value.int false 64 ↑(EthLib.Execution.Evm.wordCount next.toNat * EthLib.Execution.Evm.wordCount next.toNat)).valid = true := Scalar.unsigned_nat_valid _ 64 (by omega)
    have hv_qwn : (Scalar.Value.int false 64 ↑((EthLib.Execution.Evm.wordCount next.toNat * EthLib.Execution.Evm.wordCount next.toNat) >>> 9)).valid = true :=
      Scalar.unsigned_nat_valid _ 64 (by rw [Nat.shiftRight_eq_div_pow]; omega)
    have hv_mgn : (Scalar.Value.int false 64 ↑(EthLib.Execution.Evm.memoryGasCost next.toNat)).valid = true :=
      Scalar.unsigned_nat_valid _ 64 (hmg_le next.toNat hnext)
    have hv_diff : (Scalar.Value.int false 64 ↑(EthLib.Execution.Evm.memoryGasCost next.toNat - EthLib.Execution.Evm.memoryGasCost cur.toNat)).valid = true :=
      Scalar.unsigned_nat_valid _ 64 (by have := hmg_le next.toNat hnext; omega)
    have hv31 : (Scalar.Value.int false 64 31).valid = true := Scalar.unsigned_nat_valid 31 64 (by omega)
    have hv5 : (Scalar.Value.int false 6 5).valid = true := Scalar.unsigned_nat_valid 5 6 (by omega)
    have hv3 : (Scalar.Value.int false 64 3).valid = true := Scalar.unsigned_nat_valid 3 64 (by omega)
    have hv9 : (Scalar.Value.int false 6 9).valid = true := Scalar.unsigned_nat_valid 9 6 (by omega)
    have hb3 : Control.Code.eval MemoryAir.semantics
        (.bind 4 (.scalar .bool) (.scalar (.comparison .le (.local 1) (.local 0)))
        (.branch (.local 4) (.jump 2 (.constant (.scalar (.int false 64 0)))) (.jump 3 (.constant (.scalar .unit)))))
        args env0 state = .jumped 3 (.scalar .unit) (Control.Env.set env0 4 (.scalar (.bool false))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) hv_next32)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) hv_cur32)
        (show Scalar.Comparison.le.eval next.toNat cur.toNat = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    rw [eval_block_jump_hit (by
      rw [eval_block_jump_hit hb3 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) hv_cur32)
        (integer_unchecked_of_valid hv_c64))) (mem_scalar_hasType (scalar_hasType_of_valid hv_c64))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_c64)
        (scalar_ref_const_eval hv31)
        (by change Scalar.integer false 64 ((cur.toNat : Int) + 31) .unchecked = _; rw [show (cur.toNat : Int) + 31 = ↑(cur.toNat + 31) by omega]; exact integer_unchecked_of_valid hv_c31))) (mem_scalar_hasType (scalar_hasType_of_valid hv_c31))]
      rw [eval_bind_ok (prim_scalar_eval (by
        rw [← hwc cur.toNat]
        exact Scalar.shiftRight_eval (.local 10) (.constant (.int false 6 5)) [] _ (cur.toNat + 31) 5 64
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_c31) (scalar_ref_const_eval hv5) (by omega))) (mem_scalar_hasType (scalar_hasType_of_valid hv_wc))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_wc)
        (scalar_ref_const_eval hv3)
        (by change Scalar.integer false 64 (↑(EthLib.Execution.Evm.wordCount cur.toNat) * 3) .unchecked = _
            rw [show (↑(EthLib.Execution.Evm.wordCount cur.toNat) : Int) * 3 = ↑(EthLib.Execution.Evm.wordCount cur.toNat * 3) by omega]
            exact integer_unchecked_of_valid hv_3wc))) (mem_scalar_hasType (scalar_hasType_of_valid hv_3wc))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) hv_wc)
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) hv_wc)
        (by change Scalar.integer false 64 (↑(EthLib.Execution.Evm.wordCount cur.toNat) * ↑(EthLib.Execution.Evm.wordCount cur.toNat)) .unchecked = _
            rw [← Int.natCast_mul]; exact integer_unchecked_of_valid hv_sqc))) (mem_scalar_hasType (scalar_hasType_of_valid hv_sqc))]
      rw [eval_bind_ok (prim_scalar_eval (Scalar.shiftRight_eval (.local 15) (.constant (.int false 6 9)) [] _ _ 9 64
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_sqc) (scalar_ref_const_eval hv9) (by omega))) (mem_scalar_hasType (scalar_hasType_of_valid hv_qwc))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) hv_3wc)
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_qwc)
        (by change Scalar.integer false 64 (↑(EthLib.Execution.Evm.wordCount cur.toNat * 3) + ↑((EthLib.Execution.Evm.wordCount cur.toNat * EthLib.Execution.Evm.wordCount cur.toNat) >>> 9)) .unchecked = _
            rw [show (↑(EthLib.Execution.Evm.wordCount cur.toNat * 3) : Int) + ↑((EthLib.Execution.Evm.wordCount cur.toNat * EthLib.Execution.Evm.wordCount cur.toNat) >>> 9) =
                ↑(EthLib.Execution.Evm.memoryGasCost cur.toNat) by rw [← hcost_def cur.toNat]; omega]
            exact integer_unchecked_of_valid hv_mgc))) (mem_scalar_hasType (scalar_hasType_of_valid hv_mgc))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) hv_next32)
        (integer_unchecked_of_valid hv_n64))) (mem_scalar_hasType (scalar_hasType_of_valid hv_n64))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_n64)
        (scalar_ref_const_eval hv31)
        (by change Scalar.integer false 64 ((next.toNat : Int) + 31) .unchecked = _; rw [show (next.toNat : Int) + 31 = ↑(next.toNat + 31) by omega]; exact integer_unchecked_of_valid hv_n31))) (mem_scalar_hasType (scalar_hasType_of_valid hv_n31))]
      rw [eval_bind_ok (prim_scalar_eval (by
        rw [← hwc next.toNat]
        exact Scalar.shiftRight_eval (.local 21) (.constant (.int false 6 5)) [] _ (next.toNat + 31) 5 64
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_n31) (scalar_ref_const_eval hv5) (by omega))) (mem_scalar_hasType (scalar_hasType_of_valid hv_wn))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_wn)
        (scalar_ref_const_eval hv3)
        (by change Scalar.integer false 64 (↑(EthLib.Execution.Evm.wordCount next.toNat) * 3) .unchecked = _
            rw [show (↑(EthLib.Execution.Evm.wordCount next.toNat) : Int) * 3 = ↑(EthLib.Execution.Evm.wordCount next.toNat * 3) by omega]
            exact integer_unchecked_of_valid hv_3wn))) (mem_scalar_hasType (scalar_hasType_of_valid hv_3wn))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) hv_wn)
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) hv_wn)
        (by change Scalar.integer false 64 (↑(EthLib.Execution.Evm.wordCount next.toNat) * ↑(EthLib.Execution.Evm.wordCount next.toNat)) .unchecked = _
            rw [← Int.natCast_mul]; exact integer_unchecked_of_valid hv_sqn))) (mem_scalar_hasType (scalar_hasType_of_valid hv_sqn))]
      rw [eval_bind_ok (prim_scalar_eval (Scalar.shiftRight_eval (.local 26) (.constant (.int false 6 9)) [] _ _ 9 64
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_sqn) (scalar_ref_const_eval hv9) (by omega))) (mem_scalar_hasType (scalar_hasType_of_valid hv_qwn))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) hv_3wn)
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_qwn)
        (by change Scalar.integer false 64 (↑(EthLib.Execution.Evm.wordCount next.toNat * 3) + ↑((EthLib.Execution.Evm.wordCount next.toNat * EthLib.Execution.Evm.wordCount next.toNat) >>> 9)) .unchecked = _
            rw [show (↑(EthLib.Execution.Evm.wordCount next.toNat * 3) : Int) + ↑((EthLib.Execution.Evm.wordCount next.toNat * EthLib.Execution.Evm.wordCount next.toNat) >>> 9) =
                ↑(EthLib.Execution.Evm.memoryGasCost next.toNat) by rw [← hcost_def next.toNat]; omega]
            exact integer_unchecked_of_valid hv_mgn))) (mem_scalar_hasType (scalar_hasType_of_valid hv_mgn))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_mgn)
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) hv_mgc)
        (by change Scalar.integer false 64 (↑(EthLib.Execution.Evm.memoryGasCost next.toNat) - ↑(EthLib.Execution.Evm.memoryGasCost cur.toNat)) .unchecked = _
            rw [show (↑(EthLib.Execution.Evm.memoryGasCost next.toNat) : Int) - ↑(EthLib.Execution.Evm.memoryGasCost cur.toNat) =
                ↑(EthLib.Execution.Evm.memoryGasCost next.toNat - EthLib.Execution.Evm.memoryGasCost cur.toNat) by omega]
            exact integer_unchecked_of_valid hv_diff))) (mem_scalar_hasType (scalar_hasType_of_valid hv_diff))]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (mem_scalar_valid hv_diff))) (mem_scalar_hasType (scalar_hasType_of_valid hv_diff))]
    simp only [hle, ↓reduceIte]
    exact eval_ret_ok (ref_local_eval (env_set_self ..) (mem_scalar_valid hv_diff))

end GuillotineEthLib.WordOps
