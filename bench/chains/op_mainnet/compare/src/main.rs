//! Head-to-head in-process OP Mainnet (`10`, Jovian) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive)
//! vs `op-revm` 20.0.0 (2 configs: default fresh EVM per transaction vs tuned
//! persistent EVM; both run bytecode analyzed before timing starts).
//!
//! Enforces 0-tolerance wei-for-wei parity on `success`, `gas_used`, the sender
//! balance, the SequencerFeeVault, BaseFeeVault, L1FeeVault and OperatorFeeVault
//! balances, and storage slots 0 and 1 across EVERY engine and config.
//!
//! Block context and L1 attributes are OP Mainnet block 147,200,612. The operator
//! fee parameters are synthetic (mainnet runs them at zero) so the OperatorFeeVault
//! path is exercised.

use op_revm::{
    DefaultOp, L1BlockInfo, OpBuilder, OpSpecId, OpTransaction,
    constants::{BASE_FEE_RECIPIENT, L1_FEE_RECIPIENT, OPERATOR_FEE_RECIPIENT},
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
};
use serde::Serialize;
use std::{env, ffi::CString, fs, hint::black_box, path::Path, time::Instant};

#[repr(C)]
struct OpTxInput {
    profile_id: u8,
    is_deposit: u8,
    has_mint: u8,
    reserved: u8,
    warmup: u32,
    iters: u32,
    block_number: u64,
    timestamp: u64,
    block_gas_limit: u64,
    base_fee: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    gas_limit: u64,
    l1_base_fee: u64,
    l1_base_fee_scalar: u64,
    l1_blob_base_fee: u64,
    l1_blob_base_fee_scalar: u64,
    operator_fee_scalar: u64,
    operator_fee_constant: u64,
    da_footprint_gas_scalar: u64,
    value: [u8; 32],
    mint: [u8; 32],
    sender_balance: [u8; 32],
    sender: [u8; 20],
    to: [u8; 20],
    code_address: [u8; 20],
    code_ptr: *const u8,
    code_len: usize,
    input_ptr: *const u8,
    input_len: usize,
    envelope_ptr: *const u8,
    envelope_len: usize,
}

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct OpBenchOutcome {
    success: u8,
    gas_used: u64,
    da_footprint: u64,
    sender_balance: [u8; 32],
    sequencer_vault: [u8; 32],
    base_fee_vault: [u8; 32],
    l1_fee_vault: [u8; 32],
    operator_fee_vault: [u8; 32],
    slot0: [u8; 32],
    slot1: [u8; 32],
    median_ns: f64,
}

type BenchFn = unsafe extern "C" fn(*const OpTxInput, *mut OpBenchOutcome) -> i32;

/// Engine-independent result compared with 0 tolerance.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Digest {
    success: bool,
    gas_used: u64,
    sender_balance: U256,
    sequencer_vault: U256,
    base_fee_vault: U256,
    l1_fee_vault: U256,
    operator_fee_vault: U256,
    slot0: U256,
    slot1: U256,
}

const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const SEQUENCER_FEE_VAULT: Address = address!("0x4200000000000000000000000000000000000011");
const L1_BLOCK: Address = address!("0x4200000000000000000000000000000000000015");
const DEPOSITOR: Address = address!("0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001");

/// Reported version; must match the exact pin in `Cargo.toml`.
const OP_REVM_VERSION: &str = "20.0.0";
const CHAIN_ID: u64 = 10;
const BLOCK_NUMBER: u64 = 147_200_612;
const TIMESTAMP: u64 = 1_770_000_001;
const BLOCK_GAS_LIMIT: u64 = 40_000_000;
const BASE_FEE: u64 = 20_141;
const MAX_FEE: u64 = 60_000_000;
const PRIORITY_FEE: u64 = 100_000;
const L1_BASE_FEE: u64 = 110_879_470;
const L1_BASE_FEE_SCALAR: u64 = 5_227;
const L1_BLOB_BASE_FEE: u64 = 5_843_556;
const L1_BLOB_BASE_FEE_SCALAR: u64 = 1_014_213;
const OPERATOR_FEE_SCALAR: u64 = 3;
const OPERATOR_FEE_CONSTANT: u64 = 1_000;
const DA_FOOTPRINT_GAS_SCALAR: u16 = 400;
const SENDER_BALANCE: u128 = 10_000_000_000_000_000_000_000;
const ETHER: u128 = 1_000_000_000_000_000_000;

