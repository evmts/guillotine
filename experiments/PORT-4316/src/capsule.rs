//! Capsule model and file format.
//!
//! A capsule is one state transition (transaction, system call or withdrawal batch) with every
//! value it read, every value it wrote and its receipt. It needs nothing else to be executed, so
//! capsules can run in any order, on any thread, one at a time.
//!
//! ```text
//! magic | block table | code blobs | capsule records | index | index_len u64 | keccak(index)
//! ```
//!
//! The index holds each record's offset, length, checksum and opcode footprint. A reader that wants
//! one capsule reads the index, that record and the codes it names.

use crate::{
    Result,
    bundle::{Access, Auth, Tx, Withdrawal},
};
use alloy_primitives::{Address, B256, Bytes, Log, U256, keccak256};
use std::{collections::BTreeSet, fs::File, os::unix::fs::FileExt, path::Path};

const MAGIC: &[u8; 8] = b"TXCAPS01";

/// Account as seen by the state trie. `code` identifies the bytecode by hash.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Acct {
    pub balance: U256,
    pub nonce: u64,
    pub code: B256,
}

/// Values a transition loaded from the state before it, each list sorted by key.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Reads {
    pub accounts: Vec<(Address, Option<Acct>)>,
    pub slots: Vec<((Address, U256), U256)>,
    pub hashes: Vec<(u64, B256)>,
}

impl Reads {
    pub fn sort(&mut self) {
        self.accounts.sort_unstable_by_key(|r| r.0);
        self.slots.sort_unstable_by_key(|r| r.0);
        self.hashes.sort_unstable_by_key(|r| r.0);
    }
    pub fn account(&self, address: &Address) -> Option<Option<Acct>> {
        let i = self.accounts.binary_search_by(|r| r.0.cmp(address)).ok()?;
        Some(self.accounts[i].1)
    }
    pub fn slot(&self, address: &Address, key: &U256) -> Option<U256> {
        let i = self
            .slots
            .binary_search_by(|r| r.0.0.cmp(address).then(r.0.1.cmp(key)))
            .ok()?;
        Some(self.slots[i].1)
    }
    pub fn hash(&self, number: u64) -> Option<B256> {
        self.hashes.iter().find(|r| r.0 == number).map(|r| r.1)
    }
}

/// One canonical state change. A list of them is sorted and holds only real differences, so two
/// engines agree exactly when the lists are equal.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Write {
    Account(Address, Option<Acct>),
    /// Existing storage deleted. Applied before the slots of the same account.
    Wipe(Address),
    Slot(Address, U256, U256),
}

#[derive(Clone, Debug, PartialEq)]
pub enum Action {
    System { target: Address, data: Bytes },
    Tx(Box<Tx>),
    Withdrawals(Vec<Withdrawal>),
}

/// What an execution produced.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Outcome {
    pub status: bool,
    pub gas: u64,
    pub logs: B256,
    pub writes: Vec<Write>,
}

/// Opcodes executed (bit per opcode value) and precompiles called (bit per address up to 0x1ff,
/// folded to 64 bits by `address % 64`, so a set bit may over-select but never under-selects).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Footprint {
    pub opcodes: U256,
    pub precompiles: u64,
}

