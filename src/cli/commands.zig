//! The `guillotine` command registry: metadata for every command, wired to its
//! implementation. `--help`, `--llms`, `--schema`, `SKILL.md`, shell completions
//! and MCP `tools/list` are all generated from this table.
const std = @import("std");
const framework = @import("framework.zig");
const exec = @import("exec.zig");
const cmd_exec = @import("cmd_exec.zig");
const cmd_diff = @import("cmd_diff.zig");
const cmd_info = @import("cmd_info.zig");
const builtins = @import("builtins.zig");

const Param = framework.Param;
const Command = framework.Command;

const result_fields = [_]Param{
    .{ .name = "success", .kind = .boolean, .description = "True when execution ended without revert or halt" },
    .{ .name = "reverted", .kind = .boolean, .description = "True when execution ended with REVERT" },
    .{ .name = "gas_used", .kind = .integer, .description = "Gas consumed, including the 21000 intrinsic gas" },
    .{ .name = "gas_left", .kind = .integer, .description = "Gas remaining of --gas" },
    .{ .name = "output", .description = "Return or revert data as hex" },
    .{ .name = "logs", .kind = .array, .description = "Emitted logs: address, topics, data" },
    .{ .name = "created_address", .description = "Address of the deployed contract (with --create)" },
    .{ .name = "halt_reason", .description = "Why execution halted, when it failed without REVERT" },
    .{ .name = "chain", .description = "Chain the block context came from" },
    .{ .name = "hardfork", .description = "Hardfork rules applied" },
};

const create_option = Param{
    .name = "create",
    .kind = .boolean,
    .description = "Run --code as init code in a CREATE transaction",
};
const jit_option = Param{
    .name = "jit",
    .kind = .boolean,
    .description = "Run on the Tier 2 native JIT (AArch64 and x86_64)",
};

const sim = Command{
    .name = "sim",
    .description = "Execute EVM bytecode and return success, gas, output and logs",
    .options = &(exec.options ++ [_]Param{ create_option, jit_option }),
    .output = &(result_fields ++ [_]Param{
        .{ .name = "tier", .description = "Execution tier used: interpreter or jit" },
    }),
    .examples = &.{
        .{ .command = "guillotine sim --code 0x602a60005260206000f3", .description = "Return the word 42" },
        .{
            .command = "guillotine sim --code 0x60015460005260206000f3 --storage 1=42 --chain base",
            .description = "Read a preset storage slot on Base",
        },
        .{ .command = "guillotine sim --code 0x60fe60005360016000f3 --create", .description = "Deploy init code" },
    },
    .cta = &.{
        .{ .command = "guillotine trace --code <hex> --tracer struct", .description = "See each instruction" },
        .{ .command = "guillotine diff --code <hex>", .description = "Check against the reference interpreter" },
    },
    .run = cmd_exec.sim,
};

const trace = Command{
    .name = "trace",
    .description = "Execute bytecode and return the call tree or per-instruction structLogs",
    .options = &(exec.options ++ [_]Param{
        create_option,
        .{ .name = "tracer", .description = "Trace kind", .default = "call", .choices = &.{ "call", "struct" } },
        .{ .name = "max-steps", .kind = .integer, .description = "Most structLogs entries returned", .default = "256" },
        .{
            .name = "stack-items",
            .kind = .integer,
            .description = "Stack words shown per step, top first",
            .default = "8",
        },
    }),
    .output = &(result_fields ++ [_]Param{
        .{ .name = "tracer", .description = "Trace kind returned: call or struct" },
        .{
            .name = "calls",
            .kind = .array,
            .description = "Call tree: type, depth, from, to, value, gas, gas_used, success",
        },
        .{
            .name = "struct_logs",
            .kind = .array,
            .description = "Steps: pc, op, gas, gas_cost, depth, stack (top first)",
        },
        .{ .name = "total_steps", .kind = .integer, .description = "Steps captured before the --max-steps display limit" },
        .{ .name = "truncated", .kind = .boolean, .description = "True when capture or --max-steps omitted instructions" },
        .{ .name = "stack_truncated", .kind = .boolean, .description = "Present and true if --stack-items hid words" },
    }),
    .examples = &.{
        .{
            .command = "guillotine trace --code 0x602a60005260206000f3 --tracer struct",
            .description = "List every instruction with gas and stack",
        },
        .{
            .command = "guillotine trace --code 0x600060006000600060045afa00",
            .description = "Show the call tree of a STATICCALL",
        },
    },
    .cta = &.{.{ .command = "guillotine disasm --code <hex>", .description = "Map a pc to its instruction" }},
    .run = cmd_exec.trace,
};

