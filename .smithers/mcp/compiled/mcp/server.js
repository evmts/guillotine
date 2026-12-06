import { runPromise } from "effect/Effect";
import { $catchExpression } from "vibelang-runtime/internal";
import * as Effect_1 from "effect/Effect";
import * as runtime from "vibelang-runtime/internal";
// Guillotine Codebase Agent MCP Server in VibeLang.
//
// Speaks standard MCP JSON-RPC 2.0 over stdio (initialize, ping, tools/list,
// tools/call, resources/list, resources/read, prompts/list, prompts/get) so
// Claude Code, Codex, Cursor, and Antigravity get instant, structured,
// token-efficient superpowers across the entire Guillotine EVM repository.
import * as Host from "../vibelang/host-fs.js";
import { analyzeFactory } from "../vibelang/self-improve.js";
import { serveStdio } from "./stdio-bridge.js";
import { executeTool, TOOL_CATALOG } from "./tools.js";
export const SERVER_INFO = {
    name: "guillotine-codebase-mcp",
    version: "1.0.0"
};
export const PROTOCOL_VERSION = "2024-11-05";
export const RESOURCE_CATALOG = [
    {
        uri: "guillotine://architecture",
        name: "Guillotine Architecture & Core Protocols",
        description: "Repository overview, Zig 0.17.1 dispatch architecture, build/test commands, and protected paths.",
        mimeType: "application/json"
    },
    {
        uri: "guillotine://factory",
        name: "Smithers Factory Projection",
        description: "Live `.smithers/factory.json` with all VibeLang workflows, triggers, dispatch rules, and trust policies.",
        mimeType: "application/json"
    },
    {
        uri: "guillotine://lighthouse-summary",
        name: "Uphill Lighthouse Audit Summary",
        description: "Live `.smithers/reports/audit-summary.json` backpressure scores and ranked opportunities.",
        mimeType: "application/json"
    },
    {
        uri: "guillotine://chains",
        name: "Top-20 Multi-Chain Matrix",
        description: "Implemented `src/chains/` adapters and `scripts/chains-fanout.mjs` manifest.",
        mimeType: "text/markdown"
    },
    {
        uri: "guillotine://verify-map",
        name: "4-Tier Formal Verification Map",
        description: "Counts and metadata across Zean, EthLib, Lean 4, SMT model_pins.json, and LLVM IR proofs.",
        mimeType: "application/json"
    },
    {
        uri: "guillotine://self-improve",
        name: "Self-Improving Factory Report",
        description: "Live factory health score and ranked P0/P1/P2 upgrade proposals.",
        mimeType: "application/json"
    }
];
export const PROMPT_CATALOG = [
    {
        name: "perf-ablation-checklist",
        description: "Structured checklist for same-machine ReleaseFast/ReleaseSmall JIT, fusion, and handler ASM ablations.",
        arguments: [{ name: "target", description: "Subsystem or opcode under optimization", required: false }]
    },
    {
        name: "chain-onboard-brief",
        description: "Full production onboarding brief for any Top-20 EVM chain following docs/dev/CHAINS-PATTERN.md.",
        arguments: [{ name: "chain", description: "Chain slug (e.g. polygon, bsc, monad)", required: true }]
    },
    {
        name: "panel-review-brief",
        description: "Multi-AI review brief (consensus, memory safety, formal verification, performance) pre-populated with live gate status.",
        arguments: []
    },
    {
        name: "self-improve-factory-brief",
        description: "Self-improving factory charter pre-loaded with live FactoryHealthScore and top P0/P1 proposals.",
        arguments: []
    },
    {
        name: "formal-verify-triage",
        description: "Formal verification pin-drift and Lean 4/Zean proof triage prompt for a modified Zig source file.",
        arguments: [{ name: "file", description: "Workspace-relative Zig file path", required: true }]
    }
];
function readArchResource(root) {
    return Effect_1.gen(function* readArchResource() {
        const out = yield* executeTool(root, "guillotine_repo_map", {});
        return { mimeType: "application/json", text: Host.stringifyJson(out.data) };
    });
}
function readChainsResource(root) {
    return Effect_1.gen(function* readChainsResource() {
        const out = yield* executeTool(root, "guillotine_chain_matrix", {});
        const data = out.data;
        return { mimeType: "text/markdown", text: data.manifestMarkdown ?? "" };
    });
}
function readVerifyResource(root) {
    return Effect_1.gen(function* readVerifyResource() {
        const out = yield* executeTool(root, "guillotine_verify_status", {});
        return { mimeType: "application/json", text: Host.stringifyJson(out.data) };
    });
}
function readSelfImproveResource(root) {
    return Effect_1.gen(function* readSelfImproveResource() {
        const report = yield* analyzeFactory(root);
        return { mimeType: "application/json", text: Host.stringifyJson(report) };
    });
}
function readResource(root, uri) {
    return Effect_1.gen(function* readResource() {
        {
            const $match2 = uri;
            {
                if ($match2
                    === "guillotine://architecture") {
                    return yield* readArchResource(root);
                }
            }
            {
                if ($match2
                    === "guillotine://factory") {
                    return { mimeType: "application/json", text: yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText(root, ".smithers/factory.json"); }); })(), () => Effect_1.sync(() => { return "{}"; })) };
                }
            }
            {
                if ($match2
                    === "guillotine://lighthouse-summary") {
                    return { mimeType: "application/json", text: yield* runtime.$catch(yield* (() => { return Effect_1.sync(() => { return Host.readText(root, ".smithers/reports/audit-summary.json"); }); })(), () => Effect_1.sync(() => { return "{}"; })) };
                }
            }
            {
                if ($match2
                    === "guillotine://chains") {
                    return yield* readChainsResource(root);
                }
            }
            {
                if ($match2
                    === "guillotine://verify-map") {
                    return yield* readVerifyResource(root);
                }
            }
            {
                if ($match2
                    === "guillotine://self-improve") {
                    return yield* readSelfImproveResource(root);
                }
            }
            return { mimeType: "application/json", text: Host.stringifyJson({ error: `Unknown resource URI: ${uri}` }) };
        }
    });
}
function promptPerfAblation(promptArgs) {
    return Effect_1.gen(function* promptPerfAblation() {
        const target = typeof promptArgs["target"] === "string" ? promptArgs["target"] : "EVM hot path";
        return {
            description: `Performance ablation checklist for ${target}`,
            text: [
                `# Guillotine Performance Ablation Checklist (${target})`,
                "1. Run correctness gates first: `zig build check && zig build test-fusions && zig build test-jit && zig build test-opcodes`.",
                "2. Capture a same-machine ReleaseFast baseline (`zig build bench-microarch-build` + `scripts/arch-profile.py static`).",
                "3. Audit `preserve_none` handler disassembly spills via `scripts/audit-handler-asm.py`.",
                "4. Verify evm2 evidence receipts (`node bench/evm2-publish.mjs --check`) and reject gains within variance."
            ].join("\n")
        };
    });
}
function promptChainOnboard(root, promptArgs) {
    return Effect_1.gen(function* promptChainOnboard() {
        const chain = typeof promptArgs["chain"] === "string" ? promptArgs["chain"] : "polygon";
        const res = yield* executeTool(root, "guillotine_chain_matrix", { chain });
        const data = res.data;
        return {
            description: `Production chain onboarding brief for ${chain}`,
            text: data.chainPrompt ?? `See docs/dev/CHAINS-PATTERN.md and src/chains/polygon/ for ${chain}.`
        };
    });
}
function promptPanelReview(root) {
    return Effect_1.gen(function* promptPanelReview() {
        const gates = yield* executeTool(root, "guillotine_preflight_gates", { gates: ["review-gates", "smt-pins", "c-abi-parity"] });
        return {
            description: "Multi-AI review consolidation brief with live preflight telemetry",
            text: [
                "# Guillotine Multi-AI Panel Review Brief",
                `Preflight summary: ${gates.summary}`,
                "Review across four lenses: (1) EVM consensus & dispatch cursor/beforeInstruction sync, (2) Zig/FFI memory ownership & MEMORY.md coverage, (3) 4-tier formal verification & EEST compliance, (4) ReleaseFast perf & preserve_none spill safety."
            ].join("\n")
        };
    });
}
function promptSelfImprove(root) {
    return Effect_1.gen(function* promptSelfImprove() {
        const report = yield* analyzeFactory(root);
        return {
            description: "Self-improving factory charter with live health score and top proposals",
            text: [
                `# Guillotine Self-Improving Factory Brief (Score: ${report.factoryHealthScore}/100)`,
                "Top ranked proposals:",
                ...report.proposals.slice(0, 5).map((p) => `- [${p.priority}] (${p.area}, +${p.estimatedGain}) ${p.title}: ${p.action}`)
            ].join("\n")
        };
    });
}
function promptFormalVerifyTriage(root, promptArgs) {
    return Effect_1.gen(function* promptFormalVerifyTriage() {
        const file = typeof promptArgs["file"] === "string" ? promptArgs["file"] : "src/core/verified_ops.zig";
        const status = yield* executeTool(root, "guillotine_verify_status", { file });
        return {
            description: `Formal verification pin triage for ${file}`,
            text: `${status.summary}\n${Host.stringifyJson(status.data)}`
        };
    });
}
function getPrompt(root, name, promptArgs) {
    return Effect_1.gen(function* getPrompt() {
        {
            const $match4 = name;
            {
                if ($match4
                    === "perf-ablation-checklist") {
                    return yield* promptPerfAblation(promptArgs);
                }
            }
            {
                if ($match4
                    === "chain-onboard-brief") {
                    return yield* promptChainOnboard(root, promptArgs);
                }
            }
            {
                if ($match4
                    === "panel-review-brief") {
                    return yield* promptPanelReview(root);
                }
            }
            {
                if ($match4
                    === "self-improve-factory-brief") {
                    return yield* promptSelfImprove(root);
                }
            }
            {
                if ($match4
                    === "formal-verify-triage") {
                    return yield* promptFormalVerifyTriage(root, promptArgs);
                }
            }
            return { description: "Unknown prompt", text: `Unknown prompt: ${name}` };
        }
    });
}
function handleToolsCall(root, id, params) {
    return Effect_1.gen(function* handleToolsCall() {
        const toolName = typeof params["name"] === "string" ? params["name"] : "";
        if (toolName.length === 0) {
            return { jsonrpc: "2.0", id, error: { code: -32602, message: "Missing required tool name" } };
        }
        const exists = TOOL_CATALOG.some((t) => t.name === toolName);
        if (!exists) {
            return { jsonrpc: "2.0", id, error: { code: -32602, message: `Unknown tool: ${toolName}` } };
        }
        const toolArgs = (params["arguments"] && typeof params["arguments"] === "object"
            ? params["arguments"]
            : {});
        const out = yield* executeTool(root, toolName, toolArgs);
        return {
            jsonrpc: "2.0",
            id,
            result: {
                content: [{ type: "text", text: `${out.summary}\n\n${Host.stringifyJson(out.data)}` }],
                structuredContent: out,
                isError: !out.ok
            }
        };
    });
}
function handleResourcesRead(root, id, params) {
    return Effect_1.gen(function* handleResourcesRead() {
        const uri = typeof params["uri"] === "string" ? params["uri"] : "";
        const known = RESOURCE_CATALOG.some((r) => r.uri === uri);
        if (!known) {
            return { jsonrpc: "2.0", id, error: { code: -32602, message: `Unknown resource URI: ${uri}` } };
        }
        const res = yield* readResource(root, uri);
        return {
            jsonrpc: "2.0",
            id,
            result: {
                contents: [{ uri, mimeType: res.mimeType, text: res.text }]
            }
        };
    });
}
function handlePromptsGet(root, id, params) {
    return Effect_1.gen(function* handlePromptsGet() {
        const promptName = typeof params["name"] === "string" ? params["name"] : "";
        const known = PROMPT_CATALOG.some((p) => p.name === promptName);
        if (!known) {
            return { jsonrpc: "2.0", id, error: { code: -32602, message: `Unknown prompt: ${promptName}` } };
        }
        const pArgs = (params["arguments"] && typeof params["arguments"] === "object"
            ? params["arguments"]
            : {});
        const prompt = yield* getPrompt(root, promptName, pArgs);
        return {
            jsonrpc: "2.0",
            id,
            result: {
                description: prompt.description,
                messages: [{ role: "user", content: { type: "text", text: prompt.text } }]
            }
        };
    });
}
export function handleRequest(root, req) {
    return Effect_1.gen(function* handleRequest() {
        const id = req.id === undefined ? null : req.id;
        const method = req.method ?? "";
        const params = (req.params && typeof req.params === "object" ? req.params : {});
        if (method.startsWith("notifications/")) {
            return null;
        }
        {
            const $match6 = method;
            {
                if ($match6
                    === "initialize") {
                    return {
                        jsonrpc: "2.0",
                        id,
                        result: {
                            protocolVersion: PROTOCOL_VERSION,
                            capabilities: {
                                tools: { listChanged: false },
                                resources: { subscribe: false, listChanged: false },
                                prompts: { listChanged: false }
                            },
                            serverInfo: SERVER_INFO
                        }
                    };
                }
            }
            {
                if ($match6
                    === "ping") {
                    return { jsonrpc: "2.0", id, result: {} };
                }
            }
            {
                if ($match6
                    === "tools/list") {
                    return { jsonrpc: "2.0", id, result: { tools: TOOL_CATALOG } };
                }
            }
            {
                if ($match6
                    === "tools/call") {
                    return yield* handleToolsCall(root, id, params);
                }
            }
            {
                if ($match6
                    === "resources/list") {
                    return { jsonrpc: "2.0", id, result: { resources: RESOURCE_CATALOG } };
                }
            }
            {
                if ($match6
                    === "resources/read") {
                    return yield* handleResourcesRead(root, id, params);
                }
            }
            {
                if ($match6
                    === "prompts/list") {
                    return { jsonrpc: "2.0", id, result: { prompts: PROMPT_CATALOG } };
                }
            }
            {
                if ($match6
                    === "prompts/get") {
                    return yield* handlePromptsGet(root, id, params);
                }
            }
            return {
                jsonrpc: "2.0",
                id,
                error: { code: -32601, message: `Method not found: ${method}` }
            };
        }
    });
}
export function main() {
    return Effect_1.gen(function* main() {
        const argv = Host.getArgv();
        let root = Host.defaultRepoRoot();
        for (let i = 0; i < argv.length; i++) {
            if (argv[i] === "--root" && i + 1 < argv.length) {
                root = argv[i + 1];
                i += 1;
            }
        }
        yield* serveStdio((req) => handleRequest(root, req));
    });
}
await runPromise(main());
