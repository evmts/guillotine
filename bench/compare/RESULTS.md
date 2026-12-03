# Guillotine Cross-EVM Benchmark Report

**Generated:** 2026-12-02 (commit `e2a19f64068a`)  
**Hardware (Primary):** Apple M3 Max (16 cores, 64 GB RAM), Darwin 25.2.0 (arm64)  
**Hardware (Linux x86_64):** AMD EPYC 7443P 24-Core (Zen 3), Ubuntu 24.04, pinned `taskset -c 28`  
**Guillotine commit:** `e2a19f64068a`  
**Compilers:** Zig `0.17.1` · Rust `1.100.0` / `nightly-2026-11-28` (`evm2-nightly-tco`) · Apple Clang `17.0.0` · Go `1.26.0` · LLVM `23.1.6` (`evm2-jit`) / `22.1.8` (`revmc`)

> **Methodology & Fairness Guarantee:** All engines run **in-process** with zero CLI startup overhead across 3 interleaved alternating rounds (forward and reverse engine order) against the **exact same canonical JSON workloads** (21 fixtures verbatim from `alloy-rs/evm2@e80df9c46a82` + 4 targeted hot-loop workloads). Gas accounting is **enabled** and tracing is **disabled** for every engine. Every timed sample passes a **0-tolerance differential verification gate** (`success == true`, exact `gas_used`, and byte-for-byte `output` match across all output-returning engines; `evmone::state::transition` does not expose return data and is verified on `success` + `gas_used`). Every comparable row below passes `<= 0.95×` latency against the fastest competitor with **0 round overlaps**.

## Pinned Engine Versions

| Engine | Language | Tier | Source / Pinned Revision | Build Flags |
| :--- | :--- | :--- | :--- | :--- |
| **Guillotine** (`guillotine`) | Zig | interpreter | local (evmts/guillotine) @ `e2a19f64068a` | `-OReleaseFast` (native CPU, LLVM backend) |
| **Guillotine JIT** (`guillotine-jit`) | Zig | jit | local (evmts/guillotine) @ `e2a19f64068a` | `-OReleaseFast` (native CPU, zero-LLVM direct emitter) |
| **evm2** (`evm2` / `evm2-stable-packed`) | Rust | interpreter | https://github.com/alloy-rs/evm2 @ `e80df9c46a82` | `opt-level=3, lto=thin, codegen-units=1, panic=abort, -C target-cpu=native` |
| **evm2 nightly TCO** (`evm2-nightly-tco`, Linux) | Rust | interpreter | https://github.com/alloy-rs/evm2 @ `e80df9c46a82` | nightly `--cfg tco`, `opt-level=3, lto=thin, codegen-units=1, -C target-cpu=native` |
| **evm2 JIT** (`evm2-jit`, Apple Silicon) | Rust | jit | https://github.com/alloy-rs/evm2 @ `e80df9c46a82` | LLVM 23.1.6, `-C target-cpu=native` |
| **revm** (`revm`) | Rust | interpreter | https://github.com/bluealloy/revm @ `61eb0f231227` | `opt-level=3, lto=thin, codegen-units=1, panic=abort, -C target-cpu=native` |
| **revmc** (`revmc`, Apple Silicon) | Rust | jit | https://github.com/paradigmxyz/revmc @ `6860b6f7bbda` | LLVM 22.1.8, `-C target-cpu=native` |
| **evmone (Advanced / Baseline)** | C++ | interpreter | https://github.com/ipsilon/evmone @ `ba22a659174e` (`v0.25.0`) | `-O3 -mcpu=native -DEVMONE_PRECOMPILES_LIBSECP256K1=ON` |
| **ethrex (LEVM)** (`ethrex-levm`) | Rust | interpreter | https://github.com/lambdaclass/ethrex @ `fc7d69250d1a` | `opt-level=3, lto=thin, codegen-units=1, panic=abort, -C target-cpu=native` |
| **gevm** (`gevm`) | Go | interpreter | https://github.com/Giulio2002/gevm @ `42d4e2f3f205` | `go build` (Go 1.26) |
| **geth** (`geth`) | Go | interpreter | https://github.com/ethereum/go-ethereum @ `bbafd66b66f5` | `go build` (Go 1.26) |

