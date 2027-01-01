//! MANUAL-ONLY Full Ethereum Mainnet Chain Replay Harness in `revm`.
//!
//! WARNING: Replaying the entire Ethereum mainnet chain from block 0 (Frontier,
//! July 2015) to tip (Osaka, 26.5M+ blocks, >2.7B transactions) takes hours to
//! days of CPU time and hundreds of gigabytes of archive state / block data.
//!
//! Therefore this binary enforces a **dual manual-only safety gate**:
//!   1. CLI flag `--i-know-full-chain-is-expensive`
//!   2. Environment variable `CONFIRM_FULL_CHAIN_REPLAY=1`
//!
//! Use `--dry-run` to print the hardfork schedule without executing the chain.
//! It does not open the data source or load a checkpoint.

use revm::{
    ExecuteCommitEvm, MainBuilder, MainContext,
    context::{BlockEnv, CfgEnv, Context, TxEnv},
    context_interface::{result::ExecutionResult, transaction::{AccessList, AccessListItem}},
    database::InMemoryDB,
    primitives::{Address, B256, Bytes, TxKind, U256, hardfork::SpecId},
    state::{AccountInfo, Bytecode},
};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    env,
    fs::{self, File},
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    process,
    time::Instant,
};

/// Canonical Ethereum Mainnet hardfork activation boundaries.
/// Block-based through Paris/Merge (15,537,394), timestamp-based from Shanghai onward.
pub fn mainnet_spec_for_block(block_number: u64, timestamp: u64, amsterdam_time: Option<u64>) -> SpecId {
    if let Some(ams) = amsterdam_time {
        if timestamp >= ams {
            return SpecId::AMSTERDAM;
        }
    }
    if timestamp >= 1_764_798_551 {
        return SpecId::OSAKA;
    }
    if timestamp >= 1_746_612_311 {
        return SpecId::PRAGUE;
    }
    if timestamp >= 1_710_338_135 {
        return SpecId::CANCUN;
    }
    if timestamp >= 1_681_338_455 {
        return SpecId::SHANGHAI;
    }
    if block_number >= 15_537_394 {
        return SpecId::MERGE;
    }
    if block_number >= 12_965_000 {
        return SpecId::LONDON;
    }
    if block_number >= 12_244_000 {
        return SpecId::BERLIN;
    }
    if block_number >= 9_069_000 {
        return SpecId::ISTANBUL;
    }
    if block_number >= 7_280_000 {
        return SpecId::PETERSBURG;
    }
    if block_number >= 4_370_000 {
        return SpecId::BYZANTIUM;
    }
    if block_number >= 2_675_000 {
        return SpecId::SPURIOUS_DRAGON;
    }
    if block_number >= 2_463_000 {
        return SpecId::TANGERINE;
    }
    if block_number >= 1_150_000 {
        return SpecId::HOMESTEAD;
    }
    SpecId::FRONTIER
}

pub fn spec_name(spec: SpecId) -> &'static str {
    match spec {
        SpecId::FRONTIER => "FRONTIER",
        SpecId::HOMESTEAD => "HOMESTEAD",
        SpecId::TANGERINE => "TANGERINE_WHISTLE",
        SpecId::SPURIOUS_DRAGON => "SPURIOUS_DRAGON",
        SpecId::BYZANTIUM => "BYZANTIUM",
        SpecId::PETERSBURG => "PETERSBURG",
        SpecId::ISTANBUL => "ISTANBUL",
        SpecId::BERLIN => "BERLIN",
        SpecId::LONDON => "LONDON",
        SpecId::MERGE => "MERGE",
        SpecId::SHANGHAI => "SHANGHAI",
        SpecId::CANCUN => "CANCUN",
        SpecId::PRAGUE => "PRAGUE",
        SpecId::OSAKA => "OSAKA",
        SpecId::AMSTERDAM => "AMSTERDAM",
    }
}

#[derive(Debug, Clone, Deserialize)]
struct StreamAccount {
    address: String,
    balance: String,
    nonce: u64,
    #[serde(default)]
    code: String,
    #[serde(default)]
    storage: Vec<[String; 2]>,
}

