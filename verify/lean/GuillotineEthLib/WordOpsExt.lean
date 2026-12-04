/-
  GuillotineEthLib.WordOpsExt

  Direct Zig 0.17.1 AIR -> `ethereum/EthLib` equivalence proofs for the remaining
  signed, modular, sign-extension, and arithmetic-shift EVM word kernels in
  `src/core/verified_evm_ops.zig` (`SDIV`, `SMOD`, `ADDMOD`, `SIGNEXTEND`, `SAR`).

  Zero `sorry`, zero custom axioms (checked via `#audit_proof` in `GuillotineEthLib.lean`).
-/
import GuillotineZean.EvmWordOps.Generated
import GuillotineZean.MemoryHelpers
import GuillotineEthLib.CoreOps
import GuillotineEthLib.WordOps
import EthLib.Execution.Evm.Instructions.Arithmetic
import EthLib.Execution.Evm.Instructions.Bitwise

namespace GuillotineEthLib.WordOpsExt

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryAir
open GuillotineZean.MemoryHelpers GuillotineZean.EvmWordOps
open GuillotineEthLib.CoreOps GuillotineEthLib.WordOps
open EthLib.Base (U256)
open EthLib.Execution.Evm

set_option maxHeartbeats 1200000

private theorem scalar_boolNot_eval {operand : MemoryAir.Ref} {args : List Memory.Value}
    {env : Env} {state : State} {b : Bool}
    (ho : operand.eval env = .ok (.scalar (.bool b))) :
    (MemoryAir.Prim.booleanNot operand).eval args env state = (.ok (.scalar (.bool (!b))), state) := by
  simp [MemoryAir.Prim.eval, MemoryAir.Prim.transition, MemoryAir.booleanNot, ho, bind, Except.bind]

theorem bv256_zero_sub_int_mod (a : U256) :
    ((0 : Int) - a.toNat) % (2 : Int) ^ 256 = ↑(0 - a).toNat := by
  simpa using bv256_sub_int_mod 0 a

theorem u256_allOnes_valid :
    (Scalar.Value.int false 256
      (115792089237316195423570985008687907853269984665640564039457584007913129639935 : Int)).valid = true := by
  rw [u256_allOnes_eq]; exact u256_scalar_valid (BitVec.allOnes 256)

/-! ## 1. SDIV and SMOD -/

