# Benchmarking Methodology & Fairness Protocol

**Last updated:** 2026-12-05  
**Maintained by:** The Guillotine / Tevm team (`evmts/guillotine`).  
**Conflict-of-interest disclosure:** These benchmarks are run and published by the authors of Guillotine. We treat every peer EVM (`Kingfisher`, `evm2`, `revm`, `evmone`, `ethrex-levm`, `gevm`, `geth`) as a first-class contender, publish where peers beat Guillotine (including `evm2` LLVM on third-party warm JIT and `Kingfisher` on cold 45-workload microbenchmarks), and invite maintainers to dispute any number or submit faster compliant configurations via GitHub issues or PRs.

---

## 1. Three-Regime 1,000-Block Mainnet Replay (`26,498,000..26,498,999`, Osaka)

Replaying 1,000 contiguous Ethereum mainnet blocks (`298,346` transactions, `30.29 GGas`, `15,136` unique contracts) is our primary realistic benchmark. Every engine is measured across **three explicitly separated cache regimes** — never conflated:

1. **Cold (Empty Cache) — Primary Realistic Metric:** Starts from a completely empty bytecode analysis, dispatch schedule, and JIT cache and times all 1,000 blocks (`0..999`) on the first pass. Every one of the `15,136` contracts is encountered cold on first call. This is the hardest and most realistic test of startup, analysis, and JIT admission overhead.
2. **Realistic Warm (500-Block Prefix Warmup):** Executes blocks `0..499` untimed so the EVM's caches warm up naturally on real preceding mainnet traffic (~100 minutes of chain history), then times blocks `500..999` (`14.97 GGas`). Popular contracts (USDT, USDC, Uniswap, routers) are naturally warm; newly deployed or rare contracts in blocks `500..999` remain genuinely cold.
3. **Fully Cached (Unrealistic Ceiling):** Re-executes the exact same 1,000 blocks after a full pass over those same 1,000 blocks, so every bytecode-analysis, JIT and Keccak cache is already warm (state is reset to the pre-state before each pass). **This is NOT realistic for a live syncing validator** because real blocks continuously introduce unseen contracts; we publish it strictly as an upper-bound execution ceiling and label it `(Unrealistic)` for every engine.

> **No silent substitution:** If an engine lacks a measurement for a regime, that cell renders `—` (`null`). We never substitute warm numbers under a Cold label.

### Realism Flags (`⚠ unrealistic`) and Neutral Badges

The `⚠` flag has one meaning: **the timed number depends on the timed blocks themselves**, so a node executing blocks it has never seen cannot reproduce it. The same rule applies to every engine.

