//! Head-to-head in-process World Chain (`480`, OP Stack `jovian`) benchmark:
//! Guillotine (all 7 `EvmProfile`s) vs `op-revm` v20.0.0 in 2 World Chain-tuned configs:
//!
//! - `op-revm-fresh`: state, EVM and the `L1Block` attribute fetch are built inside the
//!   timed region (a node replaying one transaction cold).
//! - `op-revm-tuned`: pre-analyzed state is cloned, the EVM is constructed and the L1
//!   attributes are fetched once per block, all before the timed region.
//!
//! Both read the L1 attributes from the same `L1Block` storage slots Guillotine's host
//! writes. Enforces 0-tolerance wei-for-wei parity on `success`, `gas_used`, the sender
//! balance, the four fee vault balances, storage slot 0 and a per-workload probe slot
//! across EVERY engine and config. The workloads come from the Guillotine bridge
//! (`gwc_workload`), so both sides run byte-identical transactions.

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
        primitives::{Address, B256, Bytes, TxKind, U256},
        state::AccountInfo,
    },
};
use std::{
    env,
    ffi::{CStr, CString},
    hint::black_box,
    path::Path,
    time::Instant,
};

#[cfg(test)]
mod tests;

type Word = [u8; 32];

#[repr(C)]
#[derive(Clone, Copy)]
struct SlotWrite {
    slot: Word,
    value: Word,
}

#[repr(C)]
struct WorkloadDesc {
    name_ptr: *const u8,
    name_len: usize,
    chain_id: u64,
    block_number: u64,
    timestamp: u64,
    block_gas_limit: u64,
    base_fee: u64,
    max_fee_per_gas: u64,
    max_priority_fee_per_gas: u64,
    gas_limit: u64,
    warmup: u32,
    iters: u32,
    is_deposit: u8,
    sender: [u8; 20],
    to: [u8; 20],
    coinbase: [u8; 20],
    l1_block: [u8; 20],
    start_balance: Word,
    value: Word,
    mint: Word,
    probe_slot: Word,
    code_ptr: *const u8,
    code_len: usize,
    input_ptr: *const u8,
    input_len: usize,
    envelope_ptr: *const u8,
    envelope_len: usize,
    seeds_ptr: *const SlotWrite,
    seeds_len: usize,
    l1_slots: [SlotWrite; 4],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct BenchOutcome {
    success: u8,
    gas_used: u64,
    sender_balance: Word,
    sequencer_vault: Word,
    base_vault: Word,
    l1_vault: Word,
    operator_vault: Word,
    slot0: Word,
    probe: Word,
    median_ns: f64,
    p95_ns: f64,
}

type CountFn = unsafe extern "C" fn() -> usize;
type SlugFn = unsafe extern "C" fn(usize, *mut *const u8) -> usize;
type WorkloadFn = unsafe extern "C" fn(usize, *mut WorkloadDesc) -> i32;
type BenchFn = unsafe extern "C" fn(usize, usize, *mut BenchOutcome) -> i32;

struct Bridge {
    workload_count: CountFn,
    profile_count: CountFn,
    profile_slug: SlugFn,
    workload: WorkloadFn,
    bench: BenchFn,
}

/// dlopen `lib_path` as an absolute path, so a bare filename names the file in the current
/// directory instead of triggering a loader search.
fn open_library(lib_path: &str) -> Result<*mut libc::c_void, String> {
    let path = std::path::absolute(lib_path).map_err(|err| format!("cannot resolve {lib_path}: {err}"))?;
    let c_path = CString::new(path.as_os_str().as_encoded_bytes()).expect("library path has no NUL byte");
    let handle = unsafe { libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW) };
    if !handle.is_null() {
        return Ok(handle);
    }
    let detail = unsafe { libc::dlerror() };
    if detail.is_null() {
        return Err("dlopen failed".to_string());
    }
    Err(format!("dlopen failed: {}", unsafe { CStr::from_ptr(detail) }.to_string_lossy()))
}

