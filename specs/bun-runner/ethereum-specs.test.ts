import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import { join, relative } from "node:path";
import { Address, Bytes, GuillotineEvm, U256, type Hardfork } from "../../sdks/typescript/src";

const SPECS_DIR = process.env.SPEC_DIR ?? join(import.meta.dir, "../execution-specs/tests");
const MAX_FILES = Number(process.env.MAX_SPEC_FILES ?? "100");
const PATTERN = new Bun.Glob(process.env.SPEC_PATTERN ?? "*.json");
const TEST_FILTER = process.env.TEST_FILTER;
if (!Number.isSafeInteger(MAX_FILES) || MAX_FILES < 1) {
  throw new Error("MAX_SPEC_FILES must be a positive integer");
}

interface TestCase {
  _info?: {
    comment?: string;
    pytest_marks?: string[];
  };
  env?: {
    currentCoinbase?: string;
    currentDifficulty?: string;
    currentGasLimit?: string;
    currentNumber?: string;
    currentTimestamp?: string;
    currentRandom?: string;
    currentBaseFee?: string;
  };
  pre?: Record<string, AccountState>;
  transaction?: Transaction;
  transactions?: Transaction[];
  expect?: ExpectResult[];
  post?: Record<string, AccountState>;
}

interface AccountState {
  balance?: string;
  code?: string;
  nonce?: string;
  storage?: Record<string, string>;
}

interface Transaction {
  data?: string | string[];
  gasLimit?: string | string[];
  gasPrice?: string;
  nonce?: string;
  to?: string;
  value?: string | string[];
  secretKey?: string;
  sender?: string;
}

interface ExpectResult {
  network?: string[];
  result?: Record<string, AccountState>;
  indexes?: {
    data?: number | number[];
    gas?: number | number[];
    value?: number | number[];
  };
}

function checkMap(kind: string, value: object) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new Error(`Invalid ${kind}`);
  }
}

function checkFields(kind: string, value: object, allowed: string[]) {
  checkMap(kind, value);
  for (const key of Object.keys(value)) {
    if (!allowed.includes(key)) throw new Error(`Unsupported ${kind} field: ${key}`);
  }
}

function quantity(value: string): bigint {
  if (typeof value !== "string" || !/^(?:[0-9]+|0x[0-9a-f]+)$/i.test(value)) {
    throw new Error("Invalid quantity");
  }
  return BigInt(value);
}

// The legacy fillers use "" for a zero initial balance (chainIdFiller)
// or transaction nonce and value (TransactionSendingToEmptyFiller).
// Expected state always requires an explicit quantity.
function legacyAmount(value: string): bigint {
  return value === "" ? 0n : quantity(value);
}

function checkStrings(kind: string, values: unknown[]) {
  if (values.some((value) => value !== undefined && typeof value !== "string")) {
    throw new Error(`Invalid ${kind} value`);
  }
}

function checkAccount(state: AccountState) {
  checkFields("account", state, ["balance", "nonce", "code", "storage"]);
  if (state.storage !== undefined) checkMap("storage", state.storage);
  const values = [state.balance, state.nonce, state.code, ...Object.values(state.storage ?? {})];
  checkStrings("account", values);
}

function address(value: string): Address {
  const placeholder = value.match(/^<(?:contract|eoa):(?:[^:>]+:)?(0x[0-9a-fA-F]+)>$/);
  return Address.fromHex(placeholder?.[1] ?? value);
}

function bytes(data: string): Bytes {
  const hex = data.replace(/^:raw /, "").replace(/,:raw (?:0x)?/g, "");
  return Bytes.fromHex(
    hex.replace(/<(?:contract|eoa):(?:[^:>]+:)?(0x[0-9a-fA-F]+)>/g, (_, value) =>
      address(value).toHex().slice(2),
    ),
  );
}

function code(value: string): Bytes {
  if (value && !value.startsWith("0x") && !value.startsWith(":raw ")) {
    throw new Error("Unsupported code format: expected bytecode or :raw");
  }
  return bytes(value);
}

