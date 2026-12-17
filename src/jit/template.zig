//! Parameterized bytecode template matching for structural contract clones.
//!
//! Factory-deployed Solidity contracts (Uniswap V3/V2 pools, lending pools,
//! vaults, proxies) share identical executable opcodes and control flow,
//! differing only in `PUSH32` (`0x7f`) immutable constants patched at fixed
//! offsets by the constructor (and occasionally trailing unreachable CBOR
//! metadata).
//!
//! This module provides O(N) structural fingerprinting and byte-exact template
//! verification so one native template program can execute every clone in a
//! family directly from the caller's live `ctx.code_ptr` with zero per-clone
//! compilation cost and one shared L1i footprint.

const std = @import("std");
const analysis = @import("analysis.zig");
const invariant = @import("invariant.zig");

/// Maximum number of distinct parameterized `PUSH32` offsets per template.
/// Mainnet clone families observed in practice range from 0 (CBOR-only) to 37.
pub const max_param_pushes: usize = 64;

/// Sorted list of bytecode PCs whose `PUSH32` immediates are loaded dynamically
/// from `ctx.code_ptr + pc + 1` instead of constant-folded into native code.
pub const ParamMask = struct {
    pcs: [max_param_pushes]u16 = @splat(0),
    len: u8 = 0,

    pub fn contains(self: *const ParamMask, pc: u32) bool {
        invariant.assert(self.len <= max_param_pushes, "ParamMask contains: len exceeds max_param_pushes");
        if (self.len == 0 or pc > std.math.maxInt(u16)) return false;
        const target: u16 = @intCast(pc);
        const slice = self.pcs[0..self.len];
        if (slice.len <= 8) {
            for (slice) |p| {
                if (p == target) return true;
                if (p > target) return false;
            }
            return false;
        }
        var lo: usize = 0;
        var hi: usize = slice.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = slice[mid];
            if (v == target) return true;
            if (v < target) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return false;
    }

    /// Inserts `pc` in ascending order. Returns `true` if present or inserted,
    /// `false` if inserting would exceed `max_param_pushes`.
    pub fn insert(self: *ParamMask, pc: u16) bool {
        invariant.assert(self.len <= max_param_pushes, "ParamMask insert: len exceeds max_param_pushes");
        const n: usize = self.len;
        var pos: usize = 0;
        while (pos < n and self.pcs[pos] < pc) : (pos += 1) {}
        if (pos < n and self.pcs[pos] == pc) return true;
        if (n >= max_param_pushes) return false;
        var i: usize = n;
        while (i > pos) : (i -= 1) {
            self.pcs[i] = self.pcs[i - 1];
        }
        self.pcs[pos] = pc;
        self.len = @intCast(n + 1);
        invariant.assert(pos == 0 or self.pcs[pos - 1] < self.pcs[pos], "ParamMask insert: pcs not sorted");
        return true;
    }

    pub fn eql(self: *const ParamMask, other: *const ParamMask) bool {
        if (self.len != other.len) return false;
        return std.mem.eql(u16, self.pcs[0..self.len], other.pcs[0..other.len]);
    }
};

/// Structural fingerprint of a contract's executable bytecode with non-jump
/// `PUSH32` immediate payloads masked out.
pub const Skeleton = struct {
    hash: u64,
    body_len: u32,
    push32_count: u16,
};

pub const DiffResult = union(enum) {
    /// Candidate matches `ref_body` outside `existing_mask`; bind directly.
    match_existing,
    /// Candidate matches structurally but introduces additional differing
    /// `PUSH32` slots; template must widen to this mask before binding.
    needs_widen: ParamMask,
    /// Candidate differs outside parameterizable `PUSH32` slots or exceeds
    /// `max_param_pushes`.
    incompatible,
};

/// Returns the executable prefix length of `code`, stripping a trailing
/// Solidity CBOR metadata suffix only when it is mathematically unreachable:
/// 1. `meta_start - 1` is proven by linear instruction decoding from `pc = 0`
///    to be a genuine opcode boundary (never a `PUSH` immediate byte) AND an
///    unconditional control-flow terminator (`STOP`, `JUMP`, `RETURN`,
///    `REVERT`, `INVALID`), so execution cannot fall through into the tail.
/// 2. Contains zero `0x5b` (`JUMPDEST`) bytes anywhere in the tail, so no
///    static or dynamic `JUMP`/`JUMPI` can ever legally target it.
pub fn safeExecutableLen(code: []const u8) usize {
    if (code.len < 24 or code.len > analysis.max_code_size) return code.len;
    const mlen: usize = (@as(usize, code[code.len - 2]) << 8) | code[code.len - 1];
    if (mlen < 20 or mlen > 256 or mlen + 2 >= code.len) return code.len;
    const meta_start = code.len - 2 - mlen;
    if (meta_start == 0) return code.len;
    const first_meta = code[meta_start];
    if (first_meta < 0xA1 or first_meta > 0xA5) return code.len;
    const prev_op = code[meta_start - 1];
    const is_terminator = switch (prev_op) {
        0x00, 0x56, 0xF3, 0xFD, 0xFE => true,
        else => false,
    };
    if (!is_terminator) return code.len;
    if (std.mem.indexOfScalar(u8, code[meta_start..], 0x5B) != null) return code.len;
    // Verify via forward decoding from pc = 0 that `meta_start - 1` is a real
    // opcode boundary and not an immediate byte inside a preceding PUSH1..PUSH32.
    var pc: usize = 0;
    var last_op_pc: usize = 0;
    while (pc < meta_start) {
        last_op_pc = pc;
        const op = code[pc];
        if (op >= 0x60 and op <= 0x7F) {
            pc += 1 + @as(usize, op - 0x5F);
        } else {
            pc += 1;
        }
    }
    if (pc != meta_start or last_op_pc != meta_start - 1) return code.len;
    return meta_start;
}

