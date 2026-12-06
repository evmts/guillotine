import * as Schema from "effect/Schema";
import { $catchExpression, $schemaErrorMatcher, TaggedError } from "vibelang-runtime/internal";
import * as Effect_1 from "effect/Effect";
import * as runtime from "vibelang-runtime/internal";
// Guillotine Self-Improving Factory Analyzer in VibeLang.
//
// Collects deterministic telemetry from Uphill Lighthouse, Smithers eval suites,
// deterministic review gates, Bazel-style target graph definitions, VibeLang
// workflows, Agent MCP tools, and recent `jj` commit history to compute an
// objective Factory Health Score (0..100) and ranked, evidence-backed upgrades.
import * as Host from "./host-fs.js";
export class FactoryAnalysisError extends TaggedError("FactoryAnalysisError") {
    static {
        $schemaErrorMatcher(this, "FactoryAnalysisError", true);
    }
}
export const Proposal = Schema.Struct({
    id: Schema.String,
    priority: Schema.Literals(["P0", "P1", "P2"]),
    area: Schema.Literals(["review-gate", "evals", "ci-caching", "uphill", "vibelang-workflow", "mcp"]),
    title: Schema.String,
    evidence: Schema.String,
    action: Schema.String,
    estimatedGain: Schema.Number,
});
export const CommitMix = Schema.Struct({
    scanned: Schema.Number,
    fix: Schema.Number,
    perf: Schema.Number,
    feat: Schema.Number,
    docs: Schema.Number,
    verify: Schema.Number,
    refactor: Schema.Number,
    other: Schema.Number,
});
export const FactoryMetrics = Schema.Struct({
    vibeWorkflowCount: Schema.Number,
    tsWorkflowCount: Schema.Number,
    smthrsEvalSuites: Schema.Number,
    smthrsEvalBaselines: Schema.Number,
    devxEvalCases: Schema.Number,
    mcpToolCount: Schema.Number,
    packageTargetCount: Schema.Number,
    shardedOpcodeTargets: Schema.Number,
    reviewGatePassed: Schema.Boolean,
    reviewGateCount: Schema.Number,
    reviewGateIssues: Schema.Number,
    sdkrootCacheBusterFixed: Schema.Boolean,
    uphillCompositeScore: Schema.Number,
    uphillWeakestCategory: Schema.String,
    uphillWeakestScore: Schema.Number,
});
export const SelfImproveReport = Schema.Struct({
    schemaVersion: Schema.String,
    repository: Schema.String,
    factoryHealthScore: Schema.Number,
    metrics: FactoryMetrics,
    commitMix: CommitMix,
    proposals: Schema.Array(Proposal),
});
function classifyCommits(lines) {
    let fix = 0;
    let perf = 0;
    let feat = 0;
    let docs = 0;
    let verify = 0;
    let refactor = 0;
    let other = 0;
    let scanned = 0;
    for (const raw of lines) {
        const line = raw.trim();
        if (line.length === 0)
            continue;
        scanned += 1;
        const lower = line.toLowerCase();
        if (lower.startsWith("fix"))
            fix += 1;
        else if (lower.startsWith("perf"))
            perf += 1;
        else if (lower.startsWith("feat"))
            feat += 1;
        else if (lower.startsWith("docs"))
            docs += 1;
        else if (lower.startsWith("verify"))
            verify += 1;
        else if (lower.startsWith("refactor") || lower.startsWith("chore"))
            refactor += 1;
        else
            other += 1;
    }
    return { scanned, fix, perf, feat, docs, verify, refactor, other };
}
function countPattern(source, pattern) {
    const matches = source.match(pattern);
    return matches === null ? 0 : matches.length;
}
function scoreFactory(metrics) {
    let score = 0;
    // 1. VibeLang workflow adoption (20 pts)
    if (metrics.vibeWorkflowCount >= 10 && metrics.tsWorkflowCount === 0)
        score += 20;
    else if (metrics.vibeWorkflowCount >= 5)
        score += 14;
    else if (metrics.vibeWorkflowCount > 0)
        score += 8;
    // 2. Deterministic review gates passing (20 pts)
    if (metrics.reviewGatePassed && metrics.reviewGateCount >= 6)
        score += 20;
    else if (metrics.reviewGatePassed)
        score += 12;
    // 3. Smithers Eval coverage & baseline parity (20 pts)
    if (metrics.smthrsEvalSuites >= 5 && metrics.smthrsEvalBaselines >= metrics.smthrsEvalSuites)
        score += 20;
    else if (metrics.smthrsEvalSuites > 0 && metrics.smthrsEvalBaselines === metrics.smthrsEvalSuites)
        score += 14;
    else if (metrics.devxEvalCases >= 6)
        score += 6;
    // 4. Bazel-like incremental target graph & cache hygiene (20 pts)
    if (metrics.sdkrootCacheBusterFixed)
        score += 8;
    if (metrics.packageTargetCount >= 65)
        score += 6;
    else if (metrics.packageTargetCount >= 45)
        score += 3;
    if (metrics.shardedOpcodeTargets >= 5)
        score += 6;
    // 5. Agent MCP power (20 pts)
    if (metrics.mcpToolCount >= 12)
        score += 20;
    else if (metrics.mcpToolCount >= 6)
        score += 12;
    else if (metrics.mcpToolCount > 0)
        score += 6;
    return Math.min(100, Math.max(0, score));
}
function buildProposals(metrics, commits, audit) {
    const proposals = [];
    if (!metrics.sdkrootCacheBusterFixed) {
        proposals.push({
            id: "fix-sdkroot-cache-buster",
            priority: "P0",
            area: "ci-caching",
            title: "Remove ambient macOS SDKROOT export in scripts/smthrs",
            evidence: "scripts/smthrs exports xcrun SDKROOT, causing Smithers SdkIdentity to force cacheable: false.",
            action: "Unset SDKROOT in scripts/smthrs unless SMTHRS_KEEP_SDKROOT=1 to unlock 100% warm cache hits.",
            estimatedGain: 25
        });
    }
    if (!metrics.reviewGatePassed) {
        proposals.push({
            id: "fix-failing-review-gates",
            priority: "P0",
            area: "review-gate",
            title: "Resolve failing deterministic review gates",
            evidence: `scripts/check-review-gates.py reported ${metrics.reviewGateIssues} issue(s) across ${metrics.reviewGateCount} gates.`,
            action: "Run `python3 scripts/check-review-gates.py --stats` and resolve each reported violation.",
            estimatedGain: 20
        });
    }
    if (metrics.smthrsEvalSuites < 5 || metrics.smthrsEvalBaselines < metrics.smthrsEvalSuites) {
        proposals.push({
            id: "complete-smthrs-eval-baselines",
            priority: "P0",
            area: "evals",
            title: "Commit Smithers eval baselines for every workflow, linter, target graph, and MCP surface",
            evidence: `Found ${metrics.smthrsEvalSuites} Smithers eval suites and ${metrics.smthrsEvalBaselines} committed baselines.`,
            action: "Run `node evals/run-smthrs-evals.mjs --baseline` and enforce `smthrs eval compare` in CI.",
            estimatedGain: 18
        });
    }
    if (metrics.tsWorkflowCount > 0) {
        proposals.push({
            id: "migrate-ts-workflows-to-vibelang",
            priority: "P1",
            area: "vibelang-workflow",
            title: "Migrate remaining TypeScript cloud workflows to VibeLang (.vibe)",
            evidence: `${metrics.tsWorkflowCount} legacy .ts workflow(s) remain beside ${metrics.vibeWorkflowCount} .vibe workflows.`,
            action: "Port remaining .smithers/workflows/*.ts to QuickJS-safe .vibe and validate with `vibelang --noEmit`.",
            estimatedGain: 10
        });
    }
    if (metrics.mcpToolCount < 12) {
        proposals.push({
            id: "expand-agent-mcp-tools",
            priority: "P1",
            area: "mcp",
            title: "Expand Guillotine Agent MCP tool catalog",
            evidence: `Detected ${metrics.mcpToolCount} MCP tools in .smithers/mcp/tools.vibe (target >= 12).`,
            action: "Add structured tools for affected targets, formal proof pin lookup, memory audit, and perf ablation.",
            estimatedGain: 12
        });
    }
    if (metrics.uphillWeakestScore > 0 && metrics.uphillWeakestScore < 90) {
        const topOpp = audit?.opportunities?.[0];
        const oppDetail = topOpp
            ? `Top Uphill opportunity: ${topOpp.category ?? "unknown"}/${topOpp.metric ?? "unknown"} (+${Math.round(topOpp.gain ?? 0)} pts).`
            : `Weakest Uphill category is ${metrics.uphillWeakestCategory} at ${metrics.uphillWeakestScore}/100.`;
        proposals.push({
            id: `uphill-improve-${metrics.uphillWeakestCategory}`,
            priority: "P1",
            area: "uphill",
            title: `Raise Uphill ${metrics.uphillWeakestCategory} category from ${metrics.uphillWeakestScore}/100`,
            evidence: oppDetail,
            action: `Schedule focused decomposition/hardening pass targeting ${metrics.uphillWeakestCategory} while keeping all EEST and perf baselines green.`,
            estimatedGain: Math.max(5, Math.min(20, 95 - metrics.uphillWeakestScore))
        });
    }
    if (commits.perf >= 4) {
        proposals.push({
            id: "automate-perf-ablation-regression-gate",
            priority: "P2",
            area: "vibelang-workflow",
            title: "Run perf-ablation VibeLang workflow on every JIT/storage/crypto PR",
            evidence: `Recent jj history contains ${commits.perf} perf commits out of ${commits.scanned} scanned commits.`,
            action: "Keep `.smithers/workflows/perf-ablation.vibe` and `scripts/audit-handler-asm.py` wired into changeset review.",
            estimatedGain: 8
        });
    }
    if (commits.fix >= 3) {
        proposals.push({
            id: "graduate-recurring-fixes-to-review-gates",
            priority: "P2",
            area: "review-gate",
            title: "Graduate recurring fix commits into deterministic review gates",
            evidence: `Recent jj history contains ${commits.fix} fix commits out of ${commits.scanned} scanned commits.`,
            action: "Inspect recent `fix:` commits with `jj --no-pager log` and encode any repeatable bug class into `scripts/check-review-gates.py` + negative proof test.",
            estimatedGain: 9
        });
    }
    // Always offer at least one constructive next optimization step even at 100/100 factory health.
    if (proposals.length === 0) {
        proposals.push({
            id: "expand-remote-cache-and-sharded-ci",
            priority: "P2",
            area: "ci-caching",
            title: "Expand Bazel-style sharded execution and remote cache hit telemetry",
            evidence: `Factory health is ${scoreFactory(metrics)}/100 with ${metrics.packageTargetCount} targets and ${metrics.vibeWorkflowCount} VibeLang workflows.`,
            action: "Capture per-target `--results-file` timings across CI runs to feed duration-weighted LPT sharding.",
            estimatedGain: 5
        });
    }
    return [...proposals].sort((a, b) => {
        const rank = (p) => (() => {
            const $match1 = p;
            {
                if ($match1
                    === "P0") {
                    return 0;
                }
            }
            {
                if ($match1
                    === "P1") {
                    return 1;
                }
            }
            {
                {
                    runtime.$assertMatch($match1
                        === "P2", $match1);
                    return 2;
                }
            }
        })();
        const diff = rank(a.priority) - rank(b.priority);
        if (diff !== 0)
            return diff;
        if (b.estimatedGain !== a.estimatedGain)
            return b.estimatedGain - a.estimatedGain;
        return a.id.localeCompare(b.id);
    });
}
export function analyzeFactory(root) {
    return Effect_1.gen(function* analyzeFactory() {
        const workflowFiles = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.listDir(root, ".smithers/workflows"); }); })(), () => Effect_1.sync(() => { return []; }));
        const vibeWorkflowCount = workflowFiles.filter((f) => f.endsWith(".vibe")).length;
        const tsWorkflowCount = workflowFiles.filter((f) => f.endsWith(".ts") && !f.endsWith(".d.ts") && !f.includes(".test.")).length;
        const evalFiles = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.listFilesRecursive(root, "evals"); }); })(), () => Effect_1.sync(() => { return []; }));
        const smthrsEvalSuites = evalFiles.filter((f) => f.endsWith(".eval.ts")).length;
        const smthrsEvalBaselines = evalFiles.filter((f) => f.endsWith(".baseline.json")).length;
        const suiteJsonl = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText(root, "evals/suite.jsonl"); }); })(), () => Effect_1.sync(() => { return ""; }));
        const devxEvalCases = suiteJsonl.split("\n").filter((line) => line.trim().length > 0).length;
        const mcpToolsSrc = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText(root, ".smithers/mcp/tools.vibe"); }); })(), () => Effect_1.sync(() => { return ""; }));
        const mcpToolCount = countPattern(mcpToolsSrc, /name:\s*"guillotine_[a-z0-9_]+"/g);
        const pkgSrc = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText(root, ".smithers/PACKAGE.ts"); }); })(), () => Effect_1.sync(() => { return ""; }));
        const packageTargetCount = countPattern(pkgSrc, /^\s*(?:"[a-z0-9_-]+"|[a-zA-Z0-9_]+)\s*:\s*(?:S\.|step\(|opcodeShard\(|[a-z])/gm);
        const shardedOpcodeTargets = countPattern(pkgSrc, /opcodeShard\("/g);
        const smthrsScript = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText(root, "scripts/smthrs"); }); })(), () => Effect_1.sync(() => { return ""; }));
        const sdkrootCacheBusterFixed = smthrsScript.includes("unset SDKROOT") && !(smthrsScript.includes("xcrun --show-sdk-path") && smthrsScript.includes("export SDKROOT"));
        const gateCmd = yield* Host.runCommand(root, "python3", [
            "scripts/check-review-gates.py",
            "--root",
            root,
            "--json-out",
            "/tmp/guillotine-review-gates-probe.json"
        ]);
        const gateRaw = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText("/", "tmp/guillotine-review-gates-probe.json"); }); })(), () => Effect_1.sync(() => { return ""; }));
        const gateParsed = Host.parseJsonSafe(gateRaw);
        const reviewGatePassed = gateCmd.exitCode === 0 && gateParsed?.ok === true;
        const reviewGateCount = gateParsed?.gate_count ?? 0;
        const reviewGateIssues = gateParsed?.total_issues ?? (gateCmd.exitCode === 0 ? 0 : 1);
        const auditRaw = yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readJson(root, ".smithers/reports/audit-summary.json"); }); })(), () => Effect_1.sync(() => { return null; }));
        const auditDoc = (auditRaw && typeof auditRaw === "object" ? auditRaw : null);
        const uphillCompositeScore = Math.round(auditDoc?.compositeScore ?? 0);
        let uphillWeakestCategory = "none";
        let uphillWeakestScore = 100;
        for (const cat of auditDoc?.categories ?? []) {
            const s = Math.round(cat.score ?? 100);
            if (s < uphillWeakestScore) {
                uphillWeakestScore = s;
                uphillWeakestCategory = cat.name ?? "unknown";
            }
        }
        if ((auditDoc?.categories?.length ?? 0) === 0) {
            uphillWeakestScore = 0;
        }
        const jjOut = yield* Host.runCommand(root, "jj", [
            "--no-pager",
            "log",
            "-n",
            "30",
            "--no-graph",
            "-T",
            'description.first_line() ++ "\\n"'
        ]);
        const commitMix = classifyCommits(jjOut.exitCode === 0 ? jjOut.stdout.split("\n") : []);
        const metrics = {
            vibeWorkflowCount,
            tsWorkflowCount,
            smthrsEvalSuites,
            smthrsEvalBaselines,
            devxEvalCases,
            mcpToolCount,
            packageTargetCount,
            shardedOpcodeTargets,
            reviewGatePassed,
            reviewGateCount,
            reviewGateIssues,
            sdkrootCacheBusterFixed,
            uphillCompositeScore,
            uphillWeakestCategory,
            uphillWeakestScore
        };
        const factoryHealthScore = scoreFactory(metrics);
        const proposals = buildProposals(metrics, commitMix, auditDoc);
        return {
            schemaVersion: "guillotine-factory-self-improve.v1",
            repository: "evmts/guillotine",
            factoryHealthScore,
            metrics,
            commitMix,
            proposals
        };
    });
}
export function renderMarkdown(report) {
    const lines = [
        "# Guillotine Self-Improving Factory Report",
        "",
        `- **Repository**: \`${report.repository}\``,
        `- **Factory Health Score**: **${report.factoryHealthScore} / 100**`,
        `- **VibeLang Cloud Workflows**: ${report.metrics.vibeWorkflowCount} (.vibe) / ${report.metrics.tsWorkflowCount} legacy (.ts)`,
        `- **Smithers Eval Suites**: ${report.metrics.smthrsEvalSuites} suites, ${report.metrics.smthrsEvalBaselines} committed baselines (+ ${report.metrics.devxEvalCases} DevX agent eval cases)`,
        `- **Guillotine Agent MCP Tools**: ${report.metrics.mcpToolCount}`,
        `- **Deterministic Review Gates**: ${report.metrics.reviewGatePassed ? "PASS" : "FAIL"} (${report.metrics.reviewGateCount} gates, ${report.metrics.reviewGateIssues} issues)`,
        `- **Incremental Target Graph**: ${report.metrics.packageTargetCount} targets (${report.metrics.shardedOpcodeTargets} parallel opcode shards, SDKROOT cache buster fixed: ${report.metrics.sdkrootCacheBusterFixed})`,
        `- **Uphill Lighthouse Composite**: ${report.metrics.uphillCompositeScore} / 100 (weakest: \`${report.metrics.uphillWeakestCategory}\` at ${report.metrics.uphillWeakestScore})`,
        `- **Recent jj Commit Mix (${report.commitMix.scanned} commits)**: perf=${report.commitMix.perf}, fix=${report.commitMix.fix}, feat=${report.commitMix.feat}, verify=${report.commitMix.verify}, docs=${report.commitMix.docs}`,
        "",
        "## Ranked Factory Upgrade Proposals",
        "",
        "| Priority | Area | Gain | Proposal | Action |",
        "| :--- | :--- | ---: | :--- | :--- |"
    ];
    for (const p of report.proposals) {
        lines.push(`| ${p.priority} | \`${p.area}\` | +${p.estimatedGain} | **${p.title}** (${p.evidence}) | ${p.action} |`);
    }
    lines.push("");
    return lines.join("\n");
}
