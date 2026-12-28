//! Head-to-head in-process BNB Smart Chain (`56`, `pasteur`) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive)
//! vs `revm` (2 configs: a fresh EVM per transaction vs one reused EVM instance).
//! Both `revm` configs are compiled with `asm-keccak`, and both clone the seeded `CacheDB`
//! and read back results inside the timed region.
//! The portable profile is parity-checked, but its timing is not shown in the table.
//!
//! BSC rules mirrored in the `revm` setup: Osaka spec, base fee 0 (BEP-226), and the whole
//! fee credited to Parlia's `SystemAddress` (configured as the block beneficiary).
//!
//! Enforces 0-tolerance parity on `success`, `gas_used`, and the low 64 bits of the
//! `SystemAddress` balance, sender balance, and `slot0` across EVERY engine & config.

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
struct BscTxInput {
    profile_id: u8,
    is_create: u8,
    block_number: u64,
    block_timestamp: u64,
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
struct BscBenchOutcome {
    success: u8,
    gas_used: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    system_balance_lo: u64,
    sender_balance_lo: u64,
    slot0_lo: u64,
    median_ns: f64,
}

type BenchFn = unsafe extern "C" fn(*const BscTxInput, *mut BscBenchOutcome) -> i32;

const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const SYSTEM_ADDRESS: Address = address!("0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE");
const BLOCK_NUMBER: u64 = 60_000_000;
const PASTEUR_TIME: u64 = 1_787_625_000;
const BASE_FEE: u64 = 0;
const MAX_FEE: u64 = 3_000_000_000;
const PRIO_FEE: u64 = 1_000_000_000;

const COMPUTE_CLZ_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x1e, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90,
    0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

// Hashes (loop counter, 2) for counters 64..=1 and stores the XOR of the digests in slot 0.
// The preimage must vary: XORing the same digest an even number of times always gives zero.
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

// Copies calldata (the 160-byte P256VERIFY input) to memory, STATICCALLs 0x100 and stores
// the returned word in slot 0. A rejected signature returns no data, so slot 0 stays zero.
const P256_VERIFY_CODE: &[u8] = &[
    0x36, 0x60, 0x00, 0x60, 0x00, 0x37, 0x60, 0x20, 0x60, 0xa0, 0x36, 0x60, 0x00, 0x61, 0x01, 0x00,
    0x5a, 0xfa, 0x50, 0x60, 0xa0, 0x51, 0x60, 0x00, 0x55, 0x00,
];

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
        "zig-out/lib/libguillotine_bsc_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_bsc_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_BSC_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine BSC bridge at {lib_path}; run `zig build bench-chain-bsc-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen failed");
        let sym = CString::new("gbsc_bench_tx").unwrap();
        let ptr = libc::dlsym(handle, sym.as_ptr());
        assert!(!ptr.is_null(), "dlsym gbsc_bench_tx failed");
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

