# PORT-4352: what does the first call cost?

Side-by-side experiment for `bench/rust-suite/crates/bench-uncached`. It changes no production file.

**Decision: STAY** with the uncached table, and do not replace it with this tool. The thresholds were
fixed before any timing. Neither run met the bar for EXPERIMENT, and the bar for SWITCH was never close.

## What "uncached" means today

- It means the Keccak memo cache is off. It does not mean that code analysis is repeated.
- Six of the seven rows are warm. Preparation or an untimed preflight call has already analysed the code.
- `guillotine-t0-fast-nocache` is the exception. It rebuilds the VM for each sample, so it is a
  first-call row. It is also the production default (adaptive tiering), listed as an ablation.
- A reader who picks an engine from this table picks for contracts that are called many times.

## The alternative

`runner` times each engine on a contract the process has never seen, then on the same contract again,
up to 64 calls. An unreachable 33-byte salt after the code makes it new without changing what it does.
`model` turns those curves into a pick for a call count, or for a CSV of your own contracts.

## Result (measured in one session on a shared, unpinned 4-core VM)

A cell is one fixture at 1, 2, 4, 8, 16, 32 or 64 calls. Extra time is relative to the best engine in
that cell. Picks come from one run and are scored on an independent one.

| Gate, fixed in advance | run1, 11 trials, noisy | run2, 31 trials, quieter |
|---|---|---|
| P: table pick costs >= 20 % extra in >= 25 % of cells with n <= 8 | 45.7 %, met | 21.7 %, **not met** |
| C1: curve pick, median <= 5 % and p95 <= 15 % extra | 0.0 % / 36.6 %, **not met** | 0.0 % / 0.8 %, met |
| C2: first-call cost predicted from code, median error <= 20 % | 57 to 98 %, **not met** | 25 to 92 %, **not met** |
| C3: mixed stream, pick <= 10 % extra, its time within 25 % | **not met** | met on 3 of 3 streams |

SWITCH needs all four. EXPERIMENT needs P and C1 in the same run. No P means STAY.

Read C3 with care. The default engine was the best pick in all three run2 streams, so "always use the
default" scores the same as the model. The gas term of the model was also corrected between the runs.

What held in both runs:

- For a single call, the table's pick costs at least 20 % extra on 65 % (run1) and 43 % (run2) of
  fixtures. The worst case is `mstore`, 37 KB of code, at 560 % and 535 %.
- The table shows the default engine 1.59x and 1.56x slower than eager Tier 1. Warm, the two are
  within 7 % of each other. The gap in the table is mostly first-call cost.
- On 120 new contracts with 215 calls, eager Tier 1 takes 12x as long as the default.

## Reopen this when

Two independent runs of 31 or more trials on a pinned, idle machine both meet P and C1. That makes it
an EXPERIMENT: add a first-call column beside the warm median. If both also meet C2 and C3, and the
model beats "always use the default" by 10 % or more on a mixed stream, it is a SWITCH.

## Run it

Needs Zig 0.17.1, a Rust toolchain that can build `bench-uncached`, and the suite's `fixtures/`.
From the repository root:

```sh
export EVM2_DISPATCH_BACKEND=tco RUSTFLAGS="-C target-cpu=native" RUSTC_BOOTSTRAP=1
X=experiments/PORT-4352; OUT=$(mktemp -d); LIB=$OUT/lib/libport4352_first_seen.so
# add --system "$PWD/zig-pkg" to build offline from already fetched packages
(cd $X/bridge && zig build -Doptimize=ReleaseFast -Dcpu=native --prefix $OUT)
cp bench/rust-suite/crates/bench-uncached/Cargo.lock $X/runner/
(cd $X/runner && cargo build --release)
RUN=$X/runner/target/release/port4352-first-seen; M="python3 $X/model/breakeven.py"
for f in sweep field; do python3 $X/model/cases.py $f $OUT/$f; done
python3 $X/model/cases.py plan $OUT/tail.json --cases $OUT/field --count 120 --top 40 --seed 4

ALL=bench/rust-suite/fixtures,$OUT/sweep
$RUN curve --cases $ALL --lib $LIB --trials 31 --calls 64 --seed 31 --out $OUT/fit.jsonl
$RUN curve --cases $ALL --lib $LIB --trials 31 --calls 64 --seed 32 --out $OUT/truth.jsonl
$RUN curve --cases $OUT/field --lib $LIB --trials 1 --calls 3 --out $OUT/field-gas.jsonl
$RUN stream --cases $OUT/field --plan $OUT/tail.json --lib $LIB --trials 31 --seed 41 --out $OUT/tail.jsonl

cat $OUT/fit.jsonl $OUT/field-gas.jsonl > $OUT/gas.jsonl
$M features --cases $ALL,$OUT/field --gas-from $OUT/gas.jsonl --out $OUT/features.json
$M fit --curve $OUT/fit.jsonl --features $OUT/features.json --only sweep,nojump,work --out $OUT/model.json
$M advise --model $OUT/model.json --profile $X/model/example-profile.csv
```

To score against the original, build it as its README says, write its report to `$OUT/suite.json`, then:

```sh
$M compare --suite $OUT/suite.json --fit $OUT/fit.jsonl --truth $OUT/truth.jsonl --features $OUT/features.json
$M stream --suite $OUT/suite.json --model $OUT/model.json --plan $OUT/tail.json \
  --features $OUT/features.json --measured $OUT/tail.jsonl
```

At b3ceefa the original stops in preflight with `gsuite_exec returned -1`. The transaction check rejects
a type-0 transaction that sets EIP-1559 fee caps, and `bench/rust-suite/guillotine_bridge.zig` always sets
them. The original's numbers above were taken with its `.max_fee_per_gas` and `.max_priority_fee_per_gas`
lines removed. That file is shared by the whole suite, so the fix is reported here, not included.

Tests:

```sh
python3 experiments/PORT-4352/model/test_cases.py
python3 experiments/PORT-4352/model/test_breakeven.py
(cd experiments/PORT-4352/runner && cargo test --release)
```

## Limits

- One machine, one session. run1 and run2 differ enough to flip two gates.
- "First seen" is new code in a warm process. It is not process start-up or a cold disk.
- For the Rust engines, building the padded code object is timed. Guillotine's code copy is not.
- Guillotine's untimed reset copies the code right before each timed call, so its code is already in CPU
  cache. The Rust engines do not get that in the streams. This favours Guillotine against them by an
  unmeasured amount. It does not affect the default against eager Tier 1.
- Storage and accounts are in memory, so cold state reads cost nothing here.
