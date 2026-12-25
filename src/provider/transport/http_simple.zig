//! Bounded HTTP JSON-RPC transport with retry backoff and rate limiting.
const std = @import("std");
const builtin = @import("builtin");
const http = std.http;
const Allocator = std.mem.Allocator;
const RateLimiter = @import("../rate_limiter.zig").RateLimiter;
const clock = @import("../clock.zig");
// Define transport errors locally since we removed the errors.zig file
const TransportError = error{
    NetworkError,
    Timeout,
    InvalidResponse,
    InvalidRequest,
    OutOfMemory,
    ConnectionFailed,
    TlsError,
    AuthenticationFailed,
    RateLimitExceeded,
};
const json_rpc = @import("json_rpc.zig");

/// Largest response body a request accepts.
const max_response_bytes = 10 * 1024 * 1024;

/// Streaming response accumulator that enforces a strict `max_bytes` ceiling
/// before allocating memory, preventing unbounded buffering from untrusted peers.
pub const BoundedAllocatingWriter = struct {
    allocator: Allocator,
    buf: std.ArrayList(u8) = .empty,
    max_bytes: usize,
    exceeded: bool = false,
    oom: bool = false,
    /// Lent to readers that fill the writer's buffer directly; see `rebase`.
    stage: [8 * 1024]u8 = undefined,
    writer: std.Io.Writer,

    pub fn init(allocator: Allocator, max_bytes: usize) BoundedAllocatingWriter {
        return .{
            .allocator = allocator,
            .max_bytes = max_bytes,
            .writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain, .rebase = rebase } },
        };
    }

    pub fn deinit(self: *BoundedAllocatingWriter) void {
        self.buf.deinit(self.allocator);
    }

    /// The bytes accepted so far. Call `writer.flush()` first: a reader may have left some in `stage`.
    pub fn written(self: *const BoundedAllocatingWriter) []const u8 {
        return self.buf.items;
    }

    fn appendBounded(self: *BoundedAllocatingWriter, slice: []const u8) std.Io.Writer.Error!void {
        if (slice.len > self.max_bytes - self.buf.items.len) {
            self.exceeded = true;
            return error.WriteFailed;
        }
        self.buf.appendSlice(self.allocator, slice) catch {
            self.oom = true;
            return error.WriteFailed;
        };
    }

    /// `std.http` body readers ask for writable space and read the socket into it, which the
    /// default implementation asserts an unbuffered writer never sees. Commit the staged bytes
    /// under the ceiling, then lend `stage`. The writer must not move after its first write.
    fn rebase(w: *std.Io.Writer, preserve: usize, capacity: usize) std.Io.Writer.Error!void {
        const self: *BoundedAllocatingWriter = @alignCast(@fieldParentPtr("writer", w));
        if (preserve > self.stage.len or capacity > self.stage.len - preserve) return error.WriteFailed;
        const kept = @min(preserve, w.end);
        const head = w.end - kept;
        try self.appendBounded(w.buffer[0..head]);
        @memmove(self.stage[0..kept], w.buffer[head..w.end]);
        w.buffer = &self.stage;
        w.end = kept;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BoundedAllocatingWriter = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            try self.appendBounded(w.buffer[0..w.end]);
            w.end = 0;
        }
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            try self.appendBounded(slice);
            n += slice.len;
        }
        const tail = data[data.len - 1];
        for (0..splat) |_| {
            try self.appendBounded(tail);
            n += tail.len;
        }
        return n;
    }
};

pub fn computeBackoffMs(retry_delay_ms: u32, retry_num: u8) u64 {
    const shift: u5 = @intCast(@min(retry_num -| 1, 31));
    return @as(u64, retry_delay_ms) *| (@as(u64, 1) << shift);
}

pub const PostError = http.Client.FetchError;

pub const PostOptions = struct {
    headers: http.Client.Request.Headers = .{},
    extra_headers: []const http.Header = &.{},
    /// Set once the request has a connection.
    connected: ?*std.Io.Event = null,
};

