use base_cost_surface::{
    guillotine::Guillotine,
    lift::{LiftError, Lifted, lift, lift_unchecked},
    reference::{Case, Failure, Vm, l1_info, run},
    surface::{Distribution, FeeState, Split, distribution},
    workloads::{
        COMPARATOR_STATE, adverse, comparator, fee_dependent, hostile_states, parse_states,
        synthetic_history,
    },
};
use op_revm::{OpSpecId, revm::primitives::U256};
use std::{hint::black_box, process::ExitCode, time::Instant};

const USAGE: &str = "usage: base-cost-surface <command>
  verify [states-per-workload]   compare surface, op-revm and (optional) Guillotine
  history [states | file.csv]    exact cost percentiles; synthetic history without a file
  bench [states]                 time per-state execution, fee-only replay and the surface";
/// Two-second blocks in a 365-day year.
const YEAR: usize = 15_768_000;
/// A wallet-like cap (1 gwei), so that fee spikes price instead of rejecting.
const HISTORY_CAP: u64 = 1_000_000_000;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let count = |default: usize| match args.get(1) {
        None => Ok(default),
        Some(text) => text
            .parse()
            .map_err(|_| format!("not a count: {text}\n{USAGE}")),
    };
    let result = match args.first().map(String::as_str) {
        Some("verify") => count(2_000).and_then(verify),
        Some("history") => history(args.get(1).map(String::as_str)),
        Some("bench") => count(2_000_000).and_then(bench),
        _ => Err(USAGE.into()),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            ExitCode::FAILURE
        }
    }
}

fn lifted(case: &Case) -> Result<Lifted, String> {
    lift(case, &COMPARATOR_STATE).map_err(|e| format!("{}: {e:?}", case.name))
}

#[derive(Default)]
struct Tally {
    priced: usize,
    rejected: usize,
    mismatched: usize,
}

/// Full `op-revm` execution against the surface's predicted outcome, state by state.
fn compare(case: &Case, surface: &Lifted, states: &[FeeState]) -> Result<Tally, String> {
    let mut vm = Vm::new(case);
    let mut tally = Tally::default();
    for state in states {
        let want = match run(&mut vm, case, state, false) {
            Err(Failure::Unexpected(e)) => return Err(format!("{}: {state:?}: {e}", case.name)),
            Err(Failure::Rejected(reason)) => Err(reason),
            Ok(outcome) => Ok(outcome),
        };
        let same = surface.outcome(state) == want;
        tally.mismatched += usize::from(!same);
        tally.priced += usize::from(want.is_ok());
        tally.rejected += usize::from(want.is_err());
    }
    Ok(tally)
}

fn verify(count: usize) -> Result<(), String> {
    let guillotine = Guillotine::from_env()?;
    let mut bad = 0;
    println!("| Workload | Gas | Fee states | Priced | Rejected | vs op-revm | vs Guillotine |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: |");
    for (i, case) in comparator().into_iter().chain(adverse()).enumerate() {
        let surface = lifted(&case)?;
        let mut states = vec![COMPARATOR_STATE];
        states.extend(synthetic_history(41 + i as u64, count / 2));
        states.extend(hostile_states(
            97 + i as u64,
            count - count / 2,
            case.max_fee,
        ));
        let tally = compare(&case, &surface, &states)?;
        let third = guillotine.as_ref().map(|engine| {
            let gas = surface.surface.gas_used;
            let differs = |s: &&FeeState| engine.cost(&case, gas, s) != surface.surface.cost(s);
            states.iter().filter(differs).count()
        });
        bad += tally.mismatched + third.unwrap_or(0);
        println!(
            "| `{}` | {} | {} | {} | {} | {} differ | {} |",
            case.name,
            surface.surface.gas_used,
            states.len(),
            tally.priced,
            tally.rejected,
            tally.mismatched,
            third.map_or("not run".into(), |n| format!("{n} differ")),
        );
    }

    println!("\n| Negative control | Refused because | Differ if the refusal is ignored |");
    println!("| :--- | :--- | ---: |");
    for (i, case) in fee_dependent().into_iter().enumerate() {
        let (forced, channels) = lift_unchecked(&case, &COMPARATOR_STATE)
            .map_err(|e| format!("{}: {e:?}", case.name))?;
        let refused = matches!(lift(&case, &COMPARATOR_STATE), Err(LiftError::Refused(_)));
        let states = hostile_states(7 + i as u64, count, case.max_fee);
        let tally = compare(&case, &forced, &states)?;
        let channels: Vec<_> = channels.into_iter().collect();
        println!(
            "| `{}` | {} | {} of {} |",
            case.name,
            channels.join(", "),
            tally.mismatched,
            states.len()
        );
        // The control must be refused, and ignoring that must be visibly wrong.
        bad += usize::from(!refused || tally.mismatched == 0);
    }
    if bad > 0 {
        return Err(format!("\nFAILED: {bad} disagreement(s)"));
    }
    println!("\nPASS");
    Ok(())
}

