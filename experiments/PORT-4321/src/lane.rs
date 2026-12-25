//! Executes residual programs over dense state, with the maintained revm engine as the
//! fallback for every transaction no compiled path covers.
//!
//! Binding times: each node of a [`Path`] is evaluated once per *epoch* (depends only on
//! constants and pinned storage), once per *account* (depends on one address), or once per
//! *transaction*. A pinned slot is storage that no compiled path wrote; if the interpreter or
//! another path changes one, the epoch ends and everything derived from it is recomputed.
//!
//! Transactions arrive in batches so that the mapping-slot hashes of a whole batch are
//! computed side by side (`p3-keccak`, AVX-512/AVX2/SSE2 picked at run time) before any of
//! them executes. Execution itself is strictly in order.

use crate::{
    oracle::original::glue::{COINBASE, Db, Engine, MAX_PRICE, Outcome, PRICE, Status, TX_GAS_CAP, Tx, outcome},
    trace::{B, Bin, Kind, Op, Path, V, View, addr_word, eval, hash_words, kinds, trace},
};
use p3_keccak::Keccak256Hash;
use p3_symmetric::CryptographicHasher;
use revm::{
    database_interface::DatabaseRef,
    primitives::{Address, B256, Bytes, HashMap, Log, U256},
    state::AccountInfo,
};
use std::{
    collections::{HashMap as StdMap, hash_map::Entry},
    hash::{BuildHasher, Hasher, RandomState},
};

const FALLBACK: u32 = u32::MAX;
const MAX_PATHS: usize = 24;
const MAX_PROGRAMS: usize = 256;
const MAX_FAILURES: usize = 64;
/// Roles: sender plus at most two address arguments.
const ROLES: usize = 3;
const PER_TX: u8 = 1 << 7;
const BATCH: usize = 1_024;
const NO_ENTRY: u32 = u32::MAX;

/// Table hasher for the dense indexes: folded multiply with a per-process random seed.
#[derive(Clone, Copy)]
struct Mix(u64);

impl Mix {
    fn new() -> Self {
        Self(RandomState::new().hash_one(0u8))
    }

    fn add(&mut self, x: u64) {
        let wide = u128::from(self.0 ^ x) * 0x9e37_79b9_7f4a_7c15u128;
        self.0 = (wide as u64) ^ ((wide >> 64) as u64);
    }
}

impl BuildHasher for Mix {
    type Hasher = Self;
    fn build_hasher(&self) -> Self {
        *self
    }
}

impl Hasher for Mix {
    fn finish(&self) -> u64 {
        self.0
    }

    fn write(&mut self, bytes: &[u8]) {
        for chunk in bytes.chunks(8) {
            let mut word = [0u8; 8];
            word[..chunk.len()].copy_from_slice(chunk);
            self.add(u64::from_le_bytes(word));
        }
    }

    fn write_u64(&mut self, x: u64) {
        self.add(x);
    }

    fn write_usize(&mut self, x: usize) {
        self.add(x as u64);
    }
}

/// `keccak256(pad32(account) ++ word)` for every account that needed it. Never invalidated.
struct HashTable {
    word: U256,
    have: Vec<bool>,
    values: Vec<U256>,
}

fn keccak_pairs(messages: &[u8]) -> Vec<[u8; 32]> {
    let mut out = vec![[0u8; 32]; messages.len() / 64];
    if !out.is_empty() {
        Keccak256Hash.hash_many(messages, &mut out);
    }
    out
}

/// Deliberate defects, used only to prove the differential checks can see them.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Defect {
    None,
    /// Every compiled path charges one gas too much.
    GasOffByOne,
    /// Guards are ignored: the first compiled path of a selector always runs.
    NoGuards,
    /// Writes to pinned storage do not end the epoch.
    NoInvalidation,
}

struct Account {
    address: Address,
    balance: U256,
    nonce: u64,
    has_code: bool,
    /// Whether EIP-3607 lets this account send: no code, or an EIP-7702 delegation.
    may_send: bool,
    dirty: bool,
}

fn code_kind(db: &Db, info: &AccountInfo) -> (bool, bool) {
    if info.is_empty_code_hash() {
        return (false, true);
    }
    let code = db.code_by_hash_ref(info.code_hash).unwrap_or_else(|e| match e {});
    (true, code.is_eip7702())
}

struct Slot {
    address: Address,
    key: U256,
    value: U256,
    pinned: bool,
    dirty: bool,
}

/// Dense write-back cache over the revm database.
struct State {
    engine: Engine,
    accounts: Vec<Account>,
    account_ids: StdMap<Address, u32, Mix>,
    slots: Vec<Slot>,
    slot_ids: StdMap<(Address, U256), u32, Mix>,
    /// Contracts whose whole storage is pinned: account-stage reads land here.
    pinned: Vec<Address>,
    /// Contracts a compiled path has written; their reads are pinned slot by slot.
    stored: Vec<Address>,
    dirty_accounts: Vec<u32>,
    dirty_slots: Vec<u32>,
}

impl State {
    fn account(&mut self, address: Address) -> u32 {
        match self.account_ids.entry(address) {
            Entry::Occupied(e) => *e.get(),
            Entry::Vacant(e) => {
                let info = self.engine.db().basic_ref(address).unwrap_or_else(|e| match e {}).unwrap_or_default();
                let id = self.accounts.len() as u32;
                let (has_code, may_send) = code_kind(self.engine.db(), &info);
                let (balance, nonce) = (info.balance, info.nonce);
                self.accounts.push(Account { address, balance, nonce, has_code, may_send, dirty: false });
                *e.insert(id)
            }
        }
    }

    fn slot(&mut self, address: Address, key: U256) -> u32 {
        match self.slot_ids.entry((address, key)) {
            Entry::Occupied(e) => *e.get(),
            Entry::Vacant(e) => {
                let value = self.engine.db().storage_ref(address, key).unwrap_or_else(|e| match e {});
                let id = self.slots.len() as u32;
                self.slots.push(Slot { address, key, value, pinned: false, dirty: false });
                *e.insert(id)
            }
        }
    }

