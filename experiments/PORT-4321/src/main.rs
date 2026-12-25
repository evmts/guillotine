//! Arc payment lane: a partial evaluator for the USDC contract Arc Mainnet ships in genesis.
//!
//! `arc-lane compile`   trace the deployed bytecode and list the residual programs
//! `arc-lane verify`    lockstep differential fuzz against the maintained comparator engine
//! `arc-lane controls`  prove that the fuzz detects deliberately broken lanes
//! `arc-lane bench`     original comparator loop, best revm loop and the lane on equal streams
//! `arc-lane preflight` dry-run a payout CSV (`address,usdc`) and report cost and failures
//! `arc-lane sample`    write a synthetic payout CSV to stdout

mod lane;
mod oracle;
mod trace;

use lane::{Defect, Lane};
use oracle::original::glue::{
    AUTHORITY, COINBASE, CONTROL, Db, Engine, Outcome, PRICE, Status, TOKEN, Tx, check_constants, delegate, deploy, fund, genesis,
    original_revm_ns, outcome, workload_codes,
};
use revm::{
    context::TxEnv,
    database_interface::DatabaseRef,
    primitives::{Address, B256, HashMap, U256, keccak256},
};
use std::{collections::BTreeMap, env, fs, hint::black_box, io::Write, time::Instant};

const USDC: u128 = 1_000_000_000_000_000_000;
const GAS_LIMIT: u64 = 200_000;
/// Limits close to a wallet's estimate: live Arc transfers leave 1% to 20% headroom.
const PAY_KNOWN: u64 = 50_000;
const PAY_NEW: u64 = 76_000;

/// splitmix64: seeds are printed so any failing stream can be replayed.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }

    fn pick<T: Copy>(&mut self, items: &[T]) -> T {
        items[self.below(items.len() as u64) as usize]
    }
}

fn person(i: u64) -> Address {
    Address::from_slice(&keccak256([b"arc-lane".as_slice(), &i.to_be_bytes()].concat())[12..])
}

fn word(a: Address) -> U256 {
    U256::from_be_bytes(a.into_word().0)
}

fn call(signature: &str, words: &[U256]) -> Vec<u8> {
    let mut out = keccak256(signature)[..4].to_vec();
    for w in words {
        out.extend_from_slice(&w.to_be_bytes::<32>());
    }
    out
}

fn transfer(to: Address, amount: U256) -> Vec<u8> {
    call("transfer(address,uint256)", &[word(to), amount])
}

fn token_tx(from: Address, nonce: u64, input: Vec<u8>) -> Tx {
    Tx { from, to: TOKEN, nonce, gas_limit: GAS_LIMIT, value: U256::ZERO, input }
}

/// Owner of the genesis `FiatTokenProxy` implementation (slot 0). Impersonated in simulation.
fn owner(db: &Db) -> Address {
    let slot = db.storage_ref(TOKEN, U256::ZERO).unwrap_or_else(|e| match e {});
    Address::from_word(B256::from(slot.to_be_bytes::<32>()))
}

fn nonce(db: &Db, a: Address) -> u64 {
    db.basic_ref(a).unwrap_or_else(|e| match e {}).map_or(0, |i| i.nonce)
}

/// Canonical state: empty accounts and zero slots are absent.
type Snapshot = BTreeMap<Address, (U256, u64, B256, BTreeMap<U256, U256>)>;

fn snapshot(db: &Db) -> Snapshot {
    let empty = keccak256([]);
    let mut out = BTreeMap::new();
    for (address, account) in &db.cache.accounts {
        let info = &account.info;
        let storage: BTreeMap<U256, U256> = account.storage.iter().filter(|(_, v)| !v.is_zero()).map(|(k, v)| (*k, *v)).collect();
        if info.balance.is_zero() && info.nonce == 0 && info.code_hash == empty && storage.is_empty() {
            continue;
        }
        out.insert(*address, (info.balance, info.nonce, info.code_hash, storage));
    }
    out
}

// ---------------------------------------------------------------------------------------
// Differential fuzz.
// ---------------------------------------------------------------------------------------

struct World {
    people: Vec<Address>,
    odd: Vec<Address>,
    owner: Address,
}

fn fuzz_world(rng: &mut Rng) -> (Db, World) {
    let mut db = genesis(true);
    let owner = owner(&db);
    let people: Vec<Address> = (0..24).map(person).collect();
    for (i, p) in people.iter().enumerate() {
        // A third is rich, a third can barely pay for gas, a third does not exist.
        match i % 3 {
            0 => fund(&mut db, *p, U256::from(1_000 * USDC)),
            1 => fund(&mut db, *p, U256::from(USDC / 100 + u128::from(rng.next()))),
            _ => {}
        }
    }
    fund(&mut db, owner, U256::from(1_000 * USDC));
    if rng.below(2) == 0 {
        fund(&mut db, COINBASE, U256::from(5 * USDC));
    }
    // Delegated accounts send and receive like plain ones; a contract cannot send.
    for (i, p) in people.iter().enumerate().skip(6).step_by(6).take(2) {
        delegate(&mut db, *p, person(i as u64 + 100), rng.below(3), U256::from(500 * USDC));
    }
    let small = |n: u8| Address::with_last_byte(n);
    let mut third = AUTHORITY;
    third.0.0[19] = 3;
    let odd = vec![Address::ZERO, small(1), small(4), small(0x11), small(0x12), TOKEN, AUTHORITY, CONTROL, third, COINBASE, owner];
    (db, World { people, odd, owner })
}

