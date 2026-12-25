import test from "node:test";
import assert from "node:assert/strict";
import { compare } from "../lib/differential.mjs";
import { dictionary, everyCase, leastUnitCases, outsideContract, readCommand, stableAnswers, unitCases, unitCommand } from "../lib/units.mjs";

const words = { ints: [21000n], bytes: ["8fc6f667"] };
const edges = (wave) => wave.map((r) => r.args[0].slice(-1));
const make = (types, more = {}) => unitCases("a.b", types, { count: 600, seed: 5, words, edges, ...more });

test("the corpus is a function of the seed, and every word fits its type", () => {
  const types = [{ k: "int", bits: 64 }, { k: "bytes", n: 20 }, { k: "blob" }, { k: "optional", of: { k: "int", bits: 256 } }, { k: "list", of: { k: "bool" } }];
  assert.deepEqual(make(types), make(types));
  for (const { args } of make(types)) {
    assert.match(args[0], /^[0-9a-f]{16}$/);
    assert.match(args[1], /^[0-9a-f]{40}$/);
    assert.match(args[2], /^(-|([0-9a-f]{2})+)$/);
    const rest = args.slice(args[3] === "1" ? 5 : 4);
    assert.equal(rest.length - 1, parseInt(rest[0], 16));
  }
  assert.equal(make([{ k: "int", bits: 255 }]).every((r) => r.args[0].length === 64 && BigInt(`0x${r.args[0]}`) < 1n << 255n), true);
});
test("numbers and byte strings of the baseline are used", () => {
  const got = make([{ k: "int", bits: 64 }, { k: "blob" }]);
  for (const v of [20999, 21000, 21001]) assert.ok(got.some((r) => parseInt(r.args[0], 16) === v), String(v));
  assert.ok(got.some((r) => r.args[1].startsWith("8fc6f667")));
  assert.deepEqual(dictionary('const A = 0x8Fc6f667; // 77\nconst B: u256 = 21_000 * 5; const C = "deadbeef";'), { ints: [0x8fc6f667n, 21000n, 5n], bytes: ["8fc6f667", "deadbeef"] });
});
test("a small domain is asked completely", () => {
  assert.deepEqual(everyCase([{ k: "bool" }, { k: "enum", values: ["00", "03"] }]), [["0", "00"], ["0", "03"], ["1", "00"], ["1", "03"]]);
  assert.equal(everyCase([{ k: "int", bits: 8 }, { k: "optional", of: { k: "bool" } }]).length, 256 * 3);
  assert.deepEqual(everyCase([]), [[]]);
  assert.equal(everyCase([{ k: "int", bits: 64 }]), null);
  assert.equal(everyCase([{ k: "int", bits: 16 }, { k: "int", bits: 16 }]), null);
  assert.equal(everyCase([{ k: "blob" }]), null);
  assert.equal(everyCase([{ k: "enum", values: ["00"], open: true }]), null, "an enum that allows unnamed values");
  assert.equal(make([{ k: "int", bits: 8 }]).length, 256);
});
test("requests by hand come first", () => assert.deepEqual(make([{ k: "int", bits: 64 }], { extra: { why: "00000000000000ff" } })[0].args, ["00000000000000ff"]));
test("the library's own build command is reused with another root", () => {
  const log = "x\ninfo(verbose): /z/zig build-lib -fllvm -Ofast --dep evm -Mroot=src/api.zig -Ofast -Mevm=src/root.zig -lc --name lib -static --listen=-\n";
  const got = unitCommand(readCommand(log, "src/api.zig"), { main: "/w/unit_main.zig", guard: "/w/g.o", out: "/w/units" });
  assert.deepEqual(got, ["build-exe", "-fllvm", "-Osafe", "--dep", "evm", "-Mroot=/w/unit_main.zig", "-Osafe", "-Mevm=src/root.zig", "-lc", "-fsanitize-coverage-trace-pc-guard", "/w/g.o", "-femit-bin=/w/units"]);
  assert.throws(() => readCommand(log, "src/other.zig"), /shows no library build/);
  assert.throws(() => unitCommand(readCommand(log.replaceAll("-Ofast", "-Odebug"), "src/api.zig"), {}), /not optimized/);
});
test("a corpus the function mostly rejects is no evidence", () => {
  assert.deepEqual([1, 40, 20000].map(leastUnitCases), [1, 2, 100]);
  const requests = Array.from({ length: 40 }, () => ({ op: "a.b", args: [], origin: "random" }));
  const run = (n) => { const answers = requests.map((_, i) => (i < n ? "ok 1" : "err PANIC")); return compare({ requests, baseline: answers, candidate: answers, ops: ["a.b"], minimum: leastUnitCases, outside: outsideContract }); };
  assert.equal(run(2).pass, true);
  assert.throws(() => run(1), /too few comparable/);
  assert.throws(() => run(0), /too few comparable/);
});
test("an answer the baseline does not repeat is not compared", () => {
  const answers = stableAnswers(["ok 1", "ok 7f00", "err X"], ["ok 1", "ok 7f10", "err X"]);
  assert.deepEqual(answers, ["ok 1", "err VARIES", "err X"]);
  assert.deepEqual(answers.map(outsideContract), [false, true, false]);
});