fn load_bridge() -> Bridge {
    let default_lib = if cfg!(target_os = "macos") {
        "zig-out/lib/libguillotine_worldchain_bench.dylib"
    } else {
        "zig-out/lib/libguillotine_worldchain_bench.so"
    };
    let lib_path = env::var("GUILLOTINE_WORLDCHAIN_LIB").unwrap_or_else(|_| default_lib.to_string());
    assert!(
        Path::new(&lib_path).exists(),
        "Missing Guillotine World Chain bridge at {lib_path}; run `zig build bench-chain-worldchain-bridge -Dcpu=native`"
    );
    unsafe {
        let handle = open_library(&lib_path).unwrap_or_else(|err| panic!("{err}"));
        macro_rules! sym {
            ($name:literal, $ty:ty) => {{
                let c_name = CString::new($name).expect("symbol name has no NUL byte");
                let ptr = libc::dlsym(handle, c_name.as_ptr());
                assert!(!ptr.is_null(), "dlsym {} failed", $name);
                std::mem::transmute::<*mut libc::c_void, $ty>(ptr)
            }};
        }
        Bridge {
            workload_count: sym!("gwc_workload_count", CountFn),
            profile_count: sym!("gwc_profile_count", CountFn),
            profile_slug: sym!("gwc_profile_slug", SlugFn),
            workload: sym!("gwc_workload", WorkloadFn),
            bench: sym!("gwc_bench", BenchFn),
        }
    }
}

/// Owned copy of one bridge workload.
struct Workload {
    name: String,
    chain_id: u64,
    block_number: u64,
    timestamp: u64,
    block_gas_limit: u64,
    base_fee: u64,
    max_fee: u64,
    max_priority_fee: u64,
    gas_limit: u64,
    warmup: usize,
    iters: usize,
    is_deposit: bool,
    sender: Address,
    to: Address,
    coinbase: Address,
    l1_block: Address,
    start_balance: U256,
    value: U256,
    mint: u128,
    probe_slot: U256,
    code: Vec<u8>,
    input: Vec<u8>,
    envelope: Vec<u8>,
    seeds: Vec<(U256, U256)>,
    l1_slots: Vec<(U256, U256)>,
}

unsafe fn bytes_of(ptr: *const u8, len: usize) -> Vec<u8> {
    if ptr.is_null() || len == 0 { Vec::new() } else { unsafe { std::slice::from_raw_parts(ptr, len).to_vec() } }
}

fn read_workload(bridge: &Bridge, index: usize) -> Workload {
    let mut desc = std::mem::MaybeUninit::<WorkloadDesc>::zeroed();
    let rc = unsafe { (bridge.workload)(index, desc.as_mut_ptr()) };
    assert_eq!(rc, 0, "gwc_workload({index}) failed");
    let d = unsafe { desc.assume_init() };
    let word = |w: Word| U256::from_be_bytes(w);
    let seeds = if d.seeds_ptr.is_null() {
        Vec::new()
    } else {
        unsafe { std::slice::from_raw_parts(d.seeds_ptr, d.seeds_len) }
            .iter()
            .map(|s| (word(s.slot), word(s.value)))
            .collect()
    };
    Workload {
        name: String::from_utf8(unsafe { bytes_of(d.name_ptr, d.name_len) }).expect("workload name is UTF-8"),
        chain_id: d.chain_id,
        block_number: d.block_number,
        timestamp: d.timestamp,
        block_gas_limit: d.block_gas_limit,
        base_fee: d.base_fee,
        max_fee: d.max_fee_per_gas,
        max_priority_fee: d.max_priority_fee_per_gas,
        gas_limit: d.gas_limit,
        warmup: d.warmup as usize,
        iters: d.iters as usize,
        is_deposit: d.is_deposit != 0,
        sender: Address::from(d.sender),
        to: Address::from(d.to),
        coinbase: Address::from(d.coinbase),
        l1_block: Address::from(d.l1_block),
        start_balance: word(d.start_balance),
        value: word(d.value),
        mint: u128::try_from(word(d.mint)).expect("deposit mint fits in u128"),
        probe_slot: word(d.probe_slot),
        code: unsafe { bytes_of(d.code_ptr, d.code_len) },
        input: unsafe { bytes_of(d.input_ptr, d.input_len) },
        envelope: unsafe { bytes_of(d.envelope_ptr, d.envelope_len) },
        seeds,
        l1_slots: d.l1_slots.iter().map(|s| (word(s.slot), word(s.value))).collect(),
    }
}

