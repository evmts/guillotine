#[path = "../../evm2/src/replay.rs"]
mod replay;

use alloy_primitives as alloy;
use ethrex_common::{
    Address, H256, U256,
    constants::{EMPTY_KECCAK_HASH, SYSTEM_ADDRESS},
    types::{
        AccountInfo, AccountState, AuthorizationTuple, BlockHeader, ChainConfig, Code,
        CodeMetadata, EIP1559Transaction, EIP2930Transaction, EIP4844Transaction,
        EIP7702Transaction, LegacyTransaction, Transaction, TxKind, Withdrawal,
    },
};
use ethrex_crypto::NativeCrypto;
use ethrex_levm::{
    account::LevmAccount,
    db::{Database, gen_db::GeneralizedDatabase},
    errors::DatabaseError,
    vm::VMType,
};
use ethrex_vm::backends::levm::{LEVM, generic_system_contract_levm};
use replay::{Account, Block, Bundle, Replay, Result, Slot};
use std::{
    collections::HashMap,
    rc::Rc,
    sync::{Arc, OnceLock},
};

fn address(value: alloy::Address) -> Address {
    Address::from(value.into_array())
}

fn hash(value: alloy::B256) -> H256 {
    H256(value.0)
}

fn word(value: alloy::U256) -> U256 {
    U256::from_big_endian(&value.to_be_bytes::<32>())
}

struct PreparedBlock {
    header: BlockHeader,
    transactions: Vec<(Address, Transaction)>,
    withdrawals: Vec<Withdrawal>,
}

fn prepare_block(block: &Block) -> Result<PreparedBlock> {
    let header = BlockHeader {
        number: block.number,
        parent_hash: hash(block.parent_hash),
        coinbase: address(block.coinbase),
        timestamp: block.timestamp,
        gas_limit: block.gas_limit,
        base_fee_per_gas: Some(block.base_fee.try_into()?),
        prev_randao: hash(block.prev_randao),
        excess_blob_gas: Some(block.excess_blob_gas),
        blob_gas_used: Some(block.blob_gas_used),
        parent_beacon_block_root: Some(hash(block.parent_beacon_block_root)),
        ..Default::default()
    };
    let transactions = block
        .transactions
        .iter()
        .map(|tx| Ok((address(tx.from), prepare_tx(tx)?)))
        .collect::<Result<_>>()?;
    let withdrawals = block
        .withdrawals
        .iter()
        .map(|withdrawal| Withdrawal {
            index: 0,
            validator_index: 0,
            address: address(withdrawal.address),
            amount: withdrawal.amount_gwei,
        })
        .collect();
    Ok(PreparedBlock {
        header,
        transactions,
        withdrawals,
    })
}

fn prepare_tx(tx: &replay::Transaction) -> Result<Transaction> {
    let to = tx.to.map_or(TxKind::Create, |to| TxKind::Call(address(to)));
    let target = || {
        tx.to
            .map(address)
            .ok_or("blob or set-code transaction has no recipient")
    };
    let value = word(tx.value);
    let data = tx.input.0.clone();
    let access_list = || {
        tx.access_list
            .iter()
            .map(|entry| {
                (
                    address(entry.address),
                    entry.storage_keys.iter().copied().map(hash).collect(),
                )
            })
            .collect()
    };
    Ok(match tx.r#type {
        0 => Transaction::LegacyTransaction(LegacyTransaction {
            nonce: tx.nonce,
            gas_price: word(tx.gas_price),
            gas: tx.gas,
            to,
            value,
            data,
            ..Default::default()
        }),
        1 => Transaction::EIP2930Transaction(EIP2930Transaction {
            chain_id: 1,
            nonce: tx.nonce,
            gas_price: word(tx.gas_price),
            gas_limit: tx.gas,
            to,
            value,
            data,
            access_list: access_list(),
            ..Default::default()
        }),
        2 => Transaction::EIP1559Transaction(EIP1559Transaction {
            chain_id: 1,
            nonce: tx.nonce,
            max_fee_per_gas: tx.max_fee_per_gas.try_into()?,
            max_priority_fee_per_gas: tx.max_priority_fee_per_gas.try_into()?,
            gas_limit: tx.gas,
            to,
            value,
            data,
            access_list: access_list(),
            ..Default::default()
        }),
        3 => Transaction::EIP4844Transaction(EIP4844Transaction {
            chain_id: 1,
            nonce: tx.nonce,
            max_fee_per_gas: tx.max_fee_per_gas.try_into()?,
            max_priority_fee_per_gas: tx.max_priority_fee_per_gas.try_into()?,
            gas: tx.gas,
            to: target()?,
            value,
            data,
            access_list: access_list(),
            blob_versioned_hashes: tx.blob_versioned_hashes.iter().copied().map(hash).collect(),
            max_fee_per_blob_gas: word(tx.max_fee_per_blob_gas),
            ..Default::default()
        }),
        4 => Transaction::EIP7702Transaction(EIP7702Transaction {
            chain_id: 1,
            nonce: tx.nonce,
            max_fee_per_gas: tx.max_fee_per_gas.try_into()?,
            max_priority_fee_per_gas: tx.max_priority_fee_per_gas.try_into()?,
            gas_limit: tx.gas,
            to: target()?,
            value,
            data,
            access_list: access_list(),
            authorization_list: tx
                .authorization_list
                .iter()
                .map(|auth| AuthorizationTuple {
                    chain_id: word(auth.chain_id),
                    address: address(auth.address),
                    nonce: auth.nonce,
                    y_parity: U256::from(auth.y_parity),
                    r_signature: word(auth.r),
                    s_signature: word(auth.s),
                })
                .collect(),
            ..Default::default()
        }),
        kind => return Err(format!("unsupported transaction type {kind}").into()),
    })
}

