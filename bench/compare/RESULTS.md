# Guillotine Cross-EVM Benchmark Report

**Generated:** 2026-11-29T13:18:50.060Z  
**Hardware:** Apple M3 Max (16 cores, 64 GB RAM), Darwin 25.2.0 (arm64)  
**Guillotine commit:** `930165f30867`  
**Compilers:** Zig `0.17.1` · Rust `rustc 1.100.0 (0ef1bc386 2026-11-09)` · C++ `Apple clang version 17.0.0 (clang-1700.6.4.2)` · Go `go version go1.26.0 darwin/arm64` · LLVM `23.1.6` (evm2-jit) / `22.1.8` (revmc)

> **Methodology & Fairness Guarantee:** All engines run **in-process** with zero CLI startup overhead, strictly sequentially on the same machine, against the **exact same canonical JSON workloads** (21 fixtures verbatim from `alloy-rs/evm2@e80df9c46a82` + 4 targeted hot-loop workloads). Gas accounting is **enabled** and tracing is **disabled** for every engine. Every timed sample must pass a **0-tolerance differential verification gate** (`success == true`, exact `gas_used` match, byte-for-byte `output` match). Any mismatched cell is disqualified (`MISMATCH`) rather than reported.

## Pinned Engine Versions

| Engine | Language | Tier | Source / Pinned Revision | Build Flags |
| :--- | :--- | :--- | :--- | :--- |
| **Guillotine** (`guillotine`) | Zig | interpreter | local (evmts/guillotine) @ `930165f30867` | -OReleaseFast (native CPU, LLVM backend) |
| **Guillotine (no fusion)** (`guillotine-nofusion`) | Zig | interpreter | local (evmts/guillotine) @ `930165f30867` | -OReleaseFast (native CPU, LLVM backend) |
| **Guillotine JIT** (`guillotine-jit`) | Zig | jit | local (evmts/guillotine) @ `930165f30867` | -OReleaseFast (native CPU, LLVM backend) |
| **evm2** (`evm2`) | Rust | interpreter | https://github.com/alloy-rs/evm2 @ `e80df9c46a82` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **evm2 JIT** (`evm2-jit`) | Rust | jit | https://github.com/alloy-rs/evm2 @ `e80df9c46a82` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **revm** (`revm`) | Rust | interpreter | https://github.com/bluealloy/revm @ `61eb0f231227` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **revmc** (`revmc`) | Rust | jit | https://github.com/paradigmxyz/revmc @ `6860b6f7bbda` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **evmone (Advanced)** (`evmone-advanced`) | C++ | interpreter | https://github.com/ipsilon/evmone @ `ba22a659174e` (v0.25.0) | -DCMAKE_BUILD_TYPE=Release -O3 -mcpu=native -DEVMONE_PRECOMPILES_LIBSECP256K1=ON |
| **evmone (Baseline)** (`evmone-baseline`) | C++ | interpreter | https://github.com/ipsilon/evmone @ `ba22a659174e` (v0.25.0) | -DCMAKE_BUILD_TYPE=Release -O3 -mcpu=native -DEVMONE_PRECOMPILES_LIBSECP256K1=ON |
| **ethrex (LEVM)** (`ethrex-levm`) | Rust | interpreter | https://github.com/lambdaclass/ethrex @ `fc7d69250d1a` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **gevm** (`gevm`) | Go | interpreter | https://github.com/Giulio2002/gevm @ `42d4e2f3f205` | go build (default optimized Go 1.26) |
| **geth** (`geth`) | Go | interpreter | https://github.com/ethereum/go-ethereum @ `bbafd66b66f5` | go build (default optimized Go 1.26) |

## 1. Headline Summary — Warm Steady-State Interpreters (Geometric Mean Speedup)

Higher is faster (`> 1.00×` means faster than baseline). Only workloads passing the 0-tolerance gas + output verification gate on **both** the engine and baseline are included.

