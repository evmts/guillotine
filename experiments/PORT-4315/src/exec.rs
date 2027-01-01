//! Runs steps on LEVM three ways: one at a time while recording, all at once against a ledger, and
//! on one long-lived database like the existing runner.
use crate::{
    format::{Addr, Blob, Bundle, Fixed, Kind, LEDGER_SCHEMA, Ledger, Result, Step, Word, Writes, schedule},
    world::{View, World, empty, uint, word},
};
use bytes::Bytes;
use ethrex_common::{
    Address, H256, U256,
    constants::SYSTEM_ADDRESS,
    types::{
        AuthorizationTuple, BlockHeader, EIP1559Transaction, EIP2930Transaction,
        EIP4844Transaction, EIP7702Transaction, LegacyTransaction, Transaction, TxKind, Withdrawal,
    },
};
use ethrex_crypto::NativeCrypto;
use ethrex_levm::{account::AccountStatus, db::gen_db::GeneralizedDatabase, vm::VMType};
use ethrex_vm::backends::levm::{LEVM, generic_system_contract_levm};
use std::{
    collections::HashSet,
    sync::{Arc, Mutex, atomic::{AtomicUsize, Ordering}},
    time::{Duration, Instant},
};

const WITHDRAWAL_QUEUE: &str = "0x00000961ef480eb55e80d19ad83579a64c007002";
const CONSOLIDATION_QUEUE: &str = "0x0000bbddc7ce488642fb579f8b00f3a590007251";

struct Prepared {
    header: BlockHeader,
    transactions: Vec<(Address, Transaction)>,
    withdrawals: Vec<Withdrawal>,
}

/// A bundle converted to LEVM's types once, before any timing.
pub struct Chain {
    blocks: Vec<Prepared>,
    pub steps: Vec<(usize, Kind)>,
    queues: [Address; 2],
}

fn transaction(tx: &crate::format::Tx) -> Result<Transaction> {
    let recipient = tx.target()?.map(|to| Address::from(to.0));
    let to = recipient.map_or(TxKind::Create, TxKind::Call);
    let called = recipient.ok_or("this transaction type needs a recipient");
    let small = |value: Word| u64::try_from(uint(value)).map_err(|err| format!("fee: {err}"));
    let (value, data, nonce) = (uint(tx.value), Bytes::copy_from_slice(&tx.input.0), tx.nonce);
    let access_list = tx
        .access_list
        .iter()
        .map(|entry| {
            let keys = entry.storage_keys.iter().map(|key| H256(key.0)).collect();
            (Address::from(entry.address.0), keys)
        })
        .collect();
    let (max, tip) = (small(tx.max_fee_per_gas), small(tx.max_priority_fee_per_gas));
    Ok(match tx.r#type {
        0 => Transaction::LegacyTransaction(LegacyTransaction {
            nonce, to, value, data,
            gas_price: uint(tx.gas_price),
            gas: tx.gas,
            ..Default::default()
        }),
        1 => Transaction::EIP2930Transaction(EIP2930Transaction {
            chain_id: 1, nonce, to, value, data, access_list,
            gas_price: uint(tx.gas_price),
            gas_limit: tx.gas,
            ..Default::default()
        }),
        2 => Transaction::EIP1559Transaction(EIP1559Transaction {
            chain_id: 1, nonce, to, value, data, access_list,
            max_fee_per_gas: max?,
            max_priority_fee_per_gas: tip?,
            gas_limit: tx.gas,
            ..Default::default()
        }),
        3 => Transaction::EIP4844Transaction(EIP4844Transaction {
            chain_id: 1, nonce, value, data, access_list,
            to: called?,
            max_fee_per_gas: max?,
            max_priority_fee_per_gas: tip?,
            gas: tx.gas,
            max_fee_per_blob_gas: uint(tx.max_fee_per_blob_gas),
            blob_versioned_hashes: tx.blob_versioned_hashes.iter().map(|hash| H256(hash.0)).collect(),
            ..Default::default()
        }),
        4 => Transaction::EIP7702Transaction(EIP7702Transaction {
            chain_id: 1, nonce, value, data, access_list,
            to: called?,
            max_fee_per_gas: max?,
            max_priority_fee_per_gas: tip?,
            gas_limit: tx.gas,
            authorization_list: tx
                .authorization_list
                .iter()
                .map(|auth| AuthorizationTuple {
                    chain_id: uint(auth.chain_id),
                    address: Address::from(auth.address.0),
                    nonce: auth.nonce,
                    y_parity: U256::from(auth.y_parity),
                    r_signature: uint(auth.r),
                    s_signature: uint(auth.s),
                })
                .collect(),
            ..Default::default()
        }),
        kind => return Err(format!("unsupported transaction type {kind}").into()),
    })
}

