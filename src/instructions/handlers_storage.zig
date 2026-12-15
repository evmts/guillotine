//! Persistent and transient storage opcode handlers (SLOAD, SSTORE, TLOAD, TSTORE).
const std = @import("std");
const FrameConfig = @import("../frame/frame_config.zig").FrameConfig;
const log = @import("../log.zig");
const GasConstants = @import("voltaire").GasConstants;
const Address = @import("voltaire").Address.Address;
const Opcode = @import("../opcodes/opcode_data.zig").Opcode;
const OPCODE_INFO = @import("../opcodes/opcode_data.zig").OPCODE_INFO;
const fork_gas = @import("../frame/fork_gas.zig");
const slot_hash = @import("../storage/slot_hash.zig");
const slot_key = @import("../storage/slot_key.zig");
const verified_ops = @import("../core/verified_ops.zig");
const handler_abi = @import("../preprocessor/handler_abi.zig");
const memory_mod = @import("../memory/memory.zig");

/// Storage operation handlers for the EVM stack frame.
/// These are generic structs that return static handlers for a given FrameType.
pub fn Handlers(FrameType: type) type {
    return struct {
        pub const Error = FrameType.Error;
        pub const Dispatch = FrameType.Dispatch;
        pub const WordType = FrameType.WordType;
        const dispatch_next = @import("dispatch_next.zig");
        const N = handler_abi.Native(FrameType);
        const sload_general_handler = handler_abi.wrap(FrameType, sload_general);
        const sstore_general_handler = handler_abi.wrap(FrameType, sstore_general);
        /// Total gas of a cold storage slot access on this frame's EVM (EIP-2929: 2100).
        /// Test doubles without an access list use the Ethereum price.
        const cold_sload_cost: u64 = if (@hasDecl(FrameType.Evm, "AccessList"))
            FrameType.Evm.AccessList.COLD_SLOAD_COST
        else
            GasConstants.ColdSloadCost;

        /// True when the frame's EVM and database take a precomputed slot hash, so
        /// one opcode hashes `(address, slot)` once for the access list, the
        /// journal and the slot store. Other hosts (test doubles, custom databases)
        /// use the plain interface.
        const hashed = @hasDecl(FrameType.Evm, "access_storage_slot_hashed") and
            @hasDecl(FrameType.Evm, "get_original_storage_hashed") and
            @hasDecl(FrameType.Evm, "record_storage_change_hashed") and
            @hasDecl(FrameType.config.DatabaseType, "read_storage_hashed") and
            @hasDecl(FrameType.config.DatabaseType, "set_storage_hashed");
        /// True when a hashed read can fail (`SpeculativeDb`).
        const read_can_fail = hashed and slot_hash.readCanFail(FrameType.config.DatabaseType);

        /// Native `preserve_none` SLOAD (0x54) for hashed storage databases.
        /// Hot warm-slot hits perform zero calls and zero stack spills; cache
        /// misses tail-call the outlined `sload_miss` handler.
        pub fn sload(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            if (comptime hashed) {
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                N.before(self, .SLOAD, cursor, s, gas);
                if (comptime has_fast_slot_update and @hasField(FrameType.config.DatabaseType, "storage_epoch")) {
                    const evm = self.getEvm();
                    if (evm.warm_slots) |ws| {
                        const database = self.getDatabase();
                        if (evm.warm_slots_db_ptr == @intFromPtr(database)) {
                            const slot = s.peek_unsafe();
                            const contract_addr = self.contract_address;
                            const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
                            if (entry.journal_ver == evm.journal.version and
                                entry.access_ver == evm.access_list.version and
                                entry.db_epoch == database.storage_epoch and entry.slotU256() == slot and
                                slot_key.bytesEqual(20, &entry.address, &contract_addr.bytes))
                            {
                                @branchHint(.likely);
                                s.set_top_unsafe(if (entry.slotPtr()) |ptr| ptr.* else 0);
                                return N.next(self, .SLOAD, cursor, s, gas);
                            }
                        }
                    }
                    return @call(
                        handler_abi.tail_mod,
                        N.outlined(sload_miss),
                        .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                    );
                }
                const slot = s.peek_unsafe();
                const contract_addr = self.contract_address;
                const evm = self.getEvm();
                const database = self.getDatabase();
                const hash = slot_hash.hash(contract_addr.bytes, slot);
                const access_cost = evm.access_storage_slot_hashed(contract_addr, slot, hash) catch {
                    @branchHint(.cold);
                    return N.exit(self, .SLOAD, s, gas, .allocation_error);
                };
                const surcharge: u64 = if (comptime fork_gas.hasAccessLists(FrameType.config.hardfork))
                    access_cost -| OPCODE_INFO[@backingInt(Opcode.SLOAD)].gas_cost
                else
                    0;
                const gas_after = if (comptime FrameType.gas_checks_disabled)
                    gas
                else if (surcharge == 0)
                    gas
                else
                    verified_ops.chargeGasChecked(FrameType.GasType, gas, surcharge) orelse {
                        @branchHint(.cold);
                        return N.exit(self, .SLOAD, s, gas, .out_of_gas);
                    };
                const loaded = database.read_storage_hashed(contract_addr.bytes, slot, hash);
                s.set_top_unsafe(if (comptime read_can_fail) loaded catch {
                    @branchHint(.cold);
                    return N.exit(self, .SLOAD, s, gas_after, .allocation_error);
                } else loaded);
                return N.next(self, .SLOAD, cursor, s, gas_after);
            }
            return @call(
                handler_abi.tail_mod,
                N.outlined(sload_general_handler),
                .{ self, cursor, sp, gas, t0, t1, t2, t3 },
            );
        }

        fn sload_miss(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const slot = s.peek_unsafe();
            const contract_addr = self.contract_address;
            const evm = self.getEvm();
            const database = self.getDatabase();
            const hash = slot_hash.hash(contract_addr.bytes, slot);
            const ws = evm.getWarmSlotsFor(@intFromPtr(database)) catch {
                @branchHint(.cold);
                return N.exit(self, .SLOAD, s, gas, .allocation_error);
            };
            const access_cost = evm.access_storage_slot_hashed(contract_addr, slot, hash) catch {
                @branchHint(.cold);
                return N.exit(self, .SLOAD, s, gas, .allocation_error);
            };
            const surcharge: u64 = if (comptime fork_gas.hasAccessLists(FrameType.config.hardfork))
                access_cost -| OPCODE_INFO[@backingInt(Opcode.SLOAD)].gas_cost
            else
                0;
            const gas_after = if (comptime FrameType.gas_checks_disabled)
                gas
            else if (surcharge == 0)
                gas
            else
                verified_ops.chargeGasChecked(FrameType.GasType, gas, surcharge) orelse {
                    @branchHint(.cold);
                    return N.exit(self, .SLOAD, s, gas, .out_of_gas);
                };
            const read_entry = database.read_storage_entry_hashed(contract_addr.bytes, slot, hash);
            if (read_entry.slot_ptr != null or read_entry.value == 0) {
                const known_original = (surcharge > 0) or !evm.journal.original_storage_dirty;
                const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
                entry.* = FrameType.Evm.WarmSlotEntry.make(
                    slot,
                    if (known_original) read_entry.value else 0,
                    evm.journal.version,
                    evm.access_list.version,
                    database.storage_epoch,
                    0,
                    read_entry.slot_ptr,
                    contract_addr.bytes,
                    known_original,
                    false,
                    read_entry.writable,
                );
            }
            s.set_top_unsafe(read_entry.value);
            return N.next(self, .SLOAD, cursor, s, gas_after);
        }

        const has_fast_slot_update = @hasDecl(FrameType.config.DatabaseType, "read_storage_entry_hashed") and
            @hasDecl(FrameType.config.DatabaseType, "try_update_slot_fast");

        /// Native `preserve_none` SSTORE (0x55) for Istanbul+ hashed storage databases.
        /// Hot warm-slot in-place updates (and no-op writes) perform zero calls and zero
        /// stack spills; cold/first-write/zero-transition paths tail-call `sstore_miss`.
        pub fn sstore(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const hardfork = comptime FrameType.config.hardfork;
            if (comptime hashed and fork_gas.sstoreHasSentry(hardfork)) {
                if (comptime !FrameType.gas_checks_disabled) {
                    if (gas <= @as(FrameType.GasType, @intCast(fork_gas.sstore_sentry_gas))) {
                        @branchHint(.cold);
                        return @call(
                            handler_abi.tail_mod,
                            N.outlined(sstore_general_handler),
                            .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                        );
                    }
                }
                var s = N.StackView.init(sp, t0, t1, t2, t3);
                N.before(self, .SSTORE, cursor, s, gas);
                if (comptime has_fast_slot_update and @hasField(FrameType.config.DatabaseType, "storage_epoch")) {
                    const evm = self.getEvm();
                    if (evm.warm_slots) |ws| {
                        const database = self.getDatabase();
                        if (evm.warm_slots_db_ptr == @intFromPtr(database)) {
                            const slot = s.peek_unsafe();
                            const value = s.sp[1];
                            const contract_addr = self.contract_address;
                            const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
                            if (entry.has_original and
                                entry.journal_ver == evm.journal.version and
                                entry.access_ver == evm.access_list.version and
                                entry.db_epoch == database.storage_epoch and entry.slotU256() == slot and
                                slot_key.bytesEqual(20, &entry.address, &contract_addr.bytes) and !evm.is_static_context())
                            {
                                const slot_ptr = entry.slotPtr();
                                const current_value: u256 = if (slot_ptr) |p| p.* else 0;
                                const can_inplace = (value == current_value) or
                                    (entry.writable and entry.original_recorded and slot_ptr != null and
                                        entry.undo_snapshot_ver == database.snapshot_epoch and
                                        (current_value == 0) == (value == 0));
                                if (can_inplace) {
                                    @branchHint(.likely);
                                    s.drop_unsafe(2);
                                    const cost = fork_gas.sstoreCostFor(hardfork, .{
                                        .original = entry.originalU256(),
                                        .current = current_value,
                                        .new = value,
                                        .is_cold = false,
                                    });
                                    const gas_after = if (comptime FrameType.gas_checks_disabled)
                                        gas
                                    else
                                        verified_ops.chargeGasChecked(FrameType.GasType, gas, cost.gas) orelse {
                                            @branchHint(.cold);
                                            return N.exit(self, .SSTORE, s, gas, .out_of_gas);
                                        };
                                    if (value != current_value) {
                                        slot_ptr.?.* = value;
                                    }
                                    if (cost.refund > 0) {
                                        evm.gas_refund_counter += @intCast(cost.refund);
                                    } else if (cost.refund < 0) {
                                        const taken_back: u64 = @intCast(-cost.refund);
                                        if (taken_back > evm.gas_refund_counter) {
                                            @branchHint(.cold);
                                            return N.exit(self, .SSTORE, s, gas_after, .gas_overflow);
                                        }
                                        evm.gas_refund_counter -= taken_back;
                                    }
                                    return N.next(self, .SSTORE, cursor, s, gas_after);
                                }
                            }
                        }
                    }
                    return @call(
                        handler_abi.tail_mod,
                        N.outlined(sstore_miss),
                        .{ self, cursor, sp, gas, t0, t1, t2, t3 },
                    );
                }
                return @call(handler_abi.tail_mod, N.outlined(sstore_miss), .{ self, cursor, sp, gas, t0, t1, t2, t3 });
            }
            return @call(
                handler_abi.tail_mod,
                N.outlined(sstore_general_handler),
                .{ self, cursor, sp, gas, t0, t1, t2, t3 },
            );
        }

        fn sstore_miss(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            const hardfork = comptime FrameType.config.hardfork;
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            const slot = s.pop_unsafe();
            const value = s.pop_unsafe();
            const contract_addr = self.contract_address;
            const evm = self.getEvm();
            const database = self.getDatabase();
            const hash = slot_hash.hash(contract_addr.bytes, slot);
            if (comptime has_fast_slot_update and @hasField(FrameType.config.DatabaseType, "storage_epoch")) {
                const ws = evm.getWarmSlotsFor(@intFromPtr(database)) catch {
                    @branchHint(.cold);
                    return N.exit(self, .SSTORE, s, gas, .allocation_error);
                };
                const jv = evm.journal.version;
                const av = evm.access_list.version;
                const de = database.storage_epoch;
                const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
                if (entry.has_original and
                    entry.journal_ver == jv and entry.access_ver == av and
                    entry.db_epoch == de and entry.slotU256() == slot and
                    slot_key.bytesEqual(20, &entry.address, &contract_addr.bytes) and !evm.is_static_context())
                {
                    const current_value: u256 = if (entry.slotPtr()) |p| p.* else 0;
                    const cost = fork_gas.sstoreCostFor(hardfork, .{
                        .original = entry.originalU256(),
                        .current = current_value,
                        .new = value,
                        .is_cold = false,
                    });
                    var gas_after = if (comptime FrameType.gas_checks_disabled)
                        gas
                    else
                        verified_ops.chargeGasChecked(FrameType.GasType, gas, cost.gas) orelse {
                            @branchHint(.cold);
                            return N.exit(self, .SSTORE, s, gas, .out_of_gas);
                        };
                    if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                        if (cost.state_gas > 0 and !evm.chargeStateGasSigned(FrameType.GasType, cost.state_gas, &gas_after)) {
                            @branchHint(.cold);
                            return N.exit(self, .SSTORE, s, gas, .out_of_gas);
                        }
                    }
                    if (value != current_value) {
                        if (!entry.original_recorded) {
                            evm.record_storage_change_hashed(contract_addr, slot, hash, entry.originalU256()) catch {
                                @branchHint(.cold);
                                return N.exit(self, .SSTORE, s, gas_after, .allocation_error);
                            };
                            entry.original_recorded = true;
                        }
                        const snap_ep = database.snapshot_epoch;
                        if (entry.writable) {
                            if (entry.slotPtr()) |slot_ptr| {
                                const fast_ok = if (entry.undo_snapshot_ver == snap_ep and (current_value == 0) == (value == 0)) blk: {
                                    @branchHint(.likely);
                                    slot_ptr.* = value;
                                    break :blk true;
                                } else blk: {
                                    const ok = database.try_update_slot_fast(contract_addr.bytes, slot, slot_ptr, current_value, value);
                                    if (ok) entry.undo_snapshot_ver = snap_ep;
                                    break :blk ok;
                                };
                                if (fast_ok) {
                                    @branchHint(.likely);
                                    if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                                        if (cost.state_gas_refund > 0) evm.refundStateGasSigned(FrameType.GasType, cost.state_gas_refund, &gas_after);
                                    }
                                    if (cost.refund > 0) {
                                        evm.add_gas_refund(@intCast(cost.refund));
                                    } else if (cost.refund < 0) {
                                        const taken_back: u64 = @intCast(-cost.refund);
                                        if (taken_back > evm.gas_refund_counter) {
                                            @branchHint(.cold);
                                            return N.exit(self, .SSTORE, s, gas_after, .gas_overflow);
                                        }
                                        evm.gas_refund_counter -= taken_back;
                                    }
                                    return N.next(self, .SSTORE, cursor, s, gas_after);
                                }
                            }
                        }
                        const new_ptr = database.set_storage_hashed_ptr(contract_addr.bytes, slot, hash, value) catch |err| {
                            @branchHint(.cold);
                            return N.exit(self, .SSTORE, s, gas_after, if (err == error.WriteProtection) .write_protection else .allocation_error);
                        };
                        entry.db_epoch = database.storage_epoch;
                        entry.undo_snapshot_ver = snap_ep;
                        entry.setSlotPtr(new_ptr);
                        entry.writable = true;
                    }
                    if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                        if (cost.state_gas_refund > 0) evm.refundStateGasSigned(FrameType.GasType, cost.state_gas_refund, &gas_after);
                    }
                    if (cost.refund > 0) {
                        evm.add_gas_refund(@intCast(cost.refund));
                    } else if (cost.refund < 0) {
                        const taken_back: u64 = @intCast(-cost.refund);
                        if (taken_back > evm.gas_refund_counter) {
                            @branchHint(.cold);
                            return N.exit(self, .SSTORE, s, gas_after, .gas_overflow);
                        }
                        evm.gas_refund_counter -= taken_back;
                    }
                    return N.next(self, .SSTORE, cursor, s, gas_after);
                }
            }
            const read_entry = if (comptime has_fast_slot_update)
                database.read_storage_entry_hashed(contract_addr.bytes, slot, hash)
            else if (comptime read_can_fail)
                .{
                    .value = database.read_storage_hashed(contract_addr.bytes, slot, hash) catch {
                        @branchHint(.cold);
                        return N.exit(self, .SSTORE, s, gas, .allocation_error);
                    },
                    .slot_ptr = @as(?*u256, null),
                    .writable = false,
                }
            else
                .{ .value = database.read_storage_hashed(contract_addr.bytes, slot, hash), .slot_ptr = @as(?*u256, null), .writable = false };
            const current_value = read_entry.value;
            const access_cost = evm.access_storage_slot_hashed(contract_addr, slot, hash) catch {
                @branchHint(.cold);
                return N.exit(self, .SSTORE, s, gas, .allocation_error);
            };
            const is_cold = access_cost == cold_sload_cost;
            const original_opt = evm.get_original_storage_hashed(contract_addr, slot, hash);
            const original_value: WordType = original_opt orelse current_value;
            const cost = fork_gas.sstoreCostFor(hardfork, .{
                .original = original_value,
                .current = current_value,
                .new = value,
                .is_cold = is_cold,
                .cold_cost = cold_sload_cost,
            });
            var gas_after = if (comptime FrameType.gas_checks_disabled)
                gas
            else
                verified_ops.chargeGasChecked(FrameType.GasType, gas, cost.gas) orelse {
                    @branchHint(.cold);
                    return N.exit(self, .SSTORE, s, gas, .out_of_gas);
                };
            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                if (cost.state_gas > 0 and !evm.chargeStateGasSigned(FrameType.GasType, cost.state_gas, &gas_after)) {
                    @branchHint(.cold);
                    return N.exit(self, .SSTORE, s, gas, .out_of_gas);
                }
            }
            if (evm.is_static_context()) {
                @branchHint(.cold);
                return N.exit(self, .SSTORE, s, gas_after, .write_protection);
            }
            if (original_opt == null) {
                evm.record_storage_change_hashed(contract_addr, slot, hash, original_value) catch {
                    @branchHint(.cold);
                    return N.exit(self, .SSTORE, s, gas_after, .allocation_error);
                };
            }
            var final_slot_ptr: ?*u256 = read_entry.slot_ptr;
            var final_writable: bool = read_entry.writable;
            if (value != current_value) {
                const updated_fast = if (comptime has_fast_slot_update) blk: {
                    if (read_entry.writable) {
                        if (read_entry.slot_ptr) |slot_ptr| {
                            break :blk database.try_update_slot_fast(contract_addr.bytes, slot, slot_ptr, current_value, value);
                        }
                    }
                    break :blk false;
                } else false;
                if (!updated_fast) {
                    if (comptime has_fast_slot_update and @hasDecl(FrameType.config.DatabaseType, "set_storage_hashed_ptr")) {
                        final_slot_ptr = (if (read_entry.slot_ptr == null and comptime @hasDecl(FrameType.config.DatabaseType, "set_absent_storage_hashed_ptr"))
                            database.set_absent_storage_hashed_ptr(contract_addr.bytes, slot, hash, value)
                        else
                            database.set_storage_hashed_ptr(contract_addr.bytes, slot, hash, value)) catch |err| {
                            @branchHint(.cold);
                            return N.exit(self, .SSTORE, s, gas_after, if (err == error.WriteProtection) .write_protection else .allocation_error);
                        };
                        final_writable = true;
                    } else {
                        database.set_storage_hashed(contract_addr.bytes, slot, hash, value) catch |err| {
                            @branchHint(.cold);
                            return N.exit(self, .SSTORE, s, gas_after, if (err == error.WriteProtection) .write_protection else .allocation_error);
                        };
                        final_slot_ptr = null;
                        final_writable = false;
                    }
                }
            }
            if (comptime has_fast_slot_update and @hasField(FrameType.config.DatabaseType, "storage_epoch")) {
                if (final_slot_ptr != null or value == 0) {
                    const ws = evm.getWarmSlotsFor(@intFromPtr(database)) catch {
                        @branchHint(.cold);
                        return N.exit(self, .SSTORE, s, gas_after, .allocation_error);
                    };
                    const entry = &ws[FrameType.Evm.warmSlotIndex(contract_addr.bytes, slot)];
                    entry.* = FrameType.Evm.WarmSlotEntry.make(
                        slot,
                        original_value,
                        evm.journal.version,
                        evm.access_list.version,
                        database.storage_epoch,
                        if (value != current_value) database.snapshot_epoch else 0,
                        final_slot_ptr,
                        contract_addr.bytes,
                        true,
                        true,
                        final_writable,
                    );
                }
            }
            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                if (cost.state_gas_refund > 0) evm.refundStateGasSigned(FrameType.GasType, cost.state_gas_refund, &gas_after);
            }
            if (cost.refund > 0) {
                evm.add_gas_refund(@intCast(cost.refund));
            } else if (cost.refund < 0) {
                const taken_back: u64 = @intCast(-cost.refund);
                if (taken_back > evm.gas_refund_counter) {
                    @branchHint(.cold);
                    return N.exit(self, .SSTORE, s, gas_after, .gas_overflow);
                }
                evm.gas_refund_counter -= taken_back;
            }
            return N.next(self, .SSTORE, cursor, s, gas_after);
        }

        inline fn evmcSloadHost(self: *FrameType, contract_addr: Address, slot: WordType) Error!WordType {
            const database = self.getDatabase();
            const EvmcAddr = FrameType.config.DatabaseType.EvmcTypes.EvmcAddress;
            const c_addr = EvmcAddr{ .bytes = contract_addr.bytes };
            var c_key: FrameType.config.DatabaseType.EvmcTypes.EvmcBytes32 = undefined;
            memory_mod.storeWordBigEndian(&c_key.bytes, slot);
            if (comptime fork_gas.hasAccessLists(FrameType.config.hardfork)) {
                const is_cold = database.evmc_access_storage_bytes32(&c_addr, &c_key).?;
                const surcharge: u64 = if (is_cold)
                    cold_sload_cost -| OPCODE_INFO[@backingInt(Opcode.SLOAD)].gas_cost
                else
                    0;
                if (surcharge != 0 and !self.chargeDynamicGas(surcharge)) {
                    self.afterComplete(.SLOAD);
                    return Error.OutOfGas;
                }
            }
            return database.evmc_get_storage_bytes32(&c_addr, &c_key, slot).?;
        }

        inline fn evmcSstoreHost(
            self: *FrameType,
            contract_addr: Address,
            slot: WordType,
            value: WordType,
        ) Error!void {
            const hardfork = comptime FrameType.config.hardfork;
            const database = self.getDatabase();
            const EvmcAddr = FrameType.config.DatabaseType.EvmcTypes.EvmcAddress;
            const c_addr = EvmcAddr{ .bytes = contract_addr.bytes };
            var c_key: FrameType.config.DatabaseType.EvmcTypes.EvmcBytes32 = undefined;
            memory_mod.storeWordBigEndian(&c_key.bytes, slot);
            const is_cold: bool = if (comptime fork_gas.hasAccessLists(hardfork))
                database.evmc_access_storage_bytes32(&c_addr, &c_key) orelse false
            else
                false;
            if (is_cold and !self.chargeDynamicGas(cold_sload_cost)) {
                self.afterComplete(.SSTORE);
                return Error.OutOfGas;
            }
            const status = (database.evmc_set_storage_bytes32(&c_addr, &c_key, slot, value) catch {
                self.afterComplete(.SSTORE);
                return Error.AllocationError;
            }).?;
            const cost = fork_gas.sstoreCostForEvmcStatus(hardfork, status, false) orelse {
                self.afterComplete(.SSTORE);
                return Error.AllocationError;
            };
            if (!self.chargeDynamicGas(cost.gas)) {
                self.afterComplete(.SSTORE);
                return Error.OutOfGas;
            }
            database.evmc_add_refund(cost.refund);
        }

        /// SLOAD opcode (0x54) - Load from storage.
        /// Loads value from storage slot and pushes it onto the stack.
        pub fn sload_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.SLOAD, cursor);
            self.validateOpcodeHandler(.SLOAD, cursor);
            // SLOAD loads a value from storage
            const slot = self.stack.peek_unsafe();

            // Use the currently executing contract's address
            const contract_addr = self.contract_address;

            // Access storage slot and get gas cost (cold vs warm)
            const evm = self.getEvm();
            const database = self.getDatabase();
            if (comptime @hasDecl(FrameType.config.DatabaseType, "evmc_access_storage_bytes32")) {
                if (database.hasHost()) {
                    const value = try evmcSloadHost(self, contract_addr, slot);
                    self.stack.set_top_unsafe(value);
                    return dispatch_next.nextInstruction(FrameType, self, cursor, .SLOAD);
                }
            }
            const hash: u64 = if (comptime hashed) slot_hash.hash(contract_addr.bytes, slot) else 0;

            // Charge gas for storage access
            // Use negative gas pattern for single-branch out-of-gas detection
            // SLOAD's flat price (the warm cost from Berlin on) is static gas, charged with
            // the basic block. Only the EIP-2929 cold surcharge (2100 - 100) is charged
            // here, and only on forks that have access lists.
            const surcharge: u64 = if (comptime fork_gas.hasAccessLists(FrameType.config.hardfork)) blk: {
                if (comptime @hasDecl(FrameType.config.DatabaseType, "evmc_access_storage")) {
                    if (database.evmc_access_storage(contract_addr.bytes, slot)) |is_cold| {
                        break :blk if (is_cold)
                            cold_sload_cost -| OPCODE_INFO[@backingInt(Opcode.SLOAD)].gas_cost
                        else
                            0;
                    }
                }
                const access_result = if (comptime hashed)
                    evm.access_storage_slot_hashed(contract_addr, slot, hash)
                else
                    evm.access_storage_slot(contract_addr, slot);
                const access_cost = access_result catch |err| switch (err) {
                    else => {
                        self.afterComplete(.SLOAD);
                        return Error.AllocationError;
                    },
                };
                break :blk access_cost -| OPCODE_INFO[@backingInt(Opcode.SLOAD)].gas_cost;
            } else 0;
            if (!self.chargeDynamicGas(surcharge)) {
                self.afterComplete(.SLOAD);
                return Error.OutOfGas;
            }

            // Load value from storage through direct database pointer for better cache locality
            const value = if (comptime hashed and !read_can_fail)
                database.read_storage_hashed(contract_addr.bytes, slot, hash)
            else if (comptime hashed)
                database.read_storage_hashed(contract_addr.bytes, slot, hash) catch {
                    self.afterComplete(.SLOAD);
                    return Error.AllocationError;
                }
            else
                database.get_storage(contract_addr.bytes, slot) catch |err| switch (err) {
                    else => {
                        self.afterComplete(.SLOAD);
                        return Error.AllocationError;
                    },
                };
            self.stack.set_top_unsafe(value);

            return dispatch_next.nextInstruction(FrameType, self, cursor, .SLOAD);
        }

        /// SSTORE opcode (0x55) - Store to storage.
        /// Stores value to storage slot. Subject to gas refunds and write protection checks.
        /// EIP-214: Static calls use database that throws WriteProtection errors
        pub fn sstore_general(self: *FrameType, cursor: [*]const Dispatch.Item) Error![*]const FrameType.Dispatch.Item {
            self.beforeInstruction(.SSTORE, cursor);
            // SSTORE stores a value to storage

            // EIP-214: WriteProtection is handled by database interface for static calls

            // SSTORE expects stack: [..., key, value] where key is at top
            // The bytecode PUSH1 0x42, PUSH1 0x00, SSTORE means:
            // - First push 0x42 (goes to stack position 0)
            // - Then push 0x00 (goes to stack position 1, becoming the top)
            // - SSTORE pops key first (0x00), then value (0x42)
            self.validateOpcodeHandler(.SSTORE, cursor);
            const slot = self.stack.pop_unsafe(); // Pop key/slot first (top of stack)
            const value = self.stack.pop_unsafe(); // Pop value second

            const hardfork = comptime FrameType.config.hardfork;

            // Get EVM instance for access list and journaling
            const evm = self.getEvm();
            // EIP-214: static write violation takes precedence over gas sentry and slot warming.
            if (evm.is_static_context()) {
                self.afterComplete(.SSTORE);
                return Error.WriteProtection;
            }

            // EIP-2200 (Istanbul+): SSTORE must fail with OutOfGas when remaining gas <= the
            // sentry stipend (2300). Checked after popping operands and static-mode check,
            // before warming the slot or computing dynamic cost (execution-specs storage.py).
            // Earlier forks have no sentry. SSTORE ends its basic block and has no static
            // gas, so `gas_remaining` here is exactly the gas left before this SSTORE.
            if (comptime fork_gas.sstoreHasSentry(hardfork) and !FrameType.gas_checks_disabled) {
                if (self.gas_remaining <= @as(FrameType.GasType, @intCast(fork_gas.sstore_sentry_gas))) {
                    self.afterComplete(.SSTORE);
                    return Error.OutOfGas;
                }
            }

            // Use the currently executing contract's address
            const contract_addr = self.contract_address;

            // Get database directly for storage operations (better cache locality)
            const database = self.getDatabase();

            // EVMC v12 host path: delegate SSTORE live to `host.set_storage` so the host
            // computes authoritative `evmc_storage_status` from its own original/current
            // slot state (required for nested EVMC messages and reused hosts).
            if (comptime @hasDecl(FrameType.config.DatabaseType, "evmc_set_storage_bytes32")) {
                if (database.hasHost()) {
                    try evmcSstoreHost(self, contract_addr, slot, value);
                    return dispatch_next.nextInstruction(FrameType, self, cursor, .SSTORE);
                }
            }

            // One hash of `(address, slot)` serves the slot store, the access list and
            // the journal below.
            const hash: u64 = if (comptime hashed) slot_hash.hash(contract_addr.bytes, slot) else 0;

            // Get current value for gas calculation (through direct database pointer)
            const current_value = if (comptime hashed and !read_can_fail)
                database.read_storage_hashed(contract_addr.bytes, slot, hash)
            else if (comptime hashed)
                database.read_storage_hashed(contract_addr.bytes, slot, hash) catch {
                    self.afterComplete(.SSTORE);
                    return Error.AllocationError;
                }
            else
                database.get_storage(contract_addr.bytes, slot) catch |err| switch (err) {
                    else => {
                        self.afterComplete(.SSTORE);
                        return Error.AllocationError;
                    },
                };

            // Access storage slot once to both warm it and get cost. `Evm.access_storage_slot`
            // records a failed allocation as a host failure; warming the slot through the
            // access list directly would let it pass as an ordinary frame halt.
            const access_result = if (comptime hashed)
                evm.access_storage_slot_hashed(contract_addr, slot, hash)
            else
                evm.access_storage_slot(contract_addr, slot);
            const access_cost = access_result catch |err| switch (err) {
                else => {
                    self.afterComplete(.SSTORE);
                    return Error.AllocationError;
                },
            };
            const is_cold = access_cost == cold_sload_cost;

            // Determine original value at start of transaction (for EIP-2200 logic)
            const original_opt = if (comptime hashed)
                evm.get_original_storage_hashed(contract_addr, slot, hash)
            else
                evm.get_original_storage(contract_addr, slot);
            const original_value: WordType = original_opt orelse current_value;

            // SSTORE gas and refund for this fork (includes the EIP-2929 cold surcharge).
            const cost = fork_gas.sstoreCostFor(hardfork, .{
                .original = original_value,
                .current = current_value,
                .new = value,
                .is_cold = is_cold,
                .cold_cost = cold_sload_cost,
            });

            log.debug(
                "SSTORE metering: slot={}, original={}, current={}, new={}, is_cold={}, gas={}, refund={}",
                .{ slot, original_value, current_value, value, is_cold, cost.gas, cost.refund },
            );

            if (!self.chargeDynamicGas(cost.gas)) {
                self.afterComplete(.SSTORE);
                return Error.OutOfGas;
            }
            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                if (cost.state_gas > 0 and !evm.chargeStateGasSigned(FrameType.GasType, cost.state_gas, &self.gas_remaining)) {
                    self.afterComplete(.SSTORE);
                    return Error.OutOfGas;
                }
            }

            // EIP-214: a state write in a static context is an exceptional halt. The
            // database does not know the call context, so the check lives here.
            if (evm.is_static_context()) {
                self.afterComplete(.SSTORE);
                return Error.WriteProtection;
            }

            // Record original value for journal on first write in this transaction
            if (original_opt == null) {
                const recorded = if (comptime hashed)
                    evm.record_storage_change_hashed(contract_addr, slot, hash, original_value)
                else
                    evm.record_storage_change(contract_addr, slot, original_value);
                recorded catch |err| switch (err) {
                    else => {
                        self.afterComplete(.SSTORE);
                        return Error.AllocationError;
                    },
                };
            }

            // Store the value through direct database pointer (better cache locality).
            // Skip no-op writes on Database/SpeculativeDb to stay consistent with warm_slots
            // and avoid inserting spurious zero entries into SlotStore.
            const skip_noop = comptime hashed or @hasDecl(FrameType.config.DatabaseType, "baseStorage");
            if (!skip_noop or value != current_value) {
                const stored = if (comptime hashed)
                    database.set_storage_hashed(contract_addr.bytes, slot, hash, value)
                else
                    database.set_storage(contract_addr.bytes, slot, value);
                stored catch |err| switch (err) {
                    error.WriteProtection => {
                        self.afterComplete(.SSTORE);
                        return Error.WriteProtection;
                    },
                    else => {
                        self.afterComplete(.SSTORE);
                        return Error.AllocationError;
                    },
                };
            }

            // Refund counter update. A negative value takes back a refund granted earlier
            // in this transaction for the same slot, so the counter already holds it.
            if (comptime hardfork.isAtLeast(.AMSTERDAM)) {
                if (cost.state_gas_refund > 0) evm.refundStateGasSigned(FrameType.GasType, cost.state_gas_refund, &self.gas_remaining);
            }
            if (cost.refund > 0) {
                evm.add_gas_refund(@intCast(cost.refund));
            } else if (cost.refund < 0) {
                const taken_back: u64 = @intCast(-cost.refund);
                if (taken_back > evm.gas_refund_counter) {
                    self.afterComplete(.SSTORE);
                    return Error.GasOverflow;
                }
                evm.gas_refund_counter -= taken_back;
            }

            return dispatch_next.nextInstruction(FrameType, self, cursor, .SSTORE);
        }

        /// TLOAD opcode (0x5c) - Load from transient storage (EIP-1153).
        /// Native preserve_none handler avoiding handler_abi.wrap spill/reload.
        pub fn tload(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .TLOAD, cursor, s, gas);
            const database = self.getDatabase();
            const value = database.get_transient_storage(self.contract_address.bytes, s.tos) catch {
                @branchHint(.cold);
                return N.exit(self, .TLOAD, s, gas, .allocation_error);
            };
            s.tos = value;
            return N.next(self, .TLOAD, cursor, s, gas);
        }

        /// TSTORE opcode (0x5d) - Store to transient storage (EIP-1153).
        /// Native preserve_none handler avoiding handler_abi.wrap spill/reload.
        pub fn tstore(
            self: *FrameType,
            cursor: [*]const Dispatch.Item,
            sp: [*]WordType,
            gas: FrameType.GasType,
            t0: u64,
            t1: u64,
            t2: u64,
            t3: u64,
        ) callconv(handler_abi.handler_cc) handler_abi.ExitCode {
            var s = N.StackView.init(sp, t0, t1, t2, t3);
            N.before(self, .TSTORE, cursor, s, gas);
            const slot = s.tos;
            const value = s.sp[1];
            if (self.getEvm().is_static_context()) {
                @branchHint(.cold);
                s.sp += 2;
                s.tos = s.sp[0];
                return N.exit(self, .TSTORE, s, gas, .write_protection);
            }
            const database = self.getDatabase();
            database.set_transient_storage(self.contract_address.bytes, slot, value) catch |err| {
                @branchHint(.cold);
                s.sp += 2;
                s.tos = s.sp[0];
                return N.exit(
                    self,
                    .TSTORE,
                    s,
                    gas,
                    if (err == error.WriteProtection) .write_protection else .allocation_error,
                );
            };
            s.sp += 2;
            s.tos = s.sp[0];
            return N.next(self, .TSTORE, cursor, s, gas);
        }
    };
}

