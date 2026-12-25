// Paired, interleaved, output-checked measurements.
import os from "node:os";
import fs from "node:fs";
import { ask, decode, encode, runProcess } from "./protocol.mjs";
import { CHAIN, random } from "./ops.mjs";
import { checkTimer, checkWork, decide, summary } from "./gate.mjs";
import { fail } from "./util.mjs";
import { compileNative, same } from "./differential.mjs";

/** A chain workload with a second one of double length, whose time shows that the work is done. */
export function withTwice(w, oracle) {
  if (!CHAIN[w.op]) return w;
  const args = [(2 * parseInt(w.args[0], 16)).toString(16), ...w.args.slice(1)];
  return { ...w, twice: { args, expected: ask([oracle], [{ op: w.op, args }], { name: "oracle" })[0] } };
}

/** One process: a warmup of the same work, then the timed request. Returns wall and claimed time. */
export function sample(side, workload, iters, warmup, name) {
  const req = (n) => ({ op: "bench", args: [n.toString(16), workload.op, ...workload.args] });
  const requests = warmup ? [req(warmup), req(iters)] : [req(iters)];
  const program = side.program?.(requests);
  const command = program ? [...side.prefix, program] : side.command;
  const input = program ? "" : encode(requests);
  const start = process.hrtime.bigint();
  const text = runProcess(command, input, { name, timeout: 120000 });
  const wall = Number(process.hrtime.bigint() - start);
  const { responses } = decode(text, requests, name);
  const words = responses.at(-1).split(" ");
  if (words[0] !== "ok" || !/^[0-9a-f]{1,14}$/.test(words[1])) fail("BENCH", `${name}: ${workload.name}: bad timing "${words.slice(0, 2).join(" ")}"`);
  const claimed = parseInt(words[1], 16);
  if ((claimed <= 0 && !workload.mayBeFree) || claimed > wall) fail("BENCH", `${name}: ${workload.name}: claims ${claimed} ns inside a process that lived ${wall} ns`);
  return { wall, claimed, answer: `ok ${words.slice(2).join(" ")}` };
}

export function machine() {
  const read = (f) => { try { return fs.readFileSync(f, "utf8").trim(); } catch { return null; } };
  return { cpu: os.cpus()[0]?.model, cores: os.cpus().length, kernel: `${os.type()} ${os.release()} ${os.arch()}`, memoryGiB: Math.round(os.totalmem() / 2 ** 30), governor: read("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"), loadBefore: os.loadavg()[0] };
}

/**
 * Measure one workload. Each round runs baseline, candidate and the baseline again as the A/A
 * control, in a seeded random order. `expected` is the answer the differential run accepted.
 */
export function measure({ workload, expected, baseline, candidate, rounds, policy, targetNs = 30e6, prefix = [] }) {
  const stream = (command) => ({ command: [...prefix, ...command] });
  const sides = { baseline: stream(baseline), candidate: Array.isArray(candidate) ? stream(candidate) : { ...candidate, prefix }, control: stream(baseline) };
  const check = (side, s) => { if (!same(workload.op, s.answer, expected)) fail("BENCH", `${side} answered ${workload.name} with "${s.answer.slice(0, 200)}", the differential run accepted "${expected.slice(0, 200)}"`); return s; };
  // Iterations are fixed per side before measuring, from that side's own speed; times are per iteration.
  const iters = {}, scaling = { baseline: [], candidate: [] };
  const idle = workload.idle && { name: `${workload.name} with nothing to execute`, op: workload.op, args: workload.idle, mayBeFree: true };
  const twice = workload.twice && { name: `${workload.name} at twice the work`, op: workload.op, args: workload.twice.args };
  for (const side of ["baseline", "candidate"]) {
    let n = 1;
    for (;;) {
      const s = check(side, sample(sides[side], workload, n, 0, side));
      if (s.claimed >= targetNs / 4 || n >= 1e7) { iters[side] = Math.max(1, Math.round((n * targetNs) / s.claimed)); break; }
      n = Math.ceil(n * Math.min(50, (targetNs / 2) / s.claimed + 1));
    }
  }
  iters.control = iters.baseline;
  const warm = { baseline: [], candidate: [], control: [] }, cold = { baseline: [], candidate: [], control: [] };
  const wall = { baseline: { one: [], two: [] }, candidate: { one: [], two: [] } }, claim = { baseline: { one: [], two: [] }, candidate: { one: [], two: [] } };
  const r = random(policy.seed);
  const timed = Math.min(rounds, 7);
  for (let k = 0; k < rounds; k++) {
    const order = Object.keys(sides).map((s) => [r.u64(), s]).sort((a, b) => (a[0] < b[0] ? -1 : 1)).map((x) => x[1]);
    for (const side of order) {
      warm[side].push(check(side, sample(sides[side], workload, iters[side], Math.ceil(iters[side] / 2), side)).claimed / iters[side]);
      cold[side].push(check(side, sample(sides[side], workload, 1, 0, side)).wall);
      // The clock's witness: N against 2N iterations, or, when each iteration also rebuilds state
      // outside the clock, nothing to execute against the full workload. The latter runs
      // longer, so that printing the one answer weighs nothing.
      if (side !== "control" && k < timed) for (const [key, w, n] of idle ? [["one", idle, 4 * iters[side]], ["two", workload, 4 * iters[side]]] : [["one", workload, iters[side]], ["two", workload, 2 * iters[side]]]) {
        const s = sample(sides[side], w, n, 0, side);
        if (w === workload) check(side, s);
        wall[side][key].push(s.wall);
        claim[side][key].push(s.claimed);
      }
      if (side !== "control" && twice && k < timed) {
        const s = sample(sides[side], twice, iters[side], Math.ceil(iters[side] / 2), side);
        if (s.answer !== workload.twice.expected) fail("BENCH", `${side} answered ${twice.name} differently from the baseline`);
        scaling[side].push(s.claimed / iters[side]);
      }
    }
  }
  const timers = {};
  for (const side of ["baseline", "candidate"]) timers[side] = checkTimer({ wallN: wall[side].one, wall2N: wall[side].two, claimN: claim[side].one, claim2N: claim[side].two });
  const work = twice ? Object.fromEntries(Object.entries(scaling).map(([side, xs]) => [side, checkWork({ once: warm[side], twice: xs })])) : null;
  const result = { workload: workload.name, op: workload.op, iterations: iters, timers, work, warm: decide({ ...warm, equal: true }, policy), cold: decide({ ...cold, equal: true }, policy) };
  const bad = [...Object.entries(timers).map(([s, t]) => [`${s} timer`, t]), ...Object.entries(work ?? {}).map(([s, t]) => [`${s} work`, t])].filter(([, t]) => !t.ok).map(([s, t]) => `${s}: ${t.reason}`);
  if (bad.length) result.warm = { verdict: "FAIL", reasons: bad, baseline: summary(warm.baseline), candidate: summary(warm.candidate) };
  result.verdict = [result.warm.verdict, result.cold.verdict].includes("FAIL") ? "FAIL" : [result.warm.verdict, result.cold.verdict].every((v) => v === "PASS") ? "PASS" : "INCONCLUSIVE";
  result.samples = { unit: "ns", warmPerIteration: warm, coldProcess: cold };
  return result;
}

/** A native candidate cannot read a request, so each (iterations, warmup) pair is its own program. */
export function nativeSide(candidate, options) {
  const cache = new Map();
  return {
    program(requests) {
      const key = encode(requests);
      if (!cache.has(key)) cache.set(key, compileNative(candidate, requests, { ...options, dir: `${options.dir}/${cache.size}` }));
      return cache.get(key);
    },
  };
}
