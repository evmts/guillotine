//! evm2, interpreted or compiled with its LLVM backend.

use crate::engine::{Counters, Engine, Session};
use alloy_consensus::{TxLegacy, transaction::Recovered};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256, map::B256Map};
use evm2::bytecode::Bytecode;
use evm2::env::{BlockEnv, BlockEnvExt};
use evm2::ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry};
use evm2::evm::{AccountInfo, InMemoryDB};
use evm2::interpreter::{InstrStop, Interpreter};
use evm2::{BaseEvmTypes, Evm, ExecutedTx, InterpreterRunner, Precompiles, SpecId};
use evm2_jit_context::{EvmCompilerFn, can_run_compiled};
use evm2_jit_llvm::EvmLlvmBackend;
use evm2_jit_runtime::{EvmCompiler, OptimizationLevel};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use suite_core::{ExecOutput, Workload, parse_bytes, parse_fixed, parse_u64, parse_u128};

#[derive(Clone, Copy)]
pub struct Evm2 {
    pub name: &'static str,
    pub jit: bool,
}

/// Compiles each contract on first use and keeps the result, `None` when the
/// compiler rejected it.
struct Compiled {
    compiler: EvmCompiler<EvmLlvmBackend>,
    functions: B256Map<Option<EvmCompilerFn>>,
    spec: SpecId,
    counters: Counters,
}

// SAFETY: one thread runs each session; the mutex only satisfies the runner's bounds.
unsafe impl Send for Compiled {}

#[derive(Clone)]
struct Jit(Arc<Mutex<Compiled>>);

impl std::fmt::Debug for Jit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Jit")
    }
}

impl Jit {
    fn start(spec: SpecId) -> Result<Self, String> {
        let mut compiler = EvmCompiler::new_llvm(false).map_err(|e| format!("LLVM: {e:?}"))?;
        compiler.set_opt_level(OptimizationLevel::Default);
        let compiled = Compiled { compiler, functions: B256Map::default(), spec, counters: Counters::default() };
        Ok(Self(Arc::new(Mutex::new(compiled))))
    }

    /// The native code for this frame. The lock is released before it runs,
    /// because a frame can call other contracts.
    fn lookup(&self, frame: &Interpreter<'_, '_, BaseEvmTypes>) -> Option<EvmCompilerFn> {
        let mut c = self.0.lock().expect("no session panics while compiling");
        let found = if can_run_compiled(frame) { c.function(frame) } else { None };
        match found {
            Some(_) => c.counters.native += 1,
            None => c.counters.interpreted += 1,
        }
        found
    }
}

impl Compiled {
    fn function(&mut self, frame: &Interpreter<'_, '_, BaseEvmTypes>) -> Option<EvmCompilerFn> {
        let hash = frame.original_bytecode_hash();
        if let Some(&known) = self.functions.get(&hash) {
            return known;
        }
        let name = format!("contract_{hash:x}");
        // SAFETY: the code outlives the call, and the compiler outlives its functions.
        let built = unsafe { self.compiler.jit(&name, frame.original_bytecode_slice(), self.spec) }.ok();
        let function = built.filter(|_| self.compiler.clear_ir().is_ok());
        match function {
            Some(_) => self.counters.compiles += 1,
            None => self.counters.failures += 1,
        }
        self.functions.insert(hash, function);
        function
    }
}

impl InterpreterRunner<BaseEvmTypes> for Jit {
    fn run<'frame, 'host>(
        &self,
        frame: &mut Interpreter<'frame, 'host, BaseEvmTypes>,
        host: &mut Evm<'host, BaseEvmTypes>,
    ) -> Option<InstrStop> {
        let function = self.lookup(frame)?;
        frame.prepare_run(host);
        // SAFETY: compiled from this frame's own bytecode for this session's spec.
        Some(unsafe { function.call_with_interpreter(frame) })
    }
}

struct Evm2Session {
    spec: SpecId,
    block: BlockEnv,
    tx: RecoveredTxEnvelope,
    /// Clones share the bytecode, and with it the jump analysis of earlier calls.
    state: InMemoryDB,
    jit: Option<Jit>,
}

impl Engine for Evm2 {
    fn name(&self) -> &'static str {
        self.name
    }

    fn open(&self, w: &Workload) -> Result<(u64, Box<dyn Session>), String> {
        let spec = match w.hardfork.as_str() {
            "CANCUN" => SpecId::CANCUN,
            "OSAKA" => SpecId::OSAKA,
            other => return Err(format!("{}: no engine for {other}", w.name)),
        };
        let start = Instant::now();
        let jit = if self.jit { Some(Jit::start(spec)?) } else { None };
        let started = start.elapsed().as_nanos() as u64;
        Ok((started, Box::new(Evm2Session { spec, block: block(w), tx: transaction(w), state: state(w), jit })))
    }
}

impl Session for Evm2Session {
    fn run(&mut self) -> Result<(u64, ExecOutput), String> {
        let registry = ethereum_tx_registry(self.spec);
        let mut evm = Evm::<BaseEvmTypes>::new(self.spec, self.block, registry, self.state.clone(), Precompiles::base(self.spec));
        if let Some(jit) = &self.jit {
            evm.set_interpreter_runner(jit.clone());
        }
        let start = Instant::now();
        let done = std::hint::black_box(evm.transact(&self.tx).map(ExecutedTx::commit));
        let ns = start.elapsed().as_nanos() as u64;
        let done = done.map_err(|e| format!("evm2: {e:?}"))?;
        Ok((ns, ExecOutput::new(done.is_success(), done.tx_gas_used(), done.output.to_vec(), 0, 0)))
    }

    fn counters(&self) -> Counters {
        self.jit.as_ref().map_or(Counters::default(), |j| j.0.lock().expect("no session panics while compiling").counters)
    }
}

fn number(hex: &str) -> U256 {
    U256::from_be_bytes(parse_fixed::<32>(hex))
}

fn address(hex: &str) -> Address {
    Address::from(parse_fixed::<20>(hex))
}

fn block(w: &Workload) -> BlockEnv {
    BlockEnvExt {
        number: number(&w.block.number),
        timestamp: number(&w.block.timestamp),
        gas_limit: number(&w.block.gas_limit),
        basefee: number(&w.block.basefee),
        beneficiary: address(&w.block.coinbase),
        prevrandao: B256::from(parse_fixed::<32>(&w.block.prevrandao)).into(),
        difficulty: U256::ZERO,
        ..BlockEnvExt::default()
    }
}

fn transaction(w: &Workload) -> RecoveredTxEnvelope {
    let tx = TxLegacy {
        chain_id: None,
        nonce: w.tx.nonce,
        gas_price: parse_u128(&w.tx.gas_price),
        gas_limit: parse_u64(&w.tx.gas_limit),
        to: TxKind::Call(address(&w.tx.to)),
        value: number(&w.tx.value),
        input: Bytes::from(parse_bytes(&w.tx.input)),
    };
    Recovered::new_unchecked(TxEnvelope::Legacy(tx), address(&w.tx.caller))
}

fn state(w: &Workload) -> InMemoryDB {
    let mut db = InMemoryDB::default();
    for a in &w.accounts {
        let at = address(&a.address);
        let mut info = AccountInfo::default().with_code(Bytecode::from_stored(Bytes::from(parse_bytes(&a.code))));
        info.balance = number(&a.balance);
        info.nonce = a.nonce;
        db.insert_account_info(&at, info);
        for [key, value] in &a.storage {
            db.insert_account_storage(&at, &number(key), &number(value));
        }
    }
    db
}
