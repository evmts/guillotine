//! One transaction on revm, with native functions, a profiling interpreter and the deopt guard.
use crate::{slice::Coverage, workload::Workload};
use revm::{
    Context, MainBuilder, MainContext,
    context::{
        ContextTr, TxEnv,
        result::{EVMError, ExecutionResult, HaltReason, InvalidTransaction},
    },
    context_interface::{ContextSetters, FrameStack, JournalTr},
    database::CacheDB,
    handler::{
        EthFrame, EvmTr, FrameInitOrResult, FrameTr, Handler, ItemOrResult, MainnetHandler,
        PrecompileProvider, evm::ContextDbError, instructions::InstructionProvider,
    },
    interpreter::{
        InterpreterAction, InterpreterResult, InstructionResult,
        interpreter::EthInterpreter,
        interpreter_types::{Jumps, LoopControl},
    },
    primitives::{B256, map::B256Map},
    state::EvmState,
};
use revmc_context::{EvmCompilerFn, RawEvmCompilerFn};
use std::{
    collections::hash_map::DefaultHasher,
    hash::{Hash, Hasher},
    sync::Arc,
};

#[derive(Clone, Copy)]
pub struct Native {
    pub f: RawEvmCompilerFn,
    pub sliced: bool,
}

/// What the executor may use, and what it learned.
pub struct Session<'a> {
    pub native: &'a B256Map<Native>,
    /// `Some` turns on per-instruction profiling of interpreted frames.
    pub coverage: Option<&'a mut B256Map<Coverage>>,
    /// Contracts that had at least one interpreted frame.
    pub interpreted: Vec<B256>,
    pub ran_native: bool,
    /// First sliced contract that halted exceptionally. The transaction must be discarded.
    pub deopt: Option<B256>,
}

impl<'a> Session<'a> {
    pub fn new(native: &'a B256Map<Native>, coverage: Option<&'a mut B256Map<Coverage>>) -> Self {
        Self { native, coverage, interpreted: Vec::new(), ran_native: false, deopt: None }
    }
}

struct Guarded<'s, 'a, EVM> {
    inner: EVM,
    s: &'s mut Session<'a>,
}

impl<EVM, CTX, I> EvmTr for Guarded<'_, '_, EVM>
where
    CTX: ContextTr,
    I: InstructionProvider<Context = CTX, InterpreterTypes = EthInterpreter>,
    EVM: EvmTr<
            Context = CTX,
            Instructions = I,
            Frame = EthFrame,
            Precompiles: PrecompileProvider<CTX, Output = InterpreterResult>,
        >,
{
    type Context = CTX;
    type Instructions = I;
    type Precompiles = EVM::Precompiles;
    type Frame = EthFrame;

    fn all(&self) -> (&CTX, &I, &Self::Precompiles, &FrameStack<EthFrame>) {
        self.inner.all()
    }

    fn all_mut(&mut self) -> (&mut CTX, &mut I, &mut Self::Precompiles, &mut FrameStack<EthFrame>) {
        self.inner.all_mut()
    }

    fn frame_init(
        &mut self,
        input: <EthFrame as FrameTr>::FrameInit,
    ) -> Result<ItemOrResult<&mut EthFrame, <EthFrame as FrameTr>::FrameResult>, ContextDbError<CTX>> {
        self.inner.frame_init(input)
    }

    fn frame_run(&mut self) -> Result<FrameInitOrResult<EthFrame>, ContextDbError<CTX>> {
        let (ctx, instructions, _, stack) = self.inner.all_mut();
        let frame = stack.get();
        let vm = &mut frame.interpreter;
        let hash = vm.bytecode.get_or_calculate_hash();

        let action = if self.s.deopt.is_some() {
            // Already doomed: unwind the remaining frames without running them.
            let mut gas = vm.gas;
            gas.spend_all();
            InterpreterAction::Return(InterpreterResult { result: InstructionResult::OutOfGas, output: Default::default(), gas })
        } else if let Some(n) = self.s.native.get(&hash) {
            self.s.ran_native = true;
            // SAFETY: compiled from this contract (or its slice) for this spec; the owning
            // compiler thread outlives every session.
            let action = unsafe { EvmCompilerFn::new(n.f).call_with_interpreter(vm, ctx) };
            if n.sliced
                && let InterpreterAction::Return(r) = &action
                && !(r.result.is_ok() || r.result.is_revert())
            {
                self.s.deopt = Some(hash);
            }
            action
        } else {
            if !self.s.interpreted.contains(&hash) {
                self.s.interpreted.push(hash);
            }
            match self.s.coverage.as_mut() {
                None => vm.run_plain(instructions.instruction_table(), instructions.gas_table(), ctx),
                Some(map) => {
                    let len = vm.bytecode.original_bytes().len();
                    let seen = map.entry(hash).or_insert_with(|| Coverage::new(len));
                    let (ops, gas) = (instructions.instruction_table(), instructions.gas_table());
                    let end = loop {
                        seen.mark(vm.bytecode.pc());
                        if let Err(e) = vm.step(ops, gas, ctx) {
                            break e;
                        }
                    };
                    if vm.bytecode.action().is_none() {
                        vm.halt(end);
                    }
                    vm.take_next_action()
                }
            }
        };
        let next = frame.process_next_action::<_, ContextDbError<CTX>>(ctx, action)?;
        if next.is_result() {
            frame.set_finished(true);
        }
        Ok(next)
    }

    fn frame_return_result(
        &mut self,
        result: <EthFrame as FrameTr>::FrameResult,
    ) -> Result<Option<<EthFrame as FrameTr>::FrameResult>, ContextDbError<CTX>> {
        self.inner.frame_return_result(result)
    }
}

