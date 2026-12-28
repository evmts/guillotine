//! Head-to-head in-process Ink (`57073`, OP Stack Isthmus + Jovian) benchmark:
//! Guillotine (4 profiles: portable, optimized, keccak-cached, jit-aggressive)
//! vs `op-revm` 20.0.0 in 2 configurations:
//! - `op-revm-default`: fresh EVM per transaction, raw bytecode, `L1BlockInfo` fetched
//!   from `L1Block` storage on every transaction.
//! - `op-revm-ink-tuned`: one persistent EVM for the block, pre-analyzed bytecode, and the
//!   block's `L1BlockInfo` loaded once.
//!
//! op-revm samples cover transaction execution, commit and the parity read. EVM construction,
//! database cloning and teardown are excluded in both configurations.
//!
//! Enforces 0-tolerance wei-for-wei parity on `success`, `gas_used`, the sender balance,
//! the four fee vaults (`SequencerFeeVault`, `BaseFeeVault`, `L1FeeVault`,
//! `OperatorFeeVault`) and storage slot 0 across EVERY engine and config.
//!
//! Not compared, because the bridge outcome does not carry them: return data, the recipient
//! balance, and the created account's address and code.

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

#[repr(C)]
struct InkTxInput {
    profile_id: u8,
    spec_id: u8,
    is_create: u8,
    is_deposit: u8,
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
struct InkBenchOutcome {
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

type BenchFn = unsafe extern "C" fn(*const InkTxInput, *mut InkBenchOutcome) -> i32;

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

const CHAIN_ID: u64 = 57_073;
const GENESIS_TIME: u64 = 1_733_498_411;
const ISTHMUS_TIME: u64 = 1_746_806_401;
const JOVIAN_TIME: u64 = 1_764_691_201;
const SENDER: Address = address!("0x00000000000000000000000000000000000a11ce");
const RECIPIENT: Address = address!("0x0000000000000000000000000000000000000b0b");
const CONTRACT: Address = address!("0x000000000000000000000000000000000000c0de");
const SEQUENCER_FEE_VAULT: Address = address!("0x4200000000000000000000000000000000000011");
const P256_ADDR: Address = address!("0x0000000000000000000000000000000000000100");
const START_BALANCE: u128 = 1_000_000_000_000_000_000_000;
const BASE_FEE: u64 = 1_000_000;
const MAX_FEE: u64 = 2_000_000;
const PRIO_FEE: u64 = 500_000;
// Ink genesis SystemConfig fee scalars (superchain-registry) with a nonzero operator fee.
const L1_BASE_FEE: u64 = 30_000_000_000;
const BASE_FEE_SCALAR: u32 = 1_368;
const L1_BLOB_BASE_FEE: u64 = 2_000_000_000;
const BLOB_BASE_FEE_SCALAR: u32 = 810_949;
const OPERATOR_FEE_SCALAR: u32 = 3;
const OPERATOR_FEE_CONSTANT: u64 = 1_000;
const DA_FOOTPRINT_GAS_SCALAR: u32 = 400;
const ETHER: u64 = 1_000_000_000_000_000_000;

const COMPUTE_LOOP_CODE: &[u8] = &[
    0x60, 0x00, 0x60, 0xc8, 0x5b, 0x80, 0x91, 0x01, 0x90, 0x60, 0x01, 0x90, 0x03, 0x80, 0x60, 0x04,
    0x57, 0x50, 0x60, 0x00, 0x55, 0x00,
];

/// XORs `keccak256(key ++ 2)` for keys 64 down to 1 and stores the result in slot 0. The keys
/// must differ: an even number of identical digests would cancel to zero.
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

const STORE_WORD_CODE: &[u8] = &[0x60, 0x00, 0x35, 0x60, 0x00, 0x55, 0x00];
const STORE_VALUE_CODE: &[u8] = &[0x34, 0x60, 0x00, 0x55, 0x00];
const INIT_1K: &[u8] = &[0x61, 0x04, 0x00, 0x60, 0x00, 0xf3];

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
    is_create: bool,
    is_deposit: bool,
    to: Address,
    code: &'static [u8],
    input: Vec<u8>,
    value: u64,
    mint: u64,
    warmup: u32,
    iters: u32,
}

impl WorkloadDef {
    fn spec(&self) -> OpSpecId {
        if self.spec_id == 0 { OpSpecId::ISTHMUS } else { OpSpecId::JOVIAN }
    }

