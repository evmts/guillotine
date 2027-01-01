# Block-subset pilot: does a selected block set beat a random one?

**Result: KILL.** The selected set costs 12.3% of the full set's VM time and catches 6 of 8 held-out
slowdowns. Random block sets of the same cost catch a median of 8 of 8. Keep the full runs; do not adopt
a hand-picked or optimized subset on this evidence.

Guillotine source: `b3ceefa75f953820689e2cd2aa8bbbe917d2c387`. All data: `cells.json`, `results.json`.

| Check | Required | Measured |
| --- | --- | --- |
| Cost of the selected set | at most 25% | 12.3% (5 blocks) |
| Held-out slowdowns caught | at least 7 of 8 | 6 of 8 (missed `sstore`, `memory`) |
| Lead over the random median | at least 2 | -2 (random median 8) |
| Random sets that do at least as well | | 99.3% of 1,000 |
| A/A control cells that fire | | 0 of 100 |

The verdict is also KILL with only real blocks, with 0.5% and 2% cell thresholds, with the two timing
sessions swapped, and under the aggregate rule. Over 200 other train/hold-out splits: 0 GO, 27 NO-GO,
173 KILL.

## Why random wins

A slowdown worth 2% of the corpus usually shows in many blocks (median about 30 of 100), so any few
blocks find it. Held-out catches of random sets by budget:

| Budget (% of VM time) | 0.5 | 1 | 2 | 5 | 10 | 25 |
| --- | --- | --- | --- | --- | --- | --- |
| Random median, of 8 | 4 | 5 | 6 | 7 | 8 | 8 |

From a 5% budget up, a lead of 2 would need more than 8 catches, so no selector can reach GO there.
The pre-registered selector was also weak: only two generated blocks detect the `addmod_mulmod` slowdown,
and one of them is most of the selected cost.

Exploratory, chosen after seeing the data: taking the blocks that fire most often on the training
slowdowns catches 7 of 8 at a 1% budget (random median 5). It does not hold up: over 200 other splits it
meets the GO rule in 61. It would need new slowdowns and a new design to count.

## Method

- **Corpus, 100 blocks, 284 ms of VM time.** 86 real mainnet blocks with pre-state from
  `risechain/pevm` (84 from `e94b0e3d`, 2 from its history at `d7b16201`), Frontier to Cancun, and 14
  generated blocks that loop over contracts from Guillotine's `scripts/bench-gen.py --seed 2026`.
- **Correctness.** Contract code is re-hashed on load. All 86 real blocks reproduce their header's
  `gasUsed`. The generated blocks have no outside reference; their gas is pinned to this run.
- **20 slowdowns.** A busy-wait at the start of one handler family (18) or of precompile calls (2), sized
  so each slows the whole corpus by about 2%. Baseline and slowed runs use the same binary.
- **Timing.** 21 repetitions, 22 arms in random order (baseline, A/A control, 20 slowdowns), thread CPU
  time, warm dispatch cache, pre-state rebuilt untimed before each replay. Two sessions.
- **Detection.** A block fires when its median paired change is at least 1% and above 4 standard errors.
  A set catches a slowdown when any of its blocks fires.
- **No leakage.** `design.json` fixed the split, rules and thresholds before the scoring runs. Selection
  reads only the 12 training columns of session A; scoring uses the 8 held-out columns of session B.

## Limits

- This is not the repository's pinned window (26,498,000 to 26,498,099). Its bundle needs an archive RPC
  with `debug_traceBlockByNumber`, which was not reachable. Those blocks are contiguous and all Osaka, so
  they should differ less from each other than these do; that is an expectation, not a measurement.
- Interpreter Tier 1 only. Tier 0, the JIT, Block-STM and cold caches were not measured.
- Every slowdown is a fixed delay per event. Cache, code-layout and branch-prediction regressions are not
  modelled. To reach 2%, the rare `transient` class (28 events) needs an unrealistically long delay.
- One shared 4-vCPU cloud VM. Between sessions, 254 of 2,000 cells changed state.
- The second kill rule (two of the first eight weekly full runs find a missed regression) needs eight
  weeks of runs and was not evaluated. The first kill rule already applies.

## Reproduce

Re-score the committed cells (numpy and scipy, about 40 s):

    python3 subset.py analyze --design design.json --cells cells.json --out results.json
    python3 -m unittest test_subset
    zig test harness/slowdown.zig

Measure again. `SRC` is a Guillotine checkout at the pinned commit, Zig is 0.17.1, and `corpus.py` needs
pycryptodome. `OLD/<number>/` holds `block.json` and `state_for_execution.json` of blocks 1149999 and
2463002 from the pevm history commit.

    python3 SRC/scripts/bench-gen.py --seed 2026 --count 14 --steps 128 --out gen.json
    python3 harness/corpus.py --pevm PEVM/data/ethereum --old OLD --generated gen.json \
        --pins generated-gas.json --design design.json --out bundles
    python3 harness/instrument.py SRC work harness
    (cd work && cargo update --workspace --offline && zig build subset-replay-build -Doptimize=ReleaseFast)
    python3 harness/run.py check --bin work/zig-out/bin --bundles bundles --out checked
    python3 harness/run.py time --design design.json --bin work/zig-out/bin --bundles bundles \
        --delays delays.json --seed 101 --out A      # session B: --seed 202 --out B
    python3 subset.py cells --design design.json --out cells.json --a A/*.jsonl --b B/*.jsonl

`instrument.py` edits only its copy. It leaves out `lib/foundry-compilers`, whose build script downloads a
solc list; `lib/foundry.zig` already supports building without it. `cargo update --offline` needs a warm
cargo cache, so run `cargo fetch` in the checkout first on a new machine.
