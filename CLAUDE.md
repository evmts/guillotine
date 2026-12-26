# CLAUDE.md

Follow the [Uphill rules](.agents/uphill/rules.md), which `uphill rules --write` rewrites from each metric's description: @.agents/uphill/rules.md

## MISSION CRITICAL SOFTWARE

**⚠️ WARNING: Mission-critical financial infrastructure - bugs cause fund loss.**

Every line of code must be correct. Zero error tolerance.

## Core Protocols

### Working Directory

**ALWAYS run commands from the repository root directory.** Never use `cd` except when debugging a submodule. All commands, builds, and tests are designed to run from root.

### Security

- Sensitive data detected (API keys/passwords/tokens): abort, explain, request sanitized prompt
- Memory safety: plan ownership/deallocation for every allocation
- Every change must be tested and verified
- Use SafetyCounter (`src/internal/safety_counter.zig`) for infinite loop prevention: `EvmConfig.loop_quota` caps analysis loops at 1M iterations in Debug and ReleaseSafe. Gas bounds execution; the tracer's instruction counter only logs, it never stops a run
- **CRITICAL: Crashes are SEVERE SECURITY BUGS** - Any crash (e.g., from `std.debug.assert`) indicates memory unsafety or missing validation. The EVM must ALWAYS return errors gracefully, never crash. Before fixing the bug that triggered the crash, FIRST fix the validation/error handling that allowed the crash to occur.

### Build Verification

**EVERY code change**: `zig build check && zig build && zig build test-opcodes`
**Any new/changed allocation or free**: update `MEMORY.md` and pass `zig build check-memory-audit`
**Any Lean 4 proof change (`verify/lean/**/*.lean`)**: read [`.agents/skills/writing-lean-proofs/SKILL.md`](.agents/skills/writing-lean-proofs/SKILL.md) first (Trail of Bits Lean 4 standards: pure-kernel axioms `[propext, Classical.choice, Quot.sound]` only, zero `sorry`/`admit`/`axiom`/`native_decide`/`bv_decide`, zero unscoped `set_option`, zero warnings across 23 linters), register any new `GuillotineVerify`/`GuillotineSpec` module in [`verify/lean/GuillotineLint/AxiomCheck.lean`](verify/lean/GuillotineLint/AxiomCheck.lean), and pass `zig build verify-lean-lint` (`scripts/verify-lean.sh --all --style-lint`).
**Exception**: `.md` files only

Follow TDD

For every code change, add or extend all four kinds of evidence for the behavior being changed.

- State the correctness property and verify it formally. Record which production functions or generated instructions implement the model, how the proof is tied to them, and any assumptions.
- Fuzz the changed path against an independent oracle or invariant. Record the seeds so that a failing case can be replayed.
- Add focused unit tests for the changed behavior, including its boundaries and failure cases.
- Exercise the normal entry point end to end. For transaction execution, compare status, gas, returned bytes and externally visible state, including rollback when the change can affect it.

Run these checks on the revision proposed for landing. Record the revision, commands, results, skips and any uncovered behavior. Rerun affected checks after a change to the implementation or its proof assumptions.

### Commit & Push to `main`

- Always commit and push verified work directly to `main` early and often (using `jj`).
- Do **not** treat `main` as protected or hesitate to push to it — leaving work uncommitted, unpushed, or stranded in limbo on a separate branch is dangerous and creates merge conflicts.
- Never stop with completed work unpushed or sitting on its own branch unless there is an explicit good reason.

### Debugging

- Bug not obvious = improve visibility first
- Use the MinimalEvm differential tests in `test/differential` (`zig build test-integration` runs them)

### Zero Tolerance

❌ Broken builds/tests
❌ Stub implementations (`error.NotImplemented`)
❌ Commented code (use Git)
❌ Test failures
❌ Invalid benchmarks
❌ `std.debug.print` in modules (use `log.zig`)
❌ `std.debug.assert` (use `tracer.assert()`)
❌ Skipping/commenting tests
❌ Any stub/fallback implementations
❌ **Swallowing errors with `catch` (e.g., `catch {}`, `catch &.{}`, `catch null`)**

**STOP and ask for help rather than stubbing.**

**WHY PLACEHOLDERS ARE BANNED**: Placeholder implementations create ambiguity - the human cannot tell if "Coming soon!" or simplified output means:
1. The AI couldn't solve it and gave up
2. The AI is planning to implement it later
3. The feature genuinely isn't ready yet
4. There's a technical blocker

This uncertainty wastes debugging time and erodes trust. Either implement it fully, explain why it can't be done, or ask for help. Never leave placeholders that pretend to work.

**NEVER swallow errors! Every error must be explicitly handled or propagated. Using `catch` to ignore errors can cause silent failures and fund loss.**

## Coding Standards

### Principles

- Minimal else statements
- Single word variables (`n` not `number`)
- Direct imports (`address.Address` not aliases)
- Tests in source files
- Defer patterns for cleanup
- Always follow allocations with defer/errDefer
- Descriptive variables (`top`, `value1`, `operand` not `a`, `b`)
- Logging: use `log.zig` (`log.debug`, `log.warn`)
- Assertions: `tracer.assert(condition, "message")`
- Stack semantics: LIFO order (first pop = top)

### Memory Management