/// Pre-state: funded sender, the target's code and storage, and `L1Block` storage.
fn build_db(wl: &Workload) -> CacheDB<EmptyDB> {
    let mut db = CacheDB::<EmptyDB>::default();
    db.insert_account_info(wl.sender, AccountInfo { balance: wl.start_balance, ..AccountInfo::default() });
    if !wl.code.is_empty() {
        let code = Bytecode::new_legacy(Bytes::from(wl.code.clone()));
        let info = AccountInfo { nonce: 1, code_hash: code.hash_slow(), code: Some(code), ..AccountInfo::default() };
        db.insert_account_info(wl.to, info);
        for (slot, value) in &wl.seeds {
            db.insert_account_storage(wl.to, *slot, *value).expect("seed target storage");
        }
    }
    db.insert_account_info(wl.l1_block, AccountInfo { nonce: 1, ..AccountInfo::default() });
    for (slot, value) in &wl.l1_slots {
        db.insert_account_storage(wl.l1_block, *slot, *value).expect("seed L1Block storage");
    }
    db
}

fn cfg_env(wl: &Workload) -> CfgEnv<OpSpecId> {
    let mut cfg = CfgEnv::new_with_spec(OpSpecId::JOVIAN);
    cfg.chain_id = wl.chain_id;
    cfg
}

fn block_env(wl: &Workload) -> BlockEnv {
    BlockEnv {
        number: U256::from(wl.block_number),
        beneficiary: wl.coinbase,
        timestamp: U256::from(wl.timestamp),
        gas_limit: wl.block_gas_limit,
        basefee: wl.base_fee,
        difficulty: U256::ZERO,
        prevrandao: Some(B256::ZERO),
        ..BlockEnv::default()
    }
}

fn op_tx(wl: &Workload) -> OpTransaction<TxEnv> {
    let base = TxEnv::builder()
        .caller(wl.sender)
        .kind(TxKind::Call(wl.to))
        .value(wl.value)
        .data(Bytes::from(wl.input.clone()))
        .gas_limit(wl.gas_limit)
        .nonce(0);
    if wl.is_deposit {
        let base = base.gas_price(0).tx_type(Some(0x7E));
        return OpTransaction::builder()
            .base(base)
            .enveloped_tx(Some(Bytes::from(wl.envelope.clone())))
            .source_hash(B256::from([0x11u8; 32]))
            .mint(wl.mint)
            .build_fill();
    }
    let base = base
        .gas_price(u128::from(wl.max_fee))
        .gas_priority_fee(Some(u128::from(wl.max_priority_fee)))
        .chain_id(Some(wl.chain_id))
        .tx_type(Some(2));
    let mut tx = OpTransaction::builder().base(base).build_fill();
    tx.enveloped_tx = Some(Bytes::from(wl.envelope.clone()));
    tx
}

/// Post-transaction facts every engine must agree on.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Digest {
    success: bool,
    gas_used: u64,
    sender_balance: U256,
    sequencer_vault: U256,
    base_vault: U256,
    l1_vault: U256,
    operator_vault: U256,
    slot0: U256,
    probe: U256,
}

impl Digest {
    fn from_outcome(out: &BenchOutcome) -> Self {
        let word = |w: Word| U256::from_be_bytes(w);
        Self {
            success: out.success != 0,
            gas_used: out.gas_used,
            sender_balance: word(out.sender_balance),
            sequencer_vault: word(out.sequencer_vault),
            base_vault: word(out.base_vault),
            l1_vault: word(out.l1_vault),
            operator_vault: word(out.operator_vault),
            slot0: word(out.slot0),
            probe: word(out.probe),
        }
    }
}

/// Execute `tx` on op-revm over `db` with L1 attributes `l1_info`
/// (`L1BlockInfo::default()` makes op-revm fetch them from `L1Block` storage).
fn execute(wl: &Workload, db: CacheDB<EmptyDB>, l1_info: L1BlockInfo, tx: OpTransaction<TxEnv>) -> Digest {
    let mut evm =
        Context::op().with_db(db).with_cfg(cfg_env(wl)).with_block(block_env(wl)).with_chain(l1_info).build_op();
    let result = evm.transact_commit(tx).unwrap_or_else(|err| panic!("op-revm rejected {}: {err:?}", wl.name));
    digest_of(wl, &result, &evm.0.ctx.journaled_state.database)
}

