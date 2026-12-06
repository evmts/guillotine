//! World ID Semaphore proof verification (Groth16 over BN254, tree depth 30).
//!
//! Port of `worldcoin/world-id-contracts` `src/SemaphoreVerifier.sol`
//! (`verifyProof`, `verifyCompressedProof`, `decompress_g1`, `decompress_g2`,
//! `publicInputMSM`) with the same verifying key, and of the proof handling in
//! `worldcoin/world-chain` `crates/pbh/src/payload.rs` (`PBHPayload::validate`):
//! a proof whose last four words are zero is a compressed proof, and every
//! coordinate must be below the BN254 base field modulus.
//!
//! Public inputs, in order: `root`, `nullifierHash`, `signalHash`,
//! `externalNullifierHash`. Curve arithmetic runs through the EVM's own BN254
//! precompile implementations (`0x06`, `0x07`, `0x08`), so the verdict is the one
//! the on-chain verifier reaches.

const std = @import("std");
const precompiles = @import("precompiles");

/// BN254 base field modulus.
pub const P: u256 = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47;
/// BN254 scalar field modulus. Public inputs must be below it.
pub const R: u256 = 0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001;
/// Depth of the World ID identity tree the verifying key is bound to.
pub const TREE_DEPTH: u8 = 30;

const FRACTION_1_2_FP: u256 = 0x183227397098d014dc2822db40c0ac2ecbc0b548b438e5469e10460b6c3e7ea4;
const FRACTION_27_82_FP: u256 = 0x2b149d40ceb8aaae81be18991be06ac3b5b4c5e559dbefa33267e6dc24a138e5;
const FRACTION_3_82_FP: u256 = 0x2fcd3ac2a640a154eb23960892a85a68f031ca0c8344b23a577dcf1052b9e775;
const EXP_INVERSE_FP: u256 = P - 2;
const EXP_SQRT_FP: u256 = (P + 1) / 4;

const ALPHA = [2]u256{
    20491192805390485299153009773594534940189261866228447918068658471970481763042,
    9383485363053290200918347156157836566562967994039712273449902621266178545958,
};
/// G2 points of the key, negated, in EIP-197 order (x1, x0, y1, y0).
const BETA_NEG = [4]u256{
    4252822878758300859123897981450591353533073413197771768651442665752259397132,
    6375614351688725206403948262868962793625744043794305715222011528459656738731,
    41207766310529818958173054109690360505148424997958324311878202295167071904,
    11383000245469012944693504663162918391286475477077232690815866754273895001727,
};
const GAMMA_NEG = [4]u256{
    11559732032986387107991004021392285783925812861821192530917403151452391805634,
    10857046999023057135944570762232829481370756359578518086990519993285655852781,
    17805874995975841540914202342111839520379459829704422454583296818431106115052,
    13392588948715843804641432497768002650278120570034223513918757245338268106653,
};
const DELTA_NEG = [4]u256{
    10202326166286888893675634318107715186834588694714750762952081034135561546271,
    15028154694713144242204861571552635520290993855826554325002991692907421516918,
    3402203030459169245973828223647408421795734658790470725360311404592929738724,
    9121952986466441409625823112409402110610350380222160673756836983949377617226,
};
const CONSTANT = [2]u256{
    1452272927738590248356371174422184656932731110936062990115610832462181634644,
    3608050114233210789542189629343107890943266759827387991788718454179833288695,
};
const PUB = [4][2]u256{
    .{
        14798240452388909327945424685903532333765637883272751382037716636327236955001,
        10773894897711848209682368488916121016695006898681985691467605219098835500201,
    },
    .{
        17204267933132009093604099819536245144503489322639121825381131096467570698650,
        7704298975420304156332734115679983371345754866278811368869074990486717531131,
    },
    .{
        8060465662017324080560848316478407038163145149983639907596180500095598669247,
        20475082166427284188002500222093571716651248980245637602667562336751029856573,
    },
    .{
        7457566682692308112726332096733260585025339741083447785327706250123165087868,
        11904519443874922292602150685069370036383697877657723976244907400392778002614,
    },
};

