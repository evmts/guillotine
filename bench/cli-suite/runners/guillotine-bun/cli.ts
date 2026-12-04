import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { Address, Bytes, GuillotineEvm, U256 } from "../../../../sdks/typescript/src/index.ts";

const args = process.argv.slice(2);
let workloadPath = "";
let internalRuns = 1;
let measureStartup = false;
let engineName = process.env.CLI_ENGINE_NAME || "guillotine-bun";

for (let i = 0; i < args.length; i++) {
  if (args[i] === "--measure-startup") {
    measureStartup = true;
  } else if (args[i] === "--workload") {
    workloadPath = args[++i]!;
  } else if (args[i] === "--internal-runs") {
    internalRuns = Number.parseInt(args[++i]!, 10);
  }
}

if (measureStartup) {
  console.log(JSON.stringify({ engine: engineName, startup_only: true }));
  process.exit(0);
}

const w = JSON.parse(readFileSync(workloadPath, "utf8"));
const gasLimit = BigInt(w.tx.gas_limit);
const blockInfo = {
  number: BigInt(w.block.number),
  timestamp: BigInt(w.block.timestamp),
  gasLimit: BigInt(w.block.gas_limit),
  coinbase: Address.fromHex(w.block.coinbase),
  baseFee: BigInt(w.block.basefee),
  chainId: BigInt(w.block.chain_id),
  difficulty: 0n,
  prevRandao: Bytes.fromHex(w.block.prevrandao),
};
const hardfork = w.hardfork === "CANCUN" ? "cancun" : "osaka";

const parsedAccounts = w.accounts.map((a: any) => ({
  address: Address.fromHex(a.address),
  balance: U256.fromBigInt(BigInt(a.balance)),
  nonce: BigInt(a.nonce),
  code: a.code && a.code !== "0x" ? Bytes.fromHex(a.code) : null,
  storage: a.storage.map(([k, v]: [string, string]) => [U256.fromBigInt(BigInt(k)), U256.fromBigInt(BigInt(v))] as const),
}));

const txParams = {
  txType: 0 as const,
  from: Address.fromHex(w.tx.caller),
  to: Address.fromHex(w.tx.to),
  nonce: BigInt(w.tx.nonce),
  gasLimit,
  value: U256.fromBigInt(BigInt(w.tx.value)),
  gasPrice: U256.fromBigInt(BigInt(w.tx.gas_price)),
  input: Bytes.fromHex(w.tx.input),
};

async function runOnce() {
  const evm = await GuillotineEvm.create(blockInfo, { hardfork });
  try {
    for (const acc of parsedAccounts) {
      await evm.setBalance(acc.address, acc.balance);
      await evm.setNonce(acc.address, acc.nonce);
      if (acc.code) await evm.setCode(acc.address, acc.code);
      for (const [k, v] of acc.storage) {
        await evm.setStorage(acc.address, k, v);
      }
    }
    const t0 = Bun.nanoseconds();
    const res = await evm.executeTx(txParams);
    const dt = Bun.nanoseconds() - t0;
    const sha = createHash("sha256").update(res.output.toBytes()).digest("hex");
    return { dt, success: res.success, gasUsed: Number(gasLimit - res.gasLeft), sha };
  } finally {
    evm.close();
  }
}

if (internalRuns > 1) {
  await runOnce();
}

let totalNs = 0;
let refOk = false;
let refGas = 0;
let refSha = "";
for (let i = 0; i < internalRuns; i++) {
  const r = await runOnce();
  totalNs += r.dt;
  if (i === 0) {
    refOk = r.success;
    refGas = r.gasUsed;
    refSha = r.sha;
  } else if (r.success !== refOk || r.gasUsed !== refGas || r.sha !== refSha) {
    throw new Error(`non-deterministic run on ${w.name}`);
  }
}

console.log(JSON.stringify({
  engine: engineName,
  workload: w.name,
  internal_runs: internalRuns,
  success: refOk,
  gas_used: refGas,
  output_sha256: refSha,
  exec_total_ns: totalNs,
  exec_per_run_ns: Number((totalNs / internalRuns).toFixed(2)),
}));
