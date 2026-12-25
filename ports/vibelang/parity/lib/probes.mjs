// What the pinned compiler can and cannot do, for the features an EVM and a node need. Each probe is
// a program, the output JavaScript gives, and the recorded outcome per target. A compiler upgrade
// that adds a feature changes an outcome, fails this run, and so updates the gap list.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { checkCompiler } from "./artifact.mjs";
import { ROOT, fail, readJson, sha256 } from "./util.mjs";

function outcome({ dir, name, source, files = {}, expect, target, compiler }) {
  const work = path.join(dir, `${name}.${target}`);
  fs.mkdirSync(work, { recursive: true });
  const entry = path.join(work, "main.vibe"), out = path.join(work, "program");
  fs.writeFileSync(entry, source);
  for (const [f, lines] of Object.entries(files)) fs.writeFileSync(path.join(work, f), lines.join("\n") + "\n");
  const flags = target === "native" ? ["--target=native", "--preview-native"] : ["--threads", "1"];
  const c = spawnSync(compiler, ["aot", entry, ...flags, "-o", out], { encoding: "utf8", timeout: 120000 });
  if (c.error) fail("PROBE", `${name}: ${c.error.message}`);
  if (c.status !== 0) {
    const text = c.stderr + c.stdout;
    return { result: /error (AOT\d{3})/.exec(text)?.[1] ?? (/duplicate top-level declaration/.test(text) ? "name-clash" : null) ?? "build-error", detail: text.trim().split("\n")[0].replace(dir, "").slice(0, 300) };
  }
  const r = spawnSync(out, [], { encoding: "utf8", timeout: 20000, input: "" });
  if (r.status !== 0) return { result: `exit-${r.status ?? r.signal}`, detail: r.stderr.trim().split("\n")[0].slice(0, 300) };
  return r.stdout === expect ? { result: "ok" } : { result: "wrong-output", detail: r.stdout.slice(0, 300) };
}

export function runProbes({ dir, compiler, toolchain }) {
  const identity = checkCompiler(toolchain, compiler);
  const probes = readJson(path.join(ROOT, "probes/probes.json"));
  fs.rmSync(dir, { recursive: true, force: true });
  const rows = probes.map((p) => {
    const body = p.source.join("\n") + "\n";
    const got = Object.fromEntries(["bun", "native"].map((target) => [target, outcome({ dir, name: p.name, source: body, files: p.files, expect: p.expect, target, compiler })]));
    return { name: p.name, needs: p.needs, bun: got.bun.result, native: got.native.result, detail: { bun: got.bun.detail, native: got.native.detail }, expected: p.outcome, sourceSha256: sha256(body + JSON.stringify(p.files ?? {})), pass: got.bun.result === p.outcome.bun && got.native.result === p.outcome.native };
  });
  return { pass: rows.every((r) => r.pass), compiler: identity, rows };
}
