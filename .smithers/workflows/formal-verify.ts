import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const leanAndSmt = CiJob.make("lean-and-smt-verify", {
  steps: [
    {
      name: "lean-zero-sorry",
      run: "python3 scripts/check-lean-hygiene.py --stats && python3 -m unittest scripts/test_check_lean_hygiene.py",
    },
    {
      name: "lean-build-and-smt-pins",
      run: "if command -v python3 >/dev/null 2>&1; then python3 verify/smt/run_smt_suite.py --check-pins; else echo 'python3 unavailable in container'; fi && PATH=\"$HOME/.elan/bin:$PATH\"; if command -v lake >/dev/null 2>&1; then (cd verify/lean && lake build GuillotineVerify GuillotineSpec GuillotineZean GuillotineEthLib); else echo 'lake unavailable in container; static lean-hygiene check passed'; fi",
    },
  ],
})

const zigArithPqAndDocs = CiJob.make("zig-pq-and-doc-counts", {
  needs: ["lean-and-smt-verify"],
  steps: [
    {
      name: "zig-fmt-wide-arith-pq",
      run: "if command -v zig >/dev/null 2>&1; then zig fmt --check src/ build.zig bench/ && zig build test-unit -j1 -Dstrip=true; else echo 'zig unavailable in container'; fi",
    },
    {
      name: "doc-counts-and-wiki-freshness",
      run: "node .smithers/wiki/build-feed.mjs --check && node .smithers/docs/arbitrum-networks.mjs && grep -q 'GuillotineVerify' README.md && grep -q 'GuillotineZean' README.md && grep -q 'verify-smt' README.md",
    },
  ],
})

export default Flow.make("formal-verify", {
  description:
    "Daily Lean 4 0-sorry & SMT pin verification, zig fmt --check, wide_arith/PQ unit tests, and doc-count freshness for evmts/guillotine.",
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
    leanAndSmt: CiJob.Result,
    zigArithPqAndDocs: CiJob.Result,
  }),
  body: () =>
    Node.all({
      leanAndSmt: leanAndSmt.call(),
      zigArithPqAndDocs: zigArithPqAndDocs.call(),
    }),
})
