//! Today's algorithm, used as the oracle and as the timing baseline: a serial replay on stock
//! `MainnetEvm` and `CacheDB`, sharing no state-tracking code with `engine`.

use crate::{
    Key, Lite, Node, Outcome, Step, Val,
    bundle::Bundle,
    config,
    edit::{Edits, StateEdit, TxEdit},
    first_block,
};
use revm::{
    Database, DatabaseCommit, DatabaseRef, ExecuteCommitEvm, MainBuilder, MainContext, SystemCallCommitEvm,
    context::{Context, ContextTr},
    database::{AccountState, CacheDB, EmptyDB},
    primitives::{Address, AddressMap, B256, HashMap, KECCAK_EMPTY, U256},
    state::{Account, AccountInfo, Bytecode},
};

/// `CacheDB` that reads an empty account as absent (EIP-161), as the shipped runner does.
pub struct StateClear<D>(pub CacheDB<D>);

impl<D: DatabaseRef> Database for StateClear<D> {
    type Error = D::Error;

    fn basic(&mut self, address: Address) -> Result<Option<AccountInfo>, D::Error> {
        Ok(self.0.basic(address)?.filter(|info| !info.is_empty()))
    }

    fn code_by_hash(&mut self, hash: B256) -> Result<Bytecode, D::Error> {
        self.0.code_by_hash(hash)
    }

    fn storage(&mut self, address: Address, slot: U256) -> Result<U256, D::Error> {
        self.0.storage(address, slot)
    }

    fn block_hash(&mut self, number: u64) -> Result<B256, D::Error> {
        self.0.block_hash(number)
    }
}

impl<D> DatabaseCommit for StateClear<D> {
    fn commit(&mut self, changes: AddressMap<Account>) {
        self.0.commit(changes)
    }
}

fn revive<D: DatabaseRef>(db: &mut CacheDB<D>, address: Address, f: impl FnOnce(&mut AccountInfo))
where
    D::Error: std::fmt::Debug,
{
    let account = db.load_account(address).expect("load account");
    f(&mut account.info);
    // `CacheDB::load_account` marks an unknown account as not existing, which would hide the edit.
    if account.account_state == AccountState::NotExisting && !account.info.is_empty() {
        account.account_state = AccountState::StorageCleared;
    }
}

fn plant<D: DatabaseRef>(db: &mut CacheDB<D>, codes: &HashMap<B256, Bytecode>, key: Key, val: Val)
where
    D::Error: std::fmt::Debug,
{
    match (key, val) {
        (Key::Info(a), Val::Info(Some(l))) => {
            let code = (l.code_hash != KECCAK_EMPTY).then(|| codes[&l.code_hash].clone());
            let info = AccountInfo { balance: l.balance, nonce: l.nonce, code_hash: l.code_hash, code, account_id: None };
            db.insert_account_info(a, info);
        }
        (Key::Slot(a, k), Val::Slot(v)) if !v.is_zero() => db.insert_account_storage(a, k, v).expect("insert slot"),
        _ => {}
    }
}

fn state_edit<D: DatabaseRef>(db: &mut CacheDB<D>, edits: &Edits, edit: &StateEdit)
where
    D::Error: std::fmt::Debug,
{
    match *edit {
        StateEdit::Slot(a, k, v) => db.insert_account_storage(a, k, v).expect("insert slot"),
        StateEdit::Balance(a, v) => revive(db, a, |info| info.balance = v),
        StateEdit::Code(a, h) => revive(db, a, |info| {
            info.code_hash = h;
            info.code = Some(edits.codes.get(&h).cloned().unwrap_or_default());
        }),
    }
}

