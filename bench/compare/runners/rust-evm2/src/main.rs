#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

use alloy_consensus::{TxLegacy, transaction::Recovered};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256};
use evm2::{
    BaseEvmTypes, Evm, ExecutionConfig, Precompiles, SpecId, Version,
    bytecode::Bytecode,
    env::{BlockEnv, BlockEnvExt},
    ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry},
    evm::{AccountInfo, EmptyDB, InMemoryDB},
};
use serde::Deserialize;
use std::{env, fs, hint::black_box, time::Instant};

#[cfg(feature = "jit")]
use alloy_primitives::map::B256Map;
#[cfg(feature = "jit")]
use evm2::{
    InterpreterRunner,
    interpreter::{InstrStop, Interpreter},
};
#[cfg(feature = "jit")]
use evm2_jit_context::{EvmCompilerFn, can_run_compiled};
#[cfg(feature = "jit")]
use evm2_jit_runtime::{EvmCompiler, OptimizationLevel};
#[cfg(feature = "jit")]
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};

#[derive(Deserialize)]
struct JsonBlock {
    number: String,
    timestamp: String,
    coinbase: String,
    basefee: String,
    prevrandao: String,
    gas_limit: String,
    chain_id: String,
}

#[derive(Deserialize)]
struct JsonAccount {
    address: String,
    balance: String,
    nonce: u64,
    code: String,
    storage: Vec<[String; 2]>,
}

#[derive(Deserialize)]
struct JsonTx {
    caller: String,
    to: String,
    value: String,
    input: String,
    gas_limit: String,
    gas_price: String,
    nonce: u64,
}

#[derive(Deserialize)]
struct JsonWorkload {
    name: String,
    hardfork: String,
    block: JsonBlock,
    accounts: Vec<JsonAccount>,
    tx: JsonTx,
}

struct SeedAccount {
    address: Address,
    balance: U256,
    nonce: u64,
    raw_code: Bytes,
    storage: Vec<(U256, U256)>,
}

struct Opts {
    workload: String,
    engine: String,
    mode: String,
    warmup: usize,
    min_samples: usize,
    max_samples: usize,
    target_ms: u64,
    tx_commit: bool,
    jit_opt: String,
}

fn parse_args() -> Opts {
    let args: Vec<String> = env::args().collect();
    let mut opts = Opts {
        workload: String::new(),
        engine: "evm2".into(),
        mode: "warm".into(),
        warmup: 20,
        min_samples: 15,
        max_samples: 200,
        target_ms: 1500,
        tx_commit: false,
        jit_opt: "default".into(),
    };
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--workload" => {
                i += 1;
                opts.workload = args[i].clone();
            }
            "--engine" => {
                i += 1;
                opts.engine = args[i].clone();
            }
            "--mode" => {
                i += 1;
                opts.mode = args[i].clone();
            }
            "--warmup" => {
                i += 1;
                opts.warmup = args[i].parse().unwrap();
            }
            "--min-samples" => {
                i += 1;
                opts.min_samples = args[i].parse().unwrap();
            }
            "--max-samples" => {
                i += 1;
                opts.max_samples = args[i].parse().unwrap();
            }
            "--iterations" => {
                i += 1;
                let n: usize = args[i].parse().unwrap();
                opts.min_samples = n;
                opts.max_samples = n;
            }
            "--target-ms" => {
                i += 1;
                opts.target_ms = args[i].parse().unwrap();
            }
            "--tx-commit" => {
                opts.tx_commit = true;
            }
            "--jit-opt" => {
                i += 1;
                opts.jit_opt = args[i].clone();
            }
            other => panic!("unknown arg: {other}"),
        }
        i += 1;
    }
    assert!(!opts.workload.is_empty(), "--workload required");
    if let Err(e) = validate_opts(&opts) {
        eprintln!("error: {e}");
        std::process::exit(2);
    }
    opts
}

fn validate_opts(opts: &Opts) -> Result<(), String> {
    if !matches!(opts.mode.as_str(), "warm" | "cold" | "init" | "jit") {
        return Err(format!("unknown --mode: {} (expected warm, cold, init or jit)", opts.mode));
    }
    if opts.max_samples == 0 {
        return Err("--max-samples must be at least 1 (also set by --iterations)".into());
    }
    Ok(())
}

fn trim_hex(s: &str) -> &str {
    s.trim()
        .strip_prefix("0x")
        .or_else(|| s.trim().strip_prefix("0X"))
        .unwrap_or(s.trim())
}