const COMPUTE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x15, 0x81, 0x01, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90,
    0x03, 0x80, 0x60, 0x04, 0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

const KECCAK_MAPPING_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60,
    0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x18, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57,
    0x50, 0x60, 0x00, 0x55, 0x00,
];

const AMM_QUOTE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61,
    0x03, 0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01,
    0x90, 0x04, 0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

/// The `L1Block.sol` Jovian setter's storage writes: slots 3, 0, 1, 7, 2, 4, 8.
/// Slot 8 packs `daFootprintGasScalar << 96 | operatorFeeScalar << 64 | operatorFeeConstant`.
const L1_BLOCK_WRITER_CODE: &[u8] = &[
    0x60, 0x04, 0x35, 0x60, 0x80, 0x1c, 0x60, 0x03, 0x55, 0x60, 0x14, 0x35, 0x60, 0x80, 0x1c, 0x60,
    0x00, 0x55, 0x60, 0x24, 0x35, 0x60, 0x01, 0x55, 0x60, 0x44, 0x35, 0x60, 0x07, 0x55, 0x60, 0x64,
    0x35, 0x60, 0x02, 0x55, 0x60, 0x84, 0x35, 0x60, 0x04, 0x55, 0x60, 0xa4, 0x35, 0x60, 0xa0, 0x1c,
    0x60, 0xb0, 0x35, 0x60, 0xf0, 0x1c, 0x60, 0x60, 0x1b, 0x17, 0x60, 0x08, 0x55, 0x00,
];

/// Forwards calldata to the RIP-7212 precompile (`0x100`) and stores the returned word in
/// slot 0, so parity covers the verification result. An invalid signature returns no data,
/// which leaves the output word at `0xa0` (past the 160-byte input) zero.
const P256_CALLER_CODE: &[u8] = &[
    0x36, 0x60, 0x00, 0x60, 0x00, 0x37, 0x60, 0x20, 0x60, 0xa0, 0x36, 0x60, 0x00, 0x61, 0x01, 0x00,
    0x5a, 0xfa, 0x50, 0x60, 0xa0, 0x51, 0x60, 0x00, 0x55, 0x00,
];

/// Input of transaction 0 of OP Mainnet block 147,200,612 (`setL1BlockValuesJovian()`).
const L1_ATTRIBUTES_HEX: &str = concat!(
    "3db6be2b0000146b000f79c500000000000000020000000069800e2b000000000173cca2",
    "00000000000000000000000000000000000000000000000000000000069be2ee",
    "0000000000000000000000000000000000000000000000000000000000592a64",
    "fa3d4ed5dfbe5a0c2e66c62c2f4ad038e9296d3bfc442bdd32f8fcbd985a29f7",
    "0000000000000000000000006887246668a3b87f54deb3b94ba47a6f63f32985",
    "0000000000000000000000000190",
);

const P256_VECTOR_HEX: &str = concat!(
    "4cee90eb86eaa050036147a12d49004b6b9c72bd725d39d4785011fe190f0b4d",
    "a73bd4903f0ce3b639bbbf6e8e80d16931ff4bcf5993d58468e8fb19086e8cac",
    "36dbcd03009df8c59286b162af3bd7fcc0450c9aa81be5d10d312af6c66b1d60",
    "4aebd3099c618202fcfe16ae7770b0c49ab5eadf74b754204a3bb6060e44eff3",
    "7618b065f9832de4ca6ca971a7a1adc826d0f7c00181a5fb2ddf79ae00b4e10e",
);

struct WorkloadDef {
    name: &'static str,
    is_deposit: bool,
    mint: Option<u128>,
    sender: Address,
    to: Address,
    code_address: Address,
    code: &'static [u8],
    input: Vec<u8>,
    envelope: Vec<u8>,
    gas_limit: u64,
    value: u128,
}

