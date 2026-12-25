//! Transactions -> ABI arrays in memory that the kernels read. Each pass streams over the input
//! on the caller or a shared pool, without an allocation per transaction.
const std = @import("std");
const abi = @import("abi.zig");
const types = @import("types.zig");
const threads = @import("engine_pool.zig");

/// `detail` of a refusal with status `unsupported_tx` that comes from the host. The kernels use the
/// details 3 and 4 (transaction type), 0x100 and 0x101 with the same status.
pub const Reason = enum(u32) {
    /// Gas limit above 2^32 - 1 in a block whose gas limit allows it.
    gas_limit = 0x200,
    /// A fee above 2^128 - 1.
    max_fee = 0x201,
    priority_fee = 0x202,
    /// Calldata or access list of 4 GiB and more.
    size = 0x203,
    /// Offsets of a ready ABI transaction that leave the arrays.
    layout = 0x204,
};

/// The arrays of a batch.
pub const Arrays = struct { txs: []abi.Tx, data: []align(4) u8, aux: []u32 };

/// Bytes at the start of the calldata arena that stay zero; empty calldata points there.
pub const data_start: usize = 64;
/// Zero bytes that follow every payload (abi.h).
pub const pad: usize = 36;

const chunk: usize = 1024;
const verify_parallel_min: usize = 16384;
const none: u64 = std.math.maxInt(u64);

pub const Reject = struct { tx: u32, reason: Reason };

/// What an encoding pass found out.
pub const Encoded = struct {
    count: u32 = 0,
    /// Arena bytes and words in use, or needed when `fits` is false.
    data: u64 = 0,
    aux: u64 = 0,
    fits: bool = true,
    /// First transaction that the ABI cannot hold.
    reject: ?Reject = null,
    /// First transaction whose gas limit was reduced to 2^32 - 1. It is still above every block gas
    /// limit below that and above the EIP-7825 cap, so the kernels reject it with the right reason.
    wide_gas: ?u32 = null,
    /// True when every transaction is a type 0..2 call with a recipient and empty calldata/access list.
    all_plain_xfer: bool = false,
};

fn span(len: usize) usize {
    return if (len == 0) 0 else std.mem.alignForward(usize, len + pad, 4);
}

fn listWords(list: []const types.Access) usize {
    var n: usize = 0;
    for (list) |entry| n += 6 + 8 * entry.keys.len;
    return n;
}

fn address(bytes: *const types.Address) abi.Addr {
    const hi = std.mem.readInt(u64, bytes[0..8], .big);
    const mid = std.mem.readInt(u64, bytes[8..16], .big);
    const lo = std.mem.readInt(u32, bytes[16..20], .big);
    return .{ .w = .{
        lo,
        @truncate(mid),
        @truncate(mid >> 32),
        @truncate(hi),
        @truncate(hi >> 32),
    } };
}

fn padZero(room: []u8, len: usize) void {
    room[len..][0..pad].* = @splat(0);
    if (room.len > len + pad) @memset(room[len + pad ..], 0);
}

/// The first four bytes of the calldata as a word in wire order. The scheduler sorts by it.
fn selector(data: []const u8) u32 {
    if (data.len >= 4) return @bitCast(data[0..4].*);
    if (data.len == 0) return 0;
    var word: [4]u8 = @splat(0);
    @memcpy(word[0..data.len], data);
    return @bitCast(word);
}

