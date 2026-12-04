# Synthetic Opcodes

Synthetic opcodes are fused operations that combine common bytecode patterns into single dispatch items, reducing schedule length and improving performance while maintaining exact EVM semantics.

## Overview

During bytecode analysis, Guillotine detects common patterns and replaces them with synthetic handlers:

```
Original:    PUSH1 0x20, MSTORE    (2 opcodes, 2 schedule items each)
Fused:       PUSH_MSTORE_INLINE    (1 synthetic handler + 1 metadata)

Result: Fewer dispatch items, same gas cost, identical behavior
```

## Synthetic Opcode Definitions

All synthetic opcodes are defined in `src/opcodes/opcode_synthetic.zig`:

```zig
// src/opcodes/opcode_synthetic.zig
pub const OpcodeSynthetic = enum(u8) {
    // Arithmetic fusions (PUSH + operation), operand fits 64 bits
    PUSH_ADD_INLINE = 0xA5,      // PUSH small + ADD
    PUSH_SUB_INLINE = 0xAF,      // PUSH small + SUB
    PUSH_MUL_INLINE = 0xA7,      // PUSH small + MUL
    PUSH_DIV_INLINE = 0xA9,      // PUSH small + DIV

    // Bitwise fusions, operand fits 64 bits
    PUSH_AND_INLINE = 0xB5,      // PUSH small + AND
    PUSH_OR_INLINE = 0xB7,       // PUSH small + OR
    PUSH_XOR_INLINE = 0xB9,      // PUSH small + XOR
    AND_MASK160 = 0xC0,          // PUSH (2^160 - 1) + AND: address mask, no metadata
    PUSH_SHL_INLINE = 0xC1,      // PUSH0/PUSH1 shift + SHL
    PUSH_SHR_INLINE = 0xC2,      // PUSH0/PUSH1 shift + SHR

    // Memory fusions, offset fits 64 bits
    PUSH_MLOAD_INLINE = 0xB1,    // PUSH offset + MLOAD
    PUSH_MSTORE_INLINE = 0xB3,   // PUSH offset + MSTORE
    PUSH_MSTORE8_INLINE = 0xBB,  // PUSH offset + MSTORE8
    PUSH_MEMORY_OUT_OF_BOUNDS = 0xC7, // PUSH offset wider than 64 bits + MLOAD/MSTORE/MSTORE8

    // Static jump optimizations
    JUMP_TO_STATIC_LOCATION = 0xBD,   // Pre-resolved JUMP
    JUMPI_TO_STATIC_LOCATION = 0xBE,  // Pre-resolved JUMPI

    // Three-opcode fusions
    ISZERO_JUMPI = 0xC3,           // ISZERO + PUSH + JUMPI, target resolved at build time
    EQ_JUMPI = 0xC4,               // EQ + PUSH + JUMPI, target resolved at build time
    LT_JUMPI = 0xC5,               // LT + PUSH + JUMPI, target resolved at build time
    GT_JUMPI = 0xC6,               // GT + PUSH + JUMPI, target resolved at build time
    PUSH_ADD_DUP1_INLINE = 0xCB,   // PUSH + ADD + DUP1, operand fits 64 bits

    // PUSH + op with an operand wider than 64 bits, stored as 2, 3 or 4 inline limbs
    PUSH_ADD_LIMBS2 = 0xD0,  PUSH_ADD_LIMBS3 = 0xD1,  PUSH_ADD_LIMBS4 = 0xD2,
    PUSH_MUL_LIMBS2 = 0xD3,  PUSH_MUL_LIMBS3 = 0xD4,  PUSH_MUL_LIMBS4 = 0xD5,
    PUSH_DIV_LIMBS2 = 0xD6,  PUSH_DIV_LIMBS3 = 0xD7,  PUSH_DIV_LIMBS4 = 0xD8,
    PUSH_SUB_LIMBS2 = 0xD9,  PUSH_SUB_LIMBS3 = 0xDA,  PUSH_SUB_LIMBS4 = 0xDB,
    PUSH_AND_LIMBS2 = 0xDC,  PUSH_AND_LIMBS3 = 0xDD,  PUSH_AND_LIMBS4 = 0xDE,
    PUSH_OR_LIMBS2 = 0xDF,   PUSH_OR_LIMBS3 = 0xE0,   PUSH_OR_LIMBS4 = 0xE1,
    PUSH_XOR_LIMBS2 = 0xE2,  PUSH_XOR_LIMBS3 = 0xE3,  PUSH_XOR_LIMBS4 = 0xE4,
    PUSH_ADD_DUP1_LIMBS2 = 0xE5, PUSH_ADD_DUP1_LIMBS3 = 0xE6, PUSH_ADD_DUP1_LIMBS4 = 0xE7,

    // Schedule-only items (no bytecode instruction)
    BLOCK_BEGIN = 0xCE,            // Charges a fall-through basic block's gas, checks its stack
                                   // (after GAS, CALL*, CREATE*, SSTORE and a dynamic JUMPI;
                                   // static conditional jumps enter that block themselves)
    INVALID_JUMP_TARGET = 0xCF,    // Where a static jump to a non-JUMPDEST lands
};
```