impl Chain {
    pub fn new(bundle: &Bundle) -> Result<Self> {
        let mut blocks = Vec::with_capacity(bundle.blocks.len());
        for block in &bundle.blocks {
            let base = u64::try_from(uint(block.base_fee)).map_err(|err| format!("base fee: {err}"))?;
            let mut transactions = Vec::with_capacity(block.transactions.len());
            for tx in &block.transactions {
                transactions.push((Address::from(tx.from.0), transaction(tx)?));
            }
            blocks.push(Prepared {
                header: BlockHeader {
                    number: block.number,
                    parent_hash: H256(block.parent_hash.0),
                    coinbase: Address::from(block.coinbase.0),
                    timestamp: block.timestamp,
                    gas_limit: block.gas_limit,
                    base_fee_per_gas: Some(base),
                    prev_randao: H256(block.prev_randao.0),
                    excess_blob_gas: Some(block.excess_blob_gas),
                    blob_gas_used: Some(block.blob_gas_used),
                    parent_beacon_block_root: Some(H256(block.parent_beacon_block_root.0)),
                    ..Default::default()
                },
                transactions,
                withdrawals: block
                    .withdrawals
                    .iter()
                    .map(|item| Withdrawal {
                        index: 0,
                        validator_index: 0,
                        address: Address::from(item.address.0),
                        amount: item.amount_gwei,
                    })
                    .collect(),
            });
        }
        let queue = |text| Addr::parse(text).map(|address| Address::from(address.0));
        Ok(Self {
            blocks,
            steps: schedule(bundle),
            queues: [queue(WITHDRAWAL_QUEUE)?, queue(CONSOLIDATION_QUEUE)?],
        })
    }

    /// Executes one step on `db` and returns its receipt: status and gas, or `(true, 0)` for the
    /// steps that have none.
    fn execute(&self, step: usize, db: &mut GeneralizedDatabase) -> Result<(bool, u64)> {
        let (index, kind) = self.steps[step];
        let block = &self.blocks[index];
        let fail = |what: &str, err: String| format!("block {} {what}: {err}", block.header.number);
        match kind {
            Kind::Begin => {
                LEVM::beacon_root_contract_call(&block.header, db, VMType::L1, &NativeCrypto)
                    .map_err(|err| fail("beacon root call", err.to_string()))?;
                LEVM::process_block_hash_history(&block.header, db, VMType::L1, &NativeCrypto)
                    .map_err(|err| fail("block hash call", err.to_string()))?;
                Ok((true, 0))
            }
            Kind::Tx(tx) => {
                let (sender, body) = &block.transactions[tx];
                let report = LEVM::execute_tx(
                    body, *sender, &block.header, db, VMType::L1, &NativeCrypto, None,
                )
                .map_err(|err| fail(&format!("tx {tx}"), err.to_string()))?;
                Ok((report.is_success(), report.gas_used))
            }
            Kind::End => {
                LEVM::process_withdrawals(db, &block.withdrawals)
                    .map_err(|err| fail("withdrawals", err.to_string()))?;
                for queue in self.queues {
                    let report = generic_system_contract_levm(
                        &block.header, Bytes::new(), db, queue, SYSTEM_ADDRESS, VMType::L1, &NativeCrypto,
                    )
                    .map_err(|err| fail("queue call", err.to_string()))?;
                    if !report.is_success() {
                        return Err(fail("queue call", "reverted".into()).into());
                    }
                }
                Ok((true, 0))
            }
        }
    }
}

struct Outcome {
    status: bool,
    gas: u64,
    writes: Writes,
    codes: Vec<Blob>,
    /// Every account the step loaded.
    seen: Vec<Addr>,
}

/// Runs one step on a private database over `world` and compares what it left with what it found.
fn isolated(chain: &Chain, world: &Arc<World>, step: usize) -> Result<Outcome> {
    let mut db = GeneralizedDatabase::new(Arc::new(View { world: Arc::clone(world), step }));
    let (status, gas) = chain.execute(step, &mut db)?;
    let mut out = Outcome { status, gas, writes: Writes::default(), codes: Vec::new(), seen: Vec::new() };
    for (address, account) in &db.current_accounts_state {
        let address = Fixed(address.0);
        out.seen.push(address);
        let destroyed =
            matches!(account.status, AccountStatus::Destroyed | AccountStatus::DestroyedModified);
        if destroyed && world.had_storage(address) {
            // Osaka only destroys accounts created in the same transaction, which had no storage.
            return Err(format!("{address} was destroyed with storage from before the window").into());
        }
        let info = (word(account.info.balance), account.info.nonce, Fixed(account.info.code_hash.0));
        let before = world.account(address, step);
        if info != before {
            if info.2 != before.2
                && let Some(code) = db.codes.get(&account.info.code_hash)
            {
                out.codes.push(Blob(code.code().to_vec()));
            }
            out.writes.accounts.insert(address, info);
        }
        for (key, value) in &account.storage {
            let (key, value) = (Fixed(key.0), word(*value));
            if value != world.slot(address, key, step) {
                out.writes.slots.insert((address, key), value);
            }
        }
    }
    Ok(out)
}

