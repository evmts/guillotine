//! Head-to-head in-process Monad (`143`, `MONAD_EIGHT`) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive; portable is
//! parity-checked but not listed in the timing table)
//! vs `revm` (2 Monad-tuned configs: default fresh-EVM vs persistent pre-analyzed CacheDB).
//! `asm-keccak` is a compile-time feature, so it is enabled for both `revm` configs.
//!
//! `revm` samples include the per-iteration `CacheDB` reset (and, for the default config, EVM
//! construction). Copying accounts out for the parity check is not timed.
//!
//! `revm` runs Prague with Monad's rules applied through its own configuration:
//! cold account access 10_100 and cold storage access 8_100 (`GasParams`), 128 KiB
//! code and 256 KiB initcode limits. Monad charges the gas limit, so the comparator
//! settles revm's result the Monad way (no refund of unused gas) before comparing.
//!
//! Enforces 0-tolerance wei-for-wei parity on `success`, `gas_used`, sender balance,
//! beneficiary balance, burned base fee, `slot0` and deployed code length across
//! EVERY engine & config.

use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    context_interface::{
        cfg::gas_params::{GasId, GasParams},
        result::ExecutionResult,
    },
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::{Address, B256, Bytes, TxKind, U256, address, hardfork::SpecId},
    state::AccountInfo,
};
use std::{env, ffi::CString, path::Path, time::Instant};

#[repr(C)]
struct MonadTxInput {
    profile_id: u8,
    is_create: u8,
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
struct MonadBenchOutcome {
    success: u8,
    gas_used: u64,
    gas_billed: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    sender_balance_lo: u64,
    sender_balance_hi: u64,
    coinbase_balance_lo: u64,
    slot0_lo: u64,
    deployed_code_len: u64,
    median_ns: f64,
}

type BenchFn = unsafe extern "C" fn(*const MonadTxInput, *mut MonadBenchOutcome) -> i32;

const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const COINBASE: Address = address!("0x000000000000000000000000000000000000c01b");
const GWEI: u64 = 1_000_000_000;
const BASE_FEE: u64 = 100 * GWEI;
const MAX_FEE: u64 = 102 * GWEI;
const PRIO_FEE: u64 = 2 * GWEI;
const INITIAL_BALANCE: u128 = 1_000_000_000_000_000_000_000;

/// Monad pricing version 1 (`MonadTraits::cold_account_cost`, `cold_storage_cost`).
const MONAD_COLD_ACCOUNT_ADDITIONAL: u64 = 10_000;
const MONAD_COLD_STORAGE_ADDITIONAL: u64 = 8_000;
const MONAD_COLD_STORAGE: u64 = 8_100;
const MONAD_MAX_CODE_SIZE: usize = 131_072;
const MONAD_MAX_INITCODE_SIZE: usize = 262_144;

const COMPUTE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x19, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90,
    0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

/// XOR of keccak256(counter . 2) for counter = 64..=1, stored in slot 0.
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

/// 32 cold SLOADs + SSTORE(0, 1).
const COLD_SWEEP_CODE: &[u8] = &[
    0x60, 0x20, 0x5b, 0x80, 0x54, 0x50, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x02, 0x57, 0x50, 0x60,
    0x01, 0x60, 0x00, 0x55, 0x00,
];

/// Deploys a 96 KiB (98,304-byte) contract.
const INIT_96K: &[u8] = &[0x62, 0x01, 0x80, 0x00, 0x60, 0x00, 0xf3];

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
        "zig-out/lib/libguillotine_monad_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_monad_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_MONAD_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine Monad bridge at {lib_path}; run `zig build bench-chain-monad-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen failed");
        let sym = CString::new("gmonad_bench_tx").unwrap();
        let ptr = libc::dlsym(handle, sym.as_ptr());
        assert!(!ptr.is_null(), "dlsym gmonad_bench_tx failed");
        std::mem::transmute::<*mut libc::c_void, BenchFn>(ptr)
    }
}

