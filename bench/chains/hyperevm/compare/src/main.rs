//! Head-to-head in-process HyperEVM (`999`, HL spec `v2-mrb`) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive)
//! vs `revm` (2 HyperEVM-tuned configs: fresh EVM + raw bytecode vs persistent EVM +
//! pre-analyzed bytecode + asm-keccak).
//!
//! `revm` runs the HyperEVM rule set natively: Cancun, zero-address beneficiary (burned
//! priority fees), MRB precompile multipliers with Osaka ModExp, and HyperCore read
//! precompiles at `1000 + 33 * (input_len + output_len)` gas over the same fixture.
//!
//! Enforces 0-tolerance parity on `success`, `gas_used`, zero-address balance, sender balance,
//! `slot0`, output length and output hash across EVERY engine and config.

use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    context_interface::result::{ExecutionResult, Output},
    database::CacheDB,
    database_interface::EmptyDB,
    handler::EthPrecompiles,
    precompile::{
        Precompile, PrecompileHalt, PrecompileId, PrecompileOutput, PrecompileResult, Precompiles, blake2, bn254,
        kzg_point_evaluation, modexp, secp256k1, u64_to_address,
    },
    primitives::{Address, B256, Bytes, TxKind, U256, address, hardfork::SpecId},
    state::AccountInfo,
};
use std::{env, ffi::CString, path::Path, time::Instant};

#[repr(C)]
struct HyperEvmTxInput {
    profile_id: u8,
    is_create: u8,
    big_block: u8,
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
struct HyperEvmBenchOutcome {
    success: u8,
    gas_used: u64,
    base_fee_paid_lo: u64,
    priority_fee_paid_lo: u64,
    zero_balance_lo: u64,
    sender_balance_lo: u64,
    slot0_lo: u64,
    output_len: u64,
    output_hash: u64,
    median_ns: f64,
}

type BenchFn = unsafe extern "C" fn(*const HyperEvmTxInput, *mut HyperEvmBenchOutcome) -> i32;

const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const CORE_WRITER: Address = address!("0x3333333333333333333333333333333333333333");
const HYPE_SYSTEM: Address = address!("0x2222222222222222222222222222222222222222");
const ECRECOVER: Address = address!("0x0000000000000000000000000000000000000001");
const PERP_ASSET_INFO: Address = address!("0x000000000000000000000000000000000000080a");
/// First block of HL spec V2 (MRB) on mainnet.
const MRB_BLOCK: u64 = 50_988_232;
const BASE_FEE: u64 = 250_000_000;
const MAX_FEE: u64 = 1_000_000_000;
const PRIO_FEE: u64 = 50_000_000;
const SMALL_BLOCK_GAS_LIMIT: u64 = 3_000_000;
const BIG_BLOCK_GAS_LIMIT: u64 = 30_000_000;

const CORE_WRITER_CODE_HEX: &str = concat!(
    "608060405234801561000f575f5ffd5b5060043610610029575f3560e01c806317938e131461002d575b5f5ffd5b6100",
    "4760048036038101906100429190610123565b610049565b005b5f5f90505b6101908110156100655780806001019150",
    "5061004e565b503373ffffffffffffffffffffffffffffffffffffffff167f8c7f585fb295f7eb1e6aeb8fba61b23a4f",
    "e60beda405f0045073b185c74412e383836040516100ae9291906101c8565b60405180910390a25050565b5f5ffd5b5f",
    "5ffd5b5f5ffd5b5f5ffd5b5f5ffd5b5f5f83601f8401126100e3576100e26100c2565b5b8235905067ffffffffffffff",
    "ff811115610100576100ff6100c6565b5b60208301915083600182028301111561011c5761011b6100ca565b5b925092",
    "9050565b5f5f60208385031215610139576101386100ba565b5b5f83013567ffffffffffffffff811115610156576101",
    "556100be565b5b610162858286016100ce565b92509250509250929050565b5f82825260208201905092915050565b82",
    "8183375f83830152505050565b5f601f19601f8301169050919050565b5f6101a7838561016e565b93506101b4838584",
    "61017e565b6101bd8361018c565b840190509392505050565b5f6020820190508181035f8301526101e181848661019c",
    "565b9050939250505056fea2646970667358221220f01517e1fbaff8af4bd72cb063cccecbacbb00b07354eea7dd5226",
    "5d355474fb64736f6c634300081c0033",
);

const HYPE_SYSTEM_CODE_HEX: &str = concat!(
    "608060405236603f5760405134815233907f88a5966d370b9919b20f3e2c13ff65706f196a4e32cc2c12bf57088f8852",
    "58749060200160405180910390a2005b600080fdfea2646970667358221220ca425db50898ac19f9e4676e86e8ebed98",
    "53baa048942f6306fe8a86b8d4abb964736f6c63430008090033",
);

const COMPUTE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x80, 0x02, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80,
    0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

const KECCAK_MAPPING_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0x00,
    0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

const AMM_QUOTE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61, 0x03, 0xe8, 0x61,
    0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01, 0x90, 0x04, 0x91, 0x50, 0x50, 0x90,
    0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

const READ_ORACLE_LOOP_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x10, 0x5b, 0x60, 0x00, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0x60, 0x20, 0x60, 0x00, 0x61,
    0x08, 0x07, 0x5a, 0xfa, 0x50, 0x60, 0x00, 0x51, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57,
    0x50, 0x60, 0x00, 0x55, 0x00,
];