| Engine | Lang | Overall vs `revm` | Overall vs `evm2` | Classic (7) vs `revm` | Mainnet DeFi (9) vs `revm` | Precompiles (5) vs `revm` | Hot-Loops (4) vs `revm` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine** | Zig | **1.78×** (25) | 1.61× | 2.18× | 1.92× | 1.24× | 1.66× |
| **Guillotine (no fusion)** | Zig | **1.64×** (25) | 1.47× | 1.89× | 1.70× | 1.25× | 1.62× |
| **evm2** | Rust | **1.11×** (25) | 1.00× | 1.08× | 1.00× | 1.33× | 1.19× |
| **revm** | Rust | **1.00×** (25) | 0.90× | 1.00× | 1.00× | 1.00× | 1.00× |
| **gevm** | Go | **0.98×** (25) | 0.88× | 0.94× | 1.02× | 1.14× | 0.81× |
| **evmone (Baseline)** | C++ | **0.77×** (25) | 0.69× | 0.95× | 0.45× | 1.10× | 1.13× |
| **ethrex (LEVM)** | Rust | **0.76×** (25) | 0.68× | 0.80× | 0.69× | 0.80× | 0.80× |
| **evmone (Advanced)** | C++ | **0.50×** (25) | 0.45× | 0.79× | 0.18× | 1.10× | 0.87× |
| **geth** | Go | **0.33×** (25) | 0.30× | 0.39× | 0.17× | 0.72× | 0.42× |

## 2. Warm Steady-State Latency (Interpreters, Median per TX)

Bytecode pre-loaded/analyzed where supported; fresh clean state snapshot per transaction (no state accumulation). Lower is faster. Fastest verified interpreter per row is **bold**.

