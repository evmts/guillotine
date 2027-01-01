//! Every version of every account and slot in the window, readable at any step.
use crate::format::{Addr, Bundle, Info, Ledger, Result, Word, Writes};
use bytes::Bytes;
use ethrex_common::{
    Address, H256, U256,
    constants::{EMPTY_KECCAK_HASH, EMPTY_TRIE_HASH},
    types::{AccountState, ChainConfig, Code, CodeMetadata},
};
use ethrex_crypto::NativeCrypto;
use ethrex_levm::{db::Database, errors::DatabaseError};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
};

pub fn uint(word: Word) -> U256 {
    U256::from_big_endian(&word.0)
}
pub fn word(value: U256) -> Word {
    crate::format::Fixed(value.to_big_endian())
}
pub fn empty() -> Info {
    (Word::default(), 0, crate::format::Fixed(EMPTY_KECCAK_HASH.0))
}

/// Values in write order. Version 0 is the state before the window; step `n` writes version `n + 1`.
type Versions<T> = Vec<(u32, T)>;

fn latest<T: Copy>(versions: &Versions<T>, step: usize) -> Option<T> {
    let end = versions.partition_point(|(version, _)| *version as usize <= step);
    end.checked_sub(1).map(|index| versions[index].1)
}

#[derive(Default)]
pub struct World {
    accounts: HashMap<Addr, Versions<Info>>,
    slots: HashMap<(Addr, Word), Versions<Word>>,
    /// Accounts whose storage was not empty before the window.
    stored: HashSet<Addr>,
    codes: HashMap<Word, Code>,
    hashes: HashMap<u64, H256>,
}

impl World {
    /// The state before the window, from the entries that belong to it (see `exec::resolve`).
    pub fn new(bundle: &Bundle) -> Result<Self> {
        let mut world = Self::default();
        world.add_code(&[]);
        let hashes: Vec<Word> = bundle.codes.iter().map(|code| world.add_code(&code.0)).collect();
        for account in &bundle.accounts {
            let info = (account.balance, account.nonce, hashes[account.code_id]);
            if account.exact_pre_start || (account.first_block, account.first_tx) == (0, 0) {
                world.seed_account(account.address, info);
            }
            for &(key, value, block, tx) in &account.storage {
                if (block, tx) == (0, 0) {
                    world.seed_slot(account.address, key, value);
                }
            }
        }
        for (number, hash) in &bundle.ancestor_hashes {
            world.hashes.insert(number.parse()?, H256(hash.0));
        }
        for block in &bundle.blocks {
            world.hashes.insert(block.number - 1, H256(block.parent_hash.0));
            world.hashes.insert(block.number, H256(block.hash.0));
        }
        Ok(world)
    }

    /// The state before the window plus everything `ledger` claims was written.
    pub fn with_ledger(bundle: &Bundle, ledger: &Ledger) -> Result<Self> {
        let mut world = Self::new(bundle)?;
        for code in &ledger.codes {
            world.add_code(&code.0);
        }
        for (step, entry) in ledger.steps.iter().enumerate() {
            world.apply(step, &entry.writes);
        }
        Ok(world)
    }

    pub fn seed_account(&mut self, address: Addr, info: Info) {
        if info != empty() {
            self.accounts.insert(address, vec![(0, info)]);
        }
    }
    pub fn seed_slot(&mut self, address: Addr, key: Word, value: Word) {
        if !value.is_zero() {
            self.slots.insert((address, key), vec![(0, value)]);
            self.stored.insert(address);
        }
    }
    pub fn add_code(&mut self, code: &[u8]) -> Word {
        let code = Code::from_bytecode(Bytes::copy_from_slice(code), &NativeCrypto);
        let hash = crate::format::Fixed(code.hash.0);
        self.codes.entry(hash).or_insert(code);
        hash
    }
    pub fn code_hash(code: &[u8]) -> Word {
        let code = Code::from_bytecode(Bytes::copy_from_slice(code), &NativeCrypto);
        crate::format::Fixed(code.hash.0)
    }

    /// Steps must be applied in order.
    pub fn apply(&mut self, step: usize, writes: &Writes) {
        let version = step as u32 + 1;
        for (address, info) in &writes.accounts {
            self.accounts.entry(*address).or_default().push((version, *info));
        }
        for (slot, value) in &writes.slots {
            self.slots.entry(*slot).or_default().push((version, *value));
        }
    }

    /// The account as step `step` finds it.
    pub fn account(&self, address: Addr, step: usize) -> Info {
        self.accounts
            .get(&address)
            .and_then(|versions| latest(versions, step))
            .unwrap_or_else(empty)
    }
    pub fn slot(&self, address: Addr, key: Word, step: usize) -> Word {
        self.slots
            .get(&(address, key))
            .and_then(|versions| latest(versions, step))
            .unwrap_or_default()
    }
    pub fn had_storage(&self, address: Addr) -> bool {
        self.stored.contains(&address)
    }
    /// Values stored in the index, for size reporting.
    pub fn versions(&self) -> usize {
        self.accounts.values().map(Vec::len).sum::<usize>()
            + self.slots.values().map(Vec::len).sum::<usize>()
    }
}

/// The world as one step finds it. LEVM reads through this.
pub struct View {
    pub world: Arc<World>,
    pub step: usize,
}

impl Database for View {
    fn get_account_state(&self, address: Address) -> std::result::Result<AccountState, DatabaseError> {
        let address = crate::format::Fixed(address.0);
        let (balance, nonce, code) = self.world.account(address, self.step);
        // LEVM only asks whether the root is the empty one, to refuse a CREATE over old storage.
        let stored = self.world.had_storage(address);
        Ok(AccountState {
            nonce,
            balance: uint(balance),
            storage_root: if stored { H256::repeat_byte(1) } else { *EMPTY_TRIE_HASH },
            code_hash: H256(code.0),
        })
    }
    fn get_storage_value(&self, address: Address, key: H256) -> std::result::Result<U256, DatabaseError> {
        let (address, key) = (crate::format::Fixed(address.0), crate::format::Fixed(key.0));
        Ok(uint(self.world.slot(address, key, self.step)))
    }
    fn get_block_hash(&self, number: u64) -> std::result::Result<H256, DatabaseError> {
        let hash = self.world.hashes.get(&number).copied();
        hash.ok_or_else(|| DatabaseError::Custom(format!("missing block hash {number}")))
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
    fn get_account_code(&self, hash: H256) -> std::result::Result<Code, DatabaseError> {
        let code = self.world.codes.get(&crate::format::Fixed(hash.0)).cloned();
        code.ok_or_else(|| DatabaseError::Custom(format!("missing bytecode {hash:?}")))
    }
    fn get_code_metadata(&self, hash: H256) -> std::result::Result<CodeMetadata, DatabaseError> {
        Ok(CodeMetadata { length: self.get_account_code(hash)?.len() as u64 })
    }
}
