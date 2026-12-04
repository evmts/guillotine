/-
  GuillotineEthLib.StepPureOpsB

  Verified `MemoryCallMachine.Steps` contracts (under `ResourcePolicy.reuse`)
  for the 4 local-slot pure 256-bit helper functions in
  `GuillotineZean.EvmStep.Generated.functions`:
    - `FunctionId.fn_opClz`        (id 11) <-> `EthLib.Execution.Evm.countLeadingZeros`
    - `FunctionId.fn_opExpByteLen` (id 7)  <-> `EthLib.Execution.Evm.exponentBytes`
    - `FunctionId.fn_opExp`        (id 8)  <-> `EthLib.Execution.Evm.exp`
    - `FunctionId.fn_opMulmod`     (id 6)  <-> `EthLib.Execution.Evm.mulmod`

  Each function allocates 2 or 3 local `u256` stack slots; `ResourcePolicy.reuse`
  (`cleanupReusing`) reclaims them upon return, restoring `nextAddress ≤ max 8 st.nextAddress`
  and preserving every caller allocation `< st.nextId`.
-/
import GuillotineEthLib.StepBase
import GuillotineEthLib.StepPureOpsA
import GuillotineEthLib.WordOpsClz
import GuillotineEthLib.LoopOps

namespace GuillotineEthLib.StepPureOpsB

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.EvmStep
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepPureOpsA
open GuillotineEthLib.WordOpsClz
open GuillotineEthLib.LoopOps
open EthLib.Base (U256)

set_option maxHeartbeats 1600000

/-! ## General `u64` shift-right & `nextId` monotonicity helpers -/

theorem prim_u64_shr_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {l r : Scalar.Ref} {x k : Nat} (hx : x < 2 ^ 64) (hk : k < 64)
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false 64 x))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false 6 k)) :
    (MemoryAir.Prim.scalar (.shiftRight l r)).eval args env st =
      (.ok (u64Val (x / 2 ^ k)), st) := by
  apply prim_scalar_eval
  have _ := hx
  have hsw : Scalar.shiftCountWidth 64 = 6 := by decide
  simp [Scalar.Prim.eval, hl, hr, hsw, hk, bind, Except.bind, Int.toNat_natCast,
    Nat.shiftRight_eq_div_pow, u64Val]

