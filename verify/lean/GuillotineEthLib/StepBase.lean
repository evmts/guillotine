/-
  GuillotineEthLib.StepBase

  Shared `MemoryCallMachine.Steps` execution combinators, typed array-region
  (`regs[10]`, `stack[1024]`, `ByteArray.Region`) access/update laws, stack
  reclamation (`ResourcePolicy.reuse`) bounds, the complete Fusaka 256-opcode
  partition certificate, and verified call-machine contracts for:
    - `FunctionId.fn_haltError` (id 0)
    - `FunctionId.fn_chargeGas` (id 1)
  inside `GuillotineZean.EvmStep.Generated.functions`.
-/
import GuillotineZean.EvmStep.Generated
import GuillotineZean.MemoryHelpers
import GuillotineEthLib.RefinementSpec
import GuillotineEthLib.WordOps
import GuillotineEthLib.WordOpsClz
import Compiler.ZigAir.MemoryCallMachineContext
import Compiler.ZigAir.MemoryCallMachineProofs
import Compiler.ZigAir.MemoryByteArrayGeometry

namespace GuillotineEthLib.StepBase

open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryCallMachine
open Compiler.ZigAir.Memory.ByteArray
open GuillotineZean.EvmStep
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.WordOpsClz
open EthLib.Base (U256 byteAt)
open EthLib.Execution.Evm

/-! ## Scalar & pointer type/value abbreviations -/

abbrev u8Ty : Ty := .scalar (.int false 8)
abbrev u32Ty : Ty := .scalar (.int false 32)
abbrev u64Ty : Ty := .scalar (.int false 64)
abbrev regsPtrTy : Ty := .pointer true true u64Ty
abbrev stackPtrTy : Ty := .pointer true true u256Ty
abbrev bytePtrTy (w : Bool) : Ty := .pointer w true u8Ty

def u8Val (n : Nat) : Value := .scalar (.int false 8 n)
def u32Val (n : Nat) : Value := .scalar (.int false 32 n)
def u64Val (n : Nat) : Value := .scalar (.int false 64 n)

theorem u8_scalar_valid {n : Nat} (hn : n < 256) : (Scalar.Value.int false 8 n).valid = true :=
  scalar_valid_of_nat (w := 8) hn

theorem u8_val_valid {n : Nat} (hn : n < 256) : (u8Val n).valid = true := by
  simpa [u8Val, Value.valid] using u8_scalar_valid hn

theorem u8_val_hasType {n : Nat} (hn : n < 256) : (u8Val n).hasType u8Ty = true := by
  simpa [u8Val, u8Ty, Value.hasType, Value.type, Scalar.Value.type] using u8_val_valid hn

theorem u32_scalar_valid {n : Nat} (hn : n < 2 ^ 32) : (Scalar.Value.int false 32 n).valid = true :=
  scalar_valid_of_nat (w := 32) hn

theorem u32_val_valid {n : Nat} (hn : n < 2 ^ 32) : (u32Val n).valid = true := by
  simpa [u32Val, Value.valid] using u32_scalar_valid hn

theorem u32_val_hasType {n : Nat} (hn : n < 2 ^ 32) : (u32Val n).hasType u32Ty = true := by
  simpa [u32Val, u32Ty, Value.hasType, Value.type, Scalar.Value.type] using u32_val_valid hn

theorem u64_scalar_valid {n : Nat} (hn : n < 2 ^ 64) : (Scalar.Value.int false 64 n).valid = true :=
  scalar_valid_of_nat (w := 64) hn

theorem u64_val_valid {n : Nat} (hn : n < 2 ^ 64) : (u64Val n).valid = true := by
  simpa [u64Val, Value.valid] using u64_scalar_valid hn

theorem u64_val_hasType {n : Nat} (hn : n < 2 ^ 64) : (u64Val n).hasType u64Ty = true := by
  simpa [u64Val, u64Ty, Value.hasType, Value.type, Scalar.Value.type] using u64_val_valid hn

theorem ptr_val_valid (w m : Bool) (child : Ty) (addr : Address) :
    (Value.pointer (.pointer w m child) addr).valid = true := rfl

theorem ptr_val_hasType (w m : Bool) (child : Ty) (addr : Address) :
    (Value.pointer (.pointer w m child) addr).hasType (.pointer w m child) = true := by
  simp [Value.hasType, Value.type, Value.valid]

/-! ## `MemoryCallMachine.Steps` stepping combinators -/

theorem mc_start {prog : Program} {root : Nat} {fn : Function} {args : List Value}
    {st : State} {policy : ResourcePolicy} {last : Execution}
    (hget : prog[root]? = some fn)
    (hacc : fn.accepts args st = true)
    (hbody : Steps prog (.suspended ⟨⟨fn.returnType, st.nextId, args, ⟨fn.body, fun _ => none, st, []⟩⟩, [], policy⟩) last) :
    Steps prog (start prog root args st policy) last := by
  simpa [start, hget, hacc] using hbody

theorem mc_trans {prog : Program} {a b c : Execution}
    (h1 : Steps prog a b) (h2 : Steps prog b c) : Steps prog a c := by
  induction h1 with
  | refl => exact h2
  | step cfg _ ih => exact .step cfg (ih h2)

theorem mc_bind {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st after : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {id : Nat} {ty : Ty} {prim : MemoryAir.Prim} {next : Code}
    {v : Value} {last : Execution}
    (heval : prim.eval args env st = (.ok v, after))
    (ht : v.hasType ty = true)
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨next, env.set id v, after, frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.bind id ty (.memory prim) next, env, st, frames⟩⟩, callers, policy⟩) last := by
  apply Steps.step
  simpa [MemoryCallMachine.step, Control.Machine.step, localSemantics, MemoryAir.semantics, heval, ht] using htail

theorem mc_call {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st after : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {id : Nat} {ty : Ty} {target : Nat} {refs : List MemoryAir.Ref} {next : Code}
    {cargs : List Value} {v : Value} {last : Execution}
    (hargs : refs.mapM (fun ref => ref.eval env) = .ok cargs)
    (hcallee : Steps prog (start prog target cargs st policy) (.finished (.ok v) after))
    (ht : v.hasType ty = true)
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨next, env.set id v, after, frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.bind id ty (.call target refs) next, env, st, frames⟩⟩, callers, policy⟩) last :=
  mc_trans (Steps.call_returned (config := ⟨⟨retTy, mark, args, ⟨.bind id ty (.call target refs) next, env, st, frames⟩⟩, callers, policy⟩) rfl hargs hcallee ht) htail

theorem mc_block {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {id : Nat} {ty : Ty} {body next : Code} {last : Execution}
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨body, env, st, .block id ty next :: frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.block id ty body next, env, st, frames⟩⟩, callers, policy⟩) last :=
  .step _ htail

theorem mc_loop {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {id : Nat} {body : Code} {last : Execution}
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨body, env, st, .loop id body :: frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.loop rfl id body, env, st, frames⟩⟩, callers, policy⟩) last :=
  .step _ htail

theorem mc_branch_true {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {cond : MemoryAir.Ref} {yes no : Code} {last : Execution}
    (hc : cond.eval env = .ok (.scalar (.bool true)))
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨yes, env, st, frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.branch cond yes no, env, st, frames⟩⟩, callers, policy⟩) last := by
  apply Steps.step
  simpa [MemoryCallMachine.step, Control.Machine.step, localSemantics, MemoryAir.semantics, hc] using htail

theorem mc_branch_false {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {cond : MemoryAir.Ref} {yes no : Code} {last : Execution}
    (hc : cond.eval env = .ok (.scalar (.bool false)))
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨no, env, st, frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.branch cond yes no, env, st, frames⟩⟩, callers, policy⟩) last := by
  apply Steps.step
  simpa [MemoryCallMachine.step, Control.Machine.step, localSemantics, MemoryAir.semantics, hc] using htail

theorem mc_jump_hit {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {id : Nat} {ty : Ty} {ref : MemoryAir.Ref} {next : Code} {v : Value} {last : Execution}
    (hr : ref.eval env = .ok v) (ht : v.hasType ty = true)
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨next, env.set id v, st, frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.jump id ref, env, st, .block id ty next :: frames⟩⟩, callers, policy⟩) last := by
  apply Steps.step
  simpa [MemoryCallMachine.step, Control.Machine.step, Control.Machine.jump,
    localSemantics, MemoryAir.semantics, hr, ht] using htail

theorem mc_jump_miss1 {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {target id1 : Nat} {ty1 ty2 : Ty} {ref : MemoryAir.Ref} {next1 next2 : Code} {v : Value} {last : Execution}
    (hr : ref.eval env = .ok v) (hne1 : target ≠ id1) (ht : v.hasType ty2 = true)
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨next2, env.set target v, st, frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.jump target ref, env, st, .block id1 ty1 next1 :: .block target ty2 next2 :: frames⟩⟩, callers, policy⟩) last := by
  apply Steps.step
  simpa [MemoryCallMachine.step, Control.Machine.step, Control.Machine.jump,
    localSemantics, MemoryAir.semantics, hr, ite_eq_right hne1, ht] using htail

