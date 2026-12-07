# Bytecode Preprocessor

Advanced bytecode preprocessing and optimization system for maximizing EVM execution performance through dispatch optimization, instruction fusion patterns, and jump table generation with static resolution.

## Overview

The preprocessor module transforms raw EVM bytecode into highly optimized dispatch schedules, enabling Guillotine to achieve superior performance through compile-time analysis and runtime optimization. It implements sophisticated bytecode analysis, instruction fusion with 15+ synthetic opcodes, static jump resolution, and efficient dispatch table generation.

## Components

### Core Processing

- **`dispatch.zig`** - Main dispatch schedule generation with 15+ fusion patterns and static jump resolution
- **`dispatch_metadata.zig`** - Packed metadata structures for dispatch optimization (64-bit aligned)
- **`dispatch_opcode_data.zig`** - Comptime opcode-specific data extraction with type safety
- **`dispatch_test.zig`** - Comprehensive testing suite for dispatch functionality

### Specialized Modules

- **`dispatch_jump_table.zig`** - Open-addressed table of 8-byte `{ pc, offset }` buckets: a dynamic JUMP is one multiply, one shift and (almost always) one bucket read
- **`dispatch_jump_table_builder.zig`** - Builder pattern for jump table construction
- **`dispatch_pretty_print.zig`** - Human-readable dispatch schedule visualization with ANSI colors
- **`dispatch_allocated_memory.zig`** - Memory allocation tracking for dispatch items
- **`dispatch_item.zig`** - 64-bit dispatch item union definitions

## Features

### Bytecode Analysis

- **Single-pass parsing** - Complete bytecode analysis with opcode recognition and validation
- **Jump destination mapping** - Binary-searchable JUMPDEST location tracking with PC indexing
- **Basic block analysis** - First block gas calculation for immediate execution optimization
- **Pattern recognition** - Identifies 8+ high-impact fusion patterns automatically

### Instruction Fusion (15+ Synthetic Opcodes)

- **Arithmetic fusion** - PUSH+ADD/MUL/SUB/DIV with the operand stored as 1 to 4 inline 64-bit limbs (`*_INLINE`, `*_LIMBS2..4`)
- **Bitwise fusion** - PUSH+AND/OR/XOR with the same operand storage, `AND_MASK160` for `PUSH (2^160 - 1); AND`, `PUSH_SHL_INLINE`/`PUSH_SHR_INLINE` for `PUSH0|PUSH1 shift; SHL|SHR`
- **Memory fusion** - PUSH+MLOAD/MSTORE/MSTORE8 with a 64-bit inline offset; a wider offset becomes `PUSH_MEMORY_OUT_OF_BOUNDS`, which halts with OutOfBounds
- **PUSH0** - Fuses like PUSH1-PUSH32 on forks that define it; never a fusion candidate on earlier forks
- **Static jump resolution** - Direct dispatch pointer jumps bypassing binary search
- **Multi-operation fusion** - Advanced patterns: MULTI_PUSH, DUP3_ADD_MSTORE, FUNCTION_DISPATCH
- **Control flow optimization** - ISZERO_JUMPI, EQ_JUMPI, LT_JUMPI, GT_JUMPI, CALLVALUE_CHECK, PUSH0_REVERT patterns

### Dispatch Optimization

- **O(1) dispatch** - Prebuilt schedule eliminates bytecode parsing during execution
- **Cache-friendly layout** - 64-bit aligned dispatch items for optimal memory access
- **Inline values** - Every PUSH value and fused operand is stored in the dispatch stream as 1 to 4 64-bit limbs, least significant first; no item points at a value
- **Forward reference resolution** - Single-pass static jump resolution without backpatching

### Jump Table Generation

- **Binary search optimization** - Interpolated starting points reduce average search iterations
- **Static validation** - All jump destinations validated during preprocessing
- **Compact entries** - Direct dispatch pointers eliminate binary search for static jumps
- **Cache-optimized layout** - Sequential memory access patterns for dispatch items

## Usage Examples

### Basic Dispatch Generation

