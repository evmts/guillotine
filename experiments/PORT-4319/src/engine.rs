//! The tape and the incremental query engine.
//!
//! Recording runs the range once and keeps, for every account and storage slot, the ordered list of
//! writes and the ordered list of steps that read it. A query overlays its edits on that immutable
//! tape and walks forward: a step re-executes only if a value it read is now different, and its own
//! writes wake later readers only where they differ from history. Each step runs at most once per
//! query, in order, so the result equals a full replay of the edited range.
//!
//! Priority fees and withdrawals are commutative credits. Recording them as writes would chain
//! every transaction to its predecessor through the block builder's balance, so they are kept as
//! separate deltas and only a step that really reads that balance depends on them.

use crate::{
    Key, Lite, Node, Outcome, Step, Val, Ver,
    bundle::Bundle,
    config,
    edit::{Edits, StateEdit, TxEdit},
    first_block, reference, schedule,
};
use revm::{
    Context, Database, DatabaseRef, ExecuteEvm, MainBuilder, MainContext, SystemCallEvm,
    context::{Block, Cfg, ContextTr, Transaction, result::{EVMError, HaltReason}},
    database::{CacheDB, EmptyDB},
    handler::{FrameResult, Handler, MainnetContext, MainnetEvm},
    primitives::{Address, B256, HashMap, HashSet, KECCAK_EMPTY, U256},
    state::{AccountInfo, Bytecode, EvmState},
};
use std::{cell::Cell, collections::{BTreeMap, BTreeSet}, convert::Infallible, marker::PhantomData};

/// History of one cell. `writes` and `readers` are in ascending order.
#[derive(Clone, Debug)]
pub struct Track<T> {
    pub initial: T,
    pub writes: Vec<(Ver, T)>,
    pub readers: Vec<Ver>,
    /// Running total of credits up to and including each version (accounts only).
    pub credits: Vec<(Ver, U256)>,
}

impl<T: Copy> Track<T> {
    fn new(initial: T) -> Self {
        Self { initial, writes: Vec::new(), readers: Vec::new(), credits: Vec::new() }
    }

    fn credited_before(&self, v: Ver) -> U256 {
        match self.credits.partition_point(|c| c.0 < v) {
            0 => U256::ZERO,
            n => self.credits[n - 1].1,
        }
    }

    fn credit_at(&self, v: Ver) -> U256 {
        self.credited_before(v + 1) - self.credited_before(v)
    }
}

/// One cell's differences from the tape. A query visits steps in ascending order and only looks
/// forward from the last step it committed, so the newest state is enough: keeping every
/// overridden write would make each lookup scan them all when one hot cell is rewritten.
#[derive(Clone, Debug)]
struct Patch<T> {
    /// Last step that wrote differently, and the (version, value) in force right after it.
    newest: Option<(Ver, (Ver, T))>,
    /// Running total of (credit now - credit then), modulo 2^256.
    credits: Vec<(Ver, U256)>,
}

impl<T> Default for Patch<T> {
    fn default() -> Self {
        Self { newest: None, credits: Vec::new() }
    }
}

impl<T> Patch<T> {
    /// Total credit difference in steps `since..v`.
    fn credit_change(&self, since: Ver, v: Ver) -> U256 {
        let before = |v| match self.credits.partition_point(|c| c.0 < v) {
            0 => U256::ZERO,
            n => self.credits[n - 1].1,
        };
        before(v).wrapping_sub(before(since))
    }
}

/// Latest write before `v`, as (version, value); version 0 stands for the prestate. With a patch,
/// `v` must lie after the patch's newest step.
fn latest<T: Copy>(track: Option<&Track<T>>, patch: Option<&Patch<T>>, v: Ver, default: T) -> (Ver, T) {
    let base = track.map_or((0, default), |t| match t.writes.partition_point(|w| w.0 < v) {
        0 => (0, t.initial),
        n => t.writes[n - 1],
    });
    match patch.and_then(|p| p.newest) {
        Some((at, now)) if base.0 <= at => now,
        _ => base,
    }
}

#[derive(Clone, Debug, Default)]
pub struct Overlay {
    infos: HashMap<Address, Patch<Option<Lite>>>,
    slots: HashMap<(Address, U256), Patch<U256>>,
    codes: HashMap<B256, Bytecode>,
    /// Slots that hold no value anywhere on the tape, by account.
    added: HashMap<Address, Vec<U256>>,
}

