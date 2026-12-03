// Complete integration gate. CI runs the opcode suites in separate jobs.
pub const std_options = @import("integration.zig").std_options;

test {
    _ = @import("integration.zig");
    _ = @import("evm/opcodes/all_opcodes.zig");
}
