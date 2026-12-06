# Upstream Provenance

This skill is vendored from Trail of Bits' [`trailofbits/skills`](https://github.com/trailofbits/skills) repository:

- **Plugin / Skill:** `plugins/writing-lean-proofs/skills/writing-lean-proofs`
- **Pinned commit:** `149d7b21f4067765b82e67029730b42d228ef4b4`
- **License:** Creative Commons Attribution-ShareAlike 4.0 International (`CC-BY-SA-4.0`, see [`LICENSE`](LICENSE))

## Guillotine Enforcement

Guillotine enforces this skill's rules mechanically across `verify/lean/`:

- **Zero-axiom-leak kernel gate:** `verify/lean/GuillotineLint/AxiomCheck.lean` uses `Lean.collectAxioms` across every non-internal declaration in `GuillotineVerify`, `GuillotineSpec`, `GuillotineZean`, and `GuillotineEthLib` (asserting `[propext, Classical.choice, Quot.sound]` only, with per-library vacuity anchors).
- **Root `#audit_proof` builds:** `verify/lean/lakefile.toml` builds both root audit aggregators (`GuillotineZean.lean`, `GuillotineEthLib.lean`) and all submodules.
- **Linter profile & zero warnings:** Core Lean 4.35 + Mathlib style/proof-hygiene linters (`multiGoal`, `setOption`, `maxHeartbeats`, `show`, `missingEnd`, `openClassical`, `auxLemma`, `unusedSimpArgs`, `deprecated`, `unusedVariables`, `unreachableTactic`, `dupNamespace`, `unusedDecidableInType`, `loopingSimpArgs`, `unnecessarySimpa`, `unnecessaryRwa`, `unusedRCasesPattern`, `tactic.unusedName`) and Batteries `#lint` (`simpNF`) run in `scripts/verify-lean.sh`, `zig build verify-lean`/`verify-zean`/`verify-ethlib`, and `.github/workflows/verify.yml` with warnings-as-errors and negative prove-it-can-fail self-tests (`scripts/test_lean_gates.py`).
