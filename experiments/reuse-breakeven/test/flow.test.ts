import * as Effect from "effect/Effect"
import * as Layer from "effect/Layer"
import assert from "node:assert/strict"
import { existsSync, mkdtempSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"
import { Analyze, Check, Session, StepFailed } from "../flow/flow.ts"
import { execute } from "../flow/run.ts"

const payload = (work: string) => ({ runner: "r", revm: "v", corpus: "c", work, cpu: 0, seeds: [7, 8, 9] })

test("sessions run one at a time, in order, between the check and the analysis", async () => {
  const log: string[] = []
  let running = 0
  const record = (name: string) =>
    Effect.promise(async () => {
      assert.equal(running++, 0, "two steps overlapped")
      await new Promise((done) => setTimeout(done, 5))
      running--
      log.push(name)
      return name
    })
  const result = await execute(payload("order"), Layer.mergeAll(
    Check.toLayer(() => record("check")),
    Session.toLayer((p) => record(`session ${p.index} seed ${p.seed}`)),
    Analyze.toLayer(() => record("analyze"))
  ))
  assert.equal(result, "analyze")
  assert.deepEqual(log, ["check", "session 1 seed 7", "session 2 seed 8", "session 3 seed 9", "analyze"])
})

test("a failed session stops the flow before the analysis", async () => {
  let analyzed = false
  await assert.rejects(execute(payload("fail"), Layer.mergeAll(
    Check.toLayer(() => Effect.succeed("check")),
    Session.toLayer((p) =>
      p.index === 2 ? Effect.fail(new StepFailed({ step: "session 2", reason: "exit 1" })) : Effect.succeed("ok")
    ),
    Analyze.toLayer(() => Effect.sync(() => { analyzed = true; return "" }))
  )), { step: "session 2", reason: "exit 1" })
  assert.equal(analyzed, false)
})

test("a runner that fails leaves no check file for the analysis to read", async () => {
  const work = mkdtempSync(join(tmpdir(), "reuse-breakeven-"))
  writeFileSync(join(work, "corpus.json"), "[]")
  // `python3 check --corpus ...` exits 2: there is no script called `check`.
  await assert.rejects(
    execute({ ...payload(work), runner: "python3", corpus: join(work, "corpus.json") }),
    (error: StepFailed) => error.step === "check" && error.reason.startsWith("exit 2")
  )
  assert.equal(existsSync(join(work, "check.jsonl.partial")), true)
  assert.equal(existsSync(join(work, "check.jsonl")), false)
})
