# evm2 stable and nightly on Linux

Measured 2026-12-04T07:16:09.870012+00:00 to 2026-12-04T07:16:56.791137+00:00 on Linux x64, AMD EPYC 7443P 24-Core Processor, pinned to logical CPU 28.

evm2 revision 3f3238d4ec87b5f10afd02b44fed8a3693c4b7ef. Native release flags were opt-level=3, lto=thin, codegen-units=1, panic=abort, -C target-cpu=native.

Cargo's resolved profile reported opt-level 3 without debug assertions or overflow checks for every build.

45 workloads passed status, exact gas and return-byte parity in both modes. Both 100-block replay builds checked per-transaction status and gas against the pinned bundle.

One interleaved repetition on CPU 28 per workload and warm/cold mode across all 45 canonical workloads (evm2 v1.0.0 3f3238d4). Every invocation verified status, gas and output.

Two interleaved 100-block repetitions on CPU 28, one warmup and three measured replays each. The fixture checks per-transaction status and gas against execution receipts.

The replay columns aggregate 2 paired rounds. Each latency column is the median of that build's own accepted runs.

Stable packed dispatch is confirmed by linked interpreter symbols. Nightly tail-call dispatch is confirmed by the verbose Cargo compiler command for each runner. The JSON includes the evidence excerpts.

Every number comes from the 4 gzip receipt files in the raw evidence table. The first digest covers the downloaded file and the second covers its decompressed contents.

## 100-block mainnet replay

| Metric | evm2 stable | evm2 nightly |
| --- | ---: | ---: |
| Cold total (ms) | 1375.56 | 1314.28 |
| Warm median (ms) | 1363.71 | 1301.89 |
| Warm ms/block | 13.64 | 13.02 |
| Warm MGas/s | 2180.12 | 2283.64 |
| Warm tx/s | 21676 | 22705 |
| Exact receipts | 29560/29560 | 29560/29560 |

## Warm per-transaction median

| Workload | evm2 stable | evm2 nightly |
| --- | ---: | ---: |
| snailtracer | 48.00 ms | 45.34 ms |
| erc20_transfer | 6.39 ms | 6.28 ms |
| hash_10k | 3.85 ms | 3.83 ms |
| fibonacci | 21.98 µs | 20.34 µs |
| factorial | 28.15 µs | 24.58 µs |
| bswap64 | 1.30 µs | 1.33 µs |
| counter | 1.30 µs | 1.32 µs |
| weth | 2.79 µs | 2.71 µs |
| usdc_proxy | 1.49 µs | 1.53 µs |
| fiat_token | 1.28 µs | 1.29 µs |
| uniswap_v2_pair | 1.44 µs | 1.38 µs |
| uniswap_v3_pool | 17.44 µs | 17.13 µs |
| seaport | 1.63 µs | 1.64 µs |
| curve_stableswap | 58.91 µs | 56.30 µs |
| burntpix | 38.16 ms | 36.65 ms |
| push0_proxy | 1.39 µs | 1.42 µs |
| precompile_ecrecover | 34.97 µs | 35.01 µs |
| precompile_sha256 | 1.32 µs | 1.33 µs |
| precompile_modexp | 1.24 ms | 1.24 ms |
| precompile_bn254_pairing | 635.30 µs | 635.04 µs |
| precompile_bls12_381 | 4.34 µs | 4.33 µs |
| precompile_kzg | 827.54 µs | 827.50 µs |
| precompile_p256verify | 48.71 µs | 48.68 µs |
| onchain_lm_v2 | 261.71 ms | 264.06 ms |
| aggregation_router_v6 | 173.05 µs | 170.90 µs |
| universal_router | 53.66 µs | 52.47 µs |
| entry_point_v0_7 | 187.47 µs | 188.31 µs |
| curve_tricrypto2 | 50.06 µs | 51.38 µs |
| balancer_vault | 50.00 µs | 49.00 µs |
| succinct_staking | 10.15 µs | 9.81 µs |
| uniswap_v4_pool_manager | 11.41 µs | 11.35 µs |
| curve_3pool | 19.49 µs | 20.79 µs |
| usdt | 5.06 µs | 4.96 µs |
| univ2_router | 1.45 µs | 1.55 µs |
| airdrop | 1.35 µs | 1.36 µs |
| bswap64_opt | 1.37 µs | 1.31 µs |
| loop_arithmetic | 114.39 µs | 116.26 µs |
| loop_memory | 56.50 µs | 51.74 µs |
| loop_storage | 76.24 µs | 73.74 µs |
| loop_staticcall | 55.68 µs | 53.16 µs |
| cold_large_contract | 985 ns | 960 ns |
| loop_keccak_unique | 704.50 µs | 711.37 µs |
| loop_transient_storage | 135.53 µs | 152.12 µs |
| deep_call_revert | 71.36 µs | 68.31 µs |
| loop_create2_deploy | 66.81 µs | 64.93 µs |

## Cold per-transaction median

