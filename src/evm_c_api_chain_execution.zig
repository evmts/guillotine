//! Transaction adaptation and ownership for the C ABI's concrete chain hosts.
const std = @import("std");
const evm = @import("evm");
const api = @import("evm_c_api.zig");
const chains = @import("evm_c_api_chain_hosts.zig");
const common = @import("chains").host_common;
const registry = chains.registry;
const alloc = api.ffi_allocator;

pub const Meta = extern struct {
    tx_envelope: ?[*]const u8,
    tx_envelope_len: usize,
    is_deposit: bool,
    is_system_transaction: bool,
    has_l1_context: bool,
    source_hash: [32]u8,
    mint: [32]u8,
    l1_base_fee: [32]u8,
    l1_blob_base_fee: [32]u8,
    l1_fee_overhead: [32]u8,
    l1_base_fee_scalar: u32,
    l1_blob_base_fee_scalar: u32,
    operator_fee_scalar: u32,
    operator_fee_constant: u64,
    da_footprint_gas_scalar: u16,
    l1_block_number: u64,
    deposit_eth_mint: [32]u8,
    deposit_eth_value: [32]u8,
};

pub fn Block(comptime chain: registry.ChainId) type {
    return @typeInfo(@TypeOf(chains.Host(chain).init)).@"fn".param_types[2].?;
}

pub fn blockFor(comptime chain: registry.ChainId, info: *const api.BlockInfoFFI) Block(chain) {
    const H = chains.Host(chain);
    const B = @typeInfo(@TypeOf(H.init)).@"fn".param_types[2].?;
    var block: B = std.mem.zeroInit(B, .{
        .number = info.number,
        .timestamp = info.timestamp,
        .gas_limit = info.gas_limit,
        .base_fee = info.base_fee,
    });
    if (@hasField(B, "coinbase")) block.coinbase = .{ .bytes = info.coinbase };
    if (@hasField(B, "proposer")) block.proposer = .{ .bytes = info.coinbase };
    if (@hasField(B, "difficulty")) block.difficulty = info.difficulty;
    if (@hasField(B, "prev_randao")) block.prev_randao = info.prev_randao;
    if (@hasField(B, "chain_id")) block.chain_id = chain.numericId();
    return block;
}

pub fn create(comptime chain: registry.ChainId, info: *const api.BlockInfoFFI) !*api.HandleBox {
    const H = chains.Host(chain);
    const db = try alloc.create(evm.Database);
    errdefer alloc.destroy(db);
    db.* = evm.Database.init(alloc);
    errdefer db.deinit();
    const host = try alloc.create(H);
    errdefer alloc.destroy(host);
    const block = blockFor(chain, info);
    host.* = if (comptime chain == .cronos or chain == .cronos_testnet)
        try H.init(alloc, db, block, null)
    else if (comptime chain == .robinhood or chain == .robinhood_testnet)
        try H.init(alloc, db, block, info.number)
    else
        try H.init(alloc, db, block);
    if (@hasDecl(H, "bind")) host.bind();
    errdefer host.deinit();
    const instance = chains.vm(host);
    instance.call_arena.tracer = @ptrCast(&instance.tracer);
    instance.tracer.embedded = true;
    const box = try alloc.create(api.HandleBox);
    box.* = .{
        .variant = @unionInit(api.HandleBox.Variant, "chain_" ++ @tagName(chain), instance),
        .chain_id = chain,
        .chain_host = host,
        .destroy_chain = struct {
            fn destroy(ptr: *anyopaque) void {
                const owned: *H = @ptrCast(@alignCast(ptr));
                const database = chains.vm(owned).database;
                owned.deinit();
                alloc.destroy(owned);
                database.deinit();
                alloc.destroy(database);
            }
        }.destroy,
    };
    api.noteChainBoxCreated();
    return box;
}

