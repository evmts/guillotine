# Changelog

All notable changes to Guillotine are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Documentation

- Several pages and header comments described tier promotion and the default JIT policy wrongly. `tier_policy.admission` defaults to `.self_gas`, not `.ski_rental_ticks`. A block runs in Tier 1 on its second counted visit, not its third. `cold_tier0_osr_gas` is kept for compatibility and no longer decides when code is promoted.
- The install pages now say that `@tevm/guillotine` 0.1.1 runs only in Bun.
- Tests now run the getting-started and README examples and compare every documented `EvmConfig` default with `src/evm_config.zig`.

### Execution traces

- The tracer reconstructs `SHL` and `SHR` before subtraction in constant-folded code. It previously lost instructions and could report an incorrect program counter after the shift.
- The CLI emits `stack_truncated: true` when a displayed stack omits words. The comparison script rejects these captures. Recapture with `--stack-items 1024` for a complete comparison.

### Benchmark comparisons

- The performance gate now returns `INCONCLUSIVE` if either run lacks the requested clean pairs or the control lacks a finite drift measurement. Reruns clear the previous aggregate before setup.
- `bench-compare.py` matches successful results by name, mode and hardfork even when another mode failed. Duplicate rows are rejected. Timings exactly at the configured percentage threshold no longer cross it through rounding.

### Parallel block execution

- A contract reading the beneficiary balance twice could observe two different tips in the same attempt if a lower transaction published its fee between the reads. Keep the first tip total until validation. A change from an earlier transaction forces a retry.
- A transaction that read an account or slot still being written by an earlier transaction ended the block with `error.HostFailure` instead of retrying. The end-of-transaction reset cleared the reason before the scheduler could read it.

### JSON-RPC provider responses

- **`src/provider`:** `Provider` and `HttpTransport` no longer panic on an HTTP response that does not fit in the socket buffer with its head. `getBlockByNumber`, `getBlockByTag`, `call` and the `example_mainnet` program compile again and accept the block members nodes really send. A JSON-RPC error that carries `data`, such as a reverted `eth_call`, is `error.JsonRpcError` instead of `error.InvalidResponse`, and its message is logged as a warning instead of an error.

### JSON-RPC provider limits

- **`src/provider`:** `HttpTransport` now enforces its request and connection timeouts. Both were stored and never read, so a stalled node blocked the caller for as long as it kept the connection open. A timed out attempt is retried like other transient errors, and zero sets no limit. `RateLimiter` carries the fraction of a token over to the next refill, so the configured rate is reached at any polling interval, and it no longer overflows at very large rates. A connection that fails in the middle of a response body is a transport error in `HttpTransport` and `Provider` instead of a panic. The examples in `src/provider/README.md` and `src/provider/root.zig` use the API that exists.

### CI reliability and FFI fuzz campaign split

- **SMT `jit_arm64_mul2x2_equiv`**: Added `(set-option :smt.arith.solver 2)` to select an alternative NIA engine after the default timed out on CI. Proof, hypotheses, claim, and solver pin are unchanged. Also fixed the SMT fallback retry to skip retrying the identical solver on a solver-pinned timeout.
- **Linux CI lane split**: The monolithic Linux `build-test` job is split into 7 independent clean VM lanes (`build-rust`, `test-unit`, `engine`, `integration`, `smoke-core-storage`, `smoke-c`, `smoke-evmc`) to reduce accumulated resource use per runner and isolate failures. Each lane has its own Zig cache key, resource diagnostics (`df`/`free`/`time -v`), and bounded Cargo workers. Cargo cache keys are shared across lanes. macOS keeps one job.
- **Chain host test shard** Split `chains-host-tests` into a primary shard (`src/chains_package.zig`, remaining hosts) and a secondary shard (`src/chains_secondary_host_tests.zig` for gnosis, cronos, mantle, polygon, avalanche, flare, monad) to reduce peak compile memory. The secondary compilation is serialized after the primary so parallel defaults never stack both high-memory compiles. All host tests are preserved.
- **FFI fuzz campaign partition**: The monolithic `ffi` fuzz suite (17 targets) is split at comptime into `ffi_c` (5 C API + 3 C API extension targets), `ffi_evmc` (3 pure EVMC targets), and `ffi_storage` (6 storage/trie targets) via `-Dfuzz-suite=ffi_c|ffi_evmc|ffi_storage`. The aggregate `ffi` and `all` suites preserve the original 17 targets in order. Each sub-suite compiles independently (lazy imports) after a CI KILL was recorded during LLVM compilation of the monolithic FFI build. `scripts/test_ffi_partition.py` validates the partition, switch arms, and CI wiring. `fuzz.yml` and CI smoke steps schedule each sub-suite independently.

### Opcode `0x44` on four chain hosts

