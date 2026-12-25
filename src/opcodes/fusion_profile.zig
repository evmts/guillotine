//! Comptime bitmask (`FusionMask`) and profile presets selecting enabled synthetic superinstructions.
const std = @import("std");
const OpcodeSynthetic = @import("opcode_synthetic.zig").OpcodeSynthetic;

/// Each selectable bit names the synthetic handler it admits, including its operand width.
pub const FusionMask = struct {
    // Synthetic opcode bytes are stable IDs even when new tags are inserted.
    bits: u256 = 0,

    pub const empty: FusionMask = .{};
    pub const full = initMany(std.meta.tags(OpcodeSynthetic));

    /// The original 66 pre-optimization Tier 1 fusions (preserved for A/B baselines and regression tests).
    pub const legacy_mask = initMany(&.{
        .PUSH_ADD_INLINE,          .PUSH_SUB_INLINE,       .PUSH_MUL_INLINE,           .PUSH_DIV_INLINE,
        .PUSH_AND_INLINE,          .PUSH_OR_INLINE,        .PUSH_XOR_INLINE,           .AND_MASK160,
        .PUSH_SHL_INLINE,          .PUSH_SHR_INLINE,       .PUSH_SAR_INLINE,           .PUSH_MLOAD_INLINE,
        .PUSH_MSTORE_INLINE,       .PUSH_MSTORE8_INLINE,   .PUSH_MEMORY_OUT_OF_BOUNDS, .JUMP_TO_STATIC_LOCATION,
        .JUMPI_TO_STATIC_LOCATION, .ISZERO_JUMPI,          .EQ_JUMPI,                  .LT_JUMPI,
        .GT_JUMPI,                 .NOT_EQ_JUMPI,          .LT_ISZERO_JUMPI,           .GT_ISZERO_JUMPI,
        .DUP1_ISZERO_JUMPI,        .DUPN_ISZERO_JUMPI,     .PUSH_ADD_DUP1_INLINE,      .PUSH_SWAP1_SUB_INLINE,
        .PUSH_SWAP1_DIV_INLINE,    .PUSH_SWAP1_MOD_INLINE, .COUNTDOWN_JUMPI,           .SWAP1_POP,
        .SWAP2_POP,                .POP2,                  .POP3,                      .DUP_ADD,
        .DUP2_MSTORE,              .ADD_MSTORE,            .PUSH_PUSH_INLINE,          .CONST_FOLD3_INLINE,
        .CONST_FOLD3_WIDE,         .ISZERO_ISZERO,         .PUSH_ADD_LIMBS2,           .PUSH_SUB_LIMBS2,
        .PUSH_MUL_LIMBS2,          .PUSH_DIV_LIMBS2,       .PUSH_AND_LIMBS2,           .PUSH_OR_LIMBS2,
        .PUSH_XOR_LIMBS2,          .PUSH_ADD_DUP1_LIMBS2,  .PUSH_ADD_LIMBS3,           .PUSH_SUB_LIMBS3,
        .PUSH_MUL_LIMBS3,          .PUSH_DIV_LIMBS3,       .PUSH_AND_LIMBS3,           .PUSH_OR_LIMBS3,
        .PUSH_XOR_LIMBS3,          .PUSH_ADD_DUP1_LIMBS3,  .PUSH_ADD_LIMBS4,           .PUSH_SUB_LIMBS4,
        .PUSH_MUL_LIMBS4,          .PUSH_DIV_LIMBS4,       .PUSH_AND_LIMBS4,           .PUSH_OR_LIMBS4,
        .PUSH_XOR_LIMBS4,          .PUSH_ADD_DUP1_LIMBS4,
    });

    /// Empirically optimized 32-fusion Tier 1 set (25 pruned high-ROI existing + 7 mainnet-mined
    /// superinstructions), selected via 5,000-block dynamic tracing, Resolution IV fractional factorial
    /// screening, and paired core-swapped A/B confirmation across 2,000 OOS mainnet blocks & 9 chains.
    pub const optimized_mask = initMany(&.{
        // Static control flow (2)
        .JUMP_TO_STATIC_LOCATION, .JUMPI_TO_STATIC_LOCATION,
        // Compare / zero conditional static jumps (7)
        .ISZERO_JUMPI,            .EQ_JUMPI,
        .LT_JUMPI,                .GT_JUMPI,
        .LT_ISZERO_JUMPI,         .GT_ISZERO_JUMPI,
        .DUP1_ISZERO_JUMPI,
        // Stack & memory superinstructions (8)
              .DUP_ADD,
        .DUP2_MSTORE,             .ADD_MSTORE,
        .SWAP1_POP,               .SWAP2_POP,
        .POP2,                    .POP3,
        .ISZERO_ISZERO,
        // Bitwise shifts & address mask (4)
                  .PUSH_SHL_INLINE,
        .PUSH_SHR_INLINE,         .PUSH_SAR_INLINE,
        .AND_MASK160,
        // Hot inline PUSH+op handlers (4)
                    .PUSH_ADD_INLINE,
        .PUSH_MLOAD_INLINE,       .PUSH_MSTORE_INLINE,
        .PUSH_AND_INLINE,
        // Mainnet-mined Wave 5 superinstructions (7)
                .DUP1_PUSH_EQ_JUMPI,
        .PUSH_DUP2_INLINE,        .PUSH_DUP1_INLINE,
        .CONST_FOLD5_AND_MASK160, .CONST_FOLD5_WIDE,
        .DUP_AND,                 .SWAP2_SWAP1,
        // Repeated same-depth DUPn + arithmetic/bitwise runs (7)
        .DUP_ADD_REPEAT,          .DUP_MUL_REPEAT,
        .DUP_SUB_REPEAT,          .DUP_AND_REPEAT,
        .DUP_OR_REPEAT,           .DUP_XOR_REPEAT,
        .DUP_SWAP1_SUB_REPEAT,
    });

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

    pub fn enableRuntime(self: *FusionMask, tag: OpcodeSynthetic) void {
        self.enable(tag);
    }
};

