# evm2 stable and nightly on Linux

Measured 2026-12-06T21:37:31.176091+00:00 to 2026-12-06T21:39:10.395632+00:00 on Linux x64, AMD EPYC 7443P 24-Core Processor, pinned to logical CPU 28.

evm2 revision 1f79389deb300aa8b3257ade03c7e773ee865fc3. Native release flags were opt-level=3, lto=fat, codegen-units=1, panic=abort, -C target-cpu=native.

Cargo's resolved profile reported opt-level 3 without debug assertions or overflow checks for every build.

45 workloads passed status, exact gas and return-byte parity in both modes. Both 100-block replay builds checked per-transaction status and gas against the pinned bundle.

3 interleaved repetitions on CPU 28 per workload and warm/cold mode across all 45 canonical workloads (evm2 v1.0.0 1f79389d, call_tx simulation, mimalloc, non-portable native precompiles, lto=fat). Every invocation verified status, gas and output.

3 interleaved 100-block repetitions on CPU 28, one warmup and three measured replays each (EmptyDB overlay, mimalloc, non-portable native precompiles, lto=fat). The fixture checks per-transaction status and gas against execution receipts.

The replay columns aggregate 3 paired rounds. Each latency column is the median of that build's own accepted runs.

Stable packed dispatch is confirmed by linked interpreter symbols. Nightly tail-call dispatch is confirmed by the verbose Cargo compiler command for each runner. The JSON includes the evidence excerpts.

Every number comes from the 4 gzip receipt files in the raw evidence table. The first digest covers the downloaded file and the second covers its decompressed contents.

## 100-block mainnet replay

| Metric | evm2 stable | evm2 nightly |
| --- | ---: | ---: |
| Cold total (ms) | 1330.05 | 1303.90 |
| Warm median (ms) | 1328.51 | 1296.10 |
| Warm ms/block | 13.29 | 12.96 |
| Warm MGas/s | 2237.88 | 2293.84 |
| Warm tx/s | 22250 | 22807 |
| Exact receipts | 29560/29560 | 29560/29560 |

## Warm per-transaction median

| Workload | evm2 stable | evm2 nightly |
| --- | ---: | ---: |
| snailtracer | 47.56 ms | 44.73 ms |
| erc20_transfer | 6.32 ms | 6.25 ms |
| hash_10k | 3.89 ms | 3.88 ms |
| fibonacci | 22.72 µs | 21.33 µs |
| factorial | 30.11 µs | 26.47 µs |
| bswap64 | 1.02 µs | 1.05 µs |
| counter | 770 ns | 835 ns |
| weth | 2.23 µs | 2.42 µs |
| usdc_proxy | 945 ns | 990 ns |
| fiat_token | 815 ns | 865 ns |
| uniswap_v2_pair | 891 ns | 930 ns |
| uniswap_v3_pool | 15.48 µs | 15.57 µs |
| seaport | 1.16 µs | 1.17 µs |
| curve_stableswap | 61.49 µs | 55.46 µs |
| burntpix | 37.47 ms | 34.06 ms |
| push0_proxy | 721 ns | 775 ns |
| precompile_ecrecover | 34.67 µs | 34.65 µs |
| precompile_sha256 | 1.08 µs | 1.08 µs |
| precompile_modexp | 1.24 ms | 1.24 ms |
| precompile_bn254_pairing | 634.84 µs | 632.82 µs |
| precompile_bls12_381 | 2.28 µs | 2.29 µs |
| precompile_kzg | 821.21 µs | 820.53 µs |
| precompile_p256verify | 48.15 µs | 48.19 µs |
| onchain_lm_v2 | 341.71 ms | 335.00 ms |
| aggregation_router_v6 | 158.24 µs | 154.81 µs |
| universal_router | 49.42 µs | 48.27 µs |
| entry_point_v0_7 | 178.50 µs | 180.03 µs |
| curve_tricrypto2 | 43.08 µs | 48.45 µs |
| balancer_vault | 45.23 µs | 45.27 µs |
| succinct_staking | 7.68 µs | 8.40 µs |
| uniswap_v4_pool_manager | 9.70 µs | 10.03 µs |
| curve_3pool | 17.80 µs | 19.46 µs |
| usdt | 3.49 µs | 3.44 µs |
| univ2_router | 1.11 µs | 1.14 µs |
| airdrop | 810 ns | 870 ns |
| bswap64_opt | 985 ns | 970 ns |
| loop_arithmetic | 112.20 µs | 113.93 µs |
| loop_memory | 66.07 µs | 62.95 µs |
| loop_storage | 46.57 µs | 45.47 µs |
| loop_staticcall | 53.35 µs | 51.89 µs |
| cold_large_contract | 570 ns | 611 ns |
| loop_keccak_unique | 711.29 µs | 711.71 µs |
| loop_transient_storage | 144.63 µs | 130.96 µs |
| deep_call_revert | 13.44 µs | 13.36 µs |
| loop_create2_deploy | 51.23 µs | 50.48 µs |

## Cold per-transaction median