const Job = struct {
    txs: []const types.Transaction,
    out: Arrays,
    chunks: threads.Chunks,
    data: std.atomic.Value(u64) = .init(data_start),
    aux: std.atomic.Value(u64) = .init(0),
    /// Smallest (transaction << 32 | reason).
    reject: std.atomic.Value(u64) = .init(none),
    wide: std.atomic.Value(u64) = .init(none),
    non_xfer: std.atomic.Value(bool) = .init(false),

    fn work(job: *Job, _: u32) void {
        while (job.chunks.take()) |range| job.part(range.first, range.last);
    }

    /// Reserves arena space for a chunk with one atomic operation, then writes it.
    fn part(job: *Job, first: usize, last: usize) void {
        var bytes: usize = 0;
        var words: usize = 0;
        var non_xfer = false;
        for (job.txs[first..last]) |*tx| {
            bytes += span(tx.data.len);
            if (tx.access_list.len != 0) words += listWords(tx.access_list);
            if (tx.to == null or tx.data.len != 0 or tx.access_list.len != 0 or @backingInt(tx.kind) > 2) {
                non_xfer = true;
            }
        }
        if (non_xfer) job.non_xfer.store(true, .monotonic);
        var data = job.data.fetchAdd(bytes, .monotonic);
        var aux = job.aux.fetchAdd(words, .monotonic);
        if (data + bytes > job.out.data.len or aux + words > job.out.aux.len) return;
        for (job.txs[first..last], job.out.txs[first..last], first..) |*tx, *out, index| {
            job.one(tx, out, index, data, aux);
            data += span(tx.data.len);
            aux += out.acl_words;
        }
    }

    fn one(job: *Job, tx: *const types.Transaction, out: *abi.Tx, index: usize, data: usize, aux: usize) void {
        const plain = tx.kind == .legacy or tx.kind == .access_list;
        const tip = if (plain) tx.max_fee else tx.priority_fee;
        const limit: u128 = std.math.maxInt(u128);
        if (tx.max_fee > limit) job.refuse(index, .max_fee) else if (tip > limit) job.refuse(index, .priority_fee);
        const gas = std.math.cast(u32, tx.gas_limit) orelse blk: {
            _ = job.wide.fetchMin(index, .monotonic);
            break :blk std.math.maxInt(u32);
        };
        const kind: u32 = @backingInt(tx.kind);
        out.* = .{
            .from = address(&tx.from),
            .to = if (tx.to) |*to| address(to) else .{},
            .flags = kind | if (tx.to == null) abi.tx_create else 0,
            .gas_limit = gas,
            .nonce = @bitCast(tx.nonce),
            .value = .from(tx.value),
            .max_fee = @bitCast(@as(u128, @truncate(tx.max_fee))),
            .tip = @bitCast(@as(u128, @truncate(tip))),
            .data_off = if (tx.data.len == 0) 0 else @intCast(data),
            .data_len = @intCast(tx.data.len),
            .acl_off = if (tx.access_list.len == 0) 0 else @intCast(aux),
            .reserved = .{ selector(tx.data), 0 },
        };
        if (tx.data.len != 0) {
            const room = job.out.data[data..][0..span(tx.data.len)];
            @memcpy(room[0..tx.data.len], tx.data);
            padZero(room, tx.data.len);
        }
        if (tx.access_list.len != 0) out.acl_words = @intCast(writeList(job.out.aux[aux..], tx.access_list));
    }

    fn refuse(job: *Job, index: usize, reason: Reason) void {
        _ = job.reject.fetchMin(@as(u64, index) << 32 | @backingInt(reason), .monotonic);
    }
};

fn writeList(out: []u32, list: []const types.Access) usize {
    var at: usize = 0;
    for (list) |entry| {
        out[at..][0..5].* = address(&entry.address).w;
        out[at + 5] = @intCast(entry.keys.len);
        at += 6;
        for (entry.keys) |key| {
            out[at..][0..8].* = @bitCast(key);
            at += 8;
        }
    }
    return at;
}

fn rejection(value: u64) ?Reject {
    if (value == none) return null;
    return .{ .tx = @intCast(value >> 32), .reason = @fromBackingInt(@as(u32, @truncate(value))) };
}

/// Single-pass encoding on the caller thread without atomic chunk reservations.
fn encodeSerial(txs: []const types.Transaction, out: Arrays) Encoded {
    var data: usize = data_start;
    var aux: usize = 0;
    var reject: ?Reject = null;
    var wide_gas: ?u32 = null;
    var fits = true;
    var all_plain_xfer = txs.len != 0;
    const limit: u128 = std.math.maxInt(u128);
    for (txs, 0..) |*tx, index| {
        const data_span = span(tx.data.len);
        const aux_words = if (tx.access_list.len == 0) 0 else listWords(tx.access_list);
        const kind: u32 = @backingInt(tx.kind);
        if (tx.to == null or tx.data.len != 0 or tx.access_list.len != 0 or kind > 2) all_plain_xfer = false;
        if (fits and data + data_span <= out.data.len and aux + aux_words <= out.aux.len) {
            const plain = tx.kind == .legacy or tx.kind == .access_list;
            const tip = if (plain) tx.max_fee else tx.priority_fee;
            if (reject == null) {
                if (tx.max_fee > limit) {
                    reject = .{ .tx = @intCast(index), .reason = .max_fee };
                } else if (tip > limit) {
                    reject = .{ .tx = @intCast(index), .reason = .priority_fee };
                }
            }
            const gas = std.math.cast(u32, tx.gas_limit) orelse blk: {
                if (wide_gas == null) wide_gas = @intCast(index);
                break :blk std.math.maxInt(u32);
            };
            out.txs[index] = .{
                .from = address(&tx.from),
                .to = if (tx.to) |*to| address(to) else .{},
                .flags = kind | if (tx.to == null) abi.tx_create else 0,
                .gas_limit = gas,
                .nonce = @bitCast(tx.nonce),
                .value = .from(tx.value),
                .max_fee = @bitCast(@as(u128, @truncate(tx.max_fee))),
                .tip = @bitCast(@as(u128, @truncate(tip))),
                .data_off = if (tx.data.len == 0) 0 else @intCast(data),
                .data_len = @intCast(tx.data.len),
                .acl_off = if (tx.access_list.len == 0) 0 else @intCast(aux),
                .acl_words = @intCast(aux_words),
                .reserved = .{ selector(tx.data), 0 },
            };
            if (tx.data.len != 0) {
                const room = out.data[data..][0..data_span];
                @memcpy(room[0..tx.data.len], tx.data);
                padZero(room, tx.data.len);
            }
            if (tx.access_list.len != 0) _ = writeList(out.aux[aux..], tx.access_list);
        } else {
            fits = false;
        }
        data += data_span;
        aux += aux_words;
    }
    return .{
        .count = @intCast(txs.len),
        .data = data,
        .aux = aux,
        .fits = fits and data <= out.data.len and aux <= out.aux.len,
        .reject = reject,
        .wide_gas = wide_gas,
        .all_plain_xfer = all_plain_xfer,
    };
}

