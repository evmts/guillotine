//! Sequential execution of transaction batches on revm.

use crate::oracle::Oracle;
use revm::{
    context::{BlockEnv, CfgEnv, Context, TxEnv},
    context_interface::{
        block::BlobExcessGasAndPrice,
        result::{EVMError, ExecutionResult, HaltReason, InvalidTransaction, Output},
        transaction::{AccessList, AccessListItem},
        ContextTr, ContextSetters,
    },
    database::{AccountState, CacheDB, EmptyDB},
    handler::Handler,
    primitives::{hardfork::SpecId, Address, Bytes, Log, TxKind, B256, KECCAK_EMPTY, U256},
    state::{AccountInfo, Bytecode},
    DatabaseCommit, ExecuteEvm, MainBuilder, MainContext,
};
use std::time::Instant;

/// Status numbers of tools/gpu-evm/types.zig.
pub mod status {
    pub const SUCCESS: u32 = 1;
    pub const REVERT: u32 = 2;
    pub const OUT_OF_GAS: u32 = 3;
    pub const STACK_UNDERFLOW: u32 = 4;
    pub const STACK_OVERFLOW: u32 = 5;
    pub const INVALID_JUMP: u32 = 6;
    pub const INVALID_OPCODE: u32 = 7;
    pub const STATIC_WRITE: u32 = 8;
    pub const RETURNDATA_OOB: u32 = 9;
    pub const CREATE_COLLISION: u32 = 10;
    pub const CODE_TOO_LARGE: u32 = 11;
    pub const CODE_PREFIX: u32 = 12;
    pub const INITCODE_TOO_LARGE: u32 = 13;
    pub const NONCE_LIMIT: u32 = 14;
    pub const CALL_DEPTH: u32 = 15;
    pub const CALL_BALANCE: u32 = 16;
    pub const PRECOMPILE: u32 = 17;
    pub const HALT: u32 = 31;
    pub const BAD_NONCE: u32 = 32;
    pub const BAD_BALANCE: u32 = 33;
    pub const BAD_INTRINSIC: u32 = 34;
    pub const BAD_FEE: u32 = 35;
    pub const BAD_TIP: u32 = 36;
    pub const BAD_SENDER: u32 = 37;
    pub const BAD_GAS_CAP: u32 = 38;
    pub const BAD_BLOCK_GAS: u32 = 39;
    pub const BAD_INITCODE: u32 = 40;
    pub const BAD_NONCE_MAX: u32 = 41;
    pub const BAD_TYPE: u32 = 42;
    pub const INVALID: u32 = 63;
    pub const UNSUPPORTED_TX: u32 = 66;
}

/// A transaction, with the meaning of types.Transaction.
#[derive(Clone, Default)]
pub struct Tx {
    pub kind: u8,
    pub from: Address,
    pub to: Option<Address>,
    pub nonce: u64,
    pub gas_limit: u64,
    pub max_fee: U256,
    pub priority_fee: U256,
    pub value: U256,
    pub data: Vec<u8>,
    pub access_list: Vec<(Address, Vec<U256>)>,
}

/// The block environment, with the meaning of types.Block.
#[derive(Clone, Default)]
pub struct BlockInput {
    pub coinbase: Address,
    pub number: u64,
    pub timestamp: u64,
    pub gas_limit: u64,
    pub base_fee: U256,
    pub blob_base_fee: U256,
    pub prevrandao: U256,
    pub chain_id: u64,
    pub hashes: Vec<B256>,
}

#[derive(Clone, Default)]
pub struct Account {
    pub address: Address,
    pub nonce: u64,
    pub balance: U256,
    pub code: Vec<u8>,
    pub storage: Vec<(U256, U256)>,
}

#[derive(Clone, Default)]
pub struct Receipt {
    pub status: u32,
    pub gas_used: u64,
    pub gas_refund: u64,
    pub output: Bytes,
    pub logs: Vec<Log>,
    pub created: Option<Address>,
}

