/**
 * Smithers Eval Suite: Bazel-Like Incremental Target Graph & Caching Integrity.
 *
 * Verifies SDKROOT cache-buster neutralization (`cacheable: true`), surgical
 * blast-radius decoupling (`rdeps`), sharded opcode targets, and warm cache hits.
 */
import { CaseExecutor, Suite } from "@smthrs/evals"
import { Binding, Scorer } from "@smthrs/scorers"
import { Effect } from "effect"
import { execFileSync } from "node:child_process"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const target = { name: "guillotine/evals/incremental-graph" }

const exactBool = Scorer.make({
  id: "guillotine/incremental-graph/exact",
  version: "1",
  name: "incremental-graph-exact",
  description: "Verifies target cacheability, minimal rdeps isolation, and sharded suites.",
  score: ({ output }) => {
    const res = output as { readonly pass: boolean; readonly detail: string }
    return Effect.succeed({ score: res.pass ? 1 : 0, reason: res.detail })
  }
})

function smthrsJson(args: ReadonlyArray<string>): unknown {
  const stdout = execFileSync("scripts/smthrs", [...args, "--format", "json"], {
    cwd: ROOT,
    encoding: "utf8",
    timeout: 90_000,
    stdio: ["ignore", "pipe", "pipe"]
  })
  return JSON.parse(stdout) as unknown
}

export const suite = Suite.make({
  name: "incremental-graph",
  concurrency: 1,
  cases: [
    { name: "targets-are-cacheable-without-sdkroot-poisoning", input: { check: "cacheable" }, expected: { pass: true } },
    { name: "zig-core-decoupled-from-lean-cabi-rust-wiki", input: { check: "decoupled" }, expected: { pass: true } },
    { name: "opcode-suite-sharded-five-ways", input: { check: "sharded" }, expected: { pass: true } },
    { name: "chains-memory-review-vibe-mcp-targets-present", input: { check: "targets" }, expected: { pass: true } },
    { name: "warm-cache-hit-on-unchanged-target", input: { check: "warm-hit" }, expected: { pass: true } }
  ],
  bindings: [Binding.make({ scorer: exactBool, appliesTo: target })]
})

export const executor = CaseExecutor.make((entry) =>
  Effect.sync(() => {
    const t0 = Date.now()
    const check = (entry.input as { readonly check: string }).check
    let pass = false
    let detail = ""

    if (check === "cacheable") {
      const explain = smthrsJson(["explain", "//.smithers:wiki-check"]) as {
        readonly cache?: { readonly cacheable?: boolean }
      }
      pass = explain.cache?.cacheable === true
      detail = `wiki-check cacheable=${String(explain.cache?.cacheable)}`
    } else if (check === "decoupled") {
      const q = smthrsJson(["query", "rdeps(//.smithers:zig-core-sources)"]) as {
        readonly dependents?: ReadonlyArray<string>
      }
      const deps = new Set(q.dependents ?? [])
      const forbidden = [
        "//.smithers:lean-hygiene",
        "//.smithers:c-abi-parity",
        "//.smithers:cargo-test",
        "//.smithers:wiki-check",
        "//.smithers:test-foundry-link"
      ]
      const leaked = forbidden.filter((f) => deps.has(f))
      pass = leaked.length === 0
      detail = leaked.length === 0 ? `cleanly decoupled (${deps.size} core dependents)` : `leaked: ${leaked.join(", ")}`
    } else if (check === "sharded") {
      const listed = smthrsJson(["targets"]) as { readonly targets?: ReadonlyArray<{ readonly label: string }> }
      const labels = new Set((listed.targets ?? []).map((t) => t.label))
      const shards = [
        "//.smithers:test-opcodes-core",
        "//.smithers:test-opcodes-stack-system",
        "//.smithers:test-opcodes-forks",
        "//.smithers:test-opcodes-gas",
        "//.smithers:test-opcodes-regressions",
        "//.smithers:opcodes-sharded"
      ]
      const missing = shards.filter((s) => !labels.has(s))
      pass = missing.length === 0
      detail = missing.length === 0 ? "all 5 opcode shards + suite registered" : `missing: ${missing.join(", ")}`
    } else if (check === "targets") {
      const listed = smthrsJson(["targets"]) as { readonly targets?: ReadonlyArray<{ readonly label: string }> }
      const labels = new Set((listed.targets ?? []).map((t) => t.label))
      const required = [
        "//.smithers:test-chains",
        "//.smithers:memory-audit",
        "//.smithers:test-inventory",
        "//.smithers:fast-check",
        "//.smithers:review-gates",
        "//.smithers:vibelang-check",
        "//.smithers:test-mcp",
        "//evals:smthrs-evals"
      ]
      const missing = required.filter((r) => !labels.has(r))
      pass = missing.length === 0
      detail = missing.length === 0 ? `all ${required.length} high-value targets registered` : `missing: ${missing.join(", ")}`
    } else if (check === "warm-hit") {
      // Run once to populate, then assert second run hits local cache
      smthrsJson(["test", "//.smithers:wiki-check"])
      const second = smthrsJson(["test", "//.smithers:wiki-check"]) as {
        readonly ok?: boolean
        readonly counts?: { readonly hit?: number; readonly ran?: number }
      }
      pass = second.ok === true && (second.counts?.hit ?? 0) >= 2 && (second.counts?.ran ?? 1) === 0
      detail = `ok=${String(second.ok)} hit=${second.counts?.hit ?? 0} ran=${second.counts?.ran ?? -1}`
    }

    return {
      output: { pass, detail },
      stepKey: `incremental-graph/${check}/v1`,
      latencyMs: Date.now() - t0,
      target
    }
  })
)

export default { suite, executor }
