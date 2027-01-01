import { Smithers as S } from "@smthrs/targets"
import { fileURLToPath } from "node:url"

// Guillotine's incremental Smithers build graph.
// Each target keys on its tightest real source closure so docs, wiki, uphill,
// and factory edits never invalidate Zig/Rust compilation or EVM test suites.
// Globs are package-scoped even with //, so root closures set cwd: "//".

const generated = [
  "**/.git/**",
  "**/.jj/**",
  "**/.flows/**",
  "**/.zig-cache/**",
  "**/zig-out/**",
  "**/zig-pkg/**",
  "**/target/**",
  "**/node_modules/**",
  "**/.lake/**"
]

// Exact Zig files checked by `zig fmt --check src/ build.zig bench/` (decoupled from lib/, specs/, fixtures/).
const zigFmtSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//build.zig"),
    S.glob("//src/**/*.zig", { exclude: generated }),
    S.glob("//bench/**/*.zig", { exclude: [...generated, "//bench/compare/engines/**"] })
  ]
})

// Exact Zig files parsed by `zig ast-check` across src/, test/, bench/, verify/, and build.zig.
const zigAstSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//build.zig"),
    S.glob("//src/**/*.zig", { exclude: generated }),
    S.glob("//test/**/*.zig", { exclude: generated }),
    S.glob("//bench/**/*.zig", { exclude: [...generated, "//bench/compare/engines/**"] }),
    S.glob("//verify/**/*.zig", { exclude: generated })
  ]
})

// Core Zig + vendored Voltaire + Rust FFI crates compiled by `zig build`.
const zigCoreSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//build.zig"),
    S.file("//build.zig.zon"),
    S.file("//Cargo.toml"),
    S.file("//Cargo.lock"),
    S.glob("//src/**", { exclude: generated }),
    S.glob("//lib/**", { exclude: generated })
  ]
})

// Rust workspace crates only (`Cargo.toml` members = lib/ark, lib/foundry-compilers).
// Editing Zig files never invalidates `cargo-test`.
const rustCrateSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//Cargo.toml"),
    S.file("//Cargo.lock"),
    S.glob("//lib/ark/**", { exclude: generated }),
    S.glob("//lib/foundry-compilers/**", { exclude: generated })
  ]
})

// Exact C ABI & EVMC boundary files audited by `scripts/check-c-abi-parity.py`.
const cApiSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//src/evm_c_api.zig"),
    S.file("//src/evm_c_api_block.zig"),
    S.file("//src/bytecode/bytecode_c.zig"),
    S.file("//src/evmc_c_api.zig"),
    S.file("//sdks/c/include/guillotine.h"),
    S.file("//sdks/c/include/evmc_guillotine.h")
  ]
})

// Pure Lean 4 + Zean proof tree (decoupled from Zig/Rust for fast `lean-hygiene`).
const leanSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//zean.json"),
    S.file("//zean.outputs.json"),
    S.glob("//verify/lean/**", { exclude: generated })
  ]
})

// SMT-LIB2 suite and pinned Zig source subtrees.
const smtSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.glob("//verify/smt/**", { exclude: generated }),
    S.glob("//src/**/*.zig", { exclude: generated }),
    S.glob("//lib/voltaire/src/crypto/**/*.zig", { exclude: generated }),
    S.glob("//lib/voltaire/src/precompiles/**/*.zig", { exclude: generated })
  ]
})

// Memory safety audit registry + audited Zig/Rust trees.
const memoryAuditSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//MEMORY.md"),
    S.file("//scripts/check-memory-audit.py"),
    S.file("//scripts/test_check_memory_audit.py"),
    S.glob("//src/**/*.zig", { exclude: generated }),
    S.glob("//lib/ark/src/**/*.rs", { exclude: generated }),
    S.glob("//lib/foundry-compilers/src/**/*.rs", { exclude: generated })
  ]
})

// Multi-chain EVM subsystem closure (`src/chains/`, fan-out manifest, chain fuzzers).
const chainsSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//build.zig"),
    S.file("//src/chains_package.zig"),
    S.file("//scripts/chains-fanout.mjs"),
    S.glob("//src/chains/**", { exclude: generated }),
    S.glob("//test/fuzz/chains/**", { exclude: generated })
  ]
})

// Layer 2 (Base, OP Stack, Arbitrum) subsystem closure.
const layer2Sources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//build.zig"),
    S.file("//src/layer2_package.zig"),
    S.glob("//src/layer2/**", { exclude: generated }),
    S.file("//test/fuzz/layer2_fuzz.zig"),
    S.file("//test/fuzz/base_native_fuzz.zig")
  ]
})