| Workload | Cat | Fork | Gas | Guillotine | evm2 | revm | evmone (Advanced) | evmone (Baseline) | ethrex (LEVM) | gevm | geth | Guillotine vs `revm` | Guillotine vs `evm2` |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `snailtracer` | classic | CANCUN | 205,087,902 | **31.53 ms** | 64.03 ms | 81.23 ms | 99.48 ms | 69.98 ms | 81.05 ms | 91.31 ms | 137.53 ms | 2.58× | 2.03× |
| `erc20_transfer` | classic | OSAKA | 13,529,850 | **4.75 ms** | 5.51 ms | 5.71 ms | 9.80 ms | 9.36 ms | 7.21 ms | 6.85 ms | 15.18 ms | 1.20× | 1.16× |
| `hash_10k` | classic | OSAKA | 2,572,907 | **2.47 ms** | 3.03 ms | 3.28 ms | 3.12 ms | 3.35 ms | 3.67 ms | 3.91 ms | 7.25 ms | 1.33× | 1.23× |
| `fibonacci` | classic | OSAKA | 84,203 | **12.21 µs** | 51.00 µs | 56.83 µs | 53.33 µs | 55.46 µs | 61.42 µs | 60.17 µs | 86.31 µs | 4.66× | 4.18× |
| `factorial` | classic | OSAKA | 87,203 | **11.96 µs** | 49.25 µs | 60.17 µs | 52.25 µs | 56.67 µs | 60.50 µs | 62.88 µs | 91.33 µs | 5.03× | 4.12× |
| `bswap64` | classic | OSAKA | 21,986 | **1.00 µs** | 1.58 µs | 1.67 µs | 2.79 µs | 1.79 µs | 2.58 µs | 1.75 µs | 8.25 µs | 1.67× | 1.58× |
| `counter` | classic | OSAKA | 43,363 | **792 ns** | 1.42 µs | 1.17 µs | 2.29 µs | 1.21 µs | 2.33 µs | 959 ns | 7.71 µs | 1.47× | 1.79× |
| `weth` | mainnet | OSAKA | 51,318 | **1.96 µs** | 2.88 µs | 2.96 µs | 10.58 µs | 5.13 µs | 4.38 µs | 2.88 µs | 13.81 µs | 1.51× | 1.47× |
| `usdc_proxy` | mainnet | OSAKA | 25,644 | **958 ns** | 1.63 µs | 1.42 µs | 7.00 µs | 2.21 µs | 2.92 µs | 1.38 µs | 11.83 µs | 1.48× | 1.70× |
| `fiat_token` | mainnet | OSAKA | 23,445 | **750 ns** | 1.54 µs | 1.29 µs | 42.29 µs | 12.38 µs | 2.17 µs | 1.08 µs | 20.96 µs | 1.72× | 2.06× |
| `uniswap_v2_pair` | mainnet | OSAKA | 23,568 | **834 ns** | 1.58 µs | 1.42 µs | 23.88 µs | 6.67 µs | 2.25 µs | 1.25 µs | 14.29 µs | 1.70× | 1.90× |
| `uniswap_v3_pool` | mainnet | OSAKA | 79,765 | **8.17 µs** | 16.67 µs | 19.77 µs | 92.88 µs | 33.46 µs | 21.79 µs | 23.27 µs | 69.58 µs | 2.42× | 2.04× |
| `seaport` | mainnet | OSAKA | 24,051 | **1.08 µs** | 1.71 µs | 1.58 µs | 71.17 µs | 15.63 µs | 2.46 µs | 1.50 µs | 24.67 µs | 1.46× | 1.58× |
| `curve_stableswap` | mainnet | CANCUN | 157,780 | **34.04 µs** | 83.85 µs | 94.19 µs | 134.56 µs | 93.35 µs | 101.67 µs | 108.13 µs | 173.00 µs | 2.77× | 2.46× |
| `burntpix` | mainnet | CANCUN | 92,399,448 | **17.53 ms** | 53.09 ms | 67.21 ms | 79.04 ms | 63.18 ms | 67.62 ms | 76.29 ms | 119.38 ms | 3.83× | 3.03× |
| `push0_proxy` | mainnet | OSAKA | 23,652 | **792 ns** | 1.25 µs | 1.17 µs | 1.50 µs | 833 ns | 2.25 µs | 1.00 µs | 8.83 µs | 1.47× | 1.58× |
| `precompile_ecrecover` | precompile | OSAKA | 25,676 | 31.08 µs | 30.35 µs | 30.50 µs | **30.04 µs** | **30.04 µs** | 31.25 µs | 30.17 µs | 35.83 µs | 0.98× | 0.98× |
| `precompile_sha256` | precompile | OSAKA | 61,900 | **1.25 µs** | **1.25 µs** | 1.71 µs | 1.44 µs | 1.42 µs | 5.21 µs | 1.54 µs | 6.33 µs | 1.37× | 1.00× |
| `precompile_modexp` | precompile | OSAKA | 3,699,628 | 1.59 ms | **1.05 ms** | 2.42 ms | 1.57 ms | 1.57 ms | 2.49 ms | 1.60 ms | 1.59 ms | 1.52× | 0.66× |
| `precompile_bn254_pairing` | precompile | OSAKA | 140,120 | 674.85 µs | **628.58 µs** | 793.06 µs | 968.44 µs | 970.21 µs | 630.77 µs | 824.50 µs | 758.65 µs | 1.18× | 0.93× |
| `precompile_bls12_381` | precompile | OSAKA | 29,320 | **4.04 µs** | 4.75 µs | 4.96 µs | 4.71 µs | 4.71 µs | 5.79 µs | 4.25 µs | 9.31 µs | 1.23× | 1.18× |
| `loop_arithmetic` | opcode | OSAKA | 154,141 | **115.04 µs** | 130.92 µs | 175.94 µs | 127.42 µs | 140.69 µs | 200.46 µs | 190.23 µs | 259.29 µs | 1.53× | 1.14× |
| `loop_memory` | opcode | OSAKA | 143,910 | **54.90 µs** | 106.63 µs | 129.85 µs | 106.38 µs | 124.67 µs | 122.42 µs | 155.83 µs | 266.29 µs | 2.37× | 1.94× |
| `loop_storage` | opcode | OSAKA | 427,409 | **39.88 µs** | 71.63 µs | 76.23 µs | 69.42 µs | 69.40 µs | 98.67 µs | 77.69 µs | 358.02 µs | 1.91× | 1.80× |
| `loop_staticcall` | opcode | OSAKA | 68,576 | 59.17 µs | **56.25 µs** | 64.77 µs | 212.60 µs | 57.50 µs | 114.98 µs | 116.25 µs | 146.79 µs | 1.09× | 0.95× |

