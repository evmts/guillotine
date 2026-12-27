//! Exercise the exact production gas module and Voltaire fork identifiers.
//! Run with the module mapping in scripts/opcodes/README.md.
const std = @import("std");
const Fork = @import("voltaire").Hardfork;
const gas = @import("gas");

const Rules = struct {
    read: u64,
    net: bool = false,
    cold: u64 = 0,
    credit: i64 = 15000,
    sentry: bool = false,
    shifts: bool = false,
};

fn rules(fork: Fork) Rules {
    return switch (fork) {
        .FRONTIER, .HOMESTEAD, .DAO => .{ .read = 50 },
        .TANGERINE_WHISTLE, .SPURIOUS_DRAGON, .BYZANTIUM => .{ .read = 200 },
        .CONSTANTINOPLE => .{ .read = 200, .net = true, .shifts = true },
        .PETERSBURG => .{ .read = 200, .shifts = true },
        .ISTANBUL, .MUIR_GLACIER => .{ .read = 800, .net = true, .sentry = true, .shifts = true },
        .BERLIN => .{ .read = 100, .net = true, .cold = 2100, .sentry = true, .shifts = true },
        .LONDON, .ARROW_GLACIER, .GRAY_GLACIER, .MERGE, .SHANGHAI, .CANCUN, .PRAGUE, .OSAKA => .{ .read = 100, .net = true, .cold = 2100, .credit = 4800, .sentry = true, .shifts = true },
        else => unreachable, // EIP-8037 uses a separate state gas reservoir.
    };
}

// Classify like an EVMC host using complete words. In particular, nonzero
// values sharing their low 64 bits can still be different.
fn status(a: u256, b: u256, c: u256) c_int {
    if (b == c) return 0;
    if (a == b) return if (a == 0) 1 else if (c == 0) 2 else 3;
    if (a == c) return if (a == 0) 7 else if (b == 0) 6 else 8;
    return if (b == 0) 4 else if (a != 0 and c == 0) 5 else 0;
}

fn price(r: Rules, a: u256, b: u256, c: u256, cold: bool) gas.SstoreCost {
    if (!r.net) return .{
        .gas = if (b == 0 and c != 0) 20000 else 5000,
        .refund = if (b != 0 and c == 0) 15000 else 0,
    };
    const reset = if (a == 0) @as(u64, 20000) else 5000 - r.cold;
    const clean = a == b and b != c;
    const restore = a != b and a == c;
    const before: i64 = if (a != 0 and b == 0) r.credit else 0;
    const after: i64 = if (a != 0 and c == 0) r.credit else 0;
    const restored: i64 = if (restore) @intCast(reset - r.read) else 0;
    return .{
        .gas = (if (clean) reset else r.read) + (if (cold) r.cold else 0),
        .refund = after - before + restored,
    };
}

fn compare(comptime fork: Fork, a: u256, b: u256, c: u256, cold: bool) !gas.SstoreCost {
    const expected = price(rules(fork), a, b, c, cold);
    const actual = gas.sstoreCostFor(fork, .{ .original = a, .current = b, .new = c, .is_cold = cold });
    if (!std.meta.eql(expected, actual)) return error.SstorePrice;
    const external = gas.sstoreCostForEvmcStatus(fork, status(a, b, c), cold) orelse return error.StatusMissing;
    if (!std.meta.eql(expected, external)) return error.StatusPrice;
    if (!cold and (b == 0) == (c == 0)) {
        const fast = gas.sstoreCostWarmInplace(fork, a, b, c);
        if (!std.meta.eql(expected, fast)) return error.WarmFastPath;
    }
    return actual;
}

fn check(comptime fork: Fork, rng: std.Random) !void {
    const r = rules(fork);
    if (gas.staticGas(fork, 0x54, 100) != r.read) return error.SloadPrice;
    if (gas.hasAccessLists(fork) != (r.cold != 0)) return error.ColdAccess;
    if (gas.sstoreHasSentry(fork) != r.sentry) return error.Sentry;
    for ([_]u8{ 0x1b, 0x1c, 0x1d }) |op| {
        if (gas.isOpcodeDefined(fork, op) != r.shifts) return error.ShiftActivation;
    }
    const london = r.credit == 4800;
    if (gas.selfdestructRefund(fork) != (if (london) @as(u64, 0) else 24000)) return error.Destruction;
    for ([_]c_int{ -1, 9, std.math.minInt(c_int), std.math.maxInt(c_int) }) |invalid| {
        if (gas.sstoreCostForEvmcStatus(fork, invalid, true) != null) return error.InvalidStatus;
    }
    const words = [_]u256{ 0, 1, (1 << 255) + 1, std.math.maxInt(u256) };
    for (words) |a| {
        for (words) |b| {
            for (words) |c| {
                _ = try compare(fork, a, b, c, false);
                _ = try compare(fork, a, b, c, true);
            }
        }
    }
    for (0..512) |_| {
        const initial: u256 = if (rng.boolean()) rng.int(u256) else 0;
        var current = initial;
        var spent: u64 = 21000;
        var balance: i64 = 0;
        for (0..16) |i| {
            const next: u256 = switch (rng.int(u2)) {
                0 => 0,
                1 => initial,
                2 => current,
                3 => rng.int(u256),
            };
            const step = try compare(fork, initial, current, next, i == 0);
            balance += step.refund;
            if (balance < 0) return error.NegativeRefund;
            spent += step.gas + 6;
            current = next;
        }
        const settled = gas.settleGas(1000000, 1000000 - spent, @intCast(balance), 0, london);
        const allowed = @min(@as(u64, @intCast(balance)), spent / (if (london) @as(u64, 5) else 2));
        if (settled.gas_used != spent - allowed or settled.refund != allowed) return error.Settlement;
    }
}

pub fn main() !void {
    var prng = std.Random.DefaultPrng.init(0x771_770_768);
    inline for (comptime std.meta.tags(Fork)) |fork| {
        if (comptime !fork.isAtLeast(.AMSTERDAM)) try check(fork, prng.random());
    }
}
