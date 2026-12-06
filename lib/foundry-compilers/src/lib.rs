use foundry_compilers::{
    artifacts::{
        output_selection::OutputSelection, remappings::Remapping, EvmVersion, Optimizer, Settings,
        Severity, Source, Sources,
    },
    compilers::{multi::MultiCompiler, solc::Solc},
    ConfigurableArtifacts, ProjectBuilder, ProjectPathsConfig,
};
use libc::c_char;
use serde_json;
use std::{
    ffi::{CStr, CString},
    path::Path,
    ptr,
};

/// Error codes for C interop
#[repr(C)]
pub enum FoundryErrorCode {
    Success = 0,
    SyntaxError = 1,
    VersionError = 2,
    ImportError = 3,
    IoError = 4,
    CompilationError = 5,
    InvalidInput = 6,
    Unknown = 99,
}

/// Error structure for C interop
#[repr(C)]
pub struct FoundryError {
    pub message: *mut c_char,
    pub code: i32,
}

/// Convert a Rust String into a heap-allocated C string without panicking across FFI.
/// Interior NUL bytes are stripped so `CString::new` cannot fail on malformed diagnostics.
fn to_c_string_sanitized(value: String) -> *mut c_char {
    let clean = if value.as_bytes().contains(&0) {
        value.replace('\0', "")
    } else {
        value
    };
    match CString::new(clean) {
        Ok(cstr) => cstr.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

impl FoundryError {
    fn new(code: FoundryErrorCode, message: String) -> *mut Self {
        let error = Box::new(FoundryError {
            message: to_c_string_sanitized(message),
            code: code as i32,
        });
        Box::into_raw(error)
    }
}

/// Compiler settings for C interop
#[repr(C)]
pub struct CompilerSettings {
    pub optimizer_enabled: bool,
    pub optimizer_runs: u32,
    pub evm_version: *const c_char,       // "paris", "shanghai", etc.
    pub remappings: *const *const c_char, // NULL-terminated array
    pub cache_enabled: bool,
    pub cache_path: *const c_char, // Can be NULL
    pub output_abi: bool,
    pub output_bytecode: bool,
    pub output_deployed_bytecode: bool,
    pub output_ast: bool,
}

impl Default for CompilerSettings {
    fn default() -> Self {
        CompilerSettings {
            optimizer_enabled: true,
            optimizer_runs: 200,
            evm_version: ptr::null(),
            remappings: ptr::null(),
            cache_enabled: true,
            cache_path: ptr::null(),
            output_abi: true,
            output_bytecode: true,
            output_deployed_bytecode: true,
            output_ast: false,
        }
    }
}

struct ParsedSettings {
    optimizer_enabled: bool,
    optimizer_runs: u32,
    evm_version: Option<String>,
    remappings: Vec<String>,
    output_abi: bool,
    output_bytecode: bool,
    output_deployed_bytecode: bool,
    output_ast: bool,
}

impl ParsedSettings {
    /// Parse a validated non-null C `CompilerSettings` pointer into owned safe Rust data.
    ///
    /// # Safety
    /// `settings` must be a valid, non-null pointer to `CompilerSettings`. If `evm_version`
    /// is non-null, it must point to a valid NUL-terminated C string. If `remappings` is
    /// non-null, it must point to a NULL-terminated array of valid NUL-terminated C strings.
    unsafe fn from_raw(
        settings: *const CompilerSettings,
    ) -> Result<Self, (FoundryErrorCode, String)> {
        let raw = &*settings;

        let evm_version = if raw.evm_version.is_null() {
            None
        } else {
            let s = CStr::from_ptr(raw.evm_version).to_str().map_err(|_| {
                (
                    FoundryErrorCode::InvalidInput,
                    "Invalid EVM version encoding".to_string(),
                )
            })?;
            Some(s.to_owned())
        };

        let mut remappings = Vec::new();
        if !raw.remappings.is_null() {
            let mut i = 0;
            loop {
                let remapping_ptr = *raw.remappings.add(i);
                if remapping_ptr.is_null() {
                    break;
                }
                let remapping = CStr::from_ptr(remapping_ptr).to_str().map_err(|_| {
                    (
                        FoundryErrorCode::InvalidInput,
                        "Invalid remapping encoding".to_string(),
                    )
                })?;
                remappings.push(remapping.to_owned());
                i += 1;
            }
        }

        Ok(Self {
            optimizer_enabled: raw.optimizer_enabled,
            optimizer_runs: raw.optimizer_runs,
            evm_version,
            remappings,
            output_abi: raw.output_abi,
            output_bytecode: raw.output_bytecode,
            output_deployed_bytecode: raw.output_deployed_bytecode,
            output_ast: raw.output_ast,
        })
    }
}

/// Compiled contract data
#[repr(C)]
pub struct CompiledContract {
    pub name: *mut c_char,
    pub abi: *mut c_char,               // JSON string
    pub bytecode: *mut c_char,          // Hex string
    pub deployed_bytecode: *mut c_char, // Hex string
}

/// Compilation result
#[repr(C)]
pub struct CompilationResult {
    pub contracts: *mut CompiledContract,
    pub contracts_count: usize,
    pub errors: *mut CompilerError,
    pub errors_count: usize,
    pub warnings: *mut CompilerError,
    pub warnings_count: usize,
}

/// Compiler error/warning
#[repr(C)]
pub struct CompilerError {
    pub message: *mut c_char,
    pub severity: i32,
    pub error_code: u64,
    pub source_location: *mut c_char, // Can be NULL
}

/// Free a FoundryError
#[no_mangle]
pub unsafe extern "C" fn foundry_free_error(error: *mut FoundryError) {
    if !error.is_null() {
        let error = Box::from_raw(error);
        if !error.message.is_null() {
            let _ = CString::from_raw(error.message);
        }
    }
}

/// Get error message
#[no_mangle]
pub unsafe extern "C" fn foundry_get_error_message(error: *const FoundryError) -> *const c_char {
    if error.is_null() {
        return ptr::null();
    }
    (*error).message
}

/// Get error code
#[no_mangle]
pub unsafe extern "C" fn foundry_get_error_code(error: *const FoundryError) -> i32 {
    if error.is_null() {
        return -1;
    }
    (*error).code
}

unsafe fn write_out<T>(slot: *mut *mut T, value: impl FnOnce() -> *mut T) {
    if !slot.is_null() {
        *slot = value();
    }
}

/// Compile a single Solidity file
#[no_mangle]
pub unsafe extern "C" fn foundry_compile_file(
    file_path: *const c_char,
    settings: *const CompilerSettings,
    out_result: *mut *mut CompilationResult,
    out_error: *mut *mut FoundryError,
) -> i32 {
    write_out(out_error, ptr::null_mut);
    write_out(out_result, ptr::null_mut);

    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if file_path.is_null() || settings.is_null() || out_result.is_null() {
            write_out(out_error, || {
                FoundryError::new(
                    FoundryErrorCode::InvalidInput,
                    "Invalid input parameters".to_string(),
                )
            });
            return 0;
        }

        let file_path_str = match CStr::from_ptr(file_path).to_str() {
            Ok(s) => s,
            Err(_) => {
                write_out(out_error, || {
                    FoundryError::new(
                        FoundryErrorCode::InvalidInput,
                        "Invalid file path encoding".to_string(),
                    )
                });
                return 0;
            }
        };

        let parsed_settings = match ParsedSettings::from_raw(settings) {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                write_out(out_error, || FoundryError::new(code, message));
                return 0;
            }
        };

        match build_and_compile_file(file_path_str, &parsed_settings) {
            Ok(compilation_result) => {
                *out_result = Box::into_raw(Box::new(compilation_result));
                1
            }
            Err(err) => {
                if out_error.is_null() {
                    foundry_free_error(err);
                } else {
                    *out_error = err;
                }
                0
            }
        }
    }));

    match outcome {
        Ok(rc) => rc,
        Err(payload) => {
            std::mem::forget(payload);
            write_out(out_error, || {
                FoundryError::new(
                    FoundryErrorCode::Unknown,
                    "Internal panic during compilation".to_string(),
                )
            });
            0
        }
    }
}

