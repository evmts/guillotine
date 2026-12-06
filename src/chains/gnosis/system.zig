//! ABI payloads used by the Gnosis reward and deposit contracts.
const std = @import("std");
const Address = @import("voltaire").Address;

pub const Withdrawal = struct { address: Address, amount_gwei: u64 };
pub const MAX_WITHDRAWALS = 8;
pub const WithdrawalBuffer = [164 + 64 * MAX_WITHDRAWALS]u8;

fn writeWord(data: []u8, offset: usize, value: u256) void {
    std.mem.writeInt(u256, data[offset..][0..32], value, .big);
}

pub fn withdrawalPayload(buffer: *WithdrawalBuffer, list: []const Withdrawal) ![]const u8 {
    if (list.len > MAX_WITHDRAWALS) return error.TooManyWithdrawals;
    buffer[0..4].* = .{ 0x79, 0xd0, 0xc0, 0xbc };
    const args = buffer[4..];
    const addresses = 128 + 32 * list.len;
    writeWord(args, 0, 4);
    writeWord(args, 32, 96);
    writeWord(args, 64, addresses);
    writeWord(args, 96, list.len);
    writeWord(args, addresses, list.len);
    for (list, 0..) |w, i| {
        writeWord(args, 128 + 32 * i, w.amount_gwei);
        writeWord(args, addresses + 32 + 32 * i, std.mem.readInt(u160, &w.address.bytes, .big));
    }
    return buffer[0 .. 164 + 64 * list.len];
}

pub fn rewardPayload(beneficiary: Address) [196]u8 {
    var data: [196]u8 = @splat(0);
    data[0..4].* = .{ 0xf9, 0x1c, 0x28, 0x98 };
    writeWord(&data, 4, 64);
    writeWord(&data, 36, 128);
    writeWord(&data, 68, 1);
    @memcpy(data[112..132], &beneficiary.bytes);
    writeWord(&data, 132, 1);
    return data;
}

fn words(output: []const u8, head: usize) ![]const u8 {
    const offset = std.math.cast(
        usize,
        std.mem.readInt(u256, output[head..][0..32], .big),
    ) orelse return error.InvalidRewardOutput;
    if (offset < 64 or offset % 32 != 0 or offset > output.len - 32) return error.InvalidRewardOutput;
    const count = std.mem.readInt(u256, output[offset..][0..32], .big);
    const tail = output[offset + 32 ..];
    if (count > tail.len / 32) return error.InvalidRewardOutput;
    return tail[0 .. @as(usize, @intCast(count)) * 32];
}

/// The caller encloses the reward call and these balance writes in the same snapshot.
pub fn creditRewards(db: anytype, output: []const u8) !void {
    if (output.len < 64) return error.InvalidRewardOutput;
    const recipients = try words(output, 0);
    const amounts = try words(output, 32);
    if (recipients.len != amounts.len) return error.InvalidRewardOutput;
    var offset: usize = 0;
    while (offset < amounts.len) : (offset += 32) {
        if (!std.mem.allEqual(u8, recipients[offset..][0..12], 0)) return error.InvalidRewardOutput;
        const address = recipients[offset + 12 ..][0..20].*;
        const amount = std.mem.readInt(u256, amounts[offset..][0..32], .big);
        if (amount == 0) continue;
        var account = (try db.get_account(address)) orelse @import("evm").Account.zero();
        account.balance = std.math.add(u256, account.balance, amount) catch return error.BalanceOverflow;
        try db.set_account(address, account);
    }
}
