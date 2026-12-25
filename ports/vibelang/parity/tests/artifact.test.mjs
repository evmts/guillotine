import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { checkCompiler, identify, sourceClosure } from "../lib/artifact.mjs";

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "parity-art-"));
test.after(() => fs.rmSync(dir, { recursive: true }));
const write = (name, text) => { const f = path.join(dir, name); fs.writeFileSync(f, text); return f; };
const cc = (name, code, ...flags) => { const out = path.join(dir, name); const r = spawnSync("clang", ["-x", "c", "-", "-o", out, ...flags], { input: code, encoding: "utf8" }); assert.equal(r.status, 0, r.stderr); return out; };

test("scripts, foreign binaries and renamed runtimes are not AOT output", () => {
  assert.equal(identify(write("a.sh", "#!/bin/sh\nexit 0\n".padEnd(80))).kind, "unsupported");
  assert.match(identify(cc("plain", "int main(void){return 0;}")).reason, /lacks the vibelang aot native runtime/);
  assert.match(identify(cc("spawns", "#include <stdlib.h>\nint g_pool; int main(void){return system(\"true\");}")).reason, /imports outside the native runtime: system/);
  assert.match(identify(cc("zigsym", "int g_pool; int guillotine_call(void){return 0;} int main(void){return guillotine_call();}")).reason, /baseline symbols: guillotine_call/);
  assert.match(identify(cc("dl", "#include <dlfcn.h>\nint g_pool; int main(void){return dlopen(0,1)!=0;}")).reason, /dlopen/);
});
test("a runtime-shaped test executable passes the symbol check only", () => {
  const image = identify(cc("runtime", "int g_pool; int main(void){return g_pool;}"));
  assert.equal(image.kind, "aot-native", image.reason);
});
test("non-executable Mach-O objects and short headers are refused", () => {
  const header = Buffer.alloc(32);
  header.writeUInt32LE(0xfeedfacf);
  header.writeUInt32LE(1, 12);
  assert.equal(identify(write("object", header)).kind, "unsupported");
  assert.equal(identify(write("short", header.subarray(0, 4))).kind, "unsupported");
});
test("a Bun executable is named as one", () => {
  const js = write("x.ts", "console.log(1)");
  const out = path.join(dir, "bunexe");
  const r = spawnSync("bun", ["build", "--compile", js, "--outfile", out], { encoding: "utf8" });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(identify(out).kind, "bun-standalone");
});
test("the source closure refuses every way around a rewrite", () => {
  for (const [body, want] of [
    [`import { dlopen } from "bun:ffi"`, /foreign function call/], [`foreign "c" from "libguillotine" { }`, /foreign function call/], [`import { f } from "./k.zig" with { type: "ffi" }`, /import attribute/],
    [`const w = new WebAssembly.Module(x)`, /WebAssembly/], [`Bun.spawnSync(["guillotine"])`, /subprocess/], [`eval("1")`, /run time/], [`const m = await import("./x.ts")`, /run time/],
    [`import x from "guillotine"`, /imports "guillotine"/], [`import { a } from "./plain.ts"`, /not declared as a host module/], [`import { a } from "./gone.vibe"`, /does not exist/]]) {
    write("plain.ts", "export const a = 1");
    assert.throws(() => sourceClosure(write("m.vibe", body)), want, body);
  }
});
test("a declared host module is allowed, recorded as TypeScript, and held to the same rules", () => {
  const host = write("host.ts", `import { readFileSync } from "node:fs"; // not "bun:ffi"\nexport const a = readFileSync`);
  const entry = write("ok.vibe", `import { a } from "./host.ts"\n`);
  assert.deepEqual(sourceClosure(entry, [host]).map((s) => s.language), ["typescript-host", "vibelang"]);
  write("host.ts", `import { spawn } from "node:child_process"`);
  assert.throws(() => sourceClosure(entry, [host]), /subprocess/);
  write("host.ts", `import net from "node:net"`);
  assert.throws(() => sourceClosure(entry, [host]), /imports "node:net"/);
});
test("a compiler that is missing or is not the pinned one is refused", () => {
  const tc = { vibelang: { version: "VibeLang 0.0.16 (TypeScript 7.1.0-dev)", revision: "1".repeat(40) } };
  assert.throws(() => checkCompiler(tc, undefined), /set VIBELANG_BINARY/);
  const other = path.join(dir, "tsc");
  fs.writeFileSync(other, "#!/bin/sh\necho 'VibeLang 9.9.9'\n", { mode: 0o755 });
  assert.throws(() => checkCompiler(tc, other), /reports "VibeLang 9.9.9"/);
  fs.writeFileSync(other, "#!/bin/sh\necho 'VibeLang 0.0.16 (TypeScript 7.1.0-dev)'\n", { mode: 0o755 });
  assert.throws(() => checkCompiler(tc, other), /TOOLCHAIN/);
});
