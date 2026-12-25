# `src/chains`

First-class multi-chain EVM specifications, comptime-optimized `EvmConfig` profiles, and consensus-verified execution hosts for popular EVM networks.

## Architecture

- **`chain_spec.zig`** — Pure comptime chain descriptors (`ChainId`, `ChainFamily`, `BaseFeeSink`, `GasAccountingModel`, `EvmProfile`, `ChainSpec`, `EipOverrideSpec`). Zero parent imports.
- **`registry.zig`** — Lookup of implemented chains by `ChainId` or numeric EIP-155 chain ID, re-exporting Ethereum L1, OP Stack (`src/layer2/optimism/`), Base (`src/layer2/base/`), Arbitrum (`src/layer2/arbitrum/`), and chain-specific L1/sidechain packages.
- **`evm_profiles.zig`** — Comptime `EvmConfig` builder & optimizer (`buildEvmConfig`, `EvmFor`) owned by the `chains` package module (`src/chains_package.zig`). Tailors hardfork, EIP overrides, bytecode/initcode limits, block gas limit, memory limit, system-contract flags, disabled precompiles, dispatch cache, Keccak cache, and JIT thresholds per chain and profile.
- **`host_common.zig`** — Shared L1/sidechain transaction execution host driving real Guillotine `Evm` instances with O(1) `Database` snapshots, EIP-2930/EIP-7702 intrinsic gas & authorization lists, EIP-7623 calldata floors, EIP-7825 gas caps, configurable base-fee sinks (burn or fee collector contract), and strict wei conservation.
- **`polygon/`** — Reference pattern implementation for **Polygon PoS** (`137` mainnet, `80002` Amoy), pinned to `0xPolygon/bor`.
- **`hyperevm/`** — **HyperEVM / Hyperliquid** (`999` mainnet, `998` testnet): dual small/big blocks, burned base and priority fees, MRB precompile repricing, HyperCore read precompiles, and the CoreWriter system contract, pinned to the Hyperliquid docs, `nanoreth`, and live mainnet measurements.
- **`avalanche/`** — **Avalanche C-Chain** (`43114` mainnet, `43113` Fuji), pinned to `ava-labs/coreth`: Etna/Granite/Cancun/Prague, ACP-176 dynamic gas pricing, Warp precompile, and native minter/fee manager interfaces.
- **`bsc/`** — **BNB Smart Chain** (`56` mainnet, `97` Chapel), pinned to `bnb-chain/bsc`: Pascal through Pasteur, BEP-226 zero base fee, `SystemAddress` fee routing with the BEP-95 `BSCValidatorSet.deposit` system transaction, BEP-336/BEP-657 blob rules, and precompiles `0x64`..`0x69`.
- **`monad/`** — **Monad** (`143` mainnet, `10143` testnet) `MONAD_FOUR`..`MONAD_EIGHT`, pinned to `category-labs/monad` and `category-labs/monad-bft`: gas-limit charging, 128 KiB code, repriced cold access and precompiles, base fee controller, reserve balance, staking precompile `0x1000`.
- **`robinhood/`** — **Robinhood Chain** (`4663`), extending `src/layer2/arbitrum/`: ArbOS 51/60/61, `803`-gas `ArbSys`, vendored Nitro Brotli-0 encoder (`lib/nitro-brotli/`), and signed mainnet RWA/NVDA token execution fixtures.
- **`plasma/`** — **Plasma** (`9745` mainnet, `9746` testnet): Prague from genesis, 36M block gas, XPL gas, zero blob schedule, and relayer/paymaster USDT0 fee models.
- **`arc/`** — **Arc (Circle)** (`5042` mainnet, `5042002` testnet) Zero6..Zero9, pinned to `circlefin/arc-node` v0.9.0: native 18-decimal USDC with the 6-decimal ERC-20 interface at `0x3600...0000` running genesis bytecode over the NativeCoinAuthority/NativeCoinControl/SystemAccounting precompiles, whole fee to the block beneficiary, EMA-smoothed base fee from `ProtocolConfig`, transaction-level blocklist, and two Mainnet transaction replays.
- **`tempo/`** — **Tempo** (`4217` mainnet, `42431` Moderato), pinned to `tempoxyz/tempo`: host executes T0 (schedule data T0–T14); TIP-20 stablecoin gas through the fee manager and Fee AMM, TIP-20 / fee manager / nonce manager native precompiles, type `0x76` batched and sponsored transactions with 2D nonces and P256/WebAuthn signers.
- **`flare/`** — **Flare** (`14` mainnet): Coreth-derived EVM with `partition_storage`, FLR gas, enshrined `ContractRegistry`, FTSO/FDC/FAssets system contracts, and gateway/native asset precompiles.
- **`gnosis/`** — **Gnosis Chain** (`100` mainnet, `10200` Chiado): xDAI gas, 5s blocks, 17M block gas, EIP-1559 fee collector (`0x1559...`), Pectra/Osaka + blobs.
- **`cronos/`** — **Cronos** (`25` mainnet, `338` testnet): Ethermint/Cosmos EVM, CRO gas, Cosmos/IBC native precompile hooks (`0x64..0x66`).
- **`ink/`** — **Ink** (`57073` mainnet, `763373` Sepolia), Kraken's OP Stack Superchain L2, pinned to `ethereum-optimism/superchain-registry`: Granite at genesis through Jovian, one-second blocks, Superchain EIP-1559 constants (elasticity 6, denominator 250), and `InkHost`, which runs `src/layer2/executor.zig` (L1 data fee, operator fee, deposits, four fee vaults) over a persistent profile-specialized `Evm`. Karst and Lagoon return `error.UnmodeledInkUpgrade`.
- **`mantle/`** — **Mantle** (`5000` mainnet, `5003` Sepolia): MNT fee settlement, sponsored transactions, deposits, and Arsia OP Stack rules ([execution rules and upstream references](mantle/README.md)).
- **`op_mainnet/`** — **OP Mainnet** (`10`) and **OP Sepolia** (`11155420`) Bedrock..Jovian, pinned to `ethereum-optimism/superchain-registry` @ `864c1508`: timestamp schedules, the four fee vaults, Fjord FastLZ L1 data fee, operator fee, Jovian DA footprint, `L1Block` attributes and `GasPriceOracle` models, and `OpMainnetHost` over `src/layer2/executor.zig`. Karst and Lagoon are not modeled and fail closed.
- **`worldchain/`** — **World Chain** (`480` mainnet, `4801` Sepolia), an OP Stack Superchain L2 extending `src/layer2/optimism/`, pinned to `superchain-registry` and `worldcoin/world-chain` v2.9.0: Ecotone through Jovian timestamps, two-second blocks, four-vault OP Stack fees, and Priority Blockspace for Humans (strict `handleAggregatedOps` decoding, monthly World ID nonce quota, depth-30 Semaphore proof verification, seven-day root window, 70% verified blockspace, `spendNullifierHashes`). Karst fails closed.
- **`xlayer/`** — **X Layer** (`196` mainnet, `1952` testnet), pinned to `okx/xlayer-reth` and extending `src/layer2/optimism/`: OKX OP Stack L2 with native OKB gas, Isthmus at the re-genesis block `42,810,021` and Jovian at `1764691201`, one-second blocks at 210M gas, the four OP Stack fee vaults, OKB-minting deposits, and base-fee vectors from Mainnet headers.

## Opcode `0x44`

Set `Block.difficulty` and `Block.prev_randao` from the block header. On BSC, Polygon, Avalanche and Flare, `0x44` returns `difficulty` at every fork, because those networks never took it from a beacon chain (`ChainSpec.prevrandao_is_difficulty`). Every other chain host returns `prev_randao` from the Merge on.

## Verification

- `zig build test-chains` — Runs all pure chain unit tests (`src/chains/test_root.zig`, compiled through `src/chains_test_root.zig`) and real-EVM host E2E tests (`src/chains_package.zig`).
- `zig build test-fuzz` / `zig build fuzz-campaign` — Runs chain fuzz invariants (hardfork schedules, EIP-1559 roundtrips, fee conservation, differential config parity).
- `zig build bench-chains` — Runs ReleaseFast multi-config benchmarks with 0-tolerance wei/gas/state parity verification.
