# Guillotine Test Suite

This directory contains integration, differential, opcode, fusion, fuzz, JIT, C ABI, and official Ethereum Execution Spec tests. Unit tests live inline in `src/**/*.zig` (`zig build test-unit`) and library tests live in `lib/` (`zig build test-lib`).

## Directory Layout

```text
test/
├── c_api/          # C ABI extension, tracing, and simulation tests
├── differential/   # Differential tests comparing Frame against MinimalEvm
├── evm/            # EVM integration tests and per-opcode tests (evm/opcodes/)
├── frame/          # Frame debug / pretty-print tests
├── fusion/         # Superinstruction bounds, detection, and execution tests
├── fuzz/           # Zig fuzz targets, havoc campaign, and Lean differential fuzzer
├── jit/            # Native AArch64, x86-64, and Tier 3 JIT compiler tests
├── official/       # Official Ethereum Execution Spec Tests (EEST) smoke & state runners
├── provider/       # JSON-RPC provider mock and integration tests
├── root.zig        # Aggregator for `zig build test-integration`
└── *.zig           # Focused standalone suites (evmc, fusions, blob gas, fixtures, tracing)
```

## Common Commands

Run all commands from the repository root (requires Zig `0.17.1`):

```console
$ zig build check                 # Fast static hygiene, ast-check, fmt, TigerStyle, memory audit
$ zig build test                  # All self-contained suites (unit, opcodes, integration, L2, precompiles, fusions, modexp, fuzz, jit)
$ zig build test-unit             # Inline unit tests from src/root.zig
$ zig build test-opcodes          # Per-opcode differential tests (test/evm/opcodes/)
$ zig build test-integration      # Integration & differential tests (test/root.zig)
$ zig build test-fusions          # Fusion detection, dispatch, and differential tests
$ zig build test-jit              # Native AArch64 & x86-64 JIT tests
$ zig build test-chains           # Multi-chain framework & Polygon PoS tests
$ zig build test-layer2           # Base, OP Stack & Arbitrum L2 tests
$ zig build test-precompiles      # Precompile integration tests (SHA256..KZG)
$ zig build test-fuzz             # Fuzz target corpus replay (add --fuzz on Linux)
```

### Official Ethereum Execution Spec Tests (EEST)

```console
$ ./scripts/fetch-eest-fixtures.sh
$ zig build state-tests -Doptimize=ReleaseSafe
$ zig build state-tests -Doptimize=ReleaseSafe -Devm-enable-fusion=false
```

### Havoc Fuzzing & Lean Differential Fuzzing

```console
$ zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=60 --threads=8
$ FUZZ_ITERS=2000 zig build test-lean-diff -Doptimize=ReleaseSafe
```

### Filtering Specific Tests

```console
$ zig build test-opcodes -Dtest-filter='ADD opcode'
$ zig build test-integration -Dtest-filter='trace validation'
$ zig build test-unit -Dtest-filter='stack'
```

## Notes

- Zig's test runner prints **no output when all tests pass**. Only failures emit output.
- Tests should be self-contained with explicit setup and `defer` cleanup using `std.testing.allocator` so memory leaks fail immediately.
- See [docs/dev/TESTING.md](../docs/dev/TESTING.md) for the full testing and debugging guide.
