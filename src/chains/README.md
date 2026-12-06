# `src/chains`

First-class multi-chain EVM specifications, comptime-optimized `EvmConfig` profiles, and consensus-verified execution hosts for popular EVM networks.

## Architecture

- **`chain_spec.zig`** — Pure comptime chain descriptors (`ChainId`, `ChainFamily`, `BaseFeeSink`, `GasAccountingModel`, `EvmProfile`, `ChainSpec`, `EipOverrideSpec`). Zero parent imports.
- **`registry.zig`** — Lookup of implemented chains by `ChainId` or numeric EIP-155 chain ID, re-exporting Ethereum L1, OP Stack (`src/layer2/optimism/`), Base (`src/layer2/base/`), Arbitrum (`src/layer2/arbitrum/`), and chain-specific L1/sidechain packages.
- **`evm_profiles.zig`** — Comptime `EvmConfig` builder & optimizer (`buildEvmConfig`, `EvmFor`) owned by the `chains` package module (`src/chains_package.zig`). Tailors hardfork, EIP overrides, bytecode/initcode limits, block gas limit, memory limit, system-contract flags, disabled precompiles, dispatch cache, Keccak cache, and JIT thresholds per chain and profile.
- **`host_common.zig`** — Shared L1/sidechain transaction execution host driving real Guillotine `Evm` instances with O(1) `Database` snapshots, EIP-2930/EIP-7702 intrinsic gas & authorization lists, EIP-7623 calldata floors, EIP-7825 gas caps, configurable base-fee sinks (burn or fee collector contract), and strict wei conservation.
- **`polygon/`** — Reference pattern implementation for **Polygon PoS** (`137` mainnet, `80002` Amoy), pinned to `0xPolygon/bor`.
- **`hyperevm/`** — **HyperEVM / Hyperliquid** (`999` mainnet, `998` testnet): dual small/big blocks, burned base and priority fees, MRB precompile repricing, HyperCore read precompiles, and the CoreWriter system contract, pinned to the Hyperliquid docs, `nanoreth`, and live mainnet measurements.
- **`bsc/`** — **BNB Smart Chain** (`56` mainnet, `97` Chapel), pinned to `bnb-chain/bsc`: Pascal through Pasteur, BEP-226 zero base fee, `SystemAddress` fee routing with the BEP-95 `BSCValidatorSet.deposit` system transaction, BEP-336/BEP-657 blob rules, and precompiles `0x64`..`0x69`.
- **`monad/`** — **Monad** (`143` mainnet, `10143` testnet) `MONAD_FOUR`..`MONAD_EIGHT`, pinned to `category-labs/monad` and `category-labs/monad-bft`: gas-limit charging, 128 KiB code, repriced cold access and precompiles, base fee controller, reserve balance, staking precompile `0x1000`.
- **`arc/`** — **Arc (Circle)** (`5042` mainnet, `5042002` testnet) Zero6..Zero9, pinned to `circlefin/arc-node` v0.9.0: native 18-decimal USDC with the 6-decimal ERC-20 interface at `0x3600...0000` running genesis bytecode over the NativeCoinAuthority/NativeCoinControl/SystemAccounting precompiles, whole fee to the block beneficiary, EMA-smoothed base fee from `ProtocolConfig`, transaction-level blocklist, and two Mainnet transaction replays.
- **`tempo/`** — **Tempo** (`4217` mainnet, `42431` Moderato), pinned to `tempoxyz/tempo`: host executes T0 (schedule data T0–T14); TIP-20 stablecoin gas through the fee manager and Fee AMM, TIP-20 / fee manager / nonce manager native precompiles, type `0x76` batched and sponsored transactions with 2D nonces and P256/WebAuthn signers.
- **`ink/`** — **Ink** (`57073` mainnet, `763373` Sepolia), Kraken's OP Stack Superchain L2, pinned to `ethereum-optimism/superchain-registry`: Granite at genesis through Jovian, one-second blocks, Superchain EIP-1559 constants (elasticity 6, denominator 250), and `InkHost`, which runs `src/layer2/executor.zig` (L1 data fee, operator fee, deposits, four fee vaults) over a persistent profile-specialized `Evm`. Karst and Lagoon return `error.UnmodeledInkUpgrade`.
- **`mantle/`** supports Mantle V2 mainnet (5000) and Sepolia (5003), including MNT fee settlement, sponsored transactions, deposits and the Arsia OP Stack rules. [Execution rules and upstream references](mantle/README.md)
- **`op_mainnet/`** — **OP Mainnet** (`10`) and **OP Sepolia** (`11155420`) Bedrock..Jovian, pinned to `ethereum-optimism/superchain-registry` @ `864c1508`: timestamp schedules, the four fee vaults, Fjord FastLZ L1 data fee, operator fee, Jovian DA footprint, `L1Block` attributes and `GasPriceOracle` models, and `OpMainnetHost` over `src/layer2/executor.zig`. Karst and Lagoon are not modeled and fail closed.

## Verification

- `zig build test-chains` — Runs all pure chain unit tests (`src/chains/test_root.zig`, compiled through `src/chains_test_root.zig`) and real-EVM host E2E tests (`src/chains_package.zig`).
- `zig build test-fuzz` / `zig build fuzz-campaign` — Runs chain fuzz invariants (hardfork schedules, EIP-1559 roundtrips, fee conservation, differential config parity).
- `zig build bench-chains` — Runs ReleaseFast multi-config benchmarks with 0-tolerance wei/gas/state parity verification.
