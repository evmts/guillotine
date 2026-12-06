<p align="center">
  <img height="220" alt="Guillotine" src="https://github.com/user-attachments/assets/1effa677-d931-4453-8e98-2a70372efd91" />
</p>

# Guillotine

An Ethereum Virtual Machine written in Zig, built around a register-passing tailcall dispatch engine.

**Status**: `v0.1.1` (Beta). Passes 100% of official Ethereum Execution Spec Tests (`66,652 / 66,652`, Frontier through Osaka, fusions on and off), `116,384 / 116,384` Zig↔Lean 4 differential fuzz vectors, `219` `#audit_proof`-audited Zean direct Zig `0.17.1` AIR → Lean `4.35.0` theorems (`55` in [`GuillotineZean`](verify/lean/GuillotineZean.lean) + `164` in [`GuillotineEthLib`](verify/lean/GuillotineEthLib/MainTheorem.lean) against canonical `ethereum/EthLib`), `315` public (`365` total) hand-authored Lean 4 theorems across `20` [`GuillotineVerify`](verify/lean/GuillotineVerify/) modules (0 `sorry`, 0 `bv_decide`, 0 warnings across 23 linters via [`GuillotineLint`](verify/lean/GuillotineLint/AxiomCheck.lean)), `176 / 176` SMT proofs (`286` source pins), `44 / 44` LLVM 20 IR proofs, and `724 / 724` CI-enforced memory safety scopes ([`MEMORY.md`](MEMORY.md)).

## How does it work?

Instead of a bytecode `while` + `switch` loop, Guillotine analyzes contract bytecode into a flat schedule of 8-byte untagged dispatch items (`Dispatch.Item`). Basic blocks batch static gas and stack bounds checks up front, jump targets resolve through an O(1) dense bitmap table, and common opcode sequences (`PUSH+ADD`, `ISZERO+PUSH+JUMPI`, `DUP+MSTORE`, inline multi-limb `PUSH9`–`PUSH32`) fuse into single handlers.

Each opcode handler is a `preserve_none` tailcall (`@call(.always_tail, ...)`, native in stock Zig `0.17.1`) that keeps hot interpreter state — frame pointer, schedule cursor, stack pointer, remaining gas, and top-of-stack limbs `t0..t3` — live in registers with zero prologue/epilogue spills. Execution state uses O(1) undo-log database snapshots and pooled per-depth stack and memory buffers so nested calls avoid allocation churn.

### Features

- **Full mainnet hardfork & post-quantum coverage**: All 21 `Hardfork` variants from Frontier through Prague/Pectra and Osaka/Fusaka (default: EIP-7702, EIP-7623, EIP-4844, EIP-2537 BLS12-381, EIP-2935, EIP-7951 P256VERIFY, EIP-7610, EIP-7939 CLZ, EIP-7823/7825/7883), Amsterdam/Glamsterdam (`EIP-7928`, `EIP-8037`), and **Bogotá/Hegotá post-quantum readiness** (`EIP-8141` Frame Transactions `0x06`, `EIP-8250` keyed nonces, `EIP-8288` `ProofVerifier` hook, opt-in PQ precompiles `0x0200`–`0x0204` for FIPS-204 `ML-DSA`, negacyclic `NTT`, and 128-bit Keccak-256 `LeanSphincs` V2; see [Post-Quantum & Hegotá Guide](docs/src/pages/guides/post-quantum.mdx)).
- **Multi-chain EVM framework & Layer 2 execution**:
  - **Multi-chain (`src/chains/`, `chains` module)**: Comptime `ChainSpec`, `ChainId` registry, 7 `EvmProfiles` (`portable`, `optimized`, `keccak_cached`, `jit_balanced`, `jit_aggressive`, `tier1_only`, `no_fusion`), `EvmConfig.disabled_precompiles`, 256 KiB bytecode-size ceiling, and reusable `ChainHost`. Ships **Polygon PoS** (`137` mainnet / `80002` Amoy, pinned to `0xPolygon/bor`, 18 Bor hardforks London–Salvador, `BurntContract` transitions, Ahmedabad 32 KiB limit, PIP-58/75/79, Bor StateSync) as the reference pattern for the top 20 EVM chains ([docs/dev/CHAINS-PATTERN.md](docs/dev/CHAINS-PATTERN.md)).
  - **Layer 2 (`src/layer2/`, `layer2` module)**: **Base** mainnet tip (Bedrock through Azul/Beryl/Cobalt/Denim — stateful native precompiles `ActivationRegistry`, `PolicyRegistry` V1–V3, `B20Factory`/`B20Token`, `TxContext`, `NonceManager`, and 200 ms `BaseTime`), **OP Stack** (Bedrock through Jovian), and experimental **Arbitrum Nitro** (One, Sepolia, Nova).