/// A deliberate engine bug for negative controls: after `step`, the low bit of one written slot is
/// flipped and execution continues from the wrong state, as it would in a faulty engine.
pub type Fault = usize;

/// Executes the window in order and writes down what each step changed.
pub fn record(bundle: &Bundle, chain: &Chain, faults: &[Fault], engine: &str) -> Result<Ledger> {
    let mut world = Arc::new(World::new(bundle)?);
    let mut ledger = Ledger {
        schema: LEDGER_SCHEMA.into(),
        engine: engine.into(),
        codes: Vec::new(),
        steps: Vec::with_capacity(chain.steps.len()),
    };
    for (step, &(block, kind)) in chain.steps.iter().enumerate() {
        let mut out = isolated(chain, &world, step)?;
        if faults.contains(&step) {
            let value = out.writes.slots.values_mut().next_back();
            value.ok_or("the step chosen for a fault writes no slot")?.0[31] ^= 1;
        }
        let world = Arc::get_mut(&mut world).ok_or("a step kept its view of the world")?;
        for code in &out.codes {
            world.add_code(&code.0);
        }
        world.apply(step, &out.writes);
        ledger.codes.append(&mut out.codes);
        ledger.steps.push(Step { block, kind, status: out.status, gas: out.gas, writes: out.writes });
    }
    Ok(ledger)
}

/// Rewrites a fetched bundle so that every remaining entry is true state before the window.
///
/// `fetch.mjs` tags each account and slot with the transaction that first touched it, and values
/// first seen mid-window may have been produced inside the window. This is the discovery rule of
/// `bench/blocks/runners/evm2/src/replay.rs`, on versioned state.
pub fn resolve(bundle: &Bundle, chain: &Chain) -> Result<Bundle> {
    let mut world = Arc::new(World::new(bundle)?);
    let mut seen: HashSet<Addr> = HashSet::new();
    let mut resolved = bundle.clone();
    let at_start = |place: (usize, usize)| place == (0, 0);
    // Codes in the bundle are already in `world`; only their hashes are needed here.
    let hashes: Vec<Word> = bundle.codes.iter().map(|code| World::code_hash(&code.0)).collect();
    for account in &mut resolved.accounts {
        let start = account.exact_pre_start || at_start((account.first_block, account.first_tx));
        if start {
            seen.insert(account.address);
        } else {
            (account.balance, account.nonce, account.code_id) = (Word::default(), 0, 0);
        }
        account.storage.retain(|&(_, _, block, tx)| at_start((block, tx)));
    }
    for (step, &(block, kind)) in chain.steps.iter().enumerate() {
        if let Kind::Tx(tx) = kind {
            let world = Arc::get_mut(&mut world).ok_or("a step kept its view of the world")?;
            for (index, account) in bundle.accounts.iter().enumerate() {
                let late = !account.exact_pre_start && !at_start((block, tx));
                if late && (account.first_block, account.first_tx) == (block, tx)
                    && !seen.contains(&account.address)
                {
                    world.seed_account(account.address, (account.balance, account.nonce, hashes[account.code_id]));
                    seen.insert(account.address);
                    let slots = std::mem::take(&mut resolved.accounts[index].storage);
                    resolved.accounts[index] = crate::format::Account { storage: slots, ..account.clone() };
                }
                for &(key, value, first, at) in &account.storage {
                    if (first, at) == (block, tx) && !at_start((block, tx)) && !value.is_zero()
                        && world.slot(account.address, key, step).is_zero()
                    {
                        world.seed_slot(account.address, key, value);
                        resolved.accounts[index].storage.push((key, value, 0, 0));
                    }
                }
            }
        }
        let out = isolated(chain, &world, step)?;
        seen.extend(&out.seen);
        let world = Arc::get_mut(&mut world).ok_or("a step kept its view of the world")?;
        for code in &out.codes {
            world.add_code(&code.0);
        }
        world.apply(step, &out.writes);
    }
    for account in &mut resolved.accounts {
        (account.first_block, account.first_tx) = (0, 0);
    }
    Ok(resolved)
}

