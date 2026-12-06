//! Compare Prague EVM execution with identical Cronos gas billing and fee settlement.

use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::{Address, B256, Bytes, TxKind, U256, address, hardfork::SpecId, keccak256},
    state::AccountInfo,
};
use std::{
    env,
    ffi::{CStr, CString, c_char, c_void},
    time::Instant,
};

const SENDER: Address = address!("00000000000000000000000000000000000a11ce");
const TARGET: Address = address!("000000000000000000000000000000000000c0de");
const PROPOSER: Address = address!("000000000000000000000000000000000000b10c");
const COLLECTOR: Address = address!("f1829676db577682e944fc3493d451b67ff3e29f");
const INITIAL: u128 = 1_000_000_000_000_000_000_000;
const BASE: u64 = 375_000_000_000;
const TIP: u64 = 2_000_000_000;
const WARMUP: usize = 32;
const ITERATIONS: usize = 160;

#[repr(C)]
struct Fixture {
    name: *const c_char,
    code: *const u8,
    code_len: usize,
    input: *const u8,
    input_len: usize,
    gas_limit: u64,
    value: u64,
    starting_slot: u64,
}

#[repr(C)]
#[derive(Default, Debug, PartialEq, Eq)]
struct State {
    success: u8,
    gas_used: u64,
    sender_nonce: u64,
    base_paid: [u8; 32],
    tip_paid: [u8; 32],
    sender_balance: [u8; 32],
    target_balance: [u8; 32],
    collector_balance: [u8; 32],
    proposer_balance: [u8; 32],
    slot: [u8; 32],
    output_hash: [u8; 32],
}

#[repr(C)]
#[derive(Default)]
struct ResultRow {
    state: State,
    median_ns: f64,
}

type GetFixture = unsafe extern "C" fn(usize) -> *const Fixture;
type RunBenchmark = unsafe extern "C" fn(usize, u8, *mut ResultRow) -> i32;

struct Bridge(*mut c_void);

impl Bridge {
    fn open() -> Result<Self, Box<dyn std::error::Error>> {
        let suffix = if cfg!(target_os = "macos") {
            "dylib"
        } else {
            "so"
        };
        let path = env::var("GUILLOTINE_CRONOS_LIB")
            .unwrap_or_else(|_| format!("zig-out/lib/libguillotine_cronos_bench.{suffix}"));
        let path = CString::new(path)?;
        // The shared object stays open until all borrowed fixtures and calls finish.
        let handle = unsafe { libc::dlopen(path.as_ptr(), libc::RTLD_NOW) };
        if handle.is_null() {
            return Err(dlerror());
        }
        Ok(Self(handle))
    }

    fn symbol(&self, name: &CStr) -> Result<*mut c_void, Box<dyn std::error::Error>> {
        let ptr = unsafe { libc::dlsym(self.0, name.as_ptr()) };
        if ptr.is_null() {
            return Err(dlerror());
        }
        Ok(ptr)
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        unsafe { libc::dlclose(self.0) };
    }
}

fn dlerror() -> Box<dyn std::error::Error> {
    let error = unsafe { libc::dlerror() };
    if error.is_null() {
        return "Cronos bridge symbol unavailable".into();
    }
    unsafe { CStr::from_ptr(error) }
        .to_string_lossy()
        .into_owned()
        .into()
}

fn balance(db: &CacheDB<EmptyDB>, address: Address) -> [u8; 32] {
    db.cache
        .accounts
        .get(&address)
        .map_or(U256::ZERO, |a| a.info.balance)
        .to_be_bytes()
}

