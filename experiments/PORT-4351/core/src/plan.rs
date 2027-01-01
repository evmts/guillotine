//! Picks a compile policy for a trace from measured curves.

use crate::curve::{Curve, Total};
use crate::record::{GUILLOTINE_INTERP, GUILLOTINE_JIT, Measurement, Plan, PlanEntry, Policy, Trace};
use std::collections::BTreeMap;

pub struct Pair {
    pub interp: Curve,
    pub jit: Curve,
}

pub type Pairs = BTreeMap<String, Pair>;

/// Guillotine's two arms for every workload the trace uses.
pub fn pairs(measured: &Measurement, trace: &Trace) -> Result<Pairs, String> {
    let mut out = Pairs::new();
    for name in trace.counts.keys() {
        let w = measured.workloads.iter().find(|w| &w.name == name);
        let w = w.ok_or_else(|| format!("trace uses {name}, which was not measured"))?;
        let arm = |arm: &str| w.arm(arm).ok_or_else(|| format!("{name} has no {arm} timings"))?.curve();
        out.insert(name.clone(), Pair { interp: arm(GUILLOTINE_INTERP)?, jit: arm(GUILLOTINE_JIT)? });
    }
    Ok(out)
}

/// Time of `n` calls when call `k` compiles.
pub fn with_threshold(pair: &Pair, n: u64, k: u64) -> f64 {
    let k = k.max(1);
    if n < k { pair.interp.total(n) } else { pair.interp.total(k - 1) + pair.jit.total(n - k + 1) }
}

/// Predicted time of the trace, or `None` for a policy the curves do not
/// describe (the engine default admits by gas, not by calls).
pub fn predict(pairs: &Pairs, trace: &Trace, policy: &Policy) -> Option<f64> {
    let each = |f: &dyn Fn(&str, &Pair, u64) -> f64| {
        Some(trace.counts.iter().map(|(name, &n)| f(name, &pairs[name], n)).sum())
    };
    match policy {
        Policy::Default => None,
        Policy::Never => each(&|_, p, n| p.interp.total(n)),
        Policy::Calls(k) => each(&|_, p, n| with_threshold(p, n, *k as u64)),
        Policy::Only(names) => {
            each(&|name, p, n| if names.iter().any(|x| x == name) { p.jit.total(n) } else { p.interp.total(n) })
        }
    }
}

/// The single call threshold with the lowest predicted time. Every threshold up
/// to the largest count is a candidate; one above it never compiles.
pub fn best_threshold(pairs: &Pairs, trace: &Trace) -> u32 {
    let most = trace.counts.values().copied().max().unwrap_or(0).min(u32::MAX as u64 - 1) as u32;
    let cost = |k: u32| predict(pairs, trace, &Policy::Calls(k)).expect("call thresholds are predictable");
    (1..=most + 1).min_by(|&a, &b| cost(a).total_cmp(&cost(b))).unwrap_or(1)
}

/// The transactions whose own calls earn their compile back.
pub fn worth_compiling(pairs: &Pairs, trace: &Trace) -> Vec<String> {
    let earns = |(name, &n): (&String, &u64)| (pairs[name].jit.total(n) < pairs[name].interp.total(n)).then(|| name.clone());
    trace.counts.iter().filter_map(earns).collect()
}

/// Every policy worth replaying: what the engine offers today and what the
/// curves recommend.
pub fn build(measured: &Measurement, trace: Trace) -> Result<Plan, String> {
    let pairs = pairs(measured, &trace)?;
    let policies = [
        ("never", Policy::Never),
        ("eager", Policy::Calls(1)),
        ("engine-default", Policy::Default),
        ("best-threshold", Policy::Calls(best_threshold(&pairs, &trace))),
        ("compile-list", Policy::Only(worth_compiling(&pairs, &trace))),
    ];
    let entries = policies.map(|(label, policy)| PlanEntry {
        label: label.to_string(),
        predicted_ns: predict(&pairs, &trace, &policy),
        policy,
    });
    Ok(Plan { trace, entries: entries.to_vec() })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pair(interp: f64, compile: f64, jit: f64) -> Pair {
        let curve = |first: f64, rest: f64| Curve::from_sessions(&[vec![first, rest, rest, rest]]).unwrap();
        Pair { interp: curve(interp, interp), jit: curve(compile + jit, jit) }
    }

    fn trace(counts: &[(&str, u64)]) -> Trace {
        Trace { name: "t".into(), about: String::new(), seed: 1, counts: counts.iter().map(|&(n, c)| (n.to_string(), c)).collect() }
    }

    fn sample() -> (Pairs, Trace) {
        // `hot` earns its compile back after 10 calls, `rare` never does here.
        let pairs = [("hot", pair(100.0, 900.0, 10.0)), ("rare", pair(100.0, 900.0, 10.0))];
        (pairs.into_iter().map(|(n, p)| (n.to_string(), p)).collect(), trace(&[("hot", 1000), ("rare", 2)]))
    }

    #[test]
    fn a_threshold_splits_the_calls_between_the_tiers() {
        let p = pair(100.0, 900.0, 10.0);
        assert_eq!(with_threshold(&p, 5, 10), 500.0);
        assert_eq!(with_threshold(&p, 1, 1), 910.0);
        // Nine interpreted calls, then the compile and eleven native calls.
        assert_eq!(with_threshold(&p, 20, 10), 900.0 + 900.0 + 110.0);
    }

    #[test]
    fn eager_and_never_are_the_two_ends_of_the_threshold() {
        let (pairs, t) = sample();
        assert_eq!(predict(&pairs, &t, &Policy::Calls(1)), predict(&pairs, &t, &Policy::Only(vec!["hot".into(), "rare".into()])));
        assert_eq!(predict(&pairs, &t, &Policy::Calls(1001)), predict(&pairs, &t, &Policy::Never));
        assert_eq!(predict(&pairs, &t, &Policy::Default), None);
    }

    #[test]
    fn the_best_threshold_skips_the_rare_contract() {
        let (pairs, t) = sample();
        // 3 is the smallest threshold that never compiles `rare`.
        assert_eq!(best_threshold(&pairs, &t), 3);
        assert_eq!(worth_compiling(&pairs, &t), vec!["hot".to_string()]);
    }

    #[test]
    fn the_compile_list_is_never_worse_than_any_single_threshold() {
        let (pairs, t) = sample();
        let list = predict(&pairs, &t, &Policy::Only(worth_compiling(&pairs, &t))).unwrap();
        for k in 1..=1001 {
            assert!(list <= predict(&pairs, &t, &Policy::Calls(k)).unwrap() + 1e-9);
        }
    }

    #[test]
    fn a_trace_of_unmeasured_work_is_refused() {
        let measured = Measurement { host: String::new(), workloads: vec![] };
        assert!(build(&measured, trace(&[("ghost", 1)])).unwrap_err().contains("ghost"));
    }
}