fn transaction(box: *api.HandleBox, p: *const api.TxParamsFFI, db: *evm.Database) !common.Transaction {
    if (p.tx_type > 4) return error.InvalidTransactionType;
    if (p.disable_balance_check) return error.ChainBalanceCheckRequired;
    const input = api.inputSlice(p.input, p.input_len, "params.input") orelse return error.InvalidInput;
    const sender = common.Address{ .bytes = p.from };
    return .{
        .kind = @fromBackingInt(@intCast(p.tx_type)),
        .sender = sender,
        .to = if (p.has_to) .{ .bytes = p.to } else null,
        .nonce = if (p.has_nonce) p.nonce else try db.get_nonce(p.from),
        .gas_limit = p.gas_limit,
        .value = std.mem.readInt(u256, &p.value, .big),
        .fee = if (p.tx_type < 2) .{ .legacy = std.mem.readInt(u256, &p.gas_price, .big) } else .{
            .dynamic = .{
                .max_fee_per_gas = std.mem.readInt(u256, if (p.has_max_fee) &p.max_fee_per_gas else &p.gas_price, .big),
                .max_priority_fee_per_gas = std.mem.readInt(u256, &p.max_priority_fee_per_gas, .big),
            },
        },
        .input = input,
        .blob_hashes = if (p.tx_type == 3) box.ext.blob_hashes else &.{},
        .max_fee_per_blob_gas = if (p.tx_type == 3) box.ext.max_fee_per_blob_gas else null,
        .authorization_list = if (p.tx_type == 4) box.ext.authorizations else &.{},
    };
}

fn opTransaction(
    tx: common.Transaction,
    meta: Meta,
    envelope: []const u8,
    base: u256,
) !evm.layer2.executor.Transaction {
    if (tx.kind == .eip4844) return error.BlobTransactionNotSupportedOnL2;
    const mint = std.math.cast(u128, std.mem.readInt(u256, &meta.mint, .big)) orelse return error.DepositMintOverflow;
    return .{
        .sender = tx.sender,
        .to = tx.to,
        .is_call = tx.to != null,
        .nonce = tx.nonce,
        .gas_limit = tx.gas_limit,
        .value = tx.value,
        .input = tx.input,
        .envelope = envelope,
        .base_fee = base,
        .fee = switch (tx.fee) {
            .legacy => |price| .{ .legacy = price },
            .dynamic => |fee| .{ .dynamic = .{
                .max_fee_per_gas = fee.max_fee_per_gas,
                .max_priority_fee_per_gas = fee.max_priority_fee_per_gas,
            } },
        },
        .authorization_list = tx.authorization_list,
        .deposit = if (meta.is_deposit) .{
            .source_hash = meta.source_hash,
            .mint = mint,
            .is_system_transaction = meta.is_system_transaction,
        } else null,
    };
}

fn infoFromMeta(meta: Meta) evm.layer2.optimism.L1BlockInfo {
    return .{
        .l2_block = 0,
        .l1_base_fee = std.mem.readInt(u256, &meta.l1_base_fee, .big),
        .l1_blob_base_fee = std.mem.readInt(u256, &meta.l1_blob_base_fee, .big),
        .l1_fee_overhead = std.mem.readInt(u256, &meta.l1_fee_overhead, .big),
        .l1_base_fee_scalar = meta.l1_base_fee_scalar,
        .l1_blob_base_fee_scalar = meta.l1_blob_base_fee_scalar,
        .operator_fee_scalar = meta.operator_fee_scalar,
        .operator_fee_constant = meta.operator_fee_constant,
        .da_footprint_gas_scalar = meta.da_footprint_gas_scalar,
        .empty_ecotone_scalars = meta.l1_base_fee_scalar == 0 and meta.l1_blob_base_fee_scalar == 0,
        .tx_l1_cost = null,
    };
}

