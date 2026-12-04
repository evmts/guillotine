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

fn main() {
    let args: Vec<String> = env::args().collect();
    let mut workload = String::new();
    let mut internal_runs: usize = 1;
    let mut measure_startup = false;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--measure-startup" => { measure_startup = true; i += 1; }
            "--workload" => { workload = args[i + 1].clone(); i += 2; }
            "--internal-runs" => { internal_runs = args[i + 1].parse().unwrap(); i += 2; }
            _ => { i += 1; }
        }
    }
    if measure_startup {
        println!("{{\"engine\":\"evm2-nightly-tco\",\"startup_only\":true}}");
        return;
    }

    let w: Workload = serde_json::from_str(&fs::read_to_string(&workload).unwrap()).unwrap();
    let spec = if w.hardfork == "CANCUN" { SpecId::CANCUN } else { SpecId::OSAKA };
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
    let mut ref_ok = false;
    let mut ref_gas = 0u64;
    let mut ref_sha = String::new();
    for idx in 0..internal_runs {
        let mut evm = Evm::<BaseEvmTypes>::new(spec, block, ethereum_tx_registry(spec), warm_db.clone(), Precompiles::base(spec));
        let t0 = Instant::now();
        let res = black_box(evm.transact(&tx).map(evm2::ExecutedTx::commit)).unwrap();
        total_ns += t0.elapsed().as_nanos() as u64;
        if idx == 0 {
            ref_ok = res.is_success();
            ref_gas = res.tx_gas_used();
            let mut h = Sha256::new();
            h.update(&res.output);
            ref_sha = hex::encode(h.finalize());
        } else {
            assert!(res.is_success() == ref_ok && res.tx_gas_used() == ref_gas);
        }
    }
    println!(
        "{{\"engine\":\"evm2-nightly-tco\",\"workload\":\"{}\",\"internal_runs\":{},\"success\":{},\"gas_used\":{},\"output_sha256\":\"{}\",\"exec_total_ns\":{},\"exec_per_run_ns\":{:.2}}}",
        w.name, internal_runs, ref_ok, ref_gas, ref_sha, total_ns, total_ns as f64 / internal_runs as f64
    );
}
