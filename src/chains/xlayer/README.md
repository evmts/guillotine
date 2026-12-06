# `src/chains/xlayer`

X Layer (`196` Mainnet, `1952` Testnet) execution rules and comptime-optimized `EvmConfig` presets. X Layer is OKX's OP Stack L2 with OKB as the native gas asset. It extends `src/layer2/optimism/` and is pinned to [`okx/xlayer-reth`](https://github.com/okx/xlayer-reth) at `d50c433d` (`crates/chainspec/`), its `deps/optimism` pin [`okx/optimism`](https://github.com/okx/optimism) at `68c911fb` (`op-revm` 20.0.0, `Predeploys.sol`), and Mainnet headers and `L1Block` storage read at block `77,787,731`.

## Consensus Deviations Modeled

| Rule | Stock OP Stack chain | X Layer |
| --- | --- | --- |
| Native gas asset | ETH | OKB, 18 decimals (`L1Block.isCustomGasToken()` is true) |
| OP Stack genesis | Block `0`, or a Bedrock migration | Re-genesis from Polygon CDK at block `42,810,021` (Mainnet, `1761579057`) and `12,241,700` (Testnet, `1760700537`); earlier blocks are legacy |
| Spec schedule | Bedrock..Jovian by timestamp | Isthmus at the re-genesis; Jovian at `1764691201` (Mainnet) and `1764327600` (Testnet); nothing later is scheduled |
| Block time | `2` s default | `1` s |
| Block gas limit | Set by `SystemConfig` | `50M` (Mainnet genesis), `30M` (Testnet genesis), `210M` observed on both |
| EIP-1559 parameters | Header `extraData` from Holocene | Genesis header `250` / `6`; chainspec constant `100,000,000` / `1`; Jovian headers `50` / `1` with a `20,000,000` wei minimum base fee |
| L1 data fee | Fjord formula over non-zero scalars | Same formula; `baseFeeScalar` and `blobBaseFeeScalar` are `0`, so the fee is `0` |
| Operator fee | Isthmus `/1e6`, Jovian `x100` | Same formulas; scalar and constant are `0` |
| OKB/ETH token ratio | n/a | None. The protocol has no ratio term (Mantle has one); the operator prices the scalars in OKB |
| Ethereum fork | Prague on Isthmus and Jovian | Same: no EIP-7825 gas cap, no `CLZ`, `P256VERIFY` at `3450` gas |
| Native asset bridge | `OptimismPortal` mints ETH in the deposit | `LiquidityController` (`0x4200...002a`) releases OKB from `NativeAssetLiquidity` (`0x4200...0029`) |

The fee vaults are the stock predeploys: `SequencerFeeVault` (`0x4200...0011`, also the block coinbase), `BaseFeeVault` (`...0019`), `L1FeeVault` (`...001a`), `OperatorFeeVault` (`...001b`).

## Not Modeled

- Blocks before the re-genesis (Polygon CDK rules). `XLayerHost` rejects them with `error.LegacyBlock`.
- The L1 attributes deposit's own bytecode. `XLayerHost.applyL1Attributes` writes the `L1Block` slots that deposit writes.
- Block-level system calls (EIP-4788, EIP-2935) and the Jovian block DA-footprint limit. `XLayerHost.daFootprint` returns the per-transaction term.
- Sequencer policy that is not consensus: Flashblocks, the `rcs-filter` transaction blacklist, and the legacy RPC router of `okx/xlayer-reth`.

## Modules

- `hardforks.zig` — `XLayerChain`, re-genesis anchors, `Schedule.specAt`, supported specs.
- `system_contracts.zig` — Predeploys, the four fee vaults, OKB metadata, `NativeAssetLiquidity` and `LiquidityController`.
- `eip1559.zig` — Chain constants, genesis and observed header parameters, `nextBaseFee`, `verifyBaseFee`, checked against Mainnet blocks.
- `fees.zig` — `L1FeeParams` (`L1Block` slot layout), exact OKB `settle`, Jovian `daFootprint`.
- `precompiles.zig` — OP Stack precompile entries per spec (`P256VERIFY`, BN254 and BLS12-381 input limits).
- `config.zig` — `XLayerConfig` and `chainSpec(chain, spec)` builder.
- `host.zig` — Real-EVM `XLayerHost` (owned by `src/chains_package.zig`) over `evm.layer2.executor`: user transactions, OKB-minting deposits, vault settlement.
- `host_e2e.zig` — End-to-end tests of `XLayerHost`.

## Verification

```sh
zig build test-chains
zig build test-fuzz -Dtest-filter='XLayer'
zig build fuzz-campaign-chains -Dchain=xlayer -Doptimize=ReleaseSafe -Dstrip=true -- --iters=5000 --threads=4
zig build bench-chain-xlayer
zig build bench-chain-xlayer-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo run --release --manifest-path bench/chains/xlayer/compare/Cargo.toml
```
