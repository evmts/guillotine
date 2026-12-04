# Guillotine Optimization Ablation & Layer 2 Benchmark Suite (`bench/l2-suite/`)

Two complementary suites:

1. **Guillotine Optimization Ablation** (computed across the exact same verified Solidity fixtures in `bench/rust-suite/`):
   - Tier 0 cold baseline -> Tier 1 unfused (`enable_fusion = false`) -> Tier 1 fused (`enable_fusion = true`) -> Tier 1 fused + `KeccakCache` (131k) -> Tier 2 Zero-LLVM JIT (cold vs warm), plus `ReleaseSafe` vs `ReleaseFast` safety overhead.
2. **Layer 2 (OP Stack / Base & Arbitrum Nitro) Benchmarks**:
   - **`guillotine_l2_bridge.zig` + `op-compare/`**: In-process head-to-head comparison of Guillotine `src/layer2/` (`optimism/fast_lz.zig`, `optimism/l1_block_info.zig`, `optimism/eip1559.zig`, `base/fees.zig`, `executor.zig`, `evm_host.zig`) vs **`op-revm` v20.0.0** across Fjord/Isthmus FastLZ DA compression, L1 + Base operator fee computation, Type `0x7E` deposits, L1Block attribute updates, EIP-1559 Base execution (`Erc20Transfer`, `Storage`), and RIP-7212 `P256VERIFY` (`0x100`) with **0-tolerance wei-for-wei fee vault & gas parity**.
   - **`arbitrum_bench.zig`**: Native Zig benchmark exercising Guillotine `src/layer2/arbitrum/` (`host.zig`, `transactions.zig`, `gas_model.zig`, `precompiles.zig`, `arbos_state.zig`) across `0x6a` `startBlock`, `0x64` deposits, `0x69` retryable submit + auto-redeem, signed user transactions with L1 poster gas, and `ArbSys`/`ArbGasInfo` precompiles.
