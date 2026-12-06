//! Plasma paymaster admission policy for zero-fee USDT0 transfers.
//!
//! Plasma's zero-fee lane is not an execution-client rule: mainnet runs stock
//! Reth, and a Plasma Foundation relayer submits signed USDT0 authorizations
//! and pays the XPL gas. Plasma publishes no selector list, gas cap, or rate
//! limit, so `Policy` carries operator-supplied limits instead of constants.
//!
//! The policy sponsors XPL gas only for direct calls to the USDT0 token whose
//! selector is `transfer`, `transferFrom`, `permit`, or the EIP-3009
//! `transferWithAuthorization` that the live token exposes. Every sponsored
//! call must carry zero XPL value, canonical ABI calldata, and a gas limit
//! within the per-call cap. Each sender gets a fixed number of sponsored calls
//! per rolling window.
//!
//! This module is pure. `host.zig` persists one `RateWindow` per sender in the
//! paymaster account's storage so the ledger rolls back with the transaction.

const std = @import("std");
const primitives = @import("voltaire");

pub const Address = primitives.Address;

/// `transfer(address,uint256)`.
pub const SELECTOR_TRANSFER: u32 = 0xa9059cbb;
/// `transferFrom(address,address,uint256)`.
pub const SELECTOR_TRANSFER_FROM: u32 = 0x23b872dd;
/// `permit(address,address,uint256,uint256,uint8,bytes32,bytes32)` (EIP-2612).
pub const SELECTOR_PERMIT: u32 = 0xd505accf;
/// `transferWithAuthorization(address,address,uint256,uint256,uint256,bytes32,uint8,bytes32,bytes32)` (EIP-3009).
pub const SELECTOR_TRANSFER_WITH_AUTHORIZATION: u32 = 0xe3ee160e;

pub const PaymasterError = error{
    NotSponsoredToken,
    NotSponsoredSelector,
    MalformedCalldata,
    ValueNotZero,
    GasLimitExceedsSponsorCap,
    RateLimitExceeded,
};

/// USDT0 entry points the paymaster sponsors.
pub const SponsoredCall = enum {
    transfer,
    transfer_from,
    permit,
    transfer_with_authorization,

    pub const ALL = [_]SponsoredCall{ .transfer, .transfer_from, .permit, .transfer_with_authorization };

    pub fn selector(self: SponsoredCall) u32 {
        return switch (self) {
            .transfer => SELECTOR_TRANSFER,
            .transfer_from => SELECTOR_TRANSFER_FROM,
            .permit => SELECTOR_PERMIT,
            .transfer_with_authorization => SELECTOR_TRANSFER_WITH_AUTHORIZATION,
        };
    }

    /// Number of leading 32-byte arguments that are ABI addresses.
    pub fn addressArgs(self: SponsoredCall) usize {
        return switch (self) {
            .transfer => 1,
            .transfer_from, .permit, .transfer_with_authorization => 2,
        };
    }

    /// Total number of 32-byte arguments.
    pub fn argCount(self: SponsoredCall) usize {
        return switch (self) {
            .transfer => 2,
            .transfer_from => 3,
            .permit => 7,
            .transfer_with_authorization => 9,
        };
    }

    /// Exact calldata length: selector plus static arguments.
    pub fn calldataLen(self: SponsoredCall) usize {
        return 4 + 32 * self.argCount();
    }

    pub fn fromSelector(sel: u32) ?SponsoredCall {
        return switch (sel) {
            SELECTOR_TRANSFER => .transfer,
            SELECTOR_TRANSFER_FROM => .transfer_from,
            SELECTOR_PERMIT => .permit,
            SELECTOR_TRANSFER_WITH_AUTHORIZATION => .transfer_with_authorization,
            else => null,
        };
    }
};

/// Sponsorship limits enforced per call and per sender.
pub const Policy = struct {
    /// Largest sponsored `gas_limit`.
    gas_cap: u64,
    /// Length of the rate-limit window in seconds.
    window_seconds: u64,
    /// Sponsored calls one sender may make per window.
    max_calls_per_window: u32,
    /// Priority fee per gas the paymaster pays the block beneficiary.
    priority_fee_per_gas: u256 = 0,
};

/// One call submitted to the sponsored lane.
pub const Request = struct {
    to: Address,
    value: u256,
    gas_limit: u64,
    input: []const u8,
};

/// Classify `input` as a sponsored USDT0 call with canonical static ABI encoding.
pub fn classify(input: []const u8) PaymasterError!SponsoredCall {
    if (input.len < 4) return error.NotSponsoredSelector;
    const call = SponsoredCall.fromSelector(std.mem.readInt(u32, input[0..4], .big)) orelse {
        return error.NotSponsoredSelector;
    };
    if (input.len != call.calldataLen()) return error.MalformedCalldata;
    // ABI addresses are left-padded with 12 zero bytes.
    for (0..call.addressArgs()) |arg| {
        const word = input[4 + 32 * arg ..][0..12];
        if (!std.mem.allEqual(u8, word, 0)) return error.MalformedCalldata;
    }
    return call;
}

