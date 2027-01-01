//! Replay the same archived Robinhood EVM messages in fresh and reused Osaka revm instances.
use revm::{
    Context, ExecuteCommitEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, TxEnv},
    database::CacheDB,
    database_interface::EmptyDB,
    handler::EthPrecompiles,
    precompile::{
        Precompile, PrecompileHalt, PrecompileId, PrecompileOutput, PrecompileResult, Precompiles,
        u64_to_address,
    },
    primitives::{Address, Bytes, TxKind, U256, address, hardfork::SpecId, keccak256},
    state::AccountInfo,
};
use serde_json::Value;
use std::{
    cell::Cell,
    ffi::{CStr, CString},
    time::Instant,
};

type Db = CacheDB<EmptyDB>;
const SYSTEM: Address = address!("a4b05fffffffffffffffffffffffffffffffffff");
const POOL: Address = address!("a4b00000000000000000000000000000000000f6");
const ROOT: &str = "0x15fed0451499512d95f3ec5a41c878b9de55f21878b5b4e190d4667ec709b400";
const L1: &str = "0xa9f6f085d78d1d37c5819e5c16c9e03198bd14e08cd1f6f8191bc6207b9e9700";
const L2: &str = "0xe54de2a4cdacc0a0059d2b6e16348103df8c4aff409c31e40ec73d11926c8200";
const FEATURES: &str = "0xefc8dd7022cc6868c21a903d9f02794bd02dbc621457d359f75e9f68bc7b1100";
const WORKLOADS: [(&str, &str); 4] = [
    (
        "native_transfer",
        include_str!("../../fixtures/native-transfer.json"),
    ),
    (
        "stock_transfer",
        include_str!("../../fixtures/stock-transfer.json"),
    ),
    ("arbsys", include_str!("../../fixtures/arbsys.json")),
    ("amm_swap", include_str!("../../fixtures/amm-swap.json")),
];

fn word(s: &str) -> U256 {
    s.parse().unwrap()
}
fn n(v: &Value) -> U256 {
    match v {
        Value::String(s) => word(s),
        Value::Number(n) => U256::from(n.as_u64().unwrap()),
        Value::Null => U256::ZERO,
        _ => panic!("invalid fixture quantity"),
    }
}
fn address(v: &Value) -> Address {
    v.as_str()
        .map(|s| s.parse().unwrap())
        .unwrap_or(Address::ZERO)
}
fn bytes(v: &Value) -> Bytes {
    hex::decode(v.as_str().unwrap_or("0x").strip_prefix("0x").unwrap())
        .unwrap()
        .into()
}
fn slot(db: &Db, base: &str, offset: u64) -> U256 {
    db.cache.accounts[&SYSTEM].storage[&(word(base) + U256::from(offset))]
}

thread_local! { static ID: Cell<(u64, u64, u64)> = const { Cell::new((0,0,0)) }; }

fn identity(input: &[u8], gas: u64, reservoir: u64) -> PrecompileResult {
    let (chain, block, version) = ID.get();
    let methods = [
        ("arbChainID()", chain),
        ("arbBlockNumber()", block),
        ("arbOSVersion()", version + 55),
    ];
    let value = methods
        .iter()
        .find(|(sig, _)| input.get(..4) == Some(&keccak256(sig)[..4]));
    let Some((_, value)) = value else {
        return Ok(PrecompileOutput::revert(gas, Bytes::new(), reservoir));
    };
    if gas < 800 {
        return Ok(PrecompileOutput::halt(PrecompileHalt::OutOfGas, reservoir));
    }
    let cost = 803 + 3 * (input.len() as u64 - 4).div_ceil(32);
    if gas < cost {
        return Ok(PrecompileOutput::revert(gas, Bytes::new(), reservoir));
    }
    Ok(PrecompileOutput::new(
        cost,
        U256::from(*value).to_be_bytes::<32>().to_vec().into(),
        reservoir,
    ))
}

unsafe extern "C" {
    fn robinhood_poster_size(
        input: *const u8,
        len: usize,
        quality: u32,
        out: *mut u8,
        capacity: usize,
        size: *mut usize,
    ) -> i32;
}

fn poster_units(envelope: &Bytes, level: u32, estimate: bool) -> u64 {
    assert!(!envelope.is_empty());
    let mut scratch = vec![0u8; envelope.len() + (envelope.len() >> 10) * 8 + 64];
    let mut size = 0;
    let ok = unsafe {
        robinhood_poster_size(
            envelope.as_ptr(),
            envelope.len(),
            level,
            scratch.as_mut_ptr(),
            scratch.len(),
            &mut size,
        )
    };
    assert_ne!(ok, 0, "Nitro compression failed");
    let units = 16 * size as u64;
    if estimate {
        (units + 256) * 101 / 100
    } else {
        units
    }
}

