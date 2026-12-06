---
title: SDKs and Tevm / ZEVM Ecosystem
tags: [sdks, ffi, zevm, voltaire]
---

# SDKs and Tevm / ZEVM Ecosystem

Guillotine is designed to be embedded cleanly from Zig, C, TypeScript, and any language with a C FFI as the high-performance execution engine in the Tevm Ethereum stack.

## Four Supported Surfaces

1. **Zig package (`build.zig`, `build.zig.zon`, `src/modules.build.zig`)**: Exports 6 public modules — `evm`, `voltaire`, `crypto`, `precompiles`, `layer2`, and `chains` — via `b.addModule`. Consumers install with `zig fetch --save=guillotine https://github.com/evmts/guillotine/archive/refs/tags/v0.1.1.tar.gz`.
2. **C ABI v1–v4 (`src/evm_c_api.zig`, `src/evm_c_api_block.zig`, `src/bytecode/bytecode_c.zig`, `sdks/c/include/guillotine.h`)**: Exports `66` C symbols in `libguillotine_ffi.dylib` (macOS arm64) and `libguillotine_ffi.so` (Linux x86_64, `glibc >= 2.28`), verified by `scripts/check-c-abi-parity.py`. Runs in embedded mode (`guillotine_embedded = true`), guaranteeing monotonic handles, execution tier controls, Block-STM parallel blocks, and zero host aborts.
3. **EVMC ABI v12 (`src/evmc_c_api.zig`, `sdks/c/include/evmc_guillotine.h`)**: Standard drop-in EVMC v12 shared library (`2` exported symbols, `zig build evmc`).
4. **TypeScript SDK (`@tevm/guillotine`, `sdks/typescript/`)**: Ships zero-`node-gyp` Node-API (`guillotine.node`, Node.js ≥ 20) and Bun FFI (`libguillotine_ffi`, Bun ≥ 1.1) prebuilds with strict TypeScript types and `353` passing Bun tests plus Node.js E2E, N-API parity, and shrinking fuzz suites.

For Python, Go, Rust, Swift, or Kotlin bindings, use the Custom SDK Builder skill (`.agents/skills/guillotine-sdk-builder/SKILL.md` and `docs/building-custom-sdks.md`).

## The Tevm Ethereum Stack

- **Primitives & Crypto (Foundation)**:
  - **`evmts/voltaire`** (`https://voltaire.tevm.sh`): Ethereum primitives (`Address`, `Hash`, `U256`, RLP, ABI, SSZ) and native cryptography (`blst`, `c-kzg-4844`, `libcrypto_wrappers.a`) in Zig, TypeScript, and C ABI; vendored into Guillotine at `lib/voltaire/`.
- **EVM Engines**:
  - **`evmts/guillotine`** (`https://guillotine.tevm.sh`, this repository): High-performance Zig `0.17.1` EVM (3-tier adaptive execution, native JIT, Block-STM, OP Stack/Base Denim L2, Polygon PoS multi-chain, Bogotá/Hegotá PQ).
  - **`evmts/guillotine-mini`** (`https://mini.tevm.sh`): Minimal, spec-first Zig reference EVM (Frontier–Osaka + Bogotá EIP-8141, compact WASM ABI, Lean 4 oracle).
  - **`evmts/guillotine-rs`**: REVM-compatible Rust EVM adapter backed by vendored `guillotine-mini`.
- **Execution Nodes & Plugins**:
  - **`evmts/zevm`** (`https://zevm.sh`): Embeddable Zig Ethereum execution and light-client node built on Voltaire and Guillotine (`flat_lsm` storage, JSON-RPC, Engine API, live Geth shadow-diff, MCP).
  - **`evmts/ape-zevm`**: ApeWorX Python plugin for ZEVM.
  - **`evmts/tevm`** (`https://tevm.sh`): TypeScript Ethereum node and developer toolkit for Browser, Bun, Deno, and Node.js.
  - **`evmts/tevm-effect`**: Effect-native Tevm interface over ZEVM and Voltaire.
- **App Frameworks & Flagship Apps**:
  - **`evmts/stax`** (`https://stack.tevm.sh`): Local-first, agentic full-stack Ethereum framework, Simulator Studio, and trustless wallet browser.
  - **`evmts/tevm-games`** (`https://games.tevm.sh`): Local-first browser arcade with Zig/WASM games and verifiable state channels on Base.
- **Benchmarks**:
  - **`evmts/benchmark-methodology`** and **`evmts/evm-client-benchmarks`** (`https://benchmarks.tevm.sh`): Cross-client Ethereum execution benchmarks.

## Engineering & CI Tooling (Smithers)

Repository maintainers use **[Smithers](https://smithers.sh)** (`https://smithers.sh/evmts/<repo>`) as the engineering/CI/coding-factory platform for incremental target graphs (`smthrs`), remote build caching (`build.smithers.sh`), automated audits, and stacked PR landing (`[[Trust-Model-and-Factory]]`). Smithers is maintainer infrastructure only and is never required to consume or run Guillotine or any Tevm runtime.

## Related Pages

- [[Overview]]
- [[Trust-Model-and-Factory]]
- [[TigerStyle-and-Safety]]
- [[Mythical-History]]
