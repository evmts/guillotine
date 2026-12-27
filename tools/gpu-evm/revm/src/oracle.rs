//! Adapt revm 30's mainnet handler to the receipt and prestate conventions of ref.zig.
use revm::{
    context_interface::{
        result::{EVMError, HaltReason, InvalidTransaction},
        Block, Cfg, ContextTr, JournalTr, Transaction,
    },
    database::{CacheDB, EmptyDB},
    handler::{post_execution, pre_execution, EvmTr, FrameResult, Handler, ItemOrResult, MainnetContext, MainnetEvm},
    interpreter::{
        instructions::{host, utility::IntoAddress},
        interpreter::EthInterpreter,
        interpreter_action::FrameInit,
        interpreter_types::InputsTr,
        CallOutcome, CreateOutcome, FrameInput, Gas, InitialAndFloorGas, Instruction, InstructionContext,
        InstructionResult, InterpreterResult,
    },
    primitives::{hardfork::SpecId, Address, Bytes, KECCAK_EMPTY, U256},
};
use std::{cell::Cell, convert::Infallible};

type Vm<'a> = MainnetEvm<MainnetContext<&'a mut CacheDB<EmptyDB>>>;
type Error = EVMError<Infallible>;

pub(super) fn install(evm: &mut Vm<'_>, spec: SpecId) {
    // Before Osaka there is no CLZ. Charging five gas first can misreport
    // an invalid opcode as out-of-gas when fewer than five remain.
    if spec < SpecId::OSAKA {
        evm.instruction.insert_instruction(0x1e, Instruction::new(inactive_clz, 0));
    }
    evm.instruction.insert_instruction(0xff, Instruction::new(selfdestruct, 0));
}

fn inactive_clz(ctx: InstructionContext<'_, MainnetContext<&mut CacheDB<EmptyDB>>, EthInterpreter>) {
    ctx.interpreter.halt(InstructionResult::NotActivated);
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
    lifetime: std::marker::PhantomData<&'a ()>,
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

    fn validate_against_state_and_deduct_caller(&self, evm: &mut Self::Evm) -> Result<(), Error> {
        // revm-context-interface 11 multiplies two fee factors in u128.
        // Only widen the product when that would reject a funded sender.
        let tx = evm.ctx.tx();
        if tx.max_fee_per_gas().checked_mul(tx.gas_limit().into()).is_some() {
            return pre_execution::validate_against_state_and_deduct_caller(&mut evm.ctx);
        }
        let (block, tx, cfg, journal, _, _) = evm.ctx.all_mut();
        let account = journal.load_account_code(tx.caller())?.data;
        pre_execution::validate_account_nonce_and_code(
            &mut account.info,
            tx.nonce(),
            cfg.is_eip3607_disabled(),
            cfg.is_nonce_check_disabled(),
        )?;
        let gas = U256::from(tx.gas_limit());
        let max = (gas * U256::from(tx.max_fee_per_gas()))
            .checked_add(tx.value())
            .ok_or(InvalidTransaction::OverflowPaymentInTransaction)?;
        let balance = account.info.balance;
        if max > balance {
            return Err(
                InvalidTransaction::LackOfFundForMaxFee { fee: Box::new(max), balance: Box::new(balance) }.into()
            );
        }
        let price = U256::from(tx.effective_gas_price(block.basefee().into()));
        let call = tx.kind().is_call();
        let old = account.caller_initial_modification(balance - gas * price, call);
        journal.caller_accounting_journal_entry(tx.caller(), old, call);
        Ok(())
    }

    fn reimburse_caller(&self, evm: &mut Self::Evm, result: &mut FrameResult) -> Result<(), Error> {
        let tx = evm.ctx.tx();
        let caller = tx.caller();
        let price = tx.effective_gas_price(evm.ctx.block().basefee().into());
        let refund = U256::from(price) * U256::from(tx.gas_limit() - result.gas().used());
        if !refund.is_zero() && balance(&evm.ctx, caller).checked_add(refund).is_none() {
            return Err(EVMError::Custom("SenderOverflow".into()));
        }
        evm.ctx.journal_mut().balance_incr(caller, refund)?;
        Ok(())
    }

    fn reward_beneficiary(&self, evm: &mut Self::Evm, result: &mut FrameResult) -> Result<(), Error> {
        // All supported forks burn the base fee. The sender has already been
        // reimbursed and the beneficiary may itself have spent funds.
        let beneficiary = evm.ctx.block().beneficiary();
        let base = u128::from(evm.ctx.block().basefee());
        let tip = evm.ctx.tx().effective_gas_price(base).saturating_sub(base);
        let reward = U256::from(tip) * U256::from(result.gas().used());
        if !reward.is_zero() && balance(&evm.ctx, beneficiary).checked_add(reward).is_none() {
            return Err(EVMError::Custom("BeneficiaryOverflow".into()));
        }
        evm.ctx.journal_mut().balance_incr(beneficiary, reward)?;
        Ok(())
    }

    fn run_exec_loop(&mut self, evm: &mut Self::Evm, first: FrameInit) -> Result<FrameResult, Error> {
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
        // As in revm-handler 11, only return through the frame stack when a
        // parent exists. Check the payment before entering *each* child.
        if let Some(done) = start_frame(evm, first)? {
            return Ok(done);
        }
        loop {
            let result = match evm.frame_run()? {
                ItemOrResult::Item(child) => match start_frame(evm, child)? {
                    Some(done) => done,
                    None => continue,
                },
                ItemOrResult::Result(done) => done,
            };
            if let Some(done) = evm.frame_return_result(result)? {
                return Ok(done);
            }
        }
    }
}

// revm 30 debits the caller before testing for recipient overflow and
// does not journal that debit. This can only arise in synthetic states.
// Preserve revm's precedence for depth and insufficient funds. DELEGATECALL
// has apparent value only and CALLCODE transfers to the caller itself.
fn start_frame(evm: &mut Vm<'_>, frame: FrameInit) -> Result<Option<FrameResult>, Error> {
    if let FrameInput::Call(input) = &frame.frame_input {
        let value = input.transfer_value().unwrap_or_default();
        if !value.is_zero()
            && input.target_address != input.caller
            && frame.depth <= 1024
            && balance(&evm.ctx, input.target_address).checked_add(value).is_none()
            && balance(&evm.ctx, input.caller) >= value
        {
            return Ok(Some(FrameResult::Call(CallOutcome {
                result: InterpreterResult {
                    result: InstructionResult::OverflowPayment,
                    gas: Gas::new(input.gas_limit),
                    output: Bytes::new(),
                },
                memory_offset: input.return_memory_offset.clone(),
            })));
        }
    }
    Ok(match evm.frame_init(frame)? {
        ItemOrResult::Item(_) => None,
        ItemOrResult::Result(result) => Some(result),
    })
}
