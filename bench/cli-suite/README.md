# Multi-Language CLI Benchmark Suite (`bench/cli-suite/`)

Modernized replacement for the multi-language CLI harness from `evmts/evm-benchmarks`, measuring both **cold process startup + single-run latency** and **warm `--internal-runs N` execution** with explicit `--measure-startup` overhead isolation and 0-tolerance differential parity (`success`, `gas_used`, `output_sha256`).

## Runners (`runners/`)

| Runner | Language / Runtime | Engine |
|---|---|---|
| `guillotine-zig` | Native Zig binary | Guillotine EVM (direct module) |
| `guillotine-rs` | Native Rust binary | Guillotine C ABI (`libguillotine_ffi.so`) |
| `evm2-nightly-tco` | Native Rust binary | Alloy `evm2` nightly (`--cfg tco`) |
| `revm-v43` | Native Rust binary | BlueAlloy `revm` v43 |
| `guillotine-bun` | Bun (`bun run`) | `@tevm/guillotine` Bun FFI (`sdks/typescript`) |
| `guillotine-bun-aot` | Bun AOT (`bun build --compile`) | `@tevm/guillotine` standalone AOT binary |
| `tevm-bun` | Bun (`bun run`) | Zig-based `evmts/tevm` (`@evmts/zevm` `NativeNode`) |
| `tevm-bun-aot` | Bun AOT (`bun build --compile`) | Zig-based `evmts/tevm` (`@evmts/zevm`) AOT binary |
| `guillotine-python` | Python 3 (`ctypes`) | Guillotine C ABI (`libguillotine_ffi.so`) |

## Orchestrator

`run_cli_suite.py` pins every invocation with `taskset -c <core>`, measures `--measure-startup` first, then measures `--internal-runs 1` (cold wall + exec) and `--internal-runs N` (warm amortized per-run exec) with strict parity verification.