fn constraint_key(index: Option<u64>, field: u8) -> U256 {
    let l2 = keccak256([1]);
    let vector = keccak256([l2.as_slice(), &[0]].concat());
    let prefix = index.map_or(vector, |n| {
        keccak256([vector.as_slice(), &n.to_be_bytes()].concat())
    });
    let mut page = keccak256([prefix.as_slice(), &[0; 31]].concat()).0;
    page[31] = field;
    U256::from_be_bytes(page)
}

fn seed(f: &Value, analyzed: bool) -> Db {
    let mut db = Db::new(EmptyDB::default());
    for (key, row) in f["prestate"].as_object().unwrap() {
        let addr: Address = key.parse().unwrap();
        let code = bytes(&row["code"]);
        let bytecode = if analyzed {
            Bytecode::new_legacy(code)
        } else {
            Bytecode::new_raw(code)
        };
        db.insert_account_info(
            addr,
            AccountInfo {
                balance: n(&row["balance"]),
                nonce: n(&row["nonce"]).to(),
                code_hash: bytecode.hash_slow(),
                code: Some(bytecode),
                ..Default::default()
            },
        );
        if let Some(storage) = row["storage"].as_object() {
            for (slot, value) in storage {
                db.insert_account_storage(addr, word(slot), n(value))
                    .unwrap();
            }
        }
    }
    db
}

fn expected_state(f: &Value, base: &Db) -> Db {
    let mut db = base.clone();
    let after = f["diff"]["post"].as_object().unwrap();
    for (key, row) in f["diff"]["pre"].as_object().unwrap() {
        let addr: Address = key.parse().unwrap();
        if !after.contains_key(key) {
            db.cache.accounts.remove(&addr);
            continue;
        }
        if let Some(old) = row["storage"].as_object() {
            let account = db.cache.accounts.get_mut(&addr).unwrap();
            for key in old.keys() {
                account.storage.remove(&word(key));
            }
        }
    }
    for (key, row) in after {
        let addr: Address = key.parse().unwrap();
        let account = db.cache.accounts.entry(addr).or_default();
        if let Some(value) = row.get("balance") {
            account.info.balance = n(value);
        }
        if let Some(value) = row.get("nonce") {
            account.info.nonce = n(value).to();
        }
        if let Some(code) = row.get("code") {
            account.info.code_hash = keccak256(bytes(code));
        }
        if let Some(slots) = row["storage"].as_object() {
            for (slot, value) in slots {
                account.storage.insert(word(slot), n(value));
            }
        }
    }
    for transfer in f["call"]["afterEVMTransfers"].as_array().unwrap() {
        if transfer["purpose"] != "feeCollection" {
            continue;
        }
        let key = transfer["to"].as_str().unwrap().to_ascii_lowercase();
        if after.get(&key).and_then(|row| row.get("balance")).is_some() {
            continue;
        }
        let addr = address(&transfer["to"]);
        db.cache.accounts.entry(addr).or_default().info.balance += n(&transfer["value"]);
    }
    db
}

fn check(actual: &Db, expected: &Db) {
    for (left, right) in [(actual, expected), (expected, actual)] {
        for (address, account) in &left.cache.accounts {
            let other = right.cache.accounts.get(address);
            assert_eq!(
                account.info.balance,
                other.map(|x| x.info.balance).unwrap_or_default(),
                "{address} balance"
            );
            assert_eq!(
                account.info.nonce,
                other.map(|x| x.info.nonce).unwrap_or_default(),
                "{address} nonce"
            );
            if let Some(other) = other {
                assert_eq!(
                    account.info.code_hash, other.info.code_hash,
                    "{address} code"
                );
            } else {
                assert!(account.info.is_empty(), "unexpected account {address}");
            }
            for (key, value) in &account.storage {
                let rhs = other
                    .and_then(|x| x.storage.get(key))
                    .copied()
                    .unwrap_or_default();
                assert_eq!(*value, rhs, "{address} slot {key}");
            }
        }
    }
}