// Native JIT compiler subsystem closure.
const jitSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//build.zig"),
    S.glob("//src/jit/**", { exclude: generated }),
    S.glob("//test/jit/**", { exclude: generated })
  ]
})

// Foundry Linux archive linking regression closure (#815).
const foundryLinkSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//lib/foundry.zig"),
    S.file("//.smithers/tests/foundry-link.test.mjs"),
    S.file("//.smithers/tests/foundry-config.zig")
  ]
})

// Full Zig test closure including differential tests, spec runner, and fixtures.
const zigTestSources = S.Filegroup({
  cwd: "//",
  srcs: [
    zigCoreSources,
    S.glob("//test/**", { exclude: generated }),
    S.glob("//specs/**", { exclude: generated }),
    S.glob("//fixtures/**", { exclude: generated })
  ]
})

// Benchmark harness and workloads (excluding external engine checkouts).
const benchSources = S.Filegroup({
  cwd: "//",
  srcs: [
    zigCoreSources,
    S.glob("//bench/**", {
      exclude: [...generated, "//bench/compare/engines/**", "//bench/blocks/runners/revm/target/**"]
    })
  ]
})

// The evm2 harness checks do not need the Zig or Rust toolchains.
const evm2BenchmarkSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.glob("bench/*.mjs"),
    S.glob("bench/compare/*.mjs"),
    S.file("//bench/compare/build-all.sh"),
    S.file("//bench/compare/versions.json"),
    S.glob("bench/compare/workloads/*.json"),
    S.glob("bench/blocks/*.mjs"),
    S.file("//bench/blocks/manifest.json"),
    S.glob("bench/compare/runners/rust-evm2/**", { exclude: generated }),
    S.glob("bench/blocks/runners/evm2/**", { exclude: generated })
  ]
})

// Published evm2 report: gzip receipts plus every file evm2-publish.mjs generates from them.
const evm2ReportSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//docs/public/benchmarks/evm2-evidence/env.json.gz"),
    S.file("//docs/public/benchmarks/evm2-evidence/compare.jsonl.gz"),
    S.file("//docs/public/benchmarks/evm2-evidence/blocks.jsonl.gz"),
    S.file("//docs/public/benchmarks/evm2-evidence/provenance.json.gz"),
    S.file("//docs/public/benchmarks/evm2-linux.json"),
    S.file("//docs/public/benchmarks/evm2-linux.md"),
    S.file("//docs/public/benchmarks/evm2-linux.html"),
    S.file("//docs/src/pages/guides/evm2-stable-nightly.mdx")
  ]
})

// C and TypeScript SDK closures.
const cSdkSources = S.Filegroup({
  cwd: "//",
  srcs: [S.glob("//sdks/c/**", { exclude: [...generated, "//sdks/c/build/**"] })]
})

const tsSdkSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.glob("//sdks/typescript/**", {
      exclude: [...generated, "//sdks/typescript/dist/**", "//sdks/typescript/prebuilds/**"]
    })
  ]
})

// Formal verification closure (SMT-LIB2, LLVM IR, Lean 4, Zean).
const verifySources = S.Filegroup({
  cwd: "//",
  srcs: [
    zigCoreSources,
    S.file("//zean.json"),
    S.file("//zean.outputs.json"),
    S.glob("//verify/**", { exclude: generated })
  ]
})

// Public documentation site and top-level markdown docs.
const docsSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//README.md"),
    S.file("//CHANGELOG.md"),
    S.file("//CONTRIBUTING.md"),
    S.file("//CLAUDE.md"),
    S.glob("//docs/**", { exclude: [...generated, "//docs/dist/**", "//docs/.vocs/**"] })
  ]
})

// Exactly the files .smithers/docs/arbitrum-networks.mjs reads
// (.smithers/tests/arbitrum-docs.test.mjs pins this list to its INPUTS).
const arbitrumDocsSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//src/layer2/arbitrum/chain_config.zig"),
    S.file("//docs/src/pages/status.mdx"),
    S.file("//src/layer2/README.md")
  ]
})

// Wiki + mythical history sources.
const wikiSources = S.Filegroup({
  srcs: [S.glob("wiki/**")]
})

// Uphill Lighthouse backpressure metrics and baselines.
const uphillSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//build.zig.zon"),
    S.file("//sdks/typescript/package.json"),
    S.glob("//.agents/uphill/**"),
    S.glob("//src/**", { exclude: generated }),
    S.glob("//lib/ark/src/**", { exclude: generated }),
    S.glob("//lib/foundry-compilers/src/**", { exclude: generated }),
    S.glob("//verify/lean/**/*.lean", { exclude: generated }),
    S.glob("//verify/smt/**/*.smt2", { exclude: generated }),
    docsSources,
    wikiSources
  ]
})