/// Externally visible outcome. `digest` covers status, gas, output, logs and every state change.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Outcome {
    pub status: &'static str,
    pub gas: u64,
    pub output: Vec<u8>,
    pub digest: u64,
    /// Every account and slot loaded, changed or not. Differs without a visible effect when
    /// native code runs out of gas at the start of a gas section, before a load inside it.
    pub loaded: u64,
}

pub struct Raw {
    result: Result<ExecutionResult<HaltReason>, String>,
    state: EvmState,
}

impl Raw {
    /// Kept out of the timed region.
    pub fn outcome(self) -> Outcome {
        let (mut h, mut l) = (DefaultHasher::new(), DefaultHasher::new());
        let (status, gas, output) = match self.result {
            // Rejected before execution (for example gas limit below the calldata floor).
            Err(e) => {
                e.hash(&mut h);
                ("rejected", 0, Vec::new())
            }
            Ok(ExecutionResult::Success { gas, output, logs, .. }) => {
                logs.hash(&mut h);
                ("success", gas.tx_gas_used(), output.into_data().to_vec())
            }
            Ok(ExecutionResult::Revert { gas, output, .. }) => ("revert", gas.tx_gas_used(), output.to_vec()),
            // revmc reports a collapsed halt reason by default, so the reason is not compared.
            Ok(ExecutionResult::Halt { gas, .. }) => ("halt", gas.tx_gas_used(), Vec::new()),
        };
        (status, gas, &output).hash(&mut h);
        let mut accounts: Vec<_> = self.state.iter().collect();
        accounts.sort_by_key(|(a, _)| **a);
        for (addr, a) in accounts {
            let mut slots: Vec<_> = a.storage.iter().map(|(k, v)| (*k, v.original_value, v.present_value)).collect();
            slots.sort();
            (addr, slots.iter().map(|s| s.0).collect::<Vec<_>>()).hash(&mut l);
            slots.retain(|(_, old, new)| old != new);
            if a.is_touched() || !slots.is_empty() {
                (addr, a.info.balance, a.info.nonce, a.info.code_hash).hash(&mut h);
                (a.is_created(), a.is_selfdestructed(), slots).hash(&mut h);
            }
        }
        Outcome { status, gas, output, digest: h.finish(), loaded: l.finish() }
    }
}

/// Runs one transaction from the workload's clean pre-state. Nothing is committed.
pub fn run(w: &Workload, tx: &TxEnv, s: &mut Session<'_>) -> Raw {
    let inner = Context::mainnet()
        .with_db(CacheDB::new(Arc::clone(&w.db)))
        .with_cfg(w.cfg.clone())
        .with_block(w.block.clone())
        .build_mainnet();
    let mut evm = Guarded { inner, s };
    evm.ctx_mut().set_tx(tx.clone());
    let result: Result<_, EVMError<_, InvalidTransaction>> = MainnetHandler::default().run(&mut evm);
    let state = evm.ctx_mut().journal_mut().finalize();
    Raw { result: result.map_err(|e| format!("{e:?}")), state }
}
