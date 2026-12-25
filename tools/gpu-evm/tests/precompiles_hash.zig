//! SHA-256 and BLAKE2F against std.crypto and the EIP-152 vectors, RIPEMD-160 against OpenSSL.
const std = @import("std");
const h = @import("precompiles_harness.zig");
const Harness = h.Harness;
const Call = h.Call;

/// The test messages: byte i of the message with n bytes is (i * 167 + n * 13) & 255.
fn message(arena: std.mem.Allocator, n: usize) ![]u8 {
    const out = try arena.alloc(u8, n);
    for (out, 0..) |*byte, i| byte.* = @truncate(i * 167 + n * 13);
    return out;
}
fn words(n: usize) u32 {
    return @intCast((n + 31) / 32);
}

test "SHA-256 of every length up to 300 bytes and of long messages" {
    var harness = try Harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var calls: [310]Call = undefined;
    for (&calls, 0..) |*call, i| {
        const n = if (i < 301) i else (i - 300) * 9001;
        call.* = .{ .id = 2, .input = try message(arena, n), .gas = 60 + 12 * words(n) };
    }
    for ([_]bool{ false, true }) |heavy| {
        const got = try harness.run(arena, .{ .heavy = heavy }, &calls);
        for (calls, got) |call, result| {
            var want: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(call.input, &want, .{});
            try h.expect(call, result, .success, call.gas, &want);
        }
    }
}

test "RIPEMD-160 of every length up to 130 bytes" {
    var harness = try Harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var calls: [ripemd_digests.len]Call = undefined;
    for (&calls, 0..) |*call, n| call.* = .{ .id = 3, .input = try message(arena, n), .gas = 600 + 120 * words(n) };
    const got = try harness.run(arena, .{ .heavy = false }, &calls);
    for (calls, got, ripemd_digests) |call, result, digest| {
        const want = try std.mem.concat(arena, u8, &.{ &@as([12]u8, @splat(0)), try h.hex(arena, digest) });
        try h.expect(call, result, .success, call.gas, want);
    }
}

test "hash precompiles fail with one gas less than the cost" {
    var harness = try Harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lengths = [_]usize{ 0, 1, 31, 32, 33, 64, 65, 1000 };
    var calls: [2 * lengths.len]Call = undefined;
    for (lengths, 0..) |n, i| {
        const input = try message(arena, n);
        calls[2 * i] = .{ .id = 2, .input = input, .gas = 60 + 12 * words(n) - 1 };
        calls[2 * i + 1] = .{ .id = 3, .input = input, .gas = 600 + 120 * words(n) - 1 };
    }
    const got = try harness.run(arena, .{ .heavy = false }, &calls);
    for (calls, got) |call, result| try h.expect(call, result, .out_of_gas, call.gas, &.{});
}

/// Fractional parts of the square roots of the first eight primes.
const blake_iv = [8]u64{
    0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
    0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
};

