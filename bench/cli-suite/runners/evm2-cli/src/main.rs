use alloy_consensus::{TxLegacy, transaction::Recovered};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256};
use evm2::{
    BaseEvmTypes, Evm, Precompiles, SpecId,
    bytecode::Bytecode,
    env::BlockEnvExt,
    ethereum::{TxEnvelope, ethereum_tx_registry},
    evm::{AccountInfo, InMemoryDB},
};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{env, fs, hint::black_box, time::Instant};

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

struct Args { workload: String, internal_runs: usize, measure_startup: bool }

fn parse_args(args: &[String]) -> Result<Args, String> {
    let mut parsed = Args { workload: String::new(), internal_runs: 1, measure_startup: false };
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--measure-startup" => parsed.measure_startup = true,
            "--workload" => parsed.workload = it.next().ok_or("--workload requires a value")?.clone(),
            "--internal-runs" => {
                let value = it.next().ok_or("--internal-runs requires a value")?;
                parsed.internal_runs = value.parse::<usize>().ok().filter(|n| *n > 0)
                    .ok_or_else(|| format!("--internal-runs must be an integer of at least 1, got {value:?}"))?;
            }
            other => eprintln!("evm2-cli-bench: warning: ignoring unrecognized argument {other:?}"),
        }
    }
    Ok(parsed)
}

fn parse_spec(name: &str) -> Result<SpecId, String> {
    match name {
        "CANCUN" => Ok(SpecId::CANCUN),
        "OSAKA" => Ok(SpecId::OSAKA),
        _ => Err(format!("unsupported hardfork {name:?}; expected CANCUN or OSAKA")),
    }
}

fn fail(msg: &str) -> ! {
    eprintln!("evm2-cli-bench: {msg}");
    std::process::exit(2)
}

/// Result of the first measured run, which every later run must reproduce.
struct RunResult { success: bool, gas_used: u64, output: Vec<u8> }

impl RunResult {
    fn matches(&self, success: bool, gas_used: u64, output: &[u8]) -> bool {
        self.success == success && self.gas_used == gas_used && self.output == output
    }
}