    /// Read for an account stage. Pins the whole contract unless compiled paths write it.
    fn load_pinned(&mut self, address: Address, key: U256) -> U256 {
        if self.stored.contains(&address) {
            let id = self.slot(address, key) as usize;
            self.slots[id].pinned = true;
            return self.slots[id].value;
        }
        if !self.pinned.contains(&address) {
            self.pinned.push(address);
        }
        self.engine.db().storage_ref(address, key).unwrap_or_else(|e| match e {})
    }

    fn touch(&mut self, id: u32) -> &mut Account {
        let account = &mut self.accounts[id as usize];
        if !account.dirty {
            account.dirty = true;
            self.dirty_accounts.push(id);
        }
        account
    }

    fn store(&mut self, id: u32, value: U256) {
        let slot = &mut self.slots[id as usize];
        slot.value = value;
        if !slot.dirty {
            slot.dirty = true;
            self.dirty_slots.push(id);
            if !self.stored.contains(&slot.address) {
                self.stored.push(slot.address);
            }
        }
    }

    fn flush(&mut self) {
        let db = self.engine.db();
        for id in self.dirty_accounts.drain(..) {
            let account = &mut self.accounts[id as usize];
            account.dirty = false;
            let mut info = db.basic_ref(account.address).unwrap_or_else(|e| match e {}).unwrap_or_default();
            (info.balance, info.nonce) = (account.balance, account.nonce);
            db.insert_account_info(account.address, info);
        }
        for id in self.dirty_slots.drain(..) {
            let slot = &mut self.slots[id as usize];
            slot.dirty = false;
            db.insert_account_storage(slot.address, slot.key, slot.value).unwrap_or_else(|e| match e {});
        }
    }
}

/// Concrete view for the tracer, with the sender's gas already prepaid.
struct Prepaid<'a> {
    db: &'a Db,
    sender: Address,
    prepaid: U256,
}

impl View for Prepaid<'_> {
    fn code(&self, address: Address) -> Vec<u8> {
        let info = self.db.basic_ref(address).unwrap_or_else(|e| match e {}).unwrap_or_default();
        let code = self.db.code_by_hash_ref(info.code_hash).unwrap_or_else(|e| match e {});
        code.original_byte_slice().to_vec()
    }

    fn storage(&self, address: Address, key: U256) -> U256 {
        self.db.storage_ref(address, key).unwrap_or_else(|e| match e {})
    }

    fn balance(&self, address: Address) -> U256 {
        let info = self.db.basic_ref(address).unwrap_or_else(|e| match e {}).unwrap_or_default();
        if address == self.sender { info.balance.saturating_sub(self.prepaid) } else { info.balance }
    }

    fn inert(&self, address: Address) -> bool {
        let info = self.db.basic_ref(address).unwrap_or_else(|e| match e {}).unwrap_or_default();
        info.nonce == 0 && info.is_empty_code_hash()
    }
}

// ---------------------------------------------------------------------------------------
// Lowered program.
// ---------------------------------------------------------------------------------------

type Reg = u16;

enum Ins {
    Arg(Reg, u8),
    Bal(Reg, u8),
    Inert(Reg, u8),
    Load(Reg, Address, Reg),
    Bin(Bin, Reg, Reg, Reg),
    IsZero(Reg, Reg),
    Not(Reg, Reg),
    Keccak(Reg, Vec<Reg>),
    /// `keccak256(role ++ table word)`, from [`HashTable`].
    AccountHash(Reg, u16, u8),
    /// Two-level mapping slot, hashed ahead for the whole batch; index within the entry's list.
    PairHash(Reg, u16),
    Bytes(Reg, Box<[Src; 32]>),
    /// Fail unless `a * b < 2^256` equals the flag (SafeMath's `(a * b) / a == b`).
    MulFits(Reg, Reg, bool),
    /// Fail unless `reg != 0` equals the flag.
    Guard(Reg, bool),
    /// Fail unless the two roles being the same account equals the flag.
    Alias(u8, u8, bool),
    /// Fail unless `a < b` equals the flag.
    Less(Reg, Reg, bool),
    /// Fail unless `a == b` equals the flag.
    Same(Reg, Reg, bool),
}

#[derive(Clone, Copy)]
enum Src {
    C(u8),
    R(Reg, u8),
}

#[derive(Clone, Copy)]
enum Out {
    C(U256),
    R(Reg),
}

/// Lowering context.
struct Shared<'a> {
    tables: &'a mut Vec<HashTable>,
    hashes: &'a mut Hashes,
    map: HashMap<V, Reg>,
}

struct Program {
    path: Path,
    /// Register file template: constants and per-epoch values.
    regs: Vec<U256>,
    epoch_code: Vec<Ins>,
    account_code: [Vec<Ins>; ROLES],
    tx_code: Vec<Ins>,
    /// Registers a role's account stage hands to the transaction stage.
    live: [Vec<Reg>; ROLES],
    role_reg: [Option<Reg>; ROLES],
    /// Per role and account: `epoch << 1 | guards hold`, stale unless the epoch is current.
    state: [Vec<u32>; ROLES],
    memo: [Vec<U256>; ROLES],
    writes: Vec<(u8, Out)>,
    stores: Vec<(Address, Out, Out)>,
    /// Per-transaction registers receipts need; copied to the capture column.
    captures: Vec<Reg>,
    captured: HashMap<u32, usize>,
    /// Whether the epoch guards hold.
    live_epoch: bool,
    class: Vec<u8>,
    output: Vec<Part>,
    logs: Vec<Vec<Part>>,
}

/// Piece of a rendered byte string.
enum Part {
    Bytes(Vec<u8>),
    Word(u32),
    Mixed(Vec<B>),
}

fn parts(path: &Path, bytes: &[B]) -> Vec<Part> {
    let mut out: Vec<Part> = Vec::new();
    for chunk in bytes.chunks(32) {
        let known: Option<Vec<u8>> = chunk.iter().map(|b| if let B::C(c) = b { Some(*c) } else { None }).collect();
        if let Some(known) = known {
            match out.last_mut() {
                Some(Part::Bytes(last)) => last.extend(known),
                _ => out.push(Part::Bytes(known)),
            }
            continue;
        }
        let whole = chunk.iter().find_map(|b| if let B::N(id, _) = b { Some(*id) } else { None }).filter(|id| {
            let zero = 32 - path.nodes[*id as usize].bits.div_ceil(8);
            chunk.len() == 32
                && chunk.iter().enumerate().all(|(i, b)| if i < zero { *b == B::C(0) } else { *b == B::N(*id, i as u8) })
        });
        out.push(whole.map_or_else(|| Part::Mixed(chunk.to_vec()), Part::Word));
    }
    out
}

