# One complete Cancun development block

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

## What the block covers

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