- **BSC, Polygon, Avalanche and Flare hosts:** opcode `0x44` returns the block's `difficulty`, as `bnb-chain/bsc`, `0xPolygon/bor`, `ava-labs/coreth` and `go-flare` do. The hosts dropped `difficulty`, so contracts read `prev_randao`, or zero at a fork before the Merge. `Block` in `src/chains/tx_types.zig` has a new `difficulty` field, and `guillotine_evm_create_for_chain` and `guillotine_set_block_info` pass it on. **Callers that execute blocks of these chains must now set `difficulty`.**

### Performance engineering toolkit (`scripts/perf-toolkit.py`)

- **New `perf-toolkit.py` v2** — four composable subcommands (pure stdlib Python >= 3.9.6, JSON artifact I/O):
  - `hotpath`: parses single-event `LC_ALL=C perf report --stdio --no-children --no-call-graph --sort comm,dso,symbol`, exact DSO filtering, rejects empty results and multi-event reports.
  - `cache --mode hardware`: parses `perf stat -x ';'` for `{cache-references,cache-misses}`, computes misses-per-reference only with both events present, full 100% coverage, nonzero refs, and misses <= refs; null rate + warning for multiplexing, unsupported, malformed, or any anomaly. `--mode software`: consumes application-level JSON `{name, definition, hits, misses}` with strict validation (non-blank strings, exact non-negative integers excluding booleans), computes hit_rate/miss_rate (null for zero total).
  - `tracebench`: bounded `subprocess.run` with timeout/check invoking trusted Guillotine executable for `sim`, `trace --tracer struct --stack-items 0 --max-steps 256`, and `bench --warmup 1 --iters 3` on the same bytecode, alternating order. Reports `paired_deltas_ns` (array of `trace_i - sim_i`) and `overhead_ns` = median of paired deltas. Validates parity every round and cross-round. Requires `struct_logs`, `total_steps`, `truncated`, `median_ns_per_op`. No raw output/logs/stderr/bytecode in report or errors. Fails closed on missing fields, malformed JSON, timeout.
  - `codegen`: GNU `objdump -d -l --no-show-raw-insn` parser, only `elf64-x86-64`/`elf32-i386`. Recognizes `calll`/`jmpl` (i386 AT&T) and `callq`/`jmpq`. Source refs for absolute, relative, and `;`-prefixed paths. `--require-dso` required with `--hotpath`; filters hotpath by DSO before join; handles duplicate symbols. Rejects empty objdump. Reports address+insn even without source info. Separates observations from hypotheses with concrete verification suggestions.
- **4 Smithers flows**: `hotpath-profile`, `cache-analysis`, `trace-bench-pair`, `codegen-inspect` (manual, no automated triggers).
- **Tests** (`scripts/test_perf_toolkit.py`): 40+ cases including negative/rejection (multi-event, missing fields, malformed JSON, timeout, bool-as-int, blank name, --top 0, ARM rejection), CLI end-to-end, mocked subprocess, deterministic seeded property tests. Integrated into `test-devx-scripts` in `.smithers/PACKAGE.ts`.
- **Fixtures** (`scripts/perf-samples/`): committed `perf-report-sample.txt`, `perf-stat-hw-sample.txt`, `sw-cache-sample.json`, `objdump-elf64-sample.txt` for offline smoke testing.

### Dynamic `JUMP` return-address prefetch (Tier 1 and x86-64 Tier 2)

Measured on the 1,000-block mainnet replay (`26,498,000`–`26,498,999`, `298,346 / 298,346` receipts exact in every run), `AMD EPYC 7443P`, base `6b2d6502`, base and candidate run concurrently on two idle cores swapped every round, best-pass process CPU time:
- **No JIT: `-3.15%`** (se `0.47`, 4 of 4 rounds with an idle SMT sibling; 7 of 8 rounds overall). **`--jit --jit-threshold 256`: `-5.08%`** (se `0.54`, 6 of 6 clean rounds; 8 of 8 overall), of which the Tier 1 part alone is `-2.28%` and the x86-64 JIT part `-2.24%`.
- **Mechanism:** a dynamic `JUMP` that returns from an internal call waited about 100 cycles for the jump-table entry of its target, which is rarely in the cache. Tier 1 (`src/frame/block_schedule.zig`) now puts a prefetch item before every unfused `PUSH1`–`PUSH4` whose value is the PC of a `JUMPDEST` byte, and the x86-64 JIT (`src/jit/x86_64_codegen.zig`) emits `PREFETCHT0` of the table entry at the same pushes. Gas, stack and tracer behaviour are unchanged. AArch64 JIT code is unchanged (not measured there).
- **Microbenchmark:** `tier1/internal_call_returns_cold` in `zig build bench-micro` (2,048 contracts called in turn, 160 internal calls each) runs 15% to 24% faster.
- **Tried and dropped:** a per-site last-target inline cache on the dynamic `JUMP` hit 56% of the time and made the replay 1.2% slower.

### PGO and BOLT build pipeline

