# Benchmarking Methodology & Fairness Protocol

**Last updated:** 2026-12-06  
**Maintained by:** The Guillotine / Tevm team (`evmts/guillotine`).  
**Conflict-of-interest disclosure:** These benchmarks are run and published by the authors of Guillotine. We treat every peer EVM (`Kingfisher`, `evm2`, `revm`, `evmone`, `ethrex-levm`, `gevm`, `geth`) as a first-class contender, publish where peers beat Guillotine (including `evm2` LLVM 23 JIT winning the 66-workload warm geometric mean overall at `1.03×` over Guillotine JIT, `1.59×` on third-party suites, and `2.18×` on diversified fusions; `evm2` Ultra-Realistic 32-contract AOT reaching `2,739 MGas/s` on 1 core; and `Kingfisher` on cold 45-workload microbenchmarks), and invite maintainers to dispute any number or submit faster compliant configurations via GitHub issues or PRs.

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
- **JIT Warm Fairness (66-Workload Suite):** Following the 2026-12-06 `evm2` fairness audit (`call_tx` zero-commit simulation matching Guillotine's `machine.simulate()`, `mimalloc`, non-`portable` ADX/BMI2 `blst`, `gmp` restored on `compare-evm2-jit`, `lto=fat`, `evm2/nightly` at `1f79389d`), we report **all cohorts** side by side:
  - Whole-engine (`66/66`, 0 parity diffs): **`evm2` LLVM 23 JIT wins warm geometric mean (`1.03×` faster than Guillotine JIT, `G/E2 = 0.969×`)** while Guillotine JIT leads raw win count (`41/66`).
  - Both-compiled bytecode intersection (`59/66`, excluding 7 precompile-only workloads): **`evm2` LLVM 23 JIT is `1.05×` faster warm (`G/E2 = 0.953×`)** (Guillotine wins `37/59`).
  - Canonical 45-workload suite (`45/45` / `38` compiled): Guillotine JIT `1.15×` warm (`32/45` wins), down from `1.50×` before fixing `evm2`'s warm `transact().commit()` and `modexp` GMP handicaps.
  - Third-party subset (`19/66`, `ipsilon` + `evm-bench`): **`evm2` LLVM 23 JIT is `1.59×` faster warm (`G/E2 = 0.629×`, `12/19` wins)**.
  - Compute-bound cohorts (`≥ 5 µs`, `≥ 20 µs`, `≥ 100 µs` compiled): **`evm2` LLVM 23 JIT leads warm geometric mean (`G/E2 = 0.957×`, `0.942×`, `0.924×`)**.
  - Cold first-run (`66/66`): Guillotine JIT wins **`66/66`** because single-pass native emission has sub-millisecond compile latency vs LLVM `-O2`.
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
1. **Transaction-envelope boundary (favors Guillotine; tag `Direct-Tx` on default Guillotine rows, now empirically measured via `--validating-tx`):** Guillotine's default runner (`bench/blocks/main.zig`, `executeOneTx`) applies each transaction with a bench-side transition that omits sender nonce, balance, and fee-cap checks and routes plain ETH transfers through `vm.plainTransfer`, whereas `evm2`, `revm`, `ethrex`, `gevm`, `geth`, and Kingfisher call their engine's validating transaction API. On 2026-12-06 we added `--validating-tx` (`executeOneTxValidating` via `evm.tx_runner.executeTxWithOptions`) and measured the exact 1,000-block cost on `nyc-01` (298,346/298,346 exact parity): **`+186.1 ms` cold (`+1.67%`, ~0.62 µs/tx; `11,133 ms` → `11,319 ms`, `2,720 → 2,676 MGas/s`)** for Guillotine T0+T1 interpreter, and **`+157.1 ms` cold (`+1.52%`; `10,310 ms` → `10,467 ms`, `2,938 → 2,894 MGas/s`)** for Guillotine JIT `thr=256`. This replaces our earlier unmeasured `< 15 ms` estimate, which understated the real cost by ~12×; both `Direct-Tx` and `--validating-tx` rows are now published side by side.
2. **`evm2` LLVM 23 JIT on 1,000 blocks (1-core tuned, 5-core async, and Ultra-Realistic 32-contract AOT):** `evm2-jit` is built against LLVM 23.1.7 (`rev 1f79389d`). With the default low hot-threshold (`thr=8`), LLVM's compile queue saturates a single core (`1,118 MGas/s`); raising the threshold to `thr=512` (KC OFF) or `thr=1024` (KC `2^17`) lifts 1-core `evm2` JIT to **`2,291 MGas/s` (KC OFF)** and **`2,666 MGas/s` (KC `2^17`)**. Under **Ultra-Realistic 32-contract AOT** (`--ultrarealistic bench/blocks/ultrarealistic_contracts.json`, pre-compiling only the same 32 public canonical contracts outside the timer), 1-core `evm2` reaches **`2,510 MGas/s` (KC OFF)** and **`2,739 MGas/s` (KC `2^17`)**. With 5 cores (`1 exec + 4 compile workers`, `thr=512`, KC `2^17`), `evm2` reaches **`2,702 MGas/s` cold / `2,898 MGas/s` warm**.
3. **Keccak cache ON vs OFF (symmetric comparison rules):** Both `evm2` (`KC 2^17`, isolated child-process discovery so the cache starts cold at block 0) and Guillotine (`--keccak-cache`, isolated discovery thread) are published with both KC OFF and KC `2^17` rows side by side.
4. **Kingfisher per-block state flush (may disfavor Kingfisher):** our Kingfisher runner resets its state cache and flushes to the in-memory database at every block boundary inside the timer. The Guillotine and `evm2` runners commit per transaction and never reset. The cost has not been measured.
5. **In-memory state for every engine:** no engine reads a disk database or computes state roots in this benchmark. As of 2026-12-06, `bench/blocks/runners/evm2` defaults to `OverlayDB(EmptyDB::default())` (removing the redundant `InMemoryDB` layer) and `mimalloc`, matching native allocator/overlay efficiency.
6. **Untimed discovery pass:** every runner replays the blocks once before the Cold pass to find the pre-state, using a separate VM instance (Guillotine, Kingfisher) or separate bytecode objects (`evm2`), so bytecode analysis and JIT code start cold. When `blocks-evm2` is built with `--features kc`, discovery automatically runs in a separate child process (`--dump-prestate`) so `alloy-primitives`' process-global Keccak cache starts 100% empty at block 0.
7. **Commit provenance & cross-window disclosure (Foundry & Reth):** Each chapter lists the exact commit SHA and measurement window of every engine. In Foundry (`forge test`), engines measured in different host-load windows (`10f305e3` vs `a6fdbea3`) are explicitly separated and accompanied by process CPU time (`cpu_s`) alongside wall time so parallelism differences (`1.7×` vs `19×`) never mislead. In Reth 100-block replay, the `evm2_jit` warm regression (`6,023 ms` warm vs `1,607 ms` cold on `9c/8w`) is flagged as a benchmark-harness anomaly under investigation rather than presented as normal warm behavior.
8. **Corrections Log (2026-12-06 `evm2` Fairness Audit):** We systematically audited and eliminated seven asymmetries that previously disadvantaged `evm2`: (a) `compare/runners/rust-evm2` previously ran `warm_db.clone() + evm.transact().commit()` inside the warm timer while Guillotine reused `machine.simulate()` — switched to reused `Evm` with `EmptyDB` + `call_tx()` (`--tx-commit` retained for explicit commit benchmarks); (b) `compare/runners/rust-evm2` and `blocks/runners/evm2` bumped from `3f3238d4` to `1f79389d` with `mimalloc`, `lto="fat"`, `evm2/nightly` feature, `asm-keccak` on `evm2-jit-runtime`, and explicit non-`portable` precompiles (`gmp`, native ADX/BMI2 `blst`, `bn254-mcl`, `p256-aws-lc-rs`), cutting `evm2-jit` `precompile_modexp` in half (`2.44 ms → 1.24 ms`); (c) `bench/evm2_criterion_bridge.zig` enabled `.clone_output = true, .clone_logs = true` symmetrically with `evm2`'s `TxResult`; (d) `bench/diversified/run-suite.mjs` and `replay-chain-blocks.mjs` wired through `assertDistinctBinaries` so `evm2` (stable) and `evm2-tco` (nightly TCO) are provenance-enforced distinct binaries; (e) `bench/blocks/runners/evm2` added `EmptyDB`, isolated child discovery under `kc`, tuned 1-core/5-core JIT flags, and `--ultrarealistic` 32-contract AOT; (f) `bench/blocks/main.zig` added `--validating-tx` to measure the exact `Direct-Tx` delta (`+186 ms` / `+1.67%`); (g) Hero Card #3 on `benchmarks.tevm.sh` corrected from Unrealistic Fully-Cached (`thr=2`, `2,956 MGas/s`) to Realistic 1-Core Cold per §1, and `bare_metal.summaries` reconciled with `suite45_x86_12`. Earlier correction: `evmone-advanced` previously re-ran `analyze()` on every warm call, moving from `~0.35×` to `0.90×` once fixed.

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
   - Latest-hardfork Ethereum Mainnet blocks (pinned 1,000-block Osaka `26,498,000..26,498,999`, fresh recent 1,000-block Osaka `26,575,000..26,575,999`, **plus** freshly randomized out-of-sample mainnet windows).
   - Latest-hardfork Multi-Chain real blocks (**Ethereum**, **Base**, **OP Mainnet**, **Arbitrum One**, **Polygon PoS**, **Gnosis**, **Avalanche C-Chain**, **Robinhood Chain**, **Tempo**, and top-20 EVM chains).
   - End-to-end production host integrations in **Foundry (`forge test`)** and **Reth** (full state-root & receipts-root parity).
2. **Tier 2 — Generalization & Anti-Overfitting Breadth:**
   - **All 21 Ethereum Hardforks (`FRONTIER` → `OSAKA`) + Synthetic Future Hardforks (`AMSTERDAM` / Glamsterdam & `BOGOTA` / Hegotá)** executed head-to-head across every peer EVM (`bench/diversified/hardforks/`).
   - **Probabilistic / Randomized Block Reruns (`bench/blocks/fetch-chain-blocks.mjs --random/--sometimes-random`, `bench/blocks/generate-random-blocks.mjs`)**: benchmark reruns probabilistically sample fresh random mainnet/L2 blocks and PRNG-seeded synthetic blocks with recorded seeds so neither JIT heuristics nor caches can overfit to static windows.
   - **Manual-Only Full-Chain Historical Replay in `revm` (`bench/full-chain-revm/`)**: Genesis-to-tip historical validation gated behind dual manual confirmation (`CONFIRM_FULL_CHAIN_REPLAY=1` + `--i-know-full-chain-is-expensive`) and never triggered automatically.
3. **Tier 3 — Diagnostic, Fusion Discovery & Micro-Optimization Microscopes:**
   - **Fusion vs. Candidate-Fusion Discovery Matrix (`bench/diversified/fusions/`)**: Benchmarks all **21 implemented Guillotine fusions** alongside **76 unfused candidate fusions & common Solidity/Vyper/Yul/Solady idioms** (3.62× more candidates than actual fusions) across all peer EVMs, exposing both implemented-fusion speedups and unfused blind spots.
   - **Serverless Cold-Start & Creative One-Off Diagnostics (`bench/diversified/diagnostics/`)**: Benchmarks from-scratch EVM initialization (`--mode init`), serverless cold-boot + 1 tx (`--mode cold`), full OS process spawn cold-start, plus 30 single-subsystem diagnostics (24KB JUMPDEST/PUSH32 analysis, linear/quadratic memory & overlapping MCOPY, 64-deep dirty revert & TSTORE rollback, 512-deep recursion, 200× Multicall fanout, CREATE2 clones, LOG0–LOG4 bloom burst, unique vs repeated Keccak, cold/warm SLOAD, SSTORE refund cap, DUP16/SWAP16 churn, 8-hop DELEGATECALL diamond, caught subcall OOG).

---

## 10. Out-of-Sample Fusion Optimization & Recent Block Expansion (2026-12-07)

To ensure superinstruction selection never overfits to a single static window, Guillotine's default 32-fusion profile (`FusionProfile.default`) was derived and validated under a strict out-of-sample protocol using `scripts/fusion-opt.py` and `guillotine-fusion-sim`:

1. **Disjoint Training & Selection Split:** Dynamic execution traces (`7.27B` Tier 1 operations across `5,000` blocks) and a 38-build Resolution IV fractional factorial design were executed strictly on out-of-sample mainnet blocks (`26,490,000..26,497,999` and `26,499,000..26,499,999`), keeping the canonical `26,498,000..26,498,999` publication window sealed until final blind confirmation.
2. **Paired Core-Swapped Confirmation & Pruning:** All candidate profiles and Wave 5 superinstructions were evaluated via interleaved core-swapped `scripts/bench-pinned.py ab` tournaments (eliminating turbo/thermal drift) across both `nyc-01` and `nyc-02` plus Apple M3 Max (ARM64), pruning 41 net-negative or low-ROI legacy handlers (including `PUSH_PUSH_INLINE` and wide `LIMBS2..4` handlers) and adding 7 formally verified (Lean 4 + Bitwuzla SMT) Wave 5 superinstructions (`DUP1_PUSH_EQ_JUMPI`, `PUSH_DUP2_INLINE`, `PUSH_DUP1_INLINE`, `CONST_FOLD5_WIDE`, `CONST_FOLD5_AND_MASK160`, `DUP_AND`, `SWAP2_SWAP1`).
3. **Recent 1,000-Block Window & 9-Chain Expansion:** Added a fresh 1,000-block mainnet Osaka window (`26,575,000..26,575,999`, `236,933` transactions, `30.40 GGas`, 0-diff receipt parity) to both `bench/blocks/bench-5core.mjs` (`26575000-26575249.json`) and live site reporting, and expanded `bench/blocks/replay-chain-blocks.mjs` from 5 chains to all 9 live-block chains (`ethereum`, `base`, `optimism`, `arbitrum`, `polygon`, `gnosis`, `avalanche`, `robinhood`, `tempo`).
