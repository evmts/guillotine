import assert from "node:assert/strict";
import { test } from "node:test";
import {
  detectBenchmarkIssues,
  diffBytecodes,
  diffEnginePairAcrossSuite,
  diffEnginesOnWorkload,
  diffExecutionOutputs,
} from "./debug-core.mjs";

const breakeven = (engineBId, resultA, resultB) =>
  diffEnginesOnWorkload({
    workloadName: "w",
    workloadAnalysis: null,
    mode: "warm",
    engineAId: "guillotine-jit",
    engineBId,
    resultA,
    resultB,
  }).breakevenCalls;

test("break-even uses the compile-time delta", () => {
  const a = { median_ns: 100, compile_ns: 1_000_000 };
  const b = { median_ns: 200, compile_ns: 900_000 };
  assert.equal(breakeven("evm2-jit", a, b), 1_000);
  assert.equal(breakeven("evm2-jit", b, a), 1_000);
  assert.equal(breakeven("evm2-jit", { ...a, compile_ns: 800_000 }, b), null);
  assert.equal(breakeven("guillotine", a, { median_ns: 200 }), 10_000);
});

test("bytecode diff totals cover instructions omitted from the hunks", () => {
  const base = new Array(600).fill("5f");
  const edited = [...base];
  edited[0] = "58";
  edited[400] = "58";
  const { summary } = diffBytecodes(base.join(""), edited.join(""));
  assert.equal(summary.changed, 2);
  assert.equal(summary.equal, 598);

  const same = diffBytecodes("5f".repeat(1_000), "5f".repeat(1_000));
  assert.equal(same.summary.equal, 1_000);
  assert.equal(same.hunks.at(-1).type, "skip");
  assert.equal(same.hunks.at(-1).count, 800);

  const longer = diffBytecodes("5f".repeat(600), "5f".repeat(1_000)).summary;
  assert.deepEqual([longer.equal, longer.added, longer.removed], [600, 400, 0]);
});

test("speed outlier repro runs the compared engine", () => {
  const issues = detectBenchmarkIssues({
    bareMetalResults: {
      warm: { w: { guillotine: { median_ns: 150 }, kingfisher: { median_ns: 100 } } },
    },
  });
  const issue = issues.find((i) => i.category === "speed_outlier");
  assert.equal(issue.compareEngine, "kingfisher");
  assert.match(issue.reproCmd, /--engines guillotine,kingfisher /);
});

test("output matching does not depend on argument order", () => {
  const hashed = { success: true, output_hex: "0x01", output_sha256: "aa" };
  const plain = { success: true, output_hex: "0x01" };
  assert.equal(diffExecutionOutputs(hashed, plain).outputMatch, true);
  assert.equal(diffExecutionOutputs(plain, hashed).outputMatch, true);
  assert.equal(diffExecutionOutputs(hashed, { ...plain, output_sha256: "bb" }).outputMatch, false);
});

test("top wins contain only wins", () => {
  const suite = (nsA, nsB) =>
    diffEnginePairAcrossSuite({
      modeResults: { w: { a: { median_ns: nsA }, b: { median_ns: nsB } } },
      engineAId: "a",
      engineBId: "b",
    });
  const bWins = suite(200, 100);
  assert.deepEqual(bWins.topWinsA, []);
  assert.equal(bWins.topWinsB.length, 1);

  const tied = suite(100, 100);
  assert.deepEqual(tied.topWinsA, []);
  assert.deepEqual(tied.topWinsB, []);
});
