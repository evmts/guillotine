/-
  GuillotineEthLib.LoopOps

  Direct Zean-lifted Zig AIR (loops profile, `Program true`) equivalence proofs
  against `ethereum/EthLib` for the looping 256-bit EVM arithmetic kernels:
    - `fn_evm_mulmod` <-> `EthLib.Execution.Evm.mulmod`
    - `fn_evm_exp`    <-> `EthLib.Execution.Evm.exp`

  Uses `Control.Machine.Steps` (fuel-independent structured execution) and proves
  existence of a finite fuel bound `fuel` (and by `Control.Machine.finished_unique`,
  every larger fuel budget produces the identical result and zero faults).
-/
import GuillotineZean.EvmLoopOps.Generated
import GuillotineZean.MemoryHelpers
import GuillotineEthLib.WordOps
import GuillotineEthLib.WordOpsClz
import Compiler.ZigAir.MachineProofs
import EthLib.Execution.Evm.Instructions.Arithmetic

namespace GuillotineEthLib.LoopOps

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryAir
open Compiler.ZigAir.Control.Machine
open GuillotineZean.EvmLoopOps
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.WordOpsClz
open EthLib.Base (U256)

/-! ## Fuel-independent `Control.Machine.Steps` helpers for `MemoryAir.semantics` -/

theorem steps_bind {args : List Value} {id : Nat} {type : Ty} {prim : Prim} {next : Control.Code Ty Prim Ref true}
    {env : Env} {state after : State} {frames : List (Frame Ty Prim Ref)} {value : Value} {last}
    (h : prim.eval args env state = (.ok value, after)) (ht : value.hasType type = true)
    (tail : Steps semantics args (.suspended ⟨next, env.set id value, after, frames⟩) last) :
    Steps semantics args (.suspended ⟨.bind id type prim next, env, state, frames⟩) last :=
  Steps.bind_ok semantics args h ht tail

theorem steps_trans {args : List Value} {first middle last}
    (h1 : Steps semantics args first middle) (h2 : Steps semantics args middle last) :
    Steps semantics args first last :=
  Steps.trans semantics args h1 h2

theorem steps_block {args : List Value} {id : Nat} {ty : Ty} {body next : Control.Code Ty Prim Ref true}
    {env : Env} {st : State} {frames : List (Frame Ty Prim Ref)} {last}
    (h : Steps semantics args (.suspended ⟨body, env, st, .block id ty next :: frames⟩) last) :
    Steps semantics args (.suspended ⟨.block id ty body next, env, st, frames⟩) last :=
  .step _ h

theorem steps_loop {args : List Value} {id : Nat} {body : Control.Code Ty Prim Ref true}
    {env : Env} {st : State} {frames : List (Frame Ty Prim Ref)} {last}
    (h : Steps semantics args (.suspended ⟨body, env, st, .loop id body :: frames⟩) last) :
    Steps semantics args (.suspended ⟨.loop rfl id body, env, st, frames⟩) last :=
  .step _ h

theorem steps_branch_true {args : List Value} {cond : Ref} {yes no : Control.Code Ty Prim Ref true}
    {env : Env} {st : State} {frames : List (Frame Ty Prim Ref)} {last}
    (hc : cond.eval env = .ok (.scalar (.bool true)))
    (h : Steps semantics args (.suspended ⟨yes, env, st, frames⟩) last) :
    Steps semantics args (.suspended ⟨.branch cond yes no, env, st, frames⟩) last := by
  apply Steps.step
  simpa [Control.Machine.step, semantics, hc] using h

theorem steps_branch_false {args : List Value} {cond : Ref} {yes no : Control.Code Ty Prim Ref true}
    {env : Env} {st : State} {frames : List (Frame Ty Prim Ref)} {last}
    (hc : cond.eval env = .ok (.scalar (.bool false)))
    (h : Steps semantics args (.suspended ⟨no, env, st, frames⟩) last) :
    Steps semantics args (.suspended ⟨.branch cond yes no, env, st, frames⟩) last := by
  apply Steps.step
  simpa [Control.Machine.step, semantics, hc] using h

theorem steps_jump_hit {args : List Value} {id : Nat} {ty : Ty} {ref : Ref}
    {next : Control.Code Ty Prim Ref true}
    {env : Env} {st : State} {frames : List (Frame Ty Prim Ref)} {v : Value} {last}
    (hr : ref.eval env = .ok v) (ht : v.hasType ty = true)
    (h : Steps semantics args (.suspended ⟨next, env.set id v, st, frames⟩) last) :
    Steps semantics args (.suspended ⟨.jump id ref, env, st, .block id ty next :: frames⟩) last := by
  apply Steps.step
  simpa [Control.Machine.step, Control.Machine.jump, semantics, hr, ht] using h

theorem steps_jump_miss1 {args : List Value} {target id1 : Nat} {ty1 : Ty} {ref : Ref}
    {next1 : Control.Code Ty Prim Ref true}
    {ty2 : Ty} {next2 : Control.Code Ty Prim Ref true}
    {env : Env} {st : State} {frames : List (Frame Ty Prim Ref)} {v : Value} {last}
    (hr : ref.eval env = .ok v) (hne1 : target ≠ id1) (ht : v.hasType ty2 = true)
    (h : Steps semantics args (.suspended ⟨next2, env.set target v, st, frames⟩) last) :
    Steps semantics args (.suspended ⟨.jump target ref, env, st,
      .block id1 ty1 next1 :: .block target ty2 next2 :: frames⟩) last := by
  apply Steps.step
  simpa [Control.Machine.step, Control.Machine.jump, semantics, hr, ite_eq_right hne1, ht] using h

theorem steps_jump_miss2 {args : List Value} {target id1 id2 : Nat} {ty1 : Ty} {ref : Ref}
    {next1 : Control.Code Ty Prim Ref true} {body2 : Control.Code Ty Prim Ref true}
    {ty3 : Ty} {next3 : Control.Code Ty Prim Ref true}
    {env : Env} {st : State} {frames : List (Frame Ty Prim Ref)} {v : Value} {last}
    (hr : ref.eval env = .ok v) (hne1 : target ≠ id1) (hne2 : target ≠ id2)
    (ht : v.hasType ty3 = true)
    (h : Steps semantics args (.suspended ⟨next3, env.set target v, st, frames⟩) last) :
    Steps semantics args (.suspended ⟨.jump target ref, env, st,
      .block id1 ty1 next1 :: .loop id2 body2 :: .block target ty3 next3 :: frames⟩) last := by
  apply Steps.step
  simpa [Control.Machine.step, Control.Machine.jump, semantics, hr, ite_eq_right hne1, ite_eq_right hne2, ht] using h

theorem steps_repeat_hit {args : List Value} {id : Nat} {body : Control.Code Ty Prim Ref true}
    {env : Env} {st : State} {frames : List (Frame Ty Prim Ref)} {last}
    (h : Steps semantics args (.suspended ⟨body, env, st, .loop id body :: frames⟩) last) :
    Steps semantics args (.suspended ⟨.repeat rfl id, env, st, .loop id body :: frames⟩) last := by
  apply Steps.step
  simpa [Control.Machine.step, Control.Machine.backedge, semantics] using h

theorem steps_ret_ok {args : List Value} {ref : Ref} {env : Env} {st : State}
    {frames : List (Frame Ty Prim Ref)} {v : Value}
    (hr : ref.eval env = .ok v) :
    Steps semantics args (.suspended ⟨.ret ref, env, st, frames⟩) (.finished (.returned v st)) := by
  apply Steps.step
  simpa [Control.Machine.step, semantics, hr] using Steps.refl _

theorem runFuel_of_steps (p : Program true) (args : List Value) (st after : State) (v : Value)
    (hacc : p.accepts args st = true)
    (ht : v.hasType p.returnType = true)
    (hsteps : Steps semantics args (.suspended ⟨p.body, fun _ => none, st, []⟩) (.finished (.returned v after))) :
    ∃ fuel, p.runFuel fuel args st = .finished (.ok v) (Memory.cleanup st.nextId after) := by
  obtain ⟨fuel, hfuel⟩ := (steps_iff_fuel semantics args _ _).mp hsteps
  refine ⟨fuel, ?_⟩
  simp only [Program.runFuel, Program.start, Invocation.resume, hacc, ↓reduceIte]
  change (match Control.Machine.run semantics args fuel ⟨p.body, fun _ => none, st, []⟩ with
    | .finished outcome => Invocation.finish p.returnType st.nextId outcome
    | .suspended next => .suspended p.returnType st.nextId args next) = _
  rw [Control.Machine.run, hfuel]
  simp [Invocation.finish, Program.finish, ht]

/-! ## Pure arithmetic invariants for `MULMOD` and `EXP` -/

def addModNoOverflow (a b m : U256) : U256 :=
  let diff := BitVec.ofNat 256 (m.toNat - b.toNat)
  if a.toNat ≥ diff.toNat then BitVec.ofNat 256 (a.toNat - diff.toNat)
  else BitVec.ofNat 256 (a.toNat + b.toNat)

theorem addModNoOverflow_spec {a b m : U256} (ha : a.toNat < m.toNat) (hb : b.toNat < m.toNat) :
    (addModNoOverflow a b m).toNat < m.toNat ∧
    (addModNoOverflow a b m).toNat = (a.toNat + b.toNat) % m.toNat := by
  have hm_lt : m.toNat < 2 ^ 256 := m.isLt
  unfold addModNoOverflow
  dsimp only
  have hdiff : (BitVec.ofNat 256 (m.toNat - b.toNat)).toNat = m.toNat - b.toNat := by
    simp [BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show m.toNat - b.toNat < 2 ^ 256 by omega)]
  rw [hdiff]
  by_cases hge : a.toNat ≥ m.toNat - b.toNat
  · simp only [hge, ↓reduceIte, BitVec.toNat_ofNat]
    have hlt : a.toNat - (m.toNat - b.toNat) < 2 ^ 256 := by omega
    rw [Nat.mod_eq_of_lt hlt]
    refine ⟨by omega, ?_⟩
    have hsum : a.toNat + b.toNat = (a.toNat - (m.toNat - b.toNat)) + m.toNat := by omega
    rw [hsum, Nat.add_mod_right, Nat.mod_eq_of_lt (by omega)]
  · simp only [hge, ↓reduceIte, BitVec.toNat_ofNat]
    have hlt : a.toNat + b.toNat < 2 ^ 256 := by omega
    rw [Nat.mod_eq_of_lt hlt]
    exact ⟨by omega, (Nat.mod_eq_of_lt (by omega)).symm⟩

