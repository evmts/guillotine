const std = @import("std");

pub fn createBlstLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const is_wasm = target.result.cpu.arch == .wasm32 or target.result.cpu.arch == .wasm64;

    // Always optimize C crypto (blst) unless an explicit non-debug mode was requested;
    // unoptimized -O0 server.c destroys BLS12-381 and KZG performance in both benches and tests.
    const c_optimize: std.builtin.OptimizeMode = if (optimize == .debug) .fast else optimize;

    // Build blst library
    const lib = b.addLibrary(.{
        .name = "blst",
        .linkage = .static,
        .use_llvm = true, // Force LLVM backend: native Zig backend on Linux x86 doesn't support tail calls yet
        .root_module = b.createModule(.{
            .target = target,
            .optimize = c_optimize,
        }),
    });

    lib.root_module.link_libc = true;

    // For native builds whose target CPU already enables ADX+BMI2 (x86_64) or
    // ARMv8 Crypto (aarch64), drop __BLST_PORTABLE__ so assembly.S and server.c
    // call the fastest paths directly without runtime __blst_platform_cap dispatch.
    const use_native_direct = !is_wasm and switch (target.result.cpu.arch) {
        .x86_64 => target.result.cpu.hasAll(.x86, &.{ .adx, .bmi2 }),
        .aarch64 => target.result.cpu.has(.aarch64, .sha2),
        else => false,
    };

    // For native targets, build assembly and link it
    // For WASM, use portable C-only implementation
    if (!is_wasm) {
        // Build blst assembly first - use build.sh on all platforms (including Windows via Git Bash)
        const blst_build_cmd = if (target.result.os.tag == .windows)
            b.addSystemCommand(&.{ "bash", "./build.sh" })
        else
            b.addSystemCommand(&.{"./build.sh"});
        blst_build_cmd.setCwd(b.path("lib/c-kzg-4844/blst"));
        lib.step.dependOn(&blst_build_cmd.step);

        const asm_flags: []const []const u8 = if (use_native_direct) &.{} else &.{"-D__BLST_PORTABLE__"};
        lib.root_module.addCSourceFile(.{
            .file = b.path("lib/c-kzg-4844/blst/build/assembly.S"),
            .flags = asm_flags,
        });
    }

    // Add blst source files
    // For WASM, __BLST_PORTABLE__ + __BLST_NO_ASM__ ensures pure C implementation
    // For portable native targets, __BLST_PORTABLE__ selects runtime CPUID/hwcap dispatch
    const c_flags: []const []const u8 = if (is_wasm)
        &[_][]const u8{ "-std=c99", "-D__BLST_PORTABLE__", "-D__BLST_NO_ASM__", "-fno-sanitize=undefined" }
    else if (use_native_direct)
        &[_][]const u8{ "-std=c99", "-fno-sanitize=undefined" }
    else
        &[_][]const u8{ "-std=c99", "-D__BLST_PORTABLE__", "-fno-sanitize=undefined" };

    lib.root_module.addCSourceFiles(.{
        .files = &.{
            "lib/c-kzg-4844/blst/src/server.c",
        },
        .flags = c_flags,
    });

    lib.root_module.addIncludePath(b.path("lib/c-kzg-4844/blst/bindings"));

    return lib;
}