fn setL1Context(db: *evm.Database, meta: Meta) !void {
    const c = evm.layer2.optimism.constants;
    if (!meta.has_l1_context) {
        if (try db.get_account(c.L1_BLOCK_ADDRESS.bytes) == null) return error.MissingL1FeeContext;
        return;
    }
    if (try db.get_account(c.L1_BLOCK_ADDRESS.bytes) == null) {
        var account = evm.Account.zero();
        account.nonce = 1;
        try db.set_account(c.L1_BLOCK_ADDRESS.bytes, account);
    }
    try db.set_storage(c.L1_BLOCK_ADDRESS.bytes, c.L1_BASE_FEE_SLOT, std.mem.readInt(u256, &meta.l1_base_fee, .big));
    try db.set_storage(
        c.L1_BLOCK_ADDRESS.bytes,
        c.ECOTONE_L1_BLOB_BASE_FEE_SLOT,
        std.mem.readInt(u256, &meta.l1_blob_base_fee, .big),
    );
    const scalars = @as(u256, meta.l1_base_fee_scalar) << (8 * (32 - c.BASE_FEE_SCALAR_OFFSET - 4)) |
        @as(u256, meta.l1_blob_base_fee_scalar) << (8 * (32 - c.BLOB_BASE_FEE_SCALAR_OFFSET - 4));
    try db.set_storage(c.L1_BLOCK_ADDRESS.bytes, c.ECOTONE_L1_FEE_SCALARS_SLOT, scalars);
    const operator = @as(u256, meta.operator_fee_scalar) << (8 * (32 - c.OPERATOR_FEE_SCALAR_OFFSET - 4)) |
        @as(u256, meta.operator_fee_constant) << (8 * (32 - c.OPERATOR_FEE_CONSTANT_OFFSET - 8));
    try db.set_storage(c.L1_BLOCK_ADDRESS.bytes, c.OPERATOR_FEE_SCALARS_SLOT, operator);
    try db.set_storage(c.L1_BLOCK_ADDRESS.bytes, c.DA_FOOTPRINT_GAS_SCALAR_SLOT, meta.da_footprint_gas_scalar);
    try db.set_storage(
        c.L1_BLOCK_ADDRESS.bytes,
        c.L1_OVERHEAD_SLOT,
        std.mem.readInt(u256, &meta.l1_fee_overhead, .big),
    );
}

fn copyReceipt(instance: anytype, receipt: anytype, limit: u64) !*api.EvmResult {
    const Logs = @FieldType(evm.tx_runner.TxResult, "logs");
    const R = @TypeOf(receipt);
    // ArbOS owns the transaction's full log list, including any scheduled retries.
    const arb = @hasField(R, "arb_logs");
    const count = if (arb) receipt.arb_logs.len else instance.logs.items.len;
    const logs = try alloc.alloc(std.meta.Child(Logs), count);
    defer alloc.free(logs);
    if (arb) {
        for (logs, receipt.arb_logs) |*entry, log| {
            entry.* = .{ .address = log.address, .topics = log.topics, .data = log.data };
        }
    } else {
        for (logs, 0..) |*entry, i| entry.* = instance.logAt(i);
    }
    const result = evm.tx_runner.TxResult{
        .success = receipt.success,
        .gas_used = receipt.gas_used,
        .gas_left = limit -| receipt.gas_used,
        .effective_gas_price = 0,
        .refund = 0,
        .output = if (@hasField(R, "output")) receipt.output else instance.return_data orelse &.{},
        .created_address = if (@hasField(R, "created_address")) receipt.created_address else null,
        .logs = logs,
    };
    return api.convertTxResult(instance, &result, null, api.traceStatus(instance, false));
}

pub fn execute(
    comptime chain: registry.ChainId,
    box: *api.HandleBox,
    p: *const api.TxParamsFFI,
    meta: Meta,
) !*api.EvmResult {
    const H = chains.Host(chain);
    const host: *H = @ptrCast(@alignCast(box.chain_host.?));
    const instance = chains.vm(host);
    const db = instance.database;
    var tx = try transaction(box, p, db);
    const list = try alloc.alloc(common.AccessListEntry, if (p.tx_type >= 1) box.ext.tx_access_list.len else 0);
    defer alloc.free(list);
    for (list, box.ext.tx_access_list[0..list.len]) |*entry, src| entry.* = .{
        .address = src.address,
        .storage_keys = src.storage_keys,
    };
    tx.access_list = list;
    const envelope = api.inputSlice(meta.tx_envelope, meta.tx_envelope_len, "tx_envelope") orelse {
        return error.InvalidEnvelope;
    };
    const family = comptime registry.specFor(chain).family;
    if (envelope.len > 0 and !meta.is_deposit) {
        if (p.tx_type == 0 and envelope[0] < 0xc0) return error.EnvelopeTypeMismatch;
        if (p.tx_type != 0 and envelope[0] != p.tx_type) return error.EnvelopeTypeMismatch;
    }
    const deposit_type: u8 = if (comptime family == .arbitrum_orbit) 0x64 else 0x7e;
    if (meta.is_deposit and (envelope.len == 0 or envelope[0] != deposit_type))
        return error.DepositEnvelopeRequired;
    if (comptime family == .op_stack or family == .arbitrum_orbit) {
        if (envelope.len == 0 and !meta.is_deposit) return error.MissingTxEnvelope;
    }
    if (comptime chain == .tempo or chain == .tempo_moderato) return error.TempoRequiresType76BatchMetadata;
    if (comptime chain == .robinhood or chain == .robinhood_testnet) {
        return executeRobinhood(host, tx, meta, envelope);
    } else if (comptime family == .arbitrum_orbit) {
        return executeArbitrum(host, tx, meta, envelope);
    } else if (comptime chain == .mantle or chain == .mantle_sepolia) {
        if (!meta.is_deposit and try db.get_account(evm.chains.mantle.system_contracts.ORACLE.bytes) == null)
            return error.MissingMantleOracleContext;
        var receipt = if (meta.is_deposit) try host.executeDeposit(.{
            .from = tx.sender,
            .to = tx.to,
            .mint = std.mem.readInt(u256, &meta.mint, .big),
            .eth_mint = std.mem.readInt(u256, &meta.deposit_eth_mint, .big),
            .eth_value = std.mem.readInt(u256, &meta.deposit_eth_value, .big),
            .value = tx.value,
            .gas = tx.gas_limit,
            .data = tx.input,
            .is_system = meta.is_system_transaction,
        }) else try host.execute(tx, envelope);
        defer receipt.deinit(alloc);
        return copyReceipt(instance, receipt, p.gas_limit);
    } else if (comptime family == .op_stack) {
        return executeOp(chain, host, tx, meta, envelope);
    } else {
        if (meta.is_deposit) return error.DepositNotSupportedOnChain;
        var receipt = try host.execute(tx);
        defer receipt.deinit(alloc);
        if (comptime registry.specFor(chain).gas_accounting == .gas_limit_upfront)
            receipt.gas_used = receipt.gas_billed;
        return copyReceipt(instance, receipt, p.gas_limit);
    }
}

