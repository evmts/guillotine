# Measurement notes

The initial runs checked the GPU against serial Guillotine. They do not establish a speedup.
The benchmark detected a busy machine. During a separate load sample, four cores were fully busy and ten
were idle. Even a high-priority thread measured about 1.4 GHz on a chain of dependent additions.
Other builds were running. Host scheduling affected both the GPU submission path and the CPU reference.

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
