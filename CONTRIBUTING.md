# Contributing to Guillotine

Thank you for your interest in contributing to Guillotine.

This document explains the workflow, safety rules, and verification gates for contributing to the project.

## AI-Assisted Contributions

**AI-assisted contributions are welcome with proper disclosure.** If you use AI tools (like GitHub Copilot, Claude, ChatGPT, etc.) to generate code:

1. **Disclose AI usage** at the top of your PR description
2. **Include all prompts** used to generate the changes
3. **Provide a human-written description** explaining:
   - Why the change is desired
   - What problem it solves
   - Link to any related issues
4. **Review and understand** all AI-generated code before submitting
5. **Take responsibility** for the correctness and quality of the code
6. **Run all tests** including differential tests against revm/MinimalEvm

Example PR description:

```
## AI Disclosure
This PR contains AI-generated code using Claude.

### Prompts used:
- "Add error handling for invalid bytecode in the EVM parser"
- "Write tests for the new error cases"

### Human Description:
This change adds proper error handling for malformed bytecode that was causing panics in production. Fixes #123.

### Testing:
- ✅ zig build test-opcodes passes
- ✅ Differential tests against revm pass
- ✅ No performance regression in benchmarks
```

If your contribution is large please open a discussion to chat about the change before doing the work.

## Smithers Cloud Factory & Execution Trust Model

