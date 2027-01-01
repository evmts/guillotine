// Builds and vouches for the Zig baseline oracle.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { REPO, ROOT, fail, gitBlob, readJson, sha256, sha256File, writeJson } from "./util.mjs";

const run = (cmd, args, env = {}) => {
  const r = spawnSync(cmd, args, { cwd: REPO, encoding: "utf8", env: { ...process.env, ...env }, maxBuffer: 2 ** 28 });
  if (r.status !== 0) fail("ORACLE", `${path.basename(cmd)} ${args.join(" ")} failed: ${(r.stderr || String(r.error)).trim().slice(-1500)}`);
  return r.stdout;
};

/** The worktree files the oracle is built from must be the baseline's, byte for byte. */
export function checkWorktree(modules) {
  const changed = [];
  for (const m of modules) {
    const file = path.join(REPO, m.path);
    if (!fs.existsSync(file)) changed.push(`${m.path} (missing)`);
    else if (gitBlob(fs.readFileSync(file)) !== m.blob) changed.push(m.path);
  }
  if (changed.length) fail("BASELINE", `${changed.length} Zig files differ from the pinned baseline: ${changed.slice(0, 5).join(", ")}`);
}

export function buildOracle({ config, modules, zig, out }) {
  if (!zig) fail("TOOLCHAIN", "set ZIG to the pinned Zig compiler");
  const version = run(zig, ["version"]).trim();
  if (version !== config.zig) fail("TOOLCHAIN", `zig reports ${version}, expected ${config.zig}`);
  checkWorktree(modules);
  const o = config.oracle;
  run(zig, o.build);
  const archive = path.join(REPO, o.archive);
  const shared = archive.endsWith(".so");
  const driver = path.join(ROOT, o.driver);
  fs.mkdirSync(path.dirname(out), { recursive: true });
  run("clang", ["-O2", "-std=c17", "-D_GNU_SOURCE", "-Wall", "-Wextra", "-Werror", "-c", driver, "-o", `${out}.o`]);
  const vendored = o.vendored ? [...o.vendored.flags, `-I${path.join(REPO, o.vendored.include)}`, ...o.vendored.sources.flatMap((d) => fs.readdirSync(path.join(REPO, d)).filter((f) => f.endsWith(".c")).sort().map((f) => path.join(REPO, d, f)))] : [];
  run("clang", ["-O2", `${out}.o`, ...vendored, archive, "-o", out, ...o.link, ...(shared ? [`-Wl,-rpath,${path.dirname(archive)}`] : [])]);
  const receipt = {
    schema: "vibelang-parity-oracle-v1", baseline: config.baseline, zig: version, command: ["zig", ...o.build], optimize: "ReleaseFast",
    archiveSha256: sha256File(archive), ...(shared ? { library: archive } : {}), driverSha256: sha256File(driver), sha256: sha256File(out),
    modulesSha256: sha256(modules.map((m) => `${m.blob} ${m.path}\n`).join("")),
  };
  writeJson(`${out}.receipt.json`, receipt);
  return receipt;
}

/** Follow relative `.zig` imports from `entry`, using the baseline inventory. */
export function importClosure(modules, entry) {
  const byPath = new Map(modules.map((m) => [m.path, m]));
  const seen = new Set(), queue = [entry];
  while (queue.length) {
    const p = queue.pop();
    if (seen.has(p)) continue;
    const m = byPath.get(p) ?? fail("ORACLE", `${p} is not in the baseline`);
    seen.add(p);
    for (const i of m.imports) if (i.endsWith(".zig")) queue.push(path.posix.normalize(path.posix.join(path.posix.dirname(p), i)));
  }
  return [...seen].sort().map((p) => byPath.get(p));
}

/** Compile the kernel oracle over a byte-exact copy of the baseline files it calls. */
export function buildKernelOracle({ config, modules, zig, out, optimize = "ReleaseFast" }) {
  const k = config.kernel;
  const files = importClosure(modules, k.entry);
  checkWorktree(files);
  const dir = `${out}.src`;
  fs.rmSync(dir, { recursive: true, force: true });
  for (const m of files) {
    const to = path.join(dir, path.relative(k.root, m.path));
    fs.mkdirSync(path.dirname(to), { recursive: true });
    fs.copyFileSync(path.join(REPO, m.path), to);
  }
  fs.copyFileSync(path.join(ROOT, k.driver), path.join(dir, "kernel_oracle.zig"));
  const command = ["build-exe", path.join(dir, "kernel_oracle.zig"), "-O", optimize, "-mcpu=native", "-lc", "-fllvm", `-femit-bin=${out}`];
  run(zig, command);
  const receipt = { schema: "vibelang-parity-oracle-v1", baseline: config.baseline, zig: config.zig, command: ["zig", ...command.map((c) => path.isAbsolute(c) ? path.basename(c) : c)], optimize, files: files.map((m) => m.path), driverSha256: sha256File(path.join(ROOT, k.driver)), sha256: sha256File(out) };
  writeJson(`${out}.receipt.json`, receipt);
  return receipt;
}

/** Load the oracle only when its receipt still describes it. */
export function loadOracle(config, file, driver = config.oracle.driver) {
  if (!file || !fs.existsSync(file)) fail("ORACLE", "no oracle binary; run `parity.mjs oracle` first");
  if (!fs.existsSync(`${file}.receipt.json`)) fail("ORACLE", "the oracle has no build receipt");
  const r = readJson(`${file}.receipt.json`);
  if (r.sha256 !== sha256File(file)) fail("ORACLE", "the oracle binary is not the one its receipt describes");
  if (r.baseline !== config.baseline) fail("ORACLE", `the oracle was built from ${r.baseline}`);
  if (r.optimize !== "ReleaseFast" || !r.command.some((x) => /(^|=)ReleaseFast$/.test(x))) fail("ORACLE", "the oracle is not a ReleaseFast build");
  // A shared library is loaded at run time, so it is part of the oracle.
  if (r.library && (!fs.existsSync(r.library) || sha256File(r.library) !== r.archiveSha256)) fail("ORACLE", "the shared library is not the one its receipt describes");
  if (r.driverSha256 !== sha256File(path.join(ROOT, driver))) fail("ORACLE", "the oracle driver changed after the build");
  return r;
}
