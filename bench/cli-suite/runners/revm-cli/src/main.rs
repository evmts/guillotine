use revm::{
    ExecuteEvm, MainBuilder, MainContext,
    bytecode::Bytecode,
    context::{BlockEnv, CfgEnv, Context, TxEnv},
    context_interface::result::ExecutionResult,
    database::CacheDB,
    database_interface::EmptyDB,
    primitives::{Address, B256, Bytes, TxKind, U256, hardfork::SpecId},
    state::AccountInfo,
};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{env, fs, hint::black_box, sync::Arc, time::Instant};

#[derive(Deserialize)]
struct BlockSpec { number: String, timestamp: String, coinbase: String, basefee: String, prevrandao: String, gas_limit: String, chain_id: String }
#[derive(Deserialize)]
struct AccountSpec { address: String, balance: String, nonce: u64, code: String, storage: Vec<[String; 2]> }
#[derive(Deserialize)]
struct TxSpec { caller: String, to: String, value: String, input: String, gas_limit: String, gas_price: String, nonce: u64 }
#[derive(Deserialize)]
struct Workload { name: String, hardfork: String, block: BlockSpec, accounts: Vec<AccountSpec>, tx: TxSpec }

fn trim_hex(s: &str) -> &str { s.trim().strip_prefix("0x").or_else(|| s.trim().strip_prefix("0X")).unwrap_or(s.trim()) }
fn parse_u64(s: &str) -> u64 { let h = trim_hex(s); if h.is_empty() { 0 } else { u64::from_str_radix(h, 16).unwrap() } }
fn parse_u128(s: &str) -> u128 { let h = trim_hex(s); if h.is_empty() { 0 } else { u128::from_str_radix(h, 16).unwrap() } }
fn parse_u256(s: &str) -> U256 { let h = trim_hex(s); if h.is_empty() { U256::ZERO } else { U256::from_str_radix(h, 16).unwrap() } }
fn parse_bytes(s: &str) -> Bytes { let h = trim_hex(s); if h.is_empty() { Bytes::new() } else { Bytes::from(hex::decode(h).unwrap()) } }

struct Args {
    workload: String,
    internal_runs: usize,
    measure_startup: bool,
}

fn parse_args(mut args: impl Iterator<Item = String>) -> Result<Args, String> {
    let mut parsed = Args { workload: String::new(), internal_runs: 1, measure_startup: false };
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--measure-startup" => parsed.measure_startup = true,
            "--workload" => parsed.workload = args.next().ok_or("missing value for --workload")?,
            "--internal-runs" => {
                let value = args.next().ok_or("missing value for --internal-runs")?;
                parsed.internal_runs = value
                    .parse::<usize>()
                    .ok()
                    .filter(|runs| *runs > 0)
                    .ok_or_else(|| format!("--internal-runs must be a positive integer, got {value:?}"))?;
            }
            _ => return Err(format!("unknown argument {arg:?}")),
        }
    }
    Ok(parsed)
}

fn parse_spec(hardfork: &str) -> Result<SpecId, String> {
    match hardfork {
        "CANCUN" => Ok(SpecId::CANCUN),
        "OSAKA" => Ok(SpecId::OSAKA),
        _ => Err(format!("unsupported hardfork {hardfork:?}; expected CANCUN or OSAKA")),
    }
}

fn fail(message: &str) -> ! {
    eprintln!("error: {message}");
    std::process::exit(2);
}