- **Three-tier adaptive execution, online Ski-Rental JIT & deterministic Block-STM**: Tier 0 zero-allocation `preserve_none` TCO cold baseline (`src/frame/tco_tier0.zig`, `baseline_interpreter.zig`), Tier 1 block-by-block fused dispatch (`src/frame/block_schedule.zig`, `src/preprocessor/dispatch.zig`), Tier 2 zero-LLVM native AArch64 + x86_64 JIT (`src/jit/`) with online Ski-Rental admission (`.ski_rental_ticks`, `.self_gas`, `.call_count`), separated decaying hotness directory, optional async background workers (`bg_workers`), Linux dual RW/RX `memfd` `ExecPool`, and mainnet JIT heuristic auditor (`zig build bench-jit-audit`), plus opt-in deterministic **Block-STM** parallel block execution (`src/block/`). See [`docs/performance/THREE-TIER-EXECUTION.md`](docs/performance/THREE-TIER-EXECUTION.md).
- **Fast native crypto & precompiles**: Pure-Zig GLV + 5×62-bit Safegcd secp256k1 `ECRECOVER` (`26.6 µs`), hardware-accelerated `SHA256` (`0.96 µs`), CIOS-squaring `MODEXP` (`945 µs`), Barrett `MULMOD` (`src/core/barrett_mulmod.zig`), pure-Zig BN254 multi-Miller loop with ARM64 NEON (`459 µs`), all 7 EIP-2537 BLS12-381 ops directly on `blst` (`3.67 µs`), custom `<0.3 ms` `blst` KZG 4844 point-evaluation verifier with lazy setup init, pluggable `aws-lc-rs` `P256VERIFY` (`0x100`) with pure-Zig fallback, Round-0 / ARMv8.2 SHA3 Keccak, opt-in `KeccakCache` (`EvmConfig.enable_keccak_cache`), and SIMD calldata token counting.
- **Dual Lean `4.35.0` formal verification (Zean + EthLib + Lean 4) + SMT + LLVM 20 IR**: Direct Zig `0.17.1` AIR → Lean 4 proofs via **Zean** ([`GuillotineZean`](verify/lean/GuillotineZean.lean) — 24 kernels / `55` `#audit_proof` theorems, e.g. [`bsearch_jump_table_u32_safe`](verify/lean/GuillotineZean/JumpBsearch/Proofs.lean#L396-L408), plus [`GuillotineEthLib`](verify/lean/GuillotineEthLib/MainTheorem.lean) — `164` `#audit_proof` refinement theorems directly against canonical `ethereum/EthLib` Fusaka including [`frame_mainnet_refines_ethlib_runFrame`](verify/lean/GuillotineEthLib/MainTheorem.lean#L139-L157), recursive [`processMessage_mainnet_refines_ethlib`](verify/lean/GuillotineEthLib/MainTheorem.lean#L287), and concrete witness [`concrete_mixed_host_and_zig_witness`](verify/lean/GuillotineEthLib/MainTheorem.lean#L374-L387)), hand-authored Lean 4 models & executable spec ([`GuillotineVerify`](verify/lean/GuillotineVerify/) — `20` modules / `315` public theorems, e.g. [`execSynthetic_eq_execFullSeq`](verify/lean/GuillotineVerify/FusionsComplete.lean#L1152-L1168), [`barrett_mulmod_correct`](verify/lean/GuillotineVerify/PerfOptimizations.lean#L259-L289), [`handleBox_temporal_and_aba_safe`](verify/lean/GuillotineVerify/MemoryAudit.lean#L271-L284), [`block_stm_serializable`](verify/lean/GuillotineVerify/BlockSTM.lean#L193-L198); [`GuillotineSpec`](verify/lean/GuillotineSpec/) — `9` modules), repository-wide pure-kernel axiom & 23-linter gate ([`GuillotineLint/AxiomCheck.lean`](verify/lean/GuillotineLint/AxiomCheck.lean), [Trail of Bits `writing-lean-proofs`](.agents/skills/writing-lean-proofs/SKILL.md)), `116,384`-vector Zig↔Lean differential fuzzer, `176` fail-closed SMT theorems across `286` source pins (`verify/smt/`), and `44` `ReleaseFast` LLVM 20 IR equivalence & poison/UB proofs (`verify/llvm/`).
- **Four supported integration surfaces**: Native Zig package (6 public modules: `evm`, `voltaire`, `crypto`, `precompiles`, `layer2`, `chains`), C ABI v4 (`66` exported symbols in `libguillotine_ffi` + `sdks/c/include/guillotine.h`), EVMC v12 (`zig build evmc`), and TypeScript SDK (`@tevm/guillotine`, Node.js ≥ 20 Node-API + Bun ≥ 1.1 FFI, `353` Bun tests + Node.js E2E + N-API parity).

## Benchmarks

Explore interactive live charts and full cross-EVM results at **[benchmarks.tevm.sh](https://benchmarks.tevm.sh)**, and see [evm2 stable and nightly on Linux](https://guillotine.tevm.sh/guides/evm2-stable-nightly) for paired warm and cold results across the microbenchmarks and 100-block replay.

### Cross-EVM apples-to-apples suite (`bench/compare/`)

Reproducible, **in-process** comparison (zero CLI startup overhead, 3 interleaved alternating rounds, 0-tolerance gas + byte-for-byte output differential gate across all 25 workloads; `evmone` verified on status + gas; 21 fixtures verbatim from `alloy-rs/evm2` + 4 hot loops) on **Apple M3 Max** (macOS arm64, Zig `0.17.1` `-OReleaseFast`, commit `e2a19f64`):

| Warm Interpreter (Apple M3 Max) | Lang | Overall vs `revm` | Overall vs `evm2` | Classic (7) vs `revm` | Mainnet DeFi (9) vs `revm` | `snailtracer` | `burntpix` | `uniswap_v3_pool` | `fibonacci` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine (#1 on 25 / 25)** | Zig | **2.38×** | **2.12×** | **2.63×** | **2.69×** | **27.89 ms** | **17.17 ms** | **7.58 µs** | **11.96 µs** |
| **evm2** | Rust | 1.12× | 1.00× | 1.09× | 1.01× | 64.69 ms | 53.42 ms | 16.75 µs | 51.00 µs |
| **revm** | Rust | 1.00× | 0.89× | 1.00× | 1.00× | 82.26 ms | 64.61 ms | 19.46 µs | 57.38 µs |
| **gevm** | Go | 0.99× | 0.88× | 0.95× | 1.03× | 92.03 ms | 76.79 ms | 22.83 µs | 59.54 µs |
| **ethrex (LEVM)** | Rust | 0.78× | 0.70× | 0.81× | 0.70× | 80.97 ms | 67.61 ms | 21.71 µs | 58.42 µs |
| **evmone (Baseline)** | C++ | 0.77× | 0.69× | 0.95× | 0.45× | 70.45 ms | 63.65 ms | 33.42 µs | 55.46 µs |
| **evmone (Advanced)** | C++ | 0.51× | 0.45× | 0.79× | 0.19× | 100.20 ms | 78.30 ms | 92.29 µs | 53.67 µs |
| **geth** | Go | 0.33× | 0.30× | 0.39× | 0.17× | 138.57 ms | 120.01 ms | 69.02 µs | 89.42 µs |

- **Cold first-run (`#1` on 25 / 25 workloads on both Apple M3 Max and Linux x86_64):** Apple M3 Max **`2.68×`** geomean vs `revm` / **`2.19×`** vs `evm2` (`seaport` **`1.04 µs`**, `fiat_token` **`875 ns`**, `uniswap_v3_pool` **`13.50 µs`**, `snailtracer` **`28.90 ms`**); Linux x86_64 (`AMD EPYC 7443P`, pinned CPU 28) **`2.50×`** vs `revm` / **`1.68×`** vs `evm2-nightly-tco` (`--cfg tco`) / **`1.96×`** vs `evm2-stable-packed`.
- **Linux x86_64 warm interpreter (`#1` on 25 / 25 workloads):** **`2.33×`** geomean vs `revm` / **`1.68×`** vs `evm2-nightly-tco` / **`2.02×`** vs `evm2-stable-packed` (`loop_staticcall` **`22.49 µs`** vs `evmone-baseline` `44.66 µs` and `evm2-nightly-tco` `50.71 µs`).
- **Tier 2 Native JIT on Apple M3 Max (`guillotine-jit`, zero LLVM, `#1` on 25 / 25 vs `evm2-jit` LLVM 23 & `revmc` LLVM 22):** `snailtracer` **`11.54 ms`** (`461 µs` compile vs `revmc` `19.29 ms` / `6.18 s` and `evm2-jit` `20.10 ms` / `1.72 s`), `burntpix` **`6.53 ms`** (`909 µs` compile vs `evm2-jit` `7.57 ms` / `2.11 s`), `uniswap_v3_pool` **`2.25 µs`** (`896 µs` compile vs `revmc` `5.54 µs` / `1.44 s`), `curve_stableswap` **`16.96 µs`** (`108 µs` compile vs `revmc` `23.54 µs` / `337 ms`), `erc20_transfer` **`3.49 ms`** (`101 µs` compile vs `revmc` `3.70 ms` / `263 ms`) — compiling **1,000×–13,000× faster** than LLVM. On Linux x86_64 (`AMD EPYC 7443P`, commit `a6fdbea3`), Guillotine Tier 2 JIT also beats `evm2` LLVM 23.1.7 JIT in warm geomean across **all 66 workloads** (**52 / 66 wins, `1.04×` geomean**; pure bytecode **45 / 59, `1.01×`**) while compiling **`673×` faster** and sweeping **59 / 59 cold (`131.7×`)**.

### Full-Stack Benchmark Highlights (`26535097`, Linux x86_64 & Apple M3 Max)

All suites enforce a **0-tolerance differential parity gate** (`success`, exact `gas_used`, byte-for-byte `output` / `BundleState` / receipts). Interactive charts, full per-workload tables, methodology, and live browser/container runners: **[benchmarks.tevm.sh](https://benchmarks.tevm.sh)**.

| Suite | Headline Result | vs. Baseline / Peers |
| :--- | :--- | :--- |
| **`alloy-rs/evm2` v1.0.0 Criterion** (31 contracts + 10-block replay, ON/ON) | **31 / 31 warm wins (`1.60×` vs `evm2` TCO, `2.82×` vs `revm`)** | **`2.91×`** faster cold geomean; 10-block replay **`132.52 ms`** ON / `141.23 ms` OFF (`1.34×`–`1.46×` vs `revm`); Chart 6 `onchain_lm_v2` JIT recovered **114.20 → 96.47 ms (`1.18×`)** |
| **45-Workload `bench/compare/`** (Linux x86_64, Keccak OFF) | **45 / 45 warm (`1.66×` vs `evm2` TCO, `2.38×` vs `revm`)** | Cold **38 / 45 (`1.48×`)**; JIT `loop_storage` **`26.0 µs`** (`1.59×` speedup, `2.27×` vs LLVM 23), `onchain_lm_v2` **`94.4 ms`** (`1.18×` speedup), `MODEXP` **`1.16 ms`** |
| **66-Workload x86_64 JIT vs `evm2` LLVM 23.1.7** | **51 / 66 warm wins (`1.03×` geomean)** · **66 / 66 cold** | Canonical 45 **41 / 45 (`1.50×`, `34 / 38` both-JIT)**, pure bytecode **44 / 59 (`1.003×`)**, **`727×` faster compile** |
| **Apple M3 Max ARM64 JIT vs `evm2` LLVM 23.1.6** | **15 / 15 clean sweep (`1.44×` run, `2,649×` compile)** | Warm JIT **`2.32×` vs `evm2` TCO / `3.44×` vs `revm`** (`loop_transient_storage` **`60.4 µs`, `1.70×`**, `loop_storage` **`17.7 µs`, `1.39×`**); Warm T1 **43 / 45 (`1.53×` vs `evm2`, `2.26×` vs `revm`)** |
| **100-Block Mainnet Osaka JIT (`26,498,000`–`26,498,099`)** | **x86_64 `1T --jit`: `914.8 ms` (`3,250 MGas/s`)** · **ARM64: `793.1 ms` (`3,749 MGas/s`)** | Separated hotness/compiled JIT cache cuts default `cap=64 thr=2` replay **9.6×** (`9,193 → 961 ms` ARM64, `1,014 ms` x86_64; `55,709 → 274` compiles); Reth 1c cold **`1,461.3 ms`** beats 9c LLVM 23 |
| **Foundry 6-Way** (`solady`, `v4-core`, `morpho-blue`, `spark-psm`, 2,356 tests) | **#1 on 4 / 4 suites: `guillotine-jit` `1.52×` total wall vs `evm2` TCO** | `guillotine-interp` (JIT OFF) **`1.16×` total wall** vs `evm2` TCO (`fallback=0`, 0 gas diffs across 112 deterministic tests) |
| **Multi-Core 1→16T & Tracing (`CallTracer` + `StructLogger`)** | **`40.68 GGas/s` @ 16T** · **`CallTracer` 9 / 9 #1** · **`StructLogger` 6 / 6 vs `evm2`** | Reusable 32 KiB `StackPool` speeds `StructLogger` **`5.9×`–`142×`** (`erc20_transfer` **`38.0 ms`** = `3.13×` vs `evm2`, `1.30×` vs `revm`; 1.60M mainnet opcodes `285.6 ms`) |
| **OP Stack / Base L2 vs `op-revm` v20.0.0** (wei-for-wei parity) | **FastLZ / Isthmus 4 / 4 (`1.17×`–`1.88×`)** · **5 / 8 L2 txs win** | Zero-thread-spawn `evm_host` speeds deposits up to **`29.6×`** (`op_deposit_eth_mint` `1.93 µs`, `base_fjord_p256verify` **`53.6 µs` = `4.18×` vs `op-revm`**) |
| **Multi-Chain Polygon PoS (`bench/chains/polygon/`)** | **Up to `8.27×` faster than Polygon-tuned `revm` (M3 Max)** | 7/7 comptime `EvmProfile` sweep (`portable`–`jit_aggressive`) + C-ABI bridge vs `revm` with 0-tolerance wei/gas/`BurntContract`/storage parity |
| **Tevm / Bun FFI & Lazy KZG Cold CLI** | **Native CLI `1.66 ms` (`1,105×` faster)** · **Bun AOT `14.09 ms` (`132×`)** | `+1.02–1.11 µs` `bun:ffi` overhead; 100-iter Solidity suite in Bun AOT (`42.9 ms`) beats stock `forge-revm` (`52.3 ms`); Uniswap V3 burst **`70.7k swaps/s`** |
| **Adversarial DoS (10×10) & Binary Size Pareto** | **T1 worst-case floor `131.7 MGas/s`** (`+36%` vs `evm2`/`revm`) | `dos_jumpdest_24kb`: **`1.44 ms`** vs LLVM 23 **`22.76 s`** (`15,787×`); `guillotine-mini` WASM **`553.5 KB`** (`157.4 KB` brotli) |

Full warm, cold, Linux x86_64 (expanded 45-workload suite with Peak RSS), Tier 2 JIT, `alloy-rs/evm2` v1.0.0 Criterion harness integration, 3-regime Ultra-Realistic 1000-block benchmark methodology, and differential audit tables: [bench/compare/RESULTS.md](bench/compare/RESULTS.md) · [bench/compare/EVM2_CRITERION.md](bench/compare/EVM2_CRITERION.md) · [bench/site/METHODOLOGY.md](bench/site/METHODOLOGY.md) · [bench/compare/report.html](bench/compare/report.html) · [bench/compare/README.md](bench/compare/README.md).

### In-repo ReleaseFast runner (`zig build bench`)

Measured with `zig build bench -- --iterations 100 --warmup 10` in `ReleaseFast` on Apple M3 Max (macOS arm64, Zig `0.17.1`, `preserve_none` tailcall + fusions):

| Workload | Fork | Median | Throughput | Notes |
| --- | --- | ---: | ---: | --- |
| `contract/snailtracer` | Prague | `20.92 ms` | `11.28 GGas/s` | Full raytracer workload |
| `contract/Factorial` | Osaka | `0.73 µs` | `27.63 GGas/s` | Tight arithmetic loop |
| `contract/Fibonacci` | Osaka | `0.79 µs` | `25.61 GGas/s` | Stack + control flow |
| `contract/Uniswap-like-swap` | Osaka | `1.04 µs` | `22.29 GGas/s` | Storage + arithmetic mix |
| `contract/BubbleSort` | Osaka | `2.42 µs` | `11.98 GGas/s` | Memory-heavy loop |
| `precompile/SHA256-1KiB` | Osaka | `1.25 µs` | `49.49 GGas/s` | Hardware ARMv8 SHA2 / x86 SHA-NI |
| `precompile/MODEXP-256` | Osaka | `1.54 µs` | `16.02 GGas/s` | CIOS-squaring + windowed Montgomery |
| `precompile/BN254-mul` | Osaka | `6.13 µs` | `4.47 GGas/s` | GLV scalar multiplication |
| `precompile/ECRECOVER` | Osaka | `28.92 µs` | `874.92 MGas/s` | Pure-Zig secp256k1 GLV + batch Safegcd |

### 100-Block Mainnet Replay (`26,498,000`–`26,498,099`)

Offline in-memory EVM execution of 100 contiguous Ethereum mainnet blocks against cached pre-state (Osaka / BPO2, `29,560` transactions, `2,973,053,521` gas, `23,932` true pre-start accounts, `64,755` storage slots, `5,030` unique contracts, pinned in [`bench/blocks/manifest.json`](bench/blocks/manifest.json); no disk I/O or MPT state-root hashing), executing EIP-4788/2935/7002/7251 system calls, legacy/2930/1559/4844/7702 transactions, and EIP-4895 withdrawals across 3 interleaved rounds (commit `e2a19f64`):

#### Apple M3 Max (macOS arm64)

| Engine & Mode | Cold (100 blocks) | Warm median (100 blocks) | Warm ms/block | Throughput | Tx rate | vs `revm` | Receipt parity |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine (1T, #1 cold & warm)** | **`1,137.68 ms`** | **`1,061.43 ms`** | **`10.61 ms`** | **`2,801.0 MGas/s`** | **`27,849 tx/s`** | **`1.56×`** | `29,560 / 29,560` (`100.00%`) |
| `evm2` (1T, stable packed) | `1,360.67 ms` | `1,331.29 ms` | `13.31 ms` | `2,233.2 MGas/s` | `22,204 tx/s` | `1.24×` | `29,560 / 29,560` (`100.00%`) |
| `revm` (1T) | `1,670.62 ms` | `1,652.22 ms` | `16.52 ms` | `1,799.4 MGas/s` | `17,891 tx/s` | `1.00×` | `29,560 / 29,560` (`100.00%`) |
| `gevm` (1T) | `1,893.02 ms` | `1,859.61 ms` | `18.60 ms` | `1,598.8 MGas/s` | `15,896 tx/s` | `0.89×` | `29,560 / 29,560` (`100.00%`) |
| `ethrex` (1T) | `2,001.88 ms` | `1,975.16 ms` | `19.75 ms` | `1,505.2 MGas/s` | `14,966 tx/s` | `0.84×` | `29,560 / 29,560` (`100.00%`) |
| `geth` (1T) | `2,470.34 ms` | `2,389.72 ms` | `23.90 ms` | `1,244.1 MGas/s` | `12,370 tx/s` | `0.69×` | `29,560 / 29,560` (`100.00%`) |
| **Guillotine (`1T --jit`, opt-in)** | `2,403.39 ms` | **`784.15 ms`** | **`7.84 ms`** | **`3,791.4 MGas/s`** | **`37,697 tx/s`** | `2.11×` | `29,560 / 29,560` (`100.00%`) |
| **Guillotine Block-STM (`--threads 4`, opt-in)** | `663.82 ms` | **`620.46 ms`** | **`6.20 ms`** | **`4,791.7 MGas/s`** | **`47,642 tx/s`** | `2.66×` | `29,560 / 29,560` (bit-exact vs 1T) |
| **Guillotine Block-STM (`--threads 8`, opt-in)** | `597.48 ms` | **`557.49 ms`** | **`5.57 ms`** | **`5,332.9 MGas/s`** | **`53,023 tx/s`** | `2.96×` | `29,560 / 29,560` (bit-exact vs 1T) |

#### Linux x86_64 (AMD EPYC 7443P Zen 3, pinned CPU 28, separate `evm2` stable & nightly)

| Engine & Mode | Cold (100 blocks) | Warm median (100 blocks) | Warm ms/block | Throughput | Tx rate | vs `revm` | Receipt parity |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine (1T, #1 cold & warm)** | **`1,190.00 ms`** | **`1,107.71 ms`** | **`11.08 ms`** | **`2,684.0 MGas/s`** | **`26,686 tx/s`** | **`1.63×`** | `29,560 / 29,560` (`100.00%`) |
| `evm2-nightly-tco` (1T, `--cfg tco`) | `1,298.93 ms` | `1,287.52 ms` | `12.88 ms` | `2,309.1 MGas/s` | `22,959 tx/s` | `1.41×` | `29,560 / 29,560` (`100.00%`) |
| `evm2-nightly-packed` (1T) | `1,392.65 ms` | `1,389.73 ms` | `13.90 ms` | `2,139.3 MGas/s` | `21,270 tx/s` | `1.30×` | `29,560 / 29,560` (`100.00%`) |
| `evm2-stable-packed` (1T) | `1,406.77 ms` | `1,398.71 ms` | `13.99 ms` | `2,125.6 MGas/s` | `21,134 tx/s` | `1.29×` | `29,560 / 29,560` (`100.00%`) |
| `revm` (1T) | `1,845.58 ms` | `1,809.51 ms` | `18.10 ms` | `1,643.0 MGas/s` | `16,336 tx/s` | `1.00×` | `29,560 / 29,560` (`100.00%`) |
| `ethrex` (1T) | `2,055.69 ms` | `1,987.16 ms` | `19.87 ms` | `1,496.1 MGas/s` | `14,876 tx/s` | `0.91×` | `29,560 / 29,560` (`100.00%`) |
| `gevm` (1T) | `2,140.61 ms` | `2,110.63 ms` | `21.11 ms` | `1,408.6 MGas/s` | `14,005 tx/s` | `0.86×` | `29,560 / 29,560` (`100.00%`) |
| `geth` (1T) | `2,797.67 ms` | `2,725.39 ms` | `27.25 ms` | `1,090.9 MGas/s` | `10,846 tx/s` | `0.66×` | `29,560 / 29,560` (`100.00%`) |
| **Guillotine (`1T --jit`, opt-in, `26535097`)** | `3,557.82 ms` (`1,124.33 ms` @ `thr=512`) | **`914.77 ms`** | **`9.15 ms`** | **`3,250.1 MGas/s`** | **`32,314 tx/s`** | `1.98×` | `29,560 / 29,560` (`100.00%`) |
| **Guillotine Block-STM (`--threads 4`, opt-in)** | `806.98 ms` | **`747.01 ms`** | **`7.47 ms`** | **`3,979.9 MGas/s`** | **`39,571 tx/s`** | `2.42×` | `29,560 / 29,560` (bit-exact vs 1T) |
| **Guillotine Block-STM (`--threads 8`, opt-in)** | `803.63 ms` | **`707.91 ms`** | **`7.08 ms`** | **`4,199.8 MGas/s`** | **`41,757 tx/s`** | `2.56×` | `29,560 / 29,560` (bit-exact vs 1T) |

Reproduce locally:

```console
$ zig build bench                                            # in-repo ReleaseFast suite
$ zig build bench-micro                                      # component microbenchmarks (bytecode, storage, dispatch, pools)
$ rustup toolchain install 1.100.1 nightly-2026-11-28 --profile minimal --no-self-update
$ ./bench/compare/build-all.sh && node bench/compare/run.mjs  # 45-workload cross-EVM suite
$ ./bench/run-evm2-criterion.sh                               # Guillotine inside alloy-rs/evm2's Criterion suite
$ ETHEREUM_RPC_URL=https://... node bench/blocks/fetch.mjs --start 26498000 --count 100
$ node bench/build-evm2.mjs blocks
$ node bench/blocks/run-all.mjs --iterations 5 --warmup 1     # single-threaded 100-block replay
$ zig build bench-blocks -- --threads 8 --iterations 5 --warmup 1  # opt-in deterministic Block-STM replay
$ zig build bench-chains                                      # multi-chain 7-profile sweeps (e.g. Polygon PoS)
$ zig build bench-jit-audit                                   # mainnet JIT false-hit/oracle regret auditor
$ zig build bench-rust-bridge bench-l2-arbitrum               # remade Rust, CLI, and L2 suites (bench/{rust,cli,l2}-suite/)
```

## Verification & Testing

| Layer | Result | Command |
| --- | --- | --- |
| Fast static hygiene gate (`ast-check`, `fmt`, TigerStyle, C ABI, Lean, SMT pins) | 100% passing (`<5 s`, `66` FFI + `2` EVMC symbols, `75` Lean files) | `zig build check` |
| Official EEST state tests (`tests@v21.0.3`, fusions ON & OFF) | `66,652 / 66,652` (`100.00%`, `ReleaseSafe` & `ReleaseFast`) | `zig build state-tests -Doptimize=ReleaseSafe` |
| Zean direct Zig `0.17.1` AIR → Lean `4.35.0` proofs | `55` [`GuillotineZean`](verify/lean/GuillotineZean.lean) + `164` [`GuillotineEthLib`](verify/lean/GuillotineEthLib/MainTheorem.lean) `#audit_proof` theorems (`0` `sorry`) | `zig build verify-zean` (`verify-ethlib`) |
| Hand-authored Lean `4.35.0` proofs, lint gates & differential fuzzer | `20` [`GuillotineVerify`](verify/lean/GuillotineVerify/) modules (`315` public / `365` total theorems), [`GuillotineLint`](verify/lean/GuillotineLint/AxiomCheck.lean) (`0` warnings / 23 linters) + `116,384 / 116,384` (`0` mismatches) | `zig build verify-lean-lint && FUZZ_ITERS=2000 zig build test-lean-diff -Doptimize=ReleaseSafe` |
| SMT bitvector proofs (Bitwuzla + Z3) | `176 / 176` theorems (+ opcode-table audit, `286` source pins) | `zig build verify-smt` |
| Full formal verification suite (LLVM 20 IR + SMT + Lean + Zean/EthLib) | `44 / 44` IR pairs, `176` SMT, `20` Lean, `17` Zean, `24` EthLib & `2` Lint modules | `zig build verify` (`verify-ir`, `verify-smt`, `verify-lean`, `verify-zean`) |
| Core Zig & multi-chain suites (unit, opcodes, fusions, precompiles, L2, chains, fuzz, JIT) | 100% passing (incl. `23` Zig fuzz modules / `144` fuzz test blocks, AArch64+x86_64 JIT, Base Denim, Polygon PoS) | `zig build test && zig build test-chains` |
| Multi-threaded havoc fuzz campaign | `120` targets, `0` open crashes (`.fuzz-crashes/`) | `zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=60 --threads=8` |
| Memory safety audit linter (`MEMORY.md`) | `724 / 724` Zig scopes (`1,956` ops across `266` scanned files) + `30 / 30` Rust FFI exports (`0` drift) | `zig build check-memory-audit` |
| C SDK, EVMC v12 & Rust workspace E2E | 100% passing | `make -f sdks/c/Makefile -o build-core test && zig build test-evmc && cargo test --locked` |
| TypeScript SDK (`@tevm/guillotine`, Node-API & Bun FFI) | `353` Bun tests + Node.js E2E + N-API parity | `cd sdks/typescript && bun test && npm run test:node && bun run test:napi && bun run test:fuzz` |

16,907 Amsterdam EEST cases are skipped because Amsterdam is not yet finalized/implemented. Fetch the pinned fixtures first with `./scripts/fetch-eest-fixtures.sh`. Full methodology and CI coverage are documented in [Testing and verification](docs/src/pages/guides/testing-and-verification.mdx) and [Benchmarks and native JIT](docs/src/pages/guides/benchmarks-and-jit.mdx).

## Memory Safety

Every single allocation, reallocation, container growth, OS virtual-memory mapping (`mmap`/`VirtualAlloc`), thread spawn, FFI heap transfer, and free/deinit/unmap across Guillotine's production Zig codebase (`266` files scanned, `128` files with memory ops, `724` scopes, `1,956` operations) and Rust FFI crates (`30` `extern "C" fn` exports) is audited in **[`MEMORY.md`](MEMORY.md)** and published at **[guillotine.tevm.sh/guides/memory-safety](https://guillotine.tevm.sh/guides/memory-safety)**.

- **4-tier proof hierarchy**: **`[FV]`** Lean `4.35.0` ([`MemoryAudit.lean`](verify/lean/GuillotineVerify/MemoryAudit.lean#L271-L323), [`MemorySafety.lean`](verify/lean/GuillotineVerify/MemorySafety.lean#L236-L354), [`Memory.lean`](verify/lean/GuillotineVerify/Memory.lean), [`JitRuntime.lean`](verify/lean/GuillotineVerify/JitRuntime.lean), [`BlockSTM.lean`](verify/lean/GuillotineVerify/BlockSTM.lean#L193-L198), [`GuillotineZean/MemoryCopy/Proofs.lean`](verify/lean/GuillotineZean/MemoryCopy/Proofs.lean#L478-L488), `549 / 724` scopes) + Bitwuzla/Z3 SMT-LIB2 (`176` source-pinned theorems) → **`[FUZZ]`** leak-checked `std.testing.allocator` & `FailingAllocator` OOM fuzzing (`test/fuzz/memory_oom_audit_fuzz.zig` + `22` fuzz suites, `697 / 724` scopes) → **`[TEST]`** deterministic unit/integration/EEST suites (`724 / 724`) → **`[ARG]`** mandatory structured English safety argument (`724 / 724` scopes + `30 / 30` Rust FFI exports).
- **Zero-allocation-without-audit CI linter**: [`scripts/check-memory-audit.py`](scripts/check-memory-audit.py) (`zig build check-memory-audit`) runs in CI on every push and PR, failing immediately if any new allocation or free is added anywhere in production code without an exact entry, proof links, and safety argument in [`MEMORY.md`](MEMORY.md).

## Usage

### Zig

Add Guillotine to your `build.zig.zon`:

```console
$ zig fetch --save=guillotine https://github.com/evmts/guillotine/archive/refs/tags/v0.1.1.tar.gz
```

Wire the modules you need in your `build.zig` (`evm`, `voltaire`, `crypto`, `precompiles`, `layer2`, `chains`):

```zig
const guillotine = b.dependency("guillotine", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("evm", guillotine.module("evm"));
exe.root_module.addImport("voltaire", guillotine.module("voltaire"));
// Optional: exe.root_module.addImport("layer2", guillotine.module("layer2"));
// Optional: exe.root_module.addImport("chains", guillotine.module("chains"));
```

Execute bytecode:

```zig
const std = @import("std");
const evm = @import("evm");
const voltaire = @import("voltaire");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var db = evm.Database.init(allocator);
    defer db.deinit();

    var vm = try evm.MainnetEvm.init(
        allocator,
        &db,
        .{
            .chain_id = 1,
            .number = 1,
            .timestamp = 1700000000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = voltaire.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = @splat(0),
        },
        .{ .gas_limit = 1_000_000, .coinbase = voltaire.ZERO_ADDRESS, .chain_id = 1 },
        0,
        voltaire.ZERO_ADDRESS,
    );
    defer vm.deinit();

    const target = voltaire.Address.fromU256(0xc0);
    // PUSH1 2, PUSH1 3, ADD, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
    const code = [_]u8{ 0x60, 0x02, 0x60, 0x03, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };
    const code_hash = try db.set_code(&code);
    var acct = evm.Account.zero();
    acct.code_hash = code_hash;
    try db.set_account(target.bytes, acct);

    var res = vm.call(.{ .call = .{
        .caller = voltaire.Address.fromU256(0xa1),
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    defer res.deinit(allocator);
}
```

### TypeScript (Node.js & Bun)

```ts
import { Address, Bytes, GuillotineEvm, U256 } from '@tevm/guillotine'

using evm = await GuillotineEvm.create()

const alice = Address.fromHex('0x00000000000000000000000000000000000000a1')
const contract = Address.fromHex('0x00000000000000000000000000000000000000c0')

// PUSH1 2, PUSH1 3, ADD, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
await evm.setCode(contract, Bytes.fromHex('0x600260030160005260206000f3'))

const result = await evm.call({
  caller: alice,
  to: contract,
  value: U256.zero(),
  input: Bytes.empty(),
  gas: 100_000n,
})

console.log(result.success, U256.fromBytes(result.output.toBytes()).toBigInt()) // true 5n
```

### C FFI

Build the shared library with `zig build shared -Doptimize=ReleaseFast -Dstrip=true` (or grab a prebuilt binary from [Releases](https://github.com/evmts/guillotine/releases)), include [`sdks/c/include/guillotine.h`](sdks/c/include/guillotine.h), and link `-lguillotine_ffi`:

```c
#include <string.h>
#include "guillotine.h"

int main(void) {
    guillotine_init();

    BlockInfoFFI block = {
        .number = 1, .timestamp = 1700000000,
        .gas_limit = 30000000, .chain_id = 1, .base_fee = 1,
    };
    EvmHandle *evm = guillotine_evm_create(&block);

    uint8_t addr[20] = {0};
    addr[19] = 0xc0;
    uint8_t code[] = {0x60, 0x02, 0x60, 0x03, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3};
    guillotine_set_code(evm, addr, code, sizeof(code));

    CallParams params = {0};
    memcpy(params.to, addr, 20);
    params.gas = 100000;
    params.call_type = GUILLOTINE_CALL;

    EvmResult *res = guillotine_call(evm, &params);
    guillotine_free_result(res);
    guillotine_evm_destroy(evm);
    guillotine_cleanup();
    return 0;
}
```

### Other languages

Rather than maintaining stale wrapper packages for every language, Guillotine ships a stable C ABI plus a guide and agent skill for generating native bindings (Python, Go, Rust, Swift, Kotlin):

- Guide: [docs/building-custom-sdks.md](docs/building-custom-sdks.md)
- Agent skill: [.agents/skills/guillotine-sdk-builder/SKILL.md](.agents/skills/guillotine-sdk-builder/SKILL.md)
- Rust REVM-compatible adapter (backed by vendored [`guillotine-mini`](https://github.com/evmts/guillotine-mini)): [`evmts/guillotine-rs`](https://github.com/evmts/guillotine-rs)

## Compiling / Developing

Prerequisites:

- **Zig `0.17.1`** (stock toolchain; `preserve_none` tailcalls are built in, no compiler fork needed)
- **Rust stable** (builds the BN254/BLS12-381 static crypto wrappers automatically via `build.zig`)
- **Bun** (optional, for `sdks/typescript`)
- **Lean `4.35.0`**, **Zean** (`okcontract/zean`), and **Bitwuzla / Z3** (optional, for `verify-zean`, `verify-lean`, `verify-ir`, and `verify-smt`)

Common commands (run from repository root):

```console
$ zig build                       # build libraries and tools
$ zig build check                 # <5s static hygiene: ast-check, fmt, TigerStyle, C ABI, Lean, SMT pins
$ zig build check-memory-audit    # enforce MEMORY.md coverage across all production allocs/frees
$ zig build test                  # unit, opcode, integration, L2, precompile, fusion, modexp, fuzz, jit
$ zig build test-chains           # multi-chain unit + real-EVM host tests (e.g. Polygon PoS)
$ zig build test-evmc             # EVMC ABI v12 integration tests
$ zig build shared -Doptimize=ReleaseFast -Dstrip=true
$ zig build state-tests -Doptimize=ReleaseSafe
$ zig build bench                 # in-repo ReleaseFast suite
$ zig build bench-micro           # component microbenchmarks
$ zig build bench-chains          # multi-chain 7-profile sweeps
$ zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=30
```

Incremental subsystem builds, caching, and CI workflows are orchestrated with [Smithers](https://smithers.sh) (`.smithers/PACKAGE.ts`, `scripts/smthrs targets`), which is maintainer engineering/CI tooling and is never required to embed or run Guillotine.

## Tevm Ecosystem

Guillotine is the high-performance Zig execution engine in the **Tevm** Ethereum stack:

| Layer | Project | Role |
| --- | --- | --- |
| **Primitives & Crypto** | [Voltaire](https://voltaire.tevm.sh) (`evmts/voltaire`) | Ethereum primitives (`Address`, `Hash`, `U256`, RLP, ABI, SSZ) and native cryptography in Zig, TypeScript, and C ABI |
| **EVM Engines** | **Guillotine** ([guillotine.tevm.sh](https://guillotine.tevm.sh), `evmts/guillotine`) | High-performance Zig `0.17.1` EVM (3-tier adaptive execution, native JIT, Block-STM, L2/multi-chain, C/EVMC/Node-API/Bun) |
| | [guillotine-mini](https://mini.tevm.sh) (`evmts/guillotine-mini`) | Minimal, spec-first Zig reference EVM (Frontier–Osaka + Bogotá EIP-8141, compact WASM ABI, Lean 4 oracle) |
| **Nodes & Plugins** | [ZEVM](https://zevm.sh) (`evmts/zevm`) | Embeddable Zig Ethereum execution and light-client node (`Voltaire` + `Guillotine`, `flat_lsm`, JSON-RPC, Engine API, shadow-diff, MCP) |
| | [`ape-zevm`](https://github.com/evmts/ape-zevm) (`evmts/ape-zevm`) | ApeWorX Python plugin for ZEVM |
| | [Tevm](https://tevm.sh) (`evmts/tevm`) | TypeScript Ethereum node and developer toolkit for Browser, Bun, Deno, and Node.js |
| | [`tevm-effect`](https://github.com/evmts/tevm-effect) (`evmts/tevm-effect`) | Effect-native Tevm interface over ZEVM and Voltaire |
| **Apps & Frameworks** | [Stax](https://stack.tevm.sh) (`evmts/stax`) | Local-first, agentic full-stack Ethereum framework, Simulator Studio, and trustless wallet browser |
| | [Tevm Games](https://games.tevm.sh) (`evmts/tevm-games`) | Local-first browser arcade with Zig/WASM games and verifiable state channels on Base |
| **Benchmarks** | [`benchmark-methodology`](https://github.com/evmts/benchmark-methodology) · [`evm-client-benchmarks`](https://github.com/evmts/evm-client-benchmarks) | Cross-client Ethereum execution benchmarks ([benchmarks.tevm.sh](https://benchmarks.tevm.sh)) |

## Documentation

- Public docs site: [guillotine.tevm.sh](https://guillotine.tevm.sh) · [The Tevm stack](docs/src/pages/stack.mdx)
- Docs index: [docs/README.md](docs/README.md)
- Memory safety audit & proof registry: [MEMORY.md](MEMORY.md) · [guillotine.tevm.sh/guides/memory-safety](https://guillotine.tevm.sh/guides/memory-safety)
- Multi-chain pattern & top-20 spec matrix: [docs/dev/CHAINS-PATTERN.md](docs/dev/CHAINS-PATTERN.md)
- Live benchmarks & methodology: [benchmarks.tevm.sh](https://benchmarks.tevm.sh) · [bench/site/METHODOLOGY.md](bench/site/METHODOLOGY.md)
- Architecture & internals: [docs/dev/ARCHITECTURE.md](docs/dev/ARCHITECTURE.md)
- Changelog: [CHANGELOG.md](CHANGELOG.md)
- Contributor rules & engineering standards: [AGENTS.md](AGENTS.md) · [CONTRIBUTING.md](CONTRIBUTING.md)

## License

[MIT](LICENSE)
