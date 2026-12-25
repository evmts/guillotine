//! Device tests of shaders/lane.h, state.h and tx.h against a model of hash maps and snapshots.
//!
//!     dev.sh test tests/txstate.zig shaders/state_unit.metal
//!
//! A failure prints the seed, the group, the transaction and the operation.
const std = @import("std");
const gpu = @import("gpu");
const model = @import("txstate_model.zig");
const gen = @import("txstate_gen.zig");
const device = @import("txstate_device.zig");
const compare = @import("txstate_compare.zig");

const seeds = [_]u64{ 0x7478737461746531, 0x7478737461746532, 0x7478737461746533, 0x7478737461746534 };

fn randomEnv(r: std.Random) model.Env {
    return .{
        .fork = r.uintLessThan(u32, 3),
        .base_fee = switch (r.uintLessThan(u32, 4)) {
            0 => 0,
            1 => 7,
            2 => (1 << 96) + 5,
            else => std.math.maxInt(u128) - 50,
        },
        .block_gas = if (r.boolean()) 30_000_000 else 36_000_000,
        .coinbase = r.int(u160),
        .serial = r.uintLessThan(u32, 3) == 0,
    };
}

fn round(h: *device.Harness, seed: u64, shape: gen.Shape, caps: device.Caps, retries: bool) !compare.Result {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var g: gen.Gen = try .init(arena, r, shape, randomEnv(r));
    const batch = try g.batch();
    var run = try h.execute(arena, batch, caps, seed);
    defer run.deinit();
    return compare.check(arena, &run, batch, seed, retries);
}

test "random scripts" {
    var h = try device.Harness.init();
    defer h.deinit();
    var payers: u32 = 0;
    var rounded: u32 = 0;
    for (seeds) |seed| {
        for (0..8) |n| {
            const result = try round(&h, seed +% n *% 0x9e3779b97f4a7c15, .{}, .{}, false);
            payers += result.payers;
            rounded += result.rounded;
        }
    }
    try std.testing.expect(rounded > 50 and payers > rounded);
}
