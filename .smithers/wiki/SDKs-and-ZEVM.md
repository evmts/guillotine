---
title: SDKs and Tevm / ZEVM Ecosystem
tags: [sdks, ffi, zevm, voltaire]
---

# SDKs and Tevm / ZEVM Ecosystem

Guillotine is designed to be embedded cleanly from Zig, C, TypeScript, and any language with a C FFI, while dogfooding Smithers Cloud across the Tevm ecosystem.

## Four Supported Surfaces

1. **Zig package (`build.zig`, `build.zig.zon`, `src/modules.build.zig`)**: Exports 6 public modules — `evm`, `voltaire`, `crypto`, `precompiles`, `layer2`, and `chains` — via `b.addModule`. Consumers install with `zig fetch --save=guillotine https://github.com/evmts/guillotine/archive/refs/tags/v0.1.1.tar.gz`.
2. **C ABI v1–v4 (`src/evm_c_api.zig`, `src/evm_c_api_block.zig`, `src/bytecode/bytecode_c.zig`, `sdks/c/include/guillotine.h`)**: Exports `66` C symbols in `libguillotine_ffi.dylib` (macOS arm64) and `libguillotine_ffi.so` (Linux x86_64, `glibc >= 2.28`), verified by `scripts/check-c-abi-parity.py`. Runs in embedded mode (`guillotine_embedded = true`), guaranteeing monotonic handles, execution tier controls, Block-STM parallel blocks, and zero host aborts.
3. **EVMC ABI v12 (`src/evmc_c_api.zig`, `sdks/c/include/evmc_guillotine.h`)**: Standard drop-in EVMC v12 shared library (`2` exported symbols, `zig build evmc`).
4. **TypeScript SDK (`@tevm/guillotine`, `sdks/typescript/`)**: Ships zero-`node-gyp` Node-API (`guillotine.node`, Node.js ≥ 20) and Bun FFI (`libguillotine_ffi`, Bun ≥ 1.1) prebuilds with strict TypeScript types and `353` passing Bun tests plus Node.js E2E, N-API parity, and shrinking fuzz suites.

For Python, Go, Rust, Swift, or Kotlin bindings, use the Custom SDK Builder skill (`.agents/skills/guillotine-sdk-builder/SKILL.md` and `docs/building-custom-sdks.md`).

## Dogfooding Across Tevm Repositories

- **`evmts/voltaire`** (`https://smithers.sh/evmts/voltaire`): Supplies core Ethereum primitives and native cryptography (`blst`, `c-kzg-4844`, `libcrypto_wrappers.a`) vendored into `lib/voltaire/`.
- **`evmts/zevm`** (`https://smithers.sh/evmts/zevm`): Embeddable Zig Ethereum node with JSON-RPC, beacon light client, and N-API bindings sharing the same `smthrs` incremental graph and `build.smithers.sh` cloud object store.
- **`evmts/guillotine-mini`**: Standalone readable reference EVM for spec clarity and cross-checking.
- **`evmts/guillotine-rs`**: REVM 30-compatible Rust EVM adapter backed by vendored `guillotine-mini`.

All agents operating across these repositories connect to their respective `https://smithers.sh/evmts/<repo>/mcp` endpoints using one-time PKCE auth (`scripts/smithers-auth.mjs`) to create issues, draft TODOs, inspect PRs, and land stacked changesets cleanly (`[[Trust-Model-and-Factory]]`).

## Related Pages

- [[Overview]]
- [[Trust-Model-and-Factory]]
- [[TigerStyle-and-Safety]]
- [[Mythical-History]]
