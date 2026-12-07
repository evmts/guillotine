//! Owned post-state snapshots. Execution stays in Evm; this module only reads touched state.
const std = @import("std");
const primitives = @import("voltaire");

/// Dependencies are supplied by Evm to keep this module independent of parent imports.
pub fn Support(comptime Evm: type, comptime Account: type, comptime eips: type) type {
    return struct {
        /// State dump structure for post-state validation
        pub const StateDump = struct {
            accounts: std.StringHashMap(AccountState),

            pub const AccountState = struct {
                balance: u256,
                nonce: u64,
                code: []const u8,
                storage: std.AutoHashMap(u256, u256),
            };

            pub fn deinit(self: *StateDump, allocator: std.mem.Allocator) void {
                var it = self.accounts.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    allocator.free(entry.value_ptr.code);
                    entry.value_ptr.storage.deinit();
                }
                self.accounts.deinit();
            }
        };

        pub fn dumpState(self: *Evm, allocator: std.mem.Allocator) !StateDump {
            if (comptime !Evm.state_dump_enabled) return error.StateDumpDisabled;
            var state_dump = StateDump{
                .accounts = std.StringHashMap(StateDump.AccountState).init(allocator),
            };
            errdefer state_dump.deinit(allocator);

            var addr_it = self.touched_addresses.keyIterator();
            while (addr_it.next()) |addr| try dumpAccount(self, allocator, &state_dump, addr.*);
            return state_dump;
        }

        /// Add `addr` to `state_dump` unless it does not exist or is empty. An
        /// EIP-7702 delegated EOA is stored without a code hash, so its code, the
        /// 23-byte designator `0xef0100 || delegate`, is rebuilt here. Every
        /// allocation is released if a later one fails.
        fn dumpAccount(
            self: *Evm,
            allocator: std.mem.Allocator,
            state_dump: *StateDump,
            addr: primitives.Address,
        ) !void {
            const account = (try self.database.get_account(addr.bytes)) orelse return;
            const has_stored_code = Account.is_code_hash_present(account.code_hash);
            const delegate = if (has_stored_code) null else account.delegated_address;
            if (account.balance == 0 and account.nonce == 0 and !has_stored_code and delegate == null) return;

            const addr_hex = "0x".* ++ std.fmt.bytesToHex(addr.bytes, .lower);
            const addr_str = try allocator.dupe(u8, &addr_hex);
            errdefer allocator.free(addr_str);

            const designator = eips.DELEGATION_PREFIX ++ (delegate orelse primitives.ZERO_ADDRESS).bytes;
            const stored_code: []const u8 = if (delegate != null)
                &designator
            else if (has_stored_code)
                try self.database.get_code(account.code_hash)
            else
                &.{};
            const code = try allocator.dupe(u8, stored_code);
            errdefer allocator.free(code);

            var storage = std.AutoHashMap(u256, u256).init(allocator);
            errdefer storage.deinit();
            if (self.touched_storage.get(addr)) |slots| {
                for (slots.keys()) |slot| {
                    const value = try self.database.get_storage(addr.bytes, slot);
                    if (value != 0) try storage.put(slot, value);
                }
            }

            try state_dump.accounts.put(addr_str, .{
                .balance = account.balance,
                .nonce = account.nonce,
                .code = code,
                .storage = storage,
            });
        }
    };
}
