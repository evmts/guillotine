# `harnesses/suite-45` — 45-Workload & 66-JIT Cross-Engine Protocol

## Coverage
- 45 canonical EVM workloads (`bench/compare/workloads/manifest.json`) spanning `classic`, `mainnet`, `precompile`, `opcode`, and `stress` categories.
- All engines run pinned (`taskset -c 8`), `--warmup 8 --target-ms 200 --min-samples 7 --max-samples 50`, Keccak cache OFF, verified for 0 gas diffs against `guillotine-default`.
- Required engines: `guillotine-jit`, `guillotine-default`, `kingfisher`, `kingfisher-jit`, `evm2-nightly-tco`, `evm2-stable`, `revm`, `evmone-advanced` (warm `AdvancedCodeAnalysis` cached), `evmone-baseline`, `gevm`, `ethrex-levm`, `geth`.