/// Hash work an entry point's paths share.
#[derive(Default)]
struct Hashes {
    /// `(role, table)` pairs the account stages read.
    accounts: Vec<(u8, u16)>,
    /// `(outer role, inner role, table)` of every two-level mapping slot.
    pairs: Vec<(u8, u8, u16)>,
}

/// Binding time of every node: 0 epoch, bit `r` role `r`, [`PER_TX`] transaction.
fn classes(path: &Path) -> Vec<u8> {
    let mut class: Vec<u8> = Vec::with_capacity(path.nodes.len());
    for node in &path.nodes {
        let of = |v: &V| match v {
            V::C(_) => 0,
            V::N(id) => class[*id as usize],
        };
        let mut c = match &node.op {
            Op::Coinbase => 0,
            Op::Role(r) => 1 << r,
            Op::Arg(_) | Op::Bal(_) | Op::Inert(_) | Op::Gas => PER_TX,
            Op::Load(address, key) if path.stores.iter().any(|(a, k, _)| a == address && k == key) => PER_TX | of(key),
            Op::Load(_, key) | Op::IsZero(key) | Op::Not(key) => of(key),
            Op::Bin(_, a, b) => of(a) | of(b),
            Op::Keccak(words) => words.iter().map(of).fold(0, |a, b| a | b),
            Op::Bytes(bytes) => bytes.iter().fold(0, |c, b| c | if let B::N(id, _) = b { class[*id as usize] } else { 0 }),
        };
        if c.count_ones() > 1 {
            c = PER_TX;
        }
        class.push(c);
    }
    class
}

impl Program {
    fn lower(path: Path, tables: &mut Vec<HashTable>, hashes: &mut Hashes) -> Result<Self, String> {
        let class = classes(&path);
        let mut p = Self {
            regs: Vec::new(),
            epoch_code: Vec::new(),
            account_code: Default::default(),
            tx_code: Vec::new(),
            live: Default::default(),
            role_reg: [None; ROLES],
            state: Default::default(),
            memo: Default::default(),
            writes: Vec::new(),
            stores: Vec::new(),
            captures: Vec::new(),
            captured: HashMap::default(),
            live_epoch: false,
            class,
            output: parts(&path, &path.output),
            logs: path.logs.iter().map(|l| parts(&path, &l.data)).collect(),
            path: path.clone(),
        };
        let cx = &mut Shared { tables, hashes, map: HashMap::default() };
        for &(id, truth) in &path.guards {
            p.guard(cx, id, truth)?;
        }
        let mut out = |p: &mut Self, v: V| -> Result<Out, String> {
            Ok(match v {
                V::C(c) => Out::C(c),
                V::N(_) => Out::R(p.reg(cx, v, PER_TX)?),
            })
        };
        for &(role, v) in &path.balances {
            let v = out(&mut p, v)?;
            p.writes.push((role, v));
        }
        for &(address, key, value) in &path.stores {
            let (key, value) = (out(&mut p, key)?, out(&mut p, value)?);
            p.stores.push((address, key, value));
        }
        // Receipts are rendered later from inputs plus the captured transaction-time values.
        let topics = path.logs.iter().flat_map(|l| l.topics.iter().copied());
        let bytes = path.logs.iter().flat_map(|l| &l.data).chain(&path.output);
        let mut needed: Vec<V> = bytes.filter_map(|b| if let B::N(id, _) = b { Some(V::N(*id)) } else { None }).collect();
        needed.extend(topics.filter(|v| matches!(v, V::N(_))));
        for v in needed {
            let V::N(id) = v else { continue };
            if matches!(path.nodes[id as usize].op, Op::Role(_) | Op::Arg(_)) || p.captured.contains_key(&id) {
                continue;
            }
            let reg = p.reg(cx, v, PER_TX)?;
            p.captured.insert(id, p.captures.len());
            p.captures.push(reg);
        }
        Ok(p)
    }

    fn fresh(&mut self) -> Result<Reg, String> {
        self.regs.push(U256::ZERO);
        Reg::try_from(self.regs.len() - 1).map_err(|_| "too many registers".to_string())
    }

    fn code(&mut self, class: u8) -> &mut Vec<Ins> {
        match class {
            0 => &mut self.epoch_code,
            PER_TX => &mut self.tx_code,
            bit => &mut self.account_code[bit.trailing_zeros() as usize],
        }
    }

    /// Register holding `v`, usable from stage `user`; emits the code that computes it.
    fn reg(&mut self, cx: &mut Shared, v: V, user: u8) -> Result<Reg, String> {
        let class = match v {
            V::C(_) => 0,
            V::N(id) => self.class[id as usize],
        };
        let reg = match cx.map.get(&v) {
            Some(reg) => *reg,
            None => {
                let reg = self.emit(cx, v, class)?;
                cx.map.insert(v, reg);
                reg
            }
        };
        if class != 0 && class != PER_TX && user == PER_TX {
            let role = class.trailing_zeros() as usize;
            if self.role_reg[role] != Some(reg) && !self.live[role].contains(&reg) {
                self.live[role].push(reg);
            }
        }
        Ok(reg)
    }

