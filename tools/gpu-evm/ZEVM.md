# Using the Metal engine from zEVM

## Local development nodes

zEVM can run Guillotine Metal alongside the CPU for locally mined batches.
Follow the [zEVM build and test guide](https://github.com/evmts/zevm/blob/main/tools/metal/README.md)
to build its Metal archive with Zig 0.17.1. Keep Zig 0.15.2 for zEVM. From
the zEVM root, link the archive with `zig build -Dgpu-metal=true` and run
`./zig-out/bin/zevm --config gpu.json` with the following file.

```json
{"mode":{"trusted":{"inMemory":true,"gpuShadow":true}}}
```

Both switches default to off. The node copies the pre-transaction state
after system calls, submits the batch to Metal and runs CPU validation and
execution. It compares receipt success, gas used and log count. The CPU owns
all receipts and committed state, including on refusals and mismatches.
This diagnostic mode requires a complete local state. It does not accelerate
block import or settle transactions from GPU output. Read [known issues](STATUS.md)
before experimenting.

## Further experiment with imported blocks

The following design uses [zEVM at c65784d](https://github.com/evmts/zevm/tree/c65784dd31e945667f70eb0ef04affbb48b57782)
as a reference for a separate offline parity test.

1. Export a closed Cancun fixture from [the chain benchmark](https://github.com/evmts/zevm/blob/c65784dd31e945667f70eb0ef04affbb48b57782/bench/cross-client/chain_1000_bench.mjs#L122-L312).
   Include the entire pre-state after pre-block system calls. Preserve transaction order, recovered senders,
   fee fields, access lists and block context. Put the parent hash first in the GPU's list of up to 256 hashes.
   Select the fork explicitly. The GPU defaults to Osaka.
2. Build a separate runner using [the batch file parser](ref/file.zig) and [the format shared with revm](revm/src/format.rs).
   zEVM uses Zig 0.15.2 and this branch uses 0.17.1. Files let each project keep its own toolchain.
   Load the accounts, encode the entire block as one batch and execute it. Reject unsupported envelopes
   before narrowing fee or gas fields. Treat a refusal as a separate result with a reason and index.
3. Add the runner as a third executor alongside serial and parallel execution in
   [the parity tests](https://github.com/evmts/zevm/blob/c65784dd31e945667f70eb0ef04affbb48b57782/src/node/parallel_exec_test.zig#L317-L349).
   Check status, gas, refunds, output, creation address, log order, topics, data and every changed account
   and slot. Rebuild roots on the CPU from complete state. Include coinbase reads, repeated senders,
   reverted writes and a deliberately perturbed receipt to prove the test detects disagreement.
4. Preserve the original CPU batch for every refusal, error, invalid transaction or mismatch.
   A committed GPU batch can include invalid transactions. A valid transaction that reverts or halts
   still pays gas. Discard speculative GPU state after any failed comparison. Reseed from the CPU
   before the next batch. Never remove individual transactions and run the rest against stale state.

## Where a node could use it

For an opt-in shadow run, take the input beside
[the block importer’s parallel executor](https://github.com/evmts/zevm/blob/c65784dd31e945667f70eb0ef04affbb48b57782/src/node/runtime.zig#L6633-L6706)
after sender recovery and before CPU transactions write state. Compare results before withdrawals and
post-block processing. Keep chain ID checks, cumulative gas limits, receipt metadata and root validation
in zEVM. The [transaction processor](https://github.com/evmts/zevm/blob/c65784dd31e945667f70eb0ef04affbb48b57782/src/tx_processor.zig#L676-L925)
already handles nonce, intrinsic gas, refunds and tips around a single message call. Placing the GPU
engine there would run that accounting twice. The GPU also settles the beneficiary tip itself.

Two gaps prevent a safe live state bridge.

- zEVM reads through an overlay into a backing database. An access list or a cache can miss accounts,
  code and storage that a transaction reads. The engine needs a distinct missing-read signal and retry
  path before it can work on partial snapshots.
- `Engine.dump` omits empty accounts. A normalized dump cannot distinguish an untouched empty account
  from a deletion. Export ordered writes, storage clears, touches and deletions, and test them against
  the CPU trie before trusting a root. Keep fixtures that require those distinctions outside any claim
  of root parity until then.

A later shadow experiment could use one fully specified `eth_simulateV1` block with matched gas, fee
and nonce rules. Two separate `eth_call` requests must each see the original state. If a counter starts
at zero and each call increments and returns it, separate calls should return 1 and 1, while an ordered
simulation should return 1 and 2. Neither should change the head state.

## What to measure

The [archived block sample](https://github.com/evmts/zevm/blob/c65784dd31e945667f70eb0ef04affbb48b57782/bench/cross-client/results/mainnet-live-blocks.jsonl.gz)
contains 5,632 blocks and 1,655,245 transactions. Sorting `txCount` and using nearest ranks gives a median
of 276, p95 of 506, p99 of 776 and a maximum of 1,787. Only 35 blocks reach 1,024. These counts say
nothing about transaction eligibility or conflicts.

Measure 32, 128, 256, 512 and 1,024 transactions, plus 4,096 for stress. Use the synthetic 384-transfer
ERC-20 and 768-transfer ETH blocks with repeated senders. Keep the mixed workload too. In the
[1,000-block workload](https://github.com/evmts/zevm/blob/c65784dd31e945667f70eb0ef04affbb48b57782/bench/cross-client/results/chain-1000-results.json#L12-L34),
150 mixed and 50 precompile blocks schedule calls to unsupported BN254 multiplication through contracts.
If reached, these calls would send at least 200 whole blocks to the CPU. This is a prediction for this
generator, not a measured mainnet refusal rate.

Run [the parity gate](https://github.com/evmts/zevm/blob/c65784dd31e945667f70eb0ef04affbb48b57782/bench/parity/main.zig#L1-L15)
before timing. Report verified transactions per second and median and p95 block time including state
preparation, retries, result transfer, CPU recovery and reseeding. Also report device time, cold and warm
runs, conflict rounds, and counts of accepted, refused, invalid and mismatched blocks separately.
