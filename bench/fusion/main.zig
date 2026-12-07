//! Exact Zig offline fusion rematcher, dynamic Tier-1 census analyzer, and n-gram miner.
//!
//! Reads compact binary traces (`FT01`) dumped by `guillotine-bench-blocks --dump-fusion-trace`
//! (built with `-Devm-fusion-trace=true`) and mirrors `Bytecode.fusionAt` + `Dispatch.quickPlainTables`
//! with a runtime `FusionProfile` so thousands of masks can be evaluated exactly in milliseconds.
//!
//! Subcommands:
//!   fusion-sim census <trace.ft> [more.ft ...] [--mask all|none|TAG,...]
//!   fusion-sim eval   <trace.ft...> --masks <jsonl_or_lines>
//!   fusion-sim mine   <trace.ft...> [--mask all|...] [--top 60]
//!   fusion-sim interactions <trace.ft...>
const std = @import("std");
const evm = @import("guillotine");
const FusionProfile = evm.FusionProfile;
const FusionMask = evm.FusionMask;
const fusion_profile_mod = evm.opcodes_fusion_profile;
const OpcodeSynthetic = evm.OpcodeSynthetic.OpcodeSynthetic;
const Opcode = evm.Opcode;

const BlockRec = struct {
    code_id: u32,
    entry_pc: u32,
    end_pc: u32,
    emits: u64,
    tier1_entries: u64,
};

const TraceData = struct {
    codes: [][]u8,
    blocks: []BlockRec,

    fn deinit(self: *TraceData, allocator: std.mem.Allocator) void {
        for (self.codes) |c| allocator.free(c);
        allocator.free(self.codes);
        allocator.free(self.blocks);
    }
};

fn loadTraces(allocator: std.mem.Allocator, io: std.Io, paths: []const []const u8) !TraceData {
    var code_by_hash = std.AutoHashMapUnmanaged([32]u8, u32).empty;
    defer code_by_hash.deinit(allocator);
    var codes = std.ArrayListUnmanaged([]u8).empty;
    errdefer {
        for (codes.items) |c| allocator.free(c);
        codes.deinit(allocator);
    }
    const BlockKey = struct { code_id: u32, entry_pc: u32 };
    var block_idx = std.AutoHashMapUnmanaged(BlockKey, usize).empty;
    defer block_idx.deinit(allocator);
    var blocks = std.ArrayListUnmanaged(BlockRec).empty;
    errdefer blocks.deinit(allocator);

    for (paths) |path| {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024 * 1024));
        defer allocator.free(raw);
        if (raw.len < 12 or !std.mem.eql(u8, raw[0..4], "FT01")) return error.InvalidTraceMagic;
        const code_count = std.mem.readInt(u32, raw[4..8], .little);
        const block_count = std.mem.readInt(u32, raw[8..12], .little);
        var pos: usize = 12;

        const id_map = try allocator.alloc(u32, code_count);
        defer allocator.free(id_map);

        for (0..code_count) |ci| {
            if (pos + 4 > raw.len) return error.TruncatedTrace;
            const clen = std.mem.readInt(u32, raw[pos..][0..4], .little);
            pos += 4;
            if (pos + clen > raw.len) return error.TruncatedTrace;
            const slice = raw[pos .. pos + clen];
            pos += clen;

            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(slice, &hash, .{});
            if (code_by_hash.get(hash)) |existing| {
                id_map[ci] = existing;
            } else {
                const copy = try allocator.dupe(u8, slice);
                const new_id: u32 = @intCast(codes.items.len);
                try codes.append(allocator, copy);
                try code_by_hash.put(allocator, hash, new_id);
                id_map[ci] = new_id;
            }
        }

        for (0..block_count) |_| {
            if (pos + 28 > raw.len) return error.TruncatedTrace;
            const old_cid = std.mem.readInt(u32, raw[pos..][0..4], .little);
            const entry_pc = std.mem.readInt(u32, raw[pos + 4 ..][0..4], .little);
            const end_pc = std.mem.readInt(u32, raw[pos + 8 ..][0..4], .little);
            const emits = std.mem.readInt(u64, raw[pos + 12 ..][0..8], .little);
            const entries = std.mem.readInt(u64, raw[pos + 20 ..][0..8], .little);
            pos += 28;
            if (old_cid >= code_count) return error.InvalidCodeId;
            const cid = id_map[old_cid];
            const key = BlockKey{ .code_id = cid, .entry_pc = entry_pc };
            if (block_idx.get(key)) |idx| {
                blocks.items[idx].emits += emits;
                blocks.items[idx].tier1_entries += entries;
                if (end_pc > blocks.items[idx].end_pc) blocks.items[idx].end_pc = end_pc;
            } else {
                const idx = blocks.items.len;
                try blocks.append(allocator, .{
                    .code_id = cid,
                    .entry_pc = entry_pc,
                    .end_pc = end_pc,
                    .emits = emits,
                    .tier1_entries = entries,
                });
                try block_idx.put(allocator, key, idx);
            }
        }
    }

    return .{
        .codes = try codes.toOwnedSlice(allocator),
        .blocks = try blocks.toOwnedSlice(allocator),
    };
}

// ============================================================================
// Exact Runtime Mirror of Bytecode.fusionAt + Dispatch.quickPlainTables (Osaka)
// ============================================================================

const address_mask: u256 = std.math.maxInt(u160);

fn fusablePushSize(op: u8) ?u8 {
    if (op == 0x5F) return 0; // PUSH0 (Shanghai+)
    if (op >= 0x60 and op <= 0x7F) return op - 0x5F;
    return null;
}

fn pushValueIn(code: []const u8, push_pc: usize, size: usize) u256 {
    if (size == 0) return 0;
    const first = push_pc + 1;
    var val: u256 = 0;
    for (0..size) |i| {
        const b: u8 = if (first + i < code.len) code[first + i] else 0;
        val = (val << 8) | b;
    }
    return val;
}

fn operandLimbCount(value: u256) u8 {
    if (value <= std.math.maxInt(u64)) return 1;
    if (value <= std.math.maxInt(u128)) return 2;
    if (value <= std.math.maxInt(u192)) return 3;
    return 4;
}

fn staticJumpiAfter(code: []const u8, pc: usize) ?struct { target: u256, end_pc: usize } {
    const push_pc = pc + 1;
    if (push_pc >= code.len) return null;
    const push_size = fusablePushSize(code[push_pc]) orelse return null;
    const jumpi_pc = push_pc + 1 + @as(usize, push_size);
    if (jumpi_pc >= code.len or code[jumpi_pc] != 0x57) return null;
    return .{ .target = pushValueIn(code, push_pc, push_size), .end_pc = jumpi_pc + 1 };
}