fn executeRobinhood(
    host: anytype,
    tx: common.Transaction,
    meta: Meta,
    envelope: []const u8,
) !*api.EvmResult {
    const H = std.meta.Child(@TypeOf(host));
    const instance = chains.vm(host);
    if (meta.is_deposit) return error.DepositNotSupportedOnChain;
    const kind: H.TxKind = switch (tx.kind) {
        .legacy => .legacy,
        .eip2930 => .eip2930,
        .eip1559 => .eip1559,
        .eip7702 => .eip7702,
        .eip4844 => return error.TxTypeNotSupported,
    };
    const priority_fee: u256 = switch (tx.fee) {
        .legacy => |price| price,
        .dynamic => |dyn| dyn.max_priority_fee_per_gas,
    };
    const access = try alloc.alloc(evm.AccessListEntry, tx.access_list.len);
    defer alloc.free(access);
    for (access, tx.access_list) |*entry, src| entry.* = .{ .address = src.address, .storage_keys = src.storage_keys };
    const res = try host.execute(.{
        .kind = kind,
        .sender = tx.sender,
        .to = tx.to,
        .value = tx.value,
        .input = tx.input,
        .gas_limit = tx.gas_limit,
        .max_fee_per_gas = tx.fee.cap(),
        .max_priority_fee_per_gas = priority_fee,
        .nonce = tx.nonce,
        .envelope = envelope,
        .access_list = access,
        .authorization_list = tx.authorization_list,
    });
    return copyReceipt(instance, .{
        .success = res.success,
        .gas_used = res.gas_used,
        .output = res.output,
    }, tx.gas_limit);
}

fn executeArbitrum(host: anytype, tx: common.Transaction, meta: Meta, envelope: []const u8) !*api.EvmResult {
    const instance = chains.vm(host);
    if (tx.access_list.len != 0 or tx.authorization_list.len != 0)
        return error.ArbitrumTransactionMetadataUnsupported;
    if (!meta.has_l1_context and !meta.is_deposit) return error.MissingL1FeeContext;
    // Deposits mint and transfer without entering a frame that would reset the VM.
    if (meta.is_deposit) instance.resetForTx();
    host.state.l1_base_fee_estimate = std.mem.readInt(u256, &meta.l1_base_fee, .big);
    host.state.l1_block_number = meta.l1_block_number;
    const receipt = try host.host.execute(.{
        .arb_type = if (meta.is_deposit) .deposit else null,
        .sender = tx.sender,
        .to = tx.to,
        .nonce = tx.nonce,
        .gas_limit = tx.gas_limit,
        .max_fee_per_gas = tx.fee.cap(),
        .value = tx.value,
        .input = tx.input,
        .envelope = envelope,
    });
    return copyReceipt(instance, .{
        .success = receipt.outcome == .success,
        .gas_used = receipt.gas_used,
        .output = host.host.frame_output,
        .created_address = host.host.frame_created,
        .arb_logs = host.host.logs.items,
    }, tx.gas_limit);
}

