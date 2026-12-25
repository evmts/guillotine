//! Per-state `op-revm` execution, set up like the comparator's tuned Base peer
//! (`bench/chains/builtins/op_peer.rs`): persistent VM, analyzed bytecode, injected
//! L1 attributes, and only `transact_commit` inside the clock.
use crate::surface::{FeeState, Reject};
use op_revm::revm::{
    Context, ExecuteCommitEvm, InspectCommitEvm, Journal,
    bytecode::Bytecode,
    context::{
        BlockEnv, CfgEnv, TxEnv,
        result::{EVMError, InvalidTransaction},
    },
    context_interface::JournalTr,
    database::CacheDB,
    database_interface::EmptyDB,
    inspector::{Inspector, NoOpInspector},
    interpreter::interpreter::EthInterpreter,
    primitives::{Address, B256, Bytes, Log, TxKind, U256, address, keccak256},
    state::AccountInfo,
};
use op_revm::{
    DefaultOp, L1BlockInfo, OpBuilder, OpSpecId, OpTransaction, OpTransactionError,
    api::builder::DefaultOpEvm, constants,
};
use std::time::Instant;

pub const CHAIN_ID: u64 = 8453;
pub const SENDER: Address = address!("00000000000000000000000000000000000a11ce");
pub const RECIPIENT: Address = address!("0000000000000000000000000000000000000b0b");
pub const BENEFICIARY: Address = address!("0000000000000000000000000000000000000fee");
const SPEC: OpSpecId = OpSpecId::KARST;
const BLOCK: u64 = 53_000_000;
const TIME: u64 = 1_793_901_600;

#[derive(Clone, Debug)]
pub struct Account {
    pub address: Address,
    pub code: Bytes,
    pub balance: u128,
}

/// One transaction and the state it runs against.
#[derive(Clone, Debug)]
pub struct Case {
    pub name: &'static str,
    pub sender: Address,
    pub to: Address,
    pub input: Bytes,
    pub value: u128,
    pub balance: u128,
    pub gas_limit: u64,
    pub max_fee: u64,
    pub tip: u64,
    pub accounts: Vec<Account>,
    pub slots: Vec<(Address, U256, U256)>,
    /// Signed EIP-1559 bytes: what gets posted to L1 and priced.
    pub envelope: Bytes,
}

/// Every field the comparator's `Digest` checks (its `fee` is derived from `sender`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Outcome {
    pub success: bool,
    pub gas: u64,
    pub nonce: u64,
    pub sender: U256,
    pub recipient: U256,
    pub beneficiary: U256,
    pub base_vault: U256,
    pub l1_vault: U256,
    pub operator_vault: U256,
    pub storage: B256,
    pub output: B256,
    pub logs: B256,
}

type Db = CacheDB<EmptyDB>;
type Ctx = Context<BlockEnv, OpTransaction<TxEnv>, CfgEnv<OpSpecId>, Db, Journal<Db>, L1BlockInfo>;

pub struct Vm<I = NoOpInspector> {
    evm: DefaultOpEvm<Ctx, I>,
    seed: Db,
    /// Time spent inside the last transaction, setup excluded.
    pub nanos: u128,
    /// The last run failed, so the journal may hold leftovers.
    dirty: bool,
}

fn context(db: Db) -> Ctx {
    let mut cfg = CfgEnv::new_with_spec(SPEC);
    cfg.chain_id = CHAIN_ID;
    Context::op()
        .with_db(db)
        .with_cfg(cfg)
        .with_block(BlockEnv {
            number: U256::from(BLOCK),
            beneficiary: BENEFICIARY,
            timestamp: U256::from(TIME),
            gas_limit: 150_000_000,
            prevrandao: Some(B256::ZERO),
            ..Default::default()
        })
}

fn seed(case: &Case) -> Db {
    let mut db = Db::default();
    db.insert_account_info(
        case.sender,
        AccountInfo {
            balance: U256::from(case.balance),
            ..Default::default()
        },
    );
    for account in &case.accounts {
        let code = Bytecode::new_raw(account.code.clone());
        // A sender entry only adds EIP-7702 delegation: keep its balance and nonce 0.
        let own = account.address == case.sender;
        db.insert_account_info(
            account.address,
            AccountInfo {
                balance: U256::from(if own { case.balance } else { account.balance }),
                nonce: u64::from(!own),
                code_hash: code.hash_slow(),
                code: Some(code),
                ..Default::default()
            },
        );
    }
    for &(address, key, value) in &case.slots {
        db.insert_account_storage(address, key, value)
            .expect("in-memory");
    }
    db
}

impl Vm {
    pub fn new(case: &Case) -> Self {
        Self::with_inspector(case, NoOpInspector)
    }
}

impl<I> Vm<I> {
    pub fn with_inspector(case: &Case, inspector: I) -> Self {
        let seed = seed(case);
        Self {
            evm: context(seed.clone()).build_op_with_inspector(inspector),
            seed,
            nanos: 0,
            dirty: false,
        }
    }

    pub fn into_inspector(self) -> I {
        self.evm.into_inspector()
    }
}

pub fn l1_info(state: &FeeState) -> L1BlockInfo {
    L1BlockInfo {
        l2_block: Some(U256::from(BLOCK)),
        l1_base_fee: U256::from(state.l1_base_fee),
        l1_base_fee_scalar: U256::from(state.l1_base_fee_scalar),
        l1_blob_base_fee: Some(U256::from(state.blob_base_fee)),
        l1_blob_base_fee_scalar: Some(U256::from(state.blob_base_fee_scalar)),
        operator_fee_scalar: Some(U256::from(state.operator_scalar)),
        operator_fee_constant: Some(U256::from(state.operator_constant)),
        ..Default::default()
    }
}

