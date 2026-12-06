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
| Zean Direct Zig AIR -> Lean 4.35.0 | 24 kernels in `GuillotineZean` + 28-fn `verified_evm` refined to canonical `ethereum/EthLib` Fusaka in `GuillotineEthLib` (`MainTheorem.lean`, `NonVacuity.lean`) | `55` + `164` (`219` total) `#audit_proof` theorems, 0 `sorry` | `zig build verify-zean` / `zig build verify-ethlib` |
| Hand-Authored Lean 4 Proofs & Spec | `GuillotineVerify` (19 modules, incl. `MemoryAudit.lean` & `WarmSlotAndBlockSchedule.lean`) + `GuillotineSpec` (9 modules) + differential fuzzer | `286` public (`330` total) theorems + `116,384 / 116,384` vectors, 0 mismatches | `zig build verify-lean` and `zig build test-lean-diff` |
| Bitwuzla + Z3 SMT-LIB2 | Arithmetic, memory bounds, jump bounds, storage, precompiles, L2, memory audit, JIT (`28` `jit_*`) & fusion equivalences (`286` source pins) | `176 / 176` theorems (+ opcode-table audit) | `zig build verify-smt` |
| LLVM 20 IR Equivalence | `-OReleaseFast` LLVM 20 IR `Fast` vs `Ref` pairs + poison/UB | `44 / 44` pairs proved | `zig build verify-ir` |

## Dual Zean and Lean 4 Stack

1. **Direct Zig AIR capture (`verify/zean/`, `verify/lean/GuillotineZean/`, `verify/lean/GuillotineEthLib/`)**: `okcontract/zean` extracts Zig `0.17.1` AIR directly from `src/core/verified_ops.zig` into `GuillotineZean` (`55` theorems) and from `src/core/verified_evm*.zig` + `markJumpDests` into `GuillotineEthLib` (`164` theorems refining to canonical `ethereum/EthLib` Fusaka, including `MainTheorem.lean`, 6-category host decomposition, recursive multi-frame `processMessage`/`processCreateMessage`, and `NonVacuity.lean`). Every proof is audited with `#audit_proof` to guarantee zero `sorry` and only standard Lean logical axioms.
2. **Executable reference spec (`verify/lean/`)**: `GuillotineVerify` (19 modules, 286 public / 330 total theorems) and `GuillotineSpec` (9 modules) model full EVM state transitions, memory audit invariants, Block-STM, JIT, and Base/OP Layer 2 rules independently, verified across `71` Lean files (`scripts/check-lean-hygiene.py`, 0 `sorry`/`admit`/`axiom`/`native_decide`/`implemented_by`) and fuzzed against the compiled Zig engine across `116,384` randomized vectors.

## SMT and Compiler IR Pinning

- `verify/smt/model_pins.json` pins every SMT model to exact source digests so any edit to a verified Zig kernel forces re-verification rather than silently drifting.
- `verify/llvm/llvm_ir_verify.py` verifies the actual `-OReleaseFast` LLVM IR emitted by Zig `0.17.1`, catching optimizer UB or poison-value regressions that source-level proofs alone might miss.

## Related Pages

- [[Overview]]
- [[Dispatch-Engine]]
- [[Mythical-History]]
- [[TigerStyle-and-Safety]]
