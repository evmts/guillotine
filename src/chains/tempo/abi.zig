//! ABI selectors, event topics, custom errors and calldata decoding for the Tempo
//! native precompiles.
//!
//! Signatures are copied from `tempoxyz/tempo`
//! `crates/contracts/src/precompiles/{tip20,tip_fee_manager,nonce,common_errors}.rs`.
//! Decoding follows `abi_decoder_config_for_spec` before T11: non-strict, so only
//! the low 20 bytes of an address word are read and trailing calldata is ignored;
//! calldata shorter than the arguments reverts with empty data.

const std = @import("std");
const primitives = @import("voltaire");
const storage = @import("storage.zig");

pub const Address = primitives.Address;
const Keccak256 = std.crypto.hash.sha3.Keccak256;

fn keccak(comptime text: []const u8) [32]u8 {
    @setEvalBranchQuota(20_000_000);
    var out: [32]u8 = undefined;
    Keccak256.hash(text, &out, .{});
    return out;
}

/// 4-byte function or custom-error selector of `signature`.
pub fn selector(comptime signature: []const u8) [4]u8 {
    @setEvalBranchQuota(20_000_000);
    const hash = comptime keccak(signature);
    return hash[0..4].*;
}

/// 32-byte event topic (or role id) of `signature`.
pub fn topic(comptime signature: []const u8) u256 {
    @setEvalBranchQuota(20_000_000);
    const hash = comptime keccak(signature);
    return comptime std.mem.readInt(u256, &hash, .big);
}

/// TIP-20 (`ITIP20`, `IRolesAuth`) selectors, events, errors and role ids.
pub const tip20 = struct {
    pub const decimals = selector("decimals()");
    pub const total_supply = selector("totalSupply()");
    pub const quote_token = selector("quoteToken()");
    pub const next_quote_token = selector("nextQuoteToken()");
    pub const balance_of = selector("balanceOf(address)");
    pub const transfer = selector("transfer(address,uint256)");
    pub const approve = selector("approve(address,uint256)");
    pub const allowance = selector("allowance(address,address)");
    pub const transfer_from = selector("transferFrom(address,address,uint256)");
    pub const mint = selector("mint(address,uint256)");
    pub const burn = selector("burn(uint256)");
    pub const supply_cap = selector("supplyCap()");
    pub const paused = selector("paused()");
    pub const transfer_policy_id = selector("transferPolicyId()");
    pub const transfer_with_memo = selector("transferWithMemo(address,uint256,bytes32)");
    pub const transfer_from_with_memo = selector("transferFromWithMemo(address,address,uint256,bytes32)");
    pub const has_role = selector("hasRole(address,bytes32)");
    pub const issuer_role_getter = selector("ISSUER_ROLE()");
    pub const distribute_reward = selector("distributeReward(uint256)");

    /// Selectors upstream dispatches at T0 that this module does not implement.
    pub const unmodeled = [_][4]u8{
        selector("name()"),
        selector("symbol()"),
        selector("currency()"),
        selector("mintWithMemo(address,uint256,bytes32)"),
        selector("burnWithMemo(uint256,bytes32)"),
        selector("burnBlocked(address,uint256)"),
        selector("changeTransferPolicyId(uint64)"),
        selector("setSupplyCap(uint256)"),
        selector("pause()"),
        selector("unpause()"),
        selector("setNextQuoteToken(address)"),
        selector("completeQuoteTokenUpdate()"),
        selector("PAUSE_ROLE()"),
        selector("UNPAUSE_ROLE()"),
        selector("BURN_BLOCKED_ROLE()"),
        selector("getRoleAdmin(bytes32)"),
        selector("grantRole(bytes32,address)"),
        selector("revokeRole(bytes32,address)"),
        selector("renounceRole(bytes32)"),
        selector("setRoleAdmin(bytes32,bytes32)"),
        selector("nonces(address)"),
        selector("DOMAIN_SEPARATOR()"),
        selector("permit(address,address,uint256,uint256,uint8,bytes32,bytes32)"),
        distribute_reward,
        selector("setRewardRecipient(address)"),
        selector("claimRewards()"),
        selector("optedInSupply()"),
        selector("globalRewardPerToken()"),
        selector("userRewardInfo(address)"),
        selector("getPendingRewards(address)"),
    };

    pub const ISSUER_ROLE = topic("ISSUER_ROLE");

    pub const Transfer = topic("Transfer(address,address,uint256)");
    pub const Approval = topic("Approval(address,address,uint256)");
    pub const Mint = topic("Mint(address,uint256)");
    pub const Burn = topic("Burn(address,uint256)");
    pub const TransferWithMemo = topic("TransferWithMemo(address,address,uint256,bytes32)");

    pub const InsufficientBalance = selector("InsufficientBalance(uint256,uint256,address)");
    pub const InsufficientAllowance = selector("InsufficientAllowance()");
    pub const SupplyCapExceeded = selector("SupplyCapExceeded()");
    pub const PolicyForbids = selector("PolicyForbids()");
    pub const InvalidRecipient = selector("InvalidRecipient()");
    pub const ContractPaused = selector("ContractPaused()");
    pub const InvalidCurrency = selector("InvalidCurrency()");
    pub const InvalidToken = selector("InvalidToken()");
    pub const Uninitialized = selector("Uninitialized()");
    pub const Unauthorized = selector("Unauthorized()");
};

