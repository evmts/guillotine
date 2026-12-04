# Guillotine Source Code

Core implementation of the Guillotine EVM (Ethereum Virtual Machine) in Zig `0.17.1`.

## Directory Structure

### Core EVM & Execution Tiers
- **`evm.zig`**, **`evm_config.zig`**, **`tx_runner.zig`** - Comptime-specialized `Evm`, configuration, and full transaction lifecycle
- **`frame/`** - Execution frame, Tier 0 `preserve_none` TCO/baseline interpreter (`tco_tier0.zig`, `baseline_interpreter.zig`), and block-by-block Tier 1 (`block_schedule.zig`)
- **`instructions/`** - EVM opcode handlers, synthetic fusion handlers, and opt-in `KeccakCache`
- **`jit/`** - Zero-LLVM native AArch64 & x86_64 Tier 2 JIT compiler (`MAP_JIT ExecPool`, inline env ops, host trampolines)
- **`memory/`** - EVM memory management and `FrameMemoryPool`
- **`stack/`** - EVM stack implementation and operations
- **`storage/`** - `Database`, `SlotStore`, `UndoLog`, `Journal`, `AccessList`, and `MemoryDatabase`
- **`core/`** - Formally verified arithmetic, memory, jump, and stack kernels (`verified_ops.zig`)

### Blockchain, Parallel Execution & Layer 2
- **`block/`** - Block/tx context (`BlockInfo`, `TransactionContext`) and opt-in deterministic Block-STM parallel executor
- **`layer2/`** - Base / OP Stack (Bedrock through Jovian) and experimental Arbitrum Nitro hosts
- **`trie/`** - Iterative Merkle Patricia Trie implementation for state and receipt roots
- **`kzg/`** - KZG commitment scheme integration

### Bytecode & Dispatch
- **`bytecode/`** - Bytecode parsing, validation, and analysis
- **`opcodes/`** - Opcode definitions and metadata tables
- **`preprocessor/`** - Single-pass dispatch schedule compiler, `handler_abi`, and jump tables

### Bindings & Infrastructure
- **`evm_c_api.zig`**, **`evm_c_api_block.zig`**, **`evmc_c_api.zig`** - C ABI v1–v4 (`libguillotine_ffi`) and EVMC ABI v12 (`libguillotine_evmc`)
- **`eips_and_hardforks/`** - EIP implementations and hardfork configurations (Frontier through Osaka)
- **`internal/`** - Internal utilities (`SafetyCounter`, per-`Evm` `SlabPool`)
- **`provider/`** - External data provider interfaces
- **`solidity/`** - Solidity compiler integration for tests/fixtures
- **`tracer/`** - Lockstep differential tracer and `MinimalEvm` reference interpreter
- **`_test_utils/`** - Testing utilities and fixtures

Ethereum primitives, cryptography (`secp256k1`, `blst`, `c-kzg`, `aws-lc-rs`, `ark-bn254`), and precompiles (`0x01`–`0x11`, `0x100`) live in the vendored `lib/voltaire/` package.

## Build System

All modules are integrated through Zig's build system. Use `zig build` to compile and `zig build test` to run tests.

## Key Design Principles

1. **Memory Safety** - Careful memory management with explicit ownership
2. **Performance** - Cache-conscious data structures and minimal allocations
3. **Correctness** - Strong typing, formal verification, and comprehensive testing
4. **Modularity** - Clear separation of concerns between components