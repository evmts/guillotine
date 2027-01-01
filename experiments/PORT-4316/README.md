# PORT-4316: transaction capsules

An experiment next to `bench/blocks/runners/evm2`. It changes nothing outside this directory.

## The job

Someone who works on an EVM, or chooses one, wants to know: *does this engine still do exactly what the chain did, and if not, which transactions are wrong and why?* The block runner answers a narrower question. It replays the whole range in order and compares status and gas, so:

- a bug that writes a wrong value at the same gas cost passes as "exact receipts";
- it stops at the first mismatch, and going on would not help, because later transactions then read wrong state;
- looking at one transaction means replaying everything before it;
- one thread does all the work.

## The idea

`txcapsule record` replays a bundle once and writes one *capsule* per state transition: its inputs, every value it read, every value it wrote, its receipt, and the opcodes it ran. A capsule executes without any other state. `txcapsule verify` runs capsules in any order on any number of threads and compares status, gas, logs and every state write.

Order can be dropped because of the link pass. It checks that every read equals the latest earlier write of that key. If the links hold and each capsule reproduces its writes from its reads, then by induction an in-order replay gives the same results.

What that allows:

- **State-exact verdicts.** Same-gas bugs are found and named down to the storage slot.
- **All root causes in one run.** A wrong capsule does not disturb the others.
- **One transaction as a file** of under a kilobyte here, to attach to a bug report.
- **Only the affected transactions.** `--affected-by MULMOD` runs the capsules that executed `MULMOD`.
- **A second opinion on state.** `--engine revm` checks the same capsules with revm.

## Run it

From the repository root, with Rust 1.100.1 and Node 22:

```console
$ cp bench/blocks/runners/evm2/Cargo.lock experiments/PORT-4316/
$ export RUSTFLAGS="-C target-cpu=native" EVM2_DISPATCH_BACKEND=packed
$ cargo build --release --locked --manifest-path bench/blocks/runners/evm2/Cargo.toml
$ cargo build --release --manifest-path experiments/PORT-4316/Cargo.toml
$ cargo test --release --manifest-path experiments/PORT-4316/Cargo.toml
$ node experiments/PORT-4316/check.mjs --work /tmp/capsules --rounds 7 \
    --baseline bench/blocks/runners/evm2/target/release/blocks-evm2 \
    --candidate experiments/PORT-4316/target/release/txcapsule
```

`check.mjs` runs the correctness checks and negative controls, then the timings. `--mix hot --blocks 40` and `--mix compute --blocks 20 --txs 100` are the adverse cases. The copied lock file keeps the evm2 dependency versions; Cargo adds revm to it.

With a real bundle from `bench/blocks/fetch.mjs`, leave out `--seal`; recording then fails unless every receipt matches the chain:

```console
$ txcapsule record --bundle .cache/mainnet-blocks/26498000-26498099.json --out blocks.txc
$ txcapsule verify blocks.txc --threads 4
$ txcapsule verify blocks.txc --threads 4 --engine revm
$ txcapsule extract blocks.txc --tx 26498042:17 --out bug.txc
```

## Results

Synthetic bundles on a shared 4-CPU 2.3 GHz Xeon VM. Times are medians for the whole process, file to verdict. No real mainnet bundle was available, so mainnet behaviour is **not measured**.

| Median ms | mainnet-like mix, 25,000 txs, 1.91 Ggas | one hot contract, 10,000 txs | long loops, 2,000 txs |
| :-- | --: | --: | --: |
| Current runner (status and gas) | 1720.6 | 67.1 | 860.8 |
| Capsules replayed in order, 1 thread | 966.9 | 93.5 | 471.9 |
| Capsules, 1 thread | 888.7 | 98.4 | 442.2 |
| Capsules, 2 threads | 529.1 | 51.6 | 297.5 |
| Capsules, 4 threads | 285.5 | 37.7 | 166.6 |
| One transaction | 17.3 | 12.6 | 7.7 |
| Recording, once | 2922 | 198 | 1585 |

How to read this:

- The current runner's time includes parsing JSON and a discovery replay. Its own replay clock showed about 850 ms for the first mix. One capsule thread is therefore *not* a faster engine. The gain is the skipped discovery (about 1.9x) times the threads (about 3.1x on 4).
- Recording costs more than one run of the current runner. On 4 threads it pays for itself on the third check of the same range.
- When transactions are tiny and all touch one contract, a single capsule thread is slower than the current runner (0.68x).
- "Replayed in order" is the best version of today's design: it also compares state and continues after a mismatch.

With `MULMOD` and `ADDMOD` swapped in all contracts, the current runner reports 25,000 of 25,000 exact receipts and exits 0. The capsules report 2,987 divergent transactions, which is every one that runs `MULMOD`. With `LT` and `GT` swapped, 13,500 capsules diverge on their own, while the in-order replay blames 24,997. Nine opcode swaps on three mixes gave the same divergences with and without `--affected-by`.

## Limits

- Capsules are as right as the engine that recorded them. Receipts tie them to the chain; state writes are confirmed only by a second engine, not by a state root.
- `--affected-by` covers changes to opcodes and precompiles. A change to transaction validation, intrinsic gas, refunds or call handling needs a full run.
- `--fault` rewrites contract bytecode. It does not reach init code in transaction data.
- `--engine revm` does not compare the gas of system calls, which the two engines count differently.
- The synthetic mix has no EIP-7702 transactions, and its system contracts are stand-ins.
- Capsule timings are not leaderboard numbers: each capsule starts with cold state caches.
- Linux and macOS only (positioned file reads). Only Linux was run.

## Decision: EXPERIMENT

Keep `bench/blocks` as it is for throughput rankings. Use capsules for checking correctness if this holds on the pinned range `26498000`–`26498099`:

1. recording matches all 29,560 receipts, and evm2 and revm both reproduce every capsule;
2. 4 threads reach the verdict in at most a third of the current runner's time;
3. the capsule file is at most 1.5 times the size of the bundle;
4. `--affected-by` misses no divergence.

Drop the idea if 1 or 4 fails for a reason in the design, or if 4 threads are less than twice as fast.
