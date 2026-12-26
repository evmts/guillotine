//! Bytecode of the workloads. `build.sh` writes the files; `bytecode/HASHES` lists their hashes.
const std = @import("std");

/// Contracts compiled from workloads/contracts.
pub const Local = enum {
    Token,
    Pair,
    PairFactory,
    Router,
    Staking,
    OrderBook,
    Airdrop,
    Disperse,
    Hasher,
    MathLab,
    Sorter,
    Factory,
    Abyss,
    Trap,
    @"Token.init",
    @"Vault.init",
    Vault,
};

/// Runtime code of contracts deployed on Ethereum mainnet.
pub const Mainnet = enum {
    WETH9,
    TetherToken,
    FiatTokenProxy,
    FiatToken,
    UniswapV2Pair,
    UniswapV2Router02,
    UniswapV3Pool,
};

/// keccak256 of the creation code of Pair.sol, as in contracts/PairCodeHash.sol.
pub const pair_code_hash: u256 = 0xe86be47a04dc37c20bea70763879bf24df2811e2ad61247d0f76e0e980a6e42b;

/// Hexadecimal text of a contract of workloads/contracts.
pub fn local(name: Local) []const u8 {
    return switch (name) {
        inline else => |tag| @embedFile("bytecode/" ++ @tagName(tag) ++ ".hex"),
    };
}

/// Hexadecimal text of a mainnet contract.
pub fn mainnet(name: Mainnet) []const u8 {
    return switch (name) {
        inline else => |tag| @embedFile("bytecode/mainnet/" ++ @tagName(tag) ++ ".hex"),
    };
}

/// Decodes the text into bytes that the arena owns.
pub fn bytes(arena: std.mem.Allocator, text: []const u8) ![]u8 {
    const digits = std.mem.trim(u8, text, " \r\n");
    const out = try arena.alloc(u8, digits.len / 2);
    return std.fmt.hexToBytes(out, digits);
}
