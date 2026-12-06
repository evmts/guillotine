# `src/chains/bsc`

BNB Smart Chain (`56` Mainnet, `97` Chapel) execution rules and comptime-optimized `EvmConfig` presets, pinned to [`bnb-chain/bsc`](https://github.com/bnb-chain/bsc) commit `26d60afe34077c39b428c79a51f1e3b4dfb669d7` (`params/config.go`, `params/protocol_params.go`, `core/state_transition.go`, `core/vm/contracts.go`, `core/vm/contracts_lightclient.go`, `consensus/parlia/parlia.go`, `consensus/misc/eip1559`, `consensus/misc/eip4844`) and [`bnb-chain/bsc-genesis-contract`](https://github.com/bnb-chain/bsc-genesis-contract) commit `84641812a013eda1593e058aeed4dc116c7746eb` (`BSCValidatorSet.sol`).

## Fork Schedule (Unix seconds)

| Spec | Ethereum fork | Mainnet (`56`) | Chapel (`97`) |
| --- | --- | ---: | ---: |
| `PASCAL` | Prague | `1742436600` | `1740452880` |
| `LORENTZ` | Prague | `1745903100` | `1744097580` |
| `MAXWELL` | Prague | `1751250600` | `1748243100` |
| `FERMI` | Prague | `1768357800` | `1762741500` |
| `MENDEL` | Osaka | `1777343400` | `1774319400` |
| `PASTEUR` (default) | Osaka | `1787625000` | `1784601000` |
| Jenner (not modeled) | Osaka | `1796697000` | `1793241000` |

`Schedule.specAt` returns `error.PrePascalTimestamp` before Pascal and `error.JennerNotSupported` from Jenner (BEP-706 adds the stateful CAS20 precompile family and `0x70`, which this package does not implement).

## Consensus Deviations Modeled

| Rule | Ethereum L1 | BSC |
| --- | --- | --- |
| Base fee (BEP-226) | EIP-1559 formula, burned | Always `0`; `BscHost` rejects a block with a nonzero base fee |
| Transaction fee recipient | Header coinbase | Parlia `SystemAddress` `0xffff...fffe`; `COINBASE` stays the validator |
| Block fee distribution | None | `distributeIncoming`: sweep `SystemAddress` into the zero-gas-price system transaction `BSCValidatorSet.deposit(validator)` from the coinbase, then bump the coinbase nonce |
| BEP-95 burn | None | Inside `BSCValidatorSet.deposit`: `burnRatio / 10000` (initially 10%) to `0x...dEaD`, `systemRewardRatio / 10000` (initially 1/16) to SystemReward. `fees.splitBlockFees` mirrors the contract arithmetic |
| Block gas limit | Protocol-voted | Validator-voted within `parent / 256` (before Lorentz) or `parent / 1024`; `140000000` is the highest mainnet value and sizes the EVM, `55000000` is today's miner default |
| Block interval | 12 s | `3000` -> `1500` (Lorentz) -> `750` (Maxwell) -> `450` ms (Fermi) |
| Blobs (BEP-336) | Target/max grows per fork, blob fee burned | Target 3 / max 6 on every fork, no EIP-7918, blob fee credited to `SystemAddress` |
| Blob-eligible blocks (BEP-657) | Every block | From Mendel only `number % 5 == 0`; other blocks inherit excess blob gas |
| Beacon roots, deposits, withdrawals | Enabled | Disabled; EIP-2935 history storage stays enabled |
| `P256VERIFY` (`0x100`) | Osaka, `6900` gas | Pascal at `3450` gas, `6900` from Mendel |
| Precompiles `0x64`..`0x69` | None | See below |

## Precompiles

| Address | Name | Gas | Module |
| --- | --- | --- | --- |
| `0x64` | Tendermint v0.31 header validate | `3000`; deprecated (always fails) from Pasteur | `tendermint/` |
| `0x65` | IAVL / ICS23 Merkle proof validate | `3000`; deprecated (always fails) from Pasteur | `tendermint/` |
| `0x66` | BLS12-381 signature verify | `1000 + 3500 * keys` | `bls_signature.zig` |
| `0x67` | CometBFT light block validate | `3000`; `3000 + 16 * len` and unique validators from Pasteur | `cometbft/` |
| `0x68` | Parlia double-sign evidence | `10000` | `double_sign.zig` |
| `0x69` | Tendermint secp256k1 signature verify | `3000` | `precompiles.zig` |

geth distinguishes two failure classes. `ErrExecutionReverted` (malformed `0x66` input, undecodable `0x68` evidence) charges only the required gas; every other error burns all gas of the call. `BscHost` installs a dispatcher for `0x66` and `0x68` that keeps this distinction. The comptime precompile table used without `BscHost` burns all gas on both classes.

## Not Modeled

- Jenner (BEP-706) and later forks.
- `ErrCoinbaseAsContract`: geth refuses to run code at the block coinbase address. Reachable only when a validator's signing account carries code (an EIP-7702 delegation).
- Blob transactions (type `0x03`) in `host_common`; `blobs.zig` covers the header and fee rules.
- `0x64` multisig validator keys nested more than 32 levels deep are rejected (Go has no fixed bound).
- Parlia consensus itself (validator set, seals, fast finality votes, slashing system transactions).

## Modules

- `hardforks.zig` — `BscChain`, `BscSpecId`, Mainnet and Chapel schedules, per-fork parameters.
- `system_contracts.zig` — `0x1000`..`0x1008`, `0x2000`..`0x2007`, `0x3000`, `SystemAddress`, burn address, `deposit(address)` calldata.
- `eip1559.zig` — BEP-226 zero base fee and Parlia gas-limit bounds.
- `blobs.zig` — BEP-336 blob schedule, BEP-657 eligible blocks, excess blob gas, blob base fee.
- `fees.zig` — transaction fee settlement and the BEP-95 `deposit` split with exact `u256` conservation.
- `outcome.zig`, `rlp_view.zig`, `secp256k1.zig` — precompile exit classes, strict RLP reader, libsecp256k1-compatible recovery.
- `precompiles.zig`, `bls_signature.zig`, `double_sign.zig`, `tendermint/`, `cometbft/` — precompile set per spec.
- `config.zig` — `BscConfig` and `chainSpec(chain, spec_id)`.
- `host.zig` — real-EVM `BscHost` (owned by `src/chains_package.zig`) with user transactions, `distributeIncoming`, and E2E tests.
