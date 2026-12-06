# `src/chains/op_mainnet`

OP Mainnet (`10`) and OP Sepolia (`11155420`) execution rules, Bedrock through Jovian, built on `src/layer2/optimism/` (the op-revm port Base also runs on). Pinned to [`ethereum-optimism/superchain-registry`](https://github.com/ethereum-optimism/superchain-registry) @ `864c1508` (`superchain/configs/{mainnet,sepolia}/op.toml`), [`ethereum-optimism/optimism`](https://github.com/ethereum-optimism/optimism) `develop` (`L1Block.sol` v1.9.0, `GasPriceOracle.sol`, `Predeploys.sol`, `op-node/rollup/derive/l1_block_info.go`), and `op-revm` `20.0.0`.

**Not modeled: Karst and Lagoon.** Karst activated on OP Mainnet at `1,783,526,401` (8 Jul 2026) and on OP Sepolia at `1,781,712,001`; Lagoon is scheduled for `1,799,683,201` and `1,796,918,401`. `Schedule.specAt` and the host return `error.UnmodeledOpUpgrade` from the Karst timestamp on. Blocks from Bedrock (`105,235,063`) up to Karst execute; current-tip blocks do not.

Tests check real OP Mainnet block `147,200,612` (Jovian, timestamp `1,770,000,001`): its L1 attributes calldata against the `L1Block` slots read with `eth_getStorageAt`, the next block's base fee (`20,141` → `20,115`), one transaction's hash and receipt (`l1Fee` `9,359,050,857` wei, DA footprint `246,000`), and the block's `L1FeeVault` balance change (`72,569,996,969` wei).

## Consensus Deviations Modeled

| Rule | Ethereum L1 | OP Mainnet |
| --- | --- | --- |
| Hardforks | Block or timestamp | Timestamp: Regolith at Bedrock, Canyon `1,704,992,401`, Delta `1,708,560,000`, Ecotone `1,710,374,401`, Fjord `1,720,627,201`, Granite `1,726,070,401`, Holocene `1,736,445,601`, Isthmus `1,746,806,401`, Jovian `1,764,691,201` |
| Base fee sink | Burned | `BaseFeeVault` `0x4200…0019` |
| Priority fee | Proposer | `SequencerFeeVault` `0x4200…0011` (block coinbase) |
| L1 data fee | None | To `L1FeeVault` `0x4200…001A`: Bedrock overhead/scalar, Ecotone blob-aware, Fjord FastLZ estimate `max(100e6, 836,500·fastlz − 42,585,600)` |
| Operator fee | None | Isthmus `gas·scalar/1e6 + constant`, Jovian `gas·scalar·100 + constant`, to `OperatorFeeVault` `0x4200…001B` |
| DA footprint | None | Jovian: `floor(fjordSize/1e6)·daFootprintGasScalar` per transaction, block sum ≤ gas limit, reported as `blobGasUsed` |
| EIP-1559 | Denominator 8, elasticity 2 | 50 / 6, denominator 250 from Canyon; Holocene+ from parent `extraData`; Jovian meters `max(gasUsed, blobGasUsed)` and floors at `minBaseFee` |
| Deposit transaction `0x7E` | None | Mint before execution, no fees, nonce bump, failed-deposit rules; system transactions rejected from Regolith |
| L1 attributes | None | First transaction of each block writes `L1Block` `0x4200…0015`; four calldata formats (260, 164, 176, 178 bytes) |
| Precompiles | Fork set | P256VERIFY `0x100` (3,450 gas) from Fjord; BN254 pairing input ≤ 112,687 B from Granite, ≤ 81,984 B from Jovian; BLS12-381 MSM and pairing input limits from Isthmus |
| Blob transactions `0x03` | Cancun+ | Rejected; `BLOBBASEFEE` is 1 |
| Block | 12 s, 36M gas | 2 s, 40M gas (`SystemConfig`; registry genesis 30M) |

## Modules

Pure data, exported as `evm.chains.op_mainnet`:

- `hardforks.zig` — `OpChain`, `OpFork`, Mainnet and Sepolia timestamp schedules, `blockNumberAt`.
- `system_contracts.zig` — predeploys, fee vaults, depositor account, L1 contracts.
- `config.zig` — `OpMainnetConfig`, EIP-1559 chain constants, `chainSpec(chain, fork)`.

Owned by the `chains` package, reached as `chains.hosts.op_mainnet` (they import `src/layer2/optimism/`):

- `precompiles.zig` — `OpFork` → `OpSpecId`, OP precompile overrides, `evmConfig(chain, fork, profile)`.
- `eip1559.zig` — `nextBaseFee` and `nextBaseFeeAt` over the chain constants and schedule.
- `fees.zig` — `settle`, `l1DataFee`, `operatorFee`, `daFootprint` with exact `u256` wei conservation.
- `l1_attributes.zig` — L1 attributes calldata codec, `L1Block` storage writes, the L1 attributes deposit.
- `gas_price_oracle.zig` — `GasPriceOracle` view functions (`getL1Fee`, `getL1FeeUpperBound`, `getL1GasUsed`, `getOperatorFee`).
- `host.zig`, `host_e2e.zig` — `OpMainnetHost(chain, fork, profile)` over `layer2.executor`, with the block gas pool and DA footprint limit, and its end-to-end tests.

`ChainSpec.precompile_entries` is empty: build an OP Mainnet EVM with `OpMainnetHost` or `precompiles.evmConfig`, not from `MAINNET_SPEC` alone.

## Limits

- The host trusts the caller's `Transaction` fields and envelope bytes; it does not decode RLP or recover signatures. Deposit envelopes are authenticated by the derivation pipeline.
- `l1_attributes.apply` writes `L1Block` storage natively. A replay with the predeploy bytecode in state runs `depositTransaction` instead.
- Receipts carry outcome, gas, and fee distribution. They carry no logs or return data.
- Upgrade transactions at fork activation blocks (for example `GasPriceOracle.setFjord`) are not generated.

## Verification

- `zig build test-chains`
- `zig build test-fuzz -Dtest-filter='OpMainnet'`
- `zig build fuzz-campaign-chains -Dchain=op_mainnet -Doptimize=ReleaseSafe -Dstrip=true -- --iters=5000 --threads=4`
- `zig build bench-chain-op_mainnet`
- `zig build bench-chain-op_mainnet-bridge -Dcpu=native && cargo run --release --manifest-path bench/chains/op_mainnet/compare/Cargo.toml`
