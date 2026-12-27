//! Tests of the CPU executors in ref.zig: directed cases with results computed by hand from the
//! specification, and random batches on which all executors have to agree.
//!
//!   GE_CACHE=.scratch/cache-oracle GE_LINK=.scratch/ref/libguillotine_ref.dylib \
//!     tools/gpu-evm/dev.sh test tests/ref.zig
//!
//! Environment:
//!   GE_REF_KINDS  distinct executors, e.g. `serial,revm` (default all, random tests need two)
//!   GE_REF_SEED   first seed of the random batches
//!   GE_REF_CASES  positive number of random cases per fork
test {
    _ = @import("ref_envelope.zig");
    _ = @import("ref_vm.zig");
    _ = @import("ref_coinbase.zig");
    _ = @import("ref_random.zig");
    _ = @import("ref_file.zig");
}