/// Compile source code from memory
#[no_mangle]
pub unsafe extern "C" fn foundry_compile_source(
    source_name: *const c_char,
    source_content: *const c_char,
    settings: *const CompilerSettings,
    out_result: *mut *mut CompilationResult,
    out_error: *mut *mut FoundryError,
) -> i32 {
    write_out(out_error, ptr::null_mut);
    write_out(out_result, ptr::null_mut);

    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if source_name.is_null()
            || source_content.is_null()
            || settings.is_null()
            || out_result.is_null()
        {
            write_out(out_error, || {
                FoundryError::new(
                    FoundryErrorCode::InvalidInput,
                    "Invalid input parameters".to_string(),
                )
            });
            return 0;
        }

        let name = match CStr::from_ptr(source_name).to_str() {
            Ok(s) => s,
            Err(_) => {
                write_out(out_error, || {
                    FoundryError::new(
                        FoundryErrorCode::InvalidInput,
                        "Invalid source name encoding".to_string(),
                    )
                });
                return 0;
            }
        };

        let content = match CStr::from_ptr(source_content).to_str() {
            Ok(s) => s,
            Err(_) => {
                write_out(out_error, || {
                    FoundryError::new(
                        FoundryErrorCode::InvalidInput,
                        "Invalid source content encoding".to_string(),
                    )
                });
                return 0;
            }
        };

        let parsed_settings = match ParsedSettings::from_raw(settings) {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                write_out(out_error, || FoundryError::new(code, message));
                return 0;
            }
        };

        match build_and_compile_source(name, content, &parsed_settings) {
            Ok(compilation_result) => {
                *out_result = Box::into_raw(Box::new(compilation_result));
                1
            }
            Err(err) => {
                if out_error.is_null() {
                    foundry_free_error(err);
                } else {
                    *out_error = err;
                }
                0
            }
        }
    }));

    match outcome {
        Ok(rc) => rc,
        Err(payload) => {
            std::mem::forget(payload);
            write_out(out_error, || {
                FoundryError::new(
                    FoundryErrorCode::Unknown,
                    "Internal panic during compilation".to_string(),
                )
            });
            0
        }
    }
}

