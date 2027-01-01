//! Head-to-head in-process Plasma (`9745`, Reth `prague`) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive)
//! vs `revm` (2 configs: default builds a fresh EVM per iteration, tuned reuses one EVM).
//! Both revm configs share the crate-wide `asm-keccak` feature, build their bytecode
//! before the timer starts, and clone and drop a `CacheDB` inside the timed region,
//! so neither revm column is execution-only time.
//!
//! Plasma mainnet executes with `revm` inside Reth, so `revm` at `SpecId::PRAGUE`
//! is the reference engine. The sponsored zero-fee lane and the USDT0 gas-token
//! lane are settled here independently of Guillotine: XPL moves are applied to
//! account balances and USDT0 moves to token storage directly, without running
//! the token contract for the paymaster's pull and refund.
//!
//! Enforces 0-tolerance parity on `success`, `gas_used`, sender, paymaster and
//! beneficiary XPL, sender, recipient and paymaster USDT0, and `slot0` across EVERY
//! engine & config. The bridge ABI carries only the low 64 bits of balances and
//! storage values, so differences that are a multiple of 2^64 are not detected.

use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    context_interface::result::ExecutionResult,
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::{Address, B256, Bytes, TxKind, U256, address, hardfork::SpecId, keccak256},
    state::AccountInfo,
};
use std::{env, ffi::{CStr, CString}, path::Path, time::Instant};

#[repr(C)]
struct PlasmaTxInput {
    profile_id: u8,
    lane: u8,
    gas_limit: u64,
    value_lo: u64,
    to: [u8; 20],
    code_ptr: *const u8,
    code_len: usize,
    input_ptr: *const u8,
    input_len: usize,
    warmup: u32,
    iters: u32,
}

#[repr(C)]
#[derive(Default, Debug, Clone, Copy)]
struct PlasmaBenchOutcome {
    success: u8,
    gas_used: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    sender_xpl_lo: u64,
    paymaster_xpl_lo: u64,
    beneficiary_xpl_lo: u64,
    sender_usdt0_lo: u64,
    recipient_usdt0_lo: u64,
    paymaster_usdt0_lo: u64,
    slot0_lo: u64,
    median_ns: f64,
}

type BenchFn = unsafe extern "C" fn(*const PlasmaTxInput, *mut PlasmaBenchOutcome) -> i32;
type Db = CacheDB<EmptyDB>;

const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const PAYMASTER: Address = address!("0x000000000000000000000000000000000000fa7e");
const USDT0: Address = address!("0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb");
const BENEFICIARY: Address = address!("0x000000000000000000000000000000000a11b005");
const CHAIN_ID: u64 = 9_745;
const BLOCK_NUMBER: u64 = 33_300_000;
const TIMESTAMP: u64 = 1_790_000_000;
const BLOCK_GAS_LIMIT: u64 = 36_000_000;
const BASE_FEE: u64 = 10_000_000_000;
const MAX_FEE: u64 = 20_000_000_000;
const PRIO_FEE: u64 = 1_000_000_000;
const INITIAL_XPL: u128 = 1_000_000_000_000_000_000_000;
const INITIAL_USDT0: u64 = 1_000_000_000_000;
const TRANSFER_AMOUNT: u64 = 250_000;
const GAS_TOKEN_RATE: u64 = 250_000;
const WEI_PER_XPL: u128 = 1_000_000_000_000_000_000;

const LANE_STANDARD: u8 = 0;
const LANE_SPONSORED: u8 = 1;
const LANE_GAS_TOKEN: u8 = 2;