#[derive(Debug, Clone, Deserialize)]
struct StreamAccessListItem {
    address: String,
    #[serde(default, alias = "storageKeys")]
    storage_keys: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
struct StreamTx {
    caller: String,
    to: Option<String>,
    value: String,
    input: String,
    gas_limit: u64,
    gas_price: String,
    nonce: u64,
    #[serde(default, alias = "accessList")]
    access_list: Option<Vec<StreamAccessListItem>>,
    expected_gas_used: Option<u64>,
    expected_success: Option<bool>,
}

#[derive(Debug, Clone, Deserialize)]
struct StreamBlock {
    number: u64,
    timestamp: u64,
    coinbase: String,
    gas_limit: u64,
    basefee: u64,
    #[serde(default)]
    difficulty: Option<String>,
    #[serde(default)]
    prevrandao: Option<String>,
    #[serde(default)]
    prestate: Vec<StreamAccount>,
    transactions: Vec<StreamTx>,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
struct ForkStats {
    blocks: u64,
    transactions: u64,
    gas_used: u128,
    exec_ns: u128,
    parity_mismatches: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Checkpoint {
    schema_version: u32,
    engine: String,
    start_block: u64,
    end_block: u64,
    last_completed_block: Option<u64>,
    total_blocks: u64,
    total_transactions: u64,
    total_gas: u128,
    total_exec_ns: u128,
    parity_mismatches: u64,
    per_fork: BTreeMap<String, ForkStats>,
}

struct Cli {
    start_block: u64,
    end_block: u64,
    blocks_jsonl: Option<PathBuf>,
    checkpoint_path: PathBuf,
    amsterdam_time: Option<u64>,
    dry_run: bool,
    explicit_ack: bool,
    checkpoint_every: u64,
}

fn parse_cli() -> Cli {
    let args: Vec<String> = env::args().collect();
    parse_args(&args).unwrap_or_else(|e| {
        eprintln!("{e}");
        process::exit(2);
    })
}

fn option_value<'a>(args: &'a [String], i: &mut usize) -> Result<&'a str, String> {
    let option = &args[*i];
    *i += 1;
    args.get(*i).map(String::as_str).ok_or_else(|| format!("Missing value for {option}"))
}

fn option_u64(args: &[String], i: &mut usize) -> Result<u64, String> {
    let option = &args[*i];
    let value = option_value(args, i)?;
    value.parse().map_err(|_| format!("Invalid value for {option}: {value} (expected u64)"))
}

fn parse_args(args: &[String]) -> Result<Cli, String> {
    let mut cli = Cli {
        start_block: 0,
        end_block: 26_600_000,
        blocks_jsonl: None,
        checkpoint_path: PathBuf::from("bench/full-chain-revm/checkpoint.json"),
        amsterdam_time: None,
        dry_run: false,
        explicit_ack: false,
        checkpoint_every: 1000,
    };
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--start-block" => { cli.start_block = option_u64(args, &mut i)?; }
            "--end-block" => { cli.end_block = option_u64(args, &mut i)?; }
            "--blocks-jsonl" => { cli.blocks_jsonl = Some(PathBuf::from(option_value(args, &mut i)?)); }
            "--checkpoint" => { cli.checkpoint_path = PathBuf::from(option_value(args, &mut i)?); }
            "--amsterdam-time" => { cli.amsterdam_time = Some(option_u64(args, &mut i)?); }
            "--checkpoint-every" => { cli.checkpoint_every = option_u64(args, &mut i)?; }
            "--dry-run" => { cli.dry_run = true; }
            "--i-know-full-chain-is-expensive" => { cli.explicit_ack = true; }
            "--help" | "-h" => {
                eprintln!(
                    "MANUAL-ONLY Full Ethereum Chain Replay in revm (Genesis -> Tip)\n\
                     Required safety gate (unless --dry-run):\n\
                       CONFIRM_FULL_CHAIN_REPLAY=1 full-chain-revm-replay \\\n\
                         --i-know-full-chain-is-expensive \\\n\
                         --blocks-jsonl <path/to/chain-blocks.jsonl> \\\n\
                         [--start-block 0] [--end-block 26600000] \\\n\
                         [--checkpoint bench/full-chain-revm/checkpoint.json] [--checkpoint-every 1000]"
                );
                process::exit(0);
            }
            other => return Err(format!("Unknown argument: {other}")),
        }
        i += 1;
    }
    Ok(cli)
}