```zig
const std = @import("std");
const Dispatch = @import("dispatch.zig").Dispatch;
const Frame = @import("../frame/frame.zig").Frame;

pub fn createDispatch(allocator: std.mem.Allocator, bytecode: anytype) !Dispatch(Frame).DispatchSchedule {
    const opcode_handlers = &frame_handlers.OPCODE_HANDLERS;
    
    // Generate optimized dispatch schedule with fusion patterns
    const schedule = try Dispatch(Frame).init(
        allocator,
        bytecode,
        opcode_handlers,
    );
    
    return schedule; // Returns DispatchSchedule with items and u256_values
}
```

### Jump Table

The schedule builds its jump table itself and owns it: `DispatchSchedule.jump_table`
is the only record of the code's JUMPDESTs. JUMPDESTs arrive in PC order from the
bytecode iterator, so nothing is sorted, and static jumps are resolved from the same
table at build time.

```zig
var schedule = try DispatchType.DispatchSchedule.init(allocator, bytecode, &handlers, tracer);
defer schedule.deinit(); // frees the items, the wide PUSH operands and the jump table

const target = schedule.jump_table.findJumpTarget(pc); // null: not a JUMPDEST
```

### Static Jumps

A static jump (`PUSH target; JUMP`, `PUSH target; JUMPI`, `ISZERO; PUSH target; JUMPI`,
`EQ|LT|GT; PUSH target; JUMPI`)
enters its successor block from its own handler. Its item carries the metadata it needs:

```
JUMP_TO_STATIC_LOCATION:   [handler] [jump_static] [jump_dest: target block]
JUMPI_TO_STATIC_LOCATION:  [handler] [jump_static] [jump_dest: target block] [jump_dest: fall-through block]
ISZERO_JUMPI:              [handler] [jump_static] [jump_dest: target block] [jump_dest: fall-through block]
EQ_JUMPI/LT_JUMPI/GT_JUMPI: [handler] [jump_static] [jump_dest: target block] [jump_dest: fall-through block]
```

`jump_static` points at the first instruction after the target JUMPDEST, and the target
block's metadata is a copy of that JUMPDEST's. A taken jump charges and validates the
block and continues there: one dispatch, not two. A conditional jump that is not taken
charges the fall-through block from its last item, so no `BLOCK_BEGIN` follows it. A
jump to anything but a JUMPDEST points at the invalid-jump item and charges nothing.
JUMPDEST still does the block entry for dynamic jumps and for straight-line fall-through.

Builds with instruction hooks (Debug, ReleaseSafe, tracing) run the JUMPDEST's own block
entry on the JUMPDEST's cursor instead, so the tracer and MinimalEvm see the JUMPDEST as
a step of its own.

### Dispatch Execution

```zig
pub fn executeWithDispatch(
    frame: *Frame,
    dispatch_schedule: *const Dispatch(Frame).DispatchSchedule,
) !void {
    var dispatch = dispatch_schedule.getDispatch();
    
    // Execute first block gas optimization
    const first_block_gas = dispatch.getFirstBlockGas();
    try frame.gas.consume(first_block_gas.gas);
    
    while (true) {
        const item = dispatch.cursor[0];
        dispatch.cursor += 1;
        
        switch (item) {
            .opcode_handler => |handler| {
                try handler(frame, dispatch.cursor);
                // Handler is responsible for advancing cursor and termination
            },
            .jump_dest => |metadata| {
                // Apply basic block gas and stack validation
                try frame.gas.consume(metadata.gas);
                // Handlers can use unsafe operations after validation
            },
            .push_inline => |metadata| {
                try frame.stack.push_unsafe(@intCast(metadata.value));
                dispatch.cursor += 1;
            },
            .jump_static => |metadata| {
                // Direct jump to resolved dispatch location
                dispatch.cursor = @ptrCast(metadata.dispatch);
            },
        }
    }
}
```

### Instruction Fusion