/// The compression function as written in RFC 7693 with a free number of rounds.
fn compress(input: *const [213]u8) [64]u8 {
    const sigma = [10][16]u8{
        .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
        .{ 14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3 },
        .{ 11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4 },
        .{ 7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8 },
        .{ 9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13 },
        .{ 2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9 },
        .{ 12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11 },
        .{ 13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10 },
        .{ 6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5 },
        .{ 10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0 },
    };
    const iv = blake_iv;
    var state: [8]u64 = undefined;
    var m: [16]u64 = undefined;
    for (&state, 0..) |*x, i| x.* = std.mem.readInt(u64, input[4 + 8 * i ..][0..8], .little);
    for (&m, 0..) |*x, i| x.* = std.mem.readInt(u64, input[68 + 8 * i ..][0..8], .little);
    var v: [16]u64 = undefined;
    @memcpy(v[0..8], &state);
    @memcpy(v[8..], &iv);
    v[12] ^= std.mem.readInt(u64, input[196..204], .little);
    v[13] ^= std.mem.readInt(u64, input[204..212], .little);
    if (input[212] == 1) v[14] = ~v[14];
    const lanes = [8][4]u8{
        .{ 0, 4, 8, 12 },  .{ 1, 5, 9, 13 },  .{ 2, 6, 10, 14 }, .{ 3, 7, 11, 15 },
        .{ 0, 5, 10, 15 }, .{ 1, 6, 11, 12 }, .{ 2, 7, 8, 13 },  .{ 3, 4, 9, 14 },
    };
    for (0..std.mem.readInt(u32, input[0..4], .big)) |round| {
        for (lanes, 0..) |lane, i| {
            const a, const b, const c, const d = lane;
            const s = sigma[round % 10];
            v[a] = v[a] +% v[b] +% m[s[2 * i]];
            v[d] = std.math.rotr(u64, v[d] ^ v[a], 32);
            v[c] = v[c] +% v[d];
            v[b] = std.math.rotr(u64, v[b] ^ v[c], 24);
            v[a] = v[a] +% v[b] +% m[s[2 * i + 1]];
            v[d] = std.math.rotr(u64, v[d] ^ v[a], 16);
            v[c] = v[c] +% v[d];
            v[b] = std.math.rotr(u64, v[b] ^ v[c], 63);
        }
    }
    var out: [64]u8 = undefined;
    for (0..8) |i| std.mem.writeInt(u64, out[8 * i ..][0..8], state[i] ^ v[i] ^ v[i + 8], .little);
    return out;
}

/// The EIP-152 input that hashes `text` (at most 128 bytes) with BLAKE2b-512.
fn blakeInput(text: []const u8) [213]u8 {
    var input: [213]u8 = @splat(0);
    input[3] = 12;
    const iv = blake_iv;
    for (iv, 0..) |word, i| {
        const parameter: u64 = if (i == 0) 0x01010040 else 0;
        std.mem.writeInt(u64, input[4 + 8 * i ..][0..8], word ^ parameter, .little);
    }
    @memcpy(input[68..][0..text.len], text);
    std.mem.writeInt(u64, input[196..204], text.len, .little);
    input[212] = 1;
    return input;
}

test "BLAKE2F hashes one-block messages like std.crypto" {
    var harness = try Harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var calls: [129]Call = undefined;
    for (&calls, 0..) |*call, n| {
        const input = blakeInput(try message(arena, n));
        call.* = .{ .id = 9, .input = try arena.dupe(u8, &input), .gas = 12 };
    }
    const got = try harness.run(arena, .{ .heavy = false }, &calls);
    for (calls, got, 0..) |call, result, n| {
        var want: [64]u8 = undefined;
        std.crypto.hash.blake2.Blake2b512.hash(try message(arena, n), &want, .{});
        try h.expect(call, result, .success, 12, &want);
    }
}

test "BLAKE2F with random states, any number of rounds and slices" {
    var harness = try Harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(0x626c616b65);
    const r = prng.random();
    var calls: [1024]Call = undefined;
    for (&calls, 0..) |*call, i| {
        const input = try arena.alloc(u8, 213);
        r.bytes(input);
        std.mem.writeInt(u32, input[0..4], @intCast(if (i < 64) i else r.uintLessThan(u32, 2000)), .big);
        input[212] = @intFromBool(r.boolean());
        call.* = .{ .id = 9, .input = input, .gas = 5000 };
    }
    for ([_]u32{ 0, 1, 800, 100_000 }) |slice| {
        const got = try harness.run(arena, .{ .heavy = false, .slice = slice, .threads = 256 }, &calls);
        for (calls, got) |call, result| {
            const rounds = std.mem.readInt(u32, call.input[0..4], .big);
            const want = compress(call.input[0..213]);
            try h.expect(call, result, .success, rounds, &want);
            if (slice == 1) try std.testing.expectEqual(@max(rounds, 1), result.slices);
        }
    }
}