/// POST `payload` and stream the decoded response body into `response_writer`.
///
/// This replaces `http.Client.fetch`, which panics when the connection fails in the middle of
/// a response body and cannot tell when it has connected.
pub fn post(
    client: *http.Client,
    url: []const u8,
    payload: []const u8,
    response_writer: *std.Io.Writer,
    options: PostOptions,
) PostError!http.Status {
    const uri = try std.Uri.parse(url);
    var req = try client.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .headers = options.headers,
        .extra_headers = options.extra_headers,
    });
    defer req.deinit();
    if (options.connected) |connected| connected.set(client.io);

    req.transfer_encoding = .{ .content_length = payload.len };
    var body = try req.sendBodyUnflushed(&.{});
    try body.writer.writeAll(payload);
    try body.end();
    try req.connection.?.flush();

    var response = try req.receiveHead(&.{});
    const window: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .deflate, .gzip => try client.allocator.alloc(u8, std.compress.flate.max_window_len),
        // Zig 0.17.1 advertises only identity, gzip and deflate. Keep this guard
        // even if the standard client expands its default negotiation later.
        .zstd, .compress => return error.UnsupportedCompressionMethod,
    };
    defer client.allocator.free(window);

    var transfer_buffer: [64]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, window);
    _ = reader.streamRemaining(response_writer) catch |err| switch (err) {
        // `bodyErr` explains malformed framing. It is null when the socket itself failed.
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => |e| return e,
    };
    return response.head.status;
}

/// One JSON-RPC POST. It runs as its own task, which can be canceled inside a blocked socket call.
const Exchange = struct {
    transport: *HttpTransport,
    payload: []const u8,
    response_writer: *std.Io.Writer,
    /// Set once the request has a connection, or has failed to get one.
    connected: std.Io.Event = .unset,
    finished: std.Io.Event = .unset,

    const Error = PostError || error{ SystemResources, Timeout };

    fn run(self: *Exchange) Error!http.Status {
        const client = &self.transport.client;
        defer self.finished.set(client.io);
        defer self.connected.set(client.io);
        return post(client, self.transport.url, self.payload, self.response_writer, .{
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .user_agent = .{ .override = self.transport.user_agent },
            },
            .connected = &self.connected,
        });
    }

    /// Wait for the exchange to finish. The request limit also bounds the connecting step.
    fn wait(
        self: *Exchange,
        io: std.Io,
        connect_limit: std.Io.Timeout,
        request_limit: std.Io.Timeout,
    ) std.Io.Event.WaitTimeoutError!void {
        const connect_first = request_limit == .none or (connect_limit != .none and
            connect_limit.deadline.raw.nanoseconds < request_limit.deadline.raw.nanoseconds);
        try self.connected.waitTimeout(io, if (connect_first) connect_limit else request_limit);
        try self.finished.waitTimeout(io, request_limit);
    }
};

