import { runPromise } from "effect/Effect";
import * as Effect from "effect/Effect";
// CLI runner for Guillotine's VibeLang Self-Improving Factory Analyzer.
// Usage:
//   node .smithers/vibelang/compiled/self-improve-cli.js [--write] [--check] [--json] [--root <dir>]
import * as Host from "./host-fs.js";
import { analyzeFactory, renderMarkdown } from "./self-improve.js";
function parseArgs(argv) {
    let write = false;
    let check = false;
    let json = false;
    let root = Host.defaultRepoRoot();
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        if (arg === "--write")
            write = true;
        else if (arg === "--check")
            check = true;
        else if (arg === "--json")
            json = true;
        else if (arg === "--root" && i + 1 < argv.length) {
            root = argv[i + 1];
            i += 1;
        }
    }
    return { write, check, json, root };
}
export function main() {
    return Effect.gen(function* main() {
        const opts = parseArgs(Host.getArgv());
        const report = yield* analyzeFactory(opts.root);
        const jsonText = Host.stringifyJson(report);
        const mdText = renderMarkdown(report);
        if (opts.write) {
            yield* Host.writeText(opts.root, ".smithers/reports/factory-self-improve.json", jsonText);
            yield* Host.writeText(opts.root, ".smithers/reports/factory-self-improve.md", mdText);
        }
        if (opts.check) {
            if (report.factoryHealthScore < 60) {
                yield* Host.writeStderr(`self-improve check failed: factoryHealthScore=${report.factoryHealthScore} < 60\n`);
                yield* Host.setExitCode(1);
                return;
            }
            if (!report.metrics.reviewGatePassed) {
                yield* Host.writeStderr(`self-improve check failed: review gates failing (${report.metrics.reviewGateIssues} issues)\n`);
                yield* Host.setExitCode(1);
                return;
            }
        }
        if (opts.json) {
            yield* Host.writeStdout(jsonText);
        }
        else {
            yield* Host.writeStdout(`self-improve: score=${report.factoryHealthScore}/100 workflows=${report.metrics.vibeWorkflowCount}.vibe evals=${report.metrics.smthrsEvalSuites} mcpTools=${report.metrics.mcpToolCount} proposals=${report.proposals.length}\n`);
        }
    });
}
await runPromise(main());
