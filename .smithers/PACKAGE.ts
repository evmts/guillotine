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
  srcs: [S.glob("**", { exclude: ["cache/**", "reports/**", "node_modules/**"] })]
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

export const Package = S.Package({
  targets: {
    "zig-core-sources": zigCoreSources,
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

    // Factory projection checks
    "factory-write": S.FactoryProjection({ mode: "write" }),
    "factory-check": S.FactoryProjection({ mode: "check" }),

    // Fast static hygiene checks
    "zig-fmt": S.Shell.Test({
      bin: S.Host.bin("zig"),
      args: ["fmt", "--check", "src/", "build.zig", "bench/"],
      env,
      sandbox: "none",
      timeout: "5m",
      data: [zigCoreSources, benchSources]
    }),
    "zig-ast-check": S.Shell.Test({
      bin: S.Host.bin("sh"),
      args: [
        "-eu",
        "-c",
        "find src test -name '*.zig' -print0 | xargs -0 -n 1 zig ast-check"
      ],
      tools: [S.Host.bin("zig")],
      env,
      sandbox: "none",
      timeout: "10m",
      data: [zigTestSources]
    }),
    "tigerstyle-check": S.Shell.Test({
      bin: S.Host.bin("python3"),
      args: ["scripts/check-tigerstyle.py", "--stats"],
      sandbox: "none",
      timeout: "5m",
      data: [zigCoreSources, S.file("//scripts/check-tigerstyle.py")]
    }),
    "c-abi-parity": S.Shell.Test({
      bin: S.Host.bin("python3"),
      args: ["scripts/check-c-abi-parity.py", "--stats"],
      sandbox: "none",
      timeout: "2m",
      data: [zigCoreSources, cSdkSources, S.file("//scripts/check-c-abi-parity.py")]
    }),
    "lean-hygiene": S.Shell.Test({
      bin: S.Host.bin("sh"),
      args: [
        "-eu",
        "-c",
        "python3 scripts/check-lean-hygiene.py --stats && python3 -m unittest scripts/test_check_lean_hygiene.py"
      ],
      sandbox: "none",
      timeout: "2m",
      data: [
        verifySources,
        S.file("//scripts/check-lean-hygiene.py"),
        S.file("//scripts/test_check_lean_hygiene.py")
      ]
    }),
    "smt-pin-check": S.Shell.Test({
      bin: S.Host.bin("python3"),
      args: ["verify/smt/run_smt_suite.py", "--check-pins"],
      sandbox: "none",
      timeout: "2m",
      data: [verifySources]
    }),

    "unit-test-inventory": S.Shell.Test({
      bin: S.Host.bin("sh"),
      args: [
        "-eu",
        "-c",
        "python3 scripts/check-unit-test-inventory.py --self-test && python3 scripts/check-unit-test-inventory.py"
      ],
      tools: [S.Host.bin("python3")],
      sandbox: "none",
      timeout: "5m",
      data: [zigTestSources, S.file("//scripts/check-unit-test-inventory.py")]
    }),

    // Core build and FFI artifacts
    build,
    "ffi-shared": ffiShared,
    "evmc-shared": evmcShared,

    // Rust workspace tests
    "cargo-test": S.Shell.Test({
      bin: S.Host.bin("cargo"),
      args: ["test", "--locked"],
      tools: [S.Host.bin("rustc"), S.Host.bin("cc")],
      env,
      sandbox: "none",
      timeout: "30m",
      data: [zigCoreSources]
    }),

    // Self-contained Zig EVM suites
    "test-unit": step("test-unit"),
    "test-opcodes": step("test-opcodes"),
    "test-modexp": step("test-modexp"),
    "test-precompiles": step("test-precompiles"),
    "test-fusions": step("test-fusions"),
    "test-layer2": step("test-layer2"),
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
    "test-jit": step("test-jit", zigCoreSources, true),

    // SDK and FFI link tests
    "test-foundry-link": S.Shell.Test({
      bin: S.Host.bin("node"),
      args: ["--test", ".smithers/tests/foundry-link.test.mjs"],
      tools: [S.Host.bin("zig")],
      env,
      sandbox: "none",
      timeout: "10m",
      data: [zigCoreSources, factorySources]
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
    "test-factory": S.Shell.Test({
      bin: S.Host.bin("sh"),
      args: ["-eu", "-c", "node --test .smithers/tests/*.test.mjs"],
      tools: [S.Host.bin("node"), S.Host.bin("bun"), S.Host.bin("zig")],
      env,
      sandbox: "none",
      timeout: "10m",
      data: [factorySources, wikiSources, docsSources, uphillSources]
    }),
    "wiki-check": S.Shell.Test({
      bin: S.Host.bin("node"),
      args: [".smithers/wiki/build-feed.mjs", "--check"],
      sandbox: "none",
      timeout: "5m",
      data: [wikiSources, factorySources]
    }),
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
      data: [uphillSources, wikiSources, factorySources]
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
    "check-observability": S.Shell.Test({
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
    }),
    "test-devx-scripts": S.Shell.Test({
      bin: S.Host.bin("python3"),
      args: ["-m", "unittest", "scripts/test_arch_profile.py", "scripts/test_check_observability.py"],
      sandbox: "none",
      timeout: "2m",
      data: [
        S.file("//scripts/arch-profile.py"),
        S.file("//scripts/bench-gen.py"),
        S.file("//scripts/check-observability.py"),
        S.file("//scripts/test_arch_profile.py"),
        S.file("//scripts/test_check_observability.py")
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
