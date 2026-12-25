//! ERC-20 tokens: storage layouts, a model of their balances and allowances, and call data.
const std = @import("std");
const world = @import("world.zig");
const code = @import("code.zig");
const calldata = @import("calldata.zig");
const Address = world.Address;
const World = world.World;
const word = world.word;

pub const max: u256 = std.math.maxInt(u256);

pub const usdt_address = world.literal("dac17f958d2ee523a2206206994597c13d831ec7");
pub const usdc_address = world.literal("a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48");
pub const usdc_logic = world.literal("43506849d7c04f9138d1a2050bbf3a0c054402dd");
pub const weth_address = world.literal("c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2");

/// Slots of the balance mapping, the allowance mapping and the total supply.
pub const Layout = struct {
    balances: u256,
    allowances: u256,
    supply: ?u256,
    /// An allowance of 2^256 - 1 stays as it is when it is spent.
    infinite: bool = true,
};

pub const Token = struct {
    contract: *world.Contract,
    layout: Layout,

    pub fn address(self: Token) Address {
        return self.contract.address;
    }
    fn balanceSlot(self: Token, holder: Address) u256 {
        return world.mapped(self.layout.balances, word(holder));
    }
    fn allowanceSlot(self: Token, holder: Address, spender: Address) u256 {
        return world.mapped2(self.layout.allowances, word(holder), word(spender));
    }
    pub fn balance(self: Token, holder: Address) u256 {
        return self.contract.get(self.balanceSlot(holder));
    }
    /// New tokens for `holder`.
    pub fn mint(self: Token, holder: Address, value: u256) !void {
        try self.contract.add(self.balanceSlot(holder), value);
        if (self.layout.supply) |slot| try self.contract.add(slot, value);
    }
    pub fn burn(self: Token, holder: Address, value: u256) !void {
        try self.contract.sub(self.balanceSlot(holder), value);
        if (self.layout.supply) |slot| try self.contract.sub(slot, value);
    }
    pub fn move(self: Token, from: Address, to: Address, value: u256) !void {
        try self.contract.sub(self.balanceSlot(from), value);
        try self.contract.add(self.balanceSlot(to), value);
    }
    pub fn approve(self: Token, holder: Address, spender: Address, value: u256) !void {
        try self.contract.set(self.allowanceSlot(holder, spender), value);
    }
    pub fn moveFrom(self: Token, spender: Address, from: Address, to: Address, value: u256) !void {
        const slot = self.allowanceSlot(from, spender);
        const allowed = self.contract.get(slot);
        if (!self.layout.infinite or allowed != max) try self.contract.set(slot, allowed - value);
        try self.move(from, to, value);
    }
};

/// Token.sol with `owner` as minter.
pub fn token(w: *World, index: usize, owner: Address) !Token {
    const text = code.local(.Token);
    const contract = try w.deploy(world.named("Token", index), try shared(w, text));
    try contract.set(3, word(owner));
    return .{ .contract = contract, .layout = .{ .balances = 0, .allowances = 1, .supply = 2 } };
}

/// Mainnet USDT with its fee switched off, as deployed today.
pub fn tether(w: *World) !Token {
    const contract = try w.deploy(usdt_address, try shared(w, code.mainnet(.TetherToken)));
    try contract.set(0, word(world.named("tether owner", 0)));
    try contract.set(9, 6);
    return .{ .contract = contract, .layout = .{ .balances = 2, .allowances = 5, .supply = 1 } };
}

/// Mainnet USDC: a proxy whose every call is a DELEGATECALL to FiatToken.
pub fn usdc(w: *World) !Token {
    const logic = try w.deploy(usdc_logic, try shared(w, code.mainnet(.FiatToken)));
    const contract = try w.deploy(usdc_address, try shared(w, code.mainnet(.FiatTokenProxy)));
    try contract.set(1, word(world.named("usdc pauser", 0)));
    // keccak256("org.zeppelinos.proxy.implementation") and keccak256("org.zeppelinos.proxy.admin").
    try contract.set(0x7050c9e0f4ca769c69bd3a8ef740bc37934f8e2c036e5a723fd8ee048ed3f8c3, word(logic.address));
    try contract.set(
        0x10d6a54a4754c8869d6886b5f5d7fbfa5b4522237ea5c60d11bc4e7a1ff9390b,
        word(world.named("usdc admin", 0)),
    );
    const layout: Layout = .{ .balances = 9, .allowances = 10, .supply = 11, .infinite = false };
    return .{ .contract = contract, .layout = layout };
}

/// Mainnet WETH9. Its supply is its ether balance.
pub fn weth(w: *World) !Token {
    const contract = try w.deploy(weth_address, try shared(w, code.mainnet(.WETH9)));
    return .{ .contract = contract, .layout = .{ .balances = 3, .allowances = 4, .supply = null } };
}

/// Wrapped ether for `holder`, backed by ether in the contract.
pub fn wrap(self: Token, holder: Address, value: u256) !void {
    try self.mint(holder, value);
    self.contract.balance += value;
}

/// Decodes a contract once and hands out the same slice afterwards, so that an engine can tell
/// shared code by its pointer.
pub fn shared(w: *World, text: []const u8) ![]const u8 {
    for (w.decoded.items) |entry| {
        if (entry.text.ptr == text.ptr) return entry.bytes;
    }
    const bytes = try code.bytes(w.arena, text);
    try w.decoded.append(w.arena, .{ .text = text, .bytes = bytes });
    return bytes;
}

pub fn transferData(arena: std.mem.Allocator, to: Address, value: u256) ![]u8 {
    return calldata.call(arena, "transfer(address,uint256)", &.{ word(to), value });
}
pub fn approveData(arena: std.mem.Allocator, spender: Address, value: u256) ![]u8 {
    return calldata.call(arena, "approve(address,uint256)", &.{ word(spender), value });
}
pub fn transferFromData(arena: std.mem.Allocator, from: Address, to: Address, value: u256) ![]u8 {
    return calldata.call(arena, "transferFrom(address,address,uint256)", &.{ word(from), word(to), value });
}
