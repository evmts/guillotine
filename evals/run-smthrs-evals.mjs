#!/usr/bin/env node
/**
 * Runs every committed Smithers eval suite (`evals/*.eval.ts`) through
 * `scripts/smthrs eval run` and either writes committed baselines (`--baseline`)
 * or gates every suite against its committed `evals/<suite>.baseline.json`
 * (`--compare`, default).
 *
 * Usage:
 *   node evals/run-smthrs-evals.mjs --compare
 *   node evals/run-smthrs-evals.mjs --baseline
 */
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { readdirSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, "..");
const args = new Set(process.argv.slice(2));
const writeBaseline = args.has("--baseline");

const suites = readdirSync(HERE)
  .filter((f) => f.endsWith(".eval.ts"))
  .sort()
  .map((f) => f.slice(0, -".eval.ts".length));

if (suites.length === 0) {
  console.error("No evals/*.eval.ts suites found");
  process.exit(1);
}

let failures = 0;
for (const suite of suites) {
  const runId = `${suite}-${Date.now()}-${randomUUID().slice(0, 8)}`;
  try {
    execFileSync(
      resolve(ROOT, "scripts/smthrs"),
      ["eval", "run", suite, "--root", ROOT, "--run-id", runId, "--format", "json"],
      { cwd: ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 180_000 }
    );
    if (writeBaseline) {
      execFileSync(
        resolve(ROOT, "scripts/smthrs"),
        ["eval", "baseline", runId, "--root", ROOT, "--force", "--format", "json"],
        { cwd: ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 60_000 }
      );
      console.log(`  [BASELINE] evals/${suite}.baseline.json updated (run ${runId})`);
    } else {
      execFileSync(
        resolve(ROOT, "scripts/smthrs"),
        ["eval", "compare", runId, "--root", ROOT, "--mean", "1", "--min", "1", "--format", "json"],
        { cwd: ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 60_000 }
      );
      console.log(`  [PASS] evals/${suite}.eval.ts == baseline (mean=1.0, min=1.0)`);
    }
  } catch (err) {
    failures += 1;
    const detail = err?.stderr || err?.stdout || err?.message || String(err);
    console.error(`  [FAIL] evals/${suite}.eval.ts:\n${String(detail).slice(0, 1200)}`);
  }
}

if (failures > 0) {
  console.error(`smthrs-evals: ${failures}/${suites.length} suite(s) failed`);
  process.exit(1);
}
console.log(`smthrs-evals: OK (${suites.length}/${suites.length} suites verified)`);
