// Interleaved comparison of the original runner, @tevm/guillotine-mini and evm2wasm on identical fixtures.
//   node bench/run.mjs --native DIR --modules DIR [--chrome PATH] [--rounds 3] [--json FILE] FIXTURE...
// With --json the raw rounds are kept, and a later run with the same file adds to them.
// DIR holds the original's binaries: tinygo-native, go-native, tinygo.wasm (see README).
// Every measurement must report success and the same gas and output as every other one, or the run fails.
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { median, parse } from "./measure.mjs";

const here = fileURLToPath(new URL(".", import.meta.url)), options = { rounds: "3" }, files = [];
for (const a = process.argv.slice(2); a.length;) { const x = a.shift(); if (x.startsWith("--")) options[x.slice(2)] = a.shift(); else files.push(path.resolve(x)); }
const { native, modules, chrome, json } = options, rounds = Number(options.rounds), wasm = path.join(native, "tinygo.wasm");
const WEB = ["evm2wasm", "guillotine-mini", "tinygo-wasm-interp", "tinygo-wasm-aot"], LANES = [...WEB.map((l) => "node " + l), ...WEB.map((l) => "bun " + l), ...(chrome ? WEB.map((l) => "chrome " + l) : []), "native tinygo-interp", "native tinygo-aot", "native go-interp", "native go-aot"];
const rows = new Map(files.map((f) => [f, { fixture: JSON.parse(fs.readFileSync(f, "utf8")), ns: {}, answer: null }]));
const before = json && fs.existsSync(json) ? JSON.parse(fs.readFileSync(json, "utf8")) : null;
if (before) for (const r of before.rows) { const [, row] = [...rows].find(([f]) => path.basename(path.dirname(f)) + "/" + path.basename(f) === r.file); row.ns = r.ns; row.answer = r.answer; }

