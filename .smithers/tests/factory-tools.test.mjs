import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { resolve } from "node:path";
import test from "node:test";

const ROOT = resolve(import.meta.dirname, "..", "..");

function run(bin, args) {
  return spawnSync(bin, args, { cwd: ROOT, encoding: "utf8", timeout: 120_000 });
}

test("factory-host-guard.sh parses and passes its admission self-test", () => {
  assert.equal(run("bash", ["-n", "scripts/factory-host-guard.sh"]).status, 0);
  const res = run("bash", ["scripts/factory-host-guard.sh", "--self-test"]);
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.match(res.stdout, /campaign state \(load 79\.7, 6 GiB\) offloads to nyc-01/);
  assert.doesNotMatch(res.stdout, /FAIL/);
});

test("bench-pinned and ab-perf-gate unit tests pass", () => {
  assert.equal(run("bash", ["-n", "scripts/bench-pinned.sh"]).status, 0);
  const res = run("python3", ["-m", "unittest", "scripts/test_bench_pinned.py", "scripts/test_ab_perf_gate.py"]);
  assert.equal(res.status, 0, res.stdout + res.stderr);
});

test("jit-ab receipt runner unit tests pass", () => {
  const res = run("python3", ["-m", "unittest", "scripts/test_jit_ab.py"]);
  assert.equal(res.status, 0, res.stdout + res.stderr);
});

test("docs/research/failed-experiments.md keeps the required entry shape", () => {
  const res = run("python3", ["scripts/ab-perf-gate.py", "check-log"]);
  assert.equal(res.status, 0, res.stdout + res.stderr);
});

test("a recorded A/A control (identical binaries on nyc-01) is discarded, never kept", () => {
  const res = run("python3", [
    "scripts/ab-perf-gate.py", "decide", "--ab", ".smithers/tests/fixtures/ab-aa-nyc-01.json", "--min-pairs", "4",
    "--no-log", "--json", "--title", "A/A control replay", "--hypothesis", "identical binaries"
  ]);
  assert.equal(res.status, 1, res.stdout + res.stderr);
  const decision = JSON.parse(res.stdout);
  assert.equal(decision.verdict, "DISCARD");
  assert.equal(decision.logged_entry, null);
  assert.ok(Math.abs(decision.primary.gain_pct) < 0.25, `A/A drift ${decision.primary.gain_pct}%`);
});
