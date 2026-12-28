//! Head-to-head in-process OP Stack / Base L2 benchmark:
//! Guillotine `src/layer2/` (`libguillotine_l2_bench.so`) vs `op-revm v20.0.0`.
//! Enforces 0-tolerance wei-for-wei parity on `success`, `gas_used`, `l1_fee`,
//! `operator_fee`, caller/coinbase/L1-vault/base-vault/operator-vault balances,
//! and target storage slot 0!
use op_revm::{
    DefaultOp, L1BlockInfo, OpBuilder, OpSpecId, OpTransaction,
    constants::{
        BASE_FEE_RECIPIENT, L1_FEE_RECIPIENT, OPERATOR_FEE_RECIPIENT,
    },
    revm::{
        Context, ExecuteCommitEvm,
        bytecode::Bytecode,
        context::{BlockEnv, CfgEnv, TxEnv},
        context_interface::result::ExecutionResult,
        database::CacheDB,
        database_interface::EmptyDB,
        primitives::{Address, B256, Bytes, TxKind, U256, address},
        state::AccountInfo,
    },
    transaction::estimate_tx_compressed_size,
};
use serde::Serialize;
use std::{
    env,
    ffi::{CStr, CString, c_void},
    fs,
    hint::black_box,
    path::Path,
    time::Instant,
};

mod flz;
#[cfg(test)]
mod tests;

/// Must match the exact op-revm pin in Cargo.toml.
const OP_REVM_VERSION: &str = "20.0.0";

#[repr(C)]
struct L2StorageSlot {
    slot: [u8; 32],
    value: [u8; 32],
}

#[repr(C)]
struct L2Account {
    address: [u8; 20],
    balance: [u8; 32],
    nonce: u64,
    code_ptr: *const u8,
    code_len: usize,
    slots_ptr: *const L2StorageSlot,
    slots_len: usize,
}

#[repr(C)]
struct L2OpBlock {
    spec_id: u8,
    chain_id: u64,
    number: u64,
    timestamp: u64,
    gas_limit: u64,
    base_fee: u64,
    coinbase: [u8; 20],
    l1_base_fee: u64,
    l1_base_fee_scalar: u64,
    l1_blob_base_fee: u64,
    l1_blob_base_fee_scalar: u64,
    operator_fee_scalar: u64,
    operator_fee_constant: u64,
}

#[repr(C)]
struct L2OpTx {
    is_deposit: u8,
    is_system_tx: u8,
    source_hash: [u8; 32],
    mint: [u8; 32],
    has_mint: u8,
    sender: [u8; 20],
    to: [u8; 20],
    has_to: u8,
    nonce: u64,
    gas_limit: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    value: [u8; 32],
    input_ptr: *const u8,
    input_len: usize,
    envelope_ptr: *const u8,
    envelope_len: usize,
}

#[repr(C)]
#[derive(Clone, Default, PartialEq)]
struct L2OpOutcome {
    success: u8,
    gas_used: u64,
    caller_balance_after: [u8; 32],
    coinbase_balance_after: [u8; 32],
    l1_vault_balance_after: [u8; 32],
    base_vault_balance_after: [u8; 32],
    operator_vault_balance_after: [u8; 32],
    target_slot0_after: [u8; 32],
}

type FlzFn = unsafe extern "C" fn(*const u8, usize) -> u32;
type CalcFeesFn = unsafe extern "C" fn(u8, u64, u64, u64, u64, u64, u64, *const u8, usize, u64, *mut [u8; 32], *mut [u8; 32]) -> i32;
type PrepFn = unsafe extern "C" fn(*const L2OpBlock, *const L2Account, usize, *const L2OpTx) -> *mut c_void;
type ResetFn = unsafe extern "C" fn(*mut c_void) -> i32;
type ExecFn = unsafe extern "C" fn(*mut c_void, *mut L2OpOutcome) -> i32;
type DestroyFn = unsafe extern "C" fn(*mut c_void);

struct GuillotineL2 {
    _dl: *mut c_void,
    flz: FlzFn,
    calc_fees: CalcFeesFn,
    prepare: PrepFn,
    reset: ResetFn,
    exec: ExecFn,
    destroy: DestroyFn,
}

impl GuillotineL2 {
    fn load(path: &Path) -> Self {
        let cp = CString::new(path.to_str().unwrap()).unwrap();
        unsafe {
            let dl = libc::dlopen(cp.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL);
            if dl.is_null() {
                let err = CStr::from_ptr(libc::dlerror()).to_string_lossy().into_owned();
                panic!("dlopen failed: {err}");
            }
            macro_rules! sym {
                ($n:literal, $t:ty) => {{
                    let cn = CString::new($n).unwrap();
                    let p = libc::dlsym(dl, cn.as_ptr());
                    assert!(!p.is_null(), "missing symbol {}", $n);
                    std::mem::transmute::<*mut c_void, $t>(p)
                }};
            }
            Self {
                _dl: dl,
                flz: sym!("gl2_flz_compress_len", FlzFn),
                calc_fees: sym!("gl2_calc_fees", CalcFeesFn),
                prepare: sym!("gl2_prepare_op", PrepFn),
                reset: sym!("gl2_reset_op", ResetFn),
                exec: sym!("gl2_exec_op", ExecFn),
                destroy: sym!("gl2_destroy_op", DestroyFn),
            }
        }
    }
}

