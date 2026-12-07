use foundry_compilers::{
    artifacts::{
        output_selection::OutputSelection, remappings::Remapping, EvmVersion, Optimizer, Settings,
        Severity, Source, Sources,
    },
    compilers::{
        multi::{MultiCompiler, MultiCompilerError, MultiCompilerSettings},
        solc::{Solc, SolcSettings},
    },
    ConfigurableArtifacts, ProjectBuilder, ProjectPathsConfig,
};
use libc::c_char;
use std::{
    ffi::{CStr, CString},
    path::{Path, PathBuf},
    ptr,
};

/// Error codes for C interop
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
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

/// Convert a Rust String into a validated CString (stripping interior NUL bytes).
fn to_sanitized_cstring(value: String) -> CString {
    let clean = if value.as_bytes().contains(&0) {
        value.replace('\0', "")
    } else {
        value
    };
    CString::new(clean).unwrap_or_default()
}

impl FoundryError {
    fn new(code: FoundryErrorCode, message: String) -> *mut Self {
        let error = Box::new(FoundryError {
            message: to_sanitized_cstring(message).into_raw(),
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

#[derive(Debug, Clone, PartialEq, Eq)]
struct ParsedSettings {
    optimizer_enabled: bool,
    optimizer_runs: u32,
    evm_version: Option<String>,
    remappings: Vec<String>,
    cache_enabled: bool,
    cache_path: Option<String>,
    output_abi: bool,
    output_bytecode: bool,
    output_deployed_bytecode: bool,
    output_ast: bool,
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

enum FfiOp {
    ReadCString(*const c_char, &'static str),
    ReadSettings(*const CompilerSettings),
    WriteError(*mut *mut FoundryError, *mut FoundryError),
    WriteResult(*mut *mut CompilationResult, *mut CompilationResult),
    ReadErrorMessage(*const FoundryError),
    ReadErrorCode(*const FoundryError),
    FreeError(*mut FoundryError),
    FreeString(*mut c_char),
    FreeCompilationResult(*mut CompilationResult),
}

enum FfiVal {
    Unit,
    OptStr(Result<Option<String>, (FoundryErrorCode, String)>),
    Settings(Result<ParsedSettings, (FoundryErrorCode, String)>),
    ConstChar(*const c_char),
    Int(i32),
}

/// Single centralized raw-pointer FFI boundary. Every raw dereference, CStr conversion,
/// out-pointer store, and heap reclamation in this crate flows through this block.
fn ffi_boundary(op: FfiOp) -> FfiVal {
    unsafe {
        match op {
            FfiOp::ReadCString(p, err_msg) => {
                if p.is_null() {
                    return FfiVal::OptStr(Ok(None));
                }
                match CStr::from_ptr(p).to_str() {
                    Ok(s) => FfiVal::OptStr(Ok(Some(s.to_owned()))),
                    Err(_) => FfiVal::OptStr(Err((FoundryErrorCode::InvalidInput, err_msg.to_owned()))),
                }
            }
            FfiOp::ReadSettings(settings) => {
                if settings.is_null() {
                    return FfiVal::Settings(Err((
                        FoundryErrorCode::InvalidInput,
                        "Invalid input parameters".to_owned(),
                    )));
                }
                let raw = &*settings;
                let evm_version = if raw.evm_version.is_null() {
                    None
                } else {
                    match CStr::from_ptr(raw.evm_version).to_str() {
                        Ok(s) => Some(s.to_owned()),
                        Err(_) => {
                            return FfiVal::Settings(Err((
                                FoundryErrorCode::InvalidInput,
                                "Invalid EVM version encoding".to_owned(),
                            )));
                        }
                    }
                };
                let cache_path = if raw.cache_path.is_null() {
                    None
                } else {
                    match CStr::from_ptr(raw.cache_path).to_str() {
                        Ok(s) => Some(s.to_owned()),
                        Err(_) => {
                            return FfiVal::Settings(Err((
                                FoundryErrorCode::InvalidInput,
                                "Invalid cache path encoding".to_owned(),
                            )));
                        }
                    }
                };
                let mut remappings = Vec::new();
                if !raw.remappings.is_null() {
                    let mut i = 0usize;
                    loop {
                        let remapping_ptr = *raw.remappings.add(i);
                        if remapping_ptr.is_null() {
                            break;
                        }
                        match CStr::from_ptr(remapping_ptr).to_str() {
                            Ok(s) => remappings.push(s.to_owned()),
                            Err(_) => {
                                return FfiVal::Settings(Err((
                                    FoundryErrorCode::InvalidInput,
                                    "Invalid remapping encoding".to_owned(),
                                )));
                            }
                        }
                        i += 1;
                    }
                }
                FfiVal::Settings(Ok(ParsedSettings {
                    optimizer_enabled: raw.optimizer_enabled,
                    optimizer_runs: raw.optimizer_runs,
                    evm_version,
                    remappings,
                    cache_enabled: raw.cache_enabled,
                    cache_path,
                    output_abi: raw.output_abi,
                    output_bytecode: raw.output_bytecode,
                    output_deployed_bytecode: raw.output_deployed_bytecode,
                    output_ast: raw.output_ast,
                }))
            }
            FfiOp::WriteError(slot, val) => {
                if !slot.is_null() {
                    *slot = val;
                } else if !val.is_null() {
                    let error = Box::from_raw(val);
                    if !error.message.is_null() {
                        let _ = CString::from_raw(error.message);
                    }
                }
                FfiVal::Unit
            }
            FfiOp::WriteResult(slot, val) => {
                if !slot.is_null() {
                    *slot = val;
                }
                FfiVal::Unit
            }
            FfiOp::ReadErrorMessage(error) => {
                if error.is_null() {
                    FfiVal::ConstChar(ptr::null())
                } else {
                    FfiVal::ConstChar((*error).message)
                }
            }
            FfiOp::ReadErrorCode(error) => {
                if error.is_null() {
                    FfiVal::Int(-1)
                } else {
                    FfiVal::Int((*error).code)
                }
            }
            FfiOp::FreeError(error) => {
                if !error.is_null() {
                    let error = Box::from_raw(error);
                    if !error.message.is_null() {
                        let _ = CString::from_raw(error.message);
                    }
                }
                FfiVal::Unit
            }
            FfiOp::FreeString(s) => {
                if !s.is_null() {
                    let _ = CString::from_raw(s);
                }
                FfiVal::Unit
            }
            FfiOp::FreeCompilationResult(result) => {
                if !result.is_null() {
                    let result = Box::from_raw(result);
                    if !result.contracts.is_null() {
                        let contracts =
                            std::slice::from_raw_parts_mut(result.contracts, result.contracts_count);
                        for contract in contracts {
                            if !contract.name.is_null() {
                                let _ = CString::from_raw(contract.name);
                            }
                            if !contract.abi.is_null() {
                                let _ = CString::from_raw(contract.abi);
                            }
                            if !contract.bytecode.is_null() {
                                let _ = CString::from_raw(contract.bytecode);
                            }
                            if !contract.deployed_bytecode.is_null() {
                                let _ = CString::from_raw(contract.deployed_bytecode);
                            }
                        }
                        let _ = Vec::from_raw_parts(
                            result.contracts,
                            result.contracts_count,
                            result.contracts_count,
                        );
                    }
                    if !result.errors.is_null() {
                        let errors =
                            std::slice::from_raw_parts_mut(result.errors, result.errors_count);
                        for error in errors {
                            if !error.message.is_null() {
                                let _ = CString::from_raw(error.message);
                            }
                            if !error.source_location.is_null() {
                                let _ = CString::from_raw(error.source_location);
                            }
                        }
                        let _ = Vec::from_raw_parts(
                            result.errors,
                            result.errors_count,
                            result.errors_count,
                        );
                    }
                    if !result.warnings.is_null() {
                        let warnings =
                            std::slice::from_raw_parts_mut(result.warnings, result.warnings_count);
                        for warning in warnings {
                            if !warning.message.is_null() {
                                let _ = CString::from_raw(warning.message);
                            }
                            if !warning.source_location.is_null() {
                                let _ = CString::from_raw(warning.source_location);
                            }
                        }
                        let _ = Vec::from_raw_parts(
                            result.warnings,
                            result.warnings_count,
                            result.warnings_count,
                        );
                    }
                }
                FfiVal::Unit
            }
        }
    }
}

fn read_opt_cstr(p: *const c_char, err_msg: &'static str) -> Result<Option<String>, (FoundryErrorCode, String)> {
    match ffi_boundary(FfiOp::ReadCString(p, err_msg)) {
        FfiVal::OptStr(res) => res,
        _ => Err((FoundryErrorCode::Unknown, "Internal FFI error".to_owned())),
    }
}

fn read_settings(settings: *const CompilerSettings) -> Result<ParsedSettings, (FoundryErrorCode, String)> {
    match ffi_boundary(FfiOp::ReadSettings(settings)) {
        FfiVal::Settings(res) => res,
        _ => Err((FoundryErrorCode::Unknown, "Internal FFI error".to_owned())),
    }
}

fn store_error(slot: *mut *mut FoundryError, code: FoundryErrorCode, message: String) {
    if slot.is_null() {
        return;
    }
    let err = FoundryError::new(code, message);
    let _ = ffi_boundary(FfiOp::WriteError(slot, err));
}

fn store_error_ptr(slot: *mut *mut FoundryError, err: *mut FoundryError) {
    let _ = ffi_boundary(FfiOp::WriteError(slot, err));
}

fn store_result_ptr(slot: *mut *mut CompilationResult, res: *mut CompilationResult) {
    let _ = ffi_boundary(FfiOp::WriteResult(slot, res));
}

/// Run an FFI entrypoint inside `catch_unwind`, guaranteeing that no Rust panic can
/// unwind across the C ABI boundary — including while recording a panic error.
fn run_ffi_guarded(
    out_error: *mut *mut FoundryError,
    panic_message: &'static str,
    f: impl FnOnce() -> i32,
) -> i32 {
    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(f));
    match outcome {
        Ok(rc) => rc,
        Err(payload) => {
            std::mem::forget(payload);
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                store_error(out_error, FoundryErrorCode::Unknown, panic_message.to_owned());
            }));
            0
        }
    }
}

/// Free a FoundryError
#[no_mangle]
pub extern "C" fn foundry_free_error(error: *mut FoundryError) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _ = ffi_boundary(FfiOp::FreeError(error));
    }));
}

