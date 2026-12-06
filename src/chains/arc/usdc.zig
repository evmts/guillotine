//! USDC unit conversion and ERC-20 calldata for the native-balance token interface.
//!
//! The EVM holds USDC as the native coin with 18 decimals. The ERC-20 interface at
//! `0x3600...0000` exposes 6 decimals. `NativeFiatTokenV2_2` (circlefin/stablecoin-evm
//! `fc85788b`) converts with `DECIMALS_SCALING_FACTOR = 10**12`:
//! - `_to18Decimals(amount) = amount.mul(1e12)`: SafeMath, reverts on overflow.
//! - `_from18Decimals(amount) = amount.div(1e12)`: floors, so `balanceOf` hides any
//!   native remainder below one micro-USDC (dust stays in the account).

const std = @import("std");
const primitives = @import("voltaire");
const abi = @import("abi.zig");

pub const Address = primitives.Address;

pub const NATIVE_DECIMALS: u8 = 18;
pub const ERC20_DECIMALS: u8 = 6;
/// Native wei per micro-USDC (the smallest ERC-20 unit).
pub const DECIMALS_SCALING_FACTOR: u256 = 1_000_000_000_000;
/// Native wei per whole USDC.
pub const ONE_USDC_NATIVE: u256 = 1_000_000_000_000_000_000;
/// ERC-20 units per whole USDC.
pub const ONE_USDC_ERC20: u256 = 1_000_000;
pub const NAME = "USDC";
pub const SYMBOL = "USDC";

pub const ConvertError = error{AmountOverflow};

/// `_to18Decimals`: ERC-20 units to native wei; exact, fails on `uint256` overflow.
pub fn toNative(erc20_amount: u256) ConvertError!u256 {
    return std.math.mul(u256, erc20_amount, DECIMALS_SCALING_FACTOR) catch error.AmountOverflow;
}

/// `_from18Decimals`: native wei to ERC-20 units, truncating toward zero.
pub fn fromNative(native_amount: u256) u256 {
    return native_amount / DECIMALS_SCALING_FACTOR;
}

/// Native wei that the ERC-20 interface cannot see or move.
pub fn dust(native_amount: u256) u256 {
    return native_amount % DECIMALS_SCALING_FACTOR;
}

pub const TRANSFER_SELECTOR = abi.selector("transfer(address,uint256)");
pub const TRANSFER_FROM_SELECTOR = abi.selector("transferFrom(address,address,uint256)");
pub const APPROVE_SELECTOR = abi.selector("approve(address,uint256)");
pub const ALLOWANCE_SELECTOR = abi.selector("allowance(address,address)");
pub const BALANCE_OF_SELECTOR = abi.selector("balanceOf(address)");
pub const TOTAL_SUPPLY_SELECTOR = abi.selector("totalSupply()");
pub const DECIMALS_SELECTOR = abi.selector("decimals()");
pub const SYMBOL_SELECTOR = abi.selector("symbol()");
pub const NAME_SELECTOR = abi.selector("name()");

fn encode(comptime words: usize, selector: [4]u8, values: [words]u256) [4 + words * 32]u8 {
    var out: [4 + words * 32]u8 = undefined;
    out[0..4].* = selector;
    for (values, 0..) |value, i| std.mem.writeInt(u256, out[4 + i * 32 ..][0..32], value, .big);
    return out;
}

/// `transfer(to, amount)` with `amount` in ERC-20 units.
pub fn encodeTransfer(to: Address, amount: u256) [68]u8 {
    return encode(2, TRANSFER_SELECTOR, .{ to.toU256(), amount });
}

/// `transferFrom(from, to, amount)` with `amount` in ERC-20 units.
pub fn encodeTransferFrom(from: Address, to: Address, amount: u256) [100]u8 {
    return encode(3, TRANSFER_FROM_SELECTOR, .{ from.toU256(), to.toU256(), amount });
}

