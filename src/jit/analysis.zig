//! Bytecode analysis for the JIT: opcode shapes, on-demand instruction
//! decoding, and the split of live code into basic blocks.
//!
//! Nothing here stores decoded instructions. A block is a byte range of
//! consecutive live instructions, and the code generator decodes each
//! instruction (and reads each PUSH immediate) from the bytecode when it
//! emits it. The only analysis allocation is the block list.

const std = @import("std");
const root = @import("root.zig");
const options_mod = @import("options.zig");
const host_trampolines = @import("host_trampolines.zig");

const Options = options_mod.Options;

pub const max_code_size = 24576;

pub const Kind = enum(u8) {
    stop,
    add,
    mul,
    sub,
    lt,
    gt,
    slt,
    sgt,
    eq,
    iszero,
    and_,
    or_,
    xor,
    not,
    binary_helper,
    ternary_helper,
    unary_helper,
    exp,
    keccak,
    calldataload,
    calldatasize,
    pop,
    mload,
    mstore,
    mstore8,
    mcopy,
    jump,
    jumpi,
    pc,
    msize,
    gas,
    jumpdest,
    push,
    dup,
    swap,
    ret,
    revert,
    /// A 160-bit frame constant read from the context: ADDRESS, CALLER.
    env_address,
    /// A 256-bit frame constant read from the context: CALLVALUE.
    env_word,
    /// CODESIZE: the length of the code being compiled.
    codesize,
    /// A stateful opcode that calls its host trampoline and continues.
    host,
    /// A stateful opcode whose success ends the frame (SELFDESTRUCT).
    host_exit,
    /// An undefined opcode, or one the options disable: an exceptional halt.
    invalid,
    /// An opcode this compiler cannot lower; live use makes code ineligible.
    unsupported,

    pub fn terminates(self: Kind) bool {
        return switch (self) {
            .stop, .jump, .ret, .revert, .invalid, .host_exit => true,
            else => false,
        };
    }

    /// Ends a gas segment: the gas register must be exact at this opcode.
    pub fn endsSegment(self: Kind) bool {
        return switch (self) {
            .gas, .exp, .keccak, .mload, .mstore, .mstore8, .mcopy, .ret, .revert, .host, .host_exit => true,
            else => false,
        };
    }
};

pub const Shape = struct {
    kind: Kind,
    pops: u8,
    pushes: u8,
    gas: u8,
    /// Byte offset of the helper in `RuntimeHelpers`, for helper kinds.
    helper: u16 = 0,
};

const invalid_shape = Shape{ .kind = .invalid, .pops = 0, .pushes = 0, .gas = 0 };
const unsupported_shape = Shape{ .kind = .unsupported, .pops = 0, .pushes = 0, .gas = 0 };

fn helperOffset(comptime name: []const u8) u16 {
    return @offsetOf(root.RuntimeHelpers, name);
}

fn helperShape(kind: Kind, pops: u8, pushes: u8, gas: u8, comptime name: []const u8) Shape {
    return .{ .kind = kind, .pops = pops, .pushes = pushes, .gas = gas, .helper = helperOffset(name) };
}

/// The shape of a stateful opcode. Its gas is 0: the trampoline charges the
/// static cost with the dynamic one, at the exact gas the opcode starts with.
fn hostShape(comptime entry: host_trampolines.HostOp) Shape {
    return .{
        .kind = if (entry.exits) .host_exit else .host,
        .pops = entry.pops,
        .pushes = entry.pushes,
        .gas = 0,
        .helper = @offsetOf(root.RuntimeHelpers, "host") + entry.offset(),
    };
}

/// A frame constant that stateful code reads from `JitContext.<field>`.
fn envShape(kind: Kind, comptime field: []const u8) Shape {
    return .{ .kind = kind, .pops = 0, .pushes = 1, .gas = 2, .helper = @offsetOf(root.JitContext, field) };
}

