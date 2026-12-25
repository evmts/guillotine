// Turns official EEST state tests into `block.run` requests with the answer the fixture demands.
import fs from "node:fs";
import path from "node:path";
import { byText, fail, sha256 } from "./util.mjs";
import { same } from "./differential.mjs";
import { SESSION, engineTests, judgeEngine, judgeTransaction, transactionTests } from "./sessions.mjs";

export const FORKS = { Shanghai: "f", Cancun: "10", Prague: "11", Osaka: "12" };
const hex = (v) => { const s = String(v ?? "0x0").toLowerCase(); if (!/^0x[0-9a-f]*$/.test(s)) fail("FIXTURE", `bad hex "${s.slice(0, 40)}"`); return s.slice(2); };
const num = (v) => { const s = hex(v).replace(/^0+/, "") || "0"; if (s.length > 16) fail("FIXTURE", `"${v}" does not fit 64 bits`); return s; };
const pad = (v, bytes) => { const s = hex(v).replace(/^0+/, "").padStart(bytes * 2, "0"); if (s.length !== bytes * 2) fail("FIXTURE", `"${v}" does not fit ${bytes} bytes`); return s; };
const data = (v) => hex(v ?? "0x") || "-";

function blobBaseFee(config, fork, excess) {
  const fraction = BigInt(config?.blobSchedule?.[fork]?.baseFeeUpdateFraction ?? 3338477);
  let i = 1n, acc = fraction, sum = 0n;
  while (acc > 0n) { sum += acc; acc = (acc * excess) / (fraction * i); i++; }
  return sum / fraction;
}

/** Sorted post-state words; empty accounts and zero slots do not exist. */
export function stateWords(alloc) {
  const acc = Object.entries(alloc).map(([a, s]) => [pad(a, 20), pad(s.balance, 32), num(s.nonce), data(s.code),
    Object.entries(s.storage ?? {}).map(([k, v]) => [pad(k, 32), pad(v, 32)]).filter(([, v]) => !/^0+$/.test(v)).sort((x, y) => byText(x[0], y[0]))])
    .filter(([, b, n, c]) => !/^0+$/.test(b) || n !== "0" || c !== "-").sort((x, y) => byText(x[0], y[0]));
  return [acc.length.toString(16), ...acc.flatMap(([a, b, n, c, s]) => [a, b, n, c, s.length.toString(16), ...s.flat()])];
}

/** Encode a block: `env`, `pre` and `txs` use EEST field names. */
export function blockWords({ fork, env, chainId, pre, txs, config, hashes = [] }) {
  if (!FORKS[fork]) fail("FIXTURE", `fork ${fork} is outside the baseline C ABI`);
  const blobFee = blobBaseFee(config, fork, BigInt(env.currentExcessBlobGas ?? "0x0"));
  const w = [FORKS[fork], num(env.currentNumber), num(env.currentTimestamp), num(env.currentGasLimit), pad(env.currentCoinbase, 20), num(env.currentBaseFee), num(chainId ?? "0x1"),
    pad(env.currentRandom ?? env.currentDifficulty, 32), pad(`0x${blobFee.toString(16)}`, 32), hashes.length.toString(16), ...hashes];
  const accounts = Object.entries(pre);
  w.push(accounts.length.toString(16));
  for (const [a, s] of accounts) {
    const slots = Object.entries(s.storage ?? {});
    w.push(pad(a, 20), pad(s.balance, 32), num(s.nonce), data(s.code), slots.length.toString(16), ...slots.flatMap(([k, v]) => [pad(k, 32), pad(v, 32)]));
  }
  w.push(txs.length.toString(16));
  for (const t of txs) {
    const type = t.type !== undefined ? num(t.type) : t.authorizationList ? "4" : t.blobVersionedHashes || t.maxFeePerBlobGas ? "3" : t.maxFeePerGas ? "2" : t.accessList ? "1" : "0";
    const al = t.accessList ?? [], blobs = t.blobVersionedHashes ?? [], auth = t.authorizationList ?? [];
    w.push(type, pad(t.sender, 20), t.to ? pad(t.to, 20) : "-", num(t.nonce), num(t.gasLimit), pad(t.value, 32), pad(t.gasPrice ?? "0x0", 32), t.maxFeePerGas ? pad(t.maxFeePerGas, 32) : "-", pad(t.maxPriorityFeePerGas ?? "0x0", 32), data(t.data));
    w.push(al.length.toString(16), ...al.flatMap((e) => [pad(e.address, 20), e.storageKeys.length.toString(16), ...e.storageKeys.map((k) => pad(k, 32))]));
    w.push(blobs.length.toString(16), ...blobs.map((h) => pad(h, 32)), pad(t.maxFeePerBlobGas ?? "0x0", 32));
    w.push(auth.length.toString(16), ...auth.flatMap((x) => [num(x.chainId), pad(x.address, 20), num(x.nonce), num(x.yParity ?? x.v), pad(x.r, 32), pad(x.s, 32)]));
  }
  return w;
}

