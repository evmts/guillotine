//! Rust FFI CLI runner calling Guillotine's official C ABI (`libguillotine_ffi.so`).
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    env,
    ffi::{CStr, CString, c_char, c_void},
    fs,
    hint::black_box,
    time::Instant,
};

#[derive(Deserialize)]
struct BlockSpec { number: String, timestamp: String, coinbase: String, basefee: String, prevrandao: String, gas_limit: String, chain_id: String }
#[derive(Deserialize)]
struct AccountSpec { address: String, balance: String, nonce: u64, code: String, storage: Vec<[String; 2]> }
#[derive(Deserialize)]
struct TxSpec { caller: String, to: String, value: String, input: String, gas_limit: String, gas_price: String, nonce: u64 }
#[derive(Deserialize)]
struct Workload { name: String, hardfork: String, block: BlockSpec, accounts: Vec<AccountSpec>, tx: TxSpec }

#[repr(C)]
struct BlockInfoFFI {
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    coinbase: [u8; 20],
    base_fee: u64,
    chain_id: u64,
    difficulty: u64,
    prev_randao: [u8; 32],
}

#[repr(C)]
struct TxParamsFFI {
    tx_type: u8,
    from: [u8; 20],
    to: [u8; 20],
    has_to: bool,
    nonce: u64,
    has_nonce: bool,
    gas_limit: u64,
    value: [u8; 32],
    gas_price: [u8; 32],
    max_fee_per_gas: [u8; 32],
    has_max_fee: bool,
    max_priority_fee_per_gas: [u8; 32],
    input: *const u8,
    input_len: usize,
    disable_balance_check: bool,
}

// Keep the same LP64 pins as src/evm_c_api.zig. The final field is read
// on every submitted transaction even when all fee fields are zero.
#[cfg(target_pointer_width = "64")]
const _: () = {
    assert!(std::mem::size_of::<TxParamsFFI>() == 232);
    assert!(std::mem::offset_of!(TxParamsFFI, disable_balance_check) == 224);
};

#[repr(C)]
struct EvmResult {
    success: bool,
    gas_left: u64,
    output: *const u8,
    output_len: usize,
    error_message: *const c_char,
    logs: *const c_void,
    logs_len: usize,
    selfdestructs: *const c_void,
    selfdestructs_len: usize,
    accessed_addresses: *const c_void,
    accessed_addresses_len: usize,
    accessed_storage: *const c_void,
    accessed_storage_len: usize,
    created_address: [u8; 20],
    has_created_address: bool,
    trace_json: *const u8,
    trace_json_len: usize,
}

fn trim_hex(s: &str) -> &str { s.trim().strip_prefix("0x").or_else(|| s.trim().strip_prefix("0X")).unwrap_or(s.trim()) }
fn parse_u64(s: &str) -> u64 { let h = trim_hex(s); if h.is_empty() { 0 } else { u64::from_str_radix(h, 16).unwrap() } }
fn parse_fixed<const N: usize>(s: &str) -> [u8; N] {
    let h = trim_hex(s);
    let mut out = [0u8; N];
    if h.is_empty() { return out; }
    let p = if h.len() % 2 == 1 { format!("0{h}") } else { h.to_string() };
    let b = hex::decode(&p).unwrap();
    out[N - b.len()..].copy_from_slice(&b);
    out
}
fn parse_bytes(s: &str) -> Vec<u8> { let h = trim_hex(s); if h.is_empty() { Vec::new() } else { hex::decode(h).unwrap() } }

struct Args {
    workload: String,
    internal_runs: usize,
    measure_startup: bool,
}

fn parse_args(args: &[String]) -> Result<Args, String> {
    let mut parsed = Args { workload: String::new(), internal_runs: 1, measure_startup: false };
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--measure-startup" => parsed.measure_startup = true,
            "--workload" => {
                parsed.workload = args.next().ok_or("--workload requires a value")?.clone();
            }
            "--internal-runs" => {
                let value = args.next().ok_or("--internal-runs requires a value")?;
                parsed.internal_runs = value
                    .parse::<usize>()
                    .map_err(|e| format!("invalid --internal-runs value {value:?}: {e}"))?;
            }
            _ => {}
        }
    }
    if parsed.internal_runs == 0 && !parsed.measure_startup {
        return Err("--internal-runs must be at least 1".to_string());
    }
    Ok(parsed)
}

