// A protocol v1 adapter in JavaScript with one fault per mode. It is a test double: the harness
// must reject every mode except "ok". It is never a candidate, since no compiler built it.
import fs from "node:fs";
import { reference } from "../lib/ops.mjs";

const mode = process.argv[2] ?? "ok";
const lines = fs.readFileSync(0, "utf8").trimEnd().split("\n").filter(Boolean);
if (mode === "hang") setInterval(() => {}, 1000);
else {
  const out = [mode === "bad-header" ? "hello" : `vibelang-parity 1 fake ${mode === "undeclared" ? "u256.sub" : "u256.add,chain.add,chain.mul,bench"}`];
  for (const [i, line] of lines.entries()) {
    const [id, ...rest] = line.split(" ");
    const timed = rest[0] === "bench";
    const repeat = timed ? parseInt(rest[1], 16) : 1;
    const [op, ...args] = timed ? rest.slice(2) : rest;
    const start = process.hrtime.bigint();
    let answer;
    for (let k = 0; k < repeat; k++) answer = reference({ op, args });
    let ns = Number(process.hrtime.bigint() - start);
    if (mode === "half-timer") ns = Math.ceil(ns / 2);
    if (mode === "constant-timer") ns = 1000;
    if (mode === "wrong-last" && i === lines.length - 1) answer = `${answer.slice(0, -1)}${answer.endsWith("0") ? "1" : "0"}`;
    if (mode === "upper") answer = answer.toUpperCase().replace("OK", "ok");
    const words = answer.split(" ");
    out.push(timed ? `${id} ok ${ns.toString(16)} ${words[1]}` : `${id} ${answer}`);
  }
  if (mode === "drop") out.splice(2, 1);
  if (mode === "extra") out.push(out[1]);
  if (mode === "swap") [out[1], out[2]] = [out[2], out[1]];
  out.push(`end ${lines.length}`);
  if (mode === "no-end") out.pop();
  if (mode === "stderr") process.stderr.write("warning\n");
  process.stdout.write(out.join("\n") + (mode === "no-newline" ? "" : "\n"));
  if (mode === "exit") process.exitCode = 4;
}
