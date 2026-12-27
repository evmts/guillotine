//! Transaction rules of the reference model, in the order of src/tx_runner.zig:
//! validateTxEnvelope, validateBlockLimit, computeEffectiveGasPrice, computeGasSchedule, the
//! sender checks of executeTxInternal, plainTransfer and settlePostExecution.
const std = @import("std");
const gpu = @import("gpu");
const abi = gpu.abi;
const script = @import("txstate_script.zig");
const model = @import("txstate_model.zig");
const Address = model.Address;
const Group = model.Group;
const Receipt = model.Receipt;

pub const Entry = struct { addr: Address, keys: []const u256 };
pub const Tx = struct {
    kind: u8 = 0,
    from: Address,
    /// Null creates a contract.
    to: ?Address,
    nonce: u64 = 0,
    gas_limit: u32,
    /// Gas price of kinds 0 and 1.
    max_fee: u128 = 0,
    tip: u128 = 0,
    value: u256 = 0,
    data: []const u8 = &.{},
    list: []const Entry = &.{},
};

/// Status numbers of shaders/abi.h (GE_ST_*).
pub const St = enum(u32) {
    success = 1,
    call_balance = 16,
    bad_nonce = 32,
    bad_balance,
    bad_intrinsic,
    bad_fee,
    bad_tip,
    bad_sender,
    bad_gas_cap,
    bad_block_gas,
    bad_initcode,
    bad_nonce_max,
    bad_type,
    unsupported_tx = 66,
    unsupported_delegation = 67,
};

pub const Schedule = struct { intrinsic: u128, floor: u128 };

pub fn schedule(fork: u32, tx: Tx) Schedule {
    var tokens: u128 = 0;
    for (tx.data) |b| tokens += if (b == 0) 1 else 4;
    var gas: u128 = 21_000 + 4 * tokens;
    if (tx.to == null) gas += 32_000 + 2 * ((tx.data.len + 31) / 32);
    for (tx.list) |entry| gas += 2_400 + 1_900 * @as(u128, entry.keys.len);
    return .{ .intrinsic = gas, .floor = if (fork >= 1) 21_000 + 10 * tokens else 0 };
}

fn check(env: model.Env, tx: Tx) ?St {
    if (tx.kind > 4) return .bad_type;
    if (tx.kind > 2) return .unsupported_tx;
    if (tx.kind == 0 and tx.list.len > 0) return .bad_type;
    if (env.fork >= 2 and tx.gas_limit > 16_777_216) return .bad_gas_cap;
    if (tx.to == null and tx.data.len > 49_152) return .bad_initcode;
    if (tx.gas_limit > env.block_gas) return .bad_block_gas;
    if (tx.kind == 2 and tx.tip > tx.max_fee) return .bad_tip;
    if (tx.max_fee < env.base_fee) return .bad_fee;
    const gas = schedule(env.fork, tx);
    if (tx.gas_limit < @max(gas.intrinsic, gas.floor)) return .bad_intrinsic;
    return null;
}

fn effectivePrice(env: model.Env, tx: Tx) u256 {
    if (tx.kind < 2) return tx.max_fee;
    return @min(@as(u256, tx.max_fee), @as(u256, env.base_fee) + tx.tip);
}

fn checkSender(g: *Group, tx: Tx) !?St {
    const sender = g.now.account(tx.from);
    try g.see(tx.from, abi.acc_code);
    const code = g.world.codes.items[sender.code];
    if (sender.code != 0 and !(code.delegation and g.env.fork >= 1)) return .bad_sender;
    try g.seeSpend(tx.from);
    if (sender.nonce != tx.nonce) return .bad_nonce;
    if (sender.nonce == std.math.maxInt(u64)) return .bad_nonce_max;
    const need = @as(u512, tx.gas_limit) * tx.max_fee + tx.value;
    if (need <= sender.balance) return null;
    // A cost above 256 bits is refused whatever the balance is.
    if (need < 1 << 256) try g.see(tx.from, abi.acc_bal);
    return .bad_balance;
}

fn refuse(g: *Group, status: St, detail: u32) Receipt {
    g.fault = .{ .status = @backingInt(status), .detail = detail };
    return .{ .status = @backingInt(status), .detail = detail };
}

pub fn begin(g: *Group, tx: Tx) !?Receipt {
    if (check(g.env, tx)) |status| {
        if (status == .unsupported_tx) return refuse(g, status, tx.kind);
        return .{ .status = @backingInt(status) };
    }
    if (try checkSender(g, tx)) |status| return .{ .status = @backingInt(status) };
    const gas = schedule(g.env.fork, tx);
    const price = effectivePrice(g.env, tx);
    var target: Address = 0;
    var code: u32 = 0;
    if (tx.to) |to| {
        target = to;
        try g.see(to, abi.acc_code);
        code = g.now.account(to).code;
        if (g.env.fork >= 1 and g.world.codes.items[code].delegation) return refuse(g, .unsupported_delegation, 0);
        if (code == 0 and !g.env.precompile(to)) {
            return try plain(g, tx, @intCast(@max(gas.intrinsic, gas.floor)), price);
        }
    } else {
        target = createAddress(tx.from, .{ @truncate(tx.nonce), @truncate(tx.nonce >> 32), 0, 0, 0, 0, 0, 0 });
        code = try g.world.addCode(tx.data);
    }
    const sender = try g.account(tx.from);
    sender.balance -= tx.gas_limit * price;
    sender.nonce += 1;
    try g.frame.warm.put(g.arena, tx.from, {});
    try g.frame.warm.put(g.arena, target, {});
    for (tx.list) |entry| {
        try g.frame.warm.put(g.arena, entry.addr, {});
        for (entry.keys) |key| try g.frame.warm_slots.put(g.arena, .{ .addr = entry.addr, .key = key }, {});
    }
    g.run = .{
        .tx = tx,
        .target = target,
        .code = code,
        .price = price,
        .gas = @intCast(tx.gas_limit - gas.intrinsic),
        .floor = @intCast(gas.floor),
    };
    return null;
}

