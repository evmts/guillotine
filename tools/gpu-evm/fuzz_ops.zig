//! EVM opcodes: numbers, names and stack effects. The program generator, the assembler and the
//! shrinker share this table.
const std = @import("std");

/// Every opcode of Osaka. Other byte values are undefined and halt with an invalid opcode.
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
    push2 = 0x61,
    push32 = 0x7f,
    dup1 = 0x80,
    dup2,
    dup3,
    dup4,
    dup5,
    dup6,
    dup7,
    dup8,
    dup9,
    dup10,
    dup11,
    dup12,
    dup13,
    dup14,
    dup15,
    dup16,
    swap1 = 0x90,
    swap2,
    swap3,
    swap4,
    swap5,
    swap6,
    swap7,
    swap8,
    swap9,
    swap10,
    swap11,
    swap12,
    swap13,
    swap14,
    swap15,
    swap16,
    log0 = 0xa0,
    log1,
    log2,
    log3,
    log4,
    create = 0xf0,
    call,
    callcode,
    @"return",
    delegatecall,
    create2,
    staticcall = 0xfa,
    revert = 0xfd,
    invalid = 0xfe,
    selfdestruct = 0xff,
    _,

    /// The opcode with this number.
    pub fn from(value: u8) Op {
        return @fromBackingInt(value);
    }

    /// The number of the opcode.
    pub fn code(self: Op) u8 {
        return @backingInt(self);
    }

    /// DUPn for n in 1..16.
    pub fn dup(n: usize) Op {
        return from(@intCast(0x7f + n));
    }

    /// SWAPn for n in 1..16.
    pub fn swap(n: usize) Op {
        return from(@intCast(0x8f + n));
    }

    /// Bytes of immediate data that follow the opcode.
    pub fn immediate(self: Op) usize {
        const n = self.code();
        return if (n >= 0x60 and n <= 0x7f) n - 0x5f else 0;
    }

    /// True for opcodes that end the frame or move the program counter without falling through.
    pub fn ends(self: Op) bool {
        return switch (self) {
            .stop, .jump, .@"return", .revert, .invalid, .selfdestruct => true,
            else => self.effect() == null,
        };
    }

    /// Items taken from and put on the stack; null for an undefined opcode.
    pub fn effect(self: Op) ?Effect {
        const n = self.code();
        if (n >= 0x5f and n <= 0x7f) return .{ .pops = 0, .pushes = 1 };
        if (n >= 0x80 and n <= 0x8f) return .{ .pops = n - 0x7f, .pushes = n - 0x7e };
        if (n >= 0x90 and n <= 0x9f) return .{ .pops = n - 0x8e, .pushes = n - 0x8e };
        if (n >= 0xa0 and n <= 0xa4) return .{ .pops = n - 0x9e, .pushes = 0 };
        return switch (self) {
            .stop, .jumpdest, .invalid => .{ .pops = 0, .pushes = 0 },
            .address, .origin, .caller, .callvalue, .calldatasize, .codesize, .gasprice => .{ .pops = 0, .pushes = 1 },
            .returndatasize, .coinbase, .timestamp, .number, .prevrandao => .{ .pops = 0, .pushes = 1 },
            .gaslimit, .chainid, .selfbalance, .basefee, .blobbasefee => .{ .pops = 0, .pushes = 1 },
            .pc, .msize, .gas => .{ .pops = 0, .pushes = 1 },
            .iszero, .not, .clz, .balance, .calldataload, .extcodesize => .{ .pops = 1, .pushes = 1 },
            .extcodehash, .blockhash, .blobhash, .mload, .sload, .tload => .{ .pops = 1, .pushes = 1 },
            .add, .mul, .sub, .div, .sdiv, .mod, .smod, .exp, .signextend => .{ .pops = 2, .pushes = 1 },
            .lt, .gt, .slt, .sgt, .eq, .@"and", .@"or", .xor, .byte => .{ .pops = 2, .pushes = 1 },
            .shl, .shr, .sar, .keccak256 => .{ .pops = 2, .pushes = 1 },
            .addmod, .mulmod, .create => .{ .pops = 3, .pushes = 1 },
            .create2 => .{ .pops = 4, .pushes = 1 },
            .delegatecall, .staticcall => .{ .pops = 6, .pushes = 1 },
            .call, .callcode => .{ .pops = 7, .pushes = 1 },
            .pop, .jump, .selfdestruct => .{ .pops = 1, .pushes = 0 },
            .mstore, .mstore8, .sstore, .tstore, .jumpi, .@"return", .revert => .{ .pops = 2, .pushes = 0 },
            .calldatacopy, .codecopy, .returndatacopy, .mcopy => .{ .pops = 3, .pushes = 0 },
            .extcodecopy => .{ .pops = 4, .pushes = 0 },
            else => null,
        };
    }

    /// Writes the mnemonic, or the number of an undefined opcode.
    pub fn format(self: Op, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const n = self.code();
        if (self.immediate() > 0) return w.print("PUSH{d}", .{n - 0x5f});
        const text = std.enums.tagName(Op, self) orelse return w.print("0x{x:0>2}", .{n});
        for (text) |c| try w.writeByte(std.ascii.toUpper(c));
    }
};

/// Stack items an opcode takes and leaves.
pub const Effect = struct { pops: u8, pushes: u8 };

const testing = std.testing;

test "opcode numbers follow the Yellow Paper" {
    try testing.expectEqual(@as(u8, 0x0b), Op.signextend.code());
    try testing.expectEqual(@as(u8, 0x1e), Op.clz.code());
    try testing.expectEqual(@as(u8, 0x3f), Op.extcodehash.code());
    try testing.expectEqual(@as(u8, 0x4a), Op.blobbasefee.code());
    try testing.expectEqual(@as(u8, 0x5e), Op.mcopy.code());
    try testing.expectEqual(@as(u8, 0x5f), Op.push0.code());
    try testing.expectEqual(@as(u8, 0xa4), Op.log4.code());
    try testing.expectEqual(@as(u8, 0xf5), Op.create2.code());
    try testing.expectEqual(Op.dup16, Op.dup(16));
    try testing.expectEqual(Op.swap16, Op.swap(16));
    try testing.expectEqual(@as(usize, 32), Op.push32.immediate());
    try testing.expectEqual(@as(usize, 0), Op.push0.immediate());
}

test "150 opcodes are defined, INVALID included" {
    var count: usize = 0;
    for (0..256) |n| {
        if (Op.from(@intCast(n)).effect() != null) count += 1;
    }
    try testing.expectEqual(@as(usize, 150), count);
}

test "names" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.print("{f} {f} {f} {f}", .{ Op.@"and", Op.from(0x7a), Op.dup(3), Op.from(0x0c) });
    try testing.expectEqualStrings("AND PUSH27 DUP3 0x0c", w.buffered());
}
