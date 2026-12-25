//! Total time as a function of how many times a transaction runs.

use crate::TIE;
use crate::stats::{Rng, median};

/// How long `n` calls take, in nanoseconds, starting from a cold engine.
pub trait Total {
    fn total(&self, n: u64) -> f64;
    /// Cost of one more call once everything is warm.
    fn steady(&self) -> f64;
    /// Call count from which `total` is a straight line.
    fn linear_from(&self) -> u64;
}

/// Measured totals for the first calls, extended by the steady per-call cost.
#[derive(Debug, Clone)]
pub struct Curve {
    /// `prefix[n]` is the time of the first `n` calls.
    prefix: Vec<f64>,
    steady: f64,
}

impl Curve {
    /// `sessions[s][i]` is call `i` of session `s`; every session starts cold.
    /// Sessions may differ in length; the shortest one bounds the prefix.
    pub fn from_sessions(sessions: &[Vec<f64>]) -> Result<Self, String> {
        let calls = sessions.iter().map(Vec::len).min().unwrap_or(0);
        if calls < 2 {
            return Err(format!("{} sessions of {calls} calls: need at least one session of two calls", sessions.len()));
        }
        let mut prefix = Vec::with_capacity(calls + 1);
        prefix.push(0.0);
        for i in 0..calls {
            let at: Vec<f64> = sessions.iter().map(|s| s[i]).collect();
            prefix.push(prefix[i] + median(&at));
        }
        let tail: Vec<f64> = sessions.iter().flat_map(|s| s[s.len().div_ceil(2)..].iter().copied()).collect();
        Ok(Self { prefix, steady: median(&tail) })
    }

    pub fn measured_calls(&self) -> u64 {
        (self.prefix.len() - 1) as u64
    }
}

impl Total for Curve {
    fn total(&self, n: u64) -> f64 {
        let last = self.measured_calls();
        if n <= last { self.prefix[n as usize] } else { self.prefix[last as usize] + (n - last) as f64 * self.steady }
    }

    fn steady(&self) -> f64 {
        self.steady
    }

    fn linear_from(&self) -> u64 {
        self.measured_calls()
    }
}

/// The best reading of a cold/warm report: the first call costs `cold`, every
/// later call costs `warm`.
#[derive(Debug, Clone, Copy)]
pub struct Endpoints {
    pub cold: f64,
    pub warm: f64,
}

impl Total for Endpoints {
    fn total(&self, n: u64) -> f64 {
        if n == 0 { 0.0 } else { self.cold + (n - 1) as f64 * self.warm }
    }

    fn steady(&self) -> f64 {
        self.warm
    }

    fn linear_from(&self) -> u64 {
        1
    }
}

/// First call count at which `candidate` has cost no more than `baseline` and
/// stays ahead. `None` when it never does.
pub fn break_even(baseline: &impl Total, candidate: &impl Total, horizon: u64) -> Option<u64> {
    let ahead = |n: u64| candidate.total(n) <= baseline.total(n);
    if candidate.steady() >= baseline.steady() || !ahead(horizon) {
        return None;
    }
    // Past `knee` the gap shrinks at a fixed rate, so bisection is exact there.
    // Inside the measured prefix it can cross more than once: walk down instead.
    let knee = baseline.linear_from().max(candidate.linear_from()).clamp(1, horizon);
    if ahead(knee) {
        return Some((1..=knee).rev().take_while(|&n| ahead(n)).last().unwrap_or(knee));
    }
    let (mut lo, mut hi) = (knee, horizon);
    while hi - lo > 1 {
        let mid = lo + (hi - lo) / 2;
        if ahead(mid) { hi = mid } else { lo = mid }
    }
    Some(hi)
}

/// Break-even with its uncertainty, from resampled sessions.
#[derive(Debug, Clone, PartialEq)]
pub struct Interval {
    pub point: Option<u64>,
    pub low: Option<u64>,
    /// `None` when at least 2.5% of the resamples never break even.
    pub high: Option<u64>,
}

pub fn break_even_interval(
    baseline: &[Vec<f64>],
    candidate: &[Vec<f64>],
    horizon: u64,
    rounds: usize,
) -> Result<Interval, String> {
    let point = break_even(&Curve::from_sessions(baseline)?, &Curve::from_sessions(candidate)?, horizon);
    let mut rng = Rng::new(0x4351);
    let mut found = Vec::with_capacity(rounds);
    for _ in 0..rounds {
        let a = Curve::from_sessions(&resample(baseline, &mut rng))?;
        let b = Curve::from_sessions(&resample(candidate, &mut rng))?;
        found.push(break_even(&a, &b, horizon).map_or(f64::INFINITY, |n| n as f64));
    }
    let side = |q: f64| {
        let v = nearest(&found, q);
        v.is_finite().then_some(v as u64)
    };
    Ok(Interval { point, low: side(0.025), high: side(0.975) })
}

/// Resamples sessions, then calls inside the steady half of each session, so
/// both session-to-session and call-to-call spread reach the interval.
fn resample(sessions: &[Vec<f64>], rng: &mut Rng) -> Vec<Vec<f64>> {
    (0..sessions.len())
        .map(|_| {
            let from = &sessions[rng.below(sessions.len())];
            let half = from.len().div_ceil(2);
            let tail = &from[half..];
            let mut to = from[..half].to_vec();
            to.extend((0..tail.len()).map(|_| tail[rng.below(tail.len())]));
            to
        })
        .collect()
}

