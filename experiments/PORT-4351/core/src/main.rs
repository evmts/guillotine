//! `frontier`: reads recorded timings, prints decisions. Needs no EVM.

use frontier::curve::{Total, break_even_interval, cheapest};
use frontier::record::*;
use frontier::stats::median;
use frontier::{plan, probe, score};
use serde::{Serialize, de::DeserializeOwned};
use std::process::ExitCode;

const USAGE: &str = "\
frontier report MEASUREMENT
    who is fastest at each call count, and when each JIT breaks even
frontier plan MEASUREMENT TRACE OUT
    choose a compile policy for a trace of transactions
frontier verify PLAN REPLAY
    compare the predicted times with a real replay
frontier score TRAIN HELD_OUT BENCH_JIT_REPORT ENDPOINT_REPORT
    grade three decision rules on timings none of them has seen
frontier probe MEASUREMENT DIR
    write plans that run contracts below and above their predicted break-even
frontier judge MEASUREMENT ENDPOINT_REPORT DIR
    which rule foresaw the winners of those runs";

const HORIZON: u64 = 10_000_000;

/// Arm, cold row and warm row in a suite report.
type Pair = (&'static str, &'static str, &'static str);
const JITS: [Pair; 2] = [
    (GUILLOTINE_JIT, "guillotine-jit-cold", "guillotine-jit-warm"),
    (EVM2_JIT, "evm2-llvm23-jit-cold", "evm2-llvm23-jit-warm"),
];
const INTERPS: [Pair; 2] = [
    (GUILLOTINE_INTERP, "guillotine-interp-cold", "guillotine-interp-warm"),
    (EVM2_INTERP, "evm2-interp-cold", "evm2-interp-warm"),
];

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    let done = match words.as_slice() {
        ["report", m] => report(m),
        ["plan", m, t, out] => make_plan(m, t, out),
        ["verify", p, r] => verify(p, r),
        ["score", train, held, today, endpoints] => grade(train, held, today, endpoints),
        ["probe", m, dir] => write_probes(m, dir),
        ["judge", m, endpoints, dir] => judge(m, endpoints, dir),
        _ => Err(USAGE.to_string()),
    };
    match done {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}

fn load<T: DeserializeOwned>(path: &str) -> Result<T, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    serde_json::from_str(&text).map_err(|e| format!("{path}: {e}"))
}

fn save(path: &str, value: &impl Serialize) -> Result<(), String> {
    let text = serde_json::to_string_pretty(value).map_err(|e| e.to_string())?;
    std::fs::write(path, text + "\n").map_err(|e| format!("{path}: {e}"))
}

fn us(ns: f64) -> String {
    format!("{:.1}", ns / 1e3)
}

fn calls(n: Option<u64>) -> String {
    n.map_or("never".into(), |n| n.to_string())
}

fn report(path: &str) -> Result<(), String> {
    let m: Measurement = load(path)?;
    println!("host: {}", m.host);
    println!("\nFastest arm by number of calls (Gi/Gj = Guillotine interpreter/JIT, Ei/Ej = evm2 interpreter/LLVM JIT, = is a tie within 5%)");
    let grid = [1u64, 10, 100, 1_000, 10_000, 100_000];
    println!("{:<24}{}", "transaction", grid.map(|n| format!("{n:>10}")).concat());
    for w in &m.workloads {
        let mut curves = Vec::new();
        for a in w.arms.iter().filter(|a| !a.vacuous()) {
            curves.push((a.name.as_str(), a.curve()?));
        }
        let arms: Vec<(&str, &dyn Total)> = curves.iter().map(|(n, c)| (*n, c as &dyn Total)).collect();
        let cell = |n: u64| {
            let (best, ties) = cheapest(&arms, n).expect("a workload has arms");
            let names: Vec<&str> = std::iter::once(best).chain(ties).map(short).collect();
            format!("{:>10}", names.join("="))
        };
        println!("{:<24}{}", w.name, grid.map(cell).concat());
    }
    println!("\nCalls until a JIT has paid for itself against the interpreter of the same engine [95% interval]");
    println!("{:<24}{:>8}{:>9}{:>9}{:>9}  {:<26}{:<26}", "transaction", "code B", "Gi us", "Gj us", "Ej us", "Guillotine JIT", "evm2 LLVM JIT");
    for w in &m.workloads {
        let steady = |name: &str| -> Result<String, String> {
            w.arm(name).map_or(Ok("-".into()), |a| Ok(us(a.curve()?.steady())))
        };
        println!(
            "{:<24}{:>8}{:>9}{:>9}{:>9}  {:<26}{:<26}",
            w.name,
            w.code_bytes,
            steady(GUILLOTINE_INTERP)?,
            steady(GUILLOTINE_JIT)?,
            steady(EVM2_JIT)?,
            even(w, GUILLOTINE_INTERP, GUILLOTINE_JIT)?,
            even(w, EVM2_INTERP, EVM2_JIT)?
        );
    }
    Ok(())
}

