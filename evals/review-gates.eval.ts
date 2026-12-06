/**
 * Smithers Eval Suite: Deterministic Review-Gate Precision & Recall.
 *
 * Proves every deterministic review gate passes cleanly on live main (0 false
 * positives) and deterministically catches planted violations (100% recall).
 */
import { CaseExecutor, Suite } from "@smthrs/evals"
import { Binding, Scorer } from "@smthrs/scorers"
import { Effect } from "effect"
import { execFileSync } from "node:child_process"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { dirname, join, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const SCRIPT = resolve(ROOT, "scripts/check-review-gates.py")
const target = { name: "guillotine/evals/review-gates" }

const exactBool = Scorer.make({
  id: "guillotine/review-gates/exact",
  version: "1",
  name: "review-gates-exact",
  description: "Verifies 0 false positives on main and 100% recall on planted negative proofs.",
  score: ({ output }) => {
    const res = output as { readonly pass: boolean; readonly detail: string }
    return Effect.succeed({ score: res.pass ? 1 : 0, reason: res.detail })
  }
})

function writeFixture(root: string, rel: string, text: string): void {
  const full = join(root, rel)
  mkdirSync(dirname(full), { recursive: true })
  writeFileSync(full, text, "utf8")
}

function runGate(targetRoot: string): { exitCode: number; output: string } {
  try {
    const stdout = execFileSync("python3", [SCRIPT, "--root", targetRoot, "--stats"], {
      cwd: ROOT,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"]
    })
    return { exitCode: 0, output: stdout }
  } catch (err: unknown) {
    const e = err as { status?: number; stdout?: string; stderr?: string }
    return { exitCode: e.status ?? 1, output: `${e.stdout ?? ""}\n${e.stderr ?? ""}` }
  }
}

export const suite = Suite.make({
  name: "review-gates",
  concurrency: 2,
  cases: [
    { name: "live-repo-zero-false-positives", input: { mode: "live" }, expected: { pass: true } },
    { name: "catches-fuzz-testing-allocator", input: { mode: "neg-fuzz" }, expected: { pass: true } },
    { name: "catches-chain-missing-readme-and-stub", input: { mode: "neg-chain" }, expected: { pass: true } },
    { name: "catches-ci-secret-leak-and-sdkroot", input: { mode: "neg-ci" }, expected: { pass: true } },
    { name: "catches-vibe-non-quickjs-import", input: { mode: "neg-vibe" }, expected: { pass: true } },
    { name: "catches-missing-eval-baseline", input: { mode: "neg-eval" }, expected: { pass: true } }
  ],
  bindings: [Binding.make({ scorer: exactBool, appliesTo: target })]
})

export const executor = CaseExecutor.make((entry) =>
  Effect.sync(() => {
    const t0 = Date.now()
    const mode = (entry.input as { readonly mode: string }).mode
    let pass = false
    let detail = ""

    if (mode === "live") {
      const r = runGate(ROOT)
      pass = r.exitCode === 0
      detail = r.output.trim().split("\n").at(-1) ?? "ok"
    } else {
      const tmp = mkdtempSync(join(tmpdir(), "guillotine-review-eval-"))
      try {
        // Seed minimal valid audit script so only the planted bug triggers
        writeFixture(tmp, "scripts/audit-handler-asm.py", "# ok\n")
        if (mode === "neg-fuzz") {
          writeFixture(tmp, "test/fuzz/bad_fuzz.zig", "pub fn fuzzX(b: []const u8) !void { _ = b; _ = std.testing.allocator; }\n")
          const r = runGate(tmp)
          pass = r.exitCode === 1 && r.output.includes("fuzz_alloc.get()")
          detail = `exit=${r.exitCode}, detectedFuzzAlloc=${r.output.includes("fuzz_alloc.get()")}`
        } else if (mode === "neg-chain") {
          writeFixture(tmp, "src/chains/badchain/mod.zig", "pub fn f() !void { return error.NotImplemented; }\n")
          const r = runGate(tmp)
          pass = r.exitCode === 1 && r.output.includes("missing required README.md") && r.output.includes("error.NotImplemented")
          detail = `exit=${r.exitCode}, caughtChainViolation=${pass}`
        } else if (mode === "neg-ci") {
          writeFixture(tmp, ".github/workflows/pr.yml", "on:\n  pull_request:\nenv:\n  SMITHERS_CACHE_WRITE_TOKEN: ${{ secrets.SMITHERS_CACHE_WRITE_TOKEN }}\njobs:\n  j:\n    steps:\n      - uses: actions/checkout@v7\n")
          writeFixture(tmp, "scripts/smthrs", "SDKROOT=$(xcrun --show-sdk-path)\nexport SDKROOT\n")
          const r = runGate(tmp)
          pass = r.exitCode === 1 && r.output.includes("SMITHERS_CACHE_WRITE_TOKEN") && r.output.includes("scripts/smthrs")
          detail = `exit=${r.exitCode}, caughtCiAndSdkroot=${pass}`
        } else if (mode === "neg-vibe") {
          writeFixture(tmp, ".smithers/workflows/leak.vibe", 'import fs from "node:fs"\nimport { Flow } from "@smthrs/flow"\nexport default Flow.make("leak", { description: "x" })\n')
          const r = runGate(tmp)
          pass = r.exitCode === 1 && r.output.includes("non-QuickJS workflow import")
          detail = `exit=${r.exitCode}, caughtQuickJsLeak=${pass}`
        } else if (mode === "neg-eval") {
          writeFixture(tmp, "evals/orphan.eval.ts", "export default {}\n")
          const r = runGate(tmp)
          pass = r.exitCode === 1 && r.output.includes("orphan.baseline.json")
          detail = `exit=${r.exitCode}, caughtMissingBaseline=${pass}`
        }
      } finally {
        rmSync(tmp, { recursive: true, force: true })
      }
    }

    return {
      output: { pass, detail },
      stepKey: `review-gates/${mode}/v1`,
      latencyMs: Date.now() - t0,
      target
    }
  })
)

export default { suite, executor }