/// Runs `nodes[from..]` serially on `db`. `before` runs ahead of every node.
pub fn run<D: DatabaseRef>(
    bundle: &Bundle,
    nodes: &[Node],
    from: usize,
    edits: &Edits,
    db: StateClear<D>,
    mut before: impl FnMut(&mut CacheDB<D>, &Node),
) -> (Vec<Outcome>, StateClear<D>)
where
    D::Error: std::fmt::Debug + std::error::Error + Send + Sync + 'static,
{
    let mut evm = Context::mainnet()
        .with_db(db)
        .with_cfg(config(bundle.chain_id, edits))
        .with_block(first_block(bundle))
        .build_mainnet();
    let mut outcomes = Vec::with_capacity(nodes.len() - from);
    let mut current = usize::MAX;
    for node in &nodes[from..] {
        let block = &bundle.blocks[node.block];
        if current != node.block {
            current = node.block;
            evm.ctx.block = block.env.clone();
        }
        before(&mut evm.ctx.db_mut().0, node);
        outcomes.push(match &node.step {
            Step::Edit => {
                for (_, edit) in edits.state.iter().filter(|(at, _)| *at == node.block) {
                    state_edit(&mut evm.ctx.db_mut().0, edits, edit);
                }
                Outcome::DROPPED
            }
            Step::System { to, data } => {
                let result = evm.system_call_commit(*to, data.clone()).expect("system call");
                Outcome::from_result(&result)
            }
            Step::Tx { index } => {
                let mut tx = block.txs[*index].env.clone();
                match edits.txs.get(&(node.block, *index)) {
                    Some(TxEdit::Drop) => {
                        outcomes.push(Outcome::DROPPED);
                        continue;
                    }
                    Some(TxEdit::Input(data)) => tx.data = data.clone(),
                    None => {}
                }
                evm.transact_commit(tx).map_or(Outcome::INVALID, |r| Outcome::from_result(&r))
            }
            Step::Withdrawals(credits) => {
                for &(to, wei) in credits {
                    revive(&mut evm.ctx.db_mut().0, to, |info| info.balance = info.balance.saturating_add(wei));
                }
                Outcome::DROPPED
            }
        });
    }
    (outcomes, evm.ctx.journaled_state.database)
}

/// The database before the first block.
pub fn genesis(bundle: &Bundle, prestate: &[(Key, Val)]) -> StateClear<EmptyDB> {
    let mut db = CacheDB::new(EmptyDB::default());
    for (number, hash) in &bundle.hashes {
        db.cache.block_hashes.insert(U256::from(*number), *hash);
    }
    for (key, val) in prestate {
        plant(&mut db, &bundle.codes, *key, *val);
    }
    StateClear(db)
}

/// Finds which prestate entries existed before the first block, using the shipped runner's rule:
/// an entry first seen later is prestate only if the replay itself has not produced it by then.
pub fn discover(bundle: &Bundle, nodes: &[Node]) -> Vec<(Key, Val)> {
    let mut prestate: Vec<(Key, Val)> = Vec::new();
    let mut later: HashMap<(usize, usize), Vec<(Key, Val)>> = HashMap::default();
    for seed in &bundle.seeds {
        if matches!(seed.val, Val::Info(None)) || seed.val == Val::Slot(U256::ZERO) {
            continue;
        }
        if seed.at_start {
            prestate.push((seed.key, seed.val));
        } else {
            later.entry(seed.first).or_default().push((seed.key, seed.val));
        }
    }
    if later.is_empty() {
        return prestate;
    }
    let db = genesis(bundle, &prestate);
    run(bundle, nodes, 0, &Edits::default(), db, |db, node| {
        let Step::Tx { index } = node.step else { return };
        for &(key, val) in later.get(&(node.block, index)).into_iter().flatten() {
            let unknown = match key {
                Key::Info(a) => !db.cache.accounts.contains_key(&a),
                Key::Slot(a, k) => {
                    db.cache.accounts.get(&a).and_then(|a| a.storage.get(&k)).is_none_or(|v| v.is_zero())
                }
            };
            if unknown {
                plant(db, &bundle.codes, key, val);
                prestate.push((key, val));
            }
        }
    });
    prestate
}

/// Every non-default cell held by a finished replay.
pub fn state<D>(db: &StateClear<D>) -> HashMap<Key, Val> {
    let mut out = HashMap::default();
    for (address, account) in &db.0.cache.accounts {
        if account.account_state != AccountState::NotExisting {
            if let Some(info) = Lite::from_info(&account.info) {
                out.insert(Key::Info(*address), Val::Info(Some(info)));
            }
        }
        for (slot, val) in account.storage.iter().filter(|(_, v)| !v.is_zero()) {
            out.insert(Key::Slot(*address, *slot), Val::Slot(*val));
        }
    }
    out
}
