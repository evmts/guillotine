/-
  GuillotineEthLib.HostComposition

  Host-parameterized operational semantics for Guillotine's Zean-lifted Zig 0.17.1
  EVM (`FunctionId.fn_evm_run`) and end-to-end refinement against canonical
  `ethereum/EthLib` (`EthLib.Execution.Evm.runFrame` at `Fork.fusaka`).

  Key design properties:
    1. `GuillotineFrameExec` contains ZERO `EthLib` types: it is purely Zean's
       `MemoryCallMachine.Steps` on `fn_evm_run` composed with a concrete host
       callback `hostStep` (for the 37 host opcodes) and a concrete memory grower
       `memGrow` (for `statusMemCapExceeded`).
    2. `guillotineFrameExec_deterministic` and `evm_run_fault_free` prove full
       determinism and memory safety (zero UB / OOB faults) of the concrete machine.
    3. `guillotine_runFrame_refines_ethlib` proves that for ANY concrete host
       refining single-step EthLib host semantics (`HostRefinesEthLib`) and ANY
       dynamic buffer grower (`MemGrowRefinesEthLib`), `GuillotineFrameExec`
       terminates and produces the exact vanilla `EthLib.Execution.Evm.runFrame`
       outcome (gas, output, revert/exceptional/abort status, and host world).
    4. `guillotine_runFrame_mainnet_refines_ethlib` discharges the memory-growth
       assumption completely for any frame with `b.memCap = maxAlignedMemCap`
       (`0xFFFFE0`, 16 MiB) and gas budget `≤ mainnetMaxGas` (`538_443_775`, ~15×
       mainnet block gas limit) using `fixedCapOogMemGrower`.
-/
import GuillotineEthLib.StepRefinement
import GuillotineEthLib.MemCapAnalysis
import Compiler.ZigAir.MemoryCallMachineProofs

namespace GuillotineEthLib.HostComposition

open Compiler.ZigAir
open Compiler.ZigAir.Memory
open Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.EvmStep
open GuillotineZean.EvmStep.Generated
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepRefinement
open GuillotineEthLib.MemCapAnalysis
open EthLib.Base (Fork U256 byteAt)
open EthLib.Execution.Evm

/-! ## 1. Pure concrete machine semantics (zero `EthLib` types) -/

/-- Observable outcome of running a single Guillotine EVM frame to completion,
    parameterized by an opaque concrete host state type `H`. -/
inductive ConcreteFrameOutcome (H : Type) where
  | returned (gas : Nat) (output : ByteArray) (host : H)
  | reverted (gas : Nat) (output : ByteArray) (host : H)
  | exceptional (host : H)
  | aborted

/-- Result of executing one concrete host opcode when `fn_evm_run` yields `statusHostOp`. -/
inductive ConcreteHostResult (H : Type) where
  | cont (st' : State) (b' : FrameBuffers) (host' : H)
  | halted (out : ConcreteFrameOutcome H)

/-- Concrete host handler invoked whenever `fn_evm_run` returns `statusHostOp` (10). -/
abbrev ConcreteHostStep (H : Type) := State → FrameBuffers → H → ConcreteHostResult H

/-- Result of handling `statusMemCapExceeded` (11): either grow the linear memory buffer
    and resume, or halt out-of-gas. -/
inductive ConcreteMemGrowResult where
  | grown (st' : State) (b' : FrameBuffers)
  | outOfGas

/-- Concrete memory-capacity handler invoked whenever `fn_evm_run` returns `statusMemCapExceeded` (11). -/
abbrev ConcreteMemGrower := State → FrameBuffers → ConcreteMemGrowResult

/-- Zero-reallocation mainnet handler: any memory expansion past the 16 MiB fixed cap is OOG. -/
def fixedCapOogMemGrower : ConcreteMemGrower := fun _ _ => .outOfGas

/-- Big-step concrete operational semantics composing the actual Zean-lifted Zig 0.17.1
    `fn_evm_run` loop with `hostStep` and `memGrow`. Contains ZERO `EthLib` types. -/
inductive GuillotineFrameExec {H : Type}
    (hostStep : ConcreteHostStep H)
    (memGrow : ConcreteMemGrower) :
    State → FrameBuffers → H → ConcreteFrameOutcome H → Prop where
  | stop {st after : State} {b : FrameBuffers} {h : H} {gas : Nat} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusStop)) after) →
      Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 gas)) →
      GuillotineFrameExec hostStep memGrow st b h (.returned gas .empty h)
  | ret {st after : State} {b : FrameBuffers} {h : H} {gas off sz : Nat} {out : ByteArray} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusRet)) after) →
      Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 gas)) →
      Memory.load after (regPtr b regOutOffset) = .ok (.scalar (.int false 64 off)) →
      Memory.load after (regPtr b regOutSize) = .ok (.scalar (.int false 64 sz)) →
      MemSliceEq after b off sz out →
      GuillotineFrameExec hostStep memGrow st b h (.returned gas out h)
  | revert {st after : State} {b : FrameBuffers} {h : H} {gas off sz : Nat} {out : ByteArray} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusRevert)) after) →
      Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 gas)) →
      Memory.load after (regPtr b regOutOffset) = .ok (.scalar (.int false 64 off)) →
      Memory.load after (regPtr b regOutSize) = .ok (.scalar (.int false 64 sz)) →
      MemSliceEq after b off sz out →
      GuillotineFrameExec hostStep memGrow st b h (.reverted gas out h)
  | exceptional {st after : State} {b : FrameBuffers} {h : H} {status : Nat} :
      status ≠ statusRunning → status ≠ statusStop → status ≠ statusRet →
      status ≠ statusRevert → status ≠ statusHostOp → status ≠ statusMemCapExceeded →
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val status)) after) →
      Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) →
      GuillotineFrameExec hostStep memGrow st b h (.exceptional h)
  | hostCont {st after st' : State} {b b' : FrameBuffers} {h h' : H} {out : ConcreteFrameOutcome H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusHostOp)) after) →
      hostStep after b h = .cont st' b' h' →
      GuillotineFrameExec hostStep memGrow st' b' h' out →
      GuillotineFrameExec hostStep memGrow st b h out
  | hostHalt {st after : State} {b : FrameBuffers} {h : H} {out : ConcreteFrameOutcome H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusHostOp)) after) →
      hostStep after b h = .halted out →
      GuillotineFrameExec hostStep memGrow st b h out
  | memGrowCont {st after st' : State} {b b' : FrameBuffers} {h : H} {out : ConcreteFrameOutcome H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusMemCapExceeded)) after) →
      memGrow after b = .grown st' b' →
      GuillotineFrameExec hostStep memGrow st' b' h out →
      GuillotineFrameExec hostStep memGrow st b h out
  | memGrowOog {st after : State} {b : FrameBuffers} {h : H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusMemCapExceeded)) after) →
      memGrow after b = .outOfGas →
      GuillotineFrameExec hostStep memGrow st b h (.exceptional h)

/-! ## 2. Determinism and memory safety (fault freedom) -/

/-- `MemSliceEq` uniquely determines the extracted output `ByteArray`. -/
theorem memSliceEq_unique {s : State} {b : FrameBuffers} {off sz : Nat} {out1 out2 : ByteArray}
    (h1 : MemSliceEq s b off sz out1) (h2 : MemSliceEq s b off sz out2) :
    out1 = out2 := by
  have hsz : out1.size = out2.size := h1.1.symm.trans h2.1
  apply ByteArray.ext
  apply Array.ext
  · exact hsz
  · intro i hi1 hi2
    have hload1 := h1.2 i hi1
    have hload2 := h2.2 i hi2
    have hval := hload1.symm.trans hload2
    simp only [Except.ok.injEq, Value.scalar.injEq, Scalar.Value.int.injEq, true_and] at hval
    have hb1 : byteAt out1 i = out1.data[i] := by
      simp only [byteAt, ByteArray.size, hi1, ↓reduceDIte]; rfl
    have hb2 : byteAt out2 i = out2.data[i] := by
      simp only [byteAt, ByteArray.size, hi2, ↓reduceDIte]; rfl
    rw [hb1, hb2] at hval
    exact UInt8.toNat_inj.mp (Int.ofNat.inj hval)