// ====== TESTS ======

const testing = std.testing;
const primitives = @import("voltaire");
const TestEvm = @import("../evm.zig").Evm(.{ .enable_fusion = false });
const test_address_utils = @import("address_utils.zig");

fn testAddress(tag: u8) primitives.Address {
    return .{ .bytes = [_]u8{tag} ++ @as([19]u8, @splat(0)) };
}

const test_caller = testAddress(0x10);
const test_contract = testAddress(0x20);
const test_other = testAddress(0x30);
const test_gas: u64 = 1_000_000;
const max_u256 = std.math.maxInt(u256);

/// Test-only bytecode builder. Pushes use the narrowest PUSHn (every PUSHn costs 3 gas).
const TestProgram = struct {
    code: [4096]u8 = undefined,
    len: usize = 0,

    fn byte(self: *TestProgram, value: u8) !void {
        if (self.len == self.code.len) return error.ProgramTooLong;
        self.code[self.len] = value;
        self.len += 1;
    }

    fn op(self: *TestProgram, opcode: Opcode) !void {
        try self.byte(@backingInt(opcode));
    }

    fn push(self: *TestProgram, value: u256) !void {
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, value, .big);
        var first: usize = 0;
        while (first < 31 and bytes[first] == 0) first += 1;
        try self.byte(@backingInt(Opcode.PUSH1) + @as(u8, @intCast(31 - first)));
        for (bytes[first..]) |b| try self.byte(b);
    }

    fn pushAddress(self: *TestProgram, address: primitives.Address) !void {
        try self.push(test_address_utils.toWord(u256, address));
    }

    /// SSTORE or TSTORE of `value` at `slot` (the slot is the top operand).
    fn store(self: *TestProgram, opcode: Opcode, slot: u256, value: u256) !void {
        try self.push(value);
        try self.push(slot);
        try self.op(opcode);
    }

    /// SLOAD or TLOAD of `slot`; leaves the loaded word on the stack.
    fn load(self: *TestProgram, opcode: Opcode, slot: u256) !void {
        try self.push(slot);
        try self.op(opcode);
    }

    /// Ends a measurement started with `GAS`: leaves (gas at start - gas now) on the stack.
    /// The value includes 2 gas for this closing `GAS`.
    fn endMeasure(self: *TestProgram) !void {
        try self.op(.GAS);
        try self.op(.SWAP1);
        try self.op(.SUB);
    }

    /// Calls this contract itself with one byte of calldata; the callee code starts at the
    /// `JUMPDEST` placed by `branchTarget`. The output lands in memory [0, 32).
    fn callSelf(self: *TestProgram, opcode: Opcode) !void {
        try self.push(32);
        try self.push(0);
        try self.push(1);
        try self.push(0);
        if (opcode == .CALL) try self.push(0);
        try self.pushAddress(test_contract);
        try self.op(.GAS);
        try self.op(opcode);
    }

    /// `CALLDATASIZE PUSH2 target JUMPI`: jumps when there is calldata. Returns the index
    /// of the PUSH2 immediate that `branchTarget` fills in.
    fn branchOnCalldata(self: *TestProgram) !usize {
        try self.op(.CALLDATASIZE);
        try self.op(.PUSH2);
        const at = self.len;
        try self.byte(0);
        try self.byte(0);
        try self.op(.JUMPI);
        return at;
    }

    fn branchTarget(self: *TestProgram, at: usize) !void {
        self.code[at] = @intCast(self.len >> 8);
        self.code[at + 1] = @intCast(self.len & 0xff);
        try self.op(.JUMPDEST);
    }

    /// Appends code that returns the top `count` stack items, the top item first.
    fn returnTop(self: *TestProgram, count: u8) !void {
        for (0..count) |index| {
            try self.push(index * 32);
            try self.op(.MSTORE);
        }
        try self.push(@as(u256, count) * 32);
        try self.push(0);
        try self.op(.RETURN);
    }

    fn slice(self: *const TestProgram) []const u8 {
        return self.code[0..self.len];
    }
};