    fn emit(&mut self, cx: &mut Shared, v: V, class: u8) -> Result<Reg, String> {
        let id = match v {
            V::C(c) => {
                let reg = self.fresh()?;
                self.regs[reg as usize] = c;
                return Ok(reg);
            }
            V::N(id) => id,
        };
        let ins = match self.path.nodes[id as usize].op.clone() {
            Op::Coinbase => {
                let reg = self.fresh()?;
                self.regs[reg as usize] = addr_word(COINBASE);
                return Ok(reg);
            }
            Op::Role(r) => {
                let reg = self.fresh()?;
                self.role_reg[usize::from(r)] = Some(reg);
                return Ok(reg);
            }
            Op::Gas => return Err("GAS reached the residual program".into()),
            Op::Arg(i) => Ins::Arg(self.fresh()?, i),
            Op::Bal(r) => Ins::Bal(self.fresh()?, r),
            Op::Inert(r) => Ins::Inert(self.fresh()?, r),
            Op::Load(address, key) => {
                let key = self.reg(cx, key, class)?;
                Ins::Load(self.fresh()?, address, key)
            }
            Op::Bin(op, a, b) => {
                let (a, b) = (self.reg(cx, a, class)?, self.reg(cx, b, class)?);
                Ins::Bin(op, self.fresh()?, a, b)
            }
            Op::IsZero(a) => {
                let a = self.reg(cx, a, class)?;
                Ins::IsZero(self.fresh()?, a)
            }
            Op::Not(a) => {
                let a = self.reg(cx, a, class)?;
                Ins::Not(self.fresh()?, a)
            }
            Op::Keccak(words) if let Some((role, table)) = self.account_hash(cx, &words) => {
                Ins::AccountHash(self.fresh()?, table, role)
            }
            Op::Keccak(words) if let Some(pair) = self.pair_hash(cx, &words) => Ins::PairHash(self.fresh()?, pair),
            Op::Keccak(words) => {
                let words = words.into_iter().map(|w| self.reg(cx, w, class)).collect::<Result<_, _>>()?;
                Ins::Keccak(self.fresh()?, words)
            }
            Op::Bytes(bytes) => {
                let mut src = Box::new([Src::C(0); 32]);
                for (s, b) in src.iter_mut().zip(bytes.iter()) {
                    *s = match *b {
                        B::C(c) => Src::C(c),
                        B::N(id, i) => Src::R(self.reg(cx, V::N(id), class)?, i),
                    };
                }
                Ins::Bytes(self.fresh()?, src)
            }
        };
        let reg = (self.regs.len() - 1) as Reg;
        self.code(class).push(ins);
        Ok(reg)
    }

    fn role(&self, v: V) -> Option<u8> {
        match v {
            V::N(id) => match self.path.nodes[id as usize].op {
                Op::Role(r) => Some(r),
                _ => None,
            },
            V::C(_) => None,
        }
    }

    /// Recognize `keccak(role ++ constant)`.
    fn account_hash(&self, cx: &mut Shared, words: &[V]) -> Option<(u8, u16)> {
        let [who, V::C(word)] = *words else { return None };
        let role = self.role(who)?;
        let table = cx.tables.iter().position(|t| t.word == word).unwrap_or_else(|| {
            cx.tables.push(HashTable { word, have: Vec::new(), values: Vec::new() });
            cx.tables.len() - 1
        }) as u16;
        if !cx.hashes.accounts.contains(&(role, table)) {
            cx.hashes.accounts.push((role, table));
        }
        Some((role, table))
    }

    /// Recognize `keccak(role ++ keccak(role ++ constant))`.
    fn pair_hash(&self, cx: &mut Shared, words: &[V]) -> Option<u16> {
        let [who, V::N(inner)] = *words else { return None };
        let outer = self.role(who)?;
        let Op::Keccak(inner) = &self.path.nodes[inner as usize].op else { return None };
        let (role, table) = self.account_hash(cx, inner)?;
        let pair = (outer, role, table);
        let at = cx.hashes.pairs.iter().position(|p| *p == pair).unwrap_or_else(|| {
            cx.hashes.pairs.push(pair);
            cx.hashes.pairs.len() - 1
        });
        Some(at as u16)
    }

    /// Recognize SafeMath's `(a * b) / a == b` overflow check.
    fn mul_check(&self, a: V, b: V) -> Option<(V, V)> {
        let op = |v: V| if let V::N(id) = v { Some(&self.path.nodes[id as usize].op) } else { None };
        for (quotient, other) in [(a, b), (b, a)] {
            if let Some(Op::Bin(Bin::Div, product, divisor)) = op(quotient)
                && let Some(Op::Bin(Bin::Mul, x, y)) = op(*product)
                && ((x, y) == (divisor, &other) || (y, x) == (divisor, &other))
            {
                return Some((*divisor, other));
            }
        }
        None
    }

    fn guard(&mut self, cx: &mut Shared, id: u32, truth: bool) -> Result<(), String> {
        let class = self.class[id as usize];
        let ins = match self.path.nodes[id as usize].op {
            Op::Bin(Bin::Eq, a, b) => match (self.role(a), self.role(b), self.mul_check(a, b)) {
                (Some(a), Some(b), _) => Ins::Alias(a, b, truth),
                (_, _, Some((a, b))) => Ins::MulFits(self.reg(cx, a, class)?, self.reg(cx, b, class)?, truth),
                _ => Ins::Same(self.reg(cx, a, class)?, self.reg(cx, b, class)?, truth),
            },
            Op::Bin(Bin::Lt, a, b) => Ins::Less(self.reg(cx, a, class)?, self.reg(cx, b, class)?, truth),
            _ => Ins::Guard(self.reg(cx, V::N(id), class)?, truth),
        };
        self.code(class).push(ins);
        Ok(())
    }

