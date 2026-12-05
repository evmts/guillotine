# Benchmarking Methodology & Fairness Protocol

**Last updated:** 2026-12-05  
**Maintained by:** The Guillotine / Tevm team (`evmts/guillotine`).  
**Conflict-of-interest disclosure:** These benchmarks are run and published by the authors of Guillotine. We treat every peer EVM (`Kingfisher`, `evm2`, `revm`, `evmone`, `ethrex-levm`, `gevm`, `geth`) as a first-class contender, publish where peers beat Guillotine (including `evm2` LLVM on third-party warm JIT and `Kingfisher` on cold 45-workload microbenchmarks), and invite maintainers to dispute any number or submit faster compliant configurations via GitHub issues or PRs.

---

## 1. Three-Regime 1,000-Block Mainnet Replay (`26,498,000..26,498,999`, Osaka)

Replaying 1,000 contiguous Ethereum mainnet blocks (`298,346` transactions, `30.29 GGas`, `15,136` unique contracts) is our primary realistic benchmark. Every engine is measured across **three explicitly separated cache regimes** — never conflated:

1. **Cold (Empty Cache) — Primary Realistic Metric:** Starts from a completely empty bytecode analysis, dispatch schedule, and JIT cache and times all 1,000 blocks (`0..999`) on the first pass. Every one of the `15,136` contracts is encountered cold on first call. This is the hardest and most realistic test of startup, analysis, and JIT admission overhead.
2. **Realistic Warm (500-Block Prefix Warmup):** Executes blocks `0..499` untimed so the EVM's caches warm up naturally on real preceding mainnet traffic (~100 minutes of chain history), then times blocks `500..999` (`~15.1 GGas`). Popular contracts (USDT, USDC, Uniswap, routers) are naturally warm; newly deployed or rare contracts in blocks `500..999` remain genuinely cold.
3. **Fully Cached (Unrealistic Ceiling):** Re-executes the exact same 1,000 blocks after warming on those same 1,000 blocks (`100%` cache hit rate). **This is NOT realistic for a live syncing validator** because real blocks continuously introduce unseen contracts; we publish it strictly as an upper-bound execution ceiling and label it `(Unrealistic)` everywhere.

> **No silent substitution:** If an engine lacks a measurement for a regime, that cell renders `—` (`null`). We never substitute warm numbers under a Cold label.

---

## 2. Multi-Configuration Policy (Best-Effort Per Engine)

We never pit a hand-tuned Guillotine build against a single unoptimized peer build:
- Every EVM in the 1,000-block benchmark runs **multiple configurations** (`>= 2` per engine, e.g., Guillotine JIT `thr=2/64/256` + Adaptive T0+T1 + T1-Only + No-Fusion; Kingfisher T1 + Adaptive JIT `thr=2/64/256` + Eager JIT; `evm2` Nightly TCO + Tuned `nightly`+`mimalloc`+non-portable+Fat-LTO + Native + Stable; `revm` Native + Default; `ethrex-levm` Native + Default; `gevm` Default + `GOGC=400`; `geth` Default + `GOGC=400`).
- Each engine's own compiler flags, allocators, and runtime tuning are documented per row.

---

## 3. Hardware, Pinning & Isolation

- **Linux x86-64 Host (`nyc-01`):** Bare-metal AMD EPYC (Zen 4 / AVX-512), Linux kernel, pinned to a single dedicated core via `taskset -c 8` for all single-threaded (`1T`) runs.
- **Apple Silicon ARM64 Host:** MacBook Pro M-series (Darwin ARM64) for ARM64 cross-architecture comparisons.
- **Peak RSS:** Measured externally by the parent harness via `os.wait4` (`ru_maxrss / 1024.0` MiB) on Linux, capturing total process peak resident memory (including JIT `MAP_JIT`/RWX executable pools, bytecode caches, and pre-state).

---

## 4. Verification & Parity Gate

