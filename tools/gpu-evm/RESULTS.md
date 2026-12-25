# Measurement notes

See the [six-pair benchmark](BENCHMARK.md#december-25-2026-results) for the native
transfer kernels, combined settlement and host worker changes measured against `4f5ac5543`.

The initial runs checked the GPU against serial Guillotine. They do not establish a speedup.
The benchmark detected a busy machine. During a separate load sample, four cores were fully busy and ten
were idle. Even a high-priority thread measured about 1.4 GHz on a chain of dependent additions.
Other builds were running. Host scheduling affected both the GPU submission path and the CPU reference.

## Paired experiment on December 25, 2026

The combined engine ran 4,096 independent ETH transfers in 1.026 ms per batch, down from 1.484 ms
on the original PR. The GPU portion was 0.339 ms in both runs. The improvement came from time outside
the GPU command buffers. Small ERC-20 batches gave mixed results. Every run flagged the machine as busy,
so these measurements describe this experiment only. They do not establish an idle-host speedup.

The table compares the saved baseline binary from `788d4023a` with `bc99fdbf1` on the same M4 Pro.
Both used Zig 0.17.1 ReleaseFast and Metal 3.2. Each cell is the median of three run-level statistics,
in milliseconds. The order was baseline then change, change then baseline, baseline then change.
The harness reads the current checkout at runtime for its revision field, so the binary identities below
distinguish the two builds. The measured host clock ranged from 1.38 to 1.40 GHz.

| Transfers | Count | Batch median before → after | Batch p95 before → after | GPU median before → after |
| --- | ---: | ---: | ---: | ---: |
| ETH | 128 | 0.599 → 0.587 | 0.666 → 0.650 | 0.222 → 0.225 |
| ETH | 256 | 0.626 → 0.603 | 0.937 → 0.677 | 0.233 → 0.235 |
| ETH | 512 | 0.882 → 0.768 | 1.074 → 1.078 | 0.260 → 0.265 |
| ETH | 4,096 | 1.484 → 1.026 | 1.839 → 1.114 | 0.339 → 0.339 |
| ERC-20 | 128 | 1.811 → 1.641 | 1.895 → 1.917 | 1.080 → 1.087 |
| ERC-20 | 256 | 1.879 → 1.946 | 2.024 → 1.997 | 1.094 → 1.104 |
| ERC-20 | 512 | 1.976 → 1.993 | 2.029 → 2.124 | 1.115 → 1.127 |
| ERC-20 | 4,096 | 3.029 → 2.727 | 3.706 → 2.835 | 1.354 → 1.366 |

All 48 rows matched serial Guillotine on receipts and final state. These synthetic batches use Osaka,
one batch in flight and no injected conflicts. Sender recovery, decoding signed envelopes and computing
roots are outside the timed region. To repeat one run, pass these arguments to each built benchmark.

```sh
zig build gpu-evm -Doptimize=ReleaseFast -- --workload ether,erc20 --engine gpu --txs 128,256,512,4096 --warmup 3 --batches 12 --seed 1
```

The SHA-256 digests of the measured binaries were
`799e1eed831b9673aa85b695ae6dad77fb854c99f84e97f09ed564f4a8ddb965` (baseline) and
`b332b9128bea6d56dc1f4c0ec43ec00c682eebe963cdfce7da71b4a73a7797e9` (change).

In a separate check with one warm-up and ten measured batches, 4,096 swaps gave
`no result: OutOfMemory` and exit status 0 on the baseline. The changed engine completed the same
workload and matched the CPU. It also matched for ETH and ERC-20 batches of 16,384 at depth two and
for 256 ERC-20 transfers with 20% injected conflicts at depths one and two.

## Diagnostic run

Apple M4 Pro Mac mini, 20 GPU cores, 64 GiB, macOS 26.6.2, Zig 0.17.1 ReleaseFast, Metal 3.2.
Development tree based on `16caf1e8a` with uncommitted engine changes, December 25, 2026 UTC.
Each workload used 4,096 transactions per batch, two warm-up batches, ten measured batches, seed 1,
Osaka rules, no injected conflicts, and one batch in flight.

| Workload | GPU command buffer median | End-to-end median | End-to-end p95 |
| --- | ---: | ---: | ---: |
| ETH transfer | 0.373 ms | 32.569 ms | 56.60 ms |
| ERC-20 transfer | 1.419 ms | 9.551 ms | 57.54 ms |

The receipts and final state matched serial Guillotine in both runs. The command buffer column excludes host
work. The end-to-end column includes encoding, scheduling, copies, execution, waiting, settlement and decoding.
Both exclude state initialization, generation, sender recovery, RLP decoding, state-root computation and
the comparison itself. Treat the timings as diagnostics only. The clock rate, other work on the machine and
the initial code revision make these numbers unsuitable for ranking engines.

## Repeat on an idle machine

From the repository root, after the [setup steps](README.md), run

```sh
zig build gpu-evm -Doptimize=ReleaseFast -- --engine gpu,serial --workload ether,erc20 --txs 4096 --warmup 2 --batches 10 --seed 1 --require-idle
```

Record the exact commit, device, system load, batch sizes and pipeline depth. Report median and tail latency,
verified end-to-end transactions per second, and device time separately. Also test dependent transfers,
swaps, and mixed workloads. Check that the run completes and reports agreement before using the measurements.
