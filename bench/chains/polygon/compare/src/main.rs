//! Head-to-head in-process Polygon PoS (`137`, Bor `lisovo-pro`) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive)
//! vs `revm` (2 configs: default builds a fresh EVM per transaction, tuned reuses one EVM).
//!
//! Both revm configs are compiled with `asm-keccak`, and both build their bytecode before timing.
//! Each timed revm sample includes cloning the base CacheDB and dropping a previously
//! created one.
//!
//! Enforces exact parity on `success`, `gas_used`, and the low 64 bits of the
//! `burnt_contract` balance, `coinbase` balance, and `slot0` across every engine & config.
//!
//! Verification workloads, which are checked but not listed in the table, expose the P256
//! result and the value credited to a called contract through `slot0`.

use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    context_interface::result::ExecutionResult,
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::{Address, B256, Bytes, TxKind, U256, address, hardfork::SpecId},
    state::AccountInfo,
};
use std::{env, ffi::CString, path::Path, time::Instant};

#[repr(C)]
struct PolygonTxInput {
    profile_id: u8,
    is_create: u8,
    block_number: u64,
    base_fee: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    gas_limit: u64,
    value_lo: u64,
    sender: [u8; 20],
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
struct PolygonBenchOutcome {
    success: u8,
    gas_used: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    burnt_balance_lo: u64,
    coinbase_balance_lo: u64,
    slot0_lo: u64,
    median_ns: f64,
}

type BenchFn = unsafe extern "C" fn(*const PolygonTxInput, *mut PolygonBenchOutcome) -> i32;

const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const RIO_COINBASE: Address = address!("0x7Ee41D8A25641000661B1EF5E6AE8A00400466B0");
const BURNT_LISOVO: Address = address!("0x3ef57def668054dd750bd260526105c4eeef104f");
const P256_ADDR: Address = address!("0x0000000000000000000000000000000000000100");
const LISOVO_BLOCK: u64 = 83_756_500;
const BASE_FEE: u64 = 25_000_000_000;
const MAX_FEE: u64 = 30_000_000_000;
const PRIO_FEE: u64 = 2_000_000_000;

const COMPUTE_CLZ_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x1e, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90,
    0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

// Hashes (i, 2) for i in 1..=64, so the XORed digests do not cancel to zero.
const KECCAK_MAPPING_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x80, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60,
    0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57,
    0x50, 0x60, 0x00, 0x55, 0x00,
];

const AMM_QUOTE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61,
    0x03, 0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01,
    0x90, 0x04, 0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

const INIT_28K: &[u8] = &[0x61, 0x6d, 0x60, 0x60, 0x00, 0xf3];

// Stores `call success + returndatasize + returned word` in slot 0: a valid signature
// gives 1 + 32 + 1 = 34, a rejected signature gives 1, and a failed call gives 0.
const P256_CHECK_CODE: &[u8] = &[
    0x36, 0x60, 0x00, 0x60, 0x00, 0x37, 0x60, 0x20, 0x60, 0xa0, 0x36, 0x60, 0x00, 0x61, 0x01, 0x00,
    0x5a, 0xfa, 0x3d, 0x01, 0x60, 0xa0, 0x51, 0x01, 0x60, 0x00, 0x55, 0x00,
];

// Stores SELFBALANCE in slot 0.
const BALANCE_CHECK_CODE: &[u8] = &[0x47, 0x60, 0x00, 0x55, 0x00];

const P256_VECTOR_HEX: &str = concat!(
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d",
    "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac",
    "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60",
    "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3",
    "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e",
);

struct WorkloadDef {
    name: &'static str,
    is_create: bool,
    to: Address,
    code: &'static [u8],
    input: Vec<u8>,
    gas_limit: u64,
    value: u64,
    warmup: u32,
    iters: u32,
}

fn load_bridge() -> BenchFn {
    let default_lib = if cfg!(target_os = "macos") {
        "zig-out/lib/libguillotine_polygon_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_polygon_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_POLY_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine Polygon bridge at {lib_path}; run `zig build bench-chain-polygon-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen failed");
        let sym = CString::new("gpoly_bench_tx").unwrap();
        let ptr = libc::dlsym(handle, sym.as_ptr());
        assert!(!ptr.is_null(), "dlsym gpoly_bench_tx failed");
        std::mem::transmute::<*mut libc::c_void, BenchFn>(ptr)
    }
}