| Workload | evm2 stable | evm2 nightly |
| --- | ---: | ---: |
| snailtracer | 48.11 ms | 45.11 ms |
| erc20_transfer | 7.14 ms | 7.06 ms |
| hash_10k | 3.86 ms | 3.82 ms |
| fibonacci | 22.53 µs | 20.73 µs |
| factorial | 27.81 µs | 25.05 µs |
| bswap64 | 1.91 µs | 1.78 µs |
| counter | 1.69 µs | 1.79 µs |
| weth | 3.55 µs | 3.55 µs |
| usdc_proxy | 2.15 µs | 2.18 µs |
| fiat_token | 4.04 µs | 4.16 µs |
| uniswap_v2_pair | 2.91 µs | 3.07 µs |
| uniswap_v3_pool | 21.98 µs | 23.34 µs |
| seaport | 5.16 µs | 5.10 µs |
| curve_stableswap | 62.47 µs | 59.33 µs |
| burntpix | 39.06 ms | 36.37 ms |
| push0_proxy | 1.87 µs | 1.85 µs |
| precompile_ecrecover | 35.31 µs | 35.24 µs |
| precompile_sha256 | 1.63 µs | 1.57 µs |
| precompile_modexp | 1.24 ms | 1.25 ms |
| precompile_bn254_pairing | 634.40 µs | 636.43 µs |
| precompile_bls12_381 | 4.55 µs | 4.63 µs |
| precompile_kzg | 826.98 µs | 827.43 µs |
| precompile_p256verify | 49.00 µs | 49.02 µs |
| onchain_lm_v2 | 263.37 ms | 259.53 ms |
| aggregation_router_v6 | 206.50 µs | 203.47 µs |
| universal_router | 69.62 µs | 65.39 µs |
| entry_point_v0_7 | 199.17 µs | 204.21 µs |
| curve_tricrypto2 | 57.49 µs | 58.88 µs |
| balancer_vault | 56.25 µs | 56.10 µs |
| succinct_staking | 19.21 µs | 19.30 µs |
| uniswap_v4_pool_manager | 16.13 µs | 15.89 µs |
| curve_3pool | 24.35 µs | 24.68 µs |
| usdt | 6.70 µs | 6.66 µs |
| univ2_router | 4.17 µs | 4.38 µs |
| airdrop | 2.35 µs | 2.40 µs |
| bswap64_opt | 1.80 µs | 1.81 µs |
| loop_arithmetic | 111.56 µs | 132.25 µs |
| loop_memory | 52.35 µs | 50.17 µs |
| loop_storage | 79.84 µs | 76.04 µs |
| loop_staticcall | 56.72 µs | 53.87 µs |
| cold_large_contract | 3.30 µs | 3.29 µs |
| loop_keccak_unique | 683.79 µs | 690.49 µs |
| loop_transient_storage | 128.45 µs | 131.93 µs |
| deep_call_revert | 83.84 µs | 79.67 µs |
| loop_create2_deploy | 65.90 µs | 63.99 µs |

## Build provenance

| Suite | Interpreter | Toolchain | Compiler | Dispatch cfg | Binary SHA-256 |
| --- | ---: | ---: | ---: | ---: | ---: |
| compare | evm2 stable | 1.100.1 | rustc 1.100.1 (20ddd0171 2026-11-25) | dispatch_match | b2a33e3ce62046136b0498b05f93ee22c5dc821f7a87943fb255fec53d126647 |
| compare | evm2 nightly | nightly-2026-12-03 | rustc 1.102.0-nightly (064405c5f 2026-12-02) | tco | 60a0d6918e33b168b1ae680d366b66961189ac1894c95d2973a5221f0801e184 |
| blocks | evm2 stable | 1.100.1 | rustc 1.100.1 (20ddd0171 2026-11-25) | dispatch_match | d6437a5246ec85f013b7bfa51ceab8b0a6d65e374ca159c1f0d90d775f6c9021 |
| blocks | evm2 nightly | nightly-2026-12-03 | rustc 1.102.0-nightly (064405c5f 2026-12-02) | tco | 2445016a53027d6f02a5f7c09b8202da9192a2f7f2e2e8798ed57adf6fb56036 |

## Raw evidence

| File | SHA-256 (gzip file) | SHA-256 (decompressed) |
| --- | ---: | ---: |
| [env.json.gz](evm2-evidence/env.json.gz) | d47a1113ad6a09964546695c89119071dc2e6dee74b57f49973adb2435badca4 | 3176ffeef9edda38ded3d999c014c7fbf3adc7637252b1c4df5d4039925511c5 |
| [compare.jsonl.gz](evm2-evidence/compare.jsonl.gz) | cd4b423dfbce5f662389f08d4073c296dc9cbe7f36607213c3fcc60bbc956118 | d10c667a62d55469460073e51a4f65405bcb3392015d2b527c4be5593c15eb14 |
| [blocks.jsonl.gz](evm2-evidence/blocks.jsonl.gz) | 12d8df7233900c2d72b2c94b72d9163684a715a13bf28a60e2664312e197c959 | cb0e1f912f6885b3b7a632f66e3ec61d8b6e22d0a89b812784c5af3b3047dac4 |
| [provenance.json.gz](evm2-evidence/provenance.json.gz) | a511dff09df21b0a17dc7094b235a46a8c88aa95779415898add1f5d10d2cd65 | 31e8ef09758d3c7b4216e7d26e98cdf6a85620e9273b14e9b6d9203b3f55a468 |
