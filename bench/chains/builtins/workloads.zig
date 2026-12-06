//! Shared synthetic snapshots for the built-in chain suites and their peer EVMs.
const std = @import("std");
const evm = @import("evm");
const Address = @import("voltaire").Address;

pub const sender = Address.fromU256(0xa11ce);
pub const recipient = Address.fromU256(0xb0b);
pub const contract = Address.fromU256(0xc0de);
const token0 = Address.fromU256(0x10001);
const token1 = Address.fromU256(0x10002);
pub const beneficiary = Address.fromU256(0xfee);
pub const funded = 1_000 * std.math.pow(u256, 10, 18);
pub const transfer = 1_000_000_000_000_000;
pub const arb = evm.layer2.arbitrum;

pub const Chain = enum {
    ethereum,
    base,
    arbitrum,

    pub fn spec(self: Chain) evm.chains.ChainSpec {
        return switch (self) {
            .ethereum => evm.chains.registry.ETHEREUM_SPEC,
            .base => evm.chains.registry.BASE_SPEC,
            .arbitrum => evm.chains.registry.ARBITRUM_ONE_SPEC,
        };
    }

    pub fn title(self: Chain) []const u8 {
        return switch (self) {
            .ethereum => "Ethereum (`1`, Osaka)",
            .base => "Base (`8453`, Denim/Osaka)",
            .arbitrum => "Arbitrum One (`42161`, ArbOS 40/Prague)",
        };
    }

    pub fn block(self: Chain) u64 {
        return switch (self) {
            .ethereum => 24_000_000,
            .base => 53_000_000,
            .arbitrum => 320_000_000,
        };
    }

    pub fn timestamp(self: Chain) u64 {
        return switch (self) {
            .ethereum => 1_765_000_000,
            .base => evm.layer2.base.hardforks.MAINNET.denim.?,
            .arbitrum => 1_750_000_000,
        };
    }

    pub fn baseFee(self: Chain) u64 {
        return switch (self) {
            .ethereum => 20_000_000_000,
            .base => 1_000_000,
            .arbitrum => 100_000_000,
        };
    }

    pub fn tip(self: Chain) u64 {
        return switch (self) {
            .ethereum => 2_000_000_000,
            .base => 500_000,
            .arbitrum => 0, // Nitro drops tips.
        };
    }
};

