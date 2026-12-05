/-
  GuillotineEthLib.MainTheorem

  Single-file reviewer entrypoint for Guillotine's formal verification against
  canonical `ethereum/EthLib` (`EthLib.Execution.Evm`, `Fork.fusaka`).

  An external reviewer can audit the entire end-to-end guarantee by reading:
    1. `RefinementSpec.lean` — concrete memory layout (`FrameBuffers`), state
       abstraction (`FrameRel`), 1-to-1 exceptional-halt classification
       (`ExceptionalStatusMatches`), and `MemNeedsGrowth` / `StepOutcomeRel`.
    2. `HostComposition.lean` & `MessageRefinement.lean` — pure concrete
       operational semantics (`GuillotineFrameExec`, `GuillotineMessageExec`,
       `GuillotineCreateExec`, containing ZERO `EthLib` types) and modular
       assume-guarantee host contracts.
    3. This file (`MainTheorem.lean`) — all top-level refinement, safety,
       determinism, partition, non-vacuity, and concrete end-to-end witness
       theorems re-exported in one place.
    4. `GuillotineEthLib.lean` — compile-time `#audit_proof` kernel check
       certifying zero `sorryAx` and zero custom axioms on every theorem below.
-/
import GuillotineEthLib.StepRefinement
import GuillotineEthLib.MemCapAnalysis
import GuillotineEthLib.HostComposition
import GuillotineEthLib.MessageRefinement
import GuillotineEthLib.NonVacuity

namespace GuillotineEthLib.MainTheorem

open Compiler.ZigAir
open Compiler.ZigAir.Memory
open Compiler.ZigAir.MemoryCallMachine
open EthLib.Base (byteAt)
open EthLib.Execution.Evm
open EthLib.Execution.State (TransactionState)
open GuillotineZean.MemoryHelpers
open GuillotineZean.EvmStep
open GuillotineZean.EvmStep.Generated
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase (u8Val u64Val)
open GuillotineEthLib.StepRefinement
open GuillotineEthLib.MemCapAnalysis
open GuillotineEthLib.HostComposition
open GuillotineEthLib.MessageRefinement
open GuillotineEthLib.NonVacuity

/-! ## 1. Zean-Lifted Zig 0.17.1 Kernel Refinement & Memory Safety (`fn_evm_step`, `fn_evm_run`) -/

/-- Single-step refinement of Zean-lifted Zig `fn_evm_step` (id 25) against
    `EthLib.Execution.Evm.step .fusaka`, with exact `statusHostOp` characterization,
    1-to-1 `ExceptionalStatusMatches` diagnostics, and non-vacuous `MemNeedsGrowth`. -/
theorem evm_step_refines_ethlib (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    ∃ status after,
      status < 256 ∧
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_step (stepArgs b) st .reuse)
        (.finished (.ok (u8Val status)) after) ∧
      StepOutcomeRel st after b status e 4096 ∧
      (status = statusHostOp ↔ e.pc < e.code.size ∧ isHostByte (byteAt e.code e.pc) = true) :=
  zig_evm_step_refines_ethlib st b e hrel

/-- Multi-step refinement and termination of Zean-lifted Zig `fn_evm_run` (id 27)
    across arbitrary in-kernel execution runs until the first halt, host boundary,
    or memory-capacity boundary. -/