pub const HttpTransport = struct {
    allocator: Allocator,
    client: http.Client,
    url: []const u8,
    user_agent: []const u8,
    /// Limit on one attempt, from connecting to the last byte of the response. Zero sets no limit.
    request_timeout_ms: u32,
    /// Limit on the part of an attempt that connects: DNS, TCP and TLS. Zero sets no limit.
    connection_timeout_ms: u32,
    max_retries: u8,
    retry_delay_ms: u32,
    request_id: std.atomic.Value(u64),
    rate_limiter: ?RateLimiter,

    pub fn init(allocator: Allocator, url: []const u8) !HttpTransport {
        const client = http.Client{ .allocator = allocator, .io = clock.networkIo() };

        return HttpTransport{
            .allocator = allocator,
            .client = client,
            .url = try allocator.dupe(u8, url),
            .user_agent = "Guillotine-Provider/1.0",
            .request_timeout_ms = 30000,
            .connection_timeout_ms = 10000,
            .max_retries = 3,
            .retry_delay_ms = 1000,
            .request_id = std.atomic.Value(u64).init(1),
            .rate_limiter = null,
        };
    }

    pub fn init_with_config(
        allocator: Allocator,
        url: []const u8,
        timeout_ms: u32,
        connection_timeout_ms: u32,
        max_retries: u8,
        retry_delay_ms: u32,
    ) !HttpTransport {
        const client = http.Client{ .allocator = allocator, .io = clock.networkIo() };

        return HttpTransport{
            .allocator = allocator,
            .client = client,
            .url = try allocator.dupe(u8, url),
            .user_agent = "Guillotine-Provider/1.0",
            .request_timeout_ms = timeout_ms,
            .connection_timeout_ms = connection_timeout_ms,
            .max_retries = max_retries,
            .retry_delay_ms = retry_delay_ms,
            .request_id = std.atomic.Value(u64).init(1),
            .rate_limiter = null,
        };
    }

    pub fn init_with_rate_limiter(
        allocator: Allocator,
        url: []const u8,
        timeout_ms: u32,
        connection_timeout_ms: u32,
        max_retries: u8,
        retry_delay_ms: u32,
        rate_limit_per_second: u32,
        burst_size: u32,
    ) !HttpTransport {
        const client = http.Client{ .allocator = allocator, .io = clock.networkIo() };

        const limiter = try RateLimiter.init(.{
            .tokens_per_second = @as(u64, rate_limit_per_second),
            .max_tokens = @as(u64, burst_size),
        });

        return HttpTransport{
            .allocator = allocator,
            .client = client,
            .url = try allocator.dupe(u8, url),
            .user_agent = "Guillotine-Provider/1.0",
            .request_timeout_ms = timeout_ms,
            .connection_timeout_ms = connection_timeout_ms,
            .max_retries = max_retries,
            .retry_delay_ms = retry_delay_ms,
            .request_id = std.atomic.Value(u64).init(1),
            .rate_limiter = limiter,
        };
    }

    pub fn deinit(self: *HttpTransport) void {
        self.client.deinit();
        self.allocator.free(self.url);
    }

    pub fn request(
        self: *HttpTransport,
        method: []const u8,
        params: []const u8,
    ) TransportError!json_rpc.JsonRpcResponse {
        var retries_remaining = self.max_retries;
        var current_retry: u8 = 0;

        while (true) {
            if (self.rate_limiter) |*limiter| {
                limiter.waitAndAcquire() catch return TransportError.Timeout;
            }

            const result = self.request_once(method, params);

            if (result) |response| {
                return response;
            } else |err| switch (err) {
                TransportError.RateLimitExceeded => {
                    if (retries_remaining == 0) {
                        return err;
                    }
                    retries_remaining -= 1;
                    current_retry += 1;
                    const delay_ms = computeBackoffMs(self.retry_delay_ms, current_retry);
                    // A cancelled wait ends the retry loop with the error that caused it.
                    clock.sleep(delay_ms *| std.time.ns_per_ms) catch return err;
                },
                else => {
                    const is_transient = self.is_transient_error(err);
                    if (!is_transient or retries_remaining == 0) {
                        return err;
                    }
                    retries_remaining -= 1;
                    current_retry += 1;
                    const delay_ms = computeBackoffMs(self.retry_delay_ms, current_retry);
                    // A cancelled wait ends the retry loop with the error that caused it.
                    clock.sleep(delay_ms *| std.time.ns_per_ms) catch return err;
                },
            }
        }
    }

    fn request_once(
        self: *HttpTransport,
        method: []const u8,
        params: []const u8,
    ) TransportError!json_rpc.JsonRpcResponse {
        const req = json_rpc.JsonRpcRequest{
            .method = method,
            .params = params,
            .id = self.generate_request_id(),
        };

        const json_payload = req.to_json(self.allocator) catch |err| switch (err) {
            error.OutOfMemory => return TransportError.OutOfMemory,
            error.InvalidRequest, error.InvalidParams => return TransportError.InvalidRequest,
        };
        defer self.allocator.free(json_payload);

        var response_buffer = BoundedAllocatingWriter.init(self.allocator, max_response_bytes);
        defer response_buffer.deinit();

        var exchange: Exchange = .{
            .transport = self,
            .payload = json_payload,
            .response_writer = &response_buffer.writer,
        };
        const status = self.exchange_within_limits(&exchange) catch |err| {
            if (response_buffer.oom) return TransportError.OutOfMemory;
            if (response_buffer.exceeded) return TransportError.InvalidResponse;
            return switch (err) {
                error.ConnectionRefused => TransportError.ConnectionFailed,
                error.Timeout => TransportError.Timeout,
                error.TlsInitializationFailed => TransportError.TlsError,
                error.OutOfMemory => TransportError.OutOfMemory,
                else => TransportError.NetworkError,
            };
        };

        response_buffer.writer.flush() catch {
            return if (response_buffer.oom) TransportError.OutOfMemory else TransportError.InvalidResponse;
        };

        if (status == .too_many_requests) {
            return TransportError.RateLimitExceeded;
        }

        if (status.class() != .success) {
            return TransportError.NetworkError;
        }

        if (response_buffer.written().len > max_response_bytes) return TransportError.InvalidResponse;

        return json_rpc.JsonRpcResponse.from_json(self.allocator, response_buffer.written()) catch |err| switch (err) {
            error.OutOfMemory => TransportError.OutOfMemory,
            else => TransportError.InvalidResponse,
        };
    }

    /// Run `exchange`, and return `error.Timeout` once it passes one of the configured limits.
    fn exchange_within_limits(self: *HttpTransport, exchange: *Exchange) Exchange.Error!http.Status {
        const start = clock.nanoTimestamp();
        const request_limit = limit_after(start, self.request_timeout_ms);
        const connect_limit = limit_after(start, self.connection_timeout_ms);
        const unlimited = request_limit == .none and connect_limit == .none;
        // A single-threaded build has no second thread to watch the clock from.
        if (builtin.single_threaded or unlimited) return exchange.run();

        const io = self.client.io;
        // Another threaded I/O instance can restore SIGIO between requests.
        if (!clock.ensureInterruptHandler()) return error.SystemResources;
        var task = io.concurrent(Exchange.run, .{exchange}) catch return error.SystemResources;
        exchange.wait(io, connect_limit, request_limit) catch |err| {
            _ = clock.ensureInterruptHandler();
            const result = task.cancel(io);
            // The caller itself was canceled: let the retry loop's next sleep see that too.
            if (err == error.Canceled) io.recancel();
            // The exchange can still complete between the limit and the cancelation.
            return result catch return error.Timeout;
        };
        return task.await(io);
    }

    fn limit_after(start: i96, timeout_ms: u32) std.Io.Timeout {
        if (timeout_ms == 0) return .none;
        const end = start + @as(i96, timeout_ms) * std.time.ns_per_ms;
        return .{ .deadline = .{ .raw = .{ .nanoseconds = end }, .clock = .awake } };
    }

    fn is_transient_error(self: *HttpTransport, err: TransportError) bool {
        _ = self;
        return switch (err) {
            TransportError.NetworkError => true,
            TransportError.Timeout => true,
            TransportError.ConnectionFailed => true,
            TransportError.RateLimitExceeded => true,
            TransportError.InvalidResponse => false,
            TransportError.InvalidRequest => false,
            TransportError.OutOfMemory => false,
            TransportError.TlsError => true,
            TransportError.AuthenticationFailed => false,
        };
    }

    fn generate_request_id(self: *HttpTransport) u64 {
        return self.request_id.fetchAdd(1, .monotonic);
    }

    pub fn is_connected(self: HttpTransport) bool {
        _ = self;
        return true; // HTTP is stateless
    }

    pub fn get_type(self: HttpTransport) []const u8 {
        _ = self;
        return "http";
    }
};

