use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    ffi::{CStr, CString, c_void},
    fs,
    path::{Path, PathBuf},
    sync::Arc,
};

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct BlockSpec {
    pub number: String,
    pub timestamp: String,
    pub coinbase: String,
    pub basefee: String,
    pub prevrandao: String,
    pub gas_limit: String,
    pub chain_id: String,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct AccountSpec {
    pub address: String,
    pub balance: String,
    pub nonce: u64,
    pub code: String,
    pub storage: Vec<[String; 2]>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct TxSpec {
    pub caller: String,
    pub to: String,
    pub value: String,
    pub input: String,
    pub gas_limit: String,
    pub gas_price: String,
    pub nonce: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct Workload {
    pub name: String,
    #[serde(default)]
    pub category: String,
    pub hardfork: String,
    pub block: BlockSpec,
    pub accounts: Vec<AccountSpec>,
    pub tx: TxSpec,
}

#[derive(Debug, Clone)]
pub struct ExecOutput {
    pub success: bool,
    pub gas_used: u64,
    pub output: Vec<u8>,
    pub output_sha256: String,
    pub jit_native_frames: u64,
    pub jit_interpreted_frames: u64,
}

impl ExecOutput {
    pub fn new(
        success: bool,
        gas_used: u64,
        output: Vec<u8>,
        jit_native_frames: u64,
        jit_interpreted_frames: u64,
    ) -> Self {
        let output_sha256 = sha256_hex(&output);
        Self {
            success,
            gas_used,
            output,
            output_sha256,
            jit_native_frames,
            jit_interpreted_frames,
        }
    }
}

pub fn sha256_hex(data: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(data);
    hex::encode(h.finalize())
}

pub fn trim_hex(s: &str) -> &str {
    s.trim()
        .strip_prefix("0x")
        .or_else(|| s.trim().strip_prefix("0X"))
        .unwrap_or(s.trim())
}

pub fn parse_u64(s: &str) -> u64 {
    let h = trim_hex(s);
    if h.is_empty() {
        0
    } else {
        u64::from_str_radix(h, 16).expect("parse_u64")
    }
}

pub fn parse_u128(s: &str) -> u128 {
    let h = trim_hex(s);
    if h.is_empty() {
        0
    } else {
        u128::from_str_radix(h, 16).expect("parse_u128")
    }
}

pub fn parse_fixed<const N: usize>(s: &str) -> [u8; N] {
    let h = trim_hex(s);
    let mut out = [0u8; N];
    if h.is_empty() {
        return out;
    }
    let padded = if h.len() % 2 == 1 {
        format!("0{h}")
    } else {
        h.to_string()
    };
    let bytes = hex::decode(&padded).expect("parse_fixed hex");
    assert!(bytes.len() <= N, "hex value exceeds {N} bytes: {s}");
    out[N - bytes.len()..].copy_from_slice(&bytes);
    out
}

pub fn parse_bytes(s: &str) -> Vec<u8> {
    let h = trim_hex(s);
    if h.is_empty() {
        Vec::new()
    } else {
        hex::decode(h).expect("parse_bytes")
    }
}

pub trait PreparedWorkload {
    /// Reset mutable state outside the timer, then time ONLY transaction execution.
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String>;
}

pub trait EvmBackend {
    fn id(&self) -> &str;
    fn config_group(&self) -> &str;
    fn keccak_cache(&self) -> bool;
    fn prepare(&self, workload: &Workload) -> Result<Box<dyn PreparedWorkload>, String>;
}

#[derive(Debug, Clone)]
pub struct RunOpts {
    pub warmup: usize,
    pub min_samples: usize,
    pub max_samples: usize,
    pub target_ms: u64,
    pub cold_min_samples: usize,
    pub cold_max_samples: usize,
    pub cold_target_ms: u64,
}

impl Default for RunOpts {
    fn default() -> Self {
        Self {
            warmup: 5,
            min_samples: 15,
            max_samples: 80,
            target_ms: 400,
            cold_min_samples: 5,
            cold_max_samples: 15,
            cold_target_ms: 500,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct BenchStats {
    pub engine: String,
    pub config_group: String,
    pub keccak_cache: bool,
    pub workload: String,
    pub category: String,
    pub hardfork: String,
    pub success: bool,
    pub gas_used: u64,
    pub output_len: usize,
    pub output_sha256: String,
    pub jit_native_frames: u64,
    pub jit_interpreted_frames: u64,
    pub warmup_runs: usize,
    pub sample_count: usize,
    pub median_ns: f64,
    pub mean_ns: f64,
    pub min_ns: f64,
    pub max_ns: f64,
    pub p25_ns: f64,
    pub p75_ns: f64,
    pub p95_ns: f64,
    pub iqr_ns: f64,
    pub mgas_per_sec: f64,
}

#[derive(Debug, Clone, Serialize)]
pub struct ParityRecord {
    pub workload: String,
    pub engines_checked: usize,
    pub parity_ok: bool,
    pub success: bool,
    pub gas_used: u64,
    pub output_sha256: String,
    pub mismatches: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct SuiteReport {
    pub suite_name: String,
    pub keccak_cache_symmetric: bool,
    pub fixture_count: usize,
    pub engine_count: usize,
    pub parity_all_passed: bool,
    pub parity: Vec<ParityRecord>,
    pub results: Vec<BenchStats>,
}

pub fn load_workloads(dir: &Path, filter: Option<&str>) -> Vec<Workload> {
    let mut paths: Vec<PathBuf> = fs::read_dir(dir)
        .expect("read fixtures dir")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.extension().and_then(|e| e.to_str()) == Some("json")
                && p.file_name().and_then(|n| n.to_str()) != Some("manifest.json")
        })
        .collect();
    paths.sort();
    let mut out = Vec::new();
    for p in paths {
        let w: Workload =
            serde_json::from_str(&fs::read_to_string(&p).expect("read workload")).expect("parse workload");
        if let Some(f) = filter {
            if !w.name.contains(f) {
                continue;
            }
        }
        out.push(w);
    }
    out
}

pub fn run_suite(
    suite_name: &str,
    keccak_cache_symmetric: bool,
    backends: &[Box<dyn EvmBackend>],
    workloads: &[Workload],
    opts: &RunOpts,
) -> Result<SuiteReport, String> {
    let mut results = Vec::new();
    let mut parity = Vec::new();
    let mut parity_all_passed = true;

    for w in workloads {
        eprintln!("[{suite_name}] === Workload: {} ({}) ===", w.name, w.hardfork);
        let mut ref_outcome: Option<(String, bool, u64, String)> = None;
        let mut mismatches = Vec::new();
        let mut checked = 0usize;

        for backend in backends {
            let mut prepared = backend.prepare(w).map_err(|e| {
                format!("prepare failed for {} on {}: {e}", backend.id(), w.name)
            })?;
            let (preflight_ns, pre_out) = prepared.run_timed().map_err(|e| {
                format!("preflight failed for {} on {}: {e}", backend.id(), w.name)
            })?;

            if !pre_out.success {
                return Err(format!(
                    "preflight reverted/halted for {} on {} (gas_used={})",
                    backend.id(),
                    w.name,
                    pre_out.gas_used
                ));
            }
            checked += 1;
            if let Some((ref ref_eng, ref_ok, ref_gas, ref ref_sha)) = ref_outcome {
                if pre_out.success != ref_ok
                    || pre_out.gas_used != ref_gas
                    || pre_out.output_sha256 != *ref_sha
                {
                    let msg = format!(
                        "{} != {} on {}: success {} vs {}, gas {} vs {}, sha {} vs {}",
                        backend.id(),
                        ref_eng,
                        w.name,
                        pre_out.success,
                        ref_ok,
                        pre_out.gas_used,
                        ref_gas,
                        pre_out.output_sha256,
                        ref_sha
                    );
                    mismatches.push(msg.clone());
                    parity_all_passed = false;
                    eprintln!("  [PARITY MISMATCH] {msg}");
                }
            } else {
                ref_outcome = Some((
                    backend.id().to_string(),
                    pre_out.success,
                    pre_out.gas_used,
                    pre_out.output_sha256.clone(),
                ));
            }

            let is_cold = backend.id().contains("cold") || backend.id().contains("-t0-");
            let (min_s, max_s, tgt_ms, warm_cap) = if is_cold {
                (opts.cold_min_samples, opts.cold_max_samples, opts.cold_target_ms, 2usize)
            } else {
                (opts.min_samples, opts.max_samples, opts.target_ms, opts.warmup)
            };

            let warmup_runs = if preflight_ns > 0 {
                warm_cap.min((250_000_000 / preflight_ns.max(1)) as usize).max(1)
            } else {
                warm_cap
            };
            for _ in 0..warmup_runs {
                let (_, out) = prepared.run_timed()?;
                if out.success != pre_out.success
                    || out.gas_used != pre_out.gas_used
                    || out.output_sha256 != pre_out.output_sha256
                {
                    return Err(format!("non-deterministic warmup on {} / {}", backend.id(), w.name));
                }
            }

            let mut samples = Vec::with_capacity(max_s);
            let target_ns = tgt_ms * 1_000_000;
            let mut elapsed_ns: u64 = 0;
            while samples.len() < max_s {
                if samples.len() >= min_s && elapsed_ns >= target_ns {
                    break;
                }
                let (dt, out) = prepared.run_timed()?;
                if out.success != pre_out.success
                    || out.gas_used != pre_out.gas_used
                    || out.output_sha256 != pre_out.output_sha256
                {
                    return Err(format!("non-deterministic sample on {} / {}", backend.id(), w.name));
                }
                samples.push(dt);
                elapsed_ns += dt;
            }

            samples.sort_unstable();
            let n = samples.len();
            let median_ns = if n % 2 == 1 {
                samples[n / 2] as f64
            } else {
                (samples[n / 2 - 1] as f64 + samples[n / 2] as f64) / 2.0
            };
            let mean_ns = samples.iter().map(|&v| v as u128).sum::<u128>() as f64 / n as f64;
            let min_ns = samples[0] as f64;
            let max_ns = samples[n - 1] as f64;
            let p25_ns = samples[n / 4] as f64;
            let p75_ns = samples[(n * 3) / 4] as f64;
            let p95_idx = ((n * 95 + 99) / 100).saturating_sub(1).min(n - 1);
            let p95_ns = samples[p95_idx] as f64;
            let iqr_ns = p75_ns - p25_ns;
            let mgas_per_sec = if median_ns > 0.0 {
                (pre_out.gas_used as f64 * 1000.0) / median_ns
            } else {
                0.0
            };

            eprintln!(
                "  {:<32} median={:9.2} us  mgas/s={:7.1}  gas={}  n={}  jit_native={}",
                backend.id(),
                median_ns / 1000.0,
                mgas_per_sec,
                pre_out.gas_used,
                n,
                pre_out.jit_native_frames
            );

            results.push(BenchStats {
                engine: backend.id().to_string(),
                config_group: backend.config_group().to_string(),
                keccak_cache: backend.keccak_cache(),
                workload: w.name.clone(),
                category: w.category.clone(),
                hardfork: w.hardfork.clone(),
                success: pre_out.success,
                gas_used: pre_out.gas_used,
                output_len: pre_out.output.len(),
                output_sha256: pre_out.output_sha256,
                jit_native_frames: pre_out.jit_native_frames,
                jit_interpreted_frames: pre_out.jit_interpreted_frames,
                warmup_runs,
                sample_count: n,
                median_ns,
                mean_ns,
                min_ns,
                max_ns,
                p25_ns,
                p75_ns,
                p95_ns,
                iqr_ns,
                mgas_per_sec,
            });
        }

        let (_, ref_ok, ref_gas, ref_sha) = ref_outcome.unwrap();
        parity.push(ParityRecord {
            workload: w.name.clone(),
            engines_checked: checked,
            parity_ok: mismatches.is_empty(),
            success: ref_ok,
            gas_used: ref_gas,
            output_sha256: ref_sha,
            mismatches,
        });
    }

    if !parity_all_passed {
        return Err("ZERO-TOLERANCE PARITY FAILURE detected across engines".to_string());
    }

    Ok(SuiteReport {
        suite_name: suite_name.to_string(),
        keccak_cache_symmetric,
        fixture_count: workloads.len(),
        engine_count: backends.len(),
        parity_all_passed,
        parity,
        results,
    })
}

// ============================================================================
// Dynamic-loaded Guillotine C-ABI bridge (supports ReleaseFast & ReleaseSafe
// simultaneously in-process with zero symbol conflicts)
// ============================================================================

#[repr(C)]
struct GStorageEntry {
    slot: [u8; 32],
    value: [u8; 32],
}

#[repr(C)]
struct GAccount {
    address: [u8; 20],
    balance: [u8; 32],
    nonce: u64,
    code_ptr: *const u8,
    code_len: usize,
    storage_ptr: *const GStorageEntry,
    storage_len: usize,
}

#[repr(C)]
struct GBlockEnv {
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    base_fee: u64,
    chain_id: u64,
    coinbase: [u8; 20],
    prev_randao: [u8; 32],
}

#[repr(C)]
struct GTx {
    from: [u8; 20],
    to: [u8; 20],
    has_to: u8,
    nonce: u64,
    gas_limit: u64,
    gas_price: [u8; 32],
    value: [u8; 32],
    input_ptr: *const u8,
    input_len: usize,
}

#[repr(C)]
struct GTxOutcome {
    success: u8,
    gas_used: u64,
    output_ptr: *const u8,
    output_len: usize,
    jit_native_frames: u64,
    jit_interpreted_frames: u64,
    jit_compile_failures: u64,
}

type PrepareFn = unsafe extern "C" fn(u8, u8, *const GBlockEnv, *const GAccount, usize, *const GTx) -> *mut c_void;
type ResetFn = unsafe extern "C" fn(*mut c_void) -> i32;
type ExecFn = unsafe extern "C" fn(*mut c_void, *mut GTxOutcome) -> i32;
type DestroyFn = unsafe extern "C" fn(*mut c_void);

pub struct GuillotineLibrary {
    _dl_handle: *mut c_void,
    prepare: PrepareFn,
    reset_db: ResetFn,
    exec: ExecFn,
    destroy: DestroyFn,
}

unsafe impl Send for GuillotineLibrary {}
unsafe impl Sync for GuillotineLibrary {}

impl GuillotineLibrary {
    pub fn load(so_path: &Path) -> Result<Arc<Self>, String> {
        let c_path = CString::new(so_path.to_str().ok_or("non-utf8 path")?)
            .map_err(|e| e.to_string())?;
        unsafe {
            let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
            if handle.is_null() {
                let err = CStr::from_ptr(libc::dlerror()).to_string_lossy().into_owned();
                return Err(format!("dlopen({}) failed: {err}", so_path.display()));
            }
            let sym = |name: &str| -> Result<*mut c_void, String> {
                let cn = CString::new(name).unwrap();
                let ptr = libc::dlsym(handle, cn.as_ptr());
                if ptr.is_null() {
                    return Err(format!("missing symbol {name} in {}", so_path.display()));
                }
                Ok(ptr)
            };
            Ok(Arc::new(Self {
                _dl_handle: handle,
                prepare: std::mem::transmute(sym("gsuite_prepare")?),
                reset_db: std::mem::transmute(sym("gsuite_reset_db")?),
                exec: std::mem::transmute(sym("gsuite_exec")?),
                destroy: std::mem::transmute(sym("gsuite_destroy")?),
            }))
        }
    }
}

#[derive(Debug, Clone, Copy)]
#[repr(u8)]
pub enum GuillotineMode {
    T0Cold = 0,
    T1NoFusionNoCache = 1,
    T1FusedNoCache = 2,
    T1FusedCached = 3,
    T2JitCold = 4,
    T2JitWarm = 5,
}

pub struct GuillotineBackend {
    id: String,
    config_group: String,
    mode: GuillotineMode,
    lib: Arc<GuillotineLibrary>,
}

impl GuillotineBackend {
    pub fn new(id: &str, config_group: &str, mode: GuillotineMode, lib: Arc<GuillotineLibrary>) -> Self {
        Self {
            id: id.to_string(),
            config_group: config_group.to_string(),
            mode,
            lib,
        }
    }
}

struct PreparedGuillotine {
    lib: Arc<GuillotineLibrary>,
    handle: *mut c_void,
}

impl Drop for PreparedGuillotine {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe { (self.lib.destroy)(self.handle) };
        }
    }
}

impl PreparedWorkload for PreparedGuillotine {
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String> {
        let rc = unsafe { (self.lib.reset_db)(self.handle) };
        if rc != 0 {
            return Err(format!("gsuite_reset_db returned {rc}"));
        }
        let mut out = GTxOutcome {
            success: 0,
            gas_used: 0,
            output_ptr: std::ptr::null(),
            output_len: 0,
            jit_native_frames: 0,
            jit_interpreted_frames: 0,
            jit_compile_failures: 0,
        };
        let t0 = std::time::Instant::now();
        let rc = std::hint::black_box(unsafe { (self.lib.exec)(self.handle, &mut out) });
        let dt = t0.elapsed().as_nanos() as u64;
        if rc != 0 {
            return Err(format!("gsuite_exec returned {rc}"));
        }
        let output = if out.output_len > 0 && !out.output_ptr.is_null() {
            unsafe { std::slice::from_raw_parts(out.output_ptr, out.output_len) }.to_vec()
        } else {
            Vec::new()
        };
        Ok((
            dt,
            ExecOutput::new(
                out.success != 0,
                out.gas_used,
                output,
                out.jit_native_frames,
                out.jit_interpreted_frames,
            ),
        ))
    }
}

impl EvmBackend for GuillotineBackend {
    fn id(&self) -> &str {
        &self.id
    }
    fn config_group(&self) -> &str {
        &self.config_group
    }
    fn keccak_cache(&self) -> bool {
        matches!(self.mode, GuillotineMode::T1FusedCached)
    }
    fn prepare(&self, w: &Workload) -> Result<Box<dyn PreparedWorkload>, String> {
        let spec_id: u8 = match w.hardfork.as_str() {
            "CANCUN" => 0,
            "OSAKA" => 1,
            other => return Err(format!("unsupported hardfork for Guillotine bridge: {other}")),
        };
        let env = GBlockEnv {
            number: parse_u64(&w.block.number),
            timestamp: parse_u64(&w.block.timestamp),
            gas_limit: parse_u64(&w.block.gas_limit),
            base_fee: parse_u64(&w.block.basefee),
            chain_id: parse_u64(&w.block.chain_id),
            coinbase: parse_fixed::<20>(&w.block.coinbase),
            prev_randao: parse_fixed::<32>(&w.block.prevrandao),
        };

        let mut owned_codes: Vec<Vec<u8>> = Vec::with_capacity(w.accounts.len());
        let mut owned_slots: Vec<Vec<GStorageEntry>> = Vec::with_capacity(w.accounts.len());
        for acc in &w.accounts {
            owned_codes.push(parse_bytes(&acc.code));
            let slots: Vec<GStorageEntry> = acc
                .storage
                .iter()
                .map(|[k, v]| GStorageEntry {
                    slot: parse_fixed::<32>(k),
                    value: parse_fixed::<32>(v),
                })
                .collect();
            owned_slots.push(slots);
        }
        let g_accounts: Vec<GAccount> = w
            .accounts
            .iter()
            .enumerate()
            .map(|(i, acc)| GAccount {
                address: parse_fixed::<20>(&acc.address),
                balance: parse_fixed::<32>(&acc.balance),
                nonce: acc.nonce,
                code_ptr: if owned_codes[i].is_empty() {
                    std::ptr::null()
                } else {
                    owned_codes[i].as_ptr()
                },
                code_len: owned_codes[i].len(),
                storage_ptr: if owned_slots[i].is_empty() {
                    std::ptr::null()
                } else {
                    owned_slots[i].as_ptr()
                },
                storage_len: owned_slots[i].len(),
            })
            .collect();

        let tx_input = parse_bytes(&w.tx.input);
        let g_tx = GTx {
            from: parse_fixed::<20>(&w.tx.caller),
            to: parse_fixed::<20>(&w.tx.to),
            has_to: if w.tx.to.is_empty() { 0 } else { 1 },
            nonce: w.tx.nonce,
            gas_limit: parse_u64(&w.tx.gas_limit),
            gas_price: parse_fixed::<32>(&w.tx.gas_price),
            value: parse_fixed::<32>(&w.tx.value),
            input_ptr: if tx_input.is_empty() {
                std::ptr::null()
            } else {
                tx_input.as_ptr()
            },
            input_len: tx_input.len(),
        };

        let handle = unsafe {
            (self.lib.prepare)(
                spec_id,
                self.mode as u8,
                &env,
                g_accounts.as_ptr(),
                g_accounts.len(),
                &g_tx,
            )
        };
        if handle.is_null() {
            return Err(format!("gsuite_prepare returned NULL for {} on {}", self.id, w.name));
        }
        Ok(Box::new(PreparedGuillotine {
            lib: Arc::clone(&self.lib),
            handle,
        }))
    }
}

pub fn parse_cli_args() -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    let args: Vec<String> = std::env::args().collect();
    let mut i = 1;
    while i < args.len() {
        if let Some(k) = args[i].strip_prefix("--") {
            if i + 1 < args.len() && !args[i + 1].starts_with("--") {
                map.insert(k.to_string(), args[i + 1].clone());
                i += 2;
            } else {
                map.insert(k.to_string(), "true".to_string());
                i += 1;
            }
        } else {
            i += 1;
        }
    }
    map
}