/// The shape of `op` with every fork-gated opcode enabled.
fn shapeOf(comptime op: u8) Shape {
    // Frame constants are inline; their trampolines stay available to hosts
    // that drive the helpers table directly.
    switch (op) {
        0x30 => return envShape(.env_address, "address"),
        0x33 => return envShape(.env_address, "caller"),
        0x34 => return envShape(.env_word, "callvalue"),
        0x38 => return .{ .kind = .codesize, .pops = 0, .pushes = 1, .gas = 2 },
        else => {},
    }
    if (host_trampolines.find(op)) |entry| return hostShape(entry);
    return switch (op) {
        0x00 => .{ .kind = .stop, .pops = 0, .pushes = 0, .gas = 0 },
        0x01 => .{ .kind = .add, .pops = 2, .pushes = 1, .gas = 3 },
        0x02 => .{ .kind = .mul, .pops = 2, .pushes = 1, .gas = 5 },
        0x03 => .{ .kind = .sub, .pops = 2, .pushes = 1, .gas = 3 },
        0x04 => helperShape(.binary_helper, 2, 1, 5, "div"),
        0x05 => helperShape(.binary_helper, 2, 1, 5, "sdiv"),
        0x06 => helperShape(.binary_helper, 2, 1, 5, "mod"),
        0x07 => helperShape(.binary_helper, 2, 1, 5, "smod"),
        0x08 => helperShape(.ternary_helper, 3, 1, 8, "addmod"),
        0x09 => helperShape(.ternary_helper, 3, 1, 8, "mulmod"),
        0x0A => helperShape(.exp, 2, 1, 10, "exp"),
        0x0B => helperShape(.binary_helper, 2, 1, 5, "signextend"),
        0x10 => .{ .kind = .lt, .pops = 2, .pushes = 1, .gas = 3 },
        0x11 => .{ .kind = .gt, .pops = 2, .pushes = 1, .gas = 3 },
        0x12 => .{ .kind = .slt, .pops = 2, .pushes = 1, .gas = 3 },
        0x13 => .{ .kind = .sgt, .pops = 2, .pushes = 1, .gas = 3 },
        0x14 => .{ .kind = .eq, .pops = 2, .pushes = 1, .gas = 3 },
        0x15 => .{ .kind = .iszero, .pops = 1, .pushes = 1, .gas = 3 },
        0x16 => .{ .kind = .and_, .pops = 2, .pushes = 1, .gas = 3 },
        0x17 => .{ .kind = .or_, .pops = 2, .pushes = 1, .gas = 3 },
        0x18 => .{ .kind = .xor, .pops = 2, .pushes = 1, .gas = 3 },
        0x19 => .{ .kind = .not, .pops = 1, .pushes = 1, .gas = 3 },
        0x1A => helperShape(.binary_helper, 2, 1, 3, "byte"),
        0x1B => helperShape(.binary_helper, 2, 1, 3, "shl"),
        0x1C => helperShape(.binary_helper, 2, 1, 3, "shr"),
        0x1D => helperShape(.binary_helper, 2, 1, 3, "sar"),
        0x1E => helperShape(.unary_helper, 1, 1, 5, "clz"),
        0x20 => helperShape(.keccak, 2, 1, 30, "keccak256"),
        0x35 => helperShape(.calldataload, 1, 1, 3, "calldataload"),
        0x36 => .{ .kind = .calldatasize, .pops = 0, .pushes = 1, .gas = 2 },
        0x50 => .{ .kind = .pop, .pops = 1, .pushes = 0, .gas = 2 },
        0x51 => helperShape(.mload, 1, 1, 3, "mload"),
        0x52 => helperShape(.mstore, 2, 0, 3, "mstore"),
        0x53 => helperShape(.mstore8, 2, 0, 3, "mstore8"),
        0x56 => .{ .kind = .jump, .pops = 1, .pushes = 0, .gas = 8 },
        0x57 => .{ .kind = .jumpi, .pops = 2, .pushes = 0, .gas = 10 },
        0x58 => .{ .kind = .pc, .pops = 0, .pushes = 1, .gas = 2 },
        0x59 => .{ .kind = .msize, .pops = 0, .pushes = 1, .gas = 2 },
        0x5A => .{ .kind = .gas, .pops = 0, .pushes = 1, .gas = 2 },
        0x5B => .{ .kind = .jumpdest, .pops = 0, .pushes = 0, .gas = 1 },
        0x5E => helperShape(.mcopy, 3, 0, 3, "mcopy"),
        0x5F => .{ .kind = .push, .pops = 0, .pushes = 1, .gas = 2 },
        0x60...0x7F => .{ .kind = .push, .pops = 0, .pushes = 1, .gas = 3 },
        0x80...0x8F => .{ .kind = .dup, .pops = op - 0x7F, .pushes = op - 0x7F + 1, .gas = 3 },
        0x90...0x9F => .{ .kind = .swap, .pops = op - 0x8F + 1, .pushes = op - 0x8F + 1, .gas = 3 },
        0xF3 => .{ .kind = .ret, .pops = 2, .pushes = 0, .gas = 0 },
        0xFD => .{ .kind = .revert, .pops = 2, .pushes = 0, .gas = 0 },
        0xFE => invalid_shape,
        else => unsupported_shape,
    };
}