fn main() {
    let Args { workload, internal_runs, measure_startup } =
        parse_args(env::args().skip(1)).unwrap_or_else(|e| fail(&e));
    if measure_startup {
        println!("{{\"engine\":\"revm-v43\",\"startup_only\":true}}");
        return;
    }

    let w: Workload = serde_json::from_str(&fs::read_to_string(&workload).unwrap()).unwrap();
    let spec = parse_spec(&w.hardfork).unwrap_or_else(|e| fail(&e));
    let mut cfg = CfgEnv::new();
    cfg.set_spec_and_mainnet_gas_params(spec);
    cfg = cfg.disable_tx_chain_id_check();
    cfg.chain_id = parse_u64(&w.block.chain_id);
    let block = BlockEnv {
        number: U256::from(parse_u64(&w.block.number)),
        beneficiary: w.block.coinbase.parse().unwrap(),
        timestamp: U256::from(parse_u64(&w.block.timestamp)),
        gas_limit: parse_u64(&w.block.gas_limit),
        basefee: parse_u64(&w.block.basefee),
        difficulty: U256::ZERO,
        prevrandao: Some(w.block.prevrandao.parse::<B256>().unwrap()),
        ..BlockEnv::default()
    };
    let tx = TxEnv::builder()
        .caller(w.tx.caller.parse().unwrap())
        .gas_limit(parse_u64(&w.tx.gas_limit))
        .gas_price(parse_u128(&w.tx.gas_price))
        .kind(TxKind::Call(w.tx.to.parse().unwrap()))
        .value(parse_u256(&w.tx.value))
        .data(parse_bytes(&w.tx.input))
        .nonce(w.tx.nonce)
        .build()
        .unwrap();
    let mut db = CacheDB::<EmptyDB>::default();
    for acc in &w.accounts {
        let addr: Address = acc.address.parse().unwrap();
        let code_bytes = parse_bytes(&acc.code);
        let mut info = AccountInfo::default();
        info.balance = parse_u256(&acc.balance);
        info.nonce = acc.nonce;
        if !code_bytes.is_empty() {
            let bc = Bytecode::new_legacy(code_bytes);
            info.code_hash = bc.hash_slow();
            info.code = Some(bc);
        }
        db.insert_account_info(addr, info);
        for [k, v] in &acc.storage {
            let _ = db.insert_account_storage(addr, parse_u256(k), parse_u256(v));
        }
    }
    let base_db = Arc::new(db);

    if internal_runs > 1 {
        let mut evm = Context::mainnet().with_db(CacheDB::new(Arc::clone(&base_db))).with_cfg(cfg.clone()).with_block(block.clone()).build_mainnet();
        let _ = evm.transact(tx.clone()).unwrap();
    }

    let mut total_ns: u64 = 0;
    let mut ref_ok = false;
    let mut ref_gas = 0u64;
    let mut ref_sha = String::new();
    for idx in 0..internal_runs {
        let mut evm = Context::mainnet().with_db(CacheDB::new(Arc::clone(&base_db))).with_cfg(cfg.clone()).with_block(block.clone()).build_mainnet();
        let t0 = Instant::now();
        let out = black_box(evm.transact(tx.clone())).unwrap();
        total_ns += t0.elapsed().as_nanos() as u64;
        let (ok, gas_used, bytes) = match out.result {
            ExecutionResult::Success { gas, output, .. } => (true, gas.tx_gas_used(), output.into_data().to_vec()),
            ExecutionResult::Revert { gas, output, .. } => (false, gas.tx_gas_used(), output.to_vec()),
            ExecutionResult::Halt { gas, .. } => (false, gas.tx_gas_used(), Vec::new()),
        };
        if idx == 0 {
            ref_ok = ok;
            ref_gas = gas_used;
            let mut h = Sha256::new();
            h.update(&bytes);
            ref_sha = hex::encode(h.finalize());
        } else {
            assert!(ok == ref_ok && gas_used == ref_gas);
        }
    }
    println!(
        "{{\"engine\":\"revm-v43\",\"workload\":{},\"internal_runs\":{},\"success\":{},\"gas_used\":{},\"output_sha256\":\"{}\",\"exec_total_ns\":{},\"exec_per_run_ns\":{:.2}}}",
        serde_json::to_string(&w.name).unwrap(), internal_runs, ref_ok, ref_gas, ref_sha, total_ns, total_ns as f64 / internal_runs as f64
    );
}
