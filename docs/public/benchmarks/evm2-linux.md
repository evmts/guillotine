# evm2 stable and nightly on Linux

Measured 2026-11-30T01:28:11Z to 2026-11-30T01:43:26.923630+00:00 on Linux x64, AMD EPYC 7443P 24-Core Processor, pinned to logical CPU 5.

evm2 revision e80df9c46a8240b056a076ab930b1c5ecf7f1e47. Native release flags were opt-level=3, lto=thin, codegen-units=1, panic=abort, -C target-cpu=native.

The build receipts record the requested profile. They predate the check of Cargo's resolved profile.

25 workloads passed status, exact gas and return-byte parity in both modes. Both 100-block replay builds checked per-transaction status and gas against the pinned bundle.

Three interleaved repetitions on CPU 5 per workload and warm/cold mode. Warm: 20 warmups, 15–150 samples, 1200 ms target. Cold: five warmups, 7–40 samples, 600 ms target. Every invocation verified status, gas and output.

Ten interleaved 100-block repetitions on CPU 5, one warmup and five measured replays each. A process per variant and round produced the fresh first replay and within-process warm median. Paired aggregates exclude any round without matching observed affinity. The fixture checks transaction status and gas against execution receipts.

The replay columns aggregate 8 paired rounds. Each latency column is the median of that build's own accepted runs.

Stable packed dispatch is confirmed by linked interpreter symbols. Nightly tail-call dispatch is confirmed by the verbose Cargo compiler command for each runner. The JSON includes the evidence excerpts.

Every number comes from the 4 gzip receipt files in the raw evidence table. The first digest covers the downloaded file and the second covers its decompressed contents.

## 100-block mainnet replay

| Metric | evm2 stable | evm2 nightly |
| --- | ---: | ---: |
| Cold total (ms) | 1428.39 | 1313.58 |
| Warm median (ms) | 1415.06 | 1305.51 |
| Warm ms/block | 14.15 | 13.06 |
| Warm MGas/s | 2101.00 | 2277.32 |
| Warm tx/s | 20890 | 22643 |
| Exact receipts | 29560/29560 | 29560/29560 |

## Warm per-transaction median

| Workload | evm2 stable | evm2 nightly |
| --- | ---: | ---: |
| snailtracer | 68.12 ms | 44.75 ms |
| erc20_transfer | 6.88 ms | 6.32 ms |
| hash_10k | 4.14 ms | 3.82 ms |
| fibonacci | 39.49 µs | 20.34 µs |
| factorial | 39.47 µs | 24.62 µs |
| bswap64 | 1.52 µs | 1.36 µs |
| counter | 1.34 µs | 1.36 µs |
| weth | 2.90 µs | 2.74 µs |
| usdc_proxy | 1.63 µs | 1.58 µs |
| fiat_token | 1.36 µs | 1.37 µs |
| uniswap_v2_pair | 1.48 µs | 1.44 µs |
| uniswap_v3_pool | 21.78 µs | 16.03 µs |
| seaport | 1.71 µs | 1.67 µs |
| curve_stableswap | 82.42 µs | 56.64 µs |
| burntpix | 55.43 ms | 36.27 ms |
| push0_proxy | 1.37 µs | 1.37 µs |
| precompile_ecrecover | 34.98 µs | 35.01 µs |
| precompile_sha256 | 1.32 µs | 1.36 µs |
| precompile_modexp | 1.24 ms | 1.24 ms |
| precompile_bn254_pairing | 633.41 µs | 634.55 µs |
| precompile_bls12_381 | 4.34 µs | 4.34 µs |
| loop_arithmetic | 131.12 µs | 113.72 µs |
| loop_memory | 88.73 µs | 50.27 µs |
| loop_storage | 89.59 µs | 77.01 µs |
| loop_staticcall | 58.08 µs | 50.55 µs |

## Cold per-transaction median