/// Install a specific Solidity compiler version
#[no_mangle]
pub unsafe extern "C" fn foundry_install_solc_version(
    version_str: *const c_char,
    out_error: *mut *mut FoundryError,
) -> i32 {
    write_out(out_error, ptr::null_mut);

    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if version_str.is_null() {
            write_out(out_error, || {
                FoundryError::new(
                    FoundryErrorCode::InvalidInput,
                    "Version string is null".to_string(),
                )
            });
            return 0;
        }

        let version = match CStr::from_ptr(version_str).to_str() {
            Ok(s) => s,
            Err(_) => {
                write_out(out_error, || {
                    FoundryError::new(
                        FoundryErrorCode::InvalidInput,
                        "Invalid version string encoding".to_string(),
                    )
                });
                return 0;
            }
        };

        match version.parse::<semver::Version>() {
            Ok(ver) => match Solc::find_or_install(&ver) {
                Ok(_) => 1,
                Err(e) => {
                    write_out(out_error, || {
                        FoundryError::new(
                            FoundryErrorCode::VersionError,
                            format!("Failed to install solc version {}: {}", version, e),
                        )
                    });
                    0
                }
            },
            Err(e) => {
                write_out(out_error, || {
                    FoundryError::new(
                        FoundryErrorCode::VersionError,
                        format!("Invalid version string '{}': {}", version, e),
                    )
                });
                0
            }
        }
    }));

    match outcome {
        Ok(rc) => rc,
        Err(payload) => {
            std::mem::forget(payload);
            write_out(out_error, || {
                FoundryError::new(
                    FoundryErrorCode::Unknown,
                    "Internal panic during version install".to_string(),
                )
            });
            0
        }
    }
}

/// Free a string allocated by Rust
#[no_mangle]
pub unsafe extern "C" fn foundry_free_string(str: *mut c_char) {
    if !str.is_null() {
        let _ = CString::from_raw(str);
    }
}

