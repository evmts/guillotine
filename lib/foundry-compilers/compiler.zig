const std = @import("std");
const c = @import("foundry_wrapper_c");

/// Compiler error codes matching the Rust `FoundryErrorCode` enum.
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

/// Diagnostic severity matching `foundry_CompilerError.severity`.
pub const Severity = enum(i32) {
    Info = 0,
    Warning = 1,
    Error = 2,
};

/// Compiler diagnostic (error or warning).
pub const CompilerError = struct {
    severity: Severity,
    error_code: u64,
    message: []const u8,
    source_location: ?[]const u8 = null,

    pub fn deinit(self: *CompilerError, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
        if (self.source_location) |loc| allocator.free(loc);
    }
};

/// Compiler settings for configuration.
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

/// Compiled contract information.
pub const CompiledContract = struct {
    name: []const u8,
    abi: []const u8,
    bytecode: []const u8,
    deployed_bytecode: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *CompiledContract, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.abi);
        allocator.free(self.bytecode);
        allocator.free(self.deployed_bytecode);
    }
};

/// Compilation result.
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

pub const CompileError = error{
    SyntaxError,
    VersionError,
    ImportError,
    IoError,
    CompilationFailed,
    InvalidInput,
    VersionInstallFailed,
    CacheClearFailed,
    UnknownError,
};

fn errorFromC(err_ptr: ?*c.foundry_FoundryError, fallback: CompileError) CompileError {
    const err = err_ptr orelse return error.UnknownError;
    return switch (c.foundry_get_error_code(err)) {
        1 => error.SyntaxError,
        2 => error.VersionError,
        3 => error.ImportError,
        4 => error.IoError,
        5 => error.CompilationFailed,
        6 => error.InvalidInput,
        else => fallback,
    };
}

fn severityFromC(raw: i32) Severity {
    return switch (raw) {
        0 => .Info,
        1 => .Warning,
        2 => .Error,
        else => .Error,
    };
}

