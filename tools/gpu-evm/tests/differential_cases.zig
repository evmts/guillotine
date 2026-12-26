//! Directed cases: the mandatory regressions of DESIGN.md and the rules around them, each with its own
//! contracts and senders. Senders differ, so the scheduler sees independent transactions and the engine
//! has to find the dependencies itself.
const std = @import("std");
const gpu = @import("gpu");
const scenes = @import("differential_scene.zig");

const Scene = scenes.Scene;
const Command = scenes.Command;
const actor = scenes.actor;
const sink = scenes.sink;
const rich = scenes.rich;
const Slot = gpu.types.Slot;
const Case = scenes.Case;

const five = [_]Slot{.{ .key = 0, .value = 5 }};
const minus_one: u256 = std.math.maxInt(u256);

fn set(key: u256, value: u256) Command {
    return .{ .store = .{ .a = key, .b = value } };
}
fn grow(key: u256, by: u256) Command {
    return .{ .add = .{ .a = key, .b = by } };
}
fn show(key: u256) Command {
    return .{ .show = key };
}
fn gate(key: u256, value: u256) Command {
    return .{ .gate = .{ .a = key, .b = value } };
}
fn need(key: u256, value: u256) Command {
    return .{ .need = .{ .a = key, .b = value } };
}

fn presentSlot(s: *Scene) !void {
    try s.users(3, rich);
    try s.contract(0, 0, &five);
    try s.call(0, 0, 0, &.{set(0, 7)});
    try s.call(1, 0, 0, &.{show(0)});
    try s.call(0, 0, 0, &.{set(0, 5)});
    try s.call(2, 0, 0, &.{show(0)});
}

fn absentSlot(s: *Scene) !void {
    try s.users(3, rich);
    try s.contract(0, 0, &.{});
    try s.call(0, 0, 0, &.{set(9, 1)});
    try s.call(1, 0, 0, &.{show(9)});
    try s.call(0, 0, 0, &.{set(9, 0)});
}

/// The last restoring transaction belongs to a third group.
fn restoredByAnother(s: *Scene) !void {
    try s.users(4, rich);
    try s.contract(0, 0, &five);
    try s.call(0, 0, 0, &.{grow(0, 1)});
    try s.call(1, 0, 0, &.{show(0)});
    try s.call(2, 0, 0, &.{grow(0, minus_one)});
    try s.call(3, 0, 0, &.{show(0)});
}

fn restoredBalance(s: *Scene) !void {
    try s.users(3, rich);
    try s.contract(0, 40, &.{});
    try s.contract(1, 0, &.{});
    try s.call(0, 0, 100, &.{});
    try s.call(1, 1, 0, &.{.{ .balance = actor(0) }});
    try s.call(0, 0, 0, &.{.{ .send = .{ .to = sink, .value = 100 } }});
    try s.call(2, 1, 0, &.{.{ .balance = actor(0) }});
}

/// An account gets money, a contract creation at its address destroys itself, and it is gone again.
fn ghostAccount(s: *Scene) !void {
    try s.users(4, rich);
    try s.contract(0, 0, &.{});
    try s.contract(1, 0, &.{});
    const init = try gpu.fuzz.script.destroyer(s.arena, sink);
    const place = gpu.fuzz.script.create2Address(actor(0), 77, init);
    const look = [_]Command{ .{ .balance = place }, .{ .hash = place } };
    try s.call(1, 1, 0, &look);
    try s.pay(0, place, 5);
    try s.call(2, 1, 0, &look);
    try s.call(0, 0, 0, &.{.{ .create2 = .{ .word = 77, .init = init } }});
    try s.call(3, 1, 0, &look);
}

fn revertedTransaction(s: *Scene) !void {
    try s.users(3, rich);
    try s.contract(0, 0, &five);
    try s.call(0, 0, 0, &.{ set(0, 7), .{ .fail = 1 } });
    try s.call(1, 0, 0, &.{show(0)});
    try s.call(2, 0, 0, &.{ set(0, 8), .invalid });
    try s.call(0, 0, 0, &.{show(0)});
}

fn revertedFrame(s: *Scene) !void {
    try s.users(2, rich);
    try s.contract(0, 0, &five);
    const inner = try s.list(&.{ set(0, 7), .{ .fail = 1 } });
    try s.call(0, 0, 0, &.{ .{ .call = .{ .to = actor(0), .script = inner } }, show(0) });
    try s.call(1, 0, 0, &.{ .{ .delegate = .{ .to = actor(0), .script = inner } }, show(0) });
}

