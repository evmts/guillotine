# Guillotine Cross-EVM Benchmark Report

**Generated:** 2026-12-04T18:50:45.283387+00:00  
**Hardware:** AMD EPYC 7443P 24-Core Processor (48 cores, 251.6 GB RAM), Linux 7.0.0-38-generic (x64)  
**Guillotine commit:** `a6fdbea38547`  
**Compilers:** Zig `0.17.1` · Rust `rustc 1.98.0 (88d9e12ae 2026-08-18)` · C++ `unknown` · Go `unknown` · LLVM `unknown` (evm2-jit) / `unknown` (revmc)

> **Methodology & Fairness Guarantee:** All engines run **in-process** with zero CLI startup overhead, strictly sequentially on the same machine, against the **exact same canonical JSON workloads** (45 canonical workloads: real mainnet & precompile fixtures from `alloy-rs/evm2@3f3238d4ec87` + targeted hot-loop & critique-addressing stress workloads, with per-process Peak RSS `ru_maxrss`). Gas accounting is **enabled** and tracing is **disabled** for every engine. Every timed sample must pass a **0-tolerance differential verification gate** (`success == true`, exact `gas_used` match, byte-for-byte `output` match). Any mismatched cell is disqualified (`MISMATCH`) rather than reported.

## evm2 interpreter build provenance

- **evm2 stable** — `1.100.1`, rustc 1.100.1 (20ddd0171 2026-11-25), Cargo cfg `dispatch_match`, binary SHA-256 `b2a33e3ce62046136b0498b05f93ee22c5dc821f7a87943fb255fec53d126647`.
- **evm2 nightly** — `nightly-2026-12-03`, rustc 1.102.0-nightly (064405c5f 2026-12-02), Cargo cfg `tco`, binary SHA-256 `60a0d6918e33b168b1ae680d366b66961189ac1894c95d2973a5221f0801e184`.

## Pinned Engine Versions

| Engine | Language | Tier | Source / Pinned Revision | Build Flags |
| :--- | :--- | :--- | :--- | :--- |
| **Guillotine** (`guillotine`) | Zig | interpreter | local (evmts/guillotine) @ `a6fdbea38547` | -OReleaseFast (native CPU, LLVM backend) |
| **Guillotine (no fusion)** (`guillotine-nofusion`) | Zig | interpreter | local (evmts/guillotine) @ `a6fdbea38547` | -OReleaseFast (native CPU, LLVM backend) |
| **Guillotine JIT** (`guillotine-jit`) | Zig | jit | local (evmts/guillotine) @ `a6fdbea38547` | -OReleaseFast (native CPU, LLVM backend) |
| **evm2 stable** (`evm2`) | Rust | interpreter | https://github.com/alloy-rs/evm2 @ `3f3238d4ec87` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **evm2 nightly** (`evm2-nightly`) | Rust | interpreter | https://github.com/alloy-rs/evm2 @ `3f3238d4ec87` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **evm2 JIT** (`evm2-jit`) | Rust | jit | https://github.com/alloy-rs/evm2 @ `3f3238d4ec87` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **revm** (`revm`) | Rust | interpreter | https://github.com/bluealloy/revm @ `61eb0f231227` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **revmc** (`revmc`) | Rust | jit | https://github.com/paradigmxyz/revmc @ `6860b6f7bbda` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **evmone (Advanced)** (`evmone-advanced`) | C++ | interpreter | https://github.com/ipsilon/evmone @ `ba22a659174e` (v0.25.0) | -DCMAKE_BUILD_TYPE=Release -O3 -mcpu=native -DEVMONE_PRECOMPILES_LIBSECP256K1=ON |
| **evmone (Baseline)** (`evmone-baseline`) | C++ | interpreter | https://github.com/ipsilon/evmone @ `ba22a659174e` (v0.25.0) | -DCMAKE_BUILD_TYPE=Release -O3 -mcpu=native -DEVMONE_PRECOMPILES_LIBSECP256K1=ON |
| **ethrex (LEVM)** (`ethrex-levm`) | Rust | interpreter | https://github.com/lambdaclass/ethrex @ `fc7d69250d1a` | opt-level=3, lto=thin, codegen-units=1, panic=abort, RUSTFLAGS='-C target-cpu=native' |
| **gevm** (`gevm`) | Go | interpreter | https://github.com/Giulio2002/gevm @ `42d4e2f3f205` | go build (default optimized Go 1.26) |
| **geth** (`geth`) | Go | interpreter | https://github.com/ethereum/go-ethereum @ `bbafd66b66f5` | go build (default optimized Go 1.26) |