/// Mirrors the state into L1Block storage, so contracts that read it see the same block.
fn write_l1_block(db: &mut Db, state: &FeeState) {
    let scalars = (U256::from(state.l1_base_fee_scalar) << 96)
        | (U256::from(state.blob_base_fee_scalar) << 64);
    let operator = (U256::from(state.operator_scalar) << 64) | U256::from(state.operator_constant);
    for (slot, value) in [
        (constants::L1_BASE_FEE_SLOT, U256::from(state.l1_base_fee)),
        (constants::ECOTONE_L1_FEE_SCALARS_SLOT, scalars),
        (
            constants::ECOTONE_L1_BLOB_BASE_FEE_SLOT,
            U256::from(state.blob_base_fee),
        ),
        (constants::OPERATOR_FEE_SCALARS_SLOT, operator),
    ] {
        db.insert_account_storage(constants::L1_BLOCK_CONTRACT, slot, value)
            .expect("in-memory");
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Failure {
    /// The protocol rejects the transaction at this fee state.
    Rejected(Reject),
    /// Anything else is a harness bug and must surface.
    Unexpected(String),
}

/// Full execution at one fee state. `inspect` routes through the VM's inspector.
pub fn run<I: Inspector<Ctx, EthInterpreter>>(
    vm: &mut Vm<I>,
    case: &Case,
    state: &FeeState,
    inspect: bool,
) -> Result<Outcome, Failure> {
    let mut db = vm.seed.clone();
    write_l1_block(&mut db, state);
    let tx = OpTransaction {
        base: TxEnv::builder()
            .caller(case.sender)
            .kind(TxKind::Call(case.to))
            .value(U256::from(case.value))
            .data(case.input.clone())
            .gas_limit(case.gas_limit)
            .gas_price(case.max_fee.into())
            .gas_priority_fee(Some(case.tip.into()))
            .chain_id(Some(CHAIN_ID))
            .nonce(0)
            .build()
            .map_err(|e| Failure::Unexpected(format!("{e:?}")))?,
        enveloped_tx: Some(case.envelope.clone()),
        ..Default::default()
    };
    let ctx = &mut vm.evm.0.ctx;
    if vm.dirty {
        ctx.journaled_state = Journal::new(db);
        ctx.journaled_state.set_spec_id(SPEC.into_eth_spec());
    } else {
        ctx.journaled_state.database = db;
    }
    ctx.block.basefee = state.base_fee;
    let info = l1_info(state);
    let start = Instant::now();
    ctx.chain = info;
    let result = if inspect {
        vm.evm.inspect_tx_commit(tx)
    } else {
        vm.evm.transact_commit(tx)
    };
    vm.nanos = start.elapsed().as_nanos();
    vm.dirty = result.is_err();
    let result = result.map_err(|error| match error {
        EVMError::Transaction(OpTransactionError::Base(
            InvalidTransaction::GasPriceLessThanBasefee,
        )) => Failure::Rejected(Reject::BaseFeeAboveCap),
        EVMError::Transaction(OpTransactionError::Base(
            InvalidTransaction::LackOfFundForMaxFee { .. },
        )) => Failure::Rejected(Reject::Unaffordable),
        other => Failure::Unexpected(format!("{other:?}")),
    })?;

    let db = &vm.evm.0.ctx.journaled_state.database;
    let account = |address| db.cache.accounts.get(&address);
    let balance = |address| account(address).map(|a| a.info.balance).unwrap_or_default();
    let storage: Vec<u8> = case
        .slots
        .iter()
        .flat_map(|(address, key, _)| {
            let value = account(*address).and_then(|a| a.storage.get(key)).copied();
            value.unwrap_or_default().to_be_bytes::<32>()
        })
        .collect();
    Ok(Outcome {
        success: result.is_success(),
        gas: result.tx_gas_used(),
        nonce: account(case.sender)
            .map(|a| a.info.nonce)
            .unwrap_or_default(),
        sender: balance(case.sender),
        recipient: balance(RECIPIENT),
        beneficiary: balance(BENEFICIARY),
        base_vault: balance(constants::BASE_FEE_RECIPIENT),
        l1_vault: balance(constants::L1_FEE_RECIPIENT),
        operator_vault: balance(constants::OPERATOR_FEE_RECIPIENT),
        storage: keccak256(storage),
        output: keccak256(result.output().map(|o| o.as_ref()).unwrap_or_default()),
        logs: hash_logs(result.logs()),
    })
}

/// `run` with rejections flattened to text, for callers that expect success.
pub fn execute<I: Inspector<Ctx, EthInterpreter>>(
    vm: &mut Vm<I>,
    case: &Case,
    state: &FeeState,
    inspect: bool,
) -> Result<Outcome, String> {
    run(vm, case, state, inspect).map_err(|e| format!("{e:?}"))
}

/// Same log commitment as the comparator, so digests are comparable.
fn hash_logs(logs: &[Log]) -> B256 {
    let mut bytes = Vec::new();
    for log in logs {
        bytes.extend_from_slice(log.address.as_slice());
        bytes.push(log.data.topics().len() as u8);
        for topic in log.data.topics() {
            bytes.extend_from_slice(topic.as_slice());
        }
        bytes.extend_from_slice(&(log.data.data.len() as u32).to_be_bytes());
        bytes.extend_from_slice(&log.data.data);
    }
    keccak256(bytes)
}
