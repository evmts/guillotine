//! Replays a block window from a ledger of per-step writes, so any step can run alone and all steps
//! can run at once. See README.md.
mod exec;
mod format;
mod generate;
#[cfg(test)]
mod tests;
mod world;

use exec::{Chain, Finding, Serial};
use format::{Bundle, Kind, LEDGER_SCHEMA, Ledger, Result, Step, Writes};
use serde_json::json;
use std::{path::Path, sync::Arc, time::Instant};
use world::World;

const USAGE: &str = "usage:
  generate mixed|hot|tiny <blocks> <txs per block> <seed> <bundle>
  resolve <fetched bundle> <bundle>
  record <bundle> <ledger> [--fault <block>:<tx>]...
  verify <bundle> <ledger> [threads]
  serial <bundle> <ledger>
  tx <bundle> <ledger> <block> <tx>
  bench <bundle> <ledger> <iterations> <out.json>";

fn ms(start: Instant) -> f64 {
    start.elapsed().as_secs_f64() * 1000.0
}

fn load(bundle: &str) -> Result<(Bundle, Chain)> {
    let bundle: Bundle = format::read(Path::new(bundle))?;
    bundle.check()?;
    let chain = Chain::new(&bundle)?;
    Ok((bundle, chain))
}

fn load_ledger(path: &str, chain: &Chain) -> Result<Ledger> {
    let ledger: Ledger = format::read(Path::new(path))?;
    let same = ledger.steps.iter().map(|step| (step.block, step.kind)).eq(chain.steps.iter().copied());
    if ledger.schema != LEDGER_SCHEMA || !same {
        return Err("the ledger does not cover exactly the steps of this bundle".into());
    }
    Ok(ledger)
}

/// Transactions whose claimed status or gas differs from the receipt. This is the only check the
/// existing runners make.
fn receipts(bundle: &Bundle, ledger: &Ledger) -> usize {
    let wrong = ledger.steps.iter().filter(|step| match step.kind {
        Kind::Tx(tx) => {
            let tx = &bundle.blocks[step.block].transactions[tx];
            (step.status, step.gas) != (tx.expected_status, tx.expected_gas_used)
        }
        _ => false,
    });
    wrong.count()
}

/// Differences between two write sets, one line each.
fn differences(claimed: &Writes, executed: &Writes) -> Vec<String> {
    let mut lines = Vec::new();
    let accounts: std::collections::BTreeSet<_> =
        claimed.accounts.keys().chain(executed.accounts.keys()).collect();
    for address in accounts {
        let show = |writes: &Writes| {
            writes.accounts.get(address).map_or("unchanged".into(), |(balance, nonce, code)| {
                format!("balance {balance} nonce {nonce} code {code}")
            })
        };
        let (a, b) = (show(claimed), show(executed));
        if a != b {
            lines.push(format!("account {address}\n      claimed  {a}\n      executed {b}"));
        }
    }
    let slots: std::collections::BTreeSet<_> = claimed.slots.keys().chain(executed.slots.keys()).collect();
    for slot in slots {
        let show = |writes: &Writes| writes.slots.get(slot).map_or("unchanged".into(), |value| value.to_string());
        let (a, b) = (show(claimed), show(executed));
        if a != b {
            lines.push(format!("slot {} {}\n      claimed  {a}\n      executed {b}", slot.0, slot.1));
        }
    }
    lines
}

fn name(bundle: &Bundle, step: &Step) -> String {
    let block = bundle.blocks[step.block].number;
    match step.kind {
        Kind::Begin => format!("block {block} opening system calls"),
        Kind::Tx(tx) => format!("block {block} tx {tx}"),
        Kind::End => format!("block {block} withdrawals and closing system calls"),
    }
}

fn explain(bundle: &Bundle, findings: &[Finding]) {
    for finding in findings.iter().take(10) {
        println!("  {}", name(bundle, &finding.claimed));
        match &finding.executed {
            Err(err) => println!("    could not run: {err}"),
            Ok(executed) => {
                let (a, b) = (&finding.claimed, executed);
                if (a.status, a.gas) != (b.status, b.gas) {
                    println!("    claimed status {} gas {}, executed status {} gas {}", a.status, a.gas, b.status, b.gas);
                }
                for line in differences(&a.writes, &b.writes) {
                    println!("    {line}");
                }
            }
        }
    }
    if findings.len() > 10 {
        println!("  and {} more", findings.len() - 10);
    }
}

/// Steps whose writes differ when one database replays in order, the conventional way to compare.
fn serial_flags(bundle: &Bundle, chain: &Chain, ledger: &Ledger) -> Result<Vec<usize>> {
    let mut serial = Serial::new(&Arc::new(World::new(bundle)?));
    let mut flags = Vec::new();
    for (step, claimed) in ledger.steps.iter().enumerate() {
        let receipt = serial.step(chain, step)?;
        if receipt != (claimed.status, claimed.gas) || serial.changes()? != claimed.writes {
            flags.push(step);
        }
    }
    Ok(flags)
}

