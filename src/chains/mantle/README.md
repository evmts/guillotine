# Mantle V2

Mantle mainnet (5000) and Sepolia (5003) use 18-decimal MNT for native balances, value and gas. The host accepts a decoded, authenticated Ethereum transaction together with its original signed EIP-2718 bytes for DA pricing. Deposits have their own entry point for native MNT and BVM_ETH minting. Supply the canonical prestate, including predeploy bytecode and storage, and use `setBlock` for subsequent headers. Call `beginBlock(parent_hash, beacon_root)` before the first transaction of each block to apply the Skadi system contract updates, including in empty blocks. The host validates the selected execution fork against the timestamp.

| Execution rule | Mainnet timestamp | Sepolia timestamp |
|---|---:|---:|
| Bedrock rollup origin | 1710468791 (block 61171946) | 1702194288 (block 325709) |
| BaseFee | 0 | 1704891600 |
| Everest, RIP-7212 at 3450 gas, sponsored transactions disabled | 1742367600 | 1737010800 |
| Skadi, Shanghai through Prague, BLS and KZG | 1756278000 | 1752649200 |
| Limb, Osaka, P256 at 6900 gas | 1768374000 | 1764745200 |
| Arsia, OP Canyon through Jovian including Isthmus | 1776841200 | 1774422000 |

Euboea shares Everest's execution rules. Elysium has no configured L2 activation in the pinned client. [Execution schedule](https://github.com/mantle-xyz/op-geth/blob/e33cd26cda583e42196b1be82a79b70258be49af/params/mantle.go) · [Ethereum and OP fork mapping](https://github.com/mantle-xyz/op-geth/blob/e33cd26cda583e42196b1be82a79b70258be49af/core/genesis.go) · [Euboea override](https://github.com/mantle-xyz/mantle-v2/blob/8df5df7b871e2a3b8f297221cb860852f343893e/op-node/mantle_service.go)

`fees.zig` reads tokenRatio at GasPriceOracle slot 0. Before Arsia, the legacy formula multiplies by the ratio before rounding. DA is bought with transaction gas, and the ratio scales frame gas and refunds. Arsia charges the rounded Fjord fee times the current ratio, plus operator fees of `gas × scalar × 100 + constant`. Execution preserves the sender's upfront reservation, including during contract calls. From Skadi, the L2 blob base fee is one wei and excess blob gas is zero. The block coinbase receives tips. Base, L1 and operator fees have separate vaults. The first Arsia block uses legacy DA pricing while the new attributes are unset. [Client fee formulas](https://github.com/mantle-xyz/op-geth/blob/e33cd26cda583e42196b1be82a79b70258be49af/core/types/rollup_cost.go) · [Settlement and deposits](https://github.com/mantle-xyz/op-geth/blob/e33cd26cda583e42196b1be82a79b70258be49af/core/state_transition.go)

`rollup.zig` records the historical EigenDA service manager, rollup origin parameters and OP Succinct L1 oracle deployment. The oracle proxy upgraded at Ethereum block **23373925**, timestamp **1758005207**. The proof parameters include their L1 observation block because the oracle can update them. Mantle derivation selects calldata and blob sources by L1 origin. Arsia meters the DA footprint using the scalar in the attributes deposit. [Mainnet rollup](https://github.com/mantle-xyz/networks/blob/f6e0f07ce813bd2f9965fceb7c32756b2f55d383/mainnet/rollup.json) · [EigenDA addresses](https://github.com/mantle-xyz/networks/blob/f6e0f07ce813bd2f9965fceb7c32756b2f55d383/mainnet/da-address.json) · [Oracle upgrade](https://etherscan.io/tx/0xf9fc68effd8cbd421d25e87a357757fe6710c6c9c0d9c5270d2af5a37f675259) · [Oracle contract](https://github.com/mantle-xyz/op-succinct/blob/e3ac2b18140930ae836ccabe067f0c420d765499/contracts/src/validity/OPSuccinctL2OutputOracle.sol)

The remaining modules cover the fork schedule, system addresses, precompile selection, EIP-1559 headers, historical sponsor signatures, deposits and profile configuration. Run `zig build test-chains`, `zig build bench-chain-mantle` and the Rust comparator under `bench/chains/mantle/compare/`.

The offline block 104212666 replay checks a signed mainnet transfer against its archived gas, L1 fee, operator charge and both account balances. [Transaction and receipt](https://mantlescan.xyz/tx/0x42fb0978d412e13c9039ebaada501afe42e80b203835b0dd15a5d465af183b16)
