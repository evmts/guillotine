//! Transactions that fail in every way the EVM knows, next to a few that recover or succeed.
const std = @import("std");
const world = @import("world.zig");
const tokens = @import("tokens.zig");
const code = @import("code.zig");
const calldata = @import("calldata.zig");
const payments = @import("payments.zig");
const Batch = @import("batch.zig").Batch;
const World = world.World;
const word = world.word;

/// What happens at the deepest level of Abyss.sol.
const Mode = enum(u8) {
    finish = 0,
    revert_data = 1,
    revert_empty = 2,
    panic = 3,
    invalid = 4,
    endless_loop = 5,
    memory = 6,
    stack_underflow = 7,
    bad_jump = 8,
    undefined_opcode = 9,
    returndata = 10,
    stack_overflow = 11,

    /// The failure ends the whole transaction when no call frame lies in between.
    fn halts(self: Mode) bool {
        return self == .invalid or self == .endless_loop or self == .memory;
    }
};

/// 40 % nested calls that fail at depth 0 to 6 and unwind completely, 20 % where an outer level
/// catches the failure, 10 % that succeed, 15 % token transfers above the balance, 10 % token
/// transfers without enough gas and 5 % invalid transactions (nonce gap). All senders differ and
/// nothing conflicts. Every level writes one slot, so each failure has state to roll back.
pub const Failing = struct {
    abyss: *world.Contract,
    token: tokens.Token,

    pub fn init(w: *World) !*Failing {
        const self = try w.arena.create(Failing);
        self.* = .{
            .abyss = try w.deploy(world.named("Abyss", 0), try tokens.shared(w, code.local(.Abyss))),
            .token = try tokens.token(w, 0, w.users[1].address),
        };
        _ = try w.deploy(
            world.literal("7a00000000000000000000000000000000000a9d"),
            try tokens.shared(w, code.local(.Trap)),
        );
        try payments.fund(w, self.token, world.ether);
        return self;
    }

    pub fn emit(self: *Failing, b: *Batch) !void {
        const w = b.world;
        const mode: Mode = @fromBackingInt(@as(u8, @intCast(1 + w.below(11))));
        const depth = w.below(7);
        switch (w.below(100)) {
            0...39 => try self.dive(b, depth, mode, depth),
            40...59 => try self.dive(b, 1 + depth, mode, w.below(1 + depth)),
            60...69 => try self.dive(b, depth, .finish, depth),
            70...84 => try self.poor(b),
            85...94 => try self.starved(b),
            else => try self.gap(b),
        }
    }

    /// `caught` is the level that swallows the failure; `depth` or more means nobody does.
    pub fn dive(self: *Failing, b: *Batch, depth: u64, mode: Mode, caught: u64) !void {
        const user = b.world.turn();
        const mark = 1 + b.world.below(1 << 60);
        const words = [_]u256{ depth, 0, @backingInt(mode), caught, mark };
        const data = try calldata.call(b.arena, "dive(uint256,uint256,uint256,uint256,uint256)", &words);
        const ok = mode == .finish or caught < depth;
        const halted = depth == 0 and mode.halts();
        const label = if (mode == .finish) "nested success" else if (ok) "caught failure" else "nested failure";
        try b.send(label, user, self.abyss.address, .{
            .gas = 150_000 + 40_000 * depth,
            .data = data,
            .expect = if (ok) .success else if (halted) .halt else .revert,
        });
        if (!ok) return;
        const last = if (mode == .finish) depth else caught;
        for (0..last + 1) |level| {
            const slot = world.mapped2(0, word(b.world.users[user].address), level);
            try self.abyss.set(slot, mark);
        }
    }

    fn poor(self: *Failing, b: *Batch) !void {
        const data = try tokens.transferData(b.arena, payments.recipient(b.world, 20), 1_000_000 * world.ether);
        const args: @import("batch.zig").Send = .{ .gas = 100_000, .data = data, .expect = .revert };
        try b.send("transfer above balance", b.world.turn(), self.token.address(), args);
    }

    fn starved(self: *Failing, b: *Batch) !void {
        const data = try tokens.transferData(b.arena, payments.recipient(b.world, 20), 1);
        const args: @import("batch.zig").Send = .{ .gas = 28_000, .data = data, .expect = .halt };
        try b.send("transfer out of gas", b.world.turn(), self.token.address(), args);
    }

    fn gap(self: *Failing, b: *Batch) !void {
        const data = try tokens.transferData(b.arena, payments.recipient(b.world, 20), 1);
        const args: @import("batch.zig").Send = .{ .gas = 100_000, .data = data, .expect = .invalid, .nonce_error = 1 };
        try b.send("nonce gap", b.world.turn(), self.token.address(), args);
    }
};
