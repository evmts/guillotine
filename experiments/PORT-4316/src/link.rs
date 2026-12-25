//! Proof that a capsule file is one chain execution.
//!
//! If every read equals the latest earlier write of its key (or the key's first read, when nothing
//! wrote it), and every capsule reproduces its writes from its reads, then by induction over the
//! file executing the capsules one by one on a shared state gives the same results. So checking
//! capsules in any order plus this pass proves as much as an in-order replay.

use crate::{
    Result,
    capsule::{Acct, Action, Reader, Write},
    state::World,
};
use alloy_primitives::{Address, U256, map::HashMap};

#[derive(Default)]
struct Known {
    account: Option<Option<Acct>>,
    wiped: bool,
    slots: HashMap<U256, U256>,
}

/// Returns the state the chain starts from. Also reads every code, so that damage in one that no
/// capsule loads is still found.
pub fn check(reader: &Reader) -> Result<World> {
    let mut known: HashMap<Address, Known> = HashMap::default();
    let mut start = World::default();
    for pair in reader.blocks.windows(2) {
        if pair[0].number + 1 != pair[1].number || pair[0].hash != pair[1].parent_hash {
            return Err(format!("block {} does not follow its parent", pair[1].number).into());
        }
    }
    for id in 0..reader.code_hashes.len() {
        reader.code(id)?;
    }
    let first = reader.blocks.first().ok_or("capsule file has no blocks")?;
    let mut position = None;
    for index in 0..reader.entries.len() {
        let e = &reader.entries[index];
        let capsule = reader.capsule(index)?;
        let fail =
            |what: String| Err(format!("{}: broken link: {what}", reader.name(index)).into());

        // Capsules must be in execution order, with no transaction missing.
        let next = match position {
            Some((block, tx)) if block == e.block => tx,
            Some((block, _)) if block + 1 == e.block => 0,
            None if e.block == 0 => 0,
            _ => return fail("block out of order".into()),
        };
        let is_tx = matches!(capsule.action, Action::Tx(_));
        if is_tx != (e.tx != u32::MAX) || (is_tx && e.tx != next) {
            return fail(format!("expected transaction {next}"));
        }
        position = Some((e.block, next + u32::from(is_tx)));

        for &(address, account) in &capsule.reads.accounts {
            let k = known.entry(address).or_default();
            match k.account {
                Some(have) if have != account => {
                    return fail(format!(
                        "account {address} reads {account:?}, chain has {have:?}"
                    ));
                }
                Some(_) => {}
                None => {
                    k.account = Some(account);
                    start.set_account(address, account);
                }
            }
        }
        for &((address, key), value) in &capsule.reads.slots {
            let k = known.entry(address).or_default();
            let wiped = k.wiped;
            let have = *k.slots.entry(key).or_insert_with(|| {
                if wiped {
                    return U256::ZERO;
                }
                start.set_slot(address, key, value);
                value
            });
            if have != value {
                return fail(format!(
                    "slot {address}[{key:#x}] reads {value:#x}, chain has {have:#x}"
                ));
            }
        }
        for &(number, hash) in &capsule.reads.hashes {
            let have = if number + 1 >= first.number {
                let at = (number + 1 - first.number) as usize;
                reader.blocks.get(at).map(|b| b.parent_hash)
            } else {
                Some(*start.hashes.entry(number).or_insert(hash))
            };
            if have != Some(hash) || number >= reader.blocks[e.block as usize].number {
                return fail(format!("hash of block {number}"));
            }
        }
        for write in &capsule.outcome.writes {
            match *write {
                Write::Account(address, account) => {
                    known.entry(address).or_default().account = Some(account);
                }
                Write::Wipe(address) => {
                    let k = known.entry(address).or_default();
                    k.wiped = true;
                    k.slots.clear();
                }
                Write::Slot(address, key, value) => {
                    known.entry(address).or_default().slots.insert(key, value);
                }
            }
        }
    }
    for block in &reader.blocks {
        start.hashes.insert(block.number - 1, block.parent_hash);
    }
    Ok(start)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::capsule::{BlockHead, Capsule, Footprint, Outcome, Reads, Writer};
    use alloy_primitives::{B256, Bytes};

    const A: Address = Address::repeat_byte(1);

    fn step(read: Option<u64>, write: Option<Write>) -> Capsule {
        let value = |n| ((A, U256::ZERO), U256::from(n));
        Capsule {
            action: Action::System {
                target: A,
                data: Bytes::new(),
            },
            reads: Reads {
                slots: read.map(value).into_iter().collect(),
                ..Default::default()
            },
            outcome: Outcome {
                status: true,
                writes: write.into_iter().collect(),
                ..Default::default()
            },
        }
    }

    fn linked(name: &str, steps: &[Capsule]) -> Result<World> {
        let mut writer = Writer::default();
        writer.block(BlockHead {
            number: 5,
            hash: B256::ZERO,
            parent_hash: B256::ZERO,
            coinbase: A,
            timestamp: 0,
            gas_limit: 0,
            base_fee: U256::ZERO,
            randao: B256::ZERO,
            excess_blob_gas: 0,
        });
        for step in steps {
            writer.push(None, step, Footprint::default())?;
        }
        let path = std::env::temp_dir().join(format!("txcapsule-{}-{name}", std::process::id()));
        std::fs::write(&path, writer.finish())?;
        check(&Reader::open(&path)?)
    }

    #[test]
    fn reads_must_equal_the_latest_write() {
        let set = |n| Some(Write::Slot(A, U256::ZERO, U256::from(n)));
        let start = linked("good", &[step(Some(1), set(2)), step(Some(2), None)]).unwrap();
        assert_eq!(start.slot(&A, &U256::ZERO), U256::from(1));
        let stale = linked("stale", &[step(Some(1), set(2)), step(Some(1), None)]);
        assert!(stale.is_err_and(|e| e.to_string().contains("broken link")));
        // Two first reads of the same key that disagree.
        assert!(linked("torn", &[step(Some(1), None), step(Some(3), None)]).is_err());
        // Storage is empty after a wipe.
        let wipe = || step(Some(1), Some(Write::Wipe(A)));
        assert!(linked("wiped", &[wipe(), step(Some(0), None)]).is_ok());
        assert!(linked("unwiped", &[wipe(), step(Some(1), None)]).is_err());
    }
}