theorem evm_run_refines_ethlib (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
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
      (status = statusHostOp ↔ eLast.pc < eLast.code.size ∧ isHostByte (byteAt eLast.code eLast.pc) = true) :=
  zig_evm_run_refines_ethlib st b e hrel

/-- Fault-freedom (memory & type safety): starting from any `FrameRel` state,
    Zean-lifted Zig `fn_evm_run` never triggers a Zean memory, alignment, bounds,
    or undefined-behavior fault. -/
theorem evm_run_safe (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) :
    MemoryCallMachine.Safe Generated.functions
      (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse) :=
  evm_run_fault_free st b e hrel

/-! ## 2. Quadratic Memory-Gas Cap (Eliminating `statusMemCapExceeded` Vacuity) -/

/-- At `maxAlignedMemCap = 0xFFFFE0` (16 MiB) and gas budget `≤ mainnetMaxGas`
    (`538_443_775`, ~15× mainnet's 36M block gas limit), any in-kernel memory access
    requiring growth past 16 MiB is provably `OutOfGas` in canonical EthLib. -/
theorem mainnet_mem_cap_exceeded_is_outOfGas {e : Evm .fusaka Nat}
    (hmod : e.memory.size % 32 = 0)
    (hbudget : e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas)
    (hgrow : MemNeedsGrowth e maxAlignedMemCap) :
    EthLib.Execution.Evm.step .fusaka e = .error .outOfGas :=
  mainnet_memNeedsGrowth_is_outOfGas hmod hbudget hgrow

/-! ## 3. Host-Composed Single-Frame Refinement Against Vanilla `EthLib.Execution.Evm.runFrame` -/

/-- Concrete single-frame execution (`GuillotineFrameExec`) is fully deterministic. -/
theorem frame_exec_deterministic {H : Type}
    {hostStep : ConcreteHostStep H} {memGrow : ConcreteMemGrower}
    {st : State} {b : FrameBuffers} {h : H} {out1 out2 : ConcreteFrameOutcome H}
    (h1 : GuillotineFrameExec hostStep memGrow st b h out1)
    (h2 : GuillotineFrameExec hostStep memGrow st b h out2) :
    out1 = out2 :=
  guillotineFrameExec_deterministic h1 h2

/-- **Single-Frame Assume-Guarantee Refinement (General Dynamic-Buffer Version)**:
    Composing Zean-lifted Zig `fn_evm_run` with any host handler satisfying
    `HostRefinesEthLib` and any memory grower satisfying `MemGrowRefinesEthLib`
    terminates and matches vanilla `EthLib.Execution.Evm.runFrame` at `Fork.fusaka`
    (remaining gas, output bytes, return/revert/exceptional/abort status, and host state). -/
theorem frame_refines_ethlib_runFrame {H : Type} {bound : Nat}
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
          (EthLib.Execution.Evm.step_decreases .fusaka) bound runChild e hwithin) :=
  guillotine_runFrame_refines_ethlib WorldRel runChild hostStep memGrow
    hlocal hhost hgrow st b h e hrel hworld hwithin

/-- **Single-Frame Assume-Guarantee Refinement (Mainnet 16 MiB Fixed-Cap, Zero Reallocation)**:
    With `b.memCap = maxAlignedMemCap` (`0xFFFFE0`) and gas budget `≤ mainnetMaxGas`,
    no dynamic memory grower assumption is needed: `fixedCapOogMemGrower` suffices to
    match vanilla `EthLib.Execution.Evm.runFrame` exactly. -/
theorem frame_mainnet_refines_ethlib_runFrame {H : Type} {bound : Nat}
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
          (EthLib.Execution.Evm.step_decreases .fusaka) bound runChild e hwithin) :=
  guillotine_runFrame_mainnet_refines_ethlib WorldRel runChild hostStep
    hlocal hhost st b h e hrel hcap hbudget hworld hwithin

/-- Universal safety corollary (mainnet 16 MiB fixed-cap): by determinism, every
    reachable `GuillotineFrameExec` outcome refines vanilla `EthLib.Execution.Evm.runFrame`. -/
theorem frame_mainnet_sound {H : Type} {bound : Nat}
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
          (EthLib.Execution.Evm.step_decreases .fusaka) bound runChild e hwithin) :=
  guillotine_runFrame_mainnet_sound WorldRel runChild hostStep
    hlocal hhost st b h e hrel hcap hbudget hworld hwithin

/-! ## 4. Complete 256-Byte Fusaka Partition & 6-Category Host Decomposition -/

/-- Exact kernel-certified Fusaka 256-byte opcode accounting:
    `112` in-kernel + `37` host (`15 + 1 + 5 + 4 + 5 + 7`) + `107` invalid = `256`. -/
theorem fusaka_256_opcode_accounting :
    let bytes := (List.finRange 256).map (fun i => UInt8.ofNat i.val)
    (bytes.countP (fun b => (Op.ofByte .fusaka b).isSome && !isHostByte b) = 112) ∧
    (bytes.countP (fun b => isHostByte b) = 37) ∧
    (bytes.countP (fun b => !(Op.ofByte .fusaka b).isSome) = 107) ∧
    (bytes.countP (fun b => hostCategoryOfByte b == some .envRead) = 15) ∧
    (bytes.countP (fun b => hostCategoryOfByte b == some .keccak) = 1) ∧
    (bytes.countP (fun b => hostCategoryOfByte b == some .accountRead) = 5) ∧
    (bytes.countP (fun b => hostCategoryOfByte b == some .storage) = 4) ∧
    (bytes.countP (fun b => hostCategoryOfByte b == some .log) = 5) ∧
    (bytes.countP (fun b => hostCategoryOfByte b == some .callOrSelfdestruct) = 7) ∧
    (112 + 37 + 107 = 256) ∧
    (15 + 1 + 5 + 4 + 5 + 7 = 37) :=
  fusaka_opcode_counts

