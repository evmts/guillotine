//! Reduces a failing case step by step: transactions, contracts, instructions, script commands and
//! numbers. Every change keeps the structure valid, so nonces and jump targets stay right.
const std = @import("std");
const types = @import("types.zig");
const ops = @import("fuzz_ops.zig");
const assembler = @import("fuzz_asm.zig");
const actor = @import("fuzz_actor.zig");
const cases = @import("fuzz_case.zig");

const Allocator = std.mem.Allocator;
const Case = cases.Case;
const Contract = cases.Contract;
const Inst = assembler.Inst;
const Step = cases.Step;

/// The question that a smaller case must still answer with true.
pub const Question = struct {
    context: *anyopaque,
    fails: *const fn (*anyopaque, Case) anyerror!bool,
};

/// Returns a smaller case that still fails. Asks at most `tries` questions.
pub fn shrink(arena: Allocator, start: Case, question: Question, tries: u32) !Case {
    var s: Shrinker = .{ .arena = arena, .best = start, .size = sizeOf(start), .question = question, .left = tries };
    while (true) {
        const before = s.size;
        try s.dropSteps();
        try s.dropCuts();
        try s.dropContracts();
        try s.dropUsers();
        try s.programs();
        try s.storage();
        try s.transactions();
        try s.block();
        if (s.size == before or s.left == 0) return s.best;
    }
}

fn costOfNumber(value: u256) u64 {
    var n = value;
    while (n != 0 and n % 10 == 0) n /= 10;
    return (256 - @as(u64, @clz(n)) + 7) / 8;
}

fn costOfInst(inst: Inst) u64 {
    return switch (inst) {
        .op => |op| switch (op) {
            .pop, .push0, .stop => 1,
            else => 6,
        },
        .push => |push| 2 + @as(u64, push.width),
        .label => 1,
        .target => 3,
        .raw => |bytes| 2 + bytes.len,
    };
}

/// A number that gets smaller with everything the shrinker removes.
pub fn sizeOf(case: Case) u64 {
    var n: u64 = costOfNumber(case.block.base_fee) + costOfNumber(case.block.prevrandao) +
        costOfNumber(case.block.number) + costOfNumber(case.block.timestamp) + 32 * case.block.hashes.len +
        costOfNumber(case.block.chain_id) + costOfNumber(case.block.blob_base_fee) + costOfNumber(case.block.gas_limit);
    for (case.steps) |step| {
        const tx = &step.tx;
        n += 60 + @as(u64, @intFromBool(step.cut)) + tx.data.len + 4 * @as(u64, @backingInt(tx.kind));
        for (tx.data) |byte| n += @intFromBool(byte != 0);
        for (tx.access_list) |entry| n += 25 + 33 * entry.keys.len;
        n += costOfNumber(tx.value) + costOfNumber(tx.max_fee) + costOfNumber(tx.priority_fee);
        n += costOfNumber(tx.gas_limit) + costOfNumber(tx.nonce);
    }
    for (case.users) |user| n += 40 + costOfNumber(user.balance) + costOfNumber(user.nonce);
    for (case.contracts) |contract| {
        n += 40 + 40 * contract.storage.len + costOfNumber(contract.balance) + costOfNumber(contract.nonce);
        for (contract.insts) |inst| n += costOfInst(inst);
        for (contract.storage) |slot| n += costOfNumber(slot.key) + costOfNumber(slot.value);
    }
    return n;
}

fn without(comptime T: type, arena: Allocator, items: []const T, from: usize, count: usize) ![]T {
    return std.mem.concat(arena, T, &.{ items[0..from], items[from + count ..] });
}