fn trim_hex(s: &str) -> &str {
    s.trim().strip_prefix("0x").or_else(|| s.trim().strip_prefix("0X")).unwrap_or(s.trim())
}
fn parse_u256(field: &str, s: &str) -> Result<U256, String> {
    let h = trim_hex(s);
    if h.is_empty() { return Ok(U256::ZERO); }
    U256::from_str_radix(h, 16).map_err(|e| format!("invalid {field}: {e}"))
}
fn parse_u128(field: &str, s: &str) -> Result<u128, String> {
    let h = trim_hex(s);
    if h.is_empty() { return Ok(0); }
    u128::from_str_radix(h, 16).map_err(|e| format!("invalid {field}: {e}"))
}
fn parse_addr(field: &str, s: &str) -> Result<Address, String> {
    s.parse::<Address>().map_err(|e| format!("invalid {field}: {e}"))
}
fn parse_bytes(field: &str, s: &str) -> Result<Bytes, String> {
    let h = trim_hex(s);
    hex::decode(h).map(Bytes::from).map_err(|e| format!("invalid {field}: {e}"))
}

fn load_or_init_checkpoint(path: &Path, start: u64, end: u64) -> Checkpoint {
    if let Ok(raw) = fs::read_to_string(path) {
        if let Ok(cp) = serde_json::from_str::<Checkpoint>(&raw) {
            return cp;
        }
    }
    Checkpoint {
        schema_version: 1,
        engine: "revm (full-chain manual replay)".into(),
        start_block: start,
        end_block: end,
        last_completed_block: None,
        total_blocks: 0,
        total_transactions: 0,
        total_gas: 0,
        total_exec_ns: 0,
        parity_mismatches: 0,
        per_fork: BTreeMap::new(),
    }
}

fn save_checkpoint(path: &Path, cp: &Checkpoint) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, serde_json::to_string_pretty(cp).expect("serialize checkpoint"))
        .expect("write checkpoint tmp");
    fs::rename(&tmp, path).expect("atomic rename checkpoint");
}

fn decode_tx(tx: &StreamTx) -> Result<TxEnv, String> {
    let kind = match &tx.to {
        Some(to) => TxKind::Call(parse_addr("to", to)?),
        None => TxKind::Create,
    };
    let mut access_list = Vec::new();
    for item in tx.access_list.iter().flatten() {
        let mut storage_keys = Vec::new();
        for key in &item.storage_keys {
            storage_keys.push(B256::from(parse_u256("access_list storage key", key)?));
        }
        access_list.push(AccessListItem { address: parse_addr("access_list address", &item.address)?, storage_keys });
    }
    TxEnv::builder()
        .caller(parse_addr("caller", &tx.caller)?)
        .gas_limit(tx.gas_limit)
        .gas_price(parse_u128("gas_price", &tx.gas_price)?)
        .kind(kind)
        .value(parse_u256("value", &tx.value)?)
        .data(parse_bytes("input", &tx.input)?)
        .nonce(tx.nonce)
        .access_list(AccessList(access_list))
        .build()
        .map_err(|e| format!("invalid transaction: {e:?}"))
}