/**
 * What `block.run` cannot express, by EEST exception. The baseline's C ABI takes decoded transactions
 * with a recovered sender, so a bad signature or a foreign chain id never reaches it. Such cases are counted apart in every receipt; decoding suites own them.
 */
const OUTSIDE = {
  "TransactionException.INVALID_SIGNATURE_VRS": "invalid signature; the interface takes a recovered sender",
  "TransactionException.INVALID_CHAINID": "wrong chain id in the transaction; the interface carries only the block's",
};

/** State tests define BLOCKHASH(n) as keccak256 of n in decimal. Newest block first, as the ABI wants them. */
function windowOf(env, keccak) {
  const n = Number(BigInt(env.currentNumber));
  return keccak(Array.from({ length: Math.min(n, 256) }, (_, i) => String(n - 1 - i)));
}

/** One case per (test, fork, index). */
export function* stateTests(doc, forks, keccak) {
  for (const [name, t] of Object.entries(doc)) {
    for (const [fork, posts] of Object.entries(t.post)) {
      if (!forks.includes(fork)) continue;
      for (const p of posts) {
        const x = t.transaction, i = p.indexes;
        const id = `${name}/${fork}/${i.data}.${i.gas}.${i.value}`;
        const tx = { ...x, data: x.data[i.data], gasLimit: x.gasLimit[i.gas], value: x.value[i.value], accessList: x.accessLists?.[i.data] ?? x.accessList };
        const wide = x.authorizationList?.some((a) => BigInt(a.chainId) >> 64n) && "an authorization chain id wider than the ABI's 64 bits";
        const why = wide || Object.entries(OUTSIDE).find(([k]) => p.expectException?.split("|").includes(k))?.[1];
        if (why) { yield { id, fork, outside: why }; continue; }
        let args;
        try { args = blockWords({ fork, env: t.env, chainId: t.config?.chainid ?? x.chainId, pre: t.pre, txs: [tx], config: t.config, hashes: windowOf(t.env, keccak) }); }
        catch (e) { yield { id, fork, skip: e.message }; continue; }
        yield { id, fork, op: "block.run", args, expect: { exception: p.expectException ?? null, status: p.receipt?.status, gas: p.receipt ? num(p.receipt.cumulativeGasUsed) : null, state: p.state ? stateWords(p.state).join(" ") : null } };
      }
    }
  }
}

export function listJson(dir) {
  const out = [];
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) out.push(...listJson(p));
    else if (e.name.endsWith(".json")) out.push(p);
  }
  return out.sort(byText);
}

/** Split a one-transaction `block.run` answer into the parts a fixture constrains. */
export function readSingle(response) {
  const w = response.split(" ");
  if (w[0] !== "ok" || w[1] !== "1") return null;
  let i = 5;
  const logs = parseInt(w[i++], 16);
  for (let k = 0; k < logs; k++) i += 2 + parseInt(w[i + 1], 16) + 1;
  return { status: w[2], gas: w[3], state: w.slice(i).join(" ") };
}

/** Null when `response` satisfies the fixture, else what differs. */
export function judge(expect, response) {
  const got = readSingle(response);
  if (!got) return "unreadable";
  if (expect.exception) return got.status !== "2" ? "accepted_invalid_tx" : expect.state !== null && got.state !== expect.state ? "state" : null;
  if (got.status === "2") return "rejected_valid_tx";
  if (expect.status === undefined || expect.gas === null || expect.state === null) return "fixture_incomplete";
  if ((got.status === "1") !== expect.status) return "status";
  if (got.gas !== expect.gas) return "gas";
  return got.state !== expect.state ? "state" : null;
}