// Factory declarations, flows, workflows, playground, and tests (excluding caches/reports).
const factorySources = S.Filegroup({
  srcs: [S.glob("**", { exclude: ["cache/**", "reports/**", "node_modules/**", ".vibe-sidecars/**"] })]
})

// Deterministic review-gate linter and negative-proof unit test closure (root-owned inputs).
// Cross-package .smithers and //evals inputs are wired by target dependency on `reviewGates`.
const reviewGatesSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//scripts/check-review-gates.py"),
    S.file("//scripts/test_check_review_gates.py"),
    S.file("//scripts/smthrs"),
    S.file("//scripts/audit-handler-asm.py"),
    S.file("//.smithers/FACTORY.ts"),
    S.glob("//.github/workflows/*.yml"),
    S.glob("//src/instructions/handlers_*.zig", { exclude: generated }),
    S.glob("//src/chains/**", { exclude: generated }),
    S.glob("//test/fuzz/**/*.zig", { exclude: generated })
  ]
})

// Factory guard, pinned benchmark runner, A/B perf gate, site deploy gate, and the experiment log.
const factoryToolSources = S.Filegroup({
  cwd: "//",
  srcs: [
    S.file("//scripts/factory-host-guard.sh"),
    S.file("//scripts/bench-pinned.sh"),
    S.file("//scripts/bench-pinned.py"),
    S.file("//scripts/test_bench_pinned.py"),
    S.file("//scripts/ab-perf-gate.py"),
    S.file("//scripts/test_ab_perf_gate.py"),
    S.file("//scripts/jit-ab.py"),
    S.file("//scripts/test_jit_ab.py"),
    S.file("//scripts/check-site-deploy.mjs"),
    S.file("//scripts/deploy-site.sh"),
    S.file("//docs/research/failed-experiments.md")
  ]
})

// VibeLang workflow, self-improve engine, and compiled artifact drift closure.
const vibelangSources = S.Filegroup({
  srcs: [
    S.file("vibe.config.json"),
    S.glob("workflows/*.vibe"),
    S.glob("vibelang/**"),
    S.glob("mcp/**")
  ]
})

// VibeLang Guillotine Codebase Agent MCP server and stdio test closure.
const mcpSources = S.Filegroup({
  srcs: [
    S.file("tests/mcp-server.test.mjs"),
    S.glob("mcp/**"),
    S.glob("vibelang/**")
  ]
})

const env = {
  ZIG_GLOBAL_CACHE_DIR: fileURLToPath(new URL("./cache/tools/zig/global", import.meta.url)),
  ZIG_LOCAL_CACHE_DIR: fileURLToPath(new URL("./cache/tools/zig/local", import.meta.url)),
  // lib/foundry.zig resolves Cargo artifacts under this workspace-relative path.
  CARGO_TARGET_DIR: "target"
}

const zigTools = [S.Host.bin("cargo"), S.Host.bin("rustc"), S.Host.bin("cc")]
const zigCommon = {
  bin: S.Host.bin("zig"),
  tools: zigTools,
  env,
  sandbox: "none" as const,
  timeout: "6h" as const
}

// `zig build` also compiles Voltaire's Rust crypto archive via lib/voltaire/build.zig.
const build = S.Shell.Build({
  ...zigCommon,
  args: ["build"],
  data: [zigCoreSources],
  outDirs: ["//zig-out"]
})

// ReleaseFast FFI shared library and Node-API addon for C and TypeScript SDKs.
const ffiShared = S.Shell.Build({
  ...zigCommon,
  args: ["build", "shared", "napi", "-j1", "-Doptimize=ReleaseFast", "-Dstrip=true"],
  data: [zigCoreSources, build],
  outDirs: ["//zig-out"]
})

// ReleaseFast EVMC ABI v12 shared library (`libguillotine_evmc`).
const evmcShared = S.Shell.Build({
  ...zigCommon,
  args: ["build", "evmc", "-j1", "-Doptimize=ReleaseFast", "-Dstrip=true"],
  data: [zigCoreSources, build],
  outDirs: ["//zig-out"]
})

const step = (name: string, sources = zigTestSources, exclusive = false) =>
  S.Shell.Test({
    ...zigCommon,
    args: ["build", name],
    data: [sources, build],
    ...(exclusive ? { exclusive: true } : {})
  })

const benchBuild = S.Shell.Build({
  ...zigCommon,
  args: ["build", "bench-build", "--prefix", "zig-out/smithers"],
  data: [benchSources],
  outDirs: ["//zig-out/smithers"]
})

