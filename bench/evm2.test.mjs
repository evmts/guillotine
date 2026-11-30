import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { runInNewContext } from "node:vm";
import { pairedRounds } from "./evm2-import-receipts.mjs";
import {
  assertDistinctBinaries, currentHost, evm2Profile, evm2Rustflags, evm2Variants,
  fileSha256, microPairError, normalizeBlockPair, pairBinaries, verifyCargoDispatch,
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
    const nightly = spec.variant === "nightly";
    const rustc = [
      `release: ${nightly ? "1.102.0-nightly" : "1.100.1"}`,
      `commit-hash: ${nightly ? "c82ce1563" + "0".repeat(31) : "a".repeat(40)}`,
      `commit-date: ${nightly ? "2026-11-27" : "2026-11-22"}`,
    ].join("\n");
    writeFileSync(`${spec.bin}.json`, JSON.stringify({
      suite: "compare", variant: spec.variant, toolchain: spec.toolchain, rustc, evm2_rev: spec.rev,
      rustflags: evm2Rustflags, profile: evm2Profile, dispatch_selection: spec.selection,
      cargo_cfgs: [spec.cfg], binary_sha256: fileSha256(spec.bin), cargo_lock_sha256: fileSha256(join(import.meta.dirname, "compare/runners/rust-evm2/Cargo.lock")),
      host: currentHost(), built_at: "2026-11-30T01:00:00Z",
    }));
  };
  const run = () => spawnSync(process.execPath, [
    "bench/compare/run.mjs", "--engines", "evm2-nightly,evm2", "--modes", "warm,cold", "--filter", "fibonacci",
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
