//! One in-order run of a bundle that writes down what every step read and wrote.

use crate::{
    Result,
    bundle::{Account, Block, Bundle},
    capsule::{Acct, Action, BlockHead, Capsule, Reads, Writer},
    engine::Evm2,
    link,
    state::{Tap, World, WorldView},
};
use alloy_primitives::{Address, B256, Bytes, KECCAK256_EMPTY, U256, address};
use evm2::{
    bytecode::Bytecode,
    evm::{BEACON_ROOTS_ADDRESS, HISTORY_STORAGE_ADDRESS},
};
use std::{cell::RefCell, collections::HashMap, fs, path::Path, rc::Rc, time::Instant};

const WITHDRAWAL_QUEUE: Address = address!("00000961ef480eb55e80d19ad83579a64c007002");
const CONSOLIDATION_QUEUE: Address = address!("0000bbddc7ce488642fb579f8b00f3a590007251");

/// State before the first block, as positions in the bundle.
#[derive(Default)]
struct Seeds {
    accounts: Vec<usize>,
    slots: Vec<(Address, U256, U256)>,
}

struct Recorder<'a> {
    bundle: &'a Bundle,
    code_hashes: Vec<B256>,
    codes: Vec<Bytecode>,
    seal: bool,
    /// Receipts of the last pass, for sealing.
    receipts: Vec<Vec<(bool, u64)>>,
}

impl Recorder<'_> {
    fn seed_account(&self, world: &mut World, account: &Account) {
        let code = self.code_hashes[account.code_id];
        let (balance, nonce) = (account.balance, account.nonce);
        world.set_account(
            account.address,
            Some(Acct {
                balance,
                nonce,
                code,
            }),
        );
    }

    /// Runs all blocks. With `later`, values that first appear mid-range are added when their
    /// transaction comes up and only if nothing earlier produced them, exactly as the block runners
    /// discover their prestate.
    fn pass(
        &mut self,
        seeds: &mut Seeds,
        mut later: Option<HashMap<(usize, usize), Seeds>>,
        mut writer: Option<&mut Writer>,
    ) -> Result<()> {
        let bundle = self.bundle;
        let mut world = World::default();
        world.hashes = bundle
            .ancestor_hashes
            .iter()
            .map(|(n, h)| (*n, *h))
            .collect();
        world.codes = self
            .code_hashes
            .iter()
            .copied()
            .zip(self.codes.iter().cloned())
            .collect();
        for &i in &seeds.accounts {
            self.seed_account(&mut world, &bundle.accounts[i]);
        }
        for &(address, key, value) in &seeds.slots {
            world.set_slot(address, key, value);
        }
        let world = Rc::new(RefCell::new(world));
        let mut evm = Evm2::new(writer.is_some());
        self.receipts.clear();

        for (bi, block) in bundle.blocks.iter().enumerate() {
            let head = head(block);
            world
                .borrow_mut()
                .hashes
                .insert(block.number - 1, block.parent_hash);
            if let Some(w) = writer.as_deref_mut() {
                w.block(head);
            }
            let mut receipts = Vec::with_capacity(block.transactions.len());
            for (tx, action) in steps(block) {
                if let (Some(later), Some(ti)) = (&mut later, tx)
                    && let Some(found) = later.remove(&(bi, ti as usize))
                {
                    let mut world = world.borrow_mut();
                    for i in found.accounts {
                        let account = &bundle.accounts[i];
                        if !world.knows(&account.address) {
                            self.seed_account(&mut world, account);
                            seeds.accounts.push(i);
                        }
                    }
                    for (address, key, value) in found.slots {
                        if world.slot(&address, &key).is_zero() {
                            world.set_slot(address, key, value);
                            seeds.slots.push((address, key, value));
                        }
                    }
                }
                let name = || match tx {
                    Some(ti) => format!("block {} tx {ti}", block.number),
                    None => format!("block {} protocol step", block.number),
                };
                let log = Rc::new(RefCell::new(Reads::default()));
                let tap = Tap::new(WorldView(Rc::clone(&world)), Some(Rc::clone(&log)));
                let done = evm
                    .run(&head, &action, tap)
                    .map_err(|e| format!("{}: {e}", name()))?;
                let mut reads = log.take();
                reads.sort();
                let outcome = done.outcome;
                if let Some(ti) = tx {
                    let want = &block.transactions[ti as usize];
                    let receipt = (outcome.status, outcome.gas);
                    if writer.is_some()
                        && !self.seal
                        && receipt != (want.expected_status, want.expected_gas_used)
                    {
                        return Err(format!(
                            "{}: receipt {receipt:?}, chain has ({}, {})",
                            name(),
                            want.expected_status,
                            want.expected_gas_used
                        )
                        .into());
                    }
                    receipts.push(receipt);
                } else if !outcome.status
                    && matches!(&action, Action::System { target, .. }
                        if [WITHDRAWAL_QUEUE, CONSOLIDATION_QUEUE].contains(target))
                {
                    return Err(format!("{}: request queue call failed", name()).into());
                }
                {
                    let mut world = world.borrow_mut();
                    for (address, _) in &reads.accounts {
                        world.touch(*address);
                    }
                    for (hash, code) in done.deployed {
                        if let Some(w) = writer.as_deref_mut() {
                            w.codes.add(code.original_bytes());
                        }
                        world.codes.insert(hash, code);
                    }
                    world.apply(&outcome.writes);
                }
                if let Some(w) = writer.as_deref_mut() {
                    w.push(
                        tx,
                        &Capsule {
                            action,
                            reads,
                            outcome,
                        },
                        evm.footprint(),
                    )?;
                }
            }
            let gas: u64 = receipts.iter().map(|r| r.1).sum();
            if writer.is_some() && !self.seal && gas != block.gas_used {
                return Err(format!(
                    "block {} used {gas} gas, chain has {}",
                    block.number, block.gas_used
                )
                .into());
            }
            self.receipts.push(receipts);
            world.borrow_mut().hashes.insert(block.number, block.hash);
        }
        if later.is_some_and(|l| !l.is_empty()) {
            return Err("bundle contains out-of-range first-touch coordinates".into());
        }
        Ok(())
    }
}

