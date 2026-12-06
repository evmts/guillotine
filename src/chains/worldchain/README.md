# `src/chains/worldchain`

World Chain (`480` Mainnet, `4801` Sepolia) execution rules, Priority Blockspace for Humans (PBH) validation, and comptime-optimized `EvmConfig` presets. World Chain is an OP Stack Superchain L2 with ETH gas and two-second blocks; this package extends `src/layer2/optimism/` and adds only what World Chain changes.

Pinned to [`ethereum-optimism/superchain-registry`](https://github.com/ethereum-optimism/superchain-registry) (`superchain/configs/{mainnet,sepolia}/worldchain.toml`), [`worldcoin/world-chain`](https://github.com/worldcoin/world-chain) v2.9.0 (`crates/pbh`, `crates/pool`, `crates/builder`, `crates/chainspec`, `pkg/contracts/src`), and [`worldcoin/world-id-contracts`](https://github.com/worldcoin/world-id-contracts) (`src/SemaphoreVerifier.sol`).

## Consensus Rules Modeled

| Rule | OP Stack default | World Chain |
| --- | --- | --- |
| Chain ID | per chain | `480` Mainnet, `4801` Sepolia |
| Block time | `2 s` | `2 s` |
| Gas token | ETH | ETH |
| Genesis | per chain | Mainnet `1719335639`, Sepolia `1720547424`; Canyon, Delta and Ecotone active from genesis |
| Fjord / Granite / Holocene | Superchain times | Mainnet `1721826000` / `1727780400` / `1738238400`; Sepolia `1721739600` / `1726570800` / `1737633600` |
| Isthmus / Jovian | Superchain times | Mainnet `1764072000` / `1777593600`; Sepolia `1761825600` / `1777161600` |
| EIP-1559 constants | elasticity `6`, denominator `50`, Canyon `250` | elasticity `10`, denominator `50`, Canyon `250`; from Holocene the parent `extraData` (Jovian adds `minBaseFee`) |
| Genesis gas limit | per chain | `100,000,000` |
| Fees | four vaults | unchanged: `BaseFeeVault`, `SequencerFeeVault`, `L1FeeVault`, `OperatorFeeVault`; PBH grants priority, not a fee waiver |
| Precompiles | op-revm set per spec | unchanged; PBH adds none |
| Transaction ordering | priority fee | valid PBH bundles first, then priority fee |
| Verified blockspace | none | PBH transactions fill at most `70%` of the block gas limit by default |
| PBH monthly quota | none | `pbhNonce < numPbhPerMonth` per World ID per calendar month (`PBHEntryPoint` slot 50) |
| PBH gas limit | none | `gas_limit <= pbhGasLimit` for any transaction to `PBHEntryPoint` (slot 53) |
| World ID root | none | `WorldID._latestRoot` (slot 1), valid seven days after the last block that observed it |
| Nullifier spending | none | builder ends the block with `spendNullifierHashes`, reserving `100,000 + 20,000 * n` gas |

## Not Modeled

- **Karst** (Mainnet `1789992000`, Sepolia `1788868800`; Osaka execution): `OpSpecId` has no Karst entry. `Schedule.specAt`, `WorldChainConfig.atTimestamp` and `WorldChainHost.init` return `error.UnmodeledKarstUpgrade` from that timestamp. Jovian is the latest executable spec.
- **`pbhMulticall`**: removed from `PBHEntryPointImplV1` upstream and absent from the Mainnet implementation. `handleAggregatedOps` is the only PBH entry point.
- **Builder data-availability size limits** and **flashblocks**: node configuration and networking, not chain rules.
- The pool validator checks the external nullifier period against wall-clock time. This package checks it against the block timestamp, which is what `PBHEntryPoint` enforces on-chain.

## Modules

- `hardforks.zig` — `WorldChain`, Mainnet and Sepolia timestamp schedules, `specAt`, the two-second block grid.
- `system_contracts.zig` — OP Stack predeploys, fee vaults, `PBHEntryPoint`, `PBHSignatureAggregator`, World ID and L1 contract addresses.
- `eip1559.zig` — World Chain constants over the OP Stack `nextBaseFee`, `verifyBaseFee`, Holocene/Jovian `extraData`.
- `fees.zig` — `L1Attributes` (`L1Block` slots), `SystemConfig.scalar` decoding, exact `u256` four-vault settlement.
- `precompiles.zig` — OP Stack precompile entries per spec (`P256VERIFY`, BN254 and BLS12-381 input limits).
- `config.zig` — `WorldChainConfig` and `chainSpec(chain, spec)`.
- `semaphore.zig` — World ID Semaphore Groth16 verifier (depth 30), uncompressed and compressed proofs.
- `pbh_nullifier.zig` — external nullifier encoding, UTC date marker, monthly quota check, signal hashing.
- `pbh_abi.zig` — strict `handleAggregatedOps` calldata decoder (`UserOpsPerAggregator[]`, `PBHPayload[]`).
- `pbh_encode.zig` — canonical encoders for PBH bundles and `spendNullifierHashes`.
- `pbh.zig` — PBH classification and validation, `PBHEntryPoint` storage layout, pool priority ordering.
- `pbh_builder.zig` — World ID root window, verified blockspace accounting, nullifier-spend gas.
- `host.zig`, `host_support.zig` — Real-EVM `WorldChainHost` (owned by `src/chains_package.zig`): `execute` for consensus replay, `include` for the builder path with PBH hooks.
- `host_e2e.zig` — End-to-end host tests, including a real two-UserOp World ID bundle.

## Verification

- `zig build test-chains`
- `zig build test-fuzz -Dtest-filter='WorldChain'`
- `zig build fuzz-campaign-chains -Dchain=worldchain -Doptimize=ReleaseSafe -Dstrip=true -- --iters=5000 --threads=4`
- `zig build bench-chain-worldchain`
- `zig build bench-chain-worldchain-bridge -Dcpu=native && cargo run --release --manifest-path bench/chains/worldchain/compare/Cargo.toml`