impl Overlay {
    pub fn keys(&self) -> impl Iterator<Item = Key> + '_ {
        self.infos.keys().map(|a| Key::Info(*a)).chain(self.slots.keys().map(|(a, k)| Key::Slot(*a, *k)))
    }
}

pub struct Tape {
    pub bundle: Bundle,
    pub nodes: Vec<Node>,
    pub prestate: Vec<(Key, Val)>,
    pub outcomes: Vec<Outcome>,
    pub infos: HashMap<Address, Track<Option<Lite>>>,
    pub slots: HashMap<(Address, U256), Track<U256>>,
    slots_of: HashMap<Address, Vec<U256>>,
    reads: Vec<Box<[Key]>>,
    writes: Vec<Box<[Key]>>,
    codes: HashMap<B256, Bytecode>,
}

#[derive(Debug)]
pub struct Answer {
    pub overlay: Overlay,
    /// Results of re-executed steps; every other step kept its recorded result.
    pub outcomes: BTreeMap<Ver, Outcome>,
    pub executed: usize,
    /// Steps woken but proven unaffected by comparing their inputs.
    pub skipped: usize,
}

impl Answer {
    /// Steps whose receipt differs from history, with the old and new result.
    pub fn changed<'a>(&'a self, tape: &'a Tape) -> impl Iterator<Item = (Ver, Outcome, Outcome)> + 'a {
        self.outcomes.iter().map(|(v, new)| (*v, tape.outcomes[*v as usize], *new)).filter(|(_, old, new)| old != new)
    }

    /// Cells whose value at the end of the range differs from history.
    pub fn state_diff(&self, tape: &Tape) -> Vec<(Key, Val, Val)> {
        let mut diff: Vec<_> = self
            .overlay
            .keys()
            .map(|k| (k, tape.value(None, k, Ver::MAX), tape.value(Some(&self.overlay), k, Ver::MAX)))
            .filter(|(_, old, new)| old != new)
            .collect();
        diff.sort_unstable_by_key(|d| d.0);
        diff
    }
}

type Evm<DB> = MainnetEvm<MainnetContext<DB>>;

/// Mainnet rules, except that the priority fee is reported instead of written to the builder.
struct FeeLane<DB> {
    fee: Cell<U256>,
    db: PhantomData<DB>,
}

impl<DB: Database> Handler for FeeLane<DB>
where
    EVMError<DB::Error>: revm::handler::EvmTrError<Evm<DB>>,
{
    type Evm = Evm<DB>;
    type Error = EVMError<DB::Error>;
    type HaltReason = HaltReason;

    fn reward_beneficiary(&self, evm: &mut Evm<DB>, result: &mut FrameResult) -> Result<(), Self::Error> {
        let base = evm.ctx.block().basefee() as u128;
        let tip = evm.ctx.tx().effective_gas_price(base).saturating_sub(base);
        let gas = result.gas();
        let used = gas.used().saturating_sub(gas.reservoir());
        debug_assert!(!evm.ctx.cfg().is_fee_charge_disabled());
        self.fee.set(U256::from(tip * used as u128));
        Ok(())
    }
}

fn build<DB: Database>(db: DB, bundle: &Bundle, edits: &Edits) -> Evm<DB> {
    Context::mainnet()
        .with_db(db)
        .with_cfg(config(bundle.chain_id, edits))
        .with_block(first_block(bundle))
        .build_mainnet()
}

/// Executes a system call or transaction and returns its result, touched state and priority fee.
fn execute<DB: Database<Error = Infallible>>(
    evm: &mut Evm<DB>,
    bundle: &Bundle,
    node: &Node,
    edit: Option<&TxEdit>,
) -> (Outcome, EvmState, U256) {
    let block = &bundle.blocks[node.block];
    if evm.ctx.block.number != block.env.number {
        evm.ctx.block = block.env.clone();
    }
    match &node.step {
        Step::System { to, data } => {
            let done = evm.system_call(*to, data.clone()).expect("system calls cannot fail on an in-memory tape");
            (Outcome::from_result(&done.result), done.state, U256::ZERO)
        }
        Step::Tx { index } => {
            let mut tx = block.txs[*index].env.clone();
            match edit {
                Some(TxEdit::Drop) => return (Outcome::DROPPED, EvmState::default(), U256::ZERO),
                Some(TxEdit::Input(data)) => tx.data = data.clone(),
                None => {}
            }
            evm.ctx.tx = tx;
            let mut lane = FeeLane { fee: Cell::default(), db: PhantomData };
            let result = lane.run(evm);
            let state = evm.finalize();
            match result {
                Ok(result) => (Outcome::from_result(&result), state, lane.fee.get()),
                Err(_) => (Outcome::INVALID, EvmState::default(), U256::ZERO),
            }
        }
        Step::Edit | Step::Withdrawals(_) => (Outcome::DROPPED, EvmState::default(), U256::ZERO),
    }
}