struct StoredCode {
    raw: bytes::Bytes,
    analyzed: OnceLock<Code>,
}

struct Store {
    hashes: Arc<HashMap<u64, H256>>,
    codes: HashMap<H256, StoredCode>,
}

impl Store {
    fn code(&self, hash: H256) -> std::result::Result<&StoredCode, DatabaseError> {
        self.codes
            .get(&hash)
            .ok_or_else(|| DatabaseError::Custom(format!("missing bytecode {hash}")))
    }
}

impl Database for Store {
    fn get_account_state(&self, _: Address) -> std::result::Result<AccountState, DatabaseError> {
        Ok(AccountState::default())
    }

    fn get_storage_value(&self, _: Address, _: H256) -> std::result::Result<U256, DatabaseError> {
        Ok(U256::zero())
    }

    fn get_block_hash(&self, number: u64) -> std::result::Result<H256, DatabaseError> {
        self.hashes
            .get(&number)
            .copied()
            .ok_or_else(|| DatabaseError::Custom(format!("missing block hash {number}")))
    }

    fn get_chain_config(&self) -> std::result::Result<ChainConfig, DatabaseError> {
        Ok(ChainConfig {
            chain_id: 1,
            shanghai_time: Some(1681338455),
            cancun_time: Some(1710338135),
            prague_time: Some(1746612311),
            osaka_time: Some(1764798551),
            bpo1_time: Some(1765290071),
            bpo2_time: Some(1767747671),
            ..Default::default()
        })
    }

    fn get_account_code(&self, code_hash: H256) -> std::result::Result<Code, DatabaseError> {
        let code = self.code(code_hash)?;
        Ok(code
            .analyzed
            .get_or_init(|| Code::from_bytecode_unchecked(code.raw.clone(), code_hash))
            .clone())
    }

    fn get_code_metadata(
        &self,
        code_hash: H256,
    ) -> std::result::Result<CodeMetadata, DatabaseError> {
        Ok(CodeMetadata {
            length: self.code(code_hash)?.raw.len() as u64,
        })
    }
}

struct Engine {
    db: GeneralizedDatabase,
    codes: Rc<[H256]>,
    blocks: Rc<[PreparedBlock]>,
    block_index: usize,
}

impl Replay for Engine {
    fn seed_account(&mut self, account: &Account) -> Result<()> {
        let owner = address(account.address);
        let info = LevmAccount {
            info: AccountInfo {
                code_hash: self.codes[account.code_id],
                balance: word(account.balance),
                nonce: account.nonce,
            },
            exists: true,
            ..Default::default()
        };
        self.db.initial_accounts_state.insert(owner, info.clone());
        self.db.current_accounts_state.insert(owner, info);
        Ok(())
    }

