//! B-20 tokens (Beryl V1, Cobalt V2, Denim V3), Asset and Stablecoin variants.
//! Mirrors base/base `crates/common/precompiles/src/b20_{asset,stablecoin}` and
//! needlefish `src/execution/evm/native_b20_token.zig`.

const std = @import("std");
const crypto = @import("crypto");
const ctx_mod = @import("context.zig");
const abi = @import("abi.zig");
const b20 = @import("b20_core.zig");
const policy = @import("policy.zig");
const storage = @import("storage.zig");
const Context = ctx_mod.Context;
const Error = ctx_mod.Error;
const Arguments = abi.Arguments;

const word = ctx_mod.u256Word;
const addressWord = ctx_mod.addressWord;
const ZERO_ADDRESS: [20]u8 = @splat(0);
const SECP256K1_HALF_N: u256 = 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;

fn topic(comptime hex: *const [64]u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch @compileError("invalid hex32");
    return out;
}

pub const ASSET_ROOT: u256 = 0xfdc6d4552d1286ade4d9facdbf0fb50d2ec9b89a90e104f26fd277585e374b00;
const SLOT_DECIMALS: u256 = ASSET_ROOT;
const SLOT_MULTIPLIER: u256 = ASSET_ROOT + 1;
const BASE_ANNOUNCEMENT_IDS: u256 = ASSET_ROOT + 2;
const BASE_EXTRA_METADATA: u256 = ASSET_ROOT + 3;
const SLOT_PENDING: u256 = ASSET_ROOT + 4;

pub const STABLECOIN_ROOT: u256 = 0x35827975a06ca0e9367ea3129b19441d45d0ca58e30b7693f09e73d0943d6200;
pub const ROLE_OPERATOR: u256 = 0x97667070c54ef182b0f5858b034beac1b6f3089aa2d3188bb1e8929f4fa9b929;
pub const WAD: u256 = 1_000_000_000_000_000_000;
pub const DECIMALS_MIN: u8 = 6;
pub const DECIMALS_MAX: u8 = 18;
pub const UI_MULTIPLIER_MAX: u256 = std.math.maxInt(u128);

pub const Version = enum(u8) { v1 = 1, v2 = 2 };

pub fn versionOf(context: *const Context) Version {
    return if (context.isCobalt()) .v2 else .v1;
}

fn enumerationMax(version: Version) u8 {
    const last: b20.PausableFeature = if (version == .v1) .burn else .seize;
    return @backingInt(last);
}

const INTERFACE_ERC165 = [4]u8{ 0x01, 0xff, 0xc9, 0xa7 };
const INTERFACES_ERC8056 = [4][4]u8{
    .{ 0xa6, 0x0b, 0xf1, 0x3d },
    .{ 0x4b, 0xd2, 0x76, 0x48 },
    .{ 0xd8, 0x90, 0xfd, 0x71 },
    .{ 0x57, 0x85, 0x4f, 0xc3 },
};

const ERROR_EFFECTIVE_AT_IN_PAST = [4]u8{ 0x14, 0x11, 0x9c, 0xf6 };
const ERROR_EFFECTIVE_AT_TOO_FAR = [4]u8{ 0x1c, 0xe2, 0x14, 0xfa };
const ERROR_UPDATE_DOES_NOT_EXIST = [4]u8{ 0xa7, 0xd6, 0xa5, 0xca };
const ERROR_UPDATE_EXISTS = [4]u8{ 0x44, 0x81, 0xa6, 0x8e };
const ERROR_EMPTY_FEATURE_SET = [4]u8{ 0x48, 0x61, 0xff, 0x45 };
const ERROR_INVALID_SUPPLY_CAP = [4]u8{ 0x0a, 0x37, 0x80, 0xce };
const ERROR_SUPPLY_CAP_EXCEEDED = [4]u8{ 0x4b, 0x34, 0x4b, 0x11 };
const ERROR_POLICY_NOT_FOUND = [4]u8{ 0xcc, 0xca, 0xd5, 0x23 };
const ERROR_UNSUPPORTED_POLICY_TYPE = [4]u8{ 0xcd, 0xd9, 0x8a, 0x4a };
const ERROR_LAST_ADMIN_CANNOT_RENOUNCE = [4]u8{ 0x36, 0x15, 0x13, 0xe7 };
const ERROR_NOT_SOLE_ADMIN = [4]u8{ 0x2a, 0x98, 0xe7, 0x3b };
const ERROR_BAD_CONFIRMATION = [4]u8{ 0x66, 0x97, 0xb2, 0x32 };
const ERROR_INVALID_MULTIPLIER = [4]u8{ 0x6f, 0x12, 0xf3, 0xdc };
const ERROR_LENGTH_MISMATCH = [4]u8{ 0xab, 0x8b, 0x67, 0xc6 };
const ERROR_EMPTY_BATCH = [4]u8{ 0xc2, 0xe5, 0x34, 0x7d };
const ERROR_INVALID_METADATA_KEY = [4]u8{ 0x86, 0xea, 0x3a, 0xbb };
const ERROR_ANNOUNCEMENT_ID_USED = [4]u8{ 0xd1, 0x0b, 0x3c, 0x9e };
const ERROR_ANNOUNCEMENT_IN_PROGRESS = [4]u8{ 0x5c, 0x5f, 0x08, 0x29 };
const ERROR_INTERNAL_CALL_MALFORMED = [4]u8{ 0x4e, 0x2f, 0x14, 0x3e };
const ERROR_INTERNAL_CALL_FAILED = [4]u8{ 0xb2, 0x88, 0xa1, 0x27 };
const ERROR_EXPIRED_SIGNATURE = [4]u8{ 0xbd, 0x2a, 0x91, 0x3c };
const ERROR_INVALID_SIGNER = [4]u8{ 0x7b, 0xa5, 0xff, 0xb5 };

const EVENT_SEIZED = topic("a9aec5d8b86e2fa2fd6ac3af62f2622e3dfdab1967d4cbbb56a5df7d74cb887c");
const EVENT_UI_MULTIPLIER_UPDATE_CANCELLED = topic("883856335ba5f60c18b9817c4505d3c7d3f6223dcf39516b30c508c46a5e1cad");
const EVENT_UI_MULTIPLIER_UPDATED = topic("2205df4534432b2f60654a3fdb48737ffdaf3e9edb1a498bd985bc026b15b055");
const EVENT_MEMO = topic("6989f5818dcfd11f8cd53b27c94cec33dae1589735f03e639cba54553a1825e8");
const EVENT_BURNED_BLOCKED = topic("0b552e96653fd6842da37c477005d3b5c08a8c7d3631b1f43787b2dc9a1006a3");
const EVENT_ROLE_ADMIN_CHANGED = topic("bd79b86ffe0ab8e8776151514217cd7cacd52c909f66475c3af44e129f0b00ff");
const EVENT_LAST_ADMIN_RENOUNCED = topic("e8d3a9872e7ca325571ff1e4c51ddd69090a0345240cc605ccde365ec867cc67");
const EVENT_PAUSED = topic("3e849708b13f20dd0b87a503523c305e7604cd7e8f855e7a5ebe21397dfd7146");
const EVENT_UNPAUSED = topic("086a815e5123cf1af5cb7a82f8b052bf96c622204c98b2f4f9782bf77f753c57");
const EVENT_POLICY_UPDATED = topic("8b4790f7ff717fc8f60f07ae099e47ef318dc04b37ae98056b50a22b79056626");
const EVENT_SUPPLY_CAP_UPDATED = topic("6d14f44808ce024f263432bc38d019a9951fbe674e9898b54844dbc8dc09c23a");
const EVENT_CONTRACT_URI_UPDATED = topic("a5d4097edda6d87cb9329af83fb3712ef77eeb13738ffe43cc35a4ce305ad962");
const EVENT_NAME_UPDATED = topic("74321da206c1b9fa34367f7ece59ca49371dcd13820b9a5c3767ae1ecceed51a");
const EVENT_SYMBOL_UPDATED = topic("64e8b5c6dcea43dd79766bb3b8af7c45968d12b68c960cf2da23856f34d598d4");
const EVENT_DOMAIN_CHANGED = topic("0a6387c9ea3628b88a633bb4f3b151770f70085117a15f9bf3787cda53f13d31");
const EVENT_MULTIPLIER_UPDATED = topic("4dbe4840d7465bd162f67814cea0b519567a2e0e578bcde61e7f4ced361e5a3d");
const EVENT_ANNOUNCEMENT = topic("ccebf8218a62875909564adef86a6f4df81503cb617221e793357d62f8e813f7");
const EVENT_END_ANNOUNCEMENT = topic("96d64dafe2c790596430196b982ad1da3221cb3b0f4e6e2df77f2e4f71a90037");
const EVENT_EXTRA_METADATA_UPDATED = topic("d7bb345be29e78d635203d40fe0567e7ef19d5cd5cc5fcd25f768b8063e82aa1");

