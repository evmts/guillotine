//! PORT-4348: compile only what runs. See README.md.
mod exec;
mod slice;
mod tier;
mod workload;

use exec::{Outcome, Session, run};
use revmc::OptimizationLevel;
use revmc_builtins as _;
use serde_json::json;
use std::{collections::BTreeMap, time::Instant};
use tier::{Arm, Engine, Policy};

struct Opts {
    workload: String,
    policy: Policy,
    sweep: bool,
    verify_all: bool,
    txs: usize,
    ms: u64,
    /// Stop this long after the first fully native transaction.
    settle_ms: Option<u64>,
}

fn parse() -> Result<Opts, String> {
    let mut o = Opts {
        workload: String::new(),
        policy: Policy { arm: Arm::Sliced, opt: OptimizationLevel::Default, blocking: false, max_slices: 4, frozen: false, no_guard: false },
        sweep: false,
        verify_all: false,
        txs: 10_000,
        ms: 5_000,
        settle_ms: None,
    };
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        let mut val = || args.next().ok_or(format!("{a} needs a value"));
        match a.as_str() {
            "--workload" => o.workload = val()?,
            "--arm" => {
                o.policy.arm = match val()?.as_str() {
                    "interp" => Arm::Interp,
                    "eager" => Arm::Eager,
                    "full" => Arm::Full,
                    "sliced" => Arm::Sliced,
                    x => return Err(format!("unknown arm {x}")),
                }
            }
            "--opt" => {
                o.policy.opt = match val()?.as_str() {
                    "none" => OptimizationLevel::None,
                    "less" => OptimizationLevel::Less,
                    "default" => OptimizationLevel::Default,
                    x => return Err(format!("unknown opt level {x}")),
                }
            }
            "--txs" => o.txs = val()?.parse().map_err(|e| format!("{e}"))?,
            "--ms" => o.ms = val()?.parse().map_err(|e| format!("{e}"))?,
            "--settle-ms" => o.settle_ms = Some(val()?.parse().map_err(|e| format!("{e}"))?),
            "--max-slices" => o.policy.max_slices = val()?.parse().map_err(|e| format!("{e}"))?,
            "--blocking" => o.policy.blocking = true,
            "--frozen" => o.policy.frozen = true,
            "--no-guard" => o.policy.no_guard = true,
            "--sweep" => o.sweep = true,
            "--verify-all" => o.verify_all = true,
            x => return Err(format!("unknown argument {x}")),
        }
    }
    if o.workload.is_empty() || o.txs == 0 {
        return Err("--workload is required and --txs must be positive".into());
    }
    Ok(o)
}

fn median(mut v: Vec<u64>) -> u64 {
    v.sort_unstable();
    v.get(v.len() / 2).copied().unwrap_or(0)
}

fn main() {
    if let Err(e) = real_main() {
        println!("{}", json!({ "status": "failed", "reason": e }));
        std::process::exit(1);
    }
}

fn real_main() -> Result<(), String> {
    let o = parse()?;
    let w = workload::load(&o.workload).map_err(|e| e.to_string())?;
    let inputs = if o.sweep { workload::sweep(&w) } else { vec![w.tx.clone()] };
    // The oracle is revm's own interpreter, run before the clock starts.
    let none = Default::default();
    let oracle: Vec<Outcome> = inputs.iter().map(|tx| run(&w, tx, &mut Session::new(&none, None)).outcome()).collect();

    let (arm, sweep) = (o.policy.arm, o.sweep);
    let mut engine = Engine::new(&w, o.policy)?;
    let start = Instant::now();
    if arm == Arm::Eager {
        engine.compile_everything()?;
    }
    let (mut lat, mut done_at) = (Vec::new(), Vec::new());
    let (mut to_native, mut native_txs, mut checked) = (None, 0u64, 0u64);
    let mut mismatches = Vec::new();
    let mut load_diffs = Vec::new();
    for i in 0..o.txs {
        if i > 0 && start.elapsed().as_millis() as u64 >= o.ms {
            break;
        }
        if let (Some((_, at)), Some(settle)) = (to_native, o.settle_ms)
            && start.elapsed().as_nanos() as u64 >= at + settle * 1_000_000
        {
            break;
        }
        let k = i % inputs.len();
        let t = Instant::now();
        let call = engine.call(&inputs[k])?;
        lat.push(t.elapsed().as_nanos() as u64);
        done_at.push(start.elapsed().as_nanos() as u64);
        if call.native {
            native_txs += 1;
            to_native.get_or_insert((i + 1, start.elapsed().as_nanos() as u64));
        }
        if o.verify_all || i < 32 || i % 64 == 0 || call.deopt {
            checked += 1;
            let got = call.raw.outcome();
            if got.loaded != oracle[k].loaded {
                load_diffs.push(got.status);
            }
            if (got.digest, got.gas, &got.output) != (oracle[k].digest, oracle[k].gas, &oracle[k].output) {
                mismatches.push(json!({ "tx": i, "input": k, "want": [oracle[k].status, oracle[k].gas], "got": [got.status, got.gas] }));
            }
        }
    }
    let mut statuses = BTreeMap::new();
    oracle.iter().for_each(|x| *statuses.entry(x.status).or_insert(0u32) += 1);
    let done: BTreeMap<String, u64> =
        [1usize, 10, 100, 1_000, 10_000, 100_000].iter().filter_map(|n| Some((n.to_string(), *done_at.get(n - 1)?))).collect();
    // Steady state: after the switch to native code, or the whole run if there was none.
    let from = to_native.map_or(0, |x| x.0 - 1);
    let steady = &lat[from + (lat.len() - from) / 4..];
    let hwm = std::fs::read_to_string("/proc/self/status").ok().and_then(|s| {
        s.lines().find(|l| l.starts_with("VmHWM"))?.split_whitespace().nth(1)?.parse::<u64>().ok()
    });
    println!(
        "{}",
        json!({
            "status": if mismatches.is_empty() { "ok" } else { "MISMATCH" },
            "workload": w.name, "arm": format!("{arm:?}").to_lowercase(), "sweep": sweep,
            "gas": oracle[0].gas, "base_status": oracle[0].status, "output": hex::encode(&oracle[0].output),
            "inputs": inputs.len(), "oracle_statuses": statuses,
            "txs": lat.len(), "native_txs": native_txs, "checked": checked,
            "mismatches": mismatches.len(), "first_mismatches": &mismatches[..mismatches.len().min(3)],
            "load_diffs": load_diffs.len(), "load_diffs_not_halted": load_diffs.iter().filter(|s| **s != "halt").count(),
            "first_tx_done_ns": done_at[0], "native_after_tx": to_native.map(|x| x.0), "native_after_ns": to_native.map(|x| x.1),
            "steady_ns": median(steady.to_vec()), "max_ns": lat.iter().max(),
            "done_ns": done, "deopts": engine.deopts,
            "compile_ns": engine.compiled.iter().map(|c| c.ns).sum::<u64>(),
            "compiles": engine.compiled.iter().map(|c| json!({ "bytes": c.bytes, "kept": c.kept_bytes, "blocks": c.kept_blocks, "sliced": c.sliced, "ns": c.ns, "error": c.error })).collect::<Vec<_>>(),
            "peak_rss_kb": hwm,
        })
    );
    if mismatches.is_empty() { Ok(()) } else { std::process::exit(2) }
}
