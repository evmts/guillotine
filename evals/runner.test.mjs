import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

test("eval runner rejects invalid case selections before executing a case or writing a report", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval-selection-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const output = path.join(dir, "report.json");
  for (const [args, diagnostic] of [
    [["--case"], /--case/],
    [["--case", "--self-check"], /--case/],
    [["--case", ""], /nonblank/],
    [["--case", "  "], /nonblank/],
    [["--case", "does-not-exist"], /does-not-exist.*microarch-cache-knee/],
    [["--case", "does-not-exist", "--case", "microarch-cache-knee"], /only once/],
  ]) {
    const result = spawnSync(process.execPath, ["evals/runner.mjs", "--self-check", "--output", output, ...args], { encoding: "utf8" });
    assert.equal(result.status, 2, JSON.stringify(args));
    assert.match(result.stderr, diagnostic);
    assert.equal(result.stdout, "");
    assert.equal(fs.existsSync(output), false);
  }
});

test("eval runner validates selection before launching an agent", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval-agent-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const marker = path.join(dir, "started");
  const result = spawnSync(process.execPath, [
    "evals/runner.mjs", "--agent-cmd", 'touch "$EVAL_TEST_MARKER" && exit 1', "--case", "unknown",
  ], { encoding: "utf8", env: { ...process.env, EVAL_TEST_MARKER: marker } });
  assert.equal(result.status, 2);
  assert.match(result.stderr, /Unknown --case/);
  assert.equal(fs.existsSync(marker), false);
});

test("eval runner rejects an empty suite even without a filter", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval empty-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const runner = path.join(dir, "runner.mjs");
  fs.copyFileSync("evals/runner.mjs", runner);
  fs.writeFileSync(path.join(dir, "suite.jsonl"), " \n\n");
  const result = spawnSync(process.execPath, [runner, "--self-check"], { encoding: "utf8" });
  assert.equal(result.status, 2);
  assert.match(result.stderr, /suite\.jsonl is empty/);
  assert.equal(result.stdout, "");
});

test("eval runner scores exactly the selected case", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "eval-selected-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const output = path.join(dir, "report.json");
  const id = "microarch-cache-knee";
  const result = spawnSync(process.execPath, ["evals/runner.mjs", "--self-check", "--case", id, "--output", output], { encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /1\/1 passed/);
  const report = JSON.parse(fs.readFileSync(output, "utf8"));
  assert.equal(report.total, 1);
  assert.equal(report.passed, 1);
  assert.deepEqual(report.results.map((r) => r.id), [id]);
});
