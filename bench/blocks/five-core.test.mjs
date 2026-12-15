// Run: node --test bench/blocks/five-core.test.mjs
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import { runInNewContext } from "node:vm";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { test } from "node:test";
import { DEFAULT_WARMUP, SCHEMA_VERSION, checkParity, coldEvidence, normalizeRow, parseArgs, segregateLegacy } from "./lib/five-core.mjs";

const BUNDLE = { start_block: 1, end_block: 2, block_count: 2, total_transactions: 10, total_gas_used: 990 };
const CFG = { id: "guillotine-t1-1c", label: "Guillotine", family: "guillotine", cores: 1, keccak_cache: false };
// What bench/blocks/main.zig writes for a replay that matched every receipt.
const GOOD = {
  engine: "guillotine", transactions: 10, exact_matches: 10, status_matches: 10, gas_matches: 10, actual_gas_total: 990, expected_gas_total: 990,
  cold_ms: 120.5, realistic_warm_ms: 60.25, warm_median_ms: 100.0, mgas_per_sec: 9.9, txs_per_sec: 100, warmup: 1, iterations: 3,
  cold_source: "warmup_pass", warm_passes: 3, warm_includes_cold_pass: false,
};

test("the default asks every runner for one warmup pass, so a cold pass is timed before the warm ones", () => {
  assert.equal(DEFAULT_WARMUP, 1);
  assert.equal(parseArgs([]).warmup, 1);
  assert.equal(parseArgs(["--warmup", "0"]).warmup, 0);
  assert.equal(parseArgs(["--warmup", "2", "--iterations", "5"]).iterations, 5);
});

test("a count that is not a whole number, a missing value and an unknown flag are refused", () => {
  assert.throws(() => parseArgs(["--warmup", "9".repeat(500)]), /whole number/);
  assert.throws(() => parseArgs(["--warmup", "none"]), /--warmup needs a whole number/);
  assert.throws(() => parseArgs(["--warmup", "-1"]), /--warmup needs a whole number/);
  assert.throws(() => parseArgs(["--iterations", "0"]), /at least 1/);
  assert.throws(() => parseArgs(["--warmup"]), /--warmup needs a value/);
  assert.throws(() => parseArgs(["--cold"]), /Unknown arg/);
});

test("a cold number is believed when the runner names the cold pass", () => {
  assert.deepEqual(coldEvidence({ cold_source: "warmup_pass" }, 1), { source: "warmup_pass", witnessed: true, usable: true });
  assert.deepEqual(coldEvidence({ cold_source: "first_timed_pass" }, 0), { source: "first_timed_pass", witnessed: true, usable: true });
});

test("a runner that says no cold pass was timed has no cold number, whatever was requested", () => {
  const evidence = coldEvidence({ cold_source: "unavailable" }, 0);
  assert.equal(evidence.usable, false);
  assert.equal(evidence.source, "unavailable");
  assert.equal(coldEvidence({ cold_source: "unavailable" }, 1).usable, false);
});

test("a runner with no witness is believed only when a warmup pass was requested", () => {
  assert.deepEqual(coldEvidence({}, 1), { source: "warmup_pass_requested", witnessed: false, usable: true });
  const none = coldEvidence({}, 0);
  assert.equal(none.usable, false);
  assert.match(none.reason, /--warmup 0/);
});

test("parity is checked against the corpus: transactions, status, gas and total gas", () => {
  assert.deepEqual(checkParity(GOOD, BUNDLE), { ok: true, reasons: [], evidence: "per_transaction_counters" });
});

test("counters that agree with each other but not with the corpus fail", () => {
  // The old check was verified_txs === total_txs. A replay of 9 of the 10 transactions passed it.
  const short = { ...GOOD, transactions: 9, exact_matches: 9, status_matches: 9, gas_matches: 9 };
  const parity = checkParity(short, BUNDLE);
  assert.equal(parity.ok, false);
  assert.ok(parity.reasons.includes("transactions 9 != corpus 10"));
  assert.ok(parity.reasons.includes("exact_matches 9 != corpus 10"));
});

test("an expected-gas total that differs from the corpus fails, even when actual equals expected", () => {
  const parity = checkParity({ ...GOOD, actual_gas_total: 991, expected_gas_total: 991 }, BUNDLE);
  assert.equal(parity.ok, false);
  assert.deepEqual(parity.reasons, ["actual_gas_total 991 != corpus 990", "expected_gas_total 991 != corpus 990"]);
  assert.equal(checkParity({ ...GOOD, expected_gas_total: 989 }, BUNDLE).ok, false);
});

