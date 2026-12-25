import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { OBLIGATIONS, RECEIPT, coverage, exportedNames, loadClaims, planRuns } from "../lib/coverage.mjs";
import { classify } from "../lib/inventory.mjs";
import { ROOT, sha256File } from "../lib/util.mjs";

const IMPL = "ports/vibelang/parity/tests/sample.vibe";
const config = { baseline: "b".repeat(40), classes: [{ name: "gen", match: "^gen/", scope: "excluded" }, { name: "src", match: "^src/", scope: "port" }] };
const modules = [
  { path: "src/a.zig", blob: "1", class: "src", api: ["fn add", "fn sub"], tests: ["adds"], formal: ["add"] },
  { path: "src/b.zig", blob: "2", class: "src", api: [], tests: [], formal: [] },
  { path: "gen/c.zig", blob: "3", class: "gen", api: [], tests: [], formal: [] },
];
const kindFor = { positive: "suite", negative: "suite", e2e: "suite", fuzz: "differential", differential: "differential", formal: "differential", fixtures: "fixtures", benchmark: "bench" };

const ref = (k) => `r-${kindFor[k]}${kindFor[k] === "suite" ? "#adds" : ""}`;

function setup(change = {}, receiptChange = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "parity-cov-"));
  for (const kind of new Set(Object.values(kindFor)))
    fs.writeFileSync(path.join(dir, `r-${kind}.json`), JSON.stringify({ schema: RECEIPT, id: `r-${kind}`, kind, pass: true, tests: ["adds"], perOp: { "a.add": { unit: "src/a.zig::add", everyInput: true, mismatches: 0, outside: 0 } }, baseline: config.baseline, candidate: { target: "bun", sources: [{ path: IMPL, sha256: sha256File(path.join(ROOT, "tests/sample.vibe")) }] }, ...receiptChange }));
  const claim = { id: "x", owner: "t", target: "bun", implementation: [IMPL], modules: [{ path: "src/a.zig", blob: "1", api: { "fn add": "add", "fn sub": "sub" }, tests: { adds: "r-suite#adds" } }],
    obligations: Object.fromEntries(Object.keys(OBLIGATIONS).map((k) => [k, { evidence: [ref(k)] }])), ...change };
  try { return coverage({ config, modules, claims: [claim], receipts: dir }); } finally { fs.rmSync(dir, { recursive: true }); }
}
const row = (c) => c.rows.find((r) => r.path === "src/a.zig");

