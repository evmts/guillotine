/**
 * The Smithers Cloud coding factory that develops evmts/guillotine
 * (https://smithers.sh/evmts/guillotine): featured flows, Dispatcher rules,
 * Cloud CI trigger bindings, saved issue views, GitHub mirroring and trust
 * policy, and personalized home views for maintainers, contributors, and viewers.
 *
 * Projected into .smithers/factory.json and .smithers/home.json by
 * `scripts/smthrs target //.smithers:factory-write --write` and drift-checked by
 * `scripts/smthrs target //.smithers:factory-check`. Edit this file, never the JSON.
 */
import { Smithers as S } from "@smthrs/targets"

export const review = S.Flow({
  flow: "checks/review",
  featured: true,
  summary: "Review consensus, Zig ownership, state compliance, and benchmark regressions."
})

export const issueRepro = S.Flow({
  flow: "issue/repro",
  featured: true,
  summary: "Reproduce an EVM issue with repository fixtures before planning a fix."
})

export const issuePoc = S.Flow({
  flow: "issue/poc",
  featured: true,
  summary: "Prove a fix with a failing regression first and incremental smthrs checks."
})

export const prTriage = S.Flow({
  flow: "pr-triage",
  featured: true,
  summary: "Assess pull request readiness from its diff without executing untrusted code."
})

export const uphill = S.Flow({
  flow: "uphill",
  featured: true,
  summary: "Score safety, TigerStyle, verification, docs, and factory health in a Lighthouse audit report."
})

export const wikiRefresh = S.Flow({
  flow: "wiki-refresh",
  featured: true,
  summary: "Refresh the Engineering Wiki and Mythical History from committed repository truth."
})

export const releaseCheck = S.Flow({
  flow: "release-check",
  featured: false,
  summary: "Audit version lockstep, FFI artifacts, docs build, and npm dry-run packaging."
})

export const playground = S.Flow({
  flow: "playground/exec",
  featured: true,
  summary: "Inspect Guillotine bytecode dispatch fusions or run bounded native EVM calls."
})

export const microarchAudit = S.Flow({
  flow: "microarch-audit",
  featured: true,
  summary: "Measure CPU cache pressure (L1d/L2/L3), branch misprediction penalties, I-cache/LLVM-MCA, and observability gates."
})

export const optLoop = S.Flow({
  flow: "opt-loop",
  featured: true,
  summary: "Bounded optimization hill-climb loop with statistical A/B microarch gating and cross-arch fan-out."
})

export const abPerfGate = S.Flow({
  flow: "ab-perf-gate",
  featured: true,
  summary: "Interleaved A/B perf gate: host admission, pinned noise-rejecting replay, exact parity, keep/discard rule, and failed-experiment log."
})

export const selfImprove = S.Flow({
  flow: "self-improve",
  featured: true,
  summary: "Self-improving VibeLang factory loop auditing eval baselines, review gates, Uphill scores, target caching, and jj history."
})

export const perfAblation = S.Flow({
  flow: "perf-ablation",
  featured: true,
  summary: "Correctness-gated JIT, fusion, preserve_none handler ASM, ReleaseSmall size, and cross-EVM benchmark ablation."
})

export const memoryAndFuzz = S.Flow({
  flow: "memory-and-fuzz",
  featured: true,
  summary: "Enforce 100% MEMORY.md allocation/free proof coverage, fuzz_alloc safety, Rust FFI checks, and ReleaseSafe fuzz campaigns."
})

export const chainOnboard = S.Flow({
  flow: "chain-onboard",
  featured: true,
  summary: "Validate Top-20 EVM chain adapters and L2 hosts against CHAINS-PATTERN.md with fuzzing and multi-profile parity."
})

export const panelReview = S.Flow({
  flow: "panel-review",
  featured: true,
  summary: "Multi-AI review consolidation backed by deterministic preflight gates, affected targets, and formal proof impact."
})

