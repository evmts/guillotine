import assert from "node:assert/strict";
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { runInNewContext } from "node:vm";
import { gzipSync } from "node:zlib";
import { importReceipts, pairedRounds } from "./evm2-import-receipts.mjs";
import { pack, publish, validateComparison } from "./evm2-publish.mjs";
import {
  assertDistinctBinaries, currentHost, evidenceDir, evm2CargoProfile, evm2Profile, evm2Rustflags, evm2Variants,
  fileSha256, microPairError, normalizeBlockPair, pairBinaries, pairRequired, readEvidence, verifyCargoDispatch,
  verifyReleaseProfile,
} from "./evm2.mjs";

const ok = { status: "ok", success: true, gas_used: 21000, output_hex: "0x", median_ns: 100 };
const [stable, nightly] = evm2Variants;

test("micro comparison requires both variants and exact status, gas and output", () => {
  assert.match(microPairError({ evm2: ok }), /nightly.*missing/);
  for (const patch of [{ success: false }, { gas_used: 21001 }, { output_hex: null }, { output_hex: "0x01" }]) {
    assert.ok(microPairError({ evm2: ok, "evm2-nightly": { ...ok, ...patch } }));
  }
  assert.equal(microPairError({ "evm2-nightly": { ...ok, median_ns: 50 }, evm2: ok }), null);
});

test("block variants associate timings with the compiler identity after reordering", () => {
  const s = { engine: stable.id, cold: 90, warm: 100, verified: 20, total: 20, gas: 400000 };
  const n = { engine: nightly.id, cold: 45, warm: 50, verified: 20, total: 20, gas: 400000 };
  assert.deepEqual(normalizeBlockPair([n, s]), [s, n]);
  assert.match(normalizeBlockPair([s])[1].reason, /missing/);
  assert.throws(() => normalizeBlockPair([s, s]), /duplicate/);
  assert.throws(() => normalizeBlockPair([s, { ...n, verified: 19 }]), /parity/);
});

test("duplicate paths, hard links and copies cannot supply both variants", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "evm2-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = join(dir, "binary");
  const copy = join(dir, "copy");
  writeFileSync(bin, "same content");
  writeFileSync(copy, "same content");
  assert.throws(() => assertDistinctBinaries([{ bin }, { bin }]), /same binary/);
  assert.throws(() => assertDistinctBinaries([{ bin }, { bin: copy }]), /same binary/);
  writeFileSync(copy, "different content");
  assert.doesNotThrow(() => assertDistinctBinaries([{ bin }, { bin: copy }]));
});

test("Cargo must show the exact evm2 revision and the expected active dispatch cfg", () => {
  const package_id = "git+https://github.com/alloy-rs/evm2?rev=e80df9c46a82#0.1.0";
  const source = `git+https://github.com/alloy-rs/evm2?rev=e80df9c46a82#${stable.rev}`;
  const metadata = { packages: [{ id: package_id, name: "evm2", source }] };
  const receipt = { reason: "build-script-executed", package_id, cfgs: ["dispatch_packed"] };
  assert.deepEqual(verifyCargoDispatch(metadata, [receipt], stable), ["dispatch_packed"]);
  assert.throws(() => verifyCargoDispatch(metadata, [receipt], nightly), /tco/);
  assert.throws(() => verifyCargoDispatch(metadata, [{ ...receipt, cfgs: ["dispatch_packed", "tco"] }], stable), /cfg/);
  assert.throws(() => verifyCargoDispatch({ packages: [] }, [receipt], stable), /revision/);
});

test("Cargo's resolved release profile must be opt-level 3 without debug assertions or overflow checks", () => {
  const package_id = "git+https://github.com/alloy-rs/evm2?rev=e80df9c46a82#0.1.0";
  const metadata = { packages: [{ id: package_id, name: "evm2" }] };
  const release = { opt_level: "3", debuginfo: 0, debug_assertions: false, overflow_checks: false, test: false };
  const messages = () => [
    // Build scripts use the build-override profile and must not be judged as the interpreter.
    { reason: "compiler-artifact", package_id, target: { kind: ["custom-build"], name: "build-script-build" },
      profile: { opt_level: "0", debug_assertions: true, overflow_checks: true } },
    { reason: "compiler-artifact", package_id, target: { kind: ["lib"], name: "evm2" }, profile: { ...release } },
    { reason: "compiler-artifact", package_id: "runner", target: { kind: ["bin"], name: "compare-evm2" },
      profile: { ...release }, executable: "compare-evm2" },
  ];
  assert.deepEqual(verifyReleaseProfile(metadata, messages(), "compare-evm2", stable), evm2CargoProfile);
  for (const index of [1, 2]) {
    for (const patch of [{ opt_level: "2" }, { debug_assertions: true }, { overflow_checks: true }]) {
      const rows = messages();
      Object.assign(rows[index].profile, patch);
      assert.throws(() => verifyReleaseProfile(metadata, rows, "compare-evm2", stable), /opt-level 3/);
    }
  }
  assert.throws(() => verifyReleaseProfile(metadata, messages().slice(0, 2), "compare-evm2", stable), /no compiler artifact/);
});

