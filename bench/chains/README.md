# Multi-Chain EVM Benchmarks (`bench/chains/`)

Production benchmark suites measuring **both** Guillotine's comptime chain-configuration optimization profiles AND cross-EVM head-to-head performance (with every peer EVM tuned to its fastest consensus-valid configuration for each chain).

## Benchmark Tiers Per Chain

1. **Native Guillotine Multi-Config Sweep (`zig build bench-chain-<chain>`):**
   - Runs all 7 comptime `EvmProfile` configurations (`portable`, `optimized`, `keccak-cached`, `jit-balanced`, `jit-aggressive`, `tier1-only`, `no-fusion`) in `ReleaseFast`.
   - Exercises chain-specific consensus paths (custom fee sinks, custom bytecode limits, custom precompiles, system transactions, hot DeFi/compute loops, EIP-1559 fee math).
   - Enforces **0-tolerance parity**: every profile must match exact `gas_used`, `base_fee_paid`, `priority_fee_paid`, fee-sink balance, coinbase balance, and post-state storage.
   - Emits Markdown tables by default and structured JSON with `--json`.

2. **Cross-EVM Head-to-Head Comparator (`bench/chains/<chain>/compare/`):**
   - Builds an in-process C-ABI bridge (`zig build bench-chain-<chain>-bridge`) and runs it in-process against peer EVMs (`revm`, `op-revm`, `evm2`, etc.) configured with **>= 2 tuned configurations per EVM** (e.g., portable vs native + pre-analyzed bytecode + asm-keccak).
   - Enforces **0-tolerance wei-for-wei parity** on `success`, `gas_used`, `sender_balance`, `coinbase_balance`, `burnt_contract` / fee-vault balances, and target storage slots.
   - **Platform Scope for Swift EVM (`evmts/guillotine-swift`):** Benchmarks for the Swift EVM focus exclusively on **macOS (Apple Silicon / Darwin ARM64)**; do not include Linux x86-64 or Linux container benchmark targets for the Swift EVM.

## Quick Start (Polygon PoS Reference Pattern)

```sh
# 1. Run Guillotine multi-config sweep on Polygon PoS (ReleaseFast)
zig build bench-chain-polygon
zig build bench-chain-polygon -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs revm (multiple configs each)
zig build bench-chain-polygon-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/polygon/compare/Cargo.toml
```

## HyperEVM (Hyperliquid, `999`)

```sh
# 1. Run Guillotine multi-config sweep on HyperEVM (ReleaseFast, 11 workloads x 7 profiles)
zig build bench-chain-hyperevm
zig build bench-chain-hyperevm -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs revm (HyperEVM rules on both sides)
zig build bench-chain-hyperevm-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/hyperevm/compare/Cargo.toml
```

The comparator configures `revm` with the HyperEVM rule set (Cancun, zero-address beneficiary, MRB precompile multipliers with Osaka ModExp, HyperCore read precompiles at `1000 + 33 * (input_len + output_len)` gas) and the deployed CoreWriter and HYPE bridge bytecode.

## BNB Smart Chain

```sh
zig build bench-chain-bsc
zig build bench-chain-bsc-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/bsc/compare/Cargo.toml
```

The sweep covers BSC-only paths (`0x66` BLS verify, `0x67` CometBFT light block, the BEP-95 `BSCValidatorSet.deposit` system transaction). The `revm` comparator covers the workloads `revm` can execute and mirrors BSC fee routing by setting the block beneficiary to `SystemAddress` with a zero base fee.

## Monad

```sh
zig build bench-chain-monad
zig build bench-chain-monad-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/monad/compare/Cargo.toml
```