/// Groth16 proof as `uint256[8]`: A (x, y), B (x1, x0, y1, y0), C (x, y).
pub const Proof = [8]u256;
/// Public inputs: root, nullifier hash, signal hash, external nullifier hash.
pub const PublicInputs = [4]u256;

pub const Error = error{
    /// The proof is malformed, off-curve, or fails the pairing equation.
    InvalidProof,
    /// A public input is not below the scalar field modulus.
    PublicInputNotInField,
    OutOfMemory,
};

fn mulmod(a: u256, b: u256) u256 {
    return @intCast((@as(u512, a) * @as(u512, b)) % P);
}

fn addmod(a: u256, b: u256) u256 {
    return @intCast((@as(u512, a) + @as(u512, b)) % P);
}

fn negate(a: u256) u256 {
    return (P - (a % P)) % P;
}

fn exp(base: u256, exponent: u256) u256 {
    var result: u256 = 1;
    var square = base % P;
    var bits = exponent;
    while (bits != 0) : (bits >>= 1) {
        if (bits & 1 == 1) result = mulmod(result, square);
        square = mulmod(square, square);
    }
    return result;
}

fn invertFp(a: u256) Error!u256 {
    const x = exp(a, EXP_INVERSE_FP);
    if (mulmod(a, x) != 1) return error.InvalidProof;
    return x;
}

fn sqrtFp(a: u256) Error!u256 {
    const x = exp(a, EXP_SQRT_FP);
    if (mulmod(x, x) != a) return error.InvalidProof;
    return x;
}

fn sqrtFp2(a0: u256, a1: u256, hint: bool) Error![2]u256 {
    var d = try sqrtFp(addmod(mulmod(a0, a0), mulmod(a1, a1)));
    if (hint) d = negate(d);
    const x0 = try sqrtFp(mulmod(addmod(a0, d), FRACTION_1_2_FP));
    const x1 = mulmod(a1, try invertFp(mulmod(x0, 2)));
    if (a0 != addmod(mulmod(x0, x0), negate(mulmod(x1, x1))) or a1 != mulmod(2, mulmod(x0, x1))) {
        return error.InvalidProof;
    }
    return .{ x0, x1 };
}

/// `decompress_g1`: `c = (x << 1) | sign`; 0 is the point at infinity.
fn decompressG1(c: u256) Error![2]u256 {
    if (c == 0) return .{ 0, 0 };
    const x = c >> 1;
    if (x >= P) return error.InvalidProof;
    const y = try sqrtFp(addmod(mulmod(mulmod(x, x), x), 3));
    return .{ x, if (c & 1 == 1) negate(y) else y };
}

/// `decompress_g2`: `c0 = (x0 << 2) | (hint << 1) | sign`, `c1 = x1`. Returns (x0, x1, y0, y1).
fn decompressG2(c0: u256, c1: u256) Error![4]u256 {
    if (c0 == 0 and c1 == 0) return .{ 0, 0, 0, 0 };
    const x0 = c0 >> 2;
    const x1 = c1;
    if (x0 >= P or x1 >= P) return error.InvalidProof;
    const n3ab = mulmod(mulmod(x0, x1), P - 3);
    const a_3 = mulmod(mulmod(x0, x0), x0);
    const b_3 = mulmod(mulmod(x1, x1), x1);
    const y0_sq = addmod(FRACTION_27_82_FP, addmod(a_3, mulmod(n3ab, x1)));
    const y1_sq = negate(addmod(FRACTION_3_82_FP, addmod(b_3, mulmod(n3ab, x0))));
    const y = try sqrtFp2(y0_sq, y1_sq, c0 & 2 == 2);
    if (c0 & 1 == 1) return .{ x0, x1, negate(y[0]), negate(y[1]) };
    return .{ x0, x1, y[0], y[1] };
}