const diff = Command{
    .name = "diff",
    .description = "Run bytecode on Guillotine and the MinimalEvm reference in lockstep; " ++
        "report parity or the first divergence",
    .options = &exec.options,
    .output = &.{
        .{ .name = "parity", .kind = .boolean, .description = "True when results match and no lockstep check failed" },
        .{
            .name = "mismatches",
            .kind = .array,
            .description = "Result fields that differ: success, gas_used, output",
        },
        .{ .name = "guillotine", .kind = .object, .description = "Guillotine result: success, gas_used, output" },
        .{ .name = "reference", .kind = .object, .description = "MinimalEvm result: success, gas_used, output" },
        .{
            .name = "lockstep",
            .kind = .object,
            .description = "Sidecar checks: steps, failed_checks and divergence " ++
                "(kind, message, step, pc, op, opcode, gas, stack)",
        },
    },
    .examples = &.{
        .{ .command = "guillotine diff --code 0x6003600401600956fe5b60005260206000f3", .description = "Check a jump" },
        .{
            .command = "guillotine diff --code 0x60015460005260206000f3 --storage 1=42 --hardfork cancun",
            .description = "Check SLOAD on Cancun",
        },
    },
    .cta = &.{.{
        .command = "guillotine trace --code <hex> --tracer struct",
        .description = "Inspect steps near a divergence",
    }},
    .run = cmd_diff.diff,
};

const chains = Command{
    .name = "chains",
    .description = "List the supported EVM chains or inspect one",
    .args = &.{.{ .name = "chain", .description = "Chain name or numeric chain ID to inspect" }},
    .options = &.{.{ .name = "testnets", .kind = .boolean, .description = "Include test networks in the list" }},
    .output = &.{
        .{ .name = "count", .kind = .integer, .description = "Chains listed" },
        .{
            .name = "chains",
            .kind = .array,
            .description = "Rows: name, chain_id, family, hardfork, block_gas_limit, max_code_size, fee_sink",
        },
    },
    .examples = &.{
        .{ .command = "guillotine chains", .description = "List supported mainnets" },
        .{ .command = "guillotine chains base", .description = "Inspect Base" },
        .{ .command = "guillotine chains 137 --json", .description = "Inspect Polygon PoS as JSON" },
    },
    .cta = &.{.{
        .command = "guillotine sim --code <hex> --chain <name>",
        .description = "Execute with that chain's context",
    }},
    .run = cmd_info.chains,
};

const bench = Command{
    .name = "bench",
    .description = "Microbenchmark bytecode execution in-process: median ns/op and MGas/s",
    .options = &(exec.options ++ [_]Param{
        jit_option,
        .{ .name = "iters", .kind = .integer, .description = "Timed calls", .default = "100" },
        .{ .name = "warmup", .kind = .integer, .description = "Untimed calls before measuring", .default = "10" },
    }),
    .output = &.{
        .{ .name = "median_ns_per_op", .kind = .integer, .description = "Median wall time of one call in nanoseconds" },
        .{ .name = "mean_ns_per_op", .kind = .integer, .description = "Mean wall time of one call" },
        .{ .name = "min_ns_per_op", .kind = .integer, .description = "Fastest call" },
        .{ .name = "max_ns_per_op", .kind = .integer, .description = "Slowest call" },
        .{ .name = "gas_used", .kind = .integer, .description = "Gas of one call, including intrinsic gas" },
        .{
            .name = "mgas_per_s",
            .kind = .number,
            .description = "gas_used per median call time, in millions of gas per second",
        },
        .{
            .name = "build_mode",
            .description = "Optimization mode of this binary; only ReleaseFast numbers are meaningful",
        },
    },
    .examples = &.{
        .{
            .command = "guillotine bench --code 0x602a60005260206000f3 --iters 1000",
            .description = "Time a small call",
        },
        .{ .command = "guillotine bench --code <hex> --jit --warmup 100", .description = "Time the native JIT" },
    },
    .cta = &.{.{
        .command = "zig build --release=fast",
        .description = "Build an optimized binary before trusting timings",
    }},
    .run = cmd_info.bench,
};