fn plain(g: *Group, tx: Tx, least: u32, price: u256) !Receipt {
    var used = least;
    var status: St = .success;
    const moves = tx.value != 0 and tx.to.? != tx.from;
    if (moves) {
        if (try g.credit(tx.to.?, tx.value)) {
            (try g.account(tx.from)).balance -= tx.value;
        } else {
            status = .call_balance;
            used = tx.gas_limit;
        }
    }
    const sender = try g.account(tx.from);
    sender.nonce += 1;
    sender.balance -= used * price;
    if (!try payCoinbase(g, used, price)) {
        // The flags of a refused transaction may be too strict, never too weak.
        if (moves and status == .success) try g.see(tx.to.?, abi.acc_write);
        return refusePaid(g, tx.from);
    }
    return .{ .status = @backingInt(status), .gas_used = used };
}
/// Refuses a transaction that has already paid for its gas: the sender counts as written.
pub fn refusePaid(g: *Group, sender: Address) !Receipt {
    try g.see(sender, abi.acc_write);
    return refuse(g, .unsupported_tx, 0x100);
}

fn payCoinbase(g: *Group, used: u32, price: u256) !bool {
    const fee = used * (price - g.env.base_fee);
    if (!g.env.serial) {
        // Deferred fees against a high base balance require a serial replay, even if the
        // transaction never otherwise touches the beneficiary. No overlay account is observed.
        if (fee != 0 and g.world.base.account(g.env.coinbase).balance >= 1 << 255) {
            g.coinbase = true;
            g.coinbase_ever = true;
        }
        return true;
    }
    return g.credit(g.env.coinbase, fee);
}

pub fn end(g: *Group) !Receipt {
    const r = g.run;
    const ok = r.status == model.abi_success;
    const raw = r.tx.gas_limit - r.gas_left;
    const counter: u32 = if (ok and g.frame.refund > 0) @intCast(g.frame.refund) else 0;
    const refund = @min(raw / 5, counter);
    const used = @max(raw - refund, r.floor);
    if (!try g.credit(r.tx.from, (r.tx.gas_limit - used) * r.price)) return refusePaid(g, r.tx.from);
    if (!try payCoinbase(g, used, r.price)) return refusePaid(g, r.tx.from);
    if (ok) {
        for (g.frame.destroyed.keys()) |addr| try g.delete(addr);
    }
    return .{
        .status = r.status,
        .gas_used = used,
        .gas_refund = refund,
        .out = r.out,
        .out_len = r.out_len,
        .logs = if (ok) g.frame.logs.items else &.{},
        .created = if (ok and r.tx.to == null) r.target else 0,
        .steps = r.steps,
        .detail = r.detail,
    };
}

/// keccak256(rlp([sender, nonce]))[12..]. The nonce arrives as little-endian words.
pub fn createAddress(sender: Address, words: [8]u32) Address {
    const nonce = @as(u64, words[1]) << 32 | words[0];
    var payload: [30]u8 = undefined;
    payload[0] = 0x94;
    std.mem.writeInt(u160, payload[1..21], sender, .big);
    var len: usize = 22;
    if (nonce == 0) {
        payload[21] = 0x80;
    } else if (nonce < 0x80) {
        payload[21] = @intCast(nonce);
    } else {
        const bytes = (71 - @as(usize, @clz(nonce))) / 8;
        payload[21] = @intCast(0x80 + bytes);
        for (0..bytes) |i| payload[22 + i] = @truncate(nonce >> @intCast(8 * (bytes - 1 - i)));
        len = 22 + bytes;
    }
    var message: [31]u8 = undefined;
    message[0] = @intCast(0xc0 + len);
    @memcpy(message[1..][0..len], payload[0..len]);
    return @truncate(script.keccak(message[0 .. len + 1]));
}

/// EIP-1014 address: `addr` creates, `key` is the salt, `value` the init code hash.
pub fn create2Address(op: script.Op) Address {
    var message: [85]u8 = undefined;
    message[0] = 0xff;
    std.mem.writeInt(u160, message[1..21], script.toInt(op.addr), .big);
    std.mem.writeInt(u256, message[21..53], op.key.int(), .big);
    std.mem.writeInt(u256, message[53..85], op.value.int(), .big);
    return @truncate(script.keccak(&message));
}