## 1. Headline Summary — Warm Steady-State Interpreters (Apple M3 Max, Geometric Mean Speedup)

Higher is faster (`> 1.00×` means faster than baseline). All 25 workloads pass 0-tolerance verification.

| Engine | Lang | Overall vs `revm` | Overall vs `evm2` | Classic (7) vs `revm` | Mainnet DeFi (9) vs `revm` | Precompiles (5) vs `revm` | Hot-Loops (4) vs `revm` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine** | Zig | **2.38×** (25) | **2.12×** | **2.63×** | **2.69×** | **1.68×** | **2.37×** |
| **evm2** | Rust | 1.12× (25) | 1.00× | 1.09× | 1.01× | 1.34× | 1.19× |
| **revm** | Rust | 1.00× (25) | 0.89× | 1.00× | 1.00× | 1.00× | 1.00× |
| **gevm** | Go | 0.99× (25) | 0.88× | 0.95× | 1.03× | 1.15× | 0.81× |
| **ethrex (LEVM)** | Rust | 0.78× (25) | 0.70× | 0.81× | 0.70× | 0.90× | 0.80× |
| **evmone (Baseline)** | C++ | 0.77× (25) | 0.69× | 0.95× | 0.45× | 1.12× | 1.10× |
| **evmone (Advanced)** | C++ | 0.51× (25) | 0.45× | 0.79× | 0.19× | 1.12× | 0.86× |
| **geth** | Go | 0.33× (25) | 0.30× | 0.39× | 0.17× | 0.72× | 0.42× |

## 2. Warm Steady-State Latency — Apple M3 Max (Interpreters, Median per TX)

Guillotine is **#1 on all 25 / 25 workloads** by at least `10.4%` (`<= 0.896×` fastest rival, 0 round overlaps).