/// Reduces touched state to the cells whose value really changed. `old` reads the state before.
fn effects(
    state: EvmState,
    codes: &mut HashMap<B256, Bytecode>,
    old: impl Fn(Key) -> Val,
    storage_is_empty: impl Fn(Address) -> bool,
) -> Result<Vec<(Key, Val)>, String> {
    let mut out = Vec::new();
    for (address, account) in state {
        if !account.is_touched() {
            continue;
        }
        let gone = account.is_selfdestructed();
        if (account.is_created() || gone) && !storage_is_empty(address) {
            return Err(format!("{address}: account with existing storage was created or destroyed"));
        }
        let info = if gone { None } else { Lite::from_info(&account.info) };
        if old(Key::Info(address)) != Val::Info(info) {
            out.push((Key::Info(address), Val::Info(info)));
            if let (Some(info), Some(code)) = (info, account.info.code) {
                codes.entry(info.code_hash).or_insert(code);
            }
        }
        if !gone {
            for (slot, val) in account.storage.iter().filter(|(_, v)| v.is_changed()) {
                out.push((Key::Slot(address, *slot), Val::Slot(val.present_value)));
            }
        }
    }
    Ok(out)
}

/// Database used while recording: the live state plus a log of what the current step read.
struct Live {
    infos: HashMap<Address, Option<Lite>>,
    slots: HashMap<(Address, U256), U256>,
    codes: HashMap<B256, Bytecode>,
    hashes: HashMap<u64, B256>,
    reads: HashSet<Key>,
}

fn to_info(lite: Option<Lite>, code: impl FnOnce(B256) -> Bytecode) -> Option<AccountInfo> {
    lite.map(|l| AccountInfo {
        balance: l.balance,
        nonce: l.nonce,
        code_hash: l.code_hash,
        code: Some(if l.code_hash == KECCAK_EMPTY { Bytecode::default() } else { code(l.code_hash) }),
        account_id: None,
    })
}

fn block_hash(hashes: &HashMap<u64, B256>, number: u64) -> B256 {
    let missing = || EmptyDB::default().block_hash_ref(number).unwrap_or_default();
    hashes.get(&number).copied().unwrap_or_else(missing)
}

impl Database for Live {
    type Error = Infallible;

    fn basic(&mut self, address: Address) -> Result<Option<AccountInfo>, Infallible> {
        self.reads.insert(Key::Info(address));
        let lite = self.infos.get(&address).copied().flatten();
        Ok(to_info(lite, |h| self.codes[&h].clone()))
    }

    fn code_by_hash(&mut self, hash: B256) -> Result<Bytecode, Infallible> {
        Ok(self.codes[&hash].clone())
    }

    fn storage(&mut self, address: Address, slot: U256) -> Result<U256, Infallible> {
        self.reads.insert(Key::Slot(address, slot));
        Ok(self.slots.get(&(address, slot)).copied().unwrap_or_default())
    }

    fn block_hash(&mut self, number: u64) -> Result<B256, Infallible> {
        Ok(block_hash(&self.hashes, number))
    }
}

/// The state seen by step `at` under a query.
pub struct View<'a> {
    tape: &'a Tape,
    overlay: Overlay,
    at: Ver,
}

impl View<'_> {
    fn code(&self, hash: B256) -> Bytecode {
        self.overlay.codes.get(&hash).unwrap_or_else(|| &self.tape.codes[&hash]).clone()
    }
}