Every opcode in this list is emitted by the schedule builder. A fusion that the
builder never emits has no handler: an unreachable handler is unverified code.
Every value lies in 0xA5-0xEF, which no fork assigns to an EVM opcode.

## Inline operands

Every operand of a fused `PUSH + op` is stored in the schedule itself, as 64-bit limbs
after the handler, least significant first. No schedule item holds a pointer to a
value. A fused `PUSH + op` handler comes in four variants, chosen by the number of
limbs the pushed value needs (`Dispatch.operandLimbCount`). The handler knows its limb
count at compile time, so it never checks at run time.

| Value | Handler | Items after the handler |
|-------|---------|-------------------------|
| fits 64 bits | `PUSH_<op>_INLINE` | 1 limb |
| fits 128 bits | `PUSH_<op>_LIMBS2` | 2 limbs |
| fits 192 bits | `PUSH_<op>_LIMBS3` | 3 limbs |
| wider | `PUSH_<op>_LIMBS4` | 4 limbs |

`<op>` is ADD, MUL, DIV, SUB, AND, OR, XOR or ADD_DUP1. The limb count comes from the
value, not from the PUSH width: `PUSH32 0x00..01; ADD` becomes `PUSH_ADD_INLINE`.

```zig
push_inline: PushInlineMetadata { .value: u64 }

// PUSH_ADD_INLINE
const value = cursor[1].push_inline.value;
// PUSH_ADD_LIMBS3: cursor[1..3] hold the operand
const operand = N.inlineOperand(3, cursor);
```

### Other two-opcode fusions

- `AND_MASK160` replaces `PUSH (2^160 - 1); AND` for any PUSH width whose value equals
  the mask. It carries no metadata and masks the limbs of the top stack item.
- `PUSH_SHL_INLINE` and `PUSH_SHR_INLINE` replace `PUSH0|PUSH1 shift; SHL|SHR`. The
  shift (0 to 255) is one inline item. Only PUSH0 and PUSH1 fuse, so the shift is
  always below 256, and only on forks that define SHL and SHR (Constantinople and later).
- `PUSH_MEMORY_OUT_OF_BOUNDS` replaces `PUSH offset; MLOAD|MSTORE|MSTORE8` when the
  offset does not fit 64 bits. It carries no metadata and halts with OutOfBounds, as the
  unfused MLOAD, MSTORE and MSTORE8 do on such an offset. An offset that fits 64 bits
  uses `PUSH_MLOAD_INLINE`, `PUSH_MSTORE_INLINE` or `PUSH_MSTORE8_INLINE`.

### PUSH0

On forks that define PUSH0 (Shanghai and later) it takes part in every fusion a
PUSH1-PUSH32 does, with the value 0: `PUSH0; op`, `ISZERO|EQ|LT|GT; PUSH0; JUMPI` and
`PUSH0; ADD; DUP1`. On earlier forks PUSH0 is never a fusion candidate and dispatches to
the invalid handler.

### Plain PUSH9-PUSH32: inline limbs