/// Fee manager (`IFeeManager`) and Fee AMM (`ITIPFeeAMM`) ABI.
pub const fee_manager = struct {
    pub const user_tokens = selector("userTokens(address)");
    pub const validator_tokens = selector("validatorTokens(address)");
    pub const set_user_token = selector("setUserToken(address)");
    pub const set_validator_token = selector("setValidatorToken(address)");
    pub const distribute_fees = selector("distributeFees(address,address)");
    pub const collected_fees = selector("collectedFees(address,address)");
    pub const m = selector("M()");
    pub const n = selector("N()");
    pub const scale = selector("SCALE()");
    pub const min_liquidity = selector("MIN_LIQUIDITY()");
    pub const get_pool_id = selector("getPoolId(address,address)");
    pub const get_pool = selector("getPool(address,address)");
    pub const pools = selector("pools(bytes32)");
    pub const mint = selector("mint(address,address,uint256,address)");
    pub const burn = selector("burn(address,address,uint256,address)");
    pub const total_supply = selector("totalSupply(bytes32)");
    pub const liquidity_balances = selector("liquidityBalances(bytes32,address)");
    pub const rebalance_swap = selector("rebalanceSwap(address,address,uint256,address)");

    pub const UserTokenSet = topic("UserTokenSet(address,address)");
    pub const ValidatorTokenSet = topic("ValidatorTokenSet(address,address)");
    pub const FeesDistributed = topic("FeesDistributed(address,address,uint256)");
    pub const Mint = topic("Mint(address,address,address,address,uint256,uint256)");
    pub const Burn = topic("Burn(address,address,address,uint256,uint256,uint256,address)");
    pub const RebalanceSwap = topic("RebalanceSwap(address,address,address,uint256,uint256)");

    pub const InvalidToken = selector("InvalidToken()");
    pub const CannotChangeWithinBlock = selector("CannotChangeWithinBlock()");
    pub const IdenticalAddresses = selector("IdenticalAddresses()");
    pub const InsufficientLiquidity = selector("InsufficientLiquidity()");
    pub const InsufficientReserves = selector("InsufficientReserves()");
    pub const InvalidAmount = selector("InvalidAmount()");
    pub const DivisionByZero = selector("DivisionByZero()");
    pub const InvalidSwapCalculation = selector("InvalidSwapCalculation()");
};

/// Nonce manager (`INonce`) ABI.
pub const nonce = struct {
    pub const get_nonce = selector("getNonce(address,uint256)");
    pub const NonceIncremented = topic("NonceIncremented(address,uint256,uint64)");
    pub const ProtocolNonceNotSupported = selector("ProtocolNonceNotSupported()");
    pub const InvalidNonceKey = selector("InvalidNonceKey()");
    pub const NonceOverflow = selector("NonceOverflow()");
    pub const ExpiringNonceReplay = selector("ExpiringNonceReplay()");
    pub const ExpiringNonceSetFull = selector("ExpiringNonceSetFull()");
    pub const InvalidExpiringNonceExpiry = selector("InvalidExpiringNonceExpiry()");
};

