//! Transaction-scoped runtime state for EIP-8141 Frame Transactions (Type 0x06),
//! EIP-8250 Keyed Nonces, and EIP-8288 Recursive PQ/STARK Proof Aggregation Claims.

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address.Address;

pub const MAX_FRAMES: usize = 64;
pub const MAX_VERIFY_GAS: u64 = 5_000_000;

/// EIP-8141 dedicated protocol entry-point caller (`0x00...00aa`).
/// NEVER reuse `SYSTEM_ADDRESS` (`0xff...fffe`), which is reserved for EIP-4788/2935/7002/7251.
pub const ENTRY_POINT_ADDRESS: Address = Address.fromU256(0xaa);

/// EIP-8250 persistent keyed-nonce storage address (`0x00...8250`).
/// Keyed nonces with `nonce_key != 0` are stored at slot `keccak256(sender[20] || nonce_key_be[24])`.
pub const EIP8250_NONCE_MANAGER: Address = Address.fromU256(0x8250);

pub const FrameMode = enum(u8) {
    default = 0,
    verify = 1,
    sender = 2,
};

pub const TxFrame = struct {
    mode: FrameMode = .default,
    target: Address,
    gas_limit: u64,
    data: []const u8 = &.{},
};

pub const Eip8288Claim = extern struct {
    scheme: u8,
    data_hash: [32]u8,
    vk_hash: [32]u8,

    pub fn encode(self: Eip8288Claim) [65]u8 {
        var out: [65]u8 = undefined;
        out[0] = self.scheme;
        @memcpy(out[1..33], &self.data_hash);
        @memcpy(out[33..65], &self.vk_hash);
        return out;
    }
};

pub const ApproveError = error{
    InvalidFrameMode,
    NestedCallNotAllowed,
    UnauthorizedApprover,
    DoubleApproval,
    InvalidScope,
};

/// Compute the deterministic EIP-8250 storage slot for `(sender, nonce_key)`.
pub fn keyedNonceSlot(sender: Address, nonce_key: u192) u256 {
    var preimage: [44]u8 = undefined;
    @memcpy(preimage[0..20], &sender.bytes);
    std.mem.writeInt(u192, preimage[20..44], nonce_key, .big);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(&preimage, &hash, .{});
    return std.mem.readInt(u256, &hash, .big);
}

pub const FrameTxState = struct {
    sender: Address,
    nonce_key: u192 = 0,
    nonce_seq: u64 = 0,
    max_priority_fee_per_gas: u256 = 0,
    max_fee_per_gas: u256 = 0,
    max_fee_per_blob_gas: u256 = 0,
    signing_hash: [32]u8 = @splat(0),
    frames: []const TxFrame = &.{},
    frame_statuses: [MAX_FRAMES]u8 = @splat(0),
    claims: []const Eip8288Claim = &.{},
    current_frame_index: usize = 0,
    execution_approved: bool = false,
    payment_approved: bool = false,
    payer: ?Address = null,
    /// Set true when `APPROVE` succeeds in the current `VERIFY` frame; reset before each frame.
    approved_in_current_frame: bool = false,

    pub fn currentFrame(self: *const FrameTxState) ?TxFrame {
        if (self.current_frame_index >= self.frames.len) return null;
        return self.frames[self.current_frame_index];
    }

    pub fn keyedNonce(self: *const FrameTxState) u256 {
        return (@as(u256, self.nonce_key) << 64) | @as(u256, self.nonce_seq);
    }

    /// Apply EIP-8141 `APPROVE` opcode transition with strict authority enforcement:
    /// - Must execute at top level of the frame (`call_depth == 0`, no nested sub-calls).
    /// - Current frame mode must be `.verify`.
    /// - Executing account (`ADDRESS`) must equal `current_frame.target`.
    /// - Scope 0 (execution) or 2 (both) requires `current_frame.target == tx.sender`.
    /// - Scope 1 (payment) or 2 (both) records `payer = current_frame.target`.
    /// - Monotonic: re-approving an already-set execution or payment bit is rejected.
    pub fn applyApprove(
        self: *FrameTxState,
        scope: u8,
        executing_address: Address,
        call_depth: u32,
    ) ApproveError!void {
        if (call_depth != 0) return error.NestedCallNotAllowed;
        const cur = self.currentFrame() orelse return error.InvalidFrameMode;
        if (cur.mode != .verify) return error.InvalidFrameMode;
        if (!executing_address.equals(cur.target)) return error.UnauthorizedApprover;

        switch (scope) {
            0 => {
                if (!cur.target.equals(self.sender)) return error.UnauthorizedApprover;
                if (self.execution_approved) return error.DoubleApproval;
                self.execution_approved = true;
            },
            1 => {
                if (self.payment_approved) return error.DoubleApproval;
                self.payment_approved = true;
                self.payer = cur.target;
            },
            2 => {
                if (!cur.target.equals(self.sender)) return error.UnauthorizedApprover;
                if (self.execution_approved or self.payment_approved) return error.DoubleApproval;
                self.execution_approved = true;
                self.payment_approved = true;
                self.payer = cur.target;
            },
            else => return error.InvalidScope,
        }
        self.approved_in_current_frame = true;
    }

    /// Canonical EIP-8141 `TXPARAMLOAD` scalar lookup (shared with `guillotine-mini`).
    pub fn readTxParam(self: *const FrameTxState, param_id: u256) u256 {
        if (param_id > 0x0a) return 0;
        return switch (@as(u8, @intCast(param_id))) {
            0x00 => 6, // Frame transaction type 0x06
            0x01 => self.keyedNonce(),
            0x02 => self.sender.toU256(),
            0x03 => self.max_priority_fee_per_gas,
            0x04 => self.max_fee_per_gas,
            0x05 => self.max_fee_per_blob_gas,
            0x06 => self.frames.len,
            0x07 => self.current_frame_index,
            0x08 => std.mem.readInt(u256, &self.signing_hash, .big),
            0x09 => (@as(u256, @intFromBool(self.payment_approved)) << 1) | @as(u256, @intFromBool(self.execution_approved)),
            0x0a => self.claims.len,
            else => 0,
        };
    }

    /// Byte length returned by `TXPARAMSIZE`.
    pub fn readTxParamSize(_: *const FrameTxState, param_id: u256) u256 {
        return if (param_id <= 0x0a) 32 else 0;
    }

    /// Read frame `frame_idx`'s payload slice. Per EIP-8141, `VERIFY` frame calldata
    /// is masked to empty when inspected from any other frame.
    pub fn readFrameData(self: *const FrameTxState, frame_idx: usize) []const u8 {
        if (frame_idx >= self.frames.len) return &.{};
        const target_frame = self.frames[frame_idx];
        if (target_frame.mode == .verify and frame_idx != self.current_frame_index) {
            return &.{};
        }
        return target_frame.data;
    }

    /// Read metadata for frame `frame_idx`:
    /// 0 = mode, 1 = target address, 2 = gas_limit, 3 = status (0/1).
    pub fn readFrameParam(self: *const FrameTxState, frame_idx: usize, field_id: u256) u256 {
        if (frame_idx >= self.frames.len or field_id > 3) return 0;
        const f = self.frames[frame_idx];
        return switch (@as(u8, @intCast(field_id))) {
            0 => @backingInt(f.mode),
            1 => f.target.toU256(),
            2 => f.gas_limit,
            3 => if (frame_idx < self.frame_statuses.len) self.frame_statuses[frame_idx] else 0,
            else => 0,
        };
    }
};

