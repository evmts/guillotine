use alloy_consensus::{TxLegacy, transaction::Recovered};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256};
use evm2::{
    BaseEvmTypes, Evm, ExecutionConfig, Precompiles, SpecId, Version,
    bytecode::Bytecode,
    env::{BlockEnv, BlockEnvExt},
    ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry},
    evm::{AccountInfo, InMemoryDB},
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
use std::sync::Arc;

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

struct Opts {
    workload: String,
    engine: String,
    mode: String,
    warmup: usize,
    min_samples: usize,
    max_samples: usize,
    target_ms: u64,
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
    };
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--workload" => { i += 1; opts.workload = args[i].clone(); }
            "--engine" => { i += 1; opts.engine = args[i].clone(); }
            "--mode" => { i += 1; opts.mode = args[i].clone(); }
            "--warmup" => { i += 1; opts.warmup = args[i].parse().unwrap(); }
            "--min-samples" => { i += 1; opts.min_samples = args[i].parse().unwrap(); }
            "--max-samples" => { i += 1; opts.max_samples = args[i].parse().unwrap(); }
            "--target-ms" => { i += 1; opts.target_ms = args[i].parse().unwrap(); }
            other => panic!("unknown arg: {other}"),
        }
        i += 1;
    }
    assert!(!opts.workload.is_empty(), "--workload required");
    opts
}

fn trim_hex(s: &str) -> &str {
    s.trim().strip_prefix("0x").or_else(|| s.trim().strip_prefix("0X")).unwrap_or(s.trim())
}

fn parse_u64(s: &str) -> u64 {
    let h = trim_hex(s);
    if h.is_empty() { 0 } else { u64::from_str_radix(h, 16).unwrap() }
}

fn parse_u128(s: &str) -> u128 {
    let h = trim_hex(s);
    if h.is_empty() { 0 } else { u128::from_str_radix(h, 16).unwrap() }
}

fn parse_u256(s: &str) -> U256 {
    let h = trim_hex(s);
    if h.is_empty() { U256::ZERO } else { U256::from_str_radix(h, 16).unwrap() }
}

fn parse_addr(s: &str) -> Address {
    s.parse().unwrap()
}

fn parse_b256(s: &str) -> B256 {
    s.parse().unwrap()
}