/// Expand a compressed proof (A, B.x1, B.c0, C) into the `uint256[8]` form.
pub fn decompress(compressed: [4]u256) Error!Proof {
    const a = try decompressG1(compressed[0]);
    const b = try decompressG2(compressed[2], compressed[1]);
    const c = try decompressG1(compressed[3]);
    return .{ a[0], a[1], b[1], b[0], b[3], b[2], c[0], c[1] };
}

/// True when the last four words are zero: the proof travels in compressed form.
pub fn isCompressed(proof: Proof) bool {
    return (proof[4] | proof[5] | proof[6] | proof[7]) == 0;
}

fn writeWords(out: []u8, words: []const u256) void {
    for (words, 0..) |word, i| {
        std.mem.writeInt(u256, out[i * 32 ..][0..32], word, .big);
    }
}

fn mapPrecompileError(err: precompiles.PrecompileError) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidProof,
    };
}

/// `publicInputMSM`: `CONSTANT + sum(input[i] * PUB[i])` through ECMUL and ECADD.
fn publicInputMsm(input: PublicInputs) Error![2]u256 {
    var scratch: [512]u8 = undefined;
    var acc = CONSTANT;
    for (input, PUB) |scalar, point| {
        if (scalar >= R) return error.PublicInputNotInField;
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        var mul_in: [96]u8 = undefined;
        writeWords(&mul_in, &.{ point[0], point[1], scalar });
        const term = precompiles.bn254_mul.execute(fba.allocator(), &mul_in, std.math.maxInt(u64)) catch |err| {
            return mapPrecompileError(err);
        };
        var add_in: [128]u8 = undefined;
        writeWords(add_in[0..64], &acc);
        @memcpy(add_in[64..128], term.output[0..64]);
        const sum = precompiles.bn254_add.execute(fba.allocator(), &add_in, std.math.maxInt(u64)) catch |err| {
            return mapPrecompileError(err);
        };
        acc = .{
            std.mem.readInt(u256, sum.output[0..32], .big),
            std.mem.readInt(u256, sum.output[32..64], .big),
        };
    }
    return acc;
}

/// `verifyProof`: `e(A, B) * e(C, -delta) * e(alpha, -beta) * e(L_pub, -gamma) == 1`.
fn verifyUncompressed(proof: Proof, input: PublicInputs) Error!void {
    for (proof) |word| {
        if (word >= P) return error.InvalidProof;
    }
    const l_pub = try publicInputMsm(input);
    var pairing_in: [768]u8 = undefined;
    writeWords(pairing_in[0..256], &proof);
    writeWords(pairing_in[256..384], &DELTA_NEG);
    writeWords(pairing_in[384..448], &ALPHA);
    writeWords(pairing_in[448..576], &BETA_NEG);
    writeWords(pairing_in[576..640], &l_pub);
    writeWords(pairing_in[640..768], &GAMMA_NEG);
    var scratch: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    const verdict = precompiles.bn254_pairing.execute(fba.allocator(), &pairing_in, std.math.maxInt(u64)) catch |err| {
        return mapPrecompileError(err);
    };
    if (verdict.output[31] != 1) return error.InvalidProof;
}

/// Verify a World ID Semaphore proof in either encoding against `input`.
pub fn verify(proof: Proof, input: PublicInputs) Error!void {
    if (isCompressed(proof)) {
        return verifyUncompressed(try decompress(.{ proof[0], proof[1], proof[2], proof[3] }), input);
    }
    return verifyUncompressed(proof, input);
}

// ============================================================================
// Tests. Vectors were produced with `semaphore-rs` 0.6.0 (`depth_30`):
// `Identity::from_secret([1, 2, 3])` at leaf 0 of an otherwise empty depth-30
// Poseidon tree, `generate_proof` + `compress_proof`.
// ============================================================================

const testing = std.testing;