function sender(tx: Transaction): Address {
  if (tx.sender) return address(tx.sender);
  // The standard execution-specs fixture key is the only implicit sender we know.
  const key = tx.secretKey?.replace(/^<eoa:(?:[^:>]+:)?(0x[0-9a-fA-F]+)>$/, "$1");
  if (
    key?.toLowerCase().replace(/^0x/, "") ===
    "45a915e4d060149eb4365960e6a7a45f334393093061116b197e3240065ff2d8"
  ) {
    return address("0xa94f5374fce5edbc8e2a8697c15331677e6ebf0b");
  }
  throw new Error("Missing sender or unsupported fixture key");
}

function single(value: string | string[]): string {
  if (typeof value === "string") return value;
  if (!Array.isArray(value)) throw new Error("Invalid transaction value");
  if (value.length !== 1 || typeof value[0] !== "string") {
    throw new Error("Unsupported transaction variant count or type");
  }
  return value[0];
}

const supported: Hardfork[] = ["shanghai", "cancun", "prague", "osaka"];

function forks(expectation: ExpectResult): Hardfork[] {
  checkFields("expectation", expectation, ["indexes", "network", "result"]);
  const { indexes, network } = expectation;
  if (indexes !== undefined) checkFields("indexes", indexes, ["data", "gas", "value"]);
  for (const index of [indexes?.data, indexes?.gas, indexes?.value]) {
    if (index !== undefined && index !== 0 && index !== -1) {
      throw new Error("Unsupported transaction indexes");
    }
  }
  if (network === undefined) return ["osaka"];
  if (!Array.isArray(network) || !network.length) throw new Error("Invalid network selector");
  return network.flatMap((selector) => {
    const name = selector.toLowerCase();
    const start = supported.findIndex((fork) => fork === name.replace(/^>=/, ""));
    if (start < 0) throw new Error(`Unsupported network selector: ${selector}`);
    return supported.slice(start, name.startsWith(">=") ? undefined : start + 1);
  });
}