fn bench(f: &Value, persistent: bool, precompiles: &'static Precompiles) -> (u64, u64) {
    let base = seed(f, persistent);
    let oracle = expected_state(f, &base);
    let header = &f["header"];
    let request = &f["request"];
    let sender = address(&request["from"]);
    let chain = slot(&base, ROOT, 4).to::<u64>();
    let version = slot(&base, ROOT, 0).to::<u64>();
    ID.set((chain, n(&header["number"]).to(), version));
    assert_eq!(chain, 4663);
    assert_eq!(slot(&base, ROOT, 11), U256::ZERO, "fixture collects tips");
    let infra = Address::from_word(slot(&base, ROOT, 6).into());
    let network = Address::from_word(slot(&base, ROOT, 3).into());
    let minimum = slot(&base, L2, 3);
    let unit = slot(&base, L1, 7);
    let level = slot(&base, ROOT, 7).to();
    let fee_cap = n(&request["gasPrice"]);
    let base_fee = n(&header["baseFeePerGas"]);
    // Tips are not collected, so charges use the base fee. Zero-price estimates stay free.
    let price = fee_cap.min(base_fee);
    let estimate = f.get("envelope").is_none();
    let envelope = bytes(f.get("envelope").unwrap_or(&f["estimationEnvelope"]));
    let mut cfg = CfgEnv::new_with_spec(SpecId::OSAKA);
    cfg.chain_id = chain;
    cfg.limit_contract_code_size = Some(98_304);
    cfg.limit_contract_initcode_size = Some(196_608);
    cfg.disable_base_fee = estimate && fee_cap == U256::ZERO;
    cfg.disable_eip7623 = !slot(&base, FEATURES, 0).bit(0);
    let block = BlockEnv {
        number: n(&header["l1BlockNumber"]),
        beneficiary: address(&header["miner"]),
        timestamp: n(&header["timestamp"]),
        gas_limit: n(&header["gasLimit"]).to(),
        basefee: base_fee.to(),
        ..Default::default()
    };
    let make = |db| {
        Context::mainnet()
            .with_db(db)
            .with_cfg(cfg.clone())
            .with_block(block.clone())
            .build_mainnet()
            .with_precompiles(EthPrecompiles {
                precompiles,
                spec: SpecId::OSAKA,
            })
    };
    let mut vm = make(base.clone());
    let input = bytes(request.get("input").unwrap_or(&request["data"]));
    let limit = n(&request["gas"]).to::<u64>();
    let expected = n(&f["call"]["gasUsed"]).to::<u64>();
    let expected_output = bytes(&f["call"]["output"]);
    let mut samples = Vec::with_capacity(41);
    for i in 0..65 {
        let initial = base.clone();
        let start = Instant::now();
        // Hold replaced state until the iteration ends so its teardown is not timed.
        let _retired_db;
        let _retired_vm;
        if persistent {
            _retired_db = std::mem::replace(&mut vm.ctx.journaled_state.database, initial);
        } else {
            _retired_vm = std::mem::replace(&mut vm, make(initial));
        }
        let units = poster_units(&envelope, level, estimate);
        let poster: u64 = if price.is_zero() {
            0
        } else {
            (U256::from(units) * unit / price).to()
        };
        let db = &mut vm.ctx.journaled_state.database;
        let old = slot(db, L1, 6).to::<u64>();
        db.insert_account_storage(
            SYSTEM,
            word(L1) + U256::from(6),
            U256::from(old.wrapping_add(units)),
        )
        .unwrap();
        vm.ctx
            .journaled_state
            .database
            .cache
            .accounts
            .get_mut(&sender)
            .unwrap()
            .info
            .balance -= U256::from(poster) * price;
        let tx = TxEnv::builder()
            .caller(sender)
            .kind(TxKind::Call(address(&request["to"])))
            .nonce(base.cache.accounts[&sender].info.nonce)
            .gas_limit(limit - poster)
            .gas_price(fee_cap.to())
            .gas_priority_fee(Some(0))
            .value(n(&request["value"]))
            .data(input.clone())
            .chain_id(Some(chain))
            .build()
            .unwrap();
        let result = vm.transact_commit(tx).unwrap();
        let compute = result.tx_gas_used();
        let total = compute + poster;
        let infra_amount = U256::from(compute) * minimum.min(base_fee);
        let credits = [
            (infra, infra_amount),
            (network, U256::from(compute) * base_fee - infra_amount),
            (POOL, U256::from(poster) * base_fee),
        ];
        let db = &mut vm.ctx.journaled_state.database;
        for (addr, value) in credits {
            if value != U256::ZERO {
                db.cache.accounts.entry(addr).or_default().info.balance += value;
            }
        }
        let storage = &mut db.cache.accounts.get_mut(&SYSTEM).unwrap().storage;
        *storage.entry(word(L1) + U256::from(11)).or_default() += U256::from(poster) * price;
        if !price.is_zero() {
            let count = storage[&constraint_key(None, 0)].to::<u64>();
            for index in 0..count {
                let backlog = storage.entry(constraint_key(Some(index), 2)).or_default();
                *backlog = U256::from(backlog.to::<u64>().saturating_add(compute));
            }
        }
        let ns = start.elapsed().as_nanos() as u64;
        assert!(result.is_success());
        assert_eq!(total, expected);
        assert_eq!(result.output().unwrap(), &expected_output);
        for (addr, credit) in credits {
            let trace_credit: U256 = f["call"]["afterEVMTransfers"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|r| r["purpose"] == "feeCollection" && address(&r["to"]) == addr)
                .map(|r| n(&r["value"]))
                .sum();
            assert_eq!(credit, trace_credit, "{addr} fee");
        }
        check(db, &oracle);
        if i >= 24 {
            samples.push(ns);
        }
    }
    samples.sort_unstable();
    (expected, samples[20])
}

