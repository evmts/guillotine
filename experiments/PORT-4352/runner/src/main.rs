//! Measures what an engine costs on contracts the process has never seen, call by call.
//!
//!   curve   every case is a brand-new contract in every trial; records call 1, 2, 3...
//!   stream  many new contracts with different call counts, interleaved like real traffic
//!
//! Every call of every engine must match the reference gas, status and output, or the
//! process exits with an error and writes nothing.
mod case;
mod engine;
mod guillotine;

use case::Case;
use engine::{Engine, Outcome};
use guillotine::{Guillotine, Library, Tiering};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fmt::Write as _, fs, path::Path, process::ExitCode};
use suite_core::{load_workloads, parse_cli_args};

const ENGINES: &str = "guillotine-adaptive,guillotine-eager,evm2,revm,ethrex-levm";

type Args = BTreeMap<String, String>;

fn need<'a>(args: &'a Args, key: &str) -> Result<&'a str, String> {
    args.get(key)
        .map(String::as_str)
        .ok_or_else(|| format!("--{key} is required"))
}

fn number(args: &Args, key: &str, default: u64) -> Result<u64, String> {
    match args.get(key) {
        None => Ok(default),
        Some(raw) => raw.parse().map_err(|e| format!("--{key} {raw}: {e}")),
    }
}

fn engines(args: &Args) -> Result<Vec<Box<dyn Engine>>, String> {
    let library = Library::open(Path::new(need(args, "lib")?))?;
    args.get("engines")
        .map_or(ENGINES, String::as_str)
        .split(',')
        .map(|name| -> Result<Box<dyn Engine>, String> {
            Ok(match name {
                "guillotine-adaptive" => Box::new(Guillotine::new(&library, Tiering::Adaptive)?),
                "guillotine-eager" => Box::new(Guillotine::new(&library, Tiering::Eager)?),
                "evm2" => Box::new(engine::Evm2::default()),
                "revm" => Box::new(engine::Revm::default()),
                "ethrex-levm" => Box::new(engine::Levm::default()),
                other => return Err(format!("unknown engine {other}")),
            })
        })
        .collect()
}

fn cases(args: &Args) -> Result<Vec<Case>, String> {
    let mut found = Vec::new();
    for dir in need(args, "cases")?.split(',') {
        for workload in load_workloads(Path::new(dir), args.get("filter").map(String::as_str)) {
            found.push(Case::decode(&workload)?);
        }
    }
    if found.is_empty() {
        Err("no cases matched".into())
    } else {
        Ok(found)
    }
}

/// Remembers the first outcome per case and rejects every call that differs from it.
#[derive(Default)]
struct Parity {
    seen: BTreeMap<String, (String, Outcome)>,
    checked: u64,
}

impl Parity {
    fn check(&mut self, case: &str, engine: &str, got: &Outcome) -> Result<(), String> {
        self.checked += 1;
        let Some((first, want)) = self.seen.get(case) else {
            if !got.success {
                return Err(format!(
                    "{case}: {engine} did not succeed (gas {})",
                    got.gas
                ));
            }
            self.seen
                .insert(case.to_string(), (engine.to_string(), got.clone()));
            return Ok(());
        };
        if want == got {
            return Ok(());
        }
        Err(format!(
            "parity: {case}: {engine} gas {} ok {} {} output bytes, {first} gas {} ok {} {} output bytes",
            got.gas,
            got.success,
            got.output.len(),
            want.gas,
            want.success,
            want.output.len(),
        ))
    }
}

#[derive(Serialize)]
struct CurveRow<'a> {
    engine: &'a str,
    case: &'a str,
    trial: u64,
    code_bytes: usize,
    gas: u64,
    /// Turning raw bytes into the engine's code object. Part of the first call.
    load_ns: u64,
    calls_ns: Vec<u64>,
}

