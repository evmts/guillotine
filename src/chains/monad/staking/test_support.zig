//! Test-only harness for the staking precompile.
//!
//! Mirrors `category/execution/monad/staking/test/input_generation.{hpp,cpp}`
//! (`craft_add_validator_input`: blst keygen + min-pk signing, libsecp256k1 signing over
//! blake3(message)) and the `StakeTraits` fixture in `test_staking_contract.cpp`
//! (state push / pop_accept / pop_reject around each call, epoch starts at 1, the
//! CALL value transfer credits `STAKING_CA` before the precompile runs).

const std = @import("std");
const staking = @import("mod.zig");
const abi = @import("abi.zig");
const keys = @import("keys.zig");
const constants = @import("constants.zig");
const crypto = @import("crypto.zig");
const memory_state = @import("memory_state.zig");

pub const Address = staking.Address;
pub const MemoryState = memory_state.MemoryState;
pub const MON = constants.MON;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;

const blst_scalar = extern struct { b: [32]u8 };
const blst_p1 = extern struct { x: crypto.blst_fp, y: crypto.blst_fp, z: crypto.blst_fp };
const blst_p2 = extern struct { x: crypto.blst_fp2, y: crypto.blst_fp2, z: crypto.blst_fp2 };

extern fn blst_keygen(out: *blst_scalar, ikm: [*]const u8, ikm_len: usize, info: ?[*]const u8, info_len: usize) void;
extern fn blst_sk_to_pk_in_g1(out: *blst_p1, sk: *const blst_scalar) void;
extern fn blst_hash_to_g2(
    out: *blst_p2,
    msg: [*]const u8,
    msg_len: usize,
    dst: [*]const u8,
    dst_len: usize,
    aug: ?[*]const u8,
    aug_len: usize,
) void;
extern fn blst_sign_pk_in_g1(out: *blst_p2, hash: *const blst_p2, sk: *const blst_scalar) void;
extern fn blst_p1_compress(out: *[48]u8, in: *const blst_p1) void;
extern fn blst_p2_compress(out: *[96]u8, in: *const blst_p2) void;

const ORDER: u256 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

/// `bytes32_t{secret}`: the integer in the low bytes of a 32-byte big-endian word.
pub fn secretBytes(secret: u256) [32]u8 {
    return abi.uintWord(secret);
}

pub const Signed = struct {
    message: [staking_message_size]u8,
    secp_sig: [64]u8,
    bls_sig: [96]u8,
    sign_address: Address,
};

const staking_message_size = 33 + 48 + 20 + 32 + 32;

/// Compressed secp256k1 pubkey and its eth address for `secret`.
pub fn secpKey(secret: u256) !struct { compressed: [33]u8, sign_address: Address } {
    const kp = try Ecdsa.KeyPair.fromSecretKey(try Ecdsa.SecretKey.fromBytes(secretBytes(secret)));
    return .{
        .compressed = kp.public_key.toCompressedSec1(),
        .sign_address = crypto.addressFromSecpKey(kp.public_key.toUncompressedSec1()),
    };
}

/// `sign_secp(message, secret)`: low-S compact signature over blake3(message).
pub fn signSecp(message: []const u8, secret: u256) ![64]u8 {
    const kp = try Ecdsa.KeyPair.fromSecretKey(try Ecdsa.SecretKey.fromBytes(secretBytes(secret)));
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(message, &digest, .{});
    const sig = try kp.signPrehashed(digest, null);
    var s = std.mem.readInt(u256, &sig.s, .big);
    if (s > ORDER >> 1) s = ORDER - s; // libsecp256k1 always signs low-S
    var out: [64]u8 = undefined;
    out[0..32].* = sig.r;
    std.mem.writeInt(u256, out[32..64], s, .big);
    return out;
}

fn blsSecret(secret: u256) blst_scalar {
    const ikm = secretBytes(secret);
    var sk: blst_scalar = undefined;
    blst_keygen(&sk, &ikm, ikm.len, null, 0);
    return sk;
}

/// Compressed BLS G1 pubkey of `blst_keygen(secret)`.
pub fn blsKey(secret: u256) [48]u8 {
    const sk = blsSecret(secret);
    var pk: blst_p1 = undefined;
    blst_sk_to_pk_in_g1(&pk, &sk);
    var out: [48]u8 = undefined;
    blst_p1_compress(&out, &pk);
    return out;
}

/// `sign_bls(message, secret)`: min-pk signature with the POP DST.
pub fn signBls(message: []const u8, secret: u256) [96]u8 {
    const sk = blsSecret(secret);
    var hash: blst_p2 = undefined;
    const dst = crypto.BLS_SIGNATURE_DST;
    blst_hash_to_g2(&hash, message.ptr, message.len, dst.ptr, dst.len, null, 0);
    var sig: blst_p2 = undefined;
    blst_sign_pk_in_g1(&sig, &hash, &sk);
    var out: [96]u8 = undefined;
    blst_p2_compress(&out, &sig);
    return out;
}

