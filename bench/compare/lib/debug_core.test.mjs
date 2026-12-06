import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import {
  analyzeBytecode,
  analyzeWorkloadJson,
  buildAgentDebugPrompt,
  buildGitHubIssueMarkdown,
  decodeRevertPayload,
  detectBenchmarkIssues,
  diffBytecodes,
  diffEnginePairAcrossSuite,
  diffEnginesOnWorkload,
  diffExecutionOutputs,
  disassembleBytecode,
} from "./debug_core.mjs";

// Fibonacci loop bytecode from canonical workload
const FIB_HEX = "0x5f355f60015b8215601a578181019150909160019003916005565b9150505f5260205ff3";
// Keccak hash loop bytecode
const KECCAK_HEX = "0x6101005f5f525b801560195760205f205f52600190036006565b60205ff3";

test("disassembleBytecode decodes PUSH0, JUMPDEST, static back-edge loops, and fusions", () => {
  const dis = disassembleBytecode(FIB_HEX);
  assert.equal(dis.bytesLen, 36);
  assert.equal(dis.instructions[0].name, "PUSH0");
  assert.equal(dis.instructions[1].name, "CALLDATALOAD");
  assert.deepEqual(dis.jumpdests, [5, 26]);
  assert.equal(dis.backEdges.length, 1);
  assert.equal(dis.backEdges[0].loopHeaderPc, 5);
  assert.equal(dis.backEdges[0].latchPc, 25);
  // ISZERO + PUSH1 0x1a + JUMPI -> ISZERO_JUMPI fusion; PUSH1 0x05 + JUMP -> JUMP_TO_STATIC_LOCATION
  assert.ok(dis.fusionByPattern.ISZERO_JUMPI >= 1, "expected ISZERO_JUMPI fusion");
  assert.ok(dis.fusionByPattern.JUMP_TO_STATIC_LOCATION >= 1, "expected JUMP_TO_STATIC_LOCATION fusion");
  assert.ok(dis.fusedOpsCollapsed >= 3);
});

test("analyzeBytecode classifies keccak loop and detects Osaka CLZ opcode", () => {
  const analysis = analyzeBytecode(KECCAK_HEX);
  assert.equal(analysis.loopCount, 1);
  assert.equal(analysis.loopProfiles[0].hasKeccak, true);
  assert.equal(analysis.loopProfiles[0].kind, "keccak-loop");
  assert.equal(analysis.bottleneck.primaryRegime, "keccak");

  const clz = disassembleBytecode("0x60011e5f5260205ff3");
  assert.equal(clz.instructions[1].name, "CLZ");
});

test("diffBytecodes produces structured opcode hunks and category deltas", () => {
  const diff = diffBytecodes(FIB_HEX, KECCAK_HEX, "fibonacci", "keccak_loop");
  assert.equal(diff.identical, false);
  assert.ok(diff.summary.added > 0 || diff.summary.removed > 0);
  const keccakDelta = diff.categoryDiff.find((c) => c.category === "keccak");
  assert.equal(keccakDelta.countA, 0);
  assert.equal(keccakDelta.countB, 1);
  assert.equal(keccakDelta.delta, 1);

  const same = diffBytecodes(FIB_HEX, FIB_HEX, "a", "b");
  assert.equal(same.identical, true);
});

