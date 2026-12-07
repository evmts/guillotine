# Guillotine SDKs

Guillotine officially ships four integration surfaces:

| Surface | Source | Use |
| --- | --- | --- |
| Zig native bindings | Repository root, `src/root.zig` | Import `evm`, `voltaire`, `crypto`, `precompiles`, `layer2`, and `chains` directly from Zig. |
| EVMC ABI v12 | [`c/include/evmc_guillotine.h`](c/include/evmc_guillotine.h), `src/evmc_c_api.zig` | Drop-in EVMC v12 VM (`evmc_create_guillotine`) for Ethereum clients. |
| C ABI v4 | [`c/`](c/), `src/evm_c_api.zig` | Embed the native EVM with external state callbacks, execution tiers, Block-STM parallel blocks, or build custom language SDKs. |
| `@tevm/guillotine` TypeScript package | [`typescript/`](typescript/) | Call the native EVM from **Node.js ≥ 20** (Node-API `guillotine.node`) or **Bun ≥ 1.1** (Node-API or `bun:ffi`). |

The C, EVMC, and TypeScript APIs are in beta.

The TypeScript package loads the zero-`node-gyp` Node-API addon `guillotine.node`
on Node.js (and optionally Bun), or `libguillotine_ffi` through `bun:ffi` on Bun.
It checks `GUILLOTINE_NAPI_PATH`, `GUILLOTINE_LIB_PATH`, and
`prebuilds/<platform>-<arch>/` (`bun run build:native` populates that directory).
For browser and edge environments, see the WASM guidance below.

Python, Go, Rust, Swift, Kotlin/JNI, and direct `bun:ffi` integrations are
custom SDKs built on the C ABI, not separately maintained packages in this
repository. Start with [Building custom SDKs](../docs/building-custom-sdks.md)
and the [SDK builder skill](../.agents/skills/guillotine-sdk-builder/SKILL.md)
(also at [`skills/guillotine-sdk-builder`](../skills/guillotine-sdk-builder/SKILL.md)).

## Zero-build native installation

The release workflow packages `guillotine.node` and the matching FFI library
for **darwin-arm64** and **linux-x64** into the TypeScript package. Node.js loads
the Node-API prebuild; Bun can use Node-API or FFI. These shipped binaries avoid
a local Zig/Rust/node-gyp build on the supported platforms (Linux requires
glibc >= 2.28). See the [installation guide](../docs/src/pages/installation.mdx)
for standalone C library downloads and prerequisites for source builds.
Other platform/architecture combinations need a source build; the presence of
a build-graph target does not mean a release prebuild is shipped.

## Build from the repository root

Use Zig `0.17.1` (pinned in `build.zig.zon`):

```sh
zig build shared -Doptimize=ReleaseFast -Dstrip=true
zig build napi   -Doptimize=ReleaseFast -Dstrip=true
zig build evmc   -Doptimize=ReleaseFast -Dstrip=true
zig build static
```

Native artifacts are installed under `zig-out/lib/`:

- C ABI v4 shared: `libguillotine_ffi.dylib` on macOS, `libguillotine_ffi.so` on Linux.
- Node-API addon: `guillotine.node`.
- EVMC v12 shared: `libguillotine_evmc.dylib` on macOS, `libguillotine_evmc.so` on Linux.
- Static: `libguillotine_ffi_static.a`.

The [C header](c/include/guillotine.h) and [EVMC header](c/include/evmc_guillotine.h)
declare the native ABIs. The [custom SDK guide](../docs/building-custom-sdks.md)
covers exported symbols, struct layouts, ownership, errors, threading, linking,
and language templates.

## Tests

```sh
zig build test-evmc                    # EVMC ABI v12 integration tests
make -f sdks/c/Makefile test           # C ABI v1–v4, layout, and safety tests
cd sdks/typescript && bun test         # Bun FFI & Node-API TypeScript tests (353 tests)
cd sdks/typescript && npm run test:node # Node.js native Node-API E2E tests
```


## Browser and edge WASM

The native TypeScript SDK loads Node-API or Bun FFI and cannot run in a browser
or an edge isolate without native-library support. For a standalone WASM ABI,
start with [guillotine-mini](https://github.com/evmts/guillotine-mini), the compact
reference EVM, and follow that repository's build and embedding instructions.

The optimized Guillotine engine also has measured WASM builds. Commit
[`c23a2689`](https://github.com/evmts/guillotine/commit/c23a2689c40156b86c34e45cc1cc3d01d24972d6)
reduced size roughly **3–4×** with `ReleaseSmall`: its recorded Linux x86_64_v3
two-fork (Osaka + Cancun) native builds were 1.00–1.27 MiB (3.1–4.8× smaller).
The two-fork WASM experiment with `wasm-opt -Oz` was 644 KB raw / 172.9 KB
Brotli-11, versus a 710 KB compressed baseline (4.1× smaller).
These measurements depend on fork selection, optimizer and compression; they
are not a size guarantee for arbitrary builds.

There is currently no root WASM engine build target or published browser SDK.
Embedding the optimized engine requires a custom WASM entry point, explicit
state/allocator imports and exports, and validation on the target runtime.
Enable WASM tail-call dispatch only where the runtime supports that feature;
native JIT tiers are not a browser execution path. For native size-sensitive
embedding, build `zig build static -Doptimize=ReleaseSmall`. Keep
`ReleaseSafe` when runtime safety checks are required: `ReleaseSmall` omits them.
