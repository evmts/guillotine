//! One-thread executor on Guillotine: every transaction goes through `tx_runner.executeTx`. It judges the GPU
//! and is the one-core baseline of the benchmark.

const std = @import("std");
const evm = @import("evm");
const api = @import("api.zig");
const config = @import("config.zig");
const convert = @import("convert.zig");
const state = @import("state.zig");

const Allocator = std.mem.Allocator;
const tx_runner = evm.tx_runner;

pub fn Serial(comptime fork: api.Fork, comptime jit: bool) type {
    return struct {
        const Self = @This();
        const Vm = evm.Evm(config.serial(fork, jit));
        const gpa = std.heap.smp_allocator;

        db: *evm.Database,
        vm: *Vm,
        flags: u32,
        /// Owns what the last call returned.
        results: std.heap.ArenaAllocator,

        pub fn create(settings: *const api.Config) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            const db = try state.create(gpa, &.{});
            errdefer state.destroy(gpa, db);
            const vm = try gpa.create(Vm);
            errdefer gpa.destroy(vm);
            const info = evm.BlockInfo.init();
            try vm.initInPlace(gpa, db, info, convert.blockContext(&info), 0, convert.zero_address);
            errdefer vm.deinit();
            try config.configureNative(Vm, vm);
            self.* = .{ .db = db, .vm = vm, .flags = settings.flags, .results = .init(gpa) };
            return self;
        }

        pub fn destroy(self: *Self) void {
            self.vm.deinit();
            gpa.destroy(self.vm);
            state.destroy(gpa, self.db);
            self.results.deinit();
            gpa.destroy(self);
        }

        pub fn load(self: *Self, accounts: []const api.Account) !void {
            const db = try state.create(gpa, accounts);
            const previous = self.db;
            self.vm.resetForTx();
            self.vm.database = db;
            self.db = db;
            state.destroy(gpa, previous);
        }

        pub fn dump(self: *Self) ![]const api.Account {
            _ = self.results.reset(.retain_capacity);
            return state.dump(self.results.allocator(), self.db);
        }

        pub fn execute(self: *Self, batch: *const api.Batch, out: *api.Outcome) !void {
            _ = self.results.reset(.retain_capacity);
            const arena = self.results.allocator();
            const items = try convert.items(arena, batch);
            const endings = try arena.alloc(convert.Ending, items.len);
            self.vm.block_info = try convert.blockInfo(arena, &batch.block);
            self.vm.context = convert.blockContext(&self.vm.block_info);
            var clock = config.Clock.start();
            for (items, endings) |*item, *ending| ending.* = try self.run(arena, item, &clock);
            const ns = clock.stop();
            out.* = .{
                .receipts = (try convert.receipts(arena, endings)).ptr,
                .stats = .{
                    .ns = ns,
                    .gas = convert.totalGas(endings),
                    .threads = 1,
                    .executions = items.len,
                    .native_frames = config.nativeFrames(Vm, self.vm),
                },
            };
            // The hashes of the block live in the result arena.
            self.vm.block_info.block_hashes = &.{};
        }

        fn run(self: *Self, arena: Allocator, item: *const convert.Item, clock: *config.Clock) !convert.Ending {
            if (!item.supported) return .{ .status = .unsupported_tx };
            const result = tx_runner.executeTxWithOptions(Vm, arena, self.vm, item.tx, .{
                .clone_output = self.flags & api.flag_outputs != 0,
                .clone_logs = self.flags & api.flag_logs != 0,
            }) catch |err| {
                const status = convert.rejection(err) orelse return self.vm.host_failure orelse err;
                return .{ .status = status };
            };
            var ending = convert.Ending{
                .status = .success,
                .gas_used = result.gas_used,
                .gas_refund = result.refund,
                .output = result.output,
                .logs = result.logs,
                .created = if (result.created_address) |address| address.bytes else null,
            };
            if (!result.success) {
                // Only REVERT gives gas back.
                ending.status = if (result.gas_used < item.tx.gas_limit) .revert else .halt;
                if (ending.status == .halt and self.flags & api.flag_reasons != 0) {
                    clock.pause();
                    defer clock.proceed();
                    ending.status = try self.reason(item.tx, result);
                }
            }
            return ending;
        }

        /// How the message of a failed transaction ended. `executeTx` does not tell, and a revert without gas
        /// and data looks like a halt, so the message runs again on the state it saw. The transaction failed
        /// and used its whole limit: its effects are the nonce, the full charge and the tip. Taking the tip
        /// back gives the state the message started from.
        fn reason(self: *Self, tx: convert.Transaction, result: tx_runner.TxResult) !api.Status {
            const vm = self.vm;
            const depth = self.db.snapshot_depth();
            _ = try self.db.create_snapshot();
            defer self.db.revert_to_depth(depth);
            const coinbase = vm.block_info.coinbase;
            const tip = result.effective_gas_price - vm.block_info.base_fee;
            if (tip > 0) {
                var account = (try self.db.get_account(coinbase.bytes)) orelse return error.ReplayMismatch;
                account.balance -= @as(u256, result.gas_used) * tip;
                try self.db.set_account(coinbase.bytes, account);
            }
            vm.resetForTx();
            defer vm.resetForTx();
            const eips = Vm.eips_config;
            try vm.warmPrecompiles();
            try eips.pre_warm_transaction_addresses(&vm.access_list, tx.from, tx.to, coinbase);
            for (tx.access_list) |entry| {
                try vm.access_list.pre_warm_addresses(&.{entry.address});
                for (entry.storage_keys) |key| _ = try vm.access_list.access_storage_slot(entry.address, key);
            }
            const gas = tx.gas_limit - tx_runner.computeGasSchedule(eips, tx).intrinsic;
            const replay = if (tx.to) |to| call: {
                try vm.warmDelegatedTarget(to);
                break :call vm.runInnerWithRoots(.{ .call = .{
                    .caller = tx.from,
                    .to = to,
                    .value = tx.value,
                    .input = tx.input,
                    .gas = gas,
                } });
            } else create: {
                vm.tx_sender_nonce_incremented = true;
                break :create vm.runInnerWithRoots(.{ .create = .{
                    .caller = tx.from,
                    .value = tx.value,
                    .init_code = tx.input,
                    .gas = gas,
                } });
            };
            if (vm.host_failure) |err| return err;
            if (replay.success) return error.ReplayMismatch;
            return convert.failure(replay);
        }
    };
}
