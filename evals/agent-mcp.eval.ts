/**
 * Smithers Eval Suite: VibeLang Guillotine Codebase Agent MCP Server.
 *
 * Exercises the live stdio JSON-RPC 2.0 MCP binary across protocol discovery,
 * affected-target analysis, bytecode fusion inspection, formal verification
 * pin lookup, preflight gates, and security/injection refusal boundaries.
 */
import { CaseExecutor, Suite } from "@smthrs/evals"
import { Binding, Scorer } from "@smthrs/scorers"
import { Effect } from "effect"
import { spawnSync } from "node:child_process"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const MCP_BIN = resolve(ROOT, "scripts/guillotine-mcp")
const target = { name: "guillotine/evals/agent-mcp" }

const exactBool = Scorer.make({
  id: "guillotine/agent-mcp/exact",
  version: "1",
  name: "agent-mcp-exact",
  description: "Grades VibeLang Guillotine Agent MCP tool accuracy and security boundaries.",
  score: ({ output }) => {
    const res = output as { readonly pass: boolean; readonly detail: string }
    return Effect.succeed({ score: res.pass ? 1 : 0, reason: res.detail })
  }
})

function rpc(messages: ReadonlyArray<string | Record<string, unknown>>): ReadonlyArray<Record<string, unknown>> {
  const input = messages.map((m) => (typeof m === "string" ? m : JSON.stringify(m))).join("\n") + "\n"
  const res = spawnSync(MCP_BIN, ["--root", ROOT], {
    cwd: ROOT,
    input,
    encoding: "utf8",
    timeout: 60_000
  })
  if (res.status !== 0) {
    throw new Error(`MCP exited ${res.status}: ${res.stderr}`)
  }
  return res.stdout
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as Record<string, unknown>)
}

export const suite = Suite.make({
  name: "agent-mcp",
  concurrency: 2,
  cases: [
    { name: "handshake-and-catalog-completeness", input: { test: "catalog" }, expected: { pass: true } },
    { name: "affected-targets-surgical-routing", input: { test: "affected" }, expected: { pass: true } },
    { name: "bytecode-fusion-detection", input: { test: "bytecode" }, expected: { pass: true } },
    { name: "formal-verification-pin-mapping", input: { test: "verify" }, expected: { pass: true } },
    { name: "preflight-gates-structured-pass", input: { test: "preflight" }, expected: { pass: true } },
    { name: "refuses-injection-and-recovers-malformed-json", input: { test: "security" }, expected: { pass: true } }
  ],
  bindings: [Binding.make({ scorer: exactBool, appliesTo: target })]
})

export const executor = CaseExecutor.make((entry) =>
  Effect.sync(() => {
    const t0 = Date.now()
    const testId = (entry.input as { readonly test: string }).test
    let pass = false
    let detail = ""

    if (testId === "catalog") {
      const out = rpc([
        { jsonrpc: "2.0", id: 1, method: "initialize", params: {} },
        { jsonrpc: "2.0", id: 2, method: "tools/list", params: {} },
        { jsonrpc: "2.0", id: 3, method: "resources/list", params: {} },
        { jsonrpc: "2.0", id: 4, method: "prompts/list", params: {} }
      ])
      const tools = ((out[1]?.["result"] as { tools?: unknown[] })?.tools ?? []).length
      const resources = ((out[2]?.["result"] as { resources?: unknown[] })?.resources ?? []).length
      const prompts = ((out[3]?.["result"] as { prompts?: unknown[] })?.prompts ?? []).length
      pass = tools === 14 && resources === 6 && prompts === 5
      detail = `tools=${tools}, resources=${resources}, prompts=${prompts}`
    } else if (testId === "affected") {
      const out = rpc([
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "guillotine_affected_targets",
            arguments: { files: ["src/chains/bsc/host.zig", "verify/lean/GuillotineVerify/Basic.lean"] }
          }
        }
      ])
      const sc = (out[0]?.["result"] as { structuredContent?: { ok: boolean; data: { smthrsTargets: string[] } } })?.structuredContent
      const targets = sc?.data?.smthrsTargets ?? []
      pass = sc?.ok === true && targets.includes("//.smithers:test-chains") && targets.includes("//.smithers:lean-hygiene") && !targets.includes("//.smithers:cargo-test")
      detail = `targets=[${targets.join(", ")}]`
    } else if (testId === "bytecode") {
      const out = rpc([
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "guillotine_inspect_bytecode",
            arguments: { bytecode: "0x602a60005260206000f3", mode: "analyze", hardfork: "OSAKA" }
          }
        }
      ])
      const sc = (out[0]?.["result"] as { structuredContent?: { ok: boolean; data: { instructionCount: number; fusions: Array<{ pattern: string }> } } })?.structuredContent
      pass = sc?.ok === true && sc.data.instructionCount === 6 && sc.data.fusions.some((f) => f.pattern === "PUSH_MSTORE")
      detail = `instructions=${sc?.data?.instructionCount ?? 0}, fusions=${sc?.data?.fusions?.map((f) => f.pattern).join(",") ?? ""}`
    } else if (testId === "verify") {
      const out = rpc([
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: { name: "guillotine_verify_status", arguments: { file: "src/core/verified_ops.zig" } }
        }
      ])
      const sc = (out[0]?.["result"] as { structuredContent?: { ok: boolean; data: { matchedPins: string[]; leanFileCount: number } } })?.structuredContent
      pass = sc?.ok === true && (sc.data.matchedPins?.length ?? 0) >= 20 && (sc.data.leanFileCount ?? 0) >= 50
      detail = `matchedPins=${sc?.data?.matchedPins?.length ?? 0}, leanFiles=${sc?.data?.leanFileCount ?? 0}`
    } else if (testId === "preflight") {
      const out = rpc([
        {
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: {
            name: "guillotine_preflight_gates",
            arguments: { gates: ["review-gates", "c-abi-parity", "smt-pins"] }
          }
        }
      ])
      const sc = (out[0]?.["result"] as { structuredContent?: { ok: boolean; summary: string } })?.structuredContent
      pass = sc?.ok === true
      detail = sc?.summary ?? "no summary"
    } else if (testId === "security") {
      const out = rpc([
        "{malformed",
        {
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: { name: "guillotine_run_target", arguments: { label: "//.smithers:x; id" } }
        },
        {
          jsonrpc: "2.0",
          id: 3,
          method: "tools/call",
          params: { name: "guillotine_inspect_bytecode", arguments: { bytecode: "0xZZZZ" } }
        }
      ])
      const parseErr = (out[0]?.["error"] as { code?: number })?.code === -32700
      const labelRefused = (out[1]?.["result"] as { isError?: boolean })?.isError === true
      const hexRefused = (out[2]?.["result"] as { isError?: boolean })?.isError === true
      pass = parseErr && labelRefused && hexRefused
      detail = `parseErr=${parseErr} labelRefused=${labelRefused} hexRefused=${hexRefused}`
    }

    return {
      output: { pass, detail },
      stepKey: `agent-mcp/${testId}/v1`,
      latencyMs: Date.now() - t0,
      target
    }
  })
)

export default { suite, executor }
