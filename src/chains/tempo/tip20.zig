//! TIP-20 token precompile (every address with the `0x20C0…` prefix).
//!
//! Mirrors `tempoxyz/tempo` `crates/precompiles/src/tip20/{mod,dispatch,rewards,roles}.rs`
//! at T0: the same storage layout, the same sequence of metered reads and writes,
//! the same custom errors and events. Tokens under a custom TIP-403 policy (id >= 2)
//! and the selectors in `abi.tip20.unmodeled` return `error.Unmodeled`.

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");
const storage = @import("storage.zig");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;
const Ctx = storage.Ctx;
const sel = abi.tip20;
const aw = storage.addressWord;
const ZERO = primitives.ZERO_ADDRESS;

pub const DECIMALS: u8 = 6;
pub const USD_CURRENCY = "USD";
pub const ACC_PRECISION: u256 = 1_000_000_000_000_000_000;
pub const REJECT_ALL_POLICY_ID: u64 = 0;
pub const ALLOW_ALL_POLICY_ID: u64 = 1;

/// Storage slots (`tip20.layout.json`).
pub const slots = struct {
    pub const ROLES: u256 = 0;
    pub const CURRENCY: u256 = 4;
    pub const QUOTE_TOKEN: u256 = 6;
    /// `nextQuoteToken` in the low 20 bytes, `transferPolicyId` (`uint64`) above it.
    pub const NEXT_QUOTE_AND_POLICY: u256 = 7;
    pub const TOTAL_SUPPLY: u256 = 8;
    pub const BALANCES: u256 = 9;
    pub const ALLOWANCES: u256 = 10;
    pub const PAUSED: u256 = 12;
    pub const SUPPLY_CAP: u256 = 13;
    pub const GLOBAL_REWARD_PER_TOKEN: u256 = 15;
    pub const OPTED_IN_SUPPLY: u256 = 16;
    pub const USER_REWARD_INFO: u256 = 17;

    pub fn balance(account: Address) u256 {
        return storage.mapSlot(aw(account), BALANCES);
    }
    pub fn allowance(owner: Address, spender: Address) u256 {
        return storage.mapSlot2(aw(owner), aw(spender), ALLOWANCES);
    }
    pub fn role(account: Address, role_id: u256) u256 {
        return storage.mapSlot2(aw(account), role_id, ROLES);
    }
    pub fn rewardInfo(account: Address) u256 {
        return storage.mapSlot(aw(account), USER_REWARD_INFO);
    }
    pub fn policyWord(next_quote: Address, policy_id: u64) u256 {
        return aw(next_quote) | (@as(u256, policy_id) << 160);
    }
};

fn requireMutable(ctx: *Ctx) storage.Error!void {
    if (ctx.is_static) return ctx.revert(abi.StaticCallNotAllowed);
}

fn checkNotPaused(ctx: *Ctx, token: Address) anyerror!void {
    if ((try ctx.sload(token, slots.PAUSED)) & 0xff != 0) return ctx.revert(sel.ContractPaused);
}

fn validateRecipient(ctx: *Ctx, to: Address) storage.Error!void {
    if (to.equals(ZERO) or system_contracts.isTip20(to)) return ctx.revert(sel.InvalidRecipient);
}

/// `TIP403Registry::is_authorized_as` for the two built-in policies.
fn policyAllows(ctx: *Ctx, token: Address) anyerror!bool {
    const word = try ctx.sload(token, slots.NEXT_QUOTE_AND_POLICY);
    const policy_id: u64 = @truncate(word >> 160);
    return switch (policy_id) {
        ALLOW_ALL_POLICY_ID => true,
        REJECT_ALL_POLICY_ID => false,
        else => error.Unmodeled,
    };
}

/// `ensure_transfer_authorized`: both roles resolve to the same built-in answer.
pub fn ensureTransferAuthorized(ctx: *Ctx, token: Address) anyerror!void {
    if (!try policyAllows(ctx, token)) return ctx.revert(sel.PolicyForbids);
}

