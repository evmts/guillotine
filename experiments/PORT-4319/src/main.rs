use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::{BufRead, Write},
    sync::atomic::{AtomicUsize, Ordering},
    time::Instant,
};
use whatif::{
    Key, Outcome, Status, Step, Val, Ver,
    bundle::{self, Bundle},
    edit::{Edits, SYNTAX},
    engine::{Answer, Tape},
    generate::{Rng, Shape, WORLD, generate, pool, holder_slot, token, token_code},
    reference,
};

const USAGE: &str = "\
whatif gen    --out FILE [--blocks 100] [--txs 296] [--seed 1] [--hot PERCENT]
whatif query  --bundle FILE [--show N] [--json-lines]     one question per line on stdin
whatif export --bundle FILE --edit EDITS --out FILE       write the edited bundle for the shipped runner
whatif bench  --bundle FILE [--count 60] [--checks 3] [--seed 1] [--json FILE]

Edits:";

type R<T> = Result<T, String>;

struct Args(HashMap<String, String>);

impl Args {
    fn text(&self, name: &str) -> R<&str> {
        self.0.get(name).map(String::as_str).ok_or_else(|| format!("missing --{name}"))
    }

    fn number(&self, name: &str, default: usize) -> R<usize> {
        self.0.get(name).map_or(Ok(default), |s| s.parse().map_err(|_| format!("bad --{name}: {s}")))
    }
}

fn ms(since: Instant) -> f64 {
    since.elapsed().as_secs_f64() * 1e3
}

fn main() {
    let mut argv = std::env::args().skip(1);
    let command = argv.next().unwrap_or_default();
    let mut args = Args(HashMap::new());
    while let Some(flag) = argv.next() {
        let Some(name) = flag.strip_prefix("--") else { return fail(&format!("unexpected {flag}")) };
        let value = if name == "json-lines" { "1".into() } else { argv.next().unwrap_or_default() };
        args.0.insert(name.into(), value);
    }
    let done = match command.as_str() {
        "gen" => run_gen(&args),
        "query" => run_query(&args),
        "export" => run_export(&args),
        "bench" => run_bench(&args),
        _ => Err(format!("usage:\n{USAGE}\n{SYNTAX}")),
    };
    if let Err(message) = done {
        fail(&message);
    }
}

fn fail(message: &str) {
    eprintln!("{message}");
    std::process::exit(1);
}

fn write_json(path: &str, value: &Value) -> R<()> {
    let raw = serde_json::to_vec(value).map_err(|e| e.to_string())?;
    std::fs::write(path, raw).map_err(|e| format!("{path}: {e}"))
}

fn run_gen(args: &Args) -> R<()> {
    let shape = Shape {
        blocks: args.number("blocks", 100)?.max(1),
        txs: args.number("txs", 296)?.max(1),
        seed: args.number("seed", 1)? as u64,
        hot: args.number("hot", 0)?,
    };
    let bundle = generate(&shape)?;
    write_json(args.text("out")?, &bundle)?;
    println!("{} transactions, {} gas", bundle["total_transactions"], bundle["total_gas_used"]);
    Ok(())
}

fn run_export(args: &Args) -> R<()> {
    let (mut json, bundle) = bundle::load(args.text("bundle")?)?;
    Edits::parse(args.text("edit")?, &bundle)?.write_into(&mut json)?;
    write_json(args.text("out")?, &json)
}

/// Compares the recording with the receipts stored in the bundle.
fn receipts(tape: &Tape) -> (usize, usize) {
    let (mut exact, mut total) = (0, 0);
    for (node, outcome) in tape.nodes.iter().zip(&tape.outcomes) {
        if let Step::Tx { index } = node.step {
            let tx = &tape.bundle.blocks[node.block].txs[index];
            total += 1;
            let success = outcome.status == Status::Success;
            exact += usize::from(success == tx.expected_success && outcome.gas == tx.expected_gas);
        }
    }
    (exact, total)
}

