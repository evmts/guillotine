const std = @import("std");
const primitives = @import("voltaire");
const Abi = primitives.Abi;
const c = @import("foundry_wrapper_c");

/// Compiler error codes matching the Rust enum
pub const ErrorCode = enum(i32) {
    Success = 0,
    SyntaxError = 1,
    VersionError = 2,
    ImportError = 3,
    IoError = 4,
    CompilationError = 5,
    InvalidInput = 6,
    Unknown = 99,
};

/// Compiler error
pub const CompilerError = struct {
    code: ErrorCode,
    message: []const u8,

    pub fn deinit(self: *CompilerError, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
    }
};

/// Compiler settings for configuration
pub const CompilerSettings = struct {
    optimizer_enabled: bool = true,
    optimizer_runs: u32 = 200,
    evm_version: ?[]const u8 = null,
    remappings: []const []const u8 = &.{},
    cache_enabled: bool = true,
    cache_path: ?[]const u8 = null,
    output_abi: bool = true,
    output_bytecode: bool = true,
    output_deployed_bytecode: bool = true,
    output_ast: bool = false,
};

/// Compiled contract information
pub const CompiledContract = struct {
    name: []const u8,
    abi: []const u8, // TODO: Fix zabi types integration
    bytecode: []const u8,
    deployed_bytecode: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CompiledContract, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        // TODO: Implement proper ABI cleanup when zabi integration is fixed
        allocator.free(self.abi);
        allocator.free(self.bytecode);
        allocator.free(self.deployed_bytecode);
    }
};

/// Compilation result
pub const CompilationResult = struct {
    contracts: []CompiledContract,
    errors: []CompilerError,
    warnings: []CompilerError,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CompilationResult) void {
        for (self.contracts) |*contract| {
            contract.deinit(self.allocator);
        }
        self.allocator.free(self.contracts);

        for (self.errors) |*err| {
            err.deinit(self.allocator);
        }
        self.allocator.free(self.errors);

        for (self.warnings) |*warning| {
            warning.deinit(self.allocator);
        }
        self.allocator.free(self.warnings);
    }
};

