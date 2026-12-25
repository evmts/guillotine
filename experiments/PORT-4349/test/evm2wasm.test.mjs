import assert from "node:assert/strict";
import fs from "node:fs";
import { test } from "node:test";
import * as real from "../evm2wasm.mjs";
import { interpret } from "../reference.mjs";
import * as programs from "./programs.mjs";
import { keccak } from "./keccak.mjs";

const { compile, instantiate, fromHex, toHex, transactionGas } = real;
const keccak256 = await keccak();
const KINDS = ["opcodeCase", "program", "hostile", "spaghetti"];
const show = (status, gasLeft, output) => `status ${status} gas left ${gasLeft} output ${toHex(output)}`;

// Run twice on one instance: a second call must not see anything the first one left behind.
async function execute(code, input, gas, { dispatch = false, compiler = real } = {}) {
  const compiled = compiler.compile(code, { dispatch }), contract = await compiler.instantiate(compiled, { keccak256 });
  const runs = [0, 1].map(() => show(contract.run(input, gas), contract.gasLeft, contract.output));
  return { compiled, runs };
}
function expected(code, input, gas) { const r = interpret(code, input, gas, keccak256); return show(r.status, r.gasLeft, r.output); }
async function check(code, input, gas, label, modes = [false, true]) {
  const want = expected(code, input, gas);
  for (const dispatch of modes) for (const got of (await execute(code, input, gas, { dispatch })).runs) assert.equal(got, want, `${label} dispatch=${dispatch} code=${toHex(code)}`);
}
const none = new Uint8Array(0);

for (const kind of KINDS) {
  test(`${kind}: 250 seeds match the reference in both code paths`, async () => {
    for (let seed = 1; seed <= 250; seed++) { const p = programs[kind](programs.rng(seed)); await check(p.code, p.input, p.gas, `${kind} seed ${seed}`); }
  });
}

test("every gas limit from zero to completion gives the reference result", async () => {
  const a = new programs.Asm(); // three rounds, each depending on GAS, memory, a hash, transient storage and EXP
  a.push(3).label("top").op(0x80).push(32).op(0x02, 0x5a, 0x90, 0x52); // mem[32 n] = GAS
  a.push(128).op(0x5f, 0x20, 0x81, 0x5d, 0x80, 0x5c); // t[n] = keccak(mem[0..128]); load it back
  a.push(7).op(0x0a).push(200).op(0x52); // mem[200] = 7 ** hash
  a.push(1).op(0x90, 0x03, 0x80).ref("top").op(0x57).push(256).op(0x5f, 0xf3);
  const code = a.bytes();
  const full = interpret(code, none, 100000, keccak256), used = 100000 - full.gasLeft;
  assert.equal(full.status, 1);
  assert.ok(used > 5000 && full.output.length === 256, `the program does its work, using ${used} gas`);
  for (const dispatch of [false, true]) {
    const contract = await instantiate(compile(code, { dispatch }), { keccak256 });
    for (let gas = 0; gas <= used + 40; gas++) assert.equal(show(contract.run(none, gas), contract.gasLeft, contract.output), expected(code, none, gas), `gas ${gas} of ${used}`);
  }
});

test("the original runner's unit vectors", async () => {
  const wide = "7f" + "ff".repeat(32);
  for (const [name, hex, gas, status, left, output] of [
    ["implicit stop", "", 0, 1, 0, "0x"], ["push padding", "6101", 3, 1, 0, "0x"], ["underflow", "01", 100, 3, 0, "0x"],
    ["out of gas", "5f", 1, 3, 0, "0x"], ["jump into push", "600456605b", 80, 3, 0, "0x"], ["untaken wide jump", `5f${wide}57`, 15, 1, 0, "0x"],
    ["zero length wide return", `5f${wide}f3`, 20, 1, 15, "0x"], ["revert", "5f5ffd", 7, 2, 3, "0x"],
    ["unsupported host operation", "54", 200, 4, 0, "0x"], ["operand order", "60056009035f5360015ff3", 40, 1, 18, "0x04"],
  ]) for (const dispatch of [false, true]) {
    const { runs } = await execute(fromHex(hex), none, gas, { dispatch });
    assert.deepEqual(runs, Array(2).fill(`status ${status} gas left ${left} output ${output}`), name);
  }
});

test("stack limit, memory reuse, transient reset and calldata reuse", async () => {
  await check(new Uint8Array(1024).fill(0x5f), none, 2048, "1024 items");
  await check(new Uint8Array(1025).fill(0x5f), none, 2050, "1025 items");
  await check(fromHex("5f5c5f5260075f5d60205ff3"), none, 1000, "a store after the load must not survive the call");
  await check(fromHex("60205160aa60205260405ff3"), none, 1000, "memory written after a read must be zero again");
  const contract = await instantiate(compile(fromHex("5f35602035015f5260205ff3")), { keccak256 });
  contract.run(new Uint8Array(64).fill(255), 1000);
  contract.run(fromHex("01"), 1000);
  assert.equal(toHex(contract.output), "0x01" + "00".repeat(31), "bytes of a longer earlier input must not leak");
  assert.throws(() => contract.run(none, 2 ** 24 + 1), RangeError);
  contract.run(new Uint8Array(3e6).fill(1), 1000); // forces the input area to grow
  assert.equal(toHex(contract.output), "0x" + "02".repeat(32));
});

