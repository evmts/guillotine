//! Opcodes that do not end a block, as nodes.
const std = @import("std");
const ir = @import("ir.zig");
const fold = @import("fold.zig");
const opcode = @import("op.zig");
const memory = @import("memory.zig");
const storage = @import("storage.zig");
const ranges = @import("range.zig");
const Code = @import("code.zig").Code;
const Status = @import("../types.zig").Status;
const Machine = @import("machine.zig").Machine;

const Id = ir.Id;
const no = ir.no;
const Op = opcode.Op;
const Range = ranges.Range;

/// Runs one opcode whose operands are on the stack. False: the block ended with an exit node.
pub fn run(m: *Machine, code: *const Code, op: Op, byte: u8, pc: u32, gas: u32) !bool {
    if (byte >= 0x5f and byte < 0xa0) if (try place(m, code, byte, pc)) {
        m.gas += gas;
        return true;
    };
    switch (op) {
        .log0, .log1, .log2, .log3, .log4 => {
            try log(m, byte - 0xa0, gas);
            return true;
        },
        .extcodecopy, .blobhash => {
            try leave(m, byte);
            return false;
        },
        else => m.gas += gas,
    }
    switch (byte) {
        0x01...0x1e => try compute(m, op),
        0x20 => {
            const off = m.pop();
            try m.push(try memory.keccak(m, off, m.pop()));
        },
        0x30...0x4a => try environment(m, code, op),
        else => try access(m, code, op, pc),
    }
    return true;
}

/// PUSH, DUP and SWAP.
fn place(m: *Machine, code: *const Code, byte: u8, pc: u32) !bool {
    const items = m.s.stack.items;
    switch (byte) {
        0x5f...0x7f => try m.push(try m.int(code.push(pc))),
        0x80...0x8f => try m.push(items[items.len - (byte - 0x7f)]),
        0x90...0x9f => std.mem.swap(Id, &items[items.len - 1], &items[items.len - 1 - (byte - 0x8f)]),
        else => return false,
    }
    return true;
}

fn compute(m: *Machine, op: Op) !void {
    const in = opcode.info(.osaka, @backingInt(op)).?.in;
    var args: [3]Id = @splat(no);
    for (args[0..in]) |*arg| arg.* = m.pop();
    if (op == .exp) {
        if (m.v.constant(args[1])) |k| {
            m.gas += 50 * ((@import("eval.zig").bits(k) + 7) / 8);
        } else {
            try m.settle();
            _ = try m.effect(.{ .tag = .charge_exponent, .block = 0, .a = args[1] });
        }
    }
    try m.push(try fold.make(m.v, op, args[0], args[1], args[2]));
}

fn environment(m: *Machine, code: *const Code, op: Op) !void {
    const v = m.v;
    const id = switch (op) {
        .address => try m.leaf(.address, 0, .below(160)),
        .origin => try m.leaf(.origin, 0, .below(160)),
        .caller => try m.leaf(.caller, 0, .below(160)),
        .callvalue => try m.leaf(.callvalue, 0, .{}),
        .calldatasize => try m.leaf(.calldatasize, 0, .below(31)),
        .codesize => try m.int(code.bytes.len),
        .gasprice => try m.leaf(.gasprice, 0, .below(128)),
        .returndatasize => try m.leaf(.returndatasize, 0, .below(31)),
        .coinbase => try m.leaf(.coinbase, 0, .below(160)),
        .timestamp => try m.leaf(.timestamp, 0, .below(64)),
        .number => try m.leaf(.number, 0, .below(64)),
        .prevrandao => try m.leaf(.prevrandao, 0, .{}),
        .gaslimit => try m.leaf(.gaslimit, 0, .below(64)),
        .chainid => try m.leaf(.chainid, 0, .below(64)),
        .basefee => try m.leaf(.basefee, 0, .below(128)),
        .blobbasefee => try m.leaf(.blobbasefee, 0, .below(128)),
        .selfbalance => try m.effect(.{ .tag = .selfbalance, .block = 0 }),

        .blockhash => try v.share(.{ .tag = .blockhash, .block = 0, .a = m.pop() }, &.{}),
        .calldataload => try memory.calldata(m, m.pop()),
        .calldatacopy => return copy(m, code, .calldata),
        .codecopy => return copy(m, code, .code),
        .returndatacopy => return copy(m, code, .returndata),
        else => try account(m, op),
    };
    try m.push(id);
}