#[repr(C)]
#[derive(Default)]
struct Stats {
    gas: u64,
    median_ns: u64,
}

fn osaka_with_arbsys() -> &'static Precompiles {
    let mut set = Precompiles::osaka().clone();
    set.extend([Precompile::new(
        PrecompileId::custom("ArbSys"),
        u64_to_address(100),
        identity,
    )]);
    Box::leak(Box::new(set))
}

/// Zig's default install location in this checkout, independent of the working directory.
fn library_path() -> String {
    let name = if cfg!(target_os = "macos") {
        "libguillotine_robinhood_bench.dylib"
    } else {
        "libguillotine_robinhood_bench.so"
    };
    format!("{}/../../../../zig-out/lib/{name}", env!("CARGO_MANIFEST_DIR"))
}

fn open_library(path: &str) -> Result<*mut libc::c_void, String> {
    let c_path = CString::new(path).unwrap();
    let lib = unsafe { libc::dlopen(c_path.as_ptr(), libc::RTLD_NOW) };
    if !lib.is_null() {
        return Ok(lib);
    }
    let error = unsafe { libc::dlerror() };
    let reason = if error.is_null() {
        "unknown error".to_owned()
    } else {
        unsafe { CStr::from_ptr(error) }
            .to_string_lossy()
            .into_owned()
    };
    Err(format!("failed to open {path}: {reason}"))
}

fn main() {
    let precompiles = osaka_with_arbsys();
    let lib = open_library(&library_path()).unwrap_or_else(|error| panic!("{error}"));
    let sym = unsafe { libc::dlsym(lib, c"grobinhood_replay".as_ptr()) };
    assert!(!sym.is_null(), "missing grobinhood_replay");
    let replay: unsafe extern "C" fn(u8, *mut Stats) -> i32 = unsafe { std::mem::transmute(sym) };
    println!("| Workload | Nitro gas | Guillotine optimized ns | revm fresh ns | revm reused ns |");
    println!("|---|---:|---:|---:|---:|");
    for (i, (name, json)) in WORKLOADS.iter().enumerate() {
        let fixture: Value = serde_json::from_str(json).unwrap();
        let (gas, fresh) = bench(&fixture, false, precompiles);
        let (_, warm) = bench(&fixture, true, precompiles);
        let mut stats = Stats::default();
        assert_eq!(unsafe { replay(i as u8, &mut stats) }, 0);
        assert_eq!(stats.gas, gas);
        println!(
            "| {name} | {gas} | {} | {fresh} | {warm} |",
            stats.median_ns
        );
    }
    assert_eq!(unsafe { libc::dlclose(lib) }, 0);
}

#[cfg(test)]
mod tests {
    use super::*;

    // Raising only the fee cap must not change gas, fees or state when tips are dropped.
    #[test]
    fn fee_cap_above_base_fee_does_not_change_charges() {
        let precompiles = osaka_with_arbsys();
        let mut exercised = 0;
        for (_, json) in WORKLOADS {
            let mut fixture: Value = serde_json::from_str(json).unwrap();
            let pays_poster = fixture["call"]["afterEVMTransfers"]
                .as_array()
                .unwrap()
                .iter()
                .any(|r| {
                    r["purpose"] == "feeCollection"
                        && address(&r["to"]) == POOL
                        && n(&r["value"]) != U256::ZERO
                });
            if !pays_poster {
                continue;
            }
            let raised = n(&fixture["header"]["baseFeePerGas"]) + U256::from(1);
            fixture["request"]["gasPrice"] = raised.to_string().into();
            bench(&fixture, false, precompiles);
            exercised += 1;
        }
        assert!(exercised > 0, "no fixture pays a poster fee");
    }

    #[test]
    fn library_path_does_not_depend_on_the_working_directory() {
        assert!(std::path::Path::new(&library_path()).is_absolute());
    }

    #[test]
    fn missing_library_reports_the_loader_error() {
        let path = "/nonexistent/libguillotine_robinhood_bench";
        let message = open_library(path).unwrap_err();
        let prefix = format!("failed to open {path}: ");
        let reason = message.strip_prefix(prefix.as_str()).unwrap();
        assert!(!reason.is_empty() && reason != "unknown error", "{message}");
    }
}