theorem evm_sdiv_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.sdiv x y)) = .ok after) :
    Generated.fn_evm_sdiv.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_sdiv.accepts [xPtr, yPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_sdiv, hvalid, ht_x, ht_y, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_sdiv; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_y]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)]
  -- abs_x = absTwoComp x
  let sx : U256 := x >>> 255
  let mx : U256 := 0 - sx
  let ax : U256 := GuillotineVerify.Arithmetic.absTwoComp x
  have hax_eq : (x ^^^ mx) - mx = ax := rfl
  rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid x)))) (u256_val_hasType sx)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_const_eval u256_zero_valid)
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid sx))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_zero_sub_int_mod]))) (u256_val_hasType mx)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_bitXor256_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid x))
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid mx)))) (u256_val_hasType (x ^^^ mx))]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (x ^^^ mx)))
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid mx))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, hax_eq]))) (u256_val_hasType ax)]
  -- abs_y = absTwoComp y
  let sy : U256 := y >>> 255
  let my : U256 := 0 - sy
  let ay : U256 := GuillotineVerify.Arithmetic.absTwoComp y
  have hay_eq : (y ^^^ my) - my = ay := rfl
  rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid y)))) (u256_val_hasType sy)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_const_eval u256_zero_valid)
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid sy))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_zero_sub_int_mod]))) (u256_val_hasType my)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_bitXor256_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid y))
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid my)))) (u256_val_hasType (y ^^^ my))]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (y ^^^ my)))
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid my))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, hay_eq]))) (u256_val_hasType ay)]
  -- q = EthLib.Execution.Evm.div ax ay
  let q : U256 := EthLib.Execution.Evm.div ax ay
  let args := [xPtr, yPtr, outPtr]
  let env0 : Env :=
    Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set
    (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set
    (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set
    (Control.Env.set (fun _ => none) 0 xPtr) 1 yPtr) 2 outPtr) 3 (u256Val x)) 4 (u256Val y))
    7 (u256Val sx)) 8 (u256Val mx)) 9 (u256Val (x ^^^ mx))) 10 (u256Val ax))
    13 (u256Val sy)) 14 (u256Val my)) 15 (u256Val (y ^^^ my))) 16 (u256Val ay)
  change Control.Code.eval MemoryAir.semantics _ args env0 state = _
  have hq_blk : ∃ env1 : Env,
      env1 2 = some outPtr ∧ env1 3 = some (u256Val x) ∧ env1 4 = some (u256Val y) ∧
      Control.Code.eval MemoryAir.semantics
        (.block 19 (.scalar .unit)
          (.bind 20 (.scalar .bool) (.scalar (.comparison .eq (.local 16) (.constant (.int false 256 0))))
          (.branch (.local 20) (.jump 18 (.constant (.scalar (.int false 256 0)))) (.jump 19 (.constant (.scalar .unit)))))
          (.bind 24 u256Ty (.scalar (.divideUnsigned (.local 10) (.local 16))) (.jump 18 (.local 24))))
        args env0 state = .jumped 18 (u256Val q) env1 state := by
    by_cases hay0 : ay = 0
    · have hay0n : ay.toNat = 0 := by rw [hay0]; rfl
      have hq0 : u256Val q = .scalar (.int false 256 0) := by simp [q, EthLib.Execution.Evm.div, hay0, u256Val]
      have hb19 : Control.Code.eval MemoryAir.semantics
          (.bind 20 (.scalar .bool) (.scalar (.comparison .eq (.local 16) (.constant (.int false 256 0))))
          (.branch (.local 20) (.jump 18 (.constant (.scalar (.int false 256 0)))) (.jump 19 (.constant (.scalar .unit)))))
          args env0 state = .jumped 18 (u256Val q) (Control.Env.set env0 20 (.scalar (.bool true))) state := by
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid ay))
          (scalar_ref_const_eval u256_zero_valid) (by simp [Scalar.Comparison.eval, hay0n]))) (bool_val_hasType true)]
        rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
        rw [hq0]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
      refine ⟨Control.Env.set env0 20 (.scalar (.bool true)),
        by simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]),
        by simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]),
        by simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]),
        eval_block_jump_miss hb19 (by decide)⟩
    · have hayne : ay.toNat ≠ 0 := fun h => hay0 (BitVec.eq_of_toNat_eq h)
      have hq_def : q = BitVec.ofNat 256 (ax.toNat / ay.toNat) := by
        dsimp only [q]; rw [EthLib.Execution.Evm.div, ite_eq_right_iff]; intro h; exact absurd h hay0
      have hb19 : Control.Code.eval MemoryAir.semantics
          (.bind 20 (.scalar .bool) (.scalar (.comparison .eq (.local 16) (.constant (.int false 256 0))))
          (.branch (.local 20) (.jump 18 (.constant (.scalar (.int false 256 0)))) (.jump 19 (.constant (.scalar .unit)))))
          args env0 state = .jumped 19 (.scalar .unit) (Control.Env.set env0 20 (.scalar (.bool false))) state := by
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid ay))
          (scalar_ref_const_eval u256_zero_valid) (show Scalar.Comparison.eq.eval ay.toNat 0 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
        rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
        exact eval_jump_ok (ref_const_eval unit_val_valid)
      let env1 : Env := Control.Env.set (Control.Env.set (Control.Env.set env0 20 (.scalar (.bool false))) 19 (.scalar .unit)) 24 (u256Val q)
      refine ⟨env1,
        by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]),
        by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]),
        by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
      rw [eval_block_jump_hit hb19 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_divU256_eval hayne
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid ax))
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) (u256_scalar_valid ay)))) (u256_val_hasType _)]
      rw [← hq_def]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid q))
  rcases hq_blk with ⟨env1, he2, he3, he4, hblk⟩
  rw [eval_block_jump_hit hblk (u256_val_hasType q)]
  -- Sign restoration = sdivFromUnsignedQuotient x y q = EthLib.Execution.Evm.sdiv x y
  let f : U256 := sx ^^^ sy
  let m : U256 := 0 - f
  have hfin : (q ^^^ m) - m = EthLib.Execution.Evm.sdiv x y :=
    sdivFromUnsignedQuotient_eq_ethlib_sdiv x y
  rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; exact he3)) (u256_scalar_valid x)))) (u256_val_hasType sx)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he4)) (u256_scalar_valid y)))) (u256_val_hasType sy)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_bitXor256_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid sx))
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid sy)))) (u256_val_hasType f)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_const_eval u256_zero_valid)
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid f))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_zero_sub_int_mod]))) (u256_val_hasType m)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_bitXor256_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid q))
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid m)))) (u256_val_hasType (q ^^^ m))]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (q ^^^ m)))
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid m))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, hfin]))) (u256_val_hasType _)]
  rw [eval_bind_ok (prim_store_eval
    (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he2) (ptr_valid_of_hasType ht_out))
    (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
  exact eval_ret_ok (ref_const_eval unit_val_valid)

theorem evm_smod_eq_ethlib (state after : State) (xPtr yPtr outPtr : Value) (x y : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.smod x y)) = .ok after) :
    Generated.fn_evm_smod.run [xPtr, yPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_smod.accepts [xPtr, yPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_smod, hvalid, ht_x, ht_y, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_smod; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_y]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)]
  let sx : U256 := x >>> 255
  let mx : U256 := 0 - sx
  let ax : U256 := GuillotineVerify.Arithmetic.absTwoComp x
  have hax_eq : (x ^^^ mx) - mx = ax := rfl
  rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid x)))) (u256_val_hasType sx)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_const_eval u256_zero_valid)
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid sx))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_zero_sub_int_mod]))) (u256_val_hasType mx)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_bitXor256_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid x))
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid mx)))) (u256_val_hasType (x ^^^ mx))]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (x ^^^ mx)))
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid mx))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, hax_eq]))) (u256_val_hasType ax)]
  let sy : U256 := y >>> 255
  let my : U256 := 0 - sy
  let ay : U256 := GuillotineVerify.Arithmetic.absTwoComp y
  have hay_eq : (y ^^^ my) - my = ay := rfl
  rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid y)))) (u256_val_hasType sy)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_const_eval u256_zero_valid)
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid sy))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_zero_sub_int_mod]))) (u256_val_hasType my)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_bitXor256_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid y))
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid my)))) (u256_val_hasType (y ^^^ my))]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (y ^^^ my)))
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid my))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, hay_eq]))) (u256_val_hasType ay)]
  let r : U256 := EthLib.Execution.Evm.mod ax ay
  let args := [xPtr, yPtr, outPtr]
  let env0 : Env :=
    Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set
    (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set
    (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set
    (Control.Env.set (fun _ => none) 0 xPtr) 1 yPtr) 2 outPtr) 3 (u256Val x)) 4 (u256Val y))
    7 (u256Val sx)) 8 (u256Val mx)) 9 (u256Val (x ^^^ mx))) 10 (u256Val ax))
    13 (u256Val sy)) 14 (u256Val my)) 15 (u256Val (y ^^^ my))) 16 (u256Val ay)
  change Control.Code.eval MemoryAir.semantics _ args env0 state = _
  have hr_blk : ∃ env1 : Env,
      env1 2 = some outPtr ∧ env1 3 = some (u256Val x) ∧
      Control.Code.eval MemoryAir.semantics
        (.block 19 (.scalar .unit)
          (.bind 20 (.scalar .bool) (.scalar (.comparison .eq (.local 16) (.constant (.int false 256 0))))
          (.branch (.local 20) (.jump 18 (.constant (.scalar (.int false 256 0)))) (.jump 19 (.constant (.scalar .unit)))))
          (.bind 24 u256Ty (.scalar (.divideUnsigned (.local 10) (.local 16)))
          (.bind 25 u256Ty (.scalar (.arithmetic .mul .wrapping (.local 24) (.local 16)))
          (.bind 26 u256Ty (.scalar (.arithmetic .sub .wrapping (.local 10) (.local 25)))
          (.jump 18 (.local 26))))))
        args env0 state = .jumped 18 (u256Val r) env1 state := by
    by_cases hay0 : ay = 0
    · have hay0n : ay.toNat = 0 := by rw [hay0]; rfl
      have hr0 : u256Val r = .scalar (.int false 256 0) := by simp [r, EthLib.Execution.Evm.mod, hay0, u256Val]
      have hb19 : Control.Code.eval MemoryAir.semantics
          (.bind 20 (.scalar .bool) (.scalar (.comparison .eq (.local 16) (.constant (.int false 256 0))))
          (.branch (.local 20) (.jump 18 (.constant (.scalar (.int false 256 0)))) (.jump 19 (.constant (.scalar .unit)))))
          args env0 state = .jumped 18 (u256Val r) (Control.Env.set env0 20 (.scalar (.bool true))) state := by
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid ay))
          (scalar_ref_const_eval u256_zero_valid) (by simp [Scalar.Comparison.eval, hay0n]))) (bool_val_hasType true)]
        rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
        rw [hr0]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
      refine ⟨Control.Env.set env0 20 (.scalar (.bool true)),
        by simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]),
        by simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]),
        eval_block_jump_miss hb19 (by decide)⟩
    · have hayne : ay.toNat ≠ 0 := fun h => hay0 (BitVec.eq_of_toNat_eq h)
      let q : U256 := BitVec.ofNat 256 (ax.toNat / ay.toNat)
      have hrem : ax - q * ay = r := u256_mod_sub_eq ax ay hay0
      have hb19 : Control.Code.eval MemoryAir.semantics
          (.bind 20 (.scalar .bool) (.scalar (.comparison .eq (.local 16) (.constant (.int false 256 0))))
          (.branch (.local 20) (.jump 18 (.constant (.scalar (.int false 256 0)))) (.jump 19 (.constant (.scalar .unit)))))
          args env0 state = .jumped 19 (.scalar .unit) (Control.Env.set env0 20 (.scalar (.bool false))) state := by
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid ay))
          (scalar_ref_const_eval u256_zero_valid) (show Scalar.Comparison.eq.eval ay.toNat 0 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
        rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
        exact eval_jump_ok (ref_const_eval unit_val_valid)
      let env1 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set env0 20 (.scalar (.bool false))) 19 (.scalar .unit)) 24 (u256Val q)) 25 (u256Val (q * ay))) 26 (u256Val r)
      refine ⟨env1,
        by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]),
        by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
      rw [eval_block_jump_hit hb19 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_divU256_eval hayne
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid ax))
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) (u256_scalar_valid ay)))) (u256_val_hasType q)]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid q))
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..)) (u256_scalar_valid ay))
        (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_mul_int_mod]))) (u256_val_hasType (q * ay))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid ax))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (q * ay)))
        (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, hrem]))) (u256_val_hasType r)]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid r))
  rcases hr_blk with ⟨env1, he2, he3, hblk⟩
  rw [eval_block_jump_hit hblk (u256_val_hasType r)]
  have hfin : (r ^^^ mx) - mx = EthLib.Execution.Evm.smod x y :=
    smodFromUnsignedRem_eq_ethlib_smod x y
  rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; exact he3)) (u256_scalar_valid x)))) (u256_val_hasType sx)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_const_eval u256_zero_valid)
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid sx))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_zero_sub_int_mod]))) (u256_val_hasType mx)]
  rw [eval_bind_ok (prim_scalar_eval (scalar_bitXor256_eval
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid r))
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid mx)))) (u256_val_hasType (r ^^^ mx))]
  rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
    (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (r ^^^ mx)))
    (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid mx))
    (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, hfin]))) (u256_val_hasType _)]
  rw [eval_bind_ok (prim_store_eval
    (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact he2) (ptr_valid_of_hasType ht_out))
    (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
  exact eval_ret_ok (ref_const_eval unit_val_valid)

/-! ## 2. ADDMOD (Overflow-Free 256-bit Modular Addition) -/

theorem evm_addmod_eq_ethlib (state after : State) (xPtr yPtr mPtr outPtr : Value) (x y m : U256)
    (hvalid : state.valid = true)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_m : mPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hl_m : Memory.load state mPtr = .ok (u256Val m))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.addmod x y m)) = .ok after) :
    Generated.fn_evm_addmod.run [xPtr, yPtr, mPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_addmod.accepts [xPtr, yPtr, mPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_addmod, hvalid, ht_x, ht_y, ht_m, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_addmod; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_x]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_y]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_m]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)])) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)])) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)])) (ptr_valid_of_hasType ht_m)) hl_m) (u256_val_hasType m)]
  let args := [xPtr, yPtr, mPtr, outPtr]
  let env0 : Env :=
    Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set
    (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 xPtr) 1 yPtr) 2 mPtr) 3 outPtr)
    4 (u256Val x)) 5 (u256Val y)) 6 (u256Val m)
  change Control.Code.eval MemoryAir.semantics _ args env0 state = _
  by_cases hm0 : m = 0
  · have hm0n : m.toNat = 0 := by rw [hm0]; rfl
    have hres0 : u256Val (EthLib.Execution.Evm.addmod x y m) = .scalar (.int false 256 0) := by
      simp [EthLib.Execution.Evm.addmod, hm0, u256Val]
    have hb8 : Control.Code.eval MemoryAir.semantics
        (.bind 9 (.scalar .bool) (.scalar (.comparison .eq (.local 6) (.constant (.int false 256 0))))
        (.branch (.local 9) (.jump 7 (.constant (.scalar (.int false 256 0)))) (.jump 8 (.constant (.scalar .unit)))))
        args env0 state = .jumped 7 (u256Val (EthLib.Execution.Evm.addmod x y m)) (Control.Env.set env0 9 (.scalar (.bool true))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid m))
        (scalar_ref_const_eval u256_zero_valid) (by simp [Scalar.Comparison.eval, hm0n]))) (bool_val_hasType true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      rw [hres0]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
    rw [eval_block_jump_hit (eval_block_jump_miss hb8 (by decide)) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)])) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)
  · have hmne : m.toNat ≠ 0 := fun h => hm0 (BitVec.eq_of_toNat_eq h)
    have hmp : 0 < m.toNat := Nat.pos_of_ne_zero hmne
    let a : U256 := EthLib.Execution.Evm.mod x m
    let b : U256 := EthLib.Execution.Evm.mod y m
    have ha_nat : a.toNat = x.toNat % m.toNat := by
      have hlt : x.toNat % m.toNat < 2 ^ 256 := Nat.lt_of_lt_of_le (Nat.mod_lt _ hmp) (Nat.le_of_lt m.isLt)
      dsimp only [a]; rw [EthLib.Execution.Evm.mod, ite_eq_right_iff.mpr (fun h => absurd h hm0),
        BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt]
    have hb_nat : b.toNat = y.toNat % m.toNat := by
      have hlt : y.toNat % m.toNat < 2 ^ 256 := Nat.lt_of_lt_of_le (Nat.mod_lt _ hmp) (Nat.le_of_lt m.isLt)
      dsimp only [b]; rw [EthLib.Execution.Evm.mod, ite_eq_right_iff.mpr (fun h => absurd h hm0),
        BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt]
    have ha_lt : a.toNat < m.toNat := by rw [ha_nat]; exact Nat.mod_lt _ hmp
    have hb_lt : b.toNat < m.toNat := by rw [hb_nat]; exact Nat.mod_lt _ hmp
    have hdiff_lt : m.toNat - b.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.sub_le _ _) m.isLt
    let diff : U256 := BitVec.ofNat 256 (m.toNat - b.toNat)
    have hdiff_nat : diff.toNat = m.toNat - b.toNat := by
      simp [diff, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hdiff_lt]
    have haddmod_eq : (EthLib.Execution.Evm.addmod x y m).toNat =
        if a.toNat ≥ diff.toNat then a.toNat - diff.toNat else a.toNat + b.toNat := by
      have hm_lt := m.isLt
      have hres_lt : (x.toNat + y.toNat) % m.toNat < 2 ^ 256 :=
        Nat.lt_of_lt_of_le (Nat.mod_lt _ hmp) (Nat.le_of_lt hm_lt)
      simp only [EthLib.Execution.Evm.addmod, hm0, ↓reduceIte, BitVec.toNat_ofNat, Nat.mod_eq_of_lt hres_lt]
      rw [Nat.add_mod, ← ha_nat, ← hb_nat, hdiff_nat]
      by_cases hge : a.toNat ≥ m.toNat - b.toNat
      · simp only [hge, ↓reduceIte]
        have hsum : a.toNat + b.toNat = (a.toNat - (m.toNat - b.toNat)) + m.toNat := by omega
        rw [hsum, Nat.add_mod_right, Nat.mod_eq_of_lt (by omega)]
      · simp only [hge, ↓reduceIte]
        exact Nat.mod_eq_of_lt (by omega)
    have hneq_false : Scalar.Comparison.eq.eval m.toNat 0 = false := by
      simp [Scalar.Comparison.eval]; omega
    have hb8 : Control.Code.eval MemoryAir.semantics
        (.bind 9 (.scalar .bool) (.scalar (.comparison .eq (.local 6) (.constant (.int false 256 0))))
        (.branch (.local 9) (.jump 7 (.constant (.scalar (.int false 256 0)))) (.jump 8 (.constant (.scalar .unit)))))
        args env0 state = .jumped 8 (.scalar .unit) (Control.Env.set env0 9 (.scalar (.bool false))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid m))
        (scalar_ref_const_eval u256_zero_valid) hneq_false)) (bool_val_hasType false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    let env1 : Env := Control.Env.set (Control.Env.set env0 9 (.scalar (.bool false))) 8 (.scalar .unit)
    let qx : U256 := BitVec.ofNat 256 (x.toNat / m.toNat)
    let qy : U256 := BitVec.ofNat 256 (y.toNat / m.toNat)
    have hb13 : Control.Code.eval MemoryAir.semantics
        (.block 14 (.scalar .unit)
          (.bind 15 (.scalar .bool) (.scalar (.comparison .eq (.local 6) (.constant (.int false 256 0))))
          (.branch (.local 15) (.jump 13 (.constant (.scalar (.int false 256 0)))) (.jump 14 (.constant (.scalar .unit)))))
          (.bind 19 u256Ty (.scalar (.divideUnsigned (.local 4) (.local 6)))
          (.bind 20 u256Ty (.scalar (.arithmetic .mul .wrapping (.local 19) (.local 6)))
          (.bind 21 u256Ty (.scalar (.arithmetic .sub .wrapping (.local 4) (.local 20)))
          (.jump 13 (.local 21))))))
        args env1 state =
        .jumped 13 (u256Val a)
          (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set env1 15 (.scalar (.bool false))) 14 (.scalar .unit)) 19 (u256Val qx)) 20 (u256Val (qx * m))) 21 (u256Val a)) state := by
      have hb14 : Control.Code.eval MemoryAir.semantics
          (.bind 15 (.scalar .bool) (.scalar (.comparison .eq (.local 6) (.constant (.int false 256 0))))
          (.branch (.local 15) (.jump 13 (.constant (.scalar (.int false 256 0)))) (.jump 14 (.constant (.scalar .unit)))))
          args env1 state = .jumped 14 (.scalar .unit) (Control.Env.set env1 15 (.scalar (.bool false))) state := by
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid m))
          (scalar_ref_const_eval u256_zero_valid) hneq_false)) (bool_val_hasType false)]
        rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
        exact eval_jump_ok (ref_const_eval unit_val_valid)
      rw [eval_block_jump_hit hb14 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_divU256_eval hmne
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid x))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid m)))) (u256_val_hasType qx)]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid qx))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid m))
        (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_mul_int_mod]))) (u256_val_hasType (qx * m))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid x))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (qx * m)))
        (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, u256_mod_sub_eq x m hm0]))) (u256_val_hasType a)]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid a))
    let env2 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set env1 15 (.scalar (.bool false))) 14 (.scalar .unit)) 19 (u256Val qx)) 20 (u256Val (qx * m))) 21 (u256Val a)) 13 (u256Val a)
    have hb23 : Control.Code.eval MemoryAir.semantics
        (.block 24 (.scalar .unit)
          (.bind 25 (.scalar .bool) (.scalar (.comparison .eq (.local 6) (.constant (.int false 256 0))))
          (.branch (.local 25) (.jump 23 (.constant (.scalar (.int false 256 0)))) (.jump 24 (.constant (.scalar .unit)))))
          (.bind 29 u256Ty (.scalar (.divideUnsigned (.local 5) (.local 6)))
          (.bind 30 u256Ty (.scalar (.arithmetic .mul .wrapping (.local 29) (.local 6)))
          (.bind 31 u256Ty (.scalar (.arithmetic .sub .wrapping (.local 5) (.local 30)))
          (.jump 23 (.local 31))))))
        args env2 state =
        .jumped 23 (u256Val b)
          (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set env2 25 (.scalar (.bool false))) 24 (.scalar .unit)) 29 (u256Val qy)) 30 (u256Val (qy * m))) 31 (u256Val b)) state := by
      have hb24 : Control.Code.eval MemoryAir.semantics
          (.bind 25 (.scalar .bool) (.scalar (.comparison .eq (.local 6) (.constant (.int false 256 0))))
          (.branch (.local 25) (.jump 23 (.constant (.scalar (.int false 256 0)))) (.jump 24 (.constant (.scalar .unit)))))
          args env2 state = .jumped 24 (.scalar .unit) (Control.Env.set env2 25 (.scalar (.bool false))) state := by
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid m))
          (scalar_ref_const_eval u256_zero_valid) hneq_false)) (bool_val_hasType false)]
        rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
        exact eval_jump_ok (ref_const_eval unit_val_valid)
      rw [eval_block_jump_hit hb24 unit_val_hasType]
      rw [eval_bind_ok (prim_scalar_eval (scalar_divU256_eval hmne
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid y))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid m)))) (u256_val_hasType qy)]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid qy))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid m))
        (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_mul_int_mod]))) (u256_val_hasType (qy * m))]
      rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid y))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (qy * m)))
        (by rw [Scalar.Arithmetic.eval, integer_wrapping_uint, bv256_sub_int_mod, u256_mod_sub_eq y m hm0]))) (u256_val_hasType b)]
      exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid b))
    let env3 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set env2 25 (.scalar (.bool false))) 24 (.scalar .unit)) 29 (u256Val qy)) 30 (u256Val (qy * m))) 31 (u256Val b)) 23 (u256Val b)) 34 (u256Val diff)
    have hblk7 : ∃ env4 : Env, env4 3 = some outPtr ∧
        Control.Code.eval MemoryAir.semantics
          (.block 8 (.scalar .unit)
            (.bind 9 (.scalar .bool) (.scalar (.comparison .eq (.local 6) (.constant (.int false 256 0))))
            (.branch (.local 9) (.jump 7 (.constant (.scalar (.int false 256 0)))) (.jump 8 (.constant (.scalar .unit)))))
            (.block 13 u256Ty
              (.block 14 (.scalar .unit)
                (.bind 15 (.scalar .bool) (.scalar (.comparison .eq (.local 6) (.constant (.int false 256 0))))
                (.branch (.local 15) (.jump 13 (.constant (.scalar (.int false 256 0)))) (.jump 14 (.constant (.scalar .unit)))))
                (.bind 19 u256Ty (.scalar (.divideUnsigned (.local 4) (.local 6)))
                (.bind 20 u256Ty (.scalar (.arithmetic .mul .wrapping (.local 19) (.local 6)))
                (.bind 21 u256Ty (.scalar (.arithmetic .sub .wrapping (.local 4) (.local 20)))
                (.jump 13 (.local 21))))))
              (.block 23 u256Ty
                (.block 24 (.scalar .unit)
                  (.bind 25 (.scalar .bool) (.scalar (.comparison .eq (.local 6) (.constant (.int false 256 0))))
                  (.branch (.local 25) (.jump 23 (.constant (.scalar (.int false 256 0)))) (.jump 24 (.constant (.scalar .unit)))))
                  (.bind 29 u256Ty (.scalar (.divideUnsigned (.local 5) (.local 6)))
                  (.bind 30 u256Ty (.scalar (.arithmetic .mul .wrapping (.local 29) (.local 6)))
                  (.bind 31 u256Ty (.scalar (.arithmetic .sub .wrapping (.local 5) (.local 30)))
                  (.jump 23 (.local 31))))))
                (.bind 34 u256Ty (.scalar (.arithmetic .sub .unchecked (.local 6) (.local 23)))
                (.block 35 u256Ty
                  (.bind 36 (.scalar .bool) (.scalar (.comparison .ge (.local 13) (.local 34)))
                  (.branch (.local 36)
                    (.bind 37 u256Ty (.scalar (.arithmetic .sub .unchecked (.local 13) (.local 34))) (.jump 35 (.local 37)))
                    (.bind 39 u256Ty (.scalar (.arithmetic .add .unchecked (.local 13) (.local 23))) (.jump 35 (.local 39)))))
                  (.jump 7 (.local 35)))))))
          args env0 state = .jumped 7 (u256Val (EthLib.Execution.Evm.addmod x y m)) env4 state := by
      by_cases hge : a.toNat ≥ diff.toNat
      · let env4 : Env := Control.Env.set (Control.Env.set (Control.Env.set env3 36 (.scalar (.bool true))) 37 (u256Val (EthLib.Execution.Evm.addmod x y m))) 35 (u256Val (EthLib.Execution.Evm.addmod x y m))
        refine ⟨env4, by simp only [env4, env3, env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
        rw [eval_block_jump_hit hb8 unit_val_hasType]
        change Control.Code.eval MemoryAir.semantics _ args env1 state = _
        rw [eval_block_jump_hit hb13 (u256_val_hasType a)]
        change Control.Code.eval MemoryAir.semantics _ args env2 state = _
        rw [eval_block_jump_hit hb23 (u256_val_hasType b)]
        rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid m))
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid b))
          (by change Scalar.integer false 256 ((m.toNat : Int) - b.toNat) .unchecked = _
              rw [show (m.toNat : Int) - b.toNat = (diff.toNat : Int) by rw [hdiff_nat]; omega]
              exact integer_unchecked_of_valid (u256_scalar_valid diff)))) (u256_val_hasType diff)]
        change Control.Code.eval MemoryAir.semantics _ args env3 state = _
        have hb35 : Control.Code.eval MemoryAir.semantics
            (.bind 36 (.scalar .bool) (.scalar (.comparison .ge (.local 13) (.local 34)))
            (.branch (.local 36)
              (.bind 37 u256Ty (.scalar (.arithmetic .sub .unchecked (.local 13) (.local 34))) (.jump 35 (.local 37)))
              (.bind 39 u256Ty (.scalar (.arithmetic .add .unchecked (.local 13) (.local 23))) (.jump 35 (.local 39)))))
            args env3 state =
            .jumped 35 (u256Val (EthLib.Execution.Evm.addmod x y m))
              (Control.Env.set (Control.Env.set env3 36 (.scalar (.bool true))) 37 (u256Val (EthLib.Execution.Evm.addmod x y m))) state := by
          rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env3, env2]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid a))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env3]; exact env_set_self ..)) (u256_scalar_valid diff))
            (show Scalar.Comparison.ge.eval a.toNat diff.toNat = true by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType true)]
          rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
          rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env3, env2]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid a))
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env3]; exact env_set_self ..)) (u256_scalar_valid diff))
            (by change Scalar.integer false 256 ((a.toNat : Int) - diff.toNat) .unchecked = _
                rw [show (a.toNat : Int) - diff.toNat = ↑(EthLib.Execution.Evm.addmod x y m).toNat by rw [haddmod_eq, if_pos hge]; omega]
                exact integer_unchecked_of_valid (u256_scalar_valid _)))) (u256_val_hasType _)]
          exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
        rw [eval_block_jump_hit hb35 (u256_val_hasType _)]
        exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
      · let env4 : Env := Control.Env.set (Control.Env.set (Control.Env.set env3 36 (.scalar (.bool false))) 39 (u256Val (EthLib.Execution.Evm.addmod x y m))) 35 (u256Val (EthLib.Execution.Evm.addmod x y m))
        refine ⟨env4, by simp only [env4, env3, env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
        rw [eval_block_jump_hit hb8 unit_val_hasType]
        change Control.Code.eval MemoryAir.semantics _ args env1 state = _
        rw [eval_block_jump_hit hb13 (u256_val_hasType a)]
        change Control.Code.eval MemoryAir.semantics _ args env2 state = _
        rw [eval_block_jump_hit hb23 (u256_val_hasType b)]
        rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid m))
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid b))
          (by change Scalar.integer false 256 ((m.toNat : Int) - b.toNat) .unchecked = _
              rw [show (m.toNat : Int) - b.toNat = (diff.toNat : Int) by rw [hdiff_nat]; omega]
              exact integer_unchecked_of_valid (u256_scalar_valid diff)))) (u256_val_hasType diff)]
        change Control.Code.eval MemoryAir.semantics _ args env3 state = _
        have hb35 : Control.Code.eval MemoryAir.semantics
            (.bind 36 (.scalar .bool) (.scalar (.comparison .ge (.local 13) (.local 34)))
            (.branch (.local 36)
              (.bind 37 u256Ty (.scalar (.arithmetic .sub .unchecked (.local 13) (.local 34))) (.jump 35 (.local 37)))
              (.bind 39 u256Ty (.scalar (.arithmetic .add .unchecked (.local 13) (.local 23))) (.jump 35 (.local 39)))))
            args env3 state =
            .jumped 35 (u256Val (EthLib.Execution.Evm.addmod x y m))
              (Control.Env.set (Control.Env.set env3 36 (.scalar (.bool false))) 39 (u256Val (EthLib.Execution.Evm.addmod x y m))) state := by
          rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env3, env2]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid a))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env3]; exact env_set_self ..)) (u256_scalar_valid diff))
            (show Scalar.Comparison.ge.eval a.toNat diff.toNat = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
          rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
          rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env3, env2]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid a))
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env3]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid b))
            (by change Scalar.integer false 256 ((a.toNat : Int) + b.toNat) .unchecked = _
                rw [show (a.toNat : Int) + b.toNat = ↑(EthLib.Execution.Evm.addmod x y m).toNat by rw [haddmod_eq, if_neg hge]; omega]
                exact integer_unchecked_of_valid (u256_scalar_valid _)))) (u256_val_hasType _)]
          exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
        rw [eval_block_jump_hit hb35 (u256_val_hasType _)]
        exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
    rcases hblk7 with ⟨env4, he3, hblk⟩
    rw [eval_block_jump_hit hblk (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; exact he3) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)

