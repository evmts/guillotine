use crate::{
    exec::{Chain, Serial, record, resolve, same_end, verify},
    fill,
    format::{Bundle, Fixed, Kind, Ledger, Word},
    generate::{Shape, bundle},
    receipts, serial_flags,
    world::World,
};
use std::{collections::HashSet, sync::Arc};

fn window(shape: Shape, seed: u64) -> (Bundle, Chain, Ledger) {
    let mut window = bundle(shape, 6, 60, seed).unwrap();
    let chain = Chain::new(&window).unwrap();
    let ledger = record(&window, &chain, &[], "ethrex").unwrap();
    fill(&mut window, &ledger);
    (window, chain, ledger)
}

/// The last pool swap that writes a slot in the first half of the window.
fn swap(window: &Bundle, chain: &Chain, ledger: &Ledger) -> usize {
    (0..chain.steps.len() / 2)
        .rev()
        .find(|step| match chain.steps[*step] {
            (block, Kind::Tx(tx)) => {
                window.blocks[block].transactions[tx].input.0.len() == 64
                    && ledger.steps[*step].writes.slots.len() == 4
            }
            _ => false,
        })
        .unwrap()
}

#[test]
fn hex_is_padded_checked_and_round_trips() {
    assert_eq!(Word::parse("").unwrap(), Word::default());
    assert_eq!(Word::parse("0x1ff").unwrap().0[30..], [1, 255]);
    assert!(Fixed::<1>::parse("0x0100").is_err());
    assert_eq!(Fixed::<1>::parse("0x0001").unwrap().0, [1]);
    assert!(Word::parse("0xzz").is_err());
}

#[test]
fn every_shape_matches_serial_execution_at_every_thread_count() {
    for shape in [Shape::Mixed, Shape::Hot, Shape::Tiny] {
        for seed in 1..=8 {
            let (window, chain, ledger) = window(shape, seed);
            assert_eq!(serial_flags(&window, &chain, &ledger).unwrap(), [0usize; 0]);
            let world = Arc::new(World::with_ledger(&window, &ledger).unwrap());
            let mut serial = Serial::new(&Arc::new(World::new(&window).unwrap()));
            for step in 0..chain.steps.len() {
                serial.step(&chain, step).unwrap();
            }
            same_end(&ledger, &world, &serial.touched()).unwrap();
            for threads in [1, 3, 8] {
                assert!(verify(&chain, &world, &ledger, threads).0.is_empty());
            }
        }
    }
}

#[test]
fn a_wrong_value_with_right_gas_is_found_where_it_was_made() {
    let (window, chain, honest) = window(Shape::Hot, 3);
    let step = swap(&window, &chain, &honest);
    let faulty = record(&window, &chain, &[step], "faulty").unwrap();
    assert_eq!(receipts(&window, &faulty), 0, "the receipt check must be blind to this fault");
    let world = Arc::new(World::with_ledger(&window, &faulty).unwrap());
    let found: Vec<_> = verify(&chain, &world, &faulty, 4).0.iter().map(|finding| finding.step).collect();
    assert_eq!(found, [step]);
    let flags = serial_flags(&window, &chain, &faulty).unwrap();
    assert_eq!(flags[0], step);
    assert!(flags.len() > 1, "a serial comparison also flags the steps that inherit the fault");
}

#[test]
fn every_kind_of_tampering_is_found() {
    let (window, chain, honest) = window(Shape::Mixed, 5);
    let step = swap(&window, &chain, &honest);
    type Edit = fn(&mut crate::format::Step);
    let edits: [(&str, Edit); 6] = [
        ("gas", |step| step.gas += 1),
        ("status", |step| step.status = !step.status),
        ("slot value", |step| step.writes.slots.values_mut().next().unwrap().0[0] ^= 1),
        ("missing slot", |step| { step.writes.slots.pop_first(); }),
        ("balance", |step| step.writes.accounts.values_mut().next().unwrap().0.0[31] ^= 1),
        ("extra write", |step| { step.writes.slots.insert((Fixed([9; 20]), Word::default()), Fixed([9; 32])); }),
    ];
    for (what, edit) in edits {
        let mut ledger = honest.clone();
        edit(&mut ledger.steps[step]);
        let world = Arc::new(World::with_ledger(&window, &ledger).unwrap());
        let found = verify(&chain, &world, &ledger, 4).0;
        assert!(found.iter().any(|finding| finding.step == step), "{what} was missed");
    }
}

#[test]
fn a_ledger_cannot_supply_code_under_a_false_hash() {
    let (window, chain, mut ledger) = window(Shape::Mixed, 5);
    assert!(!ledger.codes.is_empty());
    for code in &mut ledger.codes {
        code.0.push(0);
    }
    let world = Arc::new(World::with_ledger(&window, &ledger).unwrap());
    assert!(!verify(&chain, &world, &ledger, 2).0.is_empty());
}

#[test]
fn values_first_seen_mid_window_are_resolved() {
    let (window, chain, ledger) = window(Shape::Mixed, 7);
    // Retag as `fetch.mjs` does: each account and slot at the transaction that first writes it, with
    // its value there. Values produced earlier in the window must not leak into the start state.
    let mut fetched = window.clone();
    let mut done = HashSet::new();
    let world = World::with_ledger(&window, &ledger).unwrap();
    for (step, &(block, kind)) in chain.steps.iter().enumerate() {
        let Kind::Tx(tx) = kind else {
            done.extend(ledger.steps[step].writes.slots.keys().copied());
            continue;
        };
        for slot in ledger.steps[step].writes.slots.keys() {
            if !done.insert(*slot) {
                continue;
            }
            if let Some(account) = fetched.accounts.iter_mut().find(|account| account.address == slot.0) {
                account.storage.retain(|entry| entry.0 != slot.1);
                account.storage.push((slot.1, world.slot(slot.0, slot.1, step), block, tx));
            }
        }
    }
    // An account that the window itself creates, tagged at its second appearance.
    let created = ledger.steps.iter().find_map(|step| {
        let Kind::Tx(tx) = step.kind else { return None };
        let creates = window.blocks[step.block].transactions[tx].to.is_empty();
        creates.then(|| step.writes.slots.keys().next()).flatten().map(|slot| slot.0)
    });
    fetched.accounts.push(crate::format::Account {
        address: created.unwrap(),
        balance: Word::default(),
        nonce: 1,
        code_id: 1,
        first_block: 5,
        first_tx: 59,
        exact_pre_start: false,
        storage: vec![],
    });
    assert!(fetched.accounts.iter().any(|account| account.storage.iter().any(|slot| (slot.2, slot.3) != (0, 0))));
    let resolved = resolve(&fetched, &chain).unwrap();
    let again = record(&resolved, &Chain::new(&resolved).unwrap(), &[], "ethrex").unwrap();
    assert!(again.steps == ledger.steps);
}