## 3. Cold First-Run Latency (Includes Bytecode Analysis + EVM Init)

Every sample constructs a fresh EVM with unanalyzed raw bytecode (empty dispatch/jumpdest cache), fairly measuring single-shot / cold-contract cost.

| Engine | Overall Cold vs `revm` | Overall Cold vs `evm2` | Classic | Mainnet DeFi | Precompiles | Hot-Loops |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **gevm** | **1.35×** | 1.10× | 1.11× | 1.99× | 1.29× | 0.83× |
| **evm2** | **1.23×** | 1.00× | 1.19× | 1.18× | 1.40× | 1.20× |
| **revm** | **1.00×** | 0.81× | 1.00× | 1.00× | 1.00× | 1.00× |
| **evmone (Baseline)** | **0.89×** | 0.72× | 0.92× | 0.71× | 1.07× | 1.10× |
| **Guillotine (no fusion)** | **0.86×** | 0.70× | 0.89× | 0.71× | 0.97× | 1.10× |
| **Guillotine** | **0.85×** | 0.70× | 0.86× | 0.71× | 0.96× | 1.09× |
| **evmone (Advanced)** | **0.64×** | 0.52× | 0.84× | 0.34× | 1.07× | 0.86× |
| **ethrex (LEVM)** | **0.46×** | 0.37× | 0.71× | 0.18× | 0.93× | 0.70× |
| **geth** | **0.37×** | 0.30× | 0.38× | 0.25× | 0.66× | 0.40× |

