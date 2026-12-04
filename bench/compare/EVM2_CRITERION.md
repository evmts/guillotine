# Guillotine inside `alloy-rs/evm2` Criterion Benchmarks

This fork adds [Guillotine](https://github.com/evmts/guillotine) directly into `alloy-rs/evm2`'s own Criterion benchmark harness (`crates/cli/benches/evm.rs`), alongside `evm2` (both **nightly `--cfg tco`** and **stable `dispatch_match`**), `evm2` **LLVM 23.1.7 JIT**, and `revm` v43.

## Summary

| Category | Winner | Headline Numbers |
|---|---|---|
| **Full 31-Contract Interpreter Suite** | **Guillotine (26/31, 84%)** | **1.16× geomean** faster than `evm2` nightly `--cfg tco`; **2.05× geomean** faster than `revm` v43 (29/31 wins) |
| **Paradigm Chart 1 (9 Headline Workloads)** | **Guillotine (6/9 default; 7/9 w/o global keccak cache)** | Wins `factorial` (**1.82×**), `onchain_lm_v2` (**1.63×** / **1.54×** cold), `fibonacci-calldata` (**1.31×**), `curve_stableswap` (**1.31×**), `burntpix` (**1.14×** / **1.10×** cold), `snailtracer` (**1.12×** / **1.02×** cold); with `evm2`'s 16 MiB `keccak-cache-global` OFF, Guillotine also wins `hash_10k` (**1.33×**: 2.85 ms vs 3.79 ms) and `mainnet` gap drops to **2.6%** (144.8 ms vs 148.6 ms cold) |
| **10-Block Mainnet Replay (`25347446..25347455`, 2,279 txs)** | **`evm2` (by 11%)** | `evm2` nightly TCO **135.26 ms** (`evm2` stable 138.00 ms) vs Guillotine 100% cold **150.77 ms** (**1.20× faster than `revm`** at 180.70 ms) |
| **JIT: Warm Execution (`jit/run`)** | **`evm2` LLVM 23.1.7** | **2.1×–8.5× faster** steady-state warm execution (`onchain_lm_v2` 67.1 ms vs 222.9 ms, `burntpix` 8.4 ms vs 22.7 ms) |
| **JIT: Compile Time & Coverage** | **Guillotine (zero-LLVM)** | **24×–396× faster** compilation (10 µs–2.1 ms vs LLVM 3.5–324 ms), **31/31** contracts pure native x86_64 (`interp=0, fail=0`) |
| **Peak Memory (OS `ru_maxrss`)** | **Guillotine (5/6)** | **31–42% less RAM** than `evm2` on single contracts; **1.40×** `evm2` (**30% less than `revm`**) on 10-block replay — refuting "10× memory usage" |
| **Differential Parity** | **100% Exact (0 diffs)** | 0 mismatches across all 31 contracts (warm, cold, JIT), all 10 precompile suites, and all 2,279 mainnet replay transactions |

```text
PARADIGM CHART 1 + 10-BLOCK REPLAY (Guillotine vs evm2 nightly --cfg tco; > 1.0x = Guillotine faster)
factorial            ██████████████████  1.82x  Guillotine 1.82x faster (13.9 µs vs 25.3 µs)
onchain_lm_v2        ████████████████    1.63x  Guillotine 1.63x faster (156 ms vs 254 ms)  [1.54x even 100% cold]
fibonacci-calldata   █████████████       1.31x  Guillotine 1.31x faster (16.0 µs vs 21.0 µs)
curve_stableswap     █████████████       1.31x  Guillotine 1.31x faster (40.1 µs vs 52.4 µs)
burntpix             ███████████         1.14x  Guillotine 1.14x faster (29.6 ms vs 33.8 ms) [1.10x even 100% cold]
snailtracer          ███████████         1.12x  Guillotine 1.12x faster (39.2 ms vs 43.7 ms) [1.02x even 100% cold]
─────────────────────────────────────── 1.00x (tie) ──────────────────────────────────────────────────────────────
mainnet 10-block*    █████████           0.90x  evm2 1.11x faster (135 ms vs 151 ms cold; revm 181 ms)
weth                 ████████            0.80x  evm2 1.25x faster (2.74 µs vs 3.42 µs)
hash_10k             █████               0.48x  evm2 2.09x faster (1.36 ms vs 2.84 ms)
erc20_transfer       ███                 0.25x  evm2 4.01x faster (1.82 ms vs 7.29 ms)
```
*\*10-block replay: Guillotine creates a brand-new `Evm` with empty `DispatchCache` inside the timer (100% cold analysis).*

## Fairness & Methodology

Every critique raised against earlier comparisons is addressed directly in the harness:

1. **`evm2` tested at its absolute fastest**: compiled with `rustc 1.102.0-nightly` + `EVM2_DISPATCH_BACKEND=tco` (`--cfg tco`, `rust-preserve-none` tail-call dispatch), `-C target-cpu=native`, AND separately with `rustc 1.100.1` (`dispatch_match`) + official **LLVM 23.1.7** JIT (`--features jit`).
2. **Both warm and 100% zero-pre-analysis cold Guillotine measured**:
   - `*/guillotine`: matches `evm2` and `revm` (pre-state DB cloned outside the timer via `iter_batched`, full `tx_runner.executeTx` inside the timer with gas & balance checks enabled).
   - `*/guillotine-cold`: creates a brand-new `Evm` with an empty `DispatchCache`, analyzes raw bytecode from scratch, runs full `tx_runner.executeTx`, and tears down the `Evm` — **all inside the timer**.
   - `mainnet_25347446_25347455/replay/guillotine`: starts every iteration with a brand-new `Evm` and empty `DispatchCache` inside the timer (100% cold bytecode analysis across all 10 blocks / 2,279 transactions), whereas `evm2` and `revm` clone pre-analyzed `InMemoryDB` state outside the timer.
3. **Zero-tolerance differential parity**: before benchmarking, every single fixture asserts exact equality against `evm2` on `success`, `gas_used`, `output`, `logs_count`, and `logs_digest` (and on `mainnet_25347446_25347455`, every transaction and block gas counter via `evm2_cli::replay_bench::diff()`). **0 mismatches across all 42 benchmark suites (31 contracts warm/cold/JIT, 10 precompile suites, and 2,279 mainnet transactions).**
4. **Peak Memory (RSS)**: isolated single-engine child processes (`EVM2_BENCH_RSS_ENGINE=evm2|revm|guillotine|guillotine-cold`) measure OS kernel `getrusage(RUSAGE_SELF).ru_maxrss`.

## Environment

- **CPU**: AMD EPYC 7443P (24c/48t, Zen 3), Linux x86_64, pinned to single core (`taskset -c 28`)
- **`alloy-rs/evm2`**: `v1.0.0` (base commit `3f3238d4ec`)
- **`evmts/guillotine`**: `main` (`9c591b59`, Zig `0.17.1`, `-OReleaseFast -Dcpu=native`)
- **Rust toolchains**: `rustc 1.102.0-nightly` (`nightly-2026-11-28`, `EVM2_DISPATCH_BACKEND=tco`) and `rustc 1.100.1` (`dispatch_match` + official LLVM `23.1.7`)

## 1. Paradigm Chart 1 (9 Headline Workloads) + 10-Block Mainnet Replay

`Result` compares Guillotine against `evm2` nightly `--cfg tco` (warm vs warm for contracts; 100% cold vs `evm2` for 10-block replay).

| Workload | Result (vs `evm2` TCO) | `evm2` nightly `--cfg tco` | `evm2` stable (`match`) | `revm` v43 | `guillotine` (warm) | `guillotine-cold` (0 pre-analysis) |
|---|---|---:|---:|---:|---:|---:|
| `onchain_lm_v2` | **Guillotine 1.63× faster** (1.54× cold) | 253.87 ms | 258.52 ms | 409.78 ms | 156.15 ms | 164.32 ms |
| `factorial` | **Guillotine 1.82× faster** | 25.35 µs | 28.07 µs | 57.21 µs | 13.91 µs | 25.52 µs |
| `fibonacci-calldata` | **Guillotine 1.31× faster** | 21.01 µs | 23.26 µs | 55.41 µs | 16.03 µs | 25.11 µs |
| `curve_stableswap` | **Guillotine 1.31× faster** | 52.41 µs | 58.27 µs | 91.25 µs | 40.05 µs | 74.26 µs |
| `burntpix` | **Guillotine 1.14× faster** (1.10× cold) | 33.83 ms | 35.01 ms | 58.66 ms | 29.57 ms | 30.70 ms |
| `snailtracer` | **Guillotine 1.12× faster** (1.02× cold) | 43.70 ms | 44.97 ms | 94.49 ms | 39.19 ms | 42.81 ms |
| `weth` | evm2 1.25× faster | 2.74 µs | 2.94 µs | 5.15 µs | 3.42 µs | 14.79 µs |
| `hash_10k` | evm2 2.09× faster | 1.36 ms | 1.30 ms | 2.05 ms | 2.84 ms | 3.17 ms |
| `erc20_transfer` | evm2 4.01× faster | 1.82 ms | 1.98 ms | 3.12 ms | 7.29 ms | 7.62 ms |
| `mainnet_25347446_25347455` (10 blocks, 2,279 txs) | evm2 1.11× faster (Guillotine 1.20× faster than revm) | 135.26 ms | 138.00 ms | 180.70 ms | — | 150.77 ms (cold) |

### Impact of `alloy-primitives/keccak-cache-global` (16 MiB Process-Global Memoization Cache)

`alloy-rs/evm2/crates/cli/Cargo.toml` enables `alloy-primitives` with `features = ["keccak-cache-global"]`, which installs a **131,072-entry (16 MiB) process-global static cache** (`alloy-primitives/src/utils/keccak_cache.rs`) memoizing all `KECCAK256` inputs ≤ 87 bytes. Because Criterion runs each benchmark hundreds to thousands of times in the same process, `evm2` and `revm` warm this cache on iteration 1 and serve subsequent iterations from RAM rather than computing Keccak-256 — while Guillotine computes every Keccak-256 from scratch (via inlined `keccak_fast.zig`).

Removing `keccak-cache-global` from `crates/cli/Cargo.toml` (so all three engines actually compute Keccak-256 on every iteration, pinned on `taskset -c 28`):

| Workload | Result (real Keccak, no global cache) | `evm2` TCO (default, cache ON) | `evm2` TCO (cache OFF) | `revm` v43 (cache OFF) | `guillotine` (no cache) |
|---|---|---:|---:|---:|---:|
| `hash_10k` | **Guillotine 1.33× faster** (1.59× vs revm) | 1.28 ms | 3.79 ms (+195%) | 4.52 ms (+126%) | **2.85 ms** |
| `erc20_transfer` | evm2 1.17× faster (Guillotine beats revm) | 1.80 ms | 6.28 ms (+251%) | 7.37 ms (+140%) | 7.34 ms |
| `mainnet_25347446_25347455` (10 blocks, 2,279 txs) | evm2 1.03× faster (Guillotine 1.30× faster than revm) | 135.30 ms | 144.81 ms (+7.0%) | 192.81 ms (+5.8%) | 148.58 ms (cold) |

With `keccak-cache-global` disabled so both engines actually compute Keccak-256, Guillotine wins **7/9** Paradigm Chart 1 workloads and **27/31 (87%)** total contracts, and is within **2.6%** of `evm2` on 10-block mainnet replay despite running 100% cold bytecode analysis inside the timer. All headline tables above and below preserve `evm2`'s unmodified upstream `keccak-cache-global` default for strict transparency.

## 2. JIT Comparison (`evm2` LLVM 23.1.7 JIT vs Guillotine Zero-LLVM x86_64 JIT)

All 31/31 contract benchmarks compile and execute 100% natively in Guillotine's x86_64 JIT (`native_frames > 0`, `interpreted_frames = 0`, `compile_failures = 0`, 0 parity mismatches).

| Workload | Result (`jit/run` / compile) | `evm2` LLVM 23 `jit/run` | `guillotine-jit/run` | `evm2` LLVM 23 `translate + compile` | `guillotine-jit` `compile` | `guillotine` interp (warm) |
|---|---|---:|---:|---:|---:|---:|
| `fibonacci-calldata` | evm2 JIT 8.52× faster; Guillotine 337× faster compile | **2.87 µs** | 24.43 µs | 3.51 ms | 10.40 µs | 16.03 µs |
| `factorial` | evm2 JIT 5.09× faster; Guillotine 380× faster compile | **5.61 µs** | 28.56 µs | 3.93 ms | 10.36 µs | 13.91 µs |
| `snailtracer` | evm2 JIT 2.11× faster; Guillotine >22× faster compile | **15.71 ms** | 33.20 ms | >18.91 ms (translate only)* | 848.09 µs | 39.19 ms |
| `burntpix` | evm2 JIT 2.69× faster; Guillotine 24× faster compile | **8.43 ms** | 22.68 ms | 50.32 ms | 2.07 ms | 29.57 ms |
| `curve_stableswap` | evm2 JIT 1.17× faster; Guillotine 342× faster compile | **25.73 µs** | 29.98 µs | 86.11 ms | 251.65 µs | 40.05 µs |
| `onchain_lm_v2` | evm2 JIT 3.32× faster; Guillotine 397× faster compile | **67.08 ms** | 222.93 ms | 323.95 ms | 816.97 µs | 156.15 ms |
| `weth` | evm2 JIT 1.35× faster; Guillotine 220× faster compile | **2.80 µs** | 3.78 µs | 52.17 ms | 237.36 µs | 3.42 µs |
| `hash_10k` | evm2 JIT 3.57× faster; Guillotine 349× faster compile | **857.51 µs** | 3.06 ms | 7.44 ms | 21.34 µs | 2.84 ms |
| `erc20_transfer` | evm2 JIT 6.27× faster; Guillotine 238× faster compile | **1.16 ms** | 7.27 ms | 57.82 ms | 243.11 µs | 7.29 ms |

*\*Upstream `evm2` disables `snailtracer/jit/compile` benchmarking.*

## 3. Isolated Peak RSS Memory (`ru_maxrss`)

Measured in completely isolated single-engine child processes (`EVM2_BENCH_RSS_ENGINE=<engine> EVM2_BENCH_RSS_CASE=<case>`):

| Workload | Result (vs `evm2`) | `evm2` (nightly) | `revm` v43 | `guillotine` (warm) | `guillotine-cold` |
|---|---|---:|---:|---:|---:|
| `mainnet_25347446_25347455` | evm2 1.40× less RAM (Guillotine 1.42× less than revm) | 84.9 MiB | 169.0 MiB | 118.8 MiB (cold) | — |
| `onchain_lm_v2` | **Guillotine 1.53× less RAM (35% less)** | 29.0 MiB | 29.6 MiB | **18.9 MiB** | 20.3 MiB |
| `seaport` | **Guillotine 1.73× less RAM (42% less)** | 24.8 MiB | 25.5 MiB | **14.3 MiB** | 14.4 MiB |
| `snailtracer` | **Guillotine 1.45× less RAM (31% less)** | 33.1 MiB | 33.1 MiB | **22.9 MiB** | 31.1 MiB |
| `aggregation_router_v6` | **Guillotine 1.57× less RAM (36% less)** | 25.9 MiB | 25.6 MiB | **16.5 MiB** | 16.9 MiB |
| `burntpix` | **Guillotine 1.48× less RAM (33% less)** | 31.8 MiB | 29.6 MiB | **21.5 MiB** | 23.7 MiB |

## 4. Full 31-Contract Interpreter Suite (`evm2` Nightly `--cfg tco` vs `revm` v43 vs Guillotine)

- **Guillotine (warm) vs `evm2` nightly `--cfg tco`**: **26/31 wins** (84%), **1.16× geometric mean**
- **Guillotine (warm) vs `revm` v43**: **29/31 wins** (94%), **2.05× geometric mean**

| Contract | Result (vs `evm2` TCO) | `evm2` nightly `--cfg tco` | `revm` v43 | `guillotine` (warm) | `guillotine-cold` | vs `revm` |
|---|---|---:|---:|---:|---:|---:|
| `fibonacci-calldata` | **Guillotine 1.31× faster** | 21.01 µs | 55.41 µs | 16.03 µs | 25.11 µs | 3.46× |
| `factorial` | **Guillotine 1.82× faster** | 25.35 µs | 57.21 µs | 13.91 µs | 25.52 µs | 4.11× |
| `snailtracer` | **Guillotine 1.12× faster** | 43.70 ms | 94.49 ms | 39.19 ms | 42.81 ms | 2.41× |
| `weth` | evm2 1.25× faster | 2.74 µs | 5.15 µs | 3.42 µs | 14.79 µs | 1.51× |
| `hash_10k` | evm2 2.09× faster | 1.36 ms | 2.05 ms | 2.84 ms | 3.17 ms | 0.72× |
| `erc20_transfer` | evm2 4.01× faster | 1.82 ms | 3.12 ms | 7.29 ms | 7.62 ms | 0.43× |
| `burntpix` | **Guillotine 1.14× faster** | 33.83 ms | 58.66 ms | 29.57 ms | 30.70 ms | 1.98× |
| `curve_stableswap` | **Guillotine 1.31× faster** | 52.41 µs | 91.25 µs | 40.05 µs | 74.26 µs | 2.28× |
| `onchain_lm_v2` | **Guillotine 1.63× faster** | 253.87 ms | 409.78 ms | 156.15 ms | 164.32 ms | 2.62× |
| `counter` | **Guillotine 1.05× faster** | 2.14 µs | 3.48 µs | 2.04 µs | 12.80 µs | 1.70× |
| `push0_proxy` | **Guillotine 1.13× faster** | 2.09 µs | 3.84 µs | 1.86 µs | 12.18 µs | 2.07× |
| `usdc_proxy` | **Guillotine 1.33× faster** | 2.34 µs | 3.85 µs | 1.77 µs | 12.78 µs | 2.18× |
| `fiat_token` | **Guillotine 1.61× faster** | 2.09 µs | 4.07 µs | 1.30 µs | 13.95 µs | 3.14× |
| `uniswap_v2_pair` | **Guillotine 1.40× faster** | 2.17 µs | 3.82 µs | 1.55 µs | 12.13 µs | 2.47× |
| `univ2_router` | **Guillotine 1.52× faster** | 2.30 µs | 4.66 µs | 1.51 µs | 12.40 µs | 3.07× |
| `seaport` | **Guillotine 1.25× faster** | 2.22 µs | 3.86 µs | 1.77 µs | 12.66 µs | 2.18× |
| `airdrop` | **Guillotine 1.17× faster** | 2.10 µs | 4.21 µs | 1.79 µs | 12.65 µs | 2.35× |
| `bswap64` | evm2 1.01× faster | 2.01 µs | 4.45 µs | 2.03 µs | 13.12 µs | 2.20× |
| `bswap64_opt` | evm2 1.04× faster | 1.97 µs | 4.51 µs | 2.05 µs | 13.05 µs | 2.20× |
| `eip4788` | **Guillotine 1.12× faster** | 2.21 µs | 4.03 µs | 1.97 µs | 12.40 µs | 2.04× |
| `eip2935` | **Guillotine 1.17× faster** | 2.13 µs | 3.99 µs | 1.83 µs | 12.88 µs | 2.18× |
| `usdt` | **Guillotine 1.07× faster** | 4.52 µs | 7.42 µs | 4.21 µs | 15.85 µs | 1.76× |
| `universal_router` | **Guillotine 1.24× faster** | 45.07 µs | 66.01 µs | 36.45 µs | 120.23 µs | 1.81× |
| `aggregation_router_v6` | **Guillotine 1.12× faster** | 139.19 µs | 193.60 µs | 124.63 µs | 311.29 µs | 1.55× |
| `entry_point_v0_7` | **Guillotine 1.13× faster** | 158.45 µs | 195.91 µs | 140.20 µs | 226.92 µs | 1.40× |
| `uniswap_v3_pool` | **Guillotine 1.53× faster** | 15.35 µs | 24.97 µs | 10.01 µs | 26.97 µs | 2.49× |
| `uniswap_v4_pool_manager` | **Guillotine 1.41× faster** | 10.23 µs | 15.82 µs | 7.26 µs | 30.22 µs | 2.18× |
| `curve_3pool` | **Guillotine 1.55× faster** | 18.64 µs | 34.49 µs | 11.99 µs | 30.95 µs | 2.88× |
| `curve_tricrypto2` | **Guillotine 1.51× faster** | 46.86 µs | 81.10 µs | 31.12 µs | 104.73 µs | 2.61× |
| `balancer_vault` | **Guillotine 1.41× faster** | 44.04 µs | 65.10 µs | 31.13 µs | 99.84 µs | 2.09× |
| `succinct_staking` | **Guillotine 1.48× faster** | 9.10 µs | 13.22 µs | 6.14 µs | 40.08 µs | 2.15× |

## Reproducing

```bash
# 1. Build Guillotine's ReleaseFast Criterion C-ABI bridge (requires Zig 0.17.1)
git clone https://github.com/evmts/guillotine
(cd guillotine && zig build bench-evm2-bridge -Dcpu=native)

# 2. Verify zero-tolerance parity across all 42 benchmarks (including 10-block mainnet replay)
GUILLOTINE_LIB_DIR=$PWD/guillotine/zig-out/lib \
  EVM2_DISPATCH_BACKEND=tco RUSTFLAGS="-C target-cpu=native" \
  EVM2_BENCH_GUILLOTINE=1 EVM2_BENCH_GUILLOTINE_COLD=1 \
  cargo +nightly bench -p evm2-cli --features guillotine --bench evm -- --test

# 3. Run pinned Criterion benchmarks (nightly --cfg tco + revm + guillotine warm & cold)
GUILLOTINE_LIB_DIR=$PWD/guillotine/zig-out/lib \
  EVM2_DISPATCH_BACKEND=tco RUSTFLAGS="-C target-cpu=native" \
  EVM2_BENCH_REVM=1 EVM2_BENCH_GUILLOTINE=1 EVM2_BENCH_GUILLOTINE_COLD=1 \
  taskset -c 28 cargo +nightly bench -p evm2-cli --features guillotine --bench evm

# 4. Run LLVM 23.1.7 JIT vs Guillotine x86_64 JIT
GUILLOTINE_LIB_DIR=$PWD/guillotine/zig-out/lib LLVM_SYS_231_PREFIX=/path/to/llvm-23.1.7 \
  RUSTFLAGS="-C target-cpu=native" EVM2_BENCH_GUILLOTINE=1 EVM2_BENCH_GUILLOTINE_JIT=1 \
  taskset -c 28 cargo bench -p evm2-cli --features jit,guillotine --bench evm

# 5. Run isolated Peak RSS (ru_maxrss) probe
EVM2_BENCH_RSS_ENGINE=guillotine EVM2_BENCH_RSS_CASE=mainnet_25347446_25347455 \
  cargo +nightly bench -p evm2-cli --features guillotine --bench evm
```
