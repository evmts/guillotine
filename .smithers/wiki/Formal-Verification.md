---
title: Formal Verification Stack
tags: [verification, lean4, zean, smt]
---

# Formal Verification Stack

Guillotine pairs exhaustive Ethereum spec testing with four complementary formal verification layers, all wired under `zig build verify` and tracked continuously by Uphill (`[[TigerStyle-and-Safety]]`).

## Verification Matrix

| Layer | Scope | Current Result | Command |
| --- | --- | --- | --- |
| Official EEST (`tests@v21.0.3`) | All 14 mainnet forks, Frontier through Osaka, fusions ON and OFF | `66,652 / 66,652` (100%) | `zig build state-tests -Doptimize=ReleaseSafe` |
| Zean Direct Zig AIR -> Lean 4.35.0 | 24 kernels in [`GuillotineZean`](../../verify/lean/GuillotineZean.lean) + 28-fn `verified_evm` refined to canonical `ethereum/EthLib` Fusaka in [`GuillotineEthLib`](../../verify/lean/GuillotineEthLib/MainTheorem.lean) (`MainTheorem.lean`, `NonVacuity.lean`) | `55` + `164` (`219` total) `#audit_proof` theorems, 0 `sorry`, 0 `bv_decide` | `zig build verify-zean` / `zig build verify-ethlib` |
| Hand-Authored Lean 4 Proofs, Lint Gates & Spec | [`GuillotineVerify`](../../verify/lean/GuillotineVerify/) (20 modules, incl. [`MemoryAudit.lean`](../../verify/lean/GuillotineVerify/MemoryAudit.lean) & [`PerfOptimizations.lean`](../../verify/lean/GuillotineVerify/PerfOptimizations.lean)) + [`GuillotineSpec`](../../verify/lean/GuillotineSpec/) (9 modules) + [`GuillotineLint`](../../verify/lean/GuillotineLint/AxiomCheck.lean) (23 linters, 0 warnings) + differential fuzzer | `315` public (`365` total) theorems + `116,384 / 116,384` vectors, 0 mismatches | `zig build verify-lean-lint` and `zig build test-lean-diff` |
| Bitwuzla + Z3 SMT-LIB2 | Arithmetic, memory bounds, jump bounds, storage, precompiles, L2, memory audit, JIT (`28` `jit_*`) & fusion equivalences (`286` source pins) | `176 / 176` theorems (+ opcode-table audit) | `zig build verify-smt` |
| LLVM 20 IR Equivalence | `-OReleaseFast` LLVM 20 IR `Fast` vs `Ref` pairs + poison/UB | `44 / 44` pairs proved | `zig build verify-ir` |

## Dual Zean and Lean 4 Stack

1. **Direct Zig AIR capture ([`verify/lean/GuillotineZean.lean`](../../verify/lean/GuillotineZean.lean), [`verify/lean/GuillotineEthLib/MainTheorem.lean`](../../verify/lean/GuillotineEthLib/MainTheorem.lean))**: `okcontract/zean` extracts Zig `0.17.1` AIR directly from `src/core/verified_ops.zig` into `GuillotineZean` (`55` theorems) and from `src/core/verified_evm*.zig` + `markJumpDests` into `GuillotineEthLib` (`164` theorems refining to canonical `ethereum/EthLib` Fusaka, including 6-category host decomposition, recursive multi-frame `processMessage`/`processCreateMessage`, and [`NonVacuity.lean`](../../verify/lean/GuillotineEthLib/NonVacuity.lean)). Every proof is audited with `#audit_proof` and [`GuillotineLint/AxiomCheck.lean`](../../verify/lean/GuillotineLint/AxiomCheck.lean) to guarantee zero `sorry`, zero `bv_decide`, and only Lean's standard axioms `[propext, Classical.choice, Quot.sound]`.
2. **Executable reference spec & Trail of Bits proof standards ([`verify/lean/`](../../verify/lean/), [`.agents/skills/writing-lean-proofs/SKILL.md`](../../.agents/skills/writing-lean-proofs/SKILL.md))**: `GuillotineVerify` (20 modules, 315 public / 365 total theorems) and `GuillotineSpec` (9 modules) model full EVM state transitions, memory audit invariants, Block-STM, JIT, and Base/OP Layer 2 rules independently, checked across `75` Lean files (`scripts/check-lean-hygiene.py`, `scripts/verify-lean.sh --all --style-lint`, and 12 prove-it-can-fail tests in [`scripts/test_lean_gates.py`](../../scripts/test_lean_gates.py)) with 0 warnings across 23 linters and 0 `maxHeartbeats`/`maxRecDepth` overrides.

## Featured Lean 4 Proof Examples in Code

| Property Proved | Exact Lean 4 Theorem & Source Link |
| --- | --- |
| Mainnet 16 MiB Zig AIR → `ethereum/EthLib` `runFrame` refinement | [`frame_mainnet_refines_ethlib_runFrame`](../../verify/lean/GuillotineEthLib/MainTheorem.lean#L139-L157) |
| Recursive multi-frame `processMessage` refinement | [`processMessage_mainnet_refines_ethlib`](../../verify/lean/GuillotineEthLib/MainTheorem.lean#L287) |
| Constructive mixed Host + Zig concrete execution witness | [`concrete_mixed_host_and_zig_witness`](../../verify/lean/GuillotineEthLib/MainTheorem.lean#L374-L387) |
| Direct Zig AIR jump-table binary search soundness & framing | [`bsearch_jump_table_u32_safe`](../../verify/lean/GuillotineZean/JumpBsearch/Proofs.lean#L396-L408) |
| Complete 47-tag superinstruction fusion equivalence | [`execSynthetic_eq_execFullSeq`](../../verify/lean/GuillotineVerify/FusionsComplete.lean#L1152-L1175) |
| Unbounded Barrett `MULMOD` reduction correctness | [`barrett_mulmod_correct`](../../verify/lean/GuillotineVerify/PerfOptimizations.lean#L259-L289) |
| C ABI `HandleBox` temporal/ABA safety & `logSlabLayout` partition | [`handleBox_temporal_and_aba_safe`](../../verify/lean/GuillotineVerify/MemoryAudit.lean#L271-L323) |
| Parallel Block-STM conflict-serializability | [`block_stm_serializable`](../../verify/lean/GuillotineVerify/BlockSTM.lean#L193-L198) |
| Exhaustive kernel axiom audit + Batteries env linters | [`GuillotineLint/AxiomCheck.lean`](../../verify/lean/GuillotineLint/AxiomCheck.lean#L57-L176) & [`EnvLint.lean`](../../verify/lean/GuillotineLint/EnvLint.lean#L24-L55) |

## SMT and Compiler IR Pinning

- `verify/smt/model_pins.json` pins every SMT model to exact source digests so any edit to a verified Zig kernel forces re-verification rather than silently drifting.
- `verify/llvm/llvm_ir_verify.py` verifies the actual `-OReleaseFast` LLVM IR emitted by Zig `0.17.1`, catching optimizer UB or poison-value regressions that source-level proofs alone might miss.

## Related Pages

- [[Overview]]
- [[Dispatch-Engine]]
- [[Mythical-History]]
- [[TigerStyle-and-Safety]]
