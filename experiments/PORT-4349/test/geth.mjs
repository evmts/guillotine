// Differential fuzz against go-ethereum:
//   node test/geth.mjs ORACLE_BINARY FIRST_SEED COUNT [directory with node_modules]
// Prints every disagreement with its generator and seed, then a tally.
import { spawn } from "node:child_process";
import { compile, instantiate, toHex } from "../evm2wasm.mjs";
import { interpret } from "../reference.mjs";
import * as programs from "./programs.mjs";
import { keccak } from "./keccak.mjs";

const [oracle, first, count, modules] = process.argv.slice(2);
const keccak256 = await keccak(modules);
const cases = [];
for (let seed = Number(first); seed < Number(first) + Number(count); seed++) {
  for (const kind of ["opcodeCase", "program", "hostile", "spaghetti"]) cases.push({ kind, seed, ...programs[kind](programs.rng(seed)) });
}
const child = spawn(oracle, { stdio: ["pipe", "pipe", "inherit"] });
let text = "";
child.stdout.on("data", (d) => { text += d; });
const closed = new Promise((done) => child.on("close", done));
child.stdin.end(cases.map((c) => `${toHex(c.code).slice(2) || "-"} ${toHex(c.input).slice(2) || "-"} ${c.gas}\n`).join(""));
const exit = await closed, lines = text.trim().split("\n");
if (exit !== 0 || lines.length !== cases.length) throw new Error(`oracle exited with ${exit} after ${lines.length} of ${cases.length} results`);

const show = (status, gasLeft, output) => `${status} ${gasLeft} ${toHex(output)}`, tally = {};
let mismatches = 0;
for (const [i, c] of cases.entries()) {
  const r = interpret(c.code, c.input, c.gas, keccak256), rows = { reference: show(r.status, r.gasLeft, r.output) };
  for (const dispatch of [false, true]) {
    const compiled = compile(c.code, { dispatch }), contract = await instantiate(compiled, { keccak256 });
    rows[dispatch ? "forced dispatch" : "default"] = show(contract.run(c.input, c.gas), contract.gasLeft, contract.output);
    if (!dispatch) { const key = `${c.kind} ${compiled.mode} status ${r.status}`; tally[key] = (tally[key] ?? 0) + 1; }
  }
  if (r.status !== 4) rows.geth = lines[i]; // geth implements the opcodes this subset rejects
  if (new Set(Object.values(rows)).size > 1) { mismatches++; console.log("MISMATCH", c.kind, c.seed, rows, toHex(c.code)); }
}
console.log(tally);
console.log(`${cases.length} programs, both code paths, ${mismatches} mismatches`);
process.exitCode = mismatches ? 1 : 0;
