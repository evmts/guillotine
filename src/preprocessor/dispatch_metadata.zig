//! Inline metadata item types embedded in the dispatch schedule (jump targets, block gas, immediates).
const std = @import("std");
const verified_ops = @import("../core/verified_ops.zig");

/// Metadata types for dispatch instruction stream
/// These structs contain pre-computed data that helps opcodes execute more efficiently
/// Creates metadata types for a given Frame type
pub fn DispatchMetadata(comptime FrameType: type) type {
    return struct {
        /// Metadata for JUMPDEST operations containing pre-calculated gas and stack requirements.
        /// This enables efficient block-level gas accounting and stack validation.
        /// Instead of calculating static gas every opcode we precalculate it in analysis and then
        /// Add it in one shot when we land on a new jump destination. This turns N gas calculations into 1
        /// The stack validations allows us to use unsafe stack operations such as pop_unsafe that avoid bounds checking
        /// by prevalidating that the stack won't overflow or underflow on jump destination for all following opcodes
        ///
        /// The stack bounds are stored in the form the block-entry guard reads: the
        /// items the block needs and the number of entry heights it accepts
        /// (`verified_ops.blockEntrySpan`). Entering the block then costs one
        /// subtraction and one compare (`verified_ops.blockStackGuardSpan`). Build one
        /// with `init`.
        pub const JumpDestMetadata = packed struct(u64) {
            /// Total gas cost for the entire basic block starting at this JUMPDEST
            gas: u32 = 0,
            /// Items the stack must hold when the block is entered.
            min_stack: u16 = 0,
            /// Entry heights the block accepts, from `min_stack` up:
            /// `stack_capacity - min_stack - max_stack + 1`, or 0 when no height is
            /// valid. The default is the empty block's: every height.
            entry_span: u16 = verified_ops.blockEntrySpan(0, 0, stack_capacity),

            const stack_capacity = FrameType.Stack.stack_capacity;

            /// The metadata of a block that charges `gas`, needs `min_stack` items on
            /// entry and grows the stack by at most `max_stack` items. Negative bounds
            /// are no requirement, as the analysis reports them.
            pub fn init(gas: u32, min_stack: i16, max_stack: i16) JumpDestMetadata {
                const min_u: u16 = if (min_stack > 0) @intCast(min_stack) else 0;
                const max_u: u16 = if (max_stack > 0) @intCast(max_stack) else 0;
                return .{
                    .gas = gas,
                    .min_stack = min_u,
                    .entry_span = verified_ops.blockEntrySpan(min_u, max_u, stack_capacity),
                };
            }
        };

        /// The metadata to validate gas and stack sizes for the first block executed by
        /// the bytecode. `Frame.interpret` checks it once per frame, so it keeps the
        /// analysis' bounds as they are.
        pub const FirstBlockMetadata = packed struct(u64) {
            /// Total gas cost of the first basic block.
            gas: u32 = 0,
            /// Items the stack must hold when the frame starts.
            min_stack: i16 = 0,
            /// Most items the first block adds to the stack.
            max_stack: i16 = 0,
        };

        /// One 64-bit word of a PUSH value, stored inline in the dispatch array.
        /// PUSH1-8 and fused PUSH + op handlers with an operand that fits 64 bits use
        /// one; PUSH9-32 and the wide fusions (`*_LIMBS2..4`) use two to four, least
        /// significant limb first.
        pub const PushInlineMetadata = packed struct(u64) { value: u64 };

        /// Metadata for static jump locations - contains a direct pointer to the jump destination dispatch
        /// This avoids the binary search in findJumpTarget
        pub const JumpStaticMetadata = extern struct { dispatch: *const anyopaque };

        /// Our instruction set does not match bytecode 1-to-1 when fusions are enabled,
        /// so we do not track PC during execution. Provide PC metadata directly to avoid
        /// mapping our schedule index back to the original bytecode PC.
        /// Padded to exactly 64 bits so it fits an untagged 8-byte schedule item for every `PcType`.
        pub const PcMetadata = packed struct(u64) {
            value: FrameType.PcType,
            _padding: @Int(.unsigned, 64 - @bitSizeOf(FrameType.PcType)) = 0,
        };
    };
}