const Shrinker = struct {
    arena: Allocator,
    best: Case,
    size: u64,
    question: Question,
    left: u32,

    /// Keeps a case that is smaller and still fails.
    fn keep(s: *Shrinker, candidate: Case) !bool {
        const size = sizeOf(candidate);
        if (size >= s.size or s.left == 0) return false;
        s.left -= 1;
        if (!try s.question.fails(s.question.context, candidate)) return false;
        s.best = candidate;
        s.size = size;
        return true;
    }

    fn dropSteps(s: *Shrinker) !void {
        var chunk = s.best.steps.len;
        while (chunk > 0) : (chunk /= 2) {
            var end = s.best.steps.len;
            while (end > 0) {
                const from = end -| chunk;
                var candidate = s.best;
                candidate.steps = try removeSteps(s.arena, s.best.steps, from, end, true);
                if (!try s.keep(candidate)) {
                    candidate.steps = try removeSteps(s.arena, s.best.steps, from, end, false);
                    _ = try s.keep(candidate);
                }
                end = from;
            }
        }
    }

    fn dropCuts(s: *Shrinker) !void {
        // The first try removes all of them.
        _ = try s.clearCuts(0, s.best.steps.len);
        for (0..s.best.steps.len) |i| _ = try s.clearCuts(i, i + 1);
    }

    fn clearCuts(s: *Shrinker, from: usize, end: usize) !bool {
        const steps = try s.arena.dupe(Step, s.best.steps);
        for (steps[from..end]) |*step| step.cut = false;
        var candidate = s.best;
        candidate.steps = steps;
        return s.keep(candidate);
    }

    fn dropContracts(s: *Shrinker) !void {
        var i = s.best.contracts.len;
        while (i > 0) {
            i -= 1;
            var candidate = s.best;
            candidate.contracts = try without(Contract, s.arena, s.best.contracts, i, 1);
            _ = try s.keep(candidate);
        }
    }

    fn dropUsers(s: *Shrinker) !void {
        var i = s.best.users.len;
        while (i > 0) {
            i -= 1;
            var candidate = s.best;
            candidate.users = try without(types.Account, s.arena, s.best.users, i, 1);
            if (try s.keep(candidate)) continue;
            // The same user with nonce 0 and a round balance.
            const user = s.best.users[i];
            const users = try s.arena.dupe(types.Account, s.best.users);
            users[i].nonce = 0;
            const steps = try s.arena.dupe(Step, s.best.steps);
            for (steps) |*step| {
                if (std.mem.eql(u8, &step.tx.from, &user.address)) step.tx.nonce -|= user.nonce;
            }
            candidate = s.best;
            candidate.users = users;
            candidate.steps = steps;
            _ = try s.keep(candidate);
            const rich = try s.arena.dupe(types.Account, s.best.users);
            rich[i].balance = 1_000_000_000_000_000_000_000_000_000;
            candidate = s.best;
            candidate.users = rich;
            _ = try s.keep(candidate);
        }
    }

    fn setContract(s: *Shrinker, i: usize, contract: Contract) !bool {
        const contracts = try s.arena.dupe(Contract, s.best.contracts);
        contracts[i] = contract;
        var candidate = s.best;
        candidate.contracts = contracts;
        return s.keep(candidate);
    }

    fn setProgram(s: *Shrinker, i: usize, insts: []const Inst) !bool {
        var contract = s.best.contracts[i];
        contract.insts = insts;
        return s.setContract(i, contract);
    }

    fn programs(s: *Shrinker) !void {
        for (0..s.best.contracts.len) |i| {
            if (try s.setProgram(i, &.{.{ .op = .stop }})) continue;
            var chunk = s.best.contracts[i].insts.len;
            while (chunk > 0) : (chunk /= 2) {
                var end = s.best.contracts[i].insts.len;
                while (end > 0) {
                    const from = end -| chunk;
                    const insts = s.best.contracts[i].insts;
                    if (!try s.setProgram(i, try without(Inst, s.arena, insts, from, end - from))) {
                        _ = try s.setProgram(i, try neutral(s.arena, insts, from, end));
                    }
                    end = from;
                }
            }
            try s.pushes(i);
        }
    }

    fn pushes(s: *Shrinker, i: usize) !void {
        for (0..s.best.contracts[i].insts.len) |k| {
            const push = switch (s.best.contracts[i].insts[k]) {
                .push => |push| push,
                else => continue,
            };
            for ([_]u256{ 0, 1, push.value & 0xff, push.value & 0xffff, push.value }) |value| {
                const insts = try s.arena.dupe(Inst, s.best.contracts[i].insts);
                insts[k] = .{ .push = .{ .width = assembler.widthOf(value), .value = value } };
                if (try s.setProgram(i, insts)) break;
            }
        }
    }

    fn storage(s: *Shrinker) !void {
        for (0..s.best.contracts.len) |i| {
            var contract = s.best.contracts[i];
            contract.balance = 0;
            _ = try s.setContract(i, contract);
            contract = s.best.contracts[i];
            contract.nonce = 1;
            _ = try s.setContract(i, contract);
            var k = s.best.contracts[i].storage.len;
            while (k > 0) {
                k -= 1;
                contract = s.best.contracts[i];
                contract.storage = try without(types.Slot, s.arena, contract.storage, k, 1);
                _ = try s.setContract(i, contract);
            }
        }
    }

    fn setTx(s: *Shrinker, i: usize, tx: types.Transaction) !bool {
        const steps = try s.arena.dupe(Step, s.best.steps);
        steps[i].tx = tx;
        var candidate = s.best;
        candidate.steps = steps;
        return s.keep(candidate);
    }

    fn transactions(s: *Shrinker) !void {
        for (0..s.best.steps.len) |i| {
            var tx = s.best.steps[i].tx;
            tx.access_list = &.{};
            _ = try s.setTx(i, tx);
            tx = s.best.steps[i].tx;
            if (tx.access_list.len == 0) tx.kind = .legacy;
            tx.max_fee = s.best.block.base_fee;
            tx.priority_fee = 0;
            _ = try s.setTx(i, tx);
            tx = s.best.steps[i].tx;
            tx.value = 0;
            _ = try s.setTx(i, tx);
            for ([_]u64{ 1_000_000, 100_000 }) |gas| {
                tx = s.best.steps[i].tx;
                tx.gas_limit = gas;
                _ = try s.setTx(i, tx);
            }
            try s.data(i);
        }
    }

    fn setData(s: *Shrinker, i: usize, bytes: []const u8) !bool {
        var tx = s.best.steps[i].tx;
        tx.data = bytes;
        return s.setTx(i, tx);
    }

    /// Calldata: commands of a script, otherwise bytes.
    fn data(s: *Shrinker, i: usize) !void {
        if (s.best.steps[i].tx.data.len == 0 or try s.setData(i, &.{})) return;
        if (try actor.decode(s.arena, s.best.steps[i].tx.data)) |script| {
            var items = script;
            var n: usize = 0;
            while (true) {
                var at = n;
                const next = (try edit(s.arena, items, &at)) orelse return;
                if (try s.setData(i, try actor.encode(s.arena, next))) items = next else n += 1;
            }
        }
        var chunk = s.best.steps[i].tx.data.len / 2;
        while (chunk > 0) : (chunk /= 2) {
            var end = s.best.steps[i].tx.data.len;
            while (end > 0) {
                const from = end -| chunk;
                const bytes = s.best.steps[i].tx.data;
                if (!try s.setData(i, try without(u8, s.arena, bytes, from, end - from))) {
                    const zeroed = try s.arena.dupe(u8, bytes);
                    @memset(zeroed[from..end], 0);
                    _ = try s.setData(i, zeroed);
                }
                end = from;
            }
        }
    }

    fn block(s: *Shrinker) !void {
        const plain: types.Block = .{};
        const names = .{ "number", "timestamp", "gas_limit", "blob_base_fee", "prevrandao", "chain_id", "hashes" };
        inline for (names) |name| {
            var candidate = s.best;
            @field(candidate.block, name) = @field(plain, name);
            _ = try s.keep(candidate);
        }
        var candidate = s.best;
        candidate.block.base_fee = 0;
        const steps = try s.arena.dupe(Step, s.best.steps);
        for (steps) |*step| {
            step.tx.max_fee = 0;
            step.tx.priority_fee = 0;
        }
        candidate.steps = steps;
        _ = try s.keep(candidate);
    }
};