pub fn parseMaskRuntime(names: []const u8) !FusionMask {
    if (std.mem.eql(u8, names, "default") or std.mem.eql(u8, names, "optimized")) return FusionMask.optimized_mask;
    if (std.mem.eql(u8, names, "legacy")) return FusionMask.legacy_mask;
    if (std.mem.eql(u8, names, "all")) return .full;
    if (std.mem.eql(u8, names, "none") or names.len == 0) return .empty;
    var mask: FusionMask = .empty;
    var parts = std.mem.splitScalar(u8, names, ',');
    while (parts.next()) |name| {
        if (name.len == 0) continue;
        const tag = std.meta.stringToEnum(OpcodeSynthetic, name) orelse return error.UnknownFusion;
        mask.enable(tag);
    }
    return mask;
}

pub fn parseMask(comptime names: []const u8) FusionMask {
    @setEvalBranchQuota(2_000_000);
    if (std.mem.eql(u8, names, "default") or std.mem.eql(u8, names, "optimized")) return FusionMask.optimized_mask;
    if (std.mem.eql(u8, names, "legacy")) return FusionMask.legacy_mask;
    if (std.mem.eql(u8, names, "all")) return .full;
    if (std.mem.eql(u8, names, "none")) return .empty;
    var mask: FusionMask = .empty;
    var parts = std.mem.splitScalar(u8, names, ',');
    while (parts.next()) |name| {
        if (name.len == 0) continue;
        var matched: ?OpcodeSynthetic = null;
        inline for (std.meta.tags(OpcodeSynthetic)) |tag| {
            if (std.mem.eql(u8, @tagName(tag), name)) {
                matched = tag;
                break;
            }
        }
        const tag = matched orelse @compileError("unknown fusion: " ++ name);
        mask.enable(tag);
    }
    return mask;
}

pub const FusionProfile = struct {
    mask: FusionMask = FusionMask.optimized_mask,
    tier0_jumps: bool = true,
    prefer_add_dup1: bool = false,

    /// Default production profile across Ethereum mainnet and all configured EVM chains (32 fusions).
    pub const default: FusionProfile = .{
        .mask = FusionMask.optimized_mask,
        .tier0_jumps = true,
        .prefer_add_dup1 = false,
    };
    /// Pre-optimization 66-fusion baseline (for reproducible A/B comparisons).
    pub const legacy: FusionProfile = .{
        .mask = FusionMask.legacy_mask,
        .tier0_jumps = true,
        .prefer_add_dup1 = true,
    };
    /// Every selectable synthetic handler enabled (73 fusions; used by exhaustive fusion/fuzz tests).
    pub const all: FusionProfile = .{
        .mask = FusionMask.full,
        .tier0_jumps = true,
        .prefer_add_dup1 = true,
    };
    pub const off: FusionProfile = .{ .mask = FusionMask.empty, .tier0_jumps = false, .prefer_add_dup1 = false };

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

    pub fn hasRuntime(self: FusionProfile, tag: OpcodeSynthetic) bool {
        return self.mask.contains(tag);
    }

    pub fn widthsRuntime(self: FusionProfile, family: Family) u4 {
        var flags: u4 = 0;
        for (0..4) |i| {
            if (self.mask.contains(variant(family, @intCast(i + 1)))) flags |= @as(u4, 1) << @intCast(i);
        }
        return flags;
    }

    pub fn acceptsRuntime(self: FusionProfile, family: Family, value: u256) bool {
        const enabled = self.widthsRuntime(family);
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