fn fusesAfterPush(profile: FusionProfile, push_size: u8, op: u8) bool {
    return switch (op) {
        0x01 => profile.widthsRuntime(.push_add) != 0 or profile.widthsRuntime(.push_add_dup1) != 0,
        0x02 => profile.widthsRuntime(.push_mul) != 0,
        0x03 => profile.widthsRuntime(.push_sub) != 0,
        0x04 => profile.widthsRuntime(.push_div) != 0,
        0x16 => profile.widthsRuntime(.push_and) != 0 or profile.hasRuntime(.AND_MASK160),
        0x17 => profile.widthsRuntime(.push_or) != 0,
        0x18 => profile.widthsRuntime(.push_xor) != 0,
        0x51 => profile.hasRuntime(.PUSH_MLOAD_INLINE) or profile.hasRuntime(.PUSH_MEMORY_OUT_OF_BOUNDS),
        0x52 => profile.hasRuntime(.PUSH_MSTORE_INLINE) or profile.hasRuntime(.PUSH_MEMORY_OUT_OF_BOUNDS),
        0x53 => profile.hasRuntime(.PUSH_MSTORE8_INLINE) or profile.hasRuntime(.PUSH_MEMORY_OUT_OF_BOUNDS),
        0x56 => profile.hasRuntime(.JUMP_TO_STATIC_LOCATION),
        0x57 => profile.hasRuntime(.JUMPI_TO_STATIC_LOCATION),
        0x1B => profile.hasRuntime(.PUSH_SHL_INLINE) and push_size <= 1,
        0x1C => profile.hasRuntime(.PUSH_SHR_INLINE) and push_size <= 1,
        0x1D => profile.hasRuntime(.PUSH_SAR_INLINE) and push_size <= 1,
        else => false,
    };
}

fn secondPushStartsHigherFusion(profile: FusionProfile, code: []const u8, push2_pc: usize, push2_size: u8) bool {
    const after2 = push2_pc + 1 + @as(usize, push2_size);
    if (after2 >= code.len) return false;
    const op3 = code[after2];
    if (fusesAfterPush(profile, push2_size, op3)) return true;
    if (op3 == 0x90 and after2 + 1 < code.len) {
        const op4 = code[after2 + 1];
        if ((op4 == 0x03 and (profile.hasRuntime(.PUSH_SWAP1_SUB_INLINE) or profile.hasRuntime(.COUNTDOWN_JUMPI))) or
            (op4 == 0x04 and profile.hasRuntime(.PUSH_SWAP1_DIV_INLINE)) or
            (op4 == 0x06 and profile.hasRuntime(.PUSH_SWAP1_MOD_INLINE)))
        {
            return true;
        }
    }
    const fold3_on = profile.hasRuntime(.CONST_FOLD3_INLINE) or profile.hasRuntime(.CONST_FOLD3_WIDE);
    const fold5_on = profile.hasRuntime(.CONST_FOLD5_WIDE) or profile.hasRuntime(.CONST_FOLD5_AND_MASK160);
    if (fold3_on or fold5_on) {
        if (fusablePushSize(op3)) |p3| {
            const after3 = after2 + 1 + @as(usize, p3);
            if (fold3_on and after3 < code.len and (code[after3] == 0x1B or code[after3] == 0x1C)) return true;
            if (fold5_on and after3 < code.len) {
                if (fusablePushSize(code[after3])) |p4| {
                    const after4 = after3 + 1 + @as(usize, p4);
                    if (after4 + 1 < code.len and (code[after4] == 0x1B or code[after4] == 0x1C) and code[after4 + 1] == 0x03) {
                        return true;
                    }
                }
            }
        }
    }
    return false;
}

fn memoryEnabled(profile: FusionProfile, tag: OpcodeSynthetic, value: u256) bool {
    const has_tag = profile.hasRuntime(tag);
    const has_oob = profile.hasRuntime(.PUSH_MEMORY_OUT_OF_BOUNDS);
    if (has_tag == has_oob) return has_tag;
    return (value <= std.math.maxInt(u64)) == has_tag;
}

const MatchResult = struct {
    tag: OpcodeSynthetic,
    orig_bytes: usize,
    orig_ops: u8,
    items: u8,
};