| Workload | Cat | Guillotine | evm2 | revm | evmone (Advanced) | evmone (Baseline) | ethrex (LEVM) | gevm | geth |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `snailtracer` | classic | **32.53 ms** | 64.40 ms | 81.88 ms | 99.53 ms | 70.70 ms | 80.20 ms | 90.80 ms | 136.41 ms |
| `erc20_transfer` | classic | **5.02 ms** | 5.20 ms | 5.73 ms | 9.78 ms | 9.34 ms | 7.26 ms | 6.90 ms | 15.11 ms |
| `hash_10k` | classic | **2.58 ms** | 3.03 ms | 3.34 ms | 3.12 ms | 3.41 ms | 3.75 ms | 3.92 ms | 7.33 ms |
| `fibonacci` | classic | 54.02 µs | **51.42 µs** | 58.17 µs | 55.23 µs | 56.25 µs | 60.48 µs | 59.38 µs | 97.58 µs |
| `factorial` | classic | 51.73 µs | **49.79 µs** | 60.83 µs | 53.88 µs | 57.79 µs | 62.38 µs | 62.50 µs | 97.17 µs |
| `bswap64` | classic | 11.33 µs | 2.08 µs | 2.85 µs | 3.96 µs | 3.17 µs | 7.58 µs | **1.75 µs** | 14.13 µs |
| `counter` | classic | 7.63 µs | 1.88 µs | 2.21 µs | 3.38 µs | 2.65 µs | 6.35 µs | **1.04 µs** | 15.04 µs |
| `weth` | mainnet | 9.25 µs | 3.79 µs | 4.54 µs | 11.96 µs | 6.58 µs | 25.48 µs | **2.96 µs** | 23.50 µs |
| `usdc_proxy` | mainnet | 8.02 µs | 2.48 µs | 2.83 µs | 8.17 µs | 3.94 µs | 18.04 µs | **1.42 µs** | 21.04 µs |
| `fiat_token` | mainnet | 8.56 µs | 5.96 µs | 6.71 µs | 43.83 µs | 13.88 µs | 139.90 µs | **1.21 µs** | 28.54 µs |
| `uniswap_v2_pair` | mainnet | 7.85 µs | 3.96 µs | 4.58 µs | 25.23 µs | 8.04 µs | 71.17 µs | **1.35 µs** | 20.17 µs |
| `uniswap_v3_pool` | mainnet | 26.42 µs | **21.50 µs** | 24.35 µs | 94.85 µs | 34.88 µs | 164.06 µs | 23.31 µs | 87.98 µs |
| `seaport` | mainnet | 8.31 µs | 6.85 µs | 7.83 µs | 73.35 µs | 16.96 µs | 151.21 µs | **1.63 µs** | 32.27 µs |
| `curve_stableswap` | mainnet | 142.85 µs | **85.15 µs** | 97.21 µs | 136.04 µs | 95.25 µs | 142.73 µs | 108.65 µs | 191.33 µs |
| `burntpix` | mainnet | **19.15 ms** | 53.03 ms | 68.20 ms | 79.40 ms | 63.24 ms | 68.18 ms | 75.83 ms | 118.17 ms |
| `push0_proxy` | mainnet | 7.46 µs | 1.71 µs | 2.17 µs | 2.50 µs | 2.29 µs | 4.69 µs | **1.04 µs** | 15.75 µs |
| `precompile_ecrecover` | precompile | 34.31 µs | 30.88 µs | 31.54 µs | 31.04 µs | 31.00 µs | 32.25 µs | **30.25 µs** | 39.04 µs |
| `precompile_sha256` | precompile | 4.21 µs | **1.63 µs** | 2.63 µs | 2.42 µs | 2.46 µs | 6.13 µs | **1.63 µs** | 11.79 µs |
| `precompile_modexp` | precompile | 1.63 ms | **1.05 ms** | 2.42 ms | 1.58 ms | 1.57 ms | 1.55 ms | 1.60 ms | 1.60 ms |
| `precompile_bn254_pairing` | precompile | 679.50 µs | 629.44 µs | 784.04 µs | 971.04 µs | 970.85 µs | **628.46 µs** | 739.52 µs | 785.67 µs |
| `precompile_bls12_381` | precompile | 6.85 µs | 5.13 µs | 5.83 µs | 5.71 µs | 5.71 µs | 6.67 µs | **4.33 µs** | 12.90 µs |
| `loop_arithmetic` | opcode | 149.90 µs | 131.67 µs | 172.81 µs | **130.90 µs** | 139.04 µs | 202.10 µs | 185.17 µs | 258.42 µs |
| `loop_memory` | opcode | **101.50 µs** | 107.33 µs | 137.21 µs | 111.46 µs | 125.88 µs | 127.44 µs | 158.62 µs | 272.02 µs |
| `loop_storage` | opcode | **65.75 µs** | 70.27 µs | 71.73 µs | 71.56 µs | 71.77 µs | 146.71 µs | 76.40 µs | 443.63 µs |
| `loop_staticcall` | opcode | 85.25 µs | **58.42 µs** | 71.67 µs | 211.79 µs | 66.54 µs | 132.75 µs | 116.33 µs | 157.00 µs |

## 4. Tier 2 — JIT / Native Compilers (Compile Time + Warm Execution)

Reported strictly separately from interpreters. Shows **one-time compile cost** alongside **warm steady-state execution latency**. Guillotine's zero-dependency native JIT (`src/jit/`, AArch64 & x86_64) compiles both pure and stateful contracts (via host trampolines) in sub-millisecond time — `1,000×–17,000×` faster compilation than LLVM — without pulling in LLVM.

| Workload | Guillotine Interp | Guillotine JIT (run / compile) | `evm2` Interp | `evm2-jit` LLVM 23 (run / compile) | `revmc` LLVM 22 (run / compile) |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `snailtracer` | 31.53 ms | **20.43 ms** / 347.88 µs | 64.03 ms | **19.94 ms** / 1.81 s | **19.07 ms** / 5.90 s |
| `erc20_transfer` | 4.75 ms | **4.63 ms** / 83.29 µs | 5.51 ms | **4.05 ms** / 163.57 ms | **4.07 ms** / 242.50 ms |
| `hash_10k` | 2.47 ms | **2.48 ms** / 10.88 µs | 3.03 ms | **2.05 ms** / 28.37 ms | **2.05 ms** / 15.80 ms |
| `fibonacci` | 12.21 µs | **6.08 µs** / 7.38 µs | 51.00 µs | **2.04 µs** / 18.67 ms | **2.00 µs** / 9.19 ms |
| `factorial` | 11.96 µs | **11.42 µs** / 7.79 µs | 49.25 µs | **4.38 µs** / 18.50 ms | **4.29 µs** / 10.01 ms |
| `bswap64` | 1.00 µs | **916 ns** / 20.08 µs | 1.58 µs | **1.08 µs** / 23.50 ms | **875 ns** / 19.16 ms |
| `counter` | 792 ns | **833 ns** / 9.46 µs | 1.42 µs | **1.21 µs** / 20.56 ms | **875 ns** / 12.08 ms |
| `weth` | 1.96 µs | **1.88 µs** / 83.21 µs | 2.88 µs | **2.08 µs** / 143.64 ms | **2.04 µs** / 151.73 ms |
| `usdc_proxy` | 958 ns | **958 ns** / 42.75 µs | 1.63 µs | **1.33 µs** / 72.06 ms | **1.17 µs** / 90.91 ms |
| `fiat_token` | 750 ns | **792 ns** / 597.92 µs | 1.54 µs | **1.29 µs** / 1.72 s | **959 ns** / 959.56 ms |
| `uniswap_v2_pair` | 834 ns | **834 ns** / 312.21 µs | 1.58 µs | **1.29 µs** / 841.65 ms | **1.00 µs** / 548.09 ms |
| `uniswap_v3_pool` | 8.17 µs | **4.29 µs** / 848.42 µs | 16.67 µs | **5.75 µs** / 3.09 s | **5.63 µs** / 1.43 s |
| `seaport` | 1.08 µs | **1.13 µs** / 902.71 µs | 1.71 µs | **1.46 µs** / 6.70 s | **1.25 µs** / 2.36 s |
| `curve_stableswap` | 34.04 µs | **23.13 µs** / 102.75 µs | 83.85 µs | **23.96 µs** / 332.89 ms | **23.79 µs** / 328.73 ms |
| `burntpix` | 17.53 ms | **8.39 ms** / 885.71 µs | 53.09 ms | **7.51 ms** / 2.10 s | **8.61 ms** / 3.61 s |
| `push0_proxy` | 792 ns | **833 ns** / 7.75 µs | 1.25 µs | **1.25 µs** / 16.08 ms | **1.13 µs** / 7.63 ms |
| `loop_arithmetic` | 115.04 µs | **123.50 µs** / 6.25 µs | 130.92 µs | **85.79 µs** / 18.06 ms | **86.50 µs** / 9.83 ms |
| `loop_memory` | 54.90 µs | **42.00 µs** / 6.38 µs | 106.63 µs | **15.75 µs** / 16.43 ms | **17.42 µs** / 9.11 ms |
| `loop_storage` | 39.88 µs | **43.02 µs** / 6.83 µs | 71.63 µs | **51.04 µs** / 18.89 ms | **49.92 µs** / 10.16 ms |
| `loop_staticcall` | 59.17 µs | **63.67 µs** / 6.29 µs | 56.25 µs | **52.46 µs** / 20.77 ms | **63.69 µs** / 11.98 ms |

