// One process per round: node|bun lane.mjs MODULES TINYGO_WASM LANES FIXTURE... Prints one JSON line per measurement.
import fs from "node:fs";
import { pathToFileURL } from "node:url";
import { keccak } from "../test/keccak.mjs";
import { compiled, mini, parse, tinygo } from "./measure.mjs";

const [modules, wasm, lanes, ...files] = process.argv.slice(2), keccak256 = await keccak(modules);
const module = new WebAssembly.Module(fs.readFileSync(wasm)), miniDir = modules + "/node_modules/@tevm/guillotine-mini/";
const { createEvm } = await import(pathToFileURL(miniDir + "dist/index.js")), miniWasm = fs.readFileSync(miniDir + "zig-out/bin/guillotine_mini.wasm");
for (const file of files) for (const lane of lanes.split(",")) {
  const c = parse(JSON.parse(fs.readFileSync(file, "utf8")));
  const r = lane === "evm2wasm" ? await compiled(c, keccak256) : lane === "guillotine-mini" ? await mini(c, createEvm, miniWasm) : await tinygo(c, module, lane.replace("tinygo-wasm-", ""), false);
  console.log(JSON.stringify({ file, lane, ...r }));
}
