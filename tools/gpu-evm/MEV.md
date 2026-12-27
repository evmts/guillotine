# Two-venue arbitrage search

Measure how quickly the GPU finds the best simulated quote. On Apple
silicon, set up the [toolchain](README.md), then run from the repository root.

```sh
# Quick check, 32 quotes per snapshot
zig build gpu-evm-mev -Doptimize=ReleaseFast -- --markets 2 --sizes 8 --rounds 2 --warmup 1

# Default search, 4,096 quotes
zig build gpu-evm-mev -Doptimize=ReleaseFast > search.jsonl

# Largest grid with resident inputs, compact lanes and fused ranking
zig build gpu-evm-mev -Doptimize=ReleaseFast -- --markets 1024 --sizes 32 \
  --rounds 12 --warmup 3 --seed 901 --gas-gwei 20 --reuse-input 1 --blocking-wait 1 \
  --gpu-reduce 1 --fuse-reduce 1 --compact-lanes 1 > large.jsonl
```

Each run emits two JSON lines. `dislocated` introduces a 0.8–5% reserve
price gap. `balanced` starts both venues at 2,000 tokens per native unit
and must have no winner. A dislocated search at zero gas price must have
one. Values use 18 decimals. Large integers may be quoted.

This offline workload measures simulated quotes per second. It omits
token transfers, approvals, router calls, inclusion payments and competing
orders. It cannot predict realized profit or [block throughput](BENCHMARK.md).

## What runs

Each candidate is an Osaka transaction from a distinct funded sender. A small
[contract](mev.zig) reads reserves from storage, swaps native units into tokens at
one venue and swaps the result back at the other. For input `a` and reserves
`x, y`, each swap pays 30 basis points and rounds down.

```text
out = floor(997 × a × y / (1000 × x + 997 × a))
net = final output − starting input − receipt gas used × gas price
```

The contract updates all four storage slots and returns the final quote as 32
bytes of revert data. The deliberate revert restores the reserves between
candidates. The transaction still pays gas and consumes its sender's nonce. The
host counts strictly profitable trades and keeps the largest net gain. Ties go
to the first candidate in market, direction (A-B first) and ascending size order.
The winner is null if all trades lose or break even.

Every snapshot, including warmups, checks receipts and post-state against
serial Guillotine, reserve rollback, every quote against the [integer
model](mev_model.zig), profitable count and winner. Refusal, missing device
timing or disagreement fails the run. Inspect `compiled`, `interpreted` and
`busy` before comparing machines.

## Options

| Option | Default | Meaning |
| --- | ---: | --- |
| `--markets` | 64 | 1–1,024 independent venue pairs |
| `--sizes` | 32 | 1–512 inputs in increments of 0.25 native units |
| `--gas-gwei` | 20 | 0–10,000 gwei per gas, also used as the base fee |
| `--seed` | 901 | First measured snapshot seed, incremented modulo 2⁶⁴ |
| `--warmup` | 3 | 0–20 preceding snapshots per scenario |
| `--rounds` | 12 | 1–100 measured snapshots per scenario |
| `--reuse-input` | 0 | 1 keeps the same transaction grid in GPU memory across snapshots |
| `--blocking-wait` | 0 | 1 waits for Metal without the engine's 2 ms spin loop |
| `--profile` | 0 | 1 measures execution and settlement separately. Requires fusion off. |
| `--gpu-reduce` | 0 | Reduce each 256 candidates to one count and winner on Metal |
| `--fuse-reduce` | 0 | Try to append ranking to execution. Requires GPU reduction |
| `--compact-lanes` | 0 | Smaller initial scratch class. Larger retry classes remain available |

The product of markets, two directions and sizes cannot exceed 65,536.
The first measured round always pays for encoding, even after warmup.
Reusing the grid preserves sender evidence. A new snapshot still replaces
balances, nonces, code and storage. See the [scheduling model](verify/model/reuse_schedule.py).

## Timing and checks

| Time | Scope |
| --- | --- |
| `state_load_ns` | Load the prepared snapshot before search |
| `execute_ns` | Submit and wait, including any fused ranking |
| `device_ns` | GPU execution and settlement command time |
| `submit_thread_ns` | Calling thread CPU time, which excludes time asleep |
| `reduced_search_ns` | Encode or reuse through the host fold of GPU summaries |
| `gpu_ns` | Full search including receipt decode and CPU ranking |
| `serial_ns` | Serial Guillotine execution and ranking |

Construction, verification and serialization are outside the search timers.
To split `device_ns` into execution and settlement, use `--profile 1`
with fusion off. The extra command changes scheduling. Standalone ranking
has a separate `reduction_device_ns`, which is zero for fused work.