test("full evidence verifies the module, and only that module", () => {
  const c = setup();
  assert.deepEqual(row(c).problems, []);
  assert.deepEqual(c.totals, { files: 3, port: 2, excluded: 1, unported: 1, partial: 0, verified: 1 });
  assert.equal(c.complete, false);
});
test("a missing declaration, a wrong mapping or an unmapped test keeps it partial", () => {
  const mod = (m) => ({ modules: [{ path: "src/a.zig", blob: "1", api: { "fn add": "add", "fn sub": "sub" }, tests: { adds: "r-suite#adds" }, ...m }] });
  assert.match(row(setup(mod({ api: { "fn add": "add" } }))).problems.join(), /1 of 2 declarations unmapped/);
  assert.match(row(setup(mod({ api: { "fn add": "add", "fn sub": "nope" } }))).problems.join(), /does not export/);
  assert.match(row(setup(mod({ tests: {} }))).problems.join(), /1 of 1 baseline tests unmapped/);
  assert.equal(row(setup(mod({ tests: {} }))).status, "partial");
});
test("receipts that failed, are stale, or ran something else do not count", () => {
  for (const [change, want] of [[{ pass: false }, /did not pass/], [{ pass: "true" }, /did not pass/], [{ baseline: "c" }, /another baseline/], [{ kind: "note" }, /need/], [{ schema: "v0" }, /unknown schema/],
    [{ candidate: { target: "native", sources: [] } }, /ran target native/], [{ candidate: { target: "bun", sources: [{ path: IMPL, sha256: "0" }] } }, /did not run the current/], [{ candidate: undefined }, /ran target undefined/]]) {
    const r = row(setup({}, change));
    assert.equal(r.status, "partial");
    assert.match(r.problems.join(), want);
  }
});
test("a stated gap is reported and never verifies", () => {
  const o = Object.fromEntries(Object.keys(OBLIGATIONS).map((k) => [k, { evidence: [ref(k)] }]));
  const r = row(setup({ obligations: { ...o, formal: { gap: "no prover" } } }));
  assert.equal(r.status, "partial");
  assert.deepEqual(r.problems, ["formal: no prover; 1 functions have baseline models and are not compared on every input: add"]);
  // Without baseline models there is nothing formal to owe.
  const none = { path: "src/b.zig", blob: "2", api: {}, tests: {} };
  const c = setup({ modules: [none], obligations: { ...o, formal: { gap: "no prover" } } });
  assert.equal(c.rows.find((x) => x.path === "src/b.zig").status, "verified");
});
test("a proven function needs every input compared", () => {
  const formal = (o) => row(setup({}, { perOp: { "a.add": { unit: "src/a.zig::add", everyInput: true, mismatches: 0, outside: 0, ...o } } })).problems.join();
  assert.equal(formal({}), "");
  for (const o of [{ everyInput: false }, { mismatches: 1 }, { outside: 1 }, { unit: "src/b.zig::add" }]) assert.match(formal(o), /not compared on every input: add/);
});
test("a mapped function that no run calls by name is listed", () => {
  assert.deepEqual(row(setup()).notCalledByName, ["fn sub"]);
  assert.deepEqual(row(setup({}, { perOp: {} })).notCalledByName, ["fn add", "fn sub"]);
});
test("a proof for one function does not stand for another of the same name", () => {
  modules[0].api.push("fn Other.add");
  try { assert.match(row(setup()).problems.join(), /not compared on every input: add/); } finally { modules[0].api.pop(); }
});
test("a suite receipt counts one named test at a time", () => {
  const mod = (t) => ({ modules: [{ path: "src/a.zig", blob: "1", api: { "fn add": "add", "fn sub": "sub" }, tests: { adds: t } }] });
  assert.match(row(setup(mod("r-suite"))).problems.join(), /name the test/);
  assert.match(row(setup(mod("r-suite#ghost"))).problems.join(), /has no test "ghost"/);
});
test("claims that contradict the baseline stop the run", () => {
  const m = { path: "src/a.zig", blob: "1", api: {}, tests: {} };
  for (const [change, want] of [[{ implementation: ["ports/vibelang/parity/adapters/host.ts"] }, /not VibeLang/], [{ implementation: ["ports/none.vibe"] }, /does not exist/], [{ implementation: ["../x.vibe"] }, /not a path inside/],
    [{ modules: [{ ...m, path: "src/z.zig" }] }, /not in the baseline/], [{ modules: [{ ...m, blob: "9" }] }, /the claim names 9/], [{ modules: [{ ...m, path: "gen/c.zig", blob: "3" }] }, /excluded/],
    [{ modules: [{ ...m, api: { "fn mul": "mul" } }] }, /no declaration/], [{ modules: [{ ...m, tests: { ghost: "r" } }] }, /no test/], [{ modules: [m, m] }, /claimed by/]])
    assert.throws(() => setup(change), want);
});
test("claim files: schema, id, and evidence or gap but never both or neither", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "parity-claims-"));
  const ok = Object.fromEntries(Object.keys(OBLIGATIONS).map((k) => [k, { gap: "none yet" }]));
  const base = { schema: "vibelang-parity-claim-v1", id: "x", owner: "o", target: "bun", implementation: ["a.vibe"], modules: [{ path: "p", blob: "b", api: {}, tests: {} }], obligations: ok };
  const load = (c) => { fs.writeFileSync(path.join(dir, "x.json"), JSON.stringify(c)); return loadClaims(dir); };
  assert.equal(load(base).length, 1);
  for (const [c, want] of [[{ ...base, id: "y" }, /must equal the file name/], [{ ...base, done: true }, /unknown key "done"/], [{ ...base, target: "wasm" }, /native or bun/], [{ ...base, modules: [] }, /needs an implementation/],
    [{ ...base, obligations: { ...ok, fuzz: {} } }, /either evidence or a gap/], [{ ...base, obligations: { ...ok, fuzz: { gap: "g", evidence: ["r"] } } }, /either evidence or a gap/], [{ ...base, obligations: { ...ok, fuzz: { evidence: [] } } }, /empty evidence/]])
    assert.throws(() => load(c), want);
  const { fuzz, ...missing } = ok;
  assert.throws(() => load({ ...base, obligations: missing }), /lacks "fuzz"/);
  fs.rmSync(dir, { recursive: true });
});
test("exports are read from code, not from comments", () => {
  const f = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "parity-exp-")), "m.vibe");
  fs.writeFileSync(f, `// export function ghost() {}\nexport effect function run() {}\nexport error Halt { code: number }\nexport const K = "export function str"\nfunction hidden() {}\n`);
  assert.deepEqual([...exportedNames([f])], ["run", "Halt", "K"]);
});
test("a file no class matches is an error", () => assert.throws(() => classify("odd/x.zig", config.classes), /matches no class/));
test("every cited receipt maps to the command that makes it", () => {
  const claim = { id: "x", target: "bun", suites: [{ id: "u256", file: "ports/vibelang/u256_test.vibe" }], obligations: { positive: { evidence: ["suite-u256-bun#adds", "suite-u256-bun#subs"] }, e2e: { evidence: ["fixtures-evm-bun-state_tests-Osaka"] }, formal: { gap: "none" }, benchmark: { evidence: ["bench-evm-bun"] } }, modules: [{ tests: { adds: "diff-evm-bun", later: "" } }] };
  const { plan, unknown } = planRuns([claim], ["state_tests", "transaction_tests"]);
  assert.deepEqual([...plan], [["suite-u256-bun", ["suite", { id: "u256", file: "ports/vibelang/u256_test.vibe", target: "bun" }]], ["fixtures-evm-bun-state_tests-Osaka", ["fixtures", { candidate: "evm-bun", suite: "state_tests", fork: ["Osaka"] }]], ["bench-evm-bun", ["bench", { candidate: "evm-bun" }]], ["diff-evm-bun", ["diff", { candidate: "evm-bun" }]]]);
  assert.deepEqual(unknown, []);
  assert.deepEqual(planRuns([{ ...claim, suites: [] }], ["state_tests"]).unknown, ['x: no command produces receipt "suite-u256-bun"']);
});