/-- Determinism of Zean `MemoryCallMachine.Steps` terminating states. -/
theorem steps_finished_unique {prog : Program} {cfg : Execution}
    {r1 r2 : Except Fault Value} {s1 s2 : State}
    (h1 : Steps prog cfg (.finished r1 s1)) (h2 : Steps prog cfg (.finished r2 s2)) :
    r1 = r2 ∧ s1 = s2 := by
  obtain ⟨f1, hf1⟩ := (steps_iff_fuel prog cfg _).mp h1
  obtain ⟨f2, hf2⟩ := (steps_iff_fuel prog cfg _).mp h2
  have heq := finished_unique prog cfg hf1 hf2
  cases heq
  exact ⟨rfl, rfl⟩

private theorem steps_u8_unique {prog : Program} {cfg : Execution}
    {a b : Nat} {s1 s2 : State}
    (h1 : Steps prog cfg (.finished (.ok (u8Val a)) s1))
    (h2 : Steps prog cfg (.finished (.ok (u8Val b)) s2)) :
    a = b ∧ s1 = s2 := by
  obtain ⟨hr, hs⟩ := steps_finished_unique h1 h2
  cases hr
  exact ⟨rfl, hs⟩

private theorem load_u64_unique {s : State} {p : Value} {a b : Nat}
    (h1 : Memory.load s p = .ok (.scalar (.int false 64 a)))
    (h2 : Memory.load s p = .ok (.scalar (.int false 64 b))) : a = b := by
  have h := h1.symm.trans h2
  cases h
  rfl

/-- `GuillotineFrameExec` is fully deterministic: any two derivations from the same
    concrete state `(st, b, h)` yield the identical `ConcreteFrameOutcome`. -/
theorem guillotineFrameExec_deterministic {H : Type}
    {hostStep : ConcreteHostStep H} {memGrow : ConcreteMemGrower}
    {st : State} {b : FrameBuffers} {h : H} {out1 out2 : ConcreteFrameOutcome H}
    (h1 : GuillotineFrameExec hostStep memGrow st b h out1)
    (h2 : GuillotineFrameExec hostStep memGrow st b h out2) :
    out1 = out2 := by
  induction h1 with
  | stop hs1 hgas1 =>
    cases h2 with
    | stop hs2 hgas2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [load_u64_unique hgas1 hgas2]
    | exceptional _ hne _ _ _ _ hs2 _ =>
      exact absurd (steps_u8_unique hs1 hs2).1.symm hne
    | ret hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | revert hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostHalt hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowOog hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
  | ret hs1 hgas1 hoff1 hsz1 hslice1 =>
    cases h2 with
    | ret hs2 hgas2 hoff2 hsz2 hslice2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [load_u64_unique hgas1 hgas2]
      have ho := load_u64_unique hoff1 hoff2
      have hs := load_u64_unique hsz1 hsz2
      subst ho; subst hs
      rw [memSliceEq_unique hslice1 hslice2]
    | exceptional _ _ hne _ _ _ hs2 _ =>
      exact absurd (steps_u8_unique hs1 hs2).1.symm hne
    | stop hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | revert hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostHalt hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowOog hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
  | revert hs1 hgas1 hoff1 hsz1 hslice1 =>
    cases h2 with
    | revert hs2 hgas2 hoff2 hsz2 hslice2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [load_u64_unique hgas1 hgas2]
      have ho := load_u64_unique hoff1 hoff2
      have hs := load_u64_unique hsz1 hsz2
      subst ho; subst hs
      rw [memSliceEq_unique hslice1 hslice2]
    | exceptional _ _ _ hne _ _ hs2 _ =>
      exact absurd (steps_u8_unique hs1 hs2).1.symm hne
    | stop hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | ret hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostHalt hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowOog hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
  | exceptional _ hne1 hne2 hne3 hne10 hne11 hs1 _ =>
    cases h2 with
    | exceptional _ _ _ _ _ _ _ _ => rfl
    | stop hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 hne1
    | ret hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 hne2
    | revert hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 hne3
    | hostCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 hne10
    | hostHalt hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 hne10
    | memGrowCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 hne11
    | memGrowOog hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 hne11
  | hostCont hs1 hhost1 _ ih =>
    cases h2 with
    | hostCont hs2 hhost2 hcont2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [hhost1] at hhost2; cases hhost2
      exact ih hcont2
    | hostHalt hs2 hhost2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [hhost1] at hhost2; cases hhost2
    | exceptional _ _ _ _ hne _ hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1.symm hne
    | stop hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | ret hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | revert hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowOog hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
  | hostHalt hs1 hhost1 =>
    cases h2 with
    | hostHalt hs2 hhost2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [hhost1] at hhost2; cases hhost2; rfl
    | hostCont hs2 hhost2 _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [hhost1] at hhost2; cases hhost2
    | exceptional _ _ _ _ hne _ hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1.symm hne
    | stop hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | ret hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | revert hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | memGrowOog hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
  | memGrowCont hs1 hgrow1 _ ih =>
    cases h2 with
    | memGrowCont hs2 hgrow2 hcont2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [hgrow1] at hgrow2; cases hgrow2
      exact ih hcont2
    | memGrowOog hs2 hgrow2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [hgrow1] at hgrow2; cases hgrow2
    | exceptional _ _ _ _ _ hne hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1.symm hne
    | stop hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | ret hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | revert hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostHalt hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
  | memGrowOog hs1 hgrow1 =>
    cases h2 with
    | memGrowOog _ _ => rfl
    | memGrowCont hs2 hgrow2 _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique hs1 hs2
      rw [hgrow1] at hgrow2; cases hgrow2
    | exceptional _ _ _ _ _ hne hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1.symm hne
    | stop hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | ret hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | revert hs2 _ _ _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostCont hs2 _ _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)
    | hostHalt hs2 _ => exact absurd (steps_u8_unique hs1 hs2).1 (by decide)

/-- Memory safety (fault-freedom) of Zean-lifted Zig `fn_evm_run`: starting from any valid
    `FrameRel` state, `fn_evm_run` never triggers a Zean memory/type/UB fault. -/
