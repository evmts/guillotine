# Multi-Chain EVM Benchmarks (`bench/chains/`)

Run the [build steps](../bench_step.zig) from the repository root and check
[host admission](../cli-suite/README.md#compare-zig-and-revm-on-linux)
before building or measuring. Choose the comparison that matches your question.

- **Native sweep.** `zig build bench-chain-<slug>` compares Guillotine profiles
  on the chain's own workloads. The seven profiles are `portable`, `optimized`,
  `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only` and `no-fusion`.
- **Cross-engine comparison.** Build the chain's bridge first, then run its
  standalone Cargo crate. The Rust binary loads the shared library in process.
  If it cannot find the library, check the working directory and rebuild the
  matching bridge. Use `--locked` to keep the dependency revisions fixed.
- **Captured transactions.** The [block sampler](../blocks/replay-chain-blocks.mjs)
  selects transactions and adapts them for the available comparison binaries.

The Rust comparators check the fields selected by each harness. A passing
comparison only covers those fields and workloads. The
[shared comparator](builtins/compare.rs) for Ethereum, Base and Arbitrum checks four
Guillotine profiles against two peer configurations. [Gnosis](gnosis/compare/src/main.rs)
checks three profiles against one revm configuration, [Cronos](cronos/compare/src/main.rs)
checks four against one, and [Robinhood](robinhood/compare/src/main.rs) uses only
the optimized Guillotine profile. Check the comparator's assertions and table
columns before comparing results across chains.

Swift EVM (`evmts/guillotine-swift`) benchmarks are scoped to macOS on Apple
Silicon (Darwin ARM64).

## Quick Start (Polygon PoS Reference Pattern)

```sh
# 1. Run Guillotine multi-config sweep on Polygon PoS (ReleaseFast)
zig build bench-chain-polygon
zig build bench-chain-polygon -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs revm (multiple configs each)
zig build bench-chain-polygon-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/polygon/compare/Cargo.toml
```

## HyperEVM (Hyperliquid, `999`)

```sh
# 1. Run Guillotine multi-config sweep on HyperEVM (ReleaseFast, 11 workloads x 7 profiles)
zig build bench-chain-hyperevm
zig build bench-chain-hyperevm -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs revm (HyperEVM rules on both sides)
zig build bench-chain-hyperevm-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/hyperevm/compare/Cargo.toml
```

The comparator configures `revm` with the HyperEVM rule set (Cancun, zero-address beneficiary, MRB precompile multipliers with Osaka ModExp, HyperCore read precompiles at `1000 + 33 * (input_len + output_len)` gas) and the deployed CoreWriter and HYPE bridge bytecode.

## BNB Smart Chain

```sh
zig build bench-chain-bsc
zig build bench-chain-bsc-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/bsc/compare/Cargo.toml
```

The sweep covers BSC-only paths (`0x66` BLS verify, `0x67` CometBFT light block, the BEP-95 `BSCValidatorSet.deposit` system transaction). The `revm` comparator covers the workloads `revm` can execute and mirrors BSC fee routing by setting the block beneficiary to `SystemAddress` with a zero base fee.

## Monad

```sh
zig build bench-chain-monad
zig build bench-chain-monad-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/monad/compare/Cargo.toml
```

The [native sweep](monad/bench_monad.zig) runs ten workloads. The
[Rust comparator](monad/compare/src/main.rs) covers six workloads spanning transfers,
compute, a mapping loop, an AMM quote, 32 cold storage reads and a
96 KiB contract deployment. The repriced `ECRECOVER`, `P256VERIFY` and two
staking workloads are sweep-only. The comparator configures revm at Prague
with Monad pricing and code limits and distinguishes gas used from gas billed.
It checks four Guillotine profiles for parity and uses the three non-portable
profiles for its speedup column.

## Avalanche C-Chain

The [comparator](avalanche/compare/src/main.rs) builds both revm columns with
the [same Cargo features](avalanche/compare/Cargo.toml), including `asm-keccak`.
`revm-default` creates a fresh EVM per iteration and uses `Bytecode::new_raw`
for seeded code. `revm-tuned` reuses an EVM, resets its database each iteration
and uses `Bytecode::new_legacy`. Both use Cancun rules. The five workloads
compare four Guillotine profiles against the tuned peer on success, gas,
base and priority fees, balance low words and storage slot 0.

## Arc (Circle, `5042`)

```sh
# 1. Run Guillotine multi-config sweep on Arc (ReleaseFast, 11 workloads x 7 profiles):
#    native 18-decimal USDC transfers and the 6-decimal ERC-20 interface at 0x3600...0000
#    running the Mainnet genesis FiatToken bytecode over the native-coin precompiles
zig build bench-chain-arc
zig build bench-chain-arc -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs Arc-tuned revm 43 (arc-node's
#    handler and stateful precompiles on both sides; gas, wei, storage, return data and logs)
zig build bench-chain-arc-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/arc/compare/Cargo.toml
```

## Ink (Kraken OP Stack, `57073`)

```sh
# 1. Run Guillotine multi-config sweep on Ink at Jovian (ReleaseFast, 8 workloads x 7 profiles)
zig build bench-chain-ink
zig build bench-chain-ink -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs op-revm 20.0.0 (default vs Ink-tuned)
zig build bench-chain-ink-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/ink/compare/Cargo.toml
```

`bench_ink.zig` covers four-vault fee settlement, the FastLZ L1 data fee on 1 KiB of calldata, the Jovian operator fee, a minting `0x7E` deposit, RIP-7212 `P256VERIFY` and a contract deployment. The comparator runs `op-revm` at Isthmus and Jovian in two configurations (fresh EVM reading `L1Block` storage per transaction; persistent EVM with pre-analyzed bytecode and the block's `L1BlockInfo` loaded once) and compares gas, the sender balance, the four fee vaults and storage slot 0.

The [Ink comparator](ink/compare/src/main.rs) passes both engines the same
synthetic envelope for fee calculation. It prefixes calldata with a type byte
and uses fixed bytes for deposits, creates and empty input. This tests agreement
on that fee input without measuring the size of a signed transaction.

## Mantle (5000)

Run `zig build bench-chain-mantle` for the seven Arsia profiles. Add
`-- --json` for machine-readable medians. The [bridge](mantle/guillotine_mantle_bridge.zig)
compares portable, optimized and jit-aggressive against fresh and persistent
revm contexts using Osaka rules.

Both sides read [the same fixtures](mantle/workloads.txt), including a revert,
a sender-balance read and a 512-byte calldata case. [Guillotine](mantle/workload.zig)
passes an explicit transaction and its envelope to the host. The [Rust peer](mantle/compare/src/main.rs)
builds a `TxEnv` from fields and uses the encoded envelope for the Fjord
compressed-size estimate. That estimate is scaled by one million. As in
[Mantle settlement](../../src/chains/mantle/fees.zig), the peer rounds down
the ETH fee in wei before multiplying by the fixture's MNT ratio of 4,000.

```sh
zig build bench-chain-mantle-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/mantle/compare/Cargo.toml
```

## OP Mainnet (`10`, Jovian)

Block context and L1 attributes are OP Mainnet block `147,200,612`. Eight workloads: ETH transfer, `0x7E` deposit with mint, L1 attributes deposit into `L1Block`, compute loop, keccak mapping, AMM quote, P256VERIFY (`0x100`), and a 4 KiB calldata transaction that exercises the FastLZ L1 data fee. The [comparator](op_mainnet/compare/src/main.rs) checks gas, the sender balance, the four fee vaults and storage slots 0 and 1. The L1 attributes setter also writes other slots that the comparison omits.

```sh
zig build bench-chain-op_mainnet
zig build bench-chain-op_mainnet -- --json
zig build bench-chain-op_mainnet-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/op_mainnet/compare/Cargo.toml
```

The comparator runs `op-revm` `20.0.0` at `OpSpecId::JOVIAN` in two configurations: a fresh EVM over unanalyzed bytecode per transaction, and one persistent EVM over pre-analyzed bytecode.

## World Chain (`480`)

```sh
# 1. Run Guillotine multi-config sweep on World Chain (ReleaseFast, 8 workloads x 7 profiles)
zig build bench-chain-worldchain
zig build bench-chain-worldchain -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs World Chain-tuned op-revm
zig build bench-chain-worldchain-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/worldchain/compare/Cargo.toml
```

`bench_worldchain.zig` runs 8 workloads at Jovian with World Chain Mainnet's block parameters (280M gas limit, 500,000 wei base fee, `L1Block` fee scalars of block 38,610,628): fee-vault transfer, compute, keccak, AMM, `P256VERIFY`, a two-UserOp PBH bundle carrying real depth-30 Semaphore proofs, the builder's `spendNullifierHashes` call, and a minting deposit. PBH validation (strict decode, quota, root, two Groth16 verifications) is reported as microbenchmarks. The comparator runs `op-revm` v20.0.0 at `OpSpecId::JOVIAN` in two configs (`op-revm-fresh`, `op-revm-tuned`) that read the L1 attributes from the same `L1Block` storage slots, and compares success, gas, the sender balance, the four fee vaults and storage against all 7 Guillotine profiles.

## X Layer (OKX OP Stack, `196`)

```sh
# 1. Run Guillotine multi-config sweep on X Layer (ReleaseFast, 8 workloads x 7 profiles)
zig build bench-chain-xlayer
zig build bench-chain-xlayer -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs op-revm 20.0.0 (2 configs)
zig build bench-chain-xlayer-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/xlayer/compare/Cargo.toml
```

The comparator runs `op-revm` 20.0.0, the release `okx/xlayer-reth` executes, at Mainnet block `77,787,731` (Jovian, 210M gas, 20,000,000 wei base fee) and at the first Isthmus block. `observed` workloads use that block's `L1Block` storage, where every fee scalar is zero; `da_priced` workloads set non-zero scalars so the FastLZ L1 data fee and the operator fee are charged. Parity covers `success`, `gas_used`, the sender balance, all four fee vaults and storage slot 0 as full 256-bit words.

The [X Layer comparator](xlayer/compare/src/main.rs) runs only the optimized
Guillotine profile for Isthmus and four profiles for Jovian.

## Chain targets

Use the sweep and bridge targets independently. Each comparator directory
contains its own `Cargo.toml` and `Cargo.lock`.

| Chain | Chain ID | Sweep Step | Bridge Step | Comparator Directory |
| :--- | ---: | :--- | :--- | :--- |
| Ethereum | `1` | `bench-chain-ethereum` | `bench-chain-ethereum-bridge` | `bench/chains/ethereum/compare/` |
| Base | `8453` | `bench-chain-base` | `bench-chain-base-bridge` | `bench/chains/base/compare/` |
| Polygon PoS | `137` | `bench-chain-polygon` | `bench-chain-polygon-bridge` | `bench/chains/polygon/compare/` |
| BNB Chain (BSC) | `56` | `bench-chain-bsc` | `bench-chain-bsc-bridge` | `bench/chains/bsc/compare/` |
| Arbitrum One | `42161` | `bench-chain-arbitrum` | `bench-chain-arbitrum-bridge` | `bench/chains/arbitrum/compare/` |
| HyperEVM | `999` | `bench-chain-hyperevm` | `bench-chain-hyperevm-bridge` | `bench/chains/hyperevm/compare/` |
| Robinhood Chain | `4663` | `bench-chain-robinhood` | `bench-chain-robinhood-bridge` | `bench/chains/robinhood/compare/` |
| Monad | `143` | `bench-chain-monad` | `bench-chain-monad-bridge` | `bench/chains/monad/compare/` |
| Avalanche C-Chain | `43114` | `bench-chain-avalanche` | `bench-chain-avalanche-bridge` | `bench/chains/avalanche/compare/` |
| Ink | `57073` | `bench-chain-ink` | `bench-chain-ink-bridge` | `bench/chains/ink/compare/` |
| Arc (Circle) | `5042` | `bench-chain-arc` | `bench-chain-arc-bridge` | `bench/chains/arc/compare/` |
| Plasma | `9745` | `bench-chain-plasma` | `bench-chain-plasma-bridge` | `bench/chains/plasma/compare/` |
| OP Mainnet | `10` | `bench-chain-op_mainnet` | `bench-chain-op_mainnet-bridge` | `bench/chains/op_mainnet/compare/` |
| Mantle | `5000` | `bench-chain-mantle` | `bench-chain-mantle-bridge` | `bench/chains/mantle/compare/` |
| X Layer | `196` | `bench-chain-xlayer` | `bench-chain-xlayer-bridge` | `bench/chains/xlayer/compare/` |
| Tempo | `4217` | `bench-chain-tempo` | `bench-chain-tempo-bridge` | `bench/chains/tempo/compare/` |
| Flare | `14` | `bench-chain-flare` | `bench-chain-flare-bridge` | `bench/chains/flare/compare/` |
| Gnosis Chain | `100` | `bench-chain-gnosis` | `bench-chain-gnosis-bridge` | `bench/chains/gnosis/compare/` |
| Cronos | `25` | `bench-chain-cronos` | `bench-chain-cronos-bridge` | `bench/chains/cronos/compare/` |
| World Chain | `480` | `bench-chain-worldchain` | `bench-chain-worldchain-bridge` | `bench/chains/worldchain/compare/` |

## Sample transactions from captured blocks

[Fetch](../blocks/fetch-chain-blocks.mjs) requires an RPC endpoint that
supports block tracing. [Replay](../blocks/replay-chain-blocks.mjs) selects
successful transactions with destinations and converts them to individual
Osaka workloads with zero base fee and gas price. It clamps transaction gas
limits to 100,000 through 16,777,216. These measurements cover isolated calls
under those inputs. They exclude full block validation and historical fee settlement.

Replay discovers installed engines. With revm available it skips candidates
when Guillotine and revm disagree on gas or either fails. For other peers it
checks gas on successful results and compares output only when both outputs
are present. Inspect the engine list, per-transaction statuses and
`parity_mismatches` alongside `parity_verified`. A peer error can leave a transaction
counted as verified.

```sh
# Fetch random samples with prestate and receipts
node bench/blocks/fetch-chain-blocks.mjs --chain tempo --count 40 --random
node bench/blocks/fetch-chain-blocks.mjs --chain robinhood --count 40 --random
node bench/blocks/fetch-chain-blocks.mjs --chain arbitrum --count 30 --random
node bench/blocks/fetch-chain-blocks.mjs --chain base --count 40 --random
node bench/blocks/fetch-chain-blocks.mjs --chain ethereum --count 15 --random

# Replay these five chains. Missing bundles trigger a fetch.
# Add --sometimes-random to request occasional resampling.
node bench/blocks/replay-chain-blocks.mjs --chains tempo,robinhood,arbitrum,base,ethereum
```