fn matchFusionAt(profile: FusionProfile, code: []const u8, pc: usize) ?MatchResult {
    const first_op = code[pc];
    if (first_op == 0x15) {
        if (profile.hasRuntime(.ISZERO_JUMPI)) {
            if (staticJumpiAfter(code, pc)) |j| {
                return .{ .tag = .ISZERO_JUMPI, .orig_bytes = j.end_pc - pc, .orig_ops = 3, .items = 4 };
            }
        }
        if (profile.hasRuntime(.ISZERO_ISZERO) and pc + 1 < code.len and code[pc + 1] == 0x15) {
            return .{ .tag = .ISZERO_ISZERO, .orig_bytes = 2, .orig_ops = 2, .items = 1 };
        }
        return null;
    }
    if (first_op == 0x10 or first_op == 0x11 or first_op == 0x14) {
        const inv_tag: OpcodeSynthetic = switch (first_op) {
            0x10 => .LT_ISZERO_JUMPI,
            0x11 => .GT_ISZERO_JUMPI,
            else => .NOT_EQ_JUMPI,
        };
        if (profile.hasRuntime(inv_tag) and pc + 1 < code.len and code[pc + 1] == 0x15) {
            if (staticJumpiAfter(code, pc + 1)) |j| {
                return .{ .tag = inv_tag, .orig_bytes = j.end_pc - pc, .orig_ops = 4, .items = 4 };
            }
        }
        const cmp_tag: OpcodeSynthetic = switch (first_op) {
            0x10 => .LT_JUMPI,
            0x11 => .GT_JUMPI,
            else => .EQ_JUMPI,
        };
        if (profile.hasRuntime(cmp_tag)) {
            if (staticJumpiAfter(code, pc)) |j| {
                return .{ .tag = cmp_tag, .orig_bytes = j.end_pc - pc, .orig_ops = 3, .items = 4 };
            }
        }
        return null;
    }
    if (first_op >= 0x80 and first_op <= 0x8F) {
        if (pc + 1 >= code.len) return null;
        const dup_n: u8 = first_op - 0x7F;
        const next_op = code[pc + 1];
        if (dup_n == 1 and profile.hasRuntime(.DUP1_PUSH_EQ_JUMPI)) {
            if (fusablePushSize(next_op)) |p_size| {
                if (p_size <= 8) {
                    const eq_pc = pc + 2 + @as(usize, p_size);
                    if (eq_pc < code.len and code[eq_pc] == 0x14) {
                        if (staticJumpiAfter(code, eq_pc)) |j| {
                            return .{ .tag = .DUP1_PUSH_EQ_JUMPI, .orig_bytes = j.end_pc - pc, .orig_ops = 5, .items = 5 };
                        }
                    }
                }
            }
        }
        if (next_op == 0x15) {
            const tag: OpcodeSynthetic = if (dup_n == 1) .DUP1_ISZERO_JUMPI else .DUPN_ISZERO_JUMPI;
            if (profile.hasRuntime(tag)) {
                if (staticJumpiAfter(code, pc + 1)) |j| {
                    return .{
                        .tag = tag,
                        .orig_bytes = j.end_pc - pc,
                        .orig_ops = 4,
                        .items = if (dup_n == 1) 4 else 5,
                    };
                }
            }
            return null;
        }
        if (next_op == 0x01 and profile.hasRuntime(.DUP_ADD)) {
            return .{ .tag = .DUP_ADD, .orig_bytes = 2, .orig_ops = 2, .items = 2 };
        }
        if (next_op == 0x16 and profile.hasRuntime(.DUP_AND)) {
            return .{ .tag = .DUP_AND, .orig_bytes = 2, .orig_ops = 2, .items = 2 };
        }
        if (dup_n == 2 and next_op == 0x52 and profile.hasRuntime(.DUP2_MSTORE)) {
            return .{ .tag = .DUP2_MSTORE, .orig_bytes = 2, .orig_ops = 2, .items = 1 };
        }
        return null;
    }
    if (first_op == 0x01) {
        if (profile.hasRuntime(.ADD_MSTORE) and pc + 1 < code.len and code[pc + 1] == 0x52) {
            return .{ .tag = .ADD_MSTORE, .orig_bytes = 2, .orig_ops = 2, .items = 1 };
        }
        return null;
    }
    if (first_op == 0x90) {
        if (profile.hasRuntime(.SWAP1_POP) and pc + 1 < code.len and code[pc + 1] == 0x50) {
            return .{ .tag = .SWAP1_POP, .orig_bytes = 2, .orig_ops = 2, .items = 1 };
        }
        return null;
    }
    if (first_op == 0x91) {
        if (pc + 1 >= code.len) return null;
        const next_op = code[pc + 1];
        if (profile.hasRuntime(.SWAP2_POP) and next_op == 0x50) {
            return .{ .tag = .SWAP2_POP, .orig_bytes = 2, .orig_ops = 2, .items = 1 };
        }
        if (profile.hasRuntime(.SWAP2_SWAP1) and next_op == 0x90) {
            return .{ .tag = .SWAP2_SWAP1, .orig_bytes = 2, .orig_ops = 2, .items = 1 };
        }
        return null;
    }
    if (first_op == 0x50) {
        if (profile.hasRuntime(.POP3) and pc + 2 < code.len and code[pc + 1] == 0x50 and code[pc + 2] == 0x50) {
            return .{ .tag = .POP3, .orig_bytes = 3, .orig_ops = 3, .items = 1 };
        }
        if (profile.hasRuntime(.POP2) and pc + 1 < code.len and code[pc + 1] == 0x50) {
            return .{ .tag = .POP2, .orig_bytes = 2, .orig_ops = 2, .items = 1 };
        }
        return null;
    }

    const push_size = fusablePushSize(first_op) orelse return null;
    const second_op_pc = pc + 1 + @as(usize, push_size);
    if (second_op_pc >= code.len) return null;
    const second_op = code[second_op_pc];

    switch (second_op) {
        0x90 => {
            if (push_size > 8) return null;
            const third_pc = second_op_pc + 1;
            if (third_pc >= code.len) return null;
            const third_op = code[third_pc];
            if (third_op == 0x03) {
                if (profile.hasRuntime(.COUNTDOWN_JUMPI) and third_pc + 1 < code.len and code[third_pc + 1] == 0x80) {
                    if (staticJumpiAfter(code, third_pc + 1)) |j| {
                        return .{ .tag = .COUNTDOWN_JUMPI, .orig_bytes = j.end_pc - pc, .orig_ops = 6, .items = 5 };
                    }
                }
                if (profile.hasRuntime(.PUSH_SWAP1_SUB_INLINE)) {
                    return .{ .tag = .PUSH_SWAP1_SUB_INLINE, .orig_bytes = third_pc + 1 - pc, .orig_ops = 3, .items = 2 };
                }
            } else if (third_op == 0x04 and profile.hasRuntime(.PUSH_SWAP1_DIV_INLINE)) {
                return .{ .tag = .PUSH_SWAP1_DIV_INLINE, .orig_bytes = third_pc + 1 - pc, .orig_ops = 3, .items = 2 };
            } else if (third_op == 0x06 and profile.hasRuntime(.PUSH_SWAP1_MOD_INLINE)) {
                return .{ .tag = .PUSH_SWAP1_MOD_INLINE, .orig_bytes = third_pc + 1 - pc, .orig_ops = 3, .items = 2 };
            }
            return null;
        },
        0x5F...0x7F => {
            const push2_size = fusablePushSize(second_op) orelse return null;
            const push2_end = second_op_pc + 1 + @as(usize, push2_size);
            if ((profile.hasRuntime(.CONST_FOLD5_WIDE) or profile.hasRuntime(.CONST_FOLD5_AND_MASK160)) and push2_end < code.len) {
                if (fusablePushSize(code[push2_end])) |push3_size| {
                    const push3_end = push2_end + 1 + @as(usize, push3_size);
                    if (push3_end + 1 < code.len) {
                        const shift_op = code[push3_end];
                        const sub_op = code[push3_end + 1];
                        if ((shift_op == 0x1B or shift_op == 0x1C) and sub_op == 0x03) {
                            const c1 = pushValueIn(code, pc, push_size);
                            const c2 = pushValueIn(code, second_op_pc, push2_size);
                            const c3 = pushValueIn(code, push2_end, push3_size);
                            const shifted: u256 = if (c3 >= 256)
                                0
                            else if (shift_op == 0x1B)
                                c2 << @intCast(c3)
                            else
                                c2 >> @intCast(c3);
                            const folded: u256 = shifted -% c1;
                            if (profile.hasRuntime(.CONST_FOLD5_AND_MASK160) and
                                folded == address_mask and
                                push3_end + 2 < code.len and
                                code[push3_end + 2] == 0x16)
                            {
                                return .{ .tag = .CONST_FOLD5_AND_MASK160, .orig_bytes = push3_end + 3 - pc, .orig_ops = 6, .items = 1 };
                            }
                            if (profile.hasRuntime(.CONST_FOLD5_WIDE)) {
                                return .{ .tag = .CONST_FOLD5_WIDE, .orig_bytes = push3_end + 2 - pc, .orig_ops = 5, .items = 5 };
                            }
                        }
                    }
                }
            }
            if ((profile.hasRuntime(.CONST_FOLD3_INLINE) or profile.hasRuntime(.CONST_FOLD3_WIDE)) and push2_end < code.len) {
                const third_op = code[push2_end];
                if (third_op == 0x1B or third_op == 0x1C) {
                    const val_a = pushValueIn(code, pc, push_size);
                    const shift_b = pushValueIn(code, second_op_pc, push2_size);
                    const folded: u256 = if (shift_b >= 256)
                        0
                    else if (third_op == 0x1B)
                        val_a << @intCast(shift_b)
                    else
                        val_a >> @intCast(shift_b);
                    if (folded <= std.math.maxInt(u64)) {
                        if (profile.hasRuntime(.CONST_FOLD3_INLINE)) {
                            return .{ .tag = .CONST_FOLD3_INLINE, .orig_bytes = push2_end + 1 - pc, .orig_ops = 3, .items = 2 };
                        }
                    } else if (profile.hasRuntime(.CONST_FOLD3_WIDE)) {
                        return .{ .tag = .CONST_FOLD3_WIDE, .orig_bytes = push2_end + 1 - pc, .orig_ops = 3, .items = 5 };
                    }
                }
            }
            if (profile.hasRuntime(.PUSH_PUSH_INLINE) and push_size <= 8 and push2_size <= 8 and
                push2_end <= code.len and !secondPushStartsHigherFusion(profile, code, second_op_pc, push2_size))
            {
                const v1: u64 = @intCast(pushValueIn(code, pc, push_size));
                if (push_size >= 1 and push_size <= 4 and v1 < code.len and code[@intCast(v1)] == 0x5B) {
                    return null;
                }
                return .{ .tag = .PUSH_PUSH_INLINE, .orig_bytes = push2_end - pc, .orig_ops = 2, .items = 3 };
            }
            return null;
        },
        0x80 => {
            if (profile.hasRuntime(.PUSH_DUP1_INLINE) and push_size <= 8) {
                if (profile.hasRuntime(.DUP1_PUSH_EQ_JUMPI) and second_op_pc + 1 < code.len) {
                    if (fusablePushSize(code[second_op_pc + 1])) |p_size| {
                        if (p_size <= 8) {
                            const eq_pc = second_op_pc + 2 + @as(usize, p_size);
                            if (eq_pc < code.len and code[eq_pc] == 0x14 and staticJumpiAfter(code, eq_pc) != null) {
                                return null;
                            }
                        }
                    }
                }
                return .{ .tag = .PUSH_DUP1_INLINE, .orig_bytes = second_op_pc + 1 - pc, .orig_ops = 2, .items = 2 };
            }
            return null;
        },
        0x81 => {
            if (profile.hasRuntime(.PUSH_DUP2_INLINE) and push_size <= 8) {
                return .{ .tag = .PUSH_DUP2_INLINE, .orig_bytes = second_op_pc + 1 - pc, .orig_ops = 2, .items = 2 };
            }
            return null;
        },
        else => {},
    }

    if (!fusesAfterPush(profile, push_size, second_op)) return null;
    const value = pushValueIn(code, pc, push_size);
    const limbs = operandLimbCount(value);

    if (second_op == 0x01 and
        profile.acceptsRuntime(.push_add_dup1, value) and
        (profile.prefer_add_dup1 or !profile.acceptsRuntime(.push_add, value)) and
        second_op_pc + 1 < code.len and code[second_op_pc + 1] == 0x80)
    {
        return .{
            .tag = fusion_profile_mod.variant(.push_add_dup1, limbs),
            .orig_bytes = 1 + @as(usize, push_size) + 2,
            .orig_ops = 3,
            .items = 1 + limbs,
        };
    }

    const base_len = 1 + @as(usize, push_size) + 1;
    return switch (second_op) {
        0x01 => if (profile.acceptsRuntime(.push_add, value)) .{ .tag = fusion_profile_mod.variant(.push_add, limbs), .orig_bytes = base_len, .orig_ops = 2, .items = 1 + limbs } else null,
        0x02 => if (profile.acceptsRuntime(.push_mul, value)) .{ .tag = fusion_profile_mod.variant(.push_mul, limbs), .orig_bytes = base_len, .orig_ops = 2, .items = 1 + limbs } else null,
        0x03 => if (profile.acceptsRuntime(.push_sub, value)) .{ .tag = fusion_profile_mod.variant(.push_sub, limbs), .orig_bytes = base_len, .orig_ops = 2, .items = 1 + limbs } else null,
        0x04 => if (profile.acceptsRuntime(.push_div, value)) .{ .tag = fusion_profile_mod.variant(.push_div, limbs), .orig_bytes = base_len, .orig_ops = 2, .items = 1 + limbs } else null,
        0x16 => blk: {
            if (profile.hasRuntime(.AND_MASK160) and value == address_mask) {
                break :blk .{ .tag = .AND_MASK160, .orig_bytes = base_len, .orig_ops = 2, .items = 1 };
            }
            if (profile.acceptsRuntime(.push_and, value)) {
                break :blk .{ .tag = fusion_profile_mod.variant(.push_and, limbs), .orig_bytes = base_len, .orig_ops = 2, .items = 1 + limbs };
            }
            break :blk null;
        },
        0x17 => if (profile.acceptsRuntime(.push_or, value)) .{ .tag = fusion_profile_mod.variant(.push_or, limbs), .orig_bytes = base_len, .orig_ops = 2, .items = 1 + limbs } else null,
        0x18 => if (profile.acceptsRuntime(.push_xor, value)) .{ .tag = fusion_profile_mod.variant(.push_xor, limbs), .orig_bytes = base_len, .orig_ops = 2, .items = 1 + limbs } else null,
        0x1B => if (profile.hasRuntime(.PUSH_SHL_INLINE)) .{ .tag = .PUSH_SHL_INLINE, .orig_bytes = base_len, .orig_ops = 2, .items = 2 } else null,
        0x1C => if (profile.hasRuntime(.PUSH_SHR_INLINE)) .{ .tag = .PUSH_SHR_INLINE, .orig_bytes = base_len, .orig_ops = 2, .items = 2 } else null,
        0x1D => if (profile.hasRuntime(.PUSH_SAR_INLINE)) .{ .tag = .PUSH_SAR_INLINE, .orig_bytes = base_len, .orig_ops = 2, .items = 2 } else null,
        0x51 => if (memoryEnabled(profile, .PUSH_MLOAD_INLINE, value))
            .{ .tag = if (value <= std.math.maxInt(u64)) .PUSH_MLOAD_INLINE else .PUSH_MEMORY_OUT_OF_BOUNDS, .orig_bytes = base_len, .orig_ops = 2, .items = if (value <= std.math.maxInt(u64)) 2 else 1 }
        else
            null,
        0x52 => if (memoryEnabled(profile, .PUSH_MSTORE_INLINE, value))
            .{ .tag = if (value <= std.math.maxInt(u64)) .PUSH_MSTORE_INLINE else .PUSH_MEMORY_OUT_OF_BOUNDS, .orig_bytes = base_len, .orig_ops = 2, .items = if (value <= std.math.maxInt(u64)) 2 else 1 }
        else
            null,
        0x53 => if (memoryEnabled(profile, .PUSH_MSTORE8_INLINE, value))
            .{ .tag = if (value <= std.math.maxInt(u64)) .PUSH_MSTORE8_INLINE else .PUSH_MEMORY_OUT_OF_BOUNDS, .orig_bytes = base_len, .orig_ops = 2, .items = if (value <= std.math.maxInt(u64)) 2 else 1 }
        else
            null,
        0x56 => if (profile.hasRuntime(.JUMP_TO_STATIC_LOCATION)) .{ .tag = .JUMP_TO_STATIC_LOCATION, .orig_bytes = base_len, .orig_ops = 2, .items = 3 } else null,
        0x57 => if (profile.hasRuntime(.JUMPI_TO_STATIC_LOCATION)) .{ .tag = .JUMPI_TO_STATIC_LOCATION, .orig_bytes = base_len, .orig_ops = 2, .items = 4 } else null,
        else => null,
    };
}