fn format_result(
    name: &str,
    internal_runs: usize,
    success: bool,
    gas_used: u64,
    output_sha256: &str,
    total_ns: u64,
) -> String {
    let name = serde_json::to_string(name).unwrap();
    format!(
        "{{\"engine\":\"guillotine-rs\",\"workload\":{},\"internal_runs\":{},\"success\":{},\"gas_used\":{},\"output_sha256\":\"{}\",\"exec_total_ns\":{},\"exec_per_run_ns\":{:.2}}}",
        name, internal_runs, success, gas_used, output_sha256, total_ns, total_ns as f64 / internal_runs as f64
    )
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let Args { workload, internal_runs, measure_startup } = parse_args(&args).unwrap_or_else(|e| {
        eprintln!("error: {e}");
        std::process::exit(2);
    });
    if measure_startup {
        println!("{{\"engine\":\"guillotine-rs\",\"startup_only\":true}}");
        return;
    }

    let lib_path = env::var("GUILLOTINE_FFI_LIB").expect("GUILLOTINE_FFI_LIB env var required");
    let c_lib = CString::new(lib_path).unwrap();
    let dl = unsafe { libc::dlopen(c_lib.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
    assert!(!dl.is_null(), "dlopen libguillotine_ffi failed");
    macro_rules! sym {
        ($name:literal, $ty:ty) => {{
            let cname = CString::new($name).unwrap();
            let ptr = unsafe { libc::dlsym(dl, cname.as_ptr()) };
            assert!(!ptr.is_null(), "missing symbol {}", $name);
            unsafe { std::mem::transmute::<*mut c_void, $ty>(ptr) }
        }};
    }
    let init_fn = sym!("guillotine_init", unsafe extern "C" fn());
    let create_fork_fn = sym!("guillotine_evm_create_with_fork", unsafe extern "C" fn(*const BlockInfoFFI, u8) -> *mut c_void);
    let destroy_fn = sym!("guillotine_evm_destroy", unsafe extern "C" fn(*mut c_void));
    let set_bal_fn = sym!("guillotine_set_balance", unsafe extern "C" fn(*mut c_void, *const [u8; 20], *const [u8; 32]) -> bool);
    let set_nonce_fn = sym!("guillotine_set_nonce", unsafe extern "C" fn(*mut c_void, *const [u8; 20], u64) -> bool);
    let set_code_fn = sym!("guillotine_set_code", unsafe extern "C" fn(*mut c_void, *const [u8; 20], *const u8, usize) -> bool);
    let set_storage_fn = sym!("guillotine_set_storage", unsafe extern "C" fn(*mut c_void, *const [u8; 20], *const [u8; 32], *const [u8; 32]) -> bool);
    let exec_tx_fn = sym!("guillotine_execute_tx", unsafe extern "C" fn(*mut c_void, *const TxParamsFFI) -> *mut EvmResult);
    let free_res_fn = sym!("guillotine_free_result", unsafe extern "C" fn(*mut EvmResult));
    let last_err_fn = sym!("guillotine_get_last_error", unsafe extern "C" fn() -> *const c_char);

    unsafe { init_fn(); }

    let w: Workload = serde_json::from_str(&fs::read_to_string(&workload).unwrap()).unwrap();
    let fork_id: u8 = if w.hardfork == "CANCUN" { 16 } else { 18 };
    let block = BlockInfoFFI {
        number: parse_u64(&w.block.number),
        timestamp: parse_u64(&w.block.timestamp),
        gas_limit: parse_u64(&w.block.gas_limit),
        coinbase: parse_fixed::<20>(&w.block.coinbase),
        base_fee: parse_u64(&w.block.basefee),
        chain_id: parse_u64(&w.block.chain_id),
        difficulty: 0,
        prev_randao: parse_fixed::<32>(&w.block.prevrandao),
    };
    let parsed_accounts: Vec<([u8; 20], [u8; 32], u64, Vec<u8>, Vec<([u8; 32], [u8; 32])>)> = w
        .accounts
        .iter()
        .map(|a| {
            (
                parse_fixed::<20>(&a.address),
                parse_fixed::<32>(&a.balance),
                a.nonce,
                parse_bytes(&a.code),
                a.storage.iter().map(|[k, v]| (parse_fixed::<32>(k), parse_fixed::<32>(v))).collect(),
            )
        })
        .collect();
    let input_bytes = parse_bytes(&w.tx.input);
    let gas_limit = parse_u64(&w.tx.gas_limit);
    let gas_price = parse_fixed::<32>(&w.tx.gas_price);
    let tx_params = TxParamsFFI {
        tx_type: 0,
        from: parse_fixed::<20>(&w.tx.caller),
        to: parse_fixed::<20>(&w.tx.to),
        has_to: true,
        nonce: w.tx.nonce,
        has_nonce: true,
        gas_limit,
        value: parse_fixed::<32>(&w.tx.value),
        gas_price,
        max_fee_per_gas: gas_price,
        has_max_fee: false,
        max_priority_fee_per_gas: [0u8; 32],
        input: if input_bytes.is_empty() { std::ptr::null() } else { input_bytes.as_ptr() },
        input_len: input_bytes.len(),
        disable_balance_check: false,
    };

    let run_once = || -> (u64, bool, u64, String) {
        let handle = unsafe { create_fork_fn(&block, fork_id) };
        assert!(!handle.is_null(), "create_fork failed");
        for (addr, bal, nonce, code, slots) in &parsed_accounts {
            assert!(unsafe { set_bal_fn(handle, addr, bal) });
            assert!(unsafe { set_nonce_fn(handle, addr, *nonce) });
            if !code.is_empty() {
                assert!(unsafe { set_code_fn(handle, addr, code.as_ptr(), code.len()) });
            }
            for (k, v) in slots {
                assert!(unsafe { set_storage_fn(handle, addr, k, v) });
            }
        }
        let t0 = Instant::now();
        let res_ptr = black_box(unsafe { exec_tx_fn(handle, &tx_params) });
        let dt = t0.elapsed().as_nanos() as u64;
        if res_ptr.is_null() {
            let err = unsafe { CStr::from_ptr(last_err_fn()).to_string_lossy().into_owned() };
            panic!("guillotine_execute_tx returned NULL: {err}");
        }
        let (ok, gas_used, sha) = unsafe {
            let r = &*res_ptr;
            let out = if r.output_len > 0 && !r.output.is_null() {
                std::slice::from_raw_parts(r.output, r.output_len)
            } else {
                &[]
            };
            let mut h = Sha256::new();
            h.update(out);
            (r.success, gas_limit - r.gas_left, hex::encode(h.finalize()))
        };
        unsafe {
            free_res_fn(res_ptr);
            destroy_fn(handle);
        }
        (dt, ok, gas_used, sha)
    };

    if internal_runs > 1 {
        let _ = run_once();
    }
    let mut total_ns: u64 = 0;
    let mut ref_ok = false;
    let mut ref_gas = 0u64;
    let mut ref_sha = String::new();
    for i in 0..internal_runs {
        let (dt, ok, gas_used, sha) = run_once();
        total_ns += dt;
        if i == 0 {
            ref_ok = ok;
            ref_gas = gas_used;
            ref_sha = sha;
        } else {
            assert!(ok == ref_ok && gas_used == ref_gas && sha == ref_sha, "non-deterministic");
        }
    }
    println!("{}", format_result(&w.name, internal_runs, ref_ok, ref_gas, &ref_sha, total_ns));
}

#[cfg(test)]
mod tests {
    use super::format_result;

    #[test]
    fn result_json_preserves_workload_name() {
        for name in ["erc20", "erc20 \"hot\"", "back\\slash", "new\nline"] {
            let line = format_result(name, 2, true, 21000, "ab", 5);
            assert!(!line.contains('\n'));
            let parsed: serde_json::Value = serde_json::from_str(&line).unwrap();
            assert_eq!(parsed["workload"], name);
            assert_eq!(parsed["exec_per_run_ns"], 2.5);
        }
    }
}