    fn sizes(&self) -> (usize, usize, usize) {
        (self.epoch_code.len(), self.account_code.iter().map(Vec::len).sum(), self.tx_code.len())
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Pin {
    /// Transaction stage: reads see live state and pin nothing.
    No,
    /// Epoch stage: pin single slots.
    Slot,
    /// Account stage: pin whole contracts.
    Contract,
}

/// Inputs of one stage run.
struct Frame<'a> {
    args: &'a [U256; ROLES],
    who: &'a [u32; ROLES],
    prepaid: U256,
    /// Hashes of this transaction's two-level mapping slots.
    pairs: &'a [U256],
    pin: Pin,
    ignore_guards: bool,
}

#[inline(always)]
fn stage(code: &[Ins], regs: &mut [U256], state: &mut State, tables: &[HashTable], f: &Frame) -> bool {
    for ins in code {
        let ok = match ins {
            Ins::Arg(d, i) => {
                regs[*d as usize] = f.args[usize::from(*i)];
                true
            }
            Ins::Bal(d, r) => {
                let balance = state.accounts[f.who[usize::from(*r)] as usize].balance;
                regs[*d as usize] = if *r == 0 { balance - f.prepaid } else { balance };
                true
            }
            Ins::Inert(d, r) => {
                let account = &state.accounts[f.who[usize::from(*r)] as usize];
                regs[*d as usize] = U256::from(u8::from(account.nonce == 0 && !account.has_code));
                true
            }
            Ins::Load(d, address, key) => {
                let key = regs[*key as usize];
                regs[*d as usize] = if f.pin == Pin::Contract {
                    state.load_pinned(*address, key)
                } else {
                    let id = state.slot(*address, key) as usize;
                    state.slots[id].pinned |= f.pin == Pin::Slot;
                    state.slots[id].value
                };
                true
            }
            Ins::Bin(op, d, a, b) => {
                regs[*d as usize] = eval(*op, regs[*a as usize], regs[*b as usize]);
                true
            }
            Ins::IsZero(d, a) => {
                regs[*d as usize] = U256::from(u8::from(regs[*a as usize].is_zero()));
                true
            }
            Ins::Not(d, a) => {
                regs[*d as usize] = !regs[*a as usize];
                true
            }
            Ins::Keccak(d, words) => {
                let words: Vec<U256> = words.iter().map(|w| regs[*w as usize]).collect();
                regs[*d as usize] = hash_words(&words);
                true
            }
            Ins::AccountHash(d, table, role) => {
                regs[*d as usize] = tables[usize::from(*table)].values[f.who[usize::from(*role)] as usize];
                true
            }
            Ins::PairHash(d, at) => {
                regs[*d as usize] = f.pairs[usize::from(*at)];
                true
            }
            Ins::MulFits(a, b, truth) => {
                let (a, b) = (regs[*a as usize], regs[*b as usize]);
                // Division by zero yields 0, so the EVM check with `a == 0` reads `0 == b`.
                (if a.is_zero() { b.is_zero() } else { !a.overflowing_mul(b).1 }) == *truth
            }
            Ins::Bytes(d, src) => {
                let mut word = [0u8; 32];
                for (w, s) in word.iter_mut().zip(src.iter()) {
                    *w = match *s {
                        Src::C(c) => c,
                        Src::R(r, i) => regs[r as usize].byte(31 - usize::from(i)),
                    };
                }
                regs[*d as usize] = U256::from_be_bytes(word);
                true
            }
            Ins::Guard(a, truth) => regs[*a as usize].is_zero() != *truth,
            Ins::Alias(a, b, truth) => (f.who[usize::from(*a)] == f.who[usize::from(*b)]) == *truth,
            Ins::Less(a, b, truth) => (regs[*a as usize] < regs[*b as usize]) == *truth,
            Ins::Same(a, b, truth) => (regs[*a as usize] == regs[*b as usize]) == *truth,
        };
        if !ok && !f.ignore_guards {
            return false;
        }
    }
    true
}

// ---------------------------------------------------------------------------------------
// Lane.
// ---------------------------------------------------------------------------------------

/// Compact receipt: enough to rebuild the full one with [`Lane::receipt`].
#[derive(Clone, Copy)]
struct Row {
    program: u32,
    gas_used: u32,
    /// Capture offset, or index into the interpreted outcomes for [`FALLBACK`].
    at: u32,
}

type Key = (Address, Option<[u8; 4]>, usize);

#[derive(Default)]
struct Compiled {
    programs: Vec<u32>,
    hashes: Hashes,
    failures: usize,
    kinds: Vec<Kind>,
}

#[derive(Default, Clone, Debug)]
pub struct Stats {
    pub compiled: u64,
    pub interpreted: u64,
    pub epochs: u64,
    pub refused: Vec<String>,
}

/// A decoded transaction whose accounts are interned and whose slot hashes are ready.
#[derive(Clone, Copy)]
struct Plan {
    entry: u32,
    who: [u32; ROLES],
    roles: u8,
    pairs: u32,
}

pub struct Lane {
    state: State,
    tables: Vec<HashTable>,
    plans: Vec<Plan>,
    pairs: Vec<U256>,
    epoch: u32,
    /// A path was admitted: plans made before it are missing its hashes.
    replan: bool,
    programs: Vec<Program>,
    entries: Vec<Compiled>,
    entry_ids: StdMap<Key, u32, Mix>,
    rows: Vec<Row>,
    captures: Vec<U256>,
    outcomes: Vec<Outcome>,
    coinbase: u32,
    defect: Defect,
    pub stats: Stats,
}

fn intrinsic(input: &[u8]) -> (u64, u64) {
    let nonzero = input.iter().map(|b| u64::from(*b != 0)).sum::<u64>();
    let tokens = input.len() as u64 + 3 * nonzero;
    (21_000 + 4 * tokens, 21_000 + 10 * tokens)
}

impl Lane {
    pub fn new(db: Db, defect: Defect) -> Self {
        let mut state = State {
            engine: Engine::new(db),
            accounts: Vec::new(),
            account_ids: StdMap::with_hasher(Mix::new()),
            slots: Vec::new(),
            slot_ids: StdMap::with_hasher(Mix::new()),
            pinned: Vec::new(),
            stored: Vec::new(),
            dirty_accounts: Vec::new(),
            dirty_slots: Vec::new(),
        };
        let coinbase = state.account(COINBASE);
        Self {
            state,
            programs: Vec::new(),
            entries: Vec::new(),
            entry_ids: StdMap::with_hasher(Mix::new()),
            tables: Vec::new(),
            plans: Vec::new(),
            pairs: Vec::new(),
            epoch: 1,
            replan: false,
            rows: Vec::new(),
            captures: Vec::new(),
            outcomes: Vec::new(),
            coinbase,
            defect,
            stats: Stats::default(),
        }
    }

    pub fn into_db(mut self) -> Db {
        self.state.flush();
        self.state.engine.into_db()
    }

    pub fn len(&self) -> usize {
        self.rows.len()
    }

