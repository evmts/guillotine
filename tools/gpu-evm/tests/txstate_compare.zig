//! Compares what the device wrote with the model: operation results, receipts, logs, output,
//! Access records, installed code and counters.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const script = @import("txstate_script.zig");
const model = @import("txstate_model.zig");
const gen = @import("txstate_gen.zig");
const device = @import("txstate_device.zig");
const Run = device.Run;

const print = std.debug.print;
const retry_first = 96;

/// Number of groups that hit a lane limit. Only allowed when the caller asked for small limits.
pub const Result = struct {
    retried: u32 = 0,
    records: u32 = 0,
    /// Records of payers, and those of them with a rounded share (DESIGN.md, rule 13).
    payers: u32 = 0,
    rounded: u32 = 0,
};

const Where = struct { group: u32, slot: bool, addr: model.Address, key: u256 };
const Want = struct {
    kind: u32,
    id: u32,
    value: u256,
    nonce: u64 = 0,
    code: u32 = 0,
    base_code: u32 = 0,
    storage: bool = false,
    share: u32 = 0,
    budget: u32 = 0,
    /// The group was refused: only the flags count, nothing of it is ever committed.
    refused: bool = false,
};
const Wants = std.AutoHashMapUnmanaged(Where, Want);

pub fn check(arena: std.mem.Allocator, run: *const Run, batch: gen.Batch, seed: u64, retries: bool) !Result {
    errdefer print("replay with seed 0x{x}\n", .{seed});
    var result: Result = .{};
    var wants: Wants = .empty;
    var want_counts: abi.Counters = .{};
    for (batch.groups, 0..) |*group, g| {
        const id: u32 = @intCast(g);
        if (group.end.fault == null and retried(run, group, g)) {
            if (!retries) {
                print("group {d}: unexpected lane limit\n", .{g});
                return error.TestUnexpectedResult;
            }
            result.retried += 1;
            continue;
        }
        for (group.txs, 0..) |case, i| try checkTx(run, batch, case, g, i);
        if (group.end.fault) |fault| {
            if (fault.status >= retry_first) {
                want_counts.retry += 1;
                continue;
            }
            want_counts.unsupported += 1;
        }
        want_counts.coinbase += @intFromBool(group.end.coinbase_ever);
        try expectRecords(arena, run, batch, &group.end, id, &wants);
    }
    try checkRecords(run, batch, &wants);
    result.records = wants.count();
    for (run.access[0..run.counters.access]) |rec| {
        if (rec.kind & abi.acc_slot != 0 or rec.kind & abi.acc_pay == 0) continue;
        result.payers += 1;
        const base = batch.world.base.account(script.toInt(rec.addr)).balance;
        result.rounded += @intFromBool(base >= 1 << 24);
    }
    const c = run.counters;
    const same = c.unsupported == want_counts.unsupported and c.coinbase == want_counts.coinbase and
        c.retry == want_counts.retry + result.retried;
    if (!same) {
        print("counters {any}\nwant unsupported {d} retry {d} coinbase {d}\n", .{
            c.*, want_counts.unsupported, want_counts.retry + result.retried, want_counts.coinbase,
        });
        return error.TestUnexpectedResult;
    }
    return result;
}

fn retried(run: *const Run, group: *const gen.GroupCase, g: usize) bool {
    for (group.txs, run.index[g]) |_, at| {
        const status = run.receipts[at].status;
        if (status >= retry_first and status < 128) return true;
    }
    return false;
}