fn curve(args: &Args) -> Result<String, String> {
    let cases = cases(args)?;
    let mut engines = engines(args)?;
    let trials = number(args, "trials", 9)?;
    let calls = number(args, "calls", 32)?.max(1);
    let budget = number(args, "budget-us", 20_000)? * 1000;
    let salted = !args.contains_key("no-salt");
    let seed = number(args, "seed", 1)?;
    let mut parity = Parity::default();
    let mut out = String::new();

    // Settle allocators and code paths on contracts that are never reported.
    for engine in &mut engines {
        for (id, case) in cases.iter().enumerate() {
            engine.load(id, &case.salted(u64::MAX - id as u64))?;
            for _ in 0..3 {
                let (_, got) = engine.call(id)?;
                parity.check(&case.name, engine.name(), &got)?;
            }
            engine.forget(id);
        }
    }

    for trial in 0..trials {
        for turn in 0..engines.len() {
            // Rotate who goes first so slow drift does not favour one engine.
            let index = (turn + trial as usize) % engines.len();
            let engine = &mut engines[index];
            let name = engine.name();
            for (slot, case) in cases.iter().enumerate() {
                let fresh = if salted {
                    case.salted(seed << 32 | trial << 16 | slot as u64)
                } else {
                    case.clone()
                };
                let load_ns = engine.load(slot, &fresh)?;
                let mut calls_ns = Vec::with_capacity(calls as usize);
                let mut total = 0;
                let mut gas = 0;
                while calls_ns.len() < calls as usize && (total < budget || calls_ns.len() < 3) {
                    let (spent, got) = engine.call(slot)?;
                    parity.check(&case.name, name, &got)?;
                    gas = got.gas;
                    total += spent;
                    calls_ns.push(spent);
                }
                engine.forget(slot);
                let row = CurveRow {
                    engine: name,
                    case: &case.name,
                    trial,
                    code_bytes: fresh.code_bytes(),
                    gas,
                    load_ns,
                    calls_ns,
                };
                writeln!(
                    out,
                    "{}",
                    serde_json::to_string(&row).map_err(|e| e.to_string())?
                )
                .map_err(|e| e.to_string())?;
            }
        }
    }
    eprintln!(
        "curve: {} calls matched gas, status and output across {} engines",
        parity.checked,
        engines.len()
    );
    Ok(out)
}

#[derive(Deserialize)]
struct Plan {
    /// Name of the case behind each distinct contract.
    contracts: Vec<String>,
    /// Contract index of every call, in arrival order.
    order: Vec<usize>,
}

#[derive(Serialize)]
struct StreamRow<'a> {
    engine: &'a str,
    round: u64,
    total_ns: u64,
    first_calls_ns: u64,
    calls: usize,
}

fn stream(args: &Args) -> Result<String, String> {
    let cases = cases(args)?;
    let raw = fs::read_to_string(need(args, "plan")?).map_err(|e| e.to_string())?;
    let plan: Plan = serde_json::from_str(&raw).map_err(|e| e.to_string())?;
    let picked = plan
        .contracts
        .iter()
        .map(|name| {
            cases
                .iter()
                .find(|c| c.name == *name)
                .ok_or_else(|| format!("plan names unknown case {name}"))
        })
        .collect::<Result<Vec<_>, _>>()?;
    if let Some(bad) = plan.order.iter().find(|&&id| id >= picked.len()) {
        return Err(format!(
            "plan calls contract {bad}, which it does not define"
        ));
    }
    let mut engines = engines(args)?;
    let rounds = number(args, "trials", 7)?;
    let seed = number(args, "seed", 2)?;
    let mut parity = Parity::default();
    let mut out = String::new();
    // Round 0 settles allocators and is not reported.
    for round in 0..=rounds {
        for turn in 0..engines.len() {
            let index = (turn + round as usize) % engines.len();
            let engine = &mut engines[index];
            let name = engine.name();
            let mut load_ns = Vec::with_capacity(picked.len());
            for (id, case) in picked.iter().enumerate() {
                load_ns.push(Some(
                    engine.load(id, &case.salted(seed << 40 | round << 20 | id as u64))?,
                ));
            }
            let (mut total_ns, mut first_calls_ns) = (0, 0);
            for &id in &plan.order {
                let (spent, got) = engine.call(id)?;
                parity.check(&picked[id].name, name, &got)?;
                total_ns += spent;
                if let Some(load) = load_ns[id].take() {
                    total_ns += load;
                    first_calls_ns += spent + load;
                }
            }
            for id in 0..picked.len() {
                engine.forget(id);
            }
            if round > 0 {
                let row = StreamRow {
                    engine: name,
                    round,
                    total_ns,
                    first_calls_ns,
                    calls: plan.order.len(),
                };
                writeln!(
                    out,
                    "{}",
                    serde_json::to_string(&row).map_err(|e| e.to_string())?
                )
                .map_err(|e| e.to_string())?;
            }
        }
    }
    eprintln!(
        "stream: {} calls matched gas, status and output across {} engines",
        parity.checked,
        engines.len()
    );
    Ok(out)
}