fn parse_u64(s: &str) -> u64 {
    let h = trim_hex(s);
    if h.is_empty() {
        0
    } else {
        u64::from_str_radix(h, 16).unwrap()
    }
}

fn parse_u128(s: &str) -> u128 {
    let h = trim_hex(s);
    if h.is_empty() {
        0
    } else {
        u128::from_str_radix(h, 16).unwrap()
    }
}

fn parse_u256(s: &str) -> U256 {
    let h = trim_hex(s);
    if h.is_empty() {
        U256::ZERO
    } else {
        U256::from_str_radix(h, 16).unwrap()
    }
}

fn parse_addr(s: &str) -> Address {
    s.parse().unwrap()
}

fn parse_b256(s: &str) -> B256 {
    s.parse().unwrap()
}

fn parse_bytes(s: &str) -> Bytes {
    let h = trim_hex(s);
    if h.is_empty() {
        Bytes::new()
    } else {
        Bytes::from(hex::decode(h).unwrap())
    }
}

fn parse_spec(s: &str) -> Option<SpecId> {
    Some(match s {
        "FRONTIER" => SpecId::FRONTIER,
        "HOMESTEAD" | "DAO" => SpecId::HOMESTEAD,
        "TANGERINE_WHISTLE" | "TANGERINE" => SpecId::TANGERINE,
        "SPURIOUS_DRAGON" => SpecId::SPURIOUS_DRAGON,
        "BYZANTIUM" => SpecId::BYZANTIUM,
        "PETERSBURG" => SpecId::PETERSBURG,
        "ISTANBUL" | "MUIR_GLACIER" => SpecId::ISTANBUL,
        "BERLIN" => SpecId::BERLIN,
        "LONDON" | "ARROW_GLACIER" | "GRAY_GLACIER" => SpecId::LONDON,
        "MERGE" | "PARIS" => SpecId::MERGE,
        "SHANGHAI" => SpecId::SHANGHAI,
        "CANCUN" => SpecId::CANCUN,
        "PRAGUE" => SpecId::PRAGUE,
        "OSAKA" => SpecId::OSAKA,
        "AMSTERDAM" | "GLAMSTERDAM" => SpecId::AMSTERDAM,
        _ => return None,
    })
}

fn parse_accounts(w: &JsonWorkload) -> Vec<SeedAccount> {
    w.accounts
        .iter()
        .map(|acc| SeedAccount {
            address: parse_addr(&acc.address),
            balance: parse_u256(&acc.balance),
            nonce: acc.nonce,
            raw_code: parse_bytes(&acc.code),
            storage: acc
                .storage
                .iter()
                .map(|[k, v]| (parse_u256(k), parse_u256(v)))
                .collect(),
        })
        .collect()
}

fn build_db(accounts: &[SeedAccount], preanalyze: bool) -> InMemoryDB {
    let mut db = InMemoryDB::default();
    for acc in accounts {
        let bytecode = Bytecode::from_stored(acc.raw_code.clone());
        if preanalyze {
            let _ = bytecode.legacy_jump_table();
        }
        let mut info = AccountInfo::default().with_code(bytecode);
        info.balance = acc.balance;
        info.nonce = acc.nonce;
        db.insert_account_info(&acc.address, info);
        for &(k, v) in &acc.storage {
            db.insert_account_storage(&acc.address, &k, &v);
        }
    }
    db
}

fn seed_overlay(evm: &mut Evm<'static, BaseEvmTypes>, accounts: &[SeedAccount], preanalyze: bool) {
    let overlay = evm.overlay_db_mut();
    for acc in accounts {
        let bytecode = Bytecode::from_stored(acc.raw_code.clone());
        if preanalyze {
            let _ = bytecode.legacy_jump_table();
        }
        let mut info = AccountInfo::default().with_code(bytecode);
        info.balance = acc.balance;
        info.nonce = acc.nonce;
        overlay.insert_account_info(&acc.address, info);
        for &(k, v) in &acc.storage {
            overlay.insert_account_storage(&acc.address, &k, &v);
        }
    }
}

fn build_block(w: &JsonWorkload) -> BlockEnv {
    let prev: U256 = parse_b256(&w.block.prevrandao).into();
    BlockEnvExt {
        number: parse_u256(&w.block.number),
        beneficiary: parse_addr(&w.block.coinbase),
        timestamp: parse_u256(&w.block.timestamp),
        gas_limit: parse_u256(&w.block.gas_limit),
        basefee: parse_u256(&w.block.basefee),
        difficulty: U256::ZERO,
        prevrandao: prev,
        ..BlockEnvExt::default()
    }
}