/// `craft_add_validator_input_raw(auth, stake, commission, secret)`.
pub fn craftRaw(auth: Address, stake: u256, commission: u256, secret: u256) !Signed {
    const secp = try secpKey(secret);
    var out: Signed = undefined;
    out.message[0..33].* = secp.compressed;
    out.message[33..81].* = blsKey(secret);
    out.message[81..101].* = auth.bytes;
    out.message[101..133].* = abi.uintWord(stake);
    out.message[133..165].* = abi.uintWord(commission);
    out.sign_address = secp.sign_address;
    out.secp_sig = try signSecp(&out.message, secret);
    out.bls_sig = signBls(&out.message, secret);
    return out;
}

/// ABI-encodes `addValidator(bytes,bytes,bytes)` calldata (with selector). Caller frees.
pub fn encodeAddValidator(allocator: std.mem.Allocator, signed: Signed) ![]u8 {
    var enc = abi.Encoder.init(allocator);
    defer enc.deinit();
    try enc.addBytes(&signed.message);
    try enc.addBytes(&signed.secp_sig);
    try enc.addBytes(&signed.bls_sig);
    const body = try enc.finish();
    defer allocator.free(body);
    return withSelector(allocator, constants.selector.ADD_VALIDATOR, body);
}

pub fn withSelector(allocator: std.mem.Allocator, sel: u32, body: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, 4 + body.len);
    std.mem.writeInt(u32, out[0..4], sel, .big);
    @memcpy(out[4..], body);
    return out;
}

/// Calldata of `sel` followed by one 32-byte word per argument. Caller frees.
pub fn words(allocator: std.mem.Allocator, sel: u32, args: []const u256) ![]u8 {
    const out = try allocator.alloc(u8, 4 + 32 * args.len);
    std.mem.writeInt(u32, out[0..4], sel, .big);
    for (args, 0..) |a, i| out[4 + 32 * i ..][0..32].* = abi.uintWord(a);
    return out;
}

/// Result of one precompile call in the harness. `output` is owned by the env allocator.
pub const Result = struct {
    output: []u8 = &.{},
    revert: ?[]const u8 = null,
};