const shapes: [256]Shape = blk: {
    @setEvalBranchQuota(20_000);
    var table: [256]Shape = undefined;
    for (&table, 0..) |*entry, op| entry.* = shapeOf(@intCast(op));
    break :blk table;
};

/// Opcode byte to `Kind` under one set of options.
pub const KindTable = [256]Kind;

pub fn kindTable(options: Options) KindTable {
    var table: KindTable = undefined;
    for (&table, shapes) |*kind, shape| kind.* = shape.kind;
    const gated = [_]struct { first: u8, last: u8, enabled: bool }{
        .{ .first = 0x1B, .last = 0x1D, .enabled = options.shifts },
        .{ .first = 0x1E, .last = 0x1E, .enabled = options.clz },
        .{ .first = 0x5E, .last = 0x5E, .enabled = options.mcopy },
        .{ .first = 0x5F, .last = 0x5F, .enabled = options.push0 },
        .{ .first = 0xFD, .last = 0xFD, .enabled = options.revert },
    };
    for (gated) |gate| {
        if (gate.enabled) continue;
        for (table[gate.first .. @as(usize, gate.last) + 1]) |*kind| kind.* = .invalid;
    }
    for (&table) |*kind| switch (kind.*) {
        .unsupported => if (options.stateful) {
            kind.* = .invalid;
        },
        .host, .host_exit, .env_address, .env_word, .codesize => if (!options.stateful) {
            kind.* = .unsupported;
        },
        else => {},
    };
    if (!options.keccak256) table[0x20] = .unsupported;
    return table;
}

/// Number of immediate bytes that follow `op`.
pub fn pushLen(op: u8) u8 {
    return if (op >= 0x60 and op <= 0x7F) op - 0x5F else 0;
}

/// One decoded instruction. Never stored in bulk: the analysis and the code
/// generator decode from the bytecode as they walk it.
pub const Instr = extern struct {
    pc: u16,
    op: u8,
    kind: Kind,

    pub fn decode(code: []const u8, kinds: *const KindTable, pc: u32) Instr {
        const op = code[pc];
        return .{ .pc = @intCast(pc), .op = op, .kind = kinds[op] };
    }

    pub fn shape(self: Instr) Shape {
        return if (self.kind == .invalid) invalid_shape else shapes[self.op];
    }

    /// The pc of the following instruction; may exceed the code length
    /// after a truncated PUSH.
    pub fn next(self: Instr) u32 {
        return @as(u32, self.pc) + 1 + pushLen(self.op);
    }

    /// The PUSH immediate, zero-padded on the right when the code ends early.
    pub fn immediate(self: Instr, code: []const u8) u256 {
        const len: usize = pushLen(self.op);
        const first = @min(@as(usize, self.pc) + 1, code.len);
        const present = @min(len, code.len - first);
        if (len <= 8 and present == len) {
            // The common case: a short immediate that is all there.
            var value: u64 = 0;
            for (code[first..][0..len]) |byte| value = (value << 8) | byte;
            return value;
        }
        // Right-align the immediate in a 32-byte big-endian word; bytes past
        // the end of the code stay zero.
        var word: [32]u8 = @splat(0);
        @memcpy(word[32 - len ..][0..present], code[first..][0..present]);
        return std.mem.readInt(u256, &word, .big);
    }
};

comptime {
    if (@sizeOf(Instr) != 4) @compileError("Instr must stay a 4-byte record");
    if (max_code_size > std.math.maxInt(u16)) @compileError("Instr.pc and Block fields are 16-bit");
    if (@sizeOf(Block) != 12) @compileError("Block must stay a 12-byte record");
}