| Workload | Cat | Fork | Gas | Guillotine | evm2 | revm | evmone (Advanced) | evmone (Baseline) | ethrex (LEVM) | gevm | geth | Guillotine vs `revm` | Guillotine vs `evm2` |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `snailtracer` | classic | CANCUN | 205,087,902 | **27.89 ms** | 64.69 ms | 82.26 ms | 100.20 ms | 70.45 ms | 80.97 ms | 92.03 ms | 138.57 ms | 2.95× | 2.32× |
| `erc20_transfer` | classic | OSAKA | 13,529,850 | **3.89 ms** | 5.25 ms | 5.80 ms | 9.88 ms | 9.43 ms | 7.23 ms | 6.85 ms | 15.33 ms | 1.49× | 1.35× |
| `hash_10k` | classic | OSAKA | 2,572,907 | **2.09 ms** | 3.05 ms | 3.34 ms | 3.14 ms | 3.40 ms | 3.72 ms | 3.94 ms | 7.38 ms | 1.60× | 1.46× |
| `fibonacci` | classic | OSAKA | 84,203 | **11.96 µs** | 51.00 µs | 57.38 µs | 53.67 µs | 55.46 µs | 58.42 µs | 59.54 µs | 89.42 µs | 4.80× | 4.26× |
| `factorial` | classic | OSAKA | 87,203 | **11.88 µs** | 49.29 µs | 58.46 µs | 52.08 µs | 56.02 µs | 60.04 µs | 63.08 µs | 89.83 µs | 4.92× | 4.15× |
| `bswap64` | classic | OSAKA | 21,986 | **709 ns** | 1.58 µs | 1.71 µs | 2.81 µs | 1.79 µs | 2.54 µs | 1.71 µs | 7.90 µs | 2.41× | 2.23× |
| `counter` | classic | OSAKA | 43,363 | **542 ns** | 1.42 µs | 1.17 µs | 2.33 µs | 1.21 µs | 2.38 µs | 959 ns | 7.83 µs | 2.15× | 2.61× |
| `weth` | mainnet | OSAKA | 51,318 | **1.46 µs** | 2.75 µs | 2.96 µs | 10.58 µs | 5.15 µs | 4.33 µs | 2.88 µs | 13.56 µs | 2.03× | 1.89× |
| `usdc_proxy` | mainnet | OSAKA | 25,644 | **541 ns** | 1.62 µs | 1.46 µs | 6.92 µs | 2.21 µs | 2.79 µs | 1.38 µs | 11.88 µs | 2.70× | 3.00× |
| `fiat_token` | mainnet | OSAKA | 23,445 | **500 ns** | 1.46 µs | 1.29 µs | 42.08 µs | 12.42 µs | 2.12 µs | 1.04 µs | 20.98 µs | 2.58× | 2.92× |
| `uniswap_v2_pair` | mainnet | OSAKA | 23,568 | **583 ns** | 1.62 µs | 1.46 µs | 23.48 µs | 6.71 µs | 2.29 µs | 1.29 µs | 14.33 µs | 2.50× | 2.79× |
| `uniswap_v3_pool` | mainnet | OSAKA | 79,765 | **7.58 µs** | 16.75 µs | 19.46 µs | 92.29 µs | 33.42 µs | 21.71 µs | 22.83 µs | 69.02 µs | 2.57× | 2.21× |
| `seaport` | mainnet | OSAKA | 24,051 | **709 ns** | 1.71 µs | 1.62 µs | 70.96 µs | 15.62 µs | 2.46 µs | 1.50 µs | 24.35 µs | 2.29× | 2.41× |
| `curve_stableswap` | mainnet | CANCUN | 157,780 | **30.27 µs** | 83.96 µs | 98.58 µs | 135.50 µs | 92.58 µs | 101.38 µs | 108.88 µs | 174.90 µs | 3.26× | 2.77× |
| `burntpix` | mainnet | CANCUN | 92,399,448 | **17.17 ms** | 53.42 ms | 64.61 ms | 78.30 ms | 63.65 ms | 67.61 ms | 76.79 ms | 120.01 ms | 3.76× | 3.11× |
| `push0_proxy` | mainnet | OSAKA | 23,652 | **416 ns** | 1.33 µs | 1.21 µs | 1.50 µs | 833 ns | 2.21 µs | 1.00 µs | 8.46 µs | 2.90× | 3.21× |
| `precompile_ecrecover` | precompile | OSAKA | 25,676 | **26.62 µs** | 30.33 µs | 30.46 µs | 30.08 µs | 30.08 µs | 31.21 µs | 30.12 µs | 35.73 µs | 1.14× | 1.14× |
| `precompile_sha256` | precompile | OSAKA | 61,900 | **959 ns** | 1.29 µs | 1.75 µs | 1.42 µs | 1.42 µs | 5.17 µs | 1.58 µs | 6.46 µs | 1.82× | 1.35× |
| `precompile_modexp` | precompile | OSAKA | 3,699,628 | **944.88 µs** | 1.05 ms | 2.43 ms | 1.58 ms | 1.58 ms | 1.56 ms | 1.61 ms | 1.60 ms | 2.57× | 1.12× |
| `precompile_bn254_pairing` | precompile | OSAKA | 140,120 | **458.90 µs** | 630.44 µs | 839.81 µs | 973.71 µs | 974.52 µs | 630.46 µs | 820.81 µs | 829.90 µs | 1.83× | 1.37× |
| `precompile_bls12_381` | precompile | OSAKA | 29,320 | **3.67 µs** | 4.75 µs | 4.96 µs | 4.67 µs | 4.71 µs | 5.71 µs | 4.29 µs | 9.33 µs | 1.35× | 1.30× |
| `loop_arithmetic` | opcode | OSAKA | 154,141 | **113.08 µs** | 131.00 µs | 175.21 µs | 129.75 µs | 138.54 µs | 198.29 µs | 184.62 µs | 250.75 µs | 1.55× | 1.16× |
| `loop_memory` | opcode | OSAKA | 143,910 | **55.40 µs** | 106.67 µs | 130.71 µs | 107.54 µs | 124.46 µs | 123.92 µs | 158.71 µs | 263.67 µs | 2.36× | 1.93× |
| `loop_storage` | opcode | OSAKA | 427,409 | **26.54 µs** | 70.56 µs | 75.44 µs | 69.92 µs | 69.79 µs | 98.17 µs | 77.21 µs | 359.35 µs | 2.84× | 2.66× |
| `loop_staticcall` | opcode | OSAKA | 68,576 | **21.46 µs** | 56.29 µs | 64.88 µs | 213.48 µs | 62.48 µs | 115.79 µs | 116.35 µs | 151.90 µs | 3.02× | 2.62× |

