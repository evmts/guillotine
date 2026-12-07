//! Host trampolines: the C-ABI entry points native code calls for every
//! opcode that reads or writes state outside the `JitContext` (storage,
//! environment, logs, calls, creates).
//!
//! A trampoline takes the context, works on the EVM stack through
//! `ctx.stack_ptr`, charges all of the opcode's gas (static and dynamic)
//! against `ctx.gas_remaining`, and returns 0 or the `ExitCode` that ends the
//! run. It must leave `ctx.stack_ptr`, `ctx.gas_remaining`, `ctx.memory_ptr`
//! and `ctx.memory_len` current: native code reloads them after the call.
//!
//! Every entry is nullable. Code that uses a stateful opcode compiles only
//! under `Options.stateful`; if the host left that opcode's trampoline null,
//! the run ends with `ExitCode.fallback` when it reaches the opcode.
//!
//! A trampoline never returns `fallback` after it changed state: the run
//! cannot be replayed once a side effect happened. `evm_bridge.zig` provides
//! the trampolines for `Evm`.

const std = @import("std");

/// `fn (ctx: *JitContext) callconv(.c) u32`, with the context untyped so this
/// file does not depend on `root.zig`.
pub const HostFn = *const fn (ctx: *anyopaque) callconv(.c) u32;

pub const HostHelpers = extern struct {
    // Environment and block.
    address: ?HostFn = null,
    balance: ?HostFn = null,
    origin: ?HostFn = null,
    caller: ?HostFn = null,
    callvalue: ?HostFn = null,
    calldatacopy: ?HostFn = null,
    codesize: ?HostFn = null,
    codecopy: ?HostFn = null,
    gasprice: ?HostFn = null,
    extcodesize: ?HostFn = null,
    extcodecopy: ?HostFn = null,
    returndatasize: ?HostFn = null,
    returndatacopy: ?HostFn = null,
    extcodehash: ?HostFn = null,
    blockhash: ?HostFn = null,
    coinbase: ?HostFn = null,
    timestamp: ?HostFn = null,
    number: ?HostFn = null,
    prevrandao: ?HostFn = null,
    gaslimit: ?HostFn = null,
    chainid: ?HostFn = null,
    selfbalance: ?HostFn = null,
    basefee: ?HostFn = null,
    blobhash: ?HostFn = null,
    blobbasefee: ?HostFn = null,
    slotnum: ?HostFn = null,
    // Storage.
    sload: ?HostFn = null,
    sstore: ?HostFn = null,
    tload: ?HostFn = null,
    tstore: ?HostFn = null,
    // Logs.
    log0: ?HostFn = null,
    log1: ?HostFn = null,
    log2: ?HostFn = null,
    log3: ?HostFn = null,
    log4: ?HostFn = null,
    // EIP-8141 frame transactions (Bogotá).
    approve: ?HostFn = null,
    txparamload: ?HostFn = null,
    txparamsize: ?HostFn = null,
    txparamcopy: ?HostFn = null,
    framedataload: ?HostFn = null,
    framedatacopy: ?HostFn = null,
    frameparam: ?HostFn = null,
    // Calls and creation.
    create: ?HostFn = null,
    call: ?HostFn = null,
    callcode: ?HostFn = null,
    delegatecall: ?HostFn = null,
    create2: ?HostFn = null,
    staticcall: ?HostFn = null,
    selfdestruct: ?HostFn = null,
};

/// One stateful opcode: its byte, its trampoline and its stack effect.
pub const HostOp = struct {
    op: u8,
    name: []const u8,
    pops: u8,
    pushes: u8,
    /// The opcode ends the frame when it succeeds (SELFDESTRUCT).
    exits: bool = false,

    /// Byte offset of the trampoline pointer in `HostHelpers`.
    pub fn offset(comptime self: HostOp) u16 {
        return @offsetOf(HostHelpers, self.name);
    }
};