test("a status or gas mismatch on one transaction fails", () => {
  assert.equal(checkParity({ ...GOOD, status_matches: 9 }, BUNDLE).ok, false);
  assert.equal(checkParity({ ...GOOD, gas_matches: 9 }, BUNDLE).ok, false);
  assert.equal(checkParity({ ...GOOD, status_matches: undefined }, BUNDLE).ok, false);
});

test("a runner that writes only a summary is compared with the corpus too, and says so", () => {
  const summary = { verified_txs: 10, total_txs: 10, total_gas_used: 990, cold_total_ms: 130, warm_median_ms: 110 };
  assert.deepEqual(checkParity(summary, BUNDLE), { ok: true, reasons: [], evidence: "runner_summary" });
  assert.equal(checkParity({ ...summary, total_gas_used: 1 }, BUNDLE).ok, false);
  assert.equal(checkParity({ ...summary, verified_txs: 9, total_txs: 9 }, BUNDLE).ok, false);
});

test("a bundle with no totals cannot verify anything", () => {
  assert.equal(checkParity(GOOD, { start_block: 1 }).ok, false);
});

test("a genuine cold pass keeps its time and names its source", () => {
  const row = normalizeRow(CFG, GOOD, BUNDLE, { warmup: 1, iterations: 3 }, 1.5);
  assert.equal(row.status, "ok");
  assert.equal(row.cold_ms, 120.5);
  assert.equal(row.cold_source, "warmup_pass");
  assert.equal(row.cold_witnessed, true);
  assert.equal(row.warm_ms, 100);
  assert.equal(row.parity_ok, true);
  assert.equal(row.expected_gas, 990);
});

test("an absent cold pass yields null, a reason and an untouched warm number; never a warmed time", () => {
  const raw = { ...GOOD, cold_ms: null, realistic_warm_ms: null, cold_source: "unavailable", warmup: 0 };
  const row = normalizeRow(CFG, raw, BUNDLE, { warmup: 0, iterations: 3 }, 1.5);
  assert.equal(row.status, "ok");
  assert.equal(row.cold_ms, null);
  assert.equal(row.cold_mgas, null);
  assert.match(row.cold_unavailable_reason, /unavailable/);
  assert.equal(row.warm_ms, 100);
});

test("a number an old runner calls cold is dropped when nothing ties it to a cold pass", () => {
  // The shape main.zig wrote before the fix under --warmup 0: cold_ms is the last warmed replay.
  const { cold_source, warm_passes, warm_includes_cold_pass, warmup, ...old } = { ...GOOD, cold_ms: 95.0 };
  const row = normalizeRow(CFG, old, BUNDLE, { warmup: 0, iterations: 3 }, 1.5);
  assert.equal(row.cold_ms, null);
  assert.equal(row.cold_source, "unavailable");
  assert.equal(row.warm_may_include_cold_pass, true);
});

test("a lone timed replay that is the cold pass is not reported as warm", () => {
  const raw = { ...GOOD, cold_source: "first_timed_pass", warm_passes: 1, warm_includes_cold_pass: true, warm_median_ms: 120.5 };
  const row = normalizeRow(CFG, raw, BUNDLE, { warmup: 0, iterations: 1 }, 1.5);
  assert.equal(row.cold_ms, 120.5);
  assert.equal(row.warm_ms, null);
  assert.equal(row.warm_mgas, null);
  assert.equal(row.txs_per_sec, null);
});

test("a row that does not match the corpus carries no timing at all", () => {
  const row = normalizeRow(CFG, { ...GOOD, actual_gas_total: 991, expected_gas_total: 991 }, BUNDLE, { warmup: 1, iterations: 3 }, 1.5);
  assert.equal(row.status, "parity_failed");
  assert.equal(row.parity_ok, false);
  for (const key of ["cold_ms", "warm_ms", "cold_mgas", "warm_mgas"]) assert.equal(key in row, false, key);
  assert.match(row.reason, /actual_gas_total 991 != corpus 990/);
});

