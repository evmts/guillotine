# Two-venue arbitrage search

Run from the repository root on Apple silicon with the [GPU toolchain](README.md).

```sh
zig build gpu-evm-mev -Doptimize=ReleaseFast > search.jsonl
zig build gpu-evm-mev -Doptimize=ReleaseFast -- --markets 2 --sizes 8 --rounds 2 --warmup 1
zig build test-gpu-evm-cli
```

The first command searches 64 independent markets, both directions per market and
32 trade sizes per direction. That makes **4,096 candidates per snapshot**. The
second command runs a quick check with 32 candidates. The third runs the model and
CLI tests without Metal.

Each line of output covers one scenario. In `dislocated`, one venue in each market
offers 0.8% to 5% more tokens per native unit at the initial reserve ratio. The
direction and depth vary by market. In `balanced`, both venues start at 2,000 tokens
per native unit. No search should make a profit there. Each venue holds 500 to 2,000
native units. All amounts use 18 decimal places.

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

This is an offline search over synthetic liquidity. The input is a calldata
quantity. There are no actual token transfers or live orders. Gas covers this
quote contract only. It omits router calls, token approvals, inclusion payments,
competing orders and changing block state. The reported profit is a model output.

## Timing and checks

The GPU timer includes batch encoding or reissue, dispatch, waiting, receipt decoding and
ranking. Device time is reported separately. Serial Guillotine executes and ranks
the same transactions. The first engine alternates each round. Both timers start
after candidate construction and state loading. Snapshot loading, verification
and JSON serialization are outside the timers.

Every round, including warmups, compares receipts and post-state with serial
Guillotine, checks reserve rollback, checks every quote against the independent
[integer model](mev_model.zig) and compares the profitable count and winner.
A refused batch, missing device timing, mismatched output or profitable balanced
trade fails the run. Each line reports the configuration, host load, timing
percentiles, candidates per second from median wall time and individual samples.
Each sample splits its candidate count into `compiled` and `interpreted` executions.
Large integers outside the JSON safe integer range use decimal strings.
Check `busy` before comparing rates. These are simulated opportunities evaluated
per second, separate from the [transfer throughput target](BENCHMARK.md).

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

The product of markets, two directions and sizes must fit in 65,536 candidates.

## On-device ranking

All three switches are optional and default to zero. They apply to this
benchmark only. They do not change the default EVM or zEVM configuration.

| Option | Meaning when set to 1 |
| --- | --- |
| `--gpu-reduce` | Use Metal to return a profitable count and winner per 256 candidates. |
| `--fuse-reduce` | Require `--gpu-reduce 1` and try to append ranking to the first EVM command. |
| `--compact-lanes` | Size the initial scratch class for this contract and preserve all larger retry classes. |

For a repeated 65,536-candidate grid, run the following command.

```sh
zig build gpu-evm-mev -Doptimize=ReleaseFast -- --markets 1024 --sizes 32 \
  --rounds 12 --warmup 3 --seed 901 --gas-gwei 20 --reuse-input 1 --blocking-wait 1 \
  --gpu-reduce 1 --fuse-reduce 1 --compact-lanes 1
```

The compact class rounds the candidate count up to a multiple of 32, capped
at 16,384 lanes. It uses 78 MiB of lane scratch at the cap, down from about
260 MiB for the default first class. Additional classes can allocate more.
Check `first_class` and `scratch_bytes` on the target device. A smaller grid
may run faster with the default class.

### What the timers include

`reduced_search_ns` ends when the host has folded the GPU summaries. It
includes input encoding or reuse, submission, waiting and reduction. A fused
dispatch is inside `execute_ns`. Its `reduction_device_ns` is zero because
the command has one device timer. A standalone dispatch has its own device
timer, and its full host cost is in `reduction_ns`. The `gpu_ns` timer
continues through full receipt decoding and a separate CPU ranking. The
CPU reference, storage rollback, full-width ranking and individual quote
checks still run on every snapshot. The first measured snapshot pays for
encoding even after warmup.

To compare the command above with the same grid and all three switches off,
save the JSONL files and alternate the order of the two runs each pair.

```sh
python3 -B tools/gpu-evm/mev_compare.py --allow-strategy-change \
  base1.jsonl new1.jsonl base2.jsonl new2.jsonl
```

The checker permits a fixed difference in these three switches only when
requested. It rejects changes to workload, hardware, results or execution
tiers. In the CSV, `search_ns` measures time to a ranked answer and
`gpu_ns` includes full decoding and host ranking. Corresponding totals include
every measured sample. Check both columns and the busy flags.

