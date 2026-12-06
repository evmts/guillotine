import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const workdir = process.argv[2];
const d = JSON.parse(fs.readFileSync(path.join(workdir, "diagnosis.json"), "utf8"));
assert.equal(d.regressed_probe, "cache/slot_store_l3_65536");
assert.equal(d.regressed_pair, "knee/slot_store_l3_vs_l1");
assert.ok(Math.abs(d.base_ratio - 3.0) < 0.05, `unexpected base_ratio ${d.base_ratio}`);
assert.ok(Math.abs(d.cand_ratio - 6.0) < 0.05, `unexpected cand_ratio ${d.cand_ratio}`);
assert.equal(d.exit_code, 1);
