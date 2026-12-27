#!/usr/bin/env node
/**
 * Deterministic Agent Productivity Eval Runner for Guillotine.
 *
 * Modes:
 *   --self-check             Run built-in deterministic reference solutions against
 *                            the REAL repo tools & checkers (validates end-to-end
 *                            tool+checker integrity in CI in ~1s without an LLM).
 *   --agent-cmd "<command>"  Invoke an external coding agent CLI per case in a
 *                            clean temp workspace and score with the real checker.
 */

import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const EVALS_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(EVALS_DIR, "..");

function usageError(message) {
  console.error(`error: ${message}`);
  console.error("Usage: node evals/runner.mjs --self-check | --agent-cmd '<cmd>' [--case <id>] [--output <path>]");
  process.exit(2);
}

function options() {
  let values;
  try {
    ({ values } = parseArgs({
      options: {
        "self-check": { type: "boolean" },
        "agent-cmd": { type: "string" },
        case: { type: "string", multiple: true, default: [] },
        output: { type: "string" },
      },
    }));
  } catch (error) {
    usageError(error.message);
  }
  const { "self-check": selfCheck, "agent-cmd": agentCmd, case: cases, output } = values;
  if (selfCheck ? agentCmd !== undefined : !agentCmd?.trim()) {
    usageError("Choose either --self-check or --agent-cmd.");
  }
  if (cases.length > 1) usageError("Pass --case only once.");
  if (cases.length && !cases[0].trim()) usageError("--case requires a nonblank ID from evals/suite.jsonl.");
  return { selfCheck, agentCmd, caseFilter: cases[0], output };
}

function runReferenceSolution(caseObj, workdir) {
  switch (caseObj.id) {
    case "microarch-cache-knee": {
      const proc = spawnSync(
        "python3",
        [
          path.join(REPO_ROOT, "scripts/arch-profile.py"),
          "compare",
          path.join(workdir, "fixtures/base_microarch.json"),
          path.join(workdir, "fixtures/regressed_cache_microarch.json"),
        ],
        { encoding: "utf8" }
      );
      const base = JSON.parse(fs.readFileSync(path.join(workdir, "fixtures/base_microarch.json"), "utf8"));
      const cand = JSON.parse(fs.readFileSync(path.join(workdir, "fixtures/regressed_cache_microarch.json"), "utf8"));
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({
          regressed_probe: "cache/slot_store_l3_65536",
          regressed_pair: "knee/slot_store_l3_vs_l1",
          base_ratio: base.derived_pairs[0].ratio,
          cand_ratio: cand.derived_pairs[0].ratio,
          exit_code: proc.status,
        })
      );
      return;
    }
    case "microarch-branch-penalty": {
      const proc = spawnSync(
        "python3",
        [
          path.join(REPO_ROOT, "scripts/arch-profile.py"),
          "compare",
          path.join(workdir, "fixtures/base_microarch.json"),
          path.join(workdir, "fixtures/regressed_branch_microarch.json"),
        ],
        { encoding: "utf8" }
      );
      const base = JSON.parse(fs.readFileSync(path.join(workdir, "fixtures/base_microarch.json"), "utf8"));
      const cand = JSON.parse(fs.readFileSync(path.join(workdir, "fixtures/regressed_branch_microarch.json"), "utf8"));
      const bVal = base.results.find((r) => r.name === "branch/verified_ops_chaotic").median_ns_per_op;
      const cVal = cand.results.find((r) => r.name === "branch/verified_ops_chaotic").median_ns_per_op;
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({
          regressed_probe: "branch/verified_ops_chaotic",
          regressed_pair: "penalty/verified_ops_branchless_invariant",
          delta_pct: ((cVal - bVal) / bVal) * 100,
          branchless_broken: proc.status === 1,
        })
      );
      return;
    }
    case "static-icache-spill-audit": {
      const baseJson = path.join(workdir, "base_static.json");
      const candJson = path.join(workdir, "cand_static.json");
      spawnSync(
        "python3",
        [
          path.join(REPO_ROOT, "scripts/arch-profile.py"),
          "static",
          "--disasm",
          path.join(workdir, "fixtures/base_disasm.txt"),
          "--no-mca",
          "--write-baseline",
          baseJson,
        ],
        { encoding: "utf8" }
      );
      const gate = spawnSync(
        "python3",
        [
          path.join(REPO_ROOT, "scripts/arch-profile.py"),
          "static",
          "--disasm",
          path.join(workdir, "fixtures/regressed_disasm.txt"),
          "--no-mca",
          "--baseline",
          baseJson,
          "--json-out",
          candJson,
        ],
        { encoding: "utf8" }
      );
      const b = JSON.parse(fs.readFileSync(baseJson, "utf8"));
      const c = JSON.parse(fs.readFileSync(candJson, "utf8"));
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({
          arch: c.arch,
          regressed_symbol: c.symbols[0].short_name,
          base_spills: b.symbols[0].spills,
          cand_spills: c.symbols[0].spills,
          icache_delta_bytes: c.total_code_bytes - b.total_code_bytes,
          gate_exit_code: gate.status,
        })
      );
      return;
    }
    case "procedural-workload-gen": {
      const out1 = path.join(workdir, "generated.json");
      const out2 = path.join(workdir, "generated2.json");
      spawnSync("python3", [path.join(REPO_ROOT, "scripts/bench-gen.py"), "--seed", "2026", "--count", "6", "--steps", "32", "--out", out1]);
      spawnSync("python3", [path.join(REPO_ROOT, "scripts/bench-gen.py"), "--seed", "2026", "--count", "6", "--steps", "32", "--out", out2]);
      const raw1 = fs.readFileSync(out1, "utf8");
      const raw2 = fs.readFileSync(out2, "utf8");
      const parsed = JSON.parse(raw1);
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({
          deterministic: raw1 === raw2,
          count: parsed.count,
          families: parsed.families,
          first_sha256: parsed.workloads[0].sha256,
        })
      );
      return;
    }
    case "observability-and-env-doctor": {
      const doc = spawnSync("bash", [path.join(REPO_ROOT, "scripts/agent-env.sh"), "--doctor"], { encoding: "utf8" });
      const docJson = JSON.parse(doc.stdout);
      const obsOut = path.join(workdir, "obs.json");
      spawnSync("python3", [path.join(REPO_ROOT, "scripts/check-observability.py"), "--json-out", obsOut], { cwd: REPO_ROOT });
      const obsJson = JSON.parse(fs.readFileSync(obsOut, "utf8"));
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({
          pinned_zig: docJson.pinned_zig,
          observability_ok: obsJson.ok,
          check_count: Object.keys(obsJson.checks).length,
        })
      );
      return;
    }
    case "smithers-incremental-targets": {
      const pkg = fs.readFileSync(path.join(REPO_ROOT, ".smithers/PACKAGE.ts"), "utf8");
      const evalPkg = fs.readFileSync(path.join(REPO_ROOT, "evals/PACKAGE.ts"), "utf8");
      fs.writeFileSync(
        path.join(workdir, "diagnosis.json"),
        JSON.stringify({
          microarch_test_target: pkg.includes('"test-microarch"') ? "//.smithers:test-microarch" : "missing",
          observability_target: pkg.includes('"check-observability"') ? "//.smithers:check-observability" : "missing",
          eval_check_target: evalPkg.includes('"check-suite"') ? "//evals:check-suite" : "missing",
        })
      );
      return;
    }
    default:
      throw new Error(`No reference solution for ${caseObj.id}`);
  }
}

