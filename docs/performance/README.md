# Performance EVM

A high-performance Ethereum Virtual Machine implementation using dispatch-based execution with bytecode preprocessing, opcode fusion, and tail-call optimization.

## Overview

The Performance EVM transforms bytecode into an optimized dispatch schedule before execution, enabling:

- **Zero Branch Misprediction**: Linear tail-call execution instead of 256-way switch
- **Cache Efficiency**: Sequential schedule access instead of random bytecode reads
- **Opcode Fusion**: Common patterns combined into single operations
- **Gas Batching**: Per-basic-block gas checks instead of per-instruction

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                    Bytecode Analysis                         │
│  - Single-pass bytecode validation                          │
│  - JUMPDEST identification                                  │
│  - Fusion pattern detection                                 │
│  - Basic block gas calculation                              │
└─────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────┐
│                    Dispatch Schedule                         │
│  - Array of function pointers + metadata                    │
│  - Inline push values (no bytecode reads)                   │
│  - Pre-resolved jump destinations                           │
│  - Synthetic handlers for fused operations                  │
└─────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────┐
│                    Tail-Call Execution                       │
│  - Each handler calls next directly                         │
│  - No loop, no switch statement                             │
│  - Linear stack frame reuse                                 │
│  - Pre-validated unsafe operations                          │
└─────────────────────────────────────────────────────────────┘
```

## Execution Model

Unlike traditional interpreters, the Performance EVM uses register-passing tail-call dispatch (`src/preprocessor/handler_abi.zig`):

```zig
// src/frame/frame.zig
pub const OpcodeHandler = *const fn (
    frame: *Self,
    cursor: [*]const Dispatch.Item,
    sp: [*]WordType,
    gas: GasType,
    t0: u64,
    t1: u64,
    t2: u64,
    t3: u64,
) callconv(handler_abi.handler_cc) handler_abi.ExitCode;

// Handler pattern: top stack word stays in t0..t3, tail-calls next instruction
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

### Dispatch Schedule Structure

```zig
// src/preprocessor/dispatch.zig:32-40
pub const Item = union(enum) {
    opcode_handler: OpcodeHandler,          // Function pointer
    jump_dest: JumpDestMetadata,            // Gas cost, stack requirements
    push_inline: PushInlineMetadata,        // One 64-bit limb of a PUSH value or fused operand (wide values use 2-4)
    pc: PcMetadata,                         // PC opcode metadata
    jump_static: JumpStaticMetadata,        // Pre-resolved jump destination
    first_block_gas: FirstBlockMetadata,    // Basic block gas requirement
};
```

### Key Difference: Cursor vs PC

**Critical**: The dispatch cursor is NOT the program counter!

```
Bytecode:  [PUSH1, 0x01, PUSH1, 0x02, ADD, JUMP]
PC:           0     1     2     3    4     5

Dispatch Schedule:
[0] first_block_gas { gas: 15 }     ← Metadata, not an instruction
[1] PUSH1_handler                   ← Cursor starts here
[2] push_inline { value: 1 }        ← Metadata for PUSH1
[3] PUSH1_handler
[4] push_inline { value: 2 }
[5] ADD_handler
[6] JUMP_handler
```

## Source Structure

```
src/
├── evm.zig                         # EVM orchestrator
├── tx_runner.zig                   # Full transaction lifecycle (Legacy..EIP-8141)
├── block/                          # Block/tx context & Block-STM parallel executor
├── chains/                         # Multi-chain specs, 7 EvmProfiles, ChainHost & Polygon PoS
├── core/                           # Verified arithmetic, memory & EthLib-refined kernels
├── frame/
│   ├── frame.zig                   # Tier 1 dispatch-based executor
│   ├── tco_tier0.zig               # Tier 0 zero-schedule preserve_none baseline
│   ├── block_schedule.zig          # Per-block Tier 1 promotion
│   ├── frame_config.zig            # Configuration
│   └── frame_handlers.zig          # Handler registration
├── jit/                            # Zero-LLVM AArch64 + x86_64 Tier 2 JIT, Ski-Rental & async BG
├── layer2/                         # Base (Bedrock–Denim), OP Stack & Arbitrum hosts
├── preprocessor/
│   ├── dispatch.zig                # Single-pass schedule builder
│   ├── dispatch_metadata.zig       # Metadata types
│   └── dispatch_jump_table.zig     # Jump resolution
├── bytecode/
│   ├── bytecode.zig                # Complete analysis
│   ├── bytecode_analyze.zig        # Pattern detection
│   └── bytecode_stats.zig          # Optimization stats
├── instructions/
│   ├── handlers_*.zig              # Standard handlers + KeccakCache
│   └── handlers_*_synthetic.zig    # Fusion handlers
├── storage/
│   ├── database.zig                # World state
│   ├── slot_store.zig              # Single-hash slot storage
│   ├── undo_log.zig                # O(1) rollback log
│   ├── journal.zig                 # Snapshot system
│   └── access_list.zig             # EIP-2929 tracking
└── tracer/
    ├── tracer.zig                  # Execution monitoring
    └── minimal_evm.zig             # Reference implementation
```