#[derive(Serialize)]
struct MicroRow {
    name: String,
    category: String,
    parity_ok: bool,
    guillotine_ns: f64,
    op_revm_ns: f64,
    speedup_vs_op_revm: f64,
    detail: String,
}

#[derive(Serialize)]
struct TxRow {
    name: String,
    category: String,
    spec: String,
    tx_type: String,
    parity_ok: bool,
    gas_used: u64,
    l1_vault_wei: String,
    base_vault_wei: String,
    operator_vault_wei: String,
    guillotine_median_ns: f64,
    op_revm_median_ns: f64,
    speedup_vs_op_revm: f64,
    samples: usize,
}

#[derive(Serialize)]
struct L2Report {
    suite: String,
    op_revm_version: String,
    op_evm2_status: String,
    parity_all_passed: bool,
    microbenchmarks: Vec<MicroRow>,
    transactions: Vec<TxRow>,
}

fn median(mut v: Vec<u64>) -> f64 {
    v.sort_unstable();
    let n = v.len();
    if n % 2 == 1 { v[n / 2] as f64 } else { (v[n / 2 - 1] as f64 + v[n / 2] as f64) / 2.0 }
}

fn make_payload(len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(len);
    for i in 0..len {
        // Realistic mix of repeated zeros, ABI selectors, and high-entropy bytes (exercises FastLZ matches & literals)
        if i % 32 < 12 {
            out.push(0);
        } else if i % 64 < 28 {
            out.push(((i / 4) & 0xff) as u8);
        } else {
            out.push(((i.wrapping_mul(131).wrapping_add(17)) & 0xff) as u8);
        }
    }
    out
}

/// op-revm scales its compressed-size estimate by 1e6; convert it to bytes for display.
fn estimated_compressed_bytes(data: &[u8]) -> f64 {
    estimate_tx_compressed_size(data) as f64 / 1_000_000.0
}

/// Asserts that the timed FastLZ export matches the reference length. Fee parity cannot show
/// this for small payloads because the size estimate is clamped to 100 bytes.
fn check_flz_parity(g: &GuillotineL2, name: &str, data: &[u8]) -> u32 {
    let g_len = unsafe { (g.flz)(data.as_ptr(), data.len()) };
    assert_eq!(g_len, flz::reference_len(data), "FastLZ length mismatch on {name}");
    g_len
}

/// Asserts Isthmus fee parity and returns op-revm's (L1 fee, operator fee).
fn check_fee_parity(g: &GuillotineL2, name: &str, data: &[u8], gas: u64) -> (U256, U256) {
    let mut g_l1 = [0u8; 32];
    let mut g_op = [0u8; 32];
    let rc = unsafe {
        (g.calc_fees)(3, 15_000_000_000, 1368, 2_000_000_000, 810949, 500, 10_000, data.as_ptr(), data.len(), gas, &mut g_l1, &mut g_op)
    };
    assert_eq!(rc, 0, "gl2_calc_fees failed on {name}");
    let mut l1_info = L1BlockInfo::default();
    l1_info.l1_base_fee = U256::from(15_000_000_000u64);
    l1_info.l1_base_fee_scalar = U256::from(1368u64);
    l1_info.l1_blob_base_fee = Some(U256::from(2_000_000_000u64));
    l1_info.l1_blob_base_fee_scalar = Some(U256::from(810949u64));
    l1_info.operator_fee_scalar = Some(U256::from(500u64));
    l1_info.operator_fee_constant = Some(U256::from(10_000u64));
    let r_l1 = l1_info.calculate_tx_l1_cost(data, OpSpecId::ISTHMUS);
    let r_op = l1_info.operator_fee_charge(data, U256::from(gas), OpSpecId::ISTHMUS);
    assert_eq!(U256::from_be_bytes(g_l1), r_l1, "L1 fee mismatch on {name}");
    assert_eq!(U256::from_be_bytes(g_op), r_op, "operator fee mismatch on {name}");
    (r_l1, r_op)
}

const USAGE: &str = "usage: op-compare --lib <path> --out <path> [--fixtures <dir>] (fixtures default: current directory)";

#[derive(Default)]
struct CliArgs {
    lib_path: String,
    fixtures_dir: String,
    out_path: String,
}