/// A run of consecutive live instructions with one entry at `start_pc`.
pub const Block = extern struct {
    start_pc: u16,
    /// Exclusive, clamped to the code length.
    end_pc: u16,
    /// Number of instructions.
    count: u16,
    /// Stack items the block needs on entry, capped at `stack_capacity + 1`.
    min_stack: u16,
    /// Peak stack growth over the entry height, capped likewise.
    max_growth: u16,
    is_dest: bool,
    /// Control may continue to the instruction after the block.
    falls_through: bool,
};

pub const Analysis = struct {
    /// Sorted by `start_pc`.
    blocks: std.ArrayList(Block) = .empty,
    uses_keccak: bool = false,
    /// One past the last JUMPDEST pc, or 0 when there is no JUMPDEST.
    table_len: u32 = 0,

    pub fn deinit(self: *Analysis, allocator: std.mem.Allocator) void {
        self.blocks.deinit(allocator);
    }

    /// Index of the block that starts at the JUMPDEST at `target`.
    pub fn destBlock(self: *const Analysis, target: u256) ?u32 {
        if (target >= self.table_len) return null;
        const pc: u16 = @intCast(target);
        var low: usize = 0;
        var high: usize = self.blocks.items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const block = self.blocks.items[mid];
            if (block.start_pc == pc) return if (block.is_dest) @intCast(mid) else null;
            if (block.start_pc < pc) low = mid + 1 else high = mid;
        }
        return null;
    }
};

/// A block under construction.
const Open = struct {
    start_pc: u16,
    is_dest: bool,
    count: u16 = 0,
    height: i32 = 0,
    lowest: i32 = 0,
    highest: i32 = 0,

    fn add(self: *Open, shape: Shape) void {
        self.count += 1;
        self.height -= shape.pops;
        self.lowest = @min(self.lowest, self.height);
        self.height += shape.pushes;
        self.highest = @max(self.highest, self.height);
    }

    fn close(self: Open, end_pc: usize, falls_through: bool) Block {
        const cap = root.stack_capacity + 1;
        return .{
            .start_pc = self.start_pc,
            .end_pc = @intCast(end_pc),
            .count = self.count,
            .min_stack = @intCast(@min(-self.lowest, cap)),
            .max_growth = @intCast(@min(self.highest, cap)),
            .is_dest = self.is_dest,
            .falls_through = falls_through,
        };
    }
};

/// Splits `code` (at most `max_code_size` bytes) into blocks. Returns false
/// when live code contains an unsupported opcode.
pub fn analyze(
    allocator: std.mem.Allocator,
    code: []const u8,
    kinds: *const KindTable,
    out: *Analysis,
) error{OutOfMemory}!bool {
    var live = true;
    var open: ?Open = null;
    var pc: usize = 0;
    while (pc < code.len) {
        const instr = Instr.decode(code, kinds, @intCast(pc));
        pc = instr.next();
        const end_pc = @min(pc, code.len);

        if (instr.kind == .jumpdest) {
            if (open) |block| try out.blocks.append(allocator, block.close(instr.pc, true));
            open = null;
            live = true;
            out.table_len = @as(u32, instr.pc) + 1;
        }
        if (!live) continue;
        if (instr.kind == .unsupported) return false;
        if (instr.kind == .keccak) out.uses_keccak = true;
        var block = open orelse Open{ .start_pc = instr.pc, .is_dest = instr.kind == .jumpdest };
        block.add(instr.shape());
        if (instr.kind.terminates()) {
            try out.blocks.append(allocator, block.close(end_pc, false));
            open = null;
            live = false;
            continue;
        }
        if (instr.kind == .jumpi) {
            try out.blocks.append(allocator, block.close(end_pc, true));
            open = null;
            continue;
        }
        open = block;
    }
    if (open) |block| try out.blocks.append(allocator, block.close(code.len, true));
    return true;
}