    fn spec_name(&self) -> &'static str {
        if self.spec_id == 0 { "isthmus" } else { "jovian" }
    }

    fn timestamp(&self) -> u64 {
        (if self.spec_id == 0 { ISTHMUS_TIME } else { JOVIAN_TIME }) + 86_400
    }

    fn number(&self) -> u64 {
        self.timestamp() - GENESIS_TIME
    }

    /// EIP-2718 envelope stand-in: the type byte followed by the transaction body.
    fn envelope(&self) -> Vec<u8> {
        if self.is_deposit {
            let mut out = vec![0x7E];
            out.extend_from_slice(&[0x11; 64]);
            return out;
        }
        let mut out = vec![0x02];
        if self.input.is_empty() || self.is_create {
            out.extend_from_slice(&[0xAB; 120]);
        } else {
            out.extend_from_slice(&self.input);
        }
        out
    }
}

/// Calldata mixing zero runs, counters and high-entropy bytes; mirrors `fillPayload` in bench_ink.zig.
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
        "zig-out/lib/libguillotine_ink_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_ink_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_INK_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine Ink bridge at {lib_path}; run `zig build bench-chain-ink-bridge -Dcpu=native`"
    );
    let c_path = CString::new(lib_path).unwrap();
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(!handle.is_null(), "dlopen failed");
        let sym = CString::new("gink_bench_tx").unwrap();
        let ptr = libc::dlsym(handle, sym.as_ptr());
        assert!(!ptr.is_null(), "dlsym gink_bench_tx failed");
        std::mem::transmute::<*mut libc::c_void, BenchFn>(ptr)
    }
}

/// `L1Block` slots 1, 3, 7 and 8 as the L1 attributes deposit leaves them.
fn l1_block_slots() -> [(U256, U256); 4] {
    let fee_scalars = (U256::from(BASE_FEE_SCALAR) << 96) | (U256::from(BLOB_BASE_FEE_SCALAR) << 64);
    let operator = (U256::from(DA_FOOTPRINT_GAS_SCALAR) << 96)
        | (U256::from(OPERATOR_FEE_SCALAR) << 64)
        | U256::from(OPERATOR_FEE_CONSTANT);
    [
        (U256::from(1), U256::from(L1_BASE_FEE)),
        (U256::from(3), fee_scalars),
        (U256::from(7), U256::from(L1_BLOB_BASE_FEE)),
        (U256::from(8), operator),
    ]
}

