//! Tests break-even predictions against reality. A probe runs one contract well
//! below or well above its predicted break-even, for real, with and without the
//! JIT. The replays decide who was right; no rule under test defines the truth.

use crate::curve::{Total, break_even};
use crate::record::{GUILLOTINE_INTERP, GUILLOTINE_JIT, Measurement, Plan, PlanEntry, Policy, Replay, Trace};
use crate::stats::median;
use std::collections::BTreeMap;

/// Distance of a probe from the break-even, as a factor.
const REACH: u64 = 3;
/// Below 3 calls there is no room for a lower probe; above 10,000 one takes minutes.
const TESTABLE: std::ops::RangeInclusive<u64> = 3..=10_000;

pub fn plans(measured: &Measurement) -> Result<Vec<Plan>, String> {
    let mut out = Vec::new();
    for w in &measured.workloads {
        let (Some(interp), Some(jit)) = (w.arm(GUILLOTINE_INTERP), w.arm(GUILLOTINE_JIT)) else { continue };
        if jit.vacuous() {
            continue;
        }
        let (interp, jit) = (interp.curve()?, jit.curve()?);
        let Some(even) = break_even(&interp, &jit, 10_000_000).filter(|n| TESTABLE.contains(n)) else { continue };
        for (side, calls) in [("below", even / REACH), ("above", even * REACH)] {
            let entry = |label: &str, policy, ns| PlanEntry { label: label.into(), policy, predicted_ns: Some(ns) };
            out.push(Plan {
                trace: Trace {
                    name: format!("{}-{side}", w.name),
                    about: format!("break-even predicted at {even} calls"),
                    seed: 7,
                    counts: BTreeMap::from([(w.name.clone(), calls)]),
                },
                entries: vec![
                    entry("interpreter", Policy::Never, interp.total(calls)),
                    entry("jit", Policy::Calls(1), jit.total(calls)),
                ],
            });
        }
    }
    Ok(out)
}

#[derive(Debug, PartialEq)]
pub struct Verdict {
    pub name: String,
    pub calls: u64,
    /// Real time with the JIT over real time without it.
    pub ratio: f64,
    /// Rounds the JIT won, of all rounds.
    pub won: (usize, usize),
    /// Whether each rule named the real winner, in the order given.
    pub right: Vec<bool>,
}

/// One rule's answer: interpreter and JIT time for a contract called `n` times.
pub type Rule<'a> = &'a dyn Fn(&str, u64) -> Result<(f64, f64), String>;

pub fn judge(plan: &Plan, replay: &Replay, rules: &[Rule]) -> Result<Verdict, String> {
    let (name, calls) = plan.trace.counts.iter().next().map(|(n, &c)| (n.clone(), c)).ok_or("the probe is empty")?;
    if replay.trace != plan.trace.name || replay.calls != calls {
        return Err(format!("{}: the replay is of something else", plan.trace.name));
    }
    let rounds = |label: &str| replay.rounds_ns.get(label).filter(|r| !r.is_empty()).ok_or(format!("{name}: no {label} rounds"));
    let (interp, jit) = (rounds("interpreter")?, rounds("jit")?);
    let ratio = median(jit) / median(interp);
    let right = |rule: &Rule| rule(&name, calls).map(|(i, j)| (j < i) == (ratio < 1.0));
    Ok(Verdict {
        won: (interp.iter().zip(jit).filter(|(i, j)| j < i).count(), jit.len()),
        right: rules.iter().map(right).collect::<Result<_, _>>()?,
        name: plan.trace.name.clone(),
        calls,
        ratio,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::record::{Arm, Workload};

    fn arm(name: &str, first: f64, rest: f64, native: u64) -> Arm {
        let calls_ns = vec![vec![first, rest, rest, rest]];
        Arm { name: name.into(), start_ns: vec![], calls_ns, compiles: 0, native_frames: native, interpreted_frames: 0 }
    }

    fn measured(name: &str, compile: f64, native: u64) -> Measurement {
        let arms = vec![arm(GUILLOTINE_INTERP, 100.0, 100.0, 0), arm(GUILLOTINE_JIT, compile + 10.0, 10.0, native)];
        Measurement { host: String::new(), workloads: vec![Workload { name: name.into(), gas: 0, code_bytes: 0, arms }] }
    }

    fn replay(name: &str, calls: u64, interp: &[f64], jit: &[f64]) -> Replay {
        let rounds_ns = BTreeMap::from([("interpreter".into(), interp.to_vec()), ("jit".into(), jit.to_vec())]);
        Replay { trace: name.into(), calls, rounds_ns, compiles: BTreeMap::new() }
    }

    #[test]
    fn probes_sit_on_both_sides_of_the_break_even() {
        // 900 to earn back at 90 per call: ahead from call 10.
        let plans = plans(&measured("w", 900.0, 1)).unwrap();
        let calls: Vec<u64> = plans.iter().map(|p| p.trace.counts["w"]).collect();
        assert_eq!(calls, [3, 30]);
        let ns = |p: &Plan, i: usize| p.entries[i].predicted_ns.unwrap();
        assert!(ns(&plans[0], 1) > ns(&plans[0], 0) && ns(&plans[1], 1) < ns(&plans[1], 0));
    }

    #[test]
    fn contracts_that_cannot_be_probed_are_left_out() {
        assert!(plans(&measured("never pays", 1e12, 1)).unwrap().is_empty());
        assert!(plans(&measured("pays at once", 1.0, 1)).unwrap().is_empty());
        assert!(plans(&measured("nothing native", 900.0, 0)).unwrap().is_empty());
    }

    #[test]
    fn the_replay_decides_who_was_right() {
        let plan = plans(&measured("w", 900.0, 1)).unwrap().remove(0);
        let says_jit: Rule = &|_, _| Ok((2.0, 1.0));
        let says_interp: Rule = &|_, _| Ok((1.0, 2.0));
        let v = judge(&plan, &replay("w-below", 3, &[10.0, 10.0, 10.0], &[12.0, 9.0, 13.0]), &[says_jit, says_interp]).unwrap();
        assert_eq!((v.right, v.won), (vec![false, true], (1, 3)));
        assert!(judge(&plan, &replay("w-above", 3, &[1.0], &[1.0]), &[]).unwrap_err().contains("something else"));
        assert!(judge(&plan, &replay("w-below", 3, &[1.0], &[]), &[]).unwrap_err().contains("no jit rounds"));
    }
}