/// Get error message
#[no_mangle]
pub extern "C" fn foundry_get_error_message(error: *const FoundryError) -> *const c_char {
    match ffi_boundary(FfiOp::ReadErrorMessage(error)) {
        FfiVal::ConstChar(p) => p,
        _ => ptr::null(),
    }
}

/// Get error code
#[no_mangle]
pub extern "C" fn foundry_get_error_code(error: *const FoundryError) -> i32 {
    match ffi_boundary(FfiOp::ReadErrorCode(error)) {
        FfiVal::Int(code) => code,
        _ => -1,
    }
}

/// Compile a single Solidity file
#[no_mangle]
pub extern "C" fn foundry_compile_file(
    file_path: *const c_char,
    settings: *const CompilerSettings,
    out_result: *mut *mut CompilationResult,
    out_error: *mut *mut FoundryError,
) -> i32 {
    run_ffi_guarded(out_error, "Internal panic during compilation", || {
        store_error_ptr(out_error, ptr::null_mut());
        store_result_ptr(out_result, ptr::null_mut());

        if file_path.is_null() || settings.is_null() || out_result.is_null() {
            store_error(
                out_error,
                FoundryErrorCode::InvalidInput,
                "Invalid input parameters".to_owned(),
            );
            return 0;
        }

        let file_path_str = match read_opt_cstr(file_path, "Invalid file path encoding") {
            Ok(Some(s)) => s,
            Ok(None) => {
                store_error(
                    out_error,
                    FoundryErrorCode::InvalidInput,
                    "Invalid input parameters".to_owned(),
                );
                return 0;
            }
            Err((code, msg)) => {
                store_error(out_error, code, msg);
                return 0;
            }
        };

        let parsed_settings = match read_settings(settings) {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                store_error(out_error, code, message);
                return 0;
            }
        };

        match build_and_compile_file(&file_path_str, &parsed_settings) {
            Ok(compilation_result) => {
                store_result_ptr(out_result, Box::into_raw(Box::new(compilation_result)));
                1
            }
            Err(err) => {
                store_error_ptr(out_error, err);
                0
            }
        }
    })
}