theorem nextId_of_alloc {st st' : State} {ty : Ty} {ptr : Value}
    (h : Memory.allocate st ty = .ok (ptr, st')) : st'.nextId = st.nextId + 1 := by
  unfold Memory.allocate at h
  split at h; · cases h
  cases hl : ty.layout with
  | none => simp [hl] at h
  | some shape =>
    simp only [hl] at h
    split at h; · cases h
    cases h; rfl

theorem nextId_of_store {st st' : State} {ptr v : Value}
    (h : Memory.store st ptr v = .ok st') : st'.nextId = st.nextId := by
  unfold Memory.store at h
  simp only [bind, Except.bind] at h
  split at h <;> try cases h
  split at h <;> try cases h
  split at h <;> try cases h
  split at h <;> try cases h
  split at h <;> try cases h
  split at h <;> try cases h
  rfl

/-! ## Two-slot `u256` local state (for `opClz` and `opExpByteLen`) -/

structure TwoSlotState (st : State) (idV idN : Nat) (v n : U256) : Prop where
  hvalid : st.valid = true
  hne : idV ≠ idN
  hcV : ∃ cV, st.heap.lookup idV = some cV ∧ cV.type = u256Ty ∧ cV.writable = true ∧ cV.stack = true
  hcN : ∃ cN, st.heap.lookup idN = some cN ∧ cN.type = u256Ty ∧ cN.writable = true ∧ cN.stack = true
  hlV : Memory.load st (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) = .ok (u256Val v)
  hlN : Memory.load st (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) = .ok (u256Val n)

private theorem twoSlot_storeV {st : State} {idV idN : Nat} {v n w : U256}
    (hs : TwoSlotState st idV idN v n) :
    ∃ st', Memory.store st (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) (u256Val w) = .ok st' ∧
      TwoSlotState st' idV idN w n ∧
      (∀ id, id ≠ idV → st'.heap.lookup id = st.heap.lookup id) := by
  rcases hs.hcV with ⟨cV, hlV, htV, hwV, hstV⟩
  obtain ⟨st', cV', hstore, hval, _, _, hlV', htV', hwV', hstV', hloadV', hoth⟩ :=
    store_u256_root_ok st idV cV w hs.hvalid hlV htV hwV
  rcases hs.hcN with ⟨cN, hlN, htN, hwN, hstN⟩
  refine ⟨st', hstore, ⟨hval, hs.hne,
    ⟨cV', hlV', htV', hwV', by rw [hstV', hstV]⟩,
    ⟨cN, by rw [hoth idN (Ne.symm hs.hne), hlN], htN, hwN, hstN⟩,
    hloadV',
    by rw [Memory.load_eq_of_lookup st st' true false u256Ty ⟨idN, 0⟩ (hoth idN (Ne.symm hs.hne))]; exact hs.hlN⟩,
    hoth⟩

private theorem twoSlot_storeN {st : State} {idV idN : Nat} {v n w : U256}
    (hs : TwoSlotState st idV idN v n) :
    ∃ st', Memory.store st (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) (u256Val w) = .ok st' ∧
      TwoSlotState st' idV idN v w ∧
      (∀ id, id ≠ idN → st'.heap.lookup id = st.heap.lookup id) := by
  rcases hs.hcN with ⟨cN, hlN, htN, hwN, hstN⟩
  obtain ⟨st', cN', hstore, hval, _, _, hlN', htN', hwN', hstN', hloadN', hoth⟩ :=
    store_u256_root_ok st idN cN w hs.hvalid hlN htN hwN
  rcases hs.hcV with ⟨cV, hlV, htV, hwV, hstV⟩
  refine ⟨st', hstore, ⟨hval, hs.hne,
    ⟨cV, by rw [hoth idV hs.hne, hlV], htV, hwV, hstV⟩,
    ⟨cN', hlN', htN', hwN', by rw [hstN', hstN]⟩,
    by rw [Memory.load_eq_of_lookup st st' true false u256Ty ⟨idV, 0⟩ (hoth idV hs.hne)]; exact hs.hlV,
    hloadN'⟩,
    hoth⟩

private theorem alloc_two_slots (st : State) (wV wN : U256)
    (hvalid : st.valid = true)
    (hpos : 0 < st.nextAddress) (hroom : st.nextAddress + 112 < Memory.addressLimit) :
    ∃ stA1 stS1 stA2 stS2,
      Memory.allocate st u256Ty = .ok (.pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩, stA1) ∧
      Memory.store stA1 (.pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩) (u256Val wV) = .ok stS1 ∧
      Memory.allocate stS1 u256Ty = .ok (.pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩, stA2) ∧
      Memory.store stA2 (.pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩) (u256Val wN) = .ok stS2 ∧
      TwoSlotState stS2 st.nextId (st.nextId + 1) wV wN ∧
      HeapBoundedBy stS2.heap st.nextId st.nextAddress ∧
      (∀ id, id < st.nextId → stS2.heap.lookup id = st.heap.lookup id) := by
  have hb0 := heapBoundedBy_of_valid st hvalid
  obtain ⟨stA1, ha1, hvA1, hidA1, hadrA1, hposA1, ⟨c1, hl1, ht1, hw1, hst1⟩, hoA1⟩ :=
    alloc_u256_ok st hvalid hpos (by omega)
  have hbA1 := heapBoundedBy_of_alloc hb0 (Nat.le_refl _) ha1
  obtain ⟨stS1, c1', hs1, hvS1, hidS1, hadrS1, hl1', ht1', hw1', hst1', hload1, hoS1⟩ :=
    store_u256_root_ok stA1 st.nextId c1 wV hvA1 hl1 ht1 hw1
  have hbS1 := heapBoundedBy_of_store hbA1 hs1
  have hid1 : stS1.nextId = st.nextId + 1 := by omega
  obtain ⟨stA2, ha2, hvA2, hidA2, hadrA2, hposA2, ⟨c2, hl2, ht2, hw2, hst2⟩, hoA2⟩ :=
    alloc_u256_ok stS1 hvS1 (by omega) (by omega)
  have hbA2 := heapBoundedBy_of_alloc hbS1 (by omega) ha2
  rw [hid1] at ha2 hl2 hoA2
  obtain ⟨stS2, c2', hs2, hvS2, hidS2, hadrS2, hl2', ht2', hw2', hst2', hload2, hoS2⟩ :=
    store_u256_root_ok stA2 (st.nextId + 1) c2 wN hvA2 hl2 ht2 hw2
  have hbS2 := heapBoundedBy_of_store hbA2 hs2
  have hpres_id1 : stS2.heap.lookup st.nextId = stS1.heap.lookup st.nextId := by
    rw [hoS2 _ (by omega), hoA2 _ (by omega)]
  refine ⟨stA1, stS1, stA2, stS2, ha1, hs1, ha2, hs2,
    ⟨hvS2, by omega,
      ⟨c1', by rw [hpres_id1, hl1'], ht1', hw1', by rw [hst1', hst1]⟩,
      ⟨c2', hl2', ht2', hw2', by rw [hst2', hst2]⟩,
      by rw [Memory.load_eq_of_lookup stS1 stS2 true false u256Ty ⟨st.nextId, 0⟩ hpres_id1]; exact hload1,
      hload2⟩,
    hbS2, ?_⟩
  intro id hlt
  rw [hoS2 id (by omega), hoA2 id (by omega), hoS1 id (by omega), hoA1 id (by omega)]

/-! ## Forward-segment CLZ block combinators (shared by `fn_opClz` and `fn_opExpByteLen`) -/

private theorem mc_clz_step_seg {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {blkId b1 b2 b3 b4 b5 b6 b7 b8 b9 vSlotId nSlotId : Nat}
    {shift k : Nat} {next : Code}
    {idV idN cursor : Nat} {v n : U256}
    (hshift : shift < 256) (hk : k < 256) (hn_bound : n.toNat + k < 2 ^ 256)
    (hslot : TwoSlotState st idV idN v n)
    (hb : HeapBoundedBy st.heap mark cursor)
    (hidV_ge : mark ≤ idV) (hidN_ge : mark ≤ idN)
    (hv_env : env vSlotId = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩))
    (hn_env : env nSlotId = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩))
    (hne_b1 : vSlotId ≠ b1 ∧ nSlotId ≠ b1)
    (hne_b2 : vSlotId ≠ b2 ∧ nSlotId ≠ b2)
    (hne_b3 : vSlotId ≠ b3 ∧ nSlotId ≠ b3)
    (hne_b4 : vSlotId ≠ b4 ∧ nSlotId ≠ b4)
    (hne_b5 : vSlotId ≠ b5 ∧ nSlotId ≠ b5)
    (hne_b6 : vSlotId ≠ b6 ∧ nSlotId ≠ b6)
    (hne_b7 : vSlotId ≠ b7 ∧ nSlotId ≠ b7)
    (hne_b8 : vSlotId ≠ b8 ∧ nSlotId ≠ b8)
    (hne_b9 : vSlotId ≠ b9 ∧ nSlotId ≠ b9)
    (hne_blk : vSlotId ≠ blkId ∧ nSlotId ≠ blkId) :
    ∃ env' st',
      Steps prog
        (.suspended ⟨⟨retTy, mark, args, ⟨
          .block blkId (.scalar .unit) (
            .bind b1 u256Ty (.memory (.load (.local vSlotId))) <|
            .bind b2 u256Ty (.memory (.scalar (.shiftRight (.local b1) (.constant (.int false 8 shift))))) <|
            .bind b3 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local b2) (.constant (.int false 256 0))))) <|
            .branch (.local b3)
              (.bind b4 u256Ty (.memory (.load (.local nSlotId))) <|
               .bind b5 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local b4) (.constant (.int false 256 k))))) <|
               .bind b6 (.scalar .unit) (.memory (.store (.local nSlotId) (.local b5))) <|
               .bind b7 u256Ty (.memory (.load (.local vSlotId))) <|
               .bind b8 u256Ty (.memory (.scalar (.shiftLeft (.local b7) (.constant (.int false 8 k))))) <|
               .bind b9 (.scalar .unit) (.memory (.store (.local vSlotId) (.local b8))) <|
               .jump blkId (.constant (.scalar .unit)))
              (.jump blkId (.constant (.scalar .unit)))
          ) next, env, st, frames⟩⟩, callers, policy⟩)
        (.suspended ⟨⟨retTy, mark, args, ⟨next, env', st', frames⟩⟩, callers, policy⟩) ∧
      env' vSlotId = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩) ∧
      env' nSlotId = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) ∧
      TwoSlotState st' idV idN (clzStep shift k v n).1 (clzStep shift k v n).2 ∧
      HeapBoundedBy st'.heap mark cursor ∧
      PreservesHeapBounds st st' ∧
      (∀ id < mark, st'.heap.lookup id = st.heap.lookup id) := by
  let pV : Value := .pointer (.pointer true false u256Ty) ⟨idV, 0⟩
  let pN : Value := .pointer (.pointer true false u256Ty) ⟨idN, 0⟩
  let env1 := env.set b1 (u256Val v)
  let env2 := env1.set b2 (u256Val (v >>> shift))
  by_cases hcond : v >>> shift = 0
  · have hcmp : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local b2) (.constant (.int false 256 0)))).eval args env2 st =
        (.ok (.scalar (.bool true)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 b2 _)) (u256_scalar_valid _))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp [Scalar.Comparison.eval, hcond])
    let env3 := env2.set b3 (.scalar (.bool true))
    let n' := BitVec.ofNat 256 (n.toNat + k)
    have hn'_nat : n'.toNat = n.toNat + k := by
      simp [n', BitVec.toNat_ofNat, Nat.mod_eq_of_lt hn_bound]
    let v' := v <<< k
    have hclz : clzStep shift k v n = (v', n') := by simp [clzStep, hcond, v', n']
    obtain ⟨st1, hst1, hslot1, hoth1⟩ := twoSlot_storeN (w := n') hslot
    have hb1 := heapBoundedBy_of_store hb hst1
    obtain ⟨st2, hst2, hslot2, hoth2⟩ := twoSlot_storeV (w := v') hslot1
    have hb2 := heapBoundedBy_of_store hb1 hst2
    have hpn3 : env3 nSlotId = some pN := by
      dsimp only [env3, env2, env1]
      rw [env_set_ne _ _ _ _ hne_b3.2, env_set_ne _ _ _ _ hne_b2.2, env_set_ne _ _ _ _ hne_b1.2]; exact hn_env
    have hpv3 : env3 vSlotId = some pV := by
      dsimp only [env3, env2, env1]
      rw [env_set_ne _ _ _ _ hne_b3.1, env_set_ne _ _ _ _ hne_b2.1, env_set_ne _ _ _ _ hne_b1.1]; exact hv_env
    let env4 := env3.set b4 (u256Val n)
    let env5 := env4.set b5 (u256Val n')
    let env6 := env5.set b6 (.scalar .unit)
    let env7 := env6.set b7 (u256Val v)
    let env8 := env7.set b8 (u256Val v')
    let env9 := env8.set b9 (.scalar .unit)
    have hadd5 : (MemoryAir.Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local b4) (.constant (.int false 256 k)))).eval args env4 st =
        (.ok (u256Val n'), st) :=
      prim_arith_unchecked_eval (op := .add) (w := 256) (a := (n.toNat : Nat)) (b := (k : Nat)) (c := (n'.toNat : Nat))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env3 b4 _)) (u256_scalar_valid n))
        (scalar_ref_const_eval (scalar_valid_of_nat (w := 256) (by omega)))
        (by simp [Scalar.Arithmetic.eval, hn'_nat]) (by omega) (by exact_mod_cast n'.isLt)
    have hpn5 : env5 nSlotId = some pN := by
      dsimp only [env5, env4]; rw [env_set_ne _ _ _ _ hne_b5.2, env_set_ne _ _ _ _ hne_b4.2]; exact hpn3
    have hpv6 : env6 vSlotId = some pV := by
      dsimp only [env6, env5, env4]; rw [env_set_ne _ _ _ _ hne_b6.1, env_set_ne _ _ _ _ hne_b5.1, env_set_ne _ _ _ _ hne_b4.1]; exact hpv3
    have hpv8 : env8 vSlotId = some pV := by
      dsimp only [env8, env7]; rw [env_set_ne _ _ _ _ hne_b8.1, env_set_ne _ _ _ _ hne_b7.1]; exact hpv6
    refine ⟨env9.set blkId (.scalar .unit), st2, ?_,
      by dsimp only [env9]; rw [env_set_ne _ _ _ _ hne_blk.1, env_set_ne _ _ _ _ hne_b9.1]; exact hpv8,
      by dsimp only [env9, env8, env7, env6]; rw [env_set_ne _ _ _ _ hne_blk.2, env_set_ne _ _ _ _ hne_b9.2, env_set_ne _ _ _ _ hne_b8.2,
          env_set_ne _ _ _ _ hne_b7.2, env_set_ne _ _ _ _ hne_b6.2]; exact hpn5,
      by rw [hclz]; exact hslot2, hb2,
      preservesHeapBounds_trans (preservesHeapBounds_of_store hst1) (preservesHeapBounds_of_store hst2),
      fun id hid => by rw [hoth2 id (by omega), hoth1 id (by omega)]⟩
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval hv_env (ptr_val_valid _ _ _ _)) hslot.hlV) (u256_val_hasType v)
    apply mc_bind (prim_u256_shr_eval hshift
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env b1 _)) (u256_scalar_valid v))
      (scalar_ref_const_eval (u8_scalar_valid hshift))) (u256_val_hasType _)
    apply mc_bind hcmp (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self env2 b3 _) (bool_val_valid true))
    apply mc_bind (prim_load_eval (ref_local_eval hpn3 (ptr_val_valid _ _ _ _)) hslot.hlN) (u256_val_hasType n)
    apply mc_bind hadd5 (u256_val_hasType n')
    apply mc_bind (prim_store_eval (ref_local_eval hpn5 (ptr_val_valid _ _ _ _))
      (ref_local_eval (env_set_self env4 b5 _) (u256_val_valid n')) hst1) unit_val_hasType
    apply mc_bind (prim_load_eval (ref_local_eval hpv6 (ptr_val_valid _ _ _ _)) hslot1.hlV) (u256_val_hasType v)
    apply mc_bind (prim_u256_shl_eval hk
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env6 b7 _)) (u256_scalar_valid v))
      (scalar_ref_const_eval (u8_scalar_valid hk))) (u256_val_hasType v')
    apply mc_bind (prim_store_eval (ref_local_eval hpv8 (ptr_val_valid _ _ _ _))
      (ref_local_eval (env_set_self env7 b8 _) (u256_val_valid v')) hst2) unit_val_hasType
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _
  · have hnz : (v >>> shift).toNat ≠ 0 := fun h => hcond (BitVec.eq_of_toNat_eq h)
    have hcmp : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local b2) (.constant (.int false 256 0)))).eval args env2 st =
        (.ok (.scalar (.bool false)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 b2 _)) (u256_scalar_valid _))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by exact_mod_cast hnz))
    let env3 := env2.set b3 (.scalar (.bool false))
    have hclz : clzStep shift k v n = (v, n) := by simp only [clzStep, hcond, ↓reduceIte]
    refine ⟨env3.set blkId (.scalar .unit), st, ?_,
      by dsimp only [env3, env2, env1]; rw [env_set_ne _ _ _ _ hne_blk.1, env_set_ne _ _ _ _ hne_b3.1,
          env_set_ne _ _ _ _ hne_b2.1, env_set_ne _ _ _ _ hne_b1.1]; exact hv_env,
      by dsimp only [env3, env2, env1]; rw [env_set_ne _ _ _ _ hne_blk.2, env_set_ne _ _ _ _ hne_b3.2,
          env_set_ne _ _ _ _ hne_b2.2, env_set_ne _ _ _ _ hne_b1.2]; exact hn_env,
      by rw [hclz]; exact hslot, hb, preservesHeapBounds_refl st, fun _ _ => rfl⟩
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval hv_env (ptr_val_valid _ _ _ _)) hslot.hlV) (u256_val_hasType v)
    apply mc_bind (prim_u256_shr_eval hshift
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env b1 _)) (u256_scalar_valid v))
      (scalar_ref_const_eval (u8_scalar_valid hshift))) (u256_val_hasType _)
    apply mc_bind hcmp (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self env2 b3 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _

private theorem mc_clz_last_step_seg {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {blkId b1 b2 b3 b4 b5 b6 vSlotId nSlotId : Nat}
    {next : Code}
    {idV idN cursor : Nat} {v n : U256}
    (hn_bound : n.toNat + 1 < 2 ^ 256)
    (hslot : TwoSlotState st idV idN v n)
    (hb : HeapBoundedBy st.heap mark cursor)
    (hidN_ge : mark ≤ idN)
    (hv_env : env vSlotId = some (.pointer (.pointer true false u256Ty) ⟨idV, 0⟩))
    (hn_env : env nSlotId = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩))
    (hne_b1 : nSlotId ≠ b1) (hne_b2 : nSlotId ≠ b2) (hne_b3 : nSlotId ≠ b3)
    (hne_b4 : nSlotId ≠ b4) (hne_b5 : nSlotId ≠ b5) (hne_b6 : nSlotId ≠ b6)
    (hne_blk : nSlotId ≠ blkId) :
    ∃ env' st',
      Steps prog
        (.suspended ⟨⟨retTy, mark, args, ⟨
          .block blkId (.scalar .unit) (
            .bind b1 u256Ty (.memory (.load (.local vSlotId))) <|
            .bind b2 u256Ty (.memory (.scalar (.shiftRight (.local b1) (.constant (.int false 8 255))))) <|
            .bind b3 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local b2) (.constant (.int false 256 0))))) <|
            .branch (.local b3)
              (.bind b4 u256Ty (.memory (.load (.local nSlotId))) <|
               .bind b5 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local b4) (.constant (.int false 256 1))))) <|
               .bind b6 (.scalar .unit) (.memory (.store (.local nSlotId) (.local b5))) <|
               .jump blkId (.constant (.scalar .unit)))
              (.jump blkId (.constant (.scalar .unit)))
          ) next, env, st, frames⟩⟩, callers, policy⟩)
        (.suspended ⟨⟨retTy, mark, args, ⟨next, env', st', frames⟩⟩, callers, policy⟩) ∧
      env' nSlotId = some (.pointer (.pointer true false u256Ty) ⟨idN, 0⟩) ∧
      TwoSlotState st' idV idN v (clzLastStep v n) ∧
      HeapBoundedBy st'.heap mark cursor ∧
      PreservesHeapBounds st st' ∧
      (∀ id < mark, st'.heap.lookup id = st.heap.lookup id) := by
  let pN : Value := .pointer (.pointer true false u256Ty) ⟨idN, 0⟩
  let env1 := env.set b1 (u256Val v)
  let env2 := env1.set b2 (u256Val (v >>> 255))
  by_cases hcond : v >>> 255 = 0
  · have hcmp : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local b2) (.constant (.int false 256 0)))).eval args env2 st =
        (.ok (.scalar (.bool true)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 b2 _)) (u256_scalar_valid _))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp [Scalar.Comparison.eval, hcond])
    let env3 := env2.set b3 (.scalar (.bool true))
    let n' := BitVec.ofNat 256 (n.toNat + 1)
    have hn'_nat : n'.toNat = n.toNat + 1 := by
      simp [n', BitVec.toNat_ofNat, Nat.mod_eq_of_lt hn_bound]
    have hlast : clzLastStep v n = n' := by simp [clzLastStep, hcond, n']
    obtain ⟨st1, hst1, hslot1, hoth1⟩ := twoSlot_storeN (w := n') hslot
    have hb1 := heapBoundedBy_of_store hb hst1
    have hpn3 : env3 nSlotId = some pN := by
      dsimp only [env3, env2, env1]; rw [env_set_ne _ _ _ _ hne_b3, env_set_ne _ _ _ _ hne_b2, env_set_ne _ _ _ _ hne_b1]; exact hn_env
    let env4 := env3.set b4 (u256Val n)
    let env5 := env4.set b5 (u256Val n')
    let env6 := env5.set b6 (.scalar .unit)
    have hadd5 : (MemoryAir.Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local b4) (.constant (.int false 256 1)))).eval args env4 st =
        (.ok (u256Val n'), st) :=
      prim_arith_unchecked_eval (op := .add) (w := 256) (a := (n.toNat : Nat)) (b := (1 : Nat)) (c := (n'.toNat : Nat))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env3 b4 _)) (u256_scalar_valid n))
        (scalar_ref_const_eval (u256_scalar_valid 1))
        (by simp [Scalar.Arithmetic.eval, hn'_nat]) (by omega) (by exact_mod_cast n'.isLt)
    have hpn5 : env5 nSlotId = some pN := by
      dsimp only [env5, env4]; rw [env_set_ne _ _ _ _ hne_b5, env_set_ne _ _ _ _ hne_b4]; exact hpn3
    refine ⟨env6.set blkId (.scalar .unit), st1, ?_,
      by dsimp only [env6]; rw [env_set_ne _ _ _ _ hne_blk, env_set_ne _ _ _ _ hne_b6]; exact hpn5,
      by rw [hlast]; exact hslot1, hb1, preservesHeapBounds_of_store hst1, fun id hid => hoth1 id (by omega)⟩
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval hv_env (ptr_val_valid _ _ _ _)) hslot.hlV) (u256_val_hasType v)
    apply mc_bind (prim_u256_shr_eval (by decide)
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env b1 _)) (u256_scalar_valid v))
      (scalar_ref_const_eval (u8_scalar_valid (by decide)))) (u256_val_hasType _)
    apply mc_bind hcmp (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self env2 b3 _) (bool_val_valid true))
    apply mc_bind (prim_load_eval (ref_local_eval hpn3 (ptr_val_valid _ _ _ _)) hslot.hlN) (u256_val_hasType n)
    apply mc_bind hadd5 (u256_val_hasType n')
    apply mc_bind (prim_store_eval (ref_local_eval hpn5 (ptr_val_valid _ _ _ _))
      (ref_local_eval (env_set_self env4 b5 _) (u256_val_valid n')) hst1) unit_val_hasType
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _
  · have hnz : (v >>> 255).toNat ≠ 0 := fun h => hcond (BitVec.eq_of_toNat_eq h)
    have hcmp : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local b2) (.constant (.int false 256 0)))).eval args env2 st =
        (.ok (.scalar (.bool false)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 b2 _)) (u256_scalar_valid _))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by exact_mod_cast hnz))
    let env3 := env2.set b3 (.scalar (.bool false))
    have hlast : clzLastStep v n = n := by simp only [clzLastStep, hcond, ↓reduceIte]
    refine ⟨env3.set blkId (.scalar .unit), st, ?_,
      by dsimp only [env3, env2, env1]; rw [env_set_ne _ _ _ _ hne_blk, env_set_ne _ _ _ _ hne_b3,
          env_set_ne _ _ _ _ hne_b2, env_set_ne _ _ _ _ hne_b1]; exact hn_env,
      by rw [hlast]; exact hslot, hb, preservesHeapBounds_refl st, fun _ _ => rfl⟩
    apply mc_block
    apply mc_bind (prim_load_eval (ref_local_eval hv_env (ptr_val_valid _ _ _ _)) hslot.hlV) (u256_val_hasType v)
    apply mc_bind (prim_u256_shr_eval (by decide)
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env b1 _)) (u256_scalar_valid v))
      (scalar_ref_const_eval (u8_scalar_valid (by decide)))) (u256_val_hasType _)
    apply mc_bind hcmp (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self env2 b3 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    exact Steps.refl _

private theorem clzStep_snd_le {shift k : Nat} {v n : U256} (h : n.toNat + k < 2 ^ 256) :
    (clzStep shift k v n).2.toNat ≤ n.toNat + k := by
  unfold clzStep
  split
  · simp [BitVec.toNat_ofNat, Nat.mod_eq_of_lt h]
  · dsimp only; omega

/-! ## 1. `fn_opClz` (id 11) <-> `EthLib.Execution.Evm.countLeadingZeros` -/

theorem call_opClz (st : State) (x : U256)
    (hvalid : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 112 < Memory.addressLimit) :
    ∃ after,
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_opClz [u256Val x] st .reuse)
        (.finished (.ok (u256Val (EthLib.Execution.Evm.countLeadingZeros x))) after) ∧
      after.valid = true ∧
      0 < after.nextAddress ∧
      after.nextAddress ≤ max 8 st.nextAddress ∧
      PreservesHeapBounds st after ∧
      (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  let args : List Value := [u256Val x]
  have hacc : Generated.fn_opClz.accepts args st = true := by
    simp [Function.accepts, Generated.fn_opClz, args, hvalid, u256_val_hasType]
  by_cases hx0 : x = 0
  · subst hx0
    let after := Memory.cleanupReusing st.nextId st
    refine ⟨after, ?_, Memory.cleanupReusing_valid st st.nextId hvalid,
      cleanupReusing_nextAddress_pos st.nextId st,
      cleanupReusing_nextAddress_le (heapBoundedBy_of_valid st hvalid),
      preservesHeapBounds_of_cleanupReusing st st.nextId,
      fun id hid => cleanupReusing_lookup_lt st st.nextId id hid⟩
    have hclz0 : EthLib.Execution.Evm.countLeadingZeros (0 : U256) = BitVec.ofNat 256 256 := by decide
    rw [hclz0]
    apply mc_start (fn := Generated.fn_opClz) rfl hacc
    dsimp only [Generated.fn_opClz]
    let envInit0 : MemoryAir.Env := fun _ => none
    let env0 := envInit0.set 0 (u256Val 0)
    have hcmp3 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 0) (.constant (.int false 256 0)))).eval args env0 st =
        (.ok (.scalar (.bool true)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self _ 0 _)) (u256_scalar_valid 0))
        (scalar_ref_const_eval (u256_scalar_valid 0)) (by decide)
    let env3 := env0.set 3 (.scalar (.bool true))
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType 0)
    apply mc_block
    apply mc_block
    apply mc_bind hcmp3 (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self env0 3 _) (bool_val_valid true))
    apply mc_jump_miss1 (ref_const_eval (u256_val_valid (BitVec.ofNat 256 256))) (by decide) (u256_val_hasType (BitVec.ofNat 256 256))
    exact mc_ret_top (ref_local_eval (env_set_self env3 1 _) (u256_val_valid (BitVec.ofNat 256 256))) (u256_val_hasType (BitVec.ofNat 256 256))
  · have hx_nz : x.toNat ≠ 0 := fun h => hx0 (BitVec.eq_of_toNat_eq h)
    obtain ⟨stA1, stS1, stA2, stS2, ha1, hs1, ha2, hs2, hslot0, hb0, hpres0⟩ :=
      alloc_two_slots st x 0 hvalid hpos hroom
    let pV : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩
    let pN : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩
    let envInit : MemoryAir.Env := fun _ => none
    let env0 := envInit.set 0 (u256Val x)
    let env3 := env0.set 3 (.scalar (.bool false))
    let env2 := env3.set 2 (.scalar .unit)
    let env7 := env2.set 7 pV
    let env8 := env7.set 8 (.scalar .unit)
    let env10 := env8.set 10 pN
    let env11 := env10.set 11 (.scalar .unit)
    have hcmp3 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 0) (.constant (.int false 256 0)))).eval args env0 st =
        (.ok (.scalar (.bool false)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self envInit 0 _)) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
    let p1 := clzStep 128 128 x 0
    let p2 := clzStep 192 64 p1.1 p1.2
    let p3 := clzStep 224 32 p2.1 p2.2
    let p4 := clzStep 240 16 p3.1 p3.2
    let p5 := clzStep 248 8 p4.1 p4.2
    let p6 := clzStep 252 4 p5.1 p5.2
    let p7 := clzStep 254 2 p6.1 p6.2
    let finalN := clzLastStep p7.1 p7.2
    have hfin_eq : finalN = EthLib.Execution.Evm.countLeadingZeros x := by
      rw [← clzAlgo_eq_ethlib]; unfold clzAlgo; simp only [hx0, ↓reduceIte]; rfl
    have hp1_le : p1.2.toNat ≤ 128 := by simpa [p1] using clzStep_snd_le (shift := 128) (k := 128) (v := x) (n := 0) (by decide)
    have hp2_le : p2.2.toNat ≤ 192 := by have := clzStep_snd_le (shift := 192) (k := 64) (v := p1.1) (n := p1.2) (by omega); dsimp only [p2]; omega
    have hp3_le : p3.2.toNat ≤ 224 := by have := clzStep_snd_le (shift := 224) (k := 32) (v := p2.1) (n := p2.2) (by omega); dsimp only [p3]; omega
    have hp4_le : p4.2.toNat ≤ 240 := by have := clzStep_snd_le (shift := 240) (k := 16) (v := p3.1) (n := p3.2) (by omega); dsimp only [p4]; omega
    have hp5_le : p5.2.toNat ≤ 248 := by have := clzStep_snd_le (shift := 248) (k := 8) (v := p4.1) (n := p4.2) (by omega); dsimp only [p5]; omega
    have hp6_le : p6.2.toNat ≤ 252 := by have := clzStep_snd_le (shift := 252) (k := 4) (v := p5.1) (n := p5.2) (by omega); dsimp only [p6]; omega
    have hp7_le : p7.2.toNat ≤ 254 := by have := clzStep_snd_le (shift := 254) (k := 2) (v := p6.1) (n := p6.2) (by omega); dsimp only [p7]; omega
    let fr1 : List (Control.Machine.Frame Ty Prim MemoryAir.Ref) := [.block 1 u256Ty (.ret (.local 1))]
    let tailCode : Code := .bind 113 u256Ty (.memory (.load (.local 10))) (.jump 1 (.local 113))
    let c103 : Code :=
      .block 103 (.scalar .unit) (
        .bind 104 u256Ty (.memory (.load (.local 7))) <|
        .bind 105 u256Ty (.memory (.scalar (.shiftRight (.local 104) (.constant (.int false 8 255))))) <|
        .bind 106 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 105) (.constant (.int false 256 0))))) <|
        .branch (.local 106)
          (.bind 107 u256Ty (.memory (.load (.local 10))) <|
           .bind 108 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 107) (.constant (.int false 256 1))))) <|
           .bind 109 (.scalar .unit) (.memory (.store (.local 10) (.local 108))) <|
           .jump 103 (.constant (.scalar .unit)))
          (.jump 103 (.constant (.scalar .unit)))
      ) tailCode
    let c90 : Code :=
      .block 90 (.scalar .unit) (
        .bind 91 u256Ty (.memory (.load (.local 7))) <|
        .bind 92 u256Ty (.memory (.scalar (.shiftRight (.local 91) (.constant (.int false 8 254))))) <|
        .bind 93 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 92) (.constant (.int false 256 0))))) <|
        .branch (.local 93)
          (.bind 94 u256Ty (.memory (.load (.local 10))) <|
           .bind 95 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 94) (.constant (.int false 256 2))))) <|
           .bind 96 (.scalar .unit) (.memory (.store (.local 10) (.local 95))) <|
           .bind 97 u256Ty (.memory (.load (.local 7))) <|
           .bind 98 u256Ty (.memory (.scalar (.shiftLeft (.local 97) (.constant (.int false 8 2))))) <|
           .bind 99 (.scalar .unit) (.memory (.store (.local 7) (.local 98))) <|
           .jump 90 (.constant (.scalar .unit)))
          (.jump 90 (.constant (.scalar .unit)))
      ) c103
    let c77 : Code :=
      .block 77 (.scalar .unit) (
        .bind 78 u256Ty (.memory (.load (.local 7))) <|
        .bind 79 u256Ty (.memory (.scalar (.shiftRight (.local 78) (.constant (.int false 8 252))))) <|
        .bind 80 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 79) (.constant (.int false 256 0))))) <|
        .branch (.local 80)
          (.bind 81 u256Ty (.memory (.load (.local 10))) <|
           .bind 82 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 81) (.constant (.int false 256 4))))) <|
           .bind 83 (.scalar .unit) (.memory (.store (.local 10) (.local 82))) <|
           .bind 84 u256Ty (.memory (.load (.local 7))) <|
           .bind 85 u256Ty (.memory (.scalar (.shiftLeft (.local 84) (.constant (.int false 8 4))))) <|
           .bind 86 (.scalar .unit) (.memory (.store (.local 7) (.local 85))) <|
           .jump 77 (.constant (.scalar .unit)))
          (.jump 77 (.constant (.scalar .unit)))
      ) c90
    let c64 : Code :=
      .block 64 (.scalar .unit) (
        .bind 65 u256Ty (.memory (.load (.local 7))) <|
        .bind 66 u256Ty (.memory (.scalar (.shiftRight (.local 65) (.constant (.int false 8 248))))) <|
        .bind 67 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 66) (.constant (.int false 256 0))))) <|
        .branch (.local 67)
          (.bind 68 u256Ty (.memory (.load (.local 10))) <|
           .bind 69 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 68) (.constant (.int false 256 8))))) <|
           .bind 70 (.scalar .unit) (.memory (.store (.local 10) (.local 69))) <|
           .bind 71 u256Ty (.memory (.load (.local 7))) <|
           .bind 72 u256Ty (.memory (.scalar (.shiftLeft (.local 71) (.constant (.int false 8 8))))) <|
           .bind 73 (.scalar .unit) (.memory (.store (.local 7) (.local 72))) <|
           .jump 64 (.constant (.scalar .unit)))
          (.jump 64 (.constant (.scalar .unit)))
      ) c77
    let c51 : Code :=
      .block 51 (.scalar .unit) (
        .bind 52 u256Ty (.memory (.load (.local 7))) <|
        .bind 53 u256Ty (.memory (.scalar (.shiftRight (.local 52) (.constant (.int false 8 240))))) <|
        .bind 54 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 53) (.constant (.int false 256 0))))) <|
        .branch (.local 54)
          (.bind 55 u256Ty (.memory (.load (.local 10))) <|
           .bind 56 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 55) (.constant (.int false 256 16))))) <|
           .bind 57 (.scalar .unit) (.memory (.store (.local 10) (.local 56))) <|
           .bind 58 u256Ty (.memory (.load (.local 7))) <|
           .bind 59 u256Ty (.memory (.scalar (.shiftLeft (.local 58) (.constant (.int false 8 16))))) <|
           .bind 60 (.scalar .unit) (.memory (.store (.local 7) (.local 59))) <|
           .jump 51 (.constant (.scalar .unit)))
          (.jump 51 (.constant (.scalar .unit)))
      ) c64
    let c38 : Code :=
      .block 38 (.scalar .unit) (
        .bind 39 u256Ty (.memory (.load (.local 7))) <|
        .bind 40 u256Ty (.memory (.scalar (.shiftRight (.local 39) (.constant (.int false 8 224))))) <|
        .bind 41 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 40) (.constant (.int false 256 0))))) <|
        .branch (.local 41)
          (.bind 42 u256Ty (.memory (.load (.local 10))) <|
           .bind 43 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 42) (.constant (.int false 256 32))))) <|
           .bind 44 (.scalar .unit) (.memory (.store (.local 10) (.local 43))) <|
           .bind 45 u256Ty (.memory (.load (.local 7))) <|
           .bind 46 u256Ty (.memory (.scalar (.shiftLeft (.local 45) (.constant (.int false 8 32))))) <|
           .bind 47 (.scalar .unit) (.memory (.store (.local 7) (.local 46))) <|
           .jump 38 (.constant (.scalar .unit)))
          (.jump 38 (.constant (.scalar .unit)))
      ) c51
    let c25 : Code :=
      .block 25 (.scalar .unit) (
        .bind 26 u256Ty (.memory (.load (.local 7))) <|
        .bind 27 u256Ty (.memory (.scalar (.shiftRight (.local 26) (.constant (.int false 8 192))))) <|
        .bind 28 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 27) (.constant (.int false 256 0))))) <|
        .branch (.local 28)
          (.bind 29 u256Ty (.memory (.load (.local 10))) <|
           .bind 30 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 29) (.constant (.int false 256 64))))) <|
           .bind 31 (.scalar .unit) (.memory (.store (.local 10) (.local 30))) <|
           .bind 32 u256Ty (.memory (.load (.local 7))) <|
           .bind 33 u256Ty (.memory (.scalar (.shiftLeft (.local 32) (.constant (.int false 8 64))))) <|
           .bind 34 (.scalar .unit) (.memory (.store (.local 7) (.local 33))) <|
           .jump 25 (.constant (.scalar .unit)))
          (.jump 25 (.constant (.scalar .unit)))
      ) c38
    let c12 : Code :=
      .block 12 (.scalar .unit) (
        .bind 13 u256Ty (.memory (.load (.local 7))) <|
        .bind 14 u256Ty (.memory (.scalar (.shiftRight (.local 13) (.constant (.int false 8 128))))) <|
        .bind 15 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 14) (.constant (.int false 256 0))))) <|
        .branch (.local 15)
          (.bind 16 u256Ty (.memory (.load (.local 10))) <|
           .bind 17 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 16) (.constant (.int false 256 128))))) <|
           .bind 18 (.scalar .unit) (.memory (.store (.local 10) (.local 17))) <|
           .bind 19 u256Ty (.memory (.load (.local 7))) <|
           .bind 20 u256Ty (.memory (.scalar (.shiftLeft (.local 19) (.constant (.int false 8 128))))) <|
           .bind 21 (.scalar .unit) (.memory (.store (.local 7) (.local 20))) <|
           .jump 12 (.constant (.scalar .unit)))
          (.jump 12 (.constant (.scalar .unit)))
      ) c25
    obtain ⟨e1, s1, hst1, hv1, hn1, hsl1, hb1, hpb1, hp1⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u256Ty) (mark := st.nextId)
        (args := args) (env := env11) (st := stS2) (frames := fr1) (callers := []) (policy := .reuse)
        (blkId := 12) (b1 := 13) (b2 := 14) (b3 := 15) (b4 := 16) (b5 := 17) (b6 := 18)
        (b7 := 19) (b8 := 20) (b9 := 21) (vSlotId := 7) (nSlotId := 10)
        (shift := 128) (k := 128) (next := c25) (by decide) (by decide) (by decide)
        hslot0 hb0 (Nat.le_refl _) (by omega)
        (by simp [env11, env10, env8, env7, pV, env_set_ne, env_set_self])
        (by simp [env11, env10, pN, env_set_ne, env_set_self])
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s1 st.nextId (st.nextId + 1) p1.1 p1.2 at hsl1
    obtain ⟨e2, s2, hst2, hv2, hn2, hsl2, hb2, hpb2, hp2⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u256Ty) (mark := st.nextId)
        (args := args) (env := e1) (st := s1) (frames := fr1) (callers := []) (policy := .reuse)
        (blkId := 25) (b1 := 26) (b2 := 27) (b3 := 28) (b4 := 29) (b5 := 30) (b6 := 31)
        (b7 := 32) (b8 := 33) (b9 := 34) (vSlotId := 7) (nSlotId := 10)
        (shift := 192) (k := 64) (next := c38) (by decide) (by decide) (by omega)
        hsl1 hb1 (Nat.le_refl _) (by omega) hv1 hn1
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s2 st.nextId (st.nextId + 1) p2.1 p2.2 at hsl2
    obtain ⟨e3, s3, hst3, hv3, hn3, hsl3, hb3, hpb3, hp3⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u256Ty) (mark := st.nextId)
        (args := args) (env := e2) (st := s2) (frames := fr1) (callers := []) (policy := .reuse)
        (blkId := 38) (b1 := 39) (b2 := 40) (b3 := 41) (b4 := 42) (b5 := 43) (b6 := 44)
        (b7 := 45) (b8 := 46) (b9 := 47) (vSlotId := 7) (nSlotId := 10)
        (shift := 224) (k := 32) (next := c51) (by decide) (by decide) (by omega)
        hsl2 hb2 (Nat.le_refl _) (by omega) hv2 hn2
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s3 st.nextId (st.nextId + 1) p3.1 p3.2 at hsl3
    obtain ⟨e4, s4, hst4, hv4, hn4, hsl4, hb4, hpb4, hp4⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u256Ty) (mark := st.nextId)
        (args := args) (env := e3) (st := s3) (frames := fr1) (callers := []) (policy := .reuse)
        (blkId := 51) (b1 := 52) (b2 := 53) (b3 := 54) (b4 := 55) (b5 := 56) (b6 := 57)
        (b7 := 58) (b8 := 59) (b9 := 60) (vSlotId := 7) (nSlotId := 10)
        (shift := 240) (k := 16) (next := c64) (by decide) (by decide) (by omega)
        hsl3 hb3 (Nat.le_refl _) (by omega) hv3 hn3
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s4 st.nextId (st.nextId + 1) p4.1 p4.2 at hsl4
    obtain ⟨e5, s5, hst5, hv5, hn5, hsl5, hb5, hpb5, hp5⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u256Ty) (mark := st.nextId)
        (args := args) (env := e4) (st := s4) (frames := fr1) (callers := []) (policy := .reuse)
        (blkId := 64) (b1 := 65) (b2 := 66) (b3 := 67) (b4 := 68) (b5 := 69) (b6 := 70)
        (b7 := 71) (b8 := 72) (b9 := 73) (vSlotId := 7) (nSlotId := 10)
        (shift := 248) (k := 8) (next := c77) (by decide) (by decide) (by omega)
        hsl4 hb4 (Nat.le_refl _) (by omega) hv4 hn4
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s5 st.nextId (st.nextId + 1) p5.1 p5.2 at hsl5
    obtain ⟨e6, s6, hst6, hv6, hn6, hsl6, hb6, hpb6, hp6⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u256Ty) (mark := st.nextId)
        (args := args) (env := e5) (st := s5) (frames := fr1) (callers := []) (policy := .reuse)
        (blkId := 77) (b1 := 78) (b2 := 79) (b3 := 80) (b4 := 81) (b5 := 82) (b6 := 83)
        (b7 := 84) (b8 := 85) (b9 := 86) (vSlotId := 7) (nSlotId := 10)
        (shift := 252) (k := 4) (next := c90) (by decide) (by decide) (by omega)
        hsl5 hb5 (Nat.le_refl _) (by omega) hv5 hn5
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s6 st.nextId (st.nextId + 1) p6.1 p6.2 at hsl6
    obtain ⟨e7, s7, hst7, hv7, hn7, hsl7, hb7, hpb7, hp7⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u256Ty) (mark := st.nextId)
        (args := args) (env := e6) (st := s6) (frames := fr1) (callers := []) (policy := .reuse)
        (blkId := 90) (b1 := 91) (b2 := 92) (b3 := 93) (b4 := 94) (b5 := 95) (b6 := 96)
        (b7 := 97) (b8 := 98) (b9 := 99) (vSlotId := 7) (nSlotId := 10)
        (shift := 254) (k := 2) (next := c103) (by decide) (by decide) (by omega)
        hsl6 hb6 (Nat.le_refl _) (by omega) hv6 hn6
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s7 st.nextId (st.nextId + 1) p7.1 p7.2 at hsl7
    obtain ⟨e8, s8, hst8, hn8, hsl8, hb8, hpb8, hp8⟩ :=
      mc_clz_last_step_seg (prog := Generated.functions) (retTy := u256Ty) (mark := st.nextId)
        (args := args) (env := e7) (st := s7) (frames := fr1) (callers := []) (policy := .reuse)
        (blkId := 103) (b1 := 104) (b2 := 105) (b3 := 106) (b4 := 107) (b5 := 108) (b6 := 109)
        (vSlotId := 7) (nSlotId := 10) (next := tailCode) (by omega)
        hsl7 hb7 (by omega) hv7 hn7
        (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
    let after := Memory.cleanupReusing st.nextId s8
    have hpb_all : PreservesHeapBounds st after :=
      preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha1) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_store hs1) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha2) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_store hs2) <|
      preservesHeapBounds_trans hpb1 <| preservesHeapBounds_trans hpb2 <|
      preservesHeapBounds_trans hpb3 <| preservesHeapBounds_trans hpb4 <|
      preservesHeapBounds_trans hpb5 <| preservesHeapBounds_trans hpb6 <|
      preservesHeapBounds_trans hpb7 <| preservesHeapBounds_trans hpb8 <|
      preservesHeapBounds_of_cleanupReusing s8 st.nextId
    refine ⟨after, ?_, Memory.cleanupReusing_valid s8 st.nextId hsl8.hvalid,
      cleanupReusing_nextAddress_pos st.nextId s8,
      cleanupReusing_nextAddress_le hb8, hpb_all, ?_⟩
    · rw [← hfin_eq]
      apply mc_start (fn := Generated.fn_opClz) rfl hacc
      dsimp only [Generated.fn_opClz]
      apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType x)
      apply mc_block
      apply mc_block
      apply mc_bind hcmp3 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env0 3 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_alloc_eval ha1) (ptr_val_hasType true false u256Ty _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env2 7 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env7, env2, env3, env0, env_set_ne, env_set_self]) (u256_val_valid x)) hs1) unit_val_hasType
      apply mc_bind (prim_alloc_eval ha2) (ptr_val_hasType true false u256Ty _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env8 10 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u256_val_valid 0)) hs2) unit_val_hasType
      refine mc_trans hst1 (mc_trans hst2 (mc_trans hst3 (mc_trans hst4
        (mc_trans hst5 (mc_trans hst6 (mc_trans hst7 (mc_trans hst8 ?_)))))))
      dsimp only [tailCode, fr1]
      apply mc_bind (prim_load_eval (ref_local_eval hn8 (ptr_val_valid _ _ _ _)) hsl8.hlN) (u256_val_hasType finalN)
      apply mc_jump_hit (ref_local_eval (env_set_self e8 113 _) (u256_val_valid finalN)) (u256_val_hasType finalN)
      exact mc_ret_top (ref_local_eval (env_set_self (e8.set 113 (u256Val finalN)) 1 _) (u256_val_valid finalN)) (u256_val_hasType finalN)
    · intro id hid
      rw [cleanupReusing_lookup_lt s8 st.nextId id hid,
        hp8 id hid, hp7 id hid, hp6 id hid, hp5 id hid, hp4 id hid, hp3 id hid,
        hp2 id hid, hp1 id hid, hpres0 id hid]

