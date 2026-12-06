/-
  GuillotineLint.AxiomCheck

  Repository-wide kernel axiom audit and vacuity gate covering every module across
  all four Guillotine Lean 4 libraries:
    - `GuillotineVerify` (20 modules)
    - `GuillotineSpec` (9 modules)
    - `GuillotineZean` (root `#audit_proof` module + all generated & proof modules)
    - `GuillotineEthLib` (root `#audit_proof` module + all refinement & non-vacuity modules)

  Enforces the Trail of Bits `writing-lean-proofs` soundness & vacuity rules:
    1. Every declaration across all four libraries depends ONLY on Lean's three
       standard axioms: `propext`, `Classical.choice`, and `Quot.sound`
       (zero `sorryAx`, `Lean.ofReduceBool`, `Lean.trustCompiler`, `_native.bv_decide.*`,
       or custom `axiom`).
    2. Explicit vacuity anchors guarantee that all expected modules, flagship
       theorems, and minimum declaration counts are actually loaded and checked.
-/
import Lean
import GuillotineVerify.Arithmetic
import GuillotineVerify.BasicBlock
import GuillotineVerify.Bitwise
import GuillotineVerify.BlockSTM
import GuillotineVerify.Fusions
import GuillotineVerify.FusionsComplete
import GuillotineVerify.Gas
import GuillotineVerify.JitLower
import GuillotineVerify.JitRuntime
import GuillotineVerify.JitVStack
import GuillotineVerify.JumpTable
import GuillotineVerify.Memory
import GuillotineVerify.MemoryAudit
import GuillotineVerify.MemorySafety
import GuillotineVerify.PerfOptimizations
import GuillotineVerify.PrecompilesL2FFI
import GuillotineVerify.StatefulHost
import GuillotineVerify.Storage
import GuillotineVerify.Superinstructions
import GuillotineVerify.WarmSlotAndBlockSchedule
import GuillotineSpec.Bytecode
import GuillotineSpec.Evm
import GuillotineSpec.Gas
import GuillotineSpec.Hex
import GuillotineSpec.Keccak
import GuillotineSpec.Layer2
import GuillotineSpec.Main
import GuillotineSpec.Rlp
import GuillotineSpec.Word256
import GuillotineZean
import GuillotineEthLib

namespace GuillotineLint

open Lean Elab Command

/-- The exact set of Lean 4 kernel axioms permitted across Guillotine proofs. -/
def allowedStandardAxioms : List Name :=
  [``propext, ``Classical.choice, ``Quot.sound]