const DOMAIN_TYPEHASH: u256 = 0x8b73c3c69bb8fe3d512ecc4cf759cc79239f7b179b0ffacaa9a75d522b39400f;
const PERMIT_TYPEHASH: u256 = 0x6e71edae12b1b97f4d1f60370fef10105fa2faae0126114a169c64845d6126c9;
const RECOVER_GAS: u64 = 3_000;

pub const Tag = enum {
    default_admin_role,
    mint_role,
    burn_role,
    burn_blocked_role,
    pause_role,
    unpause_role,
    metadata_role,
    transfer_sender_policy,
    transfer_receiver_policy,
    transfer_executor_policy,
    mint_receiver_policy,
    name,
    symbol,
    decimals,
    total_supply,
    balance_of,
    allowance,
    transfer,
    transfer_from,
    approve,
    update_name,
    update_symbol,
    transfer_with_memo,
    transfer_from_with_memo,
    mint,
    mint_with_memo,
    burn,
    burn_with_memo,
    burn_blocked,
    has_role,
    get_role_admin,
    grant_role,
    revoke_role,
    renounce_role,
    renounce_last_admin,
    set_role_admin,
    paused_features,
    is_paused,
    pause,
    unpause,
    policy_id,
    update_policy,
    supply_cap,
    update_supply_cap,
    domain_separator,
    nonces,
    permit,
    eip712_domain,
    contract_uri,
    update_contract_uri,
    operator_role,
    wad_precision,
    is_announcement_id_used,
    multiplier,
    to_scaled_balance,
    to_raw_balance,
    scaled_balance_of,
    update_multiplier,
    batch_mint,
    extra_metadata,
    update_extra_metadata,
    announce,
    currency,
    seize_role,
    seize_exempt_policy,
    seize_receiver_policy,
    seize_with_memo,
    max_ui_multiplier,
    ui_multiplier,
    new_ui_multiplier,
    effective_at,
    balance_of_ui,
    total_supply_ui,
    to_ui_amount,
    from_ui_amount,
    update_ui_multiplier,
    cancel_ui_multiplier_update,
    supports_interface,
};

const Function = struct {
    tag: Tag,
    selector: [4]u8,
    parameters: []const u8,
    kinds: []const abi.Kind,
    since: Version = .v1,
};

