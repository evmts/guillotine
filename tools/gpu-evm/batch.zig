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

/// Optional hash table borrowed from `schedule.Scheduler` so serial encoding can verify sender
/// uniqueness in-register without re-reading `abi.Tx` during scheduling.
pub const SenderProbe = struct {
    cells: []u64,
    generation: *u12,
    keys: *const [4]u64,
    max_txs: u32,
};

const ProbeCell = packed struct(u64) { number: u20, tag: u32, generation: u12 };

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
    /// True when encoding or a full initial schedule proved every sender in `[0..count)` distinct.
    /// Input-only evidence: survives `Engine.reuse` and state loads, never a new encoding.
    unique_senders: bool = false,
    /// True when every transaction is a non-creation call with non-empty calldata targeting the same
    /// contract address and 4-byte calldata selector.
    uniform_call: bool = false,
    /// All calls in this uniform batch carry a complete four-byte selector.
    uniform_min4: bool = false,
    uniform_to: abi.Addr = .{},
    uniform_sel: u32 = 0,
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
    if (room.len > len + pad) room[room.len - 4 ..][0..4].* = @splat(0);
}

fn addrEq(a: *const abi.Addr, b: *const abi.Addr) bool {
    return ((a.w[0] ^ b.w[0]) | (a.w[1] ^ b.w[1]) | (a.w[2] ^ b.w[2]) | (a.w[3] ^ b.w[3]) | (a.w[4] ^ b.w[4])) == 0;
}

fn fold(a: u64, b: u64) u64 {
    const wide = @as(u128, a) * b;
    return @as(u64, @truncate(wide)) ^ @as(u64, @truncate(wide >> 64));
}

fn hashSender(keys: *const [4]u64, addr: *const abi.Addr) u64 {
    const a = @as(u64, addr.w[1]) << 32 | addr.w[0];
    const b = @as(u64, addr.w[3]) << 32 | addr.w[2];
    return fold(fold(a ^ keys[0], b ^ keys[1]) ^ addr.w[4], keys[2] ^ keys[3]);
}

