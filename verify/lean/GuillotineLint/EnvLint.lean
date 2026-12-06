/-
  GuillotineLint.EnvLint

  Runs Batteries environment linters (`simpNF`, `simpComm`, `synTaut`,
  `impossibleInstance`, `nonClassInstance`) across every non-internal declaration
  in all four Guillotine Lean 4 libraries (`GuillotineVerify`, `GuillotineSpec`,
  `GuillotineZean`, `GuillotineEthLib`).
-/
import Batteries.Tactic.Lint
import GuillotineLint.AxiomCheck

namespace GuillotineLint

open Lean Elab Command Meta Batteries.Tactic.Lint

private def isEnvLintTarget (n : Name) : Bool :=
  if n.isInternal then
    false
  else
    let root := n.getRoot.toString
    root == "GuillotineVerify" || root == "GuillotineSpec" ||
    root == "GuillotineZean" || root == "GuillotineEthLib"

elab "#guillotine_env_lint" : command => do
  let env ← getEnv
  let mut decls : Array Name := #[]
  for (n, _) in env.constants.map₁.toList do
    if isEnvLintTarget n then
      decls := decls.push n

  if decls.size < 2000 then
    throwError "GuillotineLint.EnvLint: vacuity check failed (collected only {decls.size} declarations)"

  let linters : List (String × Batteries.Tactic.Lint.Linter) :=
    [ ("simpNF", simpNF)
    , ("simpComm", simpComm)
    , ("synTaut", synTaut)
    , ("impossibleInstance", impossibleInstance)
    , ("nonClassInstance", nonClassInstance)
    ]

  let mut failures : Array String := #[]
  for (lname, linter) in linters do
    for d in decls do
      let res ← liftTermElabM <| linter.test d
      if let some msg := res then
        let s ← liftTermElabM msg.toString
        failures := failures.push s!"  [{lname}] {d}: {s}"

  if !failures.isEmpty then
    let shown := failures.toList.take 40
    let body := String.intercalate "\n" shown
    throwError "GuillotineLint.EnvLint: {failures.size} environment linter finding(s):\n{body}"

#guillotine_env_lint

end GuillotineLint