// ============================
// Tests
// ============================

const testing = std.testing;

// Mock frame type for testing
const TestFrame = struct {
    pub const WordType = u256;
    pub const PcType = u32;
    pub const Stack = struct {
        pub const stack_capacity = 1024;
    };
};

test "JumpDestMetadata packs correctly into 64 bits" {
    const Metadata = DispatchMetadata(TestFrame);

    try testing.expectEqual(@as(usize, 8), @sizeOf(Metadata.JumpDestMetadata));

    const metadata = Metadata.JumpDestMetadata.init(1000, 10, 100);

    try testing.expectEqual(@as(u32, 1000), metadata.gas);
    try testing.expectEqual(@as(u16, 10), metadata.min_stack);
    try testing.expectEqual(@as(u16, 1024 - 10 - 100 + 1), metadata.entry_span);
}

test "JumpDestMetadata.init clamps negative bounds and marks impossible blocks" {
    const Metadata = DispatchMetadata(TestFrame);

    // The empty block, built either way, accepts every height.
    const empty = Metadata.JumpDestMetadata.init(0, -10, -3);
    try testing.expectEqual(@as(u16, 0), empty.min_stack);
    try testing.expectEqual(@as(u16, 1025), empty.entry_span);
    try testing.expectEqual(@as(u64, @bitCast(Metadata.JumpDestMetadata{})), @as(u64, @bitCast(empty)));

    // A block needing more than the stack holds accepts no height.
    const impossible = Metadata.JumpDestMetadata.init(5, 600, 425);
    try testing.expectEqual(@as(u16, 600), impossible.min_stack);
    try testing.expectEqual(@as(u16, 0), impossible.entry_span);
    try testing.expectEqual(@as(u16, 1), Metadata.JumpDestMetadata.init(5, 600, 424).entry_span);
}

test "PushInlineMetadata stores u64 values" {
    const Metadata = DispatchMetadata(TestFrame);

    try testing.expectEqual(@as(usize, 8), @sizeOf(Metadata.PushInlineMetadata));

    const metadata = Metadata.PushInlineMetadata{
        .value = 0xDEADBEEFCAFEBABE,
    };

    try testing.expectEqual(@as(u64, 0xDEADBEEFCAFEBABE), metadata.value);
}

test "PcMetadata stores program counter value" {
    const Metadata = DispatchMetadata(TestFrame);

    const metadata = Metadata.PcMetadata{
        .value = 12345,
    };

    try testing.expectEqual(@as(u32, 12345), metadata.value);
}

test "every metadata type fits one 8-byte schedule item" {
    const Metadata = DispatchMetadata(TestFrame);

    try testing.expectEqual(@as(usize, 8), @sizeOf(Metadata.JumpDestMetadata));
    try testing.expectEqual(@as(usize, 8), @sizeOf(Metadata.PushInlineMetadata));
    try testing.expectEqual(@as(usize, 8), @sizeOf(Metadata.PcMetadata));
    try testing.expect(@sizeOf(Metadata.JumpStaticMetadata) <= 8);
}

test "FirstBlockMetadata keeps the analysis bounds in one 8-byte item" {
    const Metadata = DispatchMetadata(TestFrame);

    try testing.expectEqual(@as(usize, 8), @sizeOf(Metadata.FirstBlockMetadata));
    const first = Metadata.FirstBlockMetadata{ .gas = 3, .min_stack = 2, .max_stack = 7 };
    try testing.expectEqual(@as(i16, 2), first.min_stack);
    try testing.expectEqual(@as(i16, 7), first.max_stack);
}
