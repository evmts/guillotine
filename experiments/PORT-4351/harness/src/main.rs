//! `jit-frontier`: runs the engines and writes what `frontier` decides from.
//!
//!   measure    time call sequences from a cold engine, four arms per transaction
//!   endpoints  cold and warm rows in bench-jit's report format, interpreters included
//!   replay     run a plan's trace for real, one engine per policy; --grouped true
//!              runs equal transactions back to back instead of shuffled

mod engine;
mod evm2_engine;
mod guillotine;

use engine::{Engine, Row};
use evm2_engine::Evm2;
use frontier::parity::{Ending, Parity};
use frontier::record::*;
use frontier::stats::Rng;
use guillotine::{Admission, Bridge, Guillotine, Job, Machine};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;
use suite_core::{EvmBackend, ExecOutput, RunOpts, load_workloads, parse_bytes, parse_cli_args, run_suite};

/// Never reached: a threshold that keeps a contract interpreted.
const NEVER: u32 = u32::MAX;

fn main() {
    let args = parse_cli_args();
    let get = |key: &str| args.get(key).cloned().ok_or(format!("--{key} is required"));
    let done = match std::env::args().nth(1).as_deref() {
        Some("measure") => measure(&get),
        Some("endpoints") => endpoints(&get),
        Some("replay") => replay(&get),
        _ => Err("usage: jit-frontier measure|endpoints|replay --bridge SO --fixtures DIR --out FILE [--seed N] [--plan FILE]".into()),
    };
    if let Err(e) = done {
        eprintln!("{e}");
        std::process::exit(1);
    }
}

type Args<'a> = &'a dyn Fn(&str) -> Result<String, String>;

fn number(get: Args, key: &str, default: u64) -> Result<u64, String> {
    get(key).map_or(Ok(default), |v| v.parse().map_err(|_| format!("--{key} {v} is not a number")))
}

fn write(path: &str, value: &impl serde::Serialize) -> Result<(), String> {
    let text = serde_json::to_string_pretty(value).map_err(|e| e.to_string())?;
    std::fs::write(path, text + "\n").map_err(|e| format!("{path}: {e}"))
}

fn ending(out: ExecOutput) -> Ending {
    Ending { success: out.success, gas: out.gas_used, output: out.output }
}

fn interp(bridge: &Arc<Bridge>) -> Guillotine {
    Guillotine { name: GUILLOTINE_INTERP, bridge: Arc::clone(bridge), admission: Admission::Interpreter }
}

fn jit(bridge: &Arc<Bridge>) -> Guillotine {
    Guillotine { name: GUILLOTINE_JIT, bridge: Arc::clone(bridge), admission: Admission::Calls(1) }
}

const EVM2: Evm2 = Evm2 { name: EVM2_INTERP, jit: false };
const EVM2_LLVM: Evm2 = Evm2 { name: EVM2_JIT, jit: true };

fn measure(get: Args) -> Result<(), String> {
    let bridge = Bridge::load(&get("bridge")?)?;
    let sessions = number(get, "sessions", 5)?;
    let budget = number(get, "budget-ms", 120)? as f64 * 1e6;
    let most = number(get, "calls", 128)?;
    let mut rng = Rng::new(number(get, "seed", 1)?);
    let engines: [Box<dyn Engine>; 4] =
        [Box::new(interp(&bridge)), Box::new(jit(&bridge)), Box::new(EVM2), Box::new(EVM2_LLVM)];
    let mut out = Measurement { host: host(), workloads: vec![] };

    for w in load_workloads(Path::new(&get("fixtures")?), get("filter").ok().as_deref()) {
        let mut parity = Parity::default();
        let mut arms: Vec<Arm> = Vec::new();
        let mut slowest = 0u64;
        // One unrecorded session per arm: page faults of the process belong to
        // no contract. It also sizes the recorded sessions.
        for e in &engines {
            let (_, mut s) = e.open(&w)?;
            for call in 0..3 {
                let (ns, result) = s.run().map_err(|m| format!("{}: {}: {m}", w.name, e.name()))?;
                parity.check(e.name(), ending(result)).map_err(|m| format!("{}: {m}", w.name))?;
                if call > 0 {
                    slowest = slowest.max(ns);
                }
            }
            arms.push(Arm {
                name: e.name().into(),
                start_ns: vec![],
                calls_ns: vec![],
                compiles: 0,
                native_frames: 0,
                interpreted_frames: 0,
            });
        }
        let calls = ((budget / slowest.max(1) as f64) as u64).clamp(8.min(most), most);
        for _ in 0..sessions {
            let mut order: Vec<usize> = (0..engines.len()).collect();
            rng.shuffle(&mut order);
            for i in order {
                let (start, mut s) = engines[i].open(&w)?;
                let mut timed = Vec::with_capacity(calls as usize);
                for _ in 0..calls {
                    let (ns, result) = s.run()?;
                    parity.check(engines[i].name(), ending(result)).map_err(|m| format!("{}: {m}", w.name))?;
                    timed.push(ns as f64);
                }
                let c = s.counters();
                if c.failures > 0 {
                    eprintln!("{}: {} failed to compile {} contracts", w.name, engines[i].name(), c.failures);
                }
                let arm = &mut arms[i];
                arm.start_ns.push(start as f64);
                arm.calls_ns.push(timed);
                arm.compiles = c.compiles;
                arm.native_frames = c.native;
                arm.interpreted_frames = c.interpreted;
            }
        }
        eprintln!("{:<24} {:>9} gas  {sessions} sessions x {calls} calls x {} arms agree", w.name, parity.gas(), arms.len());
        let code_bytes = w.accounts.iter().map(|a| parse_bytes(&a.code).len()).sum();
        out.workloads.push(Workload { name: w.name, gas: parity.gas(), code_bytes, arms });
    }
    write(&get("out")?, &out)
}