pub const test_vectors = struct {
    pub const ROOT: u256 = 0x2ed440b4a5f0aeb7d87c0fe9a3d2824e5c5e9462447209e3daeeea8ce6d7075b;

    pub const Vector = struct {
        external_nullifier: u256,
        signal: u256,
        nullifier_hash: u256,
        proof: Proof,
        compressed: [4]u256,

        pub fn inputs(self: Vector) PublicInputs {
            return .{ ROOT, self.nullifier_hash, self.signal, self.external_nullifier };
        }
    };

    /// UserOp (sender `0x..0A11CE`, nonce 7, callData `0xdeadbeef`), nullifier 05/2026 nonce 0.
    pub const OP0 = Vector{
        .external_nullifier = 0x07ea05000001,
        .signal = 0x00714c1c6e6361f46cb2705e1f05844c08ac60368b924c0ec5e05ca1231202c0,
        .nullifier_hash = 0x03e112a2b80dd73c0148fac80b5269a2705174faa3bed265ae682f8bd083de34,
        .proof = .{
            0x2aa98f9f6e6cbb6831989d187a112b2f13e5db84cd176486f2a3ba14107b7270,
            0x084c2c2f8a2bd812b068467f69c049a8d4135e41b6aad25d1e48011cbd7061a9,
            0x0be4bb6ba8897551085808aef366410f4ca8cc23af8861b9cd5c63440b8d62e3,
            0x1939b14ee0a565bdd8e5f38f37185a95a2792abf705437334046485865551f4c,
            0x058bd67ec4c4331305cc3fcf95dc485f829a0564f277a9bf80cb12ef7a454e3d,
            0x203089930107d23ac1aab555192ac526efdc1b5a3e97a5d50dc0136d20825a61,
            0x0e97c290d03555b421ee50c6234f60bb857a9a9b0b0fb8ade1a9a907309ab644,
            0x148125e15da3a6197551376c9ae994ef94fa51a07aa0771f8b92217206368e6c,
        },
        .compressed = .{
            0x55531f3edcd976d063313a30f422565e27cbb7099a2ec90de547742820f6e4e0,
            0x0be4bb6ba8897551085808aef366410f4ca8cc23af8861b9cd5c63440b8d62e3,
            0x64e6c53b829596f76397ce3cdc616a5689e4aafdc150dccd0119216195547d32,
            0x1d2f8521a06aab6843dca18c469ec1770af53536161f715bc353520e61356c89,
        },
    };

    /// UserOp (sender `0x..0A11CE`, nonce 8, callData `0xcafe`), nullifier 05/2026 nonce 1.
    pub const OP1 = Vector{
        .external_nullifier = 0x07ea05000101,
        .signal = 0x006c217c1316e532154b13ce68e57a638b551da1cca21179bd9d34f7ddd28e10,
        .nullifier_hash = 0x0d3a5ff961209af1719ec6bbe3172831d6a8bf0124e144abf60002d10330503b,
        .proof = .{
            0x25280cd1446e517629d6090c71db9dc7c52b056a5e8044c81263f9d0761c824b,
            0x223795b19d755b9f9878c4edb0838a7638fce81de29bd4ffb6134143b40311e2,
            0x2ed935e1f42ff9b339e1f58bde9cc10f466fe730ab33d1cb4b0364a45d480607,
            0x16bb010547f6b9ff39b30d11b06cacb00e38df95235953da033ced87794f5184,
            0x2530d23dc9b9e750f44afded672e4822eca969d99a0b030fd8b1d685b613491d,
            0x1afda940e51f06b68c9679a19f44636785e7797cfaf07105884f9f3cde9b79a6,
            0x1300528a91cbe99a2c41163c94acbbcbc4beb1f0788fcab09a5786b83fc482f7,
            0x1a07403c85cf4f84d0cffa8c92953c9ec9acd91d6f825afa2e5b219d86db8348,
        },
        .compressed = .{
            0x4a5019a288dca2ec53ac1218e3b73b8f8a560ad4bd00899024c7f3a0ec390497,
            0x2ed935e1f42ff9b339e1f58bde9cc10f466fe730ab33d1cb4b0364a45d480607,
            0x5aec04151fdae7fce6cc3446c1b2b2c038e37e548d654f680cf3b61de53d4613,
            0x2600a5152397d33458822c7929597797897d63e0f11f956134af0d707f8905ee,
        },
    };
};