const QuickTables = struct {
    first_need: [256]u8,
    second_mask: [256]u8,
};

fn buildQuickTables(profile: FusionProfile) QuickTables {
    var first_need: [256]u8 = @splat(0);
    var second_mask: [256]u8 = @splat(0);
    const bit_mstore: u8 = 0x01;
    const bit_pop: u8 = 0x02;
    const bit_add: u8 = 0x04;
    const bit_iszero: u8 = 0x08;
    const bit_push: u8 = 0x10;
    const bit_and: u8 = 0x20;
    const bit_swap1: u8 = 0x40;
    second_mask[0x52] |= bit_mstore;
    second_mask[0x50] |= bit_pop;
    second_mask[0x01] |= bit_add;
    second_mask[0x15] |= bit_iszero;
    second_mask[0x16] |= bit_and;
    second_mask[0x90] |= bit_swap1;
    for (0..256) |b| {
        if (fusablePushSize(@intCast(b)) != null) second_mask[b] |= bit_push;
    }
    for (0..256) |byte| {
        const op: u8 = @intCast(byte);
        if (fusablePushSize(op) != null or op == 0x5B or op == 0x58 or op == 0x56 or op == 0x57 or op == 0x00 or op == 0xF3 or op == 0xFD or op == 0xFE or op == 0xFF) {
            first_need[op] = 0xFF;
            continue;
        }
        first_need[op] = switch (op) {
            0x01 => if (profile.hasRuntime(.ADD_MSTORE)) bit_mstore else 0,
            0x50 => if (profile.hasRuntime(.POP2) or profile.hasRuntime(.POP3)) bit_pop else 0,
            0x90 => if (profile.hasRuntime(.SWAP1_POP)) bit_pop else 0,
            0x91 => (if (profile.hasRuntime(.SWAP2_POP)) bit_pop else 0) |
                (if (profile.hasRuntime(.SWAP2_SWAP1)) bit_swap1 else 0),
            0x80 => (if (profile.hasRuntime(.DUP1_ISZERO_JUMPI)) bit_iszero else 0) |
                (if (profile.hasRuntime(.DUP_ADD)) bit_add else 0) |
                (if (profile.hasRuntime(.DUP_AND)) bit_and else 0) |
                (if (profile.hasRuntime(.DUP1_PUSH_EQ_JUMPI)) bit_push else 0),
            0x81 => (if (profile.hasRuntime(.DUPN_ISZERO_JUMPI)) bit_iszero else 0) |
                (if (profile.hasRuntime(.DUP_ADD)) bit_add else 0) |
                (if (profile.hasRuntime(.DUP_AND)) bit_and else 0) |
                (if (profile.hasRuntime(.DUP2_MSTORE)) bit_mstore else 0),
            0x82...0x8F => (if (profile.hasRuntime(.DUPN_ISZERO_JUMPI)) bit_iszero else 0) |
                (if (profile.hasRuntime(.DUP_ADD)) bit_add else 0) |
                (if (profile.hasRuntime(.DUP_AND)) bit_and else 0),
            0x10 => (if (profile.hasRuntime(.LT_ISZERO_JUMPI)) bit_iszero else 0) | (if (profile.hasRuntime(.LT_JUMPI)) bit_push else 0),
            0x11 => (if (profile.hasRuntime(.GT_ISZERO_JUMPI)) bit_iszero else 0) | (if (profile.hasRuntime(.GT_JUMPI)) bit_push else 0),
            0x14 => (if (profile.hasRuntime(.NOT_EQ_JUMPI)) bit_iszero else 0) | (if (profile.hasRuntime(.EQ_JUMPI)) bit_push else 0),
            0x15 => (if (profile.hasRuntime(.ISZERO_ISZERO)) bit_iszero else 0) | (if (profile.hasRuntime(.ISZERO_JUMPI)) bit_push else 0),
            else => 0,
        };
    }
    return .{ .first_need = first_need, .second_mask = second_mask };
}

