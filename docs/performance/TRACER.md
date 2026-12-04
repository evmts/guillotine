# Tracer System

The tracer system provides execution synchronization between the optimized Frame (dispatch-based) and a reference MinimalEvm (traditional interpreter), enabling validation of execution correctness.


> **Performance (`StackPool` + zero-copy `ExecutionTrace`):** Step capture (`StructLogger`) uses a refcounted pool of reusable 32 KiB (`1,024`-word) stack slabs (staying inside `SmpAllocator`'s 32 KiB slab class to avoid kernel `mmap`/`munmap` storms), static comptime opcode-name literals, and O(1) pool rewind between transactions. On `AMD EPYC 7443P`, this accelerates `StructLogger` by **`5.9×`–`142×`** (`erc20_transfer` `420.2 → 38.0 ms` = `3.13×` faster than `evm2` v1.0.0 & `1.30×` faster than `revm` v43; `mainnet_1block` `1,601,738` exact opcodes `1,695.7 → 285.6 ms`), sweeping `evm2` on 6 / 6 contracts while maintaining 100% instruction-exact parity.

## Overview

```
┌─────────────────────────────────────────────────────────────┐
│                    Frame (Optimized)                         │
│  - Dispatch-based execution                                 │
│  - Synthetic opcodes (fused operations)                     │
│  - Pre-validated unsafe operations                          │
└─────────────────────────────────────────────────────────────┘
                    │ beforeInstruction()
                    ▼
┌─────────────────────────────────────────────────────────────┐
│                    Tracer                                    │
│  - Execution monitoring                                     │
│  - Safety counter (300M instruction limit)                  │
│  - State comparison                                         │
└─────────────────────────────────────────────────────────────┘
                    │ step()
                    ▼
┌─────────────────────────────────────────────────────────────┐
│                    MinimalEvm (Reference)                    │
│  - Traditional PC-based interpretation                      │
│  - Sequential bytecode execution                            │
│  - Ground truth for validation                              │
└─────────────────────────────────────────────────────────────┘
```

## How Synchronization Works

### Handler Pattern

Every Frame handler calls `N.before(...)`, which flushes register-pinned `sp`
and `gas` and calls `beforeInstruction()` in Debug, ReleaseSafe, and traced
builds (compiling to nothing in untraced ReleaseFast/ReleaseSmall builds):

```zig
// src/instructions/handlers_arithmetic.zig
pub fn add(
    self: *FrameType,
    cursor: [*]const Dispatch.Item,
    sp: [*]WordType,
    gas: FrameType.GasType,
    t0: u64,
    t1: u64,
    t2: u64,
    t3: u64,
) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
    var s = N.StackView.init(sp, t0, t1, t2, t3);
    // REQUIRED: Sync with reference implementation when tracing is active
    N.before(self, .ADD, cursor, s, gas);

    // Execute operation
    s.binary_op_unsafe(addOp);

    // Tail-call next handler
    return N.next(self, .ADD, cursor, s, gas);
}
```

### Bounded Step Capture & Zero-Cost Inspectors

- **Capture bounds (`src/tracer/tracer_config.zig`):** `TracerConfig.max_steps`
  defaults to `1_000_000` and `max_bytes` defaults to `256 MiB` (configurable
  at runtime over the C ABI via `guillotine_set_trace_limits`). When a limit is
  hit, capture stops cleanly with `TruncationReason` (`max_steps`, `max_bytes`,
  or `out_of_memory`) while execution continues unaffected.
- **Zero-cost comptime inspectors (`src/tracer/inspectors.zig`):** Set
  `EvmConfig.InspectorType = evm.CallTracer` (or a custom struct implementing
  `onCallEnter`/`onCallExit`/`onLog`) for structured call trees without
  per-opcode `structLogs` overhead. When `InspectorType == void`, zero bytes and
  zero instructions are emitted.

## Synthetic Opcode Handling

Synthetic opcodes represent multiple bytecode operations. The tracer executes the corresponding number of reference steps:

```zig
// src/tracer/tracer.zig
fn executeMinimalEvmForOpcode(self: *Tracer, opcode: UnifiedOpcode) void {
    const steps: usize = switch (opcode.toSynthetic()) {
        // 2-operation fusions
        .PUSH_ADD_INLINE, .PUSH_ADD_LIMBS2, .PUSH_ADD_LIMBS3, .PUSH_ADD_LIMBS4,
        .PUSH_SUB_INLINE, .PUSH_MUL_INLINE, .PUSH_DIV_INLINE, // and their LIMBS2..4 forms
        .PUSH_AND_INLINE, .PUSH_OR_INLINE, .PUSH_XOR_INLINE,  // and their LIMBS2..4 forms
        .AND_MASK160, .PUSH_SHL_INLINE, .PUSH_SHR_INLINE,
        .PUSH_MSTORE_INLINE, .PUSH_MSTORE8_INLINE, .PUSH_MLOAD_INLINE,
        .PUSH_MEMORY_OUT_OF_BOUNDS => 2,

        // 3-operation fusions
        .ISZERO_JUMPI, .EQ_JUMPI, .LT_JUMPI, .GT_JUMPI,
        .PUSH_ADD_DUP1_INLINE, .PUSH_ADD_DUP1_LIMBS2, .PUSH_ADD_DUP1_LIMBS3, .PUSH_ADD_DUP1_LIMBS4 => 3,

        // Regular opcodes
        else => 1,
    };

    for (0..steps) |_| {
        self.minimal_evm.step();
    }
}
```

## State Validation

In Debug and ReleaseSafe builds, the tracer validates Frame and MinimalEvm match:

```zig
// src/tracer/tracer.zig
fn validateState(self: *Tracer) void {
    const frame = self.frame;
    const minimal = self.minimal_evm;

    // Validate stack
    if (frame.stack.size() != minimal.stack.len) {
        self.reportDivergence("Stack size mismatch");
    }

    for (0..frame.stack.size()) |i| {
        if (frame.stack.peek(i) != minimal.stack.items[minimal.stack.len - 1 - i]) {
            self.reportDivergence("Stack value mismatch at index {}", .{i});
        }
    }

    // Validate gas
    if (frame.gas_remaining != minimal.gas_remaining) {
        self.reportDivergence("Gas mismatch: {} vs {}", .{
            frame.gas_remaining, minimal.gas_remaining
        });
    }

    // Validate memory (sampling for performance)
    // ...
}
```

## PC Tracking

The tracer maps between dispatch cursor and bytecode PC:

```zig
// src/tracer/pc_tracker.zig
pub const PcTracker = struct {
    /// Maps schedule index → bytecode PC
    cursor_to_pc: []const u32,

    pub fn getPc(self: *PcTracker, cursor_index: usize) u32 {
        return self.cursor_to_pc[cursor_index];
    }
};
```

### Why PC Tracking Matters

```
Schedule Index:  0    1    2    3    4    5    6
                 ↓    ↓    ↓    ↓    ↓    ↓    ↓
               meta PUSH  val PUSH  val  ADD STOP
                 ↓    ↓         ↓         ↓    ↓
Bytecode PC:    N/A   0         2         4    5
```

- Schedule[0] is metadata (no PC)
- Schedule[1] corresponds to PC=0
- Schedule[2] is push value (no separate PC)
- etc.

## Safety Counter

- **Gas bounds execution.** No instruction cap aborts EVM execution.
- The tracer's 300,000,000-instruction `SafetyCounter` (`src/tracer/tracer.zig`)
  saturates via `inc()` and logs a warning once without stopping execution.
- Analysis loops use `EvmConfig.loop_quota` (default `1_000_000` in Debug and
  ReleaseSafe, `null` in ReleaseFast/ReleaseSmall), returning
  `error.SafetyLimitExceeded` rather than panicking.

## MinimalEvm Reference Implementation

The MinimalEvm is a traditional interpreter used for validation:

```zig
// src/tracer/minimal_evm.zig
pub const MinimalEvm = struct {
    stack: ArrayList(u256),
    memory: AutoHashMap(u32, u8),
    pc: u32,
    gas_remaining: i64,
    bytecode: []const u8,
    // ...

    pub fn step(self: *MinimalEvm) !void {
        const opcode = self.bytecode[self.pc];
        switch (opcode) {
            0x01 => { // ADD
                const a = self.popStack();
                const b = self.popStack();
                self.pushStack(a +% b);
                self.pc += 1;
            },
            // ... 256 cases
        }
    }
};
```

## Tracer Assertions

Custom assertions that use the tracer's reporting:

```zig
// Usage in handlers
self.getTracer().assert(
    self.stack.size() >= 2,
    "ADD requires 2 stack items"
);

// Implementation
pub fn assert(self: *Tracer, condition: bool, message: []const u8) void {
    if (!condition) {
        self.reportError(message);
        // In debug: trigger debugger breakpoint
        // In release: return error
    }
}
```

## Divergence Reporting

When Frame and MinimalEvm diverge:

```zig
fn reportDivergence(self: *Tracer, comptime fmt: []const u8, args: anytype) void {
    std.log.err("Execution divergence at step {}: " ++ fmt, .{
        self.instruction_counter
    } ++ args);

    // Dump state for debugging
    self.dumpFrameState();
    self.dumpMinimalEvmState();

    // In debug builds, trigger breakpoint
    if (@import("builtin").mode == .Debug) {
        @breakpoint();
    }
}
```

## Build Mode Behavior

| Mode | Tracer Active | Validation | Performance |
|------|---------------|------------|-------------|
| Debug | Yes | Full state | Slowest |
| ReleaseSafe | Yes | Sampling | Medium |
| ReleaseFast | No | None | Fastest |
| ReleaseSmall | No | None | Fast |

```zig
// Conditional compilation
const builtin = @import("builtin");
if (comptime builtin.mode == .Debug or builtin.mode == .ReleaseSafe) {
    self.validateState();
}
```

## Common Divergence Causes

1. **Missing beforeInstruction()** - Handler doesn't sync tracer
2. **Wrong synthetic step count** - Fusion maps to wrong number of operations
3. **Stack order mismatch** - LIFO semantics violated
4. **Gas calculation error** - Different gas costs
5. **Context mismatch** - Block/transaction context differs

## Debugging Workflow

```bash
# 1. Run with tracer enabled (Debug build)
zig build test -Doptimize=Debug

# 2. Find divergence point
# Output: "Execution divergence at step 1234: Stack size mismatch"

# 3. Identify opcode
# Output shows cursor position → map to bytecode

# 4. Compare implementations
# Check handler vs MinimalEvm switch case

# 5. Fix and verify
zig build test
```

## Related Documentation

- [Dispatch System](./DISPATCH.md) - Schedule structure
- [Synthetic Opcodes](./SYNTHETIC-OPCODES.md) - Fusion handling
- [Testing](../dev/TESTING.md) - Test organization
