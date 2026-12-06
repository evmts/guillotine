//! Execution-layer blob schedule shared by chain specs and fork rules.
const Hardfork = @import("voltaire").Hardfork;
const GAS_PER_BLOB = @import("voltaire").Blob.BLOB_GAS_PER_BLOB;

pub const BlobScheduleParams = struct {
    target: u64,
    max: u64,
    base_fee_update_fraction: u64,
    min_blob_fee: u64 = 1,

    pub const CANCUN = BlobScheduleParams{ .target = 3, .max = 6, .base_fee_update_fraction = 3338477 };
    pub const PRAGUE = BlobScheduleParams{ .target = 6, .max = 9, .base_fee_update_fraction = 5007716 };
    pub const OSAKA = BlobScheduleParams{ .target = 6, .max = 9, .base_fee_update_fraction = 5007716 };
    pub const BPO1 = BlobScheduleParams{ .target = 10, .max = 15, .base_fee_update_fraction = 8346193 };
    pub const BPO2 = BlobScheduleParams{ .target = 14, .max = 21, .base_fee_update_fraction = 11684671 };

    /// Target blob gas per block.
    pub fn target_blob_gas(self: BlobScheduleParams) u64 {
        return self.target * GAS_PER_BLOB;
    }

    /// Maximum blob gas per block.
    pub fn max_blob_gas(self: BlobScheduleParams) u64 {
        return self.max * GAS_PER_BLOB;
    }

    /// Schedule a named hardfork starts with. Forks before Cancun return the
    /// Cancun schedule, used only when EIP-4844 is enabled by override.
    /// AMSTERDAM has no schedule of its own yet; per EIP-7892 a fork inherits
    /// the latest schedule entry, which on mainnet is BPO2.
    pub fn forHardfork(hardfork: Hardfork) BlobScheduleParams {
        if (hardfork.isAtLeast(.AMSTERDAM)) return BPO2;
        if (hardfork.isAtLeast(.OSAKA)) return OSAKA;
        if (hardfork.isAtLeast(.PRAGUE)) return PRAGUE;
        return CANCUN;
    }
};
