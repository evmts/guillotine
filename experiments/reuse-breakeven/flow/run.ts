// node flow/run.ts --runner BIN --revm BIN --corpus corpus.json --work DIR [--cpu 3] [--seeds 1,2,3,4,5]
import * as NodeCrypto from "@effect/platform-node/NodeCrypto"
import { FlowEngine } from "@smthrs/engine"
import { Interpreter } from "@smthrs/flow"
import * as Effect from "effect/Effect"
import * as Layer from "effect/Layer"
import { spawn } from "node:child_process"
import { createWriteStream, mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { parseArgs } from "node:util"
import { Analyze, Check, ReuseBreakeven, Session, StepFailed } from "./flow.ts"

const here = dirname(fileURLToPath(import.meta.url))

/** Runs a program with stdout in `file`, which appears only if it exits 0. */
function toFile(step: string, file: string, program: string, args: string[]): Promise<string> {
  return new Promise((done, fail) => {
    const refuse = (reason: string) => fail(new StepFailed({ step, reason }))
    const out = createWriteStream(`${file}.partial`)
    const child = spawn(program, args, { stdio: ["ignore", "pipe", "pipe"] })
    let stderr = ""
    child.stderr.on("data", (chunk) => { stderr = (stderr + chunk).slice(-2000) })
    child.stdout.pipe(out)
    child.on("error", (error) => refuse(error.message))
    let code: number | null = null
    child.on("exit", (status) => { code = status })
    out.on("error", (error) => refuse(error.message))
    out.on("finish", () => {
      const settle = () => {
        if (code !== 0) return refuse(`exit ${code}: ${stderr.trim()}`)
        renameSync(`${file}.partial`, file)
        done(file)
      }
      child.exitCode === null && child.signalCode === null ? child.on("exit", () => setImmediate(settle)) : settle()
    })
  })
}

const step = (name: string, work: () => Promise<string>) =>
  Effect.tryPromise({
    try: work,
    catch: (error) => error instanceof StepFailed ? error : new StepFailed({ step: name, reason: String(error) })
  })

async function check(p: { runner: string; revm: string; corpus: string; work: string }): Promise<string> {
  mkdirSync(join(p.work, "sessions"), { recursive: true })
  if (readdirSync(join(p.work, "sessions")).length > 0) {
    throw new StepFailed({ step: "check", reason: `${p.work}/sessions is not empty; use a new --work directory` })
  }
  const file = await toFile("check", join(p.work, "check.jsonl"), p.runner, ["check", "--corpus", p.corpus])
  mkdirSync(join(p.work, "revm"), { recursive: true })
  const lines: string[] = []
  for (const [index, workload] of JSON.parse(readFileSync(p.corpus, "utf8")).entries()) {
    const input = join(p.work, "revm", `${index}.json`)
    writeFileSync(input, JSON.stringify(workload))
    const output = await toFile("revm", join(p.work, "revm", `${index}.out`), p.revm, [
      "--workload", input, "--engine", "revm", "--mode", "warm", "--warmup", "1",
      "--min-samples", "1", "--max-samples", "1", "--target-ms", "1"
    ])
    lines.push(readFileSync(output, "utf8").trim())
  }
  writeFileSync(join(p.work, "revm.jsonl"), lines.join("\n") + "\n")
  return file
}

export const implementations = Layer.mergeAll(
  Check.toLayer((p) => step("check", () => check(p))),
  Session.toLayer((p) =>
    step(`session ${p.index}`, () =>
      toFile(`session ${p.index}`, join(p.work, "sessions", `session-${p.index}.jsonl`), "taskset", [
        "-c", String(p.cpu), p.runner, "measure", "--corpus", p.corpus, "--seed", String(p.seed)
      ]))
  ),
  Analyze.toLayer((p) =>
    step("analyze", async () => {
      const report = await toFile("analyze", join(p.work, "summary.json"), "python3", [
        join(here, "../scripts/analyze.py"), "--sessions", join(p.work, "sessions"),
        "--check", join(p.work, "check.jsonl"), "--revm", join(p.work, "revm.jsonl"),
        "--out", join(p.work, "results.json")
      ])
      return readFileSync(report, "utf8")
    })
  )
)

/** The flow on the in-memory engine with the given step implementations. */
export const execute = (
  payload: { runner: string; revm: string; corpus: string; work: string; cpu: number; seeds: number[] },
  layer: any = implementations
): Promise<string> =>
  Effect.runPromise(
    ReuseBreakeven.execute(payload, { executionId: `reuse-breakeven-${payload.work}` }).pipe(
      Effect.provide(
        Interpreter.layerWithImplementations(ReuseBreakeven, layer).pipe(
          Layer.provideMerge(FlowEngine.layerMemory),
          Layer.provideMerge(NodeCrypto.layer)
        )
      )
    ) as Effect.Effect<string>
  )

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const { values } = parseArgs({
    options: {
      runner: { type: "string" }, revm: { type: "string" }, corpus: { type: "string" }, work: { type: "string" },
      cpu: { type: "string", default: "3" }, seeds: { type: "string", default: "101,202,303,404,505" }
    }
  })
  const { runner, revm, corpus, work } = values
  if (!runner || !revm || !corpus || !work) throw new Error("--runner, --revm, --corpus and --work are required")
  console.log(await execute({
    runner: resolve(runner), revm: resolve(revm), corpus: resolve(corpus), work: resolve(work),
    cpu: Number(values.cpu), seeds: values.seeds.split(",").map(Number)
  }))
}