/// Removes steps. With `fix`, later transactions of the same senders move up by one nonce.
fn removeSteps(arena: Allocator, steps: []const Step, from: usize, end: usize, fix: bool) ![]Step {
    const out = try without(Step, arena, steps, from, end - from);
    for (steps[from..end]) |gone| {
        if (gone.cut and from < out.len) out[from].cut = true;
        if (!fix) continue;
        const later = for (out[from..]) |step| {
            if (step.tx.nonce == gone.tx.nonce +| 1 and std.mem.eql(u8, &step.tx.from, &gone.tx.from)) break true;
        } else false;
        if (!later) continue;
        for (out[from..]) |*step| {
            if (step.tx.nonce > gone.tx.nonce and std.mem.eql(u8, &step.tx.from, &gone.tx.from)) step.tx.nonce -= 1;
        }
    }
    return out;
}

/// Replaces instructions by POP and PUSH0 with the same stack effect.
fn neutral(arena: Allocator, insts: []const Inst, from: usize, end: usize) ![]Inst {
    var out: std.ArrayList(Inst) = .empty;
    try out.appendSlice(arena, insts[0..from]);
    for (insts[from..end]) |inst| {
        const effect = inst.effect() orelse {
            try out.append(arena, inst);
            continue;
        };
        if (inst == .label or (inst == .op and inst.op.ends())) {
            try out.append(arena, inst);
            continue;
        }
        const pops = effect.pops -| effect.pushes;
        for (0..pops) |_| try out.append(arena, .{ .op = .pop });
        for (0..effect.pushes -| effect.pops) |_| try out.append(arena, .{ .op = .push0 });
    }
    try out.appendSlice(arena, insts[end..]);
    return out.items;
}