```zig
// Pattern 1: Same scope
const thing = try allocator.create(Thing);
defer allocator.destroy(thing);

// Pattern 2: Ownership transfer
const thing = try allocator.create(Thing);
errdefer allocator.destroy(thing);
thing.* = try Thing.init(allocator);
return thing;
```

### ArrayList API (Zig 0.17.1)

**CRITICAL**: In Zig 0.17.1, `std.ArrayList(T)` returns an UNMANAGED type that requires allocator for all operations!

```zig
// CORRECT: std.ArrayList is UNMANAGED (no internal allocator)
var list = std.ArrayList(T){};  // Default initialization
// OR
const list = std.ArrayList(T).empty;  // Empty constant
// OR with capacity
var list = try std.ArrayList(T).initCapacity(allocator, 100);

// All operations REQUIRE allocator:
defer list.deinit(allocator);  // ✅ allocator REQUIRED
try list.append(allocator, item);  // ✅ allocator REQUIRED
try list.ensureCapacity(allocator, 100);  // ✅ allocator REQUIRED
_ = list.pop();  // No allocator needed for pop

// Direct access (no allocator needed):
list.items[0] = value;
list.items.len = 0;

// WRONG - This does NOT work in Zig 0.17.1:
var list = std.ArrayList(T).init(allocator);  // ❌ No init() method!
list.deinit();  // ❌ Missing required allocator
try list.append(item);  // ❌ Missing required allocator

// For managed ArrayList with internal allocator, use array_list module directly:
const array_list = @import("std").array_list;
var list = array_list.AlignedManaged(T, null).init(allocator);
defer list.deinit();  // No allocator needed for managed version
```

## Testing Philosophy

- NO abstractions - copy/paste setup
- NO helpers - self-contained tests
- Test failures = fix immediately
- Evidence-based debugging only
- **CRITICAL**: Zig tests output NOTHING when passing (no output = success)
- If tests produce no output, they PASSED successfully
- Only failed tests produce output

### Debug Logging in Tests

Enable with:
```zig
test {
    std.testing.log_level = .debug;
}
```

**IMPORTANT**: Even with `std.testing.log_level = .debug`, if the test passes, you will see NO OUTPUT. This is normal Zig behavior. No output means the test passed.

## Project Architecture

### Guillotine EVM

High-performance EVM: correctness, minimal allocations, strong typing.

### Module System

Use `zig build test` not `zig test`. Common error: "primitives" package requires module system.

### Key Components

**Core**: `evm.zig`, `tx_runner.zig`, `evm_config.zig`, `frame.zig`, `tco_tier0.zig`, `baseline_interpreter.zig`, `block_schedule.zig`, `frame_tx_state.zig` (EIP-8141), `stack.zig`, `memory.zig`, `dispatch.zig`, `core/verified_ops.zig`, `core/verified_evm*.zig`, `core/barrett_mulmod.zig`, `core/wide_arith.zig`
**Handlers**: `handlers_*.zig` (arithmetic, bitwise, comparison, context, frame [EIP-8141], jump, keccak + `keccak_cache.zig`, log, memory, stack, storage, system)
**Synthetic**: `handlers_*_synthetic.zig` (fused ops)
**Native JIT**: `src/jit/` (zero-LLVM AArch64 + x86_64 register-allocated Tier 2 JIT, online Ski-Rental admission `jit_cache.zig`, async background compiler `async_compiler.zig`, audit recorder `audit.zig`, macOS `MAP_JIT` / Linux dual RW/RX `memfd` `ExecPool`, direct host trampolines)
**Multi-Chain, Parallel & L2**: `src/chains/` & `src/chains_package.zig` (`ChainSpec`, 7 comptime `EvmProfiles`, `ChainHost`, Polygon PoS `137`/`80002`), `src/block/` (deterministic Block-STM parallel executor), `src/layer2/` (Base mainnet tip Bedrock–Denim stateful native precompiles & `BaseTime`, OP Stack Bedrock–Jovian, experimental Arbitrum Nitro)
**State**: `database.zig`, `slot_store.zig`, `undo_log.zig`, `journal.zig`, `access_list.zig`, `state_root.zig`, `memory_database.zig` (`src/storage/`)
**Bindings**: `evm_c_api.zig` & `evm_c_api_block.zig` (C ABI v1–v4, 66 symbols), `evmc_c_api.zig` & `evmc_host_db.zig` (EVMC ABI v12)
**External**: `call_params.zig`, `call_result.zig` (`src/frame/`); precompiles live in vendored `lib/voltaire/src/precompiles/` (imported as `precompiles`) plus opt-in PQ precompiles (`0x0200`–`0x0204`)
**Bytecode**: `bytecode.zig`, `bytecode_analyze.zig`, `bytecode_stats.zig`
**Infrastructure**: `tracer.zig`, `hardfork.zig`, `eips.zig`, `internal/safety_counter.zig`, `internal/slab_pool.zig`, `MEMORY.md` + `scripts/check-memory-audit.py`
**Tracer**: `minimal_evm.zig` (MinimalEvm, the reference interpreter), `pc_tracker.zig`, `minimal_evm_sync.zig` (Frame/MinimalEvm sync)

### Import Rules

```zig
// Good
const Evm = @import("evm");
const memory = @import("memory.zig");

// Bad - no parent imports
const Contract = @import("../frame/contract.zig");
```

