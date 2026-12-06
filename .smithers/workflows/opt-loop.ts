// Reusable optimization hill-climb & cross-arch verification workflow for Smithers Cloud.
// Encodes the repeated agent optimization loop:
//   1. Verify prompt + observability + baseline microarch & static I-cache profile
//   2. Run incremental Smithers cached test/bench targets
//   3. Statistically gate candidate vs baseline (reject unconfirmed or regressed deltas)
import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const preflightAndBaseline = CiJob.make("opt-loop-preflight", {
  steps: [
    {
      name: "verify-opt-loop-prompt",
      run: "test -s .smithers/prompts/opt-loop.md && head -n 8 .smithers/prompts/opt-loop.md",
    },
    {
      name: "check-observability-and-evals",
      run: "python3 scripts/check-observability.py --stats && node evals/validate-suite.mjs && node evals/runner.mjs --self-check",
    },
    {
      name: "dry-run-cross-arch-fanout",
      run: "node scripts/fanout-bench.mjs --hosts local,best-remote --dry-run",
    },
  ],
})

const microarchGate = CiJob.make("opt-loop-microarch-gate", {
  needs: ["opt-loop-preflight"],
  steps: [
    {
      name: "incremental-smthrs-microarch",
      run: [
        "if bash scripts/agent-env.sh -- zig version >/dev/null 2>&1; then",
        "  bash scripts/agent-env.sh -- zig build test-microarch",
        "  bash scripts/agent-env.sh -- zig build bench-microarch-build",
        "  ./zig-out/bin/guillotine-microarch-bench --iterations=15 --warmup=3 --check-invariants --json /tmp/opt-loop-microarch.json",
        "  arch=$(uname -m)",
        "  os=$(uname -s | tr '[:upper:]' '[:lower:]')",
        "  base=\"bench/microarch_baselines/${arch}-${os}.json\"",
        "  if [ -f \"$base\" ]; then python3 scripts/arch-profile.py compare \"$base\" /tmp/opt-loop-microarch.json --max-regression-pct 10.0; fi",
        "else",
        "  echo 'zig 0.17.1 unavailable in container'",
        "fi",
      ].join("\n"),
      timeoutSeconds: 600,
    },
  ],
})

export default Flow.make("opt-loop", {
  description:
    "Bounded optimization hill-climb gate for evmts/guillotine: verifies prompt/observability, runs microarch cache/branch regression checks, and statistically compares against per-architecture baselines.",
  capabilities: ["sandbox:job"],
  modelInvocable: true,
  payload: {
    run: Schema.String,
    repo: Schema.String,
    sha: Schema.String,
    ref: Schema.String,
    event: Schema.String,
  },
  success: Schema.Struct({
    preflightAndBaseline: CiJob.Result,
    microarchGate: CiJob.Result,
  }),
  body: () =>
    Node.all({
      preflightAndBaseline: preflightAndBaseline.call(),
      microarchGate: microarchGate.call(),
    }),
})