- **`scripts/build-pgo-bolt.sh` (Linux):** rebuilds `guillotine-bench-blocks` with LLVM `-O3 -fprofile-use` and `llvm-bolt`, trained out of sample. Zig 0.17.1 has no `-fprofile-use`, so the script compiles Zig's unoptimized LLVM bitcode with an external `clang` and Zig links the object. It fails unless every binary reproduces every training-bundle receipt with and without `--jit`.
- **Measured (AMD EPYC 7443P, one core, 1,000 mainnet blocks `26,498,000`–`26,498,999`, `298,346 / 298,346` receipt parity, profile from the 100 preceding blocks):** interpreter cold replay `12,330 ms` → `11,496 ms` (`-6.8%`), fully cached `11,785 ms` → `11,063 ms` (`-6.1%`); Tier 2 JIT cold `11,407 ms` → `10,995 ms` (`-3.6%`), fully cached `10,656 ms` → `9,946 ms` (`-6.7%`). With `-Dbench-keccak-cache=true` the interpreter cold replay is `10,607 ms` (`-14.0%`). See [docs/performance/PGO-BOLT.md](docs/performance/PGO-BOLT.md) for method and noise.
- **New `guillotine-bench-blocks` build options (all off by default):** `-Dbench-emit-relocs`, `-Dbench-blocks-object=<file.o>`, `-Dbench-profile-runtime=<libclang_rt.profile.a>`, `-Dbench-keccak-cache`.
- **`scripts/bolt-sanitize-symbols.py`:** rewrites `.cold` / `.warm` inside Zig symbol names so `llvm-bolt` does not mistake them for split-function fragments.

### Performance & Architecture (Three-Tier Adaptive Execution)

Measured at commit `e2a19f64` (`ReleaseFast`, 3 interleaved alternating rounds, 0-tolerance gas + byte-for-byte output differential parity, `66,652 / 66,652` EEST across all 14 forks with fusions on and off, and `29,560 / 29,560` 100-block receipt parity — beating every competing EVM by `>= 5%` across all `129 / 129` comparable rows on Apple M3 Max and Linux x86_64):
- **Cross-EVM warm interpreter (`#1` on `25 / 25` workloads on both platforms):**
  - Apple M3 Max: **`2.38×`** geomean vs `revm` / **`2.12×`** vs `evm2` (`2.63×` Classic, `2.69×` Mainnet DeFi, `2.37×` Hot-Loops, `1.68×` Precompiles; `snailtracer` `27.89 ms`, `burntpix` `17.17 ms`, `uniswap_v3_pool` `7.58 µs`, `loop_staticcall` `21.46 µs`).
  - Linux x86_64 (`AMD EPYC 7443P`, pinned CPU 28): **`2.33×`** geomean vs `revm` / **`1.68×`** vs `evm2-nightly-tco` (`--cfg tco`) / **`2.02×`** vs `evm2-stable-packed`.
- **Cross-EVM cold first-run (`#1` on `25 / 25` workloads on both platforms):**
  - Apple M3 Max: **`2.68×`** geomean vs `revm` / **`2.19×`** vs `evm2` (`seaport` **`1.04 µs`**, `fiat_token` **`875 ns`**, `uniswap_v3_pool` **`13.50 µs`**, `snailtracer` **`28.90 ms`**, `burntpix` **`18.07 ms`**).
  - Linux x86_64: **`2.50×`** geomean vs `revm` / **`1.68×`** vs `evm2-nightly-tco` / **`1.96×`** vs `evm2-stable-packed`.
- **100-block Ethereum mainnet replay (`26,498,000`–`26,498,099`, `29,560` txs, `2.973B` gas):**
  - Apple M3 Max (`1T`): **`1,137.68 ms` cold** (`-16.4%` vs `evm2` `1,360.67 ms`) / **`1,061.43 ms` warm** (`2,801.0 MGas/s`, `1.56×` vs `revm`, `-20.3%` vs `evm2` `1,331.29 ms`); opt-in `1T --jit` **`784.15 ms`** (`3,791.4 MGas/s`); opt-in 8-thread deterministic Block-STM **`557.49 ms`** (`5,332.9 MGas/s`, `53,023 tx/s`).
  - Linux x86_64 (`1T`, pinned CPU 28): **`1,190.00 ms` cold** (`-8.4%` vs `evm2-nightly-tco` `1,298.93 ms`, `-15.4%` vs `evm2-stable-packed` `1,406.77 ms`) / **`1,107.71 ms` warm** (`2,684.0 MGas/s`, `1.63×` vs `revm`, `-14.0%` vs `evm2-nightly-tco`); opt-in `1T --jit` **`1,004.03 ms`**; opt-in 8-thread Block-STM **`707.91 ms`** (`4,199.8 MGas/s`).