/// `approve(spender, amount)` with `amount` in ERC-20 units.
pub fn encodeApprove(spender: Address, amount: u256) [68]u8 {
    return encode(2, APPROVE_SELECTOR, .{ spender.toU256(), amount });
}

pub fn encodeAllowance(owner: Address, spender: Address) [68]u8 {
    return encode(2, ALLOWANCE_SELECTOR, .{ owner.toU256(), spender.toU256() });
}

pub fn encodeBalanceOf(account: Address) [36]u8 {
    return encode(1, BALANCE_OF_SELECTOR, .{account.toU256()});
}

const testing = std.testing;

test "Arc USDC scaling is exact upward and floors downward" {
    try testing.expectEqual(@as(u256, 1_000_000_000_000), try toNative(1));
    try testing.expectEqual(ONE_USDC_NATIVE, try toNative(ONE_USDC_ERC20));
    try testing.expectEqual(@as(u256, 0), fromNative(999_999_999_999));
    try testing.expectEqual(@as(u256, 1), fromNative(1_000_000_000_000));
    try testing.expectEqual(@as(u256, 1), fromNative(1_999_999_999_999));
    try testing.expectEqual(@as(u256, 999_999_999_999), dust(1_999_999_999_999));
    try testing.expectEqual(ONE_USDC_ERC20, fromNative(ONE_USDC_NATIVE));

    const max = std.math.maxInt(u256);
    try testing.expectEqual(max / DECIMALS_SCALING_FACTOR, fromNative(max));
    try testing.expectEqual(max - dust(max), try toNative(fromNative(max)));
    try testing.expectError(error.AmountOverflow, toNative(max / DECIMALS_SCALING_FACTOR + 1));
    try testing.expectEqual(DECIMALS_SCALING_FACTOR, std.math.pow(u256, 10, 12));
}

test "Arc USDC ERC-20 selectors and calldata" {
    try testing.expectEqualSlices(u8, &.{ 0xa9, 0x05, 0x9c, 0xbb }, &TRANSFER_SELECTOR);
    try testing.expectEqualSlices(u8, &.{ 0x23, 0xb8, 0x72, 0xdd }, &TRANSFER_FROM_SELECTOR);
    try testing.expectEqualSlices(u8, &.{ 0x09, 0x5e, 0xa7, 0xb3 }, &APPROVE_SELECTOR);
    try testing.expectEqualSlices(u8, &.{ 0xdd, 0x62, 0xed, 0x3e }, &ALLOWANCE_SELECTOR);
    try testing.expectEqualSlices(u8, &.{ 0x70, 0xa0, 0x82, 0x31 }, &BALANCE_OF_SELECTOR);
    try testing.expectEqualSlices(u8, &.{ 0x18, 0x16, 0x0d, 0xdd }, &TOTAL_SUPPLY_SELECTOR);
    try testing.expectEqualSlices(u8, &.{ 0x31, 0x3c, 0xe5, 0x67 }, &DECIMALS_SELECTOR);
    try testing.expectEqualSlices(u8, &.{ 0x95, 0xd8, 0x9b, 0x41 }, &SYMBOL_SELECTOR);
    try testing.expectEqualSlices(u8, &.{ 0x06, 0xfd, 0xde, 0x03 }, &NAME_SELECTOR);

    const to = Address.fromU256(0xB0B);
    const data = encodeTransfer(to, 250_000);
    try testing.expectEqualSlices(u8, &TRANSFER_SELECTOR, data[0..4]);
    try testing.expect((try abi.addressArg(data[4..], 0)).equals(to));
    try testing.expectEqual(@as(u256, 250_000), try abi.word(data[4..], 1));
    try testing.expectEqual(@as(usize, 100), encodeTransferFrom(to, to, 1).len);
    try testing.expectEqual(@as(usize, 68), encodeApprove(to, 1).len);
    try testing.expectEqual(@as(usize, 68), encodeAllowance(to, to).len);
    try testing.expectEqual(@as(usize, 36), encodeBalanceOf(to).len);
}
