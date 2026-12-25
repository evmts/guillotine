# Paired GPU throughput benchmark

Measure two committed engines on one Apple silicon Mac. The default baseline is the PR before the
throughput work, `4f5ac5543f34cd2e38f3f1ddca632cd25c09fbfc`. The candidate defaults to `HEAD`.
The comparison uses two clean detached worktrees and a single serial Guillotine reference library.
Local edits are excluded. Run from the repository root with Python 3.9 or newer and the
[GPU build dependencies](README.md#requirements). Use only trusted revisions.

```sh
zig build gpu-evm-example
python3 -B tools/gpu-evm/test_compare.py
python3 -B tools/gpu-evm/compare.py --output .scratch/gpu-paired --require-idle --require-target
```

Use a fresh output directory for each experiment. The comparison builds both executables with
`ReleaseFast`. Each timed run takes the GPU benchmark lock in the calling checkout's `.scratch`
directory. Close unrelated workloads since only programs using the same lock will wait.
The default four pairs run in AB, BA, AB, BA order with A as the baseline. Increase `--pairs` to
an even number for longer runs. To estimate noise, use identical values for `--base` and
`--candidate` in a separate run without `--require-target`.

## What counts

Each executable runs 256, 512, 4,096 and 16,384 independent native ETH and ERC-20 transfers per
batch under Osaka. The generator uses seed 1 and injects no conflicts. One batch is in flight.
Each case warms up for three batches and measures twelve. The serial engine checks receipts and
final state outside the timer. The measured time includes host encoding, scheduling, GPU execution,
settlement, synchronization and receipt decoding. Transactions arrive decoded. The rate excludes
signature recovery, trie roots, networking and disk I/O. It describes synthetic execution throughput.

The primary measure is the median across pairs of the baseline batch median divided by the
candidate batch median. The table shows the range across pairs and reports the median of the
individual runs' throughputs, latencies and GPU command-buffer times. GPU time overlaps host time.
The two aggregate TPS numbers can give a different ratio from the paired statistic.

The 10× target requires a paired speedup of at least 10 on **both** 4,096-transfer cases with
no busy samples. The other sizes show scaling and regressions. The harness rejects changed benchmark
or generator sources, missing or duplicate cases, incorrect results, interrupted timing, wrong
revision metadata and incompatible host or workload settings. `--require-idle` stops on detected
load. Omit it for diagnostic runs. A busy run can never pass the target. `--require-target` exits
with code 2 for a completed comparison that misses the target. Errors exit with code 1.

Keep `manifest.json` with the executable and reference digests, per-run JSONL files and logs,
`summary.json` with every paired ratio and `summary.txt` with the table. Include the host load and
both primary workloads when reporting a result.

## December 25, 2026 results

**The 10× target was missed.** On the Apple M4 Pro Mac mini, the median paired throughput
gain at 4,096 transactions was 1.41× for ETH and 1.11× for ERC-20. All 96 rows matched
serial Guillotine. All 12 runs reported a busy host, with CPU load between 23% and 29%
and initial GPU load at 0%. These numbers are diagnostic. The table uses the full
end-to-end batch timer at depth one.

| Workload | Batch | Baseline tx/s | Candidate tx/s | Paired gain (range) | Wall ms before → after | GPU ms before → after | Candidate p95 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| ETH | 256 | 402,181 | 472,982 | 1.22× (0.97–1.37) | 0.637 → 0.541 | 0.235 → 0.081 | 0.661 |
| ETH | 512 | 635,317 | 981,008 | 1.50× (1.19–2.05) | 0.832 → 0.522 | 0.262 → 0.080 | 0.648 |
| ETH | 4,096 | 3,620,187 | 5,097,965 | 1.41× (1.20–1.53) | 1.131 → 0.805 | 0.339 → 0.090 | 1.004 |
| ETH | 16,384 | 4,429,109 | 6,773,603 | 1.54× (1.31–1.98) | 3.699 → 2.419 | 0.646 → 0.145 | 2.593 |
| ERC-20 | 256 | 129,564 | 134,746 | 1.02× (0.90–1.07) | 1.976 → 1.901 | 1.105 → 1.100 | 2.015 |
| ERC-20 | 512 | 250,856 | 255,803 | 1.02× (0.89–1.06) | 2.041 → 2.002 | 1.124 → 1.095 | 2.077 |
| ERC-20 | 4,096 | 1,388,600 | 1,560,625 | 1.11× (1.03–1.16) | 2.950 → 2.625 | 1.368 → 1.308 | 2.995 |
| ERC-20 | 16,384 | 1,732,154 | 2,093,373 | 1.20× (1.15–1.31) | 9.459 → 7.827 | 3.322 → 3.319 | 8.186 |

The native transfer kernels reduced device time at 4,096 transfers from 0.339 to
0.090 ms. The entire batch still took 0.805 ms. The 10× goal at the measured baseline
would require roughly 0.113 ms including all host work. ERC-20 still spent 1.308 ms on
the device alone, above the 0.295 ms end-to-end target.

A four-pair control comparing two builds of the baseline gave 1.00× on both primary
cases. At 16,384 ERC-20 transfers that same control ranged from 0.36× to 3.76×.
A separate host-only trial at 16,384 ETH transfers reached 10.30× when worker wakeups
stalled the original engine. That result did not repeat in the six-pair run.
Independent trials also found that both interpreter cache variants slowed down the
ERC-20 device path when the GPU was idle before each run. Neither variant is enabled.

To reproduce the table, use Zig 0.17.1 and Metal 3.2 on macOS 26.6.2 with both revisions
available locally. Exit code 2 is expected if the target remains unmet.

```sh
python3 -B tools/gpu-evm/compare.py --pairs 6 --require-target \
  --base 4f5ac5543f34cd2e38f3f1ddca632cd25c09fbfc \
  --candidate 34447f7008fdd04b186b7e4ae11dbffb71abef73 \
  --output .scratch/metal-six-pairs
```

| Measured artifact | SHA-256 |
| --- | --- |
| Baseline | `3c5c46311b74ee7096ef8ce13f7943c095f250d7daa7f064741c84f0e9f73063` |
| Candidate | `ee88a5f5055afcb7166ec6a6e973358ce4cb142f47983f5e47ce5044b04769a0` |
| CPU reference | `b487765d354907c8864adba71e7370122f961a965b0ee61c2e71495f6dec11ae` |