const TOKEN_CODE: &[u8] = &[
    0x60, 0x00, 0x35, 0x60, 0xe0, 0x1c, 0x80, 0x63, 0xa9, 0x05, 0x9c, 0xbb, 0x14, 0x61, 0x00, 0x22,
    0x57, 0x80, 0x63, 0x23, 0xb8, 0x72, 0xdd, 0x14, 0x61, 0x00, 0x2f, 0x57, 0x5b, 0x60, 0x00, 0x60,
    0x00, 0xfd, 0x5b, 0x50, 0x33, 0x60, 0x04, 0x35, 0x60, 0x24, 0x35, 0x61, 0x00, 0x55, 0x56, 0x5b,
    0x50, 0x60, 0x04, 0x35, 0x60, 0x24, 0x35, 0x60, 0x44, 0x35, 0x82, 0x60, 0x00, 0x52, 0x33, 0x60,
    0x20, 0x52, 0x60, 0x40, 0x60, 0x00, 0x20, 0x80, 0x54, 0x82, 0x81, 0x10, 0x61, 0x00, 0x1c, 0x57,
    0x82, 0x90, 0x03, 0x90, 0x55, 0x5b, 0x82, 0x54, 0x81, 0x81, 0x10, 0x61, 0x00, 0x1c, 0x57, 0x81,
    0x90, 0x03, 0x83, 0x55, 0x81, 0x54, 0x81, 0x01, 0x82, 0x55, 0x60, 0x00, 0x52, 0x90, 0x7f, 0xdd,
    0xf2, 0x52, 0xad, 0x1b, 0xe2, 0xc8, 0x9b, 0x69, 0xc2, 0xb0, 0x68, 0xfc, 0x37, 0x8d, 0xaa, 0x95,
    0x2b, 0xa7, 0xf1, 0x63, 0xc4, 0xa1, 0x16, 0x28, 0xf5, 0x5a, 0x4d, 0xf5, 0x23, 0xb3, 0xef, 0x60,
    0x20, 0x60, 0x00, 0xa3, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3,
];

const COMPUTE_LOOP_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

/// XORs `keccak256(n, 2)` for `n` in `1..=64` into slot 0. The preimage must vary:
/// an even number of identical digests would cancel to zero.
const KECCAK_MAPPING_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x80, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60, 0x40,
    0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50,
    0x60, 0x00, 0x55, 0x00,
];

const AMM_QUOTE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61,
    0x03, 0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01,
    0x90, 0x04, 0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

struct WorkloadDef {
    name: &'static str,
    lane: u8,
    to: Address,
    code: &'static [u8],
    input: Vec<u8>,
    gas_limit: u64,
    value: u64,
    warmup: u32,
    iters: u32,
}

/// `dlopen` the bridge, reporting the path and the loader's reason on failure.
fn open_library(lib_path: &str) -> Result<*mut libc::c_void, String> {
    let c_path = CString::new(lib_path).unwrap();
    let handle = unsafe { libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW) };
    if !handle.is_null() {
        return Ok(handle);
    }
    let err = unsafe { libc::dlerror() };
    let reason = if err.is_null() {
        "unknown error".to_string()
    } else {
        unsafe { CStr::from_ptr(err).to_string_lossy().into_owned() }
    };
    Err(format!("dlopen failed for {lib_path}: {reason}"))
}

fn load_bridge() -> BenchFn {
    let default_lib = if cfg!(target_os = "macos") {
        "zig-out/lib/libguillotine_plasma_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_plasma_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_PLASMA_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine Plasma bridge at {lib_path}; run `zig build bench-chain-plasma-bridge -Dcpu=native`"
    );
    let handle = open_library(&lib_path).unwrap_or_else(|err| panic!("{err}"));
    unsafe {
        let sym = CString::new("gplasma_bench_tx").unwrap();
        let ptr = libc::dlsym(handle, sym.as_ptr());
        assert!(!ptr.is_null(), "dlsym gplasma_bench_tx failed");
        std::mem::transmute::<*mut libc::c_void, BenchFn>(ptr)
    }
}

fn slot_of(addr: Address) -> U256 {
    U256::from_be_slice(addr.as_slice())
}

fn allowance_slot(owner: Address, spender: Address) -> U256 {
    let mut preimage = [0u8; 64];
    preimage[12..32].copy_from_slice(owner.as_slice());
    preimage[44..64].copy_from_slice(spender.as_slice());
    U256::from_be_bytes(keccak256(preimage).0)
}