/// Main compiler struct
pub const Compiler = struct {
    /// Compile a Solidity file from the filesystem
    pub fn compile_file(
        allocator: std.mem.Allocator,
        file_path: []const u8,
        settings: CompilerSettings,
    ) !CompilationResult {
        const c_file_path = try allocator.dupeZ(u8, file_path);
        defer allocator.free(c_file_path);

        var owned_settings = try OwnedCSettings.init(&settings, allocator);
        defer owned_settings.deinit(allocator);

        var result_ptr: ?*c.foundry_CompilationResult = null;
        var error_ptr: ?*c.foundry_FoundryError = null;

        const success = c.foundry_compile_file(
            c_file_path.ptr,
            &owned_settings.raw,
            &result_ptr,
            &error_ptr,
        );

        if (success == 0) {
            defer c.foundry_free_error(error_ptr);
            if (error_ptr) |err| {
                _ = c.foundry_get_error_code(err);
                _ = c.foundry_get_error_message(err);
                return error.CompilationFailed;
            }
            return error.UnknownError;
        }

        defer c.foundry_free_compilation_result(result_ptr);
        return try convert_c_result(allocator, result_ptr.?);
    }

    /// Compile Solidity source code from memory
    pub fn compile_source(
        allocator: std.mem.Allocator,
        source_name: []const u8,
        source_content: []const u8,
        settings: CompilerSettings,
    ) !CompilationResult {
        const c_source_name = try allocator.dupeZ(u8, source_name);
        defer allocator.free(c_source_name);

        const c_source_content = try allocator.dupeZ(u8, source_content);
        defer allocator.free(c_source_content);

        var owned_settings = try OwnedCSettings.init(&settings, allocator);
        defer owned_settings.deinit(allocator);

        var result_ptr: ?*c.foundry_CompilationResult = null;
        var error_ptr: ?*c.foundry_FoundryError = null;

        const success = c.foundry_compile_source(
            c_source_name.ptr,
            c_source_content.ptr,
            &owned_settings.raw,
            &result_ptr,
            &error_ptr,
        );

        if (success == 0) {
            defer c.foundry_free_error(error_ptr);
            if (error_ptr) |err| {
                _ = c.foundry_get_error_code(err);
                _ = c.foundry_get_error_message(err);
                return error.CompilationFailed;
            }
            return error.UnknownError;
        }

        defer c.foundry_free_compilation_result(result_ptr);
        return try convert_c_result(allocator, result_ptr.?);
    }

    /// Install a specific Solidity compiler version
    pub fn install_solc_version(allocator: std.mem.Allocator, version: []const u8) !void {
        const c_version = try allocator.dupeZ(u8, version);
        defer allocator.free(c_version);
        var error_ptr: ?*c.foundry_FoundryError = null;

        const success = c.foundry_install_solc_version(c_version.ptr, &error_ptr);

        if (success == 0) {
            defer c.foundry_free_error(error_ptr);
            if (error_ptr) |err| {
                _ = c.foundry_get_error_code(err);
                _ = c.foundry_get_error_message(err);
                return error.VersionInstallFailed;
            }
            return error.UnknownError;
        }
    }

    /// Clear the compilation cache
    pub fn clear_cache(cache_path: ?[]const u8) !void {
        var c_cache_path: [*c]const u8 = null;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;

        if (cache_path) |path| {
            const c_path = try std.fmt.bufPrintZ(&path_buf, "{s}", .{path});
            c_cache_path = c_path.ptr;
        }

        var error_ptr: ?*c.foundry_FoundryError = null;
        const success = c.foundry_clear_cache(c_cache_path, &error_ptr);

        if (success == 0) {
            defer c.foundry_free_error(error_ptr);
            if (error_ptr) |err| {
                _ = c.foundry_get_error_code(err);
                _ = c.foundry_get_error_message(err);
                return error.CacheClearFailed;
            }
            return error.UnknownError;
        }
    }

    // Helper functions

    const OwnedCSettings = struct {
        raw: c.foundry_CompilerSettings,
        evm_version: ?[:0]u8 = null,
        cache_path: ?[:0]u8 = null,
        remapping_strs: [][]u8 = &.{},
        remapping_ptrs: [][*c]const u8 = &.{},

        fn init(settings: *const CompilerSettings, allocator: std.mem.Allocator) !OwnedCSettings {
            var out = OwnedCSettings{
                .raw = .{
                    .optimizer_enabled = settings.optimizer_enabled,
                    .optimizer_runs = settings.optimizer_runs,
                    .evm_version = null,
                    .remappings = null,
                    .cache_enabled = settings.cache_enabled,
                    .cache_path = null,
                    .output_abi = settings.output_abi,
                    .output_bytecode = settings.output_bytecode,
                    .output_deployed_bytecode = settings.output_deployed_bytecode,
                    .output_ast = settings.output_ast,
                },
            };
            errdefer out.deinit(allocator);

            if (settings.evm_version) |version| {
                const c_version = try allocator.dupeZ(u8, version);
                out.evm_version = c_version;
                out.raw.evm_version = c_version.ptr;
            }
            if (settings.cache_path) |path| {
                const c_path = try allocator.dupeZ(u8, path);
                out.cache_path = c_path;
                out.raw.cache_path = c_path.ptr;
            }
            if (settings.remappings.len > 0) {
                const strs = try allocator.alloc([]u8, settings.remappings.len);
                @memset(strs, &.{});
                out.remapping_strs = strs;
                const ptrs = try allocator.alloc([*c]const u8, settings.remappings.len + 1);
                out.remapping_ptrs = ptrs;
                for (settings.remappings, 0..) |remapping, i| {
                    const c_remapping = try allocator.dupeZ(u8, remapping);
                    strs[i] = c_remapping[0 .. c_remapping.len + 1];
                    ptrs[i] = c_remapping.ptr;
                }
                ptrs[settings.remappings.len] = null;
                out.raw.remappings = ptrs.ptr;
            }
            return out;
        }

        fn deinit(self: *OwnedCSettings, allocator: std.mem.Allocator) void {
            if (self.evm_version) |version| allocator.free(version);
            if (self.cache_path) |path| allocator.free(path);
            for (self.remapping_strs) |s| {
                if (s.len > 0) allocator.free(s);
            }
            if (self.remapping_strs.len > 0) allocator.free(self.remapping_strs);
            if (self.remapping_ptrs.len > 0) allocator.free(self.remapping_ptrs);
        }
    };

    fn safeCSpan(ptr: [*c]const u8) []const u8 {
        if (ptr == null) return "";
        return std.mem.span(ptr);
    }

    fn convert_c_result(allocator: std.mem.Allocator, c_result: *c.foundry_CompilationResult) !CompilationResult {
        const contracts = try allocator.alloc(CompiledContract, c_result.contracts_count);
        var built_contracts: usize = 0;
        errdefer {
            for (contracts[0..built_contracts]) |*contract| contract.deinit();
            allocator.free(contracts);
        }

        for (contracts, 0..) |*contract, i| {
            const c_contract = c_result.contracts[i];

            const abi_json_str = safeCSpan(c_contract.abi);
            const parsed_json = try std.json.parseFromSlice(std.json.Value, allocator, abi_json_str, .{});
            defer parsed_json.deinit();

            const name = try allocator.dupe(u8, safeCSpan(c_contract.name));
            errdefer allocator.free(name);
            const abi = try allocator.dupe(u8, abi_json_str);
            errdefer allocator.free(abi);
            const bytecode = try allocator.dupe(u8, safeCSpan(c_contract.bytecode));
            errdefer allocator.free(bytecode);
            const deployed_bytecode = try allocator.dupe(u8, safeCSpan(c_contract.deployed_bytecode));

            contract.* = CompiledContract{
                .name = name,
                .abi = abi,
                .bytecode = bytecode,
                .deployed_bytecode = deployed_bytecode,
                .allocator = allocator,
            };
            built_contracts = i + 1;
        }

        const errors = try allocator.alloc(CompilerError, c_result.errors_count);
        var built_errors: usize = 0;
        errdefer {
            for (errors[0..built_errors]) |*err| err.deinit(allocator);
            allocator.free(errors);
        }

        for (errors, 0..) |*err, i| {
            const c_error = c_result.errors[i];
            err.* = CompilerError{
                .code = @as(ErrorCode, @enumFromInt(@as(i32, @intCast(c_error.severity)))),
                .message = try allocator.dupe(u8, safeCSpan(c_error.message)),
            };
            built_errors = i + 1;
        }

        const warnings = try allocator.alloc(CompilerError, c_result.warnings_count);
        var built_warnings: usize = 0;
        errdefer {
            for (warnings[0..built_warnings]) |*warning| warning.deinit(allocator);
            allocator.free(warnings);
        }

        for (warnings, 0..) |*warning, i| {
            const c_warning = c_result.warnings[i];
            warning.* = CompilerError{
                .code = @as(ErrorCode, @enumFromInt(@as(i32, @intCast(c_warning.severity)))),
                .message = try allocator.dupe(u8, safeCSpan(c_warning.message)),
            };
            built_warnings = i + 1;
        }

        return CompilationResult{
            .contracts = contracts,
            .errors = errors,
            .warnings = warnings,
            .allocator = allocator,
        };
    }
};