fn compare_revm(fixture: &Fixture, name: &str) -> Result<ResultRow, Box<dyn std::error::Error>> {
    let mut db = CacheDB::new(EmptyDB::default());
    db.insert_account_info(
        SENDER,
        AccountInfo {
            balance: U256::from(INITIAL),
            ..Default::default()
        },
    );
    if fixture.code_len != 0 {
        // Code and calldata come from static Zig arrays exposed by gcronos_fixture.
        let code = unsafe { std::slice::from_raw_parts(fixture.code, fixture.code_len) };
        let code = Bytecode::new_legacy(Bytes::copy_from_slice(code));
        db.insert_account_info(
            TARGET,
            AccountInfo {
                nonce: 1,
                code_hash: code.hash_slow(),
                code: Some(code),
                ..Default::default()
            },
        );
    }
    if fixture.starting_slot != 0 {
        db.insert_account_storage(TARGET, U256::ZERO, U256::from(fixture.starting_slot))?;
    }

    let mut cfg = CfgEnv::new_with_spec(SpecId::PRAGUE);
    cfg.chain_id = 25;
    let block = BlockEnv {
        number: U256::from(38_432_212),
        timestamp: U256::from(1_761_813_794),
        beneficiary: PROPOSER,
        gas_limit: 60_000_000,
        basefee: BASE,
        prevrandao: Some(B256::ZERO),
        ..Default::default()
    };
    let input = unsafe { std::slice::from_raw_parts(fixture.input, fixture.input_len) };
    let tx = TxEnv::builder()
        .caller(SENDER)
        .kind(TxKind::Call(TARGET))
        .nonce(0)
        .gas_limit(fixture.gas_limit)
        .gas_price(u128::from(BASE + TIP))
        .gas_priority_fee(Some(u128::from(TIP)))
        .value(U256::from(fixture.value))
        .data(Bytes::copy_from_slice(input))
        .chain_id(Some(25))
        .build()?;

    let mut engine = Context::mainnet()
        .with_db(db.clone())
        .with_cfg(cfg)
        .with_block(block)
        .build_mainnet();
    let mut timings = Vec::with_capacity(ITERATIONS);
    let mut first = None;
    for i in 0..WARMUP + ITERATIONS {
        engine.ctx.journaled_state.database = db.clone();
        let start = Instant::now();
        let receipt = engine.transact_commit(tx.clone())?;
        let gas_used = receipt.gas().total_gas_spent().max(fixture.gas_limit / 2);
        let eth_gas = receipt.tx_gas_used();
        let state = &mut engine.ctx.journaled_state.database;
        let accounts = &mut state.cache.accounts;
        let sender = accounts.get_mut(&SENDER).ok_or("revm omitted sender")?;
        // Undo the difference between revm's Ethereum charge and Ethermint's charge.
        sender.info.balance += U256::from(eth_gas) * U256::from(BASE + TIP);
        sender.info.balance -= U256::from(gas_used) * U256::from(BASE + TIP);
        let sender_nonce = sender.info.nonce;
        accounts.entry(PROPOSER).or_default().info.balance -= U256::from(eth_gas) * U256::from(TIP);
        let base_paid = U256::from(gas_used) * U256::from(BASE);
        let tip_paid = U256::from(gas_used) * U256::from(TIP);
        accounts.entry(COLLECTOR).or_default().info.balance += base_paid + tip_paid;
        let ns = start.elapsed().as_nanos();
        if i >= WARMUP {
            timings.push(ns);
        }

        let observed = State {
            success: u8::from(receipt.is_success()),
            gas_used,
            sender_nonce,
            base_paid: base_paid.to_be_bytes(),
            tip_paid: tip_paid.to_be_bytes(),
            sender_balance: balance(state, SENDER),
            target_balance: balance(state, TARGET),
            collector_balance: balance(state, COLLECTOR),
            proposer_balance: balance(state, PROPOSER),
            slot: state
                .cache
                .accounts
                .get(&TARGET)
                .and_then(|a| a.storage.get(&U256::ZERO))
                .copied()
                .unwrap_or(U256::ZERO)
                .to_be_bytes(),
            output_hash: keccak256(receipt.output().map_or(&[][..], |bytes| bytes.as_ref())).0,
        };
        if let Some(expected) = &first {
            if observed != *expected {
                return Err(format!("unstable revm execution on {name}").into());
            }
        } else {
            first = Some(observed);
        }
    }
    timings.sort_unstable();
    let median_ns = (timings[ITERATIONS / 2 - 1] + timings[ITERATIONS / 2]) as f64 / 2.0;
    Ok(ResultRow {
        state: first.ok_or("no revm samples collected")?,
        median_ns,
    })
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let bridge = Bridge::open()?;
    // These signatures mirror the exports and extern structs in the Zig bridge.
    let fixture_at: GetFixture = unsafe { std::mem::transmute(bridge.symbol(c"gcronos_fixture")?) };
    let run: RunBenchmark = unsafe { std::mem::transmute(bridge.symbol(c"gcronos_bench")?) };
    println!("# Cronos mainnet (25, Smarturn) Guillotine vs revm\n");
    println!(
        "| Workload | Gas | revm (ns) | portable (ns) | optimized (ns) | keccak (ns) | jit-agg (ns) |"
    );
    println!("| --- | ---: | ---: | ---: | ---: | ---: | ---: |");
    let mut count = 0;
    while let Some(fixture) = unsafe { fixture_at(count).as_ref() } {
        let name = unsafe { CStr::from_ptr(fixture.name) }.to_str()?;
        let peer = compare_revm(fixture, name)?;
        let mut timings = [0.0; 4];
        for (profile, ns) in timings.iter_mut().enumerate() {
            let mut row = ResultRow::default();
            let result = unsafe { run(count, profile as u8, &mut row) };
            if result != 0 {
                return Err(format!(
                    "Guillotine bridge returned {result} on {name}, profile {profile}"
                )
                .into());
            }
            if row.state != peer.state {
                return Err(format!(
                    "{name}, profile {profile} parity mismatch\nGuillotine: {:?}\nrevm: {:?}",
                    row.state, peer.state
                )
                .into());
            }
            *ns = row.median_ns;
        }
        println!(
            "| {name} | {} | {:.1} | {:.1} | {:.1} | {:.1} | {:.1} |",
            peer.state.gas_used, peer.median_ns, timings[0], timings[1], timings[2], timings[3]
        );
        count += 1;
    }
    if count != 7 {
        return Err(format!("expected 7 Cronos workloads, found {count}").into());
    }
    println!("\n0-tolerance parity passed for all 7 workloads against all 4 Guillotine profiles.");
    Ok(())
}
