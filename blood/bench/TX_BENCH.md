# Transaction benchmark

`tx_bench.py` times the same transaction through `blood_evm_exec_tx` and `guillotine_execute_tx`. Both admit, run and settle a whole transaction, so this comparison is closer than [`bench.py`](README.md), which times a Blood frame against a Zig transaction.

See [timings and limitations](../RESULTS.md#whole-transactions) for the baseline and library hashes.

## Run

Run from the repository root, on an idle host, after the transaction fuzzer passes on the same two libraries:

```sh
python3 -m unittest discover -s blood/bench   # harness checks, no library needed
python3 blood/bench/tx_bench.py \
  --blood-lib blood/out/proved/libguillotine_blood.dylib --blood-build "<blood version>: <build command>" \
  --zig-lib zig-out/lib/libguillotine_ffi.dylib --zig-build "<zig version>: <build command>" \
  --revision "<commit>" --json /tmp/blood-tx.json
```

| Option | Default | Use |
|---|---|---|
| `--probe-only` | off | Print the probe, write the report and stop |
| `--probe-rounds` | 1 | Runs of the probe per engine |
| `--workload NAME` | all | Time only this workload; may be repeated |
| `--blood-base-lib`, `--blood-base-build` | none | Time an older Blood library in the same rounds |
| `--rounds` | 24 | Most rounds per workload: a multiple of 4, or of 6 with a base library, up to 1,000 |
| `--warmup` | 3 | Untimed batches per engine and size, 1 to 100 |
| `--budget` | 120 | Seconds per workload after which no new block of rounds starts |

## Probe

The probe runs before every workload. It is one transaction that spends the 2^24 gas cap on 117,158 calls to a 24,576-byte contract that stops at once. It decides the order of the next work: above 1 second for Blood, P2 (call path) runs before P1 (opcode path).

It is a rough figure without a confidence interval. The loop itself takes 26 of the 143 gas per call, so an unrolled loop would fit about 22% more calls.

## Workloads

| Name | n | What it does |
|---|---|---|
| `transfer` | | Sends 5 wei to an existing account: 21,000 gas |
| `erc20-transfer` | | A handwritten token: two balance slots, a `Transfer` log, returns true: 33,586 gas |
| `storage` | 1,000 and 5,000 | `SLOAD`, add 1, `SSTORE` over 256 listed slots |
| `call-tiny` | 200 and 1,000 | `CALL` to a 1-byte contract |
| `call-24k` | 200 and 1,000 | The same transaction, with a 24,576-byte callee that stops at once |
| `create` | 20 and 100 | `CREATE` with empty init code |
| `create-10k-slots` | 20 and 100 | The same, with 10,000 loaded slots of another account |
| `keccak` | 500 and 2,500 | Hashes 64 bytes and feeds the digest back in |

`create` is the control for `create-10k-slots`: compare the two to see what loaded slots add.

## What is checked

Each workload states its complete result, computed in Python from the EIPs. Every call, warmup and probe included, must match it exactly:

- status, gas used, gas left and output;
- the refund, which Zig does not report separately but which changes its gas left;
- logs and the created address;
- every balance, nonce, code and storage slot, including records that nobody listed.

One mismatch, trap or unexpected refusal ends the run without a report. `test_tx_bench.py` checks the stated results with a small interpreter that shares no engine code. It covers smaller loop counts, not the timed ones.

## Method

- The clock wraps only the native call, through the bindings in [`tx_engines.py`](../fuzz/tx_engines.py). A run stops unless each transaction makes exactly one timed call.
- Before each Zig call the harness restores the prestate on the warm handle. The restore is not timed.
- A round times every engine at every size. Over a block of rounds, each engine goes first once with each order of the sizes.
- Marginal cost is the growth from N to 5N divided by the added gas. Costs that do not depend on N cancel.
- Ratios are paired by round. Intervals are 95%, from order statistics, and need at least 6 rounds.
- The run stops if the Zig handle reports its JIT on, or if both Blood paths load the same library.

The report's `callee_size_ratio` is the marginal time per call in `call-24k` over `call-tiny`. P2 wants 1.5 or less for Blood.

## Bounds

Options cap the rounds and warmup, and `--budget` ends a workload early after a whole block. The report then has `stopped_early: true` and the number of rounds done. A native call in progress cannot be interrupted, and warmup and the first block always finish, so a very slow library can pass the budget.

Each workload's `instrumentation` holds the rounds, calls, wall time, native time and the peak memory of the process so far.

## What still differs

- Blood parses the prestate and writes the poststate inside the timed call. Zig keeps both on its handle.
- `guillotine_execute_tx` copies the handle's account and storage maps for each transaction. In `create-10k-slots` that copy is a large fixed cost for Zig, so use the marginal columns, not the time per transaction.
- Zig reuses analyzed code between transactions. Blood analyzes code in every call.

`LIMITATIONS` in `tx_bench.py` has the full list and is copied into every report.