test("a file written before schema 2 keeps its numbers under legacy names and loses its Cold columns", () => {
  // Two rows of the file published 2026-12-07 (iterations 2, no warmup field): Cold below Warm, and revm Cold equal to Warm.
  const legacy = { schema_version: 1, iterations: 2, bundles: [{ bundle_name: "26498000-26498099", configs: [
    { id: "guillotine-t2-async-5c", status: "ok", cold_ms: 986.42, cold_mgas: 3014.0, warm_ms: 1070.37, warm_mgas: 2777.6 },
    { id: "revm-1c", status: "ok", cold_ms: 1867.87, cold_mgas: 1591.7, warm_ms: 1867.87, warm_mgas: 1591.7 },
    { id: "evm2-tco-1c", status: "failed", reason: "exit 1" },
  ] }] };
  const out = segregateLegacy(legacy);
  const [guillotine, revm, failed] = out.bundles[0].configs;
  assert.equal(guillotine.cold_ms, null);
  assert.equal(guillotine.cold_mgas, null);
  assert.equal(guillotine.legacy_cold_ms, 986.42);
  assert.equal(guillotine.cold_source, "legacy_unwitnessed");
  assert.equal(guillotine.warm_ms, 1070.37);
  assert.equal(revm.legacy_cold_ms, 1867.87);
  assert.deepEqual(failed, { id: "evm2-tco-1c", status: "failed", reason: "exit 1" });
  assert.equal(out.legacy.cold_evidence, "none");
  assert.equal(legacy.bundles[0].configs[0].cold_ms, 986.42, "the input is not modified");
});

test("a schema 2 file and a missing file pass through unchanged", () => {
  const current = { schema_version: SCHEMA_VERSION, warmup: 1, bundles: [{ configs: [{ id: "x", status: "ok", cold_ms: 5, cold_source: "warmup_pass" }] }] };
  assert.equal(segregateLegacy(current), current);
  assert.equal(segregateLegacy(null), null);
  // Schema 2 without a recorded warmup count proves nothing either.
  assert.equal(segregateLegacy({ schema_version: SCHEMA_VERSION, bundles: [{ configs: [{ id: "x", status: "ok", cold_ms: 5 }] }] }).bundles[0].configs[0].cold_ms, null);
});

// ---- the real caller: bench-5core.mjs against a stand-in for guillotine-bench-blocks ------------------------
// The stand-in follows the contract of bench/blocks/main.zig: a warmup pass is the cold pass; with --warmup 0 the
// first timed replay is cold unless workers were prewarmed (here: a background-worker config), and then no cold
// number exists. It records the arguments it was given.
const STUB = `#!/usr/bin/env node
const fs = require("node:fs");
const a = process.argv.slice(2);
const arg = (flag) => a[a.indexOf(flag) + 1];
const warmup = Number(arg("--warmup")), iterations = Number(arg("--iterations"));
const prewarmed = a.includes("--jit-bg-workers");
const source = warmup > 0 ? "warmup_pass" : prewarmed ? "unavailable" : "first_timed_pass";
const gas = Number(process.env.STUB_GAS || 990), txs = Number(process.env.STUB_TXS || 10);
fs.appendFileSync(process.env.STUB_LOG, JSON.stringify(a) + "\\n");
fs.writeFileSync(arg("--json"), JSON.stringify({
  engine: "guillotine", transactions: txs, exact_matches: txs, status_matches: txs, gas_matches: txs, actual_gas_total: gas, expected_gas_total: gas,
  cold_ms: source === "unavailable" ? null : 120.5, realistic_warm_ms: source === "unavailable" ? null : 60.25, warm_median_ms: 100, mgas_per_sec: 9.9, txs_per_sec: 100,
  warmup, iterations, cold_source: source, warm_passes: iterations, warm_includes_cold_pass: source === "first_timed_pass" && iterations === 1,
}));
`;

