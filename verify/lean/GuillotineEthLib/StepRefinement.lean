import GuillotineEthLib.StepCmpBitwise
import GuillotineEthLib.StepDataOps

/-!
# Top-Level EVM Step & Run Refinement (`fn_evmStep`, `fn_evm_step`, `fn_evmRun`, `fn_evm_run`)

Completes the direct Zean-lifted Zig 0.17.1 → `EthLib.Execution.Evm.step .fusaka`
refinement across all 28 functions of `GuillotineZean.EvmStep.Generated`:

- `FunctionId.fn_evmStep` (id 24): full single-step Fusaka/Osaka EVM dispatcher
  (`STOP`, out-of-bounds implicit `STOP`, all 7 opcode-family dispatchers covering
  every non-host Fusaka opcode, exact host-opcode boundary `statusHostOp`, and
  exact invalid-opcode halt `statusInvalidOpcode`).
- `FunctionId.fn_evm_step` (id 25): C-ABI / Zean entry wrapper
  (`zig_evm_step_refines_ethlib` and fuel-indexed `zig_evm_step_run_refines_ethlib`).
- `FunctionId.fn_evmRun` (id 26): multi-step execution loop, proved terminating and
  refining `EthLibRunRel` via `EthLib.Execution.Evm.step_decreases` strong induction
  on `EthLib.Execution.Evm.measure`.
- `FunctionId.fn_evm_run` (id 27): C-ABI / Zean entry wrapper
  (`zig_evm_run_refines_ethlib` and fuel-indexed `zig_evm_run_fuel_refines_ethlib`).

Zero `sorry`, zero custom axioms.
-/

namespace GuillotineEthLib.StepRefinement

open Compiler.ZigAir
open Compiler.ZigAir.Memory
open Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.EvmStep
open GuillotineZean.EvmStep.Generated
open GuillotineZean.MemoryHelpers
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepArithCmp
open GuillotineEthLib.StepCmpBitwise
open GuillotineEthLib.StepStackCtrl
open GuillotineEthLib.StepStack
open GuillotineEthLib.StepCtrl
open GuillotineEthLib.StepMemHelpers
open GuillotineEthLib.StepMemData
open GuillotineEthLib.StepDataOps
open EthLib.Base (U256 byteAt)
open EthLib.Execution.Evm

/-! ## Multi-step EthLib relation -/

/-- Zero or more non-halting in-kernel `EthLib.Execution.Evm.step .fusaka` transitions.
    Each step explicitly records that the frame is running and the opcode at `e.pc` is
    not a host opcode, enabling direct composition with `EthLib.Execution.Evm.runFrame`
    and `MemCapAnalysis.inKernel_step_preserves_hostFields`. -/
inductive EthLibRunRel : Evm .fusaka Nat → Evm .fusaka Nat → Prop where
  | refl (e : Evm .fusaka Nat) : EthLibRunRel e e
  | step {e e1 e2 : Evm .fusaka Nat} :
      e.running = true →
      (e.pc < e.code.size → isHostByte (byteAt e.code e.pc) = false) →
      EthLib.Execution.Evm.step .fusaka e = .ok (.next e1) →
      EthLibRunRel e1 e2 →
      EthLibRunRel e e2