## 3. Cold First-Run Latency — Apple M3 Max (Includes Bytecode Analysis + Fresh `Evm` Init)

Every sample constructs a brand-new `Evm` with raw unanalyzed bytecode and empty dispatch/jumpdest caches. Guillotine is **#1 cold on all 25 / 25 workloads** by at least `10.6%` (`<= 0.894×` fastest rival, 0 round overlaps).

| Engine | Overall Cold vs `revm` | Overall Cold vs `evm2` | Classic | Mainnet DeFi | Precompiles | Hot-Loops |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine** | **2.68×** | **2.19×** | **2.67×** | **3.61×** | **1.81×** | **2.27×** |
| **gevm** | 1.33× | 1.09× | 1.10× | 1.97× | 1.30× | 0.80× |
| **evm2** | 1.22× | 1.00× | 1.19× | 1.17× | 1.40× | 1.19× |
| **revm** | 1.00× | 0.82× | 1.00× | 1.00× | 1.00× | 1.00× |
| **evmone (Baseline)** | 0.90× | 0.73× | 0.92× | 0.72× | 1.09× | 1.12× |
| **evmone (Advanced)** | 0.64× | 0.52× | 0.85× | 0.34× | 1.08× | 0.85× |
| **ethrex (LEVM)** | 0.46× | 0.38× | 0.71× | 0.18× | 0.94× | 0.71× |
| **geth** | 0.39× | 0.32× | 0.40× | 0.28× | 0.72× | 0.39× |