test "HttpTransport init with defaults" {
    const allocator = std.testing.allocator;
    const url = "https://mainnet.infura.io/v3/test";

    var transport = try HttpTransport.init(allocator, url);
    defer transport.deinit();

    try std.testing.expectEqualStrings(url, transport.url);
    try std.testing.expectEqual(@as(u32, 30000), transport.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 10000), transport.connection_timeout_ms);
    try std.testing.expectEqual(@as(u8, 3), transport.max_retries);
    try std.testing.expectEqual(@as(u32, 1000), transport.retry_delay_ms);
}

test "HttpTransport init_with_config custom values" {
    const allocator = std.testing.allocator;
    const url = "https://mainnet.infura.io/v3/test";

    var transport = try HttpTransport.init_with_config(
        allocator,
        url,
        60000,
        15000,
        5,
        2000,
    );
    defer transport.deinit();

    try std.testing.expectEqualStrings(url, transport.url);
    try std.testing.expectEqual(@as(u32, 60000), transport.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 15000), transport.connection_timeout_ms);
    try std.testing.expectEqual(@as(u8, 5), transport.max_retries);
    try std.testing.expectEqual(@as(u32, 2000), transport.retry_delay_ms);
}

test "HttpTransport is_transient_error detects transient errors" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init(allocator, url);
    defer transport.deinit();

    try std.testing.expect(transport.is_transient_error(TransportError.NetworkError));
    try std.testing.expect(transport.is_transient_error(TransportError.Timeout));
    try std.testing.expect(transport.is_transient_error(TransportError.ConnectionFailed));
    try std.testing.expect(transport.is_transient_error(TransportError.TlsError));
}

