//! The engine's promise is equality with a from-scratch replay, so every test compares against the
//! stock serial replay in `reference`, or breaks something and requires the comparison to notice.

use std::{collections::HashSet, sync::LazyLock};
use whatif::{
    Key, Status, Step, Val, Ver, bundle,
    edit::Edits,
    engine::{Answer, Tape},
    generate::{Rng, Shape, generate, pool, token, token_code},
    reference,
};

static MIXED: LazyLock<Tape> = LazyLock::new(|| tape(12, 60, 7, 0));
static HOT: LazyLock<Tape> = LazyLock::new(|| tape(6, 60, 8, 90));

fn tape(blocks: usize, txs: usize, seed: u64, hot: usize) -> Tape {
    let json = generate(&Shape { blocks, txs, seed, hot }).unwrap();
    Tape::record(bundle::parse(&json).unwrap()).unwrap()
}

/// Compares all receipts and all final cells with a full replay.
fn compare(tape: &Tape, edits: &Edits, answer: &Answer) -> Result<(), String> {
    let db = reference::genesis(&tape.bundle, &tape.prestate);
    let (want, db) = reference::run(&tape.bundle, &tape.nodes, 0, edits, db, |_, _| {});
    for (v, want) in want.iter().enumerate() {
        let got = answer.outcomes.get(&(v as Ver)).unwrap_or(&tape.outcomes[v]);
        if got != want {
            return Err(format!("{}: {got:?} != {want:?}", tape.label(v as Ver)));
        }
    }
    let state = reference::state(&db);
    let keys: HashSet<Key> = tape.keys().chain(answer.overlay.keys()).chain(state.keys().copied()).collect();
    for key in keys {
        let none = if matches!(key, Key::Info(_)) { Val::Info(None) } else { Val::Slot(Default::default()) };
        let (got, want) = (tape.value(Some(&answer.overlay), key, Ver::MAX), state.get(&key).copied().unwrap_or(none));
        if got != want {
            return Err(format!("{key:?}: {got:?} != {want:?}"));
        }
    }
    Ok(())
}

fn ask(tape: &Tape, line: &str) -> Answer {
    let edits = Edits::parse(line, &tape.bundle).unwrap();
    let answer = tape.query(&edits).unwrap();
    compare(tape, &edits, &answer).unwrap_or_else(|e| panic!("{line}: {e}"));
    let (first, tail) = tape.suffix_replay(&edits);
    for (n, want) in tail.iter().enumerate() {
        let v = first + n as Ver;
        assert_eq!(answer.outcomes.get(&v).unwrap_or(&tape.outcomes[v as usize]), want, "{line}: suffix at {v}");
    }
    answer
}

#[test]
fn recording_matches_receipts_and_covers_the_workload() {
    for tape in [&*MIXED, &*HOT] {
        let mut kinds = HashSet::new();
        for (node, outcome) in tape.nodes.iter().zip(&tape.outcomes) {
            let Step::Tx { index } = node.step else { continue };
            let tx = &tape.bundle.blocks[node.block].txs[index];
            assert_eq!((outcome.gas, outcome.status == Status::Success), (tx.expected_gas, tx.expected_success));
            kinds.insert((tx.env.tx_type, tx.env.kind.is_create(), tx.expected_success));
        }
        if std::ptr::eq(tape, &*MIXED) {
            for kind in [(2, false, true), (2, false, false), (2, true, true), (3, false, true), (4, false, true)] {
                assert!(kinds.contains(&kind), "workload lacks {kind:?}");
            }
        }
    }
}

#[test]
fn unchanged_input_runs_nothing() {
    let answer = ask(&MIXED, "");
    assert_eq!((answer.executed, answer.skipped), (0, 0));
    // Writing the value a slot already holds is not a change either.
    let answer = ask(&MIXED, &format!("slot {} 0x2 0x3e5", pool(0)));
    assert_eq!(answer.executed, 0);
}

#[test]
fn fee_change_reaches_only_dependents() {
    let answer = ask(&MIXED, &format!("slot {} 0x2 0x3e0 @3", pool(0)));
    assert!(answer.changed(&MIXED).count() > 0);
    let txs = MIXED.nodes.iter().filter(|n| matches!(n.step, Step::Tx { .. })).count();
    assert!(answer.executed < txs / 3, "{} of {txs} re-executed", answer.executed);
    assert!(answer.outcomes.keys().all(|v| MIXED.nodes[*v as usize].block >= 3));
}