theorem mulmod_step_invariant {x y m a b res : U256}
    (hm : 0 < m.toNat) (ha : a.toNat < m.toNat) (hres : res.toNat < m.toNat)
    (hinv : (res.toNat + a.toNat * b.toNat) % m.toNat = (x.toNat * y.toNat) % m.toNat) :
    let res' := if b.toNat % 2 = 1 then addModNoOverflow res a m else res
    let a' := addModNoOverflow a a m
    let b' := b >>> 1
    a'.toNat < m.toNat ∧ res'.toNat < m.toNat ∧
    (res'.toNat + a'.toNat * b'.toNat) % m.toNat = (x.toNat * y.toNat) % m.toNat := by
  have ⟨ha'_lt, ha'_eq⟩ := addModNoOverflow_spec ha ha
  have hb'_eq : (b >>> 1).toNat = b.toNat / 2 := by
    rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
  have hbit : b.toNat % 2 = 0 ∨ b.toNat % 2 = 1 := by omega
  let r' := if b.toNat % 2 = 1 then addModNoOverflow res a m else res
  have hr'_props : r'.toNat < m.toNat ∧
      r'.toNat % m.toNat = (res.toNat + (b.toNat % 2) * a.toNat) % m.toNat := by
    rcases hbit with h0 | h1
    · have : r' = res := by simp [r', show ¬(b.toNat % 2 = 1) by omega]
      rw [this, h0, Nat.zero_mul, Nat.add_zero]
      exact ⟨hres, rfl⟩
    · have : r' = addModNoOverflow res a m := by simp [r', h1]
      rw [this, h1, Nat.one_mul]
      have ⟨hr_lt, hr_eq⟩ := addModNoOverflow_spec hres ha
      exact ⟨hr_lt, by rw [hr_eq, Nat.mod_mod]⟩
  refine ⟨ha'_lt, hr'_props.1, ?_⟩
  change (r'.toNat + (addModNoOverflow a a m).toNat * (b >>> 1).toNat) % m.toNat = _
  rw [← hinv, hb'_eq]
  have h1 : (r'.toNat + (addModNoOverflow a a m).toNat * (b.toNat / 2)) % m.toNat =
      (r'.toNat % m.toNat + ((addModNoOverflow a a m).toNat % m.toNat * (b.toNat / 2 % m.toNat)) % m.toNat) % m.toNat := by
    rw [Nat.add_mod r'.toNat, Nat.mul_mod (addModNoOverflow a a m).toNat]
  rw [h1, hr'_props.2, ha'_eq, Nat.mod_mod]
  rw [← Nat.mul_mod (a.toNat + a.toNat), ← Nat.add_mod (res.toNat + b.toNat % 2 * a.toNat)]
  congr 1
  have hdecomp : 2 * (b.toNat / 2) + b.toNat % 2 = b.toNat := Nat.div_add_mod b.toNat 2
  have h2a : a.toNat + a.toNat = a.toNat * 2 := by omega
  rw [h2a, Nat.mul_assoc, Nat.mul_comm (b.toNat % 2) a.toNat, Nat.add_assoc,
    ← Nat.mul_add, Nat.add_comm (b.toNat % 2), hdecomp]

theorem powMod_lt {b e m : Nat} (hm : 0 < m) :
    EthLib.Execution.Evm.powMod b e m < m := by
  unfold EthLib.Execution.Evm.powMod
  split
  · exact Nat.mod_lt 1 hm
  · split
    · exact Nat.mod_lt _ hm
    · exact powMod_lt hm
termination_by e
decreasing_by omega

theorem exp_step_invariant {origBase origExp res b e : U256}
    (he : e ≠ 0)
    (hinv : (res.toNat * EthLib.Execution.Evm.powMod b.toNat e.toNat (2 ^ 256)) % 2 ^ 256 =
      EthLib.Execution.Evm.powMod origBase.toNat origExp.toNat (2 ^ 256)) :
    let res' := if e.toNat % 2 = 1 then res * b else res
    let b' := b * b
    let e' := e >>> 1
    (res'.toNat * EthLib.Execution.Evm.powMod b'.toNat e'.toNat (2 ^ 256)) % 2 ^ 256 =
      EthLib.Execution.Evm.powMod origBase.toNat origExp.toNat (2 ^ 256) := by
  have he_ne : e.toNat ≠ 0 := fun h => he (BitVec.eq_of_toNat_eq h)
  have hb'_eq : (b * b).toNat = b.toNat * b.toNat % 2 ^ 256 := BitVec.toNat_mul b b
  have he'_eq : (e >>> 1).toNat = e.toNat / 2 := by
    rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
  have hpow : EthLib.Execution.Evm.powMod b.toNat e.toNat (2 ^ 256) =
      if e.toNat % 2 = 1 then
        EthLib.Execution.Evm.powMod (b.toNat * b.toNat % 2 ^ 256) (e.toNat / 2) (2 ^ 256) * b.toNat % 2 ^ 256
      else
        EthLib.Execution.Evm.powMod (b.toNat * b.toNat % 2 ^ 256) (e.toNat / 2) (2 ^ 256) := by
    rw [EthLib.Execution.Evm.powMod]
    simp [he_ne]
  dsimp only
  rw [← hinv, hpow, hb'_eq, he'_eq]
  by_cases hodd : e.toNat % 2 = 1
  · simp only [hodd, ↓reduceIte, BitVec.toNat_mul]
    rw [Nat.mul_mod (res.toNat * b.toNat % 2 ^ 256), Nat.mod_mod, ← Nat.mul_mod]
    rw [Nat.mul_mod res.toNat (_ % 2 ^ 256), Nat.mod_mod, ← Nat.mul_mod]
    congr 1
    rw [Nat.mul_assoc, Nat.mul_comm b.toNat]
  · simp only [hodd, ↓reduceIte]

/-! ## Three-slot local state helper & final store helper -/

structure ThreeSlotState (st : State) (id1 id2 id3 : Nat) (v1 v2 v3 : U256) : Prop where
  hvalid : st.valid = true
  h12 : id1 ≠ id2
  h13 : id1 ≠ id3
  h23 : id2 ≠ id3
  hc1 : ∃ c1, st.heap.lookup id1 = some c1 ∧ c1.type = u256Ty ∧ c1.writable = true ∧ c1.stack = true
  hc2 : ∃ c2, st.heap.lookup id2 = some c2 ∧ c2.type = u256Ty ∧ c2.writable = true ∧ c2.stack = true
  hc3 : ∃ c3, st.heap.lookup id3 = some c3 ∧ c3.type = u256Ty ∧ c3.writable = true ∧ c3.stack = true
  hl1 : Memory.load st (.pointer (.pointer true false u256Ty) ⟨id1, 0⟩) = .ok (u256Val v1)
  hl2 : Memory.load st (.pointer (.pointer true false u256Ty) ⟨id2, 0⟩) = .ok (u256Val v2)
  hl3 : Memory.load st (.pointer (.pointer true false u256Ty) ⟨id3, 0⟩) = .ok (u256Val v3)

theorem threeSlot_store1 {st : State} {id1 id2 id3 : Nat} {v1 v2 v3 w : U256}
    (hs : ThreeSlotState st id1 id2 id3 v1 v2 v3) :
    ∃ st', Memory.store st (.pointer (.pointer true false u256Ty) ⟨id1, 0⟩) (u256Val w) = .ok st' ∧
      ThreeSlotState st' id1 id2 id3 w v2 v3 ∧
      (∀ id, id ≠ id1 → st'.heap.lookup id = st.heap.lookup id) := by
  rcases hs.hc1 with ⟨c1, hl1, ht1, hw1, hst1⟩
  obtain ⟨st', c1', hstore, hval, _, _, hl1', ht1', hw1', hst1', hload1', hoth⟩ :=
    store_u256_root_ok st id1 c1 w hs.hvalid hl1 ht1 hw1
  rcases hs.hc2 with ⟨c2, hl2, ht2, hw2, hst2⟩
  rcases hs.hc3 with ⟨c3, hl3, ht3, hw3, hst3⟩
  refine ⟨st', hstore, ⟨hval, hs.h12, hs.h13, hs.h23,
    ⟨c1', hl1', ht1', hw1', by rw [hst1', hst1]⟩,
    ⟨c2, by rw [hoth id2 (Ne.symm hs.h12), hl2], ht2, hw2, hst2⟩,
    ⟨c3, by rw [hoth id3 (Ne.symm hs.h13), hl3], ht3, hw3, hst3⟩,
    hload1',
    by rw [Memory.load_eq_of_lookup st st' true false u256Ty ⟨id2, 0⟩ (hoth id2 (Ne.symm hs.h12))]; exact hs.hl2,
    by rw [Memory.load_eq_of_lookup st st' true false u256Ty ⟨id3, 0⟩ (hoth id3 (Ne.symm hs.h13))]; exact hs.hl3⟩,
    hoth⟩

theorem threeSlot_store2 {st : State} {id1 id2 id3 : Nat} {v1 v2 v3 w : U256}
    (hs : ThreeSlotState st id1 id2 id3 v1 v2 v3) :
    ∃ st', Memory.store st (.pointer (.pointer true false u256Ty) ⟨id2, 0⟩) (u256Val w) = .ok st' ∧
      ThreeSlotState st' id1 id2 id3 v1 w v3 ∧
      (∀ id, id ≠ id2 → st'.heap.lookup id = st.heap.lookup id) := by
  rcases hs.hc2 with ⟨c2, hl2, ht2, hw2, hst2⟩
  obtain ⟨st', c2', hstore, hval, _, _, hl2', ht2', hw2', hst2', hload2', hoth⟩ :=
    store_u256_root_ok st id2 c2 w hs.hvalid hl2 ht2 hw2
  rcases hs.hc1 with ⟨c1, hl1, ht1, hw1, hst1⟩
  rcases hs.hc3 with ⟨c3, hl3, ht3, hw3, hst3⟩
  refine ⟨st', hstore, ⟨hval, hs.h12, hs.h13, hs.h23,
    ⟨c1, by rw [hoth id1 hs.h12, hl1], ht1, hw1, hst1⟩,
    ⟨c2', hl2', ht2', hw2', by rw [hst2', hst2]⟩,
    ⟨c3, by rw [hoth id3 (Ne.symm hs.h23), hl3], ht3, hw3, hst3⟩,
    by rw [Memory.load_eq_of_lookup st st' true false u256Ty ⟨id1, 0⟩ (hoth id1 hs.h12)]; exact hs.hl1,
    hload2',
    by rw [Memory.load_eq_of_lookup st st' true false u256Ty ⟨id3, 0⟩ (hoth id3 (Ne.symm hs.h23))]; exact hs.hl3⟩,
    hoth⟩

theorem threeSlot_store3 {st : State} {id1 id2 id3 : Nat} {v1 v2 v3 w : U256}
    (hs : ThreeSlotState st id1 id2 id3 v1 v2 v3) :
    ∃ st', Memory.store st (.pointer (.pointer true false u256Ty) ⟨id3, 0⟩) (u256Val w) = .ok st' ∧
      ThreeSlotState st' id1 id2 id3 v1 v2 w ∧
      (∀ id, id ≠ id3 → st'.heap.lookup id = st.heap.lookup id) := by
  rcases hs.hc3 with ⟨c3, hl3, ht3, hw3, hst3⟩
  obtain ⟨st', c3', hstore, hval, _, _, hl3', ht3', hw3', hst3', hload3', hoth⟩ :=
    store_u256_root_ok st id3 c3 w hs.hvalid hl3 ht3 hw3
  rcases hs.hc1 with ⟨c1, hl1, ht1, hw1, hst1⟩
  rcases hs.hc2 with ⟨c2, hl2, ht2, hw2, hst2⟩
  refine ⟨st', hstore, ⟨hval, hs.h12, hs.h13, hs.h23,
    ⟨c1, by rw [hoth id1 hs.h13, hl1], ht1, hw1, hst1⟩,
    ⟨c2, by rw [hoth id2 hs.h23, hl2], ht2, hw2, hst2⟩,
    ⟨c3', hl3', ht3', hw3', by rw [hst3', hst3]⟩,
    by rw [Memory.load_eq_of_lookup st st' true false u256Ty ⟨id1, 0⟩ (hoth id1 hs.h13)]; exact hs.hl1,
    by rw [Memory.load_eq_of_lookup st st' true false u256Ty ⟨id2, 0⟩ (hoth id2 hs.h23)]; exact hs.hl2,
    hload3'⟩,
    hoth⟩

theorem alloc_three_slots (st : State) (w1 w2 w3 : U256)
    (hvalid : st.valid = true)
    (hpos : 0 < st.nextAddress) (hroom : st.nextAddress + 144 < Memory.addressLimit) :
    ∃ stA1 stS1 stA2 stS2 stA3 stS3,
      Memory.allocate st u256Ty = .ok (.pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩, stA1) ∧
      Memory.store stA1 (.pointer (.pointer true false u256Ty) ⟨st.nextId, 0⟩) (u256Val w1) = .ok stS1 ∧
      Memory.allocate stS1 u256Ty = .ok (.pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩, stA2) ∧
      Memory.store stA2 (.pointer (.pointer true false u256Ty) ⟨st.nextId + 1, 0⟩) (u256Val w2) = .ok stS2 ∧
      Memory.allocate stS2 u256Ty = .ok (.pointer (.pointer true false u256Ty) ⟨st.nextId + 2, 0⟩, stA3) ∧
      Memory.store stA3 (.pointer (.pointer true false u256Ty) ⟨st.nextId + 2, 0⟩) (u256Val w3) = .ok stS3 ∧
      ThreeSlotState stS3 st.nextId (st.nextId + 1) (st.nextId + 2) w1 w2 w3 ∧
      (∀ id, id < st.nextId → stS3.heap.lookup id = st.heap.lookup id) := by
  obtain ⟨stA1, ha1, hvA1, hidA1, hadrA1, hposA1, ⟨c1, hl1, ht1, hw1, hst1⟩, hoA1⟩ :=
    alloc_u256_ok st hvalid hpos (by omega)
  obtain ⟨stS1, c1', hs1, hvS1, hidS1, hadrS1, hl1', ht1', hw1', hst1', hload1, hoS1⟩ :=
    store_u256_root_ok stA1 st.nextId c1 w1 hvA1 hl1 ht1 hw1
  have hid1 : stS1.nextId = st.nextId + 1 := by omega
  obtain ⟨stA2, ha2, hvA2, hidA2, hadrA2, hposA2, ⟨c2, hl2, ht2, hw2, hst2⟩, hoA2⟩ :=
    alloc_u256_ok stS1 hvS1 (by omega) (by omega)
  rw [hid1] at ha2 hl2 hoA2
  obtain ⟨stS2, c2', hs2, hvS2, hidS2, hadrS2, hl2', ht2', hw2', hst2', hload2, hoS2⟩ :=
    store_u256_root_ok stA2 (st.nextId + 1) c2 w2 hvA2 hl2 ht2 hw2
  have hid2 : stS2.nextId = st.nextId + 2 := by omega
  obtain ⟨stA3, ha3, hvA3, hidA3, hadrA3, hposA3, ⟨c3, hl3, ht3, hw3, hst3⟩, hoA3⟩ :=
    alloc_u256_ok stS2 hvS2 (by omega) (by omega)
  rw [hid2] at ha3 hl3 hoA3
  obtain ⟨stS3, c3', hs3, hvS3, hidS3, hadrS3, hl3', ht3', hw3', hst3', hload3, hoS3⟩ :=
    store_u256_root_ok stA3 (st.nextId + 2) c3 w3 hvA3 hl3 ht3 hw3
  have hpres_id1 : stS3.heap.lookup st.nextId = stS1.heap.lookup st.nextId := by
    rw [hoS3 _ (by omega), hoA3 _ (by omega), hoS2 _ (by omega), hoA2 _ (by omega)]
  have hpres_id2 : stS3.heap.lookup (st.nextId + 1) = stS2.heap.lookup (st.nextId + 1) := by
    rw [hoS3 _ (by omega), hoA3 _ (by omega)]
  refine ⟨stA1, stS1, stA2, stS2, stA3, stS3, ha1, hs1, ha2, hs2, ha3, hs3,
    ⟨hvS3, by omega, by omega, by omega,
      ⟨c1', by rw [hpres_id1, hl1'], ht1', hw1', by rw [hst1', hst1]⟩,
      ⟨c2', by rw [hpres_id2, hl2'], ht2', hw2', by rw [hst2', hst2]⟩,
      ⟨c3', hl3', ht3', hw3', by rw [hst3', hst3]⟩,
      by rw [Memory.load_eq_of_lookup stS1 stS3 true false u256Ty ⟨st.nextId, 0⟩ hpres_id1]; exact hload1,
      by rw [Memory.load_eq_of_lookup stS2 stS3 true false u256Ty ⟨st.nextId + 1, 0⟩ hpres_id2]; exact hload2,
      hload3⟩, ?_⟩
  intro id hlt
  rw [hoS3 id (by omega), hoA3 id (by omega), hoS2 id (by omega), hoA2 id (by omega),
    hoS1 id (by omega), hoA1 id (by omega)]

private theorem lift_outPtr_store {state st1 after : State} {outPtr : Value} {res : U256}
    (hvalid : state.valid = true) (hval1 : st1.valid = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hstore : Memory.store state outPtr (u256Val res) = .ok after)
    (hpres : ∀ id, id < state.nextId → st1.heap.lookup id = state.heap.lookup id) :
    ∃ st2,
      Memory.store st1 outPtr (u256Val res) = .ok st2 ∧
      (Memory.cleanup state.nextId st2).valid = true ∧
      Memory.load (Memory.cleanup state.nextId st2) outPtr = .ok (u256Val res) ∧
      (∀ id, id < state.nextId → (Memory.cleanup state.nextId st2).heap.lookup id = after.heap.lookup id) := by
  obtain ⟨many, child, addr, layout, cell, contents, hp_eq, htyped, hshaped, hacc_s, hwrite, hafter_eq⟩ :=
    Memory.store_success state outPtr (u256Val res) after hstore
  have hfound_s := (Memory.access_success_region state addr layout true cell hacc_s).1
  have haddr_lt : addr.allocation < state.nextId :=
    (Memory.valid_lookup state addr.allocation cell hvalid hfound_s).1
  have hsame_lookup : st1.heap.lookup addr.allocation = state.heap.lookup addr.allocation :=
    hpres addr.allocation haddr_lt
  have hacc_st1 : Memory.access st1 addr layout true = .ok cell := by
    simpa [Memory.access, hsame_lookup] using hacc_s
  have hmc : many = false ∧ child = u256Ty := by
    rw [hp_eq] at ht_out
    simpa [Value.hasType, Value.type] using ht_out
  rcases hmc with ⟨rfl, rfl⟩
  subst hp_eq
  let cell' : Allocation := { cell with cells := contents }
  let st2 : State := { st1 with heap := st1.heap.replace addr.allocation cell' }
  have hstore_st1 : Memory.store st1 (.pointer (.pointer true false u256Ty) addr) (u256Val res) = .ok st2 :=
    Memory.store_of_access st1 u256Ty addr layout cell contents (u256Val res)
      htyped hshaped hacc_st1 hwrite
  have hval2 : st2.valid = true := Memory.store_preserves_valid st1 _ _ st2 hval1 hstore_st1
  refine ⟨st2, hstore_st1, Memory.cleanup_preserves_valid state.nextId st2 hval2, ?_, ?_⟩
  · have hlook : (Memory.cleanup state.nextId st2).heap.lookup addr.allocation = st2.heap.lookup addr.allocation :=
      cleanup_state_lookup_lt st2 state.nextId addr.allocation haddr_lt
    rw [Memory.load_eq_of_lookup st2 (Memory.cleanup state.nextId st2) true false u256Ty addr hlook]
    exact Memory.load_after_store st1 _ _ st2 hstore_st1
  · intro id hlt
    rw [cleanup_state_lookup_lt st2 state.nextId id hlt]
    subst hafter_eq
    by_cases hid : id = addr.allocation
    · subst hid
      rw [Memory.Heap.lookup_replace st1.heap addr.allocation cell cell' (by rw [hsame_lookup, hfound_s])]
      rw [Memory.Heap.lookup_replace state.heap addr.allocation cell cell' hfound_s]
    · rw [heap_lookup_replace_other st1.heap addr.allocation id cell' (Ne.symm hid)]
      rw [heap_lookup_replace_other state.heap addr.allocation id cell' (Ne.symm hid)]
      exact hpres id hlt

private theorem scalar_mulWrap256_eval {l r : Scalar.Ref} {args : List Scalar.Value} {env : Scalar.Env}
    {a b : U256}
    (hl : l.eval env = .ok (.int false 256 a.toNat))
    (hr : r.eval env = .ok (.int false 256 b.toNat)) :
    (Scalar.Prim.arithmetic .mul .wrapping l r).eval args env = .ok (.int false 256 (a * b).toNat) := by
  have hi : Scalar.integer false 256 (Scalar.Arithmetic.mul.eval (a.toNat : Int) (b.toNat : Int)) .wrapping =
      .ok (.int false 256 (a * b).toNat) := by
    simpa [Scalar.Arithmetic.eval, bv256_mul_int_mod] using integer_wrapping_uint (w := 256) ((a.toNat : Int) * b.toNat)
  exact scalar_arith_eval hl hr hi

private theorem scalar_subWrap256_eval {l r : Scalar.Ref} {args : List Scalar.Value} {env : Scalar.Env}
    {a b : U256}
    (hl : l.eval env = .ok (.int false 256 a.toNat))
    (hr : r.eval env = .ok (.int false 256 b.toNat)) :
    (Scalar.Prim.arithmetic .sub .wrapping l r).eval args env = .ok (.int false 256 (a - b).toNat) := by
  have hi : Scalar.integer false 256 (Scalar.Arithmetic.sub.eval (a.toNat : Int) (b.toNat : Int)) .wrapping =
      .ok (.int false 256 (a - b).toNat) := by
    have h := integer_wrapping_uint (w := 256) ((a.toNat : Int) - b.toNat)
    rw [bv256_sub_int_mod] at h
    exact h
  exact scalar_arith_eval hl hr hi

private theorem bv256_rem_eq (x m : U256) (hm : m.toNat ≠ 0) :
    x - BitVec.ofNat 256 (x.toNat / m.toNat) * m = BitVec.ofNat 256 (x.toNat % m.toNat) := by
  apply BitVec.eq_of_toNat_eq
  have hdiv_lt : x.toNat / m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) x.isLt
  have hprod_le : (x.toNat / m.toNat) * m.toNat ≤ x.toNat := by
    have := Nat.div_add_mod x.toNat m.toNat
    rw [Nat.mul_comm] at this; omega
  have hprod_lt : (x.toNat / m.toNat) * m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt hprod_le x.isLt
  have hrem_lt : x.toNat % m.toNat < 2 ^ 256 := Nat.lt_of_le_of_lt (Nat.mod_le _ _) x.isLt
  rw [BitVec.toNat_sub, BitVec.toNat_mul, BitVec.toNat_ofNat, BitVec.toNat_ofNat,
    Nat.mod_eq_of_lt hdiv_lt, Nat.mod_eq_of_lt hprod_lt, Nat.mod_eq_of_lt hrem_lt]
  have hdm : m.toNat * (x.toNat / m.toNat) + x.toNat % m.toNat = x.toNat := Nat.div_add_mod x.toNat m.toNat
  rw [Nat.mul_comm] at hdm
  have hxlt := x.isLt
  omega

/-! ## Theorem 1: `fn_evm_exp` <-> `EthLib.Execution.Evm.exp` -/

private def expLoopBody : Control.Code Ty Prim Ref true :=
  (.block 16 (.scalar .unit)
  (.bind 17 (.scalar (.int false 256))
  (.load (.local 11))
  (.bind 18 (.scalar .bool)
  (.scalar (.comparison .ne (.local 17) (.constant (.int false 256 (0)))))
  (.branch (.local 18)
  (.block 20 (.scalar .unit)
  (.bind 21 (.scalar (.int false 256))
  (.load (.local 11))
  (.bind 22 (.scalar (.int false 256))
  (.scalar (.bitAnd (.local 21) (.constant (.int false 256 (1)))))
  (.bind 23 (.scalar .bool)
  (.scalar (.comparison .ne (.local 22) (.constant (.int false 256 (0)))))
  (.branch (.local 23)
  (.bind 24 (.scalar (.int false 256))
  (.load (.local 6))
  (.bind 25 (.scalar (.int false 256))
  (.load (.local 8))
  (.bind 26 (.scalar (.int false 256))
  (.scalar (.arithmetic .mul .wrapping (.local 24) (.local 25)))
  (.bind 27 (.scalar .unit)
  (.store (.local 6) (.local 26))
  (.jump 20 (.constant (.scalar .unit)))))))
  (.jump 20 (.constant (.scalar .unit)))))))
  (.bind 31 (.scalar (.int false 256))
  (.load (.local 8))
  (.bind 32 (.scalar (.int false 256))
  (.load (.local 8))
  (.bind 33 (.scalar (.int false 256))
  (.scalar (.arithmetic .mul .wrapping (.local 31) (.local 32)))
  (.bind 34 (.scalar .unit)
  (.store (.local 8) (.local 33))
  (.bind 35 (.scalar (.int false 256))
  (.load (.local 11))
  (.bind 36 (.scalar (.int false 256))
  (.scalar (.shiftRight (.local 35) (.constant (.int false 8 (1)))))
  (.bind 37 (.scalar .unit)
  (.store (.local 11) (.local 36))
  (.jump 16 (.constant (.scalar .unit)))))))))))
  (.jump 14 (.constant (.scalar .unit))))))
  (.repeat rfl 15))

private theorem expLoop_steps {args : List Value} {idR idB idE : Nat}
    {next14 : Control.Code Ty Prim Ref true} {frames : List (Frame Ty Prim Ref)}
    {origBase origExp : U256} :
    ∀ (eNat : Nat) (res b e : U256) (env : Env) (st : State),
      e.toNat = eNat →
      env 6 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) →
      env 8 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) →
      env 11 = some (.pointer (.pointer true false u256Ty) ⟨idE, 0⟩) →
      ThreeSlotState st idR idB idE res b e →
      (res.toNat * EthLib.Execution.Evm.powMod b.toNat e.toNat (2 ^ 256)) % 2 ^ 256 =
        EthLib.Execution.Evm.powMod origBase.toNat origExp.toNat (2 ^ 256) →
      ∃ stEnd envEnd,
        stEnd.valid = true ∧
        Memory.load stEnd (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) =
          .ok (u256Val (EthLib.Execution.Evm.exp origBase origExp)) ∧
        (∀ id, id ≠ idR → id ≠ idB → id ≠ idE → stEnd.heap.lookup id = st.heap.lookup id) ∧
        envEnd 6 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) ∧
        (∀ q, q < 6 → envEnd q = env q) ∧
        Steps semantics args
          (.suspended ⟨expLoopBody, env, st,
            .loop 15 expLoopBody :: .block 14 (.scalar .unit) next14 :: frames⟩)
          (.suspended ⟨next14, envEnd, stEnd, frames⟩) := by
  intro eNat
  refine Nat.strongRecOn eNat ?_
  intro eNat ih res b e env st heNat hp6 hp8 hp11 hs hinv
  have h17 : (Prim.load (Ref.local 11)).eval args env st = (.ok (u256Val e), st) :=
    prim_load_eval (ref_local_eval hp11 rfl) hs.hl3
  let env17 := env.set 17 (u256Val e)
  have h18 : (Prim.scalar (.comparison .ne (Scalar.Ref.local 17) (.constant (.int false 256 0)))).eval args env17 st =
      (.ok (.scalar (.bool (decide ((e.toNat : Int) ≠ 0)))), st) := by
    apply prim_scalar_eval
    have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 17 _)) (u256_scalar_valid e)
    have hr := scalar_ref_const_eval (env := scalarEnv env17) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
    exact scalar_cmp_eval (op := .ne) hl hr rfl
  let env18 := env17.set 18 (.scalar (.bool (decide ((e.toNat : Int) ≠ 0))))
  by_cases he0 : e = 0
  · subst he0
    have hres_eq : res = EthLib.Execution.Evm.exp origBase origExp := by
      unfold EthLib.Execution.Evm.exp
      have hp0 : EthLib.Execution.Evm.powMod b.toNat (0 : U256).toNat (2 ^ 256) = 1 := by
        unfold EthLib.Execution.Evm.powMod; simp
      rw [hp0, Nat.mul_one, Nat.mod_eq_of_lt res.isLt] at hinv
      apply BitVec.eq_of_toNat_eq
      rw [BitVec.toNat_ofNat, hinv, Nat.mod_eq_of_lt (powMod_lt (by omega))]
    let envEnd := env18.set 14 (.scalar .unit)
    refine ⟨st, envEnd, hs.hvalid, by rw [← hres_eq]; exact hs.hl1,
      fun _ _ _ _ => rfl,
      by simp [envEnd, env18, env17, env_set_ne, hp6],
      fun q hq => by simp [envEnd, env18, env17, env_set_ne, show q ≠ 14 by omega, show q ≠ 18 by omega, show q ≠ 17 by omega],
      ?_⟩
    apply steps_block
    apply steps_bind h17 (u256_val_hasType 0)
    apply steps_bind h18 (bool_val_hasType _)
    have hbr : (Ref.local 18).eval env18 = .ok (.scalar (.bool false)) := by
      simpa using ref_local_eval (env := env18) (env_set_self env17 18 _) (bool_val_valid _)
    apply steps_branch_false hbr
    exact steps_jump_miss2 (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType (Steps.refl _)
  · have hcond_t : decide ((e.toNat : Int) ≠ 0) = true :=
      decide_eq_true (fun h => he0 (BitVec.eq_of_toNat_eq (by have : e.toNat = 0 := Int.ofNat.inj h; simpa using this)))
    have hp6_18 : env18 6 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) := by
      simp [env18, env17, env_set_ne, hp6]
    have hp8_18 : env18 8 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
      simp [env18, env17, env_set_ne, hp8]
    have hp11_18 : env18 11 = some (.pointer (.pointer true false u256Ty) ⟨idE, 0⟩) := by
      simp [env18, env17, env_set_ne, hp11]
    have h21 : (Prim.load (Ref.local 11)).eval args env18 st = (.ok (u256Val e), st) :=
      prim_load_eval (ref_local_eval hp11_18 rfl) hs.hl3
    let env21 := env18.set 21 (u256Val e)
    have h22 : (Prim.scalar (.bitAnd (Scalar.Ref.local 21) (.constant (.int false 256 1)))).eval args env21 st =
        (.ok (u256Val (e &&& BitVec.ofNat 256 1)), st) := by
      apply prim_scalar_eval
      exact scalar_bitAnd256_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env18 21 _)) (u256_scalar_valid e))
        (scalar_ref_const_eval (scalar_valid_of_nat (w := 256) (show 1 < 2 ^ 256 by omega)))
        (by omega)
    let env22 := env21.set 22 (u256Val (e &&& BitVec.ofNat 256 1))
    have hand1_nat : (e &&& BitVec.ofNat 256 1).toNat = e.toNat % 2 := by
      rw [BitVec.toNat_and, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (by omega), Nat.and_one_is_mod]
    have h23 : (Prim.scalar (.comparison .ne (Scalar.Ref.local 22) (.constant (.int false 256 0)))).eval args env22 st =
        (.ok (.scalar (.bool (decide (((e &&& BitVec.ofNat 256 1).toNat : Int) ≠ 0)))), st) := by
      apply prim_scalar_eval
      have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env21 22 _)) (u256_scalar_valid (e &&& BitVec.ofNat 256 1))
      have hr := scalar_ref_const_eval (env := scalarEnv env22) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
      exact scalar_cmp_eval (op := .ne) hl hr rfl
    let env23 := env22.set 23 (.scalar (.bool (decide (((e &&& BitVec.ofNat 256 1).toNat : Int) ≠ 0))))
    let res1 := if e.toNat % 2 = 1 then res * b else res
    have hblk20 : ∃ st1 env20,
        ThreeSlotState st1 idR idB idE res1 b e ∧
        (∀ id, id ≠ idR → st1.heap.lookup id = st.heap.lookup id) ∧
        env20 6 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) ∧
        env20 8 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) ∧
        env20 11 = some (.pointer (.pointer true false u256Ty) ⟨idE, 0⟩) ∧
        (∀ q, q < 6 → env20 q = env q) ∧
        ∀ cont frms, Steps semantics args
          (.suspended ⟨.block 20 (.scalar .unit)
            (.bind 21 u256Ty (.load (Ref.local 11))
            (.bind 22 u256Ty (.scalar (.bitAnd (Scalar.Ref.local 21) (.constant (.int false 256 1))))
            (.bind 23 (.scalar .bool) (.scalar (.comparison .ne (Scalar.Ref.local 22) (.constant (.int false 256 0))))
            (.branch (Ref.local 23)
              (.bind 24 u256Ty (.load (Ref.local 6))
              (.bind 25 u256Ty (.load (Ref.local 8))
              (.bind 26 u256Ty (.scalar (.arithmetic .mul .wrapping (Scalar.Ref.local 24) (Scalar.Ref.local 25)))
              (.bind 27 (.scalar .unit) (.store (Ref.local 6) (Ref.local 26))
              (.jump 20 (.constant (.scalar .unit)))))))
              (.jump 20 (.constant (.scalar .unit))))))) cont, env18, st, frms⟩)
          (.suspended ⟨cont, env20, st1, frms⟩) := by
      by_cases hodd : e.toNat % 2 = 1
      · have hres1 : res1 = res * b := by simp [res1, hodd]
        obtain ⟨st1, hstore1, hs1, hoth1⟩ := threeSlot_store1 (w := res * b) hs
        have hodd_b : decide (((e &&& BitVec.ofNat 256 1).toNat : Int) ≠ 0) = true := by
          rw [hand1_nat, hodd]; decide
        have hp6_23 : env23 6 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) := by
          simp [env23, env22, env21, env_set_ne, hp6_18]
        have hp8_23 : env23 8 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
          simp [env23, env22, env21, env_set_ne, hp8_18]
        have h24 : (Prim.load (Ref.local 6)).eval args env23 st = (.ok (u256Val res), st) :=
          prim_load_eval (ref_local_eval hp6_23 rfl) hs.hl1
        let env24 := env23.set 24 (u256Val res)
        have hp8_24 : env24 8 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
          simp [env24, env_set_ne, hp8_23]
        have h25 : (Prim.load (Ref.local 8)).eval args env24 st = (.ok (u256Val b), st) :=
          prim_load_eval (ref_local_eval hp8_24 rfl) hs.hl2
        let env25 := env24.set 25 (u256Val b)
        have h26 : (Prim.scalar (.arithmetic .mul .wrapping (Scalar.Ref.local 24) (Scalar.Ref.local 25))).eval args env25 st =
            (.ok (u256Val (res * b)), st) := by
          apply prim_scalar_eval
          exact scalar_mulWrap256_eval
            (scalar_ref_local_eval (scalarEnv_of_env (by simp [env25, env24, env_set_ne, env_set_self])) (u256_scalar_valid res))
            (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env24 25 _)) (u256_scalar_valid b))
        let env26 := env25.set 26 (u256Val (res * b))
        have hp6_26 : env26 6 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) := by
          simp [env26, env25, env24, env_set_ne, hp6_23]
        have h27 : (Prim.store (Ref.local 6) (Ref.local 26)).eval args env26 st = (.ok (.scalar .unit), st1) :=
          prim_store_eval (ref_local_eval hp6_26 rfl) (ref_local_eval (env_set_self env25 26 _) (u256_val_valid _)) hstore1
        let env27 := env26.set 27 (.scalar .unit)
        let env20 := env27.set 20 (.scalar .unit)
        refine ⟨st1, env20, by rw [hres1]; exact hs1, hoth1,
          by simp [env20, env27, env_set_ne, hp6_26],
          by simp [env20, env27, env26, env25, env24, env_set_ne, hp8_23],
          by simp [env20, env27, env26, env25, env24, env23, env22, env21, env_set_ne, hp11_18],
          fun q hq => by
            simp [env20, env27, env26, env25, env24, env23, env22, env21, env18, env17, env_set_ne,
              show q ≠ 20 by omega, show q ≠ 27 by omega, show q ≠ 26 by omega, show q ≠ 25 by omega,
              show q ≠ 24 by omega, show q ≠ 23 by omega, show q ≠ 22 by omega, show q ≠ 21 by omega,
              show q ≠ 18 by omega, show q ≠ 17 by omega],
          fun cont frms => ?_⟩
        apply steps_block
        apply steps_bind h21 (u256_val_hasType e)
        apply steps_bind h22 (u256_val_hasType _)
        apply steps_bind h23 (bool_val_hasType _)
        have hbr : (Ref.local 23).eval env23 = .ok (.scalar (.bool true)) := by
          rw [ref_local_eval (env := env23) (env_set_self env22 23 _) (bool_val_valid _), hodd_b]
        apply steps_branch_true hbr
        apply steps_bind h24 (u256_val_hasType res)
        apply steps_bind h25 (u256_val_hasType b)
        apply steps_bind h26 (u256_val_hasType (res * b))
        apply steps_bind h27 unit_val_hasType
        exact steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType (Steps.refl _)
      · have hres1 : res1 = res := by simp [res1, hodd]
        have hodd_b : decide (((e &&& BitVec.ofNat 256 1).toNat : Int) ≠ 0) = false := by
          rw [hand1_nat]; have : e.toNat % 2 = 0 := by omega
          rw [this]; decide
        let env20 := env23.set 20 (.scalar .unit)
        refine ⟨st, env20, by rw [hres1]; exact hs, fun _ _ => rfl,
          by simp [env20, env23, env22, env21, env_set_ne, hp6_18],
          by simp [env20, env23, env22, env21, env_set_ne, hp8_18],
          by simp [env20, env23, env22, env21, env_set_ne, hp11_18],
          fun q hq => by
            simp [env20, env23, env22, env21, env18, env17, env_set_ne,
              show q ≠ 20 by omega, show q ≠ 23 by omega, show q ≠ 22 by omega, show q ≠ 21 by omega,
              show q ≠ 18 by omega, show q ≠ 17 by omega],
          fun cont frms => ?_⟩
        apply steps_block
        apply steps_bind h21 (u256_val_hasType e)
        apply steps_bind h22 (u256_val_hasType _)
        apply steps_bind h23 (bool_val_hasType _)
        have hbr : (Ref.local 23).eval env23 = .ok (.scalar (.bool false)) := by
          rw [ref_local_eval (env := env23) (env_set_self env22 23 _) (bool_val_valid _), hodd_b]
        apply steps_branch_false hbr
        exact steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType (Steps.refl _)
    rcases hblk20 with ⟨st1, env20, hs1, hoth1, hp6_20, hp8_20, hp11_20, hq20, hstep20⟩
    obtain ⟨st2, hstore2, hs2, hoth2⟩ := threeSlot_store2 (w := b * b) hs1
    obtain ⟨st3, hstore3, hs3, hoth3⟩ := threeSlot_store3 (w := e >>> 1) hs2
    have h31 : (Prim.load (Ref.local 8)).eval args env20 st1 = (.ok (u256Val b), st1) :=
      prim_load_eval (ref_local_eval hp8_20 rfl) hs1.hl2
    let env31 := env20.set 31 (u256Val b)
    have hp8_31 : env31 8 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
      simp [env31, env_set_ne, hp8_20]
    have h32 : (Prim.load (Ref.local 8)).eval args env31 st1 = (.ok (u256Val b), st1) :=
      prim_load_eval (ref_local_eval hp8_31 rfl) hs1.hl2
    let env32 := env31.set 32 (u256Val b)
    have h33 : (Prim.scalar (.arithmetic .mul .wrapping (Scalar.Ref.local 31) (Scalar.Ref.local 32))).eval args env32 st1 =
        (.ok (u256Val (b * b)), st1) := by
      apply prim_scalar_eval
      exact scalar_mulWrap256_eval
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env32, env31, env_set_ne, env_set_self])) (u256_scalar_valid b))
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env31 32 _)) (u256_scalar_valid b))
    let env33 := env32.set 33 (u256Val (b * b))
    have hp8_33 : env33 8 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
      simp [env33, env32, env31, env_set_ne, hp8_20]
    have h34 : (Prim.store (Ref.local 8) (Ref.local 33)).eval args env33 st1 = (.ok (.scalar .unit), st2) :=
      prim_store_eval (ref_local_eval hp8_33 rfl) (ref_local_eval (env_set_self env32 33 _) (u256_val_valid _)) hstore2
    let env34 := env33.set 34 (.scalar .unit)
    have hp11_34 : env34 11 = some (.pointer (.pointer true false u256Ty) ⟨idE, 0⟩) := by
      simp [env34, env33, env32, env31, env_set_ne, hp11_20]
    have h35 : (Prim.load (Ref.local 11)).eval args env34 st2 = (.ok (u256Val e), st2) :=
      prim_load_eval (ref_local_eval hp11_34 rfl) hs2.hl3
    let env35 := env34.set 35 (u256Val e)
    have h36 : (Prim.scalar (.shiftRight (Scalar.Ref.local 35) (.constant (.int false 8 1)))).eval args env35 st2 =
        (.ok (u256Val (e >>> 1)), st2) := by
      apply prim_scalar_eval
      exact scalar_shiftRight256_eval 1
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env34 35 _)) (u256_scalar_valid e))
        (scalar_ref_const_eval (scalar_valid_of_nat (w := 8) (by decide)))
        (by decide)
    let env36 := env35.set 36 (u256Val (e >>> 1))
    have hp11_36 : env36 11 = some (.pointer (.pointer true false u256Ty) ⟨idE, 0⟩) := by
      simp [env36, env35, env_set_ne, hp11_34]
    have h37 : (Prim.store (Ref.local 11) (Ref.local 36)).eval args env36 st2 = (.ok (.scalar .unit), st3) :=
      prim_store_eval (ref_local_eval hp11_36 rfl) (ref_local_eval (env_set_self env35 36 _) (u256_val_valid _)) hstore3
    let env37 := env36.set 37 (.scalar .unit)
    let env16 := env37.set 16 (.scalar .unit)
    have he'_lt : (e >>> 1).toNat < eNat := by
      have he_pos : 0 < e.toNat := by
        cases Nat.eq_zero_or_pos e.toNat with
        | inl h0 => exact absurd (BitVec.eq_of_toNat_eq h0) he0
        | inr hp => exact hp
      rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]; omega
    have hinv' := exp_step_invariant (origBase := origBase) (origExp := origExp) he0 hinv
    have hp6_16 : env16 6 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) := by
      simp [env16, env37, env36, env35, env34, env33, env32, env31, env_set_ne, hp6_20]
    have hp8_16 : env16 8 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
      simp [env16, env37, env36, env35, env34, env33, env32, env31, env_set_ne, hp8_20]
    have hp11_16 : env16 11 = some (.pointer (.pointer true false u256Ty) ⟨idE, 0⟩) := by
      simp [env16, env37, env36, env35, env34, env33, env32, env31, env_set_ne, hp11_20]
    obtain ⟨stEnd, envEnd, hvalE, hloadE, hothE, hp6E, hqE, hstepsE⟩ :=
      ih (e >>> 1).toNat he'_lt res1 (b * b) (e >>> 1) env16 st3
        rfl hp6_16 hp8_16 hp11_16 hs3 hinv'
    refine ⟨stEnd, envEnd, hvalE, hloadE, ?_, hp6E, ?_, ?_⟩
    · intro id h1 h2 h3
      rw [hothE id h1 h2 h3, hoth3 id h3, hoth2 id h2, hoth1 id h1]
    · intro q hq
      rw [hqE q hq]
      simp [env16, env37, env36, env35, env34, env33, env32, env31, env_set_ne,
        show q ≠ 16 by omega, show q ≠ 37 by omega, show q ≠ 36 by omega, show q ≠ 35 by omega,
        show q ≠ 34 by omega, show q ≠ 33 by omega, show q ≠ 32 by omega, show q ≠ 31 by omega,
        hq20 q hq]
    · apply steps_block
      apply steps_bind h17 (u256_val_hasType e)
      apply steps_bind h18 (bool_val_hasType _)
      have hbr : (Ref.local 18).eval env18 = .ok (.scalar (.bool true)) := by
        rw [ref_local_eval (env := env18) (env_set_self env17 18 _) (bool_val_valid _), hcond_t]
      apply steps_branch_true hbr
      apply steps_trans (hstep20 _ _)
      apply steps_bind h31 (u256_val_hasType b)
      apply steps_bind h32 (u256_val_hasType b)
      apply steps_bind h33 (u256_val_hasType (b * b))
      apply steps_bind h34 unit_val_hasType
      apply steps_bind h35 (u256_val_hasType e)
      apply steps_bind h36 (u256_val_hasType (e >>> 1))
      apply steps_bind h37 unit_val_hasType
      apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      exact steps_repeat_hit hstepsE

