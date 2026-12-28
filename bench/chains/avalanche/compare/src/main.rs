//! Head-to-head in-process Avalanche C-Chain (`43114`, Granite) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive)
//! vs `revm` (2 configs: default fresh EVM per sample vs tuned EVM reused across samples).
//! Both revm configs clone their `CacheDB` inside the timed region, and both are
//! built with `asm-keccak`.
//!
//! Enforces 0-tolerance wei-for-wei parity on `success`, `gas_used`,
//! `burnt_contract` balance, `coinbase` balance, and `slot0` across EVERY engine & config.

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
struct AvalancheTxInput {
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
struct AvalancheBenchOutcome {
    success: u8,
    gas_used: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    burnt_balance_lo: u64,
    coinbase_balance_lo: u64,
    slot0: [u64; 4],
    median_ns: f64,
}

type BenchFn = unsafe extern "C" fn(*const AvalancheTxInput, *mut AvalancheBenchOutcome) -> i32;

const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const BLACKHOLE: Address = address!("0x0100000000000000000000000000000000000000");
const GRANITE_BLOCK: u64 = 70_000_000;
const BASE_FEE: u64 = 25_000_000_000;
const MAX_FEE: u64 = 30_000_000_000;
const PRIO_FEE: u64 = 2_000_000_000;

const COMPUTE_SQUARE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x80, 0x02, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90,
    0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

// Stores the XOR of keccak256(pad32(i) || pad32(2)) for i in 1..=64 in slot 0.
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

const INIT_24K: &[u8] = &[0x61, 0x60, 0x00, 0x60, 0x00, 0xf3];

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
        "zig-out/lib/libguillotine_avalanche_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_avalanche_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_AVALANCHE_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine Avalanche bridge at {lib_path}; run `zig build bench-chain-avalanche-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen failed");
        let sym = CString::new("gava_bench_tx").unwrap();
        let ptr = libc::dlsym(handle, sym.as_ptr());
        assert!(!ptr.is_null(), "dlsym gava_bench_tx failed");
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

