// JSON-RPC sessions for a whole node: one fresh in-memory dev node per case, a fixed list of
// requests, every response compared. The baseline reads the wall clock for a new block, so `clocked`
// fixes the time of every block and a session has one right answer. Nothing here forks a live network or opens a socket.
import { canonical, fail } from "./util.mjs";
import { random } from "./ops.mjs";

export const SESSION = "rpc.session";
/** The first public development accounts of Anvil and Hardhat, which ZEVM funds at genesis. */
const DEV = ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "0x70997970c51812dc3a010c7d01b50e0d17dc79c8", "0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc"];
/** CREATE addresses of DEV[0] at nonce 0, 1 and 2. */
const MADE = ["0x5fbdb2315678afecb367f032d93f642f64180aa3", "0xe7f1725e7734ce288f8367e1bb143e90bb3f0512", "0x9fe46736679d2d9a65f0992f2272de9f3c7fa6e0"];
const wrapInit = (runtime) => `0x60${(runtime.length / 2).toString(16).padStart(2, "0")}8060095f395ff3${runtime}`;
const CODE = {
  /** slot0 += calldata[0..32]; LOG1(topic 0x2a, new value); return new value */
  counter: "5f355f5401805f555f52602a60205fa160205ff3",
  /** revert with calldata[0..32] */
  reverter: "5f355f5260205ffd",
  /** return NUMBER, TIMESTAMP, BASEFEE, COINBASE, CHAINID, PREVRANDAO */
  context: "435f52426020524860405241606052466080524460a05260c05ff3",
};
const word = (n) => BigInt(n).toString(16).padStart(64, "0");
const q = (n) => `0x${BigInt(n).toString(16)}`;

const hexText = (text) => Buffer.from(text, "utf8").toString("hex");
/** Request words: configuration, genesis (null for the development accounts), then the requests. */
export function session(config, genesis, calls) {
  let id = 0;
  const texts = calls.map((c) => {
    if (typeof c === "string") return c;
    const one = ([method, ...params]) => ({ jsonrpc: "2.0", id: ++id, method, params });
    return JSON.stringify(c.batch ? c.batch.map(one) : c.notify ? { jsonrpc: "2.0", method: c.notify[0], params: c.notify.slice(1) } : one(c));
  });
  return [hexText(JSON.stringify(config)), genesis ? hexText(JSON.stringify(genesis)) : "-", ...texts.map(hexText)];
}

const send = (tx) => ["eth_sendTransaction", { gas: "0x7a120", ...tx }];
const deploy = [send({ from: DEV[0], data: wrapInit(CODE.counter) }), send({ from: DEV[0], data: wrapInit(CODE.reverter) }), send({ from: DEV[0], data: wrapInit(CODE.context) })];
const HEAD = [["eth_blockNumber"], ["eth_getBlockByNumber", "latest", true], ["eth_getBlockReceipts", "latest"]];

/**
 * Mined blocks come twelve seconds after their parent. That setting does not reach a block mined for
 * a transaction, so each of those gets its own time, later than anything before it.
 */
const clocked = (calls) => [["anvil_setBlockTimestampInterval", 12], ...calls.flatMap((c, i) => (c[0] === "eth_sendTransaction" || c[0] === "eth_sendRawTransaction" ? [["evm_setNextBlockTimestamp", 2e9 + 1e5 * i], c] : [c]))];

