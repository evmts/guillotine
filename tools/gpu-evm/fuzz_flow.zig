//! Statements of the program generator that change the control flow, and the end of a program.
const std = @import("std");
const ops = @import("fuzz_ops.zig");
const assembler = @import("fuzz_asm.zig");
const words = @import("fuzz_words.zig");
const program = @import("fuzz_program.zig");

const Error = std.mem.Allocator.Error;
const Gen = program.Gen;
const Label = assembler.Label;
const Op = ops.Op;
const chance = words.chance;
const pick = words.pick;

const undefined_opcodes = [_]u8{
    0x0c, 0x0f, 0x1f, 0x21, 0x2f, 0x4b, 0x4f, 0xa5, 0xb0, 0xc0, 0xe0, 0xef, 0xf6, 0xfb, 0xfc,
};

/// If, or if and else.
pub fn branch(g: *Gen) Error!void {
    const other = g.b.label();
    if (g.r.boolean()) try g.arith() else try g.operand();
    if (g.depth == g.floor) try g.operand();
    try g.jumpi(other);
    try g.nested(1 + g.less(5));
    if (chance(g.r, 160)) return g.b.place(other);
    const end = g.b.label();
    try g.b.jump(end);
    try g.b.place(other);
    try g.nested(1 + g.less(4));
    try g.b.place(end);
}

/// Counts the top item down and jumps back until it is zero.
fn again(g: *Gen, label: Label) Error!void {
    try g.push(1);
    try g.op(.swap1);
    try g.op(.sub);
    try g.op(.dup1);
    try g.jumpi(label);
}

/// A bounded loop whose counter stays on the stack.
pub fn loop(g: *Gen) Error!void {
    const label = g.b.label();
    const long = g.nesting == 0 and chance(g.r, 12);
    try g.push(1 + g.less(if (long) 300 else if (g.nesting == 0) 12 else 3));
    try g.b.place(label);
    try g.nested(1 + g.less(if (long) 2 else 5));
    try again(g, label);
    try g.op(.pop);
}

/// Calls an internal function the way Solidity does: return address, argument, jump.
pub fn function(g: *Gen) Error!void {
    const slot = &g.functions[g.less(3)];
    const label = slot.* orelse g.b.label();
    slot.* = label;
    const back = g.b.label();
    try g.target(back);
    try g.operand();
    try g.b.jump(label);
    try g.b.place(back);
    g.depth -= 1;
}

/// Jumps to a computed target over bytes that never run.
pub fn jump(g: *Gen) Error!void {
    const there = g.b.label();
    const mask = words.word(g.r);
    try g.target(there);
    const kind = g.less(3);
    if (kind > 0) try g.push(mask);
    if (kind > 0) try g.op(if (kind == 1) .xor else .add);
    if (kind > 0) try g.push(mask);
    if (kind == 1) try g.op(.xor);
    if (kind == 2) try g.op(.swap1);
    if (kind == 2) try g.op(.sub);
    try g.op(.jump);
    if (g.r.boolean()) try junk(g, g.less(24));
    try g.b.place(there);
}

/// Random bytes and enough zeros that no PUSH among them swallows what follows.
fn junk(g: *Gen, count: u32) Error!void {
    var bytes: [24 + 32]u8 = @splat(0);
    g.r.bytes(bytes[0..count]);
    try g.b.raw(bytes[0 .. count + 32]);
}

/// Fills a large part of the stack in a loop and folds it to one item, sometimes past the limit.
pub fn deep(g: *Gen) Error!void {
    if (g.nesting > 0) return g.shuffle();
    const depth = g.depth;
    const count = 17 + g.less(1012);
    const fill = g.b.label();
    try g.push(count);
    try g.b.place(fill);
    try g.op(.dup1);
    try again(g, fill);
    try shuffleDeep(g);
    const fold = g.b.label();
    try g.push(count);
    try g.b.place(fold);
    try g.op(.swap2);
    try g.op(.add);
    try g.op(.swap1);
    try again(g, fold);
    try g.op(.pop);
    g.depth = depth + 1;
}

fn shuffleDeep(g: *Gen) Error!void {
    for (0..g.less(6)) |_| {
        try g.op(.swap(1 + g.less(16)));
        try g.op(pick(g.r, Op, &.{ .add, .xor, .sub, .mul }));
        try g.op(.dup(1 + g.less(16)));
    }
}

/// Ends the frame in one of many ways.
pub fn leave(g: *Gen) Error!void {
    switch (g.less(32)) {
        0...11, 12...17 => |kind| {
            try g.length();
            try g.offset();
            try g.op(if (kind < 12) .@"return" else .revert);
        },
        18...21 => try g.op(.stop),
        22...24 => {
            try g.address(if (g.r.boolean()) g.world.targets else g.world.others);
            try g.op(.selfdestruct);
        },
        25 => try g.op(.invalid),
        26 => try g.b.raw(&.{pick(g.r, u8, &undefined_opcodes)}),
        27 => {
            try g.source();
            try g.op(.jump);
        },
        28 => for (0..g.depth + 1) |_| try g.op(.pop),
        29 => {
            // A JUMPDEST byte inside push data is not a target.
            const label = g.b.label();
            try g.target(label);
            try g.push(2);
            try g.op(.add);
            try g.op(.jump);
            try g.b.place(label);
            try g.b.pushWide(0x5b5b, 2);
            g.depth += 1;
        },
        30 => {
            try g.push(1);
            try g.op(.returndatasize);
            try g.push(0);
            try g.op(.returndatacopy);
        },
        else => {
            try g.operand();
            try g.push(words.word(g.r) | (1 << 70));
            try g.op(.mstore);
        },
    }
    if (g.depth < g.floor) g.depth = g.floor;
}

/// Shows the state of the frame and ends the program.
pub fn finish(g: *Gen) Error!void {
    if (chance(g.r, 80)) try g.op(.gas);
    if (chance(g.r, 80)) try g.op(.msize);
    const start = 32 * g.less(4);
    const count: u32 = @intCast(@min(g.depth, 8));
    for (0..count) |i| {
        try g.push(start + 32 * i);
        try g.op(.mstore);
    }
    if (chance(g.r, 24)) return fallOff(g);
    const kind = g.less(16);
    if (kind > 12) try leave(g) else {
        try g.push(32 * count);
        try g.push(start);
        try g.op(if (kind < 9) .@"return" else if (kind < 11) .revert else .log0);
        if (kind >= 11) try g.op(.stop);
    }
    try g.b.op(.stop);
    try sections(g);
}

/// Ends the program without a terminating opcode, sometimes inside push data.
fn fallOff(g: *Gen) Error!void {
    const end = g.b.label();
    try g.b.jump(end);
    try sections(g);
    try g.b.place(end);
    if (g.r.boolean()) try g.b.raw(&.{ 0x60 + @as(u8, @intCast(8 + g.less(24))), 1, 2 });
}

/// Function bodies and data after the main program.
fn sections(g: *Gen) Error!void {
    for (g.functions) |slot| {
        try g.b.place(slot orelse continue);
        for (0..1 + g.less(4)) |_| {
            try g.push(words.word(g.r));
            try g.op(pick(g.r, Op, &program.binary));
        }
        try g.op(.swap1);
        try g.op(.jump);
    }
    for (g.blobs.items) |blob| {
        try g.b.place(blob.label);
        try g.b.raw(blob.bytes);
        try g.b.raw(&@as([32]u8, @splat(0)));
    }
}
