import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { readBuild, readSuite, runBaselineSuite } from "../lib/suites.mjs";

test("a port suite is counted by name, and by its own trailer", () => {
  assert.deepEqual(readSuite("ok adds\nok traps on overflow\nend 2\n"), { pass: true, tests: ["adds", "traps on overflow"], failed: [] });
  assert.deepEqual(readSuite("ok a\nnot ok b\nend 2\n"), { pass: false, tests: ["a", "b"], failed: ["b"] });
  for (const [text, want] of [["ok a\n", /trailer missing/], ["ok a\nend 2\n", /1 results, trailer 2/], ["end 0\n", /ran no test/], ["ok a\nok a\nend 2\n", /twice/], ["ok a\ndebug\nend 1\n", /unexpected line/], ["ok a\nend 1", /newline/]])
    assert.throws(() => readSuite(text), want);
});
test("a build step passes only when every step succeeded and the exit status agrees", () => {
  assert.deepEqual(readBuild(0, "Build Summary: 5/5 steps succeeded; 12/13 tests passed; 1 skipped\n"), { outcome: "pass", tests: { passed: 12, total: 13, skipped: 1 }, why: null });
  assert.equal(readBuild(0, "Build Summary: 4/5 steps succeeded; 1 failed\n").outcome, "fail");
  assert.equal(readBuild(1, "Build Summary: 5/5 steps succeeded\n").outcome, "fail");
  assert.equal(readBuild(0, "").outcome, "fail");
  assert.equal(readBuild(0, "Build Summary: 9/9 steps succeeded\n+- run test lib-tests cached\n").cached, 1);
  assert.equal(readBuild(1, "x.zig:1:2: error: y\nerror: process terminated with signal KILL\nBuild Summary: 3/5 steps succeeded\n").outcome, "unfinished");
  const broken = readBuild(1, "test/x.zig:59:34: error: expected 2 arguments, found 1\nBuild Summary: 3/5 steps succeeded; 1 failed\n");
  assert.deepEqual(broken, { outcome: "does-not-compile", tests: null, why: "test/x.zig:59:34: expected 2 arguments, found 1" });
});
test("a step that runs too long is stopped with everything it started", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "parity-suite-")), zig = path.join(dir, "zig"), pid = path.join(dir, "pid");
  fs.writeFileSync(zig, `#!/bin/bash\nsleep 60 &\necho $! > ${pid}\nwait\n`, { mode: 0o755 });
  try {
    const r = runBaselineSuite("x", { zig, minutes: 1 / 60, jobs: 1 });
    assert.deepEqual([r.outcome, r.why], ["unfinished", "stopped after 0.016666666666666666 minutes"]);
    const state = () => { try { return execFileSync("ps", ["-o", "stat=", "-p", fs.readFileSync(pid, "utf8").trim()], { encoding: "utf8" }).trim(); } catch { return ""; } };
    assert.match(state(), /^(Z.*)?$/, "the program it started still runs");
  } finally { fs.rmSync(dir, { recursive: true }); }
});