test("diffExecutionOutputs detects gas hints, byte mismatch offset, and Solidity revert strings", () => {
  // Error("insufficient balance")
  const errMsg = Buffer.from("insufficient balance", "utf8").toString("hex").padEnd(64, "0");
  const revertHex =
    "0x08c379a0" +
    "0000000000000000000000000000000000000000000000000000000000000020" +
    (20).toString(16).padStart(64, "0") +
    errMsg;
  const decoded = decodeRevertPayload(revertHex);
  assert.equal(decoded.kind, "Error");
  assert.equal(decoded.message, "insufficient balance");

  const panicHex = "0x4e487b71" + (0x11).toString(16).padStart(64, "0");
  const decodedPanic = decodeRevertPayload(panicHex);
  assert.equal(decodedPanic.kind, "Panic");
  assert.match(decodedPanic.message, /overflow/i);

  const diff = diffExecutionOutputs(
    { success: true, gas_used: 45100, output_hex: "0x0000000000000000000000000000000000000000000000000000000000000001" },
    { success: true, gas_used: 43100, output_hex: "0x0000000000000000000000000000000000000000000000000000000000000002" },
  );
  assert.equal(diff.gasMatch, false);
  assert.equal(diff.gasDelta, 2000);
  assert.ok(diff.gasHints.some((h) => h.includes("SLOAD")));
  assert.equal(diff.firstDiffByte, 31);
  assert.equal(diff.wordDiffs.length, 1);
});

test("analyzeWorkloadJson + diffEnginesOnWorkload + detectBenchmarkIssues work end-to-end on real canonical workloads", () => {
  const workloadPath = path.resolve(import.meta.dirname, "../workloads/fibonacci.json");
  const raw = JSON.parse(fs.readFileSync(workloadPath, "utf8"));
  const wa = analyzeWorkloadJson(raw);
  assert.equal(wa.name, "fibonacci");
  assert.equal(wa.contractCount, 1);
  assert.ok(wa.aggregate.dispatchReductionPct > 10);

  const diff = diffEnginesOnWorkload({
    workloadName: "fibonacci",
    workloadAnalysis: wa,
    mode: "warm",
    engineAId: "guillotine-jit",
    engineBId: "revm",
    resultA: { median_ns: 2000, mgas_per_sec: 5000, compile_ns: 45000, jit_compiled: true },
    resultB: { median_ns: 12000, mgas_per_sec: 833 },
  });
  assert.equal(diff.winner, "guillotine-jit");
  assert.equal(diff.speedupAOverB, 6);
  assert.equal(diff.breakevenCalls, 5);
  assert.ok(diff.drivers.length >= 2);

  const suiteDiff = diffEnginePairAcrossSuite({
    modeResults: {
      fibonacci: { "guillotine-jit": { median_ns: 2000 }, revm: { median_ns: 12000 } },
    },
    workloadMetaMap: { fibonacci: { category: "classic", code_bytes: 36 } },
    workloadAnalysisMap: { fibonacci: wa },
    engineAId: "guillotine-jit",
    engineBId: "revm",
    mode: "warm",
  });
  assert.equal(suiteDiff.winsA, 1);
  assert.equal(suiteDiff.geomeanAOverB, 6);

  const issues = detectBenchmarkIssues({
    bareMetalResults: {
      warm: {
        fibonacci: {
          "guillotine": { median_ns: 5000 },
          "guillotine-jit": { median_ns: 6500, jit_compiled: true },
          "kingfisher": { median_ns: 2000 },
        },
      },
      cold: {},
    },
    verification: {
      fibonacci: { all_match: false, discrepancies: [{ mode: "warm", engine: "geth", error: "gas mismatch" }] },
    },
    workloadAnalyses: { fibonacci: wa },
  });
  assert.ok(issues.some((i) => i.category === "parity_mismatch" && i.severity === "critical"));
  assert.ok(issues.some((i) => i.category === "anti_jit_regression"));
  assert.ok(issues.some((i) => i.category === "speed_outlier"));

  const gh = buildGitHubIssueMarkdown({ issue: issues[0], workloadAnalysis: wa, engineDiff: diff });
  assert.match(gh, /Parity failure/);
  assert.match(gh, /Bytecode Anatomy/);

  const prompt = buildAgentDebugPrompt({ workloadName: "fibonacci", workloadAnalysis: wa, engineDiff: diff, issue: issues[0] });
  assert.match(prompt, /Agent Benchmark Debug Brief/);
});
