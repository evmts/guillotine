//! LeanSphincs — Keccak-256 Stateless Hash-Based Signatures for Ethereum Post-Quantum Wallets
//!
//! Pure hash-based signature scheme anchored strictly on Keccak-256:
//! - WOTS+ (Winternitz One-Time Signatures, base w = 16, n = 16 -> 35 chains)
//! - XMSS Merkle Hypertree (D layers of height H' = H / D)
//! - FORS (Forest of Random Subsets: K trees of height A)
//!
//! Produces byte-identical keys, addresses, and signatures across Zig and TypeScript
//! (`@tevm/voltaire` `LeanSphincs`) for cross-platform wallet and EIP-8141 verification.

const std = @import("std");
const Keccak256 = std.crypto.hash.sha3.Keccak256;

pub const N: usize = 16; // 128-bit security parameter
pub const W: usize = 16; // Winternitz parameter (4 bits per digit)
pub const WOTS_LEN1: usize = 2 * N; // 32
pub const WOTS_LEN2: usize = 3; // floor(log16(32*15)) + 1 = 3
pub const WOTS_LEN: usize = WOTS_LEN1 + WOTS_LEN2; // 35

pub const SEED_LENGTH: usize = 3 * N; // 48 bytes: sk_seed[16] || sk_prf[16] || pk_seed[16]
pub const PUBLIC_KEY_LENGTH: usize = 2 * N; // 32 bytes: pk_seed[16] || pk_root[16]
pub const SECRET_KEY_LENGTH: usize = 4 * N; // 64 bytes: sk_seed || sk_prf || pk_seed || pk_root

pub const Preset = enum(u8) {
    /// FIPS-205 SLH-DSA-128f parameters (Keccak-256):
    /// D=22, H=66 (hp=3), FORS K=33, A=6 -> 198 FORS bits + 66 tree bits = 264 bits (>=128-bit PQ security)
    /// Signature size: 16 + 33*(1+6)*16 + 22*(35+3)*16 = 17,088 bytes
    fast_128 = 0,
    /// Compact 128-bit preset (Keccak-256):
    /// D=16, H=64 (hp=4), FORS K=22, A=8 -> 176 FORS bits + 64 tree bits = 240 bits (>=128-bit PQ security)
    /// Signature size: 16 + 22*(1+8)*16 + 16*(35+4)*16 = 13,168 bytes
    small_128 = 1,

    pub const Params = struct {
        d: u32,
        hp: u32,
        h: u32,
        fors_k: u32,
        fors_a: u32,
        sig_bytes: usize,
    };

    pub fn params(self: Preset) Params {
        return switch (self) {
            .fast_128 => .{
                .d = 22,
                .hp = 3,
                .h = 66,
                .fors_k = 33,
                .fors_a = 6,
                .sig_bytes = N + 33 * (1 + 6) * N + 22 * (WOTS_LEN + 3) * N,
            },
            .small_128 => .{
                .d = 16,
                .hp = 4,
                .h = 64,
                .fors_k = 22,
                .fors_a = 8,
                .sig_bytes = N + 22 * (1 + 8) * N + 16 * (WOTS_LEN + 4) * N,
            },
        };
    }
};

pub const KeyPair = struct {
    public_key: [PUBLIC_KEY_LENGTH]u8,
    secret_key: [SECRET_KEY_LENGTH]u8,
};

pub const Error = error{
    OutOfMemory,
};

const TAG_WOTS_HASH: u8 = 0x00;
const TAG_WOTS_PK: u8 = 0x01;
const TAG_TREE_NODE: u8 = 0x02;
const TAG_FORS_LEAF: u8 = 0x03;
const TAG_FORS_ROOTS: u8 = 0x04;
const TAG_WOTS_PRF: u8 = 0x05;
const TAG_FORS_PRF: u8 = 0x06;

const Adrs = struct {
    tag: u8,
    layer: u32 = 0,
    tree: u64 = 0,
    kp: u32 = 0,
    chain: u32 = 0,
    hash_idx: u32 = 0,
};

fn deriveDomainSeed(pk_seed: *const [N]u8, preset: Preset) [N]u8 {
    var h = Keccak256.init(.{});
    h.update("LEANSPHINCS-V2-SEED");
    h.update(&[_]u8{@intFromEnum(preset)});
    h.update(pk_seed);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out[0..N].*;
}