const Outcome = struct {
    result: TestEvm.CallResult,
    /// Gas charged to the transaction, including the 21000 intrinsic gas.
    gas_used: u64,

    /// The `index`-th returned word; word 0 is the item that was on top of the stack.
    fn word(self: *const Outcome, index: usize) !u256 {
        if ((index + 1) * 32 > self.result.output.len) return error.WordNotReturned;
        return std.mem.readInt(u256, self.result.output[index * 32 ..][0..32], .big);
    }

    /// An exceptional halt: neither success nor REVERT, and all gas consumed.
    fn halted(self: *const Outcome) bool {
        return !self.result.success and !self.result.reverted and self.result.gas_left == 0;
    }

    fn deinit(self: *Outcome) void {
        self.result.deinit(testing.allocator);
    }
};

/// Test-only state: a database with deployed contracts, and transactions run against it.
const TestWorld = struct {
    db: TestEvm.Db,

    fn init() TestWorld {
        return .{ .db = TestEvm.Db.init(testing.allocator) };
    }

    fn deinit(self: *TestWorld) void {
        self.db.deinit();
    }

    fn deploy(self: *TestWorld, address: primitives.Address, code: []const u8) !void {
        const code_hash = try self.db.set_code(code);
        try self.db.set_account(address.bytes, .{
            .balance = 0,
            .nonce = 1,
            .code_hash = code_hash,
            .storage_root = @as([32]u8, @splat(0)),
        });
    }

    fn storage(self: *TestWorld, address: primitives.Address, slot: u256) !u256 {
        return self.db.get_storage(address.bytes, slot);
    }

    /// Runs one transaction from `test_caller` to `to` with empty calldata.
    fn run(self: *TestWorld, to: primitives.Address, gas: u64) !Outcome {
        var evm = try TestEvm.init(testing.allocator, &self.db, .{
            .number = 1,
            .timestamp = 1000,
            .difficulty = 0,
            .gas_limit = 30_000_000,
            .coinbase = primitives.ZERO_ADDRESS,
            .base_fee = 0,
            .prev_randao = @as([32]u8, @splat(0)),
        }, .{
            .gas_limit = gas,
            .coinbase = primitives.ZERO_ADDRESS,
            .chain_id = 1,
            .allow_gas_price_below_base_fee = true,
        }, 0, test_caller);
        defer evm.deinit();
        const result = evm.call(.{ .call = .{
            .caller = test_caller,
            .to = to,
            .value = 0,
            .input = &.{},
            .gas = gas,
        } });
        return .{ .result = result, .gas_used = gas - result.gas_left };
    }

    /// Deploys `program` at `test_contract` and runs it with `test_gas`.
    fn runProgram(self: *TestWorld, program: *const TestProgram) !Outcome {
        try self.deploy(test_contract, program.slice());
        return self.run(test_contract, test_gas);
    }
};

