import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const workdir = process.argv[2];
const d = JSON.parse(fs.readFileSync(path.join(workdir, "diagnosis.json"), "utf8"));
assert.equal(d.microarch_test_target, "//.smithers:test-microarch");
assert.equal(d.observability_target, "//.smithers:check-observability");
assert.equal(d.eval_check_target, "//evals:check-suite");