fn build_revm_db(wl: &WorkloadDef, preanalyze: bool) -> CacheDB<EmptyDB> {
    let mut db = CacheDB::new(EmptyDB::default());
    db.insert_account_info(
        SENDER,
        AccountInfo {
            balance: U256::from(INITIAL_BALANCE),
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

/// Prague with Monad MONAD_EIGHT gas and size rules.
fn monad_cfg() -> CfgEnv {
    let mut gas_params = GasParams::new_spec(SpecId::PRAGUE);
    gas_params.override_gas([
        (GasId::cold_account_additional_cost(), MONAD_COLD_ACCOUNT_ADDITIONAL),
        (GasId::cold_storage_additional_cost(), MONAD_COLD_STORAGE_ADDITIONAL),
        (GasId::cold_storage_cost(), MONAD_COLD_STORAGE),
    ]);
    let mut cfg = CfgEnv::new_with_spec_and_gas_params(SpecId::PRAGUE, gas_params);
    cfg.chain_id = 143;
    cfg.limit_contract_code_size = Some(MONAD_MAX_CODE_SIZE);
    cfg.limit_contract_initcode_size = Some(MONAD_MAX_INITCODE_SIZE);
    cfg
}

/// Runs `run` under the timer, then `snapshot` on its output with the timer stopped.
fn timed<T, S>(run: impl FnOnce() -> T, snapshot: impl FnOnce(T) -> S) -> (u64, S) {
    let t0 = Instant::now();
    let out = run();
    let ns = t0.elapsed().as_nanos() as u64;
    (ns, snapshot(out))
}

/// Compares every semantic field (everything except `median_ns`).
fn check_parity(got: &MonadBenchOutcome, want: &MonadBenchOutcome) -> Result<(), String> {
    let fields = [
        ("success", u64::from(got.success), u64::from(want.success)),
        ("gas_used", got.gas_used, want.gas_used),
        ("gas_billed", got.gas_billed, want.gas_billed),
        ("base_fee_paid_lo", got.base_fee_paid_lo, want.base_fee_paid_lo),
        ("priority_fee_paid_lo", got.priority_fee_paid_lo, want.priority_fee_paid_lo),
        ("sender_balance_lo", got.sender_balance_lo, want.sender_balance_lo),
        ("sender_balance_hi", got.sender_balance_hi, want.sender_balance_hi),
        ("coinbase_balance_lo", got.coinbase_balance_lo, want.coinbase_balance_lo),
        ("slot0_lo", got.slot0_lo, want.slot0_lo),
        ("deployed_code_len", got.deployed_code_len, want.deployed_code_len),
    ];
    for (name, g, w) in fields {
        if g != w {
            return Err(format!("{name} mismatch: got {g}, want {w}"));
        }
    }
    Ok(())
}

fn bench_revm_monad(wl: &WorkloadDef, persistent_vm: bool) -> MonadBenchOutcome {
    let base_db = build_revm_db(wl, persistent_vm);
    let mut samples = Vec::with_capacity(wl.iters as usize);
    let mut last = MonadBenchOutcome::default();
    let cfg = monad_cfg();

    let block = BlockEnv {
        number: U256::from(40_000_000u64),
        beneficiary: COINBASE,
        timestamp: U256::from(1_763_649_000u64),
        gas_limit: 200_000_000,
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
            .chain_id(Some(143))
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
        let (dt, (res, accounts)) = if persistent_vm {
            let evm = &mut reusable;
            timed(
                || {
                    evm.ctx.journaled_state.database = base_db.clone();
                    let res = evm.transact_commit(tx).unwrap();
                    (res, evm)
                },
                |(res, evm)| (res, evm.ctx.journaled_state.database.cache.accounts.clone()),
            )
        } else {
            timed(
                || {
                    let mut evm = Context::mainnet()
                        .with_db(base_db.clone())
                        .with_cfg(cfg.clone())
                        .with_block(block.clone())
                        .build_mainnet();
                    let res = evm.transact_commit(tx).unwrap();
                    (res, evm)
                },
                |(res, evm)| (res, evm.ctx.journaled_state.database.cache.accounts.clone()),
            )
        };
        let success = matches!(res, ExecutionResult::Success { .. });
        let gas_used = res.tx_gas_used();

        // Monad settlement: the sender pays for the gas limit, with no refund.
        let unused = U256::from(wl.gas_limit - gas_used);
        let revm_sender = accounts.get(&SENDER).map(|a| a.info.balance).unwrap_or(U256::ZERO);
        let monad_sender = revm_sender - unused * U256::from(MAX_FEE);
        let revm_coinbase = accounts.get(&COINBASE).map(|a| a.info.balance).unwrap_or(U256::ZERO);
        assert_eq!(revm_coinbase, U256::from(gas_used) * U256::from(PRIO_FEE), "revm tip on {}", wl.name);
        let monad_coinbase = revm_coinbase + unused * U256::from(PRIO_FEE);
        let slot0 = accounts.get(&wl.to).and_then(|a| a.storage.get(&U256::ZERO)).copied().unwrap_or(U256::ZERO);
        let deployed_code_len = match &res {
            ExecutionResult::Success { output, .. } => output
                .address()
                .and_then(|addr| accounts.get(addr))
                .and_then(|a| a.info.code.as_ref())
                .map(|c| c.original_byte_slice().len() as u64)
                .unwrap_or(0),
            _ => 0,
        };
        let sender_limbs = monad_sender.as_limbs();
        last = MonadBenchOutcome {
            success: u8::from(success),
            gas_used,
            gas_billed: wl.gas_limit,
            base_fee_paid_lo: wl.gas_limit * BASE_FEE,
            priority_fee_paid_lo: wl.gas_limit * PRIO_FEE,
            sender_balance_lo: sender_limbs[0],
            sender_balance_hi: sender_limbs[1],
            coinbase_balance_lo: monad_coinbase.to::<u64>(),
            slot0_lo: slot0.as_limbs()[0],
            deployed_code_len,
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
        WorkloadDef { name: "mon_transfer_gas_limit_charged", is_create: false, to: RECIPIENT, code: &[], input: vec![], gas_limit: 100_000, value: 1_000_000_000, warmup: 24, iters: 80 },
        WorkloadDef { name: "compute_loop_200", is_create: false, to: CONTRACT, code: COMPUTE_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "keccak_mapping_slot_64", is_create: false, to: CONTRACT, code: KECCAK_MAPPING_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "amm_constant_product_64", is_create: false, to: CONTRACT, code: AMM_QUOTE_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "cold_sload_8100_sweep_32", is_create: false, to: CONTRACT, code: COLD_SWEEP_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "deploy_96kib_contract", is_create: true, to: Address::ZERO, code: &[], input: INIT_96K.to_vec(), gas_limit: 25_000_000, value: 0, warmup: 4, iters: 20 },
    ];

    println!("# Cross-EVM Monad (`143`, `MONAD_EIGHT`) Benchmark: Guillotine vs revm\n");
    println!("| Workload | Gas used | Gas billed | revm-default (ns) | revm-tuned (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs revm-tuned |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");

    for wl in &workloads {
        let revm_def = bench_revm_monad(wl, false);
        let revm_opt = bench_revm_monad(wl, true);
        assert_eq!(revm_def.success, 1, "revm-default failed on {}", wl.name);
        if let Err(e) = check_parity(&revm_def, &revm_opt) {
            panic!("revm-default vs revm-tuned on {}: {e}", wl.name);
        }
        if wl.is_create {
            assert_eq!(revm_opt.deployed_code_len, 98_304, "revm did not deploy 96 KiB on {}", wl.name);
        }

        let mut g_outs = [MonadBenchOutcome::default(); 4];
        for (pid, out) in g_outs.iter_mut().enumerate() {
            let req = MonadTxInput {
                profile_id: pid as u8,
                is_create: u8::from(wl.is_create),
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
            if let Err(e) = check_parity(out, &revm_opt) {
                panic!("guillotine pid={pid} vs revm-tuned on {}: {e}", wl.name);
            }
        }

        let best_g = g_outs[1].median_ns.min(g_outs[2].median_ns).min(g_outs[3].median_ns);
        let speedup = revm_opt.median_ns / best_g;
        println!(
            "| `{}` | {} | {} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | **{:.2}x** |",
            wl.name,
            revm_opt.gas_used,
            wl.gas_limit,
            revm_def.median_ns,
            revm_opt.median_ns,
            g_outs[1].median_ns,
            g_outs[2].median_ns,
            g_outs[3].median_ns,
            speedup,
        );
    }
    println!("\n0-tolerance parity: every Guillotine profile matched revm on success, gas used, sender balance, beneficiary balance, burned base fee, slot0 and deployed code length.");
}

#[cfg(test)]
mod tests {
    use super::*;
    use revm::primitives::keccak256;
    use std::{thread::sleep, time::Duration};

    #[test]
    fn keccak_workload_result_depends_on_every_digest() {
        let mut expected = U256::ZERO;
        for counter in 1..=64u8 {
            let mut preimage = [0u8; 64];
            preimage[31] = counter;
            preimage[63] = 2;
            expected ^= U256::from_be_bytes(keccak256(preimage).0);
        }
        let expected = expected.as_limbs()[0];
        assert_ne!(expected, 0);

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
            let out = bench_revm_monad(&wl, persistent_vm);
            assert_eq!(out.success, 1);
            assert_eq!(out.slot0_lo, expected);
        }
    }

    #[test]
    fn snapshot_is_not_timed() {
        let delay = Duration::from_millis(250);
        let (ns, out) = timed(
            || 7,
            |v| {
                sleep(delay);
                v + 1
            },
        );
        assert_eq!(out, 8);
        assert!(u128::from(ns) < delay.as_nanos(), "snapshot was timed: {ns} ns");
    }

    #[test]
    fn parity_rejects_each_semantic_field() {
        let want = MonadBenchOutcome::default();
        let timing_only = MonadBenchOutcome { median_ns: 1.0, ..want };
        assert!(check_parity(&timing_only, &want).is_ok());

        type Mutation = fn(&mut MonadBenchOutcome);
        let mutations: [(&str, Mutation); 10] = [
            ("success", |o| o.success ^= 1),
            ("gas_used", |o| o.gas_used ^= 1),
            ("gas_billed", |o| o.gas_billed ^= 1),
            ("base_fee_paid_lo", |o| o.base_fee_paid_lo ^= 1),
            ("priority_fee_paid_lo", |o| o.priority_fee_paid_lo ^= 1),
            ("sender_balance_lo", |o| o.sender_balance_lo ^= 1),
            ("sender_balance_hi", |o| o.sender_balance_hi ^= 1),
            ("coinbase_balance_lo", |o| o.coinbase_balance_lo ^= 1),
            ("slot0_lo", |o| o.slot0_lo ^= 1),
            ("deployed_code_len", |o| o.deployed_code_len ^= 1),
        ];
        for (field, mutate) in mutations {
            let mut got = want;
            mutate(&mut got);
            let err = check_parity(&got, &want).unwrap_err();
            assert!(err.starts_with(&format!("{field} mismatch")), "{field}: {err}");
        }
    }
}