### When the GPU result is usable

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

Run the [device tests](tests/mev_reduce.zig) and independent models from the
repository root. The solver scripts require Python Z3. The [Lean audit](verify/lean/README.md)
covers selection and cost arithmetic under its stated hypotheses. The models
do not prove the Metal compiler, driver or entire transaction engine correct.

```sh
zig build test-gpu-evm -Dtest-filter='quote reduction'
zig build gpu-evm-build -Doptimize=ReleaseFast
python3 -B tools/gpu-evm/mev_matrix.py zig-out/bin/guillotine-gpu-mev --extra 10
python3 -B tools/gpu-evm/verify/model/mev_reduce.py
python3 -B tools/gpu-evm/verify/model/mev_fused.py
python3 -B tools/gpu-evm/verify/smt/mev_reduce.py
python3 -B tools/gpu-evm/verify/smt/mev_fused.py
python3 -B tools/gpu-evm/verify/smt/mev_words.py  # optional second solver via --bitwuzla PATH
```

## Repeated searches and dispatch cost

For a fixed grid, use the same encoded candidates with a new reserve snapshot each round.
For a larger grid of 16,384 candidates, the following command also frees the
calling thread while Metal runs.

```sh
zig build gpu-evm-mev -Doptimize=ReleaseFast -- --markets 256 --reuse-input 1 --blocking-wait 1
```

The first measured round of **each** scenario always pays for encoding. Warmups
cannot supply a free initial batch. Subsequent rounds report `reused_input: true`
only when they consume a finished batch via [Engine.reuse](engine.zig). That API
issues a fresh handle, invalidates the previous receipt views and runs the
normal submission and completion paths. It retains no prices, quotes, contract
bindings or transaction outcomes. Use `encode` again if any transaction changes.
A mapped input must be left untouched after sealing. Blocking waits can increase
wake latency, particularly on small batches.

Each sample's `gpu_ns` is the sum of `encode_ns` (including reissue), `execute_ns`,
`decode_ns` and `rank_ns`. The execution interval includes `submit_ns` (JIT
preparation, grouping, command encoding and submission) and `wait_ns` (wall
time in device waits). Device time overlaps these intervals. Never add it to
the wall time. `submit_thread_ns` and `execute_thread_ns` measure CPU time on
the calling thread only, excluding other workers and driver threads. Zero
can indicate an unavailable clock. The rate in each JSON line uses the
median snapshot. To include the first encode in an amortized rate, divide
the total measured candidates by the sum of all `gpu_ns` values in seconds.

`python3 -B tools/gpu-evm/verify/smt/reuse.py` checks local models of the
generation guard, resealing after a gas-limit refusal and saturating call
counters. It assumes a live engine, immutable inputs and a generation counter
that has not overflowed. The GPU acceptance tests exercise these transitions,
including changing balances with seed 55831 and rejecting foreign handles.

## Checking the model

Run `python3 -B tools/gpu-evm/verify/smt/mev.py` with z3-solver installed.
For the nonnegative integer amounts and positive reserves generated by
`fill` and `Candidate.input`, the script bounds the product in `quote` and
proves each output is smaller than the reserve. The same argument applies
to the second leg. The floor inequalities model the two unsigned divisions in
`swap`. With matching prices they imply a loss before gas. With a gap of at
least 80 basis points, a 0.25-unit trade in the favorable direction yields
at least 502 tokens and finishes above 0.25 units before gas. The script also
checks the maximum-profit update in `Ranking.offer`.

These are proofs about the integer model. The connection to the executed
bytecode is checked by differential execution, including a zero-gas search
in `zig build test-gpu-evm`. The host tests exercise 2,000 randomized swaps
with seed 901.

## Comparing input reuse and wait modes