async function runCase(fixture: TestCase, expectation: ExpectResult, hardfork: Hardfork) {
  const { env, pre, transaction, transactions } = fixture;
  if (env !== undefined) {
    checkFields("environment", env, [
      "currentNumber",
      "currentTimestamp",
      "currentGasLimit",
      "currentCoinbase",
      "currentBaseFee",
      "currentDifficulty",
      "currentRandom",
    ]);
    checkStrings("environment", Object.values(env));
  }
  const expected = expectation.result;
  if (pre !== undefined) checkMap("pre-state", pre);
  if (expected !== undefined) checkMap("expected state", expected);
  if (!expected || Object.keys(expected).length === 0) {
    throw new Error("Missing expected state");
  }
  if (transactions !== undefined && transaction !== undefined) throw new Error("Ambiguous transaction list");
  const txs = transactions ?? (transaction ? [transaction] : []);
  if (!Array.isArray(txs) || txs.length === 0) throw new Error("Missing transaction");

  const evm = await GuillotineEvm.create(
    {
      number: quantity(env?.currentNumber ?? "1"),
      timestamp: quantity(env?.currentTimestamp ?? "1000"),
      gasLimit: quantity(env?.currentGasLimit ?? "10000000"),
      coinbase: address(env?.currentCoinbase ?? "0x0"),
      baseFee: quantity(env?.currentBaseFee ?? "0"),
      difficulty: quantity(env?.currentDifficulty ?? "0"),
      chainId: 1n,
      ...(env?.currentRandom ? { prevRandao: bytes(env.currentRandom) } : {}),
    },
    { hardfork },
  );

  try {
    for (const [key, state] of Object.entries(pre ?? {})) {
      checkAccount(state);
      const account = address(key);
      if (state.balance !== undefined)
        await evm.setBalance(account, U256.fromBigInt(legacyAmount(state.balance)));
      if (state.nonce !== undefined) await evm.setNonce(account, quantity(state.nonce));
      if (state.code !== undefined) await evm.setCode(account, code(state.code));
      for (const [slot, value] of Object.entries(state.storage ?? {})) {
        await evm.setStorage(account, U256.fromBigInt(quantity(slot)), U256.fromBigInt(quantity(value)));
      }
    }

    for (const tx of txs) {
      checkFields("transaction", tx, [
        "data",
        "gasLimit",
        "gasPrice",
        "nonce",
        "to",
        "value",
        "secretKey",
        "sender",
      ]);
      checkStrings("transaction", [tx.gasPrice, tx.nonce, tx.to, tx.secretKey, tx.sender]);
      const { data = "0x", value = "0", gasLimit = "1000000" } = tx;
      // A revert is a valid outcome. Compare the committed state, including rollback.
      await evm.executeTx({
        from: sender(tx),
        to: tx.to ? address(tx.to) : null,
        value: U256.fromBigInt(legacyAmount(single(value))),
        input: bytes(single(data)),
        gasLimit: quantity(single(gasLimit)),
        gasPrice: U256.fromBigInt(quantity(tx.gasPrice ?? "0")),
        ...(tx.nonce !== undefined ? { nonce: legacyAmount(tx.nonce) } : {}),
      });
    }

    for (const [key, state] of Object.entries(expected)) {
      checkAccount(state);
      const account = address(key);
      const slots = Object.entries(state.storage ?? {});
      if (
        state.balance === undefined &&
        state.nonce === undefined &&
        state.code === undefined &&
        !slots.length
      ) {
        throw new Error(`No comparable fields for ${key}`);
      }
      if (state.balance !== undefined) {
        expect((await evm.getBalance(account)).toBigInt(), `${key} balance`).toBe(quantity(state.balance));
      }
      if (state.nonce !== undefined) {
        expect(await evm.getNonce(account), `${key} nonce`).toBe(quantity(state.nonce));
      }
      if (state.code !== undefined) {
        expect((await evm.getCode(account)).toHex(), `${key} code`).toBe(code(state.code).toHex());
      }
      for (const [slot, value] of slots) {
        const actual = await evm.getStorage(account, U256.fromBigInt(quantity(slot)));
        expect(actual.toBigInt(), `${key} storage[${slot}]`).toBe(quantity(value));
      }
    }
  } finally {
    evm.dispose();
  }
}

const files: string[] = [];
function collect(dir: string) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (files.length >= MAX_FILES) return;
    const path = join(dir, entry.name);
    if (entry.isDirectory()) collect(path);
    if (entry.isFile() && entry.name.endsWith(".json") && PATTERN.match(entry.name)) files.push(path);
  }
}

collect(SPECS_DIR);
let count = 0;
for (const file of files) {
  const path = relative(SPECS_DIR, file);
  const data: Record<string, TestCase> = JSON.parse(readFileSync(file, "utf8"), (key, value) =>
    key.startsWith("//") ? undefined : value,
  );
  checkMap("fixture file", data);
  if (!Object.keys(data).length) throw new Error(`Empty fixture file: ${path}`);
  for (const [name, fixture] of Object.entries(data)) {
    if (TEST_FILTER && !name.includes(TEST_FILTER) && !path.includes(TEST_FILTER)) continue;
    count++;
    test(`${path} :: ${name}`, async () => {
      checkFields("fixture", fixture, [
        "_info",
        "env",
        "pre",
        "transaction",
        "transactions",
        "post",
        "expect",
      ]);
      if (fixture.post !== undefined && fixture.expect !== undefined)
        throw new Error("Ambiguous expected state");
      const expectations = fixture.post ? [{ result: fixture.post }] : fixture.expect;
      if (!Array.isArray(expectations) || !expectations.length) throw new Error("Missing expected state");
      for (const expectation of expectations) {
        for (const hardfork of forks(expectation)) await runCase(fixture, expectation, hardfork);
      }
    });
  }
}
if (!count) throw new Error(`No matching cases in ${SPECS_DIR}`);