fn executeOp(
    comptime chain: registry.ChainId,
    host: *chains.Host(chain),
    tx: common.Transaction,
    meta: Meta,
    envelope: []const u8,
) !*api.EvmResult {
    const instance = chains.vm(host);
    const db = instance.database;
    if (!meta.is_deposit) try setL1Context(db, meta);
    if (@hasField(chains.Host(chain), "l1_info")) host.l1_info = null;
    var op_tx = try opTransaction(tx, meta, envelope, instance.block_info.base_fee);
    const access = try alloc.alloc(evm.layer2.executor.AccessListEntry, tx.access_list.len);
    defer alloc.free(access);
    for (access, tx.access_list) |*entry, src| entry.* = .{ .address = src.address, .storage_keys = src.storage_keys };
    op_tx.access_list = access;
    var receipt = if (comptime chain == .base or chain == .op_mainnet or chain == .op_sepolia) blk: {
        const info = if (meta.has_l1_context or meta.is_deposit) infoFromMeta(meta) else try evm.layer2.optimism.L1BlockInfo.tryFetch(
            evm.Database,
            db,
            instance.block_info.number,
            if (chain == .base) .DENIM else .JOVIAN,
        );
        break :blk try host.execute(info, op_tx);
    } else try host.execute(op_tx);
    defer if (@hasDecl(@TypeOf(receipt), "deinit")) receipt.deinit(alloc);
    return copyReceipt(instance, receipt, tx.gas_limit);
}

comptime {
    if (@sizeOf(usize) == 8) {
        if (@sizeOf(Meta) != 280 or @offsetOf(Meta, "operator_fee_constant") != 192)
            @compileError("Chain metadata layout changed");
    }
}

test "zero metadata denotes a user transaction" {
    const meta = std.mem.zeroes(Meta);
    try std.testing.expect(!meta.is_deposit and meta.tx_envelope == null);
}

/// Checkpoints host-owned counters alongside the outer database transaction.
pub fn HostCheckpoint(comptime H: type) type {
    return struct {
        const Self = @This();
        host: *H,
        usage: if (@hasField(H, "usage")) @FieldType(H, "usage") else void,
        gas: if (@hasField(H, "gas_remaining")) u64 else void,
        blobs: if (@hasField(H, "blob_count")) usize else void,
        deposits: if (@hasField(H, "deposits")) usize else void,
        arb: if (@hasField(H, "state")) usize else void,
        l1_fee: if (@hasField(H, "state")) u256 else void,
        l1_number: if (@hasField(H, "state")) u64 else void,

        pub fn init(host: *H) !Self {
            return .{
                .host = host,
                .usage = if (@hasField(H, "usage")) host.usage else {},
                .gas = if (@hasField(H, "gas_remaining")) host.gas_remaining else {},
                .blobs = if (@hasField(H, "blob_count")) host.blob_count else {},
                .deposits = if (@hasField(H, "deposits")) host.deposits.items.len else {},
                .arb = if (@hasField(H, "state")) try host.state.snapshot() else {},
                .l1_fee = if (@hasField(H, "state")) host.state.l1_base_fee_estimate else {},
                .l1_number = if (@hasField(H, "state")) host.state.l1_block_number else {},
            };
        }

        pub fn finish(self: *Self, committed: bool) void {
            const host = self.host;
            if (!committed) {
                if (@hasField(H, "usage")) host.usage = self.usage;
                if (@hasField(H, "gas_remaining")) host.gas_remaining = self.gas;
                if (@hasField(H, "blob_count")) host.blob_count = self.blobs;
                if (@hasField(H, "deposits")) host.deposits.shrinkRetainingCapacity(self.deposits);
                if (@hasField(H, "state")) {
                    host.state.l1_base_fee_estimate = self.l1_fee;
                    host.state.l1_block_number = self.l1_number;
                }
            }
            if (@hasField(H, "state")) {
                if (committed) host.state.commit(self.arb) else host.state.rollback(self.arb);
            }
        }
    };
}
