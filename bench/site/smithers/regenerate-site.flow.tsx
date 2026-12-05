/**
 * Smithers 1.0 Durable Workflow: Spec-to-Code Site Regeneration
 *
 * Proves that packages/ui and apps/benchmarks can be regenerated purely from
 * their spec.md files + prompts, with zero domain leakage into @bench/ui.
 *
 * Run with:
 *   smthrs flow run bench/site/smithers/regenerate-site.flow.tsx
 */
export const regenerateWorkflowSpec = {
  id: "regenerate-benchmarks-site",
  description: "Regenerate data-agnostic @bench/ui and apps/benchmarks purely from spec.md files and verify clean build",
  stages: [
    {
      id: "regenerate-ui",
      mode: "sequential" as const,
      promptFile: "bench/site/prompts/regenerate-ui.md",
      specs: ["bench/site/spec.md", "bench/site/packages/ui/spec.md"],
      gateCommand: "! grep -riE 'guillotine|kingfisher|evm2|revm|evmone|geth|mgas' bench/site/packages/ui/src/",
    },
    {
      id: "regenerate-app",
      mode: "sequential" as const,
      promptFile: "bench/site/prompts/regenerate-app.md",
      specs: [
        "bench/site/spec.md",
        "bench/site/packages/ui/spec.md",
        "bench/site/apps/benchmarks/spec.md",
        "bench/site/apps/benchmarks/src/sections/spec.md",
      ],
    },
    {
      id: "verify-build",
      mode: "sequential" as const,
      commands: [
        "bun --cwd bench/site run typecheck",
        "bun --cwd bench/site run build",
      ],
    },
  ],
};

export default regenerateWorkflowSpec;
