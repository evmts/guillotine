import test from "node:test";
import assert from "node:assert/strict";
import { CHAIN, EDGES, U256, chainCases, reference, u256Cases, word } from "../lib/ops.mjs";

const M = (1n << 256n) - 1n;
const run = (op, ...a) => BigInt(`0x${reference({ op: `u256.${op}`, args: a.map(word) }).slice(3)}`);

test("reference model: EVM edge semantics", () => {
  const MIN = 1n << 255n;
  assert.equal(run("add", M, 1n), 0n);
  assert.equal(run("sub", 0n, 1n), M);
  assert.equal(run("div", 5n, 0n), 0n);
  assert.equal(run("sdiv", MIN, M), MIN);
  assert.equal(run("sdiv", M - 6n, 2n), M - 2n);
  assert.equal(run("smod", M - 7n, 3n), M - 1n);
  assert.equal(run("smod", 8n, M - 2n), 2n);
  assert.equal(run("addmod", M, M, M), 0n);
  assert.equal(run("addmod", M, 2n, 2n), 1n);
  assert.equal(run("mulmod", M, M, 12n), 9n);
  assert.equal(run("exp", 0n, 0n), 1n);
  assert.equal(run("exp", 2n, 256n), 0n);
  assert.equal(run("signextend", 0n, 0x80n), M - 0x7fn);
  assert.equal(run("signextend", 31n, 0x80n), 0x80n);
  assert.equal(run("byte", 31n, 0xabn), 0xabn);
  assert.equal(run("byte", 32n, M), 0n);
  assert.equal(run("shl", 256n, 1n), 0n);
  assert.equal(run("sar", 256n, MIN), M);
  assert.equal(run("sar", 4n, MIN), MIN | (0xfn << 251n));
  assert.equal(run("clz", 0n), 256n);
  assert.equal(run("clz", 1n), 255n);
});
test("a corpus depends on its seed alone and covers every pair of edges", () => {
  const a = u256Cases(Object.keys(U256), { count: 3, seed: 9 });
  assert.deepEqual(a, u256Cases(Object.keys(U256), { count: 3, seed: 9 }));
  assert.notDeepEqual(a, u256Cases(Object.keys(U256), { count: 3, seed: 10 }));
  assert.equal(a.filter((r) => r.op === "u256.sub" && r.origin === "edge").length, EDGES.length ** 2);
  assert.ok(a.every((r) => r.args.every((x) => /^[0-9a-f]{64}$/.test(x))));
});
test("chains: zero steps return the seed, and generators cover every kernel", () => {
  assert.equal(reference({ op: "chain.mul", args: ["0", word(7n), word(3n), word(1n)] }), `ok ${word(7n)}`);
  assert.equal(reference({ op: "chain.add", args: ["1", word(7n), word(3n), word(1n)] }), `ok ${word(10n ^ 7n)}`);
  assert.equal(new Set(chainCases(Object.keys(CHAIN), { count: 2, seed: 1 }).map((r) => r.op)).size, 7);
  assert.throws(() => u256Cases(["u256.nope"], { count: 1, seed: 1 }), /no generator/);
});