```zig
// A fused PUSH + op: the handler, then the operand as 1 to 4 inline 64-bit limbs,
// least significant first. The limb count comes from the value, not the PUSH width,
// and selects the handler: PUSH_<op>_INLINE for one limb, PUSH_<op>_LIMBS2..4 for more.
fn handleFusionOperation(
    schedule_items: anytype,
    schedule_allocator: std.mem.Allocator,
    value: FrameType.WordType,
    fusion_type: ValueFusionType,
) !void {
    const limbs = operandLimbCount(value);
    try appendSynthetic(schedule_items, schedule_allocator, getSyntheticOpcode(fusion_type, limbs));
    try appendLimbs(schedule_items, schedule_allocator, value, limbs);
}
```

`PUSH (2^160 - 1); AND` becomes `AND_MASK160`, one handler without metadata.
`handleShiftFusion` emits `PUSH_SHL_INLINE` or `PUSH_SHR_INLINE` with the shift
(0 to 255) as one inline item. `handleMemoryFusion` emits `PUSH_MLOAD_INLINE`,
`PUSH_MSTORE_INLINE` or `PUSH_MSTORE8_INLINE` with a 64-bit offset, and the
metadata-free `PUSH_MEMORY_OUT_OF_BOUNDS` for a wider offset.

### Gas Cost Optimization

```zig
pub fn calculateFirstBlockGas(bytecode: []const u8) u64 {
    var gas: u64 = 0;
    var iter = bytecode.createIterator();
    const opcode_info = @import("../opcodes/opcode_data.zig").OPCODE_INFO;
    
    while (iter.next()) |op_data| {
        switch (op_data) {
            .regular => |data| {
                const gas_cost = opcode_info[data.opcode].gas_cost;
                gas = std.math.add(u64, gas, gas_cost) catch gas;
                
                // Stop at control flow instructions
                switch (data.opcode) {
                    0x56, 0x57, 0x00, 0xf3, 0xfd, 0xfe, 0xff => return gas,
                    else => {},
                }
            },
            .push => |data| {
                const push_opcode = 0x60 + data.size - 1;
                const gas_cost = opcode_info[push_opcode].gas_cost;
                gas = std.math.add(u64, gas, gas_cost) catch gas;
            },
            .jumpdest => return gas,
            else => gas += 6, // Default cost
        }
    }
    
    return gas;
}
```

## API Reference

### Dispatch Types

#### Main Dispatch

```zig
pub fn Dispatch(comptime FrameType: type) type {
    return struct {
        cursor: [*]const Item,
        
        pub const Item = union(enum) {
            opcode_handler: OpcodeHandler,
            jump_dest: JumpDestMetadata,
            push_inline: PushInlineMetadata,
            pc: PcMetadata,
            jump_static: JumpStaticMetadata,
            first_block_gas: FirstBlockMetadata,
        };
    };
}
```

#### Metadata Types

- `JumpDestMetadata` - Jump destination information and gas costs
- `PushInlineMetadata` - One 64-bit limb of a PUSH value or fused operand, embedded directly in dispatch
- `PcMetadata` - Program counter values for PC instruction
- `JumpStaticMetadata` - Static jump destination pointers

### Core Functions

- `init()` - Create optimized dispatch schedule from bytecode
- `DispatchSchedule.jump_table` - JUMPDEST lookup table, built with the schedule
- `calculateFirstBlockGas()` - Compute gas cost for initial execution block
- `getOpData()` - Extract opcode-specific data from dispatch cursor

### Optimization Features

#### Instruction Fusion Types

- `push_add_fusion` - PUSH followed by ADD
- `push_mul_fusion` - PUSH followed by MUL
- `push_sub_fusion` - PUSH followed by SUB
- `push_div_fusion` - PUSH followed by DIV
- `push_and_fusion` - PUSH followed by AND
- `push_or_fusion` - PUSH followed by OR
- `push_xor_fusion` - PUSH followed by XOR
- `push_shl_fusion` / `push_shr_fusion` - PUSH0 or PUSH1 followed by SHL / SHR
- `push_mload_fusion` / `push_mstore_fusion` / `push_mstore8_fusion` - PUSH followed by MLOAD / MSTORE / MSTORE8
- `iszero_jumpi` - ISZERO, PUSH, JUMPI
- `compare_jumpi` - EQ, LT or GT, then PUSH, JUMPI
- `push_add_dup1` - PUSH, ADD, DUP1
- `push_jump_fusion` - PUSH followed by JUMP (static jumps)
- `push_jumpi_fusion` - PUSH followed by JUMPI (conditional static jumps)

