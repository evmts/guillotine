import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const workdir = process.argv[2];
const d = JSON.parse(fs.readFileSync(path.join(workdir, "diagnosis.json"), "utf8"));
const generator = fileURLToPath(new URL("../../scripts/bench-gen.py", import.meta.url));
const expected = execFileSync("python3", [generator, "--seed", "2026", "--count", "6", "--steps", "32"]);
// Compare bytes before parsing. Python's per-workload seeds can exceed Number.MAX_SAFE_INTEGER.
assert.ok(fs.readFileSync(path.join(workdir, "generated.json")).equals(expected),
  "generated.json differs from the seed 2026 workload suite");
const gen = JSON.parse(expected);
assert.equal(d.deterministic, true);
assert.equal(d.count, 6);
assert.equal(gen.schema_version, "evm-procedural-bench.v1");
assert.equal(gen.workloads.length, 6);
assert.ok(gen.families.includes("chaotic-jumpi") && gen.families.includes("polymorphic-dispatch"));
assert.deepEqual(d.families, gen.families);
assert.match(gen.workloads[0].sha256, /^[a-f0-9]{16}$/);
assert.equal(d.first_sha256, gen.workloads[0].sha256);