At [0150016ff](https://github.com/evmts/guillotine/commit/0150016ffe47798538d02e8c73aa96571e1a339a),
eight ReleaseFast runs of each configuration on the M4 Pro Mac mini rotated
the order of the prior GPU build (`0f1ca3326`), the new build with fresh
encoding, resident inputs, and resident inputs with blocking waits. Each
run used 3 warmups and 12 timed snapshots per scenario, with the same seeds
901–912. Only `--markets` changed between grid sizes (64 or 256).
All 64 runs flagged a busy host. Treat the rates as diagnostics.

The table gives medians of per-run rates and matched wall-time ratios.
Each cell with two numbers lists dislocated then balanced markets.
All 15,728,640 timed quotes ran in the compiled tier and passed verification.
Every snapshot's winner and count of profitable candidates agreed across builds.

| Grid | Configuration | Million candidates/s | vs prior GPU | vs serial |
| ---: | --- | ---: | ---: | ---: |
| 4,096 | Fresh encoding | 1.79 / 1.81 | 1.03× / 1.03× | 5.46× / 5.59× |
| 4,096 | Resident | 2.20 / 2.24 | 1.28× / 1.30× | 6.79× / 6.89× |
| 4,096 | Resident, blocking | 2.25 / 2.18 | 1.27× / 1.24× | 6.71× / 6.64× |
| 16,384 | Fresh encoding | 2.69 / 2.70 | 1.02× / 1.03× | 8.60× / 8.47× |
| 16,384 | Resident | 4.37 / 4.40 | 1.66× / 1.66× | 13.74× / 13.73× |
| 16,384 | Resident, blocking | 4.39 / 4.35 | 1.66× / 1.67× | 13.73× / 13.69× |

The large grid cleared 10× serial with resident inputs in all eight pairs.
No configuration reached 10× the prior GPU. On the large grid, median
input preparation fell from 2.37–2.40 ms to under 2 µs. Blocking reduced
calling-thread time inside execution from 2.17–2.23 ms to 0.27–0.28 ms.
Submission still took about 0.23 ms of CPU time. GPU time was about 1.27 ms.

Including the first encode and all slow samples, the large blocking runs
averaged 4.03 / 4.08 million candidates/s. Results varied with host load.
A separate invocation of the same large blocking workload during concurrent
builds spent 20–22 ms waiting and reached only 0.69 / 0.68 million candidates/s.
Use the default wait for latency-sensitive workloads unless measurements
on the target host favor blocking.

## Earlier measured run

At `1d172e26f` the default command evaluated 4,096 candidates per snapshot on
the M4 Pro Mac mini in ReleaseFast. All 98,304 measured candidates used the
compiled GPU tier and agreed with the serial engine and quote model. The
host was busy, so the rates are diagnostic. The ratio here compares GPU
search to serial CPU search on the same revision.

| Scenario | GPU candidates/s | Serial candidates/s | Ratio | GPU wall median / p95 | Device median | Profitable per snapshot |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Dislocated | 1,427,820 | 265,697 | 5.37× | 2.869 / 6.087 ms | 0.510 ms | 1,602–1,824 |
| Balanced | 1,423,768 | 279,357 | 5.10× | 2.877 / 8.834 ms | 0.511 ms | 0 |

For seed 901 the winning trade used 8 native units in market 49, B to A.
It returned 8.247218546509440692 units. Gas cost 0.00083724 units and the
modeled net gain was 0.246381306509440692 units.

All 24 winners (including null results) and profitable counts also matched the
interpreter build `54f4b2b55` and the earlier compiled build `ca7a67c50`.

## Retaining sender evidence across snapshots

Large grids use parallel encoding. Each worker compares its calls against the
first transaction in the **whole** input. A failed size check discards the
uniform-call summary. After a full initial CPU schedule, one group per
transaction proves that the immutable input has distinct senders. Reissued
batches can keep that fact across state loads. A partial schedule, native
transfer shortcut or conflict regrouping cannot supply it. The next encoding
starts over. Program lookup and conflict detection still run against current
state. See the [Lean proof](verify/lean/GpuEvm/Reuse.lean),
[finite model](verify/model/reuse_schedule.py) and [SMT checks](verify/smt/reuse_schedule.py).

[Paired measurements](perf/mev-dispatch-m4pro.csv) compare the GPU sources
at `9d7bd6ada` with just this scheduling change on a 14-core M4 Pro with 20 GPU
cores, 64 GiB, macOS 26.6.2, Zig 0.17.1 ReleaseFast and Metal 3.2 at `-O2`.
All runs reported a busy host. These numbers describe contention on that
machine. They are unsuitable for predicting throughput on an idle machine.

| Candidates | Reuse | Pairs | Search speedup | Submission CPU speedup | Device speedup |
| ---: | :---: | ---: | ---: | ---: | ---: |
| 65,536 | Yes | 8 | 1.78× / 1.58× | 35.61× / 35.40× | 0.99× / 1.00× |
| 16,384 | Yes | 8 | 0.99× / 0.98× | 0.98× / 0.98× | 1.01× / 1.00× |
| 65,536 | No | 6 | 1.14× / 1.11× | 1.31× / 1.29× | 1.00× / 1.00× |

Each cell gives dislocated / balanced median paired ratios of baseline to
candidate time. Each run uses the median of 12 snapshots including the
first encode. At 65,536 with reuse the calling thread spent roughly 0.24 ms
submitting work, down from 8.5–8.6 ms. Both scenarios won all eight search
comparisons. Taking **total** search time per run instead gives 1.73× / 1.44×.
Device times barely changed. The smaller control already used serial encoding.

To reproduce, alternate the order of the two builds every pair. Keep stdout
from each invocation as a separate JSONL file. Use 256 markets for the smaller
grid or `--reuse-input 0` for fresh encoding. Run the checker separately for
each configuration, always listing the baseline first within a pair.

```sh
zig build gpu-evm-mev -Doptimize=ReleaseFast -- --markets 1024 --sizes 32 \
  --rounds 12 --warmup 3 --seed 901 --gas-gwei 20 --reuse-input 1 --blocking-wait 1
python3 -B tools/gpu-evm/mev_compare.py base1.jsonl new1.jsonl base2.jsonl new2.jsonl
python3 -B tools/gpu-evm/test_mev_compare.py
```

The checker requires verified runs with matching hardware, settings, execution
tiers, winners and profitable counts. It rejects invalid timing or counts and
checks each winner’s size, market, direction, gas cost and net profit. A
zero-price dislocated grid must have a winner. The CSV reports per-run medians
and totals in nanoseconds. Phase medians may come from different snapshots.

## Exact ranking

Both timed searches use [the same ranker](mev_model.zig). It advances the
input by one size increment per quote, restarting at each direction. Gas cost
and input fit in 128 bits for the CLI range. A quote with any high output
bits uses full 256-bit arithmetic. The cached maximum saturates at the
largest 128-bit value so a later narrow quote cannot displace a larger winner.
Strict comparisons keep the earlier candidate on ties. The untimed verifier
also ranks the CPU receipts using the original full-width arithmetic and
index-based inputs to catch mistakes shared by both timed paths.

On the busy M4 Pro, six alternating pairs per grid against the original
ranker gave a median paired speedup of 1.87× for the ranking phase at
16,384 candidates in both scenarios. At 65,536 candidates the corresponding
ratios were 1.92× and 1.83×. All pairs improved this phase. These figures
exclude transaction execution and receipt decoding. Use the same command and
pair order as in the dispatch comparison and compare the two rank columns.

See the [bounded differential model](verify/model/mev_rank.py),
[arithmetic checks](verify/smt/mev_rank.py) and [selection proofs](verify/lean/GpuEvm/Quotes.lean).

## December 27 search measurements

Eight alternating pairs per grid on a 40-core Apple M3 Max, macOS 27.2.1,
Zig 0.17.1 ReleaseFast and Metal 3.2. The first build used the GPU sources
from `98a7cb8e`. The second used the dispatch, rank and fused reduction
prototypes with default lanes. These are development builds. The final
integration adds stricter request checks, the untimed full-width oracle
and the compact profile switch. Revisions printed by the host reflect the
working directory, so use the build identities and settings below.

The table gives median paired ratios of run medians, with dislocated first
and balanced second. The per-second column is the median rate of the
candidate runs. Each run used 32 sizes, seed 901, 20 gwei, three warmups,
12 measured snapshots, fixed input reuse and blocking waits. At least 14
of the 16 runs in each row reported a busy host. Treat these results as
diagnostic. They exclude snapshot preparation, refer only to the
synthetic reverted quote workload and cannot predict live block throughput.

| Candidates | Time to answer vs prior GPU | Including full decode and host rank vs prior GPU | Million candidates/s | Time to answer vs serial CPU |
| ---: | ---: | ---: | ---: | ---: |
| 4,096 | 1.06× / 1.04× | 1.01× / 1.00× | 3.91 / 3.88 | 3.71× / 3.66× |
| 16,384 | 1.26× / 1.18× | 1.08× / 1.06× | 11.68 / 10.38 | 11.86× / 10.67× |
| 65,536 | 1.87× / 1.87× | 1.59× / 1.61× | 18.40 / 18.47 | 19.22× / 19.16× |

At 65,536, including every sample and the first encode in the total gave
1.89× / 1.84× to the answer. Submission consumed 27.8× / 28.0× less
calling-thread CPU time, while the device command took about 3% longer
with the added work. Isolating fusion against standalone GPU ranking gave
1.11× / 1.11×. Against host ranking in the same optimized build, fusion
gave 1.17× / 1.18× to the answer and roughly even full timings. The
10× goal against the prior GPU implementation remains open.

The [per-pair CSV](mev-m3-pairs.csv) stores nanoseconds. The `search_total`
columns sum the 12 measured times. Other time columns are medians. In
`m3main*`, build fingerprints (SHA-256 prefixes) are `19025e6b5e23b265` and
`4b92c2376ab4dc2d`. In `m3fuse65` and `m3rank65` both sides use the latter.
The `m3lane*` rows compare default lanes with the compact prototype using
16,384 lanes in the same binary. At 65,536 this improved device time by
1.25× / 1.24×. On the M4 Pro, six separate pairs gave 1.06× / 1.06× at
65,536 but 0.92× / 0.91× at 16,384. Keep these comparisons separate.

## Snapshot loading and the compact profile

`Engine.load` first checks that the engine is idle. After an error it
rebuilds both indexes. With a healthy engine, the account index can be
kept only when the count and every address in order still match. The
[loader](state.zig) replaces plain account payloads during this check.
A late mismatch discards those provisional writes and rebuilds from the
incoming snapshot. A successful match still replaces storage, code, fees
and program selection. This optimization is independent of transaction
input reuse and never skips EVM execution.

Each MEV sample reports `state_load_ns` separately from the historical
search timers. In the comparison CSV, `loaded_search_ns` is the median of
each snapshot's load plus time to a ranked answer. A blank value means
the older binary did not measure this phase. It excludes construction of
the synthetic reserves, the CPU reference and validation.

### Paired M3 Max measurements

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

At 65,536 candidates, all six pairs per scenario reached a ranked answer
faster. The paired speedups ranged from 1.73× to 2.40× for dislocated
markets and 1.77× to 2.57× for balanced markets. At 4,096 candidates,
two of six dislocated pairs were slower. To reproduce the search column,
group the CSV by `n` and `scenario`, divide `base_search_ns` by
`new_search_ns` within each row, take the median and round only once.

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

### Profile GPU execution and settlement

Use a separate diagnostic run to see which part of the GPU work dominates.

```sh
zig build gpu-evm-mev -Doptimize=ReleaseFast -- --markets 1024 --sizes 32 \
  --rounds 12 --warmup 3 --seed 901 --gas-gwei 20 --reuse-input 1 --blocking-wait 1 \
  --gpu-reduce 1 --compact-lanes 1 --profile 1
```

The engine uses a separate command buffer for execution. Each sample
reports `device_exec_ns` and `device_settle_ns`. Both must be positive
and their sum must equal `device_ns`. Standalone ranking has its own
`reduction_device_ns`. The host timer `execute_ns` includes submitting and
waiting for GPU work. The extra command changes scheduling, so
`--profile 1` rejects `--fuse-reduce 1`. The comparison tool refuses to
mix profiling settings even with `--allow-strategy-change`.

The [M3 Max diagnostic CSV](mev-profile-m3.csv) gives one row per scenario
and invocation. Six trials used all permutations of split timing, ordinary
standalone ranking and fused ranking. All 18 invocations reported a busy
host. The prototype used the GPU sources from `8934e451` with the profiling
option added (executable SHA-256 prefix `7e0230df520d0e17`). Each timing is
a run median in nanoseconds. Empty cells mean the phase was not measured
separately.

| Split command | Dislocated | Balanced |
| --- | ---: | ---: |
| GPU execution | 824 µs | 824 µs |
| GPU settlement | 493 µs | 474 µs |
| Standalone ranking | 47 µs | 37 µs |
| Execution share of execution plus settlement | 64.6% | 65.1% |

Numbers are medians of six run medians. Compute the share for each
snapshot before taking medians. This breakdown excludes loading and
host work. It applies to the profiled command sequence only.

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

The first row was 2.19× / 2.08× faster than the original GPU over the
whole sequence. The last row was 1.38× / 1.38× faster than the instrumented
fresh loader. Each loaded timer adds the load duration to the corresponding
search or full GPU duration for the **same** snapshot before aggregation.
The [comparison tool](mev_compare.py) uses `search_total_ns` for search
alone and reserves `total_ns` for the full GPU timer without loading.
Legacy runs without load instrumentation leave both loaded totals blank.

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