fn run() -> Result<(), String> {
    let args = parse_cli_args();
    let out = match std::env::args().nth(1).as_deref() {
        Some("curve") => curve(&args)?,
        Some("stream") => stream(&args)?,
        _ => return Err("usage: port4352-first-seen <curve|stream> --cases DIR[,DIR] --lib BRIDGE.so --out FILE".into()),
    };
    fs::write(need(&args, "out")?, out).map_err(|e| e.to_string())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("error: {message}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use suite_core::{AccountSpec, BlockSpec, TxSpec, Workload};

    fn outcome(gas: u64) -> Outcome {
        Outcome {
            success: true,
            gas,
            output: vec![7],
        }
    }

    fn workload() -> Workload {
        let account = |address: &str, code: &str| AccountSpec {
            address: address.into(),
            balance: "0x01".into(),
            nonce: 0,
            code: code.into(),
            storage: vec![],
        };
        Workload {
            name: "two".into(),
            category: String::new(),
            hardfork: "OSAKA".into(),
            block: BlockSpec {
                number: "0x1".into(),
                timestamp: "0x1".into(),
                coinbase: "0x0".into(),
                basefee: "0x7".into(),
                prevrandao: "0x0".into(),
                gas_limit: "0x1c9c380".into(),
                chain_id: "0x1".into(),
            },
            accounts: vec![
                account("0xaa", "0x6001600055"),
                account("0xbb", "0x00"),
                account("0xcc", "0x"),
            ],
            tx: TxSpec {
                caller: "0xcc".into(),
                to: "0xaa".into(),
                value: "0x0".into(),
                input: "0x".into(),
                gas_limit: "0x5208".into(),
                gas_price: "0x7".into(),
                nonce: 0,
            },
        }
    }

    #[test]
    fn salt_makes_new_code_and_keeps_the_program() {
        let case = Case::decode(&workload()).unwrap();
        let (one, two) = (case.salted(1), case.salted(2));
        for (index, original) in case.accounts.iter().enumerate() {
            let (a, b) = (&one.accounts[index].code, &two.accounts[index].code);
            if original.code.is_empty() {
                assert!(
                    a.is_empty(),
                    "an account without code must stay without code"
                );
                continue;
            }
            assert!(a.starts_with(&original.code));
            assert_eq!(a.len(), original.code.len() + 33);
            assert_eq!(a[original.code.len()], 0xfe);
            assert_ne!(a, b, "two seeds must give two code hashes");
        }
        assert_eq!(
            one.accounts[0].code,
            case.salted(1).accounts[0].code,
            "salting is deterministic"
        );
        assert_ne!(
            one.accounts[0].code[6..],
            one.accounts[1].code[2..],
            "accounts must not share a salt"
        );
        assert_eq!(one.code_bytes(), case.code_bytes() + 66);
    }

    #[test]
    fn parity_rejects_gas_output_and_status_differences() {
        let mut parity = Parity::default();
        parity.check("c", "a", &outcome(100)).unwrap();
        parity.check("c", "b", &outcome(100)).unwrap();
        assert!(
            parity
                .check("c", "b", &outcome(101))
                .unwrap_err()
                .contains("gas 101")
        );
        assert!(
            parity
                .check(
                    "c",
                    "b",
                    &Outcome {
                        output: vec![8],
                        ..outcome(100)
                    }
                )
                .is_err()
        );
        assert!(
            parity
                .check(
                    "c",
                    "b",
                    &Outcome {
                        success: false,
                        ..outcome(100)
                    }
                )
                .is_err()
        );
        assert!(
            parity
                .check(
                    "d",
                    "a",
                    &Outcome {
                        success: false,
                        ..outcome(100)
                    }
                )
                .is_err(),
            "a failing reference is an error"
        );
    }

    #[test]
    fn unknown_fork_is_an_error() {
        let mut w = workload();
        w.hardfork = "FRONTIER".into();
        assert!(Case::decode(&w).is_err());
    }
}