/// The restoring write is undone, so the first write stays.
fn revertedRestore(s: *Scene) !void {
    try s.users(4, rich);
    try s.contract(0, 0, &five);
    const inner = try s.list(&.{ set(0, 5), .{ .fail = 1 } });
    try s.call(0, 0, 0, &.{set(0, 7)});
    try s.call(1, 0, 0, &.{show(0)});
    try s.call(0, 0, 0, &.{.{ .call = .{ .to = actor(0), .script = inner } }});
    try s.call(2, 0, 0, &.{show(0)});
    try s.call(0, 0, 0, &.{ set(0, 5), .{ .fail = 1 } });
    try s.call(3, 0, 0, &.{show(0)});
}

/// The reader reverts, and whether it reverts depends on the write.
fn revertedReader(s: *Scene) !void {
    try s.users(3, rich);
    try s.contract(0, 0, &five);
    try s.call(0, 0, 0, &.{set(0, 7)});
    try s.call(1, 0, 0, &.{ need(0, 5), set(1, 1) });
    const inner = try s.list(&.{ need(0, 5), .{ .fail = 9 } });
    try s.call(2, 0, 0, &.{ .{ .call = .{ .to = actor(0), .script = inner } }, set(2, 1) });
}

/// Every link writes only after it saw the write of the link before.
fn chain(s: *Scene) !void {
    try s.users(6, rich);
    try s.contract(0, 0, &.{});
    try s.call(0, 0, 0, &.{set(0, 1)});
    for (1..5) |n| try s.call(@intCast(n), 0, 0, &.{ gate(n - 1, 1), set(n, 1) });
    try s.call(5, 0, 0, &.{ show(4), show(0) });
}

/// The written location depends on a value that another transaction changes, so the records of the first
/// run are wrong in both directions: slot 1 is not written, slot 2 is.
fn movedWrite(s: *Scene) !void {
    try s.users(5, rich);
    try s.contract(0, 0, &.{ .{ .key = 0, .value = 1 }, .{ .key = 1, .value = 10 }, .{ .key = 2, .value = 20 } });
    try s.call(0, 0, 0, &.{set(0, 2)});
    try s.call(1, 0, 0, &.{.{ .chase = .{ .a = 0, .b = 3 } }});
    try s.call(2, 0, 0, &.{show(1)});
    try s.call(3, 0, 0, &.{show(2)});
    try s.call(4, 0, 0, &.{.{ .chase = .{ .a = 0, .b = 4 } }});
}

fn lock(s: *Scene) !void {
    try s.users(8, rich);
    try s.contract(0, 0, &five);
    const body = [_]Command{ grow(0, 1), grow(0, minus_one) };
    for (0..7) |n| try s.call(@intCast(n), 0, 0, &(body ++ [_]Command{set(100 + n, n)}));
    try s.call(7, 0, 0, &.{show(0)});
}

fn transient(s: *Scene) !void {
    try s.users(4, rich);
    try s.contract(0, 0, &.{});
    const inner = try s.list(&.{ .{ .tshow = 1 }, .{ .tstore = .{ .a = 1, .b = 9 } }, .{ .fail = 1 } });
    for (0..4) |n| try s.call(@intCast(n), 0, 0, &.{
        .{ .tshow = 1 },
        .{ .tstore = .{ .a = 1, .b = 5 + n } },
        .{ .call = .{ .to = actor(0), .script = inner } },
        .{ .tshow = 1 },
    });
}

/// Two senders create the same address. The second one collides.
fn sameAddress(s: *Scene) !void {
    try s.users(4, rich);
    try s.contract(0, 0, &.{});
    const init = try gpu.fuzz.actor.deployer(s.arena, try gpu.fuzz.actor.code(s.arena));
    const child = gpu.fuzz.script.create2Address(actor(0), 5, init);
    const create: Command = .{ .create2 = .{ .word = 5, .init = init } };
    const inside = try s.list(&.{ grow(3, 4), show(3) });
    const use: Command = .{ .call = .{ .to = child, .script = inside } };
    s.gas = 5_000_000;
    try s.call(0, 0, 0, &.{ .{ .size = child }, .{ .hash = child } });
    try s.call(1, 0, 0, &.{ create, use });
    try s.call(2, 0, 0, &.{ .{ .size = child }, .{ .peek = child }, use });
    try s.call(3, 0, 0, &.{ create, use });
}

/// A contract that existed before keeps its code (EIP-6780), its money moves to the heir.
fn destroyed(s: *Scene) !void {
    try s.users(4, rich);
    try s.contract(0, 500, &five);
    try s.contract(1, 0, &.{});
    try s.call(0, 0, 3, &.{.{ .destroy = sink }});
    try s.call(1, 1, 0, &.{ .{ .balance = actor(0) }, .{ .balance = sink }, .{ .size = actor(0) } });
    try s.call(2, 0, 9, &.{ show(0), .{ .destroy = actor(0) } });
    try s.call(3, 0, 0, &.{ show(0), .self });
}

