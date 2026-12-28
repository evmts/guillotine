import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import test from "node:test";

const ROOT = resolve(import.meta.dirname, "..", "..");

test("playground index.html CSP SHA-256 hashes match inline style and script bytes exactly", () => {
  const html = readFileSync(resolve(ROOT, ".smithers/playground/index.html"), "utf8");
  assert.doesNotMatch(html, /unsafe-inline/);
  const styleMatch = /<style>([\s\S]*?)<\/style>/.exec(html);
  const scriptMatch = /<script>([\s\S]*?)<\/script>/.exec(html);
  assert.ok(styleMatch && scriptMatch);

  const styleHash = `sha256-${createHash("sha256").update(styleMatch[1], "utf8").digest("base64")}`;
  const scriptHash = `sha256-${createHash("sha256").update(scriptMatch[1], "utf8").digest("base64")}`;
  assert.ok(html.includes(`'${styleHash}'`), `missing exact style CSP hash ${styleHash}`);
  assert.ok(html.includes(`'${scriptHash}'`), `missing exact script CSP hash ${scriptHash}`);
});

test("playground run.mjs analyzes bytecode and detects PUSH_MSTORE fusion", () => {
  const input = JSON.stringify({
    mode: "analyze",
    bytecode: "0x602a60005260206000f3",
    hardfork: "OSAKA",
  });
  const out = execFileSync("node", [".smithers/playground/run.mjs", input], {
    cwd: ROOT,
    encoding: "utf8",
  });
  const parsed = JSON.parse(out);
  assert.equal(parsed.mode, "analyze");
  assert.equal(parsed.hardfork, "OSAKA");
  assert.equal(parsed.instructionCount, 6);
  assert.ok(Array.isArray(parsed.fusions));
  assert.ok(parsed.fusions.some((f) => f.pattern === "PUSH_MSTORE"));
});

test("playground run.mjs rejects malformed hex bytecode cleanly", () => {
  const out = execFileSync(
    "node",
    [".smithers/playground/run.mjs", JSON.stringify({ mode: "analyze", bytecode: "0xZZZZ" })],
    {
      cwd: ROOT,
      encoding: "utf8",
    },
  );
  const parsed = JSON.parse(out);
  assert.match(parsed.error || "", /hex|invalid/i);
});

test("only the four SDK forks can execute, regardless of input case", async () => {
  const { validateRequest } = await import("../playground/run.mjs");
  const forks = "FRONTIER HOMESTEAD TANGERINE_WHISTLE SPURIOUS_DRAGON BYZANTIUM CONSTANTINOPLE PETERSBURG ISTANBUL BERLIN LONDON SHANGHAI CANCUN PRAGUE OSAKA".split(" ");
  for (const fork of forks) {
    const request = { bytecode: "0x00", hardfork: fork.toLowerCase() };
    assert.equal(validateRequest({ ...request, mode: "analyze" }).hardfork, fork);
    const result = validateRequest({ ...request, mode: "execute" });
    if (["SHANGHAI", "CANCUN", "PRAGUE", "OSAKA"].includes(fork)) assert.equal(result.hardfork, fork);
    else assert.match(result.error, /execute/i);
  }
});

test("switching from London to Execute selects a supported fork", () => {
  const html = readFileSync(resolve(ROOT, ".smithers/playground/index.html"), "utf8");
  const mode = { value: "analyze", addEventListener(event, handler) { this[event] = handler; } };
  const london = { selected: true };
  const hardfork = { value: "LONDON", querySelector: () => london };
  const form = { elements: { namedItem: name => ({ mode, hardfork })[name] } };
  const controls = html.slice(html.indexOf("const mode ="), html.indexOf("const button ="));
  new Function("form", controls)(form);
  assert.equal(london.disabled, false);
  mode.value = "execute";
  mode.change();
  assert.equal(london.disabled, true);
  assert.equal(hardfork.value, "OSAKA");
  mode.value = "analyze";
  mode.change();
  assert.equal(london.disabled, false);
});

test("the SDK call awaits setup, preserves output bytes and disposes on failure", async () => {
  const { executeCall } = await import("../playground/run.mjs");
  const req = { hardfork: "OSAKA", bytecode: "0x602a60005260206000f3", calldata: "0x1234", gas: 100000 };
  const output = "0x" + "00".repeat(31) + "2a";
  const events = [];
  class Address { static fromHex(hex) { assert.match(hex, /^0x[0-9a-f]{40}$/); return new Address(); } }
  const Bytes = { fromHex: hex => ({ toHex: () => hex }) };
  const U256 = { fromBigInt: n => ({ n }), zero: () => ({ n: 0n }) };
  const evm = {
    async setBalance(address, balance) {
      assert.ok(address instanceof Address);
      assert.equal(balance.n, 10n ** 18n);
      await Promise.resolve();
      events.push("balance");
    },
    async setCode(address, code) {
      assert.ok(address instanceof Address);
      assert.deepEqual(events, ["balance"]);
      assert.equal(code.toHex(), req.bytecode);
      await Promise.resolve();
      events.push("code");
    },
    async call({ caller, to, input, value, gas }) {
      assert.deepEqual(events, ["balance", "code"]);
      assert.ok(caller instanceof Address && to instanceof Address);
      assert.equal(input.toHex(), req.calldata);
      assert.equal(value.n, 0n);
      assert.equal(gas, 100000n);
      return { success: true, gasLeft: 78982n, getGasUsed: limit => limit - 78982n, output: Bytes.fromHex(output) };
    },
    dispose() { events.push("disposed"); },
  };
  const GuillotineEvm = { async create(block, options) {
    assert.deepEqual(block, {});
    assert.deepEqual(options, { hardfork: "osaka" });
    return evm;
  } };
  const sdk = { Address, Bytes, U256, GuillotineEvm };
  assert.deepEqual(await executeCall(req, sdk), { success: true, gasLeft: 78982, gasUsed: 21018, output });
  assert.deepEqual(events, ["balance", "code", "disposed"]);
  events.length = 0;
  evm.call = async () => { throw new Error("call failed"); };
  await assert.rejects(executeCall(req, sdk), /call failed/);
  assert.deepEqual(events, ["balance", "code", "disposed"]);
});

test("the default Osaka program returns 42 when the native library is built", () => {
  const html = readFileSync(resolve(ROOT, ".smithers/playground/index.html"), "utf8");
  const bytecode = html.match(/<textarea name="bytecode"[^>]*>([^<]+)</)[1];
  const input = JSON.stringify({ mode: "execute", bytecode });
  const result = JSON.parse(execFileSync("node", [".smithers/playground/run.mjs", input], { cwd: ROOT, encoding: "utf8" }));
  const library = process.platform === "darwin" ? "libguillotine_ffi.dylib" : "libguillotine_ffi.so";
  if (!existsSync(resolve(ROOT, "zig-out/lib", library)) && !process.env.GUILLOTINE_LIB_PATH &&
      !existsSync(resolve(ROOT, "sdks/typescript/prebuilds", process.platform + "-" + process.arch, library))) {
    assert.match(result.error, /Native library not built/);
    assert.equal(result.success, undefined);
    return;
  }
  assert.equal(result.error, undefined);
  assert.equal(result.success, true);
  assert.equal(result.hardfork, "OSAKA");
  assert.equal(result.output, "0x" + "00".repeat(31) + "2a");
  assert.equal(result.gasUsed + result.gasLeft, 100000);
});