private theorem status_host_iff_of_not_host {s s' : State} {b : FrameBuffers} {status : Nat}
    {e : Evm .fusaka Nat} {hr : Nat}
    (hout : StepOutcomeRel s s' b status e hr)
    (hnh : e.pc < e.code.size → isHostByte (byteAt e.code e.pc) = false) :
    status = statusHostOp ↔ e.pc < e.code.size ∧ isHostByte (byteAt e.code e.pc) = true := by
  constructor
  · intro hst
    subst hst
    simp only [StepOutcomeRel, statusHostOp, statusRunning, statusStop, statusRet, statusRevert,
      show (10 : Nat) ≠ 0 by decide, show (10 : Nat) ≠ 1 by decide,
      show (10 : Nat) ≠ 2 by decide, show (10 : Nat) ≠ 3 by decide, ↓reduceIte] at hout
    exact ⟨hout.1, hout.2.1⟩
  · intro ⟨hpc, hhost⟩
    have := hnh hpc
    rw [hhost] at this
    cases this

private theorem isHostByte_false_of_inKernel {op : Nat} (hop : op < 256)
    (hin : op = 0 ∨ (1 ≤ op ∧ op ≤ 7) ∨ (8 ≤ op ∧ op ≤ 11) ∨ (16 ≤ op ∧ op ≤ 30) ∨
      op = 80 ∨ (95 ≤ op ∧ op ≤ 159) ∨ (86 ≤ op ∧ op ≤ 91) ∨
      (op = 81 ∨ op = 82 ∨ op = 83 ∨ op = 94 ∨ op = 243 ∨ op = 253) ∨
      ((53 ≤ op ∧ op ≤ 57) ∨ op = 61 ∨ op = 62)) :
    isHostByte (UInt8.ofNat op) = false := by
  have hdec : (List.finRange 256).all (fun i =>
      let n := i.val
      let inK := decide (n = 0 ∨ (1 ≤ n ∧ n ≤ 7) ∨ (8 ≤ n ∧ n ≤ 11) ∨ (16 ≤ n ∧ n ≤ 30) ∨
        n = 80 ∨ (95 ≤ n ∧ n ≤ 159) ∨ (86 ≤ n ∧ n ≤ 91) ∨
        (n = 81 ∨ n = 82 ∨ n = 83 ∨ n = 94 ∨ n = 243 ∨ n = 253) ∨
        ((53 ≤ n ∧ n ≤ 57) ∨ n = 61 ∨ n = 62))
      !inK || !isHostByte (UInt8.ofNat n)) = true := by
    decide +kernel
  have h1 := List.all_eq_true.mp hdec ⟨op, hop⟩ (List.mem_finRange _)
  simpa [hin] using h1

/-! ## Shared evaluation, host-range, and EthLib step helpers -/

private theorem mapM_eval7 {env : MemoryAir.Env} {r0 r1 r2 r3 r4 r5 r6 : MemoryAir.Ref}
    {v0 v1 v2 v3 v4 v5 v6 : Value}
    (h0 : r0.eval env = .ok v0) (h1 : r1.eval env = .ok v1)
    (h2 : r2.eval env = .ok v2) (h3 : r3.eval env = .ok v3)
    (h4 : r4.eval env = .ok v4) (h5 : r5.eval env = .ok v5)
    (h6 : r6.eval env = .ok v6) :
    [r0, r1, r2, r3, r4, r5, r6].mapM (fun ref => ref.eval env) =
      .ok [v0, v1, v2, v3, v4, v5, v6] := by
  simp [List.mapM, List.mapM.loop, h0, h1, h2, h3, h4, h5, h6, bind, Except.bind, pure, Except.pure]

private theorem prim_inRanges_u8_eval {args : List Value} {env : MemoryAir.Env} {st : State}
    {ref : Scalar.Ref} {op : Nat} {ranges : List (Int × Int)} {b : Bool}
    (href : ref.eval (MemoryAir.scalarEnv env) = .ok (.int false 8 op))
    (hb : (ranges.any fun (lo, hi) => lo ≤ (op : Int) && (op : Int) ≤ hi) = b) :
    (MemoryAir.Prim.scalar (.inRanges ref ranges)).eval args env st =
      (.ok (.scalar (.bool b)), st) := by
  apply prim_scalar_eval
  simp [Scalar.Prim.eval, href, hb, bind, Except.bind]

private def hostRange1 : List (Int × Int) :=
  [(32, 32), (63, 63), (48, 52), (58, 60), (64, 74)]

private def hostRange2 : List (Int × Int) :=
  [(84, 84), (85, 85), (92, 92), (93, 93), (160, 164)]

private def hostRange3 : List (Int × Int) :=
  [(240, 240), (241, 241), (242, 242), (244, 244), (245, 245), (250, 250), (255, 255)]

private def inRangeList (ranges : List (Int × Int)) (op : Nat) : Bool :=
  ranges.any fun (lo, hi) => lo ≤ (op : Int) && (op : Int) ≤ hi

private theorem host_ranges_eq_isHostByte : ∀ (i : Fin 256),
    (inRangeList hostRange1 i.val || inRangeList hostRange2 i.val || inRangeList hostRange3 i.val) =
      isHostByte (UInt8.ofNat i.val) := by
  decide +kernel

private theorem op_ofByte_none_of_invalid (op : Nat) (hop : op < 256)
    (h0 : op ≠ 0)
    (h1 : ¬(1 ≤ op ∧ op ≤ 7))
    (h2 : ¬(8 ≤ op ∧ op ≤ 11))
    (h3 : ¬(16 ≤ op ∧ op ≤ 30))
    (h4 : ¬(op = 80 ∨ (95 ≤ op ∧ op ≤ 159)))
    (h5 : ¬(86 ≤ op ∧ op ≤ 91))
    (h6 : ¬(op = 81 ∨ op = 82 ∨ op = 83 ∨ op = 94 ∨ op = 243 ∨ op = 253))
    (h7 : ¬((53 ≤ op ∧ op ≤ 57) ∨ op = 61 ∨ op = 62))
    (h8 : isHostByte (UInt8.ofNat op) = false) :
    EthLib.Execution.Evm.Op.ofByte .fusaka (UInt8.ofNat op) = none := by
  have hpart := fusaka_opcode_partition ⟨op, hop⟩
  have htoNat : (UInt8.ofNat op).toNat = op := by
    simp [UInt8.toNat_ofNat, Nat.mod_eq_of_lt hop]
  have hzb : zigBucket (UInt8.ofNat op) = .invalid := by
    unfold zigBucket
    rw [htoNat]
    have c0 : (op == 0) = false := beq_false_of_ne h0
    have c4 : ¬(op == 80 ∨ (95 ≤ op ∧ op ≤ 159)) := by
      intro hc; rcases hc with hc | hc
      · exact h4 (.inl (by simpa using hc))
      · exact h4 (.inr hc)
    have c5 : ¬(op == 86 ∨ op == 87 ∨ op == 88 ∨ op == 89 ∨ op == 90 ∨ op == 91) := by
      intro hc; apply h5
      rcases hc with hc | hc | hc | hc | hc | hc <;> simp at hc <;> omega
    have c6 : ¬(op == 81 ∨ op == 82 ∨ op == 83 ∨ op == 94 ∨ op == 243 ∨ op == 253) := by
      intro hc; apply h6
      rcases hc with hc | hc | hc | hc | hc | hc <;> simp at hc <;> omega
    have c7 : ¬((53 ≤ op ∧ op ≤ 57) ∨ op == 61 ∨ op == 62) := by
      intro hc; apply h7
      rcases hc with hc | hc | hc
      · exact .inl hc
      · exact .inr (.inl (by simpa using hc))
      · exact .inr (.inr (by simpa using hc))
    simp only [c0, Bool.false_eq_true, ↓reduceIte, h1, h2, h3, c4, c5, c6, c7, h8]
  unfold opMatchesBucket at hpart
  cases hob : EthLib.Execution.Evm.Op.ofByte .fusaka (UInt8.ofNat op) with
  | none => rfl
  | some _ => simp [hob, hzb] at hpart

private theorem ethlib_step_stop_oob (e : Evm .fusaka Nat) (hge : e.code.size ≤ e.pc) :
    EthLib.Execution.Evm.step .fusaka e = .ok (.next (EthLib.Execution.Evm.advance { e with running := false })) := by
  have hnot : ¬ e.pc < e.code.size := by omega
  simp [EthLib.Execution.Evm.step, hnot, EthLib.Execution.Evm.stopStep, Functor.map, Except.map]

private theorem ethlib_step_stop_zero (e : Evm .fusaka Nat)
    (hpc : e.pc < e.code.size) (h0 : (byteAt e.code e.pc).toNat = 0) :
    EthLib.Execution.Evm.step .fusaka e = .ok (.next (EthLib.Execution.Evm.advance { e with running := false })) := by
  have hba : byteAt e.code e.pc = e.code[e.pc] := by simp [byteAt, hpc]
  rw [hba] at h0
  have hbyte : e.code[e.pc] = 0 := UInt8.ofNat_toNat.symm.trans (by rw [h0]; rfl)
  have hop : EthLib.Execution.Evm.Op.ofByte .fusaka (e.code[e.pc]) = some .stop := by
    rw [hbyte]; rfl
  simp [EthLib.Execution.Evm.step, hpc, hop, EthLib.Execution.Evm.instruction,
    EthLib.Execution.Evm.stackOnlyStep, EthLib.Execution.Evm.controlFlowStep,
    EthLib.Execution.Evm.stopStep, Functor.map, Except.map]

private theorem ethlib_step_invalid (e : Evm .fusaka Nat)
    (hpc : e.pc < e.code.size) (hnone : EthLib.Execution.Evm.Op.ofByte .fusaka (byteAt e.code e.pc) = none) :
    EthLib.Execution.Evm.step .fusaka e = .error (.invalidOpcode (byteAt e.code e.pc)) := by
  have hba : byteAt e.code e.pc = e.code[e.pc] := by simp [byteAt, hpc]
  rw [hba] at hnone ⊢
  simp [EthLib.Execution.Evm.step, hpc, hnone, throw, throwThe, MonadExceptOf.throw]

private theorem evmStep_accepts (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    fn_evmStep.accepts (stepArgs b) st = true := by
  simp [fn_evmStep, Function.accepts, stepArgs, List.all,
    Value.hasType, Value.type, Value.valid, hrel.stateValid]

private theorem evm_step_accepts (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    fn_evm_step.accepts (stepArgs b) st = true := by
  simp [fn_evm_step, Function.accepts, stepArgs, List.all,
    Value.hasType, Value.type, Value.valid, hrel.stateValid]

private theorem evmRun_accepts (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    fn_evmRun.accepts (stepArgs b) st = true := by
  simp [fn_evmRun, Function.accepts, stepArgs, List.all,
    Value.hasType, Value.type, Value.valid, hrel.stateValid]

private theorem evm_run_accepts (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    fn_evm_run.accepts (stepArgs b) st = true := by
  simp [fn_evm_run, Function.accepts, stepArgs, List.all,
    Value.hasType, Value.type, Value.valid, hrel.stateValid]

private def dropCode : Nat → Code → Code
  | 0, c => c
  | n + 1, .bind _ _ _ next => dropCode n next
  | n + 1, .block _ _ _ next => dropCode n next
  | _, c => c

/-! ## Generic `cleanupReusing` / `reclaim` heap-bound preservation for `fn_evmRun` -/

private def HeapTagged (mark topMark : Nat) (st : State) : Prop :=
  ∀ entry ∈ st.heap, entry.1 < mark ∨ (topMark ≤ entry.1 ∧ entry.2.stack = true)

private theorem heapTagged_of_replace {mark topMark : Nat} {st : State} {target : Nat}
    {cell cell' : Allocation}
    (htag : HeapTagged mark topMark st)
    (hmem : (target, cell) ∈ st.heap)
    (hstack : cell'.stack = cell.stack) :
    HeapTagged mark topMark { st with heap := st.heap.replace target cell' } := by
  intro entry hE
  rcases List.mem_map.mp hE with ⟨item, hitem, heq⟩
  by_cases h1 : item.1 = target
  · rw [ite_eq_left h1] at heq; subst heq
    rcases htag (target, cell) hmem with hlt | ⟨hge, hs⟩
    · exact .inl hlt
    · exact .inr ⟨hge, hstack.trans hs⟩
  · rw [ite_eq_right h1] at heq; subst heq
    exact htag item hitem

private theorem heapTagged_of_alloc {mark topMark : Nat} {st st' : State} {ty : Ty} {v : Value}
    (hge : topMark ≤ st.nextId) (htag : HeapTagged mark topMark st)
    (ha : Memory.allocate st ty = .ok (v, st')) :
    topMark ≤ st'.nextId ∧ HeapTagged mark topMark st' := by
  unfold Memory.allocate at ha
  cases hv : st.valid
  · simp [hv] at ha
  · simp only [hv, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at ha
    cases hl : ty.layout with
    | none => simp [hl] at ha
    | some shape =>
      simp only [hl] at ha
      split at ha
      · cases ha
      · cases ha
        refine ⟨by dsimp only; omega, fun entry hE => ?_⟩
        rcases List.mem_cons.mp hE with rfl | htail
        · exact .inr ⟨hge, rfl⟩
        · exact htag entry htail

private theorem heapTagged_of_store {mark topMark : Nat} {st st' : State} {p v : Value}
    (htag : HeapTagged mark topMark st) (hs : Memory.store st p v = .ok st') :
    st'.nextId = st.nextId ∧ HeapTagged mark topMark st' := by
  unfold Memory.store at hs
  cases p with
  | pointer pty addr =>
    cases pty with
    | pointer w m child =>
      dsimp only [bind, Except.bind] at hs
      cases hw : w <;> simp only [hw, Bool.not_true, Bool.not_false, ↓reduceIte] at hs
      · cases hs
      · by_cases hvt : v.hasType child
        · simp only [hvt, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hs
          cases hl : child.layout with
          | none => simp [hl] at hs
          | some shape =>
            simp only [hl] at hs
            cases hacc : Memory.access st addr shape true with
            | error _ => rw [hacc] at hs; cases hs
            | ok cell =>
              rw [hacc] at hs; dsimp only at hs
              cases hwc : Memory.writeCell cell addr.offset v with
              | error _ => rw [hwc] at hs; cases hs
              | ok after =>
                rw [hwc] at hs; dsimp only at hs; cases hs
                have hmem : (addr.allocation, cell) ∈ st.heap := by
                  unfold Memory.access at hacc
                  cases hlu : st.heap.lookup addr.allocation with
                  | none => simp [hlu] at hacc
                  | some c0 =>
                    simp only [hlu] at hacc
                    cases hl0 : c0.type.layout with
                    | none => simp [hl0] at hacc
                    | some s0 =>
                      simp only [hl0] at hacc
                      split at hacc; · cases hacc
                      split at hacc; · cases hacc
                      cases hacc; exact Heap.lookup_mem st.heap addr.allocation cell hlu
                have hstack : after.stack = cell.stack := by
                  unfold Memory.writeCell at hwc
                  dsimp only [bind, Except.bind] at hwc
                  cases hwr : cell.cells.write cell.type addr.offset v with
                  | error _ => rw [hwr] at hwc; cases hwc
                  | ok cs => rw [hwr] at hwc; cases hwc; rfl
                exact ⟨rfl, heapTagged_of_replace htag hmem hstack⟩
        · simp only [hvt, Bool.not_false, ↓reduceIte] at hs; cases hs
    | _ => simp at hs
  | _ => simp at hs

private theorem heapTagged_of_invalidate {mark topMark : Nat} {st st' : State} {w : Bool}
    {child : Ty} {addr : Address} (htag : HeapTagged mark topMark st)
    (hinv : Memory.invalidate st w child addr = .ok st') :
    st'.nextId = st.nextId ∧ HeapTagged mark topMark st' := by
  unfold Memory.invalidate at hinv
  split at hinv
  · cases hinv
  · cases hlay : child.layout with
    | none => simp only [hlay] at hinv; cases hinv
    | some lay =>
      simp only [hlay] at hinv
      cases hacc : Memory.access st addr lay true <;> rw [hacc] at hinv <;> dsimp only [bind, Except.bind] at hinv
      · cases hinv
      · split at hinv
        · cases hinv
        · cases hinv
          rename_i cell _
          have hmem : (addr.allocation, cell) ∈ st.heap := by
            unfold Memory.access at hacc
            cases hlu : st.heap.lookup addr.allocation with
            | none => simp [hlu] at hacc
            | some c0 =>
              simp only [hlu] at hacc
              cases hl0 : c0.type.layout with
              | none => simp [hl0] at hacc
              | some s0 =>
                simp only [hl0] at hacc
                split at hacc; · cases hacc
                split at hacc; · cases hacc
                cases hacc; exact Heap.lookup_mem st.heap addr.allocation cell hlu
          exact ⟨rfl, heapTagged_of_replace htag hmem rfl⟩

private theorem prim_eval_preserves_heapTagged {mark topMark : Nat} (prim : MemoryAir.Prim)
    (args : List Value) (env : MemoryAir.Env) (st : State)
    (hge : topMark ≤ st.nextId) (htag : HeapTagged mark topMark st) :
    topMark ≤ (prim.eval args env st).2.nextId ∧ HeapTagged mark topMark (prim.eval args env st).2 := by
  let P : State → Prop := fun s => topMark ≤ s.nextId ∧ HeapTagged mark topMark s
  have hcopyByte : ∀ {before after : State} {src tgt : Address} {idx : Nat},
      P before → Memory.ByteRange.copyByte before src tgt idx = .ok after → P after := by
    intro before after src tgt idx ⟨hb1, hb2⟩ hcb
    rcases Memory.ByteRange.copyByte_success hcb with ⟨_, _, hst⟩ | ⟨_, hinv⟩
    · obtain ⟨hn, ht⟩ := heapTagged_of_store hb2 hst
      exact ⟨by omega, ht⟩
    · obtain ⟨hn, ht⟩ := heapTagged_of_invalidate hb2 hinv
      exact ⟨by omega, ht⟩
  cases prim with
  | copyBytes target source =>
    unfold MemoryAir.Prim.eval MemoryAir.evalByteTransfer
    dsimp only
    split
    · exact Memory.ByteRange.copy_preserves P hcopyByte st _ _ ⟨hge, htag⟩
    · exact ⟨hge, htag⟩
    · exact ⟨hge, htag⟩
  | moveBytes target source =>
    unfold MemoryAir.Prim.eval MemoryAir.evalByteTransfer
    dsimp only
    split
    · exact Memory.ByteRange.move_preserves P hcopyByte st _ _ ⟨hge, htag⟩
    · exact ⟨hge, htag⟩
    · exact ⟨hge, htag⟩
  | invalidateSlice target =>
    unfold MemoryAir.Prim.eval MemoryAir.evalSliceInvalidation
    dsimp only
    split
    · exact Memory.SliceInvalidation.preserves P
        (fun ⟨hb1, hb2⟩ hinv => by obtain ⟨hn, ht⟩ := heapTagged_of_invalidate hb2 hinv; exact ⟨by omega, ht⟩)
        st _ ⟨hge, htag⟩
    · exact ⟨hge, htag⟩
  | alloc child =>
    unfold MemoryAir.Prim.eval
    cases htr : (MemoryAir.Prim.alloc child).transition args env st with
    | error _ => exact ⟨hge, htag⟩
    | ok pair => exact heapTagged_of_alloc hge htag htr
  | store ptr valRef =>
    unfold MemoryAir.Prim.eval
    cases htr : (MemoryAir.Prim.store ptr valRef).transition args env st with
    | error _ => exact ⟨hge, htag⟩
    | ok pair =>
      dsimp only
      unfold MemoryAir.Prim.transition at htr
      dsimp only [bind, Except.bind] at htr
      cases hp : ptr.eval env <;> rw [hp] at htr <;> dsimp only at htr
      · cases htr
      · cases hv : valRef.eval env <;> rw [hv] at htr <;> dsimp only at htr
        · cases htr
        · cases hst : Memory.store st _ _ <;> rw [hst] at htr <;> dsimp only at htr
          · cases htr
          · cases htr
            obtain ⟨hn, ht⟩ := heapTagged_of_store htag hst
            exact ⟨by dsimp only; omega, ht⟩
  | wordByteStore ord ptr valRef =>
    unfold MemoryAir.Prim.eval
    cases htr : (MemoryAir.Prim.wordByteStore ord ptr valRef).transition args env st with
    | error _ => exact ⟨hge, htag⟩
    | ok pair =>
      dsimp only
      unfold MemoryAir.Prim.transition at htr
      dsimp only [bind, Except.bind] at htr
      cases hp : ptr.eval env <;> rw [hp] at htr <;> dsimp only at htr
      · cases htr
      · cases hv : valRef.eval env <;> rw [hv] at htr <;> dsimp only at htr
        · cases htr
        · cases hwr : Memory.ByteAccess.write ord st _ _ <;> rw [hwr] at htr <;> dsimp only at htr
          · cases htr
          · cases htr
            obtain ⟨_, _, hst⟩ := Memory.ByteAccess.write_store ord st _ _ _ hwr
            obtain ⟨hn, ht⟩ := heapTagged_of_store htag hst
            exact ⟨by dsimp only; omega, ht⟩
  | _ =>
    unfold MemoryAir.Prim.eval
    cases htr : MemoryAir.Prim.transition _ args env st with
    | error _ => exact ⟨hge, htag⟩
    | ok pair =>
      dsimp only
      unfold MemoryAir.Prim.transition at htr
      dsimp only [bind, Except.bind] at htr
      repeat' first | split at htr | cases htr
      all_goals try exact ⟨hge, htag⟩

private theorem heapTagged_of_cleanupReusing {mark topMark m : Nat} {st : State}
    (htag : HeapTagged mark topMark st) :
    HeapTagged mark topMark (Memory.cleanupReusing m st) := by
  intro entry hmem
  simp only [Memory.cleanupReusing, Memory.reclaim_heap, Memory.cleanup, List.mem_filter] at hmem
  exact htag entry hmem.1

private theorem local_step_preserves_heapTagged {mark topMark : Nat} (args : List Value) (cursor : Local)
    (hge : topMark ≤ cursor.state.nextId) (htag : HeapTagged mark topMark cursor.state) :
    topMark ≤ (Control.Machine.step localSemantics args cursor).state.nextId ∧
    HeapTagged mark topMark (Control.Machine.step localSemantics args cursor).state := by
  rcases cursor with ⟨code, env, st, frames⟩
  unfold Control.Machine.step
  cases code with
  | bind id ty prim next =>
    cases prim with
    | memory op =>
      dsimp only [localSemantics]
      have hp := prim_eval_preserves_heapTagged op args env st hge htag
      cases h : op.eval args env st with
      | mk res after =>
        rw [h] at hp
        cases res with
        | error _ => exact hp
        | ok v =>
          by_cases ht : MemoryAir.semantics.hasType v ty <;>
            simp [ht, hp, Control.Machine.Execution.state, Control.Outcome.state]
    | call _ _ => exact ⟨hge, htag⟩
  | branch cond yes no =>
    dsimp only [localSemantics]
    cases MemoryAir.semantics.evalRef cond env with
    | error _ => exact ⟨hge, htag⟩
    | ok v =>
      dsimp only
      cases MemoryAir.semantics.truth v with
      | none => exact ⟨hge, htag⟩
      | some b => cases b <;> exact ⟨hge, htag⟩
  | block _ _ _ _ | loop _ _ _ => exact ⟨hge, htag⟩
  | jump target ref =>
    dsimp only [localSemantics]
    cases MemoryAir.semantics.evalRef ref env with
    | error _ => exact ⟨hge, htag⟩
    | ok v =>
      have hst : ∀ (sem : Control.Semantics Ty Prim MemoryAir.Ref Value Fault State),
          (Control.Machine.jump sem target v env st frames).state = st := fun sem => by
        induction frames with
        | nil => rfl
        | cons f rest ih =>
          cases f with
          | block id ty next =>
            unfold Control.Machine.jump
            by_cases h1 : target = id
            · simp only [h1, ↓reduceIte]
              by_cases h2 : sem.hasType v ty <;>
                simp [h2, Control.Machine.Execution.state, Control.Outcome.state]
            · simp only [h1, ↓reduceIte]; exact ih hge htag
          | loop id body =>
            unfold Control.Machine.jump
            by_cases h1 : target = id
            · simp [h1, Control.Machine.Execution.state, Control.Outcome.state]
            · simp only [h1, ↓reduceIte]; exact ih hge htag
      rw [hst]; exact ⟨hge, htag⟩
  | «repeat» _ target =>
    have hst : ∀ (sem : Control.Semantics Ty Prim MemoryAir.Ref Value Fault State),
        (Control.Machine.backedge sem target env st frames).state = st := fun sem => by
      induction frames with
      | nil => rfl
      | cons f rest ih =>
        cases f with
        | block id ty next =>
          unfold Control.Machine.backedge
          by_cases h1 : target = id
          · simp [h1, Control.Machine.Execution.state, Control.Outcome.state]
          · simp only [h1, ↓reduceIte]; exact ih hge htag
        | loop id body =>
          unfold Control.Machine.backedge
          by_cases h1 : target = id
          · simp [h1, Control.Machine.Execution.state]
          · simp only [h1, ↓reduceIte]; exact ih hge htag
    rw [hst]; exact ⟨hge, htag⟩
  | ret ref =>
    dsimp only [localSemantics]
    cases MemoryAir.semantics.evalRef ref env <;> exact ⟨hge, htag⟩

/-- Any terminating `Steps` execution under `.reuse` starting at `st` preserves
    `∀ entry ∈ heap, entry.1 < mark` whenever every initial entry has `entry.1 < mark`. -/
private theorem steps_start_reuse_heap_lt {fnId : Nat} {args : List Value}
    {st after : State} {v : Value} {mark : Nat}
    (hsteps : Steps Generated.functions (start Generated.functions fnId args st .reuse)
      (.finished (.ok v) after))
    (hlt : ∀ entry ∈ st.heap, entry.1 < mark) :
    ∀ entry ∈ after.heap, entry.1 < mark := by
  let Inv : Execution → Prop := fun ex =>
    match ex with
    | .suspended cfg =>
      let topMark := (cfg.callers.getLast?.map (·.activation.mark)).getD cfg.active.mark
      topMark = st.nextId ∧
      cfg.resources = .reuse ∧
      st.nextId ≤ cfg.active.control.state.nextId ∧
      HeapTagged mark st.nextId cfg.active.control.state
    | .finished (.ok _) s => ∀ entry ∈ s.heap, entry.1 < mark
    | .finished (.error _) _ => True
  have hunw : ∀ f s cs pol, Inv (unwind f s cs pol) := fun f s cs pol => by
    induction cs generalizing s with
    | nil => simp [unwind, Inv]
    | cons _ _ ih => simp [unwind]; exact ih _
  have hstep : ∀ cfg, Inv (.suspended cfg) → Inv (MemoryCallMachine.step Generated.functions cfg) := by
    intro cfg hinv
    rcases hinv with ⟨htop, hpol, hnid, htag⟩
    unfold MemoryCallMachine.step
    dsimp only
    split
    · split
      · exact hunw _ _ _ _
      · split
        · exact hunw _ _ _ _
        · split
          · dsimp only [Inv]
            have htop' : ∀ (c : Caller), c.activation.mark = cfg.active.mark →
                ((c :: cfg.callers).getLast?.map
                  (·.activation.mark)).getD cfg.active.control.state.nextId = st.nextId := fun c hc => by
              cases hcs : cfg.callers with
              | nil => simpa [hcs, hc] using htop
              | cons c1 cs =>
                have : (c :: c1 :: cs).getLast? = (c1 :: cs).getLast? := List.getLast?_cons_cons
                rw [this]
                cases hlast : (c1 :: cs).getLast? with
                | none => simp at hlast
                | some last => simpa [hcs, hlast] using htop
            exact ⟨htop' _ rfl, hpol, hnid, htag⟩
          · exact hunw _ _ _ _
    · have hloc := local_step_preserves_heapTagged cfg.active.arguments cfg.active.control hnid htag
      cases h : Control.Machine.step localSemantics cfg.active.arguments cfg.active.control with
      | suspended next =>
        rw [h] at hloc
        exact ⟨htop, hpol, hloc.1, hloc.2⟩
      | finished fin =>
        rw [h] at hloc
        cases fin with
        | returned val afterS =>
          dsimp only [Control.Machine.Execution.state, Control.Outcome.state] at hloc
          unfold returned
          by_cases ht : (!val.hasType cfg.active.returnType) = true
          · simp only [ht, ↓reduceIte]; exact hunw _ _ _ _
          · simp only [ht, Bool.false_eq_true, ↓reduceIte]
            cases hcs : cfg.callers with
            | nil =>
              simp only [Inv, hpol, ResourcePolicy.cleanup]
              have hact : cfg.active.mark = st.nextId := by simpa [hcs] using htop
              rw [hact]
              intro entry hmem
              simp only [Memory.cleanupReusing, Memory.reclaim_heap, Memory.cleanup, List.mem_filter,
                Bool.or_eq_true, Bool.not_eq_true', decide_eq_true_eq] at hmem
              rcases hloc.2 entry hmem.1 with hlt_m | ⟨hge_top, hstack_t⟩
              · exact hlt_m
              · rcases hmem.2 with hsf | hlt_top
                · rw [hstack_t] at hsf; cases hsf
                · omega
            | cons caller rest =>
              by_cases hct : val.hasType caller.resultType = true
              · simp only [hct, ↓reduceIte]
                dsimp only [Inv]
                have htop' : (rest.getLast?.map (·.activation.mark)).getD caller.activation.mark = st.nextId := by
                  cases rest with
                  | nil => simpa [hcs] using htop
                  | cons c1 cs =>
                    have : (caller :: c1 :: cs).getLast? = (c1 :: cs).getLast? := List.getLast?_cons_cons
                    rw [hcs, this] at htop
                    cases hlast : (c1 :: cs).getLast? with
                    | none => simp at hlast
                    | some last => simpa [hlast] using htop
                refine ⟨htop', hpol, ?_, ?_⟩
                · rw [hpol]; simpa [ResourcePolicy.cleanup, Memory.cleanupReusing_fresh] using hloc.1
                · rw [hpol]; exact heapTagged_of_cleanupReusing hloc.2
              · simp only [hct, Bool.false_eq_true, ↓reduceIte]; exact hunw _ _ _ _
        | fault _ _ => exact hunw _ _ _ _
        | jumped _ _ _ _ => exact hunw _ _ _ _
  have hinit : Inv (start Generated.functions fnId args st .reuse) := by
    unfold start
    cases hfn : Generated.functions[fnId]? with
    | none => simp [Inv]
    | some fn =>
      by_cases hacc : fn.accepts args st = true
      · simp only [hacc, ↓reduceIte]
        dsimp only [Inv]
        exact ⟨rfl, rfl, Nat.le_refl _, fun entry hmem => .inl (hlt entry hmem)⟩
      · simp [hacc, Inv]
  have hpres : ∀ {e1 e2}, Steps Generated.functions e1 e2 → Inv e1 → Inv e2 := by
    intro e1 e2 hs hi
    induction hs with
    | refl => exact hi
    | step cfg _ ih => exact ih (hstep cfg hi)
  exact hpres hsteps hinit

private theorem cleanupReusing_eq_reclaim_of_heap_lt {st : State} {mark : Nat}
    (hlt : ∀ entry ∈ st.heap, entry.1 < mark) :
    Memory.cleanupReusing mark st = Memory.reclaim st := by
  have hclean : Memory.cleanup mark st = st := by
    rcases st with ⟨hp, nid, na⟩
    simp only [Memory.cleanup, State.mk.injEq, and_true]
    exact List.filter_eq_self.mpr fun entry hmem => by
      simp [hlt entry hmem]
  simp only [Memory.cleanupReusing, hclean]

private theorem stepOutcomeRel_reclaim {sLast st1 : State} {b : FrameBuffers}
    {eLast : Evm .fusaka Nat} {status : Nat}
    (hout : StepOutcomeRel sLast st1 b status eLast 4096) :
    StepOutcomeRel sLast (Memory.reclaim st1) b status eLast 4096 := by
  have hframe_rec : ∀ {e' : Evm .fusaka Nat}, FrameRel st1 b e' 4096 → FrameRel (Memory.reclaim st1) b e' 4096 := by
    intro e' hr
    have hpos : 0 < (Memory.reclaim st1).nextAddress :=
      Nat.lt_of_lt_of_le (by decide : 0 < 8) (Memory.Heap.highWater_positive st1.heap)
    have hbd : ∀ entry ∈ st1.heap,
        entry.2.base + (entry.2.type.layout.map Layout.bytes).getD 0 ≤ max 8 st1.nextAddress := by
      intro entry hmem
      have hv := hr.stateValid
      simp only [State.valid, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at hv
      have hch := hv.1.2 entry hmem
      cases hl : entry.2.type.layout with
      | none => simp [hl] at hch
      | some shape =>
        simp only [hl, Bool.and_eq_true, decide_eq_true_eq] at hch
        exact Nat.le_trans (by simpa [hl] using hch.2.1.2) (Nat.le_max_right _ _)
    have hna : (Memory.reclaim st1).nextAddress ≤ max 8 st1.nextAddress :=
      Memory.Heap.highWater_bound st1.heap (max 8 st1.nextAddress) (Nat.le_max_left _ _) hbd
    have hhead : (Memory.reclaim st1).nextAddress + 4096 < Memory.addressLimit := by
      have := hr.addrHeadroom
      have hlim : Memory.addressLimit = 2 ^ 64 := rfl
      omega
    exact {
      stateValid := Memory.reclaim_preserves_valid st1 hr.stateValid
      addrPos := hpos
      addrHeadroom := hhead
      running := hr.running
      noError := hr.noError
      noOutput := hr.noOutput
      pcBound := hr.pcBound
      gasBound := hr.gasBound
      memAligned := hr.memAligned
      memLeCap := hr.memLeCap
      memCapAligned := hr.memCapAligned
      memCapLimit := hr.memCapLimit
      codeBound := hr.codeBound
      calldataBound := hr.calldataBound
      returndataBound := hr.returndataBound
      regsReg := hr.regsReg
      stackReg := hr.stackReg
      memReg := hr.memReg
      codeReg := hr.codeReg
      jdReg := hr.jdReg
      calldataReg := hr.calldataReg
      returndataReg := hr.returndataReg
      regsStackDisj := hr.regsStackDisj
      regsMemDisj := hr.regsMemDisj
      stackMemDisj := hr.stackMemDisj
      regsReadonlyDisj := hr.regsReadonlyDisj
      stackReadonlyDisj := hr.stackReadonlyDisj
      memReadonlyDisj := hr.memReadonlyDisj
      pcEq := hr.pcEq
      spEq := hr.spEq
      gasEq := hr.gasEq
      memLenEq := hr.memLenEq
      memCapEq := hr.memCapEq
      codeLenEq := hr.codeLenEq
      calldataLenEq := hr.calldataLenEq
      returndataLenEq := hr.returndataLenEq
      stackEq := hr.stackEq
      memEq := hr.memEq
      jdConsistent := hr.jdConsistent
      codeEq := hr.codeEq
      jdEq := hr.jdEq
      calldataEq := hr.calldataEq
      returndataEq := hr.returndataEq
    }
  unfold StepOutcomeRel at hout ⊢
  by_cases h0 : status = statusRunning
  · simp only [h0, ↓reduceIte] at hout ⊢
    rcases hout with ⟨e', hstep, hr⟩; exact ⟨e', hstep, hframe_rec hr⟩
  · simp only [h0, ↓reduceIte] at hout ⊢
    by_cases h1 : status = statusStop
    · simp only [h1, ↓reduceIte] at hout ⊢; exact hout
    · simp only [h1, ↓reduceIte] at hout ⊢
      by_cases h2 : status = statusRet
      · simp only [h2, ↓reduceIte] at hout ⊢; exact hout
      · simp only [h2, ↓reduceIte] at hout ⊢
        by_cases h3 : status = statusRevert
        · simp only [h3, ↓reduceIte] at hout ⊢; exact hout
        · simp only [h3, ↓reduceIte] at hout ⊢
          by_cases h4 : status = statusHostOp
          · simp only [h4, ↓reduceIte] at hout ⊢
            rcases hout with ⟨hpc, hhost, hr, hunch⟩; exact ⟨hpc, hhost, hframe_rec hr, hunch⟩
          · simp only [h4, ↓reduceIte] at hout ⊢
            by_cases h5 : status = statusMemCapExceeded
            · simp only [h5, ↓reduceIte] at hout ⊢
              rcases hout with ⟨hmg, hr, hunch⟩; exact ⟨hmg, hframe_rec hr, hunch⟩
            · simp only [h5, ↓reduceIte] at hout ⊢; exact hout

/-! ## `fn_evmStep` (id 24) single-step refinement -/

/-- Full single-step refinement of `verified_evm.evmStep` (Zean AIR id 24) against
    `EthLib.Execution.Evm.step .fusaka` on every valid `FrameRel` state, with exact
    host-opcode boundary characterization. -/
theorem call_evmStep (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evmStep (stepArgs b) st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 4096 ∧
      (status = statusHostOp ↔ e.pc < e.code.size ∧ isHostByte (byteAt e.code e.pc) = true) := by
  let args := stepArgs b
  have hacc := evmStep_accepts st b e hrel
  have hv0 := hrel.stateValid
  have hpos0 := hrel.addrPos
  have hlim : Memory.addressLimit = 2 ^ 64 := rfl
  have hroom0 := hrel.addrHeadroom
  have hregs_lt := regs_alloc_lt hv0 hrel.regsReg
  have hcode_lt : b.codeAddr.allocation < st.nextId := byteRegion_alloc_lt hv0 hrel.codeReg
  have hpc_lt : e.pc < 2 ^ 64 := by have := hrel.pcBound; omega
  have hcodeLen_lt : e.code.size < 2 ^ 64 := by have := hrel.codeBound; omega
  -- Prologue local alloc 1: regs pointer at st.nextId
  obtain ⟨st1a, st1, ha1, hs1, hc1, hv1, hnid1, hna1, hpos1, hlr1, hlu1, hpb1⟩ :=
    alloc_store_ptr_const regsPtrTy (.pointer regsPtrTy b.regsAddr) rfl hv0 hpos0
      (by omega : st.nextAddress + 16 < Memory.addressLimit) (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  -- Prologue local alloc 2: code pointer at st.nextId + 1
  obtain ⟨st2a, st2, ha2, hs2, hc2, hv2, hnid2, hna2, hpos2, hlr2, hlu2, hpb2⟩ :=
    alloc_store_ptr_const roBytePtrTy (.pointer roBytePtrTy b.codeAddr) rfl hv1 hpos1
      (by omega : st1.nextAddress + 16 < Memory.addressLimit) (ptr_val_valid _ _ _ _) rfl rfl rfl rfl
  rw [hnid1] at ha2 hs2 hc2 hlr2
  have hnid2_eq : st2.nextId = st.nextId + 2 := by omega
  have hna2_le : st2.nextAddress ≤ st.nextAddress + 32 := by omega
  have hpb02 : PreservesHeapBounds st st2 := preservesHeapBounds_trans hpb1 hpb2
  have hpres02 : CallerHeapUnchanged st st2 := by
    intro id hid
    rw [hlu2 id (by omega), hlu1 id hid]
  have hlu_regs2 : st2.heap.lookup b.regsAddr.allocation = st.heap.lookup b.regsAddr.allocation :=
    hpres02 _ hregs_lt
  have hlu_code2 : st2.heap.lookup b.codeAddr.allocation = st.heap.lookup b.codeAddr.allocation :=
    hpres02 _ hcode_lt
  have hregs2 : RegsRegion st2 b.regsAddr := regsRegion_of_lookup_eq hrel.regsReg hlu_regs2
  have hcode2 : ByteArray.Region st2 ⟨b.codeAddr, e.code.size⟩ false :=
    byteRegion_of_lookup_eq hrel.codeReg hlu_code2
  have hlr1_2 : Memory.load st2 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩) =
      .ok (.pointer regsPtrTy b.regsAddr) := by
    have hlu_p : st2.heap.lookup st.nextId = st1.heap.lookup st.nextId := hlu2 st.nextId (by omega)
    exact (Memory.load_eq_of_lookup st1 st2 false false regsPtrTy ⟨st.nextId, 0⟩ hlu_p).trans hlr1
  have help_pc2 : Memory.elementPointer st2 (.pointer regsPtrTy b.regsAddr) 0 =
      .ok (regPtr b regPc) := by
    have := regs_elementPointer hv2 hregs2 (i := 0) (by decide)
    simpa [regPtr, regPc, hrel.regsReg.1] using this
  have hpc_load2 : Memory.load st2 (regPtr b regPc) = .ok (u64Val e.pc) :=
    (Memory.load_eq_of_lookup st st2 true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regPc⟩ hlu_regs2).trans hrel.pcEq
  have help_cl2 : Memory.elementPointer st2 (.pointer regsPtrTy b.regsAddr) 5 =
      .ok (regPtr b regCodeLen) := by
    have := regs_elementPointer hv2 hregs2 (i := 5) (by decide)
    simpa [regPtr, regCodeLen, hrel.regsReg.1] using this
  have hcl_load2 : Memory.load st2 (regPtr b regCodeLen) = .ok (u64Val e.code.size) :=
    (Memory.load_eq_of_lookup st st2 true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regCodeLen⟩ hlu_regs2).trans hrel.codeLenEq
  -- Downgraded FrameRel at st2 with headroom 3072 for calling all 7 opcode-family dispatchers
  have hrel2 : FrameRel st2 b e 3072 :=
    frameRel_prologue_downgrade hrel hv2 hpos2 hna2_le (by decide : 3072 + 32 ≤ 4096) hpres02
  -- Build prologue env up to bind 15
  let envInit : MemoryAir.Env := fun _ => none
  let env0 := envInit.set 0 (.pointer regsPtrTy b.regsAddr)
  let env1 := env0.set 1 (.pointer stackPtrTy b.stackAddr)
  let env2 := env1.set 2 (.pointer memPtrTy b.memAddr)
  let env3 := env2.set 3 (.pointer roBytePtrTy b.codeAddr)
  let env4 := env3.set 4 (.pointer roBytePtrTy b.validJdAddr)
  let env5 := env4.set 5 (.pointer roBytePtrTy b.calldataAddr)
  let env6 := env5.set 6 (.pointer roBytePtrTy b.returndataAddr)
  let env7 := env6.set 7 (.pointer (.pointer true false regsPtrTy) ⟨st.nextId, 0⟩)
  let env8 := env7.set 8 (.scalar .unit)
  let env9 := env8.set 9 (.pointer (.pointer false false regsPtrTy) ⟨st.nextId, 0⟩)
  let env10 := env9.set 10 (.pointer (.pointer true false roBytePtrTy) ⟨st.nextId + 1, 0⟩)
  let env11 := env10.set 11 (.scalar .unit)
  let env12 := env11.set 12 (.pointer (.pointer false false roBytePtrTy) ⟨st.nextId + 1, 0⟩)
  let env13 := env12.set 13 (.pointer regsPtrTy b.regsAddr)
  let env14 := env13.set 14 (regPtr b regPc)
  let env15 := env14.set 15 (u64Val e.pc)
  -- Helper: run prologue (binds 0..15) into block 16
  have run_prol : ∀ {body : Code} {last : Execution},
      body = dropCode 16 fn_evmStep.body →
      Steps Generated.functions
        (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env15, st2, []⟩⟩, [], .reuse⟩) last →
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
    intro body last hbody hcont
    apply mc_start (fn := fn_evmStep) rfl hacc
    dsimp only [fn_evmStep]
    apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_arg_eval (i := 2) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_arg_eval (i := 3) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_arg_eval (i := 4) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_arg_eval (i := 5) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_arg_eval (i := 6) (args := args) rfl) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval ha1) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (env_set_self _ 7 _) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env7, env6, env5, env4, env3, env2, env1, env0, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hs1) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env8, env7, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hc1) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_alloc_eval ha2) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_store_eval (ref_local_eval (by simp [env10, env_set_self, hnid1]) (ptr_val_valid _ _ _ _))
      (ref_local_eval (by simp [env10, env9, env8, env7, env6, env5, env4, env3, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hs2) unit_val_hasType
    apply mc_bind (StepBase.prim_pointerCast_eval (ref_local_eval (by simp [env11, env10, env_set_ne, env_set_self, hnid1]) (ptr_val_valid _ _ _ _)) hc2) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (by simp [env12, env11, env10, env9, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlr1_2) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self _ 13 _) (ptr_val_valid _ _ _ _))
      (ref_const_eval (u64_val_valid (by decide : 0 < 2 ^ 64))) help_pc2) (ptr_val_hasType _ _ _ _)
    apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 14 _) (ptr_val_valid _ _ _ _)) hpc_load2) (u64_val_hasType hpc_lt)
    subst hbody
    exact hcont
  -- Check `pc >= code_len` (block 16)
  by_cases hpc_ge : e.code.size ≤ e.pc
  · -- Implicit STOP when pc >= code.size
    have hpc1_lt : e.pc + 1 < 2 ^ 64 := by have := hrel.pcBound; omega
    obtain ⟨stW, hstW, _, _, _, _, _, hotherRegW, _⟩ :=
      regs_store_ok hv2 hregs2 (i := regPc) (v := e.pc + 1) (by decide) hpc1_lt
    let after := Memory.cleanupReusing st.nextId stW
    have hlu_regsW : after.heap.lookup b.regsAddr.allocation = stW.heap.lookup b.regsAddr.allocation :=
      cleanupReusing_lookup_lt stW st.nextId b.regsAddr.allocation hregs_lt
    have hgas_after : Memory.load after (regPtr b regGas) = .ok (u64Val e.gas) := by
      have h1 := Memory.load_eq_of_lookup stW after true false u64Ty
        ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ hlu_regsW
      have h2 := hotherRegW regGas (by decide)
      have h3 := Memory.load_eq_of_lookup st st2 true false u64Ty
        ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ hlu_regs2
      simpa [regPtr, u64Val, hrel.regsReg.1] using h1.trans (by simpa [hrel.regsReg.1] using h2.trans (by simpa [regPtr, u64Val, hrel.regsReg.1] using h3.trans hrel.gasEq))
    refine ⟨statusStop, after, by decide, ?_, ?_, ?_⟩
    · apply run_prol rfl
      apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env15, env14, env13, env12, env11, env10, env9, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlr1_2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self _ 17 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by decide : 5 < 2 ^ 64))) help_cl2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 18 _) (ptr_val_valid _ _ _ _)) hcl_load2) (u64_val_hasType hcodeLen_lt)
      apply mc_bind (prim_cmp_u_eval (op := .ge)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env15, u64Val, env_set_ne, env_set_self])) (u64_scalar_valid hpc_lt))
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using env_set_self _ 19 _)) (u64_scalar_valid hcodeLen_lt))
        (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
      apply mc_branch_true (ref_local_eval (env_set_self _ 20 _) (bool_val_valid true))
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env15, env14, env13, env12, env11, env10, env9, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlr1_2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self _ 21 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by decide : 0 < 2 ^ 64))) help_pc2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_arith_unchecked_eval (op := .add) (w := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env15, u64Val, env_set_ne, env_set_self])) (u64_scalar_valid hpc_lt))
        (scalar_ref_const_eval (u64_scalar_valid (by decide : 1 < 2 ^ 64)))
        (by simp [Scalar.Arithmetic.eval]) (by omega) (by omega)) (u64_val_hasType hpc1_lt)
      apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]; rfl) (ptr_val_valid true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regPc⟩))
        (ref_local_eval (env_set_self _ 23 _) (u64_val_valid hpc1_lt)) (by simpa [regPtr, regPc, hrel.regsReg.1] using hstW)) unit_val_hasType
      exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 1 < 256))) (u8_val_hasType (by decide))
    · simp only [StepOutcomeRel, statusStop, statusRunning, show (1 : Nat) ≠ 0 by decide, ↓reduceIte]
      exact ⟨EthLib.Execution.Evm.advance { e with running := false }, ethlib_step_stop_oob e hpc_ge, rfl, hrel.noError, hrel.noOutput, hgas_after⟩
    · exact ⟨fun h => absurd h (by decide), fun ⟨hlt, _⟩ => absurd hlt (by omega)⟩
  · -- pc < code.size: fetch opcode `op = (byteAt e.code e.pc).toNat`
    have hpc : e.pc < e.code.size := by omega
    let op : Nat := (byteAt e.code e.pc).toNat
    have hop_lt : op < 256 := (byteAt e.code e.pc).toNat_lt
    have hop_eq : (byteAt e.code e.pc).toNat = op := rfl
    have hbyte_ofNat : UInt8.ofNat op = byteAt e.code e.pc := by
      dsimp only [op]; exact UInt8.ofNat_toNat
    have help_code2 : Memory.elementPointer st2 (.pointer roBytePtrTy b.codeAddr) e.pc =
        .ok (codeBytePtr b e.pc) := by
      have := region_elementPointer (view := ⟨b.codeAddr, e.code.size⟩) (mutable := false) hv2 hcode2 hpc
      simpa [ByteArray.View.pointer, ByteArray.View.at, ByteArray.byte, roBytePtrTy, codeBytePtr, u8Ty] using this
    have hop_load2 : Memory.load st2 (codeBytePtr b e.pc) = .ok (u8Val op) :=
      (Memory.load_eq_of_lookup st st2 false false u8Ty ⟨b.codeAddr.allocation, b.codeAddr.offset + e.pc⟩ hlu_code2).trans (hrel.codeEq e.pc hpc)
    -- Env after block 16 + binds 28..31
    let env17 := env15.set 17 (.pointer regsPtrTy b.regsAddr)
    let env18 := env17.set 18 (regPtr b regCodeLen)
    let env19 := env18.set 19 (u64Val e.code.size)
    let env20 := env19.set 20 (.scalar (.bool false))
    let env16 := env20.set 16 (.scalar .unit)
    let env28 := env16.set 28 (u64Val e.pc)
    let env29 := env28.set 29 (.pointer roBytePtrTy b.codeAddr)
    let env30 := env29.set 30 (codeBytePtr b e.pc)
    let env31 := env30.set 31 (u8Val op)
    have run_to_b32 : ∀ {body : Code} {last : Execution},
        body = dropCode 21 fn_evmStep.body →
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env31, st2, []⟩⟩, [], .reuse⟩) last →
        Steps Generated.functions
          (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
      intro body last hbody hcont
      apply run_prol rfl
      apply mc_block
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env15, env14, env13, env12, env11, env10, env9, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlr1_2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self _ 17 _) (ptr_val_valid _ _ _ _))
        (ref_const_eval (u64_val_valid (by decide : 5 < 2 ^ 64))) help_cl2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 18 _) (ptr_val_valid _ _ _ _)) hcl_load2) (u64_val_hasType hcodeLen_lt)
      apply mc_bind (prim_cmp_u_eval (op := .ge)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env15, u64Val, env_set_ne, env_set_self])) (u64_scalar_valid hpc_lt))
        (scalar_ref_local_eval (scalarEnv_of_env (by simpa [u64Val] using env_set_self _ 19 _)) (u64_scalar_valid hcodeLen_lt))
        (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 20 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      apply mc_bind (prim_cast_unchecked_eval (s := false) (w := 64) (m := 64)
        (scalar_ref_local_eval (scalarEnv_of_env (by simp [env16, env20, env19, env18, env17, env15, u64Val, env_set_ne, env_set_self])) (u64_scalar_valid hpc_lt))
        (by omega) (by omega)) (u64_val_hasType hpc_lt)
      apply mc_bind (prim_load_eval (ref_local_eval (by simp [env28, env16, env20, env19, env18, env17, env15, env14, env13, env12, env_set_ne, env_set_self, hnid1]) (ptr_val_valid _ _ _ _)) hlr2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self _ 29 _) (ptr_val_valid _ _ _ _))
        (ref_local_eval (by simp [env29, env28, env_set_ne, env_set_self]; rfl) (u64_val_valid hpc_lt)) help_code2) (ptr_val_hasType _ _ _ _)
      apply mc_bind (prim_load_eval (ref_local_eval (env_set_self _ 30 _) (ptr_val_valid _ _ _ _)) hop_load2) (u8_val_hasType hop_lt)
      subst hbody
      exact hcont
    -- Helper: lift any dispatcher call result at st2 back to caller st
    have lift_disp : ∀ {fnId : Nat} {cargs : List Value} {status : Nat} {stC : State},
        Steps Generated.functions (start Generated.functions fnId cargs st2 .reuse)
          (.finished (.ok (u8Val status)) stC) →
        StepOutcomeRel st2 stC b status e 3072 →
        StepOutcomeRel st (Memory.cleanupReusing st.nextId stC) b status e 4096 :=
      fun hsteps hout =>
        stepOutcomeRel_lift_cleanup hrel (by decide) hpb02 hpres02 hsteps hout
    -- Helper: env agrees on core locals 0..6 and 31
    let EnvOk (env : MemoryAir.Env) : Prop :=
      env 0 = some (.pointer regsPtrTy b.regsAddr) ∧
      env 1 = some (.pointer stackPtrTy b.stackAddr) ∧
      env 2 = some (.pointer memPtrTy b.memAddr) ∧
      env 3 = some (.pointer roBytePtrTy b.codeAddr) ∧
      env 4 = some (.pointer roBytePtrTy b.validJdAddr) ∧
      env 5 = some (.pointer roBytePtrTy b.calldataAddr) ∧
      env 6 = some (.pointer roBytePtrTy b.returndataAddr) ∧
      env 31 = some (u8Val op)
    have envOk_set : ∀ {env : MemoryAir.Env} {k : Nat} {v : Value},
        EnvOk env → 32 ≤ k → EnvOk (env.set k v) := by
      intro env k v hok hk
      rcases hok with ⟨h0, h1, h2, h3, h4, h5, h6, h31⟩
      exact ⟨by rw [env_set_ne env k 0 v (by omega)]; exact h0,
        by rw [env_set_ne env k 1 v (by omega)]; exact h1,
        by rw [env_set_ne env k 2 v (by omega)]; exact h2,
        by rw [env_set_ne env k 3 v (by omega)]; exact h3,
        by rw [env_set_ne env k 4 v (by omega)]; exact h4,
        by rw [env_set_ne env k 5 v (by omega)]; exact h5,
        by rw [env_set_ne env k 6 v (by omega)]; exact h6,
        by rw [env_set_ne env k 31 v (by omega)]; exact h31⟩
    have henv31_ok : EnvOk env31 := by
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
        simp [env31, env30, env29, env28, env16, env20, env19, env18, env17, env15, env14, env13,
          env12, env11, env10, env9, env8, env7, env6, env5, env4, env3, env2, env1, env0,
          env_set_ne, env_set_self]
    -- Reusable combinators for stepping through range blocks & eq-or-chains
    have step_range_hit : ∀ {idA idB idGe idLe lo hi : Nat} {callBranch rest : Code}
        {env : MemoryAir.Env} {last : Execution},
        32 ≤ idA → 32 ≤ idB → 32 ≤ idGe → 32 ≤ idLe →
        lo < 256 → hi < 256 → lo ≤ op → op ≤ hi → EnvOk env →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨callBranch, env', st2, [.block idA (.scalar .unit) rest]⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args,
            ⟨.block idA (.scalar .unit) (
              .bind idGe (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 31) (.constant (.int false 8 lo))))) <|
              .block idB (.scalar .bool) (
                .branch (.local idGe)
                  (.bind idLe (.scalar .bool) (.memory (.scalar (.comparison .le (.local 31) (.constant (.int false 8 hi))))) <|
                   .jump idB (.local idLe))
                  (.jump idB (.constant (.scalar (.bool false))))
              ) <|
              .branch (.local idB) callBranch (.jump idA (.constant (.scalar .unit)))
            ) rest, env, st2, []⟩⟩, [], .reuse⟩) last := by
      intro idA idB idGe idLe lo hi callBranch rest env last _ hB hGe hLe hlo hhi hge hle hok hcont
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .ge)
        (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid hlo))
        (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
      have hok1 := envOk_set hok hGe (v := .scalar (.bool true))
      apply mc_block
      apply mc_branch_true (ref_local_eval (env_set_self _ idGe _) (bool_val_valid true))
      apply mc_bind (prim_cmp_u_eval (op := .le)
        (scalar_ref_local_eval (scalarEnv_of_env hok1.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid hhi))
        (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
      have hok2 := envOk_set hok1 hLe (v := .scalar (.bool true))
      apply mc_jump_hit (ref_local_eval (env_set_self _ idLe _) (bool_val_valid true)) (bool_val_hasType true)
      have hok3 := envOk_set hok2 hB (v := .scalar (.bool true))
      apply mc_branch_true (ref_local_eval (env_set_self _ idB _) (bool_val_valid true))
      exact hcont _ hok3
    have step_range_miss : ∀ {idA idB idGe idLe lo hi : Nat} {callBranch rest : Code}
        {env : MemoryAir.Env} {last : Execution},
        32 ≤ idA → 32 ≤ idB → 32 ≤ idGe → 32 ≤ idLe →
        lo < 256 → hi < 256 → ¬(lo ≤ op ∧ op ≤ hi) → EnvOk env →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨rest, env', st2, []⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args,
            ⟨.block idA (.scalar .unit) (
              .bind idGe (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 31) (.constant (.int false 8 lo))))) <|
              .block idB (.scalar .bool) (
                .branch (.local idGe)
                  (.bind idLe (.scalar .bool) (.memory (.scalar (.comparison .le (.local 31) (.constant (.int false 8 hi))))) <|
                   .jump idB (.local idLe))
                  (.jump idB (.constant (.scalar (.bool false))))
              ) <|
              .branch (.local idB) callBranch (.jump idA (.constant (.scalar .unit)))
            ) rest, env, st2, []⟩⟩, [], .reuse⟩) last := by
      intro idA idB idGe idLe lo hi callBranch rest env last hA hB hGe hLe hlo hhi hnot hok hcont
      apply mc_block
      by_cases hge : lo ≤ op
      · have hle : ¬ op ≤ hi := by omega
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid hlo))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
        have hok1 := envOk_set hok hGe (v := .scalar (.bool true))
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self _ idGe _) (bool_val_valid true))
        apply mc_bind (prim_cmp_u_eval (op := .le)
          (scalar_ref_local_eval (scalarEnv_of_env hok1.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid hhi))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType false)
        have hok2 := envOk_set hok1 hLe (v := .scalar (.bool false))
        apply mc_jump_hit (ref_local_eval (env_set_self _ idLe _) (bool_val_valid false)) (bool_val_hasType false)
        have hok3 := envOk_set hok2 hB (v := .scalar (.bool false))
        apply mc_branch_false (ref_local_eval (env_set_self _ idB _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact hcont _ (envOk_set hok3 hA (v := .scalar .unit))
      · apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid hlo))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType false)
        have hok1 := envOk_set hok hGe (v := .scalar (.bool false))
        apply mc_block
        apply mc_branch_false (ref_local_eval (env_set_self _ idGe _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval (bool_val_valid false)) (bool_val_hasType false)
        have hok2 := envOk_set hok1 hB (v := .scalar (.bool false))
        apply mc_branch_false (ref_local_eval (env_set_self _ idB _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        exact hcont _ (envOk_set hok2 hA (v := .scalar .unit))
    -- Combinator for short-circuit `prev || (op == k)` inside an enclosing block
    have step_or_eq : ∀ {idPrev idOut idEq k : Nat} {bPrev : Bool} {rest : Code}
        {frames : List (Control.Machine.Frame Ty Prim MemoryAir.Ref)}
        {env : MemoryAir.Env} {last : Execution},
        32 ≤ idOut → 32 ≤ idEq → k < 256 →
        env idPrev = some (.scalar (.bool bPrev)) → EnvOk env →
        (∀ env', EnvOk env' →
          env' idOut = some (.scalar (.bool (bPrev || decide (op = k)))) →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨rest, env', st2, frames⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args,
            ⟨.block idOut (.scalar .bool) (
              .branch (.local idPrev)
                (.jump idOut (.constant (.scalar (.bool true))))
                (.bind idEq (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 k))))) <|
                 .jump idOut (.local idEq))
            ) rest, env, st2, frames⟩⟩, [], .reuse⟩) last := by
      intro idPrev idOut idEq k bPrev rest frames env last hOut hEq hk hprev hok hcont
      apply mc_block
      cases bPrev with
      | true =>
        apply mc_branch_true (ref_local_eval hprev (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
        exact hcont _ (envOk_set hok hOut) (by simp [env_set_self])
      | false =>
        apply mc_branch_false (ref_local_eval hprev (bool_val_valid false))
        apply mc_bind (prim_cmp_u_eval (op := .eq) (res := decide (op = k))
          (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid hk))
          (by simp only [Scalar.Comparison.eval]; by_cases h : op = k <;> simp [h] <;> omega)) (bool_val_hasType _)
        have hok1 := envOk_set hok hEq (v := .scalar (.bool (decide (op = k))))
        apply mc_jump_hit (ref_local_eval (env_set_self _ idEq _) (bool_val_valid _)) (bool_val_hasType _)
        exact hcont _ (envOk_set hok1 hOut) (by simp [env_set_self])
    -- Now step sequentially through blocks 32, 41, 52, 63, 74, 90, 121, 152, 173, fallthrough!
    -- Block 32: `op == 0` (STOP)
    by_cases h0 : op = 0
    · have hpc1_lt : e.pc + 1 < 2 ^ 64 := by have := hrel.pcBound; omega
      obtain ⟨stW, hstW, _, _, _, _, _, hotherRegW, _⟩ :=
        regs_store_ok hv2 hregs2 (i := regPc) (v := e.pc + 1) (by decide) hpc1_lt
      let after := Memory.cleanupReusing st.nextId stW
      have hlu_regsW : after.heap.lookup b.regsAddr.allocation = stW.heap.lookup b.regsAddr.allocation :=
        cleanupReusing_lookup_lt stW st.nextId b.regsAddr.allocation hregs_lt
      have hgas_after : Memory.load after (regPtr b regGas) = .ok (u64Val e.gas) := by
        have h1 := Memory.load_eq_of_lookup stW after true false u64Ty
          ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ hlu_regsW
        have h2 := hotherRegW regGas (by decide)
        have h3 := Memory.load_eq_of_lookup st st2 true false u64Ty
          ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ hlu_regs2
        simpa [regPtr, u64Val, hrel.regsReg.1] using h1.trans (by simpa [hrel.regsReg.1] using h2.trans (by simpa [regPtr, u64Val, hrel.regsReg.1] using h3.trans hrel.gasEq))
      refine ⟨statusStop, after, by decide, ?_, ?_, ?_⟩
      · apply run_to_b32 rfl
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self _ 31 _)) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 33 _) (bool_val_valid true))
        apply mc_bind (prim_load_eval (ref_local_eval (by simp [env30, env29, env28, env16, env20, env19, env18, env17, env15, env14, env13, env12, env11, env10, env9, env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _)) hlr1_2) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_elementPointer_eval (ref_local_eval (env_set_self _ 34 _) (ptr_val_valid _ _ _ _))
          (ref_const_eval (u64_val_valid (by decide : 0 < 2 ^ 64))) help_pc2) (ptr_val_hasType _ _ _ _)
        apply mc_bind (prim_arith_unchecked_eval (op := .add) (w := 64)
          (scalar_ref_local_eval (scalarEnv_of_env (by simp [env30, env29, env28, env16, env20, env19, env18, env17, env15, u64Val, env_set_ne, env_set_self])) (u64_scalar_valid hpc_lt))
          (scalar_ref_const_eval (u64_scalar_valid (by decide : 1 < 2 ^ 64)))
          (by simp [Scalar.Arithmetic.eval]) (by omega) (by omega)) (u64_val_hasType hpc1_lt)
        apply mc_bind (prim_store_eval (ref_local_eval (by simp [env_set_ne, env_set_self]; rfl) (ptr_val_valid true false u64Ty ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regPc⟩))
          (ref_local_eval (env_set_self _ 36 _) (u64_val_valid hpc1_lt)) (by simpa [regPtr, regPc, hrel.regsReg.1] using hstW)) unit_val_hasType
        exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 1 < 256))) (u8_val_hasType (by decide))
      · simp only [StepOutcomeRel, statusStop, statusRunning, show (1 : Nat) ≠ 0 by decide, ↓reduceIte]
        exact ⟨EthLib.Execution.Evm.advance { e with running := false }, ethlib_step_stop_zero e hpc h0, rfl, hrel.noError, hrel.noOutput, hgas_after⟩
      · have hnh : isHostByte (byteAt e.code e.pc) = false := by
          rw [← hbyte_ofNat]; exact isHostByte_false_of_inKernel hop_lt (.inl h0)
        exact ⟨fun h => absurd h (by decide), fun ⟨_, hh⟩ => by rw [hnh] at hh; cases hh⟩
    -- op ≠ 0: helper to pass block 32 into block 41
    have run_to_b41 : ∀ {body : Code} {last : Execution},
        body = dropCode 22 fn_evmStep.body →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env', st2, []⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
      intro body last hbody hcont
      apply run_to_b32 rfl
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env henv31_ok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256)))
        (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType false)
      apply mc_branch_false (ref_local_eval (env_set_self _ 33 _) (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      subst hbody
      exact hcont _ (envOk_set (envOk_set henv31_ok (by decide)) (by decide))
    -- Block 41: `1 ≤ op ∧ op ≤ 7` → `fn_stepArithBasic`
    by_cases h1 : 1 ≤ op ∧ op ≤ 7
    · obtain ⟨status, stC, hstat_lt, hstepsC, houtC⟩ :=
        call_stepArithBasic st2 b e op hrel2 hpc hop_eq h1
      have houtL := lift_disp hstepsC houtC
      refine ⟨status, Memory.cleanupReusing st.nextId stC, hstat_lt, ?_, houtL,
        status_host_iff_of_not_host houtL (fun _ => by rw [← hbyte_ofNat]; exact isHostByte_false_of_inKernel hop_lt (.inr (.inl h1)))⟩
      apply run_to_b41 rfl
      intro env hok
      apply step_range_hit (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) h1.1 h1.2 hok
      intro env' hok'
      apply mc_call (mapM_eval3
        (ref_local_eval hok'.2.2.2.2.2.2.2 (u8_val_valid hop_lt))
        (ref_local_eval hok'.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.1 (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
      exact mc_ret_top (ref_local_eval (env_set_self _ 48 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)
    -- Pass block 41 → block 52
    have run_to_b52 : ∀ {body : Code} {last : Execution},
        body = dropCode 23 fn_evmStep.body →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env', st2, []⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
      intro body last hbody hcont
      apply run_to_b41 rfl
      intro env hok
      apply step_range_miss (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) h1 hok
      intro env' hok'; subst hbody; exact hcont env' hok'
    -- Block 52: `8 ≤ op ∧ op ≤ 11` → `fn_stepArithExt`
    by_cases h2 : 8 ≤ op ∧ op ≤ 11
    · obtain ⟨status, stC, hstat_lt, hstepsC, houtC⟩ :=
        call_stepArithExt st2 b e op hrel2 hpc hop_eq h2
      have houtL := lift_disp hstepsC houtC
      refine ⟨status, Memory.cleanupReusing st.nextId stC, hstat_lt, ?_, houtL,
        status_host_iff_of_not_host houtL (fun _ => by rw [← hbyte_ofNat]; exact isHostByte_false_of_inKernel hop_lt (.inr (.inr (.inl h2))))⟩
      apply run_to_b52 rfl
      intro env hok
      apply step_range_hit (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) h2.1 h2.2 hok
      intro env' hok'
      apply mc_call (mapM_eval3
        (ref_local_eval hok'.2.2.2.2.2.2.2 (u8_val_valid hop_lt))
        (ref_local_eval hok'.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.1 (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
      exact mc_ret_top (ref_local_eval (env_set_self _ 59 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)
    -- Pass block 52 → block 63
    have run_to_b63 : ∀ {body : Code} {last : Execution},
        body = dropCode 24 fn_evmStep.body →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env', st2, []⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
      intro body last hbody hcont
      apply run_to_b52 rfl
      intro env hok
      apply step_range_miss (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) h2 hok
      intro env' hok'; subst hbody; exact hcont env' hok'
    -- Block 63: `16 ≤ op ∧ op ≤ 30` → `fn_stepCmpBitwise`
    by_cases h3 : 16 ≤ op ∧ op ≤ 30
    · obtain ⟨status, stC, hstat_lt, hstepsC, houtC⟩ :=
        call_stepCmpBitwise st2 b e op hrel2 hpc hop_eq h3
      have houtL := lift_disp hstepsC houtC
      refine ⟨status, Memory.cleanupReusing st.nextId stC, hstat_lt, ?_, houtL,
        status_host_iff_of_not_host houtL (fun _ => by rw [← hbyte_ofNat]; exact isHostByte_false_of_inKernel hop_lt (.inr (.inr (.inr (.inl h3)))))⟩
      apply run_to_b63 rfl
      intro env hok
      apply step_range_hit (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) h3.1 h3.2 hok
      intro env' hok'
      apply mc_call (mapM_eval3
        (ref_local_eval hok'.2.2.2.2.2.2.2 (u8_val_valid hop_lt))
        (ref_local_eval hok'.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.1 (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
      exact mc_ret_top (ref_local_eval (env_set_self _ 70 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)
    -- Pass block 63 → block 74
    have run_to_b74 : ∀ {body : Code} {last : Execution},
        body = dropCode 25 fn_evmStep.body →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env', st2, []⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
      intro body last hbody hcont
      apply run_to_b63 rfl
      intro env hok
      apply step_range_miss (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) h3 hok
      intro env' hok'; subst hbody; exact hcont env' hok'
    -- Block 74: `op == 80 || (95 ≤ op && op ≤ 159)` → `fn_stepStack`
    by_cases h4 : op = 80 ∨ (95 ≤ op ∧ op ≤ 159)
    · have h4_split : op = 80 ∨ (95 ≤ op ∧ op ≤ 127) ∨ (128 ≤ op ∧ op ≤ 143) ∨ (144 ≤ op ∧ op ≤ 159) := by omega
      obtain ⟨status, stC, hstat_lt, hstepsC, houtC⟩ :=
        call_stepStack st2 b e op hrel2 hpc hop_eq h4_split
      have houtL := lift_disp hstepsC houtC
      refine ⟨status, Memory.cleanupReusing st.nextId stC, hstat_lt, ?_, houtL,
        status_host_iff_of_not_host houtL (fun _ => by
          rw [← hbyte_ofNat]
          rcases h4 with h80 | h95
          · exact isHostByte_false_of_inKernel hop_lt (.inr (.inr (.inr (.inr (.inl h80)))))
          · exact isHostByte_false_of_inKernel hop_lt (.inr (.inr (.inr (.inr (.inr (.inl h95)))))))⟩
      apply run_to_b74 rfl
      intro env hok
      apply mc_block
      rcases h4 with h80 | ⟨h95, h159⟩
      · apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 80 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
        have hok1 := envOk_set hok (by decide : 32 ≤ 75) (v := .scalar (.bool true))
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self _ 75 _) (bool_val_valid true))
        apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
        have hok2 := envOk_set hok1 (by decide : 32 ≤ 76) (v := .scalar (.bool true))
        apply mc_branch_true (ref_local_eval (env_set_self _ 76 _) (bool_val_valid true))
        apply mc_call (mapM_eval4
          (ref_local_eval hok2.2.2.2.2.2.2.2 (u8_val_valid hop_lt))
          (ref_local_eval hok2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval hok2.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval hok2.2.2.2.1 (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
        exact mc_ret_top (ref_local_eval (env_set_self _ 86 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)
      · apply mc_bind (prim_cmp_u_eval (op := .eq)
          (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 80 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType false)
        have hok1 := envOk_set hok (by decide : 32 ≤ 75) (v := .scalar (.bool false))
        apply mc_block
        apply mc_branch_false (ref_local_eval (env_set_self _ 75 _) (bool_val_valid false))
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env hok1.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 95 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
        have hok2 := envOk_set hok1 (by decide : 32 ≤ 78) (v := .scalar (.bool true))
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self _ 78 _) (bool_val_valid true))
        apply mc_bind (prim_cmp_u_eval (op := .le)
          (scalar_ref_local_eval (scalarEnv_of_env hok2.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 159 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
        have hok3 := envOk_set hok2 (by decide : 32 ≤ 81) (v := .scalar (.bool true))
        apply mc_jump_hit (ref_local_eval (env_set_self _ 81 _) (bool_val_valid true)) (bool_val_hasType true)
        have hok4 := envOk_set hok3 (by decide : 32 ≤ 79) (v := .scalar (.bool true))
        apply mc_jump_hit (ref_local_eval (env_set_self _ 79 _) (bool_val_valid true)) (bool_val_hasType true)
        have hok5 := envOk_set hok4 (by decide : 32 ≤ 76) (v := .scalar (.bool true))
        apply mc_branch_true (ref_local_eval (env_set_self _ 76 _) (bool_val_valid true))
        apply mc_call (mapM_eval4
          (ref_local_eval hok5.2.2.2.2.2.2.2 (u8_val_valid hop_lt))
          (ref_local_eval hok5.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval hok5.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval hok5.2.2.2.1 (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
        exact mc_ret_top (ref_local_eval (env_set_self _ 86 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)
    -- Pass block 74 → block 90
    have run_to_b90 : ∀ {body : Code} {last : Execution},
        body = dropCode 26 fn_evmStep.body →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env', st2, []⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
      intro body last hbody hcont
      apply run_to_b74 rfl
      intro env hok
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq)
        (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 80 < 256)))
        (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType false)
      have hok1 := envOk_set hok (by decide : 32 ≤ 75) (v := .scalar (.bool false))
      apply mc_block
      apply mc_branch_false (ref_local_eval (env_set_self _ 75 _) (bool_val_valid false))
      by_cases h95 : 95 ≤ op
      · have h159 : ¬ op ≤ 159 := by omega
        apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env hok1.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 95 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
        have hok2 := envOk_set hok1 (by decide : 32 ≤ 78) (v := .scalar (.bool true))
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self _ 78 _) (bool_val_valid true))
        apply mc_bind (prim_cmp_u_eval (op := .le)
          (scalar_ref_local_eval (scalarEnv_of_env hok2.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 159 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType false)
        have hok3 := envOk_set hok2 (by decide : 32 ≤ 81) (v := .scalar (.bool false))
        apply mc_jump_hit (ref_local_eval (env_set_self _ 81 _) (bool_val_valid false)) (bool_val_hasType false)
        have hok4 := envOk_set hok3 (by decide : 32 ≤ 79) (v := .scalar (.bool false))
        apply mc_jump_hit (ref_local_eval (env_set_self _ 79 _) (bool_val_valid false)) (bool_val_hasType false)
        have hok5 := envOk_set hok4 (by decide : 32 ≤ 76) (v := .scalar (.bool false))
        apply mc_branch_false (ref_local_eval (env_set_self _ 76 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        subst hbody; exact hcont _ (envOk_set hok5 (by decide : 32 ≤ 74))
      · apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env hok1.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 95 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType false)
        have hok2 := envOk_set hok1 (by decide : 32 ≤ 78) (v := .scalar (.bool false))
        apply mc_block
        apply mc_branch_false (ref_local_eval (env_set_self _ 78 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval (bool_val_valid false)) (bool_val_hasType false)
        have hok3 := envOk_set hok2 (by decide : 32 ≤ 79) (v := .scalar (.bool false))
        apply mc_jump_hit (ref_local_eval (env_set_self _ 79 _) (bool_val_valid false)) (bool_val_hasType false)
        have hok4 := envOk_set hok3 (by decide : 32 ≤ 76) (v := .scalar (.bool false))
        apply mc_branch_false (ref_local_eval (env_set_self _ 76 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        subst hbody; exact hcont _ (envOk_set hok4 (by decide : 32 ≤ 74))
    -- Block 90: `op ∈ {86..91}` → `fn_stepControlFlow`
    have run_b90_cond : ∀ {env : MemoryAir.Env} {callBranch rest : Code} {last : Execution},
        EnvOk env →
        (∀ env', EnvOk env' →
          env' 112 = some (.scalar (.bool (decide (86 ≤ op ∧ op ≤ 91)))) →
          Steps Generated.functions
            (.suspended ⟨⟨u8Ty, st.nextId, args,
              ⟨.branch (.local 112) callBranch (.jump 90 (.constant (.scalar .unit))),
               env', st2, [.block 90 (.scalar .unit) rest]⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args,
            ⟨.block 90 (.scalar .unit) (
              .bind 91 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 86))))) <|
              .block 92 (.scalar .bool) (.branch (.local 91) (.jump 92 (.constant (.scalar (.bool true))))
                (.bind 94 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 87))))) <| .jump 92 (.local 94))) <|
              .block 97 (.scalar .bool) (.branch (.local 92) (.jump 97 (.constant (.scalar (.bool true))))
                (.bind 99 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 88))))) <| .jump 97 (.local 99))) <|
              .block 102 (.scalar .bool) (.branch (.local 97) (.jump 102 (.constant (.scalar (.bool true))))
                (.bind 104 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 89))))) <| .jump 102 (.local 104))) <|
              .block 107 (.scalar .bool) (.branch (.local 102) (.jump 107 (.constant (.scalar (.bool true))))
                (.bind 109 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 90))))) <| .jump 107 (.local 109))) <|
              .block 112 (.scalar .bool) (.branch (.local 107) (.jump 112 (.constant (.scalar (.bool true))))
                (.bind 114 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 91))))) <| .jump 112 (.local 114))) <|
              .branch (.local 112) callBranch (.jump 90 (.constant (.scalar .unit)))
            ) rest, env, st2, []⟩⟩, [], .reuse⟩) last := by
      intro env callBranch rest last hok hcont
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq) (res := decide (op = 86))
        (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 86 < 256)))
        (by simp only [Scalar.Comparison.eval]; by_cases h : op = 86 <;> simp [h] <;> omega)) (bool_val_hasType _)
      have hok1 := envOk_set hok (by decide : 32 ≤ 91) (v := .scalar (.bool (decide (op = 86))))
      apply step_or_eq (by decide) (by decide) (by decide) (env_set_self _ 91 _) hok1
      intro e1 hok2 he1
      apply step_or_eq (by decide) (by decide) (by decide) he1 hok2
      intro e2 hok3 he2
      apply step_or_eq (by decide) (by decide) (by decide) he2 hok3
      intro e3 hok4 he3
      apply step_or_eq (by decide) (by decide) (by decide) he3 hok4
      intro e4 hok5 he4
      apply step_or_eq (by decide) (by decide) (by decide) he4 hok5
      intro e5 hok6 he5
      have hbool : (decide (op = 86) || decide (op = 87) || decide (op = 88) || decide (op = 89) || decide (op = 90) || decide (op = 91)) =
          decide (86 ≤ op ∧ op ≤ 91) := by
        by_cases h : 86 ≤ op ∧ op ≤ 91
        · have : op = 86 ∨ op = 87 ∨ op = 88 ∨ op = 89 ∨ op = 90 ∨ op = 91 := by omega
          rcases this with h | h | h | h | h | h <;> simp [h]
        · simp only [decide_eq_false h, Bool.or_eq_false_iff, decide_eq_false_iff_not]; omega
      rw [hbool] at he5
      exact hcont e5 hok6 he5
    by_cases h5 : 86 ≤ op ∧ op ≤ 91
    · obtain ⟨status, stC, hstat_lt, hstepsC, houtC⟩ :=
        call_stepControlFlow st2 b e op hrel2 hpc hop_eq h5
      have houtL := lift_disp hstepsC houtC
      refine ⟨status, Memory.cleanupReusing st.nextId stC, hstat_lt, ?_, houtL,
        status_host_iff_of_not_host houtL (fun _ => by rw [← hbyte_ofNat]; exact isHostByte_false_of_inKernel hop_lt (.inr (.inr (.inr (.inr (.inr (.inr (.inl h5))))))))⟩
      apply run_to_b90 rfl
      intro env hok
      apply run_b90_cond hok
      intro env' hok' he112
      rw [decide_eq_true h5] at he112
      apply mc_branch_true (ref_local_eval he112 (bool_val_valid true))
      apply mc_call (mapM_eval4
        (ref_local_eval hok'.2.2.2.2.2.2.2 (u8_val_valid hop_lt))
        (ref_local_eval hok'.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.2.2.2.1 (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
      exact mc_ret_top (ref_local_eval (env_set_self _ 117 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)
    -- Pass block 90 → block 121
    have run_to_b121 : ∀ {body : Code} {last : Execution},
        body = dropCode 27 fn_evmStep.body →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env', st2, []⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
      intro body last hbody hcont
      apply run_to_b90 rfl
      intro env hok
      apply run_b90_cond hok
      intro env' hok' he112
      rw [decide_eq_false h5] at he112
      apply mc_branch_false (ref_local_eval he112 (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      subst hbody; exact hcont _ (envOk_set hok' (by decide : 32 ≤ 90))
    -- Block 121: `op ∈ {81, 82, 83, 94, 243, 253}` → `fn_stepMemory`
    have run_b121_cond : ∀ {env : MemoryAir.Env} {callBranch rest : Code} {last : Execution},
        EnvOk env →
        (∀ env', EnvOk env' →
          env' 143 = some (.scalar (.bool (decide (op = 81 ∨ op = 82 ∨ op = 83 ∨ op = 94 ∨ op = 243 ∨ op = 253)))) →
          Steps Generated.functions
            (.suspended ⟨⟨u8Ty, st.nextId, args,
              ⟨.branch (.local 143) callBranch (.jump 121 (.constant (.scalar .unit))),
               env', st2, [.block 121 (.scalar .unit) rest]⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args,
            ⟨.block 121 (.scalar .unit) (
              .bind 122 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 81))))) <|
              .block 123 (.scalar .bool) (.branch (.local 122) (.jump 123 (.constant (.scalar (.bool true))))
                (.bind 125 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 82))))) <| .jump 123 (.local 125))) <|
              .block 128 (.scalar .bool) (.branch (.local 123) (.jump 128 (.constant (.scalar (.bool true))))
                (.bind 130 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 83))))) <| .jump 128 (.local 130))) <|
              .block 133 (.scalar .bool) (.branch (.local 128) (.jump 133 (.constant (.scalar (.bool true))))
                (.bind 135 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 94))))) <| .jump 133 (.local 135))) <|
              .block 138 (.scalar .bool) (.branch (.local 133) (.jump 138 (.constant (.scalar (.bool true))))
                (.bind 140 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 243))))) <| .jump 138 (.local 140))) <|
              .block 143 (.scalar .bool) (.branch (.local 138) (.jump 143 (.constant (.scalar (.bool true))))
                (.bind 145 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 253))))) <| .jump 143 (.local 145))) <|
              .branch (.local 143) callBranch (.jump 121 (.constant (.scalar .unit)))
            ) rest, env, st2, []⟩⟩, [], .reuse⟩) last := by
      intro env callBranch rest last hok hcont
      apply mc_block
      apply mc_bind (prim_cmp_u_eval (op := .eq) (res := decide (op = 81))
        (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
        (scalar_ref_const_eval (u8_scalar_valid (by decide : 81 < 256)))
        (by simp only [Scalar.Comparison.eval]; by_cases h : op = 81 <;> simp [h] <;> omega)) (bool_val_hasType _)
      have hok1 := envOk_set hok (by decide : 32 ≤ 122) (v := .scalar (.bool (decide (op = 81))))
      apply step_or_eq (by decide) (by decide) (by decide) (env_set_self _ 122 _) hok1
      intro e1 hok2 he1
      apply step_or_eq (by decide) (by decide) (by decide) he1 hok2
      intro e2 hok3 he2
      apply step_or_eq (by decide) (by decide) (by decide) he2 hok3
      intro e3 hok4 he3
      apply step_or_eq (by decide) (by decide) (by decide) he3 hok4
      intro e4 hok5 he4
      apply step_or_eq (by decide) (by decide) (by decide) he4 hok5
      intro e5 hok6 he5
      have hbool : (decide (op = 81) || decide (op = 82) || decide (op = 83) || decide (op = 94) || decide (op = 243) || decide (op = 253)) =
          decide (op = 81 ∨ op = 82 ∨ op = 83 ∨ op = 94 ∨ op = 243 ∨ op = 253) := by
        by_cases h : op = 81 ∨ op = 82 ∨ op = 83 ∨ op = 94 ∨ op = 243 ∨ op = 253
        · rcases h with h | h | h | h | h | h <;> simp [h]
        · simp only [decide_eq_false h, Bool.or_eq_false_iff, decide_eq_false_iff_not]; omega
      rw [hbool] at he5
      exact hcont e5 hok6 he5
    by_cases h6 : op = 81 ∨ op = 82 ∨ op = 83 ∨ op = 94 ∨ op = 243 ∨ op = 253
    · obtain ⟨status, stC, hstepsC, houtC⟩ :=
        call_stepMemory st2 b e op hrel2 hpc hop_eq.symm h6
      have hstat_lt : status < 256 :=
        steps_finished_u8_lt (rfl : Generated.functions[FunctionId.fn_stepMemory]? = some fn_stepMemory) rfl hstepsC
      have houtL := lift_disp hstepsC houtC
      refine ⟨status, Memory.cleanupReusing st.nextId stC, hstat_lt, ?_, houtL,
        status_host_iff_of_not_host houtL (fun _ => by rw [← hbyte_ofNat]; exact isHostByte_false_of_inKernel hop_lt (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h6)))))))))⟩
      apply run_to_b121 rfl
      intro env hok
      apply run_b121_cond hok
      intro env' hok' he143
      rw [decide_eq_true h6] at he143
      apply mc_branch_true (ref_local_eval he143 (bool_val_valid true))
      apply mc_call (mapM_eval4
        (ref_local_eval hok'.2.2.2.2.2.2.2 (u8_val_valid hop_lt))
        (ref_local_eval hok'.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.2.1 (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
      exact mc_ret_top (ref_local_eval (env_set_self _ 148 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)
    -- Pass block 121 → block 152
    have run_to_b152 : ∀ {body : Code} {last : Execution},
        body = dropCode 28 fn_evmStep.body →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env', st2, []⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
      intro body last hbody hcont
      apply run_to_b121 rfl
      intro env hok
      apply run_b121_cond hok
      intro env' hok' he143
      rw [decide_eq_false h6] at he143
      apply mc_branch_false (ref_local_eval he143 (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      subst hbody; exact hcont _ (envOk_set hok' (by decide : 32 ≤ 121))
    -- Block 152: `(53 ≤ op ∧ op ≤ 57) ∨ op = 61 ∨ op = 62` → `fn_stepDataOps`
    have run_b152_cond : ∀ {env : MemoryAir.Env} {callBranch rest : Code} {last : Execution},
        EnvOk env →
        (∀ env', EnvOk env' →
          env' 164 = some (.scalar (.bool (decide ((53 ≤ op ∧ op ≤ 57) ∨ op = 61 ∨ op = 62)))) →
          Steps Generated.functions
            (.suspended ⟨⟨u8Ty, st.nextId, args,
              ⟨.branch (.local 164) callBranch (.jump 152 (.constant (.scalar .unit))),
               env', st2, [.block 152 (.scalar .unit) rest]⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args,
            ⟨.block 152 (.scalar .unit) (
              .bind 153 (.scalar .bool) (.memory (.scalar (.comparison .ge (.local 31) (.constant (.int false 8 53))))) <|
              .block 154 (.scalar .bool) (
                .branch (.local 153)
                  (.bind 156 (.scalar .bool) (.memory (.scalar (.comparison .le (.local 31) (.constant (.int false 8 57))))) <|
                   .jump 154 (.local 156))
                  (.jump 154 (.constant (.scalar (.bool false))))
              ) <|
              .block 159 (.scalar .bool) (.branch (.local 154) (.jump 159 (.constant (.scalar (.bool true))))
                (.bind 161 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 61))))) <| .jump 159 (.local 161))) <|
              .block 164 (.scalar .bool) (.branch (.local 159) (.jump 164 (.constant (.scalar (.bool true))))
                (.bind 166 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 62))))) <| .jump 164 (.local 166))) <|
              .branch (.local 164) callBranch (.jump 152 (.constant (.scalar .unit)))
            ) rest, env, st2, []⟩⟩, [], .reuse⟩) last := by
      intro env callBranch rest last hok hcont
      apply mc_block
      have hcont154 : ∀ env1, EnvOk env1 →
          env1 154 = some (.scalar (.bool (decide (53 ≤ op ∧ op ≤ 57)))) →
          Steps Generated.functions
            (.suspended ⟨⟨u8Ty, st.nextId, args,
              ⟨.block 159 (.scalar .bool) (.branch (.local 154) (.jump 159 (.constant (.scalar (.bool true))))
                  (.bind 161 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 61))))) <| .jump 159 (.local 161))) <|
                .block 164 (.scalar .bool) (.branch (.local 159) (.jump 164 (.constant (.scalar (.bool true))))
                  (.bind 166 (.scalar .bool) (.memory (.scalar (.comparison .eq (.local 31) (.constant (.int false 8 62))))) <| .jump 164 (.local 166))) <|
                .branch (.local 164) callBranch (.jump 152 (.constant (.scalar .unit))),
               env1, st2, [.block 152 (.scalar .unit) rest]⟩⟩, [], .reuse⟩) last := by
        intro env1 hok1 he154
        apply step_or_eq (by decide) (by decide) (by decide) he154 hok1
        intro e2 hok2 he2
        apply step_or_eq (by decide) (by decide) (by decide) he2 hok2
        intro e3 hok3 he3
        have hbool : (decide (53 ≤ op ∧ op ≤ 57) || decide (op = 61) || decide (op = 62)) =
            decide ((53 ≤ op ∧ op ≤ 57) ∨ op = 61 ∨ op = 62) := by
          by_cases h : (53 ≤ op ∧ op ≤ 57) ∨ op = 61 ∨ op = 62
          · rcases h with h | h | h <;> simp [h]
          · simp only [decide_eq_false h, Bool.or_eq_false_iff, decide_eq_false_iff_not]; omega
        rw [hbool] at he3
        exact hcont e3 hok3 he3
      by_cases h53 : 53 ≤ op
      · apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 53 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
        have hok1 := envOk_set hok (by decide : 32 ≤ 153) (v := .scalar (.bool true))
        apply mc_block
        apply mc_branch_true (ref_local_eval (env_set_self _ 153 _) (bool_val_valid true))
        apply mc_bind (prim_cmp_u_eval (op := .le) (res := decide (53 ≤ op ∧ op ≤ 57))
          (scalar_ref_local_eval (scalarEnv_of_env hok1.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 57 < 256)))
          (by simp only [Scalar.Comparison.eval]; by_cases h : op ≤ 57 <;> simp [h53, h] <;> omega)) (bool_val_hasType _)
        have hok2 := envOk_set hok1 (by decide : 32 ≤ 156) (v := .scalar (.bool (decide (53 ≤ op ∧ op ≤ 57))))
        apply mc_jump_hit (ref_local_eval (env_set_self _ 156 _) (bool_val_valid _)) (bool_val_hasType _)
        exact hcont154 _ (envOk_set hok2 (by decide : 32 ≤ 154)) (env_set_self _ 154 _)
      · apply mc_bind (prim_cmp_u_eval (op := .ge)
          (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 53 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType false)
        have hok1 := envOk_set hok (by decide : 32 ≤ 153) (v := .scalar (.bool false))
        apply mc_block
        apply mc_branch_false (ref_local_eval (env_set_self _ 153 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval (bool_val_valid false)) (bool_val_hasType false)
        have hf : decide (53 ≤ op ∧ op ≤ 57) = false := decide_eq_false (by omega)
        exact hcont154 _ (envOk_set hok1 (by decide : 32 ≤ 154)) (by rw [hf]; exact env_set_self _ 154 _)
    by_cases h7 : (53 ≤ op ∧ op ≤ 57) ∨ op = 61 ∨ op = 62
    · have h7_split : op = 53 ∨ op = 54 ∨ op = 55 ∨ op = 56 ∨ op = 57 ∨ op = 61 ∨ op = 62 := by omega
      obtain ⟨status, stC, hstepsC, houtC⟩ :=
        call_stepDataOps st2 b e op hrel2 hpc hop_eq.symm h7_split
      have hstat_lt : status < 256 :=
        steps_finished_u8_lt (rfl : Generated.functions[FunctionId.fn_stepDataOps]? = some fn_stepDataOps) rfl hstepsC
      have houtL := lift_disp hstepsC houtC
      refine ⟨status, Memory.cleanupReusing st.nextId stC, hstat_lt, ?_, houtL,
        status_host_iff_of_not_host houtL (fun _ => by rw [← hbyte_ofNat]; exact isHostByte_false_of_inKernel hop_lt (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr h7)))))))))⟩
      apply run_to_b152 rfl
      intro env hok
      apply run_b152_cond hok
      intro env' hok' he164
      rw [decide_eq_true h7] at he164
      apply mc_branch_true (ref_local_eval he164 (bool_val_valid true))
      apply mc_call (mapM_eval7
        (ref_local_eval hok'.2.2.2.2.2.2.2 (u8_val_valid hop_lt))
        (ref_local_eval hok'.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.2.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.2.2.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.2.2.2.2.1 (ptr_val_valid _ _ _ _))
        (ref_local_eval hok'.2.2.2.2.2.2.1 (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
      exact mc_ret_top (ref_local_eval (env_set_self _ 169 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)
    -- Pass block 152 → block 173 (host opcodes)
    have run_to_b173 : ∀ {body : Code} {last : Execution},
        body = dropCode 29 fn_evmStep.body →
        (∀ env', EnvOk env' →
          Steps Generated.functions (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨body, env', st2, []⟩⟩, [], .reuse⟩) last) →
        Steps Generated.functions (start Generated.functions FunctionId.fn_evmStep args st .reuse) last := by
      intro body last hbody hcont
      apply run_to_b152 rfl
      intro env hok
      apply run_b152_cond hok
      intro env' hok' he164
      rw [decide_eq_false h7] at he164
      apply mc_branch_false (ref_local_eval he164 (bool_val_valid false))
      apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
      subst hbody; exact hcont _ (envOk_set hok' (by decide : 32 ≤ 152))
    -- Block 173: host opcodes (`inRangeList hostRange1 || hostRange2 || hostRange3`)
    have hhost_eq := host_ranges_eq_isHostByte ⟨op, hop_lt⟩
    dsimp only at hhost_eq
    by_cases h8 : isHostByte (UInt8.ofNat op) = true
    · -- Host opcode: `ret 10` (`statusHostOp`)
      let after := Memory.cleanupReusing st.nextId st2
      have hbd2 : HeapBoundedBy st2.heap st.nextId (max 8 st.nextAddress) :=
        hpb02.2 st.nextId (Nat.le_refl _) (max 8 st.nextAddress) (fun entry hmem _ => by
          have hv := hv0
          simp only [State.valid, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at hv
          have hch := hv.1.2 entry hmem
          cases hl : entry.2.type.layout with
          | none => simp [hl] at hch
          | some shape =>
            simp only [hl, Bool.and_eq_true, decide_eq_true_eq] at hch
            exact Nat.le_trans (by simpa [hl] using hch.2.1.2) (Nat.le_max_right _ _))
      have hna_after : after.nextAddress ≤ max 8 st.nextAddress := by
        have := cleanupReusing_nextAddress_le (cursor := max 8 st.nextAddress)
          (st := st2) (mark := st.nextId) hbd2
        simpa [Nat.max_eq_right (Nat.le_max_left 8 st.nextAddress)] using this
      have hunch_after : CallerHeapUnchanged st after := by
        intro id hid
        rw [cleanupReusing_lookup_lt st2 st.nextId id hid]
        exact hpres02 id hid
      have hrel_after : FrameRel after b e 4096 :=
        frameRel_of_unchanged hrel (Memory.cleanupReusing_valid st2 st.nextId hv2)
          (cleanupReusing_nextAddress_pos st.nextId st2) hna_after hunch_after
      refine ⟨statusHostOp, after, by decide, ?_, ?_, ?_⟩
      · apply run_to_b173 rfl
        intro env hok
        apply mc_block
        apply mc_block
        cases hr1 : inRangeList hostRange1 op with
        | true =>
          apply mc_bind (prim_inRanges_u8_eval
            (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt)) hr1) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 46641 _) (bool_val_valid true))
          apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
          apply mc_branch_true (ref_local_eval (env_set_self _ 175 _) (bool_val_valid true))
          exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 10 < 256))) (u8_val_hasType (by decide))
        | false =>
          apply mc_bind (prim_inRanges_u8_eval
            (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt)) hr1) (bool_val_hasType false)
          have hok1 := envOk_set hok (by decide : 32 ≤ 46641) (v := .scalar (.bool false))
          apply mc_branch_false (ref_local_eval (env_set_self _ 46641 _) (bool_val_valid false))
          cases hr2 : inRangeList hostRange2 op with
          | true =>
            apply mc_bind (prim_inRanges_u8_eval
              (scalar_ref_local_eval (scalarEnv_of_env hok1.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt)) hr2) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 46642 _) (bool_val_valid true))
            apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 175 _) (bool_val_valid true))
            exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 10 < 256))) (u8_val_hasType (by decide))
          | false =>
            have hr3 : inRangeList hostRange3 op = true := by
              rw [hr1, hr2] at hhost_eq; simpa [h8] using hhost_eq
            apply mc_bind (prim_inRanges_u8_eval
              (scalar_ref_local_eval (scalarEnv_of_env hok1.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt)) hr2) (bool_val_hasType false)
            have hok2 := envOk_set hok1 (by decide : 32 ≤ 46642) (v := .scalar (.bool false))
            apply mc_branch_false (ref_local_eval (env_set_self _ 46642 _) (bool_val_valid false))
            apply mc_bind (prim_inRanges_u8_eval
              (scalar_ref_local_eval (scalarEnv_of_env hok2.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt)) hr3) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 46643 _) (bool_val_valid true))
            apply mc_jump_hit (ref_const_eval (bool_val_valid true)) (bool_val_hasType true)
            apply mc_branch_true (ref_local_eval (env_set_self _ 175 _) (bool_val_valid true))
            exact mc_ret_top (ref_const_eval (u8_val_valid (by decide : 10 < 256))) (u8_val_hasType (by decide))
      · simp only [StepOutcomeRel, statusHostOp, statusRunning, statusStop, statusRet, statusRevert,
          show (10 : Nat) ≠ 0 by decide, show (10 : Nat) ≠ 1 by decide, show (10 : Nat) ≠ 2 by decide,
          show (10 : Nat) ≠ 3 by decide, ↓reduceIte]
        exact ⟨hpc, by rw [← hbyte_ofNat]; exact h8, hrel_after, hunch_after⟩
      · exact ⟨fun _ => ⟨hpc, by rw [← hbyte_ofNat]; exact h8⟩, fun _ => rfl⟩
    · -- Invalid opcode fallthrough: `call fn_haltError [regs, 8]`
      have h8f : isHostByte (UInt8.ofNat op) = false := Bool.eq_false_iff.mpr h8
      rw [h8f] at hhost_eq
      have hr1 : inRangeList hostRange1 op = false := by
        cases h : inRangeList hostRange1 op <;> simp [h] at hhost_eq ⊢
      have hr2 : inRangeList hostRange2 op = false := by
        cases h : inRangeList hostRange2 op <;> simp [hr1, h] at hhost_eq ⊢
      have hr3 : inRangeList hostRange3 op = false := by
        simpa [hr1, hr2] using hhost_eq
      have hnone_op : EthLib.Execution.Evm.Op.ofByte .fusaka (byteAt e.code e.pc) = none := by
        rw [← hbyte_ofNat]
        exact op_ofByte_none_of_invalid op hop_lt h0 h1 h2 h3 h4 h5 h6 h7 h8f
      obtain ⟨stH, hstepsH, _, _, _, _, hgasH, _, _⟩ :=
        call_haltError st2 b.regsAddr 8 hv2 hpos2 (by omega) hregs2 (by decide)
      let after := Memory.cleanupReusing st.nextId stH
      have hlu_regsH : after.heap.lookup b.regsAddr.allocation = stH.heap.lookup b.regsAddr.allocation :=
        cleanupReusing_lookup_lt stH st.nextId b.regsAddr.allocation hregs_lt
      have hgas_after : Memory.load after (regPtr b regGas) = .ok (u64Val 0) := by
        have := (Memory.load_eq_of_lookup stH after true false u64Ty
          ⟨b.regsAddr.allocation, b.regsAddr.offset + 8 * regGas⟩ hlu_regsH).trans
          (by simpa [hrel.regsReg.1] using hgasH)
        simpa [regPtr] using this
      refine ⟨statusInvalidOpcode, after, by decide, ?_, ?_, ?_⟩
      · apply run_to_b173 rfl
        intro env hok
        apply mc_block
        apply mc_block
        apply mc_bind (prim_inRanges_u8_eval
          (scalar_ref_local_eval (scalarEnv_of_env hok.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt)) hr1) (bool_val_hasType false)
        have hok1 := envOk_set hok (by decide : 32 ≤ 46641) (v := .scalar (.bool false))
        apply mc_branch_false (ref_local_eval (env_set_self _ 46641 _) (bool_val_valid false))
        apply mc_bind (prim_inRanges_u8_eval
          (scalar_ref_local_eval (scalarEnv_of_env hok1.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt)) hr2) (bool_val_hasType false)
        have hok2 := envOk_set hok1 (by decide : 32 ≤ 46642) (v := .scalar (.bool false))
        apply mc_branch_false (ref_local_eval (env_set_self _ 46642 _) (bool_val_valid false))
        apply mc_bind (prim_inRanges_u8_eval
          (scalar_ref_local_eval (scalarEnv_of_env hok2.2.2.2.2.2.2.2) (u8_scalar_valid hop_lt)) hr3) (bool_val_hasType false)
        have hok3 := envOk_set hok2 (by decide : 32 ≤ 46643) (v := .scalar (.bool false))
        apply mc_branch_false (ref_local_eval (env_set_self _ 46643 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval (bool_val_valid false)) (bool_val_hasType false)
        have hok4 := envOk_set hok3 (by decide : 32 ≤ 175) (v := .scalar (.bool false))
        apply mc_branch_false (ref_local_eval (env_set_self _ 175 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        have hok5 := envOk_set hok4 (by decide : 32 ≤ 173) (v := .scalar .unit)
        apply mc_call (mapM_eval2
          (ref_local_eval hok5.1 (ptr_val_valid _ _ _ _))
          (ref_const_eval (u8_val_valid (by decide : 8 < 256)))) hstepsH (u8_val_hasType (by decide))
        exact mc_ret_top (ref_local_eval (env_set_self _ 185 _) (u8_val_valid (by decide))) (u8_val_hasType (by decide))
      · simp only [StepOutcomeRel, statusInvalidOpcode, statusRunning, statusStop, statusRet,
          statusRevert, statusHostOp, statusMemCapExceeded,
          show (8 : Nat) ≠ 0 by decide, show (8 : Nat) ≠ 1 by decide, show (8 : Nat) ≠ 2 by decide,
          show (8 : Nat) ≠ 3 by decide, show (8 : Nat) ≠ 10 by decide, show (8 : Nat) ≠ 11 by decide,
          ↓reduceIte]
        exact ⟨⟨.invalidOpcode (byteAt e.code e.pc), ethlib_step_invalid e hpc hnone_op,
          by simp [EvmError.aborts], rfl⟩, hgas_after⟩
      · exact ⟨fun h => absurd h (by decide), fun ⟨_, hh⟩ => by rw [← hbyte_ofNat, h8f] at hh; cases hh⟩

/-! ## `fn_evm_step` (id 25) top-level single-step refinement -/

/-- Main single-step refinement theorem: Zean-lifted Zig `evm_step` (id 25) directly
    refines `EthLib.Execution.Evm.step .fusaka` on every valid `FrameRel` state. -/
theorem zig_evm_step_refines_ethlib (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_step (stepArgs b) st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 4096 ∧
      (status = statusHostOp ↔ e.pc < e.code.size ∧ isHostByte (byteAt e.code e.pc) = true) := by
  let args := stepArgs b
  have hacc := evm_step_accepts st b e hrel
  obtain ⟨status, stC, hstat_lt, hstepsC, houtC, hhostC⟩ := call_evmStep st b e hrel
  have hout_after : StepOutcomeRel st (Memory.cleanupReusing st.nextId stC) b status e 4096 :=
    stepOutcomeRel_lift_cleanup hrel (by decide) (preservesHeapBounds_refl st) (fun _ _ => rfl) hstepsC houtC
  refine ⟨status, Memory.cleanupReusing st.nextId stC, hstat_lt, ?_, hout_after, hhostC⟩
  apply mc_start (fn := fn_evm_step) rfl hacc
  dsimp only [fn_evm_step]
  apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 2) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 3) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 4) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 5) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 6) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_call (mapM_eval7
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_self]) (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
  exact mc_ret_top (ref_local_eval (env_set_self _ 7 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)

/-- Fuel-indexed `MemoryCallMachine.run` corollary for `fn_evm_step` (id 25). -/
theorem zig_evm_step_run_refines_ethlib (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    ∃ fuel status after,
      status < 256 ∧
      MemoryCallMachine.run Generated.functions fuel FunctionId.fn_evm_step (stepArgs b) st .reuse =
        .finished (.ok (u8Val status)) after ∧
      StepOutcomeRel st after b status e 4096 ∧
      (status = statusHostOp ↔ e.pc < e.code.size ∧ isHostByte (byteAt e.code e.pc) = true) := by
  obtain ⟨status, after, hstat_lt, hsteps, hout, hhost⟩ := zig_evm_step_refines_ethlib st b e hrel
  obtain ⟨fuel, hrun⟩ := mc_run_of_steps hsteps
  exact ⟨fuel, status, after, hstat_lt, hrun, hout, hhost⟩

/-! ## `fn_evmRun` (id 26) and `fn_evm_run` (id 27) multi-step refinement & termination -/

/-- Multi-step refinement and guaranteed termination of `verified_evm.evmRun` (id 26):
    starting from any valid `FrameRel st b e 4096` state, `evmRun` executes a finite
    sequence of exact in-kernel `EthLib.Execution.Evm.step .fusaka` transitions
    (terminating by strict decrease of `EthLib.Execution.Evm.measure`) until the first
    non-running outcome (`stop`, `return`, `revert`, `host_op`, `mem_cap_exceeded`, or
    exceptional halt), with exact host-boundary iff characterization at `eLast`. -/
theorem call_evmRun (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    ∃ status after eLast sLast,
      status < 256 ∧
      status ≠ statusRunning ∧
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evmRun (stepArgs b) st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      EthLibRunRel e eLast ∧
      FrameRel sLast b eLast 4096 ∧
      StepOutcomeRel sLast after b status eLast 4096 ∧
      (status = statusHostOp ↔ eLast.pc < eLast.code.size ∧ isHostByte (byteAt eLast.code eLast.pc) = true) := by
  let args := stepArgs b
  have hacc := evmRun_accepts st b e hrel
  have hv0 := hrel.stateValid
  have hlt0 : ∀ entry ∈ st.heap, entry.1 < st.nextId := fun entry hmem => by
    have hv := hv0
    simp only [State.valid, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at hv
    exact (hv.1.2 entry hmem).1.1
  let loopBody : Code :=
    .bind 11 (.scalar (.int false 8))
      (.call FunctionId.fn_evmStep [(.local 0), (.local 1), (.local 2), (.local 3), (.local 4), (.local 5), (.local 6)]) <|
    .block 12 (.scalar .unit) (
      .bind 13 (.scalar .bool) (.memory (.scalar (.comparison .ne (.local 11) (.constant (.int false 8 0))))) <|
      .branch (.local 13)
        (.ret (.local 11))
        (.jump 12 (.constant (.scalar .unit)))
    ) <|
    (.repeat rfl 8)
  let ArgsOk (env : MemoryAir.Env) : Prop :=
    env 0 = some (.pointer regsPtrTy b.regsAddr) ∧
    env 1 = some (.pointer stackPtrTy b.stackAddr) ∧
    env 2 = some (.pointer memPtrTy b.memAddr) ∧
    env 3 = some (.pointer roBytePtrTy b.codeAddr) ∧
    env 4 = some (.pointer roBytePtrTy b.validJdAddr) ∧
    env 5 = some (.pointer roBytePtrTy b.calldataAddr) ∧
    env 6 = some (.pointer roBytePtrTy b.returndataAddr)
  -- Strong induction on `EthLib.Execution.Evm.measure eCur`
  have hloop : ∀ (n : Nat) (stCur : State) (eCur : Evm .fusaka Nat) (env : MemoryAir.Env),
      EthLib.Execution.Evm.measure eCur ≤ n →
      FrameRel stCur b eCur 4096 →
      (∀ entry ∈ stCur.heap, entry.1 < st.nextId) →
      ArgsOk env →
      ∃ status after eLast sLast,
        status < 256 ∧
        status ≠ statusRunning ∧
        Steps Generated.functions
          (.suspended ⟨⟨u8Ty, st.nextId, args, ⟨loopBody, env, stCur, [.loop 8 loopBody]⟩⟩, [], .reuse⟩)
          (.finished (.ok (u8Val status)) after) ∧
        EthLibRunRel eCur eLast ∧
        FrameRel sLast b eLast 4096 ∧
        StepOutcomeRel sLast after b status eLast 4096 ∧
        (status = statusHostOp ↔ eLast.pc < eLast.code.size ∧ isHostByte (byteAt eLast.code eLast.pc) = true) := by
    intro n
    induction n with
    | zero =>
      intro stCur eCur _ hmeas hrelC _ _
      -- Impossible: `eCur.running = true` implies `measure eCur ≥ 1`
      have hrun := hrelC.running
      simp [EthLib.Execution.Evm.measure, hrun] at hmeas
    | succ m ih =>
      intro stCur eCur env hmeas hrelC hltC haok
      obtain ⟨status, st1, hstat_lt, hsteps1, hout1, hhost1⟩ := call_evmStep stCur b eCur hrelC
      have hlt1 : ∀ entry ∈ st1.heap, entry.1 < st.nextId :=
        steps_start_reuse_heap_lt hsteps1 hltC
      by_cases hrun_stat : status = statusRunning
      · -- Running step: strict decrease in EthLib.Execution.Evm.measure, then repeat loop!
        subst hrun_stat
        have hnhCur : eCur.pc < eCur.code.size → isHostByte (byteAt eCur.code eCur.pc) = false := by
          intro hpc
          cases hb : isHostByte (byteAt eCur.code eCur.pc) with
          | false => rfl
          | true =>
            have h0eq10 : statusRunning = statusHostOp := hhost1.mpr ⟨hpc, hb⟩
            cases h0eq10
        have hout1' := hout1
        simp only [StepOutcomeRel, statusRunning, ↓reduceIte] at hout1'
        obtain ⟨e1, hstep_e1, hrel1⟩ := hout1'
        have hdec : EthLib.Execution.Evm.measure e1 < EthLib.Execution.Evm.measure eCur := by
          have := EthLib.Execution.Evm.step_decreases .fusaka hrelC.running hstep_e1
          simpa [StepResult.Decreases] using this
        let env11 := env.set 11 (u8Val 0)
        let env13 := env11.set 13 (.scalar (.bool false))
        let env12 := env13.set 12 (.scalar .unit)
        have haok12 : ArgsOk env12 := by
          rcases haok with ⟨h0, h1, h2, h3, h4, h5, h6⟩
          refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
            simp [env12, env13, env11, env_set_ne, h0, h1, h2, h3, h4, h5, h6]
        obtain ⟨statF, afterF, eLast, sLast, hstatF_lt, hstatF_ne, hstepsF, hrunRel, hrelLast, houtLast, hhostLast⟩ :=
          ih st1 e1 env12 (by omega) hrel1 hlt1 haok12
        refine ⟨statF, afterF, eLast, sLast, hstatF_lt, hstatF_ne, ?_,
          .step hrelC.running hnhCur hstep_e1 hrunRel, hrelLast, houtLast, hhostLast⟩
        dsimp only [loopBody]
        apply mc_call (mapM_eval7
          (ref_local_eval haok.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.2.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.2.2.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.2.2.2.2 (ptr_val_valid _ _ _ _))) hsteps1 (u8_val_hasType hstat_lt)
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ne)
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self _ 11 _)) (u8_scalar_valid hstat_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256)))
          (by decide)) (bool_val_hasType false)
        apply mc_branch_false (ref_local_eval (env_set_self _ 13 _) (bool_val_valid false))
        apply mc_jump_hit (ref_const_eval unit_val_valid) unit_val_hasType
        apply mc_repeat_hit
        exact hstepsF
      · -- Non-running status: return `status` immediately!
        have hout_after : StepOutcomeRel stCur (Memory.cleanupReusing st.nextId st1) b status eCur 4096 := by
          rw [cleanupReusing_eq_reclaim_of_heap_lt hlt1]
          exact stepOutcomeRel_reclaim hout1
        refine ⟨status, Memory.cleanupReusing st.nextId st1, eCur, stCur, hstat_lt, hrun_stat, ?_,
          .refl eCur, hrelC, hout_after, hhost1⟩
        dsimp only [loopBody]
        apply mc_call (mapM_eval7
          (ref_local_eval haok.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.2.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.2.2.2.1 (ptr_val_valid _ _ _ _))
          (ref_local_eval haok.2.2.2.2.2.2 (ptr_val_valid _ _ _ _))) hsteps1 (u8_val_hasType hstat_lt)
        apply mc_block
        apply mc_bind (prim_cmp_u_eval (op := .ne)
          (scalar_ref_local_eval (scalarEnv_of_env (env_set_self _ 11 _)) (u8_scalar_valid hstat_lt))
          (scalar_ref_const_eval (u8_scalar_valid (by decide : 0 < 256)))
          (by simp [Scalar.Comparison.eval]; omega)) (bool_val_hasType true)
        apply mc_branch_true (ref_local_eval (env_set_self _ 13 _) (bool_val_valid true))
        exact mc_ret_top (ref_local_eval (by simp [env_set_ne, env_set_self]; rfl) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)
  let envInit : MemoryAir.Env := fun _ => none
  let env6 := ((((((envInit.set 0 (.pointer regsPtrTy b.regsAddr)).set 1 (.pointer stackPtrTy b.stackAddr)).set
    2 (.pointer memPtrTy b.memAddr)).set 3 (.pointer roBytePtrTy b.codeAddr)).set
    4 (.pointer roBytePtrTy b.validJdAddr)).set 5 (.pointer roBytePtrTy b.calldataAddr)).set
    6 (.pointer roBytePtrTy b.returndataAddr)
  have haok6 : ArgsOk env6 := by
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp [env6, env_set_ne, env_set_self]
  obtain ⟨status, after, eLast, sLast, hstat_lt, hstat_ne, hstepsL, hrunRel, hrelLast, houtLast, hhostLast⟩ :=
    hloop (EthLib.Execution.Evm.measure e) st e env6 (Nat.le_refl _) hrel hlt0 haok6
  refine ⟨status, after, eLast, sLast, hstat_lt, hstat_ne, ?_, hrunRel, hrelLast, houtLast, hhostLast⟩
  apply mc_start (fn := fn_evmRun) rfl hacc
  dsimp only [fn_evmRun]
  apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 2) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 3) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 4) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 5) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 6) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_loop
  exact hstepsL