- **1,000-Block Replay:** Every transaction (`298,346/298,346`) is checked against canonical mainnet receipts for **exact `status` (`success`/`revert`) and exact `gas_used`** (0-gas tolerance), plus exact per-block total gas. Any mismatch aborts the run (`exit 1`) and disqualifies the configuration. Note: receipt status + gas does not by itself verify post-state root hashes or log blooms; we label this gate explicitly as **"Mainnet receipt status + gas matched (298,346/298,346)"**.
- **45-Workload Microbenchmarks:** Every timed sample verifies `success == true`, exact `gas_used`, and byte-for-byte `output_hex` (except `evmone`, whose EVMC harness verifies gas + status).

---

## 5. Statistics, Aggregation & Ties

- **Per-workload timing:** High-resolution monotonic clock in-process (zero CLI startup inflation), reporting median across samples.
- **Cross-workload aggregation:** **Geometric mean** of per-workload speed ratios so a single long workload (`snailtracer`) cannot dominate the headline.
- **JIT Warm Fairness (66-Workload Suite):** We report **all three cohorts** side by side:
  - Both-compiled intersection (`59/66`): Guillotine wins `44/59`, warm geometric mean **`1.003×`** (statistical tie within noise).
  - Whole-engine (`66/66`, including 7 contracts where both engines fall back to interpreters): Guillotine wins `51/66`, warm geometric mean **`1.03×`**.
  - Third-party subset (`19/66`): **`evm2` LLVM is `2.56×` faster warm** (Guillotine wins `8/19`).
  - Cold first-run (`66/66`): Guillotine wins **`66/66`** (`66×` geomean cold speedup over LLVM).
- **Ties:** Differences within `±5%` without paired confidence separation are called ties (`≈`), not decisive wins.

---

## 6. Keccak-256 Memoization Policy

- By default, all headline comparisons run with **Keccak memoization OFF** (`keccak_memo = false`) so repeated hash inputs are genuinely hashed on every call.
- Where Keccak-cached A/B numbers are shown, both engines are tested with caching ON and OFF side by side and explicitly labeled.

---

## 7. Known Asymmetries & Open Disclosures

We proactively surface known harness asymmetries rather than hiding them:
1. **Transaction-envelope boundary:** In the 1,000-block benchmark, Guillotine's runner executes its direct known-valid transaction path (including its production 21k plain-transfer fast path), while `evm2`, `revm`, `ethrex`, `gevm`, and `geth` call their full transaction-transition APIs. We document this explicitly and track production-entrypoint parity as an active improvement.
2. **`evm2` LLVM 23 JIT on 1,000 blocks:** `alloy-rs/evm2`'s LLVM JIT (`evm2-jit`) requires LLVM 23 (`llvm-sys 231`), which is not packaged on our Ubuntu 24.04 host (Ubuntu ships LLVM 18). Until LLVM 23 is available on the block runner host, 1,000-block `evm2` rows are interpreter-only (TCO/nightly/tuned) while the 66-workload JIT chapter compares Guillotine JIT directly against `evm2` LLVM 23 JIT.
3. **Commit provenance:** Each chapter lists the exact commit SHA of every engine measured in that chapter. Different chapters may reflect different snapshots when hardware (e.g., M3 Max vs EPYC) or third-party suites were run at different dates.
4. **Corrections Log:** When we discover a harness bug that disadvantaged a competitor (such as `evmone-advanced` previously re-running `analyze()` on every warm call, which moved `evmone-advanced` from `~0.35×` to `0.90×` once fixed), we publish the before/after correction prominently in the Changelog & Corrections section.

---

## 8. Reproducing Locally

```bash
# 1. Fetch & run the 45-workload cross-EVM microbenchmark suite
./bench/compare/build-all.sh
node bench/compare/run.mjs

# 2. Fetch & replay mainnet Osaka blocks (Guillotine)
node bench/blocks/fetch.mjs --start 26498000 --count 1000
zig build bench-blocks -Doptimize=ReleaseFast -- --bundle .cache/mainnet-blocks/26498000-26498999.json
```
