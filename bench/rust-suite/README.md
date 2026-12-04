# In-Process Rust Apples-to-Apples EVM Benchmark Suite (`bench/rust-suite/`)

Modernized, zero-subprocess, zero-tolerance parity replacement for the Rust in-process harness from `evmts/evm-benchmarks`.

## Architecture

- **`guillotine_bridge.zig`**: Thin C-ABI bridge exposing all Guillotine execution tiers and optimization toggles (`t0_cold`, `t1_nofusion_nocache`, `t1_fused_nocache`, `t1_fused_cached`, `t2_jit_cold`, `t2_jit_warm`) compiled in both `ReleaseFast` (`libguillotine_rust_suite_fast.so`) and `ReleaseSafe` (`libguillotine_rust_suite_safe.so`).
- **`crates/suite-core`**: Unified `EvmBackend` + `PreparedWorkload` trait, `dlopen`-backed Guillotine multi-profile loader, adaptive high-precision sampler, and 0-tolerance differential parity checker (`success`, `gas_used`, `output_sha256`).
- **`crates/bench-uncached`**: Symmetric **Keccak OFF** in-process suite comparing Guillotine (`T0`, `T1 unfused`, `T1 fused ReleaseFast`, `T1 fused ReleaseSafe`), `evm2` nightly (`--cfg tco`), `revm` v43, and `ethrex-levm`. Also includes `fixture_gen` to deploy constructor-backed Solidity fixtures via `revm` v43.
- **`crates/bench-cached`**: Symmetric **131k Keccak Cache ON** in-process suite comparing Guillotine (`ReleaseFast` & `ReleaseSafe` + `enable_keccak_cache = true`), `evm2` nightly (`--cfg tco + keccak-cache-global`), and `revm` v43 (`+ keccak-cache-global`).
- **`crates/bench-jit`**: In-process JIT comparison of Guillotine Zero-LLVM Tier 2 JIT (`cold` & `warm`, `ReleaseFast` & `ReleaseSafe`) vs `evm2` LLVM 23.1.7 JIT (`cold` & `warm`).
- **`fixtures/`**: 23 curated, reproducible Solidity contracts and canonical JSON pre-states (with real constructor deployments for `ContractCalls`, `Erc20Approval`, `Erc20Mint`, and `Erc20Transfer`).

## Running

```bash
# 1. Build ReleaseFast + ReleaseSafe Guillotine bridges
zig build bench-rust-bridge -Doptimize=ReleaseFast -Dcpu=native -Dstrip=true

# 2. Build and run each symmetric crate (pinned to an idle core)
EVM2_DISPATCH_BACKEND=tco RUSTFLAGS="-C target-cpu=native" \
  cargo +nightly-2026-12-03 build --release --manifest-path bench/rust-suite/crates/bench-uncached/Cargo.toml
taskset -c 24 ./target/release/bench-uncached \
  --fixtures bench/rust-suite/fixtures \
  --lib-fast zig-out/lib/libguillotine_rust_suite_fast.so \
  --lib-safe zig-out/lib/libguillotine_rust_suite_safe.so \
  --out results-uncached.json
```
