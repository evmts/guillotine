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