    /// Full receipt of transaction `i`, rebuilt from its compact row.
    pub fn receipt(&self, i: usize, tx: &Tx) -> Outcome {
        let row = self.rows[i];
        if row.program == FALLBACK {
            return self.outcomes[row.at as usize].clone();
        }
        let program = &self.programs[row.program as usize];
        let node = |id: u32| -> [u8; 32] {
            match program.path.nodes[id as usize].op {
                Op::Role(0) => tx.from.into_word().0,
                Op::Role(r) => {
                    let mut roles = program.path.kinds.iter().enumerate().filter(|(_, k)| **k == Kind::Address);
                    let (at, _) = roles.nth(usize::from(r) - 1).expect("role has an argument");
                    tx.input[4 + 32 * at..36 + 32 * at].try_into().expect("32-byte argument")
                }
                Op::Arg(i) => {
                    let at = usize::from(i);
                    tx.input[4 + 32 * at..36 + 32 * at].try_into().expect("32-byte argument")
                }
                _ => self.captures[row.at as usize + program.captured[&id]].to_be_bytes::<32>(),
            }
        };
        let blob = |parts: &[Part]| -> Bytes {
            let mut out = Vec::with_capacity(32 * parts.len());
            for part in parts {
                match part {
                    Part::Bytes(bytes) => out.extend_from_slice(bytes),
                    Part::Word(id) => out.extend_from_slice(&node(*id)),
                    Part::Mixed(bytes) => out.extend(bytes.iter().map(|b| match *b {
                        B::C(c) => c,
                        B::N(id, i) => node(id)[usize::from(i)],
                    })),
                }
            }
            Bytes::from(out)
        };
        let topic = |v: &V| match v {
            V::C(c) => B256::from(c.to_be_bytes::<32>()),
            V::N(id) => B256::from(node(*id)),
        };
        Outcome {
            status: if program.path.success { Status::Success } else { Status::Revert },
            gas_used: u64::from(row.gas_used),
            output: blob(&program.output),
            logs: program
                .path
                .logs
                .iter()
                .zip(&program.logs)
                .map(|(l, data)| Log::new_unchecked(l.address, l.topics.iter().map(topic).collect(), blob(data)))
                .collect(),
        }
    }

    /// Execute `txs` in order.
    pub fn exec(&mut self, txs: &[Tx]) {
        let mut rest = txs;
        while !rest.is_empty() {
            let batch = &rest[..rest.len().min(BATCH)];
            self.prepare(batch);
            let mut done = 0;
            for (i, tx) in batch.iter().enumerate() {
                done += 1;
                match self.compiled(tx, self.plans[i]) {
                    Some(row) => {
                        self.stats.compiled += 1;
                        self.rows.push(row);
                    }
                    None => self.interpret(tx),
                }
                if self.replan {
                    break;
                }
            }
            rest = &rest[done..];
        }
    }

    fn key(tx: &Tx) -> Key {
        (tx.to, tx.input.first_chunk::<4>().copied(), tx.input.len())
    }

    fn entry(&mut self, key: Key) -> usize {
        let next = self.entries.len() as u32;
        let id = *self.entry_ids.entry(key).or_insert(next);
        if id == next {
            self.entries.push(Compiled::default());
        }
        id as usize
    }

    fn plan(&mut self, tx: &Tx) -> Plan {
        let skip = Plan { entry: NO_ENTRY, who: [0; ROLES], roles: 0, pairs: 0 };
        let Some(&index) = self.entry_ids.get(&Self::key(tx)) else {
            return skip;
        };
        let entry = &self.entries[index as usize];
        if entry.programs.is_empty() || !tx.value.is_zero() || tx.gas_limit > TX_GAS_CAP {
            return skip;
        }
        let mut plan = Plan { entry: index, who: [self.state.account(tx.from), 0, 0], roles: 1, pairs: 0 };
        for (i, _) in entry.kinds.iter().enumerate().filter(|(_, k)| **k == Kind::Address) {
            let word = &tx.input[4 + 32 * i..36 + 32 * i];
            if word[..12] != [0; 12] {
                return skip;
            }
            plan.who[usize::from(plan.roles)] = self.state.account(Address::from_slice(&word[12..]));
            plan.roles += 1;
        }
        plan
    }

    /// Decode a batch, intern its accounts and hash every mapping slot it can touch.
    fn prepare(&mut self, txs: &[Tx]) {
        self.replan = false;
        self.plans.clear();
        for tx in txs {
            let plan = self.plan(tx);
            self.plans.push(plan);
        }
        let accounts = &self.state.accounts;
        let mut messages: Vec<u8> = Vec::new();
        let mut targets: Vec<(u16, u32)> = Vec::new();
        for plan in self.plans.iter().filter(|p| p.entry != NO_ENTRY) {
            for &(role, table) in &self.entries[plan.entry as usize].hashes.accounts {
                let (t, id) = (&mut self.tables[usize::from(table)], plan.who[usize::from(role)]);
                if t.have.len() < accounts.len() {
                    let n = accounts.len().next_power_of_two();
                    t.have.resize(n, false);
                    t.values.resize(n, U256::ZERO);
                }
                if !std::mem::replace(&mut t.have[id as usize], true) {
                    messages.extend_from_slice(accounts[id as usize].address.into_word().as_slice());
                    messages.extend_from_slice(&t.word.to_be_bytes::<32>());
                    targets.push((table, id));
                }
            }
        }
        for ((table, id), hash) in targets.into_iter().zip(keccak_pairs(&messages)) {
            self.tables[usize::from(table)].values[id as usize] = U256::from_be_bytes(hash);
        }
        messages.clear();
        for plan in self.plans.iter_mut().filter(|p| p.entry != NO_ENTRY) {
            plan.pairs = (messages.len() / 64) as u32;
            for &(outer, inner, table) in &self.entries[plan.entry as usize].hashes.pairs {
                let account = &accounts[plan.who[usize::from(outer)] as usize];
                let hash = self.tables[usize::from(table)].values[plan.who[usize::from(inner)] as usize];
                messages.extend_from_slice(account.address.into_word().as_slice());
                messages.extend_from_slice(&hash.to_be_bytes::<32>());
            }
        }
        self.pairs.clear();
        self.pairs.extend(keccak_pairs(&messages).into_iter().map(U256::from_be_bytes));
    }

