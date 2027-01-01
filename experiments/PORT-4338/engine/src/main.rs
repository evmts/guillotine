//! PORT-4338: ask "does this engine agree with op-revm on World Chain, and is it faster?"
//! about any block, not about eight fixed transactions.

mod engine;
mod fixtures;
mod generate;
mod original;
mod reduce;
mod scenario;
mod stats;

use engine::{Divergence, GTimer, Guillotine, Obs, RTimer, diff, op_observe};
use scenario::Scenario;
use std::{collections::BTreeMap, process::ExitCode, time::Instant};

const USAGE: &str = "usage: port-4338 <command> [options]
  verify             compare engines on the original workloads, then on generated blocks
    --seed N           generator seed (default 1)
    --cases N          generated blocks (default 2000)
    --profile NAME     one Guillotine profile (default: rotate through all of them)
    --out FILE         where to write the reduced reproduction (default repro.json)
  fixtures           compare engines on the hand-written fixture list only
  replay FILE        run one scenario file and print every transaction
  time [FILE]        paired timing with a 95% interval (default: the original workloads)
    --profile NAME     default optimized
    --rounds N         default 400
    --cold             open a new Guillotine host every round, as for a first-seen block
  emit INDEX         print generated block INDEX of --seed as a scenario file
  control            timing controls: op-revm against itself
  --raw-reference    with verify or replay: do not clean up after op-revm rejections
exit code: 0 agree, 1 diverge, 2 usage or infrastructure error";

struct Args {
    opts: BTreeMap<String, String>,
    rest: Vec<String>,
}

impl Args {
    fn parse() -> Result<Self, String> {
        let (mut opts, mut rest) = (BTreeMap::new(), vec![]);
        let mut it = std::env::args().skip(1);
        while let Some(a) = it.next() {
            match a.strip_prefix("--") {
                Some("raw-reference") => engine::RAW_REFERENCE.store(true, std::sync::atomic::Ordering::Relaxed),
                Some("cold") => {
                    opts.insert("cold".into(), String::new());
                }
                Some(k) if ["seed", "cases", "profile", "out", "rounds"].contains(&k) => {
                    opts.insert(k.into(), it.next().ok_or(format!("--{k} needs a value"))?);
                }
                Some(_) => return Err(format!("unknown option {a}")),
                None => rest.push(a),
            }
        }
        Ok(Self { opts, rest })
    }
    fn num(&self, key: &str, default: u64) -> Result<u64, String> {
        self.opts.get(key).map_or(Ok(default), |v| v.parse().map_err(|_| format!("--{key}: not a number: {v}")))
    }
    fn profile(&self, g: &Guillotine) -> Result<Option<usize>, String> {
        let Some(name) = self.opts.get("profile") else { return Ok(None) };
        let found = g.profiles.iter().position(|p| p == name);
        found.map(Some).ok_or(format!("unknown profile {name}; choose from {}", g.profiles.join(", ")))
    }
}

fn check(g: &Guillotine, profile: usize, sc: &Scenario) -> Option<Divergence> {
    match g.observe(profile, sc) {
        Ok(obs) => diff(&obs, &op_observe(sc)),
        Err(e) => Some(Divergence { tx: 0, field: "infrastructure", detail: e }),
    }
}

fn report(g: &Guillotine, profile: usize, name: &str, sc: Scenario, d: Divergence, out: &str) -> Result<(), String> {
    println!("DIVERGENCE in {name} on profile {}", g.profiles[profile]);
    println!("  transaction {}: {}: {}", d.tx, d.field, d.detail);
    let (txs, bytes, t0) = (sc.txs.len(), reduce::size(&sc), Instant::now());
    let (small, d, runs) = reduce::reduce(sc, d, &|s| check(g, profile, s));
    println!(
        "  reduced {txs} transactions and {bytes} bytes to {} and {} in {:.2}s ({runs} runs)",
        small.txs.len(),
        reduce::size(&small),
        t0.elapsed().as_secs_f64()
    );
    println!("  transaction {}: {}: {}", d.tx, d.field, d.detail);
    let text = serde_json::to_string_pretty(&small.to_json()).map_err(|e| e.to_string())?;
    std::fs::write(out, text).map_err(|e| format!("{out}: {e}"))?;
    println!("  replay with: port-4338 replay {out} --profile {}", g.profiles[profile]);
    Ok(())
}

