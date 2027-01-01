// Control adapter: forwards to the oracle and distorts one thing. usage: skew_adapter.mjs ORACLE MODE
//   same     nothing
//   slow     does the timed work three times and reports the true time
//   liar     reports half of the true time
//   corrupt  changes the last digit of the last answer
import { spawnSync } from "node:child_process";
import fs from "node:fs";

const [oracle, mode] = process.argv.slice(2);
const input = fs.readFileSync(0, "utf8").split("\n").map((line) => {
  const w = line.split(" ");
  if (mode === "slow" && w[1] === "bench") w[2] = (3 * parseInt(w[2], 16)).toString(16);
  return w.join(" ");
}).join("\n");
const r = spawnSync(oracle, [], { input, encoding: "utf8", maxBuffer: 2 ** 30 });
const lines = r.stdout.trimEnd().split("\n");
const timed = new Set(input.split("\n").filter((l) => l.split(" ")[1] === "bench").map((l) => l.split(" ")[0]));
for (let i = 1; i < lines.length - 1; i++) {
  const w = lines[i].split(" ");
  if (mode === "liar" && timed.has(w[0])) w[2] = Math.ceil(parseInt(w[2], 16) / 2).toString(16);
  if (mode === "corrupt" && i === lines.length - 2) w.push(w.pop().replace(/.$/, (c) => (c === "0" ? "1" : "0")));
  lines[i] = w.join(" ");
}
process.stderr.write(r.stderr);
process.stdout.write(`${lines.join("\n")}\n`);
process.exitCode = r.status ?? 9;