fn build_tx(w: &JsonWorkload) -> RecoveredTxEnvelope {
    let tx = TxLegacy {
        chain_id: None,
        nonce: w.tx.nonce,
        gas_price: parse_u128(&w.tx.gas_price),
        gas_limit: parse_u64(&w.tx.gas_limit),
        to: TxKind::Call(parse_addr(&w.tx.to)),
        value: parse_u256(&w.tx.value),
        input: parse_bytes(&w.tx.input),
    };
    Recovered::new_unchecked(TxEnvelope::Legacy(tx), parse_addr(&w.tx.caller))
}

#[cfg(feature = "jit")]
fn parse_jit_opt(s: &str) -> OptimizationLevel {
    match s {
        "none" | "0" => OptimizationLevel::None,
        "less" | "1" => OptimizationLevel::Less,
        "default" | "2" => OptimizationLevel::Default,
        "aggressive" | "3" => OptimizationLevel::Aggressive,
        other => panic!("unknown --jit-opt: {other}"),
    }
}

#[cfg(feature = "jit")]
#[derive(Clone, Debug)]
struct FixedJitRunner {
    single: Option<(B256, EvmCompilerFn)>,
    functions: Arc<B256Map<EvmCompilerFn>>,
    native_hits: Arc<AtomicU64>,
    fallback_hits: Arc<AtomicU64>,
}

#[cfg(feature = "jit")]
impl FixedJitRunner {
    fn new(functions: Arc<B256Map<EvmCompilerFn>>) -> Self {
        let single = if functions.len() == 1 {
            functions.iter().next().map(|(&h, &f)| (h, f))
        } else {
            None
        };
        Self {
            single,
            functions,
            native_hits: Arc::new(AtomicU64::new(0)),
            fallback_hits: Arc::new(AtomicU64::new(0)),
        }
    }
}

#[cfg(feature = "jit")]
impl InterpreterRunner<BaseEvmTypes> for FixedJitRunner {
    fn run<'frame, 'host>(
        &self,
        interpreter: &mut Interpreter<'frame, 'host, BaseEvmTypes>,
        host: &mut Evm<'host, BaseEvmTypes>,
    ) -> Option<InstrStop> {
        if !can_run_compiled(interpreter) {
            self.fallback_hits.fetch_add(1, Ordering::Relaxed);
            return None;
        }
        let hash = interpreter.original_bytecode_hash();
        let func = if let Some((h, f)) = self.single {
            if h == hash {
                f
            } else {
                self.fallback_hits.fetch_add(1, Ordering::Relaxed);
                return None;
            }
        } else {
            match self.functions.get(&hash) {
                Some(&f) => f,
                None => {
                    self.fallback_hits.fetch_add(1, Ordering::Relaxed);
                    return None;
                }
            }
        };
        self.native_hits.fetch_add(1, Ordering::Relaxed);
        interpreter.prepare_run(host);
        Some(unsafe { func.call_with_interpreter(interpreter) })
    }
}

// Returns `s` as a quoted, escaped JSON string literal.
fn json_str(s: &str) -> String {
    serde_json::to_string(s).expect("serialize JSON string")
}

fn emit_failure(opts: &Opts, w: &JsonWorkload, gas_used: u64, reason: &str) {
    println!(
        "{{\"engine\":{},\"workload\":{},\"mode\":{},\"status\":\"failed\",\"hardfork\":{},\"success\":false,\"gas_used\":{},\"reason\":{}}}",
        json_str(&opts.engine),
        json_str(&w.name),
        json_str(&opts.mode),
        json_str(&w.hardfork),
        gas_used,
        json_str(reason)
    );
}

