#!/usr/bin/env node
// Writes a deterministic synthetic bundle in the format of bench/blocks/fetch.mjs, for machines
// without an archive RPC. Receipts are left at zero: seal them with `txcapsule record --seal`, then
// have the unmodified evm2 runner and `txcapsule verify --engine revm` confirm them.
//
//   node gen-bundle.mjs --out raw.json [--blocks 100] [--txs 250] [--seed 1] [--mix mainnet|hot|compute]
//
// All contracts are written here, in the small assembler below.
import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";

const opts = { out: null, blocks: "100", txs: "250", seed: "1", mix: "mainnet" };
for (let i = 2; i < process.argv.length; i += 2) {
  const name = process.argv[i].replace(/^--/, "");
  if (!(name in opts) || process.argv[i + 1] === undefined) throw new Error(`bad argument ${process.argv[i]}`);
  opts[name] = process.argv[i + 1];
}
if (!opts.out) throw new Error("--out is required");
const BLOCKS = Number(opts.blocks);
const TXS = Number(opts.txs);

let state = Number(opts.seed) >>> 0;
const random = () => {
  state = (state + 0x9e3779b9) >>> 0;
  let x = state;
  x = Math.imul(x ^ (x >>> 16), 0x21f0aaad);
  x = Math.imul(x ^ (x >>> 15), 0x735a2d97);
  return ((x ^ (x >>> 15)) >>> 0) / 2 ** 32;
};
const below = (n) => Math.floor(random() * n);
// Popularity falls off as in mainnet: a few contracts take most calls.
const popular = (n) => Math.floor(n * random() ** 3);
const sha = (text) => createHash("sha256").update(text).digest("hex");
const address = (text) => "0x" + sha(text).slice(0, 40);
const word = (n) => BigInt(n).toString(16).padStart(64, "0");
const hex = (n) => "0x" + BigInt(n).toString(16);

const OPS = {
  STOP: 0, ADD: 1, MUL: 2, SUB: 3, DIV: 4, MOD: 6, ADDMOD: 8, MULMOD: 9, LT: 0x10, GT: 0x11, EQ: 0x14,
  ISZERO: 0x15, AND: 0x16, OR: 0x17, XOR: 0x18, SHL: 0x1b, SHR: 0x1c, KECCAK256: 0x20, ADDRESS: 0x30,
  BALANCE: 0x31, ORIGIN: 0x32, CALLER: 0x33, CALLVALUE: 0x34, CALLDATALOAD: 0x35, CALLDATASIZE: 0x36,
  CALLDATACOPY: 0x37, CODECOPY: 0x39, RETURNDATASIZE: 0x3d, BLOCKHASH: 0x40, COINBASE: 0x41,
  TIMESTAMP: 0x42, NUMBER: 0x43, BASEFEE: 0x48, POP: 0x50, MLOAD: 0x51, MSTORE: 0x52, SLOAD: 0x54,
  SSTORE: 0x55, JUMP: 0x56, JUMPI: 0x57, GAS: 0x5a, TLOAD: 0x5c, TSTORE: 0x5d, MCOPY: 0x5e, LOG1: 0xa1,
  LOG3: 0xa3, CREATE: 0xf0, CALL: 0xf1, RETURN: 0xf3, STATICCALL: 0xfa, REVERT: 0xfd, SELFDESTRUCT: 0xff,
};
for (let i = 1; i <= 16; i++) Object.assign(OPS, { [`DUP${i}`]: 0x7f + i, [`SWAP${i}`]: 0x8f + i });