pub const Env = struct {
    allocator: std.mem.Allocator,
    mem: MemoryState,
    rev: staking.MonadRevision,

    pub fn init(allocator: std.mem.Allocator, rev: staking.MonadRevision) !Env {
        var env = Env{ .allocator = allocator, .mem = MemoryState.init(allocator), .rev = rev };
        errdefer env.mem.deinit();
        try keys.epoch(env.mem.state()).store(1);
        return env;
    }

    pub fn deinit(self: *Env) void {
        self.mem.deinit();
    }

    pub fn get(self: *const Env, slot: u256) u256 {
        return self.mem.get(slot);
    }

    pub fn balance(self: *const Env, a: Address) u256 {
        return self.mem.balanceOf(a);
    }

    const Snapshot = struct {
        storage: std.AutoHashMapUnmanaged(u256, u256),
        balances: std.AutoHashMapUnmanaged([20]u8, u256),
        logs: usize,
    };

    fn snapshot(self: *Env) !Snapshot {
        var s = try self.mem.storage.clone(self.allocator);
        errdefer s.deinit(self.allocator);
        const b = try self.mem.balances.clone(self.allocator);
        return .{ .storage = s, .balances = b, .logs = self.mem.logs.items.len };
    }

    fn restore(self: *Env, snap: *Snapshot) void {
        self.mem.storage.deinit(self.allocator);
        self.mem.balances.deinit(self.allocator);
        self.mem.storage = snap.storage;
        self.mem.balances = snap.balances;
        for (self.mem.logs.items[snap.logs..]) |log| {
            self.allocator.free(log.topics);
            self.allocator.free(log.data);
        }
        self.mem.logs.items.len = snap.logs;
    }

    fn drop(self: *Env, snap: *Snapshot) void {
        snap.storage.deinit(self.allocator);
        snap.balances.deinit(self.allocator);
    }

    /// Runs `execute` like `check_call_monad_precompile`: value credited to `STAKING_CA`
    /// first, all state rolled back on revert.
    pub fn call(self: *Env, input: []const u8, sender: Address, value: u256) !Result {
        var snap = try self.snapshot();
        const s = self.mem.state();
        s.addBalance(constants.STAKING_CA, value) catch |err| {
            self.restore(&snap);
            return err;
        };
        const outcome = staking.execute(self.allocator, s, self.rev, input, sender, value) catch |err| {
            self.restore(&snap);
            return err;
        };
        switch (outcome) {
            .success => |out| {
                self.drop(&snap);
                return .{ .output = out };
            },
            .revert => |msg| {
                self.restore(&snap);
                return .{ .revert = msg };
            },
        }
    }

    /// Like `call` but frees the output and returns only the revert message.
    pub fn send(self: *Env, input: []const u8, sender: Address, value: u256) !?[]const u8 {
        const res = try self.call(input, sender, value);
        self.allocator.free(res.output);
        return res.revert;
    }

    /// `call` with calldata built by `words`.
    pub fn sendWords(self: *Env, sel: u32, args: []const u256, sender: Address, value: u256) !?[]const u8 {
        const input = try words(self.allocator, sel, args);
        defer self.allocator.free(input);
        return self.send(input, sender, value);
    }

    /// Runs a system call with rollback on failure; returns the failure.
    pub fn sys(self: *Env, input: []const u8, value: u256) !?staking.StakingError {
        var snap = try self.snapshot();
        const res = staking.syscall(self.mem.state(), self.rev, input, value) catch |err| {
            self.restore(&snap);
            return err;
        };
        if (res != null) {
            self.restore(&snap);
            return res;
        }
        self.drop(&snap);
        return null;
    }

    pub fn snapshotSyscall(self: *Env) !?staking.StakingError {
        return self.sys(&.{ 0x15, 0x7e, 0xeb, 0x21 }, 0);
    }

    pub fn epochChange(self: *Env, epoch: u64) !?staking.StakingError {
        const input = try words(self.allocator, constants.selector.ON_EPOCH_CHANGE, &.{epoch});
        defer self.allocator.free(input);
        return self.sys(input, 0);
    }

    pub fn reward(self: *Env, author: Address, amount: u256) !?staking.StakingError {
        const input = try words(self.allocator, constants.selector.REWARD, &.{author.toU256()});
        defer self.allocator.free(input);
        return self.sys(input, amount);
    }

    /// `skip_to_next_epoch()`: snapshot then epoch + 1.
    pub fn nextEpoch(self: *Env) !void {
        if (try self.snapshotSyscall()) |e| return e.toError();
        const epoch = try keys.epoch(self.mem.state()).load();
        if (try self.epochChange(epoch + 1)) |e| return e.toError();
    }

    pub const Validator = struct { id: u64, sign_address: Address };
    pub const AddResult = union(enum) { ok: Validator, revert: []const u8 };

    /// `add_validator(auth, stake, commission, secret)`; returns the revert on failure.
    pub fn addValidator(self: *Env, auth: Address, stake: u256, commission: u256, secret: u256) !AddResult {
        return self.addSigned(try craftRaw(auth, stake, commission, secret), auth, stake);
    }

    /// Submits pre-built `addValidator` material from `auth` with `value`.
    pub fn addSigned(self: *Env, signed: Signed, auth: Address, value: u256) !AddResult {
        const input = try encodeAddValidator(self.allocator, signed);
        defer self.allocator.free(input);
        const res = try self.call(input, auth, value);
        defer self.allocator.free(res.output);
        if (res.revert) |msg| return .{ .revert = msg };
        const id = std.mem.readInt(u64, res.output[24..32], .big);
        return .{ .ok = .{ .id = id, .sign_address = signed.sign_address } };
    }

    /// `addValidator` that must succeed.
    pub fn mustAddValidator(self: *Env, auth: Address, stake: u256, commission: u256, secret: u256) !Validator {
        return switch (try self.addValidator(auth, stake, commission, secret)) {
            .ok => |v| v,
            .revert => error.TestUnexpectedResult,
        };
    }

    /// Calls a getter and returns its owned output (`error.TestUnexpectedResult` on revert).
    pub fn view(self: *Env, sel: u32, args: []const u256) ![]u8 {
        const input = try words(self.allocator, sel, args);
        defer self.allocator.free(input);
        const res = try self.call(input, Address.ZERO, 0);
        if (res.revert != null) return error.TestUnexpectedResult;
        return res.output;
    }
};

/// First four words of an ABI output.
pub fn head4(output: []const u8) [4]u256 {
    return .{ word(output, 0), word(output, 1), word(output, 2), word(output, 3) };
}

/// Word `i` of an ABI output.
pub fn word(output: []const u8, i: usize) u256 {
    return std.mem.readInt(u256, output[32 * i ..][0..32], .big);
}

/// Asserts log `index` has exactly `topics` and the data words `data`.
pub fn expectLog(env: *const Env, index: usize, topics: []const u256, data: []const u256) !void {
    const log = env.mem.logs.items[index];
    try std.testing.expectEqualSlices(u256, topics, log.topics);
    try std.testing.expectEqual(data.len * 32, log.data.len);
    for (data, 0..) |w, i| try std.testing.expectEqual(w, word(log.data, i));
}