fn fuzz_tx(rng: &mut Rng, w: &World, db: &Db) -> Tx {
    let any = |rng: &mut Rng| if rng.below(8) == 0 { rng.pick(&w.odd) } else { rng.pick(&w.people) };
    let rich = |rng: &mut Rng| w.people[3 * rng.below(8) as usize];
    let mut from = if rng.below(4) == 0 { any(rng) } else { rich(rng) };
    let to = if rng.below(12) == 0 { from } else { any(rng) };
    let balance = db.basic_ref(from).unwrap_or_else(|e| match e {}).map_or(U256::ZERO, |i| i.balance);
    let amount = match rng.below(12) {
        0 => U256::ZERO,
        1 => U256::MAX,
        2 => U256::MAX / U256::from(1_000_000_000_000u64) + U256::from(rng.below(2)),
        3 => balance / U256::from(1_000_000_000_000u64),
        4 => U256::from(rng.next()),
        _ => U256::from(rng.below(3_000_000)),
    };
    let mut input = match rng.below(40) {
        0 => call("increaseAllowance(address,uint256)", &[word(to), amount]),
        1 => call("totalSupply()", &[]),
        2 => {
            from = w.owner;
            let roles = ["updatePauser(address)", "updateBlacklister(address)"];
            call(rng.pick(&roles), &[word(w.owner)])
        }
        3 => {
            from = w.owner;
            if rng.below(2) == 0 { call("pause()", &[]) } else { call("unpause()", &[]) }
        }
        4 | 5 => {
            from = w.owner;
            call("unpause()", &[])
        }
        6 => {
            from = w.owner;
            call("blacklist(address)", &[word(any(rng))])
        }
        7..=9 => {
            from = w.owner;
            call("unBlacklist(address)", &[word(any(rng))])
        }
        10..=12 => call("balanceOf(address)", &[word(to)]),
        13..=17 => call("approve(address,uint256)", &[word(to), amount]),
        18..=22 => call("transferFrom(address,address,uint256)", &[word(any(rng)), word(to), amount]),
        _ => transfer(to, amount),
    };
    match rng.below(60) {
        0 => input.truncate(rng.below(input.len() as u64 + 1) as usize),
        1 => input.extend_from_slice(&rng.next().to_be_bytes()),
        2 if input.len() > 20 => input[4 + rng.below(12) as usize] = 1,
        _ => {}
    }
    let gas_limit = match rng.below(12) {
        0 => 21_000 + rng.below(80_000),
        1 | 3 | 4 => 40_000 + rng.below(40_000),
        2 => 30_000_000,
        _ => GAS_LIMIT,
    };
    let value = if rng.below(60) == 0 { U256::from(rng.below(1_000)) } else { U256::ZERO };
    let skew = u64::from(rng.below(80) == 0);
    Tx { from, to: TOKEN, nonce: nonce(db, from) + skew, gas_limit, value, input }
}

#[derive(Default)]
struct Tally {
    txs: u64,
    compiled: u64,
    epochs: u64,
    status: BTreeMap<String, u64>,
}

fn check(seed: u64, lane: &Lane, at: usize, tx: &Tx, want: &Outcome, tally: &mut Tally) -> Result<(), String> {
    let kind = match &want.status {
        Status::Halt(_) => "halt".to_string(),
        Status::Rejected(_) => "rejected".to_string(),
        s => format!("{s:?}").to_lowercase(),
    };
    *tally.status.entry(kind).or_default() += 1;
    let got = lane.receipt(at, tx);
    if got != *want {
        return Err(format!("seed {seed} tx {at}: {tx:?}\n  want {want:?}\n  got  {got:?}"));
    }
    Ok(())
}

