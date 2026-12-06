//! Deterministic HyperCore state view backing the HyperEVM read precompiles.
//!
//! On the real chain the read precompile results are HyperCore consensus data: every block
//! body carries the exact `(input, gas_limit) -> result` calls its transactions made (nanoreth
//! `ReadPrecompileCalls`). `CoreState` models both sources:
//! - `recorded`: exact replay entries, used verbatim when a call matches one, and
//! - a structured snapshot (perps, spots, tokens, vaults, users) from which results are
//!   ABI-encoded with the `L1Read.sol` / `PrecompileLib.sol` struct layouts.
//!
//! All slices are borrowed. `CoreState` owns no memory and performs no allocation.
//! Struct field order follows `hyperliquid-dev/hyper-evm-lib` `PrecompileLib.sol`.

const std = @import("std");
const primitives = @import("voltaire");

pub const Address = primitives.Address;

/// Spot assets are addressed as `10000 + spot index` in `bbo(uint64 asset)`.
pub const SPOT_ASSET_OFFSET: u64 = 10_000;

pub const Position = struct {
    szi: i64 = 0,
    entry_ntl: u64 = 0,
    isolated_raw_usd: i64 = 0,
    leverage: u32 = 0,
    is_isolated: bool = false,
};

pub const SpotBalance = struct {
    total: u64 = 0,
    hold: u64 = 0,
    entry_ntl: u64 = 0,
};

pub const UserVaultEquity = struct {
    equity: u64 = 0,
    locked_until_timestamp: u64 = 0,
};

pub const Delegation = struct {
    validator: Address,
    amount: u64,
    locked_until_timestamp: u64,
};

pub const DelegatorSummary = struct {
    delegated: u64 = 0,
    undelegated: u64 = 0,
    total_pending_withdrawal: u64 = 0,
    n_pending_withdrawals: u64 = 0,
};

pub const PerpAssetInfo = struct {
    coin: []const u8,
    margin_table_id: u32,
    sz_decimals: u8,
    max_leverage: u8,
    only_isolated: bool,
};

pub const SpotInfo = struct {
    name: []const u8,
    tokens: [2]u64,
};

pub const TokenInfo = struct {
    name: []const u8,
    spots: []const u64 = &.{},
    deployer_trading_fee_share: u64 = 0,
    deployer: Address = primitives.ZERO_ADDRESS,
    evm_contract: Address = primitives.ZERO_ADDRESS,
    sz_decimals: u8,
    wei_decimals: u8,
    evm_extra_wei_decimals: i8 = 0,
};

pub const UserBalance = struct {
    user: Address,
    balance: u64,
};

pub const TokenSupply = struct {
    max_supply: u64 = 0,
    total_supply: u64 = 0,
    circulating_supply: u64 = 0,
    future_emissions: u64 = 0,
    non_circulating_user_balances: []const UserBalance = &.{},
};

pub const Bbo = struct {
    bid: u64 = 0,
    ask: u64 = 0,
};

pub const AccountMarginSummary = struct {
    account_value: i64 = 0,
    margin_used: u64 = 0,
    ntl_pos: u64 = 0,
    raw_usd: i64 = 0,
};

/// One perp asset; its index in `CoreState.perps` is the perp asset ID.
pub const Perp = struct {
    info: PerpAssetInfo,
    mark_px: u64,
    oracle_px: u64,
    bbo: Bbo = .{},
    /// Leverage HyperCore reports for a user with no open position on this asset.
    default_leverage: u32 = 0,
};

/// One spot pair; its index in `CoreState.spots` is the spot index.
pub const Spot = struct {
    info: SpotInfo,
    px: u64,
    bbo: Bbo = .{},
};

/// One spot token; its index in `CoreState.tokens` is the token index.
pub const Token = struct {
    info: TokenInfo,
    supply: TokenSupply = .{},
};

pub const UserPosition = struct { perp: u32, position: Position };
pub const UserSpotBalance = struct { token: u64, balance: SpotBalance };
pub const UserVault = struct { vault: Address, equity: UserVaultEquity };
pub const UserMargin = struct { dex: u32, summary: AccountMarginSummary };

/// HyperCore account state of one user. A user listed here exists on HyperCore.
pub const User = struct {
    address: Address,
    withdrawable: u64 = 0,
    positions: []const UserPosition = &.{},
    spot_balances: []const UserSpotBalance = &.{},
    vault_equities: []const UserVault = &.{},
    delegations: []const Delegation = &.{},
    delegator_summary: DelegatorSummary = .{},
    margin_summaries: []const UserMargin = &.{},

    pub fn position(self: *const User, perp: u32) ?Position {
        for (self.positions) |entry| if (entry.perp == perp) return entry.position;
        return null;
    }

    pub fn spotBalance(self: *const User, token: u64) SpotBalance {
        for (self.spot_balances) |entry| if (entry.token == token) return entry.balance;
        return .{};
    }

    pub fn vaultEquity(self: *const User, vault: Address) UserVaultEquity {
        for (self.vault_equities) |entry| if (entry.vault.equals(vault)) return entry.equity;
        return .{};
    }

    pub fn marginSummary(self: *const User, dex: u32) AccountMarginSummary {
        for (self.margin_summaries) |entry| if (entry.dex == dex) return entry.summary;
        return .{};
    }
};