- **`preserve_none` TCO Tier 0 + block-by-block Tier 1 (`src/frame/tco_tier0.zig`, `src/frame/block_schedule.zig`, `src/frame/baseline_interpreter.zig`):** Zero-schedule direct bytecode tail-call Tier 0 with lazy JUMPDEST bitmaps, scaled OSR promotion, and per-basic-block Tier 1 schedule emission.
- **Tier 2 zero-LLVM native JIT (`src/jit/`, AArch64 & x86_64, `#1` on `25 / 25` vs `evm2-jit` LLVM 23 & `revmc` LLVM 22 on Apple M3 Max):** Intra-block virtual register stack, 64-bit narrow-word fast paths, inline `MLOAD`/`MSTORE`/`CALLDATALOAD`/`DIV`/`MOD`/`CLZ`, direct `SLOAD`/`SSTORE`/`KECCAK`/`STATICCALL` bridges, and full stateful host trampolines. Compiles in `4–909 µs` (`1,000×–13,000×` faster than LLVM) with **`11.54 ms`** `snailtracer`, **`6.53 ms`** `burntpix`, **`2.25 µs`** `uniswap_v3_pool`, **`16.96 µs`** `curve_stableswap`, and **`3.49 ms`** `erc20_transfer`.
- **Fast native precompiles & EIP-7702:** Pure-Zig GLV + 5×62-bit Safegcd `ECRECOVER` (`26.6 µs`), ARMv8.2 SHA3 Keccak (`keccak_fast.zig`), `blst` EIP-2537 `BLS12-381` (`3.67 µs`), pure-Zig `BN254` pairing (`459 µs`), HW `SHA256` (`0.96 µs`), CIOS-squaring `MODEXP` (`945 µs`), and allocation-free 41-byte stack-buffer EIP-7702 `Authorization.signingHash`.
- **EVM hot-paths & compact state:** Per-`Evm` `SlabPool` (`src/internal/slab_pool.zig`), compact inline call stack (`<= 16` inline frames) & inline DB overlay, inline frame memory & access-list fast paths, native `preserve_none` `STATICCALL`/`DELEGATECALL`/`RETURN`/`REVERT`/`MSTORE` handlers, direct precompile dispatch, read-only `STATICCALL` snapshot bypass (`innerReadonly`), plain 21k EOA transfer fast path (`plainTransfer`), and direct-mapped `Database.cachedCode` + `DispatchCache.hints`.
- **Opt-in deterministic Block-STM (`src/block/`) & multi-EVM 100-block runners (`bench/blocks/runners/{evm2,ethrex,geth}/`, `bench/blocks/run-all.mjs`):** Persistent worker pool, lock-free scheduler with envelope hints, value validation, and bit-exact post-state parity verified across `1–16` threads.

### Wave 2–4 Baseline Performance

Measured with the ReleaseFast benchmark runner against Wave 1 `main` (`40683f91`, pinned x86_64 Linux,
6 symmetric runs): ~1.4x geometric mean over 41 workloads (~1.5x EVM-only), up to 2.8x on warm SSTORE
and 2.4x on cold SSTORE.

- A transaction no longer rewrites the 1,025-entry call stack, re-inserts the fork's precompiles
  into the access list, or asks the kernel for its thread id.
- The call arena keeps at most its configured capacity after an oversized transaction (with safe warm
  re-seeding on non-shrinking allocators).
- SLOAD and SSTORE hash a slot once (`storage/slot_hash.zig`, 4-limb multiply-fold + SplitMix64
  avalanche) and record state-dump touches once per transaction. `SlotStore` keeps the per-address
  non-zero count; an overwrite never allocates.
- RETURN, REVERT, and CREATE hand their arena copy to the result; CALL/CALLCODE reuse preflight account
  lookups; the return-data buffer is reused.
- Static jumps enter their successor block from the jump handler; the schedule owns one
  bucket-table jump table.
- Frame memory keeps its address and size inline (`MemoryConfig.flat`), and an MSTORE that grows
  in-capacity pooled memory stays on the register ABI with zero allocator/memset spills.
- `simulate()` skips clean overlay tables on both reads and clears.
- Cached analyses keep no per-byte bitmap; the dispatch cache finds a free slot through a bitmap.

### Added

- **Multi-chain EVM framework & Polygon PoS (`src/chains/`, `src/chains_package.zig`, `chains` module):**
  - `ChainSpec`, `ChainId` registry, 7 comptime `EvmProfiles` (`portable`, `optimized`, `keccak_cached`, `jit_balanced`, `jit_aggressive`, `tier1_only`, `no_fusion`), reusable `ChainHost` (`BaseFeeSink`, `GasAccountingModel`, EIP-7702/7623/161, zero-gas system calls), `EvmConfig.disabled_precompiles`, and 256 KiB `FrameConfig.max_bytecode_size` ceiling.
  - Reference Pattern Chain #1: **Polygon PoS** (`137` mainnet / `80002` Amoy, `src/chains/polygon/`), pinned to `0xPolygon/bor` (18 Bor hardforks London–Salvador, `BurntContract` transitions, Ahmedabad 32 KiB code cap, PIP-58/75/79 EIP-1559, P256VERIFY repricing, KZG suppression, Rio coinbase, Bor StateSync), 4 leak-checked fuzz targets (`test/fuzz/chains/polygon_fuzz.zig`), 7-profile sweep (`zig build bench-chain-polygon`), and C-ABI vs Polygon-tuned `revm` comparator (up to `8.27×` on M3 Max, 0-tolerance parity). See `docs/dev/CHAINS-PATTERN.md`.