/// Run `n` transactions in lockstep. `Err` describes the first divergence.
fn lockstep(seed: u64, n: u64, defect: Defect, tally: &mut Tally) -> Result<(), String> {
    let mut rng = Rng(seed);
    let (db, world) = fuzz_world(&mut rng);
    let mut reference = Engine::new(db.clone());
    let mut lane = Lane::new(db, defect);
    let mut pending: Vec<(Tx, Outcome)> = Vec::new();
    for i in 0..n {
        let tx = fuzz_tx(&mut rng, &world, reference.db());
        let want = outcome(reference.run(tx.env()));
        reference.commit();
        pending.push((tx, want));
        // Batch sizes vary, so batches straddle administrative changes and new paths.
        if i + 1 < n && rng.below(12) != 0 {
            continue;
        }
        let txs: Vec<Tx> = pending.iter().map(|(tx, _)| tx.clone()).collect();
        let first = lane.len();
        lane.exec(&txs);
        for (at, (tx, want)) in pending.drain(..).enumerate() {
            check(seed, &lane, first + at, &tx, &want, tally)?;
        }
    }
    tally.txs += n;
    tally.compiled += lane.stats.compiled;
    tally.epochs += lane.stats.epochs;
    let (want, got) = (snapshot(&reference.into_db()), snapshot(&lane.into_db()));
    if want != got {
        let diff: Vec<_> = want.iter().filter(|(a, v)| got.get(*a) != Some(v)).map(|(a, _)| *a).collect();
        return Err(format!("seed {seed}: final state differs at {diff:?} ({} vs {} accounts)", want.len(), got.len()));
    }
    Ok(())
}

fn verify(seeds: u64, n: u64) {
    let mut tally = Tally::default();
    for seed in 0..seeds {
        if let Err(e) = lockstep(seed, n, Defect::None, &mut tally) {
            println!("DIVERGED {e}");
            std::process::exit(1);
        }
    }
    println!(
        "verify: {} transactions over {seeds} seeds, 0 divergences in status, gas, return data, logs or final state",
        tally.txs
    );
    println!(
        "  ran compiled: {} ({:.1}%), epochs: {}, reference outcomes: {:?}",
        tally.compiled,
        100.0 * tally.compiled as f64 / tally.txs as f64,
        tally.epochs,
        tally.status
    );
}

fn controls() {
    let mut failed = false;
    for defect in [Defect::GasOffByOne, Defect::NoGuards, Defect::NoInvalidation] {
        let mut caught = 0;
        let mut first = None;
        for seed in 0..20 {
            if let Err(e) = lockstep(seed, 2_000, defect, &mut Tally::default()) {
                caught += 1;
                first.get_or_insert(e.lines().next().unwrap_or_default().split(':').next().unwrap_or_default().to_string());
            }
        }
        println!("control {defect:?}: detected in {caught}/20 streams (first at {})", first.unwrap_or("none".into()));
        failed |= caught == 0;
    }
    if failed {
        std::process::exit(1);
    }
}

// ---------------------------------------------------------------------------------------
// Benchmarks.
// ---------------------------------------------------------------------------------------

struct Stream {
    name: &'static str,
    accounts: Vec<(Address, U256)>,
    txs: Vec<Tx>,
}

#[derive(Default)]
struct Nonces(HashMap<Address, u64>);

impl Nonces {
    fn take(&mut self, a: Address) -> u64 {
        let n = self.0.entry(a).or_default();
        *n += 1;
        *n - 1
    }
}

/// One treasury pays `n` distinct payees; half of them never held USDC before.
fn payroll(n: u64) -> Stream {
    let mut rng = Rng(1);
    let treasury = person(u64::MAX);
    let mut accounts = vec![(treasury, U256::from(100_000_000 * USDC))];
    accounts.extend((0..n).step_by(2).map(|i| (person(i), U256::from(USDC))));
    let txs = (0..n)
        .map(|i| {
            let gas_limit = if i % 2 == 0 { PAY_KNOWN } else { PAY_NEW };
            Tx { gas_limit, ..token_tx(treasury, i, transfer(person(i), U256::from(1 + rng.below(5_000_000)))) }
        })
        .collect();
    Stream { name: "payroll", accounts, txs }
}

/// 10,000 accounts paying each other: transfers, approvals, pulls and balance reads.
fn network(n: u64) -> Stream {
    let mut rng = Rng(2);
    let people: Vec<Address> = (0..10_000).map(person).collect();
    let mut nonces = Nonces::default();
    let txs = (0..n)
        .map(|_| {
            let (from, to) = (rng.pick(&people), rng.pick(&people));
            let amount = U256::from(1 + rng.below(2_000_000));
            let input = match rng.below(20) {
                0 | 1 => call("approve(address,uint256)", &[word(to), amount]),
                2 | 3 => call("transferFrom(address,address,uint256)", &[word(to), word(from), amount]),
                4 => call("balanceOf(address)", &[word(to)]),
                _ => transfer(to, amount),
            };
            let gas_limit = if input.starts_with(&transfer(to, amount)) { PAY_KNOWN } else { 80_000 };
            Tx { gas_limit, ..token_tx(from, nonces.take(from), input) }
        })
        .collect();
    Stream { name: "network", accounts: people.iter().map(|p| (*p, U256::from(1_000 * USDC))).collect(), txs }
}