| Workload | evm2 stable | evm2 nightly |
| --- | ---: | ---: |
| snailtracer | 66.35 ms | 44.98 ms |
| erc20_transfer | 7.38 ms | 6.75 ms |
| hash_10k | 4.14 ms | 3.81 ms |
| fibonacci | 74.90 µs | 20.72 µs |
| factorial | 39.84 µs | 25.01 µs |
| bswap64 | 1.95 µs | 1.77 µs |
| counter | 1.69 µs | 1.72 µs |
| weth | 3.57 µs | 3.35 µs |
| usdc_proxy | 2.19 µs | 2.11 µs |
| fiat_token | 4.00 µs | 4.05 µs |
| uniswap_v2_pair | 2.96 µs | 2.91 µs |
| uniswap_v3_pool | 24.76 µs | 20.17 µs |
| seaport | 5.03 µs | 4.92 µs |
| curve_stableswap | 81.83 µs | 57.97 µs |
| burntpix | 54.54 ms | 36.69 ms |
| push0_proxy | 1.75 µs | 1.74 µs |
| precompile_ecrecover | 35.20 µs | 35.22 µs |
| precompile_sha256 | 1.55 µs | 1.58 µs |
| precompile_modexp | 1.24 ms | 1.24 ms |
| precompile_bn254_pairing | 633.89 µs | 633.91 µs |
| precompile_bls12_381 | 4.53 µs | 4.58 µs |
| loop_arithmetic | 131.26 µs | 113.99 µs |
| loop_memory | 89.07 µs | 49.24 µs |
| loop_storage | 91.94 µs | 77.73 µs |
| loop_staticcall | 58.70 µs | 52.32 µs |

## Build provenance

| Suite | Interpreter | Toolchain | Compiler | Dispatch cfg | Binary SHA-256 |
| --- | ---: | ---: | ---: | ---: | ---: |
| compare | evm2 stable | 1.100.1 | rustc 1.100.1 (20ddd0171 2026-11-25) | dispatch_packed | 6ade886a1cdfa876568b6d5d99f07a5cb06180b7d36a65b4ae7ef2a8cc53fe1d |
| compare | evm2 nightly | nightly-2026-11-28 | rustc 1.102.0-nightly (c82ce1563 2026-11-27) | tco | 5b9997fa4d6ac44ca5eca3fc6ca745477a0525dd82f593563d1de7af2178d8ad |
| blocks | evm2 stable | 1.100.1 | rustc 1.100.1 (20ddd0171 2026-11-25) | dispatch_packed | 1a4c747bf63b9e5ad6bdce538ff7115c0f29a4eef246d56285218f7c67effe6c |
| blocks | evm2 nightly | nightly-2026-11-28 | rustc 1.102.0-nightly (c82ce1563 2026-11-27) | tco | 322a711a410616e22f2a59bb9b7abfbc83cf92615689ac326169928292416e0c |

## Raw evidence

| File | SHA-256 (gzip file) | SHA-256 (decompressed) |
| --- | ---: | ---: |
| [env.json.gz](evm2-evidence/env.json.gz) | 99bbab28d15a8f0147b259d8765edb3d1feb4fe843a31be6e98b6f2640c6140f | c453269e13e74a36c2491a6d8858a9b8e557d3e87a595bfc8b9c0518ea47a9fd |
| [compare.jsonl.gz](evm2-evidence/compare.jsonl.gz) | e9b46d347121c6b8618b5118d451d2cc15185e5dae1866b9aa0066f76cacbf08 | 4be133be68a6b59d48067280478088c001e5893a48824ebe40bb1d4f685a010a |
| [blocks.jsonl.gz](evm2-evidence/blocks.jsonl.gz) | a5248790c7d740258bdcafde098c8f10984cff5353e15c8573cf7357fd55b82f | 0dab09f462cdc221c623dc26fc9fc0a3f3e281ddfc02efee7abc27cc8d35a2cd |
| [provenance.json.gz](evm2-evidence/provenance.json.gz) | 9e900c3e9df3f465d264cdfc237db91e668b458734ba5a68470b2808cefe95cd | 3602992f31cf8e321bb938bf0f92782a849b967c7f6d81d2bf55c66baeb81aa5 |