## Key Optimizations

### 1. Opcode Fusion

Common patterns detected and combined:

```zig
// src/opcodes/opcode_synthetic.zig
pub const OpcodeSynthetic = enum(u8) {
    PUSH_ADD_INLINE = 0xA5,           // PUSH + ADD
    PUSH_MUL_INLINE = 0xA7,           // PUSH + MUL
    PUSH_MSTORE_INLINE = 0xB3,        // PUSH + MSTORE
    AND_MASK160 = 0xC0,               // PUSH (2^160 - 1) + AND
    PUSH_SHL_INLINE = 0xC1,           // PUSH0/PUSH1 + SHL
    ISZERO_JUMPI = 0xC3,              // ISZERO + PUSH + JUMPI
    EQ_JUMPI = 0xC4,                  // EQ + PUSH + JUMPI (also LT_JUMPI, GT_JUMPI)
    PUSH_ADD_DUP1_INLINE = 0xCB,      // PUSH + ADD + DUP1
    PUSH_ADD_LIMBS2 = 0xD0,           // PUSH + ADD, operand in 2 inline limbs (LIMBS3, LIMBS4 likewise)
    // ... every listed fusion is emitted by the schedule builder
};
```

### 2. Tail-Call Execution

```zig
// Every handler exits via preserve_none register-passing tail-call (src/preprocessor/handler_abi.zig)
return @call(Self.getTailCallModifier(), next_handler, .{
    self, next_cursor, s.sp, gas, s.t0, s.t1, s.t2, s.t3,
});
```

### 3. Inline Metadata

Push values embedded directly in schedule:

```zig
// PUSH values are stored inline as 64-bit limbs: 1 for PUSH1-8, up to 4 for PUSH25-32
push_inline: PushInlineMetadata { .value: u64 }

// A fused PUSH+op stores its operand the same way: 1 limb (`*_INLINE`) or 2-4 (`*_LIMBS2..4`)
```

### 4. Gas Batching

Gas calculated per basic block, not per instruction:

```zig
// First schedule item contains block gas
first_block_gas: FirstBlockMetadata {
    .gas: u64,          // Total gas for basic block
    .min_stack: u8,     // Minimum stack items required
    .max_stack: u8,     // Maximum stack growth
}
```

## Quick Start

```bash
# Build
zig build

# Run tests
zig build test

# Build with optimizations
zig build --release=fast

# Run benchmarks
zig build bench
```

## Detailed Documentation & Engineering Specifications

- [Three-Tier Adaptive Execution](./THREE-TIER-EXECUTION.md) - Tier 0 cold baseline + OSR, Tier 1 single-pass fused dispatch, Tier 2 native JIT
- [Precompiles & State Hot-Paths](./PRECOMPILES-AND-STATE.md) - Fast native crypto backends, `STATICCALL`, 21k transfers, account→schedule caching
- [Native JIT Architecture](./JIT-ARCHITECTURE.md) - Register-allocated AArch64 + x86_64 codegen, stateful host trampolines, `Evm` integration
- [Two-Tier JIT Design](./TWO-TIER-JIT-DESIGN.md) - Synthesized Tier 2-Fast and Tier 2-Opt design, phases, gates and measured results
- [Parallel Block Execution (Block-STM)](./PARALLEL-BLOCK-EXECUTION.md) - Opt-in multi-threaded deterministic block replay
- [Dispatch System](./DISPATCH.md) - Deep dive into dispatch execution
- [Synthetic Opcodes](./SYNTHETIC-OPCODES.md) - Opcode fusion patterns
- [Tracer System](./TRACER.md) - Synchronization with reference implementation

## Comparison with MinimalEvm

| Aspect | MinimalEvm (`src/tracer/`) | Performance (`src/`) |
|--------|----------------------------|----------------------|
| Model | Sequential PC | Three-tier (Tier 0 baseline → Tier 1 dispatch → Tier 2 native JIT) |
| Switch | 256-way per step | None (`preserve_none` tail-calls / native code) |
| Bytecode reads | Per instruction | Zero after Tier 1/2 lowering |
| Stack ops | Bounds-checked per op | Pre-validated unsafe + 4-limb TOS registers |
| Gas checks | Per instruction | Per basic block |
| Code footprint | 3 files (`minimal_evm.zig`, `minimal_frame.zig`, `minimal_host.zig`) | Whole `src/` tree |
| Role | Lockstep differential oracle | Production execution engine |

## Further Reading

- [Developer Architecture](../dev/ARCHITECTURE.md)
- [Execution Models](../dev/EXECUTION-MODELS.md)
- [State Management](../dev/STATE-MANAGEMENT.md)
