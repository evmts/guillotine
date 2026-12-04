// Release readiness and docs verification workflow for Smithers Cloud.
import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const readiness = CiJob.make("readiness", {
  steps: [
    {
      name: "version-lockstep",
      run: "node -e 'const fs=require(\"fs\"); const zon=fs.readFileSync(\"build.zig.zon\",\"utf8\").match(/\\.version\\s*=\\s*\"([^\"]+)\"/)?.[1]; const pkg=JSON.parse(fs.readFileSync(\"sdks/typescript/package.json\",\"utf8\")).version; const ch=fs.readFileSync(\"CHANGELOG.md\",\"utf8\"); if(!zon||zon!==pkg||!ch.includes(\"## [\"+zon+\"]\")){console.error({zon,pkg}); process.exit(1)} console.log(\"version lockstep ok:\", zon)'"
    },
    { name: "factory-and-evm2", run: "scripts/smthrs target //.smithers:factory-check && node bench/evm2-publish.mjs --check" },
    { name: "wiki-and-audit", run: "node .smithers/wiki/build-feed.mjs --check && node .smithers/reports/audit.mjs --check" },
    { name: "docs-build", run: "cd docs && npm ci && npm run build && test -f dist/public/llms.txt && test -f dist/public/audit.html && test -f dist/public/wiki.html", timeoutSeconds: 300 }
  ]
})

const packageCheck = CiJob.make("package-check", {
  needs: ["readiness"],
  steps: [
    { name: "ffi-release", run: "zig build shared napi -j1 -Doptimize=ReleaseFast -Dstrip=true", timeoutSeconds: 600 },
    { name: "c-sdk", run: "make -f sdks/c/Makefile -o build-core test", timeoutSeconds: 300 },
    {
      name: "ts-pack-and-smoke",
      run: "cd sdks/typescript && bun install --frozen-lockfile && bun scripts/copy-native.ts && bun run build && bun run typecheck && bun test && npm run test:node && bun run test:napi && bun run lint:package && tarball=$(npm pack --ignore-scripts | tail -n 1) && cd ../.. && bash sdks/typescript/scripts/test-tarball.sh \"sdks/typescript/$tarball\" && rm -f \"sdks/typescript/$tarball\"",
      timeoutSeconds: 300
    }
  ]
})

export default Flow.make("release", {
  description: "Verify Guillotine release lockstep, Vocs documentation build, FFI + Node-API artifacts, and @tevm/guillotine tarball consumer smoke tests.",
  modelInvocable: false,
  payload: {
    run: Schema.String,
    repo: Schema.String,
    sha: Schema.String,
    ref: Schema.String,
    event: Schema.String
  },
  success: Schema.Struct({
    readiness: CiJob.Result,
    packageCheck: CiJob.Result
  }),
  body: (run) =>
    Node.all({
      readiness: readiness.call(run),
      packageCheck: packageCheck.call(run)
    })
})
