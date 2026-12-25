#!/usr/bin/env node
// VibeLang port parity harness. See README.md.
import fs from "node:fs";
import path from "node:path";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { checkOffered, summarize, takeInventory, takeSuites } from "./lib/inventory.mjs";
import { OBLIGATIONS, coverage, loadClaims, planRuns, RECEIPT } from "./lib/coverage.mjs";
import { buildKernelOracle, buildOracle, checkWorktree, loadOracle } from "./lib/oracle.mjs";
import { ask } from "./lib/protocol.mjs";
import { checkReference, compare, openCandidate, same } from "./lib/differential.mjs";
import { CHAIN, U256, chainCases, u256Cases } from "./lib/ops.mjs";
import { FORKS, SUITES, listJson, runFixtures, uncovered } from "./lib/fixtures.mjs";
import { DEFAULT_POLICY } from "./lib/gate.mjs";
import { machine, measure, nativeSide, withTwice } from "./lib/bench.mjs";
import { diversified, mixedBlock } from "./lib/blocks.mjs";
import { SESSION, sessionCases, sessionWorkload } from "./lib/sessions.mjs";
import { blockCases, callCases } from "./lib/programs.mjs";
import { runControls } from "./lib/controls.mjs";
import { buildUnits, everyCase, describeUnits, leastUnitCases, dictionary, loadUnits, outsideContract, stableAnswers, unitCases, loadUnitCases } from "./lib/units.mjs";
import { changedFiles, offeredSteps, runBaselineSuite, runPortSuite } from "./lib/suites.mjs";
import { judgeSurvivors, mutantsOf, plant, sampleMutants } from "./lib/mutants.mjs";
import { sourceClosure } from "./lib/artifact.mjs";
import { runProbes } from "./lib/probes.mjs";
import { ParityError, REPO, ROOT, canonical, fail, readJson, sha256, writeJson } from "./lib/util.mjs";

const OUT = process.env.PARITY_OUT ? path.resolve(process.env.PARITY_OUT) : path.join(ROOT, ".out");
const config = readJson(path.join(ROOT, "config.json"));
const toolchain = readJson(path.join(ROOT, "toolchain.json"));
const compiler = process.env.VIBELANG_BINARY;
const lockFile = path.join(ROOT, "inventory.lock.json");
const receipts = path.join(OUT, "receipts");
const oracleFile = path.join(OUT, "oracle"), kernelFile = path.join(OUT, "kernel-oracle");

const { values: opt, positionals } = parseArgs({ allowPositionals: true, options: {
  step: { type: "string", multiple: true }, minutes: { type: "string" }, jobs: { type: "string" }, shard: { type: "string" }, file: { type: "string" }, target: { type: "string" },
  write: { type: "boolean" }, "require-complete": { type: "boolean" }, candidate: { type: "string" }, count: { type: "string" }, seed: { type: "string" },
  dir: { type: "string" }, id: { type: "string" }, module: { type: "string", multiple: true }, fork: { type: "string", multiple: true }, suite: { type: "string" }, limit: { type: "string" }, rounds: { type: "string" }, workload: { type: "string" }, "max-ratio": { type: "string" }, pin: { type: "string" }, json: { type: "string" },
} });
const integer = (name, fallback) => { const v = opt[name]; if (v === undefined) return fallback; if (!/^\d+$/.test(v)) fail("USAGE", `--${name} needs a whole number`); return Number(v); };
const say = (line) => process.stdout.write(`${line}\n`);