fn short(arm: &str) -> &str {
    match arm {
        GUILLOTINE_INTERP => "Gi",
        GUILLOTINE_JIT => "Gj",
        EVM2_INTERP => "Ei",
        EVM2_JIT => "Ej",
        other => other,
    }
}

fn even(w: &Workload, interp: &str, jit: &str) -> Result<String, String> {
    let (Some(a), Some(b)) = (w.arm(interp), w.arm(jit)) else { return Ok("not measured".into()) };
    if b.vacuous() {
        return Ok("nothing ran natively".into());
    }
    let i = break_even_interval(&a.calls_ns, &b.calls_ns, HORIZON, 400)?;
    Ok(format!("{} [{}, {}]", calls(i.point), calls(i.low), calls(i.high)))
}

fn make_plan(measured: &str, trace: &str, out: &str) -> Result<(), String> {
    let made = plan::build(&load(measured)?, load(trace)?)?;
    println!("trace {}: {} calls of {} transactions", made.trace.name, made.trace.counts.values().sum::<u64>(), made.trace.counts.len());
    for e in &made.entries {
        let time = e.predicted_ns.map_or("not predictable from call counts".into(), |t| format!("{:.2} ms predicted", t / 1e6));
        let detail = match &e.policy {
            Policy::Calls(n) => format!("compile on call {n}"),
            Policy::Only(names) => format!("compile {} of {}: {}", names.len(), made.trace.counts.len(), names.join(" ")),
            _ => String::new(),
        };
        println!("  {:<16}{:<34}{detail}", e.label, time);
    }
    save(out, &made)
}

fn verify(plan: &str, replay: &str) -> Result<(), String> {
    let (plan, replay): (Plan, Replay) = (load(plan)?, load(replay)?);
    if plan.trace.name != replay.trace {
        return Err(format!("plan is for {}, replay is of {}", plan.trace.name, replay.trace));
    }
    let timed = |label: &str| {
        replay.rounds_ns.get(label).filter(|r| !r.is_empty()).map(|r| median(r)).ok_or(format!("replay has no {label} rounds"))
    };
    let mut best = f64::INFINITY;
    for e in &plan.entries {
        best = best.min(timed(&e.label)?);
    }
    println!("trace {} ({} calls): median of real runs", replay.trace, replay.calls);
    println!("  {:<16}{:>10}{:>20}{:>12}{:>9}{:>10}{:>10}", "policy", "ms", "min..max", "predicted", "error", "vs best", "compiles");
    for e in &plan.entries {
        let rounds = &replay.rounds_ns[&e.label];
        let real = timed(&e.label)?;
        let (lo, hi) = rounds.iter().fold((f64::INFINITY, 0f64), |(lo, hi), &r| (lo.min(r), hi.max(r)));
        let (want, error) = e.predicted_ns.map_or(("-".into(), "-".into()), |p| {
            (format!("{:.2}", p / 1e6), format!("{:+.1}%", (p / real - 1.0) * 100.0))
        });
        let range = format!("{:.2}..{:.2}", lo / 1e6, hi / 1e6);
        let compiles = replay.compiles.get(&e.label).copied().unwrap_or(0);
        println!("  {:<16}{:>10.2}{:>20}{:>12}{:>9}{:>9.2}x{:>10}", e.label, real / 1e6, range, want, error, real / best, compiles);
    }
    Ok(())
}