/// Writes `step`'s expected receipts into a generated bundle.
fn fill(bundle: &mut Bundle, ledger: &Ledger) {
    for step in &ledger.steps {
        let block = &mut bundle.blocks[step.block];
        if let Kind::Tx(tx) = step.kind {
            block.transactions[tx].expected_status = step.status;
            block.transactions[tx].expected_gas_used = step.gas;
            block.gas_used += step.gas;
            bundle.total_gas_used += step.gas;
        }
    }
}

fn median(mut samples: Vec<f64>) -> f64 {
    samples.sort_by(f64::total_cmp);
    samples[samples.len() / 2]
}

fn bench(bundle: &Bundle, chain: &Chain, ledger: &Ledger, iterations: usize) -> Result<serde_json::Value> {
    let (mut plain, mut diffed, mut recorded, mut indexed) = (vec![], vec![], vec![], vec![]);
    let threads = [1, 2, 4];
    let mut parallel = vec![vec![]; threads.len()];
    let base = Arc::new(World::new(bundle)?);
    let world = Arc::new(World::with_ledger(bundle, ledger)?);
    for round in 0..=iterations {
        let start = Instant::now();
        let mut serial = Serial::new(&base);
        for step in 0..chain.steps.len() {
            if serial.step(chain, step)? != (ledger.steps[step].status, ledger.steps[step].gas) {
                return Err("serial receipt mismatch while timing".into());
            }
        }
        let first = ms(start);
        let start = Instant::now();
        let flags = serial_flags(bundle, chain, ledger)?;
        let second = ms(start);
        let start = Instant::now();
        exec::record(bundle, chain, &[], "ethrex")?;
        let third = ms(start);
        let start = Instant::now();
        World::with_ledger(bundle, ledger)?;
        let fourth = ms(start);
        let mut fifth = Vec::new();
        for count in threads {
            let (findings, elapsed) = exec::verify(chain, &world, ledger, count);
            if !findings.is_empty() || !flags.is_empty() {
                return Err("mismatch while timing".into());
            }
            fifth.push(elapsed.as_secs_f64() * 1000.0);
        }
        if round > 0 {
            plain.push(first);
            diffed.push(second);
            recorded.push(third);
            indexed.push(fourth);
            for (samples, sample) in parallel.iter_mut().zip(fifth) {
                samples.push(sample);
            }
        }
    }
    // Reaching one transaction: the ledger runs only it; one long-lived database runs its prefix.
    let targets: Vec<usize> = (1..=20).map(|n| n * chain.steps.len() / 20 - 2).collect();
    let mut alone = Vec::new();
    for _ in 0..50 {
        for &step in &targets {
            let start = Instant::now();
            exec::replay(chain, &world, step)?;
            alone.push(ms(start));
        }
    }
    let mut prefix = Vec::new();
    for &target in &targets {
        let mut serial = Serial::new(&base);
        let start = Instant::now();
        for step in 0..=target {
            serial.step(chain, step)?;
        }
        prefix.push(ms(start));
    }
    alone.sort_by(f64::total_cmp);
    let verified: Vec<_> = threads.iter().zip(parallel).map(|(n, samples)| json!({"threads": n, "ms": median(samples)})).collect();
    Ok(json!({
        "steps": chain.steps.len(), "transactions": bundle.total_transactions, "gas": bundle.total_gas_used,
        "iterations": iterations, "versions": world.versions(),
        "serial_ms": median(plain), "serial_with_diffs_ms": median(diffed),
        "record_ms": median(recorded), "index_ms": median(indexed), "verify": verified,
        "one_tx_ledger_median_ms": alone[alone.len() / 2], "one_tx_ledger_p99_ms": alone[alone.len() * 99 / 100],
        "one_tx_serial_prefix_median_ms": median(prefix.clone()),
        "one_tx_serial_prefix_max_ms": prefix.iter().copied().fold(0.0, f64::max),
    }))
}