pub fn word(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

pub fn int(bytes: *const [32]u8) u256 {
    return std.mem.readInt(u256, bytes, .big);
}

pub fn hash(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(data, &out, .{});
    return out;
}

fn balanceSlot(owner: Address) u256 {
    @setEvalBranchQuota(100_000);
    return int(&hash(&(word(owner.toU256()) ++ word(1))));
}

pub const Slot = extern struct {
    address: [20]u8,
    key: [32]u8,
    initial: [32]u8,

    fn seed(address: Address, key: u256, value: u256) Slot {
        return .{ .address = address.bytes, .key = word(key), .initial = word(value) };
    }
};

pub const Contract = extern struct {
    address: [20]u8,
    code: [*]const u8,
    code_len: usize,

    fn at(address: Address, code: []const u8) Contract {
        return .{ .address = address.bytes, .code = code.ptr, .code_len = code.len };
    }
};

pub const Fixture = extern struct {
    name: [*:0]const u8,
    to: [20]u8 = contract.bytes,
    gas_limit: u64 = 350_000,
    value: u64 = 0,
    input: [*]const u8 = "".ptr,
    input_len: usize = 0,
    contracts: [*]const Contract = &.{},
    contracts_len: usize = 0,
    slots: [*]const Slot = &.{},
    slots_len: usize = 0,

    pub fn data(self: Fixture) []const u8 {
        return self.input[0..self.input_len];
    }
};

// Runtime code from bench/compare/workloads/uniswap_v2_pair.json. Its ERC-20
// liquidity-token implementation also backs the token contracts in the swap snapshot.
const pair_code = hexBytes(std.mem.trim(u8, @embedFile("uniswap_v2_pair.hex"), "\n"));
fn hexBytes(comptime value: []const u8) [value.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    var bytes: [value.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, value) catch @compileError("invalid benchmark hex");
    return bytes;
}

const erc20_data = hexBytes("a9059cbb") ++ word(recipient.toU256()) ++ word(23);
const swap_data = hexBytes("022c0d9f") ++ word(0) ++ word(90) ++ word(recipient.toU256()) ++ word(128) ++ word(0);
const erc20_code = [_]Contract{Contract.at(contract, &pair_code)};
const swap_code = [_]Contract{
    Contract.at(contract, &pair_code),
    Contract.at(token0, &pair_code),
    Contract.at(token1, &pair_code),
};
const erc20_slots = [_]Slot{
    Slot.seed(contract, balanceSlot(sender), 1_000),
    Slot.seed(contract, balanceSlot(recipient), 40),
};
const swap_slots = [_]Slot{
    Slot.seed(contract, 6, token0.toU256()),
    Slot.seed(contract, 7, token1.toU256()),
    Slot.seed(contract, 8, 1_000 | (1_000 << 112)),
    Slot.seed(contract, 9, 0),
    Slot.seed(contract, 10, 0),
    Slot.seed(contract, 12, 1),
    Slot.seed(token0, balanceSlot(contract), 1_100),
    Slot.seed(token1, balanceSlot(contract), 1_000),
    Slot.seed(token1, balanceSlot(recipient), 40),
};
const slot0 = [_]Slot{Slot.seed(contract, 0, 0)};

// 200 iterations, accumulate a checksum in storage. The Prague variant uses
// ISZERO on the same operand in place of CLZ.
const compute = hexBytes("600060c85b801e81019091019060019003806004575060005500");
const compute_prague = compute[0..6].* ++ [_]u8{0x15} ++ compute[7..].*;
// Derive 64 mapping keys by hashing a different index each time.
const keccak = hexBytes("600060405b80600052600260205260406000209091189060019003806004575060005500");
const p256 = hexBytes(
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d" ++
        "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac" ++
        "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60" ++
        "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3" ++
        "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e",
);
const modexp = word(32) ++ word(32) ++ word(32) ++ word(3) ++ word(257) ++ word(17);
const arb_sys = arb.abi.selector("arbBlockNumber()");
const arb_info = arb.abi.selector("getCurrentTxL1GasFees()");

pub fn fixtures(comptime chain: Chain) []const Fixture {
    return &([_]Fixture{
        .{ .name = "eth_transfer", .to = recipient.bytes, .value = transfer, .gas_limit = if (chain == .arbitrum) 350_000 else 21_000 },
        .{
            .name = "erc20_transfer",
            .input = &erc20_data,
            .input_len = erc20_data.len,
            .contracts = &erc20_code,
            .contracts_len = erc20_code.len,
            .slots = &erc20_slots,
            .slots_len = erc20_slots.len,
        },
        .{
            .name = "uniswap_v2_swap",
            .input = &swap_data,
            .input_len = swap_data.len,
            .contracts = &swap_code,
            .contracts_len = swap_code.len,
            .slots = &swap_slots,
            .slots_len = swap_slots.len,
        },
        codeFixture("keccak_mapping", &keccak),
        if (chain == .arbitrum) codeFixture("compute_prague", &compute_prague) else codeFixture("compute_clz", &compute),
    } ++ switch (chain) {
        .ethereum => [_]Fixture{
            callFixture("p256verify", 0x100, &p256),
            callFixture("modexp", 5, &modexp),
        },
        .base => [_]Fixture{callFixture("p256verify", 0x100, &p256)},
        .arbitrum => [_]Fixture{
            callFixture("arbsys_block_number", 0x64, &arb_sys),
            callFixture("arbgasinfo_poster_fee", 0x6c, &arb_info),
        },
    });
}

fn codeFixture(comptime name: [:0]const u8, comptime code: []const u8) Fixture {
    const accounts = [_]Contract{Contract.at(contract, code)};
    return .{ .name = name, .contracts = &accounts, .contracts_len = 1, .slots = &slot0, .slots_len = 1 };
}

fn callFixture(name: [:0]const u8, to: u256, data: []const u8) Fixture {
    return .{ .name = name, .to = Address.fromU256(to).bytes, .input = data.ptr, .input_len = data.len };
}