/-- Exact 1-to-1 agreement between `hostCategoryOfByte`, `isHostByte`, and EthLib's
    own Fusaka instruction tables for every byte `0x00..0xff`. -/
theorem host_category_partition (b : UInt8) :
    (hostCategoryOfByte b).isSome = isHostByte b ∧
    (isHostByte b = true → (Op.ofByte .fusaka b).isSome = true) ∧
    (match Op.ofByte .fusaka b with
     | none => hostCategoryOfByte b = none
     | some op => hostCategoryOfByte b = ethLibHostCategoryOfOp op) :=
  host_opcode_partition b

/-- `HostRefinesEthLib` decomposes with exact `iff` equivalence into the 6 orthogonal
    `HostCategory` obligations (`envRead`, `keccak`, `accountRead`, `storage`, `log`,
    `callOrSelfdestruct`). -/
theorem host_contract_iff_six_categories {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H) :
    HostRefinesEthLib WorldRel runChild hostStep ↔
      (∀ cat : HostCategory, HostCategoryRefines cat WorldRel runChild hostStep) :=
  hostRefinesEthLib_iff_categories WorldRel runChild hostStep

/-- Fixed-capacity `HostRefinesEthLibFixedCap` decomposes with exact `iff` equivalence
    into the 6 orthogonal `HostCategory` obligations. -/
theorem host_fixed_cap_contract_iff_six_categories (cap maxBudget : Nat) {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H) :
    HostRefinesEthLibFixedCap cap maxBudget WorldRel runChild hostStep ↔
      (∀ cat : HostCategory, HostCategoryRefinesFixedCap cap maxBudget cat WorldRel runChild hostStep) :=
  hostRefinesEthLibFixedCap_iff_categories cap maxBudget WorldRel runChild hostStep

/-! ## 5. Recursive Multi-Frame `processMessage` & `processCreateMessage` Refinement -/

/-- Concrete multi-frame message execution (`GuillotineMessageExec`) is deterministic. -/
theorem message_exec_deterministic {M W H : Type} {sys : ConcreteMessageSystem M W H}
    {msg : M} {w : W} {out1 out2 : ConcreteMsgOutcome W}
    (h1 : GuillotineMessageExec sys msg w out1) (h2 : GuillotineMessageExec sys msg w out2) :
    out1 = out2 :=
  guillotineMessageExec_deterministic h1 h2

/-- Concrete multi-frame creation execution (`GuillotineCreateExec`) is deterministic. -/
theorem create_exec_deterministic {M W H : Type} {sys : ConcreteMessageSystem M W H}
    {msg : M} {w : W} {out1 out2 : ConcreteMsgOutcome W}
    (h1 : GuillotineCreateExec sys msg w out1) (h2 : GuillotineCreateExec sys msg w out2) :
    out1 = out2 :=
  guillotineCreateExec_deterministic h1 h2

/-- **Multi-Frame Message-Call Refinement (`EthLib.Execution.Evm.processMessage .fusaka`)**:
    Across arbitrary nested `CALL`/`STATICCALL`/`DELEGATECALL`/`CALLCODE`/`CREATE`/`CREATE2`,
    precompiles, and state rollback on revert/exceptional halt. -/
theorem processMessage_refines_ethlib {M W H : Type}
    (MsgRel : M → Message .fusaka → Prop)
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (FrameWorldRel : H → Evm .fusaka Nat → Prop)
    (sys : ConcreteMessageSystem M W H)
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun _ => True) sys)
    (hgrow : MemGrowRefinesEthLib sys.memGrow)
    (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate)
    (hmsgRel : MsgRel msg m) (hwRel : WorldStateRel w state substate) :
    ∃ out,
      GuillotineMessageExec sys msg w out ∧
      MsgOutcomeRefinesEthLib WorldStateRel out
        (Subtype.val <$> EthLib.Execution.Evm.processMessage .fusaka m state substate) :=
  guillotine_processMessage_refines_ethlib MsgRel WorldStateRel FrameWorldRel sys
    href hgrow msg w m state substate hmsgRel hwRel

