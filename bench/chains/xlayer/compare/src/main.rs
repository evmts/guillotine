//! Head-to-head in-process X Layer (`196`, OP Stack Isthmus + Jovian, OKB gas) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive)
//! vs `op-revm` 20.0.0, the exact release `okx/xlayer-reth` executes, in 2 configurations:
//! - `op-revm-default`: fresh EVM per transaction, raw bytecode, `L1BlockInfo` fetched
//!   from `L1Block` storage on every transaction.
//! - `op-revm-xlayer-tuned`: one persistent EVM for the block, pre-analyzed bytecode, and
//!   the block's `L1BlockInfo` loaded once.
//!
//! Enforces 0-tolerance wei-for-wei parity on `success`, `gas_used`, the sender balance,
//! the four fee vaults (`SequencerFeeVault`, `BaseFeeVault`, `L1FeeVault`,
//! `OperatorFeeVault`) and storage slot 0 across EVERY engine and config.
//!
//! The bridge outcome does not carry a call's output, the recipient's balance or the
//! created account, so those are not compared. `p256_verify_stored_result` covers the
//! precompile's result by storing the returned word in slot 0.

use op_revm::{
    DefaultOp, L1BlockInfo, OpBuilder, OpSpecId, OpTransaction,
    constants::{BASE_FEE_RECIPIENT, L1_BLOCK_CONTRACT, L1_FEE_RECIPIENT, OPERATOR_FEE_RECIPIENT},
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
use std::{env, ffi::CString, path::Path, time::Instant};

#[cfg(test)]
mod tests;

#[repr(C)]
struct XLayerTxInput {
    profile_id: u8,
    spec_id: u8,
    is_create: u8,
    is_deposit: u8,
    block_number: u64,
    timestamp: u64,
    block_gas_limit: u64,
    base_fee: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    gas_limit: u64,
    value_lo: u64,
    mint_lo: u64,
    l1_base_fee: u64,
    l1_blob_base_fee: u64,
    operator_fee_constant: u64,
    base_fee_scalar: u32,
    blob_base_fee_scalar: u32,
    operator_fee_scalar: u32,
    da_footprint_gas_scalar: u32,
    sender: [u8; 20],
    to: [u8; 20],
    code_ptr: *const u8,
    code_len: usize,
    input_ptr: *const u8,
    input_len: usize,
    envelope_ptr: *const u8,
    envelope_len: usize,
    warmup: u32,
    iters: u32,
}

#[repr(C)]
#[derive(Default, Debug, Clone, Copy)]
struct XLayerBenchOutcome {
    success: u8,
    gas_used: u64,
    sender_balance: [u8; 32],
    sequencer_vault: [u8; 32],
    base_fee_vault: [u8; 32],
    l1_fee_vault: [u8; 32],
    operator_fee_vault: [u8; 32],
    slot0: [u8; 32],
    median_ns: f64,
}

type BenchFn = unsafe extern "C" fn(*const XLayerTxInput, *mut XLayerBenchOutcome) -> i32;

/// Consensus-visible result of one transaction on either engine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Parity {
    success: bool,
    gas_used: u64,
    sender_balance: U256,
    sequencer_vault: U256,
    base_fee_vault: U256,
    l1_fee_vault: U256,
    operator_fee_vault: U256,
    slot0: U256,
}

/// `L1Block` fee inputs of one block.
#[derive(Clone, Copy)]
struct L1Params {
    l1_base_fee: u64,
    l1_blob_base_fee: u64,
    base_fee_scalar: u32,
    blob_base_fee_scalar: u32,
    operator_fee_scalar: u32,
    operator_fee_constant: u64,
    da_footprint_gas_scalar: u32,
}

