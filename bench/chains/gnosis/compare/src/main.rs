//! Compare a persistent revm Osaka EVM with the Gnosis host on identical states.
//! Apply Gnosis' two collector credits at their protocol positions around execution.
use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    context_interface::block::BlobExcessGasAndPrice,
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::{Address, B256, Bytes, TxKind, U256, address, hardfork::SpecId, keccak256},
    state::AccountInfo,
};
use std::{ffi::CStr, time::Instant};

const SENDER: Address = address!("00000000000000000000000000000000000a11ce");
const TARGET: Address = address!("000000000000000000000000000000000000c0de");
const AUTHOR: Address = address!("000000000000000000000000000000000000beef");
const COLLECTOR: Address = address!("6bbe78ee9e474842dbd4ab4987b3cefe88426a92");

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct State {
    gas: u64,
    nonce: u64,
    success: u8,
    sender: [u8; 32],
    recipient: [u8; 32],
    collector: [u8; 32],
    author: [u8; 32],
    slot: [u8; 32],
    output_hash: [u8; 32],
}
#[repr(C)]
#[derive(Default)]
struct Sample {
    state: State,
    median_ns: u64,
}
type Bridge = unsafe extern "C" fn(u8, usize, *mut Sample) -> i32;

fn bridge() -> Bridge {
    let path = if cfg!(target_os = "macos") {
        c"zig-out/lib/libguillotine_gnosis_bench.dylib"
    } else {
        c"zig-out/lib/libguillotine_gnosis_bench.so"
    };
    // Keep the library loaded for the full process lifetime.
    unsafe {
        let handle = libc::dlopen(path.as_ptr(), libc::RTLD_NOW);
        assert!(
            !handle.is_null(),
            "{}",
            CStr::from_ptr(libc::dlerror()).to_string_lossy()
        );
        let symbol = libc::dlsym(handle, c"gnosis_bench".as_ptr());
        assert!(!symbol.is_null(), "missing gnosis_bench");
        std::mem::transmute::<*mut libc::c_void, Bridge>(symbol)
    }
}

fn peer(blob: bool, value: u64, success: bool, code: &[u8]) -> Sample {
    let mut base = CacheDB::new(EmptyDB::default());
    base.insert_account_info(
        SENDER,
        AccountInfo {
            balance: U256::from(1_000_000_000_000_000_000_000u128),
            ..Default::default()
        },
    );
    if !code.is_empty() {
        let bytecode = Bytecode::new_legacy(Bytes::copy_from_slice(code));
        base.insert_account_info(
            TARGET,
            AccountInfo {
                nonce: 1,
                code_hash: bytecode.hash_slow(),
                code: Some(bytecode),
                ..Default::default()
            },
        );
    }
    let mut cfg = CfgEnv::new_with_spec(SpecId::OSAKA);
    cfg.chain_id = 100;
    let block = BlockEnv {
        number: U256::from(45_000_000),
        timestamp: U256::from(1_776_168_380),
        beneficiary: AUTHOR,
        gas_limit: 17_000_000,
        basefee: 100,
        blob_excess_gas_and_price: Some(BlobExcessGasAndPrice {
            excess_blob_gas: 0,
            blob_gasprice: 1_000_000_000,
        }),
        ..Default::default()
    };
    let mut vm = Context::mainnet()
        .with_db(base.clone())
        .with_cfg(cfg)
        .with_block(block)
        .build_mainnet();
    let mut builder = TxEnv::builder()
        .caller(SENDER)
        .kind(TxKind::Call(TARGET))
        .chain_id(Some(100))
        .gas_limit(1_000_000)
        .gas_price(110)
        .gas_priority_fee(Some(3))
        .value(U256::from(value));
    if blob {
        let mut hash = [0xab; 32];
        hash[0] = 1;
        builder = builder
            .blob_hashes(vec![B256::from(hash)])
            .max_fee_per_blob_gas(2_000_000_000);
    }
    let tx = builder.build().unwrap();
    let mut samples = Vec::with_capacity(81);
    let mut reference = None;
    for i in 0..105 {
        vm.ctx.journaled_state.database = base.clone();
        let tx = tx.clone();
        let start = Instant::now();
        if blob {
            vm.ctx
                .journaled_state
                .database
                .cache
                .accounts
                .entry(COLLECTOR)
                .or_default()
                .info
                .balance += U256::from(131_072_000_000_000u64);
        }
        let result = vm.transact_commit(tx).unwrap();
        let gas = result.tx_gas_used();
        let db = &mut vm.ctx.journaled_state.database;
        db.cache.accounts.entry(COLLECTOR).or_default().info.balance +=
            U256::from(gas) * U256::from(100);
        let elapsed = start.elapsed().as_nanos() as u64;
        if i >= 24 {
            samples.push(elapsed);
        }
        assert_eq!(result.is_success(), success);
        let accounts = &db.cache.accounts;
        let balance = |addr| {
            accounts
                .get(&addr)
                .map(|a| a.info.balance)
                .unwrap_or_default()
                .to_be_bytes()
        };
        let slot = accounts
            .get(&TARGET)
            .and_then(|a| a.storage.get(&U256::ZERO))
            .copied()
            .unwrap_or_default();
        let state = State {
            gas,
            nonce: accounts[&SENDER].info.nonce,
            success: u8::from(success),
            sender: balance(SENDER),
            recipient: balance(TARGET),
            collector: balance(COLLECTOR),
            author: balance(AUTHOR),
            slot: slot.to_be_bytes(),
            output_hash: keccak256(result.output().map(|b| b.as_ref()).unwrap_or(&[])).0,
        };
        if let Some(first) = reference {
            assert_eq!(first, state);
        }
        reference = Some(state);
    }
    samples.sort_unstable();
    Sample {
        state: reference.unwrap(),
        median_ns: samples[40],
    }
}

fn main() {
    let run = bridge();
    println!(
        "| Workload | Gas | revm (ns) | portable (ns) | optimized (ns) | jit-aggressive (ns) |"
    );
    println!("|---|---:|---:|---:|---:|---:|");
    for (id, line) in include_str!("../../workloads.txt").lines().enumerate() {
        let fields: Vec<_> = line.split('|').collect();
        let reference = peer(
            fields[1] == "4844",
            fields[2].parse().unwrap(),
            fields[3] == "ok",
            &hex::decode(fields[4]).unwrap(),
        );
        let mut times = [0; 3];
        for (profile, ns) in times.iter_mut().enumerate() {
            let mut sample = Sample::default();
            assert_eq!(unsafe { run(profile as u8, id, &mut sample) }, 0);
            assert_eq!(
                reference.state, sample.state,
                "{} profile {}",
                fields[0], profile
            );
            *ns = sample.median_ns;
        }
        println!(
            "| {} | {} | {} | {} | {} | {} |",
            fields[0], reference.state.gas, reference.median_ns, times[0], times[1], times[2]
        );
    }
    println!(
        "Exact peer parity on status, gas, sender nonce, four balances, storage and output hash."
    );
}