/// The script after the n-th small edit: one command removed, or a nested script moved up. Null
/// when there are fewer edits.
fn edit(arena: Allocator, items: []const actor.Command, n: *usize) Allocator.Error!?[]const actor.Command {
    for (items, 0..) |item, i| {
        if (n.* == 0) return try without(actor.Command, arena, items, i, 1);
        n.* -= 1;
        switch (item) {
            inline .call, .delegate, .static => |target, tag| {
                if (n.* == 0) {
                    return try std.mem.concat(arena, actor.Command, &.{ items[0..i], target.script, items[i + 1 ..] });
                }
                n.* -= 1;
                const inner = (try edit(arena, target.script, n)) orelse continue;
                const out = try arena.dupe(actor.Command, items);
                out[i] = @unionInit(actor.Command, @tagName(tag), .{ .to = target.to, .script = inner });
                return out;
            },
            else => {},
        }
    }
    return null;
}

const testing = std.testing;

/// Fails when some contract contains MULMOD and some transaction carries the byte 7.
fn sample(_: *anyopaque, case: Case) anyerror!bool {
    var found = false;
    for (case.contracts) |contract| {
        for (contract.insts) |inst| found = found or (inst == .op and inst.op == .mulmod);
    }
    for (case.steps) |step| {
        if (found and std.mem.indexOfScalar(u8, step.tx.data, 7) != null) return true;
    }
    return false;
}

test "a case shrinks to what the failure needs" {
    const batch = @import("fuzz_batch.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var none: u8 = 0;
    const question: Question = .{ .context = &none, .fails = &sample };
    var done: usize = 0;
    var seed: u64 = 0;
    while (done < 3) : (seed += 1) {
        const case = try batch.generate(arena, seed, .{ .profile = .program });
        if (!try sample(&none, case)) continue;
        const small = try shrink(arena, case, question, 100_000);
        try testing.expectEqual(@as(usize, 1), small.contracts.len);
        try testing.expectEqual(@as(usize, 1), small.contracts[0].insts.len);
        try testing.expectEqual(@as(usize, 1), small.steps.len);
        try testing.expectEqualSlices(u8, &.{7}, small.steps[0].tx.data);
        try testing.expectEqual(@as(usize, 0), small.users.len);
        done += 1;
    }
}

test "removing a transaction keeps the nonces of its sender in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a: types.Transaction = .{ .from = @splat(1), .to = null, .gas_limit = 0, .nonce = 4 };
    var b = a;
    b.from = @splat(2);
    var c = a;
    c.nonce = 5;
    const steps = [_]Step{ .{ .tx = a, .cut = true }, .{ .tx = b }, .{ .tx = c } };
    const fixed = try removeSteps(arena_state.allocator(), &steps, 0, 1, true);
    try testing.expectEqual(@as(u64, 4), fixed[1].tx.nonce);
    try testing.expectEqual(@as(u64, 4), fixed[0].tx.nonce);
    try testing.expect(fixed[0].cut);
    const plain = try removeSteps(arena_state.allocator(), &steps, 0, 1, false);
    try testing.expectEqual(@as(u64, 5), plain[1].tx.nonce);
}

test "nested scripts are edited one step at a time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inner = [_]actor.Command{ .{ .show = 1 }, .stop };
    const items = [_]actor.Command{ .{ .call = .{ .to = @splat(1), .script = &inner } }, .invalid };
    var count: usize = 0;
    while (true) : (count += 1) {
        var n = count;
        const next = (try edit(arena, &items, &n)) orelse break;
        const less: usize = if (count == 0) 288 else 96;
        const before = try actor.encode(arena, &items);
        try testing.expectEqual(before.len - less, (try actor.encode(arena, next)).len);
    }
    try testing.expectEqual(@as(usize, 5), count);
}
