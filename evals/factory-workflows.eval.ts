/**
 * Smithers Eval Suite: VibeLang Workflow Library & Factory Projection Integrity.
 *
 * Run via:
 *   scripts/smthrs eval run factory-workflows
 *   scripts/smthrs eval compare <run-id> --mean 1 --min 1
 */
import { CaseExecutor, Suite } from "@smthrs/evals"
import { Binding, Scorer } from "@smthrs/scorers"
import { Effect } from "effect"
import { execFileSync } from "node:child_process"
import { readdirSync, readFileSync } from "node:fs"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const target = { name: "guillotine/evals/factory-workflows" }

const exactBool = Scorer.make({
  id: "guillotine/factory-workflows/exact",
  version: "1",
  name: "factory-workflows-exact",
  description: "Checks that each VibeLang factory workflow and projection invariant passes.",
  score: ({ output }) => {
    const res = output as { readonly pass: boolean; readonly detail: string }
    return Effect.succeed({ score: res.pass ? 1 : 0, reason: res.detail })
  }
})

function run(bin: string, args: ReadonlyArray<string>): { ok: boolean; out: string } {
  try {
    const out = execFileSync(bin, [...args], {
      cwd: ROOT,
      encoding: "utf8",
      timeout: 60_000,
      stdio: ["ignore", "pipe", "pipe"]
    })
    return { ok: true, out }
  } catch (err: unknown) {
    const e = err as { stdout?: string; stderr?: string; message?: string }
    return { ok: false, out: `${e.stdout ?? ""}\n${e.stderr ?? e.message ?? ""}`.trim() }
  }
}

export const suite = Suite.make({
  name: "factory-workflows",
  concurrency: 2,
  cases: [
    { name: "vibelang-workflow-catalog-complete", input: { check: "vibe-catalog" }, expected: { pass: true } },
    { name: "vibelang-compiler-and-dist-parity", input: { check: "vibe-check" }, expected: { pass: true } },
    { name: "factory-projection-drift-free", input: { check: "factory-check" }, expected: { pass: true } },
    { name: "factory-json-person-only-policy", input: { check: "factory-policy" }, expected: { pass: true } },
    { name: "home-json-prose-and-audiences", input: { check: "home-hygiene" }, expected: { pass: true } }
  ],
  bindings: [Binding.make({ scorer: exactBool, appliesTo: target })]
})

export const executor = CaseExecutor.make((entry) =>
  Effect.sync(() => {
    const t0 = Date.now()
    const check = (entry.input as { readonly check: string }).check
    let pass = false
    let detail = ""

    if (check === "vibe-catalog") {
      const files = readdirSync(resolve(ROOT, ".smithers/workflows"))
      const vibe = files.filter((f) => f.endsWith(".vibe"))
      const legacyTs = files.filter((f) => f.endsWith(".ts") && !f.endsWith(".d.ts") && !f.includes(".test."))
      pass = vibe.length >= 13 && legacyTs.length === 0
      detail = `vibeWorkflows=${vibe.length}, legacyTs=${legacyTs.length}`
    } else if (check === "vibe-check") {
      const r = run("node", [".smithers/vibelang/check-vibe.mjs", "--check"])
      pass = r.ok
      detail = r.out.split("\n").at(-1) ?? "ok"
    } else if (check === "factory-check") {
      const r = run("scripts/smthrs", ["target", "//.smithers:factory-check"])
      pass = r.ok
      detail = r.ok ? "factory-check passed" : r.out.slice(0, 300)
    } else if (check === "factory-policy") {
      const f = JSON.parse(readFileSync(resolve(ROOT, ".smithers/factory.json"), "utf8")) as {
        apiVersion?: number
        flows?: ReadonlyArray<unknown>
        contributes?: { triggers?: ReadonlyArray<unknown> }
        policy?: { approvals?: { approve?: string; merge?: string } }
      }
      const flows = f.flows?.length ?? 0
      const triggers = f.contributes?.triggers?.length ?? 0
      const personOnly = f.policy?.approvals?.approve === "person" && f.policy?.approvals?.merge === "person"
      pass = f.apiVersion === 1 && flows >= 15 && triggers >= 20 && personOnly
      detail = `apiVersion=${f.apiVersion} flows=${flows} triggers=${triggers} personOnly=${personOnly}`
    } else if (check === "home-hygiene") {
      const r = run("node", ["--test", ".smithers/tests/factory-projection.test.mjs"])
      pass = r.ok
      detail = r.ok ? "factory-projection.test.mjs passed" : r.out.slice(0, 300)
    }

    return {
      output: { pass, detail },
      stepKey: `factory-workflows/${check}/v1`,
      latencyMs: Date.now() - t0,
      target
    }
  })
)

export default { suite, executor }