/-! ## 3. SIGNEXTEND -/

private theorem nat_testBit_iff_div_mod (n k : Nat) :
    n.testBit k = decide (n / 2 ^ k % 2 = 1) := by
  unfold Nat.testBit
  rw [Nat.shiftRight_eq_div_pow, Nat.and_comm, Nat.and_one_is_mod]
  cases h : n / 2 ^ k % 2
  · rfl
  · rename_i m
    have hlt := Nat.mod_lt (n / 2 ^ k) (by omega : 0 < 2)
    have hm0 : m = 0 := by omega
    subst hm0; rfl

theorem signextend_ge31 (b v : U256) (hge : b.toNat ≥ 31) :
    EthLib.Execution.Evm.signextend b v = v := by
  unfold EthLib.Execution.Evm.signextend
  by_cases hgt : b.toNat > 31
  · simp [hgt]
  · have hb31 : b.toNat = 31 := by omega
    simp only [hgt, ↓reduceIte, hb31]
    have hlt := v.isLt
    have hmod : v.toNat % 2 ^ (8 * (31 + 1)) = v.toNat := Nat.mod_eq_of_lt hlt
    rw [hmod]
    split
    · apply BitVec.eq_of_toNat_eq; simp [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt]
    · apply BitVec.eq_of_toNat_eq
      have hsub : 2 ^ 256 - 2 ^ (8 * (31 + 1)) + v.toNat = v.toNat := by omega
      rw [hsub]; simp [BitVec.toNat_ofNat, Nat.mod_eq_of_lt hlt]