const EvalResult = struct {
    hits: [256]u64 = @splat(0),
    static_sites: [256]u64 = @splat(0),
    orig_ops: u64 = 0,
    fused_ops: u64 = 0,
    tailcalls_saved: u64 = 0,
    slow_probes_emit: u64 = 0,
    failed_probes_emit: u64 = 0,
    emitted_items: u64 = 0,
    active_fusions: u32 = 0,
};

fn evaluateProfile(trace: *const TraceData, profile: FusionProfile) EvalResult {
    var res = EvalResult{};
    const quick = buildQuickTables(profile);

    for (trace.blocks) |blk| {
        const code = trace.codes[blk.code_id];
        const end_pc = @min(@as(usize, blk.end_pc), code.len);
        var pc: usize = blk.entry_pc;
        if (pc < end_pc and code[pc] == 0x5B) {
            res.orig_ops += blk.tier1_entries;
            res.fused_ops += blk.tier1_entries;
            res.emitted_items += 2 * blk.emits;
            pc += 1;
        } else {
            res.emitted_items += 2 * blk.emits;
        }

        while (pc < end_pc) {
            const op = code[pc];
            const need = quick.first_need[op];
            const fast_plain = need == 0 or (need != 0xFF and (pc + 1 >= code.len or (need & quick.second_mask[code[pc + 1]]) == 0));
            if (fast_plain) {
                res.orig_ops += blk.tier1_entries;
                res.fused_ops += blk.tier1_entries;
                res.emitted_items += blk.emits;
                pc += 1;
                continue;
            }
            res.slow_probes_emit += blk.emits;
            if (matchFusionAt(profile, code, pc)) |m| {
                const idx = @backingInt(m.tag);
                res.hits[idx] += blk.tier1_entries;
                res.static_sites[idx] += 1;
                res.orig_ops += @as(u64, m.orig_ops) * blk.tier1_entries;
                res.fused_ops += blk.tier1_entries;
                res.tailcalls_saved += @as(u64, m.orig_ops - 1) * blk.tier1_entries;
                res.emitted_items += @as(u64, m.items) * blk.emits;
                pc += m.orig_bytes;
                continue;
            }
            res.failed_probes_emit += blk.emits;
            res.orig_ops += blk.tier1_entries;
            res.fused_ops += blk.tier1_entries;
            if (fusablePushSize(op)) |ps| {
                const items: u64 = if (ps == 0) 1 else 1 + @as(u64, (ps + 7) / 8);
                res.emitted_items += items * blk.emits;
                pc += 1 + @as(usize, ps);
            } else {
                res.emitted_items += blk.emits;
                pc += 1;
            }
        }
    }

    for (std.meta.tags(OpcodeSynthetic)) |tag| {
        if (tag == .BLOCK_BEGIN or tag == .INVALID_JUMP_TARGET) continue;
        if (profile.hasRuntime(tag)) res.active_fusions += 1;
    }
    return res;
}