fn transfer_calldata() -> Vec<u8> {
    let mut out = vec![0u8; 68];
    out[0..4].copy_from_slice(&[0xa9, 0x05, 0x9c, 0xbb]);
    out[16..36].copy_from_slice(RECIPIENT.as_slice());
    out[36..68].copy_from_slice(&U256::from(TRANSFER_AMOUNT).to_be_bytes::<32>());
    out
}

fn insert_code(db: &mut Db, addr: Address, code: &[u8], preanalyze: bool) {
    let bc = if preanalyze {
        Bytecode::new_legacy(Bytes::copy_from_slice(code))
    } else {
        Bytecode::new_raw(Bytes::copy_from_slice(code))
    };
    let info = AccountInfo { balance: U256::ZERO, nonce: 1, code_hash: bc.hash_slow(), code: Some(bc), ..Default::default() };
    db.insert_account_info(addr, info);
}

fn build_revm_db(wl: &WorkloadDef, preanalyze: bool) -> Db {
    let mut db = CacheDB::new(EmptyDB::default());
    let sender_xpl = if wl.lane == LANE_SPONSORED { U256::ZERO } else { U256::from(INITIAL_XPL) };
    let eoa = |balance| AccountInfo { balance, nonce: 0, code_hash: B256::ZERO, code: None, ..Default::default() };
    db.insert_account_info(SENDER, eoa(sender_xpl));
    db.insert_account_info(PAYMASTER, eoa(U256::from(INITIAL_XPL)));
    insert_code(&mut db, USDT0, TOKEN_CODE, preanalyze);
    db.insert_account_storage(USDT0, slot_of(SENDER), U256::from(INITIAL_USDT0)).unwrap();
    db.insert_account_storage(USDT0, allowance_slot(SENDER, PAYMASTER), U256::from(INITIAL_USDT0)).unwrap();
    if !wl.code.is_empty() {
        insert_code(&mut db, CONTRACT, wl.code, preanalyze);
    }
    db
}

fn xpl(db: &Db, addr: Address) -> U256 {
    db.cache.accounts.get(&addr).map(|a| a.info.balance).unwrap_or(U256::ZERO)
}

fn move_xpl(db: &mut Db, from: Address, to: Address, amount: U256) {
    let src = &mut db.cache.accounts.get_mut(&from).expect("source account").info.balance;
    *src = src.checked_sub(amount).expect("XPL underflow");
    db.cache.accounts.get_mut(&to).expect("target account").info.balance += amount;
}

fn slot(db: &Db, addr: Address, key: U256) -> U256 {
    db.cache.accounts.get(&addr).and_then(|a| a.storage.get(&key)).copied().unwrap_or(U256::ZERO)
}

fn usdt0_slot(db: &mut Db, key: U256) -> &mut U256 {
    db.cache.accounts.get_mut(&USDT0).expect("token account").storage.entry(key).or_default()
}

fn sub_usdt0(db: &mut Db, key: U256, amount: U256) {
    let value = usdt0_slot(db, key);
    *value = value.checked_sub(amount).expect("USDT0 underflow");
}

fn move_usdt0(db: &mut Db, from: U256, to: U256, amount: U256) {
    sub_usdt0(db, from, amount);
    *usdt0_slot(db, to) += amount;
}

/// Token base units for `wei` of XPL at `GAS_TOKEN_RATE`, rounded up.
fn token_cost(wei: U256) -> U256 {
    (wei * U256::from(GAS_TOKEN_RATE)).div_ceil(U256::from(WEI_PER_XPL))
}