impl DatabaseRef for View<'_> {
    type Error = Infallible;

    fn basic_ref(&self, address: Address) -> Result<Option<AccountInfo>, Infallible> {
        Ok(to_info(self.tape.info(Some(&self.overlay), address, self.at), |h| self.code(h)))
    }

    fn code_by_hash_ref(&self, hash: B256) -> Result<Bytecode, Infallible> {
        Ok(self.code(hash))
    }

    fn storage_ref(&self, address: Address, slot: U256) -> Result<U256, Infallible> {
        Ok(self.tape.slot(Some(&self.overlay), (address, slot), self.at))
    }

    fn block_hash_ref(&self, number: u64) -> Result<B256, Infallible> {
        Ok(block_hash(&self.tape.bundle.hashes, number))
    }
}

impl Database for View<'_> {
    type Error = Infallible;

    fn basic(&mut self, address: Address) -> Result<Option<AccountInfo>, Infallible> {
        self.basic_ref(address)
    }

    fn code_by_hash(&mut self, hash: B256) -> Result<Bytecode, Infallible> {
        self.code_by_hash_ref(hash)
    }

    fn storage(&mut self, address: Address, slot: U256) -> Result<U256, Infallible> {
        self.storage_ref(address, slot)
    }

    fn block_hash(&mut self, number: u64) -> Result<B256, Infallible> {
        self.block_hash_ref(number)
    }
}

impl Tape {
    pub fn record(bundle: Bundle) -> Result<Self, String> {
        let nodes = schedule(&bundle);
        let prestate = reference::discover(&bundle, &nodes);
        Self::record_from(bundle, nodes, prestate)
    }

    /// Records with a known prestate; this is the one full replay a session pays for.
    pub fn record_from(bundle: Bundle, nodes: Vec<Node>, prestate: Vec<(Key, Val)>) -> Result<Self, String> {
        let mut infos: HashMap<Address, Track<Option<Lite>>> = HashMap::default();
        let mut slots: HashMap<(Address, U256), Track<U256>> = HashMap::default();
        let mut slots_of: HashMap<Address, Vec<U256>> = HashMap::default();
        let mut live = Live {
            infos: HashMap::default(),
            slots: HashMap::default(),
            codes: bundle.codes.clone(),
            hashes: bundle.hashes.clone(),
            reads: HashSet::default(),
        };
        for &(key, val) in &prestate {
            match (key, val) {
                (Key::Info(a), Val::Info(info)) => {
                    infos.insert(a, Track::new(info));
                    live.infos.insert(a, info);
                }
                (Key::Slot(a, k), Val::Slot(val)) => {
                    slots.insert((a, k), Track::new(val));
                    slots_of.entry(a).or_default().push(k);
                    live.slots.insert((a, k), val);
                }
                _ => return Err("prestate entry has the wrong type".into()),
            }
        }

        let edits = Edits::default();
        let mut evm = build(live, &bundle, &edits);
        let mut outcomes = Vec::with_capacity(nodes.len());
        let (mut reads, mut writes) = (Vec::with_capacity(nodes.len()), Vec::with_capacity(nodes.len()));
        for (v, node) in nodes.iter().enumerate() {
            let v = v as Ver;
            let (outcome, state, fee) = execute(&mut evm, &bundle, node, None);
            outcomes.push(outcome);
            let live = evm.ctx.db_mut();
            let mut codes = std::mem::take(&mut live.codes);
            let made = effects(
                state,
                &mut codes,
                |key| match key {
                    Key::Info(a) => Val::Info(live.infos.get(&a).copied().flatten()),
                    Key::Slot(a, k) => Val::Slot(live.slots.get(&(a, k)).copied().unwrap_or_default()),
                },
                |a| slots_of.get(&a).is_none_or(|ks| ks.iter().all(|k| live.slots.get(&(a, *k)).is_none_or(|v| v.is_zero()))),
            )?;
            live.codes = codes;
            for &key in &live.reads {
                match key {
                    Key::Info(a) => infos.entry(a).or_insert_with(|| Track::new(None)).readers.push(v),
                    Key::Slot(a, k) => slots.entry((a, k)).or_insert_with(|| Track::new(U256::ZERO)).readers.push(v),
                }
            }
            reads.push(live.reads.drain().collect());
            writes.push(made.iter().map(|w| w.0).collect());
            for (key, val) in made {
                match (key, val) {
                    (Key::Info(a), Val::Info(info)) => {
                        infos.entry(a).or_insert_with(|| Track::new(None)).writes.push((v, info));
                        live.infos.insert(a, info);
                    }
                    (Key::Slot(a, k), Val::Slot(val)) => {
                        let track = slots.entry((a, k)).or_insert_with(|| Track::new(U256::ZERO));
                        if track.writes.is_empty() && track.initial.is_zero() {
                            slots_of.entry(a).or_default().push(k);
                        }
                        track.writes.push((v, val));
                        live.slots.insert((a, k), val);
                    }
                    _ => unreachable!("effects pairs keys with matching values"),
                }
            }
            for (to, wei) in credits(&bundle, node, fee).into_iter().filter(|c| !c.1.is_zero()) {
                let track = infos.entry(to).or_insert_with(|| Track::new(None));
                let total = track.credits.last().map_or(U256::ZERO, |c| c.1) + wei;
                track.credits.push((v, total));
                let info = live.infos.entry(to).or_insert(None);
                let mut lite = info.unwrap_or(Lite::EMPTY);
                lite.balance += wei;
                *info = lite.normalize();
            }
        }
        let codes = std::mem::take(&mut evm.ctx.db_mut().codes);
        drop(evm);
        Ok(Self { bundle, nodes, prestate, outcomes, infos, slots, slots_of, reads, writes, codes })
    }