fn parse_bytes(s: &str) -> Bytes {
    let h = trim_hex(s);
    if h.is_empty() { Bytes::new() } else { Bytes::from(hex::decode(h).unwrap()) }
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

fn build_db(w: &JsonWorkload, preanalyze: bool) -> InMemoryDB {
    let mut db = InMemoryDB::default();
    for acc in &w.accounts {
        let addr = parse_addr(&acc.address);
        let code = parse_bytes(&acc.code);
        let bytecode = Bytecode::from_stored(code);
        if preanalyze {
            let _ = bytecode.legacy_jump_table();
        }
        let mut info = AccountInfo::default().with_code(bytecode);
        info.balance = parse_u256(&acc.balance);
        info.nonce = acc.nonce;
        db.insert_account_info(&addr, info);
        for [k, v] in &acc.storage {
            db.insert_account_storage(&addr, &parse_u256(k), &parse_u256(v));
        }
    }
    db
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
#[derive(Clone, Debug)]
struct FixedJitRunner {
    functions: Arc<B256Map<EvmCompilerFn>>,
}

#[cfg(feature = "jit")]
impl InterpreterRunner<BaseEvmTypes> for FixedJitRunner {
    fn run<'frame, 'host>(
        &self,
        interpreter: &mut Interpreter<'frame, 'host, BaseEvmTypes>,
        host: &mut Evm<'host, BaseEvmTypes>,
    ) -> Option<InstrStop> {
        if !can_run_compiled(interpreter) {
            return None;
        }
        let func = *self.functions.get(&interpreter.original_bytecode_hash())?;
        interpreter.prepare_run(host);
        Some(unsafe { func.call_with_interpreter(interpreter) })
    }
}

fn emit_failure(opts: &Opts, w: &JsonWorkload, gas_used: u64, reason: &str) {
    println!(
        "{{\"engine\":\"{}\",\"workload\":\"{}\",\"mode\":\"{}\",\"status\":\"failed\",\"hardfork\":\"{}\",\"success\":false,\"gas_used\":{},\"reason\":\"{}\"}}",
        opts.engine, w.name, opts.mode, w.hardfork, gas_used, reason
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
    let mgas_per_sec = if median_ns > 0.0 { (gas_used as f64 * 1000.0) / median_ns } else { 0.0 };

    let compile_json = match compile_ns {
        Some(v) => v.to_string(),
        None => "null".to_string(),
    };
    let samples_str: Vec<String> = samples.iter().map(|v| v.to_string()).collect();
    println!(
        "{{\"engine\":\"{}\",\"workload\":\"{}\",\"mode\":\"{}\",\"status\":\"ok\",\"hardfork\":\"{}\",\"success\":true,\"gas_used\":{},\"output_hex\":\"0x{}\",\"jit_compiled\":{},\"compile_ns\":{},\"warmup_runs\":{},\"sample_count\":{},\"median_ns\":{:.2},\"mean_ns\":{:.2},\"min_ns\":{:.2},\"max_ns\":{:.2},\"p25_ns\":{:.2},\"p75_ns\":{:.2},\"iqr_ns\":{:.2},\"p95_ns\":{:.2},\"mgas_per_sec\":{:.2},\"samples_ns\":[{}]}}",
        opts.engine,
        w.name,
        opts.mode,
        w.hardfork,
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
                "{{\"engine\":\"{}\",\"workload\":\"{}\",\"mode\":\"{}\",\"status\":\"unsupported_hardfork\",\"hardfork\":\"{}\",\"success\":false,\"gas_used\":0,\"reason\":\"unsupported hardfork\"}}",
                opts.engine, w.name, opts.mode, w.hardfork
            );
            return;
        }
    };
    let mut version = Version::new(spec);
    version.chain_id = parse_u64(&w.block.chain_id);
    let exec_cfg = ExecutionConfig::<BaseEvmTypes>::for_spec_and_version(spec, version);
    let block = build_block(&w);
    let tx = build_tx(&w);
    let is_cold = opts.mode == "cold";
    let is_init = opts.mode == "init";
    let is_jit = opts.engine == "evm2-jit" || opts.mode == "jit";

    if is_init {
        let warmups = opts.warmup.min(20);
        for _ in 0..warmups {
            let db = build_db(&w, false);
            let evm = Evm::<BaseEvmTypes>::new_with_execution_config(exec_cfg.clone(), spec, block, ethereum_tx_registry(spec), db, Precompiles::base(spec));
            black_box(evm);
        }
        let mut samples = Vec::with_capacity(opts.max_samples);
        let target_ns = opts.target_ms * 1_000_000;
        let mut elapsed_ns: u64 = 0;
        while samples.len() < opts.max_samples {
            if samples.len() >= opts.min_samples && elapsed_ns >= target_ns { break; }
            let db = build_db(&w, false);
            let t0 = Instant::now();
            let evm = Evm::<BaseEvmTypes>::new_with_execution_config(exec_cfg.clone(), spec, block, ethereum_tx_registry(spec), db, Precompiles::base(spec));
            let dt = t0.elapsed().as_nanos() as u64;
            black_box(evm);
            samples.push(dt);
            elapsed_ns += dt;
        }
        emit_success(&opts, &w, 0, &[], warmups, &samples, None, false);
        return;
    }

    let warm_db = build_db(&w, !is_cold);

    #[cfg(feature = "jit")]
    let mut _compiler_guard = None;
    #[cfg(feature = "jit")]
    let mut jit_functions: Option<Arc<B256Map<EvmCompilerFn>>> = None;
    let mut compile_ns: Option<u64> = None;
    let mut jit_compiled = false;

    if is_jit {
        #[cfg(feature = "jit")]
        {
            let mut compiler = EvmCompiler::new_llvm(false).expect("LLVM JIT init");
            compiler.set_opt_level(OptimizationLevel::Default);
            let mut funcs = B256Map::default();
            let t0 = Instant::now();
            for acc in &w.accounts {
                let code = parse_bytes(&acc.code);
                if code.is_empty() {
                    continue;
                }
                let bc = Bytecode::from_stored(code.clone());
                let hash = bc.hash_slow();
                if funcs.contains_key(&hash) {
                    continue;
                }
                let name = format!("contract_{hash:x}_{spec:?}");
                let func = unsafe {
                    compiler.jit(&name, code.as_ref(), spec).expect("evm2-jit compile")
                };
                compiler.clear_ir().expect("clear ir");
                funcs.insert(hash, func);
            }
            if !funcs.is_empty() {
                compile_ns = Some(t0.elapsed().as_nanos() as u64);
                jit_compiled = true;
                jit_functions = Some(Arc::new(funcs));
                _compiler_guard = Some(compiler);
            }
        }
        #[cfg(not(feature = "jit"))]
        {
            emit_failure(&opts, &w, 0, "evm2-jit feature not enabled in this build");
            return;
        }
    }

    let run_once = |cold: bool| -> Result<(bool, u64, Vec<u8>, u64), String> {
        if cold {
            let db = build_db(&w, false);
            let t0 = Instant::now();
            let mut evm = Evm::<BaseEvmTypes>::new_with_execution_config(
                exec_cfg.clone(),
                spec,
                block,
                ethereum_tx_registry(spec),
                db,
                Precompiles::base(spec),
            );
            let res = black_box(evm.transact(&tx).map(evm2::ExecutedTx::commit))
                .map_err(|e| format!("{e:?}"))?;
            let dt = t0.elapsed().as_nanos() as u64;
            Ok((res.is_success(), res.tx_gas_used(), res.output.to_vec(), dt))
        } else {
            let mut evm = Evm::<BaseEvmTypes>::new_with_execution_config(
                exec_cfg.clone(),
                spec,
                block,
                ethereum_tx_registry(spec),
                warm_db.clone(),
                Precompiles::base(spec),
            );
            #[cfg(feature = "jit")]
            if let Some(ref funcs) = jit_functions {
                evm.set_interpreter_runner(FixedJitRunner { functions: Arc::clone(funcs) });
            }
            let t0 = Instant::now();
            let res = black_box(evm.transact(&tx).map(evm2::ExecutedTx::commit))
                .map_err(|e| format!("{e:?}"))?;
            let dt = t0.elapsed().as_nanos() as u64;
            Ok((res.is_success(), res.tx_gas_used(), res.output.to_vec(), dt))
        }
    };

    let (ok, ref_gas, ref_out, preflight_ns) = match run_once(is_cold) {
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

    let budget_warmup = if preflight_ns > 0 {
        opts.warmup.min((500_000_000 / preflight_ns.max(1)) as usize).max(2)
    } else {
        opts.warmup
    };

    for _ in 0..budget_warmup {
        let (ok, gas, out, _) = run_once(is_cold).expect("warmup run");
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
        let (ok, gas, out, dt) = run_once(is_cold).expect("sample run");
        if !ok || gas != ref_gas || out != ref_out {
            emit_failure(&opts, &w, gas, "sample non-determinism");
            return;
        }
        samples.push(dt);
        elapsed_ns += dt;
    }

    emit_success(&opts, &w, ref_gas, &ref_out, budget_warmup, &samples, compile_ns, jit_compiled);
}