/// Paymaster work before the transaction: fund the sender's XPL gas and, in the
/// gas-token lane, pull the USDT0 prepayment against the sender's allowance.
fn pre_settle(db: &mut Db, wl: &WorkloadDef) {
    let gas_limit = U256::from(wl.gas_limit);
    match wl.lane {
        LANE_SPONSORED => move_xpl(db, PAYMASTER, SENDER, gas_limit * U256::from(BASE_FEE + PRIO_FEE)),
        LANE_GAS_TOKEN => {
            let reserved = gas_limit * U256::from(MAX_FEE);
            let prepay = token_cost(reserved);
            // `transferFrom(sender, paymaster, prepay)`: spend allowance, move balance.
            sub_usdt0(db, allowance_slot(SENDER, PAYMASTER), prepay);
            move_usdt0(db, slot_of(SENDER), slot_of(PAYMASTER), prepay);
            move_xpl(db, PAYMASTER, SENDER, reserved);
        }
        _ => {}
    }
}

/// Paymaster work after the transaction: reclaim unused XPL, record the sponsored
/// rate ledger, and refund unused USDT0.
fn post_settle(db: &mut Db, wl: &WorkloadDef, gas_used: u64) {
    let price = U256::from(BASE_FEE + PRIO_FEE);
    let spent = U256::from(gas_used) * price;
    match wl.lane {
        LANE_SPONSORED => {
            move_xpl(db, SENDER, PAYMASTER, U256::from(wl.gas_limit) * price - spent);
            let window = (U256::from(TIMESTAMP) << 32) | U256::from(1u64);
            db.insert_account_storage(PAYMASTER, slot_of(SENDER), window).unwrap();
        }
        LANE_GAS_TOKEN => {
            let reserved = U256::from(wl.gas_limit) * U256::from(MAX_FEE);
            move_xpl(db, SENDER, PAYMASTER, reserved - spent);
            let refund = token_cost(reserved) - token_cost(spent);
            move_usdt0(db, slot_of(PAYMASTER), slot_of(SENDER), refund);
        }
        _ => {}
    }
}

fn read_outcome(db: &Db, success: bool, gas_used: u64) -> PlasmaBenchOutcome {
    let lo = |v: U256| v.as_limbs()[0];
    PlasmaBenchOutcome {
        success: u8::from(success),
        gas_used,
        base_fee_paid_lo: gas_used.wrapping_mul(BASE_FEE),
        priority_fee_paid_lo: gas_used.wrapping_mul(PRIO_FEE),
        sender_xpl_lo: lo(xpl(db, SENDER)),
        paymaster_xpl_lo: lo(xpl(db, PAYMASTER)),
        beneficiary_xpl_lo: lo(xpl(db, BENEFICIARY)),
        sender_usdt0_lo: lo(slot(db, USDT0, slot_of(SENDER))),
        recipient_usdt0_lo: lo(slot(db, USDT0, slot_of(RECIPIENT))),
        paymaster_usdt0_lo: lo(slot(db, USDT0, slot_of(PAYMASTER))),
        slot0_lo: lo(slot(db, CONTRACT, U256::ZERO)),
        median_ns: 0.0,
    }
}

/// Run one transaction with paymaster settlement on `$evm` and return the outcome.
macro_rules! run_tx {
    ($evm:expr, $wl:expr, $tx:expr) => {{
        pre_settle(&mut $evm.ctx.journaled_state.database, $wl);
        let res = $evm.transact_commit($tx).unwrap();
        let gas_used = res.tx_gas_used();
        post_settle(&mut $evm.ctx.journaled_state.database, $wl, gas_used);
        let success = matches!(res, ExecutionResult::Success { .. });
        read_outcome(&$evm.ctx.journaled_state.database, success, gas_used)
    }};
}