function record(engine, { file, lane, ns, gas, output, success }) {
  const row = rows.get(file), answer = `${success} ${gas} ${output}`;
  row.answer ??= answer;
  if (!success || answer !== row.answer) throw new Error(`${row.fixture.name}: ${engine} ${lane} gave ${answer}, expected ${row.answer}`);
  (row.ns[`${engine} ${lane}`] ??= []).push(ns);
}
function nativeRound(order) {
  for (const file of order) for (const bin of ["tinygo", "go"]) for (const mode of ["interp", "aot"]) {
    const c = parse(rows.get(file).fixture), r = JSON.parse(execFileSync(path.join(native, bin + "-native"), [mode, c.codeHex, c.inputHex, c.limit, "101"]));
    record("native", { file, lane: `${bin}-${mode}`, ns: r.median_ns, gas: r.gas_used, output: r.output_hex, success: r.success });
  }
}
function scriptRound(engine, order, lanes) {
  const out = execFileSync(engine, [here + "lane.mjs", modules, wasm, lanes.join(), ...order], { encoding: "utf8", maxBuffer: 1 << 26 });
  for (const line of out.trim().split("\n")) record(engine, JSON.parse(line));
}
async function chromeRound(order, lanes) {
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), "evm2wasm-chrome-")), root = path.resolve(here, "..");
  const types = { ".html": "text/html", ".mjs": "text/javascript", ".js": "text/javascript", ".wasm": "application/wasm" };
  let settle;
  const finished = new Promise((resolve, reject) => { settle = { resolve, reject }; });
  const server = http.createServer((q, s) => {
    s.setHeader("Cross-Origin-Opener-Policy", "same-origin"); s.setHeader("Cross-Origin-Embedder-Policy", "require-corp"); // finer page clock
    if (q.url === "/plan") return s.end(JSON.stringify({ lanes, fixtures: order.map((file) => ({ file, fixture: rows.get(file).fixture })) }));
    if (q.url === "/result") {
      let body = "";
      q.on("data", (d) => { body += d; }).on("end", () => {
        s.end();
        const r = JSON.parse(body);
        try { if (r.error) throw new Error(r.error); if (r.done) settle.resolve(r.agent); else record("chrome", r); } catch (e) { settle.reject(e); }
      });
      return;
    }
    const file = q.url === "/tinygo.wasm" ? wasm : q.url.startsWith("/modules/") ? path.join(modules, "node_modules", path.normalize(q.url.slice(9))) : path.join(root, path.normalize(q.url));
    fs.readFile(file, (e, data) => { if (e) s.writeHead(404); else s.setHeader("Content-Type", types[path.extname(file)] ?? "text/plain"); s.end(data); });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const browser = spawn(chrome, ["--headless=new", "--no-sandbox", "--disable-gpu", "--no-first-run", "--disable-background-networking", "--disable-component-update", `--user-data-dir=${profile}`, `http://127.0.0.1:${server.address().port}/bench/page.html`], { stdio: "ignore", env: { ...process.env, HOME: profile } });
  const timer = setTimeout(() => settle.reject(new Error("the page did not finish in 200 s")), 200000);
  try { return await finished; } finally { clearTimeout(timer); browser.kill(); server.close(); server.closeAllConnections(); }
}

let agent = null;
const done = before ? before.rows[0].ns["native go-aot"].length : 0;
for (let round = done; round < done + rounds; round++) { // odd rounds run everything in reverse order
  const flip = (list) => (round % 2 ? list.slice().reverse() : list), order = flip(files), lanes = flip(WEB);
  const steps = [() => nativeRound(order), () => scriptRound("node", order, lanes), () => scriptRound("bun", order, lanes), ...(chrome ? [async () => { agent = await chromeRound(order, lanes); }] : [])];
  for (const step of flip(steps)) await step();
}
const lanes = LANES.filter((l) => [...rows.values()][0].ns[l]), table = [...rows.values()].map(({ fixture, ns }) => ({ name: fixture.name, ns }));
console.log(`| Contract, median ns | ${lanes.join(" | ")} |\n|---|${"---:|".repeat(lanes.length)}`);
for (const r of table) console.log(`| ${r.name} | ${lanes.map((l) => Math.round(median(r.ns[l])).toLocaleString("en-US")).join(" | ")} |`);
console.log(`| typical spread, max/min over rounds | ${lanes.map((l) => median(table.map((r) => Math.max(...r.ns[l]) / Math.min(...r.ns[l]))).toFixed(2) + "x").join(" | ")} |\n`);
console.log("| evm2wasm in | against | geomean | worst contract | faster on | faster in every pairing of rounds |\n|---|---|---:|---|---:|---:|");
for (const engine of ["node", "bun", "chrome"]) for (const l of lanes) {
  const us = `${engine} evm2wasm`;
  if (!lanes.includes(us) || l === us || !(l.startsWith(engine) || l.startsWith("native"))) continue;
  const gain = table.map((r) => [median(r.ns[l]) / median(r.ns[us]), r.name, Math.min(...r.ns[l]) > Math.max(...r.ns[us])]).sort((a, b) => a[0] - b[0]);
  const mean = Math.exp(gain.reduce((t, [g]) => t + Math.log(g), 0) / gain.length);
  console.log(`| ${engine} | ${l} | ${mean.toFixed(2)}x | ${gain[0][1]} ${gain[0][0].toFixed(2)}x | ${gain.filter(([g]) => g > 1).length}/${gain.length} | ${gain.filter(([, , all]) => all).length}/${gain.length} |`);
}
const kept = [...rows].map(([f, r]) => ({ file: path.basename(path.dirname(f)) + "/" + path.basename(f), answer: r.answer, ns: r.ns }));
if (json) fs.writeFileSync(json, JSON.stringify({ cpu: os.cpus()[0].model, node: process.version, chrome: agent, rows: kept }) + "\n");
console.log(`${table[0].ns[lanes[0]].length} rounds on ${os.cpus()[0].model}, Node ${process.version}${agent ? ", " + agent.match(/Chrome\/[\d.]+/) : ""}`);
