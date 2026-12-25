# PORT-4318: geth as a referee, one transaction at a time

An experiment beside `bench/blocks/runners/geth`. It changes nothing there.

## The unmet job

Someone who changes an EVM engine asks: *did I break anything, where, and what exactly?*
The current runner replays blocks in order and compares each receipt's status and gas. So:

- a wrong value written at the right gas cost passes as an exact receipt;
- the first mismatch ends the run, with a gas number and no cause;
- looking at transaction N means replaying everything before it.

## The idea

geth runs the blocks once and seals each step into a **capsule**: the exact accounts, slots and
block hashes the step reads, and everything it does (status, gas, return data, logs, account and
storage changes). A step is a transaction, or the system calls before or after a block's transactions.

```
bundle ──record (geth, once)──▶ archive ──verify──▶ every wrong step, field by field
                                   │   any engine, any subset, any order, all cores
                                   └─audit (no EVM)─▶ the capsules form one chain
```

A capsule never sees the engine's earlier results, so one bug cannot hide another or cause false
alarms later. `audit` checks that each capsule reads what the ones before it wrote, which makes
checking capsules separately as strong as checking the sequence.

## Demo

Run from the repository root, with `CAPS=experiments/PORT-4318`. No RPC is needed.

```console
$ (cd $CAPS && CGO_ENABLED=0 go build -mod=readonly -o /tmp/capsules .)
$ /tmp/capsules gen --out /tmp/mixed.json              # or a bundle from bench/blocks/fetch.mjs
$ /tmp/capsules record --bundle /tmp/mixed.json --out /tmp/mixed.caps
$ /tmp/capsules audit --archive /tmp/mixed.caps
$ /tmp/capsules verify --archive /tmp/mixed.caps --engine gevm
$ /tmp/capsules verify --archive /tmp/mixed.caps --fault SAR=SHR --limit 1
26600000:5
  storage  0x26E4b3594bbF2c3432f35618C753fF4F183E83B0[0x00…03]
    geth:      0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffffeebc7c6
    candidate: 0x1ffffffffffffffffffffffffffffffffffffffffffffffffffffffffeebc7c6
geth capsules: 20200 of 20200 steps checked, 1897 divergent (0 visible in status or gas), …
$ /tmp/capsules explain --archive /tmp/mixed.caps --step 26600000:5 --fault SAR=SHR
instruction 61 of 198: SAR at pc 97 depth 1
  geth then has:      pc 98 gas 944140 top 0xffff…ebc7c6
  candidate then has: pc 98 gas 944140 top 0x1fff…ebc7c6
```

`--opcode SAR` checks only the capsules that execute `SAR`. `verify` exits 0 when the engine agrees,
1 when it diverges and 2 on any other error.

`CGO_ENABLED=0` is required: geth and gevm each link their own C copy of secp256k1, and the two do
not link together. The current runners avoid this by being separate binaries.

## Results

Shared 4-core Intel Xeon 2.30 GHz container, one run on 2026-12-25, medians of 5 replays after a
warmup. Other jobs were on the machine, so treat differences under about 15% as noise. "Today" is the
unmodified runner of commit `b3ceefa7`. Load time is excluded for all.

**Time to check every step**

| Design | Compares | mixed, geth | mixed, gevm | hot, geth | hot, gevm |
| --- | --- | ---: | ---: | ---: | ---: |
| Today, serial | status, gas | 743 ms | 340 ms | 205 ms | 57 ms |
| Today plus full effects, serial | everything | 970 ms | 475 ms | 372 ms | 143 ms |
| Capsules, 1 worker | everything | 943 ms | 472 ms | 369 ms | 167 ms |
| Capsules, 2 workers | everything | 541 ms | 274 ms | 218 ms | 77 ms |
| Capsules, 4 workers | everything | 460 ms | 152 ms | 133 ms | 49 ms |