/// Runs `inner` as the target of a STATICCALL from an outer contract and returns the
/// STATICCALL success flag. `inner` runs at `test_other`.
fn staticCallFlag(world: *TestWorld, inner: *const TestProgram) !u256 {
    try world.deploy(test_other, inner.slice());
    var outer = TestProgram{};
    try outer.push(0);
    try outer.push(0);
    try outer.push(0);
    try outer.push(0);
    try outer.pushAddress(test_other);
    try outer.op(.GAS);
    try outer.op(.STATICCALL);
    try outer.returnTop(1);
    var outcome = try world.runProgram(&outer);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    return outcome.word(0);
}

/// Deploys `program` and expects its transaction to halt exceptionally.
fn expectHalt(program: *const TestProgram) !void {
    var world = TestWorld.init();
    defer world.deinit();
    var outcome = try world.runProgram(program);
    defer outcome.deinit();
    try testing.expect(outcome.halted());
}

test "SLOAD opcode - load from empty slot" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.load(.SLOAD, 0);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0), try outcome.word(0));
}

test "SLOAD opcode - load existing value" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.load(.SLOAD, 42);
    try program.returnTop(1);
    try world.deploy(test_contract, program.slice());
    try world.db.set_storage(test_contract.bytes, 42, 0xDEADBEEF);
    var outcome = try world.run(test_contract, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0xDEADBEEF), try outcome.word(0));
}