const disasm = Command{
    .name = "disasm",
    .description = "Disassemble bytecode into instructions, jump destinations and basic blocks",
    .options = &.{.{ .name = "code", .description = "Bytecode as hex", .required = true }},
    .output = &.{
        .{ .name = "size", .kind = .integer, .description = "Bytecode length in bytes" },
        .{ .name = "instruction_count", .kind = .integer, .description = "Instructions decoded" },
        .{ .name = "jumpdests", .kind = .array, .description = "Program counters of valid JUMPDESTs" },
        .{ .name = "basic_blocks", .kind = .array, .description = "Blocks: start pc, end pc, instruction count" },
        .{ .name = "instructions", .kind = .array, .description = "Rows: pc, op, arg (push data)" },
    },
    .examples = &.{.{ .command = "guillotine disasm --code 0x600456fe5b00", .description = "List opcodes and blocks" }},
    .cta = &.{.{ .command = "guillotine sim --code <hex>", .description = "Execute the bytecode" }},
    .run = cmd_info.disasm,
};

const skills_add = Command{
    .name = "skills add",
    .description = "Install this CLI as an agent Skill (SKILL.md)",
    .options = &.{
        .{ .name = "dir", .description = "Skills directory to write into (default: .agents/skills)" },
        .{ .name = "global", .kind = .boolean, .description = "Write to ~/.agents/skills" },
    },
    .output = &.{
        .{ .name = "path", .description = "File written" },
        .{ .name = "tokens", .kind = .integer, .description = "Estimated tokens of the skill" },
    },
    .examples = &.{.{ .command = "guillotine skills add --global", .description = "Install for every project" }},
    .tool = false,
    .run = builtins.skillsAdd,
};

const mcp_add = Command{
    .name = "mcp add",
    .description = "Register 'guillotine --mcp' as an MCP server",
    .options = &.{
        .{
            .name = "client",
            .description = "Client to configure; json only prints the config",
            .default = "json",
            .choices = &.{ "claude", "codex", "cursor", "json" },
        },
        .{ .name = "dry-run", .kind = .boolean, .description = "Print what would be written without writing" },
        .{ .name = "dir", .description = "Directory holding the client config (default: . or ~ for codex)" },
        .{ .name = "command", .description = "Path of the guillotine binary to register", .default = "guillotine" },
    },
    .output = &.{
        .{ .name = "registered", .kind = .boolean, .description = "True when a config file was written" },
        .{ .name = "path", .description = "Config file" },
        .{ .name = "config", .kind = .object, .description = "Server entry that was or would be written" },
    },
    .examples = &.{
        .{ .command = "guillotine mcp add --client claude", .description = "Write .mcp.json for Claude Code" },
        .{ .command = "guillotine mcp add --client codex --dry-run", .description = "Preview the Codex TOML table" },
    },
    .tool = false,
    .run = builtins.mcpAdd,
};

const completions = Command{
    .name = "completions",
    .description = "Generate a shell completion script",
    .args = &.{.{
        .name = "shell",
        .description = "Shell to generate for",
        .required = true,
        .choices = &.{ "bash", "zsh", "fish" },
    }},
    .examples = &.{.{
        .command = "eval \"$(guillotine completions zsh)\"",
        .description = "Enable completions in zsh",
    }},
    .tool = false,
    .run = builtins.completions,
};

const description =
    "Guillotine EVM command line: execute, trace, differentially check, benchmark and " ++
    "disassemble EVM bytecode, and look up supported chains.";

/// The registry for `version`.
pub fn cli(comptime version: []const u8) framework.Cli {
    return .{
        .name = "guillotine",
        .version = version,
        .description = description,
        .commands = &.{ sim, trace, diff, chains, bench, disasm, completions, mcp_add, skills_add },
    };
}

const testing = std.testing;

test "registry has the six EVM tools and three built-ins" {
    const registry = cli("0.0.0");
    var tools: usize = 0;
    for (registry.commands) |command| {
        if (command.tool) tools += 1;
    }
    try testing.expectEqual(@as(usize, 6), tools);
    try testing.expectEqual(@as(usize, 9), registry.commands.len);
    for ([_][]const u8{ "sim", "trace", "diff", "chains", "bench", "disasm" }) |name| {
        try testing.expect(registry.find(name).?.tool);
    }
    for ([_][]const u8{ "skills add", "mcp add", "completions" }) |name| {
        try testing.expect(!registry.find(name).?.tool);
    }
}

test "every command documents itself and has unique parameter names" {
    const registry = cli("0.0.0");
    for (registry.commands) |command| {
        try testing.expect(command.description.len > 0);
        try testing.expect(command.examples.len > 0);
        for (command.options, 0..) |option, i| {
            try testing.expect(option.description.len > 0);
            for (command.options[i + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, option.name, other.name));
            for (command.args) |arg| try testing.expect(!std.mem.eql(u8, option.name, arg.name));
        }
        for (command.examples) |example| {
            try testing.expect(std.mem.indexOf(u8, example.command, "guillotine") != null);
        }
    }
}