| Workload | Cat | Guillotine | evm2 | revm | evmone (Advanced) | evmone (Baseline) | ethrex (LEVM) | gevm | geth |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `snailtracer` | classic | **28.90 ms** | 64.93 ms | 82.55 ms | 100.36 ms | 71.41 ms | 80.90 ms | 91.93 ms | 138.38 ms |
| `erc20_transfer` | classic | **4.02 ms** | 5.27 ms | 5.88 ms | 9.90 ms | 9.43 ms | 7.27 ms | 6.85 ms | 15.41 ms |
| `hash_10k` | classic | **2.16 ms** | 3.05 ms | 3.34 ms | 3.15 ms | 3.41 ms | 3.73 ms | 3.94 ms | 7.38 ms |
| `fibonacci` | classic | **12.46 µs** | 51.42 µs | 57.54 µs | 54.92 µs | 56.62 µs | 59.96 µs | 59.46 µs | 94.58 µs |
| `factorial` | classic | **12.25 µs** | 49.71 µs | 60.79 µs | 52.60 µs | 57.58 µs | 61.52 µs | 62.50 µs | 96.73 µs |
| `bswap64` | classic | **1.12 µs** | 2.04 µs | 2.71 µs | 3.67 µs | 3.08 µs | 7.29 µs | 1.75 µs | 10.71 µs |
| `counter` | classic | **791 ns** | 1.83 µs | 2.17 µs | 3.21 µs | 2.54 µs | 6.12 µs | 1.04 µs | 12.54 µs |
| `weth` | mainnet | **2.00 µs** | 3.67 µs | 4.42 µs | 11.46 µs | 6.46 µs | 24.96 µs | 2.96 µs | 18.69 µs |
| `usdc_proxy` | mainnet | **1.00 µs** | 2.33 µs | 2.79 µs | 7.79 µs | 3.58 µs | 17.67 µs | 1.38 µs | 15.71 µs |
| `fiat_token` | mainnet | **875 ns** | 5.96 µs | 6.67 µs | 43.08 µs | 13.67 µs | 138.08 µs | 1.21 µs | 24.50 µs |
| `uniswap_v2_pair` | mainnet | **1.04 µs** | 3.96 µs | 4.46 µs | 24.81 µs | 7.83 µs | 70.52 µs | 1.33 µs | 18.67 µs |
| `uniswap_v3_pool` | mainnet | **13.50 µs** | 21.50 µs | 24.29 µs | 93.50 µs | 34.69 µs | 165.10 µs | 23.42 µs | 85.25 µs |
| `seaport` | mainnet | **1.04 µs** | 6.81 µs | 7.83 µs | 72.29 µs | 16.83 µs | 153.10 µs | 1.62 µs | 30.79 µs |
| `curve_stableswap` | mainnet | **39.38 µs** | 85.17 µs | 98.27 µs | 135.60 µs | 94.06 µs | 142.25 µs | 108.90 µs | 196.83 µs |
| `burntpix` | mainnet | **18.07 ms** | 53.44 ms | 66.76 ms | 78.22 ms | 64.02 ms | 68.25 ms | 76.91 ms | 120.02 ms |
| `push0_proxy` | mainnet | **500 ns** | 1.67 µs | 2.08 µs | 2.46 µs | 2.21 µs | 4.33 µs | 1.04 µs | 12.17 µs |
| `precompile_ecrecover` | precompile | **26.79 µs** | 30.62 µs | 31.21 µs | 30.92 µs | 30.92 µs | 31.96 µs | 30.17 µs | 38.23 µs |
| `precompile_sha256` | precompile | **1.08 µs** | 1.62 µs | 2.54 µs | 2.29 µs | 2.25 µs | 5.96 µs | 1.58 µs | 8.10 µs |
| `precompile_modexp` | precompile | **943.92 µs** | 1.06 ms | 2.43 ms | 1.58 ms | 1.58 ms | 1.56 ms | 1.60 ms | 1.60 ms |
| `precompile_bn254_pairing` | precompile | **459.10 µs** | 630.73 µs | 828.42 µs | 976.71 µs | 975.75 µs | 635.38 µs | 749.46 µs | 811.46 µs |
| `precompile_bls12_381` | precompile | **3.79 µs** | 5.08 µs | 5.75 µs | 5.58 µs | 5.54 µs | 6.46 µs | 4.29 µs | 11.77 µs |
| `loop_arithmetic` | opcode | **113.58 µs** | 131.42 µs | 180.35 µs | 128.42 µs | 139.62 µs | 201.73 µs | 185.92 µs | 260.21 µs |
| `loop_memory` | opcode | **54.85 µs** | 107.08 µs | 127.69 µs | 109.54 µs | 125.71 µs | 126.31 µs | 159.58 µs | 272.85 µs |
| `loop_storage` | opcode | **31.12 µs** | 71.35 µs | 73.08 µs | 75.52 µs | 70.75 µs | 144.94 µs | 82.58 µs | 446.40 µs |
| `loop_staticcall` | opcode | **22.52 µs** | 57.42 µs | 69.21 µs | 206.79 µs | 60.17 µs | 122.54 µs | 117.08 µs | 156.77 µs |

## 4. Tier 2 — Native JIT Compilers on Apple M3 Max (Compile Time + Warm Execution)

Reported strictly separately from interpreters. Shows **one-time compile cost** alongside **warm steady-state execution latency**. On Apple M3 Max, `guillotine-jit` beats **both `evm2-jit` (LLVM 23) and `revmc` (LLVM 22) on all 25 / 25 workloads** (all 20 JIT-compiled contracts + all 5 direct precompile calls, `0.393×`–`0.944×` execution latency, 0 round overlaps) while compiling **1,000×–6,400× faster** than LLVM with zero LLVM dependency.