## Important Considerations

### Memory Management

- **Value ownership** - PUSH values and fused operands are inline schedule items; the schedule owns no separate value storage
- **Cleanup responsibility** - Caller must free dispatch schedule memory
- **Allocation tracking** - Optional memory allocation tracking for debugging

### Performance Optimization

- **Single-pass analysis** - Bytecode is analyzed only once during preprocessing
- **Cache-friendly access** - Sequential memory access patterns for dispatch
- **Minimal overhead** - Optimized for high-frequency execution paths
- **Static resolution** - Maximum resolution at preprocessing time

### Validation and Safety

- **Jump validation** - All jump destinations are validated during preprocessing
- **Gas calculation accuracy** - Precise gas cost computation prevents underflow
- **Error propagation** - Preprocessing errors are properly propagated
- **Runtime safety** - Invalid operations result in proper error handling

### Advanced Features

- **Forward reference resolution** - Handles forward jumps without second pass
- **Fusion pattern recognition** - Automatic detection of fusable instruction patterns
- **Binary search optimization** - Efficient jump table lookup implementation
- **Pretty printing** - Human-readable dispatch schedule visualization

## Testing and Validation

The preprocessor includes extensive tests covering:

- **Unit tests** - Individual component functionality
- **Integration tests** - End-to-end bytecode processing
- **Fuzzing tests** - Robustness against malformed bytecode
- **Performance benchmarks** - Optimization effectiveness measurement

## Development Workflow

1. **Parse** - Analyze raw bytecode structure and opcodes
2. **Optimize** - Apply instruction fusion and static analysis
3. **Generate** - Create optimized dispatch schedule
4. **Validate** - Verify jump destinations and gas calculations
5. **Execute** - Use preprocessed schedule for high-performance execution

The preprocessor is a critical component enabling Guillotine's exceptional performance, transforming bytecode analysis from a runtime cost to a one-time preprocessing step that enables optimal execution performance.

### Selecting Tier 1 fusions

`EvmConfig.fusion_profile` defaults to `.legacy`. A custom profile selects
synthetic opcode names, including individual significant-limb variants.
For example, `.fusion_profile = .{ .mask = FusionMask.initMany(&.{ .PUSH_ADD_INLINE, .EQ_JUMPI }) }`
keeps narrow ADD and static EQ branches. Disabling ADD-DUP1 lets a matching
PUSH use ordinary fused ADD. Clear `prefer_add_dup1` to prefer ADD when both
rules match. `BLOCK_BEGIN` and `INVALID_JUMP_TARGET` are always available.
`FusionProfile.off` also disables the Tier 0 static-jump lookahead.

Collect a dynamic Tier 1 basic-block census on out-of-sample blocks (`-Devm-fusion-trace=true`), evaluate or mine candidate masks with `zig build fusion-sim`, and run the Resolution IV factorial + pinned-core real-benchmark optimizer (`scripts/fusion-opt.py`):

```sh
zig build bench-blocks-build -Doptimize=ReleaseFast -Devm-fusion-trace=true
./zig-out/bin/guillotine-bench-blocks --bundle <train-blocks.json> --iterations 1 --warmup 0 --dump-fusion-trace train.ft
zig build fusion-sim -- census train.ft
zig build fusion-sim -- mine train.ft
python3 scripts/fusion-opt.py guard <train-blocks.json>
python3 scripts/fusion-opt.py design --out design.json
python3 scripts/fusion-opt.py analyze results.json --metric cold_ms
```

`scripts/fusion-opt.py guard` mechanically rejects any bundle overlapping the sealed canonical benchmark range (`26498000..26498999`). `guillotine-fusion-sim` mirrors `Bytecode.fusionAt` and `Dispatch.quickPlainTables` in Zig so dynamic hit counts, boundary-shift shadowing, decode probes, and emitted schedule items stay exact across all 66 selectable fusions.
