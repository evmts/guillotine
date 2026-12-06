# `src/chains/polygon`

Polygon PoS (`137` Mainnet, `80002` Amoy) execution rules and comptime-optimized `EvmConfig` presets, pinned to [`0xPolygon/bor`](https://github.com/0xPolygon/bor) (`params/config.go`, `params/protocol_params.go`, `consensus/misc/eip1559/eip1559.go`, `core/state_transition.go`, `core/vm/contracts.go`).

## Consensus Deviations Modeled

| Rule | Ethereum L1 | Polygon PoS (Bor) |
| --- | --- | --- |
| EIP-1559 base fee sink | Permanently burned | Credited to `BurntContract` (`0x70bc...` London → `0x7A8e...` Agra → `0x3ef5...` Lisovo on Mainnet) |
| EIP-1559 denominator | `8` | `8` (London) → `16` (Delhi `38,189,056`) → `64` (Bhilai `73,440,256`, PIP-58) |
| EIP-1559 gas target | `50%` | `50%` → `65%` (Dandeli `81,424,000`, PIP-75) |
| Base fee change bound | Exact formula | Exact pre-Lisovo; `±5%` (min `1 wei`) boundary validation post-Lisovo (`83,756,500`, PIP-79) |
| Max deployed code size | `24,576` B (24 KiB) | `32,768` B (32 KiB) post-Ahmedabad (`62,278,656`) |
| `P256VERIFY` (`0x100`) | Osaka (`6900` gas) | Napoli (`54,876,000`, `3450` gas RIP-7212) → Lisovo (`83,756,500`, `6900` gas EIP-7951) |
| `EIP-4844` / KZG (`0x0A`) | Cancun+ | Disabled on Napoli..Bhilai and LisovoPro+ (no L1 blobs; skips KZG setup at init) |
| L1 beacon / deposits / withdrawals | Enabled | Disabled at comptime (`enable_beacon_roots = false`, etc.) |
| Default coinbase (Rio+) | Block producer | `0x7Ee41D8A25641000661B1EF5E6AE8A00400466B0` (Rio `77,414,656`, VEBloP) |
| StateSync system tx | N/A | Zero-gas call from `SYSTEM_ADDRESS` (`0xffff...fffe`) to `StateReceiver` (`0x1001`) |

## Modules

- `hardforks.zig` — `PolygonChain`, `BorSpecId`, Mainnet & Amoy block schedules, per-fork parameter queries.
- `system_contracts.zig` — Canonical Bor system, predeploy, coinbase, and `BurntContract` addresses.
- `eip1559.zig` — Bor `calcParentGasTarget`, `calcBaseFee`, `verifyBaseFee`, `maxBaseFeeStep`, and floor logic.
- `fees.zig` — `BurntContract` fee settlement with exact `u256` wei conservation.
- `precompiles.zig` — Napoli/Bhilai RIP-7212 (`3450` gas) and Lisovo+ EIP-7951 (`6900` gas) overrides + KZG suppression.
- `config.zig` — `PolygonConfig` and `chainSpec(chain, spec_id)` builder.
- `host.zig` — Real-EVM `PolygonHost` (owned by `src/chains_package.zig`) supporting user txs + Bor StateSync + E2E tests.
