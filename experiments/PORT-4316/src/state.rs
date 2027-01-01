//! Views an engine reads from: one capsule's recorded reads, or a whole evolving world.

use crate::{
    Result,
    bundle::Withdrawal,
    capsule::{Acct, Capsule, Outcome, Reader, Reads, Write},
};
use alloy_primitives::{Address, B256, Bytes, KECCAK256_EMPTY, U256, map::HashMap};
use evm2::{bytecode::Bytecode, interpreter::opcode::OpCode};
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    sync::{Arc, OnceLock},
};

/// Swaps two opcodes in every loaded contract to imitate an engine that confuses them.
#[derive(Clone, Copy, Debug)]
pub struct Fault(pub u8, pub u8);

impl Fault {
    /// Leaves bytes alone that cannot run: PUSH data, and everything from a terminating instruction
    /// to the next JUMPDEST. Contracts keep data there, such as the init code a factory copies.
    pub fn apply(self, code: &Bytes) -> Bytes {
        let mut out = code.to_vec();
        let (mut pc, mut live) = (0, true);
        while pc < out.len() {
            let op = out[pc];
            live |= op == 0x5b;
            if live && op == self.0 {
                out[pc] = self.1;
            } else if live && op == self.1 {
                out[pc] = self.0;
            }
            let info = OpCode::new(op);
            // JUMP does not count as terminating in the opcode table, but nothing falls through it.
            live &= op != 0x56 && info.is_some_and(|o| !o.info().is_terminating());
            pc += 1 + info.map_or(0, |o| o.immediate_size() as usize);
        }
        out.into()
    }
}

/// Codes of a capsule file, loaded and analysed on first use and shared by all workers.
pub struct CodeTable {
    ids: HashMap<B256, usize>,
    evm2: Vec<OnceLock<Bytecode>>,
    #[cfg(feature = "revm")]
    revm: Vec<OnceLock<revm::state::Bytecode>>,
    fault: Option<Fault>,
}

impl CodeTable {
    pub fn new(reader: &Reader, fault: Option<Fault>) -> Self {
        let n = reader.code_hashes.len();
        Self {
            ids: reader
                .code_hashes
                .iter()
                .enumerate()
                .map(|(i, h)| (*h, i))
                .collect(),
            evm2: (0..n).map(|_| OnceLock::new()).collect(),
            #[cfg(feature = "revm")]
            revm: (0..n).map(|_| OnceLock::new()).collect(),
            fault,
        }
    }

    fn raw(&self, reader: &Reader, id: usize) -> Result<Bytes> {
        let code = reader.code(id)?;
        Ok(match self.fault {
            // An EIP-7702 designator is data, not code.
            Some(fault) if !code.starts_with(&[0xef]) => fault.apply(&code),
            _ => code,
        })
    }

    /// Loads every code the capsule may touch, so the engine callbacks cannot fail on I/O.
    pub fn load_evm2(&self, reader: &Reader, reads: &Reads) -> Result<()> {
        for account in reads.accounts.iter().filter_map(|r| r.1) {
            let id = self.ids[&account.code];
            if self.evm2[id].get().is_none() {
                let code = Bytecode::from_stored(self.raw(reader, id)?);
                let _ = self.evm2[id].set(code);
            }
        }
        Ok(())
    }

    pub fn evm2(&self, hash: &B256) -> Option<Bytecode> {
        self.evm2[*self.ids.get(hash)?].get().cloned()
    }

    #[cfg(feature = "revm")]
    pub fn load_revm(&self, reader: &Reader, reads: &Reads) -> Result<()> {
        for account in reads.accounts.iter().filter_map(|r| r.1) {
            let id = self.ids[&account.code];
            if self.revm[id].get().is_none() {
                let code = revm::state::Bytecode::new_raw_checked(self.raw(reader, id)?)
                    .map_err(|e| format!("revm rejects code {id}: {e:?}"))?;
                let _ = self.revm[id].set(code);
            }
        }
        Ok(())
    }