fn execute_block(db: &mut InMemoryDB, blk: &StreamBlock, spec: SpecId) -> Result<(u64, u128, u128, u64), String> {
    for acc in &blk.prestate {
        let addr = parse_addr("prestate address", &acc.address)?;
        let code = parse_bytes("prestate code", &acc.code)?;
        let bytecode = if code.is_empty() { Bytecode::default() } else { Bytecode::new_raw(code) };
        let info = AccountInfo::new(parse_u256("prestate balance", &acc.balance)?, acc.nonce, bytecode.hash_slow(), bytecode);
        db.insert_account_info(addr, info);
        for [k, v] in &acc.storage {
            let _ = db.insert_account_storage(addr, parse_u256("prestate storage key", k)?, parse_u256("prestate storage value", v)?);
        }
    }

    let mut cfg = CfgEnv::new();
    cfg.set_spec_and_mainnet_gas_params(spec);
    cfg = cfg.disable_tx_chain_id_check();
    cfg.chain_id = 1;

    let prevrandao = match blk.prevrandao.as_deref() {
        Some(s) => s.parse::<B256>().map_err(|e| format!("invalid prevrandao: {e}"))?,
        None => B256::ZERO,
    };
    let difficulty = parse_u256("difficulty", blk.difficulty.as_deref().unwrap_or_default())?;
    let tx_envs = blk
        .transactions
        .iter()
        .enumerate()
        .map(|(i, tx)| decode_tx(tx).map_err(|e| format!("transaction {i}: {e}")))
        .collect::<Result<Vec<_>, _>>()?;

    let block_env = BlockEnv {
        number: U256::from(blk.number),
        beneficiary: parse_addr("coinbase", &blk.coinbase)?,
        timestamp: U256::from(blk.timestamp),
        gas_limit: blk.gas_limit,
        basefee: blk.basefee,
        difficulty,
        prevrandao: Some(prevrandao),
        ..BlockEnv::default()
    };

    let mut evm = Context::mainnet()
        .with_db(db)
        .with_cfg(cfg)
        .with_block(block_env)
        .build_mainnet();

    let t0 = Instant::now();
    let mut blk_gas: u128 = 0;
    let mut mismatches: u64 = 0;
    for (tx, tx_env) in blk.transactions.iter().zip(tx_envs) {
        match evm.transact_commit(tx_env) {
            Ok(res) => {
                let (ok, gas_used) = match res {
                    ExecutionResult::Success { gas, .. } => (true, gas.tx_gas_used()),
                    ExecutionResult::Revert { gas, .. } => (false, gas.tx_gas_used()),
                    ExecutionResult::Halt { gas, .. } => (false, gas.tx_gas_used()),
                };
                blk_gas += gas_used as u128;
                if let Some(exp_g) = tx.expected_gas_used {
                    if gas_used != exp_g { mismatches += 1; }
                }
                if let Some(exp_ok) = tx.expected_success {
                    if ok != exp_ok { mismatches += 1; }
                }
            }
            Err(_) => {
                mismatches += 1;
            }
        }
    }
    let dt_ns = t0.elapsed().as_nanos();
    Ok((blk.transactions.len() as u64, blk_gas, dt_ns, mismatches))
}

fn main() {
    let cli = parse_cli();

    if cli.dry_run {
        let milestones = [
            (0u64, 1_438_269_988u64),
            (1_150_000, 1_457_981_393),
            (2_463_000, 1_476_796_771),
            (2_675_000, 1_479_831_344),
            (4_370_000, 1_508_131_331),
            (7_280_000, 1_551_383_681),
            (9_069_000, 1_575_807_909),
            (12_244_000, 1_618_481_223),
            (12_965_000, 1_628_166_822),
            (15_537_394, 1_663_224_179),
            (17_034_870, 1_681_338_455),
            (19_426_587, 1_710_338_135),
            (22_431_084, 1_746_612_311),
            (23_935_694, 1_764_798_551),
        ];
        println!("{{");
        println!("  \"status\": \"dry_run_ok\",");
        println!("  \"manual_only_gate\": \"ARMED (requires --i-know-full-chain-is-expensive AND CONFIRM_FULL_CHAIN_REPLAY=1)\",");
        println!("  \"range\": \"{}..={}\",", cli.start_block, cli.end_block);
        println!("  \"hardfork_schedule\": [");
        for (idx, (bn, ts)) in milestones.iter().enumerate() {
            let spec = mainnet_spec_for_block(*bn, *ts, cli.amsterdam_time);
            let comma = if idx + 1 < milestones.len() { "," } else { "" };
            println!("    {{\"block\": {}, \"timestamp\": {}, \"spec\": \"{}\"}}{}", bn, ts, spec_name(spec), comma);
        }
        println!("  ]");
        println!("}}");
        return;
    }

    // Strict dual manual-only gate: prevent accidental automated or CI invocation.
    let env_confirmed = env::var("CONFIRM_FULL_CHAIN_REPLAY").map(|v| v == "1").unwrap_or(false);
    if !cli.explicit_ack || !env_confirmed {
        eprintln!(
            "REFUSING TO RUN: Full-chain revm replay is strictly MANUAL-ONLY because it is extremely expensive.\n\
             To run intentionally, pass BOTH:\n\
               1) Environment variable: CONFIRM_FULL_CHAIN_REPLAY=1\n\
               2) CLI flag:             --i-know-full-chain-is-expensive\n\
             (Or pass --dry-run to validate the hardfork schedule without executing.)"
        );
        process::exit(3);
    }

    let jsonl_path = cli.blocks_jsonl.as_ref().unwrap_or_else(|| {
        eprintln!("Missing --blocks-jsonl <path> (NDJSON stream of blocks with prestate).");
        process::exit(2);
    });

    let mut cp = load_or_init_checkpoint(&cli.checkpoint_path, cli.start_block, cli.end_block);
    let file = File::open(jsonl_path).expect("open blocks jsonl");
    let reader = BufReader::new(file);
    if let Err(e) = replay_blocks(reader, &cli, &mut cp) {
        eprintln!("Replay failed: {e}");
        process::exit(1);
    }

    save_checkpoint(&cli.checkpoint_path, &cp);
    println!("{}", serde_json::to_string_pretty(&cp).expect("serialize final"));
}