## Commands

### Basic Commands
- `zig build` - Build the project
- `zig build test` - Run the self-contained suites: unit, opcodes, integration, layer2, precompiles, fusions, modexp, fuzz and jit (`specs` and `state-tests` need fetched fixtures and run separately)
- `zig build specs` - Run Ethereum execution spec tests
- `zig build test-integration` - Run integration tests from test/**/*.zig
- `zig build test-unit` - Run unit tests from src/**/*.zig
- `zig build test-lib` - Run library tests from lib/**/*.zig
- `zig build test-opcodes` - Run opcode differential tests

### Test Organization

**Test Categories:**
1. **Specs Tests** (`zig build specs`) - Ethereum execution spec compliance tests
2. **Integration Tests** (`zig build test-integration`) - Cross-module testing, differential testing, fixtures
3. **Unit Tests** (`zig build test-unit`) - Module-specific unit tests from src/
4. **Library Tests** (`zig build test-lib`) - External library wrapper tests

**Test Aggregator Files:**
- `src/root.zig` - Aggregates all unit tests from src/**/*.zig
- `test/root.zig` - Aggregates all integration tests from test/**/*.zig  
- `lib/root.zig` - Aggregates all library tests from lib/**/*.zig
- `test/specs/ethereum_specs_test.zig` - Ethereum spec test runner

### Test Filtering
Use `-Dtest-filter='<pattern>'` to run specific tests:
```bash
# Run specific test by name
zig build test-opcodes -Dtest-filter='ADD opcode'

# Run tests matching a pattern
zig build test-integration -Dtest-filter='trace validation'

# Filter unit tests
zig build test-unit -Dtest-filter='stack'
```

### Other Test & Check Commands
- `zig build check` - Fast (<5s) static gate: `ast-check`, `fmt`, block-aware TigerStyle (`scripts/check-tigerstyle.py`), unit-test inventory, C ABI parity, Lean hygiene, and solver-free SMT pin check
- `zig build check-memory-audit` - Enforce 100% coverage in `MEMORY.md` across all production Zig allocs/frees and Rust FFI exports
- `zig build test-fusions` - Fusion optimization tests (unit + dispatch + differential)
- `zig build test-modexp` - Vendored ModExp arithmetic and precompile tests
- `zig build test-precompiles` - Precompile integration vectors, including KZG point evaluation
- `zig build test-layer2` - Layer 2 (Base Bedrock–Denim, OP Stack, Arbitrum) unit & host tests
- `zig build test-chains` - Multi-chain unit and real-EVM host tests (`src/chains/`, Polygon PoS)
- `zig build test-bench` - Benchmark statistics, CLI and workload construction
- `zig build test-fuzz` / `test-fuzz-fast` - All 23 Zig fuzz modules (`144` test blocks; `test-fuzz-fast` runs `ReleaseFast` untraced paths; add `--fuzz` on Linux)
- `zig build fuzz-campaign -Doptimize=ReleaseSafe -- --seconds=N --threads=M` - Multi-threaded havoc fuzz campaign (`120` targets); failing inputs land in `.fuzz-crashes/`
- `zig build test-jit` - Native JIT tests (`src/jit`, `test/jit`)
- `zig build test-foundry-accel` - Foundry fuzz & invariant accelerator tests (`tools/foundry-accel/`); `zig build foundry-accel -Doptimize=ReleaseFast -- --project <dir>` or `node scripts/guillotine-foundry.mjs --project <dir>` runs a Foundry project's `test*`/`invariant*` functions on Guillotine
- `zig build test-gpu-evm` - Metal GPU EVM tests (`tools/gpu-evm/`, opt-in, macOS on Apple silicon); `zig build gpu-evm-example` runs a checked batch, `zig build gpu-evm -Doptimize=ReleaseFast -- --help` the benchmark, `gpu-evm-fuzz` and `gpu-evm-eest` the fuzzer and the state tests
- `zig build state-tests` - Official EEST state fixtures (`scripts/fetch-eest-fixtures.sh` first)
- `zig build verify-zean` / `verify-ethlib` - Zean direct Zig `0.17.1` AIR → Lean `4.35.0` proofs ([`GuillotineZean.lean`](verify/lean/GuillotineZean.lean), 24 functions / 55 `#audit_proof` theorems + [`GuillotineEthLib/MainTheorem.lean`](verify/lean/GuillotineEthLib/MainTheorem.lean), 164 `#audit_proof` canonical `ethereum/EthLib` refinement theorems; set `ZEAN_BIN` + `ZEAN_TOOLCHAIN` to also enforce `zean --check` AIR freshness)
- `zig build verify-lean` - Hand-authored Lean `4.35.0` proofs ([`GuillotineVerify`](verify/lean/GuillotineVerify/), 20 modules / 315 public / 365 total theorems) & executable spec ([`GuillotineSpec`](verify/lean/GuillotineSpec/), 9 modules)
- `zig build verify-lean-lint` - Exhaustive kernel axiom audit ([`GuillotineLint/AxiomCheck.lean`](verify/lean/GuillotineLint/AxiomCheck.lean)), Batteries env linters ([`GuillotineLint/EnvLint.lean`](verify/lean/GuillotineLint/EnvLint.lean)), and 23-linter style sweep (`scripts/verify-lean.sh --all --style-lint`); run `python3 -m unittest scripts/test_lean_gates.py` to test negative gates
- `zig build verify-smt` - Bitwuzla/Z3 SMT proofs (`176` theorems, `286` source pins in `model_pins.json`; refresh with `--update-pins` after review)
- `zig build verify-ir` - Compiled `ReleaseFast` LLVM 20 SSA IR equivalence & poison/UB checks (`44` pairs)