test "Semaphore verifier accepts real depth-30 proofs in both encodings" {
    for ([_]test_vectors.Vector{ test_vectors.OP0, test_vectors.OP1 }) |vector| {
        try verify(vector.proof, vector.inputs());
        const c = vector.compressed;
        const padded = Proof{ c[0], c[1], c[2], c[3], 0, 0, 0, 0 };
        try testing.expect(isCompressed(padded));
        try testing.expect(!isCompressed(vector.proof));
        try testing.expectEqual(vector.proof, try decompress(vector.compressed));
        try verify(padded, vector.inputs());
    }
}

test "Semaphore verifier rejects a proof bound to different public inputs" {
    const vector = test_vectors.OP0;
    const good = vector.inputs();
    for (0..4) |i| {
        var bad = good;
        bad[i] +%= 1;
        try testing.expectError(error.InvalidProof, verify(vector.proof, bad));
    }
    // A proof for one UserOp does not verify another UserOp's signal.
    try testing.expectError(error.InvalidProof, verify(vector.proof, test_vectors.OP1.inputs()));
    var unreduced = good;
    unreduced[2] = R;
    try testing.expectError(error.PublicInputNotInField, verify(vector.proof, unreduced));
}

test "Semaphore verifier rejects malformed and off-curve proofs" {
    const vector = test_vectors.OP0;
    const inputs = vector.inputs();
    for (0..8) |i| {
        var bad = vector.proof;
        bad[i] = (bad[i] + 1) % P;
        try testing.expectError(error.InvalidProof, verify(bad, inputs));
    }
    var over = vector.proof;
    over[0] = P;
    try testing.expectError(error.InvalidProof, verify(over, inputs));
    // All-zero: a compressed proof of three points at infinity.
    try testing.expectError(error.InvalidProof, verify(@splat(0), inputs));
    // Compressed A with an x coordinate that is not on the curve (x = 0 has no y).
    try testing.expectError(error.InvalidProof, decompress(.{ 1, vector.compressed[1], vector.compressed[2], 0 }));
    try testing.expectError(error.InvalidProof, decompress(.{ P << 1, 0, 0, 0 }));
    try testing.expectError(error.InvalidProof, decompress(.{ 0, P, 4, 0 }));
}

test "Semaphore field helpers agree with the verifier contract constants" {
    try testing.expectEqual(@as(u256, 1), mulmod(2, FRACTION_1_2_FP));
    try testing.expectEqual(@as(u256, 27), mulmod(82, FRACTION_27_82_FP));
    try testing.expectEqual(@as(u256, 3), mulmod(82, FRACTION_3_82_FP));
    try testing.expectEqual(@as(u256, 0xC19139CB84C680A6E14116DA060561765E05AA45A1C72A34F082305B61F3F52), EXP_SQRT_FP);
    try testing.expectEqual(@as(u256, 1), mulmod(7, try invertFp(7)));
    try testing.expectError(error.InvalidProof, invertFp(0));
    try testing.expectEqual(@as(u256, 0), negate(0));
    try testing.expectEqual(P - 5, negate(5));
    const root = try sqrtFp(4);
    try testing.expect(root == 2 or root == P - 2);
    // 3 is the curve constant b: x = 0 gives y^2 = 3, which has no root in Fp.
    try testing.expectError(error.InvalidProof, sqrtFp(3));
    try testing.expectEqual([2]u256{ 0, 0 }, try decompressG1(0));
    try testing.expectEqual([4]u256{ 0, 0, 0, 0 }, try decompressG2(0, 0));
}