theorem mc_jump_miss2_loop {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {target id1 id2 : Nat} {ty1 ty3 : Ty} {ref : MemoryAir.Ref} {next1 body2 next3 : Code} {v : Value} {last : Execution}
    (hr : ref.eval env = .ok v) (hne1 : target ≠ id1) (hne2 : target ≠ id2) (ht : v.hasType ty3 = true)
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨next3, env.set target v, st, frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.jump target ref, env, st, .block id1 ty1 next1 :: .loop id2 body2 :: .block target ty3 next3 :: frames⟩⟩, callers, policy⟩) last := by
  apply Steps.step
  simpa [MemoryCallMachine.step, Control.Machine.step, Control.Machine.jump,
    localSemantics, MemoryAir.semantics, hr, ite_eq_right hne1, ite_eq_right hne2, ht] using htail

theorem mc_repeat_hit {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {callers : List Caller} {policy : ResourcePolicy}
    {id : Nat} {body : Code} {last : Execution}
    (htail : Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨body, env, st, .loop id body :: frames⟩⟩, callers, policy⟩) last) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.repeat rfl id, env, st, .loop id body :: frames⟩⟩, callers, policy⟩) last := by
  apply Steps.step
  simpa [MemoryCallMachine.step, Control.Machine.step, Control.Machine.backedge,
    localSemantics, MemoryAir.semantics] using htail

theorem mc_ret_top {prog : Program} {retTy : Ty} {mark : Nat} {args : List Value}
    {env : MemoryAir.Env} {st : State} {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
    {policy : ResourcePolicy} {ref : MemoryAir.Ref} {v : Value}
    (hr : ref.eval env = .ok v)
    (ht : v.hasType retTy = true) :
    Steps prog (.suspended ⟨⟨retTy, mark, args, ⟨.ret ref, env, st, frames⟩⟩, [], policy⟩)
      (.finished (.ok v) (policy.cleanup mark st)) := by
  apply Steps.step
  simpa [MemoryCallMachine.step, Control.Machine.step, localSemantics, MemoryAir.semantics,
    MemoryCallMachine.returned, hr, ht] using Steps.refl _

theorem mc_run_of_steps {prog : Program} {root : Nat} {args : List Value} {st after : State}
    {v : Value} {policy : ResourcePolicy}
    (h : Steps prog (start prog root args st policy) (.finished (.ok v) after)) :
    ∃ fuel, MemoryCallMachine.run prog fuel root args st policy = .finished (.ok v) after :=
  (MemoryCallMachine.steps_iff_fuel prog _ _).mp h

/-! ## Prim evaluation helpers -/

theorem prim_cmp_u_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {op : Scalar.Comparison} {l r : Scalar.Ref} {w : Nat} {a b : Int} {res : Bool}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false w a))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false w b))
    (hres : op.eval a b = res) :
    (MemoryAir.Prim.scalar (.comparison op l r)).eval args env st = (.ok (.scalar (.bool res)), st) := by
  apply prim_scalar_eval
  exact scalar_cmp_eval hl hr hres

theorem prim_arith_unchecked_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {op : Scalar.Arithmetic} {l r : Scalar.Ref} {w : Nat} {a b c : Int}
    (hl : l.eval (MemoryAir.scalarEnv env) = .ok (.int false w a))
    (hr : r.eval (MemoryAir.scalarEnv env) = .ok (.int false w b))
    (hval : op.eval a b = c)
    (hlo : 0 ≤ c) (hhi : c < (2 ^ w : Nat)) :
    (MemoryAir.Prim.scalar (.arithmetic op .unchecked l r)).eval args env st =
      (.ok (.scalar (.int false w c)), st) := by
  apply prim_scalar_eval
  have hcontains : (Scalar.Ty.int false w).contains c = true := by
    have hpow : ((2 ^ w : Nat) : Int) = (2 : Int) ^ w := by simp
    unfold Scalar.Ty.contains Scalar.Ty.lower Scalar.Ty.upper
    simp only [Bool.false_eq_true, ↓reduceIte, decide_eq_true_eq]
    exact ⟨hlo, by rw [← hpow]; exact hhi⟩
  have hint : Scalar.integer false w (op.eval a b) .unchecked = .ok (.int false w c) := by
    rw [hval]; simp [Scalar.integer, hcontains]
  exact scalar_arith_eval (op := op) (mode := .unchecked) hl hr hint

theorem prim_cast_unchecked_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {s : Bool} {w m : Nat} {x : Int} {op : Scalar.Ref}
    (hop : op.eval (MemoryAir.scalarEnv env) = .ok (.int s w x))
    (hlo : 0 ≤ x) (hhi : x < (2 ^ m : Nat)) :
    (MemoryAir.Prim.scalar (.cast .unchecked (.int false m) op)).eval args env st =
      (.ok (.scalar (.int false m x)), st) := by
  apply prim_scalar_eval
  have hcontains : (Scalar.Ty.int false m).contains x = true := by
    have hpow : ((2 ^ m : Nat) : Int) = (2 : Int) ^ m := by simp
    unfold Scalar.Ty.contains Scalar.Ty.lower Scalar.Ty.upper
    simp only [Bool.false_eq_true, ↓reduceIte, decide_eq_true_eq]
    exact ⟨hlo, by rw [← hpow]; exact hhi⟩
  simp [Scalar.Prim.eval, hop, Scalar.integer, hcontains, bind, Except.bind]

theorem prim_booleanNot_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : MemoryAir.Ref} {b : Bool}
    (hr : ref.eval env = .ok (.scalar (.bool b))) :
    (MemoryAir.Prim.booleanNot ref).eval args env st = (.ok (.scalar (.bool (!b))), st) := by
  simp [MemoryAir.Prim.eval, MemoryAir.Prim.transition, MemoryAir.booleanNot, hr, bind, Except.bind]

theorem prim_pointerCast_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {target : Ty} {ref : MemoryAir.Ref} {ptr res : Value}
    (hr : ref.eval env = .ok ptr)
    (hc : Memory.pointerCast st target ptr = .ok res) :
    (MemoryAir.Prim.pointerCast target ref).eval args env st = (.ok res, st) := by
  simp [MemoryAir.Prim.eval, MemoryAir.Prim.transition, hr, hc, bind, Except.bind]

theorem prim_elementPointer_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {pRef iRef : MemoryAir.Ref} {ptr res : Value} {idx : Nat}
    (hp : pRef.eval env = .ok ptr)
    (hi : iRef.eval env = .ok (u64Val idx))
    (he : Memory.elementPointer st ptr idx = .ok res) :
    (MemoryAir.Prim.elementPointer pRef iRef).eval args env st = (.ok res, st) := by
  have hnat : iRef.natural env = .ok idx := by
    simp [MemoryAir.Ref.natural, hi, u64Val, bind, Except.bind]
  simp [MemoryAir.Prim.eval, MemoryAir.Prim.transition, hp, hnat, he, bind, Except.bind]

/-! ## Local 8-byte stack slot & `ResourcePolicy.reuse` reclamation laws -/

theorem alloc_word8_ok (st : State) (ty : Ty) (hlayout : ty.layout = some ⟨8, 8⟩)
    (hvalid : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 16 < Memory.addressLimit) :
    ∃ after, Memory.allocate st ty = .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, after) ∧
      after.valid = true ∧
      after.nextId = st.nextId + 1 ∧
      after.nextAddress ≤ st.nextAddress + 16 ∧
      0 < after.nextAddress ∧
      (∀ id, id ≠ st.nextId → after.heap.lookup id = st.heap.lookup id) ∧
      (∃ c, after.heap.lookup st.nextId = some c ∧ c.type = ty ∧ c.writable = true) ∧
      (∀ entry ∈ after.heap, entry.1 < st.nextId → entry ∈ st.heap) := by
  let base := st.nextAddress + (8 - st.nextAddress % 8) % 8
  have hbase_le : base ≤ st.nextAddress + 8 := by dsimp [base]; omega
  have hbase_pos : 0 < base := by dsimp [base]; omega
  have hlimit : ¬(base = 0 ∨ base + 8 ≥ Memory.addressLimit) := by omega
  let cell : Allocation := ⟨base, ty, [], true, true⟩
  let after : State := ⟨(st.nextId, cell) :: st.heap, st.nextId + 1, base + 8⟩
  have halloc : Memory.allocate st ty =
      .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, after) := by
    simp only [Memory.allocate, hvalid, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hlayout]
    change (if base = 0 ∨ base + 8 ≥ Memory.addressLimit then
      (Except.error Fault.outOfMemory : Except Fault (Value × State))
      else .ok (.pointer (.pointer true false ty) ⟨st.nextId, 0⟩, after)) = _
    rw [ite_eq_right hlimit]
  refine ⟨after, halloc, Memory.allocate_preserves_valid st ty _ after halloc, rfl,
    by dsimp [after]; omega, by dsimp [after]; omega, ?_,
    ⟨cell, by simp [after, Heap.lookup_cons], rfl, rfl⟩, ?_⟩
  · intro id hne
    simp [after, Heap.lookup_cons, Ne.symm hne]
  · intro entry hmem hlt
    rcases List.mem_cons.mp hmem with heq | htail
    · subst heq; omega
    · exact htail