/// Compile source code from memory
#[no_mangle]
pub extern "C" fn foundry_compile_source(
    source_name: *const c_char,
    source_content: *const c_char,
    settings: *const CompilerSettings,
    out_result: *mut *mut CompilationResult,
    out_error: *mut *mut FoundryError,
) -> i32 {
    run_ffi_guarded(out_error, "Internal panic during compilation", || {
        store_error_ptr(out_error, ptr::null_mut());
        store_result_ptr(out_result, ptr::null_mut());

        if source_name.is_null()
            || source_content.is_null()
            || settings.is_null()
            || out_result.is_null()
        {
            store_error(
                out_error,
                FoundryErrorCode::InvalidInput,
                "Invalid input parameters".to_owned(),
            );
            return 0;
        }

        let name = match read_opt_cstr(source_name, "Invalid source name encoding") {
            Ok(Some(s)) => s,
            Ok(None) => {
                store_error(
                    out_error,
                    FoundryErrorCode::InvalidInput,
                    "Invalid input parameters".to_owned(),
                );
                return 0;
            }
            Err((code, msg)) => {
                store_error(out_error, code, msg);
                return 0;
            }
        };

        let content = match read_opt_cstr(source_content, "Invalid source content encoding") {
            Ok(Some(s)) => s,
            Ok(None) => {
                store_error(
                    out_error,
                    FoundryErrorCode::InvalidInput,
                    "Invalid input parameters".to_owned(),
                );
                return 0;
            }
            Err((code, msg)) => {
                store_error(out_error, code, msg);
                return 0;
            }
        };

        let parsed_settings = match read_settings(settings) {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                store_error(out_error, code, message);
                return 0;
            }
        };

        match build_and_compile_source(&name, &content, &parsed_settings) {
            Ok(compilation_result) => {
                store_result_ptr(out_result, Box::into_raw(Box::new(compilation_result)));
                1
            }
            Err(err) => {
                store_error_ptr(out_error, err);
                0
            }
        }
    })
}