Tests use the Zig standard test runner. `zig build test-unit` only runs the
inline tests that `src/root.zig` imports; Evm-level behavior tests belong in
`test/evm/opcodes/` (run by `zig build test-opcodes`).

## EVM Architecture

### CRITICAL: Dispatch-Based Execution Model

**Guillotine uses a dispatch-based execution model, NOT a traditional interpreter!**

#### Traditional Interpreter (MinimalEvm)
```
Bytecode: [0x60, 0x01, 0x60, 0x02, 0x01, 0x56, 0x5b, 0x00]
           PUSH1  1   PUSH1  2   ADD  JUMP JUMPDEST STOP

Execution: while (pc < bytecode.len) {
    opcode = bytecode[pc]
    switch(opcode) { ... }  // Big switch statement
    pc++
}
```

#### Dispatch-Based Execution (Frame)
```
Bytecode: [0x60, 0x01, 0x60, 0x02, 0x01, 0x56, 0x5b, 0x00]

Dispatch Schedule (preprocessed):
[0] = first_block_gas { gas: 15 }     // Metadata for basic block
[1] = &push_handler                   // Function pointer
[2] = push_inline { value: 1 }        // Inline metadata
[3] = &push_handler                   // Function pointer
[4] = push_inline { value: 2 }        // Inline metadata
[5] = &add_handler                    // Function pointer
[6] = &jump_handler                   // Function pointer
[7] = &jumpdest_handler               // Function pointer
[8] = jump_dest { gas: 3, min: 0 }    // Gas for next block
[9] = &stop_handler                   // Function pointer

Execution: cursor[0].opcode_handler(frame, cursor) → tail calls
```

**Key Differences:**
1. **No PC in Frame**: Frame uses cursor (pointer into dispatch schedule)
2. **No Switch Statement**: Direct function pointer calls with tail-call optimization
3. **Preprocessed**: Bytecode analyzed once, schedule reused
4. **Inline Metadata**: Data embedded directly in schedule (no bytecode reads)
5. **Gas Batching**: Gas calculated per basic block, not per instruction

**Schedule Index ≠ PC**: Schedule[0] might be metadata, not the PC=0 instruction!

### Design Patterns

1. Strong error types per component
2. Unsafe ops for performance (pre-validated)
3. Cache-conscious struct layout
4. Handler tables for O(1) dispatch
5. Bytecode optimization via Dispatch

### Understanding `_unsafe` Operations

**DO NOT file bugs about `_unsafe` operations lacking runtime bounds checks - that's the entire point.**