const opcodeShard = (suite: "core" | "stack_system" | "forks" | "gas" | "regressions") =>
  S.Shell.Test({
    ...zigCommon,
    summary: `Opcode differential shard: ${suite}`,
    args: ["build", "test-opcodes", `-Dopcode-suite=${suite}`],
    data: [zigTestSources, build]
  })

const zigFmt = S.Shell.Test({
  summary: "Canonical Zig formatting (src/, build.zig, bench/)",
  bin: S.Host.bin("zig"),
  args: ["fmt", "--check", "src/", "build.zig", "bench/"],
  env,
  sandbox: "none",
  timeout: "5m",
  data: [zigFmtSources]
})

const zigAstCheck = S.Shell.Test({
  summary: "Parallel zig ast-check across src/, test/, bench/, verify/, and build.zig",
  bin: S.Host.bin("sh"),
  args: [
    "-eu",
    "-c",
    "jobs=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4); find build.zig src test bench verify -name '*.zig' -not -path '*/.zig-cache/*' -not -path '*/zig-out/*' -not -path '*/zig-pkg/*' -not -path '*/engines/*' -print0 | xargs -0 -P \"$jobs\" -n 1 zig ast-check"
  ],
  tools: [S.Host.bin("zig")],
  env,
  sandbox: "none",
  timeout: "5m",
  data: [zigAstSources]
})

const tigerstyleCheck = S.Shell.Test({
  summary: "TigerStyle safety and opcode-handler hook linter",
  bin: S.Host.bin("sh"),
  args: ["-eu", "-c", "python3 scripts/check-tigerstyle.py --stats && python3 -m unittest scripts/test_check_tigerstyle.py"],
  tools: [S.Host.bin("python3")],
  sandbox: "none",
  timeout: "5m",
  data: [
    S.glob("//src/**/*.zig", { exclude: generated }),
    S.file("//scripts/check-tigerstyle.py"),
    S.file("//scripts/test_check_tigerstyle.py")
  ]
})

const memoryAudit = S.Shell.Test({
  summary: "Verify 100% allocation/free coverage and proof tiers in MEMORY.md",
  bin: S.Host.bin("sh"),
  args: [
    "-eu",
    "-c",
    "python3 scripts/check-memory-audit.py --self-test && python3 -m unittest scripts/test_check_memory_audit.py && python3 scripts/check-memory-audit.py --stats"
  ],
  tools: [S.Host.bin("python3")],
  sandbox: "none",
  timeout: "3m",
  data: [memoryAuditSources]
})

const cAbiParity = S.Shell.Test({
  summary: "C ABI header <-> Zig export parity check",
  bin: S.Host.bin("sh"),
  args: ["-eu", "-c", "python3 scripts/check-c-abi-parity.py --stats && python3 -m unittest scripts/test_check_c_abi_parity.py"],
  tools: [S.Host.bin("python3")],
  sandbox: "none",
  timeout: "2m",
  data: [cApiSources, S.file("//scripts/check-c-abi-parity.py"), S.file("//scripts/test_check_c_abi_parity.py")]
})

const leanHygiene = S.Shell.Test({
  summary: "Lean 4 proof hygiene (zero sorry/admit/axiom/native_decide)",
  bin: S.Host.bin("sh"),
  args: [
    "-eu",
    "-c",
    "python3 scripts/check-lean-hygiene.py --stats && python3 -m unittest scripts/test_check_lean_hygiene.py"
  ],
  tools: [S.Host.bin("python3")],
  sandbox: "none",
  timeout: "2m",
  data: [
    leanSources,
    S.file("//scripts/check-lean-hygiene.py"),
    S.file("//scripts/test_check_lean_hygiene.py")
  ]
})

const smtPinCheck = S.Shell.Test({
  summary: "Solver-free SMT model_pins.json and opcode table audit",
  bin: S.Host.bin("python3"),
  args: ["verify/smt/run_smt_suite.py", "--check-pins"],
  sandbox: "none",
  timeout: "2m",
  data: [smtSources]
})

const unitTestInventory = S.Shell.Test({
  summary: "Verify every src/**/*.zig test file is imported or accounted for",
  bin: S.Host.bin("sh"),
  args: [
    "-eu",
    "-c",
    "python3 scripts/check-unit-test-inventory.py --self-test && python3 scripts/check-unit-test-inventory.py"
  ],
  tools: [S.Host.bin("python3")],
  sandbox: "none",
  timeout: "5m",
  data: [
    S.glob("//src/**/*.zig", { exclude: generated }),
    S.file("//build.zig"),
    S.file("//scripts/check-unit-test-inventory.py")
  ]
})

