//! One interface over every engine. `load` hands an engine code it has not seen and
//! returns the time spent turning raw bytes into that engine's code object. `call`
//! restores the pre-state untimed, runs the transaction, and times only that.
//!
//! Hashing code and writing accounts to the database is untimed for every engine: a
//! node reads the hash from the account record. The timed region of `call` is the same
//! as in `bench-uncached`.
use crate::case::{Case, Fork};
use alloy_consensus::{TxLegacy, transaction::Recovered};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256, keccak256};
use rustc_hash::FxHashMap;
use std::{hint::black_box, sync::Arc, time::Instant};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Outcome {
    pub success: bool,
    pub gas: u64,
    pub output: Vec<u8>,
}

pub trait Engine {
    fn name(&self) -> &'static str;
    fn load(&mut self, id: usize, case: &Case) -> Result<u64, String>;
    fn call(&mut self, id: usize) -> Result<(u64, Outcome), String>;
    fn forget(&mut self, id: usize);
}

fn nanos(start: Instant) -> u64 {
    start.elapsed().as_nanos() as u64
}

fn missing(id: usize) -> String {
    format!("contract {id} was never loaded")
}

fn word(bytes: &[u8; 32]) -> U256 {
    U256::from_be_bytes(*bytes)
}

fn text(err: impl std::fmt::Debug) -> String {
    format!("{err:?}")
}

// ---------------------------------------------------------------- revm

mod r {
    pub use revm::{
        ExecuteEvm, MainBuilder, MainContext,
        bytecode::Bytecode,
        context::{BlockEnv, CfgEnv, Context, TxEnv},
        context_interface::result::ExecutionResult,
        database::CacheDB,
        database_interface::EmptyDB,
        primitives::hardfork::SpecId,
        state::AccountInfo,
    };
}

struct RevmCase {
    cfg: r::CfgEnv,
    block: r::BlockEnv,
    tx: r::TxEnv,
    state: Arc<r::CacheDB<r::EmptyDB>>,
}

#[derive(Default)]
pub struct Revm(FxHashMap<usize, RevmCase>);

impl Engine for Revm {
    fn name(&self) -> &'static str {
        "revm"
    }

    fn load(&mut self, id: usize, case: &Case) -> Result<u64, String> {
        let mut spent = 0;
        let mut state = r::CacheDB::<r::EmptyDB>::default();
        for account in &case.accounts {
            let address = Address::from(account.address);
            let mut info = r::AccountInfo {
                balance: word(&account.balance),
                nonce: account.nonce,
                ..Default::default()
            };
            if !account.code.is_empty() {
                info.code_hash = keccak256(&account.code);
                let raw = Bytes::from(account.code.clone());
                let start = Instant::now();
                let code = black_box(r::Bytecode::new_legacy(raw));
                spent += nanos(start);
                info.code = Some(code);
            }
            state.insert_account_info(address, info);
            for (key, value) in &account.slots {
                state
                    .insert_account_storage(address, word(key), word(value))
                    .map_err(text)?;
            }
        }
        let mut cfg = r::CfgEnv::new();
        cfg.set_spec_and_mainnet_gas_params(match case.fork {
            Fork::Cancun => r::SpecId::CANCUN,
            Fork::Osaka => r::SpecId::OSAKA,
        });
        cfg = cfg.disable_tx_chain_id_check();
        cfg.chain_id = case.chain_id;
        let block = r::BlockEnv {
            number: U256::from(case.number),
            beneficiary: Address::from(case.coinbase),
            timestamp: U256::from(case.timestamp),
            gas_limit: case.block_gas_limit,
            basefee: case.base_fee,
            difficulty: U256::ZERO,
            prevrandao: Some(B256::from(case.prevrandao)),
            ..Default::default()
        };
        let tx = r::TxEnv::builder()
            .caller(Address::from(case.from))
            .kind(TxKind::Call(Address::from(case.to)))
            .nonce(case.nonce)
            .gas_limit(case.gas_limit)
            .gas_price(case.gas_price)
            .value(word(&case.value))
            .data(Bytes::from(case.input.clone()))
            .build()
            .map_err(text)?;
        self.0.insert(
            id,
            RevmCase {
                cfg,
                block,
                tx,
                state: Arc::new(state),
            },
        );
        Ok(spent)
    }

    fn call(&mut self, id: usize) -> Result<(u64, Outcome), String> {
        use r::{ExecuteEvm as _, MainBuilder as _, MainContext as _};
        let held = self.0.get(&id).ok_or_else(|| missing(id))?;
        let mut evm = r::Context::mainnet()
            .with_db(r::CacheDB::new(Arc::clone(&held.state)))
            .with_cfg(held.cfg.clone())
            .with_block(held.block.clone())
            .build_mainnet();
        let start = Instant::now();
        let done = black_box(evm.transact(held.tx.clone())).map_err(text)?;
        let spent = nanos(start);
        let outcome = match done.result {
            r::ExecutionResult::Success { gas, output, .. } => Outcome {
                success: true,
                gas: gas.tx_gas_used(),
                output: output.into_data().to_vec(),
            },
            r::ExecutionResult::Revert { gas, output, .. } => Outcome {
                success: false,
                gas: gas.tx_gas_used(),
                output: output.to_vec(),
            },
            r::ExecutionResult::Halt { gas, .. } => Outcome {
                success: false,
                gas: gas.tx_gas_used(),
                output: Vec::new(),
            },
        };
        Ok((spent, outcome))
    }

    fn forget(&mut self, id: usize) {
        self.0.remove(&id);
    }
}

