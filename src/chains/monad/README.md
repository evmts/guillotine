# `src/chains/monad`

Monad (`143` Mainnet, `10143` Testnet) execution rules and comptime-optimized `EvmConfig` presets, pinned to [`category-labs/monad`](https://github.com/category-labs/monad) at `616b7439` (`category/vm/evm/traits.hpp`, `category/execution/monad/`) and [`category-labs/monad-bft`](https://github.com/category-labs/monad-bft) at `d0087660` (`monad-tfm/src/base_fee.rs`, `monad-chain-config/src/revision.rs`, `monad-eth-block-policy/src/validation.rs`).

## Revisions

`chainSpec(chain, rev)` builds `MONAD_FOUR` through `MONAD_EIGHT` (Prague). `MAINNET_SPEC` is `MONAD_EIGHT`, which ran on Mainnet from 2025-11-20 to 2026-03-19.

| Revision | Mainnet activation | Base fork | Built here | Why not |
| --- | --- | --- | --- | --- |
| `MONAD_FOUR`..`MONAD_SIX` | Testnet only / 2025-11-04 | Prague | yes | |
| `MONAD_SEVEN` | 2025-11-07 | Prague | yes | |
| `MONAD_EIGHT` | 2025-11-20 | Prague | yes | |
| `MONAD_NINE` | 2026-03-19 | Osaka | **no**, compile error | MIP-3 (memory costs `words / 2` gas, 8 MiB bound over the call stack) and MIP-4 (reserve balance precompile `0x1001`) are not in the EVM core |
| `MONAD_TEN` | 2026-09-02 | Osaka | **no**, compile error | MIP-8 (page-encoded storage: `SSTORE` costs 100 + 2,800 per first page write + 17,000 per page growth, no refunds) is not in the EVM core |

Mainnet runs `MONAD_TEN` today. `MonadConfig.atTimestamp` returns `error.UnsupportedRevision` for a timestamp in the `MONAD_NINE` or `MONAD_TEN` era.

## Consensus Deviations Modeled

| Rule | Ethereum L1 | Monad (`MONAD_EIGHT`) |
| --- | --- | --- |
| Gas charged | `gas_used`, unused gas refunded | `gas_limit` (`charges_gas_limit`): no refund, receipt gas is the limit |
| Base fee | Burned | Burned; tip `gas_limit * priority fee` to the block beneficiary |
| Max deployed code size | `24,576` B | `131,072` B (128 KiB, `MONAD_TWO`+) |
| Max initcode size | `49,152` B | `262,144` B (256 KiB, `MONAD_FOUR`+) |
| Cold account access | `2,600` | `10,100` (`MONAD_SEVEN`+) |
| Cold storage access (`SLOAD`, `SSTORE` surcharge) | `2,100` | `8,100` (`MONAD_SEVEN`+) |
| `ECRECOVER` / BN254 `ADD` / `MUL` / `PAIRING` / `BLAKE2F` / `POINT_EVALUATION` | 3,000 / 150 / 6,000 / 45,000 + 34,000k / 1 per round / 50,000 | x2 / x2 / x5 / x5 / x2 / x4 (`MONAD_SEVEN`+) |
| `P256VERIFY` (`0x0100`) | Osaka | `MONAD_FOUR`+, 6,900 gas |
| Transaction gas cap | 16,777,216 (EIP-7825) | 30,000,000 (`TFM_MAX_GAS_LIMIT`) |
| Block gas limit | 36M | 150M, 200M from 2025-11-04, 150M from 2026-07-23 |
| Base fee controller | EIP-1559, 50% target | 80% target, variance-damped exponential step, 100 gwei floor |
| Sender balance check | `gas_limit * max_fee + value` | `gas_limit * effective price`; an unfunded value fails the call |
| Reserve balance | none | EOAs and delegated accounts keep `min(10 MON, balance)`; a violating transaction is reverted |
| `CREATE` in a delegated EOA | allowed | halts the frame |
| Staking | deposit contract | stateful precompile `0x1000` + system transactions from `0x6f49...DC9e` |
| EIP-4844 blob transactions | Cancun+ | none (opcodes and `0x0A` stay) |

## Not Modeled

- `MONAD_NINE` and `MONAD_TEN` (table above).
- Block-level work: EIP-2935 history system call, block reward bounds beyond the 25 MON cap, consensus static validation of signatures and transaction encoding.
- `MinimalEvm` (the tracer sidecar) does not model the `CREATE`-in-delegated halt; every Monad profile runs with the tracer disabled.
- EIP-7708 native-transfer logs of the staking contract (Amsterdam only upstream).

## Modules

- `hardforks.zig` — `MonadChain`, `MonadRevision`, Mainnet & Testnet timestamp schedules, per-revision parameters.
- `base_fee.zig` — TFM base fee controller (`next`, `verify`, `fakeExponential`).
- `fees.zig` — cold access prices and gas-limit fee settlement with exact wei conservation.
- `precompiles.zig` — pricing version 1 precompile wrappers, `P256VERIFY`, stateful precompile addresses.
- `reserve.zig` — reserve balance thresholds and the sender dip rule.
- `system.zig` — system sender, staking system call selectors, calldata encoders, static validation.
- `staking/` — the staking contract: selector dispatch, ABI, storage layout, delegation accounting, BLS and secp256k1 checks, system calls.
- `config.zig` — `MonadConfig` and `chainSpec(chain, rev)`.
- `host.zig` — real-EVM `MonadHost` (owned by `src/chains_package.zig`): user transactions, staking dispatch, reserve balance, system transactions. Tests in `host_test.zig`.