fn open(path: &str) -> R<Tape> {
    let clock = Instant::now();
    let tape = Tape::record(bundle::load(path)?.1)?;
    let (exact, total) = receipts(&tape);
    eprintln!("recorded {total} transactions in {:.0} ms, {exact}/{total} receipts exact", ms(clock));
    if exact != total {
        return Err("the recording does not reproduce the bundle's receipts; answers would be wrong".into());
    }
    Ok(tape)
}

fn show(value: &Val) -> String {
    match value {
        Val::Info(None) => "no account".into(),
        Val::Info(Some(l)) => format!("balance {} nonce {} code {:.10}", l.balance, l.nonce, l.code_hash.to_string()),
        Val::Slot(v) => format!("{v:#x}"),
    }
}

fn print_answer(tape: &Tape, answer: &Answer, took: f64, limit: usize) {
    let changed: Vec<_> = answer.changed(tape).collect();
    let state = answer.state_diff(tape);
    println!(
        "{} receipts change, {} final cells change ({} steps re-executed, {} checked and kept, {took:.2} ms)",
        changed.len(),
        state.len(),
        answer.executed,
        answer.skipped
    );
    for (v, old, new) in changed.iter().take(limit) {
        let same = if old.status == new.status && old.gas == new.gas { " (logs or return data differ)" } else { "" };
        println!("  {}: {:?} {} -> {:?} {}{same}", tape.label(*v), old.status, old.gas, new.status, new.gas);
    }
    for (key, old, new) in state.iter().take(limit) {
        let name = match key {
            Key::Info(a) => format!("{a}"),
            Key::Slot(a, k) => format!("{a} slot {k:#x}"),
        };
        println!("  {name}: {} -> {}", show(old), show(new));
    }
}

fn json_answer(tape: &Tape, answer: &Answer, took: f64) -> Value {
    let receipts: Vec<Value> = answer
        .changed(tape)
        .filter_map(|(v, old, new)| match tape.nodes[v as usize] {
            whatif::Node { block, step: Step::Tx { index } } => Some(json!({
                "block": tape.bundle.blocks[block].number, "tx": index,
                "old_success": old.status == Status::Success, "new_success": new.status == Status::Success,
                "old_gas": old.gas, "new_gas": new.gas})),
            _ => None,
        })
        .collect();
    json!({"ms": took, "executed": answer.executed, "skipped": answer.skipped,
        "final_cells_changed": answer.state_diff(tape).len(), "receipts": receipts})
}