fn bench_revm_plasma(wl: &WorkloadDef, persistent_vm: bool) -> PlasmaBenchOutcome {
    let base_db = build_revm_db(wl, persistent_vm);
    let mut samples = Vec::with_capacity(wl.iters as usize);
    let mut last = PlasmaBenchOutcome::default();

    // Plasma = stock Reth at Prague: default 24 KiB / 48 KiB code limits, no EIP-7825 cap.
    let mut cfg = CfgEnv::new_with_spec(SpecId::PRAGUE);
    cfg.chain_id = CHAIN_ID;

    let block = BlockEnv {
        number: U256::from(BLOCK_NUMBER),
        beneficiary: BENEFICIARY,
        timestamp: U256::from(TIMESTAMP),
        gas_limit: BLOCK_GAS_LIMIT,
        basefee: BASE_FEE,
        ..Default::default()
    };

    // The sponsored lane pays exactly base fee + policy tip; the other lanes bid MAX_FEE.
    let gas_price = if wl.lane == LANE_SPONSORED { BASE_FEE + PRIO_FEE } else { MAX_FEE };
    let make_tx = || {
        TxEnv::builder()
            .caller(SENDER)
            .kind(TxKind::Call(wl.to))
            .nonce(0)
            .gas_limit(wl.gas_limit)
            .gas_price(gas_price as u128)
            .gas_priority_fee(Some(PRIO_FEE as u128))
            .value(U256::from(wl.value))
            .data(Bytes::copy_from_slice(&wl.input))
            .chain_id(Some(CHAIN_ID))
            .build()
            .unwrap()
    };

    let mut reusable = Context::mainnet()
        .with_db(base_db.clone())
        .with_cfg(cfg.clone())
        .with_block(block.clone())
        .build_mainnet();

    for i in 0..(wl.warmup + wl.iters) {
        let tx = make_tx();
        let t0 = Instant::now();
        last = if persistent_vm {
            reusable.ctx.journaled_state.database = base_db.clone();
            run_tx!(reusable, wl, tx)
        } else {
            let mut evm = Context::mainnet()
                .with_db(base_db.clone())
                .with_cfg(cfg.clone())
                .with_block(block.clone())
                .build_mainnet();
            run_tx!(evm, wl, tx)
        };
        let dt = t0.elapsed().as_nanos() as u64;
        if i >= wl.warmup {
            samples.push(dt);
        }
    }
    samples.sort_unstable();
    let n = samples.len();
    last.median_ns = if n % 2 == 1 {
        samples[n / 2] as f64
    } else {
        (samples[n / 2 - 1] + samples[n / 2]) as f64 / 2.0
    };
    last
}

/// 0-tolerance consensus parity gate between two engines on one workload.
fn assert_parity(name: &str, who: &str, got: &PlasmaBenchOutcome, want: &PlasmaBenchOutcome) {
    assert_eq!(got.success, want.success, "success mismatch on {name} ({who})");
    assert_eq!(got.gas_used, want.gas_used, "gas mismatch on {name} ({who})");
    assert_eq!(got.base_fee_paid_lo, want.base_fee_paid_lo, "base fee mismatch on {name} ({who})");
    assert_eq!(got.priority_fee_paid_lo, want.priority_fee_paid_lo, "priority fee mismatch on {name} ({who})");
    assert_eq!(got.sender_xpl_lo, want.sender_xpl_lo, "sender XPL mismatch on {name} ({who})");
    assert_eq!(got.paymaster_xpl_lo, want.paymaster_xpl_lo, "paymaster XPL mismatch on {name} ({who})");
    assert_eq!(got.beneficiary_xpl_lo, want.beneficiary_xpl_lo, "beneficiary XPL mismatch on {name} ({who})");
    assert_eq!(got.sender_usdt0_lo, want.sender_usdt0_lo, "sender USDT0 mismatch on {name} ({who})");
    assert_eq!(got.recipient_usdt0_lo, want.recipient_usdt0_lo, "recipient USDT0 mismatch on {name} ({who})");
    assert_eq!(got.paymaster_usdt0_lo, want.paymaster_usdt0_lo, "paymaster USDT0 mismatch on {name} ({who})");
    assert_eq!(got.slot0_lo, want.slot0_lo, "slot0 mismatch on {name} ({who})");
}

