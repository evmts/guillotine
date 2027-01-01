import assert from "node:assert/strict";
import test from "node:test";
import { blockCases, callCases, randomProgram } from "../lib/programs.mjs";
import { encode } from "../lib/protocol.mjs";
import { random } from "../lib/ops.mjs";

test("program corpora are functions of the seed and fit the protocol", () => {
  for (const f of [callCases, blockCases]) {
    assert.deepEqual(f({ count: 20, seed: 5 }), f({ count: 20, seed: 5 }));
    assert.notDeepEqual(f({ count: 20, seed: 5 }), f({ count: 20, seed: 6 }));
    encode(f({ count: 20, seed: 5 }));
  }
});
test("every opcode byte is tried on every fork", () => {
  const cases = callCases({ count: 0, seed: 1 });
  for (const fork of ["f", "10", "11", "12"]) {
    const alone = new Set(cases.filter((c) => c.args[0] === fork && c.args[4].length === 2).map((c) => c.args[4]));
    assert.equal(alone.size, 256);
  }
});
test("generated code is whole bytes and its conditional jumps land on JUMPDEST", () => {
  const r = random(9);
  for (let i = 0; i < 300; i++) {
    const code = randomProgram(r, 40, "12", [2, 0x1001]);
    assert.match(code, /^(?:[0-9a-f]{2})+$/);
    const b = Buffer.from(code, "hex");
    for (let pc = 0; pc < b.length; pc++) {
      if (b[pc] === 0x61 && b[pc + 3] === 0x57) assert.equal(b[b.readUInt16BE(pc + 1)], 0x5b);
      if (b[pc] >= 0x60 && b[pc] <= 0x7f) pc += b[pc] - 0x5f;
    }
  }
});