Guillotine is built publicly through the [Smithers Cloud Coding Factory](https://smithers.sh/evmts/guillotine) with a live [Lighthouse Backpressure Audit](https://guillotine.tevm.sh/audit.html), [Engineering Wiki & Mythical History](https://guillotine.tevm.sh/wiki.html), and public MCP server at `https://smithers.sh/evmts/guillotine/mcp`.

- **Untrusted runs are encouraged**: Contributors and viewers can run the full incremental build graph (`scripts/smthrs`), opcode differential suites, and Uphill backpressure checks locally and on pull requests using **read-only** access to the shared `https://build.smithers.sh` cache.
- **Cache poisoning and gate bypass are blocked**: Untrusted runs and fork PRs never receive `SMITHERS_CACHE_WRITE_TOKEN`, release credentials, or merge authority. Only Smithers-controlled sandboxes and maintainer pushes to `main` populate the shared cache and satisfy merge or release gates.
- **One-time agent authentication**: See [.smithers/mcp/README.md](.smithers/mcp/README.md) and `node scripts/smithers-auth.mjs --help` for OAuth 2.1 DCR + PKCE and one-time BYOA sandbox attach instructions.

## Critical Safety Requirements

**⚠️ WARNING: This is mission-critical financial infrastructure.** ANY bug can result in catastrophic loss of funds. Please follow these requirements:

### Zero Tolerance Policy

- ❌ **NO** broken builds or failing tests
- ❌ **NO** stub implementations (`error.NotImplemented`)
- ❌ **NO** commented-out code (use Git for history)
- ❌ **NO** `std.debug.print` in production code (use `log.zig`)
- ❌ **NO** skipping tests or disabling problematic code

### Memory Safety

- **Always** pair allocations with `defer` or `errdefer`
- **Always** validate memory bounds before access
- **Always** zero-initialize expanded memory regions
- **Never** leak memory - proper cleanup is mandatory
- **Audit every allocation and free**: any new or modified allocation, growth, OS mapping, thread spawn, or free in production code must be recorded with its proof tier and safety argument in [MEMORY.md](MEMORY.md) and pass `zig build check-memory-audit`

### Testing Requirements

- **Every** code change must pass `zig build check && zig build && zig build test-opcodes`
- **Critical** changes require differential testing against `MinimalEvm` / `revm`
- **Gas costs** must match Yellow Paper specification exactly
- **Stack operations** must validate depth before execution

## Code of Conduct

We are committed to providing a welcoming and inclusive environment. All contributors are expected to:

- Be respectful and considerate in all interactions
- Welcome newcomers and help them get started
- Focus on constructive criticism and collaborative problem-solving
- Respect differing viewpoints and experiences

## Project structure

### Source Directory Structure

```
src/
├── _test_utils/         # Testing utilities and fixtures
├── block/               # Block/tx context & Block-STM parallel executor
├── bytecode/            # Bytecode parsing, validation, and analysis
├── chains/              # Multi-chain EVM specs, comptime profiles, ChainHost & Polygon PoS
├── core/                # Formally verified arithmetic, memory & EthLib-refined EVM kernels
├── eips_and_hardforks/  # EIP implementations and hardfork configurations
├── frame/               # Execution frame, Tier 0 baseline/TCO, block-by-block Tier 1, EIP-8141 state
├── instructions/        # EVM opcode & synthetic fusion handlers + KeccakCache
├── internal/            # Internal utilities (SafetyCounter, SlabPool)
├── jit/                 # Zero-LLVM native AArch64 & x86_64 Tier 2 JIT (Ski-Rental, async BG, audit)
├── kzg/                 # KZG commitment scheme support
├── layer2/              # Base (Bedrock–Denim stateful native precompiles), OP Stack, experimental Arbitrum Nitro
├── memory/              # EVM memory management & FrameMemoryPool
├── opcodes/             # Opcode definitions and metadata tables
├── preprocessor/        # Single-pass dispatch schedule & jump-table compiler
├── provider/            # RPC provider interfaces & bounded HTTP transport
├── solidity/            # Solidity compiler integration
├── stack/               # EVM stack implementation
├── storage/             # Database, SlotStore, UndoLog, Journal, AccessList, state_root
├── tracer/              # Lockstep differential tracer & MinimalEvm
│   ├── minimal_evm.zig  # Standalone readable reference interpreter for testing
│   └── pc_tracker.zig   # Execution flow tracking
├── trie/                # Iterative Merkle Patricia Trie implementation
├── chains_package.zig   # Public `chains` Zig package module
├── layer2_package.zig   # Public `layer2` Zig package module
├── evm.zig              # Core comptime-specialized Evm engine
├── tx_runner.zig        # Full transaction admission, fees, execution, EIP-8141, settlement
├── evm_c_api.zig        # C ABI v1–v4 FFI exports (libguillotine_ffi, 66 symbols)
├── evm_c_api_block.zig  # C ABI v4 parallel Block-STM FFI exports
└── evmc_c_api.zig       # EVMC ABI v12 shared library (libguillotine_evmc)
```

Ethereum primitives, cryptography (`secp256k1`, `blst`, `c-kzg`, `aws-lc-rs`, `ark-bn254`), and precompiles (`0x01`–`0x11`, `0x100`) live in the vendored `lib/voltaire/` package.

### Build System

- `build.zig` & `build.zig.zon` — Root Zig `0.17.1` build graph, public modules (`evm`, `voltaire`, `crypto`, `precompiles`, `layer2`, `chains`), static hygiene (`zig build check`), and test/verification targets
- `src/modules.build.zig` — Internal module wiring
- `bench/bench_step.zig` — ReleaseFast benchmark targets (`bench`, `bench-micro`, `bench-blocks`, `bench-chains`, `bench-jit-audit`, `bench-compare-build`, `bench-evm2-bridge`)
- `.smithers/PACKAGE.ts` — Incremental Smithers build and doc-freshness targets

### Key Files

- `src/evm.zig` - Core EVM implementation
- `src/tx_runner.zig` - Transaction lifecycle (admission, EIP-1559/4844/7702, gas refunds, settlement)
- `src/frame/frame.zig` - Execution frame and hot register-ABI dispatch context
- `src/instructions/*.zig` - Individual opcode and synthetic fusion handlers
- `src/jit/` - Zero-LLVM AArch64 & x86_64 native JIT compiler
- `src/tracer/tracer.zig` - Execution tracing and debugging infrastructure
- `src/tracer/minimal_evm.zig` - Standalone reference EVM for differential testing
- `src/preprocessor/dispatch.zig` - Single-pass bytecode dispatch schedule compiler
- `src/root.zig` - Module root exports
- `build.zig` - Main build configuration

## Code Quality Standards

### Assertion and Error Handling

- Use `tracer.assert()` with descriptive messages for runtime validation
- Provide clear error messages that help debugging
- Handle all error cases explicitly - no silent failures
- Use `errdefer` for cleanup on error paths

### Documentation

- Every production subsystem directory under `src/` must maintain a concise `README.md` (checked by Uphill)
- Keep subsystem documentation close to code and keep relative Markdown links valid
- See `docs/dev/CONTRIBUTING.md` and `docs/src/pages/contributing.mdx` for full contributor guidance

### Performance Considerations

- Use `_unsafe` operations only after validation
- Implement tail call optimization for opcode dispatch
- Cache frequently accessed data
- Profile before optimizing

## Getting Started

1. **Fork the repository** on GitHub
2. **Clone your fork** locally:
   ```bash
   git clone https://github.com/YOUR-USERNAME/Guillotine.git
   cd Guillotine
   ```
3. **Add upstream remote**:
   ```bash
   git remote add upstream https://github.com/evmts/Guillotine.git
   ```
4. **Create a feature branch**:
   ```bash
   git checkout -b feature/your-feature-name
   ```

## Development Setup

### Prerequisites

- **Zig 0.17.1** (stock toolchain; 0.15.x and 0.16.x fail to parse or build this tree)
- Git
- Rust toolchain (stable; automatically invoked by `zig build` for Voltaire's crypto wrappers, `lib/ark`, and `lib/foundry-compilers`)
- Bun ≥ 1.1 and/or Node.js ≥ 20 if working on `sdks/typescript`, `docs/`, or `bench/`

### Building the Project

#### First-time Setup (Fresh Machine)

When building on a fresh machine or after a fresh clone, initialize submodules:

```bash
# Initialize and update git submodules
git submodule update --init --recursive

# Build the project (Zig automatically runs cargo build for Rust dependencies)
zig build

# Run the opcode differential test suite
zig build test-opcodes
```

**Note**: The Zig build system automatically runs `cargo build` as a dependency step when building Rust libraries. On the first build, this may take longer as Cargo downloads and compiles dependencies.

#### Regular Development

```bash
# Build the project
zig build

# Run all tests
zig build test

# Run specific opcode tests
zig build test-opcodes
```

#### Test Filtering

You can run specific tests using the `-Dtest-filter` option:

```bash
# Run tests matching a specific pattern
zig build test -Dtest-filter='trace validation'

# Run specific opcode tests
zig build test-opcodes -Dtest-filter='ADD opcode'

# Run multiple specific tests (repeat the flag)
zig build test-opcodes -Dtest-filter='ADD' -Dtest-filter='SUB'

# Run tests for a specific function
zig build test -Dtest-filter='get_balance'
```

### Development Workflow

1. **Always verify builds**: After any code change, run:
   ```bash
   zig build && zig build test-opcodes
   ```
2. **Enable debug logging** in tests when needed:
   ```zig
   test {
       std.testing.log_level = .debug;
   }
   ```
3. **Use tracer assertions** for debugging instead of `std.debug.assert`:

   ```zig
   // Good - provides context on failure
   self.getTracer().assert(condition, "descriptive message");

   // Avoid - no context on failure
   std.debug.assert(condition);
   ```

4. **Test against MinimalEvm** for correctness verification:
   ```bash
   zig build test-fixtures-differential  # Differential fixture tests
   zig build test-integration -Dtest-filter='differential'
   ```

## Troubleshooting

### Common Build Issues

#### Rust Dependency Errors (svm-rs-builds)

If you see errors like `SOLC_VERSION_0_8_31 is defined multiple times`:

```bash
# Update the problematic dependency
cargo update -p svm-rs-builds

# Clean and rebuild
rm -rf target/ .zig-cache/
zig build
```

#### Zig Version Mismatch

If you see parse errors (for example `**` array repetition) or other std API errors:

```bash
# Check your Zig version
zig version

# Must be exactly 0.17.1
# Use zvm to manage versions:
zvm install 0.17.1
zvm use 0.17.1
```

#### Submodule Not Initialized

If specs tests fail to find test files:

```bash
git submodule update --init --recursive
```

#### Cargo Build Fails

Ensure Rust toolchain is installed:

```bash
# Check Rust version (1.75+ recommended)
rustc --version

# If not installed:
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
```

### Test Failures

- **Memory leak detected**: Check that all allocations have corresponding `defer` cleanup
- **No output from tests**: This is normal - Zig tests only output on failure
