// The benchmark gate. It never averages away a doubt: too few pairs, a noisy host, a control that
// moves or a timer that disagrees with the wall clock each end in a verdict that is not PASS.
import { fail } from "./util.mjs";
import { random } from "./ops.mjs";

export const DEFAULT_POLICY = {
  minPairs: 15,
  /** PASS needs the upper 95% bound of candidate/baseline at or below this. */
  maxRatio: 1.0,
  /** The A/A control's 95% interval must contain 1 and lie inside 1 +/- this. */
  controlBand: 0.05,
  /** Largest accepted median absolute deviation relative to the median, per side. */
  maxDispersion: 0.1,
  resamples: 4000,
  seed: 2026,
};

export function median(xs) {
  if (!xs.length) fail("GATE", "median of nothing");
  const s = [...xs].sort((a, b) => a - b);
  const h = s.length >> 1;
  return s.length % 2 ? s[h] : (s[h - 1] + s[h]) / 2;
}
export const mad = (xs) => { const m = median(xs); return median(xs.map((x) => Math.abs(x - m))); };

export function summary(xs) {
  const m = median(xs), s = [...xs].sort((a, b) => a - b);
  return { n: xs.length, median: m, mad: mad(xs), relativeMad: mad(xs) / m, min: s[0], max: s.at(-1), p25: s[Math.floor((s.length - 1) * 0.25)], p75: s[Math.ceil((s.length - 1) * 0.75)] };
}

/** Median of paired ratios with a percentile bootstrap 95% interval. */
export function pairedRatio(baseline, candidate, { resamples, seed }) {
  if (baseline.length !== candidate.length) fail("GATE", "unpaired samples");
  for (const x of [...baseline, ...candidate]) if (!Number.isFinite(x) || x <= 0) fail("GATE", `sample ${x} is not a positive time`);
  const logs = baseline.map((b, i) => Math.log(candidate[i] / b));
  const r = random(seed);
  const boot = Array.from({ length: resamples }, () => median(logs.map(() => logs[r.below(logs.length)]))).sort((a, b) => a - b);
  return { ratio: Math.exp(median(logs)), low: Math.exp(boot[Math.floor(resamples * 0.025)]), high: Math.exp(boot[Math.ceil(resamples * 0.975) - 1]) };
}

/** Decide one workload. `control` is baseline-versus-baseline from the same interleaved rounds. */
export function decide({ baseline, candidate, control, equal }, policy = DEFAULT_POLICY) {
  const reasons = [];
  if (equal !== true) return { verdict: "FAIL", reasons: ["outputs are not proven equal; no timing is reported"] };
  const n = baseline.length;
  if (n < policy.minPairs) return { verdict: "INCONCLUSIVE", reasons: [`${n} pairs, need ${policy.minPairs}`] };
  if (candidate.length !== n || control.length !== n) return { verdict: "FAIL", reasons: ["samples are missing"] };
  const out = { baseline: summary(baseline), candidate: summary(candidate), control: pairedRatio(baseline, control, policy), ratio: pairedRatio(baseline, candidate, policy) };
  if (out.control.low > 1 || out.control.high < 1) reasons.push(`A/A control is biased: ${band(out.control)}`);
  if (out.control.high > 1 + policy.controlBand || out.control.low < 1 - policy.controlBand) reasons.push(`A/A control is too wide: ${band(out.control)}`);
  for (const side of ["baseline", "candidate"]) if (out[side].relativeMad > policy.maxDispersion) reasons.push(`${side} disperses by ${(out[side].relativeMad * 100).toFixed(1)}%`);
  // Noise excuses a close result, not one that lies beyond what the control itself moved.
  const noise = Math.max(out.control.high, 1 / out.control.low);
  if (reasons.length && out.ratio.low <= policy.maxRatio * noise ** 2) return { verdict: "INCONCLUSIVE", reasons, ...out };
  if (!reasons.length && out.ratio.high <= policy.maxRatio) return { verdict: "PASS", reasons, ...out };
  if (out.ratio.low > policy.maxRatio) return { verdict: "FAIL", reasons: [...reasons, `candidate takes ${out.ratio.ratio.toFixed(2)}x the baseline's time, 95% ${band(out.ratio)}, limit ${policy.maxRatio}`], ...out };
  return { verdict: "INCONCLUSIVE", reasons: [`the interval ${band(out.ratio)} contains the limit ${policy.maxRatio}`], ...out };
}
const band = (r) => `[${r.low.toFixed(3)}, ${r.high.toFixed(3)}]`;

/**
 * Twice the work inside one request must take about twice as long. A compiler that hoists or folds
 * the kernel, on either side, leaves a time that does not depend on the work.
 */
export function checkWork({ once, twice }) {
  const ratio = median(twice) / median(once);
  return { ok: ratio >= 1.5 && ratio <= 2.7, ratio, reason: `twice the work takes ${ratio.toFixed(3)}x the time` };
}

/**
 * An adapter times itself, so its clock needs a witness. Between a process with less work and one
 * with more, the extra wall time must match the extra time it reports. A window that leaves work out
 * shows here.
 */
export function checkTimer({ wallN, wall2N, claimN, claim2N }, tolerance = 0.2) {
  const wall = median(wall2N) - median(wallN), claim = median(claim2N) - median(claimN);
  if (!(wall > 0) || !(claim > 0)) return { ok: false, reason: `more work did not add time (wall ${Math.round(wall)} ns, claimed ${Math.round(claim)} ns)` };
  const ratio = claim / wall;
  return { ok: ratio >= 1 - tolerance && ratio <= 1 + tolerance, ratio, reason: `claimed/wall slope ${ratio.toFixed(3)}` };
}