test "SSTORE opcode - basic store" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.SSTORE, 100, 0x1234);
    try program.load(.SLOAD, 100);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0x1234), try outcome.word(0));
    try testing.expectEqual(@as(u256, 0x1234), try world.storage(test_contract, 100));
}

test "SSTORE opcode - write protection in static call" {
    var world = TestWorld.init();
    defer world.deinit();
    var inner = TestProgram{};
    try inner.store(.SSTORE, 0, 42);
    try inner.op(.STOP);
    try testing.expectEqual(@as(u256, 0), try staticCallFlag(&world, &inner));
    try testing.expectEqual(@as(u256, 0), try world.storage(test_other, 0));
}

test "TLOAD opcode - transient storage load" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.TSTORE, 5, 0xABCD);
    try program.load(.TLOAD, 5);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0xABCD), try outcome.word(0));
}

test "TSTORE opcode - transient storage store" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.TSTORE, 10, 0x5678);
    try program.load(.TLOAD, 10);
    try program.load(.SLOAD, 10);
    try program.returnTop(2);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0), try outcome.word(0));
    try testing.expectEqual(@as(u256, 0x5678), try outcome.word(1));
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 10));
    // EIP-1153: transient storage is discarded when the transaction ends.
    try testing.expectEqual(@as(u256, 0), try world.db.get_transient_storage(test_contract.bytes, 10));
}