/-- **Multi-Frame Contract-Creation Refinement (`EthLib.Execution.Evm.processCreateMessage .fusaka`)**:
    Includes `prepareCreation`, nested initcode execution, and `depositCode` (EIP-2/170/3541). -/
theorem processCreateMessage_refines_ethlib {M W H : Type}
    (MsgRel : M → Message .fusaka → Prop)
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (FrameWorldRel : H → Evm .fusaka Nat → Prop)
    (sys : ConcreteMessageSystem M W H)
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun _ => True) sys)
    (hgrow : MemGrowRefinesEthLib sys.memGrow)
    (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate)
    (hmsgRel : MsgRel msg m) (hwRel : WorldStateRel w state substate) :
    ∃ out,
      GuillotineCreateExec sys msg w out ∧
      MsgOutcomeRefinesEthLib WorldStateRel out
        (Subtype.val <$> EthLib.Execution.Evm.processCreateMessage .fusaka m state substate) :=
  guillotine_processCreateMessage_refines_ethlib MsgRel WorldStateRel FrameWorldRel sys
    href hgrow msg w m state substate hmsgRel hwRel

/-- **Mainnet Fixed-16 MiB Multi-Frame `processMessage` Refinement (Zero Reallocation)**:
    Every nested frame executes in a fixed 16 MiB buffer (`fixedCapOogMemGrower`) with
    no dynamic memory-grow assumption at any depth, for all `m.gas ≤ mainnetMaxGas`. -/
theorem processMessage_mainnet_refines_ethlib {M W H : Type}
    (MsgRel : M → Message .fusaka → Prop)
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (FrameWorldRel : H → Evm .fusaka Nat → Prop)
    (sys : ConcreteMessageSystem M W H)
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun c => c = maxAlignedMemCap) sys)
    (hgrow_fixed : sys.memGrow = fixedCapOogMemGrower)
    (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate)
    (hgasMax : m.gas ≤ mainnetMaxGas)
    (hmsgRel : MsgRel msg m) (hwRel : WorldStateRel w state substate) :
    ∃ out,
      GuillotineMessageExec sys msg w out ∧
      MsgOutcomeRefinesEthLib WorldStateRel out
        (Subtype.val <$> EthLib.Execution.Evm.processMessage .fusaka m state substate) :=
  guillotine_processMessage_mainnet_refines_ethlib MsgRel WorldStateRel FrameWorldRel sys
    href hgrow_fixed msg w m state substate hgasMax hmsgRel hwRel

/-- **Mainnet Fixed-16 MiB Multi-Frame `processCreateMessage` Refinement (Zero Reallocation)**. -/
theorem processCreateMessage_mainnet_refines_ethlib {M W H : Type}
    (MsgRel : M → Message .fusaka → Prop)
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (FrameWorldRel : H → Evm .fusaka Nat → Prop)
    (sys : ConcreteMessageSystem M W H)
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun c => c = maxAlignedMemCap) sys)
    (hgrow_fixed : sys.memGrow = fixedCapOogMemGrower)
    (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate)
    (hgasMax : m.gas ≤ mainnetMaxGas)
    (hmsgRel : MsgRel msg m) (hwRel : WorldStateRel w state substate) :
    ∃ out,
      GuillotineCreateExec sys msg w out ∧
      MsgOutcomeRefinesEthLib WorldStateRel out
        (Subtype.val <$> EthLib.Execution.Evm.processCreateMessage .fusaka m state substate) :=
  guillotine_processCreateMessage_mainnet_refines_ethlib MsgRel WorldStateRel FrameWorldRel sys
    href hgrow_fixed msg w m state substate hgasMax hmsgRel hwRel

/-! ## 6. Constructive Non-Vacuity & Concrete End-to-End Witness -/

/-- Bootstrapping `FrameRel` from an uninitialized `validJd` buffer by executing
    Guillotine's actual Zean-lifted Zig 0.17.1 `fn_mark_jump_dests`. -/