/// `validate_usd_currency`: TIP-20 prefix, then `currency() == "USD"`.
pub fn validateUsdCurrency(ctx: *Ctx, token: Address) anyerror!void {
    if (!system_contracts.isTip20(token)) return ctx.revert(sel.InvalidToken);
    if (!try storage.stringEquals(ctx, token, slots.CURRENCY, USD_CURRENCY)) {
        return ctx.revert(sel.InvalidCurrency);
    }
}

fn incrementBalance(ctx: *Ctx, token: Address, account: Address, amount: u256) anyerror!void {
    const slot = slots.balance(account);
    const current = try ctx.sload(token, slot);
    const next = std.math.add(u256, current, amount) catch return ctx.revert(sel.SupplyCapExceeded);
    try ctx.sstore(token, slot, next);
}

fn decrementBalance(ctx: *Ctx, token: Address, account: Address, amount: u256) anyerror!void {
    const slot = slots.balance(account);
    const current = try ctx.sload(token, slot);
    if (current < amount) return ctx.revertWords(sel.InsufficientBalance, &.{ current, amount, aw(token) });
    try ctx.sstore(token, slot, current - amount);
}

fn adjustOptedInSupply(ctx: *Ctx, token: Address, amount: u256, add: bool) anyerror!void {
    const current = (try ctx.sload(token, slots.OPTED_IN_SUPPLY)) & std.math.maxInt(u128);
    const next = (if (add) std.math.add(u256, current, amount) else std.math.sub(u256, current, amount)) catch
        return abi.panicUnderOverflow(ctx);
    if (next > std.math.maxInt(u128)) return abi.panicUnderOverflow(ctx);
    try ctx.sstore(token, slots.OPTED_IN_SUPPLY, next);
}

/// `update_rewards` before T8: settle `holder`'s accrued reward and return the
/// address its rewards go to (zero when opted out).
fn updateRewards(ctx: *Ctx, token: Address, holder: Address) anyerror!Address {
    const base = slots.rewardInfo(holder);
    const delegate = storage.wordAddress(try ctx.sload(token, base));
    const paid = try ctx.sload(token, base + 1);
    var balance = try ctx.sload(token, base + 2);
    const global = try ctx.sload(token, slots.GLOBAL_REWARD_PER_TOKEN);
    if (global < paid) return abi.panicUnderOverflow(ctx);
    const delta = global - paid;
    if (delta == 0) return delegate;

    if (!delegate.equals(ZERO)) {
        const held = try ctx.sload(token, slots.balance(holder));
        const scaled = std.math.mul(u256, held, delta) catch return abi.panicUnderOverflow(ctx);
        const reward = scaled / ACC_PRECISION;
        if (delegate.equals(holder)) {
            balance = std.math.add(u256, balance, reward) catch return abi.panicUnderOverflow(ctx);
        } else {
            const other = slots.rewardInfo(delegate);
            const other_delegate = try ctx.sload(token, other);
            const other_paid = try ctx.sload(token, other + 1);
            const other_balance = try ctx.sload(token, other + 2);
            const credited = std.math.add(u256, other_balance, reward) catch
                return abi.panicUnderOverflow(ctx);
            try ctx.sstore(token, other, other_delegate);
            try ctx.sstore(token, other + 1, other_paid);
            try ctx.sstore(token, other + 2, credited);
        }
    }
    try ctx.sstore(token, base, aw(delegate));
    try ctx.sstore(token, base + 1, global);
    try ctx.sstore(token, base + 2, balance);
    return delegate;
}

fn emitTransfer(ctx: *Ctx, token: Address, from: Address, to: Address, amount: u256) anyerror!void {
    var data: [32]u8 = undefined;
    std.mem.writeInt(u256, &data, amount, .big);
    try ctx.emit(token, &.{ sel.Transfer, aw(from), aw(to) }, &data);
}