const INIT_24K: &[u8] = &[0x61, 0x60, 0x00, 0x60, 0x00, 0xf3];

const ECRECOVER_HEX: &str = concat!(
    "456e9aea5e197a1f1af7a3e85a3212fa4049a3ba34c2289b4c860fc0b0c64ef3",
    "000000000000000000000000000000000000000000000000000000000000001c",
    "9242685bf161793cc25603c231bc2f568eb630ea16aa137d2664ac8038825608",
    "4f8ae3bd7535248d0bd448298cc2e2071e56992d0774dc340c368ae950852ada",
);

// HyperCore fixture shared with `guillotine_hyperevm_bridge.zig`.
const L1_BLOCK_NUMBER: u64 = 1_247_320_174;
const BTC_MARK_PX: u64 = 440_944;
const BTC_ORACLE_PX: u64 = 440_900;

fn halt(reservoir: u64) -> PrecompileResult {
    Ok(PrecompileOutput::halt(PrecompileHalt::OutOfGas, reservoir))
}

/// MRB resource accounting (nanoreth `run_mrb_precompile`): divide the gas limit, run, multiply.
fn mrb(base: &Precompile, input: &[u8], gas_limit: u64, reservoir: u64, multiplier: u64) -> PrecompileResult {
    let mut output = base.execute(input, gas_limit / multiplier, reservoir)?;
    if !output.status.is_halt() {
        let Some(gas_used) = output.gas_used.checked_mul(multiplier) else {
            return halt(output.reservoir);
        };
        output.gas_used = gas_used;
    }
    Ok(output)
}

fn hl_ecrecover(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    mrb(&secp256k1::ECRECOVER, input, gas, reservoir, 5)
}
fn hl_modexp(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    mrb(&modexp::OSAKA, input, gas, reservoir, 10)
}
fn hl_bn_add(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    mrb(&bn254::add::ISTANBUL, input, gas, reservoir, 10)
}
fn hl_bn_mul(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    mrb(&bn254::mul::ISTANBUL, input, gas, reservoir, 10)
}
fn hl_bn_pair(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    mrb(&bn254::pair::ISTANBUL, input, gas, reservoir, 10)
}
fn hl_blake2f(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    mrb(&blake2::FUN, input, gas, reservoir, 10)
}
fn hl_kzg(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    mrb(&kzg_point_evaluation::POINT_EVALUATION, input, gas, reservoir, 40)
}

/// Read precompile success: `1000 + 33 * (input_len + output_len)` gas (HL spec V2).
fn read_ok(input: &[u8], gas_limit: u64, reservoir: u64, words: &[U256], tail: &[u8]) -> PrecompileResult {
    let mut out = Vec::with_capacity(words.len() * 32 + tail.len());
    for word in words {
        out.extend_from_slice(&word.to_be_bytes::<32>());
    }
    out.extend_from_slice(tail);
    let gas_used = 1_000 + 33 * (input.len() as u64 + out.len() as u64);
    if gas_used > gas_limit {
        return halt(reservoir);
    }
    Ok(PrecompileOutput::new(gas_used, Bytes::from(out), reservoir))
}

/// Strict `uint32` perp index argument; only perp 0 (BTC) exists in the fixture.
fn perp_arg(input: &[u8]) -> Option<u32> {
    let word = U256::from_be_slice(input.get(..32)?);
    let perp = u32::try_from(word).ok()?;
    (perp == 0).then_some(perp)
}