pub const ops = [_]HostOp{
    .{ .op = 0x30, .name = "address", .pops = 0, .pushes = 1 },
    .{ .op = 0x31, .name = "balance", .pops = 1, .pushes = 1 },
    .{ .op = 0x32, .name = "origin", .pops = 0, .pushes = 1 },
    .{ .op = 0x33, .name = "caller", .pops = 0, .pushes = 1 },
    .{ .op = 0x34, .name = "callvalue", .pops = 0, .pushes = 1 },
    .{ .op = 0x37, .name = "calldatacopy", .pops = 3, .pushes = 0 },
    .{ .op = 0x38, .name = "codesize", .pops = 0, .pushes = 1 },
    .{ .op = 0x39, .name = "codecopy", .pops = 3, .pushes = 0 },
    .{ .op = 0x3A, .name = "gasprice", .pops = 0, .pushes = 1 },
    .{ .op = 0x3B, .name = "extcodesize", .pops = 1, .pushes = 1 },
    .{ .op = 0x3C, .name = "extcodecopy", .pops = 4, .pushes = 0 },
    .{ .op = 0x3D, .name = "returndatasize", .pops = 0, .pushes = 1 },
    .{ .op = 0x3E, .name = "returndatacopy", .pops = 3, .pushes = 0 },
    .{ .op = 0x3F, .name = "extcodehash", .pops = 1, .pushes = 1 },
    .{ .op = 0x40, .name = "blockhash", .pops = 1, .pushes = 1 },
    .{ .op = 0x41, .name = "coinbase", .pops = 0, .pushes = 1 },
    .{ .op = 0x42, .name = "timestamp", .pops = 0, .pushes = 1 },
    .{ .op = 0x43, .name = "number", .pops = 0, .pushes = 1 },
    .{ .op = 0x44, .name = "prevrandao", .pops = 0, .pushes = 1 },
    .{ .op = 0x45, .name = "gaslimit", .pops = 0, .pushes = 1 },
    .{ .op = 0x46, .name = "chainid", .pops = 0, .pushes = 1 },
    .{ .op = 0x47, .name = "selfbalance", .pops = 0, .pushes = 1 },
    .{ .op = 0x48, .name = "basefee", .pops = 0, .pushes = 1 },
    .{ .op = 0x49, .name = "blobhash", .pops = 1, .pushes = 1 },
    .{ .op = 0x4A, .name = "blobbasefee", .pops = 0, .pushes = 1 },
    .{ .op = 0x4B, .name = "slotnum", .pops = 0, .pushes = 1 },
    .{ .op = 0x54, .name = "sload", .pops = 1, .pushes = 1 },
    .{ .op = 0x55, .name = "sstore", .pops = 2, .pushes = 0 },
    .{ .op = 0x5C, .name = "tload", .pops = 1, .pushes = 1 },
    .{ .op = 0x5D, .name = "tstore", .pops = 2, .pushes = 0 },
    .{ .op = 0xA0, .name = "log0", .pops = 2, .pushes = 0 },
    .{ .op = 0xA1, .name = "log1", .pops = 3, .pushes = 0 },
    .{ .op = 0xA2, .name = "log2", .pops = 4, .pushes = 0 },
    .{ .op = 0xA3, .name = "log3", .pops = 5, .pushes = 0 },
    .{ .op = 0xA4, .name = "log4", .pops = 6, .pushes = 0 },
    .{ .op = 0xAA, .name = "approve", .pops = 3, .pushes = 0, .exits = true },
    .{ .op = 0xB0, .name = "txparamload", .pops = 1, .pushes = 1 },
    .{ .op = 0xB1, .name = "txparamsize", .pops = 1, .pushes = 1 },
    .{ .op = 0xB2, .name = "txparamcopy", .pops = 4, .pushes = 0 },
    .{ .op = 0xB3, .name = "framedataload", .pops = 2, .pushes = 1 },
    .{ .op = 0xB4, .name = "framedatacopy", .pops = 4, .pushes = 0 },
    .{ .op = 0xB5, .name = "frameparam", .pops = 2, .pushes = 1 },
    .{ .op = 0xF0, .name = "create", .pops = 3, .pushes = 1 },
    .{ .op = 0xF1, .name = "call", .pops = 7, .pushes = 1 },
    .{ .op = 0xF2, .name = "callcode", .pops = 7, .pushes = 1 },
    .{ .op = 0xF4, .name = "delegatecall", .pops = 6, .pushes = 1 },
    .{ .op = 0xF5, .name = "create2", .pops = 4, .pushes = 1 },
    .{ .op = 0xFA, .name = "staticcall", .pops = 6, .pushes = 1 },
    .{ .op = 0xFF, .name = "selfdestruct", .pops = 1, .pushes = 0, .exits = true },
};

/// The entry of `ops` for `op`, or null when `op` is not a stateful opcode.
pub fn find(comptime op: u8) ?HostOp {
    for (ops) |entry| {
        if (entry.op == op) return entry;
    }
    return null;
}

test "every HostHelpers field belongs to exactly one opcode, in opcode order" {
    const fields = @typeInfo(HostHelpers).@"struct".field_names;
    try std.testing.expectEqual(fields.len, ops.len);
    var previous: u16 = 0;
    inline for (ops, 0..) |entry, index| {
        try std.testing.expectEqualStrings(fields[index], entry.name);
        try std.testing.expect(entry.op > previous);
        previous = entry.op;
        try std.testing.expectEqual(@as(usize, index * @sizeOf(usize)), @as(usize, entry.offset()));
    }
    try std.testing.expect(find(0xFF).?.exits);
    try std.testing.expect(find(0x01) == null);
}
