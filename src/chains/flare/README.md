# Flare mainnet (14)

The Flare host executes C-chain transactions against caller-supplied state. Consensus sources are
[go-flare v1.15.3](https://github.com/flare-foundation/go-flare/tree/15e870a4629bd24263981d5685822bba5df3eced/avalanchego)
and the [pre-Helicon Coreth header rules](https://github.com/flare-foundation/go-flare/tree/v1.14.2/avalanchego/graft/coreth/plugin/evm).

| Module | Mainnet rules |
| --- | --- |
| `hardforks` | Apricot 1–5 at genesis. UTC schedules include Songbird and Coston2 for lookup. Only 14 is registered. |
| `config` | FLR has 18 decimals. Durango enables Shanghai, Etna enables Cancun without blob transactions. No Prague activation through Helicon. |
| `eip1559` | AP5 uses a 10-second window. Fortuna uses ACP-176, Granite adds a 500 gwei floor and four-second capacity, Helicon uses a voted minimum. The 1.8 s and 15M defaults are sizing hints. Supply actual header gas limit and price. |
| `fees` | Both components go to `0x…dead`. Successful eligible submissions pay at most 21,000 × 25 gwei. Helicon bills at least half the gas limit rounded up. EVM refund counters are disabled. |
| `system_contracts` | Resolve WNat, FtsoV2, FastUpdater, FDC, Relay and FAssets against the block's registry. Verify ABI-encoded responses against the trusted Relay root for the requested protocol and round. |
| `precompiles` | Coreth asset partition, Durango Warp, Granite P256 (6,900 gas), Helicon P-chain gateway. |
| `host` | Transaction validation, fee settlement, historical StateConnector majority and governance signals, daemon call and bounded mint. |

Supply validator-verified Warp results in access-list order via `executeWithPredicates`. Set
`p_chain_height` from the committed header after each block change. The embedding node must supply
`external` for accepted P-chain block and transaction reads and historical native asset calls before
their deprecation. Missing backend state aborts execution and rolls back the transaction.
The host consumes verified headers and does not run Avalanche consensus or the SAE settlement queue.

The [contract interfaces](https://www.npmjs.com/package/@flarenetwork/flare-periphery-contracts/v/0.1.55)
use registry name hashes over Solidity ABI-encoded strings. WNat, FAssets and FDC receive ordinary EVM
billing. Benchmarks use deterministic feed and proof kernels with synthetic state and compare full
balances, fees, nonce, output hash, gas and slot zero across engines.
