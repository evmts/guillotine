import assert from "node:assert/strict";
import test from "node:test";
import { blockWords, judge, readSingle, runFixtures, stateTests, stateWords, uncovered } from "../lib/fixtures.mjs";
import { engineTests, judgeEngine } from "../lib/sessions.mjs";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const A = `0x${"aa".repeat(20)}`, B = `0x${"0b".repeat(20)}`, zero = "0".repeat(64);
const env = { currentNumber: "0x3", currentTimestamp: "0x3e8", currentGasLimit: "0x1000000", currentCoinbase: B, currentBaseFee: "0x07", currentRandom: "0x0" };
const doc = (post = {}, tx = {}) => ({ "t.py::case": { env, config: { chainid: "0x01" }, pre: { [A]: { balance: "0x64", nonce: "0x00", code: "0x", storage: {} } },
  transaction: { sender: A, to: B, nonce: "0x00", gasPrice: "0x0a", gasLimit: ["0x5208"], value: ["0x01"], data: ["0x"], ...tx },
  post: { Osaka: [{ indexes: { data: 0, gas: 0, value: 0 }, state: { [B]: { balance: "0x01", nonce: "0x00", code: "0x", storage: {} } }, receipt: { status: true, cumulativeGasUsed: "0x5208" }, ...post }] } } });
const hashes = (texts) => texts.map((x) => x.padStart(64, "0"));

