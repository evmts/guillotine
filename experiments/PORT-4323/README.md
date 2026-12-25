# PORT-4323: exact Base cost surfaces

An experiment next to `bench/chains/base/compare`. Nothing in production uses it.

## The question it answers

People who pick an EVM for Base, or send transactions on it, need to know two things:
does the engine charge the right wei in every fee condition, and what will this
transaction cost? The comparator checks six workloads at **one** hard-coded fee state.
Base's fee state changes every block (L2 base fee, L1 base fee, blob fee, operator fee).

This prototype executes a transaction **once** in `op-revm`, then gives its exact cost
and full observable result at any fee state. It can price a transaction over a year of
two-second blocks in under a second, to the wei.

## How it works

1. `src/lift.rs` traces one real execution. It watches every channel through which a
   contract can observe fees: `BASEFEE`, `GASPRICE`, L1Block storage and the sender's
   balance. One hit means it **refuses**, and the caller must execute per state.
2. If nothing was observed, gas, logs, output and storage cannot depend on fees. The
   rest is integer arithmetic over seven fee inputs (`src/surface.rs`, no dependencies).
3. `max_blob_fee` solves the inverse: the highest blob fee at which the sender can still
   afford the transaction.

## Run it

```sh
bash experiments/PORT-4323/run.sh      # tests, parity, history, timing
# After the first run, from experiments/PORT-4323:
cargo run --release -- history fees.csv   # your own fee history
```

CSV columns: `base_fee, l1_base_fee, l1_base_fee_scalar, blob_base_fee,
blob_base_fee_scalar, operator_scalar, operator_constant`. Zig 0.17.1 enables the
Guillotine checks; without it `run.sh` says they are skipped.

## Results

Measured 2026-12-25 on a shared 4-core Linux VM at `b3ceefa7`. Other jobs were running,
so treat times as approximate.

**Correctness.** 13 workloads, 2,001 fee states each, comparing every field of the
comparator's digest with a full `op-revm` execution: 0 differences. Guillotine's own
settlement code: 0 differences. Seven fee-observing transactions were all refused.
Ignoring the refusal gave wrong results in 27% to 66% of states, so the check is needed.

**Time per fee state** (ns, `bench`):

| Workload | op-revm execution | op-revm fee code, gas reused | Surface |
| :--- | ---: | ---: | ---: |
| `eth_transfer` | 2,981 | 396 | 25 |
| `erc20_transfer` | 4,263 | 516 | 26 |
| `uniswap_v2_swap` | 13,027 | 514 | 26 |
| `keccak_mapping` | 24,082 | 634 | 25 |
| `compute_clz` | 9,632 | 380 | 25 |
| `p256verify` | 194,527 | 869 | 28 |

Percentiles over 15,768,000 states took 0.82 to 0.87 s per workload. Executing the swap
that many times would take about 205 s (13,027 ns x 15,768,000; projected, not run).

The middle column is the best simple change to the current stack. Most of its time goes
to recompressing the envelope for every state. Caching that size would close most of the
gap, so speed alone does not justify a new design. The refusal check does: without it,
reusing gas is silently wrong for contracts that observe fees.

## Broken baseline

At `b3ceefa7` the comparator aborts on its first workload with
`NativeHostBalanceMismatch` and prints no table. `BASE_SPEC.priority_fee_collector` sends
tips to the SequencerFeeVault, but the harness uses coinbase `0xfee` and expects the tip
there. Adding this line to `.base` in `specFor` (`bench/chains/builtins/bench_builtins.zig`)
fixed it in a scratch build: 6/6 workloads matched in all six configurations.

```zig
spec.priority_fee_collector = workloads.beneficiary;
```

This patch does not change that file. The test
`guillotine_execution_matches_the_prediction` stays ignored until it is fixed; it passes
against the fixed bridge.

## Limits

- Only fees vary. Block number, timestamp and all other state stay pinned, so this is
  "this transaction, against this state, under other fees", not a historical replay.
- The built-in history is synthetic. Its percentiles say nothing about real Base fees.
- How often real Base transactions observe fees is unknown. That decides usefulness.
- Karst/Denim rules only. Deposits, blob transactions and Base's stateful native
  precompiles (which `op-revm` 20 does not implement) are out of scope.
- It does not measure engine speed. It cannot replace the comparator's timing table.

## Decision: EXPERIMENT

Keep the comparator for engine timing and pursue this beside it. On a random sample of at
least 10,000 mainnet Base user transactions with real fee history:

- **Adopt** if at least 80% lift, with 0 wei of difference from the receipts' fees.
- **Drop** if fewer than 50% lift, or if any lifted transaction differs from full
  execution at any fee state.