#[derive(Serialize)]
struct Row {
    name: String,
    gas_used: u64,
    l1_fee_wei: String,
    operator_fee_wei: String,
    op_revm_default_ns: f64,
    op_revm_tuned_ns: f64,
    guillotine_portable_ns: f64,
    guillotine_optimized_ns: f64,
    guillotine_keccak_cached_ns: f64,
    guillotine_jit_aggressive_ns: f64,
    best_guillotine_vs_op_revm_tuned: f64,
    parity_ok: bool,
}

#[derive(Serialize)]
struct Report {
    chain: String,
    chain_id: u64,
    spec: String,
    block_number: u64,
    op_revm_version: String,
    parity_all_passed: bool,
    rows: Vec<Row>,
}

fn load_bridge() -> BenchFn {
    let default_lib = if cfg!(target_os = "macos") {
        "zig-out/lib/libguillotine_op_mainnet_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_op_mainnet_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_OP_MAINNET_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine OP Mainnet bridge at {lib_path}; run `zig build bench-chain-op_mainnet-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen failed");
        let sym = CString::new("gopm_bench_tx").unwrap();
        let ptr = libc::dlsym(handle, sym.as_ptr());
        assert!(!ptr.is_null(), "dlsym gopm_bench_tx failed");
        std::mem::transmute::<*mut libc::c_void, BenchFn>(ptr)
    }
}

/// Zero runs, counters, and high-entropy bytes, as ABI calldata has. Matches
/// `Inputs.init` in `bench_op_mainnet.zig`.
fn make_payload(len: usize) -> Vec<u8> {
    (0..len)
        .map(|i| {
            if i % 32 < 12 {
                0
            } else if i % 64 < 28 {
                (i / 4) as u8
            } else {
                (i.wrapping_mul(131).wrapping_add(17)) as u8
            }
        })
        .collect()
}

fn l1_block_info() -> L1BlockInfo {
    let mut info = L1BlockInfo::default();
    info.l2_block = Some(U256::from(BLOCK_NUMBER));
    info.l1_base_fee = U256::from(L1_BASE_FEE);
    info.l1_base_fee_scalar = U256::from(L1_BASE_FEE_SCALAR);
    info.l1_blob_base_fee = Some(U256::from(L1_BLOB_BASE_FEE));
    info.l1_blob_base_fee_scalar = Some(U256::from(L1_BLOB_BASE_FEE_SCALAR));
    info.operator_fee_scalar = Some(U256::from(OPERATOR_FEE_SCALAR));
    info.operator_fee_constant = Some(U256::from(OPERATOR_FEE_CONSTANT));
    info.da_footprint_gas_scalar = Some(DA_FOOTPRINT_GAS_SCALAR);
    info
}

fn build_db(wl: &WorkloadDef) -> CacheDB<EmptyDB> {
    let mut db = CacheDB::<EmptyDB>::default();
    let mut sender = AccountInfo::default();
    sender.balance = U256::from(SENDER_BALANCE);
    db.insert_account_info(wl.sender, sender);
    if !wl.code.is_empty() {
        let bytecode = Bytecode::new_legacy(Bytes::copy_from_slice(wl.code));
        let mut target = AccountInfo::default();
        target.nonce = 1;
        target.code_hash = bytecode.hash_slow();
        target.code = Some(bytecode);
        db.insert_account_info(wl.code_address, target);
    }
    db
}

fn build_tx(wl: &WorkloadDef) -> OpTransaction<TxEnv> {
    let base = TxEnv::builder()
        .caller(wl.sender)
        .kind(TxKind::Call(wl.to))
        .value(U256::from(wl.value))
        .data(Bytes::from(wl.input.clone()))
        .gas_limit(wl.gas_limit)
        .nonce(0);
    if wl.is_deposit {
        let mut builder = OpTransaction::builder()
            .base(base.gas_price(0).tx_type(Some(0x7E)))
            .enveloped_tx(Some(Bytes::from(wl.envelope.clone())))
            .source_hash(B256::from([0x11u8; 32]));
        if let Some(mint) = wl.mint {
            builder = builder.mint(mint);
        }
        return builder.build_fill();
    }
    let base = base
        .gas_price(MAX_FEE as u128)
        .gas_priority_fee(Some(PRIORITY_FEE as u128))
        .chain_id(Some(CHAIN_ID))
        .tx_type(Some(2));
    let mut tx = OpTransaction::builder().base(base).build_fill();
    tx.enveloped_tx = Some(Bytes::from(wl.envelope.clone()));
    tx
}

