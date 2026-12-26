//! Generates programs with valid stack shapes, bounded loops and operands at the edges of the EVM.
//!
//! Every program draws its own weights for the statement kinds, so some programs are almost only
//! arithmetic and others almost only calls. The end of a program shows its stack, the remaining
//! gas and the memory size in the output or in a log, so a wrong intermediate value is visible.
const std = @import("std");
const types = @import("types.zig");
const ops = @import("fuzz_ops.zig");
const assembler = @import("fuzz_asm.zig");
const words = @import("fuzz_words.zig");
const flow = @import("fuzz_flow.zig");

const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Label = assembler.Label;
const Op = ops.Op;
const chance = words.chance;
const pick = words.pick;

/// What a program refers to.
pub const World = struct {
    fork: types.Fork = .osaka,
    /// Contracts that the program calls.
    targets: []const types.Address,
    /// Accounts that it looks at and pays. Some do not exist.
    others: []const types.Address,
    keys: []const u256,
    /// Init codes for CREATE and CREATE2.
    inits: []const []const u8 = &.{},
};

const Kind = enum {
    arith,
    shuffle,
    environment,
    account,
    memory,
    copy,
    hash,
    calldata,
    storage,
    transient,
    log,
    branch,
    loop,
    function,
    jump,
    call,
    returned,
    create,
    deep,
    leave,
};
const kinds = std.enums.values(Kind).len;
const base_weights = std.enums.directEnumArray(Kind, u16, 0, .{
    .arith = 60,
    .shuffle = 20,
    .environment = 16,
    .account = 6,
    .memory = 30,
    .copy = 12,
    .hash = 8,
    .calldata = 12,
    .storage = 24,
    .transient = 6,
    .log = 8,
    .branch = 14,
    .loop = 8,
    .function = 6,
    .jump = 6,
    .call = 14,
    .returned = 6,
    .create = 3,
    .deep = 1,
    .leave = 5,
});

/// Opcodes with two operands and one result.
pub const binary = [_]Op{
    .add,    .mul,   .sub, .div,  .sdiv, .mod, .smod, .exp, .signextend, .lt, .gt, .slt, .sgt, .eq,
    .@"and", .@"or", .xor, .byte, .shl,  .shr, .sar,
};
const arithmetic = binary ++ binary ++ [_]Op{ .iszero, .not, .addmod, .mulmod, .addmod, .mulmod, .clz };
const environment = [_]Op{
    .address,     .origin, .caller,         .callvalue, .calldatasize, .codesize,    .gasprice,
    .timestamp,   .number, .prevrandao,     .gaslimit,  .chainid,      .selfbalance, .basefee,
    .blobbasefee, .pc,     .returndatasize, .msize,     .gas,          .coinbase,
};

/// Generates a program of about `size` statements.
pub fn generate(arena: Allocator, r: std.Random, world: *const World, size: u32) Error![]const assembler.Inst {
    var g: Gen = .{ .r = r, .b = .{ .arena = arena }, .world = world, .left = size * 3, .weights = base_weights };
    for (&g.weights) |*weight| weight.* *= pick(r, u16, &.{ 0, 1, 1, 1, 2, 5 });
    g.weights[@backingInt(Kind.arith)] += 4;
    try g.block(size);
    try flow.finish(&g);
    return g.b.insts.items;
}