- **Base Mainnet tip (`src/layer2/base/native/`):** `Azul` (Osaka), `Beryl`, `Cobalt`, and `Denim` support including stateful native precompiles (`ActivationRegistry`, `PolicyRegistry` V1–V3, `B20Factory`, `B20Token` V1–V3, `TxContext`, `NonceManager` via `Evm.setStatefulPrecompileDispatcher`), 200 ms `BaseTimeSchedule`, and dedicated fuzz suite (`test/fuzz/base_native_fuzz.zig`).
- **Post-Quantum & Hegotá readiness (`Hardfork.AMSTERDAM`, `Hardfork.BOGOTA`):** `EIP-8141` Frame Transactions (`0x06`, `APPROVE`, `TXPARAM*`, `FRAMEDATA*`, `FRAMEPARAM`), `EIP-8250` keyed nonces, `EIP-8288` pluggable `ProofVerifier` hook, and opt-in pure-Zig PQ precompile pack (`0x0200`–`0x0204`: FIPS-204 `ML-DSA-44/65/87`, negacyclic `NTT`, Keccak-256 `LeanSphincs` V2).
- **Deep memory safety audit & CI linter (`MEMORY.md`, `scripts/check-memory-audit.py`, `zig build check-memory-audit`):** 100% inventory of all `724` production Zig scopes (`1,956` ops across `266` scanned files) and `30` Rust FFI exports under a 4-tier proof hierarchy (`[FV]`/`[FUZZ]`/`[TEST]`/`[ARG]`), discovering and fixing **29** real memory-safety defects plus exhaustive `FailingAllocator` OOM fuzzing (`test/fuzz/memory_oom_audit_fuzz.zig`).
- **Online Ski-Rental JIT admission, async background JIT & mainnet auditor (`src/jit/`):** Self-calibrating `.ski_rental_ticks` (`rdtsc`/`cntvct_el0`, `jit_ski_mult_x10 = 30`) and deterministic `.self_gas` policies, separated 4-way decaying hotness directory with TinyLFU eviction (`jit_cache_capacity` default `256`), optional background compiler threads (`src/jit/async_compiler.zig`, `bg_workers`), Linux dual RW/RX `memfd` `ExecPool`, 2 MiB scratch retain, direct C-ABI trampolines (`EXTCODESIZE`/`EXTCODEHASH`/`BALANCE`/`SELFBALANCE`/`MCOPY`), direct `TLOAD`/`TSTORE`, Tier 1 warm-slot reuse, Barrett `MULMOD` (`src/core/barrett_mulmod.zig`), Round-0 Keccak, ARM64 BN254/NEON, and mainnet JIT false-hit/oracle auditor (`src/jit/audit.zig`, `zig build bench-jit-audit`).
- **Wave 1 & 2 formal verification, fuzzing & static hygiene:**
  - **Zean → `ethereum/EthLib` refinement (`verify/lean/GuillotineEthLib/`, `zig build verify-ethlib`):** `164` `#audit_proof` theorems with `MainTheorem.lean` reviewer entrypoint, 6-category host decomposition, recursive multi-frame `processMessage`/`processCreateMessage` refinement, closed `statusMemCapExceeded` & error-bijection postconditions, and constructive non-vacuity witness (`NonVacuity.lean`), alongside `55` `GuillotineZean` `#audit_proof` theorems.
  - **Hand-authored Lean 4, SMT & LLVM 20 IR:** `GuillotineVerify` expanded to **`19` modules / `286` public (`330` total) theorems** (adding `MemoryAudit.lean`, `WarmSlotAndBlockSchedule.lean`, Block-STM, EIP-161/2929/2200/1559, EvmcHostDb), **`176 / 176` SMT-LIB2 proofs across `286` source pins**, **`44 / 44` LLVM 20 IR pairs** with tightened poison checks, and dedicated `.github/workflows/verify.yml`.
  - **Fuzzing:** Expanded to **`23` Zig fuzz modules (`144` test blocks)** and **`120` multi-threaded `fuzz-campaign` targets** plus `zig build test-fuzz-fast`.
  - **Fast static hygiene (`zig build check`, `scripts/check-fast.sh`):** <5s gate covering `ast-check`, `fmt`, block-aware TigerStyle & handler-hook linter (`scripts/check-tigerstyle.py`), unit-test inventory, C ABI parity (`66` FFI + `2` EVMC symbols), Lean hygiene (`71` files, 0 `sorry`/`axiom`), and solver-free SMT pin check, plus daily Smithers Cloud gardening & formal-verify workflows.