fn run_query(args: &Args) -> R<()> {
    let limit = args.number("show", 8)?;
    let tape = open(args.text("bundle")?)?;
    let mut out = std::io::stdout();
    for line in std::io::stdin().lock().lines() {
        let line = line.map_err(|e| e.to_string())?;
        if line.trim().is_empty() || line.starts_with('#') {
            continue;
        }
        let clock = Instant::now();
        let result = Edits::parse(&line, &tape.bundle).and_then(|e| tape.query(&e));
        let took = ms(clock);
        match result {
            Err(message) => println!("error: {message}"),
            Ok(answer) if args.0.contains_key("json-lines") => println!("{}", json_answer(&tape, &answer, took)),
            Ok(answer) => {
                println!("> {line:.100}");
                print_answer(&tape, &answer, took, limit);
            }
        }
        out.flush().map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// Random questions of one kind, phrased the way a user would type them. Contracts and accounts
/// are taken from a random transaction, so every question is about something the range uses.
fn question(kind: &str, tape: &Tape, rng: &mut Rng) -> String {
    let Bundle { blocks, .. } = &tape.bundle;
    let targets: Vec<_> = match kind {
        "holder balance" | "token patch" => (0..WORLD.tokens).map(token).collect(),
        "pool fee" => (0..WORLD.pools).map(pool).collect(),
        _ => Vec::new(),
    };
    let (b, t) = loop {
        let b = rng.below(blocks.len());
        let t = rng.below(blocks[b].txs.len());
        let to = blocks[b].txs[t].env.kind.to().copied().unwrap_or_default();
        if targets.is_empty() || targets.contains(&to) {
            break (b, t);
        }
    };
    let env = &blocks[b].txs[t].env;
    let to = env.kind.to().copied().unwrap_or_default();
    match kind {
        "holder balance" => format!("slot {to} {:#x} {:#x}", holder_slot(env.caller), rng.next()),
        "pool fee" => format!("slot {to} 0x2 {:#x} @{b}", 980 + rng.below(17)),
        "account funds" => format!("balance {} {:#x} @{b}", env.caller, 1u64 << (40 + rng.below(20))),
        "drop tx" => format!("drop {b} {t}"),
        "tx input" => {
            let input: String = env.data.chunks(32).map(|_| format!("{:064x}", 1 + rng.below(1 << 30))).collect();
            format!("input {b} {t} 0x{input}")
        }
        "token patch" => format!("code {} 0x{}", to, hex::encode(token_code("1 POP"))),
        "hot token patch" => format!("code {} 0x{}", token(0), hex::encode(token_code("1 POP"))),
        "gas schedule" => format!("gas cold_storage_cost {}", 2_200 + rng.below(4_000)),
        _ => unreachable!("fixed list of kinds"),
    }
}

/// Exact comparison of an incremental answer with a from-scratch replay: all receipts and state.
fn verify(tape: &Tape, edits: &Edits, answer: &Answer) -> (R<()>, Vec<Outcome>, f64) {
    let db = reference::genesis(&tape.bundle, &tape.prestate);
    let clock = Instant::now();
    let (outcomes, db) = reference::run(&tape.bundle, &tape.nodes, 0, edits, db, |_, _| {});
    let took = ms(clock);
    for (v, want) in outcomes.iter().enumerate() {
        let got = answer.outcomes.get(&(v as Ver)).unwrap_or(&tape.outcomes[v]);
        if got != want {
            return (Err(format!("{}: incremental {got:?}, full replay {want:?}", tape.label(v as Ver))), outcomes, took);
        }
    }
    let mut state = reference::state(&db);
    let keys: std::collections::HashSet<Key> = tape.keys().chain(answer.overlay.keys()).collect();
    for key in keys {
        let got = tape.value(Some(&answer.overlay), key, Ver::MAX);
        let want = state.remove(&key).unwrap_or(match key {
            Key::Info(_) => Val::Info(None),
            Key::Slot(..) => Val::Slot(Default::default()),
        });
        if got != want {
            return (Err(format!("{key:?}: incremental {got:?}, full replay {want:?}")), outcomes, took);
        }
    }
    let left = state.keys().next().map(|k| format!("{k:?} exists only in the full replay"));
    (left.map_or(Ok(()), Err), outcomes, took)
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    sorted[((sorted.len() - 1) as f64 * p).round() as usize]
}

fn summary(mut list: Vec<f64>) -> Value {
    list.sort_by(f64::total_cmp);
    json!({"p50": percentile(&list, 0.5), "p95": percentile(&list, 0.95), "max": percentile(&list, 1.0)})
}

fn run_bench(args: &Args) -> R<()> {
    let count = args.number("count", 60)?.max(1);
    let checks = args.number("checks", 3)?.max(1);
    let mut rng = Rng(args.number("seed", 1)? as u64);
    let clock = Instant::now();
    let bundle = bundle::load(args.text("bundle")?)?.1;
    let load_ms = ms(clock);
    let tape = Tape::record(bundle)?;
    let (exact, total) = receipts(&tape);
    if exact != total {
        return Err(format!("only {exact}/{total} receipts reproduced"));
    }
    // Time recording alone, without the prestate discovery the shipped runner also leaves untimed.
    let again = bundle::load(args.text("bundle")?)?.1;
    let clock = Instant::now();
    let tape = Tape::record_from(again, tape.nodes, tape.prestate)?;
    let record_ms = ms(clock);

    let mut plain = Vec::new();
    for _ in 0..5 {
        let db = reference::genesis(&tape.bundle, &tape.prestate);
        let clock = Instant::now();
        std::hint::black_box(reference::run(&tape.bundle, &tape.nodes, 0, &Edits::default(), db, |_, _| {}));
        plain.push(ms(clock));
    }
    plain.sort_by(f64::total_cmp);
    let full = plain[2];
    println!("{total} txs: load {load_ms:.0} ms, record {record_ms:.0} ms, full replay median {full:.0} ms");
    println!("{:<16} {:>9} {:>9} {:>9} {:>10} {:>9} {:>9} {:>9}", "question", "p50 ms", "p95 ms", "max ms", "suffix p50", "p50 run", "max run", "vs full");

    let kinds = ["holder balance", "pool fee", "account funds", "drop tx", "tx input", "token patch", "hot token patch", "gas schedule"];
    let mut rows = Vec::new();
    let mut verified = 0;
    let mut sweep: Vec<Edits> = Vec::new();
    for kind in kinds {
        let heavy = matches!(kind, "gas schedule" | "hot token patch");
        let (mut times, mut suffix, mut runs, mut waste) = (Vec::new(), Vec::new(), Vec::new(), (0, 0));
        for n in 0..if heavy { count.min(3) } else { count } {
            let edits = Edits::parse(&question(kind, &tape, &mut rng), &tape.bundle)?;
            let clock = Instant::now();
            let answer = tape.query(&edits)?;
            times.push(ms(clock));
            runs.push(answer.executed as f64);
            waste.0 += answer.executed;
            waste.1 += answer.changed(&tape).count();
            if n < checks {
                let clock = Instant::now();
                let (first, tail) = tape.suffix_replay(&edits);
                suffix.push(ms(clock));
                let (result, want, _) = verify(&tape, &edits, &answer);
                result.map_err(|e| format!("{kind}: MISMATCH {e}"))?;
                if tail != want[first as usize..] || want[..first as usize].iter().zip(&tape.outcomes).any(|(a, b)| a != b) {
                    return Err(format!("{kind}: suffix replay differs from full replay"));
                }
                verified += 1;
            }
            if !heavy {
                sweep.push(edits);
            }
        }
        let (t, s, r) = (summary(times), summary(suffix), summary(runs));
        let f = |v: &Value, k: &str| v[k].as_f64().unwrap_or(f64::NAN);
        println!(
            "{kind:<16} {:>9.3} {:>9.2} {:>9.1} {:>10.1} {:>9} {:>9} {:>8.1}x",
            f(&t, "p50"), f(&t, "p95"), f(&t, "max"), f(&s, "p50"), f(&r, "p50"), f(&r, "max"), full / f(&t, "p50")
        );
        rows.push(json!({"kind": kind, "ms": t, "suffix_ms": s, "executed": r,
            "executed_total": waste.0, "receipts_changed_total": waste.1, "speedup_p50": full / f(&t, "p50")}));
    }
    println!("{verified} answers equal a from-scratch replay in every receipt and every final cell");

    // Independent questions share the immutable tape, so a parameter sweep uses every core.
    let mut sweeps = Vec::new();
    let sweep: Vec<Edits> = sweep.into_iter().step_by(3).collect();
    for threads in [1, 4] {
        let next = AtomicUsize::new(0);
        let clock = Instant::now();
        std::thread::scope(|s| {
            for _ in 0..threads {
                s.spawn(|| {
                    while let Some(edits) = sweep.get(next.fetch_add(1, Ordering::Relaxed)) {
                        std::hint::black_box(tape.query(edits).expect("already answered once"));
                    }
                });
            }
        });
        let took = ms(clock);
        println!("sweep of {} questions on {threads} threads: {took:.0} ms ({:.0} per second)", sweep.len(), sweep.len() as f64 / took * 1e3);
        sweeps.push(json!({"threads": threads, "questions": sweep.len(), "ms": took}));
    }
    if let Some(path) = args.0.get("json") {
        write_json(path, &json!({"transactions": total, "load_ms": load_ms, "record_ms": record_ms,
            "full_replay_ms": full, "rows": rows, "verified": verified, "sweeps": sweeps}))?;
    }
    Ok(())
}