/// The state of the generator. fuzz_flow.zig holds the statements that change the control flow.
pub const Gen = struct {
    r: std.Random,
    b: assembler.Builder,
    world: *const World,
    weights: [kinds]u16,
    /// Items on the stack, as long as the code is reachable.
    depth: usize = 0,
    /// Items below this depth belong to an enclosing block. They are read, never removed.
    floor: usize = 0,
    nesting: u8 = 0,
    /// Statements that may still be generated, blocks included.
    left: u32,
    functions: [3]?Label = @splat(null),
    blobs: std.ArrayList(Blob) = .empty,

    const Blob = struct { label: Label, bytes: []const u8 };

    pub fn less(g: *Gen, n: u32) u32 {
        return g.r.uintLessThan(u32, n);
    }

    pub fn push(g: *Gen, value: u256) Error!void {
        try g.b.pushWide(value, if (chance(g.r, 12)) g.r.uintAtMost(u8, 32) else 0);
        g.depth += 1;
    }

    pub fn op(g: *Gen, item: Op) Error!void {
        const effect = item.effect() orelse ops.Effect{ .pops = 0, .pushes = 0 };
        g.depth = (g.depth -| effect.pops) + effect.pushes;
        try g.b.op(item);
    }

    pub fn target(g: *Gen, label: Label) Error!void {
        try g.b.target(label);
        g.depth += 1;
    }

    pub fn jumpi(g: *Gen, label: Label) Error!void {
        try g.target(label);
        try g.op(.jumpi);
    }

    pub fn dup(g: *Gen) Error!void {
        try g.op(.dup(1 + g.less(@intCast(@min(g.depth, 16)))));
    }

    fn block(g: *Gen, count: u32) Error!void {
        for (0..count) |_| {
            if (g.left == 0) return;
            g.left -= 1;
            try g.statement();
            while (g.depth > g.floor + 40) try g.op(.pop);
        }
    }

    /// A block that leaves the stack as deep as it was.
    pub fn nested(g: *Gen, count: u32) Error!void {
        const floor = g.floor;
        const depth = g.depth;
        g.floor = depth;
        g.nesting += 1;
        try g.block(count);
        while (g.depth > depth) try g.op(.pop);
        while (g.depth < depth) try g.op(.push0);
        g.nesting -= 1;
        g.floor = floor;
    }

    fn statement(g: *Gen) Error!void {
        const kind: Kind = @fromBackingInt(@intCast(g.r.weightedIndex(u16, &g.weights)));
        switch (kind) {
            .arith => try g.arith(),
            .shuffle => try g.shuffle(),
            .environment => try g.op(pick(g.r, Op, &environment)),
            .account => {
                try g.address(if (g.r.boolean()) g.world.targets else g.world.others);
                try g.op(pick(g.r, Op, &.{ .balance, .extcodesize, .extcodehash }));
            },
            .memory => try g.memory(),
            .copy => try g.copy(),
            .hash => {
                try g.length();
                try g.offset();
                try g.op(.keccak256);
            },
            .calldata => try g.calldata(),
            .storage => try g.storage(.sload, .sstore),
            .transient => try g.storage(.tload, .tstore),
            .log => {
                const topics = g.less(5);
                for (0..topics) |_| try g.operand();
                try g.length();
                try g.offset();
                try g.op(.from(@intCast(0xa0 + topics)));
            },
            .branch => try flow.branch(g),
            .loop => try flow.loop(g),
            .function => try flow.function(g),
            .jump => try flow.jump(g),
            .call => try g.call(),
            .returned => try g.returned(),
            .create => try g.create(),
            .deep => try flow.deep(g),
            .leave => if (g.nesting > 0) try flow.leave(g) else try g.arith(),
        }
    }

    pub fn operand(g: *Gen) Error!void {
        if (g.depth > 0 and chance(g.r, 96)) return g.dup();
        try g.push(words.word(g.r));
    }

    /// Pushes a value from the stack cut to `mask`, or `value`, or rarely any word.
    fn limited(g: *Gen, mask: u256, value: u256) Error!void {
        if (g.depth > 0 and chance(g.r, 20)) {
            try g.dup();
            try g.push(mask);
            return g.op(.@"and");
        }
        try g.push(if (g.less(600) == 0) words.word(g.r) else value);
    }

    pub fn offset(g: *Gen) Error!void {
        try g.limited(0x3ff, words.offset(g.r));
    }

    pub fn length(g: *Gen) Error!void {
        try g.limited(0xff, words.length(g.r));
    }

    /// Offset into calldata or code, where reading past the end gives zeros.
    pub fn source(g: *Gen) Error!void {
        try g.push(if (chance(g.r, 40)) words.word(g.r) else words.offset(g.r));
    }

    pub fn address(g: *Gen, list: []const types.Address) Error!void {
        switch (g.less(16)) {
            0 => try g.op(.address),
            1 => try g.op(.caller),
            2 => try g.op(.origin),
            // The upper 96 bits have no meaning.
            3 => try g.push(words.addressWord(pick(g.r, types.Address, list)) | (@as(u256, g.r.int(u96)) << 160)),
            else => try g.push(words.addressWord(pick(g.r, types.Address, list))),
        }
    }

    pub fn arith(g: *Gen) Error!void {
        var item = pick(g.r, Op, &arithmetic);
        if (item == .clz and g.world.fork != .osaka and !chance(g.r, 2)) item = .not;
        const pops = (item.effect() orelse return).pops;
        const have = if (chance(g.r, 100)) @min(g.depth - g.floor, pops) else 0;
        for (have..pops) |_| try g.operand();
        try g.op(item);
    }

    pub fn shuffle(g: *Gen) Error!void {
        const free = g.depth - g.floor;
        if (free >= 2 and g.r.boolean()) {
            return g.op(.swap(1 + g.less(@intCast(@min(free - 1, 16)))));
        }
        if (g.depth > 0 and !chance(g.r, 60)) return g.dup();
        if (free > 0) return g.op(.pop);
        try g.push(words.word(g.r));
    }

    fn memory(g: *Gen) Error!void {
        const kind = g.less(8);
        if (kind < 5) try g.operand();
        try g.offset();
        try g.op(if (kind < 4) .mstore else if (kind == 4) .mstore8 else .mload);
    }

    fn copy(g: *Gen) Error!void {
        const kind = pick(g.r, Op, &.{ .calldatacopy, .calldatacopy, .codecopy, .mcopy, .mcopy, .extcodecopy });
        try g.length();
        if (kind == .mcopy) try g.offset() else try g.source();
        try g.offset();
        if (kind == .extcodecopy) try g.address(g.world.targets);
        try g.op(kind);
    }

    fn calldata(g: *Gen) Error!void {
        const word = @as(u256, 32) * g.less(6);
        try g.push(switch (g.less(12)) {
            0 => words.word(g.r),
            1, 2, 3, 4 => word + 4,
            else => word,
        });
        try g.op(.calldataload);
    }

    fn storage(g: *Gen, load: Op, store: Op) Error!void {
        const write = chance(g.r, 140);
        if (write) switch (g.less(4)) {
            0 => try g.push(0),
            1 => try g.push(1),
            else => try g.operand(),
        };
        if (g.depth > 0 and chance(g.r, 16)) try g.dup() else try g.push(pick(g.r, u256, g.world.keys));
        try g.op(if (write) store else load);
    }

    fn call(g: *Gen) Error!void {
        const kind = pick(g.r, Op, &.{ .call, .call, .call, .staticcall, .staticcall, .delegatecall, .callcode });
        try g.length();
        try g.offset();
        try g.length();
        try g.offset();
        if (kind == .call or kind == .callcode) try g.push(switch (g.less(8)) {
            0 => 1,
            1 => g.less(1000),
            2 => words.word(g.r),
            else => 0,
        });
        switch (g.less(12)) {
            0, 1 => try g.push(if (chance(g.r, 20)) 0x100 else 1 + g.less(18)),
            2 => try g.address(g.world.others),
            else => try g.address(g.world.targets),
        }
        try g.gas();
        try g.op(kind);
        if (chance(g.r, 100)) try g.returned();
    }

    fn gas(g: *Gen) Error!void {
        const kind = g.less(8);
        if (kind == 0) return g.push(words.word(g.r));
        if (kind == 1) return g.push(pick(g.r, u32, &.{ 0, 1, 700, 2300, 2600, 5000, 30_000, 100_000 }));
        try g.op(.gas);
        if (kind > 4) return;
        try g.push(1 + g.less(3));
        try g.op(.shr);
    }

    fn returned(g: *Gen) Error!void {
        const kind = g.less(8);
        if (kind < 2) return g.op(.returndatasize);
        if (kind == 2) {
            try g.length();
            try g.push(g.less(40));
        } else {
            try g.op(.returndatasize);
            try g.push(0);
        }
        try g.offset();
        try g.op(.returndatacopy);
    }

    fn create(g: *Gen) Error!void {
        if (g.world.inits.len == 0) return g.arith();
        const init = pick(g.r, []const u8, g.world.inits);
        const label = g.b.label();
        try g.blobs.append(g.b.arena, .{ .label = label, .bytes = init });
        const at = 32 * g.less(8);
        try g.push(init.len);
        try g.target(label);
        try g.push(1);
        try g.op(.add);
        try g.push(at);
        try g.op(.codecopy);
        const kind: Op = if (g.r.boolean()) .create else .create2;
        if (kind == .create2) try g.push(g.less(3));
        try g.push(init.len);
        try g.push(at);
        try g.push(if (chance(g.r, 60)) g.less(1000) else 0);
        try g.op(kind);
        if (g.r.boolean()) return;
        // Calls the new contract. Address 0 has no code, so a failed creation is harmless.
        for (0..5) |_| try g.op(.push0);
        try g.op(.dup6);
        try g.op(.gas);
        try g.op(.call);
    }
};

const testing = std.testing;

test "programs assemble and depend only on the seed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const world: World = .{
        .targets = &.{ @splat(1), @splat(2) },
        .others = &.{@splat(3)},
        .keys = &.{ 0, 1 },
        .inits = &.{&.{ 0x5f, 0x5f, 0xf3 }},
    };
    var largest: usize = 0;
    for (0..400) |seed| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var one: std.Random.DefaultPrng = .init(seed);
        var two: std.Random.DefaultPrng = .init(seed);
        const a = try assembler.assemble(arena, try generate(arena, one.random(), &world, 40));
        const b = try assembler.assemble(arena, try generate(arena, two.random(), &world, 40));
        try testing.expectEqualSlices(u8, a, b);
        largest = @max(largest, a.len);
    }
    try testing.expect(largest > 1000 and largest < 24576);
}