test "TSTORE opcode - write protection in static call" {
    var world = TestWorld.init();
    defer world.deinit();
    var inner = TestProgram{};
    try inner.store(.TSTORE, 0, 42);
    try inner.op(.STOP);
    try testing.expectEqual(@as(u256, 0), try staticCallFlag(&world, &inner));
}

test "storage operations - gas consumption" {
    // Each op is measured against a program that pushes the same operands and pops them.
    var baseline = TestProgram{};
    try baseline.push(42);
    try baseline.push(1000);
    try baseline.op(.POP);
    try baseline.op(.POP);
    try baseline.op(.STOP);

    var gas_baseline: u64 = 0;
    {
        var world = TestWorld.init();
        defer world.deinit();
        var outcome = try world.runProgram(&baseline);
        defer outcome.deinit();
        try testing.expect(outcome.result.success);
        gas_baseline = outcome.gas_used;
    }
    for ([_]Opcode{ .SSTORE, .TSTORE }) |opcode| {
        var program = TestProgram{};
        try program.store(opcode, 1000, 42);
        try program.op(.STOP);
        var world = TestWorld.init();
        defer world.deinit();
        var outcome = try world.runProgram(&program);
        defer outcome.deinit();
        try testing.expect(outcome.result.success);
        // SSTORE of a new non-zero value into a cold slot: 20000 + 2100 (EIP-2929). TSTORE: 100.
        const expected: u64 = if (opcode == .SSTORE) 22100 else GasConstants.TStoreGas;
        try testing.expectEqual(expected, outcome.gas_used - gas_baseline + 4);
    }
}

test "SLOAD/SSTORE - multiple operations" {
    var world = TestWorld.init();
    defer world.deinit();
    const slots = [_]u256{ 0, 1, 100 };
    const values = [_]u256{ 111, 222, 333 };
    var program = TestProgram{};
    for (slots, values) |slot, value| try program.store(.SSTORE, slot, value);
    var index = slots.len;
    while (index > 0) : (index -= 1) try program.load(.SLOAD, slots[index - 1]);
    try program.returnTop(slots.len);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    for (slots, values, 0..) |slot, value, word_index| {
        try testing.expectEqual(value, try outcome.word(word_index));
        try testing.expectEqual(value, try world.storage(test_contract, slot));
    }
}

test "SLOAD opcode - boundary values" {
    var world = TestWorld.init();
    defer world.deinit();
    const slots = [_]u256{
        0,
        1,
        255,
        256,
        0xFFFFFFFF,
        max_u256,
        0xDEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEF,
    };
    var program = TestProgram{};
    var index = slots.len;
    while (index > 0) : (index -= 1) try program.load(.SLOAD, slots[index - 1]);
    try program.returnTop(slots.len);
    try world.deploy(test_contract, program.slice());
    for (slots, 0..) |slot, i| try world.db.set_storage(test_contract.bytes, slot, i + 1000);
    var outcome = try world.run(test_contract, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    for (0..slots.len) |i| try testing.expectEqual(@as(u256, i + 1000), try outcome.word(i));
}

test "SLOAD opcode - access tracking" {
    // EIP-2929: the first SLOAD of a slot is cold (2100), a repeated one is warm (100).
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.op(.GAS);
    try program.load(.SLOAD, 42);
    try program.op(.POP);
    try program.endMeasure();
    try program.op(.GAS);
    try program.load(.SLOAD, 42);
    try program.op(.POP);
    try program.endMeasure();
    try program.returnTop(2);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // Each measurement adds PUSH (3), POP (2) and the closing GAS (2).
    try testing.expectEqual(@as(u256, 100 + 7), try outcome.word(0));
    try testing.expectEqual(@as(u256, 2100 + 7), try outcome.word(1));
}

test "SSTORE opcode - overwrite patterns" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.SSTORE, 100, 0xAAAA);
    try program.load(.SLOAD, 100);
    try program.store(.SSTORE, 100, 0xBBBB);
    try program.load(.SLOAD, 100);
    try program.store(.SSTORE, 100, 0);
    try program.load(.SLOAD, 100);
    try program.returnTop(3);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0), try outcome.word(0));
    try testing.expectEqual(@as(u256, 0xBBBB), try outcome.word(1));
    try testing.expectEqual(@as(u256, 0xAAAA), try outcome.word(2));
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 100));
}

test "SSTORE opcode - gas edge cases" {
    // EIP-2200/EIP-2929 costs, slots originally zero, one transaction.
    const Case = struct { slot: u256, value: u256, cost: u256 };
    const cases = [_]Case{
        .{ .slot = 1, .value = 100, .cost = 22100 }, // new slot: cold 2100 + set 20000
        .{ .slot = 1, .value = 200, .cost = 100 }, // dirty slot: warm read
        .{ .slot = 1, .value = 0, .cost = 100 }, // dirty slot cleared: warm read
        .{ .slot = 2, .value = 300, .cost = 22100 }, // new slot
        .{ .slot = 2, .value = 300, .cost = 100 }, // no-op: warm read
    };
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    for (cases) |case| {
        try program.op(.GAS);
        try program.store(.SSTORE, case.slot, case.value);
        try program.endMeasure();
    }
    try program.returnTop(cases.len);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    for (cases, 0..) |case, i| {
        // Each measurement adds two pushes (6) and the closing GAS (2).
        try testing.expectEqual(case.cost + 8, try outcome.word(cases.len - 1 - i));
    }
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 1));
    try testing.expectEqual(@as(u256, 300), try world.storage(test_contract, 2));
}

