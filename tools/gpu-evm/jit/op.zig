//! EVM opcodes as the compiler sees them: stack effects and the gas that never depends on operands.
const std = @import("std");
const types = @import("../types.zig");

/// Opcodes with a name. Other values are undefined and halt.
pub const Op = enum(u8) {
    stop = 0x00,
    add,
    mul,
    sub,
    div,
    sdiv,
    mod,
    smod,
    addmod,
    mulmod,
    exp,
    signextend,
    lt = 0x10,
    gt,
    slt,
    sgt,
    eq,
    iszero,
    @"and",
    @"or",
    xor,
    not,
    byte,
    shl,
    shr,
    sar,
    clz,
    keccak256 = 0x20,
    address = 0x30,
    balance,
    origin,
    caller,
    callvalue,
    calldataload,
    calldatasize,
    calldatacopy,
    codesize,
    codecopy,
    gasprice,
    extcodesize,
    extcodecopy,
    returndatasize,
    returndatacopy,
    extcodehash,
    blockhash = 0x40,
    coinbase,
    timestamp,
    number,
    prevrandao,
    gaslimit,
    chainid,
    selfbalance,
    basefee,
    blobhash,
    blobbasefee,
    pop = 0x50,
    mload,
    mstore,
    mstore8,
    sload,
    sstore,
    jump,
    jumpi,
    pc,
    msize,
    gas,
    jumpdest,
    tload,
    tstore,
    mcopy,
    push0,
    push1 = 0x60,
    push32 = 0x7f,
    dup1 = 0x80,
    dup16 = 0x8f,
    swap1 = 0x90,
    swap16 = 0x9f,
    log0 = 0xa0,
    log1,
    log2,
    log3,
    log4,
    create = 0xf0,
    call,
    callcode,
    ret,
    delegatecall,
    create2,
    staticcall = 0xfa,
    revert = 0xfd,
    invalid,
    selfdestruct,
    _,
};

/// Stack effect and unconditional gas. Access costs of BALANCE, EXTCODE*, SLOAD, SSTORE and the
/// calls depend on the state, so they are not part of `gas`.
pub const Info = struct { in: u8, out: u8, gas: u16 };

/// Null for a byte that is not an opcode in the fork. INVALID counts as undefined.
pub fn info(fork: types.Fork, code: u8) ?Info {
    if (code == @backingInt(Op.clz) and fork != .osaka) return null;
    return table[code];
}

/// Bytes that follow the opcode in the code.
pub fn immediate(code: u8) u32 {
    return if (code >= 0x60 and code <= 0x7f) code - 0x5f else 0;
}

/// True for the calls that suspend the frame.
pub fn calls(op: Op) bool {
    return switch (op) {
        .call, .callcode, .delegatecall, .staticcall => true,
        else => false,
    };
}

const table: [256]?Info = build: {
    var t: [256]?Info = @splat(null);
    for (0x60..0x80) |i| t[i] = .{ .in = 0, .out = 1, .gas = 3 };
    for (0x80..0x90) |i| t[i] = .{ .in = i - 0x7f, .out = i - 0x7e, .gas = 3 };
    for (0x90..0xa0) |i| t[i] = .{ .in = i - 0x8e, .out = i - 0x8e, .gas = 3 };
    for (0xa0..0xa5) |i| t[i] = .{ .in = i - 0x9e, .out = 0, .gas = 375 * (i - 0x9f) };
    for (rows) |row| {
        for (row.ops) |op| t[@backingInt(op)] = .{ .in = row.in, .out = row.out, .gas = row.gas };
    }
    break :build t;
};