fn emit_success(
    opts: &Opts,
    w: &JsonWorkload,
    gas_used: u64,
    output: &[u8],
    warmup_runs: usize,
    samples: &[u64],
    compile_ns: Option<u64>,
    jit_compiled: bool,
) {
    let mut sorted = samples.to_vec();
    sorted.sort_unstable();
    let n = sorted.len();
    let median_ns = if n % 2 == 1 {
        sorted[n / 2] as f64
    } else {
        (sorted[n / 2 - 1] as f64 + sorted[n / 2] as f64) / 2.0
    };
    let sum: u128 = sorted.iter().map(|&v| v as u128).sum();
    let mean_ns = sum as f64 / n as f64;
    let min_ns = sorted[0] as f64;
    let max_ns = sorted[n - 1] as f64;
    let p25_ns = sorted[n / 4] as f64;
    let p75_ns = sorted[(n * 3) / 4] as f64;
    let iqr_ns = p75_ns - p25_ns;
    let p95_idx = ((n * 95 + 99) / 100).saturating_sub(1).min(n - 1);
    let p95_ns = sorted[p95_idx] as f64;
    let mgas_per_sec = if median_ns > 0.0 {
        (gas_used as f64 * 1000.0) / median_ns
    } else {
        0.0
    };

    let compile_json = match compile_ns {
        Some(v) => v.to_string(),
        None => "null".to_string(),
    };
    let samples_str: Vec<String> = samples.iter().map(|v| v.to_string()).collect();
    println!(
        "{{\"engine\":{},\"workload\":{},\"mode\":{},\"status\":\"ok\",\"hardfork\":{},\"success\":true,\"gas_used\":{},\"output_hex\":\"0x{}\",\"jit_compiled\":{},\"compile_ns\":{},\"warmup_runs\":{},\"sample_count\":{},\"median_ns\":{:.2},\"mean_ns\":{:.2},\"min_ns\":{:.2},\"max_ns\":{:.2},\"p25_ns\":{:.2},\"p75_ns\":{:.2},\"iqr_ns\":{:.2},\"p95_ns\":{:.2},\"mgas_per_sec\":{:.2},\"samples_ns\":[{}]}}",
        json_str(&opts.engine),
        json_str(&w.name),
        json_str(&opts.mode),
        json_str(&w.hardfork),
        gas_used,
        hex::encode(output),
        jit_compiled,
        compile_json,
        warmup_runs,
        n,
        median_ns,
        mean_ns,
        min_ns,
        max_ns,
        p25_ns,
        p75_ns,
        iqr_ns,
        p95_ns,
        mgas_per_sec,
        samples_str.join(",")
    );
}