fn verify(g: &Guillotine, args: &Args) -> Result<bool, String> {
    let (seed, cases) = (args.num("seed", 1)?, args.num("cases", 2_000)?);
    let only = args.profile(g)?;
    let out = args.opts.get("out").map_or("repro.json", |s| s);
    let known = original::workloads(g)?;
    for (name, sc) in &known {
        for p in (0..g.profiles.len()).filter(|p| only.is_none_or(|o| o == *p)) {
            if let Some(d) = check(g, p, sc) {
                report(g, p, name, sc.clone(), d, out)?;
                return Ok(false);
            }
        }
    }
    let t0 = Instant::now();
    let mut seen: BTreeMap<String, u64> = BTreeMap::new();
    let mut txs = 0;
    for i in 0..cases {
        let sc = generate::block(seed, i);
        let p = only.unwrap_or(i as usize % g.profiles.len());
        let reference = op_observe(&sc);
        let d = match g.observe(p, &sc) {
            Ok(obs) => diff(&obs, &reference),
            Err(e) => Some(Divergence { tx: 0, field: "infrastructure", detail: e }),
        };
        if let Some(d) = d {
            println!("found after {} generated blocks, {:.3}s", i + 1, t0.elapsed().as_secs_f64());
            report(g, p, &format!("generated block {i} (seed {seed})"), sc, d, out)?;
            return Ok(false);
        }
        txs += sc.txs.len();
        for (t, o) in sc.txs.iter().zip(&reference) {
            count(&mut seen, t.kind == 0x7E, o);
        }
    }
    let secs = t0.elapsed().as_secs_f64();
    println!("AGREE: {} original workloads and {cases} generated blocks, {txs} transactions", known.len());
    println!("  {:.0} transactions/s through both engines, {secs:.1}s, seed {seed}", txs as f64 / secs);
    println!("  compared after every transaction: status, gas, return data, logs, all accounts, all storage");
    for (k, v) in seen {
        println!("  {v:>8}  {k}");
    }
    Ok(true)
}

fn count(seen: &mut BTreeMap<String, u64>, deposit: bool, o: &Obs) {
    let who = if deposit { "deposit" } else { "user" };
    *seen.entry(format!("{who} {}", engine::status_name(o.status))).or_default() += 1;
    if !o.logs.is_empty() {
        *seen.entry("with logs".into()).or_default() += 1;
    }
}

fn load(path: &str) -> Result<Scenario, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    Scenario::from_json(&serde_json::from_str(&text).map_err(|e| format!("{path}: {e}"))?).map_err(|e| format!("{path}: {e}"))
}

fn replay(g: &Guillotine, args: &Args) -> Result<bool, String> {
    let sc = load(args.rest.get(1).ok_or("replay needs a file")?)?;
    let only = args.profile(g)?;
    for (i, o) in op_observe(&sc).iter().enumerate() {
        println!("transaction {i}: op-revm {}, gas {}, {} logs", engine::status_name(o.status), o.gas, o.logs.len());
    }
    let mut ok = true;
    for p in (0..g.profiles.len()).filter(|p| only.is_none_or(|o| o == *p)) {
        let d = check(g, p, &sc);
        ok &= d.is_none();
        let text = d.map_or("agrees".into(), |d| format!("DIVERGES at transaction {}: {}: {}", d.tx, d.field, d.detail));
        println!("guillotine {:<16} {text}", g.profiles[p]);
    }
    Ok(ok)
}

