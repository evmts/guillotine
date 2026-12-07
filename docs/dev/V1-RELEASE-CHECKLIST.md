# v1.0.0 release readiness

This is a release gate checklist, not a declaration that v1.0.0 has shipped or
that an independent security audit has passed. Record the release revision,
owner, command results and artifact digests before checking each gate.

## Public API and semver lock

- [ ] Freeze the documented Zig public modules: `evm`, `voltaire`, `crypto`,
  `precompiles`, `layer2`, and `chains`. Compile consumer examples against the
  release candidate with Zig 0.17.1.
- [ ] Inventory public types, function signatures, errors, defaults and ownership
  contracts. In the 1.x series, compatible additions are minor releases and
  fixes are patch releases; incompatible API or semantic changes require a
  major version. Internal source paths are not the supported import surface.
- [ ] Publish the compiler compatibility policy. Pin Zig 0.17.1; do not imply
  compatibility with arbitrary Zig versions. Review compiler upgrades against
  the public API and consumer build matrix.
- [ ] Align the package manifests, changelog, release workflow and tagged docs.
  Distinguish planned v1 guarantees from the current beta API.

## C ABI stability and zero-build distribution

- [ ] Freeze the existing C ABI v1–v4 exports, signatures, calling conventions,
  struct layouts, enum values and ownership/error contracts in
  `sdks/c/include/guillotine.h`. Preserve existing symbols throughout 1.x;
  incompatible layouts need a new versioned entry point, never silent reuse.
- [ ] Verify C header/export parity, ABI layout tests, null/invalid input handling,
  callback lifetimes and matching free functions. Run the C and EVMC suites;
  preserve the separate EVMC v12 contract.
- [ ] Smoke-test each advertised release prebuild on a clean machine with no
  Zig, Cargo or node-gyp installed. Cover Node-API loading and Bun FFI,
  architecture selection, shared-library dependencies and minimum glibc.
- [ ] Attach artifact checksums and provenance to the release. Verify that npm
  packaging actually includes the documented prebuilds; a local
  `build:native` command alone does not prove zero-build installation.
- [ ] Publish explicit unsupported-platform behavior and source-build guidance.
  Do not advertise a browser SDK based only on experimental WASM measurements.

## Pre-audit readiness

- [ ] Run `zig build check`, `zig build check-memory-audit`, `zig build`,
  `zig build test-unit`, `zig build test-opcodes`, `zig build test-chains`
  and `zig build test-layer2` on the release candidate.
- [ ] Run integration, precompile, JIT, fuzz and official EEST suites; retain
  fixture revisions and logs. Resolve crashes and consensus mismatches.
- [ ] Run the formal verification gates with their pinned toolchains; retain
  proof/source-pin evidence and document the scope not covered by proofs.
- [ ] Reconcile every allocation/free scope with MEMORY.md. Exercise allocation
  failure paths, rollback behavior and host callback errors.
- [ ] Give auditors an immutable source revision, threat model, supported forks,
  chain capability matrix, known limitations and reproducible build artifacts.
  Track external audit findings separately; passing internal tests is not an audit.

## Core modularization plan

The first pass extracts state snapshot serialization and teardown to
`src/evm/state_dump.zig`. `Evm.StateDump` remains a public alias and
`Evm.dumpState` delegates. The allocator, touched-account iteration, delegated
EOA designators, zero-storage filtering and error unwinding remain unchanged.
No instruction dispatch, gas accounting or JIT hot path is moved.

- [ ] Verify delegated/empty accounts, fee-recipient inclusion, disabled tracking
  and allocation-failure cleanup against the existing state-dump regressions.
- [ ] For subsequent passes, isolate authorization processing, system calls and
  transaction setup only after documenting dependencies and ownership.
- [ ] Keep extracted files under 500 lines, runtime functions at most 70 lines,
  and lines at most 120 characters. Keep public entry points in `evm.zig`.
- [ ] Move one subsystem at a time, update MEMORY.md paths/scopes, and require
  differential tests before and after. Compare benchmark results before
  accepting any change that touches instruction execution or cache layout.

The remaining `evm.zig` monolith exceeds the target size; this first extraction
does not claim full TigerStyle modularity compliance.

## Browser and edge release scope

Document the ReleaseSmall measurements from commit `c23a2689` with their
two-fork configuration and compression settings. Keep the optimized engine's
custom WASM embedding work distinct from the standalone guillotine-mini ABI.
A supported browser release needs its own reproducible build target, runtime
feature matrix, loader, host-state contract and browser/edge tests.