const Row = struct { ops: []const Op, in: u8, out: u8, gas: u16 };
const rows = [_]Row{
    .{ .ops = &.{.stop}, .in = 0, .out = 0, .gas = 0 },
    .{ .ops = &.{ .add, .sub, .lt, .gt, .slt, .sgt, .eq }, .in = 2, .out = 1, .gas = 3 },
    .{ .ops = &.{ .@"and", .@"or", .xor, .byte, .shl, .shr, .sar }, .in = 2, .out = 1, .gas = 3 },
    .{ .ops = &.{ .mul, .div, .sdiv, .mod, .smod, .signextend }, .in = 2, .out = 1, .gas = 5 },
    .{ .ops = &.{ .addmod, .mulmod }, .in = 3, .out = 1, .gas = 8 },
    .{ .ops = &.{.exp}, .in = 2, .out = 1, .gas = 10 },
    .{ .ops = &.{ .iszero, .not, .calldataload, .blobhash }, .in = 1, .out = 1, .gas = 3 },
    .{ .ops = &.{.clz}, .in = 1, .out = 1, .gas = 5 },
    .{ .ops = &.{.keccak256}, .in = 2, .out = 1, .gas = 30 },
    .{ .ops = &.{ .address, .origin, .caller, .callvalue, .calldatasize }, .in = 0, .out = 1, .gas = 2 },
    .{ .ops = &.{ .codesize, .gasprice, .returndatasize, .coinbase }, .in = 0, .out = 1, .gas = 2 },
    .{ .ops = &.{ .timestamp, .number, .prevrandao, .gaslimit, .chainid }, .in = 0, .out = 1, .gas = 2 },
    .{ .ops = &.{ .basefee, .blobbasefee, .pc, .msize, .gas, .push0 }, .in = 0, .out = 1, .gas = 2 },
    .{ .ops = &.{.selfbalance}, .in = 0, .out = 1, .gas = 5 },
    .{ .ops = &.{ .balance, .extcodesize, .extcodehash, .sload }, .in = 1, .out = 1, .gas = 0 },
    .{ .ops = &.{ .calldatacopy, .codecopy, .returndatacopy, .mcopy }, .in = 3, .out = 0, .gas = 3 },
    .{ .ops = &.{.extcodecopy}, .in = 4, .out = 0, .gas = 0 },
    .{ .ops = &.{.blockhash}, .in = 1, .out = 1, .gas = 20 },
    .{ .ops = &.{.pop}, .in = 1, .out = 0, .gas = 2 },
    .{ .ops = &.{.mload}, .in = 1, .out = 1, .gas = 3 },
    .{ .ops = &.{ .mstore, .mstore8 }, .in = 2, .out = 0, .gas = 3 },
    .{ .ops = &.{.sstore}, .in = 2, .out = 0, .gas = 0 },
    .{ .ops = &.{.jump}, .in = 1, .out = 0, .gas = 8 },
    .{ .ops = &.{.jumpi}, .in = 2, .out = 0, .gas = 10 },
    .{ .ops = &.{.jumpdest}, .in = 0, .out = 0, .gas = 1 },
    .{ .ops = &.{.tload}, .in = 1, .out = 1, .gas = 100 },
    .{ .ops = &.{.tstore}, .in = 2, .out = 0, .gas = 100 },
    .{ .ops = &.{.create}, .in = 3, .out = 1, .gas = 32000 },
    .{ .ops = &.{.create2}, .in = 4, .out = 1, .gas = 32000 },
    .{ .ops = &.{ .call, .callcode }, .in = 7, .out = 1, .gas = 0 },
    .{ .ops = &.{ .delegatecall, .staticcall }, .in = 6, .out = 1, .gas = 0 },
    .{ .ops = &.{ .ret, .revert }, .in = 2, .out = 0, .gas = 0 },
    .{ .ops = &.{.selfdestruct}, .in = 1, .out = 0, .gas = 5000 },
};

test "the opcodes after a gap have the right numbers" {
    const Pair = struct { op: Op, byte: u8 };
    for ([_]Pair{
        .{ .op = .clz, .byte = 0x1e },          .{ .op = .keccak256, .byte = 0x20 },   .{ .op = .extcodehash, .byte = 0x3f },
        .{ .op = .blobbasefee, .byte = 0x4a },  .{ .op = .mcopy, .byte = 0x5e },       .{ .op = .push0, .byte = 0x5f },
        .{ .op = .log4, .byte = 0xa4 },         .{ .op = .ret, .byte = 0xf3 },         .{ .op = .delegatecall, .byte = 0xf4 },
        .{ .op = .create2, .byte = 0xf5 },      .{ .op = .staticcall, .byte = 0xfa },  .{ .op = .revert, .byte = 0xfd },
        .{ .op = .selfdestruct, .byte = 0xff }, .{ .op = .selfbalance, .byte = 0x47 }, .{ .op = .returndatacopy, .byte = 0x3e },
    }) |pair| try std.testing.expectEqual(pair.byte, @backingInt(pair.op));
}

test "stack effects and gas of representative opcodes" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Info{ .in = 0, .out = 1, .gas = 3 }, info(.osaka, 0x7f).?);
    try expectEqual(Info{ .in = 1, .out = 2, .gas = 3 }, info(.osaka, 0x80).?);
    try expectEqual(Info{ .in = 16, .out = 17, .gas = 3 }, info(.osaka, 0x8f).?);
    try expectEqual(Info{ .in = 17, .out = 17, .gas = 3 }, info(.osaka, 0x9f).?);
    try expectEqual(Info{ .in = 6, .out = 0, .gas = 1875 }, info(.osaka, 0xa4).?);
    try expectEqual(@as(?Info, null), info(.prague, 0x1e));
    try expectEqual(@as(u16, 5), info(.osaka, 0x1e).?.gas);
    try expectEqual(@as(?Info, null), info(.osaka, 0xfe));
    try expectEqual(@as(?Info, null), info(.osaka, 0x0c));
    try expectEqual(@as(u32, 32), immediate(0x7f));
    try expectEqual(@as(u32, 0), immediate(0x5f));
}