impl Footprint {
    pub fn precompile_bit(address: &Address) -> Option<u64> {
        let (high, low) = address.split_at(18);
        let n = u16::from_be_bytes([low[0], low[1]]);
        (high.iter().all(|b| *b == 0) && n != 0 && n < 0x200).then(|| 1 << (n % 64))
    }
    pub fn intersects(&self, other: &Self) -> bool {
        !(self.opcodes & other.opcodes).is_zero() || self.precompiles & other.precompiles != 0
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Capsule {
    pub action: Action,
    pub reads: Reads,
    pub outcome: Outcome,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct BlockHead {
    pub number: u64,
    pub hash: B256,
    pub parent_hash: B256,
    pub coinbase: Address,
    pub timestamp: u64,
    pub gas_limit: u64,
    pub base_fee: U256,
    pub randao: B256,
    pub excess_blob_gas: u64,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Entry {
    pub block: u32,
    /// Transaction index within the block, or `u32::MAX` for protocol steps.
    pub tx: u32,
    offset: u64,
    len: u32,
    check: [u8; 8],
    pub footprint: Footprint,
}

pub fn logs_digest(logs: &[Log]) -> B256 {
    if logs.is_empty() {
        return B256::ZERO;
    }
    let mut out = Out::default();
    for log in logs {
        out.raw(log.address.as_slice());
        out.int(log.data.topics().len() as u64);
        for topic in log.data.topics() {
            out.raw(topic.as_slice());
        }
        out.bytes(&log.data.data);
    }
    keccak256(&out.0)
}

#[derive(Default)]
struct Out(Vec<u8>);

impl Out {
    fn raw(&mut self, bytes: &[u8]) {
        self.0.extend_from_slice(bytes);
    }
    /// LEB128.
    fn int(&mut self, mut n: u64) {
        while n >= 0x80 {
            self.0.push(n as u8 | 0x80);
            n >>= 7;
        }
        self.0.push(n as u8);
    }
    fn word(&mut self, n: &U256) {
        let bytes = n.to_be_bytes_trimmed_vec();
        self.0.push(bytes.len() as u8);
        self.raw(&bytes);
    }
    fn bytes(&mut self, bytes: &[u8]) {
        self.int(bytes.len() as u64);
        self.raw(bytes);
    }
    fn account(&mut self, account: &Option<Acct>, codes: &Codes) -> Result<()> {
        let Some(a) = account else {
            self.0.push(0);
            return Ok(());
        };
        self.0.push(1);
        self.word(&a.balance);
        self.int(a.nonce);
        self.int(
            codes
                .id(&a.code)
                .ok_or("account names a code outside the code table")? as u64,
        );
        Ok(())
    }
}

struct In<'a>(&'a [u8]);

impl<'a> In<'a> {
    fn raw(&mut self, n: usize) -> Result<&'a [u8]> {
        if n > self.0.len() {
            return Err("truncated capsule data".into());
        }
        let (head, tail) = self.0.split_at(n);
        self.0 = tail;
        Ok(head)
    }
    fn byte(&mut self) -> Result<u8> {
        Ok(self.raw(1)?[0])
    }
    fn flag(&mut self) -> Result<bool> {
        match self.byte()? {
            0 => Ok(false),
            1 => Ok(true),
            n => Err(format!("invalid flag {n}").into()),
        }
    }
    fn int(&mut self) -> Result<u64> {
        let mut n = 0u64;
        for shift in (0..64).step_by(7) {
            let b = self.byte()?;
            if shift == 63 && b > 1 {
                break;
            }
            n |= u64::from(b & 0x7f) << shift;
            if b < 0x80 {
                return Ok(n);
            }
        }
        Err("integer overflow in capsule data".into())
    }
    /// Element count. Each element takes at least one byte, which bounds the allocation.
    fn count(&mut self) -> Result<usize> {
        let n = self.int()? as usize;
        if n > self.0.len() {
            return Err("count exceeds capsule data".into());
        }
        Ok(n)
    }
    fn word(&mut self) -> Result<U256> {
        let n = self.byte()? as usize;
        if n > 32 {
            return Err("word longer than 32 bytes".into());
        }
        Ok(U256::from_be_slice(self.raw(n)?))
    }
    fn b256(&mut self) -> Result<B256> {
        Ok(B256::from_slice(self.raw(32)?))
    }
    fn address(&mut self) -> Result<Address> {
        Ok(Address::from_slice(self.raw(20)?))
    }
    fn bytes(&mut self) -> Result<Bytes> {
        let n = self.count()?;
        Ok(Bytes::copy_from_slice(self.raw(n)?))
    }
    fn account(&mut self, hashes: &[B256]) -> Result<Option<Acct>> {
        if !self.flag()? {
            return Ok(None);
        }
        let (balance, nonce, id) = (self.word()?, self.int()?, self.int()? as usize);
        let code = *hashes.get(id).ok_or("capsule names an unknown code")?;
        Ok(Some(Acct {
            balance,
            nonce,
            code,
        }))
    }
    fn list<T>(&mut self, mut item: impl FnMut(&mut Self) -> Result<T>) -> Result<Vec<T>> {
        let n = self.count()?;
        (0..n).map(|_| item(self)).collect()
    }
}

/// Append-only code table. Index 0 is the empty code.
pub struct Codes {
    pub list: Vec<(B256, Bytes)>,
    ids: std::collections::HashMap<B256, usize>,
}

impl Default for Codes {
    fn default() -> Self {
        let mut codes = Self {
            list: Vec::new(),
            ids: Default::default(),
        };
        codes.add(Bytes::new());
        codes
    }
}

impl Codes {
    pub fn add(&mut self, code: Bytes) -> B256 {
        let hash = keccak256(&code);
        if let std::collections::hash_map::Entry::Vacant(slot) = self.ids.entry(hash) {
            slot.insert(self.list.len());
            self.list.push((hash, code));
        }
        hash
    }
    pub fn id(&self, hash: &B256) -> Option<usize> {
        self.ids.get(hash).copied()
    }
}

impl Capsule {
    fn encode(&self, codes: &Codes) -> Result<Vec<u8>> {
        let mut o = Out::default();
        match &self.action {
            Action::System { target, data } => {
                o.0.push(0);
                o.raw(target.as_slice());
                o.bytes(data);
            }
            Action::Tx(tx) => {
                o.0.push(1);
                encode_tx(&mut o, tx);
            }
            Action::Withdrawals(list) => {
                o.0.push(2);
                o.int(list.len() as u64);
                for w in list {
                    o.raw(w.address.as_slice());
                    o.int(w.amount_gwei);
                }
            }
        }
        o.int(self.reads.accounts.len() as u64);
        for (address, account) in &self.reads.accounts {
            o.raw(address.as_slice());
            o.account(account, codes)?;
        }
        o.int(self.reads.slots.len() as u64);
        for ((address, key), value) in &self.reads.slots {
            o.raw(address.as_slice());
            o.word(key);
            o.word(value);
        }
        o.int(self.reads.hashes.len() as u64);
        for (number, hash) in &self.reads.hashes {
            o.int(*number);
            o.raw(hash.as_slice());
        }
        o.0.push(self.outcome.status as u8);
        o.int(self.outcome.gas);
        o.raw(self.outcome.logs.as_slice());
        o.int(self.outcome.writes.len() as u64);
        for write in &self.outcome.writes {
            match write {
                Write::Account(address, account) => {
                    o.0.push(0);
                    o.raw(address.as_slice());
                    o.account(account, codes)?;
                }
                Write::Wipe(address) => {
                    o.0.push(1);
                    o.raw(address.as_slice());
                }
                Write::Slot(address, key, value) => {
                    o.0.push(2);
                    o.raw(address.as_slice());
                    o.word(key);
                    o.word(value);
                }
            }
        }
        Ok(o.0)
    }

    fn decode(data: &[u8], hashes: &[B256]) -> Result<Self> {
        let mut i = In(data);
        let action = match i.byte()? {
            0 => Action::System {
                target: i.address()?,
                data: i.bytes()?,
            },
            1 => Action::Tx(Box::new(decode_tx(&mut i)?)),
            2 => Action::Withdrawals(i.list(|i| {
                Ok(Withdrawal {
                    address: i.address()?,
                    amount_gwei: i.int()?,
                })
            })?),
            n => return Err(format!("unknown capsule action {n}").into()),
        };
        let reads = Reads {
            accounts: i.list(|i| Ok((i.address()?, i.account(hashes)?)))?,
            slots: i.list(|i| Ok(((i.address()?, i.word()?), i.word()?)))?,
            hashes: i.list(|i| Ok((i.int()?, i.b256()?)))?,
        };
        let outcome = Outcome {
            status: i.flag()?,
            gas: i.int()?,
            logs: i.b256()?,
            writes: i.list(|i| {
                Ok(match i.byte()? {
                    0 => Write::Account(i.address()?, i.account(hashes)?),
                    1 => Write::Wipe(i.address()?),
                    2 => Write::Slot(i.address()?, i.word()?, i.word()?),
                    n => return Err(format!("unknown write kind {n}").into()),
                })
            })?,
        };
        if !i.0.is_empty() {
            return Err("trailing bytes in capsule".into());
        }
        Ok(Self {
            action,
            reads,
            outcome,
        })
    }

    fn code_hashes(&self) -> impl Iterator<Item = B256> + '_ {
        let read = self.reads.accounts.iter().filter_map(|r| r.1);
        let written = self.outcome.writes.iter().filter_map(|w| match w {
            Write::Account(_, account) => *account,
            _ => None,
        });
        read.chain(written).map(|a| a.code)
    }
}

fn encode_tx(o: &mut Out, tx: &Tx) {
    o.0.push(tx.r#type);
    o.raw(tx.from.as_slice());
    o.0.push(tx.to.is_some() as u8);
    if let Some(to) = tx.to {
        o.raw(to.as_slice());
    }
    o.int(tx.nonce);
    o.int(tx.gas);
    for n in [
        &tx.gas_price,
        &tx.max_fee_per_gas,
        &tx.max_priority_fee_per_gas,
        &tx.max_fee_per_blob_gas,
        &tx.value,
    ] {
        o.word(n);
    }
    o.bytes(&tx.input);
    o.int(tx.access_list.len() as u64);
    for entry in &tx.access_list {
        o.raw(entry.address.as_slice());
        o.int(entry.storage_keys.len() as u64);
        for key in &entry.storage_keys {
            o.raw(key.as_slice());
        }
    }
    o.int(tx.blob_versioned_hashes.len() as u64);
    for hash in &tx.blob_versioned_hashes {
        o.raw(hash.as_slice());
    }
    o.int(tx.authorization_list.len() as u64);
    for auth in &tx.authorization_list {
        o.word(&auth.chain_id);
        o.raw(auth.address.as_slice());
        o.int(auth.nonce);
        o.0.push(auth.y_parity);
        o.word(&auth.r);
        o.word(&auth.s);
    }
}

/// The expected receipt lives in the capsule's [`Outcome`], so the transaction's copy stays zero.
fn decode_tx(i: &mut In<'_>) -> Result<Tx> {
    Ok(Tx {
        r#type: i.byte()?,
        from: i.address()?,
        to: if i.flag()? { Some(i.address()?) } else { None },
        nonce: i.int()?,
        gas: i.int()?,
        gas_price: i.word()?,
        max_fee_per_gas: i.word()?,
        max_priority_fee_per_gas: i.word()?,
        max_fee_per_blob_gas: i.word()?,
        value: i.word()?,
        input: i.bytes()?,
        access_list: i.list(|i| {
            Ok(Access {
                address: i.address()?,
                storage_keys: i.list(In::b256)?,
            })
        })?,
        blob_versioned_hashes: i.list(In::b256)?,
        authorization_list: i.list(|i| {
            Ok(Auth {
                chain_id: i.word()?,
                address: i.address()?,
                nonce: i.int()?,
                y_parity: i.byte()?,
                r: i.word()?,
                s: i.word()?,
            })
        })?,
        expected_gas_used: 0,
        expected_status: false,
    })
}

/// Builds a capsule file in memory.
pub struct Writer {
    data: Vec<u8>,
    pub codes: Codes,
    code_at: Vec<(u64, u32)>,
    blocks: Vec<BlockHead>,
    entries: Vec<Entry>,
}

impl Default for Writer {
    fn default() -> Self {
        Self {
            data: MAGIC.to_vec(),
            codes: Codes::default(),
            code_at: Vec::new(),
            blocks: Vec::new(),
            entries: Vec::new(),
        }
    }
}

impl Writer {
    pub fn block(&mut self, head: BlockHead) {
        self.blocks.push(head);
    }

    /// Appends a capsule to the current block.
    pub fn push(&mut self, tx: Option<u32>, capsule: &Capsule, footprint: Footprint) -> Result<()> {
        let record = capsule.encode(&self.codes)?;
        self.entries.push(Entry {
            block: self
                .blocks
                .len()
                .checked_sub(1)
                .ok_or("capsule before any block")? as u32,
            tx: tx.unwrap_or(u32::MAX),
            offset: self.data.len() as u64,
            len: record.len().try_into()?,
            check: check(&record),
            footprint,
        });
        self.data.extend_from_slice(&record);
        Ok(())
    }

    pub fn finish(mut self) -> Vec<u8> {
        for (_, code) in &self.codes.list {
            self.code_at
                .push((self.data.len() as u64, code.len() as u32));
            self.data.extend_from_slice(code);
        }
        let mut o = Out::default();
        o.int(self.blocks.len() as u64);
        for b in &self.blocks {
            o.int(b.number);
            o.raw(b.hash.as_slice());
            o.raw(b.parent_hash.as_slice());
            o.raw(b.coinbase.as_slice());
            o.int(b.timestamp);
            o.int(b.gas_limit);
            o.word(&b.base_fee);
            o.raw(b.randao.as_slice());
            o.int(b.excess_blob_gas);
        }
        o.int(self.code_at.len() as u64);
        for ((hash, _), (offset, len)) in self.codes.list.iter().zip(&self.code_at) {
            o.raw(hash.as_slice());
            o.int(*offset);
            o.int(u64::from(*len));
        }
        o.int(self.entries.len() as u64);
        for e in &self.entries {
            o.int(u64::from(e.block));
            o.int(u64::from(e.tx));
            o.int(e.offset);
            o.int(u64::from(e.len));
            o.raw(&e.check);
            o.word(&e.footprint.opcodes);
            o.int(e.footprint.precompiles);
        }
        self.data.extend_from_slice(&o.0);
        self.data
            .extend_from_slice(&(o.0.len() as u64).to_le_bytes());
        self.data.extend_from_slice(keccak256(&o.0).as_slice());
        self.data
    }
}

fn check(record: &[u8]) -> [u8; 8] {
    keccak256(record)[..8].try_into().expect("eight bytes")
}

/// Opened capsule file. Only the index is in memory; records and codes are read on demand.
pub struct Reader {
    file: File,
    pub root: B256,
    pub blocks: Vec<BlockHead>,
    pub code_hashes: Vec<B256>,
    code_at: Vec<(u64, u32)>,
    pub entries: Vec<Entry>,
    pub size: u64,
}

impl Reader {
    pub fn open(path: &Path) -> Result<Self> {
        let file = File::open(path)?;
        let size = file.metadata()?.len();
        if size < 48 {
            return Err("not a capsule file".into());
        }
        let mut magic = [0; 8];
        file.read_exact_at(&mut magic, 0)?;
        if &magic != MAGIC {
            return Err("not a capsule file".into());
        }
        let mut tail = [0; 40];
        file.read_exact_at(&mut tail, size - 40)?;
        let len = u64::from_le_bytes(tail[..8].try_into()?);
        if len > size - 48 {
            return Err("capsule index is out of bounds".into());
        }
        let root = B256::from_slice(&tail[8..]);
        let end = size - 40 - len;
        let index = read_at(&file, end, len as usize)?;
        if keccak256(&index) != root {
            return Err("capsule index checksum mismatch".into());
        }
        let mut i = In(&index);
        let blocks = i.list(|i| {
            Ok(BlockHead {
                number: i.int()?,
                hash: i.b256()?,
                parent_hash: i.b256()?,
                coinbase: i.address()?,
                timestamp: i.int()?,
                gas_limit: i.int()?,
                base_fee: i.word()?,
                randao: i.b256()?,
                excess_blob_gas: i.int()?,
            })
        })?;
        let mut code_hashes = Vec::new();
        let code_at = i.list(|i| {
            code_hashes.push(i.b256()?);
            Ok((i.int()?, u32::try_from(i.int()?)?))
        })?;
        let entries = i.list(|i| {
            Ok(Entry {
                block: i.int()?.try_into()?,
                tx: i.int()?.try_into()?,
                offset: i.int()?,
                len: i.int()?.try_into()?,
                check: i.raw(8)?.try_into()?,
                footprint: Footprint {
                    opcodes: i.word()?,
                    precompiles: i.int()?,
                },
            })
        })?;
        let inside = |offset: u64, len: u32| {
            offset
                .checked_add(u64::from(len))
                .is_some_and(|stop| stop <= end)
        };
        if !i.0.is_empty()
            || !code_at.iter().all(|c| inside(c.0, c.1))
            || !entries
                .iter()
                .all(|e| inside(e.offset, e.len) && (e.block as usize) < blocks.len())
        {
            return Err("capsule index is inconsistent".into());
        }
        Ok(Self {
            file,
            root,
            blocks,
            code_hashes,
            code_at,
            entries,
            size,
        })
    }

    pub fn capsule(&self, index: usize) -> Result<Capsule> {
        let e = &self.entries[index];
        let record = read_at(&self.file, e.offset, e.len as usize)?;
        if check(&record) != e.check {
            return Err(format!("{} is corrupt (checksum mismatch)", self.name(index)).into());
        }
        Capsule::decode(&record, &self.code_hashes)
    }

    pub fn code(&self, id: usize) -> Result<Bytes> {
        let (offset, len) = self.code_at[id];
        let code = read_at(&self.file, offset, len as usize)?;
        if keccak256(&code) != self.code_hashes[id] {
            return Err(format!("code {id} is corrupt (hash mismatch)").into());
        }
        Ok(code.into())
    }

    pub fn name(&self, index: usize) -> String {
        let e = &self.entries[index];
        let number = self.blocks[e.block as usize].number;
        if e.tx == u32::MAX {
            format!("{number}:system#{index}")
        } else {
            format!("{number}:{}", e.tx)
        }
    }

    /// Copies one capsule and the codes it names into a new file.
    pub fn extract(&self, index: usize) -> Result<Vec<u8>> {
        let e = &self.entries[index];
        let capsule = self.capsule(index)?;
        let mut writer = Writer::default();
        for hash in capsule.code_hashes().collect::<BTreeSet<_>>() {
            let id = self
                .code_hashes
                .iter()
                .position(|h| *h == hash)
                .ok_or("unknown code")?;
            writer.codes.add(self.code(id)?);
        }
        writer.block(self.blocks[e.block as usize]);
        writer.push((e.tx != u32::MAX).then_some(e.tx), &capsule, e.footprint)?;
        Ok(writer.finish())
    }
}

fn read_at(file: &File, offset: u64, len: usize) -> Result<Vec<u8>> {
    let mut buf = vec![0; len];
    file.read_exact_at(&mut buf, offset)?;
    Ok(buf)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(codes: &mut Codes) -> Capsule {
        let code = codes.add(Bytes::from_static(&[0x60, 0, 0x55]));
        let a = Address::repeat_byte(7);
        let account = Acct {
            balance: U256::MAX,
            nonce: u64::MAX,
            code,
        };
        Capsule {
            action: Action::Tx(Box::new(Tx {
                r#type: 4,
                from: a,
                to: None,
                nonce: 1 << 40,
                gas: 30_000_000,
                gas_price: U256::from(1),
                max_fee_per_gas: U256::from(256),
                max_priority_fee_per_gas: U256::ZERO,
                max_fee_per_blob_gas: U256::MAX,
                value: U256::from(5),
                input: Bytes::from(vec![9; 300]),
                access_list: vec![Access {
                    address: a,
                    storage_keys: vec![B256::ZERO; 2],
                }],
                blob_versioned_hashes: vec![B256::repeat_byte(1)],
                authorization_list: vec![Auth {
                    chain_id: U256::ZERO,
                    address: a,
                    nonce: 0,
                    y_parity: 1,
                    r: U256::from(3),
                    s: U256::from(4),
                }],
                expected_gas_used: 0,
                expected_status: false,
            })),
            reads: Reads {
                accounts: vec![(Address::ZERO, None), (a, Some(account))],
                slots: vec![((a, U256::MAX), U256::ZERO)],
                hashes: vec![(9, B256::repeat_byte(2))],
            },
            outcome: Outcome {
                status: true,
                gas: 21_000,
                logs: B256::repeat_byte(3),
                writes: vec![
                    Write::Account(a, None),
                    Write::Wipe(a),
                    Write::Slot(a, U256::ZERO, U256::MAX),
                ],
            },
        }
    }

    #[test]
    fn record_round_trips_and_every_truncation_is_an_error() {
        let mut codes = Codes::default();
        let capsule = sample(&mut codes);
        let hashes: Vec<_> = codes.list.iter().map(|c| c.0).collect();
        let bytes = capsule.encode(&codes).unwrap();
        assert_eq!(Capsule::decode(&bytes, &hashes).unwrap(), capsule);
        for n in 0..bytes.len() {
            assert!(
                Capsule::decode(&bytes[..n], &hashes).is_err(),
                "prefix {n} decoded"
            );
        }
        let mut longer = bytes;
        longer.push(0);
        assert!(Capsule::decode(&longer, &hashes).is_err());
    }

    #[test]
    fn integers_round_trip_at_the_boundaries() {
        for n in [0, 0x7f, 0x80, u64::from(u32::MAX), u64::MAX - 1, u64::MAX] {
            let mut o = Out::default();
            o.int(n);
            assert_eq!(In(&o.0).int().unwrap(), n);
        }
        assert!(In(&[0xff; 10]).int().is_err());
    }

    #[test]
    fn precompile_bits_ignore_ordinary_addresses() {
        assert_eq!(
            Footprint::precompile_bit(&Address::with_last_byte(5)),
            Some(1 << 5)
        );
        assert_eq!(Footprint::precompile_bit(&Address::ZERO), None);
        assert_eq!(Footprint::precompile_bit(&Address::repeat_byte(1)), None);
    }
}