Alternate baseline and candidate run order. Pass files in baseline-first
pairs. Permit a fixed change to the three reduction and lane flags only
when comparing strategies.

```sh
python3 -B tools/gpu-evm/mev_compare.py --allow-strategy-change \
  base1.jsonl new1.jsonl base2.jsonl new2.jsonl
```

The checker requires verified runs with matching hardware, settings, execution
tiers, winners and profitable counts. It rejects invalid timing or counts and
checks each winner’s size, market, direction, gas cost and net profit. A
zero-price dislocated grid must have a winner. The CSV reports per-run medians
and totals in nanoseconds. Phase medians may come from different snapshots.

In the comparison CSV, `search_ns` is time to the answer. Loaded timings
add each snapshot's own load time before aggregation. Blank loaded fields
mean the binary did not measure that phase. Use `search_total_ns` for all
rounds and `total_ns` for the full GPU path.

## On-device ranking

The [reducer](mev_reduce.zig) accepts one synchronous submission on an idle
engine. Only an initial full-range parallel launch without profiling, a
transfer shortcut or a predecessor may append the [kernel](shaders/mev_reduce.metal).
A buffer barrier orders it after settlement. Each group checks the device
commit flag, output and log extents and fault flag before reading receipts.
Inactive tail lanes participate in the reduction barriers. All valid leaves
check the revert shape and use checked 256-bit input and gas costs. Even
invalid losing candidates invalidate the result. Equal net profits keep the
lowest original index. At the maximum grid, the CPU folds 256 summaries
(28 KiB).

The host checks the committed flight, serial number, settings and reduction
generation before using the summaries. Retries and splits take the standalone
path only after commitment. Refusal or GPU errors fail the run. A pipeline
that cannot run the required group size reports `cpu_unsupported_group`.
Inspect `reduction_mode`, `appended_samples` and `fused_samples` to distinguish
a successful attachment from fallback.

The [ranking proof](verify/lean/GpuEvm/Quotes.lean) covers selection
and costs under its stated assumptions. Run the [Lean audit](verify/lean/README.md)
and the following tests. Solver checks require Python Z3.

```sh
zig build test-gpu-evm -Dtest-filter='quote reduction'
zig build gpu-evm-build -Doptimize=ReleaseFast
python3 -B tools/gpu-evm/mev_matrix.py zig-out/bin/guillotine-gpu-mev --extra 10
python3 -B tools/gpu-evm/verify/model/mev_reduce.py
python3 -B tools/gpu-evm/verify/model/mev_fused.py
python3 -B tools/gpu-evm/verify/smt/mev_reduce.py
python3 -B tools/gpu-evm/verify/smt/mev_fused.py
python3 -B tools/gpu-evm/verify/smt/mev_words.py  # optional second solver via --bitwuzla PATH
python3 -B tools/gpu-evm/verify/smt/mev_rank.py
python3 -B tools/gpu-evm/test_mev_compare.py
```

## Snapshot loading and the compact profile

`Engine.load` first checks that the engine is idle. After an error it
rebuilds both indexes. With a healthy engine, the account index can be
kept only when the count and every address in order still match. The
[loader](state.zig) replaces plain account payloads during this check.
A late mismatch discards those provisional writes and rebuilds from the
incoming snapshot. A successful match still replaces storage, code, fees
and program selection. This optimization is independent of transaction
input reuse and never skips EVM execution.

The compact class rounds the candidate count up to a multiple of 32, capped
at 16,384 lanes. It uses 78 MiB of lane scratch at the cap, down from about
260 MiB for the default first class. Additional classes can allocate more.
Check `first_class` and `scratch_bytes` on the target device. A smaller grid
may run faster with the default class.

### Paired M3 Max measurements

These are historical development builds on a 40-core M3 Max with macOS
27.2.1, Zig 0.17.1 ReleaseFast and Metal 3.2. All runs used 32 sizes, seed
901, 20 gwei, three warmups and 12 measured rounds.

These [36 comparisons](mev-reload-m3.csv) used three binaries, six orderings
(all permutations) per grid and both market scenarios. Each invocation used
the 12-round command above, with 64, 256 or 1,024 markets, input reuse and
blocking waits. The starting point used host ranking. Both later builds
used fused ranking and compact lanes. The same CPU reference and workload
checked every round. A separate full decode and host ranking remained enabled.

