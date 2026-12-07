//! One Guillotine EVM with its own in-memory state, used by one worker thread
//! for one test contract. `Engine(true)` runs hot code on the Tier 2 native JIT;
//! `Engine(false)` stays on the interpreter tiers.
const std = @import("std");
const evm = @import("evm");
const cheatcodes = @import("cheatcodes.zig");

pub const Address = evm.Primitives.Address;

/// Gas of every top-level call: the EIP-7825 transaction gas cap (2^24).
pub const call_gas: u64 = 16_777_216;

/// Foundry's default `msg.sender` and deployer of test contracts.
pub const default_sender = Address.fromU256(0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38);

/// Number of funded accounts that invariant campaigns send calls from.
pub const max_senders = 16;

pub fn senderAddress(index: usize) Address {
    return Address.fromU256(0xA11CE000 + @as(u256, index));
}

pub const Outcome = enum {
    /// The call returned and no failure flag is set.
    pass,
    /// `vm.assume(false)`: discard the input.
    reject,
    /// The call reverted, halted, or ds-test's failure flag was set.
    fail,
    /// The call reached a cheatcode this tool does not implement.
    unsupported,
};

pub const Exec = struct {
    outcome: Outcome,
    success: bool,
    gas_used: u64,
    /// Failure reason or unsupported selector. Valid until the engine's next call.
    reason: []const u8 = "",
};

pub fn Engine(comptime jit: bool) type {
    return struct {
        const Self = @This();

        pub const Vm = evm.Evm(.{
            .enable_jit = jit,
            .block_gas_limit = call_gas,
            .track_state_dump = false,
        });

        allocator: std.mem.Allocator,
        // Heap allocated: the EVM keeps pointers to the database and cheatcode state.
        database: *evm.Database,
        vm: *Vm,
        cheats: *cheatcodes.State,
        reason_buffer: [512]u8 = undefined,

        pub fn init(allocator: std.mem.Allocator) !Self {
            const database = try allocator.create(evm.Database);
            errdefer allocator.destroy(database);
            database.* = evm.Database.init(allocator);
            errdefer database.deinit();
            const empty = evm.Account{
                .balance = std.math.maxInt(u128),
                .nonce = 1,
                .code_hash = @as([32]u8, @splat(0)),
                .storage_root = @as([32]u8, @splat(0)),
            };
            try database.set_account(default_sender.bytes, empty);
            for (0..max_senders) |index| try database.set_account(senderAddress(index).bytes, empty);
            // Solidity checks `extcodesize` before a call, so the cheatcode
            // address needs code. `forge` installs the same single STOP byte.
            var cheat_account = empty;
            cheat_account.balance = 0;
            cheat_account.code_hash = try database.set_code(&.{0x00});
            try database.set_account(cheatcodes.address.bytes, cheat_account);

            const cheats = try allocator.create(cheatcodes.State);
            errdefer allocator.destroy(cheats);
            cheats.* = .{};
            const vm = try allocator.create(Vm);
            errdefer allocator.destroy(vm);
            var block = evm.BlockInfo.init();
            block.gas_limit = call_gas;
            block.number = 1;
            block.timestamp = 1;
            try vm.initInPlace(allocator, database, block, .{
                .gas_limit = call_gas,
                .coinbase = block.coinbase,
                .chain_id = block.chain_id,
            }, 0, default_sender);
            vm.setStatefulPrecompileDispatcher(cheats.dispatcher());
            return .{ .allocator = allocator, .database = database, .vm = vm, .cheats = cheats };
        }

        pub fn deinit(self: *Self) void {
            self.vm.deinit();
            self.allocator.destroy(self.vm);
            self.allocator.destroy(self.cheats);
            self.database.deinit();
            self.allocator.destroy(self.database);
        }

        /// Deploy `creation` from the default sender and return the new address.
        pub fn deploy(self: *Self, creation: []const u8) !Address {
            self.cheats.reset();
            var result = self.vm.call(.{ .create = .{
                .caller = default_sender,
                .value = 0,
                .init_code = creation,
                .gas = call_gas,
            } });
            defer result.deinit(self.allocator);
            if (!result.success) return error.DeploymentFailed;
            return result.created_address orelse error.DeploymentFailed;
        }

        /// Run a call and keep its state changes (a reverted call keeps none).
        pub fn transact(self: *Self, from: Address, to: Address, input: []const u8) Exec {
            self.cheats.reset();
            var result = self.vm.call(.{ .call = .{
                .caller = from,
                .to = to,
                .value = 0,
                .input = input,
                .gas = call_gas,
            } });
            defer result.deinit(self.allocator);
            return self.classify(&result);
        }

        /// Run a call and discard its state changes.
        pub fn probe(self: *Self, from: Address, to: Address, input: []const u8) Exec {
            self.cheats.reset();
            var result = self.vm.simulate(.{ .call = .{
                .caller = from,
                .to = to,
                .value = 0,
                .input = input,
                .gas = call_gas,
            } });
            defer result.deinit(self.allocator);
            return self.classify(&result);
        }

        fn classify(self: *Self, result: *const Vm.CallResult) Exec {
            var exec = Exec{
                .outcome = .pass,
                .success = result.success,
                .gas_used = call_gas -| result.gas_left,
            };
            if (self.cheats.unsupported) |sel| {
                exec.outcome = .unsupported;
                exec.reason = std.fmt.bufPrint(
                    &self.reason_buffer,
                    "unsupported cheatcode 0x{x:0>8}",
                    .{std.mem.readInt(u32, &sel, .big)},
                ) catch "unsupported cheatcode";
                return exec;
            }
            if (self.cheats.assume_rejected) {
                exec.outcome = .reject;
                return exec;
            }
            if (result.success and !self.cheats.failed) return exec;
            exec.outcome = .fail;
            exec.reason = self.failureReason(result);
            return exec;
        }

        fn failureReason(self: *Self, result: *const Vm.CallResult) []const u8 {
            if (result.success) return "ds-test failure flag set";
            if (!result.reverted) {
                return std.fmt.bufPrint(&self.reason_buffer, "execution halted: {s}", .{
                    @tagName(result.halt_reason),
                }) catch "execution halted";
            }
            // The output is freed when the call returns, so copy the reason out.
            var scratch: [64]u8 = undefined;
            const text = cheatcodes.revertReason(result.output, &scratch);
            const len = @min(text.len, self.reason_buffer.len);
            @memcpy(self.reason_buffer[0..len], text[0..len]);
            return self.reason_buffer[0..len];
        }

        /// Open a state checkpoint. `rollback` discards every later `transact`.
        pub fn checkpoint(self: *Self) !usize {
            const depth = self.database.snapshot_depth();
            _ = try self.database.create_snapshot();
            return depth;
        }

        pub fn rollback(self: *Self, depth: usize) void {
            self.database.revert_to_depth(depth);
        }

        pub fn nonce(self: *Self, account: Address) !u64 {
            return self.database.get_nonce(account.bytes);
        }

        pub fn code(self: *Self, account: Address) ![]const u8 {
            return self.database.get_code_by_address(account.bytes);
        }

        /// Frames that ran as native code. Always 0 for `Engine(false)`.
        pub fn nativeFrames(self: *const Self) u64 {
            if (@hasField(Vm, "jit_bridge") and @TypeOf(self.vm.jit_bridge) != void) {
                return self.vm.jit_bridge.stats.native_frames;
            }
            return 0;
        }
    };
}
