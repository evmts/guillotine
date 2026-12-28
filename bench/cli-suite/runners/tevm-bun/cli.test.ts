import { afterAll, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const dir = mkdtempSync(join(tmpdir(), "tevm-bun-cli-"));
const workload = join(dir, "workload.json");
const caller = "0x1000000000000000000000000000000000000001";
const contract = "0x2000000000000000000000000000000000000002";

// The contract returns the 32-byte word 0x2a.
writeFileSync(workload, JSON.stringify({
  name: "return-word",
  accounts: [
    { address: caller, balance: "0x56bc75e2d63100000", nonce: 0, code: "0x", storage: [] },
    { address: contract, balance: "0x0", nonce: 1, code: "0x602a60005260206000f3", storage: [] },
  ],
  tx: {
    caller,
    to: contract,
    value: "0x0",
    input: "0x",
    gas_limit: "0xf4240",
    gas_price: "0x77359400",
  },
}));

afterAll(() => rmSync(dir, { recursive: true, force: true }));

function run(...args: string[]) {
  const result = Bun.spawnSync([process.execPath, join(import.meta.dir, "cli.ts"), ...args]);
  return {
    exitCode: result.exitCode,
    stdout: result.stdout.toString(),
    stderr: result.stderr.toString(),
  };
}

for (const value of ["0", "-1", "abc", "1e3", "10abc", undefined]) {
  test(`rejects --internal-runs ${value ?? "without a value"}`, () => {
    const result = run("--workload", workload, "--internal-runs", ...(value === undefined ? [] : [value]));
    expect(result.exitCode).not.toBe(0);
    expect(result.stderr).toContain("--internal-runs must be a positive integer");
    expect(result.stdout).toBe("");
  });
}

for (const args of [[], ["--workload"]]) {
  test(`requires a workload path: ${args.join(" ") || "no arguments"}`, () => {
    const result = run(...args);
    expect(result.exitCode).not.toBe(0);
    expect(result.stderr).toContain("--workload <path> is required");
    expect(result.stdout).toBe("");
  });
}

test("--measure-startup does not need a workload", () => {
  const result = run("--measure-startup");
  expect(result.exitCode).toBe(0);
  expect(JSON.parse(result.stdout).startup_only).toBe(true);
});

for (const runs of [1, 3]) {
  test(`measures ${runs} internal run(s)`, () => {
    const result = run("--workload", workload, "--internal-runs", String(runs));
    expect(result.exitCode).toBe(0);
    const report = JSON.parse(result.stdout);
    const word = Buffer.from("2a".padStart(64, "0"), "hex");
    expect(report.success).toBe(true);
    expect(report.internal_runs).toBe(runs);
    expect(report.output_sha256).toBe(createHash("sha256").update(word).digest("hex"));
    expect(Number.isFinite(report.exec_per_run_ns)).toBe(true);
    expect(report.exec_total_ns).toBeGreaterThan(0);
  });
}
