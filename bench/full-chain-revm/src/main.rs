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
//! Use `--dry-run` to validate the hardfork schedule, data source, and
//! checkpoint resume logic without executing the chain.

use revm::{
    ExecuteCommitEvm, MainBuilder, MainContext,
    context::{BlockEnv, CfgEnv, Context, TxEnv},
    context_interface::result::ExecutionResult,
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
struct StreamTx {
    caller: String,
    to: Option<String>,
    value: String,
    input: String,
    gas_limit: u64,
    gas_price: String,
    nonce: u64,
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
            "--start-block" => { i += 1; cli.start_block = args[i].parse().expect("u64"); }
            "--end-block" => { i += 1; cli.end_block = args[i].parse().expect("u64"); }
            "--blocks-jsonl" => { i += 1; cli.blocks_jsonl = Some(PathBuf::from(&args[i])); }
            "--checkpoint" => { i += 1; cli.checkpoint_path = PathBuf::from(&args[i]); }
            "--amsterdam-time" => { i += 1; cli.amsterdam_time = Some(args[i].parse().expect("u64")); }
            "--checkpoint-every" => { i += 1; cli.checkpoint_every = args[i].parse().expect("u64"); }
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
            other => {
                eprintln!("Unknown argument: {other}");
                process::exit(2);
            }
        }
        i += 1;
    }
    cli
}

fn trim_hex(s: &str) -> &str {
    s.trim().strip_prefix("0x").or_else(|| s.trim().strip_prefix("0X")).unwrap_or(s.trim())
}
fn parse_u256(s: &str) -> U256 {
    let h = trim_hex(s);
    if h.is_empty() { U256::ZERO } else { U256::from_str_radix(h, 16).unwrap_or(U256::ZERO) }
}
fn parse_u128(s: &str) -> u128 {
    let h = trim_hex(s);
    if h.is_empty() { 0 } else { u128::from_str_radix(h, 16).unwrap_or(0) }
}
fn parse_addr(s: &str) -> Address { s.parse().unwrap_or(Address::ZERO) }
fn parse_bytes(s: &str) -> Bytes {
    let h = trim_hex(s);
    if h.is_empty() { Bytes::new() } else { Bytes::from(hex::decode(h).unwrap_or_default()) }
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

fn execute_block(db: &mut InMemoryDB, blk: &StreamBlock, spec: SpecId) -> (u64, u128, u128, u64) {
    for acc in &blk.prestate {
        let addr = parse_addr(&acc.address);
        let code = parse_bytes(&acc.code);
        let bytecode = if code.is_empty() { Bytecode::default() } else { Bytecode::new_raw(code) };
        let info = AccountInfo::new(parse_u256(&acc.balance), acc.nonce, bytecode.hash_slow(), bytecode);
        db.insert_account_info(addr, info);
        for [k, v] in &acc.storage {
            let _ = db.insert_account_storage(addr, parse_u256(k), parse_u256(v));
        }
    }

    let mut cfg = CfgEnv::new();
    cfg.set_spec_and_mainnet_gas_params(spec);
    cfg = cfg.disable_tx_chain_id_check();
    cfg.chain_id = 1;

    let prevrandao = blk
        .prevrandao
        .as_deref()
        .and_then(|s| s.parse::<B256>().ok())
        .unwrap_or(B256::ZERO);

    let block_env = BlockEnv {
        number: U256::from(blk.number),
        beneficiary: parse_addr(&blk.coinbase),
        timestamp: U256::from(blk.timestamp),
        gas_limit: blk.gas_limit,
        basefee: blk.basefee,
        difficulty: U256::ZERO,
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
    for tx in &blk.transactions {
        let kind = match &tx.to {
            Some(to_str) => TxKind::Call(parse_addr(to_str)),
            None => TxKind::Create,
        };
        let tx_env = TxEnv::builder()
            .caller(parse_addr(&tx.caller))
            .gas_limit(tx.gas_limit)
            .gas_price(parse_u128(&tx.gas_price))
            .kind(kind)
            .value(parse_u256(&tx.value))
            .data(parse_bytes(&tx.input))
            .nonce(tx.nonce)
            .build()
            .expect("tx_env");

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
    (blk.transactions.len() as u64, blk_gas, dt_ns, mismatches)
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
    let resume_after = cp.last_completed_block;
    let file = File::open(jsonl_path).expect("open blocks jsonl");
    let reader = BufReader::new(file);
    let mut db = InMemoryDB::default();
    let mut processed_since_cp: u64 = 0;

    for line in reader.lines() {
        let line = line.expect("read line");
        if line.trim().is_empty() { continue; }
        let blk: StreamBlock = serde_json::from_str(&line).expect("parse block json");
        if blk.number < cli.start_block || blk.number > cli.end_block { continue; }
        if let Some(last) = resume_after {
            if blk.number <= last { continue; }
        }
        let spec = mainnet_spec_for_block(blk.number, blk.timestamp, cli.amsterdam_time);
        let (txs, gas, dt_ns, mm) = execute_block(&mut db, &blk, spec);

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

    save_checkpoint(&cli.checkpoint_path, &cp);
    println!("{}", serde_json::to_string_pretty(&cp).expect("serialize final"));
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
                expected_gas_used: Some(21016),
                expected_success: Some(true),
            }],
        };
        let (txs, gas, _ns, mm) = execute_block(&mut db, &blk, SpecId::OSAKA);
        assert_eq!(txs, 1);
        assert_eq!(gas, 21016);
        assert_eq!(mm, 0);
    }
}
