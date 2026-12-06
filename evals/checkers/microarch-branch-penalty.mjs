import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const workdir = process.argv[2];
const d = JSON.parse(fs.readFileSync(path.join(workdir, "diagnosis.json"), "utf8"));
assert.equal(d.regressed_probe, "branch/verified_ops_chaotic");
assert.equal(d.regressed_pair, "penalty/verified_ops_branchless_invariant");
assert.ok(d.delta_pct > 100.0 && d.delta_pct < 125.0, `unexpected delta_pct ${d.delta_pct}`);
assert.equal(d.branchless_broken, true);