    #[cfg(feature = "revm")]
    pub fn revm(&self, hash: &B256) -> Option<revm::state::Bytecode> {
        self.revm[*self.ids.get(hash)?].get().cloned()
    }
}

/// `None` means the view does not know the key, which stops the execution.
pub trait View {
    fn account(&self, address: &Address) -> Option<Option<Acct>>;
    fn slot(&self, address: &Address, key: &U256) -> Option<U256>;
    fn hash(&self, number: u64) -> Option<B256>;
    fn code(&self, hash: &B256) -> Option<Bytecode>;
}

/// The recorded reads of a single capsule.
#[derive(Clone)]
pub struct CapsuleView {
    pub capsule: Rc<Capsule>,
    pub codes: Arc<CodeTable>,
}

impl View for CapsuleView {
    fn account(&self, address: &Address) -> Option<Option<Acct>> {
        self.capsule.reads.account(address)
    }
    fn slot(&self, address: &Address, key: &U256) -> Option<U256> {
        self.capsule.reads.slot(address, key)
    }
    fn hash(&self, number: u64) -> Option<B256> {
        self.capsule.reads.hash(number)
    }
    fn code(&self, hash: &B256) -> Option<Bytecode> {
        self.codes.evm2(hash)
    }
}

#[derive(Default)]
struct Entry {
    account: Option<Acct>,
    slots: HashMap<U256, U256>,
}

/// Mutable state for in-order execution. Missing keys are absent accounts and zero slots.
#[derive(Default)]
pub struct World {
    entries: HashMap<Address, Entry>,
    pub hashes: HashMap<u64, B256>,
    pub codes: HashMap<B256, Bytecode>,
}

impl World {
    pub fn knows(&self, address: &Address) -> bool {
        self.entries.contains_key(address)
    }
    pub fn touch(&mut self, address: Address) {
        self.entries.entry(address).or_default();
    }
    pub fn account(&self, address: &Address) -> Option<Acct> {
        self.entries.get(address)?.account
    }
    pub fn set_account(&mut self, address: Address, account: Option<Acct>) {
        self.entries.entry(address).or_default().account = account;
    }
    pub fn slot(&self, address: &Address, key: &U256) -> U256 {
        let entry = self.entries.get(address);
        entry
            .and_then(|e| e.slots.get(key))
            .copied()
            .unwrap_or_default()
    }
    pub fn set_slot(&mut self, address: Address, key: U256, value: U256) {
        self.entries
            .entry(address)
            .or_default()
            .slots
            .insert(key, value);
    }
    pub fn apply(&mut self, writes: &[Write]) {
        for write in writes {
            match *write {
                Write::Account(address, account) => self.set_account(address, account),
                Write::Wipe(address) => {
                    self.entries.entry(address).or_default().slots.clear();
                }
                Write::Slot(address, key, value) => self.set_slot(address, key, value),
            }
        }
    }
}

#[derive(Clone)]
pub struct WorldView(pub Rc<RefCell<World>>);

impl View for WorldView {
    fn account(&self, address: &Address) -> Option<Option<Acct>> {
        Some(self.0.borrow().account(address))
    }
    fn slot(&self, address: &Address, key: &U256) -> Option<U256> {
        Some(self.0.borrow().slot(address, key))
    }
    fn hash(&self, number: u64) -> Option<B256> {
        self.0.borrow().hashes.get(&number).copied()
    }
    fn code(&self, hash: &B256) -> Option<Bytecode> {
        self.0.borrow().codes.get(hash).cloned()
    }
}

/// Logs what an engine loads through a view, and remembers the first key the view did not know.
#[derive(Clone)]
pub struct Tap<V> {
    pub view: V,
    pub log: Option<Rc<RefCell<Reads>>>,
    pub escaped: Rc<Cell<Option<String>>>,
}

impl<V: View> Tap<V> {
    pub fn new(view: V, log: Option<Rc<RefCell<Reads>>>) -> Self {
        Self {
            view,
            log,
            escaped: Rc::default(),
        }
    }

