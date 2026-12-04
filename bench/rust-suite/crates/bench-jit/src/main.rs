//! In-process Rust apples-to-apples JIT benchmark suite:
//! Guillotine Zero-LLVM Tier 2 JIT (cold & warm, ReleaseFast & ReleaseSafe)
//! vs evm2 LLVM 23.1.7 JIT (cold & warm).
use alloy_consensus::{TxLegacy, transaction::Recovered};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256, map::B256Map};
use evm2::{
    BaseEvmTypes, Evm as Evm2, InterpreterRunner, Precompiles, SpecId as Evm2SpecId,
    bytecode::Bytecode as Evm2Bytecode,
    env::{BlockEnv as Evm2BlockEnv, BlockEnvExt},
    ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry},
    evm::{AccountInfo as Evm2AccountInfo, InMemoryDB},
    interpreter::{InstrStop, Interpreter},
};
use evm2_jit_context::{EvmCompilerFn, can_run_compiled};
use evm2_jit_llvm::EvmLlvmBackend;
use evm2_jit_runtime::{EvmCompiler, OptimizationLevel};
use std::{
    fs,
    hint::black_box,
    path::Path,
    sync::{Arc, Mutex, atomic::{AtomicU64, Ordering}},
    time::Instant,
};
use suite_core::{
    EvmBackend, ExecOutput, GuillotineBackend, GuillotineLibrary, GuillotineMode, PreparedWorkload,
    RunOpts, Workload, load_workloads, parse_bytes, parse_cli_args, parse_fixed, parse_u128,
    parse_u64, run_suite,
};

#[derive(Default)]
struct JitCounters {
    native: AtomicU64,
    interp: AtomicU64,
}

#[derive(Clone)]
struct FixedJitRunner {
    functions: Arc<B256Map<EvmCompilerFn>>,
    counters: Arc<JitCounters>,
}
impl std::fmt::Debug for FixedJitRunner {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FixedJitRunner").finish()
    }
}
impl InterpreterRunner<BaseEvmTypes> for FixedJitRunner {
    fn run<'frame, 'host>(
        &self,
        interpreter: &mut Interpreter<'frame, 'host, BaseEvmTypes>,
        host: &mut Evm2<'host, BaseEvmTypes>,
    ) -> Option<InstrStop> {
        if !can_run_compiled(interpreter) {
            self.counters.interp.fetch_add(1, Ordering::Relaxed);
            return None;
        }
        let Some(&func) = self.functions.get(&interpreter.original_bytecode_hash()) else {
            self.counters.interp.fetch_add(1, Ordering::Relaxed);
            return None;
        };
        self.counters.native.fetch_add(1, Ordering::Relaxed);
        interpreter.prepare_run(host);
        Some(unsafe { func.call_with_interpreter(interpreter) })
    }
}

struct LazyState {
    compiler: EvmCompiler<EvmLlvmBackend>,
    functions: B256Map<Option<EvmCompilerFn>>,
    spec: Evm2SpecId,
    counters: Arc<JitCounters>,
}
unsafe impl Send for LazyState {}
unsafe impl Sync for LazyState {}

#[derive(Clone)]
struct LazyJitRunner {
    state: Arc<Mutex<LazyState>>,
}
impl std::fmt::Debug for LazyJitRunner {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LazyJitRunner").finish()
    }
}
impl InterpreterRunner<BaseEvmTypes> for LazyJitRunner {
    fn run<'frame, 'host>(
        &self,
        interpreter: &mut Interpreter<'frame, 'host, BaseEvmTypes>,
        host: &mut Evm2<'host, BaseEvmTypes>,
    ) -> Option<InstrStop> {
        if !can_run_compiled(interpreter) {
            self.state.lock().unwrap().counters.interp.fetch_add(1, Ordering::Relaxed);
            return None;
        }
        let hash = interpreter.original_bytecode_hash();
        let (func_opt, counters) = {
            let mut st = self.state.lock().unwrap();
            let c = Arc::clone(&st.counters);
            if let Some(&cached) = st.functions.get(&hash) {
                (cached, c)
            } else {
                let code = interpreter.original_bytecode_slice();
                let name = format!("c_{hash:x}_{:?}", st.spec);
                let spec = st.spec;
                let compiled = unsafe { st.compiler.jit(&name, code, spec) };
                let clear_res = st.compiler.clear_ir();
                match (compiled, clear_res) {
                    (Ok(f), Ok(())) => {
                        st.functions.insert(hash, Some(f));
                        (Some(f), c)
                    }
                    _ => {
                        st.functions.insert(hash, None);
                        (None, c)
                    }
                }
            }
        };
        let Some(func) = func_opt else {
            counters.interp.fetch_add(1, Ordering::Relaxed);
            return None;
        };
        counters.native.fetch_add(1, Ordering::Relaxed);
        interpreter.prepare_run(host);
        Some(unsafe { func.call_with_interpreter(interpreter) })
    }
}

