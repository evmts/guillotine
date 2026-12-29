//! High-level Ethereum JSON-RPC client (`Provider`) with retry and response parsing.
const std = @import("std");
const Address = @import("voltaire").Address;
const validation = @import("validation.zig");
const clock = @import("clock.zig");
const http_simple = @import("transport/http_simple.zig");
const BoundedAllocatingWriter = http_simple.BoundedAllocatingWriter;

pub const ProviderError = error{
    JsonRpcError,
    NoResult,
    InvalidResponse,
    InvalidAddress,
    InvalidBlockNumber,
    InvalidBlockTag,
    InvalidHexString,
    InvalidU256,
    InvalidTransactionHash,
    ValidationError,
} || std.mem.Allocator.Error || std.fmt.ParseIntError || validation.ValidationError;

/// Largest JSON-RPC response body `Provider.request` accepts.
const max_response_bytes = 1024 * 1024;

pub const Provider = struct {
    allocator: std.mem.Allocator,
    url: []const u8,
    client: std.http.Client,

    /// Initialize a new JSON-RPC provider.
    ///
    /// Creates a provider that connects to an Ethereum JSON-RPC endpoint
    /// to fetch blockchain data including blocks, accounts, and transactions.
    ///
    /// Parameters:
    ///   allocator: Memory allocator for HTTP client and data
    ///   url: JSON-RPC endpoint URL (e.g., "https://mainnet.infura.io/v3/...")
    ///
    /// Returns:
    ///   Initialized provider ready for JSON-RPC requests
    ///
    /// Errors:
    ///   InvalidResponse: URL is empty
    ///   OutOfMemory: Failed to allocate memory
    pub fn init(allocator: std.mem.Allocator, url: []const u8) !Provider {
        if (url.len == 0) return error.InvalidResponse;
        const urlCopy = try allocator.dupe(u8, url);
        return Provider{
            .allocator = allocator,
            .url = urlCopy,
            .client = std.http.Client{ .allocator = allocator, .io = clock.io() },
        };
    }

    /// Clean up provider resources.
    ///
    /// Closes the HTTP client and frees the URL string.
    /// The provider must not be used after calling deinit.
    pub fn deinit(self: *Provider) void {
        self.client.deinit();
        self.allocator.free(self.url);
    }

    pub fn request(self: *Provider, method: []const u8, params: ?std.json.Value) ProviderError![]const u8 {
        if (method.len == 0) return ProviderError.InvalidResponse;

        const payload = JsonRpcRequest{
            .jsonrpc = "2.0",
            .method = method,
            .params = params,
            .id = 1,
        };

        const body = try std.json.Stringify.valueAlloc(self.allocator, payload, .{});
        defer self.allocator.free(body);

        var response_body = BoundedAllocatingWriter.init(self.allocator, max_response_bytes);
        defer response_body.deinit();

        const status = http_simple.post(&self.client, self.url, body, &response_body.writer, .{
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = &.{.{ .name = "Accept", .value = "application/json" }},
        }) catch |err| {
            if (response_body.oom) return error.OutOfMemory;
            if (response_body.exceeded) return error.InvalidResponse;
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => {
                    std.log.debug("JSON-RPC transport error: {t}", .{err});
                    return error.JsonRpcError;
                },
            };
        };
        response_body.writer.flush() catch {
            return if (response_body.oom) error.OutOfMemory else error.InvalidResponse;
        };
        if (status.class() != .success) return error.InvalidResponse;
        const responseBody = response_body.written();
        if (responseBody.len > max_response_bytes) return error.InvalidResponse;

        // Nodes add members, such as the `data` of a revert error, that this client does not read.
        const parsed = std.json.parseFromSlice(JsonRpcResponse, self.allocator, responseBody, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidResponse,
            };
        };
        defer parsed.deinit();

        if (parsed.value.@"error") |err| {
            // Nodes can echo request data in messages and supply arbitrary error codes.
            std.log.warn("JSON-RPC error category={t}", .{rpcErrorCategory(err.code)});
            return error.JsonRpcError;
        }

        if (parsed.value.result) |result| {
            // The result as JSON text, exactly as a caller would read it off the wire.
            return try std.json.Stringify.valueAlloc(self.allocator, result, .{});
        }

        return error.NoResult;
    }

    /// Get the current block number from the network.
    ///
    /// Returns:
    ///   Current block number
    ///
    /// Errors:
    ///   JsonRpcError: RPC request failed
    ///   InvalidResponse: Malformed response
    ///   ValidationError: Block number out of valid range
    pub fn getBlockNumber(self: *Provider) ProviderError!u64 {
        const result = try self.request("eth_blockNumber", null);
        defer self.allocator.free(result);

        const block_num = try validation.parseHexU64(result);
        try validation.validateBlockNumber(block_num);
        return block_num;
    }

    /// Get account balance at the latest block.
    ///
    /// Convenience wrapper for getBalanceAtBlock(addr, "latest").
    ///
    /// Parameters:
    ///   addr: Address to query
    ///
    /// Returns:
    ///   Account balance in wei
    pub fn getBalance(self: *Provider, addr: Address) ProviderError!u256 {
        return self.getBalanceAtBlock(addr, "latest");
    }

    /// Get account balance at a specific block.
    ///
    /// Parameters:
    ///   addr: Address to query
    ///   block_tag: Block identifier ("latest", "earliest", "pending", or hex number)
    ///
    /// Returns:
    ///   Account balance in wei at the specified block
    ///
    /// Errors:
    ///   InvalidBlockTag: Invalid block tag format
    ///   JsonRpcError: RPC request failed
    ///   InvalidU256: Balance value out of range
    pub fn getBalanceAtBlock(self: *Provider, addr: Address, block_tag: []const u8) ProviderError!u256 {
        try validation.validateBlockTag(block_tag);

        var params = std.json.Array.init(self.allocator);
        defer params.deinit();

        const addrHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{&addr.bytes});
        defer self.allocator.free(addrHex);

        try params.append(std.json.Value{ .string = addrHex });
        try params.append(std.json.Value{ .string = block_tag });

        const result = try self.request("eth_getBalance", std.json.Value{ .array = params });
        defer self.allocator.free(result);

        return try validation.parseHexU256(result);
    }

    pub fn getTransactionCount(self: *Provider, addr: Address) ProviderError!u64 {
        return self.getTransactionCountAtBlock(addr, "latest");
    }

    pub fn getTransactionCountAtBlock(self: *Provider, addr: Address, block_tag: []const u8) ProviderError!u64 {
        try validation.validateBlockTag(block_tag);

        var params = std.json.Array.init(self.allocator);
        defer params.deinit();

        const addrHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{&addr.bytes});
        defer self.allocator.free(addrHex);

        try params.append(std.json.Value{ .string = addrHex });
        try params.append(std.json.Value{ .string = block_tag });

        const result = try self.request("eth_getTransactionCount", std.json.Value{ .array = params });
        defer self.allocator.free(result);

        return try validation.parseHexU64(result);
    }

    pub fn getBlockByNumber(self: *Provider, blockNumber: u64, fullTxs: bool) ProviderError!Block {
        try validation.validateBlockNumber(blockNumber);

        var params = std.json.Array.init(self.allocator);
        defer params.deinit();

        const blockHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{blockNumber});
        defer self.allocator.free(blockHex);

        try params.append(std.json.Value{ .string = blockHex });
        try params.append(std.json.Value{ .bool = fullTxs });

        const result = try self.request("eth_getBlockByNumber", std.json.Value{ .array = params });
        defer self.allocator.free(result);

        const parsed = std.json.parseFromSlice(BlockJson, self.allocator, result, .{
            .ignore_unknown_fields = true,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidResponse,
        };
        defer parsed.deinit();

        const block_num = try validation.parseHexU64(parsed.value.number);
        const timestamp = try validation.parseHexU64(parsed.value.timestamp);

        return Block{
            .hash = try self.allocator.dupe(u8, parsed.value.hash),
            .number = block_num,
            .timestamp = timestamp,
            .allocator = self.allocator,
        };
    }

    pub fn getBlockByTag(self: *Provider, block_tag: []const u8, fullTxs: bool) ProviderError!Block {
        try validation.validateBlockTag(block_tag);

        var params = std.json.Array.init(self.allocator);
        defer params.deinit();

        try params.append(std.json.Value{ .string = block_tag });
        try params.append(std.json.Value{ .bool = fullTxs });

        const result = try self.request("eth_getBlockByNumber", std.json.Value{ .array = params });
        defer self.allocator.free(result);

        const parsed = std.json.parseFromSlice(BlockJson, self.allocator, result, .{
            .ignore_unknown_fields = true,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidResponse,
        };
        defer parsed.deinit();

        const block_num = try validation.parseHexU64(parsed.value.number);
        const timestamp = try validation.parseHexU64(parsed.value.timestamp);

        return Block{
            .hash = try self.allocator.dupe(u8, parsed.value.hash),
            .number = block_num,
            .timestamp = timestamp,
            .allocator = self.allocator,
        };
    }

    pub fn getTransactionReceipt(self: *Provider, tx_hash: []const u8) ProviderError![]const u8 {
        try validation.validateTransactionHash(tx_hash);

        var params = std.json.Array.init(self.allocator);
        defer params.deinit();

        try params.append(std.json.Value{ .string = tx_hash });

        return self.request("eth_getTransactionReceipt", std.json.Value{ .array = params });
    }

    pub fn getCode(self: *Provider, addr: Address, blockTag: []const u8) ProviderError![]u8 {
        try validation.validateBlockTag(blockTag);

        var params = std.json.Array.init(self.allocator);
        defer params.deinit();

        const addrHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{&addr.bytes});
        defer self.allocator.free(addrHex);

        try params.append(std.json.Value{ .string = addrHex });
        try params.append(std.json.Value{ .string = blockTag });

        const result = try self.request("eth_getCode", std.json.Value{ .array = params });
        defer self.allocator.free(result);

        const trimmed = std.mem.trim(u8, result, "\"");
        if (!std.mem.startsWith(u8, trimmed, "0x")) {
            return ProviderError.InvalidResponse;
        }

        const hex = trimmed[2..];
        if (hex.len == 0) {
            return try self.allocator.alloc(u8, 0);
        }

        if (hex.len % 2 != 0) {
            return ProviderError.InvalidResponse;
        }

        const code = try self.allocator.alloc(u8, hex.len / 2);
        errdefer self.allocator.free(code);

        for (0..code.len) |i| {
            const byte_hex = hex[i * 2 .. i * 2 + 2];
            code[i] = try std.fmt.parseInt(u8, byte_hex, 16);
        }

        return code;
    }

    pub fn getStorageAt(self: *Provider, addr: Address, slot: u256, blockTag: []const u8) ProviderError!u256 {
        try validation.validateBlockTag(blockTag);

        var params = std.json.Array.init(self.allocator);
        defer params.deinit();

        const addrHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{&addr.bytes});
        defer self.allocator.free(addrHex);

        const slotHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{slot});
        defer self.allocator.free(slotHex);

        try params.append(std.json.Value{ .string = addrHex });
        try params.append(std.json.Value{ .string = slotHex });
        try params.append(std.json.Value{ .string = blockTag });

        const result = try self.request("eth_getStorageAt", std.json.Value{ .array = params });
        defer self.allocator.free(result);

        return try validation.parseHexU256(result);
    }

    pub fn call(
        self: *Provider,
        from: ?Address,
        to: Address,
        gas: ?u64,
        gasPrice: ?u256,
        value: ?u256,
        data: []const u8,
        blockTag: []const u8,
    ) ProviderError![]u8 {
        try validation.validateBlockTag(blockTag);

        var callObj: std.json.ObjectMap = .empty;
        defer callObj.deinit(self.allocator);

        var fromHex: ?[]u8 = null;
        defer if (fromHex) |buf| self.allocator.free(buf);
        if (from) |f| {
            fromHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{&f.bytes});
            try callObj.put(self.allocator, "from", std.json.Value{ .string = fromHex.? });
        }

        const toHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{&to.bytes});
        defer self.allocator.free(toHex);
        try callObj.put(self.allocator, "to", std.json.Value{ .string = toHex });

        var gasHex: ?[]u8 = null;
        defer if (gasHex) |buf| self.allocator.free(buf);
        if (gas) |g| {
            gasHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{g});
            try callObj.put(self.allocator, "gas", std.json.Value{ .string = gasHex.? });
        }

        var gasPriceHex: ?[]u8 = null;
        defer if (gasPriceHex) |buf| self.allocator.free(buf);
        if (gasPrice) |gp| {
            gasPriceHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{gp});
            try callObj.put(self.allocator, "gasPrice", std.json.Value{ .string = gasPriceHex.? });
        }

        var valueHex: ?[]u8 = null;
        defer if (valueHex) |buf| self.allocator.free(buf);
        if (value) |v| {
            valueHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{v});
            try callObj.put(self.allocator, "value", std.json.Value{ .string = valueHex.? });
        }

        var dataHex: ?[]u8 = null;
        defer if (dataHex) |buf| self.allocator.free(buf);
        if (data.len > 0) {
            dataHex = try std.fmt.allocPrint(self.allocator, "0x{x}", .{data});
            try callObj.put(self.allocator, "data", std.json.Value{ .string = dataHex.? });
        }

        var params = std.json.Array.init(self.allocator);
        defer params.deinit();

        try params.append(std.json.Value{ .object = callObj });
        try params.append(std.json.Value{ .string = blockTag });

        const result = try self.request("eth_call", std.json.Value{ .array = params });
        defer self.allocator.free(result);

        const trimmed = std.mem.trim(u8, result, "\"");
        if (!std.mem.startsWith(u8, trimmed, "0x")) {
            return ProviderError.InvalidResponse;
        }

        const hex = trimmed[2..];
        if (hex.len == 0) {
            return try self.allocator.alloc(u8, 0);
        }

        if (hex.len % 2 != 0) {
            return ProviderError.InvalidResponse;
        }

        const returnData = try self.allocator.alloc(u8, hex.len / 2);
        errdefer self.allocator.free(returnData);

        for (0..returnData.len) |i| {
            const byte_hex = hex[i * 2 .. i * 2 + 2];
            returnData[i] = try std.fmt.parseInt(u8, byte_hex, 16);
        }

        return returnData;
    }
};

