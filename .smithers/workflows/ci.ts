// Guillotine primary CI workflow for Smithers Cloud.
// Evaluated in the Worker QuickJS realm (only @smthrs/flow, @smthrs/plan,
// @smthrs/sandbox, and effect are imported). Runs untrusted PRs with zero
// secrets and read-only cloud cache; main/maintainer runs populate the shared
// object store and enforce all merge gates.
import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const hygiene = CiJob.make("hygiene", {
  steps: [
    { name: "factory-json-valid", run: "node -e 'for (const f of [\".smithers/factory.json\", \".smithers/home.json\"]) JSON.parse(require(\"fs\").readFileSync(f, \"utf8\"))'" },
    { name: "unit-test-inventory", run: "python3 scripts/check-unit-test-inventory.py" },
    { name: "wiki-check", run: "node .smithers/wiki/build-feed.mjs --check" },
    { name: "factory-tests", run: "node --test .smithers/tests/*.test.mjs", timeoutSeconds: 300 },
    { name: "observability-and-evals", run: "python3 scripts/check-observability.py --stats && python3 -m unittest scripts/test_arch_profile.py scripts/test_check_observability.py && node evals/validate-suite.mjs && node evals/runner.mjs --self-check", timeoutSeconds: 180 },
    { name: "evm2-bench-fresh", run: "node --test bench/evm2.test.mjs && node bench/evm2-publish.mjs --check", timeoutSeconds: 120 },
    { name: "arbitrum-docs", run: "scripts/smthrs target //.smithers:factory-check && scripts/smthrs test //.smithers:arbitrum-docs-check && scripts/smthrs docs //.smithers:arbitrum-status-fresh", timeoutSeconds: 300 }
  ]
})

const backpressure = CiJob.make("backpressure", {
  steps: [
    { name: "install-uphill", run: "command -v uphill >/dev/null 2>&1 || curl -fsSL https://wevm.sh/uphill | sh" },
    { name: "uphill-check", run: "PATH=\"$HOME/.uphill/bin:$HOME/.bun/bin:$PATH\" uphill check" },
    { name: "uphill-audit", run: "PATH=\"$HOME/.uphill/bin:$HOME/.bun/bin:$PATH\" uphill --compact && node .smithers/reports/audit.mjs --check", timeoutSeconds: 300 }
  ]
})

const core = CiJob.make("core", {
  needs: ["hygiene"],
  steps: [
    { name: "zig-fmt", run: "zig fmt --check src/" },
    { name: "zig-build", run: "zig build -j1 -Dstrip=true", timeoutSeconds: 600 },
    { name: "zig-unit", run: "zig build test-unit -j1 -Dstrip=true", timeoutSeconds: 600 },
    { name: "zig-suites", run: "zig build test-modexp -j1 -Dstrip=true && zig build test-precompiles -j1 -Dstrip=true && zig build test-fusions -j1 -Dstrip=true && zig build test-layer2 -j1 -Dstrip=true && zig build test-bench -j1 -Dstrip=true && zig build test-evmc -j1 -Dstrip=true && zig build test-jit -j1 -Dstrip=true", timeoutSeconds: 600 }
  ]
})

const sdks = CiJob.make("sdks", {
  needs: ["core"],
  steps: [
    { name: "ffi-shared-napi-evmc", run: "zig build shared napi evmc -j1 -Doptimize=ReleaseFast -Dstrip=true", timeoutSeconds: 600 },
    { name: "c-sdk", run: "make -f sdks/c/Makefile -o build-core test", timeoutSeconds: 300 },
    { name: "ts-sdk", run: "cd sdks/typescript && bun install --frozen-lockfile && bun scripts/copy-native.ts && bun run build && bun run typecheck && bun test && npm run test:node && bun run test:napi && bun run lint:package", timeoutSeconds: 300 }
  ]
})

export default Flow.make("ci", {
  description: "Run Guillotine hygiene, Uphill Lighthouse backpressure audit, Zig EVM suites, and C/EVMC/TypeScript SDK verification.",
  modelInvocable: false,
  payload: {
    run: Schema.String,
    repo: Schema.String,
    sha: Schema.String,
    ref: Schema.String,
    event: Schema.String
  },
  success: Schema.Struct({
    hygiene: CiJob.Result,
    backpressure: CiJob.Result,
    core: CiJob.Result,
    sdks: CiJob.Result
  }),
  body: (run) =>
    Node.all({
      hygiene: hygiene.call(run),
      backpressure: backpressure.call(run),
      core: core.call(run),
      sdks: sdks.call(run)
    })
})