/// Install a specific Solidity compiler version
#[no_mangle]
pub extern "C" fn foundry_install_solc_version(
    version_str: *const c_char,
    out_error: *mut *mut FoundryError,
) -> i32 {
    run_ffi_guarded(out_error, "Internal panic during version install", || {
        store_error_ptr(out_error, ptr::null_mut());

        if version_str.is_null() {
            store_error(
                out_error,
                FoundryErrorCode::InvalidInput,
                "Version string is null".to_owned(),
            );
            return 0;
        }

        let version = match read_opt_cstr(version_str, "Invalid version string encoding") {
            Ok(Some(s)) => s,
            Ok(None) => {
                store_error(
                    out_error,
                    FoundryErrorCode::InvalidInput,
                    "Version string is null".to_owned(),
                );
                return 0;
            }
            Err((code, msg)) => {
                store_error(out_error, code, msg);
                return 0;
            }
        };

        match version.parse::<semver::Version>() {
            Ok(ver) => match Solc::find_or_install(&ver) {
                Ok(_) => 1,
                Err(e) => {
                    store_error(
                        out_error,
                        FoundryErrorCode::VersionError,
                        format!("Failed to install solc version {}: {}", version, e),
                    );
                    0
                }
            },
            Err(e) => {
                store_error(
                    out_error,
                    FoundryErrorCode::VersionError,
                    format!("Invalid version string '{}': {}", version, e),
                );
                0
            }
        }
    })
}

/// Free a string allocated by Rust
#[no_mangle]
pub extern "C" fn foundry_free_string(s: *mut c_char) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _ = ffi_boundary(FfiOp::FreeString(s));
    }));
}

/// Free compilation result
#[no_mangle]
pub extern "C" fn foundry_free_compilation_result(result: *mut CompilationResult) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _ = ffi_boundary(FfiOp::FreeCompilationResult(result));
    }));
}

/// Clear compilation cache
#[no_mangle]
pub extern "C" fn foundry_clear_cache(
    cache_path: *const c_char,
    out_error: *mut *mut FoundryError,
) -> i32 {
    run_ffi_guarded(out_error, "Internal panic during cache clear", || {
        store_error_ptr(out_error, ptr::null_mut());

        let cache_path_str = match read_opt_cstr(cache_path, "Invalid cache path encoding") {
            Ok(Some(s)) => s,
            Ok(None) => ".cache".to_owned(),
            Err((code, msg)) => {
                store_error(out_error, code, msg);
                return 0;
            }
        };

        match std::fs::remove_dir_all(&cache_path_str) {
            Ok(_) => 1,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => 1,
            Err(e) => {
                store_error(
                    out_error,
                    FoundryErrorCode::IoError,
                    format!("Failed to clear cache: {}", e),
                );
                0
            }
        }
    })
}

// Internal helper functions