fn build_db(wl: &WorkloadDef, preanalyze: bool) -> CacheDB<EmptyDB> {
    let mut db = CacheDB::<EmptyDB>::default();
    db.insert_account_info(SENDER, AccountInfo { balance: U256::from(START_BALANCE), ..Default::default() });
    db.insert_account_info(L1_BLOCK_CONTRACT, AccountInfo { nonce: 1, ..Default::default() });
    for (slot, value) in l1_block_slots() {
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
        .gas_limit(1_000_000)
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

/// Run `run` on `state` and return its result with the elapsed nanoseconds. `state` is only
/// borrowed, so its teardown is never part of the sample.
fn timed<S, T>(state: &mut S, run: impl FnOnce(&mut S) -> T) -> (T, u64) {
    let t0 = Instant::now();
    let out = run(state);
    (out, t0.elapsed().as_nanos() as u64)
}

/// Run `wl` on op-revm. `tuned` selects the persistent, pre-analyzed, pre-loaded configuration.
fn bench_op_revm(wl: &WorkloadDef, tuned: bool) -> (Parity, f64) {
    let base_db = build_db(wl, tuned);
    let mut cfg = CfgEnv::new_with_spec(wl.spec());
    cfg.chain_id = CHAIN_ID;
    let block = BlockEnv {
        number: U256::from(wl.number()),
        beneficiary: SEQUENCER_FEE_VAULT,
        timestamp: U256::from(wl.timestamp()),
        gas_limit: 30_000_000,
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
    let mut samples = Vec::with_capacity(wl.iters as usize);
    let mut last = None;
    for i in 0..(wl.warmup + wl.iters) {
        let tx = tx.clone();
        let (parity, dt) = if tuned {
            persistent.0.ctx.journaled_state.database = base_db.clone();
            timed(&mut persistent, |evm| {
                let res = evm.transact_commit(tx).expect("op-revm transact");
                read_parity(&evm.0.ctx.journaled_state.database, wl, &res)
            })
        } else {
            let mut evm = Context::op()
                .with_db(base_db.clone())
                .with_cfg(cfg.clone())
                .with_block(block.clone())
                .with_chain(l1_info.clone())
                .build_op();
            timed(&mut evm, |evm| {
                let res = evm.transact_commit(tx).expect("op-revm transact");
                read_parity(&evm.0.ctx.journaled_state.database, wl, &res)
            })
        };
        if let Some(prev) = last {
            assert_eq!(prev, parity, "op-revm result changed between iterations on {}", wl.name);
        }
        last = Some(parity);
        if i >= wl.warmup {
            samples.push(dt);
        }
    }
    (last.unwrap(), median(&mut samples))
}

fn bench_guillotine(bridge: BenchFn, wl: &WorkloadDef, profile_id: u8) -> (Parity, f64) {
    let envelope = wl.envelope();
    let req = InkTxInput {
        profile_id,
        spec_id: wl.spec_id,
        is_create: u8::from(wl.is_create),
        is_deposit: u8::from(wl.is_deposit),
        base_fee: BASE_FEE,
        max_fee_per_gas: MAX_FEE,
        max_priority_fee_per_gas: PRIO_FEE,
        gas_limit: 1_000_000,
        value_lo: wl.value,
        mint_lo: wl.mint,
        l1_base_fee: L1_BASE_FEE,
        l1_blob_base_fee: L1_BLOB_BASE_FEE,
        operator_fee_constant: OPERATOR_FEE_CONSTANT,
        base_fee_scalar: BASE_FEE_SCALAR,
        blob_base_fee_scalar: BLOB_BASE_FEE_SCALAR,
        operator_fee_scalar: OPERATOR_FEE_SCALAR,
        da_footprint_gas_scalar: DA_FOOTPRINT_GAS_SCALAR,
        sender: SENDER.0.0,
        to: wl.to.0.0,
        code_ptr: if wl.code.is_empty() { std::ptr::null() } else { wl.code.as_ptr() },
        code_len: wl.code.len(),
        input_ptr: if wl.input.is_empty() { std::ptr::null() } else { wl.input.as_ptr() },
        input_len: wl.input.len(),
        envelope_ptr: envelope.as_ptr(),
        envelope_len: envelope.len(),
        warmup: wl.warmup,
        iters: wl.iters,
    };
    let mut out = InkBenchOutcome::default();
    let rc = unsafe { bridge(&req, &mut out) };
    assert_eq!(rc, 0, "guillotine bridge error rc={rc} on {} profile={profile_id}", wl.name);
    let parity = Parity {
        success: out.success != 0,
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
    let p256 = hex::decode(P256_VECTOR_HEX).unwrap();
    let call = |name, spec_id, to, code: &'static [u8], input: Vec<u8>, value| WorkloadDef {
        name,
        spec_id,
        is_create: false,
        is_deposit: false,
        to,
        code,
        input,
        value,
        mint: 0,
        warmup: 24,
        iters: 80,
    };
    let mut list = vec![
        call("eth_transfer_four_vaults", 1, RECIPIENT, &[], vec![], 1_000_000_000),
        call("compute_loop_200", 1, CONTRACT, COMPUTE_LOOP_CODE, vec![], 0),
        call("keccak_mapping_slot_64", 1, CONTRACT, KECCAK_MAPPING_CODE, vec![], 0),
        call("amm_constant_product_64", 1, CONTRACT, AMM_QUOTE_CODE, vec![], 0),
        call("p256_verify_rip7212", 1, P256_ADDR, &[], p256, 0),
        call("calldata_1k_fastlz_l1_fee", 1, CONTRACT, STORE_WORD_CODE, make_payload(1024), 0),
    ];
    let mut deposit = call("deposit_mint_call_0x7e", 1, CONTRACT, STORE_VALUE_CODE, vec![], ETHER);
    deposit.is_deposit = true;
    deposit.mint = 5 * ETHER;
    list.push(deposit);
    let mut create = call("create_deploy_1kib", 1, Address::ZERO, &[], INIT_1K.to_vec(), 0);
    create.is_create = true;
    list.push(create);
    // Isthmus prices the operator fee per million gas instead of x100.
    list.push(call("eth_transfer_four_vaults", 0, RECIPIENT, &[], vec![], 1_000_000_000));
    list.push(call("compute_loop_200", 0, CONTRACT, COMPUTE_LOOP_CODE, vec![], 0));
    list
}

fn main() {
    let bridge = load_bridge();
    let workloads = workloads();

    println!("# Cross-EVM Ink (`57073`, OP Stack `isthmus` + `jovian`) Benchmark: Guillotine vs op-revm 20.0.0\n");
    println!(
        "| Workload | Spec | Gas | L1 fee (wei) | Operator fee (wei) | op-revm-default (ns) | op-revm-ink-tuned (ns) | guillotine-portable (ns) | guillotine-opt (ns) | guillotine-keccak (ns) | guillotine-jit (ns) | Best Guillotine vs op-revm-ink-tuned |"
    );
    println!("| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");

    for wl in &workloads {
        let (default_parity, default_ns) = bench_op_revm(wl, false);
        let (tuned_parity, tuned_ns) = bench_op_revm(wl, true);
        assert!(tuned_parity.success, "op-revm failed on {} ({})", wl.name, wl.spec_name());
        assert_eq!(default_parity, tuned_parity, "op-revm default vs ink-tuned mismatch on {}", wl.name);

        let mut guillotine_ns = [0f64; 4];
        for (pid, ns) in guillotine_ns.iter_mut().enumerate() {
            let (parity, median_ns) = bench_guillotine(bridge, wl, pid as u8);
            // 0-tolerance consensus parity gate: Guillotine vs op-revm.
            assert_eq!(
                parity,
                tuned_parity,
                "PARITY MISMATCH on {} ({}) profile {pid}",
                wl.name,
                wl.spec_name()
            );
            *ns = median_ns;
        }

        let best = guillotine_ns.iter().copied().fold(f64::INFINITY, f64::min);
        println!(
            "| `{}` | {} | {} | {} | {} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | {:.0} | **{:.2}x** |",
            wl.name,
            wl.spec_name(),
            tuned_parity.gas_used,
            tuned_parity.l1_fee_vault,
            tuned_parity.operator_fee_vault,
            default_ns,
            tuned_ns,
            guillotine_ns[0],
            guillotine_ns[1],
            guillotine_ns[2],
            guillotine_ns[3],
            tuned_ns / best,
        );
    }
    println!(
        "\n0-tolerance parity: {}/{} workloads x 4 Guillotine profiles x 2 op-revm configs exact match (success, gas, sender balance, four fee vaults, slot 0).",
        workloads.len(),
        workloads.len()
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use op_revm::revm::primitives::keccak256;
    use std::cell::Cell;

    #[test]
    fn keccak_mapping_stores_xor_of_distinct_digests() {
        let mut wl = workloads().into_iter().find(|wl| wl.name == "keccak_mapping_slot_64").unwrap();
        wl.warmup = 0;
        wl.iters = 1;
        let mut expected = U256::ZERO;
        for key in 1u8..=64 {
            let mut preimage = [0u8; 64];
            preimage[31] = key;
            preimage[63] = 2;
            expected ^= U256::from_be_bytes(keccak256(preimage).0);
        }
        assert_ne!(expected, U256::ZERO);
        for tuned in [false, true] {
            let (parity, _) = bench_op_revm(&wl, tuned);
            assert!(parity.success);
            assert_eq!(parity.slot0, expected, "tuned={tuned}");
        }
    }

    struct DropRecorder<'a>(&'a Cell<bool>);

    impl Drop for DropRecorder<'_> {
        fn drop(&mut self) {
            self.0.set(true);
        }
    }

    #[test]
    fn timed_leaves_state_teardown_outside_the_sample() {
        let dropped = Cell::new(false);
        let mut state = DropRecorder(&dropped);
        let (dropped_in_run, _) = timed(&mut state, |state| state.0.get());
        assert!(!dropped_in_run);
        assert!(!dropped.get());
        drop(state);
        assert!(dropped.get());
    }
}