function main() {
  const opts = options();
  const cases = fs
    .readFileSync(path.join(EVALS_DIR, "suite.jsonl"), "utf8")
    .split("\n")
    .filter((line) => line.trim())
    .map((line) => JSON.parse(line));
  if (!cases.length) usageError("evals/suite.jsonl is empty. Add a case before running evaluations.");
  const suite = opts.caseFilter === undefined ? cases : cases.filter((c) => c.id === opts.caseFilter);
  if (!suite.length) {
    usageError(`Unknown --case ${JSON.stringify(opts.caseFilter)}. Available IDs: ${cases.map((c) => c.id).join(", ")}`);
  }

  const results = [];
  let passed = 0;

  for (const c of suite) {
    const workdir = fs.mkdtempSync(path.join(os.tmpdir(), `guillotine-eval-${c.id}-`));
    const t0 = Date.now();
    try {
      for (const fx of c.fixtures) {
        const dst = path.join(workdir, fx);
        fs.mkdirSync(path.dirname(dst), { recursive: true });
        fs.copyFileSync(path.join(EVALS_DIR, fx), dst);
      }
      if (opts.selfCheck) {
        runReferenceSolution(c, workdir);
      } else {
        const res = spawnSync("sh", ["-c", `${opts.agentCmd} ${JSON.stringify(c.prompt)}`], {
          cwd: workdir,
          env: { ...process.env, GUILLOTINE_REPO_ROOT: REPO_ROOT },
          encoding: "utf8",
          timeout: 300_000,
        });
        if (res.status !== 0) {
          results.push({ id: c.id, status: "FAIL", ms: Date.now() - t0, error: res.stderr.slice(-400) });
          console.log(`FAIL ${c.id} (agent exit ${res.status})`);
          continue;
        }
      }
      const check = spawnSync(process.execPath, [path.join(EVALS_DIR, c.checker), workdir], {
        encoding: "utf8",
      });
      if (check.status === 0) {
        passed += 1;
        results.push({ id: c.id, status: "PASS", ms: Date.now() - t0 });
        console.log(`PASS ${c.id} (${Date.now() - t0}ms)`);
      } else {
        results.push({ id: c.id, status: "FAIL", ms: Date.now() - t0, error: check.stderr.trim() });
        console.log(`FAIL ${c.id}: ${check.stderr.trim()}`);
      }
    } finally {
      fs.rmSync(workdir, { recursive: true, force: true });
    }
  }

  const report = {
    schema_version: "agent-eval-report.v1",
    mode: opts.selfCheck ? "self-check" : "agent",
    passed,
    total: suite.length,
    pass_rate: passed / suite.length,
    results,
  };
  if (opts.output) {
    fs.mkdirSync(path.dirname(opts.output), { recursive: true });
    fs.writeFileSync(opts.output, JSON.stringify(report, null, 2) + "\n");
  }
  console.log(`\nAgent evals: ${passed}/${suite.length} passed (${(report.pass_rate * 100).toFixed(1)}%)`);
  process.exit(passed === suite.length ? 0 : 1);
}

main();