- **Flagged `⚠`: Fully Cached columns (all engines).** The same 1,000 blocks are replayed with caches warmed by those blocks.
- **Flagged `⚠`: in-sample PGO / BOLT.** The compiler or binary-layout profile was trained on blocks inside the timed range. Two `evm2` rows are flagged: their profiles were trained on blocks `26,498,000..26,498,099`, the first 100 of the 1,000 timed blocks. Cold and Fully Cached time those blocks; Realistic Warm (blocks `500..999`) does not overlap them. Training on all 1,000 blocks measured the same speed (`12.80 s` vs `12.83 s` Cold), which suggests the profile is not overfit, but no profile trained outside the timed range has been measured yet. PGO and BOLT trained on blocks outside the timed range are realistic and would not be flagged.
- **Flagged `⚠`: a cache filled from the timed blocks before the timer starts**, when the effect is not provably below noise (see section 6).
- **Not flagged: a bounded Keccak-256 cache.** It is a production configuration (see section 6). The row states the exact size in a `KC 2^N` tag.
- **Not flagged: more than one CPU core.** Real nodes have many cores. A row with a larger core budget carries a neutral `N cores` badge, is excluded from the 1-core headline tiles, and can be hidden with the `Show 1-Core Only` filter. One row uses 5 cores (`evm2` LLVM 23 JIT: 1 executing thread plus 4 background compile workers, `57.4 s` of CPU time for `11.5 s` of wall time).
- **Not flagged: harness-layering differences** that do not use information from the timed blocks (for example the `emptydb` tag, or Guillotine's `Direct-Tx` tag). They are disclosed on the row and in section 7.

`⚠ Hide Unrealistic` removes the flagged rows and the Fully Cached columns. The headline tiles rank 1-core rows that carry no flag.

---

## 2. Multi-Configuration Policy (Best-Effort Per Engine)

We never pit a hand-tuned Guillotine build against a single unoptimized peer build:
- Every EVM in the 1,000-block benchmark runs **multiple configurations** (`>= 2` per engine, e.g., Guillotine JIT `thr=2/64/256` + Adaptive T0+T1 + T1-Only + No-Fusion; Kingfisher T1 + Adaptive JIT `thr=2/64/256` + Eager JIT; `evm2` Nightly TCO + Tuned `nightly`+`mimalloc`+non-portable+Fat-LTO + Native + Stable; `revm` Native + Default; `ethrex-levm` Native + Default; `gevm` Default + `GOGC=400`; `geth` Default + `GOGC=400`).
- Each engine's own compiler flags, allocators, and runtime tuning are documented per row.

---

## 3. Hardware, Pinning & Isolation

- **Linux x86-64 Host (`nyc-01`):** Bare-metal AMD EPYC 7443P (24 cores, Zen 3, AVX2; no AVX-512), Ubuntu 24.04. Single-threaded (`1T`) runs start under `taskset -c 8` and use a 1-core budget. A host cron job resets process affinity every 2 minutes, so a `1T` process can migrate between cores during a run; the `evm2` rows added on 2026-12-05 re-pin within `0.2 s`, the other rows do not yet.
- **Core budget:** Every row is 1 core unless it carries an `N cores` badge.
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

## 6. Keccak-256 Cache Policy

- **A bounded Keccak-256 cache is a production configuration, not a realism flag.** Keccak-256 is a pure function and Solidity mapping-slot preimages repeat constantly on mainnet. `evm2`'s CLI enables `alloy-primitives`' `keccak-cache-global` (`131,072` entries, `16 MiB`, direct-mapped, inputs up to `87` bytes) and Guillotine ships the same design in `src/instructions/keccak_cache.zig` (off by default).
- **1,000-block table:** every Guillotine, Kingfisher, `revm`, `ethrex`, `gevm` and `geth` row runs with its Keccak cache **OFF**. `evm2` rows run with it OFF unless tagged `KC 2^N`, where `2^N` is the exact entry count (`KC 2^17` = 16 MiB, the `evm2` default; `KC 2^19` = 64 MiB). A `KC` row compared with a cache-OFF row is an asymmetric comparison in `evm2`'s favor; the tag states it. A Guillotine row with its own cache enabled has not been measured on this benchmark yet.
- **Cache start state:** each runner replays the blocks once, untimed, to discover the pre-state. A process-global Keccak cache keeps entries from that pass. On a direct-mapped cache this saves at most one hash per entry: at most `131,072` hashes for `KC 2^17` (under `0.4%` of the Cold pass, below run-to-run noise, not flagged) and at most `524,288` for `KC 2^19` (the same leak measured `2%` at `2^21` entries; listed in that row's `⚠` reason). The `evm2 TCO + Fat-LTO + Keccak Cache 2^17 (cold-started)` row runs discovery in a forked child, so its cache is empty at block 0. Guillotine's Keccak cache is thread-local and its runner (`bench/blocks/main.zig`, `discoverOnOwnThread`) runs discovery on a dedicated thread that exits before the Cold pass, on a VM type with the cache compiled out, so a Guillotine `--keccak-cache` run starts block 0 with an empty table.
- **Live suite and Criterion chapters:** cached and uncached configurations are shown side by side and labeled (`131k Keccak Cache` vs `Uncached`).

---

## 7. Known Asymmetries & Open Disclosures

We proactively surface known harness asymmetries rather than hiding them:
1. **Transaction-envelope boundary (favors Guillotine; tag `Direct-Tx` on every Guillotine row):** Guillotine's runner applies each transaction with a bench-side transition (`bench/blocks/main.zig`, `executeOneTx`) that does not check the sender nonce, balance, or fee caps, and sends plain transfers through `vm.plainTransfer`. `evm2`, `revm`, `ethrex`, `gevm`, `geth` and Kingfisher rows call their engine's validating transaction API. The skipped checks are a few comparisons on already-loaded data (estimated under `15 ms` per pass, under `0.2%`); this has not been measured, and a Guillotine run through a validating entry point is an open item.
2. **`evm2` LLVM 23 JIT on 1,000 blocks:** `evm2-jit` is built against the official LLVM 23.1.7 release. Its compile queue does not drain on one core, so the 1-core row is 2x slower than the `evm2` interpreter; the `5 cores` row moves compilation to 4 other cores. Guillotine's and Kingfisher's JITs compile on the executing thread and have no multi-core row.
3. **Keccak cache ON vs OFF (favors `evm2` on `KC` rows):** see section 6.
4. **Kingfisher per-block state flush (may disfavor Kingfisher):** our Kingfisher runner resets its state cache and flushes to the in-memory database at every block boundary inside the timer. The Guillotine and `evm2` runners commit per transaction and never reset. The cost has not been measured.
5. **In-memory state for every engine:** no engine reads a disk database or computes state roots in this benchmark. The `emptydb` tag on one `evm2` row removes an empty `InMemoryDB` layer under `evm2`'s own overlay (`-80 MiB` RSS, time inside noise).
6. **Untimed discovery pass:** every runner replays the blocks once before the Cold pass to find the pre-state, using a separate VM instance (Guillotine, Kingfisher) or separate bytecode objects (`evm2`), so bytecode analysis and JIT code start cold. Process-wide state (allocator, CPU caches, a global Keccak cache) carries over; section 6 bounds the Keccak effect. Guillotine's discovery thread takes its thread-local state (Keccak table, Barrett modulus cache, allocator thread cache) with it when it exits.
7. **Commit provenance:** Each chapter lists the exact commit SHA of every engine measured in that chapter. Different chapters may reflect different snapshots when hardware (e.g., M3 Max vs EPYC) or third-party suites were run at different dates.
8. **Corrections Log:** When we discover a harness bug that disadvantaged a competitor (such as `evmone-advanced` previously re-running `analyze()` on every warm call, which moved `evmone-advanced` from `~0.35×` to `0.90×` once fixed), we publish the before/after correction prominently in the Changelog & Corrections section.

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

### 4. Ultra-Realistic Regime (Pre-Compiled Canonical Mainnet Contracts)

**Intent (Production Node with AOT/Pre-JIT Hot Contract Cache):** Identical to **Cold / Realistic Warm** (cold state, cold Keccak cache, zero peeking at timed blocks, strict 0-diff parity), except every participating EVM is given the exact same public list of **32 canonical high-traffic Ethereum mainnet contracts** (`bench/blocks/ultrarealistic_contracts.json` — e.g., USDT, USDC Proxy + Impl, WETH9, Uniswap Universal Router / V2 / V3 / V4 / Permit2, ERC-4337 EntryPoint v0.6/v0.7, CoW GPv2Settlement, 1inch, 0x, Multicall3, Aave V3, Lido stETH/wstETH, WBTC, DAI, Ethena USDe/sUSDe, Seaport 1.6, Curve 3pool, Morpho Blue) derived strictly out-of-sample from historical mainnet traffic (verified on prior blocks `26,497,900..26,497,999`, where USDT + USDC alone are 44.2% of contract-target transactions). Before the timer starts, every engine is allowed to pre-analyze, pre-JIT, or AOT-compile ONLY contracts matching that list (including shared bytecode hashes like Uniswap V2/V3 pools). All other contracts compile on demand during the timed run.

---

## 9. Benchmark Hierarchy & Anti-Overfitting Protocol (2026-12-06)

To guard against **benchmark maxing and overfitting** to a narrow set of microbenchmarks or one static 1,000-block window, all benchmarks are organized into an explicit **three-tier hierarchy** (`bench/HIERARCHY.md`, `bench/hierarchy.json`):

1. **Tier 1 — Production North Star (Primary Objective):**
   - Latest-hardfork Ethereum Mainnet blocks (pinned 1,000-block Osaka **plus** freshly randomized out-of-sample mainnet windows).
   - Latest-hardfork Multi-Chain real blocks (**Tempo**, **Robinhood**, **Arbitrum One**, **Base**, and top-20 EVM chains).
   - End-to-end production host integrations in **Foundry (`forge test`)** and **Reth** (full state-root & receipts-root parity).
2. **Tier 2 — Generalization & Anti-Overfitting Breadth:**
   - **All 21 Ethereum Hardforks (`FRONTIER` → `OSAKA`) + Synthetic Future Hardforks (`AMSTERDAM` / Glamsterdam & `BOGOTA` / Hegotá)** executed head-to-head across every peer EVM (`bench/diversified/hardforks/`).
   - **Probabilistic / Randomized Block Reruns (`bench/blocks/fetch-chain-blocks.mjs --random/--sometimes-random`, `bench/blocks/generate-random-blocks.mjs`)**: benchmark reruns probabilistically sample fresh random mainnet/L2 blocks and PRNG-seeded synthetic blocks with recorded seeds so neither JIT heuristics nor caches can overfit to static windows.
   - **Manual-Only Full-Chain Historical Replay in `revm` (`bench/full-chain-revm/`)**: Genesis-to-tip historical validation gated behind dual manual confirmation (`CONFIRM_FULL_CHAIN_REPLAY=1` + `--i-know-full-chain-is-expensive`) and never triggered automatically.
3. **Tier 3 — Diagnostic, Fusion Discovery & Micro-Optimization Microscopes:**
   - **Fusion vs. Candidate-Fusion Discovery Matrix (`bench/diversified/fusions/`)**: Benchmarks all **21 implemented Guillotine fusions** alongside **76 unfused candidate fusions & common Solidity/Vyper/Yul/Solady idioms** (3.62× more candidates than actual fusions) across all peer EVMs, exposing both implemented-fusion speedups and unfused blind spots.
   - **Serverless Cold-Start & Creative One-Off Diagnostics (`bench/diversified/diagnostics/`)**: Benchmarks from-scratch EVM initialization (`--mode init`), serverless cold-boot + 1 tx (`--mode cold`), full OS process spawn cold-start, plus 30 single-subsystem diagnostics (24KB JUMPDEST/PUSH32 analysis, linear/quadratic memory & overlapping MCOPY, 64-deep dirty revert & TSTORE rollback, 512-deep recursion, 200× Multicall fanout, CREATE2 clones, LOG0–LOG4 bloom burst, unique vs repeated Keccak, cold/warm SLOAD, SSTORE refund cap, DUP16/SWAP16 churn, 8-hop DELEGATECALL diamond, caught subcall OOG).