// Numbers become the shortest PUSH, `name:` a JUMPDEST and `@name` a PUSH2 of its offset.
function assemble(source) {
  const bytes = [];
  const labels = {};
  const uses = [];
  for (const token of source.trim().split(/\s+/)) {
    if (token.endsWith(":")) {
      labels[token.slice(0, -1)] = bytes.length;
      bytes.push(0x5b);
    } else if (token.startsWith("@")) {
      uses.push([bytes.length + 1, token.slice(1)]);
      bytes.push(0x61, 0, 0);
    } else if (/^\d/.test(token)) {
      const digits = BigInt(token).toString(16);
      const data = Buffer.from(digits.padStart(digits.length + (digits.length % 2), "0"), "hex");
      bytes.push(0x5f + data.length, ...data);
    } else {
      if (!(token in OPS)) throw new Error(`unknown token ${token}`);
      bytes.push(OPS[token]);
    }
  }
  for (const [at, name] of uses) {
    if (!(name in labels)) throw new Error(`unknown label ${name}`);
    bytes[at] = labels[name] >> 8;
    bytes[at + 1] = labels[name] & 255;
  }
  return Buffer.from(bytes).toString("hex");
}

const GRANT = 10n ** 24n;
const EVENT = "0x" + sha("moved");
// keccak(address . 0), the slot of a balance. Consumes the address.
const SLOT = "0 MSTORE 0 32 MSTORE 64 0 KECCAK256";

// transfer(to, amount). A stored balance is XORed with GRANT, so untouched accounts own GRANT.
const token = assemble(`
  32 CALLDATALOAD CALLER ${SLOT} DUP1 SLOAD ${GRANT} XOR
  DUP3 DUP2 LT @poor JUMPI
  DUP3 SWAP1 SUB ${GRANT} XOR SWAP1 SSTORE
  0 CALLDATALOAD ${SLOT} DUP1 SLOAD ${GRANT} XOR
  DUP3 ADD ${GRANT} XOR SWAP1 SSTORE
  0 MSTORE 0 CALLDATALOAD CALLER ${EVENT} 32 0 LOG3
  1 0 MSTORE 32 0 RETURN
  poor: 0 0 REVERT`);

// swap(amountIn) on slots 0 and 1, paying out through the token at \`asset\`.
const pool = (asset) => assemble(`
  0 TLOAD @locked JUMPI 1 0 TSTORE
  0 CALLDATALOAD 997 MUL
  0 SLOAD 1 SLOAD
  DUP3 DUP2 MUL
  DUP3 1000 MUL DUP5 ADD SWAP1 DIV
  DUP1 SWAP2 SUB 1 SSTORE
  SWAP1 0 CALLDATALOAD ADD 0 SSTORE
  CALLER 0 MSTORE DUP1 32 MSTORE
  32 128 64 0 0 ${asset} GAS CALL ISZERO @locked JUMPI
  0 MSTORE ${EVENT} 32 0 LOG1
  2 SLOAD TIMESTAMP ADD 2 SSTORE
  0 0 TSTORE STOP
  locked: 0 0 REVERT`);

// Fixed-point loop: n rounds of mulmod, shifts, memory and a hash, result kept per caller.
const math = assemble(`
  0 CALLDATALOAD CALLER
  loop:
  ${2n ** 255n - 19n} DUP2 DUP4 MULMOD
  DUP1 7 SHR XOR DUP3 ADD
  DUP1 DUP4 31 AND 5 SHL MSTORE
  SWAP1 POP
  SWAP1 1 SWAP1 SUB SWAP1
  DUP2 @loop JUMPI
  1024 0 KECCAK256 XOR CALLER SSTORE STOP`);

const counter = assemble(`0 SLOAD 1 ADD 0 SSTORE CALLDATASIZE 0 0 CALLDATACOPY CALLDATASIZE 0 KECCAK256 1 SSTORE STOP`);
const fails = assemble(`1 0 SSTORE 7 0 MSTORE 32 0 REVERT`);
const greedy = assemble(`spin: @spin JUMP`);
// Reads block context, coinbase balance and precompiles 2 and 4, and moves memory.
const context = assemble(`
  1 NUMBER SUB BLOCKHASH 0 MSTORE COINBASE BALANCE 32 MSTORE BASEFEE 64 MSTORE
  32 128 96 0 2 GAS STATICCALL POP
  32 160 32 128 4 GAS STATICCALL POP
  96 128 192 MCOPY
  288 0 KECCAK256 CALLER SSTORE STOP`);