*mixed*: 100 blocks, 20,000 transactions. *hot*, the adverse case: 10,000 transactions that all swap
in one pool, so each depends on the last and a parallel replay of the chain gains nothing. On one core
capsules cost more than today's check (1.3 to 2.9 times as much time).

**Time for one question** (whole process, mixed, geth, median of 7)

| Question | Today | Capsules |
| --- | ---: | ---: |
| Is the last transaction right? | 1,384 ms | 23 ms |
| Is every transaction that runs `CREATE2` right? (394 steps) | 1,384 ms | 32 ms |
| Is every transaction that runs `SAR` right? (4,260 steps) | 1,384 ms | 246 ms |

Capsules need one recording per bundle first: 2.5 s and 33 MiB for mixed.

**18 wrong opcode handlers** (one opcode replaced by another of equal cost, mixed, geth)

| | Today | Today plus full effects | Capsules |
| --- | ---: | ---: | ---: |
| Faults noticed | 9 | 17 | 17 |
| Keeps going after a mismatch | no | yes | yes |
| `SLT`→`LT`: steps reported | 1 | 19,881 | 1,897 |
| `BASEFEE`→`GASPRICE`: steps reported | 1 | 19,853 | 555 |
| `TIMESTAMP`→`NUMBER`: steps reported | 0 | 249 | 655 |

The serial design reports thousands of later steps that are only wrong because an earlier one was, and
misses 406 `TIMESTAMP` steps because the engine writes the same wrong value again. The fault nobody
notices, `ORIGIN`→`CALLER`, never changes a result in this workload. For every fault, `--opcode` found
the same steps as a full check.

Reproduce with the current runners built as `bench/blocks/README.md` describes:

```console
$ (cd $CAPS && CGO_ENABLED=0 go test -mod=readonly .)
$ python3 $CAPS/bench.py /tmp/capsules \
    bench/blocks/runners/geth/target/blocks-geth bench/blocks/runners/geth/target/blocks-gevm /tmp/port-4318
```

## Limits

- **Synthetic workload.** The pinned mainnet bundle needs an archive RPC and was not available. The
  bundle here has the same schema, 17 hand-written contracts and 1.09 Ggas in 20,000 transactions.
  Fault counts depend on what those contracts do; they are not rates for mainnet.
- **Guillotine is not connected.** Its adapter needs Zig, which was not available. gevm, an
  independent engine, is. An adapter reads the RLP archive described in `capsule.go`.
- **It is not a speed ranking.** Capsules start with cold engine state, so the current runner stays
  the right tool for warm replay timing.
- `explain` compares geth with a faulty copy of geth. It does not read another engine's trace yet.
- Faults rewrite opcodes in stored code. Code embedded as data in a factory is not rewritten.
- geth itself is trusted. A bug in geth would be recorded as correct unless a receipt exposes it.
- Osaka with BPO2 only, like the current runner.

## Decision: EXPERIMENT

| Design | Verdict |
| --- | --- |
| Current runner | **Stay** for warm throughput. It cannot answer the job above. |
| Current runner plus full effects (`verify --chain`) | Rejected: it notices the same faults, but it is serial, a bug spreads into later steps, and repeated wrong writes can hide each other. |
| Capsules | **Experiment.** The only one that shows exactly which steps are wrong, on all cores and for any subset. |
| GPU or a new native EVM | Rejected: transactions are branchy and small, and a referee must be the reference client. |

Switch the correctness check to capsules only if, on the pinned bundle
(`0d5f37acd48cef2568ffa25cfcfeeb16d0c842ecd02c1531fe32e6c6876ef184`), all of these hold:

1. `record` reproduces 29,560 of 29,560 receipts and `audit` passes.
2. gevm and Guillotine's interpreter show no divergence that turns out to be the referee's error.
3. Four workers check everything in no more time than the current geth runner's warm median.
4. One transaction is checked in under 100 ms, process start included.
5. At least one seeded handler fault that keeps all receipts exact is found in Guillotine.

Drop it if 1, 2 or 5 fails.
