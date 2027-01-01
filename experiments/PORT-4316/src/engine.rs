//! evm2 executing one transition at a time against a [`View`].

use crate::{
    Result,
    bundle::Tx,
    capsule::{Acct, Action, BlockHead, Footprint, Outcome, Write, logs_digest},
    state::{Escape, Tap, View, withdraw},
};
use alloy_consensus::{
    TxEip1559, TxEip2930, TxEip4844, TxEip7702, TxLegacy, transaction::Recovered,
};
use alloy_eips::{
    eip2930::{AccessList, AccessListItem},
    eip7702::{Authorization, SignedAuthorization},
    eip7840::BlobParams,
};
use alloy_primitives::{Address, B256, KECCAK256_EMPTY, TxKind, U256};
use evm2::{
    BaseEvmTypes, Evm, ExecutedTx, Precompiles, SpecId,
    bytecode::Bytecode,
    env::BlockEnvExt,
    ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry},
    evm::{AccountInfo, Database, Db, EmptyDB, SystemTx, inspector::Inspector},
    interpreter::{Interpreter, Message, MessageResult},
};
use std::{cell::Cell, rc::Rc};

const SPEC: SpecId = SpecId::OSAKA;

impl<V: View + 'static> Database for Tap<V> {
    type Error = Escape;

    fn get_account(&mut self, address: &Address) -> Result<Option<AccountInfo>, Escape> {
        let Some(account) = self.account(address)? else {
            return Ok(None);
        };
        let mut info = AccountInfo::default();
        info.balance = account.balance;
        info.nonce = account.nonce;
        info.code_hash = account.code;
        info.code = Some(if account.code == KECCAK256_EMPTY {
            Bytecode::default()
        } else {
            self.code(&account.code)?
        });
        Ok(Some(info))
    }
    fn get_code_by_hash(&mut self, hash: &B256) -> Result<Bytecode, Escape> {
        self.code(hash)
    }
    fn get_storage(&mut self, address: &Address, key: &U256) -> Result<U256, Escape> {
        self.slot(address, key)
    }
    fn get_block_hash(&mut self, number: &U256) -> Result<B256, Escape> {
        self.hash(number)
    }
}

/// Records which opcodes and precompiles run.
struct Tracer(Rc<Cell<Footprint>>);

impl Inspector<BaseEvmTypes> for Tracer {
    fn step(&mut self, interp: &mut Interpreter<'_, '_, BaseEvmTypes>) {
        let mut f = self.0.get();
        f.opcodes.set_bit(interp.opcode() as usize, true);
        self.0.set(f);
    }
    fn call(
        &mut self,
        _: &mut Interpreter<'_, '_, BaseEvmTypes>,
        message: &mut Message<BaseEvmTypes>,
    ) -> Option<MessageResult<BaseEvmTypes>> {
        if let Some(bit) = Footprint::precompile_bit(&message.call_target) {
            let mut f = self.0.get();
            f.precompiles |= bit;
            self.0.set(f);
        }
        None
    }
}

/// Outcome plus the codes the transition deployed.
pub struct Executed {
    pub outcome: Outcome,
    pub deployed: Vec<(B256, Bytecode)>,
}

pub struct Evm2 {
    evm: Evm<'static, BaseEvmTypes>,
    block: Option<B256>,
    footprint: Option<Rc<Cell<Footprint>>>,
}

impl Evm2 {
    pub fn new(trace: bool) -> Self {
        let mut evm = Evm::new(
            SPEC,
            BlockEnvExt::default(),
            ethereum_tx_registry(SPEC),
            EmptyDB::default(),
            Precompiles::base(SPEC),
        );
        let footprint = trace.then(Rc::<Cell<Footprint>>::default);
        if let Some(cell) = &footprint {
            evm.set_inspector(Tracer(Rc::clone(cell)));
            evm.set_inspect_system_calls(true);
        }
        Self {
            evm,
            block: None,
            footprint,
        }
    }

    pub fn footprint(&self) -> Footprint {
        self.footprint.as_ref().map(|c| c.get()).unwrap_or_default()
    }

    pub fn run<V: View + 'static>(
        &mut self,
        head: &BlockHead,
        action: &Action,
        tap: Tap<V>,
    ) -> Result<Executed> {
        if let Some(cell) = &self.footprint {
            cell.set(Footprint::default());
        }
        if let Action::Withdrawals(list) = action {
            return Ok(Executed {
                outcome: withdraw(&tap, list)?,
                deployed: Vec::new(),
            });
        }
        if self.block != Some(head.hash) {
            self.evm.set_block(block_env(head));
            self.block = Some(head.hash);
        }
        let escaped = Rc::clone(&tap.escaped);
        self.evm.set_database(Db::new(tap));
        let executed = match action {
            Action::System { target, data } => {
                self.evm.system_call(SystemTx::new(*target, data.clone()))
            }
            Action::Tx(tx) => self.evm.transact(&envelope(tx)?),
            Action::Withdrawals(_) => unreachable!("handled above"),
        }
        .map_err(|e| format!("rejected: {e}"))?;
        // An engine may turn a failed load into an ordinary halt. It is still an escape.
        if let Some(key) = escaped.take() {
            return Err(Escape(key).into());
        }
        let (writes, deployed) = changes(&executed);
        let result = executed.discard();
        let system = matches!(action, Action::System { .. });
        Ok(Executed {
            outcome: Outcome {
                status: result.is_success(),
                // Receipts do not cover system calls; their raw gas is still compared.
                gas: if system {
                    result.total_gas_spent
                } else {
                    result.tx_gas_used()
                },
                logs: logs_digest(&result.logs),
                writes,
            },
            deployed,
        })
    }
}