/// `_transfer` before T8.
fn transferInner(ctx: *Ctx, token: Address, from: Address, to: Address, amount: u256) anyerror!void {
    const from_slot = slots.balance(from);
    const from_balance = try ctx.sload(token, from_slot);
    if (amount > from_balance) {
        return ctx.revertWords(sel.InsufficientBalance, &.{ from_balance, amount, aw(token) });
    }
    const from_delegate = try updateRewards(ctx, token, from);
    const to_delegate = try updateRewards(ctx, token, to);
    const from_in = !from_delegate.equals(ZERO);
    const to_in = !to_delegate.equals(ZERO);
    if (from_in and !to_in) try adjustOptedInSupply(ctx, token, amount, false);
    if (!from_in and to_in) try adjustOptedInSupply(ctx, token, amount, true);

    try ctx.sstore(token, from_slot, from_balance - amount);
    if (!to.equals(ZERO)) try incrementBalance(ctx, token, to, amount);
    try emitTransfer(ctx, token, from, to, amount);
}

/// `validate_transfer` + `_transfer` for a holder-initiated transfer.
pub fn transfer(ctx: *Ctx, token: Address, from: Address, to: Address, amount: u256) anyerror!void {
    try checkNotPaused(ctx, token);
    try validateRecipient(ctx, to);
    try ensureTransferAuthorized(ctx, token);
    try ctx.chargeTransientAccess();
    try transferInner(ctx, token, from, to, amount);
}

/// `system_transfer_from` before T5: pull `amount` from `from` into `caller`.
pub fn systemTransferFrom(ctx: *Ctx, token: Address, caller: Address, from: Address, amount: u256) anyerror!void {
    try transfer(ctx, token, from, caller, amount);
}

fn consumeAllowance(ctx: *Ctx, token: Address, owner: Address, spender: Address, amount: u256) anyerror!void {
    const slot = slots.allowance(owner, spender);
    const allowed = try ctx.sload(token, slot);
    if (amount > allowed) return ctx.revert(sel.InsufficientAllowance);
    if (allowed != std.math.maxInt(u256)) try ctx.sstore(token, slot, allowed - amount);
}

fn transferFrom(
    ctx: *Ctx,
    token: Address,
    spender: Address,
    from: Address,
    to: Address,
    amount: u256,
) anyerror!void {
    try checkNotPaused(ctx, token);
    try validateRecipient(ctx, to);
    try ensureTransferAuthorized(ctx, token);
    try consumeAllowance(ctx, token, from, spender, amount);
    try transferInner(ctx, token, from, to, amount);
}

fn emitMemo(ctx: *Ctx, token: Address, from: Address, to: Address, amount: u256, memo: u256) anyerror!void {
    var data: [32]u8 = undefined;
    std.mem.writeInt(u256, &data, amount, .big);
    try ctx.emit(token, &.{ sel.TransferWithMemo, aw(from), aw(to), memo }, &data);
}

fn checkIssuer(ctx: *Ctx, token: Address, account: Address) anyerror!void {
    if ((try ctx.sload(token, slots.role(account, sel.ISSUER_ROLE))) & 0xff == 0) {
        return ctx.revert(sel.Unauthorized);
    }
}

/// `mint` before T3: issuer only, capped by `supplyCap`.
fn mint(ctx: *Ctx, token: Address, sender: Address, to: Address, amount: u256) anyerror!void {
    try checkIssuer(ctx, token, sender);
    const supply = try ctx.sload(token, slots.TOTAL_SUPPLY);
    if (!try policyAllows(ctx, token)) return ctx.revert(sel.PolicyForbids);
    const next = std.math.add(u256, supply, amount) catch return abi.panicUnderOverflow(ctx);
    if (next > try ctx.sload(token, slots.SUPPLY_CAP)) return ctx.revert(sel.SupplyCapExceeded);
    const delegate = try updateRewards(ctx, token, to);
    if (!delegate.equals(ZERO)) try adjustOptedInSupply(ctx, token, amount, true);
    try ctx.sstore(token, slots.TOTAL_SUPPLY, next);
    try incrementBalance(ctx, token, to, amount);
    try emitTransfer(ctx, token, ZERO, to, amount);
    var data: [32]u8 = undefined;
    std.mem.writeInt(u256, &data, amount, .big);
    try ctx.emit(token, &.{ sel.Mint, aw(to) }, &data);
}