const child = assemble(`1 0 SSTORE CALLER SELFDESTRUCT`);
// Deploys a contract that keeps storage, and one that is destroyed in the same transaction.
const keeper = assemble(`0 SLOAD 1 ADD 0 SSTORE STOP`);
// Code whose text needs its own length, to find the data appended to it.
const settle = (build) => {
  let code = build(0);
  for (let next; (next = build(code.length / 2)) !== code; ) code = next;
  return code;
};
const init = (code) => {
  const n = code.length / 2;
  return settle((at) => assemble(`42 0 SSTORE ${n} ${at} 0 CODECOPY ${n} 0 RETURN`)) + code;
};
const factory = (() => {
  const [a, b] = [init(keeper), init(child)];
  const [na, nb] = [a.length / 2, b.length / 2];
  const code = settle((at) => assemble(`
    ${na} ${at} 0 CODECOPY ${na} 0 0 CREATE 0 SSTORE
    ${nb} ${at + na} 0 CODECOPY ${nb} 0 0 CREATE
    0 0 0 0 0 DUP6 GAS CALL POP POP STOP`));
  return code + a + b;
})();
const history = assemble(`0 CALLDATALOAD 8191 TIMESTAMP MOD SSTORE STOP`);
const queue = assemble(`0 SLOAD POP 0 0 RETURN`);

const START = 26_000_000;
const codes = ["0x"];
const accounts = new Map();
const account = (at, balance, nonce, code, storage = []) => {
  // Unreachable tail: deployed contracts are kilobytes long, and loading them is part of the job.
  const tail = code.length > 200 ? "00" + sha(at).repeat(40 + below(200)) : "";
  if (code) codes.push("0x" + code + tail);
  accounts.set(at, {
    address: at, balance: hex(balance), nonce, code_id: code ? codes.length - 1 : 0,
    first_block: 0, first_tx: 0, exact_pre_start: true, storage,
  });
  return at;
};

account("0x000f3df6d732807ef1319fb7b8bb8522d0beac02", 0, 1, history);
account("0x0000f90827f1c53a10cb7a02335b175320002935", 0, 1, history);
account("0x00000961ef480eb55e80d19ad83579a64c007002", 0, 1, queue);
account("0x0000bbddc7ce488642fb579f8b00f3a590007251", 0, 1, queue);
const make = (name, n, code) => Array.from({ length: n }, (_, i) => account(address(`${name}${i}`), 0, 1, code));
const tokens = make("token", 200, token);
const pools = Array.from({ length: 120 }, (_, i) => {
  const at = address(`pool${i}`);
  // `transaction` moves these to the first swap, like a real first-touch trace.
  account(at, 0, 1, pool(tokens[i]), [["0x0", hex(GRANT), 0, 0], ["0x1", hex(GRANT), 0, 0]]);
  return at;
});
const [maths, counters, failing, spinners, contexts, factories] = [
  make("math", 40, math), make("counter", 3, counter), make("fails", 5, fails),
  make("greedy", 1, greedy), make("context", 10, context), make("factory", 5, factory),
];
const senders = Array.from({ length: Math.max(500, Math.floor((BLOCKS * TXS) / 6)) }, (_, i) => address(`sender${i}`));
const nonces = new Map();

const MIXES = {
  // Shares are chosen, not measured. They cover transfers, swaps, plain sends and long loops.
  mainnet: [[30, "token"], [24, "pool"], [20, "send"], [12, "math"], [5, "context"], [4, "counter"], [2, "fails"], [2, "factory"], [1, "create"], [0.3, "greedy"]],
  // Every transaction updates the same contract: no two may be reordered on a shared state.
  hot: [[100, "hot"]],
  compute: [[100, "math"]],
};
const mix = MIXES[opts.mix];
if (!mix) throw new Error(`unknown mix ${opts.mix}`);
const total = mix.reduce((n, [share]) => n + share, 0);
const kind = () => {
  let at = random() * total;
  return mix.find(([share]) => (at -= share) < 0)?.[1] ?? mix[0][1];
};