// ============================================================================
// Dynamic N-Gram Miner on Original Tier 1 Instructions
// ============================================================================

/// Abstract token capturing opcode + PUSH class (small/wide/zero/mask160/shift/target).
fn abstractToken(code: []const u8, pc: usize) struct { tok: u16, next_pc: usize } {
    const op = code[pc];
    if (op == 0x5F) return .{ .tok = 0x100, .next_pc = pc + 1 }; // PUSH_ZERO
    if (op >= 0x60 and op <= 0x7F) {
        const sz: usize = op - 0x5F;
        const val = pushValueIn(code, pc, sz);
        const tok: u16 = if (val == 0)
            0x100 // PUSH_ZERO
        else if (val == 1)
            0x101 // PUSH_ONE
        else if (val == 0x20)
            0x102 // PUSH_32
        else if (val == 0x40)
            0x103 // PUSH_64 (free mem ptr)
        else if (val == address_mask)
            0x104 // PUSH_MASK160
        else if (val <= 255)
            0x105 // PUSH_U8
        else if (val <= std.math.maxInt(u16))
            0x106 // PUSH_U16 (often jump target / small const)
        else if (val <= std.math.maxInt(u32))
            0x107 // PUSH_U32 (often selector)
        else if (val <= std.math.maxInt(u64))
            0x108 // PUSH_U64
        else
            0x109; // PUSH_WIDE
        return .{ .tok = tok, .next_pc = @min(code.len, pc + 1 + sz) };
    }
    return .{ .tok = op, .next_pc = pc + 1 };
}

fn tokenName(tok: u16, buf: *[32]u8) []const u8 {
    return switch (tok) {
        0x100 => "PUSH_0",
        0x101 => "PUSH_1",
        0x102 => "PUSH_0x20",
        0x103 => "PUSH_0x40",
        0x104 => "PUSH_MASK160",
        0x105 => "PUSH_U8",
        0x106 => "PUSH_U16",
        0x107 => "PUSH_U32",
        0x108 => "PUSH_U64",
        0x109 => "PUSH_WIDE",
        else => blk: {
            if (std.enums.fromInt(Opcode, @as(u8, @intCast(tok)))) |op| {
                break :blk @tagName(op);
            }
            break :blk std.fmt.bufPrint(buf, "0x{x:0>2}", .{tok}) catch "OP";
        },
    };
}