#[test]
fn hot_pool_change_reaches_the_whole_chain() {
    let answer = ask(&HOT, &format!("slot {} 0x2 0x3e0", pool(0)));
    let txs = HOT.nodes.iter().filter(|n| matches!(n.step, Step::Tx { .. })).count();
    assert!(answer.executed > txs * 3 / 4, "{} of {txs}", answer.executed);
}

#[test]
fn schedule_and_code_edits() {
    ask(&MIXED, "gas cold_storage_cost 4200");
    ask(&HOT, "gas cold_storage_cost 4200; gas cold_account_additional_cost 5000");
    ask(&MIXED, &format!("code {} 0x{}", token(0), hex::encode(token_code("1 POP"))));
    ask(&MIXED, &format!("code {} 0xfe @5", token(1)));
    // Code on an address that had none, and removal of code.
    ask(&MIXED, "code 0x00000000000000000000000000000000000abcde 0x00");
    ask(&MIXED, &format!("code {} 0x @2", pool(0)));
}

#[test]
fn builder_balance_and_nonce_chains() {
    let builder = MIXED.bundle.blocks[0].env.beneficiary;
    // The builder's own payments become unaffordable, then affordable again once fees accrue.
    ask(&MIXED, &format!("balance {builder} 0x0"));
    ask(&MIXED, &format!("balance {builder} 0x1 @6"));
    let last = MIXED.bundle.blocks[2].txs.len() - 1;
    ask(&MIXED, &format!("drop 2 {last}"));
    ask(&MIXED, "drop 0 0; drop 1 5; drop 1 6");
}

#[test]
fn random_edits_equal_full_replay() {
    for (tape, seed) in [(&*MIXED, 1), (&*HOT, 2)] {
        let mut rng = Rng(seed);
        let mut slots: Vec<_> = tape.slots.iter().filter(|(_, t)| !t.readers.is_empty()).map(|(k, _)| *k).collect();
        let mut users: Vec<_> = tape.infos.iter().filter(|(_, t)| !t.readers.is_empty()).map(|(k, _)| *k).collect();
        slots.sort_unstable();
        users.sort_unstable();
        for _ in 0..60 {
            let mut parts = Vec::new();
            for _ in 0..1 + rng.below(3) {
                let block = rng.below(tape.bundle.blocks.len());
                let tx = rng.below(tape.bundle.blocks[block].txs.len());
                parts.push(match rng.below(5) {
                    0 | 1 => {
                        let (a, k) = slots[rng.below(slots.len())];
                        format!("slot {a} {k:#x} {:#x} @{block}", rng.next() >> rng.below(64))
                    }
                    2 => format!("balance {} {:#x} @{block}", users[rng.below(users.len())], rng.next() >> rng.below(64)),
                    3 => format!("drop {block} {tx}"),
                    _ => format!("input {block} {tx} 0x{:064x}{:064x}", 1 + rng.below(500), rng.below(2)),
                });
            }
            ask(tape, &parts.join("; "));
        }
    }
}

/// Negative control: with dependency edges removed the comparison must fail.
#[test]
fn missing_dependencies_are_detected() {
    let mut broken = tape(6, 60, 8, 90);
    broken.slots.values_mut().for_each(|t| t.readers.clear());
    let edits = Edits::parse(&format!("slot {} 0x2 0x3e0", pool(0)), &broken.bundle).unwrap();
    let answer = broken.query(&edits).unwrap();
    assert!(compare(&broken, &edits, &answer).is_err());
}

/// Negative control: with builder fees not tracked the comparison must fail.
#[test]
fn missing_fee_credits_are_detected() {
    let mut broken = tape(6, 60, 8, 90);
    broken.infos.values_mut().for_each(|t| t.credits.clear());
    let edits = Edits::default();
    let answer = broken.query(&edits).unwrap();
    assert!(compare(&broken, &edits, &answer).is_err());
}

#[test]
fn bad_questions_are_errors() {
    for line in [
        "slot 0x1 0x2", "nonsense", "drop 99 0", "drop 0 9999", "slot 0x1 0x2 0x3 @99", "gas no_such_cost 1",
        "code 0x1 0xzz", "balance 0x112233445566778899aabbccddeeff00112233445566 0x1", "input 0 0", "slot 0x1 0x2 0x3 @x",
    ] {
        assert!(Edits::parse(line, &MIXED.bundle).is_err(), "{line} was accepted");
    }
}