fn grade(train: &str, held: &str, today: &str, endpoints: &str) -> Result<(), String> {
    let (train, held): (Measurement, Measurement) = (load(train)?, load(held)?);
    let (today, endpoints): (SuiteReport, SuiteReport) = (load(today)?, load(endpoints)?);
    let truth = score::beliefs(score::measured_beliefs(&held)?);
    let rules = [
        ("bench-jit today (2 JITs, cold + warm)", score::beliefs(today.endpoints(&JITS))),
        ("same report + interpreter rows", score::beliefs(endpoints.endpoints(&[JITS, INTERPS].concat()))),
        ("measured call sequences", score::beliefs(score::measured_beliefs(&train)?)),
    ];
    println!("{:<40}{:>7}{:>8}{:>9}{:>10}{:>10}  worst case", "rule", "cells", "wrong", "absent", "regret", "worst");
    for (name, rule) in &rules {
        let g = score::grade(rule, &truth).map_err(|e| format!("{name}: {e}"))?;
        let worst_at = if g.worst_at.is_empty() { "none" } else { &g.worst_at };
        println!(
            "{name:<40}{:>7}{:>8}{:>9}{:>9.1}%{:>9.0}%  {}",
            g.cells, g.wrong, g.absent, g.geomean_regret * 100.0, g.worst * 100.0, worst_at
        );
    }
    Ok(())
}

/// Interpreter and JIT time of one contract, by one rule.
fn both(beliefs: &score::Beliefs, name: &str, n: u64) -> Result<(f64, f64), String> {
    let arms = beliefs.get(name).ok_or(format!("no timings for {name}"))?;
    let of = |arm: &str| arms.iter().find(|a| a.0 == arm).map(|a| a.1.total(n)).ok_or(format!("{name} has no {arm} timings"));
    Ok((of(GUILLOTINE_INTERP)?, of(GUILLOTINE_JIT)?))
}

fn write_probes(measured: &str, dir: &str) -> Result<(), String> {
    for p in probe::plans(&load(measured)?)? {
        save(&format!("{dir}/{}.plan.json", p.trace.name), &p)?;
        println!("{}", p.trace.name);
    }
    Ok(())
}

fn judge(measured: &str, endpoints: &str, dir: &str) -> Result<(), String> {
    let measured: Measurement = load(measured)?;
    let endpoints: SuiteReport = load(endpoints)?;
    let rows = score::beliefs(endpoints.endpoints(&INTERPS.iter().chain(&JITS).copied().collect::<Vec<_>>()));
    let sequences = score::beliefs(score::measured_beliefs(&measured)?);
    let rules: [probe::Rule; 2] = [&|w, n| both(&rows, w, n), &|w, n| both(&sequences, w, n)];
    println!("{:<28}{:>7}{:>17}{:>13}{:>18}{:>12}", "real run", "calls", "JIT/interpreter", "JIT won", "interpreter rows", "sequences");
    let mut right = [0, 0];
    let plans = probe::plans(&measured)?;
    for p in &plans {
        let v = probe::judge(p, &load(&format!("{dir}/{}.replay.json", p.trace.name))?, &rules)?;
        let mark = |ok: bool| if ok { "right" } else { "WRONG" };
        let won = format!("{} of {}", v.won.0, v.won.1);
        println!("{:<28}{:>7}{:>17.2}{:>13}{:>18}{:>12}", v.name, v.calls, v.ratio, won, mark(v.right[0]), mark(v.right[1]));
        right.iter_mut().zip(&v.right).for_each(|(sum, &ok)| *sum += usize::from(ok));
    }
    println!("{:<65}{:>18}{:>12}", "winners foreseen", format!("{}/{}", right[0], plans.len()), format!("{}/{}", right[1], plans.len()));
    Ok(())
}
