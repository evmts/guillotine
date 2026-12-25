//! Root of the linked CPU reference library: finds the executors in the objects of ref_lib.zig.
//!
//! The module `ref_options` says what the library contains:
//!   linked  executors, for example "serial-osaka"
//!   revm    whether it is linked with revm (tools/gpu-evm/revm)

const options = @import("ref_options");
const api = @import("api.zig");
const Spec = @import("spec.zig").Spec;

extern fn gref_revm_engine(fork: u32) callconv(.c) ?*const api.Engine;

/// The executor of a kind and a fork (numbers of api.Kind and api.Fork), or null when this library was built
/// without it.
export fn gref_engine(kind: u32, fork: u32) callconv(.c) ?*const api.Engine {
    if (options.revm and kind == @backingInt(api.Kind.revm)) return gref_revm_engine(fork);
    inline for (options.linked) |text| {
        const spec = comptime Spec.parse(text);
        if (kind == @backingInt(spec.kind) and fork == @backingInt(spec.fork)) {
            return @extern(*const api.Engine, .{ .name = spec.symbol() });
        }
    }
    return null;
}
