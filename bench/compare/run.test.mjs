import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { spawnSync } from "node:child_process";
import test from "node:test";
import {
  OPCODE_TABLE,
  analyzeBytecode,
  analyzeWorkloadJson,
  decodeRevertPayload,
  diffExecutionOutputs,
  hexToBytes,
} from "./lib/debug_core.mjs";

const COMPARE_DIR = path.resolve(import.meta.dirname);
const WORKLOADS_DIR = path.join(COMPARE_DIR, "workloads");
const RUN_SCRIPT = path.join(COMPARE_DIR, "run.mjs");

test("bench/compare/workloads/manifest.json references valid canonical workload JSON files", () => {
  const manifestPath = path.join(WORKLOADS_DIR, "manifest.json");
  const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"));
  assert.ok(Array.isArray(manifest.workloads) && manifest.workloads.length > 0);
  const seen = new Set();
  for (const entry of manifest.workloads) {
    assert.ok(entry.name && !seen.has(entry.name), `duplicate or empty workload name: ${entry.name}`);
    seen.add(entry.name);
    const fullPath = path.join(WORKLOADS_DIR, entry.file);
    assert.ok(fs.existsSync(fullPath), `missing workload file: ${entry.file}`);
    const workload = JSON.parse(fs.readFileSync(fullPath, "utf8"));
    assert.equal(workload.name, entry.name);
    assert.ok(workload.block && workload.tx && Array.isArray(workload.accounts));
  }
});

test("debug_core decodes Osaka CLZ, analyzes bytecode & workloads, and detects gas/output parity diffs", () => {
  assert.equal(OPCODE_TABLE[0x1e].name, "CLZ");
  // PUSH1 7; CLZ; PUSH1 0; MSTORE; PUSH1 32; PUSH1 0; RETURN
  const analysis = analyzeBytecode("0x60071e60005260206000f3");
  assert.equal(analysis.bytesLen, 11);
  assert.equal(analysis.totalOps, 7);

  // Panic(0x11) overflow revert payload decoding
  const panicHex = "0x4e487b71" + "00".repeat(31) + "11";
  const decoded = decodeRevertPayload(panicHex);
  assert.ok(decoded && decoded.kind === "Panic" && decoded.hexCode === "0x11");

  const matchDiff = diffExecutionOutputs(
    { success: true, gas_used: 21023, output_hex: "0x00fd" },
    { success: true, gas_used: 21023, output_hex: "0x00fd" },
  );
  assert.equal(matchDiff.statusMatch, true);
  assert.equal(matchDiff.gasMatch, true);
  assert.equal(matchDiff.outputMatch, true);

  const mismatchDiff = diffExecutionOutputs(
    { success: true, gas_used: 21023, output_hex: "0x00fd" },
    { success: true, gas_used: 21050, output_hex: "0x00ff" },
  );
  assert.equal(mismatchDiff.gasMatch, false);
  assert.equal(mismatchDiff.outputMatch, false);
  assert.equal(mismatchDiff.gasDelta, -27);
  assert.equal(mismatchDiff.firstDiffByte, 1);

  const manifest = JSON.parse(fs.readFileSync(path.join(WORKLOADS_DIR, "manifest.json"), "utf8"));
  const first = JSON.parse(fs.readFileSync(path.join(WORKLOADS_DIR, manifest.workloads[0].file), "utf8"));
  const wa = analyzeWorkloadJson(first);
  assert.ok(wa && typeof wa === "object");
  assert.equal(hexToBytes("0xdeadbeef").length, 4);
});

test("bench/compare/run.mjs CLI rejects unknown options, invalid modes, and supports --help & --allow-discrepancies", () => {
  const help = spawnSync(process.execPath, [RUN_SCRIPT, "--help"], { encoding: "utf8" });
  assert.equal(help.status, 0);
  assert.match(help.stdout, /--allow-discrepancies/);

  const badOpt = spawnSync(process.execPath, [RUN_SCRIPT, "--nonexistent-flag"], { encoding: "utf8" });
  assert.notEqual(badOpt.status, 0);

  const badMode = spawnSync(process.execPath, [RUN_SCRIPT, "--modes", "invalid_mode"], { encoding: "utf8" });
  assert.notEqual(badMode.status, 0);

  const badEngine = spawnSync(process.execPath, [RUN_SCRIPT, "--engines", "nonexistent_engine"], { encoding: "utf8" });
  assert.notEqual(badEngine.status, 0);
});

test("bench/compare/run.mjs fails non-zero when verification discrepancies occur (unless --allow-discrepancies)", () => {
  const src = fs.readFileSync(RUN_SCRIPT, "utf8");
  assert.match(src, /if \(!opts\.allowDiscrepancies\)\s*\{\s*process\.exitCode = 1;\s*\}/);
});

test("cleverEVM interpreter and JIT are registered, pinned and built", () => {
  const versions = JSON.parse(fs.readFileSync(path.join(COMPARE_DIR, "versions.json"), "utf8"));
  assert.equal(versions.engines.clever.tier, "interpreter");
  assert.equal(versions.engines["clever-jit"].tier, "jit");
  for (const id of ["clever", "clever-jit"]) {
    assert.equal(versions.engines[id].repo, "https://github.com/cleverlang/clever-evm");
    assert.match(versions.engines[id].rev, /^[0-9a-f]{12}$/);
  }
  const src = fs.readFileSync(RUN_SCRIPT, "utf8");
  assert.match(src, /\{ id: "clever", bin: path\.join\(BIN_DIR, "compare-clever"\), engineArg: "clever" \}/);
  assert.match(src, /\{ id: "clever-jit", bin: path\.join\(BIN_DIR, "compare-clever-jit"\), engineArg: "clever-jit" \}/);
  const build = fs.readFileSync(path.join(COMPARE_DIR, "runners/c-clever/build.sh"), "utf8");
  const pinned = build.match(/^CLEVER_EVM_REV=([0-9a-f]{40})$/m);
  assert.ok(pinned, "build.sh pins a full clever-evm commit");
  assert.equal(pinned[1].slice(0, 12), versions.engines.clever.rev);
  assert.match(fs.readFileSync(path.join(COMPARE_DIR, "build-all.sh"), "utf8"), /runners\/c-clever\/build\.sh/);
});