pub const FUNCTIONS = [_]Function{
    .{ .tag = .default_admin_role, .selector = .{ 0xa2, 0x17, 0xfd, 0xdf }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .mint_role, .selector = .{ 0xe9, 0xa9, 0xc8, 0x50 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .burn_role, .selector = .{ 0xb9, 0x30, 0x90, 0x8f }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .burn_blocked_role, .selector = .{ 0x32, 0xad, 0x9b, 0xe8 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .pause_role, .selector = .{ 0x38, 0x9e, 0xd2, 0x67 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .unpause_role, .selector = .{ 0x30, 0x97, 0x56, 0xfb }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .metadata_role, .selector = .{ 0x38, 0x84, 0x17, 0x82 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .transfer_sender_policy, .selector = .{ 0xd1, 0x16, 0xfc, 0x21 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .transfer_receiver_policy, .selector = .{ 0x21, 0x0f, 0x52, 0x1b }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .transfer_executor_policy, .selector = .{ 0x72, 0x4e, 0x9c, 0x53 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .mint_receiver_policy, .selector = .{ 0x6e, 0x5b, 0x01, 0x3d }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .name, .selector = .{ 0x06, 0xfd, 0xde, 0x03 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .symbol, .selector = .{ 0x95, 0xd8, 0x9b, 0x41 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .decimals, .selector = .{ 0x31, 0x3c, 0xe5, 0x67 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .total_supply, .selector = .{ 0x18, 0x16, 0x0d, 0xdd }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .balance_of, .selector = .{ 0x70, 0xa0, 0x82, 0x31 }, .parameters = "(address)", .kinds = &.{.address} },
    .{
        .tag = .allowance,
        .selector = .{ 0xdd, 0x62, 0xed, 0x3e },
        .parameters = "(address,address)",
        .kinds = &.{ .address, .address },
    },
    .{
        .tag = .transfer,
        .selector = .{ 0xa9, 0x05, 0x9c, 0xbb },
        .parameters = "(address,uint256)",
        .kinds = &.{ .address, .uint256 },
    },
    .{
        .tag = .transfer_from,
        .selector = .{ 0x23, 0xb8, 0x72, 0xdd },
        .parameters = "(address,address,uint256)",
        .kinds = &.{ .address, .address, .uint256 },
    },
    .{
        .tag = .approve,
        .selector = .{ 0x09, 0x5e, 0xa7, 0xb3 },
        .parameters = "(address,uint256)",
        .kinds = &.{ .address, .uint256 },
    },
    .{ .tag = .update_name, .selector = .{ 0x84, 0xda, 0x92, 0xa7 }, .parameters = "(string)", .kinds = &.{.string} },
    .{ .tag = .update_symbol, .selector = .{ 0x53, 0x7f, 0x53, 0x12 }, .parameters = "(string)", .kinds = &.{.string} },
    .{
        .tag = .transfer_with_memo,
        .selector = .{ 0x95, 0x77, 0x7d, 0x59 },
        .parameters = "(address,uint256,bytes32)",
        .kinds = &.{ .address, .uint256, .bytes32 },
    },
    .{
        .tag = .transfer_from_with_memo,
        .selector = .{ 0x92, 0x9c, 0x25, 0x39 },
        .parameters = "(address,address,uint256,bytes32)",
        .kinds = &.{ .address, .address, .uint256, .bytes32 },
    },
    .{
        .tag = .mint,
        .selector = .{ 0x40, 0xc1, 0x0f, 0x19 },
        .parameters = "(address,uint256)",
        .kinds = &.{ .address, .uint256 },
    },
    .{
        .tag = .mint_with_memo,
        .selector = .{ 0xe4, 0x4f, 0x0b, 0x12 },
        .parameters = "(address,uint256,bytes32)",
        .kinds = &.{ .address, .uint256, .bytes32 },
    },
    .{ .tag = .burn, .selector = .{ 0x42, 0x96, 0x6c, 0x68 }, .parameters = "(uint256)", .kinds = &.{.uint256} },
    .{
        .tag = .burn_with_memo,
        .selector = .{ 0x38, 0xf2, 0x3b, 0x0b },
        .parameters = "(uint256,bytes32)",
        .kinds = &.{ .uint256, .bytes32 },
    },
    .{
        .tag = .burn_blocked,
        .selector = .{ 0xec, 0x0c, 0xf3, 0xdc },
        .parameters = "(address,uint256)",
        .kinds = &.{ .address, .uint256 },
    },
    .{
        .tag = .has_role,
        .selector = .{ 0x91, 0xd1, 0x48, 0x54 },
        .parameters = "(bytes32,address)",
        .kinds = &.{ .bytes32, .address },
    },
    .{
        .tag = .get_role_admin,
        .selector = .{ 0x24, 0x8a, 0x9c, 0xa3 },
        .parameters = "(bytes32)",
        .kinds = &.{.bytes32},
    },
    .{
        .tag = .grant_role,
        .selector = .{ 0x2f, 0x2f, 0xf1, 0x5d },
        .parameters = "(bytes32,address)",
        .kinds = &.{ .bytes32, .address },
    },
    .{
        .tag = .revoke_role,
        .selector = .{ 0xd5, 0x47, 0x74, 0x1f },
        .parameters = "(bytes32,address)",
        .kinds = &.{ .bytes32, .address },
    },
    .{
        .tag = .renounce_role,
        .selector = .{ 0x36, 0x56, 0x8a, 0xbe },
        .parameters = "(bytes32,address)",
        .kinds = &.{ .bytes32, .address },
    },
    .{ .tag = .renounce_last_admin, .selector = .{ 0x6f, 0x79, 0xe3, 0xd7 }, .parameters = "()", .kinds = &.{} },
    .{
        .tag = .set_role_admin,
        .selector = .{ 0x1e, 0x4e, 0x00, 0x91 },
        .parameters = "(bytes32,bytes32)",
        .kinds = &.{ .bytes32, .bytes32 },
    },
    .{ .tag = .paused_features, .selector = .{ 0xde, 0x99, 0x97, 0xe3 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .is_paused, .selector = .{ 0xbc, 0x61, 0xe7, 0x33 }, .parameters = "(uint8)", .kinds = &.{.enumeration} },
    .{
        .tag = .pause,
        .selector = .{ 0xa2, 0x90, 0x24, 0x9c },
        .parameters = "(uint8[])",
        .kinds = &.{.enumeration_array},
    },
    .{
        .tag = .unpause,
        .selector = .{ 0x8b, 0x93, 0xdd, 0x63 },
        .parameters = "(uint8[])",
        .kinds = &.{.enumeration_array},
    },
    .{ .tag = .policy_id, .selector = .{ 0xdb, 0x3d, 0xe6, 0x24 }, .parameters = "(bytes32)", .kinds = &.{.bytes32} },
    .{
        .tag = .update_policy,
        .selector = .{ 0xad, 0xf9, 0xc4, 0xea },
        .parameters = "(bytes32,uint64)",
        .kinds = &.{ .bytes32, .uint64 },
    },
    .{ .tag = .supply_cap, .selector = .{ 0x8f, 0x77, 0x0a, 0xd0 }, .parameters = "()", .kinds = &.{} },
    .{
        .tag = .update_supply_cap,
        .selector = .{ 0xe5, 0xa9, 0x7f, 0x07 },
        .parameters = "(uint256)",
        .kinds = &.{.uint256},
    },
    .{ .tag = .domain_separator, .selector = .{ 0x36, 0x44, 0xe5, 0x15 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .nonces, .selector = .{ 0x7e, 0xce, 0xbe, 0x00 }, .parameters = "(address)", .kinds = &.{.address} },
    .{
        .tag = .permit,
        .selector = .{ 0xd5, 0x05, 0xac, 0xcf },
        .parameters = "(address,address,uint256,uint256,uint8,bytes32,bytes32)",
        .kinds = &.{ .address, .address, .uint256, .uint256, .uint8, .bytes32, .bytes32 },
    },
    .{ .tag = .eip712_domain, .selector = .{ 0x84, 0xb0, 0x19, 0x6e }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .contract_uri, .selector = .{ 0xe8, 0xa3, 0xd4, 0x85 }, .parameters = "()", .kinds = &.{} },
    .{
        .tag = .update_contract_uri,
        .selector = .{ 0x7e, 0x5b, 0x1e, 0x24 },
        .parameters = "(string)",
        .kinds = &.{.string},
    },
    .{ .tag = .operator_role, .selector = .{ 0xf5, 0xb5, 0x41, 0xa6 }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .wad_precision, .selector = .{ 0x66, 0x48, 0x08, 0xa8 }, .parameters = "()", .kinds = &.{} },
    .{
        .tag = .is_announcement_id_used,
        .selector = .{ 0xc0, 0xda, 0x47, 0x4e },
        .parameters = "(string)",
        .kinds = &.{.string},
    },
    .{ .tag = .multiplier, .selector = .{ 0x1b, 0x3e, 0xd7, 0x22 }, .parameters = "()", .kinds = &.{} },
    .{
        .tag = .to_scaled_balance,
        .selector = .{ 0x04, 0xf0, 0x4c, 0x99 },
        .parameters = "(uint256)",
        .kinds = &.{.uint256},
    },
    .{
        .tag = .to_raw_balance,
        .selector = .{ 0x0c, 0xa0, 0x6c, 0x44 },
        .parameters = "(uint256)",
        .kinds = &.{.uint256},
    },
    .{
        .tag = .scaled_balance_of,
        .selector = .{ 0x1d, 0xa2, 0x4f, 0x3e },
        .parameters = "(address)",
        .kinds = &.{.address},
    },
    .{
        .tag = .update_multiplier,
        .selector = .{ 0x5f, 0xfe, 0x61, 0x46 },
        .parameters = "(uint256)",
        .kinds = &.{.uint256},
    },
    .{
        .tag = .batch_mint,
        .selector = .{ 0x68, 0x57, 0x31, 0x07 },
        .parameters = "(address[],uint256[])",
        .kinds = &.{ .address_array, .uint256_array },
    },
    .{
        .tag = .extra_metadata,
        .selector = .{ 0x4d, 0xdf, 0x9d, 0xa0 },
        .parameters = "(string)",
        .kinds = &.{.string},
    },
    .{
        .tag = .update_extra_metadata,
        .selector = .{ 0xb2, 0x85, 0x1e, 0xf5 },
        .parameters = "(string,string)",
        .kinds = &.{ .string, .string },
    },
    .{
        .tag = .announce,
        .selector = .{ 0x59, 0x51, 0x35, 0xdd },
        .parameters = "(bytes[],string,string,string)",
        .kinds = &.{ .bytes_array, .string, .string, .string },
    },
    .{ .tag = .currency, .selector = .{ 0xe5, 0xa6, 0xb1, 0x0f }, .parameters = "()", .kinds = &.{} },
    .{ .tag = .seize_role, .selector = .{ 0x3c, 0x7e, 0x9b, 0xa5 }, .parameters = "()", .kinds = &.{}, .since = .v2 },
    .{
        .tag = .seize_exempt_policy,
        .selector = .{ 0xfe, 0xb3, 0x46, 0xec },
        .parameters = "()",
        .kinds = &.{},
        .since = .v2,
    },
    .{
        .tag = .seize_receiver_policy,
        .selector = .{ 0xb3, 0x1d, 0xa2, 0x7f },
        .parameters = "()",
        .kinds = &.{},
        .since = .v2,
    },
    .{
        .tag = .seize_with_memo,
        .selector = .{ 0xf9, 0x16, 0xd8, 0x1b },
        .parameters = "(address,address,uint256,bytes32)",
        .kinds = &.{ .address, .address, .uint256, .bytes32 },
        .since = .v2,
    },
    .{
        .tag = .max_ui_multiplier,
        .selector = .{ 0x78, 0x5c, 0x0c, 0xf0 },
        .parameters = "()",
        .kinds = &.{},
        .since = .v2,
    },
    .{
        .tag = .ui_multiplier,
        .selector = .{ 0xa6, 0x0b, 0xf1, 0x3d },
        .parameters = "()",
        .kinds = &.{},
        .since = .v2,
    },
    .{
        .tag = .new_ui_multiplier,
        .selector = .{ 0xdc, 0x76, 0x70, 0x07 },
        .parameters = "()",
        .kinds = &.{},
        .since = .v2,
    },
    .{ .tag = .effective_at, .selector = .{ 0x97, 0xa4, 0x06, 0x4f }, .parameters = "()", .kinds = &.{}, .since = .v2 },
    .{
        .tag = .balance_of_ui,
        .selector = .{ 0x43, 0x7a, 0x99, 0x58 },
        .parameters = "(address)",
        .kinds = &.{.address},
        .since = .v2,
    },
    .{
        .tag = .total_supply_ui,
        .selector = .{ 0x9b, 0xea, 0x64, 0x29 },
        .parameters = "()",
        .kinds = &.{},
        .since = .v2,
    },
    .{
        .tag = .to_ui_amount,
        .selector = .{ 0x32, 0x48, 0xd4, 0xff },
        .parameters = "(uint256)",
        .kinds = &.{.uint256},
        .since = .v2,
    },
    .{
        .tag = .from_ui_amount,
        .selector = .{ 0x65, 0xcd, 0x9b, 0x3c },
        .parameters = "(uint256)",
        .kinds = &.{.uint256},
        .since = .v2,
    },
    .{
        .tag = .update_ui_multiplier,
        .selector = .{ 0x62, 0x8e, 0x60, 0x0f },
        .parameters = "(uint256,uint256)",
        .kinds = &.{ .uint256, .uint256 },
        .since = .v2,
    },
    .{
        .tag = .cancel_ui_multiplier_update,
        .selector = .{ 0x2c, 0x97, 0xa0, 0xf0 },
        .parameters = "()",
        .kinds = &.{},
        .since = .v2,
    },
    .{
        .tag = .supports_interface,
        .selector = .{ 0x01, 0xff, 0xc9, 0xa7 },
        .parameters = "(bytes4)",
        .kinds = &.{.bytes4},
        .since = .v2,
    },
};

pub fn selectorOf(tag: Tag) [4]u8 {
    for (&FUNCTIONS) |*f| {
        if (f.tag == tag) return f.selector;
    }
    return @splat(0);
}

fn find(selector: [4]u8, variant: ctx_mod.B20Variant, version: Version) ?*const Function {
    for (&FUNCTIONS) |*f| {
        if (@backingInt(f.since) > @backingInt(version)) continue;
        if (!available(f.tag, variant)) continue;
        if (std.mem.eql(u8, &f.selector, &selector)) return f;
    }
    return null;
}

fn variantOf(context: *const Context) ctx_mod.B20Variant {
    return ctx_mod.b20Variant(context.address) orelse .asset;
}

fn available(tag: Tag, variant: ctx_mod.B20Variant) bool {
    return switch (tag) {
        .operator_role, .wad_precision, .is_announcement_id_used, .multiplier, .to_scaled_balance, .to_raw_balance, .scaled_balance_of, .update_multiplier, .batch_mint, .extra_metadata, .update_extra_metadata, .announce, .max_ui_multiplier, .ui_multiplier, .new_ui_multiplier, .effective_at, .balance_of_ui, .total_supply_ui, .to_ui_amount, .from_ui_amount, .update_ui_multiplier, .cancel_ui_multiplier_update, .supports_interface => variant == .asset,
        .currency => variant == .stablecoin,
        else => true,
    };
}

pub fn dispatch(context: *Context, input: []const u8) Error![]const u8 {
    if (context.value != 0) return context.revertSelector(ctx_mod.SELECTOR_NON_PAYABLE);
    try context.chargeCalldata(input);
    if (!try context.accountHasCode(context.address)) return context.revert(&.{});
    return route(context, input, false);
}

pub fn route(context: *Context, input: []const u8, privileged: bool) Error![]const u8 {
    const selector = ctx_mod.selectorOf(input);
    const function = find(
        selector,
        variantOf(context),
        versionOf(context),
    ) orelse return context.revertUnknown(selector);
    if (function.tag != .announce) return execute(context, function, input, privileged);
    const args = try decode(context, function, input);
    try announce(context, &args, privileged);
    return &.{};
}

fn decode(context: *Context, function: *const Function, input: []const u8) Error!Arguments {
    var failure: ctx_mod.DecodeFailure = .overrun;
    const maximum = enumerationMax(versionOf(context));
    return abi.decodeArguments(input[4..], function.kinds, maximum, &failure) orelse
        return context.revertDecode(function.selector, function.parameters, failure, input[4..], function.kinds);
}

fn execute(context: *Context, function: *const Function, input: []const u8, privileged: bool) Error![]const u8 {
    const args = try decode(context, function, input);
    if (try view(context, function.tag, &args)) |output| return output;
    if (try movement(context, function.tag, &args, privileged)) |output| return output;
    try administration(context, function.tag, &args, privileged);
    return &.{};
}

fn announce(context: *Context, args: *const Arguments, privileged: bool) Error!void {
    if (!privileged) try b20.ensureRole(context, context.caller, ROLE_OPERATOR);
    const id = args.bytes(1);
    const id_slot = stringSlot(id, BASE_ANNOUNCEMENT_IDS);
    if (try context.sload(id_slot) != 0) {
        return revertWithBytes(context, ERROR_ANNOUNCEMENT_ID_USED, id);
    }
    try context.sstore(id_slot, 1);
    const fields = [3][]const u8{ id, args.bytes(2), args.bytes(3) };
    const encoded = try encodeDynamic(context, 0, &.{}, &fields);
    const topics = [2][32]u8{ EVENT_ANNOUNCEMENT, addressWord(context.caller) };
    try context.emit(&topics, encoded);
    var item: u32 = 0;
    while (item < args.bytesCount(0)) : (item += 1) {
        try internalCall(context, args.bytesItem(0, item), privileged);
    }
    const end_encoded = try encodeDynamic(context, 0, &.{}, &.{id});
    try context.emit(&.{EVENT_END_ANNOUNCEMENT}, end_encoded);
}

fn internalCall(context: *Context, call: []const u8, privileged: bool) Error!void {
    if (call.len < 4) return revertWithBytes(context, ERROR_INTERNAL_CALL_MALFORMED, call);
    const function = find(call[0..4].*, .asset, versionOf(context)) orelse
        return revertWithBytes(context, ERROR_INTERNAL_CALL_FAILED, call);
    if (function.tag == .announce) return context.revertSelector(ERROR_ANNOUNCEMENT_IN_PROGRESS);
    _ = execute(context, function, call, privileged) catch |err| switch (err) {
        error.Revert => {
            if (context.panicked()) return error.Revert;
            return revertWithBytes(context, ERROR_INTERNAL_CALL_FAILED, call);
        },
        else => |other| return other,
    };
}

fn padded32(len: usize) error{OutOfMemory}!usize {
    const sum = std.math.add(usize, len, 31) catch return error.OutOfMemory;
    return sum & ~@as(usize, 31);
}

fn revertWithBytes(context: *Context, selector: [4]u8, bytes: []const u8) Error!void {
    const out = try encodeDynamic(context, 4, &.{}, &.{bytes});
    out[0..4].* = selector;
    return context.revert(out);
}

fn writeU256(context: *Context, value: u256) []const u8 {
    return context.writeWord(word(value));
}

fn writeBool(context: *Context, value: bool) []const u8 {
    return writeU256(context, @intFromBool(value));
}

fn encodeDynamic(
    context: *Context,
    prefix_len: usize,
    heads: []const [32]u8,
    values: []const []const u8,
) error{OutOfMemory}![]u8 {
    const head_count = std.math.add(usize, heads.len, values.len) catch return error.OutOfMemory;
    var payload_len = std.math.mul(usize, 32, head_count) catch return error.OutOfMemory;
    for (values) |value| {
        const padded = try padded32(value.len);
        payload_len = std.math.add(usize, payload_len, 32) catch return error.OutOfMemory;
        payload_len = std.math.add(usize, payload_len, padded) catch return error.OutOfMemory;
    }
    const total_len = std.math.add(usize, prefix_len, payload_len) catch return error.OutOfMemory;
    const out = try context.ensureOut(total_len);
    const buffer = out[prefix_len..total_len];
    var length: usize = 32 * head_count;
    for (heads, 0..) |head, index| buffer[32 * index ..][0..32].* = head;
    for (values, 0..) |value, index| {
        buffer[32 * (heads.len + index) ..][0..32].* = word(length);
        buffer[length..][0..32].* = word(value.len);
        @memcpy(buffer[length + 32 ..][0..value.len], value);
        const padded = (value.len + 31) & ~@as(usize, 31);
        @memset(buffer[length + 32 + value.len ..][0 .. padded - value.len], 0);
        length += 32 + padded;
    }
    return out;
}

fn writeString(context: *Context, value: []const u8) error{OutOfMemory}![]const u8 {
    return encodeDynamic(context, 0, &.{}, &.{value});
}

fn loadString(context: *Context, slot: u256) Error![]const u8 {
    return storage.load(context, slot);
}

fn stringSlot(key: []const u8, base: u256) u256 {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    hasher.update(key);
    hasher.update(&word(base));
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.mem.readInt(u256, &digest, .big);
}

fn constant(tag: Tag) ?u256 {
    return switch (tag) {
        .default_admin_role => b20.ROLE_DEFAULT_ADMIN,
        .mint_role => b20.ROLE_MINT,
        .burn_role => b20.ROLE_BURN,
        .burn_blocked_role => b20.ROLE_BURN_BLOCKED,
        .pause_role => b20.ROLE_PAUSE,
        .unpause_role => b20.ROLE_UNPAUSE,
        .metadata_role => b20.ROLE_METADATA,
        .operator_role => ROLE_OPERATOR,
        .transfer_sender_policy => b20.PolicyScope.transfer_sender.id(),
        .transfer_receiver_policy => b20.PolicyScope.transfer_receiver.id(),
        .transfer_executor_policy => b20.PolicyScope.transfer_executor.id(),
        .mint_receiver_policy => b20.PolicyScope.mint_receiver.id(),
        .wad_precision => WAD,
        .seize_role => b20.ROLE_SEIZE,
        .seize_exempt_policy => b20.PolicyScope.seize_exempt.id(),
        .seize_receiver_policy => b20.PolicyScope.seize_receiver.id(),
        .max_ui_multiplier => UI_MULTIPLIER_MAX,
        else => null,
    };
}

fn view(context: *Context, tag: Tag, args: *const Arguments) Error!?[]const u8 {
    if (constant(tag)) |value| return writeU256(context, value);
    return switch (tag) {
        .name => try writeString(context, try loadString(context, b20.SLOT_NAME)),
        .symbol => try writeString(context, try loadString(context, b20.SLOT_SYMBOL)),
        .contract_uri => try writeString(context, try loadString(context, b20.SLOT_CONTRACT_URI)),
        .decimals => writeU256(context, try decimals(context)),
        .total_supply => writeU256(context, try context.sload(b20.SLOT_TOTAL_SUPPLY)),
        .supply_cap => writeU256(context, try context.sload(b20.SLOT_SUPPLY_CAP)),
        .balance_of => writeU256(context, try b20.balanceOf(context, args.address(0))),
        .allowance => writeU256(context, try context.sload(b20.allowanceSlot(args.address(0), args.address(1)))),
        .nonces => writeU256(context, try context.sload(b20.nonceSlot(args.address(0)))),
        .has_role => writeBool(context, try b20.hasRole(context, args.uint256(0), args.address(1))),
        .get_role_admin => writeU256(context, try b20.roleAdmin(context, args.uint256(0))),
        else => viewExtension(context, tag, args),
    };
}

fn viewExtension(context: *Context, tag: Tag, args: *const Arguments) Error!?[]const u8 {
    return switch (tag) {
        .paused_features => try pausedFeatures(context),
        .is_paused => writeBool(context, try b20.paused(context) & (@as(u256, 1) << @intCast(args.small(0))) != 0),
        .policy_id => writeU256(context, try b20.policyId(context, try supportedScope(context, args.uint256(0)))),
        .multiplier, .ui_multiplier => writeU256(context, try multiplier(context)),
        .new_ui_multiplier => writeU256(context, try newUiMultiplier(context)),
        .effective_at => writeU256(context, (try pending(context)).effective_at),
        .currency => try writeString(context, try loadString(context, STABLECOIN_ROOT)),
        .domain_separator => context.writeWord(try domainSeparator(context)),
        .eip712_domain => try eip712Domain(context),
        .to_scaled_balance, .to_ui_amount => writeU256(context, try toScaled(context, args.uint256(0))),
        .total_supply_ui => writeU256(context, try toScaled(context, try context.sload(b20.SLOT_TOTAL_SUPPLY))),
        .supports_interface => blk: {
            const id = args.words[0][0..4].*;
            var ok = std.mem.eql(u8, &id, &INTERFACE_ERC165);
            for (INTERFACES_ERC8056) |known| ok = ok or std.mem.eql(u8, &id, &known);
            break :blk writeBool(context, ok);
        },
        .to_raw_balance, .from_ui_amount => blk: {
            const divisor = try multiplier(context);
            const product = std.math.mul(u256, args.uint256(0), WAD) catch return b20.overflow(context);
            break :blk writeU256(context, product / divisor);
        },
        .scaled_balance_of, .balance_of_ui => writeU256(
            context,
            try toScaled(context, try b20.balanceOf(context, args.address(0))),
        ),
        .extra_metadata => try writeString(
            context,
            try loadString(context, stringSlot(args.bytes(0), BASE_EXTRA_METADATA)),
        ),
        .is_announcement_id_used => writeBool(
            context,
            try context.sload(stringSlot(args.bytes(0), BASE_ANNOUNCEMENT_IDS)) != 0,
        ),
        else => null,
    };
}

fn decimals(context: *Context) Error!u8 {
    if (variantOf(context) == .stablecoin) return DECIMALS_MIN;
    const value: u8 = @truncate(try context.sload(SLOT_DECIMALS));
    return if (value == 0) DECIMALS_MIN else value;
}

fn storedMultiplier(context: *Context) Error!u256 {
    const value = try context.sload(SLOT_MULTIPLIER);
    return if (value == 0) WAD else value;
}

const Pending = struct { multiplier: u128, effective_at: u64 };

fn pending(context: *Context) Error!Pending {
    const value = try context.sload(SLOT_PENDING);
    return .{ .multiplier = @truncate(value), .effective_at = @truncate(value >> 128) };
}

fn multiplier(context: *Context) Error!u256 {
    if (versionOf(context) == .v1) return storedMultiplier(context);
    const effective_at = (try pending(context)).effective_at;
    if (effective_at != 0 and context.timestamp >= effective_at) {
        const matured = (try pending(context)).multiplier;
        if (matured != 0) return matured;
    }
    return storedMultiplier(context);
}

fn newUiMultiplier(context: *Context) Error!u256 {
    const scheduled = try pending(context);
    if (scheduled.effective_at > context.timestamp) return (try pending(context)).multiplier;
    return multiplier(context);
}

fn toScaled(context: *Context, balance: u256) Error!u256 {
    const product = std.math.mul(u256, balance, try multiplier(context)) catch return b20.overflow(context);
    return product / WAD;
}

fn pausedFeatures(context: *Context) Error![]const u8 {
    const flags = try b20.paused(context);
    var count: u8 = 0;
    const count_max: u8 = if (versionOf(context) == .v1) 3 else 4;
    const out = try context.ensureOut(64 + 32 * @as(usize, count_max));
    for (0..count_max) |feature| {
        if (flags & (@as(u256, 1) << @intCast(feature)) == 0) continue;
        out[64 + 32 * @as(usize, count) ..][0..32].* = word(feature);
        count += 1;
    }
    out[0..32].* = word(32);
    out[32..64].* = word(count);
    return out[0 .. 64 + 32 * @as(usize, count)];
}

fn supportedScope(context: *Context, id: u256) Error!b20.PolicyScope {
    const scope = b20.PolicyScope.fromId(id) orelse return context.revertWord(ERROR_UNSUPPORTED_POLICY_TYPE, word(id));
    if (versionOf(context) == .v2) return scope;
    return switch (scope) {
        .seize_exempt, .seize_receiver => context.revertWord(ERROR_UNSUPPORTED_POLICY_TYPE, word(id)),
        else => scope,
    };
}

fn emitMemo(context: *Context, memo: *const [32]u8) Error!void {
    const topics = [3][32]u8{ EVENT_MEMO, addressWord(context.caller), memo.* };
    try context.emit(&topics, &.{});
}

fn movement(context: *Context, tag: Tag, args: *const Arguments, privileged: bool) Error!?[]const u8 {
    const caller = context.caller;
    switch (tag) {
        .transfer, .transfer_with_memo => {
            if (versionOf(context) == .v1) {
                try b20.ensureNotPaused(context, .transfer);
                try b20.transferInner(context, caller, args.address(0), args.uint256(1), privileged);
            } else {
                try b20.transferV2(context, args.address(0), args.uint256(1), privileged);
            }
            if (tag == .transfer_with_memo) try emitMemo(context, args.words[2]);
            return writeBool(context, true);
        },
        .transfer_from, .transfer_from_with_memo => {
            if (versionOf(context) == .v1) {
                try b20.transferFrom(context, args.address(0), args.address(1), args.uint256(2), privileged);
            } else {
                try b20.transferFromV2(context, args.address(0), args.address(1), args.uint256(2), privileged);
            }
            if (tag == .transfer_from_with_memo) try emitMemo(context, args.words[3]);
            return writeBool(context, true);
        },
        .approve => {
            try b20.approve(context, caller, args.address(0), args.uint256(1));
            return writeBool(context, true);
        },
        .mint, .mint_with_memo => {
            try b20.ensureNotPaused(context, .mint);
            if (!privileged) try b20.ensureRole(context, caller, b20.ROLE_MINT);
            try mint(context, args.address(0), args.uint256(1));
            if (tag == .mint_with_memo) try emitMemo(context, args.words[2]);
        },
        .burn, .burn_with_memo => {
            try b20.ensureNotPaused(context, .burn);
            try b20.ensureRole(context, caller, b20.ROLE_BURN);
            try b20.burnInner(context, caller, args.uint256(0));
            if (tag == .burn_with_memo) try emitMemo(context, args.words[1]);
        },
        .burn_blocked => {
            try b20.ensureNotPaused(context, .burn);
            if (!privileged) try b20.ensureRole(context, caller, b20.ROLE_BURN_BLOCKED);
            try b20.ensureBlocked(context, args.address(0));
            try b20.burnInner(context, args.address(0), args.uint256(1));
            const topics = [3][32]u8{ EVENT_BURNED_BLOCKED, addressWord(caller), addressWord(args.address(0)) };
            try context.emit(&topics, &word(args.uint256(1)));
        },
        .batch_mint => try batchMint(context, args, privileged),
        .seize_with_memo => try seize(context, args),
        else => return null,
    }
    return &.{};
}

fn seize(context: *Context, args: *const Arguments) Error!void {
    try b20.ensureNotPaused(context, .seize);
    try b20.ensureRole(context, context.caller, b20.ROLE_SEIZE);
    const from = args.address(0);
    const to = args.address(1);
    const amount = args.uint256(2);
    if (b20.receiverRejected(context, to)) return context.revertWord(b20.ERROR_INVALID_RECEIVER, addressWord(to));
    if (b20.isZero(from)) return context.revertWord(b20.ERROR_INVALID_SENDER, addressWord(from));
    if (b20.same(from, to)) return context.revertWord(b20.ERROR_INVALID_RECEIVER, addressWord(to));
    try b20.ensureSeizable(context, from);
    try b20.ensurePolicy(context, .seize_receiver, to);
    try b20.moveBalance(context, from, to, amount);
    try emitMemo(context, args.words[3]);
    const topics = [4][32]u8{ EVENT_SEIZED, addressWord(context.caller), addressWord(from), addressWord(to) };
    try context.emit(&topics, &word(amount));
}

fn mint(context: *Context, to: [20]u8, amount: u256) Error!void {
    if (b20.receiverRejected(context, to)) return context.revertWord(b20.ERROR_INVALID_RECEIVER, addressWord(to));
    try b20.ensurePolicy(context, .mint_receiver, to);
    const supply = try context.sload(b20.SLOT_TOTAL_SUPPLY);
    const cap = try context.sload(b20.SLOT_SUPPLY_CAP);
    const attempted = std.math.add(u256, supply, amount) catch return b20.overflow(context);
    if (attempted > cap) return b20.revertWords(context, ERROR_SUPPLY_CAP_EXCEEDED, &.{ word(cap), word(attempted) });
    try context.sstore(b20.SLOT_TOTAL_SUPPLY, attempted);
    const balance = try b20.balanceOf(context, to);
    const updated = std.math.add(u256, balance, amount) catch return b20.overflow(context);
    try context.sstore(b20.balanceSlot(to), updated);
    try b20.emitTransfer(context, ZERO_ADDRESS, to, amount);
}

fn batchMint(context: *Context, args: *const Arguments, privileged: bool) Error!void {
    try b20.ensureNotPaused(context, .mint);
    if (!privileged) try b20.ensureRole(context, context.caller, b20.ROLE_MINT);
    const recipients = args.list(0);
    const amounts = args.list(1);
    if (recipients.count() != amounts.count()) {
        return b20.revertWords(context, ERROR_LENGTH_MISMATCH, &.{ word(recipients.count()), word(amounts.count()) });
    }
    if (recipients.count() == 0) return context.revertSelector(ERROR_EMPTY_BATCH);
    for (0..recipients.count()) |index| {
        try b20.ensureNotPaused(context, .mint);
        const recipient = recipients.word(@intCast(index))[12..32].*;
        const amount = std.mem.readInt(u256, amounts.word(@intCast(index)), .big);
        try mint(context, recipient, amount);
    }
}

fn administration(context: *Context, tag: Tag, args: *const Arguments, privileged: bool) Error!void {
    const caller = context.caller;
    switch (tag) {
        .pause, .unpause => try setPause(context, tag == .pause, args.list(0), privileged),
        .update_supply_cap => try updateSupplyCap(context, args.uint256(0), privileged),
        .update_name, .update_symbol, .update_contract_uri => {
            if (!privileged) try b20.ensureRole(context, caller, b20.ROLE_METADATA);
            try updateMetadata(context, tag, args.bytes(0));
        },
        .grant_role => try grantRole(context, args.uint256(0), args.address(1), privileged),
        .revoke_role => try revokeRole(context, args.uint256(0), args.address(1), privileged),
        .renounce_role => {
            const role = args.uint256(0);
            if (!b20.same(args.address(1), caller)) return context.revertSelector(ERROR_BAD_CONFIRMATION);
            try ensureNotLastAdmin(context, role, caller);
            try b20.revokeRoleUnchecked(context, role, caller, caller);
        },
        .renounce_last_admin => try renounceLastAdmin(context),
        .set_role_admin => try setRoleAdmin(context, args.uint256(0), args.uint256(1), privileged),
        .update_policy => try updatePolicy(context, args.uint256(0), args.uint64(1), privileged),
        .permit => try permit(context, args),
        .update_multiplier => try updateMultiplier(context, args.uint256(0), privileged),
        .update_ui_multiplier => try updateUiMultiplier(context, args.uint256(0), args.uint256(1), privileged),
        .cancel_ui_multiplier_update => try cancelUiMultiplierUpdate(context, privileged),
        .update_extra_metadata => {
            if (!privileged) try b20.ensureRole(context, caller, b20.ROLE_METADATA);
            try updateExtraMetadata(context, args.bytes(0), args.bytes(1));
        },
        else => {},
    }
}

fn setPause(context: *Context, pause: bool, features: abi.Array, privileged: bool) Error!void {
    const role = if (pause) b20.ROLE_PAUSE else b20.ROLE_UNPAUSE;
    if (!privileged) try b20.ensureRole(context, context.caller, role);
    if (features.count() == 0) return context.revertSelector(ERROR_EMPTY_FEATURE_SET);
    var flags = try b20.paused(context);
    for (0..features.count()) |index| {
        const mask = @as(u256, 1) << @intCast(features.word(@intCast(index))[31]);
        flags = if (pause) flags | mask else flags & ~mask;
    }
    try b20.setPaused(context, flags);
    const len = std.math.add(usize, 64, features.words.len) catch return error.OutOfMemory;
    const out = try context.ensureOut(len);
    out[0..32].* = word(32);
    out[32..64].* = word(features.count());
    @memcpy(out[64..len], features.words);
    const topics = [2][32]u8{ if (pause) EVENT_PAUSED else EVENT_UNPAUSED, addressWord(context.caller) };
    try context.emit(&topics, out[0..len]);
}

fn updateSupplyCap(context: *Context, cap: u256, privileged: bool) Error!void {
    if (!privileged) try b20.ensureRole(context, context.caller, b20.ROLE_DEFAULT_ADMIN);
    const supply = try context.sload(b20.SLOT_TOTAL_SUPPLY);
    if (cap < supply or cap > b20.SUPPLY_CAP_MAX) {
        return b20.revertWords(context, ERROR_INVALID_SUPPLY_CAP, &.{ word(supply), word(cap) });
    }
    const old = try context.sload(b20.SLOT_SUPPLY_CAP);
    try context.sstore(b20.SLOT_SUPPLY_CAP, cap);
    var data: [64]u8 = undefined;
    data[0..32].* = word(old);
    data[32..64].* = word(cap);
    const topics = [2][32]u8{ EVENT_SUPPLY_CAP_UPDATED, addressWord(context.caller) };
    try context.emit(&topics, &data);
}

fn updateMetadata(context: *Context, tag: Tag, value: []const u8) Error!void {
    const slot = switch (tag) {
        .update_name => b20.SLOT_NAME,
        .update_symbol => b20.SLOT_SYMBOL,
        else => b20.SLOT_CONTRACT_URI,
    };
    try storage.store(context, slot, value);
    if (tag == .update_contract_uri) return context.emit(&.{EVENT_CONTRACT_URI_UPDATED}, &.{});
    const encoded = try encodeDynamic(context, 0, &.{}, &.{value});
    const topics = [2][32]u8{ if (tag == .update_name) EVENT_NAME_UPDATED else EVENT_SYMBOL_UPDATED, addressWord(context.caller) };
    try context.emit(&topics, encoded);
    if (tag == .update_name) try context.emit(&.{EVENT_DOMAIN_CHANGED}, &.{});
}

fn ensureAdminMutationsAvailable(context: *Context) Error!void {
    if (try b20.roleMemberCount(context, b20.ROLE_DEFAULT_ADMIN) != 0) return;
    return b20.revertWords(
        context,
        b20.ERROR_UNAUTHORIZED_ACCOUNT,
        &.{ addressWord(context.caller), word(b20.ROLE_DEFAULT_ADMIN) },
    );
}

fn grantRole(context: *Context, role: u256, account: [20]u8, privileged: bool) Error!void {
    if (role == b20.ROLE_DEFAULT_ADMIN or !privileged) try ensureAdminMutationsAvailable(context);
    if (!privileged) try b20.ensureRole(context, context.caller, try b20.roleAdmin(context, role));
    try b20.grantRoleUnchecked(context, role, account, context.caller);
}

fn ensureNotLastAdmin(context: *Context, role: u256, account: [20]u8) Error!void {
    if (role != b20.ROLE_DEFAULT_ADMIN) return;
    if (!try b20.hasRole(context, role, account)) return;
    if (try b20.roleMemberCount(context, role) != 1) return;
    return context.revertSelector(ERROR_LAST_ADMIN_CANNOT_RENOUNCE);
}

fn revokeRole(context: *Context, role: u256, account: [20]u8, privileged: bool) Error!void {
    if (!privileged) {
        try ensureAdminMutationsAvailable(context);
        try b20.ensureRole(context, context.caller, try b20.roleAdmin(context, role));
    }
    try ensureNotLastAdmin(context, role, account);
    try b20.revokeRoleUnchecked(context, role, account, context.caller);
}

fn renounceLastAdmin(context: *Context) Error!void {
    const caller = context.caller;
    try b20.ensureRole(context, caller, b20.ROLE_DEFAULT_ADMIN);
    if (try b20.roleMemberCount(context, b20.ROLE_DEFAULT_ADMIN) != 1) return context.revertSelector(ERROR_NOT_SOLE_ADMIN);
    try b20.revokeRoleUnchecked(context, b20.ROLE_DEFAULT_ADMIN, caller, caller);
    const topics = [2][32]u8{ EVENT_LAST_ADMIN_RENOUNCED, addressWord(caller) };
    try context.emit(&topics, &.{});
}

fn setRoleAdmin(context: *Context, role: u256, admin_role: u256, privileged: bool) Error!void {
    const previous = try b20.roleAdmin(context, role);
    if (!privileged) {
        try ensureAdminMutationsAvailable(context);
        try b20.ensureRole(context, context.caller, previous);
    }
    try b20.setRoleAdmin(context, role, admin_role);
    const topics = [4][32]u8{ EVENT_ROLE_ADMIN_CHANGED, word(role), word(previous), word(admin_role) };
    try context.emit(&topics, &.{});
}

fn updatePolicy(context: *Context, scope_id: u256, id: u64, privileged: bool) Error!void {
    if (!privileged) try b20.ensureRole(context, context.caller, b20.ROLE_DEFAULT_ADMIN);
    const scope = try supportedScope(context, scope_id);
    const version = policy.versionOf(context);
    const stablecoin = variantOf(context) == .stablecoin and versionOf(context) == .v1;
    const old_first = if (stablecoin) try b20.policyId(context, scope) else 0;
    if (!try policy.policyExists(context, version, id)) return context.revertWord(ERROR_POLICY_NOT_FOUND, word(id));
    const old = if (stablecoin) old_first else try b20.policyId(context, scope);
    try b20.setPolicyId(context, scope, id);
    var data: [64]u8 = undefined;
    data[0..32].* = word(old);
    data[32..64].* = word(id);
    const topics = [2][32]u8{ EVENT_POLICY_UPDATED, word(scope_id) };
    try context.emit(&topics, &data);
}

fn updateMultiplier(context: *Context, value: u256, privileged: bool) Error!void {
    if (!privileged) try b20.ensureRole(context, context.caller, ROLE_OPERATOR);
    if (versionOf(context) == .v2) return updateMultiplierV2(context, value);
    if (value == 0) return context.revertSelector(ERROR_INVALID_MULTIPLIER);
    try context.sstore(SLOT_MULTIPLIER, value);
    try context.emit(&.{EVENT_MULTIPLIER_UPDATED}, &word(value));
}

fn updateMultiplierV2(context: *Context, value: u256) Error!void {
    if (value == 0 or value > UI_MULTIPLIER_MAX) return context.revertSelector(ERROR_INVALID_MULTIPLIER);
    const scheduled_multiplier = (try pending(context)).multiplier;
    const scheduled = try pending(context);
    const live = scheduled.effective_at > context.timestamp;
    const old = try multiplier(context);
    try context.sstore(SLOT_MULTIPLIER, value);
    if (scheduled.effective_at != 0) try clearPending(context);
    if (live) try emitCancelled(context, scheduled_multiplier, scheduled.effective_at);
    try context.emit(&.{EVENT_MULTIPLIER_UPDATED}, &word(value));
    try emitUiUpdated(context, old, value, context.timestamp);
}

fn clearPending(context: *Context) Error!void {
    const value = try context.sload(SLOT_PENDING);
    const lanes_mask = (@as(u256, 1) << 192) - 1;
    try context.sstore(SLOT_PENDING, value & ~lanes_mask);
}

fn emitCancelled(context: *Context, value: u128, effective_at: u64) Error!void {
    var data: [64]u8 = undefined;
    data[0..32].* = word(value);
    data[32..64].* = word(effective_at);
    try context.emit(&.{EVENT_UI_MULTIPLIER_UPDATE_CANCELLED}, &data);
}

fn emitUiUpdated(context: *Context, old: u256, new: u256, effective_at: u256) Error!void {
    var data: [96]u8 = undefined;
    data[0..32].* = word(old);
    data[32..64].* = word(new);
    data[64..96].* = word(effective_at);
    try context.emit(&.{EVENT_UI_MULTIPLIER_UPDATED}, &data);
}

fn updateUiMultiplier(context: *Context, value: u256, effective_at: u256, privileged: bool) Error!void {
    if (!privileged) try b20.ensureRole(context, context.caller, ROLE_OPERATOR);
    if (value == 0 or value > UI_MULTIPLIER_MAX) return context.revertSelector(ERROR_INVALID_MULTIPLIER);
    if (effective_at <= context.timestamp) return context.revertWord(ERROR_EFFECTIVE_AT_IN_PAST, word(effective_at));
    if (effective_at > std.math.maxInt(u64)) return context.revertWord(ERROR_EFFECTIVE_AT_TOO_FAR, word(effective_at));
    const scheduled_at = (try pending(context)).effective_at;
    if (scheduled_at > context.timestamp) return context.revertWord(ERROR_UPDATE_EXISTS, word(scheduled_at));
    if (scheduled_at != 0) try context.sstore(SLOT_MULTIPLIER, (try pending(context)).multiplier);
    const old = try storedMultiplier(context);
    const current = try context.sload(SLOT_PENDING);
    const lanes_mask = (@as(u256, 1) << 192) - 1;
    try context.sstore(SLOT_PENDING, (current & ~lanes_mask) | (value | (effective_at << 128)));
    try emitUiUpdated(context, old, value, effective_at);
}

fn cancelUiMultiplierUpdate(context: *Context, privileged: bool) Error!void {
    if (!privileged) try b20.ensureRole(context, context.caller, ROLE_OPERATOR);
    const scheduled_multiplier = (try pending(context)).multiplier;
    const scheduled = try pending(context);
    if (scheduled.effective_at <= context.timestamp) return context.revertSelector(ERROR_UPDATE_DOES_NOT_EXIST);
    try clearPending(context);
    try emitCancelled(context, scheduled_multiplier, scheduled.effective_at);
}

fn updateExtraMetadata(context: *Context, key: []const u8, value: []const u8) Error!void {
    if (key.len == 0) return context.revertSelector(ERROR_INVALID_METADATA_KEY);
    try storage.store(context, stringSlot(key, BASE_EXTRA_METADATA), value);
    const encoded = try encodeDynamic(context, 0, &.{}, &.{ key, value });
    try context.emit(&.{EVENT_EXTRA_METADATA_UPDATED}, encoded);
}

fn meteredKeccak(context: *Context, bytes: []const u8) Error![32]u8 {
    if (versionOf(context) == .v2) return context.meteredKeccak(bytes);
    return ctx_mod.keccak256(bytes);
}

fn domainSeparator(context: *Context) Error![32]u8 {
    const name = try loadString(context, b20.SLOT_NAME);
    const name_hash = try meteredKeccak(context, name);
    const version_hash = try meteredKeccak(context, "1");
    var encoded: [5 * 32]u8 = undefined;
    encoded[0..32].* = word(DOMAIN_TYPEHASH);
    encoded[32..64].* = name_hash;
    encoded[64..96].* = version_hash;
    encoded[96..128].* = word(context.chain_id);
    encoded[128..160].* = addressWord(context.address);
    return meteredKeccak(context, &encoded);
}

fn eip712Domain(context: *Context) Error![]const u8 {
    const name = try loadString(context, b20.SLOT_NAME);
    const name_pad = try padded32(name.len);
    const version_pad: usize = 32;
    const total_len = std.math.add(usize, 7 * 32 + 32 + 32 + version_pad + 32, name_pad) catch return error.OutOfMemory;
    const out = try context.ensureOut(total_len);
    var fields: [32]u8 = @splat(0);
    fields[0] = 0x0f;
    out[0..32].* = fields;
    out[96..128].* = word(context.chain_id);
    out[128..160].* = addressWord(context.address);
    out[160..192].* = @splat(0);
    var length: usize = 7 * 32;
    const tails = [2][]const u8{ name, "1" };
    for (tails, 0..) |tail, index| {
        out[32 * (index + 1) ..][0..32].* = word(length);
        out[length..][0..32].* = word(tail.len);
        const padded = (tail.len + 31) & ~@as(usize, 31);
        @memset(out[length + 32 ..][0..padded], 0);
        @memcpy(out[length + 32 ..][0..tail.len], tail);
        length += 32 + padded;
    }
    out[192..224].* = word(length);
    out[length..][0..32].* = word(0);
    return out[0 .. length + 32];
}

fn permit(context: *Context, args: *const Arguments) Error!void {
    const owner = args.address(0);
    const deadline = args.uint256(3);
    if (context.timestamp > deadline) return context.revertWord(ERROR_EXPIRED_SIGNATURE, word(deadline));
    const separator = try domainSeparator(context);
    const nonce_slot = b20.nonceSlot(owner);
    const nonce = try context.sload(nonce_slot);
    var encoded: [6 * 32]u8 = undefined;
    encoded[0..32].* = word(PERMIT_TYPEHASH);
    encoded[32..64].* = args.words[0].*;
    encoded[64..96].* = args.words[1].*;
    encoded[96..128].* = args.words[2].*;
    encoded[128..160].* = word(nonce);
    encoded[160..192].* = args.words[3].*;
    const struct_hash = try meteredKeccak(context, &encoded);
    var message: [66]u8 = undefined;
    message[0..2].* = .{ 0x19, 0x01 };
    message[2..34].* = separator;
    message[34..66].* = struct_hash;
    const signing_hash = try meteredKeccak(context, &message);
    if (versionOf(context) == .v2) try context.charge(RECOVER_GAS);
    const recovered = recover(signing_hash, args) orelse ZERO_ADDRESS;
    if (b20.isZero(recovered) or !b20.same(recovered, owner)) {
        return b20.revertWords(context, ERROR_INVALID_SIGNER, &.{ addressWord(recovered), addressWord(owner) });
    }
    const current = try context.sload(nonce_slot);
    if (current == std.math.maxInt(u256)) return b20.overflow(context);
    try context.sstore(nonce_slot, current + 1);
    try b20.approve(context, owner, args.address(1), args.uint256(2));
}

fn recover(hash: [32]u8, args: *const Arguments) ?[20]u8 {
    const v = args.small(4);
    if (v != 27 and v != 28) return null;
    const r = std.mem.readInt(u256, args.words[5], .big);
    const s = std.mem.readInt(u256, args.words[6], .big);
    if (r == 0 or s == 0 or s > SECP256K1_HALF_N) return null;
    const parity: u1 = @intCast(v - 27);
    const pubkey = crypto.secp256k1.recoverPubkeyPrecompile(&hash, r, s, parity) catch return null;
    return ctx_mod.keccak256(&pubkey)[12..32].*;
}

const testing = std.testing;

test "b20_token: ERC-7201 asset and stablecoin roots match definitions" {
    const asset_id = std.mem.readInt(u256, &ctx_mod.keccak256("base.b20.asset"), .big);
    const asset_outer = ctx_mod.keccak256(&word(asset_id - 1));
    try testing.expectEqual(ASSET_ROOT, std.mem.readInt(u256, &asset_outer, .big) & ~@as(u256, 0xff));
    const stable_id = std.mem.readInt(u256, &ctx_mod.keccak256("base.b20.stablecoin"), .big);
    const stable_outer = ctx_mod.keccak256(&word(stable_id - 1));
    try testing.expectEqual(STABLECOIN_ROOT, std.mem.readInt(u256, &stable_outer, .big) & ~@as(u256, 0xff));
    try testing.expectEqualSlices(u8, ctx_mod.keccak256("transfer(address,uint256)")[0..4], &selectorOf(.transfer));
    try testing.expectEqualSlices(
        u8,
        ctx_mod.keccak256("seizeWithMemo(address,address,uint256,bytes32)")[0..4],
        &selectorOf(.seize_with_memo),
    );
}
