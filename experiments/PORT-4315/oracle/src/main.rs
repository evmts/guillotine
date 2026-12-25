//! Writes a ledger with revm, an implementation independent of LEVM. It shares only the file format
//! with the ethrex tool. Expects a bundle whose entries are all state before the window.
#[path = "../../src/format.rs"]
#[allow(dead_code)]
mod format;

use format::{Blob, Bundle, Fixed, Info, Kind, LEDGER_SCHEMA, Ledger, Result, Step, Word, Writes, schedule};
use revm::{
    Database, DatabaseCommit, ExecuteCommitEvm, MainBuilder, MainContext, SystemCallCommitEvm,
    context::{BlockEnv, CfgEnv, Context, ContextTr, TxEnv},
    context_interface::{
        block::BlobExcessGasAndPrice,
        either::Either,
        result::ExecutionResult,
        transaction::{AccessList, AccessListItem, Authorization, SignedAuthorization},
    },
    database_interface::DBErrorMarker,
    primitives::{Address, AddressMap, B256, Bytes, KECCAK_EMPTY, TxKind, U256, address, hardfork::SpecId},
    state::{Account, AccountInfo, Bytecode},
};
use std::{collections::HashMap, path::Path};

const BEACON_ROOTS: Address = address!("000f3df6d732807ef1319fb7b8bb8522d0beac02");
const HISTORY: Address = address!("0000f90827f1c53a10cb7a02335b175320002935");
const WITHDRAWAL_QUEUE: Address = address!("00000961ef480eb55e80d19ad83579a64c007002");
const CONSOLIDATION_QUEUE: Address = address!("0000bbddc7ce488642fb579f8b00f3a590007251");
const BPO2_BLOB_FRACTION: u64 = 11_684_671;

fn uint(word: Word) -> U256 {
    U256::from_be_bytes(word.0)
}
fn word(value: U256) -> Word {
    Fixed(value.to_be_bytes())
}
const EMPTY: Info = (Fixed([0; 32]), 0, Fixed(KECCAK_EMPTY.0));

#[derive(Debug)]
struct Missing(String);
impl std::fmt::Display for Missing {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(out, "missing {}", self.0)
    }
}
impl std::error::Error for Missing {}
impl DBErrorMarker for Missing {}

/// Plain maps that note every change committed to them.
#[derive(Default)]
struct Store {
    accounts: HashMap<Address, Info>,
    slots: HashMap<(Address, U256), U256>,
    codes: HashMap<B256, Bytecode>,
    hashes: HashMap<u64, B256>,
    writes: Writes,
    deployed: Vec<Blob>,
}

impl Store {
    fn set_account(&mut self, address: Address, info: Info) {
        if self.accounts.insert(address, info).unwrap_or(EMPTY) != info {
            self.writes.accounts.insert(Fixed(address.0.0), info);
        }
    }
    fn set_slot(&mut self, address: Address, key: U256, value: U256) {
        if self.slots.insert((address, key), value).unwrap_or_default() != value {
            self.writes.slots.insert((Fixed(address.0.0), word(key)), word(value));
        }
    }
    fn add_code(&mut self, code: Bytecode) -> (B256, bool) {
        let hash = code.hash_slow();
        (hash, self.codes.insert(hash, code).is_none())
    }
}

impl Database for Store {
    type Error = Missing;
    fn basic(&mut self, address: Address) -> std::result::Result<Option<AccountInfo>, Missing> {
        let info = self.accounts.get(&address).filter(|info| **info != EMPTY);
        Ok(info.map(|(balance, nonce, code)| AccountInfo {
            balance: uint(*balance),
            nonce: *nonce,
            code_hash: B256::from(code.0),
            code: None,
            account_id: None,
        }))
    }
    fn code_by_hash(&mut self, hash: B256) -> std::result::Result<Bytecode, Missing> {
        self.codes.get(&hash).cloned().ok_or_else(|| Missing(format!("code {hash}")))
    }
    fn storage(&mut self, address: Address, key: U256) -> std::result::Result<U256, Missing> {
        Ok(self.slots.get(&(address, key)).copied().unwrap_or_default())
    }
    fn block_hash(&mut self, number: u64) -> std::result::Result<B256, Missing> {
        self.hashes.get(&number).copied().ok_or_else(|| Missing(format!("block hash {number}")))
    }
}

impl DatabaseCommit for Store {
    fn commit(&mut self, changes: AddressMap<Account>) {
        for (address, account) in changes {
            if !account.is_touched() {
                continue;
            }
            if account.is_selfdestructed() {
                // Osaka destroys only accounts created in the same transaction: no storage to clear.
                self.set_account(address, EMPTY);
                continue;
            }
            if let Some(code) = &account.info.code
                && !code.is_empty()
                && self.add_code(code.clone()).1
            {
                self.deployed.push(Blob(code.original_byte_slice().to_vec()));
            }
            let info = &account.info;
            self.set_account(address, (word(info.balance), info.nonce, Fixed(info.code_hash.0)));
            for (key, slot) in &account.storage {
                self.set_slot(address, *key, slot.present_value);
            }
        }
    }
}

fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [input, output] = args.as_slice() else {
        return Err("usage: revm-ledger <bundle> <ledger>".into());
    };
    let bundle: Bundle = format::read(Path::new(input))?;
    bundle.check()?;
    let mut store = Store::default();
    let mut codes = Vec::new();
    for code in &bundle.codes {
        let bytes = Bytes::copy_from_slice(&code.0);
        codes.push(Fixed(store.add_code(Bytecode::new_raw(bytes)).0.0));
    }
    for account in &bundle.accounts {
        let start = |place: (usize, usize)| place == (0, 0);
        if !(account.exact_pre_start || start((account.first_block, account.first_tx)))
            || !account.storage.iter().all(|slot| start((slot.2, slot.3)))
        {
            return Err("the bundle holds mid-window values; run `ethrex-ledger resolve` on it first".into());
        }
        let owner = Address::from(account.address.0);
        store.accounts.insert(owner, (account.balance, account.nonce, codes[account.code_id]));
        for (key, value, _, _) in &account.storage {
            store.slots.insert((owner, uint(*key)), uint(*value));
        }
    }
    for (number, hash) in &bundle.ancestor_hashes {
        store.hashes.insert(number.parse()?, B256::from(hash.0));
    }
    for block in &bundle.blocks {
        store.hashes.insert(block.number, B256::from(block.hash.0));
    }

    let mut cfg = CfgEnv::new();
    cfg.set_spec_and_mainnet_gas_params(SpecId::OSAKA);
    cfg.chain_id = bundle.chain_id;
    let mut evm = Context::mainnet().with_db(store).with_cfg(cfg).build_mainnet();
    let mut ledger = Ledger { schema: LEDGER_SCHEMA.into(), engine: "revm".into(), codes: vec![], steps: vec![] };
    let mut exact = 0;
    for (index, kind) in schedule(&bundle) {
        let block = &bundle.blocks[index];
        let system = |result: ExecutionResult| match result {
            ExecutionResult::Success { .. } => Ok(()),
            _ => Err(format!("system call failed in block {}", block.number)),
        };
        let (mut status, mut gas) = (true, 0);
        match kind {
            Kind::Begin => {
                evm.ctx.block = BlockEnv {
                    number: U256::from(block.number),
                    beneficiary: Address::from(block.coinbase.0),
                    timestamp: U256::from(block.timestamp),
                    gas_limit: block.gas_limit,
                    basefee: uint(block.base_fee).try_into()?,
                    difficulty: U256::ZERO,
                    prevrandao: Some(B256::from(block.prev_randao.0)),
                    blob_excess_gas_and_price: Some(BlobExcessGasAndPrice::new(block.excess_blob_gas, BPO2_BLOB_FRACTION)),
                    ..BlockEnv::default()
                };
                system(evm.system_call_commit(BEACON_ROOTS, Bytes::copy_from_slice(&block.parent_beacon_block_root.0))?)?;
                system(evm.system_call_commit(HISTORY, Bytes::copy_from_slice(&block.parent_hash.0))?)?;
            }
            Kind::Tx(position) => {
                let tx = &block.transactions[position];
                let dynamic = tx.r#type >= 2;
                let price = if dynamic { tx.max_fee_per_gas } else { tx.gas_price };
                let access = tx.access_list.iter().map(|entry| AccessListItem {
                    address: Address::from(entry.address.0),
                    storage_keys: entry.storage_keys.iter().map(|key| B256::from(key.0)).collect(),
                });
                let authorizations = tx.authorization_list.iter().map(|auth| {
                    let inner = Authorization {
                        chain_id: uint(auth.chain_id),
                        address: Address::from(auth.address.0),
                        nonce: auth.nonce,
                    };
                    Either::Left(SignedAuthorization::new_unchecked(inner, auth.y_parity, uint(auth.r), uint(auth.s)))
                });
                let result = evm.transact_commit(TxEnv {
                    tx_type: tx.r#type,
                    caller: Address::from(tx.from.0),
                    gas_limit: tx.gas,
                    gas_price: uint(price).try_into()?,
                    kind: tx.target()?.map_or(TxKind::Create, |to| TxKind::Call(Address::from(to.0))),
                    value: uint(tx.value),
                    data: Bytes::copy_from_slice(&tx.input.0),
                    nonce: tx.nonce,
                    chain_id: Some(bundle.chain_id),
                    access_list: AccessList(access.collect()),
                    gas_priority_fee: if dynamic { Some(uint(tx.max_priority_fee_per_gas).try_into()?) } else { None },
                    blob_hashes: tx.blob_versioned_hashes.iter().map(|hash| B256::from(hash.0)).collect(),
                    max_fee_per_blob_gas: uint(tx.max_fee_per_blob_gas).try_into()?,
                    authorization_list: authorizations.collect(),
                });
                let result = result.map_err(|err| format!("block {} tx {position}: {err}", block.number))?;
                (status, gas) = (result.is_success(), result.tx_gas_used());
                exact += usize::from((status, gas) == (tx.expected_status, tx.expected_gas_used));
            }
            Kind::End => {
                for item in &block.withdrawals {
                    let owner = Address::from(item.address.0);
                    let store = evm.ctx.db_mut();
                    let (balance, nonce, code) = store.accounts.get(&owner).copied().unwrap_or(EMPTY);
                    let amount = U256::from(item.amount_gwei) * U256::from(1_000_000_000u64);
                    store.set_account(owner, (word(uint(balance) + amount), nonce, code));
                }
                system(evm.system_call_commit(WITHDRAWAL_QUEUE, Bytes::new())?)?;
                system(evm.system_call_commit(CONSOLIDATION_QUEUE, Bytes::new())?)?;
            }
        }
        let writes = std::mem::take(&mut evm.ctx.db_mut().writes);
        ledger.steps.push(Step { block: index, kind, status, gas, writes });
    }
    ledger.codes = std::mem::take(&mut evm.ctx.db_mut().deployed);
    println!("revm: {exact} of {} receipts exact", bundle.total_transactions);
    format::write(Path::new(output), &ledger)
}
