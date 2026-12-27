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

## Latest run with automatic compilation limited to 8 KiB

At `1d172e26f`, 4,096-transfer batches reached **6.09 million ETH transfers/s**
and **2.06 million ERC-20 transfers/s**. The six-pair speedups against the
original baseline were 1.81× and 1.67×. Both missed 10×. All 96 rows from
the six pairs and all 64 from four pairs against the previous PR head
matched serial Guillotine. Every row reported a busy host. The table uses
median rates and the median of the paired ratios. The two measures can
differ when the baseline varies.

| Baseline | Workload | Baseline tx/s | New tx/s | Paired gain (range) | New median / p95 ms |
| --- | --- | ---: | ---: | ---: | ---: |
| Original | ETH | 3,307,772 | 6,093,544 | 1.81× (1.75–2.03) | 0.672 / 0.818 |
| Original | ERC-20 | 1,250,232 | 2,057,209 | 1.67× (1.37–1.76) | 1.993 / 2.404 |
| Prior PR | ETH | 4,309,965 | 6,165,913 | 1.42× (1.24–1.59) | 0.666 / 1.266 |
| Prior PR | ERC-20 | 1,389,411 | 2,127,713 | 1.58× (1.41–2.90) | 1.925 / 2.516 |

In the six-pair run the median device time was 0.077 ms for ETH and 0.639 ms
for ERC-20. The 10× wall-time budgets were 0.124 ms and 0.328 ms. ETH needs
less host work and waiting. ERC-20 also needs faster device execution.
All 40 candidate ERC-20 rows across these two comparisons used compiled code.

A separate test of a swap through a large router spent over eleven minutes
in synchronous compilation before cancellation. With the 8 KiB limit, swaps
ran on the GPU interpreter at depths one and two and matched the reference.
The smaller ERC-20 and WETH programs still compiled. This is an input-size
heuristic. It cannot guarantee a cold-start time.

```sh
python3 -B tools/gpu-evm/compare.py --pairs 6 --require-target \
  --base 4f5ac5543f34cd2e38f3f1ddca632cd25c09fbfc \
  --candidate 1d172e26f23c470dcec5a760caa5fbcd2a7df2bf --output .scratch/metal-capped-six
python3 -B tools/gpu-evm/compare.py --pairs 4 --require-target \
  --base dc78e84a426f63ce50d392f53c68a28cc8c175b7 \
  --candidate 1d172e26f23c470dcec5a760caa5fbcd2a7df2bf --output .scratch/metal-capped-four
```

## Follow-up with compiled contracts and two-pass native transfers

At `ca7a67c50` the primary 4,096-transaction cases improved **2.44× for ETH** and
**1.75× for ERC-20** against the original baseline. Both fell short of 10×. The
Apple M4 Pro Mac mini ran macOS 26.6.2 with Zig 0.17.1 and Metal 3.2. The host
reported busy for all 96 rows across six pairs. All matched serial Guillotine.
Treat the results as diagnostics. In particular, the large spread at 16,384
transfers makes a single fast pair unreliable.

| Workload | Batch | Baseline tx/s | Candidate tx/s | Paired gain (range) | Wall ms before → after | GPU ms before → after | Candidate p95 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| ETH | 256 | 231,729 | 520,255 | 2.22× (1.32–3.20) | 1.119 → 0.492 | 0.236 → 0.076 | 0.634 |
| ETH | 512 | 470,193 | 1,032,737 | 2.25× (1.67–3.03) | 1.089 → 0.496 | 0.265 → 0.075 | 0.722 |
| ETH | 4,096 | 2,505,947 | 6,033,299 | 2.44× (1.57–3.01) | 1.636 → 0.679 | 0.341 → 0.077 | 1.649 |
| ETH | 16,384 | 1,624,641 | 12,481,752 | 6.85× (5.04–16.54) | 10.093 → 1.313 | 0.686 → 0.140 | 4.706 |
| ERC-20 | 256 | 145,297 | 213,560 | 1.70× (1.30–4.10) | 1.762 → 1.199 | 1.103 → 0.439 | 2.049 |
| ERC-20 | 512 | 231,625 | 504,392 | 2.25× (1.92–2.77) | 2.210 → 1.016 | 1.129 → 0.431 | 2.533 |
| ERC-20 | 4,096 | 1,159,869 | 2,016,047 | 1.75× (1.60–2.30) | 3.545 → 2.032 | 1.383 → 0.619 | 4.447 |
| ERC-20 | 16,384 | 623,261 | 2,508,589 | 3.84× (1.92–4.77) | 26.330 → 6.533 | 3.320 → 1.649 | 10.608 |