## 1. Headline Summary — Warm Steady-State Interpreters (Geometric Mean Speedup)

Higher is faster (`> 1.00×` means faster than baseline). Only workloads passing the 0-tolerance gas + output verification gate on **both** the engine and baseline are included.

| Engine | Lang | Overall vs `revm` | Overall vs `evm2` | Classic vs `revm` | Mainnet DeFi vs `revm` | Precompiles vs `revm` | Hot-Loops vs `revm` | Stress/Critique vs `revm` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine** | Zig | **2.33×** (45) | **1.63×** | 2.50× | 2.22× | 2.02× | 3.76× | 2.10× |
| **evm2 nightly** | Rust | **1.43×** (45) | 1.00× | 1.59× | 1.35× | 1.68× | 1.71× | 1.09× |
| **evm2 stable** | Rust | **1.43×** (45) | 1.00× | 1.50× | 1.37× | 1.69× | 1.68× | 1.09× |
| **revm** | Rust | **1.00×** (45) | 0.70× | 1.00× | 1.00× | 1.00× | 1.00× | 1.00× |

## 2. Warm Steady-State Latency (Interpreters, Median per TX)

Bytecode pre-loaded/analyzed where supported; fresh clean state snapshot per transaction (no state accumulation). Lower is faster. Fastest verified interpreter per row is **bold**.