/// True when the `PUSH32` at `pc` inside `body` can safely be parameterized:
/// its 32-byte payload lies completely inside `body`, and it does not
/// immediately feed `JUMP` or `JUMPI` (preserving static jump-target resolution).
inline fn isParameterizablePush32(body: []const u8, pc: usize) bool {
    if (pc + 33 > body.len) return false;
    if (pc + 33 < body.len) {
        const next_op = body[pc + 33];
        if (next_op == 0x56 or next_op == 0x57) return false;
    }
    return true;
}

/// Computes the structural skeleton fingerprint of `code` in one linear pass.
/// Every opcode and every `PUSH1..PUSH31` immediate is hashed verbatim; only
/// non-jump `PUSH32` immediate payloads are skipped.
pub fn computeSkeleton(code: []const u8) Skeleton {
    const body_len = safeExecutableLen(code);
    const body = code[0..body_len];
    var hasher = std.hash.Wyhash.init(@as(u64, body_len) *% 0x9E37_79B9_7F4A_7C15);
    var push32_count: u16 = 0;
    var chunk_start: usize = 0;
    var pc: usize = 0;
    while (pc < body.len) {
        const op = body[pc];
        if (op == 0x7F) {
            if (isParameterizablePush32(body, pc)) {
                // Hash everything up to and including the 0x7F opcode byte.
                hasher.update(body[chunk_start .. pc + 1]);
                push32_count +|= 1;
                pc += 33;
                chunk_start = pc;
                continue;
            }
            pc = @min(pc + 33, body.len);
        } else if (op >= 0x60 and op <= 0x7E) {
            const width: usize = @as(usize, op - 0x5F);
            pc = @min(pc + 1 + width, body.len);
        } else {
            pc += 1;
        }
    }
    if (chunk_start < body.len) {
        hasher.update(body[chunk_start..]);
    }
    return .{
        .hash = hasher.final() | 1,
        .body_len = @intCast(body_len),
        .push32_count = push32_count,
    };
}

/// Verifies `cand_code` byte-for-byte against `ref_body` outside parameterizable
/// `PUSH32` immediates and reports whether `existing_mask` already covers all
/// differing `PUSH32` slots or must be widened.
pub fn diffAgainstTemplate(
    ref_body: []const u8,
    cand_code: []const u8,
    existing_mask: *const ParamMask,
) DiffResult {
    const cand_body_len = safeExecutableLen(cand_code);
    if (cand_body_len != ref_body.len) return .incompatible;
    const cand_body = cand_code[0..cand_body_len];

    var widened = existing_mask.*;
    var added = false;
    var chunk_start: usize = 0;
    var pc: usize = 0;
    while (pc < ref_body.len) {
        const op = ref_body[pc];
        if (op == 0x7F and isParameterizablePush32(ref_body, pc)) {
            // Verify all bytes before and including the 0x7F opcode byte.
            if (!std.mem.eql(u8, ref_body[chunk_start .. pc + 1], cand_body[chunk_start .. pc + 1])) {
                return .incompatible;
            }
            const ref_imm = ref_body[pc + 1 .. pc + 33];
            const cand_imm = cand_body[pc + 1 .. pc + 33];
            if (!std.mem.eql(u8, ref_imm, cand_imm)) {
                const pc_u16: u16 = @intCast(pc);
                if (!widened.contains(pc_u16)) {
                    if (!widened.insert(pc_u16)) return .incompatible;
                    added = true;
                }
            }
            pc += 33;
            chunk_start = pc;
            continue;
        }
        if (op >= 0x60 and op <= 0x7F) {
            const width: usize = @as(usize, op - 0x5F);
            pc = @min(pc + 1 + width, ref_body.len);
        } else {
            pc += 1;
        }
    }
    if (chunk_start < ref_body.len) {
        if (!std.mem.eql(u8, ref_body[chunk_start..], cand_body[chunk_start..])) {
            return .incompatible;
        }
    }
    return if (added) .{ .needs_widen = widened } else .match_existing;
}

/// Sentinel index for empty `TemplateStore` links.
pub const none_u32: u32 = std.math.maxInt(u32);
pub const none_u16: u16 = std.math.maxInt(u16);

