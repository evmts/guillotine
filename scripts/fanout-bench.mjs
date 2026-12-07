#!/usr/bin/env node
/**
 * Multi-architecture benchmark & microarch fan-out runner.
 *
 * Eliminates ad-hoc agent SSH/rsync scripts by cleanly fanning out ReleaseFast
 * microarchitecture probes across:
 *   - `local` (e.g. Apple M3 Max aarch64-macos)
 *   - `nyc-01` / `nyc-02` (AMD EPYC 7443P x86_64-linux bare-metal, auto-balanced)
 *
 * Uses isolated `/dev/shm` scratch directories on remote hosts, resolves the
 * exact pinned Zig version automatically, cleans up remote scratch on exit,
 * and emits a single side-by-side cross-architecture comparison JSON + Markdown table.
 *
 * Usage:
 *   node scripts/fanout-bench.mjs --hosts local,nyc-02 --iterations 15 --out /tmp/cross-arch.json
 *   node scripts/fanout-bench.mjs --hosts local --dry-run
 */

import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");

function parseArgs(argv) {
  const opts = {
    hosts: ["local"],
    iterations: 15,
    warmup: 3,
    filter: null,
    out: null,
    dryRun: false,
    zigVersion: "0.17.1",
    benchStep: "bench-microarch-build",
    binRel: "zig-out/bin/guillotine-microarch-bench",
  };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (a === "--hosts") opts.hosts = argv[++i].split(",").map((s) => s.trim()).filter(Boolean);
    else if (a === "--iterations") opts.iterations = Number(argv[++i]);
    else if (a === "--warmup") opts.warmup = Number(argv[++i]);
    else if (a === "--filter") opts.filter = argv[++i];
    else if (a === "--out") opts.out = argv[++i];
    else if (a === "--zig-version") opts.zigVersion = argv[++i];
    else if (a === "--bench-step") opts.benchStep = argv[++i];
    else if (a === "--bin-rel") opts.binRel = argv[++i];
    else if (a === "--dry-run") opts.dryRun = true;
    else if (a === "--help" || a === "-h") {
      console.log(
        "Usage: node scripts/fanout-bench.mjs [--hosts local,nyc-01,nyc-02] [--iterations N] [--warmup N] [--filter STR] [--out PATH] [--dry-run]"
      );
      process.exit(0);
    }
  }
  return opts;
}

function runAsync(cmd, args, options = {}) {
  return new Promise((resolve) => {
    const child = spawn(cmd, args, { stdio: ["ignore", "pipe", "pipe"], ...options });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (d) => (stdout += d.toString()));
    child.stderr.on("data", (d) => (stderr += d.toString()));
    child.on("close", (code) => resolve({ code, stdout, stderr }));
    child.on("error", (err) => resolve({ code: 1, stdout, stderr: err.message }));
  });
}

function pickBestRemoteHost() {
  // Primary: the in-repo admission guard. It ranks hosts by idle threads inside the cpuset a build
  // really gets (the cpu-slices.sh cron confines /dev/shm and /tmp work on nyc-02 to five threads).
  const guard = spawnSync("bash", [path.join(ROOT, "scripts", "factory-host-guard.sh"), "status", "--kind", "bench"], {
    encoding: "utf8",
    timeout: 30000,
    env: { ...process.env, FACTORY_DISK_FLOOR_GB: "999999" },
  });
  try {
    const verdict = JSON.parse(guard.stdout || "{}");
    if (typeof verdict.target === "string" && verdict.target.startsWith("nyc-")) return verdict.target;
    // An explicit deny is terminal: no remote host has capacity, so do not start one anyway.
    if (verdict.verdict === "deny") return { denied: verdict.reasons || "every remote host is saturated" };
  } catch {
    // Unparseable guard output: fall through to the machine-local helper.
  }
  const bestHostBin = path.join(os.homedir(), ".vibe-orch", "bin", "best-host");
  if (fs.existsSync(bestHostBin)) {
    const res = spawnSync(bestHostBin, [], { encoding: "utf8", timeout: 5000 });
    const out = (res.stdout || "").trim();
    if (out.includes("nyc2") || out.includes("nyc-02")) return "nyc-02";
    if (out.includes("nyc1") || out.includes("nyc-01")) return "nyc-01";
  }
  return "nyc-02";
}

