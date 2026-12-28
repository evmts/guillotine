import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { NativeNode } from "@evmts/zevm";

const args = process.argv.slice(2);
let workloadPath = "";
let internalRunsArg: string | undefined = "1";
let measureStartup = false;
const engineName = process.env.CLI_ENGINE_NAME || "tevm-bun";

for (let i = 0; i < args.length; i++) {
  if (args[i] === "--measure-startup") {
    measureStartup = true;
  } else if (args[i] === "--workload") {
    workloadPath = args[++i] ?? "";
  } else if (args[i] === "--internal-runs") {
    internalRunsArg = args[++i];
  }
}

if (measureStartup) {
  console.log(JSON.stringify({ engine: engineName, startup_only: true }));
  process.exit(0);
}

function fail(message: string): never {
  console.error(`error: ${message}`);
  process.exit(1);
}

if (!workloadPath) {
  fail("--workload <path> is required");
}
if (!/^[1-9]\d*$/.test(internalRunsArg ?? "") || !Number.isSafeInteger(Number(internalRunsArg))) {
  fail(`--internal-runs must be a positive integer, got ${internalRunsArg ?? "no value"}`);
}
const internalRuns = Number(internalRunsArg);

const w = JSON.parse(readFileSync(workloadPath, "utf8"));
const node = new NativeNode();
const rpc = (method: string, params: unknown[]) => {
  const resp = JSON.parse(node.rpc(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }))!);
  if (resp.error) {
    throw new Error(`zevm RPC ${method} error: ${JSON.stringify(resp.error)}`);
  }
  return resp.result;
};

// Seed accounts identically outside the timer
for (const acc of w.accounts) {
  rpc("anvil_setBalance", [acc.address, acc.balance]);
  rpc("anvil_setNonce", [acc.address, `0x${BigInt(acc.nonce).toString(16)}`]);
  if (acc.code && acc.code !== "0x") {
    rpc("anvil_setCode", [acc.address, acc.code]);
  }
  for (const [k, v] of acc.storage) {
    rpc("anvil_setStorageAt", [acc.address, k, v]);
  }
}

const callObj = {
  from: w.tx.caller,
  to: w.tx.to,
  value: w.tx.value,
  data: w.tx.input,
  gas: w.tx.gas_limit,
  gasPrice: w.tx.gas_price,
};
const callPayload = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_call", params: [callObj, "latest"] });

// Preflight gas check + output parity via eth_estimateGas & eth_call
const estHex = rpc("eth_estimateGas", [callObj]) as string;
const gasUsed = Number(BigInt(estHex));

if (internalRuns > 1) {
  const warm = JSON.parse(node.rpc(callPayload)!);
  if (warm.error) throw new Error(`zevm warmup error: ${JSON.stringify(warm.error)}`);
}

let totalNs = 0;
let refSha = "";
for (let i = 0; i < internalRuns; i++) {
  const t0 = Bun.nanoseconds();
  const raw = node.rpc(callPayload)!;
  const dt = Bun.nanoseconds() - t0;
  totalNs += dt;
  const resp = JSON.parse(raw);
  if (resp.error) throw new Error(`zevm eth_call failed: ${JSON.stringify(resp.error)}`);
  if (i === 0) {
    const hexOut = (resp.result as string).replace(/^0x/, "");
    const buf = hexOut.length > 0 ? Buffer.from(hexOut, "hex") : Buffer.alloc(0);
    refSha = createHash("sha256").update(buf).digest("hex");
  }
}

node.close();

console.log(JSON.stringify({
  engine: engineName,
  workload: w.name,
  internal_runs: internalRuns,
  success: true,
  gas_used: gasUsed,
  output_sha256: refSha,
  exec_total_ns: totalNs,
  exec_per_run_ns: Number((totalNs / internalRuns).toFixed(2)),
}));
