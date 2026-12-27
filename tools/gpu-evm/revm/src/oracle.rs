//! Adapt revm 30's mainnet handler to the receipt and prestate conventions of ref.zig.
use revm::{
    context_interface::{
        result::{EVMError, HaltReason},
        ContextTr, JournalTr,
    },
    database::{CacheDB, EmptyDB},
    handler::{post_execution, EvmTr, FrameResult, Handler, MainnetContext, MainnetEvm, MainnetHandler},
    interpreter::{
        instructions::{host, utility::IntoAddress},
        interpreter::EthInterpreter,
        interpreter_action::FrameInit,
        interpreter_types::InputsTr,
        CallOutcome, CreateOutcome, FrameInput, Gas, InitialAndFloorGas, Instruction, InstructionContext,
        InstructionResult, InterpreterResult,
    },
    primitives::{Address, Bytes, KECCAK_EMPTY, U256},
};
use std::{cell::Cell, convert::Infallible};

type Vm<'a> = MainnetEvm<MainnetContext<&'a mut CacheDB<EmptyDB>>>;
type Error = EVMError<Infallible>;

pub(super) fn install(evm: &mut Vm<'_>) {
    evm.instruction.insert_instruction(0xff, Instruction::new(selfdestruct, 0));
}

// Read without warming the beneficiary, so the original opcode still charges
// cold access. An in-flight transfer can change either balance since load.
fn balance(ctx: &MainnetContext<&mut CacheDB<EmptyDB>>, address: Address) -> U256 {
    ctx.journaled_state
        .inner
        .state
        .get(&address)
        .map(|a| a.info.balance)
        .or_else(|| ctx.db().cache.accounts.get(&address).map(|a| a.info.balance))
        .unwrap_or_default()
}

fn selfdestruct(ctx: InstructionContext<'_, MainnetContext<&mut CacheDB<EmptyDB>>, EthInterpreter>) {
    // revm's SELFDESTRUCT adds balances modulo 2^256. Synthetic accounts
    // can overflow even inside initcode (seed 509). Halt before mutation.
    if !ctx.interpreter.runtime_flag.is_static {
        if let Ok(word) = ctx.interpreter.stack.peek(0) {
            let target = word.into_address();
            let source = ctx.interpreter.input.target_address();
            if source != target && balance(ctx.host, target).checked_add(balance(ctx.host, source)).is_none() {
                ctx.interpreter.halt(InstructionResult::OverflowPayment);
                return;
            }
        }
    }
    host::selfdestruct(ctx);
}

#[derive(Default)]
pub(super) struct Oracle<'a> {
    inner: MainnetHandler<Vm<'a>, Error, <Vm<'a> as EvmTr>::Frame>,
    pub(super) refund: Cell<u64>,
}

impl<'a> Handler for Oracle<'a> {
    type Evm = Vm<'a>;
    type Error = Error;
    type HaltReason = HaltReason;

    fn eip7623_check_gas_floor(&self, _evm: &mut Self::Evm, result: &mut FrameResult, gas: InitialAndFloorGas) {
        // revm clears this field when the floor wins. Keep the capped refund for
        // comparison, but let revm apply the floor to gas used and reimbursement.
        self.refund.set(result.gas().refunded() as u64);
        post_execution::eip7623_check_gas_floor(result.gas_mut(), gas);
    }

    fn run_exec_loop(&mut self, evm: &mut Self::Evm, first: FrameInit) -> Result<FrameResult, Error> {
        // Synthetic snapshots can exceed mainnet supply. revm 30 debits the
        // caller before detecting recipient overflow, without journaling that
        // debit. Fail this top-level transfer before either balance changes.
        if let FrameInput::Call(input) = &first.frame_input {
            let value = evm.ctx.tx.value;
            if !value.is_zero() && input.target_address != input.caller {
                let recipient = evm.ctx.journal_mut().load_account(input.target_address)?;
                if recipient.data.info.balance.checked_add(value).is_none() {
                    return Ok(FrameResult::Call(CallOutcome {
                        result: InterpreterResult {
                            result: InstructionResult::OverflowPayment,
                            gas: Gas::new(input.gas_limit),
                            output: Bytes::new(),
                        },
                        memory_offset: input.return_memory_offset.clone(),
                    }));
                }
            }
        }
        // Only the initial frame reaches this hook. For a creation transaction,
        // validation and fee deduction have succeeded but the nonce is still
        // unspent. revm 30 checks nonce and code, not pre-existing storage.
        if let FrameInput::Create(input) = &first.frame_input {
            let sender = input.caller;
            let target = sender.create(evm.ctx.tx.nonce);
            let occupied = evm.ctx.db().cache.accounts.get(&target).is_some_and(|a| {
                a.info.nonce == 0 && a.info.code_hash == KECCAK_EMPTY && a.storage.values().any(|v| !v.is_zero())
            });
            if occupied {
                let journal = evm.ctx.journal_mut();
                journal.load_account(sender)?.data.info.nonce += 1;
                journal.nonce_bump_journal_entry(sender);
                return Ok(FrameResult::Create(CreateOutcome {
                    result: InterpreterResult {
                        result: InstructionResult::CreateCollision,
                        gas: Gas::new(input.gas_limit),
                        output: Bytes::new(),
                    },
                    address: None,
                }));
            }
        }
        self.inner.run_exec_loop(evm, first)
    }
}
