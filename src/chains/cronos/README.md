# Cronos EVM through v1.5

Use `CronosHost(network, fork, profile)` with the fork returned by
`network.schedule().hardforkAt(height)`. At a fork boundary, construct the new
host against the same database. Mainnet uses chain ID 25 and `basecro`, and testnet
uses 338 and `basetcro` (tCRO). Both use 18 decimal places.

| Activation | Mainnet | Testnet |
| --- | ---: | ---: |
| London (Huygens) | 2,693,800 | 1,553,700 |
| v1.0 | 6,542,800 | 6,134,000 |
| v1.1 | 13,184,000 | 14,046,800 (rc0) |
| Shanghai | 13,184,000 | 17,382,000 (v1.1 rc2) |
| v1.2 | 13,520,000 | 20,142,500 |
| v1.3 | 14,920,000 | 22,200,000 |
| v1.4 | 17,155,000 | 27,101,800 |
| v1.5, Cancun and Prague | 38,432,212 | 50,026,000 |

Sources include the [mainnet upgrade guides](https://github.com/crypto-org-chain/cronos-docs/tree/gitbook/for-node-hosts/cronos-mainnet/upgrade-guide),
[testnet sync guide](https://github.com/crypto-org-chain/cronos-docs/blob/gitbook/for-node-hosts/cronos-testnet.md),
and [Smarturn's pinned Ethermint migration](https://github.com/crypto-org-chain/ethermint/blob/86f043d7a76a/x/evm/migrations/v7/migrate.go).

The host defaults MaxGas from the historical header schedule. Mainnet moved from
10 million to 20 million, 40 million, then 60 million. Testnet started at
81.5 million and switched to 10 million before the later increases. Replay callers can
supply the header's gas limit and must supply the fee-market parameters at that
height. The included fee-market defaults use a denominator of 300, elasticity of
4, minimum price of 375 gwei and a 50% gas multiplier. These parameters are
governance-controlled. Feed the previous block's persisted gas wanted to
`Params.calcBaseFee`, using the current block's consensus gas limit. At settlement
the sender receives unused gas and the Cosmos fee collector receives both the
base and priority components. Cosmos distribution reads that collector balance
on the application side. [Ethermint base fee](https://github.com/crypto-org-chain/ethermint/blob/86f043d7a76a/x/feemarket/keeper/eip1559.go),
[fee deduction](https://github.com/crypto-org-chain/ethermint/blob/86f043d7a76a/x/evm/keeper/utils.go),
[gas refund](https://github.com/crypto-org-chain/ethermint/blob/86f043d7a76a/x/evm/keeper/gas.go).

The native dispatcher handles Relayer/IBC (`0x65`) and ICA (`0x66`). Bank
(`0x64`) has an ABI and gas table for applications that register it. The public
chains leave that address available to the regular EVM. The caller supplies
`native.Keepers` to execute validated requests against the Cosmos application's
Bank, IBC, and ICA state. The keeper adapter authenticates the Cosmos signers,
runs the native operation under the EVM journal, and returns the typed result.
This interface surfaces a missing keeper as an execution error for a valid native
call. [Cronos precompile registration](https://github.com/crypto-org-chain/cronos/blob/v1.5.1/app/app.go),
[native precompile implementations](https://github.com/crypto-org-chain/cronos/tree/v1.5.1/x/cronos/keeper/precompiles).

Run `zig build test-chains`, `zig build test-fuzz -Dtest-filter=Cronos`, and
`zig build bench-chain-cronos`. The revm comparator runs the same seven Prague
workloads and applies Ethermint fee accounting around revm's transaction results.