/// Reads another account. The node pays for a cold or a warm access.
fn account(m: *Machine, op: Op) !Id {
    const tag: ir.Tag = switch (op) {
        .balance => .balance,
        .extcodesize => .codesize,
        else => .codehash,
    };
    const range: Range = if (tag == .codesize) .below(24) else .{};
    return m.effect(.{ .tag = tag, .block = 0, .a = m.pop(), .range = range });
}

fn copy(m: *Machine, code: *const Code, source: memory.Source) !void {
    const dst = m.pop();
    const src = m.pop();
    const len = m.pop();
    if (source == .returndata) {
        try m.settle();
        _ = try m.effect(.{ .tag = .inside_returndata, .block = 0, .a = src, .b = len });
        try m.v.learn(src, .below(31));
        try m.v.learn(len, .below(31));
    }
    try memory.copy(m, source, code, dst, src, len);
}

fn access(m: *Machine, code: *const Code, op: Op, pc: u32) !void {
    switch (op) {
        .pop => _ = m.pop(),
        .mload => try m.push(try memory.load(m, m.pop())),
        .mstore, .mstore8 => {
            const off = m.pop();
            try memory.mstore(m, off, m.pop(), if (op == .mstore) 32 else 1);
        },
        .mcopy => try copy(m, code, .memory),
        .sload => try m.push(try storage.sload(m, m.pop())),
        .sstore => {
            const key = m.pop();
            try storage.sstore(m, key, m.pop());
        },
        .tload => try m.push(try m.effect(.{ .tag = .tload, .block = 0, .a = m.pop() })),
        .tstore => {
            try storage.writable(m);
            const key = m.pop();
            _ = try m.effect(.{ .tag = .tstore, .block = 0, .a = key, .b = m.pop() });
        },
        .pc => try m.push(try m.int(pc)),
        .msize => try m.push(try m.make(.shl, try m.int(5), m.s.words)),
        .gas => {
            try m.settle();
            try m.push(try m.effect(.{ .tag = .gas, .block = 0, .range = .below(30) }));
        },
        .jumpdest => {},
        else => return error.UnexpectedOpcode,
    }
}

/// Longest event data that is passed as values.
const log_limit = 256;

fn log(m: *Machine, topics: u32, gas: u32) !void {
    const off = m.pop();
    const len = m.pop();
    var list: [4 + log_limit / 32]Id = undefined;
    for (list[0..topics]) |*topic| topic.* = m.pop();
    try storage.writable(m);
    m.gas += gas;
    if (memory.small(m, len)) |n| {
        m.gas += 8 * n;
        const at = memory.small(m, off) orelse if (n == 0) 0 else memory.top + 1;
        if (n <= log_limit and at <= memory.top) {
            if (n > 0) try memory.touch(m, at + n);
            if (try memory.message(m, at, n)) |data| {
                @memcpy(list[topics..][0..data.len], data);
                const node: ir.Node = .{ .tag = .log, .block = 0, .a = try m.int(n), .imm = topics };
                _ = try m.v.append(node, list[0 .. topics + data.len]);
                return;
            }
        }
    } else {
        try m.settle();
        _ = try m.effect(.{ .tag = .charge_bytes, .block = 0, .a = len, .imm = 8 });
    }
    try memory.sync(m, off, len);
    _ = try m.v.append(.{ .tag = .log_memory, .block = 0, .a = off, .b = len, .imm = topics }, list[0..topics]);
}

/// Leaves the compiled subset in front of an opcode.
pub fn leave(m: *Machine, reason: u32) !void {
    try m.settle();
    _ = try m.effect(.{ .tag = .cold, .block = 0, .imm = reason });
}

pub fn halt(m: *Machine, status: Status) !void {
    try m.settle();
    _ = try m.effect(.{ .tag = .halt, .block = 0, .imm = @backingInt(status) });
}

/// RETURN and REVERT.
pub fn finish(m: *Machine, status: Status, off: Id, len: Id) !void {
    const imm = @backingInt(status);
    if (memory.small(m, len)) |n| {
        const at = memory.small(m, off) orelse if (n == 0) 0 else memory.top + 1;
        if (n <= 128 and at <= memory.top) {
            if (n > 0) try memory.touch(m, at + n);
            if (try memory.message(m, at, n)) |data| {
                try m.settle();
                const node: ir.Node = .{ .tag = .finish, .block = 0, .a = try m.int(n), .imm = imm };
                _ = try m.v.append(node, data);
                return;
            }
        }
    }
    try memory.sync(m, off, len);
    try m.settle();
    _ = try m.effect(.{ .tag = .finish_memory, .block = 0, .a = off, .b = len, .imm = imm });
}