/-! ## 2. `fn_opExpByteLen` (id 7) <-> `EthLib.Execution.Evm.exponentBytes` -/

theorem call_opExpByteLen (st : State) (x : U256)
    (hvalid : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 112 < Memory.addressLimit) :
    ∃ after,
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_opExpByteLen [u256Val x] st .reuse)
        (.finished (.ok (u64Val (EthLib.Execution.Evm.exponentBytes x))) after) ∧
      after.valid = true ∧
      0 < after.nextAddress ∧
      after.nextAddress ≤ max 8 st.nextAddress ∧
      PreservesHeapBounds st after ∧
      (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  let args : List Value := [u256Val x]
  have hacc : Generated.fn_opExpByteLen.accepts args st = true := by
    simp [Function.accepts, Generated.fn_opExpByteLen, args, hvalid, u256_val_hasType]
  let clzVal := EthLib.Execution.Evm.countLeadingZeros x
  have hclz_le : clzVal.toNat ≤ 256 := clz_le_256 x
  have hexp_eq : (263 - clzVal.toNat) / 8 = EthLib.Execution.Evm.exponentBytes x := clz_to_expBytes x
  have hret_tail : ∀ (env : MemoryAir.Env) (sEnd : State),
      env 2 = some (u256Val clzVal) →
      Steps Generated.functions
        (.suspended ⟨⟨u64Ty, st.nextId, args, ⟨
          .bind 116 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 2)))) <|
          .bind 117 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.constant (.int false 64 263)) (.local 116)))) <|
          .bind 118 u64Ty (.memory (.scalar (.shiftRight (.local 117) (.constant (.int false 6 3))))) <|
          .ret (.local 118), env, sEnd, []⟩⟩, [], .reuse⟩)
        (.finished (.ok (u64Val (EthLib.Execution.Evm.exponentBytes x))) (Memory.cleanupReusing st.nextId sEnd)) := by
    intro env sEnd he2
    let e116 := env.set 116 (u64Val clzVal.toNat)
    let e117 := e116.set 117 (u64Val (263 - clzVal.toNat))
    have hclz64 : clzVal.toNat < 2 ^ 64 := by omega
    have hsub64 : 263 - clzVal.toNat < 2 ^ 64 := by omega
    have hres64 : (263 - clzVal.toNat) / 8 < 2 ^ 64 := by omega
    have hcast116 : (MemoryAir.Prim.scalar (.cast .unchecked (.int false 64) (Scalar.Ref.local 2))).eval args env sEnd =
        (.ok (u64Val clzVal.toNat), sEnd) :=
      prim_cast_unchecked_eval (m := 64) (x := (clzVal.toNat : Nat))
        (scalar_ref_local_eval (scalarEnv_of_env he2) (u256_scalar_valid clzVal))
        (by omega) (by exact_mod_cast hclz64)
    have hsub117 : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (.constant (.int false 64 263)) (Scalar.Ref.local 116))).eval args e116 sEnd =
        (.ok (u64Val (263 - clzVal.toNat)), sEnd) :=
      prim_arith_unchecked_eval (op := .sub) (w := 64) (a := (263 : Nat)) (b := (clzVal.toNat : Nat)) (c := ((263 - clzVal.toNat : Nat) : Int))
        (scalar_ref_const_eval (u64_scalar_valid (by decide)))
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e116, u64Val, env_set_self])) (u64_scalar_valid hclz64))
        (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by exact_mod_cast hsub64)
    have hshr118 : (MemoryAir.Prim.scalar (.shiftRight (Scalar.Ref.local 117) (.constant (.int false 6 3)))).eval args e117 sEnd =
        (.ok (u64Val ((263 - clzVal.toNat) / 8)), sEnd) := by
      simpa using prim_u64_shr_eval hsub64 (by decide : 3 < 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [e117, u64Val, env_set_self])) (u64_scalar_valid hsub64))
        (scalar_ref_const_eval (scalar_valid_of_nat (w := 6) (by decide)))
    apply mc_bind hcast116 (u64_val_hasType hclz64)
    apply mc_bind hsub117 (u64_val_hasType hsub64)
    apply mc_bind hshr118 (u64_val_hasType hres64)
    have hret_ref : (MemoryAir.Ref.local 118).eval (e117.set 118 (u64Val ((263 - clzVal.toNat) / 8))) =
        .ok (u64Val (EthLib.Execution.Evm.exponentBytes x)) := by
      rw [← hexp_eq]
      exact ref_local_eval (env_set_self e117 118 _) (u64_val_valid hres64)
    exact mc_ret_top hret_ref (u64_val_hasType (by rw [← hexp_eq]; exact hres64))
  by_cases hx0 : x = 0
  · subst hx0
    let after := Memory.cleanupReusing st.nextId st
    refine ⟨after, ?_, Memory.cleanupReusing_valid st st.nextId hvalid,
      cleanupReusing_nextAddress_pos st.nextId st,
      cleanupReusing_nextAddress_le (heapBoundedBy_of_valid st hvalid),
      preservesHeapBounds_of_cleanupReusing st st.nextId,
      fun id hid => cleanupReusing_lookup_lt st st.nextId id hid⟩
    have hclz0 : clzVal = BitVec.ofNat 256 256 := by decide
    apply mc_start (fn := Generated.fn_opExpByteLen) rfl hacc
    dsimp only [Generated.fn_opExpByteLen]
    let envInit0 : MemoryAir.Env := fun _ => none
    let env0 := envInit0.set 0 (u256Val 0)
    have hcmp4 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 0) (.constant (.int false 256 0)))).eval args env0 st =
        (.ok (.scalar (.bool true)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self _ 0 _)) (u256_scalar_valid 0))
        (scalar_ref_const_eval (u256_scalar_valid 0)) (by decide)
    let env4 := env0.set 4 (.scalar (.bool true))
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType 0)
    apply mc_block
    apply mc_block
    apply mc_bind hcmp4 (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self env0 4 _) (bool_val_valid true))
    apply mc_jump_miss1 (ref_const_eval (u256_val_valid (BitVec.ofNat 256 256))) (by decide) (u256_val_hasType (BitVec.ofNat 256 256))
    exact hret_tail _ st (by rw [hclz0]; exact env_set_self env4 2 _)
  · have hx_nz : x.toNat ≠ 0 := fun h => hx0 (BitVec.eq_of_toNat_eq h)
    obtain ⟨stA1, stS1, stA2, stS2, ha1, hs1, ha2, hs2, hslot0, hb0, hpres0⟩ :=
      alloc_two_slots st x 0 hvalid hpos hroom
    let pV : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩
    let pN : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩
    let envInit : MemoryAir.Env := fun _ => none
    let env0 := envInit.set 0 (u256Val x)
    let env4 := env0.set 4 (.scalar (.bool false))
    let env3 := env4.set 3 (.scalar .unit)
    let env8 := env3.set 8 pV
    let env9 := env8.set 9 (.scalar .unit)
    let env11 := env9.set 11 pN
    let env12 := env11.set 12 (.scalar .unit)
    have hcmp4 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 0) (.constant (.int false 256 0)))).eval args env0 st =
        (.ok (.scalar (.bool false)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self envInit 0 _)) (u256_scalar_valid x))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
    let p1 := clzStep 128 128 x 0
    let p2 := clzStep 192 64 p1.1 p1.2
    let p3 := clzStep 224 32 p2.1 p2.2
    let p4 := clzStep 240 16 p3.1 p3.2
    let p5 := clzStep 248 8 p4.1 p4.2
    let p6 := clzStep 252 4 p5.1 p5.2
    let p7 := clzStep 254 2 p6.1 p6.2
    let finalN := clzLastStep p7.1 p7.2
    have hfin_eq : finalN = clzVal := by
      dsimp only [clzVal]; rw [← clzAlgo_eq_ethlib]; unfold clzAlgo; simp only [hx0, ↓reduceIte]; rfl
    have hp1_le : p1.2.toNat ≤ 128 := by simpa [p1] using clzStep_snd_le (shift := 128) (k := 128) (v := x) (n := 0) (by decide)
    have hp2_le : p2.2.toNat ≤ 192 := by have := clzStep_snd_le (shift := 192) (k := 64) (v := p1.1) (n := p1.2) (by omega); dsimp only [p2]; omega
    have hp3_le : p3.2.toNat ≤ 224 := by have := clzStep_snd_le (shift := 224) (k := 32) (v := p2.1) (n := p2.2) (by omega); dsimp only [p3]; omega
    have hp4_le : p4.2.toNat ≤ 240 := by have := clzStep_snd_le (shift := 240) (k := 16) (v := p3.1) (n := p3.2) (by omega); dsimp only [p4]; omega
    have hp5_le : p5.2.toNat ≤ 248 := by have := clzStep_snd_le (shift := 248) (k := 8) (v := p4.1) (n := p4.2) (by omega); dsimp only [p5]; omega
    have hp6_le : p6.2.toNat ≤ 252 := by have := clzStep_snd_le (shift := 252) (k := 4) (v := p5.1) (n := p5.2) (by omega); dsimp only [p6]; omega
    have hp7_le : p7.2.toNat ≤ 254 := by have := clzStep_snd_le (shift := 254) (k := 2) (v := p6.1) (n := p6.2) (by omega); dsimp only [p7]; omega
    let outerTail : Code :=
      .bind 116 u64Ty (.memory (.scalar (.cast .unchecked (.int false 64) (.local 2)))) <|
      .bind 117 u64Ty (.memory (.scalar (.arithmetic .sub .unchecked (.constant (.int false 64 263)) (.local 116)))) <|
      .bind 118 u64Ty (.memory (.scalar (.shiftRight (.local 117) (.constant (.int false 6 3))))) <|
      .ret (.local 118)
    let fr2 : List (Control.Machine.Frame Ty Prim MemoryAir.Ref) := [.block 2 u256Ty outerTail]
    let tailCode : Code := .bind 114 u256Ty (.memory (.load (.local 11))) (.jump 2 (.local 114))
    let c104 : Code :=
      .block 104 (.scalar .unit) (
        .bind 105 u256Ty (.memory (.load (.local 8))) <|
        .bind 106 u256Ty (.memory (.scalar (.shiftRight (.local 105) (.constant (.int false 8 255))))) <|
        .bind 107 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 106) (.constant (.int false 256 0))))) <|
        .branch (.local 107)
          (.bind 108 u256Ty (.memory (.load (.local 11))) <|
           .bind 109 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 108) (.constant (.int false 256 1))))) <|
           .bind 110 (.scalar .unit) (.memory (.store (.local 11) (.local 109))) <|
           .jump 104 (.constant (.scalar .unit)))
          (.jump 104 (.constant (.scalar .unit)))
      ) tailCode
    let c91 : Code :=
      .block 91 (.scalar .unit) (
        .bind 92 u256Ty (.memory (.load (.local 8))) <|
        .bind 93 u256Ty (.memory (.scalar (.shiftRight (.local 92) (.constant (.int false 8 254))))) <|
        .bind 94 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 93) (.constant (.int false 256 0))))) <|
        .branch (.local 94)
          (.bind 95 u256Ty (.memory (.load (.local 11))) <|
           .bind 96 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 95) (.constant (.int false 256 2))))) <|
           .bind 97 (.scalar .unit) (.memory (.store (.local 11) (.local 96))) <|
           .bind 98 u256Ty (.memory (.load (.local 8))) <|
           .bind 99 u256Ty (.memory (.scalar (.shiftLeft (.local 98) (.constant (.int false 8 2))))) <|
           .bind 100 (.scalar .unit) (.memory (.store (.local 8) (.local 99))) <|
           .jump 91 (.constant (.scalar .unit)))
          (.jump 91 (.constant (.scalar .unit)))
      ) c104
    let c78 : Code :=
      .block 78 (.scalar .unit) (
        .bind 79 u256Ty (.memory (.load (.local 8))) <|
        .bind 80 u256Ty (.memory (.scalar (.shiftRight (.local 79) (.constant (.int false 8 252))))) <|
        .bind 81 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 80) (.constant (.int false 256 0))))) <|
        .branch (.local 81)
          (.bind 82 u256Ty (.memory (.load (.local 11))) <|
           .bind 83 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 82) (.constant (.int false 256 4))))) <|
           .bind 84 (.scalar .unit) (.memory (.store (.local 11) (.local 83))) <|
           .bind 85 u256Ty (.memory (.load (.local 8))) <|
           .bind 86 u256Ty (.memory (.scalar (.shiftLeft (.local 85) (.constant (.int false 8 4))))) <|
           .bind 87 (.scalar .unit) (.memory (.store (.local 8) (.local 86))) <|
           .jump 78 (.constant (.scalar .unit)))
          (.jump 78 (.constant (.scalar .unit)))
      ) c91
    let c65 : Code :=
      .block 65 (.scalar .unit) (
        .bind 66 u256Ty (.memory (.load (.local 8))) <|
        .bind 67 u256Ty (.memory (.scalar (.shiftRight (.local 66) (.constant (.int false 8 248))))) <|
        .bind 68 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 67) (.constant (.int false 256 0))))) <|
        .branch (.local 68)
          (.bind 69 u256Ty (.memory (.load (.local 11))) <|
           .bind 70 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 69) (.constant (.int false 256 8))))) <|
           .bind 71 (.scalar .unit) (.memory (.store (.local 11) (.local 70))) <|
           .bind 72 u256Ty (.memory (.load (.local 8))) <|
           .bind 73 u256Ty (.memory (.scalar (.shiftLeft (.local 72) (.constant (.int false 8 8))))) <|
           .bind 74 (.scalar .unit) (.memory (.store (.local 8) (.local 73))) <|
           .jump 65 (.constant (.scalar .unit)))
          (.jump 65 (.constant (.scalar .unit)))
      ) c78
    let c52 : Code :=
      .block 52 (.scalar .unit) (
        .bind 53 u256Ty (.memory (.load (.local 8))) <|
        .bind 54 u256Ty (.memory (.scalar (.shiftRight (.local 53) (.constant (.int false 8 240))))) <|
        .bind 55 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 54) (.constant (.int false 256 0))))) <|
        .branch (.local 55)
          (.bind 56 u256Ty (.memory (.load (.local 11))) <|
           .bind 57 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 56) (.constant (.int false 256 16))))) <|
           .bind 58 (.scalar .unit) (.memory (.store (.local 11) (.local 57))) <|
           .bind 59 u256Ty (.memory (.load (.local 8))) <|
           .bind 60 u256Ty (.memory (.scalar (.shiftLeft (.local 59) (.constant (.int false 8 16))))) <|
           .bind 61 (.scalar .unit) (.memory (.store (.local 8) (.local 60))) <|
           .jump 52 (.constant (.scalar .unit)))
          (.jump 52 (.constant (.scalar .unit)))
      ) c65
    let c39 : Code :=
      .block 39 (.scalar .unit) (
        .bind 40 u256Ty (.memory (.load (.local 8))) <|
        .bind 41 u256Ty (.memory (.scalar (.shiftRight (.local 40) (.constant (.int false 8 224))))) <|
        .bind 42 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 41) (.constant (.int false 256 0))))) <|
        .branch (.local 42)
          (.bind 43 u256Ty (.memory (.load (.local 11))) <|
           .bind 44 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 43) (.constant (.int false 256 32))))) <|
           .bind 45 (.scalar .unit) (.memory (.store (.local 11) (.local 44))) <|
           .bind 46 u256Ty (.memory (.load (.local 8))) <|
           .bind 47 u256Ty (.memory (.scalar (.shiftLeft (.local 46) (.constant (.int false 8 32))))) <|
           .bind 48 (.scalar .unit) (.memory (.store (.local 8) (.local 47))) <|
           .jump 39 (.constant (.scalar .unit)))
          (.jump 39 (.constant (.scalar .unit)))
      ) c52
    let c26 : Code :=
      .block 26 (.scalar .unit) (
        .bind 27 u256Ty (.memory (.load (.local 8))) <|
        .bind 28 u256Ty (.memory (.scalar (.shiftRight (.local 27) (.constant (.int false 8 192))))) <|
        .bind 29 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 28) (.constant (.int false 256 0))))) <|
        .branch (.local 29)
          (.bind 30 u256Ty (.memory (.load (.local 11))) <|
           .bind 31 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 30) (.constant (.int false 256 64))))) <|
           .bind 32 (.scalar .unit) (.memory (.store (.local 11) (.local 31))) <|
           .bind 33 u256Ty (.memory (.load (.local 8))) <|
           .bind 34 u256Ty (.memory (.scalar (.shiftLeft (.local 33) (.constant (.int false 8 64))))) <|
           .bind 35 (.scalar .unit) (.memory (.store (.local 8) (.local 34))) <|
           .jump 26 (.constant (.scalar .unit)))
          (.jump 26 (.constant (.scalar .unit)))
      ) c39
    obtain ⟨e1, s1, hst1, hv1, hn1, hsl1, hb1, hpb1, hp1⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u64Ty) (mark := st.nextId)
        (args := args) (env := env12) (st := stS2) (frames := fr2) (callers := []) (policy := .reuse)
        (blkId := 13) (b1 := 14) (b2 := 15) (b3 := 16) (b4 := 17) (b5 := 18) (b6 := 19)
        (b7 := 20) (b8 := 21) (b9 := 22) (vSlotId := 8) (nSlotId := 11)
        (shift := 128) (k := 128) (next := c26) (by decide) (by decide) (by decide)
        hslot0 hb0 (Nat.le_refl _) (by omega)
        (by simp [env12, env11, env9, env8, pV, env_set_ne, env_set_self])
        (by simp [env12, env11, pN, env_set_ne, env_set_self])
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s1 st.nextId (st.nextId + 1) p1.1 p1.2 at hsl1
    obtain ⟨e2, s2, hst2, hv2, hn2, hsl2, hb2, hpb2, hp2⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u64Ty) (mark := st.nextId)
        (args := args) (env := e1) (st := s1) (frames := fr2) (callers := []) (policy := .reuse)
        (blkId := 26) (b1 := 27) (b2 := 28) (b3 := 29) (b4 := 30) (b5 := 31) (b6 := 32)
        (b7 := 33) (b8 := 34) (b9 := 35) (vSlotId := 8) (nSlotId := 11)
        (shift := 192) (k := 64) (next := c39) (by decide) (by decide) (by omega)
        hsl1 hb1 (Nat.le_refl _) (by omega) hv1 hn1
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s2 st.nextId (st.nextId + 1) p2.1 p2.2 at hsl2
    obtain ⟨e3, s3, hst3, hv3, hn3, hsl3, hb3, hpb3, hp3⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u64Ty) (mark := st.nextId)
        (args := args) (env := e2) (st := s2) (frames := fr2) (callers := []) (policy := .reuse)
        (blkId := 39) (b1 := 40) (b2 := 41) (b3 := 42) (b4 := 43) (b5 := 44) (b6 := 45)
        (b7 := 46) (b8 := 47) (b9 := 48) (vSlotId := 8) (nSlotId := 11)
        (shift := 224) (k := 32) (next := c52) (by decide) (by decide) (by omega)
        hsl2 hb2 (Nat.le_refl _) (by omega) hv2 hn2
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s3 st.nextId (st.nextId + 1) p3.1 p3.2 at hsl3
    obtain ⟨e4, s4, hst4, hv4, hn4, hsl4, hb4, hpb4, hp4⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u64Ty) (mark := st.nextId)
        (args := args) (env := e3) (st := s3) (frames := fr2) (callers := []) (policy := .reuse)
        (blkId := 52) (b1 := 53) (b2 := 54) (b3 := 55) (b4 := 56) (b5 := 57) (b6 := 58)
        (b7 := 59) (b8 := 60) (b9 := 61) (vSlotId := 8) (nSlotId := 11)
        (shift := 240) (k := 16) (next := c65) (by decide) (by decide) (by omega)
        hsl3 hb3 (Nat.le_refl _) (by omega) hv3 hn3
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s4 st.nextId (st.nextId + 1) p4.1 p4.2 at hsl4
    obtain ⟨e5, s5, hst5, hv5, hn5, hsl5, hb5, hpb5, hp5⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u64Ty) (mark := st.nextId)
        (args := args) (env := e4) (st := s4) (frames := fr2) (callers := []) (policy := .reuse)
        (blkId := 65) (b1 := 66) (b2 := 67) (b3 := 68) (b4 := 69) (b5 := 70) (b6 := 71)
        (b7 := 72) (b8 := 73) (b9 := 74) (vSlotId := 8) (nSlotId := 11)
        (shift := 248) (k := 8) (next := c78) (by decide) (by decide) (by omega)
        hsl4 hb4 (Nat.le_refl _) (by omega) hv4 hn4
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s5 st.nextId (st.nextId + 1) p5.1 p5.2 at hsl5
    obtain ⟨e6, s6, hst6, hv6, hn6, hsl6, hb6, hpb6, hp6⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u64Ty) (mark := st.nextId)
        (args := args) (env := e5) (st := s5) (frames := fr2) (callers := []) (policy := .reuse)
        (blkId := 78) (b1 := 79) (b2 := 80) (b3 := 81) (b4 := 82) (b5 := 83) (b6 := 84)
        (b7 := 85) (b8 := 86) (b9 := 87) (vSlotId := 8) (nSlotId := 11)
        (shift := 252) (k := 4) (next := c91) (by decide) (by decide) (by omega)
        hsl5 hb5 (Nat.le_refl _) (by omega) hv5 hn5
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s6 st.nextId (st.nextId + 1) p6.1 p6.2 at hsl6
    obtain ⟨e7, s7, hst7, hv7, hn7, hsl7, hb7, hpb7, hp7⟩ :=
      mc_clz_step_seg (prog := Generated.functions) (retTy := u64Ty) (mark := st.nextId)
        (args := args) (env := e6) (st := s6) (frames := fr2) (callers := []) (policy := .reuse)
        (blkId := 91) (b1 := 92) (b2 := 93) (b3 := 94) (b4 := 95) (b5 := 96) (b6 := 97)
        (b7 := 98) (b8 := 99) (b9 := 100) (vSlotId := 8) (nSlotId := 11)
        (shift := 254) (k := 2) (next := c104) (by decide) (by decide) (by omega)
        hsl6 hb6 (Nat.le_refl _) (by omega) hv6 hn6
        (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide)
    change TwoSlotState s7 st.nextId (st.nextId + 1) p7.1 p7.2 at hsl7
    obtain ⟨e8, s8, hst8, hn8, hsl8, hb8, hpb8, hp8⟩ :=
      mc_clz_last_step_seg (prog := Generated.functions) (retTy := u64Ty) (mark := st.nextId)
        (args := args) (env := e7) (st := s7) (frames := fr2) (callers := []) (policy := .reuse)
        (blkId := 104) (b1 := 105) (b2 := 106) (b3 := 107) (b4 := 108) (b5 := 109) (b6 := 110)
        (vSlotId := 8) (nSlotId := 11) (next := tailCode) (by omega)
        hsl7 hb7 (by omega) hv7 hn7
        (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
    let after := Memory.cleanupReusing st.nextId s8
    have hpb_all : PreservesHeapBounds st after :=
      preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha1) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_store hs1) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha2) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_store hs2) <|
      preservesHeapBounds_trans hpb1 <| preservesHeapBounds_trans hpb2 <|
      preservesHeapBounds_trans hpb3 <| preservesHeapBounds_trans hpb4 <|
      preservesHeapBounds_trans hpb5 <| preservesHeapBounds_trans hpb6 <|
      preservesHeapBounds_trans hpb7 <| preservesHeapBounds_trans hpb8 <|
      preservesHeapBounds_of_cleanupReusing s8 st.nextId
    refine ⟨after, ?_, Memory.cleanupReusing_valid s8 st.nextId hsl8.hvalid,
      cleanupReusing_nextAddress_pos st.nextId s8,
      cleanupReusing_nextAddress_le hb8, hpb_all, ?_⟩
    · apply mc_start (fn := Generated.fn_opExpByteLen) rfl hacc
      dsimp only [Generated.fn_opExpByteLen]
      apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType x)
      apply mc_block
      apply mc_block
      apply mc_bind hcmp4 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env0 4 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_alloc_eval ha1) (ptr_val_hasType true false u256Ty _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env3 8 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env8, env3, env4, env0, env_set_ne, env_set_self]) (u256_val_valid x)) hs1) unit_val_hasType
      apply mc_bind (prim_alloc_eval ha2) (ptr_val_hasType true false u256Ty _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env9 11 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u256_val_valid 0)) hs2) unit_val_hasType
      refine mc_trans hst1 (mc_trans hst2 (mc_trans hst3 (mc_trans hst4
        (mc_trans hst5 (mc_trans hst6 (mc_trans hst7 (mc_trans hst8 ?_)))))))
      dsimp only [tailCode, fr2]
      apply mc_bind (prim_load_eval (ref_local_eval hn8 (ptr_val_valid _ _ _ _)) hsl8.hlN) (u256_val_hasType finalN)
      apply mc_jump_hit (ref_local_eval (env_set_self e8 114 _) (u256_val_valid finalN)) (u256_val_hasType finalN)
      exact hret_tail _ s8 (by rw [← hfin_eq]; exact env_set_self (e8.set 114 (u256Val finalN)) 2 _)
    · intro id hid
      rw [cleanupReusing_lookup_lt s8 st.nextId id hid,
        hp8 id hid, hp7 id hid, hp6 id hid, hp5 id hid, hp4 id hid, hp3 id hid,
        hp2 id hid, hp1 id hid, hpres0 id hid]

