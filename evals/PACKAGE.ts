import { Smithers as S } from "@smthrs/targets"

const node = S.Host.bin("node")
const python3 = S.Host.bin("python3")

const evalSources = S.Filegroup({
  srcs: [
    S.file("suite.jsonl"),
    S.file("validate-suite.mjs"),
    S.file("runner.mjs"),
    S.glob("checkers/*.mjs"),
    S.glob("fixtures/*"),
  ],
})

const checkSuite = S.Shell.Test({
  summary: "Validate Guillotine agent eval suite structure and checker syntax",
  bin: node,
  args: ["evals/validate-suite.mjs"],
  data: [evalSources],
  sandbox: "none",
  timeout: "1m",
})

const selfCheck = S.Shell.Test({
  summary: "Run deterministic reference self-check against all agent eval checkers and repo DevX tools",
  bin: node,
  tools: [python3, S.Host.bin("sh")],
  args: ["evals/runner.mjs", "--self-check"],
  data: [
    evalSources,
    S.file("//scripts/arch-profile.py"),
    S.file("//scripts/bench-gen.py"),
    S.file("//scripts/check-observability.py"),
    S.file("//scripts/agent-env.sh"),
    S.file("//.smithers/PACKAGE.ts"),
    S.file("//evals/PACKAGE.ts"),
    S.file("//bench/microarch_bench.zig"),
    S.file("//CLAUDE.md"),
  ],
  sandbox: "none",
  timeout: "2m",
})

export const Package = S.Package({
  defaultVisibility: "public",
  targets: {
    "eval-sources": evalSources,
    "check-suite": checkSuite,
    "self-check": selfCheck,
  },
})
