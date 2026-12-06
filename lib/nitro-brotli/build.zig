const std = @import("std");

pub fn module(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    // Google Brotli f4153a09f87cbb9c826d8fc12c74642bb2d879ea, pinned by Nitro v3.11.2.
    const native = b.createModule(.{ .target = target, .optimize = .fast, .link_libc = true });
    native.addIncludePath(b.path("lib/nitro-brotli/vendor/c/include"));
    native.addCSourceFiles(.{
        .root = b.path("lib/nitro-brotli/vendor/c"),
        .flags = &.{ "-DBROTLI_ENCODER_CLEANUP_ON_OOM", "-DBROTLI_BUILD_PORTABLE" },
        .files = &.{
            "common/constants.c",         "common/context.c",          "common/dictionary.c",       "common/platform.c",
            "common/shared_dictionary.c", "common/transform.c",        "enc/backward_references.c", "enc/backward_references_hq.c",
            "enc/bit_cost.c",             "enc/block_splitter.c",      "enc/brotli_bit_stream.c",   "enc/cluster.c",
            "enc/command.c",              "enc/compound_dictionary.c", "enc/compress_fragment.c",   "enc/compress_fragment_two_pass.c",
            "enc/dictionary_hash.c",      "enc/encode.c",              "enc/encoder_dict.c",        "enc/entropy_encode.c",
            "enc/fast_log.c",             "enc/histogram.c",           "enc/literal_cost.c",        "enc/memory.c",
            "enc/metablock.c",            "enc/static_dict.c",         "enc/utf8_util.c",
        },
    });
    const library = b.addLibrary(.{ .name = "nitro_brotli", .linkage = .static, .root_module = native });
    const encoder = b.addModule("nitro_brotli", .{
        .root_source_file = b.path("lib/nitro-brotli/encoder.zig"),
        .target = target,
        .optimize = optimize,
    });
    encoder.linkLibrary(library);
    return encoder;
}
