//! Paired speed comparison with an interval instead of a single ratio of medians.

use crate::generate::Rng;

pub fn median(v: &mut [f64]) -> f64 {
    v.sort_unstable_by(f64::total_cmp);
    let n = v.len();
    if n % 2 == 1 { v[n / 2] } else { (v[n / 2 - 1] + v[n / 2]) / 2.0 }
}

pub struct Speed {
    pub a_ns: f64,
    pub b_ns: f64,
    /// Median of per-round `a / b`, with a 95% percentile-bootstrap interval.
    pub ratio: f64,
    pub low: f64,
    pub high: f64,
}

impl Speed {
    pub fn verdict(&self) -> &'static str {
        if self.low > 1.0 {
            "faster"
        } else if self.high < 1.0 {
            "slower"
        } else {
            "no measurable difference"
        }
    }
}

/// Time `a` and `b` back to back in random order each round, so drift in machine load
/// hits both sides, then compare within rounds. Blocks of 10 consecutive rounds are
/// resampled together because neighbouring rounds are correlated.
pub fn compare(rounds: usize, warmup: usize, seed: u64, mut a: impl FnMut() -> f64, mut b: impl FnMut() -> f64) -> Speed {
    let mut rng = Rng::new(seed, 0);
    let (mut xs, mut ys, mut ratios) = (vec![], vec![], vec![]);
    for i in 0..warmup + rounds {
        let (x, y) = if rng.next() & 1 == 0 {
            let x = a();
            (x, b())
        } else {
            let y = b();
            (a(), y)
        };
        if i >= warmup {
            xs.push(x);
            ys.push(y);
            ratios.push(x / y);
        }
    }
    const BLOCK: usize = 10;
    let starts = (ratios.len() - BLOCK + 1) as u64;
    let mut boot: Vec<f64> = (0..1_000)
        .map(|_| {
            let mut s = Vec::with_capacity(rounds + BLOCK);
            while s.len() < rounds {
                let at = rng.below(starts) as usize;
                s.extend_from_slice(&ratios[at..at + BLOCK]);
            }
            median(&mut s)
        })
        .collect();
    boot.sort_unstable_by(f64::total_cmp);
    Speed { a_ns: median(&mut xs), b_ns: median(&mut ys), ratio: median(&mut ratios), low: boot[25], high: boot[974] }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sees_a_real_difference_and_ignores_shared_drift() {
        let clock = std::cell::Cell::new(1.0f64);
        let noise = std::cell::RefCell::new(Rng::new(5, 5));
        let run = |cost: f64| {
            clock.set(clock.get() * 1.002); // the machine keeps getting slower
            cost * clock.get() * (1.0 + noise.borrow_mut().below(50) as f64 / 1_000.0)
        };
        assert_eq!(compare(400, 0, 1, || run(103.0), || run(100.0)).verdict(), "faster");
        assert_eq!(compare(400, 0, 1, || run(100.0), || run(100.0)).verdict(), "no measurable difference");
        assert_eq!(compare(400, 0, 1, || run(100.0), || run(103.0)).verdict(), "slower");
    }
}