/// Fixed-capacity template clone directory and alias table owned by `JitCache`
/// when `Config.enable_templates` is true.
///
/// Memory footprint is strictly bounded (~400 KiB fixed tables + at most 2 MiB
/// of reference bodies for active clone families; zero bytes allocated for
/// non-clone singleton contracts).
pub const TemplateStore = struct {
    pub const skel_cache_sets: usize = 2048;
    pub const skel_cache_ways: usize = 4;
    pub const skel_sets_len: usize = 512;
    pub const skel_ways: usize = 4;
    pub const max_families: usize = 256;
    pub const alias_table_len: usize = 4096;
    pub const alias_probe_limit: usize = 16;
    pub const alias_bloom_words: usize = 256; // 16,384 bits = 2 KiB in L1d
    pub const max_ref_body_bytes: usize = 4 * 1024 * 1024;

    /// 4-way set-associative cache mapping `htag -> skeleton_key` so
    /// `computeSkeleton` and `diffAgainstTemplate` run at most once per cold `code_hash`.
    pub const SkelCacheSlot = struct {
        htag: u64 = 0,
        skel_key: u64 = 0,
        body_len: u32 = 0,
        family_idx: u16 = none_u16,
        /// Bit 0: incompatible/ineligible. Bit 1: already diffed against `family.ref_body`.
        flags: u8 = 0,
        _pad: u8 = 0,

        const flag_ineligible: u8 = 1;
        const flag_diffed: u8 = 2;

        // Entry generations start at one and survive eviction in Family. A
        // comparison against a pending mask does not certify the installed
        // mask. Reuse the result only during this family's initial warmup.
        fn needsTemplateDiff(self: *const SkelCacheSlot, family_idx: u16, fam: *const Family, resident: bool) bool {
            if (resident) return true;
            if (self.htag == fam.ref_htag) return false;
            return self.family_idx != family_idx or fam.entry_gen != 0 or (self.flags & flag_diffed) == 0;
        }
    };
    pub const SkelCacheSet = [skel_cache_ways]SkelCacheSlot;

    /// 4-way set-associative structural skeleton directory pooling work across
    /// all distinct contract hashes that share a skeleton.
    pub const SkelSlot = struct {
        key: u64 = 0,
        first_htag: u64 = 0,
        pooled_hits: u32 = 0,
        pooled_calls: u32 = 0,
        body_len: u32 = 0,
        family_idx: u16 = none_u16,
        distinct_hashes: u16 = 0,
    };

    pub const SkelSet = [skel_ways]SkelSlot;

    pub const Family = struct {
        key: u64 = 0,
        options_bits: u64 = 0,
        ref_body: []u8 = &.{},
        ref_htag: u64 = 0,
        param_mask: ParamMask = .{},
        diffed: bool = false,
        entry_idx: u32 = none_u32,
        entry_gen: u32 = 0,
        pending_widen: bool = false,
        pending_mask: ParamMask = .{},
        queued: bool = false,
        ineligible: bool = false,
    };

    pub const AliasEntry = struct {
        hash: [32]u8 = @splat(0),
        options_bits: u64 = 0,
        entry_idx: u32 = none_u32,
        entry_gen: u32 = 0,
        code_len: u32 = 0,
        family_idx: u16 = none_u16,
        _pad: u16 = 0,
    };

    pub const AliasHit = struct {
        alias_idx: u32,
        entry_idx: u32,
        entry_gen: u32,
        family_idx: u16,
    };

    pub const MissAction = union(enum) {
        /// Not a clone family (singleton or incompatible). Fall through to normal cache path.
        none,
        /// Ready to bind directly to an already-compiled template `Entry`.
        bind_existing: struct {
            family_idx: u16,
            entry_idx: u32,
            entry_gen: u32,
        },
        /// Already-compiled template `Entry` needs mask widening before binding.
        widen_existing: struct {
            family_idx: u16,
            entry_idx: u32,
            entry_gen: u32,
            new_mask: ParamMask,
        },
        /// Clone family is diffed and pooled work may now justify compiling one template.
        ready_to_compile: struct {
            family_idx: u16,
            pooled_hits: u32,
            pooled_calls: u32,
            body_len: u32,
            mask: ParamMask,
        },
    };

    allocator: std.mem.Allocator,
    skel_cache: []SkelCacheSet,
    skel_sets: []SkelSet,
    families: []Family,
    aliases: []AliasEntry,
    alias_bloom: [alias_bloom_words]u64 = @splat(0),
    alias_count: u32 = 0,
    family_count: u16 = 0,
    ref_body_bytes: usize = 0,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!TemplateStore {
        const skel_cache = try allocator.alloc(SkelCacheSet, skel_cache_sets);
        errdefer allocator.free(skel_cache);
        @memset(skel_cache, @as(SkelCacheSet, @splat(.{})));

        const skel_sets = try allocator.alloc(SkelSet, skel_sets_len);
        errdefer allocator.free(skel_sets);
        @memset(skel_sets, @as(SkelSet, @splat(.{})));

        const families = try allocator.alloc(Family, max_families);
        errdefer allocator.free(families);
        @memset(families, .{});

        const aliases = try allocator.alloc(AliasEntry, alias_table_len);
        @memset(aliases, .{});

        return .{
            .allocator = allocator,
            .skel_cache = skel_cache,
            .skel_sets = skel_sets,
            .families = families,
            .aliases = aliases,
        };
    }

    pub fn deinit(self: *TemplateStore) void {
        invariant.assert(self.family_count <= max_families, "TemplateStore deinit: family_count exceeds max");
        for (self.families[0..self.family_count]) |*fam| {
            if (fam.ref_body.len != 0) self.allocator.free(fam.ref_body);
            fam.ref_body = &.{};
        }
        self.allocator.free(self.skel_cache);
        self.allocator.free(self.skel_sets);
        self.allocator.free(self.families);
        self.allocator.free(self.aliases);
        self.family_count = 0;
        self.ref_body_bytes = 0;
    }

    pub fn decay(self: *TemplateStore) void {
        for (self.skel_sets) |*set| {
            for (set) |*slot| {
                if (slot.key != 0) slot.pooled_hits >>= 1;
            }
        }
    }

    fn makeSkelKey(skel: Skeleton, options_bits: u64) u64 {
        var h = skel.hash ^ (@as(u64, skel.body_len) *% 0x9E37_79B9_7F4A_7C15);
        h ^= options_bits *% 0xBF58_476D_1CE4_E5B9;
        h ^= h >> 30;
        h *%= 0x94D0_49BB_1331_11EB;
        h ^= h >> 27;
        return h | 1;
    }

    fn skelSet(self: *TemplateStore, skel_key: u64) *SkelSet {
        const idx: usize = @intCast(((skel_key *% 0xD6E8_FEB8_6659_FD93) >> 32) & (skel_sets_len - 1));
        return &self.skel_sets[idx];
    }

    fn findSkelSlot(self: *TemplateStore, skel_key: u64, body_len: u32) ?*SkelSlot {
        const set = self.skelSet(skel_key);
        for (set) |*slot| {
            if (slot.key == skel_key and slot.body_len == body_len) return slot;
        }
        return null;
    }

    fn touchSkelSlot(self: *TemplateStore, skel_key: u64, body_len: u32, htag: u64) *SkelSlot {
        const set = self.skelSet(skel_key);
        var victim_way: usize = 0;
        var victim_score: u64 = std.math.maxInt(u64);
        var have_empty = false;
        for (set, 0..) |*slot, way| {
            if (slot.key == skel_key and slot.body_len == body_len) {
                if (slot.first_htag != htag) {
                    slot.distinct_hashes +|= 1;
                    // Track the most recent distinct hash so 2-contract families
                    // trigger `distinct_hashes >= 2` immediately on contract #2.
                    if (slot.distinct_hashes == 1) slot.distinct_hashes = 2;
                }
                return slot;
            }
            if (slot.key == 0 and !have_empty) {
                victim_way = way;
                have_empty = true;
            } else if (!have_empty) {
                // Strongly protect slots that already belong to an active family.
                const bonus: u64 = if (slot.family_idx != none_u16) (@as(u64, 1) << 40) else 0;
                const score: u64 = @as(u64, slot.pooled_hits) + bonus;
                if (score < victim_score) {
                    victim_score = score;
                    victim_way = way;
                }
            }
        }
        set[victim_way] = .{
            .key = skel_key,
            .first_htag = htag,
            .pooled_hits = 0,
            .pooled_calls = 0,
            .body_len = body_len,
            .family_idx = none_u16,
            .distinct_hashes = 1,
        };
        return &set[victim_way];
    }

    /// 2-bit same-word block Bloom probe: selects one 64-bit word and two guaranteed-distinct
    /// bit positions (`b2 = b1 ^ (delta | 1)`) so every key sets exactly 2 bits in 1 L1d load.
    inline fn bloomBit(tag: u64) struct { word: usize, mask: u64 } {
        const mixed = tag ^ (tag >> 16);
        const word: usize = @intCast((mixed >> 6) & (alias_bloom_words - 1));
        const b1: u6 = @truncate(mixed);
        const delta: u6 = @as(u6, @truncate((tag >> 22) ^ (tag >> 38))) | 1;
        const b2: u6 = b1 ^ delta;
        return .{ .word = word, .mask = (@as(u64, 1) << b1) | (@as(u64, 1) << b2) };
    }

    /// 1-cycle L1d 2-bit block Bloom filter rejecting non-aliased hashes without touching `aliases`.
    pub inline fn mayHaveAlias(self: *const TemplateStore, tag: u64) bool {
        if (self.alias_count == 0) return false;
        const b = bloomBit(tag);
        return (self.alias_bloom[b.word] & b.mask) == b.mask;
    }

    // JitCache.makeHotTag forces bit 0 to one. Use bits 1..11 for the
    // set, leaving bits 12..13 independent for the replacement way.
    inline fn skelCacheIndex(htag: u64) usize {
        return @as(usize, @truncate(htag >> 1)) & (skel_cache_sets - 1);
    }

    fn findSkelCache(self: *TemplateStore, htag: u64) ?*SkelCacheSlot {
        const set = &self.skel_cache[skelCacheIndex(htag)];
        for (set) |*slot| {
            if (slot.htag == htag) return slot;
        }
        return null;
    }

    fn allocSkelCache(self: *TemplateStore, htag: u64) *SkelCacheSlot {
        const set = &self.skel_cache[skelCacheIndex(htag)];
        for (set) |*slot| {
            if (slot.htag == 0 or slot.htag == htag) return slot;
        }
        // Prefer replacing a non-family singleton slot over a clone-family member.
        for (set) |*slot| {
            if (slot.family_idx == none_u16) return slot;
        }
        return &set[@as(usize, @truncate(htag >> 12)) & (skel_cache_ways - 1)];
    }

    fn aliasHome(hash: *const [32]u8, options_bits: u64) usize {
        const w0 = std.mem.readInt(u64, hash[0..8], .little);
        const mixed = (w0 ^ (options_bits *% 0x9E37_79B9_7F4A_7C15)) *% 0xD6E8_FEB8_6659_FD93;
        return @intCast((mixed >> 32) & (alias_table_len - 1));
    }

    /// O(1) lookup in the clone alias table. Caller validates `entry_gen` against
    /// `Cache.entries[hit.entry_idx].generation`.
    pub fn findAlias(
        self: *const TemplateStore,
        hash: *const [32]u8,
        options_bits: u64,
        code_len: usize,
    ) ?AliasHit {
        const mask = alias_table_len - 1;
        var slot = aliasHome(hash, options_bits);
        var probes: usize = 0;
        while (probes < alias_probe_limit) : ({
            probes += 1;
            slot = (slot + 1) & mask;
        }) {
            const a = &self.aliases[slot];
            if (a.entry_idx == none_u32) return null;
            if (a.options_bits == options_bits and a.code_len == code_len and std.mem.eql(u8, &a.hash, hash)) {
                return .{
                    .alias_idx = @intCast(slot),
                    .entry_idx = a.entry_idx,
                    .entry_gen = a.entry_gen,
                    .family_idx = a.family_idx,
                };
            }
        }
        return null;
    }

    /// Inserts or updates a clone binding in `aliases`. Overwrites empty or stale
    /// slots (where `current_gens[entry_idx] != alias.entry_gen`).
    pub fn bindAlias(
        self: *TemplateStore,
        tag: u64,
        hash: *const [32]u8,
        options_bits: u64,
        code_len: usize,
        entry_idx: u32,
        entry_gen: u32,
        family_idx: u16,
        entry_gens: []const u32,
    ) ?u32 {
        const mask = alias_table_len - 1;
        var slot = aliasHome(hash, options_bits);
        var stale_slot: ?usize = null;
        var probes: usize = 0;
        const b = bloomBit(tag);
        while (probes < alias_probe_limit) : ({
            probes += 1;
            slot = (slot + 1) & mask;
        }) {
            const a = &self.aliases[slot];
            if (a.entry_idx == none_u32) {
                const target = stale_slot orelse slot;
                self.aliases[target] = .{
                    .hash = hash.*,
                    .options_bits = options_bits,
                    .entry_idx = entry_idx,
                    .entry_gen = entry_gen,
                    .code_len = @intCast(code_len),
                    .family_idx = family_idx,
                };
                self.alias_bloom[b.word] |= b.mask;
                self.alias_count +|= 1;
                return @intCast(target);
            }
            if (a.options_bits == options_bits and std.mem.eql(u8, &a.hash, hash)) {
                a.entry_idx = entry_idx;
                a.entry_gen = entry_gen;
                a.code_len = @intCast(code_len);
                a.family_idx = family_idx;
                self.alias_bloom[b.word] |= b.mask;
                return @intCast(slot);
            }
            if (stale_slot == null and (a.entry_idx >= entry_gens.len or entry_gens[a.entry_idx] != a.entry_gen)) {
                stale_slot = slot;
            }
        }
        if (stale_slot) |target| {
            self.aliases[target] = .{
                .hash = hash.*,
                .options_bits = options_bits,
                .entry_idx = entry_idx,
                .entry_gen = entry_gen,
                .code_len = @intCast(code_len),
                .family_idx = family_idx,
            };
            self.alias_bloom[b.word] |= b.mask;
            self.alias_count +|= 1;
            return @intCast(target);
        }
        return null;
    }

    /// Accumulates exclusive interpreted work into the contract's structural
    /// skeleton slot (4-way cache lookup; zero bytecode scanning).
    pub fn recordWorkByHtag(
        self: *TemplateStore,
        htag: u64,
        work_delta: u32,
        self_gas: u64,
        cold_bootstrap: bool,
    ) void {
        const cached = self.findSkelCache(htag) orelse return;
        if ((cached.flags & SkelCacheSlot.flag_ineligible) != 0 or cached.skel_key == 0) return;
        const slot = self.findSkelSlot(cached.skel_key, cached.body_len) orelse return;
        slot.pooled_calls +|= 1;
        slot.pooled_hits +|= work_delta;
        if (cold_bootstrap and self_gas >= 500_000) {
            slot.pooled_calls = @max(slot.pooled_calls, 64);
        }
    }

    /// Evaluates a cold `lookupMiss` against the structural clone directory.
    /// Computes the skeleton fingerprint at most once per `code_hash`, diffs
    /// once per contract during initial family warmup, and only allocates `ref_body` once a
    /// 2nd distinct contract hash matches the skeleton.
    pub fn observeMiss(
        self: *TemplateStore,
        htag: u64,
        code: []const u8,
        options_bits: u64,
        entry_gens: []const u32,
        count_miss_hit: bool,
    ) MissAction {
        var cache_slot: *SkelCacheSlot = undefined;
        var skel_key: u64 = 0;
        var body_len: u32 = 0;
        if (self.findSkelCache(htag)) |existing| {
            cache_slot = existing;
            if ((cache_slot.flags & SkelCacheSlot.flag_ineligible) != 0) return .none;
            skel_key = cache_slot.skel_key;
            body_len = cache_slot.body_len;
        } else {
            const sk = computeSkeleton(code);
            skel_key = makeSkelKey(sk, options_bits);
            body_len = sk.body_len;
            cache_slot = self.allocSkelCache(htag);
            cache_slot.* = .{
                .htag = htag,
                .skel_key = skel_key,
                .body_len = body_len,
            };
        }

        const slot = self.touchSkelSlot(skel_key, body_len, htag);
        if (count_miss_hit) {
            slot.pooled_calls +|= 1;
            slot.pooled_hits +|= 1;
        }
        if (slot.distinct_hashes < 2) return .none;

        // Allocate a Family slot on the first confirmation of a 2nd distinct clone.
        if (slot.family_idx == none_u16) {
            if (self.family_count >= max_families) return .none;
            if (self.ref_body_bytes + body_len > max_ref_body_bytes) return .none;
            const ref_copy = self.allocator.dupe(u8, code[0..body_len]) catch return .none;
            const fidx = self.family_count;
            self.family_count += 1;
            self.ref_body_bytes += body_len;
            self.families[fidx] = .{
                .key = skel_key,
                .options_bits = options_bits,
                .ref_body = ref_copy,
                .ref_htag = htag,
            };
            slot.family_idx = fidx;
            cache_slot.family_idx = fidx;
            return .none;
        }

        const fam = &self.families[slot.family_idx];
        if (fam.ineligible) return .none;

        // Check whether an already-compiled template Entry is still resident.
        const resident = fam.entry_idx != none_u32 and
            fam.entry_idx < entry_gens.len and
            entry_gens[fam.entry_idx] == fam.entry_gen;
        if (!resident and fam.entry_idx != none_u32) {
            fam.entry_idx = none_u32;
            fam.pending_widen = false;
        }

        const needs_diff = cache_slot.needsTemplateDiff(slot.family_idx, fam, resident);
        cache_slot.family_idx = slot.family_idx;
        if (needs_diff) {
            const active_mask = if (fam.pending_widen) &fam.pending_mask else &fam.param_mask;
            switch (diffAgainstTemplate(fam.ref_body, code, active_mask)) {
                .incompatible => {
                    cache_slot.flags |= SkelCacheSlot.flag_ineligible;
                    return .none;
                },
                .match_existing => {
                    cache_slot.flags |= SkelCacheSlot.flag_diffed;
                    if (htag != fam.ref_htag) fam.diffed = true;
                    if (resident) {
                        if (fam.pending_widen) {
                            return .{ .widen_existing = .{
                                .family_idx = slot.family_idx,
                                .entry_idx = fam.entry_idx,
                                .entry_gen = fam.entry_gen,
                                .new_mask = fam.pending_mask,
                            } };
                        }
                        return .{ .bind_existing = .{
                            .family_idx = slot.family_idx,
                            .entry_idx = fam.entry_idx,
                            .entry_gen = fam.entry_gen,
                        } };
                    }
                },
                .needs_widen => |widened| {
                    cache_slot.flags |= SkelCacheSlot.flag_diffed;
                    fam.diffed = true;
                    if (resident) {
                        return .{ .widen_existing = .{
                            .family_idx = slot.family_idx,
                            .entry_idx = fam.entry_idx,
                            .entry_gen = fam.entry_gen,
                            .new_mask = widened,
                        } };
                    }
                    fam.param_mask = widened;
                },
            }
        }

        if (!fam.diffed) return .none;
        return .{ .ready_to_compile = .{
            .family_idx = slot.family_idx,
            .pooled_hits = slot.pooled_hits,
            .pooled_calls = slot.pooled_calls,
            .body_len = body_len,
            .mask = fam.param_mask,
        } };
    }
};

