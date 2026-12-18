#!/usr/bin/env node
/**
 * VibeLang Compiler & Drift Checker for Guillotine's Smithers Factory.
 *
 * Modes:
 *   --build   Compile VibeLang modules (self-improve + MCP server) into compiled/.
 *   --check   Verify all .vibe sources typecheck (when `vibelang` is on PATH),
 *             all workflows obey QuickJS-safe import rules, and compiled/
 *             artifacts exist and are drift-free.
 */
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(HERE, "..", "..");
const SMITHERS_DIR = join(REPO_ROOT, ".smithers");

const EXPECTED_COMPILED_FILES = [
  ".smithers/vibelang/compiled/host-fs.js",
  ".smithers/vibelang/compiled/self-improve.js",
  ".smithers/vibelang/compiled/self-improve-cli.js",
  ".smithers/mcp/compiled/mcp/server.js",
  ".smithers/mcp/compiled/mcp/tools.js",
  ".smithers/mcp/compiled/mcp/stdio-bridge.js",
  ".smithers/mcp/compiled/vibelang/host-fs.js",
  ".smithers/mcp/compiled/vibelang/self-improve.js",
];

function findVibelangBin() {
  const home = process.env.HOME || "";
  const candidates = [
    process.env.VIBELANG_BIN,
    join(SMITHERS_DIR, "node_modules", ".bin", "vibelang"),
    join(home, ".local", "bin", "vibelang"),
    "vibelang",
  ].filter(Boolean);
  for (const bin of candidates) {
    try {
      execFileSync(bin, ["--version"], { stdio: "ignore" });
      return bin;
    } catch {
      // Try next candidate
    }
  }
  return null;
}

function runVibelang(bin, args) {
  execFileSync(bin, args, { cwd: REPO_ROOT, stdio: "inherit" });
}

function checkWorkflowQuickJs() {
  const wfDir = join(SMITHERS_DIR, "workflows");
  const files = readdirSync(wfDir).filter((f) => f.endsWith(".vibe")).sort();
  if (files.length < 10) {
    throw new Error(`Expected >= 10 VibeLang workflows in .smithers/workflows/, found ${files.length}`);
  }
  for (const file of files) {
    const src = readFileSync(join(wfDir, file), "utf8");
    const stem = file.replace(/\.vibe$/, "");
    for (const match of src.matchAll(/from\s+["']([^"']+)["']/g)) {
      const mod = match[1];
      if (!mod.startsWith("@smthrs/") && mod !== "effect" && !mod.startsWith("effect/")) {
        throw new Error(`.smithers/workflows/${file}: non-QuickJS import ${JSON.stringify(mod)}`);
      }
    }
    if (!new RegExp(`export\\s+default\\s+Flow\\.make\\(\\s*["']${stem}["']`).test(src)) {
      throw new Error(`.smithers/workflows/${file}: missing literal Flow.make("${stem}", ...)`);
    }
    if (!/\bdescription\s*:/.test(src)) {
      throw new Error(`.smithers/workflows/${file}: missing literal description metadata`);
    }
  }
  return files.length;
}

function checkCompiledArtifactsExist() {
  const missing = EXPECTED_COMPILED_FILES.filter((rel) => !existsSync(join(REPO_ROOT, rel)));
  if (missing.length > 0) {
    throw new Error(`Missing compiled VibeLang artifacts (run \`node .smithers/vibelang/check-vibe.mjs --build\`): ${missing.join(", ")}`);
  }
}

function checkCompiledDrift(bin) {
  const scratch = mkdtempSync(join(tmpdir(), "guillotine-vibe-drift-"));
  try {
    const vibeOut = join(scratch, "vibelang-compiled");
    const mcpOut = join(scratch, "mcp-compiled");
    mkdirSync(vibeOut, { recursive: true });
    mkdirSync(mcpOut, { recursive: true });
    runVibelang(bin, ["-p", ".smithers/vibelang/vibe.build.json", "--outDir", vibeOut]);
    runVibelang(bin, ["-p", ".smithers/mcp/vibe.build.json", "--outDir", mcpOut]);

    for (const rel of EXPECTED_COMPILED_FILES) {
      const committed = readFileSync(join(REPO_ROOT, rel), "utf8");
      const freshPath = rel.startsWith(".smithers/vibelang/compiled/")
        ? join(vibeOut, rel.slice(".smithers/vibelang/compiled/".length))
        : join(mcpOut, rel.slice(".smithers/mcp/compiled/".length));
      const fresh = readFileSync(freshPath, "utf8");
      if (committed !== fresh) {
        throw new Error(
          `Compiled VibeLang artifact ${rel} is out of date with its .vibe source; run \`node .smithers/vibelang/check-vibe.mjs --build\``
        );
      }
    }
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}

const args = new Set(process.argv.slice(2));
const doBuild = args.has("--build");
const doCheck = args.has("--check") || !doBuild;
const vibeBin = findVibelangBin();

if (doBuild) {
  if (!vibeBin) {
    console.error("vibelang compiler not found on PATH; cannot rebuild compiled/");
    process.exit(1);
  }
  runVibelang(vibeBin, ["--noEmit", "-p", ".smithers/vibe.config.json"]);
  runVibelang(vibeBin, ["-p", ".smithers/vibelang/vibe.build.json"]);
  runVibelang(vibeBin, ["-p", ".smithers/mcp/vibe.build.json"]);
  console.log("check-vibe: compiled VibeLang self-improve and MCP artifacts cleanly");
}

if (doCheck) {
  const wfCount = checkWorkflowQuickJs();
  checkCompiledArtifactsExist();
  if (vibeBin && existsSync(join(SMITHERS_DIR, "node_modules", "effect"))) {
    runVibelang(vibeBin, ["--noEmit", "-p", ".smithers/vibe.config.json"]);
    checkCompiledDrift(vibeBin);
    console.log(`check-vibe: OK (${wfCount} .vibe workflows, full vibelang typecheck + zero compiled/ drift)`);
  } else {
    console.log(`check-vibe: OK (${wfCount} .vibe workflows, QuickJS + compiled/ artifacts verified; vibelang compiler not present on this host)`);
  }
}
