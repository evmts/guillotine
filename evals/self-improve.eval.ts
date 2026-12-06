/**
 * Smithers Eval Suite: Self-Improving Factory Meta-Loop.
 *
 * Evaluates Guillotine's VibeLang self-improving factory analyzer on both the
 * live repository (high score, zero secret leaks, deterministic schema) and a
 * synthetic degraded workspace (detects regressions & ranks P0 fixes first).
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
const CLI = resolve(ROOT, ".smithers/vibelang/compiled/self-improve-cli.js")
const target = { name: "guillotine/evals/self-improve" }

const exactBool = Scorer.make({
  id: "guillotine/self-improve/exact",
  version: "1",
  name: "self-improve-exact",
  description: "Verifies live factory health scoring, secret redaction, and degraded-repo P0 detection.",
  score: ({ output }) => {
    const res = output as { readonly pass: boolean; readonly detail: string }
    return Effect.succeed({ score: res.pass ? 1 : 0, reason: res.detail })
  }
})

function runCli(args: ReadonlyArray<string>): { exitCode: number; stdout: string; stderr: string } {
  try {
    const stdout = execFileSync("node", [CLI, ...args], {
      cwd: ROOT,
      encoding: "utf8",
      timeout: 60_000,
      stdio: ["ignore", "pipe", "pipe"]
    })
    return { exitCode: 0, stdout, stderr: "" }
  } catch (err: unknown) {
    const e = err as { status?: number; stdout?: string; stderr?: string }
    return { exitCode: e.status ?? 1, stdout: String(e.stdout ?? ""), stderr: String(e.stderr ?? "") }
  }
}

function seed(root: string, rel: string, text: string): void {
  const full = join(root, rel)
  mkdirSync(dirname(full), { recursive: true })
  writeFileSync(full, text, "utf8")
}

export const suite = Suite.make({
  name: "self-improve",
  concurrency: 1,
  cases: [
    { name: "live-factory-health-meets-gold-bar", input: { mode: "live-score" }, expected: { pass: true } },
    { name: "live-report-contains-zero-secrets-or-host-paths", input: { mode: "no-leaks" }, expected: { pass: true } },
    { name: "degraded-workspace-triggers-p0-proposals", input: { mode: "degraded" }, expected: { pass: true } },
    { name: "check-mode-exits-zero-on-healthy-and-one-on-degraded", input: { mode: "check-gate" }, expected: { pass: true } }
  ],
  bindings: [Binding.make({ scorer: exactBool, appliesTo: target })]
})

export const executor = CaseExecutor.make((entry) =>
  Effect.sync(() => {
    const t0 = Date.now()
    const mode = (entry.input as { readonly mode: string }).mode
    let pass = false
    let detail = ""

    if (mode === "live-score" || mode === "no-leaks") {
      const r = runCli(["--root", ROOT, "--json"])
      const doc = JSON.parse(r.stdout) as {
        schemaVersion: string
        factoryHealthScore: number
        metrics: {
          vibeWorkflowCount: number
          tsWorkflowCount: number
          smthrsEvalSuites: number
          smthrsEvalBaselines: number
          mcpToolCount: number
          reviewGatePassed: boolean
          sdkrootCacheBusterFixed: boolean
        }
      }
      if (mode === "live-score") {
        pass =
          r.exitCode === 0 &&
          doc.schemaVersion === "guillotine-factory-self-improve.v1" &&
          doc.factoryHealthScore >= 95 &&
          doc.metrics.vibeWorkflowCount >= 13 &&
          doc.metrics.tsWorkflowCount === 0 &&
          doc.metrics.mcpToolCount === 14 &&
          doc.metrics.reviewGatePassed === true &&
          doc.metrics.sdkrootCacheBusterFixed === true
        detail = `score=${doc.factoryHealthScore}/100, workflows=${doc.metrics.vibeWorkflowCount}.vibe, evals=${doc.metrics.smthrsEvalSuites}/${doc.metrics.smthrsEvalBaselines}, mcp=${doc.metrics.mcpToolCount}`
      } else {
        const leakRe = /(ghp_[A-Za-z0-9]{20,}|smat_[A-Za-z0-9_-]{12,}|sk-[A-Za-z0-9]{20,}|\/Users\/[A-Za-z0-9_.-]+\/)/
        pass = r.exitCode === 0 && !leakRe.test(r.stdout)
        detail = pass ? "zero secret or host path leaks" : "detected secret/host path leak in JSON output"
      }
    } else {
      const tmp = mkdtempSync(join(tmpdir(), "guillotine-self-improve-eval-"))
      try {
        seed(tmp, "scripts/smthrs", "SDKROOT=$(xcrun --show-sdk-path)\nexport SDKROOT\n")
        seed(tmp, ".smithers/workflows/legacy.ts", "export default {}\n")
        seed(tmp, "scripts/check-review-gates.py", "import sys; sys.exit(1)\n")

        if (mode === "degraded") {
          const r = runCli(["--root", tmp, "--json"])
          const doc = JSON.parse(r.stdout) as {
            factoryHealthScore: number
            proposals: ReadonlyArray<{ id: string; priority: string }>
          }
          const ids = new Set(doc.proposals.map((p) => p.id))
          pass =
            r.exitCode === 0 &&
            doc.factoryHealthScore < 40 &&
            ids.has("fix-sdkroot-cache-buster") &&
            ids.has("complete-smthrs-eval-baselines") &&
            doc.proposals[0]?.priority === "P0"
          detail = `degradedScore=${doc.factoryHealthScore}, top=${doc.proposals[0]?.id ?? "none"} (${doc.proposals[0]?.priority ?? "?"})`
        } else if (mode === "check-gate") {
          const healthy = runCli(["--root", ROOT, "--check"])
          const degraded = runCli(["--root", tmp, "--check"])
          pass = healthy.exitCode === 0 && degraded.exitCode === 1
          detail = `healthyExit=${healthy.exitCode}, degradedExit=${degraded.exitCode}`
        }
      } finally {
        rmSync(tmp, { recursive: true, force: true })
      }
    }

    return {
      output: { pass, detail },
      stepKey: `self-improve/${mode}/v1`,
      latencyMs: Date.now() - t0,
      target
    }
  })
)

export default { suite, executor }