const CHAIN_ID: u64 = 196;
// X Layer Mainnet block 77,787,731 (Jovian) and the first block after the OP Stack re-genesis (Isthmus).
const JOVIAN_BLOCK: u64 = 77_787_731;
const JOVIAN_TIMESTAMP: u64 = 1_796_556_767;
const JOVIAN_GAS_LIMIT: u64 = 210_000_000;
const ISTHMUS_BLOCK: u64 = 42_810_022;
const ISTHMUS_TIMESTAMP: u64 = 1_761_579_058;
const ISTHMUS_GAS_LIMIT: u64 = 50_000_000;
const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const SEQUENCER_FEE_VAULT: Address = address!("0x4200000000000000000000000000000000000011");
const P256_ADDR: Address = address!("0x0000000000000000000000000000000000000100");
const OKB: u64 = 1_000_000_000_000_000_000;
const START_BALANCE: u128 = 1_000 * OKB as u128;
const BASE_FEE: u64 = 20_000_000;
const MAX_FEE: u64 = 30_000_000;
const PRIO_FEE: u64 = 5_000_000;
const GAS_LIMIT: u64 = 1_000_000;

/// `L1Block` storage of Mainnet block 77,787,731: every fee scalar is zero.
const OBSERVED: L1Params = L1Params {
    l1_base_fee: 176_631_838,
    l1_blob_base_fee: 8_281_083,
    base_fee_scalar: 0,
    blob_base_fee_scalar: 0,
    operator_fee_scalar: 0,
    operator_fee_constant: 0,
    da_footprint_gas_scalar: 400,
};
/// The observed L1 fees with non-zero scalars, so the L1 data fee and operator fee are charged.
const DA_PRICED: L1Params = L1Params {
    l1_base_fee: 176_631_838,
    l1_blob_base_fee: 8_281_083,
    base_fee_scalar: 5_227,
    blob_base_fee_scalar: 1_014_213,
    operator_fee_scalar: 3,
    operator_fee_constant: 1_000,
    da_footprint_gas_scalar: 400,
};

const COMPUTE_LOOP_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

/// Accumulates with `ADD`: every iteration hashes the same preimage, so `XOR` over an even
/// number of iterations would store zero whatever the digest is.
const KECCAK_MAPPING_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x60, 0x01, 0x60, 0x00, 0x52, 0x60, 0x02, 0x60, 0x20, 0x52, 0x60,
    0x40, 0x60, 0x00, 0x20, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04, 0x57,
    0x50, 0x60, 0x00, 0x55, 0x00,
];

const AMM_QUOTE_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0x40, 0x5b, 0x63, 0x00, 0x0f, 0x42, 0x40, 0x63, 0x00, 0x1e, 0x84, 0x80, 0x61,
    0x03, 0xe8, 0x61, 0x03, 0xe5, 0x02, 0x80, 0x82, 0x02, 0x90, 0x83, 0x61, 0x03, 0xe8, 0x02, 0x01,
    0x90, 0x04, 0x91, 0x50, 0x50, 0x90, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

const STORE_WORD_CODE: &[u8] = &[0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00];
const STORE_VALUE_CODE: &[u8] = &[0x34, 0x60, 0x00, 0x55, 0x00];
const INIT_1K: &[u8] = &[0x61, 0x04, 0x00, 0x60, 0x00, 0xf3];
/// Forwards calldata to the P-256 precompile and stores the returned word in slot 0
/// (zero if the precompile returns nothing).
const P256_STORE_CODE: &[u8] = &[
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
    /// 0 = Isthmus, 1 = Jovian (the bridge's `spec_id`).
    spec_id: u8,
    l1: L1Params,
    is_create: bool,
    is_deposit: bool,
    to: Address,
    code: &'static [u8],
    input: Vec<u8>,
    value: u64,
    mint: u64,
}

impl WorkloadDef {
    fn spec(&self) -> OpSpecId {
        if self.spec_id == 0 { OpSpecId::ISTHMUS } else { OpSpecId::JOVIAN }
    }

