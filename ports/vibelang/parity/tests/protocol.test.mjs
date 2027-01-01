import test from "node:test";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import { ask, encode } from "../lib/protocol.mjs";
import { compare, checkReference, limbs, nativeDriver } from "../lib/differential.mjs";
import { u256Cases, word } from "../lib/ops.mjs";

const fake = (mode) => [process.execPath, fileURLToPath(new URL("./fake_adapter.mjs", import.meta.url)), mode];
const requests = u256Cases(["u256.add"], { edges: false, count: 12, seed: 3 });

test("a faithful adapter is accepted, in batches too", () => {
  const all = ask(fake("ok"), requests);
  assert.deepEqual(ask(fake("ok"), requests, { batch: 5 }), all);
  assert.equal(checkReference(requests, all), 12);
});
for (const [mode, want] of Object.entries({
  "bad-header": /bad header/, undeclared: /does not declare/, drop: /11 responses to 12/, extra: /13 responses/, swap: /answers "1"/, "no-end": /responses|trailer/,
  "no-newline": /newline/, stderr: /wrote to stderr/, exit: /exit 4/, upper: /malformed response/,
})) test(`fault "${mode}" is rejected`, () => assert.throws(() => ask(fake(mode), requests), want));
test("a hanging adapter is stopped", () => assert.throws(() => ask(fake("hang"), requests, { timeout: 500 }), /no answer within 500 ms/));

test("one wrong nibble in the last answer fails the comparison", () => {
  const good = ask(fake("ok"), requests), bad = ask(fake("wrong-last"), requests);
  const r = compare({ requests, baseline: good, candidate: bad, ops: ["u256.add"], minimum: 12 });
  assert.equal(r.pass, false);
  assert.equal(r.failed, 1);
  assert.equal(compare({ requests, baseline: good, candidate: good, ops: ["u256.add"], minimum: 12 }).pass, true);
});
test("thin coverage of a declared operation is a failure, not a pass", () => {
  const good = ask(fake("ok"), requests);
  assert.throws(() => compare({ requests, baseline: good, candidate: good, ops: ["u256.add"], minimum: 13 }), /too few comparable cases for u256.add/);
  assert.throws(() => compare({ requests, baseline: good, candidate: good, ops: ["u256.add", "u256.sub"], minimum: 1 }), /u256.sub/);
  assert.throws(() => compare({ requests, baseline: good, candidate: good.slice(1), ops: ["u256.add"], minimum: 1 }), /different number/);
});
test("an oracle that disagrees with the reference stops the run", () => {
  assert.throws(() => checkReference(requests, ask(fake("wrong-last"), requests)), /ORACLE_DISAGREEMENT/);
});
test("malformed request words never reach an adapter", () => {
  assert.throws(() => encode([{ op: "u256.add", args: ["0X1"] }]), /malformed word/);
  assert.throws(() => encode([{ op: "u256.add", args: ["1 2"] }]), /malformed word/);
});
test("the native driver carries limbs, opaque zero and case count", () => {
  assert.deepEqual(limbs(word(0x1_0002n)).slice(0, 3), [2, 1, 0]);
  const src = nativeDriver({ name: "n", module: "./m.vibe", ops: ["u256.not"], requests: [{ op: "u256.not", args: [word(5n)] }] });
  assert.match(src, /import \{ not \} from "\.\/m\.vibe"/);
  assert.match(src, /try not\(0, 5 \+ o, 0 \+ o/);
  assert.match(src, /performance\.now\(\) < 0 \? 1 : 0/);
  assert.match(src, /end 1/);
});