fn writeAdrs(h: *Keccak256, pk_seed: *const [N]u8, adrs: Adrs) void {
    h.update("LEANSPHINCS-V2");
    h.update(pk_seed);
    h.update(&[_]u8{adrs.tag});
    var buf: [24]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], adrs.layer, .big);
    std.mem.writeInt(u64, buf[4..12], adrs.tree, .big);
    std.mem.writeInt(u32, buf[12..16], adrs.kp, .big);
    std.mem.writeInt(u32, buf[16..20], adrs.chain, .big);
    std.mem.writeInt(u32, buf[20..24], adrs.hash_idx, .big);
    h.update(&buf);
}

fn tweakHash(pk_seed: *const [N]u8, adrs: Adrs, input: []const u8) [N]u8 {
    var h = Keccak256.init(.{});
    writeAdrs(&h, pk_seed, adrs);
    h.update(input);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out[0..N].*;
}

fn tweakHash2(pk_seed: *const [N]u8, adrs: Adrs, left: *const [N]u8, right: *const [N]u8) [N]u8 {
    var h = Keccak256.init(.{});
    writeAdrs(&h, pk_seed, adrs);
    h.update(left);
    h.update(right);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out[0..N].*;
}

fn prfKey(sk_seed: *const [N]u8, pk_seed: *const [N]u8, adrs: Adrs) [N]u8 {
    return tweakHash(pk_seed, adrs, sk_seed);
}

fn prfMsg(sk_prf: *const [N]u8, opt_rand: *const [N]u8, msg: []const u8, preset: Preset) [N]u8 {
    var h = Keccak256.init(.{});
    h.update("LEANSPHINCS-R2");
    h.update(&[_]u8{@intFromEnum(preset)});
    h.update(sk_prf);
    h.update(opt_rand);
    h.update(msg);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out[0..N].*;
}

fn hMsgExpand(r: *const [N]u8, pk_seed: *const [N]u8, pk_root: *const [N]u8, msg: []const u8, preset: Preset, out: []u8) void {
    var counter: u32 = 0;
    var offset: usize = 0;
    while (offset < out.len) : (counter += 1) {
        var h = Keccak256.init(.{});
        h.update("LEANSPHINCS-M2");
        h.update(&[_]u8{@intFromEnum(preset)});
        h.update(r);
        h.update(pk_seed);
        h.update(pk_root);
        var ctr_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &ctr_buf, counter, .big);
        h.update(&ctr_buf);
        h.update(msg);
        var block: [32]u8 = undefined;
        h.final(&block);
        const take = @min(32, out.len - offset);
        @memcpy(out[offset .. offset + take], block[0..take]);
        offset += take;
    }
}

fn wotsChain(pk_seed: *const [N]u8, start_val: [N]u8, start_idx: u32, steps: u32, adrs_in: Adrs) [N]u8 {
    var cur = start_val;
    var adrs = adrs_in;
    adrs.tag = TAG_WOTS_HASH;
    var i: u32 = 0;
    while (i < steps) : (i += 1) {
        adrs.hash_idx = start_idx + i;
        cur = tweakHash(pk_seed, adrs, &cur);
    }
    return cur;
}

fn wotsDigestToBaseW(msg: *const [N]u8) [WOTS_LEN]u4 {
    var digits: [WOTS_LEN]u4 = undefined;
    var csum: u32 = 0;
    for (0..N) |i| {
        const hi: u4 = @intCast(msg[i] >> 4);
        const lo: u4 = @intCast(msg[i] & 0x0f);
        digits[2 * i] = hi;
        digits[2 * i + 1] = lo;
        csum += (15 - @as(u32, hi)) + (15 - @as(u32, lo));
    }
    digits[WOTS_LEN1] = @intCast((csum >> 8) & 0x0f);
    digits[WOTS_LEN1 + 1] = @intCast((csum >> 4) & 0x0f);
    digits[WOTS_LEN1 + 2] = @intCast(csum & 0x0f);
    return digits;
}