function runFiveCore(extra, env = {}) {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "five-core-test-"));
  try {
    const bin = path.join(tmp, "zig-bin");
    fs.mkdirSync(bin);
    fs.mkdirSync(path.join(tmp, "peers"));
    fs.writeFileSync(path.join(bin, "guillotine-bench-blocks"), STUB, { mode: 0o755 });
    const bundle = path.join(tmp, "26498000-26498099.json");
    fs.writeFileSync(bundle, JSON.stringify(BUNDLE));
    const out = path.join(tmp, "five-core.json");
    const log = path.join(tmp, "calls.log");
    const core = process.platform === "linux" ? fs.readFileSync("/proc/self/status", "utf8").match(/Cpus_allowed_list:\s*(\d+)/)[1] : "0";
    const proc = spawnSync(process.execPath, [path.join(import.meta.dirname, "bench-5core.mjs"), "--bundle", bundle, "--out", out, "--zig-bin-dir", bin,
      "--blocks-bin-dir", path.join(tmp, "peers"), "--core1", core, "--cores5", core, ...extra], { encoding: "utf8", env: { ...process.env, STUB_LOG: log, ...env } });
    const calls = fs.existsSync(log) ? fs.readFileSync(log, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : [];
    return { status: proc.status, stderr: proc.stderr, calls, doc: fs.existsSync(out) ? JSON.parse(fs.readFileSync(out, "utf8")) : null };
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

const warmupOf = (call) => call[call.indexOf("--warmup") + 1];
const rowsOf = (run) => run.doc.bundles[0].configs;

test("bench-5core.mjs with no --warmup passes --warmup 1 to every runner and records witnessed cold passes", () => {
  const run = runFiveCore([]);
  assert.equal(run.status, 0, run.stderr);
  assert.ok(run.calls.length >= 3);
  assert.ok(run.calls.every((call) => warmupOf(call) === "1"), "every runner got --warmup 1");
  assert.equal(run.doc.schema_version, SCHEMA_VERSION);
  assert.equal(run.doc.warmup, 1);
  for (const row of rowsOf(run)) {
    assert.equal(row.status, "ok");
    assert.equal(row.cold_ms, 120.5);
    assert.equal(row.cold_source, "warmup_pass");
    assert.equal(row.parity_ok, true);
  }
  assert.equal(segregateLegacy(run.doc), run.doc, "its own output is not legacy");
});

test("bench-5core.mjs --warmup 0 keeps a cold number only where the runner names a cold pass", () => {
  const run = runFiveCore(["--warmup", "0"]);
  assert.equal(run.status, 0, run.stderr);
  assert.ok(run.calls.every((call) => warmupOf(call) === "0"));
  const rows = rowsOf(run);
  const prewarmed = rows.filter((row) => row.cores === 5);
  const single = rows.filter((row) => row.cores === 1);
  assert.ok(prewarmed.length >= 1 && single.length >= 1);
  for (const row of prewarmed) {
    assert.equal(row.cold_ms, null, row.id);
    assert.equal(row.cold_mgas, null, row.id);
    assert.equal(row.cold_source, "unavailable");
    assert.equal(row.warm_ms, 100);
  }
  for (const row of single) {
    assert.equal(row.cold_ms, 120.5, row.id);
    assert.equal(row.cold_source, "first_timed_pass");
  }
  assert.match(run.stderr, /cold=n\/a/);
});

test("bench-5core.mjs fails, and writes no timing, when a runner's gas equals its own expectation but not the corpus", () => {
  const run = runFiveCore([], { STUB_GAS: "991" });
  assert.equal(run.status, 1);
  for (const row of rowsOf(run)) {
    assert.equal(row.status, "parity_failed");
    assert.equal("cold_ms" in row, false);
    assert.equal("warm_ms" in row, false);
  }
  assert.match(run.stderr, /row\(s\) not ok/);
});

test("bench-5core.mjs fails when a runner replays fewer transactions than the corpus holds", () => {
  const run = runFiveCore([], { STUB_TXS: "9" });
  assert.equal(run.status, 1);
  assert.ok(rowsOf(run).every((row) => row.status === "parity_failed" && /transactions 9 != corpus 10/.test(row.reason)));
});

test("timings below output resolution cannot produce infinite throughput", () => {
  const row = normalizeRow(CFG, { ...GOOD, cold_ms: 0.004, warm_median_ms: 0.004 }, BUNDLE, parseArgs([]), 1);
  for (const key of ["cold_ms", "warm_ms", "cold_mgas", "warm_mgas", "txs_per_sec"]) assert.equal(row[key], null, key);
});

test("single cold replay shows no invented warm numbers on the CLI or the site", async () => {
  const run = runFiveCore(["--warmup", "0", "--iterations", "1"]);
  assert.equal(run.status, 0, run.stderr);
  assert.match(run.stderr, /warm=n\/a/);
  assert.doesNotMatch(run.stderr, /warm=null/);
  const configs = rowsOf(run).filter((row) => row.cold_source === "first_timed_pass");
  assert.ok(configs.length > 0);
  const five_core = { bundles: [{ ...BUNDLE, configs }] };
  const panel = {};
  let init;
  runInNewContext(fs.readFileSync(new URL("../site/diversified/diversified-lab.js", import.meta.url), "utf8"), {
    document: {
      readyState: "loading",
      addEventListener: (_, callback) => { init = callback; },
      getElementById: (id) => id === "div-five-core-panel" ? panel : null,
    },
    fetch: async () => ({ ok: true, json: async () => ({ diversified: { five_core } }) }),
    console: { error: (_, error) => { throw error; } },
  });
  await init();
  assert.match(panel.innerHTML, /120\.5 ms/);
  assert.doesNotMatch(panel.innerHTML, /null ms|>0 MGas\/s|>0<\/strong>/);
});