test "SSTORE opcode - clearing an originally non-zero slot refunds 4800" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.SSTORE, 1, 0);
    try program.op(.STOP);
    try world.deploy(test_contract, program.slice());
    try world.db.set_storage(test_contract.bytes, 1, 5);
    var outcome = try world.run(test_contract, test_gas);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // 21000 + 6 + 5000 (cold reset) = 26006 before the refund; 4800 is below 26006 / 5.
    try testing.expectEqual(@as(u64, 26006 - 4800), outcome.gas_used);
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 1));
}

test "SSTORE opcode - refund is capped at one fifth of the gas used" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.SSTORE, 1, 1);
    try program.store(.SSTORE, 1, 0);
    try program.op(.STOP);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // 21000 + 6 + 22100 + 6 + 100 = 43212 before the refund. The refund counter holds
    // 19900 (slot restored to its original zero); EIP-3529 caps it at 43212 / 5 = 8642.
    try testing.expectEqual(@as(u64, 43212 - 8642), outcome.gas_used);
}

test "SSTORE opcode - out of gas" {
    // Two pushes cost 6. EIP-2200 refuses SSTORE when 2300 gas or less is left, even when
    // the store itself (0 -> 0 into a cold slot: 2200) would fit.
    const Case = struct { execution_gas: u64, succeeds: bool };
    const cases = [_]Case{
        .{ .execution_gas = 6 + 1, .succeeds = false },
        .{ .execution_gas = 6 + 2300, .succeeds = false },
        .{ .execution_gas = 6 + 2301, .succeeds = true },
    };
    var program = TestProgram{};
    try program.store(.SSTORE, 0, 0);
    try program.op(.STOP);
    for (cases) |case| {
        var world = TestWorld.init();
        defer world.deinit();
        try world.deploy(test_contract, program.slice());
        var outcome = try world.run(test_contract, 21000 + case.execution_gas);
        defer outcome.deinit();
        if (case.succeeds) {
            try testing.expect(outcome.result.success);
            try testing.expectEqual(@as(u64, 21000 + 6 + 2200), outcome.gas_used);
        } else {
            try testing.expect(outcome.halted());
        }
    }
}

test "TLOAD opcode - empty transient storage" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.load(.TLOAD, 999);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0), try outcome.word(0));
}

test "TSTORE opcode - transient storage patterns" {
    const Pattern = struct { slot: u256, value: u256 };
    const patterns = [_]Pattern{
        .{ .slot = 0, .value = 0 },
        .{ .slot = 1, .value = max_u256 },
        .{ .slot = 100, .value = 0xDEADBEEF },
        .{ .slot = std.math.maxInt(u128), .value = 12345 },
        .{ .slot = max_u256, .value = 1 },
    };
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    for (patterns) |p| try program.store(.TSTORE, p.slot, p.value);
    var index = patterns.len;
    while (index > 0) : (index -= 1) try program.load(.TLOAD, patterns[index - 1].slot);
    try program.returnTop(patterns.len);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    for (patterns, 0..) |p, i| try testing.expectEqual(p.value, try outcome.word(i));
}

test "TSTORE opcode - fixed gas cost" {
    const Case = struct { slot: u256, value: u256 };
    const cases = [_]Case{
        .{ .slot = 0, .value = 0 },
        .{ .slot = 0, .value = 1 }, // overwrite
        .{ .slot = 1000, .value = 999 }, // new slot
        .{ .slot = 1000, .value = 0 }, // clear
        .{ .slot = 1000, .value = 0 }, // no-op
    };
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    for (cases) |case| {
        try program.op(.GAS);
        try program.store(.TSTORE, case.slot, case.value);
        try program.endMeasure();
    }
    try program.returnTop(cases.len);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // Each measurement adds two pushes (6) and the closing GAS (2).
    for (0..cases.len) |i| {
        try testing.expectEqual(@as(u256, GasConstants.TStoreGas + 8), try outcome.word(i));
    }
}

test "storage operations - different addresses" {
    var world = TestWorld.init();
    defer world.deinit();
    var second = TestProgram{};
    try second.store(.SSTORE, 42, 222);
    try second.load(.SLOAD, 42);
    try second.returnTop(1);
    try world.deploy(test_other, second.slice());

    var first = TestProgram{};
    try first.store(.SSTORE, 42, 111);
    try first.push(32);
    try first.push(0);
    try first.push(0);
    try first.push(0);
    try first.push(0);
    try first.pushAddress(test_other);
    try first.op(.GAS);
    try first.op(.CALL);
    try first.push(0);
    try first.op(.MLOAD);
    try first.load(.SLOAD, 42);
    try first.returnTop(3);
    var outcome = try world.runProgram(&first);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 111), try outcome.word(0));
    try testing.expectEqual(@as(u256, 222), try outcome.word(1));
    try testing.expectEqual(@as(u256, 1), try outcome.word(2));
    try testing.expectEqual(@as(u256, 111), try world.storage(test_contract, 42));
    try testing.expectEqual(@as(u256, 222), try world.storage(test_other, 42));
}

test "storage operations - stack underflow" {
    // SLOAD and TLOAD need one item, SSTORE and TSTORE two.
    for ([_]Opcode{ .SLOAD, .TLOAD }) |opcode| {
        var program = TestProgram{};
        try program.op(opcode);
        try expectHalt(&program);
    }
    for ([_]Opcode{ .SSTORE, .TSTORE }) |opcode| {
        var empty = TestProgram{};
        try empty.op(opcode);
        try expectHalt(&empty);
        var one = TestProgram{};
        try one.push(42);
        try one.op(opcode);
        try expectHalt(&one);
    }
}

test "transient vs persistent storage" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.SSTORE, 100, 111);
    try program.store(.TSTORE, 100, 222);
    try program.load(.TLOAD, 100);
    try program.load(.SLOAD, 100);
    try program.returnTop(2);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 111), try outcome.word(0));
    try testing.expectEqual(@as(u256, 222), try outcome.word(1));
}

test "storage operations - max values" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.SSTORE, max_u256, max_u256);
    try program.store(.TSTORE, max_u256, max_u256 - 1);
    try program.load(.TLOAD, max_u256);
    try program.load(.SLOAD, max_u256);
    try program.returnTop(2);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(max_u256, try outcome.word(0));
    try testing.expectEqual(max_u256 - 1, try outcome.word(1));
    try testing.expectEqual(max_u256, try world.storage(test_contract, max_u256));
}

test "EIP-1153 - TSTORE then TLOAD in same transaction" {
    // The value written by the outer frame is visible to a nested call into the same contract.
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    const inner = try program.branchOnCalldata();
    try program.store(.TSTORE, 42, 0xDEADBEEF);
    try program.callSelf(.CALL);
    try program.push(0);
    try program.op(.MLOAD);
    try program.returnTop(2);
    try program.branchTarget(inner);
    try program.load(.TLOAD, 42);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0xDEADBEEF), try outcome.word(0));
    try testing.expectEqual(@as(u256, 1), try outcome.word(1));
}

test "EIP-1153 - TLOAD of unset key returns zero" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.TSTORE, 998, 1);
    try program.load(.TLOAD, 999);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0), try outcome.word(0));
}

test "EIP-1153 - transient storage isolated from permanent storage" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.SSTORE, 100, 111);
    try program.store(.TSTORE, 100, 222);
    try program.store(.TSTORE, 101, 333);
    try program.load(.SLOAD, 101);
    try program.load(.TLOAD, 100);
    try program.load(.SLOAD, 100);
    try program.returnTop(3);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 111), try outcome.word(0));
    try testing.expectEqual(@as(u256, 222), try outcome.word(1));
    try testing.expectEqual(@as(u256, 0), try outcome.word(2));
    try testing.expectEqual(@as(u256, 111), try world.storage(test_contract, 100));
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 101));
}

test "EIP-1153 - TSTORE overwrite previous value" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.TSTORE, 50, 100);
    try program.store(.TSTORE, 50, 200);
    try program.load(.TLOAD, 50);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 200), try outcome.word(0));
}

test "EIP-1153 - TSTORE with zero value" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.TSTORE, 77, 5);
    try program.store(.TSTORE, 77, 0);
    try program.load(.TLOAD, 77);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 0), try outcome.word(0));
}