test "HttpTransport is_transient_error detects non-transient errors" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init(allocator, url);
    defer transport.deinit();

    try std.testing.expect(!transport.is_transient_error(TransportError.InvalidResponse));
    try std.testing.expect(!transport.is_transient_error(TransportError.InvalidRequest));
    try std.testing.expect(!transport.is_transient_error(TransportError.OutOfMemory));
    try std.testing.expect(!transport.is_transient_error(TransportError.AuthenticationFailed));
}

test "HttpTransport generate_request_id increments atomically" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init(allocator, url);
    defer transport.deinit();

    const id1 = transport.generate_request_id();
    const id2 = transport.generate_request_id();
    const id3 = transport.generate_request_id();

    try std.testing.expectEqual(@as(u64, 1), id1);
    try std.testing.expectEqual(@as(u64, 2), id2);
    try std.testing.expectEqual(@as(u64, 3), id3);
}

test "HttpTransport exponential backoff calculation" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init_with_config(
        allocator,
        url,
        30000,
        10000,
        5,
        1000,
    );
    defer transport.deinit();

    const base_delay = transport.retry_delay_ms;

    const delay1 = base_delay * (@as(u32, 1) << @as(u5, 0));
    const delay2 = base_delay * (@as(u32, 1) << @as(u5, 1));
    const delay3 = base_delay * (@as(u32, 1) << @as(u5, 2));
    const delay4 = base_delay * (@as(u32, 1) << @as(u5, 3));

    try std.testing.expectEqual(@as(u32, 1000), delay1);
    try std.testing.expectEqual(@as(u32, 2000), delay2);
    try std.testing.expectEqual(@as(u32, 4000), delay3);
    try std.testing.expectEqual(@as(u32, 8000), delay4);
}

test "HttpTransport max_retries zero means no retries" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init_with_config(
        allocator,
        url,
        30000,
        10000,
        0,
        1000,
    );
    defer transport.deinit();

    try std.testing.expectEqual(@as(u8, 0), transport.max_retries);
}

test "HttpTransport connection_timeout_ms configurable" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport1 = try HttpTransport.init(allocator, url);
    defer transport1.deinit();
    try std.testing.expectEqual(@as(u32, 10000), transport1.connection_timeout_ms);

    var transport2 = try HttpTransport.init_with_config(
        allocator,
        url,
        30000,
        5000,
        3,
        1000,
    );
    defer transport2.deinit();
    try std.testing.expectEqual(@as(u32, 5000), transport2.connection_timeout_ms);
}

test "HttpTransport request_timeout_ms configurable" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport1 = try HttpTransport.init(allocator, url);
    defer transport1.deinit();
    try std.testing.expectEqual(@as(u32, 30000), transport1.request_timeout_ms);

    var transport2 = try HttpTransport.init_with_config(
        allocator,
        url,
        60000,
        10000,
        3,
        1000,
    );
    defer transport2.deinit();
    try std.testing.expectEqual(@as(u32, 60000), transport2.request_timeout_ms);
}

