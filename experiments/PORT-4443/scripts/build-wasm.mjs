// Compiles the vendored, unmodified c-kzg and blst sources to one WebAssembly file.
//
//   node scripts/build-wasm.mjs --ckzg <path to c-kzg-4844> [--out dist] [--flags=-O3]
//
// The compiler is `zig cc`. Set ZIG to the zig executable; the ziglang wheel on
// PyPI ships one. Zig supplies the WASI libc, so no sysroot is needed.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const here = dirname(fileURLToPath(import.meta.url));
const { values } = parseArgs({
  options: {
    ckzg: { type: "string" },
    out: { type: "string", default: join(here, "..", "dist") },
    name: { type: "string", default: "ckzg.wasm" },
    // The field arithmetic is loops over 12 limbs. Unrolling and inlining them cut the time of
    // a cell-proof call by 20 to 41% against plain -O3 in seven interleaved rounds, for 160 kB
    // more download after compression.
    flags: { type: "string", default: "-O3 -mllvm -unroll-threshold=3000 -mllvm -inline-threshold=3000" },
  },
});
if (!values.ckzg) {
  console.error("--ckzg must point at a c-kzg-4844 checkout that contains src/ and blst/");
  process.exit(2);
}
const ckzg = resolve(values.ckzg);
const out = resolve(values.out);
mkdirSync(out, { recursive: true });

const target = join(out, values.name);
const args = [
  "cc",
  "-target", "wasm32-wasi",
  "-mexec-model=reactor",
  ...values.flags.split(/\s+/).filter(Boolean),
  "-fno-sanitize=undefined",
  "-fvisibility=hidden",
  // See kz_free in wasm/exports.c. The sources stay unmodified.
  "-Dfree=kz_free",
  // c-kzg asserts internal invariants; keep them, they trap instead of returning bad data.
  "-I", join(ckzg, "src"),
  "-I", join(ckzg, "blst", "bindings"),
  join(ckzg, "blst", "src", "server.c"),
  join(ckzg, "src", "ckzg.c"),
  join(here, "..", "wasm", "exports.c"),
  "-Wl,-z,stack-size=1048576",
  "-Wl,--strip-all",
  "-o", target,
];
const run = spawnSync(process.env.ZIG ?? "zig", args, { stdio: "inherit" });
if (run.error) throw run.error;
if (run.status !== 0) process.exit(run.status ?? 1);

// The text file lists G1 Lagrange, G2 monomial and G1 monomial points in hex. The
// same bytes in binary are half the size and need no parser in the browser.
const lines = readFileSync(join(ckzg, "src", "trusted_setup.txt"), "utf8").split(/\s+/).filter(Boolean);
const [g1Count, g2Count] = [Number(lines[0]), Number(lines[1])];
if (g1Count !== 4096 || g2Count !== 65 || lines.length !== 2 + 2 * g1Count + g2Count) {
  throw new Error("unexpected trusted setup layout");
}
const setup = Buffer.from(lines.slice(2).join(""), "hex");
if (setup.length !== 2 * g1Count * 48 + g2Count * 96) throw new Error("unexpected trusted setup size");
writeFileSync(join(out, "trusted_setup.bin"), setup);

const wasm = readFileSync(target);
const imports = WebAssembly.Module.imports(new WebAssembly.Module(wasm));
console.log(JSON.stringify({
  wasm: target,
  bytes: wasm.length,
  sha256: createHash("sha256").update(wasm).digest("hex"),
  setupBytes: setup.length,
  imports: imports.map((entry) => `${entry.module}.${entry.name}`),
}));