/// Nonces of one sender: repeated, skipped and right again. Invalid transactions change nothing.
fn nonces(s: *Scene) !void {
    try s.users(3, rich);
    try s.contract(0, 0, &five);
    for ([_]u64{ 0, 0, 1, 5, 2, 1, 3 }) |nonce| {
        try s.call(0, 0, 0, &.{grow(0, 1)});
        s.txs.items[s.txs.items.len - 1].nonce = nonce;
    }
    try s.call(1, 0, 0, &.{show(0)});
}

/// State carries over from batch to batch, also when a value returns to what the first batch found.
fn batches(s: *Scene) !void {
    try s.users(3, rich);
    try s.contract(0, 0, &five);
    for ([_]u256{ 7, 0, 5, 5 }) |value| {
        try s.call(0, 0, 0, &.{show(0)});
        try s.call(1, 0, 0, &.{set(0, value)});
        try s.call(2, 0, 0, &.{ show(0), grow(1, 1) });
        try s.cut();
    }
}

const visit: Command = .{ .call = .{ .to = scenes.delegated, .script = &.{} } };

/// Only the first run meets the unsupported account.
fn staleRefusal(s: *Scene) !void {
    try unsupported(s);
    try s.call(0, 0, 0, &.{set(0, 1)});
    try s.call(1, 0, 0, &.{ gate(0, 0), visit });
    try s.call(2, 0, 0, &.{show(0)});
}

/// The conflict lies between two other groups.
fn staleRefusalFar(s: *Scene) !void {
    try unsupported(s);
    try s.call(0, 0, 0, &.{set(0, 1)});
    try s.call(1, 0, 0, &.{ gate(0, 1), set(1, 1) });
    try s.call(2, 0, 0, &.{ gate(1, 0), visit });
}

/// Two transactions are unsupported. The batch is refused at the first one.
fn trueRefusal(s: *Scene) !void {
    try unsupported(s);
    try s.call(0, 0, 0, &.{set(0, 1)});
    try s.call(1, 0, 0, &.{ show(0), gate(0, 1), visit });
    try s.call(2, 0, 0, &.{visit});
    try s.call(3, 0, 0, &.{grow(0, 1)});
}

fn unsupported(s: *Scene) !void {
    try s.users(4, rich);
    try s.contract(0, 0, &.{});
    const code = try std.mem.concat(s.arena, u8, &.{ &.{ 0xef, 0x01, 0x00 }, &sink });
    try s.add(.{ .address = scenes.delegated, .nonce = 1, .code = code });
}

pub const all = [_]Case{
    .{ .name = "a present slot returns to its value", .want = .conflict, .build = presentSlot },
    .{ .name = "a slot is absent before and after", .want = .conflict, .build = absentSlot },
    .{ .name = "another group restores the value", .want = .conflict, .build = restoredByAnother },
    .{ .name = "a balance returns to its value", .want = .conflict, .build = restoredBalance },
    .{ .name = "an account is absent before and after", .want = .conflict, .build = ghostAccount },
    .{ .name = "the write is in a transaction that reverts", .want = .parallel, .build = revertedTransaction },
    .{ .name = "the write is in a call frame that reverts", .want = .parallel, .build = revertedFrame },
    .{ .name = "the restoring write reverts", .want = .conflict, .build = revertedRestore },
    .{ .name = "the reader reverts", .want = .conflict, .build = revertedReader },
    .{ .name = "a chain of writes that appear one after the other", .want = .conflict, .build = chain },
    .{ .name = "the written slot moves", .want = .conflict, .build = movedWrite },
    .{ .name = "a value that returns inside one transaction", .want = .parallel, .build = lock },
    .{ .name = "transient storage ends with its transaction", .want = .parallel, .build = transient },
    .{ .name = "two senders create one address", .want = .conflict, .build = sameAddress },
    .{ .name = "self destruct of an old contract", .want = .conflict, .build = destroyed },
    .{ .name = "wrong nonces between right ones", .want = .conflict, .build = nonces },
    .{ .name = "several batches", .build = batches },
    .{ .name = "unsupported only on stale state", .want = .conflict, .build = staleRefusal },
    .{ .name = "unsupported until two others are merged", .want = .conflict, .build = staleRefusalFar },
    .{ .name = "the smallest unsupported transaction", .want = .refused, .build = trueRefusal },
};
