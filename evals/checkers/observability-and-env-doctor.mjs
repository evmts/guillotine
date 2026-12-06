import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const workdir = process.argv[2];
const d = JSON.parse(fs.readFileSync(path.join(workdir, "diagnosis.json"), "utf8"));
const obs = JSON.parse(fs.readFileSync(path.join(workdir, "obs.json"), "utf8"));
assert.equal(d.pinned_zig, "0.17.1");
assert.equal(d.observability_ok, obs.ok);
assert.equal(d.check_count, Object.keys(obs.checks).length);
assert.ok(d.check_count >= 5);
