# Cross-EVM Apples-to-Apples Benchmarks

Reproducible, in-process cross-EVM benchmark harness comparing **Guillotine** against the fastest modern EVM implementations, including the revm/alloy team's **`alloy-rs/evm2`** (`v1.0.0`), **`bluealloy/revm`**, **`ipsilon/evmone`** (Advanced & Baseline), **`lambdaclass/ethrex` (LEVM)**, **`Giulio2002/gevm`**, **`ethereum/go-ethereum` (geth)**, **`cleverlang/clever-evm`** (cleverEVM), and the native JIT tier (**Guillotine AArch64 + x86_64 JIT**, **`evm2-jit`**, **`revmc`**, **cleverEVM ARM64 JIT**).

## Design Principles for Legitimacy

1. **Zero CLI startup overhead:** Every engine runs **in-process** with a high-resolution monotonic clock wrapping only the EVM transaction execution. No `hyperfine` per-tx process-spawn inflation.
2. **Non-cherry-picked public fixtures:** 45 canonical workloads combining real Mainnet DeFi contracts, classic compute benchmarks, and precompile fixtures pulled verbatim from [`alloy-rs/evm2`](https://github.com/alloy-rs/evm2) (`v1.0.0`, pinned SHA `3f3238d4ec87` in `versions.json`) with targeted hot-loop (`loop_arithmetic`, `loop_memory`, `loop_storage`, `loop_staticcall`) and stress/critique workloads (`cold_large_contract`, `loop_keccak_unique`, `loop_transient_storage`, `deep_call_revert`, `loop_create2_deploy`), plus per-process Peak RSS (`ru_maxrss`) tracking.
3. **0-tolerance differential verification gate:** Every timed sample on every engine is verified against canonical consensus for `success == true`, **exact `gas_used`** (0-gas tolerance), and **byte-for-byte `output_hex`** (where exposed). Any engine that diverges or fails on a workload is explicitly marked `MISMATCH` / `FAILED`, excluded from geometric means, and reported in the audit table.
4. **Warm vs. Cold separation:**
   - **Warm steady-state:** Bytecode is pre-loaded/analyzed where supported; every measured transaction starts from an identical clean pre-state snapshot (zero state accumulation).
   - **Cold first-run:** Every sample starts from a fresh EVM instance with raw unanalyzed bytecode (empty dispatch/jumpdest caches), fairly capturing upfront analysis cost on short-lived contracts such as Seaport.
5. **Strict tier separation for JIT compilers:** Native compilers (`guillotine-jit`, `evm2-jit`, `revmc`) are reported in their own Tier 2 table showing **both** one-time compile time and warm execution time, and explicitly flagging when a JIT falls back to its interpreter.
6. **Comparable native compiler optimization:** Zig (`-OReleaseFast`, native CPU, ReleaseFast C/Rust crypto deps by default), Rust (`opt-level=3`, `lto=fat`, `codegen-units=1`, `panic=abort`, `-C target-cpu=native`), C++ `evmone` (`-O3 -mcpu=native` + libsecp256k1), CleverLang-generated C `clever-evm` (`clang -std=c11 -O3 -mcpu=native`), Go (`go build`).
7. **Geometric means, not arithmetic averages:** Category and overall speedups use the geometric mean of per-workload ratios so one long-running workload (`snailtracer`) cannot dominate the aggregate score.

## Quick Start

From the repository root:

```sh
# Install the pinned interpreter toolchains alongside your existing default
rustup toolchain install 1.100.1 nightly-2026-11-28 --profile minimal --no-self-update

# 1. Fetch canonical workloads & build all engine binaries
./bench/compare/build-all.sh

# 2. Run the full suite (warm + cold + jit) sequentially on an idle machine
node bench/compare/run.mjs

# 3. Filter to a subset or single mode
node bench/compare/run.mjs --filter snailtracer --modes warm,jit
node bench/compare/run.mjs --modes warm --engines guillotine,evm2,evm2-nightly,revm,evmone-advanced

# Build and measure only the two evm2 interpreters, using the checked-in workloads
node bench/build-evm2.mjs compare
node bench/compare/run.mjs --engines evm2,evm2-nightly --modes warm,cold --output-dir bench/compare/results
```

Outputs are written to:
- `bench/compare/results/latest.json` — full machine-readable dataset (including raw per-sample timings and environment provenance; gitignored)
- `bench/compare/results/RESULTS.md` — Markdown comparison tables and differential verification audit
- `bench/compare/results/report.html` — self-contained interactive HTML report

The checked-in [Markdown](RESULTS.md) and [HTML](report.html) reports record the verified 45-workload Linux x86_64 run (with `evm2` v1.0.0 and Peak RSS), and [EVM2_CRITERION.md](EVM2_CRITERION.md) records the direct `alloy-rs/evm2` Criterion harness comparison. The [Linux evm2 interpreter results](../../docs/public/benchmarks/evm2-linux.md) give paired `evm2` stable vs. nightly timings and build provenance.

## evm2 interpreter builds

Both runners use pinned `alloy-rs/evm2` (`3f3238d4ec87`, v1.0.0 in `versions.json`), locked dependencies and the same native release flags. The build checks Cargo's active evm2 cfg before writing a receipt for each executable.

| Compiler and interpreter | Dispatch cfg | Executable |
| --- | --- | --- |
| evm2 stable (Rust 1.100.1, v1.0.0 default) | `dispatch_match` | `bench/compare/bin/compare-evm2-stable` |
| evm2 nightly (dated nightly, explicit tail-call selection) | `tco` | `bench/compare/bin/compare-evm2-nightly` |

The report checks exit status, gas and complete return bytes across both variants for each workload and mode. The stable results keep the `evm2` key and remain the `*_vs_evm2` baseline. LLVM JIT uses its own `compare-evm2-jit` executable and the `evm2-jit` key.

| Command | Missing nightly toolchain or binary | Stable/nightly mismatch |
| --- | --- | --- |
| `node bench/compare/run.mjs` (no `--engines`) | `evm2-nightly` is reported unavailable; exit status unaffected | Marked on the `evm2-nightly` row; exit status unaffected |
| `--engines` naming both `evm2` and `evm2-nightly` | Exit 1, with the reason in the report | Exit 1, with the reason in the report |

`build-evm2.mjs` also requires Cargo's resolved profile for evm2 and the runner to be `opt-level` 3 with debug assertions and overflow checks off, and records it as `cargo_profile` in each receipt. Cargo's JSON does not report `lto`, `codegen-units` or `panic`; those come from the `--config` flags the script passes.

## Publishing a measured Linux run

The published report is generated from four gzip receipt files committed in [`docs/public/benchmarks/evm2-evidence/`](../../docs/public/benchmarks/evm2-evidence/) and served at `/benchmarks/evm2-evidence/<name>`:

| File | Contents |
| --- | --- |
| `env.json.gz` | Run start, host, CPU, manifest and bundle digests, measured binary digests |
| `compare.jsonl.gz` | One row per micro invocation, with the runner's echoed identity and JIT flag as `runner` |
| `blocks.jsonl.gz` | One row per replay invocation, with the original block summary as `raw` |
| `provenance.json.gz` | Finish time, host, settings, run counts, workload digests and build receipts |

The receipts must not contain host-specific paths. The importer refuses home, temp, `/proc` and cgroup paths. Record any normalization of the original receipts, and the original SHA-256 values, in `provenance.json` before packing.

```sh
# 1. Gzip the owner's plain receipt directory into the evidence directory (refuses to overwrite)
node bench/evm2-publish.mjs --pack <receipt-dir>

# 2. Import the evidence and regenerate the JSON, Markdown, HTML and guide
node bench/evm2-publish.mjs --write

# 3. Verify the digests and freshness, as CI and docs prebuild do
node bench/evm2-publish.mjs --check
```

`--write` writes `docs/public/benchmarks/evm2-linux.{json,md,html}` and `docs/src/pages/guides/evm2-stable-nightly.mdx`. The importer verifies complete stable/nightly pairs before aggregating. It excludes CPU-affinity failures by round for both variants and calculates each variant's median from its own accepted runs. Each evidence entry records the SHA-256 of the served gzip file and of its decompressed contents.

`--check` fails when an evidence file is missing, is a link, sits outside `benchmarks/evm2-evidence/`, is not gzip or does not match its recorded digests, and when any generated file differs from a fresh import. To check a download, compare `sha256sum <file>` with the first digest and `gzip -dc <file> | sha256sum` with the second.

## Notes on Platform & Engine Specifics

- **`category-labs/monad`:** Explicitly requires Linux, `libstdc++`, and `-march=x86-64-v3`, so it cannot run natively on Apple Silicon macOS.
- **`evmone`:** `evmone::state::TransactionReceipt` does not expose top-level return data bytes on the receipt struct, so `evmone` is verified on `EVMC_SUCCESS` and exact `gas_used`. `evmone` also performs single-pass analysis per `evmc_execute` call without cross-call caching.
- **Guillotine JIT (`guillotine-jit`):** Zero-dependency AArch64 + x86_64 direct native JIT (`src/jit/`), wired into `Evm` via `EvmConfig.enable_jit = true` (opt-in `--jit` in `bench/compare/` and `bench/blocks/`). Compiles in `4–909 µs` (`1,000×–13,000×` faster than LLVM) and ranks `#1` on all `25 / 25` Apple M3 Max workloads against `evm2-jit` (LLVM 23) and `revmc` (LLVM 22).
- **cleverEVM (`clever`, `clever-jit`):** [`cleverlang/clever-evm`](https://github.com/cleverlang/clever-evm) `v0.2.0` (`01615f27a8bd`), built by [`runners/c-clever/build.sh`](runners/c-clever/build.sh). `clever` links the committed drop-in C interpreter (`dist/clever_evm.c`) and runs anywhere `clang` does. `clever-jit` is its ARM64 Tier-2 JIT (Apple Silicon macOS only): the script builds the pinned CleverLang compiler (`a28cb5ee`, Lean 4 via `elan`/`lake`, about 5 minutes the first time; or set `CLEVER_BIN`) to emit the JIT compiler, runs with `CLEVER_JIT_THRESHOLD=1`, and counts native compilations to report `jit_compiled` / `compile_ns` without modifying clever-evm's sources. cleverEVM implements **Cancun and Prague only**: OSAKA workloads execute under Prague rules and record `executed_hardfork: "PRAGUE"`; the 0-tolerance gate disqualifies any workload that depends on an Osaka-only rule (e.g. `precompile_p256verify`, MODEXP repricing). Warm samples time `clever_evm_transact` + `clever_evm_rollback` over tables loaded once (the same loop as clever-evm's own `bench/c/txbench.c`, whose timings the runner reproduces). Cold samples start from an empty code store and re-add every account's code (JUMPDEST analysis + code hash) before the transaction.
- **Zig version:** Requires stock Zig `0.17.1` (native `preserve_none` tail-call dispatch).

## Running Guillotine inside `alloy-rs/evm2`'s Own Criterion Suite

In addition to Guillotine's in-repo cross-EVM runner above, Guillotine can be benchmarked directly inside **`alloy-rs/evm2`'s unmodified Criterion harness** (`crates/cli/benches/evm.rs`, fork at [`evmts/evm2`](https://github.com/evmts/evm2)):

- **Full results (all 31 contracts, Paradigm Chart 1 & Chart 6 JIT, 10-block mainnet replay `mainnet_25347446_25347455`, and isolated Peak RSS `ru_maxrss`)**: [EVM2_CRITERION.md](EVM2_CRITERION.md)
- **C-ABI bridge**: `bench/evm2_criterion_bridge.zig` (`zig build bench-evm2-bridge -Dcpu=native`)
- **One-command repro**: `./bench/run-evm2-criterion.sh` (or `--parity-only` to verify 0 mismatches across all 42 benchmarks)