fn bench_revm_avalanche(wl: &WorkloadDef, persistent_vm: bool) -> AvalancheBenchOutcome {
    let base_db = build_revm_db(wl, persistent_vm);
    let mut samples = Vec::with_capacity(wl.iters as usize);
    let mut last = AvalancheBenchOutcome::default();

    let mut cfg = CfgEnv::new_with_spec(SpecId::CANCUN);
    cfg.chain_id = 43114;
    cfg.limit_contract_code_size = Some(24_576);
    cfg.limit_contract_initcode_size = Some(49_152);

    let block = BlockEnv {
        number: U256::from(GRANITE_BLOCK),
        beneficiary: BLACKHOLE,
        timestamp: U256::from(1_765_000_000u64),
        gas_limit: 15_000_000,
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
            .chain_id(Some(43114))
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
            // Coreth blackhole credit (base_fee * gas_used)
            let base_paid = U256::from(gas_used) * U256::from(BASE_FEE);
            let burnt_info = reusable.ctx.journaled_state.database.cache.accounts.entry(BLACKHOLE).or_default();
            burnt_info.info.balance += base_paid;
            let burnt_bal = burnt_info.info.balance;
            let cb_bal = reusable.ctx.journaled_state.database.cache.accounts.get(&BLACKHOLE).map(|a| a.info.balance).unwrap_or(U256::ZERO);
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
            let burnt_info = evm.ctx.journaled_state.database.cache.accounts.entry(BLACKHOLE).or_default();
            burnt_info.info.balance += base_paid;
            let burnt_bal = burnt_info.info.balance;
            let cb_bal = evm.ctx.journaled_state.database.cache.accounts.get(&BLACKHOLE).map(|a| a.info.balance).unwrap_or(U256::ZERO);
            let slot0 = evm.ctx.journaled_state.database.cache.accounts.get(&wl.to).and_then(|a| a.storage.get(&U256::ZERO)).copied().unwrap_or(U256::ZERO);
            (res, burnt_bal, cb_bal, slot0)
        };
        let dt = t0.elapsed().as_nanos() as u64;
        let success = matches!(res, ExecutionResult::Success { .. });
        let gas_used = res.tx_gas_used();
        let base_paid_u64 = gas_used.saturating_mul(BASE_FEE);
        let prio_paid_u64 = gas_used.saturating_mul(PRIO_FEE);
        last = AvalancheBenchOutcome {
            success: u8::from(success),
            gas_used,
            base_fee_paid_lo: base_paid_u64,
            priority_fee_paid_lo: prio_paid_u64,
            burnt_balance_lo: burnt_bal.to::<u64>(),
            coinbase_balance_lo: cb_bal.to::<u64>(),
            slot0: *slot0.as_limbs(),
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

fn main() {
    let bridge = load_bridge();
    let workloads = [
        WorkloadDef { name: "avax_transfer_blackhole", is_create: false, to: RECIPIENT, code: &[], input: vec![], gas_limit: 100_000, value: 1_000_000_000, warmup: 24, iters: 80 },
        WorkloadDef { name: "compute_square_loop_200", is_create: false, to: CONTRACT, code: COMPUTE_SQUARE_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "keccak_mapping_slot_64", is_create: false, to: CONTRACT, code: KECCAK_MAPPING_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "amm_constant_product_64", is_create: false, to: CONTRACT, code: AMM_QUOTE_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "granite_24k_deploy", is_create: true, to: Address::ZERO, code: &[], input: INIT_24K.to_vec(), gas_limit: 8_000_000, value: 0, warmup: 4, iters: 20 },
    ];

    println!("# Cross-EVM Avalanche C-Chain (`43114`, Granite) Benchmark: Guillotine vs revm\n");
    println!("| Workload | Gas | revm-default (ns) | revm-tuned (ns) | guillotine-portable (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs revm-tuned |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");

    for wl in &workloads {
        let revm_def = bench_revm_avalanche(wl, false);
        let revm_opt = bench_revm_avalanche(wl, true);
        assert_eq!(revm_def.success, 1, "revm-default failed on {}", wl.name);
        assert_eq!(revm_def.gas_used, revm_opt.gas_used, "revm gas mismatch on {}", wl.name);

        assert_eq!(revm_opt.success, 1);
        assert_eq!(revm_def.slot0, revm_opt.slot0);
        assert_eq!(revm_def.burnt_balance_lo, revm_opt.burnt_balance_lo);
        assert_eq!(revm_opt.burnt_balance_lo, revm_opt.gas_used * (BASE_FEE+PRIO_FEE));
        let mut g_outs = [AvalancheBenchOutcome::default(); 4];
        for (pid, out) in g_outs.iter_mut().enumerate() {
            let req = AvalancheTxInput {
                profile_id: pid as u8,
                is_create: u8::from(wl.is_create),
                block_number: GRANITE_BLOCK,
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
            assert_eq!(out.base_fee_paid_lo, revm_opt.base_fee_paid_lo);
            assert_eq!(out.priority_fee_paid_lo, revm_opt.priority_fee_paid_lo);
            assert_eq!(out.success, revm_opt.success, "success mismatch on {}", wl.name);
            assert_eq!(out.gas_used, revm_opt.gas_used, "gas mismatch on {}: g={} r={}", wl.name, out.gas_used, revm_opt.gas_used);
            assert_eq!(out.burnt_balance_lo, revm_opt.burnt_balance_lo, "blackhole balance mismatch on {}", wl.name);
            assert_eq!(out.coinbase_balance_lo, revm_opt.coinbase_balance_lo, "coinbase balance mismatch on {}", wl.name);
            assert_eq!(out.slot0, revm_opt.slot0, "slot0 mismatch on {}", wl.name);
        }

        let best_g = g_outs[0].median_ns.min(g_outs[1].median_ns).min(g_outs[2].median_ns).min(g_outs[3].median_ns);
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
    fn keccak_workload_stores_xor_of_64_distinct_digests() {
        let expected = (1u64..=64).fold(U256::ZERO, |acc, key| {
            let mut preimage = [0u8; 64];
            preimage[24..32].copy_from_slice(&key.to_be_bytes());
            preimage[63] = 2;
            acc ^ U256::from_be_bytes(keccak256(preimage).0)
        });
        assert_ne!(expected, U256::ZERO);

        let wl = WorkloadDef {
            name: "keccak_mapping_slot_64",
            is_create: false,
            to: CONTRACT,
            code: KECCAK_MAPPING_CODE,
            input: vec![],
            gas_limit: 1_000_000,
            value: 0,
            warmup: 0,
            iters: 1,
        };
        for persistent_vm in [false, true] {
            let out = bench_revm_avalanche(&wl, persistent_vm);
            assert_eq!(out.success, 1);
            assert_eq!(out.slot0, *expected.as_limbs(), "persistent_vm={persistent_vm}");
        }
    }
}