/// `network` with overdrafts, blocklisted payees, uncompiled calls and an administrator
/// blocklisting someone every `admin` transactions, which ends the epoch.
fn hostile(name: &'static str, n: u64, admin: u64) -> Stream {
    let mut rng = Rng(3);
    let boss = owner(&genesis(true));
    let people: Vec<Address> = (0..10_000).map(person).collect();
    let mut nonces = Nonces::default();
    let mut txs = vec![token_tx(boss, nonces.take(boss), call("updateBlacklister(address)", &[word(boss)]))];
    while (txs.len() as u64) < n {
        if txs.len() as u64 % admin == 0 {
            // Only the upper half is ever blocklisted; only the lower half sends.
            let target = people[5_000 + rng.below(5_000) as usize];
            txs.push(token_tx(boss, nonces.take(boss), call("blacklist(address)", &[word(target)])));
            continue;
        }
        let (from, to) = (people[rng.below(5_000) as usize], rng.pick(&people));
        let input = match rng.below(20) {
            0 => call("increaseAllowance(address,uint256)", &[word(to), U256::from(5)]),
            1 | 2 => transfer(to, U256::from(1_000_000_000_000u64)),
            _ => transfer(to, U256::from(1 + rng.below(2_000_000))),
        };
        txs.push(token_tx(from, nonces.take(from), input));
    }
    let mut accounts: Vec<_> = people.iter().map(|p| (*p, U256::from(1_000 * USDC))).collect();
    accounts.push((boss, U256::from(1_000_000 * USDC)));
    Stream { name, accounts, txs }
}

fn stream_db(s: &Stream, preanalyze: bool) -> Db {
    let mut db = genesis(preanalyze);
    for (a, b) in &s.accounts {
        fund(&mut db, *a, *b);
    }
    db
}

fn digest(outcomes: impl Iterator<Item = Outcome>) -> B256 {
    let mut chain = B256::ZERO;
    for o in outcomes {
        chain = keccak256([chain.as_slice(), format!("{o:?}").as_bytes()].concat());
    }
    chain
}

struct Run {
    seconds: f64,
    receipts: B256,
    state: Snapshot,
    compiled: f64,
}

/// How the maintained comparator executes: `fresh` rebuilds the EVM per transaction over raw
/// bytecode (`revm-default`); otherwise one EVM over analyzed bytecode (`revm-tuned`). Both
/// commit to the database after every transaction.
fn run_original(s: &Stream, fresh: bool) -> Run {
    let envs: Vec<TxEnv> = s.txs.iter().map(Tx::env).collect();
    let mut engine = Engine::new(stream_db(s, !fresh));
    let mut results = Vec::with_capacity(envs.len());
    let t = Instant::now();
    for env in envs {
        if fresh {
            engine = Engine::new(engine.into_db());
        }
        results.push(engine.run(env));
        engine.commit();
    }
    let seconds = t.elapsed().as_secs_f64();
    let receipts = digest(results.into_iter().map(outcome));
    Run { seconds, receipts, state: snapshot(&engine.into_db()), compiled: 0.0 }
}

/// Best single-thread arrangement of the same engine: journal kept hot, one final commit.
fn run_best_revm(s: &Stream) -> Run {
    let envs: Vec<TxEnv> = s.txs.iter().map(Tx::env).collect();
    let mut engine = Engine::new(stream_db(s, true));
    let mut results = Vec::with_capacity(envs.len());
    let t = Instant::now();
    for env in envs {
        results.push(engine.run(env));
    }
    engine.commit();
    let seconds = t.elapsed().as_secs_f64();
    let receipts = digest(results.into_iter().map(outcome));
    Run { seconds, receipts, state: snapshot(&engine.into_db()), compiled: 0.0 }
}

/// The lane, cold: tracing, compiling and the final flush are inside the timing. With
/// `materialize`, so is building every full receipt the revm runs build.
fn run_lane(s: &Stream, materialize: bool) -> Run {
    let mut lane = Lane::new(stream_db(s, true), Defect::None);
    let t = Instant::now();
    let mut total = 0;
    lane.exec(&s.txs);
    if materialize {
        for (i, tx) in s.txs.iter().enumerate() {
            total += black_box(lane.receipt(i, tx)).logs.len();
        }
    }
    black_box(total);
    let receipts_at = t.elapsed().as_secs_f64();
    let receipts = digest(s.txs.iter().enumerate().map(|(i, tx)| lane.receipt(i, tx)));
    let compiled = lane.stats.compiled as f64 / s.txs.len() as f64;
    let t = Instant::now();
    let db = lane.into_db();
    let seconds = receipts_at + t.elapsed().as_secs_f64();
    Run { seconds, receipts, state: snapshot(&db), compiled }
}