fn digest_of(db: &CacheDB<EmptyDB>, wl: &WorkloadDef, res: &ExecutionResult<op_revm::OpHaltReason>) -> Digest {
    let balance = |addr: Address| db.cache.accounts.get(&addr).map(|a| a.info.balance).unwrap_or(U256::ZERO);
    let slot = |index: u64| {
        db.cache
            .accounts
            .get(&wl.code_address)
            .and_then(|a| a.storage.get(&U256::from(index)))
            .copied()
            .unwrap_or(U256::ZERO)
    };
    let (success, gas_used) = match res {
        ExecutionResult::Success { gas, .. } => (true, gas.tx_gas_used()),
        ExecutionResult::Revert { gas, .. } => (false, gas.tx_gas_used()),
        ExecutionResult::Halt { gas, .. } => (false, gas.tx_gas_used()),
    };
    Digest {
        success,
        gas_used,
        sender_balance: balance(wl.sender),
        sequencer_vault: balance(SEQUENCER_FEE_VAULT),
        base_fee_vault: balance(BASE_FEE_RECIPIENT),
        l1_fee_vault: balance(L1_FEE_RECIPIENT),
        operator_fee_vault: balance(OPERATOR_FEE_RECIPIENT),
        slot0: slot(0),
        slot1: slot(1),
    }
}

fn median(mut samples: Vec<u64>) -> f64 {
    samples.sort_unstable();
    let n = samples.len();
    if n % 2 == 1 { samples[n / 2] as f64 } else { (samples[n / 2 - 1] + samples[n / 2]) as f64 / 2.0 }
}

/// `tuned = false`: a fresh EVM per transaction (EVM build timed).
/// `tuned = true`: one persistent EVM (only `transact_commit` timed).
/// In both, bytecode is analyzed once while building the pre-state, and that analysis and the
/// per-iteration pre-state clone are outside the timed region.
fn bench_op_revm(wl: &WorkloadDef, tuned: bool, warmup: u32, iters: u32) -> (Digest, f64) {
    let base_db = build_db(wl);
    let mut cfg = CfgEnv::new_with_spec(OpSpecId::JOVIAN);
    cfg.chain_id = CHAIN_ID;
    let block = BlockEnv {
        number: U256::from(BLOCK_NUMBER),
        beneficiary: SEQUENCER_FEE_VAULT,
        timestamp: U256::from(TIMESTAMP),
        gas_limit: BLOCK_GAS_LIMIT,
        basefee: BASE_FEE,
        difficulty: U256::ZERO,
        prevrandao: Some(B256::ZERO),
        ..BlockEnv::default()
    };
    let tx = build_tx(wl);
    let make_evm = |db: CacheDB<EmptyDB>| {
        Context::op()
            .with_db(db)
            .with_cfg(cfg.clone())
            .with_block(block.clone())
            .with_chain(l1_block_info())
            .build_op()
    };

    let mut reusable = make_evm(base_db.clone());
    let mut samples = Vec::with_capacity(iters as usize);
    let mut last = None;
    for i in 0..(warmup + iters) {
        let db = base_db.clone();
        let tx_i = tx.clone();
        let (digest, dt) = if tuned {
            reusable.0.ctx.journaled_state.database = db;
            let t0 = Instant::now();
            let res = black_box(reusable.transact_commit(tx_i)).expect("op-revm transact");
            let dt = t0.elapsed().as_nanos() as u64;
            (digest_of(&reusable.0.ctx.journaled_state.database, wl, &res), dt)
        } else {
            let t0 = Instant::now();
            let mut evm = make_evm(db);
            let res = black_box(evm.transact_commit(tx_i)).expect("op-revm transact");
            let dt = t0.elapsed().as_nanos() as u64;
            (digest_of(&evm.0.ctx.journaled_state.database, wl, &res), dt)
        };
        if let Some(prev) = &last {
            assert_eq!(prev, &digest, "op-revm result changed between iterations on {}", wl.name);
        }
        last = Some(digest);
        if i >= warmup {
            samples.push(dt);
        }
    }
    (last.unwrap(), median(samples))
}

