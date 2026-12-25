# Two complete Cancun development blocks

Serial Guillotine and Metal agreed on all six transactions and the final state root in
[the recorded run](m3-max.csv). The GPU took longer on this small block. This replay exercises
correctness across a whole block with a known prestate. It does not predict mainnet throughput.

## Run from the repository root on Apple silicon

Use Zig 0.17.1, Xcode with the Metal compiler, Rust with the locked Voltaire crates and Node 26.
The signed envelope verifier installs its dependencies in a temporary directory. Keep the
two checks together. The standalone Zig binary takes a pinned, already decoded batch.

```sh
set -eu
deps=$(mktemp -d)
npm install --prefix "$deps" --ignore-scripts --no-audit --no-fund \
  micro-eth-signer@0.21.0 @ethereumjs/mpt@10.2.0 @ethereumjs/rlp@10.2.0 @noble/hashes@2.5.1
node tools/gpu-evm/replay/envelopes.mjs "$deps"
cargo fetch --locked --manifest-path lib/voltaire/Cargo.toml
GE_REF_JOBS=1 tools/gpu-evm/ref/build.sh serial-cancun
GE_OPT=ReleaseFast tools/gpu-evm/dev.sh test replay.zig
GE_OPT=ReleaseFast GE_LINK=.scratch/ref/libguillotine_ref.dylib \
  tools/gpu-evm/dev.sh run replay.zig shaders/exec_interp.metal shaders/settle.metal
```

Expect the verified hash `0x7a5415f73924cd612379efcb11394b5add06208b6cc9d2ae6acc87e5733028f3`,
two passing host tests and ten timing pairs. A refusal, missing receipt, failed assertion,
CPU/GPU difference or unexpected state root terminates the run before it prints timing pairs.

## What the six-transaction block covers

[ZEVM c65784d](https://github.com/evmts/zevm/commit/c65784dd31e945667f70eb0ef04affbb48b57782)
built and accepted [block 1](cancun.json) on a local chain with ID 31337, Cancun active at
genesis, a zero parent beacon root, no beacon roots contract, no withdrawals and no blobs.
The archive includes the genesis allocation, parent, full signed payload and all receipts.
It contains only synthetic development data.

| Transaction | Expected effect |
|---|---|
| 0 | A pays B 100 wei. |
| 1 | B increments a counter and emits 1. |
| 2 | A writes a slot and reverts. The write disappears and A pays gas. |
| 3 | B increments the same counter and emits 2. |
| 4 | C records the fee recipient's balance after previous tips. |
| 5 | A pays C 100 wei. |

The verifier decodes every type-2 envelope, verifies its signature, recovers the sender and
rebuilds [the batch](cancun.batch) byte for byte. It checks per-transaction and cumulative
gas, log contents and blooms, then reconstructs the transaction trie, receipt trie and
block hash. The replay checks the parent state root and reloads the same six accounts
for each run. It compares ordered receipts, refunds, return data, logs, code, balances,
nonces and storage with `gpu.diff.compare` and checks both post-state roots with
`gpu.eest.root.state` against ZEVM. Neither path imports the result into a live chain.

For this fixture, every accepted receipt sequence has exactly six entries. Transaction 2
reverts and the others succeed. Index-by-index equality to the six gas counters implies
a total of 198,727 gas. The host test flips every one of the 384 individual counter bits
and requires rejection. It also checks truncation and a flipped revert status. This
finite check covers the recorded sequence only. It does not establish EVM equivalence.

## December 25 measurement

Apple M3 Max, 40 GPU cores, Metal 3.2 shaders, Zig 0.17.1 ReleaseFast. The machine was
busy (one-minute load 150). Two warmups preceded ten pairs with the starting engine
alternating. Timings include loading prestate, host conversion, execution, collecting
receipts, dumping state and rebuilding the state root on CPU. They exclude initial
engine creation, the checks comparing the outputs and network transport.

| Phase | Median wall time | Range |
|---|---:|---:|
| [Serial Guillotine](m3-max.csv) | 0.054 ms | 0.039–0.086 ms |
| [Metal](m3-max.csv) | 2.616 ms | 2.400–3.865 ms |
| [Shared Node envelope and trie verification](m3-max.json) | 74.122 ms | 47.013–106.055 ms |

The Node verifier runs separately before replay. It also performs assertions and constructs
the batch text. Its cost is excluded from each engine's timing. This single closed
workload has no contract creation, withdrawals, empty account deletions, blob fees or
pre-block storage changes. Larger and historical workloads need complete state witnesses.

## 200 transactions with ETH and token transfers

The second [signed archive](mixed.json.gz) is a separate block at height 1.
It uses 40 funded synthetic senders, five transactions each. Across the block
100 transfers move ETH and 100 call the transfer contract from ZEVM’s
[chain benchmark](https://github.com/evmts/zevm/blob/c65784dd31e945667f70eb0ef04affbb48b57782/bench/cross-client/eth_tx.mjs#L330).
The contract starts with 40 populated balance slots. ZEVM 0.3.0 built the payload,
accepted it via the V3 Engine API and exposed the recorded receipts.
The generator binary SHA-256 was
`9e0583b789be325c46abf3e2f47ee01b5f9bbd0c9ab7841506e3d6e61ed581a7`.

A fresh run with the [ZEVM #118 candidate](https://github.com/evmts/zevm/commit/bf42c27e9eefdb13abbd6e2be43a14e9413aac03)
reproduced the full JSON and batch byte for byte. The uncompressed JSON SHA-256 is
`60dcc03616d6d0c83eb41406bd37a1af325605fbc618c1b442775084375a9413`.

After the setup above, run both checks together.

```sh
node tools/gpu-evm/replay/envelopes.mjs "$deps" --mixed
GE_OPT=ReleaseFast GE_LINK=.scratch/ref/libguillotine_ref.dylib \
  tools/gpu-evm/dev.sh run replay.zig shaders/exec_interp.metal shaders/settle.metal -- --mixed
```

The signed payload hash is
`0xa4344198af89dc5c82d99a42c44a86041d88505e4c12084f63ff1e0e2662a02f`.
The verifier checks every signature and reconstructs the [batch](mixed.batch),
including initial storage and calldata. It recomputes each receipt bloom using
the emitting address and all three Transfer topics. Each token transfer takes
32,898 gas including the transaction base charge plus 4 gas per zero calldata
byte and 16 per nonzero byte for this exact contract and state. Both engines
must produce 200 successes, 5,448,128 total gas and 100 ordered Transfer events
with matching source, destination, amount and true return word. The post-state
root must equal ZEVM’s
`0x8406a8e522ffb340d900f199d330161eb2c783d21f2051a182c743983eba0ead`.

| Stage | Median | p95 | Transactions/s at median |
|---|---:|---:|---:|
| [Serial Guillotine](mixed-m3-max.csv) | 0.430 ms | 0.548 ms | 465,455 |
| [Metal](mixed-m3-max.csv) | 11.849 ms | 13.066 ms | 16,879 |
| [Standalone envelope and trie check](mixed-m3-max.json) | 2,360 ms | 2,734 ms | 85 |

This December 25 run used the M3 Max under heavy concurrent load. All twelve
pairs passed. The table uses ten measured pairs after two warmups. Nearest-rank
p95 is the slowest of ten samples. Transactions/s uses the unrounded median
wall time per stage. The standalone Node check is shared and excluded from
both execution times. Metal took 27.6 times as long as serial execution here.
Keep the serial path for this workload. This closed-block test does not measure
live import, missing reads, cold start, or the cost of recovering a refused batch.
