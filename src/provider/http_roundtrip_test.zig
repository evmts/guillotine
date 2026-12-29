//! Round trips of the JSON-RPC clients against a loopback HTTP server.

const std = @import("std");
const clock = @import("clock.zig");
const Address = @import("voltaire").Address;
const Provider = @import("provider.zig").Provider;
const HttpTransport = @import("transport/http_simple.zig").HttpTransport;

/// Answers one connection per entry of `responses`, in order, and keeps each request body.
const Server = struct {
    listener: std.Io.net.Server,
    responses: []const []const u8,
    bodies: [8][512]u8 = undefined,
    lens: [8]usize = @splat(0),
    failure: ?anyerror = null,

    fn run(self: *Server) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *Server) !void {
        const io = clock.io();
        for (self.responses, 0..) |response, i| {
            const stream = try self.listener.accept(io);
            defer stream.close(io);
            var in: [2048]u8 = undefined;
            var reader = stream.reader(io, &in);
            var len: usize = 0;
            while (true) {
                const line = std.mem.trim(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
                if (line.len == 0) break;
                const name = "content-length:";
                if (std.ascii.startsWithIgnoreCase(line, name)) {
                    len = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " "), 10);
                }
            }
            try reader.interface.readSliceAll(self.bodies[i][0..len]);
            self.lens[i] = len;
            var out: [2048]u8 = undefined;
            var writer = stream.writer(io, &out);
            try writer.interface.writeAll(response);
            try writer.interface.flush();
        }
    }

    fn body(self: *const Server, i: usize) []const u8 {
        return self.bodies[i][0..self.lens[i]];
    }
};

const head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n";

fn plain(comptime json: []const u8) []const u8 {
    return std.fmt.comptimePrint(head ++ "Content-Length: {d}\r\n\r\n{s}", .{ json.len, json });
}

const block_hash = "0x" ++ @as([64]u8, @splat('a'));
/// A block as a node returns it: far more members than `Block` keeps.
const block_json =
    \\{"jsonrpc":"2.0","id":1,"result":{"parentHash":"0x00","hash":"
++ block_hash ++
    \\","number":"0x7b","timestamp":"0x65","miner":"0x00","gasLimit":"0x1c9c380","transactions":[],"withdrawals":[]}}
;

test "Provider reads blocks, calls, codes and reverts from an HTTP node" {
    const allocator = std.testing.allocator;
    const io = clock.io();
    const chunked = head ++ "Transfer-Encoding: chunked\r\n\r\n" ++
        std.fmt.comptimePrint("{x}\r\n{s}\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{
            40, block_json[0..40], block_json.len - 40, block_json[40..],
        });
    const gzip = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x03\xab\x56\xca\x2a\xce\xcf\x2b\x2a\x48\x56\xb2\x52\x32\xd2\x33\x50\xd2\x51\xca\x4c\x51\xb2\x32\xd4\x51\x2a\x4a\x2d\x2e\xcd\x29\x01\x8a\x1a\x54\x18\x1a\x28\xd5\x02\x00\x1a\xd5\xbe\x45\x28\x00\x00\x00";
    // The server sends an unsolicited Zstandard frame. Zig 0.17.1 rejects it
    // before decoding because the provider never offered this encoding.
    const json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x2b\"}";
    const zstd = "\x28\xb5\x2f\xfd\x20" ++ [_]u8{ json.len, @truncate(@as(u16, json.len * 8 + 1)), json.len >> 5, 0 } ++ json;
    const responses = [_][]const u8{
        plain(block_json),
        chunked,
        plain("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x2a00\"}"),
        // geth's answer to a reverting eth_call.
        plain("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":3,\"message\":\"execution reverted\",\"data\":\"0x08c379a0\"}}"),
        head ++ std.fmt.comptimePrint("Content-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{gzip.len}) ++ gzip,
        plain("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"hash\":null,\"number\":\"0x1\",\"timestamp\":\"0x1\"}}"),
        head ++ std.fmt.comptimePrint("Content-Encoding: zstd\r\nContent-Length: {d}\r\n\r\n", .{zstd.len}) ++ zstd,
    };
    const loopback = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = Server{ .listener = try loopback.listen(io, .{}), .responses = &responses };
    defer server.listener.deinit(io);
    var url: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{server.listener.socket.address.getPort()});
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    {
        defer thread.join();
        var provider = try Provider.init(allocator, endpoint);
        defer provider.deinit();

        const block = try provider.getBlockByNumber(123, false);
        defer block.deinit(allocator);
        try std.testing.expectEqualStrings(block_hash, block.hash);
        try std.testing.expectEqual(@as(u64, 123), block.number);
        try std.testing.expectEqual(@as(u64, 101), block.timestamp);

        const tagged = try provider.getBlockByTag("latest", false);
        defer tagged.deinit(allocator);
        try std.testing.expectEqualStrings(block_hash, tagged.hash);

        const from = Address{ .bytes = @splat(0x11) };
        const to = Address{ .bytes = @splat(0x22) };
        const output = try provider.call(from, to, 21_000, 7, 9, &.{ 0xab, 0xcd }, "latest");
        defer allocator.free(output);
        try std.testing.expectEqualSlices(u8, &.{ 0x2a, 0x00 }, output);

        try std.testing.expectError(error.JsonRpcError, provider.call(null, to, null, null, null, &.{}, "latest"));

        try std.testing.expectEqual(@as(u64, 16), try provider.getBlockNumber());
        // A pending block has no hash, which `Block` cannot represent.
        try std.testing.expectError(error.InvalidResponse, provider.getBlockByTag("pending", false));
        try std.testing.expectError(error.JsonRpcError, provider.getBlockNumber());
    }
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"eth_getBlockByNumber","params":["0x7b",false],"id":1}
    , server.body(0));
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"eth_call\",\"params\":[{" ++
        "\"from\":\"0x1111111111111111111111111111111111111111\"," ++
        "\"to\":\"0x2222222222222222222222222222222222222222\"," ++
        "\"gas\":\"0x5208\",\"gasPrice\":\"0x7\",\"value\":\"0x9\",\"data\":\"0xabcd\"},\"latest\"],\"id\":1}", server.body(2));
}

