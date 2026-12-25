#!/usr/bin/env node
// Side-by-side run of the current evm2 block runner and txcapsule on identical bundles.
//
//   node check.mjs --baseline path/to/blocks-evm2 --candidate path/to/txcapsule --work DIR
//                  [--mix mainnet|hot|compute] [--blocks 100] [--txs 250] [--rounds 5]
//
// Correctness and negative controls run first; any failure exits 1 before timing starts.
// Every time is the wall clock of a whole process, from the bundle or capsule file to the verdict.
import { spawnSync } from "node:child_process";
import { mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { cpus } from "node:os";
import { join } from "node:path";

const opts = { baseline: null, candidate: null, work: null, mix: "mainnet", blocks: "100", txs: "250", rounds: "5" };
for (let i = 2; i < process.argv.length; i += 2) {
  const name = process.argv[i].replace(/^--/, "");
  if (!(name in opts) || process.argv[i + 1] === undefined) throw new Error(`bad argument ${process.argv[i]}`);
  opts[name] = process.argv[i + 1];
}
for (const name of ["baseline", "candidate", "work"]) if (!opts[name]) throw new Error(`--${name} is required`);
const { baseline, candidate, mix } = opts;
mkdirSync(opts.work, { recursive: true });
const at = (name) => join(opts.work, `${mix}-${name}`);
const [raw, sealed, faulty, capsules, single, report] =
  ["raw.json", "sealed.json", "faulty.json", "all.txc", "one.txc", "report.json"].map(at);

function run(command, args, want = 0) {
  const started = performance.now();
  const r = spawnSync(command, args, { encoding: "utf8", maxBuffer: 1 << 28 });
  const ms = performance.now() - started;
  if (r.status !== want) {
    throw new Error(`${command} ${args.join(" ")}\nexit ${r.status}, expected ${want}\n${r.stdout}${r.stderr}`);
  }
  return { ms, out: r.stdout.trim(), err: r.stderr.trim() };
}
const node = (script, ...args) => run(process.execPath, [join(import.meta.dirname, "gen", script), ...args]);
const old = (bundle, want) => run(baseline, ["--bundle", bundle, "--warmup", "0", "--iterations", "1"], want);
const verify = (args, want = 0) => {
  const r = run(candidate, ["verify", capsules, "--json", report, ...args], want);
  return { ...r, report: want === 2 ? null : JSON.parse(readFileSync(report, "utf8")) };
};
const check = (name, ok, note = "") => {
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${note && `: ${note}`}`);
  if (!ok) process.exit(1);
};

console.log(`# ${mix}, ${opts.blocks} blocks of ${opts.txs}`);
console.log(node("gen-bundle.mjs", "--out", raw, "--mix", mix, "--blocks", opts.blocks, "--txs", opts.txs).out);
const record = run(candidate, ["record", "--bundle", raw, "--out", capsules, "--seal", sealed]);
console.log(record.out);

// A synthetic contract that halts at once burns its gas limit and makes any engine look fast.
const failed = JSON.parse(readFileSync(sealed, "utf8")).blocks.flatMap((b) => b.transactions).filter((t) => !t.expected_status).length;
const share = failed / (opts.blocks * opts.txs);
check("few transactions fail", share < 0.05, `${failed} failed`);
const used = run(candidate, ["stats", capsules]).out;
const needed = { mainnet: ["MULMOD", "SELFDESTRUCT", "TSTORE", "CREATE"], hot: ["SSTORE"], compute: ["MULMOD"] }[mix];
check(`the workload executes ${needed.join(", ")}`, needed.every((op) => new RegExp(`^${op} `, "m").test(used)));

check("current evm2 runner accepts the sealed receipts", true, old(sealed).out);
const again = at("again.txc");
run(candidate, ["record", "--bundle", sealed, "--out", again]);
check("recording the sealed bundle again gives the same bytes", readFileSync(again).equals(readFileSync(capsules)));
const clean = verify(["--threads", "4"]);
check("all capsules reproduce, 4 threads, chain linked", clean.report.linked && clean.report.divergent.length === 0, clean.out.split("\n")[0]);
check("in-order replay agrees", verify(["--in-order"]).report.divergent.length === 0);
const second = verify(["--threads", "4", "--engine", "revm"]);
check("revm reproduces every receipt, log and state write", second.report.divergent.length === 0);

// A bug that costs the same gas: MULMOD and ADDMOD swapped. The runner sees the same bug through
// a bundle whose contracts have the two opcodes swapped.
const faults = mix === "hot" ? ["ADD:SUB", 0x01, 0x03] : ["MULMOD:ADDMOD", 0x09, 0x08];
node("fault-bundle.mjs", sealed, faulty, String(faults[1]), String(faults[2]));
const blind = spawnSync(baseline, ["--bundle", faulty, "--warmup", "0", "--iterations", "1"], { encoding: "utf8" });
const lines = `${blind.stdout}${blind.stderr}`.trim();
const silent = verify(["--threads", "4", "--fault", faults[0]], 1).report;
console.log(`     ${faults[0]} bug: current runner exit ${blind.status}: ${lines}`);
console.log(`     ${faults[0]} bug: txcapsule ${silent.divergent.length} divergent, ${silent.receipt_visible} visible in receipts`);
check("txcapsule reports the state-only bug", silent.divergent.length > 0);

// Selecting by opcode footprint must never miss a divergence.
const names = (r) => r.divergent.map((d) => d.capsule).join();
let selected = 0;
for (const pair of ["ADD:SUB", "MUL:DIV", "LT:GT", "SHL:SHR", "MULMOD:ADDMOD", "TIMESTAMP:NUMBER", "CALLER:ORIGIN", "XOR:OR", "MLOAD:POP"]) {
  const all = spawnSync(candidate, ["verify", capsules, "--json", report, "--threads", "4", "--fault", pair], { encoding: "utf8" });
  if (all.status > 1) throw new Error(all.stderr);
  const full = JSON.parse(readFileSync(report, "utf8"));
  const part = spawnSync(candidate, ["verify", capsules, "--json", report, "--threads", "4", "--fault", pair, "--affected-by", pair.replace(":", ",")], { encoding: "utf8" });
  if (part.status > 1) throw new Error(part.stderr);
  const few = JSON.parse(readFileSync(report, "utf8"));
  check(`footprint selection finds all of ${pair}`, names(full) === names(few), `${full.divergent.length} divergent, ${full.receipt_visible} visible in receipts, ran ${few.checked} of ${full.capsules}`);
  selected += full.divergent.length;
}
check("the opcode swaps were not vacuous", selected > 0);

// Root causes: independent capsules against continuing on a diverged state.
const loud = { mainnet: "LT:GT", hot: "ADD:SUB", compute: "SHL:SHR" }[mix];
const apart = verify(["--threads", "4", "--fault", loud], 1).report;
const chained = verify(["--in-order", "--fault", loud], 1).report;
console.log(`     ${loud} bug: ${apart.divergent.length} capsules diverge on their own, ${chained.divergent.length} when replayed in order on the diverged state`);

// One transaction as a file.
const last = `${26_000_000 + Number(opts.blocks) - 1}:${Number(opts.txs) - 1}`;
run(candidate, ["extract", capsules, "--tx", last, "--out", single]);
check("an extracted transaction verifies alone", run(candidate, ["verify", single, "--tx", last]).out.includes("0 divergent"), `${statSync(single).size} bytes`);

// Damaged files are refused.
const bytes = readFileSync(capsules);
for (const where of [0.3, 0.999]) {
  const bad = Buffer.from(bytes);
  bad[Math.floor(bad.length * where)] ^= 1;
  writeFileSync(at("bad.txc"), bad);
  const refused = spawnSync(candidate, ["verify", at("bad.txc"), "--threads", "4"], { encoding: "utf8" });
  check(`a flipped bit at ${where * 100}% is refused`, refused.status === 2, refused.stderr.trim());
}

const cases = {
  "current runner, whole range": () => old(sealed),
  "txcapsule in order, 1 thread": () => verify(["--in-order"]),
  "txcapsule, 1 thread": () => verify(["--threads", "1"]),
  "txcapsule, 2 threads": () => verify(["--threads", "2"]),
  "txcapsule, 4 threads": () => verify(["--threads", "4"]),
  "txcapsule, 4 threads, no link pass": () => verify(["--threads", "4", "--no-link"]),
  "txcapsule, only MULMOD users, 4 threads": () => verify(["--threads", "4", "--affected-by", "MULMOD"]),
  "txcapsule, last transaction only": () => verify(["--tx", last]),
};
const times = Object.fromEntries(Object.keys(cases).map((name) => [name, []]));
let inner = 0;
for (let round = 0; round < Number(opts.rounds); round++) {
  for (const [name, job] of Object.entries(cases)) {
    const r = job();
    times[name].push(r.ms);
    if (name.startsWith("current")) inner = Number(/cold ([\d.]+) ms/.exec(r.out)?.[1]);
  }
}
const median = (list) => list.toSorted((a, b) => a - b)[Math.floor(list.length / 2)];
const base = median(times["current runner, whole range"]);
console.log(`\n${cpus()[0].model}, ${cpus().length} CPUs, ${opts.rounds} rounds, bundle ${statSync(sealed).size} bytes, capsules ${statSync(capsules).size} bytes, gas ${clean.report.gas}`);
console.log(`record (once): ${record.ms.toFixed(0)} ms; current runner's own replay clock: ${inner} ms`);
console.log("| time to verdict | median ms | min | max | vs current |\n| :-- | --: | --: | --: | --: |");
for (const [name, list] of Object.entries(times)) {
  console.log(`| ${name} | ${median(list).toFixed(1)} | ${Math.min(...list).toFixed(1)} | ${Math.max(...list).toFixed(1)} | ${(base / median(list)).toFixed(2)}x |`);
}