test "BLAKE2F rejects a wrong length, a wrong final flag and too little gas" {
    var harness = try Harness.init();
    defer harness.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input: [214]u8 = @splat(0);
    input[3] = 12;
    var bad = input;
    bad[212] = 2;
    var huge = input;
    @memset(huge[0..4], 0xff);
    const Case = struct { call: Call, status: h.Status };
    const cases = [_]Case{
        .{ .call = .{ .id = 9, .input = &.{} }, .status = .precompile },
        .{ .call = .{ .id = 9, .input = input[0..212] }, .status = .precompile },
        .{ .call = .{ .id = 9, .input = &input }, .status = .precompile },
        .{ .call = .{ .id = 9, .input = bad[0..213] }, .status = .precompile },
        .{ .call = .{ .id = 9, .input = input[0..213], .gas = 11 }, .status = .out_of_gas },
        .{ .call = .{ .id = 9, .input = huge[0..213], .gas = 0xfffffffe }, .status = .out_of_gas },
        // More rounds than one dispatch may hold: precompile_run refuses the call.
        .{ .call = .{ .id = 9, .input = huge[0..213], .gas = 0xffffffff }, .status = .unsupported_precompile },
    };
    for (cases) |case| {
        const got = try harness.run(arena, .{ .heavy = false }, &.{case.call});
        try std.testing.expectEqual(case.status, got[0].status);
        try std.testing.expectEqual(0, got[0].output.len);
        try std.testing.expectEqual(case.call.gas, got[0].gas);
    }
}