/// One state and the fork it runs on.
pub struct Executor {
    spec: SpecId,
    db: CacheDB<EmptyDB>,
    /// Nanoseconds of the last batch: validation, execution and commit of every transaction.
    pub last_ns: u64,
}

/// A transaction in revm's form, or the status it gets without execution.
enum Prepared {
    Run(Box<TxEnv>),
    Refuse(u32),
}

impl Executor {
    /// `fork` is a value of types.Fork.
    pub fn new(fork: u32) -> Result<Executor, String> {
        let spec = match fork {
            0 => SpecId::CANCUN,
            1 => SpecId::PRAGUE,
            2 => SpecId::OSAKA,
            _ => return Err(format!("unknown fork {fork}")),
        };
        Ok(Executor { spec, db: CacheDB::new(EmptyDB::default()), last_ns: 0 })
    }

    /// Replaces the state.
    pub fn load(&mut self, accounts: Vec<Account>) -> Result<(), String> {
        self.db = CacheDB::new(EmptyDB::default());
        for account in accounts {
            let mut info = AccountInfo {
                balance: account.balance,
                nonce: account.nonce,
                code_hash: KECCAK_EMPTY,
                code: None,
            };
            if !account.code.is_empty() {
                // Decoding a designator enables delegation even before Prague in revm 30.
                // Incomplete markers remain executable legacy bytes on every fork.
                let code = if self.spec >= SpecId::PRAGUE
                    && account.code.len() == 23
                    && account.code.starts_with(&[0xef, 1, 0])
                {
                    Bytecode::new_eip7702(Address::from_slice(&account.code[3..]))
                } else {
                    Bytecode::new_legacy(account.code.into())
                };
                info.code_hash = code.hash_slow();
                info.code = Some(code);
            }
            self.db.insert_account_info(account.address, info);
            for (key, value) in account.storage {
                if !value.is_zero() {
                    match self.db.insert_account_storage(account.address, key, value) {
                        Ok(()) => {}
                        Err(never) => match never {},
                    }
                }
            }
        }
        Ok(())
    }

    /// Runs the transactions one after the other. An invalid transaction gets a status and changes nothing.
    pub fn execute(&mut self, txs: Vec<Tx>, block: &BlockInput) -> Result<Vec<Receipt>, String> {
        let prepared: Vec<Prepared> = txs.into_iter().map(|tx| prepare(tx, block.chain_id)).collect();
        let mut receipts = Vec::with_capacity(prepared.len());
        self.set_hashes(block);
        let mut cfg = CfgEnv::new_with_spec(self.spec);
        cfg.chain_id = block.chain_id;
        let env = block_env(block)?;
        let mut evm = Context::mainnet().with_db(&mut self.db).with_block(env).with_cfg(cfg).build_mainnet();
        crate::oracle::install(&mut evm, self.spec);
        let started = Instant::now();
        for item in prepared {
            let tx = match item {
                Prepared::Run(tx) => *tx,
                Prepared::Refuse(status) => {
                    receipts.push(Receipt { status, ..Default::default() });
                    continue;
                }
            };
            // Like ExecuteEvm::transact, finalize the journal even on rejection.
            evm.ctx.set_tx(tx);
            let mut oracle = Oracle::default();
            let result = oracle.run(&mut evm);
            let state = evm.finalize();
            match result {
                Ok(done) => {
                    // EIP-161: a touched account that ends empty is deleted. CacheDB would keep it.
                    let empty: Vec<Address> = state
                        .iter()
                        .filter(|(_, account)| account.is_touched() && account.info.is_empty())
                        .map(|(address, _)| *address)
                        .collect();
                    let db = evm.ctx.db_mut();
                    db.commit(state);
                    for address in empty {
                        db.cache.accounts.remove(&address);
                    }
                    receipts.push(receipt(done, oracle.refund.get()));
                }
                Err(EVMError::Transaction(reason)) => {
                    receipts.push(Receipt { status: rejection(&reason), ..Default::default() });
                }
                Err(EVMError::Custom(message)) => return Err(message),
                Err(other) => return Err(format!("{other:?}")),
            }
        }
        self.last_ns = started.elapsed().as_nanos() as u64;
        Ok(receipts)
    }