/// Post-transaction facts from `result` and the committed `db`.
fn digest_of<H>(wl: &Workload, result: &ExecutionResult<H>, db: &CacheDB<EmptyDB>) -> Digest {
    let (success, gas_used) = match result {
        ExecutionResult::Success { gas, .. } => (true, gas.tx_gas_used()),
        ExecutionResult::Revert { gas, .. } => (false, gas.tx_gas_used()),
        ExecutionResult::Halt { gas, .. } => (false, gas.tx_gas_used()),
    };
    let accounts = &db.cache.accounts;
    let balance = |addr: Address| accounts.get(&addr).map(|a| a.info.balance).unwrap_or(U256::ZERO);
    let storage = |slot: U256| {
        accounts.get(&wl.to).and_then(|a| a.storage.get(&slot)).copied().unwrap_or(U256::ZERO)
    };
    Digest {
        success,
        gas_used,
        sender_balance: balance(wl.sender),
        sequencer_vault: balance(wl.coinbase),
        base_vault: balance(BASE_FEE_RECIPIENT),
        l1_vault: balance(L1_FEE_RECIPIENT),
        operator_vault: balance(OPERATOR_FEE_RECIPIENT),
        slot0: storage(U256::ZERO),
        probe: storage(wl.probe_slot),
    }
}

/// L1 attributes fetched once from `L1Block` storage, as a block executor does.
fn fetch_l1_info(wl: &Workload) -> L1BlockInfo {
    let mut db = build_db(wl);
    L1BlockInfo::try_fetch(&mut db, U256::from(wl.block_number), OpSpecId::JOVIAN)
        .unwrap_or_else(|err| panic!("L1Block fetch failed on {}: {err:?}", wl.name))
}

fn median(mut samples: Vec<u64>) -> f64 {
    samples.sort_unstable();
    let n = samples.len();
    if n % 2 == 1 { samples[n / 2] as f64 } else { (samples[n / 2 - 1] + samples[n / 2]) as f64 / 2.0 }
}

/// `op-revm-fresh`: everything, including the per-transaction L1 attribute fetch, is timed.
fn bench_fresh(wl: &Workload) -> (Digest, f64) {
    let tx = op_tx(wl);
    let mut digest = execute(wl, build_db(wl), L1BlockInfo::default(), tx.clone());
    let mut samples = Vec::with_capacity(wl.iters);
    for i in 0..wl.warmup + wl.iters {
        let t0 = Instant::now();
        digest = black_box(execute(wl, build_db(wl), L1BlockInfo::default(), tx.clone()));
        if i >= wl.warmup {
            samples.push(t0.elapsed().as_nanos() as u64);
        }
    }
    (digest, median(samples))
}

/// Time one `op-revm-tuned` transaction and check that the timed run itself produced `expected`.
fn timed_run(
    wl: &Workload,
    db: CacheDB<EmptyDB>,
    cfg: CfgEnv<OpSpecId>,
    block: BlockEnv,
    l1_info: L1BlockInfo,
    tx: OpTransaction<TxEnv>,
    expected: &Digest,
) -> u64 {
    let mut evm = Context::op().with_db(db).with_cfg(cfg).with_block(block).with_chain(l1_info).build_op();
    let t0 = Instant::now();
    let result = black_box(evm.transact_commit(tx));
    let dt = t0.elapsed().as_nanos() as u64;
    let result = result.unwrap_or_else(|err| panic!("op-revm-tuned rejected {}: {err:?}", wl.name));
    let actual = digest_of(wl, &result, &evm.0.ctx.journaled_state.database);
    assert_eq!(&actual, expected, "op-revm-tuned timed run diverged on {}", wl.name);
    dt
}

