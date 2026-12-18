# 100-Block Ethereum Mainnet Replay Benchmark

Replays 100 contiguous Ethereum mainnet blocks (pinned to `26,498,000`–`26,498,099`, Osaka / BPO2; see [manifest.json](manifest.json)) offline against cached pre-state, executing EIP-4788 and EIP-2935 pre-block system calls, all legacy / EIP-2930 / EIP-1559 / EIP-4844 / EIP-7702 transactions, EIP-7002 and EIP-7251 post-block system calls, and EIP-4895 withdrawals, and verifying per-transaction status and gas against mainnet receipts (`29,560 / 29,560` exact match, `0` gas diff across `2,973,053,521` gas).

## Results (commit `e2a19f64`, 100% receipt parity `29,560 / 29,560`, 3 interleaved rounds)

### Apple M3 Max single-threaded leaderboard (`1t`)

| Engine | Exact receipts | Cold (ms) | Warm median (ms) | Warm ms/block | Warm MGas/s | Warm tx/s | vs `revm` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine** | `29,560 / 29,560` | **`1,137.68`** | **`1,061.43`** | **`10.61`** | **`2,800.99`** | **`27,849`** | **`1.56×`** |
| `evm2` (stable packed) | `29,560 / 29,560` | `1,360.67` | `1,331.29` | `13.31` | `2,233.21` | `22,204` | `1.24×` |
| `revm` | `29,560 / 29,560` | `1,670.62` | `1,652.22` | `16.52` | `1,799.43` | `17,891` | `1.00×` |
| `gevm` | `29,560 / 29,560` | `1,893.02` | `1,859.61` | `18.60` | `1,598.75` | `15,896` | `0.89×` |
| `ethrex` | `29,560 / 29,560` | `2,001.88` | `1,975.16` | `19.75` | `1,505.22` | `14,966` | `0.84×` |
| `geth` | `29,560 / 29,560` | `2,470.34` | `2,389.72` | `23.90` | `1,244.10` | `12,370` | `0.69×` |

### Linux x86_64 single-threaded leaderboard (`AMD EPYC 7443P`, pinned CPU 28)

| Engine | Exact receipts | Cold (ms) | Warm median (ms) | Warm ms/block | Warm MGas/s | Warm tx/s | vs `revm` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine** | `29,560 / 29,560` | **`1,190.00`** | **`1,107.71`** | **`11.08`** | **`2,683.96`** | **`26,686`** | **`1.63×`** |
| `evm2-nightly-tco` (`--cfg tco`) | `29,560 / 29,560` | `1,298.93` | `1,287.52` | `12.88` | `2,309.12` | `22,959` | `1.41×` |
| `evm2-nightly-packed` | `29,560 / 29,560` | `1,392.65` | `1,389.73` | `13.90` | `2,139.31` | `21,270` | `1.30×` |
| `evm2-stable-packed` | `29,560 / 29,560` | `1,406.77` | `1,398.71` | `13.99` | `2,125.57` | `21,134` | `1.29×` |
| `revm` | `29,560 / 29,560` | `1,845.58` | `1,809.51` | `18.10` | `1,643.02` | `16,336` | `1.00×` |
| `ethrex` | `29,560 / 29,560` | `2,055.69` | `1,987.16` | `19.87` | `1,496.13` | `14,876` | `0.91×` |
| `gevm` | `29,560 / 29,560` | `2,140.61` | `2,110.63` | `21.11` | `1,408.61` | `14,005` | `0.86×` |
| `geth` | `29,560 / 29,560` | `2,797.67` | `2,725.39` | `27.25` | `1,090.87` | `10,846` | `0.66×` |

### Opt-In Single-Threaded JIT & Multi-Threaded Block-STM (`src/block/parallel_executor.zig`)

Reported separately (no competitor block runner accepts `--jit` or `--threads`):