- **Spec-driven benchmark site & Ultra-Realistic 1000-block protocol (`bench/site/`, `bench/site/METHODOLOGY.md`):** Modular `@bench/ui` dashboard, 3-regime 1000-block protocol, canonical top-32 mainnet contract list, and remade Rust/CLI/L2 benchmark suites (`bench/{rust,cli,l2}-suite/`).
- `EvmConfig.enable_keccak_cache` (default `false`): opt-in 131,072-entry thread-local Keccak-256
  cache for inputs ≤ 128 bytes (`src/instructions/keccak_cache.zig`), matching
  `alloy-primitives/keccak-cache-global`.
- `EvmConfig.track_state_dump` (default `true`): `false` compiles state-dump tracking out and makes
  `Evm.dumpState` return `error.StateDumpDisabled`.
- **Component microbenchmark suite (`zig build bench-micro` / `bench-micro-build`):** isolates
  bytecode analysis, storage, dispatch, and pool hot paths without full transaction harness overhead.
- **`alloy-rs/evm2` v1.0.0 Criterion bridge & expanded 45-workload comparison (`bench/compare/`):**
  C-ABI bridge (`zig build bench-evm2-bridge`, `./bench/run-evm2-criterion.sh`,
  `bench/compare/EVM2_CRITERION.md`), 20 new mainnet/precompile/stress workloads (45 total), and
  isolated Peak RSS (`ru_maxrss`) tracking.
- `verified_ops`: `mulmodDirect`, `mulmodRef`, `mulmodU64`, `pushDivU64`, `pushDivRef` and the
  free-slot bitmap helpers, with SMT theorems.
- **Core, precompile, and Tier 0/1/2 optimizations (Waves 1–4):**
  - Lazy `kzg_setup.initPointEval()` in `Evm` and `MinimalEvm` (~425× faster cold CLI startup),
    custom `<0.3 ms` `blst` KZG point-evaluation verifier, and pluggable assembly-backed
    `aws-lc-rs` `P256VERIFY` (`0x100`) with pure-Zig fallback.
  - `WarmSlotCache` SLOAD/SSTORE parity, `SlotStore` index cache, contiguous 16-stack
    `FrameStackPool` chunks (`max_retained = 64`), O(1) tail-pop on `AccessList.revert`, STOP-sentinel
    code storage in `Database.CodeMap`, native register-ABI fast paths for warm nested
    `CALL(value=0)` and `DELEGATECALL`, and smaller cold footprints (`arena_capacity_limit`
    64 → 4 MiB, `initial_slab_size` 64 → 32 KiB).
  - ARM64 & x86_64 Tier 2 JIT: all 10 environment opcodes inlined directly from `JitContext`,
    refcounted 4 KiB-aligned 256 KiB `MAP_JIT` `ExecPool`, forward static `PUSH;JUMP`
    register-carry, fused `LDP` ptr+len bounds checks, Hacker's Delight const signed `SDIV` magic,
    x86_64 GPR register allocator, loop-carried GPRs, and inline SSE `MCOPY`.

### Changed

- `ParallelExecutor.Stats.work` reports worker time by activity (execute, aborted, publish, validate, idle,
  wake, join); `guillotine-bench-blocks --threads N` prints it as a `Workers (...)` line for the cold and
  the last run, and accepts `--spin-us`.

- `EvmConfig.arena_capacity_limit` default reduced from `64 MiB` to `4 MiB` (per-call growth still
  unbounded up to `GrowingArenaAllocator.MAX_ABSOLUTE_CAPACITY`, trimmed back after the call).
- `DispatchSchedule.jump_table` replaces `Dispatch.createJumpTable` and `DispatchSchedule.jumpdests`.
- `GrowingArenaAllocator.resetRetainCapacity` returns `void`: it can no longer fail.
- `Database.storage_slot_counts` is gone; use `Database.storage.nonZeroCount(address)`.
- `CallResult.accessed_addresses` lists the fork's precompiles first.
- `EvmConfig.tier_policy` (`TierPolicy`, `src/jit/tier_policy.zig`) replaces the flat `jit_hot_threshold`,
  `jit_cache_capacity`, `jit_admission`, `jit_min_code_bytes`, `jit_gas_min`, `jit_gas_per_byte`,
  `jit_ski_mult_x10`, `jit_compile_floor_bytes`, `jit_enable_templates`, `jit_async_workers`,
  `jit_async_ski_mult_x10` and `jit_llvm_*` fields. `compile` (`.sync` or `.{ .background = n }`)
  replaces the worker count. Defaults changed: `compile = .sync` and `enable_templates = false`
  (were one background worker and templates on); `TierPolicy.background` restores both. On the
  1,000-block mainnet replay pinned to one core the old defaults ran Cold 8–9% slower than `thr=256`. It adds `max_code_bytes` (longest bytecode that
  may compile) and `max_native_bytes`. `.eager` and `.callCount(n)` cover the old
  `jit_hot_threshold = 0` and `= n` settings. An invalid policy is a compile error. The C ABI field
  `jit_hot_threshold` is unchanged.