const pick = (list) => list[popular(list.length)];
const call = {
  token: () => [pick(tokens), word("0x" + pick(senders).slice(2)) + word(1 + below(1e9)), 120_000],
  pool: () => [pick(pools), word(1 + below(1e12)), 250_000],
  send: () => [pick(senders), "", 21_000, 1 + below(1e9)],
  math: () => [pick(maths), word(200 + below(4000)), 1_500_000],
  context: () => [pick(contexts), "", 200_000],
  counter: () => [pick(counters), sha(`${random()}`), 100_000],
  hot: () => [counters[0], sha(`${random()}`), 100_000],
  fails: () => [pick(failing), "", 80_000],
  factory: () => [pick(factories), "", 500_000],
  create: () => ["", init(keeper), 300_000],
  greedy: () => [pick(spinners), "", 300_000],
};

function transaction(block, index) {
  const from = pick(senders);
  const nonce = nonces.get(from) ?? 0;
  nonces.set(from, nonce + 1);
  const [to, input, gas, value = 0] = call[kind()]();
  // An account enters the bundle at the first transaction that touches it, as sender or recipient.
  for (const at of value ? [from, to] : [from]) {
    if (accounts.has(at)) continue;
    account(at, 10n ** 21n, 0, "");
    Object.assign(accounts.get(at), { first_block: block, first_tx: index, exact_pre_start: false });
  }
  const seen = accounts.get(to);
  if (seen?.storage.length && !seen.swapped) {
    Object.defineProperty(seen, "swapped", { value: true });
    for (const slot of seen.storage) [slot[2], slot[3]] = [block, index];
  }
  const type = to && random() < 0.02 ? 3 : random() < 0.75 ? 2 : random() < 0.1 ? 1 : 0;
  const listed = type === 1 && accounts.get(to)?.code_id;
  return {
    type, from, to, nonce, gas: gas + (listed ? 10_000 : 0),
    gas_price: hex(3e9),
    max_fee_per_gas: type >= 2 ? hex(5e9) : "",
    max_priority_fee_per_gas: type >= 2 ? hex(1e9 + below(1e9)) : "",
    max_fee_per_blob_gas: type === 3 ? hex(1e12) : "",
    value: hex(value), input: "0x" + input,
    access_list: listed ? [{ address: to, storage_keys: ["0x" + word(0)] }] : [],
    blob_versioned_hashes: type === 3 ? ["0x01" + sha(`${from}${nonce}`).slice(2)] : [],
    authorization_list: [], expected_gas_used: 0, expected_status: false,
  };
}

const blockHash = (n) => "0x" + sha(`block${n}`);
const blocks = Array.from({ length: BLOCKS }, (_, i) => {
  const number = START + i;
  return {
    number, hash: blockHash(number), parent_hash: blockHash(number - 1), timestamp: 1_790_000_000 + 12 * i,
    coinbase: address(`builder${below(5)}`), gas_limit: 60_000_000, gas_used: 0, base_fee: hex(1e9),
    prev_randao: "0x" + sha(`randao${number}`), excess_blob_gas: 0, blob_gas_used: 0,
    parent_beacon_block_root: "0x" + sha(`beacon${number}`),
    withdrawals: Array.from({ length: 16 }, (_, k) => ({ address: address(`validator${(i * 16 + k) % 900}`), amount_gwei: 1 + below(2e7) })),
    transactions: Array.from({ length: TXS }, (_, t) => transaction(i, t)),
  };
});

const bundle = {
  schema: "guillotine-mainnet-blocks-v2", chain_id: 1, hardfork: "OSAKA", start_block: START,
  end_block: START + BLOCKS - 1, block_count: BLOCKS, total_transactions: BLOCKS * TXS, total_gas_used: 0,
  ancestor_hashes: { [START - 1]: blockHash(START - 1) }, codes, accounts: [...accounts.values()], blocks,
};
writeFileSync(opts.out, JSON.stringify(bundle));
console.log(`${opts.out}: ${BLOCKS} blocks, ${BLOCKS * TXS} transactions, ${accounts.size} accounts, ${codes.length} codes`);