/// `burn` before T3: issuer burns its own balance.
fn burn(ctx: *Ctx, token: Address, sender: Address, amount: u256) anyerror!void {
    try checkIssuer(ctx, token, sender);
    try transferInner(ctx, token, sender, ZERO, amount);
    const supply = try ctx.sload(token, slots.TOTAL_SUPPLY);
    if (supply < amount) return ctx.revertWords(sel.InsufficientBalance, &.{ supply, amount, aw(token) });
    try ctx.sstore(token, slots.TOTAL_SUPPLY, supply - amount);
    var data: [32]u8 = undefined;
    std.mem.writeInt(u256, &data, amount, .big);
    try ctx.emit(token, &.{ sel.Burn, aw(sender) }, &data);
}

fn approve(ctx: *Ctx, token: Address, owner: Address, spender: Address, amount: u256) anyerror!void {
    const slot = slots.allowance(owner, spender);
    _ = try ctx.sload(token, slot);
    try ctx.chargeTransientAccess();
    try ctx.sstore(token, slot, amount);
    var data: [32]u8 = undefined;
    std.mem.writeInt(u256, &data, amount, .big);
    try ctx.emit(token, &.{ sel.Approval, aw(owner), aw(spender) }, &data);
}

/// `transfer_fee_pre_tx`: move the maximum fee from `from` into the fee manager.
pub fn transferFeePreTx(ctx: *Ctx, token: Address, from: Address, amount: u256) anyerror!void {
    try checkNotPaused(ctx, token);
    try ctx.chargeTransientAccess();
    const delegate = try updateRewards(ctx, token, from);
    if (!delegate.equals(ZERO)) try adjustOptedInSupply(ctx, token, amount, false);
    try decrementBalance(ctx, token, from, amount);
    try incrementBalance(ctx, token, system_contracts.TIP_FEE_MANAGER, amount);
}

/// `transfer_fee_post_tx`: log the fee actually paid and refund the rest. Runs even
/// when the token is paused, so a transaction that pauses it still settles.
pub fn transferFeePostTx(ctx: *Ctx, token: Address, to: Address, refund: u256, spent: u256) anyerror!void {
    try emitTransfer(ctx, token, to, system_contracts.TIP_FEE_MANAGER, spent);
    if (refund == 0) return;
    const delegate = try updateRewards(ctx, token, to);
    if (!delegate.equals(ZERO)) try adjustOptedInSupply(ctx, token, refund, true);
    try decrementBalance(ctx, token, system_contracts.TIP_FEE_MANAGER, refund);
    try incrementBalance(ctx, token, to, refund);
}

/// Unmetered balance read for hosts and tests.
pub fn balanceOf(ctx: *Ctx, token: Address, account: Address) anyerror!u256 {
    return ctx.sload(token, slots.balance(account));
}

fn isSelector(input_sel: [4]u8, comptime wanted: [4]u8) bool {
    return std.mem.eql(u8, &input_sel, &wanted);
}

