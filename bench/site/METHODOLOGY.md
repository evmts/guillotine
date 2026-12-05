# Benchmarking Methodology (`METHODOLOGY.md`)

This document codifies how EVM benchmarks in this repository are designed, executed, verified, and published so that every number is reproducible, fair, and resistant to common benchmarking traps.

## 1. Core Principles

### 1.1 Zero-Diff Consensus Parity Gate
Every single benchmarked configuration MUST prove exact consensus equivalence before any timing is accepted:
- **Mainnet Block Replay (`blocks-1000`):** Exact transaction status (`success`/`revert`) and exact `gas_used` against mainnet receipts for every transaction (`298,346/298,346` on blocks `26,498,000..26,498,999`).
- **Contract / Opcode Suites (`suite-45`, `jit-66`):** `0` gas discrepancies and identical return output across all engines.
- Any configuration that diverges on even 1 transaction or 1 gas unit is **rejected** and triggers a bugfix rather than being silently dropped or patched around.

### 1.2 Multi-Configuration Per-Engine Mandate
Real engines trade off warm steady-state throughput, cold first-pass latency, and peak RAM across build and runtime knobs. Showing only one default configuration hides how each engine actually behaves:
- Every engine in `blocks-1000` MUST be benchmarked in **at least 2 configurations** (e.g. portable default vs `-C target-cpu=native`, TCO vs `dispatch_match`, interpreter vs JIT at multiple thresholds `thr=2/64/256`, fusion ON vs OFF).
- Each EVM is assigned an ambitious **Champion Agent** (`prompts/evm-champion.md`) whose explicit goal is to find the fastest honest configurations for its EVM, fix any harness-side handicaps symmetrically, and write a technical justification of each configuration for the site.

### 1.3 Warm Steady-State vs Cold First-Pass
Both regimes are measured and reported side-by-side:
- **Cold First-Pass:** Very first pass starting from completely empty bytecode analysis, dispatch, and JIT caches — captures upfront compilation and analysis cost across all 15,136 contracts.
- **Warm Steady-State:** Median of timed passes *after* 1 warmup pass with bytecode/dispatch/JIT caches populated (simulating a long-running node at chain tip). **Database state is never cached across passes**: all accounts, balances, nonces, and storage slots are reset to exact block `start - 1` pre-state before every pass.

### 1.4 Symmetric Harness Hygiene
- **Pinned CPU cores:** `taskset -c 8` for single-threaded (`1T`) runs; explicit core sets (`taskset -c 0-7`) for parallel runs.
- **Symmetric bytecode caching:** Warm mode caches parsed/analyzed bytecode across all engines (including `evmone-advanced`'s `AdvancedCodeAnalysis`); cold mode disables analysis caches everywhere.
- **Symmetric Keccak disclosure:** Any Keccak memoization table is explicitly toggled `ON` or `OFF` symmetrically across all compared engines and labeled on every chart.
- **External Peak RSS:** Always measured externally via OS `wait4(pid, 0).ru_maxrss` in an isolated child process.
- **Always include `geth`:** Even in compact overview cards and filtered views, `go-ethereum` (`geth`) is always visible as a reference row or via `vs geth` ratios.

## 2. Spec-Is-Source & Modular Regeneration
- Every folder contains a `spec.md` describing its contracts, types, and invariants.
- `@bench/ui` (`packages/ui/`) is **100% data-agnostic** (enforced by `bun run verify:ui-agnostic`).
- `apps/benchmarks/` composes `@bench/ui` purely from `site-data.json`.
- `smithers/evm-champion.flow.tsx` orchestrates parallel per-EVM champion runs, parity gating, AI changelog generation, build verification, and deployment.
- `smithers/regenerate-site.flow.tsx` proves that deleting and regenerating `packages/ui/src` and `apps/benchmarks/src` purely from `spec.md` + `prompts/` reproduces a type-checked, production-ready site.