- `Memory.copyPaddedGrowing` grows and writes in one step for `CALLDATACOPY`, `CODECOPY`, `EXTCODECOPY`
  and `RETURNDATACOPY`: an expanding copy zero-fills only the gap before the destination and the word
  padding after it, not the payload range.
- `bench/blocks`: the untimed prestate-discovery pass runs on its own thread, so the Cold pass starts
  with empty thread-local state (Keccak cache table, Barrett modulus cache).

### Fixed

- Block-STM (`src/block/scheduler.zig`): a worker now checks whether the block is complete before it parks.
  A worker whose last poll lost that check to another worker's in-flight claim could park, the other
  worker could park on its next poll, and the block then never ended (all threads asleep on a loaded host).
- Block-STM (`src/block/worker_pool.zig`): `--threads N` ran `N` pool threads beside the dispatching
  thread, so `N + 1` threads shared `N` cores. The dispatching thread now runs worker 0 and the pool owns
  `N - 1` threads. Idle workers poll for `WorkerPool.spin_ns` (100 µs) before they park.
- Tier 2 background compilation (`src/jit/async_compiler.zig`): the execution thread shared a spin lock
  with the compile threads and waited whenever the kernel preempted a lock holder. Submission and the
  lookup-path drain now take the lock with one attempt and are repeated by a later lookup when refused,
  and compile threads run at Linux nice 10.
- `verify/smt/run_smt_suite.py` parses the multi-line `LOG0..LOG4` table entry; its opcode audit
  failed on it and the suite exited 1.

## [0.1.1] - 2026-11-27

### Fixed
- Resolved Wave 1 consensus, safety, and C ABI hardening items (EIP-161 state clearing, EIP-3607 transaction admission, thread-safe C FFI handle borrow registry, and expanded SMT/fuzz coverage).
- Updated C SDK `test_basic_call` to originate top-level calls from an EOA while asserting EIP-3607 rejection when the caller holds deployed bytecode.
- Enabled npm OIDC Trusted Publishing (Node 24 / npm 11+) for `@tevm/guillotine` with Sigstore provenance.
## [0.1.0] - 2026-11-25

First tagged release: the Zig package, the C FFI shared libraries, the
`@tevm/guillotine` Bun FFI SDK, and the `guillotine.tevm.sh` documentation site.

### Highlights

| Area | Result |
| --- | --- |
| Toolchain | Stock Zig 0.17.1 with native `preserve_none` tail-call dispatch. No compiler fork is required. |
| Official EEST state tests | 66,652 / 66,652 (100.00%) across all 14 mainnet hardforks, Frontier through Osaka, with fusions on and with fusions off |
| Lean 4 differential fuzzing | 116,384 / 116,384 (100.00%) Zig-to-Lean 4.32.0 vectors |
| SMT proofs | 32 / 32 theorems proved |
| `contract/snailtracer` (x86_64 Linux) | 37.86 ms (6.21 GGas/s), 1.25x faster than revm (47.21 ms) |
| Precompiles | ECRECOVER 0.171 ms (182x faster), MODEXP-256 2.82 µs, BN254-mul 8.16 µs |
| Layer 2 | Full Base L2 / OP Stack, Bedrock through Jovian (pre-Azul), on the real EVM engine |
| SDKs | Zig package (`dep.module("evm")`), C FFI (`libguillotine_ffi` + `guillotine.h`), TypeScript Bun FFI (`@tevm/guillotine`, 340 / 340 tests), and the Custom SDK Builder skill |

### Release assets

| Asset | Contents |
| --- | --- |
| `libguillotine_ffi.so` | C FFI shared library, Linux x86_64, glibc >= 2.28 |
| `libguillotine_ffi.dylib` | C FFI shared library, macOS arm64 |
| `guillotine.h` | C header |
| `SHA256SUMS.txt` | SHA-256 checksums of the files above |

The static archive (`zig build static`) is not shipped: it does not bundle
`libblst`, `libcrypto_wrappers` or `libckzg`, so it cannot be linked alone.

### Added

- **Zig package.** `build.zig` exports the public modules `evm`, `voltaire` and
  `layer2` with `b.addModule`. Consumers run
  `zig fetch --save=guillotine https://github.com/evmts/guillotine/archive/refs/tags/v0.1.0.tar.gz`
  and import `guillotine.module("evm")`.
- **Official EEST state test runner.** `specs/eest_runner.zig` and
  `zig build state-tests` run the pre-filled `tests@v21.0.3` fixtures, which
  `scripts/fetch-eest-fixtures.sh` downloads and checks against a pinned
  SHA-256. CI asserts 66,652 / 66,652 with fusions on and off.
- **Formal verification.** `zig build verify` runs LLVM IR checks, SMT-LIB2
  proofs (`verify/smt`) and an executable Lean 4 reference EVM and Layer 2 spec
  (`verify/lean`). `zig build test-lean-diff` fuzzes Zig against Lean.
