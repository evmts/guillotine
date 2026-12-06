//! Default executable entry point for Guillotine EVM.
//! Guillotine is primarily consumed as a Zig module (`evm`), C ABI library
//! (`libguillotine_ffi`), EVMC v12 module, or TypeScript SDK (`@tevm/guillotine`).
const std = @import("std");
const evm = @import("Guillotine_lib");

const banner =
    \\Guillotine EVM
    \\
    \\Usage:
    \\  zig build check         Run fast static hygiene, formatting, and audit checks
    \\  zig build test          Run the core test suites
    \\  zig build test-opcodes  Run per-opcode differential tests
    \\  zig build bench         Run the in-repo ReleaseFast benchmark suite
    \\  zig build shared        Build the C FFI shared library (libguillotine_ffi)
    \\  zig build -l            List all available build steps
    \\
;

pub fn main(init: std.process.Init) !void {
    _ = evm;
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    try stdout.writeAll(banner);
    try stdout.flush();
}