test "HttpTransport retry_delay_ms configurable" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport1 = try HttpTransport.init(allocator, url);
    defer transport1.deinit();
    try std.testing.expectEqual(@as(u32, 1000), transport1.retry_delay_ms);

    var transport2 = try HttpTransport.init_with_config(
        allocator,
        url,
        30000,
        10000,
        3,
        500,
    );
    defer transport2.deinit();
    try std.testing.expectEqual(@as(u32, 500), transport2.retry_delay_ms);
}

test "HttpTransport is_connected always returns true" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init(allocator, url);
    defer transport.deinit();

    try std.testing.expect(transport.is_connected());
}

test "HttpTransport get_type returns http" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init(allocator, url);
    defer transport.deinit();

    try std.testing.expectEqualStrings("http", transport.get_type());
}

test "HttpTransport exponential backoff with custom retry delay" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init_with_config(
        allocator,
        url,
        30000,
        10000,
        5,
        2000,
    );
    defer transport.deinit();

    const base_delay = transport.retry_delay_ms;

    const delay1 = base_delay * (@as(u32, 1) << @as(u5, 0));
    const delay2 = base_delay * (@as(u32, 1) << @as(u5, 1));
    const delay3 = base_delay * (@as(u32, 1) << @as(u5, 2));

    try std.testing.expectEqual(@as(u32, 2000), delay1);
    try std.testing.expectEqual(@as(u32, 4000), delay2);
    try std.testing.expectEqual(@as(u32, 8000), delay3);
}

test "HttpTransport high max_retries value" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init_with_config(
        allocator,
        url,
        30000,
        10000,
        10,
        1000,
    );
    defer transport.deinit();

    try std.testing.expectEqual(@as(u8, 10), transport.max_retries);
}

test "HttpTransport all timeout values respect nanosecond conversion" {
    const allocator = std.testing.allocator;
    const url = "https://test.com";

    var transport = try HttpTransport.init_with_config(
        allocator,
        url,
        1000,
        500,
        3,
        100,
    );
    defer transport.deinit();

    try std.testing.expectEqual(@as(u32, 1000), transport.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 500), transport.connection_timeout_ms);
    try std.testing.expectEqual(@as(u32, 100), transport.retry_delay_ms);

    const timeout_ns = @as(u64, transport.request_timeout_ms) * std.time.ns_per_ms;
    const conn_timeout_ns = @as(u64, transport.connection_timeout_ms) * std.time.ns_per_ms;
    const delay_ns = @as(u64, transport.retry_delay_ms) * std.time.ns_per_ms;

    try std.testing.expectEqual(@as(u64, 1000000000), timeout_ns);
    try std.testing.expectEqual(@as(u64, 500000000), conn_timeout_ns);
    try std.testing.expectEqual(@as(u64, 100000000), delay_ns);
}

test "HttpTransport url properly copied" {
    const allocator = std.testing.allocator;
    const original_url = "https://original.com";

    var transport = try HttpTransport.init(allocator, original_url);
    defer transport.deinit();

    try std.testing.expectEqualStrings(original_url, transport.url);

    try std.testing.expect(transport.url.ptr != original_url.ptr);
}

test "HttpTransport init with rate limiter" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
        10,
        20,
    );
    defer transport.deinit();

    try std.testing.expect(transport.rate_limiter != null);
    if (transport.rate_limiter) |limiter| {
        try std.testing.expectEqual(@as(u64, 10), limiter.tokens_per_second);
        try std.testing.expectEqual(@as(u64, 20), limiter.max_tokens);
    }
}

test "HttpTransport rate limiter blocks excessive requests" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        0,
        1000,
        5,
        5,
    );
    defer transport.deinit();

    if (transport.rate_limiter) |*limiter| {
        var i: u32 = 0;
        while (i < 5) : (i += 1) {
            try std.testing.expect(limiter.tryAcquire());
        }
        try std.testing.expect(!limiter.tryAcquire());
    }
}

test "HttpTransport 429 status code detection" {
    const status: http.Status = .too_many_requests;
    try std.testing.expectEqual(@as(u16, 429), @backingInt(status));
}

