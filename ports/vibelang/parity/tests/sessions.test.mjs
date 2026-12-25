import assert from "node:assert/strict";
import test from "node:test";
import { explainSession, normalizeSession, sessionCases, sessionWorkload, judgeTransaction, transactionTests } from "../lib/sessions.mjs";
import { compare, same } from "../lib/differential.mjs";
import { encode } from "../lib/protocol.mjs";

const hex = (s) => Buffer.from(s).toString("hex");
const text = (s) => Buffer.from(s, "hex").toString();

test("the corpus is a function of the seed and fits the protocol", () => {
  const a = sessionCases({ count: 5, seed: 1 }), b = sessionCases({ count: 5, seed: 1 }), c = sessionCases({ count: 5, seed: 2 });
  assert.deepEqual(a, b);
  assert.notDeepEqual(a, c);
  assert.equal(a.filter((x) => x.origin === "random").length, 5);
  encode(a);
  for (const x of a) JSON.parse(text(x.args[0]));
  assert.deepEqual(sessionWorkload({ txs: 9, seed: 1 }), sessionWorkload({ txs: 9, seed: 1 }));
});

test("member order is free; values, large integers and array order are not", () => {
  const eq = (a, b) => same("rpc.session", `ok ${hex(a)}`, `ok ${hex(b)}`);
  assert.ok(eq('{"a":1,"b":[2,{"c":3,"d":4}]}', '{"b":[2,{"d":4,"c":3}],"a":1}'));
  assert.ok(!eq('{"a":1}', '{"a":"1"}'));
  assert.ok(!eq('[1,2]', '[2,1]'));
  assert.ok(!eq("9007199254740993", "9007199254740992"));
  assert.ok(!eq('{"a":null}', "{}"));
  assert.ok(!same("u256.add", "ok 1", "ok 2"));
  assert.throws(() => normalizeSession(`ok ${hex("{")}`), /not JSON/);
});

test("a mismatch names the request that caused it", () => {
  const args = [hex("{}"), "-", hex("first"), hex("second")];
  assert.deepEqual(explainSession(args, `ok - ${hex("1")}`, `ok - ${hex("2")}`), { request: "second", baseline: "1", candidate: "2" });
  const r = compare({ requests: [{ op: "rpc.session", args, origin: "random" }], baseline: [`ok ${hex("1")}`], candidate: [`ok ${hex("2")}`], ops: ["rpc.session"], minimum: 1 });
  assert.equal(r.pass, false);
  assert.equal(r.mismatches[0].request, "first");
});

test("a transaction must be refused for what it is", () => {
  const answer = (r) => `ok ${Buffer.from(JSON.stringify({ jsonrpc: "2.0", id: 9, ...r })).toString("hex")}`;
  const [valid, invalid] = [...transactionTests({ t: { txbytes: "0x01", result: { Osaka: { hash: "0xaa", sender: "0x01" }, Prague: { exception: "TransactionException.X" }, Berlin: { hash: "0xaa" } } } }, ["Osaka", "Prague"])];
  assert.equal(judgeTransaction(valid.expect, answer({ result: "0xaa" })), null);
  assert.equal(judgeTransaction(valid.expect, answer({ result: "0xbb" })), "hash");
  assert.match(judgeTransaction(valid.expect, answer({ error: { message: "no" } })), /^rejected_valid_tx/);
  assert.equal(judgeTransaction(invalid.expect, answer({ error: { message: "Invalid signature" } })), null);
  assert.equal(judgeTransaction(invalid.expect, answer({ result: "0xaa" })), "accepted_invalid_tx");
  assert.equal(judgeTransaction(invalid.expect, answer({ error: { message: "insufficient funds" } })), "refused_for_the_wrong_reason");
});