| Platform & Mode | Exact receipts | Post-state parity | Cold (ms) | Warm median (ms) | Warm ms/block | Warm MGas/s | Warm tx/s |
| :--- | ---: | :--- | ---: | ---: | ---: | ---: | ---: |
| Apple M3 Max — **Guillotine (`1T --jit`)** | `29,560 / 29,560` | Exact receipts | `2,403.39` | **`784.15`** | `7.84` | **`3,791.43`** | `37,697` |
| Apple M3 Max — **Guillotine (`--threads 4`)** | `29,560 / 29,560` | Bit-exact vs 1T | `663.82` | **`620.46`** | `6.20` | **`4,791.69`** | `47,642` |
| Apple M3 Max — **Guillotine (`--threads 8`)** | `29,560 / 29,560` | Bit-exact vs 1T | `597.48` | **`557.49`** | `5.57` | **`5,332.93`** | `53,023` |
| Linux x86_64 — **Guillotine (`1T --jit`)** | `29,560 / 29,560` | Exact receipts | `3,476.69` | **`1,004.03`** | `10.04` | **`2,961.12`** | `29,441` |
| Linux x86_64 — **Guillotine (`--threads 4`)** | `29,560 / 29,560` | Bit-exact vs 1T | `806.98` | **`747.01`** | `7.47` | **`3,979.94`** | `39,571` |
| Linux x86_64 — **Guillotine (`--threads 8`)** | `29,560 / 29,560` | Bit-exact vs 1T | `803.63` | **`707.91`** | `7.08` | **`4,199.76`** | `41,757` |