test "HttpTransport transient error classification includes rate limit" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init(allocator, "https://test.com");
    defer transport.deinit();

    try std.testing.expect(transport.is_transient_error(TransportError.RateLimitExceeded));
    try std.testing.expect(transport.is_transient_error(TransportError.NetworkError));
    try std.testing.expect(transport.is_transient_error(TransportError.Timeout));
    try std.testing.expect(!transport.is_transient_error(TransportError.InvalidRequest));
}

test "HttpTransport burst capacity allows initial spike" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
        5,
        15,
    );
    defer transport.deinit();

    if (transport.rate_limiter) |*limiter| {
        var i: u32 = 0;
        while (i < 15) : (i += 1) {
            try std.testing.expect(limiter.tryAcquire());
        }
        try std.testing.expect(!limiter.tryAcquire());
    }
}

test "HttpTransport rate limiter respects max tokens" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
        100,
        10,
    );
    defer transport.deinit();

    if (transport.rate_limiter) |*limiter| {
        // A full second of refill is due; the bucket stays at its burst size.
        limiter.last_refill -= std.time.ns_per_s;
        try std.testing.expectEqual(@as(u64, 10), limiter.getAvailableTokens());
    }
}

test "HttpTransport with zero rate limit rejected" {
    const allocator = std.testing.allocator;

    const result = HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
        0,
        10,
    );

    try std.testing.expectError(error.InvalidConfiguration, result);
}

test "HttpTransport with zero burst size rejected" {
    const allocator = std.testing.allocator;

    const result = HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
        10,
        0,
    );

    try std.testing.expectError(error.InvalidConfiguration, result);
}

test "HttpTransport rate limiter per-host isolation" {
    const allocator = std.testing.allocator;

    var transport1 = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://host1.com",
        30000,
        10000,
        3,
        1000,
        10,
        5,
    );
    defer transport1.deinit();

    var transport2 = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://host2.com",
        30000,
        10000,
        3,
        1000,
        10,
        5,
    );
    defer transport2.deinit();

    if (transport1.rate_limiter) |*limiter1| {
        if (transport2.rate_limiter) |*limiter2| {
            var i: u32 = 0;
            while (i < 5) : (i += 1) {
                try std.testing.expect(limiter1.tryAcquire());
            }

            try std.testing.expect(limiter2.tryAcquire());
            try std.testing.expect(limiter2.tryAcquire());
        }
    }
}

test "HttpTransport high burst rate" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
        100,
        100,
    );
    defer transport.deinit();

    if (transport.rate_limiter) |*limiter| {
        var i: u32 = 0;
        while (i < 100) : (i += 1) {
            try std.testing.expect(limiter.tryAcquire());
        }
        try std.testing.expect(!limiter.tryAcquire());
    }
}

test "HttpTransport rate limiter refills over time" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
        10,
        5,
    );
    defer transport.deinit();

    if (transport.rate_limiter) |*limiter| {
        var i: u32 = 0;
        while (i < 5) : (i += 1) {
            try std.testing.expect(limiter.tryAcquire());
        }
        try std.testing.expect(!limiter.tryAcquire());

        // Half a second of refill is due: 5 tokens at 10 per second.
        limiter.last_refill -= std.time.ns_per_s / 2;

        var refilled: u32 = 0;
        while (limiter.tryAcquire()) {
            refilled += 1;
        }
        try std.testing.expect(refilled >= 5);
    }
}

test "HttpTransport fractional token accumulation" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
        2,
        10,
    );
    defer transport.deinit();

    if (transport.rate_limiter) |*limiter| {
        var i: u32 = 0;
        while (i < 10) : (i += 1) {
            try limiter.acquire();
        }

        // Half a second of refill is due: exactly one token, plus at most `late`
        // more for real time that passes while the test runs.
        const start = clock.nanoTimestamp();
        limiter.last_refill -= std.time.ns_per_s / 2;

        var refilled: u64 = 0;
        while (limiter.tryAcquire()) refilled += 1;
        const late: u64 = @intCast(@divFloor((clock.nanoTimestamp() - start) * 2, std.time.ns_per_s) + 1);
        try std.testing.expect(refilled >= 1);
        try std.testing.expect(refilled <= 1 + late);
    }
}