| Workload | Cat | Fork | Gas | Guillotine | evm2 stable | evm2 nightly | revm | Guillotine vs `revm` | Guillotine vs `evm2` |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `snailtracer` | classic | CANCUN | 205,087,902 | **35.45 ms** | 48.11 ms | 44.25 ms | 105.03 ms | 2.96× | 1.25× |
| `erc20_transfer` | classic | OSAKA | 13,529,850 | **4.94 ms** | 6.40 ms | 6.32 ms | 8.29 ms | 1.68× | 1.28× |
| `hash_10k` | classic | OSAKA | 2,572,907 | **2.78 ms** | 3.80 ms | 3.79 ms | 4.46 ms | 1.61× | 1.36× |
| `fibonacci` | classic | OSAKA | 84,203 | **14.17 µs** | 21.80 µs | 20.32 µs | 50.70 µs | 3.58× | 1.43× |
| `factorial` | classic | OSAKA | 87,203 | **11.08 µs** | 27.44 µs | 24.83 µs | 57.00 µs | 5.14× | 2.24× |
| `bswap64` | classic | OSAKA | 21,986 | **800 ns** | 1.30 µs | 1.31 µs | 1.75 µs | 2.19× | 1.64× |
| `counter` | classic | OSAKA | 43,363 | **675 ns** | 1.31 µs | 1.35 µs | 1.24 µs | 1.83× | 2.01× |
| `weth` | mainnet | OSAKA | 51,318 | **1.85 µs** | 2.68 µs | 2.62 µs | 3.18 µs | 1.72× | 1.42× |
| `usdc_proxy` | mainnet | OSAKA | 25,644 | **640 ns** | 1.45 µs | 1.42 µs | 1.39 µs | 2.17× | 2.22× |
| `fiat_token` | mainnet | OSAKA | 23,445 | **575 ns** | 1.27 µs | 1.31 µs | 1.21 µs | 2.10× | 2.28× |
| `uniswap_v2_pair` | mainnet | OSAKA | 23,568 | **680 ns** | 1.41 µs | 1.47 µs | 1.40 µs | 2.06× | 2.16× |
| `uniswap_v3_pool` | mainnet | OSAKA | 79,765 | **10.46 µs** | 16.56 µs | 16.59 µs | 28.05 µs | 2.68× | 1.59× |
| `seaport` | mainnet | OSAKA | 24,051 | **900 ns** | 1.58 µs | 1.63 µs | 2.08 µs | 2.31× | 1.81× |
| `curve_stableswap` | mainnet | CANCUN | 157,780 | **40.10 µs** | 58.05 µs | 57.15 µs | 124.44 µs | 3.10× | 1.43× |
| `burntpix` | mainnet | CANCUN | 92,399,448 | **26.19 ms** | 38.02 ms | 36.65 ms | 78.24 ms | 2.99× | 1.40× |
| `push0_proxy` | mainnet | OSAKA | 23,652 | **450 ns** | 1.39 µs | 1.40 µs | 1.54 µs | 3.43× | 3.11× |
| `precompile_ecrecover` | precompile | OSAKA | 25,676 | **26.09 µs** | 35.03 µs | 34.90 µs | 37.53 µs | 1.44× | 1.34× |
| `precompile_sha256` | precompile | OSAKA | 61,900 | **920 ns** | 1.33 µs | 1.38 µs | 1.51 µs | 1.64× | 1.50× |
| `precompile_modexp` | precompile | OSAKA | 3,699,628 | 1.25 ms | **1.24 ms** | 1.24 ms | 2.60 ms | 2.08× | 0.99× |
| `precompile_bn254_pairing` | precompile | OSAKA | 140,120 | **513.46 µs** | 637.73 µs | 635.58 µs | 1.18 ms | 2.29× | 1.24× |
| `precompile_bls12_381` | precompile | OSAKA | 29,320 | **3.22 µs** | 4.26 µs | 4.36 µs | 4.36 µs | 1.35× | 1.35× |
| `precompile_kzg` | precompile | OSAKA | 73,988 | **803.60 µs** | 826.22 µs | 827.67 µs | 1.19 ms | 1.48× | 1.03× |
| `precompile_p256verify` | precompile | OSAKA | 30,460 | **46.99 µs** | 48.62 µs | 49.20 µs | 280.74 µs | 5.97× | 1.05× |
| `onchain_lm_v2` | mainnet | CANCUN | 456,640,284 | **170.83 ms** | 255.46 ms | 245.41 ms | 414.81 ms | 2.43× | 1.44× |
| `aggregation_router_v6` | mainnet | OSAKA | 321,324 | **123.92 µs** | 170.44 µs | 162.17 µs | 213.02 µs | 1.72× | 1.31× |
| `universal_router` | mainnet | OSAKA | 116,932 | **35.96 µs** | 50.45 µs | 50.84 µs | 68.12 µs | 1.89× | 1.41× |
| `entry_point_v0_7` | mainnet | OSAKA | 251,245 | **132.24 µs** | 180.69 µs | 181.91 µs | 216.83 µs | 1.64× | 1.38× |
| `curve_tricrypto2` | mainnet | OSAKA | 100,307 | **33.56 µs** | 47.68 µs | 50.85 µs | 95.57 µs | 2.85× | 1.52× |
| `balancer_vault` | mainnet | OSAKA | 77,348 | **32.95 µs** | 46.68 µs | 45.63 µs | 66.65 µs | 2.02× | 1.38× |
| `succinct_staking` | mainnet | OSAKA | 49,735 | **5.50 µs** | 7.76 µs | 8.12 µs | 11.52 µs | 2.09× | 1.48× |
| `uniswap_v4_pool_manager` | mainnet | OSAKA | 100,521 | 10.37 µs | **9.79 µs** | 11.40 µs | 14.35 µs | 1.38× | 1.10× |
| `curve_3pool` | mainnet | OSAKA | 55,057 | **12.98 µs** | 18.91 µs | 19.76 µs | 38.37 µs | 2.96× | 1.52× |
| `usdt` | mainnet | OSAKA | 41,285 | **2.95 µs** | 4.64 µs | 4.63 µs | 5.45 µs | 1.85× | 1.57× |
| `univ2_router` | mainnet | OSAKA | 22,601 | **790 ns** | 1.43 µs | 1.49 µs | 1.92 µs | 2.42× | 1.88× |
| `airdrop` | mainnet | OSAKA | 23,435 | **590 ns** | 1.31 µs | 1.38 µs | 1.23 µs | 2.08× | 2.34× |
| `bswap64_opt` | classic | OSAKA | 21,836 | **770 ns** | 1.61 µs | 1.26 µs | 2.02 µs | 2.63× | 1.64× |
| `loop_arithmetic` | opcode | OSAKA | 154,141 | **50.03 µs** | 111.01 µs | 113.58 µs | 169.98 µs | 3.40× | 2.27× |
| `loop_memory` | opcode | OSAKA | 143,910 | **36.31 µs** | 51.79 µs | 48.86 µs | 128.88 µs | 3.55× | 1.35× |
| `loop_storage` | opcode | OSAKA | 427,409 | **24.23 µs** | 77.01 µs | 80.90 µs | 140.54 µs | 5.80× | 3.34× |
| `loop_staticcall` | opcode | OSAKA | 68,576 | **22.20 µs** | 55.09 µs | 51.31 µs | 63.26 µs | 2.85× | 2.31× |
| `cold_large_contract` | stress | OSAKA | 21,036 | **420 ns** | 885 ns | 940 ns | 930 ns | 2.21× | 2.24× |
| `loop_keccak_unique` | stress | OSAKA | 199,200 | **511.26 µs** | 682.64 µs | 687.69 µs | 734.33 µs | 1.44× | 1.35× |
| `loop_transient_storage` | stress | OSAKA | 540,116 | **81.05 µs** | 127.19 µs | 129.88 µs | 188.62 µs | 2.33× | 1.60× |
| `deep_call_revert` | stress | OSAKA | 745,513 | **13.50 µs** | 68.90 µs | 65.74 µs | 71.37 µs | 5.29× | 4.87× |
| `loop_create2_deploy` | stress | OSAKA | 1,103,743 | **55.28 µs** | 64.01 µs | 62.78 µs | 57.10 µs | 1.03× | 1.14× |