See the [Linux evm2 results](../../docs/public/benchmarks/evm2-linux.md#100-block-mainnet-replay) for the paired cold and warm replay timings.

## Reproduce

1. Fetch and cache the pinned 100-block pre-state bundle once from any Ethereum archive RPC that supports `debug_traceBlockByNumber` (`prestateTracer`) and `eth_getBlockReceipts`:

```console
$ ETHEREUM_RPC_URL=https://... node bench/blocks/fetch.mjs --start 26498000 --count 100
```

2. Install the pinned Rust toolchains alongside your default, build the runners and run the single-threaded leaderboard:

```console
$ rustup toolchain install 1.100.1 nightly-2026-11-28 --profile minimal --no-self-update
$ zig build bench-blocks-build
$ RUSTFLAGS="-C target-cpu=native" cargo build --release --locked --manifest-path bench/blocks/runners/revm/Cargo.toml
$ node bench/build-evm2.mjs blocks
$ RUSTFLAGS="-C target-cpu=native" cargo build --release --locked --manifest-path bench/blocks/runners/ethrex/Cargo.toml
$ go -C bench/blocks/runners/geth build -mod=readonly -o target/blocks-geth ./cmd/geth
$ go -C bench/blocks/runners/geth build -mod=readonly -o target/blocks-gevm ./cmd/gevm
$ node bench/blocks/run-all.mjs --iterations 5 --warmup 1
```

3. Run Guillotine's opt-in deterministic Block-STM parallel replay:

```console
$ ./zig-out/bin/guillotine-bench-blocks --threads 4 --iterations 5 --warmup 1
$ ./zig-out/bin/guillotine-bench-blocks --threads 8 --iterations 5 --warmup 1
```

`--threads N` runs `N` executing threads: the replay thread is worker 0 of the pool. Pin the process to
`N` whole cores. A parallel run prints a `Workers (...)` line with the share of worker time spent in
complete executions, aborted executions, publication, validation and idle, and the wake and join delays.
`--spin-us <microseconds>` sets how long an idle worker polls before it parks (default 100; 0 parks at once).

4. Optional: Tier 3 (LLVM 23, `src/jit/tier3`). Build with LLVM, then add the `--llvm-jit-*` flags to a `--jit` run:

```console
$ zig build bench-blocks-build bench-tier3-build -Dllvm-jit=true -Dllvm-prefix=/path/to/LLVM-23.1.7-Linux-X64
$ ./zig-out/bin/guillotine-bench-blocks --jit-threshold 256 --llvm-jit-threshold 2048 --llvm-jit-workers 4
$ ./zig-out/bin/guillotine-bench-tier3 --iterations 15
```

| Flag | Meaning |
| :--- | :--- |
| `--llvm-jit-threshold N` | Runs of a Tier 2 program before LLVM recompiles it. Without `--llvm-jit-workers`, LLVM compiles on the executing thread. |
| `--llvm-jit-workers N` | Compile on `N` background threads; the contract keeps running Tier 2 code until its LLVM code is installed. Timed iterations start after every queued compilation has been installed. |
| `--llvm-jit-only` | LLVM is the only native tier: code compiles with it at `--jit-threshold`. |
| `--llvm-jit-cost-weighted` | One more required run per 64 bytes of bytecode. |
| `--llvm-jit-opt none\|fast\|o1\|o2\|o3` | Pass pipeline (default `fast`); `--llvm-jit-pipeline` takes an explicit one. |
| `--llvm-jit-codegen`, `--llvm-jit-carry`, `--llvm-jit-guess` | Code generator level, SSA carry depth, guessed jump destinations. |

`guillotine-bench-tier3` runs the contract workloads on Tier 1, Tier 2 and Tier 3 at each pipeline and prints the first call, the median call and the compile cost. Results and the adoption decision are in [src/jit/tier3/README.md](../../src/jit/tier3/README.md).

A default `node bench/blocks/run-all.mjs` reports a missing evm2 variant as unavailable, like any other engine. `node bench/blocks/run-all.mjs --engines evm2,evm2-nightly` runs the evm2 pair only and exits 1 unless both variants pass. It verifies the bundle SHA-256 and both runners verify each receipt's transaction status and gas. Each variant uses a separately built executable in `bench/blocks/bin/` with its own compiler and dispatch receipt. The command writes the leaderboard and adjacent evm2 time columns to Markdown, HTML and JSON under `bench/blocks/results/`. Use `--output-dir` to save a separate run.

## What `Cold run` means, and when there is none

`Cold run` and `RealWarm` describe one replay that started with a fresh VM and empty caches. The runner names that replay in `--json` as `cold_source`:

| `cold_source` | When | `cold_ms`, `realistic_warm_ms` |
| --- | --- | --- |
| `warmup_pass` | `--warmup 1` or more (the default is 1) | the first warmup pass |
| `first_timed_pass` | `--warmup 0`, one thread | the first timed replay; it is left out of the warm statistics unless it is the only timed replay (`warm_includes_cold_pass`) |
| `unavailable` | `--warmup 0` with `--threads` above 1 | `null`: the workers are prewarmed before the first timed replay, so no replay of the process started cold |

The JSON also carries `warmup`, `iterations` and `warm_passes`. Before this contract, `--warmup 0` reported the last timed replay, fully warmed, as `Cold run` and `RealWarm`.

`bench-5core.mjs` passes `--warmup 1` by default and writes `cold_source` on every row. A row keeps `cold_ms` only when a cold pass was timed; with `--warmup 0`, a runner that names no cold pass (evm2, revm) gets `cold_ms: null`. Each row's transaction, status, gas and total-gas counters are compared with the bundle's own totals, and a row that differs has status `parity_failed` and no timing. Result files written before `schema_version` 2 have no such evidence: `segregateLegacy` in `lib/five-core.mjs` moves their Cold numbers to `legacy_cold_ms` and the site builder applies it. Tests: `node --test bench/blocks/five-core.test.mjs`.

## Stream replay over several bundles

Pass `--bundle` more than once to replay a long contiguous range as one cold pass while holding one bundle in memory:

```console
$ node bench/blocks/fetch.mjs --start 26490000 --count 500   # repeat per chunk
$ ./zig-out/bin/guillotine-bench-blocks --jit --jit-threshold 256 --keccak-cache \
    --bundle .cache/mainnet-blocks/26490000-26490499.json \
    --bundle .cache/mainnet-blocks/26490500-26490999.json \
    --bundle .cache/mainnet-blocks/26491000-26491499.json \
    --realistic-warm-after 1000 --json stream.json
```

```
                 one Vm, DispatchCache, JIT cache, Keccak cache, worker pool
                 ───────────────────────────────────────────────────────────▶
bundle 1   load │ discover │ fresh Database │ TIMED replay + settle │ verify │ free
bundle 2                     load │ discover │ fresh Database │ TIMED replay + settle │ verify │ free
...
```

- Each bundle must start at the block after the previous bundle's last block, on the same chain (`BundlesNotContiguous`, `BundleChainMismatch`).
- The engine persists across bundles. Account and storage state does not: every bundle replays on a fresh `Database` built from its own prestate, so the result does not depend on state carried from earlier bundles.
- Only the replay is timed. Loading, prestate discovery (own thread, own VM) and the serial oracle are not. Background JIT compilations are settled inside the timed window of the bundle that queued them, so no compile runs for free while the next bundle loads.
- Every bundle must reproduce all of its receipts (status and gas) and, for JIT, Keccak-cache and `--threads` runs, the post-state of a serial interpreter replay of that bundle.
- `Cold run` is the sum of the timed windows. `RealWarm` is the same sum without the bundles in the first `--realistic-warm-after` blocks (default: the first bundle). The boundary must lie between two bundles (`WarmBoundaryInsideBundle`).
- One line is printed per bundle with its own and the cumulative time. `--json` adds `bundles`, `cold_cpu_ms`, `realistic_warm_after_blocks`, `realistic_warm_blocks` and a `chunks` array (`start_block`, `end_block`, `blocks`, `transactions`, `exact_matches`, `gas`, `ms`, `cpu_ms`, and `settle_ms`, the part of `ms` spent waiting for background compilations after the last block) to the single-bundle fields.
- `--iterations` and `--warmup` do not apply: a stream is one pass, so the JSON has no cached or warm-median fields. A warmup prefix that leaves no blocks to time is an error (`WarmWindowEmpty`).

The `revm`, `evm2` and `evm2-jit` runners accept the same repeated `--bundle` and `--realistic-warm-after` arguments and follow the same protocol; `evm2-jit` reports the wait as `drain_ms`. The `revm` runner reads an empty account as absent (EIP-161), which `CacheDB` alone does not: without it mainnet 26,494,255 transaction 197 replays 12,500 gas short.

## PGO and BOLT builds

Both Guillotine and `evm2` compile optimized by default (`ReleaseFast` + Fat-LTO + native CPU crypto for Guillotine benchmark steps; Fat-LTO + nightly TCO + `mimalloc` + tuned `RuntimeTuning` for `evm2`).

- **Guillotine:** `scripts/build-pgo-bolt.sh --train <bundle.json> --llvm <LLVM bin dir>` rebuilds `guillotine-bench-blocks` (`-Doptimize=ReleaseFast` by default) with LLVM profile-guided optimization and BOLT on Linux. Train on blocks you do not time, for example `--start 26497900 --count 100`. [docs/performance/PGO-BOLT.md](../../docs/performance/PGO-BOLT.md) has the pipeline, the measured gain and the build options (`-Dbench-emit-relocs`, `-Dbench-blocks-object`, `-Dbench-profile-runtime`, `-Dbench-keccak-cache`).
- **`evm2` LLVM 23 JIT:** `scripts/build-evm2-pgo-bolt.sh --train <bundle.json> --llvm <LLVM 23 prefix>` builds unmodified upstream `alloy-rs/evm2` (`bench/blocks/runners/evm2-jit/`) with nightly TCO, Fat-LTO, `mimalloc`, `emptydb`, cold-started `KC 2^17`, tuned `RuntimeTuning` (`event_drain_interval=1ms`, `channel_capacity=131072`, `jit_hot_threshold=64`, `OptimizationLevel::Default`), execution-focused OOS PGO, and balanced OOS BOLT.