fn configure_builder(
    mut paths: ProjectPathsConfig,
    settings: &ParsedSettings,
) -> Result<ProjectBuilder<MultiCompiler, ConfigurableArtifacts>, *mut FoundryError> {
    if let Some(cache_path) = &settings.cache_path {
        paths.cache = PathBuf::from(cache_path);
    }

    let mut solc_settings = Settings::default();
    apply_settings_to_solc(&mut solc_settings, settings)
        .map_err(|(code, msg)| FoundryError::new(code, msg))?;

    let multi_settings = MultiCompilerSettings {
        solc: SolcSettings {
            settings: solc_settings,
            ..Default::default()
        },
        ..Default::default()
    };

    Ok(ProjectBuilder::<MultiCompiler, ConfigurableArtifacts>::default()
        .paths(paths)
        .settings(multi_settings)
        .set_cached(settings.cache_enabled))
}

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

    let builder = configure_builder(paths, settings)?;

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

    Ok(process_output(output))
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

    let builder = configure_builder(paths, settings)?;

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

    Ok(process_output(output))
}

fn apply_settings_to_solc(
    solc_settings: &mut Settings,
    settings: &ParsedSettings,
) -> Result<(), (FoundryErrorCode, String)> {
    solc_settings.optimizer = Optimizer {
        enabled: Some(settings.optimizer_enabled),
        runs: Some(settings.optimizer_runs as usize),
        details: None,
    };

    if let Some(evm_version) = &settings.evm_version {
        let version = evm_version.parse::<EvmVersion>().map_err(|e| {
            (
                FoundryErrorCode::InvalidInput,
                format!("Invalid EVM version '{}': {}", evm_version, e),
            )
        })?;
        solc_settings.evm_version = Some(version);
    }

    if !settings.remappings.is_empty() {
        let mut parsed_remappings = Vec::with_capacity(settings.remappings.len());
        for remapping in &settings.remappings {
            let parsed = remapping.parse::<Remapping>().map_err(|e| {
                (
                    FoundryErrorCode::InvalidInput,
                    format!("Invalid remapping '{}': {}", remapping, e),
                )
            })?;
            parsed_remappings.push(parsed);
        }
        solc_settings.remappings = parsed_remappings;
    }

    let mut selections = Vec::new();
    if settings.output_abi {
        selections.push("abi".to_owned());
    }
    if settings.output_bytecode {
        selections.push("evm.bytecode".to_owned());
        selections.push("evm.bytecode.object".to_owned());
    }
    if settings.output_deployed_bytecode {
        selections.push("evm.deployedBytecode".to_owned());
        selections.push("evm.deployedBytecode.object".to_owned());
    }
    if settings.output_ast {
        selections.push("ast".to_owned());
    }

    if !selections.is_empty() {
        solc_settings.output_selection = OutputSelection::common_output_selection(selections);
    } else {
        solc_settings.output_selection = OutputSelection::default_output_selection();
    }
    Ok(())
}

/// Owned, drop-safe staging records so any allocation or formatting failure cannot leak
/// partially-allocated raw `CString` pointers before ownership transfers to C.
struct StagedContract {
    name: CString,
    abi: CString,
    bytecode: CString,
    deployed_bytecode: CString,
}

struct StagedDiagnostic {
    message: CString,
    severity: i32,
    error_code: u64,
    source_location: Option<CString>,
}

fn leak_boxed_slice<T>(mut items: Vec<T>) -> (*mut T, usize) {
    if items.is_empty() {
        return (ptr::null_mut(), 0);
    }
    items.shrink_to_fit();
    let count = items.len();
    let mut boxed = items.into_boxed_slice();
    let raw = boxed.as_mut_ptr();
    std::mem::forget(boxed);
    (raw, count)
}