/// Writes the transactions into `out`. When `fits` is false the arenas are too small: grow them to
/// the reported sizes and encode again.
pub fn encode(pool: *threads.Pool, txs: []const types.Transaction, out: Arrays) Encoded {
    @memset(out.data[0..data_start], 0);
    if (!pool.parallelInput(txs.len)) return encodeSerial(txs, out);
    var job: Job = .{ .txs = txs, .out = out, .chunks = .{ .len = txs.len, .step = chunk } };
    pool.run(&job, Job.work);
    const data = job.data.load(.monotonic);
    const aux = job.aux.load(.monotonic);
    const wide = job.wide.load(.monotonic);
    return .{
        .count = @intCast(txs.len),
        .data = data,
        .aux = aux,
        .fits = data <= out.data.len and aux <= out.aux.len,
        .reject = rejection(job.reject.load(.monotonic)),
        .wide_gas = if (wide == none) null else @intCast(wide),
        .all_plain_xfer = txs.len != 0 and !job.non_xfer.load(.monotonic),
    };
}

/// True when every ready ABI transaction is a type 0..2 non-creation with empty calldata/access list.
pub fn isPlainXfer(txs: []const abi.Tx) bool {
    if (txs.len == 0) return false;
    for (txs) |*tx| {
        if ((tx.flags & abi.tx_create) != 0 or (tx.flags & 0xff) > 2 or tx.data_len != 0 or tx.acl_words != 0) {
            return false;
        }
    }
    return true;
}

const Copy = struct {
    const step: usize = 1 << 18;
    from: []const u8,
    to: []u8,
    chunks: threads.Chunks,

    fn work(job: *Copy, _: u32) void {
        while (job.chunks.take()) |r| @memcpy(job.to[r.first..r.last], job.from[r.first..r.last]);
    }
};

/// Copies with all threads when that pays off.
pub fn copy(pool: *threads.Pool, to: []u8, from: []const u8) void {
    var job: Copy = .{ .from = from, .to = to, .chunks = .{ .len = from.len, .step = Copy.step } };
    if (from.len <= 2 * Copy.step) @memcpy(to[0..from.len], from) else pool.run(&job, Copy.work);
}

const Verify = struct {
    txs: []abi.Tx,
    bytes: []const u8,
    data: u64,
    aux: u64,
    chunks: threads.Chunks,
    bad: std.atomic.Value(u64) = .init(none),

    fn work(job: *Verify, _: u32) void {
        while (job.chunks.take()) |range| {
            for (job.txs[range.first..range.last], range.first..) |*tx, index| {
                const data = @as(u64, tx.data_off) + tx.data_len + pad;
                const aux = @as(u64, tx.acl_off) + tx.acl_words;
                if (tx.data_off % 4 == 0 and data <= job.data and aux <= job.aux) {
                    tx.reserved = .{ selector(job.bytes[tx.data_off..][0..tx.data_len]), 0 };
                    continue;
                }
                _ = job.bad.fetchMin(@as(u64, index) << 32 | @backingInt(Reason.layout), .monotonic);
            }
        }
    }
};

/// Checks that ready ABI transactions stay inside `data` bytes and `aux` words, and stores the
/// selectors for the scheduler. The caller promises the 36 zero bytes behind every payload; without
/// them the calldata of a neighbour shows through.
pub fn verify(pool: *threads.Pool, arrays: Arrays, data: u64, aux: u64) ?Reject {
    const txs = arrays.txs;
    var job: Verify = .{
        .txs = txs,
        .bytes = arrays.data,
        .data = @min(data, arrays.data.len),
        .aux = @min(aux, arrays.aux.len),
        .chunks = .{ .len = txs.len, .step = 4096 },
    };
    if (txs.len <= verify_parallel_min or pool.width() == 1) job.work(0) else pool.run(&job, Verify.work);
    return rejection(job.bad.load(.monotonic));
}