fn probeWindowMask(cells_len: usize, count: usize) usize {
    const need: u32 = @max(@as(u32, @intCast(count)) *| 2, 32);
    const cap = std.math.ceilPowerOfTwo(u32, need) catch return cells_len - 1;
    return @min(cells_len, @as(usize, cap)) - 1;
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
    /// Workers compare against transaction zero, not their own chunk's first transaction.
    uniform_candidate: bool,
    uniform_to: abi.Addr,
    uniform_sel: u32,
    non_uniform: std.atomic.Value(bool) = .init(false),
    short_call: std.atomic.Value(bool) = .init(false),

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
        var uniform = job.uniform_candidate;
        var short = false;
        for (job.txs[first..last], job.out.txs[first..last], first..) |*tx, *out, index| {
            job.one(tx, out, index, data, aux);
            if (uniform) {
                short = short or out.data_len < 4;
                uniform = out.flags & abi.tx_create == 0 and out.data_len != 0 and
                    out.reserved[0] == job.uniform_sel and addrEq(&out.to, &job.uniform_to);
            }
            data += span(tx.data.len);
            aux += out.acl_words;
        }
        if (job.uniform_candidate and !uniform) job.non_uniform.store(true, .monotonic);
        if (short) job.short_call.store(true, .monotonic);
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
/// Plain-transfer batches stream without calldata/ACL/sender-table overhead (GPU `xfer_prepare`
/// verifies unique senders); non-transfer batches optionally fuse in-register sender uniqueness
/// and uniform `(to, selector)` detection into the same pass.
fn encodeSerial(txs: []const types.Transaction, out: Arrays, probe: ?SenderProbe) Encoded {
    const limit_mask: u256 = ~@as(u256, std.math.maxInt(u128));
    var reject: ?Reject = null;
    var wide_gas: ?u32 = null;
    var start: usize = 0;

    // Fast path for plain native-transfer batches: avoids span/ACL/selector/sender-hash work.
    if (txs.len != 0 and txs[0].to != null and txs[0].data.len == 0 and
        txs[0].access_list.len == 0 and @backingInt(txs[0].kind) <= 2 and data_start <= out.data.len)
    {
        const out_txs = out.txs;
        while (start < txs.len) : (start += 1) {
            const tx = &txs[start];
            const kind: u32 = @backingInt(tx.kind);
            const to_opt = tx.to;
            if (to_opt == null or tx.data.len != 0 or tx.access_list.len != 0 or kind > 2) break;
            const tip = if (kind < 2) tx.max_fee else tx.priority_fee;
            if (((tx.max_fee | tip) & limit_mask) != 0 and reject == null) {
                reject = .{
                    .tx = @intCast(start),
                    .reason = if ((tx.max_fee & limit_mask) != 0) .max_fee else .priority_fee,
                };
            }
            const gas: u32 = if (tx.gas_limit <= std.math.maxInt(u32)) @intCast(tx.gas_limit) else blk: {
                if (wide_gas == null) wide_gas = @intCast(start);
                break :blk std.math.maxInt(u32);
            };
            const dst = &out_txs[start];
            dst.from = address(&tx.from);
            dst.to = address(&to_opt.?);
            dst.flags = kind;
            dst.gas_limit = gas;
            dst.nonce = @bitCast(tx.nonce);
            dst.value = .from(tx.value);
            dst.max_fee = @bitCast(@as(u128, @truncate(tx.max_fee)));
            dst.tip = @bitCast(@as(u128, @truncate(tip)));
            dst.data_off = 0;
            dst.data_len = 0;
            dst.acl_off = 0;
            dst.acl_words = 0;
            dst.reserved = .{ 0, 0 };
        }
        if (start == txs.len) {
            return .{
                .count = @intCast(txs.len),
                .data = data_start,
                .aux = 0,
                .fits = true,
                .reject = reject,
                .wide_gas = wide_gas,
                .all_plain_xfer = true,
            };
        }
    }

    var data: usize = data_start;
    var aux: usize = 0;
    var fits = data_start <= out.data.len;
    var all_plain_xfer = start == 0 and txs.len != 0;
    var check_unique = false;
    var probe_cells: []u64 = &.{};
    var probe_keys: *const [4]u64 = undefined;
    var probe_mask: usize = 0;
    var probe_gen: u12 = 0;
    if (start == 0 and txs.len != 0) {
        if (probe) |p| {
            if (txs.len <= p.max_txs) {
                p.generation.* +%= 1;
                if (p.generation.* == 0) {
                    @memset(p.cells, 0);
                    p.generation.* = 1;
                }
                check_unique = true;
                probe_cells = p.cells;
                probe_keys = p.keys;
                probe_mask = probeWindowMask(p.cells.len, txs.len);
                probe_gen = p.generation.*;
            }
        }
    }
    var uniform_call = start == 0 and txs.len != 0 and txs[0].to != null and txs[0].data.len != 0;
    var uniform_min4 = uniform_call;
    var uniform_to: abi.Addr = .{};
    var uniform_sel: u32 = 0;
    const out_txs = out.txs;

    for (txs[start..], start..) |*tx, index| {
        const data_span = span(tx.data.len);
        const aux_words = if (tx.access_list.len == 0) 0 else listWords(tx.access_list);
        const kind: u32 = @backingInt(tx.kind);
        const to_opt = tx.to;
        if (to_opt == null or tx.data.len != 0 or tx.access_list.len != 0 or kind > 2) all_plain_xfer = false;
        if (fits and data + data_span <= out.data.len and aux + aux_words <= out.aux.len) {
            const tip = if (kind < 2) tx.max_fee else tx.priority_fee;
            if (((tx.max_fee | tip) & limit_mask) != 0 and reject == null) {
                reject = .{
                    .tx = @intCast(index),
                    .reason = if ((tx.max_fee & limit_mask) != 0) .max_fee else .priority_fee,
                };
            }
            const gas: u32 = if (tx.gas_limit <= std.math.maxInt(u32)) @intCast(tx.gas_limit) else blk: {
                if (wide_gas == null) wide_gas = @intCast(index);
                break :blk std.math.maxInt(u32);
            };
            const from_addr = address(&tx.from);
            const to_addr = if (to_opt) |*to| address(to) else abi.Addr{};
            const sel = selector(tx.data);
            const dst = &out_txs[index];
            dst.from = from_addr;
            dst.to = to_addr;
            dst.flags = kind | if (to_opt == null) abi.tx_create else 0;
            dst.gas_limit = gas;
            dst.nonce = @bitCast(tx.nonce);
            dst.value = .from(tx.value);
            dst.max_fee = @bitCast(@as(u128, @truncate(tx.max_fee)));
            dst.tip = @bitCast(@as(u128, @truncate(tip)));
            dst.data_off = if (tx.data.len == 0) 0 else @intCast(data);
            dst.data_len = @intCast(tx.data.len);
            dst.acl_off = if (tx.access_list.len == 0) 0 else @intCast(aux);
            dst.acl_words = @intCast(aux_words);
            dst.reserved = .{ sel, 0 };
            if (tx.data.len != 0) {
                const room = out.data[data..][0..data_span];
                @memcpy(room[0..tx.data.len], tx.data);
                padZero(room, tx.data.len);
            }
            if (tx.access_list.len != 0) _ = writeList(out.aux[aux..], tx.access_list);
            if (uniform_call) {
                if (tx.data.len < 4) uniform_min4 = false;
                if (index == 0) {
                    uniform_to = to_addr;
                    uniform_sel = sel;
                } else if (to_opt == null or tx.data.len == 0 or sel != uniform_sel or !addrEq(&to_addr, &uniform_to)) {
                    uniform_call = false;
                }
            }
            if (check_unique) {
                const h = hashSender(probe_keys, &from_addr);
                const tag: u32 = @truncate(h >> 32);
                const mine: ProbeCell = .{ .number = @intCast(index), .tag = tag, .generation = probe_gen };
                var at: usize = @as(usize, @truncate(h)) & probe_mask;
                while (true) {
                    const cell: ProbeCell = @fromBackingInt(probe_cells[at]);
                    if (cell.generation != probe_gen) {
                        probe_cells[at] = @backingInt(mine);
                        break;
                    }
                    if (cell.tag == tag and addrEq(&out_txs[cell.number].from, &from_addr)) {
                        check_unique = false;
                        break;
                    }
                    at = (at + 1) & probe_mask;
                }
            }
        } else {
            fits = false;
            check_unique = false;
            uniform_call = false;
        }
        data += data_span;
        aux += aux_words;
    }
    const ok = fits and data <= out.data.len and aux <= out.aux.len;
    return .{
        .count = @intCast(txs.len),
        .data = data,
        .aux = aux,
        .fits = ok,
        .reject = reject,
        .wide_gas = wide_gas,
        .all_plain_xfer = all_plain_xfer,
        .unique_senders = ok and check_unique,
        .uniform_call = ok and uniform_call,
        .uniform_min4 = ok and uniform_call and uniform_min4,
        .uniform_to = uniform_to,
        .uniform_sel = uniform_sel,
    };
}

/// Writes the transactions into `out`. When `fits` is false the arenas are too small: grow them to
/// the reported sizes and encode again.
pub fn encode(pool: *threads.Pool, txs: []const types.Transaction, out: Arrays) Encoded {
    return encodeWithProbe(pool, txs, out, null);
}

/// Like `encode`, optionally fusing sender-uniqueness checking using `probe` on the serial path.
pub fn encodeWithProbe(pool: *threads.Pool, txs: []const types.Transaction, out: Arrays, probe: ?SenderProbe) Encoded {
    @memset(out.data[0..data_start], 0);
    if (!pool.parallelInput(txs.len)) return encodeSerial(txs, out, probe);
    // The parallel path has at least one transaction. Summaries are published only if all
    // chunks fit; sender uniqueness is learned later from the complete initial schedule.
    var job: Job = .{
        .txs = txs,
        .out = out,
        .chunks = .{ .len = txs.len, .step = chunk },
        .uniform_candidate = txs[0].to != null and txs[0].data.len != 0,
        .uniform_to = if (txs[0].to) |*to| address(to) else .{},
        .uniform_sel = selector(txs[0].data),
    };
    pool.run(&job, Job.work);
    const data = job.data.load(.monotonic);
    const aux = job.aux.load(.monotonic);
    const wide = job.wide.load(.monotonic);
    const fits = data <= out.data.len and aux <= out.aux.len;
    const uniform = fits and job.uniform_candidate and !job.non_uniform.load(.monotonic);
    return .{
        .count = @intCast(txs.len),
        .data = data,
        .aux = aux,
        .fits = fits,
        .reject = rejection(job.reject.load(.monotonic)),
        .wide_gas = if (wide == none) null else @intCast(wide),
        .all_plain_xfer = txs.len != 0 and !job.non_xfer.load(.monotonic),
        .uniform_call = uniform,
        .uniform_min4 = uniform and !job.short_call.load(.monotonic),
        .uniform_to = job.uniform_to,
        .uniform_sel = job.uniform_sel,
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
