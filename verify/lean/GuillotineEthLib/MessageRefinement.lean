/-
  GuillotineEthLib.MessageRefinement

  Complete 6-way host-opcode classification, modular host-contract decomposition,
  and recursive multi-frame refinement against canonical `ethereum/EthLib`
  (`EthLib.Execution.Evm.processMessage .fusaka` and
   `EthLib.Execution.Evm.processCreateMessage .fusaka`).

  Key results:
    1. `host_opcode_partition` & `fusaka_opcode_counts` (`decide +kernel`):
       Certifies across all 256 byte values that Guillotine's 37 host opcodes
       partition into 6 exact, mutually-disjoint categories matching EthLib's own
       instruction tables:
         - `envRead` (15): `ADDRESS`, `ORIGIN`, `CALLER`, `CALLVALUE`, `GASPRICE`,
           `BLOCKHASH`, `COINBASE`, `TIMESTAMP`, `NUMBER`, `PREVRANDAO`,
           `GASLIMIT`, `CHAINID`, `BASEFEE`, `BLOBHASH`, `BLOBBASEFEE`
         - `keccak` (1): `KECCAK256`
         - `accountRead` (5): `BALANCE`, `EXTCODESIZE`, `EXTCODECOPY`,
           `EXTCODEHASH`, `SELFBALANCE`
         - `storage` (4): `SLOAD`, `SSTORE`, `TLOAD`, `TSTORE`
         - `log` (5): `LOG0`..`LOG4`
         - `callOrSelfdestruct` (7): `CREATE`, `CALL`, `CALLCODE`, `DELEGATECALL`,
           `CREATE2`, `STATICCALL`, `SELFDESTRUCT`
       together with 112 in-kernel opcodes and 107 invalid Fusaka bytes
       (`112 + 37 + 107 = 256`).
    2. `hostRefinesEthLib_iff_categories` & `hostRefinesEthLibFixedCap_iff_categories`:
       Exact iff decomposition of `HostRefinesEthLib` into the 6 orthogonal
       category obligations so future verification of individual host families
       plugs in modularly.
    3. Pure concrete multi-frame operational semantics (`ConcreteMessageSystem`,
       `ConcreteExec`, `GuillotineTreeFrameExec`, `GuillotineMessageExec`,
       `GuillotineCreateExec`, ZERO `EthLib` types) + determinism.
    4. Full recursive call-tree & creation-tree refinement theorems:
         - `guillotine_processMessage_refines_ethlib` / `_sound`
         - `guillotine_processCreateMessage_refines_ethlib` / `_sound`
         - `guillotine_processMessage_mainnet_refines_ethlib` / `_sound`
         - `guillotine_processCreateMessage_mainnet_refines_ethlib` / `_sound`
       In the mainnet fixed-16 MiB theorems (`message.gas ≤ mainnetMaxGas`),
       ZERO dynamic memory-growth assumption is required at ANY call depth
       because `child.gas < caller.gas ≤ message.gas ≤ mainnetMaxGas` propagates
       inductively across the entire nested call/create tree.
-/
import GuillotineEthLib.HostComposition
import EthLib.Execution.Evm.Call.MessageCall

namespace GuillotineEthLib.MessageRefinement

open Compiler.ZigAir
open Compiler.ZigAir.Memory
open Compiler.ZigAir.MemoryCallMachine
open GuillotineZean.EvmStep
open GuillotineZean.EvmStep.Generated
open GuillotineEthLib.RefinementSpec
open GuillotineEthLib.StepBase
open GuillotineEthLib.StepRefinement
open GuillotineEthLib.MemCapAnalysis
open GuillotineEthLib.HostComposition
open EthLib.Base (Fork U256 byteAt)
open EthLib.Execution.State (TransactionState)
open EthLib.Execution.Evm

/-! ## 1. Exact 6-Way Host Opcode Partition & 256-Byte Fusaka Accounting -/

/-- Orthogonal classification of the 37 Fusaka opcodes delegated across the host boundary. -/
inductive HostCategory where
  | envRead
  | keccak
  | accountRead
  | storage
  | log
  | callOrSelfdestruct
  deriving DecidableEq, Repr

/-- Map any byte to its host category, or `none` if executed in-kernel or invalid at Fusaka. -/
def hostCategoryOfByte (op : UInt8) : Option HostCategory :=
  let b := op.toNat
  if b == 0x20 then some .keccak
  else if b == 0x30 || b == 0x32 || b == 0x33 || b == 0x34 || b == 0x3a ||
          (0x40 ≤ b && b ≤ 0x46) || (0x48 ≤ b && b ≤ 0x4a) then some .envRead
  else if b == 0x31 || b == 0x3b || b == 0x3c || b == 0x3f || b == 0x47 then some .accountRead
  else if b == 0x54 || b == 0x55 || b == 0x5c || b == 0x5d then some .storage
  else if 0xa0 ≤ b && b ≤ 0xa4 then some .log
  else if b == 0xf0 || b == 0xf1 || b == 0xf2 || b == 0xf4 ||
          b == 0xf5 || b == 0xfa || b == 0xff then some .callOrSelfdestruct
  else none

/-- EthLib's own instruction-table classification for a decoded Fusaka opcode. -/
def ethLibHostCategoryOfOp (op : Op) : Option HostCategory :=
  if (environmentStep (Meter := Nat) .fusaka op).isSome then some .envRead
  else if op == .keccak256 then some .keccak
  else if (accountStep (Meter := Nat) .fusaka op).isSome then some .accountRead
  else if (storageStep (fork := .fusaka) (Meter := Nat) op).isSome ||
          (transientStorageStep (Meter := Nat) .fusaka op).isSome then some .storage
  else if (logOpStep (fork := .fusaka) (Meter := Nat) op).isSome then some .log
  else if (selfdestructOpStep (Meter := Nat) .fusaka op).isSome ||
          (messageInstruction (Meter := Nat) .fusaka op).isSome then some .callOrSelfdestruct
  else none

private theorem host_partition_all_bytes :
    (List.finRange 256).all (fun i =>
      let b := UInt8.ofNat i.val
      ((hostCategoryOfByte b).isSome == isHostByte b) &&
      (if isHostByte b then (Op.ofByte .fusaka b).isSome else true) &&
      (match Op.ofByte .fusaka b with
       | none => hostCategoryOfByte b == none
       | some op => hostCategoryOfByte b == ethLibHostCategoryOfOp op)) = true := by
  decide +kernel

/-- **Complete 256-Byte Host Opcode Partition Certificate**:
    Every byte `0x00..0xff` is classified by `hostCategoryOfByte` in exact 1-to-1
    agreement with `isHostByte` AND with EthLib's own Fusaka instruction tables
    (`environmentStep`, `keccak256`, `accountStep`, `storageStep`,
    `transientStorageStep`, `logOpStep`, `selfdestructOpStep`, `messageInstruction`). -/
theorem host_opcode_partition (b : UInt8) :
    (hostCategoryOfByte b).isSome = isHostByte b ∧
    (isHostByte b = true → (Op.ofByte .fusaka b).isSome = true) ∧
    (match Op.ofByte .fusaka b with
     | none => hostCategoryOfByte b = none
     | some op => hostCategoryOfByte b = ethLibHostCategoryOfOp op) := by
  have hall := List.all_eq_true.mp host_partition_all_bytes
  have hmem : (⟨b.toNat, b.toBitVec.isLt⟩ : Fin 256) ∈ List.finRange 256 := List.mem_finRange _
  have h := hall ⟨b.toNat, b.toBitVec.isLt⟩ hmem
  have hb : UInt8.ofNat b.toNat = b := by
    apply UInt8.eq_of_toBitVec_eq
    simp
  rw [hb] at h
  simp only [Bool.and_eq_true, beq_iff_eq] at h
  refine ⟨h.1.1, ?_, ?_⟩
  · intro hhost
    simpa [hhost] using h.1.2
  · cases hop : Op.ofByte .fusaka b with
    | none => simpa [hop] using h.2
    | some op => simpa [hop] using h.2

/-- Exact Fusaka 256-byte opcode accounting:
    112 in-kernel opcodes + 37 host opcodes (`15 + 1 + 5 + 4 + 5 + 7`) + 107 invalid = 256. -/
theorem fusaka_opcode_counts :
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
    (15 + 1 + 5 + 4 + 5 + 7 = 37) := by
  decide +kernel

/-! ## 2. Modular Decomposition of `HostRefinesEthLib` into the 6 Categories -/

/-- Host refinement obligation restricted to a single opcode category `cat`. -/
def HostCategoryRefines (cat : HostCategory) {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H) : Prop :=
  ∀ (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat),
    FrameRel st b e 4096 →
    WorldRel h e →
    ∀ (hwithin : GasMeter.gasHeld e.gas ≤ bound),
    e.pc < e.code.size →
    hostCategoryOfByte (byteAt e.code e.pc) = some cat →
    match EthLibHostSingleStep runChild e hwithin with
    | .error _ => hostStep st b h = .halted .aborted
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

/-- **Modular Host Contract Decomposition**: `HostRefinesEthLib` holds if and only if
    each of the 6 orthogonal `HostCategory` obligations holds independently. -/
theorem hostRefinesEthLib_iff_categories {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H) :
    HostRefinesEthLib WorldRel runChild hostStep ↔
      (∀ cat : HostCategory, HostCategoryRefines cat WorldRel runChild hostStep) := by
  constructor
  · intro hhost cat st b h e hrel hworld hwithin hpc hcat
    have hpart := (host_opcode_partition (byteAt e.code e.pc)).1
    have hhb : isHostByte (byteAt e.code e.pc) = true := by
      rw [← hpart, hcat]; rfl
    exact hhost st b h e hrel hworld hwithin hpc hhb
  · intro hcats st b h e hrel hworld hwithin hpc hhb
    have hpart := (host_opcode_partition (byteAt e.code e.pc)).1
    cases hcat : hostCategoryOfByte (byteAt e.code e.pc) with
    | none =>
      rw [hcat] at hpart
      simp [hhb] at hpart
    | some cat =>
      exact hcats cat st b h e hrel hworld hwithin hpc hcat

/-- Fixed-capacity host refinement obligation restricted to a single opcode category `cat`. -/
def HostCategoryRefinesFixedCap (cap maxBudget : Nat) (cat : HostCategory) {H : Type} {bound : Nat}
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
    hostCategoryOfByte (byteAt e.code e.pc) = some cat →
    match EthLibHostSingleStep runChild e hwithin with
    | .error _ => hostStep st b h = .halted .aborted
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

/-- Fixed-capacity modular decomposition of `HostRefinesEthLibFixedCap` across the 6 categories. -/
theorem hostRefinesEthLibFixedCap_iff_categories (cap maxBudget : Nat) {H : Type} {bound : Nat}
    (WorldRel : H → Evm .fusaka Nat → Prop)
    (runChild : MessageRunner .fusaka Nat bound)
    (hostStep : ConcreteHostStep H) :
    HostRefinesEthLibFixedCap cap maxBudget WorldRel runChild hostStep ↔
      (∀ cat : HostCategory, HostCategoryRefinesFixedCap cap maxBudget cat WorldRel runChild hostStep) := by
  constructor
  · intro hhost cat st b h e hrel hcap hbud hworld hwithin hpc hcat
    have hpart := (host_opcode_partition (byteAt e.code e.pc)).1
    have hhb : isHostByte (byteAt e.code e.pc) = true := by
      rw [← hpart, hcat]; rfl
    exact hhost st b h e hrel hcap hbud hworld hwithin hpc hhb
  · intro hcats st b h e hrel hcap hbud hworld hwithin hpc hhb
    have hpart := (host_opcode_partition (byteAt e.code e.pc)).1
    cases hcat : hostCategoryOfByte (byteAt e.code e.pc) with
    | none =>
      rw [hcat] at hpart
      simp [hhb] at hpart
    | some cat =>
      exact hcats cat st b h e hrel hcap hbud hworld hwithin hpc hcat

/-! ## 3. Pure Concrete Multi-Frame Operational Semantics (Zero `EthLib` Types) -/

/-- Observable outcome of a message call or contract creation, parameterized by an
    opaque concrete world-state type `W` (containing zero `EthLib` types). -/
inductive ConcreteMsgOutcome (W : Type) where
  | returned (gas : Nat) (output : ByteArray) (world : W)
  | reverted (gas : Nat) (output : ByteArray) (world : W)
  | exceptional (world : W)
  | aborted

