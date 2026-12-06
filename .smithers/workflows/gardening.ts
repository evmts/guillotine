import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const promptCheck = CiJob.make("gardening-prompt", {
  steps: [
    {
      name: "verify-prompt",
      run: "test -s .smithers/prompts/gardening.md && head -n 5 .smithers/prompts/gardening.md",
    },
    {
      name: "verify-factory-and-wiki",
      run: "node .smithers/wiki/build-feed.mjs --check && node .smithers/docs/arbitrum-networks.mjs && node --test .smithers/tests/factory-projection.test.mjs .smithers/tests/wiki-feed.test.mjs .smithers/tests/arbitrum-docs.test.mjs .smithers/tests/smithers-auth.test.mjs",
    },
  ],
})

const inventoryAndHygiene = CiJob.make("inventory-and-hygiene", {
  steps: [
    {
      name: "unit-test-inventory",
      run: "if command -v python3 >/dev/null 2>&1; then python3 scripts/check-unit-test-inventory.py; else echo 'python3 unavailable in container'; fi",
    },
    {
      name: "evm2-report-and-zig-fmt",
      run: "node bench/evm2-publish.mjs --check && if command -v zig >/dev/null 2>&1; then zig fmt --check src/; else echo 'zig unavailable in container'; fi",
    },
  ],
})

export default Flow.make("gardening", {
  description:
    "Daily repository gardening for evmts/guillotine: prompt integrity, factory/wiki/arbitrum checks, unit test inventory, evm2 report freshness, and Zig fmt.",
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
    promptCheck: CiJob.Result,
    inventoryAndHygiene: CiJob.Result,
  }),
  body: () =>
    Node.all({
      promptCheck: promptCheck.call(),
      inventoryAndHygiene: inventoryAndHygiene.call(),
    }),
})