theorem store_word8_root_ok (st : State) (id : Nat) (ty : Ty) (v : Value)
    (hlayout : ty.layout = some ⟨8, 8⟩)
    (hvalid : st.valid = true)
    (hv_valid : v.valid = true) (hv_ty : v.type = ty)
    (hv_leaves : v.leaves = [(0, v)])
    (hacc_view : Memory.acceptsView ty 0 ty = true)
    (hleaf : Memory.leafType ty 0 = some ty)
    (hcell : ∃ c, st.heap.lookup id = some c ∧ c.type = ty ∧ c.writable = true) :
    ∃ after, Memory.store st (.pointer (.pointer true false ty) ⟨id, 0⟩) v = .ok after ∧
      after.valid = true ∧
      after.nextId = st.nextId ∧
      after.nextAddress = st.nextAddress ∧
      Memory.load after (.pointer (.pointer true false ty) ⟨id, 0⟩) = .ok v ∧
      Memory.load after (.pointer (.pointer false false ty) ⟨id, 0⟩) = .ok v ∧
      (∀ id', id' ≠ id → after.heap.lookup id' = st.heap.lookup id') ∧
      (∃ c', after.heap.lookup id = some c' ∧ c'.type = ty ∧ c'.writable = true) ∧
      (∀ entry ∈ after.heap, entry.1 ≠ id → entry ∈ st.heap) := by
  obtain ⟨c, hlu, hcty, hcw⟩ := hcell
  have hacc_w : Memory.access st ⟨id, 0⟩ ⟨8, 8⟩ true = .ok c :=
    Memory.root_access st id c ⟨8, 8⟩ true hvalid hlu (by rw [hcty]; exact hlayout) (by decide) (fun _ => hcw)
  have hhas : v.hasType ty = true := by simp [Value.hasType, hv_ty, hv_valid]
  have hwrite : c.cells.write c.type 0 v = .ok (c.cells.set 0 v) := by
    rw [hcty]
    simp [Cells.write, hv_leaves, hv_ty, hv_valid, hacc_view, Memory.leafFits, hleaf]
  let c' : Allocation := { c with cells := c.cells.set 0 v }
  let after : State := { st with heap := st.heap.replace id c' }
  have hst : Memory.store st (.pointer (.pointer true false ty) ⟨id, 0⟩) v = .ok after :=
    Memory.store_of_access st ty ⟨id, 0⟩ ⟨8, 8⟩ c _ v hhas hlayout hacc_w hwrite
  have hval_after := Memory.store_preserves_valid st _ _ after hvalid hst
  have hload_w := Memory.load_after_store st _ _ after hst
  have hlu' : after.heap.lookup id = some c' := Memory.Heap.lookup_replace st.heap id c c' hlu
  have hacc_after_w : Memory.access after ⟨id, 0⟩ ⟨8, 8⟩ true = .ok c' :=
    Memory.root_access after id c' ⟨8, 8⟩ true hval_after hlu' (by dsimp [c']; rw [hcty]; exact hlayout) (by decide) (fun _ => hcw)
  have hacc_after_r : Memory.access after ⟨id, 0⟩ ⟨8, 8⟩ false = .ok c' :=
    Memory.root_access after id c' ⟨8, 8⟩ false hval_after hlu' (by dsimp [c']; rw [hcty]; exact hlayout) (by decide) (by simp)
  have hload_r : Memory.load after (.pointer (.pointer false false ty) ⟨id, 0⟩) = .ok v := by
    simpa [Memory.load, hlayout, hacc_after_w, hacc_after_r] using hload_w
  refine ⟨after, hst, hval_after, rfl, rfl, hload_w, hload_r,
    fun id' hne => heap_lookup_replace_other st.heap id id' c' (Ne.symm hne),
    ⟨c', hlu', hcty, hcw⟩, ?_⟩
  intro entry hmem hne
  have : ∀ (h : Heap), entry ∈ h.replace id c' → entry.1 ≠ id → entry ∈ h := by
    intro h
    induction h with
    | nil => intro hm; cases hm
    | cons hd tl ih =>
      rcases hd with ⟨k, old⟩
      intro hm hne'
      simp only [Heap.replace_cons] at hm
      split at hm
      · rcases List.mem_cons.mp hm with heq | htl
        · subst heq; contradiction
        · exact List.mem_cons_of_mem _ (ih htl hne')
      · rcases List.mem_cons.mp hm with heq | htl
        · subst heq; exact List.mem_cons_self
        · exact List.mem_cons_of_mem _ (ih htl hne')
  exact this st.heap hmem hne

theorem pointerCast_root_const {st : State} {id : Nat} {ty : Ty}
    (hlayout : ty.layout = some ⟨8, 8⟩) (hvalid : st.valid = true)
    (hcell : ∃ c, st.heap.lookup id = some c ∧ c.type = ty) :
    Memory.pointerCast st (.pointer false false ty) (.pointer (.pointer true false ty) ⟨id, 0⟩) =
      .ok (.pointer (.pointer false false ty) ⟨id, 0⟩) := by
  obtain ⟨c, hlu, hcty⟩ := hcell
  have hacc : Memory.access st ⟨id, 0⟩ ⟨8, 8⟩ false = .ok c :=
    Memory.root_access st id c ⟨8, 8⟩ false hvalid hlu (by rw [hcty]; exact hlayout) (by decide) (by simp)
  have hcompat : Memory.pointerCompatible ty ty = true := by
    cases ty <;> simp [Memory.pointerCompatible]
  simp [Memory.pointerCast, hcompat, hlayout, hacc, bind, Except.bind]

/-- A heap retains caller footprint bounds if every surviving allocation (non-stack or `id < mark`)
    lies within `cursor`. -/
def HeapBoundedBy (h : Heap) (mark cursor : Nat) : Prop :=
  ∀ entry ∈ h, (!entry.2.stack || entry.1 < mark) →
    entry.2.base + (entry.2.type.layout.map Layout.bytes).getD 0 ≤ cursor

theorem heapBoundedBy_of_valid (st : State) (hvalid : st.valid = true) :
    HeapBoundedBy st.heap st.nextId st.nextAddress := by
  intro entry hmem _
  simp only [State.valid, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at hvalid
  have hc := hvalid.1.2 entry hmem
  cases hl : entry.2.type.layout with
  | none => simp [hl] at hc
  | some shape =>
    simp only [hl, Bool.and_eq_true, decide_eq_true_eq] at hc
    simpa [hl] using hc.2.1.2

theorem heapBoundedBy_of_alloc {st st' : State} {mark cursor : Nat} {ty : Ty} {ptr : Value}
    (hb : HeapBoundedBy st.heap mark cursor) (hmark : mark ≤ st.nextId)
    (halloc : Memory.allocate st ty = .ok (ptr, st')) :
    HeapBoundedBy st'.heap mark cursor := by
  unfold Memory.allocate at halloc
  split at halloc; · cases halloc
  cases hl : ty.layout with
  | none => simp [hl] at halloc
  | some shape =>
    simp only [hl] at halloc
    split at halloc; · cases halloc
    cases halloc
    intro entry hmem hkeep
    rcases List.mem_cons.mp hmem with heq | htl
    · subst heq
      simp only [Bool.not_true, Bool.false_or, decide_eq_true_eq] at hkeep
      omega
    · exact hb entry htl hkeep

theorem heapBoundedBy_of_store {st st' : State} {mark cursor : Nat} {ptr v : Value}
    (hb : HeapBoundedBy st.heap mark cursor)
    (hst : Memory.store st ptr v = .ok st') :
    HeapBoundedBy st'.heap mark cursor := by
  have hshape := Memory.store_retains_shape st ptr v st' hst
  -- Extract that `st'.heap = st.heap.replace alloc cell'` where `cell'` keeps `base`, `type`, `stack`.
  unfold Memory.store at hst
  cases ptr with
  | pointer pty addr =>
    cases pty with
    | pointer w m child =>
      cases w with
      | false => simp at hst
      | true =>
        dsimp only at hst
        cases hv : v.hasType child with
        | false => simp [hv] at hst
        | true =>
          simp only [hv, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hst
          cases hl : child.layout with
          | none => simp [hl] at hst
          | some shape =>
            simp only [hl, bind, Except.bind] at hst
            cases ha : Memory.access st addr shape true with
            | error e => rw [ha] at hst; cases hst
            | ok c =>
              rw [ha] at hst; dsimp only at hst
              cases hw : Memory.writeCell c addr.offset v with
              | error e => rw [hw] at hst; cases hst
              | ok c' =>
                rw [hw] at hst; cases hst
                have hc'_meta : c'.base = c.base ∧ c'.type = c.type ∧ c'.stack = c.stack := by
                  unfold Memory.writeCell at hw
                  cases hcw : c.cells.write c.type addr.offset v with
                  | error e => rw [hcw] at hw; cases hw
                  | ok cs => rw [hcw] at hw; cases hw; exact ⟨rfl, rfl, rfl⟩
                have hc_mem : (addr.allocation, c) ∈ st.heap := by
                  have hlu : st.heap.lookup addr.allocation = some c := by
                    unfold Memory.access at ha
                    cases hlu' : st.heap.lookup addr.allocation with
                    | none => simp [hlu'] at ha
                    | some c0 =>
                      simp only [hlu'] at ha
                      cases hl0 : c0.type.layout with
                      | none => simp [hl0] at ha
                      | some s0 =>
                        simp only [hl0] at ha
                        split at ha; · cases ha
                        split at ha; · cases ha
                        cases ha; rfl
                  exact Heap.lookup_mem st.heap addr.allocation c hlu
                intro entry hmem hkeep
                have hrec : ∀ (h : Heap), entry ∈ h.replace addr.allocation c' →
                    entry ∈ h ∨ entry = (addr.allocation, c') := by
                  intro h
                  induction h with
                  | nil => intro hm; cases hm
                  | cons hd tl ih =>
                    rcases hd with ⟨k, old⟩
                    intro hm
                    simp only [Heap.replace_cons] at hm
                    split at hm
                    · rcases List.mem_cons.mp hm with heq | htl
                      · exact .inr heq
                      · rcases ih htl with hm' | heq'
                        · exact .inl (List.mem_cons_of_mem _ hm')
                        · exact .inr heq'
                    · rcases List.mem_cons.mp hm with heq | htl
                      · subst heq; exact .inl List.mem_cons_self
                      · rcases ih htl with hm' | heq'
                        · exact .inl (List.mem_cons_of_mem _ hm')
                        · exact .inr heq'
                rcases hrec st.heap hmem with hm | heq
                · exact hb entry hm hkeep
                · subst heq
                  rw [hc'_meta.1, hc'_meta.2.1]
                  exact hb (addr.allocation, c) hc_mem (by simpa [hc'_meta.2.2] using hkeep)
    | _ => simp at hst
  | _ => simp at hst

theorem heapBoundedBy_of_cleanupReusing {st : State} {mark mark2 cursor : Nat}
    (hb : HeapBoundedBy st.heap mark cursor) :
    HeapBoundedBy (Memory.cleanupReusing mark2 st).heap mark cursor := by
  intro entry hmem hkeep
  simp only [Memory.cleanupReusing, Memory.reclaim, Memory.cleanup, List.mem_filter] at hmem
  exact hb entry hmem.1 hkeep

theorem nextId_of_alloc' {st st' : State} {ty : Ty} {ptr : Value}
    (h : Memory.allocate st ty = .ok (ptr, st')) : st'.nextId = st.nextId + 1 := by
  unfold Memory.allocate at h
  split at h; · cases h
  cases hl : ty.layout with
  | none => simp [hl] at h
  | some shape =>
    simp only [hl] at h
    split at h; · cases h
    cases h; rfl

theorem nextId_of_store' {st st' : State} {ptr v : Value}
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

/-- `PreservesHeapBounds st after` states that `after` never shrinks `nextId` and preserves
    `HeapBoundedBy` for every caller watermark `mark ≤ st.nextId` and address cursor `cursor`. -/
def PreservesHeapBounds (st after : State) : Prop :=
  st.nextId ≤ after.nextId ∧
  ∀ mark ≤ st.nextId, ∀ cursor,
    HeapBoundedBy st.heap mark cursor → HeapBoundedBy after.heap mark cursor

theorem preservesHeapBounds_refl (st : State) : PreservesHeapBounds st st :=
  ⟨Nat.le_refl _, fun _ _ _ hb => hb⟩

theorem preservesHeapBounds_trans {s1 s2 s3 : State}
    (h1 : PreservesHeapBounds s1 s2) (h2 : PreservesHeapBounds s2 s3) :
    PreservesHeapBounds s1 s3 :=
  ⟨Nat.le_trans h1.1 h2.1, fun m hm cur hb => h2.2 m (Nat.le_trans hm h1.1) cur (h1.2 m hm cur hb)⟩

theorem preservesHeapBounds_of_alloc {st st' : State} {ty : Ty} {ptr : Value}
    (h : Memory.allocate st ty = .ok (ptr, st')) : PreservesHeapBounds st st' :=
  ⟨by rw [nextId_of_alloc' h]; omega, fun _ hm _ hb => heapBoundedBy_of_alloc hb hm h⟩

theorem preservesHeapBounds_of_store {st st' : State} {ptr v : Value}
    (h : Memory.store st ptr v = .ok st') : PreservesHeapBounds st st' :=
  ⟨by rw [nextId_of_store' h]; exact Nat.le_refl _, fun _ _ _ hb => heapBoundedBy_of_store hb h⟩

theorem preservesHeapBounds_of_cleanupReusing (st : State) (mark : Nat) :
    PreservesHeapBounds st (Memory.cleanupReusing mark st) :=
  ⟨by simp [Memory.cleanupReusing, Memory.reclaim, Memory.cleanup], fun _ _ _ hb => heapBoundedBy_of_cleanupReusing hb⟩

theorem cleanupReusing_nextAddress_le {st : State} {mark cursor : Nat}
    (hb : HeapBoundedBy st.heap mark cursor) :
    (Memory.cleanupReusing mark st).nextAddress ≤ max 8 cursor := by
  apply Heap.highWater_bound _ _ (Nat.le_max_left _ _)
  intro entry hmem
  simp only [Memory.cleanup, List.mem_filter] at hmem
  exact Nat.le_trans (hb entry hmem.1 (by simpa using hmem.2)) (Nat.le_max_right 8 cursor)

theorem cleanupReusing_nextAddress_pos (mark : Nat) (st : State) :
    0 < (Memory.cleanupReusing mark st).nextAddress :=
  Nat.lt_of_lt_of_le (by omega) (Heap.highWater_positive _)

theorem cleanupReusing_lookup_lt (st : State) (mark id : Nat) (hlt : id < mark) :
    (Memory.cleanupReusing mark st).heap.lookup id = st.heap.lookup id :=
  cleanup_state_lookup_lt st mark id hlt

/-! ## Typed array-region helpers for `regs[10]` and `stack[1024]` -/

theorem regs_elementPointer {st : State} {addr : Address} {i : Nat}
    (hvalid : st.valid = true) (hreg : RegsRegion st addr) (hi : i < regCount) :
    Memory.elementPointer st (.pointer regsPtrTy addr) i =
      .ok (.pointer (.pointer true false u64Ty) ⟨addr.allocation, 8 * i⟩) := by
  obtain ⟨hoff, cell, hlu, hty, hwr⟩ := hreg
  have hacc0 : Memory.access st ⟨addr.allocation, 0⟩ ⟨0, 8⟩ false = .ok cell := by
    have := Memory.array_range_access st addr.allocation regCount 0 0 u64Ty ⟨8, 8⟩ cell
      hvalid hlu hty rfl (by decide) (by decide) (by omega) (.inl (by omega)) false (by simp)
    simpa using this
  have hacc_i0 : Memory.access st ⟨addr.allocation, i * 8⟩ ⟨0, 8⟩ false = .ok cell := by
    have := Memory.array_range_access st addr.allocation regCount i 0 u64Ty ⟨8, 8⟩ cell
      hvalid hlu hty rfl (by decide) (by decide) (by omega) (.inl hi) false (by simp)
    simpa using this
  have hacc_i : Memory.access st ⟨addr.allocation, i * 8⟩ ⟨8, 8⟩ false = .ok cell :=
    Memory.array_access st addr.allocation regCount i 8 u64Ty ⟨8, 8⟩ cell
      hvalid hlu hty hwr rfl (by decide) (by decide) hi (by decide) false
  obtain ⟨_, hbasePos, actual, hactual, _, hbounded, hlimit⟩ := Memory.valid_lookup st _ cell hvalid hlu
  have hshape : cell.type.layout = some ⟨regCount * 8, 8⟩ := by simp [hty, Ty.layout, u64Ty, Ty.leafLayout]
  cases Option.some.inj (hactual.symm.trans hshape)
  dsimp only at hbounded
  have hraw : ¬((cell.base : Int) + (0 : Nat) + (8 * i : Nat) < 0 ∨
      (cell.base : Int) + (0 : Nat) + (8 * i : Nat) ≥ Memory.addressLimit) := by omega
  have hlow : ¬((cell.base : Int) + (0 : Nat) + (8 * i : Nat) < (cell.base : Int)) := by omega
  have heq_off : ((cell.base : Int) + (0 : Nat) + (8 * i : Nat)).toNat - cell.base = 8 * i := by omega
  have hmul : i * 8 = 8 * i := Nat.mul_comm i 8
  have haddr : addr = ⟨addr.allocation, 0⟩ := by cases addr; simpa using hoff
  have hcompat : Memory.pointerCompatible u64Ty u64Ty = true := by decide
  rw [haddr]
  have hacc_i0' : Memory.access st ⟨addr.allocation, 8 * i⟩ ⟨0, 8⟩ false = .ok cell := by rwa [hmul] at hacc_i0
  have hacc_i' : Memory.access st ⟨addr.allocation, 8 * i⟩ ⟨8, 8⟩ false = .ok cell := by rwa [hmul] at hacc_i
  simp only [Memory.elementPointer, Memory.offsetPointer, Memory.pointerCast, regsPtrTy, u64Ty,
    Ty.layout, Ty.leafLayout, Nat.reduceEqDiff, Bool.false_eq_true, Bool.not_true, Bool.true_and,
    Bool.false_or, ↓reduceIte, hacc0, hmul, Int.natCast_zero, Int.add_zero,
    ite_eq_right (show ¬((cell.base : Int) + (8 * i : Nat) < 0 ∨ (cell.base : Int) + (8 * i : Nat) ≥ Memory.addressLimit) by omega),
    ite_eq_right (show ¬((cell.base : Int) + (8 * i : Nat) < (cell.base : Int)) by omega),
    (show ((cell.base : Int) + (8 * i : Nat)).toNat - cell.base = 8 * i by omega),
    hacc_i0', hacc_i', hcompat, bind, Except.bind]

theorem regs_store_ok {st : State} {addr : Address} {i v : Nat}
    (hvalid : st.valid = true) (hreg : RegsRegion st addr) (hi : i < regCount) (hv : v < 2 ^ 64) :
    ∃ after, Memory.store st (.pointer (.pointer true false u64Ty) ⟨addr.allocation, 8 * i⟩) (u64Val v) = .ok after ∧
      after.valid = true ∧
      after.nextId = st.nextId ∧
      after.nextAddress = st.nextAddress ∧
      RegsRegion after addr ∧
      Memory.load after (.pointer (.pointer true false u64Ty) ⟨addr.allocation, 8 * i⟩) = .ok (u64Val v) ∧
      (∀ j, j ≠ i →
        Memory.load after (.pointer (.pointer true false u64Ty) ⟨addr.allocation, 8 * j⟩) =
        Memory.load st (.pointer (.pointer true false u64Ty) ⟨addr.allocation, 8 * j⟩)) ∧
      (∀ id', id' ≠ addr.allocation → after.heap.lookup id' = st.heap.lookup id') := by
  obtain ⟨hoff, cell, hlu, hty, hwr⟩ := hreg
  have hacc : Memory.access st ⟨addr.allocation, 8 * i⟩ ⟨8, 8⟩ true = .ok cell := by
    have := Memory.array_access st addr.allocation regCount i 8 u64Ty ⟨8, 8⟩ cell
      hvalid hlu hty hwr rfl (by decide) (by decide) hi (by decide) true
    rwa [Nat.mul_comm] at this
  have hview : Memory.acceptsView cell.type (8 * i) u64Ty = true := by
    simp [hty, Memory.acceptsView, u64Ty, Ty.layout, Ty.leafLayout, hi]
  have hleaf : Memory.leafType cell.type (8 * i) = some u64Ty := by
    simp [hty, Memory.leafType, u64Ty, Ty.layout, Ty.leafLayout, hi]
  have hwrite : cell.cells.write cell.type (8 * i) (u64Val v) = .ok (cell.cells.set (8 * i) (u64Val v)) := by
    have hvv := u64_scalar_valid hv
    simp [Cells.write, u64Val, Value.leaves, Value.type, Scalar.Value.type, hview, Memory.leafFits, hleaf, hvv, bind, Except.bind]
  let cell' : Allocation := { cell with cells := cell.cells.set (8 * i) (u64Val v) }
  let after : State := { st with heap := st.heap.replace addr.allocation cell' }
  have hst : Memory.store st (.pointer (.pointer true false u64Ty) ⟨addr.allocation, 8 * i⟩) (u64Val v) = .ok after :=
    Memory.store_of_access st u64Ty ⟨addr.allocation, 8 * i⟩ ⟨8, 8⟩ cell _ (u64Val v)
      (u64_val_hasType hv) rfl hacc hwrite
  have hval_after := Memory.store_preserves_valid st _ _ after hvalid hst
  refine ⟨after, hst, hval_after, rfl, rfl,
    ⟨hoff, cell', Memory.Heap.lookup_replace st.heap addr.allocation cell cell' hlu, hty, hwr⟩,
    Memory.load_after_store st _ _ after hst, ?_,
    fun id' hne => heap_lookup_replace_other st.heap addr.allocation id' cell' (Ne.symm hne)⟩
  intro j hne
  exact Memory.load_disjoint_after_store st true false u64Ty ⟨addr.allocation, 8 * i⟩ (u64Val v) after
    true false u64Ty (8 * j) hst (by
      intro pos hread entry hmem
      simp only [u64Ty, Ty.readOffsets, List.mem_singleton] at hread
      simp only [u64Val, Value.leaves, List.mem_singleton] at hmem
      subst pos; subst entry; omega)

theorem stack_elementPointer {st : State} {addr : Address} {i : Nat}
    (hvalid : st.valid = true) (hreg : StackRegion st addr) (hi : i < 1024) :
    Memory.elementPointer st (.pointer stackPtrTy addr) i =
      .ok (.pointer (.pointer true false u256Ty) ⟨addr.allocation, 32 * i⟩) := by
  obtain ⟨hoff, cell, hlu, hty, hwr⟩ := hreg
  have hacc0 : Memory.access st ⟨addr.allocation, 0⟩ ⟨0, 16⟩ false = .ok cell := by
    have := Memory.array_range_access st addr.allocation 1024 0 0 u256Ty ⟨32, 16⟩ cell
      hvalid hlu hty rfl (by decide) (by decide) (by omega) (.inl (by omega)) false (by simp)
    simpa using this
  have hacc_i0 : Memory.access st ⟨addr.allocation, i * 32⟩ ⟨0, 16⟩ false = .ok cell := by
    have := Memory.array_range_access st addr.allocation 1024 i 0 u256Ty ⟨32, 16⟩ cell
      hvalid hlu hty rfl (by decide) (by decide) (by omega) (.inl hi) false (by simp)
    simpa using this
  have hacc_i : Memory.access st ⟨addr.allocation, i * 32⟩ ⟨32, 16⟩ false = .ok cell :=
    Memory.array_access st addr.allocation 1024 i 32 u256Ty ⟨32, 16⟩ cell
      hvalid hlu hty hwr rfl (by decide) (by decide) hi (by decide) false
  obtain ⟨_, hbasePos, actual, hactual, _, hbounded, hlimit⟩ := Memory.valid_lookup st _ cell hvalid hlu
  have hshape : cell.type.layout = some ⟨1024 * 32, 16⟩ := by simp [hty, Ty.layout, u256Ty, Ty.leafLayout]
  cases Option.some.inj (hactual.symm.trans hshape)
  dsimp only at hbounded
  have hmul : i * 32 = 32 * i := Nat.mul_comm i 32
  have haddr : addr = ⟨addr.allocation, 0⟩ := by cases addr; simpa using hoff
  have hcompat : Memory.pointerCompatible u256Ty u256Ty = true := by decide
  rw [haddr]
  have hacc_i0' : Memory.access st ⟨addr.allocation, 32 * i⟩ ⟨0, 16⟩ false = .ok cell := by rwa [hmul] at hacc_i0
  have hacc_i' : Memory.access st ⟨addr.allocation, 32 * i⟩ ⟨32, 16⟩ false = .ok cell := by rwa [hmul] at hacc_i
  simp only [Memory.elementPointer, Memory.offsetPointer, Memory.pointerCast, stackPtrTy, u256Ty,
    Ty.layout, Ty.leafLayout, Nat.reduceEqDiff, Bool.false_eq_true, Bool.not_true, Bool.true_and,
    Bool.false_or, ↓reduceIte, hacc0, hmul, Int.natCast_zero, Int.add_zero,
    ite_eq_right (show ¬((cell.base : Int) + (32 * i : Nat) < 0 ∨ (cell.base : Int) + (32 * i : Nat) ≥ Memory.addressLimit) by omega),
    ite_eq_right (show ¬((cell.base : Int) + (32 * i : Nat) < (cell.base : Int)) by omega),
    (show ((cell.base : Int) + (32 * i : Nat)).toNat - cell.base = 32 * i by omega),
    hacc_i0', hacc_i', hcompat, bind, Except.bind]

theorem stack_store_ok {st : State} {addr : Address} {i : Nat} {w : U256}
    (hvalid : st.valid = true) (hreg : StackRegion st addr) (hi : i < 1024) :
    ∃ after, Memory.store st (.pointer (.pointer true false u256Ty) ⟨addr.allocation, 32 * i⟩) (u256Val w) = .ok after ∧
      after.valid = true ∧
      after.nextId = st.nextId ∧
      after.nextAddress = st.nextAddress ∧
      StackRegion after addr ∧
      Memory.load after (.pointer (.pointer true false u256Ty) ⟨addr.allocation, 32 * i⟩) = .ok (u256Val w) ∧
      (∀ j, j ≠ i →
        Memory.load after (.pointer (.pointer true false u256Ty) ⟨addr.allocation, 32 * j⟩) =
        Memory.load st (.pointer (.pointer true false u256Ty) ⟨addr.allocation, 32 * j⟩)) ∧
      (∀ id', id' ≠ addr.allocation → after.heap.lookup id' = st.heap.lookup id') := by
  obtain ⟨hoff, cell, hlu, hty, hwr⟩ := hreg
  have hacc : Memory.access st ⟨addr.allocation, 32 * i⟩ ⟨32, 16⟩ true = .ok cell := by
    have := Memory.array_access st addr.allocation 1024 i 32 u256Ty ⟨32, 16⟩ cell
      hvalid hlu hty hwr rfl (by decide) (by decide) hi (by decide) true
    rwa [Nat.mul_comm] at this
  have hview : Memory.acceptsView cell.type (32 * i) u256Ty = true := by
    simp [hty, Memory.acceptsView, u256Ty, Ty.layout, Ty.leafLayout, hi]
  have hleaf : Memory.leafType cell.type (32 * i) = some u256Ty := by
    simp [hty, Memory.leafType, u256Ty, Ty.layout, Ty.leafLayout, hi]
  have hwrite : cell.cells.write cell.type (32 * i) (u256Val w) = .ok (cell.cells.set (32 * i) (u256Val w)) := by
    have hvv := u256_scalar_valid w
    simp [Cells.write, u256Val, Value.leaves, Value.type, Scalar.Value.type, hview, Memory.leafFits, hleaf, hvv, bind, Except.bind]
  let cell' : Allocation := { cell with cells := cell.cells.set (32 * i) (u256Val w) }
  let after : State := { st with heap := st.heap.replace addr.allocation cell' }
  have hst : Memory.store st (.pointer (.pointer true false u256Ty) ⟨addr.allocation, 32 * i⟩) (u256Val w) = .ok after :=
    Memory.store_of_access st u256Ty ⟨addr.allocation, 32 * i⟩ ⟨32, 16⟩ cell _ (u256Val w)
      (u256_val_hasType w) rfl hacc hwrite
  have hval_after := Memory.store_preserves_valid st _ _ after hvalid hst
  refine ⟨after, hst, hval_after, rfl, rfl,
    ⟨hoff, cell', Memory.Heap.lookup_replace st.heap addr.allocation cell cell' hlu, hty, hwr⟩,
    Memory.load_after_store st _ _ after hst, ?_,
    fun id' hne => heap_lookup_replace_other st.heap addr.allocation id' cell' (Ne.symm hne)⟩
  intro j hne
  exact Memory.load_disjoint_after_store st true false u256Ty ⟨addr.allocation, 32 * i⟩ (u256Val w) after
    true false u256Ty (32 * j) hst (by
      intro pos hread entry hmem
      simp only [u256Ty, Ty.readOffsets, List.mem_singleton] at hread
      simp only [u256Val, Value.leaves, List.mem_singleton] at hmem
      subst pos; subst entry; omega)

theorem regsRegion_of_lookup_eq {st1 st2 : State} {addr : Address}
    (hreg : RegsRegion st1 addr) (hlu : st2.heap.lookup addr.allocation = st1.heap.lookup addr.allocation) :
    RegsRegion st2 addr := by
  obtain ⟨hoff, cell, found, hty, hwr⟩ := hreg
  exact ⟨hoff, cell, hlu.trans found, hty, hwr⟩

theorem stackRegion_of_lookup_eq {st1 st2 : State} {addr : Address}
    (hreg : StackRegion st1 addr) (hlu : st2.heap.lookup addr.allocation = st1.heap.lookup addr.allocation) :
    StackRegion st2 addr := by
  obtain ⟨hoff, cell, found, hty, hwr⟩ := hreg
  exact ⟨hoff, cell, hlu.trans found, hty, hwr⟩

theorem byteRegion_of_lookup_eq {st1 st2 : State} {view : ByteArray.View} {write : Bool}
    (hreg : ByteArray.Region st1 view write)
    (hlu : st2.heap.lookup view.address.allocation = st1.heap.lookup view.address.allocation) :
    ByteArray.Region st2 view write := by
  obtain ⟨layout, cell, found, rest⟩ := hreg
  exact ⟨layout, cell, hlu.trans found, rest⟩

theorem regs_alloc_lt {st : State} {addr : Address} (hvalid : st.valid = true) (hreg : RegsRegion st addr) :
    addr.allocation < st.nextId := by
  obtain ⟨_, cell, found, _, _⟩ := hreg
  exact (Memory.valid_lookup st _ cell hvalid found).1

theorem stack_alloc_lt {st : State} {addr : Address} (hvalid : st.valid = true) (hreg : StackRegion st addr) :
    addr.allocation < st.nextId := by
  obtain ⟨_, cell, found, _, _⟩ := hreg
  exact (Memory.valid_lookup st _ cell hvalid found).1

theorem byteRegion_alloc_lt {st : State} {view : ByteArray.View} {write : Bool}
    (hvalid : st.valid = true) (hreg : ByteArray.Region st view write) :
    view.address.allocation < st.nextId := by
  obtain ⟨_, cell, found, _⟩ := hreg
  exact (Memory.valid_lookup st _ cell hvalid found).1

/-! ## Complete Fusaka/Osaka 256-opcode partition certificate -/

/-- Exact dispatch bucket in `verified_evm.evmStep` for every byte `0x00..0xff`. -/
inductive DispatchBucket where
  | stop | arithBasic | arithExt | cmpBitwise | stack | controlFlow | memory | dataOps | host | invalid
  deriving DecidableEq, Repr

def zigBucket (b : UInt8) : DispatchBucket :=
  let n := b.toNat
  if n == 0x00 then .stop
  else if 0x01 ≤ n ∧ n ≤ 0x07 then .arithBasic
  else if 0x08 ≤ n ∧ n ≤ 0x0b then .arithExt
  else if 0x10 ≤ n ∧ n ≤ 0x1e then .cmpBitwise
  else if n == 0x50 ∨ (0x5f ≤ n ∧ n ≤ 0x9f) then .stack
  else if n == 0x56 ∨ n == 0x57 ∨ n == 0x58 ∨ n == 0x59 ∨ n == 0x5a ∨ n == 0x5b then .controlFlow
  else if n == 0x51 ∨ n == 0x52 ∨ n == 0x53 ∨ n == 0x5e ∨ n == 0xf3 ∨ n == 0xfd then .memory
  else if (0x35 ≤ n ∧ n ≤ 0x39) ∨ n == 0x3d ∨ n == 0x3e then .dataOps
  else if isHostByte b then .host
  else .invalid

def opMatchesBucket (b : UInt8) : Bool :=
  match EthLib.Execution.Evm.Op.ofByte .fusaka b with
  | none => zigBucket b == .invalid
  | some op =>
    match zigBucket b with
    | .stop => op == .stop
    | .arithBasic => op ∈ [Op.add, .mul, .sub, .div, .sdiv, .mod, .smod]
    | .arithExt => op ∈ [Op.addmod, .mulmod, .exp, .signextend]
    | .cmpBitwise => op ∈ [Op.lt, .gt, .slt, .sgt, .eq, .iszero, .and, .or, .xor, .not, .byte, .shl, .shr, .sar, .clz]
    | .stack => match op with | .pop | .push _ | .dup _ | .swap _ => true | _ => false
    | .controlFlow => op ∈ [Op.jump, .jumpi, .pc, .msize, .gas, .jumpdest]
    | .memory => op ∈ [Op.mload, .mstore, .mstore8, .mcopy, .«return», .revert]
    | .dataOps => op ∈ [Op.calldataload, .calldatasize, .calldatacopy, .codesize, .codecopy, .returndatasize, .returndatacopy]
    | .host => isHostByte b
    | .invalid => false

/-- Kernel-checked proof over all 256 byte values (`0x00..0xff`) that `verified_evm.evmStep`
    classifies EVERY Fusaka/Osaka opcode identically to `EthLib.Execution.Evm.Op.ofByte .fusaka`:
    zero missing opcodes, zero extra invalid opcodes, zero misrouted host opcodes. -/
theorem fusaka_opcode_partition : ∀ (i : Fin 256),
    opMatchesBucket (UInt8.ofNat i.val) = true := by
  decide +kernel

/-! ## Verified call-machine contracts for `fn_haltError` (id 0) and `fn_chargeGas` (id 1) -/

theorem call_haltError (st : State) (regsAddr : Address) (status : Nat)
    (hvalid : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 32 < Memory.addressLimit)
    (hregs : RegsRegion st regsAddr) (hstat : status < 256) :
    ∃ after,
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_haltError
          [.pointer regsPtrTy regsAddr, u8Val status] st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      after.valid = true ∧
      0 < after.nextAddress ∧
      after.nextAddress ≤ max 8 st.nextAddress ∧
      RegsRegion after regsAddr ∧
      Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val 0) ∧
      (∀ j, j ≠ regGas →
        Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * j⟩) =
        Memory.load st (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * j⟩)) ∧
      (∀ id < st.nextId, id ≠ regsAddr.allocation → after.heap.lookup id = st.heap.lookup id) := by
  let args : List Value := [.pointer regsPtrTy regsAddr, u8Val status]
  have hacc : Generated.fn_haltError.accepts args st = true := by
    simp [Function.accepts, Generated.fn_haltError, args, hvalid, u8_val_hasType hstat]
  have hregs_lt : regsAddr.allocation < st.nextId := regs_alloc_lt hvalid hregs
  have hb0 := heapBoundedBy_of_valid st hvalid
  obtain ⟨stA, ha, hvA, hnidA, hnaA, hposA, hluA, hcA, _⟩ :=
    alloc_word8_ok st regsPtrTy rfl hvalid hpos (by omega)
  have hbA := heapBoundedBy_of_alloc hb0 (Nat.le_refl _) ha
  obtain ⟨stS, hs, hvS, hnidS, hnaS, _, hlrS, hluS, hcS, _⟩ :=
    store_word8_root_ok stA st.nextId regsPtrTy (.pointer regsPtrTy regsAddr) rfl hvA
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) rfl hcA
  have hbS := heapBoundedBy_of_store hbA hs
  have hcast : Memory.pointerCast stS (.pointer false false regsPtrTy)
      (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩) =
      .ok (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) :=
    pointerCast_root_const rfl hvS (let ⟨c, h1, h2, _⟩ := hcS; ⟨c, h1, h2⟩)
  have hlu_regs_S : stS.heap.lookup regsAddr.allocation = st.heap.lookup regsAddr.allocation :=
    (hluS regsAddr.allocation (by omega)).trans (hluA regsAddr.allocation (by omega))
  have hregs_S : RegsRegion stS regsAddr := regsRegion_of_lookup_eq hregs hlu_regs_S
  have help : Memory.elementPointer stS (.pointer regsPtrTy regsAddr) 2 =
      .ok (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩) :=
    regs_elementPointer hvS hregs_S (by decide)
  obtain ⟨stW, hstW, hvW, hnidW, hnaW, hregsW, hgasW, hotherRegW, hotherAllocW⟩ :=
    regs_store_ok hvS hregs_S (i := regGas) (v := 0) (by decide) (by omega)
  have hbW := heapBoundedBy_of_store hbS hstW
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (.pointer regsPtrTy regsAddr)
  let env1 := env0.set 1 (u8Val status)
  let env2 := env1.set 2 (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩)
  let env3 := env2.set 3 (.scalar .unit)
  let env4 := env3.set 4 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
  let env5 := env4.set 5 (.pointer regsPtrTy regsAddr)
  let env6 := env5.set 6 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩)
  let env7 := env6.set 7 (.scalar .unit)
  have hsteps : Steps Generated.functions
      (start Generated.functions Generated.FunctionId.fn_haltError args st .reuse)
      (.finished (.ok (u8Val status)) (Memory.cleanupReusing st.nextId stW)) := by
    apply mc_start (fn := Generated.fn_haltError) rfl hacc
    dsimp only [Generated.fn_haltError]
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u8_val_hasType hstat)
    apply mc_bind (prim_alloc_eval ha) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env1 2 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env2, env1, env0, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hs) unit_val_hasType
    apply mc_bind (prim_pointerCast_eval (ref_local_eval (by simp [env3, env2, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self env3 4 _) (ptr_val_valid _ _ _ _)) hlrS) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env4 5 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) help) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env5 6 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hstW) unit_val_hasType
    exact mc_ret_top (ref_local_eval (by simp [env7, env6, env5, env4, env3, env2, env1, env_set_ne, env_set_self]) (u8_val_valid hstat)) (u8_val_hasType hstat)
  let after := Memory.cleanupReusing st.nextId stW
  have hlu_regs : after.heap.lookup regsAddr.allocation = stW.heap.lookup regsAddr.allocation :=
    cleanupReusing_lookup_lt stW st.nextId regsAddr.allocation hregs_lt
  refine ⟨after, hsteps, Memory.cleanupReusing_valid stW st.nextId hvW,
    cleanupReusing_nextAddress_pos st.nextId stW, cleanupReusing_nextAddress_le hbW,
    regsRegion_of_lookup_eq hregsW hlu_regs,
    (Memory.load_eq_of_lookup stW after true false u64Ty ⟨regsAddr.allocation, 8 * regGas⟩ hlu_regs).trans hgasW,
    ?_, ?_⟩
  · intro j hne
    rw [Memory.load_eq_of_lookup stW after true false u64Ty ⟨regsAddr.allocation, 8 * j⟩ hlu_regs]
    rw [hotherRegW j hne]
    exact Memory.load_eq_of_lookup st stS true false u64Ty ⟨regsAddr.allocation, 8 * j⟩ hlu_regs_S
  · intro id hid hne
    rw [cleanupReusing_lookup_lt stW st.nextId id hid, hotherAllocW id hne, hluS id (by omega), hluA id (by omega)]

theorem call_chargeGas (st : State) (regsAddr : Address) (gas cost : Nat)
    (hvalid : st.valid = true) (hpos : 0 < st.nextAddress)
    (hroom : st.nextAddress + 32 < Memory.addressLimit)
    (hregs : RegsRegion st regsAddr) (hgas_lt : gas < 2 ^ 64) (hcost_lt : cost < 2 ^ 64)
    (hgas_eq : Memory.load st (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val gas)) :
    let ok := decide (cost ≤ gas)
    let newGas := if cost ≤ gas then gas - cost else 0
    ∃ after,
      Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_chargeGas
          [.pointer regsPtrTy regsAddr, u64Val cost] st .reuse)
        (.finished (.ok (.scalar (.bool ok))) after) ∧
      after.valid = true ∧
      0 < after.nextAddress ∧
      after.nextAddress ≤ max 8 st.nextAddress ∧
      PreservesHeapBounds st after ∧
      RegsRegion after regsAddr ∧
      Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val newGas) ∧
      (∀ j, j ≠ regGas →
        Memory.load after (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * j⟩) =
        Memory.load st (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * j⟩)) ∧
      (∀ id < st.nextId, id ≠ regsAddr.allocation → after.heap.lookup id = st.heap.lookup id) := by
  intro ok newGas
  let args : List Value := [.pointer regsPtrTy regsAddr, u64Val cost]
  have hacc : Generated.fn_chargeGas.accepts args st = true := by
    simp [Function.accepts, Generated.fn_chargeGas, args, hvalid, u64_val_hasType hcost_lt]
  have hregs_lt : regsAddr.allocation < st.nextId := regs_alloc_lt hvalid hregs
  have hb0 := heapBoundedBy_of_valid st hvalid
  obtain ⟨stA, ha, hvA, hnidA, hnaA, hposA, hluA, hcA, _⟩ :=
    alloc_word8_ok st regsPtrTy rfl hvalid hpos (by omega)
  have hbA := heapBoundedBy_of_alloc hb0 (Nat.le_refl _) ha
  obtain ⟨stS, hs, hvS, hnidS, hnaS, _, hlrS, hluS, hcS, _⟩ :=
    store_word8_root_ok stA st.nextId regsPtrTy (.pointer regsPtrTy regsAddr) rfl hvA
      (ptr_val_valid _ _ _ _) rfl rfl (by decide) rfl hcA
  have hbS := heapBoundedBy_of_store hbA hs
  have hcast : Memory.pointerCast stS (.pointer false false regsPtrTy)
      (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩) =
      .ok (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) :=
    pointerCast_root_const rfl hvS (let ⟨c, h1, h2, _⟩ := hcS; ⟨c, h1, h2⟩)
  have hlu_regs_S : stS.heap.lookup regsAddr.allocation = st.heap.lookup regsAddr.allocation :=
    (hluS regsAddr.allocation (by omega)).trans (hluA regsAddr.allocation (by omega))
  have hregs_S : RegsRegion stS regsAddr := regsRegion_of_lookup_eq hregs hlu_regs_S
  have hgas_S : Memory.load stS (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * regGas⟩) = .ok (u64Val gas) :=
    (Memory.load_eq_of_lookup st stS true false u64Ty ⟨regsAddr.allocation, 8 * regGas⟩ hlu_regs_S).trans hgas_eq
  have help : Memory.elementPointer stS (.pointer regsPtrTy regsAddr) 2 =
      .ok (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩) :=
    regs_elementPointer hvS hregs_S (by decide)
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (.pointer regsPtrTy regsAddr)
  let env1 := env0.set 1 (u64Val cost)
  let env2 := env1.set 2 (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩)
  let env3 := env2.set 3 (.scalar .unit)
  let env4 := env3.set 4 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
  let env6 := env4.set 6 (.pointer regsPtrTy regsAddr)
  let env7 := env6.set 7 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩)
  let env8 := env7.set 8 (u64Val gas)
  have he8_1 : env8 1 = some (u64Val cost) := by simp [env8, env7, env6, env4, env3, env2, env1, env_set_ne, env_set_self]
  by_cases hle : cost ≤ gas
  · have hok_t : ok = true := decide_eq_true hle
    have hng : newGas = gas - cost := ite_eq_left hle
    have hlt_f : decide ((gas : Int) < (cost : Int)) = false := decide_eq_false (by omega)
    have hcmp9 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 8) (Scalar.Ref.local 1))).eval args env8 stS =
        (.ok (.scalar (.bool false)), stS) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env7 8 _)) (u64_scalar_valid hgas_lt))
        (scalar_ref_local_eval (scalarEnv_of_env he8_1) (u64_scalar_valid hcost_lt))
        (by simp only [Scalar.Comparison.eval]; exact hlt_f)
    let env9 := env8.set 9 (.scalar (.bool false))
    let env5 := env9.set 5 (.scalar .unit)
    let env16 := env5.set 16 (.pointer regsPtrTy regsAddr)
    let env17 := env16.set 17 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩)
    let env18 := env17.set 18 (u64Val gas)
    have he18_1 : env18 1 = some (u64Val cost) := by
      simp [env18, env17, env16, env5, env9, env8, env7, env6, env4, env3, env2, env1, env_set_ne, env_set_self]
    have hsub19 : (MemoryAir.Prim.scalar (.arithmetic .sub .unchecked (Scalar.Ref.local 18) (Scalar.Ref.local 1))).eval args env18 stS =
        (.ok (u64Val (gas - cost)), stS) :=
      prim_arith_unchecked_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env17 18 _)) (u64_scalar_valid hgas_lt))
        (scalar_ref_local_eval (scalarEnv_of_env he18_1) (u64_scalar_valid hcost_lt))
        (by simp only [Scalar.Arithmetic.eval]; omega) (by omega) (by omega)
    obtain ⟨stW, hstW, hvW, hnidW, _, hregsW, hgasW, hotherRegW, hotherAllocW⟩ :=
      regs_store_ok hvS hregs_S (i := regGas) (v := gas - cost) (by decide) (by omega)
    have hbW := heapBoundedBy_of_store hbS hstW
    let env19 := env18.set 19 (u64Val (gas - cost))
    have hsteps : Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_chargeGas args st .reuse)
        (.finished (.ok (.scalar (.bool true))) (Memory.cleanupReusing st.nextId stW)) := by
      apply mc_start (fn := Generated.fn_chargeGas) rfl hacc
      dsimp only [Generated.fn_chargeGas]
      apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u64_val_hasType hcost_lt)
      apply mc_bind (prim_alloc_eval ha) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env1 2 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env2, env1, env0, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hs) unit_val_hasType
      apply mc_bind (prim_pointerCast_eval (ref_local_eval (by simp [env3, env2, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast) (ptr_val_hasType _ _ _ _)
      apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self env3 4 _) (ptr_val_valid _ _ _ _)) hlrS) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env4 6 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) help) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self env6 7 _) (ptr_val_valid _ _ _ _)) hgas_S) (u64_val_hasType hgas_lt)
      apply mc_bind hcmp9 (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self env8 9 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env5, env9, env8, env7, env6, env4, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlrS) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env5 16 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) help) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self env16 17 _) (ptr_val_valid _ _ _ _)) hgas_S) (u64_val_hasType hgas_lt)
      apply mc_bind hsub19 (u64_val_hasType (by omega))
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env19, env18, env17, env_set_ne, env_set_self, regGas]) (ptr_val_valid _ _ _ _))
        (ref_local_eval (env_set_self env18 19 _) (u64_val_valid (by omega))) hstW) unit_val_hasType
      exact mc_ret_top (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
    let after := Memory.cleanupReusing st.nextId stW
    have hlu_regs : after.heap.lookup regsAddr.allocation = stW.heap.lookup regsAddr.allocation :=
      cleanupReusing_lookup_lt stW st.nextId regsAddr.allocation hregs_lt
    refine ⟨after, by rw [hok_t]; exact hsteps, Memory.cleanupReusing_valid stW st.nextId hvW,
      cleanupReusing_nextAddress_pos st.nextId stW, cleanupReusing_nextAddress_le hbW,
      preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha)
        (preservesHeapBounds_trans (preservesHeapBounds_of_store hs)
          (preservesHeapBounds_trans (preservesHeapBounds_of_store hstW)
            (preservesHeapBounds_of_cleanupReusing stW st.nextId))),
      regsRegion_of_lookup_eq hregsW hlu_regs,
      by rw [hng]; exact (Memory.load_eq_of_lookup stW after true false u64Ty ⟨regsAddr.allocation, 8 * regGas⟩ hlu_regs).trans hgasW,
      ?_, ?_⟩
    · intro j hne
      rw [Memory.load_eq_of_lookup stW after true false u64Ty ⟨regsAddr.allocation, 8 * j⟩ hlu_regs,
        hotherRegW j hne]
      exact Memory.load_eq_of_lookup st stS true false u64Ty ⟨regsAddr.allocation, 8 * j⟩ hlu_regs_S
    · intro id hid hne
      rw [cleanupReusing_lookup_lt stW st.nextId id hid, hotherAllocW id hne, hluS id (by omega), hluA id (by omega)]
  · have hok_f : ok = false := decide_eq_false hle
    have hng : newGas = 0 := ite_eq_right hle
    have hlt_t : decide ((gas : Int) < (cost : Int)) = true := by simp only [decide_eq_true_eq]; omega
    have hcmp9 : (MemoryAir.Prim.scalar (.comparison .lt (Scalar.Ref.local 8) (Scalar.Ref.local 1))).eval args env8 stS =
        (.ok (.scalar (.bool true)), stS) :=
      prim_cmp_u_eval
        (scalar_ref_local_eval (scalarEnv_of_env (env_set_self env7 8 _)) (u64_scalar_valid hgas_lt))
        (scalar_ref_local_eval (scalarEnv_of_env he8_1) (u64_scalar_valid hcost_lt))
        (by simp only [Scalar.Comparison.eval]; exact hlt_t)
    let env9 := env8.set 9 (.scalar (.bool true))
    let env10 := env9.set 10 (.pointer regsPtrTy regsAddr)
    let env11 := env10.set 11 (.pointer (.pointer true false u64Ty) ⟨regsAddr.allocation, 8 * 2⟩)
    obtain ⟨stW, hstW, hvW, hnidW, _, hregsW, hgasW, hotherRegW, hotherAllocW⟩ :=
      regs_store_ok hvS hregs_S (i := regGas) (v := 0) (by decide) (by omega)
    have hbW := heapBoundedBy_of_store hbS hstW
    have hsteps : Steps Generated.functions
        (start Generated.functions Generated.FunctionId.fn_chargeGas args st .reuse)
        (.finished (.ok (.scalar (.bool false))) (Memory.cleanupReusing st.nextId stW)) := by
      apply mc_start (fn := Generated.fn_chargeGas) rfl hacc
      dsimp only [Generated.fn_chargeGas]
      apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (u64_val_hasType hcost_lt)
      apply mc_bind (prim_alloc_eval ha) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env1 2 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env2, env1, env0, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hs) unit_val_hasType
      apply mc_bind (prim_pointerCast_eval (ref_local_eval (by simp [env3, env2, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hcast) (ptr_val_hasType _ _ _ _)
      apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self env3 4 _) (ptr_val_valid _ _ _ _)) hlrS) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env4 6 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) help) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self env6 7 _) (ptr_val_valid _ _ _ _)) hgas_S) (u64_val_hasType hgas_lt)
      apply mc_bind hcmp9 (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self env8 9 _) (bool_val_valid true))
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env9, env8, env7, env6, env4, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlrS) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self env9 10 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by omega : 2 < 2 ^ 64))) help) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_store_eval (ref_local_eval (env_set_self env10 11 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by omega : 0 < 2 ^ 64))) hstW) unit_val_hasType
      exact mc_ret_top (ref_const_eval (bool_val_valid false)) (bool_val_hasType false)
    let after := Memory.cleanupReusing st.nextId stW
    have hlu_regs : after.heap.lookup regsAddr.allocation = stW.heap.lookup regsAddr.allocation :=
      cleanupReusing_lookup_lt stW st.nextId regsAddr.allocation hregs_lt
    refine ⟨after, by rw [hok_f]; exact hsteps, Memory.cleanupReusing_valid stW st.nextId hvW,
      cleanupReusing_nextAddress_pos st.nextId stW, cleanupReusing_nextAddress_le hbW,
      preservesHeapBounds_trans (preservesHeapBounds_of_alloc ha)
        (preservesHeapBounds_trans (preservesHeapBounds_of_store hs)
          (preservesHeapBounds_trans (preservesHeapBounds_of_store hstW)
            (preservesHeapBounds_of_cleanupReusing stW st.nextId))),
      regsRegion_of_lookup_eq hregsW hlu_regs,
      by rw [hng]; exact (Memory.load_eq_of_lookup stW after true false u64Ty ⟨regsAddr.allocation, 8 * regGas⟩ hlu_regs).trans hgasW,
      ?_, ?_⟩
    · intro j hne
      rw [Memory.load_eq_of_lookup stW after true false u64Ty ⟨regsAddr.allocation, 8 * j⟩ hlu_regs,
        hotherRegW j hne]
      exact Memory.load_eq_of_lookup st stS true false u64Ty ⟨regsAddr.allocation, 8 * j⟩ hlu_regs_S
    · intro id hid hne
      rw [cleanupReusing_lookup_lt stW st.nextId id hid, hotherAllocW id hne, hluS id (by omega), hluA id (by omega)]

end GuillotineEthLib.StepBase