/-- Result of executing one concrete host opcode in a multi-frame system:
    continue locally, halt locally, or invoke a nested child message call / creation
    with an explicit continuation `resume` consuming the child's `ConcreteMsgOutcome`. -/
inductive ConcreteCallHostResult (M W H : Type) where
  | cont (st' : State) (b' : FrameBuffers) (h' : H)
  | halted (out : ConcreteFrameOutcome H)
  | invokeChild (isCreate : Bool) (childMsg : M) (childWorld : W)
      (resume : ConcreteMsgOutcome W → ConcreteHostResult H)

/-- Result of preparing a concrete message for execution: abort on state error,
    return immediately (e.g., precompile execution), or launch a Zig `fn_evm_run` frame. -/
inductive ConcreteMessageInit (W H : Type) where
  | aborted
  | immediate (out : ConcreteMsgOutcome W)
  | runCode (st : State) (b : FrameBuffers) (h : H)

/-- Concrete multi-frame host system around Guillotine's Zean-lifted Zig `fn_evm_run`.
    Contains ZERO `EthLib` types. -/
structure ConcreteMessageSystem (M W H : Type) where
  initMessage : M → W → ConcreteMessageInit W H
  rollbackMessage : W → ConcreteFrameOutcome H → ConcreteMsgOutcome W
  prepareCreate : M → W → Option W
  depositCode : W → ConcreteMsgOutcome W → Option (ConcreteMsgOutcome W)
  callHostStep : State → FrameBuffers → H → ConcreteCallHostResult M W H
  memGrow : ConcreteMemGrower

/-- Execution level inside the concrete recursive call/create tree. -/
inductive ExecKind where
  | frame
  | msg (isCreate : Bool)

abbrev ExecInput (M W H : Type) : ExecKind → Type
  | .frame => State × FrameBuffers × H
  | .msg _ => M × W

abbrev ExecOutput (W H : Type) : ExecKind → Type
  | .frame => ConcreteFrameOutcome H
  | .msg _ => ConcreteMsgOutcome W

/-- Pure concrete big-step operational semantics for multi-frame execution:
    composes Zean-lifted Zig `fn_evm_run` (`GuillotineZean.EvmStep.Generated.functions`),
    host opcodes, nested `CALL`/`STATICCALL`/`DELEGATECALL`/`CALLCODE`/`CREATE`/`CREATE2`,
    precompiles, rollback on revert/exceptional halt, and creation code deposit.
    Contains ZERO `EthLib` types and ZERO choice operators. -/
inductive ConcreteExec {M W H : Type} (sys : ConcreteMessageSystem M W H) :
    (k : ExecKind) → ExecInput M W H k → ExecOutput W H k → Prop where
  | frameStop {st after : State} {b : FrameBuffers} {h : H} {gas : Nat} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusStop)) after) →
      Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 gas)) →
      ConcreteExec sys .frame (st, b, h) (.returned gas .empty h)
  | frameRet {st after : State} {b : FrameBuffers} {h : H} {gas off sz : Nat} {out : ByteArray} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusRet)) after) →
      Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 gas)) →
      Memory.load after (regPtr b regOutOffset) = .ok (.scalar (.int false 64 off)) →
      Memory.load after (regPtr b regOutSize) = .ok (.scalar (.int false 64 sz)) →
      MemSliceEq after b off sz out →
      ConcreteExec sys .frame (st, b, h) (.returned gas out h)
  | frameRevert {st after : State} {b : FrameBuffers} {h : H} {gas off sz : Nat} {out : ByteArray} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusRevert)) after) →
      Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 gas)) →
      Memory.load after (regPtr b regOutOffset) = .ok (.scalar (.int false 64 off)) →
      Memory.load after (regPtr b regOutSize) = .ok (.scalar (.int false 64 sz)) →
      MemSliceEq after b off sz out →
      ConcreteExec sys .frame (st, b, h) (.reverted gas out h)
  | frameExceptional {st after : State} {b : FrameBuffers} {h : H} {status : Nat} :
      status ≠ statusRunning → status ≠ statusStop → status ≠ statusRet →
      status ≠ statusRevert → status ≠ statusHostOp → status ≠ statusMemCapExceeded →
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val status)) after) →
      Memory.load after (regPtr b regGas) = .ok (.scalar (.int false 64 0)) →
      ConcreteExec sys .frame (st, b, h) (.exceptional h)
  | frameHostCont {st after st' : State} {b b' : FrameBuffers} {h h' : H}
      {out : ConcreteFrameOutcome H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusHostOp)) after) →
      sys.callHostStep after b h = .cont st' b' h' →
      ConcreteExec sys .frame (st', b', h') out →
      ConcreteExec sys .frame (st, b, h) out
  | frameHostHalt {st after : State} {b : FrameBuffers} {h : H}
      {out : ConcreteFrameOutcome H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusHostOp)) after) →
      sys.callHostStep after b h = .halted out →
      ConcreteExec sys .frame (st, b, h) out
  | frameChildCont {st after st' : State} {b b' : FrameBuffers} {h h' : H}
      {isCreate : Bool} {cMsg : M} {cW : W}
      {resume : ConcreteMsgOutcome W → ConcreteHostResult H}
      {cOut : ConcreteMsgOutcome W} {out : ConcreteFrameOutcome H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusHostOp)) after) →
      sys.callHostStep after b h = .invokeChild isCreate cMsg cW resume →
      ConcreteExec sys (.msg isCreate) (cMsg, cW) cOut →
      resume cOut = .cont st' b' h' →
      ConcreteExec sys .frame (st', b', h') out →
      ConcreteExec sys .frame (st, b, h) out
  | frameChildHalt {st after : State} {b : FrameBuffers} {h : H}
      {isCreate : Bool} {cMsg : M} {cW : W}
      {resume : ConcreteMsgOutcome W → ConcreteHostResult H}
      {cOut : ConcreteMsgOutcome W} {out : ConcreteFrameOutcome H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusHostOp)) after) →
      sys.callHostStep after b h = .invokeChild isCreate cMsg cW resume →
      ConcreteExec sys (.msg isCreate) (cMsg, cW) cOut →
      resume cOut = .halted out →
      ConcreteExec sys .frame (st, b, h) out
  | frameMemGrowCont {st after st' : State} {b b' : FrameBuffers} {h : H}
      {out : ConcreteFrameOutcome H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusMemCapExceeded)) after) →
      sys.memGrow after b = .grown st' b' →
      ConcreteExec sys .frame (st', b', h) out →
      ConcreteExec sys .frame (st, b, h) out
  | frameMemGrowOog {st after : State} {b : FrameBuffers} {h : H} :
      Steps Generated.functions
        (start Generated.functions FunctionId.fn_evm_run (stepArgs b) st .reuse)
        (.finished (.ok (u8Val statusMemCapExceeded)) after) →
      sys.memGrow after b = .outOfGas →
      ConcreteExec sys .frame (st, b, h) (.exceptional h)
  | msgAbort {msg : M} {w : W} :
      sys.initMessage msg w = .aborted →
      ConcreteExec sys (.msg false) (msg, w) .aborted
  | msgImmediate {msg : M} {w : W} {out : ConcreteMsgOutcome W} :
      sys.initMessage msg w = .immediate out →
      ConcreteExec sys (.msg false) (msg, w) out
  | msgRunCode {msg : M} {w : W} {st : State} {b : FrameBuffers} {h : H}
      {frameOut : ConcreteFrameOutcome H} :
      sys.initMessage msg w = .runCode st b h →
      ConcreteExec sys .frame (st, b, h) frameOut →
      ConcreteExec sys (.msg false) (msg, w) (sys.rollbackMessage w frameOut)
  | createPrepareAbort {msg : M} {w : W} :
      sys.prepareCreate msg w = none →
      ConcreteExec sys (.msg true) (msg, w) .aborted
  | createInitAbort {msg : M} {w prepW : W} :
      sys.prepareCreate msg w = some prepW →
      ConcreteExec sys (.msg false) (msg, prepW) .aborted →
      ConcreteExec sys (.msg true) (msg, w) .aborted
  | createDepositAbort {msg : M} {w prepW : W} {midOut : ConcreteMsgOutcome W} :
      sys.prepareCreate msg w = some prepW →
      ConcreteExec sys (.msg false) (msg, prepW) midOut →
      midOut ≠ .aborted →
      sys.depositCode w midOut = none →
      ConcreteExec sys (.msg true) (msg, w) .aborted
  | createDepositOk {msg : M} {w prepW : W} {midOut finalOut : ConcreteMsgOutcome W} :
      sys.prepareCreate msg w = some prepW →
      ConcreteExec sys (.msg false) (msg, prepW) midOut →
      midOut ≠ .aborted →
      sys.depositCode w midOut = some finalOut →
      ConcreteExec sys (.msg true) (msg, w) finalOut

/-- Concrete multi-frame execution of a single frame (with recursive child calls). -/
abbrev GuillotineTreeFrameExec {M W H : Type} (sys : ConcreteMessageSystem M W H)
    (st : State) (b : FrameBuffers) (h : H) (out : ConcreteFrameOutcome H) : Prop :=
  ConcreteExec sys .frame (st, b, h) out

/-- Concrete multi-frame execution of an Ethereum message call. -/
abbrev GuillotineMessageExec {M W H : Type} (sys : ConcreteMessageSystem M W H)
    (msg : M) (w : W) (out : ConcreteMsgOutcome W) : Prop :=
  ConcreteExec sys (.msg false) (msg, w) out

/-- Concrete multi-frame execution of an Ethereum contract creation. -/
abbrev GuillotineCreateExec {M W H : Type} (sys : ConcreteMessageSystem M W H)
    (msg : M) (w : W) (out : ConcreteMsgOutcome W) : Prop :=
  ConcreteExec sys (.msg true) (msg, w) out

/-! ## 4. Full Multi-Frame Determinism -/

private theorem steps_u8_unique' {prog : Program} {cfg : Execution}
    {a b : Nat} {s1 s2 : State}
    (h1 : Steps prog cfg (.finished (.ok (u8Val a)) s1))
    (h2 : Steps prog cfg (.finished (.ok (u8Val b)) s2)) :
    a = b ∧ s1 = s2 := by
  obtain ⟨hr, hs⟩ := steps_finished_unique h1 h2
  cases hr
  exact ⟨rfl, hs⟩

private theorem load_u64_unique' {s : State} {p : Value} {a b : Nat}
    (h1 : Memory.load s p = .ok (.scalar (.int false 64 a)))
    (h2 : Memory.load s p = .ok (.scalar (.int false 64 b))) : a = b := by
  have h := h1.symm.trans h2
  cases h
  rfl

/-- Full determinism of the multi-frame concrete execution semantics across frames,
    message calls, and contract creations simultaneously. -/
