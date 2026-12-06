# `src/chains/arc`

Arc (Circle) (`5042` Mainnet, `5042002` Testnet) execution rules and comptime-optimized `EvmConfig` presets, pinned to [`circlefin/arc-node`](https://github.com/circlefin/arc-node) v0.9.0 (`69280c04`): `crates/execution-config/src/{hardforks,chainspec,gas_fee,protocol_config,native_coin_control}.rs`, `crates/evm/src/{handler,executor}.rs`, `crates/precompiles/src/{helpers,native_coin_authority,native_coin_control,system_accounting,precompile_provider}.rs`, `assets/mainnet/genesis.json`. arc-node pins revm `43.0.3`.

Two host tests replay real Mainnet transactions (blocks `34,927,732` and `34,927,709`) from their pre-state and match the on-chain gas used (`48,950`, `42,694`), logs and post-balances exactly.

## Consensus Deviations Modeled

| Rule | Ethereum L1 | Arc |
| --- | --- | --- |
| Native coin | ETH | USDC, 18 decimals at the EVM layer |
| ERC-20 view of the native coin | None | `FiatTokenProxy` + `NativeFiatTokenV2_2` at `0x3600…0000` (Solidity, in genesis), 6 decimals: `amount * 10^12` exact on the way in, `balance / 10^12` floored on the way out |
| Native-coin precompiles | None | NativeCoinAuthority `0x1800…00` (`mint`, `burn`, `transfer`, `totalSupply`), NativeCoinControl `0x1800…01` (blocklist), SystemAccounting `0x1800…02`; callable for writes only by `0x3600…0000` / `SYSTEM_ADDRESS` |
| Native transfer log | None before Amsterdam | `Transfer(from, to, amount)` from `0xff…fe` for every precompile movement (18 decimals), ahead of the token's 6-decimal `Transfer` |
| Fee recipient | Base fee burned, tip to proposer | Base fee **and** tip to the block beneficiary (the proposer's fee recipient); nothing burned; beneficiary must be nonzero and not blocklisted |
| Base fee | EIP-1559 on raw parent gas used | EIP-1559 on EMA-smoothed gas used (`alpha` 20%), `kRate` 200 bp, target 50%, clamped to `ProtocolConfig` `[20 gwei, 20,000 gwei]` then chainspec `[1 wei, 20,000 gwei]`; carried in the 8-byte header `extra_data` |
| Fee parameters | Protocol constants | `ProtocolConfig.feeParams()` at `0x3600…0001`, each bounded by the chainspec with a default fallback |
| Blocklist | None | Blocklisted sender, or blocklisted recipient of value, makes the transaction invalid; the check warms NativeCoinControl and the slots it reads. Zero9 adds the CREATE address |
| Blob transactions / KZG `0x0A` | Cancun+ | Blob transactions rejected; KZG precompile **stays enabled** (arc-node keeps revm's full Osaka set) |
| Block gas limit / tx gas cap | 36M / 16,777,216 | 30M from `ProtocolConfig` within `[10M, 200M]` / 16,777,216 (EIP-7825) |
| Block time, `PREVRANDAO` | 12 s, beacon randomness | 0.5 s Malachite BFT, `0` |
| L1 beacon / deposits / withdrawals | Enabled | Disabled; only the EIP-2935 history call runs |

## Hardforks

`Schedule.specAt(timestamp)` returns `error.PreZero6Timestamp` before Zero6: arc-node v0.9.0 removed every pre-Zero6 code path. Every supported fork runs revm Osaka.

| Fork | Mainnet | Testnet | Modeled change |
| --- | --- | --- | --- |
| Zero6 | genesis `1778544000` | `1779894517` | Baseline |
| Zero7 | `1789052400` | `1781791200` | CallFrom registered (not executed, see below) |
| Zero8 | `1789052400` | `1788447600` | Delegatecall into a stateful precompile pays the 200-gas penalty; a precompile debit may empty an account |
| Zero9 | `1797346800` | `1796655600` | Value-bearing CREATE to a blocklisted address is invalid; Ed25519 registered (not executed) |

## Not Modeled

`ArcHost.execute` returns an error rather than a result Arc would not produce:

- **CallFrom `0x1800…03` (Zero7), SLH-DSA `0x1800…04`, Ed25519 `0x1800…06` (Zero9)**: a transaction that calls one fails with `error.ArcPrecompileNotModeled`. Zero9 is therefore incomplete; `ArcSpecId.DEFAULT` is Zero8.
- **Frame-level value-transfer rules** (`ArcEvm::before_frame_init`, the SELFDESTRUCT override): Arc reverts a value-moving CALL, CREATE or SELFDESTRUCT that touches the zero address, a blocklisted account, or a destroyed account. Guillotine's EVM has no hook there. A transaction that commits such a transfer fails with `error.ArcValueTransferRuleNotModeled`. Not detected: the same transfer inside a subcall that reverts for another reason (gas differs, state does not), and SELFDESTRUCT to self with a balance.
- **EIP-7708 logs for plain value transfers** (a transaction's own value, and CALL, CREATE, SELFDESTRUCT with value): not emitted, so a native transfer has 0 logs here and 1 on Arc. Logs of precompile movements are emitted.
- **Testnet genesis**: only Mainnet genesis contracts ship (`installMainnetGenesis`).
- **Base fee of block 1** and the mempool-only rules (Denylist contract, 20 gwei `maxFeePerGas` floor).

## Modules

- `hardforks.zig` — `ArcChain`, `ArcSpecId`, Mainnet and Testnet timestamp schedules, block gas limit resolution.
- `system_contracts.zig` — System, precompile and genesis addresses; blocklist, supply and gas-value storage slots; allocation-free CREATE address.
- `eip1559.zig` — EMA, `calcNextBaseFee`, ProtocolConfig and chainspec clamps, `GasValues` storage word, `extra_data` codec.
- `fees.zig` — Beneficiary fee settlement with exact `u256` wei conservation.
- `usdc.zig` — 6 ↔ 18 decimal conversion and ERC-20 calldata builders.
- `abi.zig` — Comptime selectors, strict static ABI decoding, comptime `Error(string)` payloads.
- `genesis.zig`, `genesis/*.bin` — Mainnet genesis bytecode and storage of the USDC and ProtocolConfig contracts (Apache-2.0, from arc-node).
- `precompile_state.zig` — Host state interface, gas meter, and metered read/write/transfer/log helpers (`helpers.rs`).
- `native_coin_authority.zig`, `native_coin_control.zig`, `system_accounting.zig` — The three executed precompiles.
- `precompiles.zig` — Precompile lookup by fork, routing, warm set.
- `precompile_mock.zig` — Allocation-free in-memory state for unit and fuzz tests.
- `config.zig` — `ArcConfig` and `chainSpec(chain, spec_id)` builder.
- `host.zig` — Real-EVM `ArcHost` (owned by `src/chains_package.zig`): blocklist validation, precompile dispatch, system calls, `finishBlock`. E2E tests in `host_test.zig` and `host_usdc_test.zig`.