    /// Without this the database would invent a hash for every number.
    fn set_hashes(&mut self, block: &BlockInput) {
        self.db.cache.block_hashes.clear();
        for age in 0..256u64 {
            let Some(number) = block.number.checked_sub(age + 1) else { break };
            let hash = block.hashes.get(age as usize).copied().unwrap_or_default();
            self.db.cache.block_hashes.insert(U256::from(number), hash);
        }
    }

    /// The whole state, sorted by address, storage sorted by key, without zero slots and without accounts that
    /// have no nonce, balance, code and storage.
    pub fn dump(&self) -> Result<Vec<Account>, String> {
        let mut out = Vec::new();
        for (address, entry) in &self.db.cache.accounts {
            if entry.account_state == AccountState::NotExisting {
                continue;
            }
            let mut storage: Vec<(U256, U256)> =
                entry.storage.iter().filter(|(_, v)| !v.is_zero()).map(|(k, v)| (*k, *v)).collect();
            storage.sort();
            if entry.info.is_empty() && storage.is_empty() {
                continue;
            }
            let code = if entry.info.code_hash == KECCAK_EMPTY || entry.info.code_hash.is_zero() {
                Vec::new()
            } else {
                let found = self.db.cache.contracts.get(&entry.info.code_hash);
                found.ok_or("code is missing")?.original_byte_slice().to_vec()
            };
            out.push(Account {
                address: *address,
                nonce: entry.info.nonce,
                balance: entry.info.balance,
                code,
                storage,
            });
        }
        out.sort_by_key(|account| account.address);
        Ok(out)
    }
}

fn block_env(block: &BlockInput) -> Result<BlockEnv, String> {
    let price = u128::try_from(block.blob_base_fee).map_err(|_| "blob base fee is too large")?;
    Ok(BlockEnv {
        number: U256::from(block.number),
        beneficiary: block.coinbase,
        timestamp: U256::from(block.timestamp),
        gas_limit: block.gas_limit,
        basefee: u64::try_from(block.base_fee).map_err(|_| "base fee is too large")?,
        difficulty: U256::ZERO,
        prevrandao: Some(B256::from(block.prevrandao.to_be_bytes())),
        blob_excess_gas_and_price: Some(BlobExcessGasAndPrice { excess_blob_gas: 0, blob_gasprice: price }),
    })
}

fn prepare(tx: Tx, chain_id: u64) -> Prepared {
    // types.Transaction has no blob hashes and no authorizations.
    if tx.kind > 2 {
        return Prepared::Refuse(status::UNSUPPORTED_TX);
    }
    // revm ignores the access list of a legacy transaction, which cannot have one.
    if tx.kind == 0 && !tx.access_list.is_empty() {
        return Prepared::Refuse(status::BAD_TYPE);
    }
    // EIP-2681. The pinned handler saturates rather than rejects on CALL.
    if tx.nonce == u64::MAX {
        return Prepared::Refuse(status::BAD_NONCE_MAX);
    }
    // revm stores fees in 128 bits.
    let (Ok(max_fee), Ok(priority)) = (u128::try_from(tx.max_fee), u128::try_from(tx.priority_fee)) else {
        return Prepared::Refuse(status::UNSUPPORTED_TX);
    };
    let access_list = tx.access_list.into_iter().map(|(address, keys)| AccessListItem {
        address,
        storage_keys: keys.into_iter().map(|key| B256::from(key.to_be_bytes())).collect(),
    });
    Prepared::Run(Box::new(TxEnv {
        tx_type: tx.kind,
        caller: tx.from,
        gas_limit: tx.gas_limit,
        gas_price: max_fee,
        kind: tx.to.map_or(TxKind::Create, TxKind::Call),
        value: tx.value,
        data: tx.data.into(),
        nonce: tx.nonce,
        chain_id: Some(chain_id),
        access_list: AccessList(access_list.collect()),
        gas_priority_fee: if tx.kind == 2 { Some(priority) } else { None },
        blob_hashes: Vec::new(),
        max_fee_per_blob_gas: 0,
        authorization_list: Vec::new(),
    }))
}