`bench_monad.zig` runs 10 workloads (gas-limit-charged transfer, compute, keccak, AMM, 32 cold `SLOAD`s at 8,100 gas, repriced `ECRECOVER`, `P256VERIFY`, staking `getEpoch()`, a 96 KiB contract deployment, a staking system transaction) on all 7 profiles. The comparator runs `revm` at Prague with Monad cold-access prices and code limits set through `GasParams` and `CfgEnv`, then applies Monad's gas-limit settlement before comparing balances.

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
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/arc/compare/Cargo.toml
```

## Ink (Kraken OP Stack, `57073`)

```sh
# 1. Run Guillotine multi-config sweep on Ink at Jovian (ReleaseFast, 8 workloads x 7 profiles)
zig build bench-chain-ink
zig build bench-chain-ink -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs op-revm 20.0.0 (default vs Ink-tuned)
zig build bench-chain-ink-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/ink/compare/Cargo.toml
```

`bench_ink.zig` covers four-vault fee settlement, the FastLZ L1 data fee on 1 KiB of calldata, the Jovian operator fee, a minting `0x7E` deposit, RIP-7212 `P256VERIFY` and a contract deployment. The comparator runs `op-revm` at Isthmus and Jovian in two configurations (fresh EVM reading `L1Block` storage per transaction; persistent EVM with pre-analyzed bytecode and the block's `L1BlockInfo` loaded once) and compares gas, the sender balance, the four fee vaults and storage.

## Mantle (5000)

Run `zig build bench-chain-mantle` for all seven Arsia profiles. Add `-- --json` for machine-readable medians. The native comparator uses revm fresh and persistent contexts with OP-revm Fjord compression and Mantle MNT settlement. Both runners use the same signed transactions, including a revert, a sender-balance read during execution and a 512-byte calldata payload.

```sh
zig build bench-chain-mantle-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --locked --manifest-path bench/chains/mantle/compare/Cargo.toml
```

## OP Mainnet (`10`, Jovian)

Block context and L1 attributes are OP Mainnet block `147,200,612`. Eight workloads: ETH transfer, `0x7E` deposit with mint, L1 attributes deposit into `L1Block`, compute loop, keccak mapping, AMM quote, P256VERIFY (`0x100`), and a 4 KiB calldata transaction that exercises the FastLZ L1 data fee. Parity covers gas, sender balance, the four fee vaults, and storage.

```sh
zig build bench-chain-op_mainnet
zig build bench-chain-op_mainnet -- --json
zig build bench-chain-op_mainnet-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/op_mainnet/compare/Cargo.toml
```

The comparator runs `op-revm` `20.0.0` at `OpSpecId::JOVIAN` in two configurations: a fresh EVM over unanalyzed bytecode per transaction, and one persistent EVM over pre-analyzed bytecode.

## World Chain (`480`)

```sh
# 1. Run Guillotine multi-config sweep on World Chain (ReleaseFast, 8 workloads x 7 profiles)
zig build bench-chain-worldchain
zig build bench-chain-worldchain -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs World Chain-tuned op-revm
zig build bench-chain-worldchain-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/worldchain/compare/Cargo.toml
```

`bench_worldchain.zig` runs 8 workloads at Jovian with World Chain Mainnet's block parameters (280M gas limit, 500,000 wei base fee, `L1Block` fee scalars of block 38,610,628): fee-vault transfer, compute, keccak, AMM, `P256VERIFY`, a two-UserOp PBH bundle carrying real depth-30 Semaphore proofs, the builder's `spendNullifierHashes` call, and a minting deposit. PBH validation (strict decode, quota, root, two Groth16 verifications) is reported as microbenchmarks. The comparator runs `op-revm` v20.0.0 at `OpSpecId::JOVIAN` in two configs (`op-revm-fresh`, `op-revm-tuned`) that read the L1 attributes from the same `L1Block` storage slots, and compares success, gas, the sender balance, the four fee vaults and storage against all 7 Guillotine profiles.

## X Layer (OKX OP Stack, `196`)

```sh
# 1. Run Guillotine multi-config sweep on X Layer (ReleaseFast, 8 workloads x 7 profiles)
zig build bench-chain-xlayer
zig build bench-chain-xlayer -- --json

# 2. Build C-ABI bridge and run head-to-head Guillotine vs op-revm 20.0.0 (2 configs)
zig build bench-chain-xlayer-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/xlayer/compare/Cargo.toml
```

The comparator runs `op-revm` 20.0.0, the release `okx/xlayer-reth` executes, at Mainnet block `77,787,731` (Jovian, 210M gas, 20,000,000 wei base fee) and at the first Isthmus block. `observed` workloads use that block's `L1Block` storage, where every fee scalar is zero; `da_priced` workloads set non-zero scalars so the FastLZ L1 data fee and the operator fee are charged. Parity covers `success`, `gas_used`, the sender balance, all four fee vaults and storage slot 0 as full 256-bit words.

## All 20 Top EVM Chains Quick Reference

Every one of the 20 top EVM chains provides both a 7-profile ReleaseFast sweep (`zig build bench-chain-<slug>`) and a C-ABI cross-EVM bridge + Rust comparator (`zig build bench-chain-<slug>-bridge -Dcpu=native` + `cargo run --release --manifest-path bench/chains/<slug>/compare/Cargo.toml`):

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

## Live Multi-Chain Real-Block & Randomized Block Replay (Tempo, Robinhood, Arbitrum, Base, Ethereum)

In addition to the 7-profile synthetic sweeps above, real live blocks (with full `prestateTracer` state and receipts) can be sampled — deterministically or freshly randomized on reruns (`--random` / `--sometimes-random`) — and replayed across all peer EVMs:

```sh
# Fetch fresh random live blocks with prestate + receipts (non-overfitting)
node bench/blocks/fetch-chain-blocks.mjs --chain tempo --count 40 --random
node bench/blocks/fetch-chain-blocks.mjs --chain robinhood --count 40 --random
node bench/blocks/fetch-chain-blocks.mjs --chain arbitrum --count 30 --random
node bench/blocks/fetch-chain-blocks.mjs --chain base --count 40 --random
node bench/blocks/fetch-chain-blocks.mjs --chain ethereum --count 15 --random

# Replay captured blocks across all EVMs with 0-diff gas & output parity
# Add --sometimes-random to probabilistically resample fresh blocks on reruns
node bench/blocks/replay-chain-blocks.mjs --sometimes-random
```