/-! ## 3. `fn_opExp` (id 8) <-> `EthLib.Execution.Evm.exp` -/

private def expLoopBody : Code :=
  .block 13 (.scalar .unit) (
    .bind 14 u256Ty (.memory (.load (.local 8))) <|
    .bind 15 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 14) (.constant (.int false 256 0))))) <|
    .branch (.local 15)
      (.block 17 (.scalar .unit) (
         .bind 18 u256Ty (.memory (.load (.local 8))) <|
         .bind 19 u256Ty (.memory (.scalar (.bitAnd (.local 18) (.constant (.int false 256 1))))) <|
         .bind 20 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 19) (.constant (.int false 256 0))))) <|
         .branch (.local 20)
           (.bind 21 u256Ty (.memory (.load (.local 3))) <|
            .bind 22 u256Ty (.memory (.load (.local 5))) <|
            .bind 23 u256Ty (.memory (.scalar (.arithmetic .mul .wrapping (.local 21) (.local 22)))) <|
            .bind 24 (.scalar .unit) (.memory (.store (.local 3) (.local 23))) <|
            .jump 17 (.constant (.scalar .unit)))
           (.jump 17 (.constant (.scalar .unit)))
       ) <|
       .bind 28 u256Ty (.memory (.load (.local 5))) <|
       .bind 29 u256Ty (.memory (.load (.local 5))) <|
       .bind 30 u256Ty (.memory (.scalar (.arithmetic .mul .wrapping (.local 28) (.local 29)))) <|
       .bind 31 (.scalar .unit) (.memory (.store (.local 5) (.local 30))) <|
       .bind 32 u256Ty (.memory (.load (.local 8))) <|
       .bind 33 u256Ty (.memory (.scalar (.shiftRight (.local 32) (.constant (.int false 8 1))))) <|
       .bind 34 (.scalar .unit) (.memory (.store (.local 8) (.local 33))) <|
       .jump 13 (.constant (.scalar .unit)))
      (.jump 11 (.constant (.scalar .unit)))
  ) (.repeat rfl 12)