fn runMine(allocator: std.mem.Allocator, out: *std.Io.Writer, trace: *const TraceData, profile: FusionProfile, top_n: usize) !void {
    const Key2 = struct { a: u16, b: u16 };
    const Key3 = struct { a: u16, b: u16, c: u16 };
    const Key4 = struct { a: u16, b: u16, c: u16, d: u16 };
    const Counts = struct { total: u64 = 0, residual: u64 = 0 };

    var map2 = std.AutoHashMapUnmanaged(Key2, Counts).empty;
    defer map2.deinit(allocator);
    var map3 = std.AutoHashMapUnmanaged(Key3, Counts).empty;
    defer map3.deinit(allocator);
    var map4 = std.AutoHashMapUnmanaged(Key4, Counts).empty;
    defer map4.deinit(allocator);

    var toks = std.ArrayListUnmanaged(u16).empty;
    defer toks.deinit(allocator);
    var fused_cov = std.ArrayListUnmanaged(bool).empty;
    defer fused_cov.deinit(allocator);
    var total_orig_ops: u64 = 0;

    for (trace.blocks) |blk| {
        if (blk.tier1_entries == 0) continue;
        const code = trace.codes[blk.code_id];
        const end_pc = @min(@as(usize, blk.end_pc), code.len);
        var pc: usize = blk.entry_pc;
        if (pc < end_pc and code[pc] == 0x5B) pc += 1;

        toks.clearRetainingCapacity();
        fused_cov.clearRetainingCapacity();

        // Walk with current profile to mark which original ops are already covered by fusions.
        var fpc = pc;
        var next_fusion_end: usize = 0;
        while (fpc < end_pc) {
            if (fpc >= next_fusion_end) {
                if (matchFusionAt(profile, code, fpc)) |m| {
                    next_fusion_end = fpc + m.orig_bytes;
                }
            }
            const t = abstractToken(code, fpc);
            try toks.append(allocator, t.tok);
            try fused_cov.append(allocator, fpc < next_fusion_end);
            fpc = t.next_pc;
        }
        const n = toks.items.len;
        total_orig_ops += @as(u64, n) * blk.tier1_entries;

        if (n >= 2) {
            for (0..n - 1) |i| {
                const k = Key2{ .a = toks.items[i], .b = toks.items[i + 1] };
                const gop = try map2.getOrPut(allocator, k);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.total += blk.tier1_entries;
                if (!fused_cov.items[i] and !fused_cov.items[i + 1]) gop.value_ptr.residual += blk.tier1_entries;
            }
        }
        if (n >= 3) {
            for (0..n - 2) |i| {
                const k = Key3{ .a = toks.items[i], .b = toks.items[i + 1], .c = toks.items[i + 2] };
                const gop = try map3.getOrPut(allocator, k);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.total += blk.tier1_entries;
                if (!fused_cov.items[i] and !fused_cov.items[i + 1] and !fused_cov.items[i + 2]) gop.value_ptr.residual += blk.tier1_entries;
            }
        }
        if (n >= 4) {
            for (0..n - 3) |i| {
                const k = Key4{ .a = toks.items[i], .b = toks.items[i + 1], .c = toks.items[i + 2], .d = toks.items[i + 3] };
                const gop = try map4.getOrPut(allocator, k);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                gop.value_ptr.total += blk.tier1_entries;
                if (!fused_cov.items[i] and !fused_cov.items[i + 1] and !fused_cov.items[i + 2] and !fused_cov.items[i + 3]) gop.value_ptr.residual += blk.tier1_entries;
            }
        }
    }

    try out.print("Total dynamic Tier 1 original ops (non-JUMPDEST): {d}\n\n", .{total_orig_ops});

    // Print top residual 2-grams, 3-grams, 4-grams
    const Entry = struct { toks: [4]u16, len: u8, total: u64, residual: u64 };
    var list = std.ArrayListUnmanaged(Entry).empty;
    defer list.deinit(allocator);

    var it2 = map2.iterator();
    while (it2.next()) |e| {
        if (e.value_ptr.residual > 0 or e.value_ptr.total > total_orig_ops / 500) {
            try list.append(allocator, .{ .toks = .{ e.key_ptr.a, e.key_ptr.b, 0, 0 }, .len = 2, .total = e.value_ptr.total, .residual = e.value_ptr.residual });
        }
    }
    var it3 = map3.iterator();
    while (it3.next()) |e| {
        if (e.value_ptr.residual > 0 or e.value_ptr.total > total_orig_ops / 500) {
            try list.append(allocator, .{ .toks = .{ e.key_ptr.a, e.key_ptr.b, e.key_ptr.c, 0 }, .len = 3, .total = e.value_ptr.total, .residual = e.value_ptr.residual });
        }
    }
    var it4 = map4.iterator();
    while (it4.next()) |e| {
        if (e.value_ptr.residual > 0 or e.value_ptr.total > total_orig_ops / 500) {
            try list.append(allocator, .{ .toks = .{ e.key_ptr.a, e.key_ptr.b, e.key_ptr.c, e.key_ptr.d }, .len = 4, .total = e.value_ptr.total, .residual = e.value_ptr.residual });
        }
    }

    std.mem.sort(Entry, list.items, {}, struct {
        fn cmp(_: void, a: Entry, b: Entry) bool {
            const sa = a.residual * @as(u64, a.len - 1);
            const sb = b.residual * @as(u64, b.len - 1);
            if (sa != sb) return sa > sb;
            return a.total > b.total;
        }
    }.cmp);

    try out.print("=== Top {d} Unfused (Residual) Dynamic N-Grams (by potential dispatches saved) ===\n", .{top_n});
    const denom: f64 = @floatFromInt(@max(total_orig_ops, 1));
    var b0: [32]u8 = undefined;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    for (list.items[0..@min(top_n, list.items.len)], 0..) |item, idx| {
        const saved = item.residual * @as(u64, item.len - 1);
        const pct_res = 100.0 * @as(f64, @floatFromInt(saved)) / denom;
        const pct_tot = 100.0 * @as(f64, @floatFromInt(item.total * @as(u64, item.len - 1))) / denom;
        try out.print("{d:>2}. len={d} res_saved={d:>11} ({d:5.2}%) tot_pot={d:5.2}%  ", .{ idx + 1, item.len, saved, pct_res, pct_tot });
        try out.print("{s} {s}", .{ tokenName(item.toks[0], &b0), tokenName(item.toks[1], &b1) });
        if (item.len >= 3) try out.print(" {s}", .{tokenName(item.toks[2], &b2)});
        if (item.len >= 4) try out.print(" {s}", .{tokenName(item.toks[3], &b3)});
        try out.writeAll("\n");
    }

    // Also sort by total original potential (including patterns currently partially fused)
    std.mem.sort(Entry, list.items, {}, struct {
        fn cmp(_: void, a: Entry, b: Entry) bool {
            const sa = a.total * @as(u64, a.len - 1);
            const sb = b.total * @as(u64, b.len - 1);
            return sa > sb;
        }
    }.cmp);
    try out.print("\n=== Top {d} Overall Dynamic N-Grams (Original Stream, Including Partially Fused) ===\n", .{@min(top_n, 40)});
    for (list.items[0..@min(@min(top_n, 40), list.items.len)], 0..) |item, idx| {
        const tot_saved = item.total * @as(u64, item.len - 1);
        const pct_tot = 100.0 * @as(f64, @floatFromInt(tot_saved)) / denom;
        const pct_res = 100.0 * @as(f64, @floatFromInt(item.residual * @as(u64, item.len - 1))) / denom;
        try out.print("{d:>2}. len={d} tot_saved={d:>11} ({d:5.2}%) res={d:5.2}%  ", .{ idx + 1, item.len, tot_saved, pct_tot, pct_res });
        try out.print("{s} {s}", .{ tokenName(item.toks[0], &b0), tokenName(item.toks[1], &b1) });
        if (item.len >= 3) try out.print(" {s}", .{tokenName(item.toks[2], &b2)});
        if (item.len >= 4) try out.print(" {s}", .{tokenName(item.toks[3], &b3)});
        try out.writeAll("\n");
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

    var out_buf: [65536]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    const out = &stdout.interface;

    if (args.len < 3) {
        try out.writeAll("usage: fusion-sim <census|eval|mine|loo> <trace.ft...> [--mask MASK] [--masks FILE] [--top N] [--json]\n");
        try out.flush();
        return;
    }

    const cmd = args[1];
    var trace_paths = std.ArrayListUnmanaged([]const u8).empty;
    defer trace_paths.deinit(allocator);
    var mask_str: []const u8 = "all";
    var masks_file: ?[]const u8 = null;
    var top_n: usize = 60;
    var json_mode = false;
    var prefer_add_dup1 = true;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--mask")) {
            i += 1;
            mask_str = args[i];
        } else if (std.mem.eql(u8, a, "--masks")) {
            i += 1;
            masks_file = args[i];
        } else if (std.mem.eql(u8, a, "--top")) {
            i += 1;
            top_n = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, a, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, a, "--no-prefer-add-dup1")) {
            prefer_add_dup1 = false;
        } else {
            try trace_paths.append(allocator, a);
        }
    }

    var trace = try loadTraces(allocator, init.io, trace_paths.items);
    defer trace.deinit(allocator);

    const base_profile = FusionProfile{
        .mask = try fusion_profile_mod.parseMaskRuntime(mask_str),
        .prefer_add_dup1 = prefer_add_dup1,
    };

    if (std.mem.eql(u8, cmd, "census")) {
        const res = evaluateProfile(&trace, base_profile);
        if (json_mode) {
            try out.print("{{\"codes\":{d},\"blocks\":{d},\"orig_ops\":{d},\"fused_ops\":{d},\"tailcalls_saved\":{d},\"slow_probes_emit\":{d},\"failed_probes_emit\":{d},\"emitted_items\":{d},\"fusions\":{{", .{
                trace.codes.len, trace.blocks.len, res.orig_ops, res.fused_ops, res.tailcalls_saved, res.slow_probes_emit, res.failed_probes_emit, res.emitted_items,
            });
            var first = true;
            for (std.meta.tags(OpcodeSynthetic)) |tag| {
                if (tag == .BLOCK_BEGIN or tag == .INVALID_JUMP_TARGET) continue;
                if (!first) try out.writeAll(",");
                first = false;
                const b = @backingInt(tag);
                try out.print("\"{s}\":{{\"hits\":{d},\"sites\":{d}}}", .{ @tagName(tag), res.hits[b], res.static_sites[b] });
            }
            try out.writeAll("}}\n");
        } else {
            const denom: f64 = @floatFromInt(@max(res.orig_ops, 1));
            try out.print("Codes: {d}, Blocks: {d}, OrigOps: {d}, FusedOps: {d}, Saved: {d} ({d:.2}%), EmitItems: {d}, SlowProbes: {d} (Failed: {d})\n\n", .{
                trace.codes.len,
                trace.blocks.len,
                res.orig_ops,
                res.fused_ops,
                res.tailcalls_saved,
                100.0 * @as(f64, @floatFromInt(res.tailcalls_saved)) / denom,
                res.emitted_items,
                res.slow_probes_emit,
                res.failed_probes_emit,
            });
            const Row = struct { tag: OpcodeSynthetic, hits: u64, sites: u64 };
            var rows = std.ArrayListUnmanaged(Row).empty;
            defer rows.deinit(allocator);
            for (std.meta.tags(OpcodeSynthetic)) |tag| {
                if (tag == .BLOCK_BEGIN or tag == .INVALID_JUMP_TARGET) continue;
                const b = @backingInt(tag);
                try rows.append(allocator, .{ .tag = tag, .hits = res.hits[b], .sites = res.static_sites[b] });
            }
            std.mem.sort(Row, rows.items, {}, struct {
                fn cmp(_: void, a: Row, b: Row) bool {
                    if (a.hits != b.hits) return a.hits > b.hits;
                    return a.sites > b.sites;
                }
            }.cmp);
            for (rows.items) |r| {
                const pct = 100.0 * @as(f64, @floatFromInt(r.hits)) / denom;
                try out.print("{s:<28} hits={d:>13} ({d:6.3}%)  sites={d:>7}\n", .{ @tagName(r.tag), r.hits, pct, r.sites });
            }
        }
    } else if (std.mem.eql(u8, cmd, "loo")) {
        // Exact leave-one-out marginal impact of every fusion from base_profile (including shadowing!).
        const base = evaluateProfile(&trace, base_profile);
        const denom: f64 = @floatFromInt(@max(base.orig_ops, 1));
        try out.print("Base: saved={d} ({d:.3}%), slow_probes={d}, items={d}\n\n", .{
            base.tailcalls_saved,
            100.0 * @as(f64, @floatFromInt(base.tailcalls_saved)) / denom,
            base.slow_probes_emit,
            base.emitted_items,
        });
        const Row = struct { tag: OpcodeSynthetic, delta_saved: i64, delta_probes: i64, delta_items: i64, direct_hits: u64 };
        var rows = std.ArrayListUnmanaged(Row).empty;
        defer rows.deinit(allocator);
        for (std.meta.tags(OpcodeSynthetic)) |tag| {
            if (tag == .BLOCK_BEGIN or tag == .INVALID_JUMP_TARGET) continue;
            if (!base_profile.hasRuntime(tag)) continue;
            var without = base_profile;
            without.mask.bits &= ~(@as(u256, 1) << @backingInt(tag));
            const r = evaluateProfile(&trace, without);
            try rows.append(allocator, .{
                .tag = tag,
                .delta_saved = @as(i64, @intCast(base.tailcalls_saved)) - @as(i64, @intCast(r.tailcalls_saved)),
                .delta_probes = @as(i64, @intCast(base.slow_probes_emit)) - @as(i64, @intCast(r.slow_probes_emit)),
                .delta_items = @as(i64, @intCast(base.emitted_items)) - @as(i64, @intCast(r.emitted_items)),
                .direct_hits = base.hits[@backingInt(tag)],
            });
        }
        std.mem.sort(Row, rows.items, {}, struct {
            fn cmp(_: void, a: Row, b: Row) bool {
                return a.delta_saved > b.delta_saved;
            }
        }.cmp);
        for (rows.items) |r| {
            const pct = 100.0 * @as(f64, @floatFromInt(r.delta_saved)) / denom;
            try out.print("{s:<28} net_saved={d:>12} ({d:6.3}%)  direct_hits={d:>12}  d_probes={d:>9}  d_items={d:>10}\n", .{
                @tagName(r.tag), r.delta_saved, pct, r.direct_hits, r.delta_probes, r.delta_items,
            });
        }
    } else if (std.mem.eql(u8, cmd, "eval")) {
        const mpath = masks_file orelse return error.MissingMasksFile;
        const mraw = try std.Io.Dir.cwd().readFileAlloc(init.io, mpath, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(mraw);
        var lines = std.mem.splitScalar(u8, mraw, '\n');
        while (lines.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \r\t");
            if (line.len == 0 or line[0] == '#') continue;
            // Format: <name>\t<mask_csv>[\t<prefer_add_dup1:0|1>]
            var cols = std.mem.splitScalar(u8, line, '\t');
            const name = cols.next() orelse continue;
            const mspec = cols.next() orelse "all";
            const pref_s = cols.next() orelse "1";
            const prof = FusionProfile{
                .mask = try fusion_profile_mod.parseMaskRuntime(mspec),
                .prefer_add_dup1 = !std.mem.eql(u8, pref_s, "0"),
            };
            const r = evaluateProfile(&trace, prof);
            try out.print("{{\"name\":\"{s}\",\"active\":{d},\"orig_ops\":{d},\"fused_ops\":{d},\"tailcalls_saved\":{d},\"slow_probes\":{d},\"failed_probes\":{d},\"emitted_items\":{d},\"hits\":{{", .{
                name, r.active_fusions, r.orig_ops, r.fused_ops, r.tailcalls_saved, r.slow_probes_emit, r.failed_probes_emit, r.emitted_items,
            });
            var first = true;
            for (std.meta.tags(OpcodeSynthetic)) |tag| {
                if (tag == .BLOCK_BEGIN or tag == .INVALID_JUMP_TARGET) continue;
                const h = r.hits[@backingInt(tag)];
                if (h == 0) continue;
                if (!first) try out.writeAll(",");
                first = false;
                try out.print("\"{s}\":{d}", .{ @tagName(tag), h });
            }
            try out.writeAll("}}\n");
        }
    } else if (std.mem.eql(u8, cmd, "mine")) {
        try runMine(allocator, out, &trace, base_profile, top_n);
    } else {
        return error.UnknownCommand;
    }

    try out.flush();
}