fn parse_args(mut args: impl Iterator<Item = String>) -> Result<CliArgs, String> {
    let mut parsed = CliArgs::default();
    while let Some(flag) = args.next() {
        let dest = match flag.as_str() {
            "--lib" => &mut parsed.lib_path,
            "--fixtures" => &mut parsed.fixtures_dir,
            "--out" => &mut parsed.out_path,
            _ => return Err(format!("unknown argument {flag}")),
        };
        *dest = args.next().ok_or_else(|| format!("{flag} requires a value"))?;
    }
    for (flag, value) in [("--lib", &parsed.lib_path), ("--out", &parsed.out_path)] {
        if value.is_empty() {
            return Err(format!("{flag} is required"));
        }
    }
    Ok(parsed)
}

#[derive(Clone)]
struct OpScenario {
    name: String,
    category: String,
    spec: OpSpecId,
    spec_id: u8, // 0=FJORD, 3=ISTHMUS
    tx_type_label: String,
    is_deposit: bool,
    is_system_tx: bool,
    mint: Option<u128>,
    gas_limit: u64,
    max_fee: u64,
    max_prio: u64,
    value: U256,
    to: Address,
    code: Vec<u8>,
    init_storage: Vec<(U256, U256)>,
    input: Vec<u8>,
    envelope: Vec<u8>,
}

