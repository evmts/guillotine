//! BSC blob market rules (BEP-336 blobs, BEP-657 blob-eligible blocks).
//!
//! Mirrors `bnb-chain/bsc` `consensus/misc/eip4844/eip4844.go` and `params/config.go`:
//! - `DefaultPragueBlobConfigBSC = DefaultOsakaBlobConfigBSC = DefaultCancunBlobConfig`
//!   (target 3, max 6, update fraction 3338477). BSC skips BPO1/BPO2.
//! - EIP-7918 reserve price is not applied on BSC (`eip7918 = IsOsaka && IsNotInBSC`).
//! - BEP-657 (Mendel): blobs are only allowed in blocks where `number % 5 == 0`, and
//!   excess blob gas is recalculated only after such a block; other blocks inherit it.
//! - Blob fees are credited to `SystemAddress`, not burned (see `fees.zig`).

const std = @import("std");
const hardforks = @import("hardforks.zig");

pub const BscSpecId = hardforks.BscSpecId;

/// `params.BlobTxBlobGasPerBlob`.
pub const GAS_PER_BLOB: u64 = 131_072;
/// `params.BlobTxMinBlobGasprice`.
pub const MIN_BLOB_GAS_PRICE: u256 = 1;
/// `params.BlobTxPointEvaluationPrecompileGas`.
pub const POINT_EVALUATION_GAS: u64 = 50_000;

/// Blob schedule entry (`params.BlobConfig`).
pub const BlobConfig = struct {
    target: u64,
    max: u64,
    update_fraction: u64,

    pub fn maxBlobGas(self: BlobConfig) u64 {
        return self.max * GAS_PER_BLOB;
    }

    pub fn targetBlobGas(self: BlobConfig) u64 {
        return self.target * GAS_PER_BLOB;
    }
};

/// `params.DefaultCancunBlobConfig`, reused by BSC for Prague and Osaka.
pub const BSC_BLOB_CONFIG = BlobConfig{ .target = 3, .max = 6, .update_fraction = 3_338_477 };

pub const BlobError = error{
    BlobFeeOverflow,
    BlobsNotAllowedInBlock,
    BlobGasUsedExceedsMax,
    BlobGasUsedNotMultiple,
    ExcessBlobGasMismatch,
    NonSequentialHeaders,
};

/// Blob-relevant header fields.
pub const BlobHeader = struct {
    number: u64,
    excess_blob_gas: u64,
    blob_gas_used: u64,
};

/// Active blob schedule for `spec` (`latestBlobConfig`).
pub fn blobConfig(_: BscSpecId) BlobConfig {
    return BSC_BLOB_CONFIG;
}

/// `IsBlobEligibleBlock`: every block before Mendel, `number % 5 == 0` from Mendel.
pub fn isBlobEligibleBlock(spec: BscSpecId, block_number: u64) bool {
    const interval = spec.blobEligibleBlockInterval() orelse return true;
    return block_number % interval == 0;
}

/// `CalcExcessBlobGas` for the child of `parent`, where `spec` is the child's spec.
pub fn calcExcessBlobGas(spec: BscSpecId, parent: BlobHeader) u64 {
    if (spec.blobEligibleBlockInterval()) |interval| {
        if (parent.number % interval != 0) return parent.excess_blob_gas;
    }
    const total = parent.excess_blob_gas +| parent.blob_gas_used;
    const target = blobConfig(spec).targetBlobGas();
    return if (total < target) 0 else total - target;
}

/// `fakeExponential(factor, numerator, denominator)`. Intermediates use 512 bits, so every
/// result that fits `u256` is exact (upstream uses arbitrary precision); a larger result
/// returns `error.BlobFeeOverflow`.
pub fn fakeExponential(factor: u256, numerator: u256, denominator: u256) BlobError!u256 {
    if (denominator == 0) return error.BlobFeeOverflow;
    var output: u512 = 0;
    var accum: u512 = @as(u512, factor) * denominator;
    var i: u512 = 1;
    while (accum > 0) : (i += 1) {
        output = std.math.add(u512, output, accum) catch return error.BlobFeeOverflow;
        // `accum * numerator` can only overflow 512 bits once `accum > 2^256 * denominator`,
        // which already puts the quotient above `u256`.
        const scaled = std.math.mul(u512, accum, numerator) catch return error.BlobFeeOverflow;
        accum = scaled / denominator / i;
    }
    return std.math.cast(u256, output / denominator) orelse error.BlobFeeOverflow;
}

/// `CalcBlobFee`: blob base fee in wei per blob gas for `excess_blob_gas`.
pub fn blobBaseFee(spec: BscSpecId, excess_blob_gas: u64) BlobError!u256 {
    return fakeExponential(MIN_BLOB_GAS_PRICE, excess_blob_gas, blobConfig(spec).update_fraction);
}