    /// Run the first compiled path whose guards hold. No state changes unless it returns a row.
    fn compiled(&mut self, tx: &Tx, plan: Plan) -> Option<Row> {
        let entry = self.entries.get(plan.entry as usize)?;
        let state = &mut self.state;
        let (who, roles) = (plan.who, usize::from(plan.roles));
        let mut args = [U256::ZERO; ROLES];
        for (i, _) in entry.kinds.iter().enumerate().filter(|(_, k)| **k == Kind::Uint) {
            args[i] = U256::from_be_slice(&tx.input[4 + 32 * i..36 + 32 * i]);
        }
        let sender = &state.accounts[who[0] as usize];
        let limit = u128::from(tx.gas_limit);
        if !sender.may_send
            || sender.nonce != tx.nonce
            || sender.nonce == u64::MAX
            || sender.balance < U256::from(limit * u128::from(MAX_PRICE))
        {
            return None;
        }
        let prepaid = U256::from(limit * u128::from(PRICE));
        let (base, floor) = intrinsic(&tx.input);
        let ignore_guards = self.defect == Defect::NoGuards;
        let pairs = &self.pairs[plan.pairs as usize..plan.pairs as usize + entry.hashes.pairs.len()];
        let frame = Frame { args: &args, who: &who, prepaid, pairs, pin: Pin::No, ignore_guards };
        'paths: for &index in &entry.programs {
            let p = &mut self.programs[index as usize];
            if !p.live_epoch || tx.gas_limit < (base + p.path.need).max(floor) {
                continue;
            }
            for r in 0..roles {
                let id = who[r] as usize;
                if p.role_reg[r].is_none() && p.account_code[r].is_empty() {
                    continue;
                }
                let k = p.live[r].len();
                if p.state[r].len() <= id {
                    let n = state.accounts.len().next_power_of_two();
                    p.state[r].resize(n, 0);
                    p.memo[r].resize(n * k, U256::ZERO);
                }
                if let Some(reg) = p.role_reg[r] {
                    p.regs[reg as usize] = addr_word(state.accounts[id].address);
                }
                if p.state[r][id] >> 1 != self.epoch {
                    let account = Frame { pin: Pin::Contract, ..frame };
                    let ok = stage(&p.account_code[r], &mut p.regs, state, &self.tables, &account);
                    p.state[r][id] = self.epoch << 1 | u32::from(ok);
                    for (j, reg) in p.live[r].iter().enumerate() {
                        p.memo[r][id * k + j] = p.regs[*reg as usize];
                    }
                } else {
                    for (j, reg) in p.live[r].iter().enumerate() {
                        p.regs[*reg as usize] = p.memo[r][id * k + j];
                    }
                }
                if p.state[r][id] & 1 == 0 {
                    continue 'paths;
                }
            }
            if !stage(&p.tx_code, &mut p.regs, state, &self.tables, &frame) {
                continue;
            }
            let read = |v: &Out| match v {
                Out::C(c) => *c,
                Out::R(r) => p.regs[*r as usize],
            };
            let mut slots = [0u32; 4];
            if p.stores.len() > slots.len() {
                continue;
            }
            for (slot, (address, key, _)) in slots.iter_mut().zip(&p.stores) {
                *slot = state.slot(*address, read(key));
                let pinned = state.slots[*slot as usize].pinned || state.pinned.contains(address);
                if pinned && self.defect != Defect::NoInvalidation {
                    continue 'paths;
                }
            }
            let spent = base + p.path.gas;
            let spent = spent - p.path.refund.min(spent / 5);
            let gas_used = spent.max(floor) + u64::from(self.defect == Defect::GasOffByOne);
            // Commit. Settlement order follows ArcHandler: prepay, call, reimburse, reward.
            let account = state.touch(who[0]);
            account.balance -= prepaid;
            account.nonce += 1;
            for (role, v) in &p.writes {
                state.touch(who[usize::from(*role)]).balance = read(v);
            }
            for (slot, (_, _, v)) in slots.iter().zip(&p.stores) {
                state.store(*slot, read(v));
            }
            state.touch(who[0]).balance += U256::from(u128::from(tx.gas_limit - gas_used) * u128::from(PRICE));
            state.touch(self.coinbase).balance += U256::from(u128::from(gas_used) * u128::from(PRICE));
            let at = self.captures.len() as u32;
            self.captures.extend(p.captures.iter().map(|r| p.regs[*r as usize]));
            return Some(Row { program: index, gas_used: gas_used as u32, at });
        }
        None
    }

    /// Maintained interpreter path, which also tries to compile the path it just missed.
    fn interpret(&mut self, tx: &Tx) {
        self.state.flush();
        let traced = self.try_trace(tx);
        let result = outcome(self.state.engine.run(tx.env()));
        let touched = self.state.engine.commit_touched();
        let mut stale = false;
        for (address, keys) in touched {
            if let Some(&id) = self.state.account_ids.get(&address) {
                let info = self.state.engine.db().basic_ref(address).unwrap_or_else(|e| match e {}).unwrap_or_default();
                let account = &mut self.state.accounts[id as usize];
                (account.balance, account.nonce) = (info.balance, info.nonce);
                (account.has_code, account.may_send) = code_kind(self.state.engine.db(), &info);
            }
            stale |= !keys.is_empty() && self.state.pinned.contains(&address);
            for key in keys {
                if let Some(&id) = self.state.slot_ids.get(&(address, key)) {
                    let value = self.state.engine.db().storage_ref(address, key).unwrap_or_else(|e| match e {});
                    let slot = &mut self.state.slots[id as usize];
                    stale |= slot.pinned;
                    slot.value = value;
                }
            }
        }
        if let Some(path) = traced {
            match self.admit(path, tx, &result) {
                Ok(()) => stale = true,
                Err(e) if self.stats.refused.contains(&e) => {}
                Err(e) => self.stats.refused.push(e),
            }
        }
        if stale && self.defect != Defect::NoInvalidation {
            self.new_epoch();
        } else if stale {
            // Defect mode: newly admitted programs still need their first epoch run.
            if self.programs.last().is_some_and(|p| !p.live_epoch) {
                let last = self.programs.len() - 1;
                self.start(last);
            }
        }
        self.stats.interpreted += 1;
        self.rows.push(Row { program: FALLBACK, gas_used: result.gas_used as u32, at: self.outcomes.len() as u32 });
        self.outcomes.push(result);
    }