/// Main compiler wrapper over the Foundry Rust FFI bridge.
pub const Compiler = struct {
    /// Compile a Solidity file from the filesystem.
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
            return errorFromC(error_ptr, error.CompilationFailed);
        }

        defer c.foundry_free_compilation_result(result_ptr);
        return try convert_c_result(allocator, result_ptr.?);
    }

    /// Compile Solidity source code from memory.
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
            return errorFromC(error_ptr, error.CompilationFailed);
        }

        defer c.foundry_free_compilation_result(result_ptr);
        return try convert_c_result(allocator, result_ptr.?);
    }

    /// Install a specific Solidity compiler version.
    pub fn install_solc_version(allocator: std.mem.Allocator, version: []const u8) !void {
        const c_version = try allocator.dupeZ(u8, version);
        defer allocator.free(c_version);
        var error_ptr: ?*c.foundry_FoundryError = null;

        const success = c.foundry_install_solc_version(c_version.ptr, &error_ptr);

        if (success == 0) {
            defer c.foundry_free_error(error_ptr);
            return errorFromC(error_ptr, error.VersionInstallFailed);
        }
    }

    /// Clear the compilation cache.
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
            return errorFromC(error_ptr, error.CacheClearFailed);
        }
    }

    pub const OwnedCSettings = struct {
        raw: c.foundry_CompilerSettings,
        evm_version: ?[:0]u8 = null,
        cache_path: ?[:0]u8 = null,
        remapping_strs: [][]u8 = &.{},
        remapping_ptrs: [][*c]const u8 = &.{},

        pub fn init(settings: *const CompilerSettings, allocator: std.mem.Allocator) !OwnedCSettings {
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

        pub fn deinit(self: *OwnedCSettings, allocator: std.mem.Allocator) void {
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

    fn convertContracts(
        allocator: std.mem.Allocator,
        c_contracts: [*c]c.foundry_CompiledContract,
        count: usize,
    ) ![]CompiledContract {
        const contracts = try allocator.alloc(CompiledContract, count);
        var built: usize = 0;
        errdefer {
            for (contracts[0..built]) |*contract| contract.deinit(allocator);
            allocator.free(contracts);
        }
        for (contracts, 0..) |*contract, i| {
            const c_contract = c_contracts[i];
            const abi_json_str = safeCSpan(c_contract.abi);
            if (abi_json_str.len > 0) {
                const parsed_json = try std.json.parseFromSlice(std.json.Value, allocator, abi_json_str, .{});
                defer parsed_json.deinit();
            }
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
            built = i + 1;
        }
        return contracts;
    }

    fn convertDiagnostics(
        allocator: std.mem.Allocator,
        c_items: [*c]c.foundry_CompilerError,
        count: usize,
    ) ![]CompilerError {
        const items = try allocator.alloc(CompilerError, count);
        var built: usize = 0;
        errdefer {
            for (items[0..built]) |*item| item.deinit(allocator);
            allocator.free(items);
        }
        for (items, 0..) |*item, i| {
            const c_err = c_items[i];
            const message = try allocator.dupe(u8, safeCSpan(c_err.message));
            errdefer allocator.free(message);
            const source_location: ?[]const u8 = if (c_err.source_location != null)
                try allocator.dupe(u8, safeCSpan(c_err.source_location))
            else
                null;
            item.* = CompilerError{
                .severity = severityFromC(c_err.severity),
                .error_code = c_err.error_code,
                .message = message,
                .source_location = source_location,
            };
            built = i + 1;
        }
        return items;
    }

    fn convert_c_result(allocator: std.mem.Allocator, c_result: *c.foundry_CompilationResult) !CompilationResult {
        const contracts = try convertContracts(allocator, c_result.contracts, c_result.contracts_count);
        errdefer {
            for (contracts) |*contract| contract.deinit(allocator);
            allocator.free(contracts);
        }
        const errors = try convertDiagnostics(allocator, c_result.errors, c_result.errors_count);
        errdefer {
            for (errors) |*err| err.deinit(allocator);
            allocator.free(errors);
        }
        const warnings = try convertDiagnostics(allocator, c_result.warnings, c_result.warnings_count);
        return CompilationResult{
            .contracts = contracts,
            .errors = errors,
            .warnings = warnings,
            .allocator = allocator,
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
        .cache_path = "/tmp/cache",
        .output_ast = true,
    };

    var owned = try Compiler.OwnedCSettings.init(&settings, allocator);
    defer owned.deinit(allocator);

    try std.testing.expectEqual(false, owned.raw.optimizer_enabled);
    try std.testing.expectEqual(@as(u32, 100), owned.raw.optimizer_runs);
    try std.testing.expectEqual(false, owned.raw.cache_enabled);
    try std.testing.expectEqual(true, owned.raw.output_ast);
    try std.testing.expectEqualStrings("paris", std.mem.span(owned.raw.evm_version));
    try std.testing.expectEqualStrings("/tmp/cache", std.mem.span(owned.raw.cache_path));
}

test "convert_c_result handles empty ABI and structured diagnostics" {
    const allocator = std.testing.allocator;
    var name = "NoAbi".*;
    var empty = "".*;
    var code = "0x6000".*;
    var err_msg = "unused variable".*;
    var loc = "Test.sol:10:20".*;
    var contracts = [_]c.foundry_CompiledContract{.{
        .name = @ptrCast(&name),
        .abi = @ptrCast(&empty),
        .bytecode = @ptrCast(&code),
        .deployed_bytecode = @ptrCast(&code),
    }};
    var warnings = [_]c.foundry_CompilerError{.{
        .message = @ptrCast(&err_msg),
        .severity = 1,
        .error_code = 2072,
        .source_location = @ptrCast(&loc),
    }};
    var raw = c.foundry_CompilationResult{
        .contracts = &contracts,
        .contracts_count = 1,
        .errors = null,
        .errors_count = 0,
        .warnings = &warnings,
        .warnings_count = 1,
    };

    var res = try Compiler.convert_c_result(allocator, &raw);
    defer res.deinit();

    try std.testing.expectEqual(@as(usize, 1), res.contracts.len);
    try std.testing.expectEqualStrings("NoAbi", res.contracts[0].name);
    try std.testing.expectEqualStrings("", res.contracts[0].abi);
    try std.testing.expectEqual(@as(usize, 1), res.warnings.len);
    try std.testing.expectEqual(Severity.Warning, res.warnings[0].severity);
    try std.testing.expectEqual(@as(u64, 2072), res.warnings[0].error_code);
    try std.testing.expectEqualStrings("Test.sol:10:20", res.warnings[0].source_location.?);
}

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
    try std.testing.expect(contract.abi.len > 0);
    try std.testing.expect(contract.bytecode.len > 100);
    try std.testing.expect(contract.deployed_bytecode.len > 100);
    try std.testing.expect(std.mem.startsWith(u8, contract.bytecode, "0x608060405234"));
    try std.testing.expect(std.mem.startsWith(u8, contract.deployed_bytecode, "0x6080604052348015"));
}
