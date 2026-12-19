import { $catchExpression } from "vibelang-runtime/internal";
import * as Effect_1 from "effect/Effect";
import * as runtime from "vibelang-runtime/internal";
// Guillotine Codebase Agent MCP Tool Catalog & Implementations in VibeLang.
//
// Provides 14 high-signal, structured, token-efficient tools specifically built
// for AI coding agents working on Guillotine EVM (Zig 0.17.1, 4-tier formal
// verification, MEMORY.md audit, Top-20 EVM chains, JIT/microarch benchmarks,
// Bazel-like Smithers incremental targets, evals, and self-improving factory).
import * as Effect from "effect/Effect";
import * as Host from "../vibelang/host-fs.js";
import { analyzeFactory } from "../vibelang/self-improve.js";
export const TOOL_CATALOG = [
    {
        name: "guillotine_repo_map",
        description: "Return a concise architectural map of Guillotine EVM: subsystems, Zig 0.17.1 toolchain, build/test steps, formal verification tiers, and protected paths.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: { type: "object", properties: {}, additionalProperties: false }
    },
    {
        name: "guillotine_affected_targets",
        description: "Bazel-like impact analysis: maps modified files (explicit list or live `jj diff --name-only`) to exact minimal Smithers targets, Zig test suites, SMT pins, and review gates.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            properties: {
                files: {
                    type: "array",
                    items: { type: "string" },
                    description: "Optional workspace-relative file paths. Omit to inspect live jj working-copy changes."
                },
                includeSmthrsPlan: {
                    type: "boolean",
                    description: "When true, also invoke `scripts/smthrs affected test --plan --format json`."
                }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_run_target",
        description: "Execute one validated Smithers Bazel target label (//.smithers:<name> or //evals:<name>) with content-addressed caching and return hit/ran status, durationMs, and key.",
        annotations: { readOnlyHint: false, idempotentHint: true },
        inputSchema: {
            type: "object",
            required: ["label"],
            properties: {
                label: {
                    type: "string",
                    description: "Exact Smithers target label matching ^//(\\.smithers|evals):[a-z0-9-]+$"
                },
                verb: {
                    type: "string",
                    enum: ["test", "build", "lint", "docs", "target"],
                    description: "Smithers verb to invoke (default: test)."
                }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_explain_cache",
        description: "Explain a Smithers target's SHA-256 cache key, cacheability, dependencies, declared inputs, and local cache state via `scripts/smthrs explain`.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            required: ["label"],
            properties: {
                label: {
                    type: "string",
                    description: "Exact Smithers target label matching ^//(\\.smithers|evals):[a-z0-9-]+$"
                }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_preflight_gates",
        description: "Run Guillotine's fast deterministic static gates (review-gates, tigerstyle, memory-audit, c-abi-parity, lean-hygiene, smt-pins, observability) and return structured pass/fail fixes.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            properties: {
                gates: {
                    type: "array",
                    items: {
                        type: "string",
                        enum: ["review-gates", "tigerstyle", "memory-audit", "c-abi-parity", "lean-hygiene", "smt-pins", "observability"]
                    },
                    description: "Optional subset of gates to run (defaults to all 7)."
                }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_inspect_bytecode",
        description: "Analyze EVM bytecode for Guillotine dispatch schedule fusions (PUSH_MSTORE, ISZERO_JUMPI, etc.) or run a bounded sandboxed call via `.smithers/playground/run.mjs`.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            required: ["bytecode"],
            properties: {
                bytecode: { type: "string", description: "0x-prefixed hex bytecode to analyze or execute." },
                mode: { type: "string", enum: ["analyze", "exec"], description: "Operation mode (default: analyze)." },
                hardfork: { type: "string", description: "EVM hardfork name (default: OSAKA)." },
                calldata: { type: "string", description: "Optional 0x-prefixed calldata for exec mode." },
                gas: { type: "number", description: "Optional bounded gas limit for exec mode." }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_memory_audit",
        description: "Query `MEMORY.md` and `scripts/check-memory-audit.py` for allocation/deinit ownership scopes, proof tiers (FV/FUZZ/TEST/ARG), and optional per-file lookup.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            properties: {
                filter: { type: "string", description: "Optional file path or substring to filter MEMORY.md entries." },
                runChecker: { type: "boolean", description: "Run live check-memory-audit.py --stats (default: true)." }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_verify_status",
        description: "Inspect Guillotine's 4-tier formal verification stack (Zean, EthLib, Lean 4, SMT model_pins.json, LLVM IR) and map Zig source files to affected SMT pins and Lean proofs.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            properties: {
                file: { type: "string", description: "Optional workspace-relative Zig source file (e.g. src/core/verified_ops.zig) to look up its pinned SMT theorems." }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_chain_matrix",
        description: "List Top-20 EVM chains and Layer 2 adapters with directory conformance status, or render the full production onboarding brief for a specific chain slug.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            properties: {
                chain: { type: "string", description: "Optional chain slug (e.g. polygon, bsc, monad, avalanche) to inspect and render its onboarding brief." }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_perf_audit",
        description: "Verify published cross-EVM benchmark receipts (`bench/evm2-publish.mjs --check`), list committed microarch baselines, and check handler ASM/size audit tools.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            properties: {
                checkReceipts: { type: "boolean", description: "Run evm2-publish.mjs --check to verify gzip evidence digests (default: true)." }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_lighthouse_opportunities",
        description: "Read Uphill Lighthouse telemetry (`.smithers/reports/audit-summary.json`) to list per-category scores and top highest-ROI improvement opportunities.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            properties: {
                category: {
                    type: "string",
                    enum: ["safety", "style", "footprint", "verification", "documentation", "factory"],
                    description: "Optional category filter."
                },
                limit: { type: "number", description: "Maximum opportunities to return (default: 10)." }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_eval_status",
        description: "List all Smithers eval suites (`evals/*.eval.ts`), committed baselines (`evals/*.baseline.json`), and DevX eval cases, with optional live self-check execution.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            properties: {
                runSelfCheck: { type: "boolean", description: "When true, run `node evals/validate-suite.mjs` and `node evals/runner.mjs --self-check`." }
            },
            additionalProperties: false
        }
    },
    {
        name: "guillotine_factory_catalog",
        description: "Inspect `.smithers/factory.json`: VibeLang workflows, agent flows, scheduled/event triggers, dispatch rules, issue views, and person-only approval boundaries.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: { type: "object", properties: {}, additionalProperties: false }
    },
    {
        name: "guillotine_self_improve",
        description: "Run Guillotine's VibeLang self-improving factory analyzer live over Uphill scores, eval baselines, review gates, target graph health, and jj history to get ranked factory upgrades.",
        annotations: { readOnlyHint: true, idempotentHint: true },
        inputSchema: {
            type: "object",
            properties: {
                writeReport: { type: "boolean", description: "Persist updated JSON/Markdown reports under .smithers/reports/ (default: false)." }
            },
            additionalProperties: false
        }
    }
];
const SAFE_LABEL_RE = /^\/\/(?:\.smithers|evals):[a-z0-9-]+$/;
const SAFE_CHAIN_RE = /^[a-z0-9_]+$/;
const SAFE_HEX_RE = /^0x[0-9a-fA-F]*$/;
const SAFE_HARDFORK_RE = /^[A-Z0-9_]{2,32}$/;
function classifyAffectedFiles(files) {
    const targets = new Set();
    const zigCmds = new Set();
    const gates = new Set();
    const subsystems = new Set();
    for (const raw of files) {
        const f = raw.trim().replaceAll("\\", "/");
        if (f.length === 0)
            continue;
        if (f.startsWith("src/jit/") || f.startsWith("test/jit/")) {
            subsystems.add("jit");
            targets.add("//.smithers:test-jit");
            targets.add("//.smithers:tigerstyle-check");
            targets.add("//.smithers:memory-audit");
            targets.add("//.smithers:smt-pin-check");
            zigCmds.add("zig build test-jit");
            gates.add("tigerstyle");
            gates.add("memory-audit");
            gates.add("smt-pins");
        }
        else if (f.startsWith("src/chains/") || f.startsWith("test/fuzz/chains/") || f === "src/chains_package.zig") {
            subsystems.add("chains");
            targets.add("//.smithers:test-chains");
            targets.add("//.smithers:review-gates");
            targets.add("//.smithers:memory-audit");
            zigCmds.add("zig build test-chains");
            gates.add("review-gates");
            gates.add("memory-audit");
            gates.add("tigerstyle");
        }
        else if (f.startsWith("src/layer2/") || f === "src/layer2_package.zig") {
            subsystems.add("layer2");
            targets.add("//.smithers:test-layer2");
            targets.add("//.smithers:arbitrum-docs-check");
            targets.add("//.smithers:arbitrum-status-fresh");
            zigCmds.add("zig build test-layer2");
            gates.add("tigerstyle");
            gates.add("memory-audit");
        }
        else if (f.startsWith("src/evm_c_api") || f.startsWith("src/evmc_") || f.startsWith("sdks/c/")) {
            subsystems.add("c-api");
            targets.add("//.smithers:c-abi-parity");
            targets.add("//.smithers:test-evmc");
            targets.add("//.smithers:test-c-sdk");
            zigCmds.add("zig build test-evmc");
            gates.add("c-abi-parity");
            gates.add("memory-audit");
        }
        else if (f.startsWith("sdks/typescript/")) {
            subsystems.add("ts-sdk");
            targets.add("//.smithers:test-ts-sdk");
        }
        else if (f.startsWith("lib/ark/") || f.startsWith("lib/foundry-compilers/") || f === "Cargo.toml" || f === "Cargo.lock") {
            subsystems.add("rust-ffi");
            targets.add("//.smithers:cargo-test");
            targets.add("//.smithers:memory-audit");
            gates.add("memory-audit");
        }
        else if (f.startsWith("verify/lean/") || f.startsWith("zean")) {
            subsystems.add("formal-lean");
            targets.add("//.smithers:lean-hygiene");
            targets.add("//.smithers:verify-lean");
            gates.add("lean-hygiene");
        }
        else if (f.startsWith("verify/smt/")) {
            subsystems.add("formal-smt");
            targets.add("//.smithers:smt-pin-check");
            targets.add("//.smithers:verify-smt");
            gates.add("smt-pins");
        }
        else if (f.startsWith(".smithers/wiki/")) {
            subsystems.add("wiki");
            targets.add("//.smithers:wiki-check");
            targets.add("//.smithers:test-factory-fast");
        }
        else if (f.startsWith(".smithers/")) {
            subsystems.add("factory");
            targets.add("//.smithers:factory-check");
            targets.add("//.smithers:vibelang-check");
            targets.add("//.smithers:test-mcp");
            targets.add("//.smithers:test-factory-fast");
            targets.add("//.smithers:review-gates");
            gates.add("review-gates");
        }
        else if (f.startsWith("evals/")) {
            subsystems.add("evals");
            targets.add("//evals:check-suite");
            targets.add("//evals:self-check");
            targets.add("//evals:smthrs-evals");
            targets.add("//.smithers:review-gates");
            gates.add("review-gates");
        }
        else if (f.startsWith("docs/") || f.endsWith(".md")) {
            subsystems.add("docs");
            targets.add("//.smithers:test-factory-fast");
            targets.add("//.smithers:arbitrum-docs-check");
            if (f === "MEMORY.md") {
                targets.add("//.smithers:memory-audit");
                gates.add("memory-audit");
            }
        }
        else if (f.startsWith("bench/")) {
            subsystems.add("bench");
            targets.add("//.smithers:test-bench");
            targets.add("//.smithers:test-microarch");
            targets.add("//.smithers:test-evm2-bench");
            targets.add("//.smithers:evm2-report-fresh");
            zigCmds.add("zig build test-bench");
        }
        else if (f.startsWith("src/") || f.startsWith("test/") || f === "build.zig") {
            subsystems.add("core-evm");
            targets.add("//.smithers:fast-check");
            targets.add("//.smithers:build");
            targets.add("//.smithers:test-unit");
            targets.add("//.smithers:opcodes-sharded");
            zigCmds.add("zig build check && zig build && zig build test-opcodes");
            gates.add("tigerstyle");
            gates.add("memory-audit");
            gates.add("smt-pins");
            gates.add("review-gates");
        }
        else if (f.startsWith(".github/workflows/")) {
            subsystems.add("ci-workflows");
            targets.add("//.smithers:review-gates");
            targets.add("//.smithers:check-observability");
            targets.add("//.smithers:test-factory-fast");
            gates.add("review-gates");
            gates.add("observability");
        }
        else {
            subsystems.add("misc");
            targets.add("//.smithers:review-gates");
            gates.add("review-gates");
        }
    }
    return {
        smthrsTargets: [...targets].sort(),
        zigCommands: [...zigCmds].sort(),
        fastGates: [...gates].sort(),
        subsystems: [...subsystems].sort()
    };
}
function toolRepoMap(root) {
    return Effect_1.gen(function* toolRepoMap() {
        const factoryRaw = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readJson(root, ".smithers/factory.json"); }); })(), () => Effect_1.sync(() => { return null; }));
        const auditRaw = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readJson(root, ".smithers/reports/audit-summary.json"); }); })(), () => Effect_1.sync(() => { return null; }));
        const zon = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText(root, "build.zig.zon"); }); })(), () => Effect_1.sync(() => { return ""; }));
        const verMatch = /\.version\s*=\s*"([^"]+)"/.exec(zon);
        const zigMatch = /\.minimum_zig_version\s*=\s*"([^"]+)"/.exec(zon);
        const chains = (yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.listDir(root, "src/chains"); }); })(), () => Effect_1.sync(() => { return []; }))).filter((entry) => !entry.includes("."));
        const factoryObj = (factoryRaw && typeof factoryRaw === "object" ? factoryRaw : {});
        const auditObj = (auditRaw && typeof auditRaw === "object" ? auditRaw : {});
        return {
            ok: true,
            summary: `Guillotine v${verMatch?.[1] ?? "unknown"} (Zig ${zigMatch?.[1] ?? "0.17.1"}): ${chains.length} chains, ${factoryObj.flows?.length ?? 0} flows, Uphill ${auditObj.compositeScore ?? "n/a"}/100`,
            data: {
                version: verMatch?.[1] ?? "unknown",
                zigVersion: zigMatch?.[1] ?? "0.17.1",
                vcs: "jj (Jujutsu mandatory; never invoke raw git CLI)",
                essentialCommands: {
                    fastStaticGate: "zig build check",
                    cachedFastSuite: "scripts/smthrs test //.smithers:fast-check",
                    affectedTests: "scripts/smthrs affected test",
                    buildAndOpcodes: "zig build && zig build test-opcodes",
                    shardedOpcodes: "scripts/smthrs test //.smithers:opcodes-sharded",
                    memoryAudit: "zig build check-memory-audit",
                    reviewGates: "python3 scripts/check-review-gates.py --stats",
                    smthrsEvals: "node evals/run-smthrs-evals.mjs --compare",
                    selfImprove: "node .smithers/vibelang/compiled/self-improve-cli.js --json"
                },
                subsystems: {
                    coreEvm: "src/evm.zig, src/frame/, src/instructions/, src/preprocessor/, src/storage/, src/core/",
                    nativeJit: "src/jit/ (AArch64 + x86_64 Tier 2, Ski-Rental admission, opt-in LLVM 23 Tier 3)",
                    blockStm: "src/block/ (deterministic parallel block execution)",
                    layer2: "src/layer2/ (Base Bedrock-Denim, OP Stack Bedrock-Jovian, Arbitrum Nitro)",
                    multiChain: `src/chains/ (${chains.length} chain adapters: ${chains.join(", ")})`,
                    formalVerification: "verify/lean/ (GuillotineVerify, GuillotineSpec, GuillotineZean, GuillotineEthLib), verify/smt/, verify/ir/",
                    sdks: "src/evm_c_api*.zig, src/evmc_c_api.zig, sdks/c/, sdks/typescript/",
                    factory: ".smithers/ (VibeLang workflows, Bazel PACKAGE.ts, evals/, Agent MCP)"
                },
                protectedPaths: factoryObj.github?.protectedPaths ?? [],
                verificationScorecard: auditObj.verificationScorecard ?? null
            }
        };
    });
}
function toolAffectedTargets(root, args) {
    return Effect_1.gen(function* toolAffectedTargets() {
        const explicitFiles = Array.isArray(args["files"])
            ? args["files"].filter((x) => typeof x === "string")
            : null;
        let files = explicitFiles ?? [];
        let source = "explicit";
        if (explicitFiles === null) {
            source = "jj-working-copy";
            const diffRes = yield* Host.runCommand(root, "jj", ["--no-pager", "diff", "--name-only"]);
            files = diffRes.exitCode === 0
                ? diffRes.stdout.split("\n").map((s) => s.trim()).filter((s) => s.length > 0)
                : [];
        }
        const impact = classifyAffectedFiles(files);
        let smthrsPlan = null;
        if (args["includeSmthrsPlan"] === true) {
            const planRes = yield* Host.runCommand(root, "scripts/smthrs", ["affected", "test", "--plan", "--format", "json"], 60_000);
            smthrsPlan = Host.parseJsonSafe(planRes.stdout) ?? { exitCode: planRes.exitCode, stderr: planRes.stderr.slice(0, 600) };
        }
        return {
            ok: true,
            summary: `Affected analysis (${source}): ${files.length} file(s) -> ${impact.smthrsTargets.length} Smithers target(s), subsystems=[${impact.subsystems.join(", ")}]`,
            data: { source, files, ...impact, smthrsPlan }
        };
    });
}
function toolRunTarget(root, args) {
    return Effect_1.gen(function* toolRunTarget() {
        const label = typeof args["label"] === "string" ? args["label"] : "";
        if (!SAFE_LABEL_RE.test(label)) {
            const quotedLabel = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Effect.try(() => JSON.stringify(label)); }); })(), () => Effect_1.sync(() => { return "<unprintable>"; }));
            return {
                ok: false,
                summary: `Refused invalid target label ${quotedLabel}`,
                data: { error: "Label must match ^//(\\.smithers|evals):[a-z0-9-]+$" }
            };
        }
        const rawVerb = typeof args["verb"] === "string" ? args["verb"] : "test";
        const verb = rawVerb === "build" || rawVerb === "lint" || rawVerb === "docs" || rawVerb === "target" ? rawVerb : "test";
        const res = yield* Host.runCommand(root, "scripts/smthrs", [verb, label, "--format", "json"], 180_000);
        const parsed = Host.parseJsonSafe(res.stdout);
        return {
            ok: res.exitCode === 0,
            summary: `smthrs ${verb} ${label}: ${res.exitCode === 0 ? "PASS" : "FAIL"} (exit ${res.exitCode})`,
            data: parsed ?? { exitCode: res.exitCode, stdout: res.stdout.slice(0, 4000), stderr: res.stderr.slice(0, 2000) }
        };
    });
}
function toolExplainCache(root, args) {
    return Effect_1.gen(function* toolExplainCache() {
        const label = typeof args["label"] === "string" ? args["label"] : "";
        if (!SAFE_LABEL_RE.test(label)) {
            const quotedLabel = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Effect.try(() => JSON.stringify(label)); }); })(), () => Effect_1.sync(() => { return "<unprintable>"; }));
            return {
                ok: false,
                summary: `Refused invalid target label ${quotedLabel}`,
                data: { error: "Label must match ^//(\\.smithers|evals):[a-z0-9-]+$" }
            };
        }
        const res = yield* Host.runCommand(root, "scripts/smthrs", ["explain", label, "--format", "json"], 60_000);
        const parsed = Host.parseJsonSafe(res.stdout);
        return {
            ok: res.exitCode === 0,
            summary: parsed?.cache
                ? `${label}: cacheable=${String(parsed.cache.cacheable)} local=${parsed.cache.local ?? "unknown"} key=${(parsed.cache.key ?? "").slice(0, 12)}`
                : `smthrs explain ${label} exited ${res.exitCode}`,
            data: parsed ?? { exitCode: res.exitCode, stdout: res.stdout.slice(0, 3000), stderr: res.stderr.slice(0, 1500) }
        };
    });
}
function toolPreflightGates(root, args) {
    return Effect_1.gen(function* toolPreflightGates() {
        const requested = Array.isArray(args["gates"])
            ? new Set(args["gates"].filter((x) => typeof x === "string"))
            : null;
        const gateSpecs = [
            { id: "review-gates", bin: "python3", argv: ["scripts/check-review-gates.py", "--stats"] },
            { id: "tigerstyle", bin: "python3", argv: ["scripts/check-tigerstyle.py", "--stats"] },
            { id: "memory-audit", bin: "python3", argv: ["scripts/check-memory-audit.py", "--stats"] },
            { id: "c-abi-parity", bin: "python3", argv: ["scripts/check-c-abi-parity.py", "--stats"] },
            { id: "lean-hygiene", bin: "python3", argv: ["scripts/check-lean-hygiene.py", "--stats"] },
            { id: "smt-pins", bin: "python3", argv: ["verify/smt/run_smt_suite.py", "--check-pins"] },
            { id: "observability", bin: "python3", argv: ["scripts/check-observability.py", "--stats"] }
        ];
        const selected = gateSpecs.filter((g) => requested === null || requested.has(g.id));
        const results = [];
        let allOk = true;
        for (const spec of selected) {
            const res = yield* Host.runCommand(root, spec.bin, spec.argv, 60_000);
            const ok = res.exitCode === 0;
            if (!ok)
                allOk = false;
            results.push({
                gate: spec.id,
                ok,
                output: (res.stdout + (res.stderr ? `\n${res.stderr}` : "")).trim().slice(0, 1500)
            });
        }
        const passedCount = results.filter((r) => r.ok).length;
        return {
            ok: allOk,
            summary: `Preflight gates: ${passedCount}/${results.length} passed`,
            data: { allOk, passedCount, total: results.length, results }
        };
    });
}
function toolInspectBytecode(root, args) {
    return Effect_1.gen(function* toolInspectBytecode() {
        const bytecode = typeof args["bytecode"] === "string" ? args["bytecode"] : "";
        if (!SAFE_HEX_RE.test(bytecode) || bytecode.length > 8192) {
            return {
                ok: false,
                summary: "Invalid bytecode: must be 0x-prefixed hex (<= 8192 chars)",
                data: { error: "Invalid bytecode hex" }
            };
        }
        const mode = args["mode"] === "exec" ? "exec" : "analyze";
        const rawFork = typeof args["hardfork"] === "string" ? args["hardfork"] : "OSAKA";
        const hardfork = SAFE_HARDFORK_RE.test(rawFork) ? rawFork : "OSAKA";
        const payload = { mode, bytecode, hardfork };
        if (typeof args["calldata"] === "string" && SAFE_HEX_RE.test(args["calldata"])) {
            payload["calldata"] = args["calldata"];
        }
        if (typeof args["gas"] === "number" && Number.isFinite(args["gas"]) && args["gas"] > 0) {
            payload["gas"] = Math.min(10_000_000, Math.floor(args["gas"]));
        }
        const res = yield* Host.runCommand(root, "node", [".smithers/playground/run.mjs", Host.stringifyJson(payload).trim()], 15_000);
        const parsed = Host.parseJsonSafe(res.stdout);
        const ok = res.exitCode === 0 && parsed !== undefined && parsed.error === undefined;
        return {
            ok,
            summary: ok
                ? `Bytecode ${mode} (${hardfork}): ${parsed.instructionCount ?? 0} instructions, ${parsed.fusions?.length ?? 0} detected fusions`
                : `Bytecode ${mode} failed: ${parsed?.error ?? res.stderr.slice(0, 200)}`,
            data: parsed ?? { exitCode: res.exitCode, stdout: res.stdout, stderr: res.stderr }
        };
    });
}
function toolMemoryAudit(root, args) {
    return Effect_1.gen(function* toolMemoryAudit() {
        const filter = typeof args["filter"] === "string" ? args["filter"].trim() : "";
        const runChecker = args["runChecker"] !== false;
        const checkerRes = runChecker
            ? yield* Host.runCommand(root, "python3", ["scripts/check-memory-audit.py", "--stats"], 60_000) : { exitCode: 0, stdout: "", stderr: "" };
        const memoryMd = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText(root, "MEMORY.md"); }); })(), () => Effect_1.sync(() => { return ""; }));
        const matchingLines = filter.length > 0
            ? memoryMd.split("\n").filter((l) => l.toLowerCase().includes(filter.toLowerCase())).slice(0, 60)
            : memoryMd.split("\n").slice(0, 40);
        return {
            ok: checkerRes.exitCode === 0,
            summary: checkerRes.stdout.trim() || `MEMORY.md lookup (${matchingLines.length} lines matched)`,
            data: {
                checkerOk: checkerRes.exitCode === 0,
                statsLine: checkerRes.stdout.trim(),
                filter: filter || null,
                matches: matchingLines
            }
        };
    });
}
function toolVerifyStatus(root, args) {
    return Effect_1.gen(function* toolVerifyStatus() {
        const fileFilter = typeof args["file"] === "string" ? args["file"].trim() : "";
        const pinsRaw = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readJson(root, "verify/smt/model_pins.json"); }); })(), () => Effect_1.sync(() => { return ({}); }));
        const pinsObj = (pinsRaw && typeof pinsRaw === "object" ? pinsRaw : {});
        const allKeys = Object.keys(pinsObj).sort();
        const matchedPins = fileFilter.length > 0
            ? allKeys.filter((k) => k.startsWith(`${fileFilter}::`) || k.includes(fileFilter))
            : [];
        const leanFiles = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.listFilesRecursive(root, "verify/lean", ".lean"); }); })(), () => Effect_1.sync(() => { return []; }));
        const smtFiles = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.listFilesRecursive(root, "verify/smt", ".smt2"); }); })(), () => Effect_1.sync(() => { return []; }));
        const zeanDoc = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readJson(root, "zean.outputs.json"); }); })(), () => Effect_1.sync(() => { return null; }));
        return {
            ok: true,
            summary: `Formal verification: ${leanFiles.length} Lean files, ${smtFiles.length} SMT proofs, ${allKeys.length} source pins${fileFilter ? ` (${matchedPins.length} pins match ${fileFilter})` : ""}`,
            data: {
                leanFileCount: leanFiles.length,
                smtFileCount: smtFiles.length,
                smtSourcePinCount: allKeys.length,
                fileFilter: fileFilter || null,
                matchedPins: matchedPins.slice(0, 80),
                zeanOutputs: zeanDoc
            }
        };
    });
}
function toolChainMatrix(root, args) {
    return Effect_1.gen(function* toolChainMatrix() {
        const chainSlug = typeof args["chain"] === "string" ? args["chain"].trim() : "";
        const listRes = yield* Host.runCommand(root, "node", ["scripts/chains-fanout.mjs", "--list"], 20_000);
        const dirs = (yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.listDir(root, "src/chains"); }); })(), () => Effect_1.sync(() => { return []; }))).filter((entry) => !entry.includes("."));
        let prompt = null;
        if (chainSlug.length > 0) {
            if (!SAFE_CHAIN_RE.test(chainSlug)) {
                const quotedSlug = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Effect.try(() => JSON.stringify(chainSlug)); }); })(), () => Effect_1.sync(() => { return "<unprintable>"; }));
                return { ok: false, summary: `Invalid chain slug ${quotedSlug}`, data: { error: "Invalid slug" } };
            }
            const promptRes = yield* Host.runCommand(root, "node", ["scripts/chains-fanout.mjs", "--prompt", chainSlug], 20_000);
            prompt = promptRes.exitCode === 0 ? promptRes.stdout : promptRes.stderr;
        }
        return {
            ok: listRes.exitCode === 0,
            summary: `Multi-chain matrix: ${dirs.length} implemented chain directories under src/chains/${chainSlug ? ` (inspected ${chainSlug})` : ""}`,
            data: {
                implementedDirs: dirs,
                manifestMarkdown: listRes.stdout.trim(),
                chainPrompt: prompt
            }
        };
    });
}
function toolPerfAudit(root, args) {
    return Effect_1.gen(function* toolPerfAudit() {
        const checkReceipts = args["checkReceipts"] !== false;
        const evm2Res = checkReceipts
            ? yield* Host.runCommand(root, "node", ["bench/evm2-publish.mjs", "--check"], 30_000) : { exitCode: 0, stdout: "skipped", stderr: "" };
        const baselines = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.listDir(root, "bench/microarch_baselines"); }); })(), () => Effect_1.sync(() => { return []; }));
        const hasAsmAudit = yield* Host.pathExists(root, "scripts/audit-handler-asm.py");
        const hasArchProfile = yield* Host.pathExists(root, "scripts/arch-profile.py");
        const hasWasmAnalyze = yield* Host.pathExists(root, "scripts/wasm-analyze.py");
        return {
            ok: evm2Res.exitCode === 0,
            summary: `Perf audit: evm2 receipts=${evm2Res.exitCode === 0 ? "OK" : "STALE"}, microarch baselines=${baselines.length}`,
            data: {
                evm2ReceiptsOk: evm2Res.exitCode === 0,
                evm2Output: (evm2Res.stdout + evm2Res.stderr).trim(),
                microarchBaselines: baselines,
                tools: {
                    handlerAsmAudit: hasAsmAudit ? "scripts/audit-handler-asm.py" : null,
                    archProfile: hasArchProfile ? "scripts/arch-profile.py" : null,
                    wasmAnalyze: hasWasmAnalyze ? "scripts/wasm-analyze.py" : null
                }
            }
        };
    });
}
function toolLighthouseOpportunities(root, args) {
    return Effect_1.gen(function* toolLighthouseOpportunities() {
        const auditRaw = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readJson(root, ".smithers/reports/audit-summary.json"); }); })(), () => Effect_1.sync(() => { return null; }));
        if (!auditRaw || typeof auditRaw !== "object") {
            return {
                ok: false,
                summary: "Missing .smithers/reports/audit-summary.json; run `node .smithers/reports/audit.mjs --write --run-uphill`",
                data: { error: "Missing audit summary" }
            };
        }
        const doc = auditRaw;
        const catFilter = typeof args["category"] === "string" ? args["category"] : null;
        const limit = typeof args["limit"] === "number" && args["limit"] > 0 ? Math.min(50, Math.floor(args["limit"])) : 10;
        const categories = (doc.categories ?? []).filter((c) => catFilter === null || c.name === catFilter);
        const opportunities = (doc.opportunities ?? [])
            .filter((o) => catFilter === null || o.category === catFilter)
            .slice(0, limit);
        return {
            ok: true,
            summary: `Uphill Lighthouse composite=${doc.compositeScore ?? "n/a"}/100, returned ${opportunities.length} top opportunities`,
            data: {
                compositeScore: doc.compositeScore ?? null,
                categories: categories.map((c) => ({ name: c.name, score: c.score, band: c.band })),
                opportunities
            }
        };
    });
}
function toolEvalStatus(root, args) {
    return Effect_1.gen(function* toolEvalStatus() {
        const evalFiles = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.listFilesRecursive(root, "evals"); }); })(), () => Effect_1.sync(() => { return []; }));
        const suites = evalFiles.filter((f) => f.endsWith(".eval.ts"));
        const baselines = evalFiles.filter((f) => f.endsWith(".baseline.json"));
        const suiteJsonl = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText(root, "evals/suite.jsonl"); }); })(), () => Effect_1.sync(() => { return ""; }));
        const devxCases = suiteJsonl.split("\n").filter((l) => l.trim().length > 0).length;
        let selfCheck = null;
        if (args["runSelfCheck"] === true) {
            const res = yield* Host.runCommand(root, "node", ["evals/runner.mjs", "--self-check"], 60_000);
            selfCheck = { ok: res.exitCode === 0, output: (res.stdout + res.stderr).trim().slice(0, 2000) };
        }
        return {
            ok: selfCheck === null ? true : selfCheck.ok,
            summary: `Evals: ${suites.length} Smithers suites, ${baselines.length} committed baselines, ${devxCases} DevX agent cases`,
            data: { suites, baselines, devxCases, selfCheck }
        };
    });
}
function toolFactoryCatalog(root) {
    return Effect_1.gen(function* toolFactoryCatalog() {
        const factoryDoc = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readJson(root, ".smithers/factory.json"); }); })(), () => Effect_1.sync(() => { return null; }));
        if (!factoryDoc || typeof factoryDoc !== "object") {
            return { ok: false, summary: "Missing .smithers/factory.json", data: { error: "Missing factory.json" } };
        }
        const f = factoryDoc;
        return {
            ok: true,
            summary: `Factory catalog: ${f.flows?.length ?? 0} flows/workflows, ${Object.keys(f.triggers ?? {}).length} triggers, ${f.on?.length ?? 0} dispatch rules`,
            data: {
                summary: f.summary,
                flows: f.flows ?? [],
                triggers: f.triggers ?? {},
                dispatchRules: f.on ?? [],
                issueViews: f.issueViews ?? [],
                policy: f.policy ?? null
            }
        };
    });
}
function toolSelfImprove(root, args) {
    return Effect_1.gen(function* toolSelfImprove() {
        const report = yield* analyzeFactory(root);
        if (args["writeReport"] === true) {
            yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.writeText(root, ".smithers/reports/factory-self-improve.json", Host.stringifyJson(report)); }); })(), () => Effect_1.sync(() => { return undefined; }));
        }
        return {
            ok: true,
            summary: `Factory health ${report.factoryHealthScore}/100 (${report.proposals.length} ranked proposals, top=${report.proposals[0]?.id ?? "none"})`,
            data: report
        };
    });
}
export function executeTool(root, name, args) {
    return Effect_1.gen(function* executeTool() {
        {
            const $match2 = name;
            {
                if ($match2
                    === "guillotine_repo_map") {
                    return yield* toolRepoMap(root);
                }
            }
            {
                if ($match2
                    === "guillotine_affected_targets") {
                    return yield* toolAffectedTargets(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_run_target") {
                    return yield* toolRunTarget(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_explain_cache") {
                    return yield* toolExplainCache(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_preflight_gates") {
                    return yield* toolPreflightGates(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_inspect_bytecode") {
                    return yield* toolInspectBytecode(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_memory_audit") {
                    return yield* toolMemoryAudit(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_verify_status") {
                    return yield* toolVerifyStatus(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_chain_matrix") {
                    return yield* toolChainMatrix(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_perf_audit") {
                    return yield* toolPerfAudit(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_lighthouse_opportunities") {
                    return yield* toolLighthouseOpportunities(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_eval_status") {
                    return yield* toolEvalStatus(root, args);
                }
            }
            {
                if ($match2
                    === "guillotine_factory_catalog") {
                    return yield* toolFactoryCatalog(root);
                }
            }
            {
                if ($match2
                    === "guillotine_self_improve") {
                    return yield* toolSelfImprove(root, args);
                }
            }
            return { ok: false, summary: `Unknown tool: ${name}`, data: { error: `Unknown tool ${name}` } };
        }
    });
}