/** Hand-written sessions, one per area of the API. They run on every fork in FORK_NAMES. */
const FIXED = {
  identity: [["eth_chainId"], ["net_version"], ["eth_accounts"], ["eth_blockNumber"], ["eth_syncing"], ["net_listening"], ["net_peerCount"], ["web3_sha3", "0x68656c6c6f"], ["eth_getBlockByNumber", "0x0", false]],
  transfer: [["eth_getBalance", DEV[0], "latest"], send({ from: DEV[0], to: DEV[1], value: "0xde0b6b3a7640000" }), ...HEAD, ["eth_getBalance", DEV[0], "latest"], ["eth_getBalance", DEV[1], "latest"], ["eth_getBalance", DEV[1], "0x0"], ["eth_getTransactionCount", DEV[0], "latest"]],
  contracts: [...deploy, ["eth_getCode", MADE[0], "latest"], ["eth_getCode", MADE[2], "latest"], send({ from: DEV[1], to: MADE[0], data: `0x${word(5)}` }), ...HEAD,
    ["eth_call", { to: MADE[0], data: `0x${word(37)}` }, "latest"], ["eth_getStorageAt", MADE[0], "0x0", "latest"], ["eth_getLogs", { fromBlock: "0x0", toBlock: "latest", address: MADE[0] }],
    ["eth_getProof", MADE[0], ["0x0", "0x1"], "latest"], ["eth_call", { to: MADE[2] }, "latest"], ["eth_estimateGas", { from: DEV[0], to: MADE[0], data: `0x${word(1)}` }], ["eth_createAccessList", { from: DEV[0], to: MADE[0], data: `0x${word(1)}` }, "latest"]],
  reverts: [...deploy, ["eth_call", { to: MADE[1], data: `0x${word(0xbad)}` }, "latest"], ["eth_estimateGas", { from: DEV[0], to: MADE[1], data: `0x${word(0xbad)}` }], send({ from: DEV[0], to: MADE[1], data: `0x${word(0xbad)}` }), ...HEAD],
  snapshots: [...deploy, ["evm_snapshot"], send({ from: DEV[0], to: MADE[0], data: `0x${word(9)}` }), ["eth_getStorageAt", MADE[0], "0x0", "latest"], ["evm_revert", "0x1"], ["eth_getStorageAt", MADE[0], "0x0", "latest"], ["evm_revert", "0x1"], ["evm_revert", "0x63"], ...HEAD],
  overrides: [["anvil_setBalance", MADE[0], "0x64"], ["anvil_setCode", MADE[0], `0x${CODE.counter}`], ["anvil_setStorageAt", MADE[0], `0x${word(0)}`, `0x${word(41)}`], ["anvil_setNonce", MADE[0], "0x7"], ["eth_call", { to: MADE[0], data: `0x${word(1)}` }, "latest"], ["eth_getTransactionCount", MADE[0], "latest"], ["eth_getBalance", MADE[0], "latest"],
    ["eth_call", { to: MADE[1], data: `0x${word(1)}` }, "latest", { [MADE[1]]: { code: `0x${CODE.counter}`, stateDiff: { [`0x${word(0)}`]: `0x${word(99)}` } } }]],
  blocks: [["evm_setNextBlockTimestamp", 1900000000], ["evm_mine"], ["eth_getBlockByNumber", "latest", false], ["evm_increaseTime", 3600], ["evm_mine"], ["anvil_mine", "0x5"], ["anvil_setNextBlockBaseFeePerGas", "0x77359400"], ["evm_mine"], ...HEAD, ["eth_feeHistory", "0x5", "latest", [10, 50]], ["eth_gasPrice"], ["eth_maxPriorityFeePerGas"], ["eth_blobBaseFee"], ["evm_setNextBlockTimestamp", 1]],
  pool: [["evm_setAutomine", false], send({ from: DEV[0], to: DEV[1], value: "0x1", maxFeePerGas: "0x12a05f200", maxPriorityFeePerGas: "0x3b9aca00" }), send({ from: DEV[1], to: DEV[2], value: "0x2", maxFeePerGas: "0x174876e800", maxPriorityFeePerGas: "0x77359400" }), send({ from: DEV[0], to: DEV[2], value: "0x3", nonce: "0x5" }), ["txpool_status"], ["txpool_content"], ["eth_getTransactionCount", DEV[0], "pending"], ["evm_mine"], ...HEAD, ["txpool_status"]],
  filters: [...deploy, ["eth_newFilter", { address: MADE[0] }], ["eth_newBlockFilter"], send({ from: DEV[0], to: MADE[0], data: `0x${word(2)}` }), ["eth_getFilterChanges", "0x1"], ["eth_getFilterChanges", "0x2"], ["eth_getFilterChanges", "0x1"], ["eth_getFilterLogs", "0x1"], ["eth_uninstallFilter", "0x1"], ["eth_uninstallFilter", "0x1"], ["eth_getFilterChanges", "0x1"]],
  malformed: ["{", "[]", "{}", "null", '{"jsonrpc":"2.0","id":1}', '{"jsonrpc":"1.0","id":1,"method":"eth_chainId"}', '{"jsonrpc":"2.0","id":"a","method":"eth_chainId","params":[]}', '{"jsonrpc":"2.0","id":null,"method":"eth_noSuchMethod","params":[]}',
    ["eth_getBalance"], ["eth_getBalance", "0x12", "latest"], ["eth_getBalance", DEV[0], "nowhere"], ["eth_getBalance", DEV[0], "0xffff"], ["eth_getBlockByNumber", "0xffff", true], ["eth_getTransactionReceipt", `0x${word(1)}`], ["eth_sendRawTransaction", "0x00"], send({ from: MADE[0], to: DEV[0] }), send({ from: DEV[0], to: DEV[1], value: `0x${"f".repeat(60)}` }), ["eth_sendTransaction", { from: DEV[0], to: DEV[1], gas: "0x1" }]],
  framing: [{ batch: [["eth_chainId"], ["eth_noSuchMethod"], ["eth_blockNumber"]] }, { notify: ["evm_mine"] }, ["eth_blockNumber"]],
};
const FORK_NAMES = ["shanghai", "cancun", "prague", "osaka"];