fn format_record(name: &str, internal_runs: usize, run: &RunResult, total_ns: u64) -> String {
    format!(
        "{{\"engine\":\"evm2-nightly-tco\",\"workload\":{},\"internal_runs\":{},\"success\":{},\"gas_used\":{},\"output_sha256\":\"{}\",\"exec_total_ns\":{},\"exec_per_run_ns\":{:.2}}}",
        serde_json::to_string(name).unwrap(), internal_runs, run.success, run.gas_used, hex::encode(Sha256::digest(&run.output)), total_ns, total_ns as f64 / internal_runs as f64
    )
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let Args { workload, internal_runs, measure_startup } = parse_args(&args).unwrap_or_else(|e| fail(&e));
    if measure_startup {
        println!("{{\"engine\":\"evm2-nightly-tco\",\"startup_only\":true}}");
        return;
    }

    let w: Workload = serde_json::from_str(&fs::read_to_string(&workload).unwrap()).unwrap();
    let spec = parse_spec(&w.hardfork).unwrap_or_else(|e| fail(&e));
    let mut warm_db = InMemoryDB::default();
    for acc in &w.accounts {
        let addr: Address = acc.address.parse().unwrap();
        let bc = Bytecode::from_stored(parse_bytes(&acc.code));
        if internal_runs > 1 { let _ = bc.legacy_jump_table(); }
        let mut info = AccountInfo::default().with_code(bc);
        info.balance = parse_u256(&acc.balance);
        info.nonce = acc.nonce;
        warm_db.insert_account_info(&addr, info);
        for [k, v] in &acc.storage {
            warm_db.insert_account_storage(&addr, &parse_u256(k), &parse_u256(v));
        }
    }
    let prev: U256 = w.block.prevrandao.parse::<B256>().unwrap().into();
    let block = BlockEnvExt {
        number: parse_u256(&w.block.number),
        beneficiary: w.block.coinbase.parse().unwrap(),
        timestamp: parse_u256(&w.block.timestamp),
        gas_limit: parse_u256(&w.block.gas_limit),
        basefee: parse_u256(&w.block.basefee),
        difficulty: U256::ZERO,
        prevrandao: prev,
        ..BlockEnvExt::default()
    };
    let tx = Recovered::new_unchecked(
        TxEnvelope::Legacy(TxLegacy {
            chain_id: None,
            nonce: w.tx.nonce,
            gas_price: parse_u128(&w.tx.gas_price),
            gas_limit: parse_u64(&w.tx.gas_limit),
            to: TxKind::Call(w.tx.to.parse().unwrap()),
            value: parse_u256(&w.tx.value),
            input: parse_bytes(&w.tx.input),
        }),
        w.tx.caller.parse().unwrap(),
    );

    if internal_runs > 1 {
        let mut evm = Evm::<BaseEvmTypes>::new(spec, block, ethereum_tx_registry(spec), warm_db.clone(), Precompiles::base(spec));
        let _ = evm.transact(&tx).map(evm2::ExecutedTx::commit).unwrap();
    }

    let mut total_ns: u64 = 0;
    let mut first: Option<RunResult> = None;
    for _ in 0..internal_runs {
        let mut evm = Evm::<BaseEvmTypes>::new(spec, block, ethereum_tx_registry(spec), warm_db.clone(), Precompiles::base(spec));
        let t0 = Instant::now();
        let res = black_box(evm.transact(&tx).map(evm2::ExecutedTx::commit)).unwrap();
        total_ns += t0.elapsed().as_nanos() as u64;
        let (success, gas_used) = (res.is_success(), res.tx_gas_used());
        let output: &[u8] = res.output.as_ref();
        match &first {
            Some(run) => assert!(run.matches(success, gas_used, output), "measured runs produced different results"),
            None => first = Some(RunResult { success, gas_used, output: output.to_vec() }),
        }
    }
    println!("{}", format_record(&w.name, internal_runs, &first.expect("internal_runs is at least 1"), total_ns));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Result<Args, String> {
        parse_args(&list.iter().map(|s| s.to_string()).collect::<Vec<_>>())
    }

    #[test]
    fn hardfork_names_are_matched_exactly() {
        assert!(matches!(parse_spec("CANCUN"), Ok(SpecId::CANCUN)));
        assert!(matches!(parse_spec("OSAKA"), Ok(SpecId::OSAKA)));
        for name in ["PRAGUE", "SHANGHAI", "cancun", ""] {
            assert!(parse_spec(name).is_err(), "{name:?} must not fall back to another fork");
        }
    }

    #[test]
    fn argument_values_are_validated() {
        for bad in [&["--workload"][..], &["--internal-runs"], &["--internal-runs", "0"], &["--internal-runs", "x"]] {
            assert!(args(bad).is_err(), "{bad:?} must be rejected");
        }
        let ok = args(&["--workload", "w.json", "--internal-runs", "3", "--measure-startup"]).unwrap();
        assert_eq!((ok.workload.as_str(), ok.internal_runs, ok.measure_startup), ("w.json", 3, true));
    }

    #[test]
    fn run_comparison_includes_output() {
        let first = RunResult { success: true, gas_used: 21_000, output: vec![1, 2] };
        assert!(first.matches(true, 21_000, &[1, 2]));
        assert!(!first.matches(true, 21_000, &[1, 3]));
    }

    #[test]
    fn record_is_valid_json_for_any_name() {
        let run = RunResult { success: true, gas_used: 21_000, output: Vec::new() };
        for name in ["plain", "a\"b", "a\\b", "a\nb"] {
            let record: serde_json::Value = serde_json::from_str(&format_record(name, 2, &run, 5)).unwrap();
            assert_eq!(record["workload"], name);
            assert_eq!(record["exec_per_run_ns"], 2.5);
        }
    }
}