async function runHost(host, opts, tmpDir) {
  const resolvedHost = host === "best-remote" ? pickBestRemoteHost() : host;
  if (typeof resolvedHost !== "string") {
    return { host: "best-remote", ok: false, error: `factory-host-guard denied the run: ${resolvedHost.denied}` };
  }
  const outFile = path.join(tmpDir, `${resolvedHost}.json`);
  const benchArgs = [`--iterations=${opts.iterations}`, `--warmup=${opts.warmup}`];
  if (opts.filter) benchArgs.push(`--filter=${opts.filter}`);

  if (opts.dryRun) {
    return {
      host: resolvedHost,
      ok: true,
      dryRun: true,
      plan: resolvedHost === "local"
        ? `scripts/agent-env.sh -- zig build ${opts.benchStep} && ./${opts.binRel} ${benchArgs.join(" ")}`
        : `rsync -> ${resolvedHost}:/dev/shm/devx-fanout && zig build ${opts.benchStep} && ./${opts.binRel} ${benchArgs.join(" ")}`,
    };
  }

  const t0 = Date.now();
  if (resolvedHost === "local") {
    const build = await runAsync("bash", ["scripts/agent-env.sh", "--", "zig", "build", opts.benchStep], {
      cwd: ROOT,
    });
    if (build.code !== 0) {
      return { host: resolvedHost, ok: false, elapsedMs: Date.now() - t0, error: build.stderr.slice(-800) };
    }
    const run = await runAsync(path.join(ROOT, opts.binRel), [...benchArgs, `--json=${outFile}`], {
      cwd: ROOT,
    });
    if (run.code !== 0) {
      return { host: resolvedHost, ok: false, elapsedMs: Date.now() - t0, error: run.stderr.slice(-800) };
    }
    const report = JSON.parse(fs.readFileSync(outFile, "utf8"));
    return { host: resolvedHost, ok: true, elapsedMs: Date.now() - t0, report };
  }

  // Remote bare-metal Linux host (nyc-01 / nyc-02)
  const remoteDir = `/dev/shm/devx-fanout-${path.basename(ROOT)}-${process.pid}`;
  const rsync = await runAsync("rsync", [
    "-az",
    "--delete",
    "--exclude=.zig-cache/",
    "--exclude=zig-out/",
    "--exclude=.jj/",
    "--exclude=.git/",
    "--exclude=target/",
    "--exclude=node_modules/",
    "--exclude=.smithers/cache/",
    "--exclude=specs/execution-specs/",
    `${ROOT}/`,
    `${resolvedHost}:${remoteDir}/`,
  ]);
  if (rsync.code !== 0) {
    return { host: resolvedHost, ok: false, elapsedMs: Date.now() - t0, error: `rsync failed: ${rsync.stderr.slice(-600)}` };
  }

  const remoteJson = `${remoteDir}/microarch.json`;
  const remoteCmd = [
    "set -euo pipefail",
    `trap 'rm -rf ${remoteDir}' EXIT`,
    `cd ${remoteDir}`,
    `export PATH="$HOME/zig-${opts.zigVersion}:$HOME/.zvm/${opts.zigVersion}:$HOME/.cargo/bin:$HOME/.local/bin:$PATH"`,
    `zig build ${opts.benchStep}`,
    `./${opts.binRel} ${benchArgs.join(" ")} --json=${remoteJson} >/dev/null`,
    `cat ${remoteJson}`,
  ].join("; ");

  const ssh = await runAsync("ssh", ["-o", "ConnectTimeout=10", resolvedHost, remoteCmd]);
  if (ssh.code !== 0) {
    return { host: resolvedHost, ok: false, elapsedMs: Date.now() - t0, error: ssh.stderr.slice(-1000) };
  }
  try {
    const report = JSON.parse(ssh.stdout);
    return { host: resolvedHost, ok: true, elapsedMs: Date.now() - t0, report };
  } catch (err) {
    return { host: resolvedHost, ok: false, elapsedMs: Date.now() - t0, error: `invalid JSON: ${err.message}` };
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "devx-fanout-"));
  try {
    const runs = await Promise.all(opts.hosts.map((h) => runHost(h, opts, tmpDir)));
    const summary = {
      schema_version: "cross-arch-fanout.v1",
      repo: path.basename(ROOT),
      timestamp: new Date().toISOString(),
      hosts: runs,
    };

    if (opts.dryRun) {
      console.log(JSON.stringify(summary, null, 2));
      return;
    }

    const okRuns = runs.filter((r) => r.ok && r.report);
    if (okRuns.length > 0) {
      const names = [...new Set(okRuns.flatMap((r) => (r.report.results || []).map((x) => x.name)))];
      const header = ["Probe".padEnd(38), ...okRuns.map((r) => `${r.host} (${r.report.arch})`.padStart(20))].join(" | ");
      console.log("\n" + header);
      console.log("-".repeat(header.length));
      for (const name of names) {
        const cols = [name.padEnd(38)];
        for (const r of okRuns) {
          const item = (r.report.results || []).find((x) => x.name === name);
          cols.push((item ? `${item.median_ns_per_op.toFixed(2)} ns` : "n/a").padStart(20));
        }
        console.log(cols.join(" | "));
      }
      const pairNames = [...new Set(okRuns.flatMap((r) => (r.report.derived_pairs || []).map((x) => x.name)))];
      if (pairNames.length > 0) {
        console.log("\nDerived Cache-Knee / Branch-Penalty Ratios:");
        for (const pName of pairNames) {
          const cols = [pName.padEnd(42)];
          for (const r of okRuns) {
            const p = (r.report.derived_pairs || []).find((x) => x.name === pName);
            cols.push((p ? `${p.ratio.toFixed(2)}x (${p.penalty_ns_per_op >= 0 ? "+" : ""}${p.penalty_ns_per_op.toFixed(1)}ns)` : "n/a").padStart(22));
          }
          console.log(cols.join(" | "));
        }
      }
    }

    if (opts.out) {
      fs.mkdirSync(path.dirname(opts.out), { recursive: true });
      fs.writeFileSync(opts.out, JSON.stringify(summary, null, 2) + "\n");
      console.log(`\nWrote cross-arch fan-out report: ${opts.out}`);
    }

    const failed = runs.filter((r) => !r.ok);
    if (failed.length > 0) {
      for (const f of failed) {
        console.error(`host ${f.host} FAILED: ${f.error}`);
      }
      process.exit(1);
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

main();