fn bench_guillotine(bridge: BenchFn, wl: &WorkloadDef, profile_id: u8, warmup: u32, iters: u32) -> (Digest, f64) {
    let req = OpTxInput {
        profile_id,
        is_deposit: u8::from(wl.is_deposit),
        has_mint: u8::from(wl.mint.is_some()),
        reserved: 0,
        warmup,
        iters,
        block_number: BLOCK_NUMBER,
        timestamp: TIMESTAMP,
        block_gas_limit: BLOCK_GAS_LIMIT,
        base_fee: BASE_FEE,
        max_fee_per_gas: MAX_FEE,
        max_priority_fee_per_gas: PRIORITY_FEE,
        gas_limit: wl.gas_limit,
        l1_base_fee: L1_BASE_FEE,
        l1_base_fee_scalar: L1_BASE_FEE_SCALAR,
        l1_blob_base_fee: L1_BLOB_BASE_FEE,
        l1_blob_base_fee_scalar: L1_BLOB_BASE_FEE_SCALAR,
        operator_fee_scalar: OPERATOR_FEE_SCALAR,
        operator_fee_constant: OPERATOR_FEE_CONSTANT,
        da_footprint_gas_scalar: DA_FOOTPRINT_GAS_SCALAR as u64,
        value: U256::from(wl.value).to_be_bytes(),
        mint: U256::from(wl.mint.unwrap_or(0)).to_be_bytes(),
        sender_balance: U256::from(SENDER_BALANCE).to_be_bytes(),
        sender: wl.sender.0.0,
        to: wl.to.0.0,
        code_address: wl.code_address.0.0,
        code_ptr: if wl.code.is_empty() { std::ptr::null() } else { wl.code.as_ptr() },
        code_len: wl.code.len(),
        input_ptr: if wl.input.is_empty() { std::ptr::null() } else { wl.input.as_ptr() },
        input_len: wl.input.len(),
        envelope_ptr: wl.envelope.as_ptr(),
        envelope_len: wl.envelope.len(),
    };
    let mut out = OpBenchOutcome::default();
    let rc = unsafe { bridge(&req, &mut out) };
    assert_eq!(rc, 0, "guillotine bridge error rc={rc} on {} profile={profile_id}", wl.name);
    let digest = Digest {
        success: out.success != 0,
        gas_used: out.gas_used,
        sender_balance: U256::from_be_bytes(out.sender_balance),
        sequencer_vault: U256::from_be_bytes(out.sequencer_vault),
        base_fee_vault: U256::from_be_bytes(out.base_fee_vault),
        l1_fee_vault: U256::from_be_bytes(out.l1_fee_vault),
        operator_fee_vault: U256::from_be_bytes(out.operator_fee_vault),
        slot0: U256::from_be_bytes(out.slot0),
        slot1: U256::from_be_bytes(out.slot1),
    };
    (digest, out.median_ns)
}