fn checkTx(run: *const Run, batch: gen.Batch, case: gen.TxCase, g: usize, i: usize) !void {
    const at = run.index[g][i];
    errdefer print("group {d} transaction {d} (index {d}) fork {d} serial {} base fee {d}\n{any}\n", .{
        g, i, at, batch.env.fork, batch.env.serial, batch.env.base_fee, case.tx,
    });
    const got = run.receipts[at];
    const want = case.receipt orelse {
        if (got.status != 0xeeee_eeee) return error.TransactionAfterFault;
        return;
    };
    const first = run.ranges[at][0];
    for (case.ops, case.outs, run.outs[first..][0..case.outs.len], 0..) |op, expected, actual, n| {
        if (std.meta.eql(expected, actual)) continue;
        print("operation {d} {any}\nwant {any}\ngot  {any}\n", .{ n, op, expected, actual });
        return error.TestUnexpectedResult;
    }
    const same = got.status == want.status and got.gas_used == want.gas_used and got.gas_refund == want.gas_refund and
        got.steps == want.steps and got.detail == want.detail and script.toInt(got.created) == want.created and
        got.out_len == want.out_len and got.log_count == want.logs.len and
        got.group == @as(u32, @intCast(g)) | (if (want.coinbase) abi.rc_coinbase else 0);
    if (!same) {
        print("want {any}\ngot  {any}\n", .{ want, got });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualSlices(u32, want.out, run.out[got.out_off..][0..want.out.len]);
    try checkLogs(run, got, want);
}

fn checkLogs(run: *const Run, got: abi.Receipt, want: model.Receipt) !void {
    var at: usize = got.log_off;
    for (want.logs) |log| {
        const words = run.logs[at..][0 .. abi.log_header + 8 * log.topics.len + log.words.len];
        try std.testing.expectEqual(log.addr, @as(u160, @bitCast(words[0..5].*)));
        try std.testing.expectEqual(log.topics.len, words[5]);
        try std.testing.expectEqual(log.len, words[6]);
        for (log.topics, 0..) |topic, t| {
            try std.testing.expectEqual(topic, @as(u256, @bitCast(words[abi.log_header + 8 * t ..][0..8].*)));
        }
        try std.testing.expectEqualSlices(u32, log.words, words[abi.log_header + 8 * log.topics.len ..]);
        at += words.len;
    }
    try std.testing.expectEqual(got.log_words, at - got.log_off);
}

fn expectRecords(
    arena: std.mem.Allocator,
    run: *const Run,
    batch: gen.Batch,
    end: *const model.Group,
    group: u32,
    wants: *Wants,
) !void {
    const refused = end.fault != null;
    for (end.seen.keys(), end.seen.values()) |addr, flags| {
        const now = end.now.account(addr);
        const id = run.acct_ids.get(addr) orelse abi.none;
        const base = batch.world.base.account(addr).balance;
        const need = end.needs.get(addr) orelse 0;
        const kind = accountKind(flags, need);
        const exact = kind & (abi.acc_spend | abi.acc_add | abi.acc_pay) == 0;
        // The budget has the upper 24 bits of the base balance. A share is rounded up to its unit.
        const unit = @as(u256, 1) << @intCast(@max(256 - @as(u32, @clz(base)), 24) - 24);
        const pays = kind & abi.acc_pay != 0;
        try wants.put(arena, .{ .group = group, .slot = false, .addr = addr, .key = 0 }, .{
            .kind = kind | (if (id == abi.none) abi.acc_new else 0),
            .refused = refused,
            .id = id,
            .value = if (exact) now.balance else now.balance -% base,
            .nonce = now.nonce,
            .code = now.code,
            .base_code = batch.base_codes,
            .storage = now.storage,
            .share = if (pays) @intCast(try std.math.divCeil(u256, need, unit)) else 0,
            .budget = if (pays) @intCast(base / unit) else 0,
        });
    }
    for (end.seen_slots.keys(), end.seen_slots.values()) |key, flags| {
        const id = run.slot_ids.get(key) orelse abi.none;
        try wants.put(arena, .{ .group = group, .slot = true, .addr = key.addr, .key = key.key }, .{
            .kind = abi.acc_slot | (flags & abi.acc_write) | (if (id == abi.none) abi.acc_new else 0),
            .refused = refused,
            .id = id,
            .value = end.now.slot(key),
        });
    }
}

/// One record is exact, or a change of the balance, or about the code only (rules 10, 11 and 13).
fn accountKind(flags: u32, need: u256) u32 {
    const code = flags & (abi.acc_code | abi.acc_code_write);
    if (flags & abi.acc_bal != 0) return code | abi.acc_bal | (flags & abi.acc_write);
    if (flags & abi.acc_spend != 0) return code | abi.acc_spend;
    if (need != 0) return code | abi.acc_pay;
    return code | (if (flags & abi.acc_write != 0) abi.acc_add else 0);
}

fn checkRecords(run: *const Run, batch: gen.Batch, wants: *Wants) !void {
    var seen: u32 = 0;
    for (run.access[0..run.counters.access]) |rec| {
        const slot = rec.kind & abi.acc_slot != 0;
        const where: Where = .{
            .group = rec.group,
            .slot = slot,
            .addr = script.toInt(rec.addr),
            .key = if (slot) rec.key.int() else 0,
        };
        const want = wants.getPtr(where) orelse {
            print("record without observation or twice {any}\n", .{rec});
            return error.TestUnexpectedResult;
        };
        var same = want.kind == rec.kind and want.id == rec.id;
        if (!want.refused) same = same and want.value == rec.value.int();
        if (!slot) same = same and rec.key.l[3] == want.share and rec.key.l[4] == want.budget;
        if (!slot and !want.refused) {
            same = same and want.nonce == @as(u64, rec.key.l[1]) << 32 | rec.key.l[0];
            same = same and try sameCode(run, batch, want.*, rec.key.l[2]);
        }
        if (!same) {
            print("{any}\nwant {any}\ngot  {any}\n", .{ where, want.*, rec });
            history(batch.groups[rec.group], where);
            return error.TestUnexpectedResult;
        }
        // An impossible kind marks the entry as used, so a second record fails.
        want.kind = abi.none;
        seen += 1;
    }
    if (seen != wants.count()) {
        print("{d} records, want {d}\n", .{ seen, wants.count() });
        return error.TestUnexpectedResult;
    }
}

/// Prints everything a group did with one location.
fn history(group: gen.GroupCase, where: Where) void {
    for (group.txs, 0..) |case, i| {
        const status = if (case.receipt) |r| r.status else 0;
        print("tx {d} type {d} from {x} to {?x} value {d} gas {d} status {d}\n", .{
            i, case.tx.kind, case.tx.from, case.tx.to, case.tx.value, case.tx.gas_limit, status,
        });
        for (case.ops, case.outs, 0..) |op, out, n| {
            const scope = switch (op.code) {
                .mark, .revert, .commit, .finish, .init_begin, .init_end => true,
                else => false,
            };
            const here = script.toInt(op.addr) == where.addr and (!where.slot or op.key.int() == where.key);
            if (!scope and !here) continue;
            print("  {d} {s} a {d} b {d} value {x} -> a {d} value {x}\n", .{
                n, @tagName(op.code), op.a, op.b, op.value.int(), out.a, out.value.int(),
            });
        }
    }
}

/// `word` is an AccountRec code word: a base code keeps its id, a created code is a new record.
fn sameCode(run: *const Run, batch: gen.Batch, want: Want, word: u32) !bool {
    if ((word & abi.acct_storage != 0) != want.storage) return false;
    const id = word & ~abi.acct_storage;
    if (want.code < want.base_code) return id == want.code;
    if (id < want.base_code or id >= run.counters.codes) return false;
    const rec = run.codes[id];
    const code = batch.world.codes.items[want.code];
    if (rec.len != code.bytes.len or rec.hash.int() != code.hash or rec.flags != 0 or rec.jit != 0) return false;
    if (rec.off % 4 != 0) return false;
    for (0..(code.bytes.len + 3) / 4 + 9) |i| {
        if (run.code[rec.off / 4 + i] != script.wordAt(code.bytes, i)) return false;
    }
    return std.mem.eql(u32, code.jumps, run.jumps[rec.jumpdests..][0..code.jumps.len]);
}