private def expAfterLoop : Code :=
  .bind 40 u256Ty (.memory (.load (.local 3))) (.ret (.local 40))

private theorem exp_loop_steps (n : Nat) (origBase origExp : U256)
    (mark cursor idR idB idE : Nat) (args : List Value)
    (hidR : mark ≤ idR) (hidB : mark ≤ idB) (hidE : mark ≤ idE) :
    ∀ (env : MemoryAir.Env) (st : State) (res b e : U256),
      e.toNat ≤ n →
      ThreeSlotState st idR idB idE res b e →
      HeapBoundedBy st.heap mark cursor →
      (res.toNat * EthLib.Execution.Evm.powMod b.toNat e.toNat (2 ^ 256)) % 2 ^ 256 =
        EthLib.Execution.Evm.powMod origBase.toNat origExp.toNat (2 ^ 256) →
      env 3 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) →
      env 5 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) →
      env 8 = some (.pointer (.pointer true false u256Ty) ⟨idE, 0⟩) →
      ∃ stEnd,
        Steps Generated.functions
          (.suspended ⟨⟨u256Ty, mark, args, ⟨expLoopBody, env, st,
            [.loop 12 expLoopBody, .block 11 (.scalar .unit) expAfterLoop]⟩⟩, [], .reuse⟩)
          (.finished (.ok (u256Val (EthLib.Execution.Evm.exp origBase origExp)))
            (Memory.cleanupReusing mark stEnd)) ∧
        stEnd.valid = true ∧
        HeapBoundedBy stEnd.heap mark cursor ∧
        PreservesHeapBounds st stEnd ∧
        (∀ id < mark, stEnd.heap.lookup id = st.heap.lookup id) := by
  induction n using Nat.strongRecOn with
  | ind n ih =>
    intro env st res b e hle hslot hb hinv hpR hpB hpE
    let pR : Value := .pointer (.pointer true false u256Ty) ⟨idR, 0⟩
    let pB : Value := .pointer (.pointer true false u256Ty) ⟨idB, 0⟩
    let pE : Value := .pointer (.pointer true false u256Ty) ⟨idE, 0⟩
    by_cases he0 : e = 0
    · subst he0
      have hres_eq : res = EthLib.Execution.Evm.exp origBase origExp := by
        unfold EthLib.Execution.Evm.exp
        apply BitVec.eq_of_toNat_eq
        have hpm0 : EthLib.Execution.Evm.powMod b.toNat 0 (2 ^ 256) = 1 := by
          unfold EthLib.Execution.Evm.powMod; simp
        simp only [BitVec.toNat_ofNat]
        have hlt_pm : EthLib.Execution.Evm.powMod origBase.toNat origExp.toNat (2 ^ 256) < 2 ^ 256 :=
          powMod_lt (by decide : 0 < 2 ^ 256)
        rw [Nat.mod_eq_of_lt hlt_pm, ← hinv]
        simp [hpm0, Nat.mod_eq_of_lt res.isLt]
      let env14 := env.set 14 (u256Val 0)
      let env15 := env14.set 15 (.scalar (.bool false))
      let env11 := env15.set 11 (.scalar .unit)
      have hcmp15 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 14) (.constant (.int false 256 0)))).eval args env14 st =
          (.ok (.scalar (.bool false)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 14 _)) (u256_scalar_valid 0))
          (scalar_ref_const_eval (u256_scalar_valid 0)) (by decide)
      refine ⟨st, ?_, hslot.hvalid, hb, preservesHeapBounds_refl st, fun _ _ => rfl⟩
      rw [← hres_eq]
      dsimp only [expLoopBody]
      apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval hpE (ptr_val_valid _ _ _ _)) hslot.hl3) (u256_val_hasType 0)
      apply mc_bind hcmp15 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env14 15 _) (bool_val_valid false))
      apply mc_jump_miss2_loop (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType
      dsimp only [expAfterLoop]
      apply mc_bind (prim_load_eval (ref_local_eval
        (by dsimp only [env11, env15, env14]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hpR)
        (ptr_val_valid _ _ _ _)) hslot.hl1) (u256_val_hasType res)
      exact mc_ret_top (ref_local_eval (env_set_self env11 40 _) (u256_val_valid res)) (u256_val_hasType res)
    · have he_nz : e.toNat ≠ 0 := fun h => he0 (BitVec.eq_of_toNat_eq h)
      have hinv' := exp_step_invariant he0 hinv
      let env14 := env.set 14 (u256Val e)
      let env15 := env14.set 15 (.scalar (.bool true))
      have hcmp15 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 14) (.constant (.int false 256 0)))).eval args env14 st =
          (.ok (.scalar (.bool true)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 14 _)) (u256_scalar_valid e))
          (scalar_ref_const_eval (u256_scalar_valid 0))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
      have hbit_nat : (e &&& 1).toNat = e.toNat % 2 := by
        rw [BitVec.toNat_and, show (1 : U256).toNat = 1 from rfl, Nat.and_one_is_mod]
      -- Block 17: conditionally update `res := res *% b`
      let res' := if e.toNat % 2 = 1 then res * b else res
      let b' := b * b
      let e' := e >>> 1
      have he'_lt : e'.toNat < n := by
        have : e'.toNat = e.toNat / 2 := by simp [e', BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
        omega
      -- Helper to continue from block 17 exit
      have hcont_after17 : ∀ (env17 : MemoryAir.Env) (st1 : State),
          env17 3 = some pR → env17 5 = some pB → env17 8 = some pE →
          ThreeSlotState st1 idR idB idE res' b e →
          HeapBoundedBy st1.heap mark cursor →
          PreservesHeapBounds st st1 →
          (∀ id < mark, st1.heap.lookup id = st.heap.lookup id) →
          ∃ stEnd,
            Steps Generated.functions
              (.suspended ⟨⟨u256Ty, mark, args, ⟨
                (.bind 28 u256Ty (.memory (.load (.local 5))) <|
                 .bind 29 u256Ty (.memory (.load (.local 5))) <|
                 .bind 30 u256Ty (.memory (.scalar (.arithmetic .mul .wrapping (.local 28) (.local 29)))) <|
                 .bind 31 (.scalar .unit) (.memory (.store (.local 5) (.local 30))) <|
                 .bind 32 u256Ty (.memory (.load (.local 8))) <|
                 .bind 33 u256Ty (.memory (.scalar (.shiftRight (.local 32) (.constant (.int false 8 1))))) <|
                 .bind 34 (.scalar .unit) (.memory (.store (.local 8) (.local 33))) <|
                 .jump 13 (.constant (.scalar .unit))),
                env17, st1,
                [.block 13 (.scalar .unit) (.repeat rfl 12), .loop 12 expLoopBody, .block 11 (.scalar .unit) expAfterLoop]⟩⟩, [], .reuse⟩)
              (.finished (.ok (u256Val (EthLib.Execution.Evm.exp origBase origExp)))
                (Memory.cleanupReusing mark stEnd)) ∧
            stEnd.valid = true ∧
            HeapBoundedBy stEnd.heap mark cursor ∧
            PreservesHeapBounds st stEnd ∧
            (∀ id < mark, stEnd.heap.lookup id = st.heap.lookup id) := by
        intro env17 st1 hR17 hB17 hE17 hsl1 hb1 hpb1 hp1
        obtain ⟨st2, hst2, hsl2, hoth2⟩ := threeSlot_store2 (w := b') hsl1
        have hb2 := heapBoundedBy_of_store hb1 hst2
        obtain ⟨st3, hst3, hsl3, hoth3⟩ := threeSlot_store3 (w := e') hsl2
        have hb3 := heapBoundedBy_of_store hb2 hst3
        let env28 := env17.set 28 (u256Val b)
        let env29 := env28.set 29 (u256Val b)
        let env30 := env29.set 30 (u256Val b')
        let env31 := env30.set 31 (.scalar .unit)
        let env32 := env31.set 32 (u256Val e)
        let env33 := env32.set 33 (u256Val e')
        let env34 := env33.set 34 (.scalar .unit)
        let env13 := env34.set 13 (.scalar .unit)
        obtain ⟨stEnd, hrec, hvalEnd, hbEnd, hpbEnd, hpEnd⟩ :=
          ih e'.toNat he'_lt env13 st3 res' b' e' (Nat.le_refl _) hsl3 hb3 hinv'
            (by simp [env13, env34, env33, env32, env31, env30, env29, env28, env_set_ne, hR17, pR])
            (by simp [env13, env34, env33, env32, env31, env30, env29, env28, env_set_ne, hB17, pB])
            (by simp [env13, env34, env33, env32, env31, env30, env29, env28, env_set_ne, hE17, pE])
        refine ⟨stEnd, ?_, hvalEnd, hbEnd,
          preservesHeapBounds_trans hpb1 (preservesHeapBounds_trans (preservesHeapBounds_of_store hst2)
            (preservesHeapBounds_trans (preservesHeapBounds_of_store hst3) hpbEnd)),
          fun id hid => by
          rw [hpEnd id hid, hoth3 id (by omega), hoth2 id (by omega), hp1 id hid]⟩
        apply mc_bind (prim_load_eval (ref_local_eval hB17 (ptr_val_valid _ _ _ _)) hsl1.hl2) (u256_val_hasType b)
        apply mc_bind (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; exact hB17) (ptr_val_valid _ _ _ _)) hsl1.hl2) (u256_val_hasType b)
        apply mc_bind (prim_u256_mul_wrap_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; exact env_set_self env17 28 _)) (u256_scalar_valid b))
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env28 29 _)) (u256_scalar_valid b))) (u256_val_hasType b')
        apply mc_bind (prim_store_eval (ref_local_eval
          (by dsimp only [env30, env29, env28]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hB17)
          (ptr_val_valid _ _ _ _)) (ref_local_eval (env_set_self env29 30 _) (u256_val_valid b')) hst2) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval
          (by simp [env31, env30, env29, env28, env_set_ne, hE17, pE]) (ptr_val_valid _ _ _ _)) hsl2.hl3) (u256_val_hasType e)
        apply mc_bind (prim_u256_shr_eval (by decide)
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env31 32 _)) (u256_scalar_valid e))
          (scalar_ref_const_eval (u8_scalar_valid (by decide)))) (u256_val_hasType e')
        apply mc_bind (prim_store_eval (ref_local_eval
          (by simp [env33, env32, env31, env30, env29, env28, env_set_ne, hE17, pE]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self env32 33 _) (u256_val_valid e')) hst3) unit_val_hasType
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_repeat_hit
        exact hrec
      -- Now step into block 13 -> branch 15 -> block 17
      let env18 := env15.set 18 (u256Val e)
      let env19 := env18.set 19 (u256Val (e &&& 1))
      by_cases hodd : e.toNat % 2 = 1
      · have hres'_eq : res' = res * b := by simp [res', hodd]
        have hcmp20 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 19) (.constant (.int false 256 0)))).eval args env19 st =
            (.ok (.scalar (.bool true)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env18 19 _)) (u256_scalar_valid _))
            (scalar_ref_const_eval (u256_scalar_valid 0))
            (by simp only [Scalar.Comparison.eval, hbit_nat, hodd]; decide)
        let env20 := env19.set 20 (.scalar (.bool true))
        let env21 := env20.set 21 (u256Val res)
        let env22 := env21.set 22 (u256Val b)
        let env23 := env22.set 23 (u256Val (res * b))
        let env24 := env23.set 24 (.scalar .unit)
        obtain ⟨st1, hst1, hsl1, hoth1⟩ := threeSlot_store1 (w := res * b) hslot
        have hb1 := heapBoundedBy_of_store hb hst1
        obtain ⟨stEnd, htail, hvalEnd, hbEnd, hpbEnd, hpEnd⟩ :=
          hcont_after17 (env24.set 17 (.scalar .unit)) st1
            (by simp [env24, env23, env22, env21, env20, env19, env18, env15, env14, env_set_ne, hpR, pR])
            (by simp [env24, env23, env22, env21, env20, env19, env18, env15, env14, env_set_ne, hpB, pB])
            (by simp [env24, env23, env22, env21, env20, env19, env18, env15, env14, env_set_ne, hpE, pE])
            (by rw [hres'_eq]; exact hsl1) hb1 (preservesHeapBounds_of_store hst1) (fun id hid => hoth1 id (by omega))
        refine ⟨stEnd, ?_, hvalEnd, hbEnd, hpbEnd, hpEnd⟩
        dsimp only [expLoopBody]
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval hpE (ptr_val_valid _ _ _ _)) hslot.hl3) (u256_val_hasType e)
        apply mc_bind hcmp15 (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env14 15 _) (bool_val_valid true))
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval
          (by dsimp only [env15, env14]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hpE) (ptr_val_valid _ _ _ _)) hslot.hl3) (u256_val_hasType e)
        apply mc_bind (prim_u256_and_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env15 18 _)) (u256_scalar_valid e))
          (scalar_ref_const_eval (u256_scalar_valid 1))) (u256_val_hasType _)
        apply mc_bind hcmp20 (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env19 20 _) (bool_val_valid true))
        apply mc_bind (prim_load_eval (ref_local_eval
          (by simp [env20, env19, env18, env15, env14, env_set_ne, hpR]) (ptr_val_valid _ _ _ _)) hslot.hl1) (u256_val_hasType res)
        apply mc_bind (prim_load_eval (ref_local_eval
          (by simp [env21, env20, env19, env18, env15, env14, env_set_ne, hpB]) (ptr_val_valid _ _ _ _)) hslot.hl2) (u256_val_hasType b)
        apply mc_bind (prim_u256_mul_wrap_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by rw [env_set_ne _ _ _ _ (by decide)]; exact env_set_self env20 21 _)) (u256_scalar_valid res))
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env21 22 _)) (u256_scalar_valid b))) (u256_val_hasType _)
        apply mc_bind (prim_store_eval (ref_local_eval
          (by simp [env23, env22, env21, env20, env19, env18, env15, env14, env_set_ne, hpR]) (ptr_val_valid _ _ _ _))
          (ref_local_eval (env_set_self env22 23 _) (u256_val_valid _)) hst1) unit_val_hasType
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact htail
      · have hres'_eq : res' = res := by simp [res', hodd]
        have heven : e.toNat % 2 = 0 := by omega
        have hcmp20 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 19) (.constant (.int false 256 0)))).eval args env19 st =
            (.ok (.scalar (.bool false)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env18 19 _)) (u256_scalar_valid _))
            (scalar_ref_const_eval (u256_scalar_valid 0))
            (by simp only [Scalar.Comparison.eval, hbit_nat, heven]; decide)
        let env20 := env19.set 20 (.scalar (.bool false))
        obtain ⟨stEnd, htail, hvalEnd, hbEnd, hpbEnd, hpEnd⟩ :=
          hcont_after17 (env20.set 17 (.scalar .unit)) st
            (by simp [env20, env19, env18, env15, env14, env_set_ne, hpR, pR])
            (by simp [env20, env19, env18, env15, env14, env_set_ne, hpB, pB])
            (by simp [env20, env19, env18, env15, env14, env_set_ne, hpE, pE])
            (by rw [hres'_eq]; exact hslot) hb (preservesHeapBounds_refl st) (fun _ _ => rfl)
        refine ⟨stEnd, ?_, hvalEnd, hbEnd, hpbEnd, hpEnd⟩
        dsimp only [expLoopBody]
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval hpE (ptr_val_valid _ _ _ _)) hslot.hl3) (u256_val_hasType e)
        apply mc_bind hcmp15 (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env14 15 _) (bool_val_valid true))
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval
          (by dsimp only [env15, env14]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hpE) (ptr_val_valid _ _ _ _)) hslot.hl3) (u256_val_hasType e)
        apply mc_bind (prim_u256_and_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env15 18 _)) (u256_scalar_valid e))
          (scalar_ref_const_eval (u256_scalar_valid 1))) (u256_val_hasType _)
        apply mc_bind hcmp20 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self env19 20 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact htail

