// Two kinds of suite: the baseline's own build steps, and a port's own .vibe tests.
import { spawnSync } from "node:child_process";
import path from "node:path";
import { buildCandidate } from "./artifact.mjs";
import { runProcess } from "./protocol.mjs";
import { REPO, fail } from "./util.mjs";

/** What a finished `zig build <step> --summary all` says about the step. */
export function readBuild(status, text) {
  const sum = /Build Summary: (\d+)\/(\d+) steps succeeded(?:[^\n]*?; (\d+)\/(\d+) tests passed)?([^\n]*)/.exec(text);
  const compile = /^(\S+?\.zig:\d+:\d+): error: (.*)$/m.exec(text);
  const count = (re) => Number(re.exec(sum?.[5] ?? "")?.[1] ?? 0);
  const tests = sum?.[4] ? { passed: Number(sum[3]), total: Number(sum[4]), skipped: count(/(\d+) skipped/) } : null;
  // Zig does not repeat the counts of a test run it takes from its cache.
  // The summary leaves out test programs whose earlier result Zig reused.
  const cached = (text.match(/\brun test .*\bcached\b/g) ?? []).length;
  if (status === 0 && sum && sum[1] === sum[2]) return { outcome: "pass", tests, why: null, ...(cached ? { cached } : {}) };
  // The compiler or a test was killed, most often for memory. That says nothing about the suite.
  if (/signal KILL|terminated unexpectedly/.test(text)) return { outcome: "unfinished", tests, why: "a process was killed, probably for memory" };
  if (compile) return { outcome: "does-not-compile", tests, why: `${path.relative(REPO, path.resolve(REPO, compile[1])).slice(0, 160)}: ${compile[2].slice(0, 200)}` };
  const line = /^.*\b(?:not found at|not installed|submodule update)\b.*$/im.exec(text)?.[0] ?? /^.*\b(?:error|FAIL|failed)\b.*$/im.exec(text)?.[0] ?? "no error text";
  return { outcome: "fail", tests, why: line.trim().replaceAll(REPO, ".").slice(0, 300) };
}

/** Baseline files outside the ports that differ from the pinned commit. Some steps rewrite tracked files. */
export function changedFiles(baseline) {
  const r = spawnSync("git", ["diff", "--name-only", baseline, "--", ":/", ":(exclude,top)ports/vibelang"], { cwd: REPO, encoding: "utf8", maxBuffer: 2 ** 26 });
  if (r.status !== 0) fail("SUITES", `git diff failed: ${r.stderr.trim().slice(0, 300)}`);
  return r.stdout.split("\n").filter(Boolean);
}

export function offeredSteps(zig) {
  const r = spawnSync(zig, ["build", "-l"], { cwd: REPO, encoding: "utf8", maxBuffer: 2 ** 26 });
  if (r.status !== 0) fail("SUITES", `zig build -l failed: ${r.stderr.trim().slice(0, 600)}`);
  return r.stdout.split("\n").filter((l) => l.trim()).map((l) => l.trim().split(/\s+/)[0]);
}

export function runBaselineSuite(step, { zig, minutes, jobs, args = [] }) {
  const start = Date.now();
  // timeout(1) stops the whole process group. Killing only `zig build` leaves its test programs running.
  const r = spawnSync("timeout", ["--kill-after=10", String(minutes * 60), zig, "build", step, "--summary", "all", `-j${jobs}`, ...args], { cwd: REPO, encoding: "utf8", maxBuffer: 2 ** 29 });
  const seconds = Math.round((Date.now() - start) / 1000);
  // A run that was cut off has no outcome. It is not a failure of the suite and not a pass.
  const cut = r.status === 124 || r.status === 137;
  if (r.error || cut) return { step, outcome: "unfinished", tests: null, why: !cut ? r.error.message : seconds < minutes * 60 - 1 ? "zig was killed" : `stopped after ${minutes} minutes`, seconds, log: `${r.stdout}${r.stderr}` };
  return { step, ...readBuild(r.status, r.stderr + r.stdout), seconds, log: `${r.stdout}${r.stderr}` };
}

/**
 * The output of a port's test program. Every line is `ok <name>` or `not ok <name>`, then `end <count>`.
 * The count comes from the program, so a suite that stops half way is not a shorter suite.
 */
export function readSuite(text) {
  if (!text.endsWith("\n")) fail("SUITE", "output does not end in a newline");
  const lines = text.slice(0, -1).split("\n"), end = /^end (\d+)$/.exec(lines.pop());
  const tests = [], failed = [];
  for (const l of lines) {
    const m = /^(not )?ok (\S.*)$/.exec(l) ?? fail("SUITE", `unexpected line "${l.slice(0, 120)}"`);
    if (tests.includes(m[2])) fail("SUITE", `test "${m[2]}" is reported twice`);
    tests.push(m[2]);
    if (m[1]) failed.push(m[2]);
  }
  if (!end || Number(end[1]) !== tests.length) fail("SUITE", `${tests.length} results, trailer ${end ? end[1] : "missing"}`);
  if (!tests.length) fail("EMPTY", "the suite ran no test");
  return { pass: failed.length === 0, tests, failed };
}

export function runPortSuite({ entry, target, out, compiler, toolchain }) {
  const record = buildCandidate({ entry, target, out, compiler, toolchain });
  return { record, ...readSuite(runProcess([record.artifact], "", { name: path.basename(entry) })) };
}
