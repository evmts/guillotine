//! JSON-RPC clients against loopback servers that stall or break off.

const std = @import("std");
const posix = std.posix;
const clock = @import("clock.zig");
const Provider = @import("provider.zig").Provider;
const HttpTransport = @import("transport/http_simple.zig").HttpTransport;

const answer = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x2a\"}";
const head = std.fmt.comptimePrint(
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n",
    .{answer.len},
);

/// How long the server waits for its client. A client that ignores its limits then sees the
/// connection close, which fails the test instead of hanging it.
const patience_ms = 5000;

/// What the server does with one connection before it waits for the client to close it.
const Reply = struct {
    delay_ms: u32 = 0,
    text: []const u8 = "",
    /// Keep sending one byte at a time, so no single read ever waits long.
    drip: bool = false,
    /// Reset the connection once the client has had time to read `text`.
    reset: bool = false,
};

const Server = struct {
    listener: std.Io.net.Server,
    replies: []const Reply,
    failure: ?anyerror = null,

    fn listen(replies: []const Reply) !Server {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{ .listener = try address.listen(clock.io(), .{}), .replies = replies };
    }

    fn url(self: *const Server, buf: []u8, scheme: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}://127.0.0.1:{d}", .{ scheme, self.listener.socket.address.getPort() });
    }

    fn run(self: *Server) void {
        for (self.replies) |reply| self.serve(reply) catch |err| {
            self.failure = err;
            return;
        };
    }

    fn serve(self: *Server, reply: Reply) !void {
        const io = clock.io();
        if (!try readable(self.listener.socket.handle, patience_ms)) return error.NoConnection;
        const stream = try self.listener.accept(io);
        defer stream.close(io);
        try clock.sleep(@as(u64, reply.delay_ms) * std.time.ns_per_ms);
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll(reply.text);
        if (reply.reset) {
            try clock.sleep(200 * std.time.ns_per_ms);
            const abort: posix.linger = .{ .onoff = 1, .linger = 0 };
            return posix.setsockopt(stream.socket.handle, posix.SOL.SOCKET, posix.SO.LINGER, std.mem.asBytes(&abort));
        }

        const give_up = clock.milliTimestamp() + patience_ms;
        while (clock.milliTimestamp() < give_up) {
            if (try readable(stream.socket.handle, 20)) {
                var buf: [1024]u8 = undefined;
                const n = posix.read(stream.socket.handle, &buf) catch |err| switch (err) {
                    error.ConnectionResetByPeer => return,
                    else => return err,
                };
                if (n == 0) return;
            } else if (reply.drip) {
                // The client may close between the poll and this write.
                writer.interface.writeAll(" ") catch return;
            }
        }
    }

    fn readable(fd: posix.fd_t, timeout_ms: i32) !bool {
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        return try posix.poll(&fds, timeout_ms) != 0;
    }
};

const Options = struct {
    scheme: []const u8 = "http",
    connect_ms: u32 = 60_000,
    request_ms: u32 = 60_000,
    retries: u8 = 0,
};

/// Send one request to a server giving `replies`. Returns how long the request took.
fn roundTrip(options: Options, replies: []const Reply) !i64 {
    const allocator = std.testing.allocator;
    const io = clock.io();
    var server = try Server.listen(replies);
    defer server.listener.deinit(io);
    var url: [64]u8 = undefined;
    var transport = try HttpTransport.init_with_config(
        allocator,
        try server.url(&url, options.scheme),
        options.request_ms,
        options.connect_ms,
        options.retries,
        1,
    );
    defer transport.deinit();

    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    const start = clock.milliTimestamp();
    const result = transport.request("eth_chainId", "[]");
    const elapsed = clock.milliTimestamp() - start;
    thread.join();

    const response = result catch |err| {
        // The limit must have ended the request, not the server running out of patience.
        try std.testing.expect(elapsed < patience_ms - 1000);
        try std.testing.expectEqual(null, server.failure);
        return err;
    };
    defer response.deinit(allocator);
    try std.testing.expectEqual(null, server.failure);
    return elapsed;
}

test "HttpTransport request timeout ends a response that never starts" {
    try std.testing.expectError(error.Timeout, roundTrip(.{ .request_ms = 200 }, &.{.{}}));
}

test "HttpTransport request timeout ends a response that stops in its body" {
    const partial = head ++ answer[0..10];
    try std.testing.expectError(error.Timeout, roundTrip(.{ .request_ms = 200 }, &.{.{ .text = partial }}));
}

test "HttpTransport request timeout covers the whole response, not each read" {
    const long = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 100000\r\n\r\n";
    const replies = [_]Reply{.{ .text = long, .drip = true }};
    try std.testing.expectError(error.Timeout, roundTrip(.{ .request_ms = 300 }, &replies));
}