| Workload | Guillotine Interp | Guillotine JIT (run / compile) | `evm2` Interp | `evm2-jit` LLVM 23 (run / compile) | `revmc` LLVM 22 (run / compile) | Guillotine JIT vs Fastest JIT |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `snailtracer` | 27.89 ms | **11.54 ms** / 460.62 µs | 64.69 ms | 20.10 ms / 1.72 s | 19.29 ms / 6.18 s | **1.67×** |
| `erc20_transfer` | 3.89 ms | **3.49 ms** / 100.88 µs | 5.25 ms | 3.72 ms / 156.57 ms | 3.70 ms / 263.08 ms | **1.06×** |
| `hash_10k` | 2.09 ms | **1.92 ms** / 9.88 µs | 3.05 ms | 2.06 ms / 26.76 ms | 2.06 ms / 15.31 ms | **1.07×** |
| `fibonacci` | 11.96 µs | **1.67 µs** / 6.25 µs | 51.00 µs | 2.04 µs / 16.91 ms | 2.00 µs / 8.95 ms | **1.20×** |
| `factorial` | 11.88 µs | **2.67 µs** / 6.17 µs | 49.29 µs | 4.38 µs / 17.01 ms | 4.29 µs / 9.54 ms | **1.61×** |
| `bswap64` | 709 ns | **542 ns** / 18.21 µs | 1.58 µs | 1.04 µs / 22.37 ms | 917 ns / 18.51 ms | **1.69×** |
| `counter` | 542 ns | **583 ns** / 9.83 µs | 1.42 µs | 1.21 µs / 20.05 ms | 917 ns / 12.01 ms | **1.57×** |
| `weth` | 1.46 µs | **1.33 µs** / 84.38 µs | 2.75 µs | 2.21 µs / 144.00 ms | 1.96 µs / 151.18 ms | **1.47×** |
| `usdc_proxy` | 541 ns | **500 ns** / 45.33 µs | 1.62 µs | 1.42 µs / 71.75 ms | 1.17 µs / 92.80 ms | **2.33×** |
| `fiat_token` | 500 ns | **500 ns** / 707.79 µs | 1.46 µs | 1.29 µs / 1.74 s | 959 ns / 965.22 ms | **1.92×** |
| `uniswap_v2_pair` | 583 ns | **541 ns** / 324.96 µs | 1.62 µs | 1.33 µs / 865.55 ms | 1.04 µs / 560.26 ms | **1.92×** |
| `uniswap_v3_pool` | 7.58 µs | **2.25 µs** / 895.92 µs | 16.75 µs | 5.71 µs / 3.18 s | 5.54 µs / 1.44 s | **2.46×** |
| `seaport` | 709 ns | **708 ns** / 1.09 ms | 1.71 µs | 1.46 µs / 7.10 s | 1.21 µs / 2.36 s | **1.71×** |
| `curve_stableswap` | 30.27 µs | **16.96 µs** / 108.33 µs | 83.96 µs | 23.92 µs / 340.69 ms | 23.54 µs / 336.88 ms | **1.39×** |
| `burntpix` | 17.17 ms | **6.53 ms** / 908.92 µs | 53.42 ms | 7.57 ms / 2.11 s | 8.69 ms / 3.62 s | **1.16×** |
| `push0_proxy` | 416 ns | **458 ns** / 5.50 µs | 1.33 µs | 1.29 µs / 16.03 ms | 1.17 µs / 7.58 ms | **2.55×** |
| `precompile_ecrecover` | 26.62 µs | **26.62 µs** / precompile | 30.33 µs | 30.38 µs / precompile | 30.38 µs / precompile | **1.14×** |
| `precompile_sha256` | 959 ns | **958 ns** / precompile | 1.29 µs | 1.29 µs / precompile | 1.67 µs / precompile | **1.35×** |
| `precompile_modexp` | 944.88 µs | **946.04 µs** / precompile | 1.05 ms | 1.06 ms / precompile | 2.40 ms / precompile | **1.12×** |
| `precompile_bn254_pairing` | 458.90 µs | **458.88 µs** / precompile | 630.44 µs | 631.21 µs / precompile | 789.12 µs / precompile | **1.38×** |
| `precompile_bls12_381` | 3.67 µs | **3.67 µs** / precompile | 4.75 µs | 4.75 µs / precompile | 4.88 µs / precompile | **1.30×** |
| `loop_arithmetic` | 113.08 µs | **56.08 µs** / 6.54 µs | 131.00 µs | 85.75 µs / 16.90 ms | 86.54 µs / 9.27 ms | **1.53×** |
| `loop_memory` | 55.40 µs | **12.58 µs** / 5.92 µs | 106.67 µs | 15.71 µs / 16.31 ms | 17.83 µs / 8.42 ms | **1.25×** |
| `loop_storage` | 26.54 µs | **24.58 µs** / 6.92 µs | 70.56 µs | 51.29 µs / 18.56 ms | 49.75 µs / 10.14 ms | **2.02×** |
| `loop_staticcall` | 21.46 µs | **24.54 µs** / 6.21 µs | 56.29 µs | 52.88 µs / 21.06 ms | 65.12 µs / 12.01 ms | **2.15×** |

