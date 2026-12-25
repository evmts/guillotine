//! Storage accesses. A slot that the frame has already accessed is warm and its value is known
//! until another store may have changed it.
const std = @import("std");
const ir = @import("ir.zig");
const fold = @import("fold.zig");
const machine = @import("machine.zig");

const Id = ir.Id;
const no = ir.no;
const Machine = machine.Machine;
const Slot = machine.Slot;
const Values = ir.Values;

fn find(m: *Machine, key: Id) ?*Slot {
    for (m.s.slots.items) |*slot| if (slot.key == key) return slot;
    return null;
}

/// Accesses a slot. The first access pays for a cold slot, a later one costs `warm`.
fn access(m: *Machine, key: Id, warm: u32) !*Slot {
    if (find(m, key)) |slot| {
        m.gas += warm;
        return slot;
    }
    const index = try m.effect(.{ .tag = .slot, .block = 0, .a = key, .imm = warm, .range = .below(20) });
    try m.s.slots.append(m.v.arena, .{ .key = key, .index = index, .value = no });
    return &m.s.slots.items[m.s.slots.items.len - 1];
}

pub fn sload(m: *Machine, key: Id) !Id {
    const slot = try access(m, key, 100);
    if (slot.value == no) slot.value = try m.effect(.{ .tag = .sload, .block = 0, .a = slot.index });
    return slot.value;
}

/// Halts a static frame. One check covers the rest of the frame.
pub fn writable(m: *Machine) !void {
    if (m.s.writable) return;
    try m.settle();
    _ = try m.effect(.{ .tag = .writable, .block = 0 });
    m.s.writable = true;
}

pub fn sstore(m: *Machine, key: Id, value: Id) !void {
    try m.settle();
    _ = try m.effect(.{ .tag = .sentry, .block = 0 });
    try writable(m);
    const slot = try access(m, key, 0);
    _ = try m.effect(.{ .tag = .sstore, .block = 0, .a = slot.index, .b = value, .c = slot.value });
    for (m.s.slots.items) |*other| {
        if (other.key != key and !distinct(m.v, key, other.key)) other.value = no;
    }
    slot.value = value;
}

/// True when two keys are different in every execution. Keccak-256 is taken as free of collisions:
/// digests of different messages differ by more than any offset below 2^64, and no digest is small.
pub fn distinct(v: *Values, a: Id, b: Id) bool {
    const x = fold.split(v, a);
    const y = fold.split(v, b);
    if (x.base == y.base) return x.offset != y.offset;
    const near = 1 << 64;
    if (x.base == no or y.base == no) {
        const constant = if (x.base == no) x else y;
        const other = if (x.base == no) y else x;
        return constant.offset < near and other.offset < near and v.node(other.base).tag == .hash;
    }
    if (x.offset >= near or y.offset >= near) return false;
    const p = v.node(x.base);
    const q = v.node(y.base);
    if (p.tag != .hash or q.tag != .hash) return false;
    if (x.offset != y.offset or p.imm != q.imm) return true;
    for (v.list(x.base), v.list(y.base)) |c, d| {
        const k = v.constant(c) orelse continue;
        const l = v.constant(d) orelse continue;
        if (k != l) return true;
    }
    return false;
}