pub const UnknownFunctionSelector = selector("UnknownFunctionSelector(bytes4)");
pub const DelegateCallNotAllowed = selector("DelegateCallNotAllowed()");
pub const StaticCallNotAllowed = selector("StaticCallNotAllowed()");
/// Solidity `Panic(uint256)`; code `0x11` is arithmetic under/overflow.
pub const Panic = selector("Panic(uint256)");
pub const PANIC_UNDER_OVERFLOW: u256 = 0x11;

/// The selector of `input`, or null when shorter than 4 bytes.
pub fn selectorOf(input: []const u8) ?[4]u8 {
    if (input.len < 4) return null;
    return input[0..4].*;
}

/// Calldata argument reader. A missing word reverts with empty data.
pub const Args = struct {
    ctx: *storage.Ctx,
    data: []const u8,

    pub fn init(ctx: *storage.Ctx, input: []const u8) Args {
        return .{ .ctx = ctx, .data = if (input.len >= 4) input[4..] else &.{} };
    }

    pub fn word(self: Args, index: usize) storage.Error!u256 {
        const start = index * 32;
        if (self.data.len < start + 32) return self.ctx.revertEmpty();
        return std.mem.readInt(u256, self.data[start..][0..32], .big);
    }

    pub fn address(self: Args, index: usize) storage.Error!Address {
        return storage.wordAddress(try self.word(index));
    }
};

/// Revert with `UnknownFunctionSelector(bytes4)`: the selector is left-aligned in its word.
pub fn unknownSelector(ctx: *storage.Ctx, sel: [4]u8) storage.Error {
    const word = @as(u256, std.mem.readInt(u32, &sel, .big)) << 224;
    return ctx.revertWords(UnknownFunctionSelector, &.{word});
}

/// Revert with `Panic(0x11)`, the upstream encoding of checked-math failure.
pub fn panicUnderOverflow(ctx: *storage.Ctx) storage.Error {
    return ctx.revertWords(Panic, &.{PANIC_UNDER_OVERFLOW});
}

const testing = std.testing;
const MemState = @import("mem_state_test.zig").MemState;

test "selectors and topics match the canonical ERC-20 and Solidity values" {
    try testing.expectEqualSlices(u8, &.{ 0xa9, 0x05, 0x9c, 0xbb }, &tip20.transfer);
    try testing.expectEqualSlices(u8, &.{ 0x70, 0xa0, 0x82, 0x31 }, &tip20.balance_of);
    try testing.expectEqualSlices(u8, &.{ 0x23, 0xb8, 0x72, 0xdd }, &tip20.transfer_from);
    try testing.expectEqualSlices(u8, &.{ 0x09, 0x5e, 0xa7, 0xb3 }, &tip20.approve);
    try testing.expectEqualSlices(u8, &.{ 0x4e, 0x48, 0x7b, 0x71 }, &Panic);
    try testing.expectEqual(
        @as(u256, 0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef),
        tip20.Transfer,
    );
    try testing.expectEqual(@as(usize, 30), tip20.unmodeled.len);
    for (tip20.unmodeled, 0..) |a, i| {
        try testing.expect(!std.mem.eql(u8, &a, &tip20.transfer));
        for (tip20.unmodeled[i + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, &a, &b));
    }
}

test "Args decodes words non-strictly and reverts empty on short calldata" {
    var mem = MemState.init(testing.allocator);
    defer mem.deinit();
    var ctx = storage.Ctx{ .state = mem.state() };
    var input: [4 + 64 + 3]u8 = @splat(0xff);
    @memset(input[4..36], 0xee);
    const args = Args.init(&ctx, &input);
    // Dirty upper bytes of an address word are ignored before T11.
    try testing.expectEqual(@as(u8, 0xee), (try args.address(0)).bytes[0]);
    try testing.expectEqual(std.math.maxInt(u256), try args.word(1));
    try testing.expectError(error.Revert, args.word(2));
    try testing.expectEqual(@as(usize, 0), ctx.revertData().len);
    try testing.expect(selectorOf(input[0..3]) == null);

    try testing.expectEqual(error.Revert, unknownSelector(&ctx, .{ 0xde, 0xad, 0xbe, 0xef }));
    try testing.expectEqualSlices(u8, &UnknownFunctionSelector, ctx.revertData()[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef, 0 }, ctx.revertData()[4..9]);
    try testing.expectEqual(error.Revert, panicUnderOverflow(&ctx));
    try testing.expectEqual(@as(u8, 0x11), ctx.revertData()[35]);
}