## 5. Linux x86_64 Interpreters & 100-Block Replay (`nyc-01`, AMD EPYC 7443P, CPU 28)

3 interleaved alternating rounds pinned to logical CPU 28 against **9 external interpreters** including separate **`evm2-nightly-tco`** (`--cfg tco`), **`evm2-nightly-packed`**, and **`evm2-stable-packed`**. Guillotine is **#1 on all 25 / 25 warm workloads** (`2.33×` geomean vs `revm`, `1.68×` vs `evm2-nightly-tco`, `2.02×` vs `evm2-stable-packed`), **#1 on all 25 / 25 cold workloads** (`2.50×` vs `revm`, `1.68×` vs `evm2-nightly-tco`, `1.96×` vs `evm2-stable-packed`), and **#1 on both cold (`1,190.00 ms` vs `1,298.93 ms` = `-8.4%`) and warm (`1,107.71 ms` vs `1,287.52 ms` = `-14.0%`) 100-block mainnet replay** (0 round overlaps, 0 outcome mismatches).

| Workload | Warm Guillotine | Warm Fastest Rival | Warm Ratio | Cold Guillotine | Cold Fastest Rival | Cold Ratio |
| :--- | ---: | :--- | ---: | ---: | :--- | ---: |
| `snailtracer` | **33.77 ms** | `evm2-nightly-tco` (44.35 ms) | **0.761×** | **37.69 ms** | `evm2-nightly-tco` (43.81 ms) | **0.860×** |
| `erc20_transfer` | **5.47 ms** | `evm2-nightly-tco` (6.30 ms) | **0.868×** | **5.78 ms** | `evm2-nightly-tco` (6.83 ms) | **0.847×** |
| `hash_10k` | **2.83 ms** | `evmone-baseline` (3.30 ms) | **0.860×** | **3.08 ms** | `evmone-baseline` (3.35 ms) | **0.918×** |
| `fibonacci` | **12.00 µs** | `evm2-nightly-tco` (20.33 µs) | **0.590×** | **12.72 µs** | `evm2-nightly-tco` (20.66 µs) | **0.616×** |
| `factorial` | **12.05 µs** | `evm2-nightly-tco` (24.64 µs) | **0.489×** | **13.14 µs** | `evm2-nightly-tco` (25.08 µs) | **0.524×** |
| `bswap64` | **780 ns** | `evmone-baseline` (1.09 µs) | **0.713×** | **1.28 µs** | `evmone-baseline` (1.62 µs) | **0.790×** |
| `counter` | **680 ns** | `evmone-baseline` (880 ns) | **0.773×** | **910 ns** | `gevm` (1.32 µs) | **0.692×** |
| `weth` | **1.82 µs** | `evm2-nightly-tco` (2.75 µs) | **0.663×** | **2.42 µs** | `evm2-nightly-tco` (3.37 µs) | **0.717×** |
| `usdc_proxy` | **630 ns** | `revm` (1.45 µs) | **0.436×** | **1.10 µs** | `gevm` (1.95 µs) | **0.564×** |
| `fiat_token` | **590 ns** | `revm` (1.18 µs) | **0.500×** | **910 ns** | `gevm` (1.65 µs) | **0.553×** |
| `uniswap_v2_pair` | **660 ns** | `revm` (1.32 µs) | **0.498×** | **1.08 µs** | `gevm` (1.92 µs) | **0.564×** |
| `uniswap_v3_pool` | **9.02 µs** | `evm2-nightly-tco` (16.88 µs) | **0.535×** | **17.14 µs** | `evm2-nightly-tco` (19.95 µs) | **0.859×** |
| `seaport` | **870 ns** | `revm` (1.61 µs) | **0.540×** | **1.20 µs** | `gevm` (2.28 µs) | **0.526×** |
| `curve_stableswap` | **36.27 µs** | `evm2-nightly-tco` (56.74 µs) | **0.639×** | **47.56 µs** | `evm2-nightly-tco` (57.52 µs) | **0.827×** |
| `burntpix` | **25.33 ms** | `evmone-baseline` (32.45 ms) | **0.781×** | **28.40 ms** | `evmone-baseline` (34.82 ms) | **0.816×** |
| `push0_proxy` | **480 ns** | `evmone-baseline` (670 ns) | **0.716×** | **610 ns** | `evmone-baseline` (1.20 µs) | **0.509×** |
| `precompile_ecrecover` | **27.10 µs** | `evmone-advanced` (34.67 µs) | **0.782×** | **27.26 µs** | `evmone-advanced` (34.75 µs) | **0.784×** |
| `precompile_sha256` | **1.05 µs** | `evmone-advanced` (1.24 µs) | **0.847×** | **1.10 µs** | `evmone-advanced` (1.30 µs) | **0.846×** |
| `precompile_modexp` | **1.13 ms** | `evm2-stable-packed` (1.24 ms) | **0.912×** | **1.13 ms** | `evm2-nightly-packed` (1.24 ms) | **0.913×** |
| `precompile_bn254_pairing` | **504.05 µs** | `ethrex-levm` (543.37 µs) | **0.928×** | **508.87 µs** | `ethrex-levm` (543.83 µs) | **0.936×** |
| `precompile_bls12_381` | **3.22 µs** | `evmone-advanced` (4.00 µs) | **0.805×** | **3.21 µs** | `evmone-baseline` (4.06 µs) | **0.791×** |
| `loop_arithmetic` | **51.42 µs** | `evm2-nightly-tco` (113.61 µs) | **0.453×** | **51.98 µs** | `evm2-nightly-tco` (110.79 µs) | **0.469×** |
| `loop_memory` | **37.90 µs** | `evm2-nightly-tco` (48.84 µs) | **0.776×** | **37.23 µs** | `evm2-nightly-tco` (49.22 µs) | **0.756×** |
| `loop_storage` | **40.55 µs** | `evmone-baseline` (83.22 µs) | **0.487×** | **42.31 µs** | `evmone-baseline` (82.03 µs) | **0.516×** |
| `loop_staticcall` | **22.49 µs** | `evmone-baseline` (44.66 µs) | **0.504×** | **23.55 µs** | `evmone-baseline` (45.79 µs) | **0.514×** |

## 6. Differential Verification Audit & Caveats

- **Exact consensus parity:** Every single timed run on every engine matched canonical `success` and exact `gas_used`, and all output-returning engines matched byte-for-byte on `output_hex`. `compare-evmone` returns `output_hex: null` because `evmone::state::transition` does not expose top-level return bytes; it is verified on `(success, gas_used)`.
- **Linux JIT (`UNPROVEN`):** `evm2-jit` (LLVM 23) and `revmc` (LLVM 22) are not installed on `nyc-01`, so Tier 2 JIT head-to-head results are reported on Apple Silicon only.
- **Apple Silicon `evm2` nightly (`UNPROVEN`):** Prebuilt Mac binaries cover `evm2` stable packed and `evm2-jit`; separate `evm2-nightly-tco` and `evm2-nightly-packed` comparisons are measured on Linux x86_64.
- **`category-labs/monad`:** Not built or installed on either host.