const JsonRpcRequest = struct {
    jsonrpc: []const u8,
    method: []const u8,
    params: ?std.json.Value,
    id: u32,
};

const JsonRpcResponse = struct {
    jsonrpc: []const u8,
    result: ?std.json.Value = null,
    @"error": ?JsonRpcError = null,
    id: u32,
};

const JsonRpcError = struct {
    code: i32,
    message: []const u8,
};

const RpcErrorCategory = enum {
    parse_error,
    invalid_request,
    method_not_found,
    invalid_params,
    internal_error,
    server_error,
    other,
};

fn rpcErrorCategory(code: i32) RpcErrorCategory {
    return switch (code) {
        -32700 => .parse_error,
        -32600 => .invalid_request,
        -32601 => .method_not_found,
        -32602 => .invalid_params,
        -32603 => .internal_error,
        -32099...-32000 => .server_error,
        else => .other,
    };
}

const BlockJson = struct {
    hash: []const u8,
    number: []const u8,
    timestamp: []const u8,
};

pub const Block = struct {
    hash: []const u8,
    number: u64,
    timestamp: u64,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *const Block, allocator: std.mem.Allocator) void {
        allocator.free(self.hash);
    }
};

const primitives = @import("voltaire");

test "JSON-RPC warning categories cover standard codes and server range boundaries" {
    const cases = [_]struct { i32, []const u8 }{
        .{ -32700, "parse_error" },
        .{ -32600, "invalid_request" },
        .{ -32601, "method_not_found" },
        .{ -32602, "invalid_params" },
        .{ -32603, "internal_error" },
        .{ -32100, "other" },
        .{ -32099, "server_error" },
        .{ -32000, "server_error" },
        .{ -31999, "other" },
        .{ 3, "other" },
        .{ std.math.minInt(i32), "other" },
        .{ std.math.maxInt(i32), "other" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], @tagName(rpcErrorCategory(case[0])));
    }
}