/// RIPEMD-160 of the test messages with 0, 1, 2, ... bytes, computed by OpenSSL.
const ripemd_digests = [_]*const [40]u8{
    "9c1185a5c5e9fc54612808977ee8f548b2258d31",
    "011348d89b8bfe8b016dc36264aa3ed0cb7841ec",
    "c8421a27d78df7de2b11d84a143d4b3cd5da7061",
    "b4f54d5b54690e2d783180d23ad16c52f94fc016",
    "317760d2c62fe06518ad69866aa0bd08968d63ba",
    "1f2eaca942f219abe5c7f2cabd1ed5b886259793",
    "9d3385ec8f5ada13f1069801a82cb66dd837f442",
    "1dabc5d63a5d007192fcac2978b52f039ac13ef7",
    "9ee6da879ea7a6b7cd0ed169a942af1282d5b7a1",
    "fcaa2bc4d423870826069503fbc07af4b6dca3f8",
    "53c15d18aa3fa0174d7338c4878243f8d75f263a",
    "d02ac80119ac19b90270ac28e43445adb24c646c",
    "b27483cad0a7ea5837fc642a7dd2783e9dccb722",
    "a5e72045439c527eb8bf1a74501809f26f47b138",
    "8ea5c2134c49ddae73833f30205e68a8c0e41595",
    "00dcb43098f8aa643c1c8d0483d242f08bee8a7d",
    "b721bfd3daf065e101c29746a0f9940c36c443c2",
    "258a59af9a89ed2f84eaf6509d3b3453c6aa0e6e",
    "8301bf03c872625bbe014d78369f7ef64792296a",
    "8c6b85de88f4eff1d210d208f982edb9d529ae61",
    "a3380a2f2266b496b487fbb08f14c616bffec60a",
    "bf1f548ab1a87f50ea107024988911cb8c0c308d",
    "5fa69fc793f852cd6626dc864d07f1817755b08c",
    "6d184dcdabed1911a73befb461a3b6114f6bdf6f",
    "90d1d9ae5070731772c8d05dc7c8dc85ae6eb970",
    "fab56c44c7305760ceecf2bc7698e411c5684139",
    "10f12808b31f41379c13a0d1e8f9606ab30a11f1",
    "9d5dc738f1470ee37f081ba2e9382b6695c0cf7a",
    "3c287a139ce962c86e48a11e01e7388a762152ad",
    "73e065231851fb9ee613fcf4fddd366332fb39e5",
    "04fd028f0968a0c12dc8f9e155c0776d52fce47e",
    "6e551c20823292f1f9e673c242bb883001e6a956",
    "63f7f29cfd934e794a6a923f4bb490bd7ad7a3f4",
    "ef57b88e6aa761fec5cac1627904b60272eaca78",
    "e247fe59ac9cd63f780e85edac151aa66aa718bb",
    "c3681f3dc03c4d46540ea14192099eac2e2da66f",
    "fcd1eef89128333fdf485567849071d1a3e33c8e",
    "49bafd76d1a54a292e87e1dbdad54f60ea0cc44b",
    "f901a3353694a6fa1ebdb13a09c3a411c4927d51",
    "963a0e9aa2d0def73523808d13b1b37cee5a4272",
    "366eb4dcd0af521c22363285eff2766f20564b5f",
    "15660c7bcf9ce29d567ef5efb8268a9eff9e3569",
    "bfe45141abe7cdc91b48f6bde6b1badf54873e25",
    "b45ed493bd2c166edcf1f3d6751f959184b864a4",
    "a190699f9a5eebac65a21f6ffe2e56ee1b709df5",
    "000cfa1532e0d96172f709d6a4509af1f4cc44a3",
    "7bebb9ed8a687cc3a3e4ff7db1188410a8a85b1b",
    "d04b8702e6d82b0ff0edc688a51f7f7b62e17fe4",
    "2864529be0e87ca590f2a21665c32f47aca9df16",
    "0f2653751b24978437d766c7d53b753737b71755",
    "334309b673cab21284bf5c016dfd97b28d40150b",
    "7c33c1d3cea6d9680f2e268a0ab391fa3d97f220",
    "f03b6cfaad8890915139e37806e1f94bde977c0c",
    "263f747b7c5b6d4d87613038f427009f57f6cf5b",
    "c5846c940ec140e7218a5d5105cd3c3417e3769e",
    "b25c4c823939afa4bd10cace20c90a131d823daf",
    "5b620d2e2a88e37cca759813c0187d3aca39f7fa",
    "79b09b4f6c5070899c3774c739d62cc015b95cd8",
    "1c5eabef6b77d853123a25c4c62c066acc789e1f",
    "ecffd47300e102968292009ba7811b7319b215c5",
    "6348cf8a5e0c7ff45e738e2924a25b28b1b3853d",
    "be4adc6c89d5b5c0162f45dd2effbabd81de928f",
    "6466911dab5fcdaeeeede161719be1572d8ac9c0",
    "37c371c88465161074fdcdbb90c2ebc344baf831",
    "be741a22e13c5546c6dfb17e7a5d9a8f20089c47",
    "8eafc893ac8c9157afbd80ac4ce8052bf8a1c977",
    "5c1d1215c5a412ab0bba1314ffd69bca3a69a449",
    "2d6b2866de7f3ca6c21e5224488fb1d0dbe286c6",
    "8571d6e62a88717c1a74213c9ce3d1a6bb82ff7d",
    "7c3306491b0803a2877001b783744610456be5e4",
    "bfaae03b0f080357da7dcafd04ded33c82032077",
    "b7ffaf21e18ec9e7b250a55fb689673ae1fe6799",
    "329e73efd9821cc38e297bbb266ff8a12e87edb5",
    "f2ec13678e1b3d15aa5ff8f264ac480abf0d7470",
    "78d630c27d9d854e2e988bbd84be57bdbf533f41",
    "eff826c5293e161e3e3a6db896cb3a4f8cdf9182",
    "d7a7acc28b53c9836a2f68985aaf45330e89f2c5",
    "dedd5a7569f15c6b017e005f7ae10bdddfb0cf2f",
    "530b731aeff40550edd08e747b622375bc340ae5",
    "3c945a914bf0364021d03036b604ed21568b6924",
    "09957b0e4660b13fde45ced750ddc01081e92f36",
    "060284e1133b1318c199379922af1ecb8bcf7b6c",
    "76faa99d2978657a7726cbb59319095d49ff324b",
    "20079acd785acb5a3f596356707bd4ef4948b5ea",
    "306c5956a9935ba5c2ed45c8627cb8ae307d30b8",
    "a5d7f6f7c4528f59cfdad86b1e93467e7d591c59",
    "04277af2543a31c02405b34b2bcb12498aa08a76",
    "e53ec423c7b16fc2f031e9aa76e56e007ccdd72a",
    "3a28bbe881d5ae3e282b080227e313f1fed1add3",
    "2de2628c521023cd39ea4cb359efd2044224b9ed",
    "9228302e6458be1312b69fc062dc2ffe7c02fbe9",
    "7bb777273b06c02081f9f7c0dc005cb1821680bd",
    "ad7b05acacb259a62f0e63b459541a0191435483",
    "c73a47b3c5ea7a7ce1e43c59569306304b447a34",
    "122a8d8036a639ce731f17ea2b3c8c3bb586fe00",
    "7b56e4587bf01b07a3c124c321bbe60ffa5d5fd4",
    "c575e8b7a21b841dea596e4fb759635458a6698c",
    "5cdcfbf8ba397be1c06674878d6c5e0233362b2b",
    "89363429cfa6fa0f63dc75ca76e4916801e14e7e",
    "6eb9552e8f7a6a37a9f9db374c96c8fd66a9c855",
    "3e5a21c665d94cc1dfab4c574958b3aae331888d",
    "b5ddcd4cedcab00ebb4d593d7cadf3d29dac0e15",
    "7c635f0f8115aaafd74f81771826e426bc00f1ca",
    "e3c228b923bcb48ed0fb68db54a801f86fe9bac7",
    "1bcad6f0e345a806710b4bfa443e492c57e2cbf8",
    "102c9141e7d726d6fc6aab7e2c43f1f26c869b67",
    "878ee66a1d03cd2f8de79b179a210e33f826244c",
    "80012a83d49c63c2b2e859066fc4902955e36a37",
    "aaf9b70c22ee954df693b4dfbf0551a27a1d5c24",
    "b216c563e88d4d36254569472b7ab83bbf2b1ed7",
    "253b633fe3a525aaec89efa033ddf160de74ef71",
    "cb90eb80d6c8ca0bfb2e6461e9358fc0281e23ed",
    "47e0c7599b7c1b7e0bf5ebbfcd6bac53f83e9071",
    "816378725c5cf05767ba287313228425729b3ab5",
    "8e9ed33326fa018d5849634f7ec75729e1b8d3ff",
    "a50056f6987877e50cabf24796f43aaf6d4e06e1",
    "96374088c9b0c1ba87b46afadb7b882b27858eb2",
    "5bce41211ef12a959c3617c8765a9b6abd60d142",
    "18ba513392192e337ac54e42fdf92b9b39b2802d",
    "a7e899907282b8f3aa731c120af07c9f9d4a1e4b",
    "9721352ad753c8327d3f1798b1450d0a1b030c58",
    "1017704a6f08b8757645b4c13735300b2e2170cf",
    "304e9d495a69e2cfcdc003dce811e39f949f3900",
    "dabd34597b81e74544c0c4741ff78f8dc6f2b0d5",
    "de7460d1ed9665feaf8ef5f917742fa32d9358e4",
    "5fe731d9e918c625c026e0f655e1f479465387be",
    "73e819d4e7ee32ac05ef74fd729a1b36e52de033",
    "567f9dbe9167658c9b99c471a32f07c60b83cb4c",
    "3d014662a13aa129df0962a52de635543b82d2fd",
    "7e8ab98f0ce68886b3a03bb144d139e5302958c5",
    "b3f7d607c330a0a0612acb4c94089261f963a476",
};
