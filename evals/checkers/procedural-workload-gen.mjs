import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const workdir = process.argv[2];
const d = JSON.parse(fs.readFileSync(path.join(workdir, "diagnosis.json"), "utf8"));
const gen = JSON.parse(fs.readFileSync(path.join(workdir, "generated.json"), "utf8"));
assert.equal(d.deterministic, true);
assert.equal(d.count, 6);
assert.equal(gen.schema_version, "evm-procedural-bench.v1");
assert.equal(gen.workloads.length, 6);
assert.ok(Array.isArray(d.families) && d.families.includes("chaotic-jumpi") && d.families.includes("polymorphic-dispatch"));
assert.equal(d.first_sha256, gen.workloads[0].sha256);
