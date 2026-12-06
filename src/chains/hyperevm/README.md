# `src/chains/hyperevm`

HyperEVM / Hyperliquid (`999` Mainnet, `998` Testnet) execution rules and comptime-optimized `EvmConfig` presets.

Every rule below is pinned to a primary source: the [Hyperliquid docs](https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/hyperevm), the reth-based node [`hl-archive-node/nanoreth`](https://github.com/hl-archive-node/nanoreth) (`node-builder` branch), [`hyperliquid-dev/hyper-evm-lib`](https://github.com/hyperliquid-dev/hyper-evm-lib) (`PrecompileLib.sol`, `HLConstants.sol`), and direct measurements against `https://rpc.hyperliquid.xyz/evm` at block 53,151,056.

## Consensus Deviations Modeled

| Rule | Ethereum L1 | HyperEVM | Source |
| --- | --- | --- | --- |
| Hardfork | Osaka | Cancun "without blobs" on both HL specs; no Prague/Osaka opcodes or precompiles (`CLZ`, BLS `0x0B`, `P256VERIFY` `0x100` inactive) | docs; nanoreth `HL_HARDFORKS`, `HlSpecId`; live `eth_call` |
| Blob opcodes / KZG `0x0A` | Active | Active (`BLOBHASH` = 0, `BLOBBASEFEE` = 1, KZG precompile live); blob transactions never occur | live `eth_call` |
| Block types | One | `DualBlockKind.small` (3,000,000 gas, 1 s; 2,000,000 before block 18,024,706 mainnet / 36,182,865 testnet) and `.big` (30,000,000 gas, 60 s), one interleaved block number sequence | docs; live header bisection |
| EIP-1559 base fee | One track | One track per block kind, elasticity 2, denominator 8, floor `0.1 gwei` | 148/148 live headers in each of 3 windows; `eth_bigBlockGasPrice` |
| Base fee | Burned | Burned (`BaseFeeSink.burn`) | docs |
| Priority fee | Block producer | Burned into the zero address balance (`COINBASE` = `0x0`) | docs; live `miner` field |
| HL spec V2 (MRB) at block 50,988,232 mainnet / 69,259,950 testnet | n/a | Osaka ModExp; gas multipliers ECRECOVER x5, MODEXP / BN254 add, mul, pairing / BLAKE2F x10, KZG x40 | nanoreth `mrb.rs`, `factory.rs`; live gas |
| Read precompiles `0x800..=0x814` | n/a | Warm precompiles answering from HyperCore state; failure consumes all gas | docs; nanoreth `executor.rs`; live gas |
| Read precompile gas | n/a | V1: `2000 + 65 * (input_len + output_len)`; V2: `1000 + 33 * (input_len + output_len)` | V1 docs; V2 measured live (20 length pairs) |
| CoreWriter `0x3333...3333` | n/a | Real deployed bytecode installed at block 7,578,300; `sendRawAction(bytes)` emits `RawAction(address indexed user, bytes data)` | `eth_getCode`; nanoreth `deploy_corewriter_contract` |
| HYPE bridge `0x2222...2222` | n/a | Real deployed bytecode; `receive()` emits `Received(address indexed user, uint256 amount)` | `eth_getCode`; docs |
| System transactions | n/a | Zero gas price from `0x2222...2222` or a `0x20..` token system address; `BASEFEE` observes 0 | nanoreth `transact_raw`, README |
| L1 beacon roots / deposits / withdrawals | Enabled | Disabled at comptime | nanoreth `transact_system_call` |

## Corrections to Common Assumptions

- The small-block gas limit is **3,000,000**, not 2,000,000 (2,000,000 was the limit until block 18,024,706).
- The read precompile gas formula counts **input and output** length, and the live post-MRB price is `1000 + 33 * len`, not the documented `2000 + 65 * len`.
- The chain is **Cancun**, not Prague or Osaka. The only Osaka rule is the ModExp implementation from the MRB height.
- The KZG point evaluation precompile is **active**. It must not be disabled, and it costs 2,000,000 gas after MRB.

## Modeled, Not Verified

- `HlSpecId.V1` read precompile gas uses the documented formula. Pre-MRB blocks cannot be replayed through the public RPC, so that formula is not measured.
- `core_writer.decodeAction` applies strict Solidity `abi.decode` rules (range-checked words, trailing bytes allowed). HyperCore's acceptance rules are not public; the EVM side never validates the action bytes.
- `Perp.default_leverage` is HyperCore state: the live chain returned leverage 20 for an account with no BTC position.
- Read precompiles `0x811` (borrowLendUserState), `0x812` (borrowLendReserveState) and `0x814` are live but answer only from `CoreState.recorded`; without a recorded call they burn their gas, as nanoreth does for an unrecorded input.
- HyperCore -> HyperEVM native HYPE credits (value-bearing system transactions from `0x2222...2222`) are not executed by `HyperEvmHost`; only zero-value system calls are.
- Read precompile warmth is modeled from block 8,197,684 onward (`WARM_READ_PRECOMPILES_BLOCK`); earlier blocks warmed only the addresses a block recorded.

## Modules

- `hardforks.zig` — `HyperEvmChain`, `HlSpecId`, Mainnet & Testnet activation heights.
- `dual_block.zig` — `DualBlockKind`, per-kind gas limits and block times, `verifyHeaderGas`.
- `eip1559.zig` — `calcBaseFee`, `verifyBaseFee`, and `BaseFeeTracks` (one track per block kind, 0.1 gwei floor).
- `fees.zig` — Burned base fee + zero-address priority fee settlement with exact `u256` wei conservation.
- `system_contracts.zig` — Coinbase, HYPE bridge and CoreWriter addresses, HYPE bridge bytecode, token system addresses.
- `core_writer.zig` — CoreWriter bytecode, `RawAction` event, and the raw action codec (IDs 1-13, 15-17).
- `core_state.zig` — Borrowed, allocation-free HyperCore state snapshot and recorded-call replay table.
- `read_abi.zig` — Read precompile addresses, gas formulas, and the strict ABI call codec.
- `read_precompiles.zig` — The 18 modeled read precompiles (`0x800..=0x810`, `0x813`) and `execute`.
- `precompiles.zig` — MRB multiplier wrappers, Osaka ModExp, and the warm read precompile entries.
- `config.zig` — `HyperEvmConfig` and `chainSpec(chain, spec_id)` builder.
- `host.zig` / `host_e2e.zig` — Real-EVM `HyperEvmHost` (owned by `src/chains_package.zig`) with header checks, CoreState-backed read precompiles, system calls, `RawAction` extraction, and E2E tests.