const testInventory = S.Shell.Test({
  summary: "Verify zero orphan test/**/*.zig files outside the build graph",
  bin: S.Host.bin("sh"),
  args: ["-eu", "-c", "python3 scripts/check-test-inventory.py --stats && python3 -m unittest scripts/test_check_test_inventory.py"],
  tools: [S.Host.bin("python3")],
  sandbox: "none",
  timeout: "2m",
  data: [
    S.glob("//test/**/*.zig", { exclude: generated }),
    S.file("//build.zig"),
    S.file("//scripts/check-test-inventory.py"),
    S.file("//scripts/test_check_test_inventory.py")
  ]
})

const checkObservability = S.Shell.Test({
  summary: "Agent DevX, microarch guard, workflow security, and CLAUDE.md command-drift linter",
  bin: S.Host.bin("python3"),
  args: ["scripts/check-observability.py", "--stats"],
  sandbox: "none",
  timeout: "2m",
  data: [
    S.file("//scripts/check-observability.py"),
    S.file("//bench/microarch_bench.zig"),
    S.file("//CLAUDE.md"),
    S.file("//.smithers/WORKSPACE.ts"),
    S.file("//.smithers/PACKAGE.ts"),
    S.glob("//.github/workflows/*.yml"),
    S.glob("//src/**/*.zig", { exclude: generated })
  ]
})

const evalParityFiles = [
  S.file("//evals/suite.jsonl"),
  S.file("//evals/agent-mcp.eval.ts"),
  S.file("//evals/agent-mcp.baseline.json"),
  S.file("//evals/factory-workflows.eval.ts"),
  S.file("//evals/factory-workflows.baseline.json"),
  S.file("//evals/incremental-graph.eval.ts"),
  S.file("//evals/incremental-graph.baseline.json"),
  S.file("//evals/review-gates.eval.ts"),
  S.file("//evals/review-gates.baseline.json"),
  S.file("//evals/self-improve.eval.ts"),
  S.file("//evals/self-improve.baseline.json")
]

const reviewGates = S.Shell.Test({
  summary: "Deterministic review-gate linters (fuzz allocators, chain parity, workflow/cache security, VibeLang & evals) + negative proofs",
  bin: S.Host.bin("sh"),
  args: ["-eu", "-c", "python3 scripts/check-review-gates.py --stats && python3 -m unittest scripts/test_check_review_gates.py"],
  tools: [S.Host.bin("python3")],
  sandbox: "none",
  timeout: "2m",
  data: [reviewGatesSources, vibelangSources, ...evalParityFiles]
})

const vibelangCheck = S.Shell.Test({
  summary: "VibeLang typecheck, QuickJS workflow audit, and compiled/ artifact drift check",
  bin: S.Host.bin("node"),
  args: [".smithers/vibelang/check-vibe.mjs", "--check"],
  sandbox: "none",
  timeout: "3m",
  data: [vibelangSources]
})

const testMcp = S.Shell.Test({
  summary: "VibeLang Guillotine Codebase Agent MCP server stdio protocol and 14-tool smoke tests",
  bin: S.Host.bin("node"),
  args: ["--test", ".smithers/tests/mcp-server.test.mjs"],
  tools: [S.Host.bin("python3"), S.Host.bin("sh")],
  sandbox: "none",
  timeout: "2m",
  data: [mcpSources, S.file("//scripts/guillotine-mcp")]
})

const selfImproveCheck = S.Shell.Test({
  summary: "VibeLang self-improving factory analyzer health & telemetry check",
  bin: S.Host.bin("node"),
  args: [".smithers/vibelang/compiled/self-improve-cli.js", "--check"],
  sandbox: "none",
  timeout: "2m",
  data: [vibelangSources, reviewGatesSources, ...evalParityFiles]
})

const wikiCheck = S.Shell.Test({
  summary: "Validate Engineering Wiki frontmatter, wikilinks, backlinks, and secret-leak guards",
  bin: S.Host.bin("node"),
  args: [".smithers/wiki/build-feed.mjs", "--check"],
  sandbox: "none",
  timeout: "5m",
  data: [wikiSources]
})

const testFactoryFast = S.Shell.Test({
  summary: "Fast pure-JS Smithers factory, auth, playground, wiki, and audit tests (no Zig spawn)",
  bin: S.Host.bin("node"),
  args: [
    "--test",
    ".smithers/tests/arbitrum-docs.test.mjs",
    ".smithers/tests/audit-report.test.mjs",
    ".smithers/tests/factory-projection.test.mjs",
    ".smithers/tests/factory-tools.test.mjs",
    ".smithers/tests/playground.test.mjs",
    ".smithers/tests/site-deploy-gate.test.mjs",
    ".smithers/tests/smithers-auth.test.mjs",
    ".smithers/tests/wiki-feed.test.mjs"
  ],
  tools: [S.Host.bin("python3")],
  sandbox: "none",
  timeout: "4m",
  data: [
    factorySources,
    wikiSources,
    docsSources,
    factoryToolSources,
    S.file("//.smithers/reports/audit.mjs"),
    S.file("//.github/workflows/ci.yml")
  ]
})