/// Result of one recorded read precompile call (nanoreth `ReadPrecompileResult`).
pub const RecordedResult = union(enum) {
    ok: struct { gas_used: u64, bytes: []const u8 },
    out_of_gas,
    err,
};

/// One recorded read precompile call, keyed by `(address, input, gas_limit)`.
pub const RecordedCall = struct {
    /// Low 16 bits of the precompile address (`0x800..=0x8FF`).
    precompile: u16,
    input: []const u8,
    gas_limit: u64,
    result: RecordedResult,
};

/// HyperCore state observed by the read precompiles during one HyperEVM block.
pub const CoreState = struct {
    l1_block_number: u64 = 0,
    perps: []const Perp = &.{},
    spots: []const Spot = &.{},
    tokens: []const Token = &.{},
    vaults: []const Address = &.{},
    /// Number of perp DEXs; `accountMarginSummary` rejects `perpDexIndex >= perp_dex_count`.
    perp_dex_count: u32 = 1,
    users: []const User = &.{},
    recorded: []const RecordedCall = &.{},

    pub fn user(self: *const CoreState, address: Address) ?*const User {
        for (self.users) |*entry| if (entry.address.equals(address)) return entry;
        return null;
    }

    pub fn isVault(self: *const CoreState, address: Address) bool {
        for (self.vaults) |vault| if (vault.equals(address)) return true;
        return false;
    }

    /// Best bid/offer of `asset`: perps by index, spots at `SPOT_ASSET_OFFSET + index`.
    pub fn bbo(self: *const CoreState, asset: u64) ?Bbo {
        if (asset < self.perps.len) return self.perps[@intCast(asset)].bbo;
        if (asset < SPOT_ASSET_OFFSET) return null;
        const spot = asset - SPOT_ASSET_OFFSET;
        if (spot < self.spots.len) return self.spots[@intCast(spot)].bbo;
        return null;
    }

    pub fn findRecorded(
        self: *const CoreState,
        precompile: u16,
        input: []const u8,
        gas_limit: u64,
    ) ?RecordedResult {
        for (self.recorded) |call| {
            if (call.precompile != precompile or call.gas_limit != gas_limit) continue;
            if (std.mem.eql(u8, call.input, input)) return call.result;
        }
        return null;
    }
};

const testing = std.testing;

test "HyperEvm CoreState lookups: users, vaults, bbo asset ids, recorded calls" {
    const alice = Address.fromU256(0xA11CE);
    const vault = Address.fromU256(0x7A017);
    const state = CoreState{
        .perps = &.{.{
            .info = .{
                .coin = "BTC",
                .margin_table_id = 56,
                .sz_decimals = 5,
                .max_leverage = 40,
                .only_isolated = false,
            },
            .mark_px = 440_944,
            .oracle_px = 440_900,
            .bbo = .{ .bid = 439_300, .ask = 439_390 },
        }},
        .spots = &.{.{
            .info = .{ .name = "PURR/USDC", .tokens = .{ 1, 0 } },
            .px = 6_228_700,
            .bbo = .{ .bid = 1, .ask = 2 },
        }},
        .vaults = &.{vault},
        .users = &.{.{
            .address = alice,
            .positions = &.{.{ .perp = 0, .position = .{ .szi = -5, .leverage = 20 } }},
            .spot_balances = &.{.{ .token = 0, .balance = .{ .total = 9 } }},
            .vault_equities = &.{.{ .vault = vault, .equity = .{ .equity = 77 } }},
        }},
        .recorded = &.{.{ .precompile = 0x807, .input = &.{0x01}, .gas_limit = 5_000, .result = .out_of_gas }},
    };
    const found = state.user(alice).?;
    try testing.expectEqual(@as(i64, -5), found.position(0).?.szi);
    try testing.expect(found.position(1) == null);
    try testing.expectEqual(@as(u64, 9), found.spotBalance(0).total);
    try testing.expectEqual(@as(u64, 0), found.spotBalance(5).total);
    try testing.expectEqual(@as(u64, 77), found.vaultEquity(vault).equity);
    try testing.expectEqual(@as(i64, 0), found.marginSummary(0).account_value);
    try testing.expect(state.user(vault) == null);
    try testing.expect(state.isVault(vault));
    try testing.expect(!state.isVault(alice));

    try testing.expectEqual(@as(u64, 439_300), state.bbo(0).?.bid);
    try testing.expectEqual(@as(u64, 2), state.bbo(SPOT_ASSET_OFFSET).?.ask);
    try testing.expect(state.bbo(1) == null);
    try testing.expect(state.bbo(SPOT_ASSET_OFFSET + 1) == null);

    try testing.expect(state.findRecorded(0x807, &.{0x01}, 5_000).? == .out_of_gas);
    try testing.expect(state.findRecorded(0x807, &.{0x01}, 5_001) == null);
    try testing.expect(state.findRecorded(0x806, &.{0x01}, 5_000) == null);
}
