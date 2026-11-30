# 100-Block Ethereum Mainnet Replay Benchmark

Replays 100 contiguous Ethereum mainnet blocks (pinned to `26,498,000`–`26,498,099`, Osaka / BPO2; see [manifest.json](manifest.json)) offline against cached pre-state, executing EIP-4788 and EIP-2935 pre-block system calls, all legacy / EIP-2930 / EIP-1559 / EIP-4844 / EIP-7702 transactions, EIP-7002 and EIP-7251 post-block system calls, and EIP-4895 withdrawals, and verifying per-transaction status and gas against mainnet receipts (`29,560 / 29,560` exact match, `0` gas diff across `2,973,053,521` gas).

## Results (Apple M3 Max, 100% receipt parity `29,560 / 29,560`)

### Apple M3 Max single-threaded leaderboard (`node bench/blocks/run-all.mjs --iterations 5 --warmup 1`)

| Engine | Exact receipts | Cold (ms) | Warm median (ms) | Warm ms/block | Warm MGas/s | Warm tx/s | vs `revm` |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Guillotine** | `29,560 / 29,560` | `1,806.16` | **`1,242.49`** | **`12.42`** | **`2,392.81`** | **`23,791`** | **`1.33×`** |
| `evm2` | `29,560 / 29,560` | `1,330.30` | `1,331.19` | `13.31` | `2,233.38` | `22,206` | `1.25×` |
| `revm` | `29,560 / 29,560` | `1,677.20` | `1,657.64` | `16.58` | `1,793.55` | `17,833` | `1.00×` |
| `gevm` | `29,560 / 29,560` | `1,847.92` | `1,842.00` | `18.42` | `1,614.04` | `16,048` | `0.90×` |
| `ethrex` | `29,560 / 29,560` | `1,993.08` | `1,974.24` | `19.74` | `1,505.92` | `14,973` | `0.84×` |
| `geth` | `29,560 / 29,560` | `2,446.92` | `2,365.67` | `23.66` | `1,256.75` | `12,495` | `0.70×` |

### Opt-In Multi-Threaded Block-STM (`src/block/parallel_executor.zig`, bit-exact post-state verified)

| Engine & Threads | Exact receipts | Post-state parity | Cold (ms) | Warm median (ms) | Warm ms/block | Warm MGas/s | Warm tx/s |
| :--- | ---: | :--- | ---: | ---: | ---: | ---: | ---: |
| **Guillotine (`--threads 4`)** | `29,560 / 29,560` | Bit-exact vs 1T | `966.64` | **`728.50`** | `7.29` | **`4,081.06`** | `40,577` |
| **Guillotine (`--threads 8`)** | `29,560 / 29,560` | Bit-exact vs 1T | `931.46` | **`664.82`** | `6.65` | **`4,471.94`** | `44,463` |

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

A default `node bench/blocks/run-all.mjs` reports a missing evm2 variant as unavailable, like any other engine. `node bench/blocks/run-all.mjs --engines evm2,evm2-nightly` runs the evm2 pair only and exits 1 unless both variants pass. It verifies the bundle SHA-256 and both runners verify each receipt's transaction status and gas. Each variant uses a separately built executable in `bench/blocks/bin/` with its own compiler and dispatch receipt. The command writes the leaderboard and adjacent evm2 time columns to Markdown, HTML and JSON under `bench/blocks/results/`. Use `--output-dir` to save a separate run.