fn head(block: &Block) -> BlockHead {
    BlockHead {
        number: block.number,
        hash: block.hash,
        parent_hash: block.parent_hash,
        coinbase: block.coinbase,
        timestamp: block.timestamp,
        gas_limit: block.gas_limit,
        base_fee: block.base_fee,
        randao: block.prev_randao,
        excess_blob_gas: block.excess_blob_gas,
    }
}

/// All transitions of a block in execution order.
fn steps(block: &Block) -> Vec<(Option<u32>, Action)> {
    let system = |target, data: Bytes| (None, Action::System { target, data });
    let mut out = vec![
        system(BEACON_ROOTS_ADDRESS, block.parent_beacon_block_root.into()),
        system(HISTORY_STORAGE_ADDRESS, block.parent_hash.into()),
    ];
    for (ti, tx) in block.transactions.iter().enumerate() {
        out.push((Some(ti as u32), Action::Tx(Box::new(tx.clone()))));
    }
    if block.withdrawals.iter().any(|w| w.amount_gwei != 0) {
        out.push((None, Action::Withdrawals(block.withdrawals.clone())));
    }
    out.push(system(WITHDRAWAL_QUEUE, Bytes::new()));
    out.push(system(CONSOLIDATION_QUEUE, Bytes::new()));
    out
}

fn partition(bundle: &Bundle) -> (Seeds, HashMap<(usize, usize), Seeds>) {
    let (mut start, mut later) = (Seeds::default(), HashMap::<_, Seeds>::new());
    for (i, a) in bundle.accounts.iter().enumerate() {
        if !a.balance.is_zero() || a.nonce != 0 || a.code_id != 0 {
            let first = (a.first_block, a.first_tx);
            if a.exact_pre_start || first == (0, 0) {
                start.accounts.push(i);
            } else {
                later.entry(first).or_default().accounts.push(i);
            }
        }
        for &(key, value, block, tx) in a.storage.iter().filter(|s| !s.1.is_zero()) {
            let seeds = if (block, tx) == (0, 0) {
                &mut start
            } else {
                later.entry((block, tx)).or_default()
            };
            seeds.slots.push((a.address, key, value));
        }
    }
    (start, later)
}

pub fn run(path: &Path, out: &Path, seal: Option<&Path>) -> Result<()> {
    let started = Instant::now();
    let bundle = Bundle::load(path)?;
    let mut writer = Writer::default();
    let code_hashes: Vec<B256> = bundle
        .codes
        .iter()
        .map(|c| writer.codes.add(c.clone()))
        .collect();
    if code_hashes.first() != Some(&KECCAK256_EMPTY) {
        return Err("bundle code 0 must be empty".into());
    }
    let mut recorder = Recorder {
        bundle: &bundle,
        code_hashes,
        codes: bundle
            .codes
            .iter()
            .map(|c| Bytecode::from_stored(c.clone()))
            .collect(),
        seal: seal.is_some(),
        receipts: Vec::new(),
    };
    let (mut seeds, later) = partition(&bundle);
    recorder.pass(&mut seeds, Some(later), None)?;
    recorder.pass(&mut seeds, None, Some(&mut writer))?;
    let data = writer.finish();
    fs::write(out, &data)?;

    // Read back what was written: the file, not the memory image, is what others will use.
    let reader = crate::Reader::open(out)?;
    link::check(&reader)?;
    let txs: usize = recorder.receipts.iter().map(Vec::len).sum();
    println!(
        "recorded {} blocks, {txs} transactions, {} capsules, {} bytes in {:.0} ms, root {}",
        reader.blocks.len(),
        reader.entries.len(),
        data.len(),
        started.elapsed().as_secs_f64() * 1e3,
        reader.root
    );
    if let Some(seal) = seal {
        write_sealed(path, seal, &recorder.receipts)?;
    }
    Ok(())
}

fn write_sealed(from: &Path, to: &Path, receipts: &[Vec<(bool, u64)>]) -> Result<()> {
    let mut json: serde_json::Value = serde_json::from_slice(&fs::read(from)?)?;
    let mut total = 0;
    let blocks = json["blocks"]
        .as_array_mut()
        .ok_or("bundle has no blocks")?;
    for (block, receipts) in blocks.iter_mut().zip(receipts) {
        let txs = block["transactions"]
            .as_array_mut()
            .ok_or("block has no transactions")?;
        for (tx, (status, gas)) in txs.iter_mut().zip(receipts) {
            tx["expected_status"] = (*status).into();
            tx["expected_gas_used"] = (*gas).into();
        }
        let gas: u64 = receipts.iter().map(|r| r.1).sum();
        block["gas_used"] = gas.into();
        total += gas;
    }
    json["total_gas_used"] = total.into();
    fs::write(to, serde_json::to_vec(&json)?)?;
    Ok(())
}