test("post-state words drop empty accounts and zero slots and sort the rest", () => {
  const w = stateWords({ [A]: { balance: "0x0", nonce: "0x1", code: "0x60", storage: { "0x02": "0x05", "0x01": "0x07", "0x03": "0x00" } }, [B]: { balance: "0x00", nonce: "0x00", code: "0x" } });
  assert.deepEqual(w, ["1", "aa".repeat(20), zero, "1", "60", "2", "1".padStart(64, "0"), "7".padStart(64, "0"), "2".padStart(64, "0"), "5".padStart(64, "0")]);
});
test("a state test becomes one block with the recent block hashes, newest first", () => {
  const [c] = [...stateTests(doc(), ["Osaka"], hashes)];
  assert.equal(c.args[0], "12");
  assert.deepEqual(c.args.slice(9, 13), ["3", ...hashes(["2", "1", "0"])]);
  assert.equal([...stateTests(doc(), ["Prague"], hashes)].length, 0);
});
test("the judge checks status, gas and state, and demands a complete fixture", () => {
  const [c] = [...stateTests(doc(), ["Osaka"], hashes)];
  const good = `ok 1 1 5208 - 0 ${c.expect.state}`;
  assert.equal(readSingle(good).gas, "5208");
  assert.equal(judge(c.expect, good), null);
  assert.equal(judge(c.expect, good.replace("ok 1 1", "ok 1 0")), "status");
  assert.equal(judge(c.expect, good.replace("5208", "5209")), "gas");
  assert.equal(judge(c.expect, `${good} 0`), "state");
  assert.equal(judge(c.expect, "ok 1 2 0 - 0 0"), "rejected_valid_tx");
  assert.equal(judge(c.expect, "err NOPE"), "unreadable");
  assert.equal(judge({ ...c.expect, state: null }, good), "fixture_incomplete");
  const [bad] = [...stateTests(doc({ expectException: "TransactionException.NONCE_IS_MAX" }), ["Osaka"], hashes)];
  assert.equal(judge(bad.expect, good), "accepted_invalid_tx");
});
test("what the interface cannot express is named, and what cannot be encoded is a skip", () => {
  const one = (d) => [...stateTests(d, ["Osaka"], hashes)][0];
  assert.match(one(doc({ expectException: "TransactionException.INVALID_SIGNATURE_VRS" })).outside, /signature/);
  assert.match(one(doc({}, { authorizationList: [{ chainId: `0x${"f".repeat(64)}` }] })).outside, /64 bits/);
  assert.match(one(doc({}, { nonce: `0x1${"0".repeat(16)}` })).skip, /does not fit 64 bits/);
  assert.throws(() => blockWords({ fork: "London", env, pre: {}, txs: [] }), /outside the baseline C ABI/);
});
test("a candidate that satisfies the fixture must still equal the baseline", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "parity-fix-"));
  try {
    const file = path.join(dir, "for_osaka.json");
    fs.writeFileSync(file, JSON.stringify(doc()));
    const [c] = [...stateTests(doc(), ["Osaka"], hashes)];
    const base = `ok 1 1 5208 - 0 ${c.expect.state}`, answer = (r) => r.map((q) => (q.op === "evm.call" ? `ok 1 0 ${zero} 0` : base));
    const run = (candidate) => runFixtures({ suite: "state_tests", files: [file], fork: "Osaka", dir, answer, candidate });
    assert.equal(run((r) => answer(r)).passed, 1);
    assert.deepEqual(run((r) => r.map(() => base.replace("5208 - 0", "5208 ff 0"))).reasons, { differs_from_baseline: 1 });
  } finally { fs.rmSync(dir, { recursive: true }); }
  assert.deepEqual(uncovered("/x", ["/x/for_osaka/a.json", "/x/for_london/a.json", "/x/for_london/b.json"]), { london: 2 });
});
test("engine cases import each payload and end at the last block", () => {
  const h = { hash: "0x01", gasLimit: "0x10" }, payload = { params: [{ blockHash: "0x02" }], newPayloadVersion: "4", forkchoiceUpdatedVersion: "3" };
  const t = (p) => ({ "e.py::x": { network: "Osaka", config: { chainid: "0x01" }, pre: {}, genesisBlockHeader: h, lastblockhash: "0x02", engineNewPayloads: [p] } });
  const [c] = [...engineTests(t(payload), ["Osaka"])];
  const answer = (...rs) => `ok ${rs.map((r) => Buffer.from(JSON.stringify(r)).toString("hex")).join(" ")}`;
  const ok = [{ result: { hash: "0x01" } }, { result: { status: "VALID" } }, { result: { payloadStatus: { status: "VALID" } } }, { result: { hash: "0x02" } }];
  assert.equal(judgeEngine(c.expect, answer(...ok)), null);
  assert.match(judgeEngine(c.expect, answer(ok[0], { result: { status: "INVALID" } }, ok[2], ok[3])), /rejected_valid_payload/);
  assert.equal(judgeEngine(c.expect, answer(ok[0], ok[1], ok[2], ok[0])), "head_hash");
  assert.equal(judgeEngine(c.expect, answer(...ok.slice(1))), "unreadable");
  const [bad] = [...engineTests(t({ ...payload, validationError: "BlockException.X" }), ["Osaka"])];
  assert.match(judgeEngine(bad.expect, answer(ok[0], ok[1], ok[3])), /accepted_invalid_payload/);
});
test("a known deviation must match its reason and count, and a port is not asked to copy it", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "parity-dev-"));
  try {
    const file = path.join(dir, "for_osaka.json");
    fs.writeFileSync(file, JSON.stringify(doc()));
    const [c] = [...stateTests(doc(), ["Osaka"], hashes)];
    const good = `ok 1 1 5208 - 0 ${c.expect.state}`, wrong = good.replace("5208", "5209");
    const answer = (r) => r.map((q) => (q.op === "evm.call" ? `ok 1 0 ${zero} 0` : wrong));
    const run = (reason, candidate) => runFixtures({ suite: "state_tests", files: [file], fork: "Osaka", dir, answer, candidate, deviations: [{ suite: "state_tests", test: "case", reason, count: { Osaka: 1 }, why: "" }] });
    assert.equal(run("gas").deviations[0].seen, 1);
    assert.deepEqual(run("state").reasons, { gas: 1 });
    assert.equal(run("gas", (r) => r.map(() => good)).passed, 1);
    assert.deepEqual(run("gas", (r) => r.map(() => wrong)).reasons, { gas: 1 });
  } finally { fs.rmSync(dir, { recursive: true }); }
});