test "FrameTxState enforces sender authority, depth 0, single approval, and VERIFY masking" {
    const testing = std.testing;
    const sender = Address.fromU256(0x1111);
    const sponsor = Address.fromU256(0x2222);
    const attacker = Address.fromU256(0xbad1);
    const frames = [_]TxFrame{
        .{ .mode = .verify, .target = sender, .gas_limit = 100_000, .data = "secret-sig" },
        .{ .mode = .verify, .target = sponsor, .gas_limit = 100_000, .data = "sponsor-sig" },
        .{ .mode = .sender, .target = sponsor, .gas_limit = 100_000, .data = "call" },
    };
    var st = FrameTxState{
        .sender = sender,
        .nonce_key = 5,
        .nonce_seq = 9,
        .frames = &frames,
        .current_frame_index = 0,
    };
    try testing.expectEqual(@as(u256, (5 << 64) | 9), st.readTxParam(0x01));
    try testing.expectEqualStrings("secret-sig", st.readFrameData(0));

    // Nested call or wrong executing address cannot approve.
    try testing.expectError(error.NestedCallNotAllowed, st.applyApprove(0, sender, 1));
    try testing.expectError(error.UnauthorizedApprover, st.applyApprove(0, attacker, 0));

    // Sender approves execution at depth 0.
    try st.applyApprove(0, sender, 0);
    try testing.expect(st.execution_approved);
    try testing.expect(!st.payment_approved);
    try testing.expect(st.approved_in_current_frame);
    try testing.expectError(error.DoubleApproval, st.applyApprove(0, sender, 0));
    try testing.expectError(error.DoubleApproval, st.applyApprove(2, sender, 0));

    // Sponsor frame cannot approve execution (target != sender), but CAN approve payment (scope 1).
    st.current_frame_index = 1;
    st.approved_in_current_frame = false;
    try testing.expectError(error.UnauthorizedApprover, st.applyApprove(0, sponsor, 0));
    try testing.expectError(error.UnauthorizedApprover, st.applyApprove(2, sponsor, 0));
    try st.applyApprove(1, sponsor, 0);
    try testing.expect(st.payment_approved);
    try testing.expect(st.payer.?.equals(sponsor));

    // SENDER frame masks VERIFY calldata and forbids APPROVE.
    st.current_frame_index = 2;
    try testing.expectEqual(@as(usize, 0), st.readFrameData(0).len);
    try testing.expectEqualStrings("call", st.readFrameData(2));
    try testing.expectError(error.InvalidFrameMode, st.applyApprove(0, sender, 0));
}
