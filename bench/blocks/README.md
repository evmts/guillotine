# 100-Block Ethereum Mainnet Replay Benchmark

Replays 100 contiguous Ethereum mainnet blocks (pinned to `26,498,000`–`26,498,099`, Osaka / BPO2; see [manifest.json](manifest.json)) offline against cached pre-state, executing EIP-4788 and EIP-2935 pre-block system calls, all legacy / EIP-2930 / EIP-1559 / EIP-4844 / EIP-7702 transactions, EIP-7002 and EIP-7251 post-block system calls, and EIP-4895 withdrawals, and verifying per-transaction status and gas against mainnet receipts (`29,560 / 29,560` exact match, `0` gas diff across `2,973,053,521` gas).

## Results (Apple M3 Max, 100% receipt parity `29,560 / 29,560`)

### Single-Threaded Leaderboard (`node bench/blocks/run-all.mjs --iterations 5 --warmup 1`)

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

## Reproduce

1. Fetch and cache the pinned 100-block pre-state bundle once from any Ethereum archive RPC that supports `debug_traceBlockByNumber` (`prestateTracer`) and `eth_getBlockReceipts`:

```console
$ ETHEREUM_RPC_URL=https://... node bench/blocks/fetch.mjs --start 26498000 --count 100
```

2. Build all 6 runners and run the unified single-threaded leaderboard:

```console
$ zig build bench-blocks-build
$ RUSTFLAGS="-C target-cpu=native" cargo build --release --locked --manifest-path bench/blocks/runners/revm/Cargo.toml
$ RUSTFLAGS="-C target-cpu=native" cargo build --release --locked --manifest-path bench/blocks/runners/evm2/Cargo.toml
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