test "fuzz JSON-RPC warning categories against the standard table and decimal server prefix" {
    const codes = [_]i32{ -32700, -32600, -32601, -32602, -32603 };
    const labels = [_]RpcErrorCategory{
        .parse_error, .invalid_request, .method_not_found, .invalid_params, .internal_error,
    };
    var prng = std.Random.DefaultPrng.init(0x5250_4301);
    const random = prng.random();
    for (0..8192) |i| {
        const code = if (i % 2 == 0) random.int(i32) else random.intRangeAtMost(i32, -32800, -31900);
        const expected: RpcErrorCategory = if (std.mem.indexOfScalar(i32, &codes, code)) |index|
            labels[index]
        else if (@divTrunc(code, 100) == -320)
            .server_error
        else
            .other;
        try std.testing.expectEqual(expected, rpcErrorCategory(code));
    }
}

test "Block deinit frees owned hash slice" {
    const allocator = std.testing.allocator;
    const hash = try allocator.dupe(u8, "0x00");
    const block = Block{
        .hash = hash,
        .number = 1,
        .timestamp = 1_700_000_000,
        .allocator = allocator,
    };
    block.deinit(allocator);
}

test "Provider.request rejects an empty method and reports an unparsable URL as a JSON-RPC error" {
    const allocator = std.testing.allocator;
    var provider = try Provider.init(allocator, "not a url");
    defer provider.deinit();

    try std.testing.expectError(error.InvalidResponse, provider.request("", null));
    try std.testing.expectError(error.JsonRpcError, provider.request("eth_chainId", null));
    try std.testing.expectError(error.InvalidResponse, Provider.init(allocator, ""));
}