test "EIP-1153 - multiple TSTORE/TLOAD operations" {
    const slots = [_]u256{ 0, 1, 10, 100, 1000 };
    const values = [_]u256{ 10, 20, 30, 40, 50 };
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    for (slots, values) |slot, value| try program.store(.TSTORE, slot, value);
    var index = slots.len;
    while (index > 0) : (index -= 1) try program.load(.TLOAD, slots[index - 1]);
    try program.returnTop(slots.len);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    for (values, 0..) |value, i| try testing.expectEqual(value, try outcome.word(i));
}

test "EIP-1153 - TLOAD gas cost is always 100" {
    // Set, unset and repeated keys all cost 100: transient storage has no cold access.
    const slots = [_]u256{ 42, 43, 44, 42 };
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.TSTORE, 42, 123);
    for (slots) |slot| {
        try program.op(.GAS);
        try program.load(.TLOAD, slot);
        try program.op(.POP);
        try program.endMeasure();
    }
    try program.returnTop(slots.len);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // Each measurement adds PUSH (3), POP (2) and the closing GAS (2).
    for (0..slots.len) |i| try testing.expectEqual(@as(u256, 100 + 7), try outcome.word(i));
}

test "EIP-1153 - TSTORE gas cost is always 100" {
    const Case = struct { slot: u256, value: u256 };
    const cases = [_]Case{
        .{ .slot = 0, .value = 1 }, // new slot
        .{ .slot = 0, .value = 2 }, // overwrite
        .{ .slot = 1, .value = 999 }, // another new slot
        .{ .slot = 1, .value = 0 }, // clear to zero
        .{ .slot = 1, .value = 0 }, // no-op
    };
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    for (cases) |case| {
        try program.op(.GAS);
        try program.store(.TSTORE, case.slot, case.value);
        try program.endMeasure();
    }
    try program.returnTop(cases.len);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // Each measurement adds two pushes (6) and the closing GAS (2).
    for (0..cases.len) |i| try testing.expectEqual(@as(u256, 100 + 8), try outcome.word(i));
}

test "EIP-1153 - different contracts have isolated transient storage" {
    var world = TestWorld.init();
    defer world.deinit();
    var second = TestProgram{};
    try second.load(.TLOAD, 42);
    try second.store(.TSTORE, 42, 222);
    try second.load(.TLOAD, 42);
    try second.returnTop(2);
    try world.deploy(test_other, second.slice());

    var first = TestProgram{};
    try first.store(.TSTORE, 42, 111);
    try first.push(64);
    try first.push(0);
    try first.push(0);
    try first.push(0);
    try first.push(0);
    try first.pushAddress(test_other);
    try first.op(.GAS);
    try first.op(.CALL);
    try first.push(32);
    try first.op(.MLOAD);
    try first.push(0);
    try first.op(.MLOAD);
    try first.load(.TLOAD, 42);
    try first.returnTop(4);
    var outcome = try world.runProgram(&first);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 111), try outcome.word(0));
    try testing.expectEqual(@as(u256, 222), try outcome.word(1));
    try testing.expectEqual(@as(u256, 0), try outcome.word(2));
    try testing.expectEqual(@as(u256, 1), try outcome.word(3));
}

test "EIP-1153 - TSTORE respects write protection in static call" {
    // A static call into the same contract cannot change the value the outer frame wrote.
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    const inner = try program.branchOnCalldata();
    try program.store(.TSTORE, 0, 1);
    try program.callSelf(.STATICCALL);
    try program.load(.TLOAD, 0);
    try program.returnTop(2);
    try program.branchTarget(inner);
    try program.store(.TSTORE, 0, 42);
    try program.op(.STOP);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 1), try outcome.word(0));
    try testing.expectEqual(@as(u256, 0), try outcome.word(1));
}

test "EIP-1153 - TLOAD works in static call" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    const inner = try program.branchOnCalldata();
    try program.store(.TSTORE, 5, 123);
    try program.callSelf(.STATICCALL);
    try program.push(0);
    try program.op(.MLOAD);
    try program.returnTop(2);
    try program.branchTarget(inner);
    try program.load(.TLOAD, 5);
    try program.returnTop(1);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(@as(u256, 123), try outcome.word(0));
    try testing.expectEqual(@as(u256, 1), try outcome.word(1));
}

test "EIP-1153 - boundary values in transient storage" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.TSTORE, max_u256, max_u256);
    try program.store(.TSTORE, 0, 0);
    try program.load(.TLOAD, 0);
    try program.load(.TLOAD, max_u256);
    try program.returnTop(2);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    try testing.expectEqual(max_u256, try outcome.word(0));
    try testing.expectEqual(@as(u256, 0), try outcome.word(1));
}

test "EIP-1153 - transient storage does not affect gas refunds" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.TSTORE, 10, 100);
    try program.store(.TSTORE, 10, 0);
    try program.op(.STOP);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    // Four pushes and two TSTOREs, no refund for clearing the slot.
    try testing.expectEqual(@as(u64, 21000 + 4 * 3 + 2 * 100), outcome.gas_used);
}

test "EIP-1153 - TSTORE/TLOAD with rapid succession" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    for (0..10) |i| {
        try program.store(.TSTORE, 88, i * 100);
        try program.load(.TLOAD, 88);
    }
    try program.returnTop(10);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
    for (0..10) |i| try testing.expectEqual(@as(u256, (9 - i) * 100), try outcome.word(i));
}

test "EIP-1153 - TLOAD/TSTORE stack requirements" {
    var tload = TestProgram{};
    try tload.op(.TLOAD);
    try expectHalt(&tload);
    var tstore = TestProgram{};
    try tstore.op(.TSTORE);
    try expectHalt(&tstore);
    var tstore_one = TestProgram{};
    try tstore_one.push(42);
    try tstore_one.op(.TSTORE);
    try expectHalt(&tstore_one);
    var tstore_two = TestProgram{};
    try tstore_two.store(.TSTORE, 0, 42);
    try tstore_two.op(.STOP);
    var world = TestWorld.init();
    defer world.deinit();
    var outcome = try world.runProgram(&tstore_two);
    defer outcome.deinit();
    try testing.expect(outcome.result.success);
}

test "EIP-1153 - TSTORE with out of gas" {
    // Two pushes (6) then TSTORE (100).
    var program = TestProgram{};
    try program.store(.TSTORE, 0, 42);
    try program.op(.STOP);
    for ([_]u64{ 99, 100 }) |tstore_gas| {
        var world = TestWorld.init();
        defer world.deinit();
        try world.deploy(test_contract, program.slice());
        var outcome = try world.run(test_contract, 21000 + 6 + tstore_gas);
        defer outcome.deinit();
        if (tstore_gas < 100) {
            try testing.expect(outcome.halted());
        } else {
            try testing.expect(outcome.result.success);
            try testing.expectEqual(@as(u64, 21000 + 6 + 100), outcome.gas_used);
        }
    }
}

test "EIP-1153 - TLOAD with out of gas" {
    // One push (3) then TLOAD (100).
    var program = TestProgram{};
    try program.load(.TLOAD, 0);
    try program.op(.STOP);
    for ([_]u64{ 99, 100 }) |tload_gas| {
        var world = TestWorld.init();
        defer world.deinit();
        try world.deploy(test_contract, program.slice());
        var outcome = try world.run(test_contract, 21000 + 3 + tload_gas);
        defer outcome.deinit();
        if (tload_gas < 100) {
            try testing.expect(outcome.halted());
        } else {
            try testing.expect(outcome.result.success);
            try testing.expectEqual(@as(u64, 21000 + 3 + 100), outcome.gas_used);
        }
    }
}

test "EIP-1153 - transient storage is cleared between transactions" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.load(.TLOAD, 7);
    try program.store(.TSTORE, 7, 0x99);
    try program.returnTop(1);
    try world.deploy(test_contract, program.slice());
    for (0..2) |_| {
        var outcome = try world.run(test_contract, test_gas);
        defer outcome.deinit();
        try testing.expect(outcome.result.success);
        try testing.expectEqual(@as(u256, 0), try outcome.word(0));
    }
}

test "SSTORE opcode - reverted call leaves storage unchanged" {
    var world = TestWorld.init();
    defer world.deinit();
    var program = TestProgram{};
    try program.store(.SSTORE, 3, 0x77);
    try program.push(0);
    try program.push(0);
    try program.op(.REVERT);
    var outcome = try world.runProgram(&program);
    defer outcome.deinit();
    try testing.expect(outcome.result.reverted);
    try testing.expectEqual(@as(u256, 0), try world.storage(test_contract, 3));
}
