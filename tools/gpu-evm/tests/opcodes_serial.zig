//! The interpreter as a sequential executor: one lane runs a whole batch in order. The fuzzer of
//! the differential tests takes it as its engine under test.
//!
//! Other lanes of the same SIMD group run prefixes of the batch at the same time. Their receipts
//! must be the same, whatever the other lanes do.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const types = gpu.types;
const hosts = @import("opcodes_host.zig");
const check = gpu.fuzz.check;

pub const Serial = struct {
    host: *hosts.Host,
    /// The first lane class. Batches that do not fit run again in a larger one.
    caps: hosts.Caps = .{ .lanes = 32 },
    /// Lanes that run prefixes, up to 31.
    echoes: u32 = 0,
    /// Runs in a larger lane class than the first.
    retries: u64 = 0,
    dispatches: u64 = 0,

    pub fn subject(self: *Serial) check.Subject {
        return .{ .context = self, .load = &load, .execute = &execute, .dump = &dump };
    }

    fn cast(context: *anyopaque) *Serial {
        return @ptrCast(@alignCast(context));
    }

    fn load(context: *anyopaque, accounts: []const types.Account) anyerror!void {
        return cast(context).host.state.load(accounts);
    }

    fn dump(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const types.Account {
        const state = try cast(context).host.state.dump(arena);
        return gpu.diff.normalize(arena, state);
    }

    fn execute(
        context: *anyopaque,
        arena: std.mem.Allocator,
        txs: []const types.Transaction,
        block: types.Block,
    ) anyerror!check.Answer {
        const self = cast(context);
        const host = self.host;
        var caps = self.caps;
        caps.flags |= abi.pf_serial;
        const job = try self.repeat(arena, txs, block);
        while (true) {
            try host.run(job, caps);
            self.dispatches += host.dispatches;
            const refusal = fault(host, job.txs.len) orelse break;
            if (@backingInt(refusal.status) >= 96) {
                self.retries += 1;
                caps = caps.larger() orelse return .{ .refused = refusal };
                continue;
            }
            if (refusal.tx >= txs.len) return error.EchoDiffers;
            return .{ .refused = refusal };
        }
        const receipts = try arena.alloc(types.Receipt, txs.len);
        for (receipts, txs, 0..) |*receipt, tx, i| receipt.* = try host.receipt(arena, i, tx);
        try self.compareEchoes(job, txs.len);
        try host.apply(0);
        return .{ .receipts = receipts };
    }

    /// The batch as group 0, followed by groups that run its prefixes.
    fn repeat(self: *Serial, arena: std.mem.Allocator, txs: []const types.Transaction, block: types.Block) !hosts.Job {
        var all: std.ArrayList(types.Transaction) = .empty;
        var groups: std.ArrayList(u32) = .empty;
        for (0..@as(usize, @min(self.echoes, 31)) + 1) |i| {
            const count = txs.len - i % txs.len;
            try all.appendSlice(arena, txs[0..count]);
            try groups.append(arena, @intCast(count));
        }
        return .{ .txs = all.items, .groups = groups.items, .block = block };
    }

    /// The first transaction that has no result of its own.
    fn fault(host: *const hosts.Host, count: usize) ?check.Refusal {
        for (0..count) |i| {
            const r = host.raw(i);
            if (r.status != 0 and r.status < 64) continue;
            return .{ .tx = @intCast(i), .status = @fromBackingInt(r.status), .detail = r.detail };
        }
        return null;
    }

    fn compareEchoes(self: *Serial, job: hosts.Job, count: usize) !void {
        var at = count;
        for (job.groups[1..]) |n| {
            for (0..n) |i| {
                if (!same(self.host, i, at + i)) return error.EchoDiffers;
            }
            at += n;
        }
    }
};

fn same(host: *const hosts.Host, a: usize, b: usize) bool {
    const x = host.raw(a);
    const y = host.raw(b);
    return x.status == y.status and x.gas_used == y.gas_used and x.gas_refund == y.gas_refund and
        x.log_count == y.log_count and x.log_words == y.log_words and x.steps == y.steps and
        std.meta.eql(x.created, y.created) and std.mem.eql(u8, host.output(a), host.output(b));
}