test("only an explicit engine list naming both variants requires the evm2 pair", () => {
  assert.equal(pairRequired(undefined), false);
  assert.equal(pairRequired(["evm2", "revm"]), false);
  assert.equal(pairRequired(["evm2-nightly", "revm", "evm2"]), true);
});

function testRustc(spec) {
  const nightly = spec.variant === "nightly";
  return [
    `release: ${nightly ? "1.102.0-nightly" : "1.100.1"}`,
    `commit-hash: ${nightly ? "c82ce15637153c025d29abbaff6035a177361788" : "20ddd01716a87c0fcf06ae4752d85a4abc15bcdf"}`,
    `commit-date: ${nightly ? "2026-11-27" : "2026-11-25"}`,
  ].join("\n");
}

test("micro entry point renders adjacent columns and preserves the stable baseline", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "evm2-run-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bins = pairBinaries("compare", dir);
  const createRunner = (spec, median_ns) => {
    const result = { ...ok, engine: "evm2", workload: "fibonacci", hardfork: "OSAKA", jit_compiled: false, median_ns, mgas_per_sec: 1 };
    writeFileSync(spec.bin, `#!${process.execPath}
const mode = process.argv[process.argv.indexOf("--mode") + 1];
console.log(JSON.stringify({ ...${JSON.stringify(result)}, mode }));
`);
    chmodSync(spec.bin, 0o755);
    writeFileSync(`${spec.bin}.json`, JSON.stringify({
      suite: "compare", variant: spec.variant, toolchain: spec.toolchain, rustc: testRustc(spec), evm2_rev: spec.rev,
      rustflags: evm2Rustflags, profile: evm2Profile, cargo_profile: evm2CargoProfile, dispatch_selection: spec.selection,
      cargo_cfgs: [spec.cfg], binary_sha256: fileSha256(spec.bin), cargo_lock_sha256: fileSha256(join(import.meta.dirname, "compare/runners/rust-evm2/Cargo.lock")),
      host: currentHost(), built_at: "2026-11-30T01:00:00Z",
    }));
  };
  const run = (engines = "evm2-nightly,evm2", modes = "warm,cold") => spawnSync(process.execPath, [
    "bench/compare/run.mjs", "--engines", engines, "--modes", modes, "--filter", "fibonacci",
    "--evm2-bin-dir", dir, "--output-dir", dir,
  ], { encoding: "utf8" });

  createRunner(bins[0], 100);
  const missing = run();
  assert.equal(missing.status, 1, missing.stderr);
  const json = () => JSON.parse(readFileSync(join(dir, "latest.json"), "utf8"));
  assert.equal(json().results.warm.fibonacci["evm2-nightly"].status, "unavailable");
  assert.equal(json().results.warm.fibonacci.evm2.verified, true);

  createRunner(bins[1], 50);
  const measured = run();
  assert.equal(measured.status, 0, measured.stderr);
  const data = json();
  assert.deepEqual(data.interpreter_columns, ["evm2", "evm2-nightly"]);
  assert.equal(data.summaries.warm_vs_evm2.overall["evm2-nightly"].geomean_speedup, 2);
  assert.equal(data.summaries.warm_vs_evm2_nightly.overall.evm2.geomean_speedup, 0.5);
  assert.equal(data.results.cold.fibonacci["evm2-nightly"].engine, "evm2-nightly");
  const md = readFileSync(join(dir, "RESULTS.md"), "utf8");
  assert.match(md, /evm2 stable \| evm2 nightly/);
  const html = readFileSync(join(dir, "report.html"), "utf8");
  const els = new Map();
  const document = {
    getElementById(id) {
      if (!els.has(id)) els.set(id, { style: {} });
      return els.get(id);
    },
    querySelectorAll: () => [],
  };
  runInNewContext(html.split("<script>")[1].split("</script>")[0], { document });
  assert.match(els.get("table-wrap").innerHTML, /<th>evm2 stable<\/th><th>evm2 nightly<\/th>/);
  assert.equal(run("evm2,evm2-nightly", "jit").status, 1);
  writeFileSync(bins[1].bin, readFileSync(bins[0].bin));
  assert.equal(run("evm2").status, 0, "an unselected stale nightly binary cannot prevent the stable baseline");
  assert.equal(run().status, 1, "a pair cannot run the same binary twice");
});