    fn try_trace(&mut self, tx: &Tx) -> Option<Path> {
        if tx.input.first_chunk::<4>().is_none_or(|s| kinds(*s).is_none()) && !tx.input.is_empty() {
            return None;
        }
        if !tx.value.is_zero() || tx.gas_limit > TX_GAS_CAP {
            return None;
        }
        let target = self.state.engine.db().basic_ref(tx.to).unwrap_or_else(|e| match e {});
        if target.is_none_or(|info| info.is_empty_code_hash()) || self.programs.len() >= MAX_PROGRAMS {
            return None;
        }
        let index = self.entry(Self::key(tx));
        let entry = &mut self.entries[index];
        if entry.programs.len() >= MAX_PATHS || entry.failures >= MAX_FAILURES {
            return None;
        }
        let prepaid = U256::from(u128::from(tx.gas_limit) * u128::from(PRICE));
        let view = Prepaid { db: self.state.engine.db(), sender: tx.from, prepaid };
        match trace(&view, tx.from, tx.to, &tx.input) {
            Ok(path) => Some(path),
            Err(e) => {
                entry.failures += 1;
                if !self.stats.refused.contains(&e) {
                    self.stats.refused.push(e);
                }
                None
            }
        }
    }

    /// Admit a path only if it predicts exactly what the interpreter just produced.
    fn admit(&mut self, path: Path, tx: &Tx, seen: &Outcome) -> Result<(), String> {
        let (base, floor) = intrinsic(&tx.input);
        let spent = base + path.gas;
        let gas = (spent - path.refund.min(spent / 5)).max(floor);
        let status = if path.success { Status::Success } else { Status::Revert };
        if seen.status != status || seen.gas_used != gas {
            return Err(format!("trace predicted {status:?}/{gas} gas, interpreter gave {:?}/{}", seen.status, seen.gas_used));
        }
        // A miss for another reason (gas limit, nonce, funds) retraces a path we already have.
        let at_entry = self.entry(Self::key(tx));
        let entry = &mut self.entries[at_entry];
        if entry.programs.iter().any(|i| {
            let old = &self.programs[*i as usize].path;
            old.gas == path.gas && old.guards == path.guards && old.nodes.iter().map(|n| &n.op).eq(path.nodes.iter().map(|n| &n.op))
        }) {
            entry.failures += 1;
            return Err("path already compiled".into());
        }
        let program = Program::lower(path, &mut self.tables, &mut self.entries[at_entry].hashes)?;
        let index = self.programs.len() as u32;
        // Render the receipt from the traced node values and compare it byte for byte.
        let at = self.captures.len();
        let mut order: Vec<(u32, usize)> = program.captured.iter().map(|(id, i)| (*id, *i)).collect();
        order.sort_by_key(|(_, i)| *i);
        self.captures.extend(order.iter().map(|(id, _)| program.path.nodes[*id as usize].value));
        self.programs.push(program);
        self.rows.push(Row { program: index, gas_used: gas as u32, at: at as u32 });
        let predicted = self.receipt(self.rows.len() - 1, tx);
        self.rows.pop();
        self.captures.truncate(at);
        if predicted != *seen {
            self.programs.pop();
            return Err("trace predicted a different receipt than the interpreter".into());
        }
        let entry = &mut self.entries[at_entry];
        entry.kinds.clone_from(&self.programs[index as usize].path.kinds);
        entry.programs.push(index);
        self.replan = true;
        Ok(())
    }

    fn start(&mut self, index: usize) {
        let p = &mut self.programs[index];
        let frame = Frame { args: &[U256::ZERO; ROLES], who: &[0; ROLES], prepaid: U256::ZERO, pairs: &[], pin: Pin::Slot, ignore_guards: false };
        p.live_epoch = stage(&p.epoch_code, &mut p.regs, &mut self.state, &self.tables, &frame);
    }

    fn new_epoch(&mut self) {
        self.stats.epochs += 1;
        self.epoch += 1;
        self.state.pinned.clear();
        for slot in &mut self.state.slots {
            slot.pinned = false;
        }
        for i in 0..self.programs.len() {
            self.start(i);
        }
    }

    /// One line per compiled path, for `arc-lane compile`.
    pub fn describe(&self) -> Vec<String> {
        self.programs
            .iter()
            .map(|p| {
                let (epoch, account, tx) = p.sizes();
                format!(
                    "| `{}` | {} | {} | {} | {} | {} | {} | {} | {} |",
                    p.path.selector.map_or("(no calldata)".into(), hex::encode),
                    if p.path.success { "success" } else { "revert" },
                    p.path.gas,
                    p.path.steps,
                    epoch,
                    account,
                    tx,
                    p.path.logs.len(),
                    p.path.balances.len() + p.path.stores.len(),
                )
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use revm::primitives::keccak256;

    #[test]
    fn batched_hashes_match_the_scalar_library_at_every_lane_count() {
        for n in 0..40usize {
            let messages: Vec<u8> = (0..64 * n).map(|i| (i * 31 + n) as u8).collect();
            let want: Vec<[u8; 32]> = messages.chunks(64).map(|m| keccak256(m).0).collect();
            assert_eq!(keccak_pairs(&messages), want);
        }
    }

    #[test]
    fn mul_fits_equals_the_safemath_check_it_replaces() {
        let edge = [U256::ZERO, U256::ONE, U256::from(1_000_000_000_000u64), U256::MAX >> 40, (U256::MAX >> 40) + U256::ONE, U256::MAX];
        let mut state = State {
            engine: Engine::new(crate::oracle::original::glue::genesis(true)),
            accounts: Vec::new(),
            account_ids: StdMap::with_hasher(Mix::new()),
            slots: Vec::new(),
            slot_ids: StdMap::with_hasher(Mix::new()),
            pinned: Vec::new(),
            stored: Vec::new(),
            dirty_accounts: Vec::new(),
            dirty_slots: Vec::new(),
        };
        let frame = Frame { args: &[U256::ZERO; ROLES], who: &[0; ROLES], prepaid: U256::ZERO, pairs: &[], pin: Pin::No, ignore_guards: false };
        for a in edge {
            for b in edge {
                let evm = eval(Bin::Eq, eval(Bin::Div, eval(Bin::Mul, a, b), a), b) == U256::ONE;
                assert!(stage(&[Ins::MulFits(0, 1, evm)], &mut [a, b], &mut state, &[], &frame), "{a} * {b}");
                assert!(!stage(&[Ins::MulFits(0, 1, !evm)], &mut [a, b], &mut state, &[], &frame), "{a} * {b}");
            }
        }
    }
}