    fn spec_name(&self) -> &'static str {
        if self.spec_id == 0 { "isthmus" } else { "jovian" }
    }

    fn timestamp(&self) -> u64 {
        if self.spec_id == 0 { ISTHMUS_TIMESTAMP } else { JOVIAN_TIMESTAMP }
    }

    fn number(&self) -> u64 {
        if self.spec_id == 0 { ISTHMUS_BLOCK } else { JOVIAN_BLOCK }
    }

    fn block_gas_limit(&self) -> u64 {
        if self.spec_id == 0 { ISTHMUS_GAS_LIMIT } else { JOVIAN_GAS_LIMIT }
    }

    /// EIP-2718 envelope stand-in: the type byte, 100 bytes standing in for the signed
    /// header fields, then the calldata. Mirrors `buildInputs` in bench_xlayer.zig.
    fn envelope(&self) -> Vec<u8> {
        let mut out = vec![if self.is_deposit { 0x7E } else { 0x02 }];
        out.extend_from_slice(&[0xAB; 100]);
        out.extend_from_slice(&self.input);
        out
    }
}

/// Calldata mixing zero runs, counters and high-entropy bytes; mirrors `fillPayload` in bench_xlayer.zig.
fn make_payload(len: usize) -> Vec<u8> {
    let mut out: Vec<u8> = (0..len)
        .map(|i| {
            if i % 32 < 12 {
                0
            } else if i % 64 < 28 {
                ((i / 4) & 0xff) as u8
            } else {
                (i.wrapping_mul(131).wrapping_add(17) & 0xff) as u8
            }
        })
        .collect();
    out[0] = 0x2a;
    out
}

fn load_bridge() -> BenchFn {
    let default_lib = if cfg!(target_os = "macos") {
        "zig-out/lib/libguillotine_xlayer_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_xlayer_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_XLAYER_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine X Layer bridge at {lib_path}; run `zig build bench-chain-xlayer-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen failed");
        let sym = CString::new("gxlayer_bench_tx").unwrap();
        let ptr = libc::dlsym(handle, sym.as_ptr());
        assert!(!ptr.is_null(), "dlsym gxlayer_bench_tx failed");
        std::mem::transmute::<*mut libc::c_void, BenchFn>(ptr)
    }
}

/// `L1Block` slots 1, 3, 7 and 8 as the L1 attributes deposit leaves them.
fn l1_block_slots(l1: &L1Params) -> [(U256, U256); 4] {
    let fee_scalars = (U256::from(l1.base_fee_scalar) << 96) | (U256::from(l1.blob_base_fee_scalar) << 64);
    let operator = (U256::from(l1.da_footprint_gas_scalar) << 96)
        | (U256::from(l1.operator_fee_scalar) << 64)
        | U256::from(l1.operator_fee_constant);
    [
        (U256::from(1), U256::from(l1.l1_base_fee)),
        (U256::from(3), fee_scalars),
        (U256::from(7), U256::from(l1.l1_blob_base_fee)),
        (U256::from(8), operator),
    ]
}

fn build_db(wl: &WorkloadDef, preanalyze: bool) -> CacheDB<EmptyDB> {
    let mut db = CacheDB::<EmptyDB>::default();
    db.insert_account_info(SENDER, AccountInfo { balance: U256::from(START_BALANCE), ..Default::default() });
    db.insert_account_info(L1_BLOCK_CONTRACT, AccountInfo { nonce: 1, ..Default::default() });
    for (slot, value) in l1_block_slots(&wl.l1) {
        db.insert_account_storage(L1_BLOCK_CONTRACT, slot, value).unwrap();
    }
    if !wl.code.is_empty() && !wl.is_create {
        let bc = if preanalyze {
            Bytecode::new_legacy(Bytes::copy_from_slice(wl.code))
        } else {
            Bytecode::new_raw(Bytes::copy_from_slice(wl.code))
        };
        db.insert_account_info(
            wl.to,
            AccountInfo { nonce: 1, code_hash: bc.hash_slow(), code: Some(bc), ..Default::default() },
        );
    }
    db
}

