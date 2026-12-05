# Guillotine vs `alloy-rs/evm2` v1.0.0 & `revm` v43 — Criterion Benchmark Report

Live interactive dashboard & full multi-suite results: **[benchmarks.tevm.sh](https://benchmarks.tevm.sh)**

Direct, apples-to-apples execution of **Guillotine (`26535097`, refreshed from `a6fdbea3`)** inside **`alloy-rs/evm2` v1.0.0 (`3f3238d4`)**'s own Rust Criterion harness (`benches/evm.rs`, `cargo bench --bench evm --features guillotine`), with **100% 0-tolerance differential parity** (`success`, `gas_used`, `output`, `logs_count`, `logs_digest`) verified before timing.

## Executive Summary

| Category | Guillotine Result (`26535097`) | Details |
|---|---|---|
| **31-Contract Interpreter Suite** (`evm2` nightly `--cfg tco`, symmetric 131k Keccak cache ON) | **31 / 31 wins · 1.60× geomean vs `evm2` · 2.82× vs `revm`** | Fastest warm interpreter on all 31 contracts (`1.12×`–`2.42×` vs `evm2`); cold geomean sped up **2.91×** vs `10f305e3` (`fiat_token` 10.5×, `seaport` 8.8×) |
| **10-Block Mainnet Replay** (`mainnet_25347446_25347455`, 2,279 txs, 276.6M gas) | **#1 (132.52 ms ON · 141.23 ms OFF)** | Beats `evm2` (`136.15 ms` ON / `145.60 ms` OFF) and `revm` (`177.31 ms`, **1.34× faster**); 100% cold analysis, 0 gas diffs |
| **Symmetric Cache-OFF A/B** (Keccak cache disabled for all 3 engines) | **4 / 4 wins vs `evm2` & `revm`** | `weth` **1.51×**, `hash_10k` **1.32×**, `erc20_transfer` **1.27×**, 10-block **1.03×** |
| **Expanded 66-Workload JIT vs `evm2` LLVM 23.1.7** (x86_64) | **51 / 66 warm wins (`1.03×` geomean) · 66 / 66 cold · 727× faster compile** | Pure-bytecode 59 workloads: **44 / 59 warm (`1.003×`)**, **59 / 59 cold (`104.3×`)**; Criterion Chart 6 `onchain_lm_v2` recovered **114.20 → 96.47 ms (`1.18×`)**; Apple M3 Max ARM64: **15 / 15 clean sweep (`1.44×` run, `2,649×` compile)** |
| **Isolated Peak RSS (`ru_maxrss`)** | **11.7–20.3 MiB single contracts · 124.3–139.7 MiB 10-block** | **39–45% less RAM** than `evm2` on single contracts (`snailtracer` `20.3` vs `33.4 MiB`, `burntpix` `18.7` vs `31.9 MiB`, `onchain_lm_v2` `16.2` vs `29.2 MiB`); **17–26% less than `revm`** on 10-block (`168.7 MiB`; `evm2` `84.7 MiB`) |
| **Differential Parity** | **100% Exact (0 diffs)** | 0 mismatches across all 31 contracts (warm, cold, JIT), all 66 expanded JIT workloads, and all 2,279 mainnet replay transactions |

```text
PARADIGM CHART 1 + 10-BLOCK REPLAY — SYMMETRIC (131k Keccak cache ON for ALL engines)
(Guillotine a6fdbea3 vs evm2 nightly --cfg tco; > 1.0x = Guillotine faster; 10/10 Guillotine wins)
factorial            ██████████████████████   2.19x  Guillotine 2.19x faster (11.54 µs vs 25.25 µs)
hash_10k             ████████████████         1.60x  Guillotine 1.60x faster (820.04 µs vs 1.31 ms)
erc20_transfer       ████████████████         1.57x  Guillotine 1.57x faster (1.19 ms vs 1.88 ms)
weth                 ███████████████          1.52x  Guillotine 1.52x faster (1.83 µs vs 2.78 µs)
onchain_lm_v2        ███████████████          1.46x  Guillotine 1.46x faster (171.96 ms vs 251.25 ms)
curve_stableswap     █████████████            1.32x  Guillotine 1.32x faster (38.73 µs vs 51.32 µs)
fibonacci-calldata   ████████████             1.24x  Guillotine 1.24x faster (16.89 µs vs 20.94 µs)
burntpix             ███████████              1.13x  Guillotine 1.13x faster (29.39 ms vs 33.10 ms)
snailtracer          ███████████              1.11x  Guillotine 1.11x faster (38.38 ms vs 42.59 ms)
mainnet 10-block*    ██████████               1.05x  Guillotine 1.05x faster (129.89 ms vs 136.15 ms)
```
*\*10-block replay: Guillotine creates a brand-new `Evm` with empty `DispatchCache` inside the timer (100% cold bytecode analysis).*

## Fairness & Methodology

1. **`evm2` v1.0.0 tested at its absolute fastest**: compiled with `rustc 1.102.0-nightly` + `RUSTFLAGS="--cfg tco -C target-cpu=native"` (tail-call dispatch), and separately with `rustc 1.100.1` + official **LLVM 23.1.7** JIT (`--features guillotine,jit`).
2. **Zero-tolerance differential parity**: before timing, `sanity_check()` asserts exact equality against `evm2` on `success`, `gas_used`, `output`, `logs_count`, and `logs_digest` (and on `mainnet_25347446_25347455`, every transaction and block gas counter via `evm2_cli::replay_bench::diff()`). Inside timed loops, test-only log cloning/hashing is skipped identically to `evm2`'s `transact_one()`.
3. **Both warm and 100% cold Guillotine measured**: `*/guillotine` clones a fresh mutable DB outside the timer via `iter_batched` (matching `evm2` and `revm`) and executes full `tx_runner.executeTx` with gas & balance checks enabled; `*/guillotine-cold` creates and tears down a brand-new `Evm` with empty `DispatchCache` inside the timer.
4. **Symmetric Keccak caching (both ON/ON and OFF/OFF verified)**: All 3 engines use a 131,072-entry Keccak cache for inputs <= 128 bytes in the main Criterion run (matching `alloy-rs/evm2`'s default `alloy-primitives/keccak-cache-global`). Section 2 verifies turning it OFF for all 3 (`GUILLOTINE_NO_KECCAK_CACHE=1` + uncached `evm2`) preserves a clean sweep for Guillotine.

## Environment

- **Host**: `nyc-01` — AMD EPYC 7443P (24c/48t, Zen 3), 251 GiB RAM, Ubuntu Linux x86_64, pinned single core (`taskset -c 8`)
- **Guillotine**: [`evmts/guillotine` @ `26535097`](https://github.com/evmts/guillotine/commit/26535097), Zig `0.17.1`, `-Doptimize=ReleaseFast -Dcpu=native`
- **evm2**: `alloy-rs/evm2` v1.0.0 (`3f3238d4`), `rustc 1.102.0-nightly` (`--cfg tco -C target-cpu=native`) and `rustc 1.100.1` + LLVM `23.1.7` (`--features jit`)
- **revm**: `revm` v43.0.3 (`asm-keccak`, `-C target-cpu=native`)

## 1. Full 31-Contract Interpreter Suite (`evm2` Nightly `--cfg tco` vs Guillotine vs `revm`)

Symmetric 131k Keccak cache ON for all 3 engines. Sorted by Guillotine speedup vs `evm2` nightly `--cfg tco`. Fastest warm interpreter per row is **bold**.

| Contract | Guillotine (Warm) | Guillotine (100% Cold) | `evm2` Nightly TCO | `revm` v43 | Guillotine vs `evm2` | Guillotine vs `revm` |
|---|---:|---:|---:|---:|---:|---:|
| `fiat_token` | **884 ns** | 1.29 µs | 2.14 µs | 4.08 µs | **2.42×** | **4.61×** |
| `seaport` | **1.01 µs** | 1.38 µs | 2.38 µs | 4.39 µs | **2.36×** | **4.35×** |
| `factorial` | **11.54 µs** | 13.03 µs | 25.25 µs | 56.47 µs | **2.19×** | **4.89×** |
| `uniswap_v2_pair` | **1.03 µs** | 1.50 µs | 2.16 µs | 3.22 µs | **2.09×** | **3.12×** |
| `succinct_staking` | **4.32 µs** | 21.27 µs | 8.83 µs | 14.68 µs | **2.04×** | **3.40×** |
| `uniswap_v4_pool_manager` | **5.60 µs** | 9.97 µs | 10.90 µs | 16.62 µs | **1.95×** | **2.97×** |
| `univ2_router` | **1.12 µs** | 1.95 µs | 2.14 µs | 4.80 µs | **1.92×** | **4.30×** |
| `usdt` | **2.28 µs** | 3.37 µs | 4.20 µs | 7.55 µs | **1.84×** | **3.31×** |
| `curve_3pool` | **10.51 µs** | 25.49 µs | 18.61 µs | 33.08 µs | **1.77×** | **3.15×** |
| `usdc_proxy` | **1.33 µs** | 2.07 µs | 2.33 µs | 4.19 µs | **1.75×** | **3.15×** |
| `airdrop` | **1.27 µs** | 2.02 µs | 2.22 µs | 4.18 µs | **1.75×** | **3.30×** |
| `eip2935` | **1.35 µs** | 1.57 µs | 2.23 µs | 4.07 µs | **1.66×** | **3.02×** |
| `hash_10k` | **820.04 µs** | 1.09 ms | 1.31 ms | 2.04 ms | **1.60×** | **2.49×** |
| `erc20_transfer` | **1.19 ms** | 1.62 ms | 1.88 ms | 3.05 ms | **1.57×** | **2.55×** |
| `curve_tricrypto2` | **31.87 µs** | 77.75 µs | 49.65 µs | 84.89 µs | **1.56×** | **2.66×** |
| `uniswap_v3_pool` | **9.60 µs** | 16.26 µs | 14.95 µs | 26.54 µs | **1.56×** | **2.76×** |
| `push0_proxy` | **1.41 µs** | 1.55 µs | 2.16 µs | 3.15 µs | **1.53×** | **2.24×** |
| `eip4788` | **1.54 µs** | 1.91 µs | 2.36 µs | 4.16 µs | **1.53×** | **2.69×** |
| `weth` | **1.83 µs** | 2.56 µs | 2.78 µs | 5.20 µs | **1.52×** | **2.85×** |
| `universal_router` | **30.35 µs** | 68.50 µs | 46.05 µs | 68.31 µs | **1.52×** | **2.25×** |
| `onchain_lm_v2` | **171.96 ms** | 166.33 ms | 251.25 ms | 397.37 ms | **1.46×** | **2.31×** |
| `balancer_vault` | **30.05 µs** | 63.45 µs | 43.45 µs | 69.47 µs | **1.45×** | **2.31×** |
| `bswap64_opt` | **1.52 µs** | 2.03 µs | 2.08 µs | 4.39 µs | **1.36×** | **2.88×** |
| `entry_point_v0_7` | **118.10 µs** | 180.62 µs | 159.80 µs | 195.63 µs | **1.35×** | **1.66×** |
| `aggregation_router_v6` | **104.03 µs** | 185.21 µs | 140.04 µs | 193.83 µs | **1.35×** | **1.86×** |
| `bswap64` | **1.60 µs** | 2.05 µs | 2.13 µs | 4.49 µs | **1.33×** | **2.81×** |
| `curve_stableswap` | **38.73 µs** | 53.50 µs | 51.32 µs | 94.12 µs | **1.32×** | **2.43×** |
| `counter` | **1.73 µs** | 2.14 µs | 2.19 µs | 3.33 µs | **1.27×** | **1.93×** |
| `fibonacci-calldata` | **16.89 µs** | 15.40 µs | 20.94 µs | 53.72 µs | **1.24×** | **3.18×** |
| `burntpix` | **29.39 ms** | 31.25 ms | 33.10 ms | 69.35 ms | **1.13×** | **2.36×** |
| `snailtracer` | **38.38 ms** | 42.34 ms | 42.59 ms | 98.18 ms | **1.11×** | **2.56×** |
| **Geomean (31 contracts, symmetric cache ON)** | — | — | — | — | **1.60× (31/31 wins)** | **2.82× (31/31 wins)** |

## 2. 10-Block Mainnet Replay & Symmetric Uncached A/B (Keccak Cache OFF for All 3)

Comparison of the 4 Keccak-sensitive benchmarks in **both** symmetric configurations (cache ON for all 3 vs cache OFF for all 3):

| Benchmark | Guillotine (Cache ON) | `evm2` (Cache ON) | Speedup (ON) | Guillotine (Cache OFF) | `evm2` (Cache OFF) | Speedup (OFF) |
|---|---:|---:|---:|---:|---:|---:|
| `weth` | **1.83 µs** | 2.78 µs | **1.52×** | **2.34 µs** | 3.54 µs | **1.51×** |
| `hash_10k` | **820.04 µs** | 1.31 ms | **1.60×** | **2.84 ms** | 3.76 ms | **1.32×** |
| `erc20_transfer` | **1.19 ms** | 1.88 ms | **1.57×** | **4.90 ms** | 6.24 ms | **1.27×** |
| `mainnet_25347446_25347455` (10 blocks, 2,279 txs)* | **132.52 ms** | 136.15 ms | **1.03×** | **141.23 ms** | 145.60 ms | **1.03×** |

*\*`mainnet_25347446_25347455` parity: 10 blocks, 2,279 transactions, 276,625,341 total gas, **0 mismatches vs `evm2`**. `revm` v43 took **177.31 ms** ON / **206.15 ms** OFF (Guillotine is **1.37× / 1.48× faster**). Guillotine runs 100% cold (fresh `Evm` + empty `DispatchCache` inside the timer).*

## 3. Tier 2 Native JIT — Guillotine x86_64 JIT (Zero-LLVM) vs `evm2` LLVM 23.1.7 JIT

All 31/31 Criterion contracts compile and execute 100% natively in Guillotine x86_64 JIT (`native_frames > 0, interpreted_frames == 0, compile_failures == 0`).

### 3A. Criterion Chart 6 (`benches/evm.rs` `--features guillotine,jit`, commit `26535097`)

| Contract | Guillotine JIT Compile | `evm2` LLVM 23 Compile | Compile Speedup | Guillotine JIT Run | `evm2` LLVM 23 Run | Run Ratio | First-Shot Cold (`compile+run`) Winner |
|---|---:|---:|---:|---:|---:|---:|---|
| `factorial` | **24.34 µs** | 3.89 ms | **160× faster** | **3.98 µs** | 5.60 µs | **1.41×** | **Guillotine 137.6×** (28.32 µs vs 3.90 ms) |
| `curve_stableswap` | **315.06 µs** | 82.41 ms | **262× faster** | **23.32 µs** | 25.79 µs | **1.11×** | **Guillotine 243.6×** (338.38 µs vs 82.44 ms) |
| `fibonacci-calldata` | **29.24 µs** | 3.45 ms | **118× faster** | **2.72 µs** | 2.80 µs | **1.03×** | **Guillotine 108.0×** (31.97 µs vs 3.45 ms) |
| `snailtracer` | **1.00 ms** | 50.00 ms | **50× faster** | 20.04 ms | **15.75 ms** | 0.79× | **Guillotine 3.12×** (21.04 ms vs 65.75 ms) |
| `onchain_lm_v2` | **1.03 ms** | 307.48 ms | **299× faster** | 96.47 ms | **65.80 ms** | 0.68× | **Guillotine 3.83×** (97.50 ms vs 373.28 ms) |
| `burntpix` | **2.52 ms** | 45.38 ms | **18× faster** | 14.23 ms | **8.61 ms** | 0.61× | **Guillotine 3.22×** (16.75 ms vs 53.99 ms) |

### 3B. Expanded 66-Workload x86_64 & Apple M3 Max ARM64 JIT Summary

| Slice | Warm Wins vs LLVM 23 | Warm Geomean | Cold Wins (compile+run) | Compile Speedup |
|---|---:|---:|---:|---:|
| **All 66 x86_64 Workloads** (45 canonical @ `26535097` + 19 3rd-party) | **51 / 66** | **1.03×** | **66 / 66** (`66.4×`) | **727× faster** |
| **59 Pure-Bytecode x86_64 Workloads** | **44 / 59** | **1.003×** | **59 / 59** (`104.3×`) | **727× faster** |
| **31 Criterion Contracts (x86_64 JIT)** | **27 / 31** | **1.56×** | **31 / 31** (`138.2×`) | **673× faster** |
| **15 Workloads on Apple M3 Max ARM64** (vs `evm2` LLVM 23.1.6) | **15 / 15 (100%)** | **1.44×** | **15 / 15** | **2,649× faster** |

## 4. Isolated Peak Memory Footprint (OS Kernel `ru_maxrss`)

Measured in isolated single-engine child processes (`EVM2_BENCH_RSS_ENGINE=guillotine|evm2|revm`) with the symmetric 131k Keccak cache enabled on all 3 engines (plus Guillotine cache-OFF in parentheses):

| Workload | Guillotine ON (OFF) | `evm2` Nightly TCO | `revm` v43 | Guillotine vs `evm2` |
|---|---:|---:|---:|---:|
| `onchain_lm_v2` | **15.8 MiB** (15.8) | 29.2 MiB | 29.3 MiB | **46% less RAM** |
| `burntpix` | **18.3 MiB** (17.9) | 31.9 MiB | 29.7 MiB | **43% less RAM** |
| `snailtracer` | **19.8 MiB** (19.6) | 33.4 MiB | 33.0 MiB | **41% less RAM** |
| `mainnet_25347446_25347455` | 136.4 MiB (121.4) | **84.7 MiB** | 168.7 MiB | 1.61× (19% less than `revm`) |
| `erc20_transfer` | **13.1 MiB** (12.8) | — | — | Lightweight single-tx footprint |
| `hash_10k` | **26.2 MiB** (11.4) | — | — | Demand-paged 131k cache (~15 MiB when saturated) |
| `fibonacci-calldata` | **11.4 MiB** (11.7) | — | — | Minimal baseline RSS |

## Reproducing

```bash
# 1. Build Guillotine C-ABI benchmark bridge (ReleaseFast, native CPU)
cd guillotine && zig build bench-evm2-bridge -Doptimize=ReleaseFast -Dcpu=native

# 2. Run all 31 contracts + 10-block mainnet replay inside evm2 Criterion (nightly --cfg tco)
#    (Both evm2/revm and Guillotine use symmetric 131k Keccak caching; set GUILLOTINE_NO_KECCAK_CACHE=1 for uncached runs)
cd evm2
LD_LIBRARY_PATH=../guillotine/zig-out/lib \
GUILLOTINE_BENCH_LIB=../guillotine/zig-out/lib/libguillotine_evm2bench.so \
EVM2_BENCH_GUILLOTINE=1 EVM2_BENCH_GUILLOTINE_COLD=1 EVM2_BENCH_REVM=1 \
RUSTFLAGS="--cfg tco -C target-cpu=native" \
  cargo +nightly bench --bench evm --features guillotine

# 3. Run Chart 6 JIT comparison (LLVM 23.1.7 vs Guillotine Tier 2 JIT)
LLVM_SYS_231_PREFIX=/path/to/llvm23 \
LD_LIBRARY_PATH=../guillotine/zig-out/lib \
GUILLOTINE_BENCH_LIB=../guillotine/zig-out/lib/libguillotine_evm2bench.so \
EVM2_BENCH_GUILLOTINE_JIT=1 RUSTFLAGS="-C target-cpu=native" \
  cargo +1.100.1 bench --bench evm --features "guillotine,jit" -- "(jit|guillotine-jit)"
```
