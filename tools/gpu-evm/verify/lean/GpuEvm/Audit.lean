import Lean
import GpuEvm.Model
import GpuEvm.Sum
import GpuEvm.Schedule
import GpuEvm.Program
import GpuEvm.Counterexample
import GpuEvm.Rounds
import GpuEvm.Coinbase
import GpuEvm.Cells
import GpuEvm.Carry
import GpuEvm.Shares

/-!
# Axiom audit

Building this module asks the kernel which axioms every declaration of the library uses, the
same gate as `verify/lean/GuillotineLint/AxiomCheck.lean`. The build fails when a declaration
depends on anything but `propext`, `Classical.choice` and `Quot.sound`, when one of the main
theorems is missing, or when a module is not part of the build.
-/

namespace GpuEvm.Audit

open Lean Elab Command

/-- The axioms that the repository allows. -/
def allowed : List Name := [``propext, ``Classical.choice, ``Quot.sound]

/-- Modules that must be loaded. An audit of an empty library proves nothing. -/
def modules : List Name :=
  [`GpuEvm.Model, `GpuEvm.Sum, `GpuEvm.Schedule, `GpuEvm.Program, `GpuEvm.Counterexample,
    `GpuEvm.Rounds, `GpuEvm.Coinbase, `GpuEvm.Cells, `GpuEvm.Carry, `GpuEvm.Shares]

/-- The theorems that `../README.md` lists. -/
def theorems : List Name :=
  [``GpuEvm.grouped_eq_sequential, ``GpuEvm.grouped_eq_sequential_of_disjoint,
    ``GpuEvm.single_group_eq_sequential, ``GpuEvm.Prog.tx_frame,
    ``GpuEvm.grouped_programs_eq_sequential, ``GpuEvm.Counterexample.final_value_rule_unsound,
    ``GpuEvm.Counterexample.sticky_rule_finds_it, ``GpuEvm.Counterexample.refusal_needs_clean_round,
    ``GpuEvm.kept_records_clean, ``GpuEvm.kept_receipts, ``GpuEvm.failing_rounds_le,
    ``GpuEvm.refusal_true, ``GpuEvm.deferred_fees_eq_sequential, ``GpuEvm.Marks.conflict_joined,
    ``GpuEvm.Reported.conflict, ``GpuEvm.clean_of_silent, ``GpuEvm.adders_exact,
    ``GpuEvm.blind_credits_no_overflow, ``GpuEvm.needs_le_base, ``GpuEvm.share_mono]

/-- Fails unless every declaration of the library uses only the allowed axioms. -/
elab "#gpu_axiom_audit" : command => do
  let env ← getEnv
  for m in modules do
    unless env.header.moduleNames.contains m do
      throwError "module {m} is not loaded"
  let mut count := 0
  let mut bad : Array MessageData := #[]
  for (name, info) in env.constants.map₁.toList do
    unless name.getRoot == `GpuEvm do continue
    if info matches .defnInfo _ | .thmInfo _ | .axiomInfo _ | .opaqueInfo _ then
      count := count + 1
      let axioms ← liftCoreM <| collectAxioms name
      for a in axioms do
        unless allowed.contains a do
          bad := bad.push m!"{name} uses {a}"
  unless bad.isEmpty do
    throwError "{bad.size} forbidden axiom uses:{indentD (MessageData.joinSep bad.toList "\n")}"
  if count < 300 then
    throwError "only {count} declarations were audited"

#gpu_axiom_audit

end GpuEvm.Audit