/** A random but valid walk over a dev node. */
function walk(r) {
  const who = () => DEV[r.below(DEV.length)], block = () => (r.below(3) ? "latest" : q(r.below(6)));
  const steps = [
    () => send({ from: who(), to: who(), value: q(r.below(1e9)) }),
    () => send({ from: who(), to: MADE[0], data: `0x${word(r.word() >> BigInt(r.below(256)))}` }),
    () => send({ from: who(), to: MADE[1], data: `0x${word(r.below(1000))}` }),
    () => ["eth_call", { from: who(), to: MADE[0], data: `0x${word(r.below(1000))}` }, block()],
    () => ["eth_call", { to: MADE[2] }, block()],
    () => ["eth_estimateGas", { from: who(), to: MADE[0], data: `0x${word(r.below(1000))}` }],
    () => ["eth_getBalance", who(), block()],
    () => ["eth_getStorageAt", MADE[0], "0x0", block()],
    () => ["eth_getProof", r.below(2) ? MADE[0] : who(), ["0x0"], "latest"],
    () => ["evm_increaseTime", r.below(10000)],
    () => ["anvil_mine", q(1 + r.below(3))],
    () => ["evm_snapshot"],
    () => ["evm_revert", q(1 + r.below(3))],
    () => ["anvil_setBalance", who(), q(r.word() >> 100n)],
    () => ["anvil_setStorageAt", MADE[0], `0x${word(0)}`, `0x${word(r.word())}`],
    () => ["eth_getLogs", { fromBlock: q(r.below(4)), toBlock: "latest" }],
    () => ["eth_feeHistory", q(1 + r.below(4)), "latest", [50]],
    () => ["eth_getBlockByNumber", block(), r.below(2) === 1],
  ];
  return [...deploy, ...Array.from({ length: 12 + r.below(20) }, () => steps[r.below(steps.length)]()), ...HEAD];
}

export function sessionCases({ count, seed }) {
  const out = [];
  for (const hardfork of FORK_NAMES) for (const calls of Object.values(FIXED)) out.push({ op: SESSION, args: session({ chain_id: 31337, hardfork }, null, clocked(calls)), origin: "edge" });
  const r = random(BigInt(seed) ^ 0x5e5510n);
  for (let i = 0; i < count; i++) out.push({ op: SESSION, args: session({ chain_id: 1 + r.below(1e6), hardfork: FORK_NAMES[r.below(FORK_NAMES.length)] }, null, clocked(walk(r))), origin: "random" });
  return out;
}

/** A block of `txs` counter calls and transfers from a pool of senders, mined at once and read back. */
export function sessionWorkload({ txs, seed }) {
  const r = random(seed), calls = [...deploy, ["evm_setAutomine", false]];
  for (let i = 0; i < txs; i++) calls.push(r.below(3) ? send({ from: DEV[r.below(3)], to: MADE[0], data: `0x${word(r.below(1e6))}` }) : send({ from: DEV[r.below(3)], to: DEV[r.below(3)], value: q(r.below(1e9)) }));
  const args = session({ chain_id: 31337, hardfork: "osaka" }, null, clocked([...calls, ["evm_mine"], ...HEAD]));
  return { args, idle: args.slice(0, 2) };
}

/** JSON object members have no order, so two responses are equal when their values are. */
export function normalizeSession(response) {
  if (!response.startsWith("ok ")) return response;
  return `ok ${response.slice(3).split(" ").map((w) => {
    if (w === "-") return "-";
    const text = Buffer.from(w, "hex").toString("utf8");
    let value;
    try { value = JSON.parse(text, (_, v, context) => (typeof v === "number" ? { number: context.source } : v)); }
    catch { return fail("PROTOCOL", `a session response is not JSON: ${text.slice(0, 120)}`); }
    return hexText(canonical(value));
  }).join(" ")}`;
}

/** The first request two answers disagree on, as text. */
export function explainSession(args, a, b) {
  const x = a.split(" ").slice(1), y = b.split(" ").slice(1), text = (w) => (!w ? "nothing" : w === "-" ? "-" : Buffer.from(w, "hex").toString("utf8").slice(0, 600));
  const i = x.findIndex((w, k) => w !== y[k]);
  return i < 0 ? null : { request: text(args[i + 2]), baseline: text(x[i]), candidate: text(y[i]) };
}