fn history(source: Option<&str>) -> Result<(), String> {
    let count = source.map_or(Some(YEAR), |text| text.parse().ok());
    let (states, source) = match (count, source) {
        (None, Some(path)) => {
            let text = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
            (parse_states(&text)?, path)
        }
        (count, _) => (
            synthetic_history(1, count.unwrap_or(YEAR)),
            "SYNTHETIC fee history, not Base data",
        ),
    };
    println!(
        "{} fee states ({source}). Exact wei paid by the sender.\n",
        states.len()
    );
    println!("| Workload | min | p50 | p95 | p99 | max | Rejected | Time |");
    println!("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |");
    let start = Instant::now();
    for case in comparator() {
        let case = case.with_max_fee(HISTORY_CAP);
        let start = Instant::now();
        let surface = lifted(&case)?.surface;
        let found = distribution(&surface, &states).map_err(|e| format!("{}: {e:?}", case.name))?;
        let time = start.elapsed();
        match found {
            Some(Distribution {
                min,
                p50,
                p95,
                p99,
                max,
                rejected,
                ..
            }) => println!(
                "| `{}` | {min} | {p50} | {p95} | {p99} | {max} | {rejected} | {time:.0?} |",
                case.name
            ),
            None => println!("| `{}` | every state rejects it |", case.name),
        }
    }
    println!("\nAll workloads: {:.2?}, lift included.", start.elapsed());
    Ok(())
}

/// Median over five passes of the mean cost per state.
fn per_state(states: usize, mut pass: impl FnMut()) -> f64 {
    let mut runs: Vec<f64> = (0..5)
        .map(|_| {
            let start = Instant::now();
            pass();
            start.elapsed().as_nanos() as f64 / states as f64
        })
        .collect();
    runs.sort_by(f64::total_cmp);
    runs[2]
}

fn bench(count: usize) -> Result<(), String> {
    let states = synthetic_history(1, count);
    // Per-state execution is slow; a prefix is enough for a stable median.
    let sample = &states[..count.min(4_000)];
    println!(
        "Nanoseconds per fee state ({} states; execution sampled on {}).\n",
        states.len(),
        sample.len()
    );
    println!(
        "| Workload | op-revm execution | op-revm fee code only | Surface | One lift | Execution / surface |"
    );
    println!("| :--- | ---: | ---: | ---: | ---: | ---: |");
    for case in comparator() {
        let case = case.with_max_fee(HISTORY_CAP);
        let mut lifts: Vec<u128> = Vec::new();
        for _ in 0..21 {
            let start = Instant::now();
            black_box(lifted(&case)?);
            lifts.push(start.elapsed().as_nanos());
        }
        lifts.sort_unstable();
        let surface = lifted(&case)?.surface;

        // Same clock as the comparator: transaction only, median sample.
        let mut vm = Vm::new(&case);
        let mut times = Vec::with_capacity(sample.len());
        for state in sample {
            run(&mut vm, &case, state, false).map_err(|e| format!("{}: {e:?}", case.name))?;
            times.push(vm.nanos);
        }
        times.sort_unstable();
        let execution = times[times.len() / 2] as f64;

        // Best result on the current stack: reuse gas, call op-revm's fee code per state.
        let replay = per_state(states.len(), || {
            for state in &states {
                black_box(replay_fee(&case, surface.gas_used, black_box(state)));
            }
        });
        let ours = per_state(states.len(), || {
            for state in &states {
                black_box(
                    surface
                        .cost(black_box(state))
                        .and_then(|s: Split| s.total()),
                )
                .ok();
            }
        });
        println!(
            "| `{}` | {execution:.0} | {replay:.1} | {ours:.2} | {} | {:.0}x |",
            case.name,
            lifts[lifts.len() / 2],
            execution / ours
        );
    }
    Ok(())
}

fn replay_fee(case: &Case, gas_used: u64, state: &FeeState) -> U256 {
    let mut info = l1_info(state);
    let l1 = info.calculate_tx_l1_cost(&case.envelope, OpSpecId::KARST);
    let operator = info.operator_fee_charge(&case.envelope, U256::from(gas_used), OpSpecId::KARST);
    let price = case.max_fee.min(state.base_fee.saturating_add(case.tip));
    l1 + operator + U256::from(gas_used) * U256::from(price)
}