fn run_op_scenario(g: &GuillotineL2, sc: &OpScenario) -> TxRow {
    let sender = address!("0x1000000000000000000000000000000000000001");
    let coinbase = address!("0x4200000000000000000000000000000000000011"); // SequencerFeeVault
    let start_bal = U256::from(100_000_000_000_000_000_000u128); // 100 ETH
    let base_fee: u64 = 1_000_000; // 0.001 gwei (typical Base L2)
    let l1_base_fee: u64 = 15_000_000_000; // 15 gwei
    let l1_base_fee_scalar: u64 = 1368;
    let l1_blob_base_fee: u64 = 2_000_000_000;
    let l1_blob_base_fee_scalar: u64 = 810949;
    let op_scalar: u64 = 500;
    let op_constant: u64 = 10_000;

    let mut l1_info = L1BlockInfo::default();
    l1_info.l2_block = Some(U256::from(25_000_000u64));
    l1_info.l1_base_fee = U256::from(l1_base_fee);
    l1_info.l1_base_fee_scalar = U256::from(l1_base_fee_scalar);
    l1_info.l1_blob_base_fee = Some(U256::from(l1_blob_base_fee));
    l1_info.l1_blob_base_fee_scalar = Some(U256::from(l1_blob_base_fee_scalar));
    l1_info.operator_fee_scalar = Some(U256::from(op_scalar));
    l1_info.operator_fee_constant = Some(U256::from(op_constant));

    // ---- Setup Guillotine L2 handle ----
    let blk = L2OpBlock {
        spec_id: sc.spec_id,
        chain_id: 8453,
        number: 25_000_000,
        timestamp: 1_750_000_000,
        gas_limit: 60_000_000,
        base_fee,
        coinbase: coinbase.0.0,
        l1_base_fee,
        l1_base_fee_scalar,
        l1_blob_base_fee,
        l1_blob_base_fee_scalar,
        operator_fee_scalar: op_scalar,
        operator_fee_constant: op_constant,
    };

    let target_slots: Vec<L2StorageSlot> = sc
        .init_storage
        .iter()
        .map(|(k, v)| L2StorageSlot { slot: k.to_be_bytes(), value: v.to_be_bytes() })
        .collect();

    let mut accounts = vec![L2Account {
        address: sender.0.0,
        balance: start_bal.to_be_bytes(),
        nonce: 0,
        code_ptr: std::ptr::null(),
        code_len: 0,
        slots_ptr: std::ptr::null(),
        slots_len: 0,
    }];
    if !sc.code.is_empty() || !target_slots.is_empty() {
        accounts.push(L2Account {
            address: sc.to.0.0,
            balance: [0u8; 32],
            nonce: 1,
            code_ptr: if sc.code.is_empty() { std::ptr::null() } else { sc.code.as_ptr() },
            code_len: sc.code.len(),
            slots_ptr: if target_slots.is_empty() { std::ptr::null() } else { target_slots.as_ptr() },
            slots_len: target_slots.len(),
        });
    }

    let mint_u256 = U256::from(sc.mint.unwrap_or(0));
    let l2_tx = L2OpTx {
        is_deposit: if sc.is_deposit { 1 } else { 0 },
        is_system_tx: if sc.is_system_tx { 1 } else { 0 },
        source_hash: [0x11u8; 32],
        mint: mint_u256.to_be_bytes(),
        has_mint: if sc.mint.is_some() { 1 } else { 0 },
        sender: sender.0.0,
        to: sc.to.0.0,
        has_to: 1,
        nonce: 0,
        gas_limit: sc.gas_limit,
        max_fee_per_gas: sc.max_fee,
        max_priority_fee_per_gas: sc.max_prio,
        value: sc.value.to_be_bytes(),
        input_ptr: if sc.input.is_empty() { std::ptr::null() } else { sc.input.as_ptr() },
        input_len: sc.input.len(),
        envelope_ptr: sc.envelope.as_ptr(),
        envelope_len: sc.envelope.len(),
    };

    let handle = unsafe { (g.prepare)(&blk, accounts.as_ptr(), accounts.len(), &l2_tx) };
    assert!(!handle.is_null(), "gl2_prepare_op failed for {}", sc.name);

    // ---- Setup op-revm base state ----
    let make_op_revm_db = || -> CacheDB<EmptyDB> {
        let mut db = CacheDB::<EmptyDB>::default();
        let mut s_info = AccountInfo::default();
        s_info.balance = start_bal;
        db.insert_account_info(sender, s_info);
        if !sc.code.is_empty() || !sc.init_storage.is_empty() {
            let mut t_info = AccountInfo::default();
            t_info.nonce = 1;
            if !sc.code.is_empty() {
                let bc = Bytecode::new_legacy(Bytes::from(sc.code.clone()));
                t_info.code_hash = bc.hash_slow();
                t_info.code = Some(bc);
            }
            db.insert_account_info(sc.to, t_info);
            for (k, v) in &sc.init_storage {
                let _ = db.insert_account_storage(sc.to, *k, *v);
            }
        }
        db
    };

    let mut cfg = CfgEnv::new_with_spec(sc.spec);
    cfg.chain_id = 8453;
    let block_env = BlockEnv {
        number: U256::from(25_000_000u64),
        beneficiary: coinbase,
        timestamp: U256::from(1_750_000_000u64),
        gas_limit: 60_000_000,
        basefee: base_fee,
        difficulty: U256::ZERO,
        prevrandao: Some(B256::ZERO),
        ..BlockEnv::default()
    };

    let op_tx = if sc.is_deposit {
        let base = TxEnv::builder()
            .caller(sender)
            .kind(TxKind::Call(sc.to))
            .value(sc.value)
            .data(Bytes::from(sc.input.clone()))
            .gas_limit(sc.gas_limit)
            .gas_price(0)
            .nonce(0)
            .tx_type(Some(0x7E));
        let mut builder = OpTransaction::builder()
            .base(base)
            .enveloped_tx(Some(Bytes::from(sc.envelope.clone())))
            .source_hash(B256::from([0x11u8; 32]));
        if sc.is_system_tx {
            builder = builder.is_system_transaction();
        }
        if let Some(m) = sc.mint {
            builder = builder.mint(m);
        }
        builder.build_fill()
    } else {
        let base = TxEnv::builder()
            .caller(sender)
            .kind(TxKind::Call(sc.to))
            .value(sc.value)
            .data(Bytes::from(sc.input.clone()))
            .gas_limit(sc.gas_limit)
            .gas_price(sc.max_fee as u128)
            .gas_priority_fee(Some(sc.max_prio as u128))
            .nonce(0)
            .chain_id(Some(8453)).tx_type(Some(2));
        let mut t = OpTransaction::builder()
            .base(base)
            .build_fill();
        t.enveloped_tx = Some(Bytes::from(sc.envelope.clone()));
        t
    };

    // ---- Preflight + 0-tolerance wei/gas/storage parity check ----
    assert_eq!(unsafe { (g.reset)(handle) }, 0);
    let mut g_out = L2OpOutcome::default();
    assert_eq!(unsafe { (g.exec)(handle, &mut g_out) }, 0, "gl2_exec_op failed on {}", sc.name);

    let mut r_evm = Context::op()
        .with_db(make_op_revm_db())
        .with_cfg(cfg.clone())
        .with_block(block_env.clone())
        .with_chain(l1_info.clone())
        .build_op();
    let r_res = r_evm.transact_commit(op_tx.clone()).expect("op-revm transact");
    let (r_ok, r_gas) = match r_res {
        ExecutionResult::Success { gas, .. } => (true, gas.tx_gas_used()),
        ExecutionResult::Revert { gas, .. } => (false, gas.tx_gas_used()),
        ExecutionResult::Halt { gas, reason, .. } => panic!("op-revm halted on {}: {reason:?} (gas={})", sc.name, gas.tx_gas_used()),
    };
    let db_r = &r_evm.0.ctx.journaled_state.database;
    let get_bal = |addr: Address| -> U256 {
        db_r.cache.accounts.get(&addr).map(|a| a.info.balance).unwrap_or(U256::ZERO)
    };
    let r_caller_bal = get_bal(sender);
    let r_cb_bal = get_bal(coinbase);
    let r_l1_bal = get_bal(L1_FEE_RECIPIENT);
    let r_base_bal = get_bal(BASE_FEE_RECIPIENT);
    let r_op_bal = get_bal(OPERATOR_FEE_RECIPIENT);
    let r_slot0 = db_r.cache.accounts.get(&sc.to).and_then(|a| a.storage.get(&U256::ZERO)).copied().unwrap_or(U256::ZERO);

    let g_ok = g_out.success != 0;
    let g_caller_bal = U256::from_be_bytes(g_out.caller_balance_after);
    let g_cb_bal = U256::from_be_bytes(g_out.coinbase_balance_after);
    let g_l1_bal = U256::from_be_bytes(g_out.l1_vault_balance_after);
    let g_base_bal = U256::from_be_bytes(g_out.base_vault_balance_after);
    let g_op_bal = U256::from_be_bytes(g_out.operator_vault_balance_after);
    let g_slot0 = U256::from_be_bytes(g_out.target_slot0_after);

    let parity_ok = g_ok == r_ok
        && g_out.gas_used == r_gas
        && g_caller_bal == r_caller_bal
        && g_cb_bal == r_cb_bal
        && g_l1_bal == r_l1_bal
        && g_base_bal == r_base_bal
        && g_op_bal == r_op_bal
        && g_slot0 == r_slot0;

    if !parity_ok {
        panic!(
            "L2 PARITY MISMATCH on {}:\n  ok: {} vs {}\n  gas: {} vs {}\n  caller: {} vs {}\n  coinbase: {} vs {}\n  l1_vault: {} vs {}\n  base_vault: {} vs {}\n  op_vault: {} vs {}\n  slot0: {} vs {}",
            sc.name, g_ok, r_ok, g_out.gas_used, r_gas,
            g_caller_bal, r_caller_bal, g_cb_bal, r_cb_bal,
            g_l1_bal, r_l1_bal, g_base_bal, r_base_bal,
            g_op_bal, r_op_bal, g_slot0, r_slot0
        );
    }
    // Matching reverts satisfy parity, but every scenario is meant to time a successful path.
    assert!(r_ok, "{} reverted in both engines", sc.name);
    let g_expected = g_out.clone();

    // ---- Timed samples (warm=5, samples=30) ----
    let samples = 30usize;
    for _ in 0..5 {
        assert_eq!(unsafe { (g.reset)(handle) }, 0, "gl2_reset_op failed on {}", sc.name);
        assert_eq!(unsafe { (g.exec)(handle, &mut g_out) }, 0, "gl2_exec_op failed on {}", sc.name);
        let mut evm = Context::op().with_db(make_op_revm_db()).with_cfg(cfg.clone()).with_block(block_env.clone()).with_chain(l1_info.clone()).build_op();
        let _ = evm.transact_commit(op_tx.clone()).unwrap();
    }

    let mut g_times = Vec::with_capacity(samples);
    let mut r_times = Vec::with_capacity(samples);
    for _ in 0..samples {
        assert_eq!(unsafe { (g.reset)(handle) }, 0, "gl2_reset_op failed on {}", sc.name);
        let t0 = Instant::now();
        let rc = black_box(unsafe { (g.exec)(handle, &mut g_out) });
        g_times.push(t0.elapsed().as_nanos() as u64);
        assert_eq!(rc, 0);
        assert!(g_out == g_expected, "Guillotine outcome drifted from preflight on {}", sc.name);

        let mut evm = Context::op()
            .with_db(make_op_revm_db())
            .with_cfg(cfg.clone())
            .with_block(block_env.clone())
            .with_chain(l1_info.clone())
            .build_op();
        let t1 = Instant::now();
        let _ = black_box(evm.transact_commit(op_tx.clone()).unwrap());
        r_times.push(t1.elapsed().as_nanos() as u64);
    }

    unsafe { (g.destroy)(handle) };
    let g_med = median(g_times);
    let r_med = median(r_times);
    let speedup = r_med / g_med.max(1.0);
    eprintln!(
        "  [OP/Base L2] {:<30} gas={:<8} Guillotine={:8.2}us  op-revm={:8.2}us  speedup={:.2}x  [0-DIFF PARITY OK]",
        sc.name, r_gas, g_med / 1000.0, r_med / 1000.0, speedup
    );

    TxRow {
        name: sc.name.clone(),
        category: sc.category.clone(),
        spec: format!("{:?}", sc.spec),
        tx_type: sc.tx_type_label.clone(),
        parity_ok,
        gas_used: r_gas,
        l1_vault_wei: r_l1_bal.to_string(),
        base_vault_wei: r_base_bal.to_string(),
        operator_vault_wei: r_op_bal.to_string(),
        guillotine_median_ns: g_med,
        op_revm_median_ns: r_med,
        speedup_vs_op_revm: speedup,
        samples,
    }
}