## 3. Cold First-Run Latency (Includes Bytecode Analysis + EVM Init)

Every sample constructs a fresh EVM with unanalyzed raw bytecode (empty dispatch/jumpdest cache), fairly measuring single-shot / cold-contract cost.

| Engine | Overall Cold vs `revm` | Overall Cold vs `evm2` | Classic | Mainnet DeFi | Precompiles | Hot-Loops |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine** | **2.04×** | 1.42× | 2.43× | 2.03× | 1.71× | 3.15× |
| **evm2 nightly** | **1.46×** | 1.02× | 1.69× | 1.33× | 1.79× | 1.73× |
| **evm2 stable** | **1.44×** | 1.00× | 1.66× | 1.32× | 1.80× | 1.58× |
| **revm** | **1.00×** | 0.70× | 1.00× | 1.00× | 1.00× | 1.00× |

| Workload | Cat | Guillotine | evm2 stable | evm2 nightly | revm |
| :--- | :--- | ---: | ---: | ---: | ---: |
| `snailtracer` | classic | **40.01 ms** | 46.73 ms | 44.91 ms | 89.01 ms |
| `erc20_transfer` | classic | **5.35 ms** | 6.53 ms | 6.65 ms | 8.30 ms |
| `hash_10k` | classic | **3.01 ms** | 3.85 ms | 3.82 ms | 4.52 ms |
| `fibonacci` | classic | **12.83 µs** | 22.37 µs | 20.83 µs | 52.24 µs |
| `factorial` | classic | **11.37 µs** | 27.74 µs | 25.08 µs | 59.28 µs |
| `bswap64` | classic | **1.24 µs** | 1.66 µs | 1.74 µs | 3.17 µs |
| `counter` | classic | **940 ns** | 1.67 µs | 1.73 µs | 2.54 µs |
| `weth` | mainnet | **2.47 µs** | 3.39 µs | 3.30 µs | 5.19 µs |
| `usdc_proxy` | mainnet | **1.21 µs** | 2.09 µs | 2.11 µs | 2.99 µs |
| `fiat_token` | mainnet | **890 ns** | 3.94 µs | 3.99 µs | 4.31 µs |
| `uniswap_v2_pair` | mainnet | **1.07 µs** | 2.81 µs | 2.87 µs | 3.35 µs |
| `uniswap_v3_pool` | mainnet | **18.30 µs** | 19.48 µs | 18.91 µs | 26.28 µs |
| `seaport` | mainnet | **1.24 µs** | 4.96 µs | 4.95 µs | 5.38 µs |
| `curve_stableswap` | mainnet | **53.58 µs** | 59.95 µs | 57.04 µs | 96.64 µs |
| `burntpix` | mainnet | **29.06 ms** | 38.79 ms | 37.88 ms | 62.29 ms |
| `push0_proxy` | mainnet | **610 ns** | 1.68 µs | 1.72 µs | 2.15 µs |
| `precompile_ecrecover` | precompile | **26.18 µs** | 35.26 µs | 35.15 µs | 38.44 µs |
| `precompile_sha256` | precompile | **1.01 µs** | 1.53 µs | 1.57 µs | 2.98 µs |
| `precompile_modexp` | precompile | 1.25 ms | **1.24 ms** | 1.24 ms | 2.65 ms |
| `precompile_bn254_pairing` | precompile | **496.55 µs** | 635.61 µs | 635.56 µs | 1.18 ms |
| `precompile_bls12_381` | precompile | **3.33 µs** | 4.52 µs | 4.59 µs | 5.28 µs |
| `precompile_kzg` | precompile | **803.92 µs** | 826.02 µs | 829.26 µs | 1.17 ms |
| `precompile_p256verify` | precompile | **47.01 µs** | 49.42 µs | 49.07 µs | 220.07 µs |
| `onchain_lm_v2` | mainnet | **174.18 ms** | 263.76 ms | 242.15 ms | 412.78 ms |
| `aggregation_router_v6` | mainnet | 262.30 µs | 199.52 µs | **197.18 µs** | 242.56 µs |
| `universal_router` | mainnet | 75.45 µs | 65.97 µs | **62.93 µs** | 94.18 µs |
| `entry_point_v0_7` | mainnet | **190.85 µs** | 193.45 µs | 195.71 µs | 226.78 µs |
| `curve_tricrypto2` | mainnet | 78.70 µs | **52.41 µs** | 54.91 µs | 84.77 µs |
| `balancer_vault` | mainnet | 69.06 µs | 53.51 µs | **52.99 µs** | 73.70 µs |
| `succinct_staking` | mainnet | 19.42 µs | 16.88 µs | **15.82 µs** | 19.10 µs |
| `uniswap_v4_pool_manager` | mainnet | **10.54 µs** | 15.12 µs | 15.07 µs | 18.61 µs |
| `curve_3pool` | mainnet | 28.24 µs | 23.50 µs | **23.07 µs** | 37.32 µs |
| `usdt` | mainnet | **3.92 µs** | 6.27 µs | 6.50 µs | 7.25 µs |
| `univ2_router` | mainnet | **1.58 µs** | 3.91 µs | 3.97 µs | 4.83 µs |
| `airdrop` | mainnet | **1.07 µs** | 2.25 µs | 2.32 µs | 2.64 µs |
| `bswap64_opt` | classic | **1.18 µs** | 1.66 µs | 1.65 µs | 2.37 µs |
| `loop_arithmetic` | opcode | **50.64 µs** | 110.73 µs | 113.26 µs | 171.76 µs |
| `loop_memory` | opcode | **37.08 µs** | 51.96 µs | 49.19 µs | 127.95 µs |
| `loop_storage` | opcode | **25.54 µs** | 75.64 µs | 77.08 µs | 157.03 µs |
| `loop_staticcall` | opcode | **23.05 µs** | 79.19 µs | 55.44 µs | 62.00 µs |
| `cold_large_contract` | stress | **530 ns** | 3.06 µs | 3.10 µs | 3.48 µs |
| `loop_keccak_unique` | stress | **512.74 µs** | 683.47 µs | 685.39 µs | 729.34 µs |
| `loop_transient_storage` | stress | **82.06 µs** | 143.30 µs | 131.45 µs | 192.18 µs |
| `deep_call_revert` | stress | 102.44 µs | 73.82 µs | 71.97 µs | **71.44 µs** |
| `loop_create2_deploy` | stress | 58.59 µs | 65.27 µs | 63.55 µs | **57.60 µs** |