    fn miss<T>(&self, value: Option<T>, name: impl FnOnce() -> String) -> Result<T, Escape> {
        value.ok_or_else(|| {
            let name = name();
            self.escaped.set(Some(name.clone()));
            Escape(name)
        })
    }

    pub fn account(&self, address: &Address) -> Result<Option<Acct>, Escape> {
        let account = self.miss(self.view.account(address), || format!("account {address}"))?;
        if let Some(log) = &self.log {
            log.borrow_mut().accounts.push((*address, account));
        }
        Ok(account)
    }

    pub fn slot(&self, address: &Address, key: &U256) -> Result<U256, Escape> {
        let value = self.miss(self.view.slot(address, key), || {
            format!("slot {address}[{key:#x}]")
        })?;
        if let Some(log) = &self.log {
            log.borrow_mut().slots.push(((*address, *key), value));
        }
        Ok(value)
    }

    pub fn hash(&self, number: &U256) -> Result<B256, Escape> {
        let n = u64::try_from(*number).unwrap_or(u64::MAX);
        let hash = self.miss(self.view.hash(n), || format!("block hash {number}"))?;
        if let Some(log) = &self.log {
            log.borrow_mut().hashes.push((n, hash));
        }
        Ok(hash)
    }

    pub fn code(&self, hash: &B256) -> Result<Bytecode, Escape> {
        self.miss(self.view.code(hash), || format!("code {hash}"))
    }
}

/// The execution needs a value the view does not hold.
#[derive(Clone, Debug)]
pub struct Escape(pub String);

impl std::fmt::Display for Escape {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "read outside the capsule: {}", self.0)
    }
}

impl std::error::Error for Escape {}

/// EIP-4895 withdrawals, which no engine executes.
pub fn withdraw<V: View>(tap: &Tap<V>, list: &[Withdrawal]) -> Result<Outcome> {
    let mut accounts: Vec<(Address, Option<Acct>, Acct)> = Vec::new();
    for w in list.iter().filter(|w| w.amount_gwei != 0) {
        let at = match accounts.iter().position(|a| a.0 == w.address) {
            Some(at) => at,
            None => {
                let old = tap.account(&w.address)?;
                let empty = Acct {
                    balance: U256::ZERO,
                    nonce: 0,
                    code: KECCAK256_EMPTY,
                };
                accounts.push((w.address, old, old.unwrap_or(empty)));
                accounts.len() - 1
            }
        };
        accounts[at].2.balance += U256::from(w.amount_gwei) * U256::from(1_000_000_000u64);
    }
    let mut writes: Vec<_> = accounts
        .into_iter()
        .map(|(address, _, new)| Write::Account(address, Some(new)))
        .collect();
    writes.sort_unstable();
    Ok(Outcome {
        status: true,
        writes,
        ..Default::default()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fault_skips_push_data_and_dead_bytes() {
        // PUSH2 0x0809, MULMOD, STOP, data, JUMPDEST, ADDMOD
        let code = Bytes::from_static(&[0x61, 0x08, 0x09, 0x09, 0x00, 0x09, 0x5b, 0x08]);
        let want = [0x61, 0x08, 0x09, 0x08, 0x00, 0x09, 0x5b, 0x09];
        assert_eq!(Fault(0x09, 0x08).apply(&code).as_ref(), want);
    }

    #[test]
    fn repeated_withdrawals_to_one_account_add_up() {
        let address = Address::repeat_byte(1);
        let view = WorldView(Rc::default());
        let list = [1, 0, 2].map(|amount_gwei| Withdrawal {
            address,
            amount_gwei,
        });
        let outcome = withdraw(&Tap::new(view, None), &list).unwrap();
        let [Write::Account(_, Some(account))] = outcome.writes[..] else {
            panic!()
        };
        assert_eq!(account.balance, U256::from(3_000_000_000u64));
    }
}