/// Free compilation result
#[no_mangle]
pub unsafe extern "C" fn foundry_free_compilation_result(result: *mut CompilationResult) {
    if result.is_null() {
        return;
    }

    let result = Box::from_raw(result);

    // Free contracts
    if !result.contracts.is_null() {
        let contracts = std::slice::from_raw_parts_mut(result.contracts, result.contracts_count);
        for contract in contracts {
            foundry_free_string(contract.name);
            foundry_free_string(contract.abi);
            foundry_free_string(contract.bytecode);
            foundry_free_string(contract.deployed_bytecode);
        }
        let _ = Vec::from_raw_parts(
            result.contracts,
            result.contracts_count,
            result.contracts_count,
        );
    }

    // Free errors
    if !result.errors.is_null() {
        let errors = std::slice::from_raw_parts_mut(result.errors, result.errors_count);
        for error in errors {
            foundry_free_string(error.message);
            foundry_free_string(error.source_location);
        }
        let _ = Vec::from_raw_parts(result.errors, result.errors_count, result.errors_count);
    }

    // Free warnings
    if !result.warnings.is_null() {
        let warnings = std::slice::from_raw_parts_mut(result.warnings, result.warnings_count);
        for warning in warnings {
            foundry_free_string(warning.message);
            foundry_free_string(warning.source_location);
        }
        let _ = Vec::from_raw_parts(
            result.warnings,
            result.warnings_count,
            result.warnings_count,
        );
    }
}

/// Clear compilation cache
#[no_mangle]
pub unsafe extern "C" fn foundry_clear_cache(
    cache_path: *const c_char,
    out_error: *mut *mut FoundryError,
) -> i32 {
    write_out(out_error, ptr::null_mut);

    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let cache_path_str = if cache_path.is_null() {
            ".cache"
        } else {
            match CStr::from_ptr(cache_path).to_str() {
                Ok(s) => s,
                Err(_) => {
                    write_out(out_error, || {
                        FoundryError::new(
                            FoundryErrorCode::InvalidInput,
                            "Invalid cache path encoding".to_string(),
                        )
                    });
                    return 0;
                }
            }
        };

        match std::fs::remove_dir_all(cache_path_str) {
            Ok(_) => 1,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => 1,
            Err(e) => {
                write_out(out_error, || {
                    FoundryError::new(
                        FoundryErrorCode::IoError,
                        format!("Failed to clear cache: {}", e),
                    )
                });
                0
            }
        }
    }));

    match outcome {
        Ok(rc) => rc,
        Err(payload) => {
            std::mem::forget(payload);
            write_out(out_error, || {
                FoundryError::new(
                    FoundryErrorCode::Unknown,
                    "Internal panic during cache clear".to_string(),
                )
            });
            0
        }
    }
}

// Internal helper functions

fn build_and_compile_file(
    file_path: &str,
    settings: &ParsedSettings,
) -> Result<CompilationResult, *mut FoundryError> {
    let parent = Path::new(file_path).parent().unwrap_or(Path::new("."));

    let paths = ProjectPathsConfig::dapptools(parent).map_err(|e| {
        FoundryError::new(
            FoundryErrorCode::IoError,
            format!("Failed to create project paths: {}", e),
        )
    })?;

    let mut builder = ProjectBuilder::<MultiCompiler, ConfigurableArtifacts>::default();
    builder = builder.paths(paths);

    // Apply settings to builder
    let mut solc_settings = Settings::default();
    apply_settings_to_solc(&mut solc_settings, settings);

    let project = builder.build(MultiCompiler::default()).map_err(|e| {
        FoundryError::new(
            FoundryErrorCode::CompilationError,
            format!("Failed to build project: {}", e),
        )
    })?;

    let output = project.compile_file(file_path).map_err(|e| {
        FoundryError::new(
            FoundryErrorCode::CompilationError,
            format!("Compilation failed: {}", e),
        )
    })?;

    process_output(output)
}