theorem concreteExec_deterministic {M W H : Type} {sys : ConcreteMessageSystem M W H}
    {k : ExecKind} {inp : ExecInput M W H k} {out1 out2 : ExecOutput W H k}
    (h1 : ConcreteExec sys k inp out1) (h2 : ConcreteExec sys k inp out2) :
    out1 = out2 := by
  induction h1 with
  | frameStop hs1 hgas1 =>
    cases h2 with
    | frameStop hs2 hgas2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [load_u64_unique' hgas1 hgas2]
    | frameExceptional _ hne _ _ _ _ hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1.symm hne
    | frameRet hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRevert hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostHalt hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildCont hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildHalt hs2 _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowOog hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
  | frameRet hs1 hgas1 hoff1 hsz1 hslice1 =>
    cases h2 with
    | frameRet hs2 hgas2 hoff2 hsz2 hslice2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [load_u64_unique' hgas1 hgas2]
      have ho := load_u64_unique' hoff1 hoff2
      have hs := load_u64_unique' hsz1 hsz2
      subst ho; subst hs
      rw [memSliceEq_unique hslice1 hslice2]
    | frameExceptional _ _ hne _ _ _ hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1.symm hne
    | frameStop hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRevert hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostHalt hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildCont hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildHalt hs2 _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowOog hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
  | frameRevert hs1 hgas1 hoff1 hsz1 hslice1 =>
    cases h2 with
    | frameRevert hs2 hgas2 hoff2 hsz2 hslice2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [load_u64_unique' hgas1 hgas2]
      have ho := load_u64_unique' hoff1 hoff2
      have hs := load_u64_unique' hsz1 hsz2
      subst ho; subst hs
      rw [memSliceEq_unique hslice1 hslice2]
    | frameExceptional _ _ _ hne _ _ hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1.symm hne
    | frameStop hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRet hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostHalt hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildCont hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildHalt hs2 _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowOog hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
  | frameExceptional _ hne1 hne2 hne3 hne10 hne11 hs1 _ =>
    cases h2 with
    | frameExceptional _ _ _ _ _ _ _ _ => rfl
    | frameStop hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 hne1
    | frameRet hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 hne2
    | frameRevert hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 hne3
    | frameHostCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 hne10
    | frameHostHalt hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 hne10
    | frameChildCont hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 hne10
    | frameChildHalt hs2 _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 hne10
    | frameMemGrowCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 hne11
    | frameMemGrowOog hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 hne11
  | frameHostCont hs1 hh1 _ ih =>
    cases h2 with
    | frameHostCont hs2 hh2 hc2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
      exact ih hc2
    | frameHostHalt hs2 hh2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameChildCont hs2 hh2 _ _ _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameChildHalt hs2 hh2 _ _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameExceptional _ _ _ _ hne _ hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1.symm hne
    | frameStop hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRet hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRevert hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowOog hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
  | frameHostHalt hs1 hh1 =>
    cases h2 with
    | frameHostHalt hs2 hh2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2; rfl
    | frameHostCont hs2 hh2 _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameChildCont hs2 hh2 _ _ _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameChildHalt hs2 hh2 _ _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameExceptional _ _ _ _ hne _ hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1.symm hne
    | frameStop hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRet hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRevert hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowOog hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
  | frameChildCont hs1 hh1 _ hres1 _ ih_child ih_cont =>
    cases h2 with
    | frameChildCont hs2 hh2 hch2 hres2 hc2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
      have hceq := ih_child hch2
      subst hceq
      rw [hres1] at hres2; cases hres2
      exact ih_cont hc2
    | frameChildHalt hs2 hh2 hch2 hres2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
      have hceq := ih_child hch2
      subst hceq
      rw [hres1] at hres2; cases hres2
    | frameHostCont hs2 hh2 _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameHostHalt hs2 hh2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameExceptional _ _ _ _ hne _ hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1.symm hne
    | frameStop hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRet hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRevert hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowOog hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
  | frameChildHalt hs1 hh1 _ hres1 ih_child =>
    cases h2 with
    | frameChildHalt hs2 hh2 hch2 hres2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
      have hceq := ih_child hch2
      subst hceq
      rw [hres1] at hres2; cases hres2; rfl
    | frameChildCont hs2 hh2 hch2 hres2 _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
      have hceq := ih_child hch2
      subst hceq
      rw [hres1] at hres2; cases hres2
    | frameHostCont hs2 hh2 _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameHostHalt hs2 hh2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hh1] at hh2; cases hh2
    | frameExceptional _ _ _ _ hne _ hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1.symm hne
    | frameStop hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRet hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRevert hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameMemGrowOog hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
  | frameMemGrowCont hs1 hg1 _ ih =>
    cases h2 with
    | frameMemGrowCont hs2 hg2 hc2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hg1] at hg2; cases hg2
      exact ih hc2
    | frameMemGrowOog hs2 hg2 =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hg1] at hg2; cases hg2
    | frameExceptional _ _ _ _ _ hne hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1.symm hne
    | frameStop hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRet hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRevert hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostHalt hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildCont hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildHalt hs2 _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
  | frameMemGrowOog hs1 hg1 =>
    cases h2 with
    | frameMemGrowOog _ _ => rfl
    | frameMemGrowCont hs2 hg2 _ =>
      obtain ⟨-, rfl⟩ := steps_u8_unique' hs1 hs2
      rw [hg1] at hg2; cases hg2
    | frameExceptional _ _ _ _ _ hne hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1.symm hne
    | frameStop hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRet hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameRevert hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostCont hs2 _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameHostHalt hs2 _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildCont hs2 _ _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
    | frameChildHalt hs2 _ _ _ => exact absurd (steps_u8_unique' hs1 hs2).1 (by decide)
  | msgAbort hi1 =>
    cases h2 with
    | msgAbort _ => rfl
    | msgImmediate hi2 => rw [hi1] at hi2; cases hi2
    | msgRunCode hi2 _ => rw [hi1] at hi2; cases hi2
  | msgImmediate hi1 =>
    cases h2 with
    | msgImmediate hi2 => rw [hi1] at hi2; cases hi2; rfl
    | msgAbort hi2 => rw [hi1] at hi2; cases hi2
    | msgRunCode hi2 _ => rw [hi1] at hi2; cases hi2
  | msgRunCode hi1 _ ih =>
    cases h2 with
    | msgRunCode hi2 hf2 =>
      rw [hi1] at hi2; cases hi2
      rw [ih hf2]
    | msgAbort hi2 => rw [hi1] at hi2; cases hi2
    | msgImmediate hi2 => rw [hi1] at hi2; cases hi2
  | createPrepareAbort hp1 =>
    cases h2 with
    | createPrepareAbort _ => rfl
    | createInitAbort _ _ => rfl
    | createDepositAbort _ _ _ _ => rfl
    | createDepositOk hp2 _ _ _ => rw [hp1] at hp2; cases hp2
  | createInitAbort hp1 _ ih =>
    cases h2 with
    | createPrepareAbort _ => rfl
    | createInitAbort _ _ => rfl
    | createDepositAbort _ _ _ _ => rfl
    | createDepositOk hp2 hm2 hne _ =>
      rw [hp1] at hp2; cases hp2
      exact absurd (ih hm2).symm hne
  | createDepositAbort hp1 _ hne1 hd1 ih =>
    cases h2 with
    | createPrepareAbort _ => rfl
    | createInitAbort _ _ => rfl
    | createDepositAbort _ _ _ _ => rfl
    | createDepositOk hp2 hm2 _ hd2 =>
      rw [hp1] at hp2; cases hp2
      have hm := ih hm2; subst hm
      rw [hd1] at hd2; cases hd2
  | createDepositOk hp1 _ hne1 hd1 ih =>
    cases h2 with
    | createPrepareAbort hp2 => rw [hp1] at hp2; cases hp2
    | createInitAbort hp2 hm2 =>
      rw [hp1] at hp2; cases hp2
      exact absurd (ih hm2) hne1
    | createDepositAbort hp2 hm2 _ hd2 =>
      rw [hp1] at hp2; cases hp2
      have hm := ih hm2; subst hm
      rw [hd1] at hd2; cases hd2
    | createDepositOk hp2 hm2 _ hd2 =>
      rw [hp1] at hp2; cases hp2
      have hm := ih hm2; subst hm
      rw [hd1] at hd2; cases hd2; rfl

theorem guillotineMessageExec_deterministic {M W H : Type} {sys : ConcreteMessageSystem M W H}
    {msg : M} {w : W} {out1 out2 : ConcreteMsgOutcome W}
    (h1 : GuillotineMessageExec sys msg w out1) (h2 : GuillotineMessageExec sys msg w out2) :
    out1 = out2 :=
  concreteExec_deterministic h1 h2

theorem guillotineCreateExec_deterministic {M W H : Type} {sys : ConcreteMessageSystem M W H}
    {msg : M} {w : W} {out1 out2 : ConcreteMsgOutcome W}
    (h1 : GuillotineCreateExec sys msg w out1) (h2 : GuillotineCreateExec sys msg w out2) :
    out1 = out2 :=
  concreteExec_deterministic h1 h2

/-! ## 5. Multi-Frame Refinement Contract against `EthLib.processMessage` & `processCreateMessage` -/

/-- Exact correspondence between a concrete `ConcreteMsgOutcome W` and a canonical
    `EthLib.Execution.Evm.processMessage` / `processCreateMessage` result. -/
def MsgOutcomeRefinesEthLib {W : Type}
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (out : ConcreteMsgOutcome W)
    (ethRes : Except EvmError (Evm .fusaka Nat)) : Prop :=
  match out, ethRes with
  | .returned gas output w, .ok e =>
    e.running = false ∧ e.error = none ∧ gas = e.gas ∧ output = e.output ∧
      WorldStateRel w e.state e.substate
  | .reverted gas output w, .ok e =>
    e.running = false ∧ e.error = some .revert ∧ gas = e.gas ∧ output = e.output ∧
      WorldStateRel w e.state e.substate
  | .exceptional w, .ok e =>
    e.running = false ∧ (∃ err, e.error = some err ∧ err ≠ .revert) ∧
      e.gas = 0 ∧ e.output = .empty ∧ WorldStateRel w e.state e.substate
  | .aborted, .error _ => True
  | _, _ => False

/-- Precompile execution result matching lines 331–337 of `EthLib.Execution.Evm.Call.MessageCall`. -/
def ethPrecompileResult (m : Message .fusaka) (addr : Nat) (evm0 : Evm .fusaka Nat) :
    Evm .fusaka Nat :=
  if m.disablePrecompiles then { evm0 with running := false }
  else
    match runPrecompile .fusaka addr evm0 with
    | some after => after
    | none => { evm0 with running := false }

/-- State and substate setup matching lines 313–329 of `EthLib.Execution.Evm.Call.MessageCall`. -/
def ethPrepareMessage (m : Message .fusaka) (state : TransactionState) (substate : Substate) :
    Except EvmError (TransactionState × Substate) :=
  let st1 := startState .fusaka m state
  let transfers := m.shouldTransferValue ∧ m.value ≠ 0
  if transfers then
    match (st1.moveEther .fusaka m.caller m.currentTarget m.value).mapError EvmError.state with
    | .error err => .error err
    | .ok st2 =>
      let sub2 :=
        { substate with
          logs := pushTransferLog .fusaka substate.logs m.caller m.currentTarget m.value
          simulatedLogs := pushSimulatedTransferLog .fusaka substate.simulatedLogs m.caller
            m.currentTarget m.value }
      .ok (st2, sub2)
  else .ok (st1, substate)

/-- Local single-step multi-frame refinement contract for a `ConcreteMessageSystem`.
    Notice that this contract is **purely local**: it does NOT mention `processMessage`,
    `processCreateMessage`, or `runFrame` — only single-step `EthLib.step`, message init,
    rollback, `prepareCreation`, and `depositCode`.
    Parameterized by `CapOk : Nat → Prop` (`fun _ => True` for general dynamic buffers;
    `fun c => c = maxAlignedMemCap` for zero-reallocation 16 MiB mainnet execution). -/
structure MessageSystemRefinesEthLib {M W H : Type}
    (MsgRel : M → Message .fusaka → Prop)
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (FrameWorldRel : H → Evm .fusaka Nat → Prop)
    (CapOk : Nat → Prop)
    (sys : ConcreteMessageSystem M W H) : Prop where
  frameWorldLocal : WorldRelLocal FrameWorldRel
  initMessageRefines :
    ∀ (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate),
      MsgRel msg m →
      WorldStateRel w state substate →
      match ethPrepareMessage m state substate with
      | .error _ => sys.initMessage msg w = .aborted
      | .ok (state2, substate2) =>
        let evm0 := startFrame m state2 substate2 m.gas
        match precompileAddress .fusaka m with
        | some addr =>
          ∃ out, sys.initMessage msg w = .immediate out ∧
            MsgOutcomeRefinesEthLib WorldStateRel out
              (.ok (rollbackOnError state (ethPrecompileResult m addr evm0)))
        | none =>
          ∃ st b h, sys.initMessage msg w = .runCode st b h ∧
            CapOk b.memCap ∧
            FrameRel st b evm0 4096 ∧
            FrameWorldRel h evm0
  rollbackRefines :
    ∀ (w0 : W) (state0 : TransactionState) (substate0 : Substate)
      (frameOut : ConcreteFrameOutcome H) (ethRes : Except EvmError (Evm .fusaka Nat)),
      WorldStateRel w0 state0 substate0 →
      OutcomeRefinesEthLib FrameWorldRel frameOut ethRes →
      MsgOutcomeRefinesEthLib WorldStateRel
        (sys.rollbackMessage w0 frameOut) (rollbackOnError state0 <$> ethRes)
  prepareCreateRefines :
    ∀ (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate),
      MsgRel msg m →
      WorldStateRel w state substate →
      match prepareCreation .fusaka state m.currentTarget with
      | .error _ => sys.prepareCreate msg w = none
      | .ok prepared =>
        ∃ prepW, sys.prepareCreate msg w = some prepW ∧
          WorldStateRel prepW prepared substate
  depositCodeRefines :
    ∀ (w0 : W) (state0 : TransactionState) (substate0 : Substate)
      (midOut : ConcreteMsgOutcome W) (evm : Evm .fusaka Nat),
      WorldStateRel w0 state0 substate0 →
      MsgOutcomeRefinesEthLib WorldStateRel midOut (.ok evm) →
      match depositCode .fusaka state0 evm with
      | .error _ => sys.depositCode w0 midOut = none
      | .ok after =>
        ∃ finalOut, sys.depositCode w0 midOut = some finalOut ∧
          MsgOutcomeRefinesEthLib WorldStateRel finalOut (.ok after)
  callHostRefines :
    ∀ (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat),
      FrameRel st b e 4096 →
      CapOk b.memCap →
      FrameWorldRel h e →
      e.pc < e.code.size →
      isHostByte (byteAt e.code e.pc) = true →
      match EthLib.Execution.Evm.step .fusaka e with
      | .error err =>
        if err.aborts then sys.callHostStep st b h = .halted .aborted
        else ∃ out, sys.callHostStep st b h = .halted out ∧
          OutcomeRefinesEthLib FrameWorldRel out (.ok (exceptionalHalt e err))
      | .ok (.next e') =>
        if e'.running then
          ∃ st' b' h', sys.callHostStep st b h = .cont st' b' h' ∧
            CapOk b'.memCap ∧ FrameRel st' b' e' 4096 ∧ FrameWorldRel h' e'
        else
          ∃ out, sys.callHostStep st b h = .halted out ∧
            OutcomeRefinesEthLib FrameWorldRel out (.ok e')
      | .ok (.child caller childMsg resume) =>
        ∃ cMsg cW resumeConc,
          sys.callHostStep st b h = .invokeChild childMsg.target.isNone cMsg cW resumeConc ∧
          MsgRel cMsg childMsg ∧
          WorldStateRel cW caller.state caller.substate.child ∧
          (∀ (cOut : ConcreteMsgOutcome W) (childRes : Except EvmError (Evm .fusaka Nat)),
            MsgOutcomeRefinesEthLib WorldStateRel cOut childRes →
            match childRes with
            | .error _ => resumeConc cOut = .halted .aborted
            | .ok child =>
              match resume child with
              | .error err =>
                if err.aborts then resumeConc cOut = .halted .aborted
                else ∃ out, resumeConc cOut = .halted out ∧
                  OutcomeRefinesEthLib FrameWorldRel out (.ok (exceptionalHalt e err))
              | .ok e' =>
                if e'.running then
                  ∃ st' b' h', resumeConc cOut = .cont st' b' h' ∧
                    CapOk b'.memCap ∧ FrameRel st' b' e' 4096 ∧ FrameWorldRel h' e'
                else
                  ∃ out, resumeConc cOut = .halted out ∧
                    OutcomeRefinesEthLib FrameWorldRel out (.ok e'))

/-! ## 6. EthLib `processMessage` / `processCreateMessage` Unfolding Helpers -/

private theorem val_map_rollback (state : TransactionState) (bound : Nat)
    (r : Except EvmError { evm : Evm .fusaka Nat // GasMeter.gasHeld evm.gas ≤ bound })
    (f : { evm : Evm .fusaka Nat // GasMeter.gasHeld evm.gas ≤ bound } →
         { evm : Evm .fusaka Nat // GasMeter.gasHeld evm.gas ≤ bound })
    (hf : ∀ x, (f x).val = rollbackOnError state x.val) :
    Subtype.val <$> (f <$> r) = rollbackOnError state <$> (Subtype.val <$> r) := by
  cases r with
  | error _ => rfl
  | ok x => simp [Functor.map, Except.map, hf]

private theorem processMessage_unfold (m : Message .fusaka) (state : TransactionState)
    (substate : Substate) :
    Subtype.val <$> processMessage (Meter := Nat) .fusaka m state substate =
      match ethPrepareMessage m state substate with
      | .error err => .error err
      | .ok (state2, substate2) =>
        let evm0 := startFrame m state2 substate2 m.gas
        match precompileAddress .fusaka m with
        | some addr => .ok (rollbackOnError state (ethPrecompileResult m addr evm0))
        | none =>
          rollbackOnError state <$>
            ethRunFrame (bound := m.gas)
              (fun caller child _ =>
                match child.target with
                | some _ => processMessage (Meter := Nat) .fusaka child caller.state caller.substate.child
                | none => processCreateMessage (Meter := Nat) .fusaka child caller.state caller.substate.child)
              evm0 (Nat.le_refl _) := by
  unfold processMessage processCreateMessage ethPrepareMessage ethPrecompileResult
  conv => lhs; rw [processMessageWith]
  rw [val_map_rollback state m.gas _ _ (fun _ => rfl)]
  dsimp only [GasMeter.start, liftExcept, MonadExceptOf.throw, throw, throwThe,
    bind, Except.bind, pure, Except.pure]
  by_cases htr : m.shouldTransferValue = true ∧ m.value ≠ 0
  · have htrT : (m.shouldTransferValue = true ∧ m.value ≠ 0) = True :=
      propext ⟨fun _ => trivial, fun _ => htr⟩
    simp only [htrT, ↓reduceIte]
    cases hmv : (startState .fusaka m state).moveEther .fusaka m.caller m.currentTarget m.value with
    | error se =>
      simp only [Except.mapError, Functor.map, Except.map]
    | ok state2 =>
      simp only [Except.mapError]
      cases hpc : precompileAddress .fusaka m with
      | some addr =>
        by_cases hdis : m.disablePrecompiles = true
        · simp only [hdis, ↓reduceIte, Functor.map, Except.map]
        · have hdisf : m.disablePrecompiles = false := Bool.eq_false_iff.mpr hdis
          simp only [hdisf, Bool.false_eq_true, ↓reduceIte]
          change rollbackOnError state <$> _ = rollbackOnError state <$> Except.ok _
          apply congrArg (rollbackOnError state <$> ·)
          split
          · rename_i after heq; simp only [htrT, ↓reduceIte] at heq; simp [heq, Functor.map, Except.map]
          · rename_i heq; simp only [htrT, ↓reduceIte] at heq; simp [heq, Functor.map, Except.map]
      | none =>
        simp only [ethRunFrame, runFrame, pure, Except.pure]; rfl
  · have htrF : (m.shouldTransferValue = true ∧ m.value ≠ 0) = False :=
      propext ⟨fun h => htr h, fun h => h.elim⟩
    simp only [htrF, ↓reduceIte]
    cases hpc : precompileAddress .fusaka m with
    | some addr =>
      by_cases hdis : m.disablePrecompiles = true
      · simp only [hdis, ↓reduceIte, Functor.map, Except.map]
      · have hdisf : m.disablePrecompiles = false := Bool.eq_false_iff.mpr hdis
        simp only [hdisf, Bool.false_eq_true, ↓reduceIte]
        change rollbackOnError state <$> _ = rollbackOnError state <$> Except.ok _
        apply congrArg (rollbackOnError state <$> ·)
        split
        · rename_i after heq; simp only [htrF, ↓reduceIte] at heq; simp [heq, Functor.map, Except.map]
        · rename_i heq; simp only [htrF, ↓reduceIte] at heq; simp [heq, Functor.map, Except.map]
    | none =>
      simp only [ethRunFrame, runFrame, pure, Except.pure]; rfl

private theorem processCreateMessage_unfold (m : Message .fusaka) (state : TransactionState)
    (substate : Substate) :
    Subtype.val <$> processCreateMessage (Meter := Nat) .fusaka m state substate =
      match prepareCreation .fusaka state m.currentTarget with
      | .error err => .error err
      | .ok prepared =>
        match Subtype.val <$> processMessage (Meter := Nat) .fusaka m prepared substate with
        | .error err => .error err
        | .ok evm => depositCode .fusaka state evm := by
  unfold processCreateMessage processMessage
  conv => lhs; rw [processCreateMessageWith]
  dsimp only [liftExcept, MonadExceptOf.throw, throw, throwThe,
    bind, Except.bind, pure, Except.pure]
  cases hprep : prepareCreation .fusaka state m.currentTarget with
  | error err => rfl
  | ok prepared =>
    dsimp only
    cases hpm : processMessageWith (M := Except EvmError) (Meter := Nat) .fusaka
        (fun _ _ => Except.ok ()) m prepared substate with
    | error err => rfl
    | ok res =>
      rcases res with ⟨evm, used⟩
      dsimp only
      conv => rhs; simp only [Functor.map, Except.map]
      split
      · rename_i e heq; simp [heq, Functor.map, Except.map]
      · rename_i after heq; simp [heq, Functor.map, Except.map]

private theorem msgOutcomeRefines_ne_aborted {W : Type}
    {WorldStateRel : W → TransactionState → Substate → Prop}
    {out : ConcreteMsgOutcome W} {e : Evm .fusaka Nat}
    (href : MsgOutcomeRefinesEthLib WorldStateRel out (.ok e)) :
    out ≠ .aborted := by
  intro h; subst h; exact href

/-! ## 7. Frame-Level Lifting Inside the Multi-Frame Recursion -/

private theorem treeFrame_refines_general {M W H : Type} {bound : Nat}
    {MsgRel : M → Message .fusaka → Prop}
    {WorldStateRel : W → TransactionState → Substate → Prop}
    {FrameWorldRel : H → Evm .fusaka Nat → Prop}
    {sys : ConcreteMessageSystem M W H}
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun _ => True) sys)
    (hgrow : MemGrowRefinesEthLib sys.memGrow)
    (runChild : MessageRunner .fusaka Nat bound)
    (hchild : ∀ (caller : Evm .fusaka Nat) (childMsg : Message .fusaka) (hlt : childMsg.gas < bound)
      (cMsg : M) (cW : W),
      MsgRel cMsg childMsg →
      WorldStateRel cW caller.state caller.substate.child →
      ∃ cOut,
        ConcreteExec sys (.msg childMsg.target.isNone) (cMsg, cW) cOut ∧
        MsgOutcomeRefinesEthLib WorldStateRel cOut (Subtype.val <$> runChild caller childMsg hlt))
    (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) (hworld : FrameWorldRel h e)
    (hwithin : GasMeter.gasHeld e.gas ≤ bound) :
    ∃ out,
      GuillotineTreeFrameExec sys st b h out ∧
      OutcomeRefinesEthLib FrameWorldRel out (ethRunFrame runChild e hwithin) := by
  have hmain : ∀ (m k : Nat) (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
      (hrel : FrameRel st b e 4096) (hworld : FrameWorldRel h e)
      (hwithin : GasMeter.gasHeld e.gas ≤ bound),
      EthLib.Execution.Evm.measure e ≤ m →
      0xFFFFFF - b.memCap ≤ k →
      ∃ out,
        GuillotineTreeFrameExec sys st b h out ∧
        OutcomeRefinesEthLib FrameWorldRel out (ethRunFrame runChild e hwithin) := by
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
        have hworldL : FrameWorldRel h eLast := href.frameWorldLocal h e eLast hworld hhfL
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
          exact ⟨.returned e'.gas .empty h, .frameStop hsteps hgas',
            hrun', herr', rfl, hout'.symm, href.frameWorldLocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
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
            exact ⟨.returned e'.gas e'.output h, .frameRet hsteps hgas' hoff' hsz' hslice',
              hrun', herr', rfl, rfl, href.frameWorldLocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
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
              exact ⟨.reverted e'.gas e'.output h, .frameRevert hsteps hgas' hoff' hsz' hslice',
                hrun', herr', rfl, rfl, href.frameWorldLocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
            · by_cases hs10 : status = statusHostOp
              · subst hs10
                simp only [StepOutcomeRel, statusHostOp, statusRunning, statusStop, statusRet, statusRevert,
                  show (10 : Nat) ≠ 0 by decide, show (10 : Nat) ≠ 1 by decide,
                  show (10 : Nat) ≠ 2 by decide, show (10 : Nat) ≠ 3 by decide, ↓reduceIte] at houtLast
                obtain ⟨hpcL, hhbL, hrelA, _⟩ := houtLast
                have hhspec := href.callHostRefines after b h eLast hrelA trivial hworldL hpcL hhbL
                have hrfS := runFrame_of_hostSingleStep runChild hwithinL hrelLast.running hrelLast.memAligned
                cases hstepL : EthLib.Execution.Evm.step .fusaka eLast with
                | error err =>
                  rw [hstepL] at hhspec
                  rw [ethLibHostSingleStep_error runChild hwithinL hstepL] at hrfS
                  by_cases hab : err.aborts
                  · simp only [hab, ↓reduceIte] at hhspec hrfS
                    rw [hrfS]
                    exact ⟨.aborted, .frameHostHalt hsteps hhspec, trivial⟩
                  · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
                    simp only [habf, Bool.false_eq_true, ↓reduceIte] at hhspec hrfS
                    simp only [exceptionalHalt, Bool.false_eq_true, ↓reduceIte] at hrfS
                    obtain ⟨out, hhh, houtRef⟩ := hhspec
                    rw [hrfS]
                    exact ⟨out, .frameHostHalt hsteps hhh, houtRef⟩
                | ok res =>
                  cases res with
                  | next e' =>
                    rw [hstepL] at hhspec
                    rw [ethLibHostSingleStep_next runChild hwithinL hstepL] at hrfS
                    by_cases hr' : e'.running = true
                    · simp only [hr', ↓reduceIte] at hhspec hrfS
                      obtain ⟨st', b', h', hhc, _, hrel', hworld'⟩ := hhspec
                      obtain ⟨hwithin', hdec', _, hrf'⟩ := hrfS
                      rw [hrf']
                      obtain ⟨out, hexec, houtRef⟩ := ih_m (0xFFFFFF - b'.memCap) st' b' h' e'
                        hrel' hworld' hwithin' (by omega) (Nat.le_refl _)
                      exact ⟨out, .frameHostCont hsteps hhc hexec, houtRef⟩
                    · have hrf0 : e'.running = false := Bool.eq_false_iff.mpr hr'
                      simp only [hrf0, Bool.false_eq_true, ↓reduceIte] at hhspec hrfS
                      obtain ⟨out, hhh, houtRef⟩ := hhspec
                      rw [hrfS]
                      exact ⟨out, .frameHostHalt hsteps hhh, houtRef⟩
                  | child caller childMsg resume =>
                    rw [hstepL] at hhspec
                    rw [ethLibHostSingleStep_child runChild hwithinL hrelLast.running hstepL] at hrfS
                    obtain ⟨cMsg, cW, resumeConc, hhcall, hcMsgRel, hcWRel, hresSpec⟩ := hhspec
                    have hlt : childMsg.gas < bound :=
                      Nat.lt_of_lt_of_le (EthLib.Execution.Evm.step_decreases .fusaka hrelLast.running hstepL).1 hwithinL
                    obtain ⟨cOut, hcExec, hcRef⟩ := hchild caller childMsg hlt cMsg cW hcMsgRel hcWRel
                    have hspec := hresSpec cOut (Subtype.val <$> runChild caller childMsg hlt) hcRef
                    cases hrc : runChild caller childMsg hlt with
                    | error err =>
                      rw [hrc] at hrfS hspec
                      simp only [Functor.map, Except.map] at hspec
                      rw [hrfS]
                      exact ⟨.aborted, .frameChildHalt hsteps hhcall hcExec hspec, trivial⟩
                    | ok ch =>
                      rcases ch with ⟨child, hused⟩
                      rw [hrc] at hrfS hspec
                      simp only [Functor.map, Except.map] at hspec
                      dsimp only at hrfS
                      cases hres : resume child with
                      | error err =>
                        rw [hres] at hrfS hspec
                        by_cases hab : err.aborts
                        · simp only [hab, ↓reduceIte] at hrfS hspec
                          rw [hrfS]
                          exact ⟨.aborted, .frameChildHalt hsteps hhcall hcExec hspec, trivial⟩
                        · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
                          simp only [habf, Bool.false_eq_true, ↓reduceIte] at hrfS hspec
                          simp only [exceptionalHalt, Bool.false_eq_true, ↓reduceIte] at hrfS
                          obtain ⟨out, hrh, houtRef⟩ := hspec
                          rw [hrfS]
                          exact ⟨out, .frameChildHalt hsteps hhcall hcExec hrh, houtRef⟩
                      | ok e' =>
                        rw [hres] at hrfS hspec
                        by_cases hr' : e'.running = true
                        · simp only [hr', ↓reduceIte] at hrfS hspec
                          obtain ⟨st', b', h', hrc', _, hrel', hworld'⟩ := hspec
                          obtain ⟨hwithin', hdec', _, hrf'⟩ := hrfS
                          rw [hrf']
                          obtain ⟨out, hexec, houtRef⟩ := ih_m (0xFFFFFF - b'.memCap) st' b' h' e'
                            hrel' hworld' hwithin' (by omega) (Nat.le_refl _)
                          exact ⟨out, .frameChildCont hsteps hhcall hcExec hrc' hexec, houtRef⟩
                        · have hrf0 : e'.running = false := Bool.eq_false_iff.mpr hr'
                          simp only [hrf0, Bool.false_eq_true, ↓reduceIte] at hrfS hspec
                          obtain ⟨out, hrh, houtRef⟩ := hspec
                          rw [hrfS]
                          exact ⟨out, .frameChildHalt hsteps hhcall hcExec hrh, houtRef⟩
              · by_cases hs11 : status = statusMemCapExceeded
                · subst hs11
                  simp only [StepOutcomeRel, statusMemCapExceeded, statusRunning, statusStop, statusRet,
                    statusRevert, statusHostOp, show (11 : Nat) ≠ 0 by decide, show (11 : Nat) ≠ 1 by decide,
                    show (11 : Nat) ≠ 2 by decide, show (11 : Nat) ≠ 3 by decide,
                    show (11 : Nat) ≠ 10 by decide, ↓reduceIte] at houtLast
                  obtain ⟨hmgL, hrelA, _⟩ := houtLast
                  have hgspec := hgrow after b eLast hrelA hmgL
                  cases hmg : sys.memGrow after b with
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
                    exact ⟨.exceptional h, .frameMemGrowOog hsteps hmg,
                      rfl, ⟨.outOfGas, rfl, by decide⟩, rfl, rfl,
                      href.frameWorldLocal h eLast (exceptionalHalt eLast .outOfGas) hworldL ⟨rfl, rfl, rfl⟩⟩
                · simp only [StepOutcomeRel, hstat_ne, hs1, hs2, hs3, hs10, hs11, ↓reduceIte] at houtLast
                  obtain ⟨⟨err, hstepE, hnab, hmatch⟩, hgas0⟩ := houtLast
                  have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hstepE
                  have hnab_f : err.aborts = false := Bool.eq_false_iff.mpr hnab
                  simp only [hnab_f, Bool.false_eq_true, ↓reduceIte] at hrfE
                  rw [hrfE]
                  exact ⟨.exceptional h,
                    .frameExceptional hstat_ne hs1 hs2 hs3 hs10 hs11 hsteps hgas0,
                    rfl, ⟨err, rfl, exceptionalStatusMatches_ne_revert hmatch⟩, rfl, rfl,
                    href.frameWorldLocal h eLast (exceptionalHalt eLast err) hworldL ⟨rfl, rfl, rfl⟩⟩
      | succ k ih_k =>
        intro st b h e hrel hworld hwithin hmeas hk
        obtain ⟨status, after, eLast, sLast, _, hstat_ne, hsteps, hrunRel, hrelLast, houtLast, hhostLast⟩ :=
          zig_evm_run_refines_ethlib st b e hrel
        obtain ⟨hwithinL, hmeasL, hhfL, _, hrfL⟩ :=
          runFrame_of_ethLibRunRel runChild hrunRel hrel.memAligned hwithin
        have hworldL : FrameWorldRel h eLast := href.frameWorldLocal h e eLast hworld hhfL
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
          exact ⟨.returned e'.gas .empty h, .frameStop hsteps hgas',
            hrun', herr', rfl, hout'.symm, href.frameWorldLocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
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
            exact ⟨.returned e'.gas e'.output h, .frameRet hsteps hgas' hoff' hsz' hslice',
              hrun', herr', rfl, rfl, href.frameWorldLocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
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
              exact ⟨.reverted e'.gas e'.output h, .frameRevert hsteps hgas' hoff' hsz' hslice',
                hrun', herr', rfl, rfl, href.frameWorldLocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
            · by_cases hs10 : status = statusHostOp
              · subst hs10
                simp only [StepOutcomeRel, statusHostOp, statusRunning, statusStop, statusRet, statusRevert,
                  show (10 : Nat) ≠ 0 by decide, show (10 : Nat) ≠ 1 by decide,
                  show (10 : Nat) ≠ 2 by decide, show (10 : Nat) ≠ 3 by decide, ↓reduceIte] at houtLast
                obtain ⟨hpcL, hhbL, hrelA, _⟩ := houtLast
                have hhspec := href.callHostRefines after b h eLast hrelA trivial hworldL hpcL hhbL
                have hrfS := runFrame_of_hostSingleStep runChild hwithinL hrelLast.running hrelLast.memAligned
                cases hstepL : EthLib.Execution.Evm.step .fusaka eLast with
                | error err =>
                  rw [hstepL] at hhspec
                  rw [ethLibHostSingleStep_error runChild hwithinL hstepL] at hrfS
                  by_cases hab : err.aborts
                  · simp only [hab, ↓reduceIte] at hhspec hrfS
                    rw [hrfS]
                    exact ⟨.aborted, .frameHostHalt hsteps hhspec, trivial⟩
                  · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
                    simp only [habf, Bool.false_eq_true, ↓reduceIte] at hhspec hrfS
                    simp only [exceptionalHalt, Bool.false_eq_true, ↓reduceIte] at hrfS
                    obtain ⟨out, hhh, houtRef⟩ := hhspec
                    rw [hrfS]
                    exact ⟨out, .frameHostHalt hsteps hhh, houtRef⟩
                | ok res =>
                  cases res with
                  | next e' =>
                    rw [hstepL] at hhspec
                    rw [ethLibHostSingleStep_next runChild hwithinL hstepL] at hrfS
                    by_cases hr' : e'.running = true
                    · simp only [hr', ↓reduceIte] at hhspec hrfS
                      obtain ⟨st', b', h', hhc, _, hrel', hworld'⟩ := hhspec
                      obtain ⟨hwithin', hdec', _, hrf'⟩ := hrfS
                      rw [hrf']
                      obtain ⟨out, hexec, houtRef⟩ := ih_m (0xFFFFFF - b'.memCap) st' b' h' e'
                        hrel' hworld' hwithin' (by omega) (Nat.le_refl _)
                      exact ⟨out, .frameHostCont hsteps hhc hexec, houtRef⟩
                    · have hrf0 : e'.running = false := Bool.eq_false_iff.mpr hr'
                      simp only [hrf0, Bool.false_eq_true, ↓reduceIte] at hhspec hrfS
                      obtain ⟨out, hhh, houtRef⟩ := hhspec
                      rw [hrfS]
                      exact ⟨out, .frameHostHalt hsteps hhh, houtRef⟩
                  | child caller childMsg resume =>
                    rw [hstepL] at hhspec
                    rw [ethLibHostSingleStep_child runChild hwithinL hrelLast.running hstepL] at hrfS
                    obtain ⟨cMsg, cW, resumeConc, hhcall, hcMsgRel, hcWRel, hresSpec⟩ := hhspec
                    have hlt : childMsg.gas < bound :=
                      Nat.lt_of_lt_of_le (EthLib.Execution.Evm.step_decreases .fusaka hrelLast.running hstepL).1 hwithinL
                    obtain ⟨cOut, hcExec, hcRef⟩ := hchild caller childMsg hlt cMsg cW hcMsgRel hcWRel
                    have hspec := hresSpec cOut (Subtype.val <$> runChild caller childMsg hlt) hcRef
                    cases hrc : runChild caller childMsg hlt with
                    | error err =>
                      rw [hrc] at hrfS hspec
                      simp only [Functor.map, Except.map] at hspec
                      rw [hrfS]
                      exact ⟨.aborted, .frameChildHalt hsteps hhcall hcExec hspec, trivial⟩
                    | ok ch =>
                      rcases ch with ⟨child, hused⟩
                      rw [hrc] at hrfS hspec
                      simp only [Functor.map, Except.map] at hspec
                      dsimp only at hrfS
                      cases hres : resume child with
                      | error err =>
                        rw [hres] at hrfS hspec
                        by_cases hab : err.aborts
                        · simp only [hab, ↓reduceIte] at hrfS hspec
                          rw [hrfS]
                          exact ⟨.aborted, .frameChildHalt hsteps hhcall hcExec hspec, trivial⟩
                        · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
                          simp only [habf, Bool.false_eq_true, ↓reduceIte] at hrfS hspec
                          simp only [exceptionalHalt, Bool.false_eq_true, ↓reduceIte] at hrfS
                          obtain ⟨out, hrh, houtRef⟩ := hspec
                          rw [hrfS]
                          exact ⟨out, .frameChildHalt hsteps hhcall hcExec hrh, houtRef⟩
                      | ok e' =>
                        rw [hres] at hrfS hspec
                        by_cases hr' : e'.running = true
                        · simp only [hr', ↓reduceIte] at hrfS hspec
                          obtain ⟨st', b', h', hrc', _, hrel', hworld'⟩ := hspec
                          obtain ⟨hwithin', hdec', _, hrf'⟩ := hrfS
                          rw [hrf']
                          obtain ⟨out, hexec, houtRef⟩ := ih_m (0xFFFFFF - b'.memCap) st' b' h' e'
                            hrel' hworld' hwithin' (by omega) (Nat.le_refl _)
                          exact ⟨out, .frameChildCont hsteps hhcall hcExec hrc' hexec, houtRef⟩
                        · have hrf0 : e'.running = false := Bool.eq_false_iff.mpr hr'
                          simp only [hrf0, Bool.false_eq_true, ↓reduceIte] at hrfS hspec
                          obtain ⟨out, hrh, houtRef⟩ := hspec
                          rw [hrfS]
                          exact ⟨out, .frameChildHalt hsteps hhcall hcExec hrh, houtRef⟩
              · by_cases hs11 : status = statusMemCapExceeded
                · subst hs11
                  simp only [StepOutcomeRel, statusMemCapExceeded, statusRunning, statusStop, statusRet,
                    statusRevert, statusHostOp, show (11 : Nat) ≠ 0 by decide, show (11 : Nat) ≠ 1 by decide,
                    show (11 : Nat) ≠ 2 by decide, show (11 : Nat) ≠ 3 by decide,
                    show (11 : Nat) ≠ 10 by decide, ↓reduceIte] at houtLast
                  obtain ⟨hmgL, hrelA, _⟩ := houtLast
                  have hgspec := hgrow after b eLast hrelA hmgL
                  cases hmg : sys.memGrow after b with
                  | grown st' b' =>
                    rw [hmg] at hgspec
                    obtain ⟨hcap_lt, hrel'⟩ := hgspec
                    have hcap_lim := hrel'.memCapLimit
                    obtain ⟨out, hexec, houtRef⟩ := ih_k st' b' h eLast hrel' hworldL hwithinL
                      (by omega) (by omega)
                    exact ⟨out, .frameMemGrowCont hsteps hmg hexec, houtRef⟩
                  | outOfGas =>
                    rw [hmg] at hgspec
                    have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hgspec
                    simp only [EvmError.aborts, Bool.false_eq_true, ↓reduceIte] at hrfE
                    rw [hrfE]
                    exact ⟨.exceptional h, .frameMemGrowOog hsteps hmg,
                      rfl, ⟨.outOfGas, rfl, by decide⟩, rfl, rfl,
                      href.frameWorldLocal h eLast (exceptionalHalt eLast .outOfGas) hworldL ⟨rfl, rfl, rfl⟩⟩
                · simp only [StepOutcomeRel, hstat_ne, hs1, hs2, hs3, hs10, hs11, ↓reduceIte] at houtLast
                  obtain ⟨⟨err, hstepE, hnab, hmatch⟩, hgas0⟩ := houtLast
                  have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hstepE
                  have hnab_f : err.aborts = false := Bool.eq_false_iff.mpr hnab
                  simp only [hnab_f, Bool.false_eq_true, ↓reduceIte] at hrfE
                  rw [hrfE]
                  exact ⟨.exceptional h,
                    .frameExceptional hstat_ne hs1 hs2 hs3 hs10 hs11 hsteps hgas0,
                    rfl, ⟨err, rfl, exceptionalStatusMatches_ne_revert hmatch⟩, rfl, rfl,
                    href.frameWorldLocal h eLast (exceptionalHalt eLast err) hworldL ⟨rfl, rfl, rfl⟩⟩
  exact hmain (EthLib.Execution.Evm.measure e) (0xFFFFFF - b.memCap) st b h e
    hrel hworld hwithin (Nat.le_refl _) (Nat.le_refl _)

private theorem treeFrame_refines_mainnet {M W H : Type} {bound : Nat}
    {MsgRel : M → Message .fusaka → Prop}
    {WorldStateRel : W → TransactionState → Substate → Prop}
    {FrameWorldRel : H → Evm .fusaka Nat → Prop}
    {sys : ConcreteMessageSystem M W H}
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun c => c = maxAlignedMemCap) sys)
    (hgrow_fixed : sys.memGrow = fixedCapOogMemGrower)
    (runChild : MessageRunner .fusaka Nat bound)
    (hchild : ∀ (caller : Evm .fusaka Nat) (childMsg : Message .fusaka) (hlt : childMsg.gas < bound)
      (cMsg : M) (cW : W),
      MsgRel cMsg childMsg →
      WorldStateRel cW caller.state caller.substate.child →
      ∃ cOut,
        ConcreteExec sys (.msg childMsg.target.isNone) (cMsg, cW) cOut ∧
        MsgOutcomeRefinesEthLib WorldStateRel cOut (Subtype.val <$> runChild caller childMsg hlt))
    (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
    (hrel : FrameRel st b e 4096) (hcap : b.memCap = maxAlignedMemCap)
    (hbudget : e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas)
    (hworld : FrameWorldRel h e) (hwithin : GasMeter.gasHeld e.gas ≤ bound) :
    ∃ out,
      GuillotineTreeFrameExec sys st b h out ∧
      OutcomeRefinesEthLib FrameWorldRel out (ethRunFrame runChild e hwithin) := by
  have hmain : ∀ (m : Nat) (st : State) (b : FrameBuffers) (h : H) (e : Evm .fusaka Nat)
      (hrel : FrameRel st b e 4096) (hcap : b.memCap = maxAlignedMemCap)
      (hbudget : e.gas + memoryGasCost e.memory.size ≤ mainnetMaxGas)
      (hworld : FrameWorldRel h e) (hwithin : GasMeter.gasHeld e.gas ≤ bound),
      EthLib.Execution.Evm.measure e ≤ m →
      ∃ out,
        GuillotineTreeFrameExec sys st b h out ∧
        OutcomeRefinesEthLib FrameWorldRel out (ethRunFrame runChild e hwithin) := by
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
      have hworldL : FrameWorldRel h eLast := href.frameWorldLocal h e eLast hworld hhfL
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
        exact ⟨.returned e'.gas .empty h, .frameStop hsteps hgas',
          hrun', herr', rfl, hout'.symm, href.frameWorldLocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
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
          exact ⟨.returned e'.gas e'.output h, .frameRet hsteps hgas' hoff' hsz' hslice',
            hrun', herr', rfl, rfl, href.frameWorldLocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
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
            exact ⟨.reverted e'.gas e'.output h, .frameRevert hsteps hgas' hoff' hsz' hslice',
              hrun', herr', rfl, rfl, href.frameWorldLocal h eLast e' hworldL (inKernel_step_preserves_hostFields hnhL hstep')⟩
          · by_cases hs10 : status = statusHostOp
            · subst hs10
              simp only [StepOutcomeRel, statusHostOp, statusRunning, statusStop, statusRet, statusRevert,
                show (10 : Nat) ≠ 0 by decide, show (10 : Nat) ≠ 1 by decide,
                show (10 : Nat) ≠ 2 by decide, show (10 : Nat) ≠ 3 by decide, ↓reduceIte] at houtLast
              obtain ⟨hpcL, hhbL, hrelA, _⟩ := houtLast
              have hhspec := href.callHostRefines after b h eLast hrelA hcap hworldL hpcL hhbL
              have hrfS := runFrame_of_hostSingleStep runChild hwithinL hrelLast.running hrelLast.memAligned
              cases hstepL : EthLib.Execution.Evm.step .fusaka eLast with
              | error err =>
                rw [hstepL] at hhspec
                rw [ethLibHostSingleStep_error runChild hwithinL hstepL] at hrfS
                by_cases hab : err.aborts
                · simp only [hab, ↓reduceIte] at hhspec hrfS
                  rw [hrfS]
                  exact ⟨.aborted, .frameHostHalt hsteps hhspec, trivial⟩
                · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
                  simp only [habf, Bool.false_eq_true, ↓reduceIte] at hhspec hrfS
                  simp only [exceptionalHalt, Bool.false_eq_true, ↓reduceIte] at hrfS
                  obtain ⟨out, hhh, houtRef⟩ := hhspec
                  rw [hrfS]
                  exact ⟨out, .frameHostHalt hsteps hhh, houtRef⟩
              | ok res =>
                cases res with
                | next e' =>
                  rw [hstepL] at hhspec
                  rw [ethLibHostSingleStep_next runChild hwithinL hstepL] at hrfS
                  by_cases hr' : e'.running = true
                  · simp only [hr', ↓reduceIte] at hhspec hrfS
                    obtain ⟨st', b', h', hhc, hcap', hrel', hworld'⟩ := hhspec
                    obtain ⟨hwithin', hdec', hbud', hrf'⟩ := hrfS
                    rw [hrf']
                    obtain ⟨out, hexec, houtRef⟩ := ih st' b' h' e' hrel' hcap'
                      (Nat.le_trans hbud'.budgetLe hbudgetL) hworld' hwithin' (by omega)
                    exact ⟨out, .frameHostCont hsteps hhc hexec, houtRef⟩
                  · have hrf0 : e'.running = false := Bool.eq_false_iff.mpr hr'
                    simp only [hrf0, Bool.false_eq_true, ↓reduceIte] at hhspec hrfS
                    obtain ⟨out, hhh, houtRef⟩ := hhspec
                    rw [hrfS]
                    exact ⟨out, .frameHostHalt hsteps hhh, houtRef⟩
                | child caller childMsg resume =>
                  rw [hstepL] at hhspec
                  rw [ethLibHostSingleStep_child runChild hwithinL hrelLast.running hstepL] at hrfS
                  obtain ⟨cMsg, cW, resumeConc, hhcall, hcMsgRel, hcWRel, hresSpec⟩ := hhspec
                  have hlt : childMsg.gas < bound :=
                    Nat.lt_of_lt_of_le (EthLib.Execution.Evm.step_decreases .fusaka hrelLast.running hstepL).1 hwithinL
                  obtain ⟨cOut, hcExec, hcRef⟩ := hchild caller childMsg hlt cMsg cW hcMsgRel hcWRel
                  have hspec := hresSpec cOut (Subtype.val <$> runChild caller childMsg hlt) hcRef
                  cases hrc : runChild caller childMsg hlt with
                  | error err =>
                    rw [hrc] at hrfS hspec
                    simp only [Functor.map, Except.map] at hspec
                    rw [hrfS]
                    exact ⟨.aborted, .frameChildHalt hsteps hhcall hcExec hspec, trivial⟩
                  | ok ch =>
                    rcases ch with ⟨child, hused⟩
                    rw [hrc] at hrfS hspec
                    simp only [Functor.map, Except.map] at hspec
                    dsimp only at hrfS
                    cases hres : resume child with
                    | error err =>
                      rw [hres] at hrfS hspec
                      by_cases hab : err.aborts
                      · simp only [hab, ↓reduceIte] at hrfS hspec
                        rw [hrfS]
                        exact ⟨.aborted, .frameChildHalt hsteps hhcall hcExec hspec, trivial⟩
                      · have habf : err.aborts = false := Bool.eq_false_iff.mpr hab
                        simp only [habf, Bool.false_eq_true, ↓reduceIte] at hrfS hspec
                        simp only [exceptionalHalt, Bool.false_eq_true, ↓reduceIte] at hrfS
                        obtain ⟨out, hrh, houtRef⟩ := hspec
                        rw [hrfS]
                        exact ⟨out, .frameChildHalt hsteps hhcall hcExec hrh, houtRef⟩
                    | ok e' =>
                      rw [hres] at hrfS hspec
                      by_cases hr' : e'.running = true
                      · simp only [hr', ↓reduceIte] at hrfS hspec
                        obtain ⟨st', b', h', hrc', hcap', hrel', hworld'⟩ := hspec
                        obtain ⟨hwithin', hdec', hbud', hrf'⟩ := hrfS
                        rw [hrf']
                        obtain ⟨out, hexec, houtRef⟩ := ih st' b' h' e' hrel' hcap'
                          (Nat.le_trans hbud'.budgetLe hbudgetL) hworld' hwithin' (by omega)
                        exact ⟨out, .frameChildCont hsteps hhcall hcExec hrc' hexec, houtRef⟩
                      · have hrf0 : e'.running = false := Bool.eq_false_iff.mpr hr'
                        simp only [hrf0, Bool.false_eq_true, ↓reduceIte] at hrfS hspec
                        obtain ⟨out, hrh, houtRef⟩ := hspec
                        rw [hrfS]
                        exact ⟨out, .frameChildHalt hsteps hhcall hcExec hrh, houtRef⟩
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
                have hmg : sys.memGrow after b = .outOfGas := by rw [hgrow_fixed]; rfl
                exact ⟨.exceptional h, .frameMemGrowOog hsteps hmg,
                  rfl, ⟨.outOfGas, rfl, by decide⟩, rfl, rfl,
                  href.frameWorldLocal h eLast (exceptionalHalt eLast .outOfGas) hworldL ⟨rfl, rfl, rfl⟩⟩
              · simp only [StepOutcomeRel, hstat_ne, hs1, hs2, hs3, hs10, hs11, ↓reduceIte] at houtLast
                obtain ⟨⟨err, hstepE, hnab, hmatch⟩, hgas0⟩ := houtLast
                have hrfE := runFrame_step_error runChild hwithinL hrelLast.running hstepE
                have hnab_f : err.aborts = false := Bool.eq_false_iff.mpr hnab
                simp only [hnab_f, Bool.false_eq_true, ↓reduceIte] at hrfE
                rw [hrfE]
                exact ⟨.exceptional h,
                  .frameExceptional hstat_ne hs1 hs2 hs3 hs10 hs11 hsteps hgas0,
                  rfl, ⟨err, rfl, exceptionalStatusMatches_ne_revert hmatch⟩, rfl, rfl,
                  href.frameWorldLocal h eLast (exceptionalHalt eLast err) hworldL ⟨rfl, rfl, rfl⟩⟩
  exact hmain (EthLib.Execution.Evm.measure e) st b h e hrel hcap hbudget hworld hwithin (Nat.le_refl _)

/-! ## 8. Main Multi-Frame Theorems: `processMessage` & `processCreateMessage` (General) -/

private theorem mutual_process_refines_general {M W H : Type}
    {MsgRel : M → Message .fusaka → Prop}
    {WorldStateRel : W → TransactionState → Substate → Prop}
    {FrameWorldRel : H → Evm .fusaka Nat → Prop}
    {sys : ConcreteMessageSystem M W H}
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun _ => True) sys)
    (hgrow : MemGrowRefinesEthLib sys.memGrow) :
    ∀ (rank : Nat),
      (∀ (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate),
        2 * m.gas ≤ rank →
        MsgRel msg m →
        WorldStateRel w state substate →
        ∃ out,
          GuillotineMessageExec sys msg w out ∧
          MsgOutcomeRefinesEthLib WorldStateRel out
            (Subtype.val <$> processMessage .fusaka m state substate)) ∧
      (∀ (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate),
        2 * m.gas + 1 ≤ rank →
        MsgRel msg m →
        WorldStateRel w state substate →
        ∃ out,
          GuillotineCreateExec sys msg w out ∧
          MsgOutcomeRefinesEthLib WorldStateRel out
            (Subtype.val <$> processCreateMessage .fusaka m state substate)) := by
  intro rank
  induction rank with
  | zero =>
    constructor
    · intro msg w m state substate hrank hmsgRel hwRel
      have hgas0 : m.gas = 0 := by omega
      rw [processMessage_unfold]
      have hinit := href.initMessageRefines msg w m state substate hmsgRel hwRel
      cases hprep : ethPrepareMessage m state substate with
      | error err =>
        rw [hprep] at hinit
        exact ⟨.aborted, .msgAbort hinit, trivial⟩
      | ok pair =>
        rcases pair with ⟨state2, substate2⟩
        rw [hprep] at hinit
        dsimp only at hinit ⊢
        cases hpc : precompileAddress .fusaka m with
        | some addr =>
          rw [hpc] at hinit
          obtain ⟨out, himm, houtRef⟩ := hinit
          exact ⟨out, .msgImmediate himm, houtRef⟩
        | none =>
          rw [hpc] at hinit
          obtain ⟨st, b, h, hrc, _, hrel0, hworld0⟩ := hinit
          obtain ⟨frameOut, hfExec, hfRef⟩ :=
            treeFrame_refines_general (bound := m.gas) href hgrow
              (fun caller child _ =>
                match child.target with
                | some _ => processMessage (Meter := Nat) .fusaka child caller.state caller.substate.child
                | none => processCreateMessage (Meter := Nat) .fusaka child caller.state caller.substate.child)
              (fun _ childMsg hlt _ _ _ _ => by omega)
              st b h (startFrame m state2 substate2 m.gas) hrel0 hworld0 (Nat.le_refl _)
          exact ⟨sys.rollbackMessage w frameOut, .msgRunCode hrc hfExec,
            href.rollbackRefines w state substate frameOut _ hwRel hfRef⟩
    · intro _ _ m _ _ hrank _ _
      omega
  | succ rank ih =>
    constructor
    · intro msg w m state substate hrank hmsgRel hwRel
      rw [processMessage_unfold]
      have hinit := href.initMessageRefines msg w m state substate hmsgRel hwRel
      cases hprep : ethPrepareMessage m state substate with
      | error err =>
        rw [hprep] at hinit
        exact ⟨.aborted, .msgAbort hinit, trivial⟩
      | ok pair =>
        rcases pair with ⟨state2, substate2⟩
        rw [hprep] at hinit
        dsimp only at hinit ⊢
        cases hpc : precompileAddress .fusaka m with
        | some addr =>
          rw [hpc] at hinit
          obtain ⟨out, himm, houtRef⟩ := hinit
          exact ⟨out, .msgImmediate himm, houtRef⟩
        | none =>
          rw [hpc] at hinit
          obtain ⟨st, b, h, hrc, _, hrel0, hworld0⟩ := hinit
          obtain ⟨frameOut, hfExec, hfRef⟩ :=
            treeFrame_refines_general (bound := m.gas) href hgrow
              (fun caller child _ =>
                match child.target with
                | some _ => processMessage (Meter := Nat) .fusaka child caller.state caller.substate.child
                | none => processCreateMessage (Meter := Nat) .fusaka child caller.state caller.substate.child)
              (fun caller childMsg hlt cMsg cW hcMsgRel hcWRel => by
                cases ht : childMsg.target with
                | some _ =>
                  simp only [Option.isNone_some]
                  exact ih.1 cMsg cW childMsg caller.state caller.substate.child
                    (by omega) hcMsgRel hcWRel
                | none =>
                  simp only [Option.isNone_none]
                  exact ih.2 cMsg cW childMsg caller.state caller.substate.child
                    (by omega) hcMsgRel hcWRel)
              st b h (startFrame m state2 substate2 m.gas) hrel0 hworld0 (Nat.le_refl _)
          exact ⟨sys.rollbackMessage w frameOut, .msgRunCode hrc hfExec,
            href.rollbackRefines w state substate frameOut _ hwRel hfRef⟩
    · intro msg w m state substate hrank hmsgRel hwRel
      rw [processCreateMessage_unfold]
      have hprepSpec := href.prepareCreateRefines msg w m state substate hmsgRel hwRel
      cases hprep : prepareCreation .fusaka state m.currentTarget with
      | error err =>
        rw [hprep] at hprepSpec
        exact ⟨.aborted, .createPrepareAbort hprepSpec, trivial⟩
      | ok prepared =>
        rw [hprep] at hprepSpec
        dsimp only
        obtain ⟨prepW, hpcConc, hprepWRel⟩ := hprepSpec
        obtain ⟨midOut, hmExec, hmRef⟩ :=
          ih.1 msg prepW m prepared substate (by omega) hmsgRel hprepWRel
        cases hpm : Subtype.val <$> processMessage (Meter := Nat) .fusaka m prepared substate with
        | error err =>
          rw [hpm] at hmRef
          cases midOut with
          | aborted => exact ⟨.aborted, .createInitAbort hpcConc hmExec, trivial⟩
          | returned _ _ _ | reverted _ _ _ | exceptional _ => exact False.elim hmRef
        | ok evm =>
          rw [hpm] at hmRef
          dsimp only
          have hne := msgOutcomeRefines_ne_aborted hmRef
          have hdepSpec := href.depositCodeRefines w state substate midOut evm hwRel hmRef
          cases hdep : depositCode .fusaka state evm with
          | error err =>
            rw [hdep] at hdepSpec
            exact ⟨.aborted, .createDepositAbort hpcConc hmExec hne hdepSpec, trivial⟩
          | ok after =>
            rw [hdep] at hdepSpec
            obtain ⟨finalOut, hdepConc, hfinalRef⟩ := hdepSpec
            exact ⟨finalOut, .createDepositOk hpcConc hmExec hne hdepConc, hfinalRef⟩

/-- **Multi-Frame Message-Call Refinement (`EthLib.Execution.Evm.processMessage .fusaka`)**:
    Composing Guillotine's actual Zean-lifted Zig 0.17.1 `fn_evm_run` with any concrete
    multi-frame host system satisfying the local single-step contract `MessageSystemRefinesEthLib`
    and `MemGrowRefinesEthLib` terminates and produces the exact outcome of canonical
    `EthLib.Execution.Evm.processMessage .fusaka` across arbitrary nested calls and creations. -/
theorem guillotine_processMessage_refines_ethlib {M W H : Type}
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
  (mutual_process_refines_general href hgrow (2 * m.gas)).1
    msg w m state substate (Nat.le_refl _) hmsgRel hwRel

/-- Universal safety corollary for `processMessage` (general dynamic-buffer version). -/
theorem guillotine_processMessage_sound {M W H : Type}
    (MsgRel : M → Message .fusaka → Prop)
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (FrameWorldRel : H → Evm .fusaka Nat → Prop)
    (sys : ConcreteMessageSystem M W H)
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun _ => True) sys)
    (hgrow : MemGrowRefinesEthLib sys.memGrow)
    (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate)
    (hmsgRel : MsgRel msg m) (hwRel : WorldStateRel w state substate) :
    ∀ out,
      GuillotineMessageExec sys msg w out →
      MsgOutcomeRefinesEthLib WorldStateRel out
        (Subtype.val <$> EthLib.Execution.Evm.processMessage .fusaka m state substate) := by
  intro out hexec
  obtain ⟨out0, hexec0, href0⟩ :=
    guillotine_processMessage_refines_ethlib MsgRel WorldStateRel FrameWorldRel sys
      href hgrow msg w m state substate hmsgRel hwRel
  rw [guillotineMessageExec_deterministic hexec hexec0]
  exact href0

/-- **Multi-Frame Contract-Creation Refinement (`EthLib.Execution.Evm.processCreateMessage .fusaka`)**:
    Matches canonical `EthLib.Execution.Evm.processCreateMessage .fusaka` (including
    `prepareCreation`, arbitrary nested initcode execution, and `depositCode` EIP-2/170/3541). -/
theorem guillotine_processCreateMessage_refines_ethlib {M W H : Type}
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
  (mutual_process_refines_general href hgrow (2 * m.gas + 1)).2
    msg w m state substate (Nat.le_refl _) hmsgRel hwRel

/-- Universal safety corollary for `processCreateMessage` (general dynamic-buffer version). -/
theorem guillotine_processCreateMessage_sound {M W H : Type}
    (MsgRel : M → Message .fusaka → Prop)
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (FrameWorldRel : H → Evm .fusaka Nat → Prop)
    (sys : ConcreteMessageSystem M W H)
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun _ => True) sys)
    (hgrow : MemGrowRefinesEthLib sys.memGrow)
    (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate)
    (hmsgRel : MsgRel msg m) (hwRel : WorldStateRel w state substate) :
    ∀ out,
      GuillotineCreateExec sys msg w out →
      MsgOutcomeRefinesEthLib WorldStateRel out
        (Subtype.val <$> EthLib.Execution.Evm.processCreateMessage .fusaka m state substate) := by
  intro out hexec
  obtain ⟨out0, hexec0, href0⟩ :=
    guillotine_processCreateMessage_refines_ethlib MsgRel WorldStateRel FrameWorldRel sys
      href hgrow msg w m state substate hmsgRel hwRel
  rw [guillotineCreateExec_deterministic hexec hexec0]
  exact href0

/-! ## 9. Main Multi-Frame Theorems: Mainnet Fixed-16 MiB (Zero `MemGrowRefinesEthLib`!) -/

private theorem startFrame_memoryGasCost_zero (m : Message .fusaka) (state : TransactionState)
    (substate : Substate) :
    memoryGasCost (startFrame m state substate m.gas).memory.size = 0 := by
  simp only [startFrame, ByteArray.size_empty]
  decide

private theorem mutual_process_refines_mainnet {M W H : Type}
    {MsgRel : M → Message .fusaka → Prop}
    {WorldStateRel : W → TransactionState → Substate → Prop}
    {FrameWorldRel : H → Evm .fusaka Nat → Prop}
    {sys : ConcreteMessageSystem M W H}
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun c => c = maxAlignedMemCap) sys)
    (hgrow_fixed : sys.memGrow = fixedCapOogMemGrower) :
    ∀ (rank : Nat),
      (∀ (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate),
        2 * m.gas ≤ rank →
        m.gas ≤ mainnetMaxGas →
        MsgRel msg m →
        WorldStateRel w state substate →
        ∃ out,
          GuillotineMessageExec sys msg w out ∧
          MsgOutcomeRefinesEthLib WorldStateRel out
            (Subtype.val <$> processMessage (Meter := Nat) .fusaka m state substate)) ∧
      (∀ (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate),
        2 * m.gas + 1 ≤ rank →
        m.gas ≤ mainnetMaxGas →
        MsgRel msg m →
        WorldStateRel w state substate →
        ∃ out,
          GuillotineCreateExec sys msg w out ∧
          MsgOutcomeRefinesEthLib WorldStateRel out
            (Subtype.val <$> processCreateMessage (Meter := Nat) .fusaka m state substate)) := by
  intro rank
  induction rank with
  | zero =>
    constructor
    · intro msg w m state substate hrank hgasMax hmsgRel hwRel
      have hgas0 : m.gas = 0 := by omega
      rw [processMessage_unfold]
      have hinit := href.initMessageRefines msg w m state substate hmsgRel hwRel
      cases hprep : ethPrepareMessage m state substate with
      | error err =>
        rw [hprep] at hinit
        exact ⟨.aborted, .msgAbort hinit, trivial⟩
      | ok pair =>
        rcases pair with ⟨state2, substate2⟩
        rw [hprep] at hinit
        dsimp only at hinit ⊢
        cases hpc : precompileAddress .fusaka m with
        | some addr =>
          rw [hpc] at hinit
          obtain ⟨out, himm, houtRef⟩ := hinit
          exact ⟨out, .msgImmediate himm, houtRef⟩
        | none =>
          rw [hpc] at hinit
          obtain ⟨st, b, h, hrc, hcap0, hrel0, hworld0⟩ := hinit
          have hbud0 : (startFrame m state2 substate2 m.gas).gas +
              memoryGasCost (startFrame m state2 substate2 m.gas).memory.size ≤ mainnetMaxGas := by
            rw [startFrame_memoryGasCost_zero]; simpa [startFrame] using hgasMax
          obtain ⟨frameOut, hfExec, hfRef⟩ :=
            treeFrame_refines_mainnet (bound := m.gas) href hgrow_fixed
              (fun caller child _ =>
                match child.target with
                | some _ => processMessage (Meter := Nat) .fusaka child caller.state caller.substate.child
                | none => processCreateMessage (Meter := Nat) .fusaka child caller.state caller.substate.child)
              (fun _ childMsg hlt _ _ _ _ => by omega)
              st b h (startFrame m state2 substate2 m.gas) hrel0 hcap0 hbud0 hworld0 (Nat.le_refl _)
          exact ⟨sys.rollbackMessage w frameOut, .msgRunCode hrc hfExec,
            href.rollbackRefines w state substate frameOut _ hwRel hfRef⟩
    · intro _ _ m _ _ hrank _ _ _
      omega
  | succ rank ih =>
    constructor
    · intro msg w m state substate hrank hgasMax hmsgRel hwRel
      rw [processMessage_unfold]
      have hinit := href.initMessageRefines msg w m state substate hmsgRel hwRel
      cases hprep : ethPrepareMessage m state substate with
      | error err =>
        rw [hprep] at hinit
        exact ⟨.aborted, .msgAbort hinit, trivial⟩
      | ok pair =>
        rcases pair with ⟨state2, substate2⟩
        rw [hprep] at hinit
        dsimp only at hinit ⊢
        cases hpc : precompileAddress .fusaka m with
        | some addr =>
          rw [hpc] at hinit
          obtain ⟨out, himm, houtRef⟩ := hinit
          exact ⟨out, .msgImmediate himm, houtRef⟩
        | none =>
          rw [hpc] at hinit
          obtain ⟨st, b, h, hrc, hcap0, hrel0, hworld0⟩ := hinit
          have hbud0 : (startFrame m state2 substate2 m.gas).gas +
              memoryGasCost (startFrame m state2 substate2 m.gas).memory.size ≤ mainnetMaxGas := by
            rw [startFrame_memoryGasCost_zero]; simpa [startFrame] using hgasMax
          obtain ⟨frameOut, hfExec, hfRef⟩ :=
            treeFrame_refines_mainnet (bound := m.gas) href hgrow_fixed
              (fun caller child _ =>
                match child.target with
                | some _ => processMessage (Meter := Nat) .fusaka child caller.state caller.substate.child
                | none => processCreateMessage (Meter := Nat) .fusaka child caller.state caller.substate.child)
              (fun caller childMsg hlt cMsg cW hcMsgRel hcWRel => by
                have hcMax : childMsg.gas ≤ mainnetMaxGas := by omega
                cases ht : childMsg.target with
                | some _ =>
                  simp only [Option.isNone_some]
                  exact ih.1 cMsg cW childMsg caller.state caller.substate.child
                    (by omega) hcMax hcMsgRel hcWRel
                | none =>
                  simp only [Option.isNone_none]
                  exact ih.2 cMsg cW childMsg caller.state caller.substate.child
                    (by omega) hcMax hcMsgRel hcWRel)
              st b h (startFrame m state2 substate2 m.gas) hrel0 hcap0 hbud0 hworld0 (Nat.le_refl _)
          exact ⟨sys.rollbackMessage w frameOut, .msgRunCode hrc hfExec,
            href.rollbackRefines w state substate frameOut _ hwRel hfRef⟩
    · intro msg w m state substate hrank hgasMax hmsgRel hwRel
      rw [processCreateMessage_unfold]
      have hprepSpec := href.prepareCreateRefines msg w m state substate hmsgRel hwRel
      cases hprep : prepareCreation .fusaka state m.currentTarget with
      | error err =>
        rw [hprep] at hprepSpec
        exact ⟨.aborted, .createPrepareAbort hprepSpec, trivial⟩
      | ok prepared =>
        rw [hprep] at hprepSpec
        dsimp only
        obtain ⟨prepW, hpcConc, hprepWRel⟩ := hprepSpec
        obtain ⟨midOut, hmExec, hmRef⟩ :=
          ih.1 msg prepW m prepared substate (by omega) hgasMax hmsgRel hprepWRel
        cases hpm : Subtype.val <$> processMessage (Meter := Nat) .fusaka m prepared substate with
        | error err =>
          rw [hpm] at hmRef
          cases midOut with
          | aborted => exact ⟨.aborted, .createInitAbort hpcConc hmExec, trivial⟩
          | returned _ _ _ | reverted _ _ _ | exceptional _ => exact False.elim hmRef
        | ok evm =>
          rw [hpm] at hmRef
          dsimp only
          have hne := msgOutcomeRefines_ne_aborted hmRef
          have hdepSpec := href.depositCodeRefines w state substate midOut evm hwRel hmRef
          cases hdep : depositCode .fusaka state evm with
          | error err =>
            rw [hdep] at hdepSpec
            exact ⟨.aborted, .createDepositAbort hpcConc hmExec hne hdepSpec, trivial⟩
          | ok after =>
            rw [hdep] at hdepSpec
            obtain ⟨finalOut, hdepConc, hfinalRef⟩ := hdepSpec
            exact ⟨finalOut, .createDepositOk hpcConc hmExec hne hdepConc, hfinalRef⟩

/-- **Mainnet Fixed-16 MiB Multi-Frame Message-Call Refinement**:
    For ANY message with `m.gas ≤ mainnetMaxGas` (`538_443_775`, ~15× mainnet's block
    gas limit), running every frame in a fixed 16 MiB (`maxAlignedMemCap`) buffer with
    `fixedCapOogMemGrower` (ZERO dynamic memory-growth assumption at ANY call depth!)
    terminates and matches canonical `EthLib.Execution.Evm.processMessage .fusaka`
    across the entire nested call/create tree. -/
theorem guillotine_processMessage_mainnet_refines_ethlib {M W H : Type}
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
  (mutual_process_refines_mainnet href hgrow_fixed (2 * m.gas)).1
    msg w m state substate (Nat.le_refl _) hgasMax hmsgRel hwRel

/-- Universal safety corollary for mainnet fixed-16 MiB `processMessage`. -/
theorem guillotine_processMessage_mainnet_sound {M W H : Type}
    (MsgRel : M → Message .fusaka → Prop)
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (FrameWorldRel : H → Evm .fusaka Nat → Prop)
    (sys : ConcreteMessageSystem M W H)
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun c => c = maxAlignedMemCap) sys)
    (hgrow_fixed : sys.memGrow = fixedCapOogMemGrower)
    (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate)
    (hgasMax : m.gas ≤ mainnetMaxGas)
    (hmsgRel : MsgRel msg m) (hwRel : WorldStateRel w state substate) :
    ∀ out,
      GuillotineMessageExec sys msg w out →
      MsgOutcomeRefinesEthLib WorldStateRel out
        (Subtype.val <$> EthLib.Execution.Evm.processMessage .fusaka m state substate) := by
  intro out hexec
  obtain ⟨out0, hexec0, href0⟩ :=
    guillotine_processMessage_mainnet_refines_ethlib MsgRel WorldStateRel FrameWorldRel sys
      href hgrow_fixed msg w m state substate hgasMax hmsgRel hwRel
  rw [guillotineMessageExec_deterministic hexec hexec0]
  exact href0

/-- **Mainnet Fixed-16 MiB Multi-Frame Contract-Creation Refinement**:
    Zero dynamic buffer reallocation assumption across the entire initcode + nested
    call/create tree for any creation with `m.gas ≤ mainnetMaxGas`. -/
theorem guillotine_processCreateMessage_mainnet_refines_ethlib {M W H : Type}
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
  (mutual_process_refines_mainnet href hgrow_fixed (2 * m.gas + 1)).2
    msg w m state substate (Nat.le_refl _) hgasMax hmsgRel hwRel

/-- Universal safety corollary for mainnet fixed-16 MiB `processCreateMessage`. -/
theorem guillotine_processCreateMessage_mainnet_sound {M W H : Type}
    (MsgRel : M → Message .fusaka → Prop)
    (WorldStateRel : W → TransactionState → Substate → Prop)
    (FrameWorldRel : H → Evm .fusaka Nat → Prop)
    (sys : ConcreteMessageSystem M W H)
    (href : MessageSystemRefinesEthLib MsgRel WorldStateRel FrameWorldRel (fun c => c = maxAlignedMemCap) sys)
    (hgrow_fixed : sys.memGrow = fixedCapOogMemGrower)
    (msg : M) (w : W) (m : Message .fusaka) (state : TransactionState) (substate : Substate)
    (hgasMax : m.gas ≤ mainnetMaxGas)
    (hmsgRel : MsgRel msg m) (hwRel : WorldStateRel w state substate) :
    ∀ out,
      GuillotineCreateExec sys msg w out →
      MsgOutcomeRefinesEthLib WorldStateRel out
        (Subtype.val <$> EthLib.Execution.Evm.processCreateMessage .fusaka m state substate) := by
  intro out hexec
  obtain ⟨out0, hexec0, href0⟩ :=
    guillotine_processCreateMessage_mainnet_refines_ethlib MsgRel WorldStateRel FrameWorldRel sys
      href hgrow_fixed msg w m state substate hgasMax hmsgRel hwRel
  rw [guillotineCreateExec_deterministic hexec hexec0]
  exact href0

end GuillotineEthLib.MessageRefinement