theorem call_opExp (st : State) (base exp : U256)
    (hvalid : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 144 < Memory.addressLimit) :
    ∃ after,
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_opExp [u256Val base, u256Val exp] st .reuse)
        (.finished (.ok (u256Val (EthLib.Execution.Evm.exp base exp))) after) ∧
      after.valid = true ∧
      0 < after.nextAddress ∧
      after.nextAddress ≤ max 8 st.nextAddress ∧
      PreservesHeapBounds st after ∧
      (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  let args : List Value := [u256Val base, u256Val exp]
  have hacc : Generated.fn_opExp.accepts args st = true := by
    simp [Function.accepts, Generated.fn_opExp, args, hvalid, u256_val_hasType]
  obtain ⟨stA1, stS1, stA2, stS2, stA3, stS3, ha1, hs1, ha2, hs2, ha3, hs3, hslot0, hpres0⟩ :=
    alloc_three_slots st 1 base exp hvalid hpos hroom
  have hb0 := heapBoundedBy_of_valid st hvalid
  have hbA1 := heapBoundedBy_of_alloc hb0 (Nat.le_refl _) ha1
  have hbS1 := heapBoundedBy_of_store hbA1 hs1
  have hid1 : stS1.nextId = st.nextId + 1 := by rw [nextId_of_store hs1, nextId_of_alloc ha1]
  have hbA2 := heapBoundedBy_of_alloc hbS1 (by omega) ha2
  have hbS2 := heapBoundedBy_of_store hbA2 hs2
  have hid2 : stS2.nextId = st.nextId + 2 := by rw [nextId_of_store hs2, nextId_of_alloc ha2, hid1]
  have hbA3 := heapBoundedBy_of_alloc hbS2 (by omega) ha3
  have hbS3 := heapBoundedBy_of_store hbA3 hs3
  let pR : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩
  let pB : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩
  let pE : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId + 2, 0⟩
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (u256Val base)
  let env1 := env0.set 1 (u256Val exp)
  let env3 := env1.set 3 pR
  let env4 := env3.set 4 (.scalar .unit)
  let env5 := env4.set 5 pB
  let env6 := env5.set 6 (.scalar .unit)
  let env8 := env6.set 8 pE
  let env9 := env8.set 9 (.scalar .unit)
  have hinv0 : ((1 : U256).toNat * EthLib.Execution.Evm.powMod base.toNat exp.toNat (2 ^ 256)) % 2 ^ 256 =
      EthLib.Execution.Evm.powMod base.toNat exp.toNat (2 ^ 256) := by
    have hlt : EthLib.Execution.Evm.powMod base.toNat exp.toNat (2 ^ 256) < 2 ^ 256 := powMod_lt (by decide : 0 < 2 ^ 256)
    have h1 : (1 : U256).toNat = 1 := rfl
    rw [h1, Nat.one_mul, Nat.mod_eq_of_lt hlt]
  obtain ⟨stEnd, hloop, hvalEnd, hbEnd, hpbEnd, hpEnd⟩ :=
    exp_loop_steps exp.toNat base exp st.nextId st.nextAddress st.nextId (st.nextId + 1) (st.nextId + 2)
      args (Nat.le_refl _) (by omega) (by omega) env9 stS3 1 base exp (Nat.le_refl _) hslot0 hbS3 hinv0
      (by simp [env9, env8, env6, env5, env4, env3, pR, env_set_ne, env_set_self])
      (by simp [env9, env8, env6, env5, pB, env_set_ne, env_set_self])
      (by simp [env9, env8, pE, env_set_ne, env_set_self])
  have hpb_all : PreservesHeapBounds st (Memory.cleanupReusing st.nextId stEnd) :=
    preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha1) <|
    preservesHeapBounds_trans (preservesHeapBounds_of_store hs1) <|
    preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha2) <|
    preservesHeapBounds_trans (preservesHeapBounds_of_store hs2) <|
    preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha3) <|
    preservesHeapBounds_trans (preservesHeapBounds_of_store hs3) <|
    preservesHeapBounds_trans hpbEnd (preservesHeapBounds_of_cleanupReusing stEnd st.nextId)
  refine ⟨Memory.cleanupReusing st.nextId stEnd, ?_,
    Memory.cleanupReusing_valid stEnd st.nextId hvalEnd,
    cleanupReusing_nextAddress_pos st.nextId stEnd,
    cleanupReusing_nextAddress_le hbEnd, hpb_all,
    fun id hid => by rw [cleanupReusing_lookup_lt stEnd st.nextId id hid, hpEnd id hid, hpres0 id hid]⟩
  apply mc_start (fn := Generated.fn_opExp) rfl hacc
  dsimp only [Generated.fn_opExp]
  apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType base)
  apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u256_val_hasType exp)
  apply mc_bind (prim_alloc_eval ha1) (ptr_val_hasType true false u256Ty _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env1 3 _) (ptr_val_valid _ _ _ _))
    (ref_const_eval (u256_val_valid 1)) hs1) unit_val_hasType
  apply mc_bind (prim_alloc_eval ha2) (ptr_val_hasType true false u256Ty _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env4 5 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env5, env4, env3, env1, env0, env_set_ne, env_set_self]) (u256_val_valid base)) hs2) unit_val_hasType
  apply mc_bind (prim_alloc_eval ha3) (ptr_val_hasType true false u256Ty _)
  apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env6 8 _) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env8, env6, env5, env4, env3, env1, env_set_ne, env_set_self]) (u256_val_valid exp)) hs3) unit_val_hasType
  apply mc_block
  apply mc_loop
  exact hloop

/-! ## 4. `fn_opMulmod` (id 6) <-> `EthLib.Execution.Evm.mulmod` -/

/-- Forward segment for the overflow-free modular addition block (`block 51` and `block 67`
    in `fn_opMulmod`): computes `addModNoOverflow a b m` assuming `a < m` and `b < m`. -/
private theorem mc_addMod_block_seg {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {mId aId bId diffId blkId cmpId subId addId : Nat} {next : Code}
    {a b m : U256}
    (ha_lt : a.toNat < m.toNat) (hb_lt : b.toNat < m.toNat)
    (hm_env : env mId = some (u256Val m))
    (ha_env : env aId = some (u256Val a))
    (hb_env : env bId = some (u256Val b))
    (hne_ad : aId ≠ diffId) (hne_ac : aId ≠ cmpId) (hne_bc : bId ≠ cmpId)
    (hne_dc : diffId ≠ cmpId) (hne_bd : bId ≠ diffId) :
    ∃ env',
      Steps prog
        (.suspended ⟨⟨retTy, mark, args, ⟨
          .bind diffId u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local mId) (.local bId)))) <|
          .block blkId u256Ty (
            .bind cmpId (.scalar .bool) (.memory (.scalar (.comparison .ge (.local aId) (.local diffId)))) <|
            .branch (.local cmpId)
              (.bind subId u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local aId) (.local diffId)))) <|
               .jump blkId (.local subId))
              (.bind addId u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local aId) (.local bId)))) <|
               .jump blkId (.local addId))
          ) next, env, st, frames⟩⟩, callers, policy⟩)
        (.suspended ⟨⟨retTy, mark, args, ⟨next, env', st, frames⟩⟩, callers, policy⟩) ∧
      env' blkId = some (u256Val (addModNoOverflow a b m)) ∧
      (∀ id, id ≠ diffId → id ≠ cmpId → id ≠ subId → id ≠ addId → id ≠ blkId → env' id = env id) := by
  let diff := BitVec.ofNat 256 (m.toNat - b.toNat)
  have hdiff_nat : diff.toNat = m.toNat - b.toNat := by
    simp [diff, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show m.toNat - b.toNat < 2 ^ 256 by have := m.isLt; omega)]
  have hsubD : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local mId) (Scalar.Ref.local bId))).eval args env st =
      (.ok (u256Val diff), st) :=
    prim_arith_unchecked_eval (op := .sub) (w := 256) (a := (m.toNat : Nat)) (b := (b.toNat : Nat)) (c := (diff.toNat : Nat))
      (scalar_ref_local_eval (scalarEnv_of_env hm_env) (u256_scalar_valid m))
      (scalar_ref_local_eval (scalarEnv_of_env hb_env) (u256_scalar_valid b))
      (by simp only [Scalar.Arithmetic.eval, hdiff_nat]; omega) (by omega) (by exact_mod_cast diff.isLt)
  let envD := env.set diffId (u256Val diff)
  have haD : envD aId = some (u256Val a) := by dsimp only [envD]; rw [env_set_ne _ _ _ _ hne_ad]; exact ha_env
  have hbD : envD bId = some (u256Val b) := by dsimp only [envD]; rw [env_set_ne _ _ _ _ hne_bd]; exact hb_env
  by_cases hge : a.toNat ≥ diff.toNat
  · have hres_eq : addModNoOverflow a b m = BitVec.ofNat 256 (a.toNat - diff.toNat) := by
      unfold addModNoOverflow; dsimp only
      have hge' : a.toNat ≥ (BitVec.ofNat 256 (m.toNat - b.toNat)).toNat := hge
      simp only [hge', ↓reduceIte]; rfl
    let res := BitVec.ofNat 256 (a.toNat - diff.toNat)
    have hres_nat : res.toNat = a.toNat - diff.toNat := by
      simp [res, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show a.toNat - diff.toNat < 2 ^ 256 by have := a.isLt; omega)]
    have hcmp : (MemoryAir.Prim.scalar (.comparison .ge (Scalar.Ref.local aId) (Scalar.Ref.local diffId))).eval args envD st =
        (.ok (.scalar (.bool true)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env haD) (u256_scalar_valid a))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env diffId _)) (u256_scalar_valid diff))
        (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
    let envC := envD.set cmpId (.scalar (.bool true))
    have hsub : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local aId) (Scalar.Ref.local diffId))).eval args envC st =
        (.ok (u256Val res), st) :=
      prim_arith_unchecked_eval (op := .sub) (w := 256) (a := (a.toNat : Nat)) (b := (diff.toNat : Nat)) (c := (res.toNat : Nat))
        (scalar_ref_local_eval (scalarEnv_of_env (by dsimp only [envC]; rw [env_set_ne _ _ _ _ hne_ac]; exact haD)) (u256_scalar_valid a))
        (scalar_ref_local_eval (scalarEnv_of_env (by dsimp only [envC, envD]; rw [env_set_ne _ _ _ _ hne_dc]; exact env_set_self env diffId _)) (u256_scalar_valid diff))
        (by simp only [Scalar.Arithmetic.eval, hres_nat]; omega) (by omega) (by exact_mod_cast res.isLt)
    let envS := envC.set subId (u256Val res)
    refine ⟨envS.set blkId (u256Val res), ?_, by rw [hres_eq]; exact env_set_self envS blkId _,
      fun id h1 h2 h3 _ h5 => by
        dsimp only [envS, envC, envD]
        rw [env_set_ne _ _ _ _ h5, env_set_ne _ _ _ _ h3, env_set_ne _ _ _ _ h2, env_set_ne _ _ _ _ h1]⟩
    apply mc_bind hsubD (u256_val_hasType diff)
    apply mc_block
    apply mc_bind hcmp (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self envD cmpId _) (bool_val_valid true))
    apply mc_bind hsub (u256_val_hasType res)
    apply mc_jump_hit (ref_local_eval (env_set_self envC subId _) (u256_val_valid res)) (u256_val_hasType res)
    exact Steps.refl _
  · have hres_eq : addModNoOverflow a b m = BitVec.ofNat 256 (a.toNat + b.toNat) := by
      unfold addModNoOverflow; dsimp only
      have hge' : ¬ (a.toNat ≥ (BitVec.ofNat 256 (m.toNat - b.toNat)).toNat) := hge
      simp only [hge', ↓reduceIte]
    let res := BitVec.ofNat 256 (a.toNat + b.toNat)
    have hres_nat : res.toNat = a.toNat + b.toNat := by
      simp [res, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show a.toNat + b.toNat < 2 ^ 256 by have := m.isLt; omega)]
    have hcmp : (MemoryAir.Prim.scalar (.comparison .ge (Scalar.Ref.local aId) (Scalar.Ref.local diffId))).eval args envD st =
        (.ok (.scalar (.bool false)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env haD) (u256_scalar_valid a))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env diffId _)) (u256_scalar_valid diff))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
    let envC := envD.set cmpId (.scalar (.bool false))
    have hadd : (MemoryAir.Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local aId) (Scalar.Ref.local bId))).eval args envC st =
        (.ok (u256Val res), st) :=
      prim_arith_unchecked_eval (op := .add) (w := 256) (a := (a.toNat : Nat)) (b := (b.toNat : Nat)) (c := (res.toNat : Nat))
        (scalar_ref_local_eval (scalarEnv_of_env (by dsimp only [envC]; rw [env_set_ne _ _ _ _ hne_ac]; exact haD)) (u256_scalar_valid a))
        (scalar_ref_local_eval (scalarEnv_of_env (by dsimp only [envC]; rw [env_set_ne _ _ _ _ hne_bc]; exact hbD)) (u256_scalar_valid b))
        (by simp only [Scalar.Arithmetic.eval, hres_nat]; omega) (by omega) (by exact_mod_cast res.isLt)
    let envA := envC.set addId (u256Val res)
    refine ⟨envA.set blkId (u256Val res), ?_, by rw [hres_eq]; exact env_set_self envA blkId _,
      fun id h1 h2 _ h4 h5 => by
        dsimp only [envA, envC, envD]
        rw [env_set_ne _ _ _ _ h5, env_set_ne _ _ _ _ h4, env_set_ne _ _ _ _ h2, env_set_ne _ _ _ _ h1]⟩
    apply mc_bind hsubD (u256_val_hasType diff)
    apply mc_block
    apply mc_bind hcmp (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self envD cmpId _) (bool_val_valid false))
    apply mc_bind hadd (u256_val_hasType res)
    apply mc_jump_hit (ref_local_eval (env_set_self envC addId _) (u256_val_valid res)) (u256_val_hasType res)
    exact Steps.refl _

private def mulmodLoopBody : Code :=
  .block 39 (.scalar .unit) (
    .bind 40 u256Ty (.memory (.load (.local 22))) <|
    .bind 41 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 40) (.constant (.int false 256 0))))) <|
    .branch (.local 41)
      (.block 43 (.scalar .unit) (
         .bind 44 u256Ty (.memory (.load (.local 22))) <|
         .bind 45 u256Ty (.memory (.scalar (.bitAnd (.local 44) (.constant (.int false 256 1))))) <|
         .bind 46 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 45) (.constant (.int false 256 0))))) <|
         .branch (.local 46)
           (.bind 47 u256Ty (.memory (.load (.local 35))) <|
            .bind 48 u256Ty (.memory (.load (.local 9))) <|
            .bind 50 u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 2) (.local 48)))) <|
            .block 51 u256Ty (
              .bind 52 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 47) (.local 50)))) <|
              .branch (.local 52)
                (.bind 53 u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 47) (.local 50)))) <|
                 .jump 51 (.local 53))
                (.bind 55 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 47) (.local 48)))) <|
                 .jump 51 (.local 55))
            ) <|
            .bind 59 (.scalar .unit) (.memory (.store (.local 35) (.local 51))) <|
            .jump 43 (.constant (.scalar .unit)))
           (.jump 43 (.constant (.scalar .unit)))
       ) <|
       .bind 63 u256Ty (.memory (.load (.local 9))) <|
       .bind 64 u256Ty (.memory (.load (.local 9))) <|
       .bind 66 u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 2) (.local 64)))) <|
       .block 67 u256Ty (
         .bind 68 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 63) (.local 66)))) <|
         .branch (.local 68)
           (.bind 69 u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 63) (.local 66)))) <|
            .jump 67 (.local 69))
           (.bind 71 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 63) (.local 64)))) <|
            .jump 67 (.local 71))
       ) <|
       .bind 75 (.scalar .unit) (.memory (.store (.local 9) (.local 67))) <|
       .bind 76 u256Ty (.memory (.load (.local 22))) <|
       .bind 77 u256Ty (.memory (.scalar (.shiftRight (.local 76) (.constant (.int false 8 1))))) <|
       .bind 78 (.scalar .unit) (.memory (.store (.local 22) (.local 77))) <|
       .jump 39 (.constant (.scalar .unit)))
      (.jump 37 (.constant (.scalar .unit)))
  ) (.repeat rfl 38)

private def mulmodAfterLoop : Code :=
  .bind 84 u256Ty (.memory (.load (.local 35))) (.jump 3 (.local 84))