theorem signextend_lt31 (b v : U256) (hlt : b.toNat < 31) :
    let k := b.toNat * 8 + 7
    let signBit : U256 := (1 : U256) <<< k
    let mask : U256 := signBit - 1
    (if (v &&& signBit) ≠ 0 then v ||| (mask ^^^ BitVec.allOnes 256) else v &&& mask) =
      EthLib.Execution.Evm.signextend b v := by
  intro k signBit mask
  have hk_lt : k < 256 := by omega
  have h1_nat : (1 : U256).toNat = 1 := rfl
  have hsb_nat : signBit.toNat = 2 ^ k := by
    simp only [signBit, BitVec.toNat_shiftLeft, h1_nat, Nat.shiftLeft_eq, Nat.one_mul]
    exact Nat.mod_eq_of_lt (Nat.pow_lt_pow_right (by omega) hk_lt)
  have hmask_nat : mask.toNat = 2 ^ k - 1 := by
    have hpow : 1 ≤ 2 ^ k := Nat.one_le_pow k 2 (by omega)
    have hpow_lt : 2 ^ k < 2 ^ 256 := Nat.pow_lt_pow_right (by omega) hk_lt
    simp only [mask, BitVec.toNat_sub, hsb_nat, h1_nat]
    omega
  have hgt : ¬(b.toNat > 31) := by omega
  unfold EthLib.Execution.Evm.signextend
  simp only [hgt, ↓reduceIte]
  have hw : 8 * (b.toNat + 1) = k + 1 := by omega
  rw [hw]
  have hlow_eq : v.toNat % 2 ^ (k + 1) = (v.toNat / 2 ^ k % 2) * 2 ^ k + v.toNat % 2 ^ k := by
    have hpow : 2 ^ (k + 1) = 2 ^ k * 2 := by rw [Nat.pow_succ]
    have h1 := Nat.div_add_mod v.toNat (2 ^ k)
    have h2 := Nat.div_add_mod (v.toNat / 2 ^ k) 2
    have hmod_lt : v.toNat % 2 ^ k < 2 ^ k := Nat.mod_lt _ (Nat.pow_pos (by omega))
    have hmod2 : v.toNat / 2 ^ k % 2 < 2 := Nat.mod_lt _ (by omega)
    have hdecomp : v.toNat = (2 ^ k * 2) * (v.toNat / 2 ^ k / 2) + ((v.toNat / 2 ^ k % 2) * 2 ^ k + v.toNat % 2 ^ k) := by
      have hmul : 2 ^ k * (v.toNat / 2 ^ k) = (2 ^ k * 2) * (v.toNat / 2 ^ k / 2) + (v.toNat / 2 ^ k % 2) * 2 ^ k := by
        calc 2 ^ k * (v.toNat / 2 ^ k)
            = 2 ^ k * (2 * (v.toNat / 2 ^ k / 2) + v.toNat / 2 ^ k % 2) := by rw [h2]
          _ = 2 ^ k * (2 * (v.toNat / 2 ^ k / 2)) + 2 ^ k * (v.toNat / 2 ^ k % 2) := Nat.mul_add ..
          _ = (2 ^ k * 2) * (v.toNat / 2 ^ k / 2) + (v.toNat / 2 ^ k % 2) * 2 ^ k := by rw [Nat.mul_assoc, Nat.mul_comm (2 ^ k) (v.toNat / 2 ^ k % 2)]
      omega
    have hr_lt : (v.toNat / 2 ^ k % 2) * 2 ^ k + v.toNat % 2 ^ k < 2 ^ k * 2 := by
      have : (v.toNat / 2 ^ k % 2) * 2 ^ k ≤ 1 * 2 ^ k := Nat.mul_le_mul_right _ (by omega)
      omega
    conv => lhs; rw [hpow, hdecomp]
    rw [Nat.mul_add_mod, Nat.mod_eq_of_lt hr_lt]
  have hbit_eq : (v &&& signBit ≠ 0) ↔ (v.toNat / 2 ^ k % 2 = 1) := by
    have hand : (v &&& signBit).toNat = (v.toNat / 2 ^ k % 2) * 2 ^ k := by
      rw [BitVec.toNat_and, hsb_nat]
      apply Nat.eq_of_testBit_eq
      intro j
      rw [Nat.testBit_and, Nat.testBit_two_pow]
      by_cases hjk : k = j
      · subst hjk
        rw [nat_testBit_iff_div_mod, nat_testBit_iff_div_mod, Nat.mul_div_cancel _ (Nat.pow_pos (by omega))]
        simp
      · simp only [hjk, decide_false, Bool.and_false]
        rw [nat_testBit_iff_div_mod]
        have hmod2 : v.toNat / 2 ^ k % 2 = 0 ∨ v.toNat / 2 ^ k % 2 = 1 := by
          have := Nat.mod_lt (v.toNat / 2 ^ k) (by omega : 0 < 2); omega
        rcases hmod2 with h0 | h1
        · simp [h0]
        · rw [h1, Nat.one_mul, ← nat_testBit_iff_div_mod, Nat.testBit_two_pow]
          simp [hjk]
    have hpow_pos : 0 < 2 ^ k := Nat.pow_pos (by omega)
    constructor
    · intro hne
      have hne' : (v &&& signBit).toNat ≠ 0 := fun h => hne (BitVec.eq_of_toNat_eq h)
      rw [hand] at hne'
      have hmod2 := Nat.mod_lt (v.toNat / 2 ^ k) (by omega : 0 < 2)
      cases Nat.eq_zero_or_pos (v.toNat / 2 ^ k % 2) with
      | inl h0 => rw [h0, Nat.zero_mul] at hne'; exact absurd rfl hne'
      | inr hp => omega
    · intro h1 h0
      have hz : (v &&& signBit).toNat = 0 := by rw [h0]; rfl
      rw [hand, h1, Nat.one_mul] at hz
      omega
  have hlow_lt_iff : v.toNat % 2 ^ (k + 1) < 2 ^ k ↔ v.toNat / 2 ^ k % 2 = 0 := by
    have hmod_lt : v.toNat % 2 ^ k < 2 ^ k := Nat.mod_lt _ (Nat.pow_pos (by omega))
    have hmod2 := Nat.mod_lt (v.toNat / 2 ^ k) (by omega : 0 < 2)
    rw [hlow_eq]
    have hpow_pos : 0 < 2 ^ k := Nat.pow_pos (by omega)
    constructor <;> intro h
    · cases Nat.eq_zero_or_pos (v.toNat / 2 ^ k % 2) with
      | inl h0 => exact h0
      | inr hp => have h1 : v.toNat / 2 ^ k % 2 = 1 := by omega
                  rw [h1, Nat.one_mul] at h; omega
    · rw [h, Nat.zero_mul, Nat.zero_add]; exact hmod_lt
  by_cases hneg : v &&& signBit ≠ 0
  · have hbit1 : v.toNat / 2 ^ k % 2 = 1 := hbit_eq.mp hneg
    have hnot_lt : ¬(v.toNat % 2 ^ (k + 1) < 2 ^ k) := by rw [hlow_lt_iff]; omega
    rw [if_pos hneg]
    simp only [hnot_lt, ↓reduceIte, Nat.add_sub_cancel]
    apply BitVec.eq_of_getLsbD_eq
    intro i hi
    rw [BitVec.getLsbD_or, BitVec.getLsbD_xor]
    have hall_bit : (BitVec.allOnes 256).getLsbD i = true := by
      rw [← BitVec.testBit_toNat, BitVec.toNat_allOnes, Nat.testBit_two_pow_sub_one]
      simp [hi]
    rw [hall_bit, Bool.xor_true]
    have hmask_bit : mask.getLsbD i = decide (i < k) := by
      rw [← BitVec.testBit_toNat, hmask_nat, Nat.testBit_two_pow_sub_one]
    rw [hmask_bit]
    rw [BitVec.getLsbD_ofNat]
    simp only [hi, decide_true, Bool.true_and]
    by_cases hik : i < k
    · simp only [hik, decide_true, Bool.not_true, Bool.or_false]
      have hdiv : (2 ^ 256 - 2 ^ (k + 1) + v.toNat % 2 ^ (k + 1)) % 2 ^ (k + 1) = v.toNat % 2 ^ (k + 1) := by
        have hdvd : 2 ^ (k + 1) ∣ 2 ^ 256 - 2 ^ (k + 1) := by
          have h1 : 2 ^ 256 = 2 ^ (k + 1) * 2 ^ (256 - (k + 1)) := by rw [← Nat.pow_add]; congr 1; omega
          rw [h1]; exact ⟨2 ^ (256 - (k + 1)) - 1, by rw [Nat.mul_sub_left_distrib, Nat.mul_one]⟩
        rcases hdvd with ⟨q, hq⟩
        rw [hq, Nat.mul_add_mod, Nat.mod_mod]
      have htb1 : (2 ^ 256 - 2 ^ (k + 1) + v.toNat % 2 ^ (k + 1)).testBit i =
          ((2 ^ 256 - 2 ^ (k + 1) + v.toNat % 2 ^ (k + 1)) % 2 ^ (k + 1)).testBit i := by
        rw [Nat.testBit_mod_two_pow]; simp [show i < k + 1 by omega]
      rw [htb1, hdiv, Nat.testBit_mod_two_pow]
      simp [show i < k + 1 by omega, BitVec.getLsbD_eq_getElem hi, BitVec.testBit_toNat]
    · simp only [hik, decide_false, Bool.not_false, Bool.or_true]
      by_cases hiek : i = k
      · subst hiek
        have hdvd : 2 ^ (k + 1) ∣ 2 ^ 256 - 2 ^ (k + 1) := by
          have h1 : 2 ^ 256 = 2 ^ (k + 1) * 2 ^ (256 - (k + 1)) := by rw [← Nat.pow_add]; congr 1; omega
          rw [h1]; exact ⟨2 ^ (256 - (k + 1)) - 1, by rw [Nat.mul_sub_left_distrib, Nat.mul_one]⟩
        rcases hdvd with ⟨q, hq⟩
        have htb1 : (2 ^ 256 - 2 ^ (k + 1) + v.toNat % 2 ^ (k + 1)).testBit k =
            ((2 ^ 256 - 2 ^ (k + 1) + v.toNat % 2 ^ (k + 1)) % 2 ^ (k + 1)).testBit k := by
          rw [Nat.testBit_mod_two_pow]; simp
        rw [htb1, hq, Nat.mul_add_mod, Nat.mod_mod, Nat.testBit_mod_two_pow,
          nat_testBit_iff_div_mod]
        simp [hbit1]
      · have hgt_k : k + 1 ≤ i := by omega
        have hsplit : 2 ^ 256 - 2 ^ (k + 1) = (2 ^ (256 - i) - 1) * 2 ^ i + (2 ^ i - 2 ^ (k + 1)) := by
          have h1 : 2 ^ 256 = 2 ^ (256 - i) * 2 ^ i := by rw [← Nat.pow_add]; congr 1; omega
          have h2 : 1 ≤ 2 ^ (256 - i) := Nat.one_le_pow _ 2 (by omega)
          have h3 : 2 ^ (k + 1) ≤ 2 ^ i := Nat.pow_le_pow_right (by omega) hgt_k
          have h4 : 2 ^ i ≤ 2 ^ (256 - i) * 2 ^ i := Nat.le_mul_of_pos_left _ (by omega)
          rw [h1, Nat.mul_sub_right_distrib, Nat.one_mul]; omega
        rw [nat_testBit_iff_div_mod]
        have hdiv : (2 ^ 256 - 2 ^ (k + 1) + v.toNat % 2 ^ (k + 1)) / 2 ^ i = 2 ^ (256 - i) - 1 := by
          rw [hsplit]
          have hrem2 : (2 ^ i - 2 ^ (k + 1)) + v.toNat % 2 ^ (k + 1) < 2 ^ i := by
            have h3 : 2 ^ (k + 1) ≤ 2 ^ i := Nat.pow_le_pow_right (by omega) hgt_k
            have := Nat.mod_lt v.toNat (Nat.pow_pos (a := 2) (n := k + 1) (by omega)); omega
          rw [Nat.add_assoc, Nat.mul_comm (2 ^ (256 - i) - 1),
            Nat.mul_add_div (Nat.pow_pos (a := 2) (n := i) (by omega)),
            Nat.div_eq_of_lt hrem2, Nat.add_zero]
        rw [hdiv]
        have hodd : (2 ^ (256 - i) - 1) % 2 = 1 := by
          have hev : 2 ^ (256 - i) = 2 * 2 ^ (256 - i - 1) := by
            rw [Nat.mul_comm, ← Nat.pow_succ]; congr 1; omega
          have hle1 : 1 ≤ 2 ^ (256 - i - 1) := Nat.one_le_pow _ 2 (by omega)
          omega
        simp [hodd]
  · have hbit0 : v.toNat / 2 ^ k % 2 = 0 := by
      have hnot1 : v.toNat / 2 ^ k % 2 ≠ 1 := fun h => hneg (hbit_eq.mpr h)
      have hmod2 := Nat.mod_lt (v.toNat / 2 ^ k) (by omega : 0 < 2); omega
    have hlt_low : v.toNat % 2 ^ (k + 1) < 2 ^ k := hlow_lt_iff.mpr hbit0
    rw [if_neg hneg]
    simp only [hlt_low, ↓reduceIte, Nat.add_sub_cancel]
    apply BitVec.eq_of_toNat_eq
    rw [BitVec.toNat_and, hmask_nat, Nat.and_two_pow_sub_one_eq_mod, BitVec.toNat_ofNat]
    rw [hlow_eq, hbit0, Nat.zero_mul, Nat.zero_add]
    have hmod_lt : v.toNat % 2 ^ k < 2 ^ 256 := Nat.lt_of_lt_of_le (Nat.mod_lt _ (Nat.pow_pos (by omega))) (Nat.le_of_lt (Nat.pow_lt_pow_right (by omega) hk_lt))
    exact (Nat.mod_eq_of_lt hmod_lt).symm