/// Check `request` against the static sponsorship rules of `policy` for `token`.
pub fn validate(policy: Policy, token: Address, request: Request) PaymasterError!SponsoredCall {
    if (!request.to.equals(token)) return error.NotSponsoredToken;
    if (request.value != 0) return error.ValueNotZero;
    if (request.gas_limit > policy.gas_cap) return error.GasLimitExceedsSponsorCap;
    return classify(request.input);
}

/// Per-sender rate-limit state: window start time and calls used in it.
pub const RateWindow = struct {
    start: u64 = 0,
    count: u32 = 0,

    /// Storage word layout: bits `[95:32]` window start, bits `[31:0]` call count.
    pub fn pack(self: RateWindow) u256 {
        return (@as(u256, self.start) << 32) | self.count;
    }

    pub fn unpack(word: u256) RateWindow {
        return .{
            .start = @truncate(word >> 32),
            .count = @truncate(word),
        };
    }
};

/// Admit one sponsored call at block time `now`, returning the updated window.
/// A window that has elapsed, or that starts after `now`, restarts at `now`.
pub fn admit(policy: Policy, window: RateWindow, now: u64) PaymasterError!RateWindow {
    const expired = now < window.start or now - window.start >= policy.window_seconds;
    const current: RateWindow = if (expired) .{ .start = now, .count = 0 } else window;
    if (current.count >= policy.max_calls_per_window) return error.RateLimitExceeded;
    return .{ .start = current.start, .count = current.count + 1 };
}

/// Paymaster storage slot holding the `RateWindow` of `sender`.
pub fn ledgerSlot(sender: Address) u256 {
    return std.mem.readInt(u160, &sender.bytes, .big);
}

const testing = std.testing;

const TOKEN = Address.fromU256(0x70CE);
const POLICY = Policy{ .gas_cap = 100_000, .window_seconds = 86_400, .max_calls_per_window = 2 };

fn encode(comptime call: SponsoredCall) [call.calldataLen()]u8 {
    var out: [call.calldataLen()]u8 = @splat(0);
    std.mem.writeInt(u32, out[0..4], call.selector(), .big);
    out[4 + 31] = 0x0b;
    return out;
}

test "Plasma paymaster classifies transfer, transferFrom, permit, and transferWithAuthorization" {
    inline for (SponsoredCall.ALL) |call| {
        const data = encode(call);
        try testing.expectEqual(call, try classify(&data));
        try testing.expectEqual(call, SponsoredCall.fromSelector(call.selector()).?);
        try testing.expectError(error.MalformedCalldata, classify(data[0 .. data.len - 1]));
    }
    try testing.expectEqual(@as(usize, 68), SponsoredCall.transfer.calldataLen());
    try testing.expectEqual(@as(usize, 100), SponsoredCall.transfer_from.calldataLen());
    try testing.expectEqual(@as(usize, 228), SponsoredCall.permit.calldataLen());
    try testing.expectEqual(@as(usize, 292), SponsoredCall.transfer_with_authorization.calldataLen());

    // approve(address,uint256) is not sponsored.
    var approve = encode(.transfer);
    std.mem.writeInt(u32, approve[0..4], 0x095ea7b3, .big);
    try testing.expectError(error.NotSponsoredSelector, classify(&approve));
    try testing.expectError(error.NotSponsoredSelector, classify(&.{ 0xa9, 0x05, 0x9c }));

    var dirty = encode(.transfer);
    dirty[4] = 1;
    try testing.expectError(error.MalformedCalldata, classify(&dirty));
}

test "Plasma paymaster validates token, value, and gas cap" {
    const data = encode(.transfer);
    const ok = Request{ .to = TOKEN, .value = 0, .gas_limit = 100_000, .input = &data };
    try testing.expectEqual(SponsoredCall.transfer, try validate(POLICY, TOKEN, ok));

    var bad = ok;
    bad.to = Address.fromU256(0xBAD);
    try testing.expectError(error.NotSponsoredToken, validate(POLICY, TOKEN, bad));
    bad = ok;
    bad.value = 1;
    try testing.expectError(error.ValueNotZero, validate(POLICY, TOKEN, bad));
    bad = ok;
    bad.gas_limit = 100_001;
    try testing.expectError(error.GasLimitExceedsSponsorCap, validate(POLICY, TOKEN, bad));
}

test "Plasma paymaster rate window admits, limits, and rolls over" {
    const first = try admit(POLICY, .{}, 1_000_000);
    try testing.expectEqual(RateWindow{ .start = 1_000_000, .count = 1 }, first);
    const second = try admit(POLICY, first, 1_000_500);
    try testing.expectEqual(@as(u32, 2), second.count);
    try testing.expectError(error.RateLimitExceeded, admit(POLICY, second, 1_086_399));

    const rolled = try admit(POLICY, second, 1_086_400);
    try testing.expectEqual(RateWindow{ .start = 1_086_400, .count = 1 }, rolled);
    // A window dated after `now` (reorg to an earlier timestamp) restarts.
    try testing.expectEqual(@as(u64, 5), (try admit(POLICY, second, 5)).start);

    try testing.expectEqual(second, RateWindow.unpack(second.pack()));
    try testing.expectEqual(@as(u256, 0xB0B), ledgerSlot(Address.fromU256(0xB0B)));
}