/// `op-revm-tuned`: pre-built state, EVM and L1 attributes; only the transaction is timed.
fn bench_tuned(wl: &Workload) -> (Digest, f64) {
    let tx = op_tx(wl);
    let template = build_db(wl);
    let l1_info = fetch_l1_info(wl);
    let cfg = cfg_env(wl);
    let block = block_env(wl);
    let digest = execute(wl, template.clone(), l1_info.clone(), tx.clone());
    let mut samples = Vec::with_capacity(wl.iters);
    for i in 0..wl.warmup + wl.iters {
        let dt = timed_run(wl, template.clone(), cfg.clone(), block.clone(), l1_info.clone(), tx.clone(), &digest);
        if i >= wl.warmup {
            samples.push(dt);
        }
    }
    (digest, median(samples))
}

/// Profiles the bridge must enumerate (see the module docs).
const PROFILE_COUNT: usize = 7;

/// Reject a bridge enumeration that would skip comparisons yet still report parity.
fn check_counts(workloads: usize, profiles: usize) -> Result<(), String> {
    if workloads == 0 {
        return Err("bridge reports no workloads; nothing to compare".to_string());
    }
    if profiles != PROFILE_COUNT {
        return Err(format!("bridge reports {profiles} profiles, expected {PROFILE_COUNT}"));
    }
    Ok(())
}

fn main() {
    let bridge = load_bridge();
    let workload_count = unsafe { (bridge.workload_count)() };
    let profile_count = unsafe { (bridge.profile_count)() };
    check_counts(workload_count, profile_count).unwrap_or_else(|err| panic!("{err}"));
    let slugs: Vec<String> = (0..profile_count)
        .map(|id| {
            let mut ptr: *const u8 = std::ptr::null();
            let len = unsafe { (bridge.profile_slug)(id, &mut ptr) };
            String::from_utf8(unsafe { bytes_of(ptr, len) }).expect("profile slug is UTF-8")
        })
        .collect();

    println!("# Cross-EVM World Chain (`480`, OP Stack `jovian`) Benchmark: Guillotine vs op-revm\n");
    print!("| Workload | Gas | op-revm-fresh (ns) | op-revm-tuned (ns) |");
    for slug in &slugs {
        print!(" guillotine-{slug} (ns) |");
    }
    println!(" Best Guillotine vs op-revm-tuned |");
    println!("| :--- | ---: | ---: | ---: |{} ---: |", " ---: |".repeat(profile_count));

    let mut checks = 0usize;
    for index in 0..workload_count {
        let wl = read_workload(&bridge, index);
        let (fresh, fresh_ns) = bench_fresh(&wl);
        let (tuned, tuned_ns) = bench_tuned(&wl);
        assert!(tuned.success, "op-revm failed {}", wl.name);
        // 0-tolerance parity gate between the two op-revm configs.
        assert_eq!(fresh, tuned, "op-revm config mismatch on {}", wl.name);

        let mut best_ns = f64::INFINITY;
        let mut cells = String::new();
        for (profile_id, slug) in slugs.iter().enumerate() {
            let mut out = std::mem::MaybeUninit::<BenchOutcome>::zeroed();
            let rc = unsafe { (bridge.bench)(profile_id, index, out.as_mut_ptr()) };
            assert_eq!(rc, 0, "guillotine bridge error rc={rc} on {} profile {slug}", wl.name);
            let out = unsafe { out.assume_init() };
            // 0-tolerance consensus parity gate: Guillotine vs op-revm.
            assert_eq!(Digest::from_outcome(&out), tuned, "parity mismatch on {} profile {slug}", wl.name);
            checks += 1;
            best_ns = best_ns.min(out.median_ns);
            cells.push_str(&format!(" {:.0} |", out.median_ns));
        }
        println!(
            "| `{}` | {} | {:.0} | {:.0} |{} **{:.2}x** |",
            wl.name,
            tuned.gas_used,
            fresh_ns,
            tuned_ns,
            cells,
            tuned_ns / best_ns,
        );
    }
    println!(
        "\n0-tolerance parity: {checks}/{checks} Guillotine runs ({workload_count} workloads x {profile_count} profiles) \
         match op-revm-fresh and op-revm-tuned on success, gas, sender, four fee vaults, slot 0 and probe slot."
    );
}