// Comptime compilation API for use in build scripts
pub const ComptimeCompiler = struct {
    /// Compile a Solidity contract at compile time and return the ABI and bytecode
    pub fn compile(comptime _: []const u8) struct {
        abi: []const u8,
        bytecode: []const u8,
        deployed_bytecode: []const u8,
    } {
        @setEvalBranchQuota(1_000_000);

        // This is a simplified version for comptime usage
        // In reality, we'd need to invoke the Rust compiler at build time
        // For now, this is a placeholder that shows the intended API

        return .{
            .abi = "[]",
            .bytecode = "0x",
            .deployed_bytecode = "0x",
        };
    }
};

// Tests
test "compiler settings creation" {
    const allocator = std.testing.allocator;

    const settings = CompilerSettings{
        .optimizer_enabled = false,
        .optimizer_runs = 100,
        .evm_version = "paris",
        .remappings = &[_][]const u8{"@openzeppelin/=lib/openzeppelin-contracts/"},
        .cache_enabled = false,
        .output_ast = true,
    };

    var c_settings = try Compiler.create_c_settings(&settings, allocator);
    defer Compiler.free_c_settings(&c_settings, allocator);

    try std.testing.expect(c_settings.optimizer_enabled == false);
    try std.testing.expect(c_settings.optimizer_runs == 100);
    try std.testing.expect(c_settings.output_ast == true);
}