fn endpoints(get: Args) -> Result<(), String> {
    let bridge = Bridge::load(&get("bridge")?)?;
    let workloads = load_workloads(Path::new(&get("fixtures")?), get("filter").ok().as_deref());
    let mut rows: Vec<Box<dyn EvmBackend>> = Vec::new();
    for cold in [true, false] {
        let id = |cold_id, warm_id| if cold { cold_id } else { warm_id };
        rows.push(Box::new(Row { id: id("guillotine-interp-cold", "guillotine-interp-warm"), engine: interp(&bridge), cold }));
        rows.push(Box::new(Row { id: id("guillotine-jit-cold", "guillotine-jit-warm"), engine: jit(&bridge), cold }));
        rows.push(Box::new(Row { id: id("evm2-interp-cold", "evm2-interp-warm"), engine: EVM2, cold }));
        rows.push(Box::new(Row { id: id("evm2-llvm23-jit-cold", "evm2-llvm23-jit-warm"), engine: EVM2_LLVM, cold }));
    }
    // bench-jit's own sampling limits.
    let opts = RunOpts { cold_min_samples: 3, cold_max_samples: 7, cold_target_ms: 600, ..RunOpts::default() };
    write(&get("out")?, &run_suite("jit-endpoints", false, &rows, &workloads, &opts)?)
}

fn replay(get: Args) -> Result<(), String> {
    let bridge = Bridge::load(&get("bridge")?)?;
    let path = get("plan")?;
    let text = std::fs::read_to_string(&path).map_err(|e| format!("{path}: {e}"))?;
    let plan: Plan = serde_json::from_str(&text).map_err(|e| format!("{path}: {e}"))?;
    let all = load_workloads(Path::new(&get("fixtures")?), None);
    let mut jobs = Vec::new();
    let mut order = Vec::new();
    for (name, &count) in &plan.trace.counts {
        let w = all.iter().find(|w| &w.name == name).ok_or(format!("no fixture for {name}"))?;
        order.extend(std::iter::repeat_n(jobs.len(), count as usize));
        jobs.push((name.clone(), Job::new(&bridge, w)?));
    }
    let fork = jobs.first().ok_or("the trace is empty")?.1.fork();
    if jobs.iter().any(|j| j.1.fork() != fork) {
        return Err("one engine runs one fork, but the trace mixes two".into());
    }
    let mut rng = Rng::new(plan.trace.seed);
    // Grouped order repeats each transaction back to back, as a benchmark does.
    if get("grouped").is_err() {
        rng.shuffle(&mut order);
    }

    let mut parity: Vec<Parity> = jobs.iter().map(|_| Parity::default()).collect();
    let mut rounds_ns: BTreeMap<String, Vec<f64>> = BTreeMap::new();
    let mut compiles = BTreeMap::new();
    let rounds = number(get, "rounds", 7)?;
    // Round 0 warms the process up and is not recorded.
    for round in 0..=rounds {
        let mut turns: Vec<&PlanEntry> = plan.entries.iter().collect();
        rng.shuffle(&mut turns);
        for entry in turns {
            let admission = match &entry.policy {
                Policy::Never => Admission::Interpreter,
                Policy::Calls(n) => Admission::Calls(*n),
                Policy::Default => Admission::EngineDefault,
                Policy::Only(_) => Admission::Calls(NEVER),
            };
            let mut machine = Machine::new(&jobs[order[0]].1, admission)?;
            let mut total = 0u64;
            for &j in &order {
                let (name, job) = &jobs[j];
                if let Policy::Only(names) = &entry.policy {
                    machine.set_threshold(if names.contains(name) { 1 } else { NEVER })?;
                }
                let (ns, result) = machine.run(job)?;
                parity[j].check(&entry.label, ending(result)).map_err(|m| format!("{name}: {m}"))?;
                total += ns;
            }
            if round > 0 {
                rounds_ns.entry(entry.label.clone()).or_default().push(total as f64);
                compiles.insert(entry.label.clone(), machine.counters().compiles);
            }
        }
    }
    let calls = order.len() as u64;
    write(&get("out")?, &Replay { trace: plan.trace.name, calls, rounds_ns, compiles })
}

fn host() -> String {
    let info = std::fs::read_to_string("/proc/cpuinfo").unwrap_or_default();
    let model = info.lines().find_map(|l| l.strip_prefix("model name")).map_or("unknown CPU", |l| l.trim_start_matches([' ', '\t', ':']));
    format!("{model}, {} cores", std::thread::available_parallelism().map_or(0, |n| n.get()))
}
