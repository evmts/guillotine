#!/usr/bin/env node
// Swaps two opcodes in every contract of a bundle, skipping PUSH data and bytes that
// cannot run (from a terminating instruction to the next JUMPDEST). Feeding the result to a block
// runner shows what it would report for an engine that confuses the two.
//
//   node fault-bundle.mjs IN.json OUT.json 0x09 0x08
import { readFileSync, writeFileSync } from "node:fs";

const [from, to, ...ops] = process.argv.slice(2);
const [a, b] = ops.map(Number);
if (!to || !Number.isInteger(a) || !Number.isInteger(b)) throw new Error("usage: fault-bundle.mjs IN OUT OP OP");
const bundle = JSON.parse(readFileSync(from, "utf8"));
const ENDS = new Set([0x00, 0x56, 0xf3, 0xfd, 0xfe, 0xff]);
let swapped = 0;
bundle.codes = bundle.codes.map((code) => {
  const bytes = Buffer.from(code.slice(2), "hex");
  if (bytes[0] === 0xef) return code;
  let live = true;
  for (let pc = 0; pc < bytes.length; pc++) {
    const op = bytes[pc];
    live ||= op === 0x5b;
    if (live && (op === a || op === b)) {
      bytes[pc] = op === a ? b : a;
      swapped++;
    }
    live &&= !ENDS.has(op);
    if (op >= 0x60 && op <= 0x7f) pc += op - 0x5f;
  }
  return "0x" + bytes.toString("hex");
});
writeFileSync(to, JSON.stringify(bundle));
console.log(`${to}: swapped ${swapped} opcodes`);