const ENGINE_FORKS = { Shanghai: "shanghai", Cancun: "cancun", Prague: "prague", Osaka: "osaka" };
const HEADER = ["parentHash", "coinbase", "difficulty", "gasLimit", "timestamp", "extraData", "mixHash", "nonce", "baseFeePerGas", "withdrawalsRoot", "blobGasUsed", "excessBlobGas", "parentBeaconBlockRoot", "requestsHash"];

/** Official `blockchain_tests_engine` cases as sessions: import every payload, then read the head. */
export function* engineTests(doc, forks) {
  for (const [id, t] of Object.entries(doc)) {
    if (!forks.includes(t.network)) continue;
    const h = t.genesisBlockHeader;
    const alloc = Object.fromEntries(Object.entries(t.pre).map(([a, s]) => [a, { balance: q(s.balance), nonce: q(s.nonce), code: s.code, storage: s.storage }]));
    const genesis = { ...Object.fromEntries(HEADER.filter((k) => h[k] !== undefined).map((k) => [k, h[k]])), alloc };
    const calls = [["eth_getBlockByNumber", "0x0", false]], expect = [{ hash: h.hash }];
    for (const p of t.engineNewPayloads) {
      calls.push([`engine_newPayloadV${p.newPayloadVersion}`, ...p.params]);
      expect.push(p.errorCode ? { error: Number(p.errorCode) } : { status: p.validationError ? "INVALID" : "VALID" });
      if (p.errorCode || p.validationError) continue;
      const head = p.params[0].blockHash;
      calls.push([`engine_forkchoiceUpdatedV${p.forkchoiceUpdatedVersion}`, { headBlockHash: head, safeBlockHash: head, finalizedBlockHash: head }, null]);
      expect.push({ status: "VALID" });
    }
    calls.push(["eth_getBlockByNumber", "latest", false]);
    expect.push({ hash: t.lastblockhash });
    yield { id, fork: t.network, op: SESSION, args: session({ chain_id: Number(t.config.chainid), hardfork: ENGINE_FORKS[t.network], allow_engine_methods: true }, genesis, calls), expect };
  }
}

/** Null when the responses satisfy the fixture, else what differs. */
export function judgeEngine(expect, response) {
  const words = response.split(" ");
  if (words[0] !== "ok" || words.length !== expect.length + 1) return "unreadable";
  for (let i = 0; i < expect.length; i++) {
    const r = JSON.parse(Buffer.from(words[i + 1], "hex").toString("utf8")), want = expect[i];
    if (want.error !== undefined) { if (r.error?.code !== want.error) return "error_code"; continue; }
    if (r.error) return `rpc_error ${r.error.code}`;
    if (want.hash !== undefined) { if (r.result?.hash !== want.hash) return i ? "head_hash" : "genesis_hash"; continue; }
    const status = r.result?.payloadStatus?.status ?? r.result?.status;
    if (status !== want.status) return want.status === "VALID" ? `rejected_valid_payload ${status}` : `accepted_invalid_payload ${status}`;
  }
  return null;
}

/** Official `transaction_tests`: hand each encoding to a node, with the sender funded if there is one. */
export function* transactionTests(doc, forks) {
  for (const [id, t] of Object.entries(doc)) for (const [fork, want] of Object.entries(t.result)) {
    if (!forks.includes(fork)) continue;
    // Seven wei per gas, as in EEST blocks: the development chain's fee would refuse the valid one.
    const setup = [["anvil_setNextBlockBaseFeePerGas", "0x7"], ["evm_mine"], ...(want.sender ? [["anvil_setBalance", want.sender, `0x${"f".repeat(30)}`]] : [])];
    yield { id: `${id}/${fork}`, fork, op: SESSION, args: session({ chain_id: 1, hardfork: ENGINE_FORKS[fork] }, null, clocked([...setup, ["eth_sendRawTransaction", t.txbytes]])), expect: { hash: want.exception ? null : want.hash } };
  }
}

/** A malformed transaction must be refused for what it is, not because its sender has no money. */
export function judgeTransaction(expect, response) {
  const last = JSON.parse(Buffer.from(response.split(" ").at(-1), "hex").toString("utf8"));
  if (expect.hash) return last.result === expect.hash ? null : last.error ? `rejected_valid_tx ${last.error.message}` : "hash";
  if (!last.error) return "accepted_invalid_tx";
  return /insufficient|balance|funds|nonce too/i.test(last.error.message) ? "refused_for_the_wrong_reason" : null;
}