fn build_evm2_parts(w: &Workload, preanalyze: bool) -> Result<(Evm2SpecId, Evm2BlockEnv, RecoveredTxEnvelope, InMemoryDB), String> {
    let spec = match w.hardfork.as_str() {
        "OSAKA" => Evm2SpecId::OSAKA,
        "CANCUN" => Evm2SpecId::CANCUN,
        o => return Err(format!("unsupported spec {o}")),
    };
    let mut db = InMemoryDB::default();
    for acc in &w.accounts {
        let addr = Address::from(parse_fixed::<20>(&acc.address));
        let bc = Evm2Bytecode::from_stored(Bytes::from(parse_bytes(&acc.code)));
        if preanalyze {
            let _ = bc.legacy_jump_table();
        }
        let mut info = Evm2AccountInfo::default().with_code(bc);
        info.balance = U256::from_be_bytes(parse_fixed::<32>(&acc.balance));
        info.nonce = acc.nonce;
        db.insert_account_info(&addr, info);
        for [k, v] in &acc.storage {
            db.insert_account_storage(
                &addr,
                &U256::from_be_bytes(parse_fixed::<32>(k)),
                &U256::from_be_bytes(parse_fixed::<32>(v)),
            );
        }
    }
    let prev: U256 = B256::from(parse_fixed::<32>(&w.block.prevrandao)).into();
    let block = BlockEnvExt {
        number: U256::from(parse_u64(&w.block.number)),
        beneficiary: Address::from(parse_fixed::<20>(&w.block.coinbase)),
        timestamp: U256::from(parse_u64(&w.block.timestamp)),
        gas_limit: U256::from(parse_u64(&w.block.gas_limit)),
        basefee: U256::from(parse_u64(&w.block.basefee)),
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
            to: TxKind::Call(Address::from(parse_fixed::<20>(&w.tx.to))),
            value: U256::from_be_bytes(parse_fixed::<32>(&w.tx.value)),
            input: Bytes::from(parse_bytes(&w.tx.input)),
        }),
        Address::from(parse_fixed::<20>(&w.tx.caller)),
    );
    Ok((spec, block, tx, db))
}

struct Evm2JitColdBackend;
struct PreparedEvm2JitCold {
    spec: Evm2SpecId,
    block: Evm2BlockEnv,
    tx: RecoveredTxEnvelope,
    base_db: InMemoryDB,
}
impl PreparedWorkload for PreparedEvm2JitCold {
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String> {
        let db = self.base_db.clone();
        let counters = Arc::new(JitCounters::default());
        let t0 = Instant::now();
        let mut compiler = EvmCompiler::new_llvm(false).map_err(|e| format!("{e:?}"))?;
        compiler.set_opt_level(OptimizationLevel::Default);
        let runner = LazyJitRunner {
            state: Arc::new(Mutex::new(LazyState {
                compiler,
                functions: B256Map::default(),
                spec: self.spec,
                counters: Arc::clone(&counters),
            })),
        };
        let mut evm = Evm2::<BaseEvmTypes>::new(
            self.spec,
            self.block,
            ethereum_tx_registry(self.spec),
            db,
            Precompiles::base(self.spec),
        );
        evm.set_interpreter_runner(runner);
        let res = black_box(evm.transact(&self.tx).map(evm2::ExecutedTx::commit))
            .map_err(|e| format!("{e:?}"))?;
        let dt = t0.elapsed().as_nanos() as u64;
        Ok((
            dt,
            ExecOutput::new(
                res.is_success(),
                res.tx_gas_used(),
                res.output.to_vec(),
                counters.native.load(Ordering::Relaxed),
                counters.interp.load(Ordering::Relaxed),
            ),
        ))
    }
}
impl EvmBackend for Evm2JitColdBackend {
    fn id(&self) -> &str { "evm2-llvm23-jit-cold" }
    fn config_group(&self) -> &str { "jit-cold" }
    fn keccak_cache(&self) -> bool { false }
    fn prepare(&self, w: &Workload) -> Result<Box<dyn PreparedWorkload>, String> {
        let (spec, block, tx, base_db) = build_evm2_parts(w, false)?;
        Ok(Box::new(PreparedEvm2JitCold { spec, block, tx, base_db }))
    }
}

