# Guillotine Source Code

Core implementation of the Guillotine EVM (Ethereum Virtual Machine) in Zig `0.17.1`.

## Directory Structure

### Core EVM & Execution Tiers
- **`evm.zig`**, **`evm_config.zig`**, **`tx_runner.zig`** - Comptime-specialized `Evm`, configuration, and full transaction lifecycle (Legacy through EIP-8141)
- **`frame/`** - Execution frame, Tier 0 `preserve_none` TCO/baseline interpreter (`tco_tier0.zig`, `baseline_interpreter.zig`), block-by-block Tier 1 (`block_schedule.zig`), and EIP-8141 frame tx state (`frame_tx_state.zig`)
- **`instructions/`** - EVM opcode handlers, synthetic fusion handlers, EIP-8141 frame handlers, and opt-in `KeccakCache`
- **`jit/`** - Zero-LLVM native AArch64 & x86_64 Tier 2 JIT compiler (online Ski-Rental admission, async background workers, `audit.zig`, macOS `MAP_JIT` / Linux dual RW/RX `memfd` `ExecPool`, host trampolines)
- **`memory/`** - EVM memory management, `FrameMemoryPool`, and `VirtualReservation`
- **`stack/`** - EVM stack implementation and operations
- **`storage/`** - `Database`, `SlotStore`, `UndoLog`, `Journal`, `AccessList`, `state_root`, and `MemoryDatabase`
- **`core/`** - Formally verified kernels (`verified_ops.zig`, Zean/EthLib-refined `verified_evm*.zig`), `barrett_mulmod.zig`, and `wide_arith.zig`

### Multi-Chain, Parallel Execution & Layer 2
- **`block/`** - Block/tx context (`BlockInfo`, `TransactionContext`) and opt-in deterministic Block-STM parallel executor
- **`chains/`**, **`chains_package.zig`** - Multi-chain EVM framework (`ChainSpec`, `ChainId` registry, 7 comptime `EvmProfiles`, `ChainHost`) and Polygon PoS (`137`/`80002`) reference implementation
- **`layer2/`**, **`layer2_package.zig`** - Base Mainnet tip (Bedrock through Azul/Beryl/Cobalt/Denim stateful native precompiles & `BaseTime`), OP Stack (Bedrock–Jovian), and experimental Arbitrum Nitro hosts
- **`trie/`** - Iterative Merkle Patricia Trie implementation for state and receipt roots
- **`kzg/`** - KZG commitment scheme integration

### Bytecode & Dispatch
- **`bytecode/`** - Bytecode parsing, validation, and analysis
- **`opcodes/`** - Opcode definitions and metadata tables
- **`preprocessor/`** - Single-pass dispatch schedule compiler, `handler_abi`, and jump tables

### Bindings & Infrastructure
- **`evm_c_api.zig`**, **`evm_c_api_block.zig`**, **`evmc_c_api.zig`**, **`evmc_host_db.zig`** - C ABI v1–v4 (`libguillotine_ffi`, 66 symbols) and EVMC ABI v12 (`libguillotine_evmc`)
- **`eips_and_hardforks/`** - EIP implementations and hardfork configurations (Frontier through Osaka, Amsterdam, Bogotá)
- **`internal/`** - Internal utilities (`SafetyCounter`, per-`Evm` `SlabPool`)
- **`provider/`** - External JSON-RPC provider interfaces, connection pool, and bounded HTTP transport
- **`solidity/`** - Solidity compiler integration for tests/fixtures
- **`tracer/`** - Lockstep differential tracer, inspectors (`CallTracer`), and `MinimalEvm` reference interpreter
- **`_test_utils/`** - Testing utilities and fixtures

Ethereum primitives, cryptography (`secp256k1`, `blst`, `c-kzg`, `aws-lc-rs`, `ark-bn254`), and precompiles (`0x01`–`0x11`, `0x100`) live in the vendored `lib/voltaire/` package.

## Build System

All modules are integrated through Zig's build system (`build.zig`, `src/modules.build.zig`). Run `zig build check`, `zig build`, `zig build test`, and `zig build test-chains` from repository root. Every production allocation and free must be audited in `MEMORY.md` (`zig build check-memory-audit`).

## Key Design Principles

1. **Memory Safety** - Careful memory management with explicit ownership
2. **Performance** - Cache-conscious data structures and minimal allocations
3. **Correctness** - Strong typing, formal verification, and comprehensive testing
4. **Modularity** - Clear separation of concerns between components