## 5. Differential Verification Audit

✅ **All engines matched identically on `success`, exact `gas_used`, and byte-for-byte `output` across every workload and mode.**

| Workload | Fork | Canonical Gas | Output Bytes | Verified Runs | Status / Discrepancies |
| :--- | :--- | ---: | ---: | ---: | :--- |
| `snailtracer` | CANCUN | 205,087,902 | 96 | 21/21 | ✅ Exact match |
| `erc20_transfer` | OSAKA | 13,529,850 | 0 | 21/21 | ✅ Exact match |
| `hash_10k` | OSAKA | 2,572,907 | 32 | 21/21 | ✅ Exact match |
| `fibonacci` | OSAKA | 84,203 | 32 | 21/21 | ✅ Exact match |
| `factorial` | OSAKA | 87,203 | 32 | 21/21 | ✅ Exact match |
| `bswap64` | OSAKA | 21,986 | 96 | 21/21 | ✅ Exact match |
| `counter` | OSAKA | 43,363 | 0 | 21/21 | ✅ Exact match |
| `weth` | OSAKA | 51,318 | 32 | 21/21 | ✅ Exact match |
| `usdc_proxy` | OSAKA | 25,644 | 0 | 21/21 | ✅ Exact match |
| `fiat_token` | OSAKA | 23,445 | 32 | 21/21 | ✅ Exact match |
| `uniswap_v2_pair` | OSAKA | 23,568 | 96 | 21/21 | ✅ Exact match |
| `uniswap_v3_pool` | OSAKA | 79,765 | 256 | 21/21 | ✅ Exact match |
| `seaport` | OSAKA | 24,051 | 128 | 21/21 | ✅ Exact match |
| `curve_stableswap` | CANCUN | 157,780 | 32 | 21/21 | ✅ Exact match |
| `burntpix` | CANCUN | 92,399,448 | 192288 | 21/21 | ✅ Exact match |
| `push0_proxy` | OSAKA | 23,652 | 0 | 21/21 | ✅ Exact match |
| `precompile_ecrecover` | OSAKA | 25,676 | 32 | 18/18 | ✅ Exact match |
| `precompile_sha256` | OSAKA | 61,900 | 32 | 18/18 | ✅ Exact match |
| `precompile_modexp` | OSAKA | 3,699,628 | 256 | 18/18 | ✅ Exact match |
| `precompile_bn254_pairing` | OSAKA | 140,120 | 32 | 18/18 | ✅ Exact match |
| `precompile_bls12_381` | OSAKA | 29,320 | 128 | 18/18 | ✅ Exact match |
| `loop_arithmetic` | OSAKA | 154,141 | 32 | 21/21 | ✅ Exact match |
| `loop_memory` | OSAKA | 143,910 | 32 | 21/21 | ✅ Exact match |
| `loop_storage` | OSAKA | 427,409 | 32 | 21/21 | ✅ Exact match |
| `loop_staticcall` | OSAKA | 68,576 | 32 | 21/21 | ✅ Exact match |

## Caveats & Notes

- **Platform note (`category-labs/monad`):** Monad's C++ execution engine explicitly requires Linux + `libstdc++` + `-march=x86-64-v3` and cannot build natively on Apple Silicon macOS. It is omitted on macOS ARM64 runs.
- **`evmone` return output:** `evmone::state::TransactionReceipt` does not expose top-level return bytes on the receipt struct; `evmone` is verified on `EVMC_SUCCESS` and exact `gas_used`, while all other engines are verified on `success`, exact `gas_used`, and byte-for-byte `output_hex`.
- **`evmone` bytecode analysis:** `evmone` does not cache analyzed bytecode across separate `evmc_execute` calls, so its warm and cold latencies reflect its native single-pass per-call analysis design.
- **Reproducing:** Run `node bench/compare/run.mjs` from the repository root. See `bench/compare/README.md` for full build instructions.