// TODO: Implement ABI function finding when zabi integration is fixed
// fn find_abi_function(abi: []const zabi_abitypes.AbiItem, name: []const u8) !zabi_abitypes.Function {
//     for (abi) |item| {
//         switch (item) {
//             .abiFunction => |func| {
//                 if (std.mem.eql(u8, func.name, name)) return func;
//             },
//             else => {},
//         }
//     }
//     std.debug.print("ABI function not found: {s}\n", .{name});
//     return error.AbiFunctionNotFound;
// }

// TODO: Implement full test when zabi integration is fixed
test "compile simple contract" {
    const allocator = std.testing.allocator;

    const source =
        \\// SPDX-License-Identifier: MIT
        \\pragma solidity ^0.8.0;
        \\
        \\contract SimpleStorage {
        \\    uint256 public value;
        \\
        \\    function setValue(uint256 _value) public {
        \\        value = _value;
        \\    }
        \\}
    ;

    const settings = CompilerSettings{};

    var result = try Compiler.compile_source(
        allocator,
        "SimpleStorage.sol",
        source,
        settings,
    );
    defer result.deinit();

    try std.testing.expect(result.contracts.len > 0);
    try std.testing.expect(result.errors.len == 0);

    const contract = result.contracts[0];
    try std.testing.expectEqualStrings("SimpleStorage", contract.name);
    try std.testing.expect(contract.abi.len > 0); // ABI JSON string should be present
    try std.testing.expect(contract.bytecode.len > 0);
    try std.testing.expect(contract.deployed_bytecode.len > 0);

    // Test that bytecode was generated and has expected structure
    // Note: The exact bytecode can vary between Solidity versions (e.g., 0.8.24 vs 0.8.30)
    // so we check for structure rather than exact values
    try std.testing.expect(contract.bytecode.len > 100);
    try std.testing.expect(contract.deployed_bytecode.len > 100);

    // Check that bytecode starts with expected pattern
    try std.testing.expect(std.mem.startsWith(u8, contract.bytecode, "0x608060405234"));
    try std.testing.expect(std.mem.startsWith(u8, contract.deployed_bytecode, "0x6080604052348015"));

    // Check that bytecode ends with metadata (contains "ipfs" hash and solc version)
    try std.testing.expect(std.mem.indexOf(u8, contract.bytecode, "6970667358") != null); // "ipfs" in hex
    try std.testing.expect(std.mem.indexOf(u8, contract.deployed_bytecode, "6970667358") != null);

    // Check for Solidity version marker in metadata (0.8.24 through 0.8.100)
    var found_version = false;
    var version: u8 = 24;
    while (version <= 100) : (version += 1) {
        var version_bytes: [16]u8 = undefined;
        const version_hex: u32 = 0x000800 + @as(u32, version);
        const version_str = try std.fmt.bufPrint(&version_bytes, "736f6c6343{x:0>6}", .{version_hex});
        if (std.mem.indexOf(u8, contract.bytecode, version_str) != null) {
            found_version = true;
            break;
        }
    }
    try std.testing.expect(found_version);

    // TODO: Implement ABI structure validation when zabi integration is complete
}