fn build_and_compile_source(
    name: &str,
    content: &str,
    settings: &ParsedSettings,
) -> Result<CompilationResult, *mut FoundryError> {
    let mut sources = Sources::new();
    sources.insert(name.into(), Source::new(content));

    let temp_dir = tempfile::tempdir().map_err(|e| {
        FoundryError::new(
            FoundryErrorCode::IoError,
            format!("Failed to create temp directory: {}", e),
        )
    })?;

    let paths = ProjectPathsConfig::dapptools(temp_dir.path()).map_err(|e| {
        FoundryError::new(
            FoundryErrorCode::IoError,
            format!("Failed to create project paths: {}", e),
        )
    })?;

    let mut builder = ProjectBuilder::<MultiCompiler, ConfigurableArtifacts>::default();
    builder = builder.paths(paths);

    // Apply settings to builder
    let mut solc_settings = Settings::default();
    apply_settings_to_solc(&mut solc_settings, settings);

    let project = builder.build(MultiCompiler::default()).map_err(|e| {
        FoundryError::new(
            FoundryErrorCode::CompilationError,
            format!("Failed to build project: {}", e),
        )
    })?;

    let output = foundry_compilers::project::ProjectCompiler::with_sources(&project, sources)
        .map_err(|e| {
            FoundryError::new(
                FoundryErrorCode::CompilationError,
                format!("Failed to create compiler: {}", e),
            )
        })?
        .compile()
        .map_err(|e| {
            FoundryError::new(
                FoundryErrorCode::CompilationError,
                format!("Compilation failed: {}", e),
            )
        })?;

    process_output(output)
}

fn apply_settings_to_solc(solc_settings: &mut Settings, settings: &ParsedSettings) {
    // Apply optimizer settings
    solc_settings.optimizer = Optimizer {
        enabled: Some(settings.optimizer_enabled),
        runs: Some(settings.optimizer_runs as usize),
        details: None,
    };

    // Apply EVM version
    if let Some(evm_version) = &settings.evm_version {
        if let Ok(version) = evm_version.parse::<EvmVersion>() {
            solc_settings.evm_version = Some(version);
        }
    }

    // Apply remappings
    if !settings.remappings.is_empty() {
        solc_settings.remappings = settings
            .remappings
            .iter()
            .filter_map(|remapping| remapping.parse::<Remapping>().ok())
            .collect();
    }

    // Apply output selection
    let mut selections = Vec::new();

    if settings.output_abi {
        selections.push("abi".to_string());
    }
    if settings.output_bytecode {
        selections.push("evm.bytecode".to_string());
        selections.push("evm.bytecode.object".to_string());
    }
    if settings.output_deployed_bytecode {
        selections.push("evm.deployedBytecode".to_string());
        selections.push("evm.deployedBytecode.object".to_string());
    }
    if settings.output_ast {
        selections.push("ast".to_string());
    }

    if !selections.is_empty() {
        solc_settings.output_selection = OutputSelection::common_output_selection(selections);
    } else {
        solc_settings.output_selection = OutputSelection::default_output_selection();
    }
}

