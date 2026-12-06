//! Comptime bitmask (`FusionMask`) and profile presets selecting enabled synthetic superinstructions.
const std = @import("std");
const OpcodeSynthetic = @import("opcode_synthetic.zig").OpcodeSynthetic;

/// Each selectable bit names the synthetic handler it admits, including its operand width.
pub const FusionMask = struct {
    // Synthetic opcode bytes are stable IDs even when new tags are inserted.
    bits: u256 = 0,

    pub const empty: FusionMask = .{};
    pub const full = initMany(std.meta.tags(OpcodeSynthetic));

    pub fn initMany(comptime tags: []const OpcodeSynthetic) FusionMask {
        var mask: FusionMask = .empty;
        for (tags) |tag| mask.enable(tag);
        return mask;
    }

    pub fn initOne(comptime tag: OpcodeSynthetic) FusionMask {
        return initMany(&.{tag});
    }

    fn enable(self: *FusionMask, tag: OpcodeSynthetic) void {
        if (tag != .BLOCK_BEGIN and tag != .INVALID_JUMP_TARGET)
            self.bits |= @as(u256, 1) << @backingInt(tag);
    }

    pub fn contains(self: FusionMask, tag: OpcodeSynthetic) bool {
        return (self.bits >> @backingInt(tag)) & 1 != 0;
    }
};

pub fn parseMask(comptime names: []const u8) FusionMask {
    @setEvalBranchQuota(100_000);
    if (std.mem.eql(u8, names, "all")) return .full;
    if (std.mem.eql(u8, names, "none")) return .empty;
    var mask: FusionMask = .empty;
    var parts = std.mem.splitScalar(u8, names, ',');
    while (parts.next()) |name| {
        const tag = std.meta.stringToEnum(OpcodeSynthetic, name) orelse @compileError("unknown fusion: " ++ name);
        mask.enable(tag);
    }
    return mask;
}

pub const FusionProfile = struct {
    mask: FusionMask = FusionMask.full,
    tier0_jumps: bool = true,
    prefer_add_dup1: bool = true,

    pub const legacy: FusionProfile = .{};
    pub const off: FusionProfile = .{ .mask = FusionMask.empty, .tier0_jumps = false };

    pub inline fn has(comptime self: FusionProfile, comptime tag: OpcodeSynthetic) bool {
        return comptime self.mask.contains(tag);
    }

    pub fn widths(comptime self: FusionProfile, comptime family: Family) u4 {
        @setEvalBranchQuota(20_000);
        var flags: u4 = 0;
        for (0..4) |i| {
            if (self.mask.contains(variant(family, @intCast(i + 1)))) flags |= @as(u4, 1) << @intCast(i);
        }
        return flags;
    }

    pub inline fn accepts(comptime self: FusionProfile, comptime family: Family, value: u256) bool {
        const enabled = comptime self.widths(family);
        if (enabled == 15) return true;
        if (enabled == 0) return false;
        const index: u2 = @intCast((255 - @as(u16, @min(255, @clz(value)))) / 64);
        return enabled & (@as(u4, 1) << index) != 0;
    }
};
pub const Family = enum {
    push_add,
    push_mul,
    push_sub,
    push_div,
    push_and,
    push_or,
    push_xor,
    push_add_dup1,
};

pub fn variant(fusion_type: Family, limbs: u8) OpcodeSynthetic {
    const variants: [4]OpcodeSynthetic = switch (fusion_type) {
        .push_add => .{ .PUSH_ADD_INLINE, .PUSH_ADD_LIMBS2, .PUSH_ADD_LIMBS3, .PUSH_ADD_LIMBS4 },
        .push_mul => .{ .PUSH_MUL_INLINE, .PUSH_MUL_LIMBS2, .PUSH_MUL_LIMBS3, .PUSH_MUL_LIMBS4 },
        .push_sub => .{ .PUSH_SUB_INLINE, .PUSH_SUB_LIMBS2, .PUSH_SUB_LIMBS3, .PUSH_SUB_LIMBS4 },
        .push_div => .{ .PUSH_DIV_INLINE, .PUSH_DIV_LIMBS2, .PUSH_DIV_LIMBS3, .PUSH_DIV_LIMBS4 },
        .push_and => .{ .PUSH_AND_INLINE, .PUSH_AND_LIMBS2, .PUSH_AND_LIMBS3, .PUSH_AND_LIMBS4 },
        .push_or => .{ .PUSH_OR_INLINE, .PUSH_OR_LIMBS2, .PUSH_OR_LIMBS3, .PUSH_OR_LIMBS4 },
        .push_xor => .{ .PUSH_XOR_INLINE, .PUSH_XOR_LIMBS2, .PUSH_XOR_LIMBS3, .PUSH_XOR_LIMBS4 },
        .push_add_dup1 => .{
            .PUSH_ADD_DUP1_INLINE,
            .PUSH_ADD_DUP1_LIMBS2,
            .PUSH_ADD_DUP1_LIMBS3,
            .PUSH_ADD_DUP1_LIMBS4,
        },
    };
    return variants[std.math.clamp(limbs, 1, 4) - 1];
}
