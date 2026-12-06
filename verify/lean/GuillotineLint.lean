/-
  GuillotineLint

  Root verification audit target combining:
    - `GuillotineLint.AxiomCheck`: exhaustive `Lean.collectAxioms` check + vacuity anchors
      across all four Guillotine Lean 4 libraries (`GuillotineVerify`, `GuillotineSpec`,
      `GuillotineZean`, `GuillotineEthLib`).
    - `GuillotineLint.EnvLint`: Batteries environment linters (`simpNF`, `simpComm`,
      `synTaut`, `impossibleInstance`, `nonClassInstance`) across all four libraries.
-/
import GuillotineLint.AxiomCheck
import GuillotineLint.EnvLint
