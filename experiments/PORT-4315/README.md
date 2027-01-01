# PORT-4315: a state ledger for the ethrex block replay

**Decision: EXPERIMENT.** Keep `bench/blocks/runners/ethrex` for the leaderboard. Try the ledger as a
separate checking tool, and adopt or drop it on the thresholds below.

## Who needs it, and what they cannot do today

The user is an EVM engineer who runs or reads the 100-block replay to decide whether an engine is
correct and how fast it is. The runner answers with one time and "N/N exact receipts". That check
covers status and gas only, and the replay stops at the first difference. So the user cannot learn:

- whether the state is right. A wrong stored value that costs the right gas passes;
- which transactions caused a difference, when later ones inherit it;
- what one transaction did, without replaying everything before it.

## Three designs

| | Today | Best on the current design | This prototype |
| :--- | :--- | :--- | :--- |
| Method | one database, serial, compare receipts | same, plus LEVM's per-transaction state difference | every value kept with the step that wrote it |
| Wrong state, right gas | not seen | first one found; later steps that inherit it are flagged too | each wrong step, and only those |
| Reach transaction *n* | replay 0..*n* | replay 0..*n* | run *n* alone |
| Threads | 1 | 1 | all cores, even if every transaction depends on the last |

A **ledger** lists what each step (opening system calls, a transaction, closing system calls) wrote.
Any engine can emit one; `oracle/` does it for revm. The verifier indexes the claimed writes by step,
runs every step on LEVM against the claimed state before it, and compares results. Steps do not wait
for each other. If all match, induction over the serial order gives the serial result. If not, each
mismatch is a step the engine got wrong from its own claimed input, not an inherited error.

## Run

From the repository root (Linux, Rust, network for the pinned crates):

```console
$ bash experiments/PORT-4315/demo.sh
$ cargo test --release --manifest-path experiments/PORT-4315/Cargo.toml
$ bash experiments/PORT-4315/baseline.sh && bash experiments/PORT-4315/bench.sh
```

With a bundle from `bench/blocks/fetch.mjs`, run `ethrex-ledger resolve fetched.json bundle.json`
first. It removes values that the window itself produced.

`baseline.sh` exists because the ethrex runner does not compile on base commit `b3ceefa7`: `replay::run`
passes `prepare` three arguments and the runner's takes one (E0593). The script builds a copy with
that one call adapted.

## Results

Synthetic bundles, 4 shared x86-64 cores, 5 timed rounds after 1 warmup, medians in ms.

| | mixed, 10,000 tx | hot, 10,000 tx | tiny, 20,000 tx |
| :--- | ---: | ---: | ---: |
| existing runner, serial, receipts only | 1270.9 | 65.3 | 31.2 |
| serial with per-transaction state comparison | 1333.3 | 81.9 | 51.3 |
| ledger verify, 1 thread | 1279.6 | 89.1 | 77.7 |
| ledger verify, 2 threads | 687.8 | 55.3 | 45.9 |
| ledger verify, 4 threads | 390.2 | 28.5 | 22.1 |
| build the ledger index (once per ledger, not in the rows above) | 9.1 | 9.0 | 10.5 |
| one transaction, replaying its prefix | 909.7 | 30.5 | 19.4 |
| one transaction, alone | 0.013 | 0.008 | 0.002 |

- *mixed* is transfers, tokens, swaps, compute, creations and failures; compute loops dominate its gas.
  *hot* sends every transaction to one pool or to a contract that reads the fee recipient's balance.
  *tiny* is plain transfers, the worst case for overhead: 1 thread is 2.5 times slower than the runner.
- "Alone" excludes loading the bundle and ledger, which dominates: the whole `tx` command takes about 0.12 s
  on *mixed*.
- revm's ledgers matched LEVM on all 40,600 steps: status, gas, and every account and slot written.
- Negative control on *hot*: an engine with three flipped storage bits still had 10,000 of 10,000 exact
  receipts. The serial comparison flagged 677 steps. The ledger flagged exactly the three.
  With 100 faults, one per block, it reported 100 wrong steps.

## Limits

- No mainnet bundle was available, so nothing here is a mainnet number. The contracts and the four
  system contracts in the generator are small originals, not the deployed ones. EIP-7702
  transactions are implemented but not exercised.
- A ledger must first be recorded, in serial. The speedup is for checking a ledger, never for a first
  run, so ledger times must not appear on the leaderboard.
- A step is wrong or right relative to LEVM. If LEVM and the other engine share a bug, it passes.
- Logs and returned bytes are not compared.

## Thresholds

On the pinned 26,498,000 to 26,498,099 bundle, adopt it as a checking tool only if all hold, and drop
it if any fails:

1. ledgers from ethrex and revm verify with 0 wrong steps across all 29,560 transactions;
2. verify on 8 whole cores, index build included, takes at most a third of the serial runner's time;
3. 100 injected single-slot faults with unchanged gas give exactly those 100 steps.
