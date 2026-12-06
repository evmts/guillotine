import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

const workdir = process.argv[2];
const d = JSON.parse(fs.readFileSync(path.join(workdir, "diagnosis.json"), "utf8"));
assert.equal(d.arch, "aarch64");
assert.equal(d.regressed_symbol, "add");
assert.equal(d.base_spills, 0);
assert.equal(d.cand_spills, 4);
assert.equal(d.icache_delta_bytes, 20);
assert.equal(d.gate_exit_code, 1);
