// Smithers flow: output check, then randomized sessions one after another, then
// the verdict. Every step is a plain process; no step calls a model.
import { Action, Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import * as Schema from "effect/Schema"

export class StepFailed extends Schema.TaggedError<StepFailed>()("reuse-breakeven/StepFailed", {
  step: Schema.String,
  reason: Schema.String
}) {}

const paths = {
  runner: Schema.String,
  corpus: Schema.String,
  work: Schema.String
}

/** Both engines and revm run every contract once; nothing is timed. */
export const Check = Action.make("reuse-breakeven/Check", {
  payload: { ...paths, revm: Schema.String },
  success: Schema.String,
  error: StepFailed
})

/** One process, one seed. `after` is the previous step's result: it orders them. */
export const Session = Action.make("reuse-breakeven/Session", {
  payload: { ...paths, index: Schema.Number, seed: Schema.Number, cpu: Schema.Number, after: Schema.String },
  success: Schema.String,
  error: StepFailed
})

export const Analyze = Action.make("reuse-breakeven/Analyze", {
  payload: { work: Schema.String, after: Schema.String },
  success: Schema.String,
  error: StepFailed
})

export const ReuseBreakeven = Flow.make("reuse-breakeven", {
  payload: { ...paths, revm: Schema.String, cpu: Schema.Number, seeds: Schema.Array(Schema.Number) },
  success: Schema.String,
  error: StepFailed,
  body: Node.capture(
    { check: Check.name, session: Session.name, analyze: Analyze.name, implementationVersion: "v1" },
    ({ runner, corpus, work, revm, cpu, seeds }) => {
      // Sessions must never overlap: two would share caches and memory bandwidth.
      const next = (index: number) =>
        Node.capture(
          { runner, corpus, work, cpu, seeds, index, implementationVersion: "v1" },
          (after: any): any =>
            index === seeds.length
              ? Analyze.call({ work, after })
              : Session.call({ runner, corpus, work, cpu, index: index + 1, seed: seeds[index]!, after }).pipe(
                Node.bindPlanned(next(index + 1))
              )
        )
      return Check.call({ runner, corpus, work, revm }).pipe(Node.bindPlanned(next(0)))
    }
  )
})