fn bench(n: u64, reps: usize) {
    let streams = [payroll(n), network(n), hostile("hostile", n, 1_000), hostile("thrash", n / 10, 4)];
    println!("| stream | txs | engine | median tx/s | min..max tx/s | us/tx | vs best revm | compiled |");
    println!("| :--- | ---: | :--- | ---: | ---: | ---: | ---: | ---: |");
    for s in &streams {
        type Runner = (&'static str, fn(&Stream) -> Run);
        let engines: [Runner; 5] = [
            ("original revm-default loop", |s| run_original(s, true)),
            ("original revm-tuned loop", |s| run_original(s, false)),
            ("best revm loop", run_best_revm),
            ("lane, full receipts", |s| run_lane(s, true)),
            ("lane, compact receipts", |s| run_lane(s, false)),
        ];
        let mut times: Vec<Vec<f64>> = vec![Vec::new(); engines.len()];
        let mut compiled = [0.0; 5];
        let mut reference: Option<Run> = None;
        for _ in 0..reps {
            for (e, (name, run)) in engines.iter().enumerate() {
                let r = run(s);
                times[e].push(r.seconds);
                compiled[e] = r.compiled;
                match &reference {
                    None => reference = Some(r),
                    Some(want) => {
                        assert_eq!(want.receipts, r.receipts, "{}: {name} receipts differ", s.name);
                        assert!(want.state == r.state, "{}: {name} final state differs", s.name);
                    }
                }
            }
        }
        for t in &mut times {
            t.sort_by(f64::total_cmp);
        }
        let count = s.txs.len() as f64;
        let best = times[2][reps / 2];
        for (e, (name, _)) in engines.iter().enumerate() {
            let t = &times[e];
            println!(
                "| {} | {} | {name} | {:.0} | {:.0}..{:.0} | {:.3} | {:.2}x | {:.2}% |",
                s.name,
                s.txs.len(),
                count / t[reps / 2],
                count / t[reps - 1],
                count / t[0],
                t[reps / 2] * 1e6 / count,
                best / t[reps / 2],
                100.0 * compiled[e],
            );
        }
    }
    println!("\nAll engines agreed on every receipt and on the full final state of each stream.");
}

// ---------------------------------------------------------------------------------------
// Compile report.
// ---------------------------------------------------------------------------------------

fn compile() {
    println!("| selector | outcome | execution gas | EVM instructions traced | per epoch | per account | per tx | logs | writes |");
    println!("| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");
    let mut db = genesis(true);
    let (a, b, c) = (person(0), person(1), person(2));
    for p in [a, b] {
        fund(&mut db, p, U256::from(100 * USDC));
    }
    let code_at = |i: usize| Address::with_last_byte(0xc0 + i as u8);
    for (i, (_, code)) in workload_codes().iter().enumerate() {
        deploy(&mut db, code_at(i), code);
    }
    let mut lane = Lane::new(db, Defect::None);
    let m = U256::from(1_000_000);
    let calls = [
        transfer(b, m),
        transfer(c, m),
        transfer(b, U256::from(1_000 * 1_000_000u64)),
        call("approve(address,uint256)", &[word(b), m]),
        call("balanceOf(address)", &[word(b)]),
    ];
    for (n, input) in calls.into_iter().enumerate() {
        lane.exec(&[token_tx(a, n as u64, input)]);
    }
    lane.exec(&[token_tx(b, 0, call("transferFrom(address,address,uint256)", &[word(a), word(c), m / U256::from(2)]))]);
    for (i, _) in workload_codes().iter().enumerate() {
        lane.exec(&[Tx { to: code_at(i), gas_limit: 1_000_000, ..token_tx(b, 1 + i as u64, Vec::new()) }]);
    }
    for line in lane.describe() {
        println!("{line}");
    }
    for r in &lane.stats.refused {
        println!("refused: {r}");
    }
    println!("\nThe last {} rows are the comparator's compute workloads, in order: {}.", workload_codes().len(), workload_codes().map(|c| c.0).join(", "));
}

// ---------------------------------------------------------------------------------------
// Payout preflight.
// ---------------------------------------------------------------------------------------

fn parse_usdc(text: &str) -> Option<U256> {
    let (whole, frac) = text.split_once('.').unwrap_or((text, ""));
    if whole.is_empty() || frac.len() > 6 || !text.bytes().all(|b| b.is_ascii_digit() || b == b'.') {
        return None;
    }
    let digits = format!("{whole}{frac:0<6}");
    U256::from_str_radix(&digits, 10).ok()
}

fn usdc(native: U256) -> String {
    let micro = native / U256::from(1_000_000_000_000u64);
    let (whole, frac) = micro.div_rem(U256::from(1_000_000));
    format!("{whole}.{:06}", frac.to::<u64>())
}

fn reason(o: &Outcome) -> String {
    match &o.status {
        Status::Revert if o.output.len() >= 68 => {
            let len = U256::from_be_slice(&o.output[36..68]).saturating_to::<usize>().min(o.output.len() - 68);
            String::from_utf8_lossy(&o.output[68..68 + len]).into_owned()
        }
        s => format!("{s:?}"),
    }
}

/// `funding` is the treasury balance in USDC; `blocked` lines are payees blocklisted first.
fn preflight(path: &str, funding: &str, use_revm: bool) {
    let text = fs::read_to_string(path).unwrap_or_else(|e| panic!("cannot read {path}: {e}"));
    let treasury = person(u64::MAX);
    let mut db = genesis(true);
    let boss = owner(&db);
    let start = parse_usdc(funding).expect("funding is a USDC amount") * U256::from(1_000_000_000_000u64);
    fund(&mut db, treasury, start);
    fund(&mut db, boss, U256::from(USDC));
    let (mut lines, mut txs, mut bad) = (Vec::new(), Vec::new(), Vec::new());
    let mut setup = Vec::new();
    for (i, line) in text.lines().enumerate() {
        let mut parts = line.split(',').map(str::trim);
        let payee: Option<Address> = parts.next().and_then(|a| a.parse().ok());
        match (payee, parts.next()) {
            (Some(payee), Some("BLOCKLISTED")) => setup.push(call("blacklist(address)", &[word(payee)])),
            (Some(payee), Some(amount)) if parse_usdc(amount).is_some() => {
                let amount = parse_usdc(amount).expect("checked by the match guard");
                txs.push(token_tx(treasury, txs.len() as u64, transfer(payee, amount)));
                lines.push(i + 1);
            }
            _ => bad.push(i + 1),
        }
    }
    if !setup.is_empty() {
        setup.insert(0, call("updateBlacklister(address)", &[word(boss)]));
    }
    let mut engine = Engine::new(db);
    for (n, input) in setup.into_iter().enumerate() {
        let o = outcome(engine.run(token_tx(boss, n as u64, input).env()));
        assert_eq!(o.status, Status::Success, "administrator setup failed: {}", reason(&o));
        engine.commit();
    }
    let db = engine.into_db();
    let t = Instant::now();
    let mut failures = Vec::new();
    let (mut gas, mut paid) = (0u64, 0u64);
    let mut note = |i: usize, o: Outcome| {
        gas += o.gas_used;
        if o.status == Status::Success { paid += 1 } else { failures.push((lines[i], reason(&o))) }
    };
    let db = if use_revm {
        let mut engine = Engine::new(db);
        for (i, tx) in txs.iter().enumerate() {
            note(i, outcome(engine.run(tx.env())));
        }
        engine.commit();
        engine.into_db()
    } else {
        let mut lane = Lane::new(db, Defect::None);
        lane.exec(&txs);
        for (i, tx) in txs.iter().enumerate() {
            note(i, lane.receipt(i, tx));
        }
        lane.into_db()
    };
    let seconds = t.elapsed().as_secs_f64();
    let left = db.basic_ref(treasury).unwrap_or_else(|e| match e {}).map_or(U256::ZERO, |i| i.balance);
    println!("engine            {}", if use_revm { "revm (best loop)" } else { "lane" });
    println!("payouts           {} read, {} unreadable lines", txs.len(), bad.len());
    println!("would settle      {paid}");
    println!("would fail        {}", failures.len());
    println!("gas               {gas}");
    println!("network fees      {} USDC at 25 gwei", usdc(U256::from(gas) * U256::from(PRICE)));
    println!("treasury after    {} USDC", usdc(left));
    println!("blocks needed     {} at 30M gas", gas.div_ceil(30_000_000));
    println!("simulated in      {:.3} s ({:.0} payouts/s)", seconds, txs.len() as f64 / seconds);
    let mut why: BTreeMap<&str, Vec<usize>> = BTreeMap::new();
    for (line, r) in &failures {
        why.entry(r).or_default().push(*line);
    }
    for (r, at) in why {
        println!("  fails: {} x {r:?}, first lines {:?}", at.len(), &at[..at.len().min(5)]);
    }
}

fn sample(n: u64) {
    let mut rng = Rng(7);
    let mut out = std::io::stdout().lock();
    for i in 0..n {
        let line = match i {
            2 => format!("{},BLOCKLISTED\n", person(5)),
            _ if i % 50_000 == 49_999 => format!("{},{}\n", person(i), 9_000_000_000u64),
            _ if i % 100_000 == 77 => format!("{},3.5\n", Address::ZERO),
            _ if i % 200_000 == 5 => format!("{},12.25\n", person(5)),
            _ => format!("{},{}.{:06}\n", person(i), rng.below(900), rng.below(1_000_000)),
        };
        out.write_all(line.as_bytes()).expect("write sample to stdout");
    }
}

fn main() {
    check_constants();
    let args: Vec<String> = env::args().skip(1).collect();
    let text = |i: usize, default: &str| args.get(i).cloned().unwrap_or_else(|| default.to_string());
    let number = |i: usize, default: u64| args.get(i).map_or(default, |a| a.parse().expect("numeric argument"));
    match args.first().map(String::as_str) {
        Some("compile") => compile(),
        Some("verify") => verify(number(1, 200), number(2, 2_000)),
        Some("controls") => controls(),
        Some("bench") => bench(number(1, 200_000), number(2, 3) as usize),
        Some("workload") => {
            let (gas, fresh, tuned) = original_revm_ns(&text(1, "usdc_erc20_transfer_6dec"));
            println!("maintained comparator timing: gas {gas}, revm-default {fresh:.0} ns, revm-tuned {tuned:.0} ns");
        }
        Some("sample") => sample(number(1, 1_000_000)),
        Some("preflight") => preflight(&text(1, "payouts.csv"), &text(2, "1000000000"), text(3, "lane") == "revm"),
        _ => {
            eprintln!("usage: arc-lane compile | verify [seeds] [txs] | controls | bench [txs] [reps] | workload [name] | sample [n] | preflight <csv> [treasury usdc] [lane|revm]");
            std::process::exit(2);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Run `txs` through both engines, in one lane batch, and return the agreed outcomes.
    fn agree(db: Db, txs: &[Tx]) -> (Vec<Outcome>, lane::Stats) {
        let mut reference = Engine::new(db.clone());
        let mut lane = Lane::new(db, Defect::None);
        lane.exec(txs);
        let outcomes: Vec<Outcome> = txs
            .iter()
            .enumerate()
            .map(|(i, tx)| {
                let want = outcome(reference.run(tx.env()));
                reference.commit();
                assert_eq!(lane.receipt(i, tx), want, "transaction {i}");
                want
            })
            .collect();
        let stats = lane.stats.clone();
        assert!(snapshot(&reference.into_db()) == snapshot(&lane.into_db()), "final state differs");
        (outcomes, stats)
    }

    fn funded(who: &[Address]) -> Db {
        let mut db = genesis(true);
        for a in who {
            fund(&mut db, *a, U256::from(100 * USDC));
        }
        db
    }

    #[test]
    fn transfer_gas_matches_the_maintained_workloads() {
        let (a, b, c) = (Address::with_last_byte(1).create(0), person(1), person(2));
        let txs: Vec<Tx> = (0..4).map(|n| token_tx(a, n, transfer(if n < 2 { b } else { c }, U256::from(2_288_228)))).collect();
        let (out, stats) = agree(funded(&[a, b]), &txs);
        // Same path as `usdc_erc20_transfer_6dec` and `.._new_account`: 25,000 gas apart.
        assert_eq!(out[2].gas_used - out[1].gas_used, 25_000);
        assert_eq!((out[0].gas_used, out[3].gas_used), (out[1].gas_used, out[1].gas_used));
        assert_eq!((stats.compiled, stats.interpreted), (2, 2));
    }

    /// Two live Arc Mainnet transactions, as recorded in `src/chains/arc/host_usdc_test.zig`.
    #[test]
    fn compiled_paths_reproduce_mainnet_transactions() {
        let word = |hex: &str| U256::from_str_radix(hex, 16).unwrap();
        let who = |hex: &str| hex.parse::<Address>().unwrap();
        let (a, b) = (person(0), person(1));
        let (from, to) = (who("0xabb2b9f68e78895de8d108c393cf72695b816f42"), who("0x8f811d0f6628cf282dc9195178518dac440d318e"));
        let own = who("0x9f96307675678b23c0436844a3f5f971d6269445");
        let mut db = funded(&[a]);
        // Live proxy storage that differs from genesis: pauser, blacklister, master minter.
        for (slot, value) in [
            (1, "51fa31e029abf0ce307bca9ee6bf48aed6345212"),
            (2, "2a2b7ff330f15f9a8c52af5fec27d775f5138467"),
            (8, "15a6e6899ad7387ee1aae23041e3eb29ba11140e3"),
        ] {
            db.insert_account_storage(TOKEN, U256::from(slot), word(value)).unwrap_or_else(|e| match e {});
        }
        delegate(&mut db, b, person(9), 1, U256::ZERO);
        delegate(&mut db, from, who("0x63c0c19a282a1b52b07dd5a65b58948a07dae32b"), 0xe1f, word("4128a84e9311531da3"));
        delegate(&mut db, to, who("0xccdd769b4946ffa1f2ca06ee022d0b8df068547d"), 1, U256::ZERO);
        delegate(&mut db, own, who("0x1c08930b2d330447e6c05b5be8c4caf172b4a174"), 2, word("29a5aac2b804c000"));
        // Two foreign transfers teach the lane the paths; the live ones must then run compiled.
        let txs = [
            token_tx(a, 0, transfer(b, U256::from(1))),
            token_tx(a, 1, transfer(a, U256::from(1))),
            Tx { gas_limit: 0xc0ba, ..token_tx(from, 0xe1f, transfer(to, word("22ea64"))) },
            Tx { gas_limit: 0xc9e2, ..token_tx(own, 2, transfer(own, word("2dc1be"))) },
        ];
        let (out, stats) = agree(db.clone(), &txs);
        assert_eq!((stats.compiled, stats.interpreted), (2, 2), "{stats:?}");
        assert_eq!((out[2].gas_used, out[2].logs.len()), (48_950, 2));
        assert_eq!((out[3].gas_used, out[3].logs.len()), (42_694, 1));
        let mut lane = Lane::new(db, Defect::None);
        lane.exec(&txs);
        let after = snapshot(&lane.into_db());
        assert_eq!(after[&from].0, word("4108e28a56802da1a3"));
        assert_eq!(after[&to].0, word("1fc16b3e111a4000"));
    }

    /// Every gas limit around the out-of-gas boundary, and the least limit that compiles.
    #[test]
    fn gas_limit_boundary_is_exact() {
        let (a, b, c) = (person(0), person(1), person(2));
        let db = funded(&[a, b]);
        let m = U256::from(1_000_000);
        let twice = |input: Vec<u8>| (input.clone(), input);
        let calls = [
            twice(transfer(b, m)),
            (transfer(c, m), transfer(person(3), m)),
            twice(transfer(a, m)),
            twice(transfer(b, m * m)),
            (call("approve(address,uint256)", &[word(b), m]), call("approve(address,uint256)", &[word(c), m])),
            twice(call("balanceOf(address)", &[word(b)])),
        ];
        for (first, second) in calls {
            let probe = |gas_limit| Tx { gas_limit, ..token_tx(a, 1, second.clone()) };
            let run = |gas_limit| agree(db.clone(), &[token_tx(a, 0, first.clone()), probe(gas_limit)]);
            let (full, _) = run(GAS_LIMIT);
            let same = |limit: u64| {
                let (out, stats) = run(limit);
                (out[1] == full[1], stats.compiled == 1)
            };
            assert!(same(GAS_LIMIT).1);
            let mut least = None;
            for limit in full[1].gas_used.saturating_sub(300)..full[1].gas_used + 1_200 {
                let (equal, compiled) = same(limit);
                assert!(equal || !compiled);
                if compiled && least.is_none() {
                    least = Some(limit);
                    assert!(!same(limit - 1).0, "limit {} works interpreted but not compiled", limit - 1);
                }
            }
            assert!(least.is_some());
        }
    }

    #[test]
    fn pausing_in_the_middle_of_a_batch_stops_compiled_transfers() {
        let (a, b) = (person(0), person(1));
        let db = funded(&[a, b]);
        let boss = owner(&db);
        let mut db = db;
        fund(&mut db, boss, U256::from(100 * USDC));
        let pay = |n| token_tx(a, n, transfer(b, U256::from(5)));
        let admin = |n, input| token_tx(boss, n, input);
        let txs = vec![
            admin(0, call("updatePauser(address)", &[word(boss)])),
            pay(0),
            pay(1),
            admin(1, call("pause()", &[])),
            pay(2),
            pay(3),
            admin(2, call("unpause()", &[])),
            pay(4),
            pay(5),
        ];
        let (out, _) = agree(db, &txs);
        let kinds: Vec<bool> = out.iter().map(|o| o.status == Status::Success).collect();
        assert_eq!(kinds, [true, true, true, true, false, false, true, true, true]);
        assert_eq!(reason(&out[5]), "Pausable: paused");
    }

    #[test]
    fn aliased_accounts_settle_like_the_interpreter() {
        let (a, b) = (person(0), person(1));
        let mut txs = Vec::new();
        // Self-payment, payment to and from the fee recipient, and to the token itself.
        for (n, to) in [b, a, a, COINBASE, COINBASE, TOKEN, TOKEN, b, a, COINBASE].into_iter().enumerate() {
            txs.push(token_tx(a, n as u64, transfer(to, U256::from(7))));
        }
        for (n, to) in [b, b, COINBASE, COINBASE, a].into_iter().enumerate() {
            txs.push(token_tx(COINBASE, n as u64, transfer(to, U256::from(7))));
        }
        let (_, stats) = agree(funded(&[a, b, COINBASE]), &txs);
        assert!(stats.compiled >= 4, "{stats:?}");
    }

    #[test]
    fn random_streams_agree_and_broken_lanes_are_caught() {
        for seed in 1_000..1_020 {
            lockstep(seed, 1_000, Defect::None, &mut Tally::default()).unwrap();
        }
        for defect in [Defect::GasOffByOne, Defect::NoGuards, Defect::NoInvalidation] {
            assert!((0..5).any(|seed| lockstep(seed, 2_000, defect, &mut Tally::default()).is_err()), "{defect:?}");
        }
    }

    #[test]
    fn payout_amounts_parse_exactly() {
        assert_eq!(parse_usdc("12.25"), Some(U256::from(12_250_000)));
        assert_eq!(parse_usdc("0.000001"), Some(U256::ONE));
        for bad in ["", ".5", "1.0000001", "-1", "1e6", "1.2.3"] {
            assert_eq!(parse_usdc(bad), None, "{bad}");
        }
    }
}
