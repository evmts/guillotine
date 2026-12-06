# `src/chains/plasma`

Plasma (`9745` Mainnet, `9746` Testnet) execution rules and comptime-optimized `EvmConfig` presets. Plasma runs stock [`paradigmxyz/reth`](https://github.com/paradigmxyz/reth) under PlasmaBFT, so the EVM is Ethereum Prague. Constants are pinned to [`PlasmaLaboratories/node-templates`](https://github.com/PlasmaLaboratories/node-templates) (`config/{mainnet,testnet}/genesis.json`), [docs.plasma.org](https://docs.plasma.org/docs/plasma-chain/network-information/plasma-contracts.md), [docs.usdt0.to](https://docs.usdt0.to), and live `eth_config` / `eth_getBlockByNumber` on `rpc.plasma.to` (checked 2026-12-06).

## Consensus Rules Modeled

| Rule | Ethereum L1 | Plasma |
| --- | --- | --- |
| Execution fork | Osaka | Prague from block 0 / time 0; no `osakaTime` (no `CLZ`, no `P256VERIFY`, no EIP-7825 cap) |
| Native gas token | ETH | XPL, 18 decimals |
| Block gas limit / time | 60M / 12 s | `36,000,000` / ~1 s (PlasmaBFT) |
| EIP-1559 | Elasticity 2, denominator 8, burn | Identical; initial base fee 1 gwei, no minimum (live base fee ~7 wei) |
| Priority fee | Block proposer | Header beneficiary (`0x…0a11b005` on mainnet) |
| EIP-4844 blobs | 6 target / 9 max (Prague) | `blobSchedule` target `0`, max `0`: every blob transaction is invalid; `BLOBBASEFEE` reads `1` |
| Precompiles | `0x01`..`0x11` + `0x100` | `0x01`..`0x11` (KZG `0x0A` stays); none added, none removed |
| System contracts | EIP-4788, 2935, 6110, 7002, 7251 | Same genesis predeploys |

## Paymaster Lanes (Host Model, Not Consensus)

Plasma's zero-fee USDT0 transfers are served by a Plasma Foundation relayer that submits signed USDT0 authorizations and pays the XPL gas. Custom gas tokens are documented as in development. Neither is an execution-client rule, and Plasma publishes no paymaster address, selector list, gas cap, rate limit, token whitelist, or oracle. `PlasmaHost` therefore takes those as configuration and enforces them exactly:

| Lane | Entry point | Who pays XPL gas | Sender pays |
| --- | --- | --- | --- |
| `standard` | `execute` | Sender | `gas_used * (base_fee + tip)` XPL |
| `sponsored_zero` | `executeSponsored` | Paymaster | Zero XPL (`BaseFeeSink.sponsored_zero`) |
| Gas token | `executeWithGasToken` | Paymaster | `ceil(xpl_spent * rate / 10^18)` token units |

The sponsored lane admits only `transfer`, `transferFrom`, `permit`, and EIP-3009 `transferWithAuthorization` on the configured token, with zero value, canonical calldata, a per-call gas cap, and a per-sender call count per rolling window. The window ledger lives in the paymaster account's storage, so it rolls back with the transaction. The gas-token lane's two token calls (`transferFrom` pull, `transfer` refund) run as zero-gas system calls and are not billed.

## Modules

- `hardforks.zig` — `PlasmaChain`, `PlasmaSpecId`, Prague-at-genesis schedules, gas limit, block time.
- `system_contracts.zig` — USDT0, WXPL, Multicall3, Permit2, EntryPoint, Prague predeploy, and beneficiary addresses.
- `eip1559.zig` — `calcParentGasTarget`, `calcBaseFee`, `verifyBaseFee`.
- `fees.zig` — Standard and sponsored-lane fee settlement with exact `u256` wei conservation.
- `paymaster.zig` — Sponsored-call classification, `Policy` validation, and the `RateWindow` ledger.
- `gas_token.zig` — Quote validation, round-up token cost, and prepay / charge / refund settlement.
- `precompiles.zig` — Prague precompile set (no overrides, none disabled).
- `config.zig` — `PlasmaConfig`, zero `BLOB_SCHEDULE`, and the `chainSpec(chain, spec_id)` builder.
- `host.zig` — Real-EVM `PlasmaHost` (owned by `src/chains_package.zig`) with the three fee lanes.
- `host_e2e.zig` — E2E tests for the lanes, Prague rules, and 3-profile parity.
