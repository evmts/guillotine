# `bench/site/harnesses` — Benchmarking & Verification Protocol

## Non-Negotiable Fairness & Integrity Rules
1. **0-Diff Consensus Parity:** Every engine and every configuration must match exact mainnet receipt status and exact gas used (`0` discrepancies). Any mismatch fails the run and blocks publication.
2. **Pinned-Core Isolation:** Single-threaded (`1T`) runs are pinned to an isolated physical core (`taskset -c 8` on Linux x86-64). Multi-threaded runs document exact core affinity (`taskset -c 0-7`).
3. **Symmetric Cache Disclosure:** Bytecode analysis caches (warm mode) are enabled symmetrically across all engines (including `evmone-advanced`'s `AdvancedCodeAnalysis` cache); Keccak memoization caches are explicitly marked `ON` or `OFF` symmetrically across all engines.
4. **Honest Peak RSS:** Measured externally via OS `wait4(pid, 0).ru_maxrss` in an isolated child process.
5. **Multi-Configuration Mandate:** Every EVM tested in `blocks-1000` must report **at least 2 configurations** (e.g., default/portable vs tuned/native/JIT/TCO/threshold variants) along with exact build flags, CLI flags, and an engineering justification of why each configuration was chosen.