test("receipt aggregation pairs named rounds, rejects partial receipts and excludes affinity failures symmetrically", () => {
  const rows = [
    { build: "nightly-tco", rep: 1, rc: 0, affinity_ok: true, affinity: ["5"] },
    { build: "stable-packed", rep: 0, rc: 0, affinity_ok: true, affinity: ["5"] },
    { build: "nightly-tco", rep: 0, rc: 0, affinity_ok: true, affinity: ["5"] },
    { build: "stable-packed", rep: 1, rc: 0, affinity_ok: false, affinity: ["5", "0-7"] },
  ];
  assert.deepEqual(pairedRounds(rows, "rep", 2, 5, "warm/fibonacci"), {
    included: [[rows[1], rows[2]]],
    excluded: [1],
  });
  assert.throws(() => pairedRounds(rows.slice(1), "rep", 2, 5, "warm/fibonacci"), /missing variant/);
  assert.throws(() => pairedRounds([...rows, rows[0]], "rep", 2, 5, "warm/fibonacci"), /duplicate/);
});

test("receipt import and publication validate all workloads, recompute each median and verify served evidence", (t) => {
  const scratch = mkdtempSync(join(tmpdir(), "evm2-import-test-"));
  t.after(() => rmSync(scratch, { recursive: true, force: true }));
  // `dir` holds the owner's plain receipts; `root` stands in for docs/public.
  const dir = join(scratch, "receipts");
  const root = join(scratch, "public");
  mkdirSync(dir);
  mkdirSync(root);
  const manifestPath = join(import.meta.dirname, "compare/workloads/manifest.json");
  const { workloads } = JSON.parse(readFileSync(manifestPath, "utf8"));
  const blocks = JSON.parse(readFileSync(join(import.meta.dirname, "blocks/manifest.json"), "utf8"));
  const iso = "2026-11-30T01:00:00Z";
  const host = { cpu: "test CPU", arch: "x64", platform: "linux", hostname: "test-host", affinity_cpu: 5 };
  const keys = ["stable-packed", "nightly-tco"];
  const builds = Object.fromEntries([["compare", "compare/runners/rust-evm2"], ["blocks", "blocks/runners/evm2"]]
    .map(([suite, crate]) => [suite, Object.fromEntries(evm2Variants.map((spec, i) => [spec.id, {
      suite, variant: spec.variant, toolchain: spec.toolchain, rustc: testRustc(spec), evm2_rev: spec.rev,
      rustflags: evm2Rustflags, profile: evm2Profile, dispatch_selection: spec.selection, host, built_at: iso,
      cargo_cfgs: [spec.cfg], dispatch_evidence: spec.variant === "stable"
        ? "evm2::interpreter::dispatch::table::packed::dispatch" : "--crate-name evm2 --cfg tco",
      binary_sha256: String((suite === "compare" ? 1 : 3) + i).repeat(64),
      cargo_lock_sha256: fileSha256(join(import.meta.dirname, crate, "Cargo.lock")),
    }]))]));
  const binaryMap = (suite) => Object.fromEntries(evm2Variants.map(({ id }, i) =>
    [keys[i], { sha256: builds[suite][id].binary_sha256 }]));
  const json = (name, data) => writeFileSync(join(dir, name), JSON.stringify(data));
  const jsonl = (name, rows) => writeFileSync(join(dir, name), rows.map((row) => JSON.stringify(row)).join("\n"));
  json("env.json", {
    started: iso, host: host.hostname, cpu: "5", manifest_sha256: fileSha256(manifestPath),
    bundle_sha256: blocks.bundle_sha256, compare_binaries: binaryMap("compare"), binaries: binaryMap("blocks"),
  });
  json("provenance.json", {
    finished_at: iso, host, builds, counts: { micro: 1, blocks: 1 }, evidence: [],
    settings: { micro: "Fixture median", blocks: "Fixture median" },
    workload_sha256: Object.fromEntries(workloads.map(({ file }) =>
      [file, fileSha256(join(import.meta.dirname, "compare/workloads", file))])),
  });
  const accepted = { rc: 0, affinity_ok: true, affinity: ["5"] };
  const micro = workloads.flatMap(({ name, hardfork }) => ["cold", "warm"].flatMap((mode) =>
    keys.map((build, i) => ({
      ...ok, ...accepted, rep: 0, build, workload: name, mode, median_ns: 100 + 20 * i, sample_count: 3,
      runner: { engine: "evm2", mode, workload: name, hardfork, jit_compiled: false },
    })).reverse()));
  jsonl("compare.jsonl", micro);
  jsonl("blocks.jsonl", keys.map((build, i) => {
    const ms = 150 + i * 20;
    const txs = blocks.total_transactions;
    const gas = blocks.total_gas_used;
    return {
      ...accepted, build, round: 0, cold_ms: ms, warm_median_ms: ms, txs, gas,
      raw: { engine: "evm2", cold_total_ms: ms, warm_median_ms: ms, verified_txs: txs, total_txs: txs, total_gas_used: gas },
    };
  }).reverse());
  assert.throws(() => importReceipts(root), /missing evidence directory/);
  pack(dir, root);
  assert.throws(() => pack(dir, root), /already holds receipts/);
  const evidence = join(root, evidenceDir);
  const data = importReceipts(root);
  assert.deepEqual(data.evidence.map(({ path }) => path),
    ["env.json.gz", "compare.jsonl.gz", "blocks.jsonl.gz", "provenance.json.gz"].map((name) => `${evidenceDir}/${name}`));
  for (const entry of data.evidence) {
    const name = entry.path.slice(evidenceDir.length + 1);
    assert.equal(entry.sha256, fileSha256(join(evidence, name)), "digest covers the served gzip bytes");
    assert.equal(entry.uncompressed_sha256, fileSha256(join(dir, name.slice(0, -3))));
  }
  const outputs = publish(data, root);
  assert.equal(outputs[join(root, "benchmarks/evm2-linux.json")], JSON.stringify(data, null, 2) + "\n");
  const md = outputs[join(root, "benchmarks/evm2-linux.md")];
  const page = outputs[join(root, "../src/pages/guides/evm2-stable-nightly.mdx")];
  const html = outputs[join(root, "benchmarks/evm2-linux.html")];
  assert.match(md, /evm2 stable \| evm2 nightly/);
  assert.match(md, /\| \[env\.json\.gz\]\(evm2-evidence\/env\.json\.gz\) \| [a-f0-9]{64} \| [a-f0-9]{64} \|/);
  assert.match(page, /<a href="\/benchmarks\/evm2-evidence\/blocks\.jsonl\.gz">blocks\.jsonl\.gz<\/a>/);
  assert.match(html, /<td><a href="evm2-evidence\/provenance\.json\.gz">provenance\.json\.gz<\/a><\/td>/);
  assert.match(html, /<td>150.00<\/td><td>170.00<\/td>/);
  assert.doesNotMatch(Object.values(outputs).join("\n"), /validation\//);

  const tampered = structuredClone(data);
  const fibonacci = tampered.micro.warm.fibonacci.results;
  fibonacci["evm2-nightly"].median_ns = fibonacci.evm2.median_ns;
  assert.throws(() => validateComparison(tampered, root), /invalid aggregate median/);

  // Each cited path must be a regular .gz file directly inside the declared directory.
  for (const path of [
    "validation/evm2-dispatch/import/env.json", `${evidenceDir}/../evm2-evidence/env.json.gz`,
    `${evidenceDir}/sub/env.json.gz`, `/${evidenceDir}/env.json.gz`, `${evidenceDir}/env.json`,
  ]) {
    const moved = structuredClone(data);
    moved.evidence[0].path = path;
    assert.throws(() => validateComparison(moved, root), /evidence must/, path);
  }
  assert.throws(() => validateComparison({ ...data, evidence: data.evidence.slice(1) }, root), /evidence must list/);
  assert.throws(() => validateComparison({ ...data, evidence: [...data.evidence, data.evidence[0]] }, root), /evidence must list/);

  const env = join(evidence, "env.json.gz");
  const original = readFileSync(env);
  const decoy = join(scratch, "env.json.gz");
  copyFileSync(env, decoy);
  unlinkSync(env);
  assert.throws(() => validateComparison(data, root), /missing evidence file benchmarks\/evm2-evidence\/env\.json\.gz/);
  assert.throws(() => importReceipts(root), /missing evidence file/);
  symlinkSync(decoy, env);
  assert.throws(() => validateComparison(data, root), /regular file, not a link/);
  unlinkSync(env);
  writeFileSync(env, gzipSync(Buffer.from(readFileSync(join(dir, "env.json"), "utf8").replace("test-host", "test-hosT"))));
  assert.throws(() => validateComparison(data, root), /evidence digest mismatch: benchmarks\/evm2-evidence\/env\.json\.gz/);
  writeFileSync(env, readFileSync(join(dir, "env.json")));
  assert.throws(() => validateComparison(data, root), /not gzip data/);
  writeFileSync(env, gzipSync(Buffer.from(JSON.stringify({ log: "/home/lane/run/env.json" }))));
  assert.throws(() => readEvidence(root, `${evidenceDir}/env.json.gz`), /host-specific absolute path/);
  writeFileSync(env, original);
  assert.doesNotThrow(() => validateComparison(data, root));

  micro[0].runner.workload = "wrong workload";
  jsonl("compare.jsonl", micro);
  unlinkSync(join(evidence, "compare.jsonl.gz"));
  writeFileSync(join(evidence, "compare.jsonl.gz"), gzipSync(readFileSync(join(dir, "compare.jsonl"))));
  assert.throws(() => importReceipts(root), /failed or incomplete nightly-tco receipt/);
});