| Candidates | Million quotes/s | Search vs original GPU | Full GPU timer vs original | Search vs serial | Load vs fresh | Load + search vs fresh |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4,096 | 3.58 / 4.16 | 1.04× / 1.12× | 0.99× / 1.07× | 3.29× / 3.84× | 4.09× / 4.12× | 1.04× / 1.09× |
| 16,384 | 11.46 / 11.80 | 1.23× / 1.30× | 1.08× / 1.15× | 11.25× / 11.76× | 4.84× / 4.65× | 1.22× / 1.23× |
| 65,536 | 22.11 / 21.34 | 2.26× / 2.18× | 1.88× / 1.84× | 22.31× / 21.66× | 4.81× / 4.73× | 1.44× / 1.42× |

Values are dislocated / balanced. Each ratio is the median of the six paired
ratios of run medians. Rates use the new time to a ranked answer. Loading
improved in all 36 comparisons. At 65,536, median calling-thread submission
time dropped from 2,015 / 2,092 µs to 67 / 65 µs. At 4,096, the dislocated
full time slightly regressed. Busy flags were set in 13 / 11 of the 18
large-grid observations. No observations were discarded. The results are
diagnostic and apply to these simulated quotes only.

Build identities use SHA-256 prefixes because the recorded revision in
each prebuilt run identifies the launch directory. The `base` columns
(`orig`, `19025e6b5e23b265`) use the GPU sources of `98a7cb8e`. The
`fresh` columns (`prepbase`, `86a472b9578633c9`) use `e66acdf1` with load
timing added. The `new` columns (`prepfast`, `64d1fb87bcfec73b`) add the
single-pass loader. All three used the M3 Max setup above. The `total_ns`
columns here sum the time to an answer over all 12 snapshots. Full GPU
timers include the additional decode and ranking. The original binary
had no state-load timer, so the last two columns use the instrumented
fresh loader as their baseline.

### What would it take to reach 10×?

In the 65,536-candidate runs the median device interval was 2.13 / 2.19 ms
and the median time to an answer was 2.96 / 3.07 ms. The calling thread
spent about 67 / 65 µs submitting work. That CPU time is not the entire
difference between the device and wall timers.

For a single snapshot, suppose the device duration stays fixed and all time
outside the command buffer disappears. Dividing `base_search_ns` by
`new_device_ns` in each pair gives a median of 3.14× / 3.15× against the
original GPU. Reaching 10× would require the device interval itself to
shrink by at least 3.19× / 3.18× in this model, even with zero host
overhead. These bounds describe latency for the measured command sequence.
They do not predict the effect of changing kernels or overlapping snapshots.

### Include the first encode and every measured round

For a sequence of 12 snapshots, divide 12 times the grid size by the
sum of all 12 durations, then take the median rate across the six runs.
At 65,536 candidates the M3 Max results in millions of quotes per second
were as follows. All rows exclude construction of the synthetic reserves,
the independent CPU execution and correctness checks.

| Phases timed | Dislocated | Balanced | Totals in the paired CSV |
| --- | ---: | ---: | --- |
| Encode or reuse through ranked answer | 21.27 | 20.56 | `new_total_ns` |
| Also load each snapshot | 18.94 | 18.33 | `new_loaded_search_total_ns` |
| Also decode all receipts and rerank on the host | 15.98 | 15.71 | `new_loaded_full_total_ns` |

Here `new_total_ns` in the archived CSV measures search alone. Including
the first encode, search improved 2.19× / 2.08× over the original GPU.
The loaded full path improved 1.38× / 1.38× over the instrumented fresh
loader. The 10× target over the original GPU remains open.

### Isolate index reuse

Run this [microbenchmark](reload_bench.zig) on Apple silicon to compare the
two paths in the same build. Both paths reserve their tables in bulk.
It alternates which path runs first, changes values every time, excludes
the first two pairs, then checks the resulting records and index lookups.

```sh
GE_OPT=fast bash tools/gpu-evm/dev.sh run reload_bench.zig > reload.csv
```

On a busy M4 Pro, [20 pairs per case](reload-m4.csv) at 65,536 accounts
gave median paired ratios of 4.93× for plain accounts, 4.22× with one
exchange and 1.53× with storage on every account. Swapping the middle
two accounts forces a rebuild. That case was 0.90× at 256 and 0.92× at
4,096. This measures host writes to shared buffers. No GPU commands run
inside the microbenchmark.

See the [ordered-index proof](verify/lean/GpuEvm/Reload.lean) and run
`python3 -B tools/gpu-evm/verify/smt/reload.py` with Python Z3 for the
address layout, index encoding and capacity bounds.

For earlier comparisons, see the [measurement notes](https://github.com/evmts/guillotine/blob/0495080a35e55fae33801c65f434ca6b575a2f0f/tools/gpu-evm/MEV.md),
[M3 ranking pairs](mev-m3-pairs.csv) and [M4 Pro dispatch pairs](perf/mev-dispatch-m4pro.csv).