fn main() {
    let opts = parse_args();
    let content = fs::read_to_string(&opts.workload).expect("read workload json");
    let w: JsonWorkload = serde_json::from_str(&content).expect("parse workload json");
    let spec = match parse_spec(&w.hardfork) {
        Some(s) => s,
        None => {
            println!(
                "{{\"engine\":{},\"workload\":{},\"mode\":{},\"status\":\"unsupported_hardfork\",\"hardfork\":{},\"success\":false,\"gas_used\":0,\"reason\":\"unsupported hardfork\"}}",
                json_str(&opts.engine),
                json_str(&w.name),
                json_str(&opts.mode),
                json_str(&w.hardfork)
            );
            return;
        }
    };
    let mut version = Version::new(spec);
    version.chain_id = parse_u64(&w.block.chain_id);
    let exec_cfg = ExecutionConfig::<BaseEvmTypes>::for_spec_and_version(spec, version);
    // Construct shared immutable TxRegistry once outside timing loops (TxRegistry is an Arc wrapper).
    // Precompiles::base(spec) returns a borrowed static table (zero allocation).
    let tx_registry = ethereum_tx_registry(spec);
    let _ = Precompiles::<BaseEvmTypes>::base(spec); // warm OnceLock outside timer
    let block = build_block(&w);
    let tx = build_tx(&w);
    let accounts = parse_accounts(&w);
    let is_cold = opts.mode == "cold";
    let is_init = opts.mode == "init";
    let is_jit = opts.engine == "evm2-jit" || opts.mode == "jit";

    if is_init {
        let warmups = opts.warmup.min(20);
        for _ in 0..warmups {
            let evm = Evm::<BaseEvmTypes>::new_with_execution_config(
                exec_cfg.clone(),
                spec,
                block,
                tx_registry.clone(),
                EmptyDB::default(),
                Precompiles::base(spec),
            );
            black_box(evm);
        }
        let mut samples = Vec::with_capacity(opts.max_samples);
        let target_ns = opts.target_ms * 1_000_000;
        let mut elapsed_ns: u64 = 0;
        while samples.len() < opts.max_samples {
            if samples.len() >= opts.min_samples && elapsed_ns >= target_ns {
                break;
            }
            let t0 = Instant::now();
            let evm = Evm::<BaseEvmTypes>::new_with_execution_config(
                exec_cfg.clone(),
                spec,
                block,
                tx_registry.clone(),
                EmptyDB::default(),
                Precompiles::base(spec),
            );
            let dt = t0.elapsed().as_nanos() as u64;
            black_box(evm);
            samples.push(dt);
            elapsed_ns += dt;
        }
        emit_success(&opts, &w, 0, &[], warmups, &samples, None, false);
        return;
    }

    #[cfg(not(feature = "jit"))]
    if is_jit {
        emit_failure(&opts, &w, 0, "evm2-jit feature not enabled in this build");
        return;
    }

    #[cfg(feature = "jit")]
    let mut _compiler_guard = None;
    #[cfg(feature = "jit")]
    let mut jit_runner: Option<FixedJitRunner> = None;
    let mut compile_ns: Option<u64> = None;
    let mut jit_compiled = false;

    if is_jit && !is_cold {
        #[cfg(feature = "jit")]
        {
            let opt_level = parse_jit_opt(&opts.jit_opt);
            let mut compiler = EvmCompiler::new_llvm(false).expect("LLVM JIT init");
            compiler.set_opt_level(opt_level);
            let mut funcs = B256Map::default();
            let t0 = Instant::now();
            for acc in &accounts {
                if acc.raw_code.is_empty() {
                    continue;
                }
                let bc = Bytecode::from_stored(acc.raw_code.clone());
                let hash = bc.hash_slow();
                if funcs.contains_key(&hash) {
                    continue;
                }
                let name = format!("contract_{hash:x}_{spec:?}");
                match unsafe { compiler.jit(&name, acc.raw_code.as_ref(), spec) } {
                    Ok(func) => {
                        compiler.clear_ir().expect("clear ir");
                        funcs.insert(hash, func);
                    }
                    Err(_) => {
                        compiler.clear_ir().expect("clear ir");
                    }
                }
            }
            if !funcs.is_empty() {
                compile_ns = Some(t0.elapsed().as_nanos() as u64);
                jit_runner = Some(FixedJitRunner::new(Arc::new(funcs)));
                _compiler_guard = Some(compiler);
            }
        }
    }

    // Warm mode default: reuse a single Evm with EmptyDB overlay and call_tx() (eth_call-style
    // zero-commit simulation), symmetric with Guillotine's reused `machine.simulate(call_params)`.
    // Pass --tx-commit to time fresh-Evm + InMemoryDB::clone() + transact().map(ExecutedTx::commit).
    let warm_commit_db = if !is_cold && opts.tx_commit {
        Some(build_db(&accounts, true))
    } else {
        None
    };

    let mut warm_evm = if !is_cold && !opts.tx_commit {
        let mut evm = Evm::<BaseEvmTypes>::new_with_execution_config(
            exec_cfg.clone(),
            spec,
            block,
            tx_registry.clone(),
            EmptyDB::default(),
            Precompiles::base(spec),
        );
        seed_overlay(&mut evm, &accounts, true);
        #[cfg(feature = "jit")]
        if let Some(ref runner) = jit_runner {
            evm.set_interpreter_runner(runner.clone());
        }
        Some(evm)
    } else {
        None
    };

    let mut run_once = |cold: bool| -> Result<(bool, u64, Vec<u8>, u64, Option<u64>, bool), String> {
        if cold {
            let db = build_db(&accounts, false);
            #[cfg(feature = "jit")]
            let mut cold_compiler = if is_jit {
                let mut c = EvmCompiler::new_llvm(false).map_err(|e| format!("{e:?}"))?;
                c.set_opt_level(parse_jit_opt(&opts.jit_opt));
                Some(c)
            } else {
                None
            };
            let t0 = Instant::now();
            let mut evm = Evm::<BaseEvmTypes>::new_with_execution_config(
                exec_cfg.clone(),
                spec,
                block,
                tx_registry.clone(),
                db,
                Precompiles::base(spec),
            );
            #[cfg_attr(not(feature = "jit"), allow(unused_mut))]
            let mut sample_compile_ns: Option<u64> = None;
            #[cfg_attr(not(feature = "jit"), allow(unused_mut))]
            let mut sample_jit_used = false;
            #[cfg(feature = "jit")]
            let mut cold_runner_ref: Option<FixedJitRunner> = None;
            #[cfg(feature = "jit")]
            if let Some(ref mut c) = cold_compiler {
                let tc = Instant::now();
                let mut funcs = B256Map::default();
                for acc in &accounts {
                    if acc.raw_code.is_empty() {
                        continue;
                    }
                    let bc = Bytecode::from_stored(acc.raw_code.clone());
                    let hash = bc.hash_slow();
                    if funcs.contains_key(&hash) {
                        continue;
                    }
                    let name = format!("cold_{hash:x}_{spec:?}");
                    if let Ok(func) = unsafe { c.jit(&name, acc.raw_code.as_ref(), spec) } {
                        let _ = c.clear_ir();
                        funcs.insert(hash, func);
                    } else {
                        let _ = c.clear_ir();
                    }
                }
                if !funcs.is_empty() {
                    sample_compile_ns = Some(tc.elapsed().as_nanos() as u64);
                    let r = FixedJitRunner::new(Arc::new(funcs));
                    evm.set_interpreter_runner(r.clone());
                    cold_runner_ref = Some(r);
                }
            }
            let res = black_box(evm.call_tx(&tx)).map_err(|e| format!("{e:?}"))?;
            let dt = t0.elapsed().as_nanos() as u64;
            #[cfg(feature = "jit")]
            if let Some(r) = cold_runner_ref {
                sample_jit_used = r.native_hits.load(Ordering::Relaxed) > 0
                    && r.fallback_hits.load(Ordering::Relaxed) == 0;
            }
            Ok((
                res.is_success(),
                res.tx_gas_used(),
                res.output.to_vec(),
                dt,
                sample_compile_ns,
                sample_jit_used,
            ))
        } else if let Some(ref mut evm) = warm_evm {
            let t0 = Instant::now();
            let res = black_box(evm.call_tx(&tx)).map_err(|e| format!("{e:?}"))?;
            let dt = t0.elapsed().as_nanos() as u64;
            Ok((res.is_success(), res.tx_gas_used(), res.output.to_vec(), dt, None, false))
        } else {
            let db = warm_commit_db.as_ref().expect("warm_commit_db").clone();
            let mut evm = Evm::<BaseEvmTypes>::new_with_execution_config(
                exec_cfg.clone(),
                spec,
                block,
                tx_registry.clone(),
                db,
                Precompiles::base(spec),
            );
            #[cfg(feature = "jit")]
            if let Some(ref runner) = jit_runner {
                evm.set_interpreter_runner(runner.clone());
            }
            let t0 = Instant::now();
            let res = black_box(evm.transact(&tx).map(evm2::ExecutedTx::commit))
                .map_err(|e| format!("{e:?}"))?;
            let dt = t0.elapsed().as_nanos() as u64;
            Ok((res.is_success(), res.tx_gas_used(), res.output.to_vec(), dt, None, false))
        }
    };

    let (ok, ref_gas, ref_out, preflight_ns, cold_comp_ns, cold_jit_used) = match run_once(is_cold) {
        Ok(v) => v,
        Err(e) => {
            emit_failure(&opts, &w, 0, &e);
            return;
        }
    };
    if !ok {
        emit_failure(&opts, &w, ref_gas, "preflight reverted or halted");
        return;
    }

    if is_cold && is_jit {
        compile_ns = cold_comp_ns;
        jit_compiled = cold_jit_used;
    } else {
        #[cfg(feature = "jit")]
        if let Some(ref runner) = jit_runner {
            jit_compiled = runner.native_hits.load(Ordering::Relaxed) > 0
                && runner.fallback_hits.load(Ordering::Relaxed) == 0;
        }
    }

    let budget_warmup = if preflight_ns > 0 {
        opts.warmup
            .min((500_000_000 / preflight_ns.max(1)) as usize)
            .max(opts.warmup.min(2))
    } else {
        opts.warmup
    };

    for _ in 0..budget_warmup {
        let (ok, gas, out, _, _, _) = run_once(is_cold).expect("warmup run");
        if !ok || gas != ref_gas || out != ref_out {
            emit_failure(&opts, &w, gas, "warmup non-determinism");
            return;
        }
    }

    let mut samples = Vec::with_capacity(opts.max_samples);
    let target_ns = opts.target_ms * 1_000_000;
    let mut elapsed_ns: u64 = 0;

    while samples.len() < opts.max_samples {
        if samples.len() >= opts.min_samples && elapsed_ns >= target_ns {
            break;
        }
        let (ok, gas, out, dt, c_ns, c_jit) = run_once(is_cold).expect("sample run");
        if !ok || gas != ref_gas || out != ref_out {
            emit_failure(&opts, &w, gas, "sample non-determinism");
            return;
        }
        if is_cold && is_jit {
            if c_ns.is_some() {
                compile_ns = c_ns;
            }
            jit_compiled = jit_compiled && c_jit;
        }
        samples.push(dt);
        elapsed_ns += dt;
    }

    emit_success(
        &opts,
        &w,
        ref_gas,
        &ref_out,
        budget_warmup,
        &samples,
        compile_ns,
        jit_compiled,
    );
}