// ---------------------------------------------------------------- evm2

mod e2 {
    pub use evm2::{
        BaseEvmTypes, Evm, ExecutedTx, Precompiles, SpecId,
        bytecode::Bytecode,
        env::{BlockEnv, BlockEnvExt},
        ethereum::{RecoveredTxEnvelope, TxEnvelope, ethereum_tx_registry},
        evm::{AccountInfo, InMemoryDB},
    };
}

struct Evm2Case {
    spec: e2::SpecId,
    block: e2::BlockEnv,
    tx: e2::RecoveredTxEnvelope,
    state: e2::InMemoryDB,
}

#[derive(Default)]
pub struct Evm2(FxHashMap<usize, Evm2Case>);

impl Engine for Evm2 {
    fn name(&self) -> &'static str {
        "evm2"
    }

    fn load(&mut self, id: usize, case: &Case) -> Result<u64, String> {
        let mut spent = 0;
        let mut state = e2::InMemoryDB::default();
        for account in &case.accounts {
            let address = Address::from(account.address);
            let raw = Bytes::from(account.code.clone());
            let start = Instant::now();
            let code = black_box(e2::Bytecode::from_stored(raw));
            if !account.code.is_empty() {
                spent += nanos(start);
            }
            let mut info = e2::AccountInfo::default().with_code(code);
            info.balance = word(&account.balance);
            info.nonce = account.nonce;
            state.insert_account_info(&address, info);
            for (key, value) in &account.slots {
                state.insert_account_storage(&address, &word(key), &word(value));
            }
        }
        let block = e2::BlockEnvExt {
            number: U256::from(case.number),
            beneficiary: Address::from(case.coinbase),
            timestamp: U256::from(case.timestamp),
            gas_limit: U256::from(case.block_gas_limit),
            basefee: U256::from(case.base_fee),
            difficulty: U256::ZERO,
            prevrandao: word(&case.prevrandao),
            ..Default::default()
        };
        let envelope = e2::TxEnvelope::Legacy(TxLegacy {
            chain_id: None,
            nonce: case.nonce,
            gas_price: case.gas_price,
            gas_limit: case.gas_limit,
            to: TxKind::Call(Address::from(case.to)),
            value: word(&case.value),
            input: Bytes::from(case.input.clone()),
        });
        let spec = match case.fork {
            Fork::Cancun => e2::SpecId::CANCUN,
            Fork::Osaka => e2::SpecId::OSAKA,
        };
        let tx = Recovered::new_unchecked(envelope, Address::from(case.from));
        self.0.insert(
            id,
            Evm2Case {
                spec,
                block,
                tx,
                state,
            },
        );
        Ok(spent)
    }

    fn call(&mut self, id: usize) -> Result<(u64, Outcome), String> {
        let held = self.0.get(&id).ok_or_else(|| missing(id))?;
        let mut evm = e2::Evm::<e2::BaseEvmTypes>::new(
            held.spec,
            held.block,
            e2::ethereum_tx_registry(held.spec),
            held.state.clone(),
            e2::Precompiles::base(held.spec),
        );
        let start = Instant::now();
        let done = black_box(evm.transact(&held.tx).map(e2::ExecutedTx::commit)).map_err(text)?;
        let spent = nanos(start);
        let outcome = Outcome {
            success: done.is_success(),
            gas: done.tx_gas_used(),
            output: done.output.to_vec(),
        };
        Ok((spent, outcome))
    }

    fn forget(&mut self, id: usize) {
        self.0.remove(&id);
    }
}

// ---------------------------------------------------------------- ethrex-levm

mod lx {
    pub use ethrex_common::{
        Address, H256, U256,
        types::{
            Account, AccountState, ChainConfig, Code, CodeMetadata, Fork, LegacyTransaction,
            Transaction, TxKind,
        },
    };
    pub use ethrex_crypto::NativeCrypto;
    pub use ethrex_levm::{
        Environment,
        db::{Database, gen_db::GeneralizedDatabase},
        environment::EVMConfig,
        errors::{DatabaseError, TxResult},
        tracing::LevmCallTracer,
        vm::{VM, VMType},
    };
}