private theorem mulmod_loop_steps (n : Nat) (x y m : U256) (hm : m ≠ 0)
    (mark cursor idA idB idR : Nat) (args : List Value)
    (hidA : mark ≤ idA) (hidB : mark ≤ idB) (hidR : mark ≤ idR) :
    ∀ (env : MemoryAir.Env) (st : State) (a b res : U256),
      b.toNat ≤ n →
      a.toNat < m.toNat →
      res.toNat < m.toNat →
      ThreeSlotState st idA idB idR a b res →
      HeapBoundedBy st.heap mark cursor →
      (res.toNat + a.toNat * b.toNat) % m.toNat = (x.toNat * y.toNat) % m.toNat →
      env 2 = some (u256Val m) →
      env 9 = some (.pointer (.pointer true false u256Ty) ⟨idA, 0⟩) →
      env 22 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) →
      env 35 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) →
      ∃ stEnd,
        Steps Generated.functions
          (.suspended ⟨⟨u256Ty, mark, args, ⟨mulmodLoopBody, env, st,
            [.loop 38 mulmodLoopBody,
             .block 37 (.scalar .unit) mulmodAfterLoop,
             .block 3 u256Ty (.ret (.local 3))]⟩⟩, [], .reuse⟩)
          (.finished (.ok (u256Val (EthLib.Execution.Evm.mulmod x y m)))
            (Memory.cleanupReusing mark stEnd)) ∧
        stEnd.valid = true ∧
        HeapBoundedBy stEnd.heap mark cursor ∧
        PreservesHeapBounds st stEnd ∧
        (∀ id < mark, stEnd.heap.lookup id = st.heap.lookup id) := by
  have hm_pos : 0 < m.toNat := by
    cases Nat.eq_zero_or_pos m.toNat with
    | inl h0 => exact absurd (BitVec.eq_of_toNat_eq h0) hm
    | inr hp => exact hp
  induction n using Nat.strongRecOn with
  | ind n ih =>
    intro env st a b res hle ha_lt hres_lt hslot hb hinv hm_env hpA hpB hpR
    let pA : Value := .pointer (.pointer true false u256Ty) ⟨idA, 0⟩
    let pB : Value := .pointer (.pointer true false u256Ty) ⟨idB, 0⟩
    let pR : Value := .pointer (.pointer true false u256Ty) ⟨idR, 0⟩
    by_cases hb0 : b = 0
    · subst hb0
      have hres_eq : res = EthLib.Execution.Evm.mulmod x y m := by
        unfold EthLib.Execution.Evm.mulmod
        simp only [hm, ↓reduceIte]
        apply BitVec.eq_of_toNat_eq
        simp only [BitVec.toNat_ofNat]
        have hlt_xy : (x.toNat * y.toNat) % m.toNat < 2 ^ 256 :=
          Nat.lt_trans (Nat.mod_lt _ hm_pos) m.isLt
        rw [Nat.mod_eq_of_lt hlt_xy, ← hinv]
        simpa using (Nat.mod_eq_of_lt hres_lt).symm
      let env40 := env.set 40 (u256Val 0)
      let env41 := env40.set 41 (.scalar (.bool false))
      let env37 := env41.set 37 (.scalar .unit)
      let env84 := env37.set 84 (u256Val res)
      have hcmp41 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 40) (.constant (.int false 256 0)))).eval args env40 st =
          (.ok (.scalar (.bool false)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 40 _)) (u256_scalar_valid 0))
          (scalar_ref_const_eval (u256_scalar_valid 0)) (by decide)
      refine ⟨st, ?_, hslot.hvalid, hb, preservesHeapBounds_refl st, fun _ _ => rfl⟩
      rw [← hres_eq]
      dsimp only [mulmodLoopBody]
      apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval hpB (ptr_val_valid _ _ _ _)) hslot.hl2) (u256_val_hasType 0)
      apply mc_bind hcmp41 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env40 41 _) (bool_val_valid false))
      apply mc_jump_miss2_loop (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType
      dsimp only [mulmodAfterLoop]
      apply mc_bind (prim_load_eval (ref_local_eval
        (by dsimp only [env37, env41, env40]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hpR)
        (ptr_val_valid _ _ _ _)) hslot.hl3) (u256_val_hasType res)
      apply mc_jump_hit (ref_local_eval (env_set_self env37 84 _) (u256_val_valid res)) (u256_val_hasType res)
      exact mc_ret_top (ref_local_eval (env_set_self env84 3 _) (u256_val_valid res)) (u256_val_hasType res)
    · have hb_nz : b.toNat ≠ 0 := fun h => hb0 (BitVec.eq_of_toNat_eq h)
      have ⟨ha'_lt, hres'_lt, hinv'⟩ := mulmod_step_invariant hm_pos ha_lt hres_lt hinv
      let res' := if b.toNat % 2 = 1 then addModNoOverflow res a m else res
      let a' := addModNoOverflow a a m
      let b' := b >>> 1
      have hb'_lt : b'.toNat < n := by
        have : b'.toNat = b.toNat / 2 := by simp [b', BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
        omega
      let env40 := env.set 40 (u256Val b)
      let env41 := env40.set 41 (.scalar (.bool true))
      have hcmp41 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 40) (.constant (.int false 256 0)))).eval args env40 st =
          (.ok (.scalar (.bool true)), st) :=
        prim_cmp_u_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 40 _)) (u256_scalar_valid b))
          (scalar_ref_const_eval (u256_scalar_valid 0))
          (by simp only [Scalar.Comparison.eval, decide_eq_true_eq]; omega)
      have hbit_nat : (b &&& 1).toNat = b.toNat % 2 := by
        rw [BitVec.toNat_and, show (1 : U256).toNat = 1 from rfl, Nat.and_one_is_mod]
      have hcont_after43 : ∀ (env43 : MemoryAir.Env) (st1 : State),
          env43 2 = some (u256Val m) →
          env43 9 = some pA → env43 22 = some pB → env43 35 = some pR →
          ThreeSlotState st1 idA idB idR a b res' →
          HeapBoundedBy st1.heap mark cursor →
          PreservesHeapBounds st st1 →
          (∀ id < mark, st1.heap.lookup id = st.heap.lookup id) →
          ∃ stEnd,
            Steps Generated.functions
              (.suspended ⟨⟨u256Ty, mark, args, ⟨
                (.bind 63 u256Ty (.memory (.load (.local 9))) <|
                 .bind 64 u256Ty (.memory (.load (.local 9))) <|
                 .bind 66 u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 2) (.local 64)))) <|
                 .block 67 u256Ty (
                   .bind 68 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 63) (.local 66)))) <|
                   .branch (.local 68)
                     (.bind 69 u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 63) (.local 66)))) <|
                      .jump 67 (.local 69))
                     (.bind 71 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 63) (.local 64)))) <|
                      .jump 67 (.local 71))
                 ) <|
                 .bind 75 (.scalar .unit) (.memory (.store (.local 9) (.local 67))) <|
                 .bind 76 u256Ty (.memory (.load (.local 22))) <|
                 .bind 77 u256Ty (.memory (.scalar (.shiftRight (.local 76) (.constant (.int false 8 1))))) <|
                 .bind 78 (.scalar .unit) (.memory (.store (.local 22) (.local 77))) <|
                 .jump 39 (.constant (.scalar .unit))),
                env43, st1,
                [.block 39 (.scalar .unit) (.repeat rfl 38),
                 .loop 38 mulmodLoopBody,
                 .block 37 (.scalar .unit) mulmodAfterLoop,
                 .block 3 u256Ty (.ret (.local 3))]⟩⟩, [], .reuse⟩)
              (.finished (.ok (u256Val (EthLib.Execution.Evm.mulmod x y m)))
                (Memory.cleanupReusing mark stEnd)) ∧
            stEnd.valid = true ∧
            HeapBoundedBy stEnd.heap mark cursor ∧
            PreservesHeapBounds st stEnd ∧
            (∀ id < mark, stEnd.heap.lookup id = st.heap.lookup id) := by
        intro env43 st1 hm43 hA43 hB43 hR43 hsl1 hb1 hpb1 hp1
        let env63 := env43.set 63 (u256Val a)
        let env64 := env63.set 64 (u256Val a)
        let fr39 : List (Control.Machine.Frame Ty Prim MemoryAir.Ref) :=
          [.block 39 (.scalar .unit) (.repeat rfl 38),
           .loop 38 mulmodLoopBody,
           .block 37 (.scalar .unit) mulmodAfterLoop,
           .block 3 u256Ty (.ret (.local 3))]
        let after67 : Code :=
          .bind 75 (.scalar .unit) (.memory (.store (.local 9) (.local 67))) <|
          .bind 76 u256Ty (.memory (.load (.local 22))) <|
          .bind 77 u256Ty (.memory (.scalar (.shiftRight (.local 76) (.constant (.int false 8 1))))) <|
          .bind 78 (.scalar .unit) (.memory (.store (.local 22) (.local 77))) <|
          .jump 39 (.constant (.scalar .unit))
        obtain ⟨env67, hseg67, hval67, hoth67⟩ :=
          mc_addMod_block_seg (prog := Generated.functions) (retTy := u256Ty) (mark := mark)
            (args := args) (env := env64) (st := st1) (frames := fr39) (callers := []) (policy := .reuse)
            (mId := 2) (aId := 63) (bId := 64) (diffId := 66) (blkId := 67) (cmpId := 68)
            (subId := 69) (addId := 71) (next := after67) ha_lt ha_lt
            (by dsimp only [env64, env63]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hm43)
            (by dsimp only [env64]; rw [env_set_ne _ _ _ _ (by decide)]; exact env_set_self env43 63 _)
            (env_set_self env63 64 _)
            (by decide) (by decide) (by decide) (by decide) (by decide)
        obtain ⟨st2, hst2, hsl2, hoth2⟩ := threeSlot_store1 (w := a') hsl1
        have hb2 := heapBoundedBy_of_store hb1 hst2
        obtain ⟨st3, hst3, hsl3, hoth3⟩ := threeSlot_store2 (w := b') hsl2
        have hb3 := heapBoundedBy_of_store hb2 hst3
        have hm67 : env67 2 = some (u256Val m) := by
          rw [hoth67 2 (by decide) (by decide) (by decide) (by decide) (by decide)]
          dsimp only [env64, env63]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hm43
        have hA67 : env67 9 = some pA := by
          rw [hoth67 9 (by decide) (by decide) (by decide) (by decide) (by decide)]
          dsimp only [env64, env63]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hA43
        have hB67 : env67 22 = some pB := by
          rw [hoth67 22 (by decide) (by decide) (by decide) (by decide) (by decide)]
          dsimp only [env64, env63]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hB43
        have hR67 : env67 35 = some pR := by
          rw [hoth67 35 (by decide) (by decide) (by decide) (by decide) (by decide)]
          dsimp only [env64, env63]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hR43
        let env75 := env67.set 75 (.scalar .unit)
        let env76 := env75.set 76 (u256Val b)
        let env77 := env76.set 77 (u256Val b')
        let env78 := env77.set 78 (.scalar .unit)
        let env39 := env78.set 39 (.scalar .unit)
        obtain ⟨stEnd, hrec, hvalEnd, hbEnd, hpbEnd, hpEnd⟩ :=
          ih b'.toNat hb'_lt env39 st3 a' b' res' (Nat.le_refl _) ha'_lt hres'_lt hsl3 hb3 hinv'
            (by simp [env39, env78, env77, env76, env75, env_set_ne, hm67])
            (by simp [env39, env78, env77, env76, env75, env_set_ne, hA67, pA])
            (by simp [env39, env78, env77, env76, env75, env_set_ne, hB67, pB])
            (by simp [env39, env78, env77, env76, env75, env_set_ne, hR67, pR])
        refine ⟨stEnd, ?_, hvalEnd, hbEnd,
          preservesHeapBounds_trans hpb1 (preservesHeapBounds_trans (preservesHeapBounds_of_store hst2)
            (preservesHeapBounds_trans (preservesHeapBounds_of_store hst3) hpbEnd)),
          fun id hid => by
          rw [hpEnd id hid, hoth3 id (by omega), hoth2 id (by omega), hp1 id hid]⟩
        apply mc_bind (prim_load_eval (ref_local_eval hA43 (ptr_val_valid _ _ _ _)) hsl1.hl1) (u256_val_hasType a)
        apply mc_bind (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; exact hA43) (ptr_val_valid _ _ _ _)) hsl1.hl1) (u256_val_hasType a)
        refine mc_trans hseg67 ?_
        dsimp only [after67, fr39]
        apply mc_bind (prim_store_eval (ref_local_eval hA67 (ptr_val_valid _ _ _ _))
          (ref_local_eval hval67 (u256_val_valid a')) hst2) unit_val_hasType
        apply mc_bind (prim_load_eval (ref_local_eval (by rw [env_set_ne _ _ _ _ (by decide)]; exact hB67) (ptr_val_valid _ _ _ _)) hsl2.hl2) (u256_val_hasType b)
        apply mc_bind (prim_u256_shr_eval (by decide)
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env75 76 _)) (u256_scalar_valid b))
          (scalar_ref_const_eval (u8_scalar_valid (by decide)))) (u256_val_hasType b')
        apply mc_bind (prim_store_eval (ref_local_eval
          (by dsimp only [env77, env76, env75]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hB67)
          (ptr_val_valid _ _ _ _)) (ref_local_eval (env_set_self env76 77 _) (u256_val_valid b')) hst3) unit_val_hasType
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_repeat_hit
        exact hrec
      -- Step into block 39 -> branch 41 -> block 43
      let env44 := env41.set 44 (u256Val b)
      let env45 := env44.set 45 (u256Val (b &&& 1))
      by_cases hodd : b.toNat % 2 = 1
      · have hres'_eq : res' = addModNoOverflow res a m := by simp [res', hodd]
        have hcmp46 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 45) (.constant (.int false 256 0)))).eval args env45 st =
            (.ok (.scalar (.bool true)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env44 45 _)) (u256_scalar_valid _))
            (scalar_ref_const_eval (u256_scalar_valid 0))
            (by simp only [Scalar.Comparison.eval, hbit_nat, hodd]; decide)
        let env46 := env45.set 46 (.scalar (.bool true))
        let env47 := env46.set 47 (u256Val res)
        let env48 := env47.set 48 (u256Val a)
        let after43 : Code :=
          .bind 63 u256Ty (.memory (.load (.local 9))) <|
          .bind 64 u256Ty (.memory (.load (.local 9))) <|
          .bind 66 u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 2) (.local 64)))) <|
          .block 67 u256Ty (
            .bind 68 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 63) (.local 66)))) <|
            .branch (.local 68)
              (.bind 69 u256Ty (.memory (.scalar (.arithmetic .sub .unchecked (.local 63) (.local 66)))) <|
               .jump 67 (.local 69))
              (.bind 71 u256Ty (.memory (.scalar (.arithmetic .add .unchecked (.local 63) (.local 64)))) <|
               .jump 67 (.local 71))
          ) <|
          .bind 75 (.scalar .unit) (.memory (.store (.local 9) (.local 67))) <|
          .bind 76 u256Ty (.memory (.load (.local 22))) <|
          .bind 77 u256Ty (.memory (.scalar (.shiftRight (.local 76) (.constant (.int false 8 1))))) <|
          .bind 78 (.scalar .unit) (.memory (.store (.local 22) (.local 77))) <|
          .jump 39 (.constant (.scalar .unit))
        let fr43 : List (Control.Machine.Frame Ty Prim MemoryAir.Ref) :=
          [.block 43 (.scalar .unit) after43,
           .block 39 (.scalar .unit) (.repeat rfl 38),
           .loop 38 mulmodLoopBody,
           .block 37 (.scalar .unit) mulmodAfterLoop,
           .block 3 u256Ty (.ret (.local 3))]
        let after51 : Code :=
          .bind 59 (.scalar .unit) (.memory (.store (.local 35) (.local 51))) <|
          .jump 43 (.constant (.scalar .unit))
        obtain ⟨env51, hseg51, hval51, hoth51⟩ :=
          mc_addMod_block_seg (prog := Generated.functions) (retTy := u256Ty) (mark := mark)
            (args := args) (env := env48) (st := st) (frames := fr43) (callers := []) (policy := .reuse)
            (mId := 2) (aId := 47) (bId := 48) (diffId := 50) (blkId := 51) (cmpId := 52)
            (subId := 53) (addId := 55) (next := after51) hres_lt ha_lt
            (by simp [env48, env47, env46, env45, env44, env41, env40, env_set_ne, hm_env])
            (by dsimp only [env48]; rw [env_set_ne _ _ _ _ (by decide)]; exact env_set_self env46 47 _)
            (env_set_self env47 48 _)
            (by decide) (by decide) (by decide) (by decide) (by decide)
        obtain ⟨st1, hst1, hsl1, hoth1⟩ := threeSlot_store3 (w := addModNoOverflow res a m) hslot
        have hb1 := heapBoundedBy_of_store hb hst1
        have hm51 : env51 2 = some (u256Val m) := by
          rw [hoth51 2 (by decide) (by decide) (by decide) (by decide) (by decide)]
          simp [env48, env47, env46, env45, env44, env41, env40, env_set_ne, hm_env]
        have hA51 : env51 9 = some pA := by
          rw [hoth51 9 (by decide) (by decide) (by decide) (by decide) (by decide)]
          simp [env48, env47, env46, env45, env44, env41, env40, env_set_ne, hpA, pA]
        have hB51 : env51 22 = some pB := by
          rw [hoth51 22 (by decide) (by decide) (by decide) (by decide) (by decide)]
          simp [env48, env47, env46, env45, env44, env41, env40, env_set_ne, hpB, pB]
        have hR51 : env51 35 = some pR := by
          rw [hoth51 35 (by decide) (by decide) (by decide) (by decide) (by decide)]
          simp [env48, env47, env46, env45, env44, env41, env40, env_set_ne, hpR, pR]
        let env59 := env51.set 59 (.scalar .unit)
        obtain ⟨stEnd, htail, hvalEnd, hbEnd, hpbEnd, hpEnd⟩ :=
          hcont_after43 (env59.set 43 (.scalar .unit)) st1
            (by dsimp only [env59]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hm51)
            (by dsimp only [env59]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hA51)
            (by dsimp only [env59]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hB51)
            (by dsimp only [env59]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hR51)
            (by rw [hres'_eq]; exact hsl1) hb1 (preservesHeapBounds_of_store hst1) (fun id hid => hoth1 id (by omega))
        refine ⟨stEnd, ?_, hvalEnd, hbEnd, hpbEnd, hpEnd⟩
        dsimp only [mulmodLoopBody]
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval hpB (ptr_val_valid _ _ _ _)) hslot.hl2) (u256_val_hasType b)
        apply mc_bind hcmp41 (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env40 41 _) (bool_val_valid true))
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval
          (by dsimp only [env41, env40]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hpB) (ptr_val_valid _ _ _ _)) hslot.hl2) (u256_val_hasType b)
        apply mc_bind (prim_u256_and_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env41 44 _)) (u256_scalar_valid b))
          (scalar_ref_const_eval (u256_scalar_valid 1))) (u256_val_hasType _)
        apply mc_bind hcmp46 (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env45 46 _) (bool_val_valid true))
        apply mc_bind (prim_load_eval (ref_local_eval
          (by simp [env46, env45, env44, env41, env40, env_set_ne, hpR]) (ptr_val_valid _ _ _ _)) hslot.hl3) (u256_val_hasType res)
        apply mc_bind (prim_load_eval (ref_local_eval
          (by simp [env47, env46, env45, env44, env41, env40, env_set_ne, hpA]) (ptr_val_valid _ _ _ _)) hslot.hl1) (u256_val_hasType a)
        refine mc_trans hseg51 ?_
        dsimp only [after51, fr43]
        apply mc_bind (prim_store_eval (ref_local_eval hR51 (ptr_val_valid _ _ _ _))
          (ref_local_eval hval51 (u256_val_valid _)) hst1) unit_val_hasType
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact htail
      · have hres'_eq : res' = res := by simp [res', hodd]
        have heven : b.toNat % 2 = 0 := by omega
        have hcmp46 : (MemoryAir.Prim.scalar (.comparison .ne (Scalar.Ref.local 45) (.constant (.int false 256 0)))).eval args env45 st =
            (.ok (.scalar (.bool false)), st) :=
          prim_cmp_u_eval
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env44 45 _)) (u256_scalar_valid _))
            (scalar_ref_const_eval (u256_scalar_valid 0))
            (by simp only [Scalar.Comparison.eval, hbit_nat, heven]; decide)
        let env46 := env45.set 46 (.scalar (.bool false))
        obtain ⟨stEnd, htail, hvalEnd, hbEnd, hpbEnd, hpEnd⟩ :=
          hcont_after43 (env46.set 43 (.scalar .unit)) st
            (by simp [env46, env45, env44, env41, env40, env_set_ne, hm_env])
            (by simp [env46, env45, env44, env41, env40, env_set_ne, hpA, pA])
            (by simp [env46, env45, env44, env41, env40, env_set_ne, hpB, pB])
            (by simp [env46, env45, env44, env41, env40, env_set_ne, hpR, pR])
            (by rw [hres'_eq]; exact hslot) hb (preservesHeapBounds_refl st) (fun _ _ => rfl)
        refine ⟨stEnd, ?_, hvalEnd, hbEnd, hpbEnd, hpEnd⟩
        dsimp only [mulmodLoopBody]
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval hpB (ptr_val_valid _ _ _ _)) hslot.hl2) (u256_val_hasType b)
        apply mc_bind hcmp41 (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self env40 41 _) (bool_val_valid true))
        apply mc_block
        apply mc_bind (prim_load_eval (ref_local_eval
          (by dsimp only [env41, env40]; rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide)]; exact hpB) (ptr_val_valid _ _ _ _)) hslot.hl2) (u256_val_hasType b)
        apply mc_bind (prim_u256_and_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env41 44 _)) (u256_scalar_valid b))
          (scalar_ref_const_eval (u256_scalar_valid 1))) (u256_val_hasType _)
        apply mc_bind hcmp46 (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self env45 46 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact htail

theorem call_opMulmod (st : State) (x y m : U256)
    (hvalid : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 144 < Memory.addressLimit) :
    ∃ after,
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_opMulmod [u256Val x, u256Val y, u256Val m] st .reuse)
        (.finished (.ok (u256Val (EthLib.Execution.Evm.mulmod x y m))) after) ∧
      after.valid = true ∧
      0 < after.nextAddress ∧
      after.nextAddress ≤ max 8 st.nextAddress ∧
      PreservesHeapBounds st after ∧
      (∀ id < st.nextId, after.heap.lookup id = st.heap.lookup id) := by
  let args : List Value := [u256Val x, u256Val y, u256Val m]
  have hacc : Generated.fn_opMulmod.accepts args st = true := by
    simp [Function.accepts, Generated.fn_opMulmod, args, hvalid, u256_val_hasType]
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (u256Val x)
  let env1 := env0.set 1 (u256Val y)
  let env2 := env1.set 2 (u256Val m)
  by_cases hm0 : m = 0
  · subst hm0
    let after := Memory.cleanupReusing st.nextId st
    refine ⟨after, ?_, Memory.cleanupReusing_valid st st.nextId hvalid,
      cleanupReusing_nextAddress_pos st.nextId st,
      cleanupReusing_nextAddress_le (heapBoundedBy_of_valid st hvalid),
      preservesHeapBounds_of_cleanupReusing st st.nextId,
      fun id hid => cleanupReusing_lookup_lt st st.nextId id hid⟩
    have hm_res : EthLib.Execution.Evm.mulmod x y 0 = 0 := by simp [EthLib.Execution.Evm.mulmod]
    rw [hm_res]
    have hcmp5 : (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 2) (.constant (.int false 256 0)))).eval args env2 st =
        (.ok (.scalar (.bool true)), st) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env1 2 _)) (u256_scalar_valid 0))
        (scalar_ref_const_eval (u256_scalar_valid 0)) (by decide)
    let env5 := env2.set 5 (.scalar (.bool true))
    apply mc_start (fn := Generated.fn_opMulmod) rfl hacc
    dsimp only [Generated.fn_opMulmod]
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType x)
    apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u256_val_hasType y)
    apply mc_bind (prim_arg_eval (i := 2) (args := args) rfl) (u256_val_hasType 0)
    apply mc_block
    apply mc_block
    apply mc_bind hcmp5 (bool_val_hasType true)
    apply mc_branch_true (ref_local_eval (env_set_self env2 5 _) (bool_val_valid true))
    apply mc_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
    exact mc_ret_top (ref_local_eval (env_set_self env5 3 _) (u256_val_valid 0)) (u256_val_hasType 0)
  · have hm_nz : m.toNat ≠ 0 := fun h => hm0 (BitVec.eq_of_toNat_eq h)
    have hm_pos : 0 < m.toNat := Nat.pos_of_ne_zero hm_nz
    let qx := BitVec.ofNat 256 (x.toNat / m.toNat)
    let a0 : U256 := x - qx * m
    have ha0_nat : a0.toNat = x.toNat % m.toNat := by
      have hdiv_le : x.toNat / m.toNat * m.toNat ≤ x.toNat := Nat.div_mul_le_self _ _
      have hq_lt : x.toNat / m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) x.isLt
      have hprod_lt : x.toNat / m.toNat * m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt hdiv_le x.isLt
      have hrem_eq : x.toNat - x.toNat / m.toNat * m.toNat = x.toNat % m.toNat := by
        have := Nat.div_add_mod x.toNat m.toNat; rw [Nat.mul_comm] at this; omega
      have hrem_lt : x.toNat % m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.mod_le _ _) x.isLt
      simp only [a0, qx, BitVec.toNat_sub, BitVec.toNat_mul, BitVec.toNat_ofNat,
        Nat.mod_eq_of_lt hq_lt, Nat.mod_eq_of_lt hprod_lt]
      rw [show 2 ^ 256 - x.toNat / m.toNat * m.toNat + x.toNat =
        (x.toNat - x.toNat / m.toNat * m.toNat) + 2 ^ 256 by omega,
        Nat.add_mod_right, hrem_eq, Nat.mod_eq_of_lt hrem_lt]
    let qy := BitVec.ofNat 256 (y.toNat / m.toNat)
    let b0 : U256 := y - qy * m
    have hb0_nat : b0.toNat = y.toNat % m.toNat := by
      have hdiv_le : y.toNat / m.toNat * m.toNat ≤ y.toNat := Nat.div_mul_le_self _ _
      have hq_lt : y.toNat / m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) y.isLt
      have hprod_lt : y.toNat / m.toNat * m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt hdiv_le y.isLt
      have hrem_eq : y.toNat - y.toNat / m.toNat * m.toNat = y.toNat % m.toNat := by
        have := Nat.div_add_mod y.toNat m.toNat; rw [Nat.mul_comm] at this; omega
      have hrem_lt : y.toNat % m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.mod_le _ _) y.isLt
      simp only [b0, qy, BitVec.toNat_sub, BitVec.toNat_mul, BitVec.toNat_ofNat,
        Nat.mod_eq_of_lt hq_lt, Nat.mod_eq_of_lt hprod_lt]
      rw [show 2 ^ 256 - y.toNat / m.toNat * m.toNat + y.toNat =
        (y.toNat - y.toNat / m.toNat * m.toNat) + 2 ^ 256 by omega,
        Nat.add_mod_right, hrem_eq, Nat.mod_eq_of_lt hrem_lt]
    obtain ⟨stA1, stS1, stA2, stS2, stA3, stS3, ha1, hs1, ha2, hs2, ha3, hs3, hslot0, hpres0⟩ :=
      alloc_three_slots st a0 b0 0 hvalid hpos hroom
    have hb_v0 := heapBoundedBy_of_valid st hvalid
    have hbA1 := heapBoundedBy_of_alloc hb_v0 (Nat.le_refl _) ha1
    have hbS1 := heapBoundedBy_of_store hbA1 hs1
    have hid1 : stS1.nextId = st.nextId + 1 := by rw [nextId_of_store hs1, nextId_of_alloc ha1]
    have hbA2 := heapBoundedBy_of_alloc hbS1 (by omega) ha2
    have hbS2 := heapBoundedBy_of_store hbA2 hs2
    have hid2 : stS2.nextId = st.nextId + 2 := by rw [nextId_of_store hs2, nextId_of_alloc ha2, hid1]
    have hbA3 := heapBoundedBy_of_alloc hbS2 (by omega) ha3
    have hbS3 := heapBoundedBy_of_store hbA3 hs3
    let pA : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩
    let pB : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩
    let pR : Value := .pointer (.pointer true false u256Ty) ⟨st.nextId + 2, 0⟩
    let env5 := env2.set 5 (.scalar (.bool false))
    let env4 := env5.set 4 (.scalar .unit)
    let env9 := env4.set 9 pA
    let env12 := env9.set 12 (.scalar (.bool false))
    let env11 := env12.set 11 (.scalar .unit)
    let env16 := env11.set 16 (u256Val qx)
    let env17 := env16.set 17 (u256Val (qx * m))
    let env18 := env17.set 18 (u256Val a0)
    let env10 := env18.set 10 (u256Val a0)
    let env20 := env10.set 20 (.scalar .unit)
    let env22 := env20.set 22 pB
    let env25 := env22.set 25 (.scalar (.bool false))
    let env24 := env25.set 24 (.scalar .unit)
    let env29 := env24.set 29 (u256Val qy)
    let env30 := env29.set 30 (u256Val (qy * m))
    let env31 := env30.set 31 (u256Val b0)
    let env23 := env31.set 23 (u256Val b0)
    let env33 := env23.set 33 (.scalar .unit)
    let env35 := env33.set 35 pR
    let env36 := env35.set 36 (.scalar .unit)
    have hcmp_f : ∀ (e : MemoryAir.Env) (s : State), e 2 = some (u256Val m) →
        (MemoryAir.Prim.scalar (.comparison .eq (Scalar.Ref.local 2) (.constant (.int false 256 0)))).eval args e s =
          (.ok (.scalar (.bool false)), s) :=
      fun e s hm2 => prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env hm2) (u256_scalar_valid m))
        (scalar_ref_const_eval (u256_scalar_valid 0))
        (by simp only [Scalar.Comparison.eval]; exact decide_eq_false (by omega))
    have ha0_lt : a0.toNat < m.toNat := by rw [ha0_nat]; exact Nat.mod_lt _ hm_pos
    have hinv0 : ((0 : U256).toNat + a0.toNat * b0.toNat) % m.toNat = (x.toNat * y.toNat) % m.toNat := by
      have h0 : (0 : U256).toNat = 0 := rfl
      rw [h0, Nat.zero_add, ha0_nat, hb0_nat, ← Nat.mul_mod]
    obtain ⟨stEnd, hloop, hvalEnd, hbEnd, hpbEnd, hpEnd⟩ :=
      mulmod_loop_steps b0.toNat x y m hm0 st.nextId st.nextAddress
        st.nextId (st.nextId + 1) (st.nextId + 2) args (Nat.le_refl _) (by omega) (by omega)
        env36 stS3 a0 b0 0 (Nat.le_refl _) ha0_lt (by simpa using hm_pos) hslot0 hbS3 hinv0
        (by simp [env36, env35, env33, env23, env31, env30, env29, env24, env25, env22, env20, env10, env18, env17, env16, env11, env12, env9, env4, env5, env2, env_set_ne, env_set_self])
        (by simp [env36, env35, env33, env23, env31, env30, env29, env24, env25, env22, env20, env10, env18, env17, env16, env11, env12, env9, pA, env_set_ne, env_set_self])
        (by simp [env36, env35, env33, env23, env31, env30, env29, env24, env25, env22, pB, env_set_ne, env_set_self])
        (by simp [env36, env35, pR, env_set_ne, env_set_self])
    have hpb_all : PreservesHeapBounds st (Memory.cleanupReusing st.nextId stEnd) :=
      preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha1) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_store hs1) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha2) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_store hs2) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha3) <|
      preservesHeapBounds_trans (preservesHeapBounds_of_store hs3) <|
      preservesHeapBounds_trans hpbEnd (preservesHeapBounds_of_cleanupReusing stEnd st.nextId)
    refine ⟨Memory.cleanupReusing st.nextId stEnd, ?_,
      Memory.cleanupReusing_valid stEnd st.nextId hvalEnd,
      cleanupReusing_nextAddress_pos st.nextId stEnd,
      cleanupReusing_nextAddress_le hbEnd, hpb_all,
      fun id hid => by rw [cleanupReusing_lookup_lt stEnd st.nextId id hid, hpEnd id hid, hpres0 id hid]⟩
    apply mc_start (fn := Generated.fn_opMulmod) rfl hacc
    dsimp only [Generated.fn_opMulmod]
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (u256_val_hasType x)
    apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u256_val_hasType y)
    apply mc_bind (prim_arg_eval (i := 2) (args := args) rfl) (u256_val_hasType m)
    apply mc_block
    apply mc_block
    apply mc_bind (hcmp_f env2 st (env_set_self env1 2 _)) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self env2 5 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_bind (prim_alloc_eval ha1) (ptr_val_hasType true false u256Ty _)
    apply mc_block
    apply mc_block
    apply mc_bind (hcmp_f env9 stA1 (by simp [env9, env4, env5, env2, env_set_ne, env_set_self])) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self env9 12 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_bind (prim_u256_udiv_eval hm_nz
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env11, env12, env9, env4, env5, env2, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env11, env12, env9, env4, env5, env2, env_set_ne, env_set_self])) (u256_scalar_valid m))) (u256_val_hasType qx)
    apply mc_bind (prim_u256_mul_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env11 16 _)) (u256_scalar_valid qx))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env16, env11, env12, env9, env4, env5, env2, env_set_ne, env_set_self])) (u256_scalar_valid m))) (u256_val_hasType _)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env17, env16, env11, env12, env9, env4, env5, env2, env1, env0, env_set_ne, env_set_self])) (u256_scalar_valid x))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env16 17 _)) (u256_scalar_valid _))) (u256_val_hasType a0)
    apply mc_jump_hit (ref_local_eval (env_set_self env17 18 _) (u256_val_valid a0)) (u256_val_hasType a0)
    apply mc_bind (prim_store_eval
      (ref_local_eval (by simp [env10, env18, env17, env16, env11, env12, env9, pA, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
      (ref_local_eval (env_set_self env18 10 _) (u256_val_valid a0)) hs1) unit_val_hasType
    apply mc_bind (prim_alloc_eval ha2) (ptr_val_hasType true false u256Ty _)
    apply mc_block
    apply mc_block
    apply mc_bind (hcmp_f env22 stA2 (by simp [env22, env20, env10, env18, env17, env16, env11, env12, env9, env4, env5, env2, env_set_ne, env_set_self])) (bool_val_hasType false)
    apply mc_branch_false (ref_local_eval (env_set_self env22 25 _) (bool_val_valid false))
    apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
    apply mc_bind (prim_u256_udiv_eval hm_nz
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env24, env25, env22, env20, env10, env18, env17, env16, env11, env12, env9, env4, env5, env2, env1, env_set_ne, env_set_self])) (u256_scalar_valid y))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env24, env25, env22, env20, env10, env18, env17, env16, env11, env12, env9, env4, env5, env2, env_set_ne, env_set_self])) (u256_scalar_valid m))) (u256_val_hasType qy)
    apply mc_bind (prim_u256_mul_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env24 29 _)) (u256_scalar_valid qy))
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env29, env24, env25, env22, env20, env10, env18, env17, env16, env11, env12, env9, env4, env5, env2, env_set_ne, env_set_self])) (u256_scalar_valid m))) (u256_val_hasType _)
    apply mc_bind (prim_u256_sub_wrap_eval
      (scalar_ref_local_eval (scalarEnv_of_env (by simp [env30, env29, env24, env25, env22, env20, env10, env18, env17, env16, env11, env12, env9, env4, env5, env2, env1, env_set_ne, env_set_self])) (u256_scalar_valid y))
      (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env29 30 _)) (u256_scalar_valid _))) (u256_val_hasType b0)
    apply mc_jump_hit (ref_local_eval (env_set_self env30 31 _) (u256_val_valid b0)) (u256_val_hasType b0)
    apply mc_bind (prim_store_eval
      (ref_local_eval (by simp [env23, env31, env30, env29, env24, env25, env22, pB, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
      (ref_local_eval (env_set_self env31 23 _) (u256_val_valid b0)) hs2) unit_val_hasType
    apply mc_bind (prim_alloc_eval ha3) (ptr_val_hasType true false u256Ty _)
    apply mc_bind (prim_store_eval
      (ref_local_eval (env_set_self env33 35 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u256_val_valid 0)) hs3) unit_val_hasType
    apply mc_block
    apply mc_loop
    exact hloop

end GuillotineEthLib.StepPureOpsB
