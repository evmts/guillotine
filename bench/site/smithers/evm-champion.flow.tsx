/**
 * Smithers 1.0 Durable Workflow: Parallel Per-EVM Champion Benchmark & Publish
 *
 * Fans out one ambitious champion agent per EVM to tune >=2 configurations on
 * the 1,000-block Osaka mainnet replay + 45-workload suite, enforces 0-diff
 * parity, generates changelog deltas + config justifications, builds the React
 * site from @bench/ui, and deploys to Cloudflare + Vercel.
 *
 * Run with:
 *   smthrs flow run bench/site/smithers/evm-champion.flow.tsx
 */
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

export interface EvmTarget {
  id: string;
  name: string;
  repo: string;
  minConfigs: number;
}

export const EVM_TARGETS: EvmTarget[] = [
  { id: "guillotine", name: "Guillotine", repo: "https://github.com/evmts/guillotine", minConfigs: 4 },
  { id: "kingfisher", name: "Kingfisher (needlefish)", repo: "https://github.com/refcell/needlefish", minConfigs: 2 },
  { id: "evm2", name: "evm2 (Alloy)", repo: "https://github.com/alloy-rs/evm2", minConfigs: 4 },
  { id: "revm", name: "revm", repo: "https://github.com/bluealloy/revm", minConfigs: 2 },
  { id: "evmone", name: "evmone", repo: "https://github.com/ethereum/evmone", minConfigs: 2 },
  { id: "ethrex", name: "ethrex-levm", repo: "https://github.com/lambdaclass/ethrex", minConfigs: 2 },
  { id: "gevm", name: "gevm", repo: "https://github.com/jflot/gevm", minConfigs: 2 },
  { id: "geth", name: "go-ethereum (geth)", repo: "https://github.com/ethereum/go-ethereum", minConfigs: 2 },
];

export function renderChampionPrompt(target: EvmTarget): string {
  const tplPath = resolve(import.meta.dir, "../prompts/evm-champion.md");
  return readFileSync(tplPath, "utf8")
    .replaceAll("{{EVM_ID}}", target.id)
    .replaceAll("{{EVM_NAME}}", target.name)
    .replaceAll("{{EVM_REPO}}", target.repo);
}

export const workflowSpec = {
  id: "evm-champion-benchmarks",
  description: "Parallel per-EVM champion tuning (>=2 configs each), 0-diff parity gate, AI changelog, build & deploy",
  stages: [
    {
      id: "champions",
      mode: "parallel" as const,
      tasks: EVM_TARGETS.map((target) => ({
        id: `champion-${target.id}`,
        prompt: renderChampionPrompt(target),
        outputPath: `bench/site/results/${target.id}.json`,
        verify: {
          minConfigs: target.minConfigs,
          requireZeroDiffParity: true,
        },
      })),
    },
    {
      id: "parity-gate",
      mode: "sequential" as const,
      command: "bun run verify:parity",
    },
    {
      id: "changelog",
      mode: "sequential" as const,
      promptFile: "bench/site/prompts/write-changelog.md",
      outputPath: "bench/site/apps/benchmarks/public/site-data.json",
    },
    {
      id: "build-and-deploy",
      mode: "sequential" as const,
      commands: [
        "bun --cwd bench/site run typecheck",
        "bun --cwd bench/site run build",
      ],
    },
  ],
};

export default workflowSpec;
