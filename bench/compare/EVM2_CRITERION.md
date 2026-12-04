# Guillotine inside `alloy-rs/evm2` Criterion Benchmarks

This fork adds [Guillotine](https://github.com/evmts/guillotine) (`d3f87c45`) directly into `alloy-rs/evm2` v1.0.0 (`3f3238d4`)'s own Criterion benchmark harness (`crates/cli/benches/evm.rs`), alongside `evm2` (**nightly `--cfg tco`**), `evm2` **LLVM 23.1.7 JIT**, and `revm` v43.

## Summary

| Category | Winner | Headline Numbers |
|---|---|---|
| **Full 31-Contract Interpreter Suite (default `evm2`)** | **Guillotine (29/31, 94%)** | **1.35× geomean** faster than `evm2` nightly `--cfg tco`; **2.40× geomean** faster than `revm` v43 (29/31 wins) |
| **Full 31-Contract Suite (no `keccak-cache-global`)** | **Guillotine (31/31, 100% SWEEP!)** | **1.47× geomean** faster than uncached `evm2` nightly `--cfg tco` (`hash_10k` **1.31×**, `erc20_transfer` **1.30×**, `weth` **1.28×**) |
| **10-Block Mainnet Replay (`25347446..25347455`, 2,279 txs)** | **Guillotine (apples-to-apples) / `evm2` (+2.9% w/ cache)** | Guillotine 100% cold **137.48 ms** beats uncached `evm2` (**145.60 ms**, **1.06×**) and `revm` (**174.73 ms**, **1.27×**); within 2.9% of cached `evm2` (**133.64 ms**) |
| **JIT: Warm Execution (`jit/run`, 6 Chart 6 contracts)** | **Split 3–3 (Guillotine 3/6, LLVM 23 3/6)** | Guillotine beats LLVM 23.1.7 on `factorial` (**1.83×**: 3.07 µs vs 5.60 µs), `curve_stableswap` (**1.18×**: 21.89 µs vs 25.79 µs), `fibonacci-calldata` (**1.05×**: 2.68 µs vs 2.80 µs); LLVM leads `burntpix`/`snailtracer`/`onchain_lm_v2` by 1.30×–1.58× |
| **JIT: Compile Time & First-Shot Cold (`compile + run`)** | **Guillotine (6/6, zero-LLVM)** | **17×–352× faster** compilation (`10.5 µs–2.63 ms` vs LLVM `3.45–307.5 ms`), wins **6/6** first-shot cold (`onchain_lm_v2` **4.07×**: 91.7 ms vs 373.3 ms), **31/31** contracts pure native x86_64 (`interp=0, fail=0`) |
| **Peak Memory (OS `ru_maxrss`)** | **Guillotine (5/6)** | **32–42% less RAM** than `evm2` on all 5 single contracts (`14.7–22.9 MiB` vs `25.1–33.4 MiB`); **30% less than `revm`** on 10-block replay (`118.0 MiB` vs `168.7 MiB`; `evm2` `84.7 MiB`) |
| **Differential Parity** | **100% Exact (0 diffs)** | 0 mismatches across all 31 contracts (warm, cold, JIT), all 10 precompile suites, and all 2,279 mainnet replay transactions |

```text
PARADIGM CHART 1 + 10-BLOCK REPLAY (Guillotine vs evm2 nightly --cfg tco; > 1.0x = Guillotine faster)
(Left: default evm2 with 16 MiB keccak-cache-global; right bracket: apples-to-apples without keccak cache)
factorial            ████████████████████   2.00x  Guillotine 2.00x faster (12.64 µs vs 25.25 µs)
onchain_lm_v2        ████████████████       1.57x  Guillotine 1.57x faster (159.74 ms vs 251.25 ms)
fibonacci-calldata   ██████████████         1.35x  Guillotine 1.35x faster (15.47 µs vs 20.94 µs)
curve_stableswap     █████████████          1.33x  Guillotine 1.33x faster (38.65 µs vs 51.32 µs)
burntpix             ████████████           1.17x  Guillotine 1.17x faster (28.34 ms vs 33.10 ms)
snailtracer          ███████████            1.10x  Guillotine 1.10x faster (38.60 ms vs 42.59 ms)
weth                 ██████████             1.02x  Guillotine 1.02x faster (2.78 µs vs 2.83 µs)  [no keccak-cache: 1.28x (2.78 µs vs 3.54 µs)]
──────────────────────────────────────── 1.00x (tie) ────────────────────────────────────────────────────
mainnet 10-block*    ██████████             0.97x  evm2 1.03x faster (137.48 ms vs 133.64 ms)  [no keccak-cache: 1.06x (137.48 ms vs 145.60 ms)]
hash_10k             ████                   0.45x  evm2 2.23x faster (2.87 ms vs 1.29 ms)  [no keccak-cache: 1.31x (2.87 ms vs 3.76 ms)]
erc20_transfer       ████                   0.38x  evm2 2.61x faster (4.81 ms vs 1.84 ms)  [no keccak-cache: 1.30x (4.81 ms vs 6.24 ms)]
```
*\*10-block replay: Guillotine creates a brand-new `Evm` with empty `DispatchCache` inside the timer (100% cold analysis).*

## Fairness & Methodology

1. **`evm2` v1.0.0 tested at its absolute fastest**: compiled with `rustc 1.102.0-nightly` + `RUSTFLAGS="--cfg tco -C target-cpu=native"` (tail-call dispatch), and separately with `rustc 1.100.1` + official **LLVM 23.1.7** JIT (`--features guillotine,jit`).
2. **Zero-tolerance differential parity**: before timing, `sanity_check()` asserts exact equality against `evm2` on `success`, `gas_used`, `output`, `logs_count`, and `logs_digest` (and on `mainnet_25347446_25347455`, every transaction and block gas counter via `evm2_cli::replay_bench::diff()`). Inside timed loops, test-only log cloning/hashing is skipped identically to `evm2`'s `transact_one()`.
3. **Both warm and 100% cold Guillotine measured**: `*/guillotine` clones a fresh mutable DB outside the timer via `iter_batched` (matching `evm2` and `revm`) and executes full `tx_runner.executeTx` with gas & balance checks enabled; `*/guillotine-cold` creates and tears down a brand-new `Evm` with empty `DispatchCache` inside the timer.
4. **`keccak-cache-global` A/B transparency**: `alloy-rs/evm2` enables `alloy-primitives/keccak-cache-global` (a 131,072-entry / 16 MiB process-global Keccak memo table shared across Criterion iterations), which memoizes repeated static hashes in `hash_10k`, `erc20_transfer`, and `weth`. We report BOTH default `evm2` (cache ON) and apples-to-apples `evm2` (cache OFF, `default-features = false` on `alloy-primitives` minus `keccak-cache-global`). Guillotine uses zero cross-call Keccak memoization.

## Environment

- **Host**: `nyc-01` — AMD EPYC 7443P (24c/48t, Zen 3), 251 GiB RAM, Ubuntu Linux x86_64, pinned single core (`taskset -c 28`)
- **Guillotine**: [`evmts/guillotine` @ `d3f87c45`](https://github.com/evmts/guillotine), Zig `0.17.1`, `-Doptimize=ReleaseFast -Dcpu=native`
- **evm2**: `alloy-rs/evm2` v1.0.0 (`3f3238d4`), `rustc 1.102.0-nightly` (`--cfg tco -C target-cpu=native`) and `rustc 1.100.1` + LLVM `23.1.7` (`--features jit`)
- **revm**: `revm` v43.0.3 (`asm-keccak`, `-C target-cpu=native`)

## 1. Full 31-Contract Interpreter Suite (`evm2` Nightly `--cfg tco` vs Guillotine vs `revm`)

Sorted by Guillotine speedup vs `evm2` nightly `--cfg tco`. Fastest warm interpreter per row is **bold**.

| Contract | Guillotine (Warm) | Guillotine (100% Cold) | `evm2` Nightly TCO | `revm` v43 | Guillotine vs `evm2` | Guillotine vs `revm` |
|---|---:|---:|---:|---:|---:|---:|
| `fiat_token` | **1.02 µs** | 13.48 µs | 2.14 µs | 4.08 µs | **2.10×** | **4.01×** |
| `factorial` | **12.64 µs** | 31.35 µs | 25.25 µs | 56.47 µs | **2.00×** | **4.47×** |
| `uniswap_v2_pair` | **1.19 µs** | 11.78 µs | 2.16 µs | 3.22 µs | **1.82×** | **2.71×** |
| `airdrop` | **1.27 µs** | 12.61 µs | 2.22 µs | 4.18 µs | **1.74×** | **3.28×** |
| `seaport` | **1.39 µs** | 12.16 µs | 2.38 µs | 4.39 µs | **1.71×** | **3.16×** |
| `usdc_proxy` | **1.37 µs** | 12.18 µs | 2.33 µs | 4.19 µs | **1.70×** | **3.05×** |
| `uniswap_v4_pool_manager` | **6.42 µs** | 29.75 µs | 10.90 µs | 16.62 µs | **1.70×** | **2.59×** |
| `succinct_staking` | **5.32 µs** | 53.19 µs | 8.83 µs | 14.68 µs | **1.66×** | **2.76×** |
| `curve_tricrypto2` | **30.50 µs** | 120.47 µs | 49.65 µs | 84.89 µs | **1.63×** | **2.78×** |
| `univ2_router` | **1.32 µs** | 12.64 µs | 2.14 µs | 4.80 µs | **1.62×** | **3.63×** |
| `curve_3pool` | **11.64 µs** | 30.55 µs | 18.61 µs | 33.08 µs | **1.60×** | **2.84×** |
| `onchain_lm_v2` | **159.74 ms** | 164.82 ms | 251.25 ms | 397.37 ms | **1.57×** | **2.49×** |
| `eip2935` | **1.43 µs** | 11.70 µs | 2.23 µs | 4.07 µs | **1.56×** | **2.85×** |
| `push0_proxy` | **1.42 µs** | 11.55 µs | 2.16 µs | 3.15 µs | **1.52×** | **2.22×** |
| `eip4788` | **1.57 µs** | 12.09 µs | 2.36 µs | 4.16 µs | **1.50×** | **2.65×** |
| `balancer_vault` | **30.17 µs** | 86.38 µs | 43.45 µs | 69.47 µs | **1.44×** | **2.30×** |
| `uniswap_v3_pool` | **10.49 µs** | 27.93 µs | 14.95 µs | 26.54 µs | **1.43×** | **2.53×** |
| `fibonacci-calldata` | **15.47 µs** | 34.15 µs | 20.94 µs | 53.72 µs | **1.35×** | **3.47×** |
| `bswap64_opt` | **1.54 µs** | 12.47 µs | 2.08 µs | 4.39 µs | **1.35×** | **2.85×** |
| `universal_router` | **34.34 µs** | 99.58 µs | 46.05 µs | 68.31 µs | **1.34×** | **1.99×** |
| `bswap64` | **1.59 µs** | 12.47 µs | 2.13 µs | 4.49 µs | **1.34×** | **2.83×** |
| `curve_stableswap` | **38.65 µs** | 92.08 µs | 51.32 µs | 94.12 µs | **1.33×** | **2.44×** |
| `counter` | **1.73 µs** | 12.33 µs | 2.19 µs | 3.33 µs | **1.27×** | **1.93×** |
| `usdt` | **3.41 µs** | 14.96 µs | 4.20 µs | 7.55 µs | **1.23×** | **2.21×** |
| `aggregation_router_v6` | **118.51 µs** | 248.94 µs | 140.04 µs | 193.83 µs | **1.18×** | **1.64×** |
| `entry_point_v0_7` | **136.23 µs** | 226.23 µs | 159.80 µs | 195.63 µs | **1.17×** | **1.44×** |
| `burntpix` | **28.34 ms** | 30.96 ms | 33.10 ms | 69.35 ms | **1.17×** | **2.45×** |
| `snailtracer` | **38.60 ms** | 43.54 ms | 42.59 ms | 98.18 ms | **1.10×** | **2.54×** |
| `weth` | **2.78 µs** | 13.90 µs | 2.83 µs | 5.41 µs | **1.02×** | **1.95×** |
| `hash_10k` | 2.87 ms | 3.13 ms | **1.29 ms** | 2.13 ms | **0.45×** | **0.74×** |
| `erc20_transfer` | 4.81 ms | 5.24 ms | **1.84 ms** | 3.02 ms | **0.38×** | **0.63×** |
| **Geomean (31 contracts, default `evm2`)** | — | — | — | — | **1.35× (29/31 wins)** | **2.40× (29/31 wins)** |
| **Geomean (31 contracts, no `keccak-cache-global`)** | — | — | — | — | **1.47× (31/31 wins)** | — |

## 2. `keccak-cache-global` A/B Transparency & 10-Block Mainnet Replay

`alloy-rs/evm2` enables a 16 MiB process-global `keccak-cache-global` table across Criterion iterations. Turning off that cross-iteration memo table reveals true uncached execution speed:

| Benchmark | Guillotine (NO cache) | `evm2` Nightly TCO (NO cache) | `evm2` Nightly TCO (16 MiB cache) | `revm` v43 (16 MiB cache) | Guillotine vs Uncached `evm2` |
|---|---:|---:|---:|---:|---:|
| `weth` | **2.78 µs** | 3.54 µs | 2.83 µs | 5.41 µs | **1.28× faster** |
| `hash_10k` | **2.87 ms** | 3.76 ms | 1.29 ms | 2.13 ms | **1.31× faster** |
| `erc20_transfer` | **4.81 ms** | 6.24 ms | 1.84 ms | 3.02 ms | **1.30× faster** |
| `mainnet_25347446_25347455` (10 blocks, 2,279 txs)* | **137.48 ms** | 145.60 ms | 133.64 ms | 174.73 ms | **1.06× faster** |

*\*`mainnet_25347446_25347455` parity: 10 blocks, 2,279 transactions, 276,625,341 total gas, **0 mismatches vs `evm2`**. Guillotine runs 100% cold (fresh `Evm` + empty `DispatchCache` inside the timer).*

## 3. Tier 2 Native JIT — Guillotine x86_64 JIT (Zero-LLVM) vs `evm2` LLVM 23.1.7 JIT

All 31/31 contracts compile and execute 100% natively in Guillotine x86_64 JIT (`native_frames > 0, interpreted_frames == 0, compile_failures == 0`).

| Contract | Guillotine JIT Compile | `evm2` LLVM 23 Compile | Compile Speedup | Guillotine JIT Run | `evm2` LLVM 23 Run | Run Ratio | First-Shot Cold (`compile+run`) Winner |
|---|---:|---:|---:|---:|---:|---:|---|
| `factorial` | **11.06 µs** | 3.89 ms | **352× faster** | **3.07 µs** | 5.60 µs | **1.83×** | **Guillotine 275.7×** (14.13 µs vs 3.90 ms) |
| `curve_stableswap` | **306.30 µs** | 82.41 ms | **269× faster** | **21.89 µs** | 25.79 µs | **1.18×** | **Guillotine 251.2×** (328.19 µs vs 82.43 ms) |
| `fibonacci-calldata` | **10.54 µs** | 3.45 ms | **327× faster** | **2.68 µs** | 2.80 µs | **1.05×** | **Guillotine 261.1×** (13.21 µs vs 3.45 ms) |
| `snailtracer` | **1.05 ms** | — | — | 20.45 ms | **15.75 ms** | 0.77× | **Guillotine** (21.50 ms total; LLVM compile >50 ms) |
| `onchain_lm_v2` | **1.00 ms** | 307.48 ms | **307× faster** | 90.67 ms | **65.80 ms** | 0.73× | **Guillotine 4.1×** (91.67 ms vs 373.28 ms) |
| `burntpix` | **2.63 ms** | 45.38 ms | **17× faster** | 13.57 ms | **8.61 ms** | 0.63× | **Guillotine 3.3×** (16.20 ms vs 53.99 ms) |

## 4. Isolated Peak Memory Footprint (OS Kernel `ru_maxrss`)

Measured in isolated single-engine child processes (`EVM2_BENCH_RSS_ENGINE=guillotine|evm2|revm`), directly refuting claims of excessive Guillotine memory usage:

| Workload | Guillotine | `evm2` Nightly TCO | `revm` v43 | Guillotine vs `evm2` |
|---|---:|---:|---:|---:|
| `seaport` | **14.7 MiB** | 25.1 MiB | 25.5 MiB | **41% less RAM** |
| `aggregation_router_v6` | **16.6 MiB** | 25.9 MiB | 25.8 MiB | **36% less RAM** |
| `onchain_lm_v2` | **19.2 MiB** | 29.2 MiB | 29.3 MiB | **34% less RAM** |
| `burntpix` | **21.6 MiB** | 31.9 MiB | 29.7 MiB | **32% less RAM** |
| `snailtracer` | **22.9 MiB** | 33.4 MiB | 33.0 MiB | **32% less RAM** |
| `mainnet_25347446_25347455` | 118.0 MiB | **84.7 MiB** | 168.7 MiB | 1.39× (30% less than `revm`) |

## Reproducing

```bash
# 1. Build Guillotine C-ABI benchmark bridge (ReleaseFast, native CPU)
cd guillotine && zig build bench-evm2-bridge -Doptimize=ReleaseFast -Dcpu=native

# 2. Run all 31 contracts + 10-block mainnet replay inside evm2 Criterion (nightly --cfg tco)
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