test("regression: a block entered at heights 0 and 1 is two nodes", async () => {
  await check(fromHex("5b5f6000576004358081036000575f5260205ff3"), new Uint8Array(36).fill(7), 5000, "height key");
});

const MAX = 24576, fill = (f) => { const a = []; while (a.length < MAX) a.push(...f(a.length)); return Uint8Array.from(a.slice(0, MAX)); };
test("maximum-size hostile contracts compile and match", async () => {
  const input = new Uint8Array(32), hop = (n, step) => { const t = Math.min(n + step, MAX - 1); return [t >> 8, t & 255]; };
  for (const [name, code, mode] of [
    ["JUMPDEST bomb", fill((n) => (n ? [0x5b] : [0x5f, 0x35, 0x56])), "dispatch"],
    ["dynamic jumps", fill(() => [0x5b, 0x5f, 0x35, 0x56]), "dispatch"],
    ["fallthrough chain", fill(() => [0x5b]), "structured"],
    ["branch chain", fill((n) => [0x5b, 0x5f, 0x35, 0x61, ...hop(n, 7), 0x57]), "structured"],
    ["nested branches", fill((n) => [0x5b, 0x5f, 0x35, 0x61, ...hop(n, 8), 0x57, 0xfe]), "dispatch"],
    ["50,000 temporaries", fill(() => [0x5f, 0x35, 0x5f, 0x35, 0x52]), "structured"],
    ["growing stack", fromHex("5b5f355f56"), "dispatch"],
  ]) {
    const { compiled, runs } = await execute(code, input, 1 << 24);
    assert.equal(compiled.mode, mode, name);
    assert.deepEqual(runs, Array(2).fill(expected(code, input, 1 << 24)), name);
  }
});

const GAS = { checkedquote: 127693, merkle: 29931, pointers: 34881, quote: 37141, recursion: 71649, sort: 271152 }; // from the original runner
for (const [name, total] of Object.entries(GAS)) test(`Solidity ${name} matches the reference and the original's gas`, async () => {
  const w = JSON.parse(fs.readFileSync(new URL(`../fixtures/${name}.json`, import.meta.url))), code = fromHex(w.accounts[0].code), input = fromHex(w.tx.input);
  const { intrinsic, floor } = transactionGas(input), gas = Number(w.tx.gas_limit) - intrinsic;
  await check(code, input, gas, name);
  const contract = await instantiate(compile(code), { keccak256 });
  assert.equal(contract.run(input, gas), 1);
  assert.equal(Math.max(floor, intrinsic + gas - contract.gasLeft), total);
  await check(code, input.slice(0, 20), gas, name + " with short calldata");
  await check(code, input, 9000, name + " out of gas");
});

// Negative controls: each edit breaks one property, and the checks above must notice.
const MUTATIONS = {
  "JUMPDEST costs 2": ["def(0x5b, 0x5b, 1, 0, 0);", "def(0x5b, 0x5b, 2, 0, 0);"],
  "ADD drops a carry": ['.get(first).op("i64.or"); c = this.i64(); }\n        s = t;', '; c = this.i64(); }\n        s = t;'],
  "SUB swaps operands": ['this.get(x).get(y).op("i64.sub").set(s);', 'this.get(y).get(x).op("i64.sub").set(s);'],
  "division skips the add-back": ["(if (i64.lt_s d 0) (then", "(if (i64.lt_s 0 0) (then"],
  "jumps may land in PUSH data": ["if (op === 0x5b) labels[pc] = b.index;", "if (op === 0x5b) labels[pc] = b.index; for (let q = 1; q <= push; q++) if (code[pc + q] === 0x5b) labels[pc + q] = b.index;"],
  "memory is not cleared between calls": ['g.int(layout.mem).int(0).global("msize")', "g.int(layout.mem).int(0).int(0)"],
  "transient storage is not cleared": ['g.global("epoch").get(1n).op("i64.add")', "g.get(1n)"],
  "memory growth ignores the square term": ["(i32.shr_u (i32.mul w w) 9w)) (i32.add (i32.mul o 3w)", "0w) (i32.add (i32.mul o 3w)"],
  "a merge loses the top limb": ["if (l !== s[k]) { targets", "if (l !== s[k] && k < 3) { targets"],
  "nodes ignore the stack height": ["${index}:${known.length}:", "${index}:"],
};
const source = fs.readFileSync(new URL("../evm2wasm.mjs", import.meta.url), "utf8");
for (const [name, [from, to]] of Object.entries(MUTATIONS)) test(`negative control: ${name}`, async () => {
  assert.equal(source.split(from).length, 2, "the mutation must apply exactly once");
  const compiler = await import("data:text/javascript," + encodeURIComponent(source.replace(from, to)));
  for (let seed = 1; seed <= 1500; seed++) for (const kind of KINDS) {
    const p = programs[kind](programs.rng(seed)), want = expected(p.code, p.input, p.gas);
    // A mutant must run and give a wrong answer. One that throws would prove nothing, so errors fail the test.
    const { runs } = await execute(p.code, p.input, p.gas, { compiler });
    if (runs.some((got) => got !== want)) return;
  }
  assert.fail("no check noticed the broken compiler");
});