/// One step whose claimed result is not what LEVM produces from the claimed state before it.
pub struct Finding {
    pub step: usize,
    pub claimed: Step,
    /// The executed result, or why the step could not be executed.
    pub executed: std::result::Result<Step, String>,
}

/// Replays a single step against the ledger's state.
pub fn replay(chain: &Chain, world: &Arc<World>, step: usize) -> Result<Step> {
    let (block, kind) = chain.steps[step];
    let out = isolated(chain, world, step)?;
    Ok(Step { block, kind, status: out.status, gas: out.gas, writes: out.writes })
}

/// Checks every step on `threads` threads. No step waits for another: each reads the state the
/// ledger claims was there. If all steps match, induction over the serial order makes the ledger the
/// serial execution; if not, every wrong step is reported, not only the first.
pub fn verify(chain: &Chain, world: &Arc<World>, ledger: &Ledger, threads: usize) -> (Vec<Finding>, Duration) {
    let (next, findings) = (AtomicUsize::new(0), Mutex::new(Vec::new()));
    let start = Instant::now();
    std::thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(|| {
                let mut found = Vec::new();
                loop {
                    let from = next.fetch_add(8, Ordering::Relaxed);
                    if from >= chain.steps.len() {
                        break;
                    }
                    for step in from..(from + 8).min(chain.steps.len()) {
                        let claimed = &ledger.steps[step];
                        let executed = replay(chain, world, step).map_err(|err| err.to_string());
                        if executed.as_ref() != Ok(claimed) {
                            found.push(Finding { step, claimed: claimed.clone(), executed });
                        }
                    }
                }
                findings.lock().unwrap_or_else(|err| err.into_inner()).append(&mut found);
            });
        }
    });
    let elapsed = start.elapsed();
    let mut findings = findings.into_inner().unwrap_or_else(|err| err.into_inner());
    findings.sort_by_key(|finding| finding.step);
    (findings, elapsed)
}

/// The conventional design: one long-lived LEVM database, steps in order.
pub struct Serial {
    db: GeneralizedDatabase,
}

impl Serial {
    pub fn new(world: &Arc<World>) -> Self {
        // Step 0's view holds only the state before the window, so the database never reads a version.
        let view = View { world: Arc::clone(world), step: 0 };
        Self { db: GeneralizedDatabase::new(Arc::new(view)) }
    }
    pub fn step(&mut self, chain: &Chain, step: usize) -> Result<(bool, u64)> {
        chain.execute(step, &mut self.db)
    }
    /// LEVM's own per-transaction state difference, as a write set.
    pub fn changes(&mut self) -> Result<Writes> {
        let mut writes = Writes::default();
        for update in self.db.get_state_transitions_tx().map_err(|err| err.to_string())? {
            let address = Fixed(update.address.0);
            if update.removed {
                writes.accounts.insert(address, empty());
            } else if let Some(info) = update.info {
                writes.accounts.insert(address, (word(info.balance), info.nonce, Fixed(info.code_hash.0)));
            }
            for (key, value) in update.added_storage {
                writes.slots.insert((address, Fixed(key.0)), word(value));
            }
        }
        Ok(writes)
    }
    /// Every account and slot the replay holds, read or written, with its last value.
    pub fn touched(&self) -> Writes {
        let mut out = Writes::default();
        for (address, account) in &self.db.current_accounts_state {
            let address = Fixed(address.0);
            let info = (word(account.info.balance), account.info.nonce, Fixed(account.info.code_hash.0));
            out.accounts.insert(address, info);
            for (key, value) in &account.storage {
                out.slots.insert((address, Fixed(key.0)), word(*value));
            }
        }
        out
    }
}

/// Compares the state a ledger ends in with the state one long-lived database ends in. Returns the
/// number of accounts and slots compared, or the first difference.
pub fn same_end(ledger: &Ledger, world: &World, serial: &Writes) -> Result<(usize, usize)> {
    for (address, info) in &serial.accounts {
        if world.account(*address, usize::MAX) != *info {
            return Err(format!("final account {address} differs from the serial replay").into());
        }
    }
    for ((address, key), value) in &serial.slots {
        if world.slot(*address, *key, usize::MAX) != *value {
            return Err(format!("final slot {address} {key} differs from the serial replay").into());
        }
    }
    for step in &ledger.steps {
        let missing = step.writes.accounts.keys().any(|address| !serial.accounts.contains_key(address))
            || step.writes.slots.keys().any(|slot| !serial.slots.contains_key(slot));
        if missing {
            return Err("the ledger writes state the serial replay never touched".into());
        }
    }
    Ok((serial.accounts.len(), serial.slots.len()))
}
