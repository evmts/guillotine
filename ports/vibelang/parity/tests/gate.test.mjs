import test from "node:test";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import { DEFAULT_POLICY as P, checkTimer, checkWork, decide, median, pairedRatio } from "../lib/gate.mjs";
import { measure } from "../lib/bench.mjs";
import { random, reference, word } from "../lib/ops.mjs";

const noise = (seed, base, spread, n = 20) => { const r = random(seed); return Array.from({ length: n }, () => base * (1 + spread * (r.below(2001) / 1000 - 1))); };
const run = (scale, over = {}) => decide({ baseline: noise(1, 1000, 0.01), candidate: noise(2, 1000 * scale, 0.01), control: noise(3, 1000, 0.01), equal: true, ...over });

test("a faster candidate passes and a slower one fails", () => {
  assert.equal(run(0.9).verdict, "PASS");
  assert.equal(run(1.1).verdict, "FAIL");
  assert.ok(Math.abs(run(1.1).ratio.ratio - 1.1) < 0.02);
});
test("a tie is inconclusive: the gate never rounds in the candidate's favour", () => assert.equal(run(1).verdict, "INCONCLUSIVE"));
test("unequal outputs fail before any time is looked at", () => {
  for (const equal of [false, undefined, "yes"]) { const r = run(0.5, { equal }); assert.equal(r.verdict, "FAIL"); assert.equal(r.ratio, undefined); }
});
test("few pairs, missing samples, noise and a biased control never pass", () => {
  const few = noise(1, 1000, 0.01, P.minPairs - 1);
  assert.equal(decide({ baseline: few, candidate: few.map((x) => x / 2), control: few, equal: true }).verdict, "INCONCLUSIVE");
  assert.equal(run(0.5, { candidate: noise(2, 500, 0.01, 10) }).verdict, "FAIL");
  assert.match(run(0.5, { control: noise(3, 1040, 0.001) }).reasons.join(), /biased/);
  assert.equal(run(0.5, { candidate: noise(2, 500, 0.6) }).verdict, "INCONCLUSIVE");
  assert.match(run(0.5, { control: noise(9, 1000, 0.7) }).reasons.join(), /control/);
});
test("zero, negative and non-finite samples are errors", () => {
  for (const bad of [0, -1, NaN, Infinity]) assert.throws(() => pairedRatio([1, bad], [1, 1], P), /not a positive time/);
  assert.throws(() => median([]), /nothing/);
});
test("the timer check wants claimed time to grow with wall time", () => {
  const w = { wallN: [100, 101, 99], wall2N: [180, 181, 179] };
  assert.equal(checkTimer({ ...w, claimN: [80], claim2N: [160] }).ok, true);
  assert.equal(checkTimer({ ...w, claimN: [40], claim2N: [80] }).ok, false);
  assert.equal(checkTimer({ ...w, claimN: [10], claim2N: [10] }).ok, false);
});

const fake = (mode) => [process.execPath, fileURLToPath(new URL("./fake_adapter.mjs", import.meta.url)), mode];
const workload = { name: "w", op: "chain.add", args: ["c8", word(5n), word(1n << 200n), word(1n)] };
const expected = reference({ op: workload.op, args: workload.args });
const go = (candidate, over = {}) => measure({ workload, expected, baseline: fake("ok"), candidate: fake(candidate), rounds: 2, policy: { ...P, minPairs: 2 }, targetNs: 4e6, ...over });

test("end to end: a wrong answer stops the measurement", () => assert.throws(() => go("wrong-last"), /answered w with/));
test("end to end: a baseline that answers wrongly stops it too", () => assert.throws(() => go("ok", { expected: `ok ${word(1n)}` }), /baseline answered/));
test("end to end: a clock that leaves out half the work fails the warm gate", () => {
  const r = go("half-timer");
  assert.equal(r.warm.verdict, "FAIL");
  assert.match(r.warm.reasons.join(), /candidate timer/);
  assert.equal(r.verdict, "FAIL");
});
test("work that does not scale with its size is refused", () => {
  assert.equal(checkWork({ once: [10, 11, 10], twice: [20, 21, 20] }).ok, true);
  assert.equal(checkWork({ once: [1.3, 1.3, 1.3], twice: [1.3, 1.4, 1.3] }).ok, false);
  assert.equal(checkWork({ once: [10, 10, 10], twice: [40, 40, 40] }).ok, false);
});
test("a noisy host cannot pass a port, and cannot excuse one that is far slower", () => {
  const noisy = Array.from({ length: 15 }, (_, i) => (i % 2 ? 90 : 112)), control = [...noisy].reverse().map((x, i) => x * (i % 3 ? 1.1 : 0.92));
  assert.equal(decide({ baseline: noisy, candidate: noisy.map((x) => x * 0.5), control, equal: true }).verdict, "INCONCLUSIVE");
  assert.equal(decide({ baseline: noisy, candidate: noisy.map((x) => x * 1.05), control, equal: true }).verdict, "INCONCLUSIVE");
  assert.equal(decide({ baseline: noisy, candidate: noisy.map((x) => x * 9), control, equal: true }).verdict, "FAIL");
});