fn workloads() -> Vec<WorkloadDef> {
    let mut envelope_small = vec![0x02u8];
    envelope_small.extend_from_slice(&[0xa7u8; 120]);
    let payload = make_payload(4096);
    let mut envelope_4kb = vec![0x02u8];
    envelope_4kb.extend_from_slice(&payload[..103]);
    envelope_4kb.extend_from_slice(&payload);
    let user = |name: &'static str, to: Address, code: &'static [u8], input: Vec<u8>, value: u128| WorkloadDef {
        name,
        is_deposit: false,
        mint: None,
        sender: SENDER,
        to,
        code_address: CONTRACT,
        code,
        input,
        envelope: envelope_small.clone(),
        gas_limit: 1_000_000,
        value,
    };
    let mut fastlz = user("fastlz_4kb_calldata_l1_fee", RECIPIENT, &[], payload.clone(), 0);
    fastlz.envelope = envelope_4kb;
    vec![
        user("eth_transfer_fee_vaults", RECIPIENT, &[], vec![], 1_000_000_000),
        WorkloadDef {
            name: "deposit_0x7e_mint_transfer",
            is_deposit: true,
            mint: Some(ETHER),
            sender: SENDER,
            to: RECIPIENT,
            code_address: CONTRACT,
            code: &[],
            input: vec![],
            envelope: vec![0x7E],
            gas_limit: 100_000,
            value: ETHER / 2,
        },
        WorkloadDef {
            name: "l1_attributes_deposit_jovian",
            is_deposit: true,
            mint: None,
            sender: DEPOSITOR,
            to: L1_BLOCK,
            code_address: L1_BLOCK,
            code: L1_BLOCK_WRITER_CODE,
            input: hex::decode(L1_ATTRIBUTES_HEX).unwrap(),
            envelope: vec![0x7E],
            gas_limit: 1_000_000,
            value: 0,
        },
        user("compute_loop_200", CONTRACT, COMPUTE_CODE, vec![], 0),
        user("keccak_mapping_slot_64", CONTRACT, KECCAK_MAPPING_CODE, vec![], 0),
        user("amm_constant_product_64", CONTRACT, AMM_QUOTE_CODE, vec![], 0),
        user("p256_verify_rip7212", CONTRACT, P256_CALLER_CODE, hex::decode(P256_VECTOR_HEX).unwrap(), 0),
        fastlz,
    ]
}

/// Parses `--out <path>`; the flag without a path is a usage error.
fn parse_out_path(args: &[String]) -> Result<Option<String>, String> {
    match args.iter().position(|a| a == "--out") {
        None => Ok(None),
        Some(i) => match args.get(i + 1) {
            Some(path) => Ok(Some(path.clone())),
            None => Err("--out requires a path".to_string()),
        },
    }
}

