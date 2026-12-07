// Tests for scripts/guillotine-foundry.mjs. Run: node --test scripts/guillotine-foundry.test.mjs
import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import { findForge, isFoundryVersion, parseArgs, repoRoot } from "./guillotine-foundry.mjs"

const script = join(repoRoot, "scripts", "guillotine-foundry.mjs")
const fixture = join(repoRoot, "tools", "foundry-accel", "fixture")

test("parseArgs separates wrapper flags and tracks the project directory", () => {
  const options = parseArgs(["--no-build", "--project", "demo", "--runs=10000", "--forge", "/x/forge", "--rebuild", "--jit"])
  assert.equal(options.build, false)
  assert.equal(options.rebuild, true)
  assert.equal(options.forge, "/x/forge")
  assert.equal(options.project, "demo")
  assert.deepEqual(options.rest, ["--project", "demo", "--runs=10000", "--jit"])
  assert.equal(parseArgs(["--project=other"]).project, "other")
  assert.throws(() => parseArgs(["--forge"]), /--forge needs a path/)
})

test("isFoundryVersion accepts Foundry and rejects other tools named forge", () => {
  assert.equal(isFoundryVersion("forge Version: 1.5.1-stable\nCommit SHA: b0a9dd9c\n"), true)
  assert.equal(isFoundryVersion("forge 0.2.0 (f625d0f 2024-04-02T00:21:07Z)\n"), true)
  assert.equal(isFoundryVersion("forge 1.31.2\n"), false)
  assert.equal(isFoundryVersion(""), false)
})

test("findForge skips an impostor earlier on PATH and returns null when none is Foundry", () => {
  const dir = mkdtempSync(join(tmpdir(), "guillotine-forge-"))
  try {
    const impostor = join(dir, "forge")
    writeFileSync(impostor, "#!/bin/sh\necho 'forge 1.31.2'\n")
    chmodSync(impostor, 0o755)
    assert.equal(findForge(impostor, { PATH: dir, HOME: dir }), null)
    const real = join(dir, "real-forge")
    writeFileSync(real, "#!/bin/sh\necho 'forge Version: 1.5.1-stable'\n")
    chmodSync(real, 0o755)
    assert.equal(findForge(null, { PATH: dir, HOME: dir, FOUNDRY_FORGE: real }), real)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test("one command runs the sample project: true properties pass, false ones yield counterexamples", () => {
  const dir = mkdtempSync(join(tmpdir(), "guillotine-foundry-"))
  try {
    const json = join(dir, "report.json")
    const result = spawnSync(
      process.execPath,
      [script, "--no-build", "--project", fixture, "--runs", "2000", "--threads", "4", "--json", json],
      { encoding: "utf8", timeout: 1_500_000 },
    )
    assert.equal(result.status, 1, `expected failing properties to exit 1\n${result.stdout}\n${result.stderr}`)
    assert.match(result.stdout, /\[PASS\] testFuzz_AddIsBounded\(uint8,uint8\) \(runs: 2000,/)
    assert.match(result.stdout, /\[FAIL\] testFuzz_FeeStaysBelowCap\(uint256\)/)
    assert.match(result.stdout, /args=\[1000000\]/)
    assert.match(result.stdout, /Result: 6 passed, 3 failed, 1 unsupported \| \d+ execs in \d+\.\d{3}s = \d+ execs\/s/)
    const report = JSON.parse(readFileSync(json, "utf8"))
    assert.equal(report.jit, true)
    assert.equal(report.tests.length, 10)
    const invariant = report.tests.find((t) => t.signature === "invariant_AccountingMatchesDeposits()")
    assert.equal(invariant.status, "fail")
    assert.match(invariant.counterexample, /^2 calls, shrunk from \d+\n.*\.deposit\(1\)\n.*\.withdrawAll\(\)$/)
    assert.ok(report.native_frames > 0 || !["arm64", "x64"].includes(process.arch))

    const passing = spawnSync(process.execPath, [script, "--no-build", "--project", fixture, "--match-contract", "CounterTest"], { encoding: "utf8", timeout: 600_000 })
    assert.equal(passing.status, 0, `${passing.stdout}\n${passing.stderr}`)
    assert.match(passing.stdout, /Result: 6 passed, 0 failed, 0 unsupported/)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test("a project without artifacts exits 2 with a hint", () => {
  const dir = mkdtempSync(join(tmpdir(), "guillotine-empty-"))
  try {
    const result = spawnSync(process.execPath, [script, "--no-build", "--project", dir], { encoding: "utf8", timeout: 600_000 })
    assert.equal(result.status, 2)
    assert.match(result.stderr, /ArtifactsNotFound \(run `forge build` first/)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})