fn receipt(result: ExecutionResult, gas_refund: u64) -> Receipt {
    match result {
        ExecutionResult::Success { gas_used, logs, output, .. } => {
            let created = match &output {
                Output::Create(_, address) => *address,
                Output::Call(_) => None,
            };
            Receipt {
                status: status::SUCCESS,
                gas_used,
                gas_refund,
                output: output.into_data(),
                logs,
                created,
            }
        }
        ExecutionResult::Revert { gas_used, output } => {
            Receipt { status: status::REVERT, gas_used, output, ..Default::default() }
        }
        ExecutionResult::Halt { reason, gas_used } => {
            Receipt { status: halt(&reason), gas_used, ..Default::default() }
        }
    }
}

fn halt(reason: &HaltReason) -> u32 {
    match reason {
        HaltReason::OutOfGas(_) => status::OUT_OF_GAS,
        HaltReason::OpcodeNotFound | HaltReason::InvalidFEOpcode | HaltReason::NotActivated => status::INVALID_OPCODE,
        HaltReason::InvalidJump => status::INVALID_JUMP,
        HaltReason::StackUnderflow => status::STACK_UNDERFLOW,
        HaltReason::StackOverflow => status::STACK_OVERFLOW,
        HaltReason::OutOfOffset => status::RETURNDATA_OOB,
        HaltReason::CreateCollision => status::CREATE_COLLISION,
        HaltReason::PrecompileError | HaltReason::PrecompileErrorWithContext(_) => status::PRECOMPILE,
        HaltReason::NonceOverflow => status::NONCE_LIMIT,
        HaltReason::CreateContractSizeLimit => status::CODE_TOO_LARGE,
        HaltReason::CreateContractStartingWithEF => status::CODE_PREFIX,
        HaltReason::CreateInitCodeSizeLimit => status::INITCODE_TOO_LARGE,
        HaltReason::StateChangeDuringStaticCall | HaltReason::CallNotAllowedInsideStatic => status::STATIC_WRITE,
        HaltReason::OutOfFunds => status::CALL_BALANCE,
        HaltReason::CallTooDeep => status::CALL_DEPTH,
        HaltReason::OverflowPayment => status::HALT,
    }
}

fn rejection(reason: &InvalidTransaction) -> u32 {
    use InvalidTransaction as I;
    match reason {
        I::PriorityFeeGreaterThanMaxFee => status::BAD_TIP,
        I::GasPriceLessThanBasefee => status::BAD_FEE,
        I::CallerGasLimitMoreThanBlock => status::BAD_BLOCK_GAS,
        I::CallGasCostMoreThanGasLimit { .. } | I::GasFloorMoreThanGasLimit { .. } => status::BAD_INTRINSIC,
        I::RejectCallerWithCode => status::BAD_SENDER,
        I::LackOfFundForMaxFee { .. } | I::OverflowPaymentInTransaction => status::BAD_BALANCE,
        I::NonceOverflowInTransaction => status::BAD_NONCE_MAX,
        I::NonceTooHigh { .. } | I::NonceTooLow { .. } => status::BAD_NONCE,
        I::CreateInitCodeSizeLimit => status::BAD_INITCODE,
        I::TxGasLimitGreaterThanCap { .. } => status::BAD_GAS_CAP,
        I::AccessListNotSupported | I::Eip2930NotSupported | I::Eip1559NotSupported => status::BAD_TYPE,
        _ => status::INVALID,
    }
}