A PUSH that is not fused stores its value the same way, as 64-bit limbs, least
significant first. Its limb count comes from the PUSH width:

| Opcodes | Items after the handler |
|---------|-------------------------|
| PUSH1-PUSH8 | 1 limb |
| PUSH9-PUSH16 | 2 limbs |
| PUSH17-PUSH24 | 3 limbs |
| PUSH25-PUSH32 | 4 limbs |

```zig
// PUSH20: cursor[1..4] hold the value
var value: u256 = cursor[1].push_inline.value;
value |= @as(u256, cursor[2].push_inline.value) << 64;
value |= @as(u256, cursor[3].push_inline.value) << 128;
```

## Schedule item size

A schedule item is an untagged 8-byte `extern union` in untraced ReleaseFast and
ReleaseSmall builds. Debug and ReleaseSafe builds, and builds with the tracer enabled,
use a tagged union instead, so `validateOpcodeHandler`, `DispatchSchedule.validate`
and the tracer can check each item's kind. `Dispatch.item_tagged` tells which is in use.

## Handler Implementation

### Simple Fusion: PUSH_ADD_INLINE

```zig
// src/instructions/handlers_arithmetic_synthetic.zig
pub fn push_add_inline(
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
    // Tracer sync (executes PUSH + ADD in MinimalEvm when tracing is active)
    N.before(self, .PUSH_ADD_INLINE, cursor, s, gas);

    // Read 64-bit immediate directly from inline schedule metadata and add to TOS
    const push_value = cursor[1].push_inline.value;
    s.set_top_unsafe(s.peek_unsafe() +% @as(WordType, push_value));

    // Tail-call next handler (skip past handler + 1 metadata item)
    return N.next(self, .PUSH_ADD_INLINE, cursor, s, gas);
}
```

### Three-opcode fusion: ISZERO_JUMPI

```zig
// src/instructions/handlers_advanced_synthetic.zig
// ISZERO + PUSH target + JUMPI. cursor[1] holds the statically resolved target,
// cursor[2] the target block's metadata and cursor[3] the fall-through block's.
// Either way the handler enters the successor block itself.
pub fn iszero_jumpi(self: *FrameType, cursor: [*]const Dispatch.Item, sp: [*]WordType, gas: GasType, t0: u64, t1: u64, t2: u64, t3: u64) callconv(handler_cc) ExitCode {
    var s = N.StackView.init(sp, t0, t1, t2, t3);
    N.before(self, .ISZERO_JUMPI, cursor, s, gas);
    const value = s.pop_unsafe();
    if (value != 0) return Jump.fallThroughStaticJump(self, .ISZERO_JUMPI, cursor, cursor[3].jump_dest, s, gas);
    const target: [*]const Dispatch.Item = @ptrCast(@alignCast(cursor[1].jump_static.dispatch));
    return Jump.takeStaticJump(self, .ISZERO_JUMPI, target, cursor[2].jump_dest, s, gas);
}
```

### Compare-and-branch: EQ_JUMPI, LT_JUMPI, GT_JUMPI

`EQ|LT|GT; PUSH target; JUMPI` uses the same four-item layout as `ISZERO_JUMPI`: the
handler, the target cursor, the target block's metadata and the fall-through block's
metadata. The handler compares the top two stack items and branches. A static target
that is not a JUMPDEST resolves to the `INVALID_JUMP_TARGET` item, so InvalidJump is
raised only if the branch is taken.

## Pattern Detection

Bytecode analysis (`src/bytecode/bytecode.zig`) marks fusion candidates in its packed
bitmap: a PUSH followed by ADD, MUL, SUB, DIV, AND, OR, XOR, MLOAD, MSTORE, MSTORE8,
JUMP or JUMPI; a PUSH0 or PUSH1 followed by SHL or SHR; and an ISZERO, EQ, LT or GT
followed by PUSH and JUMPI. PUSH means PUSH1-PUSH32, and PUSH0 on forks that define it.
`getFusionData` then picks the fusion for a candidate, three-opcode patterns first:

1. `ISZERO; PUSH; JUMPI` becomes ISZERO_JUMPI.
2. `EQ|LT|GT; PUSH; JUMPI` becomes EQ_JUMPI, LT_JUMPI or GT_JUMPI.
3. `PUSH; ADD; DUP1` becomes PUSH_ADD_DUP1.
4. `PUSH; op` becomes the matching PUSH+op fusion.

## Gas Accounting

Synthetic opcodes maintain exact gas semantics:

```zig
// Gas cost = sum of fused operations
// PUSH_ADD_INLINE: 3 (PUSH) + 3 (ADD) = 6 gas
// ISZERO_JUMPI: 3 (ISZERO) + 3 (PUSH) + 10 (JUMPI) = 16 gas
// EQ_JUMPI: 3 (EQ) + 3 (PUSH) + 10 (JUMPI) = 16 gas
```

## Tracer Synchronization

The tracer must execute multiple reference steps for synthetic opcodes
(`instructionsCovered` in `src/tracer/minimal_evm_sync.zig`): 2 for every two-opcode
fusion, including `AND_MASK160`, `PUSH_SHL_INLINE`, `PUSH_SHR_INLINE`,
`PUSH_MEMORY_OUT_OF_BOUNDS` and each `PUSH_<op>_LIMBSn`; 3 for `ISZERO_JUMPI`,
`EQ_JUMPI`, `LT_JUMPI`, `GT_JUMPI`, `PUSH_ADD_DUP1_INLINE` and `PUSH_ADD_DUP1_LIMBSn`.

```zig
// src/tracer/tracer.zig
fn executeMinimalEvmForOpcode(opcode: UnifiedOpcode) void {
    const steps = switch (opcode) {
        .PUSH_ADD_INLINE, .PUSH_ADD_LIMBS2 => 2,       // PUSH + ADD
        .PUSH_MSTORE_INLINE => 2,                       // PUSH + MSTORE
        .ISZERO_JUMPI, .EQ_JUMPI => 3,                  // compare + PUSH + JUMPI
        .PUSH_ADD_DUP1_INLINE, .PUSH_ADD_DUP1_LIMBS2 => 3, // PUSH + ADD + DUP1
        else => 1,                                      // Regular opcodes
    };

    for (0..steps) |_| {
        minimal_evm.step();
    }
}
```

## Compile-Time Validation

Synthetic opcodes must not conflict with standard EVM opcodes:

```zig
// src/opcodes/opcode_synthetic.zig:96-100
comptime {
    for (@typeInfo(OpcodeSynthetic).@"enum".fields) |syn_field| {
        if (std.meta.intToEnum(Opcode, syn_field.value) catch null) |conflicting| {
            @compileError("Synthetic opcode conflicts with: " ++ @tagName(conflicting));
        }
    }
}
```

## Performance Impact

| Pattern | Occurrences* | Benefit |
|---------|--------------|---------|
| PUSH + ADD | Very common | 50% fewer dispatch items |
| PUSH + MSTORE | Very common | 50% fewer dispatch items |
| ISZERO + PUSH + JUMPI | Common (`require`, loops) | 3 handlers become 1 |
| PUSH + ADD + DUP1 | Common in loops | 3 handlers become 1 |

*Based on analysis of typical Solidity contracts

## Descriptions for Debugging

```zig
// src/opcodes/opcode_synthetic.zig
pub fn describe(self: OpcodeSynthetic) []const u8 {
    return switch (self) {
        .PUSH_ADD_INLINE, .PUSH_ADD_LIMBS2, .PUSH_ADD_LIMBS3, .PUSH_ADD_LIMBS4 => "PUSH+ADD fusion",
        .PUSH_MSTORE_INLINE => "PUSH+MSTORE fusion",
        .ISZERO_JUMPI => "ISZERO+JUMPI pattern",
        .EQ_JUMPI => "EQ+JUMPI pattern",
        // ...
    };
}
```

## Related Documentation

- [Dispatch System](./DISPATCH.md) - Schedule structure
- [Tracer System](./TRACER.md) - Synchronization handling
- [Bytecode Analysis](../dev/ARCHITECTURE.md#bytecode-analysis) - Pattern detection