export const factory = S.Factory({
  summary: "Guillotine EVM: register-passing Zig 0.17.1 EVM, formal proofs, VibeLang self-improving factory, evals, and Agent MCP.",
  flows: [
    review,
    issueRepro,
    issuePoc,
    prTriage,
    uphill,
    wikiRefresh,
    releaseCheck,
    playground,
    microarchAudit,
    optLoop,
    abPerfGate,
    selfImprove,
    perfAblation,
    memoryAndFuzz,
    chainOnboard,
    panelReview
  ],
  on: {
    "issue.labeled:todo": {
      flow: "issue/poc",
      description: "Build a failing regression and bounded PoC for every maintainer-accepted TODO"
    },
    "change.opened": {
      flow: "panel-review",
      description: "Run deterministic preflight and multi-lens review consolidation on every opened Change"
    },
    "change.updated": {
      flow: "checks/review",
      description: "Re-review every updated Change before maintainer merge"
    },
    "change.landed": {
      flow: "wiki-refresh",
      description: "Refresh the Engineering Wiki and Mythical History after a Change lands"
    },
    "github.push:main": {
      flow: "wiki-refresh",
      description: "Refresh the Engineering Wiki and audit report after main advances"
    },
    "schedule:0 4 * * *": {
      flow: "uphill",
      description: "Run the nightly Uphill Lighthouse backpressure audit on main"
    },
    "schedule:15 7 * * *": {
      flow: "self-improve",
      description: "Run the daily VibeLang self-improving factory audit and eval baseline check"
    },
    "schedule:0 10 * * 1": {
      flow: "release-check",
      description: "Weekly Monday release lockstep, SDK packaging, and docs audit"
    }
  },
  triggers: {
    "ci-push": {
      _tag: "TriggerBinding",
      flow: "ci",
      title: "CI on main and gate branches",
      on: { _tag: "Push", branches: ["main", "gate/**"] }
    },
    "ci-pull-request": {
      _tag: "TriggerBinding",
      flow: "ci",
      title: "CI on pull requests",
      on: { _tag: "PullRequest" }
    },
    "ci-manual": {
      _tag: "TriggerBinding",
      flow: "ci",
      title: "Run Guillotine CI",
      on: { _tag: "Manual" }
    },
    "uphill-pull-request": {
      _tag: "TriggerBinding",
      flow: "uphill",
      title: "Uphill Lighthouse audit on pull requests",
      on: { _tag: "PullRequest" }
    },
    "uphill-nightly": {
      _tag: "TriggerBinding",
      flow: "uphill",
      title: "Nightly Uphill Lighthouse audit",
      on: { _tag: "Cron", cron: "0 4 * * *", timezone: "UTC", overlap: "skip" }
    },
    "uphill-manual": {
      _tag: "TriggerBinding",
      flow: "uphill",
      title: "Run Lighthouse Backpressure Audit",
      on: { _tag: "Manual" }
    },
    "wiki-main": {
      _tag: "TriggerBinding",
      flow: "wiki",
      title: "Refresh Engineering Wiki on main",
      on: { _tag: "Push", branches: ["main"] }
    },
    "wiki-manual": {
      _tag: "TriggerBinding",
      flow: "wiki",
      title: "Rebuild Engineering Wiki and Mythical History",
      on: { _tag: "Manual" }
    },
    "release-manual": {
      _tag: "TriggerBinding",
      flow: "release",
      title: "Verify release readiness and docs build",
      on: { _tag: "Manual" }
    },
    "gardening-daily": {
      _tag: "TriggerBinding",
      flow: "gardening",
      title: "Daily repository gardening",
      on: { _tag: "Cron", cron: "25 6 * * *", timezone: "America/Los_Angeles", overlap: "skip", catchUp: "none" }
    },
    "gardening-manual": {
      _tag: "TriggerBinding",
      flow: "gardening",
      title: "Run Daily repository gardening",
      on: { _tag: "Manual" }
    },
    "formal-verify-daily": {
      _tag: "TriggerBinding",
      flow: "formal-verify",
      title: "Daily Lean 4, Zig fmt, PQ & doc-count verification",
      on: { _tag: "Cron", cron: "35 4 * * *", timezone: "America/Los_Angeles", overlap: "skip", catchUp: "none" }
    },
    "formal-verify-manual": {
      _tag: "TriggerBinding",
      flow: "formal-verify",
      title: "Run Daily Lean 4, Zig fmt, PQ & doc-count verification",
      on: { _tag: "Manual" }
    },
    "microarch-audit-daily": {
      _tag: "TriggerBinding",
      flow: "microarch-audit",
      title: "Daily CPU cache pressure, branch prediction, I-cache & observability audit",
      on: { _tag: "Cron", cron: "45 5 * * *", timezone: "America/Los_Angeles", overlap: "skip", catchUp: "none" }
    },
    "microarch-audit-manual": {
      _tag: "TriggerBinding",
      flow: "microarch-audit",
      title: "Run CPU cache pressure, branch prediction, I-cache & observability audit",
      on: { _tag: "Manual" }
    },
    "opt-loop-manual": {
      _tag: "TriggerBinding",
      flow: "opt-loop",
      title: "Run bounded optimization hill-climb & microarch regression gate",
      on: { _tag: "Manual" }
    },
    "ab-perf-gate-manual": {
      _tag: "TriggerBinding",
      flow: "ab-perf-gate",
      title: "Run A/B perf gate checks, failed-experiment log hygiene & A/A replay",
      on: { _tag: "Manual" }
    },
    "ab-perf-gate-daily": {
      _tag: "TriggerBinding",
      flow: "ab-perf-gate",
      title: "Daily A/B perf gate checks and failed-experiment log hygiene",
      on: { _tag: "Cron", cron: "55 5 * * *", timezone: "America/Los_Angeles", overlap: "skip", catchUp: "none" }
    },
    "self-improve-daily": {
      _tag: "TriggerBinding",
      flow: "self-improve",
      title: "Daily self-improving VibeLang factory audit and eval baseline check",
      on: { _tag: "Cron", cron: "15 7 * * *", timezone: "America/Los_Angeles", overlap: "skip", catchUp: "none" }
    },
    "self-improve-manual": {
      _tag: "TriggerBinding",
      flow: "self-improve",
      title: "Run self-improving VibeLang factory analyzer",
      on: { _tag: "Manual" }
    },
    "perf-ablation-manual": {
      _tag: "TriggerBinding",
      flow: "perf-ablation",
      title: "Run JIT, fusion, handler ASM, and evm2 performance ablation",
      on: { _tag: "Manual" }
    },
    "memory-and-fuzz-daily": {
      _tag: "TriggerBinding",
      flow: "memory-and-fuzz",
      title: "Daily MEMORY.md audit, TigerStyle, Rust FFI, and ReleaseSafe fuzz smoke",
      on: { _tag: "Cron", cron: "5 5 * * *", timezone: "America/Los_Angeles", overlap: "skip", catchUp: "none" }
    },
    "memory-and-fuzz-manual": {
      _tag: "TriggerBinding",
      flow: "memory-and-fuzz",
      title: "Run MEMORY.md safety audit and fuzz campaign smoke",
      on: { _tag: "Manual" }
    },
    "chain-onboard-manual": {
      _tag: "TriggerBinding",
      flow: "chain-onboard",
      title: "Validate Top-20 EVM chain adapters and Layer 2 parity",
      on: { _tag: "Manual" }
    },
    "panel-review-manual": {
      _tag: "TriggerBinding",
      flow: "panel-review",
      title: "Run deterministic preflight and changeset impact artifact for panel review",
      on: { _tag: "Manual" }
    }
  },
  machine: {
    vcpus: 4,
    memoryMiB: 8192,
    tools: ["zig", "cargo", "rustc", "cc", "bun", "node"]
  },
  issueViews: [
    { id: "todos", title: "Accepted TODOs", state: "open", labels: ["todo"] },
    { id: "consensus", title: "Consensus and EVM", state: "open", labels: ["consensus"] },
    { id: "verification", title: "Formal verification", state: "open", labels: ["verification"] },
    { id: "performance", title: "Performance and JIT", state: "open", labels: ["performance"] },
    { id: "chains", title: "Multi-chain and L2", state: "open", labels: ["chains"] },
    { id: "memory-safety", title: "Memory safety and fuzzing", state: "open", labels: ["memory"] },
    { id: "factory", title: "Factory, CI and MCP", state: "open", labels: ["factory"] },
    { id: "sdks", title: "C and TypeScript SDKs", state: "open", labels: ["sdk"] },
    { id: "needs-repro", title: "Needs reproduction", state: "open", labels: ["needs-repro"] }
  ],
  issueTransitions: [
    { id: "request-repro", title: "Request minimal reproduction", to: "needs-repro", actor: "anyone" },
    { id: "accept", title: "Accept issue for implementation", from: "needs-repro", to: "accepted", actor: "person" },
    { id: "promote-todo", title: "Promote to factory TODO", from: "accepted", to: "todo", actor: "person" }
  ],
  github: S.Github.Policy({
    mirror: "pull",
    issues: "two-way",
    changes: "send-upstream",
    maintainers: ["roninjin10", "fucory"],
    protectedPaths: [
      "src/evm.zig",
      "src/eips_and_hardforks",
      "src/frame",
      "src/core/verified_ops.zig",
      "build.zig",
      "build.zig.zon",
      ".github/workflows",
      ".smithers/FACTORY.ts",
      ".smithers/WORKSPACE.ts",
      ".smithers/PACKAGE.ts",
      ".smithers/workflows",
      ".smithers/vibelang",
      ".smithers/mcp",
      "evals",
      ".agents/uphill"
    ],
    dailyTokens: 1_000_000_000
  }),
  policy: {
    lifecycle: {
      docs: "evergreen",
      tests: "evergreen"
    },
    approvals: {
      approve: "person",
      merge: "person"
    }
  }
})

