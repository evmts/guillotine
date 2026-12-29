import { expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const sender = "0x1000000000000000000000000000000000000001";
const target = "0x2000000000000000000000000000000000000002";
// PUSH1 42, PUSH1 0, SSTORE, STOP
const code = "0x602a60005500";
const pre = { [sender]: { balance: "1000000" }, [target]: { code } };
const transaction = { sender, to: target, gasLimit: ["100000"], value: ["1"] };
const post = {
  [sender]: { nonce: "1", balance: "999999" },
  [target]: { code, storage: { "0": "42" }, balance: "1" },
};
const fixture = { pre, transaction };

for (const [name, input, failure] of [
  ["post", { ...fixture, post }, null],
  ["expect", { ...fixture, expect: [{ result: post, network: [">=Cancun"] }] }, null],
  [
    "rollback",
    {
      ...fixture,
      // Store 42 then REVERT with empty return data. Only the sender nonce should change.
      pre: { ...pre, [target]: { code: "0x602a60005560006000fd", storage: { "0": "7" } } },
      post: {
        [sender]: { nonce: "1", balance: "1000000" },
        [target]: { storage: { "0": "7" }, balance: "0" },
      },
    },
    null,
  ],
  [
    "legacy empty nonce and value",
    {
      pre: { ...pre, [target]: { code, balance: "" } },
      transaction: { ...transaction, nonce: "", value: [""] },
      post: {
        [sender]: { nonce: "1", balance: "1000000" },
        [target]: { storage: { "0": "42" }, balance: "0" },
      },
    },
    null,
  ],
  [
    "false nonce",
    { ...fixture, transaction: { ...transaction, nonce: false }, post },
    "Invalid transaction value",
  ],
  [
    "false price",
    { ...fixture, transaction: { ...transaction, gasPrice: false }, post },
    "Invalid transaction value",
  ],
  [
    "null data",
    { ...fixture, transaction: { ...transaction, data: null }, post },
    "Invalid transaction value",
  ],
  [
    "null value",
    { ...fixture, transaction: { ...transaction, value: null }, post },
    "Invalid transaction value",
  ],
  ["empty expected balance", { ...fixture, post: { [sender]: { balance: "" } } }, "Invalid quantity"],
  ["blank quantity", { ...fixture, post: { [target]: { nonce: " " } } }, "Invalid quantity"],
  ["blank slot", { ...fixture, post: { [target]: { storage: { "": "42" } } } }, "Invalid quantity"],
  ["invalid environment", { ...fixture, env: { currentNumber: false }, post }, "Invalid environment value"],
  ["invalid nonce", { ...fixture, post: { [target]: { nonce: false } } }, "Invalid account value"],
  ["invalid storage", { ...fixture, post: { [target]: { balance: "1", storage: [] } } }, "Invalid storage"],
  ["invalid state", { ...fixture, post: [] }, "Invalid expected state"],
  [
    "unsupported field",
    { ...fixture, post: { [target]: { code, shouldnotexist: "1" } } },
    "Unsupported account field",
  ],
  [
    "unsupported exception",
    { ...fixture, expect: [{ result: post, expectException: "invalid" }] },
    "Unsupported expectation field",
  ],
  [
    "multiple variants",
    { pre, transaction: { ...transaction, value: ["1", "2"] }, post },
    "Unsupported transaction variant",
  ],
  [
    "invalid selector",
    { ...fixture, expect: [{ result: post, indexes: { value: 1 } }] },
    "Unsupported transaction indexes",
  ],
  [
    "unsupported fork",
    { ...fixture, expect: [{ result: post, network: ["Future"] }] },
    "Unsupported network",
  ],
  [
    "bad fixture key",
    { ...fixture, transaction: { to: target, secretKey: "unknown" }, post },
    "unsupported fixture key",
  ],
  ["wrong slot", { ...fixture, post: { [target]: { storage: { "0": "43" } } } }, `${target} storage[0]`],
  ["expected empty code", { ...fixture, post: { [target]: { code: "0x" } } }, `${target} code`],
  ["assembly", { ...fixture, pre: { [target]: { code: " { (STOP) }" } }, post }, "Unsupported code"],
  ["missing expected state", fixture, "Missing expected state"],
  ["empty post", { ...fixture, post: {} }, "Missing expected state"],
  ["empty expect", { ...fixture, expect: [] }, "Missing expected state"],
  ["missing result", { ...fixture, expect: [{ result: post }, {}] }, "Missing expected state"],
  ["empty storage", { ...fixture, post: { [target]: { storage: {} } } }, "No comparable fields"],
  ["missing transaction", { pre, post }, "Missing transaction"],
  ["unmatched filter", { ...fixture, post }, "No matching cases"],
] as const) {
  test(`Bun spec runner: ${name}`, () => {
    const dir = mkdtempSync(join(tmpdir(), "guillotine-spec-"));
    try {
      writeFileSync(join(dir, "fixture.json"), JSON.stringify({ example: input }));
      const run = Bun.spawnSync([process.execPath, "test", join(import.meta.dir, "ethereum-specs.test.ts")], {
        env: {
          ...process.env,
          SPEC_DIR: dir,
          SPEC_PATTERN: "*.json",
          MAX_SPEC_FILES: "1",
          TEST_FILTER: name === "unmatched filter" ? "unmatched" : "",
        },
      });
      const output = run.stdout.toString() + run.stderr.toString();
      expect(run.exitCode, output).toBe(failure ? 1 : 0);
      expect(output).toContain(failure ?? "1 pass");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
}
