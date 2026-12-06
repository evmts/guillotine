# Robinhood Chain

The module exposes historical fork selection, canonical ArbOS fee-state reads and writes, and read-only ArbSys, ArbGasInfo and ArbRetryableTx methods. The shared Nitro execution host still supports ArbOS through version 40. Full Robinhood block replay requires the newer system transaction, retryable and Stylus execution paths.

Robinhood Chain is an ETH-denominated Nitro rollup on Ethereum. Mainnet uses chain ID 4663 and testnet uses 46630 on Sepolia. Both configured ArbOS 51 at block zero, with 98,304-byte deployed code and 196,608-byte initcode limits. The initial owner and bridge deployments in `config.zig` come from the published node configurations. [Mainnet](https://cdn.robinhood.com/assets/generated_assets/hoodchain_docsite/chain-node-configs/robinhood-chain-info.json) · [Testnet](https://cdn.robinhood.com/assets/generated_assets/hoodchain_docsite/chain-node-configs/robinhood-chain-testnet-info.json)

| Chain | First L2 block | Header ArbOS version | First block hash |
| --- | ---: | ---: | --- |
| Mainnet | 64,715 | 61 | `0xbbe648b31708cf7712c2f33d0698b98b7320b0fd5cd6ad46798f27db9197ff92` |
| Testnet | 63,024,492 | 60 | `0x9cb2a3c57ec1280ff22c936c57ed149099d718fbdae841c7422a719fd3d0ed5a` |
| Testnet | 72,774,412 | 61 | `0xfd56ed43897c2660f07186e1003b1e6b5aa7dbcd88c7ec75a7a6caadc0a3b407` |

`hardforks.zig` selects the header version by L2 block number. Mainnet blocks 64,714 and 64,715 share the same timestamp. Read the big-endian integer at bytes 16 through 23 of the RPC header's `mixHash` to reproduce the boundary. [Nitro header encoding](https://github.com/OffchainLabs/go-ethereum/blob/f3a977ddf30b138da2fe673ac5cbff2bc6dd4c88/core/types/arb_types.go#L630-L646)

The chain owner enabled the EIP-7623 calldata floor during mainnet block 129,991,937 at transaction index 6 and testnet block 154,565,387 at index 1. `calldataFloorBeforeTx` returns the historical setting on entry to the indexed transaction. Indices include Nitro internal transactions. [Mainnet owner call](https://robinhoodchain.blockscout.com/tx/0x90a867fcd0c343e6a96abd2fdce52562ae61ee16e8c63be408b84ab0b99c1c31) · [Testnet owner call](https://explorer.testnet.chain.robinhood.com/tx/0x40e56dc4dbb877e1f1a5cbcd28ea52e1944218043957641731bf49f1e39a8ace)

Fee recipients, compression level, and gas pricing are ArbOS state. Read them at the block being replayed. Stock tokens execute ERC-20 contract code. The sequencer screens transactions, and Nitro exposes NodeInterface at `0xc8` through RPC. [Fee rules](https://docs.robinhood.com/chain/gas-and-fees/) · [Transaction screening](https://docs.robinhood.com/chain/differences-from-ethereum/) · [Stock tokens](https://docs.robinhood.com/chain/building-with-stock-tokens/) · [NodeInterface](https://docs.arbitrum.io/arbitrum-essentials/nodeinterface/reference)

From ArbOS 60, Nitro also consults a persisted transaction-hash filter. `system_contracts.zig` reads its membership marker and resolves the recipient for filtered deposits and retryable refunds. Contract-level stock-token checks execute in the deployed token code. [Filter storage](https://github.com/OffchainLabs/nitro/blob/v3.11.2/arbos/filteredTransactions/state.go) · [Deposit and retryable rules](https://github.com/OffchainLabs/nitro/blob/v3.11.2/arbos/tx_processor.go)

Robinhood publishes a 100 ms sequencing target. At mainnet block 131,353,396, ArbGasInfo returned two single-resource constraints, 60 million gas/s over 15 seconds and 15 million gas/s over 86,400 seconds. The shared Nitro pricing code applies both to elapsed whole seconds. The legacy speed-limit getter returned 7 million gas/s at that block. [Sequencer target](https://robinhood.com/us/en/crypto/chain/) · [Nitro model selection and pricing](https://github.com/OffchainLabs/nitro/blob/v3.11.2/arbos/l2pricing/model.go)

`fees.zig` compresses the signed envelope with Nitro’s pinned Brotli encoder, calculates poster gas, and splits charged gas into poster, infrastructure, and network credits when tips are disabled. Its mainnet vector charges 114 poster gas out of 37,149 total. [Transaction receipt](https://robinhoodchain.blockscout.com/tx/0xfbd38a4ec6f99bae629771a5bcf5d406347df061844900f603852a1e301734a2) · [Nitro settlement](https://github.com/OffchainLabs/nitro/blob/v3.11.2/arbos/tx_processor.go)

The benchmark fixtures contain two signed mainnet transactions and two archived `debug_traceCall` messages. They include the original Nitro call trace, touched prestate, and poststate changes. The stock-token call transfers one base unit of the deployed NVDA token. The ArbSys call runs through a small contract supplied by a state override. Re-capture all four from an archive node with `node bench/chains/robinhood/fixtures/capture.mjs`. [Fixtures](../../../bench/chains/robinhood/fixtures/) · [Nitro’s Brotli revision](https://github.com/google/brotli/tree/f4153a09f87cbb9c826d8fc12c74642bb2d879ea) · [Node release](https://docs.robinhood.com/chain/run-a-full-node/)