fn replay_blocks<R: BufRead>(reader: R, cli: &Cli, cp: &mut Checkpoint) -> Result<(), String> {
    let resume_after = cp.last_completed_block;
    let mut db = InMemoryDB::default();
    let mut processed_since_cp: u64 = 0;

    for line in reader.lines() {
        let line = line.expect("read line");
        if line.trim().is_empty() { continue; }
        let blk: StreamBlock = serde_json::from_str(&line).expect("parse block json");
        if blk.number < cli.start_block || blk.number > cli.end_block { continue; }
        let spec = mainnet_spec_for_block(blk.number, blk.timestamp, cli.amsterdam_time);
        let (txs, gas, dt_ns, mm) = execute_block(&mut db, &blk, spec)
            .map_err(|e| format!("block {}: {e}", blk.number))?;
        // Checkpoints hold counters, not EVM state: re-execute completed blocks to
        // rebuild the state later blocks depend on, without counting them twice.
        if resume_after.is_some_and(|last| blk.number <= last) { continue; }

        let entry = cp.per_fork.entry(spec_name(spec).to_string()).or_default();
        entry.blocks += 1;
        entry.transactions += txs;
        entry.gas_used += gas;
        entry.exec_ns += dt_ns;
        entry.parity_mismatches += mm;

        cp.total_blocks += 1;
        cp.total_transactions += txs;
        cp.total_gas += gas;
        cp.total_exec_ns += dt_ns;
        cp.parity_mismatches += mm;
        cp.last_completed_block = Some(blk.number);
        processed_since_cp += 1;

        if processed_since_cp >= cli.checkpoint_every {
            save_checkpoint(&cli.checkpoint_path, &cp);
            processed_since_cp = 0;
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mainnet_hardfork_boundaries_are_exact() {
        assert_eq!(mainnet_spec_for_block(0, 1_438_269_988, None), SpecId::FRONTIER);
        assert_eq!(mainnet_spec_for_block(1_149_999, 1_457_981_390, None), SpecId::FRONTIER);
        assert_eq!(mainnet_spec_for_block(1_150_000, 1_457_981_393, None), SpecId::HOMESTEAD);
        assert_eq!(mainnet_spec_for_block(2_463_000, 1_476_796_771, None), SpecId::TANGERINE);
        assert_eq!(mainnet_spec_for_block(2_675_000, 1_479_831_344, None), SpecId::SPURIOUS_DRAGON);
        assert_eq!(mainnet_spec_for_block(4_370_000, 1_508_131_331, None), SpecId::BYZANTIUM);
        assert_eq!(mainnet_spec_for_block(7_280_000, 1_551_383_681, None), SpecId::PETERSBURG);
        assert_eq!(mainnet_spec_for_block(9_069_000, 1_575_807_909, None), SpecId::ISTANBUL);
        assert_eq!(mainnet_spec_for_block(12_244_000, 1_618_481_223, None), SpecId::BERLIN);
        assert_eq!(mainnet_spec_for_block(12_965_000, 1_628_166_822, None), SpecId::LONDON);
        assert_eq!(mainnet_spec_for_block(15_537_394, 1_663_224_179, None), SpecId::MERGE);
        assert_eq!(mainnet_spec_for_block(17_034_870, 1_681_338_455, None), SpecId::SHANGHAI);
        assert_eq!(mainnet_spec_for_block(19_426_587, 1_710_338_135, None), SpecId::CANCUN);
        assert_eq!(mainnet_spec_for_block(22_431_084, 1_746_612_311, None), SpecId::PRAGUE);
        assert_eq!(mainnet_spec_for_block(23_935_694, 1_764_798_551, None), SpecId::OSAKA);
        assert_eq!(mainnet_spec_for_block(27_000_000, 1_800_000_000, Some(1_800_000_000)), SpecId::AMSTERDAM);
    }

    #[test]
    fn amsterdam_requires_a_configured_activation_timestamp() {
        let activation = 1_800_000_000;
        let fork = |time, config| mainnet_spec_for_block(25_000_000, time, config);

        assert_eq!(spec_name(fork(activation - 1, Some(activation))), "OSAKA");
        assert_eq!(spec_name(fork(activation, Some(activation))), "AMSTERDAM");
        assert_eq!(spec_name(fork(activation, None)), "OSAKA");
    }

    #[test]
    fn executes_synthetic_block_in_revm_with_zero_mismatch() {
        let mut db = InMemoryDB::default();
        let blk = StreamBlock {
            number: 23_935_694,
            timestamp: 1_764_798_551,
            coinbase: "0x0000000000000000000000000000000000000000".into(),
            gas_limit: 30_000_000,
            basefee: 0,
            difficulty: None,
            prevrandao: None,
            prestate: vec![
                StreamAccount {
                    address: "0x1111111111111111111111111111111111111111".into(),
                    balance: "0x1000000000000000000".into(),
                    nonce: 0,
                    code: "0x".into(),
                    storage: vec![],
                },
                StreamAccount {
                    address: "0x2222222222222222222222222222222222222222".into(),
                    balance: "0x0".into(),
                    nonce: 0,
                    code: "0x602a5f5260205ff3".into(),
                    storage: vec![],
                },
            ],
            transactions: vec![StreamTx {
                caller: "0x1111111111111111111111111111111111111111".into(),
                to: Some("0x2222222222222222222222222222222222222222".into()),
                value: "0x0".into(),
                input: "0x".into(),
                gas_limit: 100_000,
                gas_price: "0x0".into(),
                nonce: 0,
                access_list: None,
                expected_gas_used: Some(21016),
                expected_success: Some(true),
            }],
        };
        let (txs, gas, _ns, mm) = execute_block(&mut db, &blk, SpecId::OSAKA).unwrap();
        assert_eq!(txs, 1);
        assert_eq!(gas, 21016);
        assert_eq!(mm, 0);
    }

    fn call_block() -> serde_json::Value {
        serde_json::json!({
            "number": 23_935_694,
            "timestamp": 1_764_798_551,
            "coinbase": "0x0000000000000000000000000000000000000000",
            "gas_limit": 30_000_000,
            "basefee": 0,
            "prestate": [{
                "address": "0x1111111111111111111111111111111111111111",
                "balance": "0x1000",
                "nonce": 0
            }],
            "transactions": [{
                "caller": "0x1111111111111111111111111111111111111111",
                "to": "0x2222222222222222222222222222222222222222",
                "value": "0x0",
                "input": "0x",
                "gas_limit": 100_000,
                "gas_price": "0x0",
                "nonce": 0
            }]
        })
    }

    fn execute_json(block: serde_json::Value, spec: SpecId) -> Result<(u64, u128, u128, u64), String> {
        let blk: StreamBlock = serde_json::from_value(block).expect("decode block");
        execute_block(&mut InMemoryDB::default(), &blk, spec)
    }

    #[test]
    fn access_list_gas_is_charged() {
        let address = "0x3333333333333333333333333333333333333333";
        let mut block = call_block();
        block["transactions"][0]["access_list"] = serde_json::json!([{ "address": address, "storage_keys": ["0x1"] }]);
        assert_eq!(execute_json(block, SpecId::OSAKA).unwrap().1, 25_300);

        let mut block = call_block();
        block["transactions"][0]["accessList"] = serde_json::json!([{ "address": address, "storageKeys": [] }]);
        assert_eq!(execute_json(block, SpecId::OSAKA).unwrap().1, 23_400);
    }

    #[test]
    fn difficulty_opcode_reads_the_block_value() {
        // Stores (DIFFICULTY == 2000) in slot 0: storing 1 costs 22,100 gas, storing 0 costs 2,200.
        let mut block = call_block();
        block["number"] = serde_json::json!(13_000_000);
        block["timestamp"] = serde_json::json!(1_628_700_000);
        block["difficulty"] = "0x7d0".into();
        block["prestate"].as_array_mut().unwrap().push(serde_json::json!({
            "address": "0x2222222222222222222222222222222222222222",
            "balance": "0x0",
            "nonce": 1,
            "code": "0x446107d01460005500"
        }));
        assert_eq!(execute_json(block, SpecId::LONDON).unwrap().1, 43_111);
    }

    #[test]
    fn malformed_fields_are_rejected_and_empty_values_are_allowed() {
        for (path, bad, field) in [
            ("/coinbase", "0x1234", "coinbase"),
            ("/prestate/0/balance", "0xzz", "prestate balance"),
            ("/transactions/0/to", "0x1234", "transaction 0: invalid to"),
            ("/transactions/0/value", "0xzz", "transaction 0: invalid value"),
            ("/transactions/0/input", "0x123", "transaction 0: invalid input"),
        ] {
            let mut block = call_block();
            *block.pointer_mut(path).unwrap() = bad.into();
            let err = execute_json(block, SpecId::OSAKA).unwrap_err();
            assert!(err.contains(field), "{path}: {err}");
        }

        let mut block = call_block();
        block["transactions"][0]["value"] = "".into();
        block["transactions"][0]["input"] = "".into();
        assert_eq!(execute_json(block, SpecId::OSAKA).unwrap().1, 21_000);
    }

    #[test]
    fn resumed_run_matches_uninterrupted_run() {
        let mut first = call_block();
        first["number"] = serde_json::json!(1);
        first["timestamp"] = serde_json::json!(1_438_270_000);
        first["transactions"][0]["value"] = "0x100".into();
        let mut second = first.clone();
        second["number"] = serde_json::json!(2);
        second["prestate"] = serde_json::json!([]);
        second["transactions"][0]["caller"] = "0x2222222222222222222222222222222222222222".into();
        second["transactions"][0]["to"] = "0x3333333333333333333333333333333333333333".into();
        let stream = format!("{first}\n{second}\n");

        let cli = parse_args(&["replay".to_string()]).unwrap();
        let new_checkpoint = || load_or_init_checkpoint(Path::new("/nonexistent/checkpoint.json"), 0, 2);
        let mut full = new_checkpoint();
        replay_blocks(stream.as_bytes(), &cli, &mut full).unwrap();
        let mut resumed = new_checkpoint();
        replay_blocks(first.to_string().as_bytes(), &cli, &mut resumed).unwrap();
        replay_blocks(stream.as_bytes(), &cli, &mut resumed).unwrap();

        for cp in [&full, &resumed] {
            assert_eq!((cp.total_blocks, cp.total_transactions, cp.total_gas, cp.parity_mismatches), (2, 2, 42_000, 0));
        }
    }

    #[test]
    fn missing_option_values_are_usage_errors() {
        for option in [
            "--start-block",
            "--end-block",
            "--blocks-jsonl",
            "--checkpoint",
            "--amsterdam-time",
            "--checkpoint-every",
        ] {
            let args = ["replay", "--dry-run", option].map(String::from);
            assert_eq!(parse_args(&args).err(), Some(format!("Missing value for {option}")));
        }
    }
}