fn make_tx(wl: &WorkloadDef) -> OpTransaction<TxEnv> {
    let kind = if wl.is_create { TxKind::Create } else { TxKind::Call(wl.to) };
    let base = TxEnv::builder()
        .caller(SENDER)
        .kind(kind)
        .value(U256::from(wl.value))
        .data(Bytes::copy_from_slice(&wl.input))
        .gas_limit(GAS_LIMIT)
        .nonce(0);
    if wl.is_deposit {
        return OpTransaction::builder()
            .base(base.gas_price(0).tx_type(Some(0x7E)))
            .enveloped_tx(Some(Bytes::from(wl.envelope())))
            .source_hash(B256::from([0x11u8; 32]))
            .mint(wl.mint as u128)
            .build_fill();
    }
    let base = base
        .gas_price(MAX_FEE as u128)
        .gas_priority_fee(Some(PRIO_FEE as u128))
        .chain_id(Some(CHAIN_ID))
        .tx_type(Some(2));
    let mut tx = OpTransaction::builder().base(base).build_fill();
    tx.enveloped_tx = Some(Bytes::from(wl.envelope()));
    tx
}

fn read_parity(db: &CacheDB<EmptyDB>, wl: &WorkloadDef, res: &ExecutionResult<op_revm::OpHaltReason>) -> Parity {
    let balance = |addr: Address| db.cache.accounts.get(&addr).map(|a| a.info.balance).unwrap_or(U256::ZERO);
    let (success, gas_used) = match res {
        ExecutionResult::Success { gas, .. } => (true, gas.tx_gas_used()),
        ExecutionResult::Revert { gas, .. } => (false, gas.tx_gas_used()),
        ExecutionResult::Halt { gas, .. } => (false, gas.tx_gas_used()),
    };
    Parity {
        success,
        gas_used,
        sender_balance: balance(SENDER),
        sequencer_vault: balance(SEQUENCER_FEE_VAULT),
        base_fee_vault: balance(BASE_FEE_RECIPIENT),
        l1_fee_vault: balance(L1_FEE_RECIPIENT),
        operator_fee_vault: balance(OPERATOR_FEE_RECIPIENT),
        slot0: db
            .cache
            .accounts
            .get(&wl.to)
            .and_then(|a| a.storage.get(&U256::ZERO))
            .copied()
            .unwrap_or(U256::ZERO),
    }
}

fn median(samples: &mut [u64]) -> f64 {
    samples.sort_unstable();
    let n = samples.len();
    if n % 2 == 1 { samples[n / 2] as f64 } else { (samples[n / 2 - 1] + samples[n / 2]) as f64 / 2.0 }
}

const WARMUP: u32 = 24;
const ITERS: u32 = 80;

/// Run `wl` on op-revm. `tuned` selects the persistent, pre-analyzed, pre-loaded configuration.
fn bench_op_revm(wl: &WorkloadDef, tuned: bool) -> (Parity, f64) {
    let base_db = build_db(wl, tuned);
    let mut cfg = CfgEnv::new_with_spec(wl.spec());
    cfg.chain_id = CHAIN_ID;
    let block = BlockEnv {
        number: U256::from(wl.number()),
        beneficiary: SEQUENCER_FEE_VAULT,
        timestamp: U256::from(wl.timestamp()),
        gas_limit: wl.block_gas_limit(),
        basefee: BASE_FEE,
        difficulty: U256::ZERO,
        prevrandao: Some(B256::ZERO),
        ..BlockEnv::default()
    };
    // Tuned: the block's L1 attributes are decoded once. Default: `l2_block` is unset, so
    // op-revm reads them from `L1Block` storage for every transaction.
    let l1_info = if tuned {
        let mut scratch = base_db.clone();
        L1BlockInfo::try_fetch(&mut scratch, U256::from(wl.number()), wl.spec()).unwrap()
    } else {
        L1BlockInfo::default()
    };
    let tx = make_tx(wl);

    let mut persistent = Context::op()
        .with_db(base_db.clone())
        .with_cfg(cfg.clone())
        .with_block(block.clone())
        .with_chain(l1_info.clone())
        .build_op();
    let mut samples = Vec::with_capacity(ITERS as usize);
    let mut last = None;
    for i in 0..(WARMUP + ITERS) {
        let tx = tx.clone();
        // Stop the clock before reading parity or dropping the EVM.
        let (parity, dt) = if tuned {
            persistent.0.ctx.journaled_state.database = base_db.clone();
            let t0 = Instant::now();
            let res = persistent.transact_commit(tx).expect("op-revm transact");
            let dt = t0.elapsed().as_nanos() as u64;
            (read_parity(&persistent.0.ctx.journaled_state.database, wl, &res), dt)
        } else {
            let mut evm = Context::op()
                .with_db(base_db.clone())
                .with_cfg(cfg.clone())
                .with_block(block.clone())
                .with_chain(l1_info.clone())
                .build_op();
            let t0 = Instant::now();
            let res = evm.transact_commit(tx).expect("op-revm transact");
            let dt = t0.elapsed().as_nanos() as u64;
            (read_parity(&evm.0.ctx.journaled_state.database, wl, &res), dt)
        };
        if let Some(prev) = last {
            assert_eq!(prev, parity, "op-revm result changed between iterations on {}", wl.name);
        }
        last = Some(parity);
        if i >= WARMUP {
            samples.push(dt);
        }
    }
    (last.unwrap(), median(&mut samples))
}