/-- Direct Zean AIR (`Program true` with loop) -> EthLib equivalence for `EXP` (`0x0a`). -/
theorem evm_exp_eq_ethlib (state after : State) (basePtr expPtr outPtr : Value) (base exp : U256)
    (hvalid : state.valid = true)
    (hpos : 0 < state.nextAddress)
    (hroom : state.nextAddress + 144 < Memory.addressLimit)
    (ht_b : basePtr.hasType (.pointer false false u256Ty) = true)
    (ht_e : expPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_b : Memory.load state basePtr = .ok (u256Val base))
    (hl_e : Memory.load state expPtr = .ok (u256Val exp))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.exp base exp)) = .ok after) :
    ∃ fuel after',
      Generated.fn_evm_exp.runFuel fuel [basePtr, expPtr, outPtr] state =
        .finished (.ok (.scalar .unit)) after' ∧
      after'.valid = true ∧
      Memory.load after' outPtr = .ok (u256Val (EthLib.Execution.Evm.exp base exp)) ∧
      (∀ id, id < state.nextId → after'.heap.lookup id = after.heap.lookup id) := by
  let expRes := EthLib.Execution.Evm.exp base exp
  let args := [basePtr, expPtr, outPtr]
  obtain ⟨stA1, stS1, stA2, stS2, stA3, stS3, ha1, hs1, ha2, hs2, ha3, hs3, hthree, hpres0⟩ :=
    alloc_three_slots state 1 base exp hvalid hpos hroom
  let env0 := Control.Env.set (fun _ => none) 0 basePtr
  let env1 := env0.set 1 expPtr
  let env2 := env1.set 2 outPtr
  let env3 := env2.set 3 (u256Val base)
  let env4 := env3.set 4 (u256Val exp)
  let env6 := env4.set 6 (.pointer (.pointer true false u256Ty) ⟨state.nextId, 0⟩)
  let env7 := env6.set 7 (.scalar .unit)
  let env8 := env7.set 8 (.pointer (.pointer true false u256Ty) ⟨state.nextId + 1, 0⟩)
  let env9 := env8.set 9 (.scalar .unit)
  let env11 := env9.set 11 (.pointer (.pointer true false u256Ty) ⟨state.nextId + 2, 0⟩)
  let env12 := env11.set 12 (.scalar .unit)
  have hinv0 : ((1 : U256).toNat * EthLib.Execution.Evm.powMod base.toNat exp.toNat (2 ^ 256)) % 2 ^ 256 =
      EthLib.Execution.Evm.powMod base.toNat exp.toNat (2 ^ 256) := by
    have h1 : (1 : U256).toNat = 1 := rfl
    rw [h1, Nat.one_mul, Nat.mod_eq_of_lt (powMod_lt (by omega))]
  let next14 : Control.Code Ty Prim Ref true :=
    .bind 43 u256Ty (.load (Ref.local 6))
    (.bind 45 (.scalar .unit) (.store (Ref.local 2) (Ref.local 43))
    (.ret (.constant (.scalar .unit))))
  obtain ⟨stEnd, envEnd, hvalEnd, hloadEnd, hothEnd, hp6End, hqEnd, hloop⟩ :=
    expLoop_steps (args := args)
      (idR := state.nextId) (idB := state.nextId + 1) (idE := state.nextId + 2)
      (next14 := next14) (frames := []) (origBase := base) (origExp := exp)
      exp.toNat 1 base exp env12 stS3 rfl
      (by simp [env12, env11, env9, env8, env7, env6, env_set_ne, env_set_self])
      (by simp [env12, env11, env9, env8, env_set_ne, env_set_self])
      (by simp [env12, env11, env_set_ne, env_set_self])
      hthree hinv0
  have hpresEnd : ∀ id, id < state.nextId → stEnd.heap.lookup id = state.heap.lookup id := by
    intro id hlt
    rw [hothEnd id (by omega) (by omega) (by omega), hpres0 id hlt]
  obtain ⟨stFinal, hstoreFinal, hvalClean, hloadClean, hpresClean⟩ :=
    lift_outPtr_store hvalid hvalEnd ht_out hstore hpresEnd
  have hsteps : Steps semantics args (.suspended ⟨Generated.fn_evm_exp.body, fun _ => none, state, []⟩)
      (.finished (.returned (.scalar .unit) stFinal)) := by
    dsimp only [Generated.fn_evm_exp]
    apply steps_bind (prim_arg_eval (i := 0) (args := args) rfl) ht_b
    apply steps_bind (prim_arg_eval (i := 1) (args := args) rfl) ht_e
    apply steps_bind (prim_arg_eval (i := 2) (args := args) rfl) ht_out
    apply steps_bind
      (prim_load_eval (ref_local_eval (by simp [env2, env1, env0, env_set_ne, env_set_self]) (ptr_valid_of_hasType ht_b)) hl_b)
      (u256_val_hasType base)
    apply steps_bind
      (prim_load_eval (ref_local_eval (by simp [env3, env2, env1, env_set_ne, env_set_self]) (ptr_valid_of_hasType ht_e)) hl_e)
      (u256_val_hasType exp)
    apply steps_bind (prim_alloc_eval ha1) rfl
    apply steps_bind
      (prim_store_eval (ref_local_eval (env_set_self env4 6 _) rfl) (ref_const_eval (u256_val_valid 1)) hs1)
      unit_val_hasType
    apply steps_bind (prim_alloc_eval ha2) rfl
    apply steps_bind
      (prim_store_eval (ref_local_eval (env_set_self env7 8 _) rfl)
        (ref_local_eval (by simp [env8, env7, env6, env4, env3, env_set_ne, env_set_self]) (u256_val_valid base)) hs2)
      unit_val_hasType
    apply steps_bind (prim_alloc_eval ha3) rfl
    apply steps_bind
      (prim_store_eval (ref_local_eval (env_set_self env9 11 _) rfl)
        (ref_local_eval (by simp [env11, env9, env8, env7, env6, env4, env_set_ne, env_set_self]) (u256_val_valid exp)) hs3)
      unit_val_hasType
    apply steps_block
    apply steps_loop
    apply steps_trans hloop
    have h43 : (Prim.load (Ref.local 6)).eval args envEnd stEnd = (.ok (u256Val expRes), stEnd) :=
      prim_load_eval (ref_local_eval hp6End rfl) hloadEnd
    apply steps_bind h43 (u256_val_hasType expRes)
    have hp2End : (envEnd.set 43 (u256Val expRes)) 2 = some outPtr := by
      rw [env_set_ne _ _ _ _ (by decide), hqEnd 2 (by omega)]
      simp [env12, env11, env9, env8, env7, env6, env4, env3, env2, env_set_ne, env_set_self]
    have h45 : (Prim.store (Ref.local 2) (Ref.local 43)).eval args (envEnd.set 43 (u256Val expRes)) stEnd =
        (.ok (.scalar .unit), stFinal) :=
      prim_store_eval (ref_local_eval hp2End (ptr_valid_of_hasType ht_out))
        (ref_local_eval (env_set_self envEnd 43 _) (u256_val_valid expRes)) hstoreFinal
    apply steps_bind h45 unit_val_hasType
    exact steps_ret_ok (ref_const_eval unit_val_valid)
  have hacc : Generated.fn_evm_exp.accepts args state = true := by
    simp [args, Program.accepts, Generated.fn_evm_exp, hvalid, ht_b, ht_e, ht_out]
  obtain ⟨fuel, hrun⟩ := runFuel_of_steps Generated.fn_evm_exp args state stFinal (.scalar .unit)
    hacc unit_val_hasType hsteps
  exact ⟨fuel, Memory.cleanup state.nextId stFinal, hrun, hvalClean, hloadClean, hpresClean⟩

/-! ## Theorem 2: `fn_evm_mulmod` <-> `EthLib.Execution.Evm.mulmod` -/

/-- Reusable evaluator for the overflow-free modular addition sub-block inside `fn_evm_mulmod`. -/
private theorem steps_addMod_block {args : List Value} {env : Env} {st : State}
    {frames : List (Frame Ty Prim Ref)} {next : Control.Code Ty Prim Ref true}
    {bId i1 i2 i3 i4 i5 i6 : Nat} {a b m : U256}
    (ha : a.toNat < m.toNat) (hb : b.toNat < m.toNat)
    (hi1_6 : i1 ≠ 6) (hi2_6 : i2 ≠ 6) (hi1_i2 : i1 ≠ i2) (hi3_i1 : i3 ≠ i1) (hi3_i2 : i3 ≠ i2)
    (hi4_i1 : i4 ≠ i1) (hi4_i2 : i4 ≠ i2) (hi4_i3 : i4 ≠ i3)
    (hm : env 6 = some (u256Val m))
    (h1 : env i1 = some (u256Val a))
    (h2 : env i2 = some (u256Val b)) :
    ∃ env',
      env' bId = some (u256Val (addModNoOverflow a b m)) ∧
      (∀ q, q ≠ i3 → q ≠ i4 → q ≠ i5 → q ≠ i6 → q ≠ bId → env' q = env q) ∧
      Steps semantics args
        (.suspended ⟨
          .bind i3 u256Ty (.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 6) (Scalar.Ref.local i2)))
          (.block bId u256Ty
            (.bind i4 (.scalar .bool) (.scalar (.comparison .ge (Scalar.Ref.local i1) (Scalar.Ref.local i3)))
            (.branch (Ref.local i4)
              (.bind i5 u256Ty (.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local i1) (Scalar.Ref.local i3)))
              (.jump bId (Ref.local i5)))
              (.bind i6 u256Ty (.scalar (.arithmetic .add .unchecked (Scalar.Ref.local i1) (Scalar.Ref.local i2)))
              (.jump bId (Ref.local i6)))))
            next), env, st, frames⟩)
        (.suspended ⟨next, env', st, frames⟩) := by
  have hm_lt : m.toNat < 2 ^ 256 := m.isLt
  let diff : U256 := BitVec.ofNat 256 (m.toNat - b.toNat)
  have hdiff_nat : diff.toNat = m.toNat - b.toNat := by
    simp [diff, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show m.toNat - b.toNat < 2 ^ 256 by omega)]
  have hsub1 : (Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 6) (Scalar.Ref.local i2))).eval args env st =
      (.ok (u256Val diff), st) := by
    apply prim_scalar_eval
    have hl := scalar_ref_local_eval (scalarEnv_of_env hm) (u256_scalar_valid m)
    have hr := scalar_ref_local_eval (scalarEnv_of_env h2) (u256_scalar_valid b)
    have hi : Scalar.integer false 256 (Scalar.Arithmetic.sub.eval (m.toNat : Int) (b.toNat : Int)) .unchecked =
        .ok (.int false 256 diff.toNat) := by
      have hd : (m.toNat : Int) - (b.toNat : Int) = (diff.toNat : Int) := by omega
      simpa [Scalar.Arithmetic.eval, hd] using integer_unchecked_of_valid (u256_scalar_valid diff)
    exact scalar_arith_eval hl hr hi
  let env3 := env.set i3 (u256Val diff)
  have h1_3 : env3 i1 = some (u256Val a) := by dsimp only [env3]; rw [env_set_ne _ _ _ _ (Ne.symm hi3_i1), h1]
  have h2_3 : env3 i2 = some (u256Val b) := by dsimp only [env3]; rw [env_set_ne _ _ _ _ (Ne.symm hi3_i2), h2]
  have hcmp : (Prim.scalar (.comparison .ge (Scalar.Ref.local i1) (Scalar.Ref.local i3))).eval args env3 st =
      (.ok (.scalar (.bool (decide ((a.toNat : Int) ≥ (diff.toNat : Int))))), st) := by
    apply prim_scalar_eval
    have hl := scalar_ref_local_eval (scalarEnv_of_env h1_3) (u256_scalar_valid a)
    have hr := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env i3 _)) (u256_scalar_valid diff)
    exact scalar_cmp_eval (op := .ge) hl hr rfl
  let env4 := env3.set i4 (.scalar (.bool (decide ((a.toNat : Int) ≥ (diff.toNat : Int)))))
  have h1_4 : env4 i1 = some (u256Val a) := by dsimp only [env4]; rw [env_set_ne _ _ _ _ (Ne.symm hi4_i1), h1_3]
  have h2_4 : env4 i2 = some (u256Val b) := by dsimp only [env4]; rw [env_set_ne _ _ _ _ (Ne.symm hi4_i2), h2_3]
  have h3_4 : env4 i3 = some (u256Val diff) := by dsimp only [env4, env3]; rw [env_set_ne _ _ _ _ (Ne.symm hi4_i3), env_set_self]
  by_cases hge : a.toNat ≥ diff.toNat
  · have hres_eq : addModNoOverflow a b m = BitVec.ofNat 256 (a.toNat - diff.toNat) := by
      unfold addModNoOverflow; dsimp only; exact ite_eq_left hge
    let res : U256 := BitVec.ofNat 256 (a.toNat - diff.toNat)
    have hres_nat : res.toNat = a.toNat - diff.toNat := by
      simp [res, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show a.toNat - diff.toNat < 2 ^ 256 by omega)]
    have hge_b : decide ((a.toNat : Int) ≥ (diff.toNat : Int)) = true := by
      have : (a.toNat : Int) ≥ (diff.toNat : Int) := by omega
      exact decide_eq_true this
    have hsub2 : (Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local i1) (Scalar.Ref.local i3))).eval args env4 st =
        (.ok (u256Val res), st) := by
      apply prim_scalar_eval
      have hl := scalar_ref_local_eval (scalarEnv_of_env h1_4) (u256_scalar_valid a)
      have hr := scalar_ref_local_eval (scalarEnv_of_env h3_4) (u256_scalar_valid diff)
      have hi : Scalar.integer false 256 (Scalar.Arithmetic.sub.eval (a.toNat : Int) (diff.toNat : Int)) .unchecked =
          .ok (.int false 256 res.toNat) := by
        have hd : (a.toNat : Int) - (diff.toNat : Int) = (res.toNat : Int) := by omega
        simpa [Scalar.Arithmetic.eval, hd] using integer_unchecked_of_valid (u256_scalar_valid res)
      exact scalar_arith_eval hl hr hi
    let env5 := env4.set i5 (u256Val res)
    let env' := env5.set bId (u256Val res)
    refine ⟨env', by rw [hres_eq]; exact env_set_self env5 bId _,
      fun q hq3 hq4 hq5 _ hqb => by
        simp [env', env5, env4, env3, env_set_ne, hqb, hq5, hq4, hq3],
      ?_⟩
    apply steps_bind hsub1 (u256_val_hasType diff)
    apply steps_block
    apply steps_bind hcmp (bool_val_hasType _)
    have hbr : (Ref.local i4).eval env4 = .ok (.scalar (.bool true)) := by
      rw [ref_local_eval (env := env4) (env_set_self env3 i4 _) (bool_val_valid _), hge_b]
    apply steps_branch_true hbr
    apply steps_bind hsub2 (u256_val_hasType res)
    exact steps_jump_hit (ref_local_eval (env_set_self env4 i5 _) (u256_val_valid res))
      (u256_val_hasType res) (Steps.refl _)
  · have hres_eq : addModNoOverflow a b m = BitVec.ofNat 256 (a.toNat + b.toNat) := by
      unfold addModNoOverflow; dsimp only; exact ite_eq_right hge
    let res : U256 := BitVec.ofNat 256 (a.toNat + b.toNat)
    have hres_nat : res.toNat = a.toNat + b.toNat := by
      simp [res, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (show a.toNat + b.toNat < 2 ^ 256 by omega)]
    have hge_b : decide ((a.toNat : Int) ≥ (diff.toNat : Int)) = false := by
      have : ¬((a.toNat : Int) ≥ (diff.toNat : Int)) := by omega
      exact decide_eq_false this
    have hadd : (Prim.scalar (.arithmetic .add .unchecked (Scalar.Ref.local i1) (Scalar.Ref.local i2))).eval args env4 st =
        (.ok (u256Val res), st) := by
      apply prim_scalar_eval
      have hl := scalar_ref_local_eval (scalarEnv_of_env h1_4) (u256_scalar_valid a)
      have hr := scalar_ref_local_eval (scalarEnv_of_env h2_4) (u256_scalar_valid b)
      have hi : Scalar.integer false 256 (Scalar.Arithmetic.add.eval (a.toNat : Int) (b.toNat : Int)) .unchecked =
          .ok (.int false 256 res.toNat) := by
        have hs : (a.toNat : Int) + (b.toNat : Int) = (res.toNat : Int) := by omega
        simpa [Scalar.Arithmetic.eval, hs] using integer_unchecked_of_valid (u256_scalar_valid res)
      exact scalar_arith_eval hl hr hi
    let env6 := env4.set i6 (u256Val res)
    let env' := env6.set bId (u256Val res)
    refine ⟨env', by rw [hres_eq]; exact env_set_self env6 bId _,
      fun q hq3 hq4 _ hq6 hqb => by
        simp [env', env6, env4, env3, env_set_ne, hqb, hq6, hq4, hq3],
      ?_⟩
    apply steps_bind hsub1 (u256_val_hasType diff)
    apply steps_block
    apply steps_bind hcmp (bool_val_hasType _)
    have hbr : (Ref.local i4).eval env4 = .ok (.scalar (.bool false)) := by
      rw [ref_local_eval (env := env4) (env_set_self env3 i4 _) (bool_val_valid _), hge_b]
    apply steps_branch_false hbr
    apply steps_bind hadd (u256_val_hasType res)
    exact steps_jump_hit (ref_local_eval (env_set_self env4 i6 _) (u256_val_valid res))
      (u256_val_hasType res) (Steps.refl _)

private def mulmodLoopBody : Control.Code Ty Prim Ref true :=
  (.block 43 (.scalar .unit)
  (.bind 44 (.scalar (.int false 256))
  (.load (.local 26))
  (.bind 45 (.scalar .bool)
  (.scalar (.comparison .ne (.local 44) (.constant (.int false 256 (0)))))
  (.branch (.local 45)
  (.block 47 (.scalar .unit)
  (.bind 48 (.scalar (.int false 256))
  (.load (.local 26))
  (.bind 49 (.scalar (.int false 256))
  (.scalar (.bitAnd (.local 48) (.constant (.int false 256 (1)))))
  (.bind 50 (.scalar .bool)
  (.scalar (.comparison .ne (.local 49) (.constant (.int false 256 (0)))))
  (.branch (.local 50)
  (.bind 51 (.scalar (.int false 256))
  (.load (.local 39))
  (.bind 52 (.scalar (.int false 256))
  (.load (.local 13))
  (.bind 54 (.scalar (.int false 256))
  (.scalar (.arithmetic .sub .unchecked (.local 6) (.local 52)))
  (.block 55 (.scalar (.int false 256))
  (.bind 56 (.scalar .bool)
  (.scalar (.comparison .ge (.local 51) (.local 54)))
  (.branch (.local 56)
  (.bind 57 (.scalar (.int false 256))
  (.scalar (.arithmetic .sub .unchecked (.local 51) (.local 54)))
  (.jump 55 (.local 57)))
  (.bind 59 (.scalar (.int false 256))
  (.scalar (.arithmetic .add .unchecked (.local 51) (.local 52)))
  (.jump 55 (.local 59)))))
  (.bind 63 (.scalar .unit)
  (.store (.local 39) (.local 55))
  (.jump 47 (.constant (.scalar .unit))))))))
  (.jump 47 (.constant (.scalar .unit)))))))
  (.bind 67 (.scalar (.int false 256))
  (.load (.local 13))
  (.bind 68 (.scalar (.int false 256))
  (.load (.local 13))
  (.bind 70 (.scalar (.int false 256))
  (.scalar (.arithmetic .sub .unchecked (.local 6) (.local 68)))
  (.block 71 (.scalar (.int false 256))
  (.bind 72 (.scalar .bool)
  (.scalar (.comparison .ge (.local 67) (.local 70)))
  (.branch (.local 72)
  (.bind 73 (.scalar (.int false 256))
  (.scalar (.arithmetic .sub .unchecked (.local 67) (.local 70)))
  (.jump 71 (.local 73)))
  (.bind 75 (.scalar (.int false 256))
  (.scalar (.arithmetic .add .unchecked (.local 67) (.local 68)))
  (.jump 71 (.local 75)))))
  (.bind 79 (.scalar .unit)
  (.store (.local 13) (.local 71))
  (.bind 80 (.scalar (.int false 256))
  (.load (.local 26))
  (.bind 81 (.scalar (.int false 256))
  (.scalar (.shiftRight (.local 80) (.constant (.int false 8 (1)))))
  (.bind 82 (.scalar .unit)
  (.store (.local 26) (.local 81))
  (.jump 43 (.constant (.scalar .unit))))))))))))
  (.jump 41 (.constant (.scalar .unit))))))
  (.repeat rfl 42))

private theorem mulmodLoop_steps {args : List Value} {idA idB idR : Nat}
    {next41 : Control.Code Ty Prim Ref true} {frames : List (Frame Ty Prim Ref)}
    {x y m : U256} (hm : m ≠ 0) :
    ∀ (bNat : Nat) (a b res : U256) (env : Env) (st : State),
      b.toNat = bNat →
      a.toNat < m.toNat →
      res.toNat < m.toNat →
      (res.toNat + a.toNat * b.toNat) % m.toNat = (x.toNat * y.toNat) % m.toNat →
      env 6 = some (u256Val m) →
      env 13 = some (.pointer (.pointer true false u256Ty) ⟨idA, 0⟩) →
      env 26 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) →
      env 39 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) →
      ThreeSlotState st idA idB idR a b res →
      ∃ stEnd envEnd,
        stEnd.valid = true ∧
        Memory.load stEnd (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) =
          .ok (u256Val (EthLib.Execution.Evm.mulmod x y m)) ∧
        (∀ id, id ≠ idA → id ≠ idB → id ≠ idR → stEnd.heap.lookup id = st.heap.lookup id) ∧
        envEnd 39 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) ∧
        (∀ q, q < 13 → envEnd q = env q) ∧
        Steps semantics args
          (.suspended ⟨mulmodLoopBody, env, st,
            .loop 42 mulmodLoopBody :: .block 41 (.scalar .unit) next41 :: frames⟩)
          (.suspended ⟨next41, envEnd, stEnd, frames⟩) := by
  have hm_pos : 0 < m.toNat := by
    cases Nat.eq_zero_or_pos m.toNat with
    | inl h0 => exact absurd (BitVec.eq_of_toNat_eq h0) hm
    | inr hp => exact hp
  intro bNat
  refine Nat.strongRecOn bNat ?_
  intro bNat ih a b res env st hbNat ha_lt hres_lt hinv hm_env hp13 hp26 hp39 hs
  have h44 : (Prim.load (Ref.local 26)).eval args env st = (.ok (u256Val b), st) :=
    prim_load_eval (ref_local_eval hp26 rfl) hs.hl2
  let env44 := env.set 44 (u256Val b)
  have h45 : (Prim.scalar (.comparison .ne (Scalar.Ref.local 44) (.constant (.int false 256 0)))).eval args env44 st =
      (.ok (.scalar (.bool (decide ((b.toNat : Int) ≠ 0)))), st) := by
    apply prim_scalar_eval
    have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env 44 _)) (u256_scalar_valid b)
    have hr := scalar_ref_const_eval (env := scalarEnv env44) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
    exact scalar_cmp_eval (op := .ne) hl hr rfl
  let env45 := env44.set 45 (.scalar (.bool (decide ((b.toNat : Int) ≠ 0))))
  by_cases hb0 : b = 0
  · subst hb0
    have hres_eq : res = EthLib.Execution.Evm.mulmod x y m := by
      unfold EthLib.Execution.Evm.mulmod
      simp only [hm, ↓reduceIte]
      have hmod : res.toNat = (x.toNat * y.toNat) % m.toNat := by
        simpa [Nat.mod_eq_of_lt hres_lt] using hinv
      apply BitVec.eq_of_toNat_eq
      rw [BitVec.toNat_ofNat, ← hmod, Nat.mod_eq_of_lt res.isLt]
    let envEnd := env45.set 41 (.scalar .unit)
    refine ⟨st, envEnd, hs.hvalid, by rw [← hres_eq]; exact hs.hl3,
      fun _ _ _ _ => rfl,
      by simp [envEnd, env45, env44, env_set_ne, hp39],
      fun q hq => by simp [envEnd, env45, env44, env_set_ne, show q ≠ 41 by omega, show q ≠ 45 by omega, show q ≠ 44 by omega],
      ?_⟩
    apply steps_block
    apply steps_bind h44 (u256_val_hasType 0)
    apply steps_bind h45 (bool_val_hasType _)
    have hbr : (Ref.local 45).eval env45 = .ok (.scalar (.bool false)) := by
      simpa using ref_local_eval (env := env45) (env_set_self env44 45 _) (bool_val_valid _)
    apply steps_branch_false hbr
    exact steps_jump_miss2 (ref_const_eval unit_val_valid) (by decide) (by decide) unit_val_hasType (Steps.refl _)
  · have hcond_t : decide ((b.toNat : Int) ≠ 0) = true :=
      decide_eq_true (fun h => hb0 (BitVec.eq_of_toNat_eq (by have : b.toNat = 0 := Int.ofNat.inj h; simpa using this)))
    have hm_45 : env45 6 = some (u256Val m) := by simp [env45, env44, env_set_ne, hm_env]
    have hp13_45 : env45 13 = some (.pointer (.pointer true false u256Ty) ⟨idA, 0⟩) := by
      simp [env45, env44, env_set_ne, hp13]
    have hp26_45 : env45 26 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
      simp [env45, env44, env_set_ne, hp26]
    have hp39_45 : env45 39 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) := by
      simp [env45, env44, env_set_ne, hp39]
    have h48 : (Prim.load (Ref.local 26)).eval args env45 st = (.ok (u256Val b), st) :=
      prim_load_eval (ref_local_eval hp26_45 rfl) hs.hl2
    let env48 := env45.set 48 (u256Val b)
    have h49 : (Prim.scalar (.bitAnd (Scalar.Ref.local 48) (.constant (.int false 256 1)))).eval args env48 st =
        (.ok (u256Val (b &&& BitVec.ofNat 256 1)), st) := by
      apply prim_scalar_eval
      exact scalar_bitAnd256_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env45 48 _)) (u256_scalar_valid b))
        (scalar_ref_const_eval (scalar_valid_of_nat (w := 256) (show 1 < 2 ^ 256 by omega)))
        (by omega)
    let env49 := env48.set 49 (u256Val (b &&& BitVec.ofNat 256 1))
    have hand1_nat : (b &&& BitVec.ofNat 256 1).toNat = b.toNat % 2 := by
      rw [BitVec.toNat_and, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (by omega), Nat.and_one_is_mod]
    have h50 : (Prim.scalar (.comparison .ne (Scalar.Ref.local 49) (.constant (.int false 256 0)))).eval args env49 st =
        (.ok (.scalar (.bool (decide (((b &&& BitVec.ofNat 256 1).toNat : Int) ≠ 0)))), st) := by
      apply prim_scalar_eval
      have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env48 49 _)) (u256_scalar_valid (b &&& BitVec.ofNat 256 1))
      have hr := scalar_ref_const_eval (env := scalarEnv env49) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
      exact scalar_cmp_eval (op := .ne) hl hr rfl
    let env50 := env49.set 50 (.scalar (.bool (decide (((b &&& BitVec.ofNat 256 1).toNat : Int) ≠ 0))))
    let cont47 : Control.Code Ty Prim Ref true :=
      .bind 67 u256Ty (.load (Ref.local 13))
      (.bind 68 u256Ty (.load (Ref.local 13))
      (.bind 70 u256Ty (.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 6) (Scalar.Ref.local 68)))
      (.block 71 u256Ty
        (.bind 72 (.scalar .bool) (.scalar (.comparison .ge (Scalar.Ref.local 67) (Scalar.Ref.local 70)))
        (.branch (Ref.local 72)
          (.bind 73 u256Ty (.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 67) (Scalar.Ref.local 70)))
          (.jump 71 (Ref.local 73)))
          (.bind 75 u256Ty (.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 67) (Scalar.Ref.local 68)))
          (.jump 71 (Ref.local 75)))))
        (.bind 79 (.scalar .unit) (.store (Ref.local 13) (Ref.local 71))
        (.bind 80 u256Ty (.load (Ref.local 26))
        (.bind 81 u256Ty (.scalar (.shiftRight (Scalar.Ref.local 80) (.constant (.int false 8 1))))
        (.bind 82 (.scalar .unit) (.store (Ref.local 26) (Ref.local 81))
        (.jump 43 (.constant (.scalar .unit))))))))))
    let frms43 : List (Frame Ty Prim Ref) :=
      .block 43 (.scalar .unit) (.repeat rfl 42) :: .loop 42 mulmodLoopBody :: .block 41 (.scalar .unit) next41 :: frames
    let res1 := if b.toNat % 2 = 1 then addModNoOverflow res a m else res
    have hblk47 : ∃ st1 env47,
        ThreeSlotState st1 idA idB idR a b res1 ∧
        (∀ id, id ≠ idR → st1.heap.lookup id = st.heap.lookup id) ∧
        env47 6 = some (u256Val m) ∧
        env47 13 = some (.pointer (.pointer true false u256Ty) ⟨idA, 0⟩) ∧
        env47 26 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) ∧
        env47 39 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) ∧
        (∀ q, q < 13 → env47 q = env q) ∧
        Steps semantics args
          (.suspended ⟨.block 47 (.scalar .unit)
            (.bind 48 u256Ty (.load (Ref.local 26))
            (.bind 49 u256Ty (.scalar (.bitAnd (Scalar.Ref.local 48) (.constant (.int false 256 1))))
            (.bind 50 (.scalar .bool) (.scalar (.comparison .ne (Scalar.Ref.local 49) (.constant (.int false 256 0))))
            (.branch (Ref.local 50)
              (.bind 51 u256Ty (.load (Ref.local 39))
              (.bind 52 u256Ty (.load (Ref.local 13))
              (.bind 54 u256Ty (.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 6) (Scalar.Ref.local 52)))
              (.block 55 u256Ty
                (.bind 56 (.scalar .bool) (.scalar (.comparison .ge (Scalar.Ref.local 51) (Scalar.Ref.local 54)))
                (.branch (Ref.local 56)
                  (.bind 57 u256Ty (.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 51) (Scalar.Ref.local 54)))
                  (.jump 55 (Ref.local 57)))
                  (.bind 59 u256Ty (.scalar (.arithmetic .add .unchecked (Scalar.Ref.local 51) (Scalar.Ref.local 52)))
                  (.jump 55 (Ref.local 59)))))
                (.bind 63 (.scalar .unit) (.store (Ref.local 39) (Ref.local 55))
                (.jump 47 (.constant (.scalar .unit))))))))
              (.jump 47 (.constant (.scalar .unit))))))) cont47, env45, st, frms43⟩)
          (.suspended ⟨cont47, env47, st1, frms43⟩) := by
      by_cases hodd : b.toNat % 2 = 1
      · have hres1 : res1 = addModNoOverflow res a m := by simp [res1, hodd]
        obtain ⟨st1, hstore1, hs1, hoth1⟩ := threeSlot_store3 (w := addModNoOverflow res a m) hs
        have hodd_b : decide (((b &&& BitVec.ofNat 256 1).toNat : Int) ≠ 0) = true := by
          rw [hand1_nat, hodd]; decide
        have hp39_50 : env50 39 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) := by
          simp [env50, env49, env48, env_set_ne, hp39_45]
        have hp13_50 : env50 13 = some (.pointer (.pointer true false u256Ty) ⟨idA, 0⟩) := by
          simp [env50, env49, env48, env_set_ne, hp13_45]
        have h51 : (Prim.load (Ref.local 39)).eval args env50 st = (.ok (u256Val res), st) :=
          prim_load_eval (ref_local_eval hp39_50 rfl) hs.hl3
        let env51 := env50.set 51 (u256Val res)
        have hp13_51 : env51 13 = some (.pointer (.pointer true false u256Ty) ⟨idA, 0⟩) := by
          simp [env51, env_set_ne, hp13_50]
        have h52 : (Prim.load (Ref.local 13)).eval args env51 st = (.ok (u256Val a), st) :=
          prim_load_eval (ref_local_eval hp13_51 rfl) hs.hl1
        let env52 := env51.set 52 (u256Val a)
        have hm_52 : env52 6 = some (u256Val m) := by
          simp [env52, env51, env50, env49, env48, env_set_ne, hm_45]
        have h51_52 : env52 51 = some (u256Val res) := by
          simp [env52, env51, env_set_ne, env_set_self]
        let next55 : Control.Code Ty Prim Ref true :=
          .bind 63 (.scalar .unit) (.store (Ref.local 39) (Ref.local 55))
          (.jump 47 (.constant (.scalar .unit)))
        obtain ⟨env55, h55_val, h55_oth, h55_steps⟩ :=
          steps_addMod_block (args := args) (env := env52) (st := st)
            (frames := .block 47 (.scalar .unit) cont47 :: frms43) (next := next55)
            (bId := 55) (i1 := 51) (i2 := 52) (i3 := 54) (i4 := 56) (i5 := 57) (i6 := 59)
            hres_lt ha_lt (by decide) (by decide) (by decide) (by decide) (by decide)
            (by decide) (by decide) (by decide) hm_52 h51_52 (env_set_self env51 52 _)
        let env63 := env55.set 63 (.scalar .unit)
        let env47 := env63.set 47 (.scalar .unit)
        have hp39_55 : env55 39 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) := by
          rw [h55_oth 39 (by decide) (by decide) (by decide) (by decide) (by decide)]
          simp [env52, env51, env_set_ne, hp39_50]
        have h63 : (Prim.store (Ref.local 39) (Ref.local 55)).eval args env55 st = (.ok (.scalar .unit), st1) :=
          prim_store_eval (ref_local_eval hp39_55 rfl) (ref_local_eval h55_val (u256_val_valid _)) hstore1
        refine ⟨st1, env47, by rw [hres1]; exact hs1, hoth1,
          by dsimp only [env47, env63]
             rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide),
              h55_oth 6 (by decide) (by decide) (by decide) (by decide) (by decide), hm_52],
          by dsimp only [env47, env63]
             rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide),
              h55_oth 13 (by decide) (by decide) (by decide) (by decide) (by decide)]
             simp [env52, env51, env_set_ne, hp13_50],
          by dsimp only [env47, env63]
             rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide),
              h55_oth 26 (by decide) (by decide) (by decide) (by decide) (by decide)]
             simp [env52, env51, env50, env49, env48, env_set_ne, hp26_45],
          by dsimp only [env47, env63]
             rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), hp39_55],
          fun q hq => by
            dsimp only [env47, env63]
            rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
              h55_oth q (by omega) (by omega) (by omega) (by omega) (by omega)]
            simp [env52, env51, env50, env49, env48, env45, env44, env_set_ne,
              show q ≠ 52 by omega, show q ≠ 51 by omega, show q ≠ 50 by omega,
              show q ≠ 49 by omega, show q ≠ 48 by omega, show q ≠ 45 by omega, show q ≠ 44 by omega],
          ?_⟩
        apply steps_block
        apply steps_bind h48 (u256_val_hasType b)
        apply steps_bind h49 (u256_val_hasType _)
        apply steps_bind h50 (bool_val_hasType _)
        have hbr : (Ref.local 50).eval env50 = .ok (.scalar (.bool true)) := by
          rw [ref_local_eval (env := env50) (env_set_self env49 50 _) (bool_val_valid _), hodd_b]
        apply steps_branch_true hbr
        apply steps_bind h51 (u256_val_hasType res)
        apply steps_bind h52 (u256_val_hasType a)
        apply steps_trans h55_steps
        apply steps_bind h63 unit_val_hasType
        exact steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType (Steps.refl _)
      · have hres1 : res1 = res := by simp [res1, hodd]
        have hodd_b : decide (((b &&& BitVec.ofNat 256 1).toNat : Int) ≠ 0) = false := by
          rw [hand1_nat]; have : b.toNat % 2 = 0 := by omega
          rw [this]; decide
        let env47 := env50.set 47 (.scalar .unit)
        refine ⟨st, env47, by rw [hres1]; exact hs, fun _ _ => rfl,
          by simp [env47, env50, env49, env48, env_set_ne, hm_45],
          by simp [env47, env50, env49, env48, env_set_ne, hp13_45],
          by simp [env47, env50, env49, env48, env_set_ne, hp26_45],
          by simp [env47, env50, env49, env48, env_set_ne, hp39_45],
          fun q hq => by
            simp [env47, env50, env49, env48, env45, env44, env_set_ne,
              show q ≠ 47 by omega, show q ≠ 50 by omega, show q ≠ 49 by omega,
              show q ≠ 48 by omega, show q ≠ 45 by omega, show q ≠ 44 by omega],
          ?_⟩
        apply steps_block
        apply steps_bind h48 (u256_val_hasType b)
        apply steps_bind h49 (u256_val_hasType _)
        apply steps_bind h50 (bool_val_hasType _)
        have hbr : (Ref.local 50).eval env50 = .ok (.scalar (.bool false)) := by
          rw [ref_local_eval (env := env50) (env_set_self env49 50 _) (bool_val_valid _), hodd_b]
        apply steps_branch_false hbr
        exact steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType (Steps.refl _)
    rcases hblk47 with ⟨st1, env47, hs1, hoth1, hm_47, hp13_47, hp26_47, hp39_47, hq47, hstep47⟩
    -- Double a mod m (block 71), store into 13, shift b right 1, store into 26
    let a1 := addModNoOverflow a a m
    let b1 := b >>> 1
    obtain ⟨st2, hstore2, hs2, hoth2⟩ := threeSlot_store1 (w := a1) hs1
    obtain ⟨st3, hstore3, hs3, hoth3⟩ := threeSlot_store2 (w := b1) hs2
    have h67 : (Prim.load (Ref.local 13)).eval args env47 st1 = (.ok (u256Val a), st1) :=
      prim_load_eval (ref_local_eval hp13_47 rfl) hs1.hl1
    let env67 := env47.set 67 (u256Val a)
    have hp13_67 : env67 13 = some (.pointer (.pointer true false u256Ty) ⟨idA, 0⟩) := by
      simp [env67, env_set_ne, hp13_47]
    have h68 : (Prim.load (Ref.local 13)).eval args env67 st1 = (.ok (u256Val a), st1) :=
      prim_load_eval (ref_local_eval hp13_67 rfl) hs1.hl1
    let env68 := env67.set 68 (u256Val a)
    have hm_68 : env68 6 = some (u256Val m) := by simp [env68, env67, env_set_ne, hm_47]
    have h67_68 : env68 67 = some (u256Val a) := by simp [env68, env67, env_set_ne, env_set_self]
    let next71 : Control.Code Ty Prim Ref true :=
      .bind 79 (.scalar .unit) (.store (Ref.local 13) (Ref.local 71))
      (.bind 80 u256Ty (.load (Ref.local 26))
      (.bind 81 u256Ty (.scalar (.shiftRight (Scalar.Ref.local 80) (.constant (.int false 8 1))))
      (.bind 82 (.scalar .unit) (.store (Ref.local 26) (Ref.local 81))
      (.jump 43 (.constant (.scalar .unit))))))
    obtain ⟨env71, h71_val, h71_oth, h71_steps⟩ :=
      steps_addMod_block (args := args) (env := env68) (st := st1) (frames := frms43) (next := next71)
        (bId := 71) (i1 := 67) (i2 := 68) (i3 := 70) (i4 := 72) (i5 := 73) (i6 := 75)
        ha_lt ha_lt (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) hm_68 h67_68 (env_set_self env67 68 _)
    have hp13_71 : env71 13 = some (.pointer (.pointer true false u256Ty) ⟨idA, 0⟩) := by
      rw [h71_oth 13 (by decide) (by decide) (by decide) (by decide) (by decide)]
      simp [env68, env67, env_set_ne, hp13_47]
    have h79 : (Prim.store (Ref.local 13) (Ref.local 71)).eval args env71 st1 = (.ok (.scalar .unit), st2) :=
      prim_store_eval (ref_local_eval hp13_71 rfl) (ref_local_eval h71_val (u256_val_valid _)) hstore2
    let env79 := env71.set 79 (.scalar .unit)
    have hp26_79 : env79 26 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
      dsimp only [env79]
      rw [env_set_ne _ _ _ _ (by decide),
        h71_oth 26 (by decide) (by decide) (by decide) (by decide) (by decide)]
      simp [env68, env67, env_set_ne, hp26_47]
    have h80 : (Prim.load (Ref.local 26)).eval args env79 st2 = (.ok (u256Val b), st2) :=
      prim_load_eval (ref_local_eval hp26_79 rfl) hs2.hl2
    let env80 := env79.set 80 (u256Val b)
    have h81 : (Prim.scalar (.shiftRight (Scalar.Ref.local 80) (.constant (.int false 8 1)))).eval args env80 st2 =
        (.ok (u256Val b1), st2) := by
      apply prim_scalar_eval
      exact scalar_shiftRight256_eval 1
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env79 80 _)) (u256_scalar_valid b))
        (scalar_ref_const_eval (scalar_valid_of_nat (w := 8) (by decide)))
        (by decide)
    let env81 := env80.set 81 (u256Val b1)
    have hp26_81 : env81 26 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
      simp [env81, env80, env_set_ne, hp26_79]
    have h82 : (Prim.store (Ref.local 26) (Ref.local 81)).eval args env81 st2 = (.ok (.scalar .unit), st3) :=
      prim_store_eval (ref_local_eval hp26_81 rfl) (ref_local_eval (env_set_self env80 81 _) (u256_val_valid _)) hstore3
    let env82 := env81.set 82 (.scalar .unit)
    let env43 := env82.set 43 (.scalar .unit)
    have hb1_lt : b1.toNat < bNat := by
      have hb_pos : 0 < b.toNat := by
        cases Nat.eq_zero_or_pos b.toNat with
        | inl h0 => exact absurd (BitVec.eq_of_toNat_eq h0) hb0
        | inr hp => exact hp
      dsimp only [b1]; rw [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]; omega
    have hinv' := mulmod_step_invariant hm_pos ha_lt hres_lt hinv
    have hq43 : ∀ q, q < 13 → env43 q = env q := by
      intro q hq
      dsimp only [env43, env82, env81, env80, env79]
      rw [env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
        env_set_ne _ _ _ _ (by omega), env_set_ne _ _ _ _ (by omega),
        env_set_ne _ _ _ _ (by omega),
        h71_oth q (by omega) (by omega) (by omega) (by omega) (by omega)]
      simp [env68, env67, env_set_ne, show q ≠ 68 by omega, show q ≠ 67 by omega, hq47 q hq]
    have hm_43 : env43 6 = some (u256Val m) := by rw [hq43 6 (by omega), hm_env]
    have hp13_43 : env43 13 = some (.pointer (.pointer true false u256Ty) ⟨idA, 0⟩) := by
      simp [env43, env82, env81, env80, env79, env_set_ne, hp13_71]
    have hp26_43 : env43 26 = some (.pointer (.pointer true false u256Ty) ⟨idB, 0⟩) := by
      simp [env43, env82, env_set_ne, hp26_81]
    have hp39_43 : env43 39 = some (.pointer (.pointer true false u256Ty) ⟨idR, 0⟩) := by
      dsimp only [env43, env82, env81, env80, env79]
      rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide),
        env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide),
        env_set_ne _ _ _ _ (by decide),
        h71_oth 39 (by decide) (by decide) (by decide) (by decide) (by decide)]
      simp [env68, env67, env_set_ne, hp39_47]
    obtain ⟨stEnd, envEnd, hvalE, hloadE, hothE, hp39E, hqE, hstepsE⟩ :=
      ih b1.toNat hb1_lt a1 b1 res1 env43 st3 rfl hinv'.1 hinv'.2.1 hinv'.2.2
        hm_43 hp13_43 hp26_43 hp39_43 hs3
    refine ⟨stEnd, envEnd, hvalE, hloadE, ?_, hp39E, fun q hq => by rw [hqE q hq, hq43 q hq], ?_⟩
    · intro id h1 h2 h3
      rw [hothE id h1 h2 h3, hoth3 id h2, hoth2 id h1, hoth1 id h3]
    · apply steps_block
      apply steps_bind h44 (u256_val_hasType b)
      apply steps_bind h45 (bool_val_hasType _)
      have hbr : (Ref.local 45).eval env45 = .ok (.scalar (.bool true)) := by
        rw [ref_local_eval (env := env45) (env_set_self env44 45 _) (bool_val_valid _), hcond_t]
      apply steps_branch_true hbr
      apply steps_trans hstep47
      apply steps_bind h67 (u256_val_hasType a)
      apply steps_bind h68 (u256_val_hasType a)
      apply steps_trans h71_steps
      apply steps_bind h79 unit_val_hasType
      apply steps_bind h80 (u256_val_hasType b)
      apply steps_bind h81 (u256_val_hasType b1)
      apply steps_bind h82 unit_val_hasType
      apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      exact steps_repeat_hit hstepsE