fn bench_revm_bsc(wl: &WorkloadDef, persistent_vm: bool) -> BscBenchOutcome {
    let base_db = build_revm_db(wl, persistent_vm);
    let mut samples = Vec::with_capacity(wl.iters as usize);
    let mut last = BscBenchOutcome::default();

    let mut cfg = CfgEnv::new_with_spec(SpecId::OSAKA);
    cfg.chain_id = 56;

    let block = BlockEnv {
        number: U256::from(BLOCK_NUMBER),
        // BSC credits every transaction fee to SystemAddress, never the header coinbase.
        beneficiary: SYSTEM_ADDRESS,
        timestamp: U256::from(PASTEUR_TIME),
        gas_limit: 55_000_000,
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
            .chain_id(Some(56))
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
        let (res, system_bal, sender_bal, slot0) = if persistent_vm {
            reusable.ctx.journaled_state.database = base_db.clone();
            let res = reusable.transact_commit(tx).unwrap();
            let accounts = &reusable.ctx.journaled_state.database.cache.accounts;
            let system_bal = accounts.get(&SYSTEM_ADDRESS).map(|a| a.info.balance).unwrap_or(U256::ZERO);
            let sender_bal = accounts.get(&SENDER).map(|a| a.info.balance).unwrap_or(U256::ZERO);
            let slot0 = accounts.get(&wl.to).and_then(|a| a.storage.get(&U256::ZERO)).copied().unwrap_or(U256::ZERO);
            (res, system_bal, sender_bal, slot0)
        } else {
            let mut evm = Context::mainnet()
                .with_db(base_db.clone())
                .with_cfg(cfg.clone())
                .with_block(block.clone())
                .build_mainnet();
            let res = evm.transact_commit(tx).unwrap();
            let accounts = &evm.ctx.journaled_state.database.cache.accounts;
            let system_bal = accounts.get(&SYSTEM_ADDRESS).map(|a| a.info.balance).unwrap_or(U256::ZERO);
            let sender_bal = accounts.get(&SENDER).map(|a| a.info.balance).unwrap_or(U256::ZERO);
            let slot0 = accounts.get(&wl.to).and_then(|a| a.storage.get(&U256::ZERO)).copied().unwrap_or(U256::ZERO);
            (res, system_bal, sender_bal, slot0)
        };
        let dt = t0.elapsed().as_nanos() as u64;
        let success = matches!(res, ExecutionResult::Success { .. });
        let gas_used = res.tx_gas_used();
        let base_paid_u64 = gas_used.saturating_mul(BASE_FEE);
        let prio_paid_u64 = gas_used.saturating_mul(PRIO_FEE);
        last = BscBenchOutcome {
            success: u8::from(success),
            gas_used,
            base_fee_paid_lo: base_paid_u64,
            priority_fee_paid_lo: prio_paid_u64,
            system_balance_lo: system_bal.as_limbs()[0],
            sender_balance_lo: sender_bal.as_limbs()[0],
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

/// Compares every parity-gated field, so all engines and configs share one definition.
fn check_parity(expected: &BscBenchOutcome, actual: &BscBenchOutcome) -> Result<(), String> {
    let fields = [
        ("success", u64::from(expected.success), u64::from(actual.success)),
        ("gas_used", expected.gas_used, actual.gas_used),
        ("system_balance_lo", expected.system_balance_lo, actual.system_balance_lo),
        ("sender_balance_lo", expected.sender_balance_lo, actual.sender_balance_lo),
        ("slot0_lo", expected.slot0_lo, actual.slot0_lo),
    ];
    for (field, want, got) in fields {
        if want != got {
            return Err(format!("{field} mismatch: expected {want}, got {got}"));
        }
    }
    Ok(())
}

fn workloads() -> [WorkloadDef; 5] {
    let p256_vec = hex::decode(P256_VECTOR_HEX).unwrap();
    [
        WorkloadDef { name: "bnb_transfer_system_address", is_create: false, to: RECIPIENT, code: &[], input: vec![], gas_limit: 100_000, value: 1_000_000_000, warmup: 24, iters: 80 },
        WorkloadDef { name: "compute_clz_loop_200", is_create: false, to: CONTRACT, code: COMPUTE_CLZ_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "keccak_mapping_slot_64", is_create: false, to: CONTRACT, code: KECCAK_MAPPING_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "amm_constant_product_64", is_create: false, to: CONTRACT, code: AMM_QUOTE_CODE, input: vec![], gas_limit: 1_000_000, value: 0, warmup: 24, iters: 80 },
        WorkloadDef { name: "p256_verify_eip7951_mendel", is_create: false, to: CONTRACT, code: P256_VERIFY_CODE, input: p256_vec, gas_limit: 200_000, value: 0, warmup: 24, iters: 80 },
    ]
}

fn main() {
    let bridge = load_bridge();
    let workloads = workloads();

    println!("# Cross-EVM BNB Smart Chain (`56`, `pasteur`) Benchmark: Guillotine vs revm\n");
    println!("Both revm columns use asm-keccak: revm-default builds a fresh EVM per transaction, revm-tuned reuses one. The portable Guillotine profile is parity-checked but its timing is not shown.\n");
    println!("| Workload | Gas | revm-default (ns) | revm-tuned (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs revm-tuned |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");

    for wl in &workloads {
        let revm_def = bench_revm_bsc(wl, false);
        let revm_opt = bench_revm_bsc(wl, true);
        assert_eq!(revm_def.success, 1, "revm-default failed on {}", wl.name);
        check_parity(&revm_opt, &revm_def).unwrap_or_else(|e| panic!("revm-default on {}: {e}", wl.name));

        let mut g_outs = [BscBenchOutcome::default(); 4];
        for (pid, out) in g_outs.iter_mut().enumerate() {
            let req = BscTxInput {
                profile_id: pid as u8,
                is_create: u8::from(wl.is_create),
                block_number: BLOCK_NUMBER,
                block_timestamp: PASTEUR_TIME,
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
            check_parity(&revm_opt, out).unwrap_or_else(|e| panic!("guillotine on {} pid={pid}: {e}", wl.name));
        }

        let best_g = g_outs[1].median_ns.min(g_outs[2].median_ns).min(g_outs[3].median_ns);
        let speedup = revm_opt.median_ns / best_g;
        println!(
            "| `{}` | {} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | **{:.2}x** |",
            wl.name,
            revm_opt.gas_used,
            revm_def.median_ns,
            revm_opt.median_ns,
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

    fn single_run(name: &str) -> WorkloadDef {
        let mut wl = workloads().into_iter().find(|wl| wl.name == name).unwrap();
        wl.warmup = 0;
        wl.iters = 1;
        wl
    }

    fn assert_revm_slot0(wl: &WorkloadDef, expected: u64) {
        for persistent_vm in [false, true] {
            let out = bench_revm_bsc(wl, persistent_vm);
            assert_eq!(out.success, 1, "{} persistent_vm={persistent_vm}", wl.name);
            assert_eq!(out.slot0_lo, expected, "{} persistent_vm={persistent_vm}", wl.name);
        }
    }

    #[test]
    fn keccak_workload_stores_xor_of_distinct_digests() {
        let expected = (1u64..=64).fold(U256::ZERO, |acc, i| {
            let mut preimage = [0u8; 64];
            preimage[24..32].copy_from_slice(&i.to_be_bytes());
            preimage[63] = 2;
            acc ^ U256::from_be_bytes(keccak256(preimage).0)
        });
        let expected_lo = expected.as_limbs()[0];
        assert_ne!(expected_lo, 0);
        assert_revm_slot0(&single_run("keccak_mapping_slot_64"), expected_lo);
    }

    #[test]
    fn p256_workload_records_verification_result() {
        let mut wl = single_run("p256_verify_eip7951_mendel");
        assert_revm_slot0(&wl, 1);
        wl.input[0] ^= 1;
        assert_revm_slot0(&wl, 0);
    }

    #[test]
    fn parity_check_rejects_each_mutated_field() {
        let expected = BscBenchOutcome { success: 1, gas_used: 21_000, ..Default::default() };
        assert_eq!(check_parity(&expected, &expected), Ok(()));
        type Mutation = fn(&mut BscBenchOutcome);
        let mutations: [(&str, Mutation); 5] = [
            ("success", |o| o.success ^= 1),
            ("gas_used", |o| o.gas_used ^= 1),
            ("system_balance_lo", |o| o.system_balance_lo ^= 1),
            ("sender_balance_lo", |o| o.sender_balance_lo ^= 1),
            ("slot0_lo", |o| o.slot0_lo ^= 1),
        ];
        for (field, mutate) in mutations {
            let mut actual = expected;
            mutate(&mut actual);
            let err = check_parity(&expected, &actual).unwrap_err();
            assert!(err.starts_with(field), "{err}");
        }
    }
}