fn hl_mark_px(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    match perp_arg(input) {
        Some(_) => read_ok(input, gas, reservoir, &[U256::from(BTC_MARK_PX)], &[]),
        None => halt(reservoir),
    }
}
fn hl_oracle_px(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    match perp_arg(input) {
        Some(_) => read_ok(input, gas, reservoir, &[U256::from(BTC_ORACLE_PX)], &[]),
        None => halt(reservoir),
    }
}
fn hl_l1_block_number(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    read_ok(input, gas, reservoir, &[U256::from(L1_BLOCK_NUMBER)], &[])
}
fn hl_perp_asset_info(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    if perp_arg(input).is_none() {
        return halt(reservoir);
    }
    // abi.encode(PerpAssetInfo{coin: "BTC", marginTableId: 56, szDecimals: 5, maxLeverage: 40, onlyIsolated: false})
    let head = [32u64, 160, 56, 5, 40, 0, 3].map(U256::from);
    let mut coin = [0u8; 32];
    coin[..3].copy_from_slice(b"BTC");
    read_ok(input, gas, reservoir, &head, &coin)
}
/// Read precompile without HyperCore data for the call: burns all gas.
fn hl_unrecorded(_input: &[u8], _gas: u64, reservoir: u64) -> PrecompileResult {
    halt(reservoir)
}

fn hyperevm_precompiles() -> &'static Precompiles {
    let mut set = Precompiles::cancun().clone();
    let custom = |name: &'static str, addr: Address, f| Precompile::new(PrecompileId::custom(name), addr, f);
    set.extend([
        Precompile::new(PrecompileId::EcRec, u64_to_address(1), hl_ecrecover),
        Precompile::new(PrecompileId::ModExp, u64_to_address(5), hl_modexp),
        Precompile::new(PrecompileId::Bn254Add, u64_to_address(6), hl_bn_add),
        Precompile::new(PrecompileId::Bn254Mul, u64_to_address(7), hl_bn_mul),
        Precompile::new(PrecompileId::Bn254Pairing, u64_to_address(8), hl_bn_pair),
        Precompile::new(PrecompileId::Blake2F, u64_to_address(9), hl_blake2f),
        Precompile::new(PrecompileId::KzgPointEvaluation, u64_to_address(10), hl_kzg),
    ]);
    // Warm read precompile range 0x800..=0x814.
    for low in 0x800u64..=0x814 {
        let f: fn(&[u8], u64, u64) -> PrecompileResult = match low {
            0x806 => hl_mark_px,
            0x807 => hl_oracle_px,
            0x809 => hl_l1_block_number,
            0x80a => hl_perp_asset_info,
            _ => hl_unrecorded,
        };
        set.extend([custom("hypercore-read", u64_to_address(low), f)]);
    }
    Box::leak(Box::new(set))
}

struct WorkloadDef {
    name: &'static str,
    is_create: bool,
    big_block: bool,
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
        "zig-out/lib/libguillotine_hyperevm_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_hyperevm_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_HYPEREVM_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine HyperEVM bridge at {lib_path}; run `zig build bench-chain-hyperevm-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen failed");
        let sym = CString::new("ghyper_bench_tx").unwrap();
        let ptr = libc::dlsym(handle, sym.as_ptr());
        assert!(!ptr.is_null(), "dlsym ghyper_bench_tx failed");
        std::mem::transmute::<*mut libc::c_void, BenchFn>(ptr)
    }
}

fn code_account(code: &[u8], nonce: u64, preanalyze: bool) -> AccountInfo {
    let bc = if preanalyze {
        Bytecode::new_legacy(Bytes::copy_from_slice(code))
    } else {
        Bytecode::new_raw(Bytes::copy_from_slice(code))
    };
    AccountInfo { balance: U256::ZERO, nonce, code_hash: bc.hash_slow(), code: Some(bc), ..Default::default() }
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
    db.insert_account_info(CORE_WRITER, code_account(&hex::decode(CORE_WRITER_CODE_HEX).unwrap(), 0, preanalyze));
    db.insert_account_info(HYPE_SYSTEM, code_account(&hex::decode(HYPE_SYSTEM_CODE_HEX).unwrap(), 0, preanalyze));
    if !wl.code.is_empty() && !wl.is_create {
        db.insert_account_info(wl.to, code_account(wl.code, 1, preanalyze));
    }
    db
}