test "analysis splits blocks and drops dead code" {
    const allocator = std.testing.allocator;
    // PUSH1 4 JUMP INVALID(dead SLOAD) JUMPDEST STOP
    const code = [_]u8{ 0x60, 0x04, 0x56, 0x54, 0x5B, 0x00 };
    const kinds = kindTable(.{});
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    try std.testing.expectEqual(@as(usize, 2), an.blocks.items.len);
    try std.testing.expectEqual(@as(?u32, 1), an.destBlock(4));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(0));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(3));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(5));
    try std.testing.expectEqual(@as(?u32, null), an.destBlock(std.math.maxInt(u256)));
    try std.testing.expectEqual(@as(u32, 5), an.table_len);
    try std.testing.expectEqual(@as(u16, 1), an.blocks.items[0].max_growth);
    try std.testing.expectEqual(Block{
        .start_pc = 0,
        .end_pc = 3,
        .count = 2,
        .min_stack = 0,
        .max_growth = 1,
        .is_dest = false,
        .falls_through = false,
    }, an.blocks.items[0]);
}

test "analysis rejects live unsupported opcodes" {
    const allocator = std.testing.allocator;
    const code = [_]u8{ 0x60, 0x00, 0x54, 0x00 }; // PUSH1 0 SLOAD STOP
    const kinds = kindTable(.{});
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(!try analyze(allocator, &code, &kinds, &an));
}

test "analysis stack bounds" {
    const allocator = std.testing.allocator;
    // DUP2 ADD POP PUSH1 1 PUSH1 2 STOP: needs 2, peaks +1
    const code = [_]u8{ 0x81, 0x01, 0x50, 0x60, 0x01, 0x60, 0x02, 0x00 };
    const kinds = kindTable(.{});
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    try std.testing.expectEqual(@as(u16, 2), an.blocks.items[0].min_stack);
    try std.testing.expectEqual(@as(u16, 1), an.blocks.items[0].max_growth);
}

test "analysis caps stack bounds that can never be met" {
    const allocator = std.testing.allocator;
    const code = try allocator.alloc(u8, max_code_size);
    defer allocator.free(code);
    const kinds = kindTable(.{});
    for ([_]u8{ 0x50, 0x5F }) |op| {
        @memset(code, op);
        var an: Analysis = .{};
        defer an.deinit(allocator);
        try std.testing.expect(try analyze(allocator, code, &kinds, &an));
        const block = an.blocks.items[0];
        try std.testing.expectEqual(@as(u16, max_code_size), block.count);
        const capped: u16 = root.stack_capacity + 1;
        try std.testing.expectEqual(if (op == 0x50) capped else 0, block.min_stack);
        try std.testing.expectEqual(if (op == 0x5F) capped else 0, block.max_growth);
    }
}

test "a truncated PUSH ends its block at the code length and pads its immediate" {
    const allocator = std.testing.allocator;
    const code = [_]u8{ 0x5B, 0x7F, 0xAB, 0xCD };
    const kinds = kindTable(.{});
    var an: Analysis = .{};
    defer an.deinit(allocator);
    try std.testing.expect(try analyze(allocator, &code, &kinds, &an));
    try std.testing.expectEqual(@as(u16, 4), an.blocks.items[0].end_pc);
    try std.testing.expect(an.blocks.items[0].falls_through);
    const push = Instr.decode(&code, &kinds, 1);
    try std.testing.expectEqual(@as(u32, 34), push.next());
    try std.testing.expectEqual(@as(u256, 0xABCD) << 240, push.immediate(&code));
}

test "options turn fork-gated opcodes into invalid and KECCAK256 into unsupported" {
    const all = kindTable(.{ .clz = true });
    const none = kindTable(.{ .push0 = false, .mcopy = false, .shifts = false, .revert = false, .keccak256 = false });
    for ([_]u8{ 0x1B, 0x1C, 0x1D, 0x1E, 0x5E, 0x5F, 0xFD }) |op| {
        try std.testing.expect(all[op] != .invalid and all[op] != .unsupported);
        try std.testing.expectEqual(Kind.invalid, none[op]);
        const disabled = Instr{ .pc = 0, .op = op, .kind = none[op] };
        try std.testing.expectEqual(@as(u8, 0), disabled.shape().gas);
        try std.testing.expectEqual(@as(u8, 0), disabled.shape().pops);
    }
    try std.testing.expectEqual(Kind.keccak, all[0x20]);
    try std.testing.expectEqual(Kind.unsupported, none[0x20]);
    try std.testing.expectEqual(Kind.unsupported, all[0x54]);
    try std.testing.expectEqual(Kind.invalid, all[0xFE]);
}