test "Provider reports a node error with multiline details and recovers on the next request" {
    const io = clock.io();
    const responses = [_][]const u8{
        plain(
            \\{"jsonrpc":"2.0","id":1,"error":{"code":-32042,
            \\ "message":"node-marker\r\nsecond-line","data":"detail-marker"}}
        ),
        plain(
            \\{"jsonrpc":"2.0","id":1,"result":"0x2a"}
        ),
    };
    const loopback = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = Server{ .listener = try loopback.listen(io, .{}), .responses = &responses };
    defer server.listener.deinit(io);
    var url: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{server.listener.socket.address.getPort()});
    var provider = try Provider.init(std.testing.allocator, endpoint);
    defer provider.deinit();
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    const first = provider.getBlockNumber();
    const second = provider.getBlockNumber();
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectError(error.JsonRpcError, first);
    try std.testing.expectEqual(@as(u64, 42), try second);
}

const code_len = 24_576;
/// Too large to arrive in the client's 8 KiB socket buffer together with the response head.
const code_hex = "0x" ++ @as([2 * code_len]u8, @splat('5'));
const code_response = plain("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"" ++ code_hex ++ "\"}");

test "Provider reads an HTTP response larger than the socket buffer" {
    const allocator = std.testing.allocator;
    const io = clock.io();
    const loopback = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = Server{ .listener = try loopback.listen(io, .{}), .responses = &.{code_response} };
    defer server.listener.deinit(io);
    var url: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{server.listener.socket.address.getPort()});
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    {
        defer thread.join();
        var provider = try Provider.init(allocator, endpoint);
        defer provider.deinit();
        const code = try provider.getCode(.{ .bytes = @splat(0x22) }, "latest");
        defer allocator.free(code);
        try std.testing.expectEqualSlices(u8, &@as([code_len]u8, @splat(0x55)), code);
    }
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
}

test "HttpTransport reads an HTTP response larger than the socket buffer" {
    const allocator = std.testing.allocator;
    const io = clock.io();
    const loopback = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = Server{ .listener = try loopback.listen(io, .{}), .responses = &.{code_response} };
    defer server.listener.deinit(io);
    var url: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}", .{server.listener.socket.address.getPort()});
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    {
        defer thread.join();
        var transport = try HttpTransport.init(allocator, endpoint);
        defer transport.deinit();
        const response = try transport.request("eth_getCode", "[]");
        defer response.deinit(allocator);
        try std.testing.expectEqualStrings("\"" ++ code_hex ++ "\"", response.result.?);
    }
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
}