const testing = std.testing;

test "computeSkeleton matches contracts differing only in PUSH32 immutables and distinguishes PUSH20/jump targets" {
    // Contract A: PUSH32 immA, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
    var a: [45]u8 = undefined;
    a[0] = 0x7F;
    @memset(a[1..33], 0x11);
    @memcpy(a[33..], &[_]u8{ 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xF3, 0xFE, 0x00, 0x00, 0x00 });

    var b = a;
    @memset(b[1..33], 0x22);

    const sk_a = computeSkeleton(&a);
    const sk_b = computeSkeleton(&b);
    try testing.expectEqual(sk_a.hash, sk_b.hash);
    try testing.expectEqual(sk_a.body_len, sk_b.body_len);
    try testing.expectEqual(@as(u16, 1), sk_a.push32_count);

    // Changing a PUSH1 constant must change the skeleton hash and fail diff.
    var c = a;
    c[34] = 0x20;
    try testing.expect(computeSkeleton(&c).hash != sk_a.hash);

    const empty_mask: ParamMask = .{};
    switch (diffAgainstTemplate(&a, &b, &empty_mask)) {
        .needs_widen => |mask| {
            try testing.expectEqual(@as(u8, 1), mask.len);
            try testing.expect(mask.contains(0));
            try testing.expectEqual(DiffResult.match_existing, diffAgainstTemplate(&a, &b, &mask));
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(DiffResult.incompatible, diffAgainstTemplate(&a, &c, &empty_mask));
}

test "computeSkeleton ignores 0x7f bytes inside PUSH20 immediates and keeps PUSH32 before JUMP exact" {
    // PUSH20 containing 0x7F bytes, followed by STOP.
    var p20_a: [22]u8 = undefined;
    p20_a[0] = 0x73;
    @memset(p20_a[1..21], 0x7F);
    p20_a[21] = 0x00;
    var p20_b = p20_a;
    p20_b[5] = 0xAA;
    try testing.expectEqual(@as(u16, 0), computeSkeleton(&p20_a).push32_count);
    try testing.expect(computeSkeleton(&p20_a).hash != computeSkeleton(&p20_b).hash);

    // PUSH32 followed immediately by JUMP must NOT be parameterized.
    var jmp_a: [36]u8 = undefined;
    jmp_a[0] = 0x7F;
    @memset(jmp_a[1..32], 0x00);
    jmp_a[32] = 0x22;
    jmp_a[33] = 0x56;
    jmp_a[34] = 0x5B;
    jmp_a[35] = 0x00;
    var jmp_b = jmp_a;
    jmp_b[32] = 0x23;
    try testing.expectEqual(@as(u16, 0), computeSkeleton(&jmp_a).push32_count);
    try testing.expect(computeSkeleton(&jmp_a).hash != computeSkeleton(&jmp_b).hash);
    const empty_mask: ParamMask = .{};
    try testing.expectEqual(DiffResult.incompatible, diffAgainstTemplate(&jmp_a, &jmp_b, &empty_mask));
}

test "safeExecutableLen strips unreachable Solidity CBOR metadata but rejects metadata containing JUMPDEST (0x5b)" {
    // 10-byte executable body ending in INVALID (0xfe) + 32-byte CBOR tail (header 0xa2, length 0x0020).
    var clean: [44]u8 = undefined;
    @memcpy(clean[0..10], &[_]u8{ 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xFE });
    clean[10] = 0xA2;
    @memset(clean[11..42], 0x42);
    clean[42] = 0x00;
    clean[43] = 0x20;
    try testing.expectEqual(@as(usize, 10), safeExecutableLen(&clean));

    // If CBOR metadata contains 0x5b (JUMPDEST), do NOT strip it.
    var with_jdest = clean;
    with_jdest[25] = 0x5B;
    try testing.expectEqual(@as(usize, 44), safeExecutableLen(&with_jdest));

    // If preceded by non-terminator (e.g. ADD 0x01), do NOT strip it.
    var non_term = clean;
    non_term[9] = 0x01;
    try testing.expectEqual(@as(usize, 44), safeExecutableLen(&non_term));

    // If `code[meta_start - 1]` is an immediate byte inside a PUSH instruction
    // (e.g., PUSH2 0x01 0xFE at pc=7..9), execution falls through into pc=10!
    // Must NOT strip reachable code.
    var push_imm = clean;
    @memcpy(push_imm[0..10], &[_]u8{ 0x60, 0x01, 0x60, 0x00, 0x52, 0x50, 0x50, 0x61, 0x01, 0xFE });
    try testing.expectEqual(@as(usize, 44), safeExecutableLen(&push_imm));

    // Also reject when a PUSH instruction straddles across `meta_start` itself
    // (e.g., PUSH3 at pc=8..11 whose 2nd immediate byte at pc=9 is 0x00).
    var push_straddle = clean;
    @memcpy(push_straddle[0..10], &[_]u8{ 0x60, 0x01, 0x60, 0x00, 0x52, 0x50, 0x50, 0x50, 0x62, 0x00 });
    try testing.expectEqual(@as(usize, 44), safeExecutableLen(&push_straddle));
}

test "ParamMask widens monotonically and stays sorted" {
    var m: ParamMask = .{};
    try testing.expect(m.insert(300));
    try testing.expect(m.insert(10));
    try testing.expect(m.insert(150));
    try testing.expect(m.insert(150)); // duplicate no-op
    try testing.expectEqual(@as(u8, 3), m.len);
    try testing.expectEqualSlices(u16, &.{ 10, 150, 300 }, m.pcs[0..3]);
    try testing.expect(m.contains(10));
    try testing.expect(m.contains(150));
    try testing.expect(m.contains(300));
    try testing.expect(!m.contains(11));
}

test "2-bit same-word Bloom filter sets 2 bits per tag with zero false negatives and low FP rate" {
    var prng = std.Random.DefaultPrng.init(0xB100_02F2);
    const rng = prng.random();
    for (0..1024) |_| {
        const b = TemplateStore.bloomBit(rng.int(u64));
        try testing.expect(b.word < TemplateStore.alias_bloom_words);
        try testing.expectEqual(@as(u7, 2), @popCount(b.mask));
    }

    var store = try TemplateStore.init(testing.allocator);
    defer store.deinit();
    var inserted: [256]u64 = undefined;
    const gens = [_]u32{1};
    for (&inserted, 0..) |*slot_tag, i| {
        var hash: [32]u8 = @splat(0);
        rng.bytes(&hash);
        const tag = std.mem.readInt(u64, hash[0..8], .little) ^ (@as(u64, i) *% 0x9E37_79B9_7F4A_7C15);
        slot_tag.* = tag;
        try testing.expect(store.bindAlias(tag, &hash, 0, 64, 0, 1, 0, &gens) != null);
    }
    // Zero false negatives for every bound alias.
    for (inserted) |tag| {
        try testing.expect(store.mayHaveAlias(tag));
    }
    // False positive rate at 256 items in 16,384 bits (k=2) should stay well under 0.5%.
    var fps: usize = 0;
    for (0..10_000) |_| {
        if (store.mayHaveAlias(rng.int(u64))) fps += 1;
    }
    try testing.expect(fps < 50);
}

test "skeleton cache retains a full table of odd hot tags" {
    var store = try TemplateStore.init(testing.allocator);
    defer store.deinit();
    const capacity = TemplateStore.skel_cache_sets * TemplateStore.skel_cache_ways;
    // makeHotTag reserves bit 0. Each run of 2,048 odd tags should fill one
    // way of every set, including the first and the last sets.
    for (0..capacity) |i| {
        const tag: u64 = 2 * i + 1;
        try testing.expect(store.findSkelCache(tag) == null);
        store.allocSkelCache(tag).* = .{ .htag = tag, .skel_key = i + 1 };
    }
    for (0..capacity) |i| {
        const tag: u64 = 2 * i + 1;
        const slot = store.findSkelCache(tag) orelse return error.PrematureEviction;
        try testing.expectEqual(i + 1, slot.skel_key);
        try testing.expect(store.allocSkelCache(tag) == slot);
    }
    // A fifth tag in set zero may evict a singleton there, never in set one.
    const extra: u64 = 2 * capacity + 1;
    store.allocSkelCache(extra).* = .{ .htag = extra };
    try testing.expect(store.findSkelCache(extra) != null);
    try testing.expect(store.findSkelCache(1) == null);
    try testing.expect(store.findSkelCache(3) != null);
}

test "skeleton cache placement agrees with the odd tag ordinal" {
    var store = try TemplateStore.init(testing.allocator);
    defer store.deinit();
    var prng = std.Random.DefaultPrng.init(0xa675_104c_8e29_7d33);
    const random = prng.random();
    for (0..32_768) |i| {
        const tag: u64 = if (i == 0) std.math.maxInt(u64) else random.int(u64) | 1;
        const slot = store.allocSkelCache(tag);
        slot.* = .{ .htag = tag, .skel_key = i + 1 };
        const expected: usize = @intCast(((tag - 1) / 2) % TemplateStore.skel_cache_sets);
        var found = false;
        for (&store.skel_cache[expected]) |*member| {
            if (member == slot) found = true;
        }
        try testing.expect(found);
        try testing.expect(store.findSkelCache(tag) == slot);
        if (tag != 1) try testing.expect(store.findSkelCache(tag ^ 1) == null);
    }
}

test "skeleton cache selects every replacement way in a full family set" {
    var store = try TemplateStore.init(testing.allocator);
    defer store.deinit();
    for (0..TemplateStore.skel_cache_sets) |idx| {
        const set = &store.skel_cache[idx];
        for (set, 0..) |*slot, way| {
            slot.* = .{ .htag = 1 + 2 * idx + 4096 * way, .family_idx = 0 };
        }
        for (set, 0..) |*slot, way| {
            const next: u64 = 1 + 2 * idx + 4096 * (way + 4);
            try testing.expect(store.allocSkelCache(next) == slot);
        }
    }
}

test "a replacement template family compares previously seen code against its own reference" {
    var store = try TemplateStore.init(testing.allocator);
    defer store.deinit();
    var a: [34]u8 = @splat(0);
    a[0] = 0x7f; // PUSH32, one mutable immediate, STOP.
    var b = a;
    b[32] = 1;
    _ = store.observeMiss(1, &a, 0, &.{}, false);
    _ = store.observeMiss(3, &b, 0, &.{}, false);
    const first = store.observeMiss(1, &a, 0, &.{}, false).ready_to_compile;
    try testing.expect(first.mask.contains(0));

    // The directory and the per-code table evict independently.
    const cached = store.findSkelCache(1).?;
    store.findSkelSlot(cached.skel_key, cached.body_len).?.* = .{};
    var c = a;
    c[32] = 2;
    _ = store.observeMiss(5, &c, 0, &.{}, false);
    _ = store.observeMiss(3, &b, 0, &.{}, false);
    const retry = store.observeMiss(1, &a, 0, &.{}, false);
    try testing.expect(retry == .ready_to_compile);
    try testing.expect(retry.ready_to_compile.family_idx != first.family_idx);
    try testing.expect(retry.ready_to_compile.mask.contains(0));
}

test "recompilation includes every varying immediate after a deferred template update" {
    var store = try TemplateStore.init(testing.allocator);
    defer store.deinit();
    var prng = std.Random.DefaultPrng.init(0x45ab_32de_9cb1_70cc);
    const random = prng.random();
    var reference: [67]u8 = @splat(0);
    reference[0] = 0x7f;
    reference[33] = 0x7f;
    var seed = reference;
    seed[32] = 1;
    _ = store.observeMiss(1, &seed, 0, &.{}, false);
    _ = store.observeMiss(3, &reference, 0, &.{}, false);
    const family = &store.families[0];
    for (0..1024) |i| {
        const gen = random.int(u32) | 1;
        // Start each trial with a resident template that covers only pc 0.
        family.entry_idx = 0;
        family.entry_gen = gen;
        family.param_mask = .{};
        try testing.expect(family.param_mask.insert(0));
        var clone = reference;
        random.bytes(clone[1..33]);
        random.bytes(clone[34..66]);
        clone[65] |= 1;
        const tag = 5 + 2 * i;
        const first = store.observeMiss(tag, &clone, 0, &.{gen}, false);
        try testing.expect(first == .widen_existing);
        if (random.boolean()) {
            family.pending_widen = true;
            family.pending_mask = first.widen_existing.new_mask;
        }
        const retry = store.observeMiss(tag, &clone, 0, &.{gen ^ 2}, false);
        try testing.expect(retry == .ready_to_compile);
        const mask = retry.ready_to_compile.mask;
        try testing.expect(mask.contains(0) and mask.contains(33));
        try testing.expect(!family.pending_widen);
    }
}
