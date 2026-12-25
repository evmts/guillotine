# PORT-4319: ask a block range "what if?" instead of replaying it

**Decision: EXPERIMENT.** Keep `bench/blocks/runners/revm` as it is; it is the right tool for ranking engines.
Try this next to it. Nothing in the repository depends on this directory.

## The user and the missing job

The shipped runner replays 100 blocks and checks status and gas per transaction. Its users are engine and
contract developers. Their next question is causal: if this fee, balance, input, contract or gas price had been
different, which transactions change, and what is the final state? Today that means editing the bundle and
replaying everything, and the answer omits logs, return data and state.

`whatif` records the range once, then answers each question by re-executing only the steps whose inputs the edit
reaches. It reports changed receipts (status, gas, logs, return data) and changed final cells.

## How it works

- The tape holds every account's and slot's ordered writes and readers. A query is an overlay on that immutable tape.
- Steps are visited in order, each at most once. One runs only if a value it read differs now. Its writes wake later
  readers only where they differ from history, up to the next recorded writer.
- Priority fees and withdrawals are stored as commutative credits, so transactions do not all depend on one another
  through the builder's balance. A step that really reads that balance still depends on it.
- Transactions that the edit makes invalid are skipped and reported as `Invalid`.

## Run it

```console
$ cd experiments/PORT-4319
$ cp ../../bench/blocks/runners/revm/Cargo.lock .        # same dependency versions as the runner
$ RUSTFLAGS="-C target-cpu=native" cargo build --release
$ cargo test --release
$ ./target/release/whatif gen --out mixed.json --seed 1           # or use the real bundle from bench/blocks/fetch.mjs
$ ./target/release/whatif gen --out hot.json --seed 2 --hot 90    # adverse: 90% of traffic on one pool
$ echo 'drop 3 7; gas cold_storage_cost 4200' | ./target/release/whatif query --bundle mixed.json
$ ./target/release/whatif bench --bundle mixed.json --count 30
$ python3 crosscheck.py target/release/whatif ../../bench/blocks/runners/revm/target/release/blocks-revm mixed.json /tmp
```

`whatif` without arguments prints the edit syntax.

## Measurements

Shared 4-core cloud VM, 29,600 synthetic transactions in 100 blocks per bundle, one run, noisy: full replays of the
same bundle took 1.65 to 2.4 s. "Checkpoint" is the best improvement of today's design: the stock serial replay
resumed from an ideal, free checkpoint at the first affected step. Times are medians in ms; "steps" is the median
number re-executed. There were 30 questions per row, 3 in the two rows marked *; the hot bundle had 3 in every row.

| Question | Mixed: what-if | steps | checkpoint | Hot: what-if | steps | checkpoint |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| token holder's balance | 0.17 | 2 | 1,316 | 0.37 | 1 | 372 |
| pool fee | 0.30 | 15 | 628 | 17 | 1,331 | 93 |
| account funds | 3.3 | 459 | 1,372 | 68 | 7,634 | 88 |
| drop a transaction | 6.0 | 539 | 1,510 | 67 | 5,777 | 160 |
| replace calldata | 2.3 | 154 | 1,637 | 219 | 19,375 | 385 |
| patch a token contract | 494 | 9,125 | 1,712 | 6.4 | 406 | 316 |
| patch the busiest token * | 812 | 15,845 | 1,796 | 490 | 28,962 | 374 |
| change a gas price * | 1,833 | 30,000 | 1,751 | 471 | 30,000 | 325 |
| *full replay* | *2,416* | | | *329* | | |

Recording cost 2.4 s (mixed) and 0.5 s (hot), about one full replay, plus loading.

**Where it loses.** When an edit reaches every transaction it is slower than a full replay (hot bundle: 1.4 to 1.5
times). Tails are long: the slowest `account funds` question took 308 ms on the mixed bundle.

**What the shipped runner cannot see.** `crosscheck.py` gives the unmodified runner the edited bundles. All 8
mismatch lists equal `whatif`'s status and gas changes. For a pool fee change the runner reports 0 differences,
while the logs or return data of 148 receipts (mixed) and 26,611 receipts (hot) changed.

## Correctness evidence

- `tests/exact.rs` compares every receipt and every final cell with a stock serial replay: 120 random edit sets,
  code and gas edits, builder balance, dropped transactions and invalidated nonce chains.
- Negative controls: removing the reader index, or the fee credits, makes that comparison fail; writing a value a
  slot already holds re-executes nothing.
- `bench` repeats the full comparison on the first few questions of each kind.

## Not established

- **Real blocks.** The pinned mainnet bundle needs an archive RPC, which was unreachable. The synthetic mix copies
  the mainnet transaction count and mean gas, not mainnet's real contention, code variety or call depth.
- Late-discovered prestate (`first_block`, `first_tx`) follows the runner's rule but only real bundles exercise it.
- The oracle and the candidate both use revm, so this proves the incremental algorithm, not revm.
- Memory use, startup from a saved tape, and creating an account over existing storage (reported as an error).

## Threshold

Run `bench --count 200 --checks 25` on the pinned bundle; its question generator needs that bundle's token and pool
addresses first. Adopt only if every checked answer equals the full replay and, for balance, pool state, funds,
drop and calldata questions, the median is at least 10 times faster than the checkpoint replay and under 50 ms.
Reject on any unequal answer, or if the median such question re-executes over 20% of the transactions.