The `_unsafe` suffix is a deliberate naming convention indicating:
- **Caller is responsible for validation** (like Rust's `unsafe` blocks)
- **Bounds checks are skipped for performance** - this is intentional, not a bug
- **Pre-validation happens elsewhere** - the dispatch system validates stack requirements at bytecode analysis time

Pattern:
```zig
// Safe version - ALWAYS checks bounds, returns error
pub fn push(self: *Self, value: WordType) Error!void {
    if (overflow_condition) return Error.StackOverflow;
    self.push_unsafe(value);
}

// Unsafe version - NO bounds check, caller must pre-validate
pub fn push_unsafe(self: *Self, value: WordType) void {
    self.stack_ptr -= 1;
    self.stack_ptr[0] = value;
}
```

The `tracer.assert()` calls in unsafe operations are **development aids for debugging**, not security mechanisms. When tracer is null (production), they're no-ops by design.

### Key Separations

- **Frame**: Executes dispatch schedule (NOT bytecode)
- **Dispatch**: Builds optimized schedule from bytecode
- **Host**: External operations

### Opcode Pattern

Handlers use the register-passing tail-call ABI in
`src/preprocessor/handler_abi.zig`: `fn (frame, cursor, sp, gas, t0, t1, t2, t3)
callconv(handler_cc) ExitCode` (`t0..t3` are the top stack item as 64-bit limbs;
`sp[0]` is its spill slot). On LLVM x86_64/aarch64 `handler_cc` is
`preserve_none`, which cannot return an error union or take `u256` by value, so
handlers return an `ExitCode` and the caller maps it back with `errorFromExit`.

```zig
pub fn add(self: *FrameType, cursor: [*]const Dispatch.Item, sp: [*]WordType, gas: FrameType.GasType, t0: u64, t1: u64, t2: u64, t3: u64) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
    var s = N.StackView.init(sp, t0, t1, t2, t3);
    N.before(self, .ADD, cursor, s, gas);
    s.binary_op_unsafe(struct {
        fn op(top: WordType, second: WordType) WordType {
            return top +% second;
        }
    }.op);
    return N.next(self, .ADD, cursor, s, gas);
}
```

## Opcode Navigation

Handlers organized by type:
- Arithmetic: `handlers_arithmetic.zig`
- Bitwise & comparison: `handlers_bitwise.zig`, `handlers_comparison.zig`
- Stack: `handlers_stack.zig`
- Memory & storage: `handlers_memory.zig`, `handlers_storage.zig`
- Control flow & frame txs: `handlers_jump.zig`, `handlers_frame.zig` (EIP-8141)
- Context, logs, keccak, system: `handlers_context.zig`, `handlers_log.zig`, `handlers_keccak.zig`, `handlers_system.zig`
- Synthetic fusions: `handlers_*_synthetic.zig`

## Tracer System Architecture: Execution Synchronization

The tracer system in `@src/tracer/tracer.zig` provides sophisticated execution synchronization between Frame (optimized) and MinimalEvm (reference) implementations:

### How Synchronization Works

**Frame executes a dispatch schedule, MinimalEvm executes bytecode sequentially.**

**Every instruction handler MUST call `self.beforeInstruction(opcode, cursor)`** which:
1. Executes the equivalent operation(s) in MinimalEvm
2. For regular opcodes: Execute 1 MinimalEvm step
3. For synthetic opcodes: Execute N MinimalEvm steps (where N = number of fused operations)
4. Validates that both implementations reach identical state

**CRITICAL**: Frame's cursor is an index into the dispatch schedule, NOT a PC!
- Schedule[0] might be `first_block_gas` metadata, not PC=0
- Schedule indices do NOT correspond to bytecode PCs
- Synthetic handlers in schedule represent multiple bytecode operations

### Instruction Handler Pattern
```zig
pub fn some_opcode(self: *FrameType, cursor: [*]const Dispatch.Item, sp: [*]WordType, gas: FrameType.GasType, t0: u64, t1: u64, t2: u64, t3: u64) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
    const s = N.StackView.init(sp, t0, t1, t2, t3);
    N.before(self, .SOME_OPCODE, cursor, s, gas);  // ← REQUIRED! (calls beforeInstruction)
    // ... opcode implementation ...
    return N.next(self, .SOME_OPCODE, cursor, s, gas);
}
```

### Synthetic Opcode Handling

The tracer automatically handles synthetic opcodes in `executeMinimalEvmForOpcode()`:
- **Regular opcodes**: Execute exactly 1 MinimalEvm step
- **PUSH_MSTORE_INLINE**: Execute 2 steps (PUSH1 + MSTORE)
- **ISZERO_JUMPI**: Execute 3 steps (ISZERO + PUSH + JUMPI)
- **etc.**

This is NOT a divergence issue - it's the designed synchronization mechanism.

### Common Test Failure Root Causes

1. **Dispatch Schedule Misalignment** - Schedule[0] contains metadata, not PC=0 handler
2. **Missing beforeInstruction() calls** - Handler doesn't synchronize MinimalEvm
3. **MinimalEvm context mismatch** - Hardcoded values don't match Frame's blockchain context
4. **Implementation bugs** - Logic errors in either Frame or MinimalEvm

**Key Debugging Points:**
- Frame cursor != PC (cursor is dispatch schedule index)
- Schedule may start with metadata items (first_block_gas)
- Synthetic opcodes in Frame = multiple steps in MinimalEvm
- The tracer's `executeMinimalEvmForOpcode()` handles fusion → sequential mapping correctly

## Documentation

Detailed documentation is available in `docs/` and repo root:

- **[MEMORY.md](MEMORY.md)** - CI-enforced memory safety audit (`724` scopes, `1,956` ops, `30` Rust FFI exports, 4-tier proof registry)
- **[docs/README.md](docs/README.md)** - Documentation index
- **[docs/dev/](docs/dev/)** - Developer deep dive with code excerpts
  - [ARCHITECTURE.md](docs/dev/ARCHITECTURE.md) - Unified architecture overview
  - [CHAINS-PATTERN.md](docs/dev/CHAINS-PATTERN.md) - Multi-chain EVM implementation, fuzzing & benchmark pattern (top 20 chains)
  - [EXECUTION-MODELS.md](docs/dev/EXECUTION-MODELS.md) - Mini vs Performance comparison
  - [STATE-MANAGEMENT.md](docs/dev/STATE-MANAGEMENT.md) - Storage, journal, snapshots
  - [GAS-METERING.md](docs/dev/GAS-METERING.md) - Gas calculation patterns
  - [TESTING.md](docs/dev/TESTING.md) - Test organization and debugging
  - [HARDFORKS.md](docs/dev/HARDFORKS.md) - EIP support matrix
  - [TIGERSTYLE.md](docs/dev/TIGERSTYLE.md) - Safety guarantees, `ReleaseSafe`, EVM pooling, recursion & dependencies
  - [CONTRIBUTING.md](docs/dev/CONTRIBUTING.md) - Development workflow
- **[docs/performance/](docs/performance/)** - Performance EVM & adaptive architecture specs:
  - [THREE-TIER-EXECUTION.md](docs/performance/THREE-TIER-EXECUTION.md) - Tier 0 cold baseline + Tier 1 fused dispatch + Tier 2 native JIT
  - [PRECOMPILES-AND-STATE.md](docs/performance/PRECOMPILES-AND-STATE.md) - Fast native precompiles, `STATICCALL`, 21k transfers & account→schedule cache
  - [JIT-ARCHITECTURE.md](docs/performance/JIT-ARCHITECTURE.md) - Register-allocated AArch64 + x86_64 JIT compiler, Ski-Rental admission & `Evm` integration
  - [TWO-TIER-JIT-DESIGN.md](docs/performance/TWO-TIER-JIT-DESIGN.md) - Tier 2-Fast + Tier 2-Opt design, phased gates and measured results
  - [PARALLEL-BLOCK-EXECUTION.md](docs/performance/PARALLEL-BLOCK-EXECUTION.md) - Opt-in deterministic Block-STM parallel block replay
  - [PGO-BOLT.md](docs/performance/PGO-BOLT.md) - Out-of-sample LLVM PGO + BOLT build of `guillotine-bench-blocks` (`scripts/build-pgo-bolt.sh`)
- **[bench/site/METHODOLOGY.md](bench/site/METHODOLOGY.md)** - 3-regime 1000-block & Ultra-Realistic benchmark methodology
- **[verify/lean/GuillotineEthLib/AUDIT.md](verify/lean/GuillotineEthLib/AUDIT.md)** - Reviewer guide for the Zean → `ethereum/EthLib` refinement proofs
- **[evmts/guillotine-mini](https://github.com/evmts/guillotine-mini)** - Standalone reference EVM (the in-repo differential oracle lives in [src/tracer/minimal_evm.zig](src/tracer/minimal_evm.zig))

## References

- Zig docs: https://ziglang.org/documentation/0.17.1/ (CI uses Zig 0.17.1; `build.zig.zon` requires at least 0.17.1)
- `src/tracer/minimal_evm.zig`: MinimalEvm, the in-repo reference interpreter used for differential tests (standalone repo: `evmts/guillotine-mini`)
- Yellow Paper: Ethereum spec
- EIPs: Ethereum Improvement Proposals

## Collaboration

- Agents with maintainer authorization may review and merge verified changes as soon as independent review and the required automated checks pass.
- Investigate failed checks and resolve in-scope issues. Escalate unresolved failures or changes that need separate release authority.

## GitHub Issue Management

Always disclose Claude AI assistant actions:
"*Note: This action was performed by Claude AI assistant, not @roninjin10 or @fucory*"

Required for: creating, commenting, closing, updating issues and all GitHub API operations.

### Before Filing Issues

**Understand the design before claiming something is a bug:**
- `_unsafe` suffix = intentionally no bounds checks (see "Understanding `_unsafe` Operations")
- Tracer assertions = development aids, not production security
- Pre-validation patterns = security happens at a different layer
- If something looks "wrong" but follows a naming convention, it's probably intentional

## Build Commands

Toolchain: Zig 0.17.1 (`zig version`), Rust/Cargo for `lib/voltaire` and
`lib/ark`. `zig build` compiles Voltaire's Rust crypto archive itself
(`cargo build --release --locked` into the Zig cache); no separate step.

Usage: `zig build [steps] [options]` (`zig build -l` lists every step)

Key Steps:
  check                        Run fast (<5s) static checks: ast-check, fmt, TigerStyle, inventories, C ABI parity, Lean hygiene, SMT pins
  check-memory-audit           Verify every production allocation and free is documented and proved in MEMORY.md
  test                         Run unit, opcode, integration, layer 2, precompile, fusion, ModExp, fuzz and JIT tests
  specs                        Run Ethereum execution spec tests
  state-tests                  Run official pre-filled EEST state tests (Frontier through Osaka)
  test-integration             Run integration tests from test/root.zig
  test-unit                    Run unit tests imported by src/root.zig
  test-lib                     Run library tests from lib/root.zig
  test-opcodes                 Run all per-opcode differential tests (+ test-modexp)
  test-modexp                  Run vendored ModExp arithmetic and precompile tests
  test-precompiles             Run precompile integration tests (SHA256..KZG point evaluation)
  test-fusions                 Run focused fusion tests (unit + dispatch + differential)
  test-layer2                  Run Layer 2 (Base Bedrock–Denim, OP Stack & Arbitrum) unit & host tests
  test-chains                  Run multi-chain EVM unit and real-EVM host tests (src/chains/, Polygon PoS)
  test-fuzz / test-fuzz-fast   Run all 23 Zig fuzz modules / 144 test blocks (test-fuzz-fast runs ReleaseFast; --fuzz on Linux)
  fuzz-campaign                Run the multi-threaded fuzz campaign (120 targets; -- --seconds=N --threads=M)
  test-jit                     Run native AArch64 & x86_64 JIT tests (src/jit, test/jit)
  test-evmc                    Run EVMC ABI v12 integration tests
  test-lean-diff               Differential fuzz against the Lean 4 reference specification
  test-fixtures-differential   Run differential tests for benchmark fixtures (ERC20, etc.)
  bench / bench-build          Run / build the self-contained ReleaseFast benchmark runner
  bench-micro / bench-micro-build  Run / build the component microbenchmark runner
  bench-blocks / bench-blocks-build  Replay / build the 100-block Ethereum mainnet benchmark
  bench-jit-audit / bench-jit-audit-build  Audit JIT heuristic false hits, false negatives & oracle regret on mainnet blocks
  bench-chains / bench-chain-polygon / bench-chain-polygon-bridge  Multi-chain 7-profile sweeps & C-ABI comparison bridges
  bench-compare-build / bench-evm2-bridge  Build cross-EVM compare runner / alloy-rs/evm2 Criterion C-ABI bridge
  bench-rust-bridge / bench-cli-zig / bench-l2-bridge / bench-l2-arbitrum  Rust, CLI, and L2 benchmark bridges
  bench-jit / bench-jit-build  Run / build the JIT compile-side benchmark (pure Zig; cross-compiles with -Dtarget=)
  test-bench                   Check benchmark statistics, CLI, and workload construction
  shared / static / evmc / napi  Build C FFI shared/static, EVMC v12, and Node-API libraries
  verify / verify-smt / verify-ir / verify-lean / verify-zean / verify-ethlib  Formal verification suite (55 Zean + 164 EthLib audited theorems, 19 GuillotineVerify modules / 286 public theorems, 176 SMT proofs / 286 pins, 44 LLVM 20 IR pairs)

Options:
  --release[=mode]             Release mode: fast, safe, small
  -Doptimize=[enum]            Debug, ReleaseSafe, ReleaseFast, ReleaseSmall
  -Dtest-filter=[string]       Filter tests by pattern (e.g., -Dtest-filter='ADD opcode')
  -Devm-hardfork=[string]      Enum tag (FRONTIER .. OSAKA, AMSTERDAM, BOGOTA) or EEST/alias name (Cancun, Glamsterdam, Hegota); default OSAKA.
                               Invalid names are a compile error. Selects `DefaultEvm` via `getBuildConfig()`.
  -Devm-disable-gas=[bool]     Disable gas checks (Debug only; any other -Doptimize is a compile error)
  -Ddisable-balance-checks=[bool]  Disable balance checks (Debug only, same guard)
  -Devm-enable-fusion=[bool]   Enable bytecode fusion (default: true); `false` also runs state-tests with fusion off
  -Devm-optimize=[string]      fast, small or safe (default: safe); validated, exported as `optimize_strategy`
  -Denable-tracing=[bool]      Build DefaultEvm with the debug tracer
  -Dstrip=[bool]               Strip debug info from the FFI shared/static libraries (release.yml sets it)
  -Dllvm-jit=[bool]            Build the LLVM 23 Tier 3 JIT backend (`src/jit/tier3`); default false, no LLVM dependency
  -Dllvm-prefix=[string]       LLVM 23 install prefix for -Dllvm-jit=true (contains bin/llvm-config and lib/)

## Smithers Cloud Factory, MCP Dogfooding & Backpressure

Guillotine runs publicly on Smithers Cloud at `https://smithers.sh/evmts/guillotine` with live Streamable HTTP MCP at `https://smithers.sh/evmts/guillotine/mcp`.

- **Dogfood via MCP**: Agents working on `evmts/guillotine`, `evmts/zevm`, and `evmts/voltaire` use the Smithers Cloud MCP server (`repo_read_file`, `docs_list`, `docs_read`, `flows_list`, `issues_list`, `pulls_list`, `todo_list`) and `.smithers/mcp/clients.json`.
- **One-time sandbox auth**: Mint a 10-minute `XXXX-XXXX` attach reference in the Smithers Cloud UI and use `node scripts/smithers-auth.mjs claim` + `redeem` (writes credentials strictly to mode-`0600` `.smithers/.auth/token.json`; never echo bearer tokens).
- **Shared object store & trust boundaries**: `.smithers/WORKSPACE.ts` targets `https://build.smithers.sh` with split `SMITHERS_CACHE_READ_TOKEN` (safe for untrusted local/PR runs) and `SMITHERS_CACHE_WRITE_TOKEN` (strictly `push` to `main` and attested sandboxes).
- **Incremental build graph**: Run `scripts/smthrs targets`, `scripts/smthrs target //.smithers:factory-check`, and `scripts/smthrs test //...` from the repo root.
- **Lighthouse backpressure & wiki**: Run `node .smithers/reports/audit.mjs --write --run-uphill --check` and `node .smithers/wiki/build-feed.mjs --write --check` to update `docs/public/audit.html` and `docs/public/wiki.html`.

## Agent DevX, Microarchitecture & PMU Playbook

Tools designed specifically so AI coding agents can isolate CPU cache pressure, branch misprediction penalties, I-cache/spill regressions, and multi-architecture deltas without guessing:

- **Zero-friction toolchain bootstrap & doctor** (auto-resolves pinned Zig `0.17.1`, `smthrs`, `llvm-mca`, `objdump`, PMU capability):
  ```bash
  source scripts/agent-env.sh
  bash scripts/agent-env.sh --doctor
  ```
- **Concurrent agent isolation**: Always create a dedicated `jj workspace` off `main` (`jj --no-pager workspace add /Users/williamcory/devx-lanes/<topic> -r main`) so parallel agents never collide on default `@`.
- **CPU Cache Pressure & Branch Prediction Regression Suite** (`bench/microarch_bench.zig`, `bench/pmu.zig`):
  - Comptime hot-struct cache-line layout gates (`SlotKey <= 64B`, `Dispatch.Item <= 16B`, `Account <= 128B`), L1d->L2->L3 working-set ladders, predictable-vs-chaotic 50/50 branch-misprediction isolation (including branchless `verified_ops` invariant + real EVM `JUMPI` and polymorphic tail-call BTB pressure), and Linux `perf_event_open(2)` / macOS `rusage`+`CNTVCT_EL0` telemetry:
  ```bash
  zig build test-microarch
  zig build bench-microarch -- --iterations=20 --warmup=5 --check-invariants --json /tmp/microarch.json
  ```
- **Multi-Architecture Static Pipeline (`llvm-mca`) / I-Cache / Apple Silicon `xctrace` PMU & Statistical A/B Gate** (`scripts/arch-profile.py`):
  ```bash
  # I-cache bytes, cond/indirect branches, stack spills, and LLVM-MCA IPC (apple-m3, znver3, skylake, neoverse-n2)
  python3 scripts/arch-profile.py static --binary zig-out/bin/guillotine-microarch-bench --cpu apple-m3
  # Real Apple Silicon HW CPU Counters (non-root)
  python3 scripts/arch-profile.py xctrace -- ./zig-out/bin/guillotine-microarch-bench --filter branch/evm_dispatch --iterations=15
  # Statistical Mann-Whitney U + 95% bootstrap CI regression comparison
  python3 scripts/arch-profile.py compare bench/microarch_baselines/arm64-darwin.json /tmp/microarch.json
  ```
- **Procedural / Random EVM Workload Generator** (`scripts/bench-gen.py` — prevents benchmark overfitting across 6 microarch stress families):
  ```bash
  python3 scripts/bench-gen.py --seed 2026 --count 12 --steps 128 --out /tmp/procedural.json
  ```
- **Cross-Architecture Fan-Out (`local` + `nyc-01`/`nyc-02` EPYC 7443P)**:
  ```bash
  node scripts/fanout-bench.mjs --hosts local,best-remote --iterations 15 --out /tmp/cross-arch.json
  ```
- **Host admission before any heavy command** (Zig/Rust build, test suite, benchmark). Exit 0 = run here, 10 = offload to the named host, 20 = every host is saturated, wait:
  ```bash
  bash scripts/factory-host-guard.sh admit --kind build --json
  bash scripts/factory-host-guard.sh run --kind build --wait 600 -- zig build test-unit
  bash scripts/factory-host-guard.sh offload --kind build -- zig build bench-blocks-build
  ```
- **Pinned 1,000-block replay timings** (Linux bare metal only; re-pins every 0.2 s against the `cpu-slices.sh` cron, rejects `cpu/wall < 0.99` or an SMT sibling over 10% busy, fails on anything but `298,346/298,346`):
  ```bash
  bash scripts/bench-pinned.sh run --measure-slice --out /tmp/r.json -- ./zig-out/bin/guillotine-bench-blocks --bundle "$BUNDLE" --jit
  bash scripts/bench-pinned.sh ab --measure-slice --base "$BASE" --cand "$CAND" --out-dir /tmp/ab -- --bundle "$BUNDLE" --jit
  ```
- **Receipt-checked JIT A/B** (macOS and Linux; `python3 -m unittest scripts/test_jit_ab.py`). Every binary needs a build receipt tied to a source revision, the output directory must be empty, a failed process fails the report, and every paired round compares gas and the full output (`suite`), the post-state digest (`blocks`) or the emitted machine code (`compile --same-code`):
  ```bash
  python3 scripts/jit-ab.py stamp --bin zig-out/bin/guillotine-compare --rev "$(jj --no-pager log --no-graph -r @- -T commit_id)" --optimize ReleaseFast
  python3 scripts/jit-ab.py suite --out-dir /tmp/ab-suite --base base="$BASE" --cand cand="$CAND" --rounds 4
  python3 scripts/jit-ab.py blocks --out-dir /tmp/ab-blocks --base base="$BASE" --cand cand="$CAND" --bundle "$BUNDLE" --expect-txs 29560 --require-digest --pinned --pin-cores 0-5 --measure-slice -- --jit
  python3 scripts/jit-ab.py compile --out-dir /tmp/ab-compile --base base="$BASE" --cand cand="$CAND" --code-hex seaport.hex --isa x64 --arena
  ```
- **Keep/discard verdict and dead-end log**: read `docs/research/failed-experiments.md` before proposing an optimization; `python3 scripts/ab-perf-gate.py decide --ab /tmp/ab/ab.json ...` returns `KEEP`, `DISCARD` (appends the log entry) or `INCONCLUSIVE`. Procedure: `.smithers/flows/ab-perf-gate/flow.mdx`.
- **Static-site deploys go through the gate** (never call `wrangler deploy` / `vercel deploy` directly): `bash scripts/deploy-site.sh <site-root> --dry-run`, then without `--dry-run`. The gate alone: `node scripts/check-site-deploy.mjs <site-dir>`
- **Observability Linter, Deterministic Agent Evals & Reusable Smithers Factory Flows**:
  - `python3 scripts/check-observability.py --stats` (and `scripts/smthrs test //.smithers:check-observability`)
  - `node evals/validate-suite.mjs && node evals/runner.mjs --self-check` (and `scripts/smthrs test //evals:self-check`)
  - Reusable factory flows in `.smithers/FACTORY.ts`: `microarch-audit` (daily + manual), `opt-loop` (manual, with `.smithers/prompts/opt-loop.md`) and `ab-perf-gate` (daily + manual).