fn acct(info: &AccountInfo) -> Acct {
    Acct {
        balance: info.balance,
        nonce: info.nonce,
        code: info.code_hash,
    }
}

fn changes(executed: &ExecutedTx<'_, '_, BaseEvmTypes>) -> (Vec<Write>, Vec<(B256, Bytecode)>) {
    let (mut writes, mut deployed) = (Vec::new(), Vec::new());
    for change in executed.account_changes() {
        let (old, new) = (change.original.map(acct), change.current.map(acct));
        if old != new {
            writes.push(Write::Account(change.address, new));
        }
        // An account without code has no storage, so wiping it is not a state change.
        if change.storage.wiped && old.is_some_and(|a| a.code != KECCAK256_EMPTY) {
            writes.push(Write::Wipe(change.address));
        }
        for (key, value) in change.storage.changed_slots() {
            writes.push(Write::Slot(change.address, *key, value.current));
        }
        if let Some((hash, code)) = change.code {
            deployed.push((hash, code.clone()));
        }
    }
    writes.sort_unstable();
    (writes, deployed)
}

fn block_env(head: &BlockHead) -> BlockEnvExt {
    BlockEnvExt {
        number: U256::from(head.number),
        beneficiary: head.coinbase,
        timestamp: U256::from(head.timestamp),
        gas_limit: U256::from(head.gas_limit),
        basefee: head.base_fee,
        prevrandao: U256::from_be_bytes(head.randao.0),
        blob_basefee: U256::from(BlobParams::bpo2().calc_blob_fee(head.excess_blob_gas)),
        ..Default::default()
    }
}

fn envelope(tx: &Tx) -> Result<RecoveredTxEnvelope> {
    let to = tx.to.map_or(TxKind::Create, TxKind::Call);
    let target = || tx.to.ok_or("blob or set-code transaction has no recipient");
    let access_list = AccessList(
        tx.access_list
            .iter()
            .map(|a| AccessListItem {
                address: a.address,
                storage_keys: a.storage_keys.clone(),
            })
            .collect(),
    );
    let (chain_id, nonce, gas_limit, value) = (1, tx.nonce, tx.gas, tx.value);
    let input = tx.input.clone();
    let gas_price: u128 = tx.gas_price.try_into()?;
    let max_fee_per_gas: u128 = tx.max_fee_per_gas.try_into()?;
    let max_priority_fee_per_gas: u128 = tx.max_priority_fee_per_gas.try_into()?;
    let envelope = match tx.r#type {
        0 => TxEnvelope::Legacy(TxLegacy {
            chain_id: Some(chain_id),
            nonce,
            gas_price,
            gas_limit,
            to,
            value,
            input,
        }),
        1 => TxEnvelope::Eip2930(TxEip2930 {
            chain_id,
            nonce,
            gas_price,
            gas_limit,
            to,
            value,
            input,
            access_list,
        }),
        2 => TxEnvelope::Eip1559(TxEip1559 {
            chain_id,
            nonce,
            gas_limit,
            max_fee_per_gas,
            max_priority_fee_per_gas,
            to,
            value,
            input,
            access_list,
        }),
        3 => TxEnvelope::Eip4844(
            TxEip4844 {
                chain_id,
                nonce,
                gas_limit,
                max_fee_per_gas,
                max_priority_fee_per_gas,
                to: target()?,
                value,
                input,
                access_list,
                blob_versioned_hashes: tx.blob_versioned_hashes.clone(),
                max_fee_per_blob_gas: tx.max_fee_per_blob_gas.try_into()?,
            }
            .into(),
        ),
        4 => TxEip7702 {
            chain_id,
            nonce,
            gas_limit,
            max_fee_per_gas,
            max_priority_fee_per_gas,
            to: target()?,
            value,
            input,
            access_list,
            authorization_list: tx
                .authorization_list
                .iter()
                .map(|a| {
                    let auth = Authorization {
                        chain_id: a.chain_id,
                        address: a.address,
                        nonce: a.nonce,
                    };
                    SignedAuthorization::new_unchecked(auth, a.y_parity, a.r, a.s)
                })
                .collect(),
        }
        .into(),
        kind => return Err(format!("unsupported transaction type {kind}").into()),
    };
    Ok(Recovered::new_unchecked(envelope, tx.from))
}