/// Backing store for accounts the case does not define: everything is empty.
struct Nothing(u64);

impl lx::Database for Nothing {
    fn get_account_state(&self, _: lx::Address) -> Result<lx::AccountState, lx::DatabaseError> {
        Ok(Default::default())
    }
    fn get_storage_value(
        &self,
        _: lx::Address,
        _: lx::H256,
    ) -> Result<lx::U256, lx::DatabaseError> {
        Ok(lx::U256::zero())
    }
    fn get_block_hash(&self, _: u64) -> Result<lx::H256, lx::DatabaseError> {
        Ok(lx::H256::zero())
    }
    fn get_chain_config(&self) -> Result<lx::ChainConfig, lx::DatabaseError> {
        Ok(lx::ChainConfig {
            chain_id: self.0,
            ..Default::default()
        })
    }
    fn get_account_code(&self, _: lx::H256) -> Result<lx::Code, lx::DatabaseError> {
        Ok(Default::default())
    }
    fn get_code_metadata(&self, _: lx::H256) -> Result<lx::CodeMetadata, lx::DatabaseError> {
        Ok(lx::CodeMetadata { length: 0 })
    }
}

struct LevmCase {
    store: Arc<dyn lx::Database>,
    state: FxHashMap<lx::Address, lx::Account>,
    env: lx::Environment,
    tx: lx::Transaction,
}

#[derive(Default)]
pub struct Levm(FxHashMap<usize, LevmCase>);

impl Engine for Levm {
    fn name(&self) -> &'static str {
        "ethrex-levm"
    }

    fn load(&mut self, id: usize, case: &Case) -> Result<u64, String> {
        let mut spent = 0;
        let mut state = FxHashMap::default();
        for account in &case.accounts {
            let raw = bytes::Bytes::from(account.code.clone());
            let hash = lx::H256(keccak256(&account.code).0);
            let start = Instant::now();
            let code = black_box(lx::Code::from_bytecode_unchecked(raw, hash));
            if !account.code.is_empty() {
                spent += nanos(start);
            }
            let slots = account
                .slots
                .iter()
                .map(|(key, value)| (lx::H256(*key), lx::U256::from_big_endian(value)))
                .collect();
            let balance = lx::U256::from_big_endian(&account.balance);
            state.insert(
                lx::Address::from(account.address),
                lx::Account::new(balance, code, account.nonce, slots),
            );
        }
        let fork = match case.fork {
            Fork::Cancun => lx::Fork::Cancun,
            Fork::Osaka => lx::Fork::Osaka,
        };
        let env = lx::Environment {
            origin: lx::Address::from(case.from),
            gas_limit: case.gas_limit,
            config: lx::EVMConfig::new(fork, Default::default()),
            block_number: case.number,
            coinbase: lx::Address::from(case.coinbase),
            timestamp: case.timestamp,
            prev_randao: Some(lx::H256(case.prevrandao)),
            chain_id: lx::U256::from(case.chain_id),
            base_fee_per_gas: lx::U256::from(case.base_fee),
            gas_price: lx::U256::from(case.gas_price),
            block_gas_limit: case.block_gas_limit,
            tx_nonce: case.nonce,
            ..Default::default()
        };
        let tx = lx::Transaction::LegacyTransaction(lx::LegacyTransaction {
            nonce: case.nonce,
            gas_price: lx::U256::from(case.gas_price),
            gas: case.gas_limit,
            to: lx::TxKind::Call(lx::Address::from(case.to)),
            value: lx::U256::from_big_endian(&case.value),
            data: bytes::Bytes::from(case.input.clone()),
            ..Default::default()
        });
        self.0.insert(
            id,
            LevmCase {
                store: Arc::new(Nothing(case.chain_id)),
                state,
                env,
                tx,
            },
        );
        Ok(spent)
    }

    fn call(&mut self, id: usize) -> Result<(u64, Outcome), String> {
        let held = self.0.get(&id).ok_or_else(|| missing(id))?;
        let mut db = lx::GeneralizedDatabase::new_with_account_state(
            Arc::clone(&held.store),
            held.state.clone(),
        );
        let start = Instant::now();
        let mut vm = lx::VM::new(
            held.env.clone(),
            &mut db,
            &held.tx,
            lx::LevmCallTracer::disabled(),
            lx::VMType::L1,
            &lx::NativeCrypto,
            None,
        )
        .map_err(text)?;
        let done = black_box(vm.stateless_execute()).map_err(text)?;
        let spent = nanos(start);
        let outcome = Outcome {
            success: matches!(done.result, lx::TxResult::Success),
            gas: done.gas_used,
            output: done.output.to_vec(),
        };
        Ok((spent, outcome))
    }

    fn forget(&mut self, id: usize) {
        self.0.remove(&id);
    }
}