    fn info(&self, overlay: Option<&Overlay>, address: Address, v: Ver) -> Option<Lite> {
        let track = self.infos.get(&address);
        let patch = overlay.and_then(|o| o.infos.get(&address));
        let (since, lite) = latest(track, patch, v, None);
        let mut sum = track.map_or(U256::ZERO, |t| t.credited_before(v) - t.credited_before(since));
        if let Some(patch) = patch {
            sum = sum.wrapping_add(patch.credit_change(since, v));
        }
        if sum.is_zero() {
            return lite;
        }
        let mut lite = lite.unwrap_or(Lite::EMPTY);
        lite.balance += sum;
        lite.normalize()
    }

    fn slot(&self, overlay: Option<&Overlay>, key: (Address, U256), v: Ver) -> U256 {
        latest(self.slots.get(&key), overlay.and_then(|o| o.slots.get(&key)), v, U256::ZERO).1
    }

    /// Value of a cell just before step `v`; `Ver::MAX` gives the value after the whole range.
    pub fn value(&self, overlay: Option<&Overlay>, key: Key, v: Ver) -> Val {
        match key {
            Key::Info(a) => Val::Info(self.info(overlay, a, v)),
            Key::Slot(a, k) => Val::Slot(self.slot(overlay, (a, k), v)),
        }
    }

