# `src/chains/ink`

Ink (`57073` Mainnet, `763373` Sepolia), Kraken's OP Stack Superchain L2: execution rules and comptime-optimized `EvmConfig` presets. Chain parameters are pinned to [`ethereum-optimism/superchain-registry`](https://github.com/ethereum-optimism/superchain-registry) at commit `864c1508a49c` (`superchain/configs/{mainnet,sepolia}/ink.toml`). Execution formulas are the shared OP Stack rules in [`src/layer2/optimism/`](../../layer2/optimism/README.md), which match `op-revm`.

## Consensus Deviations Modeled

| Rule | Ethereum L1 | Ink |
| --- | --- | --- |
| Block time | 12 s | 1 s from genesis (`block_time = 1`) |
| Hardforks | Block/timestamp forks | Granite at genesis; Holocene `1742396400` (Sepolia `1732633200`); Isthmus `1746806401` (`1744905600`); Jovian `1764691201` (`1763568001`) |
| Ethereum fork | Osaka | Cancun (Granite, Holocene), Prague (Isthmus, Jovian) |
| EIP-1559 constants | elasticity 2, denominator 8 | elasticity 6, Canyon denominator 250 (gas target 5M of the 30M genesis limit); Holocene+ reads both from parent `extraData`; Jovian adds a minimum base fee and meters `max(gasUsed, blobGasUsed)` |
| Base fee sink | Burned | `BaseFeeVault` `0x4200…0019` |
| Priority fee | Block proposer | `SequencerFeeVault` `0x4200…0011` (every block's coinbase) |
| L1 data fee | None | Fjord FastLZ estimate from `L1Block` `0x4200…0015` scalars (genesis `baseFeeScalar` 1368, `blobBaseFeeScalar` 810949) to `L1FeeVault` `0x4200…001A` |
| Operator fee | None | Isthmus `gas * scalar / 1e6 + constant`; Jovian `gas * scalar * 100 + constant`; to `OperatorFeeVault` `0x4200…001B` |
| Deposits (type `0x7E`) | None | Mint ETH, pay no fee; a failed deposit keeps the mint and the nonce increment |
| Blob transactions (type `0x03`) | Cancun+ | Rejected; `BLOBBASEFEE` is always 1 |
| Precompiles | Fork set | Plus `P256VERIFY` `0x100` (3450 gas); BN254 pairing and BLS12-381 MSM/pairing input caps (Granite, Isthmus, Jovian) |
| L1 beacon / deposits / withdrawals | Enabled | Disabled at comptime |

## Limits

- **Karst and Lagoon are not modeled.** The registry schedules Karst at `1783526401` (Mainnet, 8 Jul 2026) and `1781712001` (Sepolia), and Lagoon after it. `Schedule.specAt` and `InkHost.init` return `error.UnmodeledInkUpgrade` from the Karst timestamp on. Blocks from genesis through the last Jovian block execute; blocks after Karst do not.
- **The gas limit is the genesis `SystemConfig` value (30M).** `InkHost` accepts any block gas limit the caller supplies; `ChainSpec.block_gas_limit` records the genesis value.
- **`applyL1Attributes` writes `L1Block` storage directly.** It does not run the L1 attributes deposit transaction against the predeploy bytecode.

## Modules

- `hardforks.zig` — `InkChain`, `Schedule`, Mainnet and Sepolia activation timestamps, `specAt`, one-second block number/timestamp mapping.
- `system_contracts.zig` — Fee vaults, `L1Block`, and the L1 `SystemConfig`/portal/bridge/batcher addresses of both networks.
- `eip1559.zig` — Superchain constants and `nextBaseFee` over `src/layer2/optimism/eip1559.zig` with one-second block enforcement.
- `fees.zig` — `L1Attributes` (`L1Block` slot packing), `SystemConfig.scalar` decoding, four-vault settlement with exact `u256` wei conservation.
- `precompiles.zig` — OP Stack precompile entries per spec.
- `config.zig` — `InkConfig` and the `chainSpec(chain, spec)` builder.
- `host.zig` — Real-EVM `InkHost` (owned by `src/chains_package.zig`): the `evm.layer2.executor` host contract over one persistent profile-specialized `Evm`.
- `host_e2e.zig` — End-to-end tests of `InkHost`.