fn time(g: &Guillotine, args: &Args) -> Result<bool, String> {
    let p = args.profile(g)?.unwrap_or(1);
    let rounds = args.num("rounds", 400)?.max(20) as usize;
    let blocks = match args.rest.get(1) {
        Some(f) => vec![(f.clone(), load(f)?)],
        None => original::workloads(g)?,
    };
    let mode = if args.opts.contains_key("cold") { "new host every round" } else { "host kept warm" };
    println!("guillotine {} against op-revm 20.0.0, {rounds} paired rounds, {mode}", g.profiles[p]);
    println!("| block | op-revm ns | guillotine ns | speedup (95% interval) | verdict |\n| :-- | --: | --: | --: | :-- |");
    for (name, sc) in blocks {
        if let Some(d) = check(g, p, &sc) {
            println!("{name}: not timed, engines diverge at transaction {}: {}: {}", d.tx, d.field, d.detail);
            return Ok(false);
        }
        let (r, t) = (RTimer::new(&sc), GTimer::new(g, p, &sc)?);
        let mut failed = None;
        let mut guillotine = || {
            if !args.opts.contains_key("cold") {
                return t.sample();
            }
            GTimer::new(g, p, &sc).map(|t| t.sample()).unwrap_or_else(|e| {
                failed = Some(e);
                f64::NAN
            })
        };
        let s = stats::compare(rounds, rounds / 10, 7, || r.sample(), &mut guillotine);
        if let Some(e) = failed {
            return Err(e);
        }
        println!("| {name} | {:.0} | {:.0} | {:.2}x ({:.2} to {:.2}) | {} |", s.a_ns, s.b_ns, s.ratio, s.low, s.high, s.verdict());
    }
    Ok(true)
}

/// op-revm against itself: any reported speedup is error of the method. The first column
/// repeats the original protocol (80 samples each, sequential, best of 7 against 1).
fn control(g: &Guillotine, args: &Args) -> Result<bool, String> {
    let rounds = args.num("rounds", 400)?.max(20) as usize;
    println!("| block | original protocol, best of 7 vs 1 | paired interval | paired verdict |\n| :-- | --: | --: | :-- |");
    for (name, sc) in original::workloads(g)? {
        let r = RTimer::new(&sc);
        let run = || {
            let mut v: Vec<f64> = (0..104).map(|_| r.sample()).skip(24).collect();
            stats::median(&mut v)
        };
        let reference = run();
        let best = (0..7).map(|_| run()).fold(f64::INFINITY, f64::min);
        let s = stats::compare(rounds, rounds / 10, 11, || r.sample(), || r.sample());
        println!("| {name} | {:.3}x | {:.3}x ({:.3} to {:.3}) | {} |", reference / best, s.ratio, s.low, s.high, s.verdict());
    }
    Ok(true)
}

fn emit(args: &Args) -> Result<bool, String> {
    let index = args.rest.get(1).ok_or("emit needs an index")?.parse().map_err(|_| "INDEX: not a number")?;
    let sc = generate::block(args.num("seed", 1)?, index);
    println!("{}", serde_json::to_string_pretty(&sc.to_json()).map_err(|e| e.to_string())?);
    Ok(true)
}

fn fixture_list(g: &Guillotine) -> Result<bool, String> {
    let mut ok = true;
    for (name, sc) in fixtures::all() {
        for p in 0..g.profiles.len() {
            if let Some(d) = check(g, p, &sc) {
                println!("DIVERGENCE in fixture {name} on {}: {}: {}", g.profiles[p], d.field, d.detail);
                ok = false;
                break;
            }
        }
    }
    if ok {
        println!("AGREE: {} fixtures on {} profiles", fixtures::all().len(), g.profiles.len());
    }
    Ok(ok)
}

fn run() -> Result<bool, String> {
    let args = Args::parse()?;
    let command = args.rest.first().map_or("", |s| s.as_str());
    if command.is_empty() || command == "help" {
        return Err(USAGE.into());
    }
    let lib = std::env::var("GUILLOTINE_WORLDCHAIN_LIB").map_err(|_| "set GUILLOTINE_WORLDCHAIN_LIB to the library prepare.py builds")?;
    let g = Guillotine::load(&lib)?;
    match command {
        "verify" => verify(&g, &args),
        "fixtures" => fixture_list(&g),
        "replay" => replay(&g, &args),
        "time" => time(&g, &args),
        "emit" => emit(&args),
        "control" => control(&g, &args),
        other => Err(format!("unknown command {other}\n{USAGE}")),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::from(1),
        Err(e) => {
            eprintln!("{e}");
            ExitCode::from(2)
        }
    }
}