| Workload | evm2 stable | evm2 nightly |
| --- | ---: | ---: |
| snailtracer | 48.11 ms | 45.39 ms |
| erc20_transfer | 6.40 ms | 6.29 ms |
| hash_10k | 3.87 ms | 3.86 ms |
| fibonacci | 21.74 µs | 20.42 µs |
| factorial | 27.97 µs | 24.78 µs |
| bswap64 | 1.51 µs | 1.45 µs |
| counter | 1.36 µs | 1.41 µs |
| weth | 3.06 µs | 3.20 µs |
| usdc_proxy | 1.80 µs | 1.82 µs |
| fiat_token | 3.70 µs | 3.71 µs |
| uniswap_v2_pair | 2.66 µs | 2.63 µs |
| uniswap_v3_pool | 20.12 µs | 20.34 µs |
| seaport | 4.54 µs | 4.51 µs |
| curve_stableswap | 65.05 µs | 59.41 µs |
| burntpix | 38.20 ms | 34.94 ms |
| push0_proxy | 1.49 µs | 1.48 µs |
| precompile_ecrecover | 34.99 µs | 34.99 µs |
| precompile_sha256 | 1.42 µs | 1.36 µs |
| precompile_modexp | 1.24 ms | 1.24 ms |
| precompile_bn254_pairing | 635.18 µs | 634.38 µs |
| precompile_bls12_381 | 2.59 µs | 2.60 µs |
| precompile_kzg | 821.80 µs | 822.82 µs |
| precompile_p256verify | 48.79 µs | 48.54 µs |
| onchain_lm_v2 | 268.07 ms | 244.58 ms |
| aggregation_router_v6 | 182.22 µs | 180.05 µs |
| universal_router | 57.39 µs | 56.57 µs |
| entry_point_v0_7 | 189.46 µs | 192.38 µs |
| curve_tricrypto2 | 50.87 µs | 55.79 µs |
| balancer_vault | 52.43 µs | 53.10 µs |
| succinct_staking | 15.58 µs | 16.09 µs |
| uniswap_v4_pool_manager | 14.09 µs | 14.63 µs |
| curve_3pool | 21.59 µs | 23.38 µs |
| usdt | 5.97 µs | 6.03 µs |
| univ2_router | 3.67 µs | 3.71 µs |
| airdrop | 2.04 µs | 2.07 µs |
| bswap64_opt | 1.46 µs | 1.37 µs |
| loop_arithmetic | 113.12 µs | 113.31 µs |
| loop_memory | 51.32 µs | 48.81 µs |
| loop_storage | 54.94 µs | 54.97 µs |
| loop_staticcall | 53.60 µs | 51.31 µs |
| cold_large_contract | 2.80 µs | 2.88 µs |
| loop_keccak_unique | 695.41 µs | 703.51 µs |
| loop_transient_storage | 139.52 µs | 142.08 µs |
| deep_call_revert | 20.80 µs | 20.48 µs |
| loop_create2_deploy | 56.77 µs | 56.16 µs |

## Build provenance

| Suite | Interpreter | Toolchain | Compiler | Dispatch cfg | Binary SHA-256 |
| --- | ---: | ---: | ---: | ---: | ---: |
| compare | evm2 stable | 1.100.1 | rustc 1.100.1 (20ddd0171 2026-11-25) | dispatch_match | d36c0373b1db81408ff87122bfc68cc0668f39686793df38baea20e8a16321a1 |
| compare | evm2 nightly | nightly-2026-12-03 | rustc 1.102.0-nightly (064405c5f 2026-12-02) | tco | cb0e591f6fd253b187501e94bebef415c2b3bee1dbc19693eb300fd75f9907b7 |
| blocks | evm2 stable | 1.100.1 | rustc 1.100.1 (20ddd0171 2026-11-25) | dispatch_match | 7cf603007af0a84c42e8f1b5be1f6d38076ac2b79e58bf2f5b22be31963cdcd6 |
| blocks | evm2 nightly | nightly-2026-12-03 | rustc 1.102.0-nightly (064405c5f 2026-12-02) | tco | 6e5885a33973b088a722cc78f91ef15f17af6c9d41e857ea6277a201ae4f4bb5 |

## Raw evidence

| File | SHA-256 (gzip file) | SHA-256 (decompressed) |
| --- | ---: | ---: |
| [env.json.gz](evm2-evidence/env.json.gz) | 06deaa5cd46c5a2e2096f9058bddd4ef57dd7ce0b0a255a1b95c4d11e9c20b34 | b12766c3ea35df4cf0cc8745c692bb25513311c894469ef993553923aceffe7e |
| [compare.jsonl.gz](evm2-evidence/compare.jsonl.gz) | 3f26d75777302d6dbc73b59fcca511b03b4d60a4bcb3f5f994315b0380faee86 | 02cc22ce5eb61ec17b3eae310b108146f6671daffe8ac91f82521daf40938809 |
| [blocks.jsonl.gz](evm2-evidence/blocks.jsonl.gz) | b0bc4f919e7f36dc73a490308981d19e533d2ce4399bc917bed448fe5e381cfe | 76ca9df08c56d0797587c6cb4014b2c6b7dc64723acd2242bba50363827f77bd |
| [provenance.json.gz](evm2-evidence/provenance.json.gz) | be6ae62f79b2ef96eb89e7b41e0d9f61dbee8b8605211d14c4118721fd980338 | 75e6426314e75ec060ab9927c7bd9debdb89109fc3e1ae6291f721605ae427a9 |
