# `src/layer2`

Base, OP Stack and Arbitrum Layer 2 execution rules running on fork-configured Guillotine `Evm` instances (Bedrock through Base Denim mainnet tip).

## Modules

- **`layer2_config.zig`** — Comptime `Layer2Config` (`none | optimism | base | arbitrum`) so L1-only builds compile out all L2 code at zero cost.
- **`mod.zig`** — Public module exports re-exported from `src/root.zig` as `layer2`.
- **`executor.zig`** — Transaction boundary handling deposits, L1 data fees, operator fees, nonces, automatic `L1Block` state loading (`executeFromState`/`executeBaseFromState`), and host contracts.
- **`evm_host.zig`** — Real EVM host driving `Evm.inner_call` across Bedrock through Base Denim mainnet tip (including Azul/Osaka EIP-7825 gas caps exempting deposits and EIP-7951 P256VERIFY, Beryl/Cobalt/Denim stateful native precompiles via `Evm.setStatefulPrecompileDispatcher`, EIP-2930 access lists, EIP-7702 authorizations on Isthmus+, fee-vault settlement, Canyon transitions, and EIP-7623 floors).
- **`optimism/`** — OP Stack hardfork schedule (Bedrock–Jovian), DA footprint, FastLZ L1 cost, deposits, and system rules ([optimism/README.md](./optimism/README.md)).
- **`base/`** — Base Mainnet (`8453`) and Sepolia (`84532`) activation timestamps (through Denim mainnet tip), fee settlement, precompile overrides, full 25-contract predeploy registry (`predeploys.zig`), irregular fork transitions (`transitions.zig`: Canyon CREATE2 deployer + Denim 200 ms `BaseTimeSchedule`), and `native/` stateful precompiles ([base/README.md](./base/README.md)).
- **`arbitrum/`** — Arbitrum One (`42161`), Sepolia (`421614`) and Nova (`42170`): ArbOS versions, L1→L2 address aliasing, the ArbOS state model, the eight ArbOS precompiles, the 2D gas model, the six Arbitrum transaction types, and a real-EVM host (`arbitrum/host.zig`, reached as `evm_host.arbitrum_host`; [arbitrum/README.md](./arbitrum/README.md)).
- **`test_root.zig`** — Aggregator for `zig build test-layer2`.

## Arbitrum

| File | Contents |
| --- | --- |
| `chain_config.zig` | `ArbitrumChain`, `ArbOsVersion` (11, 20 Atlas, 31/32 Bianca, 40 Callisto), precompile addresses, `applyL1ToL2Alias`, `retryableEscrowAddress` |
| `arbos_state.zig`, `arbos_types.zig` | `ArbOsState` with a snapshot/rollback journal: pricing, block numbers and hashes, address table, retryable tickets, scheduled redeems, L2→L1 sends, statistics |
| `gas_model.zig` | Poster units and poster gas, fee settlement, Nitro's exponential backlog base fee (`updatePricingModel`) |
| `precompiles.zig` | Router for `0x64`–`0x6f` and the `RuntimePrecompileOverride` adapter; P256VERIFY from ArbOS 31 |
| `precompiles_sys.zig` | ArbSys `0x64`, ArbInfo `0x65`, ArbosTest `0x69`, ArbStatistics `0x6f` |
| `precompiles_table.zig` | ArbAddressTable `0x66` |
| `precompiles_ops.zig` | ArbGasInfo `0x6c`, ArbAggregator `0x6d`, ArbRetryableTx `0x6e` |
| `transactions.zig` | Type bytes `0x64`, `0x65`, `0x66`, `0x68`, `0x69`, `0x6a` and their aliasing, poster-fee and nonce rules |
| `host.zig`, `host_frame.zig`, `host_test.zig` | `Host.execute`: user transactions and the six Arbitrum types over Guillotine's `Evm`, with end-to-end tests |

The host passes the caller, value and static flag to ArbOS precompiles at each call depth. When a nested call reverts, the host rolls back its ArbOS changes. For example, a reverted child registration leaves the address table unchanged for its parent. See [the call-frame bridge](arbitrum/host_frame.zig) and [the nested rollback test](arbitrum/host_test.zig).

Limits of the Arbitrum host:

- **Call types.** The dispatcher halts `DELEGATECALL` and `CALLCODE` to ArbOS precompiles. Static calls must respect the read-only flag.
- **L1 poster fees are estimates.** [Guillotine](arbitrum/gas_model.zig) compresses the supplied transaction envelope with Brotli at the configured level and counts 16 units per compressed byte. An empty envelope costs zero units. Pinned [Nitro pricing](https://github.com/OffchainLabs/nitro/blob/ccc5c828d9ea22f161efc784bac4d4a6559b7e59/arbos/l1pricing/l1pricing.go#L517-L552) compresses the serialized transaction with Brotli at the supplied level. The estimation path in Nitro also pads units when the message lacks a transaction. Guillotine omits that padding and adds a configurable per-unit reward (zero by default). The estimation error has not been measured.
- **Precompile gas costs are this module's own constants,** not Nitro's storage-access burn.
- **Not modeled:** batch-posting reports and L1 pricer updates, the infra fee account, retryable reaping on timeout, Stylus, and internal transactions other than `startBlock`.

## Invariants

- Every fee and state-transition formula matches `op-revm` (OP Stack) and `base/base` (Base). For the configured chain IDs and ArbOS versions, the `arbChainID()` and `arbOSVersion()` methods follow the [pinned Nitro implementation](https://github.com/OffchainLabs/nitro/blob/ccc5c828d9ea22f161efc784bac4d4a6559b7e59/precompiles/ArbSys.go#L61-L69). Broader compatibility with Nitro fixtures remains unverified.
- Unmodeled future Base upgrades (`Everest`) return `error.UnmodeledBaseUpgrade` when scheduled instead of silently falling back to Denim.
- `evm_host.zig` stays its own test artifact (never imported from `mod.zig` or `test_root.zig`). Run `zig build test-layer2` from repository root.
