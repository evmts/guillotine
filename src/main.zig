//! `guillotine` executable entry point: the agent-native command line in `src/cli/`.
//!
//! Guillotine is also consumed as a Zig module (`evm`), a C ABI library
//! (`libguillotine_ffi`), an EVMC v12 module and a TypeScript SDK (`@tevm/guillotine`).
const std = @import("std");
const cli = @import("cli/root.zig");

/// EVM warnings go to stderr; stdout carries only command output and MCP messages.
pub const std_options: std.Options = .{ .log_level = .warn };

pub fn main(init: std.process.Init) !void {
    try cli.run(init);
}