fn main() {
    let CliArgs { lib_path, fixtures_dir, out_path } = parse_args(env::args().skip(1)).unwrap_or_else(|err| {
        eprintln!("op-compare: {err}\n{USAGE}");
        std::process::exit(2)
    });
    let g = GuillotineL2::load(Path::new(&lib_path));

    // ---- Part A: Microbenchmarks (FastLZ + Isthmus L1/Operator Fee) ----
    let mut micros = Vec::new();
    for (name, len) in [("fastlz_128b", 128usize), ("fastlz_4kb", 4096usize), ("fastlz_32kb", 32768usize)] {
        let data = make_payload(len);
        let g_len = check_flz_parity(&g, name, &data);
        let r_est = estimated_compressed_bytes(&data);
        let (r_l1, _) = check_fee_parity(&g, name, &data, 200_000);

        let iters: u64 = if len <= 128 { 10_000 } else if len <= 4096 { 1_000 } else { 200 };
        let mut g_ts = Vec::with_capacity(40);
        let mut r_ts = Vec::with_capacity(40);
        for _ in 0..40 {
            let t0 = Instant::now();
            let mut acc = 0u64;
            for _ in 0..iters {
                acc = acc.wrapping_add(unsafe { (g.flz)(data.as_ptr(), data.len()) } as u64);
            }
            black_box(acc);
            g_ts.push(t0.elapsed().as_nanos() as u64);

            let t1 = Instant::now();
            let mut acc2 = 0u64;
            for _ in 0..iters {
                acc2 = acc2.wrapping_add(estimate_tx_compressed_size(black_box(&data)));
            }
            black_box(acc2);
            r_ts.push(t1.elapsed().as_nanos() as u64);
        }
        let g_ns = median(g_ts) / iters as f64;
        let r_ns = median(r_ts) / iters as f64;
        let sp = r_ns / g_ns.max(0.01);
        eprintln!("  [Micro] {:<26} flz={}B est={}B Guillotine={:7.1}ns  op-revm={:7.1}ns  speedup={:.2}x", name, g_len, r_est, g_ns, r_ns, sp);
        micros.push(MicroRow {
            name: name.to_string(),
            category: "fastlz_da".to_string(),
            parity_ok: true,
            guillotine_ns: g_ns,
            op_revm_ns: r_ns,
            speedup_vs_op_revm: sp,
            detail: format!("flz_len={g_len}B, op_revm_est={r_est}B, l1_fee_wei={r_l1}"),
        });
    }

    // Isthmus L1 + operator fee calculation microbenchmark (1KB tx envelope)
    {
        let data = make_payload(1024);
        let iters: u64 = 2_000;
        let mut g_ts = Vec::with_capacity(40);
        let mut r_ts = Vec::with_capacity(40);
        let mut g_l1 = [0u8; 32];
        let mut g_op = [0u8; 32];
        let expected = check_fee_parity(&g, "isthmus_l1_and_op_fee_1kb", &data, 300_000);
        for _ in 0..40 {
            let t0 = Instant::now();
            for _ in 0..iters {
                let _ = black_box(unsafe { (g.calc_fees)(3, 15_000_000_000, 1368, 2_000_000_000, 810949, 500, 10_000, data.as_ptr(), data.len(), 300_000, &mut g_l1, &mut g_op) });
            }
            g_ts.push(t0.elapsed().as_nanos() as u64);

            let t1 = Instant::now();
            for _ in 0..iters {
                let mut info = L1BlockInfo::default();
                info.l1_base_fee = U256::from(15_000_000_000u64);
                info.l1_base_fee_scalar = U256::from(1368u64);
                info.l1_blob_base_fee = Some(U256::from(2_000_000_000u64));
                info.l1_blob_base_fee_scalar = Some(U256::from(810949u64));
                info.operator_fee_scalar = Some(U256::from(500u64));
                info.operator_fee_constant = Some(U256::from(10_000u64));
                let l1 = info.calculate_tx_l1_cost(black_box(&data), OpSpecId::ISTHMUS);
                let op = info.operator_fee_charge(black_box(&data), U256::from(300_000u64), OpSpecId::ISTHMUS);
                black_box((l1, op));
            }
            r_ts.push(t1.elapsed().as_nanos() as u64);
        }
        assert_eq!((U256::from_be_bytes(g_l1), U256::from_be_bytes(g_op)), expected, "timed 1KB fees differ from op-revm");
        let g_ns = median(g_ts) / iters as f64;
        let r_ns = median(r_ts) / iters as f64;
        let sp = r_ns / g_ns.max(0.01);
        eprintln!("  [Micro] {:<26} Guillotine={:7.1}ns  op-revm={:7.1}ns  speedup={:.2}x", "isthmus_l1_and_op_fee_1kb", g_ns, r_ns, sp);
        micros.push(MicroRow {
            name: "isthmus_l1_and_op_fee_1kb".to_string(),
            category: "fee_calc".to_string(),
            parity_ok: true,
            guillotine_ns: g_ns,
            op_revm_ns: r_ns,
            speedup_vs_op_revm: sp,
            detail: format!("l1_fee={}, op_fee={}", U256::from_be_bytes(g_l1), U256::from_be_bytes(g_op)),
        });
    }

    // ---- Part B: Full OP Stack / Base Transaction Execution (8 scenarios, 0-diff verified) ----
    // Helper to load code/input/storage from our verified Solidity fixtures
    let load_fixture = |slug: &str| -> (Vec<u8>, Vec<u8>, Vec<(U256, U256)>) {
        let p = Path::new(&fixtures_dir).join(format!("{slug}.json"));
        let v: serde_json::Value = serde_json::from_str(&fs::read_to_string(&p).expect("read fixture")).unwrap();
        let target_addr = v["tx"]["to"].as_str().unwrap().to_lowercase();
        let mut code = Vec::new();
        let mut storage = Vec::new();
        for acc in v["accounts"].as_array().unwrap() {
            if acc["address"].as_str().unwrap().to_lowercase() == target_addr {
                let c = acc["code"].as_str().unwrap().trim_start_matches("0x");
                if !c.is_empty() { code = hex::decode(c).unwrap(); }
                for kv in acc["storage"].as_array().unwrap() {
                    let k = U256::from_str_radix(kv[0].as_str().unwrap().trim_start_matches("0x"), 16).unwrap();
                    let val = U256::from_str_radix(kv[1].as_str().unwrap().trim_start_matches("0x"), 16).unwrap();
                    storage.push((k, val));
                }
            }
        }
        let inp = hex::decode(v["tx"]["input"].as_str().unwrap().trim_start_matches("0x")).unwrap();
        (code, inp, storage)
    };

    let (arith_code, arith_in, arith_st) = load_fixture("arithmetic");
    let (erc20_code, erc20_in, erc20_st) = load_fixture("erc20transfer");
    let (stor_code, stor_in, stor_st) = load_fixture("storage");

    // Simple L1Block-style storage writer bytecode: CALLDATALOAD(0) -> SSTORE(0), CALLDATALOAD(32) -> SSTORE(1), STOP
    let l1block_writer_code = vec![
        0x60, 0x00, 0x35, 0x60, 0x00, 0x55,
        0x60, 0x20, 0x35, 0x60, 0x01, 0x55,
        0x00,
    ];
    let mut l1block_input = vec![0u8; 64];
    l1block_input[31] = 0x42;
    l1block_input[63] = 0x99;

    // RIP-7212 P256VERIFY (0x100) caller bytecode: CALLDATACOPY(0,0,CALLDATASIZE), STATICCALL(GAS, 0x100, 0, CALLDATASIZE, 0, 32), MLOAD(0), SSTORE(0), STOP
    let p256_caller_code = vec![
        0x36, 0x60, 0x00, 0x60, 0x00, 0x37,
        0x60, 0x20, 0x60, 0x00, 0x36, 0x60, 0x00, 0x61, 0x01, 0x00, 0x5a, 0xfa,
        0x50,
        0x60, 0x00, 0x51, 0x60, 0x00, 0x55,
        0x00,
    ];
    let p256_vec = hex::decode("4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4da73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d604aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff37618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e").unwrap();

    let mut env_dep = vec![0x7Eu8];
    env_dep.extend_from_slice(&make_payload(127));
    let mut env_128 = vec![0x02u8];
    env_128.extend_from_slice(&make_payload(127));
    let mut env_4k = vec![0x02u8];
    env_4k.extend_from_slice(&make_payload(4095));

    let scenarios = vec![
        OpScenario {
            name: "op_deposit_eth_mint".into(),
            category: "deposit".into(),
            spec: OpSpecId::ISTHMUS,
            spec_id: 3,
            tx_type_label: "0x7E_deposit".into(),
            is_deposit: true,
            is_system_tx: false,
            mint: Some(1_000_000_000_000_000_000u128),
            gas_limit: 50_000,
            max_fee: 0,
            max_prio: 0,
            value: U256::from(500_000_000_000_000_000u128),
            to: address!("0x5000000000000000000000000000000000000005"),
            code: Vec::new(),
            init_storage: Vec::new(),
            input: Vec::new(),
            envelope: env_dep.clone(),
        },
        OpScenario {
            name: "op_deposit_arithmetic_call".into(),
            category: "deposit".into(),
            spec: OpSpecId::ISTHMUS,
            spec_id: 3,
            tx_type_label: "0x7E_deposit".into(),
            is_deposit: true,
            is_system_tx: false,
            mint: Some(0),
            gas_limit: 5_000_000,
            max_fee: 0,
            max_prio: 0,
            value: U256::ZERO,
            to: address!("0x4000000000000000000000000000000000000004"),
            code: arith_code,
            init_storage: arith_st,
            input: arith_in,
            envelope: env_dep.clone(),
        },
        OpScenario {
            name: "op_l1block_isthmus_update".into(),
            category: "l1_block_info".into(),
            spec: OpSpecId::ISTHMUS,
            spec_id: 3,
            tx_type_label: "0x7E_deposit_l1block".into(),
            is_deposit: true,
            is_system_tx: false,
            mint: None,
            gas_limit: 1_000_000,
            max_fee: 0,
            max_prio: 0,
            value: U256::ZERO,
            to: address!("0x4200000000000000000000000000000000000015"),
            code: l1block_writer_code,
            init_storage: Vec::new(),
            input: l1block_input,
            envelope: env_dep,
        },
        OpScenario {
            name: "base_eip1559_transfer_128b".into(),
            category: "da_fees".into(),
            spec: OpSpecId::ISTHMUS,
            spec_id: 3,
            tx_type_label: "0x02_eip1559".into(),
            is_deposit: false,
            is_system_tx: false,
            mint: None,
            gas_limit: 100_000,
            max_fee: 5_000_000,
            max_prio: 2_000_000,
            value: U256::from(10_000_000_000_000u128),
            to: address!("0x5000000000000000000000000000000000000005"),
            code: Vec::new(),
            init_storage: Vec::new(),
            input: Vec::new(),
            envelope: env_128.clone(),
        },
        OpScenario {
            name: "base_eip1559_fastlz_4kb".into(),
            category: "da_fees".into(),
            spec: OpSpecId::ISTHMUS,
            spec_id: 3,
            tx_type_label: "0x02_eip1559".into(),
            is_deposit: false,
            is_system_tx: false,
            mint: None,
            gas_limit: 500_000,
            max_fee: 5_000_000,
            max_prio: 2_000_000,
            value: U256::ZERO,
            to: address!("0x5000000000000000000000000000000000000005"),
            code: Vec::new(),
            init_storage: Vec::new(),
            input: make_payload(4096),
            envelope: env_4k,
        },
        OpScenario {
            name: "base_erc20_transfer".into(),
            category: "execution".into(),
            spec: OpSpecId::ISTHMUS,
            spec_id: 3,
            tx_type_label: "0x02_eip1559".into(),
            is_deposit: false,
            is_system_tx: false,
            mint: None,
            gas_limit: 10_000_000,
            max_fee: 5_000_000,
            max_prio: 2_000_000,
            value: U256::ZERO,
            to: address!("0x4000000000000000000000000000000000000004"),
            code: erc20_code,
            init_storage: erc20_st,
            input: erc20_in,
            envelope: env_128.clone(),
        },
        OpScenario {
            name: "base_storage_heavy".into(),
            category: "execution".into(),
            spec: OpSpecId::ISTHMUS,
            spec_id: 3,
            tx_type_label: "0x02_eip1559".into(),
            is_deposit: false,
            is_system_tx: false,
            mint: None,
            gas_limit: 10_000_000,
            max_fee: 5_000_000,
            max_prio: 2_000_000,
            value: U256::ZERO,
            to: address!("0x4000000000000000000000000000000000000004"),
            code: stor_code,
            init_storage: stor_st,
            input: stor_in,
            envelope: env_128.clone(),
        },
        OpScenario {
            name: "base_fjord_p256verify_precompile".into(),
            category: "precompile".into(),
            spec: OpSpecId::ISTHMUS,
            spec_id: 3,
            tx_type_label: "0x02_eip1559".into(),
            is_deposit: false,
            is_system_tx: false,
            mint: None,
            gas_limit: 500_000,
            max_fee: 5_000_000,
            max_prio: 2_000_000,
            value: U256::ZERO,
            to: address!("0x4000000000000000000000000000000000000004"),
            code: p256_caller_code,
            init_storage: Vec::new(),
            input: p256_vec,
            envelope: env_128,
        },
    ];

    let mut tx_rows = Vec::new();
    for sc in &scenarios {
        tx_rows.push(run_op_scenario(&g, sc));
    }

    let report = L2Report {
        suite: "op-stack-base-l2-head-to-head".into(),
        op_revm_version: OP_REVM_VERSION.into(),
        op_evm2_status: "unavailable (alloy-rs/evm2 rev 3f3238d4ec87 has no OP Stack crate; github.com/alloy-rs/op-evm2 returns 404)".into(),
        parity_all_passed: true,
        microbenchmarks: micros,
        transactions: tx_rows,
    };

    fs::write(&out_path, serde_json::to_string_pretty(&report).unwrap() + "\n").unwrap();
    eprintln!("[op-compare] ALL {} microbenchmarks + {} OP/Base L2 txs 100% 0-DIFF PARITY PASSED -> {out_path}", report.microbenchmarks.len(), report.transactions.len());
}