test "HttpTransport connect timeout ends a TLS handshake that never completes" {
    const options: Options = .{ .scheme = "https", .connect_ms = 1500 };
    try std.testing.expectError(error.Timeout, roundTrip(options, &.{.{}}));
}

test "HttpTransport connect timeout does not limit the response" {
    const options: Options = .{ .connect_ms = 500 };
    const elapsed = try roundTrip(options, &.{.{ .delay_ms = 800, .text = head ++ answer }});
    try std.testing.expect(elapsed >= 800);
}

test "HttpTransport retries after a timeout" {
    const replies = [_]Reply{ .{}, .{ .text = head ++ answer } };
    const elapsed = try roundTrip(.{ .request_ms = 1000, .retries = 1 }, &replies);
    try std.testing.expect(elapsed >= 1000 and elapsed < patience_ms - 1000);
}

test "HttpTransport timeout of zero sets no limit" {
    const options: Options = .{ .connect_ms = 0, .request_ms = 0 };
    const elapsed = try roundTrip(options, &.{.{ .delay_ms = 300, .text = head ++ answer }});
    try std.testing.expect(elapsed >= 300);
}

test "HttpTransport timeout survives SIGIO returning to its default action" {
    if (comptime !clock.has_sigio) return;
    // Creating the shared instance installs its handler, so that has to happen first.
    _ = clock.networkIo();
    // What `deinit` of an older `std.Io.Threaded` then does.
    const default: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var previous: posix.Sigaction = undefined;
    posix.sigaction(.IO, &default, &previous);
    defer posix.sigaction(.IO, &previous, null);
    try std.testing.expectError(error.Timeout, roundTrip(.{ .request_ms = 200 }, &.{.{}}));
}

test "HttpTransport request ends without a retry when its caller is canceled" {
    const io = clock.networkIo();
    var server = try Server.listen(&.{.{}});
    defer server.listener.deinit(io);
    var url: [64]u8 = undefined;
    const endpoint = try server.url(&url, "http");
    var transport = try HttpTransport.init_with_config(std.testing.allocator, endpoint, 60_000, 60_000, 3, 1);
    defer transport.deinit();

    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    const start = clock.milliTimestamp();
    var task = try io.concurrent(HttpTransport.request, .{ &transport, "eth_chainId", "[]" });
    try clock.sleep(200 * std.time.ns_per_ms);
    const result = task.cancel(io);
    const elapsed = clock.milliTimestamp() - start;
    thread.join();
    try std.testing.expectError(error.Timeout, result);
    try std.testing.expect(elapsed < patience_ms - 1000);
    // A second attempt would have taken another request id.
    try std.testing.expectEqual(@as(u64, 2), transport.request_id.load(.monotonic));
}

const broken_off = [_]Reply{.{ .text = head ++ answer[0..10], .reset = true }};

test "HttpTransport reports a connection reset in the middle of a body" {
    try std.testing.expectError(error.NetworkError, roundTrip(.{}, &broken_off));
}

test "Provider reports a connection reset in the middle of a body" {
    var server = try Server.listen(&broken_off);
    defer server.listener.deinit(clock.io());
    var url: [64]u8 = undefined;
    var provider = try Provider.init(std.testing.allocator, try server.url(&url, "http"));
    defer provider.deinit();

    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    const result = provider.request("eth_chainId", null);
    thread.join();
    try std.testing.expectEqual(null, server.failure);
    try std.testing.expectError(error.JsonRpcError, result);
}

test "HttpTransport refuses timed requests under a restarting host SIGIO handler" {
    if (comptime !clock.has_sigio) return;
    const Host = struct {
        fn handler(_: posix.SIG) callconv(.c) void {}
    };
    const restart: posix.Sigaction = .{
        .handler = .{ .handler = Host.handler },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    var previous: posix.Sigaction = undefined;
    posix.sigaction(.IO, &restart, &previous);
    defer posix.sigaction(.IO, &previous, null);
    const io = clock.io();
    var server = try Server.listen(&.{});
    defer server.listener.deinit(io);
    var url: [64]u8 = undefined;
    const endpoint = try server.url(&url, "http");
    var client = try HttpTransport.init_with_config(std.testing.allocator, endpoint, 200, 200, 0, 0);
    defer client.deinit();
    try std.testing.expect(!clock.ensureInterruptHandler());
    try std.testing.expectError(error.NetworkError, client.request("eth_chainId", "[]"));
    var after: posix.Sigaction = undefined;
    posix.sigaction(.IO, null, &after);
    try std.testing.expect(after.handler.handler == Host.handler);
    try std.testing.expect(after.flags & posix.SA.RESTART != 0);
}
