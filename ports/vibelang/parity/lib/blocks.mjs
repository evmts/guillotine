// Execute-block workloads built from the baseline's committed bench/diversified corpus. A block mixes
// contract calls with plain transfers from distinct funded senders at a nonzero base fee, so fee
// payment, nonces, the coinbase account and cross-transaction state are all inside the timed region.
import { spawnSync } from "node:child_process";
import { REPO, byText, fail } from "./util.mjs";
import { random } from "./ops.mjs";
import { blockWords } from "./fixtures.mjs";

const git = (args) => {
  const r = spawnSync("git", ["-C", REPO, ...args], { encoding: "utf8", maxBuffer: 2 ** 28 });
  if (r.status !== 0) fail("GIT", r.stderr.trim());
  return r.stdout;
};

/** Osaka workloads of the pinned commit, in path order. */
export function diversified(baseline) {
  const files = git(["ls-tree", "-r", "--name-only", baseline, "bench/diversified"]).split("\n").filter((f) => f.endsWith(".json") && !f.endsWith("manifest.json")).sort(byText);
  const all = files.map((f) => JSON.parse(git(["show", `${baseline}:${f}`]))).filter((w) => w.hardfork === "OSAKA");
  if (!all.length) fail("EMPTY", "no Osaka workload in bench/diversified");
  return all;
}

/** Give transaction `i` its own copy of a workload's accounts, renaming them in code and calldata too. */
function relocate(workload, i) {
  let text = JSON.stringify({ accounts: workload.accounts, tx: workload.tx }).toLowerCase();
  workload.accounts.forEach((a, k) => {
    const from = a.address.slice(2).toLowerCase();
    // Leading bytes stay nonzero: PUSH20 operands keep their length and calldata its zero-byte count.
    text = text.replaceAll(from, `${(0xa100 + i).toString(16)}${(0xb1 + k).toString(16)}${"5e".repeat(17)}`);
  });
  return JSON.parse(text);
}

export function mixedBlock({ corpus, txs, transfers, seed }) {
  const r = random(seed);
  const pre = {}, list = [], names = [];
  const baseFee = 1_000_000_000n, price = `0x${(2n * baseFee).toString(16)}`;
  const add = (a) => {
    if (pre[a.address]) fail("BLOCK", `address ${a.address} used twice`);
    pre[a.address] = { balance: a.balance, nonce: `0x${BigInt(a.nonce).toString(16)}`, code: a.code, storage: Object.fromEntries(a.storage) };
  };
  for (let i = 0; i < txs; i++) {
    const w = corpus[r.below(corpus.length)];
    names.push(w.name);
    const { accounts, tx } = relocate(w, i);
    accounts.forEach(add);
    list.push({ type: "0x0", sender: tx.caller, to: tx.to, nonce: `0x${BigInt(tx.nonce).toString(16)}`, gasLimit: tx.gas_limit, value: tx.value, gasPrice: price, data: tx.input });
  }
  for (let i = 0; i < transfers; i++) {
    const sender = `0x${(0xe100 + i).toString(16)}${"7a".repeat(18)}`, to = `0x${(0xf100 + r.below(transfers)).toString(16)}${"7b".repeat(18)}`;
    add({ address: sender, balance: "0xde0b6b3a7640000", nonce: 5, code: "0x", storage: [] });
    list.splice(r.below(list.length + 1), 0, { type: "0x2", sender, to, nonce: "0x5", gasLimit: "0x5208", value: `0x${(1 + r.below(1e6)).toString(16)}`, gasPrice: "0x0", maxFeePerGas: price, maxPriorityFeePerGas: "0x3b9aca00", data: "0x" });
  }
  const env = { currentNumber: "0x1945000", currentTimestamp: "0x69345000", currentGasLimit: "0x7fffffffffffffff", currentCoinbase: "0xc014ba5e00000000000000000000000000000001", currentBaseFee: `0x${baseFee.toString(16)}`, currentRandom: "0x42", currentExcessBlobGas: "0x0" };
  const words = (txs) => blockWords({ fork: "Osaka", env, chainId: "0x1", pre, txs });
  return { args: words(list), idle: words([]), names };
}
