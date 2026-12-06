# `src/chains/tempo`

Tempo (`4217` Mainnet "Presto", `42431` Moderato) execution rules and comptime-optimized `EvmConfig` presets, pinned to [`tempoxyz/tempo`](https://github.com/tempoxyz/tempo) (`crates/hardfork`, `crates/chainspec`, `crates/precompiles`, `crates/primitives/src/transaction`, `crates/evm/src/handler.rs`).

## Scope

`TempoHost` executes the **T0** ruleset (Mainnet genesis to block `4,494,229`). It refuses every other fork at compile time. The pure modules carry schedule and parameter data for T0 through T14.

```text
fork      schedule/params   TempoHost    blocker
T0        yes               yes          opcode 0x4f (see Known gaps)
T1..T6    yes               no           TIP-1000: SSTORE set 250k, CREATE 500k, code deposit 1000/byte
T7..T14   yes               no           TIP-1060 storage credits, TIP-1067 dynamic base fee
```

## Consensus Deviations Modeled

| Rule | Ethereum L1 | Tempo T0 |
| --- | --- | --- |
| Gas currency | ETH balance | No native token. Fee = `ceil(gas * price / 1e12)` units of a 6-decimal TIP-20 stablecoin |
| Fee sink | Base fee burned, tip to proposer | Whole fee to the validator's fee manager ledger; nothing burned |
| Fee token | n/a | tx `fee_token` → `setUserToken` call → `userTokens[payer]` → inferred TIP-20 → PathUSD |
| Fee AMM | n/a | Validator token differs: swap at `0.9970`; liquidity checked before execution |
| Base fee | EIP-1559 | Constant `10 gwei` (T1: `20 gwei`; T7: EIP-1559, 10M target, `[0.6, 12] gwei`) |
| Block gas limit | 36M | `500,000,000`; per-tx cap `16,777,216` (T1A: `30,000,000`) |
| Block time | 12 s | `0.5 s` (Simplex BFT) |
| Value transfer | Allowed | Rejected: `tx.value` and every `call.value` must be zero |
| Tx type `0x76` | n/a | Batched atomic calls, 2D nonces, validity window, fee token, fee sponsor |
| Signatures | secp256k1 | secp256k1, P256 (`+5,000` gas), WebAuthn (`+5,000` + data bytes) |
| Ethereum precompiles | Osaka set | Prague set before T1C: no `P256VERIFY` (`0x100`), EIP-2565 `MODEXP` |
| Native precompiles | n/a | TIP-20 (`0x20C0…` prefix), fee manager (`0xfeec…`), nonce manager (`0x4E4F4E4345…`) |
| Beacon roots, deposits, withdrawals, blobs | Enabled | Disabled |

## Known gaps

Each gap fails loudly unless stated otherwise.

- **Opcode `0x4f`** (millisecond timestamp, T0 through T1B) is not implemented. Guillotine halts on it as an invalid opcode; upstream returns `timestamp * 1000 + millis` for 2 gas. This one is silent.
- **Unmodeled precompiles** return `error.Unmodeled` and abort the transaction with no state change: stablecoin DEX, TIP-20 factory, TIP-403 registry, account keychain, validator config, and the TIP-20 selectors in `abi.tip20.unmodeled` (roles administration, pause, permit, rewards, metadata strings).
- **TIP-403 custom policies** (id `>= 2`) return `error.Unmodeled`. Built-in allow-all (`1`) and reject-all (`0`) are exact.
- **`0x76` fields** `tempo_authorization_list`, `key_authorization` and keychain signatures are not representable in `TempoTx`. EIP-7702 transactions return `error.AuthorizationListNotModeled`.
- **Block level**: system transactions, subblocks and payment-lane accounting are not executed. `tx.isPayment` classifies only.
- **Not differentially tested against a Tempo node.** Gas of the native precompiles follows the upstream storage metering by source reading; the Rust comparator is an independent reimplementation over `revm`, not the upstream client.

## Modules

- `hardforks.zig` — `TempoChain`, `TempoSpecId`, Mainnet and Moderato schedules, per-fork gas and nonce parameters.
- `system_contracts.zig` — Precompile, token and predeploy addresses; TIP-20 prefix; activation table.
- `eip1559.zig` — Constant base fees and the T7 dynamic formula.
- `fees.zig` — Gas-to-token conversion, Fee AMM math, exact settlement.
- `storage.zig` — `State` interface and the metered `Ctx` (Osaka prices, no refunds before T4).
- `abi.zig` — Selectors, events, custom errors, non-strict calldata decoding.
- `tip20.zig` — TIP-20 precompile: transfers, allowances, mint, burn, rewards bookkeeping, fee transfers.
- `fee_manager.zig`, `fee_amm.zig` — Fee collection, token preferences, `mint` / `burn` / `rebalanceSwap`.
- `nonce.zig` — 2D nonces and the expiring-nonce ring (T1+).
- `rlp_hash.zig`, `signature.zig`, `tx.zig` — `0x76` signing hashes, signature verification, validation, intrinsic gas.
- `precompiles.zig` — Ethereum precompile set per fork and native precompile routing.
- `config.zig` — `TempoConfig` and `chainSpec(chain, spec)`.
- `host.zig`, `host_support.zig` — Real-EVM `TempoHost` (owned by `src/chains_package.zig`); E2E tests in `host_test.zig`.