    fn seed_slot(&mut self, slot: Slot) -> Result<()> {
        for cache in [
            &mut self.db.initial_accounts_state,
            &mut self.db.current_accounts_state,
        ] {
            let account = cache.entry(address(slot.address)).or_default();
            account
                .storage
                .insert(H256(slot.key.to_be_bytes()), word(slot.value));
            account.has_storage = true;
            account.exists = true;
        }
        Ok(())
    }

    fn has_seen_account(&self, owner: alloy::Address) -> bool {
        self.db.current_accounts_state.contains_key(&address(owner))
    }

    fn slot_value(&mut self, slot: Slot) -> Result<alloy::U256> {
        let value = self
            .db
            .current_accounts_state
            .get(&address(slot.address))
            .and_then(|account| account.storage.get(&H256(slot.key.to_be_bytes())))
            .copied()
            .unwrap_or_default();
        Ok(alloy::U256::from_be_bytes(value.to_big_endian()))
    }

    fn start_block(&mut self, index: usize, _block: &Block) -> Result<()> {
        self.block_index = index;
        let header = &self.blocks[index].header;
        LEVM::beacon_root_contract_call(header, &mut self.db, VMType::L1, &NativeCrypto)?;
        LEVM::process_block_hash_history(header, &mut self.db, VMType::L1, &NativeCrypto)?;
        Ok(())
    }

    fn transact(&mut self, block: usize, tx: usize) -> Result<(bool, u64)> {
        let block = &self.blocks[block];
        let (sender, tx) = &block.transactions[tx];
        let report = LEVM::execute_tx(
            tx,
            *sender,
            &block.header,
            &mut self.db,
            VMType::L1,
            &NativeCrypto,
            None,
        )?;
        Ok((report.is_success(), report.gas_used))
    }

    fn finish_block(&mut self, block: &Block) -> Result<()> {
        let prepared = &self.blocks[self.block_index];
        LEVM::process_withdrawals(&mut self.db, &prepared.withdrawals)?;
        for target in [replay::WITHDRAWAL_QUEUE, replay::CONSOLIDATION_QUEUE] {
            let report = generic_system_contract_levm(
                &prepared.header,
                bytes::Bytes::new(),
                &mut self.db,
                address(target),
                SYSTEM_ADDRESS,
                VMType::L1,
                &NativeCrypto,
            )?;
            if !report.is_success() {
                return Err(
                    format!("system call {target} failed in block {}", block.number).into(),
                );
            }
        }
        Ok(())
    }
}

fn prepare(bundle: &Bundle) -> Result<impl FnMut(bool) -> Engine + use<>> {
    let blocks: Rc<[PreparedBlock]> = bundle
        .blocks
        .iter()
        .map(prepare_block)
        .collect::<Result<_>>()?;
    let code_hashes: Rc<[H256]> = bundle
        .codes
        .iter()
        .map(|code| hash(alloy::keccak256(code)))
        .collect();
    let mut hashes: HashMap<_, _> = bundle
        .ancestor_hashes
        .iter()
        .map(|(&number, &value)| (number, hash(value)))
        .collect();
    for block in &bundle.blocks {
        hashes.insert(block.number - 1, hash(block.parent_hash));
        hashes.insert(block.number, hash(block.hash));
    }
    let hashes = Arc::new(hashes);
    let make_store = || {
        let mut codes: HashMap<_, _> = code_hashes
            .iter()
            .zip(&bundle.codes)
            .map(|(&hash, code)| {
                (
                    hash,
                    StoredCode {
                        raw: code.0.clone(),
                        analyzed: OnceLock::new(),
                    },
                )
            })
            .collect();
        codes
            .entry(*EMPTY_KECCAK_HASH)
            .or_insert_with(|| StoredCode {
                raw: bytes::Bytes::new(),
                analyzed: OnceLock::new(),
            });
        Arc::new(Store {
            hashes: Arc::clone(&hashes),
            codes,
        })
    };
    // LEVM analyzes bytecode when constructed. Delay construction until the
    // first code lookup and keep discovery's analysis separate from timing.
    let discovery_store = make_store();
    let timed_store = make_store();
    Ok(move |discovery| Engine {
        db: GeneralizedDatabase::new(if discovery {
            discovery_store.clone()
        } else {
            timed_store.clone()
        }),
        codes: Rc::clone(&code_hashes),
        blocks: Rc::clone(&blocks),
        block_index: 0,
    })
}

fn main() -> Result<()> {
    replay::run("ethrex", prepare)
}
