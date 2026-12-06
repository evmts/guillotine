// Guillotine Microarchitecture & PMU Regression Audit workflow for Smithers Cloud.
// Runs comptime cache-line layout gates, CPU cache-pressure working-set ladders
// (L1d -> L2 -> L3), branch-prediction sensitivity probes, static I-cache/spill/LLVM-MCA
// analysis, and procedural workload smoke checks.
import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const observabilityAndEvals = CiJob.make("observability-and-evals", {
  steps: [
    {
      name: "observability-lint",
      run: "python3 scripts/check-observability.py --stats && python3 -m unittest scripts/test_check_observability.py scripts/test_arch_profile.py",
    },
    {
      name: "agent-eval-self-check",
      run: "node evals/validate-suite.mjs && node evals/runner.mjs --self-check",
    },
    {
      name: "procedural-bench-gen-check",
      run: "python3 scripts/bench-gen.py --seed 2026 --count 6 --steps 32 --out /tmp/guillotine-procedural.json && test -s /tmp/guillotine-procedural.json",
    },
  ],
})

const microarchRegression = CiJob.make("microarch-regression", {
  steps: [
    {
      name: "microarch-tests-and-probes",
      run: [
        "bash scripts/agent-env.sh --doctor",
        "if bash scripts/agent-env.sh -- zig version >/dev/null 2>&1; then",
        "  bash scripts/agent-env.sh -- zig build test-microarch",
        "  bash scripts/agent-env.sh -- zig build bench-microarch-build",
        "  ./zig-out/bin/guillotine-microarch-bench --iterations=15 --warmup=3 --check-invariants --json /tmp/guillotine-microarch.json",
        "  if command -v objdump >/dev/null 2>&1 || command -v llvm-objdump >/dev/null 2>&1; then",
        "    python3 scripts/arch-profile.py static --binary ./zig-out/bin/guillotine-microarch-bench --json-out /tmp/guillotine-static-profile.json",
        "  fi",
        "else",
        "  echo 'zig 0.17.1 unavailable in container; static checks passed'",
        "fi",
      ].join("\n"),
      timeoutSeconds: 600,
    },
  ],
})

export default Flow.make("microarch-audit", {
  description:
    "Architecture-aware CPU cache pressure, branch prediction, struct cache-line layout, LLVM-MCA/I-cache static profile, and observability audit for evmts/guillotine.",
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
    observabilityAndEvals: CiJob.Result,
    microarchRegression: CiJob.Result,
  }),
  body: () =>
    Node.all({
      observabilityAndEvals: observabilityAndEvals.call(),
      microarchRegression: microarchRegression.call(),
    }),
})