/-- Main multi-step refinement & termination theorem: Zean-lifted Zig `evm_run` (id 27)
    terminates on every valid `FrameRel` state and refines `EthLib.Execution.Evm.step .fusaka`
    across the entire execution loop until the first non-running outcome. -/
theorem zig_evm_run_refines_ethlib (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    ∃ status after eLast sLast,
      status < 256 ∧
      status ≠ statusRunning ∧
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      EthLibRunRel e eLast ∧
      FrameRel sLast b eLast 4096 ∧
      StepOutcomeRel sLast after b status eLast 4096 ∧
      (status = statusHostOp ↔ eLast.pc < eLast.code.size ∧ isHostByte (byteAt eLast.code eLast.pc) = true) := by
  let args := stepArgs b
  have hacc := evm_run_accepts st b e hrel
  have hv0 := hrel.stateValid
  have hlt0 : ∀ entry ∈ st.heap, entry.1 < st.nextId := fun entry hmem => by
    have hv := hv0
    simp only [State.valid, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at hv
    exact (hv.1.2 entry hmem).1.1
  obtain ⟨status, stC, eLast, sLast, hstat_lt, hstat_ne, hstepsC, hrunRel, hrelLast, houtC, hhostLast⟩ :=
    call_evmRun st b e hrel
  have hltC : ∀ entry ∈ stC.heap, entry.1 < st.nextId :=
    steps_start_reuse_heap_lt hstepsC hlt0
  have hout_reclaim : StepOutcomeRel sLast (Memory.cleanupReusing st.nextId stC) b status eLast 4096 := by
    rw [cleanupReusing_eq_reclaim_of_heap_lt hltC]
    exact stepOutcomeRel_reclaim houtC
  refine ⟨status, Memory.cleanupReusing st.nextId stC, eLast, sLast, hstat_lt, hstat_ne, ?_, hrunRel, hrelLast, hout_reclaim, hhostLast⟩
  apply mc_start (fn := fn_evm_run) rfl hacc
  dsimp only [fn_evm_run]
  apply mc_bind (prim_arg_eval (i := 0) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 1) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 2) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 3) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 4) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 5) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_bind (prim_arg_eval (i := 6) (args := args) rfl) (ptr_val_hasType _ _ _ _)
  apply mc_call (mapM_eval7
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_ne, env_set_self]) (ptr_val_valid _ _ _ _))
    (ref_local_eval (by simp [env_set_self]) (ptr_val_valid _ _ _ _))) hstepsC (u8_val_hasType hstat_lt)
  exact mc_ret_top (ref_local_eval (env_set_self _ 7 _) (u8_val_valid hstat_lt)) (u8_val_hasType hstat_lt)

/-- Fuel-indexed `MemoryCallMachine.run` corollary for `fn_evm_run` (id 27). -/
theorem zig_evm_run_fuel_refines_ethlib (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    ∃ fuel status after eLast sLast,
      status < 256 ∧
      status ≠ statusRunning ∧
      MemoryCallMachine.run Generated.functions fuel FunctionId.fn_evm_run (stepArgs b) st .reuse =
        .finished (.ok (u8Val status)) after ∧
      EthLibRunRel e eLast ∧
      FrameRel sLast b eLast 4096 ∧
      StepOutcomeRel sLast after b status eLast 4096 ∧
      (status = statusHostOp ↔ eLast.pc < eLast.code.size ∧ isHostByte (byteAt eLast.code eLast.pc) = true) := by
  obtain ⟨status, after, eLast, sLast, hstat_lt, hstat_ne, hsteps, hrunRel, hrelLast, hout, hhost⟩ :=
    zig_evm_run_refines_ethlib st b e hrel
  obtain ⟨fuel, hrun⟩ := mc_run_of_steps hsteps
  exact ⟨fuel, status, after, eLast, sLast, hstat_lt, hstat_ne, hrun, hrunRel, hrelLast, hout, hhost⟩

end GuillotineEthLib.StepRefinement
