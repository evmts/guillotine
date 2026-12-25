//! Runtime-selected synthetic slowdowns for the block-subset pilot (scratch builds only).
//!
//! `hit` runs at the start of every Tier 1 handler. With all delays at zero it costs one load and
//! one not-taken branch per class, in the baseline and in every slowed run alike, so an A/B pair
//! uses the same machine code and differs only in the delay table.
const std = @import("std");
const builtin = @import("builtin");

pub const Class = enum(u8) {
    add_sub,
    mul_div_mod,
    addmod_mulmod,
    exp,
    bitwise,
    shift,
    compare,
    keccak,
    memory,
    copy,
    sload,
    sstore,
    jump,
    call,
    create,
    log,
    account_read,
    transient,
    ecrecover,
    other_precompile,
};
const classes = std.enums.values(Class);
pub const class_count = classes.len;
/// A delay entry with this value counts events instead of delaying them.
pub const count_events: u64 = std.math.maxInt(u64);

pub var delay: [class_count]u64 = @splat(0);
pub var events: [class_count]u64 = @splat(0);

/// The words of a handler's tag name that put it in a class. A fused handler such as ADD_MSTORE
/// belongs to every class it names.
fn words(comptime class: Class) []const []const u8 {
    return switch (class) {
        .add_sub => &.{ "ADD", "SUB" },
        .mul_div_mod => &.{ "MUL", "DIV", "SDIV", "MOD", "SMOD" },
        .addmod_mulmod => &.{ "ADDMOD", "MULMOD" },
        .exp => &.{"EXP"},
        .bitwise => &.{ "AND", "OR", "XOR" },
        .shift => &.{ "SHL", "SHR", "SAR", "BYTE", "SIGNEXTEND" },
        .compare => &.{ "LT", "GT", "SLT", "SGT", "EQ", "ISZERO" },
        .keccak => &.{"KECCAK256"},
        .memory => &.{ "MLOAD", "MSTORE", "MSTORE8" },
        .copy => &.{ "MCOPY", "CALLDATACOPY", "CODECOPY", "RETURNDATACOPY", "EXTCODECOPY" },
        .sload => &.{"SLOAD"},
        .sstore => &.{"SSTORE"},
        .jump => &.{ "JUMP", "JUMPI" },
        .call => &.{ "CALL", "CALLCODE", "DELEGATECALL", "STATICCALL" },
        .create => &.{ "CREATE", "CREATE2" },
        .log => &.{ "LOG0", "LOG1", "LOG2", "LOG3", "LOG4" },
        .account_read => &.{ "BALANCE", "SELFBALANCE", "EXTCODESIZE", "EXTCODEHASH" },
        .transient => &.{ "TLOAD", "TSTORE" },
        .ecrecover, .other_precompile => &.{},
    };
}

pub fn covers(comptime class: Class, comptime name: []const u8) bool {
    @setEvalBranchQuota(100_000);
    // An out-of-bounds fused push always fails the frame; it touches no memory.
    if (std.mem.eql(u8, name, "PUSH_MEMORY_OUT_OF_BOUNDS")) return false;
    // Not a jump instruction, but the block entry after a JUMPI that was not taken.
    if (std.mem.eql(u8, name, "INVALID_JUMP_TARGET")) return false;
    var parts = std.mem.splitScalar(u8, name, '_');
    while (parts.next()) |part| {
        for (words(class)) |word| if (std.mem.eql(u8, part, word)) return true;
    }
    return false;
}

pub inline fn hit(comptime name: []const u8) void {
    inline for (classes) |class| {
        if (comptime covers(class, name)) slow(class);
    }
}

pub inline fn slow(comptime class: Class) void {
    const index = comptime @backingInt(class);
    const turns = delay[index];
    if (turns != 0) {
        @branchHint(.unlikely);
        if (turns == count_events) events[index] += 1 else spin(turns);
    }
}

/// About one cycle per turn, no memory access and no call, so no handler gains a stack frame.
inline fn spin(turns: u64) void {
    var left = turns;
    asm volatile (
        \\1: decq %[left]
        \\jnz 1b
        : [left] "+r" (left),
        :
        : .{ .cc = true });
}

test "fused handlers belong to every class they name and look-alikes do not match" {
    try std.testing.expect(covers(.add_sub, "ADD_MSTORE") and covers(.memory, "ADD_MSTORE"));
    try std.testing.expect(covers(.compare, "LT_ISZERO_JUMPI") and covers(.jump, "LT_ISZERO_JUMPI"));
    try std.testing.expect(!covers(.add_sub, "ADDMOD") and !covers(.mul_div_mod, "MULMOD"));
    try std.testing.expect(!covers(.jump, "JUMPDEST") and !covers(.call, "CALLDATALOAD"));
    try std.testing.expect(!covers(.memory, "PUSH_MEMORY_OUT_OF_BOUNDS"));
}

test "a zero delay does nothing, the sentinel counts, other values spin" {
    delay = @splat(0);
    events = @splat(0);
    slow(.sload);
    try std.testing.expectEqual(0, events[@backingInt(Class.sload)]);
    delay[@backingInt(Class.sload)] = count_events;
    hit("SLOAD");
    hit("SSTORE");
    delay[@backingInt(Class.sload)] = 3;
    hit("SLOAD");
    try std.testing.expectEqual(1, events[@backingInt(Class.sload)]);
    try std.testing.expectEqual(0, events[@backingInt(Class.sstore)]);
}