fn process_output(
    output: foundry_compilers::ProjectCompileOutput<MultiCompiler, ConfigurableArtifacts>,
) -> Result<CompilationResult, *mut FoundryError> {
    let mut contracts = Vec::new();
    let mut errors = Vec::new();
    let mut warnings = Vec::new();

    // Process contracts
    for (artifact_id, contract) in output.clone().into_artifacts() {
        let name = format!("{}", artifact_id.name);

        let abi_str = contract
            .abi
            .as_ref()
            .map(|abi| serde_json::to_string(abi).unwrap_or_default())
            .unwrap_or_default();

        let bytecode_str = contract
            .bytecode
            .as_ref()
            .map(|b| match &b.object {
                foundry_compilers::artifacts::BytecodeObject::Bytecode(bytes) => {
                    format!("0x{}", hex::encode(bytes))
                }
                foundry_compilers::artifacts::BytecodeObject::Unlinked(s) => {
                    format!("0x{}", s)
                }
            })
            .unwrap_or_default();

        let deployed_bytecode_str = contract
            .deployed_bytecode
            .as_ref()
            .and_then(|b| b.bytecode.as_ref())
            .map(|b| match &b.object {
                foundry_compilers::artifacts::BytecodeObject::Bytecode(bytes) => {
                    format!("0x{}", hex::encode(bytes))
                }
                foundry_compilers::artifacts::BytecodeObject::Unlinked(s) => {
                    format!("0x{}", s)
                }
            })
            .unwrap_or_default();

        contracts.push(CompiledContract {
            name: to_c_string_sanitized(name),
            abi: to_c_string_sanitized(abi_str),
            bytecode: to_c_string_sanitized(bytecode_str),
            deployed_bytecode: to_c_string_sanitized(deployed_bytecode_str),
        });
    }

    // Process errors and warnings
    use foundry_compilers::compilers::multi::MultiCompilerError;

    for error in output.output().errors.iter() {
        let (message, severity, error_code, source_location) = match error {
            MultiCompilerError::Solc(solc_error) => (
                solc_error.message.clone(),
                match solc_error.severity {
                    Severity::Error => 2,
                    Severity::Warning => 1,
                    Severity::Info => 0,
                },
                solc_error.error_code.unwrap_or(0),
                solc_error
                    .source_location
                    .as_ref()
                    .map(|loc| format!("{}:{}:{}", loc.file, loc.start, loc.end)),
            ),
            MultiCompilerError::Vyper(vyper_error) => (
                vyper_error.to_string(),
                2,    // Vyper errors are always errors, not warnings
                0,    // Vyper doesn't have error codes
                None, // Vyper error structure is different
            ),
        };

        if severity != 1 && severity != 2 {
            continue;
        }

        let compiler_error = CompilerError {
            message: to_c_string_sanitized(message),
            severity,
            error_code,
            source_location: source_location
                .map(to_c_string_sanitized)
                .unwrap_or(ptr::null_mut()),
        };

        if severity == 2 {
            errors.push(compiler_error);
        } else {
            warnings.push(compiler_error);
        }
    }

    // Convert to raw pointers
    let (contracts_ptr, contracts_count) = if contracts.is_empty() {
        (ptr::null_mut(), 0)
    } else {
        let count = contracts.len();
        let mut contracts = contracts.into_boxed_slice();
        let ptr = contracts.as_mut_ptr();
        std::mem::forget(contracts);
        (ptr, count)
    };

    let (errors_ptr, errors_count) = if errors.is_empty() {
        (ptr::null_mut(), 0)
    } else {
        let count = errors.len();
        let mut errors = errors.into_boxed_slice();
        let ptr = errors.as_mut_ptr();
        std::mem::forget(errors);
        (ptr, count)
    };

    let (warnings_ptr, warnings_count) = if warnings.is_empty() {
        (ptr::null_mut(), 0)
    } else {
        let count = warnings.len();
        let mut warnings = warnings.into_boxed_slice();
        let ptr = warnings.as_mut_ptr();
        std::mem::forget(warnings);
        (ptr, count)
    };

    Ok(CompilationResult {
        contracts: contracts_ptr,
        contracts_count,
        errors: errors_ptr,
        errors_count,
        warnings: warnings_ptr,
        warnings_count,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_error_creation_and_cleanup() {
        unsafe {
            let error = FoundryError::new(FoundryErrorCode::SyntaxError, "Test error".to_string());

            assert_eq!(
                foundry_get_error_code(error),
                FoundryErrorCode::SyntaxError as i32
            );

            let message = CStr::from_ptr(foundry_get_error_message(error))
                .to_str()
                .unwrap();
            assert_eq!(message, "Test error");

            foundry_free_error(error);
        }
    }

    #[test]
    fn test_error_with_interior_nul_does_not_panic() {
        unsafe {
            let error = FoundryError::new(
                FoundryErrorCode::InvalidInput,
                "bad\0diagnostic".to_string(),
            );
            let message = CStr::from_ptr(foundry_get_error_message(error))
                .to_str()
                .unwrap();
            assert_eq!(message, "baddiagnostic");
            foundry_free_error(error);
        }
    }

    #[test]
    fn test_compile_simple_contract() {
        use std::ffi::CString;
        use std::ptr;

        unsafe {
            let source_name = CString::new("Test.sol").unwrap();
            let source_content = CString::new(
                r#"
                // SPDX-License-Identifier: MIT
                pragma solidity ^0.8.0;
                
                contract Test {
                    uint256 public value;
                    
                    function setValue(uint256 _value) public {
                        value = _value;
                    }
                }
            "#,
            )
            .unwrap();

            let settings = CompilerSettings::default();
            let mut result: *mut CompilationResult = ptr::null_mut();
            let mut error: *mut FoundryError = ptr::null_mut();

            let success = foundry_compile_source(
                source_name.as_ptr(),
                source_content.as_ptr(),
                &settings,
                &mut result,
                &mut error,
            );

            if success == 0 && !error.is_null() {
                let msg = CStr::from_ptr(foundry_get_error_message(error))
                    .to_str()
                    .unwrap();
                eprintln!("Compilation failed: {}", msg);
                foundry_free_error(error);
            }

            assert_eq!(success, 1, "Compilation should succeed");
            assert!(!result.is_null(), "Result should not be null");
            assert!(error.is_null(), "Error should be null");

            if !result.is_null() {
                let result_ref = &*result;
                assert!(
                    result_ref.contracts_count > 0,
                    "Should have compiled contracts"
                );
                assert_eq!(result_ref.errors_count, 0, "Should have no errors");

                foundry_free_compilation_result(result);
            }
        }
    }

    #[test]
    fn test_parsed_settings_from_raw_and_apply() {
        let evm_version = CString::new("shanghai").unwrap();
        let remap1 = CString::new("@oz/=lib/openzeppelin/").unwrap();
        let remap2 = CString::new("forge-std/=lib/forge-std/src/").unwrap();
        let remappings = [remap1.as_ptr(), remap2.as_ptr(), ptr::null()];

        let raw = CompilerSettings {
            optimizer_enabled: true,
            optimizer_runs: 500,
            evm_version: evm_version.as_ptr(),
            remappings: remappings.as_ptr(),
            cache_enabled: false,
            cache_path: ptr::null(),
            output_abi: true,
            output_bytecode: true,
            output_deployed_bytecode: false,
            output_ast: true,
        };

        let parsed = match unsafe { ParsedSettings::from_raw(&raw) } {
            Ok(parsed) => parsed,
            Err((_, msg)) => panic!("unexpected parse error: {}", msg),
        };
        assert!(parsed.optimizer_enabled);
        assert_eq!(parsed.optimizer_runs, 500);
        assert_eq!(parsed.evm_version.as_deref(), Some("shanghai"));
        assert_eq!(
            parsed.remappings,
            vec!["@oz/=lib/openzeppelin/", "forge-std/=lib/forge-std/src/"]
        );

        let mut solc_settings = Settings::default();
        apply_settings_to_solc(&mut solc_settings, &parsed);
        assert_eq!(solc_settings.optimizer.enabled, Some(true));
        assert_eq!(solc_settings.optimizer.runs, Some(500));
        assert_eq!(solc_settings.evm_version, Some(EvmVersion::Shanghai));
        assert_eq!(solc_settings.remappings.len(), 2);
    }

    #[test]
    fn test_parsed_settings_rejects_invalid_utf8() {
        let bad_bytes: [u8; 2] = [0xff, 0x00];
        let raw = CompilerSettings {
            evm_version: bad_bytes.as_ptr() as *const c_char,
            ..CompilerSettings::default()
        };

        let err = unsafe { ParsedSettings::from_raw(&raw) }.err().unwrap();
        assert_eq!(err.0 as i32, FoundryErrorCode::InvalidInput as i32);
        assert_eq!(err.1, "Invalid EVM version encoding");

        let bad_remaps = [bad_bytes.as_ptr() as *const c_char, ptr::null()];
        let raw_remap = CompilerSettings {
            remappings: bad_remaps.as_ptr(),
            ..CompilerSettings::default()
        };

        let err_remap = unsafe { ParsedSettings::from_raw(&raw_remap) }.err().unwrap();
        assert_eq!(err_remap.0 as i32, FoundryErrorCode::InvalidInput as i32);
        assert_eq!(err_remap.1, "Invalid remapping encoding");
    }

    #[test]
    fn test_write_out_null_slot_does_not_evaluate_factory() {
        let mut called = false;
        unsafe {
            write_out(ptr::null_mut::<*mut FoundryError>(), || {
                called = true;
                ptr::null_mut()
            });
        }
        assert!(!called);
    }
}
