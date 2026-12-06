# `src/layer2/arbitrum`

Experimental Arbitrum Nitro / ArbOS execution module and real-EVM host for **Arbitrum One** (`42161`), **Arbitrum Sepolia** (`421614`), and **Arbitrum Nova** (`42170`).

## Modules

- **`chain_config.zig`** — `ArbitrumChain`, `ArbOsVersion` (11, 20 Atlas, 31/32 Bianca, 40 Callisto), precompile addresses, `applyL1ToL2Alias` / `undoL1ToL2Alias`, and `retryableEscrowAddress`.
- **`arbos_state.zig`**, **`arbos_types.zig`** — `ArbOsState` with snapshot/rollback journaling for pricing, block numbers/hashes, address table, retryable tickets, scheduled redeems, L2→L1 sends, and statistics.
- **`gas_model.zig`** — 2D gas model: poster units, poster gas estimates, fee settlement, and exponential backlog base-fee updates.
- **`precompiles.zig`**, **`precompiles_sys.zig`**, **`precompiles_table.zig`**, **`precompiles_ops.zig`** — Router and implementations for `ArbSys` (`0x64`), `ArbInfo` (`0x65`), `ArbAddressTable` (`0x66`), `ArbosTest` (`0x69`), `ArbGasInfo` (`0x6c`), `ArbAggregator` (`0x6d`), `ArbRetryableTx` (`0x6e`), and `ArbStatistics` (`0x6f`), plus `P256VERIFY` from ArbOS 31.
- **`abi.zig`** — ABI helpers for ArbOS precompiles.
- **`transactions.zig`** — Arbitrum transaction types `0x64`, `0x65`, `0x66`, `0x68`, `0x69`, `0x6a`.
- **`host.zig`**, **`host_frame.zig`**, **`host_test.zig`** — `Host.execute` driving Guillotine's `Evm` with end-to-end tests.
- **`mod.zig`** — Public exports re-exported under `evm.layer2.arbitrum`.

## Status & Known Limits

See [`../README.md`](../README.md) for the authoritative experimental status, network reconciliation rules (checked by `.smithers/docs/arbitrum-networks.mjs`), and known limits (nested state-changing precompile calls, L1 poster-fee LZ77 estimation vs Nitro Brotli, and unmodeled Nitro features).
