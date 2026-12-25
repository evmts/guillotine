// From unseen bytecode to the first result, in a fresh process per sample:
//   node bench/cold.mjs MODULES SAMPLES FIXTURE...
// The interpreter's column is what a page pays today: load its module once, then make one call.
// The TinyGo ahead-of-time path is not here because a new contract needs a toolchain build first (see README).
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";
import { median, parse } from "./measure.mjs";

const self = fileURLToPath(import.meta.url), args = process.argv.slice(2), read = (file) => parse(JSON.parse(fs.readFileSync(file, "utf8")));
if (args[0] === "--child") {
  const [, lane, modules, file] = args, { compile, fromHex, instantiate } = await import("../evm2wasm.mjs"), c = read(file), code = fromHex(c.codeHex), gas = Number(c.limit) - c.intrinsic;
  let ok, laps;
  if (lane === "evm2wasm") {
    const { keccak } = await import("../test/keccak.mjs");
    const t0 = performance.now(), built = compile(code), t1 = performance.now(), contract = await instantiate(built, { keccak256: await keccak(modules) }), t2 = performance.now(); // the hash library's own load counts
    ok = contract.run(c.input, gas) === 1;
    const t3 = performance.now();
    laps = [t3 - t0, t1 - t0, t2 - t1, t3 - t2, built.wasm.length / 1024];
  } else {
    const dir = modules + "/node_modules/@tevm/guillotine-mini/", { createEvm } = await import(pathToFileURL(dir + "dist/index.js")), wasm = fs.readFileSync(dir + "zig-out/bin/guillotine_mini.wasm");
    const t0 = performance.now(), evm = await createEvm({ wasm, hardfork: "osaka" }), t1 = performance.now();
    ok = evm.callSync({ bytecode: code, data: c.input, gas: BigInt(gas) }).success;
    laps = [performance.now() - t0, t1 - t0, performance.now() - t1];
  }
  if (!ok) throw new Error("the contract failed");
  console.log(JSON.stringify(laps));
} else {
  const [modules, samples, ...files] = args, all = { evm2wasm: [], interpreter: [] }, lanes = Object.keys(all);
  console.log("| Contract | bytes | module KB | evm2wasm total ms | emit | engine | first call | interpreter total ms | load | first call |\n|---|" + "---:|".repeat(9));
  for (const file of files) {
    const got = { evm2wasm: [], interpreter: [] }, c = read(file), col = (lane, i) => median(got[lane].map((r) => r[i])).toFixed(1);
    for (let i = 0; i < Number(samples); i++) for (const lane of i % 2 ? lanes : lanes.slice().reverse()) got[lane].push(JSON.parse(execFileSync(process.execPath, [self, "--child", lane, modules, file], { encoding: "utf8" })));
    for (const lane of lanes) all[lane].push(...got[lane].map((r) => r[0]));
    console.log(`| ${c.name} | ${c.codeHex.length / 2} | ${col("evm2wasm", 4)} | ${[0, 1, 2, 3].map((i) => col("evm2wasm", i)).join(" | ")} | ${[0, 1, 2].map((i) => col("interpreter", i)).join(" | ")} |`);
  }
  for (const lane of lanes) { const v = all[lane].sort((a, b) => a - b); console.log(`${lane}: ${v.length} fresh processes, median ${median(v).toFixed(1)} ms, p95 ${v[Math.floor(v.length * 0.95)].toFixed(1)} ms, max ${v.at(-1).toFixed(1)} ms`); }
}