/-- Required modules that must be loaded in the environment (vacuity guard). -/
def requiredModules : List Name :=
  [ `GuillotineVerify.Arithmetic
  , `GuillotineVerify.BasicBlock
  , `GuillotineVerify.Bitwise
  , `GuillotineVerify.BlockSTM
  , `GuillotineVerify.Fusions
  , `GuillotineVerify.FusionsComplete
  , `GuillotineVerify.Gas
  , `GuillotineVerify.JitLower
  , `GuillotineVerify.JitRuntime
  , `GuillotineVerify.JitVStack
  , `GuillotineVerify.JumpTable
  , `GuillotineVerify.Memory
  , `GuillotineVerify.MemoryAudit
  , `GuillotineVerify.MemorySafety
  , `GuillotineVerify.PerfOptimizations
  , `GuillotineVerify.PrecompilesL2FFI
  , `GuillotineVerify.StatefulHost
  , `GuillotineVerify.Storage
  , `GuillotineVerify.Superinstructions
  , `GuillotineVerify.WarmSlotAndBlockSchedule
  , `GuillotineSpec.Bytecode
  , `GuillotineSpec.Evm
  , `GuillotineSpec.Gas
  , `GuillotineSpec.Hex
  , `GuillotineSpec.Keccak
  , `GuillotineSpec.Layer2
  , `GuillotineSpec.Main
  , `GuillotineSpec.Rlp
  , `GuillotineSpec.Word256
  , `GuillotineZean
  , `GuillotineEthLib
  , `GuillotineEthLib.MainTheorem
  , `GuillotineEthLib.NonVacuity
  ]

/-- Flagship theorem anchors that must exist and pass kernel axiom auditing. -/
def flagshipAnchors : List Name :=
  [ `GuillotineEthLib.MainTheorem.evm_step_refines_ethlib
  , `GuillotineEthLib.MainTheorem.evm_run_refines_ethlib
  , `GuillotineEthLib.MainTheorem.evm_run_safe
  , `GuillotineEthLib.MainTheorem.frame_refines_ethlib_runFrame
  , `GuillotineEthLib.MainTheorem.frame_mainnet_refines_ethlib_runFrame
  , `GuillotineEthLib.MainTheorem.processMessage_mainnet_refines_ethlib
  , `GuillotineEthLib.MainTheorem.concrete_mixed_host_and_zig_witness
  , `GuillotineZean.JumpBsearch.bsearch_jump_table_u32_contract
  , `GuillotineZean.JumpBsearch.bsearch_jump_table_u32_safe
  , `GuillotineVerify.Arithmetic.barrett_normalized_quotient_bound
  , `GuillotineVerify.FusionsComplete.execSynthetic_eq_execFullSeq
  , `GuillotineVerify.MemoryAudit.logSlabLayout_disjoint_partition
  ]

private def isProjectRoot (root : String) : Bool :=
  root == "GuillotineVerify" || root == "GuillotineSpec" ||
  root == "GuillotineZean" || root == "GuillotineEthLib"

elab "#guillotine_axiom_audit" : command => do
  let env ← getEnv
  -- 1. Vacuity guard: verify every required module is imported
  for m in requiredModules do
    if !env.header.moduleNames.contains m then
      throwError "GuillotineLint.AxiomCheck: required module `{m}` is not loaded in the environment"

  -- 2. Vacuity guard: verify every flagship theorem anchor exists
  for anchor in flagshipAnchors do
    if !env.contains anchor then
      throwError "GuillotineLint.AxiomCheck: flagship theorem `{anchor}` is missing from the environment"

  -- 3. Collect and check axioms on every theorem and definition across all 4 project libraries
  let mut verifyCount : Nat := 0
  let mut specCount : Nat := 0
  let mut zeanCount : Nat := 0
  let mut ethlibCount : Nat := 0
  let mut violations : Array String := #[]

  for (name, cinfo) in env.constants.map₁.toList do
    if name.isInternal then
      continue
    let root := name.getRoot.toString
    if !isProjectRoot root then
      continue
    let isCheckable := match cinfo with
      | .thmInfo _ => true
      | .defnInfo _ => true
      | .axiomInfo _ => true
      | _ => false
    if !isCheckable then
      continue

    match root with
    | "GuillotineVerify" => verifyCount := verifyCount + 1
    | "GuillotineSpec" => specCount := specCount + 1
    | "GuillotineZean" => zeanCount := zeanCount + 1
    | "GuillotineEthLib" => ethlibCount := ethlibCount + 1
    | _ => pure ()

    let axioms ← liftCoreM <| Lean.collectAxioms name
    let bad := axioms.filter fun ax => !allowedStandardAxioms.contains ax
    if !bad.isEmpty then
      violations := violations.push s!"  {name}: non-standard axioms {bad.toList}"

  if !violations.isEmpty then
    let shown := violations.toList.take 40
    let body := String.intercalate "\n" shown
    throwError "GuillotineLint.AxiomCheck: {violations.size} declaration(s) depend on non-standard axioms:\n{body}"

  -- 4. Minimum per-library declaration counts (vacuity guard against empty globs)
  if verifyCount < 1000 then
    throwError "GuillotineLint.AxiomCheck: vacuity check failed (GuillotineVerify decls={verifyCount} < 1000)"
  if specCount < 50 then
    throwError "GuillotineLint.AxiomCheck: vacuity check failed (GuillotineSpec decls={specCount} < 50)"
  if zeanCount < 100 then
    throwError "GuillotineLint.AxiomCheck: vacuity check failed (GuillotineZean decls={zeanCount} < 100)"
  if ethlibCount < 800 then
    throwError "GuillotineLint.AxiomCheck: vacuity check failed (GuillotineEthLib decls={ethlibCount} < 800)"

#guillotine_axiom_audit

end GuillotineLint