const testOpcodesCore = opcodeShard("core")
const testOpcodesStackSystem = opcodeShard("stack_system")
const testOpcodesForks = opcodeShard("forks")
const testOpcodesGas = opcodeShard("gas")
const testOpcodesRegressions = opcodeShard("regressions")

export const Package = S.Package({
  defaultVisibility: "public",
  targets: {
    "zig-fmt-sources": zigFmtSources,
    "zig-ast-sources": zigAstSources,
    "zig-core-sources": zigCoreSources,
    "rust-crate-sources": rustCrateSources,
    "c-api-sources": cApiSources,
    "lean-sources": leanSources,
    "smt-sources": smtSources,
    "memory-audit-sources": memoryAuditSources,
    "chains-sources": chainsSources,
    "layer2-sources": layer2Sources,
    "jit-sources": jitSources,
    "foundry-link-sources": foundryLinkSources,
    "zig-test-sources": zigTestSources,
    "bench-sources": benchSources,
    "evm2-benchmark-sources": evm2BenchmarkSources,
    "evm2-report-sources": evm2ReportSources,
    "c-sdk-sources": cSdkSources,
    "ts-sdk-sources": tsSdkSources,
    "verify-sources": verifySources,
    "docs-sources": docsSources,
    "arbitrum-docs-sources": arbitrumDocsSources,
    "wiki-sources": wikiSources,
    "uphill-sources": uphillSources,
    "factory-sources": factorySources,
    "review-gates-sources": reviewGatesSources,
    "factory-tool-sources": factoryToolSources,
    "vibelang-sources": vibelangSources,
    "mcp-sources": mcpSources,

    // Factory projection checks
    "factory-write": S.FactoryProjection({ mode: "write" }),
    "factory-check": S.FactoryProjection({ mode: "check" }),

    // Fast static hygiene checks (all individually cached on tight closures)
    "zig-fmt": zigFmt,
    "zig-ast-check": zigAstCheck,
    "tigerstyle-check": tigerstyleCheck,
    "memory-audit": memoryAudit,
    "c-abi-parity": cAbiParity,
    "lean-hygiene": leanHygiene,
    "smt-pin-check": smtPinCheck,
    "unit-test-inventory": unitTestInventory,
    "test-inventory": testInventory,
    "review-gates": reviewGates,
    "vibelang-check": vibelangCheck,
    "test-mcp": testMcp,
    "self-improve-check": selfImproveCheck,
    "fast-check": S.Suite({
      tests: [
        zigFmt,
        zigAstCheck,
        tigerstyleCheck,
        memoryAudit,
        cAbiParity,
        leanHygiene,
        smtPinCheck,
        unitTestInventory,
        testInventory,
        checkObservability,
        reviewGates,
        vibelangCheck,
        testMcp,
        selfImproveCheck,
        wikiCheck,
        testFactoryFast
      ],
      exclusive: true
    }),

    // Core build and FFI artifacts
    build,
    "ffi-shared": ffiShared,
    "evmc-shared": evmcShared,

    // Rust workspace tests (keyed strictly on Rust crate sources, never Zig!)
    "cargo-test": S.Shell.Test({
      summary: "Rust workspace unit tests (lib/ark, lib/foundry-compilers)",
      bin: S.Host.bin("cargo"),
      args: ["test", "--locked"],
      tools: [S.Host.bin("rustc"), S.Host.bin("cc")],
      env,
      sandbox: "none",
      timeout: "30m",
      data: [rustCrateSources]
    }),

    // Self-contained Zig EVM suites + parallel sharded opcode differential targets
    "test-unit": step("test-unit"),
    "test-opcodes": step("test-opcodes"),
    "test-opcodes-core": testOpcodesCore,
    "test-opcodes-stack-system": testOpcodesStackSystem,
    "test-opcodes-forks": testOpcodesForks,
    "test-opcodes-gas": testOpcodesGas,
    "test-opcodes-regressions": testOpcodesRegressions,
    "opcodes-sharded": S.Suite({
      tests: [
        testOpcodesCore,
        testOpcodesStackSystem,
        testOpcodesForks,
        testOpcodesGas,
        testOpcodesRegressions
      ],
      exclusive: true
    }),
    "test-modexp": step("test-modexp"),
    "test-precompiles": step("test-precompiles"),
    "test-fusions": step("test-fusions"),
    "test-layer2": S.Shell.Test({
      ...zigCommon,
      summary: "Layer 2 (Base Bedrock-Denim, OP Stack, Arbitrum) unit & real-EVM host tests",
      args: ["build", "test-layer2"],
      data: [layer2Sources, zigCoreSources, build]
    }),
    "test-chains": S.Shell.Test({
      ...zigCommon,
      summary: "Multi-chain EVM framework & 20-chain unit and E2E host tests",
      args: ["build", "test-chains"],
      data: [chainsSources, zigCoreSources, build]
    }),
    "test-bench": step("test-bench", benchSources),
    "test-evm2-bench": S.Shell.Test({
      bin: S.Host.bin("node"),
      args: ["--test", "bench/evm2.test.mjs"],
      data: [evm2BenchmarkSources],
      sandbox: "none",
      timeout: "1m"
    }),
    // Re-hashes the served gzip evidence and fails if any generated report is stale.
    "evm2-report-fresh": S.Shell.Test({
      bin: S.Host.bin("node"),
      args: ["bench/evm2-publish.mjs", "--check"],
      data: [evm2BenchmarkSources, evm2ReportSources],
      sandbox: "none",
      timeout: "1m"
    }),
    "test-integration": step("test-integration"),
    "test-evmc": step("test-evmc"),
    "test-fuzz": S.Shell.Test({
      ...zigCommon,
      args: ["build", "test-fuzz", "-j1", "-Doptimize=ReleaseFast", "-Dstrip=true"],
      data: [zigTestSources, build]
    }),
    "test-jit": S.Shell.Test({
      ...zigCommon,
      summary: "Native AArch64/x86_64 JIT compiler and Ski-Rental admission tests",
      args: ["build", "test-jit"],
      data: [jitSources, zigCoreSources, build],
      exclusive: true
    }),

    // SDK and FFI link tests
    "test-foundry-link": S.Shell.Test({
      summary: "Foundry Linux archive regression (#815)",
      bin: S.Host.bin("node"),
      args: ["--test", ".smithers/tests/foundry-link.test.mjs"],
      tools: [S.Host.bin("zig")],
      env,
      sandbox: "none",
      timeout: "10m",
      data: [foundryLinkSources]
    }),
    "test-c-sdk": S.Shell.Test({
      bin: S.Host.bin("make"),
      args: ["-f", "sdks/c/Makefile", "-o", "build-core", "test"],
      tools: [S.Host.bin("cc")],
      env,
      sandbox: "none",
      timeout: "10m",
      data: [cSdkSources, ffiShared]
    }),
    "test-ts-sdk": S.Shell.Test({
      bin: S.Host.bin("sh"),
      args: [
        "-eu",
        "-c",
        "cd sdks/typescript && bun scripts/copy-native.ts && bun run build && bun run typecheck && bun test && npm run test:node && bun run test:napi && bun run lint:package"
      ],
      tools: [S.Host.bin("bun"), S.Host.bin("node")],
      env,
      sandbox: "none",
      timeout: "15m",
      data: [tsSdkSources, ffiShared]
    }),

    // Official EEST state fixtures (exclusive: requires fetched fixtures)
    "state-tests": step("state-tests", zigTestSources, true),
    "state-tests-no-fusion": S.Shell.Test({
      ...zigCommon,
      args: ["build", "state-tests", "-Devm-enable-fusion=false"],
      data: [zigTestSources, build],
      exclusive: true
    }),

    // Formal verification targets (exclusive: requires external provers/elan)
    "verify-smt": step("verify-smt", verifySources, true),
    "verify-ir": step("verify-ir", verifySources, true),
    "verify-lean": step("verify-lean", verifySources, true),
    "verify-zean": step("verify-zean", verifySources, true),
    "verify-ethlib": step("verify-ethlib", verifySources, true),
    "verify-lean-lint": step("verify-lean-lint", verifySources, true),
    "test-lean-diff": step("test-lean-diff", verifySources, true),

    // Factory, wiki, auth, playground, and Lighthouse audit checks
    "test-factory-fast": testFactoryFast,
    "test-factory": S.Shell.Test({
      bin: S.Host.bin("sh"),
      args: ["-eu", "-c", "node --test .smithers/tests/*.test.mjs"],
      tools: [S.Host.bin("node"), S.Host.bin("bun"), S.Host.bin("zig")],
      env,
      sandbox: "none",
      timeout: "10m",
      data: [
        factorySources,
        wikiSources,
        docsSources,
        uphillSources,
        foundryLinkSources,
        S.file("//.smithers/reports/audit.mjs"),
        S.file("//.github/workflows/ci.yml")
      ]
    }),
    "wiki-check": wikiCheck,
    "uphill-check": S.Shell.Test({
      bin: S.Host.bin("sh"),
      args: ["-eu", "-c", "PATH=\"$HOME/.uphill/bin:$HOME/.bun/bin:$PATH\" uphill check && PATH=\"$HOME/.uphill/bin:$HOME/.bun/bin:$PATH\" uphill --compact"],
      tools: [S.Host.bin("bun"), S.Host.bin("zig")],
      env,
      sandbox: "none",
      timeout: "10m",
      data: [uphillSources, factorySources]
    }),
    "audit-report": S.Shell.Test({
      bin: S.Host.bin("node"),
      args: [".smithers/reports/audit.mjs", "--check"],
      tools: [S.Host.bin("bun"), S.Host.bin("zig")],
      env,
      sandbox: "none",
      timeout: "10m",
      data: [uphillSources, wikiSources, factorySources, S.file("//.smithers/reports/audit.mjs")]
    }),

    // Docs site build check (exclusive: runs Vocs)
    "docs-build": S.Shell.Test({
      bin: S.Host.bin("sh"),
      args: ["-eu", "-c", "npm --prefix docs run build && test -f docs/dist/public/llms.txt && test -f docs/dist/public/audit.html && test -f docs/dist/public/wiki.html"],
      tools: [S.Host.bin("node")],
      sandbox: "none",
      timeout: "15m",
      data: [docsSources, evm2BenchmarkSources],
      exclusive: true
    }),

    // Arbitrum public networks: names and chain IDs in the status page, the
    // layer2 README and the chain_config.zig header must match ArbitrumChain.
    "arbitrum-docs-check": S.Shell.Test({
      bin: S.Host.bin("node"),
      args: [".smithers/docs/arbitrum-networks.mjs"],
      sandbox: "none",
      timeout: "5m",
      data: [arbitrumDocsSources, S.file("//.smithers/docs/arbitrum-networks.mjs")]
    }),
    // Status page freshness against the Arbitrum code its row describes:
    // networks (chain_config), arbChainID (precompiles_sys), poster-fee
    // estimates (gas_model) and the limits it links (layer2 README).
    // Any edit to status.mdx or an input needs a review and
    // `smthrs docs //.smithers:arbitrum-status-fresh --write`.
    "arbitrum-status-fresh": S.Docs.Check({
      stamp: S.file("//.smithers/docs/arbitrum-status.stamp.json"),
      output: S.file("//docs/src/pages/status.mdx"),
      inputs: [
        S.file("//src/layer2/arbitrum/chain_config.zig"),
        S.file("//src/layer2/arbitrum/gas_model.zig"),
        S.file("//src/layer2/arbitrum/precompiles_sys.zig"),
        S.file("//src/layer2/README.md")
      ],
      producer: "maintainer review gated by .smithers/docs/arbitrum-networks.mjs"
    }),

    // Benchmarks: compile is cached; timing measurement is always fresh (manual).
    "bench-build": benchBuild,
    "bench-microarch-build": S.Shell.Build({
      ...zigCommon,
      args: ["build", "bench-microarch-build", "--prefix", "zig-out/smithers"],
      data: [benchSources],
      outDirs: ["//zig-out/smithers"]
    }),
    "test-microarch": step("test-microarch", benchSources),
    "check-observability": checkObservability,
    "test-devx-scripts": S.Shell.Test({
      bin: S.Host.bin("python3"),
      args: ["-m", "unittest", "scripts/test_arch_profile.py", "scripts/test_check_observability.py", "scripts/test_perf_toolkit.py"],
      sandbox: "none",
      timeout: "2m",
      data: [
        S.file("//scripts/arch-profile.py"),
        S.file("//scripts/bench-gen.py"),
        S.file("//scripts/check-observability.py"),
        S.file("//scripts/test_arch_profile.py"),
        S.file("//scripts/test_check_observability.py"),
        S.file("//scripts/perf-toolkit.py"),
        S.file("//scripts/test_perf_toolkit.py"),
        S.file("//scripts/perf-samples/perf-report-sample.txt"),
        S.file("//scripts/perf-samples/perf-stat-hw-sample.txt"),
        S.file("//scripts/perf-samples/sw-cache-sample.json"),
        S.file("//scripts/perf-samples/objdump-elf64-sample.txt")
      ]
    }),
    bench: S.Shell.Run({
      shell: "zig-out/smithers/bin/guillotine-bench",
      sandbox: "none",
      timeout: "30m",
      data: [benchBuild],
      manual: true
    })
  }
})