fn bench_guillotine(bridge: BenchFn, wl: &WorkloadDef, profile_id: u8) -> (Parity, f64) {
    let envelope = wl.envelope();
    let req = XLayerTxInput {
        profile_id,
        spec_id: wl.spec_id,
        is_create: u8::from(wl.is_create),
        is_deposit: u8::from(wl.is_deposit),
        block_number: wl.number(),
        timestamp: wl.timestamp(),
        block_gas_limit: wl.block_gas_limit(),
        base_fee: BASE_FEE,
        max_fee_per_gas: MAX_FEE,
        max_priority_fee_per_gas: PRIO_FEE,
        gas_limit: GAS_LIMIT,
        value_lo: wl.value,
        mint_lo: wl.mint,
        l1_base_fee: wl.l1.l1_base_fee,
        l1_blob_base_fee: wl.l1.l1_blob_base_fee,
        operator_fee_constant: wl.l1.operator_fee_constant,
        base_fee_scalar: wl.l1.base_fee_scalar,
        blob_base_fee_scalar: wl.l1.blob_base_fee_scalar,
        operator_fee_scalar: wl.l1.operator_fee_scalar,
        da_footprint_gas_scalar: wl.l1.da_footprint_gas_scalar,
        sender: SENDER.0.0,
        to: wl.to.0.0,
        code_ptr: if wl.code.is_empty() { std::ptr::null() } else { wl.code.as_ptr() },
        code_len: wl.code.len(),
        input_ptr: if wl.input.is_empty() { std::ptr::null() } else { wl.input.as_ptr() },
        input_len: wl.input.len(),
        envelope_ptr: envelope.as_ptr(),
        envelope_len: envelope.len(),
        warmup: WARMUP,
        iters: ITERS,
    };
    let mut out = XLayerBenchOutcome::default();
    let rc = unsafe { bridge(&req, &mut out) };
    assert_eq!(rc, 0, "guillotine bridge error rc={rc} on {} profile={profile_id}", wl.name);
    let parity = Parity {
        success: out.success == 1,
        gas_used: out.gas_used,
        sender_balance: U256::from_be_bytes(out.sender_balance),
        sequencer_vault: U256::from_be_bytes(out.sequencer_vault),
        base_fee_vault: U256::from_be_bytes(out.base_fee_vault),
        l1_fee_vault: U256::from_be_bytes(out.l1_fee_vault),
        operator_fee_vault: U256::from_be_bytes(out.operator_fee_vault),
        slot0: U256::from_be_bytes(out.slot0),
    };
    (parity, out.median_ns)
}

