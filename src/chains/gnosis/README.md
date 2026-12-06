# Gnosis Chain execution

The adapter targets Gnosis mainnet (100) and Chiado (10200) from London through Osaka. Both use xDAI, five-second slots and a nominal block gas limit of 17,000,000. The EVM reads the actual gas limit from the supplied header. [Network parameters](https://docs.gnosis.io/about/specs/)

| Execution fork | Mainnet | Chiado |
|---|---:|---:|
| London, block | 19,040,000 | 0 |
| Merge, first PoS block | 25,349,537 | 680,930 |
| Shanghai, Unix seconds | 1690889660 | 1684934220 |
| Cancun, Unix seconds | 1710181820 | 1706724940 |
| Prague, Unix seconds | 1746021820 | 1741254220 |
| Osaka, Unix seconds | 1776168380 | 1773653580 |

London routes execution base fees to mainnet collector `0x6BBe78ee9e474842Dbd4AB4987b3CeFE88426A92` from block 19,040,000 (timestamp 1636753580). Chiado uses `0x1559000000000000000000000000000000000000` from genesis. Cancun, Prague and Osaka target one blob and allow two per block. The minimum fee is 1,000,000,000 wei per blob gas and the update fraction is 1,112,826. Prague also credits the blob fee to the collector before user code executes. [Mainnet spec](https://github.com/gnosischain/reth_gnosis/blob/3c783e97a030eb91e88aa91c149004aa07153f3a/src/spec/chainspecs/gnosis.json) · [Chiado spec](https://github.com/gnosischain/reth_gnosis/blob/3c783e97a030eb91e88aa91c149004aa07153f3a/src/spec/chainspecs/chiado.json) · [Blob schedule](https://github.com/gnosischain/reth_gnosis/blob/3c783e97a030eb91e88aa91c149004aa07153f3a/src/blobs.rs)

Select the active fork with `network.schedule().forkAt(number, timestamp)`. Initialize the matching `chains.GnosisHost(network, fork, profile)` with a database containing the network's deployed contracts. Supply the header's excess blob gas. The host derives the price used by BLOBBASEFEE and settlement.

For block processing, surround the block with a database snapshot. Call `beginBlock(parent_hash, beacon_root)`, then `execute(tx)` in transaction order, then `endBlock(withdrawals)`. Commit after validating the resulting header commitments. On block rejection revert the database and discard the host or reset it with `setBlock`. For the next block in the same fork, `setBlock` resets blob usage and deposit records. Instantiate the next fork's host at a boundary.

Block opening invokes the EIP-2935 and EIP-4788 contracts when active. Block closing hashes EIP-6110 deposits from the network's deposit contract and drains the EIP-7002 and EIP-7251 queues in order. The Gnosis deposit contract processes validator withdrawals in GNO. The block reward contract authorizes native xDAI mints for the bridge. These calls use the execution client's 30,000,000 system gas budget. [Gnosis block executor](https://github.com/gnosischain/reth_gnosis/blob/3c783e97a030eb91e88aa91c149004aa07153f3a/src/block.rs) · [System call implementation](https://github.com/gnosischain/reth_gnosis/blob/3c783e97a030eb91e88aa91c149004aa07153f3a/src/evm/factory.rs) · [Withdrawals](https://github.com/gnosischain/specs/blob/045d46d6db96a39b4d91485f9783474c13546ac9/execution/withdrawals.md) · [Bridge rewards](https://github.com/gnosischain/specs/blob/045d46d6db96a39b4d91485f9783474c13546ac9/execution/posdao-post-merge.md)