- **Base L2 / OP Stack.** `src/layer2/` implements fee, deposit and precompile
  rules for Bedrock through Jovian, and `src/layer2/evm_host.zig` executes them
  on the real `Evm` engine. Run `zig build test-layer2`.
- **Prague and Osaka.** `P256VERIFY` at `0x100` (EIP-7951), `CLZ` (EIP-7939),
  EIP-2537 BLS12-381 addresses, EIP-2935 history storage, EIP-7623 calldata
  pricing, EIP-7702 delegation, EIP-7610 collision checks, and the Osaka
  ModExp limits and pricing (EIP-7823, EIP-7883).
- **C FFI and TypeScript SDK.** `libguillotine_ffi` (`zig build shared`) with
  the header `sdks/c/include/guillotine.h`, and `@tevm/guillotine`
  (`sdks/typescript/`), a Bun FFI package with `darwin-arm64` and `linux-x64`
  prebuilds.
- **Custom SDK Builder skill.** `.agents/skills/guillotine-sdk-builder/SKILL.md`
  and `docs/building-custom-sdks.md` generate bindings for other languages over
  the C ABI.
- **In-repo benchmarks.** `zig build bench` runs a self-contained ReleaseFast
  suite of opcodes, contracts (including snailtracer) and precompiles.
- **Native ARM64 JIT library.** `src/jit/` compiles side-effect-free EVM
  bytecode to AArch64 machine code with a bounded LRU `JitCache`. It depends
  only on Zig `std` and is not wired into `Evm`. Run `zig build test-jit`.
- **Fuzzing.** `zig build test-fuzz` runs the Zig fuzz corpus and
  `zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=N --threads=M`
  runs a multi-threaded cross-subsystem campaign.
- **Release workflow.** `.github/workflows/release.yml` builds the shared
  libraries on macOS arm64 and Linux x86_64 (`-Dtarget=x86_64-linux-gnu.2.28`),
  runs the C and TypeScript SDK tests against them, publishes the GitHub
  Release with `SHA256SUMS.txt`, and publishes `@tevm/guillotine` to npm with
  provenance once the `NPM_TOKEN` secret exists. Every job requests
  least-privilege permissions.

### Changed

- **Toolchain.** Upgraded to stock Zig 0.17.1. Handlers use the native
  `preserve_none` calling convention for register-passing tail-call dispatch.
- **Dispatch.** 8-byte `Dispatch.Item`, inline `PUSH9`-`PUSH32`, an EVM-lifetime
  `DispatchCache`, and removal of 13 dead fusions.
- **Performance.** A rewritten ECRECOVER (182x faster), SIMD calldata token
  counting, faster MODEXP and BN254, O(1) journal revert and O(1) database
  snapshots.
- **`DatabaseProxy` (#630).** Replaced `static_wrappers` with a comptime
  `DatabaseProxy` supporting `pass_through`, `static` and `lru` modes.
- **Named limits (#843).** Replaced EVM limit and gas literals with named
  constants.
- **`zig build test`** now runs the unit, opcode, integration, Layer 2,
  precompile, fusion, ModExp and fuzz suites.
- **CI.** Linux runs `test-integration` and a 5-second `fuzz-campaign`; macOS
  arm64 runs `test-jit`. Workflow inputs reach shell scripts only through `env:`.

### Removed

- **The duplicated `mini/` tree** and `docs/mini/`, with the `test-mini*` build
  steps. MinimalEvm, the in-repo reference interpreter, lives in
  `src/tracer/minimal_evm.zig`. The standalone readable reference EVM is the
  separate repository [`evmts/guillotine-mini`](https://github.com/evmts/guillotine-mini).
- Unreferenced Zig files and commented-out build steps.

### Fixed

- Every crash found by the EEST and Lean differential runs, including
  SIGSEGVs in the EEST suite and an overflow crash found by Lean fuzzing.
- EIP-2200 `SSTORE` gas, the cold `SSTORE` surcharge, truncated `PUSH`
  immediates, EIP-3860 `CREATE` limits, `CREATE`/`CREATE2` nonces, EIP-161,
  EIP-6780, EIP-7623, EIP-7702 and `PREVRANDAO`.
- BLAKE2F, BN254, BLS12-381 and EIP-4844 precompile results.
- `EXTCODEHASH` denial of service and MinimalFrame parity with the dispatch
  engine.
- C FFI handle, leak and isolation bugs; handles are now monotonic.
- A 4.4 GB frame-stack leak (`FrameStackPool`), KZG initialization on Cancun
  and later, and host-failure atomicity.
- Fresh-clone builds: `zig build` now builds Voltaire's Rust archive itself on
  macOS and Linux.

[Unreleased]: https://github.com/evmts/guillotine/compare/v0.1.1...HEAD
[0.1.1]: https://github.com/evmts/guillotine/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/evmts/guillotine/releases/tag/v0.1.0