/// Fastest median across every Guillotine profile, portable included.
fn best_guillotine_ns(medians: &[f64; 4]) -> f64 {
    medians.iter().copied().fold(f64::INFINITY, f64::min)
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let out_path = parse_out_path(&args).unwrap_or_else(|err| {
        eprintln!("error: {err}");
        std::process::exit(2)
    });
    let bridge = load_bridge();
    let (warmup, iters) = (24u32, 80u32);

    println!("# Cross-EVM OP Mainnet (`10`, `jovian`) Benchmark: Guillotine vs op-revm {OP_REVM_VERSION}\n");
    println!("| Workload | Gas | L1 fee (wei) | op-revm-default (ns) | op-revm-tuned (ns) | guillotine-portable (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs op-revm-tuned |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");

    let mut rows = Vec::new();
    for wl in &workloads() {
        let (default_digest, default_ns) = bench_op_revm(wl, false, warmup, iters);
        let (tuned_digest, tuned_ns) = bench_op_revm(wl, true, warmup, iters);
        assert!(default_digest.success, "op-revm-default failed on {}", wl.name);
        assert_eq!(default_digest, tuned_digest, "op-revm default/tuned mismatch on {}", wl.name);

        let mut guillotine_ns = [0f64; 4];
        for (profile_id, ns) in guillotine_ns.iter_mut().enumerate() {
            let (digest, median_ns) = bench_guillotine(bridge, wl, profile_id as u8, warmup, iters);
            // 0-tolerance consensus parity gate: Guillotine vs op-revm.
            assert_eq!(digest, tuned_digest, "PARITY MISMATCH on {} profile {profile_id}", wl.name);
            *ns = median_ns;
        }
        if wl.name == "l1_attributes_deposit_jovian" {
            assert_eq!(tuned_digest.slot1, U256::from(L1_BASE_FEE), "L1Block.basefee slot");
        }
        if wl.name == "p256_verify_rip7212" {
            assert_eq!(tuned_digest.slot0, U256::from(1), "P256VERIFY result slot");
        }

        let best = best_guillotine_ns(&guillotine_ns);
        let speedup = tuned_ns / best;
        println!(
            "| `{}` | {} | {} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | **{:.2}x** |",
            wl.name,
            tuned_digest.gas_used,
            tuned_digest.l1_fee_vault,
            default_ns,
            tuned_ns,
            guillotine_ns[0],
            guillotine_ns[1],
            guillotine_ns[2],
            guillotine_ns[3],
            speedup,
        );
        rows.push(Row {
            name: wl.name.to_string(),
            gas_used: tuned_digest.gas_used,
            l1_fee_wei: tuned_digest.l1_fee_vault.to_string(),
            operator_fee_wei: tuned_digest.operator_fee_vault.to_string(),
            op_revm_default_ns: default_ns,
            op_revm_tuned_ns: tuned_ns,
            guillotine_portable_ns: guillotine_ns[0],
            guillotine_optimized_ns: guillotine_ns[1],
            guillotine_keccak_cached_ns: guillotine_ns[2],
            guillotine_jit_aggressive_ns: guillotine_ns[3],
            best_guillotine_vs_op_revm_tuned: speedup,
            parity_ok: true,
        });
    }

    println!("\n0-tolerance parity: {}/{} workloads x 4 Guillotine profiles x 2 op-revm configs match on success, gas, sender balance, four fee vaults, and storage.", rows.len(), rows.len());
    if let Some(path) = out_path {
        let report = Report {
            chain: "op_mainnet".into(),
            chain_id: CHAIN_ID,
            spec: "jovian".into(),
            block_number: BLOCK_NUMBER,
            op_revm_version: OP_REVM_VERSION.into(),
            parity_all_passed: true,
            rows,
        };
        fs::write(&path, serde_json::to_string_pretty(&report).unwrap() + "\n").unwrap();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn workload(name: &str) -> WorkloadDef {
        workloads().into_iter().find(|wl| wl.name == name).unwrap()
    }

    #[test]
    fn p256_workload_records_the_verification_result() {
        let mut wl = workload("p256_verify_rip7212");
        let (valid, _) = bench_op_revm(&wl, true, 0, 1);
        assert!(valid.success);
        assert_eq!(valid.slot0, U256::from(1));

        wl.input[0] ^= 1;
        let (invalid, _) = bench_op_revm(&wl, true, 0, 1);
        assert!(invalid.success);
        assert_eq!(invalid.slot0, U256::ZERO);
    }

    #[test]
    fn l1_attributes_workload_packs_slot_8() {
        let mut wl = workload("l1_attributes_deposit_jovian");
        wl.input[164..168].copy_from_slice(&3u32.to_be_bytes());
        wl.input[168..176].copy_from_slice(&1_000u64.to_be_bytes());
        let mut cfg = CfgEnv::new_with_spec(OpSpecId::JOVIAN);
        cfg.chain_id = CHAIN_ID;
        let block = BlockEnv { number: U256::from(BLOCK_NUMBER), ..BlockEnv::default() };
        let mut evm = Context::op()
            .with_db(build_db(&wl))
            .with_cfg(cfg)
            .with_block(block)
            .with_chain(l1_block_info())
            .build_op();
        let res = evm.transact_commit(build_tx(&wl)).unwrap();
        assert!(res.is_success());

        let slot8 = evm.0.ctx.journaled_state.database.cache.accounts[&L1_BLOCK].storage[&U256::from(8)];
        let expected = (U256::from(DA_FOOTPRINT_GAS_SCALAR) << 96usize)
            | (U256::from(3) << 64usize)
            | U256::from(1_000);
        assert_eq!(slot8, expected);
    }

    #[test]
    fn best_guillotine_includes_portable() {
        assert_eq!(best_guillotine_ns(&[90.0, 100.0, 110.0, 120.0]), 90.0);
    }

    #[test]
    fn out_flag_requires_a_path() {
        let args = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<Vec<String>>();
        assert!(parse_out_path(&args(&["compare", "--out"])).is_err());
        assert_eq!(parse_out_path(&args(&["compare", "--out", "r.json"])), Ok(Some("r.json".to_string())));
        assert_eq!(parse_out_path(&args(&["compare"])), Ok(None));
    }

    #[test]
    fn reported_op_revm_version_is_pinned() {
        let manifest = include_str!("../Cargo.toml");
        assert!(manifest.contains(&format!("op-revm = \"={OP_REVM_VERSION}\"")));
    }
}