theorem init_frame_via_zig_markJumpDests (m : Message .fusaka) (state : TransactionState)
    (substate : Substate) (memCap : Nat)
    (hgas : m.gas < 2 ^ 64) (hcapAligned : memCap % 32 = 0) (hcapLim : memCap ≤ 0xFFFFFF)
    (hcodeLim : m.code.size ≤ 0xFFFFFF) (hcdLim : m.data.size < 2 ^ 32) :
    let rawSt := mkRawInitFrameState m state substate memCap
    let b := mkFrameBuffers memCap
    let codeView : ByteArray.View := ⟨b.codeAddr, m.code.size⟩
    let destsView : ByteArray.View := ⟨b.validJdAddr, m.code.size⟩
    ∃ fuel after,
      GuillotineZean.EvmLoopOps.Generated.fn_mark_jump_dests.runFuel fuel
        [codeView.pointer false true, u64Val m.code.size, destsView.pointer true true] rawSt =
        .finished (.ok (.scalar .unit)) after ∧
      FrameRel after b (startFrame m state substate m.gas) 4096 :=
  frameRel_init_via_markJumpDests m state substate memCap hgas hcapAligned hcapLim hcodeLim hcdLim

/-- Constructive, choice-free inhabitation of `HostRefinesEthLibFixedCap` across all 37
    Fusaka host opcodes (proving the assume-guarantee host contract is satisfiable). -/
theorem host_contract_inhabited_37_opcodes {bound : Nat}
    (runChild : MessageRunner .fusaka Nat bound)
    (hchildOut : ∀ caller msg hlt child hused,
      runChild caller msg hlt = .ok ⟨child, hused⟩ → child.output.size < 2 ^ 32) :
    WorldRelLocal RefWorldRel ∧
    HostRefinesEthLibFixedCap maxAlignedMemCap mainnetMaxGas RefWorldRel runChild (refHostStep runChild) :=
  hostRefinesEthLibFixedCap_inhabited runChild hchildOut

/-- Constructive inhabitation of the mainnet memory-growth contract (both fixed 16 MiB
    `fixedCapOogMemGrower` and dynamic growth up to 16 MiB). -/
theorem memGrow_contract_inhabited_mainnet :
    (∀ (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat),
      FrameRel st b e 4096 →
      b.memCap = maxAlignedMemCap →
      e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas →
      MemNeedsGrowth e b.memCap →
      EthLib.Execution.Evm.step .fusaka e = .error .outOfGas) ∧
    (∃ (memGrow : ConcreteMemGrower),
      ∀ (st : State) (b : FrameBuffers) (e : Evm .fusaka Nat),
        FrameRel st b e 4096 →
        e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas →
        MemNeedsGrowth e b.memCap →
        match memGrow st b with
        | .grown st' b' => b.memCap < b'.memCap ∧ FrameRel st' b' e 4096
        | .outOfGas => EthLib.Execution.Evm.step .fusaka e = .error .outOfGas) :=
  memGrowRefinesEthLib_mainnet_inhabited

/-- Concrete end-to-end execution of `CALLVALUE; PUSH1 42; ADD; PUSH0; MSTORE; PUSH1 32;
    PUSH0; RETURN` (`callvalue = 100`, `gas = 1000`) through actual Zean-lifted Zig
    `fn_mark_jump_dests` + `GuillotineFrameExec` (interleaving Host `CALLVALUE` with
    Zean-lifted Zig `fn_evm_run`), returning exact 32-byte word `142` (`0x8e`) with `979` gas. -/
theorem concrete_mixed_host_and_zig_witness :
    let rawSt := mkRawInitFrameState demoMessage demoState .empty maxAlignedMemCap
    let b := mkFrameBuffers maxAlignedMemCap
    let codeView : ByteArray.View := ⟨b.codeAddr, demoCode.size⟩
    let destsView : ByteArray.View := ⟨b.validJdAddr, demoCode.size⟩
    ∃ fuel st0,
      GuillotineZean.EvmLoopOps.Generated.fn_mark_jump_dests.runFuel fuel
        [codeView.pointer false true, u64Val demoCode.size, destsView.pointer true true] rawSt =
        .finished (.ok (.scalar .unit)) st0 ∧
      GuillotineFrameExec (refHostStep noChildRunner) fixedCapOogMemGrower st0 b demoHost0
        (.returned 979 demoExpectedOutput demoHost0) ∧
      demoExpectedOutput.size = 32 ∧
      byteAt demoExpectedOutput 31 = 0x8e :=
  e2e_mixed_host_and_zig_program

end GuillotineEthLib.MainTheorem
