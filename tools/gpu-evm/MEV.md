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

The product of markets, two directions and sizes must fit in 65,536 candidates.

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