fn workloads() -> Vec<WorkloadDef> {
    let wl = |name, lane, to, code, input: Vec<u8>, gas_limit, value| WorkloadDef {
        name,
        lane,
        to,
        code,
        input,
        gas_limit,
        value,
        warmup: 24,
        iters: 80,
    };
    let none: &'static [u8] = &[];
    vec![
        wl("xpl_transfer_base_fee_burn", LANE_STANDARD, RECIPIENT, none, vec![], 1_000_000, 1_000_000_000),
        wl("usdt0_transfer_sponsored_zero_fee", LANE_SPONSORED, USDT0, none, transfer_calldata(), 100_000, 0),
        wl("usdt0_transfer_xpl_gas", LANE_STANDARD, USDT0, none, transfer_calldata(), 1_000_000, 0),
        wl("usdt0_transfer_usdt0_gas_token", LANE_GAS_TOKEN, USDT0, none, transfer_calldata(), 1_000_000, 0),
        wl("compute_loop_200", LANE_STANDARD, CONTRACT, COMPUTE_LOOP_CODE, vec![], 1_000_000, 0),
        wl("keccak_mapping_slot_64", LANE_STANDARD, CONTRACT, KECCAK_MAPPING_CODE, vec![], 1_000_000, 0),
        wl("amm_constant_product_64", LANE_STANDARD, CONTRACT, AMM_QUOTE_CODE, vec![], 1_000_000, 0),
        wl("amm_constant_product_64_usdt0_gas_token", LANE_GAS_TOKEN, CONTRACT, AMM_QUOTE_CODE, vec![], 1_000_000, 0),
    ]
}

#[cfg(test)]
mod tests;

fn main() {
    let bridge = load_bridge();

    println!("# Cross-EVM Plasma (`9745`, Reth `prague`) Benchmark: Guillotine vs revm\n");
    println!("| Workload | Lane | Gas | revm-default (ns) | revm-tuned (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs revm-tuned |");
    println!("| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");

    let all = workloads();
    for wl in &all {
        let revm_def = bench_revm_plasma(wl, false);
        let revm_opt = bench_revm_plasma(wl, true);
        assert_eq!(revm_def.success, 1, "revm-default failed on {}", wl.name);
        assert_parity(wl.name, "revm-default vs revm-tuned", &revm_def, &revm_opt);

        let mut g_outs = [PlasmaBenchOutcome::default(); 4];
        for (pid, out) in g_outs.iter_mut().enumerate() {
            let req = PlasmaTxInput {
                profile_id: pid as u8,
                lane: wl.lane,
                gas_limit: wl.gas_limit,
                value_lo: wl.value,
                to: wl.to.0.0,
                code_ptr: if wl.code.is_empty() { std::ptr::null() } else { wl.code.as_ptr() },
                code_len: wl.code.len(),
                input_ptr: if wl.input.is_empty() { std::ptr::null() } else { wl.input.as_ptr() },
                input_len: wl.input.len(),
                warmup: wl.warmup,
                iters: wl.iters,
            };
            let rc = unsafe { bridge(&req, out) };
            assert_eq!(rc, 0, "guillotine bridge error rc={rc} on {} pid={pid}", wl.name);
            // 0-tolerance consensus parity gate: Guillotine vs revm!
            assert_parity(wl.name, &format!("guillotine pid={pid} vs revm-tuned"), out, &revm_opt);
        }

        let lane = ["standard", "sponsored-zero", "gas-token"][wl.lane as usize];
        let best_g = g_outs[1].median_ns.min(g_outs[2].median_ns).min(g_outs[3].median_ns);
        let speedup = revm_opt.median_ns / best_g;
        println!(
            "| `{}` | {} | {} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | **{:.2}x** |",
            wl.name,
            lane,
            revm_opt.gas_used,
            revm_def.median_ns,
            revm_opt.median_ns,
            g_outs[1].median_ns,
            g_outs[2].median_ns,
            g_outs[3].median_ns,
            speedup,
        );
    }
    println!("\n0-tolerance parity: {}/{} workloads x 2 revm configs x 4 Guillotine profiles match (balances and slot0 compared on their low 64 bits).", all.len(), all.len());
}