fn build_revm_db(wl: &WorkloadDef, preanalyze: bool) -> CacheDB<EmptyDB> {
    let mut db = CacheDB::new(EmptyDB::default());
    db.insert_account_info(
        SENDER,
        AccountInfo {
            balance: U256::from(1_000_000_000_000_000_000_000u128),
            nonce: 0,
            code_hash: B256::ZERO,
            code: None,
            ..Default::default()
        },
    );
    if !wl.code.is_empty() && !wl.is_create {
        let bc = if preanalyze {
            Bytecode::new_legacy(Bytes::copy_from_slice(wl.code))
        } else {
            Bytecode::new_raw(Bytes::copy_from_slice(wl.code))
        };
        let hash = bc.hash_slow();
        db.insert_account_info(
            wl.to,
            AccountInfo {
                balance: U256::ZERO,
                nonce: 1,
                code_hash: hash,
                code: Some(bc),
                ..Default::default()
            },
        );
    }
    db
}

fn bench_revm_polygon(wl: &WorkloadDef, persistent_vm: bool) -> PolygonBenchOutcome {
    let base_db = build_revm_db(wl, persistent_vm);
    let mut samples = Vec::with_capacity(wl.iters as usize);
    let mut last = PolygonBenchOutcome::default();

    let mut cfg = CfgEnv::new_with_spec(SpecId::OSAKA);
    cfg.chain_id = 137;
    cfg.limit_contract_code_size = Some(32_768);
    cfg.limit_contract_initcode_size = Some(49_152);

    let block = BlockEnv {
        number: U256::from(LISOVO_BLOCK),
        beneficiary: RIO_COINBASE,
        timestamp: U256::from(1_765_000_000u64),
        gas_limit: 60_000_000,
        basefee: BASE_FEE,
        ..Default::default()
    };

    let make_tx = || {
        TxEnv::builder()
            .caller(SENDER)
            .kind(if wl.is_create { TxKind::Create } else { TxKind::Call(wl.to) })
            .nonce(0)
            .gas_limit(wl.gas_limit)
            .gas_price(MAX_FEE as u128)
            .gas_priority_fee(Some(PRIO_FEE as u128))
            .value(U256::from(wl.value))
            .data(Bytes::copy_from_slice(&wl.input))
            .chain_id(Some(137))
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
        let (res, burnt_bal, cb_bal, slot0) = if persistent_vm {
            reusable.ctx.journaled_state.database = base_db.clone();
            let res = reusable.transact_commit(tx).unwrap();
            let gas_used = res.tx_gas_used();
            // Polygon Bor BurntContract credit (base_fee * gas_used)
            let base_paid = U256::from(gas_used) * U256::from(BASE_FEE);
            let burnt_info = reusable.ctx.journaled_state.database.cache.accounts.entry(BURNT_LISOVO).or_default();
            burnt_info.info.balance += base_paid;
            let burnt_bal = burnt_info.info.balance;
            let cb_bal = reusable.ctx.journaled_state.database.cache.accounts.get(&RIO_COINBASE).map(|a| a.info.balance).unwrap_or(U256::ZERO);
            let slot0 = reusable.ctx.journaled_state.database.cache.accounts.get(&wl.to).and_then(|a| a.storage.get(&U256::ZERO)).copied().unwrap_or(U256::ZERO);
            (res, burnt_bal, cb_bal, slot0)
        } else {
            let mut evm = Context::mainnet()
                .with_db(base_db.clone())
                .with_cfg(cfg.clone())
                .with_block(block.clone())
                .build_mainnet();
            let res = evm.transact_commit(tx).unwrap();
            let gas_used = res.tx_gas_used();
            let base_paid = U256::from(gas_used) * U256::from(BASE_FEE);
            let burnt_info = evm.ctx.journaled_state.database.cache.accounts.entry(BURNT_LISOVO).or_default();
            burnt_info.info.balance += base_paid;
            let burnt_bal = burnt_info.info.balance;
            let cb_bal = evm.ctx.journaled_state.database.cache.accounts.get(&RIO_COINBASE).map(|a| a.info.balance).unwrap_or(U256::ZERO);
            let slot0 = evm.ctx.journaled_state.database.cache.accounts.get(&wl.to).and_then(|a| a.storage.get(&U256::ZERO)).copied().unwrap_or(U256::ZERO);
            (res, burnt_bal, cb_bal, slot0)
        };
        let dt = t0.elapsed().as_nanos() as u64;
        let success = matches!(res, ExecutionResult::Success { .. });
        let gas_used = res.tx_gas_used();
        let base_paid_u64 = gas_used.saturating_mul(BASE_FEE);
        let prio_paid_u64 = gas_used.saturating_mul(PRIO_FEE);
        last = PolygonBenchOutcome {
            success: u8::from(success),
            gas_used,
            base_fee_paid_lo: base_paid_u64,
            priority_fee_paid_lo: prio_paid_u64,
            burnt_balance_lo: burnt_bal.to::<u64>(),
            coinbase_balance_lo: cb_bal.to::<u64>(),
            slot0_lo: slot0.as_limbs()[0],
            median_ns: 0.0,
        };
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

/// Workloads whose defining result is stored in slot 0, paired with the expected value.
fn verification_workloads(p256_vec: &[u8]) -> Vec<(WorkloadDef, u64)> {
    let mut bad_p256 = p256_vec.to_vec();
    bad_p256[0] ^= 1;
    let check = |name, code, input, value| WorkloadDef { name, is_create: false, to: CONTRACT, code, input, gas_limit: 200_000, value, warmup: 4, iters: 20 };
    vec![
        (check("verify_p256_valid", P256_CHECK_CODE, p256_vec.to_vec(), 0), 34),
        (check("verify_p256_invalid", P256_CHECK_CODE, bad_p256, 0), 1),
        (check("verify_value_credit", BALANCE_CHECK_CODE, vec![], 1_000_000_000), 1_000_000_000),
    ]
}

fn parity_mismatch(expected: &PolygonBenchOutcome, actual: &PolygonBenchOutcome) -> Option<String> {
    let fields = [
        ("success", u64::from(expected.success), u64::from(actual.success)),
        ("gas_used", expected.gas_used, actual.gas_used),
        ("burnt_balance_lo", expected.burnt_balance_lo, actual.burnt_balance_lo),
        ("coinbase_balance_lo", expected.coinbase_balance_lo, actual.coinbase_balance_lo),
        ("slot0_lo", expected.slot0_lo, actual.slot0_lo),
    ];
    fields
        .into_iter()
        .find(|(_, e, a)| e != a)
        .map(|(name, e, a)| format!("{name}: expected {e}, got {a}"))
}

fn best_median(outs: &[PolygonBenchOutcome]) -> f64 {
    outs.iter().map(|o| o.median_ns).fold(f64::INFINITY, f64::min)
}

fn main() {
    let bridge = load_bridge();
    let p256_vec = hex::decode(P256_VECTOR_HEX).unwrap();
    let checks = verification_workloads(&p256_vec);
    let workloads = [
        WorkloadDef { name: "pol_transfer_burnt_contract", is_create: false, to: RECIPIENT, code: &[], input: vec![], gas_limit: 100_000, value: 1_000_000_000, warmup: 24, iters: 80 },
        WorkloadDef { name: "compute_clz_loop_200", is_create: false, to: CONTRACT, code: COMPUTE_CLZ_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "keccak_mapping_slot_64", is_create: false, to: CONTRACT, code: KECCAK_MAPPING_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "amm_constant_product_64", is_create: false, to: CONTRACT, code: AMM_QUOTE_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "p256_verify_eip7951_lisovo", is_create: false, to: P256_ADDR, code: &[], input: p256_vec, gas_limit: 200_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "ahmedabad_28kb_deploy", is_create: true, to: Address::ZERO, code: &[], input: INIT_28K.to_vec(), gas_limit: 8_000_000, value: 0, warmup: 4, iters: 20 },
    ];

    println!("# Cross-EVM Polygon PoS (`137`, Bor `lisovo-pro`) Benchmark: Guillotine vs revm\n");
    println!("Both revm columns use asm-keccak, and their timings include cloning and dropping a CacheDB.\n");
    println!("| Workload | Gas | revm-default (ns) | revm-tuned (ns) | guillotine-portable (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs revm-tuned |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");

    let all = checks
        .iter()
        .map(|(wl, expected)| (wl, Some(*expected)))
        .chain(workloads.iter().map(|wl| (wl, None)));
    for (wl, expected_slot0) in all {
        let revm_def = bench_revm_polygon(wl, false);
        let revm_opt = bench_revm_polygon(wl, true);
        assert_eq!(revm_def.success, 1, "revm-default failed on {}", wl.name);
        assert_eq!(parity_mismatch(&revm_opt, &revm_def), None, "revm-default vs revm-tuned on {}", wl.name);
        if let Some(expected) = expected_slot0 {
            assert_eq!(revm_opt.slot0_lo, expected, "unexpected result on {}", wl.name);
        }

        let mut g_outs = [PolygonBenchOutcome::default(); 4];
        for (pid, out) in g_outs.iter_mut().enumerate() {
            let req = PolygonTxInput {
                profile_id: pid as u8,
                is_create: u8::from(wl.is_create),
                block_number: LISOVO_BLOCK,
                base_fee: BASE_FEE,
                max_fee_per_gas: MAX_FEE,
                max_priority_fee_per_gas: PRIO_FEE,
                gas_limit: wl.gas_limit,
                value_lo: wl.value,
                sender: SENDER.0.0,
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
            assert_eq!(parity_mismatch(&revm_opt, out), None, "guillotine vs revm on {} pid={pid}", wl.name);
        }

        if expected_slot0.is_some() {
            continue;
        }

        let best_g = best_median(&g_outs);
        let speedup = revm_opt.median_ns / best_g;
        println!(
            "| `{}` | {} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | **{:.2}x** |",
            wl.name,
            revm_opt.gas_used,
            revm_def.median_ns,
            revm_opt.median_ns,
            g_outs[0].median_ns,
            g_outs[1].median_ns,
            g_outs[2].median_ns,
            g_outs[3].median_ns,
            speedup,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use revm::primitives::keccak256;

    #[test]
    fn keccak_workload_stores_varied_key_digest() {
        let wl = WorkloadDef { name: "keccak", is_create: false, to: CONTRACT, code: KECCAK_MAPPING_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 0, iters: 1 };
        let mut expected = U256::ZERO;
        for key in 1..=64u8 {
            let mut words = [0u8; 64];
            words[31] = key;
            words[63] = 2;
            expected ^= U256::from_be_bytes(keccak256(words).0);
        }
        let expected = expected.as_limbs()[0];
        assert_ne!(expected, 0);
        for persistent in [false, true] {
            assert_eq!(bench_revm_polygon(&wl, persistent).slot0_lo, expected);
        }
    }

    #[test]
    fn verification_workloads_expose_results() {
        for (wl, expected) in verification_workloads(&hex::decode(P256_VECTOR_HEX).unwrap()) {
            for persistent in [false, true] {
                let out = bench_revm_polygon(&wl, persistent);
                assert_eq!((out.success, out.slot0_lo), (1, expected), "{}", wl.name);
            }
        }
    }

    #[test]
    fn parity_rejects_each_changed_field() {
        let base = PolygonBenchOutcome::default();
        assert_eq!(parity_mismatch(&base, &base), None);
        let changes: [fn(&mut PolygonBenchOutcome); 5] = [
            |o| o.success = 1,
            |o| o.gas_used = 1,
            |o| o.burnt_balance_lo = 1,
            |o| o.coinbase_balance_lo = 1,
            |o| o.slot0_lo = 1,
        ];
        for change in changes {
            let mut changed = base;
            change(&mut changed);
            assert!(parity_mismatch(&base, &changed).is_some());
        }
    }

    #[test]
    fn best_median_includes_portable() {
        let outs = [1.0, 2.0, 3.0, 4.0].map(|median_ns| PolygonBenchOutcome { median_ns, ..Default::default() });
        assert_eq!(best_median(&outs), 1.0);
    }
}