fn callView(ctx: *Ctx, token: Address, s: [4]u8, args: abi.Args) anyerror!bool {
    if (isSelector(s, sel.balance_of)) {
        ctx.ret(&.{try ctx.sload(token, slots.balance(try args.address(0)))});
    } else if (isSelector(s, sel.allowance)) {
        const owner = try args.address(0);
        ctx.ret(&.{try ctx.sload(token, slots.allowance(owner, try args.address(1)))});
    } else if (isSelector(s, sel.total_supply)) {
        ctx.ret(&.{try ctx.sload(token, slots.TOTAL_SUPPLY)});
    } else if (isSelector(s, sel.decimals)) {
        ctx.ret(&.{DECIMALS});
    } else if (isSelector(s, sel.supply_cap)) {
        ctx.ret(&.{try ctx.sload(token, slots.SUPPLY_CAP)});
    } else if (isSelector(s, sel.paused)) {
        ctx.ret(&.{@intFromBool((try ctx.sload(token, slots.PAUSED)) & 0xff != 0)});
    } else if (isSelector(s, sel.transfer_policy_id)) {
        ctx.ret(&.{((try ctx.sload(token, slots.NEXT_QUOTE_AND_POLICY)) >> 160) & std.math.maxInt(u64)});
    } else if (isSelector(s, sel.quote_token)) {
        ctx.ret(&.{(try ctx.sload(token, slots.QUOTE_TOKEN)) & std.math.maxInt(u160)});
    } else if (isSelector(s, sel.next_quote_token)) {
        ctx.ret(&.{(try ctx.sload(token, slots.NEXT_QUOTE_AND_POLICY)) & std.math.maxInt(u160)});
    } else if (isSelector(s, sel.issuer_role_getter)) {
        ctx.ret(&.{sel.ISSUER_ROLE});
    } else if (isSelector(s, sel.has_role)) {
        const account = try args.address(0);
        const held = try ctx.sload(token, slots.role(account, try args.word(1)));
        ctx.ret(&.{@intFromBool(held & 0xff != 0)});
    } else return false;
    return true;
}

fn callMutate(ctx: *Ctx, token: Address, caller: Address, s: [4]u8, args: abi.Args) anyerror!bool {
    if (isSelector(s, sel.transfer)) {
        const to = try args.address(0);
        const amount = try args.word(1);
        try requireMutable(ctx);
        try transfer(ctx, token, caller, to, amount);
        ctx.ret(&.{1});
    } else if (isSelector(s, sel.transfer_from) or isSelector(s, sel.transfer_from_with_memo)) {
        const with_memo = isSelector(s, sel.transfer_from_with_memo);
        const from = try args.address(0);
        const to = try args.address(1);
        const amount = try args.word(2);
        const memo = if (with_memo) try args.word(3) else 0;
        try requireMutable(ctx);
        try transferFrom(ctx, token, caller, from, to, amount);
        if (with_memo) try emitMemo(ctx, token, from, to, amount, memo);
        ctx.ret(&.{1});
    } else if (isSelector(s, sel.transfer_with_memo)) {
        const to = try args.address(0);
        const amount = try args.word(1);
        const memo = try args.word(2);
        try requireMutable(ctx);
        try transfer(ctx, token, caller, to, amount);
        try emitMemo(ctx, token, caller, to, amount, memo);
    } else if (isSelector(s, sel.approve)) {
        const spender = try args.address(0);
        const amount = try args.word(1);
        try requireMutable(ctx);
        try approve(ctx, token, caller, spender, amount);
        ctx.ret(&.{1});
    } else if (isSelector(s, sel.mint)) {
        const to = try args.address(0);
        const amount = try args.word(1);
        try requireMutable(ctx);
        try mint(ctx, token, caller, to, amount);
    } else if (isSelector(s, sel.burn)) {
        const amount = try args.word(0);
        try requireMutable(ctx);
        try burn(ctx, token, caller, amount);
    } else return false;
    return true;
}

/// `TIP20Token::call`: input cost, initialization check, then ABI dispatch. The
/// result is `ctx.output()`; failures are `storage.Error` values.
pub fn call(ctx: *Ctx, token: Address, caller: Address, input: []const u8) anyerror!void {
    ctx.out_len = 0;
    try ctx.chargeInput(input.len);
    if (!try ctx.hasCode(token)) return ctx.revert(sel.Uninitialized);
    // Before T1 a call without a selector halts instead of reverting.
    const s = abi.selectorOf(input) orelse return error.Halt;
    const args = abi.Args.init(ctx, input);
    if (try callView(ctx, token, s, args)) return;
    if (try callMutate(ctx, token, caller, s, args)) return;
    for (sel.unmodeled) |known| {
        if (std.mem.eql(u8, &known, &s)) return error.Unmodeled;
    }
    return abi.unknownSelector(ctx, s);
}

test {
    _ = @import("tip20_test.zig");
}