/// Returns whether the command found a mismatch.
fn run(args: &[&str]) -> Result<bool> {
    match args {
        ["generate", shape, blocks, txs, seed, out] => {
            let mut bundle = generate::bundle(shape.parse()?, blocks.parse()?, txs.parse()?, seed.parse()?)?;
            let chain = Chain::new(&bundle)?;
            let ledger = exec::record(&bundle, &chain, &[], "ethrex")?;
            fill(&mut bundle, &ledger);
            let failed = ledger.steps.iter().filter(|step| !step.status).count();
            println!("{} transactions, {failed} failing, {} gas", bundle.total_transactions, bundle.total_gas_used);
            format::write(Path::new(out), &bundle)?;
        }
        ["resolve", input, out] => {
            let (bundle, chain) = load(input)?;
            format::write(Path::new(out), &exec::resolve(&bundle, &chain)?)?;
        }
        ["record", bundle, out, faults @ ..] => {
            let (bundle, chain) = load(bundle)?;
            let late = bundle.accounts.iter().any(|account| {
                let start = |place: (usize, usize)| place == (0, 0);
                (!account.exact_pre_start && !start((account.first_block, account.first_tx)))
                    || account.storage.iter().any(|slot| !start((slot.2, slot.3)))
            });
            if late {
                return Err("the bundle holds mid-window values; run `resolve` on it first".into());
            }
            let mut steps = Vec::new();
            for pair in faults.chunks(2) {
                let ["--fault", place] = pair else { return Err(USAGE.into()) };
                let (block, tx) = place.split_once(':').ok_or(USAGE)?;
                let wanted = (block.parse()?, Kind::Tx(tx.parse()?));
                steps.push(chain.steps.iter().position(|step| *step == wanted).ok_or("no such transaction")?);
            }
            let engine = if steps.is_empty() { "ethrex" } else { "ethrex with injected faults" };
            let ledger = exec::record(&bundle, &chain, &steps, engine)?;
            let wrong = receipts(&bundle, &ledger);
            println!("{engine}: {} of {} receipts exact", bundle.total_transactions - wrong, bundle.total_transactions);
            if steps.is_empty() {
                // Independent of versioned state: one long-lived database must end the same way.
                let mut serial = Serial::new(&Arc::new(World::new(&bundle)?));
                for step in 0..chain.steps.len() {
                    serial.step(&chain, step)?;
                }
                let world = World::with_ledger(&bundle, &ledger)?;
                let (accounts, slots) = exec::same_end(&ledger, &world, &serial.touched())?;
                println!("final state equals one long-lived database: {accounts} accounts, {slots} slots");
            }
            format::write(Path::new(out), &ledger)?;
            return Ok(wrong > 0);
        }
        ["verify", bundle, ledger, rest @ ..] => {
            let threads = match rest {
                [] => std::thread::available_parallelism()?.get(),
                [count] => count.parse()?,
                _ => return Err(USAGE.into()),
            };
            if threads == 0 {
                return Err("at least one thread is needed".into());
            }
            let (bundle, chain) = load(bundle)?;
            let ledger = load_ledger(ledger, &chain)?;
            let world = Arc::new(World::with_ledger(&bundle, &ledger)?);
            let wrong = receipts(&bundle, &ledger);
            let (findings, elapsed) = exec::verify(&chain, &world, &ledger, threads);
            println!(
                "{}: {} steps on {threads} threads in {:.1} ms; {wrong} receipts differ; {} steps wrong",
                ledger.engine, chain.steps.len(), elapsed.as_secs_f64() * 1000.0, findings.len(),
            );
            explain(&bundle, &findings);
            return Ok(wrong > 0 || !findings.is_empty());
        }
        ["serial", bundle, ledger] => {
            let (bundle, chain) = load(bundle)?;
            let ledger = load_ledger(ledger, &chain)?;
            let flags = serial_flags(&bundle, &chain, &ledger)?;
            println!("{}: serial comparison flags {} steps", ledger.engine, flags.len());
            if let Some(first) = flags.first() {
                println!("  first: {}", name(&bundle, &ledger.steps[*first]));
            }
            return Ok(!flags.is_empty());
        }
        ["tx", bundle, ledger, block, tx] => {
            let (bundle, chain) = load(bundle)?;
            let ledger = load_ledger(ledger, &chain)?;
            let world = Arc::new(World::with_ledger(&bundle, &ledger)?);
            let wanted = (block.parse()?, Kind::Tx(tx.parse()?));
            let step = chain.steps.iter().position(|step| *step == wanted).ok_or("no such transaction")?;
            let start = Instant::now();
            let executed = exec::replay(&chain, &world, step)?;
            println!("{} ran alone in {:.3} ms", name(&bundle, &executed), ms(start));
            println!("  status {} gas {}", executed.status, executed.gas);
            for (address, info) in &executed.writes.accounts {
                let before = world.account(*address, step);
                println!("  account {address}\n    balance {} -> {}\n    nonce {} -> {}", before.0, info.0, before.1, info.1);
            }
            for ((address, key), value) in &executed.writes.slots {
                println!("  slot {address} {key}\n    {} -> {value}", world.slot(*address, *key, step));
            }
            return Ok(executed != ledger.steps[step]);
        }
        ["bench", bundle, ledger, iterations, out] => {
            let (bundle, chain) = load(bundle)?;
            let ledger = load_ledger(ledger, &chain)?;
            let result = bench(&bundle, &chain, &ledger, iterations.parse()?)?;
            println!("{result:#}");
            format::write(Path::new(out), &result)?;
        }
        _ => return Err(USAGE.into()),
    }
    Ok(false)
}

/// Exit status: 0 for a match, 1 for a mismatch, 2 for a command that could not run.
fn main() -> std::process::ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args.iter().map(String::as_str).collect::<Vec<_>>()) {
        Ok(false) => 0.into(),
        Ok(true) => 1.into(),
        Err(err) => {
            eprintln!("{err}");
            2.into()
        }
    }
}