test "HttpTransport concurrent rate limiting" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_rate_limiter(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
        50,
        100,
    );
    defer transport.deinit();

    const ThreadContext = struct {
        limiter: *RateLimiter,
        success_count: *std.atomic.Value(u32),
        /// Non-zero when a worker's sleep failed; holds the error's integer value.
        sleep_error: *std.atomic.Value(u16),

        fn worker(ctx: *@This()) void {
            var i: u32 = 0;
            while (i < 10) : (i += 1) {
                if (ctx.limiter.tryAcquire()) {
                    _ = ctx.success_count.fetchAdd(1, .monotonic);
                }
                clock.sleep(5 * std.time.ns_per_ms) catch |err| {
                    ctx.sleep_error.store(@intFromError(err), .monotonic);
                    return;
                };
            }
        }
    };

    if (transport.rate_limiter) |*limiter| {
        var success_count = std.atomic.Value(u32).init(0);
        var sleep_error = std.atomic.Value(u16).init(0);
        var context = ThreadContext{
            .limiter = limiter,
            .success_count = &success_count,
            .sleep_error = &sleep_error,
        };

        const thread1 = try std.Thread.spawn(.{}, ThreadContext.worker, .{&context});
        const thread2 = try std.Thread.spawn(.{}, ThreadContext.worker, .{&context});

        thread1.join();
        thread2.join();
        try std.testing.expectEqual(@as(u16, 0), sleep_error.load(.monotonic));

        const final_count = success_count.load(.monotonic);
        try std.testing.expect(final_count > 0);
        try std.testing.expect(final_count <= 100);
    }
}

test "HttpTransport default init has no rate limiter" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init(allocator, "https://test.com");
    defer transport.deinit();

    try std.testing.expect(transport.rate_limiter == null);
}

test "HttpTransport init_with_config has no rate limiter" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_config(
        allocator,
        "https://test.com",
        30000,
        10000,
        3,
        1000,
    );
    defer transport.deinit();

    try std.testing.expect(transport.rate_limiter == null);
}

test "HttpTransport request reports a URL it cannot parse as a network error, without retrying" {
    const allocator = std.testing.allocator;
    var transport = try HttpTransport.init_with_config(allocator, "not a url", 10, 10, 0, 0);
    defer transport.deinit();

    try std.testing.expectError(TransportError.NetworkError, transport.request("eth_chainId", "[]"));
    // One request was attempted: the id counter advanced once.
    try std.testing.expectEqual(@as(u64, 2), transport.request_id.load(.monotonic));
}

test "BoundedAllocatingWriter lends reader space and keeps every byte up to its ceiling" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x8200);
    const random = prng.random();
    for (0..64) |_| {
        const max = random.intRangeAtMost(usize, 1, 40_000);
        var bounded = BoundedAllocatingWriter.init(allocator, max);
        defer bounded.deinit();
        var expected = std.ArrayList(u8).empty;
        defer expected.deinit(allocator);
        while (expected.items.len < max) {
            var chunk: [3000]u8 = undefined;
            const n = @min(random.intRangeAtMost(usize, 1, chunk.len), max - expected.items.len);
            random.bytes(chunk[0..n]);
            if (random.boolean()) {
                try bounded.writer.writeAll(chunk[0..n]);
            } else {
                const space = try bounded.writer.writableSliceGreedyPreserve(@min(n, bounded.writer.end), n);
                @memcpy(space[0..n], chunk[0..n]);
                bounded.writer.advance(n);
            }
            try expected.appendSlice(allocator, chunk[0..n]);
        }
        try bounded.writer.flush();
        try std.testing.expectEqualSlices(u8, expected.items, bounded.written());
        try std.testing.expect(!bounded.exceeded);

        // One byte over the ceiling is refused at the flush and never reaches the heap.
        const space = try bounded.writer.writableSliceGreedy(1);
        space[0] = 0;
        bounded.writer.advance(1);
        try std.testing.expectError(error.WriteFailed, bounded.writer.flush());
        try std.testing.expect(bounded.exceeded);
        try std.testing.expectEqual(max, bounded.written().len);
    }
}