fn wotsPkGen(sk_seed: *const [N]u8, pk_seed: *const [N]u8, layer: u32, tree: u64, kp: u32) [N]u8 {
    var h = Keccak256.init(.{});
    writeAdrs(&h, pk_seed, .{ .tag = TAG_WOTS_PK, .layer = layer, .tree = tree, .kp = kp });
    for (0..WOTS_LEN) |i| {
        const sk_i = prfKey(sk_seed, pk_seed, .{
            .tag = TAG_WOTS_PRF,
            .layer = layer,
            .tree = tree,
            .kp = kp,
            .chain = @intCast(i),
        });
        const pk_i = wotsChain(pk_seed, sk_i, 0, W - 1, .{
            .tag = TAG_WOTS_HASH,
            .layer = layer,
            .tree = tree,
            .kp = kp,
            .chain = @intCast(i),
        });
        h.update(&pk_i);
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out[0..N].*;
}

fn wotsSign(sk_seed: *const [N]u8, pk_seed: *const [N]u8, msg: *const [N]u8, layer: u32, tree: u64, kp: u32, sig_out: *[WOTS_LEN * N]u8) void {
    const digits = wotsDigestToBaseW(msg);
    for (0..WOTS_LEN) |i| {
        const sk_i = prfKey(sk_seed, pk_seed, .{
            .tag = TAG_WOTS_PRF,
            .layer = layer,
            .tree = tree,
            .kp = kp,
            .chain = @intCast(i),
        });
        const sig_i = wotsChain(pk_seed, sk_i, 0, digits[i], .{
            .tag = TAG_WOTS_HASH,
            .layer = layer,
            .tree = tree,
            .kp = kp,
            .chain = @intCast(i),
        });
        @memcpy(sig_out[i * N .. (i + 1) * N], &sig_i);
    }
}

fn wotsPkFromSig(pk_seed: *const [N]u8, msg: *const [N]u8, sig: *const [WOTS_LEN * N]u8, layer: u32, tree: u64, kp: u32) [N]u8 {
    const digits = wotsDigestToBaseW(msg);
    var h = Keccak256.init(.{});
    writeAdrs(&h, pk_seed, .{ .tag = TAG_WOTS_PK, .layer = layer, .tree = tree, .kp = kp });
    for (0..WOTS_LEN) |i| {
        const sig_i: [N]u8 = sig[i * N ..][0..N].*;
        const pk_i = wotsChain(pk_seed, sig_i, digits[i], @as(u32, W - 1) - @as(u32, digits[i]), .{
            .tag = TAG_WOTS_HASH,
            .layer = layer,
            .tree = tree,
            .kp = kp,
            .chain = @intCast(i),
        });
        h.update(&pk_i);
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out[0..N].*;
}

const MAX_SUBTREE_LEAVES: usize = 256; // supports hp <= 8 and fors_a <= 8

fn xmssRootAndAuth(
    sk_seed: *const [N]u8,
    pk_seed: *const [N]u8,
    layer: u32,
    tree: u64,
    hp: u32,
    leaf_idx: ?u32,
    auth_out: ?[]u8,
) [N]u8 {
    const leaves: usize = @as(usize, 1) << @intCast(hp);
    var nodes: [MAX_SUBTREE_LEAVES][N]u8 = undefined;
    for (0..leaves) |i| {
        nodes[i] = wotsPkGen(sk_seed, pk_seed, layer, tree, @intCast(i));
    }
    var level_size = leaves;
    var cur_idx: u32 = leaf_idx orelse 0;
    for (0..hp) |lvl| {
        if (auth_out) |auth| {
            const sib = cur_idx ^ 1;
            @memcpy(auth[lvl * N .. (lvl + 1) * N], &nodes[sib]);
        }
        const next_size = level_size / 2;
        for (0..next_size) |j| {
            nodes[j] = tweakHash2(pk_seed, .{
                .tag = TAG_TREE_NODE,
                .layer = layer,
                .tree = tree,
                .chain = @intCast(lvl + 1),
                .hash_idx = @intCast(j),
            }, &nodes[2 * j], &nodes[2 * j + 1]);
        }
        level_size = next_size;
        cur_idx >>= 1;
    }
    return nodes[0];
}

fn xmssRootFromAuth(pk_seed: *const [N]u8, leaf: [N]u8, leaf_idx: u32, auth: []const u8, hp: u32, layer: u32, tree: u64) [N]u8 {
    var node = leaf;
    var idx = leaf_idx;
    for (0..hp) |lvl| {
        const sib: [N]u8 = auth[lvl * N ..][0..N].*;
        const adrs = Adrs{
            .tag = TAG_TREE_NODE,
            .layer = layer,
            .tree = tree,
            .chain = @intCast(lvl + 1),
            .hash_idx = idx >> 1,
        };
        if ((idx & 1) == 0) {
            node = tweakHash2(pk_seed, adrs, &node, &sib);
        } else {
            node = tweakHash2(pk_seed, adrs, &sib, &node);
        }
        idx >>= 1;
    }
    return node;
}

fn forsTreeSign(
    sk_seed: *const [N]u8,
    pk_seed: *const [N]u8,
    tree: u64,
    kp: u32,
    tree_idx: u32,
    fors_a: u32,
    leaf_idx: u32,
    out_sig: []u8,
) [N]u8 {
    const leaves: usize = @as(usize, 1) << @intCast(fors_a);
    const base_idx: u32 = tree_idx * @as(u32, @intCast(leaves));
    var nodes: [MAX_SUBTREE_LEAVES][N]u8 = undefined;
    for (0..leaves) |i| {
        const sk = prfKey(sk_seed, pk_seed, .{
            .tag = TAG_FORS_PRF,
            .tree = tree,
            .kp = kp,
            .hash_idx = base_idx + @as(u32, @intCast(i)),
        });
        if (i == leaf_idx) {
            @memcpy(out_sig[0..N], &sk);
        }
        nodes[i] = tweakHash(pk_seed, .{
            .tag = TAG_FORS_LEAF,
            .tree = tree,
            .kp = kp,
            .hash_idx = base_idx + @as(u32, @intCast(i)),
        }, &sk);
    }
    var level_size = leaves;
    var cur_idx = leaf_idx;
    for (0..fors_a) |lvl| {
        const sib = cur_idx ^ 1;
        @memcpy(out_sig[(1 + lvl) * N .. (2 + lvl) * N], &nodes[sib]);
        const next_size = level_size / 2;
        for (0..next_size) |j| {
            nodes[j] = tweakHash2(pk_seed, .{
                .tag = TAG_FORS_LEAF,
                .tree = tree,
                .kp = kp,
                .chain = @intCast(lvl + 1),
                .hash_idx = (base_idx >> @intCast(lvl + 1)) + @as(u32, @intCast(j)),
            }, &nodes[2 * j], &nodes[2 * j + 1]);
        }
        level_size = next_size;
        cur_idx >>= 1;
    }
    return nodes[0];
}

fn forsTreeRootFromSig(
    pk_seed: *const [N]u8,
    tree: u64,
    kp: u32,
    tree_idx: u32,
    fors_a: u32,
    leaf_idx: u32,
    sig: []const u8,
) [N]u8 {
    const leaves: u32 = @as(u32, 1) << @intCast(fors_a);
    const base_idx: u32 = tree_idx * leaves;
    var node = tweakHash(pk_seed, .{
        .tag = TAG_FORS_LEAF,
        .tree = tree,
        .kp = kp,
        .hash_idx = base_idx + leaf_idx,
    }, sig[0..N]);
    var idx = leaf_idx;
    for (0..fors_a) |lvl| {
        const sib: [N]u8 = sig[(1 + lvl) * N ..][0..N].*;
        const adrs = Adrs{
            .tag = TAG_FORS_LEAF,
            .tree = tree,
            .kp = kp,
            .chain = @intCast(lvl + 1),
            .hash_idx = (base_idx >> @intCast(lvl + 1)) + (idx >> 1),
        };
        if ((idx & 1) == 0) {
            node = tweakHash2(pk_seed, adrs, &node, &sib);
        } else {
            node = tweakHash2(pk_seed, adrs, &sib, &node);
        }
        idx >>= 1;
    }
    return node;
}

fn extractBits(buf: []const u8, bit_offset: usize, width: u32) u64 {
    var val: u64 = 0;
    for (0..width) |b| {
        const pos = bit_offset + b;
        const byte = buf[pos >> 3];
        const bit: u64 = (byte >> @intCast(7 - (pos & 7))) & 1;
        val = (val << 1) | bit;
    }
    return val;
}

/// Deterministically derive a LeanSphincs key pair from a 48-byte seed (`sk_seed || sk_prf || pk_seed`).
pub fn keyGenFromSeed(seed: [SEED_LENGTH]u8, preset: Preset) KeyPair {
    const p = preset.params();
    const sk_seed = seed[0..N];
    const sk_prf = seed[N .. 2 * N];
    const pk_seed = seed[2 * N .. 3 * N];
    const dom_seed = deriveDomainSeed(pk_seed, preset);

    const pk_root = xmssRootAndAuth(sk_seed, &dom_seed, p.d - 1, 0, p.hp, null, null);

    var kp: KeyPair = undefined;
    @memcpy(kp.public_key[0..N], pk_seed);
    @memcpy(kp.public_key[N .. 2 * N], &pk_root);
    @memcpy(kp.secret_key[0..N], sk_seed);
    @memcpy(kp.secret_key[N .. 2 * N], sk_prf);
    @memcpy(kp.secret_key[2 * N .. 3 * N], pk_seed);
    @memcpy(kp.secret_key[3 * N .. 4 * N], &pk_root);
    return kp;
}

/// Sign `message` deterministically (or hedged via optional 16-byte `opt_rand`) under `preset`.
/// Caller owns the returned slice and must free it with `allocator`.
pub fn sign(
    allocator: std.mem.Allocator,
    message: []const u8,
    secret_key: *const [SECRET_KEY_LENGTH]u8,
    preset: Preset,
    opt_rand: ?[N]u8,
) Error![]u8 {
    const p = preset.params();
    const sk_seed = secret_key[0..N];
    const sk_prf = secret_key[N .. 2 * N];
    const pk_seed = secret_key[2 * N .. 3 * N];
    const pk_root = secret_key[3 * N .. 4 * N];
    const dom_seed = deriveDomainSeed(pk_seed, preset);

    const rand_bytes = opt_rand orelse pk_seed.*;
    const r = prfMsg(sk_prf, &rand_bytes, message, preset);

    const total_bits: usize = p.fors_k * p.fors_a + p.h;
    var digest_buf: [64]u8 = undefined;
    const digest_len = (total_bits + 7) / 8;
    hMsgExpand(&r, pk_seed, pk_root, message, preset, digest_buf[0..digest_len]);

    const tree_bits: u32 = p.h - p.hp;
    const fors_bits: usize = p.fors_k * p.fors_a;
    const tree_addr: u64 = extractBits(&digest_buf, fors_bits, tree_bits);
    const leaf_idx: u32 = @intCast(extractBits(&digest_buf, fors_bits + tree_bits, p.hp));

    const sig = try allocator.alloc(u8, p.sig_bytes);
    errdefer allocator.free(sig);

    var pos: usize = 0;
    @memcpy(sig[pos .. pos + N], &r);
    pos += N;

    // 1. FORS signature
    var fors_hasher = Keccak256.init(.{});
    writeAdrs(&fors_hasher, &dom_seed, .{ .tag = TAG_FORS_ROOTS, .tree = tree_addr, .kp = leaf_idx });
    const fors_tree_sig_len: usize = (1 + p.fors_a) * N;
    for (0..p.fors_k) |k| {
        const idx: u32 = @intCast(extractBits(&digest_buf, k * p.fors_a, p.fors_a));
        const root_k = forsTreeSign(
            sk_seed,
            &dom_seed,
            tree_addr,
            leaf_idx,
            @intCast(k),
            p.fors_a,
            idx,
            sig[pos .. pos + fors_tree_sig_len],
        );
        fors_hasher.update(&root_k);
        pos += fors_tree_sig_len;
    }
    var fors_pk_full: [32]u8 = undefined;
    fors_hasher.final(&fors_pk_full);
    var cur_root: [N]u8 = fors_pk_full[0..N].*;

    // 2. Hypertree XMSS signatures
    var cur_tree = tree_addr;
    var cur_leaf = leaf_idx;
    const leaf_mask: u64 = (@as(u64, 1) << @intCast(p.hp)) - 1;
    for (0..p.d) |layer| {
        wotsSign(sk_seed, &dom_seed, &cur_root, @intCast(layer), cur_tree, cur_leaf, sig[pos..][0 .. WOTS_LEN * N]);
        pos += WOTS_LEN * N;
        const auth_len: usize = p.hp * N;
        cur_root = xmssRootAndAuth(sk_seed, &dom_seed, @intCast(layer), cur_tree, p.hp, cur_leaf, sig[pos .. pos + auth_len]);
        pos += auth_len;
        cur_leaf = @intCast(cur_tree & leaf_mask);
        cur_tree >>= @intCast(p.hp);
    }

    return sig;
}

/// Verify a LeanSphincs signature against `message` and `public_key` under `preset`.
pub fn verify(
    signature: []const u8,
    message: []const u8,
    public_key: *const [PUBLIC_KEY_LENGTH]u8,
    preset: Preset,
) bool {
    const p = preset.params();
    if (signature.len != p.sig_bytes) return false;

    const pk_seed = public_key[0..N];
    const pk_root = public_key[N .. 2 * N];
    const dom_seed = deriveDomainSeed(pk_seed, preset);

    var pos: usize = 0;
    const r = signature[pos..][0..N];
    pos += N;

    const total_bits: usize = p.fors_k * p.fors_a + p.h;
    var digest_buf: [64]u8 = undefined;
    const digest_len = (total_bits + 7) / 8;
    hMsgExpand(r, pk_seed, pk_root, message, preset, digest_buf[0..digest_len]);

    const tree_bits: u32 = p.h - p.hp;
    const fors_bits: usize = p.fors_k * p.fors_a;
    const tree_addr: u64 = extractBits(&digest_buf, fors_bits, tree_bits);
    const leaf_idx: u32 = @intCast(extractBits(&digest_buf, fors_bits + tree_bits, p.hp));

    // 1. Reconstruct FORS public key
    var fors_hasher = Keccak256.init(.{});
    writeAdrs(&fors_hasher, &dom_seed, .{ .tag = TAG_FORS_ROOTS, .tree = tree_addr, .kp = leaf_idx });
    const fors_tree_sig_len: usize = (1 + p.fors_a) * N;
    for (0..p.fors_k) |k| {
        const idx: u32 = @intCast(extractBits(&digest_buf, k * p.fors_a, p.fors_a));
        const root_k = forsTreeRootFromSig(
            &dom_seed,
            tree_addr,
            leaf_idx,
            @intCast(k),
            p.fors_a,
            idx,
            signature[pos .. pos + fors_tree_sig_len],
        );
        fors_hasher.update(&root_k);
        pos += fors_tree_sig_len;
    }
    var fors_pk_full: [32]u8 = undefined;
    fors_hasher.final(&fors_pk_full);
    var cur_root: [N]u8 = fors_pk_full[0..N].*;

    // 2. Walk hypertree to top root
    var cur_tree = tree_addr;
    var cur_leaf = leaf_idx;
    const leaf_mask: u64 = (@as(u64, 1) << @intCast(p.hp)) - 1;
    for (0..p.d) |layer| {
        const wots_sig = signature[pos..][0 .. WOTS_LEN * N];
        pos += WOTS_LEN * N;
        const auth_len: usize = p.hp * N;
        const auth = signature[pos .. pos + auth_len];
        pos += auth_len;

        const wots_pk = wotsPkFromSig(&dom_seed, &cur_root, wots_sig, @intCast(layer), cur_tree, cur_leaf);
        cur_root = xmssRootFromAuth(&dom_seed, wots_pk, cur_leaf, auth, p.hp, @intCast(layer), cur_tree);
        cur_leaf = @intCast(cur_tree & leaf_mask);
        cur_tree >>= @intCast(p.hp);
    }

    return std.crypto.timing_safe.eql([N]u8, cur_root, pk_root.*);
}

/// Derive a 20-byte Ethereum address as `Keccak256(public_key)[12..32]`.
pub fn deriveAddress(public_key: *const [PUBLIC_KEY_LENGTH]u8) [20]u8 {
    var digest: [32]u8 = undefined;
    Keccak256.hash(public_key, &digest, .{});
    return digest[12..32].*;
}

test "LeanSphincs fast_128 and small_128 roundtrip and tamper rejection" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var seed: [SEED_LENGTH]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast(i + 1);

    inline for (.{ Preset.fast_128, Preset.small_128 }) |preset| {
        const kp = keyGenFromSeed(seed, preset);
        const msg = "Hegota EIP-8141 post-quantum frame";
        const sig = try sign(allocator, msg, &kp.secret_key, preset, null);
        defer allocator.free(sig);

        try testing.expectEqual(preset.params().sig_bytes, sig.len);
        try testing.expect(verify(sig, msg, &kp.public_key, preset));
        try testing.expect(!verify(sig, "tampered message", &kp.public_key, preset));

        var bad_sig = try allocator.dupe(u8, sig);
        defer allocator.free(bad_sig);
        bad_sig[sig.len / 2] ^= 0x80;
        try testing.expect(!verify(bad_sig, msg, &kp.public_key, preset));

        var bad_pk = kp.public_key;
        bad_pk[PUBLIC_KEY_LENGTH - 1] ^= 0x01;
        try testing.expect(!verify(sig, msg, &bad_pk, preset));

        if (preset == .fast_128) {
            // Cross-language V2 (128-bit FIPS-205 SLH-DSA-128f params) vector verified against voltaire-ts
            const expected_pk = [_]u8{
                0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f, 0x30,
                0xdf, 0x88, 0x6f, 0x69, 0xcb, 0x08, 0x62, 0xf5, 0x73, 0x6a, 0xa1, 0x63, 0x7d, 0x9b, 0xef, 0xd9,
            };
            const expected_sig_prefix = [_]u8{
                0x30, 0x77, 0xbc, 0x09, 0x5a, 0xd3, 0xbe, 0x1e, 0x3c, 0x41, 0x4b, 0x5c, 0xe3, 0x84, 0x04, 0xe1,
                0xbc, 0x68, 0x9f, 0x22, 0x9e, 0x7b, 0x43, 0xda, 0xfa, 0x74, 0x42, 0xec, 0x55, 0xc4, 0x49, 0xa2,
            };
            const expected_addr = [_]u8{
                0xc6, 0x8d, 0xfd, 0xd3, 0xa2, 0x79, 0xa0, 0xa5, 0x7b, 0xae,
                0x69, 0x8d, 0x18, 0x41, 0x28, 0x4a, 0xe1, 0xa7, 0xdf, 0xb1,
            };
            try testing.expectEqualSlices(u8, &expected_pk, &kp.public_key);
            try testing.expectEqualSlices(u8, &expected_sig_prefix, sig[0..32]);
            const addr = deriveAddress(&kp.public_key);
            try testing.expectEqualSlices(u8, &expected_addr, &addr);
            // Cross-preset verification MUST fail (domain separation)
            try testing.expect(!verify(sig, msg, &kp.public_key, .small_128));
        } else {
            // Cross-language V2 (128-bit compact 128s params) vector verified against voltaire-ts
            const expected_pk = [_]u8{
                0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f, 0x30,
                0xc3, 0xcc, 0xd0, 0xc3, 0xb9, 0xc2, 0x05, 0x67, 0x07, 0x9f, 0x7e, 0x27, 0x9f, 0x9b, 0x43, 0xe2,
            };
            const expected_sig_prefix = [_]u8{
                0x8b, 0x0d, 0x7c, 0x69, 0x06, 0x0c, 0x40, 0x75, 0xd1, 0x45, 0x55, 0x4f, 0x3c, 0x30, 0x02, 0xf6,
                0x6c, 0x66, 0x54, 0x21, 0xa2, 0x95, 0xc3, 0xb1, 0xc8, 0xed, 0x86, 0x45, 0xdf, 0x96, 0x77, 0x6e,
            };
            const expected_addr = [_]u8{
                0x44, 0x7d, 0xb9, 0x89, 0x86, 0x8d, 0xc7, 0xf8, 0xa3, 0xa0,
                0x87, 0x41, 0x72, 0x0e, 0x61, 0x46, 0xef, 0x17, 0x7e, 0x99,
            };
            try testing.expectEqualSlices(u8, &expected_pk, &kp.public_key);
            try testing.expectEqualSlices(u8, &expected_sig_prefix, sig[0..32]);
            const addr = deriveAddress(&kp.public_key);
            try testing.expectEqualSlices(u8, &expected_addr, &addr);
            try testing.expect(!verify(sig, msg, &kp.public_key, .fast_128));
        }
    }
}