/// Nearest-rank quantile. Interpolation would mix finite values with infinity.
fn nearest(values: &[f64], q: f64) -> f64 {
    let mut v = values.to_vec();
    v.sort_by(f64::total_cmp);
    v[((q * v.len() as f64).ceil() as usize).clamp(1, v.len()) - 1]
}

/// The cheapest arm for `n` calls and every arm within the tie band of it.
pub fn cheapest<'a>(arms: &[(&'a str, &dyn Total)], n: u64) -> Option<(&'a str, Vec<&'a str>)> {
    let best = arms.iter().min_by(|a, b| a.1.total(n).total_cmp(&b.1.total(n)))?;
    let limit = best.1.total(n) * (1.0 + TIE);
    let ties = arms.iter().filter(|a| a.0 != best.0 && a.1.total(n) <= limit).map(|a| a.0).collect();
    Some((best.0, ties))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn flat(first: f64, rest: f64, calls: usize) -> Vec<f64> {
        let mut v = vec![rest; calls];
        v[0] = first;
        v
    }

    #[test]
    fn totals_follow_the_measured_prefix_then_the_steady_cost() {
        let c = Curve::from_sessions(&[vec![100.0, 20.0, 10.0, 10.0]]).unwrap();
        assert_eq!(c.total(0), 0.0);
        assert_eq!(c.total(1), 100.0);
        assert_eq!(c.total(2), 120.0);
        assert_eq!(c.total(4), 140.0);
        assert_eq!(c.total(10), 200.0);
    }

    #[test]
    fn one_slow_session_does_not_move_the_curve() {
        let clean = flat(100.0, 10.0, 8);
        let mut noisy = clean.clone();
        noisy[3] = 5_000.0;
        let c = Curve::from_sessions(&[clean.clone(), noisy, clean]).unwrap();
        assert_eq!(c.total(8), 170.0);
    }

    #[test]
    fn too_little_data_is_an_error() {
        assert!(Curve::from_sessions(&[]).is_err());
        assert!(Curve::from_sessions(&[vec![1.0]]).is_err());
    }

    #[test]
    fn break_even_is_the_first_call_count_that_stays_ahead() {
        let slow = Endpoints { cold: 10.0, warm: 10.0 };
        let fast = Endpoints { cold: 100.0, warm: 1.0 };
        // 100 + (n-1) <= 10n  =>  n >= 11
        assert_eq!(break_even(&slow, &fast, 1_000_000), Some(11));
        assert!(fast.total(10) > slow.total(10));
        assert!(fast.total(11) <= slow.total(11));
    }

    #[test]
    fn a_candidate_that_is_never_faster_never_breaks_even() {
        let base = Endpoints { cold: 10.0, warm: 10.0 };
        assert_eq!(break_even(&base, &Endpoints { cold: 100.0, warm: 10.0 }, 1 << 40), None);
        assert_eq!(break_even(&base, &Endpoints { cold: 100.0, warm: 12.0 }, 1 << 40), None);
        // Faster per call, but the horizon is too short to earn the compile back.
        assert_eq!(break_even(&base, &Endpoints { cold: 1e6, warm: 1.0 }, 100), None);
    }

    #[test]
    fn a_free_candidate_breaks_even_on_the_first_call() {
        let base = Endpoints { cold: 10.0, warm: 10.0 };
        assert_eq!(break_even(&base, &Endpoints { cold: 5.0, warm: 5.0 }, 1000), Some(1));
    }

    #[test]
    fn break_even_matches_a_brute_force_scan() {
        let mut rng = Rng::new(1);
        for _ in 0..2_000 {
            let mut draw = |max: usize| 1.0 + rng.below(max) as f64;
            let a: Vec<f64> = (0..6).map(|_| draw(50)).collect();
            let mut b: Vec<f64> = (0..6).map(|_| draw(50)).collect();
            b[0] += draw(2_000);
            let (a, b) = (Curve::from_sessions(&[a]).unwrap(), Curve::from_sessions(&[b]).unwrap());
            let horizon = 5_000;
            let brute = if b.steady() < a.steady() && b.total(horizon) <= a.total(horizon) {
                (1..=horizon).rev().take_while(|&n| b.total(n) <= a.total(n)).last()
            } else {
                None
            };
            assert_eq!(break_even(&a, &b, horizon), brute);
        }
    }

    #[test]
    fn the_interval_covers_the_point_and_reports_never() {
        let base = vec![flat(10.0, 10.0, 16); 4];
        let sure = break_even_interval(&base, &vec![flat(100.0, 1.0, 16); 4], 10_000, 200).unwrap();
        assert_eq!(sure, Interval { point: Some(11), low: Some(11), high: Some(11) });
        // Half the sessions say "faster", half say "slower": the upper end must be open.
        let mut mixed = vec![flat(100.0, 9.0, 16); 2];
        mixed.extend(vec![flat(100.0, 11.0, 16); 2]);
        let unsure = break_even_interval(&base, &mixed, 1_000_000, 400).unwrap();
        assert!(unsure.low.is_some());
        assert_eq!(unsure.high, None);
    }

    #[test]
    fn cheapest_names_ties_inside_the_band() {
        let a = Endpoints { cold: 100.0, warm: 1.0 };
        let b = Endpoints { cold: 104.0, warm: 1.0 };
        let c = Endpoints { cold: 200.0, warm: 1.0 };
        let arms: Vec<(&str, &dyn Total)> = vec![("a", &a), ("b", &b), ("c", &c)];
        assert_eq!(cheapest(&arms, 1), Some(("a", vec!["b"])));
        assert_eq!(cheapest(&[], 1), None);
    }
}