fn workloads() -> Vec<WorkloadDef> {
    let p256_vec = hex::decode(P256_VECTOR_HEX).unwrap();
    let call = |name, spec_id, l1, to, code, input: Vec<u8>, value| WorkloadDef {
        name,
        spec_id,
        l1,
        is_create: false,
        is_deposit: false,
        to,
        code,
        input,
        value,
        mint: 0,
    };
    vec![
        call("okb_transfer_fee_vaults", 1, OBSERVED, RECIPIENT, &[], vec![], 1_000_000_000),
        call("compute_loop_200", 1, OBSERVED, CONTRACT, COMPUTE_LOOP_CODE, vec![], 0),
        call("keccak_mapping_slot_64", 1, OBSERVED, CONTRACT, KECCAK_MAPPING_CODE, vec![], 0),
        call("amm_constant_product_64", 1, OBSERVED, CONTRACT, AMM_QUOTE_CODE, vec![], 0),
        call("p256_verify_rip7212", 1, OBSERVED, P256_ADDR, &[], p256_vec.clone(), 0),
        call("p256_verify_stored_result", 1, OBSERVED, CONTRACT, P256_STORE_CODE, p256_vec, 0),
        WorkloadDef {
            name: "okb_deposit_mint_0x7e",
            spec_id: 1,
            l1: OBSERVED,
            is_create: false,
            is_deposit: true,
            to: CONTRACT,
            code: STORE_VALUE_CODE,
            input: vec![],
            value: OKB,
            mint: 3 * OKB,
        },
        call("da_priced_calldata_2k_fastlz", 1, DA_PRICED, CONTRACT, STORE_WORD_CODE, make_payload(2048), 0),
        WorkloadDef {
            name: "da_priced_create_1k_operator_fee",
            spec_id: 1,
            l1: DA_PRICED,
            is_create: true,
            is_deposit: false,
            to: Address::ZERO,
            code: &[],
            input: INIT_1K.to_vec(),
            value: 0,
            mint: 0,
        },
        call("isthmus_da_priced_calldata_2k", 0, DA_PRICED, CONTRACT, STORE_WORD_CODE, make_payload(2048), 0),
    ]
}

fn main() {
    let bridge = load_bridge();

    println!("# Cross-EVM X Layer (`196`, OP Stack Isthmus + Jovian, OKB gas) Benchmark: Guillotine vs op-revm 20.0.0\n");
    println!(
        "| Workload | Spec | Gas | L1 fee (wei) | Operator fee (wei) | op-revm-default (ns) | op-revm-xlayer-tuned (ns) | guillotine-portable (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs op-revm-xlayer-tuned |"
    );
    println!("| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");

    let workloads = workloads();
    for wl in &workloads {
        let (revm_def, revm_def_ns) = bench_op_revm(wl, false);
        let (revm_tuned, revm_tuned_ns) = bench_op_revm(wl, true);
        assert!(revm_def.success, "op-revm-default failed on {}", wl.name);
        assert_eq!(revm_def, revm_tuned, "op-revm configs disagree on {}", wl.name);

        // Isthmus is bridged for the optimized profile only; Jovian for all four.
        let profiles: &[u8] = if wl.spec_id == 0 { &[1] } else { &[0, 1, 2, 3] };
        let mut ns = [f64::NAN; 4];
        for &pid in profiles {
            let (parity, median_ns) = bench_guillotine(bridge, wl, pid);
            // 0-tolerance consensus parity gate: Guillotine vs op-revm.
            assert_eq!(parity, revm_tuned, "parity mismatch on {} profile={pid}", wl.name);
            ns[pid as usize] = median_ns;
        }

        let best_g = ns.iter().copied().filter(|v| !v.is_nan()).fold(f64::INFINITY, f64::min);
        let cell = |v: f64| if v.is_nan() { "n/a".to_string() } else { format!("{v:.0}") };
        println!(
            "| `{}` | {} | {} | {} | {} | {:.0} | {:.0} | {} | {} | {} | {} | **{:.2}x** |",
            wl.name,
            wl.spec_name(),
            revm_tuned.gas_used,
            revm_tuned.l1_fee_vault,
            revm_tuned.operator_fee_vault,
            revm_def_ns,
            revm_tuned_ns,
            cell(ns[0]),
            cell(ns[1]),
            cell(ns[2]),
            cell(ns[3]),
            revm_tuned_ns / best_g,
        );
    }
    println!(
        "\n0-tolerance parity: {}/{} workloads exact on success, gas, sender, SequencerFeeVault, BaseFeeVault, L1FeeVault, OperatorFeeVault and slot 0.",
        workloads.len(),
        workloads.len()
    );
}