    pub fn keys(&self) -> impl Iterator<Item = Key> + '_ {
        self.infos.keys().map(|a| Key::Info(*a)).chain(self.slots.keys().map(|(a, k)| Key::Slot(*a, *k)))
    }

    pub fn label(&self, v: Ver) -> String {
        let node = &self.nodes[v as usize];
        let number = self.bundle.blocks[node.block].number;
        match &node.step {
            Step::Tx { index } => format!("block {number} tx {index}"),
            step => format!("block {number} {}", if matches!(step, Step::System { .. }) { "system call" } else { "state" }),
        }
    }

    /// Steps that must run whatever their inputs are, because the edit names them directly.
    fn named(&self, edits: &Edits) -> BTreeSet<Ver> {
        let wanted = |node: &Node| match node.step {
            Step::Edit => edits.state.iter().any(|(at, _)| *at == node.block),
            Step::Tx { index } => !edits.gas.is_empty() || edits.txs.contains_key(&(node.block, index)),
            Step::System { .. } => !edits.gas.is_empty(),
            Step::Withdrawals(_) => false,
        };
        (0..self.nodes.len()).filter(|v| wanted(&self.nodes[*v])).map(|v| v as Ver).collect()
    }

    /// Adds later readers of `key` that would now see a different value written at or before `v`.
    fn wake(&self, overlay: &Overlay, key: Key, v: Ver, dirty: &mut BTreeSet<Ver>) {
        if self.value(None, key, v + 1) == self.value(Some(overlay), key, v + 1) {
            return;
        }
        fn span<T>(track: Option<&Track<T>>, v: Ver) -> &[Ver] {
            let Some(track) = track else { return &[] };
            // The next recorded writer replaces the value, so readers behind it are its concern.
            let next = track.writes.get(track.writes.partition_point(|w| w.0 <= v)).map_or(Ver::MAX, |w| w.0);
            let from = track.readers.partition_point(|r| *r <= v);
            let to = track.readers.partition_point(|r| *r <= next);
            &track.readers[from..to]
        }
        dirty.extend(match key {
            Key::Info(a) => span(self.infos.get(&a), v),
            Key::Slot(a, k) => span(self.slots.get(&(a, k)), v),
        });
    }

    /// Records what step `v` now writes and wakes whoever sees the difference.
    fn commit(&self, overlay: &mut Overlay, v: Ver, new: Vec<(Key, Val)>, credited: Vec<(Address, U256)>, dirty: &mut BTreeSet<Ver>) {
        let mut touched: BTreeMap<Key, Option<Val>> = self.writes[v as usize].iter().map(|k| (*k, None)).collect();
        touched.extend(new.into_iter().map(|(key, val)| (key, Some(val))));
        for (key, val) in &touched {
            match (*key, *val) {
                (Key::Info(a), val) => {
                    let patch = overlay.infos.entry(a).or_default();
                    let now = match val {
                        Some(Val::Info(info)) => (v, info),
                        _ => latest(self.infos.get(&a), Some(patch), v, None),
                    };
                    patch.newest = Some((v, now));
                }
                (Key::Slot(a, k), val) => {
                    let track = self.slots.get(&(a, k));
                    let patch = overlay.slots.entry((a, k)).or_default();
                    if patch.newest.is_none() && track.is_none_or(|t| t.writes.is_empty() && t.initial.is_zero()) {
                        overlay.added.entry(a).or_default().push(k);
                    }
                    let now = match val {
                        Some(Val::Slot(val)) => (v, val),
                        _ => latest(track, Some(patch), v, U256::ZERO),
                    };
                    patch.newest = Some((v, now));
                }
            }
        }
        for (to, wei) in credited {
            let then = self.infos.get(&to).map_or(U256::ZERO, |t| t.credit_at(v));
            if then != wei {
                let credits = &mut overlay.infos.entry(to).or_default().credits;
                let total = credits.last().map_or(U256::ZERO, |c| c.1);
                credits.push((v, total.wrapping_add(wei).wrapping_sub(then)));
                touched.entry(Key::Info(to)).or_insert(None);
            }
        }
        for key in touched.into_keys() {
            self.wake(overlay, key, v, dirty);
        }
    }

    fn state_edits(&self, view: &View<'_>, edits: &Edits, block: usize) -> Vec<(Key, Val)> {
        let mut new: BTreeMap<Key, Val> = BTreeMap::new();
        for (_, edit) in edits.state.iter().filter(|(at, _)| *at == block) {
            let (address, slot) = match *edit {
                StateEdit::Slot(a, k, v) => (a, Some((k, v))),
                StateEdit::Balance(a, _) | StateEdit::Code(a, _) => (a, None),
            };
            if let Some((k, v)) = slot {
                new.insert(Key::Slot(address, k), Val::Slot(v));
                continue;
            }
            let key = Key::Info(address);
            let Val::Info(info) = new.get(&key).copied().unwrap_or_else(|| self.value(Some(&view.overlay), key, view.at))
            else { unreachable!("account keys hold account values") };
            let mut lite = info.unwrap_or(Lite::EMPTY);
            match *edit {
                StateEdit::Balance(_, wei) => lite.balance = wei,
                StateEdit::Code(_, hash) => lite.code_hash = hash,
                StateEdit::Slot(..) => {}
            }
            new.insert(key, Val::Info(lite.normalize()));
        }
        new.into_iter().collect()
    }

    pub fn query(&self, edits: &Edits) -> Result<Answer, String> {
        let overlay = Overlay { codes: edits.codes.clone(), ..Overlay::default() };
        let mut evm = build(View { tape: self, overlay, at: 0 }, &self.bundle, edits);
        let named = self.named(edits);
        let mut dirty = named.clone();
        let mut outcomes = BTreeMap::new();
        let (mut executed, mut skipped) = (0, 0);
        while let Some(v) = dirty.pop_first() {
            let node = &self.nodes[v as usize];
            evm.ctx.db_mut().at = v;
            if !named.contains(&v) {
                let view = evm.ctx.db_ref();
                let same = |k: &Key| self.value(None, *k, v) == self.value(Some(&view.overlay), *k, v);
                if self.reads[v as usize].iter().all(same) {
                    skipped += 1;
                    continue;
                }
            }
            if matches!(node.step, Step::Edit) {
                let new = self.state_edits(evm.ctx.db_ref(), edits, node.block);
                self.commit(&mut evm.ctx.db_mut().overlay, v, new, Vec::new(), &mut dirty);
                continue;
            }
            let edit = match node.step {
                Step::Tx { index } => edits.txs.get(&(node.block, index)),
                _ => None,
            };
            let (outcome, state, fee) = execute(&mut evm, &self.bundle, node, edit);
            executed += 1;
            outcomes.insert(v, outcome);
            let view = evm.ctx.db_mut();
            let mut codes = std::mem::take(&mut view.overlay.codes);
            let new = effects(
                state,
                &mut codes,
                |key| self.value(Some(&view.overlay), key, v),
                |a| self.storage_is_empty(&view.overlay, a, v),
            )?;
            view.overlay.codes = codes;
            self.commit(&mut view.overlay, v, new, credits(&self.bundle, node, fee), &mut dirty);
        }
        let overlay = std::mem::take(&mut evm.ctx.db_mut().overlay);
        Ok(Answer { overlay, outcomes, executed, skipped })
    }

    fn storage_is_empty(&self, overlay: &Overlay, address: Address, v: Ver) -> bool {
        let known = self.slots_of.get(&address).into_iter().flatten().copied();
        let added = overlay.added.get(&address).into_iter().flatten().copied();
        known.chain(added).all(|k| self.slot(Some(overlay), (address, k), v).is_zero())
    }

    /// First step whose inputs the edits can touch: where a checkpointing serial replay may start.
    pub fn first_affected(&self, edits: &Edits) -> Ver {
        let mut first = self.named(edits).into_iter().filter(|v| !matches!(self.nodes[*v as usize].step, Step::Edit)).min();
        for (block, edit) in &edits.state {
            let at = self.nodes.iter().position(|n| n.block == *block).unwrap_or(0) as Ver;
            let readers = match edit {
                StateEdit::Slot(a, k, _) => self.slots.get(&(*a, *k)).map(|t| &t.readers),
                StateEdit::Balance(a, _) | StateEdit::Code(a, _) => self.infos.get(a).map(|t| &t.readers),
            };
            let reader = readers.and_then(|r| r.get(r.partition_point(|r| *r < at)).copied());
            first = first.into_iter().chain(reader).min();
        }
        first.unwrap_or(self.nodes.len() as Ver)
    }

    /// Best conventional improvement: resume the stock serial replay from an ideal checkpoint placed
    /// exactly at the first affected step. Lookups fall through to the tape, so opening it is free.
    pub fn suffix_replay(&self, edits: &Edits) -> (Ver, Vec<Outcome>) {
        let first = self.first_affected(edits);
        let mut view = View { tape: self, overlay: Overlay { codes: edits.codes.clone(), ..Overlay::default() }, at: 0 };
        let mut dirty = BTreeSet::new();
        for (v, node) in self.nodes.iter().enumerate().take(first as usize) {
            if matches!(node.step, Step::Edit) && edits.state.iter().any(|(at, _)| *at == node.block) {
                view.at = v as Ver;
                let new = self.state_edits(&view, edits, node.block);
                self.commit(&mut view.overlay, v as Ver, new, Vec::new(), &mut dirty);
            }
        }
        view.at = first;
        let db = reference::StateClear(CacheDB::new(view));
        let (outcomes, _) = reference::run(&self.bundle, &self.nodes, first as usize, edits, db, |_, _| {});
        (first, outcomes)
    }
}

fn credits(bundle: &Bundle, node: &Node, fee: U256) -> Vec<(Address, U256)> {
    match &node.step {
        Step::Withdrawals(list) => list.clone(),
        // Zero is reported too: a query must see that a recorded fee is no longer paid.
        Step::Tx { .. } => vec![(bundle.blocks[node.block].env.beneficiary, fee)],
        _ => Vec::new(),
    }
}