let taken;
function inventory() {
  if (taken) return taken;
  const modules = takeInventory(config), suites = takeSuites(config);
  return (taken = { modules, suites, lock: summarize(config, modules, suites) });
}
/** The inventory, only if it is the one the lock file pins. */
function lockedInventory() {
  const inv = inventory();
  if (!fs.existsSync(lockFile) || canonical(readJson(lockFile)) !== canonical(inv.lock)) fail("LOCK", "the inventory differs from inventory.lock.json; run `parity.mjs inventory --write` and review the change");
  return inv;
}
function receipt(id, kind, body) {
  const r = { schema: RECEIPT, id, kind, baseline: config.baseline, ...body };
  writeJson(path.join(receipts, `${id}.json`), r);
  say(`${r.pass ? "PASS" : "FAIL"} ${id} -> ${path.relative(process.cwd(), path.join(receipts, `${id}.json`))}`);
  return r.pass;
}
/** A run that stops early must not leave an earlier PASS behind. */
const retract = (id) => fs.rmSync(path.join(receipts, `${id}.json`), { force: true });
const candidates = () => {
  const all = readJson(path.join(ROOT, "adapters/candidates.json"));
  const chosen = opt.candidate ? all.filter((c) => c.name === opt.candidate) : all;
  if (!chosen.length) fail("USAGE", `no candidate "${opt.candidate}"; known: ${all.map((c) => c.name).join(", ")}`);
  return chosen;
};
/** Sources by repository path, so a claim can match them. */
const describe = (record, name) => ({ name, target: record.target, kind: record.kind, sha256: record.sha256, compiler: record.compiler, sources: record.sources.map((s) => ({ path: path.relative(REPO, s.file), sha256: s.sha256, language: s.language, lines: s.lines })) });
const units = loadUnits(), named = loadUnitCases(units), unitDir = path.join(OUT, "units");
/** Where a unit is defined, as text for its dictionary. */
function unitWords(op) {
  const [from] = units[op].split("::");
  if (!from.endsWith(".zig")) return dictionary("");
  // The file and what it imports by path: a rule often names a constant of its neighbour.
  const { modules } = lockedInventory(), near = modules.find((m) => m.path === from).imports.filter((i) => i.endsWith(".zig")).map((i) => path.posix.join(path.posix.dirname(from), i));
  return dictionary([from, ...near].map((f) => fs.readFileSync(path.join(REPO, f), "utf8")).join("\n"));
}
function oracleFor(ops) {
  if (ops.some((o) => units[o])) {
    if (!ops.every((o) => units[o])) fail("USAGE", "a candidate implements either units or whole-EVM operations, not both");
    return buildUnits({ ops, units, config, modules: lockedInventory().modules, zig: process.env.ZIG, dir: unitDir });
  }
  const kernel = ops.some((o) => CHAIN[o]);
  const file = kernel ? kernelFile : oracleFile;
  return { file, receipt: loadOracle(config, file, kernel ? config.kernel.driver : config.oracle.driver) };
}
/** Requests per operation. One function answers in well under a microsecond, a session in milliseconds, and a native corpus has to be compiled. */
/** A unit's baseline answers twice, because its functions may read what they never wrote. */
const baselineAnswers = (oracle, requests) => {
  const run = () => ask([oracle.file], requests, { name: "oracle" });
  return units[requests[0]?.op] ? stableAnswers(run(), run()) : run();
};
const defaultCount = (c) => (units[c.ops[0]] ? (c.transport === "corpus" ? 2000 : 20000) : 200);
const GENERATORS = { "evm.call": callCases, "block.run": blockCases, [SESSION]: sessionCases };
function corpus(ops, count, seed, oracle) {
  if (ops.every((o) => units[o])) { const types = describeUnits(oracle.file); return ops.flatMap((o) => unitCases(o, types[o], { count, seed, words: unitWords(o), extra: named[o], edges: (r) => ask([oracle.file, "edges"], r, { name: "oracle" }) })); }
  const options = { count, seed }, known = (o) => U256[o] || CHAIN[o] || GENERATORS[o];
  if (!ops.every(known)) fail("USAGE", `no case generator for ${ops.filter((o) => !known(o)).join(", ")}`);
  return [...u256Cases(ops.filter((o) => U256[o]), options), ...chainCases(ops.filter((o) => CHAIN[o]), options), ...ops.filter((o) => GENERATORS[o]).flatMap((o) => GENERATORS[o](options))];
}

let blocks;
/** Workloads with their request words filled in and their digest checked. */
function workloads() {
  const all = readJson(path.join(ROOT, "adapters/workloads.json"));
  const chosen = opt.workload ? all.filter((w) => w.name === opt.workload) : all;
  if (!chosen.length) fail("USAGE", `no workload "${opt.workload}"`);
  return chosen.map((w) => {
    if (!w.block && !w.session) return w;
    const { args, idle } = w.session ? sessionWorkload(w.session) : mixedBlock({ corpus: blocks ??= diversified(config.baseline), ...w.block });
    const digest = sha256(args.join(" "));
    if (w.argsSha256 !== digest) fail("WORKLOAD", `${w.name} hashes to ${digest}, workloads.json pins ${w.argsSha256 ?? "nothing"}`);
    return { ...w, args, idle };
  });
}