export const home = S.Factory.Home({
  docs: "https://guillotine.tevm.sh/llms.txt",
  contributors: "role",
  sections: [
    {
      title: "Maintainer Control Room",
      audience: "maintainer",
      blocks: [
        {
          type: "action",
          flow: "branch.new",
          title: "New branch",
          key: "b"
        },
        {
          type: "issues",
          title: "Triage and open pull requests"
        },
        {
          type: "stack",
          title: "TODO and changeset stack"
        },
        {
          type: "runs",
          title: "Recent factory runs"
        },
        {
          type: "links",
          title: "Operations and trust gates",
          links: [
            { label: "Factory dashboard", url: "https://smithers.sh/evmts/guillotine/-/factory" },
            { label: "Engineering Wiki", url: "https://smithers.sh/evmts/guillotine/-/wiki" },
            { label: "Automated CI Scorecard", url: "https://guillotine.tevm.sh/audit.html" },
            { label: "Mythical History", url: "https://guillotine.tevm.sh/wiki.html#Mythical-History.md" },
            { label: "GitHub Releases", url: "https://github.com/evmts/guillotine/releases" }
          ]
        }
      ]
    },
    {
      title: "Contributor Workbench",
      audience: "contributor",
      blocks: [
        {
          type: "code",
          title: "Verify locally with shared read-only cloud cache",
          language: "sh",
          code: "zig build && zig build test-opcodes\nscripts/smthrs test //.smithers:test-factory\nuphill --compact\nnode scripts/smithers-auth.mjs verify"
        },
        {
          type: "cards",
          title: "How a change lands",
          cards: [
            {
              label: "Step 1",
              title: "Reproduce first",
              text: "Include a minimal failing Zig, C, or TypeScript test with hardfork, bytecode, and expected gas or output."
            },
            {
              label: "Step 2",
              title: "Run untrusted freely",
              text: "Run builds, tests, and Uphill locally or in PR CI using read-only cache hits from build.smithers.sh. Untrusted runs never write to the cache or skip gates."
            },
            {
              label: "Step 3",
              title: "Clear Lighthouse backpressure",
              text: "Keep safety, TigerStyle, verification, docs, and factory scores green. Every crash must become a graceful error."
            },
            {
              label: "Step 4",
              title: "Connect your agent via MCP",
              text: "Point Claude Code, Codex, Cursor, or Antigravity at https://smithers.sh/evmts/guillotine/mcp with one-time PKCE auth. Maintainers approve and merge."
            }
          ]
        },
        {
          type: "stack",
          title: "Public TODO stack"
        },
        {
          type: "flows",
          title: "Factory flows"
        },
        {
          type: "links",
          title: "Contributor resources",
          links: [
            { label: "Issues", url: "https://smithers.sh/evmts/guillotine/issues" },
            { label: "Pull requests", url: "https://smithers.sh/evmts/guillotine/pulls" },
            { label: "Engineering Wiki", url: "https://smithers.sh/evmts/guillotine/-/wiki" },
            { label: "Automated CI Scorecard", url: "https://guillotine.tevm.sh/audit.html" },
            { label: "Contributing guide", url: "https://guillotine.tevm.sh/contributing" }
          ]
        },
        {
          type: "prompt",
          title: "Ask about Guillotine",
          placeholder: "Ask about dispatch schedules, formal proofs, gas rules, or SDKs…"
        }
      ]
    },
    {
      audience: "everyone",
      blocks: [
        {
          type: "hero",
          title: "Guillotine",
          tagline: "An ultra-fast, formally verified Ethereum Virtual Machine written in Zig 0.17.1 with register-passing tailcall dispatch.",
          text: "Passes 66,652 / 66,652 official Ethereum Execution Spec Tests (Frontier through Osaka), 219 audited Zean and EthLib Lean 4 proofs, 176 SMT theorems, 44 LLVM 20 IR proofs, 724 audited memory scopes, and ships native Zig, C ABI, EVMC v12, and Node-API / Bun TypeScript surfaces.",
          install: "zig fetch --save=guillotine https://github.com/evmts/guillotine/archive/refs/tags/v0.1.1.tar.gz",
          actions: [
            { label: "Read Docs", url: "https://guillotine.tevm.sh" },
            { label: "CI Scorecard", url: "https://guillotine.tevm.sh/audit.html" },
            { label: "Wiki and History", url: "https://guillotine.tevm.sh/wiki.html" }
          ],
          announcement: {
            label: "v0.1.1 Beta · 100% EEST + Three-Tier Adaptive Execution + Block-STM + Native JIT",
            url: "https://github.com/evmts/guillotine/releases/tag/v0.1.1"
          }
        },
        {
          type: "code",
          file: "execute.zig",
          language: "zig",
          code: "const std = @import(\"std\");\nconst evm = @import(\"evm\");\nconst voltaire = @import(\"voltaire\");\n\npub fn main() !void {\n    var gpa = std.heap.DebugAllocator(.{}){};\n    defer _ = gpa.deinit();\n    const allocator = gpa.allocator();\n\n    var db = evm.Database.init(allocator);\n    defer db.deinit();\n\n    const target = voltaire.Address.fromU256(0xc0);\n    const code = [_]u8{ 0x60, 0x2a, 0x60, 0x00, 0x52, 0x60, 0x20, 0x60, 0x00, 0xf3 };\n    const code_hash = try db.set_code(&code);\n    var acct = evm.Account.zero();\n    acct.code_hash = code_hash;\n    try db.set_account(target.bytes, acct);\n\n    var instance = try evm.MainnetEvm.init(allocator, &db, .{}, .{}, 0, voltaire.ZERO_ADDRESS);\n    defer instance.deinit();\n    var res = instance.call(.{ .call = .{\n        .caller = voltaire.ZERO_ADDRESS,\n        .to = target,\n        .value = 0,\n        .input = &.{},\n        .gas = 100_000,\n    } });\n    defer res.deinit(allocator);\n    std.debug.print(\"success={} output={x}\\n\", .{ res.success, res.output });\n}"
        },
        {
          type: "stats",
          stats: [
            { value: "66,652 / 66,652", label: "Official EEST (Frontier to Osaka)" },
            { value: "2.38x vs revm", label: "Cross-EVM warm geomean (#1 on 25/25, 1.06s 100-block 1T)" },
            { value: "219 Zean + 176 SMT", label: "Machine-checked Lean 4 & SMT formal proofs" },
            { value: "116,384 / 116,384", label: "Zig to Lean 4 differential vectors" },
            { value: "Zig · C · EVMC · TS", label: "Native package, C ABI, EVMC v12 & Node/Bun surfaces" },
            { value: "MIT", label: "Open source license" }
          ]
        },
        {
          type: "cards",
          title: "Why Guillotine",
          cards: [
            {
              label: "Dispatch",
              title: "Register-passing tailcall engine",
              text: "Preprocesses bytecode into 8-byte dispatch schedules with basic-block gas batching, synthetic opcode fusions, and stock Zig 0.17.1 preserve_none tailcalls.",
              url: "https://guillotine.tevm.sh/concepts/dispatch"
            },
            {
              label: "Verification",
              title: "Dual Zean and Lean 4 formal stack",
              text: "Direct Zig 0.17.1 AIR to Lean 4.35.0 proofs via Zean, hand-authored Lean specs, Bitwuzla and Z3 SMT bitvector proofs, and LLVM IR equivalence checks.",
              url: "https://guillotine.tevm.sh/guides/testing-and-verification"
            },
            {
              label: "Mainnet + L2",
              title: "Frontier through Osaka, Base Denim, and Polygon PoS",
              text: "Complete mainnet hardfork coverage plus OP Stack Bedrock through Jovian, Base Bedrock through Denim native precompiles, and Polygon PoS multi-chain profiles.",
              url: "https://guillotine.tevm.sh/reference/hardforks"
            },
            {
              label: "Safety",
              title: "TigerStyle zero-crash posture",
              text: "Every runtime error returns gracefully, O(1) undo-log snapshots protect state atomicity, and Uphill Lighthouse audits enforce continuous backpressure.",
              url: "https://guillotine.tevm.sh/guides/tigerstyle"
            },
            {
              label: "Crypto",
              title: "Fast native precompiles",
              text: "Pure-Zig secp256k1 ECRECOVER at 26.6 µs, adaptive Montgomery MODEXP, BN254 GLV, BLS12-381 via blst, KZG 4844, and SIMD calldata counting.",
              url: "https://guillotine.tevm.sh/guides/benchmarks-and-jit"
            },
            {
              label: "Factory",
              title: "Built in public on Smithers Cloud",
              text: "Public MCP server, shared build.smithers.sh object store with untrusted-read isolation, Engineering Wiki, Mythical History, and automated releases.",
              url: "https://guillotine.tevm.sh/audit.html"
            }
          ]
        },
        {
          type: "cards",
          title: "Surfaces and Tevm Ecosystem",
          cards: [
            {
              label: "Zig",
              title: "dep.module(\"evm\")",
              text: "Embed the dispatch EVM, Layer 2, multi-chain, and Voltaire primitive modules directly in Zig 0.17.1 projects.",
              url: "https://guillotine.tevm.sh/installation"
            },
            {
              label: "C ABI",
              title: "libguillotine_ffi",
              text: "Prebuilt macOS arm64 and Linux x86_64 shared libraries with guillotine.h and Custom SDK Builder recipes.",
              url: "https://guillotine.tevm.sh/guides/bindings"
            },
            {
              label: "TypeScript",
              title: "@tevm/guillotine",
              text: "Zero-node-gyp Node-API (Node.js >= 20) and Bun FFI SDK shipping both prebuilds with 353 passing Bun tests plus Node.js E2E, N-API parity, and fuzz suites.",
              url: "https://www.npmjs.com/package/@tevm/guillotine"
            },
            {
              label: "Node",
              title: "ZEVM",
              text: "Embeddable Zig Ethereum node with JSON-RPC and beacon light client built in the Tevm ecosystem.",
              url: "https://smithers.sh/evmts/zevm"
            },
            {
              label: "Primitives",
              title: "Voltaire",
              text: "High-performance Zig and TypeScript Ethereum primitives and cryptography powering Guillotine.",
              url: "https://smithers.sh/evmts/voltaire"
            },
            {
              label: "Reference",
              title: "Guillotine Mini",
              text: "Standalone readable reference EVM for differential testing and educational clarity.",
              url: "https://github.com/evmts/guillotine-mini"
            }
          ]
        },
        {
          type: "releases",
          title: "Releases",
          releases: [
            {
              name: "v0.1.1",
              url: "https://github.com/evmts/guillotine/releases/tag/v0.1.1",
              date: "2026-11-27",
              summary: "Wave 1 consensus, EIP-161 state clearing, EIP-3607 admission, thread-safe C FFI handle borrow registry, and npm OIDC Trusted Publishing."
            },
            {
              name: "v0.1.0",
              url: "https://github.com/evmts/guillotine/releases/tag/v0.1.0",
              date: "2026-11-25",
              summary: "First beta release: Zig 0.17.1 preserve_none dispatch, 66,652/66,652 EEST, Lean 4 and SMT formal verification, Base L2, C FFI, and @tevm/guillotine."
            }
          ],
          more: {
            label: "All releases",
            url: "https://github.com/evmts/guillotine/releases"
          }
        },
        {
          type: "links",
          title: "Smithers Cloud, Wiki, and Community",
          links: [
            { label: "Public MCP Endpoint", url: "https://smithers.sh/evmts/guillotine/mcp" },
            { label: "Engineering Wiki", url: "https://smithers.sh/evmts/guillotine/-/wiki" },
            { label: "Mythical History", url: "https://guillotine.tevm.sh/wiki.html#Mythical-History.md" },
            { label: "Automated CI Scorecard", url: "https://guillotine.tevm.sh/audit.html" },
            { label: "Documentation", url: "https://guillotine.tevm.sh" },
            { label: "Telegram", url: "https://t.me/+ANThR9bHDLAwMjUx" },
            { label: "Twitter / X", url: "https://x.com/tevmtools" }
          ]
        },
        {
          type: "prompt",
          title: "Questions about Guillotine?",
          placeholder: "Ask Smithers about Guillotine EVM…"
        }
      ]
    }
  ]
})