fn fnv1a(bytes: &[u8]) -> u64 {
    let mut hash = 0xcbf29ce484222325u64;
    for byte in bytes {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

fn low(db: &CacheDB<EmptyDB>, addr: &Address) -> u64 {
    db.cache.accounts.get(addr).map(|a| a.info.balance.as_limbs()[0]).unwrap_or(0)
}

fn outcome(res: &ExecutionResult, db: &CacheDB<EmptyDB>, wl: &WorkloadDef) -> HyperEvmBenchOutcome {
    let gas_used = res.tx_gas_used();
    let output: &[u8] = match res {
        ExecutionResult::Success { output: Output::Call(bytes), .. } => bytes,
        _ => &[],
    };
    HyperEvmBenchOutcome {
        success: u8::from(matches!(res, ExecutionResult::Success { .. })),
        gas_used,
        base_fee_paid_lo: gas_used.wrapping_mul(BASE_FEE),
        priority_fee_paid_lo: gas_used.wrapping_mul(PRIO_FEE),
        // HyperEVM coinbase is the zero address: burned priority fees accumulate there.
        zero_balance_lo: low(db, &Address::ZERO),
        sender_balance_lo: low(db, &SENDER),
        slot0_lo: db
            .cache
            .accounts
            .get(&wl.to)
            .and_then(|a| a.storage.get(&U256::ZERO))
            .map(|v| v.as_limbs()[0])
            .unwrap_or(0),
        output_len: output.len() as u64,
        output_hash: fnv1a(output),
        median_ns: 0.0,
    }
}

fn bench_revm_hyperevm(wl: &WorkloadDef, persistent_vm: bool, precompiles: &'static Precompiles) -> HyperEvmBenchOutcome {
    let base_db = build_revm_db(wl, persistent_vm);
    let mut samples = Vec::with_capacity(wl.iters as usize);
    let mut last = HyperEvmBenchOutcome::default();

    let mut cfg = CfgEnv::new_with_spec(SpecId::CANCUN);
    cfg.chain_id = 999;

    let block = BlockEnv {
        number: U256::from(MRB_BLOCK),
        beneficiary: Address::ZERO,
        timestamp: U256::from(1_796_536_860u64),
        gas_limit: if wl.big_block { BIG_BLOCK_GAS_LIMIT } else { SMALL_BLOCK_GAS_LIMIT },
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
            .chain_id(Some(999))
            .build()
            .unwrap()
    };
    let hl = || EthPrecompiles { precompiles, spec: SpecId::CANCUN };

    let mut reusable = Context::mainnet()
        .with_db(base_db.clone())
        .with_cfg(cfg.clone())
        .with_block(block.clone())
        .build_mainnet()
        .with_precompiles(hl());

    for i in 0..(wl.warmup + wl.iters) {
        let tx = make_tx();
        let t0 = Instant::now();
        let current = if persistent_vm {
            reusable.ctx.journaled_state.database = base_db.clone();
            let res = reusable.transact_commit(tx).unwrap();
            outcome(&res, &reusable.ctx.journaled_state.database, wl)
        } else {
            let mut evm = Context::mainnet()
                .with_db(base_db.clone())
                .with_cfg(cfg.clone())
                .with_block(block.clone())
                .build_mainnet()
                .with_precompiles(hl());
            let res = evm.transact_commit(tx).unwrap();
            outcome(&res, &evm.ctx.journaled_state.database, wl)
        };
        let dt = t0.elapsed().as_nanos() as u64;
        last = current;
        if i >= wl.warmup {
            samples.push(dt);
        }
    }
    samples.sort_unstable();
    let n = samples.len();
    last.median_ns =
        if n % 2 == 1 { samples[n / 2] as f64 } else { (samples[n / 2 - 1] + samples[n / 2]) as f64 / 2.0 };
    last
}

/// `sendRawAction(bytes)` calldata for a version-1 limit order (action ID 1).
fn raw_action_calldata() -> Vec<u8> {
    let mut action = vec![0x01, 0x00, 0x00, 0x01];
    for word in [0u64, 1, 4_409_000_000_000, 100_000_000, 0, 2, 0] {
        action.extend_from_slice(&U256::from(word).to_be_bytes::<32>());
    }
    let mut calldata = vec![0x17, 0x93, 0x8e, 0x13];
    calldata.extend_from_slice(&U256::from(32).to_be_bytes::<32>());
    calldata.extend_from_slice(&U256::from(action.len()).to_be_bytes::<32>());
    calldata.extend_from_slice(&action);
    calldata.resize(4 + 64 + action.len().next_multiple_of(32), 0);
    calldata
}

fn workloads() -> Vec<WorkloadDef> {
    let call = |name, to, code, input: Vec<u8>, value| WorkloadDef {
        name,
        is_create: false,
        big_block: false,
        to,
        code,
        input,
        gas_limit: 1_000_000,
        value,
        warmup: 24,
        iters: 80,
    };
    vec![
        call("hype_transfer_fee_burn", RECIPIENT, &[], vec![], 1_000_000_000),
        call("compute_mul_add_loop_200", CONTRACT, COMPUTE_CODE, vec![], 0),
        call("keccak_mapping_slot_64", CONTRACT, KECCAK_MAPPING_CODE, vec![], 0),
        call("amm_constant_product_64", CONTRACT, AMM_QUOTE_CODE, vec![], 0),
        call("core_writer_send_raw_action", CORE_WRITER, &[], raw_action_calldata(), 0),
        call("read_oracle_px_staticcall_x16", CONTRACT, READ_ORACLE_LOOP_CODE, vec![], 0),
        call("read_perp_asset_info_direct", PERP_ASSET_INFO, &[], vec![0u8; 32], 0),
        call("mrb_ecrecover_x5", ECRECOVER, &[], hex::decode(ECRECOVER_HEX).unwrap(), 0),
        call("hype_bridge_deposit_0x2222", HYPE_SYSTEM, &[], vec![], 1_000_000_000),
        WorkloadDef {
            name: "big_block_24kb_deploy",
            is_create: true,
            big_block: true,
            to: Address::ZERO,
            code: &[],
            input: INIT_24K.to_vec(),
            gas_limit: 6_000_000,
            value: 0,
            warmup: 4,
            iters: 20,
        },
    ]
}

fn assert_parity(name: &str, engine: &str, got: &HyperEvmBenchOutcome, want: &HyperEvmBenchOutcome) {
    assert_eq!(got.success, want.success, "success mismatch on {name} ({engine})");
    assert_eq!(got.gas_used, want.gas_used, "gas mismatch on {name} ({engine})");
    assert_eq!(got.base_fee_paid_lo, want.base_fee_paid_lo, "burned base fee mismatch on {name} ({engine})");
    assert_eq!(got.priority_fee_paid_lo, want.priority_fee_paid_lo, "priority fee mismatch on {name} ({engine})");
    assert_eq!(got.zero_balance_lo, want.zero_balance_lo, "zero-address balance mismatch on {name} ({engine})");
    assert_eq!(got.sender_balance_lo, want.sender_balance_lo, "sender balance mismatch on {name} ({engine})");
    assert_eq!(got.slot0_lo, want.slot0_lo, "slot0 mismatch on {name} ({engine})");
    assert_eq!(got.output_len, want.output_len, "output length mismatch on {name} ({engine})");
    assert_eq!(got.output_hash, want.output_hash, "output hash mismatch on {name} ({engine})");
}

fn main() {
    let bridge = load_bridge();
    let precompiles = hyperevm_precompiles();

    println!("# Cross-EVM HyperEVM (`999`, HL spec `v2-mrb`) Benchmark: Guillotine vs revm\n");
    println!(
        "| Workload | Block | Gas | revm-default (ns) | revm-tuned (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs revm-tuned |"
    );
    println!("| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");

    let all = workloads();
    for wl in &all {
        let revm_def = bench_revm_hyperevm(wl, false, precompiles);
        let revm_opt = bench_revm_hyperevm(wl, true, precompiles);
        assert_eq!(revm_def.success, 1, "revm-default failed on {}", wl.name);
        assert_parity(wl.name, "revm-default vs revm-tuned", &revm_def, &revm_opt);

        let mut g_outs = [HyperEvmBenchOutcome::default(); 4];
        for (pid, out) in g_outs.iter_mut().enumerate() {
            let req = HyperEvmTxInput {
                profile_id: pid as u8,
                is_create: u8::from(wl.is_create),
                big_block: u8::from(wl.big_block),
                block_number: MRB_BLOCK,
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
            // 0-tolerance consensus parity gate: Guillotine vs revm.
            assert_parity(wl.name, &format!("guillotine profile {pid} vs revm"), out, &revm_opt);
        }

        let best_g = g_outs[1].median_ns.min(g_outs[2].median_ns).min(g_outs[3].median_ns);
        println!(
            "| `{}` | {} | {} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | **{:.2}x** |",
            wl.name,
            if wl.big_block { "big" } else { "small" },
            revm_opt.gas_used,
            revm_def.median_ns,
            revm_opt.median_ns,
            g_outs[1].median_ns,
            g_outs[2].median_ns,
            g_outs[3].median_ns,
            revm_opt.median_ns / best_g,
        );
    }
    println!("\n- **0-tolerance parity:** `{}/{}` workloads x 4 Guillotine profiles x 2 revm configs exact match", all.len(), all.len());
}