## 4b. Peak Memory Footprint — Child Process Peak RSS (`ru_maxrss`, MiB)

Lower is better. Measured via POSIX `getrusage(RUSAGE_CHILDREN).ru_maxrss` on each isolated runner process with zero perturbation to timed execution.

| Engine | Median Peak RSS (MiB) | Max Peak RSS (MiB) | Workloads Measured |
| :--- | ---: | ---: | ---: |
| **Guillotine** (`guillotine`) | 11.0 MiB | 15.8 MiB | 45 |
| **evm2 stable** (`evm2`) | 11.0 MiB | 13.7 MiB | 45 |
| **evm2 nightly** (`evm2-nightly`) | 11.0 MiB | 13.4 MiB | 45 |
| **revm** (`revm`) | 11.0 MiB | 102.5 MiB | 45 |

## 5. Differential Verification Audit

✅ **All engines matched identically on `success`, exact `gas_used`, and byte-for-byte `output` across every workload and mode.**

| Workload | Fork | Canonical Gas | Output Bytes | Verified Runs | Status / Discrepancies |
| :--- | :--- | ---: | ---: | ---: | :--- |
| `snailtracer` | CANCUN | 205,087,902 | 96 | 8/8 | ✅ Exact match |
| `erc20_transfer` | OSAKA | 13,529,850 | 0 | 8/8 | ✅ Exact match |
| `hash_10k` | OSAKA | 2,572,907 | 32 | 8/8 | ✅ Exact match |
| `fibonacci` | OSAKA | 84,203 | 32 | 8/8 | ✅ Exact match |
| `factorial` | OSAKA | 87,203 | 32 | 8/8 | ✅ Exact match |
| `bswap64` | OSAKA | 21,986 | 96 | 8/8 | ✅ Exact match |
| `counter` | OSAKA | 43,363 | 0 | 8/8 | ✅ Exact match |
| `weth` | OSAKA | 51,318 | 32 | 8/8 | ✅ Exact match |
| `usdc_proxy` | OSAKA | 25,644 | 0 | 8/8 | ✅ Exact match |
| `fiat_token` | OSAKA | 23,445 | 32 | 8/8 | ✅ Exact match |
| `uniswap_v2_pair` | OSAKA | 23,568 | 96 | 8/8 | ✅ Exact match |
| `uniswap_v3_pool` | OSAKA | 79,765 | 256 | 8/8 | ✅ Exact match |
| `seaport` | OSAKA | 24,051 | 128 | 8/8 | ✅ Exact match |
| `curve_stableswap` | CANCUN | 157,780 | 32 | 8/8 | ✅ Exact match |
| `burntpix` | CANCUN | 92,399,448 | 192288 | 8/8 | ✅ Exact match |
| `push0_proxy` | OSAKA | 23,652 | 0 | 8/8 | ✅ Exact match |
| `precompile_ecrecover` | OSAKA | 25,676 | 32 | 8/8 | ✅ Exact match |
| `precompile_sha256` | OSAKA | 61,900 | 32 | 8/8 | ✅ Exact match |
| `precompile_modexp` | OSAKA | 3,699,628 | 256 | 8/8 | ✅ Exact match |
| `precompile_bn254_pairing` | OSAKA | 140,120 | 32 | 8/8 | ✅ Exact match |
| `precompile_bls12_381` | OSAKA | 29,320 | 128 | 8/8 | ✅ Exact match |
| `precompile_kzg` | OSAKA | 73,988 | 64 | 8/8 | ✅ Exact match |
| `precompile_p256verify` | OSAKA | 30,460 | 32 | 8/8 | ✅ Exact match |
| `onchain_lm_v2` | CANCUN | 456,640,284 | 544 | 8/8 | ✅ Exact match |
| `aggregation_router_v6` | OSAKA | 321,324 | 64 | 8/8 | ✅ Exact match |
| `universal_router` | OSAKA | 116,932 | 0 | 8/8 | ✅ Exact match |
| `entry_point_v0_7` | OSAKA | 251,245 | 0 | 8/8 | ✅ Exact match |
| `curve_tricrypto2` | OSAKA | 100,307 | 32 | 8/8 | ✅ Exact match |
| `balancer_vault` | OSAKA | 77,348 | 128 | 8/8 | ✅ Exact match |
| `succinct_staking` | OSAKA | 49,735 | 32 | 8/8 | ✅ Exact match |
| `uniswap_v4_pool_manager` | OSAKA | 100,521 | 32 | 8/8 | ✅ Exact match |
| `curve_3pool` | OSAKA | 55,057 | 32 | 8/8 | ✅ Exact match |
| `usdt` | OSAKA | 41,285 | 0 | 8/8 | ✅ Exact match |
| `univ2_router` | OSAKA | 22,601 | 32 | 8/8 | ✅ Exact match |
| `airdrop` | OSAKA | 23,435 | 32 | 8/8 | ✅ Exact match |
| `bswap64_opt` | OSAKA | 21,836 | 96 | 8/8 | ✅ Exact match |
| `loop_arithmetic` | OSAKA | 154,141 | 32 | 8/8 | ✅ Exact match |
| `loop_memory` | OSAKA | 143,910 | 32 | 8/8 | ✅ Exact match |
| `loop_storage` | OSAKA | 427,409 | 32 | 8/8 | ✅ Exact match |
| `loop_staticcall` | OSAKA | 68,576 | 32 | 8/8 | ✅ Exact match |
| `cold_large_contract` | OSAKA | 21,036 | 32 | 8/8 | ✅ Exact match |
| `loop_keccak_unique` | OSAKA | 199,200 | 32 | 8/8 | ✅ Exact match |
| `loop_transient_storage` | OSAKA | 540,116 | 32 | 8/8 | ✅ Exact match |
| `deep_call_revert` | OSAKA | 745,513 | 32 | 8/8 | ✅ Exact match |
| `loop_create2_deploy` | OSAKA | 1,103,743 | 32 | 8/8 | ✅ Exact match |

## Caveats & Notes

- **Platform note (`category-labs/monad`):** Monad's C++ execution engine explicitly requires Linux + `libstdc++` + `-march=x86-64-v3` and cannot build natively on Apple Silicon macOS. It is omitted on macOS ARM64 runs.
- **`evmone` return output:** `evmone::state::TransactionReceipt` does not expose top-level return bytes on the receipt struct; `evmone` is verified on `EVMC_SUCCESS` and exact `gas_used`, while all other engines are verified on `success`, exact `gas_used`, and byte-for-byte `output_hex`.
- **`evmone` bytecode analysis:** `evmone` does not cache analyzed bytecode across separate `evmc_execute` calls, so its warm and cold latencies reflect its native single-pass per-call analysis design.
- **Reproducing:** Run `node bench/compare/run.mjs` from the repository root. See `bench/compare/README.md` for full build instructions.
