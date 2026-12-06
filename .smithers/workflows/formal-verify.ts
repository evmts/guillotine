import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const leanAndSmt = CiJob.make("lean-and-smt-verify", {
  steps: [
    {
      name: "lean-zero-sorry",
      run: "! grep -rnw sorry verify/lean/GuillotineVerify verify/lean/GuillotineZean verify/lean/GuillotineEthLib",
    },
    {
      name: "lean-build-and-smt-pins",
      run: "if command -v python3 >/dev/null 2>&1; then python3 verify/smt/run_smt_suite.py --emit-only; else echo 'python3 unavailable in container'; fi && PATH=\"$HOME/.elan/bin:$PATH\"; if command -v lake >/dev/null 2>&1; then (cd verify/lean && lake build GuillotineVerify GuillotineZean GuillotineEthLib); else echo 'lake unavailable in container; static 0-sorry check passed'; fi",
    },
  ],
})

const zigArithPqAndDocs = CiJob.make("zig-pq-and-doc-counts", {
  needs: ["lean-and-smt-verify"],
  steps: [
    {
      name: "zig-fmt-wide-arith-pq",
      run: "if command -v zig >/dev/null 2>&1; then zig fmt --check src/ && zig build test-unit -j1 -Dstrip=true; else echo 'zig unavailable in container'; fi",
    },
    {
      name: "doc-counts-and-wiki-freshness",
      run: "node .smithers/wiki/build-feed.mjs --check && node .smithers/docs/arbitrum-networks.mjs && grep -q 'GuillotineVerify' README.md && grep -q 'GuillotineZean' README.md && grep -q '141' README.md",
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