export const SUITES = {
  state_tests: { op: "block.run", cases: stateTests, judge },
  transaction_tests: { op: SESSION, cases: transactionTests, judge: judgeTransaction },
  blockchain_tests_engine: { op: SESSION, cases: engineTests, judge: judgeEngine },
};

const networkOf = (dir, file) => /(?:^|\/)for_([a-z0-9]+)/.exec(path.relative(dir, file))?.[1];

/** Files per network that no supported fork covers: they are named in every receipt, not dropped. */
export function uncovered(dir, files) {
  const known = Object.keys(FORKS).map((f) => f.toLowerCase()), out = {};
  for (const f of files) { const n = networkOf(dir, f); if (n && !known.includes(n)) out[n] = (out[n] ?? 0) + 1; }
  return out;
}

/**
 * Run one fork of an official suite. The baseline always answers. A candidate must satisfy the
 * fixture and also equal the baseline, which constrains more than the fixture does. Where the
 * baseline itself fails the fixture, the fixture alone decides: a port must not copy that.
 *
 * `deviations` lists the baseline's known failures with their exact number per fork. One more, one
 * fewer or another reason is a failure of the run.
 */
export function runFixtures({ suite, files, fork, limit = Infinity, dir, answer, candidate, deviations = [] }) {
  const { cases, judge: verdict } = SUITES[suite];
  const relevant = deviations.filter((d) => d.suite === suite && d.count[fork]);
  const t = { cases: 0, passed: 0, deviations: relevant.map((d) => ({ test: d.test, reason: d.reason, why: d.why, count: d.count[fork], seen: 0 })), skipped: 0, reasons: {}, skips: {}, outside: {}, failures: [] };
  const ids = [], answers = [];
  let pending = [], bytes = 0;
  // The hash is the baseline's KECCAK256 opcode: no hash function is written here.
  const known = new Map(), HASH = "365f5f37365f205f5260205ff3";
  const keccak = (texts) => {
    const fresh = texts.filter((x) => !known.has(x));
    if (fresh.length) answer(fresh.map((x) => ({ op: "evm.call", args: ["f", "f4240", "0".repeat(64), Buffer.from(x).toString("hex"), HASH] }))).forEach((r, i) => known.set(fresh[i], r.split(" ")[3]));
    return texts.map((x) => known.get(x));
  };
  const flush = () => {
    if (!pending.length) return;
    const base = answer(pending), got = candidate ? candidate(pending) : base;
    pending.forEach((c, i) => {
      const bad = verdict(c.expect, got[i]) ?? (same(c.op, base[i], got[i]) || verdict(c.expect, base[i]) ? null : "differs_from_baseline");
      t.cases++;
      ids.push(c.id);
      answers.push(sha256(got[i]));
      if (!bad) { t.passed++; return; }
      const k = candidate ? -1 : relevant.findIndex((d) => d.reason === bad && c.id.includes(d.test));
      if (k >= 0) { t.deviations[k].seen++; return; }
      t.reasons[bad] = (t.reasons[bad] ?? 0) + 1;
      if (t.failures.length < 200) t.failures.push({ id: c.id, reason: bad });
    });
    pending = []; bytes = 0;
  };
  for (const file of files) {
    // Directories are named after the fork, so other forks' files need not be parsed.
    const named = networkOf(dir, file);
    if (named && named !== fork.toLowerCase()) continue;
    for (const c of cases(JSON.parse(fs.readFileSync(file, "utf8")), [fork], keccak)) {
      if (t.cases + pending.length + t.skipped >= limit) break;
      if (c.outside) { t.outside[c.outside] = (t.outside[c.outside] ?? 0) + 1; continue; }
      if (c.skip) { t.skipped++; t.skips[c.skip] = (t.skips[c.skip] ?? 0) + 1; continue; }
      pending.push(c);
      bytes += c.args.reduce((n, a) => n + a.length, 0);
      if (pending.length >= 500 || bytes > 2 ** 26) flush();
    }
  }
  flush();
  return { ...t, casesSha256: sha256(ids.join("\n")), answersSha256: sha256(answers.join("\n")) };
}