/// `VerifyEIP4844Header` for `header` on top of `parent`, where `spec` is the header's spec.
pub fn verifyBlobHeader(spec: BscSpecId, parent: BlobHeader, header: BlobHeader) BlobError!void {
    if (parent.number == std.math.maxInt(u64) or header.number != parent.number + 1) {
        return error.NonSequentialHeaders;
    }
    if (!isBlobEligibleBlock(spec, header.number) and header.blob_gas_used != 0) {
        return error.BlobsNotAllowedInBlock;
    }
    if (header.blob_gas_used > blobConfig(spec).maxBlobGas()) return error.BlobGasUsedExceedsMax;
    if (header.blob_gas_used % GAS_PER_BLOB != 0) return error.BlobGasUsedNotMultiple;
    if (header.excess_blob_gas != calcExcessBlobGas(spec, parent)) return error.ExcessBlobGasMismatch;
}

const testing = std.testing;

test "BSC blob config keeps Cancun target 3 / max 6 on every spec" {
    for (BscSpecId.ALL) |spec| {
        const cfg = blobConfig(spec);
        try testing.expectEqual(@as(u64, 3), cfg.target);
        try testing.expectEqual(@as(u64, 6), cfg.max);
        try testing.expectEqual(@as(u64, 3_338_477), cfg.update_fraction);
        try testing.expectEqual(@as(u64, 786_432), cfg.maxBlobGas());
        try testing.expectEqual(@as(u256, 1), try blobBaseFee(spec, 0));
    }
}

test "BSC excess blob gas follows EIP-4844 before Mendel and BEP-657 after" {
    const full = BlobHeader{ .number = 10, .excess_blob_gas = 0, .blob_gas_used = 6 * GAS_PER_BLOB };
    try testing.expectEqual(3 * GAS_PER_BLOB, calcExcessBlobGas(.FERMI, full));
    try testing.expectEqual(3 * GAS_PER_BLOB, calcExcessBlobGas(.MENDEL, full));
    // Parent 11 is not a recalculation block from Mendel: the child inherits its excess.
    const inherit = BlobHeader{ .number = 11, .excess_blob_gas = 777, .blob_gas_used = 0 };
    try testing.expectEqual(@as(u64, 777), calcExcessBlobGas(.MENDEL, inherit));
    try testing.expectEqual(@as(u64, 0), calcExcessBlobGas(.FERMI, inherit));

    try testing.expect(isBlobEligibleBlock(.FERMI, 11));
    try testing.expect(!isBlobEligibleBlock(.MENDEL, 11));
    try testing.expect(isBlobEligibleBlock(.PASTEUR, 15));
}

test "BSC blob header verification and fakeExponential" {
    const parent = BlobHeader{ .number = 14, .excess_blob_gas = 0, .blob_gas_used = 0 };
    try verifyBlobHeader(.MENDEL, parent, .{ .number = 15, .excess_blob_gas = 0, .blob_gas_used = GAS_PER_BLOB });
    const parent15 = BlobHeader{ .number = 15, .excess_blob_gas = 0, .blob_gas_used = GAS_PER_BLOB };
    try testing.expectError(
        error.BlobsNotAllowedInBlock,
        verifyBlobHeader(.MENDEL, parent15, .{ .number = 16, .excess_blob_gas = 0, .blob_gas_used = GAS_PER_BLOB }),
    );
    try verifyBlobHeader(.FERMI, parent15, .{ .number = 16, .excess_blob_gas = 0, .blob_gas_used = GAS_PER_BLOB });
    try testing.expectError(
        error.BlobGasUsedExceedsMax,
        verifyBlobHeader(.FERMI, parent, .{ .number = 15, .excess_blob_gas = 0, .blob_gas_used = 7 * GAS_PER_BLOB }),
    );
    try testing.expectError(
        error.BlobGasUsedNotMultiple,
        verifyBlobHeader(.FERMI, parent, .{ .number = 15, .excess_blob_gas = 0, .blob_gas_used = 1 }),
    );
    try testing.expectError(
        error.ExcessBlobGasMismatch,
        verifyBlobHeader(.FERMI, parent, .{ .number = 15, .excess_blob_gas = 1, .blob_gas_used = 0 }),
    );
    try testing.expectError(
        error.NonSequentialHeaders,
        verifyBlobHeader(.FERMI, parent, .{ .number = 16, .excess_blob_gas = 0, .blob_gas_used = 0 }),
    );

    // EIP-4844 reference values: e^1 ~ 2, e^10 ~ 22026 (integer approximation rounds down).
    try testing.expectEqual(@as(u256, 2), try fakeExponential(1, 3_338_477, 3_338_477));
    try testing.expectEqual(@as(u256, 22_026), try fakeExponential(1, 33_384_770, 3_338_477));
    try testing.expectError(error.BlobFeeOverflow, fakeExponential(1, 1, 0));
    // A 217-bit result whose Taylor intermediates exceed 256 bits (checked against big-int arithmetic).
    try testing.expectEqual(
        @as(u256, 110612241398815728947202175575477900123650329875510326659160581264),
        try blobBaseFee(.PASTEUR, 500_000_000),
    );
    try testing.expectError(error.BlobFeeOverflow, blobBaseFee(.PASTEUR, std.math.maxInt(u64)));
}