const commands = {
  inventory() {
    const inv = opt.write ? inventory() : lockedInventory();
    if (opt.write) writeJson(lockFile, inv.lock);
    writeJson(path.join(OUT, "inventory.json"), { ...inv.lock, modules: inv.modules, suites: inv.suites });
    for (const [n, c] of Object.entries(inv.lock.classes)) say(`${n.padEnd(11)} ${c.scope.padEnd(8)} ${String(c.files).padStart(5)} files ${String(c.lines).padStart(7)} lines ${String(c.tests).padStart(6)} tests ${String(c.api).padStart(6)} public declarations ${String(c.formal).padStart(4)} functions with formal models`);
    say(`${inv.lock.files} Zig files, ${inv.suites.length} build steps at ${config.baseline.slice(0, 12)}`);
    return true;
  },
  coverage() {
    const inv = lockedInventory();
    const c = coverage({ config, modules: inv.modules, claims: loadClaims(), receipts });
    writeJson(path.join(OUT, "coverage.json"), c);
    for (const r of c.rows.filter((x) => x.claim)) { say(`${r.status} ${r.path} (${r.claim}, ${r.target}, api ${r.api.join("/")})`); if (r.notCalledByName.length) say(`    note: no cited run calls ${r.notCalledByName.join(", ")} by name`); for (const p of r.problems) say(`    ${p}`); }
    const t = c.totals;
    say(`verified ${t.verified} of ${t.port} modules to port; partial ${t.partial}, unported ${t.unported}, excluded ${t.excluded}`);
    return opt["require-complete"] ? c.complete : true;
  },
  async verify() {
    // Deletes and reproduces every receipt the claims cite, then computes the map from those alone.
    const base = { ...opt }, claims = loadClaims(), { plan, unknown } = planRuns(claims, Object.keys(SUITES));
    for (const id of plan.keys()) retract(id);
    const failed = [...unknown];
    for (const [id, [name, args]] of plan) {
      for (const k of Object.keys(opt)) delete opt[k];
      Object.assign(opt, base, args, name === "suite" ? { file: path.join(REPO, args.file) } : {}, name === "fixtures" ? { dir: path.join(base.dir ?? fail("USAGE", "the claims cite fixtures: --dir needs the extracted EEST fixtures directory"), args.suite) } : {});
      let ok = false;
      try { ok = await commands[name](); } catch (e) { if (!(e instanceof ParityError)) throw e; say(`${id}: ${e.message}`); }
      if (!ok) failed.push(`${id} did not pass`);
    }
    for (const k of Object.keys(opt)) delete opt[k];
    Object.assign(opt, base);
    const complete = commands.coverage();
    for (const f of failed) say(`FAIL ${f}`);
    say(`${plan.size} receipts reproduced for ${claims.length} claims, ${failed.length} problems`);
    return complete && failed.length === 0;
  },
  claim() {
    if (!opt.id || !opt.module) fail("USAGE", "claim needs --id and at least one --module");
    const { modules } = lockedInventory();
    const chosen = opt.module.map((p) => modules.find((m) => m.path === p) ?? fail("USAGE", `${p} is not in the baseline`));
    // Every declaration and test is listed with an empty target, so nothing is mapped by default.
    const skeleton = { schema: "vibelang-parity-claim-v1", id: opt.id, owner: "", target: "bun", implementation: [], suites: [], modules: chosen.map((m) => ({ path: m.path, blob: m.blob, api: Object.fromEntries(m.api.map((a) => [a, ""])), tests: Object.fromEntries(m.tests.map((t) => [t, ""])) })), obligations: Object.fromEntries(Object.keys(OBLIGATIONS).map((k) => [k, { gap: "not started" }])) };
    say(JSON.stringify(skeleton, null, 2));
    return true;
  },
  oracle() {
    const { modules } = lockedInventory();
    if (config.kernel) say(`kernel oracle ${buildKernelOracle({ config, modules, zig: process.env.ZIG, out: kernelFile }).sha256.slice(0, 16)}`);
    const r = buildOracle({ config, modules, zig: process.env.ZIG, out: oracleFile });
    say(`oracle ${r.sha256.slice(0, 16)} from ${r.baseline.slice(0, 12)}, zig ${r.zig}, ${r.optimize}`);
    return true;
  },
  diff() {
    const seed = integer("seed", 1);
    let pass = true;
    for (const c of candidates()) {
      retract(`diff-${c.name}`);
      const oracle = oracleFor(c.ops), count = integer("count", defaultCount(c));
      const requests = corpus(c.ops, count, seed, oracle);
      const baseline = baselineAnswers(oracle, requests);
      const referenced = checkReference(requests, baseline);
      const dir = path.join(OUT, "build", c.name);
      fs.rmSync(dir, { recursive: true, force: true });
      const cand = openCandidate(c, { dir, compiler, toolchain });
      const result = compare({ requests, baseline, candidate: cand.answer(requests), ops: c.ops, minimum: units[c.ops[0]] ? leastUnitCases : Math.max(1, count), outside: outsideContract });
      if (units[c.ops[0]]) { const types = describeUnits(oracle.file); for (const o of c.ops) Object.assign(result.perOp[o], { unit: units[o], everyInput: everyCase(types[o]) !== null }); }
      say(`${c.name} (${cand.record.kind}): ${result.cases - result.failed} of ${result.cases} equal; ${requests.length - result.cases} outside the baseline's contract; ${referenced} also checked against the reference model`);
      for (const m of result.mismatches.slice(0, 5)) say(`    ${m.request.slice(0, 220)}\n      baseline  ${m.baseline.slice(0, 160)}\n      candidate ${m.candidate.slice(0, 160)}`);
      pass = receipt(`diff-${c.name}`, "differential", { ...result, seed, count, referenced, oracle: oracle.receipt, candidate: describe(cand.record, c.name) }) && pass;
    }
    return pass;
  },
  mutants() {
    // Would the differential corpus notice a wrong port? --file names the .vibe source to change.
    if (!opt.candidate || !opt.file) fail("USAGE", "mutants needs --candidate and --file <implementation.vibe>");
    const [c] = candidates(), file = path.resolve(opt.file), jobs = integer("jobs", 3), shard = opt.shard === undefined ? null : integer("shard"), count = integer("count", defaultCount(c)), seed = integer("seed", 1), limit = integer("limit", 40);
    const id = `mutants-${c.name}`, dir = path.join(OUT, "mutants", c.name, `shard${shard ?? ""}`), entry = path.join(ROOT, c.entry);
    if (shard === null) retract(id);
    const sources = sourceClosure(entry, c.host.map((h) => path.join(ROOT, h))).map((s) => s.file);
    const suite = opt.suite && path.resolve(opt.suite);
    if (suite) {
      const more = sourceClosure(suite).map((s) => s.file);
      if (!more.includes(file)) fail("USAGE", "the supplemental test suite must use the mutated file");
      for (const f of more) if (!sources.includes(f)) sources.push(f);
    }
    if (!sources.includes(file)) fail("USAGE", `${c.name} does not use ${opt.file}`);
    const oracle = oracleFor(c.ops), all = mutantsOf(fs.readFileSync(file, "utf8")), chosen = sampleMutants(all, limit, seed);
    if (shard === null) {
      // Building a mutant is most of the work, so processes share it out.
      const parts = Array.from({ length: jobs }, (_, i) => new Promise((done) => {
        const p = spawn(process.execPath, [fileURLToPath(import.meta.url), "mutants", "--candidate", c.name, "--file", file, "--count", String(count), "--seed", String(seed), "--limit", String(limit), "--jobs", String(jobs), "--shard", String(i), ...(suite ? ["--suite", suite] : [])], { stdio: ["ignore", "pipe", "inherit"] });
        let text = "";
        p.stdout.on("data", (d) => { text += d; });
        p.on("close", (code) => done(code === 0 ? JSON.parse(text) : null));
      }));
      return Promise.all(parts).then((rs) => {
        if (rs.includes(null)) fail("MUTANTS", "a part of the run failed");
        const sum = (k) => rs.reduce((n, r) => n + r[k], 0), survivors = rs.flatMap((r) => r.survivors), beside = `${file}.equivalent.json`;
        const known = fs.existsSync(beside) ? readJson(beside) : {}, { open, stale } = judgeSurvivors(survivors, chosen, known);
        for (const m of open) say(`    survives ${path.basename(file)}:${m.line}: ${m.key}`);
        for (const k of stale) say(`    no longer survives, remove it from ${path.basename(beside)}: ${k}`);
        say(`${c.name}: ${sum("killed")} of ${chosen.length - sum("invalid")} mutants noticed, ${survivors.length - open.length} recorded as equivalent, ${open.length} open, ${sum("invalid")} do not compile, ${all.length - chosen.length} not tried`);
        return receipt(id, "mutants", { pass: open.length === 0 && stale.length === 0 && sum("killed") > 0, suite: suite ? {file: path.relative(REPO, suite), sha256: sha256(fs.readFileSync(suite))} : null, killed: sum("killed"), invalid: sum("invalid"), equivalent: survivors.filter((m) => known[m.key]).map((m) => ({ change: m.key, why: known[m.key] })), open, untried: all.length - chosen.length, count, seed, oracle: oracle.receipt, file: path.relative(REPO, file), fileSha256: sha256(fs.readFileSync(file)) });
      });
    }
    const requests = corpus(c.ops, count, seed, oracle), baseline = baselineAnswers(oracle, requests), survivors = [];
    let killed = 0, invalid = 0;
    const verdict = (source) => {
      plant({ sources, base: REPO, dir: path.join(dir, "src"), file, source });
      const at = (f) => path.relative(ROOT, path.join(dir, "src", path.relative(REPO, f)));
      const planted = { ...c, entry: at(entry), host: c.host.map((h) => at(path.join(ROOT, h))) };
      try {
        const cand = openCandidate(planted, { dir: path.join(dir, "build"), compiler, toolchain });
        for (let i = 0; i < requests.length; i += 10000) {
          const part = requests.slice(i, i + 10000), want = baseline.slice(i, i + 10000), got = cand.answer(part);
          if (part.some((q, k) => !outsideContract(want[k]) && !same(q.op, want[k], got[k]))) return "killed";
        }
        // Some boundaries (e.g. saturating a block total) require inputs too
        // large for the wire format. Run the port tests on differential survivors.
        if (suite) {
          const r = runPortSuite({ entry: path.resolve(ROOT, at(suite)), target: c.target, out: path.join(dir, "suite"), compiler, toolchain });
          if (!r.pass) return "killed";
        }
        return "same";
      }
      catch (e) { if (!(e instanceof ParityError)) throw e; if (e.code === "AOT") return "invalid"; if (e.code === "ADAPTER" || e.code === "PROTOCOL") return "killed"; throw e; }
    };
    if (verdict(fs.readFileSync(file, "utf8")) !== "same") fail("DIFF", `${c.name} is not equal to the baseline yet; run diff first`);
    for (const m of chosen.filter((_, i) => i % jobs === shard)) {
      const v = verdict(m.source);
      if (v === "killed") killed++; else if (v === "invalid") invalid++; else survivors.push({ line: m.line, key: m.key });
    }
    say(JSON.stringify({ killed, invalid, survivors }));
    return true;
  },
  fixtures() {
    const suite = opt.suite ?? config.fixtures;
    if (!SUITES[suite]) fail("USAGE", `--suite must be one of ${Object.keys(SUITES).join(", ")}`);
    if (!opt.dir) fail("USAGE", `--dir needs the extracted EEST fixtures/${suite} directory`);
    const forks = opt.fork ?? Object.keys(FORKS), limit = integer("limit", Infinity);
    for (const f of forks) if (!FORKS[f]) fail("USAGE", `fork ${f} is not one of ${Object.keys(FORKS).join(", ")}`);
    const files = listJson(opt.dir);
    if (!files.length) fail("EMPTY", `no JSON under ${opt.dir}`);
    const { op } = SUITES[suite];
    const c = opt.candidate ? candidates()[0] : null;
    if (c && (!c.ops.includes(op) || c.transport !== "stream")) fail("USAGE", `${c.name} cannot answer ${op} from a stream`);
    const who = c?.name ?? "baseline", id = (fork) => `fixtures-${who}-${suite}-${fork}`;
    forks.forEach((f) => retract(id(f)));
    const oracle = oracleFor([op]);
    let cand;
    if (c) {
      const dir = path.join(OUT, "fixtures", `${c.name}-${suite}-${forks.join("-")}`);
      fs.rmSync(dir, { recursive: true, force: true });
      cand = openCandidate(c, { dir, compiler, toolchain });
    }
    const outside = uncovered(opt.dir, files);
    say(`networks this release has and the baseline C ABI cannot select (files): ${JSON.stringify(outside)}`);
    let pass = true;
    for (const fork of forks) {
      const t = runFixtures({ suite, files, fork, limit, dir: opt.dir, answer: (r) => ask([oracle.file], r, { name: "oracle", timeout: 600000 }), candidate: cand && ((r) => cand.answer(r)), deviations: config.deviations });
      const known = t.deviations.reduce((n, d) => n + d.seen, 0), exact = t.deviations.every((d) => d.seen === d.count || c);
      say(`${suite} ${fork}: ${who} passes ${t.passed} of ${t.cases}, ${t.skipped} skipped ${JSON.stringify(t.reasons)}`);
      for (const [why, n] of Object.entries(t.skips)) say(`    skipped ${n}: ${why}`);
      for (const [why, n] of Object.entries(t.outside)) say(`    outside the interface ${n}: ${why}`);
      for (const d of c ? [] : t.deviations) say(`    ${d.seen === d.count ? "known" : `EXPECTED ${d.count}`} deviation of the baseline ${d.seen}: ${d.test}: ${d.why}`);
      for (const f of t.failures.slice(0, 8)) say(`    ${f.reason}: ${f.id}`);
      if (!t.cases) fail("EMPTY", `no ${fork} case ran`);
      pass = receipt(id(fork), c ? "fixtures" : "oracle-fixtures", { pass: t.passed + known === t.cases && exact && t.skipped === 0 && limit === Infinity, suite, fork, uncovered: outside, partial: limit !== Infinity, release: toolchain.eest.tag, releaseSha256: toolchain.eest.sha256, ...t, oracle: oracle.receipt, ...(c ? { candidate: describe(cand.record, c.name) } : {}) }) && pass;
    }
    return pass;
  },
  bench() {
    const chosen = workloads();
    const policy = { ...DEFAULT_POLICY, ...(opt["max-ratio"] ? { maxRatio: Number(opt["max-ratio"]) } : {}) };
    if (!(policy.maxRatio > 0 && policy.maxRatio <= 1)) fail("USAGE", "--max-ratio must be in (0, 1]: a port may not be allowed to be slower");
    const rounds = integer("rounds", policy.minPairs);
    const prefix = opt.pin === undefined ? [] : ["taskset", "-c", String(integer("pin"))];
    let pass = true;
    for (const c of candidates()) {
      const mine = chosen.filter((w) => c.ops.includes(w.op));
      if (!mine.length) { if (opt.candidate) fail("USAGE", `${c.name} implements none of the chosen workloads`); continue; }
      retract(`bench-${c.name}`);
      const oracle = oracleFor(mine.map((w) => w.op));
      const dir = path.join(OUT, "bench", c.name);
      fs.rmSync(dir, { recursive: true, force: true });
      const host = machine(), results = [];
      let described;
      for (const w of mine) {
        const requests = [{ op: w.op, args: w.args, origin: "random" }];
        const [expected] = baselineAnswers(oracle, requests);
        checkReference(requests, [expected]);
        const cand = openCandidate(c, { dir: path.join(dir, w.name), compiler, toolchain });
        const [got] = cand.answer(requests);
        if (!same(w.op, got, expected)) fail("BENCH", `${c.name} is not equal on ${w.name}; it will not be timed`);
        described = describe(cand.record, c.name);
        const side = c.transport === "stream" ? [cand.record.artifact] : nativeSide(c, { dir: path.join(dir, w.name, "timed"), compiler, toolchain });
        const r = measure({ workload: withTwice(w, oracle.file), expected, baseline: [oracle.file], candidate: side, rounds, policy, prefix });
        results.push(r);
        for (const phase of ["warm", "cold"]) {
          const p = r[phase];
          say(`${r.workload.padEnd(16)} ${phase} ${p.verdict.padEnd(12)} ${p.baseline ? `zig ${fmt(p.baseline)}  ${c.name} ${fmt(p.candidate)}` : ""}${p.ratio ? `  ratio ${p.ratio.ratio.toFixed(2)} [${p.ratio.low.toFixed(2)}, ${p.ratio.high.toFixed(2)}]  A/A ${p.control.ratio.toFixed(3)}` : ""}`);
          for (const why of p.reasons) say(`    ${why}`);
        }
      }
      pass = receipt(`bench-${c.name}`, "bench", { pass: results.every((r) => r.verdict === "PASS"), policy, rounds, pinned: opt.pin ?? null, host, oracle: oracle.receipt, candidate: described, results }) && pass;
    }
    return pass;
  },
  baseline() {
    // The numbers a port has to beat, from the baseline timed against itself. A result here means
    // the host is quiet and the clock is honest, not that anything was compared.
    const rounds = integer("rounds", DEFAULT_POLICY.minPairs), host = machine(), results = [];
    const prefix = opt.pin === undefined ? [] : ["taskset", "-c", String(integer("pin"))];
    for (const w of workloads()) {
      retract(`baseline-${w.name}`);
      const { file, receipt: oracle } = oracleFor([w.op]);
      const [expected] = ask([file], [{ op: w.op, args: w.args }], { name: "oracle", timeout: 300000 });
      const r = measure({ workload: withTwice(w, file), expected, baseline: [file], candidate: [file], rounds, policy: DEFAULT_POLICY, prefix });
      const honest = !r.warm.reasons.some((x) => /timer|work/.test(x)), steady = r.warm.verdict === "INCONCLUSIVE" && r.warm.reasons.length === 1 && r.warm.reasons[0].startsWith("the interval");
      say(`${w.name.padEnd(20)} warm ${fmt(r.warm.baseline)}  cold ${fmt(r.cold.baseline)}  A/A ${r.warm.control ? `${r.warm.control.ratio.toFixed(3)} [${r.warm.control.low.toFixed(3)}, ${r.warm.control.high.toFixed(3)}]` : "-"}  clock ${r.timers.baseline.ratio?.toFixed(2)}${steady ? "" : `  UNSTEADY: ${r.warm.reasons.join("; ")}`}`);
      results.push(receipt(`baseline-${w.name}`, "baseline", { pass: honest && steady, rounds, host, pinned: opt.pin ?? null, oracle, result: r }));
    }
    return results.every(Boolean);
  },
  units() {
    // Which functions of a module the unit oracle can call, as entries for adapters/units.json.
    const { modules } = lockedInventory();
    for (const p of opt.module ?? fail("USAGE", "units needs at least one --module")) {
      const m = modules.find((x) => x.path === p) ?? fail("USAGE", `${p} is not in the baseline`);
      const group = path.basename(p, ".zig").toLowerCase().replace(/\W/g, "_").replace(/^(?=\d)/, "m"), names = m.api.filter((a) => /^(fn|const) [\w.]+$/.test(a)).map((a) => a.replace(/^\w+ /, ""));
      if (!names.length) { say(`${p}: nothing to call`); continue; }
      const list = Object.fromEntries(names.map((n) => [`${group}.${n.toLowerCase().replaceAll(".", "_")}`, `${p}::${n}`]));
      const types = (ops) => describeUnits(buildUnits({ ops, units: list, config, modules, zig: process.env.ZIG, dir: unitDir, typesOnly: true }).file);
      // One function that does not compile as a call would hide the rest of its module.
      const attempt = (ops) => {
        try { return types(ops); } catch (e) {
          if (e.code !== "ORACLE") throw e;
          return ops.length === 1 ? { [ops[0]]: `does not build: ${/error: (.*)/.exec(e.message)?.[1] ?? "unknown"}` } : Object.assign({}, ...ops.map((o) => attempt([o])));
        }
      };
      for (const [op, t] of Object.entries(attempt(Object.keys(list)))) say(typeof t === "string" ? `// ${list[op]}: ${t}` : `  ${JSON.stringify(op)}: ${JSON.stringify(list[op])},`);
    }
    return true;
  },
  suites() {
    // Runs the baseline's own build steps and compares with suites.json, the record of what each does
    // at the pinned commit. Some are broken there, and a port cannot be asked to pass those.
    const file = path.join(ROOT, "suites.json"), record = fs.existsSync(file) ? readJson(file) : {};
    const zig = process.env.ZIG ?? fail("TOOLCHAIN", "set ZIG to the pinned Zig compiler"), inv = lockedInventory();
    const { roles, problems } = checkOffered(inv.suites, offeredSteps(zig), config);
    if (problems.length) fail("SUITES", problems.join("\n"));
    for (const k of Object.keys(record)) if (!roles[k]) fail("STALE", `suites.json lists "${k}", which is no build step`);
    if (!opt.step) {
      const seen = {};
      for (const [k, role] of Object.entries(roles)) { const r = record[k], what = r ? r.outcome : "not run"; seen[role] ??= {}; seen[role][what] = (seen[role][what] ?? 0) + 1; if (role !== "bench" && (r || !/^test-opcodes-/.test(k))) say(`${k.padEnd(32)} ${role.padEnd(12)} ${what}${r?.tests ? ` ${r.tests.passed}/${r.tests.total}, ${r.tests.skipped} skipped` : ""}${r?.cached ? `, ${r.cached} cached` : ""}${r?.why ? `: ${r.why}` : ""}`); }
      for (const [role, n] of Object.entries(seen)) say(`${role}: ${Object.entries(n).map(([k, v]) => `${v} ${k}`).join(", ")}`);
      return true;
    }
    checkWorktree(inv.modules);
    let pass = true;
    for (const step of opt.step) {
      if (!roles[step]) fail("USAGE", `"${step}" is no build step of the baseline`);
      const before = new Set(changedFiles(config.baseline));
      const { log, seconds, ...r } = runBaselineSuite(step, { zig, minutes: integer("minutes", 30), jobs: integer("jobs", 1), args: config.suiteArgs?.[step] });
      fs.mkdirSync(path.join(OUT, "suites"), { recursive: true });
      fs.writeFileSync(path.join(OUT, "suites", `${step}.log`), log);
      const rewritten = changedFiles(config.baseline).filter((f) => !before.has(f));
      if (rewritten.length) { r.rewrites = rewritten.length; say(`${step} rewrote ${rewritten.length} tracked files, such as ${rewritten[0]}; restore them before you commit`); }
      const { step: _, ...now } = r, known = record[step], agrees = known && (now.cached ? known.outcome === now.outcome : canonical(known) === canonical(now));
      say(`${agrees ? "as recorded" : known ? "CHANGED" : "new"} ${step}: ${JSON.stringify(now)} in ${seconds} s`);
      if (opt.write && !agrees && now.outcome !== "unfinished") { const all = { ...(fs.existsSync(file) ? readJson(file) : {}), [step]: now }; writeJson(file, Object.fromEntries(Object.keys(all).sort().map((k) => [k, all[k]]))); }
      pass = agrees && pass;
    }
    return pass || Boolean(opt.write);
  },
  suite() {
    // A port's own tests, compiled ahead of time from .vibe like the port itself.
    if (!opt.id || !opt.file) fail("USAGE", "suite needs --id and --file <tests.vibe>, and takes --target bun|native");
    const target = opt.target ?? "bun", id = `suite-${opt.id}-${target}`;
    if (!/^[\w.-]+$/.test(opt.id)) fail("USAGE", "--id may hold letters, digits, dot, dash and underscore");
    retract(id);
    const dir = path.join(OUT, "suite", id);
    fs.rmSync(dir, { recursive: true, force: true });
    const r = runPortSuite({ entry: path.resolve(opt.file), target, out: path.join(dir, "program"), compiler, toolchain });
    say(`${opt.id} (${r.record.kind}): ${r.tests.length - r.failed.length} of ${r.tests.length} tests pass`);
    for (const t of r.failed) say(`    not ok ${t}`);
    return receipt(id, "suite", { pass: r.pass, tests: r.tests, failed: r.failed, candidate: describe(r.record, opt.id) });
  },
  controls() {
    const { modules } = lockedInventory();
    const r = runControls({ out: path.join(OUT, "controls"), config, modules, toolchain, compiler, zig: process.env.ZIG, oracleFile, kernelFile, workloads: workloads(), rounds: integer("rounds", DEFAULT_POLICY.minPairs) });
    for (const c of r.controls) say(`${c.pass ? "ok  " : "FAIL"} ${c.name}: ${c.detail}`);
    return receipt("controls", "controls", r);
  },
  probes() {
    const r = runProbes({ dir: path.join(OUT, "probes"), compiler, toolchain });
    for (const p of r.rows) say(`${p.pass ? "ok  " : "DIFF"} ${p.name.padEnd(22)} bun ${p.bun.padEnd(14)} native ${p.native.padEnd(14)} ${p.pass ? "" : `expected bun ${p.expected.bun}, native ${p.expected.native}`}`);
    return receipt("probes", "probes", r);
  },
};
const fmt = (s) => `${s.median >= 1e6 ? `${(s.median / 1e6).toFixed(2)} ms` : `${(s.median / 1e3).toFixed(2)} us`} (MAD ${(s.relativeMad * 100).toFixed(1)}%)`;

const command = positionals[0];
if (!commands[command] || positionals.length !== 1) {
  process.stderr.write(`usage: parity.mjs ${Object.keys(commands).join("|")} [options]\n`);
  process.exit(2);
}
try { process.exitCode = (await commands[command]()) ? 0 : 1; }
catch (e) {
  if (!(e instanceof ParityError)) throw e;
  process.stderr.write(`${e.message}\n`);
  process.exitCode = e.code === "USAGE" ? 2 : 1;
}
