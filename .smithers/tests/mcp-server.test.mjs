import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { resolve } from "node:path";
import test from "node:test";

const ROOT = resolve(import.meta.dirname, "..", "..");
const MCP_BIN = resolve(ROOT, "scripts/guillotine-mcp");

function sendBatch(lines) {
  const input = lines.map((l) => (typeof l === "string" ? l : JSON.stringify(l))).join("\n") + "\n";
  const res = spawnSync(MCP_BIN, ["--root", ROOT], {
    cwd: ROOT,
    input,
    encoding: "utf8",
    timeout: 60_000,
  });
  assert.equal(res.status, 0, `MCP exited ${res.status}: ${res.stderr}`);
  return res.stdout
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
}

test("MCP server completes initialize, ping, tools/list, resources/list, and prompts/list", () => {
  const replies = sendBatch([
    { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2024-11-05", capabilities: {} } },
    { jsonrpc: "2.0", method: "notifications/initialized", params: {} },
    { jsonrpc: "2.0", id: 2, method: "ping", params: {} },
    { jsonrpc: "2.0", id: 3, method: "tools/list", params: {} },
    { jsonrpc: "2.0", id: 4, method: "resources/list", params: {} },
    { jsonrpc: "2.0", id: 5, method: "prompts/list", params: {} },
  ]);

  // Notification produces no reply -> 5 responses total
  assert.equal(replies.length, 5);
  assert.equal(replies[0].result.serverInfo.name, "guillotine-codebase-mcp");
  assert.deepEqual(replies[1].result, {});
  assert.equal(replies[2].result.tools.length, 14);
  assert.equal(replies[3].result.resources.length, 6);
  assert.equal(replies[4].result.prompts.length, 5);
});

test("MCP server executes core codebase intelligence tools accurately", () => {
  const replies = sendBatch([
    { jsonrpc: "2.0", id: 10, method: "tools/call", params: { name: "guillotine_repo_map", arguments: {} } },
    {
      jsonrpc: "2.0",
      id: 11,
      method: "tools/call",
      params: {
        name: "guillotine_affected_targets",
        arguments: { files: ["src/chains/polygon/host.zig", "verify/lean/GuillotineVerify/Basic.lean"] },
      },
    },
    {
      jsonrpc: "2.0",
      id: 12,
      method: "tools/call",
      params: {
        name: "guillotine_inspect_bytecode",
        arguments: { bytecode: "0x602a60005260206000f3", mode: "analyze", hardfork: "OSAKA" },
      },
    },
    {
      jsonrpc: "2.0",
      id: 13,
      method: "tools/call",
      params: { name: "guillotine_verify_status", arguments: { file: "src/core/verified_ops.zig" } },
    },
    {
      jsonrpc: "2.0",
      id: 14,
      method: "tools/call",
      params: { name: "guillotine_chain_matrix", arguments: { chain: "polygon" } },
    },
    { jsonrpc: "2.0", id: 15, method: "tools/call", params: { name: "guillotine_factory_catalog", arguments: {} } },
    { jsonrpc: "2.0", id: 16, method: "tools/call", params: { name: "guillotine_self_improve", arguments: {} } },
  ]);

  assert.equal(replies.length, 7);
  for (const r of replies) {
    assert.equal(r.error, undefined, `unexpected error on id=${r.id}: ${JSON.stringify(r.error)}`);
    assert.equal(r.result.isError, false, `tool failed on id=${r.id}: ${r.result.structuredContent?.summary}`);
  }

  const affected = replies[1].result.structuredContent.data;
  assert.ok(affected.smthrsTargets.includes("//.smithers:test-chains"));
  assert.ok(affected.smthrsTargets.includes("//.smithers:lean-hygiene"));
  assert.ok(!affected.smthrsTargets.includes("//.smithers:cargo-test"));

  const bc = replies[2].result.structuredContent.data;
  assert.equal(bc.instructionCount, 6);
  assert.ok(bc.fusions.some((f) => f.pattern === "PUSH_MSTORE"));

  const verify = replies[3].result.structuredContent.data;
  assert.ok(verify.matchedPins.length >= 20, `expected >= 20 SMT pins for verified_ops.zig, got ${verify.matchedPins.length}`);

  const chain = replies[4].result.structuredContent.data;
  assert.ok(chain.implementedDirs.includes("polygon"));
  assert.match(chain.chainPrompt, /Polygon PoS/);

  const selfImprove = replies[6].result.structuredContent.data;
  assert.equal(selfImprove.schemaVersion, "guillotine-factory-self-improve.v1");
  assert.ok(selfImprove.metrics.vibeWorkflowCount >= 13);
  assert.equal(selfImprove.metrics.mcpToolCount, 14);
});

test("MCP server serves resources, prompts, input validation refusals, and -32700 parse recovery", () => {
  const replies = sendBatch([
    "{not valid json",
    { jsonrpc: "2.0", id: 20, method: "resources/read", params: { uri: "guillotine://self-improve" } },
    { jsonrpc: "2.0", id: 21, method: "prompts/get", params: { name: "perf-ablation-checklist", arguments: { target: "JIT" } } },
    {
      jsonrpc: "2.0",
      id: 22,
      method: "tools/call",
      params: { name: "guillotine_run_target", arguments: { label: "//.smithers:foo; rm -rf /" } },
    },
    {
      jsonrpc: "2.0",
      id: 23,
      method: "tools/call",
      params: { name: "guillotine_inspect_bytecode", arguments: { bytecode: "0xZZZZ" } },
    },
    { jsonrpc: "2.0", id: 24, method: "unknown/method", params: {} },
  ]);

  assert.equal(replies.length, 6);
  // Malformed JSON recovers cleanly with -32700 and continues serving requests
  assert.equal(replies[0].error.code, -32700);
  assert.ok(JSON.parse(replies[1].result.contents[0].text).factoryHealthScore >= 60);
  assert.match(replies[2].result.messages[0].content.text, /JIT/);
  // Injection attempt in target label is strictly refused
  assert.equal(replies[3].result.isError, true);
  assert.match(replies[3].result.structuredContent.summary, /Refused invalid target label/);
  // Malformed hex is refused
  assert.equal(replies[4].result.isError, true);
  // Unknown JSON-RPC method returns -32601
  assert.equal(replies[5].error.code, -32601);
});

test("MCP refusal messages preserve quoted values on a single line", () => {
  const tools = [
    ["guillotine_run_target", "label", "Refused invalid target label"],
    ["guillotine_explain_cache", "label", "Refused invalid target label"],
    ["guillotine_chain_matrix", "chain", "Invalid chain slug"],
  ];
  const values = ['a"b', "part\nline", "one\\two", "☃ group"];
  const cases = tools.flatMap(([name, key, prefix]) =>
    values.map((value) => ({ name, key, prefix, value })),
  );
  const replies = sendBatch(cases.map(({ name, key, value }, id) => ({
    jsonrpc: "2.0", id: id + 100, method: "tools/call",
    params: { name, arguments: { [key]: value } },
  })));
  assert.equal(replies.length, cases.length);
  for (const [index, { prefix, value }] of cases.entries()) {
    const output = replies[index].result.structuredContent;
    assert.equal(output.ok, false);
    assert.equal(output.summary, `${prefix} ${JSON.stringify(value)}`);
  }
});
