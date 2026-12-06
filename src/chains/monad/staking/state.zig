//! Abstract state seen by the Monad staking precompile.
//!
//! Mirrors the subset of upstream `State` (`category/execution/ethereum/state3/state.hpp`)
//! that `category/execution/monad/staking/staking_contract.cpp` touches: storage of the
//! staking account (`0x1000`), balances, and log emission. The host adapter owns account
//! creation, journaling, and revert; this interface never snapshots.

pub const Address = @import("voltaire").Address;

/// Type-erased host state. Every vtable error propagates unchanged to the caller.
pub const State = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Storage of the staking account (0x1000) only.
        sload: *const fn (ctx: *anyopaque, slot: u256) anyerror!u256,
        sstore: *const fn (ctx: *anyopaque, slot: u256, value: u256) anyerror!void,
        balance: *const fn (ctx: *anyopaque, address: Address) anyerror!u256,
        add_balance: *const fn (ctx: *anyopaque, address: Address, amount: u256) anyerror!void,
        sub_balance: *const fn (ctx: *anyopaque, address: Address, amount: u256) anyerror!void,
        /// Log emitted by the staking account; topics[0] is the event signature.
        emit_log: *const fn (ctx: *anyopaque, topics: []const u256, data: []const u8) anyerror!void,
    };

    pub fn sload(self: State, slot: u256) anyerror!u256 {
        return self.vtable.sload(self.ctx, slot);
    }

    pub fn sstore(self: State, slot: u256, value: u256) anyerror!void {
        return self.vtable.sstore(self.ctx, slot, value);
    }

    pub fn balance(self: State, address: Address) anyerror!u256 {
        return self.vtable.balance(self.ctx, address);
    }

    pub fn addBalance(self: State, address: Address, amount: u256) anyerror!void {
        return self.vtable.add_balance(self.ctx, address, amount);
    }

    pub fn subBalance(self: State, address: Address, amount: u256) anyerror!void {
        return self.vtable.sub_balance(self.ctx, address, amount);
    }

    pub fn emitLog(self: State, topics: []const u256, data: []const u8) anyerror!void {
        return self.vtable.emit_log(self.ctx, topics, data);
    }
};
