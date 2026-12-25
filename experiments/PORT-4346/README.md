# PORT-4346: can a developer trust "engine B is faster"?

**Decision: EXPERIMENT.** Keep `bench/compare/runners/rust-evm2` in production. Do not read its sub-10%
differences as results. The prototype here gave no wrong verdict in 100 trials after one fix, and it
separated a true 3% difference in every one of 50 trials. It has not run against Guillotine or on the
project's own benchmark host, so there is no case for a switch yet.

## The job

`rust-evm2` is a private benchmark process. Its users are developers who read `bench/compare` to choose an
EVM or to check whether a change made one faster. They need a true answer for *their* contract on *their*
machine. Today they get two medians from two processes that ran one after the other, with no error bound.
`run.mjs` stops at 150 samples, so for a 1 µs call the whole measurement lasts about 0.15 ms.

## Three designs

| | Today | Best on the current stack | Different approach |
| --- | --- | --- | --- |
| Command | `run.mjs` settings | `duel.py --kind runner` | `duel.py --kind lane` |
| Engine process | one run each, A then B | unmodified runner, new processes in ABBA order | both engines alive, 0.5 ms blocks in ABBA order, restarted each generation |
| Answer | two medians | verdict with an interval, or "inconclusive" | the same |
| Clock | wall | wall | thread CPU time, so preemption is not counted |
| Memory layout | fixed by the command line | fixed by the command line | random in every process |
| Engines | all | all that print the runner JSON | needs a small lane per engine; evm2 and revm exist |

Both new designs refuse to time engines that disagree on status, gas or output.

## Results

Intel Xeon 2.1 GHz, 4-core shared VM, rustc 1.100.1, evm2 `1f79389deb30`, both processes on one core. A and B are
the same engine, so the right answer is known. "Handicap" makes B exactly 3% slower. Margin 1%, 6 s budget,
workloads `counter`, `uniswap_v2_pair`, `weth`, `usdt`, `usdc_proxy`. "Busy" adds a bursty process on the same core.

| Condition | Truth | Method | Right | Wrong | No claim | Median error | Worst error | Median time |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Quiet | equal | today | 25/125 | **100** | 0 | 5.51% | 101.88% | 0.01 s |
| | | improved | 1/25 | 0 | 24 | 0.41% | 2.19% | 6.04 s |
| | | duel | 2/25 | 0 | 23 | 0.29% | 0.99% | 6.01 s |
| Quiet | 3% slower | today | 83/125 | **42** | 0 | 27.88% | 156.22% | 0.01 s |
| | | improved | 7/25 | 0 | 18 | 0.35% | 2.25% | 6.01 s |
| | | duel | **25/25** | 0 | 0 | 0.47% | 2.57% | 1.89 s |
| Busy | equal | today | 35/125 | **90** | 0 | 2.60% | 73.07% | 0.01 s |
| | | improved | 5/25 | 0 | 20 | 0.16% | 0.57% | 6.02 s |
| | | duel | 4/25 | 0 | 21 | 0.22% | 0.74% | 6.01 s |
| Busy | 3% slower | today | 89/125 | **36** | 0 | 3.62% | 74.04% | 0.01 s |
| | | improved | 18/25 | 0 | 7 | 0.17% | 1.39% | 3.42 s |
| | | duel | **25/25** | 0 | 0 | 0.31% | 1.90% | 2.37 s |

Today's runner makes no claim itself. "Right" and "wrong" apply the 1% margin to its two medians.

**All 45 workloads.** Today's method, comparing evm2 with itself, was off by more than 1% on 33 of 45 (median
7.5%, worst 81.5%). The duel compared evm2 with revm and found revm slower on 38 of 45, usually in 0.2 to 0.3 s. It
made no claim on seven. Three were too close (`precompile_ecrecover`, `precompile_sha256`, `loop_create2_deploy`).
Four finished at most two generations in the 4 s budget: `snailtracer`, `burntpix` and `onchain_lm_v2` take 33 ms or more
per call, and in `precompile_kzg` the revm process needs about 3 s to start. The revm lane reuses its database between calls, unlike `rust-revm`,
so do not compare these ratios with the published ones.

## The candidate failed first

The first version called the same evm2 binary 2.1% to 4.3% faster than itself on `weth` in 12 of 12 trials, and
missed the 3% handicap there in all 12. B's command line was longer, by `--handicap-permille 0`. That moved the heap,
identically in every process, so repetition only narrowed the interval around a wrong value.

| `weth`, same binary, 100 generations | Fixed layout | Random layout |
| --- | ---: | ---: |
| B has the longer command | -2.73% (-3.31 to -2.23) | -0.14% (-1.17 to +0.99) |
| A has the longer command | +2.49% (+1.32 to +3.43) | -0.33% (-0.99 to +0.43) |

Each lane now leaks random heap blocks and starts at a random stack depth. The unmodified runner has the same
fault: writing the `usdt` workload path with extra `./` made it 1.80% faster (interval 1.63 to 2.03, 150 rounds), and
0.04% with equal paths. `--kind runner` cannot correct this. Give both commands the same length.

In that first session `--kind runner` detected the 3% handicap in 36 of 36 trials. In the session tabulated above it
detected 25 of 50, when today's runner was also noisier. The duel's lead over it therefore depends on how steady the
machine is.

## Try it

```sh
bash experiments/PORT-4346/build.sh /tmp/lanes   # needs rustc 1.100 or later
python3 experiments/PORT-4346/duel.py --a /tmp/lanes/lane-evm2 --b /tmp/lanes/lane-revm \
  --workload bench/compare/workloads/uniswap_v3_pool.json --core 2
# Your own contract: runtime bytecode as hex
echo 602a60005260206000f3 > /tmp/code.hex
python3 experiments/PORT-4346/duel.py --a /tmp/lanes/lane-evm2 --b /tmp/lanes/lane-revm --code /tmp/code.hex
# Existing runners, unmodified
python3 experiments/PORT-4346/duel.py --kind runner --a "bench/compare/bin/compare-evm2-stable --engine evm2" \
  --b "bench/compare/bin/compare-revm --engine revm" --workload bench/compare/workloads/weth.json

LANES=/tmp/lanes python3 -m unittest experiments/PORT-4346/test_duel.py
python3 experiments/PORT-4346/bench.py --runner bench/compare/bin/compare-evm2-stable --lane /tmp/lanes/lane-evm2 \
  --core 2 --reps 5 --out /tmp/trials.jsonl && python3 experiments/PORT-4346/bench.py --report /tmp/trials.jsonl
```

## What would change the decision

Run `bench.py` on the pinned EPYC host with a Guillotine lane, 50 trials per method for each truth.

- **SWITCH** if the duel makes at most 5% wrong claims, detects a 3% difference in at least 90% of trials within 5 s,
  and `--kind runner` detects at least 10 points fewer.
- **STAY**, and use `--kind runner` alone, if the two are within 10 points.
- **Drop the duel** if any workload again gives the same wrong verdict in most of its A/A trials.

## Not covered

Cold starts, the JIT, Guillotine, macOS and ARM were not measured. A lane checks status and gas on every timed call,
but output once per block; today's runner checks output on every sample. A 6 s budget rarely proves two engines equal
within 1%. The interval assumes generations are independent.