/-- Direct Zean AIR (`Program true` with loop) -> EthLib equivalence for `MULMOD` (`0x09`). -/
theorem evm_mulmod_eq_ethlib (state after : State) (xPtr yPtr mPtr outPtr : Value) (x y m : U256)
    (hvalid : state.valid = true)
    (hpos : 0 < state.nextAddress)
    (hroom : state.nextAddress + 144 < Memory.addressLimit)
    (ht_x : xPtr.hasType (.pointer false false u256Ty) = true)
    (ht_y : yPtr.hasType (.pointer false false u256Ty) = true)
    (ht_m : mPtr.hasType (.pointer false false u256Ty) = true)
    (ht_out : outPtr.hasType (.pointer true false u256Ty) = true)
    (hl_x : Memory.load state xPtr = .ok (u256Val x))
    (hl_y : Memory.load state yPtr = .ok (u256Val y))
    (hl_m : Memory.load state mPtr = .ok (u256Val m))
    (hstore : Memory.store state outPtr (u256Val (EthLib.Execution.Evm.mulmod x y m)) = .ok after) :
    ∃ fuel after',
      Generated.fn_evm_mulmod.runFuel fuel [xPtr, yPtr, mPtr, outPtr] state =
        .finished (.ok (.scalar .unit)) after' ∧
      after'.valid = true ∧
      Memory.load after' outPtr = .ok (u256Val (EthLib.Execution.Evm.mulmod x y m)) ∧
      (∀ id, id < state.nextId → after'.heap.lookup id = after.heap.lookup id) := by
  let args := [xPtr, yPtr, mPtr, outPtr]
  let mulRes := EthLib.Execution.Evm.mulmod x y m
  have hacc : Generated.fn_evm_mulmod.accepts args state = true := by
    simp [args, Program.accepts, Generated.fn_evm_mulmod, hvalid, ht_x, ht_y, ht_m, ht_out]
  let env0 := Control.Env.set (fun _ => none) 0 xPtr
  let env1 := env0.set 1 yPtr
  let env2 := env1.set 2 mPtr
  let env3 := env2.set 3 outPtr
  let env4 := env3.set 4 (u256Val x)
  let env5 := env4.set 5 (u256Val y)
  let env6 := env5.set 6 (u256Val m)
  have hcmp6 : (Prim.scalar (.comparison .eq (Scalar.Ref.local 6) (.constant (.int false 256 0)))).eval args env6 state =
      (.ok (.scalar (.bool (decide ((m.toNat : Int) = 0)))), state) := by
    apply prim_scalar_eval
    have hl := scalar_ref_local_eval (scalarEnv_of_env (env_set_self env5 6 _)) (u256_scalar_valid m)
    have hr := scalar_ref_const_eval (env := scalarEnv env6) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
    exact scalar_cmp_eval (op := .eq) hl hr rfl
  let env9 := env6.set 9 (.scalar (.bool (decide ((m.toNat : Int) = 0))))
  have hm0_iff : m = 0 ↔ (m.toNat : Int) = 0 :=
    ⟨fun h => by rw [h]; rfl, fun h => BitVec.eq_of_toNat_eq (by have : m.toNat = 0 := Int.ofNat.inj h; simpa using this)⟩
  by_cases hm0 : m = 0
  · have hres0 : mulRes = 0 := by simp [mulRes, EthLib.Execution.Evm.mulmod, hm0]
    have hcond_t : decide ((m.toNat : Int) = 0) = true := by rw [hm0_iff.mp hm0]; decide
    have hsteps : Steps semantics args (.suspended ⟨Generated.fn_evm_mulmod.body, fun _ => none, state, []⟩)
        (.finished (.returned (.scalar .unit) after)) := by
      dsimp only [Generated.fn_evm_mulmod]
      apply steps_bind (prim_arg_eval (i := 0) (args := args) rfl) ht_x
      apply steps_bind (prim_arg_eval (i := 1) (args := args) rfl) ht_y
      apply steps_bind (prim_arg_eval (i := 2) (args := args) rfl) ht_m
      apply steps_bind (prim_arg_eval (i := 3) (args := args) rfl) ht_out
      apply steps_bind (prim_load_eval (ref_local_eval (by simp [env3, env2, env1, env0, env_set_ne, env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)
      apply steps_bind (prim_load_eval (ref_local_eval (by simp [env4, env3, env2, env1, env_set_ne, env_set_self]) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)
      apply steps_bind (prim_load_eval (ref_local_eval (by simp [env5, env4, env3, env2, env_set_ne, env_set_self]) (ptr_valid_of_hasType ht_m)) hl_m) (u256_val_hasType m)
      apply steps_block
      apply steps_block
      apply steps_bind hcmp6 (bool_val_hasType _)
      have hbr : (Ref.local 9).eval env9 = .ok (.scalar (.bool true)) := by
        rw [ref_local_eval (env := env9) (env_set_self env6 9 _) (bool_val_valid _), hcond_t]
      apply steps_branch_true hbr
      apply steps_jump_miss1 (ref_const_eval (u256_val_valid 0)) (by decide) (u256_val_hasType 0)
      let env7 := env9.set 7 (u256Val 0)
      have hp3_7 : env7 3 = some outPtr := by simp [env7, env9, env6, env5, env4, env3, env_set_ne, env_set_self]
      have hst90 : (Prim.store (Ref.local 3) (Ref.local 7)).eval args env7 state = (.ok (.scalar .unit), after) :=
        prim_store_eval (ref_local_eval hp3_7 (ptr_valid_of_hasType ht_out))
          (ref_local_eval (env_set_self env9 7 _) (u256_val_valid 0))
          (by rw [← hres0]; exact hstore)
      apply steps_bind hst90 unit_val_hasType
      exact steps_ret_ok (ref_const_eval unit_val_valid)
    obtain ⟨fuel, hrun⟩ := runFuel_of_steps Generated.fn_evm_mulmod args state after (.scalar .unit)
      hacc unit_val_hasType hsteps
    have hafter_val : after.valid = true := Memory.store_preserves_valid state _ _ after hvalid hstore
    have hclean_eq : Memory.cleanup state.nextId after = after := cleanup_after_store state after outPtr _ hvalid hstore
    rw [hclean_eq] at hrun
    exact ⟨fuel, after, hrun, hafter_val, Memory.load_after_store state _ _ after hstore, fun _ _ => rfl⟩
  · have hm_ne_nat : m.toNat ≠ 0 := fun h => hm0 (BitVec.eq_of_toNat_eq h)
    have hcond_f : decide ((m.toNat : Int) = 0) = false := decide_eq_false (fun h => hm0 (hm0_iff.mpr h))
    let a0 : U256 := BitVec.ofNat 256 (x.toNat % m.toNat)
    let b0 : U256 := BitVec.ofNat 256 (y.toNat % m.toNat)
    have ha0_nat : a0.toNat = x.toNat % m.toNat := by
      simp [a0, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.lt_of_le_of_lt (Nat.mod_le _ _) x.isLt)]
    have hb0_nat : b0.toNat = y.toNat % m.toNat := by
      simp [b0, BitVec.toNat_ofNat, Nat.mod_eq_of_lt (Nat.lt_of_le_of_lt (Nat.mod_le _ _) y.isLt)]
    have ha0_lt : a0.toNat < m.toNat := by rw [ha0_nat]; exact Nat.mod_lt _ (by omega)
    have hinv0 : ((0 : U256).toNat + a0.toNat * b0.toNat) % m.toNat = (x.toNat * y.toNat) % m.toNat := by
      have h0 : (0 : U256).toNat = 0 := rfl
      rw [h0, Nat.zero_add, ha0_nat, hb0_nat, ← Nat.mul_mod]
    -- Allocate 3 slots: 13 (a0), 26 (b0), 39 (0)
    obtain ⟨stA1, stS1, stA2, stS2, stA3, stS3, ha1, hs1, ha2, hs2, ha3, hs3, hthree, hpres0⟩ :=
      alloc_three_slots state a0 b0 0 hvalid hpos hroom
    let env8 := env9.set 8 (.scalar .unit)
    let env13 := env8.set 13 (.pointer (.pointer true false u256Ty) ⟨state.nextId, 0⟩)
    -- Block 14 computes a0 = x - (x / m) * m
    let env16 := env13.set 16 (.scalar (.bool (decide ((m.toNat : Int) = 0))))
    let env15 := env16.set 15 (.scalar .unit)
    let qx : U256 := BitVec.ofNat 256 (x.toNat / m.toNat)
    let env20 := env15.set 20 (u256Val qx)
    let env21 := env20.set 21 (u256Val (qx * m))
    let env22 := env21.set 22 (u256Val a0)
    let env14 := env22.set 14 (u256Val a0)
    let env24 := env14.set 24 (.scalar .unit)
    let env26 := env24.set 26 (.pointer (.pointer true false u256Ty) ⟨state.nextId + 1, 0⟩)
    -- Block 27 computes b0 = y - (y / m) * m
    let env29 := env26.set 29 (.scalar (.bool (decide ((m.toNat : Int) = 0))))
    let env28 := env29.set 28 (.scalar .unit)
    let qy : U256 := BitVec.ofNat 256 (y.toNat / m.toNat)
    let env33 := env28.set 33 (u256Val qy)
    let env34 := env33.set 34 (u256Val (qy * m))
    let env35 := env34.set 35 (u256Val b0)
    let env27 := env35.set 27 (u256Val b0)
    let env37 := env27.set 37 (.scalar .unit)
    let env39 := env37.set 39 (.pointer (.pointer true false u256Ty) ⟨state.nextId + 2, 0⟩)
    let env40 := env39.set 40 (.scalar .unit)
    -- Run mulmodLoop_steps
    let next7 : Control.Code Ty Prim Ref true :=
      .bind 90 (.scalar .unit) (.store (Ref.local 3) (Ref.local 7))
      (.ret (.constant (.scalar .unit)))
    let next41 : Control.Code Ty Prim Ref true :=
      .bind 88 u256Ty (.load (Ref.local 39))
      (.jump 7 (Ref.local 88))
    obtain ⟨stEnd, envEnd, hvalEnd, hloadEnd, hothEnd, hp39End, hqEnd, hloop⟩ :=
      mulmodLoop_steps (args := args)
        (idA := state.nextId) (idB := state.nextId + 1) (idR := state.nextId + 2)
        (next41 := next41) (frames := [.block 7 u256Ty next7]) (x := x) (y := y) (m := m) hm0
        b0.toNat a0 b0 0 env40 stS3 rfl ha0_lt (by show (0 : U256).toNat < m.toNat; simp; omega) hinv0
        (by simp [env40, env39, env37, env27, env35, env34, env33, env28, env29, env26, env24,
          env14, env22, env21, env20, env15, env16, env13, env8, env9, env6, env_set_ne, env_set_self])
        (by simp [env40, env39, env37, env27, env35, env34, env33, env28, env29, env26, env24,
          env14, env22, env21, env20, env15, env16, env13, env_set_ne, env_set_self])
        (by simp [env40, env39, env37, env27, env35, env34, env33, env28, env29, env26, env_set_ne, env_set_self])
        (by simp [env40, env39, env_set_ne, env_set_self])
        hthree
    have hpresEnd : ∀ id, id < state.nextId → stEnd.heap.lookup id = state.heap.lookup id := by
      intro id hlt
      rw [hothEnd id (by omega) (by omega) (by omega), hpres0 id hlt]
    obtain ⟨stFinal, hstoreFinal, hvalClean, hloadClean, hpresClean⟩ :=
      lift_outPtr_store hvalid hvalEnd ht_out hstore hpresEnd
    have hsteps : Steps semantics args (.suspended ⟨Generated.fn_evm_mulmod.body, fun _ => none, state, []⟩)
        (.finished (.returned (.scalar .unit) stFinal)) := by
      dsimp only [Generated.fn_evm_mulmod]
      apply steps_bind (prim_arg_eval (i := 0) (args := args) rfl) ht_x
      apply steps_bind (prim_arg_eval (i := 1) (args := args) rfl) ht_y
      apply steps_bind (prim_arg_eval (i := 2) (args := args) rfl) ht_m
      apply steps_bind (prim_arg_eval (i := 3) (args := args) rfl) ht_out
      apply steps_bind (prim_load_eval (ref_local_eval (by simp [env3, env2, env1, env0, env_set_ne, env_set_self]) (ptr_valid_of_hasType ht_x)) hl_x) (u256_val_hasType x)
      apply steps_bind (prim_load_eval (ref_local_eval (by simp [env4, env3, env2, env1, env_set_ne, env_set_self]) (ptr_valid_of_hasType ht_y)) hl_y) (u256_val_hasType y)
      apply steps_bind (prim_load_eval (ref_local_eval (by simp [env5, env4, env3, env2, env_set_ne, env_set_self]) (ptr_valid_of_hasType ht_m)) hl_m) (u256_val_hasType m)
      apply steps_block
      apply steps_block
      apply steps_bind hcmp6 (bool_val_hasType _)
      have hbr9 : (Ref.local 9).eval env9 = .ok (.scalar (.bool false)) := by
        rw [ref_local_eval (env := env9) (env_set_self env6 9 _) (bool_val_valid _), hcond_f]
      apply steps_branch_false hbr9
      apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply steps_bind (prim_alloc_eval ha1) rfl
      -- Block 14: a0 = x - (x / m) * m
      apply steps_block
      apply steps_block
      have h16 : (Prim.scalar (.comparison .eq (Scalar.Ref.local 6) (.constant (.int false 256 0)))).eval args env13 stA1 =
          (.ok (.scalar (.bool (decide ((m.toNat : Int) = 0)))), stA1) := by
        apply prim_scalar_eval
        have hm13 : env13 6 = some (u256Val m) := by
          dsimp only [env13, env8, env9, env6]
          simp [env_set_ne, env_set_self]
        have hl := scalar_ref_local_eval (scalarEnv_of_env hm13) (u256_scalar_valid m)
        have hr := scalar_ref_const_eval (env := scalarEnv env13) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
        exact scalar_cmp_eval (op := .eq) hl hr rfl
      apply steps_bind h16 (bool_val_hasType _)
      have hbr16 : (Ref.local 16).eval env16 = .ok (.scalar (.bool false)) := by
        rw [ref_local_eval (env := env16) (env_set_self env13 16 _) (bool_val_valid _), hcond_f]
      apply steps_branch_false hbr16
      apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      have h20 : (Prim.scalar (.divideUnsigned (Scalar.Ref.local 4) (Scalar.Ref.local 6))).eval args env15 stA1 =
          (.ok (u256Val qx), stA1) := by
        apply prim_scalar_eval
        exact WordOps.scalar_divU256_eval hm_ne_nat
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env15, env16, env13, env8, env9, env6, env5, env4, env_set_ne, env_set_self])) (u256_scalar_valid x))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env15, env16, env13, env8, env9, env6, env_set_ne, env_set_self])) (u256_scalar_valid m))
      apply steps_bind h20 (u256_val_hasType qx)
      have h21 : (Prim.scalar (.arithmetic .mul .wrapping (Scalar.Ref.local 20) (Scalar.Ref.local 6))).eval args env20 stA1 =
          (.ok (u256Val (qx * m)), stA1) := by
        apply prim_scalar_eval
        exact scalar_mulWrap256_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env15 20 _)) (u256_scalar_valid qx))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env20, env15, env16, env13, env8, env9, env6, env_set_ne, env_set_self])) (u256_scalar_valid m))
      apply steps_bind h21 (u256_val_hasType (qx * m))
      have h22 : (Prim.scalar (.arithmetic .sub .wrapping (Scalar.Ref.local 4) (Scalar.Ref.local 21))).eval args env21 stA1 =
          (.ok (u256Val a0), stA1) := by
        apply prim_scalar_eval
        have hrem : x - qx * m = a0 := bv256_rem_eq x m hm_ne_nat
        rw [← hrem]
        exact scalar_subWrap256_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env21, env20, env15, env16, env13, env8, env9, env6, env5, env4, env_set_ne, env_set_self])) (u256_scalar_valid x))
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env20 21 _)) (u256_scalar_valid (qx * m)))
      apply steps_bind h22 (u256_val_hasType a0)
      apply steps_jump_hit (ref_local_eval (env_set_self env21 22 _) (u256_val_valid a0)) (u256_val_hasType a0)
      have h24 : (Prim.store (Ref.local 13) (Ref.local 14)).eval args env14 stA1 = (.ok (.scalar .unit), stS1) :=
        prim_store_eval (ref_local_eval (by simp [env14, env22, env21, env20, env15, env16, env13, env_set_ne, env_set_self]) rfl)
          (ref_local_eval (env_set_self env22 14 _) (u256_val_valid a0)) hs1
      apply steps_bind h24 unit_val_hasType
      apply steps_bind (prim_alloc_eval ha2) rfl
      -- Block 27: b0 = y - (y / m) * m
      apply steps_block
      apply steps_block
      have h29 : (Prim.scalar (.comparison .eq (Scalar.Ref.local 6) (.constant (.int false 256 0)))).eval args env26 stA2 =
          (.ok (.scalar (.bool (decide ((m.toNat : Int) = 0)))), stA2) := by
        apply prim_scalar_eval
        have hm26 : env26 6 = some (u256Val m) := by
          dsimp only [env26, env24, env14, env22, env21, env20, env15, env16, env13, env8, env9, env6]
          simp [env_set_ne, env_set_self]
        have hl := scalar_ref_local_eval (scalarEnv_of_env hm26) (u256_scalar_valid m)
        have hr := scalar_ref_const_eval (env := scalarEnv env26) (scalar_valid_of_nat (w := 256) (show 0 < 2 ^ 256 by omega))
        exact scalar_cmp_eval (op := .eq) hl hr rfl
      apply steps_bind h29 (bool_val_hasType _)
      have hbr29 : (Ref.local 29).eval env29 = .ok (.scalar (.bool false)) := by
        rw [ref_local_eval (env := env29) (env_set_self env26 29 _) (bool_val_valid _), hcond_f]
      apply steps_branch_false hbr29
      apply steps_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      have h33 : (Prim.scalar (.divideUnsigned (Scalar.Ref.local 5) (Scalar.Ref.local 6))).eval args env28 stA2 =
          (.ok (u256Val qy), stA2) := by
        apply prim_scalar_eval
        exact WordOps.scalar_divU256_eval hm_ne_nat
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env28, env29, env26, env24, env14, env22, env21, env20, env15, env16, env13, env8, env9, env6, env5, env_set_ne, env_set_self])) (u256_scalar_valid y))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env28, env29, env26, env24, env14, env22, env21, env20, env15, env16, env13, env8, env9, env6, env_set_ne, env_set_self])) (u256_scalar_valid m))
      apply steps_bind h33 (u256_val_hasType qy)
      have h34 : (Prim.scalar (.arithmetic .mul .wrapping (Scalar.Ref.local 33) (Scalar.Ref.local 6))).eval args env33 stA2 =
          (.ok (u256Val (qy * m)), stA2) := by
        apply prim_scalar_eval
        exact scalar_mulWrap256_eval
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env28 33 _)) (u256_scalar_valid qy))
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env33, env28, env29, env26, env24, env14, env22, env21, env20, env15, env16, env13, env8, env9, env6, env_set_ne, env_set_self])) (u256_scalar_valid m))
      apply steps_bind h34 (u256_val_hasType (qy * m))
      have h35 : (Prim.scalar (.arithmetic .sub .wrapping (Scalar.Ref.local 5) (Scalar.Ref.local 34))).eval args env34 stA2 =
          (.ok (u256Val b0), stA2) := by
        apply prim_scalar_eval
        have hrem : y - qy * m = b0 := bv256_rem_eq y m hm_ne_nat
        rw [← hrem]
        exact scalar_subWrap256_eval
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env34, env33, env28, env29, env26, env24, env14, env22, env21, env20, env15, env16, env13, env8, env9, env6, env5, env_set_ne, env_set_self])) (u256_scalar_valid y))
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env33 34 _)) (u256_scalar_valid (qy * m)))
      apply steps_bind h35 (u256_val_hasType b0)
      apply steps_jump_hit (ref_local_eval (env_set_self env34 35 _) (u256_val_valid b0)) (u256_val_hasType b0)
      have h37 : (Prim.store (Ref.local 26) (Ref.local 27)).eval args env27 stA2 = (.ok (.scalar .unit), stS2) :=
        prim_store_eval (ref_local_eval (by simp [env27, env35, env34, env33, env28, env29, env26, env_set_ne, env_set_self]) rfl)
          (ref_local_eval (env_set_self env35 27 _) (u256_val_valid b0)) hs2
      apply steps_bind h37 unit_val_hasType
      apply steps_bind (prim_alloc_eval ha3) rfl
      have h40 : (Prim.store (Ref.local 39) (.constant (.scalar (.int false 256 0)))).eval args env39 stA3 =
          (.ok (.scalar .unit), stS3) :=
        prim_store_eval (ref_local_eval (env_set_self env37 39 _) rfl) (ref_const_eval (u256_val_valid 0)) hs3
      apply steps_bind h40 unit_val_hasType
      apply steps_block
      apply steps_loop
      apply steps_trans hloop
      have h88 : (Prim.load (Ref.local 39)).eval args envEnd stEnd = (.ok (u256Val mulRes), stEnd) :=
        prim_load_eval (ref_local_eval hp39End rfl) hloadEnd
      apply steps_bind h88 (u256_val_hasType mulRes)
      apply steps_jump_hit (ref_local_eval (env_set_self envEnd 88 _) (u256_val_valid mulRes)) (u256_val_hasType mulRes)
      let env7 := (envEnd.set 88 (u256Val mulRes)).set 7 (u256Val mulRes)
      have hp3_7 : env7 3 = some outPtr := by
        dsimp only [env7]
        rw [env_set_ne _ _ _ _ (by decide), env_set_ne _ _ _ _ (by decide), hqEnd 3 (by omega)]
        simp [env40, env39, env37, env27, env35, env34, env33, env28, env29, env26, env24,
          env14, env22, env21, env20, env15, env16, env13, env8, env9, env6, env5, env4, env3,
          env_set_ne, env_set_self]
      have h90 : (Prim.store (Ref.local 3) (Ref.local 7)).eval args env7 stEnd = (.ok (.scalar .unit), stFinal) :=
        prim_store_eval (ref_local_eval hp3_7 (ptr_valid_of_hasType ht_out))
          (ref_local_eval (env_set_self _ 7 _) (u256_val_valid mulRes)) hstoreFinal
      apply steps_bind h90 unit_val_hasType
      exact steps_ret_ok (ref_const_eval unit_val_valid)
    obtain ⟨fuel, hrun⟩ := runFuel_of_steps Generated.fn_evm_mulmod args state stFinal (.scalar .unit)
      hacc unit_val_hasType hsteps
    exact ⟨fuel, Memory.cleanup state.nextId stFinal, hrun, hvalClean, hloadClean, hpresClean⟩

end GuillotineEthLib.LoopOps