At 4,096 transactions the 10× budgets based on these baseline medians are
0.164 ms (ETH) and 0.355 ms (ERC-20). ETH already spends only 0.077 ms on
the GPU. Most of the 0.679 ms wall time remains outside that interval.
ERC-20 spends 0.619 ms on the device alone. These figures measure repeated
batches after warmup. The first use of a code and selector set can require
a synchronous Metal compile. Cold compilation can take much longer than
a batch and is outside these steady-state rates.

Four alternating pairs against the prior PR head `dc78e84a4` gave 2.10×
for ETH and 1.69× for ERC-20 at 4,096 transactions. Those 64 rows also
matched serial Guillotine and reported a busy host. Each comparison uses
its own baseline timings. For a different workload see [two-venue
opportunity search](MEV.md).

```sh
python3 -B tools/gpu-evm/compare.py --pairs 6 --require-target \
  --base 4f5ac5543f34cd2e38f3f1ddca632cd25c09fbfc \
  --candidate ca7a67c50d147567d8e6c8d3aac522f2a98c89c6 \
  --output .scratch/metal-compiled-six
python3 -B tools/gpu-evm/compare.py --pairs 4 --require-target \
  --base dc78e84a426f63ce50d392f53c68a28cc8c175b7 \
  --candidate ca7a67c50d147567d8e6c8d3aac522f2a98c89c6 \
  --output .scratch/metal-compiled-four
```

Both comparisons returned exit code 2 for the unmet target. The six-pair
artifact SHA-256 values were `af95ec17977d67832f3e9a712e9feb4ef909b9fa35bb6bb55db9008405dd16ee`
for the baseline and `93f10a2438997097e531fa3370d7bf9d2e2566a2323cbe917a6d4c8a8fce4bec`
for the candidate. The serial reference digest matched the earlier run below.

## Earlier December 25, 2026 results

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

## Receipt projection

This host-only test measures two ways to fill an array of status, gas and
log counts from completed GPU buffers. It excludes the cost of
[checking full logs in zEVM](https://github.com/evmts/zevm/blob/6b16dc3f120056433c409c12df1aa880cc7f20e0/tools/metal/README.md#measure-log-comparison).
The first decodes all owned receipts and
then selects the three fields. The second validates the borrowed view and
reads them directly. Both must match the fixture for every index.

```sh
zig run tools/gpu-evm/receipt_bench.zig -lc -O ReleaseFast > receipts.csv
```

[Raw timings](perf/receipt-projection-m4pro.csv) use nanoseconds for the
specified repeat count. Each case has two warmup pairs then twelve pairs
in alternating order. On a busy M4 Pro with Zig 0.17.1, the median paired
speedup with eight workers at 4,096 receipts was 1.64× for transfers,
2.49× for reverts with output and 2.94× for logs. At 65,536 receipts,
using one worker to avoid scheduling noise gave 1.53×, 2.25× and 2.44×.
This measures only receipt projection. Snapshot preparation, transaction
execution, dispatch, CPU replay and the rest of zEVM are outside this timer.

### December 27 dispatch control

The large-grid quote result does not establish a general transfer gain.
On the M4 Pro, the stock six-pair comparison below gave median paired
ratios of **0.66× for ETH and 1.35× for ERC-20** at 4,096 transactions.
All runs reported a busy host. Device medians moved from 77 to 82 µs and
from 639 to 634 µs respectively. Median host wait time moved from 533
to 763 µs and from 1,489 to 1,291 µs. The full ratio varied from 0.57 to
1.18 for ETH and 0.77 to 2.09 for ERC-20. All 96 rows were serial-checked.

```sh
python3 -B tools/gpu-evm/compare.py --pairs 6 --output .scratch/dispatch-six \
  --base 98a7cb8e703777e14d9e1c8e902423e94e5822bc \
  --candidate 0dc3ce338ef2d019f2209b0b054815a23e0498bc
```

On the M3 Max, [six three-way comparisons](transfers-m3.csv) used the same
flags and ran all six permutations of the original GPU build, the updated
engine and a repeat of the original binary. The two engine versions matched
the benchmark and execution sources of the commits above. Their prebuilt
binary SHA-256 prefixes are `af11a8e4284165ff` and `0fbc957ce0e9ec7d`.
All 144 rows were checked. Eleven of 18 invocations flagged concurrent load.

| 4,096 transactions | Original / updated time | Original / identical control time |
| --- | ---: | ---: |
| ETH | 1.042× | 1.057× |
| ERC-20 | 1.002× | 1.002× |

The difference from the same-binary control is too small to claim a stable
speedup. These transfer workloads do not use the optional quote reducer.