struct Evm2JitWarmBackend;
struct PreparedEvm2JitWarm {
    spec: Evm2SpecId,
    block: Evm2BlockEnv,
    tx: RecoveredTxEnvelope,
    warm_db: InMemoryDB,
    _compiler: EvmCompiler<EvmLlvmBackend>,
    functions: Arc<B256Map<EvmCompilerFn>>,
}
impl PreparedWorkload for PreparedEvm2JitWarm {
    fn run_timed(&mut self) -> Result<(u64, ExecOutput), String> {
        let counters = Arc::new(JitCounters::default());
        let mut evm = Evm2::<BaseEvmTypes>::new(
            self.spec,
            self.block,
            ethereum_tx_registry(self.spec),
            self.warm_db.clone(),
            Precompiles::base(self.spec),
        );
        evm.set_interpreter_runner(FixedJitRunner {
            functions: Arc::clone(&self.functions),
            counters: Arc::clone(&counters),
        });
        let t0 = Instant::now();
        let res = black_box(evm.transact(&self.tx).map(evm2::ExecutedTx::commit))
            .map_err(|e| format!("{e:?}"))?;
        let dt = t0.elapsed().as_nanos() as u64;
        Ok((
            dt,
            ExecOutput::new(
                res.is_success(),
                res.tx_gas_used(),
                res.output.to_vec(),
                counters.native.load(Ordering::Relaxed),
                counters.interp.load(Ordering::Relaxed),
            ),
        ))
    }
}
impl EvmBackend for Evm2JitWarmBackend {
    fn id(&self) -> &str { "evm2-llvm23-jit-warm" }
    fn config_group(&self) -> &str { "jit-warm" }
    fn keccak_cache(&self) -> bool { false }
    fn prepare(&self, w: &Workload) -> Result<Box<dyn PreparedWorkload>, String> {
        let (spec, block, tx, warm_db) = build_evm2_parts(w, true)?;
        let mut compiler = EvmCompiler::new_llvm(false).map_err(|e| format!("{e:?}"))?;
        compiler.set_opt_level(OptimizationLevel::Default);
        let mut funcs = B256Map::default();
        for acc in &w.accounts {
            let code = parse_bytes(&acc.code);
            if code.is_empty() {
                continue;
            }
            let bc = Evm2Bytecode::from_stored(Bytes::from(code.clone()));
            let hash = bc.hash_slow();
            if funcs.contains_key(&hash) {
                continue;
            }
            let name = format!("w_{hash:x}_{spec:?}");
            if let Ok(f) = unsafe { compiler.jit(&name, &code, spec) } {
                let _ = compiler.clear_ir();
                funcs.insert(hash, f);
            }
        }
        Ok(Box::new(PreparedEvm2JitWarm {
            spec,
            block,
            tx,
            warm_db,
            _compiler: compiler,
            functions: Arc::new(funcs),
        }))
    }
}

fn main() {
    let args = parse_cli_args();
    let fixtures_dir = Path::new(args.get("fixtures").expect("--fixtures required"));
    let lib_fast = GuillotineLibrary::load(Path::new(args.get("lib-fast").expect("--lib-fast required"))).expect("load fast");
    let lib_safe = GuillotineLibrary::load(Path::new(args.get("lib-safe").expect("--lib-safe required"))).expect("load safe");
    let out_path = args.get("out").expect("--out required");
    let filter = args.get("filter").map(|s| s.as_str());

    let workloads = load_workloads(fixtures_dir, filter);
    let backends: Vec<Box<dyn EvmBackend>> = vec![
        Box::new(GuillotineBackend::new("guillotine-jit-cold", "jit-cold", GuillotineMode::T2JitCold, Arc::clone(&lib_fast))),
        Box::new(GuillotineBackend::new("guillotine-jit-warm", "jit-warm", GuillotineMode::T2JitWarm, Arc::clone(&lib_fast))),
        Box::new(GuillotineBackend::new("guillotine-jit-safe-warm", "jit-safe-warm", GuillotineMode::T2JitWarm, Arc::clone(&lib_safe))),
        Box::new(Evm2JitColdBackend),
        Box::new(Evm2JitWarmBackend),
    ];

    let mut opts = RunOpts::default();
    opts.cold_min_samples = 3;
    opts.cold_max_samples = 7;
    opts.cold_target_ms = 600;

    let report = run_suite("rust-in-process-jit", false, &backends, &workloads, &opts)
        .expect("jit suite failed");
    fs::write(out_path, serde_json::to_string_pretty(&report).unwrap() + "\n").expect("write out");
    eprintln!("[rust-in-process-jit] ALL {} fixtures x {} engines 100% PARITY PASSED -> {out_path}", report.fixture_count, report.engine_count);
}
