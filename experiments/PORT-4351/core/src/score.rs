//! Grades decision rules against timings they have not seen.

use crate::TIE;
use crate::curve::{Curve, Total, cheapest};
use crate::record::Measurement;
use std::collections::BTreeMap;

/// Call counts every rule must decide for: one call, a burst, a hot contract.
pub const GRID: [u64; 10] = [1, 2, 5, 10, 30, 100, 300, 1_000, 10_000, 100_000];

/// What a rule believes about each arm of each workload.
pub type Beliefs = BTreeMap<String, Vec<(String, Box<dyn Total>)>>;

pub fn beliefs<T: Total + 'static>(from: BTreeMap<String, Vec<(String, T)>>) -> Beliefs {
    let boxed = |(name, t): (String, T)| (name, Box::new(t) as Box<dyn Total>);
    from.into_iter().map(|(w, arms)| (w, arms.into_iter().map(boxed).collect())).collect()
}

/// Every arm counts here, also a JIT that found nothing to compile: a rule may
/// pick it, and running it has a cost.
pub fn measured_beliefs(m: &Measurement) -> Result<BTreeMap<String, Vec<(String, Curve)>>, String> {
    let arms = |w: &crate::record::Workload| -> Result<Vec<(String, Curve)>, String> {
        w.arms.iter().map(|a| Ok((a.name.clone(), a.curve()?))).collect()
    };
    m.workloads.iter().map(|w| Ok((w.name.clone(), arms(w)?))).collect()
}

#[derive(Debug, Clone, PartialEq)]
pub struct Grade {
    pub cells: usize,
    /// Cells where the pick costs more than the tie band above the best arm.
    pub wrong: usize,
    /// Cells where the best arm is not among the rule's options at all.
    pub absent: usize,
    pub geomean_regret: f64,
    pub worst: f64,
    pub worst_at: String,
}

/// Replays every decision of `rule` on `truth`. A cell the rule cannot decide is
/// an error: skipping it would flatter the rule.
pub fn grade(rule: &Beliefs, truth: &Beliefs) -> Result<Grade, String> {
    let mut ratios = Vec::new();
    let mut out = Grade { cells: 0, wrong: 0, absent: 0, geomean_regret: 0.0, worst: 0.0, worst_at: String::new() };
    for (workload, real) in truth {
        let options = rule.get(workload).ok_or_else(|| format!("rule has no opinion on {workload}"))?;
        for n in GRID {
            let view = |arms: &'_ [(String, Box<dyn Total>)]| -> Vec<(String, f64)> {
                arms.iter().map(|(name, t)| (name.clone(), t.total(n))).collect()
            };
            let picked = view(options).into_iter().min_by(|a, b| a.1.total_cmp(&b.1));
            let (pick, _) = picked.ok_or_else(|| format!("rule has no arms for {workload}"))?;
            let refs: Vec<(&str, &dyn Total)> = real.iter().map(|(a, t)| (a.as_str(), t.as_ref())).collect();
            let (best, ties) = cheapest(&refs, n).ok_or_else(|| format!("no truth for {workload}"))?;
            let cost = |arm: &str| refs.iter().find(|a| a.0 == arm).map(|a| a.1.total(n));
            let paid = cost(&pick).ok_or_else(|| format!("{workload}: no truth for {pick}"))?;
            let ratio = paid / cost(best).expect("the best arm has a cost");
            out.cells += 1;
            out.wrong += usize::from(ratio > 1.0 + TIE);
            let listed = |arm: &str| options.iter().any(|o| o.0 == arm);
            out.absent += usize::from(!listed(best) && !ties.iter().any(|t| listed(t)));
            if ratio - 1.0 > out.worst {
                out.worst = ratio - 1.0;
                out.worst_at = format!("{workload} x{n}: {pick} instead of {best}");
            }
            ratios.push(ratio);
        }
    }
    if ratios.is_empty() {
        return Err("nothing to grade".into());
    }
    out.geomean_regret = crate::stats::geomean(&ratios) - 1.0;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::curve::Endpoints;

    fn one(arms: &[(&str, f64, f64)]) -> Beliefs {
        let arms = arms.iter().map(|&(n, cold, warm)| (n.to_string(), Endpoints { cold, warm })).collect();
        beliefs(BTreeMap::from([("w".to_string(), arms)]))
    }

    #[test]
    fn a_rule_that_knows_the_truth_has_no_regret() {
        let truth = one(&[("interp", 10.0, 10.0), ("jit", 1000.0, 1.0)]);
        let g = grade(&truth, &truth).unwrap();
        assert_eq!((g.cells, g.wrong, g.absent), (GRID.len(), 0, 0));
        assert_eq!(g.geomean_regret, 0.0);
    }

    #[test]
    fn a_rule_without_the_interpreter_pays_for_it_on_short_runs() {
        let truth = one(&[("interp", 10.0, 10.0), ("jit", 1000.0, 1.0)]);
        let g = grade(&one(&[("jit", 1000.0, 1.0)]), &truth).unwrap();
        // 1000 + (n-1) > 10n up to n = 110: six grid points.
        assert_eq!((g.wrong, g.absent), (6, 6));
        assert!((g.worst - 99.0).abs() < 1e-9);
        assert_eq!(g.worst_at, "w x1: jit instead of interp");
    }

    #[test]
    fn a_jit_that_compiled_nothing_can_still_be_picked() {
        let arm = |name: &str, ns: f64| crate::record::Arm {
            name: name.into(),
            start_ns: vec![],
            calls_ns: vec![vec![ns; 4]],
            compiles: 0,
            native_frames: 0,
            interpreted_frames: 0,
        };
        let arms = vec![arm("a-interp", 10.0), arm("a-jit", 20.0)];
        let w = crate::record::Workload { name: "w".into(), gas: 0, code_bytes: 0, arms };
        let truth = beliefs(measured_beliefs(&Measurement { host: String::new(), workloads: vec![w] }).unwrap());
        assert_eq!(grade(&one(&[("a-jit", 1.0, 1.0)]), &truth).unwrap().wrong, GRID.len());
    }

    #[test]
    fn a_tie_is_not_a_mistake() {
        let truth = one(&[("a", 100.0, 100.0), ("b", 103.0, 103.0)]);
        let g = grade(&one(&[("b", 1.0, 1.0)]), &truth).unwrap();
        assert_eq!((g.wrong, g.absent), (0, 0));
        assert!(g.geomean_regret > 0.0);
    }

    #[test]
    fn a_missing_workload_is_an_error_not_a_skip() {
        let truth = one(&[("a", 1.0, 1.0)]);
        assert!(grade(&Beliefs::new(), &truth).unwrap_err().contains("no opinion"));
        assert!(grade(&one(&[("ghost", 0.0, 0.0)]), &truth).unwrap_err().contains("no truth for ghost"));
    }
}