fn process_output(
    output: foundry_compilers::ProjectCompileOutput<MultiCompiler, ConfigurableArtifacts>,
) -> CompilationResult {
    let mut staged_contracts = Vec::new();
    let mut staged_errors = Vec::new();
    let mut staged_warnings = Vec::new();

    for (artifact_id, contract) in output.clone().into_artifacts() {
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

        staged_contracts.push(StagedContract {
            name: to_sanitized_cstring(artifact_id.name),
            abi: to_sanitized_cstring(abi_str),
            bytecode: to_sanitized_cstring(bytecode_str),
            deployed_bytecode: to_sanitized_cstring(deployed_bytecode_str),
        });
    }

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
            MultiCompilerError::Vyper(vyper_error) => (vyper_error.to_string(), 2, 0, None),
        };

        if severity != 1 && severity != 2 {
            continue;
        }

        let diag = StagedDiagnostic {
            message: to_sanitized_cstring(message),
            severity,
            error_code,
            source_location: source_location.map(to_sanitized_cstring),
        };
        if severity == 2 {
            staged_errors.push(diag);
        } else {
            staged_warnings.push(diag);
        }
    }

    // All fallible allocations for the output vectors happen BEFORE transferring CString ownership.
    let mut contracts = Vec::with_capacity(staged_contracts.len());
    let mut errors = Vec::with_capacity(staged_errors.len());
    let mut warnings = Vec::with_capacity(staged_warnings.len());

    for c in staged_contracts {
        contracts.push(CompiledContract {
            name: c.name.into_raw(),
            abi: c.abi.into_raw(),
            bytecode: c.bytecode.into_raw(),
            deployed_bytecode: c.deployed_bytecode.into_raw(),
        });
    }
    for e in staged_errors {
        errors.push(CompilerError {
            message: e.message.into_raw(),
            severity: e.severity,
            error_code: e.error_code,
            source_location: e
                .source_location
                .map(CString::into_raw)
                .unwrap_or(ptr::null_mut()),
        });
    }
    for w in staged_warnings {
        warnings.push(CompilerError {
            message: w.message.into_raw(),
            severity: w.severity,
            error_code: w.error_code,
            source_location: w
                .source_location
                .map(CString::into_raw)
                .unwrap_or(ptr::null_mut()),
        });
    }

    let (contracts_ptr, contracts_count) = leak_boxed_slice(contracts);
    let (errors_ptr, errors_count) = leak_boxed_slice(errors);
    let (warnings_ptr, warnings_count) = leak_boxed_slice(warnings);

    CompilationResult {
        contracts: contracts_ptr,
        contracts_count,
        errors: errors_ptr,
        errors_count,
        warnings: warnings_ptr,
        warnings_count,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_error_creation_and_cleanup() {
        let error = FoundryError::new(FoundryErrorCode::SyntaxError, "Test error".to_owned());

        assert_eq!(
            foundry_get_error_code(error),
            FoundryErrorCode::SyntaxError as i32
        );

        let message = unsafe { CStr::from_ptr(foundry_get_error_message(error)) }
            .to_str()
            .unwrap();
        assert_eq!(message, "Test error");

        foundry_free_error(error);
    }

    #[test]
    fn test_error_with_interior_nul_does_not_panic() {
        let error = FoundryError::new(
            FoundryErrorCode::InvalidInput,
            "bad\0diagnostic".to_owned(),
        );
        let message = unsafe { CStr::from_ptr(foundry_get_error_message(error)) }
            .to_str()
            .unwrap();
        assert_eq!(message, "baddiagnostic");
        foundry_free_error(error);
    }

    #[test]
    fn test_compile_simple_contract() {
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
            let msg = unsafe { CStr::from_ptr(foundry_get_error_message(error)) }
                .to_str()
                .unwrap();
            eprintln!("Compilation failed: {}", msg);
            foundry_free_error(error);
        }

        assert_eq!(success, 1, "Compilation should succeed");
        assert!(!result.is_null(), "Result should not be null");
        assert!(error.is_null(), "Error should be null");

        if !result.is_null() {
            let result_ref = unsafe { &*result };
            assert!(result_ref.contracts_count > 0, "Should have compiled contracts");
            assert_eq!(result_ref.errors_count, 0, "Should have no errors");
            foundry_free_compilation_result(result);
        }
    }

    #[test]
    fn test_parsed_settings_from_raw_and_apply() {
        let evm_version = CString::new("shanghai").unwrap();
        let cache_path = CString::new("/tmp/guillotine-solc-cache").unwrap();
        let remap1 = CString::new("@oz/=lib/openzeppelin/").unwrap();
        let remap2 = CString::new("forge-std/=lib/forge-std/src/").unwrap();
        let remappings = [remap1.as_ptr(), remap2.as_ptr(), ptr::null()];

        let raw = CompilerSettings {
            optimizer_enabled: true,
            optimizer_runs: 500,
            evm_version: evm_version.as_ptr(),
            remappings: remappings.as_ptr(),
            cache_enabled: false,
            cache_path: cache_path.as_ptr(),
            output_abi: true,
            output_bytecode: true,
            output_deployed_bytecode: false,
            output_ast: true,
        };

        let parsed = read_settings(&raw).expect("valid settings must parse");
        assert!(parsed.optimizer_enabled);
        assert_eq!(parsed.optimizer_runs, 500);
        assert_eq!(parsed.evm_version.as_deref(), Some("shanghai"));
        assert!(!parsed.cache_enabled);
        assert_eq!(parsed.cache_path.as_deref(), Some("/tmp/guillotine-solc-cache"));
        assert_eq!(
            parsed.remappings,
            vec!["@oz/=lib/openzeppelin/", "forge-std/=lib/forge-std/src/"]
        );

        let mut solc_settings = Settings::default();
        apply_settings_to_solc(&mut solc_settings, &parsed).expect("apply must succeed");
        assert_eq!(solc_settings.optimizer.enabled, Some(true));
        assert_eq!(solc_settings.optimizer.runs, Some(500));
        assert_eq!(solc_settings.evm_version, Some(EvmVersion::Shanghai));
        assert_eq!(solc_settings.remappings.len(), 2);

        let tmp = tempfile::tempdir().unwrap();
        let paths = ProjectPathsConfig::dapptools(tmp.path()).unwrap();
        let project = configure_builder(paths, &parsed)
            .expect("builder must accept valid settings")
            .build(MultiCompiler::default())
            .expect("project build must succeed");
        assert_eq!(project.settings.solc.settings.optimizer.runs, Some(500));
        assert_eq!(
            project.settings.solc.settings.evm_version,
            Some(EvmVersion::Shanghai)
        );
        assert_eq!(
            project.paths.cache,
            PathBuf::from("/tmp/guillotine-solc-cache")
        );
        assert!(!project.cached);
    }

    #[test]
    fn test_invalid_evm_version_and_remapping_rejected() {
        let bad_evm = ParsedSettings {
            optimizer_enabled: true,
            optimizer_runs: 200,
            evm_version: Some("not-a-real-evm-fork".to_owned()),
            remappings: Vec::new(),
            cache_enabled: true,
            cache_path: None,
            output_abi: true,
            output_bytecode: true,
            output_deployed_bytecode: true,
            output_ast: false,
        };
        let mut solc_settings = Settings::default();
        let err = apply_settings_to_solc(&mut solc_settings, &bad_evm).unwrap_err();
        assert_eq!(err.0, FoundryErrorCode::InvalidInput);
        assert!(err.1.contains("Invalid EVM version"));

        let bad_remap = ParsedSettings {
            evm_version: None,
            remappings: vec!["not-a-valid-remapping-no-equals".to_owned()],
            ..bad_evm
        };
        let err = apply_settings_to_solc(&mut solc_settings, &bad_remap).unwrap_err();
        assert_eq!(err.0, FoundryErrorCode::InvalidInput);
        assert!(err.1.contains("Invalid remapping"));
    }

    #[test]
    fn test_parsed_settings_rejects_invalid_utf8() {
        let bad_bytes: [u8; 2] = [0xff, 0x00];
        let raw = CompilerSettings {
            evm_version: bad_bytes.as_ptr() as *const c_char,
            ..CompilerSettings::default()
        };

        let err = read_settings(&raw).unwrap_err();
        assert_eq!(err.0, FoundryErrorCode::InvalidInput);
        assert_eq!(err.1, "Invalid EVM version encoding");

        let bad_remaps = [bad_bytes.as_ptr() as *const c_char, ptr::null()];
        let raw_remap = CompilerSettings {
            remappings: bad_remaps.as_ptr(),
            ..CompilerSettings::default()
        };

        let err_remap = read_settings(&raw_remap).unwrap_err();
        assert_eq!(err_remap.0, FoundryErrorCode::InvalidInput);
        assert_eq!(err_remap.1, "Invalid remapping encoding");
    }

    #[test]
    fn test_null_out_error_slot_frees_error_without_leak() {
        let err = FoundryError::new(FoundryErrorCode::InvalidInput, "dropped".to_owned());
        store_error_ptr(ptr::null_mut(), err);
        assert_eq!(foundry_get_error_code(ptr::null()), -1);
        assert!(foundry_get_error_message(ptr::null()).is_null());
        foundry_free_error(ptr::null_mut());
        foundry_free_string(ptr::null_mut());
        foundry_free_compilation_result(ptr::null_mut());
    }
}
