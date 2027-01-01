//! Compare Mantle Arsia cash flows and EVM state with fresh and persistent revm Osaka contexts.
use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    context_interface::block::BlobExcessGasAndPrice,
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::{Address, Bytes, TxKind, U256, address, hardfork::SpecId, keccak256},
    state::AccountInfo,
};
use std::{
    ffi::{CStr, CString},
    os::unix::ffi::OsStrExt,
    path::{Path, PathBuf},
    time::Instant,
};

const SENDER: Address = address!("7e5f4552091a69125d5dfcb7b8c2659029395bdf");
const TARGET: Address = address!("000000000000000000000000000000000000c0de");
const AUTHOR: Address = address!("4200000000000000000000000000000000000011");
const COLLECTOR: Address = address!("4200000000000000000000000000000000000019");

const L1: Address = address!("420000000000000000000000000000000000001a");
const OPERATOR: Address = address!("420000000000000000000000000000000000001b");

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
    l1: [u8; 32],
    operator: [u8; 32],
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

const SUMMARY: &str =
    "Exact peer parity on status, gas, sender nonce, six MNT balances, target storage slot 0 and output hash.";

/// Prefer a library under the working directory, then fall back to the
/// repository root so the package can be run from any directory.
fn library_path(cwd: &Path) -> PathBuf {
    let relative = Path::new("zig-out/lib").join(if cfg!(target_os = "macos") {
        "libguillotine_mantle_bench.dylib"
    } else {
        "libguillotine_mantle_bench.so"
    });
    let local = cwd.join(&relative);
    if local.exists() {
        return local;
    }
    // compare -> mantle -> chains -> bench -> repository root
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(4)
        .unwrap();
    root.join(relative)
}

fn bridge() -> Bridge {
    let path = library_path(&std::env::current_dir().unwrap());
    let c_path = CString::new(path.as_os_str().as_bytes()).unwrap();
    // Keep the library loaded for the full process lifetime.
    unsafe {
        let handle = libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW);
        assert!(
            !handle.is_null(),
            "failed to load Mantle bench bridge at {}: {}",
            path.display(),
            CStr::from_ptr(libc::dlerror()).to_string_lossy()
        );
        let symbol = libc::dlsym(handle, c"mantle_bench".as_ptr());
        assert!(!symbol.is_null(), "missing mantle_bench");
        std::mem::transmute::<*mut libc::c_void, Bridge>(symbol)
    }
}

fn peer(
    persistent: bool,
    encoded: &[u8],
    value: u64,
    success: bool,
    code: &[u8],
    data: &[u8],
) -> Sample {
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
    cfg.chain_id = 5000;
    let block = BlockEnv {
        number: U256::from(100_000_000),
        timestamp: U256::from(1_776_841_202),
        beneficiary: AUTHOR,
        gas_limit: 200_000_000,
        basefee: 100,
        blob_excess_gas_and_price: Some(BlobExcessGasAndPrice {
            excess_blob_gas: 0,
            blob_gasprice: 1,
        }),
        ..Default::default()
    };
    let create = |db| {
        Context::mainnet()
            .with_db(db)
            .with_cfg(cfg.clone())
            .with_block(block.clone())
            .build_mainnet()
    };
    let builder = TxEnv::builder()
        .caller(SENDER)
        .kind(TxKind::Call(TARGET))
        .chain_id(Some(5000))
        .gas_limit(1_000_000)
        .gas_price(110)
        .gas_priority_fee(Some(3))
        .data(Bytes::copy_from_slice(data))
        .value(U256::from(value));
    let operator = |gas: u64| U256::from(gas * 3 * 100 + 7);
    let mut vm = create(base.clone());
    let tx = builder.build().unwrap();
    let mut samples = Vec::with_capacity(81);
    let mut reference = None;
    for i in 0..105 {
        let tx = tx.clone();
        let db = base.clone();
        let start = Instant::now();
        if persistent {
            vm.ctx.journaled_state.database = db;
        } else {
            vm = create(db);
        }
        let size = op_revm::transaction::estimate_tx_compressed_size(std::hint::black_box(encoded));
        let da =
            U256::from(u128::from(size) * (16 * 3125 * 100 + 5000 * 10) / 1_000_000_000_000 * 4000);
        vm.ctx
            .journaled_state
            .database
            .cache
            .accounts
            .get_mut(&SENDER)
            .unwrap()
            .info
            .balance -= da + operator(1_000_000);
        let result = vm.transact_commit(tx).unwrap();
        let gas = result.tx_gas_used();
        let db = &mut vm.ctx.journaled_state.database;
        db.cache.accounts.entry(COLLECTOR).or_default().info.balance +=
            U256::from(gas) * U256::from(100);
        db.cache.accounts.entry(L1).or_default().info.balance += da;
        db.cache.accounts.entry(OPERATOR).or_default().info.balance += operator(gas);
        db.cache.accounts.get_mut(&SENDER).unwrap().info.balance +=
            operator(1_000_000) - operator(gas);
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
            l1: balance(L1),
            operator: balance(OPERATOR),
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
        "| Workload | Gas | revm fresh (ns) | revm persistent (ns) | portable (ns) | optimized (ns) | jit-aggressive (ns) |"
    );
    println!("|---|---:|---:|---:|---:|---:|---:|");
    for (id, line) in include_str!("../../workloads.txt").lines().enumerate() {
        let fields: Vec<_> = line.split('|').collect();
        let run_peer = |persistent| {
            peer(
                persistent,
                &hex::decode(fields[1]).unwrap(),
                fields[2].parse().unwrap(),
                fields[3] == "ok",
                &hex::decode(fields[4]).unwrap(),
                &hex::decode(fields.get(5).copied().unwrap_or("")).unwrap(),
            )
        };
        let fresh = run_peer(false);
        let reference = run_peer(true);
        assert_eq!(fresh.state, reference.state);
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
            "| {} | {} | {} | {} | {} | {} | {} |",
            fields[0],
            reference.state.gas,
            fresh.median_ns,
            reference.median_ns,
            times[0],
            times[1],
            times[2]
        );
    }
    println!("{SUMMARY}");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn summary_limits_storage_claim_to_slot_zero() {
        assert!(SUMMARY.contains("target storage slot 0"));
    }

    #[test]
    fn library_path_falls_back_to_repository_root() {
        let path = library_path(Path::new("/nonexistent-mantle-compare"));
        let root = path.ancestors().nth(3).unwrap();
        assert_eq!(
            root.join("bench/chains/mantle/compare"),
            Path::new(env!("CARGO_MANIFEST_DIR"))
        );
    }

    #[test]
    fn library_path_prefers_working_directory() {
        let dir = std::env::temp_dir().join(format!("mantle-compare-{}", std::process::id()));
        let lib = dir.join("zig-out/lib");
        std::fs::create_dir_all(&lib).unwrap();
        let name = library_path(Path::new("/nonexistent-mantle-compare"))
            .file_name()
            .unwrap()
            .to_owned();
        std::fs::write(lib.join(&name), b"").unwrap();
        let found = library_path(&dir);
        std::fs::remove_dir_all(&dir).unwrap();
        assert_eq!(found, lib.join(name));
    }
}