theorem evm_run_fault_free (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    MemoryCallMachine.Safe Generated.functions
      (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse) := by
  obtain ⟨_, _, _, _, _, _, hsteps, _, _, _, _⟩ := zig_evm_run_refines_ethlib st b e hrel
  obtain ⟨fuel, hadv⟩ := (steps_iff_fuel Generated.functions _ _).mp hsteps
  exact safe_of_success Generated.functions _ hadv

/-! ## 3. Host and memory-grow refinement contracts against canonical EthLib -/

/-- A host-world abstraction relation `WorldRel h e` is local if it depends solely on
    the host-owned fields `(e.message, e.state, e.substate)` of the EthLib frame. -/
def WorldRelLocal {H : Type} (WorldRel : H → Evm .fusaka Nat → Prop) : Prop :=
  ∀ h e₁ e₂, WorldRel h e₁ → HostFieldsEq e₁ e₂ → WorldRel h e₂

/-- Exact correspondence between a concrete `ConcreteFrameOutcome` and a canonical
    `EthLib.Execution.Evm.runFrame` result. -/
def OutcomeRefinesEthLib {H : Type} (WorldRel : H → Evm .fusaka Nat → Prop)
    (out : ConcreteFrameOutcome H) (ethRes : Except EvmError (Evm .fusaka Nat)) : Prop :=
  match out, ethRes with
  | .returned gas output h, .ok e =>
    e.running = false ∧ e.error = none ∧ gas = e.gas ∧ output = e.output ∧ WorldRel h e
  | .reverted gas output h, .ok e =>
    e.running = false ∧ e.error = some .revert ∧ gas = e.gas ∧ output = e.output ∧ WorldRel h e
  | .exceptional h, .ok e =>
    e.running = false ∧ (∃ err, e.error = some err ∧ err ≠ .revert) ∧
      e.gas = 0 ∧ e.output = .empty ∧ WorldRel h e
  | .aborted, .error _ => True
  | _, _ => False

/-- One canonical EthLib transition at a host opcode (matching one unfolding of
    `EthLib.Execution.Evm.runFrameWith`), resolving child calls via `runChild`. -/
def EthLibHostSingleStep {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    (e : Evm .fusaka Nat) (hwithin : GasMeter.gasHeld e.gas ≤ bound) :
    Except EvmError (Evm .fusaka Nat) :=
  match hstep : EthLib.Execution.Evm.step .fusaka e with
  | .error err =>
    if err.aborts then .error err else .ok (exceptionalHalt e err)
  | .ok (.next e') =>
    .ok e'
  | .ok (.child caller msg resume) =>
    if hrun : e.running then
      have hlt : msg.gas < bound :=
        Nat.lt_of_lt_of_le (EthLib.Execution.Evm.step_decreases .fusaka hrun hstep).1 hwithin
      match runChild caller msg hlt with
      | .error err => .error err
      | .ok ⟨child, _⟩ =>
        match resume child with
        | .error err =>
          if err.aborts then .error err else .ok (exceptionalHalt e err)
        | .ok e' => .ok e'
    else .ok e

/-- Modular host-opcode refinement contract:
    whenever `fn_evm_run` yields at a host opcode (`isHostByte = true`), the concrete
    host handler `hostStep` faithfully executes one `EthLibHostSingleStep`, preserving
    `FrameRel` and `WorldRel` on continuation or producing an `OutcomeRefinesEthLib` halt. -/
def HostRefinesEthLib {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H) : Prop :=
  ∀ (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat),
    FrameRel st b e 4096 →
    WorldRel h e →
    ∀ (hwithin : GasMeter.gasHeld e.gas ≤ bound),
    e.pc < e.code.size →
    isHostByte (byteAt e.code e.pc) = true →
    match EthLibHostSingleStep runChild e hwithin with
    | .error _ =>
      hostStep st b h = .halted .aborted
    | .ok e' =>
      if e'.running then
        ∃ st' b' h',
          hostStep st b h = .cont st' b' h' ∧
          FrameRel st' b' e' 4096 ∧
          WorldRel h' e'
      else
        ∃ out,
          hostStep st b h = .halted out ∧
          OutcomeRefinesEthLib WorldRel out (.ok e')

/-- Fixed-capacity specialization of `HostRefinesEthLib` for mainnet 16 MiB execution:
    same host contract plus preservation of `b'.memCap = cap` on continuation, given
    the frame's gas + memory-cost budget is bounded by `maxBudget`. -/
def HostRefinesEthLibFixedCap {H : Type} {bound : Nat} (cap maxBudget : Nat)
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H) : Prop :=
  ∀ (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat),
    FrameRel st b e 4096 →
    b.memCap = cap →
    e.gas + memoryGasCost e.memory.size ≤ maxBudget →
    WorldRel h e →
    ∀ (hwithin : GasMeter.gasHeld e.gas ≤ bound),
    e.pc < e.code.size →
    isHostByte (byteAt e.code e.pc) = true →
    match EthLibHostSingleStep runChild e hwithin with
    | .error _ =>
      hostStep st b h = .halted .aborted
    | .ok e' =>
      if e'.running then
        ∃ st' b' h',
          hostStep st b h = .cont st' b' h' ∧
          b'.memCap = cap ∧
          FrameRel st' b' e' 4096 ∧
          WorldRel h' e'
      else
        ∃ out,
          hostStep st b h = .halted out ∧
          OutcomeRefinesEthLib WorldRel out (.ok e')

/-- Dynamic memory-buffer growth contract when `fn_evm_run` yields `statusMemCapExceeded`:
    either strictly grow `b.memCap` (keeping `FrameRel` on the exact same EthLib frame `e`),
    or report `.outOfGas` ONLY when canonical `EthLib.step .fusaka e = .error .outOfGas`. -/
def MemGrowRefinesEthLib (memGrow : ConcreteMemGrower) : Prop :=
  ∀ (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat),
    FrameRel st b e 4096 →
    MemNeedsGrowth e b.memCap →
    match memGrow st b with
    | .grown st' b' => b.memCap < b'.memCap ∧ FrameRel st' b' e 4096
    | .outOfGas => EthLib.Execution.Evm.step .fusaka e = .error .outOfGas

/-! ## 4. Unfolding lemmas connecting `EthLibRunRel` and `EthLibHostSingleStep` to `runFrame` -/

abbrev ethRunFrame {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    (e : Evm .fusaka Nat) (hwithin : GasMeter.gasHeld e.gas ≤ bound) :
    Except EvmError (Evm .fusaka Nat) :=
  EthLib.Execution.Evm.runFrame (EthLib.Execution.Evm.step .fusaka)
    (EthLib.Execution.Evm.step_decreases .fusaka) bound runChild e hwithin

theorem runFrameWith_not_running {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    {e : Evm .fusaka Nat} (hwithin : GasMeter.gasHeld e.gas ≤ bound) (hrun : e.running = false) :
    runFrameWith (fun _ _ => pure ()) (EthLib.Execution.Evm.step .fusaka)
      (EthLib.Execution.Evm.step_decreases .fusaka) bound runChild e hwithin =
      .ok ⟨e, hwithin⟩ := by
  rw [runFrameWith]
  simp [hrun, pure, Except.pure]

theorem runFrame_not_running {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    {e : Evm .fusaka Nat} (hwithin : GasMeter.gasHeld e.gas ≤ bound) (hrun : e.running = false) :
    ethRunFrame runChild e hwithin = .ok e := by
  simp only [ethRunFrame, runFrame, runFrameWith_not_running runChild hwithin hrun,
    Functor.map, Except.map]

theorem runFrame_step_next {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    {e e' : Evm .fusaka Nat} (hwithin : GasMeter.gasHeld e.gas ≤ bound)
    (hrun : e.running = true) (hstep : EthLib.Execution.Evm.step .fusaka e = .ok (.next e')) :
    ∃ (hwithin' : GasMeter.gasHeld e'.gas ≤ bound),
      EthLib.Execution.Evm.measure e' < EthLib.Execution.Evm.measure e ∧
      ethRunFrame runChild e hwithin = ethRunFrame runChild e' hwithin' := by
  have hdec : EthLib.Execution.Evm.measure e' < EthLib.Execution.Evm.measure e :=
    EthLib.Execution.Evm.step_decreases .fusaka hrun hstep
  have hwithin' : GasMeter.gasHeld e'.gas ≤ bound :=
    Nat.le_trans (gasHeld_le_of_measure_lt hdec) hwithin
  refine ⟨hwithin', hdec, ?_⟩
  simp only [ethRunFrame, runFrame]
  conv => lhs; rw [runFrameWith]
  simp only [hrun, ↓reduceDIte, bind, Except.bind, pure, Except.pure]
  split
  · rename_i heq; rw [hstep] at heq; cases heq
  · rename_i after heq; rw [hstep] at heq; cases heq; rfl
  · rename_i heq; rw [hstep] at heq; cases heq

theorem runFrame_step_error {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    {e : Evm .fusaka Nat} {err : EvmError} (hwithin : GasMeter.gasHeld e.gas ≤ bound)
    (hrun : e.running = true) (hstep : EthLib.Execution.Evm.step .fusaka e = .error err) :
    ethRunFrame runChild e hwithin =
      if err.aborts then .error err else .ok (exceptionalHalt e err) := by
  simp only [ethRunFrame, runFrame]
  conv => lhs; rw [runFrameWith]
  simp only [hrun, ↓reduceDIte, bind, Except.bind, pure, Except.pure]
  split
  · rename_i err' heq
    rw [hstep] at heq; cases heq
    split <;> simp [throw, throwThe, MonadExceptOf.throw, Functor.map, Except.map]
  · rename_i heq; rw [hstep] at heq; cases heq
  · rename_i heq; rw [hstep] at heq; cases heq

theorem runFrame_of_ethLibRunRel {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    {e eLast : Evm .fusaka Nat} (hrunRel : EthLibRunRel e eLast)
    (hmod : e.memory.size % 32 = 0)
    (hwithin : GasMeter.gasHeld e.gas ≤ bound) :
    ∃ (hwithinLast : GasMeter.gasHeld eLast.gas ≤ bound),
      EthLib.Execution.Evm.measure eLast ≤ EthLib.Execution.Evm.measure e ∧
      HostFieldsEq e eLast ∧
      BudgetLe e eLast ∧
      ethRunFrame runChild e hwithin = ethRunFrame runChild eLast hwithinLast := by
  induction hrunRel with
  | refl e =>
    exact ⟨hwithin, Nat.le_refl _, HostFieldsEq.refl e, BudgetLe.refl hmod, rfl⟩
  | @step e e1 e2 hrun hnh hstep _ ih =>
    obtain ⟨hwithin1, hdec1, hrf1⟩ := runFrame_step_next runChild hwithin hrun hstep
    have hhf1 : HostFieldsEq e e1 := inKernel_step_preserves_hostFields hnh hstep
    have hbud1 : BudgetLe e e1 := ethlib_step_preserves_gas_plus_memCost hmod hstep
    obtain ⟨hwithin2, hmeas2, hhf2, hbud2, hrf2⟩ := ih hbud1.memAligned hwithin1
    exact ⟨hwithin2, by omega, hhf1.trans hhf2, hbud1.trans hbud2, hrf1.trans hrf2⟩

theorem ethLibHostSingleStep_error {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    {e : Evm .fusaka Nat} {err : EvmError} (hwithin : GasMeter.gasHeld e.gas ≤ bound)
    (hstep : EthLib.Execution.Evm.step .fusaka e = .error err) :
    EthLibHostSingleStep runChild e hwithin =
      if err.aborts then .error err else .ok (exceptionalHalt e err) := by
  unfold EthLibHostSingleStep
  split
  · rename_i err' heq; rw [hstep] at heq; cases heq; rfl
  · rename_i heq; rw [hstep] at heq; cases heq
  · rename_i heq; rw [hstep] at heq; cases heq

theorem ethLibHostSingleStep_next {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    {e e' : Evm .fusaka Nat} (hwithin : GasMeter.gasHeld e.gas ≤ bound)
    (hstep : EthLib.Execution.Evm.step .fusaka e = .ok (.next e')) :
    EthLibHostSingleStep runChild e hwithin = .ok e' := by
  unfold EthLibHostSingleStep
  split
  · rename_i heq; rw [hstep] at heq; cases heq
  · rename_i e1 heq; rw [hstep] at heq; cases heq; rfl
  · rename_i heq; rw [hstep] at heq; cases heq

theorem ethLibHostSingleStep_child {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    {e caller : Evm .fusaka Nat} {msg : Message .fusaka}
    {resume : Evm .fusaka Nat → Except EvmError (Evm .fusaka Nat)}
    (hwithin : GasMeter.gasHeld e.gas ≤ bound) (hrun : e.running = true)
    (hstep : EthLib.Execution.Evm.step .fusaka e = .ok (.child caller msg resume)) :
    EthLibHostSingleStep runChild e hwithin =
      match runChild caller msg
          (Nat.lt_of_lt_of_le (EthLib.Execution.Evm.step_decreases .fusaka hrun hstep).1 hwithin) with
      | .error err => .error err
      | .ok ⟨child, _⟩ =>
        match resume child with
        | .error err =>
          if err.aborts then .error err else .ok (exceptionalHalt e err)
        | .ok e' => .ok e' := by
  unfold EthLibHostSingleStep
  split
  · rename_i heq; rw [hstep] at heq; cases heq
  · rename_i heq; rw [hstep] at heq; cases heq
  · rename_i caller' msg' resume' heq
    rw [hstep] at heq; cases heq
    simp only [hrun, ↓reduceDIte]

theorem runFrame_of_hostSingleStep {bound : Nat} (runChild : MessageRunner .fusaka Nat bound)
    {e : Evm .fusaka Nat} (hwithin : GasMeter.gasHeld e.gas ≤ bound)
    (hrun : e.running = true) (hmod : e.memory.size % 32 = 0) :
    match EthLibHostSingleStep runChild e hwithin with
    | .error err => ethRunFrame runChild e hwithin = .error err
    | .ok e' =>
      if e'.running then
        ∃ (hwithin' : GasMeter.gasHeld e'.gas ≤ bound),
          EthLib.Execution.Evm.measure e' < EthLib.Execution.Evm.measure e ∧
          BudgetLe e e' ∧
          ethRunFrame runChild e hwithin = ethRunFrame runChild e' hwithin'
      else
        ethRunFrame runChild e hwithin = .ok e' := by
  cases hstep : EthLib.Execution.Evm.step .fusaka e with
  | error err =>
    rw [ethLibHostSingleStep_error runChild hwithin hstep]
    have hrf := runFrame_step_error runChild hwithin hrun hstep
    by_cases hab : err.aborts
    · simp only [hab, ↓reduceIte] at hrf ⊢
      exact hrf
    · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
      simp only [habf, Bool.false_eq_true, ↓reduceIte] at hrf ⊢
      simp only [exceptionalHalt, Bool.false_eq_true, ↓reduceIte]
      exact hrf
  | ok res =>
    cases res with
    | next e' =>
      rw [ethLibHostSingleStep_next runChild hwithin hstep]
      dsimp only
      obtain ⟨hwithin', hdec', hrf'⟩ := runFrame_step_next runChild hwithin hrun hstep
      have hbud' : BudgetLe e e' := ethlib_step_preserves_gas_plus_memCost hmod hstep
      by_cases hr' : e'.running = true
      · simp only [hr', ↓reduceIte]
        exact ⟨hwithin', hdec', hbud', hrf'⟩
      · have hrf0 : e'.running = false := Bool.eq_false_iff.mpr hr'
        simp only [hrf0, Bool.false_eq_true, ↓reduceIte]
        rw [hrf', runFrame_not_running runChild hwithin' hrf0]
    | child caller msg resume =>
      rw [ethLibHostSingleStep_child runChild hwithin hrun hstep]
      have hdec := EthLib.Execution.Evm.step_decreases .fusaka hrun hstep
      have hbud_call := ethlib_step_preserves_gas_plus_memCost hmod hstep
      dsimp only [StepBudgetProp] at hbud_call
      have hlt : msg.gas < bound := Nat.lt_of_lt_of_le hdec.1 hwithin
      cases hrc : runChild caller msg hlt with
      | error err =>
        dsimp only
        simp only [ethRunFrame, runFrame]
        conv => lhs; rw [runFrameWith]
        simp only [hrun, ↓reduceDIte, bind, Except.bind, pure, Except.pure]
        split
        · rename_i heq; rw [hstep] at heq; cases heq
        · rename_i heq; rw [hstep] at heq; cases heq
        · rename_i caller' msg' resume' heq
          rw [hstep] at heq; cases heq
          rw [hrc]; rfl
      | ok ch =>
        rcases ch with ⟨child, hused⟩
        dsimp only
        cases hres : resume child with
        | error err =>
          have hrf_err : ethRunFrame runChild e hwithin =
              if err.aborts then .error err else .ok (exceptionalHalt e err) := by
            simp only [ethRunFrame, runFrame]
            conv => lhs; rw [runFrameWith]
            simp only [hrun, ↓reduceDIte, bind, Except.bind, pure, Except.pure]
            split
            · rename_i heq; rw [hstep] at heq; cases heq
            · rename_i heq; rw [hstep] at heq; cases heq
            · rename_i caller' msg' resume' heq
              rw [hstep] at heq; cases heq
              rw [hrc]; dsimp only
              split
              · rename_i err' heq2; rw [hres] at heq2; cases heq2
                split <;> simp [throw, throwThe, MonadExceptOf.throw, Functor.map, Except.map]
              · rename_i heq2; rw [hres] at heq2; cases heq2
          by_cases hab : err.aborts
          · simp only [hab, ↓reduceIte] at hrf_err ⊢
            exact hrf_err
          · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
            simp only [habf, Bool.false_eq_true, ↓reduceIte] at hrf_err ⊢
            simp only [exceptionalHalt, Bool.false_eq_true, ↓reduceIte]
            exact hrf_err
        | ok e' =>
          have hdec' : EthLib.Execution.Evm.measure e' < EthLib.Execution.Evm.measure e :=
            hdec.2 child e' hused hres
          have hwithin' : GasMeter.gasHeld e'.gas ≤ bound :=
            Nat.le_trans (gasHeld_le_of_measure_lt hdec') hwithin
          have hbud' : BudgetLe e e' :=
            hbud_call child e' (by simpa [GasMeter.gasHeld] using hused) hres
          have hrf_eq : ethRunFrame runChild e hwithin = ethRunFrame runChild e' hwithin' := by
            simp only [ethRunFrame, runFrame]
            conv => lhs; rw [runFrameWith]
            simp only [hrun, ↓reduceDIte, bind, Except.bind, pure, Except.pure]
            split
            · rename_i heq; rw [hstep] at heq; cases heq
            · rename_i heq; rw [hstep] at heq; cases heq
            · rename_i caller' msg' resume' heq
              rw [hstep] at heq; cases heq
              rw [hrc]; dsimp only
              split
              · rename_i heq2; rw [hres] at heq2; cases heq2
              · rename_i after' heq2; rw [hres] at heq2; cases heq2; rfl
          by_cases hr' : e'.running = true
          · simp only [hr', ↓reduceIte]
            exact ⟨hwithin', hdec', hbud', hrf_eq⟩
          · have hrf0 : e'.running = false := Bool.eq_false_iff.mpr hr'
            simp only [hrf0, Bool.false_eq_true, ↓reduceIte]
            rw [hrf_eq, runFrame_not_running runChild hwithin' hrf0]

theorem exceptionalStatusMatches_ne_revert {status : Nat} {err : EvmError}
    (hm : ExceptionalStatusMatches status err) : err ≠ .revert := by
  intro h; subst h; exact hm

/-! ## 5. Main Theorem A: General Host-Composed Refinement against `EthLib.runFrame` -/

/-- **Host-Composed Frame Refinement (General Dynamic-Buffer Version)**:
    Composing Guillotine's actual Zean-lifted Zig 0.17.1 `fn_evm_run` with any concrete
    host handler satisfying `HostRefinesEthLib` and any dynamic memory grower satisfying
    `MemGrowRefinesEthLib` terminates and produces the **exact** outcome of vanilla
    `EthLib.Execution.Evm.runFrame` at `Fork.fusaka` (remaining gas, output bytes,
    normal/revert/exceptional/abort status, and host world state). -/
theorem guillotine_runFrame_refines_ethlib {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H)
    (memGrow : ConcreteMemGrower)
    (hlocal : WorldRelLocal WorldRel)
    (hhost : HostRefinesEthLib WorldRel runChild hostStep)
    (hgrow : MemGrowRefinesEthLib memGrow)
    (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) (hworld : WorldRel h e)
    (hwithin : GasMeter.gasHeld e.gas ≤ bound) :
    ∃ out,
      GuillotineFrameExec hostStep memGrow st b h out ∧
      OutcomeRefinesEthLib WorldRel out
        (EthLib.Execution.Evm.runFrame (EthLib.Execution.Evm.step .fusaka)
          (EthLib.Execution.Evm.step_decreases .fusaka) bound runChild e hwithin) := by
  -- Lexicographic strong induction on `(measure e, 0xFFFFFF - b.memCap)`
  have hmain : ∀ (m k : Nat) (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
      (hrel : FrameRel st b e 4096) (hworld : WorldRel h e)
      (hwithin : GasMeter.gasHeld e.gas ≤ bound),
      measure e ≤ m →
      0xFFFFFF - b.memCap ≤ k →
      ∃ out,
        GuillotineFrameExec hostStep memGrow st b h out ∧
        OutcomeRefinesEthLib WorldRel out (ethRunFrame runChild e hwithin) := by
    intro m
    induction m with
    | zero =>
      intro _ _ _ _ e hrel _ _ hmeas _
      have hrun := hrel.running
      simp [EthLib.Execution.Evm.measure, hrun] at hmeas
    | succ m ih_m =>
      intro k
      induction k with
      | zero =>
        intro st b h e hrel hworld hwithin hmeas hk
        obtain ⟨status, after, eLast, sLast, _, hstat_ne, hsteps, hrunRel, hrelLast, houtLast, hhostLast⟩ :=
          zig_evm_run_refines_ethlib st b e hrel
        obtain ⟨hwithinL, hmeasL, hhfL, _, hrfL⟩ :=
          runFrame_of_ethLibRunRel runChild hrunRel hrel.memAligned hwithin
        have hworldL : WorldRel h eLast := hlocal h e eLast hworld hhfL
        rw [hrfL]
        by_cases hs1 : status = statusStop
        · subst hs1
          have hnhL : eLast.pc < eLast.code.size → isHostByte (byteAt eLast.code eLast.pc) = false := by
            intro hpc; cases hb : isHostByte (byteAt eLast.code eLast.pc) with
            | false => rfl
            | true => exact absurd (hhostLast.mpr ⟨hpc, hb⟩) (by decide)
          simp only [StepOutcomeRel, statusStop, statusRunning, show (1 : Nat) ≠ 0 by decide, ↓reduceIte] at houtLast
          obtain ⟨e', hstep', hrun', herr', hout', hgas'⟩ := houtLast
          obtain ⟨hwithin', _, hrf'⟩ := runFrame_step_next runChild hwithinL hrelLast.running hstep'
          rw [hrf', runFrame_not_running runChild hwithin' hrun']
          exact ⟨.returned e'.gas .empty h, .stop hsteps hgas',
            hrun', herr', rfl, hout'.symm, hlocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
        · by_cases hs2 : status = statusRet
          · subst hs2
            have hnhL : eLast.pc < eLast.code.size → isHostByte (byteAt eLast.code eLast.pc) = false := by
              intro hpc; cases hb : isHostByte (byteAt eLast.code eLast.pc) with
              | false => rfl
              | true => exact absurd (hhostLast.mpr ⟨hpc, hb⟩) (by decide)
            simp only [StepOutcomeRel, statusRet, statusRunning, statusStop,
              show (2 : Nat) ≠ 0 by decide, show (2 : Nat) ≠ 1 by decide, ↓reduceIte] at houtLast
            obtain ⟨e', off, sz, hstep', hrun', herr', hgas', hoff', hsz', hslice'⟩ := houtLast
            obtain ⟨hwithin', _, hrf'⟩ := runFrame_step_next runChild hwithinL hrelLast.running hstep'
            rw [hrf', runFrame_not_running runChild hwithin' hrun']
            exact ⟨.returned e'.gas e'.output h, .ret hsteps hgas' hoff' hsz' hslice',
              hrun', herr', rfl, rfl, hlocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
          · by_cases hs3 : status = statusRevert
            · subst hs3
              have hnhL : eLast.pc < eLast.code.size → isHostByte (byteAt eLast.code eLast.pc) = false := by
                intro hpc; cases hb : isHostByte (byteAt eLast.code eLast.pc) with
                | false => rfl
                | true => exact absurd (hhostLast.mpr ⟨hpc, hb⟩) (by decide)
              simp only [StepOutcomeRel, statusRevert, statusRunning, statusStop, statusRet,
                show (3 : Nat) ≠ 0 by decide, show (3 : Nat) ≠ 1 by decide,
                show (3 : Nat) ≠ 2 by decide, ↓reduceIte] at houtLast
              obtain ⟨e', off, sz, hstep', hrun', herr', hgas', hoff', hsz', hslice'⟩ := houtLast
              obtain ⟨hwithin', _, hrf'⟩ := runFrame_step_next runChild hwithinL hrelLast.running hstep'
              rw [hrf', runFrame_not_running runChild hwithin' hrun']
              exact ⟨.reverted e'.gas e'.output h, .revert hsteps hgas' hoff' hsz' hslice',
                hrun', herr', rfl, rfl, hlocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
            · by_cases hs10 : status = statusHostOp
              · subst hs10
                simp only [StepOutcomeRel, statusHostOp, statusRunning, statusStop, statusRet, statusRevert,
                  show (10 : Nat) ≠ 0 by decide, show (10 : Nat) ≠ 1 by decide,
                  show (10 : Nat) ≠ 2 by decide, show (10 : Nat) ≠ 3 by decide, ↓reduceIte] at houtLast
                obtain ⟨hpcL, hhbL, hrelA, _⟩ := houtLast
                have hhspec := hhost after b h eLast hrelA hworldL hwithinL hpcL hhbL
                have hrfS := runFrame_of_hostSingleStep runChild hwithinL hrelLast.running hrelLast.memAligned
                cases hhs : EthLibHostSingleStep runChild eLast hwithinL with
                | error err =>
                  rw [hhs] at hhspec hrfS
                  rw [hrfS]
                  exact ⟨.aborted, .hostHalt hsteps hhspec, trivial⟩
                | ok e' =>
                  rw [hhs] at hhspec hrfS
                  by_cases hr' : e'.running = true
                  · simp only [hr', ↓reduceIte] at hhspec hrfS
                    obtain ⟨st', b', h', hhc, hrel', hworld'⟩ := hhspec
                    obtain ⟨hwithin', hdec', _, hrf'⟩ := hrfS
                    rw [hrf']
                    obtain ⟨out, hexec, href⟩ := ih_m (0xFFFFFF - b'.memCap) st' b' h' e'
                      hrel' hworld' hwithin' (by omega) (Nat.le_refl _)
                    exact ⟨out, .hostCont hsteps hhc hexec, href⟩
                  · simp only [hr'] at hhspec hrfS
                    obtain ⟨out, hhh, href⟩ := hhspec
                    rw [hrfS]
                    exact ⟨out, .hostHalt hsteps hhh, href⟩
              · by_cases hs11 : status = statusMemCapExceeded
                · subst hs11
                  simp only [StepOutcomeRel, statusMemCapExceeded, statusRunning, statusStop, statusRet,
                    statusRevert, statusHostOp, show (11 : Nat) ≠ 0 by decide, show (11 : Nat) ≠ 1 by decide,
                    show (11 : Nat) ≠ 2 by decide, show (11 : Nat) ≠ 3 by decide,
                    show (11 : Nat) ≠ 10 by decide, ↓reduceIte] at houtLast
                  obtain ⟨hmgL, hrelA, _⟩ := houtLast
                  have hgspec := hgrow after b eLast hrelA hmgL
                  cases hmg : memGrow after b with
                  | grown st' b' =>
                    rw [hmg] at hgspec
                    have hcap_lim := hgspec.2.memCapLimit
                    have hcap_lt := hgspec.1
                    omega
                  | outOfGas =>
                    rw [hmg] at hgspec
                    have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hgspec
                    simp only [EvmError.aborts, Bool.false_eq_true, ↓reduceIte] at hrfE
                    rw [hrfE]
                    exact ⟨.exceptional h, .memGrowOog hsteps hmg,
                      rfl, ⟨.outOfGas, rfl, by decide⟩, rfl, rfl,
                      hlocal h eLast (exceptionalHalt eLast .outOfGas) hworldL ⟨rfl, rfl, rfl⟩⟩
                · simp only [StepOutcomeRel, hstat_ne, hs1, hs2, hs3, hs10, hs11, ↓reduceIte] at houtLast
                  obtain ⟨⟨err, hstepE, hnab, hmatch⟩, hgas0⟩ := houtLast
                  have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hstepE
                  have hnab_f : err.aborts = false := Bool.eq_false_iff.mpr hnab
                  simp only [hnab_f, Bool.false_eq_true, ↓reduceIte] at hrfE
                  rw [hrfE]
                  exact ⟨.exceptional h,
                    .exceptional hstat_ne hs1 hs2 hs3 hs10 hs11 hsteps hgas0,
                    rfl, ⟨err, rfl, exceptionalStatusMatches_ne_revert hmatch⟩, rfl, rfl,
                    hlocal h eLast (exceptionalHalt eLast err) hworldL ⟨rfl, rfl, rfl⟩⟩
      | succ k ih_k =>
        intro st b h e hrel hworld hwithin hmeas hk
        obtain ⟨status, after, eLast, sLast, _, hstat_ne, hsteps, hrunRel, hrelLast, houtLast, hhostLast⟩ :=
          zig_evm_run_refines_ethlib st b e hrel
        obtain ⟨hwithinL, hmeasL, hhfL, _, hrfL⟩ :=
          runFrame_of_ethLibRunRel runChild hrunRel hrel.memAligned hwithin
        have hworldL : WorldRel h eLast := hlocal h e eLast hworld hhfL
        rw [hrfL]
        by_cases hs1 : status = statusStop
        · subst hs1
          have hnhL : eLast.pc < eLast.code.size → isHostByte (byteAt eLast.code eLast.pc) = false := by
            intro hpc; cases hb : isHostByte (byteAt eLast.code eLast.pc) with
            | false => rfl
            | true => exact absurd (hhostLast.mpr ⟨hpc, hb⟩) (by decide)
          simp only [StepOutcomeRel, statusStop, statusRunning, show (1 : Nat) ≠ 0 by decide, ↓reduceIte] at houtLast
          obtain ⟨e', hstep', hrun', herr', hout', hgas'⟩ := houtLast
          obtain ⟨hwithin', _, hrf'⟩ := runFrame_step_next runChild hwithinL hrelLast.running hstep'
          rw [hrf', runFrame_not_running runChild hwithin' hrun']
          exact ⟨.returned e'.gas .empty h, .stop hsteps hgas',
            hrun', herr', rfl, hout'.symm, hlocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
        · by_cases hs2 : status = statusRet
          · subst hs2
            have hnhL : eLast.pc < eLast.code.size → isHostByte (byteAt eLast.code eLast.pc) = false := by
              intro hpc; cases hb : isHostByte (byteAt eLast.code eLast.pc) with
              | false => rfl
              | true => exact absurd (hhostLast.mpr ⟨hpc, hb⟩) (by decide)
            simp only [StepOutcomeRel, statusRet, statusRunning, statusStop,
              show (2 : Nat) ≠ 0 by decide, show (2 : Nat) ≠ 1 by decide, ↓reduceIte] at houtLast
            obtain ⟨e', off, sz, hstep', hrun', herr', hgas', hoff', hsz', hslice'⟩ := houtLast
            obtain ⟨hwithin', _, hrf'⟩ := runFrame_step_next runChild hwithinL hrelLast.running hstep'
            rw [hrf', runFrame_not_running runChild hwithin' hrun']
            exact ⟨.returned e'.gas e'.output h, .ret hsteps hgas' hoff' hsz' hslice',
              hrun', herr', rfl, rfl, hlocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
          · by_cases hs3 : status = statusRevert
            · subst hs3
              have hnhL : eLast.pc < eLast.code.size → isHostByte (byteAt eLast.code eLast.pc) = false := by
                intro hpc; cases hb : isHostByte (byteAt eLast.code eLast.pc) with
                | false => rfl
                | true => exact absurd (hhostLast.mpr ⟨hpc, hb⟩) (by decide)
              simp only [StepOutcomeRel, statusRevert, statusRunning, statusStop, statusRet,
                show (3 : Nat) ≠ 0 by decide, show (3 : Nat) ≠ 1 by decide,
                show (3 : Nat) ≠ 2 by decide, ↓reduceIte] at houtLast
              obtain ⟨e', off, sz, hstep', hrun', herr', hgas', hoff', hsz', hslice'⟩ := houtLast
              obtain ⟨hwithin', _, hrf'⟩ := runFrame_step_next runChild hwithinL hrelLast.running hstep'
              rw [hrf', runFrame_not_running runChild hwithin' hrun']
              exact ⟨.reverted e'.gas e'.output h, .revert hsteps hgas' hoff' hsz' hslice',
                hrun', herr', rfl, rfl, hlocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
            · by_cases hs10 : status = statusHostOp
              · subst hs10
                simp only [StepOutcomeRel, statusHostOp, statusRunning, statusStop, statusRet, statusRevert,
                  show (10 : Nat) ≠ 0 by decide, show (10 : Nat) ≠ 1 by decide,
                  show (10 : Nat) ≠ 2 by decide, show (10 : Nat) ≠ 3 by decide, ↓reduceIte] at houtLast
                obtain ⟨hpcL, hhbL, hrelA, _⟩ := houtLast
                have hhspec := hhost after b h eLast hrelA hworldL hwithinL hpcL hhbL
                have hrfS := runFrame_of_hostSingleStep runChild hwithinL hrelLast.running hrelLast.memAligned
                cases hhs : EthLibHostSingleStep runChild eLast hwithinL with
                | error err =>
                  rw [hhs] at hhspec hrfS
                  rw [hrfS]
                  exact ⟨.aborted, .hostHalt hsteps hhspec, trivial⟩
                | ok e' =>
                  rw [hhs] at hhspec hrfS
                  by_cases hr' : e'.running = true
                  · simp only [hr', ↓reduceIte] at hhspec hrfS
                    obtain ⟨st', b', h', hhc, hrel', hworld'⟩ := hhspec
                    obtain ⟨hwithin', hdec', _, hrf'⟩ := hrfS
                    rw [hrf']
                    obtain ⟨out, hexec, href⟩ := ih_m (0xFFFFFF - b'.memCap) st' b' h' e'
                      hrel' hworld' hwithin' (by omega) (Nat.le_refl _)
                    exact ⟨out, .hostCont hsteps hhc hexec, href⟩
                  · simp only [hr'] at hhspec hrfS
                    obtain ⟨out, hhh, href⟩ := hhspec
                    rw [hrfS]
                    exact ⟨out, .hostHalt hsteps hhh, href⟩
              · by_cases hs11 : status = statusMemCapExceeded
                · subst hs11
                  simp only [StepOutcomeRel, statusMemCapExceeded, statusRunning, statusStop, statusRet,
                    statusRevert, statusHostOp, show (11 : Nat) ≠ 0 by decide, show (11 : Nat) ≠ 1 by decide,
                    show (11 : Nat) ≠ 2 by decide, show (11 : Nat) ≠ 3 by decide,
                    show (11 : Nat) ≠ 10 by decide, ↓reduceIte] at houtLast
                  obtain ⟨hmgL, hrelA, _⟩ := houtLast
                  have hgspec := hgrow after b eLast hrelA hmgL
                  cases hmg : memGrow after b with
                  | grown st' b' =>
                    rw [hmg] at hgspec
                    obtain ⟨hcap_lt, hrel'⟩ := hgspec
                    have hcap_lim := hrel'.memCapLimit
                    obtain ⟨out, hexec, href⟩ := ih_k st' b' h eLast hrel' hworldL hwithinL
                      (by omega) (by omega)
                    exact ⟨out, .memGrowCont hsteps hmg hexec, href⟩
                  | outOfGas =>
                    rw [hmg] at hgspec
                    have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hgspec
                    simp only [EvmError.aborts, Bool.false_eq_true, ↓reduceIte] at hrfE
                    rw [hrfE]
                    exact ⟨.exceptional h, .memGrowOog hsteps hmg,
                      rfl, ⟨.outOfGas, rfl, by decide⟩, rfl, rfl,
                      hlocal h eLast (exceptionalHalt eLast .outOfGas) hworldL ⟨rfl, rfl, rfl⟩⟩
                · simp only [StepOutcomeRel, hstat_ne, hs1, hs2, hs3, hs10, hs11, ↓reduceIte] at houtLast
                  obtain ⟨⟨err, hstepE, hnab, hmatch⟩, hgas0⟩ := houtLast
                  have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hstepE
                  have hnab_f : err.aborts = false := Bool.eq_false_iff.mpr hnab
                  simp only [hnab_f, Bool.false_eq_true, ↓reduceIte] at hrfE
                  rw [hrfE]
                  exact ⟨.exceptional h,
                    .exceptional hstat_ne hs1 hs2 hs3 hs10 hs11 hsteps hgas0,
                    rfl, ⟨err, rfl, exceptionalStatusMatches_ne_revert hmatch⟩, rfl, rfl,
                    hlocal h eLast (exceptionalHalt eLast err) hworldL ⟨rfl, rfl, rfl⟩⟩
  exact hmain (measure e) (0xFFFFFF - b.memCap) st b h e hrel hworld hwithin (Nat.le_refl _) (Nat.le_refl _)

/-- Universal safety corollary (general dynamic-buffer version): by determinism, EVERY
    reachable `GuillotineFrameExec` outcome refines vanilla `EthLib.Execution.Evm.runFrame`. -/
theorem guillotine_runFrame_sound {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H)
    (memGrow : ConcreteMemGrower)
    (hlocal : WorldRelLocal WorldRel)
    (hhost : HostRefinesEthLib WorldRel runChild hostStep)
    (hgrow : MemGrowRefinesEthLib memGrow)
    (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) (hworld : WorldRel h e)
    (hwithin : GasMeter.gasHeld e.gas ≤ bound) :
    ∀ out,
      GuillotineFrameExec hostStep memGrow st b h out →
      OutcomeRefinesEthLib WorldRel out
        (EthLib.Execution.Evm.runFrame (EthLib.Execution.Evm.step .fusaka)
          (EthLib.Execution.Evm.step_decreases .fusaka) bound runChild e hwithin) := by
  intro out hexec
  obtain ⟨out0, hexec0, href0⟩ :=
    guillotine_runFrame_refines_ethlib WorldRel runChild hostStep memGrow
      hlocal hhost hgrow st b h e hrel hworld hwithin
  rw [guillotineFrameExec_deterministic hexec hexec0]
  exact href0

/-! ## 6. Main Theorem B: Zero-Reallocation Mainnet 16 MiB Refinement (No `MemGrowRefinesEthLib`!) -/

/-- **Mainnet Fixed-16 MiB Host-Composed Frame Refinement**:
    With `b.memCap = maxAlignedMemCap` (`0xFFFFE0`, 16 MiB) and total frame gas budget
    `e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas` (`538_443_775`, ~15× mainnet's
    36M block gas limit), **no dynamic buffer grower assumption is required**: using
    `fixedCapOogMemGrower`, Guillotine's Zean-lifted Zig `fn_evm_run` composed with any
    `HostRefinesEthLibFixedCap` handler terminates and matches vanilla
    `EthLib.Execution.Evm.runFrame` identically. -/
theorem guillotine_runFrame_mainnet_refines_ethlib {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H)
    (hlocal : WorldRelLocal WorldRel)
    (hhost : HostRefinesEthLibFixedCap maxAlignedMemCap mainnetMaxGas WorldRel runChild hostStep)
    (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096)
    (hcap : b.memCap = maxAlignedMemCap)
    (hbudget : e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas)
    (hworld : WorldRel h e)
    (hwithin : GasMeter.gasHeld e.gas ≤ bound) :
    ∃ out,
      GuillotineFrameExec hostStep fixedCapOogMemGrower st b h out ∧
      OutcomeRefinesEthLib WorldRel out
        (EthLib.Execution.Evm.runFrame (EthLib.Execution.Evm.step .fusaka)
          (EthLib.Execution.Evm.step_decreases .fusaka) bound runChild e hwithin) := by
  have hmain : ∀ (m : Nat) (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
      (hrel : FrameRel st b e 4096) (hcap : b.memCap = maxAlignedMemCap)
      (hbudget : e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas)
      (hworld : WorldRel h e) (hwithin : GasMeter.gasHeld e.gas ≤ bound),
      measure e ≤ m →
      ∃ out,
        GuillotineFrameExec hostStep fixedCapOogMemGrower st b h out ∧
        OutcomeRefinesEthLib WorldRel out (ethRunFrame runChild e hwithin) := by
    intro m
    induction m with
    | zero =>
      intro _ _ _ e hrel _ _ _ _ hmeas
      have hrun := hrel.running
      simp [EthLib.Execution.Evm.measure, hrun] at hmeas
    | succ m ih =>
      intro st b h e hrel hcap hbudget hworld hwithin hmeas
      obtain ⟨status, after, eLast, sLast, _, hstat_ne, hsteps, hrunRel, hrelLast, houtLast, hhostLast⟩ :=
        zig_evm_run_refines_ethlib st b e hrel
      obtain ⟨hwithinL, hmeasL, hhfL, hbudL, hrfL⟩ :=
        runFrame_of_ethLibRunRel runChild hrunRel hrel.memAligned hwithin
      have hbudgetL : eLast.gas + memoryGasCost eLast.memory.size ≤ mainnetMaxGas :=
        Nat.le_trans hbudL.budgetLe hbudget
      have hworldL : WorldRel h eLast := hlocal h e eLast hworld hhfL
      rw [hrfL]
      by_cases hs1 : status = statusStop
      · subst hs1
        have hnhL : eLast.pc < eLast.code.size → isHostByte (byteAt eLast.code eLast.pc) = false := by
          intro hpc; cases hb : isHostByte (byteAt eLast.code eLast.pc) with
          | false => rfl
          | true => exact absurd (hhostLast.mpr ⟨hpc, hb⟩) (by decide)
        simp only [StepOutcomeRel, statusStop, statusRunning, show (1 : Nat) ≠ 0 by decide, ↓reduceIte] at houtLast
        obtain ⟨e', hstep', hrun', herr', hout', hgas'⟩ := houtLast
        obtain ⟨hwithin', _, hrf'⟩ := runFrame_step_next runChild hwithinL hrelLast.running hstep'
        rw [hrf', runFrame_not_running runChild hwithin' hrun']
        exact ⟨.returned e'.gas .empty h, .stop hsteps hgas',
          hrun', herr', rfl, hout'.symm, hlocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
      · by_cases hs2 : status = statusRet
        · subst hs2
          have hnhL : eLast.pc < eLast.code.size → isHostByte (byteAt eLast.code eLast.pc) = false := by
            intro hpc; cases hb : isHostByte (byteAt eLast.code eLast.pc) with
            | false => rfl
            | true => exact absurd (hhostLast.mpr ⟨hpc, hb⟩) (by decide)
          simp only [StepOutcomeRel, statusRet, statusRunning, statusStop,
            show (2 : Nat) ≠ 0 by decide, show (2 : Nat) ≠ 1 by decide, ↓reduceIte] at houtLast
          obtain ⟨e', off, sz, hstep', hrun', herr', hgas', hoff', hsz', hslice'⟩ := houtLast
          obtain ⟨hwithin', _, hrf'⟩ := runFrame_step_next runChild hwithinL hrelLast.running hstep'
          rw [hrf', runFrame_not_running runChild hwithin' hrun']
          exact ⟨.returned e'.gas e'.output h, .ret hsteps hgas' hoff' hsz' hslice',
            hrun', herr', rfl, rfl, hlocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
        · by_cases hs3 : status = statusRevert
          · subst hs3
            have hnhL : eLast.pc < eLast.code.size → isHostByte (byteAt eLast.code eLast.pc) = false := by
              intro hpc; cases hb : isHostByte (byteAt eLast.code eLast.pc) with
              | false => rfl
              | true => exact absurd (hhostLast.mpr ⟨hpc, hb⟩) (by decide)
            simp only [StepOutcomeRel, statusRevert, statusRunning, statusStop, statusRet,
              show (3 : Nat) ≠ 0 by decide, show (3 : Nat) ≠ 1 by decide,
              show (3 : Nat) ≠ 2 by decide, ↓reduceIte] at houtLast
            obtain ⟨e', off, sz, hstep', hrun', herr', hgas', hoff', hsz', hslice'⟩ := houtLast
            obtain ⟨hwithin', _, hrf'⟩ := runFrame_step_next runChild hwithinL hrelLast.running hstep'
            rw [hrf', runFrame_not_running runChild hwithin' hrun']
            exact ⟨.reverted e'.gas e'.output h, .revert hsteps hgas' hoff' hsz' hslice',
              hrun', herr', rfl, rfl, hlocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
          · by_cases hs10 : status = statusHostOp
            · subst hs10
              simp only [StepOutcomeRel, statusHostOp, statusRunning, statusStop, statusRet, statusRevert,
                show (10 : Nat) ≠ 0 by decide, show (10 : Nat) ≠ 1 by decide,
                show (10 : Nat) ≠ 2 by decide, show (10 : Nat) ≠ 3 by decide, ↓reduceIte] at houtLast
              obtain ⟨hpcL, hhbL, hrelA, _⟩ := houtLast
              have hhspec := hhost after b h eLast hrelA hcap hbudgetL hworldL hwithinL hpcL hhbL
              have hrfS := runFrame_of_hostSingleStep runChild hwithinL hrelLast.running hrelLast.memAligned
              cases hhs : EthLibHostSingleStep runChild eLast hwithinL with
              | error err =>
                rw [hhs] at hhspec hrfS
                rw [hrfS]
                exact ⟨.aborted, .hostHalt hsteps hhspec, trivial⟩
              | ok e' =>
                rw [hhs] at hhspec hrfS
                by_cases hr' : e'.running = true
                · simp only [hr', ↓reduceIte] at hhspec hrfS
                  obtain ⟨st', b', h', hhc, hcap', hrel', hworld'⟩ := hhspec
                  obtain ⟨hwithin', hdec', hbud', hrf'⟩ := hrfS
                  rw [hrf']
                  obtain ⟨out, hexec, href⟩ := ih st' b' h' e' hrel' hcap'
                    (Nat.le_trans hbud'.budgetLe hbudgetL) hworld' hwithin' (by omega)
                  exact ⟨out, .hostCont hsteps hhc hexec, href⟩
                · simp only [hr'] at hhspec hrfS
                  obtain ⟨out, hhh, href⟩ := hhspec
                  rw [hrfS]
                  exact ⟨out, .hostHalt hsteps hhh, href⟩
            · by_cases hs11 : status = statusMemCapExceeded
              · subst hs11
                simp only [StepOutcomeRel, statusMemCapExceeded, statusRunning, statusStop, statusRet,
                  statusRevert, statusHostOp, show (11 : Nat) ≠ 0 by decide, show (11 : Nat) ≠ 1 by decide,
                  show (11 : Nat) ≠ 2 by decide, show (11 : Nat) ≠ 3 by decide,
                  show (11 : Nat) ≠ 10 by decide, ↓reduceIte] at houtLast
                obtain ⟨hmgL, _, _⟩ := houtLast
                rw [hcap] at hmgL
                have hoog := mainnet_memNeedsGrowth_is_outOfGas hrelLast.memAligned hbudgetL hmgL
                have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hoog
                simp only [EvmError.aborts, Bool.false_eq_true, ↓reduceIte] at hrfE
                rw [hrfE]
                exact ⟨.exceptional h, .memGrowOog hsteps rfl,
                  rfl, ⟨.outOfGas, rfl, by decide⟩, rfl, rfl,
                  hlocal h eLast (exceptionalHalt eLast .outOfGas) hworldL ⟨rfl, rfl, rfl⟩⟩
              · simp only [StepOutcomeRel, hstat_ne, hs1, hs2, hs3, hs10, hs11, ↓reduceIte] at houtLast
                obtain ⟨⟨err, hstepE, hnab, hmatch⟩, hgas0⟩ := houtLast
                have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hstepE
                have hnab_f : err.aborts = false := Bool.eq_false_iff.mpr hnab
                simp only [hnab_f, Bool.false_eq_true, ↓reduceIte] at hrfE
                rw [hrfE]
                exact ⟨.exceptional h,
                  .exceptional hstat_ne hs1 hs2 hs3 hs10 hs11 hsteps hgas0,
                  rfl, ⟨err, rfl, exceptionalStatusMatches_ne_revert hmatch⟩, rfl, rfl,
                  hlocal h eLast (exceptionalHalt eLast err) hworldL ⟨rfl, rfl, rfl⟩⟩
  exact hmain (measure e) st b h e hrel hcap hbudget hworld hwithin (Nat.le_refl _)

/-- Universal safety corollary (mainnet 16 MiB fixed-cap version). -/
theorem guillotine_runFrame_mainnet_sound {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H)
    (hlocal : WorldRelLocal WorldRel)
    (hhost : HostRefinesEthLibFixedCap maxAlignedMemCap mainnetMaxGas WorldRel runChild hostStep)
    (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096)
    (hcap : b.memCap = maxAlignedMemCap)
    (hbudget : e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas)
    (hworld : WorldRel h e)
    (hwithin : GasMeter.gasHeld e.gas ≤ bound) :
    ∀ out,
      GuillotineFrameExec hostStep fixedCapOogMemGrower st b h out →
      OutcomeRefinesEthLib WorldRel out
        (EthLib.Execution.Evm.runFrame (EthLib.Execution.Evm.step .fusaka)
          (EthLib.Execution.Evm.step_decreases .fusaka) bound runChild e hwithin) := by
  intro out hexec
  obtain ⟨out0, hexec0, href0⟩ :=
    guillotine_runFrame_mainnet_refines_ethlib WorldRel runChild hostStep
      hlocal hhost st b h e hrel hcap hbudget hworld hwithin
  rw [guillotineFrameExec_deterministic hexec hexec0]
  exact href0

end GuillotineEthLib.HostComposition