theorem evm_signextend_eq_ethlib (state after : State) (bPtr vPtr outPtr : Value) (b v : U256)
    (hvalid : state.valid = true)
    (ht_b : bPtr.hasType (.pointer false false u256Ty) = true)
    (ht_v : vPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_b : Memory.load state bPtr = .ok (u256Val b))
    (hl_v : Memory.load state vPtr = .ok (u256Val v))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.signextend b v)) = .ok after) :
    Generated.fn_evm_signextend.run [bPtr, vPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_signextend.accepts [bPtr, vPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_signextend, hvalid, ht_b, ht_v, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_signextend; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_b]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_v]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_b)) hl_b) (u256_val_hasType b)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_v)) hl_v) (u256_val_hasType v)]
  have hv31 : (Scalar.Value.int false 256 31).valid = true := Scalar.unsigned_nat_valid 31 256 (by omega)
  let args := [bPtr, vPtr, outPtr]
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 bPtr) 1 vPtr) 2 outPtr) 3 (u256Val b)) 4 (u256Val v)
  change Control.Code.eval MemoryAir.semantics _ args env0 state = _
  by_cases hge : b.toNat ≥ 31
  · have hres := signextend_ge31 b v hge
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 31))))
        (.branch (.local 7) (.jump 5 (.local 4)) (.jump 6 (.constant (.scalar .unit)))))
        args env0 state = .jumped 5 (u256Val (EthLib.Execution.Evm.signextend b v)) (Control.Env.set env0 7 (.scalar (.bool true))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid b))
        (scalar_ref_const_eval hv31) (show Scalar.Comparison.ge.eval b.toNat 31 = true by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType true)]
      rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
      rw [hres]; exact eval_jump_ok (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env0]; exact env_set_self ..) (u256_val_valid v))
    rw [eval_block_jump_hit (eval_block_jump_miss hb6 (by decide)) (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by simp only [env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)])) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)
  · have hlt : b.toNat < 31 := by omega
    have hse := signextend_lt31 b v hlt
    dsimp only at hse
    let k : Nat := b.toNat * 8 + 7
    let signBit : U256 := (1 : U256) <<< k
    let mask : U256 := signBit - 1
    have h1_nat : (1 : U256).toNat = 1 := rfl
    have hsb_nat : signBit.toNat = 2 ^ k := by
      simp only [signBit, BitVec.toNat_shiftLeft, h1_nat, Nat.shiftLeft_eq, Nat.one_mul]
      exact Nat.mod_eq_of_lt (Nat.pow_lt_pow_right (by omega) (by omega))
    have hmask_nat : mask.toNat = signBit.toNat - 1 := by
      have h1 : 1 ≤ signBit.toNat := by rw [hsb_nat]; exact Nat.one_le_pow k 2 (by omega)
      have hlt2 := signBit.isLt
      simp only [mask, BitVec.toNat_sub, h1_nat]
      omega
    have hv_b8 : (Scalar.Value.int false 8 b.toNat).valid = true := Scalar.unsigned_nat_valid _ 8 (by omega)
    have hv_8 : (Scalar.Value.int false 8 8).valid = true := Scalar.unsigned_nat_valid 8 8 (by omega)
    have hv_7 : (Scalar.Value.int false 8 7).valid = true := Scalar.unsigned_nat_valid 7 8 (by omega)
    have hv_b8m : (Scalar.Value.int false 8 ↑(b.toNat * 8)).valid = true := Scalar.unsigned_nat_valid _ 8 (by omega)
    have hv_k : (Scalar.Value.int false 8 k).valid = true := Scalar.unsigned_nat_valid k 8 (by omega)
    have hb6 : Control.Code.eval MemoryAir.semantics
        (.bind 7 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 31))))
        (.branch (.local 7) (.jump 5 (.local 4)) (.jump 6 (.constant (.scalar .unit)))))
        args env0 state = .jumped 6 (.scalar .unit) (Control.Env.set env0 7 (.scalar (.bool false))) state := by
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid b))
        (scalar_ref_const_eval hv31) (show Scalar.Comparison.ge.eval b.toNat 31 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
      rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
      exact eval_jump_ok (ref_const_eval unit_val_valid)
    have hblk5 : ∃ envF : Env, envF 2 = some outPtr ∧
        Control.Code.eval MemoryAir.semantics
          (.block 6 (.scalar .unit)
            (.bind 7 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 31))))
            (.branch (.local 7) (.jump 5 (.local 4)) (.jump 6 (.constant (.scalar .unit)))))
            (.bind 11 (.scalar (.int false 8)) (.scalar (.cast .unchecked (.int false 8) (.local 3)))
            (.bind 12 (.scalar (.int false 8)) (.scalar (.arithmetic .mul .unchecked (.local 11) (.constant (.int false 8 8))))
            (.bind 13 (.scalar (.int false 8)) (.scalar (.arithmetic .add .unchecked (.local 12) (.constant (.int false 8 7))))
            (.bind 14 u256Ty (.scalar (.shiftLeft (.constant (.int false 256 1)) (.local 13)))
            (.bind 15 u256Ty (.scalar (.arithmetic .sub .unchecked (.local 14) (.constant (.int false 256 1))))
            (.block 16 (.scalar .unit)
              (.bind 17 u256Ty (.scalar (.bitAnd (.local 4) (.local 14)))
              (.bind 18 (.scalar .bool) (.scalar (.comparison .ne (.local 17) (.constant (.int false 256 0))))
              (.branch (.local 18)
                (.bind 19 u256Ty (.scalar (.bitXor (.local 15) (.constant (.int false 256 115792089237316195423570985008687907853269984665640564039457584007913129639935))))
                (.bind 20 u256Ty (.scalar (.bitOr (.local 4) (.local 19))) (.jump 5 (.local 20))))
                (.jump 16 (.constant (.scalar .unit))))))
              (.bind 24 u256Ty (.scalar (.bitAnd (.local 4) (.local 15))) (.jump 5 (.local 24))))))))))
          args env0 state = .jumped 5 (u256Val (EthLib.Execution.Evm.signextend b v)) envF state := by
      let envM : Env :=
        Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set
        (Control.Env.set (Control.Env.set env0 7 (.scalar (.bool false))) 6 (.scalar .unit))
        11 (.scalar (.int false 8 b.toNat))) 12 (.scalar (.int false 8 ↑(b.toNat * 8))))
        13 (.scalar (.int false 8 k))) 14 (u256Val signBit)) 15 (u256Val mask)
      by_cases hneg : v &&& signBit ≠ 0
      · have hne_nat : ((v &&& signBit).toNat : Int) ≠ 0 := by
          intro h; exact hneg (BitVec.eq_of_toNat_eq (Int.ofNat.inj h))
        have hres_eq : v ||| (mask ^^^ BitVec.allOnes 256) = EthLib.Execution.Evm.signextend b v := by
          rw [← hse]; dsimp only [signBit, mask, k] at hneg ⊢; rw [if_pos hneg]
        let envF : Env :=
          Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set envM 17 (u256Val (v &&& signBit)))
            18 (.scalar (.bool true))) 19 (u256Val (mask ^^^ BitVec.allOnes 256))) 20 (u256Val (EthLib.Execution.Evm.signextend b v))
        refine ⟨envF, by simp only [envF, envM, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
        rw [eval_block_jump_hit hb6 unit_val_hasType]
        rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid b))
          (integer_unchecked_of_valid hv_b8))) (mem_scalar_hasType (scalar_hasType_of_valid hv_b8))]
        rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_b8)
          (scalar_ref_const_eval hv_8)
          (by change Scalar.integer false 8 ((b.toNat : Int) * 8) .unchecked = _; rw [show (b.toNat : Int) * 8 = ↑(b.toNat * 8) by omega]; exact integer_unchecked_of_valid hv_b8m))) (mem_scalar_hasType (scalar_hasType_of_valid hv_b8m))]
        rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_b8m)
          (scalar_ref_const_eval hv_7)
          (by change Scalar.integer false 8 (↑(b.toNat * 8) + 7) .unchecked = _; rw [show (↑(b.toNat * 8) : Int) + 7 = ↑k by omega]; exact integer_unchecked_of_valid hv_k))) (mem_scalar_hasType (scalar_hasType_of_valid hv_k))]
        rw [eval_bind_ok (prim_scalar_eval (by
          rw [show (1 : Int) = ((1 : U256).toNat : Int) from rfl]
          exact scalar_shl256_eval (x := (1 : U256)) (k := k) (by omega)
            (scalar_ref_const_eval (u256_scalar_valid 1))
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_k))) (u256_val_hasType signBit)]
        rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid signBit))
          (scalar_ref_const_eval u256_one_valid)
          (by change Scalar.integer false 256 ((signBit.toNat : Int) - 1) .unchecked = _
              have h1 : 1 ≤ signBit.toNat := by rw [hsb_nat]; exact Nat.one_le_pow k 2 (by omega)
              rw [show (signBit.toNat : Int) - 1 = (mask.toNat : Int) by rw [hmask_nat]; omega]
              exact integer_unchecked_of_valid (u256_scalar_valid mask)))) (u256_val_hasType mask)]
        change Control.Code.eval MemoryAir.semantics _ args envM state = _
        have hb16 : Control.Code.eval MemoryAir.semantics
            (.bind 17 u256Ty (.scalar (.bitAnd (.local 4) (.local 14)))
            (.bind 18 (.scalar .bool) (.scalar (.comparison .ne (.local 17) (.constant (.int false 256 0))))
            (.branch (.local 18)
              (.bind 19 u256Ty (.scalar (.bitXor (.local 15) (.constant (.int false 256 115792089237316195423570985008687907853269984665640564039457584007913129639935))))
              (.bind 20 u256Ty (.scalar (.bitOr (.local 4) (.local 19))) (.jump 5 (.local 20))))
              (.jump 16 (.constant (.scalar .unit))))))
            args envM state = .jumped 5 (u256Val (EthLib.Execution.Evm.signextend b v)) envF state := by
          rw [eval_bind_ok (prim_scalar_eval (scalar_bitAnd256_bv_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp only [envM, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid v))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp only [envM]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid signBit)))) (u256_val_hasType (v &&& signBit))]
          rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (v &&& signBit)))
            (scalar_ref_const_eval u256_zero_valid)
            (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; exact hne_nat))) (bool_val_hasType true)]
          rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
          rw [eval_bind_ok (prim_scalar_eval (by
            rw [u256_allOnes_eq]
            exact scalar_bitXor256_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [envM]; exact env_set_self ..)) (u256_scalar_valid mask))
              (scalar_ref_const_eval (u256_scalar_valid (BitVec.allOnes 256))))) (u256_val_hasType (mask ^^^ BitVec.allOnes 256))]
          rw [eval_bind_ok (prim_scalar_eval (scalar_bitOr256_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [envM, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid v))
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (mask ^^^ BitVec.allOnes 256))))) (u256_val_hasType _)]
          rw [hres_eq]
          exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
        exact eval_block_jump_miss hb16 (by decide)
      · have heq0 : v &&& signBit = 0 := Classical.byContradiction hneg
        have heq0n : (v &&& signBit).toNat = 0 := by rw [heq0]; rfl
        have hres_eq : v &&& mask = EthLib.Execution.Evm.signextend b v := by
          rw [← hse]; dsimp only [signBit, mask, k] at hneg ⊢; rw [if_neg hneg]
        let envF : Env :=
          Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set envM 17 (u256Val (v &&& signBit)))
            18 (.scalar (.bool false))) 16 (.scalar .unit)) 24 (u256Val (EthLib.Execution.Evm.signextend b v))
        refine ⟨envF, by simp only [envF, envM, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
        rw [eval_block_jump_hit hb6 unit_val_hasType]
        rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env0]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid b))
          (integer_unchecked_of_valid hv_b8))) (mem_scalar_hasType (scalar_hasType_of_valid hv_b8))]
        rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_b8)
          (scalar_ref_const_eval hv_8)
          (by change Scalar.integer false 8 ((b.toNat : Int) * 8) .unchecked = _; rw [show (b.toNat : Int) * 8 = ↑(b.toNat * 8) by omega]; exact integer_unchecked_of_valid hv_b8m))) (mem_scalar_hasType (scalar_hasType_of_valid hv_b8m))]
        rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_b8m)
          (scalar_ref_const_eval hv_7)
          (by change Scalar.integer false 8 (↑(b.toNat * 8) + 7) .unchecked = _; rw [show (↑(b.toNat * 8) : Int) + 7 = ↑k by omega]; exact integer_unchecked_of_valid hv_k))) (mem_scalar_hasType (scalar_hasType_of_valid hv_k))]
        rw [eval_bind_ok (prim_scalar_eval (by
          rw [show (1 : Int) = ((1 : U256).toNat : Int) from rfl]
          exact scalar_shl256_eval (x := (1 : U256)) (k := k) (by omega)
            (scalar_ref_const_eval (u256_scalar_valid 1))
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_k))) (u256_val_hasType signBit)]
        rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid signBit))
          (scalar_ref_const_eval u256_one_valid)
          (by change Scalar.integer false 256 ((signBit.toNat : Int) - 1) .unchecked = _
              have h1 : 1 ≤ signBit.toNat := by rw [hsb_nat]; exact Nat.one_le_pow k 2 (by omega)
              rw [show (signBit.toNat : Int) - 1 = (mask.toNat : Int) by rw [hmask_nat]; omega]
              exact integer_unchecked_of_valid (u256_scalar_valid mask)))) (u256_val_hasType mask)]
        change Control.Code.eval MemoryAir.semantics _ args envM state = _
        have hb16 : Control.Code.eval MemoryAir.semantics
            (.bind 17 u256Ty (.scalar (.bitAnd (.local 4) (.local 14)))
            (.bind 18 (.scalar .bool) (.scalar (.comparison .ne (.local 17) (.constant (.int false 256 0))))
            (.branch (.local 18)
              (.bind 19 u256Ty (.scalar (.bitXor (.local 15) (.constant (.int false 256 115792089237316195423570985008687907853269984665640564039457584007913129639935))))
              (.bind 20 u256Ty (.scalar (.bitOr (.local 4) (.local 19))) (.jump 5 (.local 20))))
              (.jump 16 (.constant (.scalar .unit))))))
            args envM state = .jumped 16 (.scalar .unit)
              (Control.Env.set (Control.Env.set envM 17 (u256Val (v &&& signBit))) 18 (.scalar (.bool false))) state := by
          rw [eval_bind_ok (prim_scalar_eval (scalar_bitAnd256_bv_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp only [envM, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid v))
            (scalar_ref_local_eval (scalarEnv_of_env (by simp only [envM]; rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid signBit)))) (u256_val_hasType (v &&& signBit))]
          rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (v &&& signBit)))
            (scalar_ref_const_eval u256_zero_valid) (by simp [Scalar.Comparison.eval, heq0n]))) (bool_val_hasType false)]
          rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
          exact eval_jump_ok (ref_const_eval unit_val_valid)
        rw [eval_block_jump_hit hb16 unit_val_hasType]
        rw [eval_bind_ok (prim_scalar_eval (scalar_bitAnd256_bv_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [envM, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid v))
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [envM]; exact env_set_self ..)) (u256_scalar_valid mask)))) (u256_val_hasType _)]
        rw [hres_eq]
        exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
    rcases hblk5 with ⟨envF, he2, hblk⟩
    rw [eval_block_jump_hit hblk (u256_val_hasType _)]
    rw [eval_bind_ok (prim_store_eval
      (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; exact he2) (ptr_valid_of_hasType ht_out))
      (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
    exact eval_ret_ok (ref_const_eval unit_val_valid)

/-! ## 4. SAR (Signed Arithmetic Shift Right, EIP-145) -/

theorem sar_neg_or_eq (val : U256) (k : Nat) (hk_pos : 0 < k) (hk_lt : k < 256)
    (hneg : 2 ^ 255 ≤ val.toNat) :
    (val >>> k) ||| (BitVec.allOnes 256 <<< (256 - k)) =
      EthLib.Execution.Evm.bitwiseSar (BitVec.ofNat 256 k) val := by
  have hval_lt := val.isLt
  have hk_bv : (BitVec.ofNat 256 k).toNat = k := by
    rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt (by omega : k < 2 ^ 256)]
  unfold EthLib.Execution.Evm.bitwiseSar
  dsimp only
  rw [hk_bv, if_pos hk_lt]
  have hs : U256.toSigned val = (val.toNat : Int) - 2 ^ 256 := by
    unfold U256.toSigned; rw [if_neg (by omega)]
  rw [hs]
  have hshift_int : ((val.toNat : Int) - (2 : Int) ^ 256) >>> k =
      ((val.toNat / 2 ^ k : Nat) : Int) - (2 : Int) ^ (256 - k) := by
    rw [Int.shiftRight_eq_div_pow]
    have hpow_nat : 2 ^ 256 = 2 ^ (256 - k) * 2 ^ k := by rw [← Nat.pow_add]; congr 1; omega
    have hpow : (2 : Int) ^ 256 = (2 : Int) ^ (256 - k) * ((2 ^ k : Nat) : Int) := by exact_mod_cast hpow_nat
    have heq : (val.toNat : Int) - (2 : Int) ^ 256 =
        (val.toNat : Int) + (-(2 : Int) ^ (256 - k)) * ((2 ^ k : Nat) : Int) := by
      rw [hpow, Int.neg_mul]; omega
    have h2k_ne : ((2 ^ k : Nat) : Int) ≠ 0 := by
      have : 0 < 2 ^ k := Nat.pow_pos (by omega); omega
    rw [heq, Int.add_mul_ediv_right _ _ h2k_ne]
    have hnat : (val.toNat : Int) / ((2 ^ k : Nat) : Int) = ((val.toNat / 2 ^ k : Nat) : Int) := by
      exact_mod_cast (rfl : val.toNat / 2 ^ k = val.toNat / 2 ^ k)
    rw [hnat]; omega
  rw [hshift_int]
  have hdiv_lt : val.toNat / 2 ^ k < 2 ^ (256 - k) := by
    rw [Nat.div_lt_iff_lt_mul (Nat.pow_pos (by omega))]
    rw [← Nat.pow_add, show 256 - k + k = 256 by omega]; exact hval_lt
  have hfrom : (U256.fromSigned (((val.toNat / 2 ^ k : Nat) : Int) - (2 : Int) ^ (256 - k))).toNat =
      2 ^ 256 - 2 ^ (256 - k) + val.toNat / 2 ^ k := by
    unfold U256.fromSigned
    rw [BitVec.toNat_ofInt]
    have hpow_le_nat : 2 ^ (256 - k) ≤ 2 ^ 256 := Nat.pow_le_pow_right (by omega) (by omega)
    have hpow_le : ((2 ^ (256 - k) : Nat) : Int) ≤ ((2 ^ 256 : Nat) : Int) := by exact_mod_cast hpow_le_nat
    have h2_256 : (2 : Int) ^ 256 = ((2 ^ 256 : Nat) : Int) := by norm_cast
    have h2_rem : (2 : Int) ^ (256 - k) = ((2 ^ (256 - k) : Nat) : Int) := by norm_cast
    rw [h2_rem]
    have hshift : (((val.toNat / 2 ^ k : Nat) : Int) - ((2 ^ (256 - k) : Nat) : Int)) =
        (((2 ^ 256 - 2 ^ (256 - k) + val.toNat / 2 ^ k : Nat) : Int)) + (-1 : Int) * ((2 ^ 256 : Nat) : Int) := by
      omega
    have hres_lt_nat : 2 ^ 256 - 2 ^ (256 - k) + val.toNat / 2 ^ k < 2 ^ 256 := by omega
    rw [hshift, Int.add_mul_emod_self_right,
      Int.emod_eq_of_lt (Int.natCast_nonneg _) (by exact_mod_cast hres_lt_nat)]
    rfl
  apply BitVec.eq_of_toNat_eq
  rw [hfrom, BitVec.toNat_or, BitVec.toNat_ushiftRight, BitVec.toNat_shiftLeft, BitVec.toNat_allOnes]
  rw [Nat.shiftRight_eq_div_pow, Nat.shiftLeft_eq]
  have hfill : ((2 ^ 256 - 1) * 2 ^ (256 - k)) % 2 ^ 256 = 2 ^ 256 - 2 ^ (256 - k) := by
    have hle : 2 ^ (256 - k) ≤ 2 ^ 256 := Nat.pow_le_pow_right (by omega) (by omega)
    have h2 : (2 ^ 256 - 1) * 2 ^ (256 - k) = (2 ^ (256 - k) - 1) * 2 ^ 256 + (2 ^ 256 - 2 ^ (256 - k)) := by
      have hge1 : 1 ≤ 2 ^ (256 - k) := Nat.one_le_pow _ 2 (by omega)
      have hsub1 : (2 ^ 256 - 1) * 2 ^ (256 - k) = 2 ^ 256 * 2 ^ (256 - k) - 2 ^ (256 - k) := by
        rw [Nat.mul_sub_right_distrib, Nat.one_mul]
      have hsub2 : (2 ^ (256 - k) - 1) * 2 ^ 256 = 2 ^ (256 - k) * 2 ^ 256 - 2 ^ 256 := by
        rw [Nat.mul_sub_right_distrib, Nat.one_mul]
      rw [hsub1, hsub2, Nat.mul_comm (2 ^ 256)]
      have hmul_ge : 2 ^ 256 ≤ 2 ^ (256 - k) * 2 ^ 256 := Nat.le_mul_of_pos_left _ (Nat.pow_pos (by omega))
      omega
    rw [h2, Nat.mul_comm (2 ^ (256 - k) - 1), Nat.mul_add_mod, Nat.mod_eq_of_lt (by omega)]
  rw [hfill]
  apply Nat.eq_of_testBit_eq
  intro i
  rw [Nat.testBit_or]
  have hhi_eq : 2 ^ 256 - 2 ^ (256 - k) = (2 ^ k - 1) * 2 ^ (256 - k) := by
    have h1 : 2 ^ 256 = 2 ^ k * 2 ^ (256 - k) := by rw [← Nat.pow_add]; congr 1; omega
    rw [h1, Nat.mul_sub_right_distrib, Nat.one_mul]
  rw [hhi_eq, nat_testBit_iff_div_mod, nat_testBit_iff_div_mod, nat_testBit_iff_div_mod]
  by_cases hi : i < 256 - k
  · have hpow_split : 2 ^ (256 - k) = 2 ^ (256 - k - i) * 2 ^ i := by rw [← Nat.pow_add]; congr 1; omega
    have h2pos : 0 < 2 ^ i := Nat.pow_pos (by omega)
    have hev : 2 ∣ 2 ^ (256 - k - i) := by
      have : 2 ^ (256 - k - i) = 2 * 2 ^ (256 - k - i - 1) := by
        rw [Nat.mul_comm, ← Nat.pow_succ]; congr 1; omega
      exact ⟨2 ^ (256 - k - i - 1), this⟩
    rcases hev with ⟨m, hm⟩
    have hdiv1 : ((2 ^ k - 1) * 2 ^ (256 - k)) / 2 ^ i = 2 * ((2 ^ k - 1) * m) := by
      rw [hpow_split, ← Nat.mul_assoc, Nat.mul_div_cancel _ h2pos, hm, Nat.mul_left_comm]
    have hdiv2 : ((2 ^ k - 1) * 2 ^ (256 - k) + val.toNat / 2 ^ k) / 2 ^ i =
        2 * ((2 ^ k - 1) * m) + (val.toNat / 2 ^ k) / 2 ^ i := by
      rw [hpow_split, ← Nat.mul_assoc, Nat.mul_comm ((2 ^ k - 1) * 2 ^ (256 - k - i)),
        Nat.mul_add_div h2pos, hm, Nat.mul_left_comm]
    rw [hdiv1, hdiv2, Nat.mul_mod_right, Nat.mul_add_mod]
    simp
  · have hge : 256 - k ≤ i := by omega
    have hlt_i : val.toNat / 2 ^ k < 2 ^ i :=
      Nat.lt_of_lt_of_le hdiv_lt (Nat.pow_le_pow_right (by omega) hge)
    have hlo0 : (val.toNat / 2 ^ k) / 2 ^ i = 0 := Nat.div_eq_of_lt hlt_i
    have hpow_split : 2 ^ i = 2 ^ (i - (256 - k)) * 2 ^ (256 - k) := by rw [← Nat.pow_add]; congr 1; omega
    have hdiv2 : ((2 ^ k - 1) * 2 ^ (256 - k) + val.toNat / 2 ^ k) / 2 ^ i =
        ((2 ^ k - 1) * 2 ^ (256 - k)) / 2 ^ i := by
      rw [hpow_split, Nat.mul_comm (2 ^ (i - (256 - k))), ← Nat.div_div_eq_div_mul, ← Nat.div_div_eq_div_mul]
      rw [Nat.mul_comm (2 ^ k - 1), Nat.mul_add_div (Nat.pow_pos (by omega)),
        Nat.div_eq_of_lt hdiv_lt, Nat.add_zero, Nat.mul_div_cancel_left _ (Nat.pow_pos (by omega))]
    rw [hlo0, hdiv2]; simp

theorem evm_sar_eq_ethlib (state after : State) (sPtr vPtr outPtr : Value) (shift val : U256)
    (hvalid : state.valid = true)
    (ht_s : sPtr.hasType (.pointer false false u256Ty) = true)
    (ht_v : vPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_s : Memory.load state sPtr = .ok (u256Val shift))
    (hl_v : Memory.load state vPtr = .ok (u256Val val))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.bitwiseSar shift val)) = .ok after) :
    Generated.fn_evm_sar.run [sPtr, vPtr, outPtr] state = (.ok (.scalar .unit), after) := by
  have hacc : Generated.fn_evm_sar.accepts [sPtr, vPtr, outPtr] state = true := by
    simp [Program.accepts, Generated.fn_evm_sar, hvalid, ht_s, ht_v, ht_out]
  rw [← cleanup_after_store state after outPtr _ hvalid hstore]
  refine program_run_ok hacc ?_ unit_val_hasType
  unfold Generated.fn_evm_sar; dsimp only
  rw [eval_bind_ok (prim_arg_eval rfl) ht_s]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_v]
  rw [eval_bind_ok (prim_arg_eval rfl) ht_out]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_s)) hl_s) (u256_val_hasType shift)]
  rw [eval_bind_ok (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_self]) (ptr_valid_of_hasType ht_v)) hl_v) (u256_val_hasType val)]
  let args := [sPtr, vPtr, outPtr]
  let env0 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (fun _ => none) 0 sPtr) 1 vPtr) 2 outPtr) 3 (u256Val shift)) 4 (u256Val val)
  change Control.Code.eval MemoryAir.semantics _ args env0 state = _
  let msb : U256 := val >>> 255
  let isNeg : Bool := decide (2 ^ 255 ≤ val.toNat)
  have hmsb_ne : Scalar.Comparison.ne.eval msb.toNat 0 = isNeg := by
    have hlt := val.isLt
    have hto : msb.toNat = val.toNat / 2 ^ 255 := by
      simp [msb, BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
    simp only [Scalar.Comparison.eval, hto, isNeg]
    by_cases h : 2 ^ 255 ≤ val.toNat
    · have : val.toNat / 2 ^ 255 = 1 := by omega
      simp [h, this]
    · have : val.toNat / 2 ^ 255 = 0 := by omega
      simp [h, this]
  have hv256 : (Scalar.Value.int false 256 256).valid = true := Scalar.unsigned_nat_valid 256 256 (by omega)
  let env1 : Env := Control.Env.set (Control.Env.set env0 6 (u256Val msb)) 7 (.scalar (.bool isNeg))
  have hblk5 : ∃ envF : Env, envF 2 = some outPtr ∧
      Control.Code.eval MemoryAir.semantics
        (.bind 6 u256Ty (.scalar (.shiftRight (.local 4) (.constant (.int false 8 255))))
        (.bind 7 (.scalar .bool) (.scalar (.comparison .ne (.local 6) (.constant (.int false 256 0))))
        (.block 8 (.scalar .unit)
          (.bind 9 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 256))))
          (.branch (.local 9)
            (.block 10 u256Ty
              (.branch (.local 7)
                (.jump 10 (.constant (.scalar (.int false 256 115792089237316195423570985008687907853269984665640564039457584007913129639935))))
                (.jump 10 (.constant (.scalar (.int false 256 0)))))
              (.jump 5 (.local 10)))
            (.jump 8 (.constant (.scalar .unit)))))
          (.bind 18 (.scalar (.int false 8)) (.scalar (.cast .unchecked (.int false 8) (.local 3)))
          (.block 19 (.scalar .unit)
            (.bind 20 (.scalar .bool) (.scalar (.comparison .eq (.local 18) (.constant (.int false 8 0))))
            (.block 21 (.scalar .bool)
              (.branch (.local 20)
                (.jump 21 (.constant (.scalar (.bool true))))
                (.bind 23 (.scalar .bool) (.booleanNot (.local 7)) (.jump 21 (.local 23))))
              (.branch (.local 21)
                (.bind 26 u256Ty (.scalar (.shiftRight (.local 4) (.local 18))) (.jump 5 (.local 26)))
                (.jump 19 (.constant (.scalar .unit))))))
            (.bind 30 (.scalar (.int false 16)) (.scalar (.cast .unchecked (.int false 16) (.local 18)))
            (.bind 31 (.scalar (.int false 16)) (.scalar (.arithmetic .sub .unchecked (.constant (.int false 16 256)) (.local 30)))
            (.bind 32 (.scalar (.int false 8)) (.scalar (.cast .unchecked (.int false 8) (.local 31)))
            (.bind 33 u256Ty (.scalar (.shiftRight (.local 4) (.local 18)))
            (.bind 34 u256Ty (.scalar (.shiftLeft (.constant (.int false 256 115792089237316195423570985008687907853269984665640564039457584007913129639935)) (.local 32)))
            (.bind 35 u256Ty (.scalar (.bitOr (.local 33) (.local 34)))
            (.jump 5 (.local 35)))))))))))))
        args env0 state = .jumped 5 (u256Val (EthLib.Execution.Evm.bitwiseSar shift val)) envF state := by
    by_cases hge : shift.toNat ≥ 256
    · have hsar_ge : EthLib.Execution.Evm.bitwiseSar shift val =
          if isNeg then BitVec.allOnes 256 else 0 := by
        unfold EthLib.Execution.Evm.bitwiseSar U256.toSigned
        have hlt := val.isLt
        simp only [show ¬(shift.toNat < 256) by omega, ↓reduceIte, isNeg]
        by_cases h : 2 ^ 255 ≤ val.toNat
        · have h1 : ¬(val.toNat < 2 ^ 255) := by omega
          have h2 : ¬((val.toNat : Int) - 2 ^ 256 ≥ 0) := by omega
          simp [h, h1, h2]; omega
        · have h1 : val.toNat < 2 ^ 255 := by omega
          have h2 : (val.toNat : Int) ≥ 0 := by omega
          simp [h, h1, h2]
      let envF : Env := Control.Env.set (Control.Env.set env1 9 (.scalar (.bool true))) 10 (u256Val (EthLib.Execution.Evm.bitwiseSar shift val))
      refine ⟨envF, by simp only [envF, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
      rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid val)))) (u256_val_hasType msb)]
      rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid msb))
        (scalar_ref_const_eval u256_zero_valid) hmsb_ne)) (bool_val_hasType isNeg)]
      change Control.Code.eval MemoryAir.semantics _ args env1 state = _
      have hb8 : Control.Code.eval MemoryAir.semantics
          (.bind 9 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 256))))
          (.branch (.local 9)
            (.block 10 u256Ty
              (.branch (.local 7)
                (.jump 10 (.constant (.scalar (.int false 256 115792089237316195423570985008687907853269984665640564039457584007913129639935))))
                (.jump 10 (.constant (.scalar (.int false 256 0)))))
              (.jump 5 (.local 10)))
            (.jump 8 (.constant (.scalar .unit)))))
          args env1 state = .jumped 5 (u256Val (EthLib.Execution.Evm.bitwiseSar shift val)) envF state := by
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid shift))
          (scalar_ref_const_eval hv256) (show Scalar.Comparison.ge.eval shift.toNat 256 = true by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType true)]
        rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
        have hb10 : Control.Code.eval MemoryAir.semantics
            (.branch (.local 7)
              (.jump 10 (.constant (.scalar (.int false 256 115792089237316195423570985008687907853269984665640564039457584007913129639935))))
              (.jump 10 (.constant (.scalar (.int false 256 0)))))
            args (Control.Env.set env1 9 (.scalar (.bool true))) state =
            .jumped 10 (u256Val (EthLib.Execution.Evm.bitwiseSar shift val)) (Control.Env.set env1 9 (.scalar (.bool true))) state := by
          cases hn : isNeg
          · rw [eval_branch_false (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env1, hn]; exact env_set_self ..) (bool_val_valid false))]
            rw [hsar_ge, hn]; exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_zero_valid))
          · rw [eval_branch_true (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env1, hn]; exact env_set_self ..) (bool_val_valid true))]
            rw [hsar_ge, hn]; simp only [↓reduceIte, u256Val, ← u256_allOnes_eq]
            exact eval_jump_ok (ref_const_eval (mem_scalar_valid u256_allOnes_valid))
        rw [eval_block_jump_hit hb10 (u256_val_hasType _)]
        exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
      exact eval_block_jump_miss hb8 (by decide)
    · have hlt : shift.toNat < 256 := by omega
      have hv_sh : (Scalar.Value.int false 8 shift.toNat).valid = true := Scalar.unsigned_nat_valid shift.toNat 8 hlt
      have hv_0_8 : (Scalar.Value.int false 8 0).valid = true := Scalar.unsigned_nat_valid 0 8 (by omega)
      have hb8 : Control.Code.eval MemoryAir.semantics
          (.bind 9 (.scalar .bool) (.scalar (.comparison .ge (.local 3) (.constant (.int false 256 256))))
          (.branch (.local 9)
            (.block 10 u256Ty
              (.branch (.local 7)
                (.jump 10 (.constant (.scalar (.int false 256 115792089237316195423570985008687907853269984665640564039457584007913129639935))))
                (.jump 10 (.constant (.scalar (.int false 256 0)))))
              (.jump 5 (.local 10)))
            (.jump 8 (.constant (.scalar .unit)))))
          args env1 state = .jumped 8 (.scalar .unit) (Control.Env.set env1 9 (.scalar (.bool false))) state := by
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid shift))
          (scalar_ref_const_eval hv256) (show Scalar.Comparison.ge.eval shift.toNat 256 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
        rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
        exact eval_jump_ok (ref_const_eval unit_val_valid)
      let env2 : Env := Control.Env.set (Control.Env.set (Control.Env.set env1 9 (.scalar (.bool false))) 8 (.scalar .unit)) 18 (.scalar (.int false 8 shift.toNat))
      by_cases hsimple : shift.toNat = 0 ∨ isNeg = false
      · have hsar_simple : EthLib.Execution.Evm.bitwiseSar shift val = val >>> shift.toNat := by
          unfold EthLib.Execution.Evm.bitwiseSar
          simp only [hlt, ↓reduceIte]
          rcases hsimple with hs0 | hpos
          · rw [hs0]
            have h0 : U256.toSigned val >>> 0 = U256.toSigned val := by
              rw [Int.shiftRight_eq_div_pow]; simp
            rw [h0]
            have hltv := val.isLt
            apply BitVec.eq_of_toNat_eq
            unfold U256.fromSigned U256.toSigned
            rw [BitVec.toNat_ofInt, BitVec.toNat_ushiftRight, Nat.shiftRight_zero]
            split
            · rw [Int.emod_eq_of_lt (by omega) (by exact_mod_cast hltv)]; rfl
            · have hsh : (val.toNat : Int) - (2 : Int) ^ 256 = (val.toNat : Int) + (-1 : Int) * ((2 ^ 256 : Nat) : Int) := by omega
              rw [hsh, Int.add_mul_emod_self_right, Int.emod_eq_of_lt (by omega) (by exact_mod_cast hltv)]; rfl
          · have hlt255 : val.toNat < 2 ^ 255 := by
              simp only [isNeg, decide_eq_false_iff_not] at hpos; omega
            have hs_eq : U256.toSigned val = (val.toNat : Int) := by unfold U256.toSigned; rw [if_pos hlt255]
            rw [hs_eq]
            apply BitVec.eq_of_toNat_eq
            unfold U256.fromSigned
            rw [BitVec.toNat_ofInt, BitVec.toNat_ushiftRight, Int.shiftRight_eq_div_pow, Nat.shiftRight_eq_div_pow]
            have hnat : (val.toNat : Int) / ((2 ^ shift.toNat : Nat) : Int) = ↑(val.toNat / 2 ^ shift.toNat) := by
              exact_mod_cast (rfl : val.toNat / 2 ^ shift.toNat = val.toNat / 2 ^ shift.toNat)
            have hdiv_lt : val.toNat / 2 ^ shift.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) val.isLt
            rw [hnat, Int.emod_eq_of_lt (Int.natCast_nonneg _) (by exact_mod_cast hdiv_lt)]; rfl
        have hb19 : ∃ envF : Env, envF 2 = some outPtr ∧
            Control.Code.eval MemoryAir.semantics
              (.bind 20 (.scalar .bool) (.scalar (.comparison .eq (.local 18) (.constant (.int false 8 0))))
              (.block 21 (.scalar .bool)
                (.branch (.local 20)
                  (.jump 21 (.constant (.scalar (.bool true))))
                  (.bind 23 (.scalar .bool) (.booleanNot (.local 7)) (.jump 21 (.local 23))))
                (.branch (.local 21)
                  (.bind 26 u256Ty (.scalar (.shiftRight (.local 4) (.local 18))) (.jump 5 (.local 26)))
                  (.jump 19 (.constant (.scalar .unit))))))
              args env2 state = .jumped 5 (u256Val (EthLib.Execution.Evm.bitwiseSar shift val)) envF state := by
          by_cases hs0 : shift.toNat = 0
          · let envF : Env := Control.Env.set (Control.Env.set (Control.Env.set env2 20 (.scalar (.bool true))) 21 (.scalar (.bool true))) 26 (u256Val (val >>> shift.toNat))
            refine ⟨envF, by simp only [envF, env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
            rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2]; exact env_set_self ..)) hv_sh)
              (scalar_ref_const_eval hv_0_8) (by simp [Scalar.Comparison.eval, hs0]))) (bool_val_hasType true)]
            have hb21 : Control.Code.eval MemoryAir.semantics
                (.branch (.local 20) (.jump 21 (.constant (.scalar (.bool true))))
                  (.bind 23 (.scalar .bool) (.booleanNot (.local 7)) (.jump 21 (.local 23))))
                args (Control.Env.set env2 20 (.scalar (.bool true))) state =
                .jumped 21 (.scalar (.bool true)) (Control.Env.set env2 20 (.scalar (.bool true))) state := by
              rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
              exact eval_jump_ok (ref_const_eval (bool_val_valid true))
            rw [eval_block_jump_hit hb21 (bool_val_hasType true)]
            rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
            rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_eval shift.toNat
              (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid val))
              (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env2]; exact env_set_self ..)) hv_sh) hlt)) (u256_val_hasType _)]
            rw [hsar_simple]
            exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
          · have hpos : isNeg = false := hsimple.resolve_left hs0
            let envF : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set env2 20 (.scalar (.bool false))) 23 (.scalar (.bool true))) 21 (.scalar (.bool true))) 26 (u256Val (val >>> shift.toNat))
            refine ⟨envF, by simp only [envF, env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
            rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
              (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2]; exact env_set_self ..)) hv_sh)
              (scalar_ref_const_eval hv_0_8) (show Scalar.Comparison.eq.eval shift.toNat 0 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
            have hb21 : Control.Code.eval MemoryAir.semantics
                (.branch (.local 20) (.jump 21 (.constant (.scalar (.bool true))))
                  (.bind 23 (.scalar .bool) (.booleanNot (.local 7)) (.jump 21 (.local 23))))
                args (Control.Env.set env2 20 (.scalar (.bool false))) state =
                .jumped 21 (.scalar (.bool true)) (Control.Env.set (Control.Env.set env2 20 (.scalar (.bool false))) 23 (.scalar (.bool true))) state := by
              rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
              rw [eval_bind_ok (scalar_boolNot_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env2, env1, hpos]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)])) (bool_val_valid false))) (bool_val_hasType true)]
              exact eval_jump_ok (ref_local_eval (env_set_self ..) (bool_val_valid true))
            rw [eval_block_jump_hit hb21 (bool_val_hasType true)]
            rw [eval_branch_true (ref_local_eval (env_set_self ..) (bool_val_valid true))]
            rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_eval shift.toNat
              (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid val))
              (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env2]; exact env_set_self ..)) hv_sh) hlt)) (u256_val_hasType _)]
            rw [hsar_simple]
            exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
        rcases hb19 with ⟨envF, he2, h19⟩
        refine ⟨envF, he2, ?_⟩
        rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid val)))) (u256_val_hasType msb)]
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid msb))
          (scalar_ref_const_eval u256_zero_valid) hmsb_ne)) (bool_val_hasType isNeg)]
        change Control.Code.eval MemoryAir.semantics _ args env1 state = _
        rw [eval_block_jump_hit hb8 unit_val_hasType]
        rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid shift))
          (integer_unchecked_of_valid hv_sh))) (mem_scalar_hasType (scalar_hasType_of_valid hv_sh))]
        change Control.Code.eval MemoryAir.semantics _ args env2 state = _
        exact eval_block_jump_miss h19 (by decide)
      · have hs_pos : 0 < shift.toNat := Nat.pos_of_ne_zero (fun h => hsimple (Or.inl h))
        have hneg_true : isNeg = true := by
          cases hn : isNeg
          · exact absurd (Or.inr hn) hsimple
          · rfl
        have hneg_ge : 2 ^ 255 ≤ val.toNat := by
          simp only [isNeg, decide_eq_true_eq] at hneg_true; exact hneg_true
        have hsh_eq : BitVec.ofNat 256 shift.toNat = shift :=
          BitVec.eq_of_toNat_eq (by rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt shift.isLt])
        have hsar_neg : (val >>> shift.toNat) ||| (BitVec.allOnes 256 <<< (256 - shift.toNat)) =
            EthLib.Execution.Evm.bitwiseSar shift val := by
          have h := sar_neg_or_eq val shift.toNat hs_pos hlt hneg_ge
          rwa [hsh_eq] at h
        have hv_sh16 : (Scalar.Value.int false 16 shift.toNat).valid = true := Scalar.unsigned_nat_valid _ 16 (by omega)
        have hv_256_16 : (Scalar.Value.int false 16 256).valid = true := Scalar.unsigned_nat_valid 256 16 (by omega)
        have hv_f16 : (Scalar.Value.int false 16 ↑(256 - shift.toNat)).valid = true := Scalar.unsigned_nat_valid _ 16 (by omega)
        have hv_f8 : (Scalar.Value.int false 8 ↑(256 - shift.toNat)).valid = true := Scalar.unsigned_nat_valid _ 8 (by omega)
        have hb19 : Control.Code.eval MemoryAir.semantics
            (.bind 20 (.scalar .bool) (.scalar (.comparison .eq (.local 18) (.constant (.int false 8 0))))
            (.block 21 (.scalar .bool)
              (.branch (.local 20)
                (.jump 21 (.constant (.scalar (.bool true))))
                (.bind 23 (.scalar .bool) (.booleanNot (.local 7)) (.jump 21 (.local 23))))
              (.branch (.local 21)
                (.bind 26 u256Ty (.scalar (.shiftRight (.local 4) (.local 18))) (.jump 5 (.local 26)))
                (.jump 19 (.constant (.scalar .unit))))))
            args env2 state =
            .jumped 19 (.scalar .unit)
              (Control.Env.set (Control.Env.set (Control.Env.set env2 20 (.scalar (.bool false))) 23 (.scalar (.bool false))) 21 (.scalar (.bool false))) state := by
          rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env2]; exact env_set_self ..)) hv_sh)
            (scalar_ref_const_eval hv_0_8) (show Scalar.Comparison.eq.eval shift.toNat 0 = false by simp [Scalar.Comparison.eval]; omega))) (bool_val_hasType false)]
          have hb21 : Control.Code.eval MemoryAir.semantics
              (.branch (.local 20) (.jump 21 (.constant (.scalar (.bool true))))
                (.bind 23 (.scalar .bool) (.booleanNot (.local 7)) (.jump 21 (.local 23))))
              args (Control.Env.set env2 20 (.scalar (.bool false))) state =
              .jumped 21 (.scalar (.bool false)) (Control.Env.set (Control.Env.set env2 20 (.scalar (.bool false))) 23 (.scalar (.bool false))) state := by
            rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
            rw [eval_bind_ok (scalar_boolNot_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; simp only [env2, env1, hneg_true]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)])) (bool_val_valid true))) (bool_val_hasType false)]
            exact eval_jump_ok (ref_local_eval (env_set_self ..) (bool_val_valid false))
          rw [eval_block_jump_hit hb21 (bool_val_hasType false)]
          rw [eval_branch_false (ref_local_eval (env_set_self ..) (bool_val_valid false))]
          exact eval_jump_ok (ref_const_eval unit_val_valid)
        let env3 : Env := Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set env2 20 (.scalar (.bool false))) 23 (.scalar (.bool false))) 21 (.scalar (.bool false))) 19 (.scalar .unit)
        let envF : Env :=
          Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set (Control.Env.set env3
            30 (.scalar (.int false 16 shift.toNat))) 31 (.scalar (.int false 16 ↑(256 - shift.toNat))))
            32 (.scalar (.int false 8 ↑(256 - shift.toNat)))) 33 (u256Val (val >>> shift.toNat)))
            34 (u256Val (BitVec.allOnes 256 <<< (256 - shift.toNat)))) 35 (u256Val (EthLib.Execution.Evm.bitwiseSar shift val))
        refine ⟨envF, by simp only [envF, env3, env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]), ?_⟩
        rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_255_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env0]; exact env_set_self ..)) (u256_scalar_valid val)))) (u256_val_hasType msb)]
        rw [eval_bind_ok (prim_scalar_eval (scalar_cmp_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid msb))
          (scalar_ref_const_eval u256_zero_valid) hmsb_ne)) (bool_val_hasType isNeg)]
        change Control.Code.eval MemoryAir.semantics _ args env1 state = _
        rw [eval_block_jump_hit hb8 unit_val_hasType]
        rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid shift))
          (integer_unchecked_of_valid hv_sh))) (mem_scalar_hasType (scalar_hasType_of_valid hv_sh))]
        change Control.Code.eval MemoryAir.semantics _ args env2 state = _
        rw [eval_block_jump_hit hb19 unit_val_hasType]
        change Control.Code.eval MemoryAir.semantics _ args env3 state = _
        rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp only [env3, env2]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) hv_sh)
          (integer_unchecked_of_valid hv_sh16))) (mem_scalar_hasType (scalar_hasType_of_valid hv_sh16))]
        rw [eval_bind_ok (prim_scalar_eval (scalar_arith_eval
          (scalar_ref_const_eval hv_256_16)
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_sh16)
          (by change Scalar.integer false 16 (256 - (shift.toNat : Int)) .unchecked = _
              rw [show (256 : Int) - shift.toNat = ↑(256 - shift.toNat) by omega]
              exact integer_unchecked_of_valid hv_f16))) (mem_scalar_hasType (scalar_hasType_of_valid hv_f16))]
        rw [eval_bind_ok (prim_scalar_eval (scalar_cast_unchecked_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) hv_f16)
          (integer_unchecked_of_valid hv_f8))) (mem_scalar_hasType (scalar_hasType_of_valid hv_f8))]
        rw [eval_bind_ok (prim_scalar_eval (scalar_shiftRight256_eval shift.toNat
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env3, env2, env1, env0]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) (u256_scalar_valid val))
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; simp only [env3, env2]; repeat (first | exact env_set_self .. | rw [env_set_ne _ _ _ _ (by decide)]))) hv_sh) hlt)) (u256_val_hasType (val >>> shift.toNat))]
        rw [eval_bind_ok (prim_scalar_eval (by
          rw [u256_allOnes_eq]
          exact scalar_shl256_eval (x := BitVec.allOnes 256) (k := 256 - shift.toNat) (by omega)
            (scalar_ref_const_eval (u256_scalar_valid (BitVec.allOnes 256)))
            (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) hv_f8))) (u256_val_hasType (BitVec.allOnes 256 <<< (256 - shift.toNat)))]
        rw [eval_bind_ok (prim_scalar_eval (scalar_bitOr256_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide), env_set_self])) (u256_scalar_valid (val >>> shift.toNat)))
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self ..)) (u256_scalar_valid (BitVec.allOnes 256 <<< (256 - shift.toNat)))))) (u256_val_hasType _)]
        rw [hsar_neg]
        exact eval_jump_ok (ref_local_eval (env_set_self ..) (u256_val_valid _))
  rcases hblk5 with ⟨envF, he2, hblk⟩
  rw [eval_block_jump_hit hblk (u256_val_hasType _)]
  rw [eval_bind_ok (prim_store_eval
    (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; exact he2) (ptr_valid_of_hasType ht_out))
    (ref_local_eval (env_set_self ..) (u256_val_valid _)) hstore) unit_val_hasType]
  exact eval_ret_ok (ref_const_eval unit_val_valid)

end GuillotineEthLib.WordOpsExt